//! Rules to Safari JSON.
//!
//! Output order matters: WebKit applies rules top to bottom and
//! `ignore-previous-rules` only cancels earlier matches. Each sub-compiler
//! tags its rules with a `Tier`; the final list is a stable sort by tier.
//! The tier order is the precedence policy proven in scripts/proofs.
//! Because `ignore-previous-rules` cancels every earlier match, page-level
//! cosmetic exceptions sit right after the hides they cancel and before any
//! network rule.

pub(crate) mod cosmetic;
pub(crate) mod network;
pub(crate) mod prune;
pub mod regex;

use crate::ast::{CosmeticRule, NetworkRule, ParsedLine, Rule, ScriptletRule, SourceRef};
#[cfg(test)]
use crate::webkit::WkRule;
use crate::webkit::{SafariVersion, WebkitJson};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum Tier {
    GenericHide = 0,
    /// `$generichide`: cancels generic hides only.
    GenericHideException = 1,
    SpecificHide = 2,
    /// `$elemhide` (and `$specifichide`, widened): cancels all hides.
    ElemHideException = 3,
    /// `$denyallow`: the block, then its exclusions.
    DenyallowBlock = 4,
    /// The exclusions of a `$denyallow` block. Each cancels only the blocks
    /// before it, so they sit ahead of every other block.
    DenyallowException = 5,
    /// Blocks with no page domains, which `$genericblock` lifts.
    GenericBlock = 6,
    /// `$genericblock`: cancels the generic blocks before it on the page's
    /// subresources, leaving its hides and the blocks after it in place.
    GenericBlockException = 7,
    Block = 8,
    Exception = 9,
    /// `$important` with `$denyallow`: the block, then its exclusions.
    ImportantDenyallowBlock = 10,
    /// The exclusions of an important `$denyallow` block, ahead of every
    /// other important block for the same reason.
    ImportantDenyallowException = 11,
    ImportantBlock = 12,
    /// AdGuard `$important` exceptions override important blocks.
    ImportantException = 13,
    /// Single `top-document` `ignore-previous-rules` barrier in cosmetic-free
    /// blockers so pre-barrier untyped network rules can omit `resource-type`.
    TopDocBarrier = 14,
    /// Explicit `$document` / `$all` top-document rules placed after the barrier.
    TopDocDenyallowBlock = 15,
    TopDocDenyallowException = 16,
    TopDocGenericBlock = 17,
    TopDocGenericBlockException = 18,
    TopDocBlock = 19,
    TopDocException = 20,
    ImportantTopDocDenyallowBlock = 21,
    ImportantTopDocDenyallowException = 22,
    ImportantTopDocBlock = 23,
    ImportantTopDocException = 24,
    /// `@@...$document`: cancels everything on the page.
    DocumentException = 25,
}

impl Tier {
    const COUNT: usize = 26;

    /// The post-barrier `top-document` equivalent of a pre-barrier network tier.
    #[inline]
    pub(crate) fn top_doc(self) -> Tier {
        match self {
            Tier::DenyallowBlock => Tier::TopDocDenyallowBlock,
            Tier::DenyallowException => Tier::TopDocDenyallowException,
            Tier::GenericBlock => Tier::TopDocGenericBlock,
            Tier::GenericBlockException => Tier::TopDocGenericBlockException,
            Tier::Block => Tier::TopDocBlock,
            Tier::Exception => Tier::TopDocException,
            Tier::ImportantDenyallowBlock => Tier::ImportantTopDocDenyallowBlock,
            Tier::ImportantDenyallowException => Tier::ImportantTopDocDenyallowException,
            Tier::ImportantBlock => Tier::ImportantTopDocBlock,
            Tier::ImportantException => Tier::ImportantTopDocException,
            other => other,
        }
    }

    #[inline]
    fn is_top_doc_phase(self) -> bool {
        (self as u8) >= (Tier::TopDocDenyallowBlock as u8)
            && (self as u8) <= (Tier::ImportantTopDocException as u8)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CompileOptions {
    pub safari: SafariVersion,
}

pub struct ListInput<'a> {
    pub text: &'a str,
    /// Trusted lists may use `trusted-*` scriptlets (uBO: its own lists and
    /// the user's rules).
    pub trusted: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Stats {
    pub lines: u64,
    pub rules: u64,
    pub native_rules: u64,
    pub runtime_rules: u64,
    /// Reason -> count, for rules neither native nor runtime.
    pub dropped: BTreeMap<String, u64>,
}

impl Stats {
    pub fn drop(&mut self, reason: &str) {
        *self.dropped.entry(reason.to_string()).or_default() += 1;
    }
}

#[derive(Debug, Clone, Default)]
pub struct CompileOutput {
    pub webkit: WebkitJson,
    /// Normalized uBO lines for `runtime::Engine`, one per rule.
    pub runtime: Vec<String>,
    pub stats: Stats,
}

#[cfg(test)]
pub(crate) struct Tiered {
    pub tier: Tier,
    pub rule: WkRule,
}

/// Safari JSON of the network rules, written as they are compiled. Each unit
/// of work writes its own arena and `entries` locates every rule in one of
/// them. Nothing is held as a `WkRule`, which costs several allocations per
/// rule.
#[derive(Debug, Default)]
pub(crate) struct Emitted {
    arenas: Vec<Vec<u8>>,
    entries: Vec<Entry>,
    /// The blocks anchored at a hostname, for `network::drop_subsumed`.
    anchored: Vec<network::Anchored>,
    /// True when at least one pre-barrier rule omitted `resource-type` and
    /// requires the `TopDocBarrier` rule to avoid blocking top-level navigation.
    pub(crate) used_barrier: bool,
}

#[derive(Debug)]
pub(super) struct Entry {
    tier: Tier,
    arena: u32,
    /// `arenas[arena][start..end]` is the rule, unless `domain` is set.
    start: usize,
    end: usize,
    /// An `if-domain` rule: its domain list can grow when rules merge.
    domain: Option<Box<DomainSpan>>,
    shape: prune::Shape,
}

#[derive(Debug)]
pub(super) struct DomainSpan {
    /// `arena[start..head]` ends before the `if-domain` key and
    /// `arena[tail..end]` starts after its array.
    head: usize,
    tail: usize,
    domains: Vec<String>,
    /// Written as `if-top-url` regexes (`regex::host_top_url`).
    top: bool,
    /// True once `dedupe_and_merge` appends domains past what `arena[head..tail]` holds.
    dirty: bool,
    /// Serialized key and array for a dirty span, filled once before rendering.
    cached_json: Vec<u8>,
}

impl DomainSpan {
    /// Writes the condition's key and value directly into `out`.
    pub(super) fn write_json_parts(top: bool, domains: &[String], out: &mut Vec<u8>) {
        if top {
            out.extend_from_slice(b",\"if-top-url\":");
            write_top_url_array(domains, out);
        } else {
            out.extend_from_slice(b",\"if-domain\":");
            write_json_str_array(domains, out);
        }
    }

    fn write_json(&self, out: &mut Vec<u8>) {
        Self::write_json_parts(self.top, &self.domains, out);
    }
}

pub(super) fn write_json_str_array(items: &[String], out: &mut Vec<u8>) {
    out.push(b'[');
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        crate::webkit::write_json_str(out, item);
    }
    out.push(b']');
}

pub(super) fn write_top_url_array(domains: &[String], out: &mut Vec<u8>) {
    out.push(b'[');
    let mut buf = String::with_capacity(64);
    for (i, d) in domains.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        buf.clear();
        regex::push_host_top_url(d, &mut buf).expect("ASCII domain");
        crate::webkit::write_json_str(out, &buf);
    }
    out.push(b']');
}

pub(crate) use network::{split_host, surviving, Context as NetworkContext};

/// Tiers in output order.
const TIERS: [Tier; Tier::COUNT] = [
    Tier::GenericHide,
    Tier::GenericHideException,
    Tier::SpecificHide,
    Tier::ElemHideException,
    Tier::DenyallowBlock,
    Tier::DenyallowException,
    Tier::GenericBlock,
    Tier::GenericBlockException,
    Tier::Block,
    Tier::Exception,
    Tier::ImportantDenyallowBlock,
    Tier::ImportantDenyallowException,
    Tier::ImportantBlock,
    Tier::ImportantException,
    Tier::TopDocBarrier,
    Tier::TopDocDenyallowBlock,
    Tier::TopDocDenyallowException,
    Tier::TopDocGenericBlock,
    Tier::TopDocGenericBlockException,
    Tier::TopDocBlock,
    Tier::TopDocException,
    Tier::ImportantTopDocDenyallowBlock,
    Tier::ImportantTopDocDenyallowException,
    Tier::ImportantTopDocBlock,
    Tier::ImportantTopDocException,
    Tier::DocumentException,
];

impl Emitted {
    /// Room for `rules` network rules of roughly 256 bytes of JSON each, in
    /// one arena. The reserved bytes are not touched, so they cost nothing.
    fn with_capacity(rules: usize) -> Self {
        Self {
            arenas: vec![Vec::with_capacity(rules * 256)],
            entries: Vec::with_capacity(rules + rules / 4),
            anchored: Vec::new(),
            used_barrier: false,
        }
    }

    /// The arena rules are written to now.
    pub(super) fn arena(&mut self) -> usize {
        if self.arenas.is_empty() {
            self.arenas.push(Vec::new());
        }
        self.arenas.len() - 1
    }

    /// `parts` in order, as one output. Arenas move; entries are re-pointed.
    fn absorb(parts: Vec<Emitted>) -> Emitted {
        let rules: usize = parts.iter().map(|p| p.entries.len()).sum();
        let mut out = Emitted {
            arenas: Vec::with_capacity(parts.len()),
            entries: Vec::with_capacity(rules),
            anchored: Vec::new(),
            used_barrier: false,
        };
        for part in parts {
            let base = out.arenas.len() as u32;
            let first = out.entries.len();
            out.used_barrier |= part.used_barrier;
            out.arenas.extend(part.arenas);
            out.anchored.extend(part.anchored.into_iter().map(|mut a| {
                a.entry += first;
                a
            }));
            out.entries.extend(part.entries.into_iter().map(|mut e| {
                e.arena += base;
                e
            }));
        }
        out
    }

    fn render(&self, entry: &Entry, out: &mut Vec<u8>) {
        let arena = &self.arenas[entry.arena as usize];
        match &entry.domain {
            Some(span) if span.dirty => {
                out.extend_from_slice(&arena[entry.start..span.head]);
                if span.cached_json.is_empty() {
                    span.write_json(out);
                } else {
                    out.extend_from_slice(&span.cached_json);
                }
                out.extend_from_slice(&arena[span.tail..entry.end]);
            }
            None | Some(_) => out.extend_from_slice(&arena[entry.start..entry.end]),
        }
    }

    /// The bytes `render` writes for `entry`.
    fn rendered_len(&self, entry: &Entry) -> usize {
        match &entry.domain {
            Some(span) if span.dirty => {
                debug_assert!(!span.cached_json.is_empty());
                (span.head - entry.start) + span.cached_json.len() + (entry.end - span.tail)
            }
            None | Some(_) => entry.end - entry.start,
        }
    }

    pub(crate) fn push_css_rule(
        &mut self,
        tier: Tier,
        trigger: &crate::webkit::WkTrigger,
        selector: &str,
    ) {
        let arena = self.arena();
        let bytes = &mut self.arenas[arena];
        let start = bytes.len();
        bytes.extend_from_slice(b"{\"trigger\":{\"url-filter\":");
        crate::webkit::write_json_str(bytes, &trigger.url_filter);
        if trigger.url_filter_is_case_sensitive == Some(true) {
            bytes.extend_from_slice(b",\"url-filter-is-case-sensitive\":true");
        }
        if let Some(types) = &trigger.resource_type {
            bytes.extend_from_slice(b",\"resource-type\":[");
            for (i, t) in types.iter().enumerate() {
                if i > 0 {
                    bytes.push(b',');
                }
                bytes.extend_from_slice(t.json_bytes());
            }
            bytes.push(b']');
        }
        if let Some(domains) = &trigger.if_domain {
            bytes.extend_from_slice(b",\"if-domain\":");
            write_json_str_array(domains, bytes);
        }
        if let Some(domains) = &trigger.unless_domain {
            bytes.extend_from_slice(b",\"unless-domain\":");
            write_json_str_array(domains, bytes);
        }
        if let Some(urls) = &trigger.if_top_url {
            bytes.extend_from_slice(b",\"if-top-url\":");
            write_json_str_array(urls, bytes);
        }
        if let Some(urls) = &trigger.unless_top_url {
            bytes.extend_from_slice(b",\"unless-top-url\":");
            write_json_str_array(urls, bytes);
        }
        bytes.extend_from_slice(b"},\"action\":{\"type\":\"css-display-none\",\"selector\":");
        crate::webkit::write_json_str(bytes, selector);
        bytes.extend_from_slice(b"}}");
        let end = bytes.len();
        self.entries.push(Entry {
            tier,
            arena: arena as u32,
            start,
            end,
            domain: None,
            shape: prune::Shape::of_trigger(false, trigger),
        });
    }

    /// Everything emitted, in tier order; within a tier, emission order.
    /// `seen` holds the rules that come before these; an ignore that cancels
    /// none of them or of the rules here before it is left out (`prune`).
    /// `network_front` goes after the hides and their exceptions and before
    /// every network tier: a hide exception applies to every load of its
    /// page, so nothing it can cancel may come before it but hides.
    fn into_webkit(
        mut self,
        seen: &mut prune::Seen,
        network_front: &WebkitJson,
        safari: SafariVersion,
    ) -> WebkitJson {
        let mut buckets: [Vec<usize>; Tier::COUNT] = std::array::from_fn(|_| Vec::new());
        for (i, entry) in self.entries.iter().enumerate() {
            buckets[entry.tier as usize].push(i);
        }
        let mut order = Vec::with_capacity(self.entries.len());
        let mut front_at = 0;
        let mut barrier_at: Option<usize> = None;
        let mut seen_top_doc = prune::Seen::default();
        for tier in TIERS {
            if tier == Tier::DenyallowBlock {
                front_at = order.len();
            }
            if tier == Tier::TopDocBarrier {
                if self.used_barrier {
                    barrier_at = Some(order.len());
                }
                continue;
            }
            let top_phase = tier.is_top_doc_phase();
            for &i in &buckets[tier as usize] {
                let entry = &mut self.entries[i];
                if let Some(span) = entry.domain.as_deref().filter(|s| s.top) {
                    entry.shape.set_page(prune::Page::If(span.domains.iter().map(|d| prune::domain_host(d)).collect()));
                }
                if matches!(tier, Tier::GenericHide | Tier::SpecificHide) {
                    seen.add_hide(&entry.shape);
                } else if !entry.shape.ignore {
                    if top_phase {
                        seen_top_doc.add(&entry.shape);
                    } else {
                        seen.add(&entry.shape);
                    }
                } else if tier == Tier::DocumentException {
                    if !seen.overlaps(&entry.shape, true) && !seen_top_doc.overlaps(&entry.shape, false) {
                        continue;
                    }
                } else if top_phase {
                    if !seen_top_doc.overlaps(&entry.shape, false) {
                        continue;
                    }
                } else if !seen.overlaps(
                    &entry.shape,
                    matches!(tier, Tier::GenericHideException | Tier::ElemHideException),
                ) {
                    continue;
                }
                order.push(i);
            }
        }
        // Serialize each merged domain span once before `rendered_len` and `render`.
        for &i in &order {
            if let Some(span) = self.entries[i].domain.as_deref_mut() {
                if span.dirty && span.cached_json.is_empty() {
                    DomainSpan::write_json_parts(span.top, &span.domains, &mut span.cached_json);
                }
            }
        }
        let barrier_json: &'static [u8] = if safari.at_least(26, 0) {
            br#"{"trigger":{"url-filter":".*","resource-type":["top-document"]},"action":{"type":"ignore-previous-rules"}}"#
        } else {
            br#"{"trigger":{"url-filter":".*","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"ignore-previous-rules"}}"#
        };
        // Sized up front so the output is never copied to grow.
        let front = network_front.as_str();
        let front = &front[1..front.len() - 1];
        let barrier_extra = if barrier_at.is_some() { barrier_json.len() + 1 } else { 0 };
        let size = order.iter().map(|&i| self.rendered_len(&self.entries[i]) + 1).sum::<usize>()
            + front.len()
            + barrier_extra
            + 3;
        let mut json = Vec::with_capacity(size);
        json.push(b'[');
        let comma = |json: &mut Vec<u8>| {
            if json.len() > 1 {
                json.push(b',');
            }
        };
        for n in 0..=order.len() {
            if n == front_at && !front.is_empty() {
                comma(&mut json);
                json.extend_from_slice(front.as_bytes());
            }
            if barrier_at == Some(n) {
                comma(&mut json);
                json.extend_from_slice(barrier_json);
            }
            if let Some(&i) = order.get(n) {
                comma(&mut json);
                self.render(&self.entries[i], &mut json);
            }
        }
        json.push(b']');
        let total_rules = order.len() + network_front.rules() + usize::from(barrier_at.is_some());
        WebkitJson::from_ascii_bytes(json, total_rules)
    }

    #[cfg(test)]
    pub(crate) fn tiered(&self) -> Vec<Tiered> {
        self.entries
            .iter()
            .map(|entry| {
                let mut json = Vec::new();
                self.render(entry, &mut json);
                Tiered {
                    tier: entry.tier,
                    rule: serde_json::from_slice(&json).expect("rule parses back"),
                }
            })
            .collect()
    }
}

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::OnceLock;

/// Live helper threads across the process. The calling thread always does work;
/// extra helpers come from this budget so nested parallel loops degrade inline
/// instead of multiplying OS threads.
static HELPERS: AtomicUsize = AtomicUsize::new(0);
/// 0 means automatic (`available_parallelism() - 1`); positive values clamp total
/// threads to `limit` (so `limit - 1` helpers).
static MAX_THREADS: AtomicUsize = AtomicUsize::new(0);
static DETECTED_CORES: OnceLock<usize> = OnceLock::new();

fn helper_limit() -> usize {
    let configured = MAX_THREADS.load(Ordering::Relaxed);
    let total = if configured > 0 {
        configured
    } else {
        *DETECTED_CORES.get_or_init(|| {
            std::thread::available_parallelism().map_or(4, |n| n.get())
        })
    };
    total.saturating_sub(1)
}

/// Overrides the process-wide thread ceiling (`0` restores automatic core count).
pub(crate) fn set_max_threads(max_threads: usize) {
    MAX_THREADS.store(max_threads, Ordering::Relaxed);
}

struct Permits(usize);

impl Permits {
    fn take(desired: usize) -> Self {
        if desired == 0 {
            return Self(0);
        }
        let limit = helper_limit();
        let mut current = HELPERS.load(Ordering::Relaxed);
        loop {
            let available = limit.saturating_sub(current);
            let granted = desired.min(available);
            if granted == 0 {
                return Self(0);
            }
            match HELPERS.compare_exchange_weak(
                current,
                current + granted,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => return Self(granted),
                Err(actual) => current = actual,
            }
        }
    }
}

impl Drop for Permits {
    fn drop(&mut self) {
        if self.0 > 0 {
            HELPERS.fetch_sub(self.0, Ordering::AcqRel);
        }
    }
}

/// `body(i)` for every `i < count`, bounded by the process-wide helper budget,
/// results in order. Indices are handed out one at a time, so uneven items still
/// balance, and nested calls degrade inline without blocking.
pub(crate) fn parallel_indices<R: Send>(count: usize, body: impl Fn(usize) -> R + Sync) -> Vec<R> {
    parallel_indices_capped(count, 0, body)
}

pub(crate) fn parallel_indices_capped<R: Send>(count: usize, max_workers: usize, body: impl Fn(usize) -> R + Sync) -> Vec<R> {
    if count == 0 {
        return Vec::new();
    }
    crate::cancel::check();

    let cap = if max_workers == 0 { count } else { max_workers.min(count) };
    let permits = Permits::take(cap.saturating_sub(1));
    if permits.0 == 0 {
        let mut out = Vec::with_capacity(count);
        for i in 0..count {
            crate::cancel::check();
            out.push(body(i));
        }
        return out;
    }

    let token = crate::cancel::current();
    let next = AtomicUsize::new(0);
    // Hand out small batches instead of 1 item per atomic op to avoid cache-line
    // ping-pong on large arrays (e.g. 150k rules in dedupe_and_merge) while
    // keeping uneven workloads balanced.
    let workers = permits.0 + 1;
    let batch = (count / (workers * 8)).clamp(1, 256);
    let mut panic_payload: Option<Box<dyn std::any::Any + Send>> = None;
    let chunks: Vec<(usize, Vec<R>)> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..permits.0)
            .map(|_| {
                let (body, next, token) = (&body, &next, token.clone());
                scope.spawn(move || {
                    crate::cancel::with_token(token, || {
                        let mut done = Vec::new();
                        loop {
                            if crate::cancel::is_cancelled() {
                                break done;
                            }
                            let start = next.fetch_add(batch, Ordering::Relaxed);
                            if start >= count {
                                break done;
                            }
                            let end = (start + batch).min(count);
                            let mut part = Vec::with_capacity(end - start);
                            for i in start..end {
                                part.push(body(i));
                            }
                            done.push((start, part));
                        }
                    })
                })
            })
            .collect();

        // Calling thread participates in the same work-stealing loop.
        let mut local = Vec::new();
        let local_result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            loop {
                if crate::cancel::is_cancelled() {
                    break;
                }
                let start = next.fetch_add(batch, Ordering::Relaxed);
                if start >= count {
                    break;
                }
                let end = (start + batch).min(count);
                let mut part = Vec::with_capacity(end - start);
                for i in start..end {
                    part.push(body(i));
                }
                local.push((start, part));
            }
        }));
        if let Err(payload) = local_result {
            if !payload.is::<crate::cancel::Cancelled>() {
                panic_payload = Some(payload);
            }
        }

        let mut all = local;
        for handle in handles {
            match handle.join() {
                Ok(chunk) => all.extend(chunk),
                Err(payload) => {
                    if !payload.is::<crate::cancel::Cancelled>() && panic_payload.is_none() {
                        panic_payload = Some(payload);
                    }
                }
            }
        }
        all
    });
    drop(permits);

    if let Some(payload) = panic_payload {
        std::panic::resume_unwind(payload);
    }
    crate::cancel::check();

    let mut chunks = chunks;
    chunks.sort_unstable_by_key(|(start, _)| *start);
    let mut out = Vec::with_capacity(count);
    for (_, part) in chunks {
        out.extend(part);
    }
    debug_assert_eq!(out.len(), count);
    out
}

/// The cosmetic and scriptlet rules of one blocker, in compile order.
#[derive(Debug, Clone, Default)]
pub struct Others {
    pub cosmetic: Vec<CosmeticRule>,
    pub scriptlets: Vec<ScriptletRule>,
}

/// Parsed rules ready for `compile_rules`, which takes them over.
#[derive(Debug, Clone, Default)]
pub struct RuleSet {
    pub rules: Vec<Rule>,
}

impl RuleSet {
    pub fn push(&mut self, rule: Rule) {
        self.rules.push(rule);
    }
}

/// Parses one line directly without intermediate `Vec`/`Stats` allocations.
pub(crate) fn parse_one(
    line: &str,
    source: SourceRef,
    trusted: bool,
    stats: &mut Stats,
) -> Option<Rule> {
    stats.lines += 1;
    let normalized = crate::normalize::adguard_to_ubo(line);
    match crate::parse_line(&normalized, source) {
        ParsedLine::Ignored => None,
        ParsedLine::Unsupported { reason } | ParsedLine::Invalid { reason } => {
            stats.drop(&reason);
            None
        }
        ParsedLine::Rule(Rule::Scriptlet(r))
            if !trusted && !r.exception && crate::parse::cosmetic::is_trusted_only(&r.name) =>
        {
            stats.drop("untrusted trusted-* scriptlet");
            None
        }
        ParsedLine::Rule(Rule::Scriptlet(r)) if !trusted && !r.exception => {
            if let Some(reason) = crate::parse::cosmetic::untrusted_scriptlet_unsafe(&r) {
                stats.drop(reason);
                return None;
            }
            stats.rules += 1;
            Some(Rule::Scriptlet(r))
        }
        ParsedLine::Rule(Rule::Cosmetic(r)) if !trusted && !r.exception => {
            if let Some(reason) = crate::parse::cosmetic::untrusted_cosmetic_unsafe(&r) {
                stats.drop(reason);
                return None;
            }
            stats.rules += 1;
            Some(Rule::Cosmetic(r))
        }
        ParsedLine::Rule(rule) => {
            stats.rules += 1;
            Some(rule)
        }
    }
}

/// Parses one list. Untrusted lists cannot inject `trusted-*` scriptlets.
pub fn parse_list(text: &str, list: u32, trusted: bool, stats: &mut Stats) -> Vec<Rule> {
    let mut rules = Vec::new();
    for (i, line) in text.lines().enumerate() {
        let source = SourceRef {
            list,
            line: i as u32 + 1,
        };
        if let Some(rule) = parse_one(line, source, trusted, stats) {
            rules.push(rule);
        }
    }
    rules
}

pub fn compile(inputs: &[ListInput], opts: &CompileOptions) -> CompileOutput {
    compile_impl(inputs, opts, false)
}

/// Like `compile`, forcing the `top-document` barrier mode on cosmetic-free
/// blockers regardless of rule count (used by CLI `--barrier` and proofs).
pub fn compile_with_barrier(inputs: &[ListInput], opts: &CompileOptions) -> CompileOutput {
    compile_impl(inputs, opts, true)
}

fn compile_impl(inputs: &[ListInput], opts: &CompileOptions, force_barrier: bool) -> CompileOutput {
    let mut stats = Stats::default();
    let mut set = RuleSet::default();
    for (list, input) in inputs.iter().enumerate() {
        set.rules
            .extend(parse_list(input.text, list as u32, input.trusted, &mut stats));
    }
    compile_rules_impl(set, opts, stats, force_barrier)
}

/// Compiles parsed rules. `stats` carries what parsing counted.
pub fn compile_rules(set: RuleSet, opts: &CompileOptions, stats: Stats) -> CompileOutput {
    compile_rules_impl(set, opts, stats, false)
}

fn compile_rules_impl(
    set: RuleSet,
    opts: &CompileOptions,
    stats: Stats,
    force_barrier: bool,
) -> CompileOutput {
    let mut network = Vec::new();
    let mut others = Others::default();
    for rule in set.rules {
        match rule {
            Rule::Network(r) => network.push(*r),
            Rule::Cosmetic(r) => others.cosmetic.push(r),
            Rule::Scriptlet(r) => others.scriptlets.push(r),
        }
    }
    let use_barrier = others.cosmetic.is_empty()
        && opts.safari.at_least(15, 0)
        && (force_barrier || network.len() >= 8);
    let mut ctx = network::Context::default();
    network.iter().for_each(|r| ctx.add(r));
    let network = std::sync::Mutex::new(Some(network));
    compile_blocker(
        &ctx,
        1,
        |_| network.lock().expect("unit lock").take().expect("one unit"),
        others,
        opts,
        stats,
        &mut prune::Seen::default(),
        &WebkitJson::default(),
        use_barrier,
    )
}

/// Compiles one blocker. Its network rules come in `units` groups: `unit(i)`
/// returns group `i` and is called once, from any thread. `ctx` covers every
/// network rule. Groups compile in parallel and are written in order, while
/// the cosmetic and scriptlet rules compile alongside them. `seen` holds the
/// rules the blocker places before these and gains these (`prune`), and
/// `network_front` is placed ahead of the network rules (`into_webkit`).
#[allow(clippy::too_many_arguments)]
pub(crate) fn compile_blocker<U>(
    ctx: &network::Context,
    units: usize,
    unit: U,
    others: Others,
    opts: &CompileOptions,
    mut stats: Stats,
    seen: &mut prune::Seen,
    network_front: &WebkitJson,
    use_barrier: bool,
) -> CompileOutput
where
    U: Fn(usize) -> Vec<NetworkRule> + Sync,
{
    let use_barrier = use_barrier
        && !others.cosmetic.iter().any(|r| !r.exception)
        && opts.safari.at_least(15, 0);
    let mut runtime = Vec::new();
    let mut cosmetic_emitted = Emitted::default();
    let cosmetic: Vec<&CosmeticRule> = others.cosmetic.iter().collect();
    crate::cancel::check();
    let (mut emitted, network_stats, page_exceptions) = if cosmetic.is_empty() {
        network::compile_units(ctx, units, &unit, opts.safari, use_barrier)
    } else {
        let permits = Permits::take(1);
        if permits.0 > 0 {
            let token = crate::cancel::current();
            let unit_ref = &unit;
            let outcome = std::thread::scope(|scope| {
                let worker = scope.spawn(move || {
                    crate::cancel::with_token(token, || {
                        network::compile_units(ctx, units, unit_ref, opts.safari, use_barrier)
                    })
                });
                let cosmetic_result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    cosmetic::compile(&cosmetic, opts, &mut cosmetic_emitted, &mut runtime, &mut stats);
                }));
                let worker_result = worker.join();
                (cosmetic_result, worker_result)
            });
            drop(permits);
            match outcome {
                (Ok(()), Ok(net)) => net,
                (Err(p), Ok(_)) | (Ok(()), Err(p)) => std::panic::resume_unwind(p),
                (Err(p1), Err(p2)) => {
                    if !p1.is::<crate::cancel::Cancelled>() {
                        std::panic::resume_unwind(p1)
                    } else {
                        std::panic::resume_unwind(p2)
                    }
                }
            }
        } else {
            let net = network::compile_units(ctx, units, &unit, opts.safari, use_barrier);
            crate::cancel::check();
            cosmetic::compile(&cosmetic, opts, &mut cosmetic_emitted, &mut runtime, &mut stats);
            net
        }
    };
    crate::cancel::check();
    // Compiled, the cosmetic rules and hides are not held through the rest.
    drop(cosmetic);
    drop(others.cosmetic);
    stats.merge(&network_stats);
    if !cosmetic_emitted.entries.is_empty() {
        emitted = Emitted::absorb(vec![cosmetic_emitted, emitted]);
    }
    runtime.extend(page_exceptions);
    for s in others.scriptlets {
        runtime.push(s.raw);
    }
    stats.runtime_rules = runtime.len() as u64;

    crate::cancel::check();
    let webkit = emitted.into_webkit(seen, network_front, opts.safari);
    stats.native_rules = webkit.rules() as u64;
    CompileOutput {
        webkit,
        runtime,
        stats,
    }
}

#[cfg(test)]
mod thread_budget_tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn nested_parallel_indices_respects_budget_and_matches_serial() {
        let peak = AtomicUsize::new(0);
        let result = parallel_indices(8, |outer| {
            let live = HELPERS.load(Ordering::Relaxed);
            peak.fetch_max(live, Ordering::Relaxed);
            parallel_indices(16, |inner| {
                let live_inner = HELPERS.load(Ordering::Relaxed);
                peak.fetch_max(live_inner, Ordering::Relaxed);
                outer * 100 + inner
            })
        });
        let expected: Vec<Vec<usize>> = (0..8)
            .map(|o| (0..16).map(|i| o * 100 + i).collect())
            .collect();
        assert_eq!(result, expected);
        assert!(peak.load(Ordering::Relaxed) <= helper_limit());
    }

    #[test]
    fn permits_always_release_on_panic() {
        // Exercise Permits directly + parallel_indices panic unwinding without
        // assuming no sibling cargo test is concurrently holding permits.
        let panicked = std::panic::catch_unwind(|| {
            parallel_indices(8, |i| {
                if i == 3 {
                    panic!("deliberate test panic");
                }
                i
            })
        });
        assert!(panicked.is_err());
        assert!(HELPERS.load(Ordering::Relaxed) <= helper_limit());
    }

    #[test]
    fn parallel_indices_capped_enforces_worker_ceiling() {
        for cap in [1, 2] {
            let (active, peak) = (AtomicUsize::new(0), AtomicUsize::new(0));
            let res = parallel_indices_capped(8, cap, |i| {
                peak.fetch_max(active.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
                std::thread::sleep(std::time::Duration::from_millis(5));
                active.fetch_sub(1, Ordering::SeqCst);
                i * 3
            });
            assert_eq!(res, (0..8).map(|i| i * 3).collect::<Vec<_>>());
            assert!(peak.load(Ordering::SeqCst) <= cap);
        }
    }
}
