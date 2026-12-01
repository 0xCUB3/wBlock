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
use crate::webkit::{SafariVersion, WebkitJson, WkRule};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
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
    /// `@@...$document`: cancels everything on the page.
    DocumentException = 14,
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
            serde_json::to_writer(&mut *out, domains).expect("domains serialize");
        }
    }

    fn write_json(&self, out: &mut Vec<u8>) {
        Self::write_json_parts(self.top, &self.domains, out);
    }
}

pub(super) fn write_top_url_array(domains: &[String], out: &mut Vec<u8>) {
    out.push(b'[');
    for (i, d) in domains.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        let url = regex::host_top_url(d).expect("ASCII domain");
        serde_json::to_writer(&mut *out, &url).expect("top URL serializes");
    }
    out.push(b']');
}

pub(crate) use network::{split_host, surviving, Context as NetworkContext};

/// Tiers in output order.
const TIERS: [Tier; 15] = [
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
    Tier::DocumentException,
];

impl Emitted {
    /// Room for `rules` network rules of roughly 500 bytes of JSON each, in
    /// one arena. The reserved bytes are not touched, so they cost nothing.
    fn with_capacity(rules: usize) -> Self {
        Self {
            arenas: vec![Vec::with_capacity(rules * 512)],
            entries: Vec::with_capacity(rules * 2),
            anchored: Vec::new(),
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
        };
        for part in parts {
            let base = out.arenas.len() as u32;
            let first = out.entries.len();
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

    pub(crate) fn push_rule(&mut self, tier: Tier, rule: &WkRule) {
        let arena = self.arena();
        let bytes = &mut self.arenas[arena];
        let start = bytes.len();
        serde_json::to_writer(&mut *bytes, rule).expect("WkRule serializes");
        let end = bytes.len();
        let ignore = rule.action == crate::webkit::WkAction::IgnorePreviousRules;
        self.entries.push(Entry {
            tier,
            arena: arena as u32,
            start,
            end,
            domain: None,
            shape: prune::Shape::of_trigger(ignore, &rule.trigger),
        });
    }

    /// Everything emitted, in tier order; within a tier, emission order.
    /// `seen` holds the rules that come before these; an ignore that cancels
    /// none of them or of the rules here before it is left out (`prune`).
    /// `network_front` goes after the hides and their exceptions and before
    /// every network tier: a hide exception applies to every load of its
    /// page, so nothing it can cancel may come before it but hides.
    fn into_webkit(mut self, seen: &mut prune::Seen, network_front: &WebkitJson) -> WebkitJson {
        let mut order = Vec::with_capacity(self.entries.len());
        let mut front_at = 0;
        for tier in TIERS {
            if tier == Tier::DenyallowBlock {
                front_at = order.len();
            }
            for (i, entry) in self.entries.iter_mut().enumerate().filter(|(_, e)| e.tier == tier) {
                if let Some(span) = entry.domain.as_deref().filter(|s| s.top) {
                    entry.shape.set_page(prune::Page::If(span.domains.iter().map(|d| prune::domain_host(d)).collect()));
                }
                if matches!(tier, Tier::GenericHide | Tier::SpecificHide) {
                    seen.add_hide(&entry.shape);
                } else if !entry.shape.ignore {
                    seen.add(&entry.shape);
                } else if !seen.overlaps(
                    &entry.shape,
                    matches!(tier, Tier::GenericHideException | Tier::ElemHideException | Tier::DocumentException),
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
        // Sized up front so the output is never copied to grow.
        let front = network_front.as_str();
        let front = &front[1..front.len() - 1];
        let size = order.iter().map(|&i| self.rendered_len(&self.entries[i]) + 1).sum::<usize>() + front.len() + 3;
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
            if let Some(&i) = order.get(n) {
                comma(&mut json);
                self.render(&self.entries[i], &mut json);
            }
        }
        json.push(b']');
        WebkitJson::from_bytes(json, order.len() + network_front.rules())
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
    if count == 0 {
        return Vec::new();
    }
    crate::cancel::check();

    let permits = Permits::take(count.saturating_sub(1));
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
    let mut panic_payload: Option<Box<dyn std::any::Any + Send>> = None;
    let done: Vec<(usize, R)> = std::thread::scope(|scope| {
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
                            let i = next.fetch_add(1, Ordering::Relaxed);
                            if i >= count {
                                break done;
                            }
                            done.push((i, body(i)));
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
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= count {
                    break;
                }
                local.push((i, body(i)));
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

    let mut slots: Vec<Option<R>> = (0..count).map(|_| None).collect();
    for (i, r) in done {
        slots[i] = Some(r);
    }
    slots.into_iter().map(|r| r.expect("every index ran")).collect()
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

/// Parses one list. Untrusted lists cannot inject `trusted-*` scriptlets.
pub fn parse_list(text: &str, list: u32, trusted: bool, stats: &mut Stats) -> Vec<Rule> {
    let mut rules = Vec::new();
    for (i, line) in text.lines().enumerate() {
        stats.lines += 1;
        let normalized = crate::normalize::adguard_to_ubo(line);
        let source = SourceRef {
            list,
            line: i as u32 + 1,
        };
        match crate::parse_line(&normalized, source) {
            ParsedLine::Ignored => {}
            ParsedLine::Unsupported { reason } | ParsedLine::Invalid { reason } => {
                stats.drop(&reason)
            }
            ParsedLine::Rule(Rule::Scriptlet(r))
                if !trusted && !r.exception && crate::parse::cosmetic::is_trusted_only(&r.name) =>
            {
                stats.drop("untrusted trusted-* scriptlet")
            }
            ParsedLine::Rule(rule) => {
                stats.rules += 1;
                rules.push(rule);
            }
        }
    }
    rules
}

pub fn compile(inputs: &[ListInput], opts: &CompileOptions) -> CompileOutput {
    let mut stats = Stats::default();
    let mut set = RuleSet::default();
    for (list, input) in inputs.iter().enumerate() {
        set.rules
            .extend(parse_list(input.text, list as u32, input.trusted, &mut stats));
    }
    compile_rules(set, opts, stats)
}

/// Compiles parsed rules. `stats` carries what parsing counted.
pub fn compile_rules(set: RuleSet, opts: &CompileOptions, stats: Stats) -> CompileOutput {
    let mut network = Vec::new();
    let mut others = Others::default();
    for rule in set.rules {
        match rule {
            Rule::Network(r) => network.push(*r),
            Rule::Cosmetic(r) => others.cosmetic.push(r),
            Rule::Scriptlet(r) => others.scriptlets.push(r),
        }
    }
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
    )
}

/// Compiles one blocker. Its network rules come in `units` groups: `unit(i)`
/// returns group `i` and is called once, from any thread. `ctx` covers every
/// network rule. Groups compile in parallel and are written in order, while
/// the cosmetic and scriptlet rules compile alongside them. `seen` holds the
/// rules the blocker places before these and gains these (`prune`), and
/// `network_front` is placed ahead of the network rules (`into_webkit`).
pub(crate) fn compile_blocker<U>(
    ctx: &network::Context,
    units: usize,
    unit: U,
    others: Others,
    opts: &CompileOptions,
    mut stats: Stats,
    seen: &mut prune::Seen,
    network_front: &WebkitJson,
) -> CompileOutput
where
    U: Fn(usize) -> Vec<NetworkRule> + Sync,
{
    let mut runtime = Vec::new();
    let mut tiered = Vec::new();
    let cosmetic: Vec<&CosmeticRule> = others.cosmetic.iter().collect();
    crate::cancel::check();
    let permits = Permits::take(1);
    let (mut emitted, network_stats, page_exceptions) = if permits.0 > 0 {
        let token = crate::cancel::current();
        let unit_ref = &unit;
        let outcome = std::thread::scope(|scope| {
            let worker = scope.spawn(move || {
                crate::cancel::with_token(token, || network::compile_units(ctx, units, unit_ref, opts.safari))
            });
            let cosmetic_result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                cosmetic::compile(&cosmetic, opts, &mut tiered, &mut runtime, &mut stats);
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
        let net = network::compile_units(ctx, units, &unit, opts.safari);
        crate::cancel::check();
        cosmetic::compile(&cosmetic, opts, &mut tiered, &mut runtime, &mut stats);
        net
    };
    crate::cancel::check();
    // Compiled, the cosmetic rules and hides are not held through the rest.
    drop(cosmetic);
    drop(others.cosmetic);
    stats.merge(&network_stats);
    for t in tiered {
        emitted.push_rule(t.tier, &t.rule);
    }
    runtime.extend(page_exceptions);
    for s in others.scriptlets {
        runtime.push(s.raw);
    }
    stats.runtime_rules = runtime.len() as u64;

    crate::cancel::check();
    let webkit = emitted.into_webkit(seen, network_front);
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
}
