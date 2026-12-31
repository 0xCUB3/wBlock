// wBlock Element Zapper — lightweight rule-applier (WebExtension content script)
//
// - Delegates per-site state persistence and USER-origin CSS to background.js
// - Applies saved plain selectors via USER-origin CSS and shadow-piercing (`>>>`)
//   rules via managed `<style>` elements inside matching open shadow roots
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
  const SHADOW_STYLE_ATTR = 'data-wblock-zapper-shadow-style';
  const MAX_RULES_PER_SITE = 200;
  const MAX_SELECTOR_LENGTH = 512;
  const SHADOW_POLL_MIN_MS = 1000;
  const SHADOW_POLL_MAX_MS = 8000;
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
  let applyGeneration = 0;
  let asleepFallbackToken = '';
  let asleepFallbackHost = '';
  let pendingFallbackDelta = null;
  let ruleReloadForceSheet = false;

  const shadow = {
    rules: [],
    styles: new Map(),
    observed: new Set(),
    attrFilter: [],
    attrSig: null,
    observer: null,
    cancelSync: null,
    pollTimer: null,
    pollDelay: SHADOW_POLL_MIN_MS,
  };

  const hasActiveRules = () => Boolean(lastSavedSheetSig || shadow.rules.length > 0 || state.rules.length > 0 || state.inheritedRules.length > 0);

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

  function splitShadowSelector(raw) {
    if (typeof raw !== 'string') return null;
    const text = raw.trim();
    if (!text) return null;
    const parts = [];
    let start = 0, quote = '', parenDepth = 0, bracketDepth = 0;
    for (let i = 0; i < text.length; i += 1) {
      const ch = text[i];
      if (quote) {
        if (ch === '\\') i += 1;
        else if (ch === quote) quote = '';
        continue;
      }
      if (ch === '\\') { i += 1; continue; }
      if (ch === '\'' || ch === '"') { quote = ch; continue; }
      if (ch === '(') { parenDepth += 1; continue; }
      if (ch === ')') { if (!parenDepth) return null; parenDepth -= 1; continue; }
      if (ch === '[') { bracketDepth += 1; continue; }
      if (ch === ']') { if (!bracketDepth) return null; bracketDepth -= 1; continue; }
      if (ch === '>' && !parenDepth && !bracketDepth && text.slice(i, i + 3) === '>>>') {
        if (text[i + 3] === '>') return null;
        const segment = text.slice(start, i).trim();
        if (!segment) return null;
        parts.push(segment);
        i += 2;
        start = i + 1;
      }
    }
    if (quote || parenDepth || bracketDepth) return null;
    const tail = text.slice(start).trim();
    if (!tail) return null;
    parts.push(tail);
    return parts;
  }

  function isPlainCssSelector(selector) {
    if (typeof selector !== 'string') return false;
    const trimmed = selector.trim();
    if (!trimmed || /[\0\r\n]/.test(trimmed) || /[{}]|\/\*/.test(trimmed.replace(/\\[^]/g, ''))) return false;
    if (typeof document !== 'undefined' && typeof document.createDocumentFragment === 'function') {
      try { document.createDocumentFragment().querySelector(trimmed); } catch { return false; }
    }
    return true;
  }

  function parseShadowSelector(selector) {
    if (typeof selector !== 'string') return null;
    const trimmed = selector.trim();
    if (!trimmed || trimmed.length > MAX_SELECTOR_LENGTH) return null;
    const parts = splitShadowSelector(trimmed);
    return parts && parts.every(isPlainCssSelector) ? parts : null;
  }

  const isHideSelector = (selector) => parseShadowSelector(selector) !== null;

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

  const buildHideCss = (selectors) => selectors.filter(isPlainCssSelector).map((sel) => `${sel} { display: none !important; }`).join('\n');

  function extractHostAttributes(parsedRules) {
    const attrs = new Set();
    for (const parts of parsedRules) {
      for (let i = 0; i < parts.length - 1; i += 1) {
        const cleaned = parts[i].replace(/\\[^]/g, '').replace(/'[^']*'|"[^"]*"/g, '');
        if (cleaned.includes('#')) attrs.add('id');
        if (cleaned.includes('.')) attrs.add('class');
        for (const match of cleaned.matchAll(/\[\s*([a-zA-Z0-9_:-]+)/g)) attrs.add(match[1].toLowerCase());
      }
    }
    return Array.from(attrs).sort();
  }

  const removeStyleElement = (styleEl) => { try { styleEl?.remove?.(); } catch {} };

  function clearShadowPoll() {
    if (shadow.pollTimer !== null) { clearTimeout(shadow.pollTimer); shadow.pollTimer = null; }
  }

  function stopShadow({ removeStyles = false } = {}) {
    clearShadowPoll();
    if (shadow.cancelSync) { shadow.cancelSync(); shadow.cancelSync = null; }
    if (shadow.observer) try { shadow.observer.disconnect(); } catch {}
    shadow.observed.clear();
    shadow.attrSig = null;
    if (!removeStyles) return;
    shadow.rules = [];
    shadow.attrFilter = [];
    for (const styleEl of shadow.styles.values()) removeStyleElement(styleEl);
    shadow.styles.clear();
  }

  function queryHostsInRoot(root, selector) {
    if (!root || typeof root.querySelectorAll !== 'function') return [];
    if (root !== document && /^:host\s*>\s*/i.test(selector)) {
      const rest = selector.replace(/^:host\s*>\s*/i, '').trim();
      if (!rest) return [];
      return Array.from(root.children || []).filter((el) => {
        try { return Boolean(el.matches?.(rest)); } catch { return false; }
      });
    }
    try { return root.querySelectorAll(selector); } catch { return []; }
  }

  function walkShadowHostChain(parts) {
    let roots = [document];
    const intermediate = [];
    for (let i = 0; i < parts.length - 1; i += 1) {
      const next = [], seen = new Set();
      const isIntermediate = i < parts.length - 2;
      for (const root of roots) {
        const hosts = queryHostsInRoot(root, parts[i]);
        for (let j = 0; j < hosts.length; j += 1) {
          const sr = hosts[j]?.shadowRoot;
          if (sr && !seen.has(sr)) {
            seen.add(sr);
            if (isIntermediate) intermediate.push(sr);
            next.push(sr);
          }
        }
      }
      roots = next;
      if (!roots.length) break;
    }
    return { roots, intermediate };
  }

  function syncShadowRules() {
    if (!shadow.rules.length) { stopShadow({ removeStyles: true }); return false; }
    const desiredByRoot = new Map();
    const intermediateRoots = new Set();
    let changed = false;

    for (const parts of shadow.rules) {
      const { roots, intermediate } = walkShadowHostChain(parts);
      for (const sr of intermediate) intermediateRoots.add(sr);
      if (!roots.length) continue;
      const targetSel = parts[parts.length - 1];
      for (const sr of roots) {
        let targetSet = desiredByRoot.get(sr);
        if (!targetSet) desiredByRoot.set(sr, (targetSet = new Set()));
        targetSet.add(targetSel);
      }
    }

    for (const [root, styleEl] of shadow.styles) {
      if (!root?.host?.isConnected || !desiredByRoot.has(root)) {
        removeStyleElement(styleEl);
        shadow.styles.delete(root);
        changed = true;
      }
    }

    for (const [root, targetSet] of desiredByRoot) {
      const css = Array.from(targetSet, (sel) => `${sel} { display: none !important; }`).join('\n');
      const existing = shadow.styles.get(root);
      if (existing && existing.parentNode === root && existing.isConnected) {
        if (existing.textContent !== css) { existing.textContent = css; changed = true; }
      } else {
        if (existing) removeStyleElement(existing);
        const styleEl = document.createElement('style');
        styleEl.setAttribute?.(SHADOW_STYLE_ATTR, '1');
        styleEl.textContent = css;
        root.appendChild?.(styleEl);
        shadow.styles.set(root, styleEl);
        changed = true;
      }
    }

    try { shadow.observer?.takeRecords?.(); } catch {}
    if (ensureShadowObserver(intermediateRoots)) changed = true;
    return changed;
  }

  function scheduleShadowSync() {
    if (!shadow.rules.length || (typeof document !== 'undefined' && document.visibilityState === 'hidden')) return;
    if (shadow.cancelSync) return;
    const run = () => {
      shadow.cancelSync = null;
      if (syncShadowRules()) shadow.pollDelay = SHADOW_POLL_MIN_MS;
    };
    if (typeof requestAnimationFrame === 'function') {
      const id = requestAnimationFrame(run);
      shadow.cancelSync = () => { if (typeof cancelAnimationFrame === 'function') cancelAnimationFrame(id); };
    } else {
      const id = setTimeout(run, 16);
      shadow.cancelSync = () => clearTimeout(id);
    }
  }

  function ensureShadowObserver(intermediateRoots) {
    if (typeof MutationObserver !== 'function' || !shadow.rules.length) return false;
    const attrFilter = shadow.attrFilter;
    const sig = attrFilter.join(',');
    const targetRoots = new Set();
    for (const root of intermediateRoots) {
      if (root?.host?.isConnected) targetRoots.add(root);
    }

    if (shadow.observer && sig === shadow.attrSig && targetRoots.size === shadow.observed.size) {
      let allMatch = true;
      for (const root of targetRoots) {
        if (!shadow.observed.has(root)) { allMatch = false; break; }
      }
      if (allMatch) return false;
    }

    const options = attrFilter.length
      ? { childList: true, subtree: true, attributes: true, attributeFilter: attrFilter }
      : { childList: true, subtree: true };
    if (!shadow.observer) {
      shadow.observer = new MutationObserver(() => {
        if (!shadow.rules.length) return;
        scheduleShadowSync();
      });
    } else {
      try { shadow.observer.disconnect(); } catch {}
    }

    shadow.observed.clear();
    shadow.attrSig = sig;
    try { shadow.observer.observe(document, options); } catch {
      try { if (document.documentElement) shadow.observer.observe(document.documentElement, options); } catch {}
    }
    for (const root of targetRoots) {
      try { shadow.observer.observe(root, options); shadow.observed.add(root); } catch {}
    }
    return true;
  }

  function scheduleShadowPoll() {
    if (!shadow.rules.length || shadow.pollTimer !== null) return;
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
    shadow.pollTimer = setTimeout(() => {
      shadow.pollTimer = null;
      if (!shadow.rules.length || (typeof document !== 'undefined' && document.visibilityState === 'hidden')) return;
      if (syncShadowRules()) {
        shadow.pollDelay = SHADOW_POLL_MIN_MS;
      } else {
        shadow.pollDelay = Math.min(shadow.pollDelay * 2, SHADOW_POLL_MAX_MS);
      }
      scheduleShadowPoll();
    }, shadow.pollDelay);
  }

  function applyShadowRules(parsedRules) {
    if (!Array.isArray(parsedRules) || parsedRules.length === 0) {
      stopShadow({ removeStyles: true });
      return;
    }
    shadow.rules = parsedRules;
    shadow.attrFilter = extractHostAttributes(parsedRules);
    shadow.pollDelay = SHADOW_POLL_MIN_MS;
    clearShadowPoll();
    syncShadowRules();
    scheduleShadowPoll();
  }

  async function applySavedSheet(selectors, { force = false } = {}) {
    const safeSelectors = selectors.filter(isPlainCssSelector);
    const sig = safeSelectors.join('\u001f');
    if (!force && sig === lastSavedSheetSig && (sig !== '' || safeSelectors.length === 0)) return true;
    const response = await browser.runtime.sendMessage({ action: 'wblock:zapper:setStyles', selectors: safeSelectors }).catch(() => null);
    if (response && response.ok === true) {
      lastSavedSheetSig = sig;
      return true;
    }
    return false;
  }

  function partitionSelectors(selectors) {
    const plain = [], shadowChains = [];
    for (const sel of selectors) {
      const parts = parseShadowSelector(sel);
      if (!parts) continue;
      if (parts.length > 1) shadowChains.push(parts);
      else plain.push(parts[0]);
    }
    return { plain, shadowChains };
  }

  async function applyRulesToPage(rules, { forceSheet = false } = {}) {
    const gen = ++applyGeneration;
    const selectors = normalizeRules([...rules, ...state.inheritedRules]);
    if (selectors.length === 0 && state.tempRules.length === 0) {
      setInlineStyle(STYLE_ID, '');
      setInlineStyle(TEMP_STYLE_ID, '');
      applyShadowRules([]);
      if (!isShareSheet && lastSavedSheetSig) await applySavedSheet([], { force: forceSheet });
      return;
    }
    const suppressed = await shouldSuppressZapperRules(state.host || safeHostname());
    if (gen !== applyGeneration) return;
    const saved = partitionSelectors(suppressed ? [] : selectors);
    const temp = partitionSelectors(suppressed ? [] : state.tempRules);

    if (isShareSheet) {
      setInlineStyle(STYLE_ID, buildHideCss(saved.plain));
    } else if (saved.plain.length === 0) {
      setInlineStyle(STYLE_ID, '');
      if (lastSavedSheetSig) {
        await applySavedSheet([], { force: forceSheet });
        if (gen !== applyGeneration) return;
      }
    } else {
      const sheetApplied = await applySavedSheet(saved.plain, { force: forceSheet });
      if (gen !== applyGeneration) return;
      setInlineStyle(STYLE_ID, buildHideCss(sheetApplied ? saved.plain.filter((s) => state.zappedHere.has(s)) : saved.plain));
    }
    setInlineStyle(TEMP_STYLE_ID, buildHideCss(temp.plain));
    applyShadowRules([...saved.shadowChains, ...temp.shadowChains]);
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

  async function reloadRulesAndApply({ forceNative = false, forceSheet = false } = {}) {
    state.host = safeHostname();
    const nativeState = await fetchRulesFromNative(state.host);
    if (!nativeState || !Array.isArray(nativeState.rules)) {
      if (forceSheet && hasActiveRules()) {
        await applyRulesToPage(state.rules, { forceSheet: true });
      }
      return;
    }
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
    if (changed || forceNative || forceSheet || ((state.rules.length > 0 || state.inheritedRules.length > 0) && !lastSavedSheetSig && shadow.rules.length === 0)) {
      await applyRulesToPage(state.rules, { forceSheet });
    }
  }

  function reloadRulesAndApplyCoalesced(options = {}) {
    if (options.forceNative === true) ruleReloadForceNative = true;
    if (options.forceSheet === true) ruleReloadForceSheet = true;
    if (ruleReloadPromise) {
      if (ruleReloadActive) ruleReloadPending = true;
      return ruleReloadPromise;
    }
    ruleReloadPromise = Promise.resolve().then(async () => {
      ruleReloadActive = true;
      do {
        const forceNative = ruleReloadForceNative;
        const forceSheet = ruleReloadForceSheet;
        ruleReloadPending = false;
        ruleReloadForceNative = false;
        ruleReloadForceSheet = false;
        await reloadRulesAndApply({ forceNative, forceSheet });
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

  window.addEventListener('pagehide', (e) => {
    if (e && e.isTrusted) stopShadow();
  });
  window.addEventListener('pageshow', (e) => {
    if (e && e.isTrusted && e.persisted && hasActiveRules()) {
      void reloadRulesAndApplyCoalesced({ forceNative: true, forceSheet: true });
    }
  });
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', (e) => {
      if (!e || !e.isTrusted) return;
      if (document.visibilityState === 'hidden') {
        clearShadowPoll();
      } else if (document.visibilityState === 'visible') {
        if (!isShareSheet && lastSavedSheetSig) {
          void applyRulesToPage(state.rules, { forceSheet: true });
        } else if (shadow.rules.length > 0) {
          applyShadowRules(shadow.rules);
        }
      }
    });
  }

  globalThis.__wblockZapperCore = {
    STYLE_ID,
    TEMP_STYLE_ID,
    SHADOW_STYLE_ATTR,
    MAX_RULES_PER_SITE,
    MAX_SELECTOR_LENGTH,
    state,
    t,
    parseShadowSelector,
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
