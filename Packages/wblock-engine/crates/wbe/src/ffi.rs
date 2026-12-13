//! C ABI for Swift (wBlockCoreService). See include/wbe.h.
//! Every entry point catches panics and reports failure as NULL or false;
//! the message is available from `wbe_last_error` on the calling thread.
//! Engine handles are not thread-safe; plans support concurrent compilation.

use crate::apply::{Extra, Plan, PlanRequest};
use crate::ast::{CosmeticBody, ParsedLine, Rule, SourceRef};
use crate::cancel::CancelToken;
use crate::runtime::Engine;
use std::cell::{Cell, RefCell};
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

pub struct WbeCancel(CancelToken);

#[no_mangle]
pub extern "C" fn wbe_cancel_new() -> *mut WbeCancel {
    Box::into_raw(Box::new(WbeCancel(CancelToken::new())))
}

/// # Safety
/// `cancel` must be NULL or a live pointer from `wbe_cancel_new`.
#[no_mangle]
pub unsafe extern "C" fn wbe_cancel(cancel: *const WbeCancel) {
    if let Some(token) = cancel.as_ref() {
        token.0.cancel();
    }
}

/// # Safety
/// `cancel` must be NULL or a live pointer from `wbe_cancel_new`, not yet freed.
#[no_mangle]
pub unsafe extern "C" fn wbe_cancel_free(cancel: *mut WbeCancel) {
    if !cancel.is_null() {
        drop(Box::from_raw(cancel));
    }
}

#[no_mangle]
pub extern "C" fn wbe_set_max_threads(max_threads: usize) {
    crate::compile::set_max_threads(max_threads);
}

pub struct WbeCompileResult {
    webkit: CString,
    runtime: CString,
    stats: CString,
    /// The blocker's fingerprint was the known one, so nothing was compiled.
    unchanged: bool,
}

/// The plan, when its packing exceeds the limits the capacity JSON and message,
/// and optional measured-slots JSON.
pub struct WbePlan(Plan, Option<(CString, CString)>, Option<CString>);

unsafe fn parse_plan_request(request_json: *const c_char) -> Result<PlanRequest, String> {
    let request: PlanRequest =
        serde_json::from_str(cstr(request_json, "request_json")?).map_err(|e| e.to_string())?;
    for target in &request.targets {
        if target.lists.iter().any(|list| list.list >= request.lists.len()) {
            return Err("target list index out of bounds".into());
        }
        if target.lists.iter().any(|list| list.shard.is_some_and(|(index, count)| count == 0 || index >= count)) {
            return Err("invalid target shard".into());
        }
    }
    Ok(request)
}

#[no_mangle]
pub unsafe extern "C" fn wbe_plan_new(
    request_json: *const c_char,
    cancel: *const WbeCancel,
) -> *mut WbePlan {
    let token = cancel.as_ref().map(|c| c.0.clone());
    guard(ptr::null_mut(), || {
        crate::cancel::with_token(token, || {
            crate::cancel::check();
            let request = parse_plan_request(request_json)?;
            let plan = Plan::try_new(request)?;
            let measured_slots = if plan.measured_slots().is_empty() {
                None
            } else {
                Some(to_c(serde_json::to_string(plan.measured_slots()).map_err(|e| e.to_string())?)?)
            };
            let capacity = match plan.capacity() {
                Some(capacity) => {
                    let json = serde_json::to_string(capacity).map_err(|error| error.to_string())?;
                    Some((to_c(json)?, to_c(capacity.message())?))
                }
                None => None,
            };
            Ok(Box::into_raw(Box::new(WbePlan(plan, capacity, measured_slots))))
        })
    })
}

/// The JSON `[{"rules":r,"bytes":b},..]` measured during packing in target
/// order, or NULL when `limits.rules == 0`. The plan owns the string.
///
/// # Safety
/// `plan` must be NULL or a live pointer from `wbe_plan_new`. Pointers returned
/// here become invalid when the plan is freed.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_measured_slots_json(plan: *const WbePlan) -> *const c_char {
    plan.as_ref().and_then(|plan| plan.2.as_ref()).map_or(ptr::null(), |json| json.as_ptr())
}

/// Computes each target's fingerprint without running `pack()` or compiling.
/// Returns `{"fingerprints":["..."],"fits_limits":bool}` owned by the caller;
/// free with `wbe_string_free`.
///
/// # Safety
/// `request_json` must be a valid NUL-terminated string; `cancel` may be NULL.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_scan_fingerprints(
    request_json: *const c_char,
    cancel: *const WbeCancel,
) -> *mut c_char {
    let token = cancel.as_ref().map(|c| c.0.clone());
    guard(ptr::null_mut(), || {
        crate::cancel::with_token(token, || {
            crate::cancel::check();
            let scan = Plan::scan_fingerprints(parse_plan_request(request_json)?)?;
            Ok(to_c(serde_json::to_string(&scan).map_err(|e| e.to_string())?)?.into_raw())
        })
    })
}

/// The JSON `{"rules":L,"bytes":B,"slots":[{"rules":r,"bytes":b},..]}` when the
/// plan's packing exceeds the limits, in target order; NULL when it fits. The
/// plan owns the string.
///
/// # Safety
/// `plan` must be NULL or a live pointer from `wbe_plan_new`. Pointers returned
/// here become invalid when the plan is freed.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_capacity_json(plan: *const WbePlan) -> *const c_char {
    plan.as_ref().and_then(|plan| plan.1.as_ref()).map_or(ptr::null(), |(json, _)| json.as_ptr())
}

/// The message `check_capacity` gives for an over-capacity plan, or NULL when it
/// fits. The plan owns the string.
///
/// # Safety
/// Same as `wbe_plan_capacity_json`.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_capacity_message(plan: *const WbePlan) -> *const c_char {
    plan.as_ref().and_then(|plan| plan.1.as_ref()).map_or(ptr::null(), |(_, message)| message.as_ptr())
}

/// Compiles blocker `target` unless `has_known_fingerprint` and its fingerprint
/// is `known_fingerprint`, which leaves nothing to compile (see
/// `wbe_compile_unchanged`).
///
/// # Safety
/// `plan` must be a live pointer from `wbe_plan_new` and `extras_json` a valid
/// C string.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_compile_target(
    plan: *const WbePlan,
    target: usize,
    extras_json: *const c_char,
    has_known_fingerprint: bool,
    known_fingerprint: u64,
    cancel: *const WbeCancel,
) -> *mut WbeCompileResult {
    let token = cancel.as_ref().map(|c| c.0.clone());
    guard(ptr::null_mut(), || {
        crate::cancel::with_token(token, || {
            crate::cancel::check();
            let plan = plan.as_ref().ok_or("plan is NULL")?;
            if target >= plan.0.target_count() {
                return Err("target index out of bounds".into());
            }
            let extras: Vec<Extra> = serde_json::from_str(cstr(extras_json, "extras_json")?)
                .map_err(|error| error.to_string())?;
            let known = has_known_fingerprint.then_some(known_fingerprint);
            let Some(compiled) = plan.0.compile_unless(target, &extras, known) else {
                return Ok(Box::into_raw(Box::new(WbeCompileResult {
                    webkit: CString::default(),
                    runtime: CString::default(),
                    stats: CString::default(),
                    unchanged: true,
                })));
            };
            // An over-capacity plan still compiles each target, so its sizes can be
            // measured; callers must not ship its output (see wbe_plan_capacity_json).
            if plan.1.is_none() {
                plan.0.check_output(&compiled.output)?;
            }
            let mut stats =
                serde_json::to_value(&compiled.output.stats).map_err(|error| error.to_string())?;
            stats["admitted"] =
                serde_json::to_value(compiled.admitted).map_err(|error| error.to_string())?;
            // A string: JSON readers may round integers above 2^53.
            stats["fingerprint"] = compiled.fingerprint.to_string().into();
            Ok(Box::into_raw(Box::new(WbeCompileResult {
                webkit: to_c_json(compiled.output.webkit.into_string()),
                runtime: to_c(compiled.output.runtime.join("\n"))?,
                stats: to_c(stats.to_string())?,
                unchanged: false,
            })))
        })
    })
}

/// The fingerprint `wbe_plan_compile_target` compares with a known one for
/// blocker `target` compiled with `extras_json`. On an invalid target or extras
/// it returns 0 and sets `wbe_last_error`.
///
/// # Safety
/// `plan` must be a live pointer from `wbe_plan_new` and `extras_json` a valid
/// C string.
#[no_mangle]
pub unsafe extern "C" fn wbe_plan_target_fingerprint(
    plan: *const WbePlan,
    target: usize,
    extras_json: *const c_char,
) -> u64 {
    guard(0, || {
        let plan = plan.as_ref().ok_or("plan is NULL")?;
        if target >= plan.0.target_count() {
            return Err("target index out of bounds".into());
        }
        let extras: Vec<Extra> = serde_json::from_str(cstr(extras_json, "extras_json")?)
            .map_err(|error| error.to_string())?;
        Ok(plan.0.fingerprint(target, &extras))
    })
}

/// True when `wbe_plan_compile_target` found the known fingerprint: the result
/// has no output, and its accessors return empty strings.
///
/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_unchanged(result: *const WbeCompileResult) -> bool {
    result.as_ref().is_some_and(|r| r.unchanged)
}

/// Drops the parsed lists kept between plans. Plans still in use keep theirs,
/// and the next plan parses every list again.
#[no_mangle]
pub extern "C" fn wbe_clear_parse_cache() {
    crate::apply::clear_parse_cache();
}

#[no_mangle]
pub unsafe extern "C" fn wbe_plan_free(plan: *mut WbePlan) {
    if !plan.is_null() {
        drop(Box::from_raw(plan));
    }
}

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
    static LAST_CANCELLED: Cell<bool> = const { Cell::new(false) };
}

fn set_error(msg: &str) {
    let clean: String = msg.chars().filter(|&c| c != '\0').collect();
    LAST_ERROR.with(|e| *e.borrow_mut() = CString::new(clean).expect("no NUL"));
}

fn guard<T>(failed: T, f: impl FnOnce() -> Result<T, String>) -> T {
    set_error("");
    LAST_CANCELLED.with(|c| c.set(false));
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(value)) => value,
        Ok(Err(msg)) => {
            set_error(&msg);
            failed
        }
        Err(payload) => {
            if payload.is::<crate::cancel::Cancelled>() {
                LAST_CANCELLED.with(|c| c.set(true));
                set_error("cancelled");
            } else {
                set_error("wbe: internal panic");
            }
            failed
        }
    }
}

#[no_mangle]
pub extern "C" fn wbe_last_error_is_cancelled() -> bool {
    LAST_CANCELLED.with(|c| c.get())
}

/// # Safety
/// `p` must be NULL or a valid NUL-terminated string.
unsafe fn cstr<'a>(p: *const c_char, what: &str) -> Result<&'a str, String> {
    if p.is_null() {
        return Err(format!("{what} is NULL"));
    }
    CStr::from_ptr(p)
        .to_str()
        .map_err(|_| format!("{what} is not UTF-8"))
}

fn to_c(s: String) -> Result<CString, String> {
    CString::new(s).map_err(|_| "output contains NUL".to_string())
}

/// Converts guaranteed-NUL-free JSON bytes to a `CString` without rescanning
/// the buffer for interior NULs (`write_json_str` escapes `\0` as `\u0000`).
fn to_c_json(s: String) -> CString {
    let mut bytes = s.into_bytes();
    debug_assert!(!bytes.contains(&0), "JSON output must not contain NUL");
    bytes.push(0);
    // Safety: `bytes` ends with a single NUL and contains no interior NULs.
    unsafe { CString::from_vec_with_nul_unchecked(bytes) }
}

#[no_mangle]
pub extern "C" fn wbe_last_error() -> *const c_char {
    LAST_ERROR.with(|e| e.borrow().as_ptr())
}

/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_webkit_json(result: *const WbeCompileResult) -> *const c_char {
    result.as_ref().map_or(ptr::null(), |r| r.webkit.as_ptr())
}

/// Byte length of `wbe_compile_webkit_json(result)` excluding the trailing NUL.
///
/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_webkit_json_len(result: *const WbeCompileResult) -> usize {
    result.as_ref().map_or(0, |r| r.webkit.as_bytes().len())
}

/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_runtime_text(
    result: *const WbeCompileResult,
) -> *const c_char {
    result.as_ref().map_or(ptr::null(), |r| r.runtime.as_ptr())
}

/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_stats_json(result: *const WbeCompileResult) -> *const c_char {
    result.as_ref().map_or(ptr::null(), |r| r.stats.as_ptr())
}

/// # Safety
/// `result` must be NULL or a live pointer from `wbe_plan_compile_target`, not yet freed.
/// Pointers from the accessors become invalid.
#[no_mangle]
pub unsafe extern "C" fn wbe_compile_free(result: *mut WbeCompileResult) {
    if !result.is_null() {
        drop(Box::from_raw(result));
    }
}

/// Builds an engine from runtime rules text and serializes it. On success
/// `*out` owns `*out_len` bytes; release them with `wbe_bytes_free`.
///
/// # Safety
/// `runtime_text` must be a valid NUL-terminated string;
/// `out` and `out_len` must be valid pointers.
#[no_mangle]
pub unsafe extern "C" fn wbe_engine_build(
    runtime_text: *const c_char,
    out: *mut *mut u8,
    out_len: *mut usize,
) -> bool {
    if out.is_null() || out_len.is_null() {
        set_error("out is NULL");
        return false;
    }
    *out = ptr::null_mut();
    *out_len = 0;
    guard(false, || {
        let text = cstr(runtime_text, "runtime_text")?;
        let lines: Vec<String> = text.lines().map(str::to_owned).collect();
        let bytes = Engine::build(&lines).serialize().into_boxed_slice();
        *out_len = bytes.len();
        *out = Box::into_raw(bytes) as *mut u8;
        Ok(true)
    })
}

/// # Safety
/// `bytes` must be NULL or come from `wbe_engine_build` or `wbe_classify_lines` with exactly `len`.
#[no_mangle]
pub unsafe extern "C" fn wbe_bytes_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)));
    }
}

/// Maps the engine serialized at `offset` in the file at `path`
/// (`Engine::open`); replace the file by rename, never write it in place.
///
/// # Safety
/// `path` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn wbe_engine_open(path: *const c_char, offset: usize) -> *mut Engine {
    guard(ptr::null_mut(), || {
        let path = cstr(path, "path")?;
        Ok(Box::into_raw(Box::new(Engine::open(path.as_ref(), offset)?)))
    })
}

/// # Safety
/// `engine` must be NULL or a live handle from `wbe_engine_open`; `url` a
/// valid NUL-terminated string, `top_url` NULL (a top frame) or one. Free the
/// result with `wbe_string_free`.
#[no_mangle]
pub unsafe extern "C" fn wbe_engine_lookup(
    engine: *const Engine,
    url: *const c_char,
    top_url: *const c_char,
) -> *mut c_char {
    guard(ptr::null_mut(), || {
        let engine = engine.as_ref().ok_or("engine is NULL")?;
        let url = cstr(url, "url")?;
        let top_url = if top_url.is_null() { None } else { Some(cstr(top_url, "top_url")?) };
        let json = serde_json::to_string(&engine.lookup_frame(url, top_url)).map_err(|e| e.to_string())?;
        Ok(to_c(json)?.into_raw())
    })
}

/// # Safety
/// `engine` must be NULL or a live handle from `wbe_engine_open`, not yet freed.
#[no_mangle]
pub unsafe extern "C" fn wbe_engine_free(engine: *mut Engine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

pub const WBE_LINE_KIND_IGNORED: u8 = 0;
pub const WBE_LINE_KIND_NETWORK: u8 = 1;
pub const WBE_LINE_KIND_ELEMENT_HIDING: u8 = 2;
pub const WBE_LINE_KIND_ADVANCED: u8 = 3;
pub const WBE_LINE_KIND_UNSUPPORTED: u8 = 4;

fn classify_line_tag(line: &str) -> u8 {
    let normalized = crate::normalize::adguard_to_ubo(line);
    match crate::parse_line(&normalized, SourceRef::default()) {
        ParsedLine::Ignored => WBE_LINE_KIND_IGNORED,
        ParsedLine::Rule(Rule::Network(_)) => WBE_LINE_KIND_NETWORK,
        ParsedLine::Rule(Rule::Cosmetic(rule)) => match rule.body {
            CosmeticBody::Hide(_) => WBE_LINE_KIND_ELEMENT_HIDING,
            CosmeticBody::Procedural(_) | CosmeticBody::Style(_) => WBE_LINE_KIND_ADVANCED,
        },
        ParsedLine::Rule(Rule::Scriptlet(_)) => WBE_LINE_KIND_ADVANCED,
        ParsedLine::Unsupported { .. } | ParsedLine::Invalid { .. } => WBE_LINE_KIND_UNSUPPORTED,
    }
}

/// Parses one line for the rule editor. Returns the `ParsedLine` JSON.
///
/// # Safety
/// `line` must be a valid NUL-terminated string. Free the result with
/// `wbe_string_free`.
#[no_mangle]
pub unsafe extern "C" fn wbe_classify_line(line: *const c_char) -> *mut c_char {
    guard(ptr::null_mut(), || {
        let line = cstr(line, "line")?;
        let normalized = crate::normalize::adguard_to_ubo(line);
        let parsed = crate::parse_line(&normalized, SourceRef::default());
        let json = serde_json::to_string(&parsed).map_err(|e| e.to_string())?;
        Ok(to_c(json)?.into_raw())
    })
}

fn classify_chunk(text: &str) -> Vec<u8> {
    let mut tags = Vec::with_capacity(text.len() / 40);
    for line in text.lines() {
        tags.push(classify_line_tag(line));
    }
    tags
}

fn classify_lines_str(text: &str) -> Vec<u8> {
    if text.is_empty() {
        return Vec::new();
    }
    const PARALLEL_CHUNK_BYTES: usize = 128 * 1024;
    let spans = crate::apply::line_spans(text, PARALLEL_CHUNK_BYTES);
    if spans.len() <= 1 {
        return classify_chunk(text);
    }
    let per_chunk = crate::compile::parallel_indices(spans.len(), |i| {
        classify_chunk(&text[spans[i].0.clone()])
    });
    let total: usize = per_chunk.iter().map(Vec::len).sum();
    let mut tags = Vec::with_capacity(total);
    for chunk_tags in per_chunk {
        tags.extend_from_slice(&chunk_tags);
    }
    tags
}

/// Classifies every newline-delimited line in `text` in a single FFI call,
/// writing packed 1-byte `WBE_LINE_KIND_*` tags into `*out`.
///
/// # Safety
/// `text` must be readable for `text_len` bytes when `text_len > 0` (and
/// non-NULL even when empty); `out` and `out_len` must be valid pointers.
/// Release `*out` with `wbe_bytes_free(*out, *out_len)`.
#[no_mangle]
pub unsafe extern "C" fn wbe_classify_lines(
    text: *const u8,
    text_len: usize,
    out: *mut *mut u8,
    out_len: *mut usize,
) -> bool {
    if out.is_null() || out_len.is_null() {
        set_error("out is NULL");
        return false;
    }
    *out = ptr::null_mut();
    *out_len = 0;
    guard(false, || {
        if text.is_null() {
            return Err("text is NULL".into());
        }
        let bytes = std::slice::from_raw_parts(text, text_len);
        let text = std::str::from_utf8(bytes).map_err(|_| "text is not UTF-8".to_string())?;
        let tags = classify_lines_str(text);
        if !tags.is_empty() {
            let boxed = tags.into_boxed_slice();
            *out_len = boxed.len();
            *out = Box::into_raw(boxed) as *mut u8;
        }
        Ok(true)
    })
}

/// `wbe::OUTPUT_VERSION`.
#[no_mangle]
pub extern "C" fn wbe_output_version() -> u32 {
    crate::OUTPUT_VERSION
}

/// The registrable domain of `host` (`wbe::registrable_domain`), or NULL.
///
/// # Safety
/// `host` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn wbe_registrable_domain(host: *const c_char) -> *mut c_char {
    guard(ptr::null_mut(), || {
        match crate::registrable_domain(cstr(host, "host")?) {
            Some(root) => Ok(to_c(root.to_string())?.into_raw()),
            None => Ok(ptr::null_mut()),
        }
    })
}

/// # Safety
/// `s` must be NULL or a string returned by this library, not yet freed.
#[no_mangle]
pub unsafe extern "C" fn wbe_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CStr;

    fn c(s: &str) -> CString {
        CString::new(s).unwrap()
    }

    unsafe fn take(p: *mut c_char) -> String {
        let s = CStr::from_ptr(p).to_str().unwrap().to_owned();
        wbe_string_free(p);
        s
    }

    unsafe fn last_error() -> String {
        CStr::from_ptr(wbe_last_error())
            .to_str()
            .unwrap()
            .to_owned()
    }

    /// A file holding `header` and then the engine for `rules`, and the
    /// engine's offset.
    unsafe fn build_file(name: &str, header: &[u8], rules: &str) -> (CString, usize) {
        let rules = c(rules);
        let (mut out, mut len) = (ptr::null_mut(), 0);
        assert!(wbe_engine_build(rules.as_ptr(), &mut out, &mut len));
        let path = std::env::temp_dir().join(format!("wbe-ffi-{}-{name}", std::process::id()));
        std::fs::write(&path, [header, std::slice::from_raw_parts(out, len)].concat()).unwrap();
        wbe_bytes_free(out, len);
        (c(path.to_str().unwrap()), header.len())
    }

    #[test]
    fn engine_round_trip_through_c_abi() {
        unsafe {
            let (path, offset) = build_file("round-trip", b"header", "example.com##.ad\nexample.com##+js(set-constant, a, true)\n@@||scoped.example/app/$document");
            let engine = wbe_engine_open(path.as_ptr(), offset);
            assert!(!engine.is_null(), "{}", last_error());
            // A publish replaces the file; the open engine keeps its mapping.
            std::fs::remove_file(path.to_str().unwrap()).unwrap();
            let url = c("https://example.com/");
            let json = take(wbe_engine_lookup(engine, url.as_ptr(), ptr::null()));
            assert!(json.contains(r#""hide":[".ad"]"#), "{json}");
            assert!(
                json.contains(r#""scriptlets":[["set-constant","a","true"]]"#),
                "{json}"
            );
            assert!(json.contains(r#""urlScoped":false"#), "{json}");
            let scoped_url = c("https://scoped.example/other");
            let scoped_json = take(wbe_engine_lookup(engine, scoped_url.as_ptr(), ptr::null()));
            assert!(scoped_json.contains(r#""urlScoped":true"#), "{scoped_json}");
            wbe_engine_free(engine);
        }
    }

    #[test]
    fn null_and_invalid_inputs_fail_cleanly() {
        unsafe {
            let (mut out, mut len) = (ptr::null_mut(), 0);
            assert!(!wbe_engine_build(ptr::null(), &mut out, &mut len));
            assert!(last_error().contains("runtime_text is NULL"));
            assert!(out.is_null());

            assert!(wbe_engine_open(ptr::null(), 0).is_null());
            let (junk, _) = build_file("junk", b"", "");
            assert!(wbe_engine_open(junk.as_ptr(), 3).is_null());
            assert!(last_error().contains("engine"));
            assert!(wbe_engine_open(c("/nonexistent/engine").as_ptr(), 0).is_null());

            assert!(wbe_engine_lookup(ptr::null(), c("https://a/").as_ptr(), ptr::null()).is_null());
            let (empty, offset) = build_file("empty", b"", "");
            let engine = wbe_engine_open(empty.as_ptr(), offset);
            assert!(wbe_engine_lookup(engine, ptr::null(), ptr::null()).is_null());
            assert!(last_error().contains("url is NULL"));
            wbe_engine_free(engine);

            assert!(wbe_classify_line(ptr::null()).is_null());

            wbe_engine_free(ptr::null_mut());
            wbe_compile_free(ptr::null_mut());
            wbe_string_free(ptr::null_mut());
            wbe_bytes_free(ptr::null_mut(), 0);
        }
    }

    #[test]
    fn invalid_utf8_is_an_error() {
        unsafe {
            let bad: [c_char; 3] = [0x66, -1, 0];
            assert!(wbe_classify_line(bad.as_ptr()).is_null());
            assert!(last_error().contains("not UTF-8"));
        }
    }

    #[test]
    fn plan_rejects_invalid_shards_and_compiles_admissions() {
        unsafe {
            let invalid = c(
                r#"{"safari":[18,0],"lists":[{"id":"list","text":"||example.com^"}],"targets":[{"slot":1,"lists":[{"list":0,"shard":[0,0]}]}]}"#,
            );
            assert!(wbe_plan_new(invalid.as_ptr(), ptr::null()).is_null());
            assert!(last_error().contains("invalid target shard"));

            let request = c(
                r#"{"safari":[18,0],"lists":[{"id":"list","text":"||example.com^"}],"targets":[{"slot":1,"lists":[{"list":0}]}]}"#,
            );
            let plan = wbe_plan_new(request.as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            let result = wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), false, 0, ptr::null());
            assert!(!result.is_null(), "{}", last_error());
            assert!(!wbe_compile_unchanged(result));
            let stats = CStr::from_ptr(wbe_compile_stats_json(result))
                .to_str()
                .unwrap();
            let stats: serde_json::Value = serde_json::from_str(stats).unwrap();
            assert_eq!(stats["admitted"]["list"], 1);
            // The fingerprint the output was compiled with leaves nothing to compile.
            let fingerprint: u64 = stats["fingerprint"].as_str().unwrap().parse().unwrap();
            wbe_compile_free(result);
            let result = wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), true, fingerprint, ptr::null());
            assert!(!result.is_null(), "{}", last_error());
            assert!(wbe_compile_unchanged(result));
            wbe_compile_free(result);
            assert!(wbe_plan_compile_target(plan, 1, c("[]").as_ptr(), false, 0, ptr::null()).is_null());
            assert!(last_error().contains("target index out of bounds"));
            wbe_plan_free(plan);
        }
    }

    #[test]
    fn plan_target_fingerprint_matches_the_compiled_one() {
        unsafe {
            let request = c(
                r#"{"safari":[18,0],"lists":[{"id":"list","text":"||fingerprint.example^"}],"targets":[{"slot":1,"lists":[{"list":0}]}]}"#,
            );
            let plan = wbe_plan_new(request.as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            let fingerprint = wbe_plan_target_fingerprint(plan, 0, c("[]").as_ptr());
            assert_ne!(fingerprint, 0, "{}", last_error());
            let result = wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), false, 0, ptr::null());
            let stats = CStr::from_ptr(wbe_compile_stats_json(result)).to_str().unwrap();
            let stats: serde_json::Value = serde_json::from_str(stats).unwrap();
            assert_eq!(stats["fingerprint"], fingerprint.to_string());
            wbe_compile_free(result);
            // A different extras text is a different blocker.
            let other = wbe_plan_target_fingerprint(plan, 0, c(r#"[{"text":"||other.example^"}]"#).as_ptr());
            assert_ne!(other, fingerprint);
            assert_eq!(wbe_plan_target_fingerprint(plan, 1, c("[]").as_ptr()), 0);
            assert!(last_error().contains("target index out of bounds"));
            assert_eq!(wbe_plan_target_fingerprint(plan, 0, ptr::null()), 0);
            assert!(last_error().contains("extras_json is NULL"));
            assert_eq!(wbe_plan_target_fingerprint(ptr::null(), 0, c("[]").as_ptr()), 0);
            wbe_plan_free(plan);
        }
    }

    #[test]
    fn plan_reports_capacity_errors_before_returning_output() {
        unsafe {
            let request = |text: &str| c(&serde_json::json!({
                "safari": [18, 0], "limits": {"rules": 1},
                "lists": [{"id": "list", "text": text}],
                "targets": [{"slot": 1, "lists": [{"list": 0}]}, {"slot": 2, "lists": []}]
            }).to_string());
            // Three blocks cannot fit two blockers of one rule each; two could.
            let plan = wbe_plan_new(request("||one.example^$script\n||two.example^$script\n||three.example^$script").as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            let capacity = CStr::from_ptr(wbe_plan_capacity_json(plan)).to_str().unwrap();
            let capacity: serde_json::Value = serde_json::from_str(capacity).unwrap();
            assert_eq!(capacity["rules"], 1);
            assert_eq!(capacity["slots"].as_array().unwrap().len(), 2);
            assert_eq!(capacity["slots"][0]["rules"], 3);
            assert!(capacity["slots"][0]["bytes"].as_u64().unwrap() > 0);
            assert_eq!(capacity["slots"][1]["rules"], 0);
            let message = CStr::from_ptr(wbe_plan_capacity_message(plan)).to_str().unwrap();
            assert!(message.contains("exceeds content blocker budgets"), "{message}");
            // Measuring an over-capacity selection still compiles each target.
            let result = wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), false, 0, ptr::null());
            assert!(!result.is_null(), "{}", last_error());
            wbe_compile_free(result);
            wbe_plan_free(plan);

            let request = c(r#"{"safari":[18,0],"limits":{"rules":1},"lists":[{"id":"list","text":"||one.example^$script"}],"targets":[{"slot":1,"lists":[{"list":0}]}]}"#);
            let plan = wbe_plan_new(request.as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            assert!(wbe_plan_capacity_json(plan).is_null());
            let extras = c(r#"[{"text":"||two.example^$script"}]"#);
            assert!(wbe_plan_compile_target(plan, 0, extras.as_ptr(), false, 0, ptr::null()).is_null());
            assert!(last_error().contains("capacity exceeded"));
            wbe_plan_free(plan);
        }
    }

    #[test]
    fn plan_compiles_targets_concurrently() {
        unsafe {
            let request = c(
                r#"{"safari":[18,0],"lists":[{"id":"list","text":"||example.com^"}],"targets":[{"slot":1,"lists":[{"list":0}]},{"slot":2,"lists":[{"list":0}]}]}"#,
            );
            let plan = wbe_plan_new(request.as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            let shared = &*plan;
            std::thread::scope(|scope| {
                for target in 0..2 {
                    scope.spawn(move || {
                        let result = wbe_plan_compile_target(shared, target, c("[]").as_ptr(), false, 0, ptr::null());
                        assert!(!result.is_null(), "{}", last_error());
                        let stats = CStr::from_ptr(wbe_compile_stats_json(result))
                            .to_str()
                            .unwrap();
                        assert!(serde_json::from_str::<serde_json::Value>(stats).unwrap()
                            ["admitted"]
                            .is_object());
                        wbe_compile_free(result);
                    });
                }
            });
            wbe_plan_free(plan);
        }
    }

    #[test]
    fn cancelled_token_aborts_plan_and_compile_cleanly() {
        unsafe {
            let request = c(
                r#"{"safari":[18,0],"lists":[{"id":"list","text":"||cancel.example^\n||other.example^"}],"targets":[{"slot":1,"lists":[{"list":0}]}]}"#,
            );
            let cancel = wbe_cancel_new();
            wbe_cancel(cancel);
            assert!(wbe_plan_new(request.as_ptr(), cancel).is_null());
            assert!(wbe_last_error_is_cancelled());

            // Fresh plan without cancellation still compiles identically (caches intact).
            let plan = wbe_plan_new(request.as_ptr(), ptr::null());
            assert!(!plan.is_null(), "{}", last_error());
            assert!(!wbe_last_error_is_cancelled());

            // Pre-cancelled target compile stops cleanly and sets cancelled flag.
            assert!(wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), false, 0, cancel).is_null());
            assert!(wbe_last_error_is_cancelled());

            // Uncancelled compile on the same plan still succeeds.
            let result = wbe_plan_compile_target(plan, 0, c("[]").as_ptr(), false, 0, ptr::null());
            assert!(!result.is_null(), "{}", last_error());
            assert!(!wbe_last_error_is_cancelled());
            wbe_compile_free(result);
            wbe_plan_free(plan);
            wbe_cancel_free(cancel);
        }
    }

    #[test]
    fn classify_lines_matches_single_line_classification() {
        unsafe {
            let lines = [
                "! Title: Sample",
                "[Adblock Plus 2.0]",
                "",
                "||ads.example.com^",
                "example.com##.banner",
                "example.com#?#.card:has(> .ad)",
                "example.com#$#body { overflow: auto !important; }",
                "example.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')",
                "||",
                "@@||example.com^$jsinject",
            ];
            let expected: Vec<u8> = lines
                .iter()
                .map(|line| {
                    let c_line = c(line);
                    let json = take(wbe_classify_line(c_line.as_ptr()));
                    let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
                    match parsed["status"].as_str() {
                        Some("ignored") => WBE_LINE_KIND_IGNORED,
                        Some("rule") => match parsed["kind"].as_str() {
                            Some("network") => WBE_LINE_KIND_NETWORK,
                            Some("cosmetic") => {
                                if parsed["body"]["type"].as_str() == Some("hide") {
                                    WBE_LINE_KIND_ELEMENT_HIDING
                                } else {
                                    WBE_LINE_KIND_ADVANCED
                                }
                            }
                            _ => WBE_LINE_KIND_ADVANCED,
                        },
                        _ => WBE_LINE_KIND_UNSUPPORTED,
                    }
                })
                .collect();

            for joined in [lines.join("\n"), format!("{}\n", lines.join("\n")), lines.join("\r\n")] {
                let (mut out, mut len) = (ptr::null_mut(), 0);
                assert!(
                    wbe_classify_lines(joined.as_ptr(), joined.len(), &mut out, &mut len),
                    "{}",
                    last_error()
                );
                assert_eq!(len, expected.len());
                let actual = std::slice::from_raw_parts(out, len).to_vec();
                assert_eq!(actual, expected);
                wbe_bytes_free(out, len);
            }
        }
    }

    #[test]
    fn classify_lines_handles_empty_null_and_invalid_utf8() {
        unsafe {
            let (mut out, mut len) = (ptr::null_mut(), 0);
            let empty = b"";
            assert!(wbe_classify_lines(empty.as_ptr(), 0, &mut out, &mut len));
            assert!(out.is_null());
            assert_eq!(len, 0);

            assert!(!wbe_classify_lines(empty.as_ptr(), 0, ptr::null_mut(), &mut len));
            assert!(last_error().contains("out is NULL"));
            assert!(!wbe_classify_lines(empty.as_ptr(), 0, &mut out, ptr::null_mut()));
            assert!(last_error().contains("out is NULL"));

            assert!(!wbe_classify_lines(ptr::null(), 0, &mut out, &mut len));
            assert!(last_error().contains("text is NULL"));
            assert!(out.is_null());
            assert_eq!(len, 0);

            let bad = [0x66_u8, 0xff_u8];
            assert!(!wbe_classify_lines(bad.as_ptr(), bad.len(), &mut out, &mut len));
            assert!(last_error().contains("text is not UTF-8"));
            assert!(out.is_null());
            assert_eq!(len, 0);
        }
    }

    #[test]
    fn classify_lines_parallel_matches_serial() {
        unsafe {
            let sample = [
                "! Comment line",
                "",
                "||ads.example.com/banner.js$script,third-party,domain=site.example",
                "example.com##.ad-box",
                "example.com#?#.card:has(> .ad)",
                "example.com#%#//scriptlet('set-constant', 'a', '1')",
                "||café.example^\r",
                "||",
            ];
            let mut text = String::with_capacity(340 * 1024);
            for i in 0..1600 {
                for line in sample {
                    text.push_str(line);
                    text.push_str(if i % 3 == 0 { "\r\n" } else { "\n" });
                }
            }
            assert!(text.len() >= 256 * 1024);
            let expected: Vec<u8> = text.lines().map(classify_line_tag).collect();

            let (mut out, mut len) = (ptr::null_mut(), 0);
            assert!(
                wbe_classify_lines(text.as_ptr(), text.len(), &mut out, &mut len),
                "{}",
                last_error()
            );
            assert_eq!(len, expected.len());
            let actual = std::slice::from_raw_parts(out, len).to_vec();
            assert_eq!(actual, expected);
            wbe_bytes_free(out, len);
        }
    }

    #[test]
    fn plan_measured_slots_and_scan_fingerprints_ffi() {
        unsafe {
            let req = c(&serde_json::json!({
                "safari": [18, 0], "limits": {"rules": 100, "bytes": 100_000},
                "lists": [{"id": "ads", "text": "||ffi-scan.example^"}],
                "targets": [{"slot": 1, "lists": [{"list": 0}]}, {"slot": 5, "lists": [], "extras": [{"text": "zapped.example##.ad", "trusted": true}]}]
            }).to_string());
            let scan: serde_json::Value = serde_json::from_str(&take(wbe_plan_scan_fingerprints(req.as_ptr(), ptr::null()))).unwrap();
            let fps = scan["fingerprints"].as_array().unwrap();
            let plan = wbe_plan_new(req.as_ptr(), ptr::null());
            let slots: serde_json::Value = serde_json::from_str(CStr::from_ptr(wbe_plan_measured_slots_json(plan)).to_str().unwrap()).unwrap();
            assert_eq!((&scan["fits_limits"], fps.len(), slots.as_array().unwrap().len(), &slots[0]["rules"], &slots[1]["rules"]),
                       (&serde_json::json!(true), 2, 2, &serde_json::json!(2), &serde_json::json!(1)));
            assert_eq!(fps[0].as_str().unwrap().parse::<u64>().unwrap(), wbe_plan_target_fingerprint(plan, 0, c("[]").as_ptr()));
            assert_eq!(fps[1].as_str().unwrap().parse::<u64>().unwrap(), wbe_plan_target_fingerprint(plan, 1, c(r#"[{"text":"zapped.example##.ad","trusted":true}]"#).as_ptr()));
            wbe_plan_free(plan);
            let cancel = wbe_cancel_new();
            wbe_cancel(cancel);
            assert!(wbe_plan_scan_fingerprints(req.as_ptr(), cancel).is_null() && wbe_last_error_is_cancelled());
            wbe_cancel_free(cancel);
            assert!(wbe_plan_scan_fingerprints(c("{bad").as_ptr(), ptr::null()).is_null() && wbe_plan_measured_slots_json(ptr::null()).is_null());
        }
    }
}
