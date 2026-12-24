// Tests for background.js config cache, retention, frame-style insertion,
// scriptlet/procedural/GM-XHR/userscript relays, and popup relay auth.
//
// Run: node scripts/test_background_config_cache.mjs

import assert from "node:assert/strict";
import vm from "node:vm";
import { readFileSync } from "node:fs";
import {
  BACKGROUND_FILES, createSuite, deferred, makeBackgroundHarness, readRepo, settle, sleep,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("background config cache, retention, and frame-style checks");
const { check } = suite;
const canonicalSource = readRepo("extension-src", "background.js");
const bundleSource = readRepo("wBlock Scripts (iOS)", "Resources", "background.js");
const CACHE_KEY = "wblockConfigCacheV2";
const WARMUP_URL = "https://warmup.wblock.invalid/";
const makeConfig = (css, engineTimestamp, procedural = [], scriptlets = [], extra = {}) => ({ css, procedural, scriptlets, engineTimestamp, ...extra });
const topFrameSender = (url) => ({ url, frameId: 0, tab: { id: 7, url } });
const frameSender = (url, topUrl, frameId = 1, extra = {}) => ({ url, frameId, tab: { id: 7, url: topUrl }, ...extra });
const initTop = (st, url, extra = {}) => st.onMessage({ type: "InitContentScript", ...extra }, topFrameSender(url));
const hasCss = (st, s) => st.cssInserted.some((i) => String(i.css).includes(s));
const makeFakeIDB = (initial = {}) => {
  const dbs = new Map(Object.entries(initial).map(([db, st]) => [db, new Map(Object.entries(st).map(([s, o]) => [s, new Map(Object.entries(o))]))]));
  return {
    dbs,
    open(name) {
      const req = { result: null, onupgradeneeded: null, onsuccess: null, onerror: null };
      queueMicrotask(() => {
        const created = !dbs.has(name);
        const stores = dbs.get(name) || dbs.set(name, new Map()).get(name);
        req.result = {
          objectStoreNames: { contains: (s) => stores.has(s) },
          createObjectStore: (s) => { if (!stores.has(s)) stores.set(s, new Map()); },
          transaction(s) {
            const map = stores.get(s) || stores.set(s, new Map()).get(s);
            const tx = { oncomplete: null, onerror: null, onabort: null };
            const done = (r = {}) => { queueMicrotask(() => tx.oncomplete?.()); return r; };
            tx.objectStore = () => ({
              get: (k) => done({ result: map.get(k) }),
              put: (v, k) => (map.set(k, structuredClone(v)), done()),
              delete: (k) => (map.delete(k), done()),
            });
            return tx;
          },
          close() {},
        };
        if (created) req.onupgradeneeded?.();
        req.onsuccess?.();
      });
      return req;
    },
    getConfigCache: () => dbs.get("wblockConfigCache")?.get("cache")?.get("topFrames"),
    getZapperSite: (host) => dbs.get("wblockZapperState")?.get("sites")?.get(host),
  };
};
const withFakeIDB = async (initial, fn) => {
  const orig = globalThis.indexedDB;
  const idb = makeFakeIDB(initial);
  globalThis.indexedDB = idb;
  try { return await fn(idb); }
  finally { if (orig === undefined) delete globalThis.indexedDB; else globalThis.indexedDB = orig; }
};
const loadBg = (opts = {}) => {
  const frameOrigins = new Map(), userExec = opts.executeScript;
  const h = makeBackgroundHarness({
    source: bundleSource, tabs: [{ id: 7 }], ...opts,
    executeScript: async (inj) => typeof inj.func === "function" && (!inj.args?.length) && /location\.origin/.test(String(inj.func))
      ? [{ result: frameOrigins.get(`${inj.target?.tabId}:${inj.target?.frameIds?.[0] ?? 0}`) }]
      : (userExec ? userExec(inj) : [{}]),
  });
  const orig = h.onMessage;
  h.onMessage = (msg, sender) => {
    if (sender?.tab?.id && typeof sender.url === "string" && /^https?:\/\//i.test(sender.url)) {
      try { frameOrigins.set(`${sender.tab.id}:${sender.frameId ?? 0}`, new URL(sender.url).origin); } catch {}
    }
    return orig(msg, sender);
  };
  h.setFrameOrigin = (tabId, frameId, origin) => frameOrigins.set(`${tabId}:${frameId}`, origin);
  return h;
};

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

// 3. Persistent cache (extension-origin IndexedDB): cold-start hydration while native hangs, engine invalidation, re-persist, clearCache, first-run miss.
{
  const pageUrl = "https://example.com/";
  const seedIDB = (css) => ({ wblockConfigCache: { cache: { topFrames: { schemaVersion: 2, engineTimestamp: 111, entries: [[`${pageUrl}#`, makeConfig([css], 111)]] } } } });
  await withFakeIDB(seedIDB("#ad-banner"), async () => {
    const cold = loadBg({
      storage: { [CACHE_KEY]: { schemaVersion: 2, engineTimestamp: 111, entries: [[`${pageUrl}#`, makeConfig(["#poisoned"], 111)]] } },
      nativeHandler: (m) => m?.action === "getBlockingState" ? { disabled: false, paused: false }
        : m?.payload?.url === WARMUP_URL ? { payload: makeConfig([], 111) } : new Promise(() => {}),
    });
    await settle();
    check("warm-up lookup is sent to native host at startup", cold.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));
    let resolved = false;
    await Promise.race([initTop(cold, pageUrl).then(() => { resolved = true; }), sleep(200)]);
    check("hydrated IndexedDB cache answers while native hangs, ignores poisoned storage.local, and retires legacy key",
      resolved && hasCss(cold, "#ad-banner") && !hasCss(cold, "#poisoned") && !Object.hasOwn(cold.storage, CACHE_KEY));
  });

  await withFakeIDB(seedIDB("#stale"), async (invIDB) => {
    const invalidated = loadBg({
      fakeTimers: true,
      nativeHandler: (m) => m?.action === "getBlockingState" ? { disabled: false, paused: false }
        : { payload: makeConfig(m?.payload?.url === pageUrl ? ["#fresh"] : [], 222) },
    });
    await settle();
    await initTop(invalidated, pageUrl);
    check("engine update invalidates persisted entries and applies fresh CSS only",
      invalidated.nativeMessages.some((m) => m?.payload?.url === pageUrl) && hasCss(invalidated, "#fresh") && !hasCss(invalidated, "#stale"));
    await invalidated.timers.advance(1200);
    const persisted = invIDB.getConfigCache();
    check("cache re-persists to IndexedDB with new engineTimestamp, without warm-up key, within entry cap",
      persisted?.engineTimestamp === 222 && persisted.entries.some(([k]) => k === `${pageUrl}#`)
        && !persisted.entries.some(([k]) => k.startsWith(WARMUP_URL)) && persisted.entries.length <= 40 && !Object.hasOwn(invalidated.storage, CACHE_KEY));
    const cleared = await invalidated.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
    check("clearCache acknowledges and removes persisted IndexedDB cache", cleared?.ok === true && invIDB.getConfigCache() === undefined);
  });

  const firstRunUrl = "https://example.org/";
  const firstRun = loadBg({ nativeHandler: (m) => ({ payload: makeConfig(m?.payload?.url === firstRunUrl ? ["#first-run"] : [], 5) }) });
  await settle();
  await initTop(firstRun, firstRunUrl);
  check("first run miss applies native config in a single native request",
    hasCss(firstRun, "#first-run") && firstRun.nativeMessages.filter((m) => m?.payload?.url === firstRunUrl).length === 1
      && !firstRun.nativeMessages.some((m) => m?.action === "getBlockingState"));

  const skipWarmupOnInit = loadBg({ nativeHandler: (m) => ({ payload: makeConfig([], m?.payload?.url === WARMUP_URL ? 1 : 9) }) });
  await initTop(skipWarmupOnInit, "https://early-init.example/");
  await settle();
  check("warm-up lookup is skipped when InitContentScript starts first", !skipWarmupOnInit.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));

  const skipWarmupOnNav = loadBg({ nativeHandler: (m) => ({ payload: makeConfig([], m?.payload?.url === WARMUP_URL ? 1 : 9) }) });
  skipWarmupOnNav.events.onTabUpdated.emit(7, { url: "https://early-nav.example/" }, { id: 7, url: "https://early-nav.example/" });
  await settle();
  check("warm-up lookup is skipped when tabs.onUpdated navigation starts first", !skipWarmupOnNav.nativeMessages.some((m) => m?.payload?.url === WARMUP_URL));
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
  const both = Promise.all([initTop(state, pageUrl), initTop(state, pageUrl)]);
  await settle();
  hold.resolve();
  await both;
  check("concurrent configuration misses share one native request", cfgRequests === 1);

  const unhandled = [], onUnhandled = (reason) => unhandled.push(reason);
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
  await initTop(refresh, pageUrl);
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
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: " Example.COM " }, { origin: "null" }),
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, { origin: "null" }),
  ]);
  await settle();
  holdDisabled.resolve();
  const responses = await reqs;
  const sent = disabledState.nativeMessages.find((m) => m?.action === "getSiteDisabledState");
  // Content frames are bound to sender.url host and cannot query arbitrary hosts (ANT-2026-XS8L7XIZ).
  await disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: "victim.example" }, topFrameSender(pageUrl));
  const frameSent = disabledState.nativeMessages.filter((m) => m?.action === "getSiteDisabledState").at(-1);
  check("concurrent site-disabled requests normalize host, coalesce, and bind content senders to sender.url",
    disabledRequests === 2 && sent?.host === "example.com" && frameSent?.host === "coalesce.example" && responses.every((r) => r?.disabled === true));
}

// 5. clearCache races drop pending config and site-disabled lookups.
{
  const pageUrl = "https://clear-race.example/";
  let cfgReqs = 0, siteReqs = 0;
  const stale = deferred(), fresh = deferred(), staleSite = deferred();
  const state = loadBg({ nativeHandler: (m) => m?.payload?.url === pageUrl ? (++cfgReqs === 1 ? stale.promise : fresh.promise) : { payload: makeConfig([], 1) } });
  await settle();
  const staleLookup = initTop(state, pageUrl);
  await settle();
  const clearLookup = state.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  await settle();
  stale.resolve({ payload: makeConfig(["#stale"], 11) });
  await Promise.all([staleLookup, clearLookup]);
  let postResolved = false;
  const postLookup = initTop(state, pageUrl).then(() => { postResolved = true; });
  await settle();
  check("post-clear lookup starts a fresh native request instead of reusing stale completion", !postResolved && cfgReqs === 2);
  fresh.resolve({ payload: makeConfig(["#fresh"], 22) });
  await postLookup;
  check("post-clear lookup applies fresh configuration", hasCss(state, "#fresh"));

  const siteSender = topFrameSender("https://site-race.example/");
  const siteState = loadBg({ nativeHandler: (m) => m?.action === "getSiteDisabledState" ? (++siteReqs === 1 ? staleSite.promise : { disabled: false }) : { payload: makeConfig([], 1) } });
  await settle();
  const staleSiteReq = siteState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, siteSender);
  await settle();
  const clearSiteReq = siteState.onMessage({ action: "wblock:clearCache" }, siteSender);
  await settle();
  let postSiteResolved = false;
  const postSiteReq = siteState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, siteSender);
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
    ["invalid frame throw", async () => { throw new Error("JavaScript execution targeted an invalid frame"); }, null],
    ["permission result error", async () => [{ error: "The extension does not have permission to access this page" }], null],
    ["tab not found result error", async () => [{ error: "Invalid call to scripting.executeScript(). Tab not found." }], null],
    ["invalid frame result error", async () => [{ error: "JavaScript execution targeted an invalid frame" }], null],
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
  const page = vm.createContext({ location: { origin: "https://injection.example" } });
  const installed = [];
  let firstDone = false;
  let ordered;
  let unavailable = true;
  const retryState = loadBg({
    nativeHandler: m => m.action === "getBlockingState"
      ? { disabled: false, paused: false }
      : { payload: makeConfig([], 19, [], scriptlets) },
    executeScript: async (inj) => {
      let res;
      if (inj.func) res = vm.runInContext(`(${inj.func})(...${JSON.stringify(inj.args)})`, page);
      if (inj.files?.includes("scriptlets/set-constant.js")) { await sleep(5); firstDone = true; }
      if (inj.files?.includes("scriptlets/prevent-fetch.js")) ordered ??= firstDone;
      if (unavailable && inj.files?.includes("scriptlets/prevent-fetch.js")) return [{ error: "Script execution target not found" }];
      for (const f of inj.files || []) {
        const name = f.slice("scriptlets/".length, -3);
        for (const args of page.__wbeScriptletCalls?.[name] || []) installed.push([name, ...args]);
        delete page.__wbeScriptletCalls?.[name];
      }
      return [{ result: res }];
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

  {
    const adgBundle = readRepo("wBlock Scripts (iOS)", "Resources", "scriptlets", "adguard.js");
    const adgCtx = vm.createContext({ console, Window: { prototype: { toString: {} } } });
    vm.runInContext(adgBundle, adgCtx);
    const adgLib = adgCtx.wbeAdguardScriptlets;
    const mapMatch = adgBundle.match(/=\{((?:(?:"[^"]+"|[A-Za-z0-9_$-]+):[A-Za-z_$][\w$]*,){50,}[^}]+)\}/);
    const adgNames = mapMatch ? [...mapMatch[1].matchAll(/(?:"([^"]+)"|([A-Za-z0-9_$-]+)):/g)].map((m) => m[1] || m[2]) : [];
    const seenFns = new Set();
    let allReturnNull = adgNames.length > 50;
    for (const name of adgNames) {
      const fn = adgLib?.getScriptletFunction?.(name);
      if (typeof fn !== "function" || seenFns.has(fn)) continue;
      seenFns.add(fn);
      const src = fn.toString();
      if (!/Window\.prototype\.toString\[[^\]]+\]===[^)]+\)return null;/.test(src)
        || !/catch\(([A-Za-z_$][\w$]*)\)\{console\.log\(\1\)\}return null\}$/.test(src)) {
        allReturnNull = false;
        break;
      }
    }
    check("all bundled AdGuard scriptlet functions explicitly return null for Safari executeScript",
      seenFns.size >= 100 && allReturnNull);
    let queueResultType = null;
    const queueState = loadBg({
      executeScript: async (inj) => {
        if (inj.func && inj.args?.length >= 2) {
          const out = vm.runInContext(`(${inj.func})(...${JSON.stringify(inj.args)})`, vm.createContext({ location: { origin: "https://injection.example" } }));
          queueResultType = typeof out;
          return [{ result: out }];
        }
        return [{ result: null }];
      },
    });
    await queueState.onMessage({ action: "wblock:injectScriptlets", scriptlets: [["set-constant", "probe", "1"]] }, sender);
    check("queueScriptletCalls returns a primitive string immune to page prototype pollution", queueResultType === "string");
  }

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
      : { payload: makeConfig(["#other-origin"], 17, [], []) },
  });
  for (const frameUrl of ["about:blank", "about:srcdoc", "blob:https://example.com/00000000-0000-0000-0000-000000000000"]) {
    const r = await blankState.onMessage({ type: "InitContentScript", origin: "https://example.com" }, frameSender(frameUrl, pageUrl));
    check(`${frameUrl} (same-origin) routes through content fallback intact`,
      !!r?.payload && blankState.executed.length === 0 && blankState.cssInserted.length === 0
        && JSON.stringify(r.payload.scriptlets) === JSON.stringify(blankScriptlets)
        && r.payload.css[0] === "#blank-probe" && r.payload.procedural.length === 1);
  }
  const dataFrame = await blankState.onMessage({ type: "InitContentScript", origin: "null" }, frameSender("data:text/html,<p>data</p>", pageUrl));
  const crossBlank = await blankState.onMessage({ type: "InitContentScript", origin: "https://ads.example" }, frameSender("about:blank", pageUrl));
  check("opaque data: and cross-origin about:blank subframes never inherit top-page rules (ANT-2026-ZGDBUIJ4)",
    dataFrame?.disabled === true && !dataFrame?.payload
      && crossBlank?.payload?.css?.[0] === "#other-origin");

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
    await withFakeIDB({}, async (idb7) => {
      const pageUrl = `https://${label}-miss.example/`;
      let cur = inertState;
      const state = loadBg({
        fakeTimers: true,
        nativeHandler: (m) => ({ payload: m?.payload?.url === pageUrl ? makeConfig(cur.disabled || cur.paused ? ["#must-not-run"] : [activeCSS], 23, [], "", cur) : makeConfig([], 23) }),
      });
      const inertResp = await initTop(state, pageUrl);
      await state.timers.advance(1100);
      check(`${label} miss returns inert state without applying or persisting`,
        inertResp?.disabled === inertState.disabled && inertResp?.paused === inertState.paused
          && state.cssInserted.length === 0 && !idb7.getConfigCache()?.entries?.some(([k]) => k === `${pageUrl}#`));
      cur = { disabled: false, paused: false };
      await initTop(state, pageUrl);
      await state.timers.advance(1100);
      check(`${label} recovery fetches and persists active config`,
        hasCss(state, activeCSS) && idb7.getConfigCache()?.entries?.some(([, c]) => c.css.some((s) => String(s).includes(activeCSS))));
    });
  }

  await withFakeIDB({}, async (errIDB) => {
    const errUrl = "https://native-error.example/";
    const errState = loadBg({
      fakeTimers: true,
      nativeHandler: (m) => m?.payload?.url === errUrl
        ? { payload: m.payload, state: "error", error: "native configuration failed" } : { payload: makeConfig([], 25) },
    });
    const errResp = await initTop(errState, errUrl);
    await errState.timers.advance(1100);
    check("native config failure returns error state and never persists",
      errResp?.state === "error" && String(errResp.error).includes("native configuration failed")
        && !errIDB.getConfigCache()?.entries?.some(([k]) => k === `${errUrl}#`));
  });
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
  check("self request succeeds with verified policy identity and omits cookies",
    (await request(sender.url)).responseText === "ok"
      && calls.at(-1)?.options?.credentials === "omit"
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
    const fix = { ...req, message: { action: "setSiteFix", host: "example.com", undo: false } };
    const fixOk = await st.onMessage(fix, popupSender);
    const fixBefore = st.nativeMessages.length;
    const fixDenied = await st.onMessage(fix, s7);
    check(`[${label}] popup relay allows a site fix only from popup`, fixOk.ok && !fixDenied.ok && st.nativeMessages.length === fixBefore);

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

for (const [label, filePath] of BACKGROUND_FILES) {
  let lookups = 0, validations = 0;
  const state = { disabled: false, paused: false, engineTimestamp: 42, cosmeticFiltering: true };
  const bg = loadBg({ source: readFileSync(filePath, "utf8"), fakeTimers: true, nativeHandler(m) {
    if (m.action === "getBlockingState") { validations++; return { ...state }; }
    if (m.payload?.url) lookups++;
    return { payload: makeConfig([], state.engineTimestamp, [], [], { ...state, urlScoped: state.engineTimestamp > 42 }) };
  } });
  const visit = path => bg.onMessage({ type: "InitContentScript" }, topFrameSender("https://cache.example/" + path));
  await visit("a");
  await visit("b");
  await bg.timers.advance(6000);
  await visit("c");
  await visit("d");
  check(label + " shares host rules and renews freshness with one state check", lookups === 1 && validations === 1);
  await bg.timers.advance(6000);
  state.engineTimestamp++;
  await visit("e#one");
  check(label + " reloads changed engine", lookups === 2);
  await bg.timers.advance(6000);
  state.cosmeticFiltering = false;
  await visit("e#one");
  await visit("e#two");
  check(label + " reloads changed cosmetics and keeps URL fragments distinct", lookups === 4);
}

// 12. Bounded configuration retention (both extension-src & minified bundle).
for (const [label, filePath] of BACKGROUND_FILES) {
  await withFakeIDB({}, async (idb12) => {
    const maps = [];
    class ObservedMap extends Map { constructor(...a) { super(...a); maps.push(this); } }
    let nativeActive = 0, listenerCount = 0, revision = 1;
    const state = loadBg({
      source: readFileSync(filePath, "utf8"), cloneStorage: true, fakeTimers: true, MapImpl: ObservedMap,
      onListenerAdd: () => { listenerCount += 1; },
      nativeHandler: async (req) => {
        nativeActive += 1; await Promise.resolve(); nativeActive -= 1;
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
        if (i > 0 && i % 40 === 0) await state.timers.advance(5100);
        await Promise.all(Array.from({ length: 8 }, (_, f) => nav(i + f, f)));
      }
      if (retained().length !== 128) allBounded = false;
    }
    check(`[${label}] cache retention stays bounded at 128 with zero listener/promise leaks`,
      allBounded && listenerCount === initialListeners && nativeActive === 0
        && maps.every((m) => [...m.values()].every((v) => !(v instanceof Promise)))
        && retained().some((v) => v.css[0].includes("/navigation/1023:"))
        && !retained().some((v) => v.css[0].includes("/navigation/0:")) && state.timers.count() <= 1);
    await state.timers.advance(1100);
    const persisted = idb12.getConfigCache();
    check(`[${label}] debounced persist stores <=40 top-frame entries in IndexedDB and clears timer`,
      persisted.entries.length <= 40 && persisted.entries.every(([k]) => k.endsWith("#")) && state.timers.count() === 0);
    revision += 1; await state.timers.advance(5100); await nav("new-engine");
    check(`[${label}] engine change discards old configs`, retained().length === 1);
    await state.onMessage({ action: "wblock:clearCache" }, { url: "https://retention.example/", frameId: 0, tab: { id: 7 } });
    check(`[${label}] clearCache drops all retained payloads`, retained().length === 0);
  });
}

// 13. Frame style chunking & --wblock-frame-styles marker placement (both extension-src & minified bundle).
{
  const CSS_RULES_PER_INSERT = 1000, PAGE = "https://example.test/page", MARKER = "--wblock-frame-styles";
  const selectors = [...Array.from({ length: CSS_RULES_PER_INSERT - 1 }, (_, i) => `.filler-${i}`), ".ad-slot-0", ".ad-slot-1"];
  const sender = topFrameSender(PAGE), hasMarker = (i) => i.css.includes(MARKER);

  for (const [label, filePath] of BACKGROUND_FILES) {
    const source = readFileSync(filePath, "utf8");
    const runFrame = ({ config = makeConfig(selectors, 1, [], [], { styles: [], disabled: false, paused: false }), failWhen = () => null, tabUrl = PAGE } = {}) => {
      const attempts = [], applied = [];
      const h = loadBg({
        source, tabs: [{ id: 7, url: tabUrl }], tabsGet: (id) => ({ id, url: tabUrl }),
        nativeHandler: (m) => { if (m?.type === "InitContentScript") { if (config instanceof Error) throw config; return { payload: config }; } },
        insertCSS: async (inj) => { attempts.push(inj); const err = failWhen(inj); if (err) throw new Error(err); applied.push(inj); },
      });
      return { h, attempts, applied, restore: () => h.onMessage({ action: "wblock:restoreFrameStyles" }, sender) };
    };

    for (const needle of [".filler-0 {", ".ad-slot-1 {"]) {
      const s = runFrame({ failWhen: (i) => (i.css.includes(needle) ? "chunk rejected" : null) });
      check(`[${label}] rejected chunk (${needle}) reports error and omits marker`, (await s.restore()).state === "error" && s.applied.filter(hasMarker).length === 0);
    }

    let failing = true;
    const retry = runFrame({ failWhen: (i) => (failing && i.css.includes(".ad-slot-1 {") ? "chunk rejected" : null) });
    await retry.restore(); failing = false;
    const retried = await retry.restore();
    check(`[${label}] retry after failed chunk applies second chunk and ends with marker`,
      retried.restored === true && retried.state === "applied" && hasMarker(retry.applied.at(-1)) && retry.applied.some((i) => i.css.includes(".ad-slot-1 {")));

    const ok = runFrame();
    check(`[${label}] 1001 rules split into 2 chunks with marker riding last`,
      (await ok.restore()).state === "applied" && ok.applied.length === 2 && ok.applied.filter(hasMarker).length === 1
        && hasMarker(ok.applied[1]) && ok.applied.every((i) => i.css.split("\n").length <= CSS_RULES_PER_INSERT));

    const exact = runFrame({ config: makeConfig(selectors.slice(0, CSS_RULES_PER_INSERT), 1, [], [], { styles: [], disabled: false, paused: false }) });
    check(`[${label}] exact 1000 rules places marker in its own second call`,
      (await exact.restore()).state === "applied" && exact.applied.length === 2 && !exact.applied[1].css.includes("display: none")
        && exact.applied.every((i) => i.css.split("\n").length <= CSS_RULES_PER_INSERT));

    failing = true;
    const loadThenRestore = runFrame({ failWhen: (i) => (failing && i.css.includes(".ad-slot-1 {") ? "chunk rejected" : null) });
    const lr = await loadThenRestore.h.onMessage({ type: "InitContentScript", includeUserScripts: false }, sender);
    failing = false;
    check(`[${label}] failed page load omits marker and subsequent restore completes`,
      lr?.state !== "error" && (await loadThenRestore.restore()).state === "applied" && loadThenRestore.applied.filter(hasMarker).length === 1);

    for (const [name, opts, pred] of [
      ["skipped target", { failWhen: () => "Tab not found" }, (r, s) => r.restored !== true && r.state === "skipped" && s.applied.filter(hasMarker).length === 0],
      ["empty CSS", { config: makeConfig([], 1, [], [], { styles: [], disabled: false, paused: false }) }, (r, s) => s.attempts.length === 0 && r.state === "empty"],
      ["disabled site", { config: makeConfig(selectors, 1, [], [], { styles: [], disabled: true, paused: false }) }, (r, s) => s.attempts.length === 0 && r.state !== "error"],
      ["native lookup error", { config: new Error("native unavailable") }, (r, s) => s.attempts.length === 0 && r.state === "error"],
      ["stale top URL", { tabUrl: "https://example.test/other" }, (r, s) => s.attempts.length === 0 && r.state === "stale"],
    ]) {
      const s = runFrame(opts);
      check(`[${label}] frame restore ${name}`, pred(await s.restore(), s));
    }
  }
}

// 14. Scanner hardening: navigation origin guard, forged scriptlet filter, warm-scriptlet privacy/path-scope,
//     per-tab native rate meter, cache key length/collision bounds, pull GM stream, zapper IDB + USER sheet + sender binding.
{
  // ANT-2026-983PWUM1: navigated frame origin probe fails closed before insertCSS
  const navBg = loadBg({ nativeHandler: () => ({ payload: makeConfig(["#nav-ad"], 1) }) });
  navBg.setFrameOrigin(7, 0, "https://second.example");
  const navRes = await new Promise((resolve) => navBg.messageListener({ action: "wblock:restoreFrameStyles" }, topFrameSender("https://first.example/"), resolve));
  check("origin mismatch fails closed in insertFrameStyles (983PWUM1)",
    navRes?.state === "stale" && navBg.cssInserted.length === 0 && typeof navBg.onMessage === "function");

  // ANT-2026-I2GCIG5V: queued.result cannot inject arbitrary extension files outside requested ubo scriptlets
  const injFiles = [];
  const scBg = loadBg({
    nativeHandler: () => ({ payload: makeConfig([], 2, [], [["set-constant", "a", "1"]]) }),
    executeScript: async (inj) => inj.func ? [{ result: ["set-constant", "../background"] }] : (inj.files && injFiles.push(...inj.files), [{}]),
  });
  await initTop(scBg, "https://scriptlet.example/");
  check("runScriptlets filters queued.result to requested uBO scriptlet names (I2GCIG5V)", injFiles.length === 1 && injFiles[0] === "scriptlets/set-constant.js");

  // ANT-2026-F9F6XXE7 & ANT-2026-QFA72UZO: warm scriptlets use allFrames:false, unregister stale allFrames:true, skip incognito, enforce hostWide/url
  const warmBg = loadBg({
    initialRegisteredScripts: [{ id: "wblock-early-https-old.example", js: ["early/warm-scriptlets.js"], matches: ["https://old.example/*"], allFrames: true }],
    nativeHandler: () => ({ payload: makeConfig([], 3, [], [["set-constant", "x", "1"]], { scriptlets_host_wide: false }) }),
  });
  await warmBg.onMessage({ type: "InitContentScript" }, { url: "https://private.example/", frameId: 0, tab: { id: 8, url: "https://private.example/", incognito: true } });
  await initTop(warmBg, "https://public.example/page");
  await settle(20);
  const regPublic = warmBg.getRegistered().find((s) => s.id === "wblock-early-https-public.example");
  const warmSrc = readRepo("wBlock Scripts (iOS)", "Resources", "early", "warm-scriptlets.js");
  const runWarm = (hostWide, href) => {
    const entry = { exp: Date.now() + 60000, url: "https://public.example/a", hostWide, calls: [["set-constant", "x", "1"]] };
    const ctx = vm.createContext({ location: { hostname: "public.example", pathname: new URL(href).pathname, href }, localStorage: { getItem: () => JSON.stringify(entry) }, Date, Set, Symbol, Object, Array, JSON });
    ctx.globalThis = ctx;
    vm.runInContext(warmSrc, ctx);
    return Object.keys(ctx.__wbeScriptletCalls || {}).length;
  };
  check("warm scriptlets stay top-frame, skip incognito, drop stale allFrames:true, and honor hostWide (F9F6XXE7/QFA72UZO)",
    regPublic?.allFrames === false && !warmBg.getRegistered().some((s) => s.id === "wblock-early-https-old.example")
      && !warmBg.getRegistered().some((s) => s.id === "wblock-early-https-private.example")
      && runWarm(false, "https://public.example/b") === 0 && runWarm(false, "https://public.example/a") === 1 && runWarm(true, "https://public.example/b") === 1);

  // Generic scriptlets run in MAIN world without claiming warm-origin slots or writing localStorage
  for (const [label, source] of [["source", canonicalSource], ["bundle", bundleSource]]) {
    const warmArgs = [], mixedFiles = [];
    const byUrl = {
      "https://kept.example/": makeConfig([], 3, [], [["set-constant", "k", "1"]]),
      "https://generic-only.example/": makeConfig([], 3, [], [["prevent-clipboard-write", "x"]], { generic_scriptlets: [0] }),
      "https://mixed.example/": makeConfig([], 3, [], [["prevent-clipboard-write", "x"], ["set-constant", "y", "1"]], { generic_scriptlets: [0] }),
    };
    const genBg = loadBg({
      source, nativeHandler: (m) => (byUrl[m.payload?.url] ? { payload: byUrl[m.payload.url] } : undefined),
      executeScript: async (inj) => (inj.func && warmArgs.push(inj.args?.[2]), inj.files && mixedFiles.push(...inj.files), [{ result: "prevent-clipboard-write\nset-constant" }]),
    });
    await initTop(genBg, "https://kept.example/"); await initTop(genBg, "https://generic-only.example/"); await settle(20);
    const regAfterGeneric = genBg.getRegistered().map((s) => s.id);
    await initTop(genBg, "https://mixed.example/"); await settle(20);
    const regMixed = genBg.getRegistered().find((s) => s.id === "wblock-early-https-mixed.example");
    await genBg.onMessage({ action: "wblock:injectScriptlets", scriptlets: [["prevent-clipboard-write", "x"]] }, topFrameSender("https://mixed.example/"));
    await settle(20);
    const regAfterRetry = genBg.getRegistered().find((s) => s.id === "wblock-early-https-mixed.example");
    check(`[${label}] generic scriptlets skip warm registration and localStorage writes without evicting specific origins`,
      JSON.stringify(regAfterGeneric) === '["wblock-early-https-kept.example"]' && warmArgs[1] === null
        && mixedFiles.includes("scriptlets/prevent-clipboard-write.js")
        && JSON.stringify(regMixed?.js) === '["early/warm-scriptlets.js","scriptlets/set-constant.js"]'
        && warmArgs[2]?.calls?.length === 1 && warmArgs[2].calls[0][0] === "set-constant"
        && JSON.stringify(regAfterRetry?.js) === '["early/warm-scriptlets.js","scriptlets/set-constant.js"]'
        && warmArgs[3]?.calls?.length === 1 && warmArgs[3].calls[0][0] === "set-constant");
  }

  // ANT-2026-NDJYJUBO & ANT-2026-B5LWG8A0: per-tab native turn limit & >8192 char URL uncached
  let floodHits = 0, limitedCount = 0;
  const floodBg = loadBg({ fakeTimers: true, nativeHandler: (m) => { if (m.payload?.url) floodHits += 1; return { payload: makeConfig([], 4) }; } });
  await settle();
  floodHits = 0;
  for (let i = 0; i < 60; i += 1) {
    if ((await floodBg.onMessage({ type: "InitContentScript" }, { url: `https://flood.example/${i}`, frameId: 0, tab: { id: 9, url: `https://flood.example/${i}` } }))?.state === "error") limitedCount += 1;
  }
  const otherTabOk = await floodBg.onMessage({ type: "InitContentScript" }, { url: "https://victim.example/", frameId: 0, tab: { id: 10, url: "https://victim.example/" } });
  const longUrl = "https://long.example/" + "a".repeat(9000), hitsBeforeLong = floodHits;
  await floodBg.onMessage({ type: "InitContentScript" }, { url: longUrl, frameId: 0, tab: { id: 11, url: longUrl } });
  await floodBg.onMessage({ type: "InitContentScript" }, { url: longUrl, frameId: 0, tab: { id: 11, url: longUrl } });
  check("per-tab native meter caps floods without starving other tabs and skips caching >8KB keys (NDJYJUBO/B5LWG8A0)",
    limitedCount >= 10 && otherTabOk?.state !== "error" && floodHits === hitsBeforeLong + 2);

  // ANT-2026-ZS92NNII & ANT-2026-O94YE4IC: pull-based GM stream bound to sender tab/frame
  const enc = new TextEncoder();
  const streamBg = loadBg({
    nativeHandler: (m) => (m.action === "getUserScriptRequestPolicy" ? { ok: true, connect: ["*"] } : undefined),
    fetchImpl: async () => ({
      status: 200, statusText: "OK", url: "https://api.example/s", headers: new Headers(),
      body: new ReadableStream({ start(c) { c.enqueue(enc.encode("data: first\n")); c.enqueue(enc.encode("data: second\r\n")); c.close(); } }),
    }),
  });
  const sA = { tab: { id: 7 }, frameId: 0, url: "https://app.example/" }, sB = { tab: { id: 8 }, frameId: 0, url: "https://other.example/" };
  const opened = await streamBg.onMessage({ action: "gmXmlhttpRequest", scriptId: "s1", url: "https://api.example/s", portName: "p1" }, sA);
  const wrongReader = await streamBg.onMessage({ action: "gmXmlhttpRequestStreamRead", streamId: opened.streamId }, sB);
  const chunks = [];
  for (let i = 0; i < 5; i += 1) {
    const batch = await streamBg.onMessage({ action: "gmXmlhttpRequestStreamRead", streamId: opened.streamId }, sA);
    chunks.push(...(batch.messages || []));
    if (batch.done) break;
  }
  check("GM stream uses sender-bound pull reads without tabs.sendMessage push leaks (ZS92NNII/O94YE4IC)",
    typeof opened.streamId === "string" && wrongReader.done === true && wrongReader.messages.length === 0
      && JSON.stringify(chunks) === '["first","second","[DONE]"]' && streamBg.tabMessages.length === 0);

  // ANT-2026-XS8L7XIZ, C0URB1PZ, H74E7CD9, TDXHDR1A: sender binding on zapper/menu, USER CSS setStyles, no rules:[] on error
  const secBg = loadBg({ nativeHandler: (m) => m.action === "syncZapperRules" ? { ok: false, error: "busy" } : undefined });
  const crossMenu = await secBg.onMessage({ action: "wblock:menu:getCommands", tabId: 7 }, sA);
  const crossZapper = await secBg.onMessage({ action: "wblock:zapper:syncRules", hostname: "bank.example", rules: [".x"] }, sA);
  const lastSync = secBg.nativeMessages.filter((m) => m.action === "syncZapperRules").at(-1);
  const styled = await secBg.onMessage({ action: "wblock:zapper:setStyles", selectors: [".ad", "x{color:red}"] }, sA);
  check("menu requires popup sender, zapper binds content host, errors omit rules:[], and setStyles inserts sanitized USER CSS",
    crossMenu.ok === false && lastSync?.hostname === "app.example" && crossZapper.ok === false && !("rules" in crossZapper)
      && styled.ok === true && secBg.cssInserted.some((i) => i.origin === "USER" && i.css === ".ad { display: none !important; }"));

  // WebKit bug 262491: subframe CSS must never call scripting.insertCSS (which leaks into the top frame and breaks #@# exceptions)
  const subBg = loadBg({
    nativeHandler: (m) => m?.type === "InitContentScript"
      ? { payload: makeConfig([".ad_banner"], 1, [], [], { styles: [".promo { opacity: 0 !important; }"] }) }
      : undefined,
  });
  const subSender = { tab: { id: 7, url: "https://m.clien.net/service/board/park/19310889" }, frameId: 42, url: "https://platform.twitter.com/widgets/widget_iframe.html" };
  const subInit = await subBg.onMessage({ type: "InitContentScript", includeUserScripts: false }, subSender);
  const subRestore = await subBg.onMessage({ action: "wblock:restoreFrameStyles" }, subSender);
  const subZapper = await subBg.onMessage({ action: "wblock:zapper:setStyles", selectors: [".ad_banner"] }, subSender);
  check("subframe Init/restore/zapper never call insertCSS and return subframe styles in payload",
    subBg.cssInserted.length === 0
      && JSON.stringify(subInit?.payload?.css) === '[".ad_banner"]'
      && JSON.stringify(subInit?.payload?.styles) === '[".promo { opacity: 0 !important; }"]'
      && subRestore?.restored === false && subRestore?.state === "invalid"
      && subZapper?.ok === false);
}

// 14. Invalidation races in both the source and the shipping bundle.
for (const [label, source] of [["source", canonicalSource], ["bundle", bundleSource]]) {
  // (a) Full-list zapper sync must not clear a newer concurrent local edit or overwrite it with native's stale list.
  const clearReply = deferred();
  const zapperBg = makeBackgroundHarness({
    source,
    tabs: [{ id: 7 }],
    nativeHandler: (m) => {
      if (m.action === "syncZapperRules") {
        if (m.rules?.length === 0) return clearReply.promise;
        return { ok: false, error: "offline" };
      }
      if (m.action === "getZapperRules") return { ok: true, rules: [], inheritedRules: [], disabled: false };
      return undefined;
    },
  });
  const popupSender = { origin: "null" };
  const zapSender = { tab: { id: 7, url: "https://z.example/" }, frameId: 0, url: "https://z.example/" };
  const clearInFlight = zapperBg.onMessage(
    { action: "wblock:popup:nativeMessage", message: { action: "syncZapperRules", hostname: "z.example", rules: [] } },
    popupSender
  );
  await settle();
  await zapperBg.onMessage(
    { action: "wblock:zapper:syncRules", hostname: "z.example", rules: [".kept"], added: [".kept"], removed: [] },
    zapSender
  );
  clearReply.resolve({ ok: true, rules: [] });
  await clearInFlight;
  const afterRace = await zapperBg.onMessage({ action: "wblock:zapper:getRules", hostname: "z.example" }, zapSender);
  check("[" + label + "] full-list zapper sync does not wipe a concurrent pending local edit",
    Array.isArray(afterRace?.rules) && afterRace.rules.includes(".kept"));

  // (b) Delayed wblock:injectScriptlets and wblock:injectProcedural retries must abort when site is disabled/paused.
  const siteDisabled = true;
  let injectedCalls = 0;
  const retryGuardBg = makeBackgroundHarness({
    source,
    tabs: [{ id: 7, url: "https://off.example/" }],
    executeScript: async () => { injectedCalls += 1; return [{ result: "" }]; },
    nativeHandler: (m) => (m.action === "getBlockingState" ? { disabled: siteDisabled, paused: false } : undefined),
  });
  const offSender = { tab: { id: 7, url: "https://off.example/" }, frameId: 0, url: "https://off.example/" };
  const scRetry = await retryGuardBg.onMessage({ action: "wblock:injectScriptlets", scriptlets: [["set-constant", "x", "1"]] }, offSender);
  const prRetry = await retryGuardBg.onMessage({ action: "wblock:injectProcedural", procedural: ['{"selector":[{"type":"css","arg":"div"}]}'] }, offSender);
  await settle();
  check("[" + label + "] delayed scriptlet/procedural retries do not inject or warm-cache while site is disabled",
    scRetry?.injected === false && prRetry?.injected === false && injectedCalls === 0
      && !retryGuardBg.getRegistered().some((s) => s.id === "wblock-early-https-off.example"));

  // (c) Timed-out popup site toggle still clears warm scriptlet/procedural caches; getPopupState does not force DNR sync.
  let dnrReads = 0;
  const timeoutBg = makeBackgroundHarness({
    source,
    tabs: [{ id: 7, url: "https://slow.example/" }],
    removeParamHandler: () => {
      dnrReads += 1;
      return { ok: true, version: "v1", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
    },
    nativeHandler: (m) => {
      if (m.action === "setSiteFilterDisabledState") return Promise.reject(new Error("Native message timed out: setSiteFilterDisabledState"));
      if (m.action === "getDynamicScriptsState") return { userScriptsActive: false, zapperActive: false, filtersPaused: false };
      if (m.action === "getPopupState") return { ok: true, pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false } };
      if (m.type === "InitContentScript") {
        return {
          payload: makeConfig([], 1, ['{"selector":[{"type":"css","arg":"div"}]}'], [["set-constant", "slowProbe", "1"]]),
        };
      }
      return undefined;
    },
  });
  await settle();
  await timeoutBg.onMessage(
    { type: "InitContentScript" },
    { tab: { id: 7, url: "https://slow.example/" }, frameId: 0, url: "https://slow.example/" }
  );
  await settle();
  const hadWarmBefore = timeoutBg.getRegistered().some((s) => s.id === "wblock-early-https-slow.example")
    && timeoutBg.getRegistered().some((s) => s.id === "wblock-procedural-https-slow.example");
  const dnrBeforePopup = dnrReads;
  await timeoutBg.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "getPopupState", host: "slow.example", url: "https://slow.example/" } }, popupSender);
  await settle();
  const dnrForcedOnPopup = dnrReads > dnrBeforePopup;
  const timedOut = await timeoutBg.onMessage(
    { action: "wblock:popup:nativeMessage", message: { action: "setSiteFilterDisabledState", host: "slow.example", disabled: true } },
    popupSender
  );
  await settle();
  check("[" + label + "] timed-out popup toggle clears warm caches and getPopupState respects DNR throttle",
    hadWarmBefore && timedOut?.ok === false
      && !timeoutBg.getRegistered().some((s) => s.id.startsWith("wblock-early-") || s.id.startsWith("wblock-procedural-"))
      && !dnrForcedOnPopup);
}

suite.finish();
