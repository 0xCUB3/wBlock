//! Cosmetic hides and exceptions to Safari `css-display-none` rules.
//!
//! Model: uBO's cosmetic-filtering.js. A filter's key is its selector plus its
//! `:matches-path()` argument. On a page, every exception applicable to the page
//! removes its key from every hide applicable to the page, generic or specific.
//! Exceptions are resolved here when each page they touch can be expressed
//! natively. Otherwise every hide and exception with that key goes to `runtime`.

use super::{CompileOptions, Emitted, Stats, Tier};
use crate::ast::{CosmeticBody, CosmeticRule, DomainMatcher, HostSet};
use crate::webkit::{SafariVersion, WkResourceType, WkTrigger};
use std::collections::{BTreeSet, HashMap, HashSet};

/// Selectors per emitted rule. AdGuard's Compiler uses the same limit
/// (`MAX_SELECTORS_PER_RULE`).
const GROUP_SIZE: usize = 250;

/// Host part of a url-filter that matches any host.
const ANY_HOST: &str = r"[^/]+";

/// A selector and the `:matches-path()` argument it is scoped to.
type Key<'a> = (&'a str, Option<&'a str>);

pub(super) fn compile(
    rules: &[&CosmeticRule],
    opts: &CompileOptions,
    out: &mut Emitted,
    runtime: &mut Vec<String>,
    stats: &mut Stats,
) {
    let safari = opts.safari;
    // Each rule's verdict and scope depend on the rule alone, so they are
    // worked out in parallel; the rest is in rule order.
    let decided = super::parallel_indices(rules.len(), |i| match &rules[i].body {
        CosmeticBody::Hide(selector) => {
            let verdict = verdict(selector, safari);
            let scope = if verdict == Verdict::Native {
                Scope::of(rules[i])
            } else {
                None
            };
            Some((verdict, scope))
        }
        CosmeticBody::Procedural(_) | CosmeticBody::Style(_) => None,
    });
    let mut runtime_lines = BTreeSet::new();
    let mut entries: Vec<Entry> = decided
        .into_iter()
        .zip(rules)
        .filter_map(|(decided, rule)| match (decided, &rule.body) {
            (Some((Verdict::Invalid, _)), _) => {
                stats.drop("invalid cosmetic selector");
                None
            }
            (Some((_, scope)), CosmeticBody::Hide(selector)) => {
                let key = (selector.as_str(), rule.matches_path.as_deref());
                Some(Entry { rule, key, scope })
            }
            _ => {
                runtime_lines.insert(rule.raw.as_str());
                None
            }
        })
        .collect();
    // Each key's hides, then its exceptions, order within each group does not affect resolution.
    entries.sort_unstable_by(|a, b| (a.key, a.rule.exception).cmp(&(b.key, b.rule.exception)));
    let keys: Vec<&[Entry]> = entries.chunk_by(|a, b| a.key == b.key).collect();
    let resolved_all = super::parallel_indices(keys.len(), |i| {
        let (hs, es) = keys[i].split_at(keys[i].partition_point(|e| !e.rule.exception));
        resolve(hs, es, safari)
    });
    let mut resolved: Vec<(&str, Vec<(Tier, Trigger)>)> = Vec::new();
    for (entries, (triggers, rt_lines)) in keys.into_iter().zip(resolved_all) {
        if !triggers.is_empty() {
            resolved.push((entries[0].key.0, triggers));
        }
        runtime_lines.extend(rt_lines);
    }

    // A specific copy of a generic hide is kept: `$generichide` cancels only
    // the generic one.
    drop(entries);
    let mut groups: HashMap<(Tier, Trigger), Vec<&str>> = HashMap::new();
    for (selector, triggers) in resolved {
        for trigger in triggers {
            groups.entry(trigger).or_default().push(selector);
        }
    }
    // Domain-scoped groups with the same selectors are one rule over the
    // union of their domains.
    let mut domain_groups: HashMap<(Tier, Vec<&str>), Vec<String>> = HashMap::new();
    let mut flat_groups: Vec<((Tier, Trigger), Vec<&str>)> = groups
        .into_iter()
        .filter_map(|((tier, trigger), mut selectors)| {
            selectors.sort_unstable();
            selectors.dedup();
            match trigger {
                Trigger::IfDomain(d) => {
                    domain_groups.entry((tier, selectors)).or_default().extend(d);
                    None
                }
                _ => Some(((tier, trigger), selectors)),
            }
        })
        .collect();
    flat_groups.extend(domain_groups.into_iter().map(|((tier, selectors), mut d)| {
        dedup_star_domains(&mut d);
        ((tier, Trigger::IfDomain(d)), selectors)
    }));
    flat_groups.sort_unstable();
    for ((tier, trigger), selectors) in &flat_groups {
        let wk_trigger = trigger.to_trigger();
        let mut selector_buf = String::new();
        for chunk in selectors.chunks(GROUP_SIZE) {
            selector_buf.clear();
            for (i, sel) in chunk.iter().enumerate() {
                if i > 0 {
                    selector_buf.push(',');
                }
                selector_buf.push_str(sel);
            }
            out.push_css_rule(*tier, &wk_trigger, &selector_buf);
        }
    }

    runtime.extend(runtime_lines.into_iter().map(str::to_string));
}

/// A hide or exception that reached the compiler. `scope: None` means the
/// rule needs the runtime (regex domain, entity exclusion, or a selector Safari
/// cannot take).
struct Entry<'a> {
    rule: &'a CosmeticRule,
    key: Key<'a>,
    scope: Option<Scope<'a>>,
}

/// Domain and path conditions of a rule, split by kind.
#[derive(Clone, Default)]
struct Scope<'a> {
    hosts: Vec<&'a str>,
    entities: Vec<&'a str>,
    excludes: Vec<&'a str>,
    exclude_entities: Vec<&'a str>,
    skip: Vec<&'a str>,
    skip_entities: Vec<&'a str>,
    path: Option<&'a str>,
}

fn split_domains(list: &[DomainMatcher]) -> Option<(Vec<&str>, Vec<&str>)> {
    let (mut hosts, mut entities) = (Vec::new(), Vec::new());
    for matcher in list {
        match matcher {
            DomainMatcher::Hostname(h) if h.is_ascii() => hosts.push(h.as_str()),
            DomainMatcher::Entity(e) if e.is_ascii() => entities.push(e.as_str()),
            _ => return None,
        }
    }
    Some((hosts, entities))
}

impl<'a> Scope<'a> {
    fn of(rule: &'a CosmeticRule) -> Option<Self> {
        let (hosts, entities) = split_domains(&rule.domains.include)?;
        let (excludes, exclude_entities) = split_domains(&rule.domains.exclude)?;
        let (skip, skip_entities) = split_domains(&rule.domains.skip)?;
        Some(Scope { hosts, entities, excludes, exclude_entities, skip, skip_entities, path: rule.matches_path.as_deref() })
    }

    fn is_generic(&self) -> bool { self.hosts.is_empty() && self.entities.is_empty() }
    fn has_excludes(&self) -> bool { !self.excludes.is_empty() || !self.exclude_entities.is_empty() }
    fn has_skip(&self) -> bool { !self.skip.is_empty() || !self.skip_entities.is_empty() }
}

/// One Safari trigger. `Generic`, `Unless`, and `UnlessTopUrl` apply to every
/// page, so they are generic hides. The rest are specific.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
enum Trigger {
    Generic,
    Unless(Vec<String>),
    UnlessTopUrl(Vec<String>),
    IfDomain(Vec<String>),
    Url(String, bool),
}

impl Trigger {
    fn to_trigger(&self) -> WkTrigger {
        let mut trigger = WkTrigger {
            url_filter: ".*".into(),
            ..WkTrigger::default()
        };
        match self {
            Trigger::Generic => return trigger,
            Trigger::Unless(d) => trigger.unless_domain = Some(d.clone()),
            Trigger::UnlessTopUrl(u) => trigger.unless_top_url = Some(u.clone()),
            Trigger::IfDomain(d) => trigger.if_domain = Some(d.clone()),
            Trigger::Url(r, case_sensitive) => {
                trigger.url_filter = r.clone();
                if *case_sensitive {
                    trigger.url_filter_is_case_sensitive = Some(true);
                }
            }
        }
        // A scoped hide only needs checking when a document loads, not on
        // every subresource (wBlock #873).
        trigger.resource_type = Some(vec![WkResourceType::Document]);
        trigger
    }
}

/// Resolves the hides and exceptions of one key into native triggers and any
/// rules that still need the runtime.
fn resolve<'a>(
    hides: &[Entry<'a>],
    exceptions: &[Entry<'a>],
    safari: SafariVersion,
) -> (Vec<(Tier, Trigger)>, Vec<&'a str>) {
    let all_runtime = || (Vec::new(), hides.iter().chain(exceptions).map(|e| e.rule.raw.as_str()).collect());
    if exceptions.iter().any(|e| e.scope.as_ref().is_some_and(|s| s.is_generic() && !s.has_excludes() && !s.has_skip())) {
        return (Vec::new(), Vec::new());
    }

    let mut excepted_hosts: Vec<&'a str> = Vec::new();
    let mut excepted_entities: Vec<&'a str> = Vec::new();
    for exception in exceptions {
        let Some(scope) = exception.scope.as_ref().filter(|s| !s.has_excludes() && !s.has_skip()) else {
            return all_runtime();
        };
        excepted_hosts.extend(&scope.hosts);
        excepted_entities.extend(&scope.entities);
    }

    // uBO compiles a negated domain of a hide as an exception on that domain,
    // so it lifts every hide of the key there. That exception is turned off
    // with the hide on user-excluded (`skip`) sites.
    for hide in hides {
        let Some(scope) = hide.scope.as_ref() else {
            if !hide.rule.domains.exclude.is_empty() {
                return all_runtime();
            }
            continue;
        };
        if !scope.has_skip() {
            excepted_hosts.extend(&scope.excludes);
            excepted_entities.extend(&scope.exclude_entities);
        } else if scope.has_excludes() {
            if !scope.exclude_entities.is_empty() || !scope.skip_entities.is_empty() {
                return all_runtime();
            }
            let skipped: HostSet = scope.skip.iter().collect();
            for host in &scope.excludes {
                if skipped.covers(host) { continue; }
                if skipped.related(host) { return all_runtime(); }
                excepted_hosts.push(*host);
            }
        }
    }

    let excepted: HostSet = excepted_hosts.iter().collect();
    let entity_overlaps = |host: &str| {
        !excepted_entities.is_empty()
            && match crate::registrable_domain(host).and_then(|r| r.split_once('.')) {
                Some((label, _)) => excepted_entities.iter().any(|entity| within(entity, label)),
                None => true,
            }
    };

    let mut triggers = Vec::new();
    let mut runtime_hides = Vec::new();
    let mut generic_done = false;
    for hide in hides {
        let Some(mut scope) = hide.scope.clone() else {
            runtime_hides.push(hide);
            continue;
        };
        let is_plain_generic = scope.is_generic() && !scope.has_skip();
        if scope.is_generic() {
            if is_plain_generic && generic_done {
                continue;
            }
            scope.excludes = excepted_hosts.clone();
            scope.excludes.append(&mut scope.skip);
            scope.exclude_entities = excepted_entities.clone();
            scope.exclude_entities.append(&mut scope.skip_entities);
        } else {
            if scope.has_skip() {
                runtime_hides.push(hide);
                continue;
            }
            scope.excludes.clear();
            scope.exclude_entities.clear();
            if !excepted.is_empty() || !excepted_entities.is_empty() {
                if !scope.entities.is_empty()
                    || scope.hosts.iter().any(|h| !excepted.covers(h) && (excepted.related(h) || entity_overlaps(h)))
                {
                    runtime_hides.push(hide);
                    continue;
                }
                let had_hosts = !scope.hosts.is_empty();
                scope.hosts.retain(|host| !excepted.covers(host));
                if had_hosts && scope.hosts.is_empty() {
                    continue;
                }
            }
        }
        match scope_triggers(&scope, hide.key.0, safari) {
            Some(t) => {
                triggers.extend(t);
                generic_done |= is_plain_generic;
            }
            None => runtime_hides.push(hide),
        }
    }

    if runtime_hides.is_empty() {
        return (triggers, Vec::new());
    }
    if hides.iter().filter(|h| !h.rule.domains.exclude.is_empty()).count()
        > runtime_hides.iter().filter(|h| !h.rule.domains.exclude.is_empty()).count()
    {
        return all_runtime();
    }
    let rt = runtime_hides.into_iter().chain(exceptions).map(|e| e.rule.raw.as_str()).collect();
    (triggers, rt)
}

/// `child` is `parent` or one of its subdomains.
fn within(child: &str, parent: &str) -> bool {
    crate::host_within(child, parent)
}

/// The triggers that express a scope natively, or `None` if Safari cannot.
/// uBO matches entities and `:matches-path()` against each frame's own URL,
/// so those go in the url-filter, which a document load tests against its own
/// URL; `if-top-url` would follow the tab's page instead.
/// Cap on selector + `:matches-path()` bytes copied across per-entity / per-host url-filter triggers.
const MAX_REPEATED_BYTES: usize = 1 << 16;

fn unless_top_urls(hosts: &[&str], entities: &[&str]) -> Option<Vec<String>> {
    let mut urls = Vec::with_capacity(hosts.len() + entities.len());
    for d in domains(hosts) {
        urls.push(super::regex::host_top_url(&d)?);
    }
    let mut entities = entities.to_vec();
    entities.sort_unstable();
    entities.dedup();
    for e in entities {
        urls.extend(super::regex::domain_top_url(&DomainMatcher::Entity(e.to_string()))?);
    }
    urls.sort_unstable();
    urls.dedup();
    Some(urls)
}

fn scope_triggers(scope: &Scope, selector: &str, safari: SafariVersion) -> Option<Vec<(Tier, Trigger)>> {
    let path = scope.path;
    let case_sensitive = path.is_some();
    if scope.is_generic() {
        let trigger = match (path, scope.has_excludes()) {
            (None, false) => Trigger::Generic,
            (None, true) if scope.exclude_entities.is_empty() => Trigger::Unless(domains(&scope.excludes)),
            (None, true) if safari.at_least(15, 0) => {
                Trigger::UnlessTopUrl(unless_top_urls(&scope.excludes, &scope.exclude_entities)?)
            }
            (None, true) => return None,
            (Some(_), false) => Trigger::Url(url_regex(ANY_HOST, path)?, true),
            (Some(_), true) => return None,
        };
        return Some(vec![(Tier::GenericHide, trigger)]);
    }
    let filters = scope.entities.len().saturating_add(path.map_or(0, |_| scope.hosts.len()));
    if filters.saturating_mul(selector.len().saturating_add(path.map_or(0, str::len))) > MAX_REPEATED_BYTES {
        return None;
    }
    let mut out = Vec::new();
    if path.is_none() && !scope.hosts.is_empty() {
        out.push((Tier::SpecificHide, Trigger::IfDomain(domains(&scope.hosts))));
    } else {
        for host in &scope.hosts {
            out.push((Tier::SpecificHide, Trigger::Url(url_regex(&host_regex(host)?, path)?, case_sensitive)));
        }
    }
    for entity in &scope.entities {
        out.push((Tier::SpecificHide, Trigger::Url(url_regex(&entity_regex(entity)?, path)?, case_sensitive)));
    }
    Some(out)
}

fn domains(hosts: &[&str]) -> Vec<String> {
    let mut out: Vec<String> = hosts.iter().map(|h| format!("*{h}")).collect();
    dedup_star_domains(&mut out);
    out
}

/// Sorts, deduplicates, and drops `*sub.a.com` when `*a.com` is already present.
pub(crate) fn dedup_star_domains(domains: &mut Vec<String>) {
    domains.sort_unstable();
    domains.dedup();
    if domains.len() <= 1 {
        return;
    }
    let keep: Vec<bool> = {
        let set: HashSet<&str> = domains
            .iter()
            .filter_map(|d| d.strip_prefix('*'))
            .collect();
        if set.is_empty() {
            return;
        }
        domains
            .iter()
            .map(|d| {
                let Some(host) = d.strip_prefix('*') else {
                    return true;
                };
                !crate::host_labels(host).skip(1).any(|parent| set.contains(parent))
            })
            .collect()
    };
    let mut i = 0;
    domains.retain(|_| {
        let k = keep[i];
        i += 1;
        k
    });
}

/// Host part of a URL pattern matching `host` and its subdomains.
fn host_regex(host: &str) -> Option<String> {
    Some(format!(r"([^/:]+\.)?{}", escape(host)?))
}

/// Host part matching `example.*`: the label, then a single-label suffix or
/// `co.`/`com.` followed by one more label (`co.uk`, `com.au`). Longer public
/// suffixes are not matched.
fn entity_regex(entity: &str) -> Option<String> {
    Some(format!(
        r"([^/:]+\.)?{}\.(com?\.)?[^/:.]+",
        escape(entity)?
    ))
}

/// A url-filter for a host part, optionally with a `:matches-path()`
/// argument. uBO tests the argument against `pathname + search`,
/// case-sensitively and unanchored, so it must match after the host and
/// before any fragment.
fn url_regex(host: &str, path: Option<&str>) -> Option<String> {
    let head = format!(r"^[^:]+://{host}");
    let re = match path {
        None => format!(r"{head}[/:?#]"),
        // The argument may start at the pathname's leading slash.
        Some(path) if path.starts_with('/') => format!(r"{head}(:[^/#]*)?(/[^#]*)?{}", plain_path(path)?),
        Some(path) => format!(r"{head}(:[^/#]*)?/[^#]*{}", plain_path(path)?),
    };
    super::regex::webkit_accepts(&re).then_some(re)
}

/// uBO's `regexFromString` for a plain `:matches-path()` argument, in the
/// url-filter subset Safari accepts. Regex arguments and characters that
/// would need other escaping go to the runtime. A `#` would reach into the
/// fragment, which uBO never tests.
fn plain_path(path: &str) -> Option<String> {
    let regex = path
        .strip_prefix('/')
        .and_then(|rest| rest.rsplit_once('/'))
        .is_some_and(|(body, flags)| !body.is_empty() && flags.chars().all(|c| "imu".contains(c)));
    if regex {
        return None;
    }
    let mut out = String::new();
    for c in path.chars() {
        match c {
            c if c.is_ascii_alphanumeric() || "/-_%=&~,;:'\"<>@! ".contains(c) => out.push(c),
            '.' | '?' | '+' | '*' => {
                out.push('\\');
                out.push(c);
            }
            _ => return None,
        }
    }
    Some(out)
}

/// Escapes a hostname or entity label for a url-filter regex.
fn escape(label: &str) -> Option<String> {
    let mut out = String::new();
    for c in label.chars() {
        match c {
            c if c.is_ascii_alphanumeric() || c == '-' => out.push(c),
            '.' => out.push_str(r"\."),
            _ => return None,
        }
    }
    Some(out)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Verdict {
    /// Plain CSS that this Safari accepts.
    Native,
    /// Valid CSS that this Safari rejects. A JS runtime can still apply it.
    NeedsJs,
    /// Not CSS, or not a selector WebKit knows. Dropped.
    Invalid,
}

/// Checks a selector with the same parser brave/adblock-rust uses for its
/// `css-validation` feature. A selector that only the permissive dialect
/// accepts (`:lang()`, `:dir()`) is valid for JS, so it needs the runtime.
/// Version gates follow AdGuard's CosmeticRule (`:has()` 16.4, `:is()` 14).
fn verdict(selector: &str, safari: SafariVersion) -> Verdict {
    if css::is_plain(selector) {
        return Verdict::Native;
    }
    let needs_canonical = !safari.at_least(16, 4);
    let Some((canonical, js_only)) = css::parse(selector, needs_canonical) else {
        return Verdict::Invalid;
    };
    if js_only {
        return Verdict::NeedsJs;
    }
    if !needs_canonical {
        return Verdict::Native;
    }
    let gated = (canonical.contains(":has(") && !safari.at_least(16, 4))
        || (canonical.contains(":is(") && !safari.at_least(14, 0))
        || (canonical.contains(":where(") && !safari.at_least(14, 0))
        || (canonical.contains(":focus-visible") && !safari.at_least(15, 4));
    if gated {
        Verdict::NeedsJs
    } else {
        Verdict::Native
    }
}

pub(crate) fn valid_selector(selector: &str) -> bool {
    css::is_plain(selector) || css::parse(selector, false).is_some()
}

/// Whether `rule` opens with a CSS selector or at-rule prelude that means the
/// same inside a stylesheet as it does alone, directly followed by `{`.
pub(crate) fn valid_prelude(rule: &str) -> bool {
    css::prelude_len(rule).is_some()
}

mod css {
    use cssparser::{CowRcStr, Delimiter, ParseError, ParserInput, SourceLocation, ToCss, Token};
    use precomputed_hash::PrecomputedHash;
    use selectors::attr::{ParsedAttrSelectorOperation, ParsedCaseSensitivity};
    use selectors::parser::{
        Component, ParseRelative, RelativeSelector, SelectorList, SelectorParseErrorKind,
    };
    use selectors::visitor::SelectorVisitor;
    use std::cell::Cell;
    use std::fmt::{self, Write};

    /// Parses `selector` in the permissive dialect, serializing to canonical CSS
    /// only when `needs_canonical` is true (Safari < 16.4 version gating).
    pub(super) fn parse(selector: &str, needs_canonical: bool) -> Option<(String, bool)> {
        // What gets emitted is the list's own text followed by ` {` or `, `,
        // so the prelude must end cleanly at `selector.len()` with bounded nesting.
        if prelude_len(&format!("{selector}{{}}")) != Some(selector.len()) {
            return None;
        }
        let mut input = ParserInput::new(selector);
        let mut parser = cssparser::Parser::new(&mut input);
        let dialect = DialectParser(Cell::new(false));
        let list = SelectorList::<Impl>::parse(&dialect, &mut parser, ParseRelative::No).ok()?;
        parser.expect_exhausted().ok()?;
        if !list.slice().iter().all(|s| s.visit(&mut WebkitAttributeFlags)) {
            return None;
        }
        let js_only = dialect.0.get();
        if js_only || !needs_canonical {
            return Some((String::new(), js_only));
        }
        let mut out = String::new();
        list.to_css(&mut out).ok()?;
        Some((out, false))
    }

    /// Byte length of the prelude before `{` if well-formed and depth <= 32
    /// (no comments, `{}` blocks, parse errors, or deep bracket nesting).
    pub(super) fn prelude_len(rule: &str) -> Option<usize> {
        fn well_formed(parser: &mut cssparser::Parser, depth: usize) -> bool {
            while let Ok(token) = parser.next_including_whitespace_and_comments() {
                match token {
                    Token::Comment(_) | Token::CurlyBracketBlock => return false,
                    token if token.is_parse_error() => return false,
                    Token::Function(_) | Token::ParenthesisBlock | Token::SquareBracketBlock => {
                        let nested = |p: &mut cssparser::Parser| {
                            Ok::<_, ParseError<()>>(well_formed(p, depth + 1))
                        };
                        if depth >= 32 || !parser.parse_nested_block(nested).unwrap_or(false) {
                            return false;
                        }
                    }
                    _ => {}
                }
            }
            true
        }
        let mut input = ParserInput::new(rule);
        let mut parser = cssparser::Parser::new(&mut input);
        let end = Delimiter::CurlyBracketBlock | Delimiter::Semicolon;
        let prelude = |p: &mut cssparser::Parser| Ok::<_, ParseError<()>>(well_formed(p, 0));
        let ok = parser.parse_until_before(end, prelude).unwrap_or(false);
        let len = parser.position().byte_index();
        (ok && rule[len..].starts_with('{')).then_some(len)
    }

    /// Rejects the CSS attribute `s` (explicit case-sensitive) flag, which
    /// WebKit does not support and would cause it to discard the whole group.
    struct WebkitAttributeFlags;

    impl SelectorVisitor for WebkitAttributeFlags {
        type Impl = Impl;

        fn visit_simple_selector(&mut self, component: &Component<Impl>) -> bool {
            let flag = match component {
                Component::AttributeInNoNamespace { case_sensitivity, .. } => *case_sensitivity,
                Component::AttributeOther(attr) => match attr.operation {
                    ParsedAttrSelectorOperation::WithValue { case_sensitivity, .. } => {
                        case_sensitivity
                    }
                    ParsedAttrSelectorOperation::Exists => return true,
                },
                _ => return true,
            };
            flag != ParsedCaseSensitivity::ExplicitCaseSensitive
        }

        fn visit_relative_selector_list(&mut self, list: &[RelativeSelector<Impl>]) -> bool {
            list.iter().all(|relative| relative.selector.visit(self))
        }
    }

    /// A lone class or id whose name needs no escaping, which every dialect
    /// takes and writes back unchanged: most hides, without a parse.
    pub(super) fn is_plain(selector: &str) -> bool {
        let Some(name) = selector.strip_prefix(['.', '#']) else { return false };
        name.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
            && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    }

    #[cfg(test)]
    pub(super) fn canonical_parsed(selector: &str) -> Option<(String, bool)> {
        parse(selector, true)
    }

    /// Pseudo-classes WebKit understands, excluding tree-structural ones selectors parses itself.
    const CLASSES: &[&str] = &[
        "-webkit-any-link", "-webkit-autofill", "active", "any-link", "checked", "default",
        "defined", "disabled", "empty", "enabled", "first-child", "first-of-type", "focus",
        "focus-visible", "focus-within", "fullscreen", "hover", "in-range", "indeterminate",
        "invalid", "last-child", "last-of-type", "link", "only-child", "only-of-type", "optional",
        "out-of-range", "placeholder-shown", "read-only", "read-write", "required", "root",
        "scope", "target", "valid", "visited",
    ];
    /// Pseudo-classes JS engines accept and WebKit's content blocker may not.
    const JS_CLASSES: &[&str] = &["blank", "current", "future", "modal", "open", "past", "playing", "paused"];
    /// Functional pseudo-classes JS engines accept; their arguments are not checked.
    const JS_FUNCTIONAL: &[&str] = &["dir", "lang", "matches"];
    const ELEMENTS: &[&str] = &["after", "before", "first-letter", "first-line", "selection"];
    /// Pseudo-elements Safari's `css-display-none` cannot hide (#1222); routed to runtime.
    const JS_ELEMENTS: &[&str] = &["-webkit-input-placeholder", "placeholder"];

    /// Tracks whether a JS-only (Permissive) pseudo-class/element was accepted.
    struct DialectParser(Cell<bool>);

    impl<'i> selectors::parser::Parser<'i> for DialectParser {
        type Impl = Impl;
        type Error = SelectorParseErrorKind<'i>;

        fn parse_is_and_where(&self) -> bool { true }
        fn parse_has(&self) -> bool { true }

        fn parse_non_ts_pseudo_class(
            &self, location: SourceLocation, name: CowRcStr<'i>,
        ) -> Result<PseudoClass, ParseError<'i, Self::Error>> {
            let js_only = JS_CLASSES.contains(&name.as_ref());
            if js_only { self.0.set(true); }
            if js_only || CLASSES.contains(&name.as_ref()) {
                Ok(PseudoClass(name.to_string()))
            } else {
                Err(location.new_custom_error(SelectorParseErrorKind::UnsupportedPseudoClassOrElement(name)))
            }
        }

        fn parse_non_ts_functional_pseudo_class<'t>(
            &self, name: CowRcStr<'i>, arguments: &mut cssparser::Parser<'i, 't>, _after_part: bool,
        ) -> Result<PseudoClass, ParseError<'i, Self::Error>> {
            if !JS_FUNCTIONAL.contains(&name.as_ref()) {
                return Err(arguments.new_custom_error(SelectorParseErrorKind::UnsupportedPseudoClassOrElement(name)));
            }
            while arguments.next_including_whitespace().is_ok() {}
            self.0.set(true);
            Ok(PseudoClass(name.to_string()))
        }

        fn parse_pseudo_element(
            &self, location: SourceLocation, name: CowRcStr<'i>,
        ) -> Result<PseudoElement, ParseError<'i, Self::Error>> {
            let js_only = JS_ELEMENTS.iter().any(|e| name.eq_ignore_ascii_case(e));
            if js_only { self.0.set(true); }
            if js_only || ELEMENTS.iter().any(|e| name.eq_ignore_ascii_case(e)) {
                Ok(PseudoElement(name.to_string()))
            } else {
                Err(location.new_custom_error(SelectorParseErrorKind::UnsupportedPseudoClassOrElement(name)))
            }
        }
    }

    #[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
    pub(super) struct Ident(String);
    impl From<&str> for Ident { fn from(s: &str) -> Self { Ident(s.to_string()) } }
    impl ToCss for Ident { fn to_css<W: Write>(&self, dest: &mut W) -> fmt::Result { dest.write_str(&self.0) } }
    impl PrecomputedHash for Ident { fn precomputed_hash(&self) -> u32 { 0 } }

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub(super) struct Impl;
    impl selectors::parser::SelectorImpl for Impl {
        type ExtraMatchingData<'a> = ();
        type AttrValue = Ident;
        type Identifier = Ident;
        type LocalName = Ident;
        type NamespaceUrl = Ident;
        type NamespacePrefix = Ident;
        type BorrowedNamespaceUrl = Ident;
        type BorrowedLocalName = Ident;
        type NonTSPseudoClass = PseudoClass;
        type PseudoElement = PseudoElement;
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub(super) struct PseudoClass(String);
    impl selectors::parser::NonTSPseudoClass for PseudoClass {
        type Impl = Impl;
        fn is_active_or_hover(&self) -> bool { self.0 == "active" || self.0 == "hover" }
        fn is_user_action_state(&self) -> bool { self.is_active_or_hover() || self.0 == "focus" }
    }
    impl ToCss for PseudoClass {
        fn to_css<W: Write>(&self, dest: &mut W) -> fmt::Result { write!(dest, ":{}", self.0) }
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub(super) struct PseudoElement(String);
    impl selectors::parser::PseudoElement for PseudoElement { type Impl = Impl; }
    impl ToCss for PseudoElement {
        fn to_css<W: Write>(&self, dest: &mut W) -> fmt::Result { write!(dest, "::{}", self.0) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ast::{CosmeticBody, CosmeticRule, DomainList, DomainMatcher, SourceRef};
    use crate::webkit::{to_json, WkAction, WkRule};
    use std::path::Path;
    use std::process::Command;
    use std::time::Instant;

    /// Test-side builder for cosmetic rules.
    #[derive(Clone)]
    struct R {
        exception: bool,
        body: CosmeticBody,
        include: Vec<String>,
        exclude: Vec<String>,
        skip: Vec<String>,
        path: Option<String>,
    }

    fn hide(selector: &str) -> R { R::new(false, CosmeticBody::Hide(selector.into())) }
    fn exc(selector: &str) -> R { R::new(true, CosmeticBody::Hide(selector.into())) }
    fn proc_(text: &str) -> R { R::new(false, CosmeticBody::Procedural(text.into())) }
    fn proc_exc(text: &str) -> R { R::new(true, CosmeticBody::Procedural(text.into())) }

    impl R {
        fn new(exception: bool, body: CosmeticBody) -> Self {
            R { exception, body, include: vec![], exclude: vec![], skip: vec![], path: None }
        }
        fn on(mut self, domain: &str) -> Self { self.include.push(domain.into()); self }
        fn off(mut self, domain: &str) -> Self { self.exclude.push(domain.into()); self }
        fn skip(mut self, site: &str) -> Self { self.skip.push(site.into()); self }
        fn path(mut self, path: &str) -> Self { self.path = Some(path.into()); self }
        fn build(&self) -> CosmeticRule {
            let matcher = |d: &str| {
                if let Some(e) = d.strip_suffix(".*") { DomainMatcher::Entity(e.into()) }
                else if d.starts_with('/') { DomainMatcher::Regex(d.trim_matches('/').into()) }
                else { DomainMatcher::Hostname(d.into()) }
            };
            let domains = DomainList {
                include: self.include.iter().map(|d| matcher(d)).collect(),
                exclude: self.exclude.iter().map(|d| matcher(d)).collect(),
                skip: self.skip.iter().map(|d| matcher(d)).collect(),
            };
            let marker = if self.exception { "#@#" } else { "##" };
            let body = match &self.body {
                CosmeticBody::Hide(s) | CosmeticBody::Procedural(s) | CosmeticBody::Style(s) => s,
            };
            let raw_domains: Vec<String> = self.include.iter().cloned()
                .chain(self.exclude.iter().map(|d| format!("~{d}")))
                .chain(self.skip.iter().map(|d| format!("~~{d}")))
                .collect();
            CosmeticRule {
                source: SourceRef { list: 0, line: 1 },
                raw: format!("{}{marker}{body}", raw_domains.join(",")),
                exception: self.exception,
                domains,
                matches_path: self.path.clone(),
                body: self.body.clone(),
            }
        }
    }

    fn safari(major: u16, minor: u16) -> CompileOptions {
        CompileOptions { safari: SafariVersion::new(major, minor) }
    }

    fn compile_test(rules: &[R], opts: CompileOptions) -> (Emitted, Vec<String>) {
        let rules: Vec<CosmeticRule> = rules.iter().map(R::build).collect();
        let (mut out, mut runtime, mut stats) = (Emitted::default(), Vec::new(), Stats::default());
        compile(&rules.iter().collect::<Vec<_>>(), &opts, &mut out, &mut runtime, &mut stats);
        (out, runtime)
    }

    fn run_at(rules: &[R], opts: CompileOptions) -> (String, Vec<String>) {
        let (out, runtime) = compile_test(rules, opts);
        let webkit: Vec<WkRule> = out.tiered().into_iter().map(|t| t.rule).collect();
        (to_json(&webkit), runtime)
    }

    fn run(rules: &[R]) -> (String, Vec<String>) { run_at(rules, safari(17, 0)) }
    fn json(rules: &[R]) -> String { run(rules).0 }
    fn selector_count(r: &WkRule) -> usize {
        match &r.action { WkAction::CssDisplayNone { selector } => selector.split(',').count(), _ => 0 }
    }
    fn assert_runtime(rules: &[R], expected: &[&str]) {
        let (json, runtime) = run(rules);
        assert_eq!(json, "[]");
        assert_eq!(runtime, expected);
    }

    #[test]
    fn generic_hide_is_one_rule() {
        assert_eq!(json(&[hide(".ad")]), r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}}]"#);
    }

    #[test]
    fn generic_hides_are_sorted_and_deduped() {
        assert_eq!(json(&[hide(".b"), hide(".a"), hide(".b")]), r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".a,.b"}}]"#);
    }

    #[test]
    fn generic_hides_are_chunked_at_250() {
        let rules: Vec<R> = (0..251).map(|i| hide(&format!(".a{i:03}"))).collect();
        let parsed: Vec<WkRule> = serde_json::from_str(&json(&rules)).unwrap();
        assert_eq!((parsed.len(), selector_count(&parsed[0]), selector_count(&parsed[1])), (2, 250, 1));
    }

    #[test]
    fn domain_hide_uses_if_domain_with_subdomains() {
        assert_eq!(json(&[hide(".ad").on("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".ad"}}]"#);
    }

    #[test]
    fn same_domain_set_shares_one_rule() {
        assert_eq!(json(&[hide(".b").on("example.com"), hide(".a").on("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".a,.b"}}]"#);
    }

    #[test]
    fn domains_with_the_same_selectors_share_one_rule() {
        assert_eq!(
            json(&[hide(".a").on("example.com"), hide(".a").on("example.org"), hide(".a").on("example.net"), hide(".b").on("example.net")]),
            concat!(
                r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com","*example.org"]},"action":{"type":"css-display-none","selector":".a"}},"#,
                r#"{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.net"]},"action":{"type":"css-display-none","selector":".a,.b"}}]"#
            )
        );
    }

    #[test]
    fn multiple_include_domains_share_if_domain_list() {
        assert_eq!(json(&[hide(".a").on("example.org").on("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com","*example.org"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn exclude_only_hide_is_unless_domain_generic() {
        assert_eq!(json(&[hide(".a").off("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"unless-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn include_and_exclude_go_to_runtime() {
        assert_runtime(&[hide(".a").on("example.com").off("sub.example.com")], &["example.com,~sub.example.com##.a"]);
    }

    #[test]
    fn entity_hide_matches_the_frame_url() {
        assert_eq!(json(&[hide(".a").on("example.*")]), r#"[{"trigger":{"url-filter":"^[^:]+://([^/:]+\\.)?example\\.(com?\\.)?[^/:.]+[/:?#]","resource-type":["document"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn entity_exclude_uses_unless_top_url_from_safari_15() {
        let (out, runtime) = run_at(&[hide(".a").off("example.*")], safari(17, 0));
        assert!(runtime.is_empty() && out.contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?example\\.(com?\\.)?[^:/.]+[/:?#]"]"#), "{out}");
        assert_eq!(run_at(&[hide(".a").off("example.*")], safari(14, 0)), ("[]".into(), vec!["~example.*##.a".into()]));
    }
    #[test]
    fn regex_domain_goes_to_runtime() { assert_runtime(&[hide(".a").on("/ex.*le/")], &["/ex.*le/##.a"]); }
    #[test]
    fn procedural_goes_to_runtime() { assert_runtime(&[proc_("div:has-text(ad)")], &["##div:has-text(ad)"]); }
    #[test]
    fn procedural_exception_goes_to_runtime() { assert_runtime(&[proc_exc("div:has-text(ad)")], &["#@#div:has-text(ad)"]); }

    #[test]
    fn has_selector_is_native_at_16_4() {
        let (out, runtime) = run_at(&[hide("div:has(> a)")], safari(16, 4));
        assert!(runtime.is_empty());
        assert_eq!(out, r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"div:has(> a)"}}]"#);
    }

    #[test]
    fn has_selector_goes_to_runtime_below_16_4() {
        assert_eq!(run_at(&[hide("div:has(> a)")], safari(16, 0)), ("[]".into(), vec!["##div:has(> a)".into()]));
    }

    #[test]
    fn is_selector_needs_14() {
        assert!(run_at(&[hide(":is(.a, .b)")], safari(14, 0)).0.contains(":is(.a, .b)"));
        assert_eq!(run_at(&[hide(":is(.a, .b)")], safari(13, 1)), ("[]".into(), vec!["##:is(.a, .b)".into()]));
    }

    #[test]
    fn where_selector_needs_14() {
        assert_eq!(run_at(&[hide(":where(.a)")], safari(13, 0)), ("[]".into(), vec!["##:where(.a)".into()]));
    }

    #[test]
    fn focus_visible_needs_15_4() {
        assert_eq!(run_at(&[hide("a:focus-visible")], safari(15, 0)), ("[]".into(), vec!["##a:focus-visible".into()]));
    }

    #[test]
    fn unknown_pseudo_class_is_dropped() {
        assert_eq!(run(&[hide("a:frobnicate")]), ("[]".into(), vec![]));
    }

    #[test]
    fn js_only_selector_goes_to_runtime() {
        assert_runtime(&[hide("div:lang(en)"), hide("dialog:modal")], &["##dialog:modal", "##div:lang(en)"]);
    }

    #[test]
    fn unknown_functional_pseudo_class_is_dropped() {
        assert_eq!(run(&[hide("a:frobnicate(x)")]), ("[]".into(), vec![]));
    }

    #[test]
    fn plain_selectors_parse_unchanged() {
        for sel in [".a", "#_x", ".A-b_9", ".a--", "#ad300x250", ".-a", ".9a", "#9", ".é", ".a.b", "div"] {
            assert!(!css::is_plain(sel) || css::canonical_parsed(sel) == Some((sel.to_string(), false)), "{sel}");
        }
    }

    #[test]
    fn invalid_selector_is_dropped() { assert_eq!(run(&[hide("div[")]), ("[]".into(), vec![])); }

    #[test]
    fn invalid_selector_does_not_poison_group() {
        assert_eq!(json(&[hide(".a"), hide("div["), hide(".b")]), r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".a,.b"}}]"#);
    }

    #[test]
    fn before_pseudo_element_is_native() {
        assert!(json(&[hide("a::before")]).contains("a::before"));
        for bad in ["div/*", "div/**/ a", r#"div[a="1" s]"#, ".x:has(> [a=\"1\" s])", &format!("{}a{}", ":not(".repeat(40), ")".repeat(40))] {
            assert_eq!(json(&[hide(bad)]), "[]", "{bad}");
        }
        let both = json(&[hide(".a"), hide(".a").skip("bank.example")]);
        assert!(both.contains(r#""url-filter":".*""#) && both.contains(r#""unless-domain":["*bank.example"]"#), "{both}");
        assert_runtime(&[hide(".a"), exc(".a").skip("bank.example")], &["##.a", "~~bank.example#@#.a"]);
    }

    #[test]
    fn placeholder_pseudo_element_goes_to_runtime_and_placeholder_shown_stays_native() {
        let (out, runtime) = run(&[
            hide("input::placeholder").on("amazon.com"),
            exc("input::placeholder").on("sub.amazon.com"),
            hide("input::-webkit-input-placeholder").on("amazon.com"),
            hide("input:placeholder-shown").on("amazon.com"),
        ]);
        assert!(out.contains("input:placeholder-shown") && !out.contains("::placeholder") && !out.contains("::-webkit-input-placeholder"), "got {out}");
        assert_eq!(runtime, vec!["amazon.com##input::-webkit-input-placeholder", "amazon.com##input::placeholder", "sub.amazon.com#@#input::placeholder"]);
    }

    #[test]
    fn generic_exception_removes_generic_hide() { assert_eq!(json(&[hide(".a"), hide(".b"), exc(".a")]), json(&[hide(".b")])); }
    #[test]
    fn generic_exception_removes_specific_hide_too() { assert_eq!(json(&[hide(".a").on("example.com"), exc(".a")]), "[]"); }

    #[test]
    fn domain_exception_excludes_generic_hide_on_domain_and_subdomains() {
        assert_eq!(json(&[hide(".a"), exc(".a").on("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"unless-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn domain_exception_merges_with_generic_exclude() {
        assert_eq!(json(&[hide(".a").off("x.org"), exc(".a").on("example.com")]), r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"unless-domain":["*example.com","*x.org"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn domain_exception_removes_same_domain_specific_hide() { assert_eq!(json(&[hide(".a").on("example.com"), exc(".a").on("example.com")]), "[]"); }
    #[test]
    fn domain_exception_removes_subdomain_specific_hide() { assert_eq!(json(&[hide(".a").on("sub.example.com"), exc(".a").on("example.com")]), "[]"); }
    #[test]
    fn domain_exception_keeps_unrelated_specific_hide() { assert_eq!(json(&[hide(".a").on("example.org"), exc(".a").on("example.com")]), json(&[hide(".a").on("example.org")])); }

    #[test]
    fn exception_for_parent_of_excepted_host_goes_to_runtime() {
        assert_runtime(&[hide(".a").on("example.com"), exc(".a").on("sub.example.com")], &["example.com##.a", "sub.example.com#@#.a"]);
    }

    #[test]
    fn exception_for_subdomain_unless_domain_on_generic_hide() {
        assert_eq!(
            json(&[hide(".a"), exc(".a").on("sub.example.com"), hide(".b")]),
            concat!(
                r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".b"}},"#,
                r#"{"trigger":{"url-filter":".*","resource-type":["document"],"unless-domain":["*sub.example.com"]},"action":{"type":"css-display-none","selector":".a"}}]"#
            )
        );
    }

    #[test]
    fn negated_domain_of_hide_excepts_every_hide_of_the_selector() {
        assert_eq!(json(&[hide(".a").off("bing.com").off("x.net"), hide(".a").off("x.net")]), json(&[hide(".a"), exc(".a").on("bing.com").on("x.net")]));
        assert_runtime(&[hide(".a").on("example.com").off("sub.example.com"), hide(".a").on("example.com")], &["example.com##.a", "example.com,~sub.example.com##.a"]);
        assert_eq!(json(&[hide(".a").off("bing.com"), hide(".a").on("bing.com")]), json(&[hide(".a"), exc(".a").on("bing.com")]));
    }

    #[test]
    fn exception_with_excludes_goes_to_runtime() { assert_runtime(&[hide(".a"), exc(".a").off("x.com")], &["##.a", "~x.com#@#.a"]); }

    #[test]
    fn unrelated_entity_exception_keeps_specific_hides_native() {
        let site = hide(".ad-banner").on("example.com").on("news.example.co.uk");
        assert_eq!(run(&[site.clone(), exc(".ad-banner").on("other.*")]), (json(&[site]), vec![]));
    }

    #[test]
    fn entity_exceptions_preserve_overlapping_scopes() {
        for domain in ["www.example.co.uk", "example.github.io", "co.uk", "example.*"] {
            let (native, runtime) = run(&[hide(".ad").on(domain), exc(".ad").on("news.example.*")]);
            assert_eq!((native.as_str(), runtime.len()), ("[]", 2), "{domain}");
        }
        let (native, runtime) = run(&[hide(".ad"), exc(".ad").on("other.*")]);
        assert!(runtime.is_empty() && native.contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?other\\.(com?\\.)?[^:/.]+[/:?#]"]"#), "{native}");
        assert_eq!((run_at(&[hide(".ad"), exc(".ad").on("other.*")], safari(14, 0)).0.as_str(), run_at(&[hide(".ad"), exc(".ad").on("other.*")], safari(14, 0)).1.len()), ("[]", 2));
        assert_eq!(run(&[hide(".ad").on("example.com"), exc(".ad").on("other.*").on("example.com")]), ("[]".into(), vec![]));
    }

    #[test]
    fn generic_hide_mixed_exceptions_and_sibling_specific_hides() {
        let (out, rt) = run(&[hide(".ad"), exc(".ad").on("a.com"), exc(".ad").on("b.*")]);
        assert!(rt.is_empty() && out.contains(r#""unless-top-url":["^[a-z]+://([a-z0-9._-]+\\.)?a\\.com[/:?#]","^[a-z]+://([a-z0-9._-]+\\.)?b\\.(com?\\.)?[^:/.]+[/:?#]"]"#), "{out}");
        assert_eq!(run_at(&[hide(".ad"), exc(".ad").on("a.com"), exc(".ad").on("b.*")], safari(14, 0)).1.len(), 3);

        let (out, rt) = run(&[hide(".ad"), hide(".ad").on("example.com"), exc(".ad").on("sub.example.com")]);
        assert!(out.contains(r#""unless-domain":["*sub.example.com"]"#), "{out}");
        assert_eq!(rt, vec!["example.com##.ad", "sub.example.com#@#.ad"]);

        let (out, rt) = run(&[hide(".ad"), hide(".ad").on("example.com").off("sub.example.com")]);
        assert!(out.contains(r#""unless-domain":["*sub.example.com"]"#), "{out}");
        assert_eq!(rt, vec!["example.com,~sub.example.com##.ad"]);

        assert_eq!(run(&[hide(".ad"), exc(".ad").on("example.*"), exc(".ad")]), ("[]".into(), vec![]));
        assert_runtime(&[hide(".ad").off("sub.example.com"), hide(".ad").on("example.com")], &["example.com##.ad", "~sub.example.com##.ad"]);
        assert_runtime(&[hide(".ad"), hide(".ad").off("sub.example.com"), hide(".ad").on("example.com")], &["##.ad", "example.com##.ad", "~sub.example.com##.ad"]);
    }

    #[test]
    fn exception_with_entity_goes_to_runtime() { assert_runtime(&[hide(".a").on("example.com"), exc(".a").on("example.*")], &["example.*#@#.a", "example.com##.a"]); }

    #[test]
    fn exception_for_runtime_hide_goes_to_runtime() {
        assert_eq!(run_at(&[hide("div:has(a)"), exc("div:has(a)")], safari(16, 0)), ("[]".into(), vec!["##div:has(a)".into(), "#@#div:has(a)".into()]));
    }

    #[test]
    fn exception_with_excludes_on_other_selector_stays_native() { assert_eq!(json(&[hide(".a"), exc(".b").off("x.com")]), json(&[hide(".a")])); }

    #[test]
    fn specific_copy_of_unconditional_hide_survives_generichide() {
        assert_eq!(
            json(&[hide(".a"), hide(".a").on("example.com")]),
            concat!(
                r#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".a"}},"#,
                r#"{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".a"}}]"#
            )
        );
    }

    #[test]
    fn generic_and_specific_are_in_separate_tiers() {
        let (out, _) = compile_test(&[hide(".a").on("example.com"), hide(".b")], safari(17, 0));
        assert_eq!(out.tiered().iter().map(|t| t.tier).collect::<Vec<_>>(), vec![Tier::GenericHide, Tier::SpecificHide]);
    }

    #[test]
    fn matches_path_generic_is_generic_tier() {
        assert_eq!(compile_test(&[hide(".a").path("/news")], safari(17, 0)).0.tiered()[0].tier, Tier::GenericHide);
    }

    #[test]
    fn matches_path_matches_the_frame_url() {
        assert_eq!(json(&[hide(".a").path("/news")]), r#"[{"trigger":{"url-filter":"^[^:]+://[^/]+(:[^/#]*)?(/[^#]*)?/news","url-filter-is-case-sensitive":true,"resource-type":["document"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn matches_path_with_domain_is_one_url_filter() {
        assert_eq!(json(&[hide(".a").on("example.com").path("news")]), r#"[{"trigger":{"url-filter":"^[^:]+://([^/:]+\\.)?example\\.com(:[^/#]*)?/[^#]*news","url-filter-is-case-sensitive":true,"resource-type":["document"]},"action":{"type":"css-display-none","selector":".a"}}]"#);
    }

    #[test]
    fn matches_path_with_exclude_goes_to_runtime() { assert_runtime(&[hide(".a").off("x.com").path("/news")], &["~x.com##.a"]); }
    #[test]
    fn matches_path_regex_goes_to_runtime() {
        assert_runtime(&[hide(".a").path("/n\\d+/")], &["##.a"]);
        assert_runtime(&[hide(".b").path("/News/i")], &["##.b"]);
    }

    #[test]
    fn matches_path_exception_only_cancels_same_path() {
        assert_eq!(json(&[hide(".a").path("/news"), exc(".a")]), json(&[hide(".a").path("/news")]));
        assert_eq!(json(&[hide(".a").path("/news"), exc(".a").path("/news")]), "[]");
    }

    #[test]
    fn matches_path_exception_with_domain_goes_to_runtime() { assert_runtime(&[hide(".a").path("/news"), exc(".a").path("/news").on("example.com")], &["##.a", "example.com#@#.a"]); }
    #[test]
    fn exception_and_hide_key_on_matches_path() { assert!(json(&[hide(".a").path("/x"), exc(".a").on("example.com")]).contains(r#"/x""#)); }
    #[test]
    fn non_ascii_domain_goes_to_runtime() { assert_runtime(&[hide(".a").on("ex\u{e4}mple.com").path("/x")], &["ex\u{e4}mple.com##.a"]); }
    #[test]
    fn duplicate_runtime_lines_are_deduped() { assert_runtime(&[proc_("p:has-text(a)"), proc_("p:has-text(a)")], &["##p:has-text(a)"]); }
    #[test]
    fn exception_without_hide_is_a_no_op() { assert_eq!(json(&[exc(".a").on("example.com")]), "[]"); }

    #[test]
    fn entity_and_host_share_selector_in_both_triggers() {
        assert_eq!(
            json(&[hide(".a").on("example.com").on("example.*")]),
            concat!(
                r#"[{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*example.com"]},"action":{"type":"css-display-none","selector":".a"}},"#,
                r#"{"trigger":{"url-filter":"^[^:]+://([^/:]+\\.)?example\\.(com?\\.)?[^/:.]+[/:?#]","resource-type":["document"]},"action":{"type":"css-display-none","selector":".a"}}]"#
            )
        );
    }

    #[test]
    fn exception_removes_one_selector_only() {
        assert_eq!(json(&[hide(".a").on("example.com"), hide(".b").on("example.com"), exc(".a").on("example.com")]), json(&[hide(".b").on("example.com")]));
    }

    #[test]
    fn exception_is_resolved_after_chunking_is_stable() {
        let mut rules: Vec<R> = (0..300).map(|i| hide(&format!(".x{i:03}"))).collect();
        rules.push(exc(".x000"));
        let parsed: Vec<WkRule> = serde_json::from_str(&json(&rules)).unwrap();
        assert_eq!(parsed.iter().map(selector_count).sum::<usize>(), 299);
    }

    #[test]
    fn selector_with_escape_is_valid() { assert!(json(&[hide(r".a\:b")]).contains(r#"".a\\:b""#)); }
    #[test]
    fn attribute_selector_is_valid() { assert!(json(&[hide(r#"a[href^="http"]"#)]).contains(r#"a[href^=\"http\"]"#)); }
    #[test]
    fn empty_selector_is_dropped() { assert_eq!(json(&[hide("")]), "[]"); }

    #[test]
    fn easylist_cosmetics_compile_and_webkit_accepts() {
        let (list, wk) = (Path::new("/tmp/research/bench/easylist.txt"), Path::new("/tmp/research/bench/wk"));
        if !list.exists() || !wk.exists() { return; }
        let text = std::fs::read_to_string(list).unwrap();
        let rules: Vec<CosmeticRule> = text.lines().enumerate().filter_map(|(i, l)| {
            match crate::parse_line(l, SourceRef { list: 0, line: i as u32 + 1 }) {
                crate::ast::ParsedLine::Rule(crate::ast::Rule::Cosmetic(r)) => Some(r),
                _ => None,
            }
        }).collect();
        let (mut out, mut runtime, mut stats) = (Emitted::default(), Vec::new(), Stats::default());
        let started = Instant::now();
        compile(&rules.iter().collect::<Vec<_>>(), &safari(26, 0), &mut out, &mut runtime, &mut stats);
        let elapsed = started.elapsed();
        let webkit: Vec<WkRule> = out.tiered().into_iter().map(|t| t.rule).collect();
        let selectors: usize = webkit.iter().map(selector_count).sum();
        eprintln!("easylist cosmetic lines: {}; native selectors: {} in {} rules; runtime: {}; dropped: {}; compile: {:?}",
            rules.len(), selectors, webkit.len(), runtime.len(), stats.dropped.values().sum::<u64>(), elapsed);
        if !cfg!(debug_assertions) { assert!(elapsed.as_millis() < 100, "compile took {elapsed:?}"); }
        let path = std::env::temp_dir().join("wbe-cosmetic-easylist.json");
        std::fs::write(&path, to_json(&webkit)).unwrap();
        let output = Command::new(wk).arg(&path).output().unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(output.status.success() && stdout.trim_end().ends_with(" ok"), "{stdout}");
    }
}
