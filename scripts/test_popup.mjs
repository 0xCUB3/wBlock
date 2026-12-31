// Tests for popup.js: tab targeting (#1113), userscript/zapper/noAutoplay/cosmetic/filter
// site state, whole-site switch, batched getPopupState, tab following, and pause modes (#1227).
//
// Run: node scripts/test_popup.mjs

import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { createFakeTimers, createSuite, deferred, makeFakeElement, readRepo, resDir, settle } from "./helpers/extension-harness.mjs";

const suite = createSuite("popup checks");
const { check } = suite;
const instrumentedPopup = readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js")
  .replace("const load = refreshUi();", "const load = globalThis.__popupLoadPromise = refreshUi();");

const POPUP_IDS = [
  "blocking-status", "enable-toggle", "site-enabled-toggle", "userscripts-site-toggle", "error", "filter-update-status",
  "no-autoplay-enabled-toggle", "no-autoplay-site-row", "no-autoplay-site-toggle", "autoplay-override-meta",
  "autoplay-override-text", "autoplay-override-reset", "filter-lists-section", "filter-lists-toggle", "filter-lists-panel",
  "filter-lists-count", "filter-lists-mode-label", "filter-lists-mode", "filter-lists-list", "filter-lists-empty",
  "cosmetic-site-row", "cosmetic-site-toggle", "cosmetic-override-meta", "cosmetic-override-text", "cosmetic-override-reset",
  "site-overrides-footer", "site-overrides-summary", "open-site-overrides", "paused-prompt", "paused-prompt-message",
  "paused-prompt-title", "resume-blocking", "site-host", "update-filters", "userscript-commands", "userscripts-count",
  "userscripts-empty", "userscripts-list", "userscripts-panel", "userscripts-section", "userscripts-toggle", "popup-body",
  "zapper-activate", "zapper-clear", "zapper-count", "zapper-enabled-toggle", "zapper-rules", "zapper-rules-panel", "zapper-rules-toggle",
];
const INPUT_IDS = new Set(["enable-toggle", "no-autoplay-enabled-toggle", "no-autoplay-site-toggle", "cosmetic-site-toggle", "userscripts-toggle", "zapper-enabled-toggle"]);
const BUTTON_IDS = new Set(["resume-blocking", "update-filters", "zapper-activate", "zapper-clear", "zapper-rules-toggle", "filter-lists-toggle", "filter-lists-mode", "cosmetic-override-reset", "autoplay-override-reset", "open-site-overrides"]);
const HIDDEN_IDS = new Set(["userscripts-panel", "zapper-rules-panel", "filter-lists-panel", "cosmetic-override-meta", "cosmetic-override-reset", "autoplay-override-meta", "autoplay-override-reset", "site-overrides-footer"]);
const basePopupState = (overrides = {}) => ({
  ok: true,
  pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false },
  siteState: { disabled: false, whitelisted: false, allDisabled: false },
  siteFilterLists: { ok: true, categories: [], lists: [] },
  zapperState: { ok: true, rules: [], disabled: false },
  noAutoplayState: { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: "none" },
  cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
  pageUserScripts: { siteDisabled: false, userScripts: [] },
  ...overrides,
});

async function createPopup({ os = "mac", getMessage = () => "", search = "", tabsQuery, tabsGet, tabSendMessage, runtimeSendMessage, sendNativeMessage = async () => { throw new Error("Native messaging is unavailable in the popup"); } } = {}) {
  const timers = createFakeTimers(), elements = new Map(), storage = new Map(), idbDatabases = new Map(), deletedDbs = [], docListeners = new Map(), tabListeners = { activated: [], updated: [] }, reloads = [], openedURLs = [];
  const getEl = (id) => elements.get(id) || elements.set(id, makeFakeElement("div", id)).get(id);
  for (const id of POPUP_IDS) {
    const el = makeFakeElement(INPUT_IDS.has(id) ? "input" : BUTTON_IDS.has(id) ? "button" : "div", id);
    if (HIDDEN_IDS.has(id)) el.hidden = true;
    elements.set(id, el);
  }
  const indexedDB = {
    open(name) {
      const req = { result: null, onupgradeneeded: null, onsuccess: null, onerror: null };
      queueMicrotask(() => {
        const created = !idbDatabases.has(name), stores = idbDatabases.get(name) || idbDatabases.set(name, new Map()).get(name);
        req.result = {
          objectStoreNames: { contains: (s) => stores.has(s) },
          createObjectStore: (s) => { if (!stores.has(s)) stores.set(s, new Map()); },
          transaction(s) {
            const map = stores.get(s) || stores.set(s, new Map()).get(s), tx = { oncomplete: null, onerror: null, onabort: null };
            const done = (r = {}) => { queueMicrotask(() => tx.oncomplete?.()); return r; };
            tx.objectStore = () => ({ get: (k) => done({ result: map.get(k) }), put: (v, k) => (map.set(k, v), done()), delete: (k) => (map.delete(k), done()) });
            return tx;
          },
          close() {},
        };
        if (created) req.onupgradeneeded?.();
        req.onsuccess?.();
      });
      return req;
    },
    deleteDatabase(name) {
      deletedDbs.push(name); idbDatabases.delete(name);
      const req = { onsuccess: null, onerror: null, onblocked: null };
      queueMicrotask(() => req.onsuccess?.());
      return req;
    },
  };
  const browser = {
    i18n: { getMessage },
    runtime: { getPlatformInfo: async () => ({ os }), sendMessage: runtimeSendMessage, sendNativeMessage },
    tabs: {
      query: tabsQuery, get: tabsGet, sendMessage: tabSendMessage,
      reload: async (tabId, options) => { reloads.push({ tabId, options }); }, update: async () => {}, create: async ({ url }) => { openedURLs.push(url); },
      onActivated: { addListener: (fn) => tabListeners.activated.push(fn) },
      onUpdated: { addListener: (fn) => tabListeners.updated.push(fn) },
    },
    storage: {
      local: {
        get: async (keys) => keys == null ? Object.fromEntries(storage.entries())
          : typeof keys === "string" ? (storage.has(keys) ? { [keys]: storage.get(keys) } : {})
          : Object.fromEntries((Array.isArray(keys) ? keys : [keys]).map((k) => [k, storage.get(k)])),
        set: async (vals) => { for (const [k, v] of Object.entries(vals)) storage.set(k, v); },
        remove: async (keys) => { for (const k of Array.isArray(keys) ? keys : [keys]) storage.delete(k); },
      },
    },
  };
  const sandbox = {
    browser, indexedDB, console, URL, URLSearchParams, Promise, Array, Boolean, Error, Map, Number, Object, RegExp, Set, String,
    Date: timers.Date, setTimeout: timers.setTimeout, clearTimeout: timers.clearTimeout,
    document: {
      hidden: false, activeElement: null, body: makeFakeElement("body"), documentElement: makeFakeElement("html"), scrollingElement: makeFakeElement("html"),
      getElementById: getEl, createElement: (tag) => makeFakeElement(tag),
      querySelector: (sel) => (sel === ".popup-body" ? elements.get("popup-body") ?? null : null),
      querySelectorAll: (sel) => {
        const classes = String(sel).split(",").map((s) => s.trim().replace(/^\./, "")).filter(Boolean), found = [];
        const walk = (n) => { if (!n) return; if (classes.some((c) => n.classList?.contains(c))) found.push(n); for (const c of n.children || []) walk(c); };
        for (const el of elements.values()) walk(el);
        return found;
      },
      addEventListener: (type, fn) => { (docListeners.get(type) || docListeners.set(type, []).get(type)).push(fn); },
    },
    Option: function Option(text, value) { return Object.assign(makeFakeElement("option"), { textContent: text, value }); },
    CSS: { supports: () => os === "ios" },
    navigator: os === "ios" ? { userAgent: "Mobile Safari", maxTouchPoints: 5 } : { userAgent: "Mac", platform: "MacIntel", maxTouchPoints: 0 },
    innerWidth: os === "ios" ? 390 : 400, innerHeight: 640,
    matchMedia: () => ({ matches: os !== "ios", addEventListener() {}, removeEventListener() {} }),
    getComputedStyle: () => ({ transitionDuration: "0s" }), requestAnimationFrame: (fn) => fn(),
    location: { search, href: search ? `safari-web-extension://test/pages/popup/popup.html${search}` : "" },
    close() {}, addEventListener() {},
  };
  sandbox.window = sandbox.globalThis = sandbox;
  vm.createContext(sandbox);
  vm.runInContext(`${instrumentedPopup}\nglobalThis.__refreshPopupForTest = refreshUi;`, sandbox, { filename: "popup.js" });
  for (const fn of docListeners.get("DOMContentLoaded") || []) fn();
  await sandbox.__popupLoadPromise;
  const advance = async (ms = 260) => { await timers.advance(ms); await settle(); };
  const refresh = async () => {
    let done = false;
    const p = sandbox.__refreshPopupForTest().finally(() => { done = true; });
    await settle();
    for (let i = 0; i < 20 && !done; i += 1) await timers.advance(100);
    return p;
  };
  return { sandbox, elements, storage, idbDatabases, deletedDbs, docListeners, tabListeners, reloads, openedURLs, timers, advance, refresh };
}

// 1. Tab targeting across Safari profiles & Private Browsing windows (#1113)
{
  const runTargeting = async ({ search = "", tabsById, queryTabs, probeByTabId }) => {
    const nativeMessages = [];
    const ctx = await createPopup({
      os: "ios", search, tabsQuery: async (q) => queryTabs(q),
      tabsGet: async (id) => { const t = tabsById.get(id); if (!t) throw new Error(`Tab ${id} not found`); return t; },
      tabSendMessage: async (tabId, msg) => {
        if (msg?.type === "wblock:pageSupportProbe") { const p = probeByTabId.get(tabId); if (!p) throw new Error("No content script"); return p; }
        return { ok: true };
      },
      runtimeSendMessage: async (msg) => {
        if (msg?.action !== "wblock:popup:nativeMessage") return { ok: true, commands: [] };
        nativeMessages.push(msg.message);
        if (msg.message.action === "getPopupState") return { ok: true, response: basePopupState() };
        if (msg.message.action === "setSiteZapperDisabled") return { ok: true, response: { ok: true, disabled: msg.message.disabled === true } };
        return { ok: true, response: { ok: true } };
      },
    });
    return { ...ctx, nativeMessages };
  };

  const privatePair = new Map([
    [11, { id: 11, windowId: 1, active: true, incognito: true, url: "https://uguu.se/" }],
    [42, { id: 42, windowId: 2, active: true, incognito: false, url: "https://claude.ai/chat/1" }],
  ]);
  const privateProbes = new Map([
    [11, { ok: true, host: "uguu.se", protocol: "https:", visible: false, hasFocus: false }],
    [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: true }],
  ]);
  const qPrivateFirst = (q) => (q.currentWindow ? [privatePair.get(11)] : [privatePair.get(11), privatePair.get(42)]);

  const bound = await runTargeting({ search: "?tabId=42", tabsById: privatePair, queryTabs: qPrivateFirst, probeByTabId: privateProbes });
  check("?tabId=42 targets claude.ai despite currentWindow returning private uguu.se",
    bound.elements.get("site-host").textContent === "claude.ai" && bound.nativeMessages.every((m) => m.host !== "uguu.se"));

  const selfCorrect = await runTargeting({
    search: "", tabsById: privatePair, queryTabs: qPrivateFirst,
    probeByTabId: new Map([[11, privateProbes.get(11)], [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: false }]]),
  });
  selfCorrect.elements.get("zapper-enabled-toggle").checked = false;
  selfCorrect.elements.get("zapper-enabled-toggle").dispatchEvent({ type: "change" });
  await selfCorrect.advance();
  check("hidden currentWindow tab self-corrects to visible active tab and routes zapper toggle",
    selfCorrect.elements.get("site-host").textContent === "claude.ai"
      && selfCorrect.nativeMessages.find((m) => m.action === "setSiteZapperDisabled")?.hostname === "claude.ai");

  const sideBySide = new Map([
    [20, { id: 20, windowId: 1, active: true, url: "https://left.example/" }],
    [21, { id: 21, windowId: 2, active: true, url: "https://right.example/" }],
  ]);
  const side = await runTargeting({
    tabsById: sideBySide,
    queryTabs: (q) => (q.currentWindow ? [sideBySide.get(20)] : [sideBySide.get(20), sideBySide.get(21)]),
    probeByTabId: new Map([
      [20, { ok: true, host: "left.example", protocol: "https:", visible: true, hasFocus: false }],
      [21, { ok: true, host: "right.example", protocol: "https:", visible: true, hasFocus: true }],
    ]),
  });
  check("visible currentWindow tab is never overridden by another visible window", side.elements.get("site-host").textContent === "left.example");

  const sameWin = new Map([
    [42, { id: 42, windowId: 2, active: true, url: "https://claude.ai/" }],
    [43, { id: 43, windowId: 2, active: true, url: "https://example.org/" }],
  ]);
  const switched = await runTargeting({
    search: "?tabId=42", tabsById: sameWin, queryTabs: () => [sameWin.get(43)],
    probeByTabId: new Map([
      [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: true }],
      [43, { ok: true, host: "example.org", protocol: "https:", visible: true, hasFocus: true }],
    ]),
  });
  assert.equal(switched.elements.get("site-host").textContent, "claude.ai");
  for (const fn of switched.tabListeners.activated) fn({ tabId: 43, windowId: 2 });
  await switched.advance();
  check("same-window tabs.onActivated updates boundTabId", switched.elements.get("site-host").textContent === "example.org");

  const fallbackMap = new Map([[50, { id: 50, windowId: 1, active: true, url: "https://fallback.example/" }]]);
  const stale = await runTargeting({
    search: "?tabId=999", tabsById: fallbackMap, queryTabs: () => [fallbackMap.get(50)],
    probeByTabId: new Map([[50, { ok: true, host: "fallback.example", protocol: "https:", visible: true, hasFocus: true }]]),
  });
  check("stale ?tabId= falls back cleanly to tabs.query", stale.elements.get("site-host").textContent === "fallback.example");
}

// ---------------------------------------------------------------------------
// 2. Site state, userscripts, zapper, noAutoplay, cosmetic filtering, batching
// ---------------------------------------------------------------------------
{
  const nativeMessages = [];
  const runtimeMessages = [];
  const siteScripts = [
    { id: "script-enabled", name: "Enabled Script", disabledForSite: false, running: true },
    { id: "script-disabled", name: "Disabled Script", disabledForSite: true, running: false },
  ];
  const defaultFilterLists = {
    ok: true,
    categories: [
      { id: "Ads", name: "Ads", enabledCount: 1, totalCount: 1, enabled: true, overridden: false },
      { id: "Annoyances", name: "Annoyances", enabledCount: 0, totalCount: 1, enabled: false, overridden: true },
    ],
    lists: [
      { id: "list-ads", name: "AdGuard Base", category: "Ads", categoryName: "Ads", enabled: true, overridden: false },
      { id: "list-annoy", name: "Cookie Notices", category: "Annoyances", categoryName: "Annoyances", enabled: false, overridden: true },
    ],
  };

  let componentsDisabled = false, filterDisabled = true, whitelisted = false, paused = false;
  let rejectCombined = false, relayAsleep = false, failAfterCombinedSave = false, combinedApplyWarning = false;
  let zapperMutationResponse = { ok: true, disabled: true };
  let zapperRules = [];
  let noAutoplayGlobalEnabled = true, noAutoplaySiteAllowedOverride = null;
  let cosmeticGlobalEnabled = true, cosmeticSiteEnabled = true;
  let siteStateHook = null, supportBatchedPopupState = false, batchedPopupHook = null;
  let activeTab = { id: 9, url: "https://example.com/page", active: true, windowId: 1 };

  const makeOverrideState = (globalOn, active) => (globalOn ? (active ? "none" : "excluded") : (active ? "included" : "none"));
  const makeBatchResponse = (overrides = {}) => basePopupState({
    noAutoplayState: { enabled: true, siteAllowed: false, globalEnabled: true, overrideState: "none" },
    pageUserScripts: { siteDisabled: false, userScripts: siteScripts.map((s) => ({ ...s })) },
    ...overrides,
  });

  const nativeHandler = async (message) => {
    nativeMessages.push(message);
    const siteAllowed = noAutoplaySiteAllowedOverride ?? componentsDisabled;
    const pauseObj = { paused, filtersPaused: paused, userScriptsPaused: paused, elementZapperPaused: paused, resumeAvailable: false };
    const cosObj = { ok: true, enabled: cosmeticSiteEnabled, globalEnabled: cosmeticGlobalEnabled, overrideState: makeOverrideState(cosmeticGlobalEnabled, cosmeticSiteEnabled) };
    switch (message?.action) {
      case "getPopupState":
        if (!supportBatchedPopupState) throw new Error("Invalid popup native request");
        return batchedPopupHook ? batchedPopupHook(message) : {
          ok: true, pauseState: pauseObj, siteState: { disabled: filterDisabled, whitelisted, allDisabled: whitelisted || componentsDisabled },
          siteFilterLists: defaultFilterLists, zapperState: { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled },
          noAutoplayState: { enabled: !siteAllowed, siteAllowed, globalEnabled: noAutoplayGlobalEnabled, overrideState: makeOverrideState(noAutoplayGlobalEnabled, !siteAllowed) },
          cosmeticState: cosObj, pageUserScripts: { siteDisabled: componentsDisabled, userScripts: siteScripts.map((s) => ({ ...s })) },
        };
      case "getBlockingPausedState": return pauseObj;
      case "getSiteFilterDisabledState": return siteStateHook ? siteStateHook(message) : { disabled: filterDisabled, whitelisted, allDisabled: whitelisted || componentsDisabled };
      case "getPageUserScripts": return { siteDisabled: componentsDisabled, userScripts: siteScripts.map((s) => ({ ...s })) };
      case "getZapperRules": return { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled };
      case "syncZapperRules": {
        const rem = new Set(message.removed ?? []);
        zapperRules = zapperRules.filter((r) => !rem.has(r));
        for (const r of message.added ?? []) if (!zapperRules.includes(r)) zapperRules.push(r);
        if (message.added === undefined && message.removed === undefined && Array.isArray(message.rules)) zapperRules = [...message.rules];
        return { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled };
      }
      case "getNoAutoplayState": return { enabled: !siteAllowed, siteAllowed, globalEnabled: noAutoplayGlobalEnabled };
      case "setNoAutoplayEnabled": noAutoplayGlobalEnabled = message.enabled === true; return { ok: true, enabled: noAutoplayGlobalEnabled };
      case "setNoAutoplaySiteAllowed": noAutoplaySiteAllowedOverride = message.allowed === true; return { ok: true, enabled: !noAutoplaySiteAllowedOverride, siteAllowed: noAutoplaySiteAllowedOverride, globalEnabled: noAutoplayGlobalEnabled };
      case "setAllSiteComponentsDisabled":
        if (rejectCombined) return { ok: false, error: "Save failed" };
        componentsDisabled = filterDisabled = message.disabled;
        if (failAfterCombinedSave) throw new Error("Response lost after save");
        return { ok: true, disabled: componentsDisabled, requiresFullApply: combinedApplyWarning };
      case "setSiteFilterDisabledState": filterDisabled = message.disabled; componentsDisabled = false; return { disabled: filterDisabled };
      case "setSiteZapperDisabled": return zapperMutationResponse;
      case "getSiteFilterLists": return defaultFilterLists;
      case "setSiteFilterCategoryState":
      case "setSiteFilterListState":
        return {
          ok: true, changed: true, requiresFullApply: true,
          categories: [
            { id: "Ads", name: "Ads", enabled: true, totalCount: 2, enabledCount: 2, overridden: false },
            { id: "Annoyances", name: "Annoyances", enabled: message.enabled === true, totalCount: 1, enabledCount: message.enabled === true ? 1 : 0, overridden: true },
          ],
          lists: [
            { id: "list-ads", name: "EasyList", category: "Ads", categoryName: "Ads", enabled: true, overridden: false },
            { id: "list-annoy", name: "Cookie Notices", category: "Annoyances", categoryName: "Annoyances", enabled: message.enabled === true, overridden: true },
          ],
        };
      case "getSiteCosmeticFilteringState": return cosObj;
      case "setSiteCosmeticFilteringState":
        cosmeticSiteEnabled = message.reset ? cosmeticGlobalEnabled : message.enabled === true;
        return { ok: true, enabled: cosmeticSiteEnabled, globalEnabled: cosmeticGlobalEnabled, overrideState: message.reset ? "none" : makeOverrideState(cosmeticGlobalEnabled, cosmeticSiteEnabled), changed: true, failedTargets: 0, requiresFullApply: false };
      default: return { ok: true };
    }
  };

  const ctx = await createPopup({
    os: "mac",
    tabsQuery: async () => [activeTab],
    tabsGet: async () => activeTab,
    tabSendMessage: async (_id, msg) => (msg?.type === "wblock:pageSupportProbe" ? { ok: true, protocol: "https:", host: "example.com" } : { ok: true }),
    runtimeSendMessage: async (message) => {
      runtimeMessages.push(message);
      if (message?.action === "wblock:popup:nativeMessage") {
        if (relayAsleep) return undefined;
        return { ok: true, response: await nativeHandler(message.message) };
      }
      if (message?.action === "wblock:filterUpdate:getStatus") return { ok: true, state: "idle" };
      if (message?.action === "wblock:menu:getCommands") return { ok: true, commands: [] };
      if (message?.action === "wblock:zapper:getRules") return relayAsleep ? undefined : { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled };
      if (message?.action === "wblock:zapper:syncRules") return relayAsleep ? undefined : nativeHandler({ ...message, action: "syncZapperRules" });
      return { ok: true };
    },
    sendNativeMessage: async (_host, message) => {
      if (!relayAsleep) throw new Error("Native messaging is unavailable in the popup");
      return nativeHandler(message);
    },
  });
  const { sandbox, elements, storage, idbDatabases, deletedDbs, docListeners, tabListeners, reloads, advance, refresh } = ctx;

  const rootClasses = sandbox.document.documentElement.classList;
  assert.ok(!rootClasses.contains("keyboard-used"));
  for (const fn of docListeners.get("keydown") || []) fn({ key: "Tab" });
  assert.ok(rootClasses.contains("keyboard-used"), "show toolbar focus for keyboard navigation");

  // Initial render & userscript per-site controls
  const rows = elements.get("userscripts-list").children;
  const inputs = rows.map((r) => r.children[1].children[0]);
  check("popup init loads page userscripts, keeps them configurable when site blocking is off, and keeps whole-site switch on",
    nativeMessages.some((m) => m.action === "getPageUserScripts" && m.url === "https://example.com/page")
      && elements.get("userscripts-section").hidden === false && rows.length === 2
      && inputs.every((i) => !i.disabled) && inputs[0].checked && !inputs[1].checked
      && elements.get("userscripts-count").textContent === "1"
      && !elements.get("enable-toggle").checked && elements.get("site-enabled-toggle").checked
      && elements.get("error").textContent === "");

  await refresh();
  const refInputs = elements.get("userscripts-list").children.map((r) => r.children[1].children[0]);
  const refreshedUnlocked = refInputs.every((i) => !i.disabled) && refInputs[0].checked && !refInputs[1].checked;
  refInputs[1].checked = true;
  refInputs[1].dispatchEvent({ type: "change" });
  await advance();
  const toggleReq = nativeMessages.find((m) => m.action === "setUserScriptSiteDisabledState");
  check("userscript site toggle writes native, refreshes UI, and reloads tab",
    refreshedUnlocked && toggleReq?.scriptId === "script-disabled" && toggleReq.host === "example.com" && toggleReq.disabled === false
      && elements.get("userscripts-list").children[1].children[1].children[0].checked === true
      && reloads.some((e) => e.tabId === 9));

  // Zapper relay acknowledgment & asleep fallback (stored in IndexedDB, never storage.local)
  const getZapperRec = (h) => idbDatabases.get("wblockZapperState")?.get("sites")?.get(h);
  await vm.runInContext("setSiteZapperDisabled('example.com', true)", sandbox);
  const savedTrue = getZapperRec("example.com")?.meta?.disabled === true && !storage.has("wblock.zapperMeta.v1:example.com");
  zapperMutationResponse = {};
  let rejected = false;
  try { await vm.runInContext("setSiteZapperDisabled('example.com', false)", sandbox); } catch { rejected = true; }
  const keptTrue = getZapperRec("example.com")?.meta?.disabled === true;
  zapperMutationResponse = { ok: true, disabled: false };
  await vm.runInContext("setSiteZapperDisabled('example.com', false)", sandbox);
  check("zapper toggle persists valid acks in IndexedDB and rejects malformed ones",
    savedTrue && rejected && keptTrue && getZapperRec("example.com")?.meta?.disabled === false);

  relayAsleep = true;
  idbDatabases.set("wblockConfigCache", new Map([["cache", new Map([["topFrames", { engineTimestamp: 1, entries: [] }]])]]));
  const asleepState = await vm.runInContext("sendNativeMessage({ action: 'getBlockingPausedState' })", sandbox);
  relayAsleep = false;
  check("asleep relay falls back to direct native and drops IndexedDB config cache",
    asleepState?.paused === false && deletedDbs.includes("wblockConfigCache") && !idbDatabases.has("wblockConfigCache"));

  // Authoritative zapper counts override stale cache; ok:false responses do not wipe rules
  const zapperSites = idbDatabases.get("wblockZapperState")?.get("sites");
  zapperSites?.set("example.com", { rules: [], meta: {} }); zapperRules = [".ad", ".banner"];
  await refresh();
  const nonEmptyOk = elements.get("zapper-count").textContent === "2" && elements.get("zapper-clear").disabled === false;
  const badSyncIgnored = (await vm.runInContext("normalizeNativeZapperState({ ok: false, rules: [] })", sandbox)) === null;
  zapperSites?.set("example.com", { rules: [".stale"], meta: {} }); zapperRules = [];
  await refresh();
  check("authoritative zapper counts override stale cache and ignore ok:false replies",
    nonEmptyOk && badSyncIgnored && elements.get("zapper-count").textContent === "0" && elements.get("zapper-clear").disabled === true);

  // No Autoplay cache fidelity across site overrides
  noAutoplayGlobalEnabled = false; noAutoplaySiteAllowedOverride = false;
  await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
  const na1 = storage.get("wblock.noAutoplay.enabled.v1") === false && !storage.has("wblock.noAutoplayAllow.v1:example.com");
  await vm.runInContext("setNoAutoplaySiteAllowed('example.com', false)", sandbox);
  const na2 = storage.get("wblock.noAutoplay.enabled.v1") === false && !storage.has("wblock.noAutoplayAllow.v1:example.com");
  noAutoplayGlobalEnabled = true; noAutoplaySiteAllowedOverride = true;
  await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
  const na3 = storage.get("wblock.noAutoplay.enabled.v1") === true && storage.get("wblock.noAutoplayAllow.v1:example.com") === true;
  await vm.runInContext("setNoAutoplaySiteAllowed('example.com', true)", sandbox);
  const na4 = storage.get("wblock.noAutoplay.enabled.v1") === true && storage.get("wblock.noAutoplayAllow.v1:example.com") === true;
  noAutoplaySiteAllowedOverride = null;
  check("noAutoplay global cache stays intact under per-site block/allow overrides", na1 && na2 && na3 && na4);

  // Whole-site switch, mixed state, failures, lost response, warning, master-whitelist, pause, unsupported
  const changeToggle = async (id, checked) => {
    elements.get(id).checked = checked;
    elements.get(id).dispatchEvent({ type: "change" });
    await advance(500);
  };
  await changeToggle("site-enabled-toggle", false);
  check("whole-site off uses one native mutation and refreshes every component",
    nativeMessages.filter((m) => m.action === "setAllSiteComponentsDisabled").length === 1
      && !elements.get("site-enabled-toggle").checked && !elements.get("enable-toggle").checked
      && !elements.get("userscripts-site-toggle").checked && !elements.get("zapper-enabled-toggle").checked
      && !elements.get("no-autoplay-site-toggle").checked && elements.get("blocking-status").textContent === "Disabled");
  await changeToggle("site-enabled-toggle", true);
  check("whole-site on restores all components with autoplay blocked",
    elements.get("site-enabled-toggle").checked && elements.get("enable-toggle").checked
      && elements.get("userscripts-site-toggle").checked && elements.get("zapper-enabled-toggle").checked
      && elements.get("no-autoplay-site-toggle").checked);
  await changeToggle("enable-toggle", false);
  check("independent content filtering keeps whole-site switch on and Active",
    elements.get("site-enabled-toggle").checked && !elements.get("enable-toggle").checked && elements.get("blocking-status").textContent === "Active");

  rejectCombined = true; await changeToggle("site-enabled-toggle", false); rejectCombined = false;
  check("failed combined save restores switch and shows error", elements.get("site-enabled-toggle").checked && elements.get("error").textContent.length > 0);
  failAfterCombinedSave = true; const rBefore = reloads.length;
  await changeToggle("site-enabled-toggle", false); failAfterCombinedSave = false;
  check("lost response reconciles committed whole-site state and reloads", !elements.get("site-enabled-toggle").checked && reloads.length > rBefore);
  combinedApplyWarning = true; await changeToggle("site-enabled-toggle", true); combinedApplyWarning = false;
  check("whole-site toggle preserves apply warning", elements.get("error").textContent === "Open wBlock to finish applying filters.");

  whitelisted = true; await sandbox.__refreshPopupForTest();
  const wlLocked = !elements.get("site-enabled-toggle").checked && elements.get("site-enabled-toggle").disabled;
  whitelisted = false; paused = true; await sandbox.__refreshPopupForTest();
  const pauseLocked = elements.get("site-enabled-toggle").disabled;
  paused = false; activeTab = { id: 9, url: "about:blank", active: true, windowId: 1 };
  await refresh();
  check("whitelisted, paused, and unsupported pages lock whole-site switch", wlLocked && pauseLocked && elements.get("site-enabled-toggle").disabled);

  // Open popup follows its tab, ignores unrelated events, guards slow races, and catches up on visibilitychange
  const showTab = (url, id = 9, windowId = 1) => { activeTab = { id, url, active: true, windowId }; };
  const fireUpdated = (tabId, changeInfo, url) => { for (const fn of tabListeners.updated) fn(tabId, changeInfo, { id: tabId, url, active: true, windowId: 1 }); };
  const fireActivated = (tabId, windowId) => { for (const fn of tabListeners.activated) fn({ tabId, windowId }); };

  showTab("https://example.com/page"); await sandbox.__refreshPopupForTest();
  showTab("https://other.test/a"); fireUpdated(9, { url: "https://other.test/a" }, "https://other.test/a"); await advance();
  check("navigating tab reloads popup for new host",
    elements.get("site-host").textContent === "other.test" && nativeMessages.some((m) => m.action === "getPageUserScripts" && m.url === "https://other.test/a"));

  const loadsBefore = nativeMessages.filter((m) => m.action === "getBlockingPausedState").length;
  fireUpdated(42, { url: "https://elsewhere.test/" }, "https://elsewhere.test/");
  fireActivated(43, 2);
  fireUpdated(9, { title: "Title only" }, "https://other.test/a");
  await advance();
  check("other tabs, windows, and title-only changes leave popup alone",
    nativeMessages.filter((m) => m.action === "getBlockingPausedState").length === loadsBefore);

  showTab("https://switched.test/", 10); fireActivated(10, 1); await advance();
  check("switching tabs in popup's window reloads it", elements.get("site-host").textContent === "switched.test");

  const slowDef = deferred();
  siteStateHook = (m) => (m.host === "slow.test" ? slowDef.promise : { disabled: false, whitelisted: false, allDisabled: false });
  showTab("https://slow.test/", 10); fireUpdated(10, { url: "https://slow.test/" }, "https://slow.test/"); await advance();
  const lockedWhileSlow = elements.get("enable-toggle").disabled && elements.get("zapper-enabled-toggle").disabled;
  showTab("https://fast.test/", 10); fireUpdated(10, { url: "https://fast.test/" }, "https://fast.test/"); await advance();
  slowDef.resolve({ disabled: true, whitelisted: true, allDisabled: true }); await advance();
  siteStateHook = null;
  check("slow load locks controls and cannot overwrite newer host/state",
    lockedWhileSlow && elements.get("site-host").textContent === "fast.test" && elements.get("enable-toggle").checked
      && !elements.get("enable-toggle").disabled && elements.get("blocking-status").textContent === "Active");

  sandbox.document.hidden = true;
  showTab("https://background.test/", 10); fireUpdated(10, { status: "complete" }, "https://background.test/"); await advance();
  const stayedFast = elements.get("site-host").textContent === "fast.test";
  sandbox.document.hidden = false;
  for (const fn of docListeners.get("visibilitychange") || []) fn();
  await advance();
  check("hidden popup skips reload and catches up when shown", stayedFast && elements.get("site-host").textContent === "background.test");

  // Content Filtering disclosure + Cosmetic Filtering overrides & reset + Site Overrides footer
  filterDisabled = false; whitelisted = false; componentsDisabled = false; paused = false;
  cosmeticGlobalEnabled = true; cosmeticSiteEnabled = true;
  elements.get("filter-lists-panel").hidden = true;
  await refresh();
  // Safari may defer animation frames while resizing the popover.
  const originalFrame = sandbox.requestAnimationFrame;
  sandbox.requestAnimationFrame = () => {};
  sandbox.getComputedStyle = () => ({ transitionDuration: "0.25s" });
  const collapsedOk = elements.get("filter-lists-panel").hidden === true && elements.get("filter-lists-count").textContent === "1/2";
  elements.get("filter-lists-toggle").dispatchEvent({ type: "click" });
  await advance();
  assert.ok(elements.get("filter-lists-panel").classList.contains("is-open"), "start expanding without waiting for two popup frames");
  sandbox.requestAnimationFrame = originalFrame;
  sandbox.getComputedStyle = () => ({ transitionDuration: "0s" });
  const expandedOk = elements.get("filter-lists-panel").hidden === false
    && elements.get("filter-lists-toggle").getAttribute("aria-expanded") === "true"
    && elements.get("cosmetic-site-toggle").checked === true && !elements.get("cosmetic-site-toggle").disabled
    && elements.get("cosmetic-override-meta").hidden === true;

  const relBeforeCos = reloads.length;
  const clrBeforeCos = runtimeMessages.filter((m) => m.action === "wblock:clearCache").length;
  elements.get("cosmetic-site-toggle").checked = false;
  elements.get("cosmetic-site-toggle").dispatchEvent({ type: "change" });
  await advance();
  const cosOffOk = nativeMessages.some((m) => m.action === "setSiteCosmeticFilteringState" && m.enabled === false)
    && runtimeMessages.filter((m) => m.action === "wblock:clearCache").length > clrBeforeCos
    && reloads.length > relBeforeCos && !elements.get("cosmetic-site-toggle").checked;

  cosmeticGlobalEnabled = false; cosmeticSiteEnabled = false;
  await refresh();
  const globOffOk = !elements.get("cosmetic-site-toggle").checked && !elements.get("cosmetic-site-toggle").disabled
    && elements.get("cosmetic-override-text").textContent === "Off in Settings";
  elements.get("cosmetic-site-toggle").checked = true;
  elements.get("cosmetic-site-toggle").dispatchEvent({ type: "change" });
  await advance();
  const incOk = elements.get("cosmetic-site-toggle").checked
    && elements.get("cosmetic-override-text").textContent === "On for this site only"
    && !elements.get("cosmetic-override-reset").hidden;
  elements.get("cosmetic-override-reset").dispatchEvent({ type: "click" });
  await advance();
  const resetOk = nativeMessages.some((m) => m.action === "setSiteCosmeticFilteringState" && m.reset === true) && !elements.get("cosmetic-site-toggle").checked;

  cosmeticGlobalEnabled = true; cosmeticSiteEnabled = true; filterDisabled = true;
  await refresh();
  check("Content Filtering disclosure, Cosmetic Filtering toggles/reset/locking, and Site Overrides footer",
    collapsedOk && expandedOk && cosOffOk && globOffOk && incOk && resetOk
      && elements.get("cosmetic-site-toggle").disabled === true && elements.get("site-overrides-footer").hidden === false);

  // Render-once & noAutoplay legacy migration fetch counts
  showTab("https://render-once.test/", 9);
  elements.get("userscripts-list").innerHtmlSetCount = 0;
  await refresh();
  check("fallback refreshUi renders userscripts list once", elements.get("userscripts-list").innerHtmlSetCount === 1);

  const countNA = () => nativeMessages.filter((m) => m.action === "getNoAutoplayState").length;
  storage.set("wblock.noAutoplay.nativeMigrated.v1", true);
  let n0 = countNA(); await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
  const mig1 = countNA() === n0 + 1;
  storage.delete("wblock.noAutoplay.nativeMigrated.v1");
  for (const k of [...storage.keys()]) if (k.startsWith("wblock.noAutoplayAllow.v1:")) storage.delete(k);
  storage.set("wblock.noAutoplay.enabled.v1", false);
  n0 = countNA(); await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
  const mig2 = countNA() === n0 + 1 && storage.get("wblock.noAutoplay.nativeMigrated.v1") === true;
  storage.delete("wblock.noAutoplay.nativeMigrated.v1");
  storage.set("wblock.noAutoplayAllow.v1:legacy.test", true);
  n0 = countNA(); const w0 = nativeMessages.filter((m) => m.action === "setNoAutoplaySiteAllowed" && m.host === "legacy.test").length;
  await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
  const mig3 = countNA() === n0 + 2 && nativeMessages.filter((m) => m.action === "setNoAutoplaySiteAllowed" && m.host === "legacy.test").length === w0 + 1;
  storage.delete("wblock.noAutoplayAllow.v1:legacy.test");
  check("getNoAutoplayState skips redundant fetches unless legacy migration writes", mig1 && mig2 && mig3);

  // Batched getPopupState path, stale batch guard, error surfacing, quota resilience, scroll preservation, pause modes (#1227)
  supportBatchedPopupState = true; filterDisabled = false; whitelisted = false; componentsDisabled = false; paused = false;
  cosmeticGlobalEnabled = true; cosmeticSiteEnabled = false; noAutoplayGlobalEnabled = true; noAutoplaySiteAllowedOverride = true;
  zapperRules = [".ad-slot"];
  storage.set("wblock.noAutoplay.nativeMigrated.v1", true);
  storage.delete("wblock.zapperRules.v1:batched.test"); storage.delete("wblock.zapperMeta.v1:batched.test");
  showTab("https://batched.test/article", 12);
  const msgStart = nativeMessages.length, rtStart = runtimeMessages.length;
  elements.get("userscripts-list").innerHtmlSetCount = 0;
  await refresh();
  const batchNative = nativeMessages.slice(msgStart);
  const indiv = new Set(["getBlockingPausedState", "getSiteFilterDisabledState", "getSiteFilterLists", "getZapperRules", "getNoAutoplayState", "getSiteCosmeticFilteringState", "getPageUserScripts"]);
  check("batched getPopupState loads all controls in one native call and renders userscripts once",
    batchNative.filter((m) => m.action === "getPopupState" && m.host === "batched.test" && m.url === "https://batched.test/article").length === 1
      && batchNative.every((m) => !indiv.has(m.action))
      && !runtimeMessages.slice(rtStart).some((m) => m.action === "wblock:zapper:getRules")
      && elements.get("userscripts-list").innerHtmlSetCount === 1
      && elements.get("site-host").textContent === "batched.test" && elements.get("blocking-status").textContent === "Active"
      && elements.get("enable-toggle").checked && elements.get("site-enabled-toggle").checked
      && elements.get("filter-lists-count").textContent === "1/2" && !elements.get("cosmetic-site-toggle").checked
      && elements.get("cosmetic-override-text").textContent === "Off on this site" && !elements.get("no-autoplay-site-toggle").checked
      && elements.get("zapper-count").textContent === "1" && elements.get("userscripts-count").textContent === "1"
      && !elements.get("site-overrides-footer").hidden);

  const staleBatchDef = deferred();
  batchedPopupHook = (m) => (m.host === "slow-batch.test" ? staleBatchDef.promise : makeBatchResponse());
  showTab("https://slow-batch.test/", 12); fireUpdated(12, { url: "https://slow-batch.test/" }, "https://slow-batch.test/"); await advance();
  showTab("https://fast-batch.test/", 12); fireUpdated(12, { url: "https://fast-batch.test/" }, "https://fast-batch.test/"); await advance();
  staleBatchDef.resolve(makeBatchResponse({ pauseState: { paused: true, filtersPaused: true, userScriptsPaused: true, elementZapperPaused: true, resumeAvailable: false }, siteState: { disabled: true, whitelisted: true, allDisabled: true } }));
  await advance();
  check("stale batched load cannot overwrite newer host or controls",
    elements.get("site-host").textContent === "fast-batch.test" && elements.get("enable-toggle").checked && elements.get("blocking-status").textContent === "Active");

  for (const errMsg of ['Invalid popup sender {"tab":false}', "Native message relay failed"]) {
    const start = nativeMessages.length;
    batchedPopupHook = () => { throw new Error(errMsg); };
    await refresh();
    const actions = nativeMessages.slice(start).map((m) => m.action);
    check(`error "${errMsg}" surfaces without fallback calls`,
      actions.length === 1 && actions[0] === "getPopupState" && elements.get("error").textContent.includes(errMsg));
  }

  batchedPopupHook = null;
  const origSet = sandbox.browser.storage.local.set;
  sandbox.browser.storage.local.set = async () => { throw new Error("QuotaExceededError"); };
  await refresh();
  sandbox.browser.storage.local.set = origSet;
  check("storage failure during batched zapper reconciliation does not abort load",
    elements.get("blocking-status").textContent === "Active" && elements.get("error").textContent === "");

  // Scroll preservation inside Content Filtering toggle
  const popupBody = elements.get("popup-body");
  const scroller = sandbox.document.scrollingElement;
  const filterListEl = elements.get("filter-lists-list");
  await refresh();
  const initialFirst = filterListEl.children[0];
  const toggleInput = filterListEl.children[1]?.children?.[1]?.children?.[0];
  popupBody.scrollTop = 180; scroller.scrollTop = 180;
  toggleInput.checked = true; toggleInput.dispatchEvent({ type: "change" });
  await advance();
  check("toggling inside Content Filtering preserves scroll position",
    popupBody.scrollTop === 180 && scroller.scrollTop === 180 && filterListEl.children[0] === initialFirst && !elements.get("error").hidden);

  // Full pause vs filters-only pause (#1227)
  batchedPopupHook = () => makeBatchResponse({
    pauseState: { paused: true, filtersPaused: true, userScriptsPaused: true, elementZapperPaused: true, resumeAvailable: true },
    noAutoplayState: { enabled: false, siteAllowed: true, globalEnabled: true, overrideState: "none" },
  });
  await refresh();
  const fullPauseOk = elements.get("no-autoplay-site-toggle").disabled && elements.get("cosmetic-site-toggle").disabled;
  batchedPopupHook = () => makeBatchResponse({
    pauseState: { paused: true, filtersPaused: true, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: true },
  });
  await refresh();
  check("full pause locks autoplay+cosmetic; filters-only pause keeps autoplay usable (#1227)",
    fullPauseOk && !elements.get("no-autoplay-site-toggle").disabled && elements.get("cosmetic-site-toggle").disabled);

  // lockSiteControls disables nested rows + override resets, and unsupported diagnostics omit URL/host
  batchedPopupHook = null;
  await refresh();
  await vm.runInContext("renderZapperRules(['.x']); lockSiteControls();", sandbox);
  const lockedAll = elements.get("cosmetic-override-reset").disabled
    && elements.get("autoplay-override-reset").disabled
    && sandbox.document.querySelectorAll(".filter-scope-toggle, .userscript-toggle, .rule-delete").every((el) => el.disabled);
  const diagBefore = nativeMessages.length;
  showTab("safari-web-extension://abc/secret.html", 12);
  await refresh();
  const diag = nativeMessages.slice(diagBefore).find((m) => m.action === "logExtensionDiagnostic" && m.fields?.event === "popup_support_fallback");
  check("lockSiteControls disables nested controls and unsupported diagnostic omits url/host",
    lockedAll && diag?.fields?.protocol === "safari-web-extension:" && !("url" in diag.fields) && !("host" in diag.fields));

  // Asleep background zapper fallback: issues one-time token, flushes verified delta to native, rejects forged tokens (#1041)
  showTab("https://example.com/page", 9);
  zapperRules = [];
  supportBatchedPopupState = true;
  batchedPopupHook = null;
  relayAsleep = true;
  const insertedCss = [];
  let lastActivateMsg = null;
  sandbox.browser.scripting = {
    executeScript: async () => [],
    insertCSS: async (arg) => { insertedCss.push(arg); },
  };
  sandbox.browser.tabs.sendMessage = async (_id, msg) => {
    if (msg?.type === "wblock:pageSupportProbe") return { ok: true, protocol: "https:", host: "example.com" };
    if (msg?.type === "wblock:zapper:activate") { lastActivateMsg = msg; return { ok: true, handledBy: "zapper-content" }; }
    return { ok: true };
  };
  await refresh();
  await vm.runInContext("activateZapperInTab(9)", sandbox);
  const issuedToken = lastActivateMsg?.fallbackToken || "";
  const sessionInIdb = idbDatabases.get("wblockZapperState")?.get("sites")?.get("__asleepFallbackSession__");
  // Forged token must be ignored without touching native
  storage.set("wblock.zapperPendingFallback.v1", { token: "forged-token", hostname: "example.com", rules: [".evil"], added: [".evil"], removed: [] });
  await refresh();
  const forgedRejected = zapperRules.length === 0 && !storage.has("wblock.zapperPendingFallback.v1");
  // Valid token flushes to native via direct fallback and applies USER CSS
  await vm.runInContext("activateZapperInTab(9)", sandbox);
  const validToken = lastActivateMsg?.fallbackToken || "";
  storage.set("wblock.zapperPendingFallback.v1", { token: validToken, hostname: "example.com", rules: ["#zapped-ad"], added: ["#zapped-ad"], removed: [] });
  await refresh();
  relayAsleep = false;
  check("asleep background zapper stages via IndexedDB token, flushes to native, injects USER CSS, and rejects forged tokens (#1041)",
    issuedToken.length >= 16 && sessionInIdb?.token === issuedToken && forgedRejected
      && zapperRules.includes("#zapped-ad") && elements.get("zapper-count").textContent === "1"
      && !storage.has("wblock.zapperPendingFallback.v1")
      && insertedCss.some((c) => c.origin === "USER" && c.css.includes("#zapped-ad")));
}

{
  const directionFor = async (locale) => {
    const messages = JSON.parse(fs.readFileSync(path.join(resDir, "_locales", locale, "messages.json"), "utf8"));
    const tab = { id: 1, url: "https://example.com/", active: true, windowId: 1 };
    const { sandbox } = await createPopup({
      getMessage: (key) => messages[key]?.message ?? "",
      tabsQuery: async () => [tab], tabsGet: async () => tab, tabSendMessage: async () => ({ ok: true, protocol: "https:", host: "example.com" }),
      runtimeSendMessage: async (msg) => msg?.action === "wblock:popup:nativeMessage" ? { ok: true, response: basePopupState() } : { ok: true, commands: [] },
    });
    return sandbox.document.documentElement.dir || "ltr";
  };
  const directions = await Promise.all(["en", "ja", "ar", "fa"].map(directionFor));
  check("popup lays out right to left only in Arabic and Persian", directions.join() === "ltr,ltr,rtl,rtl", directions.join());
}

{
  const qualityHiddenOn = async (host) => {
    const tab = { id: 1, url: `https://${host}/`, active: true, windowId: 1 };
    const { sandbox, elements } = await createPopup({
      tabsQuery: async () => [tab], tabsGet: async () => tab, tabSendMessage: async () => ({ ok: true, protocol: "https:", host }),
      runtimeSendMessage: async (msg) => msg?.action === "wblock:popup:nativeMessage" ? { ok: true, response: { ...basePopupState(), host } } : { ok: true, commands: [] },
    });
    return elements.get("youtube-quality")?.hidden ?? sandbox.document.getElementById("youtube-quality").hidden;
  };
  const hidden = await Promise.all(["www.youtube.com", "m.youtube.com", "music.youtube.com", "example.com"].map(qualityHiddenOn));
  check("YouTube video quality shows on YouTube but not on YouTube Music", hidden.join() === "false,false,true,true", hidden.join());
}

// Sleep timer (#1305)
{
  const sleepOn = async (host, remainingMs = 0) => {
    const tab = { id: 1, url: `https://${host}/`, active: true, windowId: 1 }, sent = [];
    const { sandbox, elements } = await createPopup({
      tabsQuery: async () => [tab], tabsGet: async () => tab,
      tabSendMessage: async (_id, msg) => {
        if (msg?.type !== "wblock:sleepTimer") return { ok: true, protocol: "https:", host };
        sent.push(msg.minutes);
        return { ok: true, remainingMs: msg.minutes === undefined ? remainingMs : msg.minutes * 60000 };
      },
      runtimeSendMessage: async (msg) => msg?.action === "wblock:popup:nativeMessage" ? { ok: true, response: { ...basePopupState(), host } } : { ok: true, commands: [] },
    });
    await settle(20);
    const el = (id) => elements.get(id) ?? sandbox.document.getElementById(id);
    return { section: el("youtube-sleep"), select: el("youtubeSleep"), sent };
  };
  const [idle, running, elsewhere] = await Promise.all([sleepOn("m.youtube.com"), sleepOn("music.youtube.com", 11.2 * 60000), sleepOn("example.com")]);
  idle.select.value = "30"; await idle.select.onchange();
  check("sleep timer shows on YouTube only, displays the time left, and sends the chosen minutes to the page",
    idle.section.hidden === false && idle.sent.at(-1) === 30 && idle.select.value === "30"
      && running.section.hidden === false && running.select.value === "12"
      && elsewhere.section.hidden !== false && elsewhere.sent.length === 0,
    JSON.stringify({ idle: idle.sent, hidden: elsewhere.section.hidden, running: running.select.value }));
}

// Fix This Site (#1289): idle, fixing, done. Native owns the outcome.
{
  const makeSiteFix = async ({ os = "mac", incognito = false, siteFix = { done: false }, onFix, onZapper, pauseState } = {}) => {
    const tab = { id: 7, url: "https://shop.example/cart", active: true, windowId: 1, incognito };
    const state = { siteFix, requests: [], started: 0, updateStates: [] };
    const ctx = await createPopup({
      os, tabsQuery: async () => [tab], tabsGet: async () => tab,
      tabSendMessage: async () => ({ ok: true, protocol: "https:", host: "shop.example" }),
      runtimeSendMessage: async (msg) => {
        if (msg?.action === "wblock:filterUpdate:getStatus") return { ok: true, state: state.updateStates.shift() ?? "idle" };
        if (msg?.action === "wblock:filterUpdate:start") { state.started += 1; return { ok: true, state: "running" }; }
        if (msg?.action !== "wblock:popup:nativeMessage") return { ok: true, commands: [] };
        const request = msg.message;
        state.requests.push(request);
        if (request.action === "getPopupState") return { ok: true, response: basePopupState({ siteFix: state.siteFix, zapperState: { ok: true, rules: [".promo"], disabled: state.zapperDisabled === true }, ...(pauseState ? { pauseState } : {}) }) };
        if (request.action === "setSiteFix") return onFix(request, state);
        if (request.action === "setSiteZapperDisabled") return onZapper(request, state);
        if (request.action === "getSiteReportURL") return { ok: true, response: { ok: true, url: `https://report.example/?host=${request.host ?? ""}` } };
        return { ok: true, response: { ok: true } };
      },
    });
    const el = (id) => ctx.elements.get(id) ?? ctx.sandbox.document.getElementById(id);
    const shown = () => ["site-fix", "site-fix-start", "site-fix-result", "site-fix-undo", "site-fix-open", "site-fix-report"]
      .filter((id) => !el(id).hidden && !(/open|report/.test(id) && el("site-fix-result").hidden)).map((id) => id.replace(/^site-fix-?/, "") || "row").join();
    const tap = (id) => el(id).dispatchEvent({ type: "click" });
    // Safari reports the reload the popover asked for, which refreshes the popover.
    const pageLoaded = async () => {
      for (const fn of ctx.tabListeners.updated) fn(tab.id, { status: "complete" }, tab);
      await ctx.advance();
    };
    return { ...ctx, state, el, shown, tap, pageLoaded, fixes: () => state.requests.filter((r) => r.action === "setSiteFix") };
  };
  const reply = (state, siteFix, extra = {}) => {
    state.siteFix = siteFix;
    state.zapperDisabled = extra.zapperDisabled === true;
    return { ok: true, response: { ok: true, siteFix, applying: false, zapperDisabled: false, requiresFullApply: false, ...extra } };
  };
  const reset = { done: true, changed: true, needsApp: false };

  const gate = deferred();
  const p = await makeSiteFix({ onFix: async (request, state) => { await gate.promise; return reply(state, request.undo ? { done: false } : reset, { zapperDisabled: !request.undo }); } });
  const idle = p.shown();
  p.tap("site-fix-start"); p.tap("site-fix-start");
  await settle();
  const fixing = p.shown() === "row,start" && p.el("site-fix-start").disabled && p.el("site-fix-start").textContent === "Fixing…" && p.el("site-enabled-toggle").disabled;
  gate.resolve();
  await p.advance();
  check("Fix This Site sends one request, reloads the page and offers Undo",
    idle === "row,start" && fixing && p.fixes().length === 1 && p.fixes()[0].host === "shop.example" && p.fixes()[0].undo === false
      && p.reloads.length === 1 && p.state.started === 0 && p.shown() === "row,result,undo,report" && p.el("site-fix-status").textContent === "Site reset"
      && !p.el("site-enabled-toggle").disabled, `${idle} | ${fixing} | ${p.shown()}`);
  check("a fix records the zapper switch it changed",
    p.idbDatabases.get("wblockZapperState")?.get("sites")?.get("shop.example")?.meta?.disabled === true);
  p.tap("site-fix-undo");
  await p.advance();
  check("Undo reverts, reloads and brings the button back", p.fixes()[1]?.undo === true && p.reloads.length === 2 && p.shown() === "row,start");

  const reopened = await makeSiteFix({ siteFix: reset });
  check("a reopened popover still offers Undo", reopened.shown() === "row,result,undo,report");
  reopened.tap("site-fix-report");
  await reopened.advance();
  const privateTab = await makeSiteFix({ siteFix: reset, incognito: true });
  privateTab.tap("site-fix-report");
  await privateTab.advance();
  check("the report names the site, except in a private window",
    reopened.openedURLs[0] === "https://report.example/?host=shop.example" && privateTab.openedURLs[0] === "https://report.example/?host="
      && !("host" in privateTab.state.requests.find((r) => r.action === "getSiteReportURL")));

  // With extra lists still on, "Still not working?" tries without them before it offers the report.
  const extra = await makeSiteFix({ siteFix: { ...reset, more: true }, onFix: async (_, state) => reply(state, { ...reset, more: false }) });
  extra.tap("site-fix-report");
  await extra.advance();
  const steppedOnce = extra.fixes().length === 1 && extra.fixes()[0].more === true && extra.fixes()[0].undo === false && extra.openedURLs.length === 0 && extra.reloads.length === 1;
  extra.tap("site-fix-report");
  await extra.advance();
  check("Still not working? turns off extra lists first, then reports", steppedOnce && extra.fixes().length === 1 && extra.openedURLs.length === 1);
  const extraFailed = await makeSiteFix({ siteFix: { ...reset, more: true }, onFix: async () => ({ ok: true, response: { ok: false, error: "Failed" } }) });
  extraFailed.tap("site-fix-report");
  await extraFailed.advance();
  check("a failed second step says so and keeps Undo", extraFailed.el("error").textContent.length > 0 && extraFailed.shown() === "row,result,undo,report");

  const nothing = { done: true, changed: false, needsApp: false };
  const plain = await makeSiteFix({ onFix: async (_, state) => { state.updateStates = ["running", "no_change"]; return reply(state, nothing); } });
  plain.tap("site-fix-start");
  for (let i = 0; i < 6; i += 1) await plain.advance(500);
  const plainPhone = await makeSiteFix({ os: "ios", onFix: async (_, state) => reply(state, nothing) });
  plainPhone.tap("site-fix-start");
  await plainPhone.advance(2000);
  check("a site on defaults checks lists on Mac, reloads, and has nothing to undo",
    plain.state.started === 1 && plainPhone.state.started === 0
      && [plain, plainPhone].every((x) => x.reloads.length === 1 && x.shown() === "row,result,report" && x.el("site-fix-status").textContent === "Page reloaded"));

  // The Mac app applies in the background; the page reloads only once it has.
  const applying = await makeSiteFix({ onFix: async (_, state) => { state.updateStates = ["running", "running", "succeeded"]; return reply(state, { ...reset, needsApp: true }, { applying: true, requiresFullApply: true }); } });
  applying.tap("site-fix-start");
  await settle();
  const waited = applying.reloads.length === 0 && applying.shown() === "row,start";
  applying.state.siteFix = reset;
  await applying.advance(2000);
  check("a background apply finishes before the reload", waited && applying.reloads.length === 1 && applying.shown() === "row,result,undo,report");

  const phone = await makeSiteFix({ os: "ios", onFix: async (_, state) => reply(state, { ...reset, needsApp: true }, { requiresFullApply: true }) });
  phone.tap("site-fix-start");
  await phone.advance();
  check("iPhone asks for the app when only the app can finish", phone.shown() === "row,result,undo,open");

  // The Element Zapper switch has the same limit: rules compiled before it was turned off stay until an apply.
  const switchZapper = async (popup, on) => {
    popup.el("zapper-enabled-toggle").checked = on;
    popup.el("zapper-enabled-toggle").dispatchEvent({ type: "change" });
    await settle();
  };
  const zapperReply = (extra, updates = []) => async (request, state) => {
    state.zapperDisabled = request.disabled; state.updateStates = updates;
    return { ok: true, response: { ok: true, disabled: request.disabled, ...(request.disabled ? extra : {}) } };
  };
  const macZapper = await makeSiteFix({ onZapper: zapperReply({ requiresFullApply: true, applying: true }, ["running", "running", "running", "succeeded"]) });
  await switchZapper(macZapper, false);
  const reloadedNow = macZapper.reloads.length === 1 && macZapper.el("error").textContent === "";
  for (let i = 0; i < 6; i += 1) await macZapper.advance(500);
  const reloadedAfter = macZapper.reloads.length === 2 && macZapper.el("error").textContent === "";
  await switchZapper(macZapper, true);
  await macZapper.advance(500);
  check("turning the zapper off on Mac reloads now and again once applied; turning it on reloads once",
    reloadedNow && reloadedAfter && macZapper.reloads.length === 3 && macZapper.state.requests.find((r) => r.action === "setSiteZapperDisabled").apply === true,
    `${reloadedNow} ${reloadedAfter} ${macZapper.reloads.length}`);
  const macFailed = await makeSiteFix({ onZapper: zapperReply({ requiresFullApply: true, applying: true }, ["running", "running", "running", "failed"]) });
  await switchZapper(macFailed, false);
  for (let i = 0; i < 6; i += 1) await macFailed.advance(500);
  const phoneZapper = await makeSiteFix({ os: "ios", onZapper: zapperReply({ requiresFullApply: true, applying: false }) });
  await switchZapper(phoneZapper, false);
  await phoneZapper.advance();
  await macFailed.pageLoaded();
  await phoneZapper.pageLoaded();
  const noRules = await makeSiteFix({ os: "ios", onZapper: zapperReply({}) });
  await switchZapper(noRules, false);
  await noRules.advance();
  check("turning the zapper off says when only the app can finish",
    [macFailed, phoneZapper].every((x) => /Open wBlock to finish/.test(x.el("error").textContent) && x.reloads.length === 1)
      && noRules.el("error").textContent === "" && noRules.reloads.length === 1,
    [macFailed, phoneZapper, noRules].map((x) => `${x.el("error").textContent}/${x.reloads.length}`).join(" | "));

  const failed = await makeSiteFix({ onFix: async () => ({ ok: true, response: { ok: false, error: "Failed" } }) });
  failed.tap("site-fix-start");
  await failed.advance();
  const lost = await makeSiteFix({ onFix: async (_, state) => { state.siteFix = reset; throw new Error("timed out"); } });
  lost.tap("site-fix-start");
  await lost.advance();
  check("a failed fix says so, and a lost reply trusts what was saved",
    failed.shown() === "row,start" && failed.el("error").textContent.length > 0 && failed.reloads.length === 0
      && lost.shown() === "row,result,undo,report" && lost.el("error").textContent === "");

  const all = { paused: true, filtersPaused: true, userScriptsPaused: true, elementZapperPaused: true, resumeAvailable: false };
  const paused = await makeSiteFix({ pauseState: all });
  const upgrading = await makeSiteFix({ pauseState: { ...all, paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, needsAppUpgrade: true } });
  check("the row steps aside while wBlock is paused or waiting for its update", paused.el("site-fix").hidden && upgrading.el("site-fix").hidden);
}

{
  const localesDir = path.join(resDir, "_locales");
  const enKeys = Object.keys(JSON.parse(fs.readFileSync(path.join(localesDir, "en", "messages.json"), "utf8")));
  const locales = fs.readdirSync(localesDir).filter((name) => fs.existsSync(path.join(localesDir, name, "messages.json"))).sort();
  const mismatches = [];
  for (const locale of locales) {
    const entries = JSON.parse(fs.readFileSync(path.join(localesDir, locale, "messages.json"), "utf8"));
    const missing = enKeys.filter((k) => typeof entries[k]?.message !== "string" || !entries[k].message.trim());
    const extra = Object.keys(entries).filter((k) => !enKeys.includes(k));
    if (missing.length || extra.length) mismatches.push({ locale, missing, extra });
  }
  check("all popup locales define every en/messages.json key with non-empty text",
    locales.length > 1 && mismatches.length === 0, JSON.stringify(mismatches));
}

suite.finish();
