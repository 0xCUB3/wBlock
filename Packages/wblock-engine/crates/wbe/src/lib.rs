//! wBlock filter engine: parses uBlock Origin (and uBO-compatible AdGuard /
//! ABP) filter lists and compiles them to Safari content-blocker JSON, plus
//! the leftover rules the wBlock Scripts extension applies per page.

pub mod apply;
pub mod ast;
pub(crate) mod cancel;
pub mod compile;
pub mod normalize;
pub mod parse;
pub mod runtime;
pub mod webkit;

#[cfg(not(target_arch = "wasm32"))]
pub mod ffi;

pub use compile::{compile, CompileOptions, CompileOutput, ListInput, Stats};
pub use parse::parse_line;

/// Version of everything the engine writes: Safari JSON, runtime rules, and
/// the serialized per-page engine. Bump it whenever any of them changes for
/// the same input, so callers discard outputs cached by an older engine.
pub const OUTPUT_VERSION: u32 = 56;

/// Whether `host` equals `domain` or is a subdomain of it.
#[inline]
pub(crate) fn host_within(host: &str, domain: &str) -> bool {
    host.strip_suffix(domain)
        .is_some_and(|rest| rest.is_empty() || rest.ends_with('.'))
}

/// `host` and every parent domain suffix (`a.b.c` -> `a.b.c`, `b.c`, `c`).
pub(crate) fn host_labels(host: &str) -> impl Iterator<Item = &str> {
    std::iter::successors(Some(host), |h| h.split_once('.').map(|(_, rest)| rest))
}

/// The registrable domain (eTLD+1) of `host`, or `None` for a public suffix,
/// an IP address, or an invalid name.
pub fn registrable_domain(host: &str) -> Option<&str> {
    let name = host.strip_suffix('.').unwrap_or(host);
    let numeric = |label: &str| label.bytes().all(|b| b.is_ascii_digit());
    if name.starts_with('.') || name.contains(':') || name.rsplit('.').next().is_some_and(numeric) {
        return None;
    }
    addr::parse_dns_name(host).ok()?.root()
}

/// Whether `host` is a valid name that is itself a public suffix (`com`,
/// `co.uk`), the part an entity (`name.*`) leaves open.
pub(crate) fn is_public_suffix(host: &str) -> bool {
    addr::parse_domain_name(host).is_ok_and(|name| name.root().is_none())
}

/// Normalizes a hostname to lowercase ASCII (punycode for IDN), or `None`
/// if empty or not a valid ASCII hostname.
pub fn ascii_domain(host: &str) -> Option<String> {
    let trimmed = host.trim().trim_end_matches('.');
    if trimmed.is_empty() || trimmed.contains(['*', '/', ':']) {
        return None;
    }
    let ascii = if trimmed.is_ascii() {
        trimmed.to_ascii_lowercase()
    } else {
        idna::domain_to_ascii(trimmed).ok()?
    };
    let valid = !ascii.is_empty()
        && ascii.len() <= 253
        && ascii
            .split('.')
            .all(|l| !l.is_empty() && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'));
    valid.then_some(ascii)
}

#[cfg(test)]
mod tests {
    #[test]
    fn registrable_domain_follows_the_public_suffix_list() {
        assert_eq!(
            super::registrable_domain("news.bbc.co.uk"),
            Some("bbc.co.uk")
        );
        assert_eq!(
            super::registrable_domain("example.com"),
            Some("example.com")
        );
        assert_eq!(super::registrable_domain("co.uk"), None);
        assert_eq!(super::registrable_domain("github.io"), None);
        assert!(super::is_public_suffix("co.uk") && super::is_public_suffix("github.io"));
        assert!(!super::is_public_suffix("bbc.co.uk") && !super::is_public_suffix("192.168.1.1"));
        for host in ["my_shop.example.co.uk", "_dmarc.example.co.uk", "-a.b-.example.co.uk"] {
            assert_eq!(super::registrable_domain(host), Some("example.co.uk"), "{host}");
        }
        for bad in ["192.168.1.1", "192.168.1.1.", "[::1]", "::1", "", ".", ".example.com", "localhost"] {
            assert_eq!(super::registrable_domain(bad), None, "{bad}");
        }
        assert_eq!(super::ascii_domain("bücher.example"), Some("xn--bcher-kva.example".into()));
        assert_eq!(super::ascii_domain("Example.COM."), Some("example.com".into()));
        assert_eq!(super::ascii_domain("bad/host"), None);
    }
}
