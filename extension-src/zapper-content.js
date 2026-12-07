// wBlock Element Zapper — lightweight rule-applier (WebExtension content script)
//
// - Persists per-site CSS selectors in browser.storage.local
// - Applies saved selectors on every page load
// - Exposes core state and helpers for on-demand zapper-picker.js

(function () {
  'use strict';

  try {
    const cfHost = typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '';
    const cfPath = typeof location !== 'undefined' && typeof location.pathname === 'string' ? location.pathname : '';
    if (cfHost === 'challenges.cloudflare.com' || cfHost.endsWith('.challenges.cloudflare.com') || cfPath.startsWith('/cdn-cgi/challenge')) {
      return;
    }
  } catch {}

  if (typeof browser === 'undefined' || !browser.runtime || !browser.runtime.sendMessage || !browser.runtime.onMessage) {
    return;
  }

  // One copy per document.
  if (window.__wblockZapperLoaded) return;
  window.__wblockZapperLoaded = true;

  const STORAGE_PREFIX = 'wblock.zapperRules.v1:';
  const META_PREFIX = 'wblock.zapperMeta.v1:';
  // Until native answers on a fresh page, the last known pause keeps rules off.
  const PAUSED_CACHE_KEY = 'wblock.zapperPaused.v1';
  const HAS_RULES_CACHE_KEY = 'wblock.zapperHasRules.v1';
  const STYLE_ID = 'wblock-zapper-style';
  const TEMP_STYLE_ID = 'wblock-zapper-temp-style';
  const MAX_RULES_PER_SITE = 200;
  // Native state changes are pushed through the background port. Keep only a
  // coarse top-frame fallback for Safari sessions where that port is lost.
  const RULE_SYNC_FALLBACK_INTERVAL_MS = 5 * 60 * 1000;
  const NATIVE_MESSAGE_TIMEOUT_MS = 3500;

  function t(key, substitutions, fallback = '') {
    const message = browser.i18n?.getMessage ? browser.i18n.getMessage(key, substitutions) : '';
    if (typeof message === 'string' && message.length > 0) {
      return message;
    }
    return fallback;
  }

  function withTimeout(promise, timeoutMs, message = 'Operation timed out.') {
    let timer = null;
    return Promise.race([
      Promise.resolve(promise).finally(() => {
        if (timer !== null) clearTimeout(timer);
      }),
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(message)), timeoutMs);
      }),
    ]);
  }

  const state = {
    host: '',
    rules: [],
    inheritedRules: [],
    tempRules: [],
    rulesDisabled: false,
    // The global Element Zapper pause, kept apart from this site's switch.
    zapperPaused: false,
    // Set when the popup already confirmed active state directly with native
    // so activation works if Safari 17.5 never wakes the background (#1041).
    verifiedSiteActive: false,
  };

  let ruleSyncIntervalId = null;
  let ruleSyncInFlight = false;
  let ruleReloadPromise = null;
  let ruleReloadPending = false;
  let ruleReloadActive = false;
  let ruleReloadForceNative = false;

  function safeHostname() {
    try {
      return typeof location !== 'undefined' ? (location.hostname || '') : '';
    } catch {
      return '';
    }
  }

  function storageKey(host) {
    return `${STORAGE_PREFIX}${host}`;
  }

  function metaKey(host) {
    return `${META_PREFIX}${host}`;
  }

  async function setSiteZapperDisabled(host, disabled) {
    if (!host) return null;
    try {
      return await withTimeout(browser.runtime.sendMessage({
        action: 'wblock:zapper:setDisabled',
        hostname: host,
        disabled: Boolean(disabled)
      }), NATIVE_MESSAGE_TIMEOUT_MS, 'Zapper state update timed out.');
    } catch {
      return null;
    }
  }

  async function migrateLegacyZapperRulesDisabled(host, rules = null, legacyDisabled) {
    if (!host) return false;
    const key = `wblock.zapperRulesDisabled.v1:${host}`;
    try {
      if (legacyDisabled === undefined) legacyDisabled = (await browser.storage.local.get(key))[key] === true;
      if (!legacyDisabled) {
        return false;
      }
      if (Array.isArray(rules) && rules.length > 0) {
        await syncRulesToNative(host, rules);
      }
      const response = await setSiteZapperDisabled(host, true);
      // Keep the legacy flag unless native confirmed the write, so a failed or timed-out write retries on the next load.
      if (response && response.ok === true) await browser.storage.local.remove(key);
      return Boolean(response && response.disabled);
    } catch {
      return false;
    }
  }

  async function getSiteDisabledState(host) {
    if (!host) return false;
    try {
      const response = await withTimeout(browser.runtime.sendMessage({
        action: 'wblock:getSiteDisabledState',
        host
      }), NATIVE_MESSAGE_TIMEOUT_MS, 'Site state lookup timed out.');
      if (!response || response.ok !== true || typeof response.disabled !== 'boolean') {
        return null;
      }
      return Boolean(response && response.disabled);
    } catch {
      return null;
    }
  }

  async function shouldSuppressZapperRules(host) {
    if (state.rulesDisabled === true || state.zapperPaused === true) return true;
    const siteDisabled = await getSiteDisabledState(host);
    if (siteDisabled === true) {
      state.verifiedSiteActive = false;
      return true;
    }
    if (siteDisabled === false) return false;
    // Unknown must not reactivate rules on a site that may be globally disabled,
    // unless the popup already verified this page directly with native (#1041).
    return !state.verifiedSiteActive;
  }

  function normalizeRules(rules) {
    return Array.from(new Set(
      (Array.isArray(rules) ? rules : [])
        .filter((s) => typeof s === 'string')
        .map((s) => s.trim())
        .filter((s) => s.length > 0)
    ));
  }

  function rulesSignature(rules) {
    return normalizeRules(rules).join('\u001f');
  }

  function normalizeMeta(raw) {
    const source = raw && typeof raw === 'object' ? raw : {};
    const lastLocalEditAt = Number(source.lastLocalEditAt);
    const lastSyncAt = Number(source.lastSyncAt);
    const pendingSync = Boolean(source.pendingSync);
    return {
      pendingSync,
      // Null marks pending state saved before edits were kept as deltas. A synced
      // host has no delta, so a leftover one can never be replayed later.
      pendingAdded: !pendingSync ? [] : Array.isArray(source.pendingAdded) ? normalizeRules(source.pendingAdded) : null,
      pendingRemoved: pendingSync ? normalizeRules(source.pendingRemoved) : [],
      lastLocalEditAt: Number.isFinite(lastLocalEditAt) ? lastLocalEditAt : 0,
      lastSyncAt: Number.isFinite(lastSyncAt) ? lastSyncAt : 0,
      disabled: source.disabled === true
    };
  }

  // Pending edits travel as add/remove deltas. Pushing the full local list after a
  // failed sync would erase rules added elsewhere (Share Sheet, another tab).
  const pendingDeltaOf = (meta) => (meta.pendingAdded === null ? null : { added: meta.pendingAdded, removed: meta.pendingRemoved });
  const deltaKey = (delta) => JSON.stringify([delta.added, delta.removed]);
  function mergeDelta(base, edit) {
    const added = new Set(base.added);
    const removed = new Set(base.removed);
    for (const selector of edit.added) {
      removed.delete(selector);
      added.add(selector);
    }
    for (const selector of edit.removed) {
      added.delete(selector);
      removed.add(selector);
    }
    return { added: [...added], removed: [...removed] };
  }

  async function getSyncMeta(host) {
    if (!host) return normalizeMeta(null);
    try {
      const key = metaKey(host);
      const result = await browser.storage.local.get(key);
      return normalizeMeta(result[key]);
    } catch {
      return normalizeMeta(null);
    }
  }

  async function loadSiteState(host) {
    const legacyKey = `wblock.zapperRulesDisabled.v1:${host}`;
    const cached = await browser.storage.local.get([
      storageKey(host), metaKey(host), legacyKey, PAUSED_CACHE_KEY, HAS_RULES_CACHE_KEY
    ]).catch(() => ({}));
    return {
      rules: normalizeRules(cached[storageKey(host)]),
      meta: normalizeMeta(cached[metaKey(host)]),
      legacyDisabled: cached[legacyKey] === true,
      paused: cached[PAUSED_CACHE_KEY] === true,
      hasAnyRules: cached[HAS_RULES_CACHE_KEY],
    };
  }

  function normalizeNativeZapperState(response) {
    if (!response || !Array.isArray(response.rules)) {
      return null;
    }
    return {
      rules: normalizeRules(response.rules),
      inheritedRules: normalizeRules(response.inheritedRules),
      disabled: response.disabled === true,
      paused: response.paused === true
    };
  }

  async function setSyncMeta(host, patch) {
    if (!host) return;
    const key = metaKey(host);
    const current = await getSyncMeta(host);
    const next = normalizeMeta({
      ...current,
      ...patch
    });
    await browser.storage.local.set({ [key]: next });
  }

  // A delta merges into the native list. The full list always rides along: relays
  // that only forward `rules` (the Share Sheet shim) then fall back to a full replace
  // instead of clearing the host.
  async function syncRulesToNative(host, rules, delta = null) {
    if (!host) return null;
    const payload = { rules: normalizeRules(rules) };
    if (delta) {
      payload.added = normalizeRules(delta.added);
      payload.removed = normalizeRules(delta.removed);
    }
    try {
      const response = await withTimeout(browser.runtime.sendMessage({
        action: 'wblock:zapper:syncRules',
        hostname: host,
        ...payload
      }), NATIVE_MESSAGE_TIMEOUT_MS, 'Zapper sync timed out.');
      // If the native side returned an authoritative rules list (e.g. after
      // filtering out app-deleted rules), update browser.storage.local to match.
      if (response && Array.isArray(response.rules)) {
        const key = storageKey(host);
        const normalized = normalizeRules(response.rules);
        await browser.storage.local.set({ [key]: normalized });
        // An edit that merged into the pending delta while this sync was in flight
        // stays pending; its own sync clears it.
        const current = pendingDeltaOf(await getSyncMeta(host));
        const settled = !delta || (current !== null && deltaKey(current) === deltaKey(delta));
        await setSyncMeta(host, settled
          ? { pendingSync: false, pendingAdded: [], pendingRemoved: [], lastSyncAt: Date.now() }
          : { lastSyncAt: Date.now() });
        return normalized;
      }
      return null;
    } catch {
      return null;
    }
  }

  async function fetchRulesFromNative(host) {
    if (!host) return null;
    try {
      const initialization = globalThis.__wblockZapperInitialization;
      delete globalThis.__wblockZapperInitialization;
      const response = await initialization || await withTimeout(browser.runtime.sendMessage({
        action: 'wblock:zapper:getRules',
        hostname: host
      }), NATIVE_MESSAGE_TIMEOUT_MS, 'Zapper fetch timed out.');
      const nativeState = normalizeNativeZapperState(response);
      if (!nativeState) {
        return null;
      }
      const { rules: localRules, meta, legacyDisabled, paused: cachedPaused } = await loadSiteState(host);
      const localSig = rulesSignature(localRules);
      const nativeSig = rulesSignature(nativeState.rules);
      if (meta.pendingSync && localSig !== nativeSig) {
        const reconciled = await syncRulesToNative(host, localRules, pendingDeltaOf(meta));
        const rules = Array.isArray(reconciled) ? reconciled : localRules;
        const disabled = nativeState.disabled || await migrateLegacyZapperRulesDisabled(host, rules, legacyDisabled);
        await setSyncMeta(host, { disabled });
        return { rules, disabled, paused: nativeState.paused, inheritedRules: nativeState.inheritedRules };
      }
      const disabled = nativeState.disabled || await migrateLegacyZapperRulesDisabled(host, nativeState.rules.length === 0 ? localRules : null, legacyDisabled);
      const updates = {};
      if (localSig !== nativeSig || meta.disabled !== disabled || meta.pendingSync) {
        updates[storageKey(host)] = nativeState.rules;
        updates[metaKey(host)] = { ...meta, pendingSync: false, pendingAdded: [], pendingRemoved: [], lastSyncAt: Date.now(), disabled };
      }
      if (cachedPaused !== nativeState.paused) updates[PAUSED_CACHE_KEY] = nativeState.paused;
      if (Object.keys(updates).length) await browser.storage.local.set(updates);
      return { rules: nativeState.rules, disabled, paused: nativeState.paused, inheritedRules: nativeState.inheritedRules };
    } catch {
      return null;
    }
  }

  // `edit` lists the selectors this change added and removed. Only that delta is
  // sent, so a stale local list cannot erase rules saved from another surface.
  // Resolves to the list native kept, which the caller should adopt.
  async function saveRulesForHost(host, rules, edit) {
    if (!host) return null;
    const key = storageKey(host);
    const unique = normalizeRules(rules).slice(0, MAX_RULES_PER_SITE);
    const meta = await getSyncMeta(host);
    // Pending state from before deltas can only be resolved by pushing the full list.
    const legacyPending = meta.pendingSync && meta.pendingAdded === null;
    const pending = legacyPending ? null : mergeDelta(pendingDeltaOf(meta) || { added: [], removed: [] }, edit);
    await browser.storage.local.set({ [key]: unique });
    await setSyncMeta(host, {
      pendingSync: true,
      pendingAdded: pending ? pending.added : null,
      pendingRemoved: pending ? pending.removed : [],
      lastLocalEditAt: Date.now()
    });
    const reconciled = await syncRulesToNative(host, unique, pending);
    return Array.isArray(reconciled) ? reconciled : unique;
  }

  function ensureStyleElement(id) {
    let style = document.getElementById(id);
    if (!style) {
      style = document.createElement('style');
      style.id = id;
      (document.documentElement || document).appendChild(style);
    }
    return style;
  }

  function buildHideCss(selectors) {
    return selectors.map((sel) => `${sel} { display: none !important; }`).join('\n');
  }

  async function applyRulesToPage(rules) {
    const selectors = normalizeRules([...rules, ...state.inheritedRules]);
    if (selectors.length === 0 && state.tempRules.length === 0) {
      // Clearing needs no permission lookup, and empty frames need no styles.
      for (const id of [STYLE_ID, TEMP_STYLE_ID]) {
        const style = document.getElementById(id);
        if (style && style.textContent) style.textContent = '';
      }
      return;
    }
    const style = ensureStyleElement(STYLE_ID);
    const tempStyle = ensureStyleElement(TEMP_STYLE_ID);
    const suppressed = await shouldSuppressZapperRules(state.host || safeHostname());
    style.textContent = suppressed ? '' : buildHideCss(selectors);
    tempStyle.textContent = suppressed ? '' : buildHideCss(state.tempRules);
  }

  function startRuleSyncLoop() {
    if (ruleSyncIntervalId !== null) return;
    if (window.top !== window) return;
    ruleSyncIntervalId = window.setInterval(() => {
      if (document.visibilityState === 'hidden') return;
      if (ruleSyncInFlight) return;
      ruleSyncInFlight = true;
      browser.runtime.sendMessage({ action: 'wblock:zapper:broadcastReload' })
        .catch(() => {})
        .finally(() => {
          ruleSyncInFlight = false;
        });
    }, RULE_SYNC_FALLBACK_INTERVAL_MS);
    window.addEventListener('pagehide', () => {
      if (ruleSyncIntervalId !== null) {
        clearInterval(ruleSyncIntervalId);
        ruleSyncIntervalId = null;
      }
    }, { once: true });
  }

  async function reloadRulesAndApply({ forceNative = false } = {}) {
    state.inheritedRules = [];
    state.host = safeHostname();
    const cached = await loadSiteState(state.host);
    state.rules = cached.rules;
    state.rulesDisabled = cached.meta.disabled;
    state.zapperPaused = cached.paused;
    if (await migrateLegacyZapperRulesDisabled(state.host, state.rules, cached.legacyDisabled)) {
      state.rulesDisabled = true;
      await setSyncMeta(state.host, { disabled: true });
    }
    await applyRulesToPage(state.rules);

    const skipNative = !forceNative
      && cached.hasAnyRules === false
      && state.rules.length === 0
      && !cached.meta.pendingSync
      && !cached.legacyDisabled
      && !globalThis.__wblockZapperInitialization;
    if (skipNative) return;

    const nativeState = await fetchRulesFromNative(state.host);
    if (nativeState && Array.isArray(nativeState.rules)) {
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
      if (changed) {
        await applyRulesToPage(state.rules);
      }
    }
    // A failed fetch keeps the cached rules as they are. Pending edits retry on the next successful fetch.
  }

  function reloadRulesAndApplyCoalesced(options = {}) {
    if (options.forceNative === true) {
      ruleReloadForceNative = true;
    }
    if (ruleReloadPromise) {
      // A native invalidation racing an older read must not be swallowed. Fold
      // any burst into exactly one follow-up pass after the current pass ends.
      if (ruleReloadActive) ruleReloadPending = true;
      return ruleReloadPromise;
    }
    // Start on the next microtask so same-tick invalidation bursts collapse into
    // one pass before any native read has actually begun.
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
    window.addEventListener('pagehide', () => {
      if (typeof event.removeListener === 'function') event.removeListener(listener);
    });
    window.addEventListener('pageshow', (e) => { if (e.persisted) event.addListener(listener); });
  };

  globalThis.__wblockZapperCore = {
    STYLE_ID,
    MAX_RULES_PER_SITE,
    state,
    t,
    shouldSuppressZapperRules,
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
})();
