// Tests for the background script's persistent configuration cache and
// native host warm-up (cold-start fix for first-load-unprotected reports).
//
// Loads the real bundle from "wBlock Scripts (iOS)/Resources/background.js"
// with a stubbed `browser` API and drives the registered onMessage listener.
//
// Run: node scripts/test_background_config_cache.mjs

import { readFileSync } from "node:fs";
import { runtimeMessageListener } from "./helpers/runtime-message.mjs";
import assert from "node:assert/strict";
import vm from "node:vm";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const bundlePath = path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "background.js");
const bundleSource = readFileSync(bundlePath, "utf8");
const canonicalSource = readFileSync(path.join(repoRoot, "extension-src", "background.js"), "utf8");

const CACHE_KEY = "wblockConfigCacheV2";
const DOCUMENT_START_SCRIPT_CACHE_KEY = "wblockDocumentStartScriptCacheV1";
const WARMUP_URL = "https://warmup.wblock.invalid/";

let failures = 0;
const check = (name, condition) => {
  if (condition) {
    console.log(`PASS: ${name}`);
  } else {
    failures += 1;
    console.error(`FAIL: ${name}`);
  }
};

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

const makeConfig = (css, engineTimestamp, procedural = [], scriptlets = [], state = {}) => ({
  css,
  procedural,
  scriptlets,
  engineTimestamp,
  ...state
});

// Loads the bundle with a fresh browser stub.
// nativeHandler receives every sendNativeMessage payload and returns the
// response (or a never-resolving promise to simulate a hung native host).
const loadBackground = ({
  storage = {},
  nativeHandler,
  executeScript = async () => [{}],
  fetchImpl = globalThis.fetch,
  source = bundleSource,
  dynamicRules = [],
  sessionRules = [],
  dnrLimit = 30000,
  dnrRegexSupported = async () => ({ isSupported: true }),
  dnrUpdateHandler = async () => {},
  removeParamHandler = null,
  tabMessageHandler = async () => ({}),
}) => {
  const state = {
    storage,
    nativeMessages: [],
    cssInserted: [],
    executed: [],
    onMessage: null,
    nativePortMessage: null,
    tabQueries: 0,
    tabMessages: [],
    dnrUpdates: []
  };

  const defaultNative = async message => {
    if (message && message.action === "getRemoveParamDNRRules") {
      if (removeParamHandler) return removeParamHandler(message);
      return { ok: true, version: "test", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
    }
    return nativeHandler(message);
  };

  const listenerStub = { addListener: () => {} };
  const browser = {
    runtime: {
      getURL: relative => `safari-web-extension://test/${relative}`,
      sendNativeMessage: (_appId, message) => {
        state.nativeMessages.push(message);
        return defaultNative(message);
      },
      onMessage: { addListener: fn => {
        state.messageListener = fn;
        state.onMessage = runtimeMessageListener(fn);
      } },
      connectNative: () => ({
        onMessage: { addListener: fn => { state.nativePortMessage = fn; } },
        onDisconnect: { addListener: () => {} }
      }),
      onInstalled: listenerStub,
      onStartup: listenerStub
    },
    storage: {
      local: {
        get: async key => {
          if (typeof key === "string") {
            return Object.hasOwn(state.storage, key) ? { [key]: state.storage[key] } : {};
          }
          return { ...state.storage };
        },
        set: async items => { Object.assign(state.storage, items); },
        remove: async key => { delete state.storage[key]; }
      }
    },
    tabs: {
      query: async () => { state.tabQueries += 1; return [{ id: 7 }]; },
      get: async () => ({}),
      sendMessage: async (tabId, message) => {
        state.tabMessages.push({ tabId, message });
        return tabMessageHandler(tabId, message);
      },
      onUpdated: { addListener: fn => { state.onTabUpdated = fn; } },
      onActivated: listenerStub,
      onCreated: listenerStub,
      onRemoved: listenerStub
    },
    scripting: {
      executeScript: async injection => {
        state.executed.push(injection);
        return executeScript(injection);
      },
      insertCSS: async injection => { state.cssInserted.push(injection); }
    },
    declarativeNetRequest: {
      ...(dnrLimit == null ? {} : { MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES: dnrLimit }),
      isRegexSupported: dnrRegexSupported,
      getDynamicRules: async () => dynamicRules,
      getSessionRules: async () => sessionRules,
      updateDynamicRules: async update => {
        state.dnrUpdates.push(update);
        await dnrUpdateHandler(update);
        const removed = new Set(update.removeRuleIds || []);
        dynamicRules = dynamicRules.filter(rule => !removed.has(rule.id)).concat(update.addRules || []);
      }
    },
    i18n: { getMessage: () => "" }
  };

  const run = new Function("browser", "window", "self", "fetch", source);
  run(browser, globalThis, globalThis, fetchImpl);
  if (typeof state.onMessage !== "function") {
    throw new Error("background bundle did not register an onMessage listener");
  }
  return state;
};

const topFrameSender = url => ({ url, frameId: 0, tab: { id: 7, url } });

// The browser's sender metadata, never content-supplied fields, binds native relays.
{
  const actions = ['getUserScripts', 'validateUserScriptExecutions', 'getUserScriptContentChunk',
    'getUserScriptResourceChunk', 'setUserScriptStorageValue', 'deleteUserScriptStorageValue'];
  for (const action of actions) {
    const state = loadBackground({nativeHandler: async () => ({ok:true, userScripts:[]})});
    const actualURL = 'https://actual.example/frame';
    await state.onMessage({action, scriptId:'selected', url:'https://forged.example/',
      pageURL:'https://forged.example/', isTopFrame:true, key:'key', rawValue:'true',
      chunkIndex:0, chunkSize:100, payloadRevision:0, resourceName:'resource',
      scripts:[{scriptId:'selected', payloadRevision:9, contentDigest:'abc', url:'https://forged.example/', isTopFrame:true}]},
      {url:actualURL, frameId:3, tab:{id:7, url:'https://top.example/'}});
    const forwarded = state.nativeMessages.find(message => message.action === action);
    assert.ok(forwarded, `${action} reaches native with a verified frame`);
    assert.equal(forwarded.pageURL ?? forwarded.url, actualURL, `${action} ignores forged site`);
    assert.equal(forwarded.isTopFrame, false, `${action} ignores forged top-frame status`);
    if (action === 'validateUserScriptExecutions') {
      assert.deepEqual(forwarded.scripts, [{scriptId:'selected', payloadRevision:9, contentDigest:'abc'}]);
    }
    for (const sender of [{}, {url:actualURL,tab:{id:7}}, {url:actualURL,frameId:-1,tab:{id:7}},
      {url:'data:text/html,forged',frameId:0,tab:{id:7}}]) {
      const before = state.nativeMessages.filter(message => message.action === action).length;
      const result = await state.onMessage({action,scriptId:'selected',url:actualURL},sender);
      assert.equal(result.ok, false, `${action} rejects missing or invalid frame authority`);
      assert.equal(state.nativeMessages.filter(message => message.action === action).length,before);
    }
  }
  console.log('PASS: native userscript relays use authenticated frame/site metadata');
}

const frameSender = (url, topUrl, frameId = 1) => ({ url, frameId, tab: { id: 7, url: topUrl } });

// Startup combines matching for the authenticated frame with its configuration.
{
  const state = loadBackground({ nativeHandler: async message => ({
    payload: makeConfig([], 1, [], [], { disabled:false, paused:false }),
    userScripts: [{id:'matched', content:message.payload?.url}],
  }) });
  await sleep(20);
  const before = state.nativeMessages.length;
  const url = 'https://frame.example/matched';
  const result = await state.onMessage({type:'InitContentScript', includeUserScripts:true,
    url:'https://forged.example/', isTopFrame:true}, frameSender(url, 'https://top.example/'));
  check('combined startup returns scripts matched to the frame URL', result.userScripts?.[0]?.content === url);
  const calls = state.nativeMessages.slice(before).filter(m => m.type === 'InitContentScript');
  check('combined startup uses one native request with verified frame authority',
    calls.length === 1 && calls[0].url === url && calls[0].isTopFrame === false);
}

// Empty startup reuse is URL-specific and ends on native settings invalidation.
{
  let reads = 0;
  const state = loadBackground({nativeHandler: async message => {
    if (message.includeUserScripts) reads++;
    return {payload:makeConfig([], 1, [], [], {disabled:false,paused:false}), userScripts:[]};
  }});
  await sleep(20);
  const init = url => state.onMessage({type:'InitContentScript',includeUserScripts:true}, frameSender(url,'https://top.example/'));
  await init('https://frame.example/one'); await init('https://frame.example/one');
  check('empty startup shares one native reply for the same frame URL', reads === 1);
  await init('https://frame.example/two');
  check('startup never reuses another path matching result', reads === 2);
  state.nativePortMessage({action:'wblock:userscriptsChanged'});
  await init('https://frame.example/one');
  check('native settings invalidation expires empty startup replies', reads === 3);
}

// Turning wBlock off for a site covers its whole tab, as Safari's if-domain
// and uBO's per-site switch do, so a cached third-party frame config is not
// applied inside a disabled site.
{
  let disabledSite = "";
  const state = loadBackground({ nativeHandler: async message => {
    if (message.action === "getBlockingState") return { disabled: message.host === disabledSite, paused: false };
    return { payload: makeConfig(["#frame-ad"], 1, [], [], { disabled: false, paused: false }) };
  } });
  await sleep(20);
  const sender = frameSender("https://player.example/embed", "https://news.example/");
  await state.onMessage({ type: "InitContentScript" }, sender);
  disabledSite = "news.example";
  state.nativePortMessage({ action: "wblock:siteDisabledChanged" });
  const before = state.cssInserted.length;
  const result = await state.onMessage({ type: "InitContentScript" }, sender);
  check("cached frame config follows its tab's site state", result.disabled === true && state.cssInserted.length === before);
}

// Scenario A: persisted cache serves a top-frame config instantly while the
// native host hangs (cold start after Safari relaunch).
{
  const pageUrl = "https://example.com/";
  const state = loadBackground({
    storage: {
      [CACHE_KEY]: {
        schemaVersion: 2,
        engineTimestamp: 111,
        entries: [[`${pageUrl}#`, makeConfig(["#ad-banner"], 111)]]
      }
    },
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        return { disabled: false, paused: false };
      }
      const url = message && message.payload ? message.payload.url : "";
      if (url === WARMUP_URL) {
        return { payload: makeConfig([], 111) };
      }
      return new Promise(() => {}); // hang: native host never answers
    }
  });

  await sleep(50); // let hydration + warm-up settle

  const warmupSeen = state.nativeMessages.some(m => m && m.payload && m.payload.url === WARMUP_URL);
  check("warm-up lookup is sent to the native host at startup", warmupSeen);

  let resolved = false;
  const dispatch = Promise.resolve(
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl))
  ).then(() => { resolved = true; });
  await Promise.race([dispatch, sleep(500)]);
  check("hydrated cache answers while the native host hangs", resolved);
  check(
    "cached CSS is applied to the tab",
    state.cssInserted.some(injection => String(injection.css).includes("#ad-banner"))
  );
}

// Scenario B: a newer engineTimestamp from the warm-up drops stale persisted
// entries, fresh config is fetched natively and re-persisted (without the
// warm-up key, capped LRU slice).
{
  const pageUrl = "https://example.com/";
  const state = loadBackground({
    storage: {
      [CACHE_KEY]: {
        schemaVersion: 2,
        engineTimestamp: 111,
        entries: [[`${pageUrl}#`, makeConfig(["#stale"], 111)]]
      }
    },
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        return { disabled: false, paused: false };
      }
      const url = message && message.payload ? message.payload.url : "";
      if (url === WARMUP_URL) {
        return { payload: makeConfig([], 222) };
      }
      if (url === pageUrl) {
        return { payload: makeConfig(["#fresh"], 222) };
      }
      return { payload: makeConfig([], 222) };
    }
  });

  await sleep(50);
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));

  const lookedUpPage = state.nativeMessages.some(m => m && m.payload && m.payload.url === pageUrl);
  check("engine update invalidates persisted entries (native lookup happens)", lookedUpPage);
  check(
    "fresh CSS is applied after invalidation",
    state.cssInserted.some(injection => String(injection.css).includes("#fresh"))
  );
  check(
    "stale CSS is not applied after invalidation",
    !state.cssInserted.some(injection => String(injection.css).includes("#stale"))
  );

  await sleep(1200); // wait for the debounced persist
  const persisted = state.storage[CACHE_KEY];
  check("cache is re-persisted with the new engineTimestamp", persisted && persisted.engineTimestamp === 222);
  check(
    "persisted entries contain the fresh top-frame config",
    persisted && persisted.entries.some(([key]) => key === `${pageUrl}#`)
  );
  check(
    "warm-up lookup is not persisted",
    persisted && !persisted.entries.some(([key]) => key.startsWith(WARMUP_URL))
  );
  check(
    "persisted slice respects the entry cap",
    persisted && persisted.entries.length <= 40
  );

  // Scenario C: wblock:clearCache also clears the persisted cache.
  const response = await state.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  check("clearCache acknowledges", response && response.ok === true);
  check("clearCache removes the persisted cache", !Object.hasOwn(state.storage, CACHE_KEY));
}

// Scenario D: empty storage (first run) — lookup falls through to native.
{
  const pageUrl = "https://example.org/";
  const state = loadBackground({
    storage: {},
    nativeHandler: message => {
      const url = message && message.payload ? message.payload.url : "";
      if (url === pageUrl) {
        return { payload: makeConfig(["#first-run"], 5) };
      }
      return { payload: makeConfig([], 5) };
    }
  });

  await sleep(50);
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check(
    "first run without persisted cache still applies native config",
    state.cssInserted.some(injection => String(injection.css).includes("#first-run"))
  );
  check(
    "cache miss keeps the single native configuration request",
    state.nativeMessages.filter(message => message && message.payload && message.payload.url === pageUrl).length === 1
      && !state.nativeMessages.some(message => message && message.action === "getBlockingState")
  );
}

// Scenario E: concurrent configuration misses share one native request, while a
// detached cache refresh cannot create an unhandled rejection.
{
  const pageUrl = "https://coalesce.example/";
  let configurationRequests = 0;
  const state = loadBackground({
    storage: {},
    nativeHandler: async message => {
      const url = message && message.payload ? message.payload.url : "";
      if (url === pageUrl) {
        configurationRequests += 1;
        await sleep(25);
        return { payload: makeConfig(["#coalesced"], 7) };
      }
      if (url === WARMUP_URL) {
        return { payload: makeConfig([], 7) };
      }
      return { payload: makeConfig([], 7) };
    }
  });
  await sleep(20);
  await Promise.all([
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl))
  ]);
  check("concurrent configuration misses share one native request", configurationRequests === 1);

  const unhandled = [];
  const onUnhandledRejection = reason => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandledRejection);
  const refreshState = loadBackground({
    storage: {
      [CACHE_KEY]: {
        schemaVersion: 2,
        engineTimestamp: 8,
        entries: [[`${pageUrl}#`, makeConfig(["#cached"], 8)]]
      }
    },
    nativeHandler: async message => {
      if (message && message.action === "getBlockingState") {
        return { disabled: false, paused: false };
      }
      const url = message && message.payload ? message.payload.url : "";
      if (url === WARMUP_URL) return { payload: makeConfig([], 8) };
      if (url === pageUrl) throw new Error("refresh failed");
      return { payload: makeConfig([], 8) };
    }
  });
  await sleep(20);
  await refreshState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  await sleep(20);
  process.removeListener("unhandledRejection", onUnhandledRejection);
  check("failed background configuration refresh is safely consumed", unhandled.length === 0);

  let disabledRequests = 0;
  const disabledState = loadBackground({
    storage: {},
    nativeHandler: async message => {
      if (message && message.action === "getSiteDisabledState") {
        disabledRequests += 1;
        await sleep(25);
        return { disabled: true };
      }
      if (message && message.payload && message.payload.url === WARMUP_URL) {
        return { payload: makeConfig([], 9) };
      }
      return { payload: makeConfig([], 9) };
    }
  });
  const disabledResponses = await Promise.all([
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: " Example.COM " }, topFrameSender(pageUrl)),
    disabledState.onMessage({ action: "wblock:getSiteDisabledState", host: "example.com" }, topFrameSender(pageUrl))
  ]);
  check("concurrent site-disabled requests share one normalized-host lookup", disabledRequests === 1);
  const disabledNativeRequest = disabledState.nativeMessages.find(message => message && message.action === "getSiteDisabledState");
  check("site-disabled lookup sends the normalized host", disabledNativeRequest && disabledNativeRequest.host === "example.com");
  check("coalesced site-disabled responses preserve the result", disabledResponses.every(response => response && response.disabled === true));
}

// Scenario F: a request started before clearCache cannot repopulate the cache;
// the next lookup must wait for a new native request.
{
  const pageUrl = "https://clear-race.example/";
  let configurationRequests = 0;
  let resolveStale;
  let resolveFresh;
  const staleResponse = new Promise(resolve => { resolveStale = resolve; });
  const freshResponse = new Promise(resolve => { resolveFresh = resolve; });
  const state = loadBackground({
    storage: {},
    nativeHandler: message => {
      const url = message && message.payload ? message.payload.url : "";
      if (url === WARMUP_URL) return { payload: makeConfig([], 1) };
      if (url === pageUrl) {
        configurationRequests += 1;
        return configurationRequests === 1
          ? staleResponse
          : freshResponse;
      }
      return { payload: makeConfig([], 1) };
    }
  });
  await sleep(20);
  const staleLookup = state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  await sleep(20);
  const clearLookup = state.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  await sleep(20);
  check("pre-clear configuration request is in flight", configurationRequests === 1);
  resolveStale({ payload: makeConfig(["#stale"], 11) });
  await Promise.all([staleLookup, clearLookup]);

  let postClearResolved = false;
  const postClearLookup = state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl))
    .then(() => { postClearResolved = true; });
  await sleep(20);
  check("post-clear lookup does not use stale cached completion", !postClearResolved);
  check("post-clear lookup starts a fresh native request", configurationRequests === 2);
  resolveFresh({ payload: makeConfig(["#fresh"], 22) });
  await postClearLookup;
  check(
    "post-clear lookup applies fresh configuration",
    state.cssInserted.some(injection => String(injection.css).includes("#fresh"))
  );
}

// Scenario G: clearing configuration after a site toggle also drops the
// pending site-disabled request, so the next lookup gets current state.
{
  const pageUrl = "https://site-race.example/";
  let siteRequests = 0;
  let resolveStale;
  const staleResponse = new Promise(resolve => { resolveStale = resolve; });
  const state = loadBackground({
    storage: {},
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        return { disabled: false, paused: false };
      }
      if (message && message.payload && message.payload.url === WARMUP_URL) {
        return { payload: makeConfig([], 1) };
      }
      if (message && message.action === "getSiteDisabledState") {
        siteRequests += 1;
        return siteRequests === 1 ? staleResponse : { disabled: false };
      }
      return { payload: makeConfig([], 1) };
    }
  });
  await sleep(20);
  const staleLookup = state.onMessage(
    { action: "wblock:getSiteDisabledState", host: "example.com" },
    topFrameSender(pageUrl)
  );
  await sleep(20);
  const clearLookup = state.onMessage({ action: "wblock:clearCache" }, topFrameSender(pageUrl));
  await sleep(20);
  const postToggleLookup = state.onMessage(
    { action: "wblock:getSiteDisabledState", host: "example.com" },
    topFrameSender(pageUrl)
  );
  let postToggleResolved = false;
  postToggleLookup.then(() => { postToggleResolved = true; });
  await sleep(20);
  check("post-toggle site lookup does not wait for pending pre-toggle work", postToggleResolved);
  resolveStale({ disabled: true });
  const [staleResult, postToggleResult] = await Promise.all([staleLookup, postToggleLookup]);
  await clearLookup;
  check("post-toggle site lookup starts a fresh native request", siteRequests === 2);
  check("post-toggle site lookup returns current state", staleResult.disabled === true && postToggleResult.disabled === false);
}

// Scenario H: executeScript treats unavailable targets and permission denials as
// expected skips, while unexpected failures remain visible as errors.
const runScriptInjectionScenario = async executeScript => {
  const pageUrl = "https://injection.example/";
  const state = loadBackground({
    storage: {},
    nativeHandler: () => ({ payload: makeConfig([], 9, [], [["set-constant", "probe", "1"]]) }),
    executeScript
  });
  const errors = [];
  const originalConsoleError = console.error;
  let rejected = false;
  let response;
  console.error = (...args) => { errors.push(args); };
  try {
    response = await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  } catch {
    rejected = true;
  } finally {
    console.error = originalConsoleError;
  }
  return { errors, rejected, response };
};

{
  const outcome = await runScriptInjectionScenario(async () => []);
  check("empty executeScript results are skipped without an error", !outcome.rejected && outcome.errors.length === 0);
  check("empty execution results keep scriptlets pending", outcome.response?.payload?.scriptlets.length === 1);
}

for (const message of [
  "The extension does not have permission to access this page",
  "Invalid call to scripting.executeScript(). Tab not found."
]) {
  const outcome = await runScriptInjectionScenario(async () => {
    throw new Error(message);
  });
  check(`executeScript rejection "${message}" is skipped without an error`, !outcome.rejected && outcome.errors.length === 0);
  check(`executeScript rejection "${message}" keeps scriptlets pending`, outcome.response?.payload?.scriptlets.length === 1);
  const result = await runScriptInjectionScenario(async () => [{ error: message }]);
  check(`executeScript result "${message}" stays pending without an error log`, !result.rejected && result.errors.length === 0 && result.response?.payload?.scriptlets.length === 1);
}

{
  const outcome = await runScriptInjectionScenario(async () => {
    throw new Error("Unexpected script injection failure");
  });
  check(
    "unexpected executeScript rejection retains its message and reason in Safari error summaries",
    !outcome.rejected && outcome.errors.some(args => args.length === 1
      && args[0].includes("Failed to execute script in target")
      && args[0].includes("Unexpected script injection failure"))
  );
}

{
  const outcome = await runScriptInjectionScenario(async () => [{ error: "Unexpected script injection result" }]);
  check(
    "unexpected executeScript result error retains its message and reason in Safari error summaries",
    !outcome.rejected && outcome.errors.some(args => args.length === 1
      && args[0].includes("Failed to execute script in target")
      && args[0].includes("Unexpected script injection result"))
  );
}

// A failed file must remain retryable without replaying completed scriptlets.
{
  const scriptlets = [["set-constant", "probe", "1"], ["prevent-fetch", "adsbygoogle"]];
  const page = vm.createContext({});
  const installed = [];
  let firstCompleted = false;
  let secondStartedAfterFirst;
  let unavailable = true;
  const state = loadBackground({
    nativeHandler: () => ({ payload: makeConfig([], 19, [], scriptlets) }),
    executeScript: async injection => {
      if (injection.func) vm.runInContext(`(${injection.func})(...${JSON.stringify(injection.args)})`, page);
      if (injection.files?.includes("scriptlets/set-constant.js")) {
        await sleep(5);
        firstCompleted = true;
      }
      if (injection.files?.includes("scriptlets/prevent-fetch.js")) secondStartedAfterFirst ??= firstCompleted;
      if (unavailable && injection.files?.includes("scriptlets/prevent-fetch.js")) {
        return [{ error: "Script execution target not found" }];
      }
      for (const file of injection.files || []) {
        const name = file.slice("scriptlets/".length, -3);
        for (const args of page.__wbeScriptletCalls?.[name] || []) installed.push([name, ...args]);
        delete page.__wbeScriptletCalls?.[name];
      }
      return [{}];
    }
  });
  const sender = topFrameSender("https://injection.example/");
  const response = await state.onMessage({ type: "InitContentScript" }, sender);
  check("scriptlet files retain their execution order", secondStartedAfterFirst === true);
  check("normal frame hands back only failed scriptlets", JSON.stringify(response?.payload?.scriptlets) === JSON.stringify([scriptlets[1]]));
  const failed = await state.onMessage({ action: "wblock:injectScriptlets", scriptlets: [scriptlets[1]] }, sender);
  check("failed scriptlet execution is not acknowledged", failed?.injected === false && JSON.stringify(failed.failedScriptlets) === JSON.stringify([scriptlets[1]]));
  unavailable = false;
  const recovered = await state.onMessage({ action: "wblock:injectScriptlets", scriptlets: [scriptlets[1]] }, sender);
  check("scriptlet injection recovers when its target becomes available", recovered?.injected === true);
  check("retries neither duplicate pending arguments nor replay successful files", JSON.stringify(installed) === JSON.stringify(scriptlets));
}

{
  const calls = [["adg:js", "window.first = true"], ["adg:js", "window.second = true"]];
  const state = loadBackground({
    nativeHandler: () => ({ payload: makeConfig([], 19) }),
    executeScript: async injection => injection.args?.[0] === calls[1][1] ? [] : [{}]
  });
  const response = await state.onMessage({ action: "wblock:injectScriptlets", scriptlets: calls }, topFrameSender("https://injection.example/"));
  check("AdGuard calls report only failed injections", response?.injected === false && JSON.stringify(response.failedScriptlets) === JSON.stringify([calls[1]]));
}

{
  const procedural = ['{"selector":[{"type":"css-selector","arg":"div"},{"type":"has-text","arg":"Ad"}]}'];
  let loadedFile = false;
  let appliedFilters = null;
  const state = loadBackground({
    nativeHandler: () => ({ payload: makeConfig([], 20) }),
    executeScript: async injection => {
      if (injection.files?.includes("procedural.js")) {
        loadedFile = true;
        return [{ result: null }];
      }
      if (typeof injection.func === "function") {
        if (!loadedFile) return [{ result: false }];
        appliedFilters = injection.args?.[0] ?? null;
        return [{ result: true }];
      }
      return [{}];
    }
  });
  const noTab = await state.onMessage({ action: "wblock:injectProcedural", procedural }, { url: "https://artnet.example/", frameId: 0 });
  check("wblock:injectProcedural rejects frames without a tabId", noTab?.injected === false);
  const ok = await state.onMessage({ action: "wblock:injectProcedural", procedural }, topFrameSender("https://artnet.example/"));
  check("wblock:injectProcedural loads procedural.js and applies filters", ok?.injected === true && loadedFile && JSON.stringify(appliedFilters) === JSON.stringify(procedural));
}

// Scenario I: blank frames receive the payload back so the content script can
// apply it; normal HTTP frames are applied by the background page.
{
  const pageUrl = "https://example.com/";
  const scriptlets = [["set-constant", "blankProbe", "1"], ["set-constant", "other", "2"], ["abort-on-property-read", "x"]];
  const state = loadBackground({
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        return { disabled: false, paused: false };
      }
      if (message && message.payload && message.payload.url === pageUrl) {
        return { payload: makeConfig(["#blank-probe"], 17, ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets) };
      }
      return { payload: makeConfig([], 17) };
    }
  });
  for (const frameUrl of [
    "about:blank",
    "about:srcdoc",
    "data:text/html,<p>data frame</p>",
    "blob:https://example.com/00000000-0000-0000-0000-000000000000"
  ]) {
    const response = await state.onMessage(
      { type: "InitContentScript" },
      frameSender(frameUrl, pageUrl)
    );
    const payload = response && response.payload;
    check(`${frameUrl} routes through the content fallback`, !!payload && state.executed.length === 0 && state.cssInserted.length === 0);
    check(`${frameUrl} carries the scriptlet calls unchanged`, !!payload && JSON.stringify(payload.scriptlets) === JSON.stringify(scriptlets));
    check(`${frameUrl} carries selectors and procedural filters`, !!payload && payload.css[0] === "#blank-probe" && payload.procedural.length === 1);
  }

  const httpState = loadBackground({
    nativeHandler: () => ({ payload: makeConfig(["#http-probe"], 18, ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets) })
  });
  const httpResponse = await httpState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("HTTP frame does not receive fallback payload", !(httpResponse && httpResponse.payload));
  check("HTTP frame hides selectors one rule each", httpState.cssInserted.some(injection => injection.css.split("\n").includes("#http-probe { display: none !important; }")));
  check("HTTP frame queues scriptlet calls in the MAIN world", httpState.executed.some(injection => injection.world === "MAIN" && typeof injection.func === "function" && injection.args[0] === scriptlets));
  check("HTTP frame injects each scriptlet file once in the MAIN world", JSON.stringify(httpState.executed.filter(injection => injection.world === "MAIN" && injection.files).flatMap(injection => injection.files)) === JSON.stringify(["scriptlets/set-constant.js", "scriptlets/abort-on-property-read.js"]));
  check("HTTP frame loads procedural.js into the ISOLATED world", httpState.executed.some(injection => injection.files && injection.files[0] === "procedural.js" && (injection.world === undefined || injection.world === "ISOLATED")));
  check("HTTP frame applies procedural filters after loading them", httpState.executed.some(injection => typeof injection.func === "function" && injection.args && injection.args[0][0] === '{"selector":[{"type":"css","arg":"div"}]}'));
  const propertyRule = '{"selector":[{"type":"css-selector","arg":"img"},{"type":"matches-property","arg":"ad=true"}]}';
  const propertyState = loadBackground({ nativeHandler: () => ({ payload: makeConfig([], 19, [propertyRule]) }) });
  await propertyState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("property filters run in the page world", propertyState.executed.some(injection => injection.world === "MAIN" && injection.args?.[0]?.[0] === propertyRule));
  check("property filters never run in the isolated world", !propertyState.executed.some(injection => injection.world !== "MAIN" && injection.args?.[0]?.[0] === propertyRule));
  // The content script already loaded procedural.js, so the probe applies the filters in one call.
  const loadedState = loadBackground({
    nativeHandler: () => ({ payload: makeConfig([], 19, ['{"selector":[{"type":"css","arg":"div"}]}']) }),
    executeScript: async injection => [{ result: typeof injection.func === "function" ? true : undefined }]
  });
  await loadedState.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  const procedural = loadedState.executed.filter(injection => injection.args && injection.args[0] && injection.args[0][0] === '{"selector":[{"type":"css","arg":"div"}]}');
  check("loaded procedural.js is not injected again", !loadedState.executed.some(injection => injection.files && injection.files[0] === "procedural.js"));
  check("loaded procedural.js applies filters in one call", procedural.length === 1);
}

// Scenario J: disabled/paused cache misses remain uncached, and the first
// navigation after re-enable/resume obtains a fresh active configuration.
for (const [label, inertState, activeCSS] of [
  ["disabled", { disabled: true, paused: false }, "#re-enabled"],
  ["paused", { disabled: false, paused: true }, "#resumed"]
]) {
  const pageUrl = `https://${label}-miss.example/`;
  let stateValue = inertState;
  const state = loadBackground({
    nativeHandler: message => {
      if (message && message.payload && message.payload.url === pageUrl) {
        const css = stateValue.disabled || stateValue.paused ? ["#must-not-run"] : [activeCSS];
        return { payload: makeConfig(css, 23, [], "", stateValue) };
      }
      return { payload: makeConfig([], 23) };
    }
  });
  const inertResponse = await state.onMessage(
    { type: "InitContentScript" },
    topFrameSender(pageUrl)
  );
  check(`${label} miss returns authoritative inert state`,
    inertResponse && inertResponse.disabled === inertState.disabled
      && inertResponse.paused === inertState.paused);
  check(`${label} miss does not apply native inert rules`, state.cssInserted.length === 0);
  await sleep(1100);
  check(`${label} miss does not persist inert configuration`,
    !state.storage[CACHE_KEY] || !state.storage[CACHE_KEY].entries.some(([key]) => key === `${pageUrl}#`));

  stateValue = { disabled: false, paused: false };
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check(`${label} re-enable/resume fetches active configuration`,
    state.cssInserted.some(injection => String(injection.css).includes(activeCSS)));
  await sleep(1100);
  check(`${label} re-enable/resume persists active configuration`,
    state.storage[CACHE_KEY] && state.storage[CACHE_KEY].entries.some(([, configuration]) =>
      configuration.css.some(css => String(css).includes(activeCSS))
    ));
}

// Scenario L: native configuration failures return an explicit error state and
// never create a cache entry.
{
  const pageUrl = "https://native-error.example/";
  const state = loadBackground({ nativeHandler: message => {
    if (message && message.payload && message.payload.url === pageUrl) {
      return { payload: message.payload, state: "error", error: "native configuration failed" };
    }
    return { payload: makeConfig([], 25) };
  }});
  const response = await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("native configuration failure returns an error state",
    response && response.state === "error" && String(response.error).includes("native configuration failed"));
  await sleep(1100);
  check("native configuration failure does not persist a cache entry",
    !state.storage[CACHE_KEY] || !state.storage[CACHE_KEY].entries.some(([key]) => key === `${pageUrl}#`));
}

// Cache hints must not fragment negative matching results between frames.
{
  const state = loadBackground({ nativeHandler: async message => {
    if (message.action !== 'getUserScripts') return { payload: makeConfig([], 1) };
    if (message.url.includes('body.example')) return { userScripts: [{id:'body',payloadCacheToken:'v1',content:'body'}] };
    if (message.url.includes('top-only.example')) return { userScripts: [{id:'top',noframes:true}], emptySubframes:true };
    return {userScripts:[]};
  } });
  await sleep(20);
  const request = {action:'getUserScripts',includeContent:true};
  await state.onMessage(request, topFrameSender('https://empty.example/'));
  await state.onMessage(request, topFrameSender('https://body.example/'));
  await state.onMessage(request, topFrameSender('https://empty.example/'));
  check('body cache changes do not invalidate an empty frame match',
    state.nativeMessages.filter(m => m.action === 'getUserScripts' && m.url === 'https://empty.example/').length === 1);
  await state.onMessage(request, topFrameSender('https://top-only.example/'));
  await state.onMessage(request, {...topFrameSender('https://top-only.example/'),frameId:2});
  check('native noframes result skips a same-URL subframe lookup',
    state.nativeMessages.filter(m => m.action === 'getUserScripts' && m.url === 'https://top-only.example/').length === 1);
  state.nativePortMessage({action:'wblock:userscriptsChanged'});
  await state.onMessage(request, {...topFrameSender('https://top-only.example/'),frameId:3});
  check('configuration invalidation ends the noframes shortcut',
    state.nativeMessages.filter(m => m.action === 'getUserScripts' && m.url === 'https://top-only.example/').length === 2);
}

// Scenario M: a freshly validated cache hit skips the native state query, and
// state changes through the popup end that window so the next hit resolves
// current state before applying rules.
{
  const pageUrl = "https://cache-state.example/";
  let stateValue = { disabled: false, paused: false };
  let blockingStateRequests = 0;
  const state = loadBackground({
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        blockingStateRequests += 1;
        return new Promise(resolve => setTimeout(() => resolve({ ...stateValue }), 10));
      }
      const url = message && message.payload ? message.payload.url : "";
      if (url === WARMUP_URL) return { payload: makeConfig([], 31) };
      return { payload: makeConfig(["#cached-state"], 31, [], "", { disabled: false, paused: false }) };
    }
  });

  await sleep(20);
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  const beforeCoalescedState = blockingStateRequests;
  const nativeBeforeFresh = state.nativeMessages.length;
  await Promise.all([
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl))
  ]);
  check(
    "freshly validated cache hits skip every native lookup",
    blockingStateRequests === beforeCoalescedState && state.nativeMessages.length === nativeBeforeFresh
  );
  const popupSender = { origin: "null" };
  const changeState = async value => {
    stateValue = value;
    await state.onMessage({
      action: "wblock:popup:nativeMessage",
      message: { action: "setSiteDisabledState", host: "cache-state.example", disabled: value.disabled }
    }, popupSender);
  };
  const initialApplications = state.cssInserted.length;
  await changeState({ disabled: false, paused: true });
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check(
    "enabled-to-paused cache transition does not apply cached rules",
    state.cssInserted.length === initialApplications
  );

  await changeState({ disabled: false, paused: false });
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check(
    "paused-to-enabled cache transition reapplies current rules",
    state.cssInserted.length === initialApplications + 1
  );

  await changeState({ disabled: true, paused: false });
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check(
    "enabled-to-site-disabled cache transition does not apply cached rules",
    state.cssInserted.length === initialApplications + 1
  );
}

// Scenario N: a slow (cold-start) state lookup still resolves instead of
// failing page init (#893).
{
  const pageUrl = "https://slow-state.example/";
  const state = loadBackground({
    nativeHandler: message => {
      if (message && message.action === "getBlockingState") {
        return new Promise(resolve => setTimeout(() => resolve({ disabled: false, paused: false }), 1500));
      }
      return { payload: makeConfig(["#slow-state"], 32, [], "", { disabled: false, paused: false }) };
    }
  });
  await sleep(20);
  await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  const response = await state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl));
  check("slow cached state lookup does not error", response && response.state !== "error");
}

// Scenario L: the permanently-disabled native document-start catalog/cache
// contract is absent, while ordinary userscript payloads remain authoritative.
{
  const pageUrl = "https://example.com/";
  const state = loadBackground({
    nativeHandler: message => message && message.action === "getUserScripts"
      ? { userScripts: [{ id: "live", runAt: "document-start", content: "window.__live = true;" }] }
      : { payload: makeConfig([], 1) }
  });
  const response = await state.onMessage({ action: "getUserScripts", url: pageUrl, includeContent: true }, topFrameSender(pageUrl));
  check("ordinary userscript lookup returns native scripts", response.userScripts.length === 1);
  check("ordinary userscript response has no cache fields", !Object.hasOwn(response, "cacheRevision") && !Object.hasOwn(response, "documentStartCacheAllowed"));
  check("catalog route is never sent", !state.nativeMessages.some(message => message && message.action === "getDocumentStartUserScriptCatalog"));
}

// Scenario L2: a payload the background already holds crosses native
// messaging as its digest alone, on both the direct and the frame-startup path.
{
  const source = { live: "window.__live = 1;", other: "window.__other = 1;" };
  const keyOf = id => `digest-${source[id]}`;
  const state = loadBackground({
    nativeHandler: message => {
      // Mirrors WebExtensionRequestHandler.omitCachedContent.
      const userScripts = ["live", "other"].map(id => message.cachedContent?.[id] === keyOf(id)
        ? { id, contentKey: keyOf(id) } : { id, contentKey: keyOf(id), content: source[id] });
      return message.action === "getUserScripts" ? { userScripts }
        : { payload: makeConfig([], 1, [], [], { disabled: false, paused: false }), userScripts };
    }
  });
  const read = url => state.onMessage({ action: "getUserScripts", url, includeContent: true }, topFrameSender(url));
  const first = await read("https://a.example/");
  source.other = "window.__other = 2;";
  const second = await read("https://b.example/");
  const startup = await state.onMessage({ type: "InitContentScript", includeUserScripts: true },
    frameSender("https://c.example/", "https://top.example/"));
  const sent = state.nativeMessages.filter(m => m.action === "getUserScripts" || m.includeUserScripts);
  const full = response => response.userScripts.map(s => `${s.id}:${s.content}:${Object.hasOwn(s, "contentKey")}`).join();
  check("first lookup advertises no cached payloads", Object.keys(sent[0].cachedContent).length === 0);
  check("later lookups advertise the payload digests held",
    sent[1].cachedContent.live === keyOf("live") && sent[2].cachedContent.other === keyOf("other"));
  check("cached and changed payloads both reach the frame complete",
    full(first) === "live:window.__live = 1;:false,other:window.__other = 1;:false"
      && full(second) === "live:window.__live = 1;:false,other:window.__other = 2;:false"
      && full(startup) === full(second));
}

// Scenario M: userscript mutation invalidates live document-start sessions by
// broadcasting the native session-cache clear, without any catalog refresh.
{
  const state = loadBackground({ nativeHandler: () => ({ payload: makeConfig([], 1) }) });
  state.nativePortMessage({ action: "wblock:userscriptsChanged" });
  await sleep(20);
  check("userscriptsChanged broadcasts live session invalidation", state.tabMessages.some(({ message }) => message && message.type === "wblock:clearDocumentStartSessionCache"));
  check("userscriptsChanged does not request a catalog", !state.nativeMessages.some(message => message && message.action === "getDocumentStartUserScriptCatalog"));
}


// Page rules must stay responsive while either maintenance download is pending.
for (const maintenanceAction of ["maybeUpdateUserScripts", "maybeStageFilterUpdates"]) {
  let releaseMaintenance;
  let markMaintenanceStarted;
  let releasePage;
  const heldMaintenance = new Promise(resolve => { releaseMaintenance = resolve; });
  const maintenanceStarted = new Promise(resolve => { markMaintenanceStarted = resolve; });
  const heldPage = new Promise(resolve => { releasePage = resolve; });
  const pageUrl = "https://fresh-page.example/";
  const state = loadBackground({ nativeHandler: message => {
    if (message.action === maintenanceAction) {
      markMaintenanceStarted();
      return heldMaintenance;
    }
    if (message.action === "maybeUpdateUserScripts" || message.action === "maybeStageFilterUpdates") {
      return { updated: 0, staged: 0 };
    }
    if (message.action === "getBlockingState") return { disabled: false, paused: false };
    if (["getUserScriptContentChunk", "getUserScriptResourceChunk"].includes(message.action)) {
      return { ok: true, data: message.action };
    }
    if (message.payload?.url === pageUrl) return heldPage;
    return { payload: makeConfig([], 1) };
  }});

  await sleep(20);
  state.onTabUpdated(7, { status: "complete" }, { id: 7, url: "https://previous-page.example/" });
  let maintenanceRunning = false;
  await Promise.race([
    maintenanceStarted.then(() => { maintenanceRunning = true; }),
    sleep(500)
  ]);
  check(`${maintenanceAction} starts through tab completion`, maintenanceRunning);

  let completed = false;
  const requests = Promise.all([
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl)),
    state.onMessage({ type: "InitContentScript" }, topFrameSender(pageUrl))
  ]).then(() => { completed = true; });
  await sleep(50);
  check(`page lookup bypasses ${maintenanceAction} and still coalesces`,
    state.nativeMessages.filter(message => message.payload?.url === pageUrl).length === 1);
  if (maintenanceAction === "maybeUpdateUserScripts") {
    check("filter staging still waits behind userscript maintenance",
      !state.nativeMessages.some(message => message.action === "maybeStageFilterUpdates"));
  }
  releasePage({ payload: makeConfig(["#fresh-page-ad"], 1) });
  await Promise.race([requests, sleep(500)]);
  check(`page rules apply before ${maintenanceAction} finishes`, completed &&
    state.cssInserted.some(injection => injection.css.includes("#fresh-page-ad")));

  let chunksCompleted = false;
  const actions = ["getUserScriptContentChunk", "getUserScriptResourceChunk"];
  const chunks = Promise.all(actions.map(action => state.onMessage({
    action, scriptId: "large-script", chunkIndex: 0, chunkSize: 65536,
    payloadRevision: 1, resourceName: "resource"
  }, topFrameSender(pageUrl)))).then(replies => {
    chunksCompleted = replies.every((reply, index) => reply.data === actions[index]);
  });
  await Promise.race([chunks, sleep(500)]);
  check(`script and resource chunks bypass ${maintenanceAction}`, chunksCompleted);

  releaseMaintenance({ updated: 0, staged: 0 });
  await Promise.all([requests, chunks]);
}


// Requests use native metadata and the browser-supplied frame URL, not page payloads.
{
  let entries = ["self"];
  let authorized = true;
  const calls = [];
  let respond = async () => new Response("ok");
  const state = loadBackground({
    nativeHandler: message => {
      if (message.action === "getUserScriptRequestPolicy") return { ok: authorized, connect: entries };
      if (message.action === "gmXmlhttpRequestNative") return { responseText: "native-ok" };
      return { payload: makeConfig([], 1) };
    },
    fetchImpl: async (url, options) => { calls.push({ url, options }); return respond(url, options); }
  });
  const sender = { tab: { id: 7 }, frameId: 0, url: "https://page.invalid/" };
  const request = url => state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url, connect: ["*"], pageURL: "https://forged.invalid/" }, sender);
  for (const action of ["gmXmlhttpRequestNative", "getUserScriptRequestPolicy"]) {
    const count = () => state.nativeMessages.filter(message => message.action === action).length;
    const before = count();
    check(`raw ${action} cannot bypass GM authorization`, !!(await state.onMessage({ action, scriptId: "script-1", pageURL: sender.url, url: sender.url }, sender)).error && count() === before);
  }
  check("missing script identity cannot fetch", !!(await state.onMessage({ action: "gmXmlhttpRequest", url: sender.url }, sender)).error && calls.length === 0);
  check("missing sender URL cannot borrow payload URL", !!(await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: sender.url, pageURL: sender.url }, { frameId: 0 })).error && calls.length === 0);
  check("caller cannot forge connect wildcard", !!(await request("https://outside.invalid/")).error && calls.length === 0);
  check("self request succeeds", (await request(sender.url)).responseText === "ok");
  const policyRequest = state.nativeMessages.find(message => message.action === "getUserScriptRequestPolicy");
  check("policy uses sender identity and frame", policyRequest.pageURL === sender.url && policyRequest.isTopFrame === true);
  for (const [rules, url, allowed] of [
    [["example.org"], "https://sub.example.org/", true],
    [["example.org"], "https://evil-example.org/", false],
    [["example.org"], "https://example.org.evil/", false],
    [["localhost"], "http://localhost:8080/", true],
    [["*"], "file:///etc/passwd", false],
    [["*"], "https://user:secret@example.org/", false],
    [["*"], "https://anywhere.invalid/", true],
    [["https://example.org"], "https://example.org/", false],
    [[], sender.url, false]
  ]) {
    entries = rules;
    const before = calls.length;
    const result = await request(url);
    check(`connect ${JSON.stringify(rules)} for ${url}`, allowed ? result.responseText === "ok" : !!result.error && calls.length === before);
  }
  entries = ["page.invalid"];
  respond = async () => new Response(null, { status: 302, headers: { location: "https://outside.invalid/" } });
  let before = calls.length;
  check("unapproved redirect never fetches target", !!(await request(sender.url)).error && calls.length === before + 1);
  entries = ["page.invalid", "allowed.invalid"];
  respond = async url => url === sender.url ? new Response(null, { status: 302, headers: { location: "https://allowed.invalid/" } }) : new Response("redirect-ok");
  check("approved redirect succeeds", (await request(sender.url)).responseText === "redirect-ok");
  check("fetch always uses manual redirects", calls.every(call => call.options.redirect === "manual"));
  respond = async () => ({ type: "opaqueredirect" });
  check("opaque redirects fail closed", !!(await request(sender.url)).error);
  authorized = false;
  before = calls.length;
  check("disabled scripts lose network access", !!(await request(sender.url)).error && calls.length === before);
  authorized = true;
  entries = ["self"];
  const nativeCount = () => state.nativeMessages.filter(message => message.action === "gmXmlhttpRequestNative").length;
  const restricted = await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: "https://outside.invalid/", headers: { "User-Agent": "test" } }, sender);
  check("native-header path cannot bypass connect", !!restricted.error && nativeCount() === 0);
  await state.onMessage({ action: "gmXmlhttpRequest", scriptId: "script-1", url: sender.url, headers: { "User-Agent": "test" } }, sender);
  const nativeRequest = state.nativeMessages.find(message => message.action === "gmXmlhttpRequestNative");
  check("native path carries trusted identity for revalidation", nativeRequest?.scriptId === "script-1" && nativeRequest?.pageURL === sender.url);
}

// RemoveParam runtime compatibility/capacity and atomic replacement use the
// canonical source so these checks do not depend on when the generated bundle
// is refreshed.
for (const source of [canonicalSource, bundleSource]) {
  const state = loadBackground({ source, nativeHandler: message => message.action === "getCleanPageURL"
    ? { ok: true, cleanUrl: "https://docs.example/?keep=1" } : { payload: makeConfig([], 1) } });
  const result = await state.onMessage({ action: "wblock:getCleanURL", url: "https://docs.example/?utm_new=x&keep=1" });
  check("page cleanup uses native source selectors", result.cleanUrl === "https://docs.example/?keep=1");
}

{
  const rules = [
    { id: 1500000, priority: 20000, action: { type: "allow" }, condition: { requestDomains: ["disabled.example"], resourceTypes: ["main_frame"] } },
    { id: 1500001, priority: 1, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["utm"] } } } }, condition: { initiatorDomains: ["page.example"], urlFilter: "^utm=" } },
    { id: 1500002, priority: 1, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["id"] } } } }, condition: { requestDomains: ["target.example"], urlFilter: "^id=" } },
  ];
  const state = loadBackground({
    source: canonicalSource,
    dnrLimit: null,
    removeParamHandler: message => ({
      ok: true, version: "legacy", count: rules.length,
      rules: message.offset === 0 ? rules : [], ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  const update = state.dnrUpdates[0];
  check("old Safari DNR uses one atomic replacement", state.dnrUpdates.length === 1 && Array.isArray(update?.removeRuleIds) && Array.isArray(update?.addRules));
  check("old Safari request-domain allow downgrades to exact host URL filter",
    update?.addRules?.some(rule => rule.id === 1500000 && rule.condition.urlFilter === "||disabled.example^" && !rule.condition.requestDomains));
  check("old Safari does not confuse the top document with an initiator",
    !update?.addRules?.some(rule => rule.id === 1500001));
  check("old Safari expresses a single request domain with a host URL filter",
    update?.addRules?.some(rule => rule.id === 1500002 && rule.condition.urlFilter === "||target.example^*^id="));
}

for (const source of [canonicalSource, bundleSource]) {
  const rules = [
    { id: 1500000, priority: 10000, action: { type: "allow" }, condition: { excludedRequestDomains: ["exception.example"], urlFilter: "^p=" } },
    { id: 1500001, priority: 1, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["p"] } } } }, condition: { urlFilter: "^p=" } },
  ];
  const state = loadBackground({
    source,
    dnrLimit: null,
    removeParamHandler: message => ({
      ok: true, version: "legacy-unsupported-exception", count: rules.length,
      rules: message.offset === 0 ? rules : [], ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("old Safari never widens redirects by dropping an unsupported exception", state.dnrUpdates[0]?.addRules?.length === 0);
}

{
  const rules = Array.from({ length: 5100 }, (_, index) => ({
    id: 1500000 + index,
    priority: 1,
    action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["p"] } } } },
    condition: { urlFilter: "^p=", resourceTypes: ["main_frame"] }
  }));
  const legacy = loadBackground({
    source: canonicalSource,
    dnrLimit: null,
    removeParamHandler: message => ({
      ok: true, version: "legacy-cap", count: rules.length,
      rules: message.offset === 0 ? rules.slice(0, 250) : rules.slice(message.offset, message.offset + message.limit),
      ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(80);
  check("old Safari fallback capacity is bounded without lowering modern runtimes", legacy.dnrUpdates[0]?.addRules?.length === 5000);

  const modern = loadBackground({
    source: canonicalSource,
    dnrLimit: 30000,
    removeParamHandler: message => ({
      ok: true, version: "modern-cap", count: rules.length,
      rules: message.offset === 0 ? rules.slice(0, 250) : rules.slice(message.offset, message.offset + message.limit),
      ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(80);
  check("modern Safari preserves rules above the old fallback when runtime reports 30000", modern.dnrUpdates[0]?.addRules?.length === 5100);
}

{
  const redirects = Array.from({ length: 6 }, (_, index) => ({
    id: 1500100 + index,
    priority: 1,
    action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["p"] } } } },
    condition: { urlFilter: `^p${index}=`, resourceTypes: ["main_frame"] }
  }));
  const protective = [
    { id: 1500000, priority: 20000, action: { type: "allow" }, condition: { urlFilter: "||disabled.example^" } },
    { id: 1500001, priority: 10000, action: { type: "allow" }, condition: { urlFilter: "||exception.example^" } },
  ];
  const mixed = [...redirects, ...protective];
  const state = loadBackground({
    source: canonicalSource,
    dnrLimit: 5,
    removeParamHandler: message => ({
      ok: true, version: "protective-first", count: mixed.length,
      rules: message.offset === 0 ? mixed : [], ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("capacity keeps all allow/exception rules before redirect rules",
    state.dnrUpdates[0]?.addRules?.length === 5
      && state.dnrUpdates[0].addRules.slice(0, 2).every(rule => rule.action.type === "allow"));
}

{
  const protective = Array.from({ length: 6 }, (_, index) => ({
    id: 1500000 + index,
    priority: 10000,
    action: { type: "allow" },
    condition: { urlFilter: `||protect${index}.example^` }
  }));
  const state = loadBackground({
    source: canonicalSource,
    dnrLimit: 5,
    removeParamHandler: message => ({
      ok: true, version: "protective-overflow", count: protective.length,
      rules: message.offset === 0 ? protective : [], ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("protective rules exceeding capacity disables removeparam rather than widening",
    state.dnrUpdates[0]?.addRules?.length === 0);
}

{
  const first = Array.from({ length: 250 }, (_, index) => ({ id: 1500000 + index, action: { type: "allow" }, condition: {} }));
  const state = loadBackground({
    source: canonicalSource,
    removeParamHandler: message => message.offset === 0
      ? { ok: true, version: "v1", count: 251, rules: first, ruleIdBase: 1500000, ruleIdLimit: 1650000 }
      : { ok: true, version: "v2", count: 251, rules: [{ id: 1500250, action: { type: "allow" }, condition: {} }], ruleIdBase: 1500000, ruleIdLimit: 1650000 },
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("mixed-generation RemoveParam chunks are rejected before install", state.dnrUpdates.length === 0);
}

{
  const state = loadBackground({
    source: canonicalSource,
    removeParamHandler: () => ({ ok: true, version: "short", count: 2, rules: [{ id: 1500000, action: { type: "allow" }, condition: {} }], ruleIdBase: 1500000, ruleIdLimit: 1650000 }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("declared RemoveParam count mismatch is rejected before install", state.dnrUpdates.length === 0);
}

{
  const oldTracked = [{ id: 1500000, action: { type: "redirect" }, condition: {} }];
  const replacement = [{ id: 1500000, priority: 1, action: { type: "allow" }, condition: { urlFilter: "||new.example^" } }];
  const storage = {};
  const state = loadBackground({
    source: canonicalSource,
    storage,
    dynamicRules: oldTracked,
    dnrLimit: 30000,
    dnrUpdateHandler: async () => { throw new Error("validation failed"); },
    removeParamHandler: message => ({
      ok: true, version: "replacement", count: 1,
      rules: message.offset === 0 ? replacement : [], ruleIdBase: 1500000, ruleIdLimit: 1650000
    }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
  });
  await sleep(50);
  check("failed RemoveParam replacement is attempted as one remove+add transaction",
    state.dnrUpdates.length === 1
      && state.dnrUpdates[0].removeRuleIds?.[0] === 1500000
      && state.dnrUpdates[0].addRules?.[0]?.id === 1500000);
  check("failed atomic replacement does not persist a success marker", storage.wblockRemoveParamDNRVersion === undefined);
}

// Content-script state/mutation requests terminate in the background; only the
// background owns native messaging on Safari.
{
  const state = loadBackground({
    source: canonicalSource,
    nativeHandler: message => {
      if (message.action === "getNoAutoplayState") return { enabled: true, siteAllowed: false };
      if (message.action === "setSiteZapperDisabled") return { ok: true, disabled: message.disabled === true };
      return { payload: makeConfig([], 1) };
    },
  });
  const sender = topFrameSender("https://example.com/");
  const autoplay = await state.onMessage({ action: "wblock:noAutoplay:getState", host: "Example.COM" }, sender);
  check("No Autoplay content relay returns validated native state",
    autoplay.ok === true && autoplay.enabled === true && autoplay.siteAllowed === false);
  check("No Autoplay relay normalizes host before native messaging",
    state.nativeMessages.some(message => message.action === "getNoAutoplayState" && message.host === "example.com"));

  const zapper = await state.onMessage({ action: "wblock:zapper:setDisabled", hostname: "example.com", disabled: true }, sender);
  check("Zapper content relay forwards per-site disable mutation",
    zapper.ok === true && zapper.disabled === true
      && state.nativeMessages.some(message => message.action === "setSiteZapperDisabled" && message.hostname === "example.com" && message.disabled === true));

  const broadcast = await state.onMessage({ action: "wblock:zapper:broadcastReload" }, sender);
  check("top-frame fallback relay broadcasts a reload to the sender tab",
    broadcast.ok === true
      && state.tabMessages.some(entry => entry.tabId === 7 && entry.message?.type === "wblock:zapper:reloadRules"));
}

for (const source of [canonicalSource, bundleSource]) {
  const state = loadBackground({ source, nativeHandler: message => {
    if (message.action === "setSiteZapperDisabled") return { ok: true, disabled: message.disabled };
    if (message.action === "getBlockingPausedState") throw new Error("Native unavailable");
    return { payload: makeConfig([], 1) };
  } });
  // Exercise the callback response contract used by Safari 17. A returned
  // Promise is not a callback response and must not close the message channel.
  const callbackReplies = [];
  const keepChannelOpen = state.messageListener(
    { action: "wblock:popup:nativeMessage", message: { action: "getSiteDisabledState", host: "example.com" } },
    { origin: "null" },
    response => callbackReplies.push(response)
  );
  check("runtime listener keeps the asynchronous response channel open", keepChannelOpen === true);
  await sleep(20);
  check("runtime listener delivers one callback response", callbackReplies.length === 1 && callbackReplies[0].ok === true);
  const popupSender = { url: "safari-web-extension://test/pages/popup/popup.html" };
  const popupQuerySender = { url: "safari-web-extension://test/pages/popup/popup.html?tabId=42" };
  const request = { action: "wblock:popup:nativeMessage", message: { action: "setSiteZapperDisabled", hostname: "example.com", disabled: true } };
  const result = await state.onMessage(request, popupSender);
  check("popup relay preserves native mutation responses", result.ok && result.response.disabled === true);
  const queryResult = await state.onMessage(request, popupQuerySender);
  check("popup relay accepts tabId-bound popup URLs", queryResult.ok && queryResult.response.disabled === true);
  const combined = { ...request, message: { action: "setAllSiteComponentsDisabled", host: "example.com", disabled: true } };
  const combinedResult = await state.onMessage(combined, popupSender);
  check("popup relay forwards combined site mutations", combinedResult.ok && state.nativeMessages.some(m => m.action === "setAllSiteComponentsDisabled" && m.disabled === true));
  const combinedBefore = state.nativeMessages.length;
  const combinedDenied = await state.onMessage(combined, topFrameSender("https://example.com/"));
  check("content scripts cannot change all site components", !combinedDenied.ok && state.nativeMessages.length === combinedBefore);
  // Safari 17 sends popup messages without sender.url (#896).
  const safari17 = await state.onMessage(request, { origin: "null" });
  check("popup relay accepts Safari 17 popup senders without a URL", safari17.ok && safari17.response.disabled === true);
  for (const sender of [undefined, {}, { origin: "https://example.com" }, { origin: "null", frameId: 0 }, { origin: "null", tab: { id: 7 } }, { url: "about:blank", origin: "null" }, topFrameSender("https://example.com/"), { url: "https://example.com/pages/popup/popup.html" }, { ...popupSender, tab: { id: 7 } }]) {
    const before = state.nativeMessages.filter(message => message.action === "setSiteZapperDisabled").length;
    const denied = await state.onMessage(request, sender);
    check("popup relay rejects non-popup senders without native mutations", denied.ok === false && state.nativeMessages.filter(message => message.action === "setSiteZapperDisabled").length === before);
  }
  const denied = await state.onMessage({ ...request, message: { action: "deleteUserScriptStorageValue" } }, popupSender);
  check("popup relay rejects actions outside its allowlist", denied.ok === false);
  const failed = await state.onMessage({ ...request, message: { action: "getBlockingPausedState" } }, popupSender);
  check("popup relay reports native transport failures", failed.ok === false && failed.error === "Native unavailable");
}

// Per-frame state reads share one native answer until a mutation passes
// through the background; failures are never shared.
{
  let failNoAutoplay = true;
  const state = loadBackground({ nativeHandler: message => {
    if (message && message.action === "getNoAutoplayState") {
      return failNoAutoplay ? null : { enabled: true, siteAllowed: false };
    }
    if (message && message.action === "getUserScripts") return { userScripts: [] };
    if (message && message.action === "getSiteDisabledState") return { disabled: false };
    return { payload: makeConfig([], 1) };
  } });
  const count = action => state.nativeMessages.filter(message => message && message.action === action).length;
  const sender = frameSender("https://frames.example/a", "https://frames.example/");
  const userScripts = { action: "getUserScripts", url: "https://frames.example/a", includeContent: true };
  await sleep(20); // let the startup warm-up record the engine timestamp
  for (let i = 0; i < 3; i += 1) {
    await state.onMessage(userScripts, sender);
    await state.onMessage({ action: "wblock:getSiteDisabledState", host: "frames.example" }, sender);
    await state.onMessage({ action: "wblock:noAutoplay:getState", host: "frames.example" }, sender);
  }
  check("repeat frames share one userscript lookup", count("getUserScripts") === 1);
  check("settled site state is asked again", count("getSiteDisabledState") === 3);
  await Promise.all([1, 2, 3].map(() => state.onMessage({ action: "wblock:getSiteDisabledState", host: "frames.example" }, sender)));
  check("concurrent frames share one site-state lookup", count("getSiteDisabledState") === 4);
  // The background's own host-less No Autoplay read is not a frame read.
  const frameNoAutoplayReads = state.nativeMessages.filter(message => message && message.action === "getNoAutoplayState" && message.host).length;
  check("malformed reads are not shared", frameNoAutoplayReads === 3);
  await state.onMessage({ action: "setUserScriptStorageValue", scriptId: "s", key: "k", rawValue: "1" }, sender);
  await state.onMessage(userScripts, sender);
  check("a mutation ends shared reads", count("getUserScripts") === 2);
}

// A lookup that overlaps a state change never starts a fresh window, and an
// inert answer for one URL ends the window for every URL.
{
  let paused = false;
  let releaseSlow = null;
  const state = loadBackground({ nativeHandler: message => {
    if (message && message.action === "getBlockingState") return { disabled: false, paused };
    if (message && message.action === "setSiteDisabledState") return { ok: true };
    const url = message && message.payload ? message.payload.url : "";
    if (url === "https://race.example/slow") {
      return new Promise(resolve => { releaseSlow = () => resolve({ payload: makeConfig(["#race"], 40) }); });
    }
    return { payload: makeConfig(["#race"], 40, [], "", { disabled: false, paused }) };
  } });
  await sleep(20);
  const popupSender = { origin: "null" };
  const slowSender = topFrameSender("https://race.example/slow");
  const pending = state.onMessage({ type: "InitContentScript" }, slowSender);
  await sleep(5);
  paused = true;
  await state.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "setSiteDisabledState", host: "race.example", disabled: false } }, popupSender);
  releaseSlow();
  await pending;
  const applied = state.cssInserted.length;
  const after = await state.onMessage({ type: "InitContentScript" }, slowSender);
  check("a lookup overlapping a state change is not trusted as fresh",
    after && after.paused === true && state.cssInserted.length === applied);

  paused = false;
  const a = topFrameSender("https://race.example/a");
  await state.onMessage({ type: "InitContentScript" }, a);
  paused = true;
  await state.onMessage({ type: "InitContentScript" }, topFrameSender("https://race.example/b"));
  const appliedBeforeA = state.cssInserted.length;
  const again = await state.onMessage({ type: "InitContentScript" }, a);
  check("an inert answer ends every fresh window",
    again && again.paused === true && state.cssInserted.length === appliedBeforeA);
}

// A bad regex or one rejected redirect cannot prevent unrelated cleaning.
for (const rejectAtInstall of [false, true]) {
  const rules = [
    { id: 1500000, priority: 4, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["fbclid"] } } } }, condition: { urlFilter: "^fbclid=" } },
    { id: 1500001, priority: 4, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["x"] } } } }, condition: { regexFilter: "(?=unsupported)" } },
  ];
  const state = loadBackground({ source: canonicalSource,
    removeParamHandler: () => ({ ok: true, version: "rejected-rule", count: 2, rules }),
    nativeHandler: () => ({ payload: makeConfig([], 1) }),
    dnrRegexSupported: async () => ({ isSupported: rejectAtInstall }),
    dnrUpdateHandler: async update => {
      if (rejectAtInstall && update.addRules?.some(rule => rule.id === 1500001)) throw new Error("Rule with id 1500001 is invalid.");
    }
  });
  await sleep(50);
  check(`unsupported redirect is isolated (${rejectAtInstall ? "install" : "preflight"})`,
    state.dnrUpdates.at(-1)?.addRules?.length === 1 && state.dnrUpdates.at(-1).addRules[0].id === 1500000);
  check("verified install count is persisted", state.storage.wblockRemoveParamDNRVersion?.count === 1);
}

// Safari 17+ accepts regexSubstitution rules with requireCapturing preflight;
// older Safari releases and failing capturing regexes skip them cleanly without
// breaking unrelated rules or inflating extensionPath redirect status counts.
{
  const originalDescriptor = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const withUserAgent = async (userAgent, fn) => {
    Object.defineProperty(globalThis, "navigator", { value: { userAgent }, configurable: true, writable: true });
    try { return await fn(); } finally {
      if (originalDescriptor) Object.defineProperty(globalThis, "navigator", originalDescriptor);
      else delete globalThis.navigator;
    }
  };
  const transformRules = [
    {
      id: 1500000,
      priority: 11000,
      action: { type: "redirect", redirect: { regexSubstitution: "https://kittygr.am/\\1" } },
      condition: { regexFilter: "^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)", resourceTypes: ["main_frame"] }
    },
    {
      id: 1500001,
      priority: 12000,
      action: { type: "allow" },
      condition: { regexFilter: "^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath", resourceTypes: ["main_frame"] }
    },
    {
      id: 1500002,
      priority: 4,
      action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: ["fbclid"] } } } },
      condition: { urlFilter: "^fbclid=" }
    }
  ];

  for (const source of [canonicalSource, bundleSource]) {
    const regexCalls = [];
    await withUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", async () => {
      const state = loadBackground({
        source,
        dnrLimit: 30000,
        dnrRegexSupported: async options => { regexCalls.push(options); return { isSupported: true }; },
        removeParamHandler: () => ({ ok: true, version: "uritransform-s17", count: transformRules.length, rules: transformRules }),
        nativeHandler: message => message?.action === "reportRedirectDNRStatus" ? { ok: true } : { payload: makeConfig([], 1) },
      });
      await sleep(50);
      const installed = state.dnrUpdates.at(-1)?.addRules || [];
      check("Safari 17 installs regexSubstitution and its allow rule",
        installed.length === 3 && installed.some(r => r.action?.redirect?.regexSubstitution === "https://kittygr.am/\\1"));
      const subCall = regexCalls.find(c => c.regex.includes("(.*)"));
      const allowCall = regexCalls.find(c => c.regex.includes("specificpath"));
      check("regexSubstitution preflight passes requireCapturing: true", subCall?.requireCapturing === true && !allowCall?.requireCapturing);
      const statusMsg = state.nativeMessages.find(m => m?.action === "reportRedirectDNRStatus");
      check("redirect carve-out status counts only extensionPath stand-ins", statusMsg?.installedRedirects === 0);
    });
  }

  await withUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.4 Safari/605.1.15", async () => {
    const state = loadBackground({
      source: canonicalSource,
      dnrLimit: 30000,
      removeParamHandler: () => ({ ok: true, version: "uritransform-s16", count: transformRules.length, rules: transformRules }),
      nativeHandler: () => ({ payload: makeConfig([], 1) }),
    });
    await sleep(50);
    const installed = state.dnrUpdates.at(-1)?.addRules || [];
    check("Safari 16.4 skips regexSubstitution while keeping other rules",
      installed.length === 2 && !installed.some(r => r.action?.redirect?.regexSubstitution));
  });

  await withUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", async () => {
    const state = loadBackground({
      source: canonicalSource,
      dnrLimit: 30000,
      dnrRegexSupported: async options => ({ isSupported: !options.requireCapturing }),
      removeParamHandler: () => ({ ok: true, version: "uritransform-bad-capture", count: transformRules.length, rules: transformRules }),
      nativeHandler: () => ({ payload: makeConfig([], 1) }),
    });
    await sleep(50);
    const installed = state.dnrUpdates.at(-1)?.addRules || [];
    check("failed requireCapturing check drops only the unsupported regexSubstitution rule",
      installed.length === 2 && !installed.some(r => r.action?.redirect?.regexSubstitution));
  });
}

// Monotonic engineTimestamp: an out-of-order older reply never clears or rolls back newer cache entries.
{
  let releaseOld = null;
  const state = loadBackground({
    nativeHandler: message => {
      const url = message && message.payload ? message.payload.url : "";
      if (url === "https://mono.example/old") {
        return new Promise(resolve => { releaseOld = () => resolve({ payload: makeConfig(["#old"], 100) }); });
      }
      if (url === "https://mono.example/new") {
        return { payload: makeConfig(["#new"], 200) };
      }
      return { payload: makeConfig([], 200) };
    }
  });
  await sleep(20);
  const oldReq = state.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/old"));
  await sleep(5);
  await state.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/new"));
  releaseOld();
  await oldReq;
  const before = state.nativeMessages.filter(m => m && m.type === "InitContentScript").length;
  await state.onMessage({ type: "InitContentScript" }, topFrameSender("https://mono.example/new"));
  const after = state.nativeMessages.filter(m => m && m.type === "InitContentScript").length;
  check("out-of-order older engineTimestamp does not evict newer cache", after === before);
}

// Queryless URLs short-circuit wblock:getCleanURL without calling native.
{
  const state = loadBackground({ nativeHandler: () => ({ ok: true, cleanUrl: "https://clean.example/path" }) });
  await sleep(20);
  const before = state.nativeMessages.filter(m => m && m.action === "getCleanPageURL").length;
  const resp = await state.onMessage({ action: "wblock:getCleanURL", url: "https://clean.example/path" }, topFrameSender("https://clean.example/path"));
  const after = state.nativeMessages.filter(m => m && m.action === "getCleanPageURL").length;
  check("queryless wblock:getCleanURL skips native IPC", resp?.ok === true && resp?.cleanUrl === "https://clean.example/path" && after === before);
}

// Toggling per-site cosmetic filtering from popup invalidates cached CSS rules.
{
  let cosmeticEnabled = true;
  const state = loadBackground({
    nativeHandler: message => {
      if (message && message.action === "setSiteCosmeticFilteringState") {
        cosmeticEnabled = Boolean(message.enabled);
        return { ok: true, enabled: cosmeticEnabled, changed: true };
      }
      return { payload: makeConfig(cosmeticEnabled ? ["#banner"] : [], 300) };
    }
  });
  await sleep(20);
  const page = topFrameSender("https://cosmetic.example/");
  await state.onMessage({ type: "InitContentScript" }, page);
  const before = state.nativeMessages.filter(m => m && m.type === "InitContentScript").length;
  await state.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "setSiteCosmeticFilteringState", host: "cosmetic.example", enabled: false } }, { origin: "null" });
  await state.onMessage({ type: "InitContentScript" }, page);
  const after = state.nativeMessages.filter(m => m && m.type === "InitContentScript").length;
  check("setSiteCosmeticFilteringState invalidates cached cosmetic config", after === before + 1);
}

if (failures > 0) {
  console.error(`\n${failures} check(s) failed`);
  process.exit(1);
}
console.log("\nAll background config cache checks passed");
process.exit(0);
