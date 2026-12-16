// wBlock Element Zapper — lightweight rule-applier (WebExtension content script)
//
// - Delegates per-site state persistence and USER-origin CSS to background.js
// - Applies saved selectors on every page load without exposing them to page scripts
// - Exposes core state and helpers for on-demand zapper-picker.js

(function () {
  'use strict';

  try {
    const cfHost = typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '';
    const cfPath = typeof location !== 'undefined' && typeof location.pathname === 'string' ? location.pathname : '';
    if (cfHost === 'challenges.cloudflare.com' || cfHost.endsWith('.challenges.cloudflare.com') || cfPath.startsWith('/cdn-cgi/challenge')) {
      return null;
    }
  } catch {}

  if (typeof browser === 'undefined' || !browser.runtime || !browser.runtime.sendMessage || !browser.runtime.onMessage) {
    return null;
  }

  // One copy per document.
  if (window.__wblockZapperLoaded) return null;
  window.__wblockZapperLoaded = true;

  const STYLE_ID = 'wblock-zapper-style';
  const TEMP_STYLE_ID = 'wblock-zapper-temp-style';
  const MAX_RULES_PER_SITE = 200;
  // Native state changes are pushed through the background port. Keep only a
  // coarse top-frame fallback for Safari sessions where that port is lost.
  const RULE_SYNC_FALLBACK_INTERVAL_MS = 5 * 60 * 1000;
  const NATIVE_MESSAGE_TIMEOUT_MS = 3500;
  const ZAPPER_FALLBACK_STORAGE_KEY = 'wblock.zapperPendingFallback.v1';
  const isShareSheet = typeof window.wblockShareDispatch === 'function';

  function t(key, substitutions, fallback = '') {
    const message = browser.i18n?.getMessage ? browser.i18n.getMessage(key, substitutions) : '';
    return typeof message === 'string' && message.length > 0 ? message : fallback;
  }

  function sendWithTimeout(message, errorMessage) {
    let timer = null;
    return Promise.race([
      Promise.resolve(browser.runtime.sendMessage(message)).finally(() => { if (timer !== null) clearTimeout(timer); }),
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(errorMessage)), NATIVE_MESSAGE_TIMEOUT_MS); }),
    ]).catch(() => null);
  }

  const state = {
    host: '',
    rules: [],
    inheritedRules: [],
    tempRules: [],
    zappedHere: new Set(),
    rulesDisabled: false,
    zapperPaused: false,
    verifiedSiteActive: false,
  };

  let ruleSyncIntervalId = null;
  let ruleSyncInFlight = false;
  let ruleReloadPromise = null;
  let ruleReloadPending = false;
  let ruleReloadActive = false;
  let ruleReloadForceNative = false;
  let lastSavedSheetSig = '';
  let asleepFallbackToken = '';
  let asleepFallbackHost = '';
  let pendingFallbackDelta = null;

  function configureAsleepFallback({ initialRules, fallbackToken } = {}) {
    if (Array.isArray(initialRules)) {
      state.rules = normalizeRules(initialRules);
    }
    if (typeof fallbackToken === 'string' && fallbackToken) {
      asleepFallbackToken = fallbackToken;
      asleepFallbackHost = state.host || safeHostname();
      pendingFallbackDelta = null;
    }
  }

  function mergeFallbackDelta(base, edit) {
    const added = new Set(base ? base.added : []);
    const removed = new Set(base ? base.removed : []);
    for (const selector of edit.added) { removed.delete(selector); added.add(selector); }
    for (const selector of edit.removed) { added.delete(selector); removed.add(selector); }
    return { added: [...added], removed: [...removed] };
  }

  async function stageFallbackSave(host, rules, delta) {
    if (!asleepFallbackToken || !host || (asleepFallbackHost && asleepFallbackHost !== host)) return false;
    if (!browser.storage?.local?.set) return false;
    const merged = mergeFallbackDelta(pendingFallbackDelta, delta || { added: [], removed: [] });
    try {
      await browser.storage.local.set({
        [ZAPPER_FALLBACK_STORAGE_KEY]: {
          token: asleepFallbackToken,
          hostname: host,
          rules: normalizeRules(rules),
          added: merged.added,
          removed: merged.removed,
        },
      });
      pendingFallbackDelta = merged;
      return true;
    } catch {
      return false;
    }
  }

  function safeHostname() {
    try { return typeof location !== 'undefined' ? (location.hostname || '') : ''; } catch { return ''; }
  }

  async function getSiteDisabledState(host) {
    if (!host) return false;
    const response = await sendWithTimeout({ action: 'wblock:getSiteDisabledState', host }, 'Site state lookup timed out.');
    return response && response.ok === true && typeof response.disabled === 'boolean' ? response.disabled : null;
  }

  async function shouldSuppressZapperRules(host) {
    if (state.rulesDisabled === true || state.zapperPaused === true) return true;
    const siteDisabled = await getSiteDisabledState(host);
    if (siteDisabled === true) {
      state.verifiedSiteActive = false;
      return true;
    }
    return siteDisabled === false ? false : !state.verifiedSiteActive;
  }

  function isHideSelector(selector) {
    if (typeof selector !== 'string') return false;
    const trimmed = selector.trim();
    if (!trimmed || /[{}]|\/\*/.test(trimmed.replace(/\\[^]/g, ''))) return false;
    if (typeof document !== 'undefined' && typeof document.createDocumentFragment === 'function') {
      try { document.createDocumentFragment().querySelector(trimmed); } catch { return false; }
    }
    return true;
  }

  function normalizeRules(rules) {
    return Array.from(new Set(
      (Array.isArray(rules) ? rules : []).filter((s) => typeof s === 'string').map((s) => s.trim()).filter(Boolean)
    ));
  }

  const rulesSignature = (rules) => normalizeRules(rules).join('\u001f');

  async function syncRulesToNative(host, rules, delta = null) {
    if (!host) return null;
    const normalized = normalizeRules(rules);
    const payload = { action: 'wblock:zapper:syncRules', hostname: host, rules: normalized };
    if (delta) {
      payload.added = normalizeRules(delta.added);
      payload.removed = normalizeRules(delta.removed);
    }
    const response = await sendWithTimeout(payload, 'Zapper sync timed out.');
    if (response && response.ok === true && Array.isArray(response.rules)) {
      pendingFallbackDelta = null;
      return normalizeRules(response.rules);
    }
    if (await stageFallbackSave(host, normalized, delta)) return normalized;
    return null;
  }

  async function fetchRulesFromNative(host) {
    if (!host) return null;
    try {
      const initialization = globalThis.__wblockZapperInitialization;
      delete globalThis.__wblockZapperInitialization;
      const response = await initialization || await sendWithTimeout({ action: 'wblock:zapper:getRules', hostname: host }, 'Zapper fetch timed out.');
      if (!response || response.ok !== true || !Array.isArray(response.rules)) return null;
      return {
        rules: normalizeRules(response.rules),
        inheritedRules: normalizeRules(response.inheritedRules),
        disabled: response.disabled === true,
        paused: response.paused === true,
      };
    } catch {
      return null;
    }
  }

  async function saveRulesForHost(host, rules, edit) {
    if (!host) return null;
    const unique = normalizeRules(rules).slice(0, MAX_RULES_PER_SITE);
    const delta = edit ? { added: normalizeRules(edit.added), removed: normalizeRules(edit.removed) } : null;
    const reconciled = await syncRulesToNative(host, unique, delta);
    if (!Array.isArray(reconciled)) return null;
    if (delta) {
      for (const s of delta.added) state.zappedHere.add(s);
      for (const s of delta.removed) state.zappedHere.delete(s);
    }
    return reconciled;
  }

  function setInlineStyle(id, css) {
    let style = document.getElementById(id);
    if (!css) {
      if (style && style.textContent) style.textContent = '';
      return;
    }
    if (!style) {
      style = document.createElement('style');
      style.id = id;
      (document.documentElement || document).appendChild(style);
    }
    style.textContent = css;
  }

  const buildHideCss = (selectors) => selectors.filter(isHideSelector).map((sel) => `${sel} { display: none !important; }`).join('\n');

  async function applySavedSheet(selectors, { force = false } = {}) {
    const safeSelectors = selectors.filter(isHideSelector);
    const sig = safeSelectors.join('\u001f');
    if (!force && sig === lastSavedSheetSig && (sig !== '' || safeSelectors.length === 0)) return true;
    const response = await browser.runtime.sendMessage({ action: 'wblock:zapper:setStyles', selectors: safeSelectors }).catch(() => null);
    if (response && response.ok === true) {
      lastSavedSheetSig = sig;
      return true;
    }
    return false;
  }

  async function applyRulesToPage(rules, { forceSheet = false } = {}) {
    const selectors = normalizeRules([...rules, ...state.inheritedRules]);
    if (selectors.length === 0 && state.tempRules.length === 0) {
      setInlineStyle(STYLE_ID, '');
      setInlineStyle(TEMP_STYLE_ID, '');
      if (!isShareSheet && lastSavedSheetSig) await applySavedSheet([], { force: forceSheet });
      return;
    }
    const suppressed = await shouldSuppressZapperRules(state.host || safeHostname());
    const activeSaved = suppressed ? [] : selectors;
    const activeTemp = suppressed ? [] : state.tempRules;
    if (isShareSheet) {
      setInlineStyle(STYLE_ID, buildHideCss(activeSaved));
    } else {
      const sheetApplied = await applySavedSheet(activeSaved, { force: forceSheet });
      setInlineStyle(STYLE_ID, buildHideCss(sheetApplied ? activeSaved.filter((s) => state.zappedHere.has(s)) : activeSaved));
    }
    setInlineStyle(TEMP_STYLE_ID, buildHideCss(activeTemp));
  }

  function startRuleSyncLoop() {
    if (ruleSyncIntervalId !== null || window.top !== window) return;
    ruleSyncIntervalId = window.setInterval(() => {
      if (document.visibilityState === 'hidden' || ruleSyncInFlight) return;
      ruleSyncInFlight = true;
      browser.runtime.sendMessage({ action: 'wblock:zapper:broadcastReload' }).catch(() => {}).finally(() => { ruleSyncInFlight = false; });
    }, RULE_SYNC_FALLBACK_INTERVAL_MS);
    const stopRuleSyncLoop = (event) => {
      if (!event || !event.isTrusted) return;
      window.removeEventListener('pagehide', stopRuleSyncLoop);
      if (ruleSyncIntervalId !== null) {
        clearInterval(ruleSyncIntervalId);
        ruleSyncIntervalId = null;
      }
    };
    window.addEventListener('pagehide', stopRuleSyncLoop);
  }

  async function reloadRulesAndApply({ forceNative = false } = {}) {
    state.host = safeHostname();
    const nativeState = await fetchRulesFromNative(state.host);
    if (!nativeState || !Array.isArray(nativeState.rules)) return;
    const nextInherited = Array.isArray(nativeState.inheritedRules) ? nativeState.inheritedRules : [];
    const nextDisabled = nativeState.disabled === true;
    const nextPaused = nativeState.paused === true;
    const changed = rulesSignature(nativeState.rules) !== rulesSignature(state.rules)
      || rulesSignature(nextInherited) !== rulesSignature(state.inheritedRules)
      || nextDisabled !== state.rulesDisabled
      || nextPaused !== state.zapperPaused;
    state.inheritedRules = nextInherited;
    state.rulesDisabled = nextDisabled;
    state.zapperPaused = nextPaused;
    state.rules = nativeState.rules;
    if (changed || forceNative || ((state.rules.length > 0 || state.inheritedRules.length > 0) && !lastSavedSheetSig)) {
      await applyRulesToPage(state.rules);
    }
  }

  function reloadRulesAndApplyCoalesced(options = {}) {
    if (options.forceNative === true) ruleReloadForceNative = true;
    if (ruleReloadPromise) {
      if (ruleReloadActive) ruleReloadPending = true;
      return ruleReloadPromise;
    }
    ruleReloadPromise = Promise.resolve().then(async () => {
      ruleReloadActive = true;
      do {
        const forceNative = ruleReloadForceNative;
        ruleReloadPending = false;
        ruleReloadForceNative = false;
        await reloadRulesAndApply({ forceNative });
      } while (ruleReloadPending);
    }).finally(() => {
      ruleReloadActive = false;
      ruleReloadPromise = null;
    });
    return ruleReloadPromise;
  }

  // iOS Safari keeps a frame alive while an extension event still holds its
  // listener, so detach on pagehide or iframe-heavy pages run out of memory (#861).
  const listenWhileShown = (event, listener) => {
    event.addListener(listener);
    window.addEventListener('pagehide', (e) => {
      if (e && e.isTrusted && typeof event.removeListener === 'function') event.removeListener(listener);
    });
    window.addEventListener('pageshow', (e) => { if (e && e.isTrusted && e.persisted) event.addListener(listener); });
  };

  if (!isShareSheet) {
    const refreshSavedSheet = () => {
      if (lastSavedSheetSig) void applyRulesToPage(state.rules, { forceSheet: true });
    };
    window.addEventListener('pageshow', (e) => { if (e && e.isTrusted && e.persisted) refreshSavedSheet(); });
    document.addEventListener('visibilitychange', (e) => {
      if (e && e.isTrusted && document.visibilityState === 'visible') refreshSavedSheet();
    });
  }

  globalThis.__wblockZapperCore = {
    STYLE_ID,
    MAX_RULES_PER_SITE,
    state,
    t,
    isHideSelector,
    shouldSuppressZapperRules,
    configureAsleepFallback,
    saveRulesForHost,
    applyRulesToPage,
    startRuleSyncLoop,
    reloadRulesAndApplyCoalesced,
    listenWhileShown,
  };

  listenWhileShown(browser.runtime.onMessage, (message, _sender, sendResponse) => {
    if (!message || typeof message !== 'object') return;
    if (message.type === 'wblock:zapper:reloadRules') {
      const reply = (payload) => {
        if (typeof sendResponse === 'function') sendResponse(payload);
        return payload;
      };
      const done = reloadRulesAndApplyCoalesced({ forceNative: true })
        .then(() => reply({ ok: true, handledBy: 'zapper-content' }))
        .catch(() => reply({ ok: false, handledBy: 'zapper-content' }));
      return typeof sendResponse === 'function' ? true : done;
    }
  });

  // Initial load: apply existing rules for this host. Parent-domain (inherited)
  // rules still need the lookup even when this host has none, unless native
  // confirmed zero zapper rules exist anywhere.
  reloadRulesAndApplyCoalesced({ forceNative: false }).then(() => {
    if (state.rules.length > 0 || state.inheritedRules.length > 0) startRuleSyncLoop();
  }).catch(() => {});
  return null;
})();
