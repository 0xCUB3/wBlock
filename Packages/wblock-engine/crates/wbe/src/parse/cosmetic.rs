//! Cosmetic, scriptlet, and HTML-filter lines, after `normalize::adguard_to_ubo`.
//! Follows uBO's static-filtering-parser.js: the marker is the leftmost
//! `#@?(\$\?|\$|%|\?)?#` followed by a character (`reExtAnchor`), domains are a
//! comma list (`parseDomainList`), `+js()` arguments go through `ArglistParser`,
//! and selectors go through `ExtSelectorCompiler`. uBO's CSS parser (csstree)
//! is replaced by a scanner, so selector validation covers less than uBO's.

use crate::ast::{
    CosmeticBody, CosmeticRule, DomainList, DomainMatcher, ParsedLine, Rule, ScriptletRule,
    SourceRef,
};

/// uBO's `ExtSelectorCompiler` operator tables.
const PROCEDURAL_OPS: [&str; 17] = [
    "has-text",
    "if",
    "if-not",
    "matches-attr",
    "matches-css",
    "matches-css-after",
    "matches-css-before",
    "matches-media",
    "matches-path",
    "matches-prop",
    "matches-property",
    "min-text-length",
    "others",
    "shadow",
    "upward",
    "watch-attr",
    "xpath",
];
const ACTION_OPS: [&str; 4] = ["remove", "remove-attr", "remove-class", "style"];

/// Scriptlet name as uBO resolves it: the token without `.js`, matched exactly
/// against canonical names and aliases (`reng.aliases` in redirect-engine.js).
pub(crate) fn scriptlet_name(token: &str) -> Option<&'static str> {
    Some(match token {
        "abort-current-script" | "abort-current-inline-script" | "acis" | "acs" => {
            "abort-current-script"
        }
        "abort-on-property-read" | "aopr" => "abort-on-property-read",
        "abort-on-property-write" | "aopw" => "abort-on-property-write",
        "abort-on-stack-trace" | "aost" => "abort-on-stack-trace",
        "adjust-setInterval" | "nano-setInterval-booster" | "nano-sib" => "adjust-setInterval",
        "adjust-setTimeout" | "nano-setTimeout-booster" | "nano-stb" => "adjust-setTimeout",
        "alert-buster" => "alert-buster",
        "break-on-call" => "break-on-call",
        "call-nothrow" => "call-nothrow",
        "close-window" | "window-close-if" => "close-window",
        "disable-newtab-links" => "disable-newtab-links",
        "edit-element-object" => "edit-element-object",
        "edit-inbound-object" => "edit-inbound-object",
        "edit-object-on-getter" => "edit-object-on-getter",
        "edit-object-on-setter" => "edit-object-on-setter",
        "edit-outbound-object" => "edit-outbound-object",
        "edit-this-object" => "edit-this-object",
        "evaldata-prune" => "evaldata-prune",
        "freeze-element-property" => "freeze-element-property",
        "href-sanitizer" | "urlskip" => "href-sanitizer",
        "json-edit-fetch-request" => "json-edit-fetch-request",
        "json-edit-fetch-response" => "json-edit-fetch-response",
        "json-edit-xhr-request" => "json-edit-xhr-request",
        "json-edit-xhr-response" => "json-edit-xhr-response",
        "json-edit" => "json-edit",
        "json-prune-fetch-response" => "json-prune-fetch-response",
        "json-prune-xhr-response" => "json-prune-xhr-response",
        "json-prune" => "json-prune",
        "jsonl-edit-fetch-response" => "jsonl-edit-fetch-response",
        "jsonl-edit-xhr-response" => "jsonl-edit-xhr-response",
        "m3u-prune" => "m3u-prune",
        "mpegdash-prune" => "mpegdash-prune",
        "multiup" => "multiup",
        "noeval-if" | "prevent-eval-if" => "noeval-if",
        "nowebrtc" => "nowebrtc",
        "overlay-buster" => "overlay-buster",
        "prevent-addEventListener" | "addEventListener-defuser" | "aeld" => {
            "prevent-addEventListener"
        }
        "prevent-bab" | "bab-defuser" | "nobab" => "prevent-bab",
        "prevent-canvas" => "prevent-canvas",
        "prevent-clipboard-write" => "prevent-clipboard-write",
        "prevent-dialog" => "prevent-dialog",
        "prevent-fetch" | "no-fetch-if" => "prevent-fetch",
        "prevent-innerHTML" => "prevent-innerHTML",
        "prevent-navigation" => "prevent-navigation",
        "prevent-refresh" | "refresh-defuser" => "prevent-refresh",
        "prevent-requestAnimationFrame" | "no-requestAnimationFrame-if" | "norafif" => {
            "prevent-requestAnimationFrame"
        }
        "prevent-setInterval" | "no-setInterval-if" | "nosiif" | "setInterval-defuser" => {
            "prevent-setInterval"
        }
        "prevent-setTimeout" | "no-setTimeout-if" | "nostif" | "setTimeout-defuser" => {
            "prevent-setTimeout"
        }
        "prevent-window-open" | "nowoif" | "no-window-open-if" | "window.open-defuser" => {
            "prevent-window-open"
        }
        "prevent-xhr" | "no-xhr-if" => "prevent-xhr",
        "proxy-apply-config" => "proxy-apply-config",
        "remove-attr" | "ra" => "remove-attr",
        "remove-class" | "rc" => "remove-class",
        "remove-cookie" | "cookie-remover" => "remove-cookie",
        "remove-node-text" | "rmnt" => "remove-node-text",
        "set-attr" => "set-attr",
        "set-constant" | "set" => "set-constant",
        "set-cookie-reload" => "set-cookie-reload",
        "set-cookie" => "set-cookie",
        "set-local-storage-item" => "set-local-storage-item",
        "set-session-storage-item" => "set-session-storage-item",
        "spoof-css" => "spoof-css",
        "trusted-click-element" => "trusted-click-element",
        "trusted-create-html" => "trusted-create-html",
        "trusted-edit-element-object" => "trusted-edit-element-object",
        "trusted-edit-inbound-element" => "trusted-edit-inbound-element",
        "trusted-edit-inbound-object" => "trusted-edit-inbound-object",
        "trusted-edit-object-on-getter" => "trusted-edit-object-on-getter",
        "trusted-edit-object-on-setter" => "trusted-edit-object-on-setter",
        "trusted-edit-outbound-object" => "trusted-edit-outbound-object",
        "trusted-edit-this-object" => "trusted-edit-this-object",
        "trusted-json-edit-fetch-request" => "trusted-json-edit-fetch-request",
        "trusted-json-edit-fetch-response" => "trusted-json-edit-fetch-response",
        "trusted-json-edit-xhr-request" => "trusted-json-edit-xhr-request",
        "trusted-json-edit-xhr-response" => "trusted-json-edit-xhr-response",
        "trusted-json-edit" => "trusted-json-edit",
        "trusted-jsonl-edit-fetch-response" => "trusted-jsonl-edit-fetch-response",
        "trusted-jsonl-edit-xhr-response" => "trusted-jsonl-edit-xhr-response",
        "trusted-override-element-method" => "trusted-override-element-method",
        "trusted-prevent-dom-bypass" => "trusted-prevent-dom-bypass",
        "trusted-prevent-fetch" => "trusted-prevent-fetch",
        "trusted-prevent-xhr" => "trusted-prevent-xhr",
        "trusted-prune-inbound-object" => "trusted-prune-inbound-object",
        "trusted-prune-outbound-object" => "trusted-prune-outbound-object",
        "trusted-replace-argument" => "trusted-replace-argument",
        "trusted-replace-fetch-response" | "trusted-rpfr" => "trusted-replace-fetch-response",
        "trusted-replace-node-text" | "trusted-rpnt" | "replace-node-text" | "rpnt" => {
            "trusted-replace-node-text"
        }
        "trusted-replace-outbound-text" => "trusted-replace-outbound-text",
        "trusted-replace-xhr-response" => "trusted-replace-xhr-response",
        "trusted-set-attr" => "trusted-set-attr",
        "trusted-set-constant" | "trusted-set" => "trusted-set-constant",
        "trusted-set-cookie-reload" => "trusted-set-cookie-reload",
        "trusted-set-cookie" => "trusted-set-cookie",
        "trusted-set-local-storage-item" => "trusted-set-local-storage-item",
        "trusted-set-session-storage-item" => "trusted-set-session-storage-item",
        "trusted-suppress-native-method" => "trusted-suppress-native-method",
        "trusted-youtube-player-request" => "trusted-youtube-player-request",
        "trusted-youtube-backoff-recovery" => "trusted-youtube-backoff-recovery",
        "trusted-spotify-ad-media" => "trusted-spotify-ad-media",
        "webrtc-if" => "webrtc-if",
        "window.name-defuser" => "window.name-defuser",
        "xml-prune" => "xml-prune",
        // Legacy uBO names implemented by the bundled AdGuard library.
        "adg:ubo-noeval.js" | "noeval" => "adg:ubo-noeval.js",
        "adg:ubo-nofab.js" | "nofab" => "adg:ubo-nofab.js",
        "adg:ubo-popads.net.js" | "popads.net" => "adg:ubo-popads.net.js",
        "adg:ubo-popads-dummy.js" | "popads-dummy" => "adg:ubo-popads-dummy.js",
        "adg:ubo-google-ima.js" | "google-ima" => "adg:ubo-google-ima.js",
        "adg:ubo-fingerprint2.js" | "fingerprint2" => "adg:ubo-fingerprint2.js",
        "adg:ubo-std.js" | "std" => "adg:ubo-std.js",
        _ => return None,
    })
}

/// uBO's comment test (`reCommentLine`): `# ` or `####`, and lines starting
/// with `!` or `[adblock` (the caller handles `!` and `[`).
pub(crate) fn is_comment(line: &str) -> bool {
    if !line.starts_with('#') {
        return false;
    }
    line == "#"
        || line.starts_with("####")
        || line.as_bytes()[1..]
            .first()
            .is_some_and(u8::is_ascii_whitespace)
}

/// `raw` with its domain prefix rewritten to `domains`, so the runtime engine
/// sees the scope a rule was narrowed to.
pub(crate) fn with_domains(raw: &str, domains: &DomainList) -> String {
    let at = find_marker(raw).map_or(0, |(at, _)| at);
    // A regex from `[$domain=/regex/]` can contain `/,`, where `take_entry` closes `/regex/`.
    let domains: Vec<String> = domain_texts(domains).iter().map(|d| d.replace("/,", "/\\,")).collect();
    format!("{}{}", domains.join(","), &raw[at..])
}

/// Each domain of `domains` as filter text: includes, excludes with `~`,
/// and user-excluded sites with `~~`.
pub(crate) fn domain_texts(domains: &DomainList) -> Vec<String> {
    let mut parts: Vec<String> = domains.include.iter().map(DomainMatcher::text).collect();
    parts.extend(domains.exclude.iter().map(|m| format!("~{}", m.text())));
    parts.extend(domains.skip.iter().map(|m| format!("~~{}", m.text())));
    parts
}

/// Matches a uBO/AdGuard `#`-prefixed cosmetic/scriptlet marker (`reExtAnchor`)
/// requiring at least one byte after the marker.
fn match_hash_marker(rest: &[u8]) -> Option<&'static str> {
    match rest {
        [b'#', b'#', _, ..] => Some("##"),
        [b'#', b'@', b'#', _, ..] => Some("#@#"),
        [b'#', b'?', b'#', _, ..] => Some("#?#"),
        [b'#', b'@', b'?', b'#', _, ..] => Some("#@?#"),
        [b'#', b'%', b'#', _, ..] => Some("#%#"),
        [b'#', b'@', b'%', b'#', _, ..] => Some("#@%#"),
        [b'#', b'$', b'#', _, ..] => Some("#$#"),
        [b'#', b'@', b'$', b'#', _, ..] => Some("#@$#"),
        [b'#', b'$', b'?', b'#', _, ..] => Some("#$?#"),
        [b'#', b'@', b'$', b'?', b'#', _, ..] => Some("#@$?#"),
        _ => None,
    }
}

/// Leftmost cosmetic marker and its byte offset. The marker needs at least one
/// character after it (uBO's `.{1,2}` in `reExtAnchor`). An HTML marker only
/// counts when the text before it looks like a domain list.
pub(crate) fn find_marker(line: &str) -> Option<(usize, &'static str)> {
    find_marker_from(line, 0)
}

/// Same as `find_marker`, starting the search at byte offset `pos`.
pub(crate) fn find_marker_from(line: &str, mut pos: usize) -> Option<(usize, &'static str)> {
    let bytes = line.as_bytes();
    let mut domain_prefix = true;
    while let Some(offset) = memchr::memchr2(b'#', b'$', &bytes[pos..]) {
        let i = pos + offset;
        let rest = &bytes[i..];
        if bytes[i] == b'#' {
            if let Some(m) = match_hash_marker(rest) {
                return Some((i, m));
            }
        } else if domain_prefix {
            let html = match rest {
                [b'$', b'$', _, ..] => Some("$$"),
                [b'$', b'@', b'$', _, ..] => Some("$@$"),
                _ => None,
            };
            if let Some(m) = html {
                if !bytes[..i].iter().any(|&b| matches!(b, b'/' | b'|' | b'^' | b' ' | b'\t')) {
                    return Some((i, m));
                }
                domain_prefix = false;
            }
        }
        pos = i + 1;
    }
    None
}

/// Parse a cosmetic, scriptlet, or HTML-filter line. Returns `None` when the
/// line has no cosmetic marker (`##`, `#@#`, `#?#`, `#$#`, `#%#`, `##^`, ...),
/// so the caller treats it as a network filter.
pub(super) fn parse(line: &str, source: SourceRef) -> Option<ParsedLine> {
    if is_comment(line) {
        return Some(ParsedLine::Ignored);
    }
    let Some((at, marker)) = find_marker(line) else {
        return line.starts_with('#').then_some(ParsedLine::Ignored);
    };
    let exception = marker.starts_with("#@") || marker.starts_with("$@");
    let body = &line[at + marker.len()..];
    let domains = match parse_domains(&line[..at], body.starts_with("+js(")) {
        Ok(domains) => domains,
        Err(reject) => return Some(reject.into()),
    };
    match marker {
        "$$" | "$@$" => return Some(unsupported("AdGuard HTML filtering")),
        // AdGuard scriptlets with no uBO equivalent (the rest were rewritten
        // to `+js()` by the normalizer) and raw JavaScript run through
        // AdGuard's own scriptlet library and injector, as `adg:` calls.
        "#%#" | "#@%#" => return Some(adguard_script(body, exception, domains, source, line)),
        "#$#" | "#@$#" if body.contains('{') && body.trim_end().ends_with('}') => {
            let decls = &body[body.find('{').unwrap_or_default()..];
            if let Err(reason) = check_style(decls).and_then(|()| check_style_rule(body)) {
                return Some(invalid(reason));
            }
            if !crate::compile::cosmetic::valid_prelude(body) {
                return Some(invalid("malformed CSS prelude"));
            }
            return Some(ParsedLine::Rule(Rule::Cosmetic(CosmeticRule {
                source, raw: line.to_string(), exception, domains, matches_path: None,
                body: CosmeticBody::Style(body.trim().to_string()),
            })));
        }
        "#$#" | "#$?#" | "#@$#" | "#@$?#" => {
            return Some(unsupported("AdGuard CSS injection or ABP snippet"));
        }
        _ => {}
    }
    if let Some(inner) = body.strip_prefix("+js(").and_then(|s| s.strip_suffix(')')) {
        return Some(scriptlet(inner, exception, domains, source, line));
    }
    if body.starts_with("^responseheader(") {
        return Some(unsupported("response header removal: Safari DNR does not support responseHeaders"));
    }
    if let Some(html) = body.strip_prefix('^') {
        // Safari cannot edit a response, so `##^script:has-text(x)` becomes
        // `##+js(rmnt, script, x)`, as uBO's own lists do for such browsers.
        let Some(text) = script_text(html).filter(|_| exception || !domains.include.is_empty()) else {
            return Some(unsupported("HTML filtering"));
        };
        return Some(ParsedLine::Rule(Rule::Scriptlet(ScriptletRule {
            source,
            raw: line.to_string(),
            exception,
            domains,
            name: "remove-node-text".into(),
            args: vec!["script".into(), text],
        })));
    }
    let (matches_path, selector) = split_matches_path(body.trim());
    let body = match classify(selector) {
        Ok(Kind::Plain) => CosmeticBody::Hide(selector.to_string()),
        Ok(Kind::Procedural) => {
            // uBO rejects generic procedural and action filters unless
            // `allowGenericProceduralFilters` is set; generic exceptions are fine.
            if domains.include.is_empty() && !exception {
                return Some(invalid("generic procedural or action filter"));
            }
            if let Err(reason) = procedural(selector) { return Some(unsupported(reason)); }
            CosmeticBody::Procedural(selector.to_string())
        }
        Err(reason) => return Some(invalid(reason)),
    };
    Some(ParsedLine::Rule(Rule::Cosmetic(CosmeticRule {
        source,
        raw: line.to_string(),
        exception,
        domains,
        matches_path,
        body,
    })))
}

/// The text of an HTML filter that is exactly `script:has-text(text)`.
/// `None` too for a regex that may not compile in Safari: the scriptlet would
/// then match, and empty, every script.
fn script_text(html: &str) -> Option<String> {
    const HEAD: &str = "script:has-text";
    let html = html.trim();
    if !html.starts_with(HEAD) || find_close(html.as_bytes(), HEAD.len()).ok()? + 1 != html.len() {
        return None;
    }
    let text = unquote_text(html[HEAD.len() + 1..html.len() - 1].trim())?;
    let compiles = js_regex_source(&text).is_none_or(|src| regex::Regex::new(src).is_ok());
    (!text.is_empty() && compiles).then_some(text)
}

/// uBO's `compileText`: drops the quotes around `s` and their escapes.
fn unquote_text(s: &str) -> Option<String> {
    let Some(quote) = s.chars().next().filter(|c| matches!(c, '"' | '\'')) else {
        return Some(s.to_string());
    };
    let mut out = String::new();
    let mut chars = s[1..].chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => {
                let next = chars.next()?;
                if next != '\\' && next != quote {
                    out.push('\\');
                }
                out.push(next);
            }
            c if c == quote => return chars.as_str().is_empty().then_some(out),
            c => out.push(c),
        }
    }
    None
}

fn invalid(reason: impl Into<String>) -> ParsedLine {
    ParsedLine::Invalid {
        reason: reason.into(),
    }
}

fn unsupported(reason: impl Into<String>) -> ParsedLine {
    ParsedLine::Unsupported {
        reason: reason.into(),
    }
}

fn scriptlet(
    inner: &str,
    exception: bool,
    domains: DomainList,
    source: SourceRef,
    raw: &str,
) -> ParsedLine {
    let Some((token, args)) = split_args(inner, false) else {
        return invalid("malformed scriptlet arguments");
    };
    let name = if token.is_empty() {
        ""
    } else {
        match scriptlet_name(&token) {
            Some(name) => name,
            None => return unsupported(format!("unknown scriptlet '{token}'")),
        }
    };
    // uBO drops a non-exception with an empty name and only exceptions may
    // leave the name empty (`#@#+js()` disables all scriptlets on the domains).
    if name.is_empty() && (!exception || !args.is_empty()) {
        return invalid("scriptlet without a name");
    }
    if !exception {
        if let Err(reason) = check_scriptlet_args(name, &args) {
            return unsupported(reason);
        }
    }
    ParsedLine::Rule(Rule::Scriptlet(ScriptletRule {
        source,
        raw: raw.to_string(),
        exception,
        domains,
        name: name.to_string(),
        args,
    }))
}

/// Safe literal values accepted by uBO's `set-cookie` / `set-local-storage-item`
/// (`get-safe-cookie-values.fn` in resources.json).
const SAFE_COOKIE_VALUES: &[&str] = &[
    "accept", "reject",
    "accepted", "rejected", "notaccepted",
    "allow", "disallow", "deny",
    "allowed", "denied",
    "approved", "disapproved",
    "checked", "unchecked",
    "dismiss", "dismissed",
    "enable", "disable",
    "enabled", "disabled",
    "essential", "nonessential",
    "forbidden", "forever",
    "hide", "hidden",
    "necessary", "required",
    "ok",
    "on", "off",
    "true", "t", "false", "f",
    "yes", "y", "no", "n",
    "all", "none", "functional",
    "granted", "done",
    "decline", "declined",
    "closed", "next", "mandatory",
    "disagree", "agree",
    "set", "unset",
    "given",
];

/// Additional literal values accepted by uBO's `set-local-storage-item` /
/// `set-session-storage-item` (`set-local-storage-item.fn`).
const SAFE_STORAGE_VALUES: &[&str] = &[
    "", "undefined", "null", "{}", "[]", "\"\"", "$remove$",
];

/// Matches JS `/^("?)(.+)\1$/`: strips one pair of surrounding `"` when the
/// inner slice is non-empty.
fn unquote_double_quotes(s: &str) -> &str {
    s.strip_prefix('"')
        .and_then(|inner| inner.strip_suffix('"'))
        .filter(|inner| !inner.is_empty())
        .unwrap_or(s)
}

/// Matches JS `/^-?\d+$/` (or `/^\d+$/` when `min >= 0`) within `[min, max]`.
fn is_scriptlet_int(s: &str, min: i32, max: i32) -> bool {
    let digits = if min < 0 {
        s.strip_prefix('-').unwrap_or(s)
    } else {
        s
    };
    !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
        && s.parse::<i32>().is_ok_and(|n| (min..=max).contains(&n))
}

fn is_safe_cookie_value(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    let unquoted = unquote_double_quotes(&lower);
    SAFE_COOKIE_VALUES.contains(&unquoted) || is_scriptlet_int(unquoted, -32767, 32767)
}

fn is_safe_storage_value(raw: &str) -> bool {
    let mapped = match raw {
        "emptyArr" => "[]",
        "emptyObj" => "{}",
        _ => raw,
    };
    let lower = mapped.to_ascii_lowercase();
    let unquoted = unquote_double_quotes(&lower);
    SAFE_STORAGE_VALUES.contains(&unquoted)
        || SAFE_COOKIE_VALUES.contains(&unquoted)
        || is_scriptlet_int(unquoted, -32767, 32767)
}

fn is_valid_cookie_path(path: &str) -> bool {
    matches!(path, "" | "/" | "none")
}

/// Rejects non-exception scriptlet calls whose parameter values the bundled
/// uBO scriptlets reject with an immediate no-op return, so the filter viewer
/// marks them unsupported and the engine does not ship dead rules.
fn check_scriptlet_args(name: &str, args: &[String]) -> Result<(), &'static str> {
    let arg = |i: usize| args.get(i).map(String::as_str).unwrap_or("");
    match name {
        "set-cookie" | "set-cookie-reload" => {
            if arg(0).is_empty() {
                return Err("set-cookie requires a cookie name");
            }
            if !is_safe_cookie_value(arg(1)) {
                return Err("unsupported set-cookie value");
            }
            if !is_valid_cookie_path(arg(2)) {
                return Err("unsupported set-cookie path");
            }
        }
        "trusted-set-cookie" | "trusted-set-cookie-reload" => {
            if arg(0).is_empty() {
                return Err("trusted-set-cookie requires a cookie name");
            }
            let expires = arg(2);
            if !expires.is_empty()
                && expires != "1day"
                && expires != "1year"
                && !expires.bytes().all(|b| b.is_ascii_digit())
            {
                return Err("unsupported trusted-set-cookie expiration");
            }
            if !is_valid_cookie_path(arg(3)) {
                return Err("unsupported trusted-set-cookie path");
            }
        }
        "set-local-storage-item" | "set-session-storage-item" => {
            if arg(0).is_empty() {
                return Err("storage scriptlet requires a key");
            }
            if !is_safe_storage_value(arg(1)) {
                return Err("unsupported storage item value");
            }
        }
        "trusted-set-local-storage-item" | "trusted-set-session-storage-item" => {
            if arg(0).is_empty() {
                return Err("storage scriptlet requires a key");
            }
        }
        "set-attr" => {
            if arg(0).is_empty() || arg(1).is_empty() {
                return Err("set-attr requires selector and attribute");
            }
            let value = arg(2);
            let lower = value.to_ascii_lowercase();
            let valid = matches!(lower.as_str(), "" | "false" | "true")
                || is_scriptlet_int(value, 0, 32767)
                || (value.len() >= 3
                    && value.starts_with('[')
                    && value.ends_with(']')
                    && !value.contains(['\n', '\r']));
            if !valid {
                return Err("unsupported set-attr value");
            }
        }
        "trusted-set-attr" => {
            if arg(0).is_empty() || arg(1).is_empty() {
                return Err("trusted-set-attr requires selector and attribute");
            }
        }
        _ => {}
    }
    Ok(())
}

/// An AdGuard `#%#` rule: `//scriptlet('name', ...)` becomes the call
/// `["adg:name", ...]`, anything else the call `["adg:js", code]`.
fn adguard_script(
    body: &str,
    exception: bool,
    domains: DomainList,
    source: SourceRef,
    raw: &str,
) -> ParsedLine {
    let (name, args) = match body
        .strip_prefix("//scriptlet(")
        .and_then(|s| s.strip_suffix(')'))
    {
        Some(inner) => {
            let Some((token, args)) = split_args(inner, true) else {
                return invalid("malformed AdGuard scriptlet arguments");
            };
            if token.is_empty() {
                return invalid("scriptlet without a name");
            }
            if !exception && strip_adg_base(&token) == "inject-css-in-shadow-dom" {
                let css = args.first().map(String::as_str).unwrap_or("");
                if let Err(reason) = check_style(css) {
                    return invalid(reason);
                }
                if css.to_ascii_lowercase().contains("@import") {
                    return invalid("forbidden @import in style");
                }
            }
            (format!("adg:{token}"), args)
        }
        None if body.trim().is_empty() => return invalid("empty AdGuard JavaScript rule"),
        None => (ADGUARD_JS.to_string(), vec![body.to_string()]),
    };
    ParsedLine::Rule(Rule::Scriptlet(ScriptletRule {
        source,
        raw: raw.to_string(),
        exception,
        domains,
        name,
        args,
    }))
}

/// The call name for a raw AdGuard `#%#` script.
pub(crate) const ADGUARD_JS: &str = "adg:js";

fn strip_adg_base(mut s: &str) -> &str {
    s = s.strip_prefix("ubo-").unwrap_or(s);
    while let Some(rest) = s.strip_suffix(".js") {
        s = rest;
    }
    s
}

/// Calls only trusted lists may make: uBO's `trusted-*` scriptlets, AdGuard's,
/// raw JavaScript, and AdGuard's unchecked `set-attr` / `prevent-innerHTML`.
pub(crate) fn is_trusted_only(name: &str) -> bool {
    if name.starts_with("trusted-") || name == ADGUARD_JS {
        return true;
    }
    name.strip_prefix("adg:").is_some_and(|rest| {
        let base = strip_adg_base(rest);
        base.starts_with("trusted-") || matches!(base, "set-attr" | "prevent-innerHTML")
    })
}

/// uBO's `ArglistParser`, reading one argument from `s` at `beg`. Arguments
/// are separated by `,`, or by the closing quote when they start with one.
#[derive(Clone, Copy)]
pub(crate) struct Arg {
    pub beg: usize,
    pub end: usize,
    /// Position after the separator (or the end of `s`).
    pub sep_end: usize,
    /// The argument holds escaped separators and needs `normalize_arg`.
    pub transform: bool,
    /// Unquoted while the caller requires quotes.
    pub failed: bool,
    sep: u8,
}

pub(crate) fn next_arg(s: &str, beg: usize, must_quote: bool) -> Arg {
    let b = s.as_bytes();
    let len = b.len();
    let quote_beg = beg + left_ws(&s[beg..]);
    let qc = b.get(quote_beg).copied().unwrap_or(0);
    if matches!(qc, b'"' | b'\'' | b'`') {
        let (arg_end, transform) = scan_separator(b, quote_beg + 1, qc);
        if arg_end != len {
            let mut sep_end = arg_end + 1;
            sep_end += left_ws(&s[sep_end..]);
            if sep_end == len {
                return Arg {
                    beg: quote_beg + 1,
                    end: arg_end,
                    sep_end,
                    transform,
                    failed: false,
                    sep: qc,
                };
            }
            if b[sep_end] == b',' {
                return Arg {
                    beg: quote_beg + 1,
                    end: arg_end,
                    sep_end: sep_end + 1,
                    transform,
                    failed: false,
                    sep: qc,
                };
            }
        }
    }
    let (arg_end, transform) = scan_separator(b, quote_beg, b',');
    let sep_end = if arg_end < len { arg_end + 1 } else { arg_end };
    let end = arg_end - right_ws(&s[..arg_end]);
    Arg {
        beg: quote_beg,
        end,
        sep_end,
        transform,
        failed: must_quote,
        sep: b',',
    }
}

/// Index of the next `sep` not escaped by an odd run of backslashes.
fn scan_separator(b: &[u8], from: usize, sep: u8) -> (usize, bool) {
    let mut at = from;
    let mut transform = false;
    while at < b.len() {
        let Some(pos) = b[at..].iter().position(|&c| c == sep).map(|p| p + at) else {
            return (b.len(), transform);
        };
        let backslashes = b[..pos].iter().rev().take_while(|&&c| c == b'\\').count();
        if backslashes % 2 == 0 {
            return (pos, transform);
        }
        transform = true;
        at = pos + 1;
    }
    (at, transform)
}

/// uBO's `ArglistParser.normalizeArg`: drops one backslash in front of each
/// escaped `sep`, in a single linear forward pass.
fn normalize_arg(s: &str, sep: u8) -> String {
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            let bs_start = i;
            while i < bytes.len() && bytes[i] == b'\\' {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == sep && (i - bs_start) % 2 == 1 {
                out.push_str(&s[start..i - 1]);
                start = i;
            }
        } else {
            i += 1;
        }
    }
    out.push_str(&s[start..]);
    out
}

fn value(s: &str, arg: Arg) -> String {
    let raw = s.get(arg.beg..arg.end).unwrap_or("");
    if arg.transform {
        normalize_arg(raw, arg.sep)
    } else {
        raw.to_string()
    }
}

/// Token (without `.js`) and arguments of an argument list, as uBO's
/// `getScriptletArgs` returns them. `must_quote` is AdGuard's flavor, where
/// every argument has to be quoted. `None` when an argument is unquoted there.
pub(crate) fn split_args(s: &str, must_quote: bool) -> Option<(String, Vec<String>)> {
    let first = next_arg(s, 0, must_quote);
    if first.failed {
        return None;
    }
    let token = s.get(first.beg..first.end).unwrap_or("");
    let token = token.strip_suffix(".js").unwrap_or(token).to_string();
    let rest = &s[first.sep_end.min(s.len())..];
    let mut args = Vec::new();
    let mut i = 0;
    while i != rest.len() {
        let arg = next_arg(rest, i, must_quote);
        if arg.failed {
            return None;
        }
        args.push(value(rest, arg));
        i = arg.sep_end;
    }
    Some((token, args))
}

fn left_ws(s: &str) -> usize {
    s.len() - s.trim_start().len()
}

fn right_ws(s: &str) -> usize {
    s.len() - s.trim_end().len()
}

/// Why a domain list was rejected: uBO's error or its unsupported-but-valid case.
enum Reject {
    Invalid(String),
    Unsupported(&'static str),
}

impl From<Reject> for ParsedLine {
    fn from(reject: Reject) -> Self {
        match reject {
            Reject::Invalid(reason) => invalid(reason),
            Reject::Unsupported(reason) => unsupported(reason),
        }
    }
}

/// uBO's `parseDomainList` with the ext-list flags: `,` separated, `~` to
/// exclude, `google.*` entities, `/regex/` (and `[$domain=/regex/]`), and
/// with `ancestors`, `name>>`.
fn parse_domains(list: &str, ancestors: bool) -> Result<DomainList, Reject> {
    let mut out = DomainList::default();
    let mut rest = list;
    let mut universal = false;
    // Ancestor and path entries are skipped; the others still apply. A rule
    // left without includes would widen to every site, so it is dropped.
    let mut skipped = None;
    if list.is_empty() {
        return Ok(out);
    }
    loop {
        let (entry, next) = take_entry(rest);
        if entry == "*" {
            universal = true;
        } else if let Some(site) = entry.strip_prefix("~~") {
            match parse_domain(site, false) {
                Ok((false, m @ (DomainMatcher::Hostname(_) | DomainMatcher::Entity(_)))) => {
                    out.skip.push(m);
                }
                _ => return Err(Reject::Invalid(format!("bad domain '{entry}'"))),
            }
        } else {
            match parse_domain(entry, ancestors) {
                Ok((true, matcher)) => out.exclude.push(matcher),
                Ok((false, matcher)) => out.include.push(matcher),
                Err(reject @ Reject::Unsupported(_)) if !entry.starts_with('~') => skipped = Some(reject),
                Err(reject) => return Err(reject),
            }
        }
        match next {
            Some(r) => rest = r,
            None => {
                if let Some(reject) = skipped.filter(|_| out.include.is_empty() && !universal) {
                    return Err(reject);
                }
                if universal { out.include.clear(); }
                return Ok(out);
            }
        }
    }
}

/// One domain-list entry and the rest after its separator. A regex entry runs
/// to a `/` followed by `,` or the end, so it may contain commas.
fn take_entry(s: &str) -> (&str, Option<&str>) {
    let body = s.strip_prefix('~').unwrap_or(s);
    let is_regex = body.starts_with('/') || body.starts_with("[$domain=/");
    let end = if is_regex {
        let close = if body.starts_with('/') { "/" } else { "/]" };
        let from = s.len() - body.len() + if body.starts_with('/') { 1 } else { 10 };
        let mut at = from;
        loop {
            match s[at..].find(close) {
                None => break s.len(),
                Some(p) => {
                    let after = at + p + close.len();
                    if after == s.len() || s.as_bytes()[after] == b',' {
                        break after;
                    }
                    at = after;
                }
            }
        }
    } else {
        s.find(',').unwrap_or(s.len())
    };
    let next = s
        .get(end + 1..)
        .filter(|_| s.as_bytes().get(end) == Some(&b','));
    (&s[..end], next)
}

fn parse_domain(entry: &str, ancestors: bool) -> Result<(bool, DomainMatcher), Reject> {
    let (negated, p) = match entry.strip_prefix('~') {
        Some(p) => (true, p),
        None => (false, entry),
    };
    if p.is_empty() {
        return Err(Reject::Invalid("empty domain".into()));
    }
    if let Some(re) = p
        .strip_prefix("[$domain=/")
        .and_then(|r| r.strip_suffix("/]"))
        .filter(|re| scan_separator(re.as_bytes(), 0, b'/').0 == re.len())
    {
        if has_more_modifiers(re) {
            return Err(Reject::Invalid(format!("bad domain '{p}'")));
        }
        return Ok((negated, DomainMatcher::Regex(re.to_string())));
    }
    if p.starts_with('/') {
        return match p.strip_prefix('/').and_then(|r| r.strip_suffix('/')) {
            Some(re) if !re.is_empty() => Ok((negated, DomainMatcher::Regex(re.to_string()))),
            _ => Err(Reject::Invalid("unterminated domain regex".into())),
        };
    }
    // uBO 1.64 matches `host/path` when the page's path starts with `path`,
    // so a lone `/` is the host itself (BPC: `irishexaminer.com/##+js(...)`).
    if let Some(host) = p.strip_suffix('/').filter(|h| !h.contains(['/', '>'])) {
        return parse_domain(&entry[..entry.len() - 1], false).map_err(|_| Reject::Invalid(format!("bad domain '{host}/'")));
    }
    // uBO tests `name>>` against each ancestor frame, in its scriptlet lookup only.
    if let Some(host) = p.strip_suffix(">>").filter(|h| ancestors && !h.contains(['/', '>', '~'])) {
        return match parse_domain(host, false) {
            Ok((_, m @ (DomainMatcher::Hostname(_) | DomainMatcher::Entity(_)))) => Ok((negated, DomainMatcher::Ancestor(Box::new(m)))),
            _ => Err(Reject::Invalid(format!("bad domain '{p}'"))),
        };
    }
    if p.contains(">>") || p.contains('/') {
        let host = p.split(['/', '>']).next().unwrap_or(p);
        return match hostname(host.strip_suffix(".*").unwrap_or(host)) {
            Some(_) => Err(Reject::Unsupported("domain ancestor or path")),
            None => Err(Reject::Invalid(format!("bad domain '{p}'"))),
        };
    }
    if p == "*" {
        return Err(Reject::Unsupported("wildcard domain"));
    }
    if let Some(entity) = p.strip_suffix(".*") {
        return match hostname(entity) {
            Some(e) => Ok((negated, DomainMatcher::Entity(e))),
            None => Err(Reject::Invalid(format!("bad entity '{p}'"))),
        };
    }
    match hostname(p) {
        Some(h) => Ok((negated, DomainMatcher::Hostname(h))),
        None => Err(Reject::Invalid(format!("bad domain '{p}'"))),
    }
}

fn has_more_modifiers(mods: &str) -> bool {
    let bytes = mods.as_bytes();
    let (mut i, mut brace) = (0usize, 0usize);
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => i += 1,
            b'{' => brace += 1,
            b'}' => brace = brace.saturating_sub(1),
            b',' if brace == 0 => return true,
            _ => {}
        }
        i += 1;
    }
    false
}

/// Lowercase, punycode-encoded hostname, or `None` when uBO would reject it.
fn hostname(s: &str) -> Option<String> {
    let lower = if s.is_ascii() {
        s.to_ascii_lowercase()
    } else {
        idna::domain_to_ascii(s).ok()?
    };
    let valid = !lower.is_empty()
        && lower.split('.').all(|label| {
            !label.is_empty()
                && label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
        });
    valid.then_some(lower)
}

/// `:matches-path(...)` at the start or the end of a selector.
fn split_matches_path(sel: &str) -> (Option<String>, &str) {
    const OP: &str = ":matches-path(";
    if sel.starts_with(OP) {
        if let Ok(close) = find_close(sel.as_bytes(), OP.len() - 1) {
            return (
                Some(sel[OP.len()..close].to_string()),
                sel[close + 1..].trim_start(),
            );
        }
    }
    if sel.ends_with(')') {
        if let Some(at) = sel.rfind(OP) {
            let open = at + OP.len() - 1;
            if find_close(sel.as_bytes(), open) == Ok(sel.len() - 1) {
                return (
                    Some(sel[open + 1..sel.len() - 1].to_string()),
                    sel[..at].trim_end(),
                );
            }
        }
    }
    (None, sel)
}

#[derive(PartialEq, Eq)]
enum Kind {
    Plain,
    Procedural,
}

/// Index of the `)` closing the `(` at `open`, skipping quotes, brackets, and
/// escapes.
fn find_close(b: &[u8], open: usize) -> Result<usize, String> {
    let mut depth = 0usize;
    let mut i = open;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            // An operator argument is text to uBO, so a stray quote is not an error.
            q @ (b'"' | b'\'') => i = skip_string(b, i, q).unwrap_or(i + 1),
            b'[' => i = skip_bracket(b, i)?,
            b'(' => {
                depth += 1;
                i += 1;
            }
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return Ok(i);
                }
                i += 1;
            }
            _ => i += 1,
        }
    }
    Err("unbalanced parentheses".into())
}

fn skip_string(b: &[u8], start: usize, quote: u8) -> Result<usize, String> {
    let mut i = start + 1;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            c if c == quote => return Ok(i + 1),
            _ => i += 1,
        }
    }
    Err("unterminated string".into())
}

fn skip_bracket(b: &[u8], start: usize) -> Result<usize, String> {
    let mut i = start + 1;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            q @ (b'"' | b'\'') => i = skip_string(b, i, q)?,
            b']' => return Ok(i + 1),
            _ => i += 1,
        }
    }
    Err("unterminated attribute selector".into())
}

/// Plain CSS or procedural/action selector, with uBO's validity rules that
/// apply without a CSS parser.
fn classify(sel: &str) -> Result<Kind, String> {
    if sel.is_empty() {
        return Err("empty selector".into());
    }
    if sel.starts_with(['+', '>', '~']) {
        return Err("relative selector at top level".into());
    }
    if sel.ends_with(['+', '>', '~']) {
        return Err("selector ends with a combinator".into());
    }
    let b = sel.as_bytes();
    let mut kind = Kind::Plain;
    let mut pseudo_element = false;
    let mut proc_op = false;
    let mut depth = 0usize;
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            q @ (b'"' | b'\'') => i = skip_string(b, i, q)?,
            b'[' => i = skip_bracket(b, i)?,
            b'(' => {
                depth += 1;
                i += 1;
            }
            b')' => {
                depth = depth.checked_sub(1).ok_or("unbalanced parentheses")?;
                i += 1;
            }
            b':' if b.get(i + 1) == Some(&b':') => {
                pseudo_element = true;
                i += 2;
            }
            b':' => {
                let start = i + 1;
                let end = start
                    + b[start..]
                        .iter()
                        .take_while(|c| c.is_ascii_alphanumeric() || **c == b'-' || **c == b'_')
                        .count();
                let name = &sel[start..end];
                if name.starts_with("-abp-") || name == "content" {
                    return Err(format!("unsupported operator ':{name}'"));
                }
                let is_action = ACTION_OPS.contains(&name);
                if is_action || PROCEDURAL_OPS.contains(&name) {
                    kind = Kind::Procedural;
                    proc_op |= !is_action;
                    if b.get(end) != Some(&b'(') {
                        return Err(format!("':{name}' needs arguments"));
                    }
                    // Arguments are not selectors, so they are not scanned.
                    let close = find_close(b, end)?;
                    check_args(name, sel[end + 1..close].trim())?;
                    i = close + 1;
                } else {
                    // CSS forbids nesting `:has()`, so uBO runs it procedurally.
                    if !proc_op && name == "has" && b.get(end) == Some(&b'(') {
                        let close = find_close(b, end)?;
                        if sel[end + 1..close].contains(":has(") {
                            kind = Kind::Procedural;
                            proc_op = true;
                        }
                    }
                    i = end;
                }
            }
            b'.' | b'#' if depth == 0 && b.get(i + 1).is_some_and(u8::is_ascii_digit) => {
                return Err("class or id starts with a digit".into());
            }
            _ => i += 1,
        }
    }
    if depth != 0 {
        return Err("unbalanced parentheses".into());
    }
    // uBO rejects a pseudo-element with a procedural operator, but not with an
    // action such as `:style()` (compileSelector checks ProceduralSelector only).
    if proc_op && pseudo_element {
        return Err("pseudo-element with a procedural operator".into());
    }
    Ok(kind)
}

/// Compile our procedural dialect ourselves. Passing it to adblock-rust would
/// let unrecognized operators become plain hide selectors.
pub(crate) fn procedural(sel: &str) -> Result<serde_json::Value, String> {
    use serde_json::json;
    fn chain(sel: &str, level: usize) -> Result<serde_json::Value, String> {
        if level > 32 { return Err("procedural nesting exceeds 32".into()); }
        let b = sel.as_bytes();
        let (mut i, mut start) = (0, 0);
        let mut ops = Vec::new();
        let mut action = None;
        while i < b.len() {
            match b[i] {
                b'\\' => { i += 2; continue; }
                b'[' => { i = skip_bracket(b, i)?; continue; }
                b':' => {},
                _ => { i += 1; continue; }
            }
            let end = i + 1 + b[i+1..].iter().take_while(|c| c.is_ascii_alphanumeric() || **c == b'-').count();
            let name = &sel[i+1..end];
            if b.get(end) != Some(&b'(') { i = end.max(i + 1); continue; }
            let close = find_close(b, end)?;
            let arg = &sel[end+1..close];
            // `:has()` is always emulated. `:not()`, `:is()` and `:where()` stay
            // CSS unless they hold an operator, so a selector list around them
            // is not split into stray `, ...` segments.
            let procedural_arg = classify(arg).is_ok_and(|k| k == Kind::Procedural);
            let nested = matches!(name, "has" | "if" | "if-not")
                || (matches!(name, "not" | "is" | "where") && (procedural_arg || arg.contains(":has(")));
            if !nested && !PROCEDURAL_OPS.contains(&name) && !ACTION_OPS.contains(&name) {
                // Native functional pseudos are kept intact; an extended
                // operator inside one cannot safely be passed through as CSS.
                if procedural_arg {
                    return Err(format!("procedural operator nested in unsupported :{name}"));
                }
                i = close + 1; continue;
            }
            if !sel[start..i].trim().is_empty() {
                let mut css = sel[start..i].to_string();
                if css.trim_end().ends_with(['>', '+', '~']) { css.push('*'); }
                ops.push(json!({"type":"css-selector", "arg":css}));
            }
            if ACTION_OPS.contains(&name) {
                if level != 0 || !sel[close+1..].trim().is_empty() { return Err("procedural action must end the outer selector".into()); }
                action = Some(json!({"type":name,"arg":arg.trim()}));
            } else {
                let arg = if nested { chain(arg, level + 1)?["selector"].clone() } else { json!(arg.trim()) };
                ops.push(json!({"type":name,"arg":arg}));
            }
            i = close + 1;
            start = i;
        }
        if !sel[start..].trim().is_empty() { ops.push(json!({"type":"css-selector", "arg": &sel[start..]})); }
        if ops.is_empty() { ops.push(json!({"type":"css-selector", "arg":"*"})); }
        for op in &ops {
            if op["type"] != "css-selector" && op["type"] != "shadow" { continue; }
            let css = op["arg"].as_str().unwrap().trim();
            let css = if css.is_empty() { "*" } else { css };
            let relative = css.starts_with(['>', '+', '~']);
            let css = if relative { format!("* {css}") } else { css.to_string() };
            if !crate::compile::cosmetic::valid_selector(&css) {
                return Err(format!("procedural: unsupported or invalid CSS segment {css}"));
            }
        }
        let mut result = json!({"selector": ops});
        if let Some(action) = action { result["action"] = action; }
        Ok(result)
    }
    chain(sel, 0)
}

fn check_args(name: &str, arg: &str) -> Result<(), String> {
    match name {
        "remove" | "others" if !arg.is_empty() => Err(format!(":{name}() takes no argument")),
        "remove" | "others" | "watch-attr" | "shadow" => Ok(()),
        "min-text-length" => arg
            .parse::<u32>()
            .map(|_| ())
            .map_err(|_| "non-integer :min-text-length".into()),
        _ if arg.is_empty() => Err(format!(":{name}() needs an argument")),
        "style" => check_style(arg),
        _ => Ok(()),
    }
}

/// uBO's `compileStyleProperties` guard: no `url(`, `image-set(`, `//` (even
/// with spaces between), `\` or `/*`, so injected CSS cannot load anything or
/// smuggle such text past the check.
fn check_style(style: &str) -> Result<(), String> {
    let lower = style.to_ascii_lowercase();
    let slashes = lower.match_indices('/').any(|(i, _)| lower[i + 1..].trim_start().starts_with('/'));
    if lower.contains("url(") || lower.contains("image-set(") || lower.contains('\\') || lower.contains("/*") || slashes {
        return Err("forbidden URL, comment or escape in style".into());
    }
    Ok(())
}

/// Ensures a `#$#`/`#@$#` body is a single closed CSS rule with no `@import`.
fn check_style_rule(body: &str) -> Result<(), String> {
    use cssparser::Token;
    let not_one = || "style is not a single rule".to_string();
    if body.to_ascii_lowercase().contains("@import") {
        return Err("@import in style".into());
    }
    let text = format!("{body};");
    let mut input = cssparser::ParserInput::new(&text);
    let mut parser = cssparser::Parser::new(&mut input);
    loop {
        match parser.next() {
            Ok(Token::CurlyBracketBlock) => break,
            Ok(Token::AtKeyword(name)) if name.eq_ignore_ascii_case("import") => return Err("@import in style".into()),
            Ok(Token::Semicolon | Token::CloseParenthesis | Token::CloseSquareBracket | Token::CloseCurlyBracket) | Err(_) => return Err(not_one()),
            Ok(_) => {}
        }
    }
    parser.expect_semicolon().and_then(|()| parser.expect_exhausted()).map_err(|_| not_one())
}

/// Rejects untrusted cosmetic rules with pathological `:xpath()` or backtracking JS regexes.
pub(crate) fn untrusted_cosmetic_unsafe(rule: &CosmeticRule) -> Option<&'static str> {
    if rule.matches_path.as_deref().and_then(|mp| js_regex_source(mp.trim())).is_some_and(is_unsafe_js_regex) {
        return Some("untrusted backtracking regex");
    }
    let CosmeticBody::Procedural(sel) = &rule.body else { return None };
    let (b, mut i) = (sel.as_bytes(), 0);
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            b'[' => i = skip_bracket(b, i).ok()?,
            b':' => {
                let start = i + 1;
                let end = start + b[start..].iter().take_while(|c| c.is_ascii_alphanumeric() || **c == b'-').count();
                let name = &sel[start..end];
                if b.get(end) == Some(&b'(') {
                    if let Ok(close) = find_close(b, end) {
                        let arg = sel[end + 1..close].trim();
                        if name == "xpath" {
                            if is_unsafe_xpath(arg) { return Some("untrusted complex xpath"); }
                            i = close + 1;
                            continue;
                        }
                        if matches!(name, "has-text" | "matches-attr" | "matches-css" | "matches-css-before"
                            | "matches-css-after" | "matches-prop" | "matches-property" | "matches-path")
                        {
                            if has_unsafe_regex_arg(arg) { return Some("untrusted backtracking regex"); }
                            i = close + 1;
                            continue;
                        }
                    }
                }
                i = end.max(i + 1);
            }
            _ => i += 1,
        }
    }
    None
}

/// Rejects untrusted scriptlet rules carrying catastrophic-backtracking JS `/regex/` args.
pub(crate) fn untrusted_scriptlet_unsafe(rule: &ScriptletRule) -> Option<&'static str> {
    rule.args.iter().any(|a| has_unsafe_regex_arg(a.trim())).then_some("untrusted backtracking regex")
}

fn has_unsafe_regex_arg(arg: &str) -> bool {
    let trimmed = arg.trim().trim_matches('"').trim_matches('\'');
    if let Some(re) = js_regex_source(trimmed) {
        return is_unsafe_js_regex(re);
    }
    // `:matches-attr(/k/=/v/)`, `:matches-css(prop: /v/)`, `:matches-prop(a=/v/)`.
    ['=', ':'].into_iter().filter_map(|sep| trimmed.split_once(sep)).any(|(l, r)| {
        js_regex_source(l.trim()).is_some_and(is_unsafe_js_regex)
            || js_regex_source(r.trim()).is_some_and(is_unsafe_js_regex)
    })
}

/// Extracts the pattern source from a JS regex literal `/pattern/flags`.
fn js_regex_source(s: &str) -> Option<&str> {
    let rest = s.strip_prefix('/')?;
    let last = rest.rfind('/').filter(|&n| n > 0)?;
    rest[last + 1..].bytes().all(|c| b"dgimsuvy".contains(&c)).then_some(&rest[..last])
}

/// Structural bound on untrusted `:xpath(...)` to stop O(N^2)/O(N^3) DOM scans.
fn is_unsafe_xpath(expr: &str) -> bool {
    if expr.len() > 512 { return true; }
    let (b, mut i, mut depth, mut pred_depth) = (expr.as_bytes(), 0usize, 0usize, 0usize);
    let (mut pred_scans, mut prev_non_ws) = ([0u8; 9], 0u8);
    while i < b.len() {
        match b[i] {
            q @ (b'"' | b'\'') => {
                i += 1;
                while i < b.len() && b[i] != q { i += 1; }
                i += 1;
                prev_non_ws = q;
            }
            b'[' => {
                depth += 1;
                pred_depth += 1;
                if depth > 8 || pred_depth >= pred_scans.len() { return true; }
                pred_scans[pred_depth] = 0;
                prev_non_ws = b'[';
                i += 1;
            }
            b']' => { depth = depth.saturating_sub(1); pred_depth = pred_depth.saturating_sub(1); prev_non_ws = b']'; i += 1; }
            b'(' => { depth += 1; if depth > 8 { return true; } prev_non_ws = b'('; i += 1; }
            b')' => { depth = depth.saturating_sub(1); prev_non_ws = b')'; i += 1; }
            b'/' => {
                let is_double = b.get(i + 1) == Some(&b'/');
                let root_anchored = !matches!(prev_non_ws, b'.' | b')' | b']' | b'*' | b'_') && !prev_non_ws.is_ascii_alphanumeric();
                if (pred_depth >= 1 && root_anchored) || (is_double && pred_depth >= 2) { return true; }
                if is_double && pred_depth == 1 {
                    pred_scans[1] += 1;
                    if pred_scans[1] >= 2 { return true; }
                }
                prev_non_ws = b'/';
                i += 1 + usize::from(is_double);
            }
            c if c.is_ascii_alphabetic() => {
                let start = i;
                while i < b.len() && (b[i].is_ascii_alphanumeric() || matches!(b[i], b'-' | b'_')) { i += 1; }
                let word = &expr[start..i];
                if word.eq_ignore_ascii_case("translate") && expr[i..].trim_start().starts_with('(') {
                    if let Some(open) = expr[i..].find('(').map(|o| i + o) {
                        if find_close(b, open).map_or(true, |close| close - open > 128) { return true; }
                    }
                }
                if pred_depth >= 1 && expr[i..].starts_with("::")
                    && matches!(word, "following" | "preceding" | "following-sibling" | "preceding-sibling"
                        | "ancestor" | "ancestor-or-self" | "descendant" | "descendant-or-self")
                {
                    if pred_depth >= 2 || matches!(word, "following" | "preceding" | "ancestor" | "ancestor-or-self") {
                        return true;
                    }
                    pred_scans[1] += 1;
                    if pred_scans[1] >= 2 { return true; }
                }
                prev_non_ws = b[i - 1];
            }
            c if c.is_ascii_whitespace() => i += 1,
            c => { prev_non_ws = c; i += 1; }
        }
    }
    false
}

/// Structural ReDoS guard for untrusted JS RegExp patterns.
fn is_unsafe_js_regex(src: &str) -> bool {
    if src.len() > 2048 { return true; }
    #[derive(Clone, Copy, Default)]
    struct Frame {
        has_var_repeat: bool,
        has_alt: bool,
        alt_ambiguous: bool,
        branch_start: bool,
        seen_lits: u128,
        wide_wildcards: u8,
        last_wide: bool,
        last_atom_var: bool,
        last_atom_wide: bool,
        last_atom_wildcard: bool,
    }
    impl Frame {
        fn start_ambig(&mut self) {
            if self.branch_start { self.branch_start = false; self.alt_ambiguous = true; }
        }
        fn set_atom(&mut self, var: bool, wide: bool, wildcard: bool) {
            self.last_atom_var = var;
            self.last_atom_wide = wide;
            self.last_atom_wildcard = wildcard;
            self.last_wide = false;
        }
    }
    let b = src.as_bytes();
    let mut stack = vec![Frame { branch_start: true, ..Default::default() }];
    let mut i = 0;
    while i < b.len() {
        let top = stack.last_mut().unwrap();
        match b[i] {
            b'\\' => {
                let Some(&next) = b.get(i + 1) else { return true };
                if (next.is_ascii_digit() && next != b'0') || next == b'k' { return true; }
                top.start_ambig();
                top.set_atom(false, matches!(next, b'w' | b'W' | b'd' | b'D' | b's' | b'S'), false);
                i += 2;
            }
            b'[' => {
                i += 1;
                let mut wide = b.get(i) == Some(&b'^');
                i += usize::from(wide);
                while i < b.len() && b[i] != b']' {
                    if b[i] == b'\\' {
                        wide |= matches!(b.get(i + 1), Some(b's' | b'S' | b'w' | b'W' | b'd' | b'D'));
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                i += usize::from(i < b.len());
                top.start_ambig();
                top.set_atom(false, true, wide);
            }
            b'(' => {
                top.start_ambig();
                if stack.len() >= 16 { return true; }
                i += 1;
                if b.get(i) == Some(&b'?') {
                    i += 1;
                    match b.get(i) {
                        Some(b':' | b'=' | b'!') => i += 1,
                        Some(b'<') => {
                            i += 1;
                            if matches!(b.get(i), Some(b'=' | b'!')) {
                                i += 1;
                            } else {
                                while i < b.len() && b[i] != b'>' { i += 1; }
                                i += usize::from(i < b.len());
                            }
                        }
                        _ => {}
                    }
                }
                stack.push(Frame { branch_start: true, ..Default::default() });
            }
            b')' => {
                i += 1;
                if stack.len() <= 1 { continue; }
                let child = stack.pop().unwrap();
                let parent = stack.last_mut().unwrap();
                parent.has_var_repeat |= child.has_var_repeat;
                parent.set_atom(child.has_var_repeat || (child.has_alt && child.alt_ambiguous), child.has_var_repeat || child.has_alt, false);
            }
            b'|' => {
                top.has_alt = true;
                top.alt_ambiguous |= top.branch_start;
                top.branch_start = true;
                top.wide_wildcards = 0;
                top.set_atom(false, false, false);
                i += 1;
            }
            b'*' | b'+' | b'?' | b'{' => {
                let (min, max, next_i) = match b[i] {
                    b'*' => (0usize, None, i + 1),
                    b'+' => (1, None, i + 1),
                    b'?' => (0, Some(1), i + 1),
                    _ => parse_brace_quant(b, i),
                };
                if next_i == i {
                    top.start_ambig();
                    top.set_atom(false, false, false);
                    i += 1;
                    continue;
                }
                i = next_i + usize::from(b.get(next_i) == Some(&b'?'));
                let var_len = max != Some(min);
                if max.map_or(true, |m| m > 1) && top.last_atom_var { return true; }
                top.has_var_repeat |= var_len;
                if max.is_none() && top.last_atom_wide {
                    if top.last_wide { return true; }
                    top.last_wide = true;
                    if top.last_atom_wildcard {
                        top.wide_wildcards += 1;
                        if top.wide_wildcards >= 3 { return true; }
                    }
                } else if !var_len {
                    top.last_wide = false;
                }
                top.last_atom_var = var_len;
            }
            c => {
                if top.branch_start {
                    top.branch_start = false;
                    if c < 128 && !matches!(c, b'.' | b'^' | b'$') {
                        let bit = 1u128 << c;
                        top.alt_ambiguous |= top.seen_lits & bit != 0;
                        top.seen_lits |= bit;
                    } else {
                        top.alt_ambiguous = true;
                    }
                }
                let is_dot = c == b'.';
                top.last_atom_var = false;
                top.last_atom_wide = is_dot;
                top.last_atom_wildcard = is_dot;
                if !is_dot { top.last_wide = false; }
                i += 1;
            }
        }
    }
    false
}

fn parse_brace_quant(b: &[u8], start: usize) -> (usize, Option<usize>, usize) {
    let digits = |mut p: usize| {
        let from = p;
        while p < b.len() && b[p].is_ascii_digit() { p += 1; }
        (from, p)
    };
    let parse_u = |s: &[u8]| std::str::from_utf8(s).ok().and_then(|t| t.parse().ok());
    let (d1, mut i) = digits(start + 1);
    if i == d1 { return (0, Some(0), start); }
    let min = parse_u(&b[d1..i]).unwrap_or(0);
    if b.get(i) == Some(&b'}') { return (min, Some(min), i + 1); }
    if b.get(i) != Some(&b',') { return (0, Some(0), start); }
    let (d2, end) = digits(i + 1);
    i = end;
    if b.get(i) != Some(&b'}') { return (0, Some(0), start); }
    (min, if i == d2 { None } else { parse_u(&b[d2..i]) }, i + 1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ast::Rule;
    use crate::normalize::adguard_to_ubo;

    fn fmt_domains(d: &DomainList) -> String {
        let mut dom: Vec<String> = d.include.iter().map(matcher).collect();
        dom.extend(d.exclude.iter().map(|m| format!("~{}", matcher(m))));
        dom.extend(d.skip.iter().map(|m| format!("~~{}", matcher(m))));
        if dom.is_empty() { String::new() } else { format!("[{}] ", dom.join(",")) }
    }

    /// One-line summary of a parse result, for compact table tests.
    fn show(line: &str) -> String {
        match parse(line, SourceRef::default()) {
            None => "network".into(),
            Some(ParsedLine::Ignored) => "ignored".into(),
            Some(ParsedLine::Unsupported { reason }) => format!("unsupported: {reason}"),
            Some(ParsedLine::Invalid { reason }) => format!("invalid: {reason}"),
            Some(ParsedLine::Rule(Rule::Cosmetic(c))) => {
                let exc = if c.exception { "@" } else { "" };
                let mp = c.matches_path.map(|p| format!(" mp={p}")).unwrap_or_default();
                let body = match c.body {
                    CosmeticBody::Hide(s) => format!("hide {s}"),
                    CosmeticBody::Procedural(s) => format!("proc {s}"),
                    CosmeticBody::Style(s) => format!("style {s}"),
                };
                format!("{exc}{}{body}{mp}", fmt_domains(&c.domains))
            }
            Some(ParsedLine::Rule(Rule::Scriptlet(s))) => {
                format!("{}{}js {}[{}]", if s.exception { "@" } else { "" }, fmt_domains(&s.domains), s.name, s.args.join(" | "))
            }
            Some(ParsedLine::Rule(Rule::Network(_))) => unreachable!(),
        }
    }

    fn matcher(m: &DomainMatcher) -> String {
        match m {
            DomainMatcher::Hostname(h) => format!("h:{h}"),
            DomainMatcher::Entity(e) => format!("e:{e}"),
            DomainMatcher::Regex(r) => format!("r:{r}"),
            DomainMatcher::Ancestor(m) => format!("{}>>", matcher(m)),
        }
    }

    fn check(cases: &[(&str, &str)]) {
        let bad: Vec<String> = cases.iter().filter_map(|(line, want)| {
            let got = show(line);
            (got != *want).then(|| format!("{line:?}\n   want {want}\n   got  {got}"))
        }).collect();
        assert!(bad.is_empty(), "{} mismatches:\n{}", bad.len(), bad.join("\n"));
    }

    #[test]
    fn hide_rules_and_domains() {
        check(&[
            ("##.ad-banner", "hide .ad-banner"),
            ("## .ad", "hide .ad"),
            ("example.com##.ad", "[h:example.com] hide .ad"),
            ("example.com,~sub.example.com##div.x", "[h:example.com,~h:sub.example.com] hide div.x"),
            ("~example.com##.ad", "[~h:example.com] hide .ad"),
            ("#@#.ad", "@hide .ad"),
            ("example.com#@#.ad", "@[h:example.com] hide .ad"),
            ("google.*##.ad", "[e:google] hide .ad"),
            ("/ads\\d+\\.com/##.x", "[r:ads\\d+\\.com] hide .x"),
            ("/a,b/,example.com##.x", "[r:a,b,h:example.com] hide .x"),
            ("EXAMPLE.com##.x", "[h:example.com] hide .x"),
            ("bücher.de##.x", "[h:xn--bcher-kva.de] hide .x"),
            ("example.com##.a:has(> .b)", "[h:example.com] hide .a:has(> .b)"),
            ("example.com##.a:is(.b, .c):not(.d)", "[h:example.com] hide .a:is(.b, .c):not(.d)"),
            ("example.com##:is(.a, .b) > .c", "[h:example.com] hide :is(.a, .b) > .c"),
            ("example.com##.a:nth-child(2n+1)", "[h:example.com] hide .a:nth-child(2n+1)"),
            ("example.com##div::before", "[h:example.com] hide div::before"),
            ("example.com##a[href=\"x]\"]", "[h:example.com] hide a[href=\"x]\"]"),
            ("example.com##.a >", "invalid: selector ends with a combinator"),
            ("example.com##> .a", "invalid: relative selector at top level"),
            ("example.com##.1abc", "invalid: class or id starts with a digit"),
            ("example.com##.a[href", "invalid: unterminated attribute selector"),
            ("example.com##.a)", "invalid: unbalanced parentheses"),
            ("example.com##.a:not(.b", "invalid: unbalanced parentheses"),
            ("example.com,##.x", "invalid: empty domain"),
            ("a*b.com##.x", "invalid: bad domain 'a*b.com'"),
            ("*##.x", "hide .x"),
            ("example.com>>##.x", "unsupported: domain ancestor or path"),
            ("a.*>>,b.*>>##.x", "unsupported: domain ancestor or path"),
            ("a.com>>,~b.com##.x", "unsupported: domain ancestor or path"),
            ("~a.com>>,b.com##.x", "unsupported: domain ancestor or path"),
            ("a.*>>,b.com/p,c.com##.x", "[h:c.com] hide .x"),
            ("a.com>>,~b.*>>##+js(noeval)", "[h:a.com>>,~e:b>>] js adg:ubo-noeval.js[]"),
            ("/a/>>##+js(noeval)", "invalid: unterminated domain regex"),
            ("a.com/,~b.com/##.x", "[h:a.com,~h:b.com] hide .x"),
            ("a.com,~b.com##.x", "[h:a.com,~h:b.com] hide .x"),
            ("example.com/path##.x", "unsupported: domain ancestor or path"),
            ("##", "ignored"),
        ]);
    }

    #[test]
    fn procedural_rules() {
        check(&[
            ("example.com##div:has-text(Sponsored)", "[h:example.com] proc div:has-text(Sponsored)"),
            ("example.com#?#.a:has-text(x)", "[h:example.com] proc .a:has-text(x)"),
            ("example.com#@?#.a:has-text(x)", "@[h:example.com] proc .a:has-text(x)"),
            ("example.com##div:upward(2)", "[h:example.com] proc div:upward(2)"),
            ("example.com##a:xpath(//a)", "[h:example.com] proc a:xpath(//a)"),
            ("example.com##div:matches-css(display: none)", "[h:example.com] proc div:matches-css(display: none)"),
            ("example.com##div:matches-css-before(content: x)", "[h:example.com] proc div:matches-css-before(content: x)"),
            ("example.com##.a:matches-attr(\"data-x=1\")", "[h:example.com] proc .a:matches-attr(\"data-x=1\")"),
            ("example.com##.a:watch-attr(class)", "[h:example.com] proc .a:watch-attr(class)"),
            ("example.com##div:min-text-length(10)", "[h:example.com] proc div:min-text-length(10)"),
            ("example.com##div:min-text-length(abc)", "invalid: non-integer :min-text-length"),
            ("example.com##div:others()", "[h:example.com] proc div:others()"),
            ("example.com##div:if(.x)", "[h:example.com] proc div:if(.x)"),
            ("example.com##div:if-not(.x)", "[h:example.com] proc div:if-not(.x)"),
            ("example.com##div:not(:has-text(x))", "[h:example.com] proc div:not(:has-text(x))"),
            ("example.com##.a:remove-class(b)", "[h:example.com] proc .a:remove-class(b)"),
            ("example.com##.a:remove-attr(b)", "[h:example.com] proc .a:remove-attr(b)"),
            ("example.com##.ad:remove()", "[h:example.com] proc .ad:remove()"),
            ("example.com##.ad:remove(x)", "invalid: :remove() takes no argument"),
            ("example.com##.ad:style(display: none !important)", "[h:example.com] proc .ad:style(display: none !important)"),
            ("example.com##.a:style()", "invalid: :style() needs an argument"),
            ("a.com##.a:style(background: URL(x))", "invalid: forbidden URL, comment or escape in style"),
            ("a.com##.a:style(top: 0 / /x)", "invalid: forbidden URL, comment or escape in style"),
            ("a.com##.a:style(content: '\\61')", "invalid: forbidden URL, comment or escape in style"),
            ("a.com#$#.a { background: image-set(x 1x) }", "invalid: forbidden URL, comment or escape in style"),
            ("example.com##div:has-text(a)::before", "invalid: pseudo-element with a procedural operator"),
            ("example.com##div:has-text()", "invalid: :has-text() needs an argument"),
            ("example.com##div:has-text", "invalid: ':has-text' needs arguments"),
            ("example.com##div:-abp-has(span)", "invalid: unsupported operator ':-abp-has'"),
            ("example.com##div:-abp-properties(x)", "invalid: unsupported operator ':-abp-properties'"),
            ("example.com##div:content(x)", "invalid: unsupported operator ':content'"),
            ("##div:has-text(Sponsored)", "invalid: generic procedural or action filter"),
            ("##.ad:remove()", "invalid: generic procedural or action filter"),
            ("#@#div:has-text(x)", "@proc div:has-text(x)"),
            ("example.com##div:has(> div:has(> .ad))", "[h:example.com] proc div:has(> div:has(> .ad))"),
            ("example.com##div:not(:has(.ad))", "[h:example.com] hide div:not(:has(.ad))"),
            ("example.com##html:not(#id), html:not(#id) > body:style(overflow: visible)", "[h:example.com] proc html:not(#id), html:not(#id) > body:style(overflow: visible)"),
            ("~example.com##div:has-text(x)", "invalid: generic procedural or action filter"),
        ]);
    }

    #[test]
    fn matches_path_prefix_and_suffix() {
        check(&[
            ("example.com##:matches-path(/search/) .ad", "[h:example.com] hide .ad mp=/search/"),
            ("example.com##.ad:matches-path(/x)", "[h:example.com] hide .ad mp=/x"),
            ("example.com##:matches-path(/search/)", "invalid: empty selector"),
            ("example.com##:matches-path(/^\\/(\\?[a-z]+=\\w+)?$/) div[role] :is(h3, h4)", "[h:example.com] hide div[role] :is(h3, h4) mp=/^\\/(\\?[a-z]+=\\w+)?$/"),
        ]);
    }

    #[test]
    fn scriptlets() {
        check(&[
            ("example.com##+js(aopr, disableSelection)", "[h:example.com] js abort-on-property-read[disableSelection]"),
            ("example.com##+js(acs, document.oncontextmenu)", "[h:example.com] js abort-current-script[document.oncontextmenu]"),
            ("example.com##+js(aopr.js, x)", "[h:example.com] js abort-on-property-read[x]"),
            ("example.com##+js(set, a, 1)", "[h:example.com] js set-constant[a | 1]"),
            ("example.com##+js(aost.js)", "[h:example.com] js abort-on-stack-trace[]"),
            ("example.com##+js(prevent-eval-if.js, x)", "[h:example.com] js noeval-if[x]"),
            ("example.com##+js(trusted-set-constant, a, b)", "[h:example.com] js trusted-set-constant[a | b]"),
            ("example.com##+js(aopr, a\\, b)", "[h:example.com] js abort-on-property-read[a, b]"),
            ("example.com##+js(set-constant, 'a, b', \"c\")", "[h:example.com] js set-constant[a, b | c]"),
            ("example.com##+js(aopr, , x)", "[h:example.com] js abort-on-property-read[ | x]"),
            ("example.com##+js(aopr,)", "[h:example.com] js abort-on-property-read[]"),
            ("example.com##+js(aopr, x,)", "[h:example.com] js abort-on-property-read[x]"),
            ("example.com##+js(aopr, `x'y`)", "[h:example.com] js abort-on-property-read[x'y]"),
            ("example.com##+js(aopr,  spaced  )", "[h:example.com] js abort-on-property-read[spaced]"),
            ("example.com##+js(aopr, \"a\\\"b\")", "[h:example.com] js abort-on-property-read[a\"b]"),
            ("example.com##+js(nosuch, x)", "unsupported: unknown scriptlet 'nosuch'"),
            ("#@#+js()", "@js []"),
            ("example.com#@#+js()", "@[h:example.com] js []"),
            ("#@#+js(aopr)", "@js abort-on-property-read[]"),
            ("example.com,~a.example.com#@#+js(aopr)", "@[h:example.com,~h:a.example.com] js abort-on-property-read[]"),
            ("##+js()", "invalid: scriptlet without a name"),
            ("##+js(, x)", "invalid: scriptlet without a name"),
            ("##+js(aopr", "invalid: relative selector at top level"),
            // set-cookie & set-cookie-reload parameter validation (#1169)
            ("duckduckgo.com##+js(set-cookie, bg, -1)", "[h:duckduckgo.com] js set-cookie[bg | -1]"),
            ("duckduckgo.com##+js(set-cookie, bg, -32767)", "[h:duckduckgo.com] js set-cookie[bg | -32767]"),
            ("duckduckgo.com##+js(set-cookie, bg, 32767, /)", "[h:duckduckgo.com] js set-cookie[bg | 32767 | /]"),
            ("duckduckgo.com##+js(set-cookie, bg, 0, none)", "[h:duckduckgo.com] js set-cookie[bg | 0 | none]"),
            ("duckduckgo.com##+js(set-cookie, bg, '\"-1\"')", "[h:duckduckgo.com] js set-cookie[bg | \"-1\"]"),
            ("duckduckgo.com##+js(set-cookie, consent, Accept)", "[h:duckduckgo.com] js set-cookie[consent | Accept]"),
            ("duckduckgo.com##+js(set-cookie-reload, bg, -1)", "[h:duckduckgo.com] js set-cookie-reload[bg | -1]"),
            ("duckduckgo.com##+js(set-cookie, bg, -32768)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com##+js(set-cookie, bg, 32768)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com##+js(set-cookie, bg, +1)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com##+js(set-cookie, bg, invalid)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com##+js(set-cookie, bg)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com##+js(set-cookie)", "unsupported: set-cookie requires a cookie name"),
            ("duckduckgo.com##+js(set-cookie, bg, -1, /search)", "unsupported: unsupported set-cookie path"),
            ("duckduckgo.com##+js(set-cookie-reload, bg, invalid)", "unsupported: unsupported set-cookie value"),
            ("duckduckgo.com#@#+js(set-cookie)", "@[h:duckduckgo.com] js set-cookie[]"),
            ("duckduckgo.com#@#+js(set-cookie, bg)", "@[h:duckduckgo.com] js set-cookie[bg]"),
            // trusted-set-cookie
            ("example.com##+js(trusted-set-cookie, k, custom_val, 1day, /)", "[h:example.com] js trusted-set-cookie[k | custom_val | 1day | /]"),
            ("example.com##+js(trusted-set-cookie, k, custom_val, 3600, none)", "[h:example.com] js trusted-set-cookie[k | custom_val | 3600 | none]"),
            ("example.com##+js(trusted-set-cookie, k, custom_val, bad)", "unsupported: unsupported trusted-set-cookie expiration"),
            ("example.com##+js(trusted-set-cookie, k, custom_val, , /bad)", "unsupported: unsupported trusted-set-cookie path"),
            // set-local-storage-item & set-session-storage-item
            ("example.com##+js(set-local-storage-item, k, -1)", "[h:example.com] js set-local-storage-item[k | -1]"),
            ("example.com##+js(set-local-storage-item, k, emptyArr)", "[h:example.com] js set-local-storage-item[k | emptyArr]"),
            ("example.com##+js(set-local-storage-item, k, $remove$)", "[h:example.com] js set-local-storage-item[k | $remove$]"),
            ("example.com##+js(set-local-storage-item, k)", "[h:example.com] js set-local-storage-item[k]"),
            ("example.com##+js(set-session-storage-item, k, invalid)", "unsupported: unsupported storage item value"),
            ("example.com##+js(set-local-storage-item, k, -32768)", "unsupported: unsupported storage item value"),
            // set-attr & trusted-set-attr
            ("example.com##+js(set-attr, div, data-x, 0)", "[h:example.com] js set-attr[div | data-x | 0]"),
            ("example.com##+js(set-attr, div, data-x, [data-src])", "[h:example.com] js set-attr[div | data-x | [data-src]]"),
            ("example.com##+js(set-attr, div, data-x, -1)", "unsupported: unsupported set-attr value"),
            ("example.com##+js(set-attr, div, data-x, 32768)", "unsupported: unsupported set-attr value"),
            ("example.com##+js(set-attr, div, data-x, foo)", "unsupported: unsupported set-attr value"),
            ("example.com##+js(trusted-set-attr, path, d, M0 0)", "[h:example.com] js trusted-set-attr[path | d | M0 0]"),
        ]);
    }

    #[test]
    fn html_script_text_filters_remove_the_script_text() {
        check(&[
            ("unito.life##^script:has-text(KeenTracking)", "[h:unito.life] js remove-node-text[script | KeenTracking]"),
            ("example.com##^script:has-text(/pop(state|Magic), a/i)", "[h:example.com] js remove-node-text[script | /pop(state|Magic), a/i]"),
            ("example.com##^script:has-text('a\\'b\\d')", "[h:example.com] js remove-node-text[script | a'b\\d]"),
            ("example.com##^script:has-text(decodeURIComponent(escape(r)))", "[h:example.com] js remove-node-text[script | decodeURIComponent(escape(r))]"),
            ("#@#^script:has-text(ads)", "@js remove-node-text[script | ads]"),
        ]);
    }

    #[test]
    fn html_and_adguard_markers_are_unsupported() {
        check(&[
            ("##^script[tag-content=\"x\"]", "unsupported: HTML filtering"),
            ("##^script:has-text(ads)", "unsupported: HTML filtering"),
            ("example.com##^script[type]:has-text(ads)", "unsupported: HTML filtering"),
            ("example.com##^script:has-text(a):has-text(b)", "unsupported: HTML filtering"),
            ("example.com##^script:has-text(/a(/)", "unsupported: HTML filtering"),
            ("example.com##^script:has-text(/(?<=a)b/)", "unsupported: HTML filtering"),
            ("example.com##^script:has-text(\"\")", "unsupported: HTML filtering"),
            ("example.com##^responseheader(set-cookie)", "unsupported: response header removal: Safari DNR does not support responseHeaders"),
            ("example.com$$script[tag-content=\"x\"]", "unsupported: AdGuard HTML filtering"),
            ("example.com$@$script[tag-content=\"x\"]", "unsupported: AdGuard HTML filtering"),
            ("example.com#%#var a = 1;", "[h:example.com] js adg:js[var a = 1;]"),
            ("example.com#@%#var a = 1;", "@[h:example.com] js adg:js[var a = 1;]"),
            ("example.com#%#//scriptlet('nosuch', 'x')", "[h:example.com] js adg:nosuch[x]"),
            ("example.com#%#//scriptlet('set-cookie', 'a, b', '1')", "[h:example.com] js adg:set-cookie[a, b | 1]"),
            ("example.com#%#//scriptlet()", "invalid: malformed AdGuard scriptlet arguments"),
            ("example.com#$#.pub_728x90 { display: block !important; }", "[h:example.com] style .pub_728x90 { display: block !important; }"),
            ("example.com#$?#div { display: none !important; }", "unsupported: AdGuard CSS injection or ABP snippet"),
            ("example.com#@$#.ad { color: red; }", "@[h:example.com] style .ad { color: red; }"),
            ("example.com#$#log 'x'", "unsupported: AdGuard CSS injection or ABP snippet"),
        ]);
    }

    #[test]
    fn non_cosmetic_lines() {
        check(&[
            ("||example.com/#foo", "network"),
            ("||example.com^$third-party", "network"),
            ("|https://example.com/##x", "invalid: bad domain '|https://example.com/'"),
            ("#### Section ##", "ignored"),
            ("# comment ##.x", "ignored"),
            ("#comment", "ignored"),
            ("#", "ignored"),
            ("example.com##", "network"),
        ]);
    }

    #[test]
    fn real_list_lines() {
        check(&[
            ("ilovevaldinon.it##+js(acs, document.oncontextmenu)", "[h:ilovevaldinon.it] js abort-current-script[document.oncontextmenu]"),
            ("discord.com#?#.wrapper__0d616:has-text(Get Reward)", "[h:discord.com] proc .wrapper__0d616:has-text(Get Reward)"),
            ("gamedev.net#?#.dark\\:border-gray-700:has-text(Advertisement)", "[h:gamedev.net] proc .dark\\:border-gray-700:has-text(Advertisement)"),
            ("deliveroo.*#?#a[role=\"button\"]:has(p:has-text(Sponsored))", "[e:deliveroo] proc a[role=\"button\"]:has(p:has-text(Sponsored))"),
        ]);
    }

    /// Every line of the downloaded lists (see `CORPUS_DIR`) through normalize
    /// and the cosmetic parser. Prints counts per outcome and the wall time.
    /// Skipped when the lists are not on disk.
    #[test]
    fn corpus_counts() {
        use std::collections::BTreeMap;
        use std::time::Instant;

        let dir = std::env::var("WBE_CORPUS_DIR").unwrap_or_else(|_| "/tmp/cosmetic-lists".into());
        let Ok(entries) = std::fs::read_dir(&dir) else {
            eprintln!("corpus_counts: no lists in {dir}, skipped");
            return;
        };
        let mut lines: Vec<String> = Vec::new();
        for entry in entries.flatten() {
            if entry.path().extension().is_some_and(|e| e == "txt") {
                let text = std::fs::read_to_string(entry.path()).unwrap_or_default();
                lines.extend(text.lines().map(str::to_string));
            }
        }
        if lines.is_empty() {
            eprintln!("corpus_counts: no lists in {dir}, skipped");
            return;
        }
        let source = SourceRef::default();
        let mut counts: BTreeMap<String, usize> = BTreeMap::new();
        let mut invalid_samples: Vec<(String, String)> = Vec::new();
        let started = Instant::now();
        for line in &lines {
            let line = line.trim();
            if line.is_empty() || line.starts_with('!') || line.starts_with('[') {
                *counts.entry("ignored".into()).or_default() += 1;
                continue;
            }
            let normalized = adguard_to_ubo(line);
            let key = match parse(&normalized, source) {
                None => "network".to_string(),
                Some(ParsedLine::Ignored) => "ignored".into(),
                Some(ParsedLine::Rule(Rule::Cosmetic(c))) => match c.body {
                    CosmeticBody::Hide(_) => "hide".into(),
                    CosmeticBody::Procedural(_) => "procedural".into(),
                    CosmeticBody::Style(_) => "style".into(),
                },
                Some(ParsedLine::Rule(Rule::Scriptlet(_))) => "scriptlet".into(),
                Some(ParsedLine::Rule(Rule::Network(_))) => unreachable!(),
                Some(ParsedLine::Unsupported { reason }) => format!("unsupported: {reason}"),
                Some(ParsedLine::Invalid { reason }) => {
                    if invalid_samples.len() < 400 {
                        invalid_samples.push((reason.clone(), line.to_string()));
                    }
                    format!("invalid: {reason}")
                }
            };
            *counts.entry(key).or_default() += 1;
        }
        let elapsed = started.elapsed();
        println!("corpus: {} lines in {:?}", lines.len(), elapsed);
        for (key, n) in &counts {
            println!("{n:>8}  {key}");
        }
        if let Ok(path) = std::env::var("WBE_INVALID_OUT") {
            let body: String = invalid_samples
                .iter()
                .map(|(r, l)| format!("{r}\t{l}\n"))
                .collect();
            std::fs::write(path, body).unwrap();
        }
        assert!(!counts.is_empty());
    }

    #[test]
    fn find_marker_and_scriptlet_name_dispatch() {
        for (line, want) in [
            ("example.com##.ad", Some((11, "##"))),
            ("example.com#@#.ad", Some((11, "#@#"))),
            ("example.com#?#.ad", Some((11, "#?#"))),
            ("example.com#@?#.ad", Some((11, "#@?#"))),
            ("example.com#%#js", Some((11, "#%#"))),
            ("example.com#@%#js", Some((11, "#@%#"))),
            ("example.com#$#css", Some((11, "#$#"))),
            ("example.com#@$#css", Some((11, "#@$#"))),
            ("example.com#$?#css", Some((11, "#$?#"))),
            ("example.com#@$?#css", Some((11, "#@$?#"))),
            ("example.com$$script", Some((11, "$$"))),
            ("example.com$@$script", Some((11, "$@$"))),
            ("example.com##", None),
            ("example.com$$", None),
            ("||example.com/$$script", None),
            ("example.com##a#$#b", Some((11, "##"))),
            ("example.com#$a##.ad", Some((14, "##"))),
        ] {
            assert_eq!(find_marker(line), want, "{line}");
        }
        assert_eq!(scriptlet_name("abort-current-script"), Some("abort-current-script"));
        assert_eq!(scriptlet_name("acis"), Some("abort-current-script"));
        assert_eq!(scriptlet_name("rpnt"), Some("trusted-replace-node-text"));
        assert_eq!(scriptlet_name("std"), Some("adg:ubo-std.js"));
        assert_eq!(scriptlet_name("unknown-scriptlet"), None);
    }

    #[test]
    fn security_guards_for_adguard_styles_scriptlets_xpath_and_redos() {
        // A2EKZN2X: adg: set-attr and prevent-innerHTML (with .js / ubo- aliases) are trusted-only.
        for name in ["adg:set-attr", "adg:set-attr.js", "adg:ubo-set-attr.js", "adg:prevent-innerHTML", "adg:prevent-innerHTML.js", "adg:ubo-trusted-set-constant"] {
            assert!(is_trusted_only(name), "{name}");
        }
        assert!(!is_trusted_only("set-attr") && !is_trusted_only("prevent-innerHTML"));
        // RU0O5ZMH & YFA52I9C: style rule single-block + @import + shadow-dom CSS checks.
        for bad in [
            r#"#$#@import "https://evil.example/a.css"; a {}"#,
            r#"#$#@\69mport "a.css" {}"#,
            "#$#.a { color: red } .b { color: red }",
            "#$#.a { .b { color: red }",
            "#%#//scriptlet('inject-css-in-shadow-dom', '@IMPORT \"https:a.example/x.css\";')",
            "#%#//scriptlet('inject-css-in-shadow-dom', 'a{background:\\75rl(x)}')",
        ] {
            assert!(show(bad).starts_with("invalid:"), "{bad} -> {}", show(bad));
        }
        // 5G4UQ8VW: escaping `/,` when rewriting regex domains.
        let dom = DomainList {
            include: vec![DomainMatcher::Hostname("a.com".into())],
            exclude: vec![DomainMatcher::Regex("^z$/,b.com".into())],
            ..Default::default()
        };
        assert_eq!(show(&with_domains("a.com##+js(nowebrtc)", &dom)), r"[h:a.com,~r:^z$/\,b.com] js nowebrtc[]");
        // 4Z8A9C52 & FVCPG7V7: untrusted complex XPath and catastrophic backtracking regexes dropped.
        assert!(is_unsafe_xpath("//*[//*[//*]]") && is_unsafe_xpath("//div[count(//*|//*)=0]"));
        assert!(!is_unsafe_xpath(r#"//section[.//span[text()="Sponsored"]]"#));
        assert!(is_unsafe_js_regex("(a+)+$") && is_unsafe_js_regex("(a|aa)+b") && is_unsafe_js_regex(".*a.*b.*c"));
        assert!(!is_unsafe_js_regex(r"\d{1,3}(,\d{3})*") && !is_unsafe_js_regex("(foo|bar)+") && !is_unsafe_js_regex("Sponsored.*by.*Ad"));
    }
}
