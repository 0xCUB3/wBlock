//! Per-page engine for rules Safari cannot enforce natively: hides,
//! procedural cosmetics, `:style`/`:remove` actions, and scriptlets. Queried
//! by the wBlock Scripts extension's native handler for each frame.
//! Page exceptions (`$generichide` and the like), cosmetics and scriptlets
//! are all matched here, by the same host index; scriptlets are returned
//! as calls, because the extension must inject them as files (a script string
//! would be subject to the page's CSP). The lines come from `compile`, which
//! already dropped untrusted `trusted-*` scriptlets.

use crate::ast::{CosmeticBody, DomainList, DomainMatcher, ExceptionScope, NetworkAction, NetworkRule, ParsedLine, Party, Rule};
use regex_automata::{meta, util::syntax, Input, MatchKind, PatternSet};
use serde::Serialize;
use std::borrow::Cow;
use std::cell::RefCell;
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Range;
use std::sync::{Arc, OnceLock};

/// Budgets bounding per-engine regex caches and per-lookup CPU/memory work.
const DOMAIN_REGEX_LEN: usize = 1024;
const DOMAIN_REGEX_SIZE: usize = 64 << 10;
const DOMAIN_SET_NFA_LIMIT: usize = 4 << 20;
const DOMAIN_SET_HYBRID_CAP: usize = 256 << 10;
const MAX_REGEX_SETS: usize = 4;
const REGEX_CACHE_BUDGET: usize = 128 << 10;
const REGEX_CACHE_OVERHEAD: usize = 128;
const REGEX_CACHE_MAX_ENTRIES: usize = 64;
const MATCH_BUDGET: usize = 32 << 20;
const LITERAL_BUDGET: usize = 16 << 20;
const LOOKUP_BUDGET: usize = 1 << 20;
const MAX_HOST_LEN: usize = 253;

pub struct Engine {
    scriptlets: Scriptlets,
    popups: Scriptlets,
    /// Page exceptions, as `page_exception` writes them.
    pages: Scriptlets,
    /// Bounded regex caches for popup and page lookups (#1242).
    popup_regexes: RefCell<RegexCache>,
    page_regexes: RefCell<RegexCache>,
}

struct CachedRegex {
    regex: meta::Regex,
    cache: meta::Cache,
}

impl CachedRegex {
    fn new(pattern: &str, case_insensitive: bool) -> Result<Self, meta::BuildError> {
        let regex = build_regex(pattern, case_insensitive)?;
        let cache = regex.create_cache();
        Ok(Self { regex, cache })
    }

    fn is_match(&mut self, haystack: &[u8]) -> bool {
        self.regex
            .search_half_with(&mut self.cache, &Input::new(haystack).earliest(true))
            .is_some()
    }
}

#[derive(Default)]
struct RegexCache {
    entries: HashMap<u32, Option<CachedRegex>>,
    bytes: usize,
}

impl RegexCache {
    fn is_match(&mut self, id: u32, pattern: &str, case_insensitive: bool, haystack: &[u8]) -> bool {
        if let Some(entry) = self.entries.get_mut(&id) {
            return entry.as_mut().is_some_and(|r| r.is_match(haystack));
        }
        let cost = pattern.len().saturating_add(REGEX_CACHE_OVERHEAD);
        if self.entries.len() >= REGEX_CACHE_MAX_ENTRIES
            || self.bytes.saturating_add(cost) > REGEX_CACHE_BUDGET
        {
            self.entries.clear();
            self.bytes = 0;
        }
        let compiled = CachedRegex::new(pattern, case_insensitive).ok();
        if cost <= REGEX_CACHE_BUDGET {
            self.bytes += cost;
            self.entries
                .entry(id)
                .or_insert(compiled)
                .as_mut()
                .is_some_and(|r| r.is_match(haystack))
        } else {
            compiled.is_some_and(|mut r| r.is_match(haystack))
        }
    }
}

/// Charges a regex match against `budget` (anchored host patterns fail early).
fn spend_match(budget: &mut usize, pattern: &str, url_len: usize) -> bool {
    let effective = if pattern.starts_with('^') && !pattern.contains(".*") {
        url_len.min(512)
    } else {
        url_len
    };
    let cost = pattern.len().max(1).saturating_mul(effective.max(1));
    if cost > *budget {
        *budget = 0;
        return false;
    }
    *budget -= cost;
    true
}

/// Cosmetic actions for one page URL.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PagePayload {
    /// Selectors to hide with `display: none !important`.
    pub hide: Vec<String>,
    /// Stylesheets that cannot be expressed as native hide actions.
    pub styles: Vec<String>,
    /// JSON-encoded procedural filters and actions.
    pub procedural: Vec<String>,
    /// Scriptlet calls, each `[name, args...]`, in rule order.
    pub scriptlets: Vec<Vec<String>>,
    /// Indices into `scriptlets` of generic (non-site-specific) scriptlet calls.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub generic_scriptlets: Vec<usize>,
    /// True when a `$generichide` exception applies to the page.
    pub generichide: bool,
    #[serde(rename = "urlScoped")]
    pub url_scoped: bool,
    /// True when `scriptlets` holds for the host as a whole: no `$document`
    /// exception that can reach this host is tied to the rest of the URL.
    /// Only then may another page of the host reuse these calls.
    pub scriptlets_host_wide: bool,
    /// Present only for a popup-target lookup on the opener URL.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub popup_blocked: Option<bool>,
}

/// Scriptlet calls and the rules that select them, read in place. Loading an
/// engine copies these tables and decodes the generic rules' scopes once.
struct Scriptlets {
    /// Entry `i` is call `i`, its strings; keys are empty.
    calls: Table,
    /// Keyed by hostname or entity (`name.*`); `""` holds generic ones.
    /// Values: `(call_id, excl_id)` pairs where `excl_id` indexes `exclusions` (0 = none).
    rules: Table,
    /// Keyed like `rules`. Values: `(call_id + 1 or 0 for #@#+js(), excl_id)` pairs.
    exceptions: Table,
    /// Entry `i` is exclusion list `i + 1` (key empty, value = string list).
    exclusions: Table,
    /// The domain regexes' patterns, the keys `regexes` matches by index.
    patterns: Vec<String>,
    /// Compiled on first lookup into at most `MAX_REGEX_SETS` bounded multi-sets.
    regexes: OnceLock<Vec<(meta::Regex, Vec<usize>)>>,
    /// Single reusable match cache per compiled set.
    regex_caches: RefCell<Vec<meta::Cache>>,
    // Global calls are consulted on every lookup; their scopes are indexed once.
    generic_rules: OnceLock<GenericIndex>,
    /// Whether any key is `name>>`; a subframe lookup tries ancestor keys only then.
    ancestors: bool,
}

/// Inverted index for generic rules (`key == ""`) splitting unconditional rules
/// from conditional ones keyed by excluded host.
struct GenericIndex {
    unconditional_other: Box<[u32]>,
    unconditional_hides: Box<[u32]>,
    conditional: Box<[(u32, bool)]>,
    excluded_by_key: HashMap<String, Box<[u32]>>,
}

fn runtime_regex_config() -> meta::Config {
    // Intel Safari extensions crashed in hybrid::search::find_fwd during frame lookup.
    meta::Config::new()
        .utf8_empty(false)
        .nfa_size_limit(Some(256 << 10))
        .hybrid_cache_capacity(64 << 10)
        .hybrid(!cfg!(all(target_os = "macos", target_arch = "x86_64")))
}

fn build_regex(pattern: &str, case_insensitive: bool) -> Result<meta::Regex, meta::BuildError> {
    let build = |unicode: bool| {
        meta::Builder::new()
            .configure(runtime_regex_config())
            .syntax(
                syntax::Config::new()
                    .utf8(false)
                    .unicode(unicode)
                    .case_insensitive(case_insensitive),
            )
            .build(pattern)
    };
    build(false).or_else(|_| build(true))
}

impl Scriptlets {
    fn regexes(&self) -> &[(meta::Regex, Vec<usize>)] {
        self.regexes.get_or_init(|| {
            if self.patterns.is_empty() {
                return Vec::new();
            }
            // Wrap patterns that require Unicode properties in `(?u)` so one
            // set can mix ASCII and Unicode patterns without inflating all of them.
            let prepared: Vec<String> = self
                .patterns
                .iter()
                .map(|p| {
                    let ascii_ok = meta::Builder::new()
                        .configure(meta::Config::new().utf8_empty(false).nfa_size_limit(Some(DOMAIN_REGEX_SIZE)))
                        .syntax(syntax::Config::new().utf8(false).unicode(false))
                        .build(p)
                        .is_ok();
                    if ascii_ok { p.clone() } else { format!("(?u){p}") }
                })
                .collect();
            let build_many = |indices: &[usize]| -> Option<meta::Regex> {
                let pats: Vec<&str> = indices.iter().map(|&i| prepared[i].as_str()).collect();
                meta::Builder::new()
                    .configure(
                        runtime_regex_config()
                            .match_kind(MatchKind::All)
                            .nfa_size_limit(Some(DOMAIN_SET_NFA_LIMIT))
                            .hybrid_cache_capacity(DOMAIN_SET_HYBRID_CAP),
                    )
                    .syntax(syntax::Config::new().utf8(false).unicode(false))
                    .build_many(&pats)
                    .ok()
            };
            let all: Vec<usize> = (0..prepared.len()).collect();
            if let Some(re) = build_many(&all) {
                return vec![(re, all)];
            }
            // Sort shortest first so small legitimate patterns are never starved.
            let mut order = all;
            order.sort_by_key(|&i| prepared[i].len());
            let mut sets = Vec::new();
            let mut pos = 0;
            while pos < order.len() && sets.len() < MAX_REGEX_SETS {
                let (mut lo, mut hi) = (1usize, order.len() - pos);
                let mut best: Option<(usize, meta::Regex)> = None;
                while lo <= hi {
                    let mid = lo + (hi - lo) / 2;
                    if let Some(re) = build_many(&order[pos..pos + mid]) {
                        best = Some((mid, re));
                        lo = mid + 1;
                    } else {
                        hi = mid.saturating_sub(1);
                    }
                }
                match best {
                    Some((take, re)) => {
                        sets.push((re, order[pos..pos + take].to_vec()));
                        pos += take;
                    }
                    None => pos += 1,
                }
            }
            sets
        })
    }
}

/// Scriptlet rules as `Engine::build` collects them.
#[derive(Default)]
struct ScriptletRules {
    calls: Vec<Vec<String>>,
    index: HashMap<Vec<String>, u32>,
    exclusions: Vec<Vec<String>>,
    excl_index: HashMap<Vec<String>, u32>,
    rules: BTreeMap<String, Vec<(u32, u32)>>,
    exceptions: BTreeMap<String, Vec<(Option<u32>, u32)>>,
    regexes: HashSet<String>,
    rejected: HashSet<String>,
}

impl ScriptletRules {
    /// A cosmetic or scriptlet filter. As uBO compiles them, its negated
    /// hostnames are exceptions there (which lift the call of every filter,
    /// except on user-excluded `skip` sites); `skip` is per-rule only.
    fn add_filter(&mut self, exception: bool, mut domains: DomainList, call: Vec<String>) {
        let exclude = std::mem::take(&mut domains.exclude);
        let skip = std::mem::take(&mut domains.skip);
        if !exception && !exclude.is_empty() {
            self.register(exclude.iter().chain(&skip));
            if exclude.iter().any(|m| matches!(m, DomainMatcher::Regex(r) if !self.regexes.contains(r))) {
                return;
            }
            self.add(
                true,
                DomainList {
                    include: exclude,
                    skip: skip.clone(),
                    ..Default::default()
                },
                call.clone(),
            );
        }
        domains.skip = skip;
        self.add(exception, domains, call);
    }

    /// Makes `matchers`' regex domains host keys a lookup can produce.
    fn register<'a>(&mut self, matchers: impl IntoIterator<Item = &'a DomainMatcher>) {
        for matcher in matchers {
            if let DomainMatcher::Regex(pattern) = matcher {
                if self.regexes.contains(pattern) || self.rejected.contains(pattern) {
                    continue;
                }
                if pattern.len() > DOMAIN_REGEX_LEN {
                    self.rejected.insert(pattern.clone());
                    continue;
                }
                let ok = regex::RegexBuilder::new(pattern)
                    .unicode(false)
                    .size_limit(DOMAIN_REGEX_SIZE)
                    .build()
                    .or_else(|e| match e {
                        regex::Error::Syntax(_) => regex::RegexBuilder::new(pattern)
                            .unicode(true)
                            .size_limit(DOMAIN_REGEX_SIZE)
                            .build(),
                        other => Err(other),
                    })
                    .is_ok();
                if ok {
                    self.regexes.insert(pattern.clone());
                } else {
                    self.rejected.insert(pattern.clone());
                }
            }
        }
    }

    fn intern_excl(&mut self, exclude: Vec<String>) -> u32 {
        if exclude.is_empty() {
            return 0;
        }
        *self.excl_index.entry(exclude.clone()).or_insert_with(|| {
            self.exclusions.push(exclude);
            self.exclusions.len() as u32
        })
    }

    fn add(&mut self, exception: bool, domains: DomainList, call: Vec<String>) {
        self.register(domains.include.iter().chain(&domains.exclude).chain(&domains.skip));
        let id = (!call[0].is_empty()).then(|| {
            *self.index.entry(call.clone()).or_insert_with(|| {
                self.calls.push(call);
                self.calls.len() as u32 - 1
            })
        });
        let mut keys: Vec<String> = domains.include.iter().map(key).collect();
        if domains.include.is_empty() {
            keys.push(String::new());
        }
        // An exclusion is the host key it matches; an invalid regex one is
        // `""`, which every host has, so it never widens a rule.
        let mut exclude: Vec<String> = domains
            .exclude
            .iter()
            .chain(&domains.skip)
            .map(|m| match m {
                DomainMatcher::Regex(r) if !self.regexes.contains(r) => String::new(),
                m => key(m),
            })
            .collect();
        exclude.sort_unstable();
        exclude.dedup();
        let excl_id = self.intern_excl(exclude);
        for k in keys {
            if exception {
                self.exceptions.entry(k).or_default().push((id, excl_id));
            } else if let Some(id) = id {
                self.rules.entry(k).or_default().push((id, excl_id));
            }
        }
    }

    fn finish(self) -> Scriptlets {
        let ancestors = self.rules.keys().chain(self.exceptions.keys()).any(|k| k.ends_with(">>"));
        let rules = Table::encode(true, self.rules.iter().map(|(k, rules)| {
            let mut value = Vec::new();
            put_varint(&mut value, rules.len());
            for &(id, excl_id) in rules {
                put_varint(&mut value, id as usize);
                put_varint(&mut value, excl_id as usize);
            }
            (k.as_str(), value)
        }));
        let exceptions = Table::encode(true, self.exceptions.iter().map(|(k, ids)| {
            let mut value = Vec::new();
            put_varint(&mut value, ids.len());
            for &(id, excl_id) in ids {
                put_varint(&mut value, id.map_or(0, |id| id as usize + 1));
                put_varint(&mut value, excl_id as usize);
            }
            (k.as_str(), value)
        }));
        let exclusions = Table::encode(false, self.exclusions.iter().map(|strs| {
            let mut value = Vec::new();
            put_strs(&mut value, strs);
            ("", value)
        }));
        let mut patterns: Vec<String> = self.regexes.into_iter().collect();
        patterns.sort_unstable();
        Scriptlets {
            generic_rules: OnceLock::new(),
            ancestors,
            patterns,
            regexes: OnceLock::new(),
            regex_caches: RefCell::new(Vec::new()),
            calls: Table::encode(false, self.calls.iter().map(|call| {
                let mut value = Vec::new();
                put_strs(&mut value, call);
                ("", value)
            })),
            rules,
            exceptions,
            exclusions,
        }
    }
}

fn put_varint(out: &mut Vec<u8>, mut n: usize) {
    while n >= 0x80 {
        out.push(n as u8 | 0x80);
        n >>= 7;
    }
    out.push(n as u8);
}

/// A count, then each string's length and bytes.
fn put_strs(out: &mut Vec<u8>, strs: &[String]) {
    put_varint(out, strs.len());
    for s in strs {
        put_varint(out, s.len());
        out.extend(s.as_bytes());
    }
}

/// Reads what `put_varint` and `put_strs` wrote; `None` once malformed.
struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn varint(&mut self) -> Option<usize> {
        let mut n = 0usize;
        for shift in (0..64).step_by(7) {
            let (&b, rest) = self.0.split_first()?;
            self.0 = rest;
            n |= ((b & 0x7f) as usize).checked_shl(shift)?;
            if b < 0x80 { return Some(n); }
        }
        None
    }

    fn bytes(&mut self) -> Option<&'a [u8]> {
        let len = self.varint()?;
        let (s, rest) = self.0.split_at_checked(len)?;
        self.0 = rest;
        Some(s)
    }

    fn str(&mut self) -> Option<&'a str> {
        std::str::from_utf8(self.bytes()?).ok()
    }

    fn strs(&mut self) -> Option<Vec<&'a str>> {
        (0..self.varint()?).map(|_| self.str()).collect()
    }

    /// A count, then that many items read by `item`.
    fn list<T>(&mut self, mut item: impl FnMut(&mut Self) -> Option<T>) -> Option<Vec<T>> {
        (0..self.varint()?).map(|_| item(self)).collect()
    }
}

/// The bytes an engine's tables are read from: built or copied in, or a
/// mapping of the engine file, which stays clean and out of the process's
/// footprint.
enum Blob {
    Owned(Vec<u8>),
    Mapped(memmap2::Mmap),
}

impl std::ops::Deref for Blob {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        match self {
            Blob::Owned(bytes) => bytes,
            Blob::Mapped(map) => map,
        }
    }
}

/// Read-only map from byte keys to byte values, in sorted key order.
/// Layout: u32 LE `n`, `n + 1` u32 LE offsets, optional filter, then entries, each a
/// varint key length, the key, and the value. Lookups binary-search in place.
struct Table {
    blob: Arc<Blob>,
    range: Range<usize>,
    filter_len: usize,
}

impl Table {
    // The first entry offset is zero in legacy tables. Large keyed tables
    // store an 8-bit-per-key membership filter before the entries, so a miss
    // usually costs one mapped read. Hits still require exact comparison.
    fn bucket(key: &str, len: usize) -> (usize, u8) {
        // FNV-1a must be identical across engine builds and architectures.
        let h = key.bytes().fold(2166136261u32, |h, b| (h ^ u32::from(b)).wrapping_mul(16777619));
        ((h >> 3) as usize % len, 1 << (h & 7))
    }

    fn encode<'a>(keyed: bool, entries: impl ExactSizeIterator<Item = (&'a str, Vec<u8>)>) -> Self {
        let n = entries.len();
        let filter_len = if keyed && n >= 32 { n } else { 0 };
        let mut ends = Vec::with_capacity(n + 1);
        ends.push(filter_len as u32);
        let mut data = vec![0; filter_len];
        for (key, value) in entries {
            if filter_len != 0 {
                let (byte, mask) = Self::bucket(key, filter_len);
                data[byte] |= mask;
            }
            put_varint(&mut data, key.len());
            data.extend(key.as_bytes());
            data.extend(value);
            ends.push(data.len() as u32);
        }
        let mut bytes = Vec::with_capacity(4 + 4 * ends.len() + data.len());
        bytes.extend((n as u32).to_le_bytes());
        for end in &ends {
            bytes.extend(end.to_le_bytes());
        }
        bytes.extend(data);
        Self { filter_len, range: 0..bytes.len(), blob: Arc::new(Blob::Owned(bytes)) }
    }

    fn parse(blob: &Arc<Blob>, range: Range<usize>) -> Result<Self, String> {
        let bytes = &blob[range.clone()];
        let malformed = || "engine: malformed scriptlets".to_string();
        let word = |at: usize| {
            bytes
                .get(at..at + 4)
                .map(|w| u32::from_le_bytes(w.try_into().unwrap()) as usize)
        };
        let n = word(0).ok_or_else(malformed)?;
        let header = 4 + 4 * (n + 1);
        if bytes.len() < header {
            return Err(malformed());
        }
        let end = |i: usize| word(4 + 4 * i).expect("header checked");
        let filter_len = end(0);
        if (filter_len != 0 && filter_len != n) || !(1..=n).all(|i| end(i - 1) <= end(i)) || header + end(n) != bytes.len() {
            return Err(malformed());
        }
        Ok(Self { blob: blob.clone(), range, filter_len })
    }

    fn bytes(&self) -> &[u8] {
        &self.blob[self.range.clone()]
    }

    fn len(&self) -> usize {
        u32::from_le_bytes(self.bytes()[..4].try_into().unwrap()) as usize
    }

    fn entry(&self, i: usize) -> Reader<'_> {
        let bytes = self.bytes();
        let base = 4 + 4 * (self.len() + 1);
        let end = |i: usize| u32::from_le_bytes(bytes[4 + 4 * i..8 + 4 * i].try_into().unwrap()) as usize;
        Reader(&bytes[base + end(i)..base + end(i + 1)])
    }

    /// Entry `i`'s key, and a reader at its value.
    fn key_value(&self, i: usize) -> (&[u8], Reader<'_>) {
        let mut entry = self.entry(i);
        let key = entry.varint().and_then(|len| entry.0.split_at_checked(len));
        key.map_or((&[][..], Reader(&[])), |(key, value)| (key, Reader(value)))
    }

    /// A reader at the value for `key`.
    fn get(&self, key: &str) -> Option<Reader<'_>> {
        let (mut lo, mut hi) = (0, self.len());
        if self.filter_len != 0 {
            let (byte, mask) = Self::bucket(key, self.filter_len);
            if self.bytes()[4 + 4 * (hi + 1) + byte] & mask == 0 {
                return None;
            }
        }
        while lo < hi {
            let mid = (lo + hi) / 2;
            let (k, value) = self.key_value(mid);
            match k.cmp(key.as_bytes()) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Some(value),
            }
        }
        None
    }

    /// Each `(id, excl_id)` pair stored under `key`.
    fn pairs(&self, key: &str) -> Vec<(u32, u32)> {
        self.get(key)
            .and_then(|mut r| r.list(|r| Some((r.varint()? as u32, r.varint()? as u32))))
            .unwrap_or_default()
    }
}

impl Scriptlets {
    /// Call `id`'s name and arguments; empty when it does not decode.
    fn call(&self, id: u32) -> Vec<&str> {
        self.reader(id).strs().unwrap_or_default()
    }

    /// Exclusion keys for `excl_id` (`0` = none).
    fn exclusion(&self, excl_id: u32) -> Vec<&str> {
        let Some(i) = excl_id.checked_sub(1).map(|i| i as usize) else {
            return Vec::new();
        };
        if i < self.exclusions.len() {
            self.exclusions.key_value(i).1.strs().unwrap_or_default()
        } else {
            Vec::new()
        }
    }

    fn is_excluded(&self, excl_id: u32, key_set: &HashSet<&str>) -> bool {
        excl_id != 0 && self.exclusion(excl_id).iter().any(|e| key_set.contains(e))
    }

    /// A reader at call `id`'s argument count.
    fn reader(&self, id: u32) -> Reader<'_> {
        let i = id as usize;
        if i < self.calls.len() { self.calls.key_value(i).1 } else { Reader(&[]) }
    }

    fn name(&self, id: u32) -> &str {
        let mut call = self.reader(id);
        call.varint().filter(|n| *n > 0).and_then(|_| call.str()).unwrap_or_default()
    }

    fn is_cosmetic(&self, id: u32) -> bool {
        matches!(self.name(id), "wbe:hide" | "wbe:css" | "wbe:procedural")
    }

    /// Appends `/regex/` keys for each regex domain `host` matches into `keys`.
    fn extend_regex_keys(&self, host: &str, keys: &mut Vec<String>) {
        let sets = self.regexes();
        if sets.is_empty() {
            return;
        }
        let mut caches = self.regex_caches.borrow_mut();
        let have = caches.len();
        if have < sets.len() {
            caches.extend(sets[have..].iter().map(|(re, _)| re.create_cache()));
        }
        let input = Input::new(host.as_bytes());
        for ((re, map), cache) in sets.iter().zip(caches.iter_mut()) {
            let mut patset = PatternSet::new(re.pattern_len());
            re.which_overlapping_matches_with(cache, &input, &mut patset);
            keys.extend(patset.iter().map(|i| format!("/{}/", self.patterns[map[i.as_usize()]])));
        }
    }

    fn build_generic_index(&self) -> GenericIndex {
        let mut unconditional_other = Vec::new();
        let mut unconditional_hides = Vec::new();
        let mut conditional = Vec::new();
        let mut excluded_by_key: HashMap<String, Vec<u32>> = HashMap::new();

        for (id, excl_id) in self.rules.pairs("") {
            let exclude = self.exclusion(excl_id);
            if exclude.is_empty() {
                if self.name(id) == "wbe:hide" {
                    unconditional_hides.push(id);
                } else {
                    unconditional_other.push(id);
                }
            } else if !exclude.iter().any(|e| e.is_empty()) {
                let idx = conditional.len() as u32;
                conditional.push((id, self.name(id) == "wbe:hide"));
                for e in exclude {
                    excluded_by_key.entry(e.to_owned()).or_default().push(idx);
                }
            }
        }

        unconditional_other.sort_unstable();
        unconditional_other.dedup();
        unconditional_hides.sort_unstable();
        unconditional_hides.dedup();
        let excluded_by_key = excluded_by_key
            .into_iter()
            .map(|(k, mut indices)| {
                indices.sort_unstable();
                indices.dedup();
                (k, indices.into_boxed_slice())
            })
            .collect();

        GenericIndex {
            unconditional_other: unconditional_other.into_boxed_slice(),
            unconditional_hides: unconditional_hides.into_boxed_slice(),
            conditional: conditional.into_boxed_slice(),
            excluded_by_key,
        }
    }

    /// Returns `(generic_ids, specific_ids, excepted, all_scriptlets_excepted)`.
    fn ids_for(
        &self,
        keys: &[String],
        site_cosmetic: bool,
        generic_hides: bool,
    ) -> (Vec<u32>, Vec<u32>, HashSet<u32>, bool) {
        let key_set: HashSet<&str> = keys.iter().map(String::as_str).collect();
        let mut excepted = HashSet::new();
        let mut all_scriptlets_excepted = false;
        for k in keys {
            for (id, excl_id) in self.exceptions.pairs(k) {
                if self.is_excluded(excl_id, &key_set) {
                    continue;
                }
                match id.checked_sub(1) {
                    None => all_scriptlets_excepted = true,
                    Some(id) => {
                        excepted.insert(id);
                    }
                }
            }
        }
        let generic = self.generic_rules.get_or_init(|| self.build_generic_index());
        let mut gen_ids = Vec::with_capacity(
            generic.unconditional_other.len()
                + if generic_hides { generic.unconditional_hides.len() } else { 0 }
                + generic.conditional.len(),
        );
        gen_ids.extend_from_slice(&generic.unconditional_other);
        if generic_hides {
            gen_ids.extend_from_slice(&generic.unconditional_hides);
        }
        if !generic.conditional.is_empty() {
            let mut excluded_indices: Vec<u32> = Vec::new();
            for k in keys {
                if let Some(indices) = generic.excluded_by_key.get(k.as_str()) {
                    excluded_indices.extend_from_slice(indices);
                }
            }
            if excluded_indices.is_empty() {
                for &(id, is_hide) in generic.conditional.iter() {
                    if generic_hides || !is_hide {
                        gen_ids.push(id);
                    }
                }
            } else {
                excluded_indices.sort_unstable();
                excluded_indices.dedup();
                let mut ex = excluded_indices.iter().copied().peekable();
                for (idx, &(id, is_hide)) in generic.conditional.iter().enumerate() {
                    if ex.next_if_eq(&(idx as u32)).is_some() {
                        continue;
                    }
                    if generic_hides || !is_hide {
                        gen_ids.push(id);
                    }
                }
            }
        }
        let mut spec_ids = Vec::new();
        for k in keys.iter().filter(|k| !k.is_empty()) {
            for (id, excl_id) in self.rules.pairs(k) {
                if !self.is_excluded(excl_id, &key_set) && (site_cosmetic || !self.is_cosmetic(id)) {
                    spec_ids.push(id);
                }
            }
        }
        let keep = |id: &u32| {
            !excepted.contains(id)
                && (!all_scriptlets_excepted
                    || matches!(self.name(*id), "wbe:hide" | "wbe:css" | "wbe:procedural" | "wbe:popup"))
        };
        gen_ids.retain(keep);
        gen_ids.sort_unstable();
        gen_ids.dedup();
        spec_ids.retain(keep);
        spec_ids.sort_unstable();
        spec_ids.dedup();
        (gen_ids, spec_ids, excepted, all_scriptlets_excepted)
    }

    /// `top`, the host of a subframe's top page, also selects `name>>` rules.
    /// `keys` must hold `host_keys(host)` on entry; this method may append
    /// regex and ancestor keys to it.
    fn lookup(&self, host: &str, keys: &mut Vec<String>, top: Option<&str>, site_cosmetic: bool, generic_hides: bool) -> Vec<(Vec<&str>, bool)> {
        self.extend_regex_keys(host, keys);
        if let Some(top) = top.filter(|_| self.ancestors) {
            keys.extend(host_keys(top).into_iter().skip(1).map(|k| k + ">>"));
        }
        let (gen_ids, spec_ids, excepted, all_scriptlets_excepted) = self.ids_for(keys, site_cosmetic, generic_hides);
        // Prioritize site-specific calls before generic calls under `LOOKUP_BUDGET`
        // so a bloated generic list cannot starve another list's site-specific rules.
        let mut budget = LOOKUP_BUDGET;
        let mut chosen = Vec::with_capacity(spec_ids.len() + gen_ids.len());
        let mut seen = HashSet::with_capacity(spec_ids.len() + gen_ids.len());
        for (id, generic) in spec_ids
            .into_iter()
            .map(|id| (id, false))
            .chain(gen_ids.into_iter().map(|id| (id, true)))
        {
            if !seen.insert(id) {
                continue;
            }
            let cost = self.reader(id).0.len().max(1);
            if cost > budget {
                continue;
            }
            budget -= cost;
            chosen.push((id, generic));
        }
        chosen.sort_unstable_by_key(|&(id, _)| id);
        let mut calls: Vec<(Vec<&str>, bool)> = chosen
            .into_iter()
            .map(|(id, generic)| (self.call(id), generic))
            .collect();
        // Pair matched response rules with Safari's player requests and watch mode.
        const REQUEST: &str = "trusted-youtube-player-request";
        if matches!(
            host,
            "youtube.com" | "www.youtube.com" | "youtube-nocookie.com" | "www.youtube-nocookie.com"
        )
            && !all_scriptlets_excepted
            && !excepted.iter().any(|id| self.call(*id).as_slice() == [REQUEST])
            && calls.iter().any(|(call, _)| {
                call.len() == 4
                    && matches!(
                        call[0],
                        "trusted-replace-fetch-response" | "trusted-replace-xhr-response"
                    )
                    && matches!(call[1], "\"adPlacements\"" | "\"adSlots\"")
                    && call[2] == "\"no_ads\""
            })
        {
            if !calls.iter().any(|(call, _)| call.as_slice() == [REQUEST]) {
                calls.push((vec![REQUEST], false));
            }
            let watch = [
                "set-constant",
                "ytcfg.data_.EXPERIMENT_FLAGS.web_streaming_watch",
                "false",
            ];
            if !calls.iter().any(|(call, _)| call == &watch) && !excepted.iter().any(|id| self.call(*id) == watch) {
                calls.push((watch.to_vec(), false));
            }
        }
        calls
    }
}

/// The host key a domain matcher selects: its filter text.
fn key(m: &DomainMatcher) -> String {
    m.text()
}

#[derive(PartialEq, Eq, Hash)]
enum StateTarget<'a> {
    Cookie(&'a str),
    LocalStorage(&'a str),
    SessionStorage(&'a str),
}

fn state_target<'a>(call: &[&'a str]) -> Option<StateTarget<'a>> {
    let key = *call.get(1)?;
    if key.is_empty() {
        return None;
    }
    match call[0] {
        "set-cookie"
        | "set-cookie-reload"
        | "trusted-set-cookie"
        | "trusted-set-cookie-reload"
        | "adg:set-cookie"
        | "adg:set-cookie-reload"
        | "adg:trusted-set-cookie"
        | "adg:trusted-set-cookie-reload" => Some(StateTarget::Cookie(key)),
        "set-local-storage-item"
        | "trusted-set-local-storage-item"
        | "adg:set-local-storage-item"
        | "adg:trusted-set-local-storage-item" => Some(StateTarget::LocalStorage(key)),
        "set-session-storage-item"
        | "trusted-set-session-storage-item"
        | "adg:set-session-storage-item"
        | "adg:trusted-set-session-storage-item" => Some(StateTarget::SessionStorage(key)),
        _ => None,
    }
}

/// `""`, the host and each parent, and the entity form (`label.*`) of each of
/// those that ends in the host's public suffix.
fn host_keys(host: &str) -> Vec<String> {
    let mut keys = Vec::with_capacity(8);
    keys.push(String::new());
    let suffix = crate::registrable_domain(host)
        .and_then(|r| r.split_once('.'))
        .map(|(_, s)| s);
    let mut rest = host;
    loop {
        keys.push(rest.to_string());
        if let Some(entity) = suffix
            .and_then(|s| rest.strip_suffix(s))
            .filter(|e| e.len() > 1)
        {
            keys.push(format!("{entity}*"));
        }
        match rest.split_once('.') {
            Some((_, parent)) => rest = parent,
            None => break,
        }
    }
    keys
}

/// Authority host of an `http`/`https` (or `blob:http`/`blob:https`) URL,
/// stripped of userinfo, numeric port, and one trailing DNS root dot.
/// Non-HTTP(S) URLs and hosts over 253 bytes return `""`.
fn host_of(url: &str) -> &str {
    let url = if url.get(..5).is_some_and(|p| p.eq_ignore_ascii_case("blob:")) {
        &url[5..]
    } else {
        url
    };
    let Some((scheme, rest)) = url.split_once("://") else {
        return "";
    };
    if !(scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https")) {
        return "";
    }
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let host = &rest[..end];
    let host = host.rsplit_once('@').map_or(host, |(_, h)| h);
    let host = host
        .rsplit_once(':')
        .filter(|(_, p)| p.bytes().all(|b| b.is_ascii_digit()))
        .map_or(host, |(h, _)| h);
    let host = host.strip_suffix('.').unwrap_or(host);
    if host.len() > MAX_HOST_LEN { "" } else { host }
}

/// `url` with one trailing root dot removed from its host so `site.com./p`
/// matches rules written for `site.com/p`.
fn without_root_dot(url: &str) -> Cow<'_, str> {
    let host = host_of(url);
    if host.is_empty() {
        return Cow::Borrowed(url);
    }
    let end = host.as_ptr() as usize - url.as_ptr() as usize + host.len();
    match url.get(end..).and_then(|s| s.strip_prefix('.')) {
        Some(rest) => Cow::Owned([&url[..end], rest].concat()),
        None => Cow::Borrowed(url),
    }
}

impl Engine {
    /// `lines` are uBO-syntax cosmetic, procedural, and scriptlet rules.
    pub fn build(lines: &[String]) -> Self {
        let mut scriptlets = ScriptletRules::default();
        let mut popups = ScriptletRules::default();
        let mut page_rules = Vec::new();
        for line in lines {
            match crate::parse_line(line, Default::default()) {
                ParsedLine::Rule(Rule::Cosmetic(r)) => {
                    let call = match (r.body, r.matches_path) {
                        (CosmeticBody::Style(css), _) => vec!["wbe:css".into(), css],
                        (CosmeticBody::Hide(selector), None) => match placeholder_hide_css(&selector) {
                            Some(css) => vec!["wbe:css".into(), css],
                            None => vec!["wbe:hide".into(), selector],
                        },
                        (CosmeticBody::Hide(selector) | CosmeticBody::Procedural(selector), path) => {
                            let Ok(mut filter) = crate::parse::cosmetic::procedural(&selector) else { continue };
                            if path.is_none() {
                                if let Some(css) = plain_important_style(&filter) {
                                    scriptlets.add_filter(r.exception, r.domains, vec!["wbe:css".into(), css]);
                                    continue;
                                }
                            }
                            if let Some(path) = path {
                                filter["selector"].as_array_mut().unwrap().insert(0, serde_json::json!({"type":"matches-path", "arg":path}));
                            }
                            vec!["wbe:procedural".into(), filter.to_string()]
                        }
                    };
                    scriptlets.add_filter(r.exception, r.domains, call);
                }
                // uBO drops a scriptlet exception whose hostnames are all negated.
                ParsedLine::Rule(Rule::Scriptlet(r)) if r.exception && r.domains.include.is_empty() && !r.domains.exclude.is_empty() => {}
                ParsedLine::Rule(Rule::Scriptlet(r)) => {
                    let call = std::iter::once(r.name).chain(r.args).collect();
                    scriptlets.add_filter(r.exception, r.domains, call);
                }
                // `@@...$doc,popup` is both a popup allow and a page exception.
                ParsedLine::Rule(Rule::Network(r)) if r.types.contains(crate::ast::ResourceTypes::POPUP) || r.exception && !r.scope.is_empty() => {
                    if let Some(rule) = popup_rule(&r).ok().filter(|_| r.types.contains(crate::ast::ResourceTypes::POPUP)) {
                        // Network allow rules are candidates, not cosmetic exceptions.
                        // An allow keeps its opener domains: indexed for every
                        // opener, uBO's `@@$popup,domain=datanodes.to` allowed
                        // every popup on every site (#1072). Safari's tab event
                        // names the opener tab, so a frame-only allow can miss.
                        popups.add(false, r.from.clone(), rule.into_call());
                    }
                    if r.exception && !r.scope.is_empty() { page_rules.push(r); }
                }
                _ => {},
            }
        }
        // As uBO, a `$badfilter` cancels the identical filter (the compiler
        // routes both here).
        let mut ctx = crate::compile::network::Context::default();
        page_rules.iter().for_each(|r| ctx.add(r));
        let mut pages = ScriptletRules::default();
        for r in page_rules.into_iter().flat_map(|r| crate::compile::network::surviving(&ctx, *r)) {
            if let Some((domains, call)) = page_exception(&r) {
                pages.register(r.to.include.iter().chain(&r.to.exclude));
                pages.add(false, domains, call);
            }
        }
        Self {
            scriptlets: scriptlets.finish(),
            popups: popups.finish(),
            pages: pages.finish(),
            popup_regexes: Default::default(),
            page_regexes: Default::default(),
        }
    }

    /// The runtime tables, each length-prefixed.
    pub fn serialize(&self) -> Vec<u8> {
        let mut out = Vec::new();
        for index in [&self.scriptlets, &self.popups, &self.pages] {
            for table in [&index.calls, &index.rules, &index.exceptions, &index.exclusions] {
                put(&mut out, table.bytes());
            }
            let patterns: std::collections::BTreeSet<_> = index.patterns.iter().collect();
            put(&mut out, &serde_json::to_vec(&patterns).expect("regex patterns serialize"));
            out.push(u8::from(index.ancestors));
        }
        out
    }

    pub fn deserialize(bytes: &[u8]) -> Result<Self, String> {
        Self::load(Arc::new(Blob::Owned(bytes.to_vec())), 0)
    }

    /// Maps the engine that starts `offset` bytes into the file at `path`.
    /// The file must not be written while the engine is open; publishers
    /// replace it by rename, which leaves the mapping intact.
    pub fn open(path: &std::path::Path, offset: usize) -> Result<Self, String> {
        let file = std::fs::File::open(path).map_err(|e| format!("engine: {e}"))?;
        // SAFETY: the file is never modified in place (see above).
        let map = unsafe { memmap2::Mmap::map(&file) }.map_err(|e| format!("engine: {e}"))?;
        Self::load(Arc::new(Blob::Mapped(map)), offset)
    }

    /// The engine serialized in `blob` from `offset`, reading its tables in place.
    fn load(blob: Arc<Blob>, offset: usize) -> Result<Self, String> {
        let bytes = &blob[..];
        let mut at = offset;
        let mut index = || -> Result<Scriptlets, String> {
            let mut take = || -> Result<Range<usize>, String> {
                let len = bytes
                    .get(at..at + 4)
                    .map(|w| u32::from_le_bytes(w.try_into().unwrap()) as usize)
                    .ok_or("engine: truncated")?;
                let section = at + 4..at + 4 + len;
                bytes.get(section.clone()).ok_or("engine: truncated")?;
                at = section.end;
                Ok(section)
            };
            let (calls, rules, exceptions, exclusions) = (
                Table::parse(&blob, take()?)?,
                Table::parse(&blob, take()?)?,
                Table::parse(&blob, take()?)?,
                Table::parse(&blob, take()?)?,
            );
            let patterns = serde_json::from_slice::<Vec<String>>(&bytes[take()?]).map_err(|e| e.to_string())?;
            let ancestors = match bytes.get(at) {
                Some(0) => false,
                Some(1) => true,
                Some(_) => return Err("engine: malformed ancestors".into()),
                None => return Err("engine: truncated".into()),
            };
            at += 1;
            Ok(Scriptlets {
                calls,
                generic_rules: OnceLock::new(),
                ancestors,
                rules,
                exceptions,
                exclusions,
                patterns,
                regexes: OnceLock::new(),
                regex_caches: RefCell::new(Vec::new()),
            })
        };
        let (scriptlets, popups, pages) = (index()?, index()?, index()?);
        if at != bytes.len() {
            return Err("engine: trailing bytes".into());
        }
        Ok(Self {
            scriptlets,
            popups,
            pages,
            popup_regexes: Default::default(),
            page_regexes: Default::default(),
        })
    }

    /// The scopes of the page exceptions that apply to the page at `url`,
    /// whether any non-`$genericblock` page exception on `host` depends on
    /// the URL (`url_scoped`), and whether any `$document` exception on `host`
    /// depends on the URL (`document_by_url`).
    /// `keys` must hold `host_keys(host)` on entry; this method may append
    /// regex and label keys to it.
    fn page_scope(&self, url: &str, host: &str, keys: &mut Vec<String>) -> (ExceptionScope, bool, bool) {
        self.pages.extend_regex_keys(host, keys);
        keys.extend(host.split('.').map(|label| format!("|{label}")));
        let url = without_root_dot(url);
        let url = url.as_ref();
        let lowered = url.to_ascii_lowercase();
        let mut literals = LiteralSearch::new(lowered.as_bytes());
        let mut regexes = self.page_regexes.borrow_mut();
        let mut match_budget = MATCH_BUDGET;
        let mut scope = ExceptionScope::empty();
        let mut url_scoped = false;
        let mut document_by_url = false;
        let (gen_ids, spec_ids, _, _) = self.pages.ids_for(keys, true, true);
        let key_set: HashSet<&str> = keys.iter().map(String::as_str).collect();
        let mut seen = HashSet::with_capacity(spec_ids.len() + gen_ids.len());
        for id in spec_ids.into_iter().chain(gen_ids) {
            if !seen.insert(id) { continue; }
            let mut call = self.pages.reader(id);
            let (Some(7), Some(_), Some(bits), Some(case), Some(needle), Some(pattern), Some(to), Some(not_to)) =
                (call.varint(), call.bytes(), call.str(), call.bytes(), call.bytes(), call.str(), call.str(), call.str()) else { continue };
            let bits = ExceptionScope::from_bits_truncate(bits.parse().unwrap_or(0));
            let has = |k: &str| key_set.contains(k);
            if !to.is_empty() && !to.split('\n').any(has) || !not_to.is_empty() && not_to.split('\n').any(has) { continue; }
            document_by_url |= pattern != ".*" && bits.contains(ExceptionScope::DOC);
            if scope.contains(bits) { continue; }
            if pattern != ".*" {
                // Even a miss can match another URL on this host, including a URL in its query.
                url_scoped |= bits != ExceptionScope::GENERICBLOCK;
                if !literals.holds(needle) { continue; }
                if !spend_match(&mut match_budget, pattern, url.len()) { break; }
                if !regexes.is_match(id, pattern, case != b"1", url.as_bytes()) { continue; }
            }
            scope |= bits;
        }
        (scope, url_scoped, document_by_url)
    }

    /// Normal page URLs return cosmetics and scriptlets. Internal
    /// `wbe-popup-https://opener/path#https://target/` URIs ask the same engine
    /// for a popup verdict while retaining the opener host for native site state.
    pub fn lookup(&self, url: &str) -> PagePayload {
        self.lookup_frame(url, None)
    }

    /// `lookup` for a frame embedded in `top_url`: scriptlets scoped to an
    /// ancestor (`name>>`) also apply. Safari names only the top page, so an
    /// intermediate frame's host is not an ancestor here.
    pub fn lookup_frame(&self, url: &str, top_url: Option<&str>) -> PagePayload {
        if let Some((source, target)) = url.strip_prefix("wbe-popup-").and_then(|query| query.split_once('#')) {
            let host = host_of(source).to_ascii_lowercase();
            let mut keys = host_keys(&host);
            let base_len = keys.len();
            let (scope, _, _) = self.page_scope(source, &host, &mut keys);
            keys.truncate(base_len);
            let blocked = !scope.contains(ExceptionScope::DOC)
                && self.blocks_popup(&host, &mut keys, target, scope.contains(ExceptionScope::GENERICBLOCK));
            return PagePayload { hide: vec![], styles: vec![], procedural: vec![], scriptlets: vec![], generic_scriptlets: vec![], generichide: false, url_scoped: true, scriptlets_host_wide: false, popup_blocked: Some(blocked) };
        }
        let host = host_of(url).to_ascii_lowercase();
        let mut keys = host_keys(&host);
        let base_len = keys.len();
        let (scope, url_scoped, document_by_url) = self.page_scope(url, &host, &mut keys);
        let specific_off = scope.contains(ExceptionScope::SHIDE);
        let generic_off = scope.contains(ExceptionScope::GHIDE);
        let document = scope.contains(ExceptionScope::DOC);
        let elemhide = scope.intersects(ExceptionScope::DOC | ExceptionScope::EHIDE);
        let calls = if document { Vec::new() } else {
            keys.truncate(base_len);
            let top = top_url.map(|t| host_of(t).to_ascii_lowercase());
            self.scriptlets.lookup(&host, &mut keys, top.as_deref(), !specific_off, !generic_off)
        };
        let (mut hide, mut styles, mut procedural, mut scriptlets, mut generic_scriptlets) = (Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new());
        // Keep only one cookie/storage setter per target key so overlapping lists
        // (for example uBlock + AdGuard Cookie Notices on threads.com, #1303)
        // cannot overwrite each other and trigger an endless reload loop.
        let mut state_owners: HashMap<StateTarget<'_>, (usize, bool)> = HashMap::new();
        for (call, generic) in calls {
            let list = match call[0] {
                "wbe:hide" => &mut hide,
                "wbe:css" => &mut styles,
                "wbe:procedural" => &mut procedural,
                _ => {
                    if let Some(target) = state_target(&call) {
                        if let Some(&(idx, owner_generic)) = state_owners.get(&target) {
                            if owner_generic && !generic {
                                scriptlets[idx] = call.into_iter().map(str::to_owned).collect();
                                state_owners.insert(target, (idx, false));
                                generic_scriptlets.retain(|&i| i != idx);
                            }
                            continue;
                        }
                        state_owners.insert(target, (scriptlets.len(), generic));
                    }
                    if generic {
                        generic_scriptlets.push(scriptlets.len());
                    }
                    scriptlets.push(call.into_iter().map(str::to_owned).collect());
                    continue;
                }
            };
            if !elemhide { list.push(call[1].to_owned()); }
        }
        hide.sort_unstable();
        PagePayload { hide, styles, procedural, scriptlets, generic_scriptlets, generichide: elemhide || generic_off, url_scoped, scriptlets_host_wide: !document_by_url, popup_blocked: None }
    }
    fn blocks_popup(&self, host: &str, keys: &mut Vec<String>, target: &str, genericblock: bool) -> bool {
        // As uBO, data: and blob: targets are tested too; about:blank is where
        // every popup starts, before it reaches its URL.
        if !["http://", "https://", "blob:", "data:"].iter().any(|p| target.starts_with(p)) { return false; }
        let target = without_root_dot(target);
        let target = target.as_ref();
        let target_host = host_of(target).to_ascii_lowercase();
        let site = |h: &str| crate::registrable_domain(h).map_or_else(|| h.to_string(), str::to_string);
        let third = site(host) != site(&target_host);
        let lowered = target.to_ascii_lowercase();
        let mut literals = LiteralSearch::new(lowered.as_bytes());
        let mut regexes = self.popup_regexes.borrow_mut();
        let mut match_budget = MATCH_BUDGET;
        let mut block = false;
        let mut allow = false;
        let mut important_block = false;
        let mut important_allow = false;
        self.popups.extend_regex_keys(host, keys);
        let (gen_ids, spec_ids, _, _) = self.popups.ids_for(keys, true, true);
        let mut seen = HashSet::with_capacity(spec_ids.len() + gen_ids.len());
        for id in spec_ids.into_iter().chain(gen_ids) {
            if !seen.insert(id) { continue; }
            // Read only as far as each check needs.
            let mut call = self.popups.reader(id);
            let (Some(4), Some(_), Some(flags), Some(needle)) = (call.varint(), call.bytes(), call.bytes(), call.bytes()) else { continue };
            let &[allows, generic, important, match_case, party] = flags else { continue };
            let party_ok = match PARTIES.get(party.wrapping_sub(b'0') as usize) {
                Some(Party::Any) => true,
                Some(Party::First) => !third,
                Some(Party::Third) => third,
                Some(Party::StrictFirst) => host == target_host,
                Some(Party::StrictThird) => host != target_host,
                None => false,
            };
            if !party_ok || !literals.holds(needle) { continue; }
            let Some(pattern) = call.str() else { continue };
            if !spend_match(&mut match_budget, pattern, target.len()) { break; }
            if !regexes.is_match(id, pattern, match_case != b'1', target.as_bytes()) { continue; }
            match (allows == b'1', important == b'1') {
                (false, false) => block |= !(genericblock && generic == b'1'),
                (true, false) => allow = true,
                (false, true) => important_block = true, (true, true) => important_allow = true,
            }
        }
        !important_allow && (important_block || (block && !allow))
    }

}

/// A popup filter as the runtime matches it.
pub(crate) struct PopupRule {
    allow: bool,
    generic: bool,
    important: bool,
    match_case: bool,
    party: Party,
    pattern: String,
}

/// Popup flags store the party as its index here.
const PARTIES: [Party; 5] = [Party::Any, Party::First, Party::Third, Party::StrictFirst, Party::StrictThird];

impl PopupRule {
    /// The rule as a call: `wbe:popup`; flags `allow`, `generic`,
    /// `important`, `match_case` as `0`/`1` and the party's index; the
    /// literal every match contains; the pattern.
    fn into_call(self) -> Vec<String> {
        let party = PARTIES.iter().position(|p| *p == self.party).expect("every party is listed");
        let flags = [self.allow, self.generic, self.important, self.match_case].map(|f| if f { '1' } else { '0' });
        let flags = flags.iter().collect::<String>() + &party.to_string();
        let needle = required_literal(&self.pattern);
        vec!["wbe:popup".into(), flags, needle, self.pattern]
    }
}

/// The longest literal, lowercased, that every match of `pattern` contains.
/// `pattern` is `url_filter` output, joined with `|` when a trailing `^`
/// compiles to `X[sep]|X$`. Each top-level branch is scanned on its own and
/// a literal contained in every branch is kept; anything this does not follow
/// yields `""`, which every URL contains.
fn required_literal(pattern: &str) -> String {
    let literals: Vec<String> = top_level_branches(pattern).into_iter().map(branch_literal).collect();
    let Some(shortest) = literals.iter().min_by_key(|l| l.len()) else {
        return String::new();
    };
    if !shortest.is_empty() && literals.iter().all(|l| l.contains(shortest.as_str())) {
        shortest.clone()
    } else {
        String::new()
    }
}

/// `pattern` split at each `|` outside an escape, a character class, or a group.
fn top_level_branches(pattern: &str) -> Vec<&str> {
    let (mut out, mut start, mut depth, mut class) = (Vec::new(), 0, 0usize, false);
    let mut chars = pattern.char_indices();
    while let Some((i, c)) = chars.next() {
        match c {
            '\\' => { chars.next(); }
            '[' if !class => {
                class = true;
                if matches!(chars.clone().next(), Some((_, '^'))) { chars.next(); }
                // The first character of a class is literal, `]` included.
                if matches!(chars.clone().next(), Some((_, c)) if c != '\\') { chars.next(); }
            }
            ']' if class => class = false,
            '(' if !class => depth += 1,
            ')' if !class => depth = depth.saturating_sub(1),
            '|' if !class && depth == 0 => { out.push(&pattern[start..i]); start = i + 1; }
            _ => {}
        }
    }
    out.push(&pattern[start..]);
    out
}

fn branch_literal(pattern: &str) -> String {
    let (mut best, mut run) = (String::new(), String::new());
    let mut depth = 0usize;
    let mut chars = pattern.chars();
    while let Some(c) = chars.next() {
        let literal = match c {
            '\\' => match chars.next() {
                Some(e) if e.is_ascii_punctuation() => Some(e),
                Some('d' | 'D' | 'w' | 'W' | 's' | 'S' | 'b' | 'B') => None,
                _ => return String::new(),
            },
            '[' => {
                let mut first = true;
                loop {
                    match chars.next() {
                        Some('\\') => { chars.next(); }
                        Some('^') if first => continue,
                        Some(']') if !first => break,
                        Some('[') | None => return String::new(),
                        _ => {}
                    }
                    first = false;
                }
                None
            }
            '(' => { depth += 1; None }
            ')' => { depth = depth.saturating_sub(1); None }
            '|' if depth == 0 => return String::new(),
            '|' => None,
            // The character before an optional quantifier is not required.
            '*' | '?' => { run.pop(); None }
            '{' => {
                run.pop();
                if !chars.by_ref().any(|c| c == '}') { return String::new(); }
                None
            }
            c if c.is_ascii() && !matches!(c, '.' | '^' | '$' | '+' | '}') => Some(c),
            _ => None,
        };
        match literal {
            Some(c) if depth == 0 => run.push(c.to_ascii_lowercase()),
            _ => {
                if run.len() > best.len() { best = std::mem::take(&mut run); }
                run.clear();
            }
        }
    }
    if run.len() > best.len() { run } else { best }
}

/// Bounded literal prefilter over a lowercased URL using rarest-byte `memchr`.
struct LiteralSearch<'a> {
    url: &'a [u8],
    counts: [usize; 256],
    counted: bool,
    budget: usize,
}

impl<'a> LiteralSearch<'a> {
    fn new(url: &'a [u8]) -> Self {
        Self {
            url,
            counts: [0; 256],
            counted: false,
            budget: LITERAL_BUDGET,
        }
    }

    fn holds(&mut self, needle: &[u8]) -> bool {
        if needle.is_empty() {
            return true;
        }
        if needle.len() > self.url.len() || self.budget == 0 {
            return false;
        }
        if !self.counted {
            for &b in self.url {
                self.counts[b as usize] += 1;
            }
            self.counted = true;
        }
        let Some((pos, &rare)) = needle
            .iter()
            .enumerate()
            .min_by_key(|(_, &b)| self.counts[b as usize])
        else {
            return true;
        };
        let occ = self.counts[rare as usize];
        if occ == 0 {
            return false;
        }
        let cost = occ
            .saturating_mul(1 + needle.len() / 64)
            .saturating_add(self.url.len() / 64)
            .max(1);
        if cost > self.budget {
            self.budget = 0;
            return false;
        }
        self.budget -= cost;
        let tail_start = pos;
        let tail_end = self.url.len() - needle.len() + pos + 1;
        let prefix = &needle[..pos];
        let suffix = &needle[pos + 1..];
        memchr::memchr_iter(rare, &self.url[tail_start..tail_end]).any(|rel| {
            let at = tail_start + rel;
            self.url[at - pos..at] == *prefix && self.url[at + 1..].starts_with(suffix)
        })
    }
}

/// Popup matching uses the same URL compiler and source-domain index as the
/// rest of the engine. Unsupported constraints never become broader blocks.
pub(crate) fn popup_rule(r: &crate::ast::NetworkRule) -> Result<PopupRule, String> {
    use crate::ast::NetworkAction;
    if !matches!(r.action, NetworkAction::Block) {
        return Err("popup: unsupported action".into());
    }
    if !r.top.is_empty() {
        return Err("popup: unsupported top-level page constraint".into());
    }
    // `domain=` and party are judged against the opener tab, as uBO does
    // when it cannot tell which frame opened the popup.
    let constrained = !r.to.is_empty() || !r.denyallow.is_empty()
        || !r.method.include.is_empty() || !r.method.exclude.is_empty()
        || !r.runtime_only_options.is_empty();
    if constrained && !r.exception { return Err("popup: unsupported destination, method or response constraint".into()); }
    let pattern = match crate::compile::regex::url_filter(&r.pattern) {
        Some(p) if !constrained => p.join("|"),
        _ if r.exception => ".*".into(), // conservative allow, never a broader block
        _ => return Err("popup: unsupported URL pattern".into()),
    };
    Ok(PopupRule { pattern, allow: r.exception, important: r.important,
        match_case: r.match_case, party: r.party, generic: r.from.include.is_empty() })
}

fn put(out: &mut Vec<u8>, section: &[u8]) {
    out.extend((section.len() as u32).to_le_bytes());
    out.extend(section);
}

/// A page exception (`@@...$ghide` and the like) as the host keys it is
/// indexed under and its call: `wbe:page`; the scope bits; `1` when the
/// pattern is case-sensitive; the literal every match contains; the URL
/// pattern, `.*` when the keys already prove it; then the `to=` hostnames
/// one of which the page must have, and those it must not, each joined by
/// newlines.
///
/// As uBO's `matchRequestReverse`, the page is the request and its own
/// context: `domain=` and `to=` both name the page's host, it is first-party
/// to itself, and request types (`$ghide,xhr`) do not narrow the page
/// exception. A filter that modifies (`$csp`, `$removeparam`, ...) or needs
/// a method, DNS or headers never excepts a page.
fn page_exception(r: &NetworkRule) -> Option<(DomainList, Vec<String>)> {
    let scope = r.scope & (ExceptionScope::GHIDE | ExceptionScope::EHIDE | ExceptionScope::SHIDE
        | ExceptionScope::DOC | ExceptionScope::GENERICBLOCK);
    if scope.is_empty() || !matches!(r.action, NetworkAction::Block)
        || matches!(r.party, Party::Third | Party::StrictThird)
        || !r.method.include.is_empty() || !r.method.exclude.is_empty()
        || !r.runtime_only_options.is_empty()
    {
        return None;
    }
    let mut pattern = crate::compile::regex::url_filter(&r.pattern)?.join("|");
    let mut domains = r.from.clone();
    if domains.include.is_empty() {
        // `||host^...` pages are the host and its subdomains; `||label.x...`
        // pages have that label.
        if let Some((host, rest)) = crate::compile::network::split_host(&r.pattern).filter(|(_, rest)| rest.starts_with(['^', '/'])) {
            if rest == "^" && !r.pattern.right_anchored { pattern = ".*".into(); }
            domains.include.push(DomainMatcher::Hostname(host));
        } else if let Some((label, _)) = (r.pattern.kind == crate::ast::PatternKind::Hostname)
            .then(|| r.pattern.body.split_once('.')).flatten()
            .filter(|(l, _)| !l.is_empty() && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
        {
            domains.include.push(DomainMatcher::Hostname(format!("|{}", label.to_ascii_lowercase())));
        }
    }
    let keys = |list: &[DomainMatcher]| list.iter().map(key).collect::<Vec<_>>().join("\n");
    let not_to = r.to.exclude.iter().map(key).chain(r.denyallow.iter().cloned()).collect::<Vec<_>>().join("\n");
    let call = vec!["wbe:page".into(), scope.bits().to_string(), if r.match_case { "1" } else { "0" }.into(),
        required_literal(&pattern), pattern, keys(&r.to.include), not_to];
    Some((domains, call))
}

/// Lowers a plain CSS `:style(...)` rule whose declarations are all `!important`
/// to a USER-origin stylesheet rule (`wbe:css`), bypassing page CSP and avoiding
/// `procedural.js` / MutationObserver overhead. Non-`!important` styles stay in
/// `procedural.js` because USER normal rules lose to author stylesheets, and SVG
/// `d: path(...)` stays there because WebKit has no CSS `d` property (#1122).
fn plain_important_style(filter: &serde_json::Value) -> Option<String> {
    let ops = filter.get("selector")?.as_array()?;
    if ops.len() != 1 || ops[0].get("type")?.as_str()? != "css-selector" {
        return None;
    }
    let action = filter.get("action")?;
    if action.get("type")?.as_str()? != "style" {
        return None;
    }
    let sel = ops[0].get("arg")?.as_str()?.trim();
    let decls = action.get("arg")?.as_str()?.trim();
    if sel.is_empty()
        || sel.starts_with(['>', '+', '~'])
        || decls.is_empty()
        || decls.contains(['{', '}', '<', '>'])
        || decls.to_ascii_lowercase().contains("expression(")
    {
        return None;
    }
    let mut parts = Vec::new();
    let mut start = 0;
    let mut quote: Option<u8> = None;
    let mut depth: u32 = 0;
    let bytes = decls.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if let Some(q) = quote {
            if b == q {
                quote = None;
            }
            continue;
        }
        match b {
            b'"' | b'\'' => quote = Some(b),
            b'(' => depth += 1,
            b')' => depth = depth.checked_sub(1)?,
            b';' if depth == 0 => {
                parts.push(&decls[start..i]);
                start = i + 1;
            }
            _ => {}
        }
    }
    if quote.is_some() || depth != 0 {
        return None;
    }
    parts.push(&decls[start..]);
    let mut count = 0;
    for raw in parts {
        let decl = raw.trim();
        if decl.is_empty() {
            continue;
        }
        let (prop, val) = decl.split_once(':')?;
        let prop = prop.trim();
        let val = val.trim();
        if prop.is_empty() || val.is_empty() {
            return None;
        }
        if prop.eq_ignore_ascii_case("d")
            && val.len() >= 5
            && val.is_char_boundary(5)
            && val[..5].eq_ignore_ascii_case("path(")
        {
            return None;
        }
        if val.len() < 10 {
            return None;
        }
        let imp_start = val.len() - 9;
        if !val.is_char_boundary(imp_start) || !val[imp_start..].eq_ignore_ascii_case("important") {
            return None;
        }
        let before_bang = val[..imp_start].trim_end().strip_suffix('!')?;
        if before_bang.trim().is_empty() {
            return None;
        }
        count += 1;
    }
    (count > 0).then(|| format!("{sel} {{ {decls} }}"))
}

/// WebKit ignores `display: none` on `::placeholder` (CSS Pseudo-Elements L4),
/// so hides targeting `::placeholder` or `::-webkit-input-placeholder` lower to
/// USER-origin CSS rules with properties WebKit honors (#1222). Mixed selector
/// lists split cleanly so ordinary selectors keep `display: none !important;`.
fn placeholder_hide_css(selector: &str) -> Option<String> {
    if !selector.as_bytes().windows(2).any(|w| w == b"::") {
        return None;
    }
    let mut normal = Vec::new();
    let mut placeholder = Vec::new();
    let mut start = 0;
    let mut quote: Option<u8> = None;
    let mut paren: usize = 0;
    let mut bracket: usize = 0;
    let bytes = selector.as_bytes();
    let mut i = 0;
    fn push_part<'a>(raw: &'a str, normal: &mut Vec<&'a str>, placeholder: &mut Vec<&'a str>) {
        let part = raw.trim();
        if part.is_empty() {
            return;
        }
        if targets_placeholder_pseudo(part) {
            placeholder.push(part);
        } else {
            normal.push(part);
        }
    }
    while i < bytes.len() {
        let b = bytes[i];
        if let Some(q) = quote {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
            i += 1;
            continue;
        }
        match b {
            b'\\' => {
                i += 2;
                continue;
            }
            b'"' | b'\'' => quote = Some(b),
            b'(' => paren += 1,
            b')' => paren = paren.saturating_sub(1),
            b'[' => bracket += 1,
            b']' => bracket = bracket.saturating_sub(1),
            b',' if paren == 0 && bracket == 0 => {
                push_part(&selector[start..i], &mut normal, &mut placeholder);
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    push_part(&selector[start..], &mut normal, &mut placeholder);
    if placeholder.is_empty() {
        return None;
    }
    const PLACEHOLDER_DECLS: &str = "opacity: 0 !important; visibility: hidden !important; color: transparent !important;";
    let mut rules = Vec::new();
    if !normal.is_empty() {
        rules.push(format!("{} {{ display: none !important; }}", normal.join(", ")));
    }
    rules.push(format!("{} {{ {PLACEHOLDER_DECLS} }}", placeholder.join(", ")));
    Some(rules.join("\n"))
}

fn targets_placeholder_pseudo(selector: &str) -> bool {
    let bytes = selector.as_bytes();
    let mut quote: Option<u8> = None;
    let mut paren: usize = 0;
    let mut bracket: usize = 0;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if let Some(q) = quote {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
            i += 1;
            continue;
        }
        match b {
            b'\\' => {
                i += 2;
                continue;
            }
            b'"' | b'\'' => quote = Some(b),
            b'(' => paren += 1,
            b')' => paren = paren.saturating_sub(1),
            b'[' => bracket += 1,
            b']' => bracket = bracket.saturating_sub(1),
            b':' if paren == 0 && bracket == 0 && bytes.get(i + 1) == Some(&b':') => {
                let name_start = i + 2;
                let mut name_end = name_start;
                while name_end < bytes.len()
                    && (bytes[name_end].is_ascii_alphanumeric() || bytes[name_end] == b'-' || bytes[name_end] == b'_')
                {
                    name_end += 1;
                }
                let name = &selector[name_start..name_end];
                if name.eq_ignore_ascii_case("placeholder")
                    || name.eq_ignore_ascii_case("-webkit-input-placeholder")
                {
                    return true;
                }
                i = name_end;
                continue;
            }
            _ => {}
        }
        i += 1;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mapped_membership_filter_preserves_hits_and_rejects_collisions() {
        let keys: Vec<_> = (0..512).map(|i| format!("host{i:04}.org")).collect();
        let table = Table::encode(true, keys.iter().map(|key| (key.as_str(), key.as_bytes().to_vec())));
        let parsed = Table::parse(&table.blob, table.range.clone()).unwrap();
        assert_eq!(parsed.filter_len, keys.len());
        for key in keys {
            assert_eq!(parsed.get(&key).unwrap().0, key.as_bytes());
            assert!(parsed.get(&format!("{key}.other")).is_none());
        }
    }

    fn lines(text: &str) -> Vec<String> { text.lines().map(str::to_owned).collect() }
    fn roundtrip(rules: &str) -> Engine { Engine::deserialize(&Engine::build(&lines(rules)).serialize()).unwrap() }
    fn compile_with(inputs: &[crate::ListInput]) -> (crate::CompileOutput, Engine) {
        let out = crate::compile(inputs, &crate::CompileOptions { safari: crate::webkit::SafariVersion::new(18, 0) });
        let eng = Engine::deserialize(&Engine::build(&out.runtime).serialize()).unwrap();
        (out, eng)
    }
    fn compiled(text: &str, trusted: bool) -> (crate::CompileOutput, Engine) {
        compile_with(&[crate::ListInput { text, trusted }])
    }

    #[test]
    fn embedded_url_can_change_page_scope_on_the_same_host() {
        let engine = Engine::build(&lines("@@://localhost/$generichide"));
        let plain = engine.lookup("https://example.com/");
        let embedded = engine.lookup("https://example.com/?next=http://localhost/");
        assert!(plain.url_scoped && embedded.url_scoped && !plain.generichide && embedded.generichide);
    }

    #[test]
    fn frame_regexes_avoid_hybrid_search_on_intel_macs() {
        let engine = roundtrip("/^news[0-9]+\\.example\\.com$/##+js(set, a, 1)\n@@/article_[0-9]+/$generichide\n");
        for _ in 0..2 {
            let hit = engine.lookup_frame("https://news2.example.com/article_12", None);
            assert!(hit.generichide && hit.scriptlets.len() == 1);
            let miss = engine.lookup_frame("https://news.example.com/article_x", None);
            assert!(!miss.generichide && miss.scriptlets.is_empty());
        }
        if cfg!(all(target_os = "macos", target_arch = "x86_64")) {
            assert!(!engine.scriptlets.regexes()[0].0.get_config().get_hybrid());
            assert!(!engine.page_regexes.borrow().entries.values().next().unwrap().as_ref().unwrap().regex.get_config().get_hybrid());
        }
    }

    const RULES: &str = "\
example.com##.ad
example.com##.promo:has-text(Sponsored)
example.com##.card:style(opacity: 0.1)
example.com##+js(set-constant, adsEnabled, false)
";

    fn calls(rules: &[&str], url: &str) -> Vec<Vec<String>> {
        Engine::build(&rules.iter().map(|r| r.to_string()).collect::<Vec<_>>()).lookup(url).scriptlets
    }

    fn call(parts: &[&str]) -> Vec<String> { parts.iter().map(|p| p.to_string()).collect() }

    fn popup_blocked(rules: &str, opener: &str, target: &str) -> bool {
        Engine::build(&lines(rules)).lookup(&format!("wbe-popup-{opener}#{target}")).popup_blocked == Some(true)
    }

    #[test]
    fn scoped_popup_exceptions_stay_on_their_openers() {
        let rules = "||ads.example^$popup\n@@$popup,domain=datanodes.to,3p\n@@||ads.example/ok^$popup,domain=partner.example\n";
        assert!(popup_blocked(rules, "https://movies.example/watch", "https://ads.example/x"));
        assert!(!popup_blocked(rules, "https://datanodes.to/file", "https://ads.example/x"));
        assert!(!popup_blocked(rules, "https://partner.example/", "https://ads.example/ok"));
        assert!(popup_blocked(rules, "https://movies.example/", "https://ads.example/ok"));
        assert!(!popup_blocked("||ads.example^$popup\n@@||ads.example/ok^$popup\n", "https://movies.example/", "https://ads.example/ok"));
    }

    #[test]
    fn popup_prefilter_literal_is_required_by_every_match() {
        for (pattern, literal) in [
            (r"^[a-z]+://([a-z0-9._-]+\.)?ads\.example[/:?#]", "ads.example"),
            (r"/pop\.php\?id=[0-9]+", "/pop.php?id="),
            (r"adsx?y{0,3}zzzz", "zzzz"),
            (r"(foo)?barbaz", "barbaz"),
            (r"a|bcdef", ""),
            (r"\x41bc", ""),
        ] {
            assert_eq!(required_literal(pattern), literal, "{pattern}");
        }
    }

    #[test]
    fn runtime_hides_keep_class_id_generics_and_regex_domains() {
        let text = "##.adbox\nexample.*#@#.adbox\n~/exampl[e]\\.com/###top > .a\n/exampl[e]\\.com/##.adq\n[$domain=/^www\\.rx\\.(com|net)$/]##.x\n##.g\n/exampl[e]\\.com/#@#.g\n";
        let (out, engine) = compiled(text, false);
        assert!(out.stats.dropped.is_empty(), "{:?}", out.stats.dropped);
        assert!(out.webkit.as_str().contains(".adbox"));
        assert_eq!(engine.lookup("https://other.com/").hide, ["#top > .a", ".g"]);
        assert_eq!(engine.lookup("https://www.example.com/").hide, [".adq"]);
        assert_eq!(engine.lookup("https://www.rx.net/").hide, ["#top > .a", ".g", ".x"]);
    }

    #[test]
    fn blob_and_data_popups_are_checked() {
        let rules = "|blob:$popup,domain=hqq.tv|waaw.to\n|data:text$popup,domain=~clker.com\n$popup,domain=any.example\n";
        assert!(popup_blocked(rules, "https://hqq.tv/e/1", "blob:https://hqq.tv/abc"));
        assert!(!popup_blocked(rules, "https://other.example/", "blob:https://hqq.tv/abc"));
        assert!(popup_blocked(rules, "https://news.example/", "data:text/html,<p>a#b"));
        assert!(!popup_blocked(rules, "https://clker.com/", "data:text/html,x"));
        assert!(!popup_blocked(rules, "https://any.example/", "about:blank"));
    }

    #[test]
    fn popup_blocks_keep_opener_domains_and_party() {
        let text = "$popup,third-party,domain=streamtape.com\n://ads.$popup,domain=~ad.olx.pl\n@@||site.example/ok$popup,1p\n||site.example^$popup\n||gen.example^$popup\n||spec.example^$popup,domain=keep.example\n@@||keep.example^$genericblock\n";
        let (out, engine) = compiled(text, false);
        assert!(out.stats.dropped.is_empty(), "{:?}", out.stats.dropped);
        let blocked = |opener: &str, target: &str| engine.lookup(&format!("wbe-popup-{opener}#{target}")).popup_blocked == Some(true);
        assert!(blocked("https://www.streamtape.com/e/1", "https://pop.example/"));
        assert!(!blocked("https://www.streamtape.com/e/1", "https://cdn.streamtape.com/v"));
        assert!(!blocked("https://other.example/", "https://pop.example/"));
        assert!(blocked("https://news.example/", "https://ads.foo.example/"));
        assert!(!blocked("https://ad.olx.pl/", "https://ads.foo.example/"));
        assert!(!blocked("https://www.site.example/", "https://site.example/ok"));
        assert!(blocked("https://other.example/", "https://site.example/ok"));
        assert!(!blocked("https://keep.example/", "https://gen.example/"));
        assert!(blocked("https://keep.example/", "https://spec.example/"));
    }

    #[test]
    fn document_popup_exception_keeps_both_halves() {
        let (out, engine) = compiled("##+js(set, a, 1)\n||awstrack.me^$popup\n@@||awstrack.me/*auth.coindesk.com$doc,popup\n", false);
        assert!(out.stats.dropped.is_empty(), "{:?}", out.stats.dropped);
        let url = "https://awstrack.me/x?auth.coindesk.com";
        assert!(engine.lookup(url).scriptlets.is_empty());
        assert_eq!(engine.lookup(&format!("wbe-popup-https://news.example/#{url}")).popup_blocked, Some(false));
    }

    #[test]
    fn ancestor_scriptlets_follow_the_top_page() {
        let (out, engine) = compiled("a.com>>##+js(set, x, 1)\nb.*>>##+js(set, y, 1)\nc.a.com>>#@#+js(set, x, 1)\n", false);
        assert!(out.stats.dropped.is_empty(), "{:?}", out.stats.dropped);
        let names = |url: &str, top: Option<&str>| engine.lookup_frame(url, top).scriptlets.concat();
        assert_eq!(names("https://player.test/", Some("https://www.a.com/p")), ["set-constant", "x", "1"]);
        assert_eq!(names("https://player.test/", Some("https://b.co.uk/")), ["set-constant", "y", "1"]);
        assert!(names("https://player.test/", Some("https://c.a.com/")).is_empty());
        assert!(names("https://www.a.com/", None).is_empty());
    }

    #[test]
    fn unsupported_operators_and_headers_are_reported_without_output() {
        for text in ["example.com##div:has-text(Ad):unknown-op(x)", "example.com##div:shadow(.ad:unknown-op(x))",
            "||example.com^$removeheader=location", "example.com##^responseheader(location)",
            "||example.com^$responseheader=set-cookie:ad"] {
            let (out, _) = compiled(text, true);
            assert_eq!((out.stats.dropped.values().sum::<u64>(), out.stats.native_rules, out.runtime.is_empty()), (1, 0, true), "{text}");
        }
    }

    #[test]
    fn procedural_operators_never_fall_back_to_plain_hides() {
        for selector in ["div:matches-media((min-width: 1px))", "img:matches-property(naturalWidth=300)", "div:others()", "button:watch-attr(disabled):remove-attr(disabled)", "section:has(p:has-text(Ad))", "div:shadow(.ad)"] {
            let (out, engine) = compiled(&format!("example.com##{selector}"), true);
            assert!(out.stats.dropped.is_empty(), "{selector}: {:?}", out.stats.dropped);
            let page = engine.lookup("https://example.com/");
            assert!(page.hide.is_empty() && page.procedural.len() == 1, "{selector}: {page:?}");
            assert!(engine.lookup("https://other.com/").procedural.is_empty());
        }
    }

    #[test]
    fn page_exceptions_apply_after_compilation_and_round_trip() {
        let source = "##[data-ad]\nexample.com##.ad\nexample.com##.ad:has-text(Ad)\nexample.com##+js(set-constant, adsEnabled, false)\n";
        for (option, hides, procedural, scripts, generic) in [
            ("elemhide", false, false, true, true), ("ehide", false, false, true, true),
            ("document", false, false, false, true), ("generichide", true, true, true, true), ("ghide", true, true, true, true),
        ] {
            let (output, _) = compiled(&format!("{source}@@||example.com^${option}\n"), false);
            assert!(output.runtime.iter().any(|l| l == &format!("@@||example.com^${option}")));
            let mut runtime = lines(source);
            runtime.extend(output.runtime);
            let engine = Engine::deserialize(&Engine::build(&runtime).serialize()).unwrap();
            let page = engine.lookup("https://example.com/");
            assert_eq!((page.hide.contains(&".ad".into()), page.hide.contains(&"[data-ad]".into()), !page.procedural.is_empty(), !page.scriptlets.is_empty(), page.generichide),
                (hides, false, procedural, scripts, generic), "{option}");
            let other = engine.lookup("https://example.org/");
            assert!(!other.generichide && other.hide.contains(&"[data-ad]".into()), "{option}");
        }
    }

    fn page(rules: &str, url: &str) -> PagePayload { roundtrip(rules).lookup(url) }

    #[test]
    fn page_exception_domains_match_like_hides() {
        let rules = "##.gen\nexample.*,shop.com##.site\n\
            @@*$shide,domain=example.*\n@@*$ghide,domain=streamtape.*\n\
            @@*$ehide,domain=skip.*|~www.skip.*\n@@*$ghide,domain=/^rx\\.(com|net)$/\n";
        let p = page(rules, "https://www.example.co.uk/");
        assert_eq!((p.hide.as_slice(), p.generichide), (&[".gen".to_string()][..], false));
        assert_eq!(page(rules, "https://shop.com/").hide, [".gen", ".site"]);
        let tape = page(rules, "https://www.streamtape.net/e/1");
        assert!(tape.hide.is_empty() && tape.generichide);
        assert!(page(rules, "https://cdn.skip.net/").generichide);
        let skip = page(rules, "https://www.skip.net/");
        assert_eq!((skip.hide.as_slice(), skip.generichide), (&[".gen".to_string()][..], false));
        assert!(page(rules, "https://rx.com/").generichide && !page(rules, "https://www.rx.com/").generichide);
    }

    #[test]
    fn page_exceptions_follow_ubo_options() {
        let base = "##.gen\nsite.com##.site\nsite.com##+js(set, a, 1)\n";
        let hit = |rule: &str, url: &str| page(&format!("{base}{rule}\n"), url);
        let generic_off = |rule: &str, url: &str| hit(rule, url).generichide;
        assert!(generic_off("@@||site.com^$ghide,xhr", "https://site.com/"));
        assert!(hit("@@||site.com^$doc,subdocument", "https://site.com/").scriptlets.is_empty());
        assert!(generic_off("@@||site.com^$ghide,1p", "https://site.com/"));
        assert!(!generic_off("@@||site.com^$ghide,3p", "https://site.com/"));
        assert!(!generic_off("@@||site.com^$ghide\n@@||site.com^$ghide,badfilter", "https://site.com/"));
        assert!(generic_off("@@||site.com^$ghide\n@@||site.com^$ehide,badfilter", "https://site.com/"));
        let doc = "@@||site.com/app/$document\n@@||site.com:8443/*/x?$document";
        assert!(hit(doc, "https://www.site.com/app/1").scriptlets.is_empty());
        assert!(!hit(doc, "https://site.com/other").scriptlets.is_empty());
        assert!(hit(doc, "https://site.com:8443/a/x?q").scriptlets.is_empty());
        assert!(!hit(doc, "https://site.com/other").scriptlets_host_wide);
        assert!(!hit(doc, "https://www.site.com/app/1").scriptlets_host_wide);
        assert!(hit(doc, "https://other.com/app/1").scriptlets_host_wide);
        assert!(hit("@@||site.com/app/$ghide", "https://site.com/other").scriptlets_host_wide);
        assert!(hit("@@||site.com^$document", "https://site.com/other").scriptlets_host_wide);
        assert!(hit("@@*$document,domain=site.com", "https://site.com/other").scriptlets_host_wide);
        assert!(!hit("@@/app/$document,domain=site.com", "https://site.com/other").scriptlets_host_wide);
        assert!(hit("@@/app/$document,domain=~site.com", "https://site.com/other").scriptlets_host_wide);
        assert!(!hit("@@/app/$document", "https://site.com/other").scriptlets_host_wide);
        assert!(hit("@@/app/$document,to=other.com", "https://site.com/other").scriptlets_host_wide);
        assert!(!hit("@@||site.com^$ghide\n@@||site.com/app/$ghide,document", "https://site.com/other").scriptlets_host_wide);
        assert!(generic_off("@@||asd.$ghide,to=asd.homes", "https://asd.homes/"));
        assert!(!generic_off("@@||asd.$ghide,to=asd.homes", "https://asd.ink/"));
        assert!(!generic_off("@@||site.com^$genericblock", "https://site.com/"));
        assert!(!hit("@@*$document,csp=worker-src 'none',domain=site.com", "https://site.com/").scriptlets.is_empty());
        assert!(!hit("@@||site.com^$doc,removeparam", "https://site.com/").scriptlets.is_empty());
    }

    #[test]
    fn specifichide_exception_reaches_runtime_procedurals() {
        let base = "example.com##div:has-text(ad)\n";
        assert_eq!(compiled(base, false).1.lookup("https://example.com/").procedural.len(), 1);
        assert!(compiled(&format!("{base}@@||example.com^$specifichide\n"), false).1.lookup("https://example.com/").procedural.is_empty());
    }

    #[test]
    fn specifichide_keeps_generic_cosmetics_and_scriptlets() {
        let rules = "##[data-generic]\nexample.com##[data-site]\nexample.com##div:has-text(site)\n#$#.g { color: red }\nexample.com#$#.s { color: red }\nexample.com##+js(set-constant, a, 1)";
        let site = roundtrip(rules).lookup("https://example.com/");
        assert_eq!((site.hide.as_slice(), site.styles.len(), site.procedural.len()), (&["[data-generic]".to_string(), "[data-site]".into()][..], 2, 1));
        let p = roundtrip(&format!("{rules}\n@@||example.com^$specifichide")).lookup("https://example.com/");
        assert_eq!(p.hide, ["[data-generic]"]);
        assert_eq!(p.styles, [".g { color: red }"]);
        assert!(p.procedural.is_empty() && !p.generichide && p.scriptlets == [call(&["set-constant", "a", "1"])]);
    }

    /// The shipped compatibility rules, read from the Swift source they live in.
    fn embedded_compatibility_rules() -> &'static str {
        include_str!("../../../../../wBlockCoreService/wBlockCoreService.swift")
            .split("static let embeddedCompatibilityRules = \"\"\"").nth(1).unwrap().split("\"\"").next().unwrap()
    }

    #[test]
    fn embedded_mobile_youtube_request_rule_respects_exceptions() {
        let rules = embedded_compatibility_rules();
        let wanted = call(&["trusted-youtube-player-request"]);
        let lookup = |exception: &str, url: &str| compile_with(&[
            crate::ListInput { text: rules, trusted: true },
            crate::ListInput { text: exception, trusted: false },
        ]).1.lookup(url);
        let url = "https://m.youtube.com/watch?v=video";
        assert!(lookup("", url).scriptlets.contains(&wanted));
        assert!(!lookup("", "https://music.youtube.com/").scriptlets.contains(&wanted));
        assert!(!compiled("m.youtube.com##+js(trusted-youtube-player-request)", false).1.lookup(url).scriptlets.contains(&wanted));
        for exception in ["m.youtube.com#@#+js()", "m.youtube.com#@#+js(trusted-youtube-player-request)", "@@||m.youtube.com^$document"] {
            assert!(!lookup(exception, url).scriptlets.contains(&wanted), "{exception}");
        }
    }

    #[test]
    fn embedded_spotify_ad_media_rule_is_limited_to_spotify_web() {
        let wanted = call(&["trusted-spotify-ad-media"]);
        let (_, engine) = compiled(embedded_compatibility_rules(), true);
        assert!(engine.lookup("https://open.spotify.com/").scriptlets.contains(&wanted));
        assert!(!engine.lookup("https://example.com/").scriptlets.contains(&wanted));
    }

    #[test]
    fn youtube_request_policy_follows_matching_rules_and_exceptions() {
        let rule = r#"www.youtube.com,example.com##+js(trusted-replace-fetch-response, '"adSlots"', '"no_ads"', get_watch?)"#;
        let url = "https://www.youtube.com/watch?v=video";
        let wanted = call(&["trusted-youtube-player-request"]);
        let watch = call(&["set-constant", "ytcfg.data_.EXPERIMENT_FLAGS.web_streaming_watch", "false"]);
        let engine = roundtrip(rule);
        assert!(engine.lookup(url).scriptlets.contains(&wanted) && engine.lookup(url).scriptlets.contains(&watch));
        let flag_rule = "www.youtube.com##+js(set-constant, ytcfg.data_.EXPERIMENT_FLAGS.web_streaming_watch, false)";
        let p = Engine::build(&lines(&format!("{rule}\n{}", flag_rule.replacen("##", "#@#", 1)))).lookup(url);
        assert!(p.scriptlets.contains(&wanted) && !p.scriptlets.contains(&watch));
        let p = Engine::build(&lines(&format!("{rule}\n{flag_rule}\nwww.youtube.com##+js(trusted-youtube-player-request)"))).lookup(url);
        assert_eq!((p.scriptlets.iter().filter(|c| *c == &wanted).count(), p.scriptlets.iter().filter(|c| *c == &watch).count()), (1, 1));
        assert!(!engine.lookup("https://example.com/").scriptlets.contains(&wanted));
        assert!(!engine.lookup("https://music.youtube.com/").scriptlets.contains(&wanted));
        for exception in [
            "www.youtube.com#@#+js()", "www.youtube.com#@#+js(trusted-youtube-player-request)",
            r#"www.youtube.com#@#+js(trusted-replace-fetch-response, '"adSlots"', '"no_ads"', get_watch?)"#, "@@||youtube.com^$document",
        ] {
            let p = compiled(&format!("{rule}\n{exception}"), true).1.lookup(url);
            assert!(!p.scriptlets.contains(&wanted) && !p.scriptlets.contains(&watch), "{exception}");
        }
        for trusted in [false, true] {
            let p = compiled(rule, trusted).1.lookup(url);
            assert_eq!((p.scriptlets.contains(&wanted), p.scriptlets.contains(&watch)), (trusted, trusted));
        }
    }

    #[test]
    fn embedded_youtube_nocookie_embeds_match_player_rules_and_exceptions() {
        let rules = embedded_compatibility_rules();
        let wanted = call(&["trusted-youtube-player-request"]);
        let replace_fetch = call(&["trusted-replace-fetch-response", "\"adSlots\"", "\"no_ads\"", "player?"]);
        let replace_xhr = call(&["trusted-replace-xhr-response", "\"adPlacements\"", "\"no_ads\"", "player?"]);
        let lookup = |exception: &str, url: &str| compile_with(&[
            crate::ListInput { text: rules, trusted: true },
            crate::ListInput { text: exception, trusted: false },
        ]).1.lookup_frame(url, Some("https://knowyourmeme.com/videos/441349"));
        for url in ["https://www.youtube-nocookie.com/embed/mqR7NMVmV5A?autoplay=1", "https://youtube-nocookie.com/embed/mqR7NMVmV5A"] {
            let p = lookup("", url);
            assert!(p.scriptlets.contains(&replace_fetch) && p.scriptlets.contains(&replace_xhr) && p.scriptlets.contains(&wanted), "{url}");
            for exception in ["youtube-nocookie.com#@#+js()", "youtube-nocookie.com#@#+js(trusted-youtube-player-request)", "@@||youtube-nocookie.com^$document"] {
                assert!(!lookup(exception, url).scriptlets.contains(&wanted), "{url} {exception}");
            }
        }
    }

    #[test]
    fn embedded_cbs_compatibility_rules_cover_admiral_and_freewheel() {
        let (output, engine) = compiled(embedded_compatibility_rules(), true);
        let p = engine.lookup("https://www.cbs.com/shows/video/ALVE01M2GCFGB0EX39HKV1CTAK5K3Q/");
        assert!(p.scriptlets.contains(&call(&["json-prune", "freeWheelAds"])));
        let json = output.webkit.as_str();
        assert!(json.contains("clearyoureyes") && json.contains("cbs\\\\.com/xhr/admiral/") && json.contains("v\\\\.fwmrm\\\\.net/ad/"));
    }

    #[test]
    fn adguard_scripts_round_trip_with_exceptions() {
        let rules = ["example.com#%#//scriptlet('prevent-canvas')", "example.com#%#window.x = 1;", "sub.example.com#@%#window.x = 1;"];
        assert_eq!(calls(&rules, "https://example.com/"), vec![call(&["adg:prevent-canvas"]), call(&["adg:js", "window.x = 1;"])]);
        assert_eq!(calls(&rules, "https://sub.example.com/"), vec![call(&["adg:prevent-canvas"])]);
        assert!(crate::compile::parse_list(rules[1], 0, false, &mut crate::compile::Stats::default()).is_empty());
    }

    #[test]
    fn lookup_returns_matching_actions() {
        let p = Engine::build(&lines(RULES)).lookup("https://www.example.com/watch");
        assert_eq!(p.hide, vec![".ad"]);
        assert_eq!((p.procedural.len(), p.generichide), (2, false));
        assert_eq!(p.scriptlets, vec![call(&["set-constant", "adsEnabled", "false"])]);
    }

    #[test]
    fn lookup_other_host_is_empty() {
        let p = Engine::build(&lines(RULES)).lookup("https://example.org/");
        assert!(p.hide.is_empty() && p.procedural.is_empty() && p.scriptlets.is_empty());
    }

    #[test]
    fn round_trip_keeps_payload() {
        let engine = Engine::build(&lines(RULES));
        let reloaded = Engine::deserialize(&engine.serialize()).unwrap();
        for url in ["https://example.com/", "https://example.org/"] {
            assert_eq!(engine.lookup(url), reloaded.lookup(url));
        }
    }

    #[test]
    fn scriptlets_follow_ubo_scoping() {
        let set = call(&["set-constant", "a", "1"]);
        assert_eq!(calls(&["google.*##+js(set-constant, a, 1)"], "https://www.google.co.uk/"), [set.clone()]);
        assert_eq!(calls(&["example.com##+js(set-constant, a, 1)"], "https://a.b.example.com:8080/x"), [set.clone()]);
        assert_eq!(calls(&["##+js(set-constant, a, 1)"], "https://any.test/"), [set.clone()]);
        assert!(calls(&["example.com##+js(set-constant, a, 1)"], "https://notexample.com/").is_empty());
        let scoped = "example.com,~a.example.com##+js(set-constant, a, 1)";
        assert!(calls(&[scoped], "https://a.example.com/").is_empty());
        assert_eq!(calls(&[scoped], "https://b.example.com/"), [set]);
        let other = "example.com##+js(abort-on-property-read, b)";
        assert_eq!(calls(&["example.com##+js(set-constant, a, 1)", other, "example.com#@#+js(set-constant, a, 1)"], "https://example.com/"),
            [call(&["abort-on-property-read", "b"])]);
        assert!(calls(&[other, "sub.example.com#@#+js()"], "https://sub.example.com/").is_empty());
        assert_eq!(calls(&[other, "sub.example.com#@#+js()"], "https://example.com/").len(), 1);
    }

    #[test]
    fn scriptlet_tables_find_each_host_and_reject_truncation() {
        let rules: Vec<String> = (0..60).map(|i| format!("site{i}.example##+js(set-constant, a{i}, 1)")).collect();
        let bytes = Engine::build(&rules).serialize();
        let engine = Engine::deserialize(&bytes).unwrap();
        for i in 0..60 {
            assert_eq!(engine.lookup(&format!("https://www.site{i}.example/")).scriptlets, vec![call(&["set-constant", &format!("a{i}"), "1"])]);
        }
        assert!(engine.lookup("https://site60.example/").scriptlets.is_empty());
        assert!(roundtrip("").lookup("https://site1.example/").scriptlets.is_empty());
        assert!(Engine::deserialize(&bytes[..bytes.len() - 1]).is_err());
        let mut bad = bytes.clone();
        *bad.last_mut().unwrap() = 2;
        assert!(Engine::deserialize(&bad).is_err() && Engine::deserialize(&[bytes.as_slice(), &[0]].concat()).is_err());
    }

    #[test]
    fn invalid_input_is_an_error() {
        assert!(Engine::deserialize(b"junk").is_err() && Engine::deserialize(&[]).is_err());
    }

    #[test]
    fn adguard_css_exceptions_and_media_survive_compile_and_reload() {
        let (output, engine) = compiled("example.com#@#+js()\nexample.com#$#.ad { color: red }\nexample.com#@$#.ad { color: red }\nexample.com#$#@media (max-width: 768px) { .ad { margin: 0 !important; } }", true);
        assert!(output.stats.dropped.is_empty(), "{:?}", output.stats.dropped);
        let p = engine.lookup("https://example.com/");
        assert!(p.procedural.is_empty(), "CSS exception must cancel the style action");
        assert_eq!(serde_json::to_value(p).unwrap()["styles"][0], "@media (max-width: 768px) { .ad { margin: 0 !important; } }");
        assert_eq!(serde_json::to_value(engine.lookup("https://other.com/")).unwrap()["styles"], serde_json::json!([]));
    }

    #[test]
    fn scriptlet_regex_domains_and_excluded_exception_domains() {
        let set = call(&["set-constant", "a", "1"]);
        assert_eq!(calls(&[r"/example\.com$/##+js(set, a, 1)"], "https://www.example.com/"), [set.clone()]);
        assert!(calls(&[r"/example\.com$/##+js(set, a, 1)"], "https://other.com/").is_empty());
        assert_eq!(calls(&[r"/^[^.]+\.example\..+$/##+js(set, a, 1)"], "https://sub.example.org/"), [set.clone()]);
        assert!(calls(&[r"/^[^.]+\.example\..+$/##+js(set, a, 1)"], "https://example.org/").is_empty());
        assert!(calls(&["example.com##+js(set, a, 1)", "example.com,~keep.example.com#@#+js(set, a, 1)"], "https://keep.example.com/").is_empty());
        assert_eq!(calls(&["##+js(set, a, 1)", "~keep.example.com#@#+js(set, a, 1)"], "https://other.com/"), [set]);
        let hides = Engine::build(&lines("wp.pl##.x\n~www.wp.pl,wp.pl#@#.x\n##.g\n~keep.example.com#@#.g\n"));
        assert!(hides.lookup("https://www.wp.pl/").hide.is_empty() && hides.lookup("https://keep.example.com/").hide.is_empty());
    }

    #[test]
    fn negated_domains_of_a_filter_except_its_call_there() {
        let engine = Engine::build(&lines("~foo.example.com,example.com##+js(aopr, x)\nfoo.example.com##+js(aopr, x)\nexample.com##+js(aopr, y)\n~foo.example.com,example.com##.a\nfoo.example.com##.a\n"));
        let p = engine.lookup("https://foo.example.com/");
        assert_eq!(p.scriptlets, [call(&["abort-on-property-read", "y"])]);
        assert!(p.hide.is_empty() && engine.lookup("https://example.com/").hide == [".a"]);
        assert!(engine.scriptlets.rules.pairs("example.com").iter().all(|&(_, ex)| ex == 0));
        assert!(calls(&["~/[invalid/##+js(aopr, x)"], "https://example.com/").is_empty());
        assert!(popup_blocked("||ads.example^$popup,domain=~foo.example.com\n||ads.example^$popup,domain=foo.example.com\n", "https://foo.example.com/", "https://ads.example/"));
    }

    #[test]
    fn generic_adguard_styles_survive_scriptlet_exceptions() {
        let (output, engine) = compiled("#$#.ad { color: red }\nexample.com#@#+js()\nskip.example.com#@$#.ad { color: red }", false);
        assert!(output.stats.dropped.is_empty() && engine.lookup("https://skip.example.com/").styles.is_empty());
        for host in ["example.com", "other.com"] {
            assert_eq!(engine.lookup(&format!("https://{host}/")).styles, [".ad { color: red }"]);
        }
    }

    #[test]
    fn wildcard_scriptlet_scopes_survive_reload() {
        let (output, engine) = compiled(r"*,example.com,~skip.example.com,~/blocked\.net$/##+js(set, a, 1)", true);
        assert!(output.stats.dropped.is_empty());
        for host in ["example.com", "other.com"] {
            assert_eq!(engine.lookup(&format!("https://{host}/")).scriptlets, [call(&["set-constant", "a", "1"])]);
        }
        for host in ["skip.example.com", "blocked.net"] {
            assert!(engine.lookup(&format!("https://{host}/")).scriptlets.is_empty());
        }
    }

    #[test]
    fn plain_important_style_actions_lower_to_user_stylesheets() {
        let text = "\
gerbeaud.com,artnet.com###newsletterModal:style(display: none !important;)
gerbeaud.com,artnet.com##.modal-backdrop:style(display: none !important;)
gerbeaud.com,artnet.com##body:style(overflow: auto !important;)
@@||artnet.com^$generichide
example.com##.keep:style(opacity: 0.1)
example.com##path:style(d: path(\"M0 0\") !important)
example.com##:matches-path(/p) .p:style(display: none !important)
example.com##div:has-text(Ad):style(display: none !important)
example.com##.cancelled:style(color: red !important)
example.com#@#.cancelled:style(color: red !important)
example.com##.cancelled-adg:style(color: blue !important)
example.com#@$#.cancelled-adg { color: blue !important }
example.com##.spaced:style(margin: 0 ! important; padding: 0 !important)
";
        let (_, engine) = compiled(text, false);
        let artnet = engine.lookup("https://www.artnet.com/");
        assert!(artnet.generichide && artnet.procedural.is_empty(), "{:?}", artnet.procedural);
        for expected in ["#newsletterModal { display: none !important; }", ".modal-backdrop { display: none !important; }", "body { overflow: auto !important; }"] {
            assert!(artnet.styles.contains(&expected.to_string()), "missing {expected} in {:?}", artnet.styles);
        }
        let example = engine.lookup("https://example.com/p");
        assert_eq!((example.styles.as_slice(), example.procedural.len()), (&[".spaced { margin: 0 ! important; padding: 0 !important }".to_string()][..], 4));
    }

    #[test]
    fn generic_rules_with_shared_calls_keep_disjoint_exclusions() {
        let popups = "||ads.example^$popup,domain=~a.com\n||ads.example^$popup,domain=~b.com\n";
        assert!(popup_blocked(popups, "https://a.com/", "https://ads.example/") && popup_blocked(popups, "https://b.com/", "https://ads.example/"));
        let single = "||ads.example^$popup,domain=~a.com\n";
        assert!(!popup_blocked(single, "https://a.com/", "https://ads.example/") && popup_blocked(single, "https://b.com/", "https://ads.example/"));
    }

    #[test]
    fn generic_index_respects_generichide_exclusions_and_subframe_ancestors() {
        let engine = roundtrip("##.uncond-hide\n~skip.example##.cond-hide\n##+js(set, g, 1)\n~skip.example##+js(set, c, 1)\ntop.example>>##+js(set, anc, 1)\n@@||ghide.example^$generichide\n");
        let plain = engine.lookup_frame("https://other.example/", Some("https://top.example/"));
        assert_eq!(plain.hide, [".cond-hide", ".uncond-hide"]);
        assert_eq!(plain.scriptlets, vec![call(&["set-constant", "g", "1"]), call(&["set-constant", "c", "1"]), call(&["set-constant", "anc", "1"])]);
        let skipped = engine.lookup("https://sub.skip.example/");
        assert_eq!((skipped.hide.as_slice(), skipped.scriptlets.as_slice()), (&[".uncond-hide".to_string()][..], &[call(&["set-constant", "g", "1"])][..]));
        let ghide = engine.lookup("https://ghide.example/");
        assert!(ghide.hide.is_empty() && ghide.generichide && ghide.scriptlets == [call(&["set-constant", "g", "1"]), call(&["set-constant", "c", "1"])]);
    }

    #[test]
    fn placeholder_hides_lower_to_user_stylesheets_with_exception_support() {
        let (_, engine) = compiled("amazon.com##input::placeholder\namazon.com##input::-webkit-input-placeholder\namazon.com##input::placeholder, .sponsored-box\namazon.com##input[placeholder=\"::placeholder\"]\namazon.com##input:placeholder-shown\n##textarea::placeholder\nsafe.example#@#textarea::placeholder\n", false);
        let amazon = engine.lookup("https://www.amazon.com/");
        for expected in [
            "input::placeholder { opacity: 0 !important; visibility: hidden !important; color: transparent !important; }",
            "input::-webkit-input-placeholder { opacity: 0 !important; visibility: hidden !important; color: transparent !important; }",
            ".sponsored-box { display: none !important; }\ninput::placeholder { opacity: 0 !important; visibility: hidden !important; color: transparent !important; }",
            "textarea::placeholder { opacity: 0 !important; visibility: hidden !important; color: transparent !important; }",
        ] {
            assert!(amazon.styles.contains(&expected.to_string()), "missing {expected} in {:?}", amazon.styles);
        }
        assert!(amazon.hide.is_empty(), "{:?}", amazon.hide);
        assert!(!engine.lookup("https://safe.example/").styles.iter().any(|s| s.contains("textarea::placeholder")));
    }

    #[test]
    fn required_literal_survives_trailing_separator_alternation() {
        assert_eq!(required_literal(r"^[a-z]+://([a-z0-9._-]+\.)?mcloud\.to/embed[^a-zA-Z0-9_.%-]|^[a-z]+://([a-z0-9._-]+\.)?mcloud\.to/embed$"), "mcloud.to/embed");
        assert_eq!(required_literal(r"^https?://(www|m)\.example\.com/ads"), ".example.com/ads");
        assert_eq!(required_literal(r"foo\.example/a|bar\.example/b"), "");
        assert_eq!(required_literal(r"^[a-z]+://[]|a]example\.com/path$"), "example.com/path");

        let engine = roundtrip("||mcloud.to/embed^$popup\n||other.invalid/path^$popup\n");
        assert!(!engine.lookup("wbe-popup-https://opener.example/#https://unrelated.example/page").popup_blocked.unwrap());
        assert_eq!(engine.popup_regexes.borrow().entries.len(), 0);
        assert!(engine.lookup("wbe-popup-https://opener.example/#https://mcloud.to/embed").popup_blocked.unwrap());
        assert!(engine.lookup("wbe-popup-https://opener.example/#https://mcloud.to/embed?x=1").popup_blocked.unwrap());
        assert_eq!(engine.popup_regexes.borrow().entries.len(), 1);

        let mixed = roundtrip("@@/(foo1|bar1)/$generichide\n@@/complex_[a-z0-9]+_(?:a|b|c)/$generichide\n");
        assert!(!mixed.lookup("https://example.com/nope").generichide && mixed.lookup("https://example.com/complex_x9_b").generichide && mixed.lookup("https://example.com/bar1").generichide);
    }

    #[test]
    fn runtime_hardening_hosts_root_dot_skip_and_top_popups() {
        // JFH6KUF2, JBAXW6O9, E4ML4VXP: authority-only http(s)/blob, 253 cap, single trailing dot.
        assert_eq!(host_of("https://user@Bank.example.:8443/a"), "Bank.example");
        assert_eq!(host_of("blob:https://bank.example./id#://evil.example/"), "bank.example");
        for bad in ["about:blank#://bank.example/", "about://bank.example/", "data://bank.example/", "data:,@bank.example", &format!("https://{}.com/", "a".repeat(260))] {
            assert_eq!(host_of(bad), "", "{bad}");
        }
        // EQVILKVN: `~~site` skips only its own rule/exception, leaving other lists intact.
        let eng = Engine::build(&lines("##+js(set, a, 1)\n~~bank.example##+js(set, a, 1)\n~~bank.example#@#+js(set, a, 1)\n"));
        assert_eq!(eng.lookup("https://bank.example./").scriptlets, [call(&["set-constant", "a", "1"])]);
        assert!(eng.lookup("https://other.example/").scriptlets.is_empty());
        // 19F1BCNP: $top= popup allow is dropped rather than widening to every opener.
        assert!(popup_blocked("||ads.example^$popup\n@@||ads.example/ok^$popup,top=partner.example\n", "https://movies.example/", "https://ads.example/ok"));
    }

    #[test]
    fn generic_scriptlet_indices_exclude_site_specific_calls() {
        let eng = roundtrip("*,~skip.example##+js(set, g, 1)\n*,~skip.example##+js(set, g2, 1)\nexample.com##+js(set, s, 2)\nexample.com##+js(set, g, 1)\n");
        let other = eng.lookup("https://other.example/");
        assert_eq!((other.scriptlets.as_slice(), other.generic_scriptlets.as_slice()),
            (&[call(&["set-constant", "g", "1"]), call(&["set-constant", "g2", "1"])][..], &[0usize, 1][..]));
        let example = eng.lookup("https://example.com/");
        assert_eq!(example.scriptlets, vec![call(&["set-constant", "g", "1"]), call(&["set-constant", "g2", "1"]), call(&["set-constant", "s", "2"])]);
        assert_eq!(example.generic_scriptlets, vec![1]);
    }

    #[test]
    fn conflicting_cookie_and_storage_scriptlets_keep_one_winner_per_key() {
        // Exact pair from uBlock filters - Cookie Notices and AdGuard Cookie Notices (#1303).
        let ubo = r#"threads.com##+js(trusted-set-cookie, cb, '{"version":"1","date":"2029_07_03","third_party_consent":"withdrawn","categories":{},"integration_controls":{}}', , ,reload, 1)"#;
        let adg = "wit.ai,threads.com#%#//scriptlet('trusted-set-cookie-reload', 'cb', '5_2030_01_01_1')";

        let (_, eng_ubo_first) = compiled(&format!("{ubo}\n{adg}\n"), true);
        let hits = eng_ubo_first.lookup("https://www.threads.com/").scriptlets;
        assert_eq!(hits.len(), 1, "expected one cb rule, got {hits:?}");
        assert_eq!(hits[0][0], "trusted-set-cookie");
        assert_eq!(hits[0][1], "cb");

        let (_, eng_adg_first) = compiled(&format!("{adg}\n{ubo}\n"), true);
        let hits = eng_adg_first.lookup("https://www.threads.com/").scriptlets;
        assert_eq!(hits.len(), 1, "expected one cb rule, got {hits:?}");
        assert_eq!(hits[0][0], "trusted-set-cookie-reload");
        assert_eq!(hits[0][1], "cb");
        assert_eq!(hits[0][2], "5_2030_01_01_1");

        // Site-specific cookie/storage rules override generic ones, while distinct keys
        // and distinct storage namespaces remain intact.
        let rules = "\
##+js(set-cookie, consent, true)
##+js(set-cookie, other, 1)
example.com##+js(trusted-set-cookie-reload, consent, custom_value)
example.com#%#//scriptlet('set-cookie-reload', 'consent', '1', '/', 'example.com')
example.com##+js(set-local-storage-item, consent, true)
example.com##+js(trusted-set-local-storage-item, consent, other, reload, 100)
example.com##+js(set-session-storage-item, consent, true)
example.com##+js(trusted-set-session-storage-item, consent, other, reload, 100)
";
        let (_, eng) = compiled(rules, true);
        let page = eng.lookup("https://example.com/");
        assert_eq!(
            page.scriptlets,
            vec![
                call(&["trusted-set-cookie-reload", "consent", "custom_value"]),
                call(&["set-cookie", "other", "1"]),
                call(&["set-local-storage-item", "consent", "true"]),
                call(&["set-session-storage-item", "consent", "true"]),
            ]
        );
        // Only index 1 (`other`) remains generic; index 0 was replaced by a site-specific rule.
        assert_eq!(page.generic_scriptlets, vec![1]);
    }

}
