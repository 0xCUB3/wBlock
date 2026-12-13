// Tests for background.js config cache, retention, frame-style insertion,
// scriptlet/procedural/GM-XHR/userscript relays, and popup relay auth.
//
// Run: node scripts/test_background_config_cache.mjs

import assert from "node:assert/strict";
import vm from "node:vm";
import { readFileSync } from "node:fs";
import {
  BACKGROUND_FILES,
  createSuite,
  deferred,
  makeBackgroundHarness,
  readRepo,
  settle,
  sleep,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("background config cache, retention, and frame-style checks");
const { check } = suite;

const canonicalSource = readRepo("extension-src", "background.js");
const bundleSource = readRepo("wBlock Scripts (iOS)", "Resources", "background.js");

const CACHE_KEY = "wblockConfigCacheV2";
const WARMUP_URL = "https://warmup.wblock.invalid/";
const makeConfig = (css, engineTimestamp, procedural = [], scriptlets = [], extra = {}) => ({
  css, procedural, scriptlets, engineTimestamp, ...extra,
});
const topFrameSender = (url) => ({ url, frameId: 0, tab: { id: 7, url } });
const frameSender = (url, topUrl, frameId = 1) => ({ url, frameId, tab: { id: 7, url: topUrl } });
const loadBg = (opts = {}) => makeBackgroundHarness({ source: bundleSource, tabs: [{ id: 7 }], ...opts });

// 1. Native userscript relays use authenticated frame/site metadata, never content-supplied fields.
{
  const actions = [
    "getUserScripts", "validateUserScriptExecutions", "getUserScriptContentChunk",
    "getUserScriptResourceChunk", "setUserScriptStorageValue", "deleteUserScriptStorageValue",
  ];
  const actualURL = "https://actual.example/frame";
  for (const action of actions) {
    const state = loadBg({ nativeHandler: async () => ({ ok: true, userScripts: [] }) });
    await state.onMessage({
      action, scriptId: "selected", url: "https://forged.example/", pageURL: "https://forged.example/",
      isTopFrame: true, key: "key", rawValue: "true", chunkIndex: 0, chunkSize: 100,
      payloadRevision: 0, resourceName: "resource",
      scripts: [{ scriptId: "selected", payloadRevision: 9, contentDigest: "abc", url: "https://forged.example/", isTopFrame: true }],
    }, frameSender(actualURL, "https://top.example/", 3));
    const forwarded = state.nativeMessages.find((m) => m.action === action);
    assert.ok(forwarded, `${action} reaches native with a verified frame`);
    assert.equal(forwarded.pageURL ?? forwarded.url, actualURL, `${action} ignores forged site`);
    assert.equal(forwarded.isTopFrame, false, `${action} ignores forged top-frame status`);
    if (action === "validateUserScriptExecutions") {
      assert.deepEqual(forwarded.scripts, [{ scriptId: "selected", payloadRevision: 9, contentDigest: "abc" }]);
    }
    for (const sender of [{}, { url: actualURL, tab: { id: 7 } }, { url: actualURL, frameId: -1, tab: { id: 7 } }, { url: "data:text/html,forged", frameId: 0, tab: { id: 7 } }]) {
      const before = state.nativeMessages.filter((m) => m.action === action).length;
      const result = await state.onMessage({ action, scriptId: "selected", url: actualURL }, sender);
      assert.equal(result.ok, false, `${action} rejects invalid frame authority`);
      assert.equal(state.nativeMessages.filter((m) => m.action === action).length, before);
    }
  }
  check("native userscript relays use authenticated frame/site metadata", true);
}

// 2. Combined startup, empty-startup URL-specific reuse, and disabled-site frame cache.
{
  const url = "https://frame.example/matched";
  const state = loadBg({
    nativeHandler: async (m) => ({
      payload: makeConfig([], 1, [], [], { disabled: false, paused: false }),
      userScripts: [{ id: "matched", content: m.payload?.url }],
    }),
  });
  await settle();
  const before = state.nativeMessages.length;
  const result = await state.onMessage(
    { type: "InitContentScript", includeUserScripts: true, url: "https://forged.example/", isTopFrame: true },
    frameSender(url, "https://top.example/"),
  );
  const calls = state.nativeMessages.slice(before).filter((m) => m.type === "InitContentScript");
  check("combined startup returns matched scripts via one verified native request",
    result.userScripts?.[0]?.content === url && calls.length === 1 && calls[0].url === url && calls[0].isTopFrame === false);

  let reads = 0;
  const emptyState = loadBg({
    nativeHandler: async (m) => {
      if (m.includeUserScripts) reads += 1;
      return { payload: makeConfig([], 1, [], [], { disabled: false, paused: false }), userScripts: [] };
    },
  });
  await settle();
  const init = (u) => emptyState.onMessage({ type: "InitContentScript", includeUserScripts: true }, frameSender(u, "https://top.example/"));
  await init("https://frame.example/one");
  await init("https://frame.example/one");
  check("empty startup shares one native reply for the same frame URL", reads === 1);
  await init("https://frame.example/two");
  check("startup never reuses another path matching result", reads === 2);
  emptyState.nativePortMessage({ action: "wblock:userscriptsChanged" });
  await init("https://frame.example/one");
  check("native settings invalidation expires empty startup replies", reads === 3);

  let disabledSite = "";
  const frameState = loadBg({
    nativeHandler: async (m) => m.action === "getBlockingState"
      ? { disabled: m.host === disabledSite, paused: false }
      : { payload: makeConfig(["#frame-ad"], 1, [], [], { disabled: false, paused: false }) },
  });
  await settle();
  const sender = frameSender("https://player.example/embed", "https://news.example/");
  await frameState.onMessage({ type: "InitContentScript" }, sender);
  disabledSite = "news.example";
  frameState.nativePortMessage({ action: "wblock:siteDisabledChanged" });
  const cssBefore = frameState.cssInserted.length;
  const disabledResult = await frameState.onMessage({ type: "InitContentScript" }, sender);
  check("cached frame config follows its tab's site state", disabledResult.disabled === true && frameState.cssInserted.length === cssBefore);
}

// 3. Persistent cache: cold-start hydration while native hangs, engine invalidation, re-persist, clearCache, first-run miss.
{
  const pageUrl = "https://example.com/";
  const cold = loadBg({
    storage: { [CACHE_KEY]: { schemaVersion: 2, engineTimestamp: 111, entries: [[`${pageUrl}#`, makeConfig(["#ad-banner"], 111)]] } },
    nativeHandler: (m) => {
      if (m?.action === "getBlockingState") return { disabled: false, paused: false };
      if (m?.payload?.url === WARMUP_URL) return { payload: makeConfig([], 111) };
      return new Promise(() => {});
    },
  });
  await settle();
  check("warm-up lookup is sent to native host at startup", cold.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));
  let resolved = false;
  await Promise.race([
    cold.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)).then(() => { resolved = true; }),
    sleep(200),
  ]);
  check("hydrated cache answers while native host hangs and applies CSS",
    resolved && cold.cssInserted.some((i) => String(i.css).includes("#ad-banner")));

  const invalidated = loadBg({
    fakeTimers: true,
    storage: { [CACHE_KEY]: { schemaVersion: 2, engineTimestamp: 111, entries: [[`${pageUrl}#`, makeConfig(["#stale"], 111)]] } },
    nativeHandler: (m) => {
      if (m?.action === "getBlockingState") return { disabled: false, paused: false };
      return { payload: makeConfig(m?.payload?.url === pageUrl ? ["#fresh"] : [], 222) };
    },
  });
  await settle();
  await invalidated.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("engine update invalidates persisted entries and applies fresh CSS only",
    invalidated.nativeMessages.some((m) => m?.payload?.url === pageUrl)
      && invalidated.cssInserted.some((i) => String(i.css).includes("#fresh"))
      && !invalidated.cssInserted.some((i) => String(i.css).includes("#stale")));
  await invalidated.timers.advance(1200);
  const persisted = invalidated.storage[CACHE_KEY];
  check("cache re-persists with new engineTimestamp, without warm-up key, within entry cap",
    persisted?.engineTimestamp === 222
      && persisted.entries.some(([k]) => k === `${pageUrl}#`)
      && !persisted.entries.some(([k]) => k.startsWith(WARMUP_URL))
      && persisted.entries.length <= 40);
  const cleared = await invalidated.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  check("clearCache acknowledges and removes persisted cache", cleared?.ok === true && !Object.hasOwn(invalidated.storage, CACHE_KEY));

  const firstRunUrl = "https://example.org/";
  const firstRun = loadBg({
    nativeHandler: (m) => ({ payload: makeConfig(m?.payload?.url === firstRunUrl ? ["#first-run"] : [], 5) }),
  });
  await settle();
  await firstRun.onMessage({ type: "InitContentScript" }, topFrameSender(firstRunUrl));
  check("first run miss applies native config in a single native request",
    firstRun.cssInserted.some((i) => String(i.css).includes("#first-run"))
      && firstRun.nativeMessages.filter((m) => m?.payload?.url === firstRunUrl).length === 1
      && !firstRun.nativeMessages.some((m) => m?.action === "getBlockingState"));

  const skipWarmupOnInit = loadBg({
    nativeHandler: (m) => ({ payload: makeConfig([], m?.payload?.url === WARMUP_URL ? 1 : 9) }),
  });
  await skipWarmupOnInit.onMessage({ type: "InitContentScript" }, topFrameSender("https://early-init.example/"));
  await settle();
  check("warm-up lookup is skipped when InitContentScript starts first",
    !skipWarmupOnInit.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));

  const skipWarmupOnNav = loadBg({
    nativeHandler: (m) => ({ payload: makeConfig([], m?.payload?.url === WARMUP_URL ? 1 : 9) }),
  });
  skipWarmupOnNav.events.onTabUpdated.emit(7, { url: "https://early-nav.example/" }, { id: 7, url: "https://early-nav.example/" });
  await settle();
  check("warm-up lookup is skipped when tabs.onUpdated navigation starts first",
    !skipWarmupOnNav.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));
}

// 4. Coalescing, detached refresh error safety, and normalized site-disabled coalescing.
{
  const pageUrl = "https://coalesce.example/";
  let cfgRequests = 0;
  const hold = deferred();
  const state = loadBg({
    nativeHandler: async (m) => {
      if (m?.payload?.url === pageUrl) { cfgRequests += 1; await hold.promise; return { payload: makeConfig(["#coalesced"], 7) }; }
      return { payload: makeConfig([], 7) };
    },
  });
  await settle();
  const both = Promise.all([
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
  ]);
  await settle();
  hold.resolve();
  await both;
  check("concurrent configuration misses share one native request", cfgRequests === 1);

  const unhandled = [];
  const onUnhandled = (reason) => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandled);
  const refresh = loadBg({
    storage: { [CACHE_KEY]: { schemaVersion: 2, engineTimestamp: 8, entries: [[`${pageUrl}#`, makeConfig(["#cached"], 8)]] } },
    nativeHandler: async (m) => {
      if (m?.action === "getBlockingState") return { disabled: false, paused: false };
      if (m?.payload?.url === pageUrl) throw new Error("refresh failed");
      return { payload: makeConfig([], 8) };
    },
  });
  await settle();
  await refresh.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  await settle();
  process.removeListener("unhandledRejection", onUnhandled);
  check("failed background configuration refresh is safely consumed", unhandled.length === 0);

  let disabledRequests = 0;
  const holdDisabled = deferred();
  const disabledState = loadBg({
    nativeHandler: async (m) => {
      if (m?.action === "getSiteDisabledState") { disabledRequests += 1; await holdDisabled.promise; return { disabled: true }; }
      return { payload: makeConfig([], 9) };
    },
  });
  const reqs = Promise.all([
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: " Example.COM " }, topFrameSender(pageUrl)),
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, topFrameSender(pageUrl)),
  ]);
  await settle();
  holdDisabled.resolve();
  const responses = await reqs;
  const sent = disabledState.nativeMessages.find((m) => m?.action === "getSiteDisabledState");
  check("concurrent site-disabled requests normalize host and coalesce",
    disabledRequests === 1 && sent?.host === "example.com" && responses.every((r) => r?.disabled === true));
}

// 5. clearCache races drop pending config and site-disabled lookups.
{
  const pageUrl = "https://clear-race.example/";
  let cfgReqs = 0;
  const stale = deferred();
  const fresh = deferred();
  const state = loadBg({
    nativeHandler: (m) => {
      if (m?.payload?.url === pageUrl) return ++cfgReqs === 1 ? stale.promise : fresh.promise;
      return { payload: makeConfig([], 1) };
    },
  });
  await settle();
  const staleLookup = state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  await settle();
  const clearLookup = state.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  await settle();
  stale.resolve({ payload: makeConfig(["#stale"], 11) });
  await Promise.all([staleLookup, clearLookup]);
  let postResolved = false;
  const postLookup = state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)).then(() => { postResolved = true; });
  await settle();
  check("post-clear lookup starts a fresh native request instead of reusing stale completion", !postResolved && cfgReqs === 2);
  fresh.resolve({ payload: makeConfig(["#fresh"], 22) });
  await postLookup;
  check("post-clear lookup applies fresh configuration", state.cssInserted.some((i) => String(i.css).includes("#fresh")));

  let siteReqs = 0;
  const staleSite = deferred();
  const siteState = loadBg({
    nativeHandler: (m) => {
      if (m?.action === "getSiteDisabledState") return ++siteReqs === 1 ? staleSite.promise : { disabled: false };
      return { payload: makeConfig([], 1) };
    },
  });
  await settle();
  const staleSiteReq = siteState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, topFrameSender("https://site-race.example/"));
  await settle();
  const clearSiteReq = siteState.onMessage({ action: "wblock:clearCache" }, topFrameSender("https://site-race.example/"));
  await settle();
  let postSiteResolved = false;
  const postSiteReq = siteState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, topFrameSender("https://site-race.example/"));
  postSiteReq.then(() => { postSiteResolved = true; });
  await settle();
  check("post-toggle site lookup does not wait for pre-toggle work", postSiteResolved);
  staleSite.resolve({ disabled: true });
  const [r1, r2] = await Promise.all([staleSiteReq, postSiteReq]);
  await clearSiteReq;
  check("post-toggle site lookup starts fresh request and returns current state", siteReqs === 2 && r1.disabled === true && r2.disabled === false);
}

// 6. executeScript skip vs error logging, ordering, retry without replay, AdGuard JS, procedural, blank vs HTTP frames.
{
  const runInj = async (executeScript) => {
    const state = loadBg({
      nativeHandler: () => ({ payload: makeConfig([], 9, [], [["set-constant", "probe", "1"]]) }),
      executeScript,
    });
    const errors = [];
    const origErr = console.error;
    let rejected = false;
    let response;
    console.error = (...args) => errors.push(args);
    try { response = await state.onMessage({ type: "InitContentScript" }, topFrameSender("https://injection.example/")); }
    catch { rejected = true; }
    finally { console.error = origErr; }
    return { errors, rejected, response };
  };

  for (const [label, impl, expectLog] of [
    ["empty result", async () => [], null],
    ["permission error throw", async () => { throw new Error("The extension does not have permission to access this page"); }, null],
    ["tab not found throw", async () => { throw new Error("Invalid call to scripting.executeScript(). Tab not found."); }, null],
    ["permission result error", async () => [{ error: "The extension does not have permission to access this page" }], null],
    ["tab not found result error", async () => [{ error: "Invalid call to scripting.executeScript(). Tab not found." }], null],
    ["unexpected rejection", async () => { throw new Error("Unexpected script injection failure"); }, "Unexpected script injection failure"],
    ["unexpected result error", async () => [{ error: "Unexpected script injection result" }], "Unexpected script injection result"],
  ]) {
    const out = await runInj(impl);
    if (expectLog) {
      check(`executeScript ${label} logs Safari error summary`,
        !out.rejected && out.errors.some((a) => a.length === 1 && a[0].includes("Failed to execute script in target") && a[0].includes(expectLog)));
    } else {
      check(`executeScript ${label} skips silently and keeps scriptlets pending`,
        !out.rejected && out.errors.length === 0 && out.response?.payload?.scriptlets.length === 1);
    }
  }

  const scriptlets = [["set-constant", "probe", "1"], ["prevent-fetch", "adsbygoogle"]];
  const page = vm.createContext({});
  const installed = [];
  let firstDone = false;
  let ordered;
  let unavailable = true;
  const retryState = loadBg({
    nativeHandler: () => ({ payload: makeConfig([], 19, [], scriptlets) }),
    executeScript: async (inj) => {
      if (inj.func) vm.runInContext(`(${inj.func})(...${JSON.stringify(inj.args)})`, page);
      if (inj.files?.includes("scriptlets/set-constant.js")) { await sleep(5); firstDone = true; }
      if (inj.files?.includes("scriptlets/prevent-fetch.js")) ordered ??= firstDone;
      if (unavailable && inj.files?.includes("scriptlets/prevent-fetch.js")) return [{ error: "Script execution target not found" }];
      for (const f of inj.files || []) {
        const name = f.slice("scriptlets/".length, -3);
        for (const args of page.__wbeScriptletCalls?.[name] || []) installed.push([name, ...args]);
        delete page.__wbeScriptletCalls?.[name];
      }
      return [{}];
    },
  });
  const sender = topFrameSender("https://injection.example/");
  const initResp = await retryState.onMessage({ type: "InitContentScript" }, sender);
  check("scriptlet files retain order and hand back only failed scriptlets",
    ordered === true && JSON.stringify(initResp?.payload?.scriptlets) === JSON.stringify([scriptlets[1]]));
  const failed = await retryState.onMessage({ action: "wblock:injectScriptlets", scriptlets: [scriptlets[1]] }, sender);
  check("failed scriptlet retry is not acknowledged", failed?.injected === false && JSON.stringify(failed.failedScriptlets) === JSON.stringify([scriptlets[1]]));
  unavailable = false;
  const recovered = await retryState.onMessage({ action: "wblock:injectScriptlets", scriptlets: [scriptlets[1]] }, sender);
  check("scriptlet retry recovers without replaying successful files",
    recovered?.injected === true && JSON.stringify(installed) === JSON.stringify(scriptlets));

  const adgCalls = [["adg:js", "window.first = true"], ["adg:js", "window.second = true"]];
  const adgState = loadBg({ executeScript: async (inj) => (inj.args?.[0] === adgCalls[1][1] ? [] : [{}]) });
  const adgResp = await adgState.onMessage({ action: "wblock:injectScriptlets", scriptlets: adgCalls }, sender);
  check("AdGuard JS calls report only failed injections", adgResp?.injected === false && JSON.stringify(adgResp.failedScriptlets) === JSON.stringify([adgCalls[1]]));

  const procRules = ['{"selector":[{"type":"css-selector","arg":"div"},{"type":"has-text","arg":"Ad"}]}'];
  let loadedProc = false;
  let appliedProc = null;
  const procState = loadBg({
    executeScript: async (inj) => {
      if (inj.files?.includes("procedural.js")) { loadedProc = true; return [{ result: null }]; }
      if (typeof inj.func === "function") {
        if (!loadedProc) return [{ result: false }];
        appliedProc = inj.args?.[0] ?? null;
        return [{ result: true }];
      }
      return [{}];
    },
  });
  const noTab = await procState.onMessage({ action: "wblock:injectProcedural", procedural: procRules }, { url: "https://artnet.example/", frameId: 0 });
  const okProc = await procState.onMessage({ action: "wblock:injectProcedural", procedural: procRules }, topFrameSender("https://artnet.example/"));
  check("wblock:injectProcedural rejects missing tabId and loads+applies otherwise",
    noTab?.injected === false && okProc?.injected === true && loadedProc && JSON.stringify(appliedProc) === JSON.stringify(procRules));

  const pageUrl = "https://example.com/";
  const blankScriptlets = [["set-constant", "blankProbe", "1"], ["set-constant", "other", "2"], ["abort-on-property-read", "x"]];
  const blankState = loadBg({
    nativeHandler: (m) => m?.payload?.url === pageUrl
      ? { payload: makeConfig(["#blank-probe"], 17, ['{"selector":[{"type":"css","arg":"div"}]}'], blankScriptlets) }
      : undefined,
  });
  for (const frameUrl of ["about:blank", "about:srcdoc", "data:text/html,<p>data</p>", "blob:https://example.com/00000000-0000-0000-0000-000000000000"]) {
    const r = await blankState.onMessage({ type: "InitContentScript" }, frameSender(frameUrl, pageUrl));
    check(`${frameUrl} routes through content fallback intact`,
      !!r?.payload && blankState.executed.length === 0 && blankState.cssInserted.length === 0
        && JSON.stringify(r.payload.scriptlets) === JSON.stringify(blankScriptlets)
        && r.payload.css[0] === "#blank-probe" && r.payload.procedural.length === 1);
  }

  const httpState = loadBg({
    nativeHandler: () => ({ payload: makeConfig(["#http-probe"], 18, ['{"selector":[{"type":"css","arg":"div"}]}'], blankScriptlets) }),
  });
  const httpResp = await httpState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  const mainFileExecs = httpState.executed.filter((i) => i.world === "MAIN" && i.files);
  check("HTTP frame injects CSS, batches MAIN scriptlets into one call, and runs ISOLATED procedural",
    !httpResp?.payload
      && httpState.cssInserted.some((i) => i.css.split("\n").includes("#http-probe { display: none !important; }"))
      && httpState.executed.some((i) => i.world === "MAIN" && typeof i.func === "function" && i.args[0] === blankScriptlets)
      && mainFileExecs.length === 1
      && JSON.stringify(mainFileExecs[0].files) === JSON.stringify(["scriptlets/set-constant.js", "scriptlets/abort-on-property-read.js"])
      && httpState.executed.some((i) => i.files?.[0] === "procedural.js" && (i.world === undefined || i.world === "ISOLATED"))
      && httpState.executed.some((i) => typeof i.func === "function" && i.args?.[0]?.[0] === '{"selector":[{"type":"css","arg":"div"}]}'));

  let topPathLookups = 0;
  const topHostState = loadBg({
    nativeHandler: (m) => {
      if (m.type === "InitContentScript") topPathLookups += 1;
      return { payload: makeConfig([], 20, [], [["set-constant", "embedProbe", "1"]]) };
    },
  });
  await settle();
  topPathLookups = 0;
  await topHostState.onMessage({ type: "InitContentScript", includeUserScripts: false }, frameSender("https://www.youtube.com/embed/abc?autoplay=1", "https://www.reddit.com/r/videos/comments/post1/"));
  await topHostState.onMessage({ type: "InitContentScript", includeUserScripts: false }, frameSender("https://www.youtube.com/embed/abc?autoplay=1", "https://www.reddit.com/r/videos/comments/post2/"));
  check("subframe cache key shares top-frame host across different top-page paths", topPathLookups === 1);

  const propRule = '{"selector":[{"type":"css-selector","arg":"img"},{"type":"matches-property","arg":"ad=true"}]}';
  const propState = loadBg({ nativeHandler: () => ({ payload: makeConfig([], 19, [propRule]) }) });
  await propState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("matches-property procedural filters run only in MAIN world",
    propState.executed.some((i) => i.world === "MAIN" && i.args?.[0]?.[0] === propRule)
      && !propState.executed.some((i) => i.world !== "MAIN" && i.args?.[0]?.[0] === propRule));

  const loadedProcState = loadBg({
    nativeHandler: () => ({ payload: makeConfig([], 19, ['{"selector":[{"type":"css","arg":"div"}]}']) }),
    executeScript: async (inj) => [{ result: typeof inj.func === "function" ? true : undefined }],
  });
  await loadedProcState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("already-loaded procedural.js applies in one call without reinjection",
    !loadedProcState.executed.some((i) => i.files?.[0] === "procedural.js")
      && loadedProcState.executed.filter((i) => i.args?.[0]?.[0] === '{"selector":[{"type":"css","arg":"div"}]}').length === 1);
}

// 7. Disabled/paused misses stay uncached; native error returns error and never caches.
{
  for (const [label, inertState, activeCSS] of [
    ["disabled", { disabled: true, paused: false }, "#re-enabled"],
    ["paused", { disabled: false, paused: true }, "#resumed"],
  ]) {
    const pageUrl = `https://${label}-miss.example/`;
    let cur = inertState;
    const state = loadBg({
      fakeTimers: true,
      nativeHandler: (m) => m?.payload?.url === pageUrl
        ? { payload: makeConfig(cur.disabled || cur.paused ? ["#must-not-run"] : [activeCSS], 23, [], "", cur) }
        : { payload: makeConfig([], 23) },
    });
    const inertResp = await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
    await state.timers.advance(1100);
    check(`${label} miss returns inert state without applying or persisting`,
      inertResp?.disabled === inertState.disabled && inertResp?.paused === inertState.paused
        && state.cssInserted.length === 0
        && !state.storage[CACHE_KEY]?.entries?.some(([k]) => k === `${pageUrl}#`));
    cur = { disabled: false, paused: false };
    await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
    await state.timers.advance(1100);
    check(`${label} recovery fetches and persists active config`,
      state.cssInserted.some((i) => String(i.css).includes(activeCSS))
        && state.storage[CACHE_KEY]?.entries?.some(([, c]) => c.css.some((s) => String(s).includes(activeCSS))));
  }

  const errUrl = "https://native-error.example/";
  const errState = loadBg({
    fakeTimers: true,
    nativeHandler: (m) => m?.payload?.url === errUrl
      ? { payload: m.payload, state: "error", error: "native configuration failed" }
      : { payload: makeConfig([], 25) },
  });
  const errResp = await errState.onMessage({ type: "InitContentScript" }, topFrameSender(errUrl));
  await errState.timers.advance(1100);
  check("native config failure returns error state and never persists",
    errResp?.state === "error" && String(errResp.error).includes("native configuration failed")
      && !errState.storage[CACHE_KEY]?.entries?.some(([k]) => k === `${errUrl}#`));
}

// 8. Negative matching cache hints, noframes shortcut, cache state transitions, slow state lookup, monotonic timestamp.
{
  const state = loadBg({
    nativeHandler: async (m) => {
      if (m.action !== "getUserScripts") return undefined;
      if (m.url.includes("body.example")) return { userScripts: [{ id: "body", payloadCacheToken: "v1", content: "body" }] };
      if (m.url.includes("top-only.example")) return { userScripts: [{ id: "top", noframes: true }], emptySubframes: true };
      return { userScripts: [] };
    },
  });
  await settle();
  const req = { action: "getUserScripts", includeContent: true };
  await state.onMessage(req, topFrameSender("https://empty.example/"));
  await state.onMessage(req, topFrameSender("https://body.example/"));
  await state.onMessage(req, topFrameSender("https://empty.example/"));
  check("body cache changes do not invalidate empty frame match",
    state.nativeMessages.filter((m) => m.action === "getUserScripts" && m.url === "https://empty.example/").length === 1);
  await state.onMessage(req, topFrameSender("https://top-only.example/"));
  await state.onMessage(req, { ...topFrameSender("https://top-only.example/"), frameId: 2 });
  check("native noframes result skips same-URL subframe lookup",
    state.nativeMessages.filter((m) => m.action === "getUserScripts" && m.url === "https://top-only.example/").length === 1);
  state.nativePortMessage({ action: "wblock:userscriptsChanged" });
  await state.onMessage(req, { ...topFrameSender("https://top-only.example/"), frameId: 3 });
  check("configuration invalidation ends noframes shortcut",
    state.nativeMessages.filter((m) => m.action === "getUserScripts" && m.url === "https://top-only.example/").length === 2);

  // Cache state transitions via popup + fresh window skip
  const pageUrl = "https://cache-state.example/";
  let stateVal = { disabled: false, paused: false };
  let blockingStateReqs = 0;
  const st = loadBg({
    nativeHandler: (m) => {
      if (m?.action === "getBlockingState") { blockingStateReqs += 1; return { ...stateVal }; }
      if (m?.payload?.url === WARMUP_URL) return { payload: makeConfig([], 31) };
      return { payload: makeConfig(["#cached-state"], 31, [], "", { disabled: false, paused: false }) };
    },
  });
  await settle();
  await st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  const nativeBefore = st.nativeMessages.length;
  const bsBefore = blockingStateReqs;
  await Promise.all([
    st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
  ]);
  check("freshly validated cache hits skip every native lookup",
    blockingStateReqs === bsBefore && st.nativeMessages.length === nativeBefore);
  const change = async (val) => {
    stateVal = val;
    await st.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "setSiteDisabledState", host: "cache-state.example", disabled: val.disabled } }, { origin: "null" });
  };
  const css0 = st.cssInserted.length;
  await change({ disabled: false, paused: true });
  await st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("enabled-to-paused cache transition suppresses cached rules", st.cssInserted.length === css0);
  await change({ disabled: false, paused: false });
  await st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("paused-to-enabled cache transition reapplies rules", st.cssInserted.length === css0 + 1);
  await change({ disabled: true, paused: false });
  await st.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("enabled-to-site-disabled cache transition suppresses cached rules", st.cssInserted.length === css0 + 1);

  // Slow cold-start state lookup (#893) via fakeTimers
  const slowState = loadBg({
    fakeTimers: true,
    nativeHandler: (m) => {
      if (m?.action === "getBlockingState") {
        return new Promise((r) => slowState.timers.setTimeout(() => r({ disabled: false, paused: false }), 1500));
      }
      return { payload: makeConfig(["#slow-state"], 32, [], "", { disabled: false, paused: false }) };
    },
  });
  await settle();
  await slowState.onMessage({ type: "InitContentScript" }, topFrameSender("https://slow-state.example/"));
  const slowRespPromise = slowState.onMessage({ type: "InitContentScript" }, topFrameSender("https://slow-state.example/"));
  await slowState.timers.advance(1600);
  const slowResp = await slowRespPromise;
  check("slow cached state lookup does not error (#893)", slowResp && slowResp.state !== "error");

  // Overlapping state change & inert answer ending fresh window
  let pausedFlag = false;
  const slowRace = deferred();
  const raceSt = loadBg({
    nativeHandler: (m) => {
      if (m?.action === "getBlockingState") return { disabled: false, paused: pausedFlag };
      if (m?.action === "setSiteDisabledState") return { ok: true };
      if (m?.payload?.url === "https://race.example/slow") return slowRace.promise;
      return { payload: makeConfig(["#race"], 40, [], "", { disabled: false, paused: pausedFlag }) };
    },
  });
  await settle();
  const slowSender = topFrameSender("https://race.example/slow");
  const pending = raceSt.onMessage({ type: "InitContentScript" }, slowSender);
  await settle();
  pausedFlag = true;
  await raceSt.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "setSiteDisabledState", host: "race.example", disabled: false } }, { origin: "null" });
  slowRace.resolve({ payload: makeConfig(["#race"], 40) });
  await pending;
  const applied0 = raceSt.cssInserted.length;
  const after = await raceSt.onMessage({ type: "InitContentScript" }, slowSender);
  check("lookup overlapping a state change is not trusted as fresh", after?.paused === true && raceSt.cssInserted.length === applied0);

  pausedFlag = false;
  const aSender = topFrameSender("https://race.example/a");
  await raceSt.onMessage({ type: "InitContentScript" }, aSender);
  pausedFlag = true;
  await raceSt.onMessage({ type: "InitContentScript" }, topFrameSender("https://race.example/b"));
  const applied1 = raceSt.cssInserted.length;
  const again = await raceSt.onMessage({ type: "InitContentScript" }, aSender);
  check("inert answer ends every fresh window", again?.paused === true && raceSt.cssInserted.length === applied1);

  // Monotonic engineTimestamp
  const oldDef = deferred();
  const mono = loadBg({
    nativeHandler: (m) => {
      if (m?.payload?.url === "https://mono.example/old") return oldDef.promise;
      if (m?.payload?.url === "https://mono.example/new") return { payload: makeConfig(["#new"], 200) };
      return { payload: makeConfig([], 200) };
    },
  });
  await settle();
  const oldReq = mono.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/old"));
  await settle();
  await mono.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/new"));
  oldDef.resolve({ payload: makeConfig(["#old"], 100) });
  await oldReq;
  const beforeMono = mono.nativeMessages.filter((m) => m?.type === "InitContentScript").length;
  await mono.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/new"));
  check("out-of-order older engineTimestamp does not evict newer cache",
    mono.nativeMessages.filter((m) => m?.type === "InitContentScript").length === beforeMono);
}

// 9. Authoritative userscript lookups, cachedContent digest omission, userscriptsChanged broadcast, maintenance lane isolation.
{
  const state = loadBg({
    nativeHandler: (m) => m?.action === "getUserScripts"
      ? { userScripts: [{ id: "live", runAt: "document-start", content: "window.__live = true;" }] }
      : undefined,
  });
  const resp = await state.onMessage({ action: "getUserScripts", url: "https://example.com/", includeContent: true }, topFrameSender("https://example.com/"));
  check("ordinary userscript lookup has no catalog/cache fields",
    resp.userScripts.length === 1 && !Object.hasOwn(resp, "cacheRevision") && !Object.hasOwn(resp, "documentStartCacheAllowed")
      && !state.nativeMessages.some((m) => m?.action === "getDocumentStartUserScriptCatalog"));

  const srcMap = { live: "window.__live = 1;", other: "window.__other = 1;" };
  const keyOf = (id) => `digest-${srcMap[id]}`;
  const digestSt = loadBg({
    nativeHandler: (m) => {
      const userScripts = ["live", "other"].map((id) => m.cachedContent?.[id] === keyOf(id)
        ? { id, contentKey: keyOf(id) } : { id, contentKey: keyOf(id), content: srcMap[id] });
      return m.action === "getUserScripts" ? { userScripts } : { payload: makeConfig([], 1, [], [], { disabled: false, paused: false }), userScripts };
    },
  });
  const first = await digestSt.onMessage({ action: "getUserScripts", url: "https://a.example/", includeContent: true }, topFrameSender("https://a.example/"));
  srcMap.other = "window.__other = 2;";
  const second = await digestSt.onMessage({ action: "getUserScripts", url: "https://b.example/", includeContent: true }, topFrameSender("https://b.example/"));
  const startup = await digestSt.onMessage({ type: "InitContentScript", includeUserScripts: true }, frameSender("https://c.example/", "https://top.example/"));
  const sent = digestSt.nativeMessages.filter((m) => m.action === "getUserScripts" || m.includeUserScripts);
  const full = (r) => r.userScripts.map((s) => `${s.id}:${s.content}:${Object.hasOwn(s, "contentKey")}`).join();
  check("cachedContent digests omit unchanged bodies and deliver complete payloads",
    Object.keys(sent[0].cachedContent).length === 0
      && sent[1].cachedContent.live === keyOf("live") && sent[2].cachedContent.other === keyOf("other")
      && full(first) === "live:window.__live = 1;:false,other:window.__other = 1;:false"
      && full(second) === "live:window.__live = 1;:false,other:window.__other = 2;:false"
      && full(startup) === full(second));

  const bcast = loadBg();
  bcast.nativePortMessage({ action: "wblock:userscriptsChanged" });
  await settle();
  check("userscriptsChanged broadcasts session clear without requesting catalog",
    bcast.tabMessages.some(({ message }) => message?.type === "wblock:clearDocumentStartSessionCache")
      && !bcast.nativeMessages.some((m) => m?.action === "getDocumentStartUserScriptCatalog"));

  let wallTime = Date.now();
  const clock = loadBg({ DateImpl: class extends Date { static now() { return wallTime; } },
    nativeHandler: () => ({ updated: 0, staged: 0 }) });
  for (const delta of [0, 1000, -3600000]) {
    wallTime += delta;
    clock.events.onTabUpdated.emit(7, { status: "complete" }, { id: 7, url: "https://clock.example/" });
    await settle();
  }
  for (const maintenanceAction of ["maybeUpdateUserScripts", "maybeStageFilterUpdates"]) {
    check(maintenanceAction + " throttles repeated loads and recovers after clock rollback",
      clock.nativeMessages.filter(m => m.action === maintenanceAction).length === 2);
    const heldMaint = deferred();
    const maintStarted = deferred();
    const heldPage = deferred();
    const pageUrl = "https://fresh-page.example/";
    const mSt = loadBg({
      nativeHandler: (m) => {
        if (m.action === maintenanceAction) { maintStarted.resolve(); return heldMaint.promise; }
        if (m.action === "maybeUpdateUserScripts" || m.action === "maybeStageFilterUpdates") return { updated: 0, staged: 0 };
        if (["getUserScriptContentChunk", "getUserScriptResourceChunk"].includes(m.action)) return { ok: true, data: m.action };
        if (m.payload?.url === pageUrl) return heldPage.promise;
        return undefined;
      },
    });
    await settle();
    mSt.events.onTabUpdated.emit(7, { status: "complete" }, { id: 7, url: "https://previous-page.example/" });
    let started = false;
    await Promise.race([maintStarted.promise.then(() => { started = true; }), sleep(200)]);
    check(`${maintenanceAction} starts on tab completion`, started);
    const reqs = Promise.all([
      mSt.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
      mSt.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    ]);
    await settle();
    check(`page lookup bypasses ${maintenanceAction} and coalesces`,
      mSt.nativeMessages.filter((m) => m.payload?.url === pageUrl).length === 1);
    if (maintenanceAction === "maybeUpdateUserScripts") {
      check("filter staging waits behind userscript maintenance",
        !mSt.nativeMessages.some((m) => m.action === "maybeStageFilterUpdates"));
    }
    heldPage.resolve({ payload: makeConfig(["#fresh-page-ad"], 1) });
    await reqs;
    check(`page rules apply before ${maintenanceAction} finishes`, mSt.cssInserted.some((i) => i.css.includes("#fresh-page-ad")));
    const actions = ["getUserScriptContentChunk", "getUserScriptResourceChunk"];
    const replies = await Promise.all(actions.map((action) => mSt.onMessage({
      action, scriptId: "large-script", chunkIndex: 0, chunkSize: 65536, payloadRevision: 1, resourceName: "resource",
    }, topFrameSender(pageUrl))));
    check(`script and resource chunks bypass ${maintenanceAction}`, replies.every((r, idx) => r.data === actions[idx]));
    heldMaint.resolve({ updated: 0, staged: 0 });
  }
}

// 10. GM_xmlhttpRequest authorization, @connect matching, redirect re-checks, and native-header path.
{
  let entries = ["self"];
  let authorized = true;
  const calls = [];
  let respond = async () => new Response("ok");
  const state = loadBg({
    nativeHandler: (m) => {
      if (m.action === "getUserScriptRequestPolicy") return { ok: authorized, connect: entries };
      if (m.action === "gmXmlhttpRequestNative") return { responseText: "native-ok" };
      return undefined;
    },
    fetchImpl: async (url, options) => { calls.push({ url, options }); return respond(url, options); },
  });
  const sender = { tab: { id: 7 }, frameId: 0, url: "https://page.invalid/" };
  const request = (url) => state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url, connect: ["*"], pageURL: "https://forged.invalid/" }, sender);
  for (const action of ["gmXmlhttpRequestNative", "getUserScriptRequestPolicy"]) {
    const before = state.nativeMessages.filter((m) => m.action === action).length;
    check(`raw ${action} cannot bypass GM auth`, !!(await state.onMessage({ action, scriptId: "script-1", pageURL: sender.url, url: sender.url }, sender)).error
      && state.nativeMessages.filter((m) => m.action === action).length === before);
  }
  check("missing scriptId / sender URL / forged connect rejected",
    !!(await state.onMessage({ action: "gmXmlhttpRequest", url: sender.url }, sender)).error
      && !!(await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: sender.url, pageURL: sender.url }, { frameId: 0 })).error
      && !!(await request("https://outside.invalid/")).error && calls.length === 0);
  check("self request succeeds with verified policy identity",
    (await request(sender.url)).responseText === "ok"
      && state.nativeMessages.some((m) => m.action === "getUserScriptRequestPolicy" && m.pageURL === sender.url && m.isTopFrame === true));

  for (const [rules, url, allowed] of [
    [["example.org"], "https://sub.example.org/", true],
    [["example.org"], "https://evil-example.org/", false],
    [["example.org"], "https://example.org.evil/", false],
    [["localhost"], "http://localhost:8080/", true],
    [["*"], "file:///etc/passwd", false],
    [["*"], "https://user:secret@example.org/", false],
    [["*"], "https://anywhere.invalid/", true],
    [["https://example.org"], "https://example.org/", false],
    [[], sender.url, false],
  ]) {
    entries = rules;
    const before = calls.length;
    const res = await request(url);
    check(`@connect ${JSON.stringify(rules)} for ${url}`, allowed ? res.responseText === "ok" : !!res.error && calls.length === before);
  }

  entries = ["page.invalid"];
  respond = async () => new Response(null, { status: 302, headers: { location: "https://outside.invalid/" } });
  let before = calls.length;
  check("unapproved redirect never fetches target", !!(await request(sender.url)).error && calls.length === before + 1);
  entries = ["page.invalid", "allowed.invalid"];
  respond = async (u) => (u === sender.url ? new Response(null, { status: 302, headers: { location: "https://allowed.invalid/" } }) : new Response("redirect-ok"));
  check("approved redirect succeeds with manual redirects", (await request(sender.url)).responseText === "redirect-ok" && calls.every((c) => c.options.redirect === "manual"));
  respond = async () => ({ type: "opaqueredirect" });
  check("opaque redirects fail closed", !!(await request(sender.url)).error);
  authorized = false;
  before = calls.length;
  check("disabled scripts lose network access", !!(await request(sender.url)).error && calls.length === before);
  authorized = true;
  entries = ["self"];
  const restricted = await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: "https://outside.invalid/", headers: { "User-Agent": "test" } }, sender);
  check("native-header path cannot bypass @connect", !!restricted.error && !state.nativeMessages.some((m) => m.action === "gmXmlhttpRequestNative"));
  await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: sender.url, headers: { "User-Agent": "test" } }, sender);
  const nativeReq = state.nativeMessages.find((m) => m.action === "gmXmlhttpRequestNative");
  check("native-header path carries trusted identity", nativeReq?.scriptId === "script-1" && nativeReq?.pageURL === sender.url);
}

// 11. Content relays, popup relay (canonical & minified), per-frame read sharing, queryless getCleanURL, cosmetic invalidation.
{
  const contentRelay = makeBackgroundHarness({
    source: canonicalSource,
    tabs: [{ id: 7 }],
    nativeHandler: (m) => {
      if (m.action === "getNoAutoplayState") return { enabled: true, siteAllowed: false };
      if (m.action === "setSiteZapperDisabled") return { ok: true, disabled: m.disabled === true };
      return undefined;
    },
  });
  const s7 = topFrameSender("https://example.com/");
  const ap = await contentRelay.onMessage({ action: "wblock:noAutoplay:getState", host: "Example.COM" }, s7);
  const zp = await contentRelay.onMessage({ action: "wblock:zapper:setDisabled", hostname: "example.com", disabled: true }, s7);
  const br = await contentRelay.onMessage({ action: "wblock:zapper:broadcastReload" }, s7);
  check("content relays normalize host, forward zapper disable, and broadcast reload",
    ap.ok === true && ap.enabled === true && ap.siteAllowed === false
      && contentRelay.nativeMessages.some((m) => m.action === "getNoAutoplayState" && m.host === "example.com")
      && zp.ok === true && zp.disabled === true
      && contentRelay.nativeMessages.some((m) => m.action === "setSiteZapperDisabled" && m.hostname === "example.com" && m.disabled === true)
      && br.ok === true && contentRelay.tabMessages.some((e) => e.tabId === 7 && e.message?.type === "wblock:zapper:reloadRules"));

  for (const [label, source] of [["canonical", canonicalSource], ["bundle", bundleSource]]) {
    const st = makeBackgroundHarness({
      source,
      tabs: [{ id: 7 }],
      nativeHandler: (m) => {
        if (m.action === "setSiteZapperDisabled") return { ok: true, disabled: m.disabled };
        if (m.action === "getBlockingPausedState") throw new Error("Native unavailable");
        return undefined;
      },
    });
    const cbReplies = [];
    const keepOpen = st.messageListener(
      { action: "wblock:popup:nativeMessage", message: { action: "getSiteDisabledState", host: "example.com" } },
      { origin: "null" },
      (r) => cbReplies.push(r),
    );
    await settle();
    check(`[${label}] runtime listener keeps async channel open and delivers one callback`,
      keepOpen === true && cbReplies.length === 1 && cbReplies[0].ok === true);

    const popupSender = { url: "safari-web-extension://test/pages/popup/popup.html" };
    const req = { action: "wblock:popup:nativeMessage", message: { action: "setSiteZapperDisabled", hostname: "example.com", disabled: true } };
    const r1 = await st.onMessage(req, popupSender);
    const r2 = await st.onMessage(req, { url: `${popupSender.url}?tabId=42` });
    const r3 = await st.onMessage(req, { origin: "null" });
    check(`[${label}] popup relay accepts plain, ?tabId=, and Safari 17 null-origin senders`,
      r1.ok && r1.response.disabled === true && r2.ok && r2.response.disabled === true && r3.ok && r3.response.disabled === true);

    const combined = { ...req, message: { action: "setAllSiteComponentsDisabled", host: "example.com", disabled: true } };
    const cOk = await st.onMessage(combined, popupSender);
    const cBefore = st.nativeMessages.length;
    const cDenied = await st.onMessage(combined, s7);
    check(`[${label}] popup relay allows combined site mutation only from popup`,
      cOk.ok && !cDenied.ok && st.nativeMessages.length === cBefore);

    for (const badSender of [undefined, {}, { origin: "https://example.com" }, { origin: "null", frameId: 0 }, { origin: "null", tab: { id: 7 } }, { url: "about:blank", origin: "null" }, s7, { url: "https://example.com/pages/popup/popup.html" }, { ...popupSender, tab: { id: 7 } }]) {
      const before = st.nativeMessages.filter((m) => m.action === "setSiteZapperDisabled").length;
      const denied = await st.onMessage(req, badSender);
      assert.equal(denied.ok, false);
      assert.equal(st.nativeMessages.filter((m) => m.action === "setSiteZapperDisabled").length, before);
    }
    const badAction = await st.onMessage({ ...req, message: { action: "deleteUserScriptStorageValue" } }, popupSender);
    const failed = await st.onMessage({ ...req, message: { action: "getBlockingPausedState" } }, popupSender);
    check(`[${label}] popup relay rejects non-popup senders, disallowed actions, and reports transport failures`,
      badAction.ok === false && failed.ok === false && failed.error === "Native unavailable");
  }

  // Per-frame read sharing
  const share = loadBg({
    nativeHandler: (m) => {
      if (m?.action === "getNoAutoplayState") return null;
      if (m?.action === "getUserScripts") return { userScripts: [] };
      if (m?.action === "getSiteDisabledState") return { disabled: false };
      return undefined;
    },
  });
  const cnt = (action) => share.nativeMessages.filter((m) => m?.action === action).length;
  const fs = frameSender("https://frames.example/a", "https://frames.example/");
  const usReq = { action: "getUserScripts", url: "https://frames.example/a", includeContent: true };
  await settle();
  for (let i = 0; i < 3; i += 1) {
    await share.onMessage(usReq, fs);
    await share.onMessage({ action: "wblock:getSiteDisabledState", host: "frames.example" }, fs);
    await share.onMessage({ action: "wblock:noAutoplay:getState", host: "frames.example" }, fs);
  }
  await Promise.all([1, 2, 3].map(() => share.onMessage({ action: "wblock:getSiteDisabledState", host: "frames.example" }, fs)));
  await share.onMessage({ action: "setUserScriptStorageValue", scriptId: "s", key: "k", rawValue: "1" }, fs);
  await share.onMessage(usReq, fs);
  check("per-frame reads share userscripts, coalesce site state, skip malformed caching, and reset on mutation",
    cnt("getUserScripts") === 2 && cnt("getSiteDisabledState") === 4
      && share.nativeMessages.filter((m) => m?.action === "getNoAutoplayState" && m.host).length === 3);

  // Queryless getCleanURL short-circuit
  const cleanSt = loadBg({ nativeHandler: () => ({ ok: true, cleanUrl: "https://clean.example/path" }) });
  await settle();
  const cleanBefore = cleanSt.nativeMessages.filter((m) => m?.action === "getCleanPageURL").length;
  const cleanResp = await cleanSt.onMessage({ action: "wblock:getCleanURL", url: "https://clean.example/path" }, topFrameSender("https://clean.example/path"));
  check("queryless wblock:getCleanURL skips native IPC",
    cleanResp?.ok === true && cleanResp?.cleanUrl === "https://clean.example/path"
      && cleanSt.nativeMessages.filter((m) => m?.action === "getCleanPageURL").length === cleanBefore);

  // setSiteCosmeticFilteringState invalidation
  let cosmeticOn = true;
  const cosSt = loadBg({
    nativeHandler: (m) => {
      if (m?.action === "setSiteCosmeticFilteringState") { cosmeticOn = Boolean(m.enabled); return { ok: true, enabled: cosmeticOn, changed: true }; }
      return { payload: makeConfig(cosmeticOn ? ["#banner"] : [], 300) };
    },
  });
  await settle();
  const cosPage = topFrameSender("https://cosmetic.example/");
  await cosSt.onMessage({ type: "InitContentScript" }, cosPage);
  const cosBefore = cosSt.nativeMessages.filter((m) => m?.type === "InitContentScript").length;
  await cosSt.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "setSiteCosmeticFilteringState", host: "cosmetic.example", enabled: false } }, { origin: "null" });
  await cosSt.onMessage({ type: "InitContentScript" }, cosPage);
  check("setSiteCosmeticFilteringState invalidates cached cosmetic config",
    cosSt.nativeMessages.filter((m) => m?.type === "InitContentScript").length === cosBefore + 1);
}

// 12. Bounded configuration retention (both extension-src & minified bundle).
for (const [label, filePath] of BACKGROUND_FILES) {
  const maps = [];
  class ObservedMap extends Map { constructor(...a) { super(...a); maps.push(this); } }
  let nativeActive = 0;
  let listenerCount = 0;
  let revision = 1;
  const state = makeBackgroundHarness({
    source: readFileSync(filePath, "utf8"),
    cloneStorage: true,
    fakeTimers: true,
    MapImpl: ObservedMap,
    onListenerAdd: () => { listenerCount += 1; },
    nativeHandler: async (req) => {
      nativeActive += 1;
      await Promise.resolve();
      nativeActive -= 1;
      if (req.action === "getRemoveParamDNRRules") return { ok: true, version: "test", count: 0, rules: [] };
      if (req.action === "getBlockingState") return { disabled: false, paused: false };
      return { payload: makeConfig([`/*${req.payload?.url}: ${"x".repeat(4096)}*/ .ad`], revision, [], [], { disabled: false, paused: false }) };
    },
  });
  const nav = (index, frameId = 0) => state.onMessage(
    { type: "InitContentScript" },
    { url: `https://retention.example/navigation/${index}`, frameId, tab: { id: 7, url: `https://retention.example/top/${index}` } },
  );
  const retained = () => maps.flatMap((m) => [...m.values()].filter((v) => Array.isArray(v?.css)));
  await settle();
  const initialListeners = listenerCount;
  let allBounded = true;
  for (let batch = 0; batch < 4; batch += 1) {
    for (let i = batch * 256; i < (batch + 1) * 256; i += 8) {
      await Promise.all(Array.from({ length: 8 }, (_, f) => nav(i + f, f)));
    }
    if (retained().length !== 128) allBounded = false;
  }
  check(`[${label}] cache retention stays bounded at 128 with zero listener/promise leaks`,
    allBounded && listenerCount === initialListeners && nativeActive === 0
      && maps.every((m) => [...m.values()].every((v) => !(v instanceof Promise)))
      && retained().some((v) => v.css[0].includes("/navigation/1023:"))
      && !retained().some((v) => v.css[0].includes("/navigation/0:"))
      && state.timers.count() <= 1);
  await state.timers.advance(1100);
  const persisted = state.storage[CACHE_KEY];
  check(`[${label}] debounced persist stores <=40 top-frame entries and clears timer`,
    persisted.entries.length <= 40 && persisted.entries.every(([k]) => k.endsWith("#")) && state.timers.count() === 0);
  revision += 1;
  await nav("new-engine");
  check(`[${label}] engine change discards old configs`, retained().length === 1);
  await state.onMessage({ action: "wblock:clearCache" }, { url: "https://retention.example/", frameId: 0, tab: { id: 7 } });
  check(`[${label}] clearCache drops all retained payloads`, retained().length === 0);
}

// 13. Frame style chunking & --wblock-frame-styles marker placement (both extension-src & minified bundle).
{
  const CSS_RULES_PER_INSERT = 1000;
  const PAGE = "https://example.test/page";
  const MARKER = "--wblock-frame-styles";
  const selectors = [...Array.from({ length: CSS_RULES_PER_INSERT - 1 }, (_, i) => `.filler-${i}`), ".ad-slot-0", ".ad-slot-1"];
  const sender = topFrameSender(PAGE);
  const hasMarker = (i) => i.css.includes(MARKER);

  for (const [label, filePath] of BACKGROUND_FILES) {
    const source = readFileSync(filePath, "utf8");
    const runFrame = ({ config = makeConfig(selectors, 1, [], [], { styles: [], disabled: false, paused: false }), failWhen = () => null, tabUrl = PAGE } = {}) => {
      const attempts = [];
      const applied = [];
      const h = makeBackgroundHarness({
        source,
        tabs: [{ id: 7, url: tabUrl }],
        tabsGet: (id) => ({ id, url: tabUrl }),
        nativeHandler: (m) => {
          if (m?.type === "InitContentScript") {
            if (config instanceof Error) throw config;
            return { payload: config };
          }
          return undefined;
        },
        insertCSS: async (inj) => {
          attempts.push(inj);
          const err = failWhen(inj);
          if (err) throw new Error(err);
          applied.push(inj);
        },
      });
      return { h, attempts, applied, restore: () => h.onMessage({ action: "wblock:restoreFrameStyles" }, sender) };
    };

    for (const needle of [".filler-0 {", ".ad-slot-1 {"]) {
      const s = runFrame({ failWhen: (i) => (i.css.includes(needle) ? "chunk rejected" : null) });
      const r = await s.restore();
      check(`[${label}] rejected chunk (${needle}) reports error and omits marker`, r.state === "error" && s.applied.filter(hasMarker).length === 0);
    }

    let failing = true;
    const retry = runFrame({ failWhen: (i) => (failing && i.css.includes(".ad-slot-1 {") ? "chunk rejected" : null) });
    await retry.restore();
    failing = false;
    const retried = await retry.restore();
    check(`[${label}] retry after failed chunk applies second chunk and ends with marker`,
      retried.restored === true && retried.state === "applied" && hasMarker(retry.applied.at(-1))
        && retry.applied.some((i) => i.css.includes(".ad-slot-1 {")));

    const ok = runFrame();
    const okR = await ok.restore();
    check(`[${label}] 1001 rules split into 2 chunks with marker riding last`,
      okR.state === "applied" && ok.applied.length === 2 && ok.applied.filter(hasMarker).length === 1
        && hasMarker(ok.applied[1]) && ok.applied.every((i) => i.css.split("\n").length <= CSS_RULES_PER_INSERT));

    const exact = runFrame({ config: makeConfig(selectors.slice(0, CSS_RULES_PER_INSERT), 1, [], [], { styles: [], disabled: false, paused: false }) });
    const exactR = await exact.restore();
    check(`[${label}] exact 1000 rules places marker in its own second call`,
      exactR.state === "applied" && exact.applied.length === 2 && !exact.applied[1].css.includes("display: none")
        && exact.applied.every((i) => i.css.split("\n").length <= CSS_RULES_PER_INSERT));

    failing = true;
    const loadThenRestore = runFrame({ failWhen: (i) => (failing && i.css.includes(".ad-slot-1 {") ? "chunk rejected" : null) });
    const lr = await loadThenRestore.h.onMessage({ type: "InitContentScript", includeUserScripts: false }, sender);
    failing = false;
    const rr = await loadThenRestore.restore();
    check(`[${label}] failed page load omits marker and subsequent restore completes`,
      lr?.state !== "error" && rr.state === "applied" && loadThenRestore.applied.filter(hasMarker).length === 1);

    for (const [name, opts, pred] of [
      ["skipped target", { failWhen: () => "Tab not found" }, (r, s) => r.restored !== true && r.state === "skipped" && s.applied.filter(hasMarker).length === 0],
      ["empty CSS", { config: makeConfig([], 1, [], [], { styles: [], disabled: false, paused: false }) }, (r, s) => s.attempts.length === 0 && r.state === "empty"],
      ["disabled site", { config: makeConfig(selectors, 1, [], [], { styles: [], disabled: true, paused: false }) }, (r, s) => s.attempts.length === 0 && r.state !== "error"],
      ["native lookup error", { config: new Error("native unavailable") }, (r, s) => s.attempts.length === 0 && r.state === "error"],
      ["stale top URL", { tabUrl: "https://example.test/other" }, (r, s) => s.attempts.length === 0 && r.state === "stale"],
    ]) {
      const s = runFrame(opts);
      const r = await s.restore();
      check(`[${label}] frame restore ${name}`, pred(r, s));
    }
  }
}

// 14. Host-keyed rule cache & single-XPC stale hit revalidation (both extension-src & minified bundle).
const hostCfg = (css, engineTimestamp, extra = {}) => makeConfig(css, engineTimestamp, [], [], {
  urlScoped: false, cosmeticFiltering: true, disabled: false, paused: false, ...extra,
});
for (const [label, filePath] of BACKGROUND_FILES) {
  const source = readFileSync(filePath, "utf8");

  // 14a. Top-frame host-keyed hit across paths/queries/hashes -> 0 native calls while fresh, single persisted key.
  {
    let fullLookups = 0;
    const h = makeBackgroundHarness({
      source,
      fakeTimers: true,
      nativeHandler: (m) => {
        if (m?.payload?.url && m.payload.url !== WARMUP_URL) {
          fullLookups += 1;
          return { payload: hostCfg(["#yt-ad"], 101) };
        }
        return { payload: hostCfg([], 101) };
      },
    });
    await settle();
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.youtube.com/watch?v=first"));
    await h.timers.advance(1100);
    const storageSetsAfterFirst = h.storageCalls.set;
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.youtube.com/watch?v=second#t=42"));
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.youtube.com/results?search_query=music"));
    await h.timers.advance(1100);
    const persisted = h.storage[CACHE_KEY];
    check(`[${label}] host-keyed top-frame reuses single entry across paths/queries with 0 extra XPC or storage writes`,
      fullLookups === 1
        && h.storageCalls.set === storageSetsAfterFirst
        && persisted?.entries?.length === 1
        && persisted.entries[0][0] === "www.youtube.com#");
  }

  // 14b. Subframe host-keyed hit across frame paths/queries & top paths; isolated across distinct topHost; never persisted.
  {
    let frameLookups = 0;
    const h = makeBackgroundHarness({
      source,
      fakeTimers: true,
      nativeHandler: (m) => {
        if (m?.payload?.url && m.payload.url !== WARMUP_URL) {
          frameLookups += 1;
          const topHost = m.payload.topUrl ? new URL(m.payload.topUrl).hostname : "";
          return { payload: hostCfg([`#embed-${topHost}`], 102) };
        }
        return { payload: hostCfg([], 102) };
      },
    });
    await settle();
    const setsBefore = h.storageCalls.set;
    await h.onMessage({ type: "InitContentScript" }, frameSender("https://www.youtube.com/embed/vid1?autoplay=1", "https://news.example/article/1"));
    await h.onMessage({ type: "InitContentScript" }, frameSender("https://www.youtube.com/embed/vid2?rel=0#part", "https://news.example/article/2"));
    const sameTopCss = h.cssInserted.at(-1)?.css || "";
    await h.onMessage({ type: "InitContentScript" }, frameSender("https://www.youtube.com/embed/vid3", "https://blog.example/post/9"));
    const otherTopCss = h.cssInserted.at(-1)?.css || "";
    await h.timers.advance(1100);
    check(`[${label}] subframe host-key shares across frame/top paths, isolates across topHost, and skips storage persist`,
      frameLookups === 2
        && sameTopCss.includes("#embed-news.example")
        && otherTopCss.includes("#embed-blog.example")
        && h.storageCalls.set === setsBefore);
  }

  // 14c. urlScoped: true stays URL-keyed across paths/queries while #hash shares one stripped key & coalesces.
  {
    let scopedLookups = 0;
    const hold = deferred();
    const h = makeBackgroundHarness({
      source,
      nativeHandler: async (m) => {
        if (m?.payload?.url && m.payload.url !== WARMUP_URL) {
          scopedLookups += 1;
          if (m.payload.url.startsWith("https://www.google.com/search?q=one")) await hold.promise;
          return { payload: hostCfg([`/*${m.payload.url}*/ .ad`], 103, { urlScoped: true }) };
        }
        return { payload: hostCfg([], 103) };
      },
    });
    await settle();
    const hashBoth = Promise.all([
      h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.google.com/search?q=one#fragA")),
      h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.google.com/search?q=one#fragB")),
    ]);
    await settle();
    hold.resolve();
    await hashBoth;
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.google.com/search?q=two"));
    check(`[${label}] urlScoped keeps distinct query URLs separate while stripping #hash`,
      scopedLookups === 2 && h.cssInserted.at(-1)?.css.includes("q=two"));
  }

  // 14d. Stale hit revalidation: matching engineTimestamp uses 1 getBlockingState XPC and 0 full lookups, renewing freshness.
  {
    let fullLookups = 0;
    let blockingStateCalls = 0;
    let stateEngineTs = 200;
    let stateCosmetic = true;
    let stateDisabled = false;
    const h = makeBackgroundHarness({
      source,
      fakeTimers: true,
      nativeHandler: (m) => {
        if (m?.action === "getBlockingState") {
          blockingStateCalls += 1;
          return { disabled: stateDisabled, paused: false, engineTimestamp: stateEngineTs, cosmeticFiltering: stateCosmetic };
        }
        if (m?.payload?.url && m.payload.url !== WARMUP_URL) {
          fullLookups += 1;
          return { payload: hostCfg(stateCosmetic ? [`#ad-${stateEngineTs}`] : [], stateEngineTs, { cosmeticFiltering: stateCosmetic }) };
        }
        return { payload: hostCfg([], stateEngineTs) };
      },
    });
    await settle();
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/a"));
    await h.timers.advance(1100);
    const setsBeforeStale = h.storageCalls.set;

    // Advance past CONFIG_REVALIDATE_INTERVAL_MS (5000ms) -> stale hit with matching timestamp.
    await h.timers.advance(6000);
    const staleResp = await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/b"));
    const callsAfterStaleHit = blockingStateCalls;
    // Subsequent hit within 5s should now be fresh -> 0 native calls at all.
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/c"));
    await h.timers.advance(1100);
    check(`[${label}] stale hit revalidates in 1 getBlockingState XPC, 0 full lookups, 0 storage writes, and renews freshness`,
      fullLookups === 1 && callsAfterStaleHit === 1 && blockingStateCalls === 1
        && h.storageCalls.set === setsBeforeStale
        && !Object.hasOwn(staleResp, "engineTimestamp") && !Object.hasOwn(staleResp, "cosmeticFiltering")
        && h.cssInserted.at(-1)?.css.includes("#ad-200"));

    // tabs.onUpdated pre-warms a stale hit via 1 getBlockingState XPC so InitContentScript takes 0 XPCs.
    await h.timers.advance(6000);
    h.events.onTabUpdated.emit(7, { url: "https://example.com/prewarm" }, { id: 7, url: "https://example.com/prewarm" });
    await settle();
    const callsAfterPrewarm = blockingStateCalls;
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/prewarm"));
    check(`[${label}] tabs.onUpdated pre-warms stale hit in 1 getBlockingState XPC for 0-XPC InitContentScript`,
      fullLookups === 1 && callsAfterPrewarm === 2 && blockingStateCalls === 2);

    // Engine timestamp mismatch triggers synchronous refresh and applies fresh CSS immediately.
    await h.timers.advance(6000);
    stateEngineTs = 201;
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/d"));
    check(`[${label}] stale hit with newer engineTimestamp refreshes and applies fresh CSS`,
      fullLookups === 2 && h.cssInserted.at(-1)?.css.includes("#ad-201"));

    // Cosmetic filtering preference flip triggers refresh and updates payload.
    await h.timers.advance(6000);
    stateCosmetic = false;
    const cssBeforeCosmeticOff = h.cssInserted.length;
    await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/e"));
    check(`[${label}] stale hit with changed cosmeticFiltering refreshes payload`,
      fullLookups === 3 && h.cssInserted.length === cssBeforeCosmeticOff);

    // Disabled stale hit suppresses rules in 1 getBlockingState XPC and 0 full lookups.
    await h.timers.advance(6000);
    stateCosmetic = true;
    stateDisabled = true;
    const cssBeforeDisabled = h.cssInserted.length;
    const disabledResp = await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://example.com/f"));
    check(`[${label}] stale hit when site disabled skips full lookup and suppresses rules`,
      fullLookups === 3 && disabledResp?.disabled === true && h.cssInserted.length === cssBeforeDisabled);
  }

  // 14e. Cold-start hydration of host-keyed persisted entry serves new path in 1 lightweight XPC.
  {
    let fullLookups = 0;
    let blockingStateCalls = 0;
    const h = makeBackgroundHarness({
      source,
      storage: {
        [CACHE_KEY]: {
          schemaVersion: 2,
          engineTimestamp: 500,
          entries: [["www.youtube.com#", hostCfg(["#hydrated-yt"], 500)]],
        },
      },
      nativeHandler: (m) => {
        if (m?.action === "getBlockingState") {
          blockingStateCalls += 1;
          return { disabled: false, paused: false, engineTimestamp: 500, cosmeticFiltering: true };
        }
        if (m?.payload?.url && m.payload.url !== WARMUP_URL) fullLookups += 1;
        return { payload: hostCfg([], 500) };
      },
    });
    await settle();
    const resp = await h.onMessage({ type: "InitContentScript" }, topFrameSender("https://www.youtube.com/watch?v=brandnew"));
    check(`[${label}] hydrated host-keyed entry answers brand-new path with 1 getBlockingState XPC and 0 full lookups`,
      resp?.disabled === false && blockingStateCalls === 1 && fullLookups === 0
        && !Object.hasOwn(resp, "engineTimestamp") && !Object.hasOwn(resp, "cosmeticFiltering")
        && h.cssInserted.some((i) => String(i.css).includes("#hydrated-yt")));
  }
}

suite.finish();
