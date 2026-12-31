// Tests for content.js (blank-frame payloads, Init handoff, lifecycle fidelity,
// tracking URL cleanup, scriptlet/procedural retries, BFCache style restore,
// filter subscription links) and set-cookie/set-cookie-reload scriptlets (#1169).
//
// Run: node scripts/test_content_scripts.mjs [path/to/content.js]

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { createSuite, makeBackgroundHarness, makeContentHarness, readRepo, settle } from "./helpers/extension-harness.mjs";

const suite = createSuite("content script, BFCache restore, set-cookie, and subscription link checks");
const { check } = suite;
const contentSource = process.argv[2] ? readFileSync(process.argv[2], "utf8") : readRepo("wBlock Scripts (iOS)", "Resources", "content.js");
const backgroundSource = readRepo("wBlock Scripts (iOS)", "Resources", "background.js");

// 0. YouTube sleep timer (#1305) and tab underline (#1306)
{
  const makeYouTube = (saved = null, href = "https://m.youtube.com/watch?v=a") => {
    let now = 1_000_000;
    const store = new Map(saved === null ? [] : [["wblock.sleepTimer.v1", String(saved)]]), timeouts = [];
    const media = { paused: 0, pause() { this.paused += 1; } };
    const activation = { isActive: false };
    const h = makeContentHarness({
      source: contentSource, href,
      globals: {
        Date: class extends Date { static now() { return now; } },
        sessionStorage: { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, v), removeItem: (k) => store.delete(k) },
        navigator: { userAgent: "test", userActivation: activation },
        setTimeout: (fn, ms) => { timeouts.push({ fn, ms }); return timeouts.length; }, clearTimeout: () => {},
      },
      sendMessage: () => ({ type: "InitContentScript", disabled: true }),
    });
    h.document.querySelectorAll = (sel) => (sel === "video, audio" ? [media] : []);
    const fire = (name) => { for (const fn of h.docListeners.get(name) || []) fn({ target: media, isTrusted: true }); };
    return { h, media, store, activation, fire, advance: (ms) => { now += ms; }, now: () => now,
      send: (minutes) => h.onMessage({ type: "wblock:sleepTimer", minutes }) };
  };

  const yt = makeYouTube();
  const started = await yt.send(15);
  yt.advance(14 * 60000); yt.fire("timeupdate");
  const early = yt.media.paused, left = (await yt.send()).remainingMs;
  yt.advance(60000); yt.fire("timeupdate");
  const onTime = yt.media.paused, after = (await yt.send()).remainingMs;
  yt.fire("playing");
  const nextVideo = yt.media.paused;
  yt.activation.isActive = true; yt.fire("playing");
  const userPlay = yt.media.paused;
  yt.activation.isActive = false; yt.advance(15001); yt.fire("playing");
  check("sleep timer pauses at the deadline, holds off the next video, and lets the person press play",
    started?.remainingMs === 900000 && early === 0 && left === 60000 && onTime === 1 && after === 0
      && nextVideo === 2 && userPlay === 2 && yt.media.paused === 2 && yt.store.size === 0,
    JSON.stringify({ started, early, left, onTime, after, nextVideo, userPlay }));

  const off = makeYouTube(); await off.send(15); await off.send(0); off.advance(3600000); off.fire("timeupdate");
  const reloaded = makeYouTube(1_000_000 + 300000), stale = makeYouTube(5);
  stale.fire("timeupdate");
  check("sleep timer can be turned off, survives a reload, forgets a past deadline, and stays off other sites",
    off.media.paused === 0 && off.store.size === 0 && (await reloaded.send()).remainingMs === 300000
      && stale.media.paused === 0 && stale.store.size === 0
      && makeYouTube(null, "https://example.com/").send(15) === undefined);

  const observers = { resize: null, mutation: null }, docFor = (hiddenShorts) => {
    const group = { observed: 0 };
    const tab = (left, width, selected) => ({ offsetLeft: left, offsetWidth: width, getAttribute: () => String(selected), closest: () => group, parentElement: { scrollLeft: 0 } });
    const tabs = hiddenShorts ? [tab(0, 48, false), tab(0, 0, false), tab(145, 48, true)] : [tab(0, 48, false), tab(72, 48, false), tab(217, 48, true)];
    const slider = { offsetLeft: 0, style: { transform: "translateX(169px)", width: "48px" } };
    Object.assign(group, { querySelector: () => slider, querySelectorAll: () => tabs, tabs, slider });
    return group;
  };
  const underline = async (hiddenShorts) => {
    const group = docFor(hiddenShorts);
    const h = makeContentHarness({
      source: contentSource, href: "https://www.youtube.com/@a/streams",
      globals: {
        ResizeObserver: class { constructor(cb) { observers.resize = cb; } observe() {} },
        MutationObserver: class { constructor(cb) { observers.mutation = cb; } observe() {} disconnect() {} },
      },
      sendMessage: () => ({ type: "InitContentScript", disabled: false, paused: false, payload: { css: [], procedural: [], scriptlets: [] } }),
    });
    h.document.querySelectorAll = (sel) => (sel === "yt-tab-group-shape" ? [group] : []);
    await settle();
    for (const fn of h.docListeners.get("yt-navigate-finish") || []) fn({});
    observers.resize?.([{ target: group.tabs[1] }]);
    return group.slider.style.transform;
  };
  const moved = await underline(true), untouched = await underline(false);
  check("YouTube tab underline follows the selected tab only when a filter hides a tab",
    moved === "translateX(145px)" && untouched === "translateX(169px)", `${moved} ${untouched}`);
}

// 1. Blank-frame payload application (attribute-keyed CSS hides without leaking selectors, procedural, no page scripts, empty)
{
  const runBlank = async (payload, matchingSelectors = []) => {
    const applied = [];
    const matchedEls = new Map();
    const h = makeContentHarness({
      source: contentSource, href: "about:blank", readyState: "loading",
      wbeProcedural: { apply: (f) => applied.push(f) },
      sendMessage: (m) => (m?.type === "InitContentScript" ? { type: "InitContentScript", disabled: false, paused: false, payload } : {}),
    });
    h.document.querySelectorAll = (sel) => {
      if (!matchingSelectors.includes(sel)) return [];
      if (!matchedEls.has(sel)) {
        const attrs = new Map();
        matchedEls.set(sel, { attrs, setAttribute: (k, v) => attrs.set(k, v) });
      }
      return [matchedEls.get(sel)];
    };
    await settle();
    return { applied, styles: h.styles(), scripts: h.scripts(), matchedEls, messages: h.messages };
  };

  const unmatched = await runBlank({ css: ["#secret-user-rule"], procedural: [], scriptlets: [] }, []);
  const full = await runBlank(
    { css: ["#blank-probe", "div.ad"], procedural: ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets: [["set-constant", "p", "1"]] },
    ["#blank-probe", "div.ad"],
  );
  check("blank frame hides matched elements without leaking raw selector text, forwards procedural, and injects no page script",
    unmatched.styles.length === 0
      && full.styles.length === 1
      && !full.styles[0].textContent.includes("#blank-probe") && !full.styles[0].textContent.includes("div.ad")
      && full.styles[0].textContent.includes('data-wblock-r-0="1"') && full.styles[0].textContent.includes("display: none !important;")
      && full.matchedEls.get("#blank-probe")?.attrs.get("data-wblock-r-0") === "1"
      && full.applied.length === 1 && full.applied[0][0] === '{"selector":[{"type":"css","arg":"div"}]}'
      && full.scripts.length === 0);

  const media = "@media (max-width: 768px) { .ad { margin: 0 !important; } }";
  const styled = await runBlank({ css: [], styles: [media], procedural: [], scriptlets: [] }, [".ad"]);
  const empty = await runBlank({ css: [], procedural: [], scriptlets: [] });
  check("blank frame preserves conditional stylesheets via attribute selector and ignores empty payloads",
    styled.styles.length === 1
      && styled.styles[0].textContent === '@media (max-width: 768px) { [data-wblock-r-0="1"] { margin: 0 !important; } }'
      && empty.styles.length === 0 && empty.scripts.length === 0 && empty.applied.length === 0);

  let observerCb = null, queryCalls = 0;
  const throttled = makeContentHarness({
    source: contentSource, href: "about:blank", readyState: "loading", fakeTimers: true,
    sendMessage: (m) => (m?.type === "InitContentScript" ? { type: "InitContentScript", disabled: false, paused: false, payload: { css: [".ad-slot"] } } : {}),
  });
  throttled.sandbox.MutationObserver = class { constructor(cb) { observerCb = cb; } observe() {} };
  throttled.document.querySelectorAll = () => (queryCalls += 1, [{ getAttribute: () => null, setAttribute() {} }]);
  await settle();
  observerCb?.([{ addedNodes: [{ nodeType: 3 }, throttled.styles()[0]], removedNodes: [{ nodeType: 1 }] }]);
  await throttled.timers.advance(20);
  const afterIgnored = queryCalls;
  observerCb?.([{ addedNodes: [{ nodeType: 1 }] }]);
  observerCb?.([{ addedNodes: [{ nodeType: 1 }] }]);
  const beforeRaf = queryCalls;
  await throttled.timers.advance(1);
  check("blank frame observer ignores non-element/own-style mutations and coalesces element bursts into one rAF pass",
    afterIgnored === 1 && beforeRaf === 1 && queryCalls === 2);
}

// 2. InitContentScript authoritative handoff & error suppressing removeparam
{
  const ok = makeContentHarness({
    source: contentSource, href: "https://youtube.com/", readyState: "loading",
    sendMessage: (m) => {
      if (m.action === "wblock:getBlockingState") return { disabled: true, paused: false };
      if (m.type === "InitContentScript") return { disabled: false, paused: false, payload: { css: ["#race-probe"], procedural: [], scriptlets: [] } };
      if (m.action === "wblock:restoreFrameStyles") return { restored: true };
      return {};
    },
  });
  await settle();
  check("authoritative Init response requests USER sheets instead of DOM style without disabled-state fallback lookup",
    ok.messages.some((m) => m?.type === "InitContentScript" && "origin" in m)
      && !ok.messages.some((m) => m?.action === "wblock:getSiteDisabledState" || m?.action === "wblock:getBlockingState")
      && ok.styles().length === 0
      && ok.messages.some((m) => m?.action === "wblock:restoreFrameStyles"));

  const err = makeContentHarness({
    source: contentSource, href: "https://youtube.com/?utm_source=test", readyState: "loading",
    sendMessage: (m) => m.type === "InitContentScript"
      ? { type: "InitContentScript", state: "error", error: "native failed" }
      : { ok: true, cleanUrl: "https://youtube.com/" },
  });
  await settle();
  check("native Init error suppresses removeparam cleanup", !err.messages.some((m) => m?.action === "wblock:getCleanURL"));
}

// 3. Lifecycle event fidelity across document states & Cloudflare skip
{
  const httpDocOk = (n) => n === "contextmenu" || n === "click";
  const blankDocOk = (n) => n === "contextmenu";
  const topWinOk = (n) => n === "pageshow" || n === "pagehide";
  const subWinOk = (n) => n === "pageshow";

  for (const [label, opts, docPred, winPred] of [
    ["top HTTP loading", { href: "https://example.com/", readyState: "loading", topLevel: true, pendingInit: true }, httpDocOk, topWinOk],
    ["subframe HTTP", { href: "https://example.com/frame", readyState: "loading", topLevel: false, pendingInit: true }, httpDocOk, subWinOk],
    ["top blank", { href: "about:blank", readyState: "loading", topLevel: true }, blankDocOk, topWinOk],
    ["subframe blank", { href: "about:blank", readyState: "loading", topLevel: false, pendingInit: true }, blankDocOk, subWinOk],
    ["data frame", { href: "data:text/html,frame", readyState: "loading", topLevel: false }, blankDocOk, subWinOk],
    ["interactive HTTP", { href: "https://example.com/interactive", readyState: "interactive", topLevel: true }, httpDocOk, topWinOk],
    ["complete HTTP", { href: "https://example.com/complete", readyState: "complete", topLevel: true }, httpDocOk, topWinOk],
  ]) {
    const h = makeContentHarness({
      source: contentSource, ...opts,
      sendMessage: (m) => (opts.pendingInit && m?.type === "InitContentScript" ? new Promise(() => {}) : {}),
    });
    await settle();
    check(`lifecycle fidelity (${label})`,
      [...h.docListeners.keys()].every(docPred) && [...h.winListeners.keys()].every(winPred));
  }

  const cf = makeContentHarness({ source: contentSource, href: "https://challenges.cloudflare.com/turnstile", readyState: "loading", topLevel: false });
  await settle();
  check("Cloudflare frame skips InitContentScript", !cf.messages.some((m) => m?.type === "InitContentScript"));

  const subInit = makeContentHarness({
    source: contentSource, href: "https://www.youtube.com/embed/abc?autoplay=1", readyState: "loading", topLevel: false,
    sendMessage: (m) => (m?.type === "InitContentScript" ? { type: "InitContentScript", disabled: false, paused: false } : {}),
  });
  await settle();
  const subInitMsg = subInit.messages.find((m) => m?.type === "InitContentScript");
  check("HTTP subframe InitContentScript keeps scriptlets decoupled from userscript hydration",
    subInitMsg?.includeUserScripts === false && !subInit.sandbox.__wblockFrameInitialization);
}

// 4. Tracking URL cleanup (history.replaceState only, never location.replace/reload, fail-closed guards)
{
  const runCleanup = async ({ href, cleanUrlResponse, runtimeError = false, challengeDuring = false, navigateDuring = false }) => {
    const h = makeContentHarness({
      source: contentSource, href, readyState: "loading", title: "Example Page",
      sendMessage: (m, { documentObj, locationObj }) => {
        if (m?.type === "InitContentScript") return { type: "InitContentScript", disabled: false, paused: false, payload: { css: [], procedural: [], scriptlets: [] } };
        if (m?.action !== "wblock:getCleanURL") return {};
        if (runtimeError) return Promise.reject(new Error("runtime disconnected"));
        if (challengeDuring) documentObj.querySelector = () => ({});
        if (navigateDuring) locationObj.href = "https://example.com/another-page";
        return { ok: true, cleanUrl: cleanUrlResponse };
      },
    });
    await settle();
    return h;
  };

  const cleaned = await runCleanup({ href: "https://example.com/page?utm_source=newsletter&utm_medium=email", cleanUrlResponse: "https://example.com/page" });
  check("tracking cleanup uses history.replaceState without location replace/reload",
    cleaned.replaceStateCalls.length === 1 && cleaned.replaceStateCalls[0].url === "https://example.com/page"
      && cleaned.locationReplaceCalls.length === 0 && cleaned.locationReloadCalls.length === 0);

  for (const [label, opts] of [
    ["challenge during cleanup", { href: "https://example.com/page?token=keep", cleanUrlResponse: "https://example.com/page", challengeDuring: true }],
    ["navigation during cleanup", { href: "https://example.com/?utm_source=x", cleanUrlResponse: "https://example.com/", navigateDuring: true }],
    ["unchanged clean URL", { href: "https://example.com/landing?utm_source=keep&x=1", cleanUrlResponse: "https://example.com/landing?utm_source=keep&x=1" }],
    ["runtime error fail-closed", { href: "https://example.com/landing?fbclid=IwAR123&gclid=789", runtimeError: true }],
  ]) {
    const r = await runCleanup(opts);
    check(`tracking cleanup skips rewrite on ${label}`,
      r.replaceStateCalls.length === 0 && r.locationReplaceCalls.length === 0 && r.locationReloadCalls.length === 0);
  }
}

// 5. Scriptlet & procedural handoff retry + Turnstile precursor vs #challenge-form interstitial
{
  const calls = [["set-constant", "probe", "1"], ["prevent-fetch", "adsbygoogle"]];
  const scReqs = [];
  const sc = makeContentHarness({
    source: contentSource, href: "https://example.com/", readyState: "loading", fakeTimers: true,
    sendMessage: (m) => {
      if (m.type === "InitContentScript") return { disabled: false, paused: false, payload: { scriptlets: calls } };
      if (m.action === "wblock:injectScriptlets") {
        scReqs.push(m.scriptlets);
        return scReqs.length === 1 ? { injected: false, failedScriptlets: [calls[1]] } : { injected: true };
      }
      return {};
    },
  });
  await settle();
  await sc.timers.advance(200);
  check("failed scriptlet handoff retries only failed calls", scReqs.length === 2 && JSON.stringify(scReqs[1]) === JSON.stringify([calls[1]]));

  const procRules = ['{"selector":[{"type":"css-selector","arg":"div"},{"type":"has-text","arg":"Ad"}]}'];
  const procReqs = [];
  const artnet = makeContentHarness({
    source: contentSource, href: "https://www.artnet.com/", readyState: "loading", title: "Artnet", fakeTimers: true,
    querySelector: (sel) => (sel.includes("challenges.cloudflare.com") || sel.includes("challenge-platform") ? {} : null),
    sendMessage: (m) => {
      if (m.type === "InitContentScript") return { disabled: false, paused: false, payload: { styles: ["#newsletterModal { display: none !important; }"], procedural: procRules } };
      if (m.action === "wblock:restoreFrameStyles") return { restored: true };
      if (m.action === "wblock:injectProcedural") { procReqs.push(m.procedural); return procReqs.length === 1 ? { injected: false } : { injected: true }; }
      return {};
    },
  });
  await settle();
  await artnet.timers.advance(200);
  const interstitial = makeContentHarness({
    source: contentSource, href: "https://challenge.example/", readyState: "loading", title: "Site",
    querySelector: (sel) => (sel.includes("#challenge-form") ? {} : null),
    sendMessage: (m) => (m.type === "InitContentScript" ? { disabled: false, paused: false, payload: { styles: ["#ad { display: none !important; }"] } } : {}),
  });
  await settle();
  check("Turnstile precursor requests USER fallback styles & retries procedural; real #challenge-form skips",
    artnet.styles().length === 0 && artnet.messages.some((m) => m?.action === "wblock:restoreFrameStyles") && procReqs.length === 2
      && !interstitial.messages.some((m) => m?.action === "wblock:restoreFrameStyles") && interstitial.styles().length === 0);
}

// 6. BFCache frame style restore (virtual timers — zero 4.7s wall-clock wait)
{
  const bgReply = { type: "InitContentScript", disabled: false, paused: false };
  const pageReply = { type: "InitContentScript", disabled: false, paused: false, payload: { css: [".ad-slot-0"], styles: [], procedural: [], scriptlets: [] } };
  const openRestore = async ({ href = "https://example.com/", initReply = bgReply, title = "page", marker = "", restoreReply = () => ({ restored: true }) } = {}) => {
    const h = makeContentHarness({
      source: contentSource, href, title, marker, fakeTimers: true,
      sendMessage: (m, { messages }) => {
        if (m?.type === "InitContentScript") return initReply;
        if (m?.action === "wblock:restoreFrameStyles") return restoreReply(messages, h.timers);
        return {};
      },
    });
    if (href === "about:blank") {
      h.document.querySelectorAll = () => [{ setAttribute() {} }];
    }
    await settle();
    return {
      ...h,
      trustedPageshow: (persisted) => { for (const fn of h.winListeners.get("pageshow") || []) fn({ persisted, isTrusted: true }); },
      restores: () => h.messages.filter((m) => m?.action === "wblock:restoreFrameStyles"),
      inits: () => h.messages.filter((m) => m?.type === "InitContentScript").length,
    };
  };

  for (const [label, opts, persisted, expectedRestores] of [
    ["non-persisted pageshow", {}, false, 0],
    ["persisted with missing styles", {}, true, 1],
    ["persisted with marker present", { marker: "1" }, true, 0],
    ["blank frame applied in-page", { href: "about:blank", initReply: pageReply }, true, 0],
    ["Cloudflare challenge title", { title: "Just a moment..." }, true, 0],
    ["site disabled while cached", { initReply: { ...bgReply, disabled: true } }, true, 1],
  ]) {
    const p = await openRestore(opts);
    p.trustedPageshow(persisted);
    await settle();
    const rs = p.restores();
    check(`BFCache restore (${label})`,
      rs.length === expectedRestores
        && (expectedRestores !== 1 || Object.keys(rs[0]).join() === "action")
        && (opts.title === "Just a moment..." ? p.inits() === 0 : p.inits() === 1)
        && (opts.initReply !== pageReply || p.appended.length > 0));
  }

  // Forged (untrusted) persisted pageshow must never send restoreFrameStyles (ANT-2026-LONTB79S)
  const forged = await openRestore();
  forged.pageshow(true);
  await settle();
  check("forged untrusted pageshow does not trigger BFCache restore", forged.restores().length === 0);

  // Failed restore retries once and stops after success
  const retried = await openRestore({
    restoreReply: (msgs) => msgs.filter((m) => m?.action === "wblock:restoreFrameStyles").length === 1
      ? { state: "error", error: "native unavailable" }
      : { restored: true },
  });
  retried.trustedPageshow(true);
  await settle();
  await retried.timers.advance(1000);
  check("BFCache failed restore retries after delay and stops on success", retried.restores().length === 2);

  // Overlapping pageshows coalesce
  const overlap = await openRestore({
    restoreReply: (_m, timers) => new Promise((r) => timers.setTimeout(() => r({ restored: true }), 50)),
  });
  overlap.trustedPageshow(true); overlap.trustedPageshow(true);
  await settle();
  await overlap.timers.advance(150);
  check("overlapping persisted pageshows send one restore request", overlap.restores().length === 1);

  // Non-error state not retried; persistent errors bounded at 5 total attempts (1 + 4 retries)
  const skipped = await openRestore({ restoreReply: () => ({ restored: false, state: "skipped" }) });
  skipped.trustedPageshow(true);
  await settle();
  await skipped.timers.advance(1000);
  const bounded = await openRestore({ restoreReply: () => ({ restored: false, state: "error", error: "native unavailable" }) });
  bounded.trustedPageshow(true);
  await settle();
  await bounded.timers.advance(15000);
  check("non-error restore is not retried; persistent errors cap at 4 retries (5 total)",
    skipped.restores().length === 1 && bounded.restores().length === 5);

  // HTTP subframes apply payload styles in-frame without requesting top-leaking insertCSS
  const subAttrs = new Map();
  const subFrame = makeContentHarness({
    source: contentSource, href: "https://platform.twitter.com/widgets/widget_iframe.html", topLevel: false, fakeTimers: true,
    sendMessage: (m) => (m?.type === "InitContentScript"
      ? { type: "InitContentScript", disabled: false, paused: false, payload: { css: [".ad_banner"], styles: [], procedural: [], scriptlets: [] } }
      : {}),
  });
  subFrame.document.querySelectorAll = (sel) => (sel === ".ad_banner" ? [{ setAttribute: (k, v) => subAttrs.set(k, v) }] : []);
  await settle();
  for (const fn of subFrame.winListeners.get("pageshow") || []) fn({ persisted: true, isTrusted: true });
  await settle();
  check("HTTP subframe applies payload CSS in-frame and never sends restoreFrameStyles",
    subFrame.styles().length === 1
      && subFrame.styles()[0].textContent.includes('data-wblock-r-0="1"')
      && subAttrs.get("data-wblock-r-0") === "1"
      && !subFrame.messages.some((m) => m?.action === "wblock:restoreFrameStyles"));
}

// 7. set-cookie & set-cookie-reload scriptlets + cosmetic.rs SAFE_COOKIE_VALUES sync (#1169)
{
  const runScriptlet = (src, name, calls) => {
    const jar = new Map();
    let reloads = 0;
    const ctx = vm.createContext({
      document: {
        baseURI: "https://duckduckgo.com/",
        location: { hostname: "duckduckgo.com", href: "https://duckduckgo.com/" },
        get cookie() { return [...jar.entries()].map(([k, v]) => `${k}=${v}`).join("; "); },
        set cookie(hdr) { const f = String(hdr).split(";")[0]; const eq = f.indexOf("="); if (eq !== -1) jar.set(f.slice(0, eq).trim(), f.slice(eq + 1).trim()); },
      },
      window: { location: { hostname: "duckduckgo.com", href: "https://duckduckgo.com/", reload() { reloads += 1; } } },
      URL, Request, XMLHttpRequest: class { open() {} send() {} }, EventTarget, console,
      fetch: () => Promise.reject(new Error("unused")),
      __wbeScriptletCalls: { [name]: calls },
    });
    ctx.globalThis = ctx;
    vm.runInContext(src, ctx);
    return { jar, reloads };
  };

  const setCookieSrc = readRepo("wBlock Scripts (iOS)", "Resources", "scriptlets", "set-cookie.js");
  const setCookieReloadSrc = readRepo("wBlock Scripts (iOS)", "Resources", "scriptlets", "set-cookie-reload.js");
  const validPairs = [["bg", "-1"], ["min", "-32767"], ["max", "32767"], ["zero", "0"], ["quoted", '"-1"'], ["word", "Accept"], ["nopath", "-1", "none"], ["rootpath", "-1", "/"]];
  const { jar: okJar } = runScriptlet(setCookieSrc, "set-cookie", validPairs);
  const { jar: badJar } = runScriptlet(setCookieSrc, "set-cookie", [["under", "-32768"], ["over", "32768"], ["plus", "+1"], ["badword", "not_allowed"], ["emptyval", ""], ["", "-1"], ["badpath", "-1", "/search"]]);
  const { jar: relJar, reloads } = runScriptlet(setCookieReloadSrc, "set-cookie-reload", [["bg", "-1"]]);
  check("set-cookie & set-cookie-reload accept safe negative/boundary values and reject invalid ones (#1169)",
    validPairs.every(([k, v]) => okJar.get(k) === v) && badJar.size === 0 && relJar.get("bg") === "-1" && reloads === 1);

  const resources = JSON.parse(readRepo("Packages", "wblock-engine", "resources", "resources.json"));
  const safeFn = resources.find((r) => r.name === "get-safe-cookie-values.fn");
  assert.ok(safeFn, "missing get-safe-cookie-values.fn in resources.json");
  const uboValues = Array.from(vm.runInNewContext(`${Buffer.from(safeFn.content, "base64").toString("utf8")}; getSafeCookieValuesFn();`));
  const cosmeticRs = readRepo("Packages", "wblock-engine", "crates", "wbe", "src", "parse", "cosmetic.rs");
  const block = /const SAFE_COOKIE_VALUES: &\[&str\] = &\[([\s\S]*?)\];/.exec(cosmeticRs);
  assert.ok(block, "missing SAFE_COOKIE_VALUES in cosmetic.rs");
  assert.deepEqual([...block[1].matchAll(/"([^"]+)"/g)].map((m) => m[1]), uboValues, "SAFE_COOKIE_VALUES drifted");
  check("cosmetic.rs SAFE_COOKIE_VALUES matches uBO get-safe-cookie-values.fn", true);
}

// 8. Filter subscription link click interception (content.js) & macOS/iOS handoff (background.js)
{
  class LinkEl {
    constructor(href) { this.href = href; }
    closest(sel) { return sel === "a[href]" && this.href ? this : null; }
    getAttribute(name) { return name === "href" ? this.href : null; }
  }
  const makeSubPage = (reply) => {
    const h = makeContentHarness({
      source: contentSource, href: "https://github.com/example/lists", title: "Lists", ElementClass: LinkEl,
      sendMessage: (m) => (m?.type === "InitContentScript" ? { type: "InitContentScript", disabled: false, paused: false } : reply),
    });
    const click = (href, overrides = {}) => {
      let prevented = false, stopped = false;
      const ev = { isTrusted: true, button: 0, metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, defaultPrevented: false, target: new LinkEl(href), preventDefault() { prevented = true; }, stopPropagation() { stopped = true; }, ...overrides };
      for (const fn of h.docListeners.get("click") || []) fn(ev);
      return { prevented, stopped };
    };
    return { h, click };
  };

  const { h, click } = makeSubPage({ ok: true, openedBy: "native" });
  for (const [label, href, expLoc, expTitle] of [
    ["abp:subscribe", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fabp.txt&title=ABP%20List", "https://example.com/abp.txt", "ABP List"],
    ["ubo:subscribe", "ubo:subscribe?location=https%3A%2F%2Fexample.com%2Fubo.txt&amp;title=uBO+List", "https://example.com/ubo.txt", "uBO List"],
    ["adguard:subscribe", "adguard:subscribe?location=https%3A%2F%2Fexample.com%2Fag.txt&title=AdGuard", "https://example.com/ag.txt", "AdGuard"],
    ["subscribe.adblockplus.org", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fgh.txt&title=GitHub%20List", "https://example.com/gh.txt", "GitHub List"],
    ["wblockapp://subscribe url alias", "wblockapp://subscribe?url=https%3A%2F%2Fexample.com%2Fwb.txt", "https://example.com/wb.txt", ""],
  ]) {
    const before = h.messages.length;
    const res = click(href);
    await settle();
    const sent = h.messages.slice(before).find((m) => m?.action === "wblock:openFilterSubscription");
    check(`content.js intercepts ${label}`, res.prevented && res.stopped && sent?.location === expLoc && sent?.title === expTitle);
  }
  for (const [label, href, overrides] of [
    ["untrusted", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fa.txt", { isTrusted: false }],
    ["right click", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fa.txt", { button: 2 }],
    ["meta-click", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fa.txt", { metaKey: true }],
    ["adguard non-subscribe", "adguard://activate?location=https%3A%2F%2Fexample.com%2Fa.txt", {}],
    ["javascript location", "abp:subscribe?location=javascript%3Aalert(1)", {}],
    ["userscript location", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fbad.user.js", {}],
    ["ordinary link", "https://github.com/0xCUB3/wBlock", {}],
  ]) {
    const before = h.messages.length;
    const res = click(href, overrides);
    await settle();
    check(`content.js ignores ${label}`, !res.prevented && !h.messages.slice(before).some((m) => m?.action === "wblock:openFilterSubscription"));
  }
  const rl = makeSubPage({ ok: false, error: "Rate limited" });
  rl.click("abp:subscribe?location=https%3A%2F%2Fexample.com%2Frl.txt&title=RL"); await settle();
  const fb = makeSubPage({ ok: false, error: "Unavailable" });
  fb.click("abp:subscribe?location=https%3A%2F%2Fexample.com%2Ffb.txt&title=Fallback"); await settle();
  check("content.js skips fallback on success/rate-limit and falls back to wblockapp://subscribe on failure",
    h.location.href === "https://github.com/example/lists"
      && rl.h.location.href === "https://github.com/example/lists"
      && fb.h.location.href === "wblockapp://subscribe?location=https%3A%2F%2Fexample.com%2Ffb.txt&title=Fallback");

  const bgMac = makeBackgroundHarness({ source: backgroundSource, fakeTimers: true, nativeHandler: (m) => (m?.action === "openApp" ? { ok: true } : undefined) });
  const s7 = { tab: { id: 7 }, frameId: 0, url: "https://github.com/0xCUB3/wBlock" };
  const openSub = (bg, location, title, sender = s7) => bg.onMessage({ action: "wblock:openFilterSubscription", location, title }, sender);
  const macRes = await openSub(bgMac, "https://example.com/list.txt", "List");
  const limited = await openSub(bgMac, "https://example.com/list2.txt", "List 2");
  await bgMac.timers.advance(1500);
  const badSender = await openSub(bgMac, "https://example.com/list2.txt", "L", { frameId: 0, url: "safari-web-extension://test/page.html" });
  const badUrl = await openSub(bgMac, "https://example.com/evil.user.js", "E");
  const nested = await openSub(bgMac, "https://subscribe.adblockplus.org/?location=https://example.com/a.txt", "N");
  const bgIos = makeBackgroundHarness({ source: backgroundSource, nativeHandler: (m) => (m?.action === "openApp" ? { ok: false, error: "Unavailable" } : undefined) });
  const iosRes = await openSub(bgIos, "https://example.com/ios.txt?x=1&y=2", "iOS List", { tab: { id: 42 }, frameId: 0, url: "https://filterlists.com/" });
  check("background.js handles macOS native openApp, rate limiting, security rejections, and iOS tabs.update fallback",
    macRes?.ok === true && macRes.openedBy === "native" && bgMac.tabUpdates.length === 0
      && bgMac.nativeMessages.some((m) => m?.action === "openApp" && m.destination === "subscribe" && m.location === "https://example.com/list.txt" && m.title === "List")
      && limited?.ok === false && limited.error === "Rate limited" && badSender?.ok === false && badUrl?.ok === false && nested?.ok === false
      && iosRes?.ok === true && iosRes.openedBy === "tab" && bgIos.tabUpdates.length === 1 && bgIos.tabUpdates[0].tabId === 42
      && bgIos.tabUpdates[0].props.url === "wblockapp://subscribe?location=https%3A%2F%2Fexample.com%2Fios.txt%3Fx%3D1%26y%3D2&title=iOS+List");
}

suite.finish();
