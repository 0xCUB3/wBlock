//! One wBlock apply: every selected list parsed once and spread over the
//! content blockers. What used to be text passes in the app happens here on
//! parsed rules:
//!
//! - per-list site scope (#653, #767) and the global cosmetic scope (#899),
//! - `!#safari_cb_affinity` routing and shards of lists too big for one blocker,
//! - one copy of a rule shared by blockers with the same exceptions (#681),
//! - exceptions copied into the blockers whose blocks they cancel (#836),
//! - a large excluded list's plain blocks ahead of one ignore rule (#925),
//! - per-list counts of the rules each blocker admitted.
//!
//! `Plan::new` does the shared work; `Plan::compile_target` builds one
//! blocker's output and may run for several blockers at once.

use crate::ast::{
    DomainList, DomainMatcher, NetworkAction, NetworkRule, Party, ResourceTypes, Rule, SourceRef,
};
use crate::compile::{
    compile_blocker, parallel_indices, parallel_indices_capped, parse_list, parse_one,
    CompileOptions, CompileOutput, surviving, NetworkContext, Others, Stats,
};
use crate::compile::prune::Seen;
use crate::compile::regex::domain_top_url;
use crate::parse::{cosmetic::with_domains, restate};
use crate::webkit::{SafariVersion, WebkitJson, WkAction, WkRule, WkTrigger};
use memmap2::Mmap;
use serde::{Deserialize, Serialize};
use std::collections::hash_map::DefaultHasher;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::{Deref, Range};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::hash::{Hash, Hasher};

#[derive(Debug, Clone, Default, Deserialize)]
pub struct SiteScope {
    /// Sites the list must not apply to (`name.*` for every ending).
    #[serde(default)]
    pub exclude: Vec<String>,
    /// When set, the only sites the list applies to.
    #[serde(default)]
    pub only: Option<Vec<String>>,
}

impl SiteScope {
    fn is_empty(&self) -> bool {
        self.exclude.is_empty() && self.only.is_none()
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct ListSpec {
    pub id: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub path: Option<String>,
    /// Names the file at `path` (its path, inode, size, and mtime). A list whose
    /// file the parse cache knows by this key is neither read nor hashed.
    #[serde(default)]
    pub cache_key: Option<String>,
    #[serde(default)]
    pub trusted: bool,
    #[serde(default)]
    pub scope: SiteScope,
    /// A list the user added. When it holds nothing but hosts (`||host^`), it
    /// blocks those sites' own pages too, as it would in a DNS blocker.
    #[serde(default)]
    pub blocks_pages: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TargetList {
    pub list: usize,
    /// `[index, count]` when the list is split over blockers.
    #[serde(default)]
    pub shard: Option<(u32, u32)>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TargetSpec {
    /// wBlock's blocker slot (1...5), which decides its affinity types.
    pub slot: u8,
    pub lists: Vec<TargetList>,
    /// Per-target extras used in place of `PlanRequest::extras` during packing
    /// when non-empty (e.g. Slot 5 zapper rules).
    #[serde(default)]
    pub extras: Vec<Extra>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct CosmeticScope {
    #[serde(flatten)]
    pub sites: SiteScope,
    /// False drops hides that name no site.
    pub generic: bool,
}

impl Default for CosmeticScope {
    fn default() -> Self {
        CosmeticScope { sites: SiteScope::default(), generic: true }
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct PlanRequest {
    pub safari: (u16, u16),
    /// In compile order.
    pub lists: Vec<ListSpec>,
    pub targets: Vec<TargetSpec>,
    #[serde(default)]
    pub cosmetics: CosmeticScope,
    #[serde(default)]
    pub limits: Limits,
    /// The extras every blocker is compiled with, so the packing measures
    /// what the blockers will hold. Empty measures the lists alone.
    #[serde(default)]
    pub extras: Vec<Extra>,
    /// Per target, the fingerprint and size of a blocker the caller already
    /// holds for these inputs. A target whose fingerprint matches is measured
    /// from these numbers and not compiled.
    #[serde(default)]
    pub known_targets: Vec<Option<KnownTarget>>,
    /// The bytes of compiled blockers `pack` may keep, so the first
    /// `compile_unless` of each takes its output without compiling it again.
    /// 0 keeps none.
    #[serde(default)]
    pub cache_pack_outputs_max_bytes: usize,
    /// Caps concurrent target compiles inside `Plan::sizes()` (0 = process ceiling).
    #[serde(default)]
    pub pack_max_concurrency: usize,
    /// When true, `PARSE_CACHE` keeps previously cached lists.
    #[serde(default)]
    pub retain_parse_cache: bool,
    /// When true, skips `pack()` (for no-compile fingerprint scans).
    #[serde(default)]
    pub skip_pack: bool,
}

/// A blocker's fingerprint and measured size, as a plan's previous apply
/// reported them.
#[derive(Clone, Debug, Deserialize)]
pub struct KnownTarget {
    /// The 16 lowercase hex digits of the blocker's fingerprint (`{:016x}`).
    pub fingerprint: String,
    pub rules: usize,
    pub bytes: usize,
}

/// Extra text one blocker compiles after its lists (zapper rules, wBlock's
/// compatibility rules, redirect carve-outs).
#[derive(Debug, Clone, Deserialize)]
pub struct Extra {
    pub text: String,
    #[serde(default)]
    pub trusted: bool,
    /// Every blocker of the plan is given this text. Its blocks that
    /// exceptions can reach then compile in the wide blocker alone (`Wide`).
    #[serde(default)]
    pub every_blocker: bool,
}

#[derive(Debug, Serialize)]
pub struct TargetOutput {
    #[serde(skip)]
    pub output: CompileOutput,
    /// List id -> rules this blocker admitted from it (first copies only).
    pub admitted: BTreeMap<String, u64>,
    /// `Plan::fingerprint` of these arguments.
    #[serde(skip)]
    pub fingerprint: u64,
}

/// One rule of a list, kept as a pointer to its line. The rule itself is
/// parsed again when a blocker needs it (`Plan::rule`), so the plan holds
/// the list text and these records instead of every parsed rule.
#[derive(Clone, Copy)]
struct Parsed {
    /// Byte offset of the line in the list's text.
    offset: usize,
    identity: u64,
    /// Exceptions and `$badfilter` stay in every shard and drive #681.
    shared: bool,
    /// A network rule, so the network pass can skip the other kinds unparsed.
    network: bool,
    /// A cosmetic rule (`##` / `#@#`), routed to `cosmetic_target` when packing.
    cosmetic: bool,
    /// A network rule a blocker's `NetworkContext` holds, so its scan parses it.
    in_context: bool,
    /// `is_plain_block`, which the segment of #925 compiles unscoped.
    plain: bool,
    /// What decides the rule's blocker.
    route: Route,
    /// Affinity types of the enclosing `!#safari_cb_affinity` block.
    affinity: Option<u8>,
}

struct ParsedList {
    /// The records in line order, in the chunks they were parsed in.
    chunks: Vec<Vec<Parsed>>,
    has_affinity: bool,
    /// A `!#` directive anywhere keeps the list out of #681 dedupe, as before.
    has_directive: bool,
    /// Every rule is an untyped `||host^` block or exception.
    hosts_only: bool,
    stats: Stats,
}

impl ParsedList {
    fn records(&self) -> impl Iterator<Item = &Parsed> + '_ {
        self.chunks.iter().flatten()
    }

    fn count(&self) -> usize {
        self.chunks.iter().map(Vec::len).sum()
    }
}

/// What `parse` reads from a list, so a list's records can be reused by any
/// plan with the same key. The text is hashed and its length kept beside the
/// hash; the records' offsets point into that text.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct ParseKey {
    text: u64,
    len: usize,
    trusted: bool,
    scope: u64,
    version: u32,
}

impl ParseKey {
    fn of(list: &ListSpec, text: u64, len: usize) -> ParseKey {
        ParseKey {
            text,
            len,
            trusted: list.trusted,
            scope: hash(&(&list.scope.exclude, &list.scope.only)),
            version: crate::OUTPUT_VERSION,
        }
    }
}

/// A list kept by the parse cache: its text, which the records' offsets point
/// into, and the records.
struct CacheEntry {
    key: ParseKey,
    /// The file the list was read from, as `ListSpec::cache_key`.
    file: Option<String>,
    text: Arc<ListText>,
    parsed: Arc<ParsedList>,
}

/// Parsed lists kept between plans. A plan keeps only the entries of its own
/// lists, so the cache holds one apply's lists and a changed list is parsed
/// again alone. The app clears it on phones after each apply.
#[derive(Default)]
pub struct ParseCache(Mutex<Vec<CacheEntry>>);

/// The cache `Plan::new` uses.
static PARSE_CACHE: ParseCache = ParseCache(Mutex::new(Vec::new()));

impl ParseCache {
    fn entries(&self) -> MutexGuard<'_, Vec<CacheEntry>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The entry of the list read from `file`, when its parse options are
    /// `list`'s. Its text is not read again.
    fn by_file(&self, file: &str, list: &ListSpec) -> Option<(ParseKey, Arc<ListText>, Arc<ParsedList>)> {
        self.entries()
            .iter()
            .find(|e| e.file.as_deref() == Some(file) && e.key == ParseKey::of(list, e.key.text, e.key.len))
            .map(|e| (e.key, e.text.clone(), e.parsed.clone()))
    }

    /// The entry for `text`, parsed now unless one has `key`; `file` is kept
    /// as the entry's file, so the next plan finds it by key.
    fn parsed(&self, key: ParseKey, file: Option<&str>, text: Arc<ListText>, list: &ListSpec) -> (Arc<ListText>, Arc<ParsedList>) {
        if let Some(hit) = self.entries().iter_mut().find(|e| e.key == key) {
            if file.is_some() {
                hit.file = file.map(str::to_owned);
            }
            return (hit.text.clone(), hit.parsed.clone());
        }
        let parsed = Arc::new(parse(list, &text));
        let mut entries = self.entries();
        if let Some(hit) = entries.iter().find(|e| e.key == key) {
            return (hit.text.clone(), hit.parsed.clone());
        }
        entries.push(CacheEntry { key, file: file.map(str::to_owned), text: text.clone(), parsed: parsed.clone() });
        (text, parsed)
    }

    fn keep(&self, keys: &[ParseKey]) {
        self.entries().retain(|e| keys.contains(&e.key));
    }

    /// Drops every entry. Plans in use keep the lists they already parsed.
    pub fn clear(&self) {
        self.entries().clear();
    }
}

/// The packing decided for one set of plan inputs, kept for the next plan
/// with the same inputs. One is kept: the app plans again with the same lists
/// when nothing changed, and the measured compiles of `pack` are the cost.
#[derive(Clone)]
struct PackDecision {
    key: u64,
    wide: Option<Wide>,
    duplicates: Vec<Vec<HashSet<u64>>>,
    measured_slots: Vec<Slot>,
    capacity: Option<Capacity>,
}

static PACK_CACHE: Mutex<Option<PackDecision>> = Mutex::new(None);

/// Empties the process-wide parse cache and the packing decision kept with it.
pub fn clear_parse_cache() {
    PARSE_CACHE.clear();
    *PACK_CACHE.lock().unwrap_or_else(PoisonError::into_inner) = None;
}

/// A list's text. A file's UTF-8 text stays mapped rather than on the heap.
pub struct ListText(Backing);

enum Backing {
    Owned(String),
    /// Checked as UTF-8 when mapped, and the map is never written.
    Mapped(Mmap),
}

impl Deref for ListText {
    type Target = str;

    fn deref(&self) -> &str {
        match &self.0 {
            Backing::Owned(text) => text,
            // SAFETY: `read_text` checked these bytes are UTF-8 when it mapped them.
            Backing::Mapped(map) => unsafe { std::str::from_utf8_unchecked(map) },
        }
    }
}

impl AsRef<str> for ListText {
    fn as_ref(&self) -> &str {
        self
    }
}

/// Reads a list file. Bytes that are not UTF-8 become U+FFFD, so one bad byte
/// does not fail the plan.
fn read_text(path: &str) -> std::io::Result<ListText> {
    let file = std::fs::File::open(path)?;
    // SAFETY: a list is replaced by rename, never written in place (see
    // `wbe_engine_open`), so the mapped bytes do not change under the plan.
    let mapped = match file.metadata()?.len() {
        0 => None,
        _ => unsafe { Mmap::map(&file) }.ok(),
    };
    let backing = match mapped {
        Some(map) if std::str::from_utf8(&map).is_ok() => Backing::Mapped(map),
        Some(map) => Backing::Owned(String::from_utf8_lossy(&map).into_owned()),
        None => Backing::Owned(String::from_utf8_lossy(&std::fs::read(path)?).into_owned()),
    };
    Ok(ListText(backing))
}

/// Records per network unit: the granularity at which rules are parsed and
/// compiled, so a unit's rules are the only ones held at once.
const UNIT_RECORDS: usize = 2048;

/// A run of records of one chunk of one list.
struct Unit {
    list: usize,
    chunk: usize,
    range: Range<usize>,
}

/// A `fmt::Write` that hashes the text it is given.
struct HashText<'a>(&'a mut DefaultHasher);

impl std::fmt::Write for HashText<'_> {
    fn write_str(&mut self, text: &str) -> std::fmt::Result {
        self.0.write(text.as_bytes());
        Ok(())
    }
}

/// What one list adds to a blocker, gathered by `Plan::scan` in one pass over
/// the list's rules, which are then dropped.
#[derive(Default)]
struct ListScan {
    /// Whether the blocker takes any rule of the list. A list it takes none
    /// from adds no stats and no admission counts.
    takes: bool,
    /// Admission identities of the kept rules, in order.
    admitted: Vec<u64>,
    /// The whole-set facts of the kept network rules.
    ctx: NetworkContext,
    /// Cosmetic and scriptlet rules kept, in order.
    others: Others,
}

impl ListScan {
    /// Adds `part`, the scan of a later range of the same list.
    fn absorb(&mut self, part: ListScan) {
        self.takes |= part.takes;
        self.admitted.extend(part.admitted);
        self.ctx.merge(part.ctx);
        self.others.cosmetic.extend(part.others.cosmetic);
        self.others.scriptlets.extend(part.others.scriptlets);
    }
}

pub struct Plan {
    opts: CompileOptions,
    lists: Vec<ListSpec>,
    /// Each list's text, as the records' offsets point into it.
    texts: Vec<Arc<ListText>>,
    parsed: Vec<Arc<ParsedList>>,
    targets: Vec<TargetSpec>,
    cosmetics: CosmeticScope,
    limits: Limits,
    extras: Vec<Extra>,
    /// List index -> rule identities a blocker other than this one owns (#681).
    duplicates: Vec<Vec<HashSet<u64>>>,
    /// Where the blocks exceptions can reach go, when they go to one blocker.
    wide: Option<Wide>,
    capacity: Option<Capacity>,
    /// `PlanRequest::known_targets`.
    known_targets: Vec<Option<KnownTarget>>,
    /// `PlanRequest::cache_pack_outputs_max_bytes`.
    pack_output_budget: usize,
    /// `PlanRequest::pack_max_concurrency`.
    pack_max_concurrency: usize,
    /// Measured slot sizes from `pack`, in target order.
    measured_slots: Vec<Slot>,
    /// Per target, the blocker `pack` compiled last, with its fingerprint, for
    /// `compile_unless` to take. Empty unless `pack_output_budget` is set.
    pack_outputs: Mutex<Vec<Option<(u64, TargetOutput)>>>,
    /// Per-target `#836` replicated rules, lazily computed for the current
    /// `self.wide` packing and cleared whenever `pack()` changes `self.wide`.
    replicated_cache: Vec<OnceLock<Vec<Rule>>>,
}

/// A packing that exceeds the limits: the budgets, and each slot's measured
/// size in target order.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Capacity {
    pub rules: usize,
    pub bytes: usize,
    pub slots: Vec<Slot>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct Slot {
    pub rules: usize,
    pub bytes: usize,
}

impl Capacity {
    pub fn message(&self) -> String {
        let slots = self
            .slots
            .iter()
            .map(|s| format!("{} rules/{} bytes", s.rules, s.bytes))
            .collect::<Vec<_>>()
            .join(", ");
        if self.bytes == 0 {
            format!(
                "selection exceeds content blocker budget after bounded repacking ({} rules per slot); measured slots: {slots}",
                self.rules
            )
        } else {
            format!(
                "selection exceeds content blocker budgets after bounded repacking ({} rules, {} bytes per slot); measured slots: {slots}",
                self.rules, self.bytes
            )
        }
    }
}

/// What one blocker may hold. The wide blocker gains rules from every list,
/// so a plan has one only while its measured output stays within these.
#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(default)]
pub struct Limits {
    /// Safari's rule limit per content blocker. 0 for a blocker built outside
    /// the shared plan: every blocker then keeps its own lists' blocks.
    pub rules: usize,
    /// The app's budget for a blocker's JSON. 0 disables the byte cap (macOS).
    pub bytes: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Limits { rules: 150_000, bytes: 19_000_000 }
    }
}

/// Where a plan's blocks go. Safari applies an exception only in its own
/// blocker, so each blocker keeps a copy of every exception that can match a
/// load one of its blocks matches (#836, `prune`), and an exception with a
/// wildcard is one more automaton WebKit runs over every URL. The wide
/// blocker takes the blocks exceptions can reach (`Route`) from every list.
/// The other blocks go to the fewest blockers that have room for them, the
/// wide one among them: each blocker with a block still keeps the exceptions
/// not anchored at a host.
#[derive(Clone, Debug)]
struct Wide {
    target: usize,
    /// Dedicated slot holding non-affinity cosmetic rules so network slots stay
    /// cosmetic-free and can omit `resource-type` behind a `top-document` barrier.
    cosmetic_target: Option<usize>,
    /// The sites (`Route::Site`) the plan's host exceptions name, sorted.
    excepted: Vec<u64>,
    /// Per list: whether some blocker compiles it.
    selected: Vec<bool>,
    /// The part (of 2^32) of the blocks no exception reaches that the wide
    /// blocker holds too.
    own: u64,
    /// The blockers that hold the rest of them.
    rest: Vec<usize>,
    /// Cumulative hash-space boundaries after measured repacking. Empty
    /// during the fixed-occupancy probe: movable blocks have no holder.
    shares: Option<Vec<(usize, u64)>>,
    /// Cumulative boundaries, by rule identity, of the blockers the blocks
    /// taken from the wide blocker are split over. Empty: the wide blocker.
    split: Vec<(usize, u64)>,
}

impl Wide {
    /// Whether the block at `p` goes to the wide blocker: one that is not
    /// anchored at a host, or one on a site an exception names.
    fn takes(&self, p: &Parsed) -> bool {
        self.takes_route(p.route, p.shared)
    }

    /// `takes`, for a rule with this route; `shared` for an exception.
    fn takes_route(&self, route: Route, shared: bool) -> bool {
        match route {
            Route::Wide => true,
            Route::Site(site) => !shared && self.excepted.binary_search(&site).is_ok(),
            Route::Identity => false,
        }
    }

    /// The blocker that holds a block with this route and identity.
    fn holder(&self, route: Route, identity: u64) -> usize {
        if self.takes_route(route, false) {
            return self.split.iter().find(|(_, end)| identity >> 32 < *end)
                .map_or(self.target, |(target, _)| *target);
        }
        if let Some(shares) = &self.shares {
            return shares.iter().find(|(_, end)| identity >> 32 < *end)
                .map_or(usize::MAX, |(target, _)| *target);
        }
        if self.rest.is_empty() || identity >> 32 < self.own {
            return self.target;
        }
        self.rest[(identity % self.rest.len() as u64) as usize]
    }
}

/// What a blocker's JSON comes to, estimated from the rule lines it is
/// compiled from: rules per line, then JSON bytes per line and per byte of
/// it. The most measured over the default lists and a 28-list selection, for
/// exceptions, the blocks the wide blocker takes, and the other blocks.
#[derive(Clone, Copy, Default)]
struct Size {
    rules: f64,
    bytes: f64,
}

impl Size {
    fn of(output: &CompileOutput) -> Self {
        Self { rules: output.webkit.rules() as f64, bytes: output.webkit.as_str().len() as f64 }
    }

    fn within(self, limits: &Limits) -> bool {
        self.rules <= limits.rules as f64 && (limits.bytes == 0 || self.bytes <= limits.bytes as f64)
    }

    const SHARED: (f64, f64, f64) = (1.3, 90.0, 6.0);
    const TAKEN: (f64, f64, f64) = (1.05, 65.0, 1.3);
    const REST: (f64, f64, f64) = (1.0, 60.0, 1.0);
    /// The part of a limit an estimate may fill. The estimate is calibrated on
    /// two setups; measured output decides whether the allocation is usable.
    const ROOM: f64 = 0.88;

    fn add(&mut self, line: &str, (rules, each, bytes): (f64, f64, f64)) {
        self.rules += rules;
        self.bytes += each + bytes * line.len() as f64;
    }

    fn plus(self, other: Size, part: f64) -> Size {
        Size { rules: self.rules + other.rules * part, bytes: self.bytes + other.bytes * part }
    }

    fn fits(self, limits: &Limits) -> bool {
        self.rules <= limits.rules as f64 * Size::ROOM
            && (limits.bytes == 0 || self.bytes <= limits.bytes as f64 * Size::ROOM)
    }

    /// The fraction of the tighter limit this size uses.
    fn ratio(self, limits: &Limits) -> f64 {
        let rules = self.rules / limits.rules as f64;
        if limits.bytes == 0 {
            rules
        } else {
            rules.max(self.bytes / limits.bytes as f64)
        }
    }
}

/// Cumulative hash-space boundaries for `targets` in proportion to `weights`,
/// the last one at the top of the space.
fn boundaries(targets: &[usize], weights: &[f64]) -> Vec<(usize, u64)> {
    let total: f64 = weights.iter().sum();
    let mut end = 0.0;
    let mut split: Vec<(usize, u64)> = targets.iter().zip(weights).map(|(&target, weight)| {
        end += weight / total;
        (target, (end * (1u64 << 32) as f64).round() as u64)
    }).collect();
    split.last_mut().unwrap().1 = 1u64 << 32;
    split
}

/// The parse of one list: its cache key, text, and records.
type Loaded = (ParseKey, Arc<ListText>, Arc<ParsedList>);

/// The list's parse from `cache`: by its file when the cache knows the file,
/// else from its text or its file's text, which is then parsed or found by hash.
fn load(cache: &ParseCache, list: &ListSpec) -> Result<Loaded, String> {
    if let Some(hit) = list.cache_key.as_deref().and_then(|file| cache.by_file(file, list)) {
        return Ok(hit);
    }
    let text = match &list.path {
        Some(path) => {
            if !list.text.is_empty() {
                return Err(format!("list {} specifies both path and text", list.id));
            }
            read_text(path).map_err(|error| format!("cannot read list {}: {error}", list.id))?
        }
        None => ListText(Backing::Owned(list.text.clone())),
    };
    let key = ParseKey::of(list, hash(&*text), text.len());
    let (text, parsed) = cache.parsed(key, list.cache_key.as_deref(), Arc::new(text), list);
    Ok((key, text, parsed))
}

impl Plan {
    /// Panics when a list file cannot be read; `try_new` reports it.
    pub fn new(request: PlanRequest) -> Plan {
        Plan::with_cache(request, &PARSE_CACHE)
    }

    /// `new`, with a list file that cannot be read reported as an error.
    pub fn try_new(request: PlanRequest) -> Result<Plan, String> {
        Plan::try_with_cache(request, &PARSE_CACHE)
    }

    /// `new`, taking each list's parse from `cache` when the cache has it.
    pub fn with_cache(request: PlanRequest, cache: &ParseCache) -> Plan {
        Plan::try_with_cache(request, cache).expect("list files are readable")
    }

    /// `with_cache`, with a list file that cannot be read reported as an error.
    pub fn try_with_cache(mut request: PlanRequest, cache: &ParseCache) -> Result<Plan, String> {
        let opts = CompileOptions {
            safari: SafariVersion::new(request.safari.0, request.safari.1),
        };
        let loaded = parallel_indices(request.lists.len(), |i| load(cache, &request.lists[i]))
            .into_iter()
            .collect::<Result<Vec<Loaded>, String>>()?;
        let keys: Vec<ParseKey> = loaded.iter().map(|(key, ..)| *key).collect();
        if !request.retain_parse_cache {
            cache.keep(&keys);
        }
        // The cache and the plan hold the text now; the request's copies go.
        for list in &mut request.lists {
            list.text = String::new();
        }
        let (texts, parsed) = loaded.into_iter().map(|(_, text, parsed)| (text, parsed)).unzip();
        let target_count = request.targets.len();
        let mut plan = Plan {
            opts,
            lists: request.lists,
            texts,
            parsed,
            targets: request.targets,
            cosmetics: request.cosmetics,
            limits: request.limits,
            extras: request.extras,
            duplicates: Vec::new(),
            wide: None,
            capacity: None,
            known_targets: request.known_targets,
            pack_output_budget: request.cache_pack_outputs_max_bytes,
            pack_max_concurrency: request.pack_max_concurrency,
            measured_slots: Vec::new(),
            pack_outputs: Mutex::new(Vec::new()),
            replicated_cache: (0..target_count).map(|_| OnceLock::new()).collect(),
        };
        plan.decide(&keys, request.skip_pack);
        Ok(plan)
    }

    fn pack_extras(&self, target: usize) -> &[Extra] {
        let own = &self.targets[target].extras;
        if own.is_empty() { &self.extras } else { own }
    }

    /// Sets the wide blocker, the #681 duplicates, and the capacity: from the
    /// packing kept for these inputs when it is the same, else by packing.
    fn decide(&mut self, keys: &[ParseKey], skip_pack: bool) {
        let pages: Vec<bool> = self.lists.iter().map(|l| l.blocks_pages).collect();
        let key = hash(&(keys, pages, format!("{:?}{:?}{:?}{:?}{:?}", self.opts, self.targets, self.cosmetics, self.limits, self.extras)));
        let kept = PACK_CACHE.lock().unwrap_or_else(PoisonError::into_inner).as_ref().filter(|d| d.key == key).cloned();
        if let Some(decision) = kept {
            self.wide = decision.wide;
            self.duplicates = decision.duplicates;
            self.measured_slots = decision.measured_slots;
            self.capacity = decision.capacity;
            return;
        }
        self.wide = self.wide();
        self.duplicates = self.duplicate_rules();
        if skip_pack {
            if self.limits.rules > 0 && (0..self.targets.len()).any(|t| {
                let fp = self.fingerprint(t, self.pack_extras(t));
                self.known_targets.get(t).and_then(Option::as_ref).is_some_and(|k|
                    k.fingerprint == format!("{fp:016x}")
                        && !(Size { rules: k.rules as f64, bytes: k.bytes as f64 }).within(&self.limits))
            }) {
                self.capacity = Some(Capacity { rules: self.limits.rules, bytes: self.limits.bytes, slots: Vec::new() });
            }
            return;
        }
        self.capacity = self.pack().err();
        let decision = PackDecision {
            key,
            wide: self.wide.clone(),
            duplicates: self.duplicates.clone(),
            measured_slots: self.measured_slots.clone(),
            capacity: self.capacity.clone(),
        };
        *PACK_CACHE.lock().unwrap_or_else(PoisonError::into_inner) = Some(decision);
    }

    /// Measured slot sizes from `pack`, in target order. Empty when `limits.rules == 0`.
    pub fn measured_slots(&self) -> &[Slot] {
        &self.measured_slots
    }

    /// The measured packing when it exceeds the limits, else None. The plan is
    /// still usable: callers decide whether to reject it, and no rule is
    /// truncated or discarded to satisfy a budget.
    pub fn capacity(&self) -> Option<&Capacity> {
        self.capacity.as_ref()
    }

    /// Verifies the measured list packing. Callers must reject a failed plan.
    pub fn check_capacity(&self) -> Result<(), String> {
        self.capacity.as_ref().map_or(Ok(()), |capacity| Err(capacity.message()))
    }

    /// Extras are supplied after planning, so their final output needs its own
    /// check too. The caller's byte budget must reserve its finalization extras.
    pub fn check_output(&self, output: &CompileOutput) -> Result<(), String> {
        let size = Size::of(output);
        if self.limits.rules == 0 || size.within(&self.limits) {
            Ok(())
        } else if self.limits.bytes == 0 {
            Err(format!("content blocker capacity exceeded: {} rules (budget: {} rules)",
                size.rules, self.limits.rules))
        } else {
            Err(format!("content blocker capacity exceeded: {} rules, {} bytes (budgets: {} rules, {} bytes)",
                size.rules, size.bytes, self.limits.rules, self.limits.bytes))
        }
    }

    /// Each blocker's size under the current packing. A target whose
    /// fingerprint `known_targets` gives is measured from those numbers and not
    /// compiled. The blockers compiled here are kept, within
    /// `pack_output_budget`, for `compile_unless`; non-kept outputs drop
    /// immediately after measuring, and this pass replaces the last.
    fn sizes(&mut self) -> Vec<Size> {
        self.pack_outputs.lock().unwrap_or_else(PoisonError::into_inner).clear();
        let kept = Mutex::new(((0..self.targets.len()).map(|_| None).collect::<Vec<_>>(), 0usize));
        let sizes = parallel_indices_capped(self.targets.len(), self.pack_max_concurrency, |t| {
            let extras = self.pack_extras(t);
            let (fingerprint, replicated) = self.fingerprinted(t, extras);
            if let Some(known) = self.known_targets.get(t).and_then(Option::as_ref) {
                if known.fingerprint == format!("{fingerprint:016x}") {
                    return Size { rules: known.rules as f64, bytes: known.bytes as f64 };
                }
            }
            let output = self.compile_with(t, extras, fingerprint, replicated);
            let (size, bytes) = (Size::of(&output.output), output.output.webkit.as_str().len());
            if self.pack_output_budget > 0 && bytes <= self.pack_output_budget {
                let mut guard = kept.lock().unwrap_or_else(PoisonError::into_inner);
                if guard.1 + bytes <= self.pack_output_budget {
                    guard.1 += bytes;
                    guard.0[t] = Some((fingerprint, output));
                    return size;
                }
            }
            size
        });
        *self.pack_outputs.lock().unwrap_or_else(PoisonError::into_inner) =
            kept.into_inner().unwrap_or_else(PoisonError::into_inner).0;
        self.measured_slots = sizes.iter().map(|s| Slot { rules: s.rules as usize, bytes: s.bytes as usize }).collect();
        sizes
    }

    /// Estimates choose the initial packing, never whether it can ship. If it
    /// overflows, the wide blocker's blocks are split over the fewest blockers
    /// whose measured sizes fit. Failing that, the shard assignments compile.
    fn pack(&mut self) -> Result<(), Capacity> {
        crate::cancel::check();
        if self.limits.rules == 0 {
            return Ok(());
        }
        let mut sizes = self.sizes();
        crate::cancel::check();
        if sizes.iter().all(|s| s.within(&self.limits)) {
            return Ok(());
        }
        // Measured compiles per plan, the first one included.
        let mut budget = 15;
        if self.split_wide(&mut budget) {
            return Ok(());
        }
        crate::cancel::check();
        // The original shard assignments can split blocks the wide optimization
        // keeps together. Compile that valid fallback before declaring failure.
        self.wide = None;
        self.reset_replicated_cache();
        self.duplicates = self.duplicate_rules();
        sizes = self.sizes();
        crate::cancel::check();
        if sizes.iter().all(|s| s.within(&self.limits)) {
            return Ok(());
        }
        Err(Capacity {
            rules: self.limits.rules,
            bytes: self.limits.bytes,
            slots: sizes.iter().map(|s| Slot { rules: s.rules as usize, bytes: s.bytes as usize }).collect(),
        })
    }

    /// Splits the wide blocker's taken blocks over the fewest blockers that
    /// fit, and sets their shares. False when none fits within `budget`
    /// compiles, or when a blocker the wide blocker cannot move is over a limit.
    fn split_wide(&mut self, budget: &mut usize) -> bool {
        let Some((target, cosmetic_target)) = self.wide.as_ref().map(|w| (w.target, w.cosmetic_target)) else {
            return false;
        };
        let limits = self.limits;
        let Some(base) = self.probe(Vec::new(), budget) else {
            return false;
        };
        if base.iter().enumerate().any(|(t, s)| t != target && !s.within(&limits)) {
            return false;
        }
        if base[target].within(&limits) {
            return self.rebalance(&base, cosmetic_target, budget).is_some()
                || (cosmetic_target.is_some() && self.rebalance(&base, None, budget).is_some());
        }
        // Each wide blocker can fill about 0.85 of a limit before its fixed
        // blocks alone leave too little room, so fewer blockers would not fit.
        let fewest = (base[target].ratio(&limits) / 0.85).ceil() as usize;
        let blockers = self.targets.len();
        let mut others: Vec<usize> = (0..blockers).filter(|&t| t != target).collect();
        others.sort_by_key(|&t| Some(t) == cosmetic_target);
        for k in fewest.max(2)..=blockers {
            // The wide blocker, then cosmetic-free slots, with cosmetic_target last.
            let mut slots = vec![target];
            slots.extend(others.iter().copied().take(k - 1));
            let mut weights = vec![1.0; k];
            let mut fixed = Vec::new();
            for _ in 0..3 {
                let Some(sizes) = self.probe(boundaries(&slots, &weights), budget) else {
                    return false;
                };
                fixed = sizes;
                // Stop probing at 0.9 of a limit, keeping a tenth of each slot
                // for the movable blocks that rebalancing places there.
                if fixed.iter().all(|s| s.ratio(&limits) <= 0.9) {
                    break;
                }
                for (weight, &t) in weights.iter_mut().zip(&slots) {
                    *weight /= fixed[t].ratio(&limits).max(1e-6);
                }
            }
            if fixed.iter().all(|s| s.within(&limits))
                && self.rebalance(&fixed, cosmetic_target.filter(|_| k < blockers), budget).is_some()
            {
                return true;
            }
        }
        false
    }

    /// Shares of the movable blocks, corrected from each blocker's measured
    /// size over its fixed occupancy `fixed`. Returns the sizes once all fit,
    /// leaving those shares set; None when they do not fit within six rounds.
    fn rebalance(&mut self, fixed: &[Size], exclude: Option<usize>, budget: &mut usize) -> Option<Vec<Size>> {
        let limits = self.limits;
        let targets: Vec<usize> = (0..fixed.len()).filter(|&t| Some(t) != exclude).collect();
        if targets.is_empty() {
            return None;
        }
        let mut weights: Vec<f64> = targets.iter().map(|&t| (1.0 - fixed[t].ratio(&limits)).max(0.0)).collect();
        let mut last = None;
        for _ in 0..6 {
            if weights.iter().sum::<f64>() == 0.0 {
                return None;
            }
            let shares = boundaries(&targets, &weights);
            if last.as_ref() == Some(&shares) {
                return None;
            }
            self.wide.as_mut()?.shares = Some(shares.clone());
            let sizes = self.measure(budget)?;
            if sizes.iter().all(|s| s.within(&limits)) {
                return Some(sizes);
            }
            for (weight, &t) in weights.iter_mut().zip(&targets) {
                let (size, base) = (sizes[t], fixed[t]);
                let rules = (limits.rules as f64 - base.rules) / (size.rules - base.rules).max(1.0);
                let scale = if limits.bytes == 0 {
                    rules
                } else {
                    let bytes = (limits.bytes as f64 - base.bytes) / (size.bytes - base.bytes).max(1.0);
                    bytes.min(rules)
                };
                *weight *= scale.max(0.0);
            }
            last = Some(shares);
        }
        None
    }

    /// Sizes with the movable blocks of the wide blocker held by no blocker,
    /// and its taken blocks split over `split`.
    fn probe(&mut self, split: Vec<(usize, u64)>, budget: &mut usize) -> Option<Vec<Size>> {
        let wide = self.wide.as_mut()?;
        wide.split = split;
        wide.shares = Some(Vec::new());
        self.measure(budget)
    }

    /// Drops cached replicated rules after `pack()` mutates `self.wide`.
    fn reset_replicated_cache(&mut self) {
        for slot in &mut self.replicated_cache {
            slot.take();
        }
    }

    /// Each blocker's size under the current shares, one compile each, or
    /// None once `budget` compiles are spent.
    fn measure(&mut self, budget: &mut usize) -> Option<Vec<Size>> {
        *budget = budget.checked_sub(1)?;
        self.reset_replicated_cache();
        self.duplicates = self.duplicate_rules();
        Some(self.sizes())
    }

    /// The rule a record stands for, parsed again from its line exactly as
    /// `parse` did.
    fn rule(&self, list: usize, p: &Parsed) -> Rule {
        let spec = &self.lists[list];
        let mut rule = parse_one(self.line(list, p), SourceRef::default(), spec.trusted, &mut Stats::default())
            .expect("indexed record parses back");
        // The user's own exception for a host lifts the page block too. Another
        // list's would only lift the page's hides.
        if let Rule::Network(r) = &mut rule {
            let pages = self.blocks_pages(list)
                || r.exception && spec.blocks_pages && (0..self.lists.len()).any(|l| self.blocks_pages(l));
            if pages && is_bare_host(r) {
                r.types = ResourceTypes::all().difference(ResourceTypes::POPUP);
            }
        }
        rule
    }

    /// Whether `list`'s blocks cover top-level pages (`ListSpec::blocks_pages`).
    fn blocks_pages(&self, list: usize) -> bool {
        self.lists[list].blocks_pages && self.parsed[list].hosts_only
    }

    /// The line of the rule at `p`.
    fn line(&self, list: usize, p: &Parsed) -> &str {
        let text: &str = &self.texts[list];
        text[p.offset..].lines().next().unwrap_or_default()
    }

    pub fn target_count(&self) -> usize {
        self.targets.len()
    }

    fn assigned(&self, target: usize, list: usize) -> Option<&TargetList> {
        self.targets[target].lists.iter().find(|l| l.list == list)
    }

    /// The wide blocker: the first of those with the fewest rules assigned.
    /// None for a single blocker or for a zero rule limit. Measured output
    /// decides whether this optimization fits, not the estimate.
    fn wide(&self) -> Option<Wide> {
        // Nothing fits a zero limit, not even a plan with no exceptions.
        if self.limits.rules == 0 {
            return None;
        }
        let load = |t: &TargetSpec| -> usize {
            t.lists.iter().map(|a| self.parsed[a.list].count() / a.shard.map_or(1, |(_, n)| n as usize)).sum()
        };
        // In steps of 16,384 rules, so that an update moving two blockers'
        // sizes past each other seldom moves the wide blocker, which would
        // change every blocker's output.
        let target = (0..self.targets.len()).min_by_key(|&t| load(&self.targets[t]) >> 14).filter(|_| self.targets.len() > 1)?;
        let mut excepted: Vec<u64> = self
            .parsed
            .iter()
            .flat_map(|list| list.records())
            .filter_map(|p| match p.route {
                Route::Site(site) if p.shared => Some(site),
                _ => None,
            })
            .collect();
        excepted.sort_unstable();
        excepted.dedup();
        let selected: Vec<bool> = (0..self.lists.len())
            .map(|l| self.targets.iter().any(|t| t.lists.iter().any(|a| a.list == l)))
            .collect();
        let network_block_count: usize = self
            .parsed
            .iter()
            .enumerate()
            .filter(|&(l, _)| selected[l])
            .map(|(_, parsed)| parsed.records().filter(|p| p.network && !p.shared).count())
            .sum();
        let has_cosmetics = self.opts.safari.at_least(15, 0)
            && self.targets.len() > 1
            && network_block_count >= 8
            && self.parsed.iter().enumerate().any(|(l, parsed)| {
                selected[l] && !parsed.has_affinity && parsed.records().any(|p| p.cosmetic)
            });
        // Keep all non-affinity cosmetics on one slot other than `wide.target`
        // so `wide.target` (and every other network slot) stays cosmetic-free
        // and can omit `resource-type` behind a `top-document` barrier.
        let cosmetic_target = has_cosmetics.then(|| {
            (0..self.targets.len())
                .filter(|&t| t != target)
                .min_by_key(|&t| load(&self.targets[t]) >> 14)
                .unwrap_or(0)
        });
        let mut wide = Wide {
            target,
            cosmetic_target,
            excepted,
            selected,
            own: 0,
            rest: Vec::new(),
            shares: None,
            split: Vec::new(),
        };
        // The wide blocker holds every exception of the plan and the blocks
        // it takes. A blocker of the rest keeps the exceptions that are not
        // anchored at a site, whose blocks are all in the wide one.
        let (mut taken, mut kept, mut rest) = (Size::default(), Size::default(), Size::default());
        for (l, parsed) in self.parsed.iter().enumerate() {
            let placed = parsed.records().filter(|p| p.network && wide.selected[l] && !(parsed.has_affinity && p.affinity.is_some()));
            for p in placed {
                let line = self.line(l, p);
                if p.shared {
                    taken.add(line, Size::SHARED);
                    if !matches!(p.route, Route::Site(_)) {
                        kept.add(line, Size::SHARED);
                    }
                } else if wide.takes(p) {
                    taken.add(line, Size::TAKEN);
                } else {
                    rest.add(line, Size::REST);
                }
            }
        }
        // The fewest blockers the rest fits, preferring cosmetic-free slots so
        // `cosmetic_target` stays cosmetic-only unless all other slots fill up.
        let mut others: Vec<usize> = (0..self.targets.len()).filter(|&t| t != target).collect();
        others.sort_by_key(|&t| Some(t) == cosmetic_target);
        let (taken_load, kept_load, rest_load) = if self.limits.bytes == 0 {
            (taken.rules, kept.rules, rest.rules)
        } else {
            (taken.bytes, kept.bytes, rest.bytes)
        };
        for count in 0..=others.len() {
            let part = match count {
                0 => 1.0,
                _ if rest_load == 0.0 => 0.0,
                n => {
                    let even = (rest_load + n as f64 * (kept_load - taken_load)) / ((n + 1) as f64 * rest_load);
                    (even.clamp(0.0, 1.0) * 64.0).round() / 64.0
                }
            };
            let fits = taken.plus(rest, part).fits(&self.limits)
                && (count == 0 || kept.plus(rest, (1.0 - part) / count as f64).fits(&self.limits));
            if fits || count == others.len() {
                wide.own = (part * (1u64 << 32) as f64) as u64;
                wide.rest = others[..count].to_vec();
                break;
            }
        }
        Some(wide)
    }

    /// Whether blocker `target` holds the rule at `p` of `list`: its affinity
    /// types, the blocker the plan's blocks go to, or else its shard.
    fn holds(&self, target: usize, list: usize, p: &Parsed) -> bool {
        // Hides share one blocker, affinity or not: one in another blocker would
        // cost it the barrier.
        if let Some(ct) = self.wide.as_ref().and_then(|w| w.cosmetic_target).filter(|_| p.cosmetic) {
            return target == ct && self.wide.as_ref().is_some_and(|w| w.selected[list]);
        }
        if let (true, Some(mask)) = (self.parsed[list].has_affinity, p.affinity) {
            return mask & slot_types(self.targets[target].slot) != 0;
        }
        // A block goes where the plan's blocks go, whatever its list's blockers.
        if let Some(wide) = self.wide.as_ref().filter(|_| p.network && !p.shared) {
            return target == wide.holder(p.route, p.identity) && wide.selected[list];
        }
        self.assigned(target, list).is_some_and(|a| p.shared || a.shard.map_or(true, |(i, n)| p.identity % n as u64 == i as u64))
    }

    /// Whether blocker `target` keeps the rule at `p` of `list`: it holds the
    /// rule, and it is no #681 duplicate of another blocker's.
    fn keeps(&self, target: usize, list: usize, p: &Parsed) -> bool {
        self.holds(target, list, p) && !self.duplicates[target][list].contains(&p.identity)
    }

    /// Whether `target` is the first blocker keeping `p` of `list`, so shared
    /// or multi-slot rules are not double-counted when callers sum `admitted`.
    fn counts_admitted(&self, target: usize, list: usize, p: &Parsed) -> bool {
        if !p.shared && p.affinity.is_none() {
            return true;
        }
        !(0..target).any(|prev| self.keeps(prev, list, p))
    }

    /// One pass over records `range` of `list` for blocker `target`, which
    /// keeps what the compile needs from them and drops the rules themselves.
    /// The #925 segment's blocks count too: an exception must see their hosts.
    fn scan(&self, target: usize, unit: &Unit) -> ListScan {
        let list = unit.list;
        let scope = &self.lists[list].scope;
        let mut out = ListScan::default();
        for p in &self.parsed[list].chunks[unit.chunk][unit.range.clone()] {
            if !self.keeps(target, list, p) {
                continue;
            }
            let counts = self.counts_admitted(target, list, p);
            // Unscoped, the rule is kept as it is, and only its identity counts.
            if p.network && !p.in_context && scope.is_empty() {
                out.takes = true;
                if counts {
                    out.admitted.push(p.identity);
                }
                continue;
            }
            let mut rules = Vec::new();
            scoped(self.rule(list, p), scope, &mut rules);
            out.takes |= !rules.is_empty();
            for rule in rules {
                let Some(rule) = self.cosmetic_scoped(rule) else {
                    continue;
                };
                if counts {
                    out.admitted.push(identity(raw(&rule)));
                }
                match rule {
                    Rule::Network(r) => out.ctx.add(&r),
                    Rule::Cosmetic(r) => out.others.cosmetic.push(r),
                    Rule::Scriptlet(r) => out.others.scriptlets.push(r),
                }
            }
        }
        out
    }

    /// The record ranges every blocker's passes work on, in list order.
    fn record_units(&self) -> Vec<Unit> {
        let mut units = Vec::new();
        for (list, parsed) in self.parsed.iter().enumerate() {
            for (chunk, records) in parsed.chunks.iter().enumerate() {
                for start in (0..records.len()).step_by(UNIT_RECORDS) {
                    let range = start..(start + UNIT_RECORDS).min(records.len());
                    units.push(Unit { list, chunk, range });
                }
            }
        }
        units
    }

    /// `scan` for every list, the record ranges in parallel and merged per list.
    fn scans(&self, target: usize) -> Vec<ListScan> {
        let units = self.record_units();
        let parts = parallel_indices(units.len(), |u| (units[u].list, self.scan(target, &units[u])));
        let mut lists: Vec<ListScan> = (0..self.lists.len()).map(|_| ListScan::default()).collect();
        for (list, part) in parts {
            lists[list].absorb(part);
        }
        lists
    }

    /// The network rules `scan` adds to the blocker's set from records `range`
    /// of `list`, in order. Parsed again, so a unit can be compiled on its own.
    /// A rule `ctx`'s `$badfilter` rules cancel is dropped before its scope
    /// changes it.
    fn network_unit(
        &self,
        ctx: &NetworkContext,
        target: usize,
        unit: &Unit,
        segment: Option<usize>,
    ) -> Vec<NetworkRule> {
        let list = unit.list;
        let scope = &self.lists[list].scope;
        let mut out = Vec::new();
        for p in self.parsed[list].chunks[unit.chunk][unit.range.clone()].iter().filter(|p| p.network) {
            if !self.keeps(target, list, p) {
                continue;
            }
            // Badfilters cancel a rule before the list's scope narrows it.
            // Unscoped lists let `compile_units` run `surviving` once instead of twice.
            let mut rules = Vec::new();
            match self.rule(list, p) {
                Rule::Network(r) if scope.is_empty() => {
                    rules.push(Rule::Network(r));
                }
                Rule::Network(r) => {
                    for r in surviving(ctx, *r) {
                        scoped(Rule::Network(Box::new(r)), scope, &mut rules);
                    }
                }
                rule => scoped(rule, scope, &mut rules),
            }
            for rule in rules {
                if Some(list) == segment && is_plain_block(&rule) {
                    continue;
                }
                if let Rule::Network(r) = rule {
                    out.push(*r);
                }
            }
        }
        out
    }

    /// #681: a rule several blockers would compile goes to the first, list
    /// order, among blockers whose exceptions are the same.
    fn duplicate_rules(&self) -> Vec<Vec<HashSet<u64>>> {
        let mut duplicates =
            vec![vec![HashSet::new(); self.lists.len()]; self.targets.len()];
        let contexts: Vec<u64> = (0..self.targets.len())
            .map(|t| {
                let mut exceptions: Vec<u64> = Vec::new();
                for list in 0..self.lists.len() {
                    let parsed = &self.parsed[list];
                    let types = slot_types(self.targets[t].slot);
                    let assigned = self.assigned(t, list).is_some();
                    for p in parsed.records().filter(|p| p.shared) {
                        let included = match (parsed.has_affinity, p.affinity) {
                            (true, Some(mask)) => mask & types != 0,
                            _ => assigned,
                        };
                        if included {
                            exceptions.push(p.identity);
                        }
                    }
                }
                exceptions.sort_unstable();
                exceptions.dedup();
                hash(&exceptions)
            })
            .collect();
        let mut owner: HashMap<(u64, u64), usize> = HashMap::new();
        for list in 0..self.lists.len() {
            let parsed = &self.parsed[list];
            // A page block is no duplicate of the same line in a list without one.
            if parsed.has_affinity || parsed.has_directive || self.blocks_pages(list) {
                continue;
            }
            for t in 0..self.targets.len() {
                for p in parsed.records().filter(|p| !p.shared && self.holds(t, list, p)) {
                    match owner.get(&(contexts[t], p.identity)) {
                        Some(&first) if first != t => {
                            // Swift crossTargetDuplicateRules removes only the losing target's copy.
                            duplicates[t][list].insert(p.identity);
                        }
                        Some(_) => {}
                        None => {
                            owner.insert((contexts[t], p.identity), t);
                        }
                    }
                }
            }
        }
        duplicates
    }

    /// One blocker's output, with its admitted counts.
    /// Changes whenever the rules `compile_target(target, extras)` writes could:
    /// the lines it keeps with their lists' scope and trust, the #836 exceptions
    /// copied in, its extras, and the shared options. Comments and rules other
    /// blockers keep leave it alone. Only `Stats` can lag, which counts whole lists.
    pub fn fingerprint(&self, target: usize, extras: &[Extra]) -> u64 {
        self.fingerprinted(target, extras).0
    }

    /// The fingerprint of `target`'s output, and the rules that other blockers'
    /// exceptions copy into it, which the output is compiled from.
    fn fingerprinted(&self, target: usize, extras: &[Extra]) -> (u64, &[Rule]) {
        let replicated = self.replicated(target);
        (self.fingerprint_of(target, extras, replicated), replicated)
    }

    fn fingerprint_of(&self, target: usize, extras: &[Extra], replicated: &[Rule]) -> u64 {
        let mut h = DefaultHasher::new();
        crate::OUTPUT_VERSION.hash(&mut h);
        format!("{:?}{:?}", self.opts, self.cosmetics).hash(&mut h);
        self.targets[target].slot.hash(&mut h);
        self.segment_list(target).map(|l| self.lists[l].id.as_str()).hash(&mut h);
        let any_blocks_pages = (0..self.lists.len()).any(|l| self.blocks_pages(l));
        for (list, spec) in self.lists.iter().enumerate() {
            if self.assigned(target, list).is_none()
                && !self.parsed[list].has_affinity
                && !self.wide.as_ref().is_some_and(|w| w.selected[list])
            {
                continue;
            }
            let list_blocks_pages = self.blocks_pages(list);
            let mut took = false;
            for p in self.parsed[list].records().filter(|p| self.keeps(target, list, p)) {
                if !took {
                    (&spec.id, spec.trusted).hash(&mut h);
                    format!("{:?}", spec.scope).hash(&mut h);
                    took = true;
                }
                let promotes_pages =
                    list_blocks_pages || (p.shared && p.network && spec.blocks_pages && any_blocks_pages);
                (self.line(list, p), self.counts_admitted(target, list, p), promotes_pages).hash(&mut h);
            }
            if took {
                h.write_u8(0xfe);
            }
        }
        // The rule's Debug text, hashed as it is written: the same bytes as
        // `format!("{rule:?}").hash`, without a string per rule.
        for rule in replicated {
            let mut text = HashText(&mut h);
            std::fmt::Write::write_fmt(&mut text, format_args!("{rule:?}")).expect("hash");
            h.write_u8(0xff);
        }
        for extra in extras {
            (&extra.text, extra.trusted, extra.every_blocker).hash(&mut h);
            if extra.every_blocker {
                for rule in parse_list(&extra.text, 0, extra.trusted, &mut Stats::default()) {
                    self.keeps_extra(target, true, &rule).hash(&mut h);
                }
            }
        }
        h.finish()
    }

    pub fn compile_target(&self, target: usize, extras: &[Extra]) -> TargetOutput {
        self.compile_unless(target, extras, None)
            .expect("nothing known, so the blocker compiles")
    }

    /// `compile_target`, except that when `known` is this blocker's fingerprint
    /// for these arguments, nothing is compiled and the result is None.
    pub fn compile_unless(&self, target: usize, extras: &[Extra], known: Option<u64>) -> Option<TargetOutput> {
        let (fingerprint, replicated) = self.fingerprinted(target, extras);
        if known == Some(fingerprint) {
            return None;
        }
        if let Some(output) = self.take_pack_output(target, fingerprint) {
            return Some(output);
        }
        Some(self.compile_with(target, extras, fingerprint, replicated))
    }

    /// The blocker `pack` compiled for `target` at `fingerprint`, taken out of
    /// the kept outputs: it is returned once, and the next call compiles.
    fn take_pack_output(&self, target: usize, fingerprint: u64) -> Option<TargetOutput> {
        let mut kept = self.pack_outputs.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = kept.get_mut(target)?;
        if slot.as_ref()?.0 != fingerprint {
            return None;
        }
        slot.take().map(|(_, output)| output)
    }

    /// `target`'s blocker compiled from its lists and `extras`, given the
    /// `fingerprint` and replicated rules `fingerprinted` returned for them.
    fn compile_with(&self, target: usize, extras: &[Extra], fingerprint: u64, replicated: &[Rule]) -> TargetOutput {
        crate::cancel::check();
        let segment_list = self.segment_list(target);
        let scans = self.scans(target);

        let mut stats = Stats::default();
        let mut admitted = BTreeMap::new();
        let mut seen = HashSet::new();
        let mut has_rules = false;
        let mut ctx = NetworkContext::default();
        let mut others = Others::default();
        // Network rules come in units: one range of records per list, then the
        // replicated and extra rules.
        for (list, scan) in scans.into_iter().enumerate() {
            if scan.takes {
                has_rules = true;
                stats.merge(&self.parsed[list].stats);
                let count = admitted.entry(self.lists[list].id.clone()).or_insert(0u64);
                for id in scan.admitted {
                    if seen.insert(id) {
                        *count += 1;
                    }
                }
            }
            ctx.merge(scan.ctx);
            others.cosmetic.extend(scan.others.cosmetic);
            others.scriptlets.extend(scan.others.scriptlets);
        }
        let units = self.record_units();
        let mut tail = Vec::new();
        for rule in replicated {
            match rule {
                Rule::Network(r) => {
                    ctx.add(r);
                    tail.push((**r).clone());
                }
                Rule::Cosmetic(r) => others.cosmetic.push(r.clone()),
                Rule::Scriptlet(r) => others.scriptlets.push(r.clone()),
            }
        }
        for (i, extra) in extras.iter().enumerate() {
            let mut extra_stats = Stats::default();
            for rule in parse_list(
                &extra.text,
                (self.lists.len() + i) as u32,
                extra.trusted,
                &mut extra_stats,
            ) {
                if !self.keeps_extra(target, extra.every_blocker, &rule) {
                    continue;
                }
                match self.cosmetic_scoped(rule) {
                    Some(Rule::Network(r)) => {
                        ctx.add(&r);
                        tail.push(*r);
                    }
                    Some(Rule::Cosmetic(r)) => others.cosmetic.push(r),
                    Some(Rule::Scriptlet(r)) => others.scriptlets.push(r),
                    None => {}
                }
            }
            stats.merge(&extra_stats);
        }
        // Empty slot fast path: skip unit dispatch, arena setup, and thread work
        // when this target carries no blocks, hides, or scriptlets (exceptions alone
        // cannot cancel rules in another blocker, and active blockers already emit
        // runtime page exceptions).
        if !has_rules
            && !tail.iter().any(|r| !r.exception)
            && !others.cosmetic.iter().any(|c| !c.exception)
            && others.scriptlets.is_empty()
        {
            return TargetOutput {
                output: CompileOutput {
                    webkit: WebkitJson::default(),
                    runtime: Vec::new(),
                    stats,
                },
                admitted,
                fingerprint,
            };
        }
        let has_cosmetic_hides = others.cosmetic.iter().any(|r| !r.exception);
        let admitted_total: u64 = admitted.values().sum::<u64>() + tail.len() as u64;
        let use_barrier = !has_cosmetic_hides
            && self.opts.safari.at_least(15, 0)
            && admitted_total >= 8;
        // The rules are held through the compile; spare capacity would be too.
        others.cosmetic.shrink_to_fit();
        others.scriptlets.shrink_to_fit();
        // The segment's ignore rules also cancel hides before them on its
        // excluded sites. It cannot lead the hides instead: a hide exception
        // applies to every load of its page and would lift the segment's
        // blocks. Dropping the segment wherever a hide can fire would drop it
        // in nearly every blocker and bring back #925.
        // #925: the segment's blocks lead the network rules, then one ignore
        // rule per excluded site; the exceptions after them can lift those
        // blocks. Hides and their exceptions come before all of them.
        let mut seen = Seen::default();
        let front = segment_list.map(|list| {
            // The blocker's context, so every `$badfilter` it holds applies.
            let segment = |_| {
                let plain = self.parsed[list].records().filter(|p| p.plain && self.keeps(target, list, p));
                plain.filter_map(|p| match self.rule(list, p) {
                    Rule::Network(r) => Some(*r),
                    _ => None,
                })
                .collect()
            };
            let front = compile_blocker(
                &ctx,
                1,
                segment,
                Others::default(),
                &self.opts,
                Stats::default(),
                &mut seen,
                &WebkitJson::default(),
                use_barrier,
            )
            .webkit;
            let ignores = ignore_rules(&self.lists[list].scope.exclude);
            WebkitJson::join([&front, &WebkitJson::from_rules(&ignores)])
        });
        let tail = Mutex::new(Some(tail));
        let output = compile_blocker(
            &ctx,
            units.len() + 1,
            |unit| match units.get(unit) {
                Some(unit) => self.network_unit(&ctx, target, unit, segment_list),
                None => tail.lock().expect("tail lock").take().expect("tail unit once"),
            },
            others,
            &self.opts,
            stats,
            &mut seen,
            &front.unwrap_or_default(),
            use_barrier,
        );
        TargetOutput {
            output,
            admitted,
            fingerprint,
        }
    }

    /// Routes `every_blocker` rules to a single owning slot when wide packing
    /// is active: network blocks to their wide holder, cosmetic hides to
    /// `cosmetic_target` (keeping network slots barrier-eligible and empty slots
    /// empty), and scriptlets once to the wide target.
    fn keeps_extra(&self, target: usize, every_blocker: bool, rule: &Rule) -> bool {
        let Some(w) = self.wide.as_ref().filter(|_| every_blocker) else {
            return true;
        };
        match rule {
            Rule::Network(_) if !is_shared(rule) => {
                w.holder(Route::of(rule), identity(raw(rule))) == target
            }
            Rule::Cosmetic(c) if !c.exception => {
                let cosmetic_owner = w.cosmetic_target.unwrap_or_else(|| {
                    (0..self.targets.len())
                        .find(|&t| t != w.target && !w.rest.contains(&t))
                        .unwrap_or(w.target)
                });
                cosmetic_owner == target
            }
            Rule::Scriptlet(_) => w.target == target,
            _ => true,
        }
    }

    /// #925: the largest list of this blocker with excluded sites, plain
    /// blocks, and no #681 duplicates compiles its plain blocks unconditioned,
    /// then one ignore rule per excluded site. Only one list per blocker can: a
    /// second ignore would cancel the first list's blocks.
    fn segment_list(&self, target: usize) -> Option<usize> {
        (0..self.lists.len())
            .filter(|&l| {
                let scope = &self.lists[l].scope;
                !scope.exclude.is_empty()
                    && scope.exclude.iter().all(|s| can_ignore_site(s))
                    && scope.only.is_none()
                    && !self.parsed[l].has_affinity
                    && !self.blocks_pages(l)
                    && self.duplicates[target][l].is_empty()
                    && self.parsed[l].records().any(|p| p.plain && self.keeps(target, l, p))
            })
            .max_by_key(|&l| self.parsed[l].count())
    }

    fn cosmetic_scoped(&self, mut rule: Rule) -> Option<Rule> {
        let Rule::Cosmetic(r) = &mut rule else {
            return Some(rule);
        };
        if !self.cosmetics.generic && !r.exception && r.domains.include.is_empty() {
            return None;
        }
        if self.cosmetics.sites.is_empty() {
            return Some(rule);
        }
        let restricted = restrict(&r.domains, &self.cosmetics.sites)?;
        narrow(&mut r.domains, &mut r.raw, restricted);
        Some(rule)
    }

    /// #836: the exceptions and `$badfilter`s this blocker does not hold, since
    /// Safari applies an exception only in its own blocker. Every blocker gets
    /// every one of them, held or copied, as a host exception can lift a block
    /// naming no host (`/ads.`, `||ads`); `prune` drops those no earlier rule
    /// can match. Affinity still decides where a rule is held.
    fn replicated(&self, target: usize) -> &[Rule] {
        self.replicated_cache[target]
            .get_or_init(|| self.compute_replicated(target))
            .as_slice()
    }

    fn compute_replicated(&self, target: usize) -> Vec<Rule> {
        // An empty slot holding no blocks, no cosmetics, and no assigned lists
        // has nothing for replicated exceptions to cancel.
        let target_has_any_rules = !self.targets[target].lists.is_empty()
            || self.parsed.iter().any(|p| p.has_affinity)
            || self.wide.as_ref().is_some_and(|w| {
                w.target == target
                    || w.cosmetic_target == Some(target)
                    || w.rest.contains(&target)
                    || w.split.iter().any(|&(t, _)| t == target)
                    || w.shares.as_ref().is_some_and(|s| s.iter().any(|&(t, _)| t == target))
            });
        if !target_has_any_rules {
            return Vec::new();
        }
        // Only slots that can hold cosmetic hides need `#@#` cosmetic exceptions.
        let needs_cosmetic_exceptions = self.wide.as_ref().map_or(true, |w| {
            w.cosmetic_target.is_none() || w.cosmetic_target == Some(target)
        });
        let units = self.record_units();
        // Records are read per range, in parallel; the `seen` check that makes
        // each rule count once runs after, in order.
        let candidates = parallel_indices(units.len(), |u| {
            let Unit { list, chunk, range } = &units[u];
            let (list, chunk) = (*list, *chunk);
            let mut found = Vec::new();
            for p in &self.parsed[list].chunks[chunk][range.clone()] {
                let copied = p.shared && (p.network || p.cosmetic && needs_cosmetic_exceptions);
                if copied && !self.holds(target, list, p) {
                    scoped(self.rule(list, p), &self.lists[list].scope, &mut found);
                }
            }
            found
        });
        let mut seen = HashSet::new();
        let unique = candidates.into_iter().flatten().filter(|rule| seen.insert(identity(raw(rule))));
        unique.filter_map(|rule| self.cosmetic_scoped(rule)).collect()
    }
}

/// Bytes of list text one thread parses at a time. Chunks end at line ends.
const PARSE_CHUNK: usize = 1 << 20;

/// The records of `list`. Each rule is parsed again from its line when a
/// blocker needs it (`Plan::rule`), with the list's index, so the index is not
/// needed here.
fn parse(list: &ListSpec, text: &str) -> ParsedList {
    parse_chunked(list, text, PARSE_CHUNK)
}

/// `parse` with chunks of about `chunk_bytes`, parsed in parallel. The records
/// and stats are the same whatever the chunk size.
fn parse_chunked(list: &ListSpec, text: &str, chunk_bytes: usize) -> ParsedList {
    let spans = line_spans(text, chunk_bytes);
    // Check once per file instead of rescanning the full file per span.
    let has_affinity_marker = text.contains(AFFINITY);
    // An affinity block's types carry from one line to the next, so each span
    // starts in the block the lines before it leave open.
    let mut open = None;
    let opens: Vec<Option<u8>> = spans
        .iter()
        .map(|(range, _)| {
            let start = open;
            if has_affinity_marker {
                open = text[range.clone()].lines().filter_map(affinity_directive).last().unwrap_or(open);
            }
            start
        })
        .collect();
    let parse = |i: usize| parse_lines(list, text, spans[i].0.clone(), spans[i].1, opens[i]);
    let parts = if spans.len() == 1 { vec![parse(0)] } else { parallel_indices(spans.len(), parse) };
    let mut merged = ParsedList {
        chunks: Vec::with_capacity(parts.len()),
        has_affinity: false,
        has_directive: false,
        hosts_only: true,
        stats: Stats::default(),
    };
    for part in parts {
        merged.has_affinity |= part.has_affinity;
        merged.has_directive |= part.has_directive;
        merged.hosts_only &= part.hosts_only;
        merged.stats.merge(&part.stats);
        merged.chunks.extend(part.chunks);
    }
    merged
}

/// Byte ranges of `text` of about `chunk_bytes` each, ending after a newline,
/// with `(byte_range, line_count)`.
pub(crate) fn line_spans(text: &str, chunk_bytes: usize) -> Vec<(Range<usize>, usize)> {
    let bytes = text.as_bytes();
    let mut spans = Vec::new();
    let mut start = 0;
    loop {
        let end = if bytes.len() - start <= chunk_bytes {
            bytes.len()
        } else {
            memchr::memchr(b'\n', &bytes[start + chunk_bytes..])
                .map_or(bytes.len(), |at| start + chunk_bytes + at + 1)
        };
        let newlines = memchr::memchr_iter(b'\n', &bytes[start..end]).count();
        let line_count = newlines + usize::from(end > start && bytes[end - 1] != b'\n');
        spans.push((start..end, line_count));
        start = end;
        if start == bytes.len() {
            return spans;
        }
    }
}

/// The records of the lines of `list.text` in `span`, whose first line is in
/// the affinity block `affinity`.
fn parse_lines(
    list: &ListSpec,
    full: &str,
    span: Range<usize>,
    line_count: usize,
    mut affinity: Option<u8>,
) -> ParsedList {
    let text = &full[span];
    let mut stats = Stats::default();
    // Sized up front: growing it would leave the old buffers behind.
    let mut rules = Vec::with_capacity(line_count);
    let mut has_affinity = false;
    let mut has_directive = false;
    let mut hosts_only = true;
    // Lines are parsed one at a time so affinity blocks can be tracked.
    for line in text.lines() {
        if let Some(types) = affinity_directive(line) {
            has_affinity = true;
            affinity = types;
            continue;
        }
        if line.trim().starts_with("!#") {
            has_directive = true;
        }
        let offset = line.as_ptr() as usize - full.as_ptr() as usize;
        if let Some(rule) = parse_one(line, SourceRef::default(), list.trusted, &mut stats) {
            let in_context = matches!(&rule, Rule::Network(r) if NetworkContext::holds(r));
            hosts_only = hosts_only && matches!(&rule, Rule::Network(r) if is_bare_host(r));
            rules.push(Parsed {
                offset,
                identity: identity_in_scope(raw(&rule), &list.scope),
                shared: is_shared(&rule),
                network: matches!(&rule, Rule::Network(_)),
                cosmetic: matches!(&rule, Rule::Cosmetic(_)),
                in_context,
                plain: is_plain_block(&rule),
                route: Route::of(&rule),
                affinity,
            });
        }
    }
    // Capacity past the records would stay in the cache.
    rules.shrink_to_fit();
    ParsedList {
        chunks: vec![rules],
        has_affinity,
        has_directive,
        hosts_only,
        stats,
    }
}

const AFFINITY: &str = "!#safari_cb_affinity";

/// The affinity types a `!#safari_cb_affinity(...)` line opens, when `line` is one.
fn affinity_directive(line: &str) -> Option<Option<u8>> {
    let rest = line.trim().strip_prefix(AFFINITY)?;
    Some(rest.strip_prefix('(').and_then(|r| r.strip_suffix(')')).and_then(affinity_mask))
}

/// AdGuard's content blocker types: general, privacy, social, other, custom, security.
fn affinity_mask(names: &str) -> Option<u8> {
    let mask = names.split(',').fold(0u8, |mask, name| {
        mask | match name.trim() {
            "general" => 1,
            "privacy" => 2,
            "social" => 4,
            "other" => 8,
            "custom" => 16,
            "security" => 32,
            "all" => 63,
            _ => 0,
        }
    });
    (mask != 0).then_some(mask)
}

/// The affinity types of a wBlock blocker slot.
fn slot_types(slot: u8) -> u8 {
    match slot {
        1 => 1,
        2 => 2,
        3 => 4 | 32,
        4 => 8,
        5 => 16,
        _ => 8,
    }
}

fn raw(rule: &Rule) -> &str {
    match rule {
        Rule::Network(r) => &r.raw,
        Rule::Cosmetic(r) => &r.raw,
        Rule::Scriptlet(r) => &r.raw,
    }
}

fn is_shared(rule: &Rule) -> bool {
    match rule {
        Rule::Network(r) => r.exception || r.badfilter,
        Rule::Cosmetic(r) => r.exception,
        Rule::Scriptlet(r) => r.exception,
    }
}

fn hash<T: Hash + ?Sized>(value: &T) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

/// Identity of a rule line: hostnames and non-regex patterns compare
/// case-insensitively (wBlock's `FilterRuleAnalysis.ruleIdentity`).
fn identity(raw: &str) -> u64 {
    let raw = raw.trim();
    let (head, lower, tail) = if let Some((at, _)) = crate::parse::cosmetic::find_marker(raw) {
        let (domains, rest) = raw.split_at(at);
        if domains.contains('/') {
            return hash(raw);
        }
        ("", domains, rest)
    } else {
        let body = raw.strip_prefix("@@").unwrap_or(raw);
        let dollar = body.find('$').unwrap_or(body.len());
        let (pattern, options) = body.split_at(dollar);
        let case_sensitive = options
            .split(',')
            .any(|o| o.trim_start_matches('$') == "match-case");
        if pattern.starts_with('/') || case_sensitive {
            return hash(raw);
        }
        (&raw[..raw.len() - body.len()], pattern, options)
    };
    // `hash` of `head + lower.to_ascii_lowercase() + tail`, without building it.
    let mut hasher = DefaultHasher::new();
    hasher.write(head.as_bytes());
    let mut buf = [0u8; 64];
    for chunk in lower.as_bytes().chunks(buf.len()) {
        let buf = &mut buf[..chunk.len()];
        buf.copy_from_slice(chunk);
        buf.make_ascii_lowercase();
        hasher.write(buf);
    }
    hasher.write(tail.as_bytes());
    hasher.write_u8(0xff);
    hasher.finish()
}

/// Lists with different site scopes compile one rule differently, so the
/// scope is part of the identity used for #681 and shards.
fn identity_in_scope(raw: &str, scope: &SiteScope) -> u64 {
    let id = identity(raw);
    if scope.is_empty() {
        id
    } else {
        hash(&(id, &scope.exclude, &scope.only))
    }
}

/// A site as a domain matcher: `name.*` is an entity.
fn matcher(site: &str) -> DomainMatcher {
    match site.strip_suffix(".*") {
        Some(name) => DomainMatcher::Entity(name.to_string()),
        None => DomainMatcher::Hostname(site.to_string()),
    }
}

/// `None` for a regex or ancestor, which name no site to narrow.
fn site(m: &DomainMatcher) -> Option<String> {
    matches!(m, DomainMatcher::Hostname(_) | DomainMatcher::Entity(_)).then(|| m.text())
}

/// Whether `host` matches everything `site` does. `name.*` covers each
/// `name.<ending>` and its subdomains; a plain host never covers a pattern.
fn covers(host: &str, site: &str) -> bool {
    if crate::host_within(site, host) {
        return true;
    }
    let Some(name) = host.strip_suffix(".*") else {
        return false;
    };
    let name = format!(".{name}.");
    let dotted = format!(".{site}");
    if site.ends_with(".*") {
        dotted.ends_with(&format!("{name}*"))
    } else {
        dotted
            .find(&name)
            .is_some_and(|at| at + name.len() < dotted.len())
    }
}


/// Whether `host` and `site` share pages while neither covers the other
/// (e.g. `www.google.*` vs `google.com`, or `shop.*` vs `com`).
fn overlaps(host: &str, site: &str) -> bool {
    let (name, plain) = match (host.strip_suffix(".*"), site.strip_suffix(".*")) {
        (Some(name), None) => (name, site),
        (None, Some(name)) => (name, host),
        _ => return false,
    };
    name.match_indices('.').any(|(at, _)| {
        plain
            .strip_prefix(&name[at + 1..])
            .is_some_and(|ending| ending.starts_with('.'))
    }) || crate::is_public_suffix(plain)
}

/// Narrows a domain list so it never matches an excluded site, and (with
/// `only`) matches nothing outside the selected sites. `None` when nothing is
/// left. Reachable excluded sites go into `skip` so they never cancel other
/// lists' rules.
fn restrict(domains: &DomainList, scope: &SiteScope) -> Option<DomainList> {
    let positives: Vec<String> = domains.include.iter().filter_map(site).collect();
    let regex_includes: Vec<DomainMatcher> = domains
        .include
        .iter()
        .filter(|m| site(m).is_none())
        .cloned()
        .collect();
    let negated: Vec<String> = domains.exclude.iter().filter_map(site).collect();
    // An entity negation (`~name.*`) only reliably negates an entity, not a plain host.
    let negates = |s: &str| {
        negated
            .iter()
            .any(|n| covers(n, s) && (s.ends_with(".*") || !n.ends_with(".*")))
    };
    if let Some(only) = &scope.only {
        let mut intersection: Vec<String> = Vec::new();
        for s in only {
            if positives.is_empty() && regex_includes.is_empty() {
                intersection.push(s.clone());
            }
            for host in &positives {
                if covers(host, s) {
                    intersection.push(s.clone());
                } else if covers(s, host) {
                    intersection.push(host.clone());
                }
            }
        }
        intersection.retain(|h| !negates(h));
        intersection.sort();
        intersection.dedup();
        if intersection.is_empty() {
            return None;
        }
        let narrowed = DomainList {
            include: intersection.iter().map(|s| matcher(s)).collect(),
            ..domains.clone()
        };
        return restrict(
            &narrowed,
            &SiteScope {
                exclude: scope.exclude.clone(),
                only: None,
            },
        );
    }
    let mut list = domains.clone();
    if positives.is_empty() && regex_includes.is_empty() {
        list.skip.extend(scope.exclude.iter().map(|s| matcher(s)));
        return Some(list);
    }
    let kept: Vec<String> = positives
        .iter()
        .filter(|h| !scope.exclude.iter().any(|s| covers(s, h)))
        .cloned()
        .collect();
    if kept.is_empty() && regex_includes.is_empty() {
        return None;
    }
    let inside = scope.exclude.iter().filter(|s| {
        (!regex_includes.is_empty()
            || kept.iter().any(|h| h != *s && (covers(h, s) || overlaps(h, s))))
            && !negates(s)
    });
    list.skip.extend(inside.map(|s| matcher(s)));
    list.include = kept.iter().map(|s| matcher(s)).collect();
    list.include.extend(regex_includes);
    Some(list)
}

/// Gives a cosmetic or scriptlet rule its narrowed domains, in `raw` too so
/// the runtime engine applies the same scope as Safari.
fn narrow(domains: &mut DomainList, raw: &mut String, restricted: DomainList) {
    *domains = restricted;
    *raw = with_domains(raw, domains);
}

/// The host a page-only exception (`@@||host^$document`) applies to.
fn page_host(r: &NetworkRule) -> Option<String> {
    let page_only = r.exception
        && !r.scope.is_empty()
        && r.from.include.is_empty()
        && r.types.difference(crate::ast::ResourceTypes::DOC).is_empty();
    page_only
        .then(|| crate::compile::split_host(&r.pattern))
        .flatten()
        .filter(|(_, rest)| rest.starts_with(['^', '/']))
        .map(|(host, _)| host)
}

/// Applies a list's site scope to one rule: zero rules when it no longer
/// applies anywhere or has no valid restated line for the runtime engine.
fn scoped(rule: Rule, scope: &SiteScope, out: &mut Vec<Rule>) {
    if scope.is_empty() || matches!(&rule, Rule::Network(r) if r.badfilter) {
        out.push(rule);
        return;
    }
    match rule {
        Rule::Network(mut r) => {
            if let Some(host) = page_host(&r) {
                let page = DomainList {
                    include: vec![DomainMatcher::Hostname(host.clone())],
                    ..r.from.clone()
                };
                let Some(restricted) = restrict(&page, scope) else {
                    return;
                };
                if scope.only.is_some()
                    && restricted.include != [DomainMatcher::Hostname(host)]
                {
                    r.from = restricted;
                } else {
                    r.from.skip.extend(restricted.skip);
                }
            } else {
                let Some(restricted) = restrict(&r.from, scope) else {
                    return;
                };
                r.from = restricted;
            }
            if let Some(raw) = restate(&r) {
                r.raw = raw;
                out.push(Rule::Network(r));
            }
        }
        Rule::Cosmetic(mut r) => {
            let Some(restricted) = restrict(&r.domains, scope) else {
                return;
            };
            narrow(&mut r.domains, &mut r.raw, restricted);
            out.push(Rule::Cosmetic(r));
        }
        Rule::Scriptlet(mut r) => {
            let Some(restricted) = restrict(&r.domains, scope) else {
                return;
            };
            narrow(&mut r.domains, &mut r.raw, restricted);
            out.push(Rule::Scriptlet(r));
        }
    }
}

/// A block Safari enforces natively with no positive page domain, which an
/// ignore rule placed after it can cancel for excluded sites (#925).
/// What decides the blocker of a rule (`Wide`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Route {
    /// The list's assignment and the rule's identity.
    Identity,
    /// A block or exception anchored at a whole host, with the hash of the
    /// host's registrable domain. A block goes to the wide blocker when an
    /// exception names its site.
    Site(u64),
    /// A block not anchored at a whole host (`/ads/`, `||ads`, `||google.*^`),
    /// which can match a load that any exception matches.
    Wide,
}

impl Route {
    fn of(rule: &Rule) -> Route {
        let Rule::Network(r) = rule else {
            return Route::Identity;
        };
        // A page exception (`$document`, `$generichide`) names its page, not
        // the loads it lifts.
        if r.badfilter || !r.scope.is_empty() {
            return Route::Identity;
        }
        // `prune::anchor` reads the compiled filter the same way.
        let host = crate::compile::split_host(&r.pattern).filter(|(_, rest)| {
            rest.starts_with(['^', '/', ':', '?']) || rest.is_empty() && r.pattern.right_anchored
        });
        // A public suffix (`||com/ads.js`) is every site under it.
        match host.as_ref().and_then(|(host, _)| crate::registrable_domain(host)) {
            Some(site) => Route::Site(hash(site)),
            None if r.exception => Route::Identity,
            None => Route::Wide,
        }
    }
}

/// `||host^` or `@@||host^` with no options.
fn is_bare_host(r: &NetworkRule) -> bool {
    crate::compile::split_host(&r.pattern).is_some_and(|(_, rest)| rest.is_empty() || rest == "^")
        && *r == NetworkRule { pattern: r.pattern.clone(), exception: r.exception, raw: r.raw.clone(), source: r.source, ..Default::default() }
}

fn is_plain_block(rule: &Rule) -> bool {
    // Explicit `$document` blocks are excluded so they stay in Phase 3
    // post-barrier tiers when the `top-document` barrier is active.
    const NATIVE: ResourceTypes = ResourceTypes::SCRIPT
        .union(ResourceTypes::IMAGE)
        .union(ResourceTypes::CSS)
        .union(ResourceTypes::XHR)
        .union(ResourceTypes::FRAME)
        .union(ResourceTypes::PING)
        .union(ResourceTypes::MEDIA)
        .union(ResourceTypes::FONT)
        .union(ResourceTypes::WEBSOCKET)
        .union(ResourceTypes::OTHER);
    let Rule::Network(r) = rule else { return false };
    !r.exception
        && !r.badfilter
        && !r.important
        && r.action == NetworkAction::Block
        && r.from.include.is_empty()
        && r.to.is_empty()
        && r.denyallow.is_empty()
        && r.method.include.is_empty()
        && r.method.exclude.is_empty()
        && r.runtime_only_options.is_empty()
        && r.scope.is_empty()
        && matches!(r.party, Party::Any | Party::First | Party::Third)
        && NATIVE.contains(r.types)
        && NATIVE.contains(r.negated_types)
}

fn can_ignore_site(site: &str) -> bool {
    domain_top_url(&matcher(site)).is_some()
}

/// Batches the ignore rules that lift a #925 segment on excluded sites into one
/// host-anchored `if-top-url` rule. The condition is never `if-domain`: WebKit
/// looks for that anywhere in the page URL, so any page could lift the segment
/// by naming the site in its query (see `regex::host_top_url`).
fn ignore_rules(sites: &[String]) -> Vec<WkRule> {
    let mut top_urls: Vec<String> = sites
        .iter()
        .filter_map(|site| domain_top_url(&matcher(site)))
        .flatten()
        .collect();
    if top_urls.is_empty() {
        return Vec::new();
    }
    top_urls.sort_unstable();
    top_urls.dedup();
    vec![WkRule {
        trigger: WkTrigger {
            url_filter: ".*".into(),
            if_top_url: Some(top_urls),
            ..Default::default()
        },
        action: WkAction::IgnorePreviousRules,
    }]
}

impl Stats {
    pub(crate) fn merge(&mut self, other: &Stats) {
        self.lines += other.lines;
        self.rules += other.rules;
        for (reason, n) in &other.dropped {
            *self.dropped.entry(reason.clone()).or_default() += n;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::collections::HashSet;

    /// The rules blocker `target` keeps from `list`, site scope applied.
    fn included(plan: &Plan, target: usize, list: usize) -> Vec<Rule> {
        let scope = &plan.lists[list].scope;
        let mut out = Vec::new();
        for p in plan.parsed[list].records() {
            if plan.keeps(target, list, p) {
                scoped(plan.rule(list, p), scope, &mut out);
            }
        }
        out
    }

    fn plan(lists: Value, targets: Value, cosmetics: Value) -> Plan {
        Plan::new(serde_json::from_value(json!({"safari": [18, 0], "lists": lists, "targets": targets, "cosmetics": cosmetics})).unwrap())
    }

    /// `plan`, for blockers Safari would limit to `rules` rules each.
    fn plan_within(rules: usize, lists: Value, targets: Value) -> Plan {
        let limits = json!({"rules": rules});
        Plan::new(serde_json::from_value(json!({"safari": [18, 0], "lists": lists, "targets": targets, "limits": limits})).unwrap())
    }

    fn rules(plan: &Plan, target: usize) -> Vec<Value> {
        serde_json::from_str(&crate::webkit::to_json(
            &plan.compile_target(target, &[]).output.webkit,
        ))
        .unwrap()
    }

    fn two_lists(left: &str, right: &str) -> Plan {
        plan(
            json!([{ "id":"left", "text":left }, { "id":"right", "text":right }]),
            json!([{ "slot":1, "lists":[{"list":0}] }, { "slot":2, "lists":[{"list":1}] }]),
            json!({}),
        )
    }

    fn two_list_request(left: &str, right: &str, scope: Value) -> PlanRequest {
        serde_json::from_value(json!({
            "safari": [18, 0],
            "lists": [{ "id": "left", "text": left, "scope": scope }, { "id": "right", "text": right }],
            "targets": [{ "slot": 1, "lists": [{"list": 0}, {"list": 1}] }],
        }))
        .unwrap()
    }

    #[test]
    fn parse_cache_reparses_only_changed_lists() {
        let cache = ParseCache::default();
        let first = Plan::with_cache(two_list_request("||a.example^", "||b.example^", json!({})), &cache);
        let changed = "||c.example^\n||d.example^";
        let second = Plan::with_cache(two_list_request("||a.example^", changed, json!({})), &cache);
        assert!(Arc::ptr_eq(&first.parsed[0], &second.parsed[0]));
        assert!(!Arc::ptr_eq(&first.parsed[1], &second.parsed[1]));
        // The new entry replaces the old one: the cache holds one plan's lists.
        assert_eq!(cache.entries().len(), 2);
        let fresh = Plan::new(two_list_request("||a.example^", changed, json!({})));
        assert_eq!(rules(&second, 0), rules(&fresh, 0));
        // A site scope changes what the records hold, so it is part of the key.
        let scoped = Plan::with_cache(
            two_list_request("||a.example^", changed, json!({"exclude": ["a.example"]})),
            &cache,
        );
        assert!(!Arc::ptr_eq(&second.parsed[0], &scoped.parsed[0]));
        cache.clear();
        assert!(cache.entries().is_empty());
    }

    #[test]
    fn file_list_is_not_read_again_once_its_key_is_cached() {
        let path = std::env::temp_dir().join(format!("wbe-apply-key-{}", std::process::id()));
        std::fs::write(&path, "||one.example^\n").unwrap();
        let file = path.to_str().unwrap().to_owned();
        let request = |key: Option<&str>| -> PlanRequest {
            serde_json::from_value(json!({
                "safari": [18, 0],
                "lists": [{"id": "list", "path": file, "cache_key": key}],
                "targets": [{"slot": 1, "lists": [{"list": 0}]}]
            }))
            .unwrap()
        };
        let cache = ParseCache::default();
        let first = Plan::try_with_cache(request(Some("key")), &cache).unwrap();
        std::fs::remove_file(&path).unwrap();
        // The file is gone, yet its key still finds the parse: nothing was read.
        let second = Plan::try_with_cache(request(Some("key")), &cache).unwrap();
        assert!(Arc::ptr_eq(&first.parsed[0], &second.parsed[0]));
        assert_eq!(rules(&first, 0), rules(&second, 0));
        assert!(Plan::try_with_cache(request(None), &cache).is_err());
    }

    #[test]
    fn list_file_with_invalid_utf8_still_plans() {
        let path = std::env::temp_dir().join(format!("wbe-apply-utf8-{}", std::process::id()));
        std::fs::write(&path, b"||one.example^\n# \xff\n||two.example^\n").unwrap();
        let file = path.to_str().unwrap().to_owned();
        let request: PlanRequest = serde_json::from_value(json!({
            "safari": [18, 0],
            "lists": [{"id": "list", "path": file}],
            "targets": [{"slot": 1, "lists": [{"list": 0}]}]
        }))
        .unwrap();
        let plan = Plan::try_new(request);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(rules(&plan.unwrap(), 0).len(), 4);
    }

    #[test]
    fn packing_decision_follows_the_extras_it_measures() {
        let request = |extras: Value| -> PlanRequest {
            serde_json::from_value(json!({
                "safari": [18, 0], "limits": {"rules": 1},
                "lists": [{"id": "list", "text": "||one.example^$script"}],
                "targets": [{"slot": 1, "lists": [{"list": 0}]}, {"slot": 2, "lists": []}],
                "extras": extras
            }))
            .unwrap()
        };
        let extra = json!([{"text": "||two.example^$script"}]);
        assert!(Plan::new(request(json!([]))).capacity().is_none());
        // The same lists with the extra measure over the limit. The packing kept
        // for the first plan must not answer for this one.
        assert!(Plan::new(request(extra)).capacity().is_some());
        assert!(Plan::new(request(json!([]))).capacity().is_none());
    }

    #[test]
    fn chunked_parse_matches_one_piece() {
        let text: String = (0..300)
            .map(|i| match i % 4 {
                _ if i % 50 == 7 => format!("!#safari_cb_affinity{}\n", ["(privacy)", "", "(general,social)"][i % 3]),
                0 => format!("||ad{i}.example^$third-party\n"),
                1 => format!("! comment {i}\n"),
                2 => format!("@@||ad{}.example^\r\n", i - 2),
                _ => format!("example.com##.ad-{i}\n"),
            })
            .collect();
        let list = one_list_request(&text).lists.remove(0);
        let records = |parsed: &ParsedList| -> Vec<(usize, u64, bool, bool, Option<u8>)> {
            parsed
                .records()
                .map(|p| (p.offset, p.identity, p.shared, p.network, p.affinity))
                .collect()
        };
        let whole = parse_chunked(&list, &list.text, usize::MAX);
        for chunk in [1, 64, 1000] {
            let chunked = parse_chunked(&list, &list.text, chunk);
            assert!(chunked.chunks.len() > 1, "chunk {chunk} gives one chunk");
            assert_eq!(records(&chunked), records(&whole), "chunk {chunk}");
            assert_eq!(chunked.has_affinity, whole.has_affinity);
            assert_eq!(chunked.stats.lines, whole.stats.lines);
            assert_eq!(chunked.stats.rules, whole.stats.rules);
        }
    }

    #[test]
    fn untyped_host_blocks_allow_top_level_navigation_while_explicit_document_blocks() {
        let plan = plan(
            json!([{
                "id": "list",
                "text": "||bn5x.net^\n0.0.0.0 hosts.example\n||Mixed.Example^\n||phish.example^$document\n||scam.example^$all\n"
            }]),
            json!([{ "slot": 1, "lists": [{ "list": 0 }] }]),
            json!({}),
        );
        for url in ["https://disneyplus.bn5x.net/c/123?u=https://disneyplus.com/", "https://hosts.example/", "https://mixed.example/"] {
            assert!(!verdict(&plan, url, url, "document", false).blocked, "top-level nav should pass: {url}");
            assert!(verdict(&plan, url, "https://filmarks.com/", "script", false).blocked, "subresource should block: {url}");
        }
        for url in ["https://phish.example/", "https://scam.example/"] {
            assert!(verdict(&plan, url, url, "document", false).blocked, "explicit $document/$all must block: {url}");
        }
    }

    #[test]
    fn cross_blocker_cosmetic_exception() {
        let plan = two_lists("##.consent-dialog", "example.com#@#.consent-dialog");
        let output = rules(&plan, 0);
        assert!(
            output.iter().any(|r| r["trigger"]["unless-domain"]
                .to_string()
                .contains("example.com")),
            "{output:?}"
        );
    }

    #[test]
    fn cross_blocker_wildcard_exception() {
        let plan = two_lists("||cdn.example^", "@@*$script,domain=example.com");
        assert!(rules(&plan, 0)
            .iter()
            .any(|r| r["action"]["type"] == "ignore-previous-rules"));
    }

    #[test]
    fn cross_blocker_badfilter() {
        let plan = two_lists("||cdn.example^", "||cdn.example^$badfilter");
        assert!(rules(&plan, 0).is_empty());
    }

    #[test]
    fn excluded_segment_respects_badfilter() {
        let plan = plan(
            json!([{ "id":"list", "text":"||cdn.example^\n||cdn.example^$badfilter", "scope":{"exclude":["other.com"]} }]),
            json!([{ "slot":1, "lists":[{"list":0}] }]),
            json!({}),
        );
        assert!(!rules(&plan, 0)
            .iter()
            .any(|r| r["action"]["type"] == "block"));
    }

    #[test]
    fn badfilter_cancels_across_site_scopes() {
        // uBO's own filters `$badfilter` rules of other lists; a site scope on
        // either list must not keep the filter alive.
        let scopes = [json!({}), json!({"exclude":["other.com"]}), json!({"only":["news.com"]})];
        for block_scope in &scopes {
            for bad_scope in &scopes {
                for targets in [json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
                                json!([{"slot":1,"lists":[{"list":0}]}, {"slot":2,"lists":[{"list":1}]}])] {
                    let plan = plan(
                        json!([{"id":"a", "text":"||cdn.example^\n||keep.example^", "scope":block_scope},
                               {"id":"b", "text":"||cdn.example^$badfilter", "scope":bad_scope}]),
                        targets,
                        json!({}),
                    );
                    let rules = rules(&plan, 0);
                    assert!(!rules.iter().any(|r| r["trigger"]["url-filter"].as_str().unwrap().contains("cdn")),
                        "{block_scope} {bad_scope}: {rules:?}");
                }
            }
        }
    }

    #[test]
    fn fingerprint_follows_only_what_a_blocker_compiles() {
        let make = |a: &str, b: &str| {
            plan(
                json!([{"id":"a", "text":a}, {"id":"b", "text":b}]),
                json!([{"slot":1,"lists":[{"list":0}]}, {"slot":2,"lists":[{"list":1}]}]),
                json!({}),
            )
        };
        let base = make("##.a", "##.b");
        let fp = |p: &Plan, t| {
            let fingerprint = p.fingerprint(t, &[]);
            assert_eq!(fingerprint, p.compile_target(t, &[]).fingerprint);
            fingerprint
        };
        // Another blocker's list changing leaves this one alone...
        let other = make("##.a", "##.b\n##.c");
        assert_eq!(fp(&base, 0), fp(&other, 0));
        assert_ne!(fp(&base, 1), fp(&other, 1));
        // ...unless it brings an exception this blocker copies (#836).
        let exception = make("##.a", "##.b\n#@#.a");
        assert_ne!(fp(&base, 0), fp(&exception, 0));
        // ...or a block, which goes to the blocker that holds the plan's.
        let block = make("##.a", "##.b\n||b.example^");
        assert_ne!(rules(&base, 0), rules(&block, 0));
        assert_ne!(fp(&base, 0), fp(&block, 0));
        // ...or takes over a rule this blocker compiled (#681): the first
        // list in compile order owns a rule both have.
        let make_reversed = |first: &str| {
            plan(
                json!([{"id":"b", "text":first}, {"id":"a", "text":"##.a\n##.x"}]),
                json!([{"slot":1,"lists":[{"list":1}]}, {"slot":2,"lists":[{"list":0}]}]),
                json!({}),
            )
        };
        let (before, after) = (make_reversed("##.b"), make_reversed("##.b\n##.a"));
        assert_ne!(rules(&before, 0), rules(&after, 0));
        assert_ne!(fp(&before, 0), fp(&after, 0));
    }

    #[test]
    fn duplicate_owner_survives_multiple_targets() {
        let plan = plan(
            json!([{ "id":"same", "text":"||example.com^" }]),
            json!([
                {"slot":1,"lists":[{"list":0}]}, {"slot":2,"lists":[{"list":0}]}
            ]),
            json!({}),
        );
        assert_eq!(rules(&plan, 0).len(), 2);
        assert!(rules(&plan, 1).is_empty());
    }

    #[test]
    fn shared_exception_rules_count_once_across_targets() {
        let plan = plan(
            json!([
                {"id":"list", "text":"||ads.example^\n@@||safe.example^\nexample.com#@#.ad-box"}
            ]),
            json!([
                {"slot":1,"lists":[{"list":0}]},
                {"slot":2,"lists":[{"list":0}]},
                {"slot":3,"lists":[{"list":0}]}
            ]),
            json!({}),
        );
        let total: u64 = (0..3)
            .map(|t| plan.compile_target(t, &[]).admitted.get("list").copied().unwrap_or(0))
            .sum();
        assert_eq!(total, 3);
    }

    #[test]
    fn admission_counts_first_copy_and_preserves_runtime_rules() {
        let plan = plan(
            json!([
                {"id":"first", "text":"||ads.example^\nexample.com##+js(set, foo, bar)"},
                {"id":"second", "text":"||ads.example^\n||other.example^"}
            ]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({}),
        );
        let output = plan.compile_target(0, &[]);
        assert_eq!(output.admitted["first"], 2);
        assert_eq!(output.admitted["second"], 1);
        assert!(output
            .output
            .runtime
            .iter()
            .any(|rule| rule.contains("+js(set, foo, bar)")));
    }

    #[test]
    fn affinity_lists_are_not_cross_target_deduplicated() {
        let plan = plan(
            json!([{"id":"affinity", "text":"!#safari_cb_affinity(social)\n||ads.example^"}]),
            json!([{"slot":3,"lists":[]},{"slot":3,"lists":[]}]),
            json!({}),
        );
        assert_eq!(rules(&plan, 0).len(), 2);
        assert_eq!(rules(&plan, 1).len(), 2);
    }

    #[test]
    fn exclusion_segment_and_other_rules_are_ordered() {
        let plan = plan(
            json!([
                {"id":"excluded", "text":"||tracker.net^\n||scoped.net^$domain=news.org", "scope":{"exclude":["example.com", "shop.*"]}},
                {"id":"other", "text":"||other.net^"}
            ]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({}),
        );
        let rules = rules(&plan, 0);
        assert_eq!(rules[0]["action"]["type"], "block");
        assert_eq!(rules[1]["action"]["type"], "block");
        assert_eq!(rules[2]["action"]["type"], "ignore-previous-rules");
        let top_urls = rules[2]["trigger"]["if-top-url"].as_array().unwrap();
        assert!(top_urls.contains(&json!(crate::compile::regex::host_top_url("*example.com").unwrap())));
        assert_eq!(top_urls.len(), 2);
        assert!(rules[2]["trigger"]["if-domain"].is_null());
        assert!(rules[3..].iter().any(|rule| rule["trigger"]["url-filter"]
            .as_str()
            .unwrap()
            .contains("other")));
        assert_eq!(plan.compile_target(0, &[]).admitted["excluded"], 2);
        // Only a page on an excluded site lifts the segment; a page that
        // just carries such a site in its URL does not.
        let blocked = |page: &str| verdict(&plan, "https://tracker.net/t.js", page, "script", false).blocked;
        assert!(!blocked("https://example.com/") && !blocked("https://www.example.com:8443/a") && !blocked("https://shop.de/"));
        assert!(blocked("https://other.org/") && blocked("https://other.org/?http://example.com/"));
    }

    #[test]
    fn small_multi_slot_plan_isolates_cosmetics_and_blocks_subframes_on_safari_18() {
        let mut lines: Vec<String> = (0..12).map(|i| format!("||ad{i}.example^")).collect();
        lines.push("news.example##.banner".into());
        let plan = plan(
            json!([{"id":"small", "text": lines.join("\n")}]),
            json!([{"slot":1,"lists":[{"list":0}]}, {"slot":2,"lists":[]}]),
            json!({}),
        );
        let r0 = rules(&plan, 0);
        let r1 = rules(&plan, 1);
        let (net_slot, cos_slot) = if r0.iter().any(|r| r["action"]["type"] == "css-display-none") {
            (&r1, &r0)
        } else {
            (&r0, &r1)
        };
        assert!(cos_slot.iter().any(|r| r["action"]["type"] == "css-display-none"));
        assert!(net_slot.iter().all(|r| r["action"]["type"] != "css-display-none"));
        // Network slot uses TopDocBarrier so untyped host blocks omit resource-type.
        assert!(net_slot.iter().any(|r| r["action"]["type"] == "ignore-previous-rules"
            && r["trigger"]["load-context"] == json!(["top-frame"])));
        assert!(net_slot.iter().any(|r| r["action"]["type"] == "block" && r["trigger"]["resource-type"].is_null()));

        // Non-barrier single-slot blocker on Safari 18 still blocks child-frame ad iframes.
        let single = plan_single(lines.join("\n"));
        assert!(single.iter().any(|r| r["action"]["type"] == "block"
            && r["trigger"]["resource-type"] == json!(["document"])
            && r["trigger"]["load-context"] == json!(["child-frame"])));
        assert!(!single.iter().any(|r| r["action"]["type"] == "block"
            && r["trigger"]["load-context"] == json!(["top-frame"])));
    }

    #[test]
    fn every_blocker_cosmetics_route_to_cosmetic_target_and_keep_empty_slots_empty() {
        let mut lines: Vec<String> = (0..20).map(|i| format!("||ad{i}.example^")).collect();
        lines.push("news.example##.banner".into());
        let plan = plan(
            json!([{"id":"main", "text": lines.join("\n")}]),
            json!([
                {"slot":1,"lists":[{"list":0}]},
                {"slot":2,"lists":[]},
                {"slot":3,"lists":[]},
                {"slot":4,"lists":[]},
                {"slot":5,"lists":[]}
            ]),
            json!({}),
        );
        let compat = Extra {
            text: "##.compat-hide\n@@||safe.example^$document\nexample.com##+js(set, ok, 1)\n||compat-ad.example^\n".into(),
            trusted: true,
            every_blocker: true,
        };
        let outputs: Vec<_> = (0..5).map(|t| plan.compile_target(t, std::slice::from_ref(&compat))).collect();
        let rule_lists: Vec<Vec<Value>> = outputs
            .iter()
            .map(|o| {
                let s = o.output.webkit.as_str();
                if s.is_empty() { Vec::new() } else { serde_json::from_str(s).unwrap() }
            })
            .collect();
        // Exactly one slot carries cosmetics (including compat-hide).
        let hide_slots: Vec<usize> = rule_lists
            .iter()
            .enumerate()
            .filter(|(_, rs)| rs.iter().any(|r| r["action"]["type"] == "css-display-none"))
            .map(|(i, _)| i)
            .collect();
        assert_eq!(hide_slots.len(), 1, "cosmetics must stay isolated on one slot: {hide_slots:?}");
        assert!(rule_lists[hide_slots[0]].iter().any(|r| r["action"]["selector"] == ".compat-hide"));
        // Network slot stays cosmetic-free and uses TopDocBarrier (untyped host blocks omit resource-type).
        let net_slot = rule_lists
            .iter()
            .position(|rs| rs.iter().any(|r| r["action"]["type"] == "block"))
            .expect("network slot");
        assert!(rule_lists[net_slot].iter().all(|r| r["action"]["type"] != "css-display-none"));
        assert!(rule_lists[net_slot].iter().any(|r| r["action"]["type"] == "block" && r["trigger"]["resource-type"].is_null()));
        // Unused slots stay completely empty (0 Safari rules, 0 runtime scriptlets).
        let empty_slots = rule_lists.iter().filter(|rs| rs.is_empty()).count();
        assert_eq!(empty_slots, 3, "unused slots must remain empty: {:?}", rule_lists.iter().map(Vec::len).collect::<Vec<_>>());
        // Compat scriptlet emitted once across the plan.
        let scriptlet_slots = outputs.iter().filter(|o| o.output.runtime.iter().any(|r| r.contains("+js(set, ok, 1)"))).count();
        assert_eq!(scriptlet_slots, 1);
    }

    fn plan_single(text: String) -> Vec<Value> {
        let p = plan(
            json!([{"id":"single", "text": text}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        rules(&p, 0)
    }

    /// WebKit applies a hide matching any load to the page, so a hide
    /// exception covers every load of its page; it may then cancel nothing
    /// but hides, so every block of the blocker (the #925 segment, extras,
    /// copied rules, generic blocks) comes after it.
    #[test]
    fn hide_exceptions_cover_every_load_and_precede_every_block() {
        let plan = plan(
            json!([
                {"id":"excluded", "text":"||tracker.net^\n/banner.", "scope":{"exclude":["shop.example"]}},
                {"id":"own", "text":"/ads.js\n##.ad\nsite.example##.specific\n@@||site.example^$generichide\n@@||site.example^$genericblock\n@@||page.example^$elemhide"},
                {"id":"other", "text":"@@||cdn.example/ads.js"}
            ]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]},{"slot":2,"lists":[{"list":2}]}]),
            json!({}),
        );
        let extra = Extra { text: "||extra.example^\n/extra-ad.".into(), trusted: true, every_blocker: false };
        let output = plan.compile_target(0, &[extra]).output.webkit;
        let rules: Vec<Value> = serde_json::from_str(output.as_str()).unwrap();
        let hide_exception = |r: &Value| {
            r["action"]["type"] == "ignore-previous-rules"
                && r["trigger"]["url-filter"] == ".*"
                && ["site", "page"].iter().any(|h| r["trigger"]["if-top-url"].to_string().contains(h))
                && r["trigger"]["resource-type"].is_null()
                && r["trigger"]["if-domain"].is_null()
        };
        let generic_exc = rules.iter().position(|r| hide_exception(r) && r["trigger"]["if-top-url"].to_string().contains("site")).expect("generichide");
        let specific_hide = rules.iter().position(|r| r["action"]["selector"] == ".specific").expect("specific hide");
        let elem_exc = rules.iter().position(|r| hide_exception(r) && r["trigger"]["if-top-url"].to_string().contains("page")).expect("elemhide");
        let first_block = rules.iter().position(|r| r["action"]["type"] == "block").unwrap();
        assert!(generic_exc < specific_hide && specific_hide < elem_exc && elem_exc < first_block, "{rules:?}");
        assert!(rules[..first_block].iter().all(|r| hide_exception(r) || r["action"]["type"] == "css-display-none"));
        for text in ["tracker", "banner", "extra", "cdn\\\\.example", "ads\\\\.js"] {
            assert!(output.as_str().contains(text), "{text}: {rules:?}");
        }
    }

    /// A list without plain blocks has nothing for an ignore rule to lift, so
    /// the segment goes to a list that has some.
    #[test]
    fn segment_needs_plain_blocks() {
        let plan = plan(
            json!([
                {"id":"big", "text":"||a.net^$badfilter\n||b.net^$popup\n||c.net^$domain=x.org", "scope":{"exclude":["skip.org"]}},
                {"id":"small", "text":"||d.net^", "scope":{"exclude":["other.org"]}}
            ]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({}),
        );
        let ignores: Vec<Value> = rules(&plan, 0).into_iter().filter(|r| r["action"]["type"] == "ignore-previous-rules").collect();
        assert!(!ignores.is_empty());
        let other = json!([crate::compile::regex::host_top_url("*other.org").unwrap()]);
        assert!(ignores.iter().all(|r| r["trigger"]["if-top-url"] == other), "{ignores:?}");
    }

    #[test]
    fn selected_scope_and_cosmetic_preferences() {
        let selected = plan(
            json!([{ "id":"list", "text":"||tracker.net^$domain=example.com\nexample.com##.specific\nother.org##.gone", "scope":{"only":["sub.example.com"]}}, {"id":"generic", "text":"##.generic"}]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({"generic":false}),
        );
        let output = selected.compile_target(0, &[]);
        let json = crate::webkit::to_json(&output.output.webkit);
        assert!(json.contains("sub\\\\.example\\\\.com"));
        assert!(json.contains("\"*sub.example.com\""));
        assert!(json.contains(".specific"));
        assert!(!json.contains("other.org"));
        assert!(!json.contains(".generic"));
        assert!(output.output.runtime.is_empty());

        // #899 reaches runtime rules too.
        let scoped = plan(
            json!([{"id":"list", "text":"example.com##div:has-text(Ad)"}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({"exclude": ["sub.example.com"]}),
        );
        let runtime = scoped.compile_target(0, &[]).output.runtime;
        assert!(
            runtime.contains(&"example.com,~~sub.example.com##div:has-text(Ad)".to_string()),
            "{runtime:?}"
        );
    }

    /// The runtime engine reads popup rules and page exceptions from their raw
    /// lines, so a list's site scope has to reach those lines too.
    #[test]
    fn site_scope_reaches_runtime_network_rules() {
        let text = "||pop.net^$popup\n||only.net^$popup,domain=a.org|b.org\n||imp.net^$popup,important,domain=imp.org\n@@||page.org^$elemhide\n@@$popup,domain=c.org";
        let engine = |scope: Value| {
            let plan = plan(json!([{"id":"list", "text":text, "scope":scope}, {"id":"other", "text":"||c.net^$popup"}]), json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]), json!({}));
            crate::runtime::Engine::build(&plan.compile_target(0, &[]).output.runtime)
        };
        let blocked = |e: &crate::runtime::Engine, opener: &str, target: &str| {
            e.lookup(&format!("wbe-popup-https://{opener}/#https://{target}/x")).popup_blocked == Some(true)
        };
        let elemhide = |e: &crate::runtime::Engine, page: &str| e.lookup(&format!("https://{page}/")).generichide;
        let excluded = engine(json!({"exclude":["example.org", "a.org", "page.org", "c.org", "sub.imp.org"]}));
        assert!(blocked(&excluded, "imp.org", "imp.net"));
        assert!(!blocked(&excluded, "sub.imp.org", "imp.net"));
        assert!(blocked(&excluded, "news.org", "pop.net"));
        assert!(!blocked(&excluded, "example.org", "pop.net"));
        assert!(!blocked(&excluded, "a.org", "only.net"));
        assert!(blocked(&excluded, "b.org", "only.net"));
        assert!(!elemhide(&excluded, "page.org"));
        assert!(blocked(&excluded, "c.org", "c.net"));

        let only = engine(json!({"only":["example.org", "b.org", "page.org"]}));
        assert!(blocked(&only, "example.org", "pop.net"));
        assert!(!blocked(&only, "news.org", "pop.net"));
        assert!(!blocked(&only, "a.org", "only.net"));
        assert!(blocked(&only, "b.org", "only.net"));
        assert!(elemhide(&only, "page.org"));
        assert!(blocked(&only, "c.org", "c.net"));

        let elsewhere = engine(json!({"only":["example.org"]}));
        assert!(!elemhide(&elsewhere, "page.org"));
    }

    #[test]
    fn selected_scope_discards_disjoint_rules_and_supports_entities() {
        let plan = plan(
            json!([{ "id":"list", "text":"||tracker.net^$domain=example.com\nother.org##.gone", "scope":{"only":["example.*"]}}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        let output = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        assert!(output.contains("example"), "{output}");
        assert!(!output.contains("gone"), "{output}");
    }

    #[test]
    fn site_scope_cases() {
        // (rule, exclude, only, expected substring or None when dropped)
        let cases: [(&str, &[&str], Option<&[&str]>, Option<&str>); 12] = [
            ("##.ad", &[], Some(&["amazon.*"]), Some("amazon.*##.ad")), // #1032
            (
                "amazon.*##.ad",
                &[],
                Some(&["amazon.it"]),
                Some("amazon.it##.ad"),
            ), // #1031
            (
                "amazon.it,ebay.it##.ad",
                &[],
                Some(&["amazon.*"]),
                Some("amazon.it##.ad"),
            ),
            (
                "amazon.it,ebay.it##.ad",
                &["amazon.*"],
                None,
                Some("ebay.it##.ad"),
            ),
            ("##.ad", &["amazon.*"], None, Some("~~amazon.*##.ad")),
            ("www.bank.*##.ad", &["bank.example"], None, Some("www.bank.*,~~bank.example##.ad")),
            ("~mail.*##.ad", &["mail.example.com"], None, Some("~mail.*,~~mail.example.com##.ad")),
            ("example.com##+js(set, a, 1)", &["sub.example.com"], None, Some("example.com,~~sub.example.com##+js(set, a, 1)")),
            ("~example.com##.ad", &[], Some(&["example.com"]), None),
            ("other.test##.ad", &[], Some(&["example.com"]), None),
            (
                "example.com##+js(set, a, 1)",
                &[],
                Some(&["news.example.com"]),
                Some("news.example.com##+js(set, a, 1)"),
            ),
            (
                "amazon.it##.ad",
                &["notamazon.*", "amazon.it.example.com"],
                None,
                Some("amazon.it##.ad"),
            ),
        ];
        for (rule, exclude, only, expected) in cases {
            let scope = match only {
                Some(only) => json!({"exclude": exclude, "only": only}),
                None => json!({"exclude": exclude}),
            };
            let plan = plan(
                json!([{"id":"list", "text": rule, "scope": scope}]),
                json!([{"slot":1,"lists":[{"list":0}]}]),
                json!({}),
            );
            let kept: Vec<String> = included(&plan, 0, 0)
                .iter()
                .map(|r| raw(r).to_string())
                .collect();
            match expected {
                Some(expected) => assert!(kept.iter().any(|r| r == expected), "{rule}: {kept:?}"),
                None => assert!(kept.is_empty(), "{rule}: {kept:?}"),
            }
        }
    }

    #[test]
    fn replication_matches_both_prefix_directions() {
        let plan = plan(
            json!([
                {"id":"blocks", "text":"||one.test/path\n||two.test/path/deep"},
                {"id":"exceptions", "text":"@@||one.test/path/deep\n@@||two.test/path\n@@||other.test^"}
            ]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        let output = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        let ignores = output.matches("ignore-previous-rules").count();
        assert!(output.contains("one\\\\.test/path/deep") && ignores == 4, "{output}");
        assert!(!output.contains("other\\\\.test"), "{output}");
    }

    #[test]
    fn segment_blocks_honor_badfilters_of_other_lists() {
        let plan = plan(
            json!([
                { "id":"big", "text":"||cdn.example^\n||keep.example^", "scope":{"exclude":["other.org"]}},
                { "id":"fix", "text":"||cdn.example^$badfilter"}
            ]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({}),
        );
        let out = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        assert!(out.contains("keep") && !out.contains("cdn"), "{out}");
    }

    #[test]
    fn segment_block_survives_cosmetic_exception() {
        let plan = plan(
            json!([{ "id":"list", "text":"||cdn.example^\n@@||example.com^$generichide", "scope":{"exclude":["other.org"]}}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        let rules = rules(&plan, 0);
        let block = rules
            .iter()
            .position(|r| r["action"]["type"] == "block")
            .unwrap();
        for r in &rules[block + 1..] {
            if r["action"]["type"] == "ignore-previous-rules"
                && r["trigger"]["if-domain"]
                    .to_string()
                    .contains("example.com")
            {
                assert_eq!(
                    r["trigger"]["resource-type"],
                    json!(["document"]),
                    "{rules:?}"
                );
            }
        }
    }

    #[test]
    fn exception_lifts_segment_subresource_block_without_affecting_top_document() {
        // An untyped `||host^` does not block top-level navigation (#1234), and
        // `@@||host^` lifts subresource blocks without matching top-level documents.
        let plan = plan(
            json!([{"id":"a", "text":"||cdn.example^", "scope":{"exclude":["other.com"]}},
                   {"id":"b", "text":"@@||cdn.example^"}]),
            json!([{"slot":1,"lists":[{"list":0},{"list":1}]}]),
            json!({}),
        );
        assert!(!verdict(&plan, "https://cdn.example/", "https://cdn.example/", "document", false).blocked);
        assert!(!verdict(&plan, "https://cdn.example/a.js", "https://news.example/", "script", false).blocked);
        let rules = rules(&plan, 0);
        assert!(rules.iter().any(|r| r["action"]["type"] == "ignore-previous-rules"
            && r["trigger"]["resource-type"].is_array()
            && r["trigger"]["url-filter"].as_str().unwrap().contains("cdn")), "{rules:?}");
    }

    #[test]
    fn important_block_honors_excluded_subdomain() {
        let plan = plan(
            json!([{ "id":"list", "text":"||cdn.example^$script,domain=example.com,important", "scope":{"exclude":["shop.example.com"]}}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        let rules = rules(&plan, 0);
        let exception = rules.iter().rposition(|r| {
            r["action"]["type"] == "ignore-previous-rules"
                && r["trigger"]["if-top-url"]
                    .to_string()
                    .contains("shop\\\\.example\\\\.com")
        });
        let block = rules.iter().rposition(|r| r["action"]["type"] == "block");
        assert!(exception > block, "{rules:?}");
    }

    #[test]
    fn scoped_parent_gets_subdomain_companion() {
        let plan = plan(
            json!([{ "id":"list", "text":"||tracker.net^$domain=example.com", "scope":{"exclude":["sub.example.com"]}}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        let rules = rules(&plan, 0);
        assert!(rules
            .iter()
            .any(|rule| rule["action"]["type"] == "ignore-previous-rules"
                && rule["trigger"]["if-top-url"]
                    .to_string()
                    .contains("sub\\\\.example\\\\.com")));
    }

    #[test]
    fn affinity_routes_social_and_security_to_slot_three() {
        let plan = plan(
            json!([{ "id":"list", "text":"!#safari_cb_affinity(social)\n||social.test^\n!#safari_cb_affinity(security)\n||security.test^\n!#safari_cb_affinity(privacy)\n||privacy.test^" }]),
            json!([{"slot":3,"lists":[]},{"slot":2,"lists":[]}]),
            json!({}),
        );
        let social = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        assert!(
            social.contains("social") && social.contains("security") && !social.contains("privacy")
        );
        assert!(
            crate::webkit::to_json(&plan.compile_target(1, &[]).output.webkit).contains("privacy")
        );
    }

    #[test]
    fn distinct_exception_contexts_keep_both_hides() {
        let plan = plan(
            json!([{ "id":"left", "text":"##.ad\n#@#.other" }, {"id":"right", "text":"##.ad"}]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        for t in 0..2 {
            assert!(rules(&plan, t).iter().any(|rule| rule["action"]["type"] == "css-display-none"));
        }
    }

    fn actions(plan: &Plan, target: usize) -> Vec<String> {
        rules(plan, target).iter().map(|rule| rule["action"]["type"].as_str().unwrap().to_owned()).collect()
    }

    /// The blocks an exception can reach go to one blocker with it: those not
    /// anchored at a host and those on the site the exception names. The
    /// other blocker then needs no copy of the exception.
    #[test]
    fn blocks_exceptions_reach_share_one_blocker() {
        // Room in the wide blocker for what it takes and no more.
        let plan = plan_within(
            11,
            json!([{ "id":"left", "text":"||plain.example^\n@@||cdn.ads.example/ok.js" },
                   { "id":"right", "text":"||ads.example^\n/banner.\n||other.example^\n||com/track.js" }]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
        );
        let filters = |t| rules(&plan, t).iter().map(|rule| rule["trigger"]["url-filter"].as_str().unwrap().to_owned()).collect::<Vec<_>>().join(" ");
        let (wide, other) = (filters(0), filters(1));
        for taken in ["ads\\.example[", "banner", "com/track", "ok\\.js"] {
            assert!(wide.contains(taken) && !other.contains(taken), "{taken}: {wide} / {other}");
        }
        // The two blocks no exception reaches: wherever there is room.
        for rest in ["plain", "other"] {
            assert!(wide.contains(rest) != other.contains(rest), "{rest}: {wide} / {other}");
        }
        assert!(actions(&plan, 1).iter().all(|action| action == "block"));
        // A list whose blocks moved is still counted where they went.
        let admitted = |t: usize| plan.compile_target(t, &[]).admitted.values().sum::<u64>();
        assert_eq!(admitted(0) + admitted(1), 6);
    }

    fn packing_request(affinity: usize, ordinary: usize, bytes: usize, limit: usize) -> PlanRequest {
        let fixed: String = (0..affinity).map(|i| format!("||fixed{i}.example^\n")).collect();
        let moving: String = (0..ordinary).map(|i| format!("||host{i}.example/download/{}^$document\n", "a".repeat(200))).collect();
        serde_json::from_value(json!({
            "safari": [18, 0], "limits": {"rules": limit, "bytes": bytes},
            "lists": [
                {"id": "fixed", "text": format!("!#safari_cb_affinity(security)\n{fixed}")},
                {"id": "moving", "text": moving},
                {"id": "exceptions", "text": "@@||host1.example/download/$document\n@@/download/*allowed$document\n||host1.example/download/$document,badfilter"}
            ],
            "targets": (0..5).map(|t| json!({"slot": t + 1, "lists": [
                {"list": 0, "shard": [t, 5]}, {"list": 1, "shard": [t, 5]}, {"list": 2}
            ]})).collect::<Vec<_>>()
        })).unwrap()
    }

    fn union(plan: &Plan) -> HashSet<String> {
        (0..plan.target_count()).flat_map(|t| rules(plan, t)).map(|r| r.to_string()).collect()
    }

    #[test]
    fn measured_bytes_repack_and_preserve_union_and_exceptions() {
        let mut request = packing_request(0, 300, 75_000, 150_000);
        request.lists[1].scope.exclude.push("bypass.example".into());
        let mut reference = request.clone();
        reference.limits.rules = 0;
        let reference = Plan::new(reference);
        let mut packed = Plan::new(request);
        packed.check_capacity().unwrap();
        let actual = union(&packed);
        assert!(actual.iter().any(|rule| rule.contains("ignore-previous-rules")));
        assert_eq!(actual, union(&reference));
        assert!((0..5).all(|t| packed.check_output(&packed.compile_target(t, &[]).output).is_ok()));
        // Recreate the estimator's allocation to show the failure this protects.
        packed.wide = packed.wide();
        packed.duplicates = packed.duplicate_rules();
        assert!(packed.sizes().iter().any(|s| !s.within(&packed.limits)));
    }

    #[test]
    fn fixed_affinity_occupancy_reduces_shared_capacity() {
        let mut request = packing_request(100, 400, 1_000_000, 150);
        request.lists[1].text = (0..400).map(|i| format!("||moving{i}.example^\n")).collect();
        let mut reference = request.clone();
        reference.limits.rules = 0;
        let reference = Plan::new(reference);
        let mut packed = Plan::new(request);
        packed.check_capacity().unwrap();
        assert_eq!(union(&packed), union(&reference));
        for t in 0..5 {
            let output = packed.compile_target(t, &[]);
            packed.check_output(&output.output).unwrap();
            assert_eq!(rules(&packed, t).iter().filter(|r| r.to_string().contains("fixed")).count(), if t == 2 {100} else {0});
        }
        packed.wide = packed.wide();
        packed.duplicates = packed.duplicate_rules();
        assert!(packed.sizes()[2].rules > 150.0);
    }

    #[test]
    fn affinity_outside_shared_pool_and_impossible_selections() {
        // Ordinary rules initially occupy slot 1, with fixed security in slot 3.
        let packed = Plan::new(packing_request(100, 10, 1_000_000, 150));
        packed.check_capacity().unwrap();
        assert_eq!(rules(&packed, 2).iter().filter(|r| r.to_string().contains("fixed")).count(), 100);
        // The retry is finite and reports failure, retaining every fixed rule.
        let impossible = Plan::new(packing_request(151, 10, 1_000_000, 150));
        assert!(impossible.check_capacity().is_err());
        assert!(impossible.compile_target(2, &[]).output.webkit.rules() >= 151);
        let impossible = Plan::new(packing_request(0, 400, 1_000_000, 100));
        assert!(impossible.check_capacity().is_err());
        let impossible = Plan::new(packing_request(0, 400, 100, 150));
        assert!(impossible.check_capacity().is_err());
    }

    /// Five blockers, with the one list whole in slot 1, as a real over-full
    /// blocker is: sharding would already spread it below any fitting limit.
    fn one_list_request(text: &str) -> PlanRequest {
        serde_json::from_value(json!({
            "safari": [18, 0], "limits": {"rules": 0, "bytes": 19_000_000},
            "lists": [{ "id": "ads", "text": text }],
            "targets": (0..5).map(|t| json!({"slot": t + 1, "lists": if t == 0 { json!([{"list": 0}]) } else { json!([]) }})).collect::<Vec<_>>()
        }))
        .unwrap()
    }

    /// 600 blocks outside any host, padded to `pad` characters, 20 host
    /// blocks, and exceptions on one host and on one path.
    fn wide_text(pad: usize) -> String {
        let filler = "a".repeat(pad);
        let blocks: String = (0..600).map(|i| format!("/ads{i}/{filler}banner.\n")).collect();
        let hosts: String = (1..=20).map(|i| format!("||h{i}.example^\n")).collect();
        blocks + &hosts + "@@||h1.example^\n@@/allowed/*/ok.js\n"
    }

    fn wide_urls(pad: usize) -> Vec<String> {
        let filler = "a".repeat(pad);
        let mut urls: Vec<String> = [0, 299, 599].iter().map(|i| format!("https://x.example/ads{i}/{filler}banner.gif")).collect();
        urls.extend((0..=20).map(|i| format!("https://h{i}.example/a.js")));
        urls.push("https://x.example/allowed/z/ok.js".into());
        urls
    }

    /// The rules and bytes the blockers of `request` take with no limit.
    fn unlimited_totals(request: &PlanRequest) -> (usize, usize) {
        let mut request = request.clone();
        request.limits.rules = 0;
        let plan = Plan::new(request);
        (0..plan.target_count()).fold((0, 0), |(rules, bytes), t| {
            let output = plan.compile_target(t, &[]).output;
            (rules + output.webkit.rules(), bytes + output.webkit.as_str().len())
        })
    }

    /// `fraction` of the rules the blockers of `request` take with no limit.
    fn share_of_rules(request: &PlanRequest, fraction: f64) -> usize {
        (unlimited_totals(request).0 as f64 * fraction) as usize
    }

    /// Plans `request`, which must fit, and checks it against one blocker
    /// holding all its lists: each blocker is within the limits, the union of
    /// rules is the unlimited plan's, and every probe load gets the oracle's
    /// verdict. The oracle's slot holds both affinity types of these fixtures.
    fn assert_matches_oracle(request: PlanRequest, urls: &[String]) -> Plan {
        let mut oracle = request.clone();
        oracle.limits.rules = 0;
        let lists: Vec<Value> = (0..oracle.lists.len()).map(|list| json!({"list": list})).collect();
        oracle.targets = vec![serde_json::from_value(json!({"slot": 3, "lists": lists})).unwrap()];
        let oracle = compiled_blockers(&Plan::new(oracle), &[]);
        let mut reference = request.clone();
        reference.limits.rules = 0;
        let reference = Plan::new(reference);
        let packed = Plan::new(request);
        packed.check_capacity().unwrap();
        for t in 0..packed.target_count() {
            packed.check_output(&packed.compile_target(t, &[]).output).unwrap();
        }
        // Exception copies take each blocker's own prune shape, so the blocks
        // are compared; the verdicts below cover the exceptions.
        let blocks = |plan: &Plan| -> HashSet<String> {
            (0..plan.target_count()).flat_map(|t| rules(plan, t))
                .filter(|rule| rule["action"]["type"] == "block")
                .map(|rule| rule.to_string())
                .collect()
        };
        assert_eq!(blocks(&packed), blocks(&reference));
        let blockers = compiled_blockers(&packed, &[]);
        let mut blocked = 0;
        for url in urls {
            for (top, resource, child) in [(PAGE, "script", false), (url.as_str(), "document", true)] {
                let want = judge(&oracle, url, top, resource, child);
                assert_eq!(judge(&blockers, url, top, resource, child), want, "{url} on {top} as {resource}");
                blocked += want.blocked as usize;
            }
        }
        assert!(blocked > 0);
        packed
    }

    /// A list over one slot's budget by the wide blocks alone: 0.45 of the
    /// rules takes three blockers, each with a third and the exceptions.
    #[test]
    fn wide_set_over_one_slot_is_split() {
        let mut request = one_list_request(&wide_text(0));
        request.limits.rules = share_of_rules(&request, 0.45);
        assert_matches_oracle(request, &wide_urls(0));
    }

    /// The identity key: one site's blocks are over one slot, and the
    /// exception on that site must not pin them to one blocker.
    #[test]
    fn one_site_over_one_slot_is_split() {
        let text = (0..600).map(|i| format!("||big.example/p{i}/\n")).collect::<String>() + "@@||big.example/ok/\n";
        let mut request = one_list_request(&text);
        request.limits.rules = share_of_rules(&request, 0.45);
        let urls: Vec<String> = (0..600)
            .step_by(150)
            .map(|i| format!("https://big.example/p{i}/a.js"))
            .chain(std::iter::once("https://big.example/ok/a.js".to_string()))
            .collect();
        assert_matches_oracle(request, &urls);
    }

    /// Only the bytes bind, so the packing must correct the byte estimate.
    #[test]
    fn bytes_only_limit_is_rebalanced() {
        let mut request = one_list_request(&wide_text(200));
        let bytes = unlimited_totals(&request).1;
        request.limits = Limits { rules: 150_000, bytes: (0.45 * bytes as f64) as usize };
        assert_matches_oracle(request, &wide_urls(200));
    }

    /// Affinity blocks stay in their slot while the wide set splits.
    #[test]
    fn affinity_stays_put_while_wide_splits() {
        let mut request = one_list_request(&wide_text(0));
        let secure: String = (0..100).map(|i| format!("||sec{i}.example^\n")).collect();
        request.lists.push(serde_json::from_value(json!({"id": "security", "text": format!("!#safari_cb_affinity(security)\n{secure}")})).unwrap());
        request.targets[2].lists.push(serde_json::from_value(json!({"list": 1})).unwrap());
        request.limits.rules = share_of_rules(&request, 0.5);
        let mut urls = wide_urls(0);
        urls.extend(["https://sec0.example/a.js".into(), "https://sec99.example/a.js".into()]);
        let packed = assert_matches_oracle(request, &urls);
        for t in 0..5 {
            let secured = rules(&packed, t).iter().filter(|rule| rule.to_string().contains("sec")).count();
            assert_eq!(secured, if t == 2 { 100 } else { 0 }, "slot {}", t + 1);
        }
    }

    /// No selection fits: the raw layout is kept, with nothing dropped.
    #[test]
    fn impossible_selection_keeps_the_raw_layout() {
        let mut request = one_list_request(&wide_text(0));
        let mut reference = request.clone();
        reference.limits.rules = 0;
        request.limits.rules = unlimited_totals(&request).0 / 6;
        let packed = Plan::new(request);
        assert_eq!(packed.capacity().expect("no packing fits").slots.len(), 5);
        assert!(packed.wide.is_none());
        assert_eq!(union(&packed), union(&Plan::new(reference)));
    }

    #[test]
    fn packing_is_deterministic() {
        let build = || {
            let mut request = one_list_request(&wide_text(0));
            request.limits.rules = share_of_rules(&request, 0.45);
            Plan::new(request)
        };
        let (first, second) = (build(), build());
        first.check_capacity().unwrap();
        for t in 0..5 {
            assert_eq!(first.fingerprint(t, &[]), second.fingerprint(t, &[]));
        }
    }

    /// Clears the packing decision kept between plans, so a plan with these
    /// inputs packs. Texts unique to a test keep other tests' decisions out.
    fn clear_pack_cache() {
        *PACK_CACHE.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// A target whose fingerprint and size `known_targets` gives is measured
    /// from them and not compiled. With every target known, the packing is the
    /// one the measured plan chose, and its last pass compiles nothing.
    #[test]
    fn known_targets_skips_recompiling_clean_targets_during_pack() {
        let text = format!("||known-targets.example^\n{}", wide_text(0));
        let mut request = one_list_request(&text);
        request.limits.rules = share_of_rules(&request, 0.45);
        request.cache_pack_outputs_max_bytes = 1 << 30;
        clear_pack_cache();
        let measured = Plan::with_cache(request.clone(), &ParseCache::default());
        measured.check_capacity().unwrap();
        // The measured plan's last pass compiled every target.
        let kept: Vec<Option<(u64, usize, usize)>> = measured
            .pack_outputs
            .lock()
            .unwrap()
            .iter()
            .map(|slot| slot.as_ref().map(|(fp, out)| (*fp, out.output.webkit.rules() as usize, out.output.webkit.as_str().len())))
            .collect();
        assert!(kept.iter().all(Option::is_some));
        request.known_targets = kept
            .iter()
            .map(|slot| slot.map(|(fp, rules, bytes)| KnownTarget { fingerprint: format!("{fp:016x}"), rules, bytes }))
            .collect();
        clear_pack_cache();
        let skipped = Plan::with_cache(request, &ParseCache::default());
        assert_eq!(skipped.capacity(), measured.capacity());
        assert_eq!(format!("{:?}", skipped.wide), format!("{:?}", measured.wide));
        assert!(skipped.pack_outputs.lock().unwrap().iter().all(Option::is_none));
    }

    /// The blocker `pack` compiles is kept for the first `compile_unless` of
    /// it, which takes it, so that compile is free. Its output is the output
    /// of a plan that packs without keeping anything.
    #[test]
    fn pack_cached_output_reused_by_compile_unless() {
        let text = format!("||reuse-cache.example^\n{}", wide_text(0));
        let mut request = one_list_request(&text);
        request.limits.rules = 150_000;
        request.cache_pack_outputs_max_bytes = 1 << 30;
        clear_pack_cache();
        let plan = Plan::with_cache(request.clone(), &ParseCache::default());
        assert!(plan.pack_outputs.lock().unwrap()[0].is_some());
        let taken = plan.compile_unless(0, &[], None).expect("nothing known");
        assert!(plan.pack_outputs.lock().unwrap()[0].is_none(), "taken once");

        request.cache_pack_outputs_max_bytes = 0;
        let fresh = Plan::with_cache(request, &ParseCache::default()).compile_target(0, &[]);
        assert_eq!(taken.fingerprint, fresh.fingerprint);
        assert_eq!(taken.admitted, fresh.admitted);
        assert_eq!(taken.output.webkit.as_str(), fresh.output.webkit.as_str());
        assert_eq!(taken.output.runtime.join("\n"), fresh.output.runtime.join("\n"));
        assert_eq!(
            serde_json::to_value(&taken.output.stats).unwrap(),
            serde_json::to_value(&fresh.output.stats).unwrap()
        );
        // Later compiles, and a known fingerprint, behave as before.
        let again = plan.compile_unless(0, &[], None).expect("compiles again");
        assert_eq!(again.output.webkit.as_str(), fresh.output.webkit.as_str());
        assert!(plan.compile_unless(0, &[], Some(fresh.fingerprint)).is_none());
    }

    /// A list file is mapped when its text is UTF-8 and compiles as its text
    /// does. An empty file and a file with bad bytes compile too; the bad
    /// bytes read as U+FFFD, as they did when the file was read onto the heap.
    #[test]
    fn mmap_list_file_plans_and_compiles() {
        let dir = std::env::temp_dir().join(format!("wbe-apply-mmap-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = |name: &str, bytes: &[u8]| {
            let path = dir.join(name);
            std::fs::write(&path, bytes).unwrap();
            path.to_str().unwrap().to_owned()
        };
        let from_file = |path: &str| {
            let request = json!({"safari": [18, 0], "lists": [{"id": "file", "path": path}], "targets": [{"slot": 1, "lists": [{"list": 0}]}]});
            Plan::with_cache(serde_json::from_value(request).unwrap(), &ParseCache::default())
        };
        let from_text = |text: &str| plan(json!([{"id": "file", "text": text}]), json!([{"slot": 1, "lists": [{"list": 0}]}]), json!({}));
        let webkit = |plan: &Plan| plan.compile_target(0, &[]).output.webkit.as_str().to_owned();

        let valid = from_file(&file("valid.txt", b"||mapped.example^\n||second.example^\n"));
        assert!(matches!(valid.texts[0].0, Backing::Mapped(_)));
        assert_eq!(rules(&valid, 0).len(), 4);
        assert_eq!(webkit(&valid), webkit(&from_text("||mapped.example^\n||second.example^\n")));

        let empty = from_file(&file("empty.txt", b""));
        assert!(matches!(empty.texts[0].0, Backing::Owned(_)));
        assert!(rules(&empty, 0).is_empty());

        let invalid = from_file(&file("invalid.txt", b"! caf\xe9 comment\n||lossy.example^\n"));
        assert!(matches!(invalid.texts[0].0, Backing::Owned(_)));
        assert_eq!(webkit(&invalid), webkit(&from_text("! caf\u{FFFD} comment\n||lossy.example^\n")));

        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// An `every_blocker` extra with a block the wide set takes: the block
    /// compiles in the one blocker that holds it, its exception where that
    /// blocker needs it, and the verdicts match the one-blocker oracle.
    #[test]
    fn every_blocker_extra_follows_a_split_wide_set() {
        let mut request = one_list_request(&wide_text(0));
        request.limits.rules = share_of_rules(&request, 0.45);
        let extra = Extra { text: "/adpath/\n@@/adpath/ok.js\n".into(), trusted: true, every_blocker: true };
        let extras = std::slice::from_ref(&extra);
        let packed = Plan::new(request.clone());
        packed.check_capacity().unwrap();
        let mut oracle = request;
        oracle.limits.rules = 0;
        oracle.targets = vec![serde_json::from_value(json!({"slot": 3, "lists": [{"list": 0}]})).unwrap()];
        let oracle = compiled_blockers(&Plan::new(oracle), extras);
        let blockers = compiled_blockers(&packed, extras);
        let holding = |blockers: &[Vec<Value>], action: &str| {
            blockers.iter().filter(|rules| rules.iter().any(|r| {
                r["action"]["type"] == action && r["trigger"]["url-filter"].as_str().is_some_and(|f| f.contains("adpath"))
            })).count()
        };
        assert_eq!(holding(&blockers, "block"), 1, "the extra's block is in one blocker");
        assert_eq!(holding(&oracle, "block"), 1);
        assert!(holding(&blockers, "ignore-previous-rules") >= 1, "its exception is kept with it");
        // The wide set really split: the list's blocks are in more than one blocker.
        assert!(blockers.iter().filter(|rules| rules.iter().any(|r| r["trigger"]["url-filter"].as_str().is_some_and(|f| f.contains("/ads")))).count() >= 2);
        let mut urls = wide_urls(0);
        urls.extend(["https://x.example/adpath/gif.gif".into(), "https://x.example/adpath/ok.js".into()]);
        let tops = [PAGE, "https://news.example/", "https://x.example/"];
        let mut blocked = 0;
        for url in &urls {
            for top in tops {
                for (resource, child) in [("script", false), ("image", false), ("document", true)] {
                    let want = judge(&oracle, url, top, resource, child);
                    assert_eq!(judge(&blockers, url, top, resource, child), want, "{url} on {top} as {resource}");
                    blocked += want.blocked as usize;
                }
            }
        }
        assert!(blocked > 0);
        assert!(!judge(&blockers, "https://x.example/adpath/ok.js", PAGE, "script", false).blocked);
        assert!(judge(&blockers, "https://x.example/adpath/gif.gif", PAGE, "script", false).blocked);
    }

    /// Each blocker with a block keeps the exceptions not anchored at a host,
    /// so the blocks go to the fewest blockers that have room for them.
    #[test]
    fn blocks_go_to_the_fewest_blockers_with_room() {
        let text: String = (0..300).map(|i| format!("||host{i}.example^\n")).collect::<String>() + "@@/allowed/*/ok.js\n/wide/\n";
        let lists = json!([{ "id":"list", "text":text }]);
        let targets = json!((0..5).map(|t| json!({"slot": t + 1, "lists": [{"list": 0, "shard": [t, 5]}]})).collect::<Vec<_>>());
        let held = |plan: &Plan| -> Vec<usize> {
            (0..5).map(|t| actions(plan, t).iter().filter(|action| *action == "block").count()).collect()
        };
        // All of them fit one blocker, the only one with the exception then.
        // With the top-document barrier active, `/wide/` is a single block rule.
        let one = plan(lists.clone(), targets.clone(), json!({}));
        assert_eq!(held(&one), [301, 0, 0, 0, 0]);
        assert!((1..5).all(|t| actions(&one, t).is_empty()));
        // Room for 170 rules each: two blockers, as full as each other.
        let two = plan_within(243, lists.clone(), targets.clone());
        let counts = held(&two);
        assert_eq!(counts.iter().sum::<usize>(), 301);
        assert!(counts[..2].iter().all(|c| (130..170).contains(c)) && counts[2..] == [0, 0, 0], "{counts:?}");
        // The block not anchored at a host is in the wide blocker alone.
        assert!(serde_json::to_string(&rules(&two, 0)).unwrap().contains("wide"));
        assert!(!serde_json::to_string(&rules(&two, 1)).unwrap().contains("wide"));
        // Too little room anywhere: every blocker takes its part.
        let all = plan_within(60, lists, targets);
        assert!(held(&all).iter().all(|&c| c > 30), "{:?}", held(&all));
    }

    /// What a URL costs in Safari follows the automata of each blocker
    /// (`regex::automaton_prefix`), and before the wide blocker every blocker
    /// held one per wildcard exception of the plan. Three lists of the usual
    /// shapes in three blockers: each wildcard filter is in one blocker.
    #[test]
    fn a_wildcard_filter_is_an_automaton_in_one_blocker() {
        let lines = |make: &dyn Fn(usize) -> String| (0..40).map(make).collect::<String>();
        let ads = lines(&|i| format!("||ads{i}.example^\n||cdn{i}.example/ad/*/banner.\n/ads{i}/*/pixel.\n@@||ads{i}.example/ok/*.js$domain=news{i}.example\n"));
        let privacy = lines(&|i| format!("||track{i}.example^\n||ads{i}.example/t/*.gif\n@@||track{i}.example/sdk/*/core.js\n@@||cdn{i}.example/ad/*/banner.png\n"));
        let unbreak = lines(&|i| format!("||log{i}.example^$third-party\n||log{i}.example/v*/beacon\n")) + "@@/player/*/ads.js$domain=video.example\n";
        let plan = Plan::new(serde_json::from_value(json!({
            "safari": [26, 0],
            "lists": [{"id":"ads", "text":ads}, {"id":"privacy", "text":privacy}, {"id":"unbreak", "text":unbreak}],
            "targets": [{"slot":1,"lists":[{"list":0}]}, {"slot":2,"lists":[{"list":1}]}, {"slot":3,"lists":[{"list":2}]}],
        })).unwrap());
        let shared = ["^[a-z]+://([a-z0-9._-]+\\.)?", ".*", ""];
        let automata = |t| -> HashSet<String> {
            let rules = rules(&plan, t);
            let prefixes = rules.iter().map(|r| crate::compile::regex::automaton_prefix(r["trigger"]["url-filter"].as_str().unwrap()));
            prefixes.filter(|p| !shared.contains(&p.as_str())).collect()
        };
        let per_blocker: Vec<HashSet<String>> = (0..3).map(automata).collect();
        let all: HashSet<&String> = per_blocker.iter().flatten().collect();
        // 40 each of `cdn/ad/*` (a block and its exception), `/ads/*`,
        // `ads/ok/*`, `track/sdk/*` and `log/v*`, and the one exception not
        // anchored at a host. The bare `||ads1.example^` covers `ads1/t/*`.
        assert_eq!(all.len(), 201);
        let counts: Vec<usize> = per_blocker.iter().map(HashSet::len).collect();
        // The first blocker is the wide one, and with room for every block it
        // holds them all, so no exception has a copy.
        assert_eq!(counts, [201, 0, 0]);
    }

    /// Text given to every blocker compiles each of its blocks in the one
    /// blocker that holds it; its exceptions stay in each.
    #[test]
    fn text_for_every_blocker_keeps_wide_blocks_in_one() {
        let plan = plan(
            json!([{ "id":"left", "text":"||left.example^" }, { "id":"right", "text":"||right.example^" }]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        let text = "/pagead.js$script\n||extra.example^\n@@||right.example/ok.js";
        let compiled = |t, every_blocker| {
            let extra = Extra { text: text.into(), trusted: true, every_blocker };
            plan.compile_target(t, &[extra]).output.webkit.into_string()
        };
        assert!(compiled(0, true).contains("pagead") && compiled(1, false).contains("pagead"));
        // The other blocker has no block left for the exception to lift.
        let other = compiled(1, true);
        assert!(!other.contains("pagead") && !other.contains("extra") && !other.contains("ok"), "{other}");
    }

    /// Without room in the wide blocker, every blocker keeps its own lists.
    #[test]
    fn no_wide_blocker_past_the_limits() {
        let mut request: PlanRequest = serde_json::from_value(json!({
            "safari": [18, 0],
            "lists": [{ "id":"left", "text":"||plain.example^" }, { "id":"right", "text":"/banner." }],
            "targets": [{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}],
        }))
        .unwrap();
        request.limits.rules = 1;
        let plan = Plan::new(request.clone());
        assert!(serde_json::to_string(&rules(&plan, 0)).unwrap().contains("plain"));
        assert!(serde_json::to_string(&rules(&plan, 1)).unwrap().contains("banner"));
        // A zero limit marks a blocker built outside the plan, even when no
        // block would go to the wide blocker.
        request.lists[1].text = "||other.example^".into();
        request.limits.rules = 0;
        let plan = Plan::new(request);
        assert!(serde_json::to_string(&rules(&plan, 0)).unwrap().contains("plain"));
        assert!(serde_json::to_string(&rules(&plan, 1)).unwrap().contains("other"));
    }

    #[test]
    fn shards_share_exceptions_and_partition_blocks() {
        let text = (0..50)
            .map(|index| format!("||host{index}.example^"))
            .collect::<Vec<_>>()
            .join("\n")
            + "\n@@/allowed/";
        let plan = plan_within(
            40,
            json!([{ "id":"list", "text":text }]),
            json!([
                {"slot":1,"lists":[{"list":0,"shard":[0,2]}]}, {"slot":2,"lists":[{"list":0,"shard":[1,2]}]}
            ]),
        );
        let left = rules(&plan, 0);
        let right = rules(&plan, 1);
        for part in [&left, &right] {
            assert!(part
                .iter()
                .any(|rule| rule["action"]["type"] == "ignore-previous-rules"));
        }
        let blocks = |rules: &[Value]| {
            rules
                .iter()
                .filter(|rule| rule["action"]["type"] == "block")
                .map(|rule| rule["trigger"]["url-filter"].to_string())
                .collect::<HashSet<_>>()
        };
        let (left, right) = (blocks(&left), blocks(&right));
        assert!(left.is_disjoint(&right));
        assert_eq!(left.len() + right.len(), 50);
    }

    /// A page exception's pattern names the page, not the requests it lifts,
    /// so it reaches every blocker whatever their blocks' hosts.
    #[test]
    fn replicates_page_exceptions_into_every_blocker() {
        let plan = plan(
            json!([
                {"id":"blocks", "text":"/ads.js\n##.ad"},
                {"id":"exceptions", "text":"@@||site.com^$document\n@@||page.com^$elemhide"}
            ]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        let left = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        assert!(left.contains("site\\\\.com[") && left.contains("page\\\\.com["), "{left}");
    }

    #[test]
    fn replicates_matching_network_exceptions_only() {
        let plan = plan(
            json!([
                {"id":"blocks", "text":"||example.com^\n||prefix.test/path"},
                {"id":"exceptions", "text":"@@||sub.example.com^\n@@||prefix.test/path/more^\n@@||unrelated.test^"}
            ]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        let left = crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit);
        assert!(left.contains("sub") && left.contains("example"), "{left}");
        assert!(left.contains("more"), "{left}");
        assert!(!left.contains("unrelated"));
        assert!(rules(&plan, 1)
            .iter()
            .all(|rule| rule["action"]["type"] == "ignore-previous-rules"));
    }

    /// A host exception lifts a generic block of another blocker that names
    /// no host (EasyList's `/adserver.` and uBO Quick Fixes' exception).
    #[test]
    fn replicates_host_exceptions_over_generic_blocks() {
        let plan = plan(
            json!([
                {"id":"easylist", "text":"/adserver.$~stylesheet,~xmlhttprequest,domain=~konograma.com"},
                {"id":"quick-fixes", "text":"@@||kupuvamsamo.online/adserver.js$domain=seirsanduk.com"}
            ]),
            json!([{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":1}]}]),
            json!({}),
        );
        assert!(rules(&plan, 0).iter().any(|r| r["action"]["type"] == "ignore-previous-rules"
            && r["trigger"]["url-filter"].as_str().unwrap().contains("kupuvamsamo")));
    }

    /// The rules of each blocker of `plan` compiled with `extras`, in WebKit's order.
    fn compiled_blockers(plan: &Plan, extras: &[Extra]) -> Vec<Vec<Value>> {
        (0..plan.target_count())
            .map(|t| serde_json::from_str(&crate::webkit::to_json(&plan.compile_target(t, extras).output.webkit)).unwrap())
            .collect()
    }

    fn host_of(url: &str) -> &str {
        url.split("://").nth(1).unwrap().split(['/', ':', '?']).next().unwrap()
    }

    /// Whether an if-domain entry names `host`: `*host` also matches its subdomains.
    fn names(domain: &str, host: &str) -> bool {
        match domain.strip_prefix('*') {
            Some(base) => host == base || host.ends_with(&format!(".{base}")),
            None => host == domain,
        }
    }

    /// Whether a WebKit trigger matches a load of `url` on the page `top`.
    fn list_of<'a>(trigger: &'a Value, key: &str) -> Option<Vec<&'a str>> {
        trigger[key].as_array().map(|items| items.iter().map(|v| v.as_str().unwrap()).collect())
    }

    /// A compiled pattern, built once per pattern: the differential test
    /// evaluates the same few hundred thousand triggers.
    fn regex(pattern: &str, case_insensitive: bool) -> ::regex::Regex {
        thread_local! {
            static CACHE: std::cell::RefCell<std::collections::HashMap<(String, bool), ::regex::Regex>> = Default::default();
        }
        CACHE.with(|cache| {
            cache
                .borrow_mut()
                .entry((pattern.to_owned(), case_insensitive))
                .or_insert_with(|| ::regex::RegexBuilder::new(pattern).case_insensitive(case_insensitive).build().unwrap())
                .clone()
        })
    }

    fn matches(trigger: &Value, url: &str, top: &str, resource: &str, child_frame: bool) -> bool {
        let (host, top_host) = (host_of(url), host_of(top));
        let site = |h: &str| crate::registrable_domain(h).unwrap_or(h).to_owned();
        let load = || if site(host) == site(top_host) { "first-party" } else { "third-party" };
        let context = if child_frame { "child-frame" } else { "top-frame" };
        let filter = trigger["url-filter"].as_str().unwrap();
        let case_sensitive = trigger["url-filter-is-case-sensitive"] == true;
        let page_matches = |u: &str| regex(u, false).is_match(top);
        let resource_matches = |t: &[&str]| {
            t.iter().any(|&rt| match rt {
                "raw" => matches!(resource, "fetch" | "websocket" | "other" | "ping" | "raw"),
                "top-document" => resource == "document" && !child_frame,
                "child-document" => resource == "document" && child_frame,
                other => other == resource,
            })
        };
        regex(filter, !case_sensitive).is_match(url)
            && list_of(trigger, "resource-type").is_none_or(|t| resource_matches(&t))
            && list_of(trigger, "load-type").is_none_or(|t| t.contains(&load()))
            && list_of(trigger, "load-context").is_none_or(|c| c.contains(&context))
            && list_of(trigger, "if-domain").is_none_or(|d| d.iter().any(|d| names(d, top_host)))
            && list_of(trigger, "unless-domain").is_none_or(|d| !d.iter().any(|d| names(d, top_host)))
            && list_of(trigger, "if-top-url").is_none_or(|u| u.iter().any(|u| page_matches(u)))
            && list_of(trigger, "unless-top-url").is_none_or(|u| !u.iter().any(|u| page_matches(u)))
    }

    /// What the blockers do to one load. Safari applies each blocker's rules
    /// in order: `block` blocks, `ignore-previous-rules` cancels what its
    /// blocker did before it, and `css-display-none` hides. A load is blocked
    /// when some blocker ends blocked; `hidden` unions the hides.
    #[derive(Debug, Default, PartialEq)]
    struct Verdict {
        blocked: bool,
        hidden: std::collections::BTreeSet<String>,
    }

    fn judge(blockers: &[Vec<Value>], url: &str, top: &str, resource: &str, child_frame: bool) -> Verdict {
        let mut out = Verdict::default();
        for rules in blockers {
            let (mut blocked, mut hidden) = (false, std::collections::BTreeSet::new());
            for rule in rules.iter().filter(|rule| matches(&rule["trigger"], url, top, resource, child_frame)) {
                match rule["action"]["type"].as_str().unwrap() {
                    "block" => blocked = true,
                    "ignore-previous-rules" => {
                        blocked = false;
                        hidden.clear();
                    }
                    "css-display-none" => {
                        hidden.insert(rule["action"]["selector"].as_str().unwrap().to_owned());
                    }
                    other => panic!("unexpected action {other}"),
                }
            }
            out.blocked |= blocked;
            out.hidden.extend(hidden);
        }
        out
    }

    /// `judge` for the blockers of `plan`, with no extra text.
    fn verdict(plan: &Plan, url: &str, top: &str, resource: &str, child_frame: bool) -> Verdict {
        judge(&compiled_blockers(plan, &[]), url, top, resource, child_frame)
    }

    fn request_with(lists: Value, targets: Value, rules: usize) -> PlanRequest {
        serde_json::from_value(json!({
            "safari": [26, 0], "lists": lists, "targets": targets, "limits": { "rules": rules }
        }))
        .unwrap()
    }

    /// The review's two lists: `/allowme/` blocks, and an exception in
    /// `privacy` lifts `allow.js`. `rules` is the blocker limit.
    fn affinity_request(rules: usize, targets: Value) -> PlanRequest {
        serde_json::from_value(json!({
            "safari": [26, 0],
            "lists": [
                { "id": "block", "text": "/allowme/" },
                { "id": "except", "text": "!#safari_cb_affinity(privacy)\n@@/allowme/allow" }
            ],
            "targets": targets,
            "limits": { "rules": rules, "bytes": 10000 }
        }))
        .unwrap()
    }

    const PAGE: &str = "https://site.example/";
    const ALLOW: &str = "https://x.example/allowme/allow.js";
    const OTHER: &str = "https://x.example/allowme/other.js";

    #[test]
    fn affinity_exception_reaches_the_blocker_holding_its_block() {
        let fixture = json!([
            { "slot": 1, "lists": [{ "list": 1, "shard": [0, 2] }] },
            { "slot": 2, "lists": [{ "list": 0 }, { "list": 1, "shard": [1, 2] }] }
        ]);
        let split = json!([
            { "slot": 1, "lists": [{ "list": 0 }, { "list": 1, "shard": [0, 2] }] },
            { "slot": 2, "lists": [{ "list": 1, "shard": [1, 2] }] }
        ]);
        let whole = json!([
            { "slot": 1, "lists": [{ "list": 0 }] },
            { "slot": 2, "lists": [{ "list": 1 }] }
        ]);
        for (rules, targets) in [(999, fixture), (0, split), (0, whole)] {
            let plan = Plan::new(affinity_request(rules, targets));
            assert!(!verdict(&plan, ALLOW, PAGE, "script", false).blocked, "limit {rules}: allow.js");
            assert!(verdict(&plan, OTHER, PAGE, "script", false).blocked, "limit {rules}: other.js");
        }
    }

    #[test]
    fn packed_plan_matches_reference_verdicts() {
        // The exceptions are privacy-only, yet every blocker is assigned them.
        let mut packing = packing_request(0, 300, 75_000, 150);
        let mut oracle = packing.clone();
        oracle.limits.rules = 0;
        oracle.targets = vec![serde_json::from_value(json!({"slot": 1, "lists": [{"list": 0}, {"list": 1}, {"list": 2}]})).unwrap()];
        // The exceptions are privacy-only, yet every blocker is assigned them.
        packing.lists[2].text = format!("!#safari_cb_affinity(privacy)\n{}", packing.lists[2].text);
        let mut reference = packing.clone();
        reference.limits.rules = 0;
        let (packed, reference, oracle) = (Plan::new(packing), Plan::new(reference), Plan::new(oracle));
        packed.check_capacity().unwrap();
        // A top-level document is its own page, which the page exceptions name.
        let download = format!("https://host{{}}.example/download/{}/file", "a".repeat(200));
        for i in 0..3 {
            let url = download.replace("{}", &i.to_string());
            let got = verdict(&packed, &url, &url, "document", false);
            assert_eq!(got, verdict(&reference, &url, &url, "document", false), "host{i} against limits 0");
            assert_eq!(got, verdict(&oracle, &url, &url, "document", false), "host{i} against one blocker");
        }
        assert!(!verdict(&oracle, &download.replace("{}", "1"), &download.replace("{}", "1"), "document", false).blocked);
        assert!(verdict(&oracle, &download.replace("{}", "0"), &download.replace("{}", "0"), "document", false).blocked);
    }

    /// xorshift64 with a seed, so a failing case can be rerun from its number.
    struct Xorshift(u64);

    impl Xorshift {
        fn below(&mut self, n: usize) -> usize {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 % n as u64) as usize
        }
    }

    /// Two to five lists of host, path, exception and badfilter rules. Runs of
    /// lines get a random affinity, and the second text is the same lists with
    /// the affinity lines stripped: the oracle's text.
    fn random_lists(rng: &mut Xorshift) -> (Vec<String>, Vec<String>) {
        const NAMES: [&str; 6] = ["general", "privacy", "social", "other", "custom", "security"];
        let (mut with, mut without) = (Vec::new(), Vec::new());
        for _ in 0..2 + rng.below(4) {
            let (mut text, mut plain) = (String::new(), String::new());
            for _ in 0..5 + rng.below(36) {
                if rng.below(3) == 0 {
                    // Affinity 0 is none: the directive with no types.
                    let mask = if rng.below(3) == 0 { 0 } else { 1 + rng.below(63) };
                    let types: Vec<&str> = (0..6).filter(|b| mask >> b & 1 == 1).map(|b| NAMES[b]).collect();
                    text += &if types.is_empty() {
                        "!#safari_cb_affinity\n".to_string()
                    } else {
                        format!("!#safari_cb_affinity({})\n", types.join(","))
                    };
                }
                let i = rng.below(6);
                let line = match rng.below(5) {
                    0 => format!("||h{i}.example^"),
                    1 => format!("/p{i}/"),
                    2 => format!("@@||h{i}.example^"),
                    3 => format!("@@/p{i}/ok"),
                    _ => format!("||h{i}.example^$badfilter"),
                };
                text += &format!("{line}\n");
                plain += &format!("{line}\n");
            }
            with.push(text);
            without.push(plain);
        }
        (with, without)
    }

    /// Five blockers (slots 1 to 5). Each list is whole in a random set of them,
    /// or sharded over distinct ones, so every list reaches some blocker.
    fn random_targets(rng: &mut Xorshift, lists: usize) -> Value {
        let mut held: Vec<Vec<Value>> = vec![Vec::new(); 5];
        for list in 0..lists {
            if rng.below(2) == 0 {
                let mut any = false;
                for target in &mut held {
                    if rng.below(2) == 0 {
                        target.push(json!({ "list": list }));
                        any = true;
                    }
                }
                if !any {
                    held[rng.below(5)].push(json!({ "list": list }));
                }
            } else {
                let mut order: Vec<usize> = (0..5).collect();
                for i in (1..5).rev() {
                    order.swap(i, rng.below(i + 1));
                }
                let count = 2 + rng.below(2);
                for shard in 0..count {
                    held[order[shard]].push(json!({ "list": list, "shard": [shard, count] }));
                }
            }
        }
        Value::Array(held.into_iter().enumerate().map(|(t, lists)| json!({ "slot": t + 1, "lists": lists })).collect())
    }

    /// Affinity plans against their oracle, one blocker with the same lists
    /// and no affinity. Wherever the plan's capacity check passes, every load
    /// gets the oracle's verdict.
    #[test]
    fn affinity_plans_match_the_one_blocker_oracle() {
        let urls: Vec<String> = (0..6)
            .map(|i| format!("https://h{i}.example/a.js"))
            .chain((0..6).flat_map(|i| ["a", "ok"].map(|file| format!("https://cdn.example/p{i}/{file}.js"))))
            .collect();
        let pages = ["https://site.example/", "https://h0.example/"];
        let (mut checked, mut blocked) = (0, 0);
        for seed in 1..=300u64 {
            let mut rng = Xorshift(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
            let (with, without) = random_lists(&mut rng);
            let targets = random_targets(&mut rng, with.len());
            let lists = |texts: &[String]| -> Value {
                Value::Array(texts.iter().enumerate().map(|(i, text)| json!({ "id": format!("list{i}"), "text": text })).collect())
            };
            let all: Value = Value::Array((0..with.len()).map(|i| json!({ "list": i })).collect());
            let oracle = Plan::new(request_with(lists(&without), json!([{ "slot": 1, "lists": all }]), 0));
            let oracle_blockers = compiled_blockers(&oracle, &[]);
            let oracle_rules = oracle_blockers[0].len();
            let zero = Plan::new(request_with(lists(&with), targets.clone(), 0));
            // The last two limits are small enough that the wide set splits.
            let limited: Vec<Plan> = [8, 9, 6].iter().map(|&twentieths| {
                let rules = (oracle_rules * twentieths / 20).max(1);
                Plan::new(request_with(lists(&with), targets.clone(), rules))
            }).collect();
            for plan in std::iter::once(&zero).chain(&limited) {
                if plan.check_capacity().is_err() {
                    continue;
                }
                checked += 1;
                let plan_blockers = compiled_blockers(plan, &[]);
                for url in &urls {
                    for page in pages {
                        for (resource, child) in [("script", false), ("document", true)] {
                            let got = judge(&plan_blockers, url, page, resource, child);
                            let want = judge(&oracle_blockers, url, page, resource, child);
                            blocked += want.blocked as usize;
                            assert_eq!(got, want, "seed {seed}: {url} on {page} as {resource} (child frame {child})\n{with:?}");
                        }
                    }
                }
            }
        }
        assert!(checked >= 300 && blocked > 0, "{checked} plans checked, {blocked} blocked loads");
    }

    /// Mixed hostname and entity exclusions on a block and its exception
    /// reach the blocks of both lists: every block is kept.
    #[test]
    fn mixed_exclusions_keep_every_block() {
        let excluded = json!({ "exclude": ["www.a.com", "google.*", "b.co.uk"] });
        let request: PlanRequest = serde_json::from_value(json!({
            "safari": [26, 0],
            "lists": [
                { "id": "seg", "text": "/one/\n/two/\n/three/\n/six/", "scope": excluded },
                { "id": "rest", "text": "/four/\n/five/\n@@/four/ok", "scope": excluded }
            ],
            "targets": [{ "slot": 1, "lists": [{ "list": 0 }, { "list": 1 }] }]
        }))
        .unwrap();
        let mut reference = request.clone();
        reference.limits.rules = 0;
        assert_eq!(union(&Plan::new(request.clone())), union(&Plan::new(reference)));
        let plan = Plan::new(request);
        let news = "https://news.example/";
        let excluded_pages = ["https://www.a.com/", "https://www.google.de/", "https://b.co.uk/"];
        for path in ["one", "two", "three", "four", "five", "six"] {
            let url = format!("https://cdn.example/{path}/a.js");
            assert!(verdict(&plan, &url, news, "script", false).blocked, "{path} on news");
            for page in excluded_pages {
                assert!(!verdict(&plan, &url, page, "script", false).blocked, "{path} on {page}");
            }
        }
        for page in [news, excluded_pages[0], excluded_pages[1], excluded_pages[2]] {
            assert!(!verdict(&plan, "https://cdn.example/four/ok.js", page, "script", false).blocked, "four/ok on {page}");
        }
    }

    /// An exception with mixed exclusions lifts its block everywhere except
    /// on the sites it excludes, hostnames and entities alike.
    #[test]
    fn mixed_exclusion_exception_lifts_only_off_its_sites() {
        let exception = plan(
            json!([{ "id": "list", "text": "||t.example/ok.js$script\n@@||t.example/ok.js$script,domain=~a.example|~google.*" }]),
            json!([{ "slot": 1, "lists": [{ "list": 0 }] }]),
            json!({}),
        );
        let blocked = |page: &str| verdict(&exception, "https://t.example/ok.js", page, "script", false).blocked;
        assert!(!blocked("https://news.example/"));
        assert!(blocked("https://a.example/"));
        assert!(blocked("https://www.google.de/"));
        // A block with both kinds of exclusion carries the merged condition, and
        // an unconditioned exception still lifts it everywhere.
        let merged = plan(
            json!([{ "id": "list", "text": "||t.example/ok.js$script,domain=~a.example|~google.*\n@@||t.example/ok.js$script" }]),
            json!([{ "slot": 1, "lists": [{ "list": 0 }] }]),
            json!({}),
        );
        for page in ["https://news.example/", "https://a.example/", "https://www.google.de/"] {
            assert!(!verdict(&merged, "https://t.example/ok.js", page, "script", false).blocked, "{page}");
        }
    }

    /// #1234 keeps untyped hosts off top-level pages; a list the user added
    /// that is nothing but hosts (a DNS-style NSFW list) still blocks its sites.
    #[test]
    fn user_host_lists_block_their_sites_pages() {
        let ads: String = (0..20).map(|i| format!("||ad{i}.example^\n")).collect::<String>() + "||both.example^\n@@||listed.example^\n##.ad\n";
        let blocked = |nsfw: &str, own: &str, flag: bool, scope: Value, slots: usize, safari: [u16; 2], url: &str| {
            let plan = Plan::new(serde_json::from_value(json!({
                "safari": safari,
                "lists": [
                    { "id": "ads", "text": ads },
                    { "id": "nsfw", "text": nsfw, "blocks_pages": flag, "scope": scope },
                    { "id": "own", "text": own, "blocks_pages": flag },
                ],
                "targets": (1..=slots).map(|slot| json!({ "slot": slot, "lists": if slot == 1 { json!([{ "list": 0 }]) } else { json!([]) } }))
                    .enumerate().map(|(i, mut t)| { if i == slots - 1 { let l = t["lists"].as_array_mut().unwrap(); l.push(json!({ "list": 1 })); l.push(json!({ "list": 2 })); } t }).collect::<Vec<_>>(),
            })).unwrap());
            let blockers = compiled_blockers(&plan, &[]);
            assert!(judge(&blockers, "https://ad1.example/a.js", "https://news.example/", "script", false).blocked);
            assert!(!judge(&blockers, "https://ad1.example/", "https://ad1.example/", "document", false).blocked);
            judge(&blockers, url, url, "document", false).blocked
        };
        let hosts = "! Title: NSFW\n||adult.example^\n||both.example^\n||listed.example^\n";
        for (slots, safari) in [(1, [16, 4]), (3, [16, 4]), (1, [26, 0]), (3, [26, 0])] {
            let at = |list, own, flag, scope, url| blocked(list, own, flag, scope, slots, safari, url);
            for url in ["https://adult.example/", "https://www.adult.example/a", "https://both.example/", "https://listed.example/"] {
                assert!(at(hosts, "", true, json!({}), url), "{url} {slots} {safari:?}");
                assert!(!at(hosts, "", false, json!({}), url), "{url} {slots} {safari:?}");
            }
            let adult = "https://adult.example/";
            assert!(!at(hosts, "@@||adult.example^", true, json!({}), adult), "the user's exception");
            assert!(!at(hosts, "", true, json!({ "exclude": ["adult.example"] }), adult), "an excluded site");
            assert!(at(hosts, "", true, json!({ "exclude": ["other.example"] }), adult), "another excluded site");
            assert!(!at(&format!("{hosts}/banner/*\n"), "", true, json!({}), adult), "a mixed list");
        }
    }

    /// With >= 500 network blocks across multiple targets, cosmetics isolate onto
    /// one slot so network slots can use the `top-document` barrier and omit
    /// `resource-type` without changing any verdict across page or subresource loads.
    #[test]
    fn cosmetic_isolation_and_top_doc_barrier_match_single_slot_oracle() {
        let mut lines = String::new();
        for i in 0..550 {
            lines.push_str(&format!("||ad{i}.example^\n"));
        }
        lines.push_str(concat!(
            "||strict.example^$document\n",
            "||genericdoc.example^$document\n",
            "@@||genericdoc.example^$genericblock\n",
            "||allblock.example^$all\n",
            "@@||strict.example^$document\n",
            "@@||ad0.example^\n",
            "||imp.example^$important\n",
            "@@||imp.example^\n",
            "##.generic-ad\n",
            "site.example##.specific-ad\n",
            "@@||site.example^$generichide\n",
            "@@||clean.example^$elemhide\n",
        ));
        for (safari, expected_rt) in [([18, 0], json!(["document"])), ([26, 0], json!(["top-document"]))] {
            let multi = Plan::new(
                serde_json::from_value(json!({
                    "safari": safari,
                    "lists": [{ "id": "big", "text": lines }],
                    "targets": [
                        { "slot": 1, "lists": [{ "list": 0 }] },
                        { "slot": 2, "lists": [] }
                    ]
                }))
                .unwrap(),
            );
            let oracle = Plan::new(
                serde_json::from_value(json!({
                    "safari": safari,
                    "lists": [{ "id": "big", "text": lines }],
                    "targets": [{ "slot": 1, "lists": [{ "list": 0 }] }]
                }))
                .unwrap(),
            );
            let multi_blockers = compiled_blockers(&multi, &[]);
            let oracle_blockers = compiled_blockers(&oracle, &[]);
            // Verify barrier actually engaged on the network slot (slot 1 = index 0)
            // and cosmetics isolated onto slot 2 (= index 1).
            assert!(
                multi_blockers[0].iter().any(|r| r["action"]["type"] == "ignore-previous-rules"
                    && r["trigger"]["resource-type"] == expected_rt
                    && (safari[0] >= 26 || r["trigger"]["load-context"] == json!(["top-frame"]))),
                "expected top-document barrier on network slot for Safari {safari:?}"
            );
            assert!(
                !multi_blockers[0].iter().any(|r| r["action"]["type"] == "css-display-none"),
                "network slot with barrier must contain no cosmetic hides"
            );
            assert!(
                multi_blockers[1].iter().any(|r| r["action"]["type"] == "css-display-none"),
                "cosmetic slot must hold isolated cosmetic hides"
            );
            for (url, page, rtype, child_frame) in [
                ("https://ad1.example/a.js", "https://news.example/", "script", false),
                ("https://ad1.example/", "https://ad1.example/", "document", false),
                ("https://ad0.example/a.js", "https://news.example/", "script", false),
                ("https://strict.example/", "https://strict.example/", "document", false),
                ("https://allblock.example/", "https://allblock.example/", "document", false),
                ("https://allblock.example/a.js", "https://news.example/", "script", false),
                ("https://imp.example/a.js", "https://news.example/", "script", false),
                ("https://news.example/", "https://news.example/", "document", false),
                ("https://site.example/", "https://site.example/", "document", false),
                ("https://clean.example/", "https://clean.example/", "document", false),
            ] {
                let got = judge(&multi_blockers, url, page, rtype, child_frame);
                let want = judge(&oracle_blockers, url, page, rtype, child_frame);
                assert_eq!(got.blocked, want.blocked, "blocked mismatch for Safari {safari:?} ({url}, {page}, {rtype}, child={child_frame})");
                if rtype == "document" {
                    assert_eq!(got.hidden, want.hidden, "hidden mismatch for Safari {safari:?} ({url}, {page}, {rtype}, child={child_frame})");
                }
            }
            // Untyped host blocks in barrier mode block child-frame iframes on both
            // Safari 18 and Safari 26 (matching uBO and Safari 26 single-slot behavior).
            assert!(
                judge(&multi_blockers, "https://ad1.example/embed", "https://news.example/", "document", true).blocked,
                "barrier mode must block child-frame iframe on Safari {safari:?}"
            );
            // `$genericblock` lifts matching generic `$document` blocks in the post-barrier phase.
            assert!(
                !judge(&multi_blockers, "https://genericdoc.example/", "https://genericdoc.example/", "document", false).blocked,
                "barrier mode $genericblock must lift generic $document block on Safari {safari:?}"
            );
        }
    }

    #[test]
    fn webkit_accepts_combined_fixture() {
        let executable = std::path::Path::new("/tmp/research/bench/wk");
        if !executable.exists() {
            return;
        }
        let plan = plan(
            json!([{ "id":"list", "text":"||tracker.net^\nexample.com##.advert\n@@||allow.net^", "scope":{"exclude":["example.com", "shop.*"]}}]),
            json!([{"slot":1,"lists":[{"list":0}]}]),
            json!({}),
        );
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../target/apply-webkit-fixture.json");
        std::fs::write(
            &path,
            crate::webkit::to_json(&plan.compile_target(0, &[]).output.webkit),
        )
        .unwrap();
        let output = std::process::Command::new(executable)
            .arg(&path)
            .output()
            .unwrap();
        assert!(
            output.status.success() && String::from_utf8_lossy(&output.stdout).contains("ok"),
            "{} {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    /// The real lists in `WBE_BENCH_LISTS` (default /tmp/wbprof/container),
    /// spread over five blockers as lists % 5. `"scoped"` adds site scopes and
    /// a cosmetic scope; `"sharded"` splits every fourth list over two
    /// blockers, so shards and cross-blocker duplicates are covered too.
    fn real_lists_plan(config: &str, change: Option<&str>) -> Plan {
        let scoped = config == "scoped";
        let sharded = config == "sharded";
        let dir = std::env::var("WBE_BENCH_LISTS").unwrap_or("/tmp/wbprof/container".into());
        let mut paths: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|path| {
                let name = path.file_name().unwrap().to_string_lossy();
                name.ends_with(".txt")
                    && !name.starts_with("diff-baseline-")
                    && !name.starts_with("temp_")
                    && !name.ends_with(".advanced.txt")
            })
            .collect();
        paths.sort();
        // Built directly, not through JSON, which would copy every list's text.
        let lists: Vec<ListSpec> = paths
            .iter()
            .enumerate()
            .map(|(index, path)| {
                let scope = if scoped && index % 3 == 0 {
                    SiteScope {
                        exclude: vec!["example.com".into(), "shop.*".into()],
                        only: None,
                    }
                } else if scoped && index % 5 == 4 {
                    SiteScope {
                        exclude: Vec::new(),
                        only: Some(vec!["news.example.com".into(), "example.*".into()]),
                    }
                } else {
                    SiteScope::default()
                };
                let name = path.file_name().unwrap().to_string_lossy().into_owned();
                // An apply after an edit: `change` names a list that gains a rule.
                let mut text = std::fs::read_to_string(path).unwrap();
                if change.is_some_and(|c| name.contains(c)) {
                    text.push_str("\n||round.example^\n");
                }
                ListSpec {
                    id: name,
                    text,
                    path: None,
                    cache_key: None,
                    trusted: false,
                    scope,
                    blocks_pages: false,
                }
            })
            .collect();
        let mut blockers: Vec<Vec<TargetList>> = vec![Vec::new(); 5];
        for index in 0..lists.len() {
            let primary = index % 5;
            if sharded && index % 4 == 0 {
                blockers[primary].push(TargetList { list: index, shard: Some((0, 2)) });
                blockers[(primary + 1) % 5].push(TargetList { list: index, shard: Some((1, 2)) });
            } else {
                blockers[primary].push(TargetList { list: index, shard: None });
            }
        }
        let targets: Vec<TargetSpec> = blockers
            .into_iter()
            .enumerate()
            .map(|(slot, lists)| TargetSpec { slot: slot as u8 + 1, lists, extras: Vec::new() })
            .collect();
        let cosmetics = CosmeticScope {
            sites: SiteScope {
                exclude: if scoped { vec!["news.example.com".into()] } else { Vec::new() },
                only: None,
            },
            generic: true,
        };
        Plan::new(PlanRequest {
            safari: (18, 0),
            lists,
            targets,
            cosmetics,
            limits: Limits::default(),
            extras: Vec::new(),
            known_targets: Vec::new(),
            cache_pack_outputs_max_bytes: 0,
            pack_max_concurrency: 0,
            retain_parse_cache: false,
            skip_pack: false,
        })
    }

    /// Times an apply's phases: `Plan::new` (with the real lists read from
    /// `WBE_BENCH_LISTS`), then each blocker's fingerprint and compile.
    /// Run twice with WBE_BENCH_CHANGE to see an apply after one edit.
    #[test]
    #[ignore]
    fn benchmark_real_lists() {
        let start = std::time::Instant::now();
        let _first = real_lists_plan("plain", None);
        println!("Plan::new (first apply) {:?}", start.elapsed());
        // WBE_BENCH_CHANGE=<name fragment> makes the second apply see one list edited.
        let change = std::env::var("WBE_BENCH_CHANGE").ok();
        let start = std::time::Instant::now();
        let plan = real_lists_plan("plain", change.as_deref());
        println!("Plan::new (next apply, change {change:?}) {:?}", start.elapsed());
        // WBE_BENCH_TARGET=n compiles only that blocker, to attribute peak memory.
        let only: Option<usize> = std::env::var("WBE_BENCH_TARGET").ok().and_then(|v| v.parse().ok());
        for target in (0..5).filter(|t| only.is_none_or(|o| o == *t)) {
            let start = std::time::Instant::now();
            plan.fingerprint(target, &[]);
            let fingerprint = start.elapsed();
            let start = std::time::Instant::now();
            let output = plan.compile_target(target, &[]);
            println!(
                "target {target}: fingerprint {fingerprint:?}, compile {:?}, {} rules",
                start.elapsed(),
                output.output.webkit.rules()
            );
        }
    }

    /// Writes every output of every blocker for the real lists, so a
    /// refactor can be diffed byte for byte. Folder: `WBE_DUMP_DIR`.
    #[test]
    #[ignore]
    fn dump_real_list_outputs() {
        let dir = std::path::PathBuf::from(
            std::env::var("WBE_DUMP_DIR").unwrap_or("/tmp/wbe-mem-baseline".into()),
        );
        std::fs::create_dir_all(&dir).unwrap();
        let extra = Extra {
            text: "example.com##.wbe-extra\n||extra-check.example^\n@@||extra-check.example/ok^$image\nexample.com##+js(set, wbe, 1)\n".into(),
            trusted: false,
            every_blocker: false,
        };
        let cases = [
            ("plain", "plain", Vec::new()),
            ("plain-extra", "plain", vec![extra]),
            ("scoped", "scoped", Vec::new()),
            ("sharded", "sharded", Vec::new()),
        ];
        for (name, config, extras) in cases {
            let plan = real_lists_plan(config, None);
            let mut fingerprints = String::new();
            for target in 0..plan.target_count() {
                let output = plan.compile_target(target, &extras);
                assert_eq!(output.fingerprint, plan.fingerprint(target, &extras));
                fingerprints += &format!("t{target} {}\n", output.fingerprint);
                let base = dir.join(format!("{name}-t{target}"));
                let write = |suffix: &str, text: String| {
                    std::fs::write(format!("{}.{suffix}", base.display()), text).unwrap()
                };
                write("webkit.json", crate::webkit::to_json(&output.output.webkit));
                write(
                    "runtime.json",
                    serde_json::to_string(&output.output.runtime).unwrap(),
                );
                write("admitted.json", serde_json::to_string(&output.admitted).unwrap());
                write("stats.json", serde_json::to_string(&output.output.stats).unwrap());
            }
            std::fs::write(dir.join(format!("{name}-fingerprints.txt")), fingerprints).unwrap();
        }
    }

    #[test]
    fn replicated_cache_populates_once_per_target_and_matches_unmodified() {
        let uncached_limits = Plan::new(PlanRequest {
            safari: (18, 0),
            lists: vec![
                ListSpec {
                    id: "left".into(),
                    text: "||ads.example^\n@@||shared.example^$script\nexample.com#@#.ad\n".into(),
                    path: None,
                    cache_key: None,
                    trusted: false,
                    scope: SiteScope::default(),
                    blocks_pages: false,
                },
                ListSpec {
                    id: "right".into(),
                    text: "||tracker.example^\n@@||other.example^$image\n".into(),
                    path: None,
                    cache_key: None,
                    trusted: false,
                    scope: SiteScope::default(),
                    blocks_pages: false,
                },
            ],
            targets: vec![
                TargetSpec { slot: 1, lists: vec![TargetList { list: 0, shard: None }], extras: Vec::new() },
                TargetSpec { slot: 2, lists: vec![TargetList { list: 1, shard: None }], extras: Vec::new() },
            ],
            cosmetics: CosmeticScope::default(),
            limits: Limits { rules: 0, bytes: 0 },
            extras: Vec::new(),
            known_targets: Vec::new(),
            cache_pack_outputs_max_bytes: 0,
            pack_max_concurrency: 0,
            retain_parse_cache: false,
            skip_pack: false,
        });
        assert!(uncached_limits.replicated_cache.iter().all(|slot| slot.get().is_none()));
        let fp0 = uncached_limits.fingerprint(0, &[]);
        assert!(uncached_limits.replicated_cache[0].get().is_some());
        assert!(uncached_limits.replicated_cache[1].get().is_none());
        let ptr0 = uncached_limits.replicated(0).as_ptr();
        assert_eq!(uncached_limits.compile_target(0, &[]).fingerprint, fp0);
        assert_eq!(uncached_limits.replicated(0).as_ptr(), ptr0);

        let plan = two_lists(
            "||ads.example^\n@@||shared.example^$script\nexample.com#@#.ad\n",
            "||tracker.example^\n@@||other.example^$image\n",
        );
        let fp0_before = plan.fingerprint(0, &[]);
        assert!(plan.replicated_cache[0].get().is_some());

        let ptr0 = plan.replicated(0).as_ptr();
        let compiled0 = plan.compile_target(0, &[]);
        assert_eq!(compiled0.fingerprint, fp0_before);
        assert_eq!(plan.replicated(0).as_ptr(), ptr0);

        assert!(plan.compile_unless(0, &[], Some(fp0_before)).is_none());
        assert_eq!(plan.replicated(0).as_ptr(), ptr0);

        // Concurrent multi-target compiles share the same cached slices cleanly.
        std::thread::scope(|scope| {
            let plan_ref = &plan;
            let h0 = scope.spawn(move || plan_ref.compile_target(0, &[]));
            let h1 = scope.spawn(move || plan_ref.compile_target(1, &[]));
            let o0 = h0.join().unwrap();
            let o1 = h1.join().unwrap();
            assert_eq!(o0.fingerprint, fp0_before);
            assert_eq!(o1.fingerprint, plan.fingerprint(1, &[]));
        });
        assert!(plan.replicated_cache.iter().all(|slot| slot.get().is_some()));
        assert_eq!(plan.replicated(0).as_ptr(), ptr0);
    }

    #[test]
    fn zero_byte_limit_enforces_only_rule_budget() {
        let text = format!("||uncapped-bytes.example^\n{}", wide_text(0));
        let mut request = one_list_request(&text);
        request.limits = Limits { rules: share_of_rules(&request, 0.6), bytes: 0 };
        let plan = Plan::with_cache(request.clone(), &ParseCache::default());
        plan.check_capacity().expect("zero byte limit should allow rebalancing by rules alone");
        for t in 0..plan.target_count() {
            let compiled = plan.compile_target(t, &[]);
            assert!(compiled.output.webkit.as_str().len() > 0);
            plan.check_output(&compiled.output).expect("target output should fit rule-only budget");
        }

        request.limits = Limits { rules: 1, bytes: 0 };
        let too_small = Plan::with_cache(request, &ParseCache::default());
        let err = too_small.check_capacity().expect_err("rule limit must still reject overflow");
        assert!(!err.contains("0 bytes"), "rule-only capacity error should omit zero byte budget: {err}");
    }

    #[test]
    fn pack_concurrency_target_extras_skip_pack_and_retain_cache() {
        let mut req = one_list_request(&format!("||capped-pack.example^\n{}", wide_text(0)));
        req.limits.rules = share_of_rules(&req, 0.45);
        req.cache_pack_outputs_max_bytes = 1 << 30;
        clear_pack_cache();
        let ref_plan = Plan::with_cache(req.clone(), &ParseCache::default());
        let budget = ref_plan.measured_slots().iter().map(|s| s.bytes).sum::<usize>() / 2;
        req.pack_max_concurrency = 1;
        req.cache_pack_outputs_max_bytes = budget;
        clear_pack_cache();
        let capped = Plan::with_cache(req, &ParseCache::default());
        assert_eq!(capped.measured_slots(), ref_plan.measured_slots());
        let kept_bytes: usize = capped.pack_outputs.lock().unwrap().iter().flatten().map(|(_, o)| o.output.webkit.as_str().len()).sum();
        assert!(kept_bytes > 0 && kept_bytes <= budget);

        let compat = Extra { text: "||compat-slot.example^\n".into(), trusted: true, every_blocker: true };
        let own = Extra { text: "zapped.example##.banner\n||zapped-extra.example^\n".into(), trusted: true, every_blocker: false };
        let mut req = one_list_request("||slot-own-extras.example^\n");
        req.limits = Limits::default();
        req.cache_pack_outputs_max_bytes = 1 << 25;
        req.extras = vec![compat.clone()];
        req.targets[4].extras = vec![compat.clone(), own.clone()];
        req.skip_pack = true;
        clear_pack_cache();
        let scan = Plan::with_cache(req.clone(), &ParseCache::default());
        assert!(PACK_CACHE.lock().unwrap().is_none() && scan.capacity().is_none());
        req.skip_pack = false;
        let plan = Plan::with_cache(req.clone(), &ParseCache::default());
        let slot5_extras = vec![compat, own];
        let slot5_fp = plan.fingerprint(4, &slot5_extras);
        assert!(plan.measured_slots()[4].rules >= 2 && scan.fingerprint(4, &slot5_extras) == slot5_fp);
        let taken = plan.compile_unless(4, &slot5_extras, None).expect("takes cached output");
        assert!(taken.fingerprint == slot5_fp && taken.output.webkit.as_str().contains("zapped.example"));
        clear_pack_cache();
        req.skip_pack = true;
        req.known_targets = vec![Some(KnownTarget { fingerprint: format!("{:016x}", plan.fingerprint(0, &req.extras)), rules: 150_001, bytes: 1000 })];
        assert!(Plan::with_cache(req, &ParseCache::default()).capacity().is_some());

        let cache = ParseCache::default();
        for (a, b, retain) in [("||ka.example^", "||kb.example^", true), ("||kc.example^", "||kd.example^", false), ("||ke.example^", "||kf.example^", true)] {
            let mut req = two_list_request(a, b, json!({}));
            req.retain_parse_cache = retain;
            let _ = Plan::with_cache(req, &cache);
        }
        assert_eq!(cache.entries().len(), 4);
    }

    #[test]
    fn wide_fallback_refreshes_replicated_cosmetic_exceptions() {
        let mut left = String::new();
        for i in 0..12 {
            left.push_str(&format!("||blk-{i}.example^\n"));
        }
        left.push_str("##.promo-slot\n");
        let right = "example.org#@#.promo-slot\n";
        let mut req = two_list_request(&left, right, json!({}));
        req.limits = Limits { rules: 1, bytes: 0 };
        clear_pack_cache();
        let first = Plan::with_cache(req.clone(), &ParseCache::default());
        assert!(first.wide.is_none(), "tight limit should fall back past wide packing");
        let second = Plan::with_cache(req, &ParseCache::default());
        assert_eq!(first.fingerprint(0, &[]), second.fingerprint(0, &[]));
        let target0 = first.compile_target(0, &[]);
        assert!(
            target0.output.webkit.as_str().contains("\"*example.org\""),
            "fallback target must still replicate cross-slot cosmetic exceptions"
        );
    }

    #[test]
    fn cosmetic_target_fingerprint_tracks_held_cosmetic_exceptions() {
        let base = (0..10).map(|i| format!("||net-{i}.example^\n")).collect::<String>() + "##.promo-slot\n";
        let with_exc = format!("{base}example.org#@#.promo-slot\n");

        let make = |text: &str| PlanRequest { limits: Limits::default(), ..one_list_request(text) };

        clear_pack_cache();
        let before = Plan::with_cache(make(&base), &ParseCache::default());
        let ct = before.wide.as_ref().and_then(|w| w.cosmetic_target).expect("dedicated cosmetic slot");
        assert!(before.assigned(ct, 0).is_none(), "cosmetic slot must not directly own the list");
        let fp_before = before.fingerprint(ct, &[]);

        clear_pack_cache();
        let after = Plan::with_cache(make(&with_exc), &ParseCache::default());
        assert_eq!(after.wide.as_ref().and_then(|w| w.cosmetic_target), Some(ct));
        assert_ne!(after.fingerprint(ct, &[]), fp_before, "cosmetic slot fingerprint must change when held exceptions change");
        let compiled = after.compile_unless(ct, &[], Some(fp_before)).expect("stale cosmetic slot must recompile");
        assert!(compiled.output.webkit.as_str().contains("\"*example.org\""));
    }

    #[test]
    fn single_list_update_invalidates_only_affected_blockers() {
        let extras = [Extra { text: "||extra-net.example^\n##.extra-hide\n".into(), trusted: false, every_blocker: true }];
        let ads: String = (0..10).map(|i| format!("||ad{i}.example^\n")).collect::<String>() + "##.ad-box\n";
        let (priv_text, aff_text, host_text) = ("||priv0.example^\n@@||priv0.example^\n", "!#safari_cb_affinity(security)\n||sec0.example^\n", "||hostblock.example^\n");
        let make = |a: &str, p: &str, f: &str, pages: bool, prefix: Option<&str>| -> Plan {
            let mut lists = vec![
                json!({ "id": "ads", "text": a }), json!({ "id": "privacy", "text": p }),
                json!({ "id": "affinity", "text": f }), json!({ "id": "hosts", "text": host_text, "blocks_pages": pages }),
            ];
            let shift = usize::from(prefix.is_some());
            if let Some(t) = prefix { lists.insert(0, json!({ "id": "unused", "text": t })); }
            let targets: Value = (0..5).map(|i| json!({ "slot": i + 1, "lists": if i < 4 { json!([{ "list": i + shift }]) } else { json!([]) } })).collect();
            clear_pack_cache();
            Plan::with_cache(serde_json::from_value(json!({
                "safari": [18, 0], "lists": lists, "targets": targets,
                "extras": [{ "text": extras[0].text, "trusted": false, "every_blocker": true }]
            })).unwrap(), &ParseCache::default())
        };
        let base = make(&ads, priv_text, aff_text, false, None);
        let ct = base.wide.as_ref().and_then(|w| w.cosmetic_target).expect("cosmetic target");
        let base_fps: Vec<u64> = (0..5).map(|t| base.fingerprint(t, &extras)).collect();
        let dirty = |next: &Plan| -> Vec<usize> { (0..5).filter(|&t| next.fingerprint(t, &extras) != base_fps[t]).collect() };

        assert_eq!(dirty(&make(&ads, &format!("! comment\n{priv_text}"), aff_text, false, None)), Vec::<usize>::new());
        assert_eq!(dirty(&make(&ads, priv_text, "!#safari_cb_affinity(security)\n||sec1.example^\n||sec0.example^\n", false, None)), vec![2]);
        assert_eq!(dirty(&make(&format!("{ads}##.promo-new\n"), &format!("{priv_text}example.org#@#.ad-box\n"), aff_text, false, None)), vec![ct]);
        let pages = make(&ads, priv_text, aff_text, true, None);
        let pages_dirty = dirty(&pages);
        assert_eq!(pages_dirty.len(), 1);
        assert!(pages.holds(pages_dirty[0], 3, pages.parsed[3].records().next().unwrap()));
        assert_eq!(dirty(&make(&ads, priv_text, aff_text, false, Some("||unused.example^\n"))), Vec::<usize>::new());
    }

    #[test]
    fn split_wide_excludes_cosmetic_target() {
        let mut request = one_list_request(&format!("{}##.promo-slot\n||strict.example^$document\n@@||strict.example^$document\n", wide_text(0)));
        request.limits.rules = share_of_rules(&request, 0.3);
        clear_pack_cache();
        let packed = Plan::new(request.clone());
        packed.check_capacity().unwrap();
        let wide = packed.wide.as_ref().expect("wide packing");
        let ct = wide.cosmetic_target.expect("cosmetic target");
        assert_eq!((wide.target, ct), (0, 1));
        assert!(rules(&packed, ct).iter().any(|r| r["action"]["type"] == "css-display-none"));
        assert!(!rules(&packed, ct).iter().any(|r| r["action"]["type"] == "block"));
        let split_targets: Vec<usize> = wide.split.iter().map(|&(t, _)| t).collect();
        assert!(split_targets.len() >= 2 && !split_targets.contains(&ct));
        for t in split_targets {
            assert!(rules(&packed, t).iter().any(|r| r["action"]["type"] == "ignore-previous-rules"
                && r["trigger"]["resource-type"] == json!(["document"]) && r["trigger"]["load-context"] == json!(["top-frame"])));
        }
        let mut urls = wide_urls(0);
        urls.push("https://strict.example/".into());
        let packed_blockers = compiled_blockers(&packed, &[]);
        request.limits.rules = 0;
        let oracle_blockers = compiled_blockers(&Plan::new(request), &[]);
        for url in &urls {
            for (top, res, child) in [(PAGE, "script", false), (url.as_str(), "document", false), (PAGE, "document", true)] {
                let (got, want) = (judge(&packed_blockers, url, top, res, child), judge(&oracle_blockers, url, top, res, child));
                assert_eq!(got.blocked, want.blocked, "{url} on {top} as {res} (child={child})");
                if res == "document" && !child { assert_eq!(got.hidden, want.hidden, "{url}"); }
            }
        }
    }
}

