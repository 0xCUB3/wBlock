// Regression tests for dynamic content script registration, Safari <16.4 fallback,
// procedural per-origin warming, content.js probe/guards, and zapper picker split.
//
// Run: node scripts/test_dynamic_content_scripts.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";
import { runtimeMessageListener } from "./helpers/runtime-message.mjs";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const resDir = path.join(repoRoot, "wBlock Scripts (iOS)", "Resources");

let failures = 0;
const check = (name, cond) => {
  console.log(`${cond ? "PASS" : "FAIL"}: ${name}`);
  if (!cond) failures += 1;
};
const flush = () => new Promise(resolve => setTimeout(resolve, 35));

function loadBackgroundHarness({
  source,
  canRegister = true,
  dynamicState = { userScriptsActive: false, zapperActive: false, zapperHosts: [], zapperPaused: false, hasAnyZapperHostState: false },
  tabs = [],
  initialRegisteredScripts = [],
  rejectHostMatches = false,
  rejectMatchOriginAsFallback = false,
  rejectUserscriptRegister = false,
  nativeHandler = null,
} = {}) {
  let currentDynamicState = { ...dynamicState };
  let registeredScripts = initialRegisteredScripts.slice();
  let registerCalls = 0;
  const storage = {};
  const executed = [];
  const sentTabMessages = [];
  const nativeMessages = [];
  let portOnMessage = null;
  let onMessage = null;
  let contextMenuClick = null;

  const browser = {
    runtime: {
      getURL: rel => `safari-web-extension://test/${rel}`,
      sendNativeMessage: async (_appId, msg) => {
        nativeMessages.push(msg);
        if (nativeHandler) {
          const custom = await nativeHandler(msg);
          if (custom !== undefined) return custom;
        }
        if (msg.action === "getDynamicScriptsState") return { ok: true, ...currentDynamicState };
        if (msg.action === "getZapperRules") return { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false };
        if (msg.action === "syncZapperRules") return { ok: true, rules: msg.rules || [] };
        if (msg.action === "setSiteZapperDisabled") return { ok: true, disabled: msg.disabled === true };
        if (msg.action === "getNoAutoplayState") return { active: false };
        if (msg.action === "getGlobalPrivacyControlState") return { enabled: false };
        if (msg.action === "getRemoveParamDNRRules") return { ok: true, version: "v0", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
        if (msg.action === "getBlockedCountDNRRules") return { ok: true, enabled: false, version: "", count: 0, rules: [] };
        if (msg.action === "reportRedirectDNRStatus") return { ok: true };
        if (msg.action === "getBlockingState") return { disabled: false, paused: false };
        if (msg.action === "getBlockingPausedState") return { paused: false };
        if (msg.payload) {
          return {
            payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 1, disabled: false, paused: false },
            ...(msg.includeUserScripts ? { userScripts: [], zapper: { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false } } : {}),
          };
        }
        return { ok: true };
      },
      onMessage: { addListener: fn => { onMessage = runtimeMessageListener(fn); } },
      connectNative: () => ({
        onMessage: { addListener: fn => { portOnMessage = fn; } },
        onDisconnect: { addListener() {} },
      }),
      onInstalled: { addListener() {} },
      onStartup: { addListener() {} },
    },
    storage: {
      local: {
        get: async key => {
          if (typeof key === "string") return Object.hasOwn(storage, key) ? { [key]: storage[key] } : {};
          if (Array.isArray(key)) {
            const out = {};
            for (const k of key) if (Object.hasOwn(storage, k)) out[k] = storage[k];
            return out;
          }
          return { ...storage };
        },
        set: async items => { Object.assign(storage, items); },
        remove: async key => { delete storage[key]; },
      },
    },
    permissions: { contains: async () => true },
    extension: { isAllowedIncognitoAccess: async () => true },
    tabs: {
      query: async () => tabs.slice(),
      get: async id => tabs.find(t => t.id === id) || { id, url: "https://example.com/" },
      sendMessage: async (tabId, msg, opts) => { sentTabMessages.push({ tabId, msg, opts }); return { ok: true }; },
      onUpdated: { addListener() {} },
      onActivated: { addListener() {} },
      onCreated: { addListener() {} },
      onRemoved: { addListener() {} },
    },
    contextMenus: {
      removeAll: async () => {},
      create: async () => {},
      onClicked: { addListener: fn => { contextMenuClick = fn; } },
    },
    scripting: {
      executeScript: async injection => { executed.push(injection); return [{ result: false }]; },
      insertCSS: async () => {},
      ...(canRegister ? {
        registerContentScripts: async scripts => {
          registerCalls += 1;
          for (const s of scripts) {
            if (rejectMatchOriginAsFallback && Object.hasOwn(s, "matchOriginAsFallback")) {
              throw new Error("matchOriginAsFallback unsupported");
            }
            if (rejectUserscriptRegister && s.id === "wblock-userscripts") {
              throw new Error("userscript registration failed");
            }
            if (rejectHostMatches && s.id === "wblock-zapper" && !s.matches.includes("<all_urls>")) {
              throw new Error("invalid host pattern");
            }
            registeredScripts = registeredScripts.filter(x => x.id !== s.id).concat([s]);
          }
        },
        unregisterContentScripts: async ({ ids }) => {
          registeredScripts = registeredScripts.filter(x => !ids.includes(x.id));
        },
        getRegisteredContentScripts: async filter => {
          const ids = filter && Array.isArray(filter.ids) ? filter.ids : null;
          return ids ? registeredScripts.filter(s => ids.includes(s.id)) : registeredScripts.slice();
        },
      } : {}),
    },
    action: {
      enable: async () => {}, disable: async () => {}, setIcon: async () => {}, setPopup: async () => {},
      setTitle: async () => {}, setBadgeText: async () => {}, setBadgeBackgroundColor: async () => {},
    },
    i18n: { getMessage: () => "" },
  };

  new Function("browser", "window", "self", "fetch", source)(browser, globalThis, globalThis, globalThis.fetch);

  return {
    storage,
    executed,
    sentTabMessages,
    nativeMessages,
    getRegistered: () => registeredScripts.slice(),
    getRegisterCalls: () => registerCalls,
    setDynamicState: next => { currentDynamicState = { ...currentDynamicState, ...next }; },
    pushNativePort: msg => portOnMessage?.(msg),
    onMessage: (...args) => onMessage(...args),
    clickContextMenu: (info, tab) => contextMenuClick?.(info, tab),
  };
}

for (const [label, bgPath] of [
  ["extension-src", path.join(repoRoot, "extension-src", "background.js")],
  ["minified bundle", path.join(resDir, "background.js")],
]) {
  const bgSource = readFileSync(bgPath, "utf8");

  // 1. Zero userscripts & zero zapper rules -> nothing registered, fast paths active
  {
    const h = loadBackgroundHarness({ source: bgSource });
    await flush();
    check(`[${label}] zero state leaves wblock-userscripts unregistered`,
      !h.getRegistered().some(s => s.id === "wblock-userscripts"));
    check(`[${label}] zero state leaves wblock-zapper unregistered`,
      !h.getRegistered().some(s => s.id === "wblock-zapper"));
    check(`[${label}] zero state caches wblock.zapperHasRules.v1 = false`,
      h.storage["wblock.zapperHasRules.v1"] === false);

    // Subframe InitContentScript skips includeUserScripts on native IPC when state is empty
    const initReply = await h.onMessage(
      { type: "InitContentScript", includeUserScripts: true },
      { tab: { id: 1, url: "https://example.com/" }, frameId: 2, url: "https://sub.example.com/" }
    );
    const initNative = h.nativeMessages.filter(m => m.payload?.url === "https://sub.example.com/");
    check(`[${label}] subframe InitContentScript skips includeUserScripts when inactive`,
      initNative.length === 1 && initNative[0].includeUserScripts === false
      && Array.isArray(initReply?.userScripts) && initReply.userScripts.length === 0
      && initReply?.zapper?.ok === true && Array.isArray(initReply?.zapper?.rules));

    // wblock:zapper:getRules must always reach native (popup, picker activation,
    // and iOS/Share Sheet/pause edits cannot rely on a cached 30s empty state).
    const beforeGetZapper = h.nativeMessages.filter(m => m.action === "getZapperRules").length;
    const zapperReply = await h.onMessage(
      { action: "wblock:zapper:getRules", hostname: "example.com" },
      { tab: { id: 1, url: "https://example.com/" }, frameId: 0, url: "https://example.com/" }
    );
    const afterGetZapper = h.nativeMessages.filter(m => m.action === "getZapperRules").length;
    check(`[${label}] wblock:zapper:getRules queries native authoritatively even when zero state is cached`,
      zapperReply?.ok === true && afterGetZapper === beforeGetZapper + 1);

    // 2. Enabling userscripts and adding zapper rules dynamically registers both
    h.setDynamicState({
      userScriptsActive: true,
      zapperActive: true,
      zapperHosts: ["example.com"],
      hasAnyZapperHostState: true,
    });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    h.pushNativePort({ action: "wblock:zapperRulesChanged" });
    await flush();
    const usScript = h.getRegistered().find(s => s.id === "wblock-userscripts");
    const zapScript = h.getRegistered().find(s => s.id === "wblock-zapper");
    check(`[${label}] wblock:userscriptsChanged registers wblock-userscripts`,
      !!usScript && usScript.matches.includes("<all_urls>"));
    check(`[${label}] wblock:zapperRulesChanged registers host-scoped wblock-zapper`,
      !!zapScript && JSON.stringify(zapScript.matches) === '["*://*.example.com/*"]');
    check(`[${label}] zapperHasRules cache flips to true when rules exist`,
      h.storage["wblock.zapperHasRules.v1"] === true);

    // Turning both back off unregisters them
    h.setDynamicState({
      userScriptsActive: false,
      zapperActive: false,
      zapperHosts: [],
      hasAnyZapperHostState: false,
    });
    await h.onMessage(
      { action: "wblock:popup:nativeMessage", message: { action: "syncZapperRules", hostname: "example.com", rules: [] } },
      { origin: "null" }
    );
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await flush();
    check(`[${label}] turning off userscripts and zapper unregisters both scripts`,
      !h.getRegistered().some(s => s.id === "wblock-userscripts" || s.id === "wblock-zapper"));
  }

  // 3. Host pattern rejection falls back to <all_urls> without thrashing on forced resync
  {
    const h = loadBackgroundHarness({
      source: bgSource,
      rejectHostMatches: true,
      dynamicState: { userScriptsActive: false, zapperActive: true, zapperHosts: ["example.com"], hasAnyZapperHostState: true },
    });
    await flush();
    const zapScript = h.getRegistered().find(s => s.id === "wblock-zapper");
    check(`[${label}] host match rejection falls back to <all_urls>`,
      !!zapScript && JSON.stringify(zapScript.matches) === '["<all_urls>"]');
    const callsBefore = h.getRegisterCalls();
    // Second forced sync with the same host set should keep <all_urls> without unregister/re-register thrash
    await h.onMessage(
      { action: "wblock:zapper:syncRules", hostname: "example.com", rules: [".ad"] },
      { tab: { id: 2, url: "https://example.com/" }, frameId: 0, url: "https://example.com/" }
    );
    const zapScriptAfter = h.getRegistered().find(s => s.id === "wblock-zapper");
    check(`[${label}] host match <all_urls> fallback stays stable after syncRules without re-registering`,
      !!zapScriptAfter && JSON.stringify(zapScriptAfter.matches) === '["<all_urls>"]'
      && h.getRegisterCalls() === callsBefore
      && h.storage["wblock.zapperHasRules.v1"] === true);
  }

  // 3b. Resume completion (getResumeRequestStatus -> paused: false) re-registers scripts,
  //     and transient startup failure clears the 30s throttle.
  {
    let failFirstDynamic = true;
    const h = loadBackgroundHarness({
      source: bgSource,
      dynamicState: { userScriptsActive: false, zapperActive: false, zapperHosts: [], zapperPaused: true, hasAnyZapperHostState: true },
      nativeHandler: msg => {
        if (msg.action === "getDynamicScriptsState" && failFirstDynamic) {
          failFirstDynamic = false;
          return null;
        }
        if (msg.action === "resumeBlocking") {
          return { ok: true, paused: true, status: "applying" };
        }
        if (msg.action === "getResumeRequestStatus") {
          return { ok: true, paused: false, status: "succeeded" };
        }
        if (msg.action === "getPopupState") {
          return { ok: true, pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false } };
        }
        return undefined;
      },
    });
    await flush();
    // Next message retries immediately instead of waiting 30s after transient null response
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "resumeBlocking" } }, { origin: "null" });
    await flush();
    check(`[${label}] transient startup failure does not lock out dynamic sync for 30s`,
      h.nativeMessages.filter(m => m.action === "getDynamicScriptsState").length >= 2);
    h.setDynamicState({ userScriptsActive: true, zapperActive: true, zapperHosts: ["example.com"], zapperPaused: false });
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "getResumeRequestStatus" } }, { origin: "null" });
    await flush();
    check(`[${label}] completing resumeBlocking via getResumeRequestStatus re-registers userscripts and zapper`,
      h.getRegistered().some(s => s.id === "wblock-userscripts")
      && h.getRegistered().some(s => s.id === "wblock-zapper"));
    const dynamicCallsBeforePopupState = h.nativeMessages.filter(m => m.action === "getDynamicScriptsState").length;
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "resumeBlocking" } }, { origin: "null" });
    await flush();
    const popupStateReply = await h.onMessage(
      { action: "wblock:popup:nativeMessage", message: { action: "getPopupState", host: "example.com", url: "https://example.com/" } },
      { origin: "null" }
    );
    await flush();
    check(`[${label}] getPopupState clears paused state and triggers dynamic script sync`,
      popupStateReply?.ok === true
      && popupStateReply?.response?.pauseState?.paused === false
      && h.nativeMessages.filter(m => m.action === "getDynamicScriptsState").length > dynamicCallsBeforePopupState);
  }

  // 4. Per-origin procedural registration preserves matchAboutBlank, hydrates across restarts, and clears
  {
    let procFilters = ['{"selector":[{"type":"css","arg":"div"}]}'];
    const h = loadBackgroundHarness({
      source: bgSource,
      rejectMatchOriginAsFallback: true,
      initialRegisteredScripts: [{
        id: "wblock-procedural-https-stale.example",
        matches: ["https://stale.example/*"],
        js: ["procedural.js"],
        runAt: "document_start",
        allFrames: true,
      }],
      nativeHandler: msg => {
        if (msg.payload?.url === "https://proc.example/") {
          return { payload: { css: [], procedural: procFilters, scriptlets: [], engineTimestamp: 2, disabled: false, paused: false } };
        }
        return undefined;
      },
    });
    await flush();
    await h.onMessage(
      { type: "InitContentScript" },
      { tab: { id: 4, url: "https://stale.example/" }, frameId: 0, url: "https://stale.example/" }
    );
    await flush();
    check(`[${label}] stale warm procedural registration from prior background session is hydrated and unregistered`,
      !h.getRegistered().some(s => s.id === "wblock-procedural-https-stale.example"));
    await h.onMessage(
      { type: "InitContentScript" },
      { tab: { id: 5, url: "https://proc.example/" }, frameId: 0, url: "https://proc.example/" }
    );
    await flush();
    const procReg = h.getRegistered().find(s => s.id === "wblock-procedural-https-proc.example");
    check(`[${label}] registers per-origin procedural.js with matchAboutBlank even if matchOriginAsFallback throws`,
      !!procReg && procReg.js[0] === "procedural.js" && procReg.matchAboutBlank === true);
    await h.onMessage({ action: "wblock:clearCache" }, { tab: { id: 5 }, frameId: 0 });
    await flush();
    check(`[${label}] clearCache unregisters warm procedural scripts`,
      !h.getRegistered().some(s => s.id.startsWith("wblock-procedural-")));
  }

  // 5. Safari <16.4 fallback (no registerContentScripts) + macOS context menu on-demand injection
  {
    const h = loadBackgroundHarness({
      source: bgSource,
      canRegister: false,
      dynamicState: { userScriptsActive: true, zapperActive: true, zapperHosts: ["zapped.example"], hasAnyZapperHostState: true },
      tabs: [
        { id: 10, url: "https://zapped.example/" },
        { id: 11, url: "https://clean.example/" },
        { id: 12, url: "https://challenges.cloudflare.com/turnstile" },
      ],
    });
    await flush();
    check(`[${label}] Safari <16.4 initial wake does not fan out zapper-content to open tabs`,
      !h.executed.some(e => e.files?.[0] === "zapper-content.js"));
    await h.onMessage(
      { type: "InitContentScript" },
      { tab: { id: 10, url: "https://zapped.example/" }, frameId: 0, url: "https://zapped.example/" }
    );
    await h.onMessage(
      { type: "InitContentScript" },
      { tab: { id: 11, url: "https://clean.example/" }, frameId: 0, url: "https://clean.example/" }
    );
    await h.onMessage(
      { type: "InitContentScript" },
      { tab: { id: 12, url: "https://challenges.cloudflare.com/" }, frameId: 0, url: "https://challenges.cloudflare.com/" }
    );
    await flush();
    check(`[${label}] Safari <16.4 fallback injects userscript-injector on normal tabs`,
      h.executed.some(e => e.target?.tabId === 11 && e.files?.[0] === "userscript-injector.js"));
    check(`[${label}] Safari <16.4 fallback injects zapper-content only on matching zapper host`,
      h.executed.some(e => e.target?.tabId === 10 && e.files?.[0] === "zapper-content.js")
      && !h.executed.some(e => e.target?.tabId === 11 && e.files?.[0] === "zapper-content.js"));
    check(`[${label}] Safari <16.4 fallback skips Cloudflare challenge tabs`,
      !h.executed.some(e => e.target?.tabId === 12));

    h.executed.length = 0;
    h.sentTabMessages.length = 0;
    await h.clickContextMenu({ menuItemId: "wblock-zap-element", frameId: 0 }, { id: 11, url: "https://clean.example/" });
    check(`[${label}] Zap Element context menu injects zapper-content + zapper-picker and activates`,
      h.executed.some(e => e.target?.tabId === 11 && JSON.stringify(e.files) === '["zapper-content.js","zapper-picker.js"]')
      && h.sentTabMessages.some(m => m.tabId === 11 && m.msg?.type === "wblock:zapper:activate" && m.msg?.fromContextMenu === true));

    h.executed.length = 0;
    h.sentTabMessages.length = 0;
    await h.clickContextMenu(
      { menuItemId: "wblock-zap-element", frameId: 2, frameUrl: "https://inner.example/" },
      { id: 12, url: "https://site.example/cdn-cgi/challenge-platform/h/b" }
    );
    check(`[${label}] Zap Element context menu skips iframes inside Cloudflare challenge tabs`,
      h.executed.length === 0 && h.sentTabMessages.length === 0);
  }

  // 5b. Cross-Site Redirect Protection registers synchronously in MAIN world at document_start
  {
    const h = loadBackgroundHarness({
      source: bgSource,
      dynamicState: {
        userScriptsActive: true,
        redirectGuardActive: true,
        redirectGuardOnlySelected: false,
        redirectGuardAllowedHosts: [],
        redirectGuardExcludedHosts: ["trusted.example"],
        zapperActive: false,
        zapperHosts: [],
        hasAnyZapperHostState: false,
      },
    });
    await flush();
    const rg = h.getRegistered().find(s => s.id === "wblock-redirect-guard");
    check(`[${label}] redirect guard registers synchronously at document_start in MAIN world (top frame only)`,
      !!rg
      && JSON.stringify(rg.js) === '["redirect-guard.js"]'
      && JSON.stringify(rg.matches) === '["http://*/*","https://*/*"]'
      && rg.world === "MAIN"
      && rg.runAt === "document_start"
      && rg.allFrames === false
      && rg.excludeMatches.includes("*://*.trusted.example/*")
      && rg.excludeMatches.includes("*://challenges.cloudflare.com/*"));

    h.setDynamicState({
      userScriptsActive: true,
      redirectGuardActive: true,
      redirectGuardOnlySelected: true,
      redirectGuardAllowedHosts: ["only-here.example"],
      redirectGuardExcludedHosts: [],
      zapperActive: false,
      zapperHosts: [],
      hasAnyZapperHostState: false,
    });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await flush();
    const rgOnly = h.getRegistered().find(s => s.id === "wblock-redirect-guard");
    check(`[${label}] redirect guard honors onlySelectedSites host scoping`,
      !!rgOnly && JSON.stringify(rgOnly.matches) === '["*://*.only-here.example/*"]');

    h.setDynamicState({
      userScriptsActive: false,
      redirectGuardActive: false,
      redirectGuardOnlySelected: false,
      redirectGuardAllowedHosts: [],
      redirectGuardExcludedHosts: [],
      zapperActive: false,
      zapperHosts: [],
      hasAnyZapperHostState: false,
    });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await flush();
    check(`[${label}] disabling redirect guard unregisters wblock-redirect-guard`,
      !h.getRegistered().some(s => s.id === "wblock-redirect-guard"));
  }

  // 5c. iOS 18.5 fallback (#1217): InitContentScript exposes userScriptsActive and
  // wblock:ensureUserscriptInjector injects userscript-injector.js even if registerContentScripts threw.
  {
    const h = loadBackgroundHarness({
      source: bgSource,
      dynamicState: { userScriptsActive: true, zapperActive: false, zapperHosts: [], hasAnyZapperHostState: false },
      rejectUserscriptRegister: true,
    });
    await flush();
    h.executed.length = 0;
    const initReply = await h.onMessage(
      { type: "InitContentScript", includeUserScripts: false },
      { tab: { id: 88, url: "https://m.youtube.com/watch?v=test" }, frameId: 0, url: "https://m.youtube.com/watch?v=test" }
    );
    check(`[${label}] InitContentScript reports userScriptsActive even when registerContentScripts fails (#1217)`,
      initReply?.userScriptsActive === true);
    const ensureReply = await h.onMessage(
      { action: "wblock:ensureUserscriptInjector" },
      { tab: { id: 88, url: "https://m.youtube.com/watch?v=test" }, frameId: 0, url: "https://m.youtube.com/watch?v=test" }
    );
    check(`[${label}] wblock:ensureUserscriptInjector injects userscript-injector.js on demand (#1217)`,
      ensureReply?.ok === true && ensureReply?.injected === true
      && h.executed.some(c => c.target?.tabId === 88 && c.files?.includes("userscript-injector.js")));
  }
}

// 6. content.js handles wblock:pageSupportProbe, contextmenu target, and missing wbeProcedural
for (const [label, contentPath] of [
  ["extension-src", path.join(repoRoot, "extension-src", "content.js")],
  ["minified bundle", path.join(resDir, "content.js")],
]) {
  const src = readFileSync(contentPath, "utf8");
  let msgListener = null;
  const docListeners = {};
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    setTimeout,
    clearTimeout,
    Promise,
    Element: class Element {},
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({ getPropertyValue: () => "" }),
    location: { href: "https://probe.example/path", hostname: "probe.example", pathname: "/path", protocol: "https:", search: "" },
    document: {
      readyState: "loading",
      title: "",
      documentElement: { appendChild() {}, removeChild() {} },
      head: null,
      createElement: () => ({ setAttribute() {}, appendChild() {}, remove() {}, style: {} }),
      querySelector: () => null,
      querySelectorAll: () => [],
      addEventListener: (ev, fn) => { (docListeners[ev] ||= []).push(fn); },
    },
    addEventListener() {},
    removeEventListener() {},
    browser: {
      runtime: {
        sendMessage: async () => ({
          type: "InitContentScript",
          disabled: false,
          paused: false,
          payload: { css: [], styles: [], procedural: ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets: [] },
        }),
        onMessage: { addListener: fn => { msgListener = fn; }, removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.self = sandbox;
  sandbox.top = sandbox;
  vm.runInContext(src, vm.createContext(sandbox));
  await flush();
  const probeReply = await msgListener?.({ type: "wblock:pageSupportProbe" });
  check(`[${label}] content.js responds to wblock:pageSupportProbe`,
    probeReply?.ok === true && probeReply.host === "probe.example" && probeReply.protocol === "https:");

  const targetEl = new sandbox.Element();
  docListeners.contextmenu?.forEach(fn => fn({ target: targetEl }));
  check(`[${label}] content.js records __wblockLastContextMenuTarget on contextmenu`,
    sandbox.__wblockLastContextMenuTarget === targetEl);
}

// 7. Split zapper-content.js + zapper-picker.js activation & preselect
for (const [label, dir] of [
  ["extension-src", path.join(repoRoot, "extension-src")],
  ["minified bundle", resDir],
]) {
  const coreSrc = readFileSync(path.join(dir, "zapper-content.js"), "utf8");
  const pickerSrc = readFileSync(path.join(dir, "zapper-picker.js"), "utf8");
  const listeners = [];
  const elementsById = new Map();
  class FakeElement {
    constructor(tag = "DIV") {
      this.tagName = tag;
      this.id = "";
      const classes = new Set();
      this.classList = {
        add: c => classes.add(c),
        remove: c => classes.delete(c),
        toggle: (c, force) => {
          const has = force !== undefined ? Boolean(force) : !classes.has(c);
          if (has) classes.add(c);
          else classes.delete(c);
          return has;
        },
        contains: c => classes.has(c),
        [Symbol.iterator]: () => classes.values(),
      };
      this.children = [];
      this.style = {};
      this.attributes = {};
      this.isConnected = true;
      this.parentElement = null;
    }
    setAttribute(k, v) { this.attributes[k] = v; }
    appendChild(c) { this.children.push(c); c.parentElement = this; if (c.id) elementsById.set(c.id, c); return c; }
    append(...nodes) { for (const n of nodes) this.appendChild(n); }
    remove() { elementsById.delete(this.id); }
    attachShadow() {
      const shadow = new FakeElement("#shadow");
      shadow.activeElement = null;
      return shadow;
    }
    addEventListener() {}
    removeEventListener() {}
    querySelector() { return new FakeElement("DIV"); }
    querySelectorAll() { return [this]; }
    getBoundingClientRect() { return { top: 10, left: 10, width: 100, height: 40, bottom: 50, right: 110 }; }
    closest() { return null; }
    focus() {}
    blur() {}
  }
  const rootEl = new FakeElement("HTML");
  const pickedEl = new FakeElement("DIV");
  pickedEl.id = "ad-slot";
  rootEl.appendChild(pickedEl);

  const sandbox = {
    console,
    setTimeout,
    clearTimeout,
    setInterval: () => 1,
    clearInterval() {},
    Promise,
    Date,
    Math,
    Number,
    Array,
    Set,
    Map,
    String,
    Boolean,
    Object,
    JSON,
    Element: FakeElement,
    location: { hostname: "example.com", protocol: "https:", pathname: "/" },
    innerWidth: 1000,
    innerHeight: 800,
    document: {
      documentElement: rootEl,
      body: new FakeElement("BODY"),
      visibilityState: "visible",
      getElementById: id => elementsById.get(id) ?? null,
      createElement: tag => new FakeElement(String(tag).toUpperCase()),
      createElementNS: (_ns, tag) => new FakeElement(tag),
      createDocumentFragment: () => new FakeElement("FRAGMENT"),
      querySelectorAll: sel => (sel === "#ad-slot" ? [pickedEl] : []),
      addEventListener() {},
      removeEventListener() {},
    },
    addEventListener() {},
    removeEventListener() {},
    __wblockLastContextMenuTarget: pickedEl,
    browser: {
      i18n: { getMessage: () => "" },
      storage: { local: { get: async () => ({ "wblock.zapperHasRules.v1": false }), set: async () => {}, remove: async () => {} } },
      runtime: {
        sendMessage: async msg => {
          if (msg.action === "wblock:getSiteDisabledState") return { ok: true, disabled: false };
          if (msg.action === "wblock:zapper:getRules") return { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false };
          return { ok: true };
        },
        onMessage: { addListener: fn => listeners.push(fn), removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.top = sandbox;
  sandbox.globalThis = sandbox;
  vm.createContext(sandbox);
  vm.runInContext(coreSrc, sandbox, { filename: "zapper-content.js" });
  vm.runInContext(pickerSrc, sandbox, { filename: "zapper-picker.js" });
  await flush();

  const dispatchCallback = (message) => new Promise((resolve) => {
    let settled = false;
    let syncPayload;
    let calledSync = false;
    for (const fn of listeners) {
      let inCall = true;
      const ret = fn(message, {}, (payload) => {
        if (inCall) {
          calledSync = true;
          syncPayload = payload;
        } else if (!settled) {
          settled = true;
          resolve({ ret: true, payload });
        }
      });
      inCall = false;
      if (calledSync) {
        settled = true;
        resolve({ ret, payload: syncPayload });
        return;
      }
      if (ret === true) return;
    }
    if (!settled) resolve({ ret: undefined, payload: undefined });
  });

  const activateRes = await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: true });
  check(`[${label}] split zapper-picker activates UI and replies via Safari 17 sendResponse callback`,
    activateRes.ret === true && activateRes.payload?.ok === true && activateRes.payload.handledBy === "zapper-content" && elementsById.has("wblock-zapper-root"));

  const deactivateRes = await dispatchCallback({ type: "wblock:zapper:deactivate" });
  check(`[${label}] split zapper-picker deactivates and tears down UI via sendResponse`,
    deactivateRes.ret === true && deactivateRes.payload?.ok === true && !elementsById.has("wblock-zapper-root"));

  // #1041: when Safari 17.5 leaves the background unloaded, sendMessage returns undefined.
  // Explicit popup activation with verifiedSiteActive: true must still activate the picker.
  sandbox.browser.runtime.sendMessage = async () => undefined;
  const asleepRes = await dispatchCallback({ type: "wblock:zapper:activate", verifiedSiteActive: true });
  check(`[${label}] popup activation succeeds with verifiedSiteActive when background is asleep (#1041)`,
    asleepRes.ret === true && asleepRes.payload?.ok === true && asleepRes.payload.handledBy === "zapper-content" && elementsById.has("wblock-zapper-root"));
}

if (failures > 0) {
  console.error(`\n${failures} dynamic content script check(s) failed`);
  process.exit(1);
}
console.log("\nAll dynamic content script checks passed");
