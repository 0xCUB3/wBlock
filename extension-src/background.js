(function (browser) {
  'use strict';

  /**
   * @file Defines message interface.
   */
  /**
   * Represents a type of message.
   */
  const MessageType = { InitContentScript: "InitContentScript" };

  /**
   * @file Background script for the WebExtension.
   *
   * This script handles messages from other parts of the extension,
   * communicates with a native messaging host, and uses a cache mechanism
   * to serve responses quickly while updating them in the background.
   */
  /**
   * Global variable to track the engine timestamp.
   * This value is used to invalidate the cache when the underlying engine
   * is updated.
   */
  let engineTimestamp = 0;
  let configurationGeneration = 0;
  const CSS_RULES_PER_INSERT = 1000;
  // Queues scriptlet calls in the page (MAIN world) for the scriptlets/*.js
  // files injected right after; each file runs and removes its own queue.
  // Injected functions and files are exempt from the page's CSP, unlike a
  // page script element. Runs as a function, so it must not close over anything.
  const CLOUDFLARE_CHALLENGE_EXCLUDES = [
    '*://challenges.cloudflare.com/*',
    '*://*.challenges.cloudflare.com/*',
    '*://*/cdn-cgi/challenge*'
  ];
  const isCloudflareChallengeURL = url => {
    if (typeof url !== 'string') return false;
    try {
      const { hostname, pathname } = new URL(url);
      return hostname === 'challenges.cloudflare.com'
        || hostname.endsWith('.challenges.cloudflare.com')
        || pathname.startsWith('/cdn-cgi/challenge');
    } catch (_) {
      return false;
    }
  };
  const sameStringList = (a, b) => Array.isArray(a) && Array.isArray(b)
    && a.length === b.length && a.every((value, index) => value === b[index]);
  const WARM_SCRIPTLET_PREFIX = 'wblock-early-';
  const WARM_SCRIPTLET_LEASE_MS = 7 * 24 * 60 * 60 * 1000;
  const WARM_PROCEDURAL_PREFIX = 'wblock-procedural-';
  const WARM_ORIGIN_LIMIT = 32;
  const warmOriginFromUrl = (url, prefix) => {
    if (typeof url !== 'string' || isCloudflareChallengeURL(url)) return null;
    try {
      const parsed = new URL(url);
      if ((parsed.protocol !== 'http:' && parsed.protocol !== 'https:') || parsed.port) return null;
      return {
        id: `${prefix}${parsed.protocol.slice(0, -1)}-${parsed.hostname}`,
        match: `${parsed.protocol}//${parsed.hostname}/*`
      };
    } catch (_) {
      return null;
    }
  };
  const createWarmOriginRegistry = ({ prefix, limit = WARM_ORIGIN_LIMIT, registerSpec }) => {
    const entries = new Map();
    let hydrated = false;
    let pendingOps = 0;
    let queue = Promise.resolve();
    const hydrate = async () => {
      if (hydrated) return;
      if (typeof browser.scripting?.getRegisteredContentScripts === 'function') {
        const scripts = await browser.scripting.getRegisteredContentScripts().catch(() => []);
        for (const script of scripts || []) {
          if (script && typeof script.id === 'string' && script.id.startsWith(prefix)) {
            entries.set(script.id, Array.isArray(script.js) ? script.js.join('\0') : '');
          }
        }
      }
      hydrated = true;
    };
    return {
      sync(url, js) {
        if (!(browser.scripting && typeof browser.scripting.registerContentScripts === 'function')) return null;
        const target = warmOriginFromUrl(url, prefix);
        if (!target) return null;
        const { id, match } = target;
        const signature = js.join('\0');
        if (hydrated) {
          if (entries.get(id) === signature) return null;
          if (js.length === 0 && !entries.has(id)) return null;
        }
        pendingOps += 1;
        queue = queue.then(async () => {
          await hydrate();
          if (entries.get(id) === signature) return;
          if (js.length === 0 && !entries.has(id)) return;
          if (js.length === 0) {
            entries.delete(id);
            await browser.scripting.unregisterContentScripts({ ids: [id] }).catch(() => {});
            return;
          }
          const existing = await browser.scripting.getRegisteredContentScripts({ ids: [id] }).catch(() => []);
          if (existing.length > 0) {
            await browser.scripting.unregisterContentScripts({ ids: [id] }).catch(() => {});
          }
          await registerSpec(id, match, js);
          entries.delete(id);
          entries.set(id, signature);
          while (entries.size > limit) {
            const oldestId = entries.keys().next().value;
            entries.delete(oldestId);
            await browser.scripting.unregisterContentScripts({ ids: [oldestId] }).catch(() => {});
          }
        }).catch(() => {}).finally(() => { pendingOps -= 1; });
        return queue;
      },
      clear() {
        if (!(browser.scripting && typeof browser.scripting.unregisterContentScripts === 'function')) return Promise.resolve();
        if (hydrated && entries.size === 0 && pendingOps === 0) return queue;
        pendingOps += 1;
        queue = queue.then(async () => {
          let ids;
          if (hydrated) {
            ids = [...entries.keys()];
          } else if (typeof browser.scripting.getRegisteredContentScripts === 'function') {
            const scripts = await browser.scripting.getRegisteredContentScripts().catch(() => []);
            ids = (scripts || [])
              .map(script => script && script.id)
              .filter(id => typeof id === 'string' && id.startsWith(prefix));
            hydrated = true;
          } else {
            ids = [];
          }
          entries.clear();
          if (ids.length > 0) {
            await browser.scripting.unregisterContentScripts({ ids }).catch(() => {});
          }
        }).catch(() => {}).finally(() => { pendingOps -= 1; });
        return queue;
      },
      reset() {
        entries.clear();
        hydrated = false;
      }
    };
  };
  const warmScriptletRegistry = createWarmOriginRegistry({
    prefix: WARM_SCRIPTLET_PREFIX,
    registerSpec: async (id, match, js) => {
      const spec = {
        id,
        matches: [match],
        excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
        js,
        runAt: 'document_start',
        world: 'MAIN',
        allFrames: true
      };
      try {
        await browser.scripting.registerContentScripts([{ ...spec, persistAcrossSessions: true }]);
      } catch (_) {
        await browser.scripting.registerContentScripts([{ ...spec, persistAcrossSessions: false }]);
      }
    }
  });
  const syncWarmScriptlets = (url, uboCalls) => {
    const names = [...new Set(uboCalls.map(([name]) => name).filter(name => typeof name === 'string' && name && !name.startsWith('trusted-')))];
    return warmScriptletRegistry.sync(url, names.length > 0 ? ['early/warm-scriptlets.js', ...names.map(name => `scriptlets/${name}.js`)] : []);
  };
  const clearWarmScriptlets = () => warmScriptletRegistry.clear();
  const warmProceduralRegistry = createWarmOriginRegistry({
    prefix: WARM_PROCEDURAL_PREFIX,
    registerSpec: async (id, match, js) => {
      const spec = {
        id,
        matches: [match],
        excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
        js,
        runAt: 'document_start',
        allFrames: true,
        persistAcrossSessions: false
      };
      try {
        await browser.scripting.registerContentScripts([{ ...spec, matchAboutBlank: true, matchOriginAsFallback: true }]);
      } catch (_) {
        try {
          await browser.scripting.registerContentScripts([{ ...spec, matchAboutBlank: true }]);
        } catch (_) {
          await browser.scripting.registerContentScripts([spec]);
        }
      }
    }
  });
  const syncWarmProcedural = (url, isolatedFilters) => {
    const hasFilters = Array.isArray(isolatedFilters) && isolatedFilters.length > 0;
    warmProceduralRegistry.sync(url, hasFilters ? ['procedural.js'] : []);
  };
  const clearWarmProcedural = () => warmProceduralRegistry.clear();
  const queueScriptletCalls = (calls, warm) => {
    try {
      if (warm === null) {
        try { localStorage.removeItem('__wblock_scriptlets_v1'); } catch (_) {}
      } else if (warm && Array.isArray(warm.calls)) {
        try { localStorage.setItem('__wblock_scriptlets_v1', JSON.stringify(warm)); } catch (_) {}
      }
      const ran = globalThis[Symbol.for('wbe.warmScriptletKeys')];
      const queue = globalThis.__wbeScriptletCalls || (globalThis.__wbeScriptletCalls = {});
      const needed = [];
      for (const call of calls) {
        if (ran) {
          try {
            if (ran.has(JSON.stringify(call))) continue;
          } catch (_) {}
        }
        const [name, ...args] = call;
        const pending = queue[name] || (queue[name] = []);
        if (!pending.some(item => item.length === args.length && item.every((value, i) => value === args[i]))) pending.push(args);
        if (!needed.includes(name)) needed.push(name);
      }
      return needed;
    } catch (_) {
      return [];
    }
  };
  // AdGuard-syntax rules with no uBO equivalent arrive as `adg:<name>` calls,
  // raw `#%#` scripts as `adg:js`; both run the way AdGuard runs them.
  const ADGUARD_PREFIX = 'adg:';
  let adguardScriptlets;
  const loadAdguardScriptlets = () => adguardScriptlets || (adguardScriptlets = import('./scriptlets/adguard.js')
    .then(() => globalThis.wbeAdguardScriptlets || null)
    .catch(error => { logError('[wBlock] Failed to load AdGuard scriptlets', error); return null; }));
  // A page script element, like AdGuard's injector, so the code runs as the
  // page wrote it. Runs as a function, so it must not close over anything.
  const runPageScript = code => {
    try {
      const parent = document.head || document.documentElement;
      if (!parent) return false;
      // Pages that enforce Trusted Types (YouTube) reject a plain string.
      const key = Symbol.for('wBlock.pageScriptPolicy');
      let policy = window[key];
      if (policy === undefined) {
        try {
          policy = window.trustedTypes ? window.trustedTypes.createPolicy('wblock-scripts', { createScript: text => text }) : null;
        } catch (_) {
          policy = null;
        }
        try {
          Object.defineProperty(window, key, { value: policy });
        } catch (_) {}
      }
      const script = document.createElement('script');
      script.textContent = policy ? policy.createScript(code) : code;
      parent.appendChild(script);
      script.remove();
      return true;
    } catch (_) {
      return false;
    }
  };
  const runAdguardCalls = async (target, calls) => {
    const library = calls.some(([name]) => name !== 'adg:js') ? await loadAdguardScriptlets() : null;
    return Promise.all(calls.map(([prefixed, ...args]) => {
      const name = prefixed.slice(ADGUARD_PREFIX.length);
      if (name === 'js') return executeInFrame({ target, world: 'MAIN', injectImmediately: true, func: runPageScript, args });
      const func = library && library.getScriptletFunction(name);
      if (!func) return undefined;
      const source = { name, args, engine: 'extension', version: '', verbose: false };
      return executeInFrame({ target, world: 'MAIN', injectImmediately: true, func, args: [source, args] });
    }));
  };
  const runScriptlets = async (target, calls, url) => {
    const adguard = calls.filter(([name]) => name.startsWith(ADGUARD_PREFIX));
    const ubo = adguard.length > 0 ? calls.filter(([name]) => !name.startsWith(ADGUARD_PREFIX)) : calls;
    const isTopFrame = Array.isArray(target?.frameIds) && target.frameIds.length === 1 && target.frameIds[0] === 0;
    const warmCalls = isTopFrame
      ? ubo.filter(([name]) => typeof name === 'string' && name && !name.startsWith('trusted-'))
      : [];
    const warmRegistration = isTopFrame && url ? syncWarmScriptlets(url, warmCalls) : null;
    const pending = adguard.map(async call => {
      const [result] = await runAdguardCalls(target, [call]);
      return result ? [] : [call];
    });
    if (ubo.length > 0) {
      const warm = isTopFrame
        ? (warmCalls.length > 0 ? { exp: Date.now() + WARM_SCRIPTLET_LEASE_MS, calls: warmCalls } : null)
        : undefined;
      const queued = await executeInFrame({ target, world: 'MAIN', injectImmediately: true, func: queueScriptletCalls, args: warm === undefined ? [ubo] : [ubo, warm] });
      if (!queued) pending.push(ubo);
      else {
        const names = Array.isArray(queued.result)
          ? queued.result
          : [...new Set(ubo.map(([name]) => name))];
        // Ensure dynamic document_start registration finishes before any reload
        // scriptlet (e.g. set-cookie-reload) reloads the page.
        if (warmRegistration && names.some(name => name.endsWith('-reload'))) {
          await warmRegistration;
        }
        if (names.length > 0) {
          const batched = await executeInFrame({
            target,
            world: 'MAIN',
            injectImmediately: true,
            files: names.map(name => `scriptlets/${name}.js`)
          });
          if (!batched) {
            if (names.length === 1) {
              pending.push(ubo.filter(call => call[0] === names[0]));
            } else {
              for (const name of names) {
                const result = await executeInFrame({ target, world: 'MAIN', injectImmediately: true, files: [`scriptlets/${name}.js`] });
                pending.push(result ? [] : ubo.filter(call => call[0] === name));
              }
            }
          }
        }
      }
    }
    return (await Promise.all(pending)).flat();
  };
  // Safari's extension error summary shows only the first console argument, so
  // each line is one string with its details folded in.
  const formatLogValue = value => {
    if (value instanceof Error) return value.stack || value.message || String(value);
    if (typeof value === 'string') return value;
    try {
      return JSON.stringify(value);
    } catch (_error) {
      return String(value);
    }
  };
  const logError = (...args) => console.error(args.map(formatLogValue).join(' '));
  // Frames without website access, or whose tab closed or navigated away
  // ("Tab not found"), are skipped quietly.
  const SKIPPED_TARGET_PATTERNS = ['permission', 'not allowed', 'denied', 'cannot access', 'not granted', 'not permitted', 'does not have access', 'not found'];
  const isSkippedTarget = error => {
    const message = String((error && error.message) || error || '').toLowerCase();
    return SKIPPED_TARGET_PATTERNS.some(pattern => message.includes(pattern));
  };
  const executeInFrame = async injection => {
    let results;
    try {
      results = await browser.scripting.executeScript(injection);
    } catch (error) {
      if (!isSkippedTarget(error)) {
        logError('[wBlock] Failed to execute script in target', injection.target, 'error', error);
      }
      return;
    }
    if (results?.[0]?.error) {
      if (!isSkippedTarget(results[0].error)) {
        logError('[wBlock] Failed to execute script in target', injection.target, 'error', results[0].error);
      }
      return;
    }
    return results?.[0];
  };
  /**
   * Applies a per-page payload to one frame. Scriptlets are queued first so
   * they start as early as the frame allows.
   *
   * @param tabId ID of the tab to apply the configuration to.
   * @param frameId ID of the frame to apply the configuration to.
   * @param configuration Payload from the native handler.
   * @returns Promise resolving to the scriptlets that still need injection.
   */
  // Marks a frame whose page styles are all in place. WebKit drops inserted sheets
  // when a page leaves through a cross-site commit; after a bfcache restore the
  // content script reads this property to see whether they survived. The marker
  // goes in last, only after every chunk succeeded, so it never stands for a
  // partial set. !important keeps the page's ordinary rules from covering it. Keep
  // the name in sync with content.js.
  const FRAME_STYLES_MARKER = ':root { --wblock-frame-styles: 1 !important; }';
  // Inserts the page's styles and hides into one frame, one chunk at a time. One
  // rule per selector: a selector the engine rejects drops only itself. A failed
  // chunk stops the set. Chunks already inserted stay, since they are correct
  // hides, and the caller's retry adds the rest. Nothing is removed, so live CSS
  // is never disturbed.
  const insertFrameStyles = async (target, configuration) => {
    const rules = [...(configuration.styles || []), ...(configuration.css || []).map(selector => `${selector} { display: none !important; }`)];
    if (rules.length === 0) return { state: "empty" };
    // The marker is the last rule, so it lands in the last chunk and only after
    // every chunk before it succeeded. Chunks stay within CSS_RULES_PER_INSERT.
    rules.push(FRAME_STYLES_MARKER);
    try {
      for (let i = 0; i < rules.length; i += CSS_RULES_PER_INSERT) {
        await browser.scripting.insertCSS({ target, origin: 'USER', css: rules.slice(i, i + CSS_RULES_PER_INSERT).join('\n') });
      }
    } catch (error) {
      if (isSkippedTarget(error)) return { state: "skipped" };
      logError('[wBlock] Failed to insert styles in target', target, 'error', error);
      return { state: "error", error: String(error && error.message ? error.message : error) };
    }
    return { state: "applied" };
  };
  const MAIN_PROCEDURAL_RE = /"type"\s*:\s*"matches-(?:prop|property)"/;
  const partitionProcedural = rules => {
    const isolated = [];
    const main = [];
    for (const rule of rules || []) {
      (MAIN_PROCEDURAL_RE.test(rule) ? main : isolated).push(rule);
    }
    return { isolated, main };
  };
  const applyProceduralInWorld = filters => {
    if (!globalThis.wbeProcedural) return false;
    try {
      globalThis.wbeProcedural.apply(filters);
    } catch (_) {}
    return true;
  };
  const applyProcedural = async (target, procedural) => {
    const { isolated, main } = Array.isArray(procedural) ? partitionProcedural(procedural) : procedural;
    const jobs = [];
    for (const [world, filters] of [['ISOLATED', isolated], ['MAIN', main]]) {
      if (!filters.length) continue;
      jobs.push((async () => {
        const applied = await executeInFrame({ target, world, func: applyProceduralInWorld, args: [filters] });
        if (applied?.result) return true;
        const loaded = await executeInFrame({ target, world, files: ['procedural.js'], injectImmediately: true });
        if (!loaded) return false;
        const done = await executeInFrame({ target, world, func: applyProceduralInWorld, args: [filters] });
        return done?.result === true;
      })());
    }
    const results = await Promise.all(jobs);
    return results.every(Boolean);
  };
  const applyConfiguration = (tabId, frameId, configuration, url) => {
    const target = { tabId, frameIds: [frameId] };
    const procedural = configuration.procedural || [];
    const partitioned = partitionProcedural(procedural);
    if (frameId === 0 && url) syncWarmProcedural(url, partitioned.isolated);
    const pending = [runScriptlets(target, configuration.scriptlets || [], url), insertFrameStyles(target, configuration)];
    if (procedural.length > 0) pending.push(applyProcedural(target, partitioned));
    return Promise.allSettled(pending).then(results => {
      for (const result of results) {
        if (result.status === 'rejected' && !isSkippedTarget(result.reason)) {
          logError('[wBlock] Failed to apply configuration in target', target, 'error', result.reason);
        }
      }
      return results[0].status === 'fulfilled' ? results[0].value : (configuration.scriptlets || []);
    });
  };
  /**
   * Cache to store the rules for a given URL. The key is a URL (string) and
   * the value is a Configuration. Caching content script configurations allows us
   * to respond to content script requests quickly while also updating the cache
   * in the background.
   */
  const cache = new Map();
  // Include frame configurations in the bound: their URLs can change on every
  // navigation even when the top-level URL stays the same.
  const CONFIG_CACHE_LIMIT = 128;
  /**
   * Persistent copy of the configuration cache (top frames only).
   *
   * The background page is not persistent, so the in-memory cache dies with
   * it (e.g. whenever Safari restarts). The first page load after a cold
   * start would then have to wait for the native host to spawn and load the
   * filter engine, which can take long enough that scriptlets miss their
   * injection window. To avoid that, top-frame configurations are mirrored
   * to browser.storage.local and restored on startup: stale entries are
   * served instantly and revalidated in the background, and the regular
   * engineTimestamp check drops them as soon as the native host reports a
   * newer engine.
   */
  const PERSISTED_CONFIG_CACHE_KEY = "wblockConfigCacheV2";
  const USERSCRIPTS_ACTIVE_CACHE_KEY = "wblock.userScriptsActive.v1";
  const WARM_FILTER_STATE_CACHE_KEY = "wblock.warmFilterState.v1";
  let lastPersistedUserScriptsActive = null;
  let lastPersistedWarmFilterStateKey = null;
  const PERSISTED_CONFIG_CACHE_SCHEMA_VERSION = 2;
  // Keys written by 3.2.3 builds that nothing reads anymore.
  const RETIRED_STORAGE_KEYS = ["wblockConfigCacheV1", "wblockRedirectDNRStatusReport"];
  const PERSISTED_CONFIG_CACHE_LIMIT = 40;
  const PERSIST_CONFIG_CACHE_DELAY_MS = 1000;
  let persistConfigCacheTimer = null;
  const persistConfigCache = () => {
    if (persistConfigCacheTimer !== null) {
      return;
    }
    const generation = configurationGeneration;
    persistConfigCacheTimer = setTimeout(async () => {
      persistConfigCacheTimer = null;
      if (generation !== configurationGeneration) return;
      try {
        const entries = [];
        for (const [key, configuration] of cache) {
          // Top-frame cache keys have no topUrl component.
          if (key.endsWith("#")) {
            entries.push([key, configuration]);
          }
        }
        await browser.storage.local.set({
          [PERSISTED_CONFIG_CACHE_KEY]: {
            schemaVersion: PERSISTED_CONFIG_CACHE_SCHEMA_VERSION,
            engineTimestamp,
            entries: entries.slice(-PERSISTED_CONFIG_CACHE_LIMIT)
          }
        });
      } catch (error) {
        console.warn("[wBlock] Failed to persist config cache:", error);
      }
    }, PERSIST_CONFIG_CACHE_DELAY_MS);
  };
  const clearPersistedConfigCache = () => {
    if (persistConfigCacheTimer !== null) {
      clearTimeout(persistConfigCacheTimer);
      persistConfigCacheTimer = null;
    }
    return browser.storage.local.remove(PERSISTED_CONFIG_CACHE_KEY).catch(error => {
      console.warn("[wBlock] Failed to clear persisted config cache:", error);
    });
  };
  const configCacheHydration = (async () => {
    const generation = configurationGeneration;
    for (const key of RETIRED_STORAGE_KEYS) {
      browser.storage.local.remove(key).catch(() => {});
    }
    try {
      const stored = await browser.storage.local.get([
        PERSISTED_CONFIG_CACHE_KEY,
        USERSCRIPTS_ACTIVE_CACHE_KEY,
        WARM_FILTER_STATE_CACHE_KEY
      ]);
      if (lastPersistedUserScriptsActive === null && typeof stored?.[USERSCRIPTS_ACTIVE_CACHE_KEY] === "boolean") {
        lastPersistedUserScriptsActive = stored[USERSCRIPTS_ACTIVE_CACHE_KEY];
      }
      if (lastPersistedWarmFilterStateKey === null && typeof stored?.[WARM_FILTER_STATE_CACHE_KEY] === "string") {
        lastPersistedWarmFilterStateKey = stored[WARM_FILTER_STATE_CACHE_KEY];
      }
      if (generation !== configurationGeneration) return;
      const persisted = stored && stored[PERSISTED_CONFIG_CACHE_KEY];
      if (persisted && persisted.schemaVersion !== PERSISTED_CONFIG_CACHE_SCHEMA_VERSION) {
        // Entries from another schema are discarded whole; the next native lookup rebuilds them.
        await browser.storage.local.remove(PERSISTED_CONFIG_CACHE_KEY);
        return;
      }
      if (!persisted || typeof persisted.engineTimestamp !== "number" || !Array.isArray(persisted.entries)) {
        return;
      }
      // A native response that arrived before hydration finished is fresher
      // than anything on disk; in that case keep what we have.
      if (cache.size > 0 || engineTimestamp !== 0) {
        return;
      }
      engineTimestamp = persisted.engineTimestamp;
      for (const entry of persisted.entries.slice(-PERSISTED_CONFIG_CACHE_LIMIT)) {
        if (Array.isArray(entry) && typeof entry[0] === "string" && entry[1] && typeof entry[1] === "object") {
          cache.set(entry[0], entry[1]);
        }
      }
    } catch (error) {
      console.warn("[wBlock] Failed to hydrate config cache:", error);
    }
  })();
  // Native validation is authoritative; only broadcast session invalidation to tabs.
  const clearDocumentStartSessionCache = async () => {
    if (!browser.tabs || typeof browser.tabs.query !== "function") return;
    try {
      const tabs = await browser.tabs.query({});
      await Promise.all(tabs.map(tab => {
        if (!tab || typeof tab.id !== "number") return Promise.resolve();
        return browser.tabs.sendMessage(tab.id, {
          type: "wblock:clearDocumentStartSessionCache"
        }).catch(() => {});
      }));
    } catch {}
  };
  const nativeMessageTimeoutMs = request => {
    const action = request && typeof request.action === "string" ? request.action : "";
    if (action === "syncZapperRules" || action === "getZapperRules") return 3500;
    if (action === "startFilterUpdate" || action === "getFilterUpdateStatus") return 10000;
    // A script pass can download several files; give it room before the
    // queue moves on. The native gate refuses overlapping runs anyway.
    if (action === "maybeUpdateUserScripts" || action === "maybeStageFilterUpdates") return 120000;
    // Cold native-host launches wait for app data to load; a short cutoff
    // fails the whole page init (#893).
    if (action === "getBlockingState") return 10000;
    return 30000;
  };
  const withNativeMessageTimeout = (promise, timeoutMs, action) => {
    let timer = null;
    return Promise.race([Promise.resolve(promise).finally(() => {
      if (timer !== null) clearTimeout(timer);
    }), new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`Native message timed out: ${action || "unknown"}`)), timeoutMs);
    })]);
  };
  // Sequential frames of one page, and iframe-heavy apps, ask for the same
  // configuration many times a second. A cache entry the native host
  // confirmed within this window is served without another lookup or state
  // query. Any state-changing native call ends the window for every entry.
  // The same window covers per-frame state reads (site state, No Autoplay,
  // zapper rules, userscripts): identical reads share one native answer.
  const CONFIG_REVALIDATE_INTERVAL_MS = 5000;
  const NATIVE_WARMUP_URL = "https://warmup.wblock.invalid/";
  let realPageNativeRequestStarted = false;
  const configValidatedAt = new Map();
  const recentNativeReads = new Map();
  const recentHostBlockingState = new Map();
  const isConfigFresh = key => Date.now() - (configValidatedAt.get(key) || 0) < CONFIG_REVALIDATE_INTERVAL_MS;
  // A lookup that was in flight when state changed must not start a window.
  let nativeStateEpoch = 0;
  let dynamicMutationEpoch = 0;
  const forgetRecentNativeState = () => {
    nativeStateEpoch += 1;
    configValidatedAt.clear();
    recentNativeReads.clear();
    recentHostBlockingState.clear();
  };
  const recordHostBlockingState = (url, disabled, paused) => {
    if (typeof url !== "string" || url === NATIVE_WARMUP_URL || !/^https?:\/\//i.test(url)) return;
    if (typeof disabled !== "boolean" || typeof paused !== "boolean") return;
    try {
      const host = normalizeSiteDisabledHost(new URL(url).hostname);
      if (!host) return;
      recentHostBlockingState.delete(host);
      recentHostBlockingState.set(host, { disabled, paused, at: Date.now() });
      if (recentHostBlockingState.size > 64) {
        recentHostBlockingState.delete(recentHostBlockingState.keys().next().value);
      }
    } catch (_) {}
  };
  // Mutations end the window when sent and again when done, so reads that
  // overlapped them are not shared either.
  const forgetStaleStateAround = (action, response) => {
    if (!/^(set|resume|pause|clear|sync|delete)/.test(action)) return response;
    dynamicMutationEpoch += 1;
    forgetRecentNativeState();
    Promise.resolve(response).finally(() => {
      dynamicMutationEpoch += 1;
      forgetRecentNativeState();
    }).catch(() => {});
    return response;
  };
  const RECENT_NATIVE_READ_LIMIT = 128;
  const readNativeRecently = (request, send = sendPriorityNativeMessage, shareable = () => true) => {
    const key = JSON.stringify(request);
    const hit = recentNativeReads.get(key);
    if (hit && Date.now() - hit.at < CONFIG_REVALIDATE_INTERVAL_MS) return hit.promise;
    const promise = send(request);
    const entry = { promise, at: Date.now() };
    recentNativeReads.delete(key);
    recentNativeReads.set(key, entry);
    if (recentNativeReads.size > RECENT_NATIVE_READ_LIMIT) {
      recentNativeReads.delete(recentNativeReads.keys().next().value);
    }
    const forget = () => {
      if (recentNativeReads.get(key) === entry) recentNativeReads.delete(key);
    };
    // Failures and malformed answers are never shared; the next frame asks again.
    promise.then(response => {
      if (!response || typeof response !== "object" || response.error
        || response.state === "error" || response.ok === false || !shareable(response)) forget();
    }, forget);
    return promise;
  };
  // Maintenance pings (auto-update, filter staging) can run for minutes. They
  // get a lane of their own so interactive calls never wait behind them.
  const nativeMessageLanes = { interactive: Promise.resolve(), maintenance: Promise.resolve() };
  const sendLanedNativeMessage = (lane, request) => {
    const action = request && typeof request.action === "string" ? request.action : "";
    const response = nativeMessageLanes[lane].then(() => withNativeMessageTimeout(browser.runtime.sendNativeMessage("application.id", request), nativeMessageTimeoutMs(request), action));
    nativeMessageLanes[lane] = response.catch(() => {});
    return forgetStaleStateAround(action, response);
  };
  const sendQueuedNativeMessage = request => sendLanedNativeMessage("interactive", request);
  const sendMaintenanceNativeMessage = request => sendLanedNativeMessage("maintenance", request);
  const sendPriorityNativeMessage = request => {
    const action = request && typeof request.action === "string" ? request.action : "";
    return forgetStaleStateAround(action, withNativeMessageTimeout(
      browser.runtime.sendNativeMessage("application.id", request),
      nativeMessageTimeoutMs(request),
      action
    ));
  };
  // Every frame's userscript reply used to carry each matching script's full
  // source (580 KB per YouTube frame). Native now sends a payload this page
  // already holds as its digest alone, and the reply is completed here.
  const userScriptContents = new Map(); // script id -> { key, content }
  const USERSCRIPT_CONTENT_CACHE_CHARS = 8 * 1024 * 1024;
  let userScriptContentChars = 0;
  const sendUserScriptRequest = async request => {
    const known = new Map(userScriptContents);
    const response = await sendPriorityNativeMessage({ ...request,
      cachedContent: Object.fromEntries([...known].map(([id, entry]) => [id, entry.key])) });
    for (const script of Array.isArray(response?.userScripts) ? response.userScripts : []) {
      const key = script && script.contentKey;
      if (typeof key !== "string") continue;
      delete script.contentKey;
      if (typeof script.content !== "string") {
        // A digest we listed always comes back with its source.
        if (known.get(script.id)?.key === key) script.content = known.get(script.id).content;
        continue;
      }
      userScriptContentChars -= userScriptContents.get(script.id)?.content.length || 0;
      userScriptContents.delete(script.id);
      userScriptContents.set(script.id, { key, content: script.content });
      userScriptContentChars += script.content.length;
      for (const [id, entry] of userScriptContents) {
        if (userScriptContentChars <= USERSCRIPT_CONTENT_CACHE_CHARS) break;
        userScriptContents.delete(id);
        userScriptContentChars -= entry.content.length;
      }
    }
    return response;
  };
  let nativeStatePort = null;
  let nativeStateReconnectTimer = null;
  const connectNativeStatePort = () => {
    if (!(browser.runtime && typeof browser.runtime.connectNative === "function") || nativeStatePort) return;
    try {
      const port = browser.runtime.connectNative("application.id");
      nativeStatePort = port;
      if (port && port.onMessage) {
        port.onMessage.addListener(message => {
          const action = message && (
            message.action ||
            message.name ||
            message.messageName ||
            (message.userInfo && message.userInfo.action)
          );
          dynamicMutationEpoch += 1;
          forgetRecentNativeState();
          if (action === "wblock:userscriptsChanged") {
            clearDocumentStartSessionCache();
            void syncDynamicContentScripts(true);
          } else if (action === "wblock:dnrRulesChanged") {
            void clearWarmScriptlets();
            void clearWarmProcedural();
            void syncDynamicContentScripts(true);
            void scheduleInstallRemoveParamDNRRules(true);
          } else if (action === "wblock:zapperRulesChanged") {
            void syncDynamicContentScripts(true).then(() => {
              if (browser.tabs && typeof browser.tabs.query === "function") {
                browser.tabs.query({}).then(tabs => Promise.all(tabs.map(tab => {
                  if (!tab || typeof tab.id !== "number") return Promise.resolve();
                  return browser.tabs.sendMessage(tab.id, { type: "wblock:zapper:reloadRules" }).catch(() => {});
                }))).catch(() => {});
              }
            });
          } else {
            void clearWarmScriptlets();
            void clearWarmProcedural();
            void syncDynamicContentScripts(true);
          }
        });
      }
      if (port && port.onDisconnect) {
        port.onDisconnect.addListener(() => {
          if (nativeStatePort === port) nativeStatePort = null;
          if (nativeStateReconnectTimer !== null) clearTimeout(nativeStateReconnectTimer);
          nativeStateReconnectTimer = setTimeout(() => {
            nativeStateReconnectTimer = null;
            connectNativeStatePort();
          }, 1000);
        });
      }
    } catch (error) {
      console.warn("[wBlock] Failed to open native state port:", error);
    }
  };
  connectNativeStatePort();
  /**
   * Returns a cache key for the given URL and top-level URL.
   *
   * @param url - Page URL for which the rules are requested.
   * @param topUrl - Top-level page URL (to distinguish between frames)
   * @returns The cache key.
   */
  const normalizeTopHost = topUrl => {
    if (typeof topUrl !== "string" || !topUrl) return "";
    try {
      return new URL(topUrl).hostname.toLowerCase();
    } catch (_) {
      return topUrl;
    }
  };
  const stripUrlHash = url => {
    if (typeof url !== "string") return "";
    const hash = url.indexOf("#");
    return hash === -1 ? url : url.slice(0, hash);
  };
  const normalizeHost = url => {
    if (typeof url !== "string" || !url) return "";
    try {
      const parsed = new URL(url);
      return parsed.protocol === "http:" || parsed.protocol === "https:"
        ? parsed.hostname.toLowerCase()
        : "";
    } catch (_) {
      return "";
    }
  };
  const urlCacheKey = (url, topUrl) => `${stripUrlHash(url)}#${normalizeTopHost(topUrl)}`;
  const hostCacheKey = (url, topUrl) => {
    const host = normalizeHost(url);
    return host ? `${host}#${normalizeTopHost(topUrl)}` : null;
  };
  const findCachedEntry = (url, topUrl) => {
    const urlKey = urlCacheKey(url, topUrl);
    if (cache.has(urlKey)) {
      return { key: urlKey, configuration: cache.get(urlKey) };
    }
    const hostKey = hostCacheKey(url, topUrl);
    if (hostKey && cache.has(hostKey)) {
      const configuration = cache.get(hostKey);
      if (configuration && configuration.urlScoped === false) {
        return { key: hostKey, configuration };
      }
    }
    return null;
  };
  // Native lookup also refreshes the bounded configuration cache.
  const requestConfiguration = async (request, url, topUrl) => {
    if (typeof url === "string" && url !== NATIVE_WARMUP_URL && /^https?:\/\//i.test(url)) {
      realPageNativeRequestStarted = true;
    }
    const generation = configurationGeneration;
    const epoch = nativeStateEpoch;
    // Prepare the request payload.
    request.payload = {
      url,
      topUrl
    };
    // Page rules must not wait behind maintenance downloads. Same-page
    // requests are still coalesced by requestConfigurationCoalesced.
    const response = await (request.includeUserScripts
      ? readNativeRecently(request, sendUserScriptRequest,
          reply => Array.isArray(reply.userScripts) && reply.userScripts.length === 0 && !reply.userScriptsError)
      : sendPriorityNativeMessage(request));
    const message = response;
    if (request.includeUserScripts && message) {
      request.userScripts = message.userScripts;
      request.userScriptsError = message.userScriptsError;
      request.zapper = message.zapper;
    }
    if (message && message.state === "error") {
      throw new Error(message.error || "Native configuration unavailable");
    }
    if (!message || !message.payload) {
      const error = message && message.error ? message.error : "Native configuration unavailable";
      throw new Error(error);
    }
    // Inert responses must not replace a usable configuration in the cache.
    const configuration = message.payload;
    const urlKey = urlCacheKey(url, topUrl);
    const altHostKey = hostCacheKey(url, topUrl);
    const key = configuration.urlScoped === false && altHostKey ? altHostKey : urlKey;
    const fresh = epoch === nativeStateEpoch;
    if (configuration.disabled === true || configuration.paused === true) {
      // Pause and site state must not populate the persistent rule cache or
      // restart freshness afterward.
      forgetRecentNativeState();
      if (fresh && topUrl === undefined) recordHostBlockingState(url, configuration.disabled, configuration.paused);
      void clearWarmScriptlets();
      void clearWarmProcedural();
      return configuration;
    }
    if (configuration.engineUnavailable === true) {
      // Pre-upgrade missing .wbe snapshot: keep shared-read caches intact for sibling frames.
      void clearWarmScriptlets();
      void clearWarmProcedural();
      return configuration;
    }
    if (generation !== configurationGeneration) return configuration;
    // Out-of-order concurrent replies with an older engine timestamp must never
    // roll the cache backwards or wipe newer entries.
    const incomingTimestamp = typeof configuration.engineTimestamp === "number" ? configuration.engineTimestamp : 0;
    const currentTimestamp = typeof engineTimestamp === "number" ? engineTimestamp : 0;
    if (currentTimestamp > 0 && incomingTimestamp > 0 && incomingTimestamp < currentTimestamp) {
      return configuration;
    }
    if (incomingTimestamp > currentTimestamp || (currentTimestamp === 0 && configuration.engineTimestamp !== engineTimestamp)) {
      cache.clear();
      forgetRecentNativeState();
      void clearWarmScriptlets();
      void clearWarmProcedural();
      engineTimestamp = configuration.engineTimestamp;
    }
    if (url === NATIVE_WARMUP_URL || url.startsWith("wbe-popup-")) return configuration;
    if (fresh) {
      configValidatedAt.set(key, Date.now());
      if (topUrl === undefined) recordHostBlockingState(url, configuration.disabled, configuration.paused);
    }
    const supersededKey = key === altHostKey ? urlKey : altHostKey;
    if (supersededKey) {
      cache.delete(supersededKey);
      configValidatedAt.delete(supersededKey);
    }
    // Save the new message in the cache for the given host (or URL when URL-scoped).
    // Delete the key first so Map insertion order doubles as LRU order for the
    // persisted slice.
    cache.delete(key);
    cache.set(key, configuration);
    let evictedTopFrame = false;
    if (cache.size > CONFIG_CACHE_LIMIT) {
      const evicted = cache.keys().next().value;
      evictedTopFrame = typeof evicted === "string" && evicted.endsWith("#");
      cache.delete(evicted);
      configValidatedAt.delete(evicted);
    }
    if (key.endsWith("#") || evictedTopFrame) {
      persistConfigCache();
    }
    return configuration;
  };
  // Safari lacks onCreatedNavigationTarget. As in uBO, a newly created tab
  // with an opener stays a candidate for 10 s, and every http(s), blob: or data: URL it reaches
  // in that time, redirects included, is judged against the page that opened it.
  const popupCandidates = new Map();
  const POPUP_CANDIDATE_MS = 10000;
  const checkPopup = async (tabId, target) => {
    const candidate = popupCandidates.get(tabId);
    if (!candidate || !/^(?:https?|blob|data):/i.test(target || '') || Date.now() > candidate.expires) return;
    try {
      const opener = await candidate.opener;
      if (!opener) return;
      // An internal lookup URI retains the opener host for native pause/site checks.
      const configuration = await requestConfiguration({}, 'wbe-popup-' + opener.source + '#' + target.split('#')[0], undefined);
      if (configuration.disabled || configuration.paused || !configuration.popup_blocked) return;
      const current = await browser.tabs.get(tabId);
      // A lookup that lost a navigation race must never close the new page;
      // the newer URL has its own check.
      if (popupCandidates.get(tabId) === candidate && current.url === target && current.openerTabId === opener.id) {
        popupCandidates.delete(tabId);
        await browser.tabs.remove(tabId);
      }
    } catch {
      // A tab or opener may disappear while its native lookup is in flight.
    }
  };
  const registerPopupCandidate = tab => {
    if (!tab || typeof tab.id !== "number" || typeof browser.tabs?.get !== "function") return;
    // Safari leaves openerTabId off the created event; tabs.get reports it.
    // The opener page is read now, before it can navigate away.
    const opener = browser.tabs.get(tab.id).then(async current => {
      if (!Number.isInteger(current.openerTabId)) return null;
      const { url } = await browser.tabs.get(current.openerTabId);
      return /^https?:/i.test(url || '') ? { id: current.openerTabId, source: url.split('#')[0] } : null;
    }).catch(() => null);
    popupCandidates.set(tab.id, { opener, expires: Date.now() + POPUP_CANDIDATE_MS });
    if (popupCandidates.size > 128) popupCandidates.delete(popupCandidates.keys().next().value);
    void checkPopup(tab.id, tab.url);
  };

  const pendingConfigurationRequests = new Map();
  const requestConfigurationCoalesced = (request, url, topUrl) => {
    const key = urlCacheKey(url, topUrl);
    const pending = pendingConfigurationRequests.get(key);
    if (pending) {
      return pending;
    }
    const requestPromise = requestConfiguration(request, url, topUrl).finally(() => {
      if (pendingConfigurationRequests.get(key) === requestPromise) {
        pendingConfigurationRequests.delete(key);
      }
    });
    pendingConfigurationRequests.set(key, requestPromise);
    return requestPromise;
  };
  const getConfiguration = async (message, url, topUrl, authoritative = false) => {
    // Userscript replies need a native answer even when rules are cached. Carry
    // both in one native request; cache only the configuration. A bfcache restore
    // takes the same path, so a page cached before a settings change does not
    // bring back rules the change has already retired.
    if (message.includeUserScripts || authoritative) {
      return { configuration: await requestConfiguration(message, url, topUrl), fromCache: false };
    }
    await configCacheHydration;
    const hit = findCachedEntry(url, topUrl);
    if (hit) {
      cache.delete(hit.key);
      cache.set(hit.key, hit.configuration);
      return { configuration: hit.configuration, cacheKey: hit.key, fromCache: true, fresh: isConfigFresh(hit.key) };
    }
    const configuration = await requestConfigurationCoalesced(message, url, topUrl);
    return { configuration, fromCache: false };
  };
  const emptyConfigurationForState = (disabled, paused) => ({
    css: [],
    procedural: [],
    scriptlets: [],
    userScripts: [],
    engineTimestamp: 0,
    disabled,
    paused
  });
  const frameLookupMessage = (sender, includeUserScripts) => ({
    type: MessageType.InitContentScript,
    includeUserScripts,
    url: sender.url,
    isTopFrame: sender.frameId === 0,
    includeContent: true,
    maxInlineContentBytes: 512 * 1024
  });
  browser.windows?.onFocusChanged?.addListener(windowId => {
    if (windowId !== browser.windows?.WINDOW_ID_NONE) {
      void scheduleInstallRemoveParamDNRRules(false);
    }
  });
  // Native configuration and site state for one frame. Page loads and bfcache
  // restores both read through here so the state checks cannot drift apart.
  const resolveFrameConfiguration = async (message, url, topUrl, authoritative = false) => {
    let configurationResult;
    try {
      configurationResult = await getConfiguration(message, url, topUrl, authoritative);
    } catch (error) {
      const errorMessage = String(error && error.message ? error.message : error);
      logError('[wBlock] Native configuration lookup failed for ', url, errorMessage);
      return { error: errorMessage };
    }
    if (!configurationResult || !configurationResult.configuration) {
      const errorMessage = "Native configuration unavailable";
      logError('[wBlock]', errorMessage, url);
      return { error: errorMessage };
    }
    const { configuration: cachedConfiguration, cacheKey: hitKey, fromCache, fresh } = configurationResult;
    let configuration = cachedConfiguration;
    let cachedBlockingState = null;
    if (fresh) {
      cachedBlockingState = { disabled: false, paused: false };
      configuration = { ...cachedConfiguration, disabled: false, paused: false };
    } else if (fromCache) {
      // Site state covers the whole tab, as native if-domain rules do.
      let host = "";
      try {
        host = new URL(topUrl ?? url).hostname;
      } catch {}
      const epoch = nativeStateEpoch;
      const generation = configurationGeneration;
      try {
        const state = await requestBlockingState(host);
        if (!state || typeof state.disabled !== "boolean" || typeof state.paused !== "boolean") {
          throw new Error("Invalid blocking state from native host");
        }
        cachedBlockingState = state;
      } catch (error) {
        const errorMessage = String(error && error.message ? error.message : error);
        logError('[wBlock] Cached configuration state lookup failed for ', url, errorMessage);
        return { error: errorMessage };
      }
      if (cachedBlockingState.disabled || cachedBlockingState.paused) {
        forgetRecentNativeState();
        void clearWarmScriptlets();
        void clearWarmProcedural();
        configuration = emptyConfigurationForState(
          cachedBlockingState.disabled,
          cachedBlockingState.paused
        );
      } else {
        const stateTimestamp = typeof cachedBlockingState.engineTimestamp === "number"
          ? cachedBlockingState.engineTimestamp
          : null;
        const cachedTimestamp = typeof cachedConfiguration.engineTimestamp === "number"
          ? cachedConfiguration.engineTimestamp
          : 0;
        const cosmeticMismatch = typeof cachedBlockingState.cosmeticFiltering === "boolean"
          && (cachedConfiguration.cosmeticFiltering === undefined
            ? cachedBlockingState.cosmeticFiltering === false
            : cachedConfiguration.cosmeticFiltering !== cachedBlockingState.cosmeticFiltering);
        const engineMatches = stateTimestamp !== null
          && stateTimestamp > 0
          && cachedTimestamp > 0
          && stateTimestamp === cachedTimestamp
          && !cosmeticMismatch;
        configuration = {
          ...cachedConfiguration,
          disabled: false,
          paused: false
        };
        if (engineMatches) {
          if (epoch === nativeStateEpoch
            && generation === configurationGeneration
            && hitKey
            && cache.get(hitKey) === cachedConfiguration) {
            configValidatedAt.set(hitKey, Date.now());
            if (topUrl === undefined) recordHostBlockingState(url, false, false);
          }
        } else if (stateTimestamp !== null && (stateTimestamp !== cachedTimestamp || cosmeticMismatch)) {
          try {
            const refreshed = await requestConfigurationCoalesced(message, url, topUrl);
            if (refreshed.disabled === true || refreshed.paused === true) {
              cachedBlockingState = {
                disabled: refreshed.disabled === true,
                paused: refreshed.paused === true
              };
              configuration = emptyConfigurationForState(
                cachedBlockingState.disabled,
                cachedBlockingState.paused
              );
            } else {
              cachedBlockingState = { disabled: false, paused: false };
              configuration = refreshed;
            }
          } catch (error) {
            console.warn("[wBlock] Stale configuration refresh failed:", error);
          }
        } else {
          // Legacy native hosts without engineTimestamp revalidate in the background.
          void requestConfigurationCoalesced(message, url, topUrl).catch(error => {
            console.warn("[wBlock] Background configuration refresh failed:", error);
          });
        }
      }
    } else if (configuration.disabled === true || configuration.paused === true) {
      configuration = emptyConfigurationForState(configuration.disabled === true, configuration.paused === true);
    }
    // Preserve native state on both response paths. Cached state is never used;
    // it is replaced with the result of the priority state lookup above.
    const response = {
      type: MessageType.InitContentScript,
      ...(message.includeUserScripts ? { userScripts: message.userScripts, userScriptsError: message.userScriptsError, zapper: message.zapper } : {}),
      ...(fromCache
        ? { disabled: cachedBlockingState.disabled, paused: cachedBlockingState.paused }
        : typeof configuration.disabled === "boolean"
          && typeof configuration.paused === "boolean"
          ? { disabled: configuration.disabled, paused: configuration.paused }
          : {})
    };
    // Rules served from cache under an inert state are not applied.
    const applies = !fromCache || !(cachedBlockingState.disabled || cachedBlockingState.paused);
    return { configuration, response, applies };
  };
  // Re-applies only the page's styles and hides to a restored bfcache page. No
  // scriptlets, procedural filters, userscripts or no-autoplay: those are still live
  // in the restored page.
  const restoreFrameStyles = async sender => {
    const tabId = sender.tab && sender.tab.id;
    const frameId = sender.frameId;
    const url = sender.url || '';
    if (!Number.isInteger(tabId) || !Number.isSafeInteger(frameId) || frameId < 0 || !/^https?:\/\//.test(url)) {
      return { restored: false, state: "invalid" };
    }
    const topUrl = frameId === 0 ? undefined : sender.tab.url;
    const resolved = await resolveFrameConfiguration(frameLookupMessage(sender, false), url, topUrl, true);
    if (resolved.error) return { restored: false, state: "error", error: resolved.error };
    const { configuration } = resolved;
    if (configuration.disabled === true || configuration.paused === true) return { restored: false, state: "inactive" };
    // The lookup can finish after the tab moved on. Its rules belong to the page
    // that asked, so a newer top-level document must not receive them. The URL
    // check cannot see a same-URL reload; the stale insert then duplicates one
    // set of hides in the new document, which is harmless. A subframe has no such
    // check: the tab reports only its top-level URL.
    if (frameId === 0) {
      const current = await browser.tabs.get(tabId).catch(() => null);
      if (!current || current.url !== url) return { restored: false, state: "stale" };
    }
    const { state, error } = await insertFrameStyles({ tabId, frameIds: [frameId] }, configuration);
    return { restored: state === "applied", state, error };
  };
  /**
   * Message listener that intercepts messages sent to the background script.
   *
   * @param request Message from the content script.
   * @param sender The sender of the message.
   * @returns The response message from the native host.
   */
  const gmConnectAllows = (entries, target, pageURL) => {
    try {
      const url = new URL(target);
      if (!["http:", "https:"].includes(url.protocol) || url.username || url.password) return false;
      const host = url.hostname.toLowerCase().replace(/\.+$/, "");
      const pageHost = new URL(pageURL).hostname.toLowerCase().replace(/\.+$/, "");
      return entries.some(raw => {
        if (typeof raw !== "string") return false;
        const value = raw.trim().toLowerCase();
        if (value === "*") return true;
        if (value === "self") return host === pageHost;
        if (!value || /[\s/:@?#*]/.test(value) || value.includes("\\") || value.includes("%")) return false;
        try {
          const domain = new URL(`https://${value}`).hostname.toLowerCase().replace(/\.+$/, "");
          return !!domain && (host === domain || host.endsWith(`.${domain}`));
        } catch { return false; }
      });
    } catch { return false; }
  };
  const fetchGMWithConnect = async (target, options, entries, pageURL, redirect) => {
    let url = new URL(target);
    const headers = new Headers(options.headers);
    let method = String(options.method || "GET").toUpperCase();
    let body = options.body;
    for (let hop = 0; hop <= 20; hop++) {
      if (!gmConnectAllows(entries, url.href, pageURL)) throw new Error("GM_xmlhttpRequest redirect blocked by @connect");
      const response = await fetch(url.href, { ...options, method, body, headers, redirect: "manual" });
      if (response.type === "opaqueredirect") throw new Error("GM_xmlhttpRequest cannot safely inspect this redirect");
      if (![301, 302, 303, 307, 308].includes(response.status)) return response;
      if (redirect === "manual") return response;
      if (redirect !== "follow") throw new Error("GM_xmlhttpRequest redirect refused");
      const location = response.headers.get("location");
      if (!location) return response;
      const next = new URL(location, url);
      if (next.origin !== url.origin) {
        for (const name of ["authorization", "cookie", "proxy-authorization"]) headers.delete(name);
      }
      if ((response.status === 303 && method !== "HEAD") || ([301, 302].includes(response.status) && method === "POST")) {
        method = "GET"; body = undefined;
        for (const name of ["content-type", "content-length"]) headers.delete(name);
      }
      if (response.body) await response.body.cancel();
      url = next;
    }
    throw new Error("GM_xmlhttpRequest redirect limit exceeded");
  };
  const FORBIDDEN_GM_XHR_HEADER_NAMES = new Set([
    "accept-charset",
    "accept-encoding",
    "access-control-request-headers",
    "access-control-request-method",
    "connection",
    "content-length",
    "cookie",
    "date",
    "dnt",
    "host",
    "keep-alive",
    "origin",
    "permissions-policy",
    "referer",
    "referrer",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "user-agent",
    "via"
  ]);
  const shouldUseNativeGMXmlhttpRequest = headers => {
    if (!headers || typeof headers !== "object") {
      return false;
    }
    return Object.keys(headers).some(name => {
      const normalized = String(name || "").trim().toLowerCase();
      return FORBIDDEN_GM_XHR_HEADER_NAMES.has(normalized) || normalized.startsWith("proxy-") || normalized.startsWith("sec-");
    });
  };
  const formatGMResponseHeaders = headers => {
    if (typeof headers === "string") {
      return headers;
    }
    if (!headers || typeof headers !== "object") {
      return "";
    }
    return Object.entries(headers).map(([key, value]) => `${key}: ${value}`).join("\r\n");
  };
  const normalizeGMResponseType = responseType => String(responseType || "text").trim().toLowerCase();
  const isBinaryGMResponseType = responseType => {
    const normalized = normalizeGMResponseType(responseType);
    return normalized === "blob" || normalized === "arraybuffer";
  };
  const arrayBufferToBase64 = buffer => {
    const bytes = new Uint8Array(buffer);
    let binary = "";
    const chunkSize = 32768;
    for (let i = 0; i < bytes.length; i += chunkSize) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunkSize));
    }
    return btoa(binary);
  };
  const base64ToUint8Array = base64 => {
    const binary = atob(base64);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  };
  const extractCharsetFromContentType = contentType => {
    const match = String(contentType || "").match(/charset\s*=\s*[\"']?([^;\"'\s]+)/i);
    return match ? match[1].trim() : "";
  };
  const readGMFetchResponseBytes = async (response, maximumBytes) => {
    // A 204 or 304 reply has no body stream to read.
    if (!response.body) return new Uint8Array(0);
    if (typeof response.body.getReader !== "function") {
      throw new Error("GM_xmlhttpRequest response cannot be safely bounded");
    }
    const reader = response.body.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        const chunk = value instanceof Uint8Array ? value : new Uint8Array(value || []);
        total += chunk.byteLength;
        if (total > maximumBytes) throw new Error("GM_xmlhttpRequest response is too large");
        chunks.push(chunk);
      }
    } catch (error) {
      try { await reader.cancel(); } catch (_) {}
      throw error;
    }
    const result = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      result.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return result;
  };
  const decodeGMResponseBytes = (bytes, response, overrideMimeType) => {
    const charset = extractCharsetFromContentType(overrideMimeType) || extractCharsetFromContentType(response.headers.get("content-type"));
    if (typeof TextDecoder === "undefined") return String.fromCharCode(...bytes);
    try {
      return new TextDecoder(charset || "utf-8").decode(bytes);
    } catch (_) {
      return new TextDecoder("utf-8").decode(bytes);
    }
  };
  const parseGMResponseBody = (responseText, responseType) => {
    const normalized = normalizeGMResponseType(responseType);
    if (normalized === "json") {
      try {
        return JSON.parse(responseText || "null");
      } catch (_error) {
        return null;
      }
    }
    return responseText;
  };
  const sendGMPortMessage = async (sender, portName, message) => {
    const tabId = sender.tab?.id;
    if (!tabId || !portName) {
      return false;
    }
    try {
      await browser.tabs.sendMessage(tabId, {
        type: "wblock:gm-port-message",
        portName,
        message
      }, {
        frameId: sender.frameId ?? 0
      });
      return true;
    } catch (error) {
      console.error("[wBlock] Failed to deliver userscript stream chunk:", error);
      return false;
    }
  };
  const streamGMFetchResponseToPort = async (fetchResponse, sender, portName) => {
    if (!fetchResponse.body || typeof fetchResponse.body.getReader !== "function") {
      const declaredLength = Number(fetchResponse.headers.get("content-length") || 0);
      if (!Number.isFinite(declaredLength) || declaredLength > 25 * 1024 * 1024) {
        throw new Error("GM_xmlhttpRequest response is too large");
      }
      const text = await fetchResponse.text();
      const responseLength = new TextEncoder().encode(text).byteLength;
      if (responseLength > 25 * 1024 * 1024) throw new Error("GM_xmlhttpRequest response is too large");
      await sendGMPortMessage(sender, portName, text);
      await sendGMPortMessage(sender, portName, "[DONE]");
      return { responseLength, sentDone: true };
    }

    const reader = fetchResponse.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    let responseLength = 0;
    let sentDone = false;
    const emitLine = async line => {
      const trimmed = String(line || "").trim();
      if (!trimmed || trimmed.startsWith("event:")) return;
      const message = trimmed.startsWith("data:") ? trimmed.slice(5).trim() : trimmed;
      if (!message) return;
      if (message === "[DONE]") sentDone = true;
      await sendGMPortMessage(sender, portName, message);
    };

    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      responseLength += value ? value.byteLength || value.length || 0 : 0;
      if (responseLength > 25 * 1024 * 1024) {
        try { await reader.cancel(); } catch (_) {}
        throw new Error("GM_xmlhttpRequest response is too large");
      }
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split(/\r?\n/);
      buffer = lines.pop() || "";
      for (const line of lines) {
        await emitLine(line);
      }
    }

    buffer += decoder.decode();
    if (buffer) await emitLine(buffer);
    if (!sentDone) await sendGMPortMessage(sender, portName, "[DONE]");
    return { responseLength, sentDone: true };
  };
  const normalizeSiteDisabledHost = host => typeof host === "string"
    ? host.trim().toLowerCase()
    : "";
  // Zapper activation and action state cannot wait behind background updates.
  // The app can change these without telling Safari (iOS), so frames share
  // only a read still in flight, never a settled answer.
  const inFlightOnly = () => false;
  const requestSiteDisabledState = host => readNativeRecently({
    action: "getSiteDisabledState",
    host: normalizeSiteDisabledHost(host)
  }, sendPriorityNativeMessage, inFlightOnly);
  const requestBlockingState = host => readNativeRecently({
    action: "getBlockingState",
    host: normalizeSiteDisabledHost(host)
  }, sendPriorityNativeMessage, inFlightOnly);
  // No Autoplay's scripts load only while it can block on some site, so with
  // it off no frame runs them or asks native for its state. Safari before
  // 16.4 cannot register scripts; there they are injected as frames start.
  const NO_AUTOPLAY_SCRIPT = {
    id: "wblock-no-autoplay",
    js: ["no-autoplay-gate.js", "no-autoplay.js"],
    matches: ["<all_urls>"],
    excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
    allFrames: true,
    runAt: "document_start"
  };
  const canRegisterNoAutoplay = !!(browser.scripting && browser.scripting.registerContentScripts);
  // Mirrors the controller's state sources: a cached enabled flag counts
  // before migration and whenever native cannot answer. null means unknown,
  // so the current setup is left as it is.
  const NO_AUTOPLAY_ENABLED_KEY = "wblock.noAutoplay.enabled.v1";
  const NO_AUTOPLAY_NATIVE_MIGRATED_KEY = "wblock.noAutoplay.nativeMigrated.v1";
  const isNoAutoplayActive = async (preloadedResponse = null, preloadedStorage = null) => {
    const stored = preloadedStorage || await browser.storage.local.get([NO_AUTOPLAY_ENABLED_KEY, NO_AUTOPLAY_NATIVE_MIGRATED_KEY]);
    const cachedEnabled = !!stored && stored[NO_AUTOPLAY_ENABLED_KEY] === true;
    if (cachedEnabled && stored[NO_AUTOPLAY_NATIVE_MIGRATED_KEY] !== true) return true;
    const response = preloadedResponse && typeof preloadedResponse.active === "boolean"
      ? preloadedResponse
      : await readNativeRecently({ action: "getNoAutoplayState" }).catch(() => null);
    if (response && typeof response.active === "boolean") return response.active;
    return cachedEnabled || null;
  };
  const injectNoAutoplay = target => browser.scripting.executeScript({
    target, files: NO_AUTOPLAY_SCRIPT.js, injectImmediately: true
  }).catch(() => {});
  const FEATURE_SYNC_REVALIDATE_INTERVAL_MS = 30000;
  let noAutoplaySync = Promise.resolve();
  let lastNoAutoplaySync = 0;
  // Without registration, the last state this background saw stands in; the
  // first one seen is not a change, or every wake would inject into all tabs.
  // A forced (popup) sync always backfills, since the popup may have woken it.
  let noAutoplayLoaded = null;
  const syncNoAutoplayScripts = (force = false, preloaded = null) => {
    if (!force && !preloaded && Date.now() - lastNoAutoplaySync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return noAutoplaySync;
    lastNoAutoplaySync = Date.now();
    noAutoplaySync = noAutoplaySync.then(async () => {
      const data = preloaded ? await preloaded : null;
      const active = await isNoAutoplayActive(data?.response ?? null, data?.storage ?? null);
      if (active === null) return;
      const ids = [NO_AUTOPLAY_SCRIPT.id];
      const installedScripts = canRegisterNoAutoplay
        ? await browser.scripting.getRegisteredContentScripts({ ids })
        : [];
      const loaded = canRegisterNoAutoplay
        ? installedScripts.length > 0
        : !force && (noAutoplayLoaded ?? active);
      const scriptCurrent = !canRegisterNoAutoplay || !active
        || (loaded && sameStringList(installedScripts[0]?.excludeMatches, NO_AUTOPLAY_SCRIPT.excludeMatches));
      noAutoplayLoaded = active;
      if (active === loaded && scriptCurrent) return;
      if (canRegisterNoAutoplay) {
        if (loaded) await browser.scripting.unregisterContentScripts({ ids });
        if (active) await browser.scripting.registerContentScripts([NO_AUTOPLAY_SCRIPT]);
      }
      if (!active || loaded) return;
      // Registration only reaches documents that start later. Not awaited, so
      // the popup's reply does not wait on every tab.
      browser.tabs.query({}).then(tabs => tabs.forEach(tab => {
        if (typeof tab.id === "number" && !isCloudflareChallengeURL(tab.url)) {
          injectNoAutoplay({ tabId: tab.id, allFrames: true });
        }
      }), () => {});
    }).catch(error => console.warn("[wBlock] No Autoplay setup failed:", error));
    return noAutoplaySync;
  };
  // Userscripts and Element Zapper rule-applier scripts load only while enabled
  // or while at least one site has zapper rules. Host-scoped zapper matching
  // keeps Safari from parsing zapper-content.js on sites with no zapper rules.
  const USERSCRIPTS_SCRIPT = {
    id: "wblock-userscripts",
    js: ["userscript-injector.js"],
    matches: ["<all_urls>"],
    excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
    allFrames: true,
    runAt: "document_start"
  };
  const ZAPPER_SCRIPT_ID = "wblock-zapper";
  const REDIRECT_GUARD_SCRIPT_ID = "wblock-redirect-guard";
  const REDIRECT_GUARD_DEFAULT_MATCHES = ["http://*/*", "https://*/*"];
  const REDIRECT_GUARD_DEFAULT_EXCLUDES = [
    "*://search.brave.com/go/*",
    "*://www.bing.com/ck/a*",
    "*://duckduckgo.com/l/*",
    "*://*.duckduckgo.com/l/*"
  ];
  const ZAPPER_HAS_RULES_CACHE_KEY = "wblock.zapperHasRules.v1";
  const ZAPPER_MAX_EXPLICIT_HOSTS = 128;
  const normalizeZapperScope = host => typeof host === "string"
    ? host.trim().toLowerCase().replace(/^\.+|\.+$/g, "")
    : "";
  const zapperMatchPatternForHost = host => {
    const scope = normalizeZapperScope(host);
    if (!scope) return null;
    if (scope === "localhost" || /^(?:\d{1,3}\.){3}\d{1,3}$/.test(scope)) {
      return `*://${scope}/*`;
    }
    if (/^[a-z0-9-]+(?:\.[a-z0-9-]+)*$/.test(scope)) {
      return `*://*.${scope}/*`;
    }
    return null;
  };
  const zapperMatchesForHosts = hosts => {
    const scopes = [...new Set((Array.isArray(hosts) ? hosts : []).map(normalizeZapperScope).filter(Boolean))].sort();
    if (scopes.length === 0) return [];
    if (scopes.length > ZAPPER_MAX_EXPLICIT_HOSTS) return ["<all_urls>"];
    const patterns = [];
    for (const scope of scopes) {
      const pattern = zapperMatchPatternForHost(scope);
      if (!pattern) return ["<all_urls>"];
      patterns.push(pattern);
    }
    return [...new Set(patterns)].sort();
  };
  const zapperHostMatchesUrl = (url, scopes) => {
    if (typeof url !== "string" || !Array.isArray(scopes) || scopes.length === 0) return false;
    let host;
    try {
      const parsed = new URL(url);
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
      host = normalizeZapperScope(parsed.hostname);
    } catch (_) {
      return false;
    }
    if (!host) return false;
    return scopes.some(scope => host === scope || host.endsWith(`.${scope}`));
  };
  const injectUserScripts = target => browser.scripting.executeScript({
    target, files: USERSCRIPTS_SCRIPT.js, injectImmediately: true
  }).catch(() => {});
  const injectZapperContent = target => browser.scripting.executeScript({
    target, files: ["zapper-content.js"], injectImmediately: true
  }).catch(() => {});
  const DYNAMIC_SCRIPTS_RETRY_INTERVAL_MS = 2000;
  let dynamicScriptsSync = Promise.resolve();
  let lastDynamicScriptsSync = 0;
  let dynamicScriptsSyncEpoch = 0;
  let lastSyncedDynamicScriptsSignature = null;
  let zapperAllUrlsFallbackKey = null;
  let userScriptsActiveState = null;
  let zapperActiveState = false;
  let zapperActiveHostsState = null;
  let zapperHasAnyHostState = null;
  let zapperPausedState = false;
  let sawPausedBlocking = false;
  let dynamicStateEpoch = -1;
  let lastPersistedZapperHasRules = null;
  const pendingZapperHosts = new Set();
  const scheduleDynamicScriptsRetry = () => {
    lastDynamicScriptsSync = Math.max(0, Date.now() - FEATURE_SYNC_REVALIDATE_INTERVAL_MS + DYNAMIC_SCRIPTS_RETRY_INTERVAL_MS);
  };
  const backfillDynamicTabs = (needUS, needZapper, allZapperTabs, hostScopes) => {
    if (!(needUS || needZapper) || !browser.tabs?.query || !browser.scripting?.executeScript) return;
    browser.tabs.query({}).then(tabs => tabs.forEach(tab => {
      if (typeof tab.id !== "number" || !/^https?:/i.test(tab.url || "") || isCloudflareChallengeURL(tab.url)) return;
      if (needUS) void injectUserScripts({ tabId: tab.id, allFrames: true });
      if (needZapper && (allZapperTabs || zapperHostMatchesUrl(tab.url, hostScopes))) {
        void injectZapperContent({ tabId: tab.id, allFrames: true });
      }
    }), () => {});
  };
  const syncDynamicContentScripts = (force = false, preloaded = null) => {
    if (!force && !preloaded && Date.now() - lastDynamicScriptsSync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return dynamicScriptsSync;
    lastDynamicScriptsSync = Date.now();
    const epoch = dynamicScriptsSyncEpoch;
    const mutationEpoch = dynamicMutationEpoch;
    dynamicScriptsSync = dynamicScriptsSync.then(async () => {
      const data = preloaded ? await preloaded : null;
      if (epoch !== dynamicScriptsSyncEpoch) return;
      const preloadedResponse = data?.response;
      const response = preloadedResponse
        && typeof preloadedResponse.userScriptsActive === "boolean"
        && typeof preloadedResponse.zapperActive === "boolean"
        ? preloadedResponse
        : await (force
          ? sendPriorityNativeMessage({ action: "getDynamicScriptsState" })
          : readNativeRecently({ action: "getDynamicScriptsState" })).catch(() => null);
      if (!response || typeof response.userScriptsActive !== "boolean" || typeof response.zapperActive !== "boolean") {
        scheduleDynamicScriptsRetry();
        return;
      }
      if (epoch !== dynamicScriptsSyncEpoch) return;
      const userScriptsActive = response.userScriptsActive;
      const redirectGuardOnlySelected = response.redirectGuardOnlySelected === true;
      const redirectGuardAllowedHosts = Array.isArray(response.redirectGuardAllowedHosts)
        ? response.redirectGuardAllowedHosts.map(normalizeZapperScope).filter(Boolean)
        : [];
      const redirectGuardExcludedHosts = Array.isArray(response.redirectGuardExcludedHosts)
        ? response.redirectGuardExcludedHosts.map(normalizeZapperScope).filter(Boolean)
        : [];
      const redirectGuardExcludedPatterns = [...new Set(
        redirectGuardExcludedHosts.map(zapperMatchPatternForHost).filter(Boolean)
      )].sort();
      const redirectGuardMatches = redirectGuardOnlySelected
        ? zapperMatchesForHosts(redirectGuardAllowedHosts)
        : REDIRECT_GUARD_DEFAULT_MATCHES;
      // Fall back to userscript-injector when an explicit allow/exclude list exceeds
      // Safari's safe match-pattern budget.
      const redirectGuardActive = response.redirectGuardActive === true
        && redirectGuardMatches.length > 0
        && redirectGuardExcludedHosts.length <= ZAPPER_MAX_EXPLICIT_HOSTS;
      const redirectGuardExcludeMatches = [
        ...CLOUDFLARE_CHALLENGE_EXCLUDES,
        ...REDIRECT_GUARD_DEFAULT_EXCLUDES,
        ...redirectGuardExcludedPatterns
      ];
      const nativeHosts = Array.isArray(response.zapperHosts)
        ? response.zapperHosts.map(normalizeZapperScope).filter(Boolean)
        : [];
      const combinedHosts = [...new Set([...nativeHosts, ...pendingZapperHosts])].sort();
      const zapperActive = combinedHosts.length > 0 || response.zapperActive === true;
      const zapperMatches = zapperActive
        ? (combinedHosts.length > 0 ? zapperMatchesForHosts(combinedHosts) : ["<all_urls>"])
        : [];
      const requestedZapperMatchesKey = JSON.stringify(zapperMatches);
      let effectiveZapperMatches = zapperActive && zapperAllUrlsFallbackKey === requestedZapperMatchesKey
        ? ["<all_urls>"]
        : zapperMatches;
      const hasAnyHostState = typeof response.hasAnyZapperHostState === "boolean"
        ? response.hasAnyZapperHostState
        : zapperActive;
      const zapperPaused = response.zapperPaused === true;
      userScriptsActiveState = userScriptsActive;
      zapperActiveState = zapperActive;
      zapperActiveHostsState = combinedHosts;
      zapperHasAnyHostState = hasAnyHostState;
      zapperPausedState = zapperPaused;
      if (zapperPaused) sawPausedBlocking = true;
      if (mutationEpoch === dynamicMutationEpoch) {
        dynamicStateEpoch = mutationEpoch;
      }
      if (lastPersistedZapperHasRules === null) {
        if (typeof data?.storedZapperHasRules === "boolean") {
          lastPersistedZapperHasRules = data.storedZapperHasRules;
        } else if (browser.storage?.local?.get) {
          const storedZapper = await browser.storage.local.get(ZAPPER_HAS_RULES_CACHE_KEY).catch(() => null);
          if (storedZapper && typeof storedZapper[ZAPPER_HAS_RULES_CACHE_KEY] === "boolean") {
            lastPersistedZapperHasRules = storedZapper[ZAPPER_HAS_RULES_CACHE_KEY];
          }
        }
      }
      const filtersPaused = response.filtersPaused === true;
      const warmFilterStateKey = typeof response.warmFilterStateKey === "string"
        ? response.warmFilterStateKey
        : null;
      if (lastPersistedUserScriptsActive === null && typeof data?.storedUserScriptsActive === "boolean") {
        lastPersistedUserScriptsActive = data.storedUserScriptsActive;
      }
      if (lastPersistedWarmFilterStateKey === null && typeof data?.storedWarmFilterStateKey === "string") {
        lastPersistedWarmFilterStateKey = data.storedWarmFilterStateKey;
      }
      const previousUserScriptsActive = lastPersistedUserScriptsActive === true;
      const previousWarmFilterStateKey = lastPersistedWarmFilterStateKey ?? "";
      const warmFilterStateChanged = warmFilterStateKey !== null
        && previousWarmFilterStateKey !== warmFilterStateKey;
      if (filtersPaused || warmFilterStateChanged) {
        configurationGeneration += 1;
        cache.clear();
        forgetRecentNativeState();
        void clearPersistedConfigCache();
        void clearWarmScriptlets();
        void clearWarmProcedural();
      }
      const stateUpdates = {};
      if (lastPersistedZapperHasRules !== zapperActive) {
        lastPersistedZapperHasRules = zapperActive;
        stateUpdates[ZAPPER_HAS_RULES_CACHE_KEY] = zapperActive;
      }
      if (previousUserScriptsActive !== userScriptsActive) {
        lastPersistedUserScriptsActive = userScriptsActive;
        stateUpdates[USERSCRIPTS_ACTIVE_CACHE_KEY] = userScriptsActive;
      } else if (lastPersistedUserScriptsActive === null) {
        lastPersistedUserScriptsActive = false;
      }
      if (warmFilterStateKey !== null && previousWarmFilterStateKey !== warmFilterStateKey) {
        lastPersistedWarmFilterStateKey = warmFilterStateKey;
        stateUpdates[WARM_FILTER_STATE_CACHE_KEY] = warmFilterStateKey;
      } else if (warmFilterStateKey !== null && lastPersistedWarmFilterStateKey === null) {
        lastPersistedWarmFilterStateKey = warmFilterStateKey;
      }
      if (Object.keys(stateUpdates).length > 0 && browser.storage?.local?.set) {
        await browser.storage.local.set(stateUpdates).catch(() => {
          if (Object.hasOwn(stateUpdates, ZAPPER_HAS_RULES_CACHE_KEY)) lastPersistedZapperHasRules = null;
          if (Object.hasOwn(stateUpdates, USERSCRIPTS_ACTIVE_CACHE_KEY)) lastPersistedUserScriptsActive = null;
          if (Object.hasOwn(stateUpdates, WARM_FILTER_STATE_CACHE_KEY)) lastPersistedWarmFilterStateKey = null;
        });
      }
      const initialSignature = JSON.stringify({
        userScriptsActive,
        redirectGuardActive,
        redirectGuardMatches,
        redirectGuardExcludeMatches,
        zapperActive,
        zapperMatches: effectiveZapperMatches
      });
      if (!force && lastSyncedDynamicScriptsSignature === initialSignature) return;
      if (canRegisterNoAutoplay) {
        const ids = [USERSCRIPTS_SCRIPT.id, REDIRECT_GUARD_SCRIPT_ID, ZAPPER_SCRIPT_ID];
        const installedScripts = await browser.scripting.getRegisteredContentScripts({ ids }).catch(() => []);
        const byId = new Map((installedScripts || []).filter(s => s && typeof s.id === "string").map(s => [s.id, s]));
        const existingUS = byId.get(USERSCRIPTS_SCRIPT.id);
        const usCurrent = userScriptsActive
          ? (!!existingUS
            && sameStringList(existingUS.js, USERSCRIPTS_SCRIPT.js)
            && sameStringList(existingUS.matches, USERSCRIPTS_SCRIPT.matches)
            && sameStringList(existingUS.excludeMatches, USERSCRIPTS_SCRIPT.excludeMatches))
          : !existingUS;
        if (!usCurrent) {
          await browser.scripting.unregisterContentScripts({ ids: [USERSCRIPTS_SCRIPT.id] }).catch(() => {});
          if (userScriptsActive) {
            try {
              await browser.scripting.registerContentScripts([USERSCRIPTS_SCRIPT]);
            } catch (error) {
              console.warn("[wBlock] Userscript content script registration failed:", error);
            }
          }
        }
        const existingRG = byId.get(REDIRECT_GUARD_SCRIPT_ID);
        const rgCurrent = redirectGuardActive
          ? (!!existingRG
            && sameStringList(existingRG.js, ["redirect-guard.js"])
            && sameStringList(existingRG.matches, redirectGuardMatches)
            && sameStringList(existingRG.excludeMatches, redirectGuardExcludeMatches)
            && existingRG.world === "MAIN"
            && existingRG.allFrames === false
            && existingRG.runAt === "document_start")
          : !existingRG;
        if (!rgCurrent) {
          if (existingRG) await browser.scripting.unregisterContentScripts({ ids: [REDIRECT_GUARD_SCRIPT_ID] }).catch(() => {});
          if (redirectGuardActive) {
            await browser.scripting.registerContentScripts([{
              id: REDIRECT_GUARD_SCRIPT_ID,
              js: ["redirect-guard.js"],
              matches: redirectGuardMatches,
              excludeMatches: redirectGuardExcludeMatches,
              allFrames: false,
              runAt: "document_start",
              world: "MAIN"
            }]).catch(err => console.warn("[wBlock] Redirect guard registration failed:", err));
          }
        }
        const existingZapper = byId.get(ZAPPER_SCRIPT_ID);
        const zapperCurrent = zapperActive
          ? (!!existingZapper
            && sameStringList(existingZapper.js, ["zapper-content.js"])
            && sameStringList(existingZapper.matches, effectiveZapperMatches)
            && sameStringList(existingZapper.excludeMatches, CLOUDFLARE_CHALLENGE_EXCLUDES))
          : !existingZapper;
        if (!zapperCurrent) {
          if (existingZapper) await browser.scripting.unregisterContentScripts({ ids: [ZAPPER_SCRIPT_ID] }).catch(() => {});
          if (zapperActive) {
            const spec = {
              id: ZAPPER_SCRIPT_ID,
              js: ["zapper-content.js"],
              matches: effectiveZapperMatches,
              excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
              allFrames: true,
              runAt: "document_start"
            };
            try {
              await browser.scripting.registerContentScripts([spec]);
              if (effectiveZapperMatches === zapperMatches) zapperAllUrlsFallbackKey = null;
            } catch (_) {
              await browser.scripting.registerContentScripts([{ ...spec, matches: ["<all_urls>"] }]);
              effectiveZapperMatches = ["<all_urls>"];
              zapperAllUrlsFallbackKey = requestedZapperMatchesKey;
            }
          } else {
            zapperAllUrlsFallbackKey = null;
          }
        }
        const prevSignature = lastSyncedDynamicScriptsSignature;
        const finalSignature = JSON.stringify({
          userScriptsActive,
          redirectGuardActive,
          redirectGuardMatches,
          redirectGuardExcludeMatches,
          zapperActive,
          zapperMatches: effectiveZapperMatches
        });
        if (epoch === dynamicScriptsSyncEpoch) {
          lastSyncedDynamicScriptsSignature = finalSignature;
        }
        const needUSBackfill = userScriptsActive && !existingUS;
        const existingZapperMatches = existingZapper && Array.isArray(existingZapper.matches) ? existingZapper.matches : [];
        const addedZapperMatches = zapperActive
          ? effectiveZapperMatches.filter(m => !existingZapperMatches.includes(m))
          : [];
        const needZapperBackfill = zapperActive && (!existingZapper || addedZapperMatches.length > 0);
        if (needUSBackfill || needZapperBackfill) {
          const allZapperTabs = effectiveZapperMatches.includes("<all_urls>");
          const prevMatches = prevSignature ? (JSON.parse(prevSignature).zapperMatches || []) : [];
          const newlyAllZapper = allZapperTabs && !prevMatches.includes("<all_urls>");
          const addedHostScopes = combinedHosts.filter(h => addedZapperMatches.includes(zapperMatchPatternForHost(h)));
          backfillDynamicTabs(needUSBackfill, needZapperBackfill, newlyAllZapper || (allZapperTabs && !existingZapper), addedHostScopes);
        }
        return;
      }
      const prev = lastSyncedDynamicScriptsSignature ? JSON.parse(lastSyncedDynamicScriptsSignature) : null;
      if (epoch === dynamicScriptsSyncEpoch) {
        lastSyncedDynamicScriptsSignature = initialSignature;
      }
      const needUSBackfill = userScriptsActive && (force || (prev !== null && !prev.userScriptsActive));
      const prevMatches = prev && Array.isArray(prev.zapperMatches) ? prev.zapperMatches : [];
      const addedZapperMatches = zapperActive ? effectiveZapperMatches.filter(m => !prevMatches.includes(m)) : [];
      const needZapperBackfill = zapperActive && (force || (prev !== null && addedZapperMatches.length > 0));
      if (needUSBackfill || needZapperBackfill) {
        const allZapperTabs = effectiveZapperMatches.includes("<all_urls>");
        const backfillScopes = force
          ? combinedHosts
          : combinedHosts.filter(h => addedZapperMatches.includes(zapperMatchPatternForHost(h)));
        backfillDynamicTabs(needUSBackfill, needZapperBackfill, allZapperTabs, backfillScopes);
      }
    }).catch(error => {
      scheduleDynamicScriptsRetry();
      console.warn("[wBlock] Dynamic content scripts setup failed:", error);
    });
    return dynamicScriptsSync;
  };
  // Global Privacy Control is sent only while its app setting is on: a
  // Sec-GPC header rule, then a page-world script for
  // navigator.globalPrivacyControl, so the property never claims a header
  // Safari is not sending. WebKit skips main-frame requests when a rule lists
  // no resource types, and ignores the whole rule when "object" is listed.
  // Priority 1 belongs to the blocked-request count's allow and block rules.
  const GPC_RULE = {
    id: 1700000,
    priority: 2,
    action: { type: "modifyHeaders", requestHeaders: [{ header: "Sec-GPC", operation: "set", value: "1" }] },
    condition: {
      excludedRequestDomains: ["challenges.cloudflare.com"],
      excludedDomains: ["challenges.cloudflare.com"],
      resourceTypes: ["main_frame", "sub_frame", "stylesheet", "script", "image", "font", "xmlhttprequest", "ping", "media", "websocket", "other"]
    }
  };
  const GPC_SCRIPT = {
    id: "wblock-gpc",
    js: ["gpc.js"],
    matches: ["<all_urls>"],
    excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
    allFrames: true,
    runAt: "document_start",
    world: "MAIN"
  };
  let gpcSync = Promise.resolve();
  let lastGPCSync = 0;
  let lastSyncedGPCEnabled = null;
  // Prevents an in-flight startup sync from caching state over an onInstalled/onStartup reset.
  let gpcSyncEpoch = 0;
  // Query only the target rule on modern Safari instead of dumping the full ruleset;
  // older runtimes throw on the filter object and fall back to fetching all rules.
  const getDynamicRuleById = async (dnr, id) => {
    let rules;
    try {
      rules = await dnr.getDynamicRules({ ruleIds: [id] });
    } catch {
      rules = await dnr.getDynamicRules();
    }
    return Array.isArray(rules) ? rules.find(rule => rule && rule.id === id) : undefined;
  };
  const syncGlobalPrivacyControl = (preloaded = null) => {
    const dnr = browser.declarativeNetRequest;
    if (!canRegisterNoAutoplay || !dnr || typeof dnr.getDynamicRules !== "function") return gpcSync;
    if (!preloaded && Date.now() - lastGPCSync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return gpcSync;
    lastGPCSync = Date.now();
    const epoch = gpcSyncEpoch;
    gpcSync = gpcSync.then(async () => {
      const preloadedResponse = preloaded ? await preloaded : null;
      if (epoch !== gpcSyncEpoch) return;
      const response = preloadedResponse && typeof preloadedResponse.enabled === "boolean"
        ? preloadedResponse
        : await readNativeRecently({ action: "getGlobalPrivacyControlState" }).catch(() => null);
      if (!response || typeof response.enabled !== "boolean") return;
      if (epoch !== gpcSyncEpoch) return;
      if (lastSyncedGPCEnabled === response.enabled) return;
      lastSyncedGPCEnabled = null;
      const ids = [GPC_SCRIPT.id];
      const installedRule = await getDynamicRuleById(dnr, GPC_RULE.id);
      const ruleInstalled = !!installedRule;
      const installedScripts = await browser.scripting.getRegisteredContentScripts({ ids });
      const scriptLoaded = installedScripts.length > 0;
      if (!response.enabled) {
        if (scriptLoaded) await browser.scripting.unregisterContentScripts({ ids });
        if (ruleInstalled) await dnr.updateDynamicRules({ removeRuleIds: [GPC_RULE.id] });
        if (epoch === gpcSyncEpoch) lastSyncedGPCEnabled = false;
        return;
      }
      // Builds before the blocked-request count installed it at priority 1, and
      // builds before #1167 had no Cloudflare challenge exclusions.
      const ruleCurrent = ruleInstalled
        && installedRule.priority === GPC_RULE.priority
        && sameStringList(installedRule.condition?.excludedRequestDomains, GPC_RULE.condition.excludedRequestDomains)
        && sameStringList(installedRule.condition?.excludedDomains, GPC_RULE.condition.excludedDomains);
      if (!ruleCurrent) {
        await dnr.updateDynamicRules({ removeRuleIds: ruleInstalled ? [GPC_RULE.id] : [], addRules: [GPC_RULE] });
      }
      const scriptCurrent = scriptLoaded
        && sameStringList(installedScripts[0]?.excludeMatches, GPC_SCRIPT.excludeMatches);
      if (!scriptCurrent) {
        if (scriptLoaded) await browser.scripting.unregisterContentScripts({ ids });
        await browser.scripting.registerContentScripts([GPC_SCRIPT]);
      }
      if (epoch === gpcSyncEpoch) lastSyncedGPCEnabled = true;
    }).catch(error => {
      lastSyncedGPCEnabled = null;
      console.warn("[wBlock] Global Privacy Control setup failed:", error);
    });
    return gpcSync;
  };
  const POPUP_ALLOWED_ACTIONS = new Set([
    "logExtensionDiagnostic", "syncZapperRules", "getZapperRules",
    "getPopupState", "getBlockingPausedState", "getResumeRequestStatus", "resumeBlocking", "openApp",
    "getSiteDisabledState", "setSiteDisabledState", "setSiteZapperDisabled",
    "getSiteFilterDisabledState", "setSiteFilterDisabledState", "setUserScriptsSiteDisabled", "setAllSiteComponentsDisabled",
    "getSiteFilterLists", "setSiteFilterCategoryState", "setSiteFilterListState",
    "getSiteCosmeticFilteringState", "setSiteCosmeticFilteringState",
    "getPageUserScripts", "setUserScriptSiteDisabledState", "getNoAutoplayState",
    "setNoAutoplaySiteAllowed", "setNoAutoplayEnabled"
  ]);
  const FRAME_ACTIONS = new Set([
    "getUserScripts", "validateUserScriptExecutions", "getUserScriptContentChunk",
    "getUserScriptResourceChunk", "setUserScriptStorageValue", "deleteUserScriptStorageValue"
  ]);
  const POPUP_BLOCKER_ALLOWED_OPTIONS_URLS = new Set([
    "https://popupblocker.adguard.com/release/v1/options.html",
    "https://popupblocker.adguard.com/beta/v1/options.html",
    "https://popupblocker.adguard.com/options.html"
  ]);
  const POPUP_BASE_URL = browser.runtime && typeof browser.runtime.getURL === "function"
    ? browser.runtime.getURL("pages/popup/popup.html")
    : "";
  let lastFilterSubscriptionOpenAt = 0;
  // Runs in the page world. YouTube can reuse the same player across videos.
  function applyYouTubeQuality(height) {
    if (!/(^|\.)youtube\.com$/.test(location.hostname)) return;
    const player = document.querySelector('#movie_player, #player .html5-video-player');
    if (!player?.setPlaybackQualityRange || player.classList.contains('ad-showing')) return;
    const id = player.getVideoData?.()?.video_id;
    if (!id || player.wBlockQualityVideo === id) return;
    const levels = player.getAvailableQualityLevels?.();
    const names = { 2160: 'hd2160', 1440: 'hd1440', 1080: 'hd1080', 720: 'hd720',
      480: 'large', 360: 'medium', 240: 'small', 144: 'tiny' };
    const available = Object.keys(names).filter(h => levels?.includes(names[h]));
    const best = available.filter(h => Number(h) <= height).pop() || available[0];
    if (!best) return;
    const quality = names[best];
    player.setPlaybackQualityRange(quality, quality);
    player.wBlockQualityVideo = id;
  }

  const handleMessages = async (request, sender) => {
    // Cast the incoming request to `Message`.
    let message = request;
    if (message && message.action === "wblock:popup:nativeMessage") {
      const nativeRequest = message.message;
      // A content script must not gain the popup's native mutation privileges.
      // Safari 17 sends popup messages as { origin: "null" } with no URL (#896).
      const isPopupSender = sender && !sender.tab && (sender.url === POPUP_BASE_URL
          || (typeof sender.url === "string" && sender.url.startsWith(`${POPUP_BASE_URL}?`))
          || (sender.url === undefined && sender.origin === "null" && sender.frameId === undefined));
      if (!isPopupSender) {
        // Echo the sender's shape so a popup error screenshot shows what Safari sent.
        const shape = sender ? { tab: Boolean(sender.tab), url: sender.url, origin: sender.origin, frameId: sender.frameId } : null;
        return { ok: false, error: `Invalid popup sender ${JSON.stringify(shape)}` };
      }
      if (!nativeRequest || !POPUP_ALLOWED_ACTIONS.has(nativeRequest.action)) {
        return { ok: false, error: "Invalid popup native request" };
      }
      try {
        // User actions must not wait behind queued filter or userscript updates.
        const response = await sendPriorityNativeMessage(nativeRequest);
        if (/^setNoAutoplay/.test(nativeRequest.action) || nativeRequest.action === "setAllSiteComponentsDisabled") await syncNoAutoplayScripts(true);
        if (nativeRequest.action === "setSiteDisabledState"
          || nativeRequest.action === "setSiteFilterDisabledState"
          || nativeRequest.action === "setAllSiteComponentsDisabled") {
          await clearWarmScriptlets();
          await clearWarmProcedural();
        }
        if (nativeRequest.action === "setSiteCosmeticFilteringState") {
          configurationGeneration += 1;
          cache.clear();
          dynamicMutationEpoch += 1;
          forgetRecentNativeState();
          pendingConfigurationRequests.clear();
          await clearPersistedConfigCache();
          await clearWarmProcedural();
        }
        if (nativeRequest.action === "syncZapperRules" && response && response.ok !== false && nativeRequest.hostname) {
          const scope = normalizeZapperScope(nativeRequest.hostname);
          if (scope) pendingZapperHosts.delete(scope);
        }
        const pauseReply = nativeRequest.action === "getPopupState" ? response?.pauseState : response;
        if (nativeRequest.action === "pauseBlocking"
          || nativeRequest.action === "resumeBlocking"
          || pauseReply?.paused === true
          || pauseReply?.userScriptsPaused === true
          || pauseReply?.elementZapperPaused === true) {
          sawPausedBlocking = true;
        }
        const resumeCompleted = sawPausedBlocking
          && (nativeRequest.action === "getResumeRequestStatus"
            || nativeRequest.action === "getBlockingPausedState"
            || nativeRequest.action === "getPopupState")
          && pauseReply && pauseReply.paused === false;
        if (resumeCompleted) {
          sawPausedBlocking = false;
        }
        if (nativeRequest.action === "getPopupState") {
          void scheduleInstallRemoveParamDNRRules(true);
        }
        if (resumeCompleted || ["syncZapperRules", "setSiteZapperDisabled", "pauseBlocking",
          "resumeBlocking", "setAllSiteComponentsDisabled", "setSiteDisabledState",
          "setUserScriptsSiteDisabled", "setUserScriptSiteDisabledState"].includes(nativeRequest.action)) {
          await syncDynamicContentScripts(true);
        }
        return { ok: true, response };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && FRAME_ACTIONS.has(message.action)) {
      // Content code never chooses its origin or top-frame status. This does
      // not authenticate individual installed scripts within the content world.
      if (!sender || !Number.isSafeInteger(sender.frameId) || sender.frameId < 0
          || typeof sender.url !== "string" || !/^https?:\/\//.test(sender.url)) {
        return {ok:false, error:"Userscript request requires a verified frame"};
      }
      message = {...message, url:sender.url, pageURL:sender.url, isTopFrame:sender.frameId === 0};
    }
    if (message?.action === 'wblock:youtubeQuality') {
      if (sender?.frameId !== 0 || !sender.tab || !sender.url) return;
      const { hostname, protocol } = new URL(sender.url);
      if (protocol !== 'https:' || !/(^|\.)youtube\.com$/.test(hostname)) return;
      const prefs = await browser.storage.local.get(['youtubeWifi', 'youtubeMobile']);
      if (!prefs.youtubeWifi && !prefs.youtubeMobile) return;
      const network = await sendPriorityNativeMessage({ action: 'getYouTubeNetwork', host: hostname });
      if (typeof network?.expensive !== 'boolean') return;
      const height = network.expensive ? prefs.youtubeMobile : prefs.youtubeWifi;
      if (height) await browser.scripting.executeScript({
        target: { tabId: sender.tab.id, frameIds: [0] }, world: 'MAIN',
        func: applyYouTubeQuality, args: [height]
      });
      return;
    }
    if (message && message.action === "wblock:noAutoplay:injectGate") {
      // Page-world fallback for the No Autoplay gate when the page's CSP
      // blocks inline scripts. Inject the bundled function directly so a
      // strict CSP cannot block an eval inside the injected callback.
      const tabId = sender && sender.tab ? sender.tab.id : undefined;
      if (typeof tabId !== "number" || !browser.scripting || typeof globalThis.__wblockNoAutoplayGate !== "function"
        || typeof message.token !== "string" || isCloudflareChallengeURL(sender && sender.url)) {
        return { ok: false };
      }
      try {
        await browser.scripting.executeScript({
          target: { tabId, frameIds: [sender.frameId ?? 0] },
          func: globalThis.__wblockNoAutoplayGate,
          args: [message.token],
          world: "MAIN",
          injectImmediately: true
        });
        return { ok: true };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && (message.action === "wblock:filterUpdate:start" || message.action === "wblock:filterUpdate:getStatus")) {
      const action = message.action === "wblock:filterUpdate:start" ? "startFilterUpdate" : "getFilterUpdateStatus";
      try {
        return await sendPriorityNativeMessage({ action });
      } catch (error) {
        return {
          ok: false,
          state: "failed",
          error: String(error && error.message ? error.message : error)
        };
      }
    }
    if (message && message.action === "wblock:clearCache") {
      configurationGeneration += 1;
      cache.clear();
      dynamicMutationEpoch += 1;
      forgetRecentNativeState();
      engineTimestamp = 0;
      pendingConfigurationRequests.clear();
      await Promise.all([
        clearPersistedConfigCache(),
        clearDocumentStartSessionCache(),
        clearWarmScriptlets(),
        clearWarmProcedural()
      ]);
      await syncDynamicContentScripts(true);
      await scheduleInstallRemoveParamDNRRules(true);
      await refreshActionStateForActiveTabs();
      return {
        ok: true
      };
    }
    if (message && message.action === "wblock:installRemoveParamDNRRules") {
      await scheduleInstallRemoveParamDNRRules(message.force === true);
      return {
        ok: true
      };
    }
    if (message && message.action === "wblock:getCleanURL") {
      const url = typeof message.url === "string" ? message.url : "";
      if (!url.includes("?") || isCloudflareChallengeURL(url)) return { ok: true, cleanUrl: url };
      const response = await sendPriorityNativeMessage({ action: "getCleanPageURL", url });
      const cleanUrl = response && typeof response.cleanUrl === "string" ? response.cleanUrl : url;
      return {
        ok: true,
        cleanUrl
      };
    }
    // Per-site disable check used by the content script to skip advanced
    // rules and removeparam rewrites on whitelisted sites (issue #445).
    if (message && message.action === "wblock:getSiteDisabledState") {
      const host = normalizeSiteDisabledHost(message.host);
      if (!host) {
        return { ok: false, disabled: false, error: "Missing host" };
      }
      try {
        const response = await requestSiteDisabledState(host);
        return {
          ok: true,
          disabled: !!(response && response.disabled)
        };
      } catch (error) {
        console.warn("[wBlock] Failed to resolve site disabled state for", host, error);
        return {
          ok: false,
          disabled: false,
          error: String(error && error.message ? error.message : error)
        };
      }
    }
    if (message && message.action === "wblock:noAutoplay:getState") {
      const host = normalizeSiteDisabledHost(message.host);
      if (!host) {
        return { ok: false, error: "Missing host" };
      }
      try {
        const response = await readNativeRecently({ action: "getNoAutoplayState", host });
        if (!response || typeof response.enabled !== "boolean" || typeof response.siteAllowed !== "boolean") {
          throw new Error("Invalid No Autoplay state from native host");
        }
        return { ok: true, enabled: response.enabled, siteAllowed: response.siteAllowed };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && message.action === "wblock:zapper:syncRules") {
      const hostname = typeof message.hostname === "string" ? message.hostname : "";
      const rules = Array.isArray(message.rules) ? message.rules : [];
      // A delta merges into the stored list; a full list from an older page replaces it.
      const added = Array.isArray(message.added) ? message.added : undefined;
      const removed = Array.isArray(message.removed) ? message.removed : undefined;
      if (!hostname) {
        return { ok: false, error: "Missing hostname", rules: [] };
      }
      const scope = normalizeZapperScope(hostname);
      try {
        const response = await sendQueuedNativeMessage({
          action: "syncZapperRules",
          hostname,
          rules,
          added,
          removed
        });
        if (response && response.ok !== false) {
          if (scope) pendingZapperHosts.delete(scope);
        } else if (scope && (rules.length > 0 || (added && added.length > 0))) {
          pendingZapperHosts.add(scope);
        }
        await syncDynamicContentScripts(true);
        return response || { ok: false, rules: [] };
      } catch (error) {
        if (scope && (rules.length > 0 || (added && added.length > 0))) {
          pendingZapperHosts.add(scope);
        }
        await syncDynamicContentScripts(true);
        const errorMessage = String(error && error.message ? error.message : error);
        console.error(`[wBlock] Failed to sync zapper rules via background bridge: ${errorMessage}`, error);
        return { ok: false, error: errorMessage, rules: [] };
      }
    }
    if (message && message.action === "wblock:zapper:getRules") {
      const hostname = typeof message.hostname === "string" ? message.hostname : "";
      if (!hostname) {
        return { ok: false, error: "Missing hostname", rules: [] };
      }
      try {
        const response = await readNativeRecently({
          action: "getZapperRules",
          hostname
        }, sendQueuedNativeMessage);
        return response || { ok: false, rules: [] };
      } catch (error) {
        const errorMessage = String(error && error.message ? error.message : error);
        console.error(`[wBlock] Failed to fetch zapper rules via background bridge: ${errorMessage}`, error);
        return { ok: false, error: errorMessage, rules: [] };
      }
    }
    if (message && message.action === "wblock:zapper:setDisabled") {
      const hostname = typeof message.hostname === "string" ? message.hostname : "";
      if (!hostname) return { ok: false, error: "Missing hostname" };
      try {
        const response = await sendQueuedNativeMessage({
          action: "setSiteZapperDisabled",
          hostname,
          disabled: message.disabled === true
        });
        await syncDynamicContentScripts(true);
        return response || { ok: false, error: "Empty response from native host" };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && message.action === "wblock:zapper:broadcastReload") {
      const tabId = sender && sender.tab ? sender.tab.id : undefined;
      if (typeof tabId !== "number" || !browser.tabs || typeof browser.tabs.sendMessage !== "function") {
        return { ok: false, error: "Missing tab" };
      }
      try {
        await browser.tabs.sendMessage(tabId, { type: "wblock:zapper:reloadRules" });
        return { ok: true };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && message.action === "getUserScripts") {
      const epoch = nativeStateEpoch;
      const userScriptRequest = {
        action: "getUserScripts",
        url: message.url,
        isTopFrame: message.isTopFrame,
        includeContent: message.includeContent === true,
        maxInlineContentBytes: message.maxInlineContentBytes || 0
      };

      try {
        // Only "no scripts here" is shared: script payloads carry revisions and
        // GM storage that must stay current.
        const response = await readNativeRecently(userScriptRequest, sendUserScriptRequest, answer => Array.isArray(answer.userScripts) && answer.userScripts.length === 0);
        // Native matching is authoritative. Only reuse its negative subframe
        // result for this URL, within the existing invalidated freshness window.
        if (epoch === nativeStateEpoch && !response?.error && response?.emptySubframes === true) {
          readNativeRecently({ ...userScriptRequest, isTopFrame: false },
            () => Promise.resolve({ userScripts: [] }));
        }
        const scripts = response && response.userScripts ? response.userScripts : [];
        if (response && response.error) {
          return { userScripts: scripts, error: response.error };
        }
        return { userScripts: scripts };
      } catch (error) {
        const errorMessage = String(error && error.message ? error.message : error);
        console.error(`[wBlock] Failed to get userscripts: ${errorMessage}`, error);
        return { userScripts: [], error: errorMessage };
      }
    }
    if (message && message.action === "wblock:openFilterSubscription") {
      const tabId = sender && sender.tab ? sender.tab.id : undefined;
      if (typeof tabId !== "number"
          || !Number.isSafeInteger(sender.frameId) || sender.frameId < 0
          || typeof sender.url !== "string" || !/^https?:\/\//i.test(sender.url)) {
        return { ok: false, error: "Filter subscription requires a verified web frame" };
      }
      const now = Date.now();
      if (now - lastFilterSubscriptionOpenAt < 1000) {
        return { ok: false, error: "Rate limited" };
      }
      const rawLocation = typeof message.location === "string" ? message.location.trim() : "";
      let parsedLocation;
      try {
        parsedLocation = new URL(rawLocation);
      } catch (_) {
        return { ok: false, error: "Invalid subscription URL" };
      }
      if ((parsedLocation.protocol !== "https:" && parsedLocation.protocol !== "http:")
          || !parsedLocation.hostname
          || parsedLocation.hostname.toLowerCase() === "subscribe.adblockplus.org"
          || /\.(?:user\.js|m?js|cjs)$/i.test(parsedLocation.pathname)) {
        return { ok: false, error: "Disallowed subscription URL" };
      }
      const cleanTitle = typeof message.title === "string"
        ? message.title.replace(/[\r\n]+/g, " ").trim().slice(0, 200)
        : "";
      lastFilterSubscriptionOpenAt = now;
      const nativeMessage = {
        action: "openApp",
        destination: "subscribe",
        location: parsedLocation.href
      };
      if (cleanTitle) nativeMessage.title = cleanTitle;
      const nativeResponse = await sendPriorityNativeMessage(nativeMessage).catch(() => null);
      if (nativeResponse && nativeResponse.ok === true) {
        return { ok: true, openedBy: "native" };
      }
      const params = new URLSearchParams();
      params.set("location", parsedLocation.href);
      if (cleanTitle) params.set("title", cleanTitle);
      const appURL = `wblockapp://subscribe?${params.toString()}`;
      try {
        if (browser.tabs && typeof browser.tabs.update === "function") {
          await browser.tabs.update(tabId, { url: appURL });
          return { ok: true, openedBy: "tab" };
        }
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
      return { ok: false, error: "Unable to open wBlock" };
    }
    if (message && message.action === "wblock:popupBlocker:openOptions") {
      const url = typeof message.url === "string" ? message.url : "";
      if (!POPUP_BLOCKER_ALLOWED_OPTIONS_URLS.has(url)) {
        return { ok: false, error: "Disallowed options URL" };
      }
      try {
        if (browser.tabs && typeof browser.tabs.query === "function") {
          const existingTabs = await browser.tabs.query({ url });
          if (Array.isArray(existingTabs) && existingTabs.length > 0 && existingTabs[0].id != null) {
            await browser.tabs.update(existingTabs[0].id, { active: true });
            if (existingTabs[0].windowId != null && browser.windows && typeof browser.windows.update === "function") {
              await browser.windows.update(existingTabs[0].windowId, { focused: true }).catch(() => {});
            }
            return { ok: true, reused: true };
          }
        }
        await browser.tabs.create({ url, active: true });
        return { ok: true, reused: false };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && (message.action === "setUserScriptStorageValue" || message.action === "deleteUserScriptStorageValue")) {
      const storageRequest = {
        action: message.action,
        requestId: "userscript-storage-" + Date.now(),
        scriptId: message.scriptId,
        pageURL: message.pageURL,
        isTopFrame: message.isTopFrame,
        key: message.key
      };
      if (typeof message.rawValue === "string") {
        storageRequest.rawValue = message.rawValue;
      }

      try {
        const response = await sendQueuedNativeMessage(storageRequest);
        if (!response || typeof response.ok !== "boolean") {
          return { ok: false, error: "Empty response from native host" };
        }
        return response;
      } catch (error) {
        const errorMessage = String(error && error.message ? error.message : error);
        console.error(`[wBlock] Failed to update userscript storage: ${errorMessage}`, error);
        return { ok: false, error: errorMessage };
      }
    }
    if (message && message.action === "wblock:menu:updateFrameCommands") {
      const tabId = sender.tab?.id ?? 0;
      const frameId = sender.frameId ?? 0;
      setFrameMenuCommands(tabId, frameId, message.commands);
      return { ok: true };
    }
    if (message && message.action === "wblock:menu:getCommands") {
      const tabId = typeof message.tabId === "number" ? message.tabId : (sender.tab?.id ?? 0);
      const liveCommands = await queryLiveTabMenuCommands(tabId);
      return { ok: true, commands: Array.isArray(liveCommands) ? liveCommands : getTabMenuCommands(tabId) };
    }
    if (message && message.action === "wblock:menu:invokeCommand") {
      const tabId = typeof message.tabId === "number" ? message.tabId : (sender.tab?.id ?? 0);
      const frameId = typeof message.frameId === "number" ? message.frameId : 0;
      if (!tabId) {
        return { ok: false, error: "Missing tab" };
      }
      try {
        const response = await browser.tabs.sendMessage(tabId, {
          type: "wblock:menu:invokeCommand",
          bridgeId: message.bridgeId,
          commandId: message.commandId
        }, {
          frameId
        });
        return response || { ok: false, error: "Empty response from content script" };
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && message.action === "gmXmlhttpRequest") {
      try {
        const pageURL = sender.url;
        if (typeof message.scriptId !== "string" || typeof pageURL !== "string" || !/^https?:/.test(pageURL)) {
          return { error: "GM_xmlhttpRequest requires a verified script and frame" };
        }
        const policy = await sendPriorityNativeMessage({
          action: "getUserScriptRequestPolicy", scriptId: message.scriptId,
          pageURL, isTopFrame: sender.frameId === 0
        });
        if (!policy || policy.ok !== true || !Array.isArray(policy.connect)) {
          return { error: "GM_xmlhttpRequest script is no longer authorized" };
        }
        const entries = policy.connect;
        if (!gmConnectAllows(entries, message.url, pageURL)) return { error: "GM_xmlhttpRequest blocked by @connect" };
        const MAX_GM_XHR_RESPONSE_BYTES = 25 * 1024 * 1024;
        const MAX_GM_XHR_REQUEST_BODY_BYTES = 25 * 1024 * 1024;
        const requestHeaders = message.headers || {};
        if (Object.keys(requestHeaders).length > 128) return { error: "Too many request headers" };
        let decodedBinaryBody = null;
        if (typeof message.bodyBase64 === "string") {
          if (Math.floor(message.bodyBase64.length * 3 / 4) > MAX_GM_XHR_REQUEST_BODY_BYTES + 3) {
            return { error: "Request body is too large" };
          }
          try {
            decodedBinaryBody = base64ToUint8Array(message.bodyBase64);
          } catch {
            return { error: "Invalid base64 request body" };
          }
          if (decodedBinaryBody.byteLength > MAX_GM_XHR_REQUEST_BODY_BYTES) return { error: "Request body is too large" };
        } else if (typeof message.body === "string" && new TextEncoder().encode(message.body).byteLength > MAX_GM_XHR_REQUEST_BODY_BYTES) {
          return { error: "Request body is too large" };
        }
        const streamPortName = typeof message.portName === "string" ? message.portName : "";
        const wantsStreamResponse = !!streamPortName || normalizeGMResponseType(message.responseType) === "stream" || normalizeGMResponseType(message.responseType) === "realstream";
        if (shouldUseNativeGMXmlhttpRequest(requestHeaders)) {
          if (wantsStreamResponse) {
            return { error: "Streaming GM_xmlhttpRequest is not available for native-header requests" };
          }
          const nativeRequest = {
            action: "gmXmlhttpRequestNative",
            scriptId: message.scriptId,
            pageURL,
            isTopFrame: sender.frameId === 0,
            requestId: "userscript-gmxhr-native-" + Date.now(),
            url: message.url,
            method: message.method || 'GET',
            headers: requestHeaders,
            body: typeof message.bodyBase64 === "string" ? null : (message.body || null),
            bodyBase64: typeof message.bodyBase64 === "string" ? message.bodyBase64 : null,
            anonymous: message.anonymous === true,
            responseType: message.responseType || 'text',
            redirect: message.redirect || 'follow',
            timeout: message.timeout || 0,
            overrideMimeType: message.overrideMimeType || ''
          };
          const nativeResponse = await sendQueuedNativeMessage(nativeRequest);
          return nativeResponse || { error: "Empty response from native host" };
        }

        const timeoutMs = Number(message.timeout || 0);
        const abortController = Number.isFinite(timeoutMs) && timeoutMs > 0 ? new AbortController() : null;
        let timeoutId = null;
        if (abortController) {
          timeoutId = setTimeout(() => abortController.abort(), timeoutMs);
        }
        const fetchOptions = {
          method: message.method || 'GET',
          headers: requestHeaders,
          credentials: message.anonymous ? 'omit' : 'include',
          redirect: "manual"
        };
        if (abortController) {
          fetchOptions.signal = abortController.signal;
        }
        const httpMethod = (message.method || 'GET').toUpperCase();
        if (httpMethod !== 'GET' && httpMethod !== 'HEAD') {
          if (decodedBinaryBody) {
            fetchOptions.body = decodedBinaryBody;
          } else if (message.body) {
            fetchOptions.body = message.body;
          }
        }
        let fetchResponse;
        try {
          fetchResponse = await fetchGMWithConnect(message.url, fetchOptions, entries, pageURL, message.redirect || "follow");
        } finally {
          if (timeoutId) {
            clearTimeout(timeoutId);
          }
        }
        const responseHeaders = {};
        fetchResponse.headers.forEach((value, key) => {
          responseHeaders[key] = value;
        });
        const responseType = normalizeGMResponseType(message.responseType);
        const declaredLength = Number(fetchResponse.headers.get("content-length") || 0);
        if (Number.isFinite(declaredLength) && declaredLength > MAX_GM_XHR_RESPONSE_BYTES) return { error: "GM_xmlhttpRequest response is too large" };
        if (streamPortName) {
          const streamResult = await streamGMFetchResponseToPort(fetchResponse, sender, streamPortName);
          return {
            status: fetchResponse.status,
            statusText: fetchResponse.statusText,
            responseHeaders: formatGMResponseHeaders(responseHeaders),
            responseText: "",
            response: null,
            responseLength: streamResult.responseLength,
            responseTotal: streamResult.responseLength,
            finalUrl: fetchResponse.url
          };
        }
        if (responseType === "stream" || responseType === "realstream") {
          return { error: "Streaming GM_xmlhttpRequest requires a portName" };
        }
        let responseText = "";
        let response = null;
        let responseBase64 = null;
        const responseMimeType = fetchResponse.headers.get("content-type") || "";
        let responseLength = 0;

        const responseBytes = await readGMFetchResponseBytes(fetchResponse, MAX_GM_XHR_RESPONSE_BYTES);
        responseLength = responseBytes.byteLength;
        if (isBinaryGMResponseType(responseType)) {
          responseBase64 = arrayBufferToBase64(responseBytes);
        } else {
          responseText = decodeGMResponseBytes(responseBytes, fetchResponse, message.overrideMimeType);
          response = parseGMResponseBody(responseText, responseType);
        }
        const responseTotal = Number.isFinite(declaredLength) && declaredLength > 0 ? declaredLength : responseLength;

        return {
          status: fetchResponse.status,
          statusText: fetchResponse.statusText,
          responseHeaders: formatGMResponseHeaders(responseHeaders),
          responseText: responseText,
          response: response,
          responseBase64: responseBase64,
          responseMimeType: responseMimeType,
          responseLength: responseLength,
          responseTotal: responseTotal,
          finalUrl: fetchResponse.url
        };
      } catch (error) {
        return { error: error.message || String(error) };
      }
    }
    // A page that loaded before joining its tab got its payload back (see the
    // InitContentScript handler) and asks for its scriptlets once it can be
    // targeted, since only the background can inject them past the page's CSP.
    if (message && message.action === "wblock:restoreFrameStyles") {
      if (isCloudflareChallengeURL(sender && sender.url)) return { restored: false, state: "inactive" };
      return restoreFrameStyles(sender);
    }
    if (message && message.action === "wblock:injectScriptlets") {
      const tabId = sender.tab && sender.tab.id;
      if (!tabId || !Array.isArray(message.scriptlets) || isCloudflareChallengeURL(sender.url)) return { injected: false };
      const failedScriptlets = await runScriptlets({ tabId, frameIds: [sender.frameId ?? 0] }, message.scriptlets, sender.url);
      return { injected: failedScriptlets.length === 0, failedScriptlets };
    }
    if (message && message.action === "wblock:injectProcedural") {
      const tabId = sender.tab && sender.tab.id;
      if (!tabId || !Array.isArray(message.procedural) || isCloudflareChallengeURL(sender.url)) return { injected: false };
      const injected = await applyProcedural({ tabId, frameIds: [sender.frameId ?? 0] }, message.procedural);
      return { injected };
    }
    if (message && message.action === "validateUserScriptExecutions") {
      try {
        return await sendPriorityNativeMessage({
          action: message.action,
          requestId: "userscript-validate-" + Date.now(),
          isTopFrame: message.isTopFrame,
          url: message.url,
          scripts: Array.isArray(message.scripts) ? message.scripts.slice(0, 256).map(script => ({
            scriptId: script.scriptId, payloadRevision: script.payloadRevision,
            ...(Object.hasOwn(script, "contentDigest") ? { contentDigest: script.contentDigest } : {})
          })) : []
        });
      } catch (error) {
        return { ok: false, error: String(error && error.message ? error.message : error) };
      }
    }
    if (message && (message.action === "getUserScriptContentChunk" || message.action === "getUserScriptResourceChunk")) {
      const chunkRequest = {
        action: message.action,
        requestId: "userscript-chunk-" + Date.now(),
        isTopFrame: message.isTopFrame,
        scriptId: message.scriptId,
        chunkIndex: message.chunkIndex,
        chunkSize: message.chunkSize,
        payloadRevision: message.payloadRevision,
        url: message.url
      };
      if (typeof message.resourceName === "string" && message.resourceName.length > 0) {
        chunkRequest.resourceName = message.resourceName;
      }

      try {
        // Page hydration must not wait for background update downloads.
        const response = await sendPriorityNativeMessage(chunkRequest);
        return response || { error: "Empty response from native host" };
      } catch (error) {
        const errorMessage = String(error && error.message ? error.message : error);
        console.error(`[wBlock] Failed to get userscript chunk: ${errorMessage}`, error);
        return { error: errorMessage };
      }
    }
    if (message && message.action === "wblock:ensureUserscriptInjector") {
      const targetTabId = sender?.tab?.id;
      const targetFrameId = sender?.frameId;
      if (typeof targetTabId === "number" && Number.isSafeInteger(targetFrameId) && !isCloudflareChallengeURL(sender?.url)) {
        await dynamicScriptsSync.catch(() => {});
        if (userScriptsActiveState === true && browser.scripting?.executeScript) {
          await injectUserScripts({ tabId: targetTabId, frameIds: [targetFrameId] });
          return { ok: true, injected: true };
        }
      }
      return { ok: true, injected: false };
    }
    if (message && ["gmXmlhttpRequestNative", "getUserScriptRequestPolicy"].includes(message.action)) {
      return { error: "Native userscript networking is only available through the authorized GM bridge" };
    }
    const tabId = sender.tab?.id ?? 0;
    const frameId = sender.frameId ?? 0;
    if (tabId && frameId === 0) {
      contentScriptSeenByTab.add(tabId);
    }
    // Only browser-supplied frame identity can authorize startup userscripts.
    const wantsUserScripts = request.includeUserScripts === true && Number.isSafeInteger(sender.frameId)
      && sender.frameId >= 0 && /^https?:\/\//.test(sender.url || '');
    const skipCombined = userScriptsActiveState === false
      && zapperHasAnyHostState === false
      && pendingZapperHosts.size === 0
      && dynamicStateEpoch === dynamicMutationEpoch;
    const lookup = frameLookupMessage(sender, wantsUserScripts && !skipCombined);
    let blankFrame = false;
    let url = sender.url || '';
    const topUrl = frameId === 0 ? undefined : sender.tab?.url;
    if (!url.startsWith('http') && topUrl) {
      // Handle the case of non-HTTP iframes, i.e. frames created by JS.
      // For instance, frames can be created as 'about:blank' or 'data:text/html'
      url = topUrl;
      blankFrame = true;
    }
    if (isCloudflareChallengeURL(url) || isCloudflareChallengeURL(topUrl)) {
      return { type: MessageType.InitContentScript, disabled: true, paused: false };
    }
    const resolved = await resolveFrameConfiguration(lookup, url, topUrl);
    if (resolved.error) {
      const errorReply = { type: MessageType.InitContentScript, state: "error", error: resolved.error };
      if (lookup.includeUserScripts) {
        if (lookup.userScripts !== undefined) errorReply.userScripts = lookup.userScripts;
        if (lookup.userScriptsError !== undefined) errorReply.userScriptsError = lookup.userScriptsError;
        if (lookup.zapper !== undefined) errorReply.zapper = lookup.zapper;
      }
      return errorReply;
    }
    const { configuration, response, applies } = resolved;
    // In the current Safari version we cannot apply rules to blank frames from
    // the background: https://bugs.webkit.org/show_bug.cgi?id=296702
    //
    // In this case we fallback to using the content script to apply rules.
    // The downside here is that the content script cannot override website's
    // CSPs. A sender without a tab (e.g. a page Safari loads before it joins a
    // tab) has no injection target either, so it takes the same path.
    if (!blankFrame && tabId) {
      if (applies) {
        // Retry only failed scriptlets; CSS and completed hooks stay applied.
        try {
          const failedScriptlets = await applyConfiguration(tabId, frameId, configuration, url);
          if (failedScriptlets.length > 0) response.payload = { scriptlets: failedScriptlets };
        } catch (error) {
          if (!isSkippedTarget(error)) {
            logError('[wBlock] Failed to apply configuration for ', url, String(error && error.message ? error.message : error));
          }
        }
      }
    } else {
      const { isolated } = partitionProcedural(configuration.procedural);
      if (applies && url && isolated.length > 0) {
        syncWarmProcedural(url, isolated);
      }
      response.payload = configuration;
    }
    if (wantsUserScripts && skipCombined) {
      response.userScripts = [];
      response.zapper = {
        ok: true,
        rules: [],
        inheritedRules: [],
        disabled: false,
        paused: zapperPausedState
      };
    }
    const effectiveUserScriptsActive = userScriptsActiveState === null
      ? lastPersistedUserScriptsActive
      : userScriptsActiveState;
    if (effectiveUserScriptsActive === true && !isCloudflareChallengeURL(url)) {
      response.userScriptsActive = true;
    }
    return response;
  };
  const POPUP_PATH = "pages/popup/popup.html";
  const SUPPORTED_PAGE_PROTOCOLS = new Set(["http:", "https:"]);
  const ACTION_ICON_SIZES = [16, 19, 32, 38, 48, 96, 128, 256, 512];
  const makeActionIcons = prefix => Object.fromEntries(ACTION_ICON_SIZES.map(size => [size, `assets/images/${prefix}${size}.png`]));
  const DEFAULT_ACTION_ICON = makeActionIcons("icon-");
  const DISABLED_ACTION_ICON = makeActionIcons("icon-disabled-");
  const canControlActionState = typeof browser !== "undefined" && !!(browser.action && browser.action.enable && browser.action.disable);
  const canSetActionPopup = typeof browser !== "undefined" && !!(browser.action && browser.action.setPopup);
  const canSetActionIcon = typeof browser !== "undefined" && !!(browser.action && browser.action.setIcon);
  const canSetActionTitle = typeof browser !== "undefined" && !!(browser.action && browser.action.setTitle);
  const canSetActionBadgeText = typeof browser !== "undefined" && !!(browser.action && browser.action.setBadgeText);
  const canSetActionBadgeBackgroundColor = typeof browser !== "undefined" && !!(browser.action && browser.action.setBadgeBackgroundColor);
  const canObserveTabs = typeof browser !== "undefined" && !!browser.tabs;
  const canDisplayActionCount = typeof browser !== "undefined" && !!(browser.declarativeNetRequest && browser.declarativeNetRequest.setExtensionActionOptions);
  const supportStateByTab = new Map();
  const actionSyncGenerationByTab = new Map();
  const menuCommandsByTab = new Map();
  const normalizeMenuCommands = commands => Array.isArray(commands) ? commands.filter(command => command && typeof command === "object").map(command => ({
    bridgeId: typeof command.bridgeId === "string" ? command.bridgeId : "",
    commandId: typeof command.commandId === "string" ? command.commandId : "",
    caption: typeof command.caption === "string" ? command.caption : "",
    title: typeof command.title === "string" ? command.title : "",
    accessKey: typeof command.accessKey === "string" ? command.accessKey : "",
    scriptName: typeof command.scriptName === "string" ? command.scriptName : "",
    sortOrder: Number.isFinite(Number(command.sortOrder)) ? Number(command.sortOrder) : 0
  })).filter(command => command.bridgeId && command.commandId && command.caption.trim()) : [];
  const setFrameMenuCommands = (tabId, frameId, commands) => {
    if (typeof tabId !== "number") {
      return;
    }
    const normalized = normalizeMenuCommands(commands).map(command => ({
      ...command,
      frameId
    }));
    const frameCommands = menuCommandsByTab.get(tabId) || new Map();
    if (normalized.length === 0) {
      frameCommands.delete(frameId);
    } else {
      frameCommands.set(frameId, normalized);
    }
    if (frameCommands.size === 0) {
      menuCommandsByTab.delete(tabId);
    } else {
      menuCommandsByTab.set(tabId, frameCommands);
    }
  };
  const getTabMenuCommands = tabId => {
    if (typeof tabId !== "number") {
      return [];
    }
    const frameCommands = menuCommandsByTab.get(tabId);
    if (!frameCommands) {
      return [];
    }
    const commands = [];
    frameCommands.forEach(frameList => {
      commands.push(...frameList);
    });
    commands.sort((left, right) => {
      const leftTop = left.frameId === 0 ? 0 : 1;
      const rightTop = right.frameId === 0 ? 0 : 1;
      if (leftTop !== rightTop) return leftTop - rightTop;
      if (left.frameId !== right.frameId) return left.frameId - right.frameId;
      if (left.sortOrder !== right.sortOrder) return left.sortOrder - right.sortOrder;
      return left.caption.localeCompare(right.caption);
    });
    return commands;
  };
  const queryLiveTabMenuCommands = async tabId => {
    if (!browser.scripting || !browser.scripting.executeScript || typeof tabId !== "number" || !tabId) {
      return null;
    }
    try {
      const executionResults = await browser.scripting.executeScript({
        target: {
          tabId,
          allFrames: true
        },
        func: () => Array.isArray(window.__wBlockUserscriptMenuState) ? window.__wBlockUserscriptMenuState : []
      });
      const frameCommands = new Map();
      for (const executionResult of executionResults || []) {
        const frameId = typeof executionResult.frameId === "number" ? executionResult.frameId : 0;
        const normalized = normalizeMenuCommands(executionResult.result).map(command => ({
          ...command,
          frameId
        }));
        if (normalized.length > 0) {
          frameCommands.set(frameId, normalized);
        }
      }
      if (frameCommands.size === 0) {
        menuCommandsByTab.delete(tabId);
      } else {
        menuCommandsByTab.set(tabId, frameCommands);
      }
      return getTabMenuCommands(tabId);
    } catch (error) {
      console.warn("[wBlock] Failed to query live menu commands:", error);
      return null;
    }
  };
  const normalizeDiagnosticFields = fields => {
    const entries = Object.entries(fields).filter(([, value]) => value !== undefined && value !== null && value !== "");
    return Object.fromEntries(entries.map(([key, value]) => [key, String(value)]));
  };
  const logSupportDiagnostic = async fields => {
    const normalizedFields = normalizeDiagnosticFields(fields);
    console.info("[wBlock] Support diagnostic", normalizedFields);
    try {
      await sendQueuedNativeMessage({
        action: "logExtensionDiagnostic",
        fields: normalizedFields
      });
    } catch (error) {
      console.warn("[wBlock] Failed to forward support diagnostic to native log:", error, normalizedFields);
    }
  };
  const isSupportedActionUrl = urlString => {
    if (typeof urlString !== "string" || urlString.length === 0) {
      return {
        supported: false,
        reason: "missing_url",
        url: ""
      };
    }
    try {
      const url = new URL(urlString);
      if (!SUPPORTED_PAGE_PROTOCOLS.has(url.protocol)) {
        return {
          supported: false,
          reason: "unsupported_scheme",
          url: urlString,
          protocol: url.protocol,
          host: url.hostname || ""
        };
      }
      if (url.hostname.length === 0) {
        return {
          supported: false,
          reason: "missing_hostname",
          url: urlString,
          protocol: url.protocol
        };
      }
      return {
        supported: true,
        reason: "url_supported",
        url: urlString,
        protocol: url.protocol,
        host: url.hostname
      };
    } catch (_unused) {
      return {
        supported: false,
        reason: "invalid_url",
        url: urlString
      };
    }
  };
  const resolveTabSupport = async tab => {
    if (!tab || typeof tab.id !== "number") {
      return {
        supported: false,
        reason: "missing_tab"
      };
    }
    const urlSupport = isSupportedActionUrl(tab.url);
    if (urlSupport.reason === "missing_url") {
      return {
        supported: true,
        reason: "pending_url",
        tabId: tab.id
      };
    }
    if (!urlSupport.supported) {
      return {
        ...urlSupport,
        tabId: tab.id
      };
    }
    return {
      supported: true,
      reason: "supported",
      tabId: tab.id,
      url: urlSupport.url,
      protocol: urlSupport.protocol,
      host: urlSupport.host
    };
  };
  const actionMessage = (key, fallback) => {
    try {
      const value = browser.i18n && browser.i18n.getMessage ? browser.i18n.getMessage(key) : "";
      return value || fallback;
    } catch (_error) {
      return fallback;
    }
  };
  const actionTitleForState = (supported, blockingPaused, siteDisabled) => {
    const extensionName = actionMessage("extension_name", "wBlock Scripts");
    if (!supported) {
      return `${extensionName} — ${actionMessage("popup_status_unsupported", "Unsupported")}`;
    }
    if (blockingPaused) {
      return `${extensionName} — ${actionMessage("popup_status_paused", "Paused")}`;
    }
    if (siteDisabled) {
      return `${extensionName} — ${actionMessage("popup_status_disabled", "Disabled")}`;
    }
    return extensionName;
  };
  // Content Filtering off for the site slashes the W. getBlockingState returns
  // both global pause and site filter-disabled state in a single native round-trip.
  const getBlockingStateForAction = async (host, tabUrl) => {
    const normalizedHost = normalizeSiteDisabledHost(host);
    if (normalizedHost) {
      const recent = recentHostBlockingState.get(normalizedHost);
      if (recent && Date.now() - recent.at < CONFIG_REVALIDATE_INTERVAL_MS) {
        return { paused: recent.paused, disabled: !recent.paused && recent.disabled };
      }
      const pending = tabUrl ? pendingConfigurationRequests.get(urlCacheKey(tabUrl, undefined)) : null;
      if (pending) {
        const configuration = await pending.catch(() => null);
        if (configuration && typeof configuration.disabled === "boolean" && typeof configuration.paused === "boolean") {
          return { paused: configuration.paused, disabled: !configuration.paused && configuration.disabled };
        }
      }
    }
    try {
      const response = await requestBlockingState(normalizedHost);
      const paused = Boolean(response && response.paused);
      const disabled = !paused && Boolean(normalizedHost && response && response.disabled);
      return { paused, disabled };
    } catch (error) {
      console.warn("[wBlock] Failed to resolve action blocking state:", error);
      return { paused: false, disabled: false };
    }
  };
  const actionUiStateByTab = new Map();
  const popupPathByTab = new Map();
  let supportsTabIdPopupQuery = true;
  const popupPathForTab = (tabId, supported) => {
    if (!supported) return "";
    return supportsTabIdPopupQuery ? `${POPUP_PATH}?tabId=${tabId}` : POPUP_PATH;
  };
  // Per-tab popup URLs bind each tab's action to its own tabId so Safari does
  // not fall back to defaultAction() / frontmostWindow() across profiles or
  // private windows (#1113).
  const setTabPopup = async (tabId, supported) => {
    if (!canSetActionPopup || typeof tabId !== "number") return;
    const desired = popupPathForTab(tabId, supported);
    if (popupPathByTab.get(tabId) === desired) return;
    popupPathByTab.set(tabId, desired);
    try {
      await browser.action.setPopup({ tabId, popup: desired });
    } catch (error) {
      if (supported && desired !== POPUP_PATH) {
        try {
          await browser.action.setPopup({ tabId, popup: POPUP_PATH });
          supportsTabIdPopupQuery = false;
          popupPathByTab.set(tabId, POPUP_PATH);
          return;
        } catch (fallbackError) {
          console.warn("[wBlock] Failed to update action popup:", fallbackError);
        }
      } else {
        console.warn("[wBlock] Failed to update action popup:", error);
      }
      if (popupPathByTab.get(tabId) === desired) {
        popupPathByTab.delete(tabId);
      }
    }
  };
  const bindBackgroundTabPopup = tab => {
    if (!tab || tab.active || typeof tab.id !== "number") return;
    const urlSupport = isSupportedActionUrl(tab.url);
    if (urlSupport.supported) {
      void setTabPopup(tab.id, true);
    } else if (urlSupport.reason !== "missing_url" && popupPathByTab.has(tab.id)) {
      void setTabPopup(tab.id, false);
    }
  };
  // Only the active tab shows the action; the rest sync through onActivated.
  // Each sync costs native lookups, and Safari refuses every native message
  // for about 5 s after roughly 150 inside that window (#1040).
  const syncActionStateForTab = async tab => {
    if (!tab || !tab.active || typeof tab.id !== "number") {
      return;
    }
    // Native lookups are slow; a newer sync for this tab (e.g. navigating to the
    // unsupported start page) must not be overwritten by one that started earlier.
    const generation = (actionSyncGenerationByTab.get(tab.id) || 0) + 1;
    actionSyncGenerationByTab.set(tab.id, generation);
    const support = await resolveTabSupport(tab);
    const supported = support.supported;
    if (actionSyncGenerationByTab.get(tab.id) !== generation) {
      return;
    }
    const popupUpdate = setTabPopup(tab.id, supported);
    const blockingState = supported
      ? await getBlockingStateForAction(support.host || "", support.url || "")
      : { paused: false, disabled: false };
    const blockingPaused = blockingState.paused;
    const siteDisabled = blockingState.disabled;
    if (actionSyncGenerationByTab.get(tab.id) !== generation) {
      return;
    }
    const uiKey = `${supported ? 1 : 0}|${blockingPaused ? 1 : 0}|${siteDisabled ? 1 : 0}`;
    if (actionUiStateByTab.get(tab.id) !== uiKey) {
      const updates = [popupUpdate];
      if (canControlActionState) {
        updates.push((supported ? browser.action.enable(tab.id) : browser.action.disable(tab.id)).catch(error => {
          console.warn("[wBlock] Failed to update action enabled state:", error);
        }));
      }
      if (canSetActionIcon) {
        updates.push(browser.action.setIcon({
          tabId: tab.id,
          // Safari applies its own tint; the disabled asset must differ in shape.
          path: !supported || blockingPaused || siteDisabled ? DISABLED_ACTION_ICON : DEFAULT_ACTION_ICON
        }).catch(error => {
          console.warn("[wBlock] Failed to update action icon:", error);
        }));
      }
      if (canSetActionBadgeText) {
        updates.push(browser.action.setBadgeText({
          tabId: tab.id,
          // null, not "": any custom text hides Safari's blocked-request count.
          text: blockingPaused ? "II" : (canDisplayActionCount ? null : "")
        }).catch(error => {
          console.warn("[wBlock] Failed to update action badge:", error);
        }));
      }
      if (canSetActionBadgeBackgroundColor && blockingPaused) {
        updates.push(browser.action.setBadgeBackgroundColor({
          tabId: tab.id,
          color: "#F59E0B"
        }).catch(error => {
          console.warn("[wBlock] Failed to update action badge color:", error);
        }));
      }
      if (canSetActionTitle) {
        updates.push(browser.action.setTitle({
          tabId: tab.id,
          title: actionTitleForState(supported, blockingPaused, siteDisabled)
        }).catch(error => {
          console.warn("[wBlock] Failed to update action title:", error);
        }));
      }
      if (updates.length > 0) {
        await Promise.all(updates);
      }
      if (actionSyncGenerationByTab.get(tab.id) === generation) {
        actionUiStateByTab.set(tab.id, uiKey);
      }
    }
    const fingerprint = JSON.stringify({
      supported: support.supported,
      blockingPaused,
      siteDisabled,
      reason: support.reason,
      protocol: support.protocol || "",
      host: support.host || "",
      url: support.url || "",
      error: support.error || ""
    });
    if (supportStateByTab.get(tab.id) !== fingerprint) {
      supportStateByTab.set(tab.id, fingerprint);
      if (!support.supported) {
        await logSupportDiagnostic({
          event: "support_decision",
          source: "background",
          outcome: "unsupported",
          reason: support.reason,
          tabId: tab.id,
          protocol: support.protocol,
          host: support.host,
          url: support.url,
          error: support.error
        });
      }
    }
  };
  const refreshActionStateForActiveTabs = async () => {
    if (!canObserveTabs || !browser.tabs.query) {
      return;
    }
    try {
      const tabs = await browser.tabs.query({ active: true });
      await Promise.all(tabs.map(syncActionStateForTab));
    } catch (error) {
      console.warn("[wBlock] Failed to refresh action state for tabs:", error);
    }
  };
  /**
   * Opportunistic maintenance pings while Safari is in use (#528, #611). The
   * native side throttles to each feature's auto-update interval, so the only
   * cost here is one maintenance-lane round-trip per throttle window.
   */
  const MAINTENANCE_PING_INTERVAL_MS = 15 * 60 * 1000;
  const createMaintenancePing = (action, label, onSuccess) => {
    let lastPingAt = 0;
    let inFlight = null;
    return () => {
      const now = Date.now();
      if (inFlight || (now >= lastPingAt && now - lastPingAt < MAINTENANCE_PING_INTERVAL_MS)) {
        return inFlight || Promise.resolve();
      }
      lastPingAt = now;
      inFlight = sendMaintenanceNativeMessage({ action })
        .then(response => { if (onSuccess) onSuccess(response); })
        .catch(error => { console.warn(`[wBlock] ${label} failed:`, error); })
        .finally(() => { inFlight = null; });
      return inFlight;
    };
  };
  const maybeRefreshUserScripts = createMaintenancePing("maybeUpdateUserScripts", "Userscript refresh ping", response => {
    if (response && response.updated > 0) clearDocumentStartSessionCache();
  });
  const maybeStageFilterUpdates = createMaintenancePing("maybeStageFilterUpdates", "Filter staging ping");
  // Safari shuts the extension out of the tab it shows right after a profile
  // switch or a switch into or out of Private Browsing: no content scripts, not even
  // after a reload, and executeScript is refused although the site is allowed.
  // A new tab in the same window is fine (a private window keeps it private),
  // so that page moves to one. Each switch shuts out a fresh tab, so this runs
  // every time. A replacement that is shut out too means Safari refuses that
  // site for good, and its origin is left alone from then on.
  const contentScriptSeenByTab = new Set();
  const checkingShutOutTabs = new Set();
  const replacementTabs = new Set();
  const refusedOrigins = new Set();
  const replaceShutOutTab = async tab => {
    if (!browser.scripting?.executeScript || !/^https?:/i.test(tab.url || "")
      || contentScriptSeenByTab.has(tab.id)
      || isCloudflareChallengeURL(tab.url) || checkingShutOutTabs.has(tab.id)) return;
    const origin = new URL(tab.url).origin;
    if (refusedOrigins.has(origin)) return;
    checkingShutOutTabs.add(tab.id);
    try {
      const probe = await browser.tabs.sendMessage(tab.id, { type: "wblock:pageSupportProbe" }, { frameId: 0 }).catch(() => null);
      if (probe?.ok) return;
      const allowed = await browser.permissions.contains({ origins: [origin + "/*"] }).catch(() => false);
      const refused = await browser.scripting.executeScript({ target: { tabId: tab.id }, func: () => true }).then(() => false, () => true);
      if (!allowed || !refused) return;
      if (replacementTabs.has(tab.id)) {
        refusedOrigins.add(origin);
        return;
      }
      const replacement = await browser.tabs.create({ url: tab.url, index: tab.index + 1, active: tab.active, windowId: tab.windowId });
      replacementTabs.add(replacement.id);
      await browser.tabs.remove(tab.id);
    } finally {
      checkingShutOutTabs.delete(tab.id);
    }
  };
  // Safari's DNR main_frame redirect breaks Safari's address bar after the first
  // search ("A problem repeatedly occurred"), so default search-engine address-bar
  // redirects run via tabs.update instead of DNR.
  const SEARCH_REDIRECTS_STORAGE_KEY = "wblockSearchRedirectsV1";
  let compiledSearchRedirects = null;
  let searchRedirectsHydration = null;
  const recentSearchRedirects = new Map();
  const compileSearchRedirects = raw => {
    if (!Array.isArray(raw)) return [];
    const out = [];
    for (const entry of raw) {
      if (!entry || !Array.isArray(entry.patterns) || typeof entry.replacement !== "string" || !entry.replacement) continue;
      const flags = entry.isCaseSensitive ? "" : "i";
      const patterns = [];
      for (const p of entry.patterns) {
        try { patterns.push(new RegExp(p, flags)); } catch {}
      }
      const excludes = [];
      for (const e of (Array.isArray(entry.excludePatterns) ? entry.excludePatterns : [])) {
        try { excludes.push(new RegExp(e, flags)); } catch {}
      }
      if (patterns.length) out.push({ patterns, excludes, replacement: entry.replacement });
    }
    return out;
  };
  const updateSearchRedirects = raw => {
    compiledSearchRedirects = compileSearchRedirects(raw);
    if (browser.storage?.local?.set) {
      browser.storage.local.set({ [SEARCH_REDIRECTS_STORAGE_KEY]: Array.isArray(raw) ? raw : [] }).catch(() => {});
    }
  };
  const ensureSearchRedirects = () => {
    if (compiledSearchRedirects !== null) return Promise.resolve(compiledSearchRedirects);
    if (!searchRedirectsHydration) {
      searchRedirectsHydration = (browser.storage?.local?.get
        ? browser.storage.local.get([SEARCH_REDIRECTS_STORAGE_KEY]).catch(() => ({}))
        : Promise.resolve({})
      ).then(stored => {
        if (compiledSearchRedirects === null) {
          compiledSearchRedirects = compileSearchRedirects(stored?.[SEARCH_REDIRECTS_STORAGE_KEY]);
        }
        return compiledSearchRedirects;
      });
    }
    return searchRedirectsHydration;
  };
  const matchSearchRedirect = (url, rules) => {
    if (!url || !rules || !rules.length) return null;
    for (const rule of rules) {
      if (rule.excludes.some(re => re.test(url))) continue;
      for (const re of rule.patterns) {
        if (!re.test(url)) continue;
        const target = url.replace(re, rule.replacement);
        if (target && target !== url && /^https?:\/\//i.test(target)) return target;
      }
    }
    return null;
  };
  const maybeRedirectSearchTab = async (tabId, url) => {
    if (typeof tabId !== "number" || tabId < 0 || typeof url !== "string" || !/^https?:\/\//i.test(url)) return false;
    const rules = compiledSearchRedirects !== null ? compiledSearchRedirects : await ensureSearchRedirects();
    const target = matchSearchRedirect(url, rules);
    if (!target) return false;
    const now = Date.now();
    const prev = recentSearchRedirects.get(tabId);
    if (prev && prev.target === target && now - prev.at < 2000) return true;
    recentSearchRedirects.set(tabId, { target, at: now });
    if (recentSearchRedirects.size > 64) {
      for (const [id, entry] of recentSearchRedirects) {
        if (now - entry.at > 5000) recentSearchRedirects.delete(id);
      }
    }
    if (browser.tabs && typeof browser.tabs.update === "function") {
      try {
        await browser.tabs.update(tabId, { url: target });
        return true;
      } catch (error) {
        console.warn("[wBlock] Failed to redirect Safari search tab:", error);
      }
    }
    return false;
  };
  if (canObserveTabs) {
    if (browser.tabs.onUpdated) {
      browser.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
        if (changeInfo && changeInfo.url) {
          if (/^https?:\/\//i.test(changeInfo.url)) {
            void maybeRedirectSearchTab(tabId, changeInfo.url);
          }
          void checkPopup(tabId, changeInfo.url);
          if (/^https?:\/\//i.test(changeInfo.url)) {
            realPageNativeRequestStarted = true;
            void scheduleInstallRemoveParamDNRRules(false);
            // Warm the top-frame lookup while the HTML response is still in flight
            // so InitContentScript hits memory with zero native hops.
            void resolveFrameConfiguration(
              frameLookupMessage({ url: changeInfo.url, frameId: 0 }, false),
              changeInfo.url,
              undefined
            ).catch(() => {});
          }
        }
        if (!tab) {
          return;
        }
        if (changeInfo && (changeInfo.status === "loading" || typeof changeInfo.url === "string")) {
          menuCommandsByTab.delete(tab.id);
          actionUiStateByTab.delete(tab.id);
          contentScriptSeenByTab.delete(tab.id);
        }
        if (changeInfo && changeInfo.status && changeInfo.status !== "complete" && !changeInfo.url) {
          return;
        }
        syncActionStateForTab(tab);
        bindBackgroundTabPopup(tab);
        if (changeInfo && changeInfo.status === "complete") {
          void replaceShutOutTab(tab).catch(error => console.warn("[wBlock] Failed to replace a tab Safari shut wBlock out of:", error));
          maybeRefreshUserScripts().then(maybeStageFilterUpdates);
        }
      });
    }
    if (browser.tabs.onActivated && browser.tabs.get) {
      browser.tabs.onActivated.addListener(async activeInfo => {
        if (!popupPathByTab.has(activeInfo.tabId)) {
          void setTabPopup(activeInfo.tabId, true);
        }
        try {
          // Safari's tabs.get can still report the tab inactive here; the
          // activation event is the proof.
          const tab = await browser.tabs.get(activeInfo.tabId);
          await syncActionStateForTab(tab && { ...tab, active: true });
        } catch (error) {
          console.warn("[wBlock] Failed to sync action state for active tab:", error);
        }
      });
    }
    if (browser.tabs.onCreated) {
      browser.tabs.onCreated.addListener(tab => {
        registerPopupCandidate(tab);
        syncActionStateForTab(tab);
        bindBackgroundTabPopup(tab);
      });
    }
    if (browser.tabs.onRemoved) {
      browser.tabs.onRemoved.addListener(tabId => {
        popupCandidates.delete(tabId);
        replacementTabs.delete(tabId);
        supportStateByTab.delete(tabId);
        actionUiStateByTab.delete(tabId);
        actionSyncGenerationByTab.delete(tabId);
        popupPathByTab.delete(tabId);
        contentScriptSeenByTab.delete(tabId);
        menuCommandsByTab.delete(tabId);
      });
    }
  }
  const REMOVE_PARAM_DNR_CHUNK_SIZE = 250;
  const REMOVE_PARAM_DNR_STORAGE_KEY = "wblockRemoveParamDNRVersion";
  const REMOVE_PARAM_DNR_CHECK_INTERVAL_MS = 60000;
  // Safari 16.4 added the runtime capacity constant. Older Safari versions
  // supported dynamic DNR but did not expose their quota, so keep a
  // conservative compatibility ceiling only for that legacy tier.
  const REMOVE_PARAM_DNR_OLD_SAFARI_FALLBACK_LIMIT = 5000;
  // Old entries could claim success after native rejected the report.
  const REDIRECT_DNR_STATUS_REPORT_KEY = "wblockRedirectDNRStatusReportV2";
  const REDIRECT_DNR_STATUS_REPORT_THROTTLE_MS = 6 * 60 * 60 * 1000;
  let removeParamDNRInstallPromise = null;
  let removeParamDNRInstallRerun = false;
  let removeParamDNRInstallReconcile = false;
  let removeParamDNRRulesCache = null;
  let removeParamDNRVersion = "";
  let lastRemoveParamDNRCheck = 0;
  let verifiedDNRInstall = null;
  // Prevents an in-flight startup verification from caching over an onInstalled/onStartup reset.
  let dnrVerifyEpoch = 0;
  const parseSafariVersion = () => {
    const ua = globalThis.navigator?.userAgent || "";
    const major = Number(ua.match(/Version\/(\d+)/)?.[1]) || 0;
    const minor = Number(ua.match(/Version\/\d+\.(\d+)/)?.[1]) || 0;
    return { major, minor };
  };
  // Invalidates cached DNR verification when Safari updates or changes its dynamic-rule cap.
  const getDNRRuntimeKey = () => {
    const dnr = browser.declarativeNetRequest;
    const reported = Number(dnr && dnr.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES);
    const limit = Number.isFinite(reported) && reported > 0 ? Math.floor(reported) : 0;
    const { major, minor } = parseSafariVersion();
    return `${limit}:${major}.${minor}`;
  };
  const countExtensionPathRedirects = rules => rules.filter(rule =>
    rule && rule.action && rule.action.redirect && typeof rule.action.redirect.extensionPath === "string"
  ).length;
  // Copies of whole-host filter-list blocks. Safari counts them on the
  // toolbar badge even when a content blocker blocked the same request.
  const BLOCKED_COUNT_DNR_CHUNK_SIZE = 1000;
  const BLOCKED_COUNT_DNR_ID_BASE = 1660000;
  const BLOCKED_COUNT_DNR_ID_LIMIT = 1700000;
  // WebKit compiles every DNR rule into one content rule list capped at
  // 150,000 rules, and an overflow fails the whole list. It emits one rule per
  // request domain or excluded request domain, so budget by that.
  const DNR_TRANSLATED_RULE_BUDGET = 120000;
  const translatedRuleCost = rule => {
    const condition = (rule && rule.condition) || {};
    const domains = Array.isArray(condition.requestDomains) ? condition.requestDomains.length : 0;
    const excluded = Array.isArray(condition.excludedRequestDomains) ? condition.excludedRequestDomains.length : 0;
    return Math.max(1, domains) + excluded;
  };
  let blockedCountDNRRulesCache = null;
  const parseBlockedCountDNRHeader = chunk => {
    if (!chunk || chunk.ok !== true) {
      throw new Error(chunk && chunk.error ? chunk.error : "Failed to load blocked-count DNR rules at 0");
    }
    const enabled = chunk.enabled === true;
    const version = String(chunk.version || "");
    const count = Math.max(0, Number(chunk.count) || 0);
    return {
      enabled,
      version,
      countVersion: `${enabled}:${version}`,
      count,
      unchanged: chunk.unchanged === true,
      firstChunkRules: Array.isArray(chunk.rules) ? chunk.rules : []
    };
  };
  const probeBlockedCountDNRHeader = async (knownCountVersion = null) => {
    const request = {
      action: "getBlockedCountDNRRules",
      offset: 0,
      limit: BLOCKED_COUNT_DNR_CHUNK_SIZE
    };
    if (knownCountVersion) request.knownVersion = knownCountVersion;
    return parseBlockedCountDNRHeader(await sendQueuedNativeMessage(request));
  };
  const loadBlockedCountDNRRules = async (initialHeader = null) => {
    const isCached = h => blockedCountDNRRulesCache
      && blockedCountDNRRulesCache.enabled === h.enabled
      && blockedCountDNRRulesCache.version === h.version
      && blockedCountDNRRulesCache.rules.length === h.count;
    let header = initialHeader || await probeBlockedCountDNRHeader(null);
    if (header.unchanged && header.enabled && header.count > 0 && !isCached(header)) {
      header = await probeBlockedCountDNRHeader(null);
    }
    if (isCached(header)) return blockedCountDNRRulesCache;
    if (!header.enabled || header.count === 0) {
      blockedCountDNRRulesCache = { enabled: header.enabled, version: header.version, count: 0, rules: [] };
      return blockedCountDNRRulesCache;
    }
    if (header.firstChunkRules.length === 0) {
      throw new Error("Blocked-count DNR rules ended early at 0");
    }
    const rules = header.firstChunkRules.slice();
    for (let offset = rules.length; offset < header.count; offset = rules.length) {
      const chunk = await sendQueuedNativeMessage({
        action: "getBlockedCountDNRRules",
        offset,
        limit: BLOCKED_COUNT_DNR_CHUNK_SIZE
      });
      if (!chunk || chunk.ok !== true) {
        throw new Error(chunk && chunk.error ? chunk.error : `Failed to load blocked-count DNR rules at ${offset}`);
      }
      if (String(chunk.version || "") !== header.version) {
        throw new Error(`Blocked-count DNR rules changed while loading at ${offset}`);
      }
      if (!Array.isArray(chunk.rules) || chunk.rules.length === 0) {
        throw new Error(`Blocked-count DNR rules ended early at ${offset}`);
      }
      rules.push(...chunk.rules);
    }
    if (rules.length !== header.count) {
      throw new Error(`Blocked-count DNR rule count mismatch: expected ${header.count}, got ${rules.length}`);
    }
    blockedCountDNRRulesCache = { enabled: header.enabled, version: header.version, count: header.count, rules };
    return blockedCountDNRRulesCache;
  };
  const parseRemoveParamDNRHeader = firstChunk => {
    if (!firstChunk || firstChunk.ok !== true) {
      throw new Error(firstChunk && firstChunk.error ? firstChunk.error : "Failed to load removeparam DNR rules");
    }
    if (Array.isArray(firstChunk.searchRedirects)) {
      updateSearchRedirects(firstChunk.searchRedirects);
    }
    return {
      version: String(firstChunk.version || ""),
      count: Math.max(0, Number(firstChunk.count) || 0),
      ruleIdBase: Number(firstChunk.ruleIdBase) || 1500000,
      ruleIdLimit: Number(firstChunk.ruleIdLimit) || 1650000,
      unchanged: firstChunk.unchanged === true,
      firstChunkRules: Array.isArray(firstChunk.rules) ? firstChunk.rules : []
    };
  };
  const probeRemoveParamDNRHeader = async (knownVersion = null) => {
    const request = {
      action: "getRemoveParamDNRRules",
      offset: 0,
      limit: REMOVE_PARAM_DNR_CHUNK_SIZE
    };
    if (knownVersion) request.knownVersion = knownVersion;
    return parseRemoveParamDNRHeader(await sendQueuedNativeMessage(request));
  };
  const loadRemoveParamDNRRules = async (initialHeader = null) => {
    const isCached = h => removeParamDNRRulesCache
      && removeParamDNRVersion === h.version
      && removeParamDNRRulesCache.length === h.count;
    let header = initialHeader || await probeRemoveParamDNRHeader(null);
    if (header.unchanged && header.count > 0 && !isCached(header)) {
      header = await probeRemoveParamDNRHeader(null);
    }
    if (isCached(header)) {
      return {
        version: header.version,
        count: header.count,
        ruleIdBase: header.ruleIdBase,
        ruleIdLimit: header.ruleIdLimit,
        rules: removeParamDNRRulesCache
      };
    }
    if (header.count === 0) {
      removeParamDNRRulesCache = [];
      removeParamDNRVersion = header.version;
      return {
        version: header.version,
        count: 0,
        ruleIdBase: header.ruleIdBase,
        ruleIdLimit: header.ruleIdLimit,
        rules: []
      };
    }
    const rules = header.firstChunkRules.slice();
    for (let offset = REMOVE_PARAM_DNR_CHUNK_SIZE; offset < header.count; offset += REMOVE_PARAM_DNR_CHUNK_SIZE) {
      const chunk = await sendQueuedNativeMessage({
        action: "getRemoveParamDNRRules",
        offset,
        limit: REMOVE_PARAM_DNR_CHUNK_SIZE
      });
      if (!chunk || chunk.ok !== true) {
        throw new Error(chunk && chunk.error ? chunk.error : `Failed to load removeparam DNR rules at ${offset}`);
      }
      if (String(chunk.version || "") !== header.version) {
        throw new Error(`Removeparam DNR rules changed while loading at ${offset}`);
      }
      if (Array.isArray(chunk.rules)) {
        rules.push(...chunk.rules);
      }
    }
    if (rules.length !== header.count) {
      throw new Error(`Removeparam DNR rule count mismatch: expected ${header.count}, got ${rules.length}`);
    }
    removeParamDNRRulesCache = rules;
    removeParamDNRVersion = header.version;
    return {
      version: header.version,
      count: header.count,
      ruleIdBase: header.ruleIdBase,
      ruleIdLimit: header.ruleIdLimit,
      rules
    };
  };
  const legacySafariRemoveParamRule = rule => {
    if (!rule || !rule.condition) return rule;
    if (typeof rule.action?.redirect?.regexSubstitution === "string") return null;
    const condition = { ...rule.condition };

    // Legacy domains describes the top document, not a nested initiator.
    if (condition.initiatorDomains || condition.excludedInitiatorDomains) return null;

    if (Array.isArray(condition.excludedRequestDomains) && condition.excludedRequestDomains.length > 0) {
      // No exact pre-16.4 equivalent; dropping the scope would widen stripping.
      return null;
    }
    if (Array.isArray(condition.requestDomains) && condition.requestDomains.length > 0) {
      // A request-domain allow with no existing URL filter is safely expressible
      // as one host-anchored URL filter (used by disabled-site protection).
      if (rule.action && rule.action.type === "allow"
          && !condition.urlFilter && condition.requestDomains.length === 1) {
        condition.urlFilter = `||${condition.requestDomains[0]}^`;
        delete condition.requestDomains;
      } else if (!condition.regexFilter && condition.requestDomains.length === 1 &&
          (!condition.urlFilter || condition.urlFilter.startsWith("^"))) {
        condition.urlFilter = `||${condition.requestDomains[0]}^*${condition.urlFilter || ""}`;
        delete condition.requestDomains;
      } else { return null; }
    }
    return { ...rule, condition };
  };
  const reportRedirectDNRStatus = async (installedRulesOrCount) => {
    try {
      let hostAccess = false;
      try {
        // Safari answers false for "<all_urls>" even when every site is granted.
        hostAccess = await browser.permissions.contains({ origins: ["*://*/*"] });
      } catch {
        hostAccess = false;
      }
      let privateAccess = null;
      try {
        if (typeof browser.extension?.isAllowedIncognitoAccess === "function") {
          privateAccess = await browser.extension.isAllowedIncognitoAccess();
        }
      } catch {
        privateAccess = null;
      }
      const installedRedirects = typeof installedRulesOrCount === "number"
        ? installedRulesOrCount
        : countExtensionPathRedirects(installedRulesOrCount);
      const status = { installedRedirects, hostAccess, privateAccess, at: Date.now() };
      const stored = await browser.storage.local.get(REDIRECT_DNR_STATUS_REPORT_KEY);
      const lastReport = stored && stored[REDIRECT_DNR_STATUS_REPORT_KEY];
      const shouldReport = !lastReport
        || lastReport.installedRedirects !== installedRedirects
        || lastReport.hostAccess !== hostAccess
        || lastReport.privateAccess !== privateAccess
        || Date.now() - (lastReport.at || 0) >= REDIRECT_DNR_STATUS_REPORT_THROTTLE_MS;
      if (shouldReport) {
        // Priority path: a slow queued request (script updates wait up to
        // two minutes) must not hold this report until the page suspends.
        const response = await sendPriorityNativeMessage({
          action: "reportRedirectDNRStatus",
          installedRedirects,
          hostAccess,
          privateAccess
        });
        if (response?.ok !== true) throw new Error("Native host did not save redirect status");
        await browser.storage.local.set({ [REDIRECT_DNR_STATUS_REPORT_KEY]: status });
      }
    } catch (error) {
      console.warn("[wBlock] Failed to report redirect DNR status:", error);
      logSupportDiagnostic({ event: "dnr_status_report_failed", error: String(error && error.message || error) });
    }
  };
  const prepareRemoveParamRulesForRuntime = async rules => {
    const dnr = browser.declarativeNetRequest;
    const reported = Number(dnr && dnr.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES);
    const modernConditionSupport = Number.isFinite(reported) && reported > 0;
    let prepared = rules.slice();
    if (!modernConditionSupport) {
      const legacyRules = rules.map(legacySafariRemoveParamRule);
      const lostProtection = rules.some((rule, index) =>
        rule && rule.action && rule.action.type === "allow" && !legacyRules[index]);
      // Dropping a redirect narrows behavior; dropping its exception widens it.
      // Without an exact legacy exception, keep query parameters untouched.
      prepared = lostProtection ? [] : legacyRules.filter(Boolean);
    }
    const checked = [];
    const { major: safariVersion, minor } = parseSafariVersion();
    for (const rule of prepared) {
      // WebKit added regexSubstitution in Safari 17.0, initiatorDomains in 18.4,
      // and requestMethods in 26, independently of the 16.4 quota constant.
      // Older releases must not ignore these restrictions or reject the whole set.
      const hasRegexSubstitution = typeof rule.action?.redirect?.regexSubstitution === "string";
      const regexSubstitutionSupported = !hasRegexSubstitution || safariVersion >= 17;
      const methodSupported = !rule.condition?.requestMethods || safariVersion >= 26;
      const initiatorSupported = !(rule.condition?.initiatorDomains || rule.condition?.excludedInitiatorDomains) ||
        safariVersion > 18 || (safariVersion === 18 && minor >= 4);
      const regex = rule.condition?.regexFilter;
      const regexOptions = {
        regex,
        isCaseSensitive: rule.condition?.isUrlFilterCaseSensitive === true,
        ...(hasRegexSubstitution ? { requireCapturing: true } : {})
      };
      const supported = regexSubstitutionSupported && methodSupported && initiatorSupported &&
        (!regex || typeof dnr.isRegexSupported !== "function" ||
          (await dnr.isRegexSupported(regexOptions)).isSupported);
      if (!supported) {
        if (rule.action?.type === "allow") {
          const reason = !regexSubstitutionSupported ? "Safari regexSubstitution unavailable"
            : !methodSupported ? "Safari requestMethods unavailable"
            : !initiatorSupported ? "Safari initiatorDomains unavailable"
            : "Safari regex compiler";
          logSupportDiagnostic({ event: "dnr_rule_unsupported", id: rule.id, reason });
          return { prepared: [], reportedLimit: 0 };
        }
      } else { checked.push(rule); }
    }
    return { prepared: checked, reportedLimit: modernConditionSupport ? Math.floor(reported) : REMOVE_PARAM_DNR_OLD_SAFARI_FALLBACK_LIMIT };
  };
  const installRemoveParamDNRRules = async ({ forceReconcile = false, preloaded = null } = {}) => {
    if (!browser.declarativeNetRequest || typeof browser.declarativeNetRequest.updateDynamicRules !== "function") {
      return;
    }
    const epoch = dnrVerifyEpoch;
    const runtimeKey = getDNRRuntimeKey();
    const finishVerified = async (ver, countVer, installedRedirects) => {
      if (epoch === dnrVerifyEpoch) {
        verifiedDNRInstall = { version: ver, countVersion: countVer, installedRedirects, runtimeKey };
      }
      removeParamDNRRulesCache = null;
      removeParamDNRVersion = "";
      blockedCountDNRRulesCache = null;
      await reportRedirectDNRStatus(installedRedirects);
    };
    let storedState;
    if (preloaded && Object.hasOwn(preloaded, "storedState")) {
      storedState = preloaded.storedState;
    } else {
      const stored = await browser.storage.local.get(REMOVE_PARAM_DNR_STORAGE_KEY);
      storedState = stored && stored[REMOVE_PARAM_DNR_STORAGE_KEY];
    }
    const knownRPVersion = (verifiedDNRInstall && verifiedDNRInstall.version)
      || (storedState && typeof storedState === "object" && typeof storedState.version === "string" ? storedState.version : null);
    let rpHeader = null;
    if (preloaded && preloaded.rpResponse) {
      try {
        rpHeader = parseRemoveParamDNRHeader(preloaded.rpResponse);
      } catch {
        rpHeader = null;
      }
    }
    if (!rpHeader) rpHeader = await probeRemoveParamDNRHeader(knownRPVersion);
    let bcHeader = null;
    if (canDisplayActionCount && Number(browser.declarativeNetRequest.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES) > 0) {
      const knownCountVersion = (verifiedDNRInstall && verifiedDNRInstall.countVersion)
        || (storedState && typeof storedState === "object" && typeof storedState.countVersion === "string" ? storedState.countVersion : null);
      if (preloaded && preloaded.bcResponse) {
        try {
          bcHeader = parseBlockedCountDNRHeader(preloaded.bcResponse);
        } catch {
          bcHeader = null;
        }
      }
      if (!bcHeader) {
        bcHeader = await probeBlockedCountDNRHeader(knownCountVersion).catch(error => {
          console.warn("[wBlock] Failed to load blocked-count DNR rules:", error);
          return null;
        });
      }
    }
    if (!forceReconcile
      && verifiedDNRInstall
      && verifiedDNRInstall.runtimeKey === runtimeKey
      && verifiedDNRInstall.version === rpHeader.version
      && storedState && typeof storedState === "object" && storedState.version === rpHeader.version
      && (!bcHeader || verifiedDNRInstall.countVersion === bcHeader.countVersion)) {
      await reportRedirectDNRStatus(verifiedDNRInstall.installedRedirects);
      return;
    }
    const setActionCountDisplay = enabled => browser.declarativeNetRequest.setExtensionActionOptions({
      displayActionCountAsBadgeText: enabled
    }).catch(error => console.warn("[wBlock] Failed to set action count display:", error));
    const storedMatchesHeaders = storedState && typeof storedState === "object"
      && storedState.version === rpHeader.version
      && typeof storedState.count === "number"
      && storedState.runtimeKey === runtimeKey
      && (!bcHeader || (storedState.countVersion === bcHeader.countVersion && typeof storedState.countCount === "number"));
    if (!forceReconcile
      && storedMatchesHeaders
      && rpHeader.unchanged
      && (!bcHeader || bcHeader.unchanged)
      && typeof storedState.installedRedirects === "number") {
      if (bcHeader) await setActionCountDisplay(bcHeader.enabled);
      await finishVerified(
        rpHeader.version,
        bcHeader ? bcHeader.countVersion : storedState.countVersion,
        storedState.installedRedirects
      );
      return;
    }
    const dynamicRules = typeof browser.declarativeNetRequest.getDynamicRules === "function"
      ? await browser.declarativeNetRequest.getDynamicRules()
      : [];
    const trackedRules = dynamicRules.filter(rule => rule && rule.id >= rpHeader.ruleIdBase && rule.id < rpHeader.ruleIdLimit);
    const trackedCountRules = dynamicRules.filter(rule => rule && rule.id >= BLOCKED_COUNT_DNR_ID_BASE && rule.id < BLOCKED_COUNT_DNR_ID_LIMIT);
    if (storedMatchesHeaders
      && trackedRules.length === storedState.count
      && (!bcHeader || trackedCountRules.length === storedState.countCount)) {
      if (bcHeader) await setActionCountDisplay(bcHeader.enabled);
      const installedRedirects = countExtensionPathRedirects(trackedRules);
      if (storedState.installedRedirects !== installedRedirects) {
        await browser.storage.local.set({
          [REMOVE_PARAM_DNR_STORAGE_KEY]: { ...storedState, installedRedirects }
        }).catch(() => {});
      }
      await finishVerified(rpHeader.version, bcHeader ? bcHeader.countVersion : storedState.countVersion, installedRedirects);
      return;
    }
    const loaded = await loadRemoveParamDNRRules(rpHeader);
    const { version, ruleIdBase, ruleIdLimit, rules } = loaded;
    const unrelatedDynamicCount = Math.max(0, dynamicRules.length - trackedRules.length - trackedCountRules.length);
    const sessionRules = typeof browser.declarativeNetRequest.getSessionRules === "function"
      ? await browser.declarativeNetRequest.getSessionRules()
      : [];
    const { prepared, reportedLimit } = await prepareRemoveParamRulesForRuntime(rules);
    const availableCapacity = Math.max(0, Math.min(
      ruleIdLimit - ruleIdBase,
      reportedLimit - unrelatedDynamicCount - sessionRules.length
    ));
    const protectiveRules = prepared.filter(rule => rule && rule.action && rule.action.type === "allow");
    const redirectRules = prepared.filter(rule => !rule || !rule.action || rule.action.type !== "allow");
    // Resource replacements, URL transforms, and generic cleaning survive before
    // narrowly scoped rules. Keep every exception, and budget WebKit's expanded content rules too.
    const rank = rule => (rule.action?.redirect?.extensionPath || typeof rule.action?.redirect?.regexSubstitution === "string") ? 2 :
      (!rule.condition?.domains && !rule.condition?.requestDomains &&
       (!rule.condition?.urlFilter || rule.condition.urlFilter.startsWith("^")) ? 1 : 0);
    redirectRules.sort((a, b) => rank(b) - rank(a));
    let translatedBudget = DNR_TRANSLATED_RULE_BUDGET - sessionRules.reduce((n, r) => n + translatedRuleCost(r), 0);
    let byteBudget = 8 * 1024 * 1024; // Our memory budget, not a Safari per-rule limit.
    let installRules = [];
    const utf8Encoder = new TextEncoder();
    for (const rule of protectiveRules.concat(redirectRules)) {
      const cost = translatedRuleCost(rule), bytes = utf8Encoder.encode(JSON.stringify(rule)).length;
      if (installRules.length >= availableCapacity || cost > translatedBudget || bytes > byteBudget) {
        if (rule.action?.type === "allow") { installRules = []; break; }
        continue;
      }
      installRules.push(rule); translatedBudget -= cost; byteBudget -= bytes;
    }
    // The count needs Safari 16.4's action count and modern rule conditions.
    // A failed load keeps whatever counting rules are already installed.
    let blockedCount = null;
    if (bcHeader) {
      blockedCount = await loadBlockedCountDNRRules(bcHeader).catch(error => {
        console.warn("[wBlock] Failed to load blocked-count DNR rules:", error);
        return null;
      });
    }
    // Dropping counting rules only lowers the count, so they get what is left
    // of both the dynamic-rule quota and WebKit's compiled-rule budget.
    // WebKit's quota check counts the installed dynamic rules twice (current
    // plus updated), so the counting rules may only fill the quota minus
    // twice the others; that keeps every step below within the check.
    const otherDynamicCount = unrelatedDynamicCount + installRules.length;
    const countCapacity = Math.max(0, reportedLimit - sessionRules.length - 2 * otherDynamicCount - 100);
    let translatedRemaining = DNR_TRANSLATED_RULE_BUDGET
      - installRules.concat(sessionRules, dynamicRules.filter(rule => rule && !(rule.id >= ruleIdBase && rule.id < ruleIdLimit)
        && !(rule.id >= BLOCKED_COUNT_DNR_ID_BASE && rule.id < BLOCKED_COUNT_DNR_ID_LIMIT)))
        .reduce((sum, rule) => sum + translatedRuleCost(rule), 0);
    let installCountRules = !blockedCount ? trackedCountRules : [];
    if (blockedCount && blockedCount.enabled) {
      // Allows carry the filter-list exceptions. Without all of them a copy
      // could block what the content blockers allow, so then copy nothing.
      const allows = blockedCount.rules.filter(rule => rule && rule.action && rule.action.type === "allow");
      const allowCost = allows.reduce((sum, rule) => sum + translatedRuleCost(rule), 0);
      if (allows.length <= countCapacity && allowCost <= translatedRemaining) {
        installCountRules = allows.slice();
        translatedRemaining -= allowCost;
        for (const rule of blockedCount.rules) {
          if (installCountRules.length >= countCapacity) break;
          if (!rule || !rule.action || rule.action.type === "allow") continue;
          const cost = translatedRuleCost(rule);
          if (cost > translatedRemaining) continue;
          translatedRemaining -= cost;
          installCountRules.push(rule);
        }
      }
    }
    const countVersion = blockedCount ? `${blockedCount.enabled}:${blockedCount.version}` : null;
    const removeParamCurrent = storedState && typeof storedState === "object"
      && storedState.version === version
      && storedState.count === installRules.length
      && trackedRules.length === installRules.length;
    const countCurrent = !blockedCount || (storedState && typeof storedState === "object"
      && storedState.countVersion === countVersion
      && storedState.countCount === installCountRules.length
      && trackedCountRules.length === installCountRules.length);
    if (blockedCount) await setActionCountDisplay(blockedCount.enabled);
    if (removeParamCurrent && countCurrent) {
      const installedRedirects = countExtensionPathRedirects(trackedRules);
      if (storedState && (storedState.runtimeKey !== runtimeKey || storedState.installedRedirects !== installedRedirects)) {
        await browser.storage.local.set({
          [REMOVE_PARAM_DNR_STORAGE_KEY]: { ...storedState, runtimeKey, installedRedirects }
        });
      }
      await finishVerified(version, blockedCount ? countVersion : storedState && storedState.countVersion, installedRedirects);
      return;
    }
    verifiedDNRInstall = null;
    // Counting rules come off first and go back on last: with them
    // installed, WebKit's doubled quota check would reject the removeparam
    // swap. Only the count is briefly missing in between.
    const replaceCountRules = !countCurrent || (!removeParamCurrent && trackedCountRules.length > 0);
    if (replaceCountRules && trackedCountRules.length > 0) {
      await browser.declarativeNetRequest.updateDynamicRules({
        removeRuleIds: trackedCountRules.map(rule => rule.id)
      });
    }
    if (!removeParamCurrent) {
      // One API call is one atomic ruleset replacement: validation/quota failure
      // leaves the previous complete set installed instead of a partial prefix.
      for (;;) {
        try {
          await browser.declarativeNetRequest.updateDynamicRules({
            removeRuleIds: trackedRules.map(rule => rule.id), addRules: installRules
          });
          break;
        } catch (error) {
          const message = String(error?.message || error);
          const id = Number(message.match(/rule with id (\d+)/i)?.[1]);
          const rejected = installRules.find(rule => rule.id === id);
          if (rejected) {
            logSupportDiagnostic({ event: "dnr_rule_rejected", id, error: message });
            // Removing a protection would widen every redirect beneath it.
            installRules = rejected.action?.type === "allow" ? [] : installRules.filter(rule => rule.id !== id);
          } else if (/quota|limit|maximum|too many|compiled rule/i.test(message) && installRules.length) {
            const allows = installRules.filter(rule => rule.action?.type === "allow");
            const redirects = installRules.filter(rule => rule.action?.type !== "allow");
            installRules = redirects.length ? allows.concat(redirects.slice(0, Math.floor(redirects.length / 2))) : [];
            logSupportDiagnostic({ event: "dnr_budget_reduced", count: installRules.length, error: message });
          } else { throw error; }
        }
      }
    }
    if (replaceCountRules && installCountRules.length > 0) {
      await browser.declarativeNetRequest.updateDynamicRules({ addRules: installCountRules });
    }
    const actual = (await browser.declarativeNetRequest.getDynamicRules())
      .filter(rule => rule.id >= ruleIdBase && rule.id < ruleIdLimit);
    const expectedIDs = new Set(installRules.map(rule => rule.id));
    if (actual.length !== expectedIDs.size || actual.some(rule => !expectedIDs.has(rule.id))) {
      throw new Error(`Safari installed ${actual.length} removeparam rules; expected ${expectedIDs.size}`);
    }
    const persistedCountVersion = countVersion !== null ? countVersion : storedState && storedState.countVersion;
    const installedRedirects = countExtensionPathRedirects(installRules);
    await browser.storage.local.set({
      [REMOVE_PARAM_DNR_STORAGE_KEY]: {
        version,
        count: installRules.length,
        countVersion: persistedCountVersion,
        countCount: installCountRules.length,
        runtimeKey,
        installedRedirects
      }
    });
    await finishVerified(version, persistedCountVersion, installedRedirects);
  };
  const runRemoveParamDNRInstall = options => installRemoveParamDNRRules(options).catch(error => {
    const errorMessage = String(error && error.message || error);
    console.error(`[wBlock] Failed to install removeparam DNR rules: ${errorMessage}`, error);
    logSupportDiagnostic({ event: "dnr_install_failed", error: errorMessage });
  }).finally(() => {
    removeParamDNRRulesCache = null;
    removeParamDNRVersion = "";
    blockedCountDNRRulesCache = null;
  });
  const scheduleInstallRemoveParamDNRRules = (force = false, { reconcile = false, preloaded = null } = {}) => {
    const now = Date.now();
    if (!force && !reconcile && !preloaded && now - lastRemoveParamDNRCheck < REMOVE_PARAM_DNR_CHECK_INTERVAL_MS) {
      return removeParamDNRInstallPromise || Promise.resolve();
    }
    lastRemoveParamDNRCheck = now;
    if (reconcile) removeParamDNRInstallReconcile = true;
    if (removeParamDNRInstallPromise) {
      if (force || reconcile) removeParamDNRInstallRerun = true;
      return removeParamDNRInstallPromise;
    }
    let pendingPreloaded = preloaded;
    removeParamDNRInstallPromise = (async () => {
      do {
        const dnrEpoch = dnrVerifyEpoch;
        const preloadedData = pendingPreloaded ? await pendingPreloaded : null;
        pendingPreloaded = null;
        removeParamDNRInstallRerun = false;
        const forceReconcile = removeParamDNRInstallReconcile;
        removeParamDNRInstallReconcile = false;
        await runRemoveParamDNRInstall({
          forceReconcile,
          preloaded: dnrEpoch === dnrVerifyEpoch ? preloadedData : null
        });
      } while (removeParamDNRInstallRerun);
    })().finally(() => {
      removeParamDNRInstallPromise = null;
    });
    return removeParamDNRInstallPromise;
  };
  const resetSyncCachesAndResync = () => {
    clearDocumentStartSessionCache();
    gpcSyncEpoch += 1;
    dnrVerifyEpoch += 1;
    dynamicScriptsSyncEpoch += 1;
    dynamicMutationEpoch += 1;
    lastSyncedGPCEnabled = null;
    lastGPCSync = 0;
    noAutoplayLoaded = null;
    lastNoAutoplaySync = 0;
    lastDynamicScriptsSync = 0;
    lastSyncedDynamicScriptsSignature = null;
    zapperAllUrlsFallbackKey = null;
    lastPersistedZapperHasRules = null;
    lastPersistedUserScriptsActive = null;
    lastPersistedWarmFilterStateKey = null;
    sawPausedBlocking = false;
    pendingZapperHosts.clear();
    warmScriptletRegistry.reset();
    warmProceduralRegistry.reset();
    verifiedDNRInstall = null;
    scheduleInstallRemoveParamDNRRules(true, { reconcile: true });
    syncNoAutoplayScripts(true);
    syncGlobalPrivacyControl();
    syncDynamicContentScripts(true);
  };
  if (browser.runtime.onInstalled) {
    browser.runtime.onInstalled.addListener(resetSyncCachesAndResync);
  }
  if (browser.runtime.onStartup) {
    browser.runtime.onStartup.addListener(resetSyncCachesAndResync);
  }
  // Right-click "Zap Element". Safari exposes contextMenus on macOS only, so
  // the guard leaves iOS without a menu and without errors.
  const zapContextMenus = browser.contextMenus ?? browser.menus;
  if (zapContextMenus) {
    const ZAP_MENU_ID = "wblock-zap-element";
    // Rebuilt on every background start, since the background is non-persistent.
    Promise.resolve(zapContextMenus.removeAll()).then(() => zapContextMenus.create({
      id: ZAP_MENU_ID,
      title: browser.i18n.getMessage("context_menu_zap_element") || "Zap Element",
      contexts: ["page", "selection", "link", "image", "video", "audio", "frame"],
      documentUrlPatterns: ["http://*/*", "https://*/*"],
    })).catch((error) => console.warn("[wBlock] Zap Element menu setup failed:", error));
    zapContextMenus.onClicked.addListener(async (info, tab) => {
      if (info.menuItemId !== ZAP_MENU_ID || !tab || typeof tab.id !== "number") return;
      if (isCloudflareChallengeURL(info.frameUrl) || isCloudflareChallengeURL(tab.url)) return;
      const frameId = typeof info.frameId === "number" ? info.frameId : 0;
      if (browser.scripting && typeof browser.scripting.executeScript === "function") {
        await browser.scripting.executeScript({
          target: { tabId: tab.id, frameIds: [frameId] },
          files: ["zapper-content.js", "zapper-picker.js"],
          injectImmediately: true,
        }).catch(() => {});
      }
      browser.tabs.sendMessage(tab.id, {
        type: "wblock:zapper:activate",
        temporary: false,
        fromContextMenu: true,
      }, { frameId }).catch(() => {});
    });
  }
  /**
   * Warm up the native host as soon as the background page starts so the
   * extension process spawns and the filter engine is deserialized before
   * the first real page request needs it. Runs after hydration so a fresh
   * native engineTimestamp can validate (or drop) the restored cache.
   */
  const warmUpNativeHost = async () => {
    if (realPageNativeRequestStarted) return;
    try {
      await requestConfigurationCoalesced({}, NATIVE_WARMUP_URL, undefined);
    } catch (error) {
      console.warn("[wBlock] Native host warm-up failed:", error);
    }
  };
  const syncExtensionStartupState = () => {
    const includeBlockedCount = canDisplayActionCount
      && Number(browser.declarativeNetRequest?.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES) > 0;

    const startupFetch = (async () => {
      const storage = browser.storage?.local?.get
        ? await browser.storage.local.get([
          REMOVE_PARAM_DNR_STORAGE_KEY,
          SEARCH_REDIRECTS_STORAGE_KEY,
          ZAPPER_HAS_RULES_CACHE_KEY,
          USERSCRIPTS_ACTIVE_CACHE_KEY,
          WARM_FILTER_STATE_CACHE_KEY,
          NO_AUTOPLAY_ENABLED_KEY,
          NO_AUTOPLAY_NATIVE_MIGRATED_KEY
        ]).catch(() => ({}))
        : {};
      if (Array.isArray(storage?.[SEARCH_REDIRECTS_STORAGE_KEY]) && compiledSearchRedirects === null) {
        compiledSearchRedirects = compileSearchRedirects(storage[SEARCH_REDIRECTS_STORAGE_KEY]);
      }
      const storedDNRState = storage?.[REMOVE_PARAM_DNR_STORAGE_KEY];
      const knownRPVersion = storedDNRState && typeof storedDNRState === "object"
        && typeof storedDNRState.version === "string"
        ? storedDNRState.version
        : null;
      const knownBCVersion = includeBlockedCount
        && storedDNRState && typeof storedDNRState === "object"
        && typeof storedDNRState.countVersion === "string"
        ? storedDNRState.countVersion
        : null;
      const raw = await sendPriorityNativeMessage({
        action: "getExtensionStartupState",
        includeBlockedCount,
        removeParamLimit: REMOVE_PARAM_DNR_CHUNK_SIZE,
        blockedCountLimit: BLOCKED_COUNT_DNR_CHUNK_SIZE,
        ...(knownRPVersion ? { knownRemoveParamVersion: knownRPVersion } : {}),
        ...(knownBCVersion ? { knownBlockedCountVersion: knownBCVersion } : {})
      }).catch(() => null);
      const valid = raw && raw.ok === true
        && raw.dynamicScripts && typeof raw.dynamicScripts === "object"
        && raw.noAutoplay && typeof raw.noAutoplay === "object"
        && raw.globalPrivacyControl && typeof raw.globalPrivacyControl === "object"
        && raw.removeParamDNR && typeof raw.removeParamDNR === "object";
      if (valid && Array.isArray(raw.searchRedirects)) {
        updateSearchRedirects(raw.searchRedirects);
      }
      return {
        storage,
        storedDNRState,
        response: valid ? raw : null
      };
    })();

    scheduleInstallRemoveParamDNRRules(true, {
      preloaded: startupFetch.then(({ storedDNRState, response }) => ({
        storedState: storedDNRState,
        rpResponse: response ? response.removeParamDNR : null,
        bcResponse: response && includeBlockedCount ? response.blockedCountDNR : null
      }))
    });
    syncNoAutoplayScripts(false, startupFetch.then(({ storage, response }) => ({
      storage,
      response: response ? response.noAutoplay : null
    })));
    syncGlobalPrivacyControl(startupFetch.then(({ response }) => (response ? response.globalPrivacyControl : null)));
    syncDynamicContentScripts(false, startupFetch.then(({ storage, response }) => ({
      storedZapperHasRules: typeof storage?.[ZAPPER_HAS_RULES_CACHE_KEY] === "boolean"
        ? storage[ZAPPER_HAS_RULES_CACHE_KEY]
        : undefined,
      storedUserScriptsActive: typeof storage?.[USERSCRIPTS_ACTIVE_CACHE_KEY] === "boolean"
        ? storage[USERSCRIPTS_ACTIVE_CACHE_KEY]
        : undefined,
      storedWarmFilterStateKey: typeof storage?.[WARM_FILTER_STATE_CACHE_KEY] === "string"
        ? storage[WARM_FILTER_STATE_CACHE_KEY]
        : undefined,
      response: response ? response.dynamicScripts : null
    })));
  };
  configCacheHydration.then(warmUpNativeHost);
  refreshActionStateForActiveTabs();
  // Start handling messages from content scripts.
  syncExtensionStartupState();
  browser.runtime.onMessage.addListener((request, sender, sendResponse) => {
    if (request && request.type === MessageType.InitContentScript) {
      realPageNativeRequestStarted = true;
      if (sender && sender.frameId === 0 && sender.tab && typeof sender.tab.id === "number" && sender.url) {
        void maybeRedirectSearchTab(sender.tab.id, sender.url);
      }
    }
    scheduleInstallRemoveParamDNRRules(false);
    syncNoAutoplayScripts();
    syncGlobalPrivacyControl();
    syncDynamicContentScripts();
    if (!canRegisterNoAutoplay && request && request.type === MessageType.InitContentScript
      && sender && sender.tab && typeof sender.tab.id === "number" && Number.isSafeInteger(sender.frameId)
      && !isCloudflareChallengeURL(sender.url)) {
      isNoAutoplayActive().then(active => {
        if (active) injectNoAutoplay({ tabId: sender.tab.id, frameIds: [sender.frameId] });
      }, () => {});
      dynamicScriptsSync.then(() => {
        const target = { tabId: sender.tab.id, frameIds: [sender.frameId] };
        if (userScriptsActiveState === true) void injectUserScripts(target);
        if (zapperActiveState && (
          !Array.isArray(zapperActiveHostsState)
          || zapperActiveHostsState.length === 0
          || zapperActiveHostsState.length > ZAPPER_MAX_EXPLICIT_HOSTS
          || zapperMatchesForHosts(zapperActiveHostsState).includes("<all_urls>")
          || zapperHostMatchesUrl(sender.url, zapperActiveHostsState)
        )) {
          void injectZapperContent(target);
        }
      }, () => {});
    }
    // Keep Safari's response channel open until the native request finishes.
    Promise.resolve().then(() => handleMessages(request, sender)).then(sendResponse, error => {
      sendResponse({ ok: false, error: String(error && error.message ? error.message : error) });
    });
    return true;
  });
})(browser);
