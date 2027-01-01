// Regression tests for dynamic content script registration, Safari <16.4 fallback,
// procedural per-origin warming, content.js probe/guards, and zapper picker split.
//
// Run: node scripts/test_dynamic_content_scripts.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  BACKGROUND_FILES, CONTENT_FILES, createSuite, makeBackgroundHarness, makeContentHarness, makeFakeElement, repoRoot, resDir, settle, withMockEnv,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("dynamic content script checks");
const { check } = suite;
const defaultDynamicState = { userScriptsActive: false, zapperActive: false, zapperHosts: [], zapperPaused: false, hasAnyZapperHostState: false };
const loadDynamicBg = ({
  source, canRegister = true, dynamicState = defaultDynamicState, storage = {}, tabs = [], initialRegisteredScripts = [],
  rejectHostMatches = false, rejectMatchOriginAsFallback = false, rejectUserscriptRegister = false, removeParamHandler = null, nativeHandler = null, onRegister = null,
}) => {
  let cur = { ...defaultDynamicState, ...dynamicState };
  const h = makeBackgroundHarness({
    source, canRegister, storage, tabs, removeParamHandler, initialRegisteredScripts, isAllowedIncognito: true,
    tabsGet: (id) => tabs.find((t) => t.id === id) || { id, url: "https://example.com/" },
    executeScript: async () => [{ result: false }],
    registerScriptValidator: (s) => {
      if (onRegister) onRegister(s);
      if (rejectMatchOriginAsFallback && Object.hasOwn(s, "matchOriginAsFallback")) throw new Error("matchOriginAsFallback unsupported");
      if (rejectUserscriptRegister && s.id === "wblock-userscripts") throw new Error("userscript registration failed");
      if (rejectHostMatches && s.id === "wblock-zapper" && !s.matches.includes("<all_urls>")) throw new Error("invalid host pattern");
    },
    nativeHandler: async (msg) => {
      if (nativeHandler) { const custom = await nativeHandler(msg); if (custom !== undefined) return custom; }
      if (msg.action === "getDynamicScriptsState") return { ok: true, ...cur };
      if (msg.action === "getZapperRules") return { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false };
      if (msg.action === "syncZapperRules") return { ok: true, rules: msg.rules || [] };
      if (msg.action === "setSiteZapperDisabled") return { ok: true, disabled: msg.disabled === true };
      if (msg.payload) {
        return {
          payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 1, disabled: false, paused: false },
          ...(msg.includeUserScripts ? { userScripts: [], zapper: { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false } } : {}),
        };
      }
      return undefined;
    },
  });
  return {
    ...h,
    setDynamicState: (next) => { cur = { ...cur, ...next }; },
    pushNativePort: (msg) => h.nativePortMessage?.(msg),
    clickContextMenu: (info, tab) => Promise.all(h.events.onContextMenuClicked.emit(info, tab)),
  };
};

for (const [label, bgPath] of BACKGROUND_FILES) {
  const source = readFileSync(bgPath, "utf8");

  // 1 & 2. Zero state -> fast paths -> enable -> disable
  {
    const h = loadDynamicBg({ source });
    await settle(20);
    check(`[${label}] zero state leaves userscripts/zapper unregistered and caches zapperHasRules=false`,
      !h.getRegistered().some((s) => s.id === "wblock-userscripts" || s.id === "wblock-zapper")
        && h.storage["wblock.zapperHasRules.v1"] === false);

    const initReply = await h.onMessage(
      { type: "InitContentScript", includeUserScripts: true },
      { tab: { id: 1, url: "https://example.com/" }, frameId: 2, url: "https://sub.example.com/" },
    );
    const initNative = h.nativeMessages.filter((m) => m.payload?.url === "https://sub.example.com/");
    check(`[${label}] subframe InitContentScript skips includeUserScripts when inactive`,
      initNative.length === 1 && initNative[0].includeUserScripts === false
        && Array.isArray(initReply?.userScripts) && initReply.userScripts.length === 0
        && initReply?.zapper?.ok === true && Array.isArray(initReply?.zapper?.rules));

    const beforeZapper = h.nativeMessages.filter((m) => m.action === "getZapperRules").length;
    const zReply = await h.onMessage({ action: "wblock:zapper:getRules", hostname: "example.com" }, { tab: { id: 1, url: "https://example.com/" }, frameId: 0, url: "https://example.com/" });
    check(`[${label}] wblock:zapper:getRules queries native even when zero state is cached`,
      zReply?.ok === true && h.nativeMessages.filter((m) => m.action === "getZapperRules").length === beforeZapper + 1);

    h.setDynamicState({ userScriptsActive: true, zapperActive: true, zapperHosts: ["example.com"], hasAnyZapperHostState: true });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    h.pushNativePort({ action: "wblock:zapperRulesChanged" });
    await settle(20);
    const us = h.getRegistered().find((s) => s.id === "wblock-userscripts");
    const zp = h.getRegistered().find((s) => s.id === "wblock-zapper");
    check(`[${label}] enabling userscripts & zapper registers both and flips zapperHasRules`,
      !!us?.matches.includes("<all_urls>") && JSON.stringify(zp?.matches) === '["*://*.example.com/*"]'
        && h.storage["wblock.zapperHasRules.v1"] === true);

    h.setDynamicState({ userScriptsActive: false, zapperActive: false, zapperHosts: [], hasAnyZapperHostState: false });
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "syncZapperRules", hostname: "example.com", rules: [] } }, { origin: "null" });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await settle(20);
    check(`[${label}] turning off userscripts and zapper unregisters both`,
      !h.getRegistered().some((s) => s.id === "wblock-userscripts" || s.id === "wblock-zapper"));

    await withMockEnv(async () => {
      const hCached = loadDynamicBg({
        source,
        removeParamHandler: () => ({ ok: true, version: "test", count: 0, rules: [], unchanged: true, ruleIdBase: 1500000, ruleIdLimit: 1650000 }),
        nativeHandler: (m) => m.action === "getBlockedCountDNRRules" ? { ok: true, enabled: false, version: "", count: 0, rules: [], unchanged: true } : undefined,
        storage: {
          "wblock.zapperHasRules.v1": false,
          wblockRemoveParamDNRVersion: { version: "test", count: 0, countVersion: "false:", countCount: 0, runtimeKey: "30000:18.4", installedRedirects: 0 },
          wblockRedirectDNRStatusReportV2: { version: "test", installedRedirects: 0, hostAccess: true, privateAccess: true, at: Date.now() },
        },
      });
      await settle(20);
      check(`[${label}] cold wake with cached zapperHasRules=false performs 0 storage.local.set writes`,
        hCached.storageCalls.set === 0 && hCached.storage["wblock.zapperHasRules.v1"] === false);
    });
  }

  // 3. Host pattern rejection falls back to <all_urls> without re-register thrashing
  {
    const h = loadDynamicBg({
      source, rejectHostMatches: true,
      dynamicState: { zapperActive: true, zapperHosts: ["example.com"], hasAnyZapperHostState: true },
    });
    await settle(20);
    const beforeCalls = h.getRegisterCalls();
    await h.onMessage({ action: "wblock:zapper:syncRules", hostname: "example.com", rules: [".ad"] }, { tab: { id: 2, url: "https://example.com/" }, frameId: 0, url: "https://example.com/" });
    const zp = h.getRegistered().find((s) => s.id === "wblock-zapper");
    check(`[${label}] host match rejection falls back to <all_urls> without thrashing`,
      JSON.stringify(zp?.matches) === '["<all_urls>"]' && h.getRegisterCalls() === beforeCalls && h.storage["wblock.zapperHasRules.v1"] === true);
  }

  // 3b. Transient startup failure retry + resume completion + getPopupState sync
  {
    let failFirst = true;
    const h = loadDynamicBg({
      source,
      dynamicState: { zapperPaused: true, hasAnyZapperHostState: true },
      nativeHandler: (m) => {
        if (m.action === "getDynamicScriptsState" && failFirst) { failFirst = false; return null; }
        if (m.action === "resumeBlocking") return { ok: true, paused: true, status: "applying" };
        if (m.action === "getResumeRequestStatus") return { ok: true, paused: false, status: "succeeded" };
        if (m.action === "getPopupState") return { ok: true, pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false } };
        return undefined;
      },
    });
    await settle(20);
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "resumeBlocking" } }, { origin: "null" });
    await settle(20);
    check(`[${label}] transient startup failure does not lock out dynamic sync`,
      h.nativeMessages.filter((m) => m.action === "getDynamicScriptsState").length >= 2);
    h.setDynamicState({ userScriptsActive: true, zapperActive: true, zapperHosts: ["example.com"], zapperPaused: false });
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "getResumeRequestStatus" } }, { origin: "null" });
    await settle(20);
    check(`[${label}] resume completion re-registers userscripts and zapper`,
      h.getRegistered().some((s) => s.id === "wblock-userscripts") && h.getRegistered().some((s) => s.id === "wblock-zapper"));
    const beforePopup = h.nativeMessages.filter((m) => m.action === "getDynamicScriptsState").length;
    await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "resumeBlocking" } }, { origin: "null" });
    await settle(20);
    const pop = await h.onMessage({ action: "wblock:popup:nativeMessage", message: { action: "getPopupState", host: "example.com", url: "https://example.com/" } }, { origin: "null" });
    await settle(20);
    check(`[${label}] getPopupState clears paused state and triggers dynamic sync`,
      pop?.ok === true && pop?.response?.pauseState?.paused === false
        && h.nativeMessages.filter((m) => m.action === "getDynamicScriptsState").length > beforePopup);
  }

  // 4. Per-origin procedural registration preserves matchAboutBlank, hydrates, and clears
  {
    const h = loadDynamicBg({
      source, rejectMatchOriginAsFallback: true,
      initialRegisteredScripts: [{ id: "wblock-procedural-https-stale.example", matches: ["https://stale.example/*"], js: ["procedural.js"], runAt: "document_start", allFrames: true }],
      nativeHandler: (m) => m.payload?.url === "https://proc.example/"
        ? { payload: { css: [], procedural: ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets: [], engineTimestamp: 2, disabled: false, paused: false } }
        : undefined,
    });
    await settle(20);
    await h.onMessage({ type: "InitContentScript" }, { tab: { id: 4, url: "https://stale.example/" }, frameId: 0, url: "https://stale.example/" });
    await settle(20);
    const staleGone = !h.getRegistered().some((s) => s.id === "wblock-procedural-https-stale.example");
    await h.onMessage({ type: "InitContentScript" }, { tab: { id: 5, url: "https://proc.example/" }, frameId: 0, url: "https://proc.example/" });
    await settle(20);
    const procReg = h.getRegistered().find((s) => s.id === "wblock-procedural-https-proc.example");
    await h.onMessage({ action: "wblock:clearCache" }, { tab: { id: 5 }, frameId: 0 });
    await settle(20);
    check(`[${label}] procedural warm registration hydrates stale, keeps matchAboutBlank, and clears on clearCache`,
      staleGone && procReg?.js[0] === "procedural.js" && procReg.matchAboutBlank === true
        && !h.getRegistered().some((s) => s.id.startsWith("wblock-procedural-")));
  }

  // 5. Safari <16.4 fallback + macOS context menu on-demand injection
  {
    const h = loadDynamicBg({
      source, canRegister: false,
      dynamicState: { userScriptsActive: true, zapperActive: true, zapperHosts: ["zapped.example"], hasAnyZapperHostState: true },
      tabs: [
        { id: 10, url: "https://zapped.example/" },
        { id: 11, url: "https://clean.example/" },
        { id: 12, url: "https://challenges.cloudflare.com/turnstile" },
      ],
    });
    await settle(20);
    const noFanOut = !h.executed.some((e) => e.files?.[0] === "zapper-content.js");
    for (const [id, url] of [[10, "https://zapped.example/"], [11, "https://clean.example/"], [12, "https://challenges.cloudflare.com/"]]) {
      await h.onMessage({ type: "InitContentScript" }, { tab: { id, url }, frameId: 0, url });
    }
    await settle(20);
    check(`[${label}] Safari <16.4 fallback injects userscripts/zapper selectively and skips Cloudflare`,
      noFanOut
        && h.executed.some((e) => e.target?.tabId === 11 && e.files?.[0] === "userscript-injector.js")
        && h.executed.some((e) => e.target?.tabId === 10 && e.files?.[0] === "zapper-content.js")
        && !h.executed.some((e) => e.target?.tabId === 11 && e.files?.[0] === "zapper-content.js")
        && !h.executed.some((e) => e.target?.tabId === 12));

    h.executed.length = 0; h.tabMessages.length = 0;
    await h.clickContextMenu({ menuItemId: "wblock-zap-element", frameId: 0 }, { id: 11, url: "https://clean.example/" });
    const ctxOk = h.executed.some((e) => e.target?.tabId === 11 && JSON.stringify(e.files) === '["zapper-content.js","zapper-picker.js"]')
      && h.tabMessages.some((m) => m.tabId === 11 && m.message?.type === "wblock:zapper:activate" && m.message?.fromContextMenu === true);

    h.executed.length = 0; h.tabMessages.length = 0;
    await h.clickContextMenu({ menuItemId: "wblock-zap-element", frameId: 2, frameUrl: "https://inner.example/" }, { id: 12, url: "https://site.example/cdn-cgi/challenge-platform/h/b" });
    const skippedCloudflare = h.executed.length === 0 && h.tabMessages.length === 0;
    const menuItem = h.contextMenus.items.get("wblock-zap-element");
    const createsBeforeRepeat = h.contextMenus.createCalls.length;
    await Promise.all(h.events.onStartup.emit());
    await Promise.all(h.events.onInstalled.emit());
    await settle(20);
    check(`[${label}] Element Zapper context menu covers selected text, updates in place, and skips Cloudflare tabs`,
      ctxOk && skippedCloudflare
        && menuItem?.title === "Element Zapper"
        && menuItem?.contexts?.includes("selection")
        && !menuItem?.contexts?.includes("editable")
        && menuItem?.contexts?.includes("page")
        && h.contextMenus.items.size === 1
        && h.contextMenus.createCalls.length === createsBeforeRepeat
        && h.contextMenus.updateCalls.length >= 2);

    // The app can turn the menu item off (#1304).
    h.setDynamicState({ zapperMenuEnabled: false });
    h.pushNativePort({ action: "wblock:zapperRulesChanged" });
    await settle(20);
    const removed = !h.contextMenus.items.has("wblock-zap-element");
    await Promise.all(h.events.onStartup.emit());
    await settle(20);
    const staysOff = !h.contextMenus.items.has("wblock-zap-element");
    h.setDynamicState({ zapperMenuEnabled: true });
    h.pushNativePort({ action: "wblock:zapperRulesChanged" });
    await settle(20);
    const restarted = loadDynamicBg({ source, storage: { "wblock.zapMenuEnabled.v1": false } });
    await settle(20);
    check(`[${label}] the app setting removes and restores the Element Zapper menu item and survives a restart`,
      removed && staysOff && h.contextMenus.items.size === 1
        && restarted.contextMenus.createCalls.length === 0 && restarted.contextMenus.items.size === 0,
      JSON.stringify({ removed, staysOff, items: h.contextMenus.items.size, restarted: restarted.contextMenus.createCalls.length }));
  }

  // 5b. Cross-Site Redirect Protection isolated-world document_start registration
  {
    const allowed = [];
    const h = loadDynamicBg({
      source,
      dynamicState: {
        userScriptsActive: true, redirectGuardActive: true, redirectGuardOnlySelected: false,
        redirectGuardAllowedHosts: [], redirectGuardExcludedHosts: ["trusted.example"],
      },
      // Left by versions that ran the guard in the page's own world.
      initialRegisteredScripts: [{ id: "wblock-redirect-guard", js: ["redirect-guard.js"], matches: ["http://*/*", "https://*/*"], allFrames: false, runAt: "document_start", world: "MAIN" }],
      nativeHandler: (m) => {
        if (m.action !== "alwaysAllowRedirects") return undefined;
        allowed.push(m.host);
        h.setDynamicState({ redirectGuardExcludedHosts: [m.host, ...Array.from({ length: 130 }, (_, i) => `s${i}.example`)] });
        return { ok: true };
      },
    });
    await settle(20);
    const rg = h.getRegistered().find((s) => s.id === "wblock-redirect-guard");
    const page = { tab: { id: 5 }, frameId: 0, url: "https://portal.example/login" };
    const allowReply = await h.onMessage({ action: "wblock:alwaysAllowRedirects", host: "forged.example" }, page);
    const frameReply = await h.onMessage({ action: "wblock:alwaysAllowRedirects" }, { ...page, frameId: 3, url: "https://ad.example/" });
    const rgAllowed = h.getRegistered().find((s) => s.id === "wblock-redirect-guard");
    check(`[${label}] Always Allow saves only the top page's own host and stops the guard there, past 128 sites`,
      allowReply?.ok === true && frameReply?.ok === false && JSON.stringify(allowed) === '["portal.example"]'
        && rgAllowed?.excludeMatches.includes("*://*.portal.example/*") && rgAllowed.excludeMatches.includes("*://*.s129.example/*"));
    h.setDynamicState({ redirectGuardOnlySelected: true, redirectGuardAllowedHosts: ["only-here.example"], redirectGuardExcludedHosts: [] });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await settle(20);
    const rgOnly = h.getRegistered().find((s) => s.id === "wblock-redirect-guard");
    h.setDynamicState({ userScriptsActive: false, redirectGuardActive: false, redirectGuardOnlySelected: false, redirectGuardAllowedHosts: [] });
    h.pushNativePort({ action: "wblock:userscriptsChanged" });
    await settle(20);
    check(`[${label}] redirect guard registers isolated document_start, honors host scoping, and unregisters`,
      JSON.stringify(rg?.js) === '["redirect-guard.js"]' && JSON.stringify(rg?.matches) === '["http://*/*","https://*/*"]'
        && rg?.world === "ISOLATED" && rg?.runAt === "document_start" && rg?.allFrames === false
        && rg.excludeMatches.includes("*://*.trusted.example/*") && rg.excludeMatches.includes("*://challenges.cloudflare.com/*")
        && rg.excludeMatches.includes("*://search.brave.com/go/*")
        && rg.excludeMatches.includes("*://youtube.com/redirect*") && rg.excludeMatches.includes("*://*.youtube.com/redirect*") && rg.excludeMatches.includes("*://t.co/*")
        && JSON.stringify(rgOnly?.matches) === '["*://*.only-here.example/*"]'
        && !h.getRegistered().some((s) => s.id === "wblock-redirect-guard"));
  }

  // 5c. iOS 18.5 fallback (#1217)
  {
    const h = loadDynamicBg({ source, dynamicState: { userScriptsActive: true }, rejectUserscriptRegister: true });
    await settle(20);
    h.executed.length = 0;
    const sender = { tab: { id: 88, url: "https://m.youtube.com/watch?v=test" }, frameId: 0, url: "https://m.youtube.com/watch?v=test" };
    const initReply = await h.onMessage({ type: "InitContentScript", includeUserScripts: false }, sender);
    const ensureReply = await h.onMessage({ action: "wblock:ensureUserscriptInjector" }, sender);
    check(`[${label}] iOS 18.5 fallback exposes userScriptsActive and injects on demand (#1217)`,
      initReply?.userScriptsActive === true && ensureReply?.ok === true && ensureReply?.injected === true
        && h.executed.some((c) => c.target?.tabId === 88 && c.files?.includes("userscript-injector.js")));
  }

  // 5d. Cold-wake persisted cache still exposes userScriptsActive before startup sync finishes
  {
    let releaseStartup;
    const startupGate = new Promise((r) => { releaseStartup = r; });
    const h = loadDynamicBg({
      source, rejectUserscriptRegister: true,
      storage: {
        "wblock.userScriptsActive.v1": true,
        wblockConfigCacheV2: { schemaVersion: 2, engineTimestamp: 100, entries: [["https://m.youtube.com/watch#", { css: [], styles: [], procedural: [], scriptlets: [], userScripts: [], engineTimestamp: 100, disabled: false, paused: false }]] },
      },
      nativeHandler: async (m) => {
        if (m.action !== "getExtensionStartupState" && m.action !== "getDynamicScriptsState") return undefined;
        await startupGate;
        const ds = { ok: true, userScriptsActive: true, zapperActive: false, zapperHosts: [], zapperPaused: false, hasAnyZapperHostState: false, filtersPaused: false, warmFilterStateKey: "" };
        return m.action === "getDynamicScriptsState" ? ds : {
          ok: true, dynamicScripts: ds, noAutoplay: { active: false }, globalPrivacyControl: { enabled: false },
          removeParamDNR: { ok: true, version: "v1", count: 0, rules: [], unchanged: true, ruleIdBase: 1500000, ruleIdLimit: 1650000 },
        };
      },
    });
    const sender = { tab: { id: 89, url: "https://m.youtube.com/watch" }, frameId: 0, url: "https://m.youtube.com/watch" };
    const initReply = await h.onMessage({ type: "InitContentScript", includeUserScripts: false }, sender);
    releaseStartup();
    const ensureReply = await h.onMessage({ action: "wblock:ensureUserscriptInjector" }, sender);
    check(`[${label}] cold-wake persisted cache exposes userScriptsActive before startup sync completes`,
      initReply?.userScriptsActive === true && ensureReply?.ok === true && ensureReply?.injected === true
        && h.executed.some((c) => c.target?.tabId === 89 && c.files?.includes("userscript-injector.js")));
  }

  // 5e. wblock:dnrRulesChanged and app-side pause/disable clear persisted warm scriptlets & resync redirect guard
  {
    const h = loadDynamicBg({
      source,
      nativeHandler: (m) => (m.type === "InitContentScript" || m.payload?.url === "https://warmup.wblock.invalid/"
        ? { ok: true, payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 0, disabled: false, paused: false } } : undefined),
      dynamicState: { userScriptsActive: true, redirectGuardActive: true, redirectGuardExcludedHosts: [], filtersPaused: false, warmFilterStateKey: "" },
      initialRegisteredScripts: [{ id: "wblock-early-https-news.example", js: ["early/warm-scriptlets.js", "scriptlets/set-constant.js"], matches: ["https://news.example/*"] }],
    });
    await settle(20);
    const hadWarmInitially = h.getRegistered().some((s) => s.id === "wblock-early-https-news.example");
    h.setDynamicState({ redirectGuardExcludedHosts: ["news.example"], warmFilterStateKey: "news.example" });
    h.pushNativePort({ action: "wblock:dnrRulesChanged" });
    await settle(25);
    const clearedByDnrPort = !h.getRegistered().some((s) => s.id === "wblock-early-https-news.example");
    const rgAfterDnr = h.getRegistered().find((s) => s.id === "wblock-redirect-guard");

    const hPaused = loadDynamicBg({
      source, dynamicState: { userScriptsActive: false, filtersPaused: true, warmFilterStateKey: "paused" },
      initialRegisteredScripts: [{ id: "wblock-early-https-paused.example", js: ["early/warm-scriptlets.js"], matches: ["https://paused.example/*"] }],
    });
    await settle(25);
    const clearedOnPausedWake = !hPaused.getRegistered().some((s) => s.id === "wblock-early-https-paused.example");
    // Redirect guard with >128 selected hosts must NOT fall back to <all_urls> (ANT-2026-F40ZG4L0).
    const hManyRG = loadDynamicBg({
      source, dynamicState: { userScriptsActive: true, redirectGuardActive: true, redirectGuardOnlySelected: true, redirectGuardAllowedHosts: Array.from({ length: 130 }, (_, i) => `s${i}.example`), redirectGuardExcludedHosts: [] },
    });
    await settle(20);
    check(`[${label}] dnrRulesChanged and paused startup clear persisted warm scriptlets and resync redirect guard`,
      hadWarmInitially && clearedByDnrPort && rgAfterDnr?.excludeMatches?.includes("*://*.news.example/*")
        && clearedOnPausedWake && !hManyRG.getRegistered().some((s) => s.id === "wblock-redirect-guard"));
  }

  // 5f. Safari 17.4 restart recovery: onStartup re-registers stale dynamic scripts and
  // wblock:ensureUserscriptInjector self-heals stale registration + falls back when native sync failed (#1275)
  {
    const staleUS = {
      id: "wblock-userscripts",
      js: ["userscript-injector.js"],
      matches: ["<all_urls>"],
      excludeMatches: [
        "*://challenges.cloudflare.com/*",
        "*://*.challenges.cloudflare.com/*",
        "*://*/cdn-cgi/challenge*",
      ],
      allFrames: true,
      runAt: "document_start",
    };
    let registerCalls = 0;
    const h = loadDynamicBg({
      source,
      storage: { "wblock.userScriptsActive.v1": true },
      dynamicState: { userScriptsActive: true },
      initialRegisteredScripts: [staleUS],
      tabs: [{ id: 91, url: "https://restart.example/" }],
      onRegister: (s) => { if (s.id === "wblock-userscripts") registerCalls += 1; },
    });
    await settle(20);
    // Initial wake sees staleUS as matching, so 0 re-registers before onStartup or ensureUserscriptInjector.
    const sender = { tab: { id: 91, url: "https://restart.example/" }, frameId: 0, url: "https://restart.example/" };
    h.executed.length = 0;
    const ensureHeal = await h.onMessage({ action: "wblock:ensureUserscriptInjector" }, sender);
    await settle(20);
    const healedByEnsure = ensureHeal?.ok === true && ensureHeal?.injected === true && registerCalls === 1
      && h.executed.some((c) => c.target?.tabId === 91 && c.files?.includes("userscript-injector.js"));

    registerCalls = 0; h.executed.length = 0;
    await Promise.all(h.events.onStartup.emit());
    await settle(25);
    const reregisteredOnStartup = registerCalls === 1
      && h.executed.some((c) => c.target?.tabId === 91 && c.files?.includes("userscript-injector.js"));

    // Even when startup native state fails completely, persisted userScriptsActive still injects on demand.
    const hNativeFail = loadDynamicBg({
      source,
      storage: { "wblock.userScriptsActive.v1": true },
      nativeHandler: (m) => (m.action === "getExtensionStartupState" || m.action === "getDynamicScriptsState" ? { ok: false } : undefined),
    });
    await settle(20);
    const failInit = await hNativeFail.onMessage({ type: "InitContentScript", includeUserScripts: false }, sender);
    const failEnsure = await hNativeFail.onMessage({ action: "wblock:ensureUserscriptInjector" }, sender);
    check(`[${label}] Safari 17.4 restart recovery re-registers onStartup, self-heals on ensure, and honors persisted state (#1275)`,
      healedByEnsure && reregisteredOnStartup
        && failInit?.userScriptsActive === true && failEnsure?.ok === true && failEnsure?.injected === true
        && hNativeFail.executed.some((c) => c.target?.tabId === 91 && c.files?.includes("userscript-injector.js")));
  }
}

// 6. content.js wblock:pageSupportProbe & contextmenu target capture (canonical & minified)
for (const [label, contentPath] of CONTENT_FILES) {
  const h = makeContentHarness({
    source: readFileSync(contentPath, "utf8"), href: "https://probe.example/path", readyState: "loading",
    sendMessage: () => ({ type: "InitContentScript", disabled: false, paused: false, payload: { css: [], styles: [], procedural: ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets: [] } }),
  });
  await settle();
  const probeReply = await h.onMessage({ type: "wblock:pageSupportProbe" });
  const targetEl = new h.sandbox.Element(), forgedEl = new h.sandbox.Element();
  for (const fn of h.docListeners.get("contextmenu") || []) fn({ target: forgedEl, isTrusted: false });
  const ignoredForged = h.sandbox.__wblockLastContextMenuTarget == null;
  for (const fn of h.docListeners.get("contextmenu") || []) fn({ target: targetEl, isTrusted: true });
  check(`[${label}] content.js answers wblock:pageSupportProbe and captures trusted contextmenu target only`,
    probeReply?.ok === true && probeReply.host === "probe.example" && probeReply.protocol === "https:"
      && ignoredForged && h.sandbox.__wblockLastContextMenuTarget === targetEl);
}

// 7. Split zapper-content.js + zapper-picker.js activation, deactivation, and asleep-background fallback (#1041)
for (const [label, dir] of [["extension-src", path.join(repoRoot, "extension-src")], ["minified bundle", resDir]]) {
  const listeners = [], docListeners = new Map(), winListeners = new Map(), syncCalls = [], elementsById = new Map();
  const addTo = (m) => (t, fn) => (m.get(t) || m.set(t, new Set()).get(t)).add(fn);
  const removeFrom = (m) => (t, fn) => { m.get(t)?.delete(fn); };
  let lastShadow = null;
  const trackEl = (tag) => {
    const el = makeFakeElement(tag), origAppend = el.appendChild.bind(el);
    el.appendChild = (c) => { origAppend(c); if (c.id) elementsById.set(c.id, c); return c; };
    el.remove = () => { elementsById.delete(el.id); };
    el.matches = () => false;
    el.getBoundingClientRect = () => ({ top: 10, left: 10, right: 110, bottom: 60, width: 100, height: 50 });
    const origAttach = el.attachShadow?.bind(el);
    if (origAttach) el.attachShadow = (init) => { lastShadow = origAttach(init); return lastShadow; };
    return el;
  };
  const rootEl = trackEl("HTML"), pickedEl = Object.assign(trackEl("DIV"), { id: "ad-slot", isConnected: true });
  rootEl.appendChild(pickedEl);
  const sandbox = {
    console, setTimeout, clearTimeout, setInterval: () => 1, clearInterval() {},
    Promise, Date, Math, Number, Array, Set, Map, String, Boolean, Object, JSON, Element: Object, PointerEvent: function PointerEvent() {},
    location: { hostname: "example.com", protocol: "https:", pathname: "/" }, innerWidth: 1000, innerHeight: 800,
    document: {
      documentElement: rootEl, body: trackEl("BODY"), visibilityState: "visible",
      getElementById: (id) => elementsById.get(id) ?? null, createElement: trackEl, createElementNS: (_ns, tag) => trackEl(tag),
      createDocumentFragment: () => trackEl("FRAGMENT"), elementFromPoint: () => pickedEl, querySelectorAll: (sel) => (sel === "#ad-slot" ? [pickedEl] : []),
      addEventListener: addTo(docListeners), removeEventListener: removeFrom(docListeners),
    },
    addEventListener: addTo(winListeners), removeEventListener: removeFrom(winListeners), __wblockLastContextMenuTarget: pickedEl,
    browser: {
      i18n: { getMessage: () => "" },
      storage: { local: { get: async () => ({ "wblock.zapperHasRules.v1": false }), set: async () => {}, remove: async () => {} } },
      runtime: {
        sendMessage: async (msg) => msg.action === "wblock:getSiteDisabledState" ? { ok: true, disabled: false }
          : msg.action === "wblock:zapper:getRules" ? { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false }
          : msg.action === "wblock:zapper:syncRules" ? (syncCalls.push(msg), { ok: true, rules: msg.rules ?? [] }) : { ok: true },
        onMessage: { addListener: (fn) => listeners.push(fn), removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox.top = sandbox.globalThis = sandbox;
  vm.createContext(sandbox);
  vm.runInContext(readFileSync(path.join(dir, "zapper-content.js"), "utf8"), sandbox, { filename: "zapper-content.js" });
  vm.runInContext(readFileSync(path.join(dir, "zapper-picker.js"), "utf8"), sandbox, { filename: "zapper-picker.js" });
  await settle();

  const dispatchCallback = (message) => new Promise((resolve) => {
    let settled = false;
    for (const fn of listeners) {
      let inCall = true, syncPayload, calledSync = false;
      const ret = fn(message, {}, (payload) => { if (inCall) { calledSync = true; syncPayload = payload; } else if (!settled) { settled = true; resolve({ ret: true, payload }); } });
      inCall = false;
      if (calledSync) { settled = true; resolve({ ret, payload: syncPayload }); return; }
      if (ret === true) return;
    }
    if (!settled) resolve({ ret: undefined, payload: undefined });
  });
  const dispatchDocEvent = (type, extra = {}) => {
    const ev = { type, target: pickedEl, clientX: 20, clientY: 20, isTrusted: true, defaultPrevented: false, stopped: false, immediateStopped: false,
      preventDefault() { this.defaultPrevented = true; }, stopPropagation() { this.stopped = true; }, stopImmediatePropagation() { this.immediateStopped = true; }, ...extra };
    for (const fn of [...(docListeners.get(type) ?? [])]) fn(ev);
    return ev;
  };

  const act = await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: true });
  const mounted = elementsById.has("wblock-zapper-root");
  const cursorMounted = elementsById.has("wblock-zapper-cursor") && (elementsById.get("wblock-zapper-cursor").textContent || "").includes("crosshair");
  const allSwallowed = ["pointerdown", "pointerdown", "mousedown", "mouseup", "pointerup", "dblclick"]
    .map((t) => dispatchDocEvent(t)).every((e) => e.defaultPrevented && e.stopped && e.immediateStopped);

  // Forged Enter must NOT save a rule (ANT-2026-D9RQWCSD); Shift+Enter hides temporarily; Enter saves persistently.
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: false, isTrusted: false }); await settle();
  const forgedIgnored = syncCalls.length === 0;
  const shiftEnter = dispatchDocEvent("keydown", { key: "Enter", shiftKey: true }); await settle();
  const tempHidden = forgedIgnored && shiftEnter.defaultPrevented && syncCalls.length === 0
    && (elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#ad-slot")
    && !(elementsById.get("wblock-zapper-style")?.textContent || "").includes("#ad-slot");

  const secondEl = Object.assign(trackEl("DIV"), { id: "promo-slot", isConnected: true });
  rootEl.appendChild(secondEl);
  sandbox.document.elementFromPoint = () => secondEl;
  sandbox.document.querySelectorAll = (sel) => (sel === "#ad-slot" ? [pickedEl] : sel === "#promo-slot" ? [secondEl] : []);
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: secondEl });
  const plainEnter = dispatchDocEvent("keydown", { key: "Enter", shiftKey: false }); await settle();
  const permSaved = plainEnter.defaultPrevented && syncCalls.length === 1 && JSON.stringify(syncCalls[0].added) === '["#promo-slot"]';

  // With nothing picked, Return is Cancel: it closes the panel and reverts the session. A held key is not.
  dispatchDocEvent("keydown", { key: "Enter", repeat: true }); await settle();
  const heldIgnored = elementsById.has("wblock-zapper-root") && syncCalls.length === 1;
  // The panel takes focus when it opens; only its buttons keep Return.
  const host = elementsById.get("wblock-zapper-root");
  lastShadow.activeElement = trackEl("BUTTON");
  dispatchDocEvent("keydown", { key: "Enter", target: host }); await settle();
  const buttonKeepsEnter = elementsById.has("wblock-zapper-root");
  lastShadow.activeElement = trackEl("DIV");
  const cancelEnter = dispatchDocEvent("keydown", { key: "Enter", target: host }); await settle();
  const enterCancels = heldIgnored && buttonKeepsEnter && cancelEnter.defaultPrevented && !elementsById.has("wblock-zapper-root")
    && syncCalls.length === 2 && JSON.stringify(syncCalls[1].removed) === '["#promo-slot"]'
    && !(elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#ad-slot");

  const deact = await dispatchCallback({ type: "wblock:zapper:deactivate" });
  const unmounted = !elementsById.has("wblock-zapper-root") && !elementsById.has("wblock-zapper-cursor");

  // Position persistence, PiP edge stashing, Clear Selection button, and iOS landscape vertical drag
  const persistedPosStore = {};
  const walkTree = (node, fn) => {
    if (!node) return;
    fn(node);
    for (const c of node.children || []) walkTree(c, fn);
  };
  const findInShadow = (pred) => {
    let found = null;
    walkTree(lastShadow, (n) => { if (!found && pred(n)) found = n; });
    return found;
  };
  sandbox.browser.storage.local.get = async (key) => (key === "wblock.zapperPanelPosition.v1" ? { ...persistedPosStore } : { "wblock.zapperHasRules.v1": false });
  sandbox.browser.storage.local.set = async (items) => { Object.assign(persistedPosStore, items); };
  sandbox.innerWidth = 667; sandbox.innerHeight = 340;
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const clearBtn = findInShadow((n) => n.getAttribute?.("aria-label") === "Clear selection");
  const dockHandleBtn = findInShadow((n) => n.className === "wblock-dock-handle");
  const panelEl = findInShadow((n) => n.id === "wblock-zapper-root");
  const clearStartsDisabled = clearBtn?.disabled === true;
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: pickedEl });
  const clearEnabledOnPick = clearBtn?.disabled === false;
  clearBtn?.dispatchEvent?.({ type: "click", target: clearBtn, isTrusted: true, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {} });
  const clearClearsSelection = clearBtn?.disabled === true && elementsById.has("wblock-zapper-root");

  // Landscape drag: verify vertical movement is unconstrained by inverted bounds, saves position, and restores on reopen
  let panelRect = { left: 480, right: 656, top: 80, bottom: 255, width: 176, height: 175 };
  if (panelEl) {
    panelEl.offsetWidth = 176; panelEl.offsetHeight = 175;
    panelEl.getBoundingClientRect = () => panelRect;
  }
  const dispatchPanelEvent = (type, extra = {}) => {
    const ev = { type, target: panelEl, clientX: 500, clientY: 160, isTrusted: true, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {}, ...extra };
    panelEl?.dispatchEvent?.(ev);
  };
  dispatchPanelEvent("pointerdown", { clientX: 500, clientY: 160 });
  dispatchDocEvent("pointermove", { clientX: 60, clientY: 110 });
  const landscapeTransform = panelEl?.style?.transform || "";
  const movedVerticallyInLandscape = /calc\(-50% \+ -50px\)/.test(landscapeTransform);
  panelRect = { left: 20, right: 196, top: 30, bottom: 205, width: 176, height: 175 };
  dispatchDocEvent("pointerup", { clientX: 60, clientY: 110 });
  await settle();
  const savedLeftPos = persistedPosStore["wblock.zapperPanelPosition.v1"]?.side === "left"
    && typeof persistedPosStore["wblock.zapperPanelPosition.v1"]?.yRatio === "number";

  // Drag past left edge to PiP-stash, then click dock handle to un-stash
  dispatchPanelEvent("pointerdown", { clientX: 100, clientY: 120 });
  dispatchDocEvent("pointermove", { clientX: -40, clientY: 120 });
  panelRect = { left: -90, right: 86, top: 30, bottom: 205, width: 176, height: 175 };
  dispatchDocEvent("pointerup", { clientX: -40, clientY: 120 });
  await settle();
  const stashedOnEdge = panelEl?.classList?.contains?.("wblock-stashed") === true;
  await new Promise((r) => setTimeout(r, 10));
  dockHandleBtn?.dispatchEvent?.({ type: "click", target: dockHandleBtn, isTrusted: true, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {} });
  const unstashedOnHandleClick = panelEl?.classList?.contains?.("wblock-stashed") === false;

  // Close and reopen: saved side ('left') and yRatio restore automatically
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const reopenedPanel = findInShadow((n) => n.id === "wblock-zapper-root");
  const restoredSavedSide = reopenedPanel?.classList?.contains?.("wblock-left") === true;
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  sandbox.innerWidth = 1000; sandbox.innerHeight = 800;
  check(`[${label}] zapper picker clears selection, drags vertically in landscape, stashes to edge like PiP, and remembers position`,
    clearStartsDisabled && clearEnabledOnPick && clearClearsSelection
      && movedVerticallyInLandscape && savedLeftPos && stashedOnEdge && unstashedOnHandleClick && restoredSavedSide);

  // Embedded iframe (e.g. Vuukle widget): cursor style disables pointer-events on iframes while active,
  // and elementFromPoint temporarily suspends that shield so tapping an iframe selects and hides it.
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const iframeShieldStyle = elementsById.get("wblock-zapper-cursor");
  const iframeShieldRules = /iframe,\s*object,\s*embed\s*\{\s*pointer-events:\s*none\s*!important;\s*\}/.test(iframeShieldStyle?.textContent || "");
  const vuukleIframe = Object.assign(trackEl("IFRAME"), { id: "vuukle-comments-iframe", isConnected: true });
  rootEl.appendChild(vuukleIframe);
  let shieldWasDisabledDuringHitTest = false;
  const origElementFromPoint = sandbox.document.elementFromPoint;
  sandbox.document.elementFromPoint = () => {
    shieldWasDisabledDuringHitTest = iframeShieldStyle?.disabled === true;
    return iframeShieldStyle?.disabled ? vuukleIframe : rootEl;
  };
  sandbox.document.querySelectorAll = (sel) => (sel === "#vuukle-comments-iframe" ? [vuukleIframe] : []);
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: rootEl });
  const shieldRestoredAfterHitTest = iframeShieldStyle?.disabled === false;
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: false }); await settle();
  const vuukleIframeHidden = (elementsById.get("wblock-zapper-style")?.textContent || "").includes("#vuukle-comments-iframe");
  sandbox.document.elementFromPoint = origElementFromPoint;
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  check(`[${label}] zapper picker selects and hides cross-origin iframes (e.g. Vuukle) by shielding pointer-events during picking`,
    iframeShieldRules && shieldWasDisabledDuringHitTest && shieldRestoredAfterHitTest && vuukleIframeHidden);

  // The panel follows its own language, not the direction of the page it is on.
  const panelDirections = [];
  for (const done of ["Done", "تم", "انجام شد"]) {
    sandbox.browser.i18n.getMessage = (key) => (key === "zapper_button_done" ? done : "");
    await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
    await settle();
    panelDirections.push(findInShadow((n) => n.id === "wblock-zapper-root")?.dir);
    await dispatchCallback({ type: "wblock:zapper:deactivate" });
  }
  sandbox.browser.i18n.getMessage = () => "";
  check(`[${label}] zapper panel direction follows its language`, panelDirections.join() === "ltr,rtl,rtl", panelDirections.join());

  // Re-picking a child inside a selected ancestor must select that child instead of stepping up or no-oping (#1282).
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const outerEl = Object.assign(trackEl("DIV"), { id: "outer-card", isConnected: true });
  const middleEl = Object.assign(trackEl("DIV"), { id: "middle-box", isConnected: true });
  const innerEl = Object.assign(trackEl("SPAN"), { id: "inner-badge", isConnected: true });
  const siblingEl = Object.assign(trackEl("DIV"), { id: "sibling-badge", isConnected: true });
  sandbox.document.body.appendChild(outerEl);
  outerEl.appendChild(middleEl);
  middleEl.appendChild(innerEl);
  middleEl.appendChild(siblingEl);
  const nestedMap = { "#outer-card": [outerEl], "#middle-box": [middleEl], "#inner-badge": [innerEl], "#sibling-badge": [siblingEl] };
  sandbox.document.querySelectorAll = (sel) => nestedMap[sel] ?? [];
  const parentBtn = findInShadow((n) => n.getAttribute?.("aria-label") === "Select parent element");
  const childBtn = findInShadow((n) => n.getAttribute?.("aria-label") === "Select child element");
  const pickNested = async (el) => {
    sandbox.document.elementFromPoint = () => el;
    await new Promise((r) => setTimeout(r, 130));
    dispatchDocEvent("pointerdown", { target: el });
  };
  await pickNested(innerEl);
  await pickNested(outerEl);
  const outerAtBoundary = parentBtn?.disabled === true && childBtn?.disabled === true;
  await pickNested(innerEl);
  const repickedInnerFromBoundary = parentBtn?.disabled === false && childBtn?.disabled === true;
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: true }); await settle();
  const hidInnerAfterBoundaryRepick = (elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#inner-badge")
    && !(elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#outer-card");
  await pickNested(middleEl);
  await pickNested(innerEl);
  dispatchDocEvent("keydown", { key: "ArrowUp" });
  const arrowUpStillWorks = parentBtn?.disabled === false && childBtn?.disabled === false;
  await pickNested(siblingEl);
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: true }); await settle();
  const repickedSiblingInsideParent = (elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#sibling-badge")
    && !(elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#outer-card");
  sandbox.document.elementFromPoint = origElementFromPoint;
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  check(`[${label}] zapper picker selects nested child elements when a parent container is already selected (#1282)`,
    outerAtBoundary && repickedInnerFromBoundary && hidInnerAfterBoundaryRepick
      && arrowUpStillWorks && repickedSiblingInsideParent);

  // Touch scrolling must not be blocked on touchstart/touchmove; only an unmoved single-finger tap selects on touchend.
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const touchTarget = Object.assign(trackEl("DIV"), { id: "touch-banner", isConnected: true });
  rootEl.appendChild(touchTarget);
  sandbox.document.elementFromPoint = () => touchTarget;
  sandbox.document.querySelectorAll = (sel) => (sel === "#touch-banner" ? [touchTarget] : []);
  const touchClearBtn = findInShadow((n) => n.getAttribute?.("aria-label") === "Clear selection");
  await new Promise((r) => setTimeout(r, 130));
  const scrollStart = dispatchDocEvent("touchstart", { target: touchTarget, clientX: undefined, clientY: undefined, touches: [{ clientX: 50, clientY: 200 }] });
  const scrollPtrDown = dispatchDocEvent("pointerdown", { target: touchTarget, pointerType: "touch", clientX: 50, clientY: 200 });
  const scrollMove = dispatchDocEvent("touchmove", { target: touchTarget, clientX: undefined, clientY: undefined, touches: [{ clientX: 50, clientY: 140 }] });
  const scrollEnd = dispatchDocEvent("touchend", { target: touchTarget, clientX: undefined, clientY: undefined, touches: [], changedTouches: [{ clientX: 50, clientY: 140 }] });
  const scrollAllowed = !scrollStart.defaultPrevented && !scrollPtrDown.defaultPrevented
    && !scrollMove.defaultPrevented && !scrollEnd.defaultPrevented && touchClearBtn?.disabled === true;
  await new Promise((r) => setTimeout(r, 130));
  const tapStart = dispatchDocEvent("touchstart", { target: touchTarget, clientX: undefined, clientY: undefined, touches: [{ clientX: 60, clientY: 200 }] });
  const tapPtrDown = dispatchDocEvent("pointerdown", { target: touchTarget, pointerType: "touch", clientX: 60, clientY: 200 });
  const tapEnd = dispatchDocEvent("touchend", { target: touchTarget, clientX: undefined, clientY: undefined, touches: [], changedTouches: [{ clientX: 62, clientY: 202 }] });
  const syntheticClick = dispatchDocEvent("click", { target: touchTarget, clientX: 62, clientY: 202 });
  const tapSelected = !tapStart.defaultPrevented && !tapPtrDown.defaultPrevented
    && tapEnd.defaultPrevented && syntheticClick.defaultPrevented && touchClearBtn?.disabled === false;
  sandbox.document.elementFromPoint = origElementFromPoint;
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  check(`[${label}] zapper picker allows touch scrolling while still selecting on stationary touch taps`,
    scrollAllowed && tapSelected);

  // Reddit takes an off-screen post out of the page and puts the same one back: the pick must survive,
  // and hiding it meanwhile must use the selector from when it was in the page.
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const feedPost = Object.assign(trackEl("ARTICLE"), { id: "feed-post", isConnected: true });
  sandbox.document.body.appendChild(feedPost);
  sandbox.document.elementFromPoint = () => feedPost;
  sandbox.document.querySelectorAll = (sel) => (sel === "#feed-post" && feedPost.isConnected ? [feedPost] : []);
  const feedClearBtn = findInShadow((n) => n.getAttribute?.("aria-label") === "Clear selection");
  const feedHighlight = findInShadow((n) => n.id === "wblock-zapper-highlight") ?? elementsById.get("wblock-zapper-highlight");
  const scrollPage = () => { for (const fn of winListeners.get("scroll") ?? []) fn({ type: "scroll" }); };
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: feedPost });
  feedPost.isConnected = false; scrollPage();
  const keptWhileGone = feedClearBtn?.disabled === false && feedHighlight?.style.display === "none";
  feedPost.isConnected = true; scrollPage();
  const outlinedOnReturn = feedClearBtn?.disabled === false && feedHighlight?.style.display === "block";
  feedPost.isConnected = false; scrollPage();
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: true }); await settle();
  const hidWhileGone = (elementsById.get("wblock-zapper-temp-style")?.textContent || "").includes("#feed-post");
  sandbox.document.elementFromPoint = origElementFromPoint;
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  check(`[${label}] zapper picker keeps its pick while the page removes it during scrolling`,
    keptWhileGone && outlinedOnReturn && hidWhileGone, JSON.stringify({ keptWhileGone, outlinedOnReturn, hidWhileGone }));

  // YouTube moves one shared preview player to the hovered video, so hover must not reach the page while picking.
  await dispatchCallback({ type: "wblock:zapper:activate", fromContextMenu: false });
  await settle();
  const hoverReachesPage = (type, target) => {
    let stopped = false;
    const event = { type, target, isTrusted: true, pointerType: "mouse", clientX: 5, clientY: 5, stopPropagation() { stopped = true; }, preventDefault() {}, stopImmediatePropagation() { stopped = true; } };
    for (const map of [winListeners, docListeners]) for (const fn of [...(map.get(type) ?? [])]) fn(event);
    return !stopped;
  };
  const hoverTypes = ["mouseover", "mouseenter", "mousemove", "pointerover", "pointerenter", "pointermove", "mouseout", "mouseleave"];
  const leakedHover = hoverTypes.filter((type) => hoverReachesPage(type, pickedEl));
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  const stillHeld = hoverTypes.filter((type) => !hoverReachesPage(type, pickedEl));
  check(`[${label}] zapper picker keeps hover from the page only while picking`, !leakedHover.length && !stillHeld.length, JSON.stringify({ leakedHover, stillHeld }));

  const stagedWrites = [];
  sandbox.browser.storage.local.set = async (items) => { stagedWrites.push(items); };
  sandbox.browser.runtime.sendMessage = async () => undefined;
  const asleepNoToken = await dispatchCallback({ type: "wblock:zapper:activate", verifiedSiteActive: true });
  const thirdEl = Object.assign(trackEl("DIV"), { id: "fail-slot", isConnected: true });
  rootEl.appendChild(thirdEl);
  sandbox.document.elementFromPoint = () => thirdEl;
  sandbox.document.querySelectorAll = (sel) => (sel === "#fail-slot" ? [thirdEl] : sel === "#promo-slot" ? [secondEl] : []);
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: thirdEl });
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: false }); await settle();
  const failedCleanly = stagedWrites.length === 0 && !sandbox.__wblockZapperCore.state.rules.includes("#fail-slot");
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  const asleep = await dispatchCallback({
    type: "wblock:zapper:activate",
    verifiedSiteActive: true,
    initialRules: [".existing-ad"],
    fallbackToken: "tok-1041",
  });
  const initialApplied = (elementsById.get("wblock-zapper-style")?.textContent || "").includes(".existing-ad");
  await new Promise((r) => setTimeout(r, 130));
  dispatchDocEvent("pointerdown", { target: thirdEl });
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: false }); await settle();
  const staged = stagedWrites.at(-1)?.["wblock.zapperPendingFallback.v1"];
  const asleepStaged = staged?.token === "tok-1041" && staged?.hostname === "example.com"
    && JSON.stringify(staged?.added) === '["#fail-slot"]'
    && (elementsById.get("wblock-zapper-style")?.textContent || "").includes("#fail-slot");
  check(`[${label}] split zapper-picker activates, deactivates, and handles asleep background (#1041)`,
    act.ret === true && act.payload?.ok === true && act.payload.handledBy === "zapper-content" && mounted && cursorMounted
      && allSwallowed && tempHidden && permSaved && enterCancels && deact.ret === true && deact.payload?.ok === true && unmounted
      && asleepNoToken.ret === true && failedCleanly
      && asleep.ret === true && asleep.payload?.ok === true && asleep.payload.handledBy === "zapper-content"
      && elementsById.has("wblock-zapper-root") && initialApplied && asleepStaged);

  // Share Sheet: the page is a copy in its own sheet, so Done, Cancel and Escape close that sheet and Hide Once is left out.
  await dispatchCallback({ type: "wblock:zapper:deactivate" });
  listeners.length = 0;
  const closes = [], removals = [];
  Object.assign(sandbox, { __wblockZapperPickerLoaded: false, wblockShareClose: () => { closes.push(removals.length); } });
  sandbox.browser.runtime.sendMessage = async (msg) => {
    if (msg.action === "wblock:zapper:syncRules") {
      await new Promise((r) => setTimeout(r, 20));
      if (msg.removed?.length) removals.push(...msg.removed);
      return { ok: true, rules: msg.rules ?? [] };
    }
    return msg.action === "wblock:zapper:getRules" ? { ok: true, rules: [], inheritedRules: [], disabled: false, paused: false } : { ok: true, disabled: false };
  };
  vm.runInContext(readFileSync(path.join(dir, "zapper-picker.js"), "utf8"), sandbox, { filename: "zapper-picker.js" });
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const open = async () => { await dispatchCallback({ type: "wblock:zapper:activate" }); await settle(); };
  const press = (label) => {
    const button = findInShadow((n) => n.tagName?.toUpperCase() === "BUTTON" && n.textContent === label);
    button?.dispatchEvent({ type: "click", target: button, isTrusted: true, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {} });
    return Boolean(button);
  };
  const pick = async () => { await wait(130); dispatchDocEvent("pointerdown", { target: thirdEl }); };
  await open();
  const noHideOnce = !press("Hide Once");
  await pick();
  const temporaryBefore = [...sandbox.__wblockZapperCore.state.tempRules];
  dispatchDocEvent("keydown", { key: "Enter", shiftKey: true }); await settle();
  const noTemporary = !temporaryBefore.includes("#fail-slot") && closes.length === 0
    && JSON.stringify(sandbox.__wblockZapperCore.state.tempRules) === JSON.stringify(temporaryBefore);
  const doneFound = press("Done"); await wait(40);
  const doneCloses = doneFound && closes.length === 1 && !elementsById.has("wblock-zapper-root");
  await open(); await pick();
  dispatchDocEvent("keydown", { key: "Enter" }); await wait(40);
  press("Cancel"); await wait(60);
  const cancelCloses = closes.length === 2 && closes[1] === 1 && removals[0] === "#fail-slot";
  await open();
  dispatchDocEvent("keydown", { key: "Escape" }); await wait(40);
  const escapeCloses = closes.length === 3;
  check(`[${label}] Share Sheet zapper closes its sheet on Done, Cancel (after reverting) and Escape, and omits Hide Once`,
    noHideOnce && noTemporary && doneCloses && cancelCloses && escapeCloses,
    JSON.stringify({ noHideOnce, noTemporary, doneCloses, cancelCloses, escapeCloses, closes, removals }));
}

suite.finish();
