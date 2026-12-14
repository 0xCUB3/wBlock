//! uBO network rules to WebKit rules.
//!
//! Blocks are dropped when a condition cannot be expressed, so they never
//! block more than uBO does. Exceptions drop the condition instead, which
//! may widen them within a site or URL, but never to every site and URL. Each rule's tier follows
//! `compile/mod.rs`; exceptions use ignore-previous-rules.

use super::regex::{apart, domain_top_url, host_top_url, split_negative_lookahead, url_filter};
use super::prune::{domain_host, if_page, unless_page, Page, Shape};
use super::{DomainSpan, Emitted, Entry, Stats, Tier};
use crate::ast::{
    DomainList, DomainMatcher, ExceptionScope, HostSet, NetworkAction, NetworkRule, Party, Pattern,
    PatternKind, ResourceTypes, SourceRef,
};
use crate::webkit::{SafariVersion, WkLoadContext, WkLoadType, WkResourceType};
use std::collections::hash_map::{Entry as MapEntry, RandomState};
use std::collections::HashMap;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicUsize, Ordering};

/// uBO's default for a rule without `$type`: every type except the main
/// document, popups and inline resources (static-net-filtering.js,
/// `typeNameToTypeValue`).
const DEFAULT_TYPES: ResourceTypes = ResourceTypes::all().difference(
    ResourceTypes::DOC
        .union(ResourceTypes::POPUP)
        .union(ResourceTypes::POPUNDER)
        .union(ResourceTypes::INLINE_SCRIPT)
        .union(ResourceTypes::INLINE_FONT),
);

/// Per-blocker cap on total domain bytes repeated across multi-rule expansions
/// (`$denyallow`, multi-target `$to=`, scoped `#767` companions).
const MAX_REPEATED_DOMAIN_BYTES: usize = 8 << 20;

/// What a blocker's network rules need from the whole set before any of them
/// compiles: the `$badfilter` rules that cancel identical filters and the
/// `$genericblock` page hosts.
#[derive(Default)]
pub(crate) struct Context {
    /// `$badfilter` rules keyed by their normalized shape -> cancelled `(typeless, typed)`.
    bad: HashMap<NetworkRule, (bool, ResourceTypes)>,
    /// "Just origin" `$badfilter` rules keyed by `(origin_shape, origin)` -> cancelled `(typeless, typed)`.
    bad_origins: HashMap<(NetworkRule, DomainMatcher), (bool, ResourceTypes)>,
    /// The pages of `$genericblock` exceptions (`genericblock_host`).
    generic_pages: HostSet,
    /// Repeated domain bytes emitted so far in this blocker.
    repeated_domain_bytes: AtomicUsize,
}

fn split_types(t: ResourceTypes) -> (bool, ResourceTypes) {
    match t {
        t if t.is_empty() => (true, t),
        t if t.contains(NETWORK_TYPES) => (true, t.difference(NETWORK_TYPES)),
        t => (false, t),
    }
}

fn merge_cancelled(slot: &mut (bool, ResourceTypes), add: (bool, ResourceTypes)) {
    slot.0 |= add.0;
    slot.1 |= add.1;
}

impl Context {
    pub(crate) fn add(&mut self, rule: &NetworkRule) {
        if let Some(host) = genericblock_host(rule) {
            self.generic_pages.insert(&host);
        }
        if rule.badfilter {
            let cancel = split_types(rule.types);
            merge_cancelled(self.bad.entry(shape(rule, false)).or_default(), cancel);
            if just_origin(rule) {
                let origin_shape = shape(rule, true);
                for origin in &rule.from.include {
                    merge_cancelled(
                        self.bad_origins
                            .entry((origin_shape.clone(), origin.clone()))
                            .or_default(),
                        cancel,
                    );
                }
            }
        }
    }

    /// Whether `add` retains anything from `rule`.
    pub(crate) fn holds(rule: &NetworkRule) -> bool {
        rule.badfilter || genericblock_host(rule).is_some()
    }

    /// Whether a `$genericblock` exception covers pages of `domain`.
    fn generic_page(&self, domain: &DomainMatcher) -> bool {
        let DomainMatcher::Hostname(host) = domain else {
            return !self.generic_pages.is_empty();
        };
        self.generic_pages.related(host)
    }

    /// Reserves `bytes` from the per-blocker repeated-domain budget.
    fn take_domain_budget(&self, bytes: usize) -> bool {
        if bytes == 0 {
            return true;
        }
        self.repeated_domain_bytes
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |cur| {
                let next = cur.saturating_add(bytes);
                (next <= MAX_REPEATED_DOMAIN_BYTES).then_some(next)
            })
            .is_ok()
    }

    pub(crate) fn merge(&mut self, other: Context) {
        self.generic_pages.merge(other.generic_pages);
        for (k, v) in other.bad {
            merge_cancelled(self.bad.entry(k).or_default(), v);
        }
        for (k, v) in other.bad_origins {
            merge_cancelled(self.bad_origins.entry(k).or_default(), v);
        }
    }
}

/// Estimates repeated domain bytes for a single expanding block rule.
fn repeated_domain_bytes(r: &NetworkRule) -> usize {
    if r.exception {
        return 0;
    }
    let copies = if !r.denyallow.is_empty() {
        r.denyallow.len().saturating_add(1)
    } else if r.to.exclude.is_empty() && r.pattern.is_match_all() && r.to.include.len() > 1 {
        r.to.include.len()
    } else if !r.from.skip.is_empty() && !r.from.include.is_empty() {
        2
    } else {
        return 0;
    };
    let domain_len = |m: &DomainMatcher| m.text().len().max(16);
    let inc: usize = r.from.include.iter().map(domain_len).sum();
    let exc: usize = r.from.exclude.iter().map(domain_len).sum();
    inc.max(exc).saturating_mul(copies)
}

/// The host of a `$genericblock` exception Safari can represent: one
/// ignore-previous-rules on that host's pages, between the generic and the
/// specific blocks.
fn genericblock_host(r: &NetworkRule) -> Option<String> {
    (r.exception && r.scope.contains(ExceptionScope::GENERICBLOCK) && r.types.is_empty()
        && r.negated_types.is_empty() && r.from.is_empty() && r.to.is_empty()
        && r.party == Party::Any && r.method.include.is_empty() && r.method.exclude.is_empty()
        && r.runtime_only_options.is_empty() && matches!(r.action, NetworkAction::Block))
        .then(|| host_only(&r.pattern)).flatten()
}

/// Compiles one network rule of a blocker whose `ctx` covers every rule.
/// A dropped rule records its reason in `stats`.
#[cfg(test)]
pub(crate) fn emit_rule(
    ctx: &Context,
    safari: SafariVersion,
    rule: NetworkRule,
    out: &mut Emitted,
    stats: &mut Stats,
) {
    for rule in surviving(ctx, rule) {
        if let Err(reason) = compile_rule(&rule, safari, ctx, out, None, false) {
            stats.drop(&reason);
        }
    }
}

/// uBO's network types: a filter with all of them is stored typeless.
const NETWORK_TYPES: ResourceTypes = ResourceTypes::SCRIPT
    .union(ResourceTypes::IMAGE)
    .union(ResourceTypes::CSS)
    .union(ResourceTypes::OBJECT)
    .union(ResourceTypes::XHR)
    .union(ResourceTypes::FRAME)
    .union(ResourceTypes::FONT)
    .union(ResourceTypes::MEDIA)
    .union(ResourceTypes::PING)
    .union(ResourceTypes::WEBSOCKET)
    .union(ResourceTypes::OTHER);

/// What `$badfilter` leaves of `rule`. uBO stores a filter as one entry per
/// type, a typeless one standing for every network type, and a
/// `*$domain=a|b` filter as one per page hostname; a badfilter removes the
/// entries identical to its own (static-net-filtering.js,
/// `compileToAtomicFilter` and `freeze`).
pub(crate) fn surviving(ctx: &Context, rule: NetworkRule) -> Vec<NetworkRule> {
    if rule.badfilter {
        return Vec::new();
    }
    if ctx.bad.is_empty() && ctx.bad_origins.is_empty() {
        return vec![rule];
    }
    let orig = split_types(rule.types);
    let network = if rule.types.is_empty() {
        ResourceTypes::empty()
    } else {
        NETWORK_TYPES
    };
    if !just_origin(&rule) {
        let Some(&(typeless, typed)) = ctx.bad.get(&shape(&rule, false)) else {
            return vec![rule];
        };
        let left = (orig.0 && !typeless, orig.1.difference(typed));
        if left == orig {
            return vec![rule];
        }
        if !left.0 && left.1.is_empty() {
            return Vec::new();
        }
        let mut r = rule;
        r.types = if left.0 { network.union(left.1) } else { left.1 };
        return vec![r];
    }
    if ctx.bad_origins.is_empty() {
        return vec![rule];
    }
    let key = shape(&rule, true);
    let mut changed = false;
    let mut groups: Vec<((bool, ResourceTypes), Vec<DomainMatcher>)> = Vec::new();
    for origin in &rule.from.include {
        let left = match ctx.bad_origins.get(&(key.clone(), origin.clone())) {
            Some(&(typeless, typed)) => (orig.0 && !typeless, orig.1.difference(typed)),
            None => orig,
        };
        if left != orig {
            changed = true;
        }
        if !left.0 && left.1.is_empty() {
            continue;
        }
        if let Some((_, list)) = groups.iter_mut().find(|(k, _)| *k == left) {
            list.push(origin.clone());
        } else {
            groups.push((left, vec![origin.clone()]));
        }
    }
    if !changed {
        return vec![rule];
    }
    groups
        .into_iter()
        .map(|((typeless, typed), include)| {
            let mut r = rule.clone();
            r.types = if typeless { network.union(typed) } else { typed };
            r.from.include = include;
            r
        })
        .collect()
}

/// uBO's "just origin" filter, `*$domain=a|b` with no other option, which it
/// stores once per page hostname.
fn just_origin(r: &NetworkRule) -> bool {
    r.pattern.is_match_all()
        && !r.from.include.is_empty()
        && r.from.exclude.is_empty()
        && !r.from.include.iter().any(|d| matches!(d, DomainMatcher::Regex(_)))
        && r.to.is_empty()
        && r.denyallow.is_empty()
        && r.method.include.is_empty()
        && r.method.exclude.is_empty()
        && r.runtime_only_options.is_empty()
        && r.negated_types.is_empty()
        && !r.important
        && !matches!(r.party, Party::StrictFirst | Party::StrictThird)
        && matches!(r.action, NetworkAction::Block)
}

/// What `$badfilter` compares of a rule: no provenance, flag or types, and
/// for a "just origin" filter (`by_origin`) no page hostnames.
fn shape(r: &NetworkRule, by_origin: bool) -> NetworkRule {
    let mut r = r.clone();
    r.source = SourceRef::default();
    r.raw.clear();
    r.badfilter = false;
    r.types = ResourceTypes::empty();
    if by_origin {
        r.from.include.clear();
    }
    r
}

/// `tier` overrides the tier the rule's own flags pick.
fn compile_rule(
    r: &NetworkRule,
    v: SafariVersion,
    ctx: &Context,
    out: &mut Emitted,
    tier: Option<Tier>,
    use_barrier: bool,
) -> Result<(), String> {
    match &r.action {
        NetworkAction::Block
        | NetworkAction::Redirect {
            rule_only: false, ..
        } => {}
        NetworkAction::Redirect {
            rule_only: true, ..
        } => {
            return Err("dnr:redirect-rule".into());
        }
        NetworkAction::RemoveParam(_) => return Err("dnr:removeparam".into()),
        NetworkAction::Csp(_) => return Err("dnr:csp".into()),
        NetworkAction::Permissions(_) => return Err("dnr:permissions".into()),
        NetworkAction::Other { option, .. } => return Err(format!("dnr:{option}")),
    }
    // An exception's `$top=` scopes it to top-level pages, matching WebKit's
    // `if-domain`/`if-top-url` semantics. Drop if combined with `$domain=`.
    if r.exception && !r.top.is_empty() {
        if !r.from.is_empty() {
            return Err("dnr:runtime-option".into());
        }
        let mut paged = r.clone();
        paged.from = r.top.clone();
        paged.top = DomainList::default();
        paged.runtime_only_options.retain(|o| !o.starts_with("top=") && o != "top");
        return compile_rule(&paged, v, ctx, out, tier, use_barrier);
    }
    // A dropped restriction on a catch-all exception can disable filtering
    // on every page. Preserve intentionally global exceptions (e.g. @@*$image).
    if r.exception && r.pattern.is_match_all() && r.from.include.is_empty()
        && (r.party == Party::StrictThird || !r.scope.is_empty() && r.party != Party::Any
            || !r.runtime_only_options.is_empty() || !r.method.include.is_empty() || !r.method.exclude.is_empty())
    {
        return Err("dnr:unscoped-exception".into());
    }
    if !r.scope.is_empty() {
        if !r.exception {
            return Err("dnr:scope-on-block".into());
        }
        // uBO stores the page options as types beside the request types, so
        // `@@...$elemhide,script` also allows the scripts it matches. The
        // page exception already covers `$document`'s own request.
        let types = r.types.difference(ResourceTypes::DOC);
        let page = compile_scope(r, v, out, use_barrier);
        if !types.is_empty() {
            let requests = NetworkRule { scope: ExceptionScope::empty(), types, ..r.clone() };
            compile_rule(&requests, v, ctx, out, tier, use_barrier)?;
        }
        return page;
    }
    let exception = r.exception;
    // `@@...$cname` only exempts a request from CNAME uncloaking; it never
    // allows one (static-net-filtering.js), so it has nothing to lift here.
    if exception && r.runtime_only_options.iter().any(|o| o == "cname") {
        return Err("dnr:cname-exception".into());
    }
    if r.runtime_only_options.iter().any(|o| o.starts_with("responseheader=")) {
        return Err("response header matching: Safari DNR does not support responseHeaders conditions".into());
    }
    if !exception && !r.runtime_only_options.is_empty() {
        return Err("dnr:runtime-option".into());
    }
    if !exception && (!r.method.include.is_empty() || !r.method.exclude.is_empty()) {
        return Err("dnr:method".into());
    }
    if !exception && tier.is_none() {
        let rep = repeated_domain_bytes(r);
        if rep > 0 && !ctx.take_domain_budget(rep) {
            return Err("dnr:domain-expansion".into());
        }
    }
    // #767 + EQVILKVN: a domain-scoped block with user-excluded subdomains/sites
    // compiles in DenyallowBlock/DenyallowException so its companion lifts ONLY
    // this block and never lifts another list's blocks on the excluded site.
    if !exception && tier.is_none() && !r.from.skip.is_empty() && !r.from.include.is_empty() {
        let mut block = r.clone();
        let skip = std::mem::take(&mut block.from.skip);
        block.important = false;
        let companion = NetworkRule {
            exception: true,
            important: false,
            denyallow: Vec::new(),
            from: DomainList {
                include: skip,
                ..Default::default()
            },
            ..block.clone()
        };
        let block_tier = block.denyallow.is_empty().then_some(Tier::DenyallowBlock);
        let allow_tier = if !block.denyallow.is_empty()
            && block.from.include.iter().any(|d| ctx.generic_page(d))
        {
            Tier::Exception
        } else {
            Tier::DenyallowException
        };
        let arena = out.arena();
        let mark = (out.arenas[arena].len(), out.entries.len());
        let result = compile_rule(&block, v, ctx, out, block_tier, use_barrier)
            .and_then(|()| compile_rule(&companion, v, ctx, out, Some(allow_tier), use_barrier));
        if result.is_err() {
            out.arenas[arena].truncate(mark.0);
            out.entries.truncate(mark.1);
            out.anchored.retain(|a| a.entry < mark.1);
        }
        return result;
    }
    if !exception && !r.denyallow.is_empty() {
        return compile_denyallow(r, v, ctx, out, use_barrier);
    }
    if !exception
        && tier.is_none()
        && r.pattern.kind == PatternKind::Regex
        && r.to.is_empty()
        && url_filter(&r.pattern).is_none()
    {
        if let Some((block_body, allow_body)) = split_negative_lookahead(&r.pattern.body) {
            return compile_negative_lookahead(r, block_body, allow_body, v, ctx, out, use_barrier);
        }
    }
    let party = party(r.party, exception)?;
    let urls = urls(r, exception)?;
    let conds = domain_conds(&r.from, v, exception)?;
    if exception && conds.iter().any(Option::is_none) && urls.iter().any(|u| u == ".*")
        && (!r.from.is_empty() || !r.to.is_empty() || !r.pattern.is_match_all())
    {
        return Err("dnr:unscoped-exception".into());
    }
    let types = effective_types(r);
    let host_only_rule = host_only(&r.pattern).is_some();
    let bare_host_default = r.types.is_empty() && r.negated_types.is_empty() && host_only_rule;

    let (ignore, default) = if exception {
        (true, if r.important { Tier::ImportantException } else { Tier::Exception })
    } else if r.important {
        (false, Tier::ImportantBlock)
    } else if r.from.include.is_empty() {
        (false, Tier::GenericBlock)
    } else {
        (false, Tier::Block)
    };
    let tier = tier.unwrap_or(default);
    // A bare block of a host covers narrower blocks whose pattern starts at
    // that host or a subdomain, provided it covers at least their resource types.
    let anchor = split_host(&r.pattern)
        .filter(|(_, rest)| !exception && r.to.is_empty() && rest.starts_with(['^', '/', ':', '?']))
        .map(|(host, _)| host);
    let unconstrained_base = host_only_rule && !r.match_case && conds.iter().all(Option::is_none);
    let unconstrained = unconstrained_base && party.is_none();
    let is_third_party = party == Some(WkLoadType::ThirdParty);
    let bare_third_party_base = unconstrained_base && is_third_party;

    if use_barrier {
        let has_doc = types.contains(ResourceTypes::DOC);
        let sub_types = types.difference(ResourceTypes::DOC);
        let covers_default = sub_types.contains(DEFAULT_TYPES);
        let mut emitted_any = false;

        // Phase 1: non-top-document part. Default/untyped rules omit
        // `resource-type` completely and rely on the single `TopDocBarrier`
        // rule to prevent top-level navigation blocking.
        if !sub_types.is_empty() {
            if covers_default {
                emitted_any = true;
                if !ignore {
                    out.used_barrier = true;
                }
                let bare_default = unconstrained;
                let bare_3p = bare_third_party_base;
                for url in &urls {
                    for cond in &conds {
                        if let Some(host) = &anchor {
                            out.anchored.push(Anchored {
                                entry: out.entries.len(),
                                host: host.as_str().into(),
                                bare_all: false,
                                bare_default,
                                bare_third_party: bare_3p,
                                is_third_party,
                                top_doc_phase: false,
                                needs_all_to_subsume: false,
                            });
                        }
                        emit(
                            out,
                            tier,
                            &Trigger {
                                url,
                                case_sensitive: r.match_case,
                                types: None,
                                load_type: party,
                                load_context: None,
                                cond: cond.as_ref(),
                            },
                            ignore,
                            v,
                        );
                    }
                }
            } else {
                let sub_triggers = type_triggers(sub_types, v);
                if !sub_triggers.is_empty() {
                    emitted_any = true;
                    for url in &urls {
                        for (t_slice, context) in sub_triggers.iter() {
                            for cond in &conds {
                                if let Some(host) = &anchor {
                                    out.anchored.push(Anchored {
                                        entry: out.entries.len(),
                                        host: host.as_str().into(),
                                        bare_all: false,
                                        bare_default: false,
                                        bare_third_party: false,
                                        is_third_party,
                                        top_doc_phase: false,
                                        needs_all_to_subsume: false,
                                    });
                                }
                                emit(
                                    out,
                                    tier,
                                    &Trigger {
                                        url,
                                        case_sensitive: r.match_case,
                                        types: Some(t_slice),
                                        load_type: party,
                                        load_context: context,
                                        cond: cond.as_ref(),
                                    },
                                    ignore,
                                    v,
                                );
                            }
                        }
                    }
                }
            }
        }

        // Phase 3: explicit `$document` / `$all` top-document rules sit after
        // the barrier so they still block top-level navigation.
        if has_doc {
            emitted_any = true;
            let top_tier = tier.top_doc();
            let (doc_types, doc_context): (&[WkResourceType], Option<WkLoadContext>) =
                if v.at_least(26, 0) {
                    (&[WkResourceType::TopDocument], None)
                } else {
                    (&[WkResourceType::Document], Some(WkLoadContext::TopFrame))
                };
            for url in &urls {
                for cond in &conds {
                    if let Some(host) = &anchor {
                        out.anchored.push(Anchored {
                            entry: out.entries.len(),
                            host: host.as_str().into(),
                            bare_all: unconstrained,
                            bare_default: false,
                            bare_third_party: bare_third_party_base,
                            is_third_party,
                            top_doc_phase: true,
                            needs_all_to_subsume: true,
                        });
                    }
                    emit(
                        out,
                        top_tier,
                        &Trigger {
                            url,
                            case_sensitive: r.match_case,
                            types: Some(doc_types),
                            load_type: party,
                            load_context: doc_context,
                            cond: cond.as_ref(),
                        },
                        ignore,
                        v,
                    );
                }
            }
        }

        if !emitted_any {
            return if exception {
                Ok(())
            } else {
                Err(type_drop_reason(types, v))
            };
        }
        return Ok(());
    }

    // Non-barrier path (slots carrying `css-display-none`, Safari < 15, or tiny rule sets):
    // untyped `||host^` rules never target top-level `document` navigation (#1234),
    // while still blocking child-frame documents on Safari 15+.
    let triggers = type_triggers(types, v);
    if triggers.is_empty() {
        // An exception without a type WebKit can match cancels nothing.
        return if exception {
            Ok(())
        } else {
            Err(type_drop_reason(types, v))
        };
    }
    let bare_all = unconstrained && types.contains(ResourceTypes::DOC | NETWORK_TYPES);
    let bare_default = bare_host_default && unconstrained;
    let bare_3p = bare_third_party_base && types.contains(DEFAULT_TYPES);
    for url in &urls {
        for (t_slice, context) in triggers.iter() {
            let needs_all_to_subsume = t_slice.contains(&WkResourceType::Document)
                || t_slice.contains(&WkResourceType::TopDocument)
                || (!v.at_least(26, 0) && t_slice.contains(&WkResourceType::ChildDocument));
            for cond in &conds {
                if let Some(host) = &anchor {
                    out.anchored.push(Anchored {
                        entry: out.entries.len(),
                        host: host.as_str().into(),
                        bare_all,
                        bare_default,
                        bare_third_party: bare_3p && !needs_all_to_subsume,
                        is_third_party,
                        top_doc_phase: false,
                        needs_all_to_subsume,
                    });
                }
                emit(
                    out,
                    tier,
                    &Trigger {
                        url,
                        case_sensitive: r.match_case,
                        types: (!t_slice.is_empty()).then_some(t_slice),
                        load_type: party,
                        load_context: context,
                        cond: cond.as_ref(),
                    },
                    ignore,
                    v,
                );
            }
        }
    }
    Ok(())
}

/// uBO blocks what the rule matches except requests to the `$denyallow`
/// hosts. For a match-all rule scoped to pages that is the block plus one
/// exception per allowed host under the same options. The block and its
/// exclusions go ahead of every other block, and an important block's ahead
/// of every other important block: an exclusion there lifts this block and
/// no other, and it cannot follow the block without lifting those between.
/// A `$genericblock` exception would then lift the block on its pages, which
/// uBO's does not for a rule naming pages, so on such pages the block stays
/// in the ordinary tiers, where its exclusions also lift other rules' blocks
/// of those hosts (under-blocking). With a pattern the exclusions would lift
/// more, so only match-all rules expand.
fn compile_denyallow(
    r: &NetworkRule,
    v: SafariVersion,
    ctx: &Context,
    out: &mut Emitted,
    use_barrier: bool,
) -> Result<(), String> {
    if !r.pattern.is_match_all() || r.from.include.is_empty() {
        return Err("dnr:denyallow".into());
    }
    let (block_tier, allow_tier) = if r.from.include.iter().any(|d| ctx.generic_page(d)) {
        (Tier::Block, Tier::Exception)
    } else {
        (Tier::DenyallowBlock, Tier::DenyallowException)
    };
    let block = NetworkRule {
        denyallow: Vec::new(),
        ..r.clone()
    };
    let arena = out.arena();
    let mark = (out.arenas[arena].len(), out.entries.len());
    let result = compile_rule(&block, v, ctx, out, Some(block_tier), use_barrier).and_then(|()| {
        r.denyallow.iter().try_for_each(|host| {
            let allow = NetworkRule {
                exception: true,
                important: false,
                pattern: Pattern {
                    kind: PatternKind::Hostname,
                    body: format!("{host}^"),
                    right_anchored: false,
                },
                ..block.clone()
            };
            compile_rule(&allow, v, ctx, out, Some(allow_tier), use_barrier)
        })
    });
    if result.is_err() {
        // The block was emitted before a failing exception: drop it too.
        out.arenas[arena].truncate(mark.0);
        out.entries.truncate(mark.1);
        out.anchored.retain(|a| a.entry < mark.1);
    }
    result
}

/// Splits a block regex `prefix(?!exclude)suffix` that WebKit cannot express
/// directly into a block (`prefix + suffix`) and an exception (`prefix +
/// (?:exclude)`) under the same options. Placed in the denyallow tiers so the
/// exception lifts only this block rather than ordinary blocks after it.
fn compile_negative_lookahead(
    r: &NetworkRule,
    block_body: String,
    allow_body: String,
    v: SafariVersion,
    ctx: &Context,
    out: &mut Emitted,
    use_barrier: bool,
) -> Result<(), String> {
    let block = NetworkRule {
        pattern: Pattern {
            kind: PatternKind::Regex,
            body: block_body,
            right_anchored: false,
        },
        ..r.clone()
    };
    let allow = NetworkRule {
        exception: true,
        important: false,
        pattern: Pattern {
            kind: PatternKind::Regex,
            body: allow_body,
            right_anchored: false,
        },
        ..r.clone()
    };
    // Both halves must translate; letting `allow` fall back to `.*` would
    // cancel the block everywhere.
    if url_filter(&block.pattern).is_none() || url_filter(&allow.pattern).is_none() {
        return Err("dnr:url-filter".into());
    }
    let (block_tier, allow_tier) = if r.from.include.iter().any(|d| ctx.generic_page(d)) {
        (Tier::Block, Tier::Exception)
    } else {
        (Tier::DenyallowBlock, Tier::DenyallowException)
    };
    let arena = out.arena();
    let mark = (out.arenas[arena].len(), out.entries.len());
    let result = compile_rule(&block, v, ctx, out, Some(block_tier), use_barrier)
        .and_then(|()| compile_rule(&allow, v, ctx, out, Some(allow_tier), use_barrier));
    if result.is_err() {
        out.arenas[arena].truncate(mark.0);
        out.entries.truncate(mark.1);
        out.anchored.retain(|a| a.entry < mark.1);
    }
    result
}

/// `@@...$document`, `$generichide`, `$elemhide`, `$specifichide`: one
/// ignore-previous-rules over every type, conditioned on the page URL.
/// `$specifichide` is widened to `$elemhide`, which also cancels generic
/// hides.
fn compile_scope(
    r: &NetworkRule,
    v: SafariVersion,
    out: &mut Emitted,
    use_barrier: bool,
) -> Result<(), String> {
    let generic = r.scope.contains(ExceptionScope::GENERICBLOCK);
    if let Some(host) = genericblock_host(r).filter(|_| generic) {
        let cond = Cond::IfDomain(vec![format!("*{host}")]);
        if use_barrier {
            // Cosmetic-free barrier blocker: omitting `resource-type` saves bytes
            // and covers subframes without touching hides, while the post-barrier
            // tier lifts matching generic `$document` blocks.
            emit(
                out,
                Tier::GenericBlockException,
                &Trigger {
                    url: ".*",
                    case_sensitive: false,
                    types: None,
                    load_type: None,
                    load_context: None,
                    cond: Some(&cond),
                },
                true,
                v,
            );
            let (doc_types, doc_context): (&[WkResourceType], Option<WkLoadContext>) =
                if v.at_least(26, 0) {
                    (&[WkResourceType::TopDocument], None)
                } else {
                    (&[WkResourceType::Document], Some(WkLoadContext::TopFrame))
                };
            emit(
                out,
                Tier::TopDocGenericBlockException,
                &Trigger {
                    url: ".*",
                    case_sensitive: false,
                    types: Some(doc_types),
                    load_type: None,
                    load_context: doc_context,
                    cond: Some(&cond),
                },
                true,
                v,
            );
        } else {
            for (types, context) in type_triggers(DEFAULT_TYPES.difference(ResourceTypes::FRAME), v).iter() {
                emit(
                    out,
                    Tier::GenericBlockException,
                    &Trigger {
                        url: ".*",
                        case_sensitive: false,
                        types: Some(types),
                        load_type: None,
                        load_context: context,
                        cond: Some(&cond),
                    },
                    true,
                    v,
                );
            }
        }
    }
    let remaining = r.scope.difference(ExceptionScope::GENERICBLOCK);
    let tier = if remaining.contains(ExceptionScope::DOC) {
        Tier::DocumentException
    } else if remaining.intersects(ExceptionScope::EHIDE | ExceptionScope::SHIDE) {
        Tier::ElemHideException
    } else if remaining.contains(ExceptionScope::GHIDE) {
        Tier::GenericHideException
    } else {
        return if generic && genericblock_host(r).is_some() { Ok(()) } else {
            Err("genericblock: only unconstrained hostname page exceptions can be represented without canceling cosmetics".into())
        };
    };
    // The pattern's host part, `||host^` or a `||label.` prefix, if that is
    // all it has. Excluded page domains are dropped, which widens the
    // exception as `domain_conds` does.
    let host = (r.pattern.kind == PatternKind::Hostname && !r.pattern.right_anchored)
        .then(|| r.pattern.body.strip_suffix('^').unwrap_or(&r.pattern.body).to_ascii_lowercase())
        .filter(|h| !h.is_empty() && h.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.'));
    let hostnames: Option<Vec<&str>> = r.from.include.iter()
        .map(|d| match d { DomainMatcher::Hostname(h) => Some(h.as_str()), _ => None })
        .collect();
    let conds = match (host, hostnames) {
        _ if r.pattern.is_match_all() => domain_conds(&r.from, v, true)?,
        _ if !r.from.skip.is_empty() => return Err("dnr:domain".into()),
        _ if r.from.include.is_empty() => vec![page_cond(&r.pattern, v)],
        (Some(host), Some(hostnames)) => {
            let domains: Vec<_> = hostnames
                .into_iter()
                .filter_map(|d| {
                    if crate::host_labels(d).any(|s| s == host || host.ends_with('.') && s.starts_with(&host)) {
                        Some(format!("*{d}"))
                    } else {
                        crate::host_labels(&host).skip(1).any(|s| s == d).then(|| format!("*{host}"))
                    }
                })
                .collect();
            if domains.is_empty() {
                return Ok(());
            }
            vec![Some(Cond::IfDomain(domains))]
        }
        // A path pattern with page domains: either alone would hand the
        // exception to far more pages, such as every google.* page for
        // EasyList's `@@http://adsense.google.$document,domain=google.*`.
        _ => return Err("dnr:scope-domain-intersection".into()),
    };
    if !r.to.include.is_empty() && conds.iter().any(Option::is_none) {
        return Err("dnr:to".into());
    }
    if conds.iter().any(Option::is_none) && (!r.pattern.is_match_all() || !r.from.is_empty() || !r.to.is_empty()) {
        return Err("dnr:unscoped-exception".into());
    }
    // Every load of the page, not only its document: WebKit applies a hide
    // that matches any load to the page (a script or image load would bring
    // generic hides back). Hide exceptions come before every network rule
    // (`into_webkit`), so they cancel nothing but hides.
    for cond in conds {
        emit(
            out,
            tier,
            &Trigger {
                url: ".*",
                case_sensitive: false,
                types: None,
                load_type: None,
                load_context: None,
                cond: cond.as_ref(),
            },
            true,
            v,
        );
    }
    Ok(())
}

/// The page condition of a scope exception: a host-only pattern becomes
/// if-domain, anything else if-top-url. `None` means no condition, which
/// widens the exception.
fn page_cond(p: &Pattern, v: SafariVersion) -> Option<Cond> {
    if p.is_match_all() {
        return None;
    }
    if let Some(host) = host_only(p) {
        return Some(Cond::IfDomain(vec![format!("*{host}")]));
    }
    if !v.at_least(15, 0) {
        return None;
    }
    Some(Cond::IfTopUrl(url_filter(p)?))
}

/// The lowercase hostname of a `||host^` pattern with nothing after the host.
fn host_only(p: &Pattern) -> Option<String> {
    split_host(p)
        .filter(|(_, rest)| !p.right_anchored && (rest.is_empty() || *rest == "^"))
        .map(|(host, _)| host)
}

/// The lowercase hostname a `||host...` pattern starts with, and the rest of
/// its body.
pub(crate) fn split_host(p: &Pattern) -> Option<(String, &str)> {
    if p.kind != PatternKind::Hostname {
        return None;
    }
    let end = p
        .body
        .find(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '.'))
        .unwrap_or(p.body.len());
    let (host, rest) = p.body.split_at(end);
    // A body cut at `*` (`||google.*^`) leaves a trailing dot: not a host.
    (!host.is_empty() && !host.ends_with('.')).then(|| (host.to_ascii_lowercase(), rest))
}

/// A block whose pattern starts at `host`, then a separator.
#[derive(Debug)]
pub(super) struct Anchored {
    pub(super) entry: usize,
    host: Box<str>,
    /// Unconstrained `||host^$all` (or Phase 3 `$document`) block.
    bare_all: bool,
    /// Unconstrained untyped `||host^` block covering default non-top-document types.
    bare_default: bool,
    /// Unconstrained `||host^$3p` block covering third-party default types.
    bare_third_party: bool,
    /// True when this rule itself is `$3p` (eligible to be subsumed by `bare_third_party`).
    is_third_party: bool,
    /// True for Phase 3 (`TopDoc*`) entries; kept disjoint from Phase 1 subsumption.
    top_doc_phase: bool,
    /// Requires `bare_all` (not just `bare_default`) to be safely subsumed.
    needs_all_to_subsume: bool,
}

/// Drops the blocks a bare block of the same host or a parent covers. That
/// block matches every request they match, and it sits in the same tier or a
/// later one, so every exception that cancels it cancels them too. Blocks of
/// one tier are interchangeable: no exception sits between them.
fn drop_subsumed(entries: &[Entry], anchored: &[Anchored], keep: &mut [bool]) {
    let mut bare_all: HashMap<&str, Tier> = HashMap::new();
    let mut bare_default: HashMap<&str, Tier> = HashMap::new();
    let mut bare_3p: HashMap<&str, Tier> = HashMap::new();
    let mut bare_top_doc: HashMap<&str, Tier> = HashMap::new();
    let mut bare_top_doc_3p: HashMap<&str, Tier> = HashMap::new();
    for a in anchored {
        let tier = entries[a.entry].tier;
        if a.top_doc_phase {
            if a.bare_all {
                bare_top_doc.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
            } else if a.bare_third_party {
                bare_top_doc_3p.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
            }
        } else if a.bare_all {
            bare_all.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
            bare_default.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
        } else if a.bare_default {
            bare_default.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
        } else if a.bare_third_party {
            bare_3p.entry(&a.host).and_modify(|t| *t = (*t).max(tier)).or_insert(tier);
        }
    }
    for a in anchored {
        let tier = entries[a.entry].tier;
        let covered = crate::host_labels(&a.host).any(|h| {
            if a.top_doc_phase {
                let by_all = {
                    let self_same = h == &*a.host && a.bare_all;
                    bare_top_doc.get(h).is_some_and(|&t| t > tier || (t == tier && !self_same))
                };
                if by_all {
                    return true;
                }
                if a.is_third_party {
                    let self_same = h == &*a.host && a.bare_third_party;
                    return bare_top_doc_3p.get(h).is_some_and(|&t| t > tier || (t == tier && !self_same));
                }
                return false;
            }
            let map = if a.needs_all_to_subsume { &bare_all } else { &bare_default };
            let self_same = h == &*a.host && (a.bare_all || (!a.needs_all_to_subsume && a.bare_default && !bare_all.get(h).is_some_and(|&t| t >= tier)));
            if map.get(h).is_some_and(|&t| t > tier || (t == tier && !self_same)) {
                return true;
            }
            if a.is_third_party && !a.needs_all_to_subsume {
                let self_same_3p = h == &*a.host && a.bare_third_party;
                return bare_3p.get(h).is_some_and(|&t| t > tier || (t == tier && !self_same_3p));
            }
            false
        });
        if covered {
            keep[a.entry] = false;
        }
    }
}

fn party(p: Party, exception: bool) -> Result<Option<WkLoadType>, String> {
    Ok(match p {
        Party::Any => None,
        Party::First => Some(WkLoadType::FirstParty),
        Party::Third => Some(WkLoadType::ThirdParty),
        // An exception may take a wider party, a block cannot. Same hostname
        // is within first-party; a different hostname can be first- or
        // third-party, so `$strict3p` takes no load-type.
        Party::StrictFirst if exception => Some(WkLoadType::FirstParty),
        Party::StrictThird if exception => None,
        Party::StrictFirst | Party::StrictThird => return Err("dnr:strict-party".into()),
    })
}

/// The url-filters for a rule. `$to=` with a match-all pattern becomes one
/// filter per target hostname. Other `$to=` uses are dropped for blocks and
/// ignored for exceptions.
fn urls(r: &NetworkRule, exception: bool) -> Result<Vec<String>, String> {
    Ok(filters(r, exception)?.into_iter().map(apart).collect())
}

fn filters(r: &NetworkRule, exception: bool) -> Result<Vec<String>, String> {
    let pattern = match url_filter(&r.pattern) {
        Some(u) => u,
        None if exception && !r.from.include.is_empty() => vec![".*".into()],
        None => return Err("dnr:url-filter".into()),
    };
    if r.to.is_empty() {
        return Ok(pattern);
    }
    let fold = if exception {
        pattern == [".*"] && !r.to.include.is_empty()
    } else {
        r.to.exclude.is_empty() && r.pattern.is_match_all()
    };
    let folded = fold
        .then(|| {
            r.to.include
                .iter()
                .map(|m| match m {
                    DomainMatcher::Hostname(h) => url_filter(&Pattern {
                        kind: PatternKind::Hostname,
                        body: format!("{h}^"),
                        ..Default::default()
                    }),
                    _ if exception => domain_top_url(m),
                    _ => None,
                })
                .collect::<Option<Vec<_>>>()
        })
        .flatten();
    match folded {
        Some(urls) => Ok(urls.concat()),
        None if exception && !fold => Ok(pattern),
        None => Err("dnr:to".into()),
    }
}

/// One condition per trigger. Each alternative is a separate trigger, which
/// makes a mixed include list (hostnames and entities) a union. `None` means
/// no condition. For an exception, anything inexpressible is removed.
fn domain_conds(
    list: &DomainList,
    v: SafariVersion,
    exception: bool,
) -> Result<Vec<Option<Cond>>, String> {
    let top = v.at_least(15, 0);
    let split = |items: &[DomainMatcher]| {
        let (mut hosts, mut tops, mut all) = (Vec::new(), Vec::new(), true);
        for m in items {
            match m {
                DomainMatcher::Hostname(h) => hosts.push(format!("*{h}")),
                _ => match domain_top_url(m) {
                    Some(u) if top => tops.extend(u),
                    _ => all = false,
                },
            }
        }
        (hosts, tops, all)
    };
    let (skip_hosts, skip_tops, skip_ok) = split(&list.skip);
    if !skip_ok || (!list.skip.is_empty() && !list.include.is_empty()) {
        return Err("dnr:domain".into());
    }
    let (mut inc_hosts, mut inc_tops, inc_ok) = split(&list.include);
    if !inc_ok {
        // Dropping an include item would narrow the exception, so the
        // exception takes no domain condition at all.
        return if exception {
            Ok(vec![None])
        } else {
            Err("dnr:domain".into())
        };
    }
    if !inc_hosts.is_empty() || !inc_tops.is_empty() {
        if !list.exclude.is_empty() && !exception {
            return Err("dnr:domain".into());
        }
        super::cosmetic::dedup_star_domains(&mut inc_hosts);
        if !inc_tops.is_empty() {
            inc_tops.sort_unstable();
            inc_tops.dedup();
        }
        // On Safari 15+, ASCII hostnames and entities both compile to `if-top-url`,
        // so mixed include lists fold into one single trigger.
        if !inc_hosts.is_empty() && !inc_tops.is_empty() && top {
            if let Some(mut urls) = inc_hosts.iter().map(|d| host_top_url(d)).collect::<Option<Vec<String>>>() {
                urls.extend(inc_tops);
                return Ok(vec![Some(Cond::IfTopUrl(urls))]);
            }
        }
        let mut alts = Vec::new();
        if !inc_hosts.is_empty() {
            alts.push(Some(Cond::IfDomain(inc_hosts)));
        }
        if !inc_tops.is_empty() {
            alts.push(Some(Cond::IfTopUrl(inc_tops)));
        }
        return Ok(alts);
    }
    let (mut exc_hosts, mut exc_tops, exc_ok) = split(&list.exclude);
    if !exc_ok && !exception {
        return Err("dnr:domain".into());
    }
    let strict_skip = !skip_tops.is_empty();
    let (own_hosts, own_tops) = (exc_hosts.len(), exc_tops.len());
    for host in skip_hosts {
        if !exc_hosts[..own_hosts].contains(&host) {
            exc_hosts.push(host);
        }
    }
    for url in skip_tops {
        if !exc_tops[..own_tops].contains(&url) {
            exc_tops.push(url);
        }
    }
    super::cosmetic::dedup_star_domains(&mut exc_hosts);
    if !exc_tops.is_empty() {
        exc_tops.sort_unstable();
        exc_tops.dedup();
    }
    Ok(match (exc_hosts.is_empty(), exc_tops.is_empty()) {
        (true, true) => vec![None],
        (false, true) => vec![Some(Cond::UnlessDomain(exc_hosts))],
        (true, false) => vec![Some(Cond::UnlessTopUrl(exc_tops))],
        // From Safari 15 hostnames and entities are both top-URL regexes, one
        // condition. Only mixed excludes build the host regexes.
        (false, false) => match exc_hosts.iter().map(|d| host_top_url(d)).collect::<Option<Vec<String>>>() {
            Some(mut urls) if top => {
                urls.extend(exc_tops);
                vec![Some(Cond::UnlessTopUrl(urls))]
            }
            // WebKit allows one domain condition per trigger; never drop a user `skip`.
            _ if exception && !strict_skip => vec![Some(Cond::UnlessDomain(exc_hosts))],
            _ => return Err("dnr:domain".into()),
        },
    })
}

/// A domain condition for one WebKit trigger. Only one is allowed per trigger.
#[derive(Debug, Clone)]
enum Cond {
    IfDomain(Vec<String>),
    UnlessDomain(Vec<String>),
    IfTopUrl(Vec<String>),
    UnlessTopUrl(Vec<String>),
}

/// One WebKit trigger, borrowed from the rule it came from.
struct Trigger<'a> {
    url: &'a str,
    case_sensitive: bool,
    types: Option<&'a [WkResourceType]>,
    load_type: Option<WkLoadType>,
    load_context: Option<WkLoadContext>,
    cond: Option<&'a Cond>,
}

/// Writes `{"trigger":{...},"action":{...}}` for `t`, with the keys in the
/// field order `WkTrigger` serializes, so the output matches `WkRule`'s.
/// `ignore` picks `ignore-previous-rules` over `block`.
fn emit(out: &mut Emitted, tier: Tier, t: &Trigger, ignore: bool, v: SafariVersion) {
    let arena = out.arena();
    let bytes = &mut out.arenas[arena];
    let start = bytes.len();
    bytes.extend_from_slice(b"{\"trigger\":{\"url-filter\":");
    crate::webkit::write_json_str(bytes, t.url);
    if t.case_sensitive {
        bytes.extend_from_slice(b",\"url-filter-is-case-sensitive\":true");
    }
    if let Some(types) = t.types {
        bytes.extend_from_slice(b",\"resource-type\":[");
        for (i, ty) in types.iter().enumerate() {
            if i > 0 {
                bytes.push(b',');
            }
            bytes.extend_from_slice(ty.json_bytes());
        }
        bytes.push(b']');
    }
    if let Some(party) = t.load_type {
        bytes.extend_from_slice(b",\"load-type\":[");
        bytes.extend_from_slice(party.json_bytes());
        bytes.push(b']');
    }
    if let Some(context) = t.load_context {
        bytes.extend_from_slice(b",\"load-context\":[");
        bytes.extend_from_slice(context.json_bytes());
        bytes.push(b']');
    }
    let head = bytes.len();
    let mut domain = None;
    if let Some(cond) = t.cond {
        // From Safari 15 a domain list is written as anchored if-top-url
        // regexes (`regex::host_top_url`), which compile faster.
        let top = |list: &[String]| v.at_least(15, 0) && list.iter().all(|d| d.is_ascii());
        match cond {
            Cond::IfDomain(list) => {
                let is_top = top(list);
                DomainSpan::write_json_parts(is_top, list, bytes);
                domain = Some(Box::new(DomainSpan {
                    head,
                    tail: bytes.len(),
                    domains: list.clone(),
                    top: is_top,
                    dirty: false,
                    cached_json: Vec::new(),
                }));
            }
            Cond::UnlessDomain(list) if top(list) => {
                bytes.extend_from_slice(b",\"unless-top-url\":");
                super::write_top_url_array(list, bytes);
            }
            Cond::UnlessDomain(list) => {
                bytes.extend_from_slice(b",\"unless-domain\":");
                super::write_json_str_array(list, bytes);
            }
            Cond::IfTopUrl(list) => {
                bytes.extend_from_slice(b",\"if-top-url\":");
                super::write_json_str_array(list, bytes);
            }
            Cond::UnlessTopUrl(list) => {
                bytes.extend_from_slice(b",\"unless-top-url\":");
                super::write_json_str_array(list, bytes);
            }
        }
    }
    bytes.extend_from_slice(b"},\"action\":");
    bytes.extend_from_slice(if ignore {
        b"{\"type\":\"ignore-previous-rules\"}"
    } else {
        b"{\"type\":\"block\"}"
    });
    bytes.push(b'}');
    let end = bytes.len();
    let page = match t.cond {
        // `into_webkit` reads the domains of `domain`, which merges can grow.
        None | Some(Cond::IfDomain(_)) => Page::Any,
        Some(Cond::UnlessDomain(list)) => Page::Unless(list.iter().map(|d| domain_host(d)).collect()),
        Some(Cond::IfTopUrl(list)) => if_page(list.iter().map(String::as_str)),
        Some(Cond::UnlessTopUrl(list)) => unless_page(list.iter().map(String::as_str)),
    };
    let context = t.load_context.as_ref().map(std::slice::from_ref);
    let load = t.load_type.as_ref().map(std::slice::from_ref);
    out.entries.push(Entry {
        tier,
        arena: arena as u32,
        start,
        end,
        domain,
        shape: Shape::new(ignore, t.url, t.types, load, context, page),
    });
}

/// uBO's types for a rule. Negated types are removed from the positive set,
/// or from the default set if none is given.
fn effective_types(r: &NetworkRule) -> ResourceTypes {
    let base = if r.types.is_empty() {
        DEFAULT_TYPES
    } else {
        r.types
    };
    base.difference(r.negated_types)
}

/// Stack-allocated trigger list (at most 2 entries: plain types + optional context trigger).
struct TypeTriggers {
    items: [([WkResourceType; 13], u8, Option<WkLoadContext>); 2],
    len: u8,
}

impl TypeTriggers {
    fn is_empty(&self) -> bool {
        self.len == 0
    }

    fn iter(&self) -> impl Iterator<Item = (&[WkResourceType], Option<WkLoadContext>)> {
        (0..self.len as usize).map(|i| {
            let (ref buf, count, ctx) = self.items[i];
            (&buf[..count as usize], ctx)
        })
    }
}

/// A WebKit resource-type list and the load-context it needs. A trigger with
/// a context cannot share resource types with one without: `load-context`
/// applies to the whole trigger, and `child-frame` also matches subresources
/// inside child frames.
fn type_triggers(types: ResourceTypes, v: SafariVersion) -> TypeTriggers {
    let modern = v.at_least(15, 0);
    let safari26 = v.at_least(26, 0);
    let mut plain = [WkResourceType::Document; 13];
    let mut plen = 0u8;
    let mut push = |t: WkResourceType| {
        if !plain[..plen as usize].contains(&t) {
            plain[plen as usize] = t;
            plen += 1;
        }
    };
    let (doc, frame) = (
        types.contains(ResourceTypes::DOC),
        types.contains(ResourceTypes::FRAME),
    );
    let mut extra: Option<(WkResourceType, WkLoadContext)> = None;
    if modern {
        if doc && frame {
            push(WkResourceType::Document);
        } else if doc {
            if safari26 {
                push(WkResourceType::TopDocument);
            } else {
                extra = Some((WkResourceType::Document, WkLoadContext::TopFrame));
            }
        } else if frame {
            if safari26 {
                push(WkResourceType::ChildDocument);
            } else {
                extra = Some((WkResourceType::Document, WkLoadContext::ChildFrame));
            }
        }
    }
    if types.contains(ResourceTypes::IMAGE) {
        push(WkResourceType::Image);
    }
    if types.contains(ResourceTypes::CSS) {
        push(WkResourceType::StyleSheet);
    }
    if types.contains(ResourceTypes::SCRIPT) {
        push(WkResourceType::Script);
    }
    if types.contains(ResourceTypes::FONT) {
        push(WkResourceType::Font);
    }
    // WebKit's `raw` expands to {fetch, websocket, other, ping} (ResourceLoadInfo.cpp),
    // saving 29 bytes per trigger whenever all four are present.
    let all_raw = v.at_least(14, 0)
        && types.contains(ResourceTypes::PING | ResourceTypes::XHR | ResourceTypes::WEBSOCKET)
        && types.intersects(ResourceTypes::OTHER | ResourceTypes::OBJECT);
    if all_raw {
        push(WkResourceType::Raw);
    }
    if types.contains(ResourceTypes::MEDIA) {
        push(WkResourceType::Media);
    }
    if !all_raw {
        if types.contains(ResourceTypes::PING) && v.at_least(14, 0) {
            push(WkResourceType::Ping);
        }
        if types.contains(ResourceTypes::XHR) {
            push(if modern { WkResourceType::Fetch } else { WkResourceType::Raw });
        }
        if types.contains(ResourceTypes::WEBSOCKET) {
            push(if modern { WkResourceType::Websocket } else { WkResourceType::Raw });
        }
        if types.intersects(ResourceTypes::OTHER | ResourceTypes::OBJECT) {
            push(if modern { WkResourceType::Other } else { WkResourceType::Raw });
        }
    }
    if !modern {
        // Preserve enum order when legacy Safari collapses XHR/Other/Websocket to Raw.
        plain[..plen as usize].sort_unstable();
    }
    let mut items = [([WkResourceType::Document; 13], 0u8, None); 2];
    let mut len = 0u8;
    if plen > 0 {
        items[len as usize] = (plain, plen, None);
        len += 1;
    }
    if let Some((t, ctx)) = extra {
        let mut buf = [WkResourceType::Document; 13];
        buf[0] = t;
        items[len as usize] = (buf, 1, Some(ctx));
        len += 1;
    }
    TypeTriggers { items, len }
}

fn type_drop_reason(types: ResourceTypes, v: SafariVersion) -> String {
    if types.contains(ResourceTypes::POPUNDER) {
        "popup: popunder-only enforcement is not implemented".into()
    } else if types.contains(ResourceTypes::POPUP) {
        "dnr:popup".into()
    } else if types.intersects(ResourceTypes::DOC | ResourceTypes::FRAME) && !v.at_least(15, 0) {
        "dnr:document-needs-safari-15".into()
    } else {
        "dnr:type".into()
    }
}

/// Compiles the network rules of `units` groups (see `compile_blocker`) in
/// parallel. Returns them in order, with their stats and the raw text of the
/// page exceptions among them.
pub(crate) fn compile_units<U>(
    ctx: &Context,
    units: usize,
    unit: U,
    safari: SafariVersion,
    use_barrier: bool,
) -> (Emitted, Stats, Vec<String>)
where
    U: Fn(usize) -> Vec<NetworkRule> + Sync,
{
    let parts = super::parallel_indices(units, |i| {
        let rules = unit(i);
        // Arenas are reserved, not grown: growing leaves the old buffers behind.
        let mut out = Emitted::with_capacity(rules.len());
        let mut stats = Stats::default();
        let mut page = Vec::new();
        for rule in rules {
            // One unit may carry a blocker's whole rule set, so cancellation is honoured per rule, not per unit.
            crate::cancel::check();
            let page_exception = (rule.exception && !rule.scope.is_empty()).then(|| rule.raw.clone());
            let survivors = surviving(ctx, rule);
            let popup = |r: &NetworkRule| r.types.contains(ResourceTypes::POPUP) && !r.negated_types.contains(ResourceTypes::POPUP);
            // `@@...$doc,popup` is both a page exception and a popup allow.
            let popup_ok = survivors.iter().find(|r| popup(r))
                .filter(|r| crate::runtime::popup_rule(r).map_err(|reason| stats.drop(&reason)).is_ok());
            page.extend(page_exception.or_else(|| popup_ok.map(|r| r.raw.clone())));
            for mut r in survivors {
                if popup(&r) {
                    r.types.remove(ResourceTypes::POPUP);
                    if r.types.is_empty() { continue; }
                }
                if let Err(reason) = compile_rule(&r, safari, ctx, &mut out, None, use_barrier) {
                    stats.drop(&reason);
                }
            }
        }
        (out, stats, page)
    });
    let mut stats = Stats::default();
    let mut page = Vec::new();
    let mut arenas = Vec::with_capacity(parts.len());
    for (out, part_stats, part_page) in parts {
        stats.merge(&part_stats);
        page.extend(part_page);
        arenas.push(out);
    }
    let mut emitted = Emitted::absorb(arenas);
    dedupe_and_merge(&mut emitted);
    (emitted, stats, page)
}

/// Drops the blocks `drop_subsumed` finds covered and exact duplicates (the
/// first of each tier and rule wins), then merges
/// `if-domain` rules that differ only in their domains into the first of them.
/// Rules are compared in emission order, and the arenas are compacted once
/// the dropped ones are gone.
fn dedupe_and_merge(out: &mut Emitted) {
    let Emitted { arenas, entries, anchored, .. } = out;
    let count = entries.len();
    let mut keep = vec![true; count];
    drop_subsumed(entries, &std::mem::take(anchored), &mut keep);
    let hash_state = RandomState::new();
    let hashes = {
        let (arenas, entries, keep): (&[Vec<u8>], &[Entry], &[bool]) = (arenas, entries, &keep);
        super::parallel_indices(count, |j| {
            if !keep[j] {
                return 0;
            }
            let e = &entries[j];
            let mut hasher = hash_state.build_hasher();
            hasher.write(&arenas[e.arena as usize][e.start..e.end]);
            hasher.finish()
        })
    };
    // Per (tier, hash of the rule's bytes), the newest entry; `older` chains
    // the entries with the same key, and bytes decide each match exactly.
    let mut newest: HashMap<(Tier, u64), usize> = HashMap::new();
    let mut older = vec![usize::MAX; count];
    for j in 0..count {
        if !keep[j] {
            continue;
        }
        let text = &arenas[entries[j].arena as usize][entries[j].start..entries[j].end];
        let key = (entries[j].tier, hashes[j]);
        let mut duplicate = false;
        let mut candidate = newest.get(&key).copied();
        while let Some(i) = candidate {
            let other = &entries[i];
            if arenas[other.arena as usize][other.start..other.end] == *text {
                duplicate = true;
                break;
            }
            candidate = Some(older[i]).filter(|&o| o != usize::MAX);
        }
        if duplicate {
            keep[j] = false;
        } else {
            older[j] = newest.insert(key, j).unwrap_or(usize::MAX);
        }
    }
    // An `if-domain` rule whose base (the rule without that key) matches an
    // earlier kept rule's adds its domains to that rule and is dropped.
    let mut merged: HashMap<(Tier, bool, Vec<u8>), usize> = HashMap::new();
    let mut dirty_targets: Vec<usize> = Vec::new();
    for j in 0..count {
        if !keep[j] {
            continue;
        }
        let entry = &entries[j];
        let Some(span) = &entry.domain else { continue };
        let arena = &arenas[entry.arena as usize];
        let mut base = Vec::with_capacity((span.head - entry.start) + (entry.end - span.tail));
        base.extend_from_slice(&arena[entry.start..span.head]);
        base.extend_from_slice(&arena[span.tail..entry.end]);
        match merged.entry((entry.tier, span.top, base)) {
            MapEntry::Occupied(kept) => {
                let target_idx = *kept.get();
                let incoming = std::mem::take(
                    &mut entries[j].domain.as_mut().expect("if-domain rule").domains,
                );
                let target = entries[target_idx]
                    .domain
                    .as_mut()
                    .expect("merge target is an if-domain rule");
                if !target.dirty {
                    target.dirty = true;
                    dirty_targets.push(target_idx);
                }
                target.domains.extend(incoming);
                keep[j] = false;
            }
            MapEntry::Vacant(slot) => {
                slot.insert(j);
            }
        }
    }
    for idx in dirty_targets {
        if let Some(span) = entries[idx].domain.as_deref_mut() {
            super::cosmetic::dedup_star_domains(&mut span.domains);
        }
    }
    let mut index = 0;
    entries.retain(|_| {
        index += 1;
        keep[index - 1]
    });
    // Dropped rules leave gaps in their arena: slide the kept ones down, and
    // empty the arenas none of the kept rules is in.
    let mut used = vec![false; arenas.len()];
    for entry in entries.iter() {
        used[entry.arena as usize] = true;
    }
    for (arena, _) in arenas.iter_mut().zip(&used).filter(|(_, used)| !**used) {
        arena.clear();
    }
    let mut write = 0;
    let mut current = usize::MAX;
    for entry in entries.iter_mut() {
        let arena_index = entry.arena as usize;
        if arena_index != current {
            if current != usize::MAX {
                arenas[current].truncate(write);
            }
            current = arena_index;
            write = 0;
        }
        let bytes = &mut arenas[arena_index];
        let shift = entry.start - write;
        let len = entry.end - entry.start;
        bytes.copy_within(entry.start..entry.end, write);
        if let Some(span) = entry.domain.as_mut() {
            span.head -= shift;
            span.tail -= shift;
        }
        entry.start = write;
        entry.end = write + len;
        write += len;
    }
    if current != usize::MAX {
        arenas[current].truncate(write);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ast::{MethodList, NetworkRule, ResourceTypes as RT};
    use crate::compile::Tiered;
    use crate::webkit::{to_json, WkRule};

    const V15: SafariVersion = SafariVersion::new(15, 4);
    const V14: SafariVersion = SafariVersion::new(14, 0);
    const V13: SafariVersion = SafariVersion::new(13, 0);
    const V26: SafariVersion = SafariVersion::new(26, 0);

    /// Parses the pattern forms used in these tests: `||host^path`, `|left`,
    /// `plain`, `/regex/`, and a trailing `|`.
    fn pat(s: &str) -> Pattern {
        let mut body = s;
        let right_anchored = body.len() > 1 && body.ends_with('|') && !body.starts_with("/");
        if right_anchored {
            body = &body[..body.len() - 1];
        }
        let (kind, body) = if let Some(rest) = body.strip_prefix("||") {
            (PatternKind::Hostname, rest)
        } else if let Some(rest) = body.strip_prefix('|') {
            (PatternKind::Left, rest)
        } else if body.len() > 2 && body.starts_with('/') && body.ends_with('/') {
            (PatternKind::Regex, &body[1..body.len() - 1])
        } else {
            (PatternKind::Plain, body)
        };
        Pattern {
            kind,
            body: body.to_string(),
            right_anchored,
        }
    }

    /// A block from uBO text. Options after `$` are not parsed: tests set
    /// them on the struct.
    fn net(s: &str) -> NetworkRule {
        let s = s.trim_start_matches("@@");
        let pattern = match s.rfind('$') {
            Some(i) if !s.ends_with('/') => &s[..i],
            _ => s,
        };
        NetworkRule {
            pattern: pat(pattern),
            raw: s.into(),
            ..Default::default()
        }
    }

    fn exc(s: &str) -> NetworkRule { NetworkRule { exception: true, ..net(s) } }
    fn hosts(v: &[&str]) -> Vec<DomainMatcher> { v.iter().map(|h| DomainMatcher::Hostname((*h).into())).collect() }
    fn list(include: &[&str], exclude: &[&str]) -> DomainList {
        DomainList { include: hosts(include), exclude: hosts(exclude), ..Default::default() }
    }
    fn with_types(mut r: NetworkRule, types: RT) -> NetworkRule { r.types = types; r }
    fn comp18(text: &str) -> crate::CompileOutput {
        crate::compile(&[crate::ListInput { text, trusted: false }], &crate::CompileOptions { safari: SafariVersion::new(18, 0) })
    }

    fn run(rules: &[NetworkRule], v: SafariVersion) -> (Vec<Tiered>, Stats) {
        let mut ctx = Context::default();
        rules.iter().for_each(|r| ctx.add(r));
        let (mut out, mut stats) = (Emitted::default(), Stats::default());
        for rule in rules { emit_rule(&ctx, v, rule.clone(), &mut out, &mut stats); }
        dedupe_and_merge(&mut out);
        (out.tiered(), stats)
    }

    fn json(out: &[Tiered]) -> String { to_json(&out.iter().map(|t| t.rule.clone()).collect::<Vec<_>>()) }
    fn tiers(out: &[Tiered]) -> Vec<Tier> { out.iter().map(|t| t.tier).collect() }

    /// `expect` with its domain lists as `emit` writes them for `v`: from Safari 15, top-URL regexes.
    fn as_written(expect: &str, v: SafariVersion) -> String {
        if !v.at_least(15, 0) { return expect.into(); }
        let mut rules: Vec<WkRule> = serde_json::from_str(expect).expect("expected JSON");
        let urls = |l: Option<Vec<String>>| l.map(|l| l.iter().map(|d| host_top_url(d).unwrap()).collect());
        for r in &mut rules {
            if let Some(l) = urls(r.trigger.if_domain.take()) { r.trigger.if_top_url = Some(l); }
            if let Some(l) = urls(r.trigger.unless_domain.take()) { r.trigger.unless_top_url = Some(l); }
        }
        to_json(&rules)
    }

    fn check(rules: &[NetworkRule], v: SafariVersion, expect: &str) -> Vec<Tiered> {
        let (out, stats) = run(rules, v);
        assert_eq!(json(&out), as_written(expect, v));
        assert!(stats.dropped.is_empty(), "unexpected drops: {:?}", stats.dropped);
        out
    }

    fn drop_reason(rules: &[NetworkRule], v: SafariVersion) -> Vec<String> {
        let (out, stats) = run(rules, v);
        assert!(out.is_empty(), "expected no output, got {}", json(&out));
        stats.dropped.keys().cloned().collect()
    }

    #[test]
    fn plain_host_block_excludes_top_level_document() {
        check(&[net("||ads.example.com^")], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#);
        check(&[net("||ads.example.com^")], V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn host_exception_never_cancels_top_level_document_or_hides() {
        check(&[exc("@@||cdn.x.com^")], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#);
        check(&[exc("@@||cdn.x.com^")], V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}}]"#);
        for block in ["||x.com^", "||cdn.x.com^", "||a.cdn.x.com^"] {
            let (out, _) = run(&[net(block), exc("@@||cdn.x.com^")], V26);
            assert!(out.iter().all(|t| t.rule.trigger.resource_type.as_ref().is_some_and(|rt| !rt.contains(&WkResourceType::Document) && !rt.contains(&WkResourceType::TopDocument))), "{block}");
        }
    }

    #[test]
    fn path_block_default_types() {
        check(&[net("||ads.example.com/x")], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#);
        check(&[net("||ads.example.com/x")], V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn default_types_on_safari_14_use_raw_and_no_documents() {
        check(&[net("||ads.com/x")], V14,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn explicit_script_type() {
        check(&[with_types(net("||cdn.com/ads.js"), RT::SCRIPT)], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.com/ads\\.js","resource-type":["script"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn xhr_maps_to_fetch_on_15_and_raw_before() {
        let rule = [with_types(net("||t.com^"), RT::XHR)];
        check(&rule, V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["fetch"]},"action":{"type":"block"}}]"#);
        check(&rule, V13, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["raw"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn object_and_other_share_one_type_and_websocket_is_gated() {
        let rule = [with_types(net("||t.com^"), RT::OBJECT | RT::OTHER | RT::WEBSOCKET)];
        check(&rule, V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["websocket","other"]},"action":{"type":"block"}}]"#);
        check(&rule, V14, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["raw"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn ping_needs_safari_14() {
        let rule = [with_types(net("||t.com^"), RT::PING)];
        check(&rule, V14, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["ping"]},"action":{"type":"block"}}]"#);
        assert_eq!(drop_reason(&rule, V13), ["dnr:type"]);
    }

    #[test]
    fn subdocument_block_uses_child_frame_on_15_and_child_document_on_26() {
        let rule = [with_types(net("||frames.com^"), RT::FRAME)];
        check(&rule, V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?frames\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#);
        check(&rule, V26, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?frames\\.com[/:?#]","resource-type":["child-document"]},"action":{"type":"block"}}]"#);
        assert_eq!(drop_reason(&rule, V14), ["dnr:document-needs-safari-15"]);
    }

    #[test]
    fn document_block_uses_top_frame_on_15_and_top_document_on_26() {
        let rule = [with_types(net("||top.com^"), RT::DOC)];
        check(&rule, V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?top\\.com[/:?#]","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"block"}}]"#);
        check(&rule, V26, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?top\\.com[/:?#]","resource-type":["top-document"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn document_and_frame_together_need_no_context() {
        check(&[with_types(net("||x.com^"), RT::DOC | RT::FRAME | RT::SCRIPT)], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["document","script"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn all_types_keeps_documents_and_drops_popups() {
        let (out, _) = run(&[with_types(net("||x.com^"), RT::all())], V15);
        assert_eq!(out.len(), 1, "{}", json(&out));
        assert!((json(&out).contains(r#""document","#) || json(&out).contains(r#""document"]"#)) && !json(&out).contains("popup"));
    }

    #[test]
    fn negated_types_come_off_the_default() {
        let (out, _) = run(&[NetworkRule { negated_types: RT::IMAGE, ..net("||x.com^") }], V15);
        assert!(!json(&out).contains("image") && json(&out).contains("script"));
    }

    #[test]
    fn popup_only_block_is_dropped() {
        assert_eq!(drop_reason(&[with_types(net("||x.com^"), RT::POPUP)], V15), ["dnr:popup"]);
    }

    #[test]
    fn popup_exception_is_a_no_op() {
        let (out, stats) = run(&[with_types(exc("@@||x.com^"), RT::POPUP)], V15);
        assert!(out.is_empty() && stats.dropped.is_empty());
    }

    #[test]
    fn third_party_and_first_party_load_type() {
        check(&[
            NetworkRule { party: Party::Third, ..net("||t.com/x") },
            NetworkRule { party: Party::First, types: RT::SCRIPT, ..net("||t.com^") },
        ], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"],"load-type":["third-party"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com/x","resource-type":["document"],"load-type":["third-party"],"load-context":["child-frame"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"load-type":["first-party"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn strict_party_blocks_are_dropped_and_exceptions_widen() {
        assert_eq!(drop_reason(&[NetworkRule { party: Party::StrictThird, types: RT::SCRIPT, ..net("||t.com^") }], V15), ["dnr:strict-party"]);
        check(&[NetworkRule { party: Party::StrictThird, types: RT::SCRIPT, ..exc("@@||t.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn match_case_sets_case_sensitive_flag() {
        check(&[NetworkRule { match_case: true, types: RT::SCRIPT, ..net("/Ads[0-9]+\\.js/") }], V15,
            r#"[{"trigger":{"url-filter":"Ads[0-9]+\\.js","url-filter-is-case-sensitive":true,"resource-type":["script"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn important_block_uses_its_own_tier() {
        let out = check(&[NetworkRule { important: true, types: RT::SCRIPT, ..net("||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#);
        assert_eq!(tiers(&out), [Tier::ImportantBlock]);
    }

    #[test]
    fn exception_is_ignore_previous_at_exception_tier() {
        let out = check(&[with_types(exc("@@||x.com^"), RT::SCRIPT)], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(tiers(&out), [Tier::Exception]);
    }

    #[test]
    fn exception_with_no_types_uses_default_set() {
        let out = check(&[exc("@@||x.com/x")], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/x","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(tiers(&out), [Tier::Exception, Tier::Exception]);
    }

    #[test]
    fn redirect_block_is_native_and_rule_only_is_dropped() {
        check(&[NetworkRule { action: NetworkAction::Redirect { resource: "noop.js".into(), rule_only: false }, types: RT::SCRIPT, ..net("||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#);
        assert_eq!(drop_reason(&[NetworkRule { action: NetworkAction::Redirect { resource: "noop.js".into(), rule_only: true }, ..net("||x.com^") }], V15), ["dnr:redirect-rule"]);
    }

    #[test]
    fn non_native_actions_are_dropped_including_exceptions() {
        for (action, reason) in [
            (NetworkAction::RemoveParam(Some("utm_source".into())), "dnr:removeparam"),
            (NetworkAction::Csp(Some("script-src 'none'".into())), "dnr:csp"),
            (NetworkAction::Permissions(Some("camera=()".into())), "dnr:permissions"),
            (NetworkAction::Other { option: "urlskip".into(), value: Some("x".into()) }, "dnr:urlskip"),
        ] {
            assert_eq!(drop_reason(&[NetworkRule { action: action.clone(), ..net("||x.com^") }], V15), [reason]);
            assert_eq!(drop_reason(&[NetworkRule { action, ..exc("@@||x.com^") }], V15), [reason]);
        }
    }

    #[test]
    fn domain_include_becomes_if_domain_with_subdomains() {
        check(&[NetworkRule { from: list(&["a.com", "b.org"], &[]), types: RT::SCRIPT, ..net("||t.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com","*b.org"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn domains_are_anchored_top_urls_from_safari_15() {
        let rule = [NetworkRule { from: list(&["a.com"], &["b.a.com"]), ..exc("@@||t.com^$script") }];
        assert!(json(&run(&rule, V14).0).contains(r#""if-domain":["*a.com"]"#));
        assert!(json(&run(&rule, V15).0).contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#));
        let block = [NetworkRule { from: list(&[], &["a.com"]), types: RT::SCRIPT, ..net("||t.com^") }];
        assert!(json(&run(&block, V15).0).contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#));
    }

    #[test]
    fn domain_lists_in_different_top_forms_do_not_merge() {
        let out = json(&run(&[
            NetworkRule { from: list(&["a.com"], &[]), types: RT::SCRIPT, ..net("||t.com^") },
            NetworkRule { from: list(&["bücher.de"], &[]), types: RT::SCRIPT, ..net("||t.com^") },
        ], V15).0);
        assert_eq!(out.matches(r#""trigger""#).count(), 2, "{out}");
        assert!(out.contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#) && out.contains(r#""if-domain":["*bücher.de"]"#), "{out}");
    }

    #[test]
    fn domain_exclude_becomes_unless_domain() {
        check(&[NetworkRule { from: list(&[], &["a.com"]), types: RT::SCRIPT, ..net("||t.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-domain":["*a.com"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn include_plus_exclude_drops_block_and_widens_exception() {
        assert_eq!(drop_reason(&[NetworkRule { from: list(&["a.com"], &["b.a.com"]), types: RT::SCRIPT, ..net("||t.com^") }], V15), ["dnr:domain"]);
        check(&[NetworkRule { from: list(&["a.com"], &["b.a.com"]), types: RT::SCRIPT, ..exc("@@||t.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn entity_domain_uses_if_top_url() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Entity("google".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        check(&[rule], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn mixed_include_unifies_into_one_if_top_url_trigger() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Hostname("a.com".into()), DomainMatcher::Entity("google".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        let (out, _) = run(&[rule], V15);
        assert_eq!(out.len(), 1);
        assert!(json(&out).contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]"#));
    }

    #[test]
    fn entity_domains_are_gated_by_version() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Entity("google".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        assert_eq!(drop_reason(&[rule], V14), ["dnr:domain"]);
    }

    #[test]
    fn regex_domain_include_uses_if_top_url() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Regex("^ads\\d+".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        let (out, stats) = run(&[rule], V15);
        assert!(stats.dropped.is_empty() && json(&out).contains(r#""if-top-url":["^[^:]+://ads[0-9]+[^/:?#]*[/:?#]"]"#), "{}", json(&out));
    }

    #[test]
    fn regex_domain_that_cannot_translate_drops_the_block() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Regex("(?=a)b".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        assert_eq!(drop_reason(&[rule], V15), ["dnr:domain"]);
    }

    #[test]
    fn exception_with_unconvertible_domain_widens_to_no_condition() {
        let rule = NetworkRule { from: DomainList { include: vec![DomainMatcher::Regex("(?=a)b".into())], ..Default::default() }, types: RT::SCRIPT, ..exc("@@||t.com^") };
        check(&[rule], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn to_hostnames_fold_into_url_filters() {
        let rule = NetworkRule { to: list(&["tracker.com", "t2.net"], &[]), types: RT::SCRIPT, ..net("*") };
        check(std::slice::from_ref(&rule), V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?tracker\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t2\\.net[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#);
        check(&[NetworkRule { exception: true, ..rule }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?tracker\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t2\\.net[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn to_with_a_specific_pattern_is_dropped_for_blocks() {
        assert_eq!(drop_reason(&[NetworkRule { to: list(&["tracker.com"], &[]), ..net("/ads/") }], V15), ["dnr:to"]);
        check(&[NetworkRule { to: list(&["tracker.com"], &[]), types: RT::SCRIPT, ..exc("@@/ads/") }], V15,
            r#"[{"trigger":{"url-filter":"ads","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn denyallow_method_and_runtime_options_drop_blocks() {
        assert_eq!(drop_reason(&[NetworkRule { denyallow: vec!["cdn.com".into()], ..net("||x.com^") }], V15), ["dnr:denyallow"]);
        assert_eq!(drop_reason(&[NetworkRule { method: MethodList { include: vec!["POST".into()], exclude: vec![] }, ..net("||x.com^") }], V15), ["dnr:method"]);
        assert_eq!(drop_reason(&[NetworkRule { runtime_only_options: vec!["cname".into()], ..net("||x.com^") }], V15), ["dnr:runtime-option"]);
    }

    #[test]
    fn exceptions_ignore_denyallow_method_and_runtime_options() {
        let (out, stats) = run(&[
            NetworkRule { denyallow: vec!["cdn.com".into()], types: RT::SCRIPT, ..exc("@@||x.com^") },
            NetworkRule { method: MethodList { include: vec!["POST".into()], exclude: vec![] }, types: RT::SCRIPT, ..exc("@@||x.com^") },
            NetworkRule { runtime_only_options: vec!["ipaddress".into()], types: RT::SCRIPT, ..exc("@@||x.com^") },
        ], V15);
        assert!(stats.dropped.is_empty() && out.len() == 1);
    }

    #[test]
    fn match_all_denyallow_is_a_block_plus_exceptions() {
        let rule = NetworkRule { types: RT::SCRIPT, party: Party::Third, from: list(&["s.com"], &[]), denyallow: vec!["a.net".into(), "b.com".into()], ..net("*") };
        let (out, stats) = run(std::slice::from_ref(&rule), V15);
        assert!(stats.dropped.is_empty());
        assert_eq!(tiers(&out), [Tier::DenyallowBlock, Tier::DenyallowException, Tier::DenyallowException]);
        let generic = NetworkRule { scope: ExceptionScope::GENERICBLOCK, ..exc("@@||sub.s.com^$genericblock") };
        assert_eq!(tiers(&run(&[rule, generic], V15).0)[..3], [Tier::Block, Tier::Exception, Tier::Exception]);
        assert!(out.iter().all(|t| t.rule.trigger.if_top_url == host_top_url("*s.com").map(|u| vec![u])));
    }

    #[test]
    fn cname_exception_lifts_nothing() {
        let cname = NetworkRule { runtime_only_options: vec!["cname".into()], ..exc("@@||google.*^") };
        let (out, stats) = run(&[net("||mail-ads.google.com^"), cname], V15);
        assert_eq!(out.len(), 2);
        assert!(out.iter().all(|t| matches!(t.rule.action, crate::webkit::WkAction::Block)));
        assert_eq!(stats.dropped.get("dnr:cname-exception"), Some(&1));
    }

    #[test]
    fn host_only_pattern_as_page_condition_for_document_exception() {
        let rule = [NetworkRule { scope: ExceptionScope::DOC, ..exc("@@||example.org^$document") }];
        let out = check(&rule, V15, r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(tiers(&out), [Tier::DocumentException]);
    }

    #[test]
    fn document_exception_without_pattern_matches_everything() {
        check(&[NetworkRule { scope: ExceptionScope::DOC, ..exc("@@$document") }], V15,
            r#"[{"trigger":{"url-filter":".*"},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn document_exception_with_path_uses_if_top_url() {
        check(&[NetworkRule { scope: ExceptionScope::DOC, ..exc("@@||example.org/news^$document") }], V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?example\\.org/news[^a-zA-Z0-9_.%-]","^[a-z]+://([a-z0-9._-]+\\.)?example\\.org/news$"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn generichide_exception_uses_generic_hide_tier() {
        let out = check(&[NetworkRule { scope: ExceptionScope::GHIDE, ..exc("@@||example.org^$generichide") }], V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(tiers(&out), [Tier::GenericHideException]);
    }

    #[test]
    fn elemhide_and_specifichide_use_elemhide_tier() {
        for scope in [ExceptionScope::EHIDE, ExceptionScope::SHIDE] {
            let out = check(&[NetworkRule { scope, ..exc("@@||example.org^$elemhide") }], V15,
                r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#);
            assert_eq!(tiers(&out), [Tier::ElemHideException]);
        }
    }

    #[test]
    fn page_exception_with_request_types_keeps_both_halves() {
        let out = check(&[NetworkRule { scope: ExceptionScope::DOC, types: RT::DOC | RT::FRAME, ..exc("@@||jokerly.com/v.htm$document,subdocument") }], V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?jokerly\\.com/v\\.htm"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?jokerly\\.com/v\\.htm","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(tiers(&out), [Tier::DocumentException, Tier::Exception]);
    }

    #[test]
    fn page_exception_intersects_host_prefix_and_drops_excludes() {
        check(&[
            NetworkRule { scope: ExceptionScope::GHIDE, from: list(&["shrink.icu", "other.com"], &["a.shrink.icu"]), ..exc("@@||shrink.$ghide") },
            NetworkRule { scope: ExceptionScope::EHIDE, from: list(&[], &["y.com"]), ..exc("@@||x.com^$elemhide") },
        ], V15, r#"[{"trigger":{"url-filter":".*","if-domain":["*shrink.icu"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":".*","if-domain":["*x.com"]},"action":{"type":"ignore-previous-rules"}}]"#);
        assert_eq!(drop_reason(&[NetworkRule { scope: ExceptionScope::DOC, from: list(&["google.com"], &[]), ..exc("@@http://adsense.google.$document") }], V15), ["dnr:scope-domain-intersection"]);
    }

    #[test]
    fn unsupported_page_condition_does_not_disable_hiding_everywhere() {
        assert_eq!(drop_reason(&[NetworkRule { scope: ExceptionScope::GHIDE, ..exc("@@/news/$generichide") }], V14), ["dnr:unscoped-exception"]);
    }

    #[test]
    fn genericblock_is_one_ignore_between_generic_and_specific_blocks() {
        let (out, _) = run(&[
            with_types(net("/ads.js"), RT::SCRIPT),
            NetworkRule { scope: ExceptionScope::GENERICBLOCK, ..exc("@@||x.com^$genericblock") },
            NetworkRule { types: RT::SCRIPT, from: list(&["y.com"], &[]), ..net("/ads.js") },
        ], V15);
        assert_eq!(json(&out), as_written(r#"[{"trigger":{"url-filter":"/ads\\.js","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","raw","media"],"if-domain":["*x.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"/ads\\.js","resource-type":["script"],"if-domain":["*y.com"]},"action":{"type":"block"}}]"#, V15));
        assert_eq!(tiers(&out), [Tier::GenericBlock, Tier::GenericBlockException, Tier::Block]);
        assert_eq!(drop_reason(&[NetworkRule { scope: ExceptionScope::GHIDE, ..net("||x.com^$generichide") }], V15), ["dnr:scope-on-block"]);
    }

    #[test]
    fn badfilter_cancels_the_types_and_origins_it_names() {
        let bad = |r: NetworkRule| NetworkRule { badfilter: true, ..r };
        let typed = |t| with_types(net("||ads.com^"), t);
        assert_eq!(json(&run(&[typed(RT::SCRIPT | RT::IMAGE), bad(typed(RT::SCRIPT))], V15).0),
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com[/:?#]","resource-type":["image"]},"action":{"type":"block"}}]"#);
        let origin = |d: &[&str]| NetworkRule { types: RT::SCRIPT, party: Party::Third, from: list(d, &[]), ..net("*") };
        assert_eq!(json(&run(&[origin(&["a.com", "b.com", "c.com"]), bad(origin(&["b.com"]))], V15).0),
            as_written(r#"[{"trigger":{"url-filter":".*","resource-type":["script"],"load-type":["third-party"],"if-domain":["*a.com","*c.com"]},"action":{"type":"block"}}]"#, V15));
        assert_eq!(json(&run(&[typed(RT::all().difference(RT::POPUP | RT::POPUNDER)), bad(typed(RT::empty()))], V15).0),
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com[/:?#]","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn badfilter_cancels_identical_filter_only() {
        let block = with_types(net("||ads.com^"), RT::SCRIPT);
        let bad = NetworkRule { badfilter: true, ..block.clone() };
        let (out, stats) = run(&[block.clone(), bad.clone(), block], V15);
        assert!(out.is_empty() && stats.dropped.is_empty());
        assert_eq!(run(&[with_types(net("||ads.com^"), RT::IMAGE), bad], V15).0.len(), 1);
    }

    #[test]
    fn badfilter_is_global_and_respects_exception_flag() {
        let (out, _) = run(&[
            with_types(net("||ads.com^"), RT::SCRIPT),
            with_types(exc("@@||ads.com^"), RT::SCRIPT),
            NetworkRule { badfilter: true, types: RT::SCRIPT, ..exc("@@||ads.com^") },
        ], V15);
        assert_eq!(tiers(&out), [Tier::GenericBlock]);
    }

    #[test]
    fn identical_rules_are_deduplicated() {
        let rule = with_types(net("||x.com^"), RT::SCRIPT);
        assert_eq!(run(&[rule.clone(), rule], V15).0.len(), 1);
    }

    #[test]
    fn blocks_differing_only_in_if_domain_are_merged() {
        check(&[
            NetworkRule { from: list(&["a.com"], &[]), types: RT::SCRIPT, ..net("||t.com^") },
            NetworkRule { from: list(&["b.com"], &[]), types: RT::SCRIPT, ..net("||t.com^") },
        ], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com","*b.com"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn blocks_a_later_bare_host_block_covers_are_dropped() {
        let scoped = |s: &str| NetworkRule { from: list(&["a.com"], &[]), ..net(s) };
        let (out, _) = run(&[
            net("||ads.x.com^"), with_types(net("||x.com/path"), RT::SCRIPT),
            NetworkRule { party: Party::Third, ..net("||cdn.x.com:8080/") },
            scoped("||ads.x.com^"), net("||ads.xx.com^"), net("||ads.x.com.evil.net^"),
            net("||ads.x.com"), net("||x.com^"), net("||x.com^"),
            scoped("||ads.y.com^"), NetworkRule { important: true, ..net("||y.com^") },
            net("||ads.z.com^"), NetworkRule { party: Party::Third, ..net("||z.com^") },
        ], V26);
        let kept: Vec<_> = out.iter().map(|t| (t.tier, t.rule.trigger.url_filter.replace("^[a-z]+://([a-z0-9._-]+\\.)?", ""))).collect();
        assert_eq!(kept, [
            (Tier::Block, r"ads\.x\.com[/:?#]".into()),
            (Tier::GenericBlock, r"ads\.xx\.com[/:?#]".into()),
            (Tier::GenericBlock, r"ads\.x\.com\.evil\.net[/:?#]".into()),
            (Tier::GenericBlock, r"ads\.x\.com".into()),
            (Tier::GenericBlock, r"x\.com[/:?#]".into()),
            (Tier::ImportantBlock, r"y\.com[/:?#]".into()),
            (Tier::GenericBlock, r"ads\.z\.com[/:?#]".into()),
            (Tier::GenericBlock, r"z\.com[/:?#]".into()),
        ]);
        assert_eq!(run(&[with_types(net("||x.com^"), RT::DOC), net("||x.com^")], V26).0.len(), 2, "bare untyped host must not drop $document rule");
    }

    #[test]
    fn merge_keeps_tiers_apart() {
        let (out, _) = run(&[
            NetworkRule { from: list(&["a.com"], &[]), types: RT::SCRIPT, ..net("||t.com^") },
            NetworkRule { from: list(&["b.com"], &[]), types: RT::SCRIPT, ..exc("@@||t.com^") },
        ], V15);
        assert_eq!(tiers(&out), [Tier::Block, Tier::Exception]);
    }

    #[test]
    fn unsupported_action_and_no_types_on_block_report_reasons() {
        assert_eq!(drop_reason(&[with_types(net("||x.com^"), RT::WEBRTC)], V15), ["dnr:type"]);
        assert_eq!(drop_reason(&[with_types(net("||x.com^"), RT::FRAME)], V13), ["dnr:document-needs-safari-15"]);
    }

    #[test]
    fn match_all_pattern_with_no_conditions_is_every_request() {
        check(&[with_types(net("*"), RT::IMAGE)], V15, r#"[{"trigger":{"url-filter":".*","resource-type":["image"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn left_anchor_and_right_anchor_patterns() {
        check(&[with_types(net("|https://cdn.com/a.gif|"), RT::IMAGE)], V15, r#"[{"trigger":{"url-filter":"^https://cdn\\.com/a\\.gif$","resource-type":["image"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn separator_and_wildcard_patterns() {
        check(&[with_types(net("banner^*.gif"), RT::IMAGE)], V15, r#"[{"trigger":{"url-filter":"banner[^a-zA-Z0-9_.%-].*\\.gif","resource-type":["image"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn untranslatable_regex_cannot_cancel_unrelated_blocks() {
        assert_eq!(drop_reason(&[with_types(net("/(?=a)b/"), RT::SCRIPT)], V15), ["dnr:url-filter"]);
        assert_eq!(drop_reason(&[with_types(exc("@@/(?=a)b/"), RT::SCRIPT)], V15), ["dnr:url-filter"]);
        for rule in [
            NetworkRule { to: DomainList { exclude: hosts(&["except.org"]), ..Default::default() }, ..exc("@@*") },
            NetworkRule { from: DomainList { include: vec![DomainMatcher::Regex("(?=a)b".into())], ..Default::default() }, ..exc("@@*") },
            NetworkRule { scope: ExceptionScope::DOC, ..exc("@@/(?=a)b/") },
            NetworkRule { party: Party::StrictThird, ..exc("@@*") },
            NetworkRule { party: Party::Third, scope: ExceptionScope::DOC, ..exc("@@*") },
        ] {
            assert_eq!(drop_reason(&[rule], V15), ["dnr:unscoped-exception"]);
        }
    }

    #[test]
    fn regex_pattern_translates_digit_class() {
        check(&[with_types(net("/ads\\d{2}\\.js/"), RT::SCRIPT)], V15, r#"[{"trigger":{"url-filter":"a*ads[0-9][0-9]\\.js","resource-type":["script"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn tiers_follow_block_important_and_exception_order() {
        let (out, _) = run(&[net("||x.com/a"), NetworkRule { important: true, ..net("||y.com/a") }, exc("@@||x.com/ok")], V15);
        assert_eq!(tiers(&out), [Tier::GenericBlock, Tier::GenericBlock, Tier::ImportantBlock, Tier::ImportantBlock, Tier::Exception, Tier::Exception]);
    }

    #[test]
    fn same_rule_on_safari_26_matches_15() {
        let rule = [with_types(net("||x.com^"), RT::SCRIPT)];
        assert_eq!(json(&run(&rule, V15).0), json(&run(&rule, V26).0));
    }

    #[test]
    fn entity_exclude_on_block_uses_unless_top_url() {
        let rule = NetworkRule { from: DomainList { exclude: vec![DomainMatcher::Entity("google".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        check(&[rule], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#);
    }

    fn mixed_exclude(types: RT, exception: bool) -> NetworkRule {
        NetworkRule {
            exception,
            from: DomainList { exclude: vec![DomainMatcher::Hostname("a.com".into()), DomainMatcher::Entity("google".into())], ..Default::default() },
            types,
            ..net("||t.com^")
        }
    }

    #[test]
    fn mixed_exclude_on_block_uses_one_unless_top_url() {
        check(&[mixed_exclude(RT::SCRIPT, false)], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#);
        let text = json(&run(&[mixed_exclude(RT::SCRIPT, true)], V15).0);
        assert!(text.contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google"#), "{text}");
    }

    #[test]
    fn mixed_exclude_needs_safari_15_and_ascii_hosts() {
        assert_eq!(drop_reason(&[mixed_exclude(RT::SCRIPT, false)], V14), ["dnr:domain"]);
        let idn = NetworkRule { from: DomainList { exclude: vec![DomainMatcher::Hostname("bücher.de".into()), DomainMatcher::Entity("google".into())], ..Default::default() }, types: RT::SCRIPT, ..net("||t.com^") };
        assert_eq!(drop_reason(&[idn], V15), ["dnr:domain"]);
    }

    #[test]
    fn exception_with_left_anchor_and_match_case() {
        check(&[NetworkRule { match_case: true, types: RT::IMAGE, ..exc("@@|https://cdn.net/ok.gif") }], V15,
            r#"[{"trigger":{"url-filter":"^https://cdn\\.net/ok\\.gif","url-filter-is-case-sensitive":true,"resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn exception_to_redirect_is_ignore_previous() {
        check(&[NetworkRule { action: NetworkAction::Redirect { resource: "noop.js".into(), rule_only: false }, types: RT::SCRIPT, ..exc("@@||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn exception_with_denyallow_drops_only_the_option() {
        check(&[NetworkRule { denyallow: vec!["cdn.com".into()], types: RT::IMAGE, ..exc("@@||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn exception_to_a_block_domain_with_exclude_widens_to_include() {
        check(&[NetworkRule { from: list(&["a.com"], &["b.a.com"]), types: RT::IMAGE, ..exc("@@||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"],"if-domain":["*a.com"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn subdocument_exception_on_safari_14_is_a_no_op() {
        let (out, stats) = run(&[with_types(exc("@@||x.com^"), RT::FRAME)], V14);
        assert!(out.is_empty() && stats.dropped.is_empty());
    }

    #[test]
    fn ping_default_block_on_safari_13_skips_ping() {
        check(&[with_types(net("||x.com^"), RT::PING | RT::IMAGE)], V13,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn important_exception_ordering_against_block() {
        let out = check(&[
            with_types(net("||x.com^"), RT::SCRIPT),
            with_types(exc("@@||x.com/ok"), RT::SCRIPT),
            NetworkRule { types: RT::SCRIPT, important: true, ..net("||x.com/bad") },
        ], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/ok","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/bad","resource-type":["script"]},"action":{"type":"block"}}]"#);
        assert_eq!(tiers(&out), [Tier::GenericBlock, Tier::Exception, Tier::ImportantBlock]);
    }

    #[test]
    fn document_block_on_safari_14_is_dropped() {
        assert_eq!(drop_reason(&[with_types(net("||x.com^"), RT::DOC)], V14), ["dnr:document-needs-safari-15"]);
    }

    #[test]
    fn third_party_exception_keeps_load_type() {
        check(&[NetworkRule { party: Party::Third, types: RT::IMAGE, ..exc("@@||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"],"load-type":["third-party"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn exception_with_negated_type_drops_it_from_default() {
        check(&[NetworkRule { negated_types: RT::FRAME | RT::XHR, ..exc("@@||x.com^") }], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image","style-sheet","script","font","media","ping","websocket","other"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn all_types_exception_keeps_documents_in_one_trigger() {
        check(&[with_types(exc("@@||x.com^"), RT::all())], V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["document","image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn document_exception_with_domain_list_uses_if_domain() {
        check(&[NetworkRule { scope: ExceptionScope::DOC, from: list(&["news.com"], &[]), ..exc("@@$document") }], V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*news.com"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn document_exception_intersects_pattern_and_from_domains() {
        let (out, _) = run(&[NetworkRule { scope: ExceptionScope::DOC, from: list(&["shop.example.com"], &[]), ..exc("@@||example.com^$document") }], V15);
        assert_eq!(out[0].rule.trigger.if_top_url, host_top_url("*shop.example.com").map(|u| vec![u]));
    }

    #[test]
    fn generichide_exception_with_entity_uses_if_top_url() {
        check(&[NetworkRule { scope: ExceptionScope::GHIDE, from: DomainList { include: vec![DomainMatcher::Entity("google".into())], ..Default::default() }, ..exc("@@$generichide") }], V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    #[test]
    fn badfilter_leaves_unrelated_exception_in_place() {
        check(&[
            with_types(exc("@@||x.com^"), RT::SCRIPT),
            NetworkRule { types: RT::SCRIPT, badfilter: true, ..net("||x.com^") },
        ], V15, r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#);
    }

    /// Shapes covering every url-filter, top-url and domain form the compiler emits.
    fn corpus() -> Vec<NetworkRule> {
        let patterns = [
            "||ads.com^", "||ads.com/x^*.js|", "|https://cdn.net/a.gif", "/banner\\d{2,4}\\.js/",
            "/^(?:ab|cd)$/", "ads^", "*", "||xn--bcher-kva.example^", "/a{3}[\\w.-]+(\\/x)?$/", "/(?=a)b/",
        ];
        let types = [
            RT::empty(), RT::SCRIPT, RT::DOC, RT::FRAME, RT::POPUP,
            RT::IMAGE | RT::CSS | RT::FONT | RT::MEDIA | RT::PING | RT::XHR | RT::OTHER | RT::OBJECT | RT::WEBSOCKET,
            RT::all(),
        ];
        let domains = [
            DomainList::default(), list(&["a.com", "b.org"], &[]), list(&[], &["a.com"]), list(&["a.com"], &["b.a.com"]),
            DomainList { include: vec![DomainMatcher::Entity("google".into())], ..Default::default() },
            DomainList { include: vec![DomainMatcher::Regex("^ads\\d+".into())], ..Default::default() },
            DomainList { exclude: vec![DomainMatcher::Entity("google".into()), DomainMatcher::Regex("cdn$".into())], ..Default::default() },
            DomainList { include: vec![DomainMatcher::Hostname("a.com".into()), DomainMatcher::Entity("google".into())], ..Default::default() },
        ];
        let mut out = Vec::new();
        for p in patterns {
            for &t in &types {
                for d in &domains {
                    for party in [Party::Any, Party::First, Party::Third, Party::StrictFirst] {
                        for exception in [false, true] {
                            for match_case in [false, true] {
                                out.push(NetworkRule { exception, match_case, party, types: t, from: d.clone(), ..net(p) });
                            }
                        }
                    }
                    for scope in [ExceptionScope::DOC, ExceptionScope::GHIDE, ExceptionScope::EHIDE, ExceptionScope::SHIDE] {
                        out.push(NetworkRule { exception: true, scope, from: d.clone(), ..net(p) });
                    }
                }
            }
        }
        out.push(NetworkRule { to: list(&["tracker.com"], &[]), ..net("*") });
        out.push(NetworkRule { to: list(&["tracker.com", "t2.net"], &[]), types: RT::SCRIPT, ..net("*") });
        out
    }

    #[test]
    fn webkit_accepts_every_generated_trigger() {
        const WK: &str = "/tmp/research/bench/wk";
        if !std::path::Path::new(WK).exists() { eprintln!("skipping: {WK} not found"); return; }
        let mut seen = std::collections::BTreeSet::new();
        for rule in corpus() {
            for v in [V13, V14, V15, V26] {
                for t in run(std::slice::from_ref(&rule), v).0 {
                    seen.insert(to_json(std::slice::from_ref(&t.rule)));
                }
            }
        }
        let body = format!("[{}]", seen.iter().map(|r| &r[1..r.len() - 1]).collect::<Vec<_>>().join(","));
        let path = std::env::temp_dir().join(format!("wbe-network-wk-{}.json", std::process::id()));
        std::fs::write(&path, body).expect("write rules");
        let output = std::process::Command::new(WK).arg(&path).output().expect("run wk");
        std::fs::remove_file(&path).ok();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(stdout.trim_end().ends_with(" ok"), "{} distinct rules: {stdout}", seen.len());
    }

    #[cfg(not(debug_assertions))]
    #[test]
    fn seventy_five_thousand_rules_compile_quickly() {
        let rules: Vec<NetworkRule> = (0..75_000u32).map(|i| NetworkRule {
            types: if i % 3 == 0 { RT::SCRIPT } else { RT::empty() },
            from: if i % 5 == 0 { list(&["site.com"], &[]) } else { DomainList::default() },
            exception: i % 11 == 0,
            ..net(&format!("||h{}.example^", i % 30_000))
        }).collect();
        let start = std::time::Instant::now();
        let (out, _) = run(&rules, V15);
        assert!(!out.is_empty() && start.elapsed().as_millis() < 100, "75k rules took {:?}", start.elapsed());
    }

    #[test]
    fn adguard_important_exceptions_follow_important_blocks() {
        let output = comp18("||ads.example^$important\n@@||ads.example^$important");
        assert!(output.stats.dropped.is_empty(), "{:?}", output.stats.dropped);
        let rules: serde_json::Value = serde_json::from_str(&to_json(&output.webkit)).unwrap();
        let types: Vec<_> = rules.as_array().unwrap().iter().map(|r| r["action"]["type"].as_str().unwrap()).collect();
        assert_eq!(types, ["block", "block", "ignore-previous-rules", "ignore-previous-rules"]);
    }

    #[test]
    fn negative_lookahead_regex_splits_into_block_and_exception() {
        let output = comp18("/^https:\\/\\/nstatic\\.dcinside\\.com\\/dc\\/event\\/nft_gaejugi\\/(?!nftcon)/$domain=dcinside.com");
        assert!(output.stats.dropped.is_empty(), "{:?}", output.stats.dropped);
        let rules: serde_json::Value = serde_json::from_str(&to_json(&output.webkit)).unwrap();
        let arr = rules.as_array().unwrap();
        assert_eq!(arr.len(), 4);
        assert!(arr[0..2].iter().all(|r| r["action"]["type"] == "block") && arr[2..4].iter().all(|r| r["action"]["type"] == "ignore-previous-rules"));
        let re = |i: usize| ::regex::RegexBuilder::new(arr[i]["trigger"]["url-filter"].as_str().unwrap()).case_insensitive(true).build().unwrap();
        let (block_re, allow_re) = (re(0), re(2));
        let (blocked, allowed) = ("https://nstatic.dcinside.com/dc/event/nft_gaejugi/puppy.png", "https://nstatic.dcinside.com/dc/event/nft_gaejugi/nftcon_01.png");
        assert!(block_re.is_match(blocked) && !allow_re.is_match(blocked) && block_re.is_match(allowed) && allow_re.is_match(allowed));
    }

    #[test]
    fn negative_lookahead_with_alternation_and_suffix() {
        let output = comp18(concat!(
            "/^https?:\\/\\/www\\.tinnews\\.co\\.kr\\/data\\/tinnews_co_kr\\/banner\\/(?!(favicon\\.ico|2020040642392902))/$domain=tinnews.co.kr\n",
            "/^https:\\/\\/image\\.aladin\\.co\\.kr\\/img\\/banner\\/flash\\/welcome\\/nav\\/(?!181010)[0-9]+_tab/$domain=aladin.co.kr\n",
            "/^https:\\/\\/bad\\.example\\/(?!a(?=b))/$domain=bad.example\n"
        ));
        assert_eq!(output.stats.dropped.get("dnr:url-filter").copied(), Some(1));
        let rules: serde_json::Value = serde_json::from_str(&to_json(&output.webkit)).unwrap();
        let arr = rules.as_array().unwrap();
        assert_eq!((arr.len(), arr.iter().filter(|r| r["action"]["type"] == "block").count(), arr.iter().filter(|r| r["action"]["type"] == "ignore-previous-rules").count()), (10, 4, 6));
        assert!(arr.iter().all(|r| r["trigger"]["url-filter"].as_str().unwrap() != ".*"));
    }

    #[test]
    fn uritransform_directives_and_doc_exceptions_stay_out_of_content_blocker() {
        let output = comp18(concat!(
            "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n",
            "@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n",
            "@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/other/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n"
        ));
        assert_eq!(output.stats.dropped.get("dnr:uritransform").copied(), Some(3));
        assert_eq!(serde_json::from_str::<serde_json::Value>(&to_json(&output.webkit)).unwrap().as_array().unwrap().len(), 0);
    }

    #[test]
    fn hardening_top_to_lookahead_and_badfilter_grouping() {
        assert_eq!(comp18("||x.com^\n@@||x.com^$script,top=bank.example").webkit, comp18("||x.com^\n@@||x.com^$script,domain=bank.example").webkit);
        assert_eq!(comp18("||x.com^\n@@||x.com^$script,top=bank.example,domain=shop.example").stats.dropped.get("dnr:runtime-option"), Some(&1));
        assert!(to_json(&comp18("||google.com^\n@@*$script,to=google.*|/ads\\d+/").webkit).contains("google\\\\."));
        assert_eq!(comp18("@@*$document,to=google.com").stats.dropped.get("dnr:to"), Some(&1));
        let la = comp18("||tracker.example^$script\n/^https:\\/\\/(?!www\\.)[a-z0-9]+\\.evil\\.example\\//$script,important");
        let arr: serde_json::Value = serde_json::from_str(&to_json(&la.webkit)).unwrap();
        let actions: Vec<_> = arr.as_array().unwrap().iter().map(|r| r["action"]["type"].as_str().unwrap()).collect();
        assert_eq!(actions, ["block", "ignore-previous-rules", "block"]);
        let mut ctx = Context::default();
        ctx.add(&NetworkRule { badfilter: true, from: list(&["a.com"], &[]), ..net("*") });
        let left = surviving(&ctx, NetworkRule { from: list(&["a.com", "b.com", "c.com"], &[]), ..net("*") });
        assert_eq!((left.len(), left[0].from.include.len()), (1, 2));
    }

    #[test]
    fn cancellation_stops_a_unit_before_its_next_rule() {
        let token = crate::cancel::CancelToken::new();
        let popup = with_types(net("||popup.example^"), RT::POPUP);
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            crate::cancel::with_token(Some(token.clone()), || {
                compile_units(&Context::default(), 1, |_| { token.cancel(); vec![popup.clone()] }, V15, false)
            })
        }));
        assert!(result.is_err_and(|payload| payload.is::<crate::cancel::Cancelled>()));
    }

}
