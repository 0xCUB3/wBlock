//! AdGuard and ABP syntax rewritten to uBO syntax, as far as uBO accepts it
//! (static-filtering-parser.js: `translateStyleInjectionFilter`,
//! `ExtSelectorCompiler.compile`, and the AdGuard `//scriptlet` flavor). Lines
//! uBO would drop come back unchanged, and the parser reports them as
//! unsupported.

use std::borrow::Cow;

use crate::parse::cosmetic::{find_marker_from, is_comment, scriptlet_name, split_args};

/// AdGuard scriptlet names that uBO only knows under another name. Names that
/// are uBO names or aliases already need no entry.
const ADG_RENAMES: &[(&str, &str)] = &[
    ("abp-abort-current-inline-script", "abort-current-script"),
    ("abp-abort-on-property-read", "abort-on-property-read"),
    ("abp-abort-on-property-write", "abort-on-property-write"),
    ("abp-abort-on-stack-trace", "abort-on-stack-trace"),
    ("abp-cookie-remover", "remove-cookie"),
    ("abp-json-prune", "json-prune"),
    ("abp-override-property-read", "set-constant"),
    ("abp-prevent-listener", "prevent-addEventListener"),
    ("sid", "prevent-setInterval"),
    ("std", "prevent-setTimeout"),
    ("ubo-sid", "prevent-setInterval"),
    ("ubo-std", "prevent-setTimeout"),
];

pub fn adguard_to_ubo(line: &str) -> Cow<'_, str> {
    if is_comment(line) {
        return Cow::Borrowed(line);
    }
    let Some(first) = memchr::memchr2(b'#', b'$', line.as_bytes()) else {
        return Cow::Borrowed(line);
    };
    let Some((at, marker)) = find_marker_from(line, first) else {
        return Cow::Borrowed(line);
    };
    let (raw_domains, body) = (&line[..at], &line[at + marker.len()..]);
    let (domains, path_mod, has_mod) = if raw_domains.starts_with("[$") {
        let Some((d, p)) = parse_cosmetic_modifiers(raw_domains) else {
            return Cow::Borrowed(line);
        };
        (Cow::Owned(d), p, true)
    } else {
        (Cow::Borrowed(raw_domains), None, false)
    };
    let exception = marker.starts_with("#@") || marker.starts_with("$@");
    let prefix = if exception { "#@#" } else { "##" };
    // uBO has no `:matches-path()` for scriptlets, so leave `$path=` scriptlets alone.
    if path_mod.is_some() && matches!(marker, "#%#" | "#@%#" | "$$" | "$@$") {
        return Cow::Borrowed(line);
    }
    let with_path = |sel: &str| match path_mod.as_deref() {
        Some(path) => format!(":matches-path({path}) {sel}"),
        None => sel.to_string(),
    };
    // uBO translates a trailing `{ style }` under any marker.
    let styled = style_injection(body);
    let rewritten = match marker {
        "$$" | "$@$" => None,
        "#%#" | "#@%#" => match body
            .strip_prefix("//scriptlet(")
            .and_then(|s| s.strip_suffix(')'))
            .and_then(adg_scriptlet)
        {
            Some(js) => Some(format!("{domains}{prefix}{js}")),
            None if has_mod => Some(format!("{domains}{marker}{body}")),
            None => None,
        },
        "#$#" | "#$?#" | "#@$#" | "#@$?#" => match styled
            .filter(|(sel, plain)| *plain || sel.ends_with(":remove()") || marker.contains('?') || path_mod.is_some())
        {
            Some((sel, _)) => Some(format!("{domains}{prefix}{}", with_path(&rewrite_ops(&sel, marker.contains('?'))))),
            None if has_mod => Some(format!("{domains}{marker}{body}")),
            None => None,
        },
        // uBO translates `##selector { style }` too (`isStyleInjectionFilter`).
        _ => {
            let ops = rewrite_ops(styled.as_ref().map_or(body, |(sel, _)| sel), marker.contains('?'));
            if styled.is_some() || marker.contains('?') || matches!(ops, Cow::Owned(_)) || has_mod {
                Some(format!("{domains}{prefix}{}", with_path(&ops)))
            } else {
                None
            }
        }
    };
    rewritten.map_or(Cow::Borrowed(line), Cow::Owned)
}

/// Parses AdGuard's non-basic cosmetic modifier prefix `[$...]domains`,
/// supporting `$domain=` and `$path=`. Returns `None` if any unsupported
/// modifier (e.g. `$url=`, `$app=`) or malformed syntax is present so rules
/// are never broadened.
fn parse_cosmetic_modifiers(raw_domains: &str) -> Option<(String, Option<String>)> {
    let bytes = raw_domains.as_bytes();
    if !raw_domains.starts_with("[$") {
        return None;
    }
    let mut depth = 1usize;
    let mut i = 1usize;
    let mut close = None;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => i += 2,
            b'[' => {
                depth += 1;
                i += 1;
            }
            b']' => {
                depth -= 1;
                if depth == 0 {
                    close = Some(i);
                    break;
                }
                i += 1;
            }
            _ => i += 1,
        }
    }
    let close = close?;
    let mods = &raw_domains[2..close];
    let rest = raw_domains[close + 1..].trim();

    let mut domains_out: Vec<String> = Vec::new();
    let mut path_out: Option<String> = None;

    // Split modifier list on unescaped commas outside `{...}` quantifiers.
    let mod_bytes = mods.as_bytes();
    let mut start = 0usize;
    let mut brace = 0usize;
    let mut j = 0usize;
    let mut parts = Vec::new();
    while j < mod_bytes.len() {
        match mod_bytes[j] {
            b'\\' => j += 2,
            b'{' => {
                brace += 1;
                j += 1;
            }
            b'}' => {
                brace = brace.saturating_sub(1);
                j += 1;
            }
            b',' if brace == 0 => {
                parts.push(&mods[start..j]);
                start = j + 1;
                j += 1;
            }
            _ => j += 1,
        }
    }
    parts.push(&mods[start..]);

    for part in parts {
        let (key, val) = part.split_once('=')?;
        let key = key.trim();
        let val = unescape_modifier_commas(val.trim());
        if val.is_empty() {
            return None;
        }
        match key {
            "domain" => {
                if val.starts_with('/') && val.ends_with('/') && val.len() >= 2 {
                    domains_out.push(val);
                } else {
                    for d in val.split('|') {
                        let d = d.trim();
                        if d.is_empty() {
                            return None;
                        }
                        domains_out.push(d.to_string());
                    }
                }
            }
            "path" => {
                if path_out.is_some() {
                    return None;
                }
                path_out = Some(val);
            }
            _ => return None,
        }
    }
    if !rest.is_empty() {
        domains_out.push(rest.to_string());
    }
    Some((domains_out.join(","), path_out))
}

fn unescape_modifier_commas(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' && chars.peek() == Some(&',') {
            chars.next();
            out.push(',');
        } else {
            out.push(c);
        }
    }
    out
}

/// uBO's `translateStyleInjectionFilter`: `selector { style }` becomes the
/// uBO selector, with `:remove()` or `:style()` when needed. The flag is true
/// when no action is needed.
fn style_injection(body: &str) -> Option<(String, bool)> {
    if body.trim_start().starts_with('@') { return None; }
    let inner = body.trim().strip_suffix('}')?;
    let open = inner.rfind('{')?;
    let selector = inner[..open].trim();
    let style = inner[open + 1..].trim();
    if selector.is_empty() || style.is_empty() || style.contains('}') {
        return None;
    }
    if is_remove_true(style) {
        return Some((format!("{selector}:remove()"), false));
    }
    let compact: String = style.chars().filter(|c| !c.is_whitespace()).collect();
    let compact = compact.strip_suffix(';').unwrap_or(&compact);
    if compact.ends_with("display:none!important") {
        return Some((selector.to_string(), true));
    }
    Some((format!("{selector}:style({style})"), false))
}

/// `remove: true` with optional `;` and spaces (uBO's `^\s*remove:\s*true[; ]*$`).
fn is_remove_true(style: &str) -> bool {
    style
        .trim_start()
        .strip_prefix("remove:")
        .map(str::trim_start)
        .and_then(|s| s.strip_prefix("true"))
        .is_some_and(|s| s.chars().all(|c| c == ';' || c == ' '))
}

/// AdGuard `'name', 'arg', ...` as uBO's `+js()`. Every argument must be
/// quoted, and the name must resolve to a uBO scriptlet.
fn adg_scriptlet(inner: &str) -> Option<String> {
    let (token, mut args) = split_args(inner, true)?;
    match token.as_str() {
        "json-prune-fetch-response" | "json-prune-xhr-response" if args.len() > 2 => {
            // AdGuard passes the URL and stack filters by position; uBO names them.
            // AdGuard's further syntax-mode argument has no uBO equivalent.
            if args.len() > 4 {
                return None;
            }
            let positional = args.split_off(2);
            for (key, value) in ["propsToMatch", "stackToMatch"].into_iter().zip(positional) {
                if !value.is_empty() {
                    args.push(key.to_string());
                    args.push(value);
                }
            }
        }
        "trusted-set-cookie" | "trusted-set-cookie-reload" if args.len() > 4 => {
            // AdGuard passes `domain` positionally as the 5th arg; uBO expects `domain, <value>`.
            // A 6th arg (`ignoreCase`) has no uBO equivalent and runs through AdGuard's library.
            if args.len() > 5 {
                return None;
            }
            let domain = args.pop().unwrap_or_default();
            if !domain.is_empty() {
                args.push("domain".to_string());
                args.push(domain);
            }
        }
        "set-cookie" | "set-cookie-reload" if args.len() > 3 => {
            // uBO's untrusted set-cookie ignores `domain`; keep AdGuard's 4-arg form on `adg:`.
            return None;
        }
        "trusted-click-element" => {
            // AdGuard's 4th arg (`reloadAfterClick`) and non-cookie/localStorage extraMatch
            // directives (e.g. `containsText:`) are handled by AdGuard's own scriptlet library.
            if args.len() > 3 {
                return None;
            }
            if let Some(extra) = args.get(1) {
                let supported = extra.split(',').map(str::trim).filter(|s| !s.is_empty()).all(|clause| {
                    let clause = clause.strip_prefix('!').unwrap_or(clause);
                    clause.starts_with("cookie:") || clause.starts_with("localStorage:")
                });
                if !supported {
                    return None;
                }
            }
        }
        _ => {}
    }
    let renamed = ADG_RENAMES
        .iter()
        .find(|(from, _)| *from == token)
        .map_or(token.as_str(), |(_, to)| to);
    let renamed = renamed.strip_prefix("ubo-").unwrap_or(renamed);
    let name = scriptlet_name(renamed)?;
    if name.starts_with("adg:") { return None; }
    if matches!(name, "remove-attr" | "remove-class") && !args.is_empty() && args.len() < 3 {
        // AdGuard defaults `applying` to `asap stay`; uBO's default does not persist.
        if args.len() == 1 {
            args.push(String::new());
        }
        args.push("asap stay".to_string());
    }
    let mut out = format!("+js({name}");
    for arg in &args {
        out.push_str(", ");
        out.push_str(&requote(arg)?);
    }
    out.push(')');
    Some(out)
}

/// Quotes an argument so that uBO's `+js()` parser reads it back unchanged.
/// Unquoted values cannot hold separators, edge whitespace, or a trailing
/// backslash. Quoted values need a quote character the value does not contain.
fn requote(value: &str) -> Option<String> {
    let plain = !value.is_empty()
        && !value.contains([',', '\'', '"', '`'])
        && value.trim() == value
        && !value.ends_with('\\');
    if plain {
        return Some(value.to_string());
    }
    if value.ends_with('\\') {
        return None;
    }
    let quote = ['\'', '"', '`'].into_iter().find(|q| !value.contains(*q))?;
    Some(format!("{quote}{value}{quote}"))
}

/// uBO's procedural operator names: `:-abp-*` (only with `#?#`), `:contains()`,
/// `:nth-ancestor()`, and `:watch-attrs()` (AST normalization in uBO).
fn rewrite_ops(body: &str, abp: bool) -> Cow<'_, str> {
    const RENAMES: [(&str, &str); 5] = [
        (":-abp-contains(", ":has-text("),
        (":-abp-has(", ":has("),
        (":contains(", ":has-text("),
        (":nth-ancestor(", ":upward("),
        (":watch-attrs(", ":watch-attr("),
    ];
    let mut out = Cow::Borrowed(body);
    if !body.contains(':') {
        return out;
    }
    for (from, to) in RENAMES {
        if from.starts_with(":-abp-") && !abp {
            continue;
        }
        if out.contains(from) {
            out = Cow::Owned(out.replace(from, to));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ast::{CosmeticBody, ParsedLine, Rule, SourceRef};
    use crate::parse::parse_line;

    /// Runs every case; a line that comes back unchanged must be borrowed.
    fn check(cases: &[(&str, &str)]) {
        let mut bad = Vec::new();
        for (line, want) in cases {
            let got = adguard_to_ubo(line);
            if got != *want {
                bad.push(format!("{line:?}\n   want {want}\n   got  {got}"));
            }
            if got == *line {
                assert!(
                    matches!(got, Cow::Borrowed(_)),
                    "unchanged but owned: {line}"
                );
            }
        }
        assert!(
            bad.is_empty(),
            "{} mismatches:\n{}",
            bad.len(),
            bad.join("\n")
        );
    }

    #[test]
    fn unchanged_lines_are_borrowed() {
        check(&[
            ("##.ad", "##.ad"),
            ("example.com##.ad", "example.com##.ad"),
            ("#@#.ad", "#@#.ad"),
            ("||example.com/#foo", "||example.com/#foo"),
            ("||example.com^$third-party", "||example.com^$third-party"),
            ("! comment ##.x", "! comment ##.x"),
            ("# comment ##.x", "# comment ##.x"),
            ("#### section", "#### section"),
            (
                "example.com$$script[tag-content=\"x\"]",
                "example.com$$script[tag-content=\"x\"]",
            ),
            (
                "example.com$@$script[tag-content=\"x\"]",
                "example.com$@$script[tag-content=\"x\"]",
            ),
            (
                "example.com##div:-abp-has(span)",
                "example.com##div:-abp-has(span)",
            ),
            (
                "example.com##div:matches-css-before(content: x)",
                "example.com##div:matches-css-before(content: x)",
            ),
            ("example.com##^script", "example.com##^script"),
            ("example.com##+js(aopr, a)", "example.com##+js(aopr, a)"),
            ("example.com#$#log 'x'", "example.com#$#log 'x'"),
            ("example.com#$#.a {}", "example.com#$#.a {}"),
            (
                "example.com#$#.a { color: red } extra",
                "example.com#$#.a { color: red } extra",
            ),
            ("example.com#$#", "example.com#$#"),
        ]);
    }

    #[test]
    fn adguard_scriptlets() {
        check(&[
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'x')",
                "example.com##+js(abort-on-property-read, x)",
            ),
            (
                "#@%#//scriptlet('set-constant', 'a', 'true')",
                "#@#+js(set-constant, a, true)",
            ),
            (
                "example.com#%#//scriptlet('abort-current-inline-script', 'document.getElementsByTagName', '$$$')",
                "example.com##+js(abort-current-script, document.getElementsByTagName, $$$)",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'a', 'b')",
                "example.com##+js(abort-on-property-read, a, b)",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'it\\'s')",
                "example.com##+js(abort-on-property-read, \"it's\")",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'a,b')",
                "example.com##+js(abort-on-property-read, 'a,b')",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', ' x ')",
                "example.com##+js(abort-on-property-read, ' x ')",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', '')",
                "example.com##+js(abort-on-property-read, '')",
            ),
            (
                "example.com#%#//scriptlet('set-constant', 'a', 'undefined')",
                "example.com##+js(set-constant, a, undefined)",
            ),
            ("example.com#%#//scriptlet('set', 'a', '1')", "example.com##+js(set-constant, a, 1)"),
            ("example.com#%#//scriptlet('sid', 'x')", "example.com##+js(prevent-setInterval, x)"),
            ("example.com#%#//scriptlet('std', 'x')", "example.com##+js(prevent-setTimeout, x)"),
            ("example.com#%#//scriptlet('abp-json-prune', 'a')", "example.com##+js(json-prune, a)"),
            (
                "example.com#%#//scriptlet('abp-override-property-read', 'a')",
                "example.com##+js(set-constant, a)",
            ),
            (
                "example.com#%#//scriptlet('abp-prevent-listener', 'click')",
                "example.com##+js(prevent-addEventListener, click)",
            ),
            (
                "example.com#%#//scriptlet('prevent-eval-if', 'x')",
                "example.com##+js(noeval-if, x)",
            ),
            (
                "example.com#%#//scriptlet('trusted-click-element', 'div > button')",
                "example.com##+js(trusted-click-element, div > button)",
            ),
            (
                "example.com#%#//scriptlet('trusted-click-element', '#btn', '!cookie:consent', '500')",
                "example.com##+js(trusted-click-element, #btn, !cookie:consent, 500)",
            ),
            (
                "example.com#%#//scriptlet('trusted-click-element', '#btn', 'containsText:Reject')",
                "example.com#%#//scriptlet('trusted-click-element', '#btn', 'containsText:Reject')",
            ),
            (
                "example.com#%#//scriptlet('trusted-click-element', '#btn', '', '', 'reloadAfterClick:200')",
                "example.com#%#//scriptlet('trusted-click-element', '#btn', '', '', 'reloadAfterClick:200')",
            ),
            (
                "example.com#%#//scriptlet('trusted-set-cookie', 'consent', '1', '', '/', 'example.com')",
                "example.com##+js(trusted-set-cookie, consent, 1, '', /, domain, example.com)",
            ),
            (
                "example.com#%#//scriptlet('trusted-set-cookie-reload', 'consent', '1', '1day', '/', 'example.com')",
                "example.com##+js(trusted-set-cookie-reload, consent, 1, 1day, /, domain, example.com)",
            ),
            (
                "example.com#%#//scriptlet('trusted-set-cookie', 'consent', '1', '', '/', 'example.com', 'true')",
                "example.com#%#//scriptlet('trusted-set-cookie', 'consent', '1', '', '/', 'example.com', 'true')",
            ),
            (
                "example.com#%#//scriptlet('set-cookie', 'consent', '1', '/', 'example.com')",
                "example.com#%#//scriptlet('set-cookie', 'consent', '1', '/', 'example.com')",
            ),
            (
                "example.com#%#//scriptlet('set-cookie-reload', 'consent', '1', '/', 'example.com')",
                "example.com#%#//scriptlet('set-cookie-reload', 'consent', '1', '/', 'example.com')",
            ),
            (
                "example.com#%#//scriptlet('remove-attr.js', 'x')",
                "example.com##+js(remove-attr, x, '', asap stay)",
            ),
            (
                "vodafone.de#%#//scriptlet('remove-attr', 'inert', '.wrapper')",
                "vodafone.de##+js(remove-attr, inert, .wrapper, asap stay)",
            ),
            (
                "example.com#%#//scriptlet('remove-attr', 'inert', '.wrapper', 'complete')",
                "example.com##+js(remove-attr, inert, .wrapper, complete)",
            ),
            (
                "example.com#%#//scriptlet('remove-class', 'locked')",
                "example.com##+js(remove-class, locked, '', asap stay)",
            ),
            (
                "focus.it#%#//scriptlet('remove-class', 'cp-banner-visible', 'body')",
                "focus.it##+js(remove-class, cp-banner-visible, body, asap stay)",
            ),
            (
                "focus.it#%#//scriptlet('remove-class', 'cp-banner-visible', 'body', 'stay')",
                "focus.it##+js(remove-class, cp-banner-visible, body, stay)",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read.js')",
                "example.com##+js(abort-on-property-read)",
            ),
            (
                "example.com#@%#//scriptlet('prevent-fetch', 'x')",
                "example.com#@#+js(prevent-fetch, x)",
            ),
            ("example.com#%#//scriptlet('nosuch', 'x')", "example.com#%#//scriptlet('nosuch', 'x')"),
            ("example.com#%#//scriptlet('noeval')", "example.com#%#//scriptlet('noeval')"),
            (
                "youtube.com#%#//scriptlet('json-prune-fetch-response', 'a b', '', 'player?')",
                "youtube.com##+js(json-prune-fetch-response, a b, '', propsToMatch, player?)",
            ),
            (
                "youtube.com#%#//scriptlet('json-prune-xhr-response', 'a', '', '', 'stack')",
                "youtube.com##+js(json-prune-xhr-response, a, '', stackToMatch, stack)",
            ),
            (
                "www.youtube.com#%#//scriptlet('trusted-youtube-backoff-recovery')",
                "www.youtube.com##+js(trusted-youtube-backoff-recovery)",
            ),
            (
                "example.com#%#//scriptlet('ubo-aopr', 'x')",
                "example.com##+js(abort-on-property-read, x)",
            ),
            ("example.com#%#//scriptlet('ubo-acis.js', 'x')", "example.com##+js(abort-current-script, x)"),
            ("example.com#%#//scriptlet('ubo-nosuch', 'x')", "example.com#%#//scriptlet('ubo-nosuch', 'x')"),
            (
                "example.com#%#//scriptlet(abort-on-property-read, x)",
                "example.com#%#//scriptlet(abort-on-property-read, x)",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'x', y)",
                "example.com#%#//scriptlet('abort-on-property-read', 'x', y)",
            ),
            (
                "example.com#%#//scriptlet('abort-on-property-read', 'x'",
                "example.com#%#//scriptlet('abort-on-property-read', 'x'",
            ),
            (
                "example.com#%#var a = 1;",
                "example.com#%#var a = 1;",
            ),
        ]);
    }

    #[test]
    fn adguard_css_injection() {
        check(&[
            ("example.com#@$#.ad { color: red; }", "example.com#@$#.ad { color: red; }"),
            (
                "example.com#$#.pub { display: block !important; }",
                "example.com#$#.pub { display: block !important; }",
            ),
            (
                "example.com#$#.ad { display: none !important; }",
                "example.com##.ad",
            ),
            (
                "example.com#$#.ad{display:none!important}",
                "example.com##.ad",
            ),
            (
                "example.com#$#.ad { remove: true; }",
                "example.com##.ad:remove()",
            ),
            (
                "example.com#$#.ad { remove: true }",
                "example.com##.ad:remove()",
            ),
            (
                "example.com#$?#div:has-text(x) { display: none !important; }",
                "example.com##div:has-text(x)",
            ),
            (
                "example.com#$?#html > div { remove: true; }",
                "example.com##html > div:remove()",
            ),
            (
                "example.com#$#.a { color : red }",
                "example.com#$#.a { color : red }",
            ),
            (
                "example.com#$#.a { background: url(x.png) }",
                "example.com#$#.a { background: url(x.png) }",
            ),
            (
                "example.com#$#body > * { filter: none !important; }",
                "example.com#$#body > * { filter: none !important; }",
            ),
            ("#$#body { color: red }", "#$#body { color: red }"),
            // EasyList's `##selector { style }`, translated as uBO does.
            ("example.com##.a {top:0;}", "example.com##.a:style(top:0;)"),
            ("example.com###b {remove:true;}", "example.com###b:remove()"),
            ("example.com#@#.a { display: none !important; }", "example.com#@#.a"),
            (
                "example.com#@$#.ad { display: none !important; }",
                "example.com#@#.ad",
            ),
            (
                "example.com#@$?#.ad { display: none !important; }",
                "example.com#@#.ad",
            ),
            // uBO translates a trailing `{ style }` whatever the marker (EasyList uses `##`).
            ("euronews.com##.a {remove:true;}", "euronews.com##.a:remove()"),
            ("example.com##.a {top:0;}", "example.com##.a:style(top:0;)"),
            ("example.com#@#.a { display: none !important; }", "example.com#@#.a"),
            ("example.com#?#.a:-abp-has(.b) {top:0}", "example.com##.a:has(.b):style(top:0)"),
            // Preserve complete stylesheets instead of treating a block as a selector.
            (
                "example.com#$#div { color: red; }{ x }",
                "example.com#$#div { color: red; }{ x }",
            ),
        ]);
    }

    #[test]
    fn procedural_markers_and_operators() {
        check(&[
            (
                "example.com#?#.a:has-text(x)",
                "example.com##.a:has-text(x)",
            ),
            (
                "example.com#@?#.a:has-text(x)",
                "example.com#@#.a:has-text(x)",
            ),
            (
                "deliveroo.*#?#a[role=\"button\"]:has(p:has-text(Sponsored))",
                "deliveroo.*##a[role=\"button\"]:has(p:has-text(Sponsored))",
            ),
            (
                "example.com#?#div:-abp-has(span)",
                "example.com##div:has(span)",
            ),
            (
                "example.com#?#div:-abp-contains(x)",
                "example.com##div:has-text(x)",
            ),
            (
                "example.com#?#div:-abp-properties(x)",
                "example.com##div:-abp-properties(x)",
            ),
            (
                "example.com##div:contains(x)",
                "example.com##div:has-text(x)",
            ),
            (
                "example.com##div:nth-ancestor(2)",
                "example.com##div:upward(2)",
            ),
            (
                "example.com##a:watch-attrs(href)",
                "example.com##a:watch-attr(href)",
            ),
            ("example.com##.a:contains(b)", "example.com##.a:has-text(b)"),
            (
                "example.com##.a:contains(b):nth-ancestor(1)",
                "example.com##.a:has-text(b):upward(1)",
            ),
            (
                "example.com##div:matches-css-after(content: x)",
                "example.com##div:matches-css-after(content: x)",
            ),
        ]);
    }

    #[test]
    fn rewritten_lines_parse_as_ubo_rules() {
        let cases = [
            "example.com#%#//scriptlet('abort-current-inline-script', 'document.getElementsByTagName', '$$$')",
            "vodafone.de#%#//scriptlet('remove-attr', 'inert', '.wrapper')",
            "example.com#%#//scriptlet('remove-attr', 'inert')",
            "focus.it#%#//scriptlet('remove-class', 'cp-banner-visible', 'body')",
            "example.com#$#.ad { display: none !important; }",
            "example.com#?#div:-abp-contains(x)",
            "example.com#@$#.ad { display: none !important; }",
        ];
        for line in cases {
            let normalized = adguard_to_ubo(line);
            let parsed = parse_line(&normalized, SourceRef::default());
            assert!(
                matches!(
                    parsed,
                    ParsedLine::Rule(Rule::Cosmetic(_)) | ParsedLine::Rule(Rule::Scriptlet(_))
                ),
                "{line} -> {normalized} -> {parsed:?}"
            );
        }
        let ParsedLine::Rule(Rule::Cosmetic(c)) =
            parse_line("example.com##div:has-text(x)", SourceRef::default())
        else {
            panic!("not a cosmetic rule");
        };
        assert!(matches!(c.body, CosmeticBody::Procedural(_)));
    }

    #[test]
    fn adguard_cosmetic_modifiers_path_and_domain() {
        check(&[
            (
                "[$path=/forum]heise.de##.ad",
                "heise.de##:matches-path(/forum) .ad",
            ),
            (
                r"[$path=/\/(search|tag)\//]www.nicovideo.jp#$#.ad { display: none !important; }",
                r"www.nicovideo.jp##:matches-path(/\/(search|tag)\//) .ad",
            ),
            (
                "[$path=/news]example.com#$#.box { color: red !important; }",
                "example.com##:matches-path(/news) .box:style(color: red !important;)",
            ),
            (
                r#"[$domain=/^(www\.)?dizibay\d+\.net$/]##div[class*="mobile-app-"]"#,
                r#"/^(www\.)?dizibay\d+\.net$/##div[class*="mobile-app-"]"#,
            ),
            (
                r#"[$domain=/r+[4-9]f[a-z]{4}rof\.com/]#$#div[id^="ad_"] { zoom: 4% !important; }"#,
                r#"/r+[4-9]f[a-z]{4}rof\.com/#$#div[id^="ad_"] { zoom: 4% !important; }"#,
            ),
            (
                "[$domain=a.com|b.com,path=/p]##.ad",
                "a.com,b.com##:matches-path(/p) .ad",
            ),
            // Scriptlets with $path= stay untouched so the path guard is never dropped.
            (
                "[$path=/images]ya.ru#%#//scriptlet('abort-on-property-read', 'x')",
                "[$path=/images]ya.ru#%#//scriptlet('abort-on-property-read', 'x')",
            ),
            // Unsupported or bare modifiers stay untouched.
            (
                "[$url=/^https:\\/\\/example\\.com\\//]##.ad",
                "[$url=/^https:\\/\\/example\\.com\\//]##.ad",
            ),
            (
                "[$path]fontanka.ru##.ad",
                "[$path]fontanka.ru##.ad",
            ),
        ]);
        for line in [
            "[$path=/forum]heise.de##.ad",
            r#"[$domain=/^(www\.)?dizibay\d+\.net$/]##div[class*="mobile-app-"]"#,
            r#"[$domain=/r+[4-9]f[a-z]{4}rof\.com/]#$#div[id^="ad_"] { zoom: 4% !important; }"#,
            "[$path=/news]example.com#$#.box { color: red !important; }",
        ] {
            let normalized = adguard_to_ubo(line);
            let parsed = parse_line(&normalized, SourceRef::default());
            assert!(
                matches!(parsed, ParsedLine::Rule(Rule::Cosmetic(_))),
                "{line} -> {normalized} -> {parsed:?}"
            );
        }
    }
}
