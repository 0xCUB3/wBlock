//! Safari content-blocker JSON (WebKit `ContentExtensionParser.cpp`).
//!
//! Constraints worth knowing (verified against WebKit main and macOS 27):
//! - A trigger may carry at most one of `if-domain`, `unless-domain`,
//!   `if-top-url`, `unless-top-url`, `if-frame-url`, `unless-frame-url`.
//! - `redirect` and `modify-headers` compile but are never applied for
//!   app-extension content blockers (they need web-extension host access), so
//!   they are not emitted.
//! - `request-method` compiles but did not block a `fetch` POST in WKWebView;
//!   not emitted.
//! - `url-filter` is a restricted regex: no `|`, `{}`, `\d`/`\w`/`\b`,
//!   lookaround, or backreferences; `^`/`$` only at the ends.
//! - Rules are evaluated in order; `ignore-previous-rules` cancels earlier
//!   matches only.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WkRule {
    pub trigger: WkTrigger,
    pub action: WkAction,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
pub struct WkTrigger {
    #[serde(rename = "url-filter")]
    pub url_filter: String,
    #[serde(
        rename = "url-filter-is-case-sensitive",
        skip_serializing_if = "Option::is_none"
    )]
    pub url_filter_is_case_sensitive: Option<bool>,
    #[serde(rename = "resource-type", skip_serializing_if = "Option::is_none")]
    pub resource_type: Option<Vec<WkResourceType>>,
    #[serde(rename = "load-type", skip_serializing_if = "Option::is_none")]
    pub load_type: Option<Vec<WkLoadType>>,
    #[serde(rename = "load-context", skip_serializing_if = "Option::is_none")]
    pub load_context: Option<Vec<WkLoadContext>>,
    /// Lowercase hostnames; `*` prefix also matches subdomains.
    #[serde(rename = "if-domain", skip_serializing_if = "Option::is_none")]
    pub if_domain: Option<Vec<String>>,
    #[serde(rename = "unless-domain", skip_serializing_if = "Option::is_none")]
    pub unless_domain: Option<Vec<String>>,
    #[serde(rename = "if-top-url", skip_serializing_if = "Option::is_none")]
    pub if_top_url: Option<Vec<String>>,
    #[serde(rename = "unless-top-url", skip_serializing_if = "Option::is_none")]
    pub unless_top_url: Option<Vec<String>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum WkResourceType {
    Document,
    TopDocument,
    ChildDocument,
    Image,
    StyleSheet,
    Script,
    Font,
    Raw,
    Media,
    Ping,
    Fetch,
    Websocket,
    Other,
}

impl WkResourceType {
    #[inline]
    pub(crate) fn json_bytes(self) -> &'static [u8] {
        match self {
            Self::Document => b"\"document\"",
            Self::TopDocument => b"\"top-document\"",
            Self::ChildDocument => b"\"child-document\"",
            Self::Image => b"\"image\"",
            Self::StyleSheet => b"\"style-sheet\"",
            Self::Script => b"\"script\"",
            Self::Font => b"\"font\"",
            Self::Raw => b"\"raw\"",
            Self::Media => b"\"media\"",
            Self::Ping => b"\"ping\"",
            Self::Fetch => b"\"fetch\"",
            Self::Websocket => b"\"websocket\"",
            Self::Other => b"\"other\"",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum WkLoadType {
    FirstParty,
    ThirdParty,
}

impl WkLoadType {
    #[inline]
    pub(crate) fn json_bytes(self) -> &'static [u8] {
        match self {
            Self::FirstParty => b"\"first-party\"",
            Self::ThirdParty => b"\"third-party\"",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum WkLoadContext {
    TopFrame,
    ChildFrame,
}

impl WkLoadContext {
    #[inline]
    pub(crate) fn json_bytes(self) -> &'static [u8] {
        match self {
            Self::TopFrame => b"\"top-frame\"",
            Self::ChildFrame => b"\"child-frame\"",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum WkAction {
    Block,
    CssDisplayNone { selector: String },
    IgnorePreviousRules,
}

/// Safari major.minor, e.g. 16.4. Features are gated on it because an older
/// Safari rejects the whole list when one rule uses an unknown field.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct SafariVersion {
    pub major: u16,
    pub minor: u16,
}

impl SafariVersion {
    pub const fn new(major: u16, minor: u16) -> Self {
        Self { major, minor }
    }
    pub fn at_least(self, major: u16, minor: u16) -> bool {
        self >= Self::new(major, minor)
    }
}

/// A rule list as Safari's JSON array text. The compiler writes it directly,
/// so the rules are never held as `WkRule` values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebkitJson {
    /// `[...]`, compact.
    json: String,
    rules: usize,
}

impl Default for WebkitJson {
    fn default() -> Self {
        Self {
            json: "[]".into(),
            rules: 0,
        }
    }
}

impl WebkitJson {
    pub fn from_rules(rules: &[WkRule]) -> Self {
        Self {
            json: ascii_only(to_json(rules)),
            rules: rules.len(),
        }
    }

    /// Number of rules in the list.
    pub fn rules(&self) -> usize {
        self.rules
    }

    pub fn as_str(&self) -> &str {
        &self.json
    }

    /// The JSON, without copying it.
    pub fn into_string(self) -> String {
        self.json
    }

    /// `json` is a complete, valid ASCII JSON array of `rules` objects.
    pub(crate) fn from_ascii_bytes(json: Vec<u8>, rules: usize) -> Self {
        debug_assert!(json.is_ascii(), "WebkitJson must be ASCII-only");
        // Safety: every byte is verified ASCII (< 0x80), which is valid UTF-8.
        let json = if json.is_ascii() {
            unsafe { String::from_utf8_unchecked(json) }
        } else {
            ascii_only(String::from_utf8(json).expect("JSON is UTF-8"))
        };
        Self { json, rules }
    }

    /// The rules of `parts`, in order, as one list.
    pub fn join<'a>(parts: impl IntoIterator<Item = &'a WebkitJson>) -> Self {
        let mut json = String::from("[");
        let mut rules = 0;
        for part in parts {
            let items = &part.json[1..part.json.len() - 1];
            if items.is_empty() {
                continue;
            }
            if rules > 0 {
                json.push(',');
            }
            json.push_str(items);
            rules += part.rules;
        }
        json.push(']');
        Self { json, rules }
    }
}

/// Writes `s` as an ASCII-only JSON string literal (quoting `s`, escaping JSON
/// special chars and writing any non-ASCII code point as `\uXXXX` UTF-16 units)
/// directly into `out`, so the whole output buffer never needs a second pass.
pub(crate) fn write_json_str(out: &mut Vec<u8>, s: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    out.push(b'"');
    let bytes = s.as_bytes();
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b >= 0x20 && b < 0x80 && b != b'"' && b != b'\\' {
            i += 1;
            continue;
        }
        if start < i {
            out.extend_from_slice(&bytes[start..i]);
        }
        if b < 0x80 {
            match b {
                b'"' => out.extend_from_slice(b"\\\""),
                b'\\' => out.extend_from_slice(b"\\\\"),
                b'\x08' => out.extend_from_slice(b"\\b"),
                b'\x0c' => out.extend_from_slice(b"\\f"),
                b'\n' => out.extend_from_slice(b"\\n"),
                b'\r' => out.extend_from_slice(b"\\r"),
                b'\t' => out.extend_from_slice(b"\\t"),
                _ => out.extend_from_slice(&[b'\\', b'u', b'0', b'0', HEX[(b >> 4) as usize], HEX[(b & 0xf) as usize]]),
            }
            i += 1;
        } else {
            let ch = s[i..].chars().next().expect("valid UTF-8");
            let mut units = [0u16; 2];
            for u in ch.encode_utf16(&mut units) {
                let u = *u;
                out.extend_from_slice(&[
                    b'\\',
                    b'u',
                    HEX[((u >> 12) & 0xf) as usize],
                    HEX[((u >> 8) & 0xf) as usize],
                    HEX[((u >> 4) & 0xf) as usize],
                    HEX[(u & 0xf) as usize],
                ]);
            }
            i += ch.len_utf8();
        }
        start = i;
    }
    if start < bytes.len() {
        out.extend_from_slice(&bytes[start..]);
    }
    out.push(b'"');
}

/// `json` with every non-ASCII character written as a `\u` escape, which
/// parses to the same strings. WebKit keeps a rule list's source in its
/// compiled file, as UTF-16 once any character is above U+00FF, so one such
/// character in a selector doubled the stored source (19 MB more for the
/// default lists). Non-ASCII only occurs inside JSON strings.
fn ascii_only(json: String) -> String {
    if json.is_ascii() {
        return json;
    }
    let mut out = String::with_capacity(json.len() + 64);
    let mut units = [0u16; 2];
    for c in json.chars() {
        if c.is_ascii() {
            out.push(c);
            continue;
        }
        for unit in c.encode_utf16(&mut units) {
            use std::fmt::Write;
            write!(out, "\\u{unit:04x}").expect("String writes");
        }
    }
    out
}

/// Anything `to_json` can serialize as Safari's rule list.
pub trait WebkitRules {
    fn to_webkit_json(&self) -> String;
}

impl WebkitRules for [WkRule] {
    fn to_webkit_json(&self) -> String {
        serde_json::to_string(self).expect("WkRule serializes")
    }
}

impl WebkitRules for Vec<WkRule> {
    fn to_webkit_json(&self) -> String {
        self.as_slice().to_webkit_json()
    }
}

impl WebkitRules for WebkitJson {
    fn to_webkit_json(&self) -> String {
        self.json.clone()
    }
}

/// Serialize rules as Safari expects (compact JSON array).
pub fn to_json<T: WebkitRules + ?Sized>(rules: &T) -> String {
    rules.to_webkit_json()
}

#[cfg(test)]
mod tests {
    use crate::{compile, CompileOptions, ListInput};

    #[test]
    fn non_ascii_is_escaped_to_the_same_rules() {
        let text = "пример.рф##.реклама\nexample.com##[title=\"😀\"]";
        let out = compile(
            &[ListInput { text, trusted: false }],
            &CompileOptions { safari: super::SafariVersion::new(18, 0) },
        );
        let json = out.webkit.as_str();
        assert!(json.is_ascii(), "{json}");
        let rules: serde_json::Value = serde_json::from_str(json).unwrap();
        let mut selectors: Vec<&str> = rules
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|r| r["action"]["selector"].as_str())
            .collect();
        selectors.sort();
        assert_eq!(selectors, [".реклама", "[title=\"😀\"]"]);
    }
}
