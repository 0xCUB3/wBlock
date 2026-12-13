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
    DomainList, DomainMatcher, ExceptionScope, NetworkAction, NetworkRule, Party, Pattern,
    PatternKind, ResourceTypes, SourceRef,
};
use crate::webkit::{SafariVersion, WkLoadContext, WkLoadType, WkResourceType};
use rustc_hash::{FxHashMap, FxHasher};
use std::collections::hash_map::Entry as MapEntry;
use std::hash::Hasher;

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

/// What a blocker's network rules need from the whole set before any of them
/// compiles: the `$badfilter` rules that cancel identical filters and the
/// `$genericblock` page hosts.
#[derive(Default)]
pub(crate) struct Context {
    /// `$badfilter` rules by pattern body.
    bad: FxHashMap<String, Vec<Bad>>,
    /// The pages of `$genericblock` exceptions (`genericblock_host`).
    generic_pages: Vec<String>,
}

/// A `$badfilter` rule with the shapes `surviving` compares, made once.
struct Bad {
    types: ResourceTypes,
    include: Vec<DomainMatcher>,
    shape: NetworkRule,
    /// The shape for a "just origin" filter, when the rule is one.
    origin_shape: Option<NetworkRule>,
}

impl Context {
    pub(crate) fn add(&mut self, rule: &NetworkRule) {
        self.generic_pages.extend(genericblock_host(rule));
        if rule.badfilter {
            let bad = Bad {
                types: rule.types,
                include: rule.from.include.clone(),
                shape: shape(rule, false),
                origin_shape: just_origin(rule).then(|| shape(rule, true)),
            };
            self.bad.entry(rule.pattern.body.clone()).or_default().push(bad);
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
        self.generic_pages
            .iter()
            .any(|page| crate::host_within(host, page) || crate::host_within(page, host))
    }

    pub(crate) fn merge(&mut self, other: Context) {
        self.generic_pages.extend(other.generic_pages);
        for (body, bad) in other.bad {
            self.bad.entry(body).or_default().extend(bad);
        }
    }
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
    let Some(bad) = ctx.bad.get(rule.pattern.body.as_str()) else {
        return vec![rule];
    };
    // (typeless entry, typed entries) of a type set.
    let split = |t: ResourceTypes| match t {
        t if t.is_empty() => (true, t),
        t if t.contains(NETWORK_TYPES) => (true, t.difference(NETWORK_TYPES)),
        t => (false, t),
    };
    let by_origin = just_origin(&rule);
    let key = shape(&rule, by_origin);
    let origins: Vec<Option<&DomainMatcher>> = if by_origin {
        rule.from.include.iter().map(Some).collect()
    } else {
        vec![None]
    };
    let mut left = vec![split(rule.types); origins.len()];
    let same = |b: &&Bad| match by_origin {
        true => b.origin_shape.as_ref() == Some(&key),
        false => b.shape == key,
    };
    for bad in bad.iter().filter(same) {
        let (typeless, typed) = split(bad.types);
        for (origin, left) in origins.iter().zip(&mut left) {
            if origin.is_none_or(|o| bad.include.contains(o)) {
                left.0 &= !typeless;
                left.1.remove(typed);
            }
        }
    }
    if left.iter().all(|&l| l == split(rule.types)) {
        return vec![rule];
    }
    let network = if rule.types.is_empty() { ResourceTypes::empty() } else { NETWORK_TYPES };
    origins
        .into_iter()
        .zip(left)
        .filter(|(_, (typeless, typed))| *typeless || !typed.is_empty())
        .map(|(origin, (typeless, typed))| {
            let mut r = rule.clone();
            r.types = if typeless { network.union(typed) } else { typed };
            if let Some(origin) = origin {
                r.from.include = vec![origin.clone()];
            }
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
    let (block_tier, allow_tier) = if r.important {
        (Tier::ImportantDenyallowBlock, Tier::ImportantDenyallowException)
    } else if r.from.include.iter().any(|d| ctx.generic_page(d)) {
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
    let (block_tier, allow_tier) = if r.important {
        (Tier::ImportantDenyallowBlock, Tier::ImportantDenyallowException)
    } else if r.from.include.iter().any(|d| ctx.generic_page(d)) {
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
    let mut bare_all: FxHashMap<&str, Tier> = FxHashMap::default();
    let mut bare_default: FxHashMap<&str, Tier> = FxHashMap::default();
    let mut bare_3p: FxHashMap<&str, Tier> = FxHashMap::default();
    let mut bare_top_doc: FxHashMap<&str, Tier> = FxHashMap::default();
    let mut bare_top_doc_3p: FxHashMap<&str, Tier> = FxHashMap::default();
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
    let folded = (r.to.exclude.is_empty() && r.pattern.is_match_all())
        .then(|| {
            r.to.include
                .iter()
                .map(|m| match m {
                    DomainMatcher::Hostname(h) => url_filter(&Pattern {
                        kind: PatternKind::Hostname,
                        body: format!("{h}^"),
                        ..Default::default()
                    }),
                    _ => None,
                })
                .collect::<Option<Vec<_>>>()
        })
        .flatten();
    match folded {
        Some(urls) => Ok(urls.concat()),
        None if exception => Ok(pattern),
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
            // WebKit allows one domain condition per trigger.
            _ if exception => vec![Some(Cond::UnlessDomain(exc_hosts))],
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
    let hashes = {
        let (arenas, entries, keep): (&[Vec<u8>], &[Entry], &[bool]) = (arenas, entries, &keep);
        super::parallel_indices(count, |j| {
            if !keep[j] {
                return 0;
            }
            let e = &entries[j];
            let mut hasher = FxHasher::default();
            hasher.write(&arenas[e.arena as usize][e.start..e.end]);
            hasher.finish()
        })
    };
    // Per (tier, hash of the rule's bytes), the newest entry; `older` chains
    // the entries with the same key, and bytes decide each match exactly.
    let mut newest: FxHashMap<(Tier, u64), usize> = FxHashMap::default();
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
    let mut merged: FxHashMap<(Tier, bool, Vec<u8>), usize> = FxHashMap::default();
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

    fn exc(s: &str) -> NetworkRule {
        NetworkRule {
            exception: true,
            ..net(s)
        }
    }

    fn hosts(v: &[&str]) -> Vec<DomainMatcher> {
        v.iter()
            .map(|h| DomainMatcher::Hostname(h.to_string()))
            .collect()
    }

    fn list(include: &[&str], exclude: &[&str]) -> DomainList {
        DomainList {
            include: hosts(include),
            exclude: hosts(exclude),
        }
    }

    fn run(rules: &[NetworkRule], v: SafariVersion) -> (Vec<Tiered>, Stats) {
        let mut ctx = Context::default();
        rules.iter().for_each(|r| ctx.add(r));
        let mut out = Emitted::default();
        let mut stats = Stats::default();
        for rule in rules {
            emit_rule(&ctx, v, rule.clone(), &mut out, &mut stats);
        }
        dedupe_and_merge(&mut out);
        (out.tiered(), stats)
    }

    fn json(out: &[Tiered]) -> String {
        let rules: Vec<WkRule> = out.iter().map(|t| t.rule.clone()).collect();
        to_json(&rules)
    }

    fn tiers(out: &[Tiered]) -> Vec<Tier> {
        out.iter().map(|t| t.tier).collect()
    }

    /// `expect` with its domain lists as `emit` writes them for `v`: from
    /// Safari 15, `if-domain` and `unless-domain` become top-URL regexes.
    fn as_written(expect: &str, v: SafariVersion) -> String {
        if !v.at_least(15, 0) {
            return expect.into();
        }
        let mut rules: Vec<WkRule> = serde_json::from_str(expect).expect("expected JSON");
        let urls = |list: Option<Vec<String>>| {
            list.map(|l| l.iter().map(|d| host_top_url(d).unwrap()).collect())
        };
        for r in &mut rules {
            let t = &mut r.trigger;
            if let Some(list) = urls(t.if_domain.take()) {
                t.if_top_url = Some(list);
            }
            if let Some(list) = urls(t.unless_domain.take()) {
                t.unless_top_url = Some(list);
            }
        }
        to_json(&rules)
    }

    /// Asserts the JSON (domain lists as `as_written`) and the drop count,
    /// and returns the rules for other checks.
    fn check(rules: &[NetworkRule], v: SafariVersion, expect: &str) -> Vec<Tiered> {
        let (out, stats) = run(rules, v);
        assert_eq!(json(&out), as_written(expect, v));
        assert!(
            stats.dropped.is_empty(),
            "unexpected drops: {:?}",
            stats.dropped
        );
        out
    }

    fn drop_reason(rules: &[NetworkRule], v: SafariVersion) -> Vec<String> {
        let (out, stats) = run(rules, v);
        assert!(out.is_empty(), "expected no output, got {}", json(&out));
        stats.dropped.keys().cloned().collect()
    }

    #[test]
    fn plain_host_block_excludes_top_level_document() {
        // Safari Content Blockers have no strict-blocking interstitial (#1234),
        // so untyped `||host^` never targets top-level navigation.
        check(
            &[net("||ads.example.com^")],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#,
        );
        check(
            &[net("||ads.example.com^")],
            V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com[/:?#]","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn host_exception_never_cancels_top_level_document_or_hides() {
        check(
            &[exc("@@||cdn.x.com^")],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        check(
            &[exc("@@||cdn.x.com^")],
            V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.x\\.com[/:?#]","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        for block in ["||x.com^", "||cdn.x.com^", "||a.cdn.x.com^"] {
            let (out, _) = run(&[net(block), exc("@@||cdn.x.com^")], V26);
            assert!(
                out.iter().all(|t| t.rule.trigger.resource_type.as_ref().is_some_and(|rt| !rt.contains(&WkResourceType::Document) && !rt.contains(&WkResourceType::TopDocument))),
                "{block}"
            );
        }
    }

    #[test]
    fn path_block_default_types() {
        check(
            &[net("||ads.example.com/x")],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#,
        );
        check(
            &[net("||ads.example.com/x")],
            V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.example\\.com/x","resource-type":["child-document","image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn default_types_on_safari_14_use_raw_and_no_documents() {
        check(
            &[net("||ads.com/x")],
            V14,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn explicit_script_type() {
        check(
            &[NetworkRule {
                types: RT::SCRIPT,
                ..net("||cdn.com/ads.js")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?cdn\\.com/ads\\.js","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn xhr_maps_to_fetch_on_15_and_raw_before() {
        let rule = NetworkRule {
            types: RT::XHR,
            ..net("||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["fetch"]},"action":{"type":"block"}}]"#,
        );
        check(
            std::slice::from_ref(&rule),
            V13,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["raw"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn object_and_other_share_one_type_and_websocket_is_gated() {
        let rule = NetworkRule {
            types: RT::OBJECT | RT::OTHER | RT::WEBSOCKET,
            ..net("||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["websocket","other"]},"action":{"type":"block"}}]"#,
        );
        check(
            std::slice::from_ref(&rule),
            V14,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["raw"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn ping_needs_safari_14() {
        let rule = NetworkRule {
            types: RT::PING,
            ..net("||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V14,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["ping"]},"action":{"type":"block"}}]"#,
        );
        assert_eq!(drop_reason(std::slice::from_ref(&rule), V13), ["dnr:type"]);
    }

    #[test]
    fn subdocument_block_uses_child_frame_on_15_and_child_document_on_26() {
        let rule = NetworkRule {
            types: RT::FRAME,
            ..net("||frames.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?frames\\.com[/:?#]","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]"#,
        );
        check(
            std::slice::from_ref(&rule),
            V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?frames\\.com[/:?#]","resource-type":["child-document"]},"action":{"type":"block"}}]"#,
        );
        assert_eq!(
            drop_reason(std::slice::from_ref(&rule), V14),
            ["dnr:document-needs-safari-15"]
        );
    }

    #[test]
    fn document_block_uses_top_frame_on_15_and_top_document_on_26() {
        let rule = NetworkRule {
            types: RT::DOC,
            ..net("||top.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?top\\.com[/:?#]","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"block"}}]"#,
        );
        check(
            std::slice::from_ref(&rule),
            V26,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?top\\.com[/:?#]","resource-type":["top-document"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn document_and_frame_together_need_no_context() {
        let rule = NetworkRule {
            types: RT::DOC | RT::FRAME | RT::SCRIPT,
            ..net("||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["document","script"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn all_types_keeps_documents_and_drops_popups() {
        let rule = NetworkRule {
            types: RT::all(),
            ..net("||x.com^")
        };
        let (out, _) = run(std::slice::from_ref(&rule), V15);
        assert_eq!(out.len(), 1, "{}", json(&out));
        assert!(json(&out).contains(r#""document","#) || json(&out).contains(r#""document"]"#));
        assert!(!json(&out).contains("popup"));
    }

    #[test]
    fn negated_types_come_off_the_default() {
        let rule = NetworkRule {
            negated_types: RT::IMAGE,
            ..net("||x.com^")
        };
        let (out, _) = run(std::slice::from_ref(&rule), V15);
        assert!(!json(&out).contains("image"));
        assert!(json(&out).contains("script"));
    }

    #[test]
    fn popup_only_block_is_dropped() {
        assert_eq!(
            drop_reason(
                &[NetworkRule {
                    types: RT::POPUP,
                    ..net("||x.com^")
                }],
                V15
            ),
            ["dnr:popup"]
        );
    }

    #[test]
    fn popup_exception_is_a_no_op() {
        let (out, stats) = run(
            &[NetworkRule {
                types: RT::POPUP,
                ..exc("@@||x.com^")
            }],
            V15,
        );
        assert!(out.is_empty());
        assert!(stats.dropped.is_empty());
    }

    #[test]
    fn third_party_and_first_party_load_type() {
        let third = NetworkRule {
            party: Party::Third,
            ..net("||t.com/x")
        };
        let first = NetworkRule {
            party: Party::First,
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        check(
            &[third, first],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"],"load-type":["third-party"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com/x","resource-type":["document"],"load-type":["third-party"],"load-context":["child-frame"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"load-type":["first-party"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn strict_party_blocks_are_dropped_and_exceptions_widen() {
        let strict = NetworkRule {
            party: Party::StrictThird,
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&strict), V15),
            ["dnr:strict-party"]
        );
        let widened = NetworkRule {
            party: Party::StrictThird,
            types: RT::SCRIPT,
            ..exc("@@||t.com^")
        };
        check(
            std::slice::from_ref(&widened),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn match_case_sets_case_sensitive_flag() {
        check(
            &[NetworkRule {
                match_case: true,
                types: RT::SCRIPT,
                ..net("/Ads[0-9]+\\.js/")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"Ads[0-9]+\\.js","url-filter-is-case-sensitive":true,"resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn important_block_uses_its_own_tier() {
        let rule = NetworkRule {
            important: true,
            types: RT::SCRIPT,
            ..net("||x.com^")
        };
        let out = check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
        assert_eq!(tiers(&out), [Tier::ImportantBlock]);
    }

    #[test]
    fn exception_is_ignore_previous_at_exception_tier() {
        let out = check(
            &[NetworkRule {
                types: RT::SCRIPT,
                ..exc("@@||x.com^")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        assert_eq!(tiers(&out), [Tier::Exception]);
    }

    #[test]
    fn exception_with_no_types_uses_default_set() {
        let out = check(
            &[exc("@@||x.com/x")],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/x","resource-type":["image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/x","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        assert_eq!(tiers(&out), [Tier::Exception, Tier::Exception]);
    }

    #[test]
    fn redirect_block_is_native_and_rule_only_is_dropped() {
        let native = NetworkRule {
            action: NetworkAction::Redirect {
                resource: "noop.js".into(),
                rule_only: false,
            },
            types: RT::SCRIPT,
            ..net("||x.com^")
        };
        check(
            std::slice::from_ref(&native),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
        let rule_only = NetworkRule {
            action: NetworkAction::Redirect {
                resource: "noop.js".into(),
                rule_only: true,
            },
            ..net("||x.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&rule_only), V15),
            ["dnr:redirect-rule"]
        );
    }

    #[test]
    fn non_native_actions_are_dropped_including_exceptions() {
        let cases = [
            (
                NetworkAction::RemoveParam(Some("utm_source".into())),
                "dnr:removeparam",
            ),
            (
                NetworkAction::Csp(Some("script-src 'none'".into())),
                "dnr:csp",
            ),
            (
                NetworkAction::Permissions(Some("camera=()".into())),
                "dnr:permissions",
            ),
            (
                NetworkAction::Other {
                    option: "urlskip".into(),
                    value: Some("x".into()),
                },
                "dnr:urlskip",
            ),
        ];
        for (action, reason) in cases {
            let block = NetworkRule {
                action: action.clone(),
                ..net("||x.com^")
            };
            let except = NetworkRule {
                action,
                ..exc("@@||x.com^")
            };
            assert_eq!(drop_reason(std::slice::from_ref(&block), V15), [reason]);
            assert_eq!(drop_reason(std::slice::from_ref(&except), V15), [reason]);
        }
    }

    #[test]
    fn domain_include_becomes_if_domain_with_subdomains() {
        check(
            &[NetworkRule {
                from: list(&["a.com", "b.org"], &[]),
                types: RT::SCRIPT,
                ..net("||t.com^")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com","*b.org"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn domains_are_anchored_top_urls_from_safari_15() {
        let rule = NetworkRule { from: list(&["a.com"], &["b.a.com"]), ..exc("@@||t.com^$script") };
        let (old, _) = run(std::slice::from_ref(&rule), V14);
        assert!(json(&old).contains(r#""if-domain":["*a.com"]"#), "{}", json(&old));
        let (new, _) = run(std::slice::from_ref(&rule), V15);
        assert!(json(&new).contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#), "{}", json(&new));
        let block = NetworkRule { from: list(&[], &["a.com"]), types: RT::SCRIPT, ..net("||t.com^") };
        let (new, _) = run(&[block], V15);
        assert!(json(&new).contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#), "{}", json(&new));
    }

    #[test]
    fn domain_lists_in_different_top_forms_do_not_merge() {
        // At Safari 15 an ASCII list is written as if-top-url and a non-ASCII
        // one as if-domain. The two have the same base, but must stay apart.
        let ascii = NetworkRule { from: list(&["a.com"], &[]), types: RT::SCRIPT, ..net("||t.com^") };
        let unicode = NetworkRule { from: list(&["bücher.de"], &[]), types: RT::SCRIPT, ..net("||t.com^") };
        let (out, _) = run(&[ascii, unicode], V15);
        let out = json(&out);
        assert_eq!(out.matches(r#""trigger""#).count(), 2, "{out}");
        assert!(out.contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]"]"#), "{out}");
        assert!(out.contains(r#""if-domain":["*bücher.de"]"#), "{out}");
    }

    #[test]
    fn domain_exclude_becomes_unless_domain() {
        check(
            &[NetworkRule {
                from: list(&[], &["a.com"]),
                types: RT::SCRIPT,
                ..net("||t.com^")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-domain":["*a.com"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn include_plus_exclude_drops_block_and_widens_exception() {
        let block = NetworkRule {
            from: list(&["a.com"], &["b.a.com"]),
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&block), V15),
            ["dnr:domain"]
        );
        let except = NetworkRule {
            from: list(&["a.com"], &["b.a.com"]),
            types: RT::SCRIPT,
            ..exc("@@||t.com^")
        };
        check(
            std::slice::from_ref(&except),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn entity_domain_uses_if_top_url() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![DomainMatcher::Entity("google".into())],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn mixed_include_unifies_into_one_if_top_url_trigger() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![
                    DomainMatcher::Hostname("a.com".into()),
                    DomainMatcher::Entity("google".into()),
                ],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        let (out, _) = run(std::slice::from_ref(&rule), V15);
        assert_eq!(out.len(), 1);
        let text = json(&out);
        assert!(text.contains(r#""if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]"#), "{text}");
    }

    #[test]
    fn entity_domains_are_gated_by_version() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![DomainMatcher::Entity("google".into())],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&rule), V14),
            ["dnr:domain"]
        );
    }

    #[test]
    fn regex_domain_include_uses_if_top_url() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![DomainMatcher::Regex("^ads\\d+".into())],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        let (out, stats) = run(std::slice::from_ref(&rule), V15);
        assert!(stats.dropped.is_empty());
        assert!(
            json(&out).contains(r#""if-top-url":["^[^:]+://ads[0-9]+[^/:?#]*[/:?#]"]"#),
            "{}",
            json(&out)
        );
    }

    #[test]
    fn regex_domain_that_cannot_translate_drops_the_block() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![DomainMatcher::Regex("(?=a)b".into())],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&rule), V15),
            ["dnr:domain"]
        );
    }

    #[test]
    fn exception_with_unconvertible_domain_widens_to_no_condition() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![DomainMatcher::Regex("(?=a)b".into())],
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..exc("@@||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn to_hostnames_fold_into_url_filters() {
        let rule = NetworkRule {
            to: DomainList {
                include: hosts(&["tracker.com", "t2.net"]),
                exclude: vec![],
            },
            types: RT::SCRIPT,
            ..net("*")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?tracker\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t2\\.net[/:?#]","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
        // `@@*$script,to=tracker.com|t2.net` lifts those hosts' scripts, not
        // every script.
        check(
            &[NetworkRule { exception: true, ..rule }],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?tracker\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t2\\.net[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn to_with_a_specific_pattern_is_dropped_for_blocks() {
        let rule = NetworkRule {
            to: list(&["tracker.com"], &[]),
            ..net("/ads/")
        };
        assert_eq!(drop_reason(std::slice::from_ref(&rule), V15), ["dnr:to"]);
        let except = NetworkRule {
            to: list(&["tracker.com"], &[]),
            types: RT::SCRIPT,
            ..exc("@@/ads/")
        };
        check(
            std::slice::from_ref(&except),
            V15,
            r#"[{"trigger":{"url-filter":"ads","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn denyallow_method_and_runtime_options_drop_blocks() {
        let deny = NetworkRule {
            denyallow: vec!["cdn.com".into()],
            ..net("||x.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&deny), V15),
            ["dnr:denyallow"]
        );
        let method = NetworkRule {
            method: MethodList {
                include: vec!["POST".into()],
                exclude: vec![],
            },
            ..net("||x.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&method), V15),
            ["dnr:method"]
        );
        let runtime = NetworkRule {
            runtime_only_options: vec!["cname".into()],
            ..net("||x.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&runtime), V15),
            ["dnr:runtime-option"]
        );
    }

    #[test]
    fn exceptions_ignore_denyallow_method_and_runtime_options() {
        let rules = [
            NetworkRule {
                denyallow: vec!["cdn.com".into()],
                types: RT::SCRIPT,
                ..exc("@@||x.com^")
            },
            NetworkRule {
                method: MethodList {
                    include: vec!["POST".into()],
                    exclude: vec![],
                },
                types: RT::SCRIPT,
                ..exc("@@||x.com^")
            },
            NetworkRule {
                runtime_only_options: vec!["ipaddress".into()],
                types: RT::SCRIPT,
                ..exc("@@||x.com^")
            },
        ];
        let (out, stats) = run(&rules, V15);
        assert!(stats.dropped.is_empty());
        // The three exceptions differ only in options that are ignored, so
        // they collapse to one rule.
        assert_eq!(out.len(), 1);
    }

    #[test]
    fn match_all_denyallow_is_a_block_plus_exceptions() {
        let rule = NetworkRule {
            types: RT::SCRIPT,
            party: Party::Third,
            from: list(&["s.com"], &[]),
            denyallow: vec!["a.net".into(), "b.com".into()],
            ..net("*")
        };
        let (out, stats) = run(std::slice::from_ref(&rule), V15);
        assert!(stats.dropped.is_empty());
        // Ahead of every other block, so the exclusions lift only this one.
        assert_eq!(tiers(&out), [Tier::DenyallowBlock, Tier::DenyallowException, Tier::DenyallowException]);
        // A `$genericblock` exception there would lift the block on its page.
        let generic = NetworkRule { scope: ExceptionScope::GENERICBLOCK, ..exc("@@||sub.s.com^$genericblock") };
        let out_generic = run(&[rule.clone(), generic], V15).0;
        assert_eq!(tiers(&out_generic)[..3], [Tier::Block, Tier::Exception, Tier::Exception]);
        assert!(out
            .iter()
            .all(|t| t.rule.trigger.if_top_url == host_top_url("*s.com").map(|u| vec![u])));
    }

    #[test]
    fn cname_exception_lifts_nothing() {
        let cname = NetworkRule {
            runtime_only_options: vec!["cname".into()],
            ..exc("@@||google.*^")
        };
        let (out, stats) = run(&[net("||mail-ads.google.com^"), cname], V15);
        assert_eq!(out.len(), 2);
        assert!(out.iter().all(|t| matches!(t.rule.action, crate::webkit::WkAction::Block)));
        assert_eq!(stats.dropped.get("dnr:cname-exception"), Some(&1));
    }

    #[test]
    fn host_only_pattern_as_page_condition_for_document_exception() {
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            ..exc("@@||example.org^$document")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        let out = run(std::slice::from_ref(&rule), V15).0;
        assert_eq!(tiers(&out), [Tier::DocumentException]);
    }

    #[test]
    fn document_exception_without_pattern_matches_everything() {
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            ..exc("@@$document")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*"},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn document_exception_with_path_uses_if_top_url() {
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            ..exc("@@||example.org/news^$document")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?example\\.org/news[^a-zA-Z0-9_.%-]","^[a-z]+://([a-z0-9._-]+\\.)?example\\.org/news$"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn generichide_exception_uses_generic_hide_tier() {
        let rule = NetworkRule {
            scope: ExceptionScope::GHIDE,
            ..exc("@@||example.org^$generichide")
        };
        let out = check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        assert_eq!(tiers(&out), [Tier::GenericHideException]);
    }

    #[test]
    fn elemhide_and_specifichide_use_elemhide_tier() {
        for scope in [ExceptionScope::EHIDE, ExceptionScope::SHIDE] {
            let rule = NetworkRule {
                scope,
                ..exc("@@||example.org^$elemhide")
            };
            let out = check(
                std::slice::from_ref(&rule),
                V15,
                r#"[{"trigger":{"url-filter":".*","if-domain":["*example.org"]},"action":{"type":"ignore-previous-rules"}}]"#,
            );
            assert_eq!(tiers(&out), [Tier::ElemHideException]);
        }
    }

    #[test]
    fn page_exception_with_request_types_keeps_both_halves() {
        // EasyList ships `@@||jokerly.com/Okidak/vastChecker.htm$document,subdocument`.
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            types: RT::DOC | RT::FRAME,
            ..exc("@@||jokerly.com/v.htm$document,subdocument")
        };
        let out = check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?jokerly\\.com/v\\.htm"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?jokerly\\.com/v\\.htm","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        assert_eq!(tiers(&out), [Tier::DocumentException, Tier::Exception]);
    }

    #[test]
    fn page_exception_intersects_host_prefix_and_drops_excludes() {
        // uBO Quick Fixes ships `@@||shrink.$ghide,domain=shrink.icu|shrink.yt`.
        let prefix = NetworkRule {
            scope: ExceptionScope::GHIDE,
            from: list(&["shrink.icu", "other.com"], &["a.shrink.icu"]),
            ..exc("@@||shrink.$ghide")
        };
        let host = NetworkRule {
            scope: ExceptionScope::EHIDE,
            from: list(&[], &["y.com"]),
            ..exc("@@||x.com^$elemhide")
        };
        check(
            &[prefix, host],
            V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*shrink.icu"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":".*","if-domain":["*x.com"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
        // Either half alone would hand the exception to far more pages.
        let google = NetworkRule {
            scope: ExceptionScope::DOC,
            from: list(&["google.com"], &[]),
            ..exc("@@http://adsense.google.$document")
        };
        assert_eq!(drop_reason(&[google], V15), ["dnr:scope-domain-intersection"]);
    }

    #[test]
    fn unsupported_page_condition_does_not_disable_hiding_everywhere() {
        let rule = NetworkRule {
            scope: ExceptionScope::GHIDE,
            ..exc("@@/news/$generichide")
        };
        assert_eq!(drop_reason(&[rule], V14), ["dnr:unscoped-exception"]);
    }

    #[test]
    fn genericblock_is_one_ignore_between_generic_and_specific_blocks() {
        let genericblock = NetworkRule {
            scope: ExceptionScope::GENERICBLOCK,
            ..exc("@@||x.com^$genericblock")
        };
        let generic = NetworkRule { types: RT::SCRIPT, ..net("/ads.js") };
        let specific = NetworkRule { types: RT::SCRIPT, from: list(&["y.com"], &[]), ..net("/ads.js") };
        let (out, _) = run(&[generic, genericblock, specific], V15);
        // The generic block keeps no unless-domain: that copy on every generic
        // block crashed WebKit's compiler (Safari ContentBlockerLoader).
        assert_eq!(
            json(&out),
            as_written(r#"[{"trigger":{"url-filter":"/ads\\.js","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","raw","media"],"if-domain":["*x.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"/ads\\.js","resource-type":["script"],"if-domain":["*y.com"]},"action":{"type":"block"}}]"#, V15)
        );
        assert_eq!(tiers(&out), [Tier::GenericBlock, Tier::GenericBlockException, Tier::Block]);
        let scoped = NetworkRule {
            scope: ExceptionScope::GHIDE,
            ..net("||x.com^$generichide")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&scoped), V15),
            ["dnr:scope-on-block"]
        );
    }

    /// uBO stores a filter per type and, for `*$domain=a|b`, per page
    /// hostname; a badfilter removes the pieces it shares and no others.
    #[test]
    fn badfilter_cancels_the_types_and_origins_it_names() {
        let bad = |r: NetworkRule| NetworkRule { badfilter: true, ..r };
        let typed = |t| NetworkRule { types: t, ..net("||ads.com^") };
        let (out, _) = run(&[typed(RT::SCRIPT | RT::IMAGE), bad(typed(RT::SCRIPT))], V15);
        assert_eq!(json(&out), r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com[/:?#]","resource-type":["image"]},"action":{"type":"block"}}]"#);
        let origin = |d: &[&str]| NetworkRule {
            types: RT::SCRIPT,
            party: Party::Third,
            from: list(d, &[]),
            ..net("*")
        };
        let (out, _) = run(&[origin(&["a.com", "b.com", "c.com"]), bad(origin(&["b.com"]))], V15);
        assert_eq!(json(&out), as_written(r#"[{"trigger":{"url-filter":".*","resource-type":["script"],"load-type":["third-party"],"if-domain":["*a.com","*c.com"]},"action":{"type":"block"}}]"#, V15));
        // A typeless badfilter cancels a typed filter's network types only.
        let (out, _) = run(&[typed(RT::all().difference(RT::POPUP | RT::POPUNDER)), bad(typed(RT::empty()))], V15);
        assert_eq!(json(&out), r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?ads\\.com[/:?#]","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"block"}}]"#);
    }

    #[test]
    fn badfilter_cancels_identical_filter_only() {
        let block = NetworkRule {
            types: RT::SCRIPT,
            ..net("||ads.com^")
        };
        let bad = NetworkRule {
            badfilter: true,
            types: RT::SCRIPT,
            ..net("||ads.com^")
        };
        let rules = [
            NetworkRule {
                types: RT::SCRIPT,
                ..net("||ads.com^")
            },
            bad.clone(),
            block,
        ];
        let (out, stats) = run(&rules, V15);
        assert!(out.is_empty());
        assert!(stats.dropped.is_empty());
        let other = NetworkRule {
            types: RT::IMAGE,
            ..net("||ads.com^")
        };
        let (out, _) = run(&[other, bad], V15);
        assert_eq!(out.len(), 1);
    }

    #[test]
    fn badfilter_is_global_and_respects_exception_flag() {
        let bad = NetworkRule {
            badfilter: true,
            types: RT::SCRIPT,
            ..exc("@@||ads.com^")
        };
        let rules = [
            NetworkRule {
                types: RT::SCRIPT,
                ..net("||ads.com^")
            },
            NetworkRule {
                types: RT::SCRIPT,
                ..exc("@@||ads.com^")
            },
            bad,
        ];
        let (out, _) = run(&rules, V15);
        assert_eq!(out.len(), 1);
        assert_eq!(tiers(&out), [Tier::GenericBlock]);
    }

    #[test]
    fn identical_rules_are_deduplicated() {
        let rule = NetworkRule {
            types: RT::SCRIPT,
            ..net("||x.com^")
        };
        let (out, _) = run(&[rule.clone(), rule], V15);
        assert_eq!(out.len(), 1);
    }

    #[test]
    fn blocks_differing_only_in_if_domain_are_merged() {
        let a = NetworkRule {
            from: list(&["a.com"], &[]),
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        let b = NetworkRule {
            from: list(&["b.com"], &[]),
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        check(
            &[a, b],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"if-domain":["*a.com","*b.com"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn blocks_a_later_bare_host_block_covers_are_dropped() {
        let scoped = |s: &str| NetworkRule { from: list(&["a.com"], &[]), ..net(s) };
        let rules = [
            net("||ads.x.com^"),
            NetworkRule { types: RT::SCRIPT, ..net("||x.com/path") },
            NetworkRule { party: Party::Third, ..net("||cdn.x.com:8080/") },
            // An earlier tier than the bare block: a `$genericblock` sits between.
            scoped("||ads.x.com^"),
            // Not at a label of x.com, or not ending the host.
            net("||ads.xx.com^"),
            net("||ads.x.com.evil.net^"),
            net("||ads.x.com"),
            net("||x.com^"),
            net("||x.com^"),
            // An important bare block also covers scoped blocks.
            scoped("||ads.y.com^"),
            NetworkRule { important: true, ..net("||y.com^") },
            // Only a bare block covers.
            net("||ads.z.com^"),
            NetworkRule { party: Party::Third, ..net("||z.com^") },
        ];
        let (out, _) = run(&rules, V26);
        let kept: Vec<_> = out.iter().map(|t| (t.tier, t.rule.trigger.url_filter.replace("^[a-z]+://([a-z0-9._-]+\\.)?", ""))).collect();
        assert_eq!(
            kept,
            [
                (Tier::Block, r"ads\.x\.com[/:?#]".into()),
                (Tier::GenericBlock, r"ads\.xx\.com[/:?#]".into()),
                (Tier::GenericBlock, r"ads\.x\.com\.evil\.net[/:?#]".into()),
                (Tier::GenericBlock, r"ads\.x\.com".into()),
                (Tier::GenericBlock, r"x\.com[/:?#]".into()),
                (Tier::ImportantBlock, r"y\.com[/:?#]".into()),
                (Tier::GenericBlock, r"ads\.z\.com[/:?#]".into()),
                (Tier::GenericBlock, r"z\.com[/:?#]".into()),
            ]
        );
        // Bare untyped ||x.com^ must never subsume explicit ||x.com^$document.
        let doc_and_bare = [
            NetworkRule { types: RT::DOC, ..net("||x.com^") },
            net("||x.com^"),
        ];
        let (doc_out, _) = run(&doc_and_bare, V26);
        assert_eq!(doc_out.len(), 2, "bare untyped host must not drop $document rule");
    }

    #[test]
    fn merge_keeps_tiers_apart() {
        let block = NetworkRule {
            from: list(&["a.com"], &[]),
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        let except = NetworkRule {
            from: list(&["b.com"], &[]),
            types: RT::SCRIPT,
            ..exc("@@||t.com^")
        };
        let (out, _) = run(&[block, except], V15);
        assert_eq!(tiers(&out), [Tier::Block, Tier::Exception]);
    }

    #[test]
    fn unsupported_action_and_no_types_on_block_report_reasons() {
        assert_eq!(
            drop_reason(
                &[NetworkRule {
                    types: RT::WEBRTC,
                    ..net("||x.com^")
                }],
                V15
            ),
            ["dnr:type"]
        );
        assert_eq!(
            drop_reason(
                &[NetworkRule {
                    types: RT::FRAME,
                    ..net("||x.com^")
                }],
                V13
            ),
            ["dnr:document-needs-safari-15"]
        );
    }

    #[test]
    fn match_all_pattern_with_no_conditions_is_every_request() {
        check(
            &[NetworkRule {
                types: RT::IMAGE,
                ..net("*")
            }],
            V15,
            r#"[{"trigger":{"url-filter":".*","resource-type":["image"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn left_anchor_and_right_anchor_patterns() {
        check(
            &[NetworkRule {
                types: RT::IMAGE,
                ..net("|https://cdn.com/a.gif|")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"^https://cdn\\.com/a\\.gif$","resource-type":["image"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn separator_and_wildcard_patterns() {
        check(
            &[NetworkRule {
                types: RT::IMAGE,
                ..net("banner^*.gif")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"banner[^a-zA-Z0-9_.%-].*\\.gif","resource-type":["image"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn untranslatable_regex_cannot_cancel_unrelated_blocks() {
        let block = NetworkRule {
            types: RT::SCRIPT,
            ..net("/(?=a)b/")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&block), V15),
            ["dnr:url-filter"]
        );
        let except = NetworkRule {
            types: RT::SCRIPT,
            ..exc("@@/(?=a)b/")
        };
        assert_eq!(drop_reason(&[except], V15), ["dnr:url-filter"]);
        for rule in [
            NetworkRule { to: DomainList { include: vec![], exclude: hosts(&["except.org"]) }, ..exc("@@*") },
            NetworkRule { from: DomainList { include: vec![DomainMatcher::Regex("(?=a)b".into())], exclude: vec![] }, ..exc("@@*") },
            NetworkRule { scope: ExceptionScope::DOC, ..exc("@@/(?=a)b/") },
            NetworkRule { party: Party::StrictThird, ..exc("@@*") },
            NetworkRule { party: Party::Third, scope: ExceptionScope::DOC, ..exc("@@*") },
        ] {
            assert_eq!(drop_reason(&[rule], V15), ["dnr:unscoped-exception"]);
        }
    }

    #[test]
    fn regex_pattern_translates_digit_class() {
        // The class gets the filter its own WebKit NFA (`regex::apart`).
        check(
            &[NetworkRule {
                types: RT::SCRIPT,
                ..net("/ads\\d{2}\\.js/")
            }],
            V15,
            r#"[{"trigger":{"url-filter":"a*ads[0-9][0-9]\\.js","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn tiers_follow_block_important_and_exception_order() {
        let rules = [
            net("||x.com/a"),
            NetworkRule {
                important: true,
                ..net("||y.com/a")
            },
            exc("@@||x.com/ok"),
        ];
        let (out, _) = run(&rules, V15);
        assert_eq!(
            tiers(&out),
            [
                Tier::GenericBlock,
                Tier::GenericBlock,
                Tier::ImportantBlock,
                Tier::ImportantBlock,
                Tier::Exception,
                Tier::Exception
            ]
        );
    }

    #[test]
    fn same_rule_on_safari_26_matches_15() {
        let rule = NetworkRule {
            types: RT::SCRIPT,
            ..net("||x.com^")
        };
        let (a, _) = run(std::slice::from_ref(&rule), V15);
        let (b, _) = run(std::slice::from_ref(&rule), V26);
        assert_eq!(json(&a), json(&b));
    }

    #[test]
    fn entity_exclude_on_block_uses_unless_top_url() {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![],
                exclude: vec![DomainMatcher::Entity("google".into())],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#,
        );
    }

    fn mixed_exclude(types: RT, exception: bool) -> NetworkRule {
        let rule = NetworkRule {
            from: DomainList {
                include: vec![],
                exclude: vec![DomainMatcher::Hostname("a.com".into()), DomainMatcher::Entity("google".into())],
            },
            types,
            ..net("||t.com^")
        };
        NetworkRule { exception, ..rule }
    }

    /// A hostname and an entity exclusion together are one `unless-top-url`,
    /// so the block is kept, and an exception keeps both of them.
    #[test]
    fn mixed_exclude_on_block_uses_one_unless_top_url() {
        check(
            &[mixed_exclude(RT::SCRIPT, false)],
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?t\\.com[/:?#]","resource-type":["script"],"unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"block"}}]"#,
        );
        let (out, _) = run(&[mixed_exclude(RT::SCRIPT, true)], V15);
        let text = json(&out);
        assert!(text.contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?google"#), "{text}");
    }

    /// Below Safari 15 a block with both kinds stays dropped, and so does one
    /// whose hostname is not ASCII.
    #[test]
    fn mixed_exclude_needs_safari_15_and_ascii_hosts() {
        assert_eq!(drop_reason(&[mixed_exclude(RT::SCRIPT, false)], V14), ["dnr:domain"]);
        let idn = NetworkRule {
            from: DomainList {
                include: vec![],
                exclude: vec![DomainMatcher::Hostname("bücher.de".into()), DomainMatcher::Entity("google".into())],
            },
            types: RT::SCRIPT,
            ..net("||t.com^")
        };
        assert_eq!(drop_reason(&[idn], V15), ["dnr:domain"]);
    }

    #[test]
    fn exception_with_left_anchor_and_match_case() {
        let rule = NetworkRule {
            match_case: true,
            types: RT::IMAGE,
            ..exc("@@|https://cdn.net/ok.gif")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^https://cdn\\.net/ok\\.gif","url-filter-is-case-sensitive":true,"resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn exception_to_redirect_is_ignore_previous() {
        let rule = NetworkRule {
            action: NetworkAction::Redirect {
                resource: "noop.js".into(),
                rule_only: false,
            },
            types: RT::SCRIPT,
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn exception_with_denyallow_drops_only_the_option() {
        let rule = NetworkRule {
            denyallow: vec!["cdn.com".into()],
            types: RT::IMAGE,
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn exception_to_a_block_domain_with_exclude_widens_to_include() {
        let rule = NetworkRule {
            from: list(&["a.com"], &["b.a.com"]),
            types: RT::IMAGE,
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"],"if-domain":["*a.com"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn subdocument_exception_on_safari_14_is_a_no_op() {
        let rule = NetworkRule {
            types: RT::FRAME,
            ..exc("@@||x.com^")
        };
        let (out, stats) = run(std::slice::from_ref(&rule), V14);
        assert!(out.is_empty());
        assert!(stats.dropped.is_empty());
    }

    #[test]
    fn ping_default_block_on_safari_13_skips_ping() {
        let rule = NetworkRule {
            types: RT::PING | RT::IMAGE,
            ..net("||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V13,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"]},"action":{"type":"block"}}]"#,
        );
    }

    #[test]
    fn important_exception_ordering_against_block() {
        let rules = [
            NetworkRule {
                types: RT::SCRIPT,
                ..net("||x.com^")
            },
            NetworkRule {
                types: RT::SCRIPT,
                ..exc("@@||x.com/ok")
            },
            NetworkRule {
                types: RT::SCRIPT,
                important: true,
                ..net("||x.com/bad")
            },
        ];
        let out = check(
            &rules,
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"block"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/ok","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com/bad","resource-type":["script"]},"action":{"type":"block"}}]"#,
        );
        assert_eq!(
            tiers(&out),
            [Tier::GenericBlock, Tier::Exception, Tier::ImportantBlock]
        );
    }

    #[test]
    fn document_block_on_safari_14_is_dropped() {
        let rule = NetworkRule {
            types: RT::DOC,
            ..net("||x.com^")
        };
        assert_eq!(
            drop_reason(std::slice::from_ref(&rule), V14),
            ["dnr:document-needs-safari-15"]
        );
    }

    #[test]
    fn third_party_exception_keeps_load_type() {
        let rule = NetworkRule {
            party: Party::Third,
            types: RT::IMAGE,
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image"],"load-type":["third-party"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn exception_with_negated_type_drops_it_from_default() {
        let rule = NetworkRule {
            negated_types: RT::FRAME | RT::XHR,
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["image","style-sheet","script","font","media","ping","websocket","other"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn all_types_exception_keeps_documents_in_one_trigger() {
        let rule = NetworkRule {
            types: RT::all(),
            ..exc("@@||x.com^")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["document","image","style-sheet","script","font","raw","media"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn document_exception_with_domain_list_uses_if_domain() {
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            from: list(&["news.com"], &[]),
            ..exc("@@$document")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-domain":["*news.com"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn document_exception_intersects_pattern_and_from_domains() {
        let rule = NetworkRule {
            scope: ExceptionScope::DOC,
            from: list(&["shop.example.com"], &[]),
            ..exc("@@||example.com^$document")
        };
        let (out, _) = run(&[rule], V15);
        assert_eq!(
            out[0].rule.trigger.if_top_url,
            host_top_url("*shop.example.com").map(|u| vec![u])
        );
    }

    #[test]
    fn generichide_exception_with_entity_uses_if_top_url() {
        let rule = NetworkRule {
            scope: ExceptionScope::GHIDE,
            from: DomainList {
                include: vec![DomainMatcher::Entity("google".into())],
                exclude: vec![],
            },
            ..exc("@@$generichide")
        };
        check(
            std::slice::from_ref(&rule),
            V15,
            r#"[{"trigger":{"url-filter":".*","if-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?google\\.(com?\\.)?[^:/.]+[/:?#]"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    #[test]
    fn badfilter_leaves_unrelated_exception_in_place() {
        let rules = [
            NetworkRule {
                types: RT::SCRIPT,
                ..exc("@@||x.com^")
            },
            NetworkRule {
                types: RT::SCRIPT,
                badfilter: true,
                ..net("||x.com^")
            },
        ];
        check(
            &rules,
            V15,
            r#"[{"trigger":{"url-filter":"^[a-z]+://([a-z0-9._-]+\\.)?x\\.com[/:?#]","resource-type":["script"]},"action":{"type":"ignore-previous-rules"}}]"#,
        );
    }

    /// Shapes covering every url-filter, top-url and domain form the compiler
    /// emits, in both block and exception forms.
    fn corpus() -> Vec<NetworkRule> {
        let patterns = [
            "||ads.com^",
            "||ads.com/x^*.js|",
            "|https://cdn.net/a.gif",
            "/banner\\d{2,4}\\.js/",
            "/^(?:ab|cd)$/",
            "ads^",
            "*",
            "||xn--bcher-kva.example^",
            "/a{3}[\\w.-]+(\\/x)?$/",
            "/(?=a)b/",
        ];
        let types = [
            RT::empty(),
            RT::SCRIPT,
            RT::DOC,
            RT::FRAME,
            RT::POPUP,
            RT::IMAGE
                | RT::CSS
                | RT::FONT
                | RT::MEDIA
                | RT::PING
                | RT::XHR
                | RT::OTHER
                | RT::OBJECT
                | RT::WEBSOCKET,
            RT::all(),
        ];
        let domains = [
            DomainList::default(),
            list(&["a.com", "b.org"], &[]),
            list(&[], &["a.com"]),
            list(&["a.com"], &["b.a.com"]),
            DomainList {
                include: vec![DomainMatcher::Entity("google".into())],
                exclude: vec![],
            },
            DomainList {
                include: vec![DomainMatcher::Regex("^ads\\d+".into())],
                exclude: vec![],
            },
            DomainList {
                include: vec![],
                exclude: vec![
                    DomainMatcher::Entity("google".into()),
                    DomainMatcher::Regex("cdn$".into()),
                ],
            },
            DomainList {
                include: vec![
                    DomainMatcher::Hostname("a.com".into()),
                    DomainMatcher::Entity("google".into()),
                ],
                exclude: vec![],
            },
        ];
        let mut out = Vec::new();
        for p in patterns {
            for t in &types {
                for d in &domains {
                    for party in [Party::Any, Party::First, Party::Third, Party::StrictFirst] {
                        for exception in [false, true] {
                            for match_case in [false, true] {
                                out.push(NetworkRule {
                                    exception,
                                    match_case,
                                    party,
                                    types: *t,
                                    from: d.clone(),
                                    ..net(p)
                                });
                            }
                        }
                    }
                    for scope in [
                        ExceptionScope::DOC,
                        ExceptionScope::GHIDE,
                        ExceptionScope::EHIDE,
                        ExceptionScope::SHIDE,
                    ] {
                        out.push(NetworkRule {
                            exception: true,
                            scope,
                            from: d.clone(),
                            ..net(p)
                        });
                    }
                }
            }
        }
        out.push(NetworkRule {
            to: list(&["tracker.com"], &[]),
            ..net("*")
        });
        out.push(NetworkRule {
            to: list(&["tracker.com", "t2.net"], &[]),
            types: RT::SCRIPT,
            ..net("*")
        });
        out
    }

    /// Every trigger the corpus produces at every Safari version we gate on is
    /// accepted by the real WebKit compiler (`/tmp/research/bench/wk`). Skipped
    /// when the binary is missing.
    #[test]
    fn webkit_accepts_every_generated_trigger() {
        const WK: &str = "/tmp/research/bench/wk";
        if !std::path::Path::new(WK).exists() {
            eprintln!("skipping: {WK} not found");
            return;
        }
        let mut seen = std::collections::BTreeSet::new();
        for rule in corpus() {
            for v in [V13, V14, V15, V26] {
                for t in run(std::slice::from_ref(&rule), v).0 {
                    seen.insert(to_json(std::slice::from_ref(&t.rule)));
                }
            }
        }
        let body = format!(
            "[{}]",
            seen.iter()
                .map(|r| &r[1..r.len() - 1])
                .collect::<Vec<_>>()
                .join(",")
        );
        let path = std::env::temp_dir().join(format!("wbe-network-wk-{}.json", std::process::id()));
        std::fs::write(&path, body).expect("write rules");
        let output = std::process::Command::new(WK)
            .arg(&path)
            .output()
            .expect("run wk");
        std::fs::remove_file(&path).ok();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            stdout.trim_end().ends_with(" ok"),
            "{} distinct rules: {stdout}",
            seen.len()
        );
    }

    #[cfg(not(debug_assertions))]
    #[test]
    fn seventy_five_thousand_rules_compile_quickly() {
        let rules: Vec<NetworkRule> = (0..75_000u32)
            .map(|i| {
                let host = format!("h{}.example", i % 30_000);
                NetworkRule {
                    types: if i % 3 == 0 { RT::SCRIPT } else { RT::empty() },
                    from: if i % 5 == 0 {
                        list(&["site.com"], &[])
                    } else {
                        DomainList::default()
                    },
                    exception: i % 11 == 0,
                    ..net(&format!("||{host}^"))
                }
            })
            .collect();
        let start = std::time::Instant::now();
        let (out, _) = run(&rules, V15);
        let elapsed = start.elapsed();
        assert!(!out.is_empty());
        assert!(elapsed.as_millis() < 100, "75k rules took {elapsed:?}");
    }
    #[test]
    fn adguard_important_exceptions_follow_important_blocks() {
        let text = "||ads.example^$important\n@@||ads.example^$important";
        let output = crate::compile(&[crate::ListInput { text, trusted: false }], &crate::CompileOptions { safari: SafariVersion::new(18, 0) });
        assert!(output.stats.dropped.is_empty(), "{:?}", output.stats.dropped);
        let rules: serde_json::Value = serde_json::from_str(&crate::webkit::to_json(&output.webkit)).unwrap();
        let arr = rules.as_array().unwrap();
        assert_eq!(arr.len(), 4);
        assert_eq!(arr[0]["action"]["type"], "block");
        assert_eq!(arr[1]["action"]["type"], "block");
        assert_eq!(arr[2]["action"]["type"], "ignore-previous-rules");
        assert_eq!(arr[3]["action"]["type"], "ignore-previous-rules");
    }

    #[test]
    fn negative_lookahead_regex_splits_into_block_and_exception() {
        let text = "/^https:\\/\\/nstatic\\.dcinside\\.com\\/dc\\/event\\/nft_gaejugi\\/(?!nftcon)/$domain=dcinside.com";
        let output = crate::compile(
            &[crate::ListInput { text, trusted: false }],
            &crate::CompileOptions { safari: SafariVersion::new(18, 0) },
        );
        assert!(output.stats.dropped.is_empty(), "{:?}", output.stats.dropped);
        let rules: serde_json::Value = serde_json::from_str(&crate::webkit::to_json(&output.webkit)).unwrap();
        let arr = rules.as_array().unwrap();
        // Untyped rules emit two type triggers (subresources + child-frame document) per side.
        assert_eq!(arr.len(), 4);
        assert!(arr[0..2].iter().all(|r| r["action"]["type"] == "block"));
        assert!(arr[2..4].iter().all(|r| r["action"]["type"] == "ignore-previous-rules"));
        let block_re = ::regex::RegexBuilder::new(arr[0]["trigger"]["url-filter"].as_str().unwrap())
            .case_insensitive(true).build().unwrap();
        let allow_re = ::regex::RegexBuilder::new(arr[2]["trigger"]["url-filter"].as_str().unwrap())
            .case_insensitive(true).build().unwrap();
        let blocked = "https://nstatic.dcinside.com/dc/event/nft_gaejugi/puppy.png";
        let allowed = "https://nstatic.dcinside.com/dc/event/nft_gaejugi/nftcon_01.png";
        assert!(block_re.is_match(blocked) && !allow_re.is_match(blocked));
        assert!(block_re.is_match(allowed) && allow_re.is_match(allowed));
    }

    #[test]
    fn negative_lookahead_with_alternation_and_suffix() {
        let text = concat!(
            "/^https?:\\/\\/www\\.tinnews\\.co\\.kr\\/data\\/tinnews_co_kr\\/banner\\/(?!(favicon\\.ico|2020040642392902))/$domain=tinnews.co.kr\n",
            "/^https:\\/\\/image\\.aladin\\.co\\.kr\\/img\\/banner\\/flash\\/welcome\\/nav\\/(?!181010)[0-9]+_tab/$domain=aladin.co.kr\n",
            "/^https:\\/\\/bad\\.example\\/(?!a(?=b))/$domain=bad.example\n"
        );
        let output = crate::compile(
            &[crate::ListInput { text, trusted: false }],
            &crate::CompileOptions { safari: SafariVersion::new(18, 0) },
        );
        // First two compile; nested positive lookahead inside negative lookahead is dropped cleanly.
        assert_eq!(output.stats.dropped.get("dnr:url-filter").copied(), Some(1));
        let rules: serde_json::Value = serde_json::from_str(&crate::webkit::to_json(&output.webkit)).unwrap();
        let arr = rules.as_array().unwrap();
        // tinnews: 1 block + 2 allows; aladin: 1 block + 1 allow; x2 type triggers each = 10.
        assert_eq!(arr.len(), 10);
        assert_eq!(arr.iter().filter(|r| r["action"]["type"] == "block").count(), 4);
        assert_eq!(arr.iter().filter(|r| r["action"]["type"] == "ignore-previous-rules").count(), 6);
        assert!(arr.iter().all(|r| r["trigger"]["url-filter"].as_str().unwrap() != ".*"));
    }

    #[test]
    fn uritransform_directives_and_doc_exceptions_stay_out_of_content_blocker() {
        let text = concat!(
            "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n",
            "@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n",
            "@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/other/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n"
        );
        let output = crate::compile(
            &[crate::ListInput { text, trusted: false }],
            &crate::CompileOptions { safari: SafariVersion::new(18, 0) },
        );
        // Handled by Safari DNR rather than native content blockers; crucially,
        // `@@...$doc,uritransform` must never emit a page-wide ignore-previous-rules.
        assert_eq!(output.stats.dropped.get("dnr:uritransform").copied(), Some(3));
        let rules: serde_json::Value = serde_json::from_str(&crate::webkit::to_json(&output.webkit)).unwrap();
        assert_eq!(rules.as_array().unwrap().len(), 0);
    }

}
