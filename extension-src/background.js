(function (browser) {
  'use strict';

  const MessageType = { InitContentScript: "InitContentScript" };
  let engineTimestamp = 0;
  let configurationGeneration = 0;
  const CSS_RULES_PER_INSERT = 1000;
  const errMsg = error => String(error?.message ? error.message : error);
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
      return { id: `${prefix}${parsed.protocol.slice(0, -1)}-${parsed.hostname}`, match: `${parsed.protocol}//${parsed.hostname}/*` };
    } catch (_) {
      return null;
    }
  };
  const createWarmOriginRegistry = ({ prefix, limit = WARM_ORIGIN_LIMIT, registerSpec, isStale = () => false }) => {
    const entries = new Map();
    let hydrated = false;
    let pendingOps = 0;
    let queue = Promise.resolve();
    const hydrate = async () => {
      if (hydrated) return;
      if (typeof browser.scripting?.getRegisteredContentScripts === 'function') {
        const scripts = await browser.scripting.getRegisteredContentScripts().catch(() => []);
        const staleIds = [];
        for (const script of scripts || []) {
          if (script && typeof script.id === 'string' && script.id.startsWith(prefix)) {
            if (isStale(script)) staleIds.push(script.id);
            else entries.set(script.id, Array.isArray(script.js) ? script.js.join('\0') : '');
          }
        }
        if (staleIds.length > 0) await browser.scripting.unregisterContentScripts?.({ ids: staleIds }).catch(() => {});
      }
      hydrated = true;
    };
    return {
      sync(url, js) {
        if (typeof browser.scripting?.registerContentScripts !== 'function') return null;
        const target = warmOriginFromUrl(url, prefix);
        if (!target) return null;
        const { id, match } = target;
        const signature = js.join('\0');
        if (hydrated && (entries.get(id) === signature || (js.length === 0 && !entries.has(id)))) return null;
        pendingOps += 1;
        queue = queue.then(async () => {
          await hydrate();
          if (entries.get(id) === signature || (js.length === 0 && !entries.has(id))) return;
          if (js.length === 0) {
            entries.delete(id);
            await browser.scripting.unregisterContentScripts({ ids: [id] }).catch(() => {});
            return;
          }
          const existing = await browser.scripting.getRegisteredContentScripts({ ids: [id] }).catch(() => []);
          if (existing.length > 0) await browser.scripting.unregisterContentScripts({ ids: [id] }).catch(() => {});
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
        if (typeof browser.scripting?.unregisterContentScripts !== 'function') return Promise.resolve();
        if (hydrated && entries.size === 0 && pendingOps === 0) return queue;
        pendingOps += 1;
        queue = queue.then(async () => {
          let ids = [];
          if (hydrated) {
            ids = [...entries.keys()];
          } else if (typeof browser.scripting.getRegisteredContentScripts === 'function') {
            const scripts = await browser.scripting.getRegisteredContentScripts().catch(() => []);
            ids = (scripts || []).map(s => s?.id).filter(id => typeof id === 'string' && id.startsWith(prefix));
            hydrated = true;
          }
          entries.clear();
          if (ids.length > 0) await browser.scripting.unregisterContentScripts({ ids }).catch(() => {});
        }).catch(() => {}).finally(() => { pendingOps -= 1; });
        return queue;
      },
      reset() { entries.clear(); hydrated = false; }
    };
  };
  const registerWithFallbacks = async (spec, variants) => {
    for (let i = 0; i < variants.length; i += 1) {
      try {
        await browser.scripting.registerContentScripts([{ ...spec, ...variants[i] }]);
        return;
      } catch (err) {
        if (i === variants.length - 1) throw err;
      }
    }
  };
  const warmScriptletRegistry = createWarmOriginRegistry({
    prefix: WARM_SCRIPTLET_PREFIX,
    isStale: script => script.allFrames === true,
    registerSpec: (id, match, js) => registerWithFallbacks(
      { id, matches: [match], excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES, js, runAt: 'document_start', world: 'MAIN', allFrames: false },
      [{ persistAcrossSessions: true }, { persistAcrossSessions: false }]
    )
  });
  const syncWarmScriptlets = (url, uboCalls) => {
    const names = [...new Set(uboCalls.map(([name]) => name).filter(name => typeof name === 'string' && name && !name.startsWith('trusted-')))];
    return warmScriptletRegistry.sync(url, names.length > 0 ? ['early/warm-scriptlets.js', ...names.map(name => `scriptlets/${name}.js`)] : []);
  };
  const clearWarmScriptlets = () => warmScriptletRegistry.clear();
  const warmProceduralRegistry = createWarmOriginRegistry({
    prefix: WARM_PROCEDURAL_PREFIX,
    registerSpec: (id, match, js) => registerWithFallbacks(
      { id, matches: [match], excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES, js, runAt: 'document_start', allFrames: true, persistAcrossSessions: false },
      [{ matchAboutBlank: true, matchOriginAsFallback: true }, { matchAboutBlank: true }, {}]
    )
  });
  const syncWarmProcedural = (url, isolatedFilters) => {
    warmProceduralRegistry.sync(url, Array.isArray(isolatedFilters) && isolatedFilters.length > 0 ? ['procedural.js'] : []);
  };
  const clearWarmProcedural = () => warmProceduralRegistry.clear();
  const clearWarmCaches = () => { void clearWarmScriptlets(); void clearWarmProcedural(); };
  const httpOrigin = value => {
    if (typeof value !== 'string') return null;
    try {
      const parsed = new URL(value);
      return (parsed.protocol === 'http:' || parsed.protocol === 'https:') && parsed.hostname ? parsed.origin : null;
    } catch (_) {
      return null;
    }
  };
  const frameLeftOrigin = async (target, expectedOrigin) => {
    if (!expectedOrigin) return false;
    return (await executeInFrame({ target, func: () => { try { return String(location.origin || ''); } catch (_) { return ''; } } }))?.result !== expectedOrigin;
  };
  // Queues scriptlet calls in MAIN world for scriptlets/*.js right after; must not close over outer scope.
  // Returns a newline-delimited string so polluted page Array/Object prototypes cannot break Safari result serialization.
  const queueScriptletCalls = (calls, expectedOrigin, warm) => {
    try {
      if (expectedOrigin && location.origin !== expectedOrigin) return '';
      if (warm === null) {
        try { if (localStorage.getItem('__wblock_scriptlets_v1') !== null) localStorage.removeItem('__wblock_scriptlets_v1'); } catch (_) {}
      } else if (warm && Array.isArray(warm.calls)) {
        try { localStorage.setItem('__wblock_scriptlets_v1', JSON.stringify(warm)); } catch (_) {}
      }
      const ran = globalThis[Symbol.for('wbe.warmScriptletKeys')];
      const queue = globalThis.__wbeScriptletCalls || (globalThis.__wbeScriptletCalls = {});
      // Safari lists uncaught errors thrown from an extension's file under its errors. Functions injected
      // from here have no file, so scriptlets that abort a call return `mark` and this throws for them.
      const throwOnMark = (trap, mark) => (target, a, b) => {
        const result = trap(target, a, b);
        if (result === mark) throw new ReferenceError();
        return result;
      };
      const needed = [];
      for (const call of calls) {
        if (ran) { try { if (ran.has(JSON.stringify(call))) continue; } catch (_) {} }
        const [name, ...args] = call;
        const pending = queue[name] || (queue[name] = []);
        if (!pending.some(item => item.length === args.length && item.every((value, i) => value === args[i]))) pending.push(args);
        pending.throwOnMark = throwOnMark;
        if (!needed.includes(name)) needed.push(name);
      }
      return needed.join('\n');
    } catch (_) {
      return '';
    }
  };
  // AdGuard-syntax rules arrive as `adg:<name>`, raw `#%#` scripts as `adg:js`.
  const ADGUARD_PREFIX = 'adg:';
  let adguardScriptlets;
  const loadAdguardScriptlets = () => adguardScriptlets || (adguardScriptlets = import('./scriptlets/adguard.js')
    .then(() => globalThis.wbeAdguardScriptlets || null)
    .catch(error => { logError('[wBlock] Failed to load AdGuard scriptlets', error); return null; }));
  // Runs as an injected MAIN-world function; must not close over outer scope.
  const runPageScript = (code, expectedOrigin) => {
    try {
      if (expectedOrigin && location.origin !== expectedOrigin) return false;
      const parent = document.head || document.documentElement;
      if (!parent) return false;
      const key = Symbol.for('wBlock.pageScriptPolicy');
      let policy = window[key];
      if (policy === undefined) {
        try {
          policy = window.trustedTypes ? window.trustedTypes.createPolicy('wblock-scripts', { createScript: text => text }) : null;
        } catch (_) {
          policy = null;
        }
        try { Object.defineProperty(window, key, { value: policy }); } catch (_) {}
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
  const runAdguardCalls = async (target, calls, expectedOrigin) => {
    const library = calls.some(([name]) => name !== 'adg:js') ? await loadAdguardScriptlets() : null;
    return Promise.all(calls.map(async ([prefixed, ...args]) => {
      const name = prefixed.slice(ADGUARD_PREFIX.length);
      if (name === 'js') return executeInFrame({ target, world: 'MAIN', injectImmediately: true, func: runPageScript, args: [args[0], expectedOrigin || ''] });
      const func = library && library.getScriptletFunction(name);
      if (!func || await frameLeftOrigin(target, expectedOrigin)) return undefined;
      return executeInFrame({ target, world: 'MAIN', injectImmediately: true, func, args: [{ name, args, engine: 'extension', version: '', verbose: false }, args] });
    }));
  };
  const runScriptlets = async (target, calls, url, config = null, incognito = false) => {
    const adguard = calls.filter(([name]) => name.startsWith(ADGUARD_PREFIX));
    const ubo = adguard.length > 0 ? calls.filter(([name]) => !name.startsWith(ADGUARD_PREFIX)) : calls;
    const expectedOrigin = httpOrigin(url) || '';
    const isTopFrame = Array.isArray(target?.frameIds) && target.frameIds.length === 1 && target.frameIds[0] === 0;
    const hostWide = config?.scriptlets_host_wide === true;
    const warmSource = Array.isArray(config?.scriptlets) ? config.scriptlets : calls;
    const genericSet = config?.generic_scriptlets?.length ? new Set(config.generic_scriptlets) : null;
    const warmCalls = isTopFrame && !incognito
      ? warmSource.filter(([name], i) => typeof name === 'string' && name && !name.startsWith(ADGUARD_PREFIX) && !name.startsWith('trusted-') && !genericSet?.has(i))
      : [];
    const warmRegistration = isTopFrame && !incognito && url ? syncWarmScriptlets(url, warmCalls) : null;
    const pending = adguard.map(async call => ((await runAdguardCalls(target, [call], expectedOrigin))[0] ? [] : [call]));
    if (ubo.length > 0) {
      const warm = isTopFrame && !incognito
        ? (warmCalls.length > 0 ? { exp: Date.now() + WARM_SCRIPTLET_LEASE_MS, url: url || '', hostWide: hostWide === true, calls: warmCalls } : null)
        : undefined;
      const queued = await executeInFrame({ target, world: 'MAIN', injectImmediately: true, func: queueScriptletCalls, args: warm === undefined ? [ubo, expectedOrigin] : [ubo, expectedOrigin, warm] });
      if (!queued) pending.push(ubo);
      else {
        const requested = [...new Set(ubo.map(([name]) => name))];
        const queuedNames = typeof queued.result === 'string'
          ? (queued.result ? queued.result.split('\n') : [])
          : (Array.isArray(queued.result) ? queued.result : null);
        const names = queuedNames ? requested.filter(name => queuedNames.includes(name)) : requested;
        // Ensure dynamic document_start registration finishes before any *-reload scriptlet reloads.
        if (warmRegistration && names.some(name => name.endsWith('-reload'))) await warmRegistration;
        if (names.length > 0) {
          const batched = await executeInFrame({ target, world: 'MAIN', injectImmediately: true, files: names.map(name => `scriptlets/${name}.js`) });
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
  // Safari's error summary shows only the first console argument, so fold args into one string.
  const formatLogValue = value => {
    if (value instanceof Error) return value.stack || value.message || String(value);
    if (typeof value === 'string') return value;
    try { return JSON.stringify(value); } catch { return String(value); }
  };
  const logError = (...args) => console.error(args.map(formatLogValue).join(' '));
  const SKIPPED_TARGET_PATTERNS = ['permission', 'not allowed', 'denied', 'cannot access', 'not granted', 'not permitted', 'does not have access', 'not found', 'invalid frame'];
  const isSkippedTarget = error => {
    const message = String((error && error.message) || error || '').toLowerCase();
    return SKIPPED_TARGET_PATTERNS.some(pattern => message.includes(pattern));
  };
  const executeInFrame = async injection => {
    let results;
    try {
      results = await browser.scripting.executeScript(injection);
    } catch (error) {
      if (!isSkippedTarget(error)) logError('[wBlock] Failed to execute script in target', injection.target, 'error', error);
      return;
    }
    if (results?.[0]?.error) {
      if (!isSkippedTarget(results[0].error)) logError('[wBlock] Failed to execute script in target', injection.target, 'error', results[0].error);
      return;
    }
    return results?.[0];
  };
  // Marker lands in the last CSS chunk so bfcache restores can check whether sheets survived (sync with content.js).
  const FRAME_STYLES_MARKER = ':root { --wblock-frame-styles: 1 !important; }';
  const insertFrameStyles = async (target, configuration, expectedOrigin = null) => {
    const rules = [...(configuration.styles || []), ...(configuration.css || []).map(selector => `${selector} { display: none !important; }`)];
    if (rules.length === 0) return { state: "empty" };
    if (await frameLeftOrigin(target, expectedOrigin)) return { state: "stale" };
    rules.push(FRAME_STYLES_MARKER);
    try {
      for (let i = 0; i < rules.length; i += CSS_RULES_PER_INSERT) {
        await browser.scripting.insertCSS({ target, origin: 'USER', css: rules.slice(i, i + CSS_RULES_PER_INSERT).join('\n') });
      }
    } catch (error) {
      if (isSkippedTarget(error)) return { state: "skipped" };
      logError('[wBlock] Failed to insert styles in target', target, 'error', error);
      return { state: "error", error: errMsg(error) };
    }
    return { state: "applied" };
  };
  const MAIN_PROCEDURAL_RE = /"type"\s*:\s*"matches-(?:prop|property)"/;
  const partitionProcedural = rules => {
    const isolated = [], main = [];
    for (const rule of rules || []) (MAIN_PROCEDURAL_RE.test(rule) ? main : isolated).push(rule);
    return { isolated, main };
  };
  const applyProceduralInWorld = (filters, expectedOrigin) => {
    if (expectedOrigin && location.origin !== expectedOrigin) return true;
    if (!globalThis.wbeProcedural) return false;
    try { globalThis.wbeProcedural.apply(filters); } catch (_) {}
    return true;
  };
  const applyProcedural = async (target, procedural, expectedOrigin = null) => {
    const { isolated, main } = Array.isArray(procedural) ? partitionProcedural(procedural) : procedural;
    const origin = expectedOrigin || '';
    const jobs = [['ISOLATED', isolated], ['MAIN', main]]
      .filter(([, filters]) => filters.length > 0)
      .map(async ([world, filters]) => {
        if ((await executeInFrame({ target, world, func: applyProceduralInWorld, args: [filters, origin] }))?.result) return true;
        if (!await executeInFrame({ target, world, files: ['procedural.js'], injectImmediately: true })) return false;
        return (await executeInFrame({ target, world, func: applyProceduralInWorld, args: [filters, origin] }))?.result === true;
      });
    return (await Promise.all(jobs)).every(Boolean);
  };
  const applyConfiguration = (tabId, frameId, configuration, url, incognito = false) => {
    const target = { tabId, frameIds: [frameId] };
    const expectedOrigin = httpOrigin(url);
    const procedural = configuration.procedural || [];
    const partitioned = partitionProcedural(procedural);
    if (frameId === 0 && !incognito && url) syncWarmProcedural(url, partitioned.isolated);
    const pending = [
      runScriptlets(target, configuration.scriptlets || [], url, configuration, incognito)
    ];
    // WebKit insertCSS with non-zero frameIds leaks user stylesheets into the top frame (WebKit bug 262491),
    // defeating top-frame #@# exceptions when third-party iframes load. Subframes apply styles in-frame instead.
    if (frameId === 0) pending.push(insertFrameStyles(target, configuration, expectedOrigin));
    if (procedural.length > 0) pending.push(applyProcedural(target, partitioned, expectedOrigin));
    return Promise.allSettled(pending).then(results => {
      for (const result of results) {
        if (result.status === 'rejected' && !isSkippedTarget(result.reason)) {
          logError('[wBlock] Failed to apply configuration in target', target, 'error', result.reason);
        }
      }
      return results[0].status === 'fulfilled' ? results[0].value : (configuration.scriptlets || []);
    });
  };
  const cache = new Map();
  const CONFIG_CACHE_LIMIT = 128;
  // Extension-origin IndexedDB stores persisted config cache and per-site zapper
  // state out of reach of content-world userscripts (which share storage.local).
  const CONFIG_CACHE_DB_NAME = "wblockConfigCache";
  const CONFIG_CACHE_STORE = "cache";
  const CONFIG_CACHE_RECORD_KEY = "topFrames";
  const ZAPPER_STATE_DB_NAME = "wblockZapperState";
  const ZAPPER_STATE_STORE = "sites";
  const ZAPPER_FALLBACK_SESSION_KEY = "__asleepFallbackSession__";
  const ZAPPER_FALLBACK_STORAGE_KEY = "wblock.zapperPendingFallback.v1";
  const CACHE_KEY_MAX_LENGTH = 8192;
  const fallbackIDBStores = new Map();
  const withIDBStore = (dbName, storeName, mode, fn, fallbackFn) => {
    if (typeof indexedDB === "undefined" || typeof indexedDB.open !== "function") {
      const key = `${dbName}:${storeName}`;
      let map = fallbackIDBStores.get(key);
      if (!map) { map = new Map(); fallbackIDBStores.set(key, map); }
      return Promise.resolve(fallbackFn ? fallbackFn(map) : undefined);
    }
    return new Promise((resolve, reject) => {
      let settled = false, db = null;
      const done = (ok, val) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (db) { try { db.close(); } catch (_) {} }
        if (ok) resolve(val); else reject(val);
      };
      const timer = setTimeout(() => done(false, new Error("IndexedDB timed out")), 1000);
      try {
        const req = indexedDB.open(dbName, 1);
        req.onupgradeneeded = () => {
          if (!req.result.objectStoreNames.contains(storeName)) req.result.createObjectStore(storeName);
        };
        req.onerror = () => done(false, req.error || new Error("IndexedDB open failed"));
        req.onsuccess = () => {
          db = req.result;
          try {
            const tx = db.transaction(storeName, mode);
            const out = fn(tx.objectStore(storeName));
            tx.oncomplete = () => done(true, out && "result" in out ? out.result : out);
            tx.onerror = tx.onabort = () => done(false, tx.error || new Error("IndexedDB tx failed"));
          } catch (err) { done(false, err); }
        };
      } catch (err) { done(false, err); }
    });
  };
  const normalizeZapperRulesList = rules => Array.from(new Set(
    (Array.isArray(rules) ? rules : []).filter(s => typeof s === "string").map(s => s.trim()).filter(Boolean)
  ));
  const normalizeZapperMeta = raw => {
    const src = raw && typeof raw === "object" ? raw : {};
    const pendingSync = Boolean(src.pendingSync);
    const num = v => (Number.isFinite(Number(v)) ? Number(v) : 0);
    return {
      pendingSync,
      pendingAdded: !pendingSync ? [] : Array.isArray(src.pendingAdded) ? normalizeZapperRulesList(src.pendingAdded) : null,
      pendingRemoved: pendingSync ? normalizeZapperRulesList(src.pendingRemoved) : [],
      lastLocalEditAt: num(src.lastLocalEditAt),
      lastSyncAt: num(src.lastSyncAt),
      disabled: src.disabled === true
    };
  };
  const pendingZapperDeltaOf = meta => (meta.pendingAdded === null ? null : { added: meta.pendingAdded, removed: meta.pendingRemoved });
  const mergeZapperDelta = (base, edit) => {
    const added = new Set(base.added), removed = new Set(base.removed);
    for (const s of edit.added || []) { removed.delete(s); added.add(s); }
    for (const s of edit.removed || []) { added.delete(s); removed.add(s); }
    return { added: [...added], removed: [...removed] };
  };
  const readZapperSiteRecord = async host => {
    const empty = { rules: [], meta: normalizeZapperMeta(null), hasRecord: false };
    if (!host) return empty;
    try {
      const raw = await withIDBStore(ZAPPER_STATE_DB_NAME, ZAPPER_STATE_STORE, "readonly", s => s.get(host), m => m.get(host));
      if (!raw || typeof raw !== "object") return empty;
      return { rules: normalizeZapperRulesList(raw.rules), meta: normalizeZapperMeta(raw.meta), hasRecord: true };
    } catch {
      return empty;
    }
  };
  const writeZapperSiteRecord = async (host, record) => {
    if (!host) return;
    const next = { rules: normalizeZapperRulesList(record.rules), meta: normalizeZapperMeta(record.meta) };
    await withIDBStore(ZAPPER_STATE_DB_NAME, ZAPPER_STATE_STORE, "readwrite", s => s.put(next, host), m => m.set(host, next)).catch(() => {});
  };
  const sameZapperSet = (a, b) => a.length === b.length && a.every(item => b.includes(item));
  const settleZapperEdit = async (host, request, response, expectedEditAt = undefined) => {
    if (!host || !response || response.ok !== true || !Array.isArray(response.rules)) return;
    const normalized = normalizeZapperRulesList(response.rules);
    const { rules: localRules, meta } = await readZapperSiteRecord(host);
    const sentDelta = Array.isArray(request?.added) || Array.isArray(request?.removed)
      ? { added: normalizeZapperRulesList(request.added), removed: normalizeZapperRulesList(request.removed) }
      : null;
    const current = pendingZapperDeltaOf(meta);
    const settled = !meta.pendingSync || (sentDelta
      ? (current !== null && sameZapperSet(current.added, sentDelta.added) && sameZapperSet(current.removed, sentDelta.removed))
      : (typeof expectedEditAt === "number" && meta.lastLocalEditAt === expectedEditAt));
    await writeZapperSiteRecord(host, {
      rules: settled ? normalized : localRules,
      meta: { ...meta, ...(settled ? { pendingSync: false, pendingAdded: [], pendingRemoved: [] } : {}), lastSyncAt: Date.now() }
    });
  };
  const flushAsleepZapperFallback = async () => {
    try {
      const session = await withIDBStore(ZAPPER_STATE_DB_NAME, ZAPPER_STATE_STORE, "readonly", s => s.get(ZAPPER_FALLBACK_SESSION_KEY), m => m.get(ZAPPER_FALLBACK_SESSION_KEY)).catch(() => null);
      if (!session || typeof session.token !== "string" || !session.token || typeof session.host !== "string" || !session.host) return;
      await withIDBStore(ZAPPER_STATE_DB_NAME, ZAPPER_STATE_STORE, "readwrite", s => s.delete(ZAPPER_FALLBACK_SESSION_KEY), m => m.delete(ZAPPER_FALLBACK_SESSION_KEY)).catch(() => {});
      const stored = await browser.storage.local.get(ZAPPER_FALLBACK_STORAGE_KEY).catch(() => null);
      const raw = stored?.[ZAPPER_FALLBACK_STORAGE_KEY];
      await browser.storage.local.remove(ZAPPER_FALLBACK_STORAGE_KEY).catch(() => {});
      if (!raw || typeof raw !== "object" || raw.token !== session.token || raw.hostname !== session.host) return;
      const added = normalizeZapperRulesList(raw.added).filter(isSafeZapperSelector);
      const removed = normalizeZapperRulesList(raw.removed).filter(isSafeZapperSelector);
      const rules = normalizeZapperRulesList(raw.rules).filter(isSafeZapperSelector);
      if (!added.length && !removed.length) return;
      const nativeReq = { action: "syncZapperRules", hostname: session.host, rules, added, removed };
      const response = await sendQueuedNativeMessage(nativeReq).catch(() => null);
      if (response?.ok === true && Array.isArray(response.rules)) await settleZapperEdit(session.host, nativeReq, response);
    } catch {}
  };
  const USERSCRIPTS_ACTIVE_CACHE_KEY = "wblock.userScriptsActive.v1";
  const WARM_FILTER_STATE_CACHE_KEY = "wblock.warmFilterState.v1";
  let lastPersistedUserScriptsActive = null;
  let lastPersistedWarmFilterStateKey = null;
  const PERSISTED_CONFIG_CACHE_SCHEMA_VERSION = 2;
  const RETIRED_STORAGE_KEYS = ["wblockConfigCacheV1", "wblockConfigCacheV2", "wblockRedirectDNRStatusReport"];
  const PERSISTED_CONFIG_CACHE_LIMIT = 40;
  const PERSIST_CONFIG_CACHE_DELAY_MS = 1000;
  let persistConfigCacheTimer = null;
  const persistConfigCache = () => {
    if (persistConfigCacheTimer !== null) return;
    const generation = configurationGeneration;
    persistConfigCacheTimer = setTimeout(async () => {
      persistConfigCacheTimer = null;
      if (generation !== configurationGeneration) return;
      try {
        // Only top frames have an empty top URL component.
        const entries = [...cache].filter(([key]) => key.endsWith("#") && key.length <= CACHE_KEY_MAX_LENGTH);
        const record = { schemaVersion: PERSISTED_CONFIG_CACHE_SCHEMA_VERSION, engineTimestamp, entries: entries.slice(-PERSISTED_CONFIG_CACHE_LIMIT) };
        await withIDBStore(CONFIG_CACHE_DB_NAME, CONFIG_CACHE_STORE, "readwrite", s => s.put(record, CONFIG_CACHE_RECORD_KEY), m => m.set(CONFIG_CACHE_RECORD_KEY, record));
      } catch (error) {
        console.warn("[wBlock] Failed to persist config cache:", error);
      }
    }, PERSIST_CONFIG_CACHE_DELAY_MS);
  };
  const clearPersistedConfigCache = () => {
    if (persistConfigCacheTimer !== null) { clearTimeout(persistConfigCacheTimer); persistConfigCacheTimer = null; }
    return withIDBStore(CONFIG_CACHE_DB_NAME, CONFIG_CACHE_STORE, "readwrite", s => s.delete(CONFIG_CACHE_RECORD_KEY), m => m.delete(CONFIG_CACHE_RECORD_KEY))
      .catch(error => console.warn("[wBlock] Failed to clear persisted config cache:", error));
  };
  const configCacheHydration = (async () => {
    const generation = configurationGeneration;
    for (const key of RETIRED_STORAGE_KEYS) browser.storage.local.remove(key).catch(() => {});
    try {
      const [stored, persisted] = await Promise.all([
        browser.storage.local.get([USERSCRIPTS_ACTIVE_CACHE_KEY, WARM_FILTER_STATE_CACHE_KEY]).catch(() => ({})),
        withIDBStore(CONFIG_CACHE_DB_NAME, CONFIG_CACHE_STORE, "readonly", s => s.get(CONFIG_CACHE_RECORD_KEY), m => m.get(CONFIG_CACHE_RECORD_KEY)).catch(() => null)
      ]);
      if (lastPersistedUserScriptsActive === null && typeof stored?.[USERSCRIPTS_ACTIVE_CACHE_KEY] === "boolean") {
        lastPersistedUserScriptsActive = stored[USERSCRIPTS_ACTIVE_CACHE_KEY];
      }
      if (lastPersistedWarmFilterStateKey === null && typeof stored?.[WARM_FILTER_STATE_CACHE_KEY] === "string") {
        lastPersistedWarmFilterStateKey = stored[WARM_FILTER_STATE_CACHE_KEY];
      }
      if (generation !== configurationGeneration) return;
      if (persisted && persisted.schemaVersion !== PERSISTED_CONFIG_CACHE_SCHEMA_VERSION) {
        await clearPersistedConfigCache();
        return;
      }
      if (!persisted || typeof persisted.engineTimestamp !== "number" || !Array.isArray(persisted.entries) || cache.size > 0 || engineTimestamp !== 0) return;
      engineTimestamp = persisted.engineTimestamp;
      for (const entry of persisted.entries.slice(-PERSISTED_CONFIG_CACHE_LIMIT)) {
        if (Array.isArray(entry) && typeof entry[0] === "string" && entry[0].length <= CACHE_KEY_MAX_LENGTH && entry[1] && typeof entry[1] === "object") {
          cache.set(entry[0], entry[1]);
        }
      }
    } catch (error) {
      console.warn("[wBlock] Failed to hydrate config cache:", error);
    }
  })();
  const broadcastTabsMessage = async payload => {
    if (typeof browser.tabs?.query !== "function") return;
    try {
      const tabs = await browser.tabs.query({});
      await Promise.all(tabs.map(tab => (typeof tab?.id === "number" ? browser.tabs.sendMessage(tab.id, payload).catch(() => {}) : Promise.resolve())));
    } catch {}
  };
  const clearDocumentStartSessionCache = () => broadcastTabsMessage({ type: "wblock:clearDocumentStartSessionCache" });
  const nativeMessageTimeoutMs = request => {
    const action = typeof request?.action === "string" ? request.action : "";
    if (action === "syncZapperRules" || action === "getZapperRules") return 3500;
    if (action === "startFilterUpdate" || action === "getFilterUpdateStatus" || action === "getBlockingState") return 10000;
    if (action === "maybeUpdateUserScripts" || action === "maybeStageFilterUpdates") return 120000;
    return 30000;
  };
  const withNativeMessageTimeout = (promise, timeoutMs, action) => {
    let timer = null;
    return Promise.race([
      Promise.resolve(promise).finally(() => { if (timer !== null) clearTimeout(timer); }),
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`Native message timed out: ${action || "unknown"}`)), timeoutMs); })
    ]);
  };
  const CONFIG_REVALIDATE_INTERVAL_MS = 5000;
  const NATIVE_WARMUP_URL = "https://warmup.wblock.invalid/";
  let realPageNativeRequestStarted = false;
  const configValidatedAt = new Map();
  const recentNativeReads = new Map();
  const recentHostBlockingState = new Map();
  const isConfigFresh = key => Date.now() - (configValidatedAt.get(key) || 0) < CONFIG_REVALIDATE_INTERVAL_MS;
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
      if (recentHostBlockingState.size > 64) recentHostBlockingState.delete(recentHostBlockingState.keys().next().value);
    } catch (_) {}
  };
  const USERSCRIPT_STORAGE_ACTIONS = new Set(["setUserScriptStorageValue", "deleteUserScriptStorageValue", "setPopupBlockerHost"]);
  const forgetStaleStateAround = (action, response) => {
    if (!/^(set|resume|pause|clear|sync|delete)/.test(action)) return response;
    const clear = USERSCRIPT_STORAGE_ACTIONS.has(action)
      ? () => { recentNativeReads.clear(); }
      : () => { dynamicMutationEpoch += 1; forgetRecentNativeState(); };
    clear();
    Promise.resolve(response).finally(clear).catch(() => {});
    return response;
  };
  const FRAME_NATIVE_WINDOW_MS = 5000;
  const FRAME_NATIVE_TURNS_PER_TAB = 50;
  const FRAME_NATIVE_TURNS_ALL_TABS = 100;
  const frameNativeTurnsByTab = new Map();
  let frameNativeTurnsGlobal = [];
  const consumeFrameNativeTurn = (tabId, { background = false } = {}) => {
    const now = Date.now(), cutoff = now - FRAME_NATIVE_WINDOW_MS;
    frameNativeTurnsGlobal = frameNativeTurnsGlobal.filter(t => t > cutoff);
    const key = typeof tabId === "number" ? tabId : 0;
    const tabTurns = (frameNativeTurnsByTab.get(key) || []).filter(t => t > cutoff);
    const tabLimit = background ? Math.floor(FRAME_NATIVE_TURNS_PER_TAB / 2) : FRAME_NATIVE_TURNS_PER_TAB;
    const globalLimit = background ? Math.floor(FRAME_NATIVE_TURNS_ALL_TABS / 2) : FRAME_NATIVE_TURNS_ALL_TABS;
    if (tabTurns.length >= tabLimit || frameNativeTurnsGlobal.length >= globalLimit) {
      frameNativeTurnsByTab.set(key, tabTurns);
      return false;
    }
    tabTurns.push(now);
    frameNativeTurnsByTab.set(key, tabTurns);
    frameNativeTurnsGlobal.push(now);
    return true;
  };
  const RECENT_NATIVE_READ_LIMIT = 128;
  const readNativeRecently = (request, send = sendPriorityNativeMessage, shareable = () => true) => {
    const key = JSON.stringify(request);
    if (key.length > CACHE_KEY_MAX_LENGTH) return send(request);
    const hit = recentNativeReads.get(key);
    if (hit && Date.now() - hit.at < CONFIG_REVALIDATE_INTERVAL_MS) return hit.promise;
    const promise = send(request);
    const entry = { promise, at: Date.now() };
    recentNativeReads.delete(key);
    recentNativeReads.set(key, entry);
    if (recentNativeReads.size > RECENT_NATIVE_READ_LIMIT) recentNativeReads.delete(recentNativeReads.keys().next().value);
    const forget = () => { if (recentNativeReads.get(key) === entry) recentNativeReads.delete(key); };
    promise.then(response => {
      if (!response || typeof response !== "object" || response.error
        || response.state === "error" || response.ok === false || !shareable(response)) forget();
    }, forget);
    return promise;
  };
  const nativeMessageLanes = { interactive: Promise.resolve(), maintenance: Promise.resolve() };
  const gmNativeRequestLanes = new Map();
  const sendPriorityNativeMessage = request => {
    const action = typeof request?.action === "string" ? request.action : "";
    return forgetStaleStateAround(action, withNativeMessageTimeout(
      browser.runtime.sendNativeMessage("application.id", request), nativeMessageTimeoutMs(request), action
    ));
  };
  const sendLanedNativeMessage = (lane, request) => {
    const action = typeof request?.action === "string" ? request.action : "";
    const response = nativeMessageLanes[lane].then(() => withNativeMessageTimeout(browser.runtime.sendNativeMessage("application.id", request), nativeMessageTimeoutMs(request), action));
    nativeMessageLanes[lane] = response.catch(() => {});
    return forgetStaleStateAround(action, response);
  };
  const sendQueuedNativeMessage = request => sendLanedNativeMessage("interactive", request);
  const sendMaintenanceNativeMessage = request => sendLanedNativeMessage("maintenance", request);
  // Per-tab lane so slow native GM_xmlhttpRequest calls cannot block interactive messages or other tabs.
  const sendGMNativeMessage = (tabId, request) => {
    const key = typeof tabId === "number" ? tabId : 0;
    const response = (gmNativeRequestLanes.get(key) || Promise.resolve()).then(() => sendPriorityNativeMessage(request));
    const tail = response.catch(() => {});
    gmNativeRequestLanes.set(key, tail);
    tail.finally(() => { if (gmNativeRequestLanes.get(key) === tail) gmNativeRequestLanes.delete(key); });
    return response;
  };
  const userScriptContents = new Map(); // script id -> { key, content }
  const USERSCRIPT_CONTENT_CACHE_CHARS = 8 * 1024 * 1024;
  let userScriptContentChars = 0;
  const sendUserScriptRequest = async request => {
    const known = new Map(userScriptContents);
    const response = await sendPriorityNativeMessage({
      ...request,
      cachedContent: Object.fromEntries([...known].map(([id, entry]) => [id, entry.key]))
    });
    for (const script of Array.isArray(response?.userScripts) ? response.userScripts : []) {
      const key = script?.contentKey;
      if (typeof key !== "string") continue;
      delete script.contentKey;
      if (typeof script.content !== "string") {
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
    if (typeof browser.runtime?.connectNative !== "function" || nativeStatePort) return;
    try {
      const port = browser.runtime.connectNative("application.id");
      nativeStatePort = port;
      port?.onMessage?.addListener(message => {
        const action = message && (message.action || message.name || message.messageName || message.userInfo?.action);
        dynamicMutationEpoch += 1;
        forgetRecentNativeState();
        if (action === "wblock:userscriptsChanged") {
          clearDocumentStartSessionCache();
          void syncDynamicContentScripts(true);
        } else if (action === "wblock:zapperRulesChanged") {
          void syncDynamicContentScripts(true).then(() => broadcastTabsMessage({ type: "wblock:zapper:reloadRules" }));
        } else {
          clearWarmCaches();
          void syncDynamicContentScripts(true);
          if (action === "wblock:dnrRulesChanged") void scheduleInstallRemoveParamDNRRules(true);
        }
      });
      port?.onDisconnect?.addListener(() => {
        if (nativeStatePort === port) nativeStatePort = null;
        if (nativeStateReconnectTimer !== null) clearTimeout(nativeStateReconnectTimer);
        nativeStateReconnectTimer = setTimeout(() => { nativeStateReconnectTimer = null; connectNativeStatePort(); }, 1000);
      });
    } catch (error) {
      console.warn("[wBlock] Failed to open native state port:", error);
    }
  };
  connectNativeStatePort();
  const hostOf = url => { try { return new URL(url).hostname; } catch { return ""; } };
  const cacheKey = (url, topUrl) => `${url}#${topUrl ? encodeURIComponent(hostOf(topUrl) || topUrl) : ""}`;
  const hostKey = (url, topUrl) => {
    const host = /^https?:\/\//i.test(url) && hostOf(url);
    return host && cacheKey(host, topUrl);
  };
  const requestConfiguration = async (request, url, topUrl) => {
    if (typeof url === "string" && url !== NATIVE_WARMUP_URL && /^https?:\/\//i.test(url)) realPageNativeRequestStarted = true;
    const generation = configurationGeneration, epoch = nativeStateEpoch;
    request.payload = { url, topUrl };
    const message = await (request.includeUserScripts
      ? readNativeRecently(request, sendUserScriptRequest, reply => Array.isArray(reply.userScripts) && reply.userScripts.length === 0 && !reply.userScriptsError)
      : sendPriorityNativeMessage(request));
    if (request.includeUserScripts && message) {
      request.userScripts = message.userScripts;
      request.userScriptsError = message.userScriptsError;
      request.zapper = message.zapper;
    }
    if (message?.state === "error" || !message?.payload || typeof message.payload.url === "string") {
      throw new Error(message?.error || "Native configuration unavailable");
    }
    const configuration = message.payload;
    const fresh = epoch === nativeStateEpoch;
    if (configuration.disabled === true || configuration.paused === true) {
      forgetRecentNativeState();
      if (fresh && topUrl === undefined) recordHostBlockingState(url, configuration.disabled, configuration.paused);
      clearWarmCaches();
      return configuration;
    }
    if (configuration.engineUnavailable === true) {
      clearWarmCaches();
      return configuration;
    }
    if (generation !== configurationGeneration) return configuration;
    const incomingTimestamp = typeof configuration.engineTimestamp === "number" ? configuration.engineTimestamp : 0;
    const currentTimestamp = typeof engineTimestamp === "number" ? engineTimestamp : 0;
    if (currentTimestamp > 0 && incomingTimestamp > 0 && incomingTimestamp < currentTimestamp) return configuration;
    let persist = topUrl === undefined;
    if (incomingTimestamp > currentTimestamp || (currentTimestamp === 0 && configuration.engineTimestamp !== engineTimestamp)) {
      persist ||= cache.size > 0;
      cache.clear();
      forgetRecentNativeState();
      clearWarmCaches();
      engineTimestamp = configuration.engineTimestamp;
    }
    if (url === NATIVE_WARMUP_URL || url.startsWith("wbe-popup-")) return configuration;
    const key = (configuration.urlScoped === false && hostKey(url, topUrl)) || cacheKey(url, topUrl);
    if (key.length > CACHE_KEY_MAX_LENGTH) return configuration;
    if (fresh) {
      configValidatedAt.set(key, Date.now());
      if (topUrl === undefined) recordHostBlockingState(url, configuration.disabled, configuration.paused);
    }
    cache.delete(key);
    cache.set(key, configuration);
    if (cache.size > CONFIG_CACHE_LIMIT) {
      const evicted = cache.keys().next().value;
      persist ||= evicted.endsWith("#");
      cache.delete(evicted);
      configValidatedAt.delete(evicted);
    }
    if (persist) persistConfigCache();
    return configuration;
  };
  // Newly created tabs with an opener stay popup candidates for 10 s.
  const popupCandidates = new Map();
  const POPUP_CANDIDATE_MS = 10000;
  const checkPopup = async (tabId, target) => {
    const candidate = popupCandidates.get(tabId);
    if (!candidate || !/^(?:https?|blob|data):/i.test(target || '') || Date.now() > candidate.expires) return;
    try {
      const opener = await candidate.opener;
      if (!opener) return;
      const configuration = await requestConfiguration({}, 'wbe-popup-' + opener.source + '#' + target.split('#')[0], undefined);
      if (configuration.disabled || configuration.paused || !configuration.popup_blocked) return;
      const current = await browser.tabs.get(tabId);
      if (popupCandidates.get(tabId) === candidate && current.url === target && current.openerTabId === opener.id) {
        popupCandidates.delete(tabId);
        await browser.tabs.remove(tabId);
      }
    } catch {}
  };
  const registerPopupCandidate = tab => {
    if (!tab || typeof tab.id !== "number" || typeof browser.tabs?.get !== "function") return;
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
    const key = cacheKey(url, topUrl);
    const pending = pendingConfigurationRequests.get(key);
    if (pending) return pending;
    const requestPromise = requestConfiguration(request, url, topUrl).finally(() => {
      if (pendingConfigurationRequests.get(key) === requestPromise) pendingConfigurationRequests.delete(key);
    });
    pendingConfigurationRequests.set(key, requestPromise);
    return requestPromise;
  };
  const getConfiguration = async (message, url, topUrl, authoritative = false, tabId = 0) => {
    if (message.includeUserScripts || authoritative) {
      if (tabId && !consumeFrameNativeTurn(tabId)) throw new Error("Native frame request rate limited");
      return requestConfiguration(message, url, topUrl);
    }
    await configCacheHydration;
    const exact = cacheKey(url, topUrl);
    const key = cache.has(exact) ? exact : hostKey(url, topUrl);
    const cached = key && cache.get(key);
    if (!cached) {
      if (tabId && !pendingConfigurationRequests.has(exact) && !consumeFrameNativeTurn(tabId)) {
        throw new Error("Native frame request rate limited");
      }
      return requestConfigurationCoalesced(message, url, topUrl);
    }
    cache.delete(key);
    cache.set(key, cached);
    if (!isConfigFresh(key)) {
      const epoch = nativeStateEpoch;
      if (tabId && !consumeFrameNativeTurn(tabId)) throw new Error("Native frame request rate limited");
      const state = await requestBlockingState(hostOf(topUrl ?? url));
      if (typeof state?.disabled !== "boolean" || typeof state.paused !== "boolean") {
        throw new Error("Invalid blocking state from native host");
      }
      if (state.disabled || state.paused) {
        forgetRecentNativeState();
        clearWarmCaches();
        return state;
      }
      if (epoch !== nativeStateEpoch || cache.get(key) !== cached) return requestConfigurationCoalesced(message, url, topUrl);
      if (state.engineTimestamp === undefined) {
        if (!tabId || consumeFrameNativeTurn(tabId, { background: true })) {
          void requestConfigurationCoalesced(message, url, topUrl).catch(error => console.warn("[wBlock] Background configuration refresh failed:", error));
        }
      } else {
        if (!(state.engineTimestamp > 0 && state.engineTimestamp === cached.engineTimestamp
          && typeof state.cosmeticFiltering === "boolean" && state.cosmeticFiltering === cached.cosmeticFiltering)) {
          return requestConfigurationCoalesced(message, url, topUrl);
        }
        configValidatedAt.set(key, Date.now());
        if (topUrl === undefined) recordHostBlockingState(url, false, false);
      }
    }
    return { ...cached, disabled: false, paused: false };
  };
  const emptyConfigurationForState = (disabled, paused) => ({ css: [], procedural: [], scriptlets: [], userScripts: [], engineTimestamp: 0, disabled, paused });
  // Strip trailing DNS root dot so stored site lists match "example.com." identically.
  const frameURLWithoutRootDot = url => {
    try {
      const parsed = new URL(url);
      if (!parsed.hostname.endsWith(".")) return url;
      parsed.hostname = parsed.hostname.replace(/\.+$/, "");
      return parsed.href;
    } catch {
      return url;
    }
  };
  const frameLookupMessage = (sender, includeUserScripts) => ({
    type: MessageType.InitContentScript, includeUserScripts,
    url: frameURLWithoutRootDot(sender.url), isTopFrame: sender.frameId === 0,
    includeContent: true, maxInlineContentBytes: 512 * 1024
  });
  browser.windows?.onFocusChanged?.addListener(windowId => {
    if (windowId !== browser.windows?.WINDOW_ID_NONE) void scheduleInstallRemoveParamDNRRules(false);
  });
  const resolveFrameConfiguration = async (message, url, topUrl, authoritative = false, tabId = 0) => {
    try {
      const configuration = await getConfiguration(message, url, topUrl, authoritative, tabId);
      const { disabled, paused } = configuration;
      const response = { type: MessageType.InitContentScript };
      if (message.includeUserScripts) {
        response.userScripts = message.userScripts;
        response.userScriptsError = message.userScriptsError;
        response.zapper = message.zapper;
      }
      if (typeof disabled === "boolean" && typeof paused === "boolean") Object.assign(response, { disabled, paused });
      const applies = disabled !== true && paused !== true;
      return { configuration: applies ? configuration : emptyConfigurationForState(disabled, paused), response, applies };
    } catch (error) {
      const errorMessage = String(error?.message ?? error);
      logError('[wBlock] Native configuration lookup failed for ', url, errorMessage);
      return { error: errorMessage };
    }
  };
  const restoreFrameStyles = async sender => {
    const tabId = sender.tab?.id, frameId = sender.frameId, url = sender.url || '';
    if (!Number.isInteger(tabId) || frameId !== 0 || !/^https?:\/\//.test(url)) {
      return { restored: false, state: "invalid" };
    }
    const resolved = await resolveFrameConfiguration(frameLookupMessage(sender, false), url, undefined, true, tabId);
    if (resolved.error) return { restored: false, state: "error", error: resolved.error };
    const { configuration } = resolved;
    if (configuration.disabled === true || configuration.paused === true) return { restored: false, state: "inactive" };
    const current = await browser.tabs.get(tabId).catch(() => null);
    if (!current || current.url !== url) return { restored: false, state: "stale" };
    const { state, error } = await insertFrameStyles({ tabId, frameIds: [frameId] }, configuration, httpOrigin(url));
    return { restored: state === "applied", state, error };
  };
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
    let url = new URL(target), method = String(options.method || "GET").toUpperCase(), body = options.body;
    const headers = new Headers(options.headers);
    for (let hop = 0; hop <= 20; hop++) {
      if (!gmConnectAllows(entries, url.href, pageURL)) throw new Error("GM_xmlhttpRequest redirect blocked by @connect");
      const response = await fetch(url.href, { ...options, method, body, headers, redirect: "manual" });
      if (response.type === "opaqueredirect") throw new Error("GM_xmlhttpRequest cannot safely inspect this redirect");
      if (![301, 302, 303, 307, 308].includes(response.status) || redirect === "manual") return response;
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
    "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
    "connection", "content-length", "cookie", "date", "dnt", "host", "keep-alive", "origin",
    "permissions-policy", "referer", "referrer", "te", "trailer", "transfer-encoding", "upgrade", "user-agent", "via"
  ]);
  const shouldUseNativeGMXmlhttpRequest = headers => Boolean(headers && typeof headers === "object" && Object.keys(headers).some(name => {
    const normalized = String(name || "").trim().toLowerCase();
    return FORBIDDEN_GM_XHR_HEADER_NAMES.has(normalized) || normalized.startsWith("proxy-") || normalized.startsWith("sec-");
  }));
  const formatGMResponseHeaders = headers => (typeof headers === "string" ? headers
    : (headers && typeof headers === "object" ? Object.entries(headers).map(([key, value]) => `${key}: ${value}`).join("\r\n") : ""));
  const normalizeGMResponseType = responseType => String(responseType || "text").trim().toLowerCase();
  const isBinaryGMResponseType = responseType => { const n = normalizeGMResponseType(responseType); return n === "blob" || n === "arraybuffer"; };
  const arrayBufferToBase64 = buffer => {
    const bytes = new Uint8Array(buffer);
    let binary = "";
    for (let i = 0; i < bytes.length; i += 32768) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 32768));
    return btoa(binary);
  };
  const base64ToUint8Array = base64 => {
    const binary = atob(base64), bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  };
  const extractCharsetFromContentType = contentType => {
    const match = String(contentType || "").match(/charset\s*=\s*["']?([^;"'\s]+)/i);
    return match ? match[1].trim() : "";
  };
  const readGMFetchResponseBytes = async (response, maximumBytes) => {
    if (!response.body) return new Uint8Array(0);
    if (typeof response.body.getReader !== "function") throw new Error("GM_xmlhttpRequest response cannot be safely bounded");
    const reader = response.body.getReader(), chunks = [];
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
    for (const chunk of chunks) { result.set(chunk, offset); offset += chunk.byteLength; }
    return result;
  };
  const decodeGMResponseBytes = (bytes, response, overrideMimeType) => {
    const charset = extractCharsetFromContentType(overrideMimeType) || extractCharsetFromContentType(response.headers.get("content-type"));
    if (typeof TextDecoder === "undefined") return String.fromCharCode(...bytes);
    try { return new TextDecoder(charset || "utf-8").decode(bytes); } catch { return new TextDecoder("utf-8").decode(bytes); }
  };
  const parseGMResponseBody = (responseText, responseType) => {
    if (normalizeGMResponseType(responseType) !== "json") return responseText;
    try { return JSON.parse(responseText || "null"); } catch { return null; }
  };
  // Pull-based GM response streams bound to the requesting document's tab+frame.
  const GM_STREAM_IDLE_MS = 60 * 1000;
  const MAX_GM_XHR_TRANSFER_MS = 300 * 1000;
  const gmResponseStreams = new Map();
  const makeStreamId = () => {
    if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
      const bytes = new Uint8Array(16);
      crypto.getRandomValues(bytes);
      return Array.from(bytes, b => b.toString(16).padStart(2, "0")).join("");
    }
    return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`;
  };
  const closeGMResponseStream = streamId => {
    const stream = gmResponseStreams.get(streamId);
    if (!stream) return;
    gmResponseStreams.delete(streamId);
    if (stream.idleTimer) clearTimeout(stream.idleTimer);
    if (stream.timeoutId) clearTimeout(stream.timeoutId);
    if (stream.reader) stream.reader.cancel().catch(() => {});
    if (stream.abortController) { try { stream.abortController.abort(); } catch (_) {} }
  };
  const closeTabGMResponseStreams = tabId => {
    for (const [id, stream] of gmResponseStreams) if (stream.tabId === tabId) closeGMResponseStream(id);
  };
  const openGMResponseStream = (fetchResponse, sender, abortController, timeoutId) => {
    const streamId = makeStreamId();
    const hasReader = Boolean(fetchResponse.body && typeof fetchResponse.body.getReader === "function");
    const stream = {
      tabId: sender.tab?.id ?? 0, frameId: sender.frameId ?? 0, fetchResponse,
      reader: hasReader ? fetchResponse.body.getReader() : null,
      decoder: hasReader ? new TextDecoder() : null,
      pending: [], responseLength: 0, sentDone: false, abortController, timeoutId, idleTimer: null
    };
    stream.refreshIdle = () => {
      if (stream.idleTimer) clearTimeout(stream.idleTimer);
      stream.idleTimer = setTimeout(() => closeGMResponseStream(streamId), GM_STREAM_IDLE_MS);
    };
    stream.refreshIdle();
    gmResponseStreams.set(streamId, stream);
    return streamId;
  };
  const readGMResponseStream = async (streamId, sender, close = false) => {
    const stream = gmResponseStreams.get(streamId);
    if (!stream || stream.tabId !== (sender.tab?.id ?? 0) || stream.frameId !== (sender.frameId ?? 0)) return { done: true, messages: [] };
    if (close) { closeGMResponseStream(streamId); return { done: true, messages: [] }; }
    stream.refreshIdle();
    const messages = [];
    const pushLine = line => {
      const trimmed = String(line || "").trim();
      if (!trimmed || trimmed.startsWith("event:")) return;
      const msg = trimmed.startsWith("data:") ? trimmed.slice(5).trim() : trimmed;
      if (!msg) return;
      if (msg === "[DONE]") stream.sentDone = true;
      messages.push(msg);
    };
    try {
      if (!stream.reader) {
        const declaredLength = Number(stream.fetchResponse.headers.get("content-length") || 0);
        if (!Number.isFinite(declaredLength) || declaredLength > 25 * 1024 * 1024) throw new Error("GM_xmlhttpRequest response is too large");
        const text = await stream.fetchResponse.text();
        stream.responseLength = new TextEncoder().encode(text).byteLength;
        if (stream.responseLength > 25 * 1024 * 1024) throw new Error("GM_xmlhttpRequest response is too large");
        messages.push(text, "[DONE]");
        const len = stream.responseLength;
        closeGMResponseStream(streamId);
        return { done: true, messages, responseLength: len };
      }
      const { done, value } = await stream.reader.read();
      if (done) {
        const tail = stream.decoder.decode();
        if (tail) stream.pending.push(tail);
        if (stream.pending.length) { pushLine(stream.pending.join("")); stream.pending.length = 0; }
        if (!stream.sentDone) messages.push("[DONE]");
        const len = stream.responseLength;
        closeGMResponseStream(streamId);
        return { done: true, messages, responseLength: len };
      }
      stream.responseLength += value ? value.byteLength || value.length || 0 : 0;
      if (stream.responseLength > 25 * 1024 * 1024) throw new Error("GM_xmlhttpRequest response is too large");
      // Split only the newly decoded chunk so long lines stay linear.
      const parts = stream.decoder.decode(value, { stream: true }).split("\n");
      if (parts.length === 1) {
        if (parts[0]) stream.pending.push(parts[0]);
      } else {
        stream.pending.push(parts[0]);
        pushLine(stream.pending.join("").replace(/\r$/, ""));
        stream.pending.length = 0;
        for (let i = 1; i < parts.length - 1; i += 1) pushLine(parts[i].replace(/\r$/, ""));
        if (parts[parts.length - 1]) stream.pending.push(parts[parts.length - 1]);
      }
      return { done: false, messages, responseLength: stream.responseLength };
    } catch (error) {
      closeGMResponseStream(streamId);
      return { done: true, messages, error: errMsg(error) };
    }
  };
  const normalizeSiteDisabledHost = host => (typeof host === "string" ? host.trim().toLowerCase().replace(/\.+$/, "") : "");
  const inFlightOnly = () => false;
  const requestSiteDisabledState = host => readNativeRecently({ action: "getSiteDisabledState", host: normalizeSiteDisabledHost(host) }, sendPriorityNativeMessage, inFlightOnly);
  const requestBlockingState = host => readNativeRecently({ action: "getBlockingState", host: normalizeSiteDisabledHost(host) }, sendPriorityNativeMessage, inFlightOnly);
  const NO_AUTOPLAY_SCRIPT = {
    id: "wblock-no-autoplay", js: ["no-autoplay-gate.js", "no-autoplay.js"],
    matches: ["<all_urls>"], excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES, allFrames: true, runAt: "document_start"
  };
  const canRegisterNoAutoplay = Boolean(browser.scripting?.registerContentScripts);
  const NO_AUTOPLAY_ENABLED_KEY = "wblock.noAutoplay.enabled.v1";
  const NO_AUTOPLAY_NATIVE_MIGRATED_KEY = "wblock.noAutoplay.nativeMigrated.v1";
  const isNoAutoplayActive = async (preloadedResponse = null, preloadedStorage = null) => {
    const stored = preloadedStorage || await browser.storage.local.get([NO_AUTOPLAY_ENABLED_KEY, NO_AUTOPLAY_NATIVE_MIGRATED_KEY]);
    const cachedEnabled = stored?.[NO_AUTOPLAY_ENABLED_KEY] === true;
    if (cachedEnabled && stored[NO_AUTOPLAY_NATIVE_MIGRATED_KEY] !== true) return true;
    const response = typeof preloadedResponse?.active === "boolean"
      ? preloadedResponse
      : await readNativeRecently({ action: "getNoAutoplayState" }).catch(() => null);
    return typeof response?.active === "boolean" ? response.active : (cachedEnabled || null);
  };
  const injectFiles = async (target, files) => {
    if (typeof browser.scripting?.executeScript !== "function") return false;
    try {
      await browser.scripting.executeScript({ target, files, injectImmediately: true });
      return true;
    } catch (_) {
      if (typeof target?.tabId === "number" && Array.isArray(target.frameIds) && target.frameIds.length === 1 && target.frameIds[0] === 0) {
        try {
          await browser.scripting.executeScript({ target: { tabId: target.tabId }, files, injectImmediately: true });
          return true;
        } catch (_) {}
      }
      return false;
    }
  };
  const injectNoAutoplay = target => injectFiles(target, NO_AUTOPLAY_SCRIPT.js);
  const FEATURE_SYNC_REVALIDATE_INTERVAL_MS = 30000;
  let noAutoplaySync = Promise.resolve();
  let lastNoAutoplaySync = 0;
  let noAutoplayLoaded = null;
  const syncNoAutoplayScripts = (force = false, preloaded = null) => {
    if (!force && !preloaded && Date.now() - lastNoAutoplaySync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return noAutoplaySync;
    lastNoAutoplaySync = Date.now();
    noAutoplaySync = noAutoplaySync.then(async () => {
      const data = preloaded ? await preloaded : null;
      const active = await isNoAutoplayActive(data?.response ?? null, data?.storage ?? null);
      if (active === null) return;
      const ids = [NO_AUTOPLAY_SCRIPT.id];
      const installed = canRegisterNoAutoplay ? await browser.scripting.getRegisteredContentScripts({ ids }) : [];
      const loaded = canRegisterNoAutoplay ? installed.length > 0 : !force && (noAutoplayLoaded ?? active);
      const scriptCurrent = !canRegisterNoAutoplay || !active || (loaded && sameStringList(installed[0]?.excludeMatches, NO_AUTOPLAY_SCRIPT.excludeMatches));
      noAutoplayLoaded = active;
      if (active === loaded && scriptCurrent) return;
      if (canRegisterNoAutoplay) {
        if (loaded) await browser.scripting.unregisterContentScripts({ ids });
        if (active) await browser.scripting.registerContentScripts([NO_AUTOPLAY_SCRIPT]);
      }
      if (!active || loaded) return;
      browser.tabs.query({}).then(tabs => tabs.forEach(tab => {
        if (typeof tab.id === "number" && !isCloudflareChallengeURL(tab.url)) injectNoAutoplay({ tabId: tab.id, allFrames: true });
      }), () => {});
    }).catch(error => console.warn("[wBlock] No Autoplay setup failed:", error));
    return noAutoplaySync;
  };
  const USERSCRIPTS_SCRIPT = {
    id: "wblock-userscripts", js: ["userscript-injector.js"],
    matches: ["<all_urls>"], excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES, allFrames: true, runAt: "document_start"
  };
  const ZAPPER_SCRIPT_ID = "wblock-zapper";
  const REDIRECT_GUARD_SCRIPT_ID = "wblock-redirect-guard";
  const REDIRECT_GUARD_DEFAULT_MATCHES = ["http://*/*", "https://*/*"];
  const REDIRECT_GUARD_DEFAULT_EXCLUDES = [
    "*://search.brave.com/go/*", "*://www.bing.com/ck/a*", "*://duckduckgo.com/l/*", "*://*.duckduckgo.com/l/*",
    "*://youtube.com/redirect*", "*://*.youtube.com/redirect*", "*://t.co/*"
  ];
  const ZAPPER_HAS_RULES_CACHE_KEY = "wblock.zapperHasRules.v1";
  const ZAPPER_MAX_EXPLICIT_HOSTS = 128;
  const normalizeZapperScope = host => (typeof host === "string" ? host.trim().toLowerCase().replace(/^\.+|\.+$/g, "") : "");
  const normalizeScopeList = raw => (Array.isArray(raw) ? raw.map(normalizeZapperScope).filter(Boolean) : []);
  const zapperMatchPatternForHost = host => {
    const scope = normalizeZapperScope(host);
    if (!scope) return null;
    if (scope === "localhost" || /^(?:\d{1,3}\.){3}\d{1,3}$/.test(scope)) return `*://${scope}/*`;
    return /^[a-z0-9-]+(?:\.[a-z0-9-]+)*$/.test(scope) ? `*://*.${scope}/*` : null;
  };
  const zapperMatchesForHosts = hosts => {
    const scopes = [...new Set(normalizeScopeList(hosts))].sort();
    if (scopes.length === 0) return [];
    if (scopes.length > ZAPPER_MAX_EXPLICIT_HOSTS) return ["<all_urls>"];
    const patterns = scopes.map(zapperMatchPatternForHost);
    return patterns.every(Boolean) ? [...new Set(patterns)].sort() : ["<all_urls>"];
  };
  const zapperHostMatchesUrl = (url, scopes) => {
    if (typeof url !== "string" || !Array.isArray(scopes) || scopes.length === 0) return false;
    try {
      const parsed = new URL(url);
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
      const host = normalizeZapperScope(parsed.hostname);
      return Boolean(host && scopes.some(scope => host === scope || host.endsWith(`.${scope}`)));
    } catch (_) {
      return false;
    }
  };
  const injectUserScripts = target => injectFiles(target, USERSCRIPTS_SCRIPT.js);
  const injectZapperContent = target => injectFiles(target, ["zapper-content.js"]);
  const DYNAMIC_SCRIPTS_RETRY_INTERVAL_MS = 2000;
  let dynamicScriptsSync = Promise.resolve();
  let lastDynamicScriptsSync = 0;
  let lastUserscriptReRegisterAt = 0;
  let userscriptReRegisterPromise = null;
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
      if (needZapper && (allZapperTabs || zapperHostMatchesUrl(tab.url, hostScopes))) void injectZapperContent({ tabId: tab.id, allFrames: true });
    }), () => {});
  };
  const isRegisteredScriptCurrent = (existing, active, spec, checkRuntime = false) => (!active ? !existing : Boolean(
    existing && sameStringList(existing.js, spec.js) && sameStringList(existing.matches, spec.matches)
    && sameStringList(existing.excludeMatches, spec.excludeMatches)
    && (!checkRuntime || ((existing.world ?? "ISOLATED") === spec.world && existing.allFrames === spec.allFrames && existing.runAt === spec.runAt))
  ));
  const reRegisterUserscriptsScript = () => {
    if (!canRegisterNoAutoplay || userScriptsActiveState !== true) return Promise.resolve(false);
    const now = Date.now();
    if (userscriptReRegisterPromise || now - lastUserscriptReRegisterAt < 10000) return userscriptReRegisterPromise || Promise.resolve(false);
    lastUserscriptReRegisterAt = now;
    userscriptReRegisterPromise = (async () => {
      await browser.scripting.unregisterContentScripts({ ids: [USERSCRIPTS_SCRIPT.id] }).catch(() => {});
      if (userScriptsActiveState !== true) return false;
      await browser.scripting.registerContentScripts([USERSCRIPTS_SCRIPT]);
      return true;
    })().catch(error => {
      console.warn("[wBlock] Userscript content script re-registration failed:", error);
      return false;
    }).finally(() => { userscriptReRegisterPromise = null; });
    return userscriptReRegisterPromise;
  };
  const ZAP_MENU_ENABLED_KEY = "wblock.zapMenuEnabled.v1";
  let syncZapContextMenu = () => {};
  const syncDynamicContentScripts = (force = false, preloaded = null, options = null) => {
    const reRegister = options?.reRegister === true;
    if (!force && !reRegister && !preloaded && Date.now() - lastDynamicScriptsSync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return dynamicScriptsSync;
    lastDynamicScriptsSync = Date.now();
    const epoch = dynamicScriptsSyncEpoch, mutationEpoch = dynamicMutationEpoch;
    dynamicScriptsSync = dynamicScriptsSync.then(async () => {
      const data = preloaded ? await preloaded : null;
      if (epoch !== dynamicScriptsSyncEpoch) return;
      const preloadedResponse = data?.response;
      const response = typeof preloadedResponse?.userScriptsActive === "boolean" && typeof preloadedResponse?.zapperActive === "boolean"
        ? preloadedResponse
        : await (force ? sendPriorityNativeMessage({ action: "getDynamicScriptsState" }) : readNativeRecently({ action: "getDynamicScriptsState" })).catch(() => null);
      if (!response || typeof response.userScriptsActive !== "boolean" || typeof response.zapperActive !== "boolean") {
        scheduleDynamicScriptsRetry();
        return;
      }
      if (epoch !== dynamicScriptsSyncEpoch) return;
      if (typeof response.zapperMenuEnabled === "boolean") syncZapContextMenu(response.zapperMenuEnabled);
      const userScriptsActive = response.userScriptsActive;
      const redirectGuardExcludedHosts = normalizeScopeList(response.redirectGuardExcludedHosts);
      const redirectGuardMatches = response.redirectGuardOnlySelected === true
        ? zapperMatchesForHosts(normalizeScopeList(response.redirectGuardAllowedHosts))
        : REDIRECT_GUARD_DEFAULT_MATCHES;
      const redirectGuardActive = response.redirectGuardActive === true && redirectGuardMatches.length > 0
        && !redirectGuardMatches.includes("<all_urls>")
        && redirectGuardExcludedHosts.every(zapperMatchPatternForHost);
      const redirectGuardExcludeMatches = [
        ...CLOUDFLARE_CHALLENGE_EXCLUDES, ...REDIRECT_GUARD_DEFAULT_EXCLUDES,
        ...[...new Set(redirectGuardExcludedHosts.map(zapperMatchPatternForHost).filter(Boolean))].sort()
      ];
      const combinedHosts = [...new Set([...normalizeScopeList(response.zapperHosts), ...pendingZapperHosts])].sort();
      const zapperActive = combinedHosts.length > 0 || response.zapperActive === true;
      const zapperMatches = zapperActive ? (combinedHosts.length > 0 ? zapperMatchesForHosts(combinedHosts) : ["<all_urls>"]) : [];
      const requestedZapperMatchesKey = JSON.stringify(zapperMatches);
      let effectiveZapperMatches = zapperActive && zapperAllUrlsFallbackKey === requestedZapperMatchesKey ? ["<all_urls>"] : zapperMatches;
      userScriptsActiveState = userScriptsActive;
      zapperActiveState = zapperActive;
      zapperActiveHostsState = combinedHosts;
      zapperHasAnyHostState = typeof response.hasAnyZapperHostState === "boolean" ? response.hasAnyZapperHostState : zapperActive;
      zapperPausedState = response.zapperPaused === true;
      if (zapperPausedState) sawPausedBlocking = true;
      if (mutationEpoch === dynamicMutationEpoch) dynamicStateEpoch = mutationEpoch;
      if (lastPersistedZapperHasRules === null) {
        if (typeof data?.storedZapperHasRules === "boolean") lastPersistedZapperHasRules = data.storedZapperHasRules;
        else if (browser.storage?.local?.get) {
          const stored = await browser.storage.local.get(ZAPPER_HAS_RULES_CACHE_KEY).catch(() => null);
          if (typeof stored?.[ZAPPER_HAS_RULES_CACHE_KEY] === "boolean") lastPersistedZapperHasRules = stored[ZAPPER_HAS_RULES_CACHE_KEY];
        }
      }
      const warmFilterStateKey = typeof response.warmFilterStateKey === "string" ? response.warmFilterStateKey : null;
      if (lastPersistedUserScriptsActive === null && typeof data?.storedUserScriptsActive === "boolean") lastPersistedUserScriptsActive = data.storedUserScriptsActive;
      if (lastPersistedWarmFilterStateKey === null && typeof data?.storedWarmFilterStateKey === "string") lastPersistedWarmFilterStateKey = data.storedWarmFilterStateKey;
      const previousUserScriptsActive = lastPersistedUserScriptsActive === true;
      const previousWarmFilterStateKey = lastPersistedWarmFilterStateKey ?? "";
      if (response.filtersPaused === true || (warmFilterStateKey !== null && previousWarmFilterStateKey !== warmFilterStateKey)) {
        configurationGeneration += 1;
        cache.clear();
        forgetRecentNativeState();
        void clearPersistedConfigCache();
        clearWarmCaches();
      }
      const stateUpdates = {};
      if (lastPersistedZapperHasRules !== zapperActive) { lastPersistedZapperHasRules = zapperActive; stateUpdates[ZAPPER_HAS_RULES_CACHE_KEY] = zapperActive; }
      if (previousUserScriptsActive !== userScriptsActive) { lastPersistedUserScriptsActive = userScriptsActive; stateUpdates[USERSCRIPTS_ACTIVE_CACHE_KEY] = userScriptsActive; }
      else if (lastPersistedUserScriptsActive === null) lastPersistedUserScriptsActive = false;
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
      const sigObj = matches => JSON.stringify({ userScriptsActive, redirectGuardActive, redirectGuardMatches, redirectGuardExcludeMatches, zapperActive, zapperMatches: matches });
      const initialSignature = sigObj(effectiveZapperMatches);
      if (!force && !reRegister && lastSyncedDynamicScriptsSignature === initialSignature) return;
      if (canRegisterNoAutoplay) {
        const ids = [USERSCRIPTS_SCRIPT.id, REDIRECT_GUARD_SCRIPT_ID, ZAPPER_SCRIPT_ID];
        const installed = await browser.scripting.getRegisteredContentScripts({ ids }).catch(() => []);
        const byId = new Map((installed || []).filter(s => typeof s?.id === "string").map(s => [s.id, s]));
        const existingUS = byId.get(USERSCRIPTS_SCRIPT.id);
        if ((reRegister && userScriptsActive) || !isRegisteredScriptCurrent(existingUS, userScriptsActive, USERSCRIPTS_SCRIPT)) {
          await browser.scripting.unregisterContentScripts({ ids: [USERSCRIPTS_SCRIPT.id] }).catch(() => {});
          if (userScriptsActive) {
            await browser.scripting.registerContentScripts([USERSCRIPTS_SCRIPT]).catch(error => console.warn("[wBlock] Userscript content script registration failed:", error));
          }
        }
        const existingRG = byId.get(REDIRECT_GUARD_SCRIPT_ID);
        const rgSpec = { id: REDIRECT_GUARD_SCRIPT_ID, js: ["redirect-guard.js"], matches: redirectGuardMatches, excludeMatches: redirectGuardExcludeMatches, allFrames: false, runAt: "document_start", world: "ISOLATED" };
        if ((reRegister && redirectGuardActive) || !isRegisteredScriptCurrent(existingRG, redirectGuardActive, rgSpec, true)) {
          if (existingRG) await browser.scripting.unregisterContentScripts({ ids: [REDIRECT_GUARD_SCRIPT_ID] }).catch(() => {});
          if (redirectGuardActive) {
            await browser.scripting.registerContentScripts([rgSpec]).catch(err => console.warn("[wBlock] Redirect guard registration failed:", err));
          }
        }
        const existingZapper = byId.get(ZAPPER_SCRIPT_ID);
        const zapperSpec = { id: ZAPPER_SCRIPT_ID, js: ["zapper-content.js"], matches: effectiveZapperMatches, excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES, allFrames: true, runAt: "document_start" };
        if ((reRegister && zapperActive) || !isRegisteredScriptCurrent(existingZapper, zapperActive, zapperSpec)) {
          if (existingZapper) await browser.scripting.unregisterContentScripts({ ids: [ZAPPER_SCRIPT_ID] }).catch(() => {});
          if (zapperActive) {
            try {
              await browser.scripting.registerContentScripts([zapperSpec]);
              if (effectiveZapperMatches === zapperMatches) zapperAllUrlsFallbackKey = null;
            } catch (_) {
              await browser.scripting.registerContentScripts([{ ...zapperSpec, matches: ["<all_urls>"] }]);
              effectiveZapperMatches = ["<all_urls>"];
              zapperAllUrlsFallbackKey = requestedZapperMatchesKey;
            }
          } else {
            zapperAllUrlsFallbackKey = null;
          }
        }
        const prevSignature = lastSyncedDynamicScriptsSignature;
        if (epoch === dynamicScriptsSyncEpoch) lastSyncedDynamicScriptsSignature = sigObj(effectiveZapperMatches);
        const existingZapperMatches = Array.isArray(existingZapper?.matches) ? existingZapper.matches : [];
        const addedZapperMatches = zapperActive ? effectiveZapperMatches.filter(m => !existingZapperMatches.includes(m)) : [];
        const needUSBackfill = userScriptsActive && (reRegister || !existingUS);
        const needZapperBackfill = zapperActive && (reRegister || !existingZapper || addedZapperMatches.length > 0);
        if (needUSBackfill || needZapperBackfill) {
          const allZapperTabs = effectiveZapperMatches.includes("<all_urls>");
          const prevMatches = prevSignature ? (JSON.parse(prevSignature).zapperMatches || []) : [];
          const newlyAllZapper = allZapperTabs && !prevMatches.includes("<all_urls>");
          const backfillScopes = reRegister ? combinedHosts : combinedHosts.filter(h => addedZapperMatches.includes(zapperMatchPatternForHost(h)));
          backfillDynamicTabs(needUSBackfill, needZapperBackfill, newlyAllZapper || (allZapperTabs && (reRegister || !existingZapper)), backfillScopes);
        }
        return;
      }
      const prev = lastSyncedDynamicScriptsSignature ? JSON.parse(lastSyncedDynamicScriptsSignature) : null;
      if (epoch === dynamicScriptsSyncEpoch) lastSyncedDynamicScriptsSignature = initialSignature;
      const prevMatches = Array.isArray(prev?.zapperMatches) ? prev.zapperMatches : [];
      const addedZapperMatches = zapperActive ? effectiveZapperMatches.filter(m => !prevMatches.includes(m)) : [];
      const needUSBackfill = userScriptsActive && (force || (prev !== null && !prev.userScriptsActive));
      const needZapperBackfill = zapperActive && (force || (prev !== null && addedZapperMatches.length > 0));
      if (needUSBackfill || needZapperBackfill) {
        const scopes = force ? combinedHosts : combinedHosts.filter(h => addedZapperMatches.includes(zapperMatchPatternForHost(h)));
        backfillDynamicTabs(needUSBackfill, needZapperBackfill, effectiveZapperMatches.includes("<all_urls>"), scopes);
      }
    }).catch(error => {
      scheduleDynamicScriptsRetry();
      console.warn("[wBlock] Dynamic content scripts setup failed:", error);
    });
    return dynamicScriptsSync;
  };
  const GPC_RULE = {
    id: 1700000, priority: 19000,
    action: { type: "modifyHeaders", requestHeaders: [{ header: "Sec-GPC", operation: "set", value: "1" }] },
    condition: {
      excludedRequestDomains: ["challenges.cloudflare.com"],
      excludedDomains: ["challenges.cloudflare.com"],
      resourceTypes: ["main_frame", "sub_frame", "stylesheet", "script", "image", "font", "xmlhttprequest", "ping", "media", "websocket", "other"]
    }
  };
  const GPC_SCRIPT = {
    id: "wblock-gpc", js: ["gpc.js"], matches: ["<all_urls>"], excludeMatches: CLOUDFLARE_CHALLENGE_EXCLUDES,
    allFrames: true, runAt: "document_start", world: "MAIN"
  };
  let gpcSync = Promise.resolve(), lastGPCSync = 0, lastSyncedGPCEnabled = null, gpcSyncEpoch = 0;
  const getDynamicRuleById = async (dnr, id) => {
    let rules;
    try { rules = await dnr.getDynamicRules({ ruleIds: [id] }); } catch { rules = await dnr.getDynamicRules(); }
    return Array.isArray(rules) ? rules.find(rule => rule && rule.id === id) : undefined;
  };
  const syncGlobalPrivacyControl = (preloaded = null) => {
    const dnr = browser.declarativeNetRequest;
    if (!canRegisterNoAutoplay || typeof dnr?.getDynamicRules !== "function") return gpcSync;
    if (!preloaded && Date.now() - lastGPCSync < FEATURE_SYNC_REVALIDATE_INTERVAL_MS) return gpcSync;
    lastGPCSync = Date.now();
    const epoch = gpcSyncEpoch;
    gpcSync = gpcSync.then(async () => {
      const preloadedResponse = preloaded ? await preloaded : null;
      if (epoch !== gpcSyncEpoch) return;
      const response = typeof preloadedResponse?.enabled === "boolean"
        ? preloadedResponse
        : await readNativeRecently({ action: "getGlobalPrivacyControlState" }).catch(() => null);
      if (typeof response?.enabled !== "boolean" || epoch !== gpcSyncEpoch || lastSyncedGPCEnabled === response.enabled) return;
      lastSyncedGPCEnabled = null;
      const ids = [GPC_SCRIPT.id];
      const installedRule = await getDynamicRuleById(dnr, GPC_RULE.id);
      const installedScripts = await browser.scripting.getRegisteredContentScripts({ ids });
      const scriptLoaded = installedScripts.length > 0;
      if (!response.enabled) {
        if (scriptLoaded) await browser.scripting.unregisterContentScripts({ ids });
        if (installedRule) await dnr.updateDynamicRules({ removeRuleIds: [GPC_RULE.id] });
        if (epoch === gpcSyncEpoch) lastSyncedGPCEnabled = false;
        return;
      }
      const ruleCurrent = Boolean(installedRule && installedRule.priority === GPC_RULE.priority
        && sameStringList(installedRule.condition?.excludedRequestDomains, GPC_RULE.condition.excludedRequestDomains)
        && sameStringList(installedRule.condition?.excludedDomains, GPC_RULE.condition.excludedDomains));
      if (!ruleCurrent) await dnr.updateDynamicRules({ removeRuleIds: installedRule ? [GPC_RULE.id] : [], addRules: [GPC_RULE] });
      if (!(scriptLoaded && sameStringList(installedScripts[0]?.excludeMatches, GPC_SCRIPT.excludeMatches))) {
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
    "setNoAutoplaySiteAllowed", "setNoAutoplayEnabled", "setSiteFix", "getSiteReportURL"
  ]);
  const FRAME_ACTIONS = new Set([
    "getUserScripts", "validateUserScriptExecutions", "getUserScriptContentChunk",
    "getUserScriptResourceChunk", "setUserScriptStorageValue", "deleteUserScriptStorageValue", "setPopupBlockerHost"
  ]);
  const POPUP_BLOCKER_ALLOWED_OPTIONS_URLS = new Set([
    "https://popupblocker.adguard.com/release/v1/options.html",
    "https://popupblocker.adguard.com/beta/v1/options.html",
    "https://popupblocker.adguard.com/options.html"
  ]);
  const POPUP_BASE_URL = typeof browser.runtime?.getURL === "function" ? browser.runtime.getURL("pages/popup/popup.html") : "";
  // Safari 17 sends popup messages as { origin: "null" } with no URL (#896).
  const isPopupSender = sender => Boolean(sender && !sender.tab && (sender.url === POPUP_BASE_URL
    || (typeof sender.url === "string" && sender.url.startsWith(`${POPUP_BASE_URL}?`))
    || (sender.url === undefined && sender.origin === "null" && sender.frameId === undefined)));
  const frameHttpUrl = sender => (sender && Number.isSafeInteger(sender.frameId) && sender.frameId >= 0 && httpOrigin(sender.url) ? sender.url : null);
  const frameHttpHost = sender => normalizeSiteDisabledHost(hostOf(frameHttpUrl(sender) || ""));
  const resolveSenderHost = (sender, rawHost, normalize = false) => (
    isPopupSender(sender)
      ? (normalize ? normalizeSiteDisabledHost(rawHost) : (typeof rawHost === "string" ? rawHost : ""))
      : frameHttpHost(sender)
  );
  const zapperSheetCssByFrame = new Map();
  const clearTabZapperSheets = tabId => {
    const prefix = `${tabId}:`;
    for (const key of zapperSheetCssByFrame.keys()) if (key.startsWith(prefix)) zapperSheetCssByFrame.delete(key);
  };
  const isSafeZapperSelector = selector => {
    if (typeof selector !== "string") return false;
    const trimmed = selector.trim();
    return Boolean(trimmed && trimmed.length <= 512 && !/[{}]|\/\*/.test(trimmed.replace(/\\[^]/g, "")));
  };
  const isShadowZapperSelector = selector =>
    typeof selector === "string" && />>>/.test(selector.replace(/\\[^]|'(?:\\[^]|[^'\\])*'|"(?:\\[^]|[^"\\])*"/g, " "));
  let lastFilterSubscriptionOpenAt = 0;
  function applyYouTubeQuality(height) {
    if (!/(^|\.)youtube\.com$/.test(location.hostname)) return null;
    const player = document.querySelector('#movie_player, #player .html5-video-player');
    if (!player?.setPlaybackQualityRange || player.classList.contains('ad-showing')) return null;
    const id = player.getVideoData?.()?.video_id;
    if (!id || player.wBlockQualityVideo === id) return null;
    const levels = player.getAvailableQualityLevels?.();
    const names = { 2160: 'hd2160', 1440: 'hd1440', 1080: 'hd1080', 720: 'hd720', 480: 'large', 360: 'medium', 240: 'small', 144: 'tiny' };
    const available = Object.keys(names).filter(h => levels?.includes(names[h]));
    const best = available.filter(h => Number(h) <= height).pop() || available[0];
    if (!best) return null;
    player.setPlaybackQualityRange(names[best], names[best]);
    player.wBlockQualityVideo = id;
    return null;
  }

  const handleMessages = async (request, sender) => {
    let message = request;
    const action = message?.action;
    if (action === "wblock:popup:nativeMessage") {
      const nativeRequest = message.message;
      if (!isPopupSender(sender)) {
        const shape = sender ? { tab: Boolean(sender.tab), url: sender.url, origin: sender.origin, frameId: sender.frameId } : null;
        return { ok: false, error: `Invalid popup sender ${JSON.stringify(shape)}` };
      }
      if (!nativeRequest || !POPUP_ALLOWED_ACTIONS.has(nativeRequest.action)) return { ok: false, error: "Invalid popup native request" };
      const na = nativeRequest.action;
      const expectedZapperEditAt = na === "syncZapperRules" && nativeRequest.hostname
        ? (await readZapperSiteRecord(nativeRequest.hostname)).meta.lastLocalEditAt
        : undefined;
      let response = null;
      let sendError = null;
      try {
        response = await sendPriorityNativeMessage(nativeRequest);
      } catch (error) {
        sendError = error;
      }
      // Run cache/warm/script invalidation even after a native timeout because the write may already have committed.
      if (/^setNoAutoplay/.test(na) || na === "setAllSiteComponentsDisabled" || na === "setSiteFix") await syncNoAutoplayScripts(true);
      if (["setSiteDisabledState", "setSiteFilterDisabledState", "setAllSiteComponentsDisabled", "setSiteFix"].includes(na)) {
        await clearWarmScriptlets();
        await clearWarmProcedural();
      }
      if (na === "setSiteCosmeticFilteringState" || na === "setSiteFix") {
        configurationGeneration += 1;
        cache.clear();
        dynamicMutationEpoch += 1;
        forgetRecentNativeState();
        pendingConfigurationRequests.clear();
        await clearPersistedConfigCache();
        await clearWarmProcedural();
      }
      if (na === "syncZapperRules" && response?.ok === true && nativeRequest.hostname) {
        const scope = normalizeZapperScope(nativeRequest.hostname);
        if (scope) pendingZapperHosts.delete(scope);
        await settleZapperEdit(nativeRequest.hostname, nativeRequest, response, expectedZapperEditAt).catch(() => {});
      }
      const pauseReply = na === "getPopupState" ? response?.pauseState : response;
      if (na === "pauseBlocking" || na === "resumeBlocking" || pauseReply?.paused === true
        || pauseReply?.userScriptsPaused === true || pauseReply?.elementZapperPaused === true) {
        sawPausedBlocking = true;
      }
      const resumeCompleted = sawPausedBlocking
        && ["getResumeRequestStatus", "getBlockingPausedState", "getPopupState"].includes(na)
        && pauseReply?.paused === false;
      if (resumeCompleted) sawPausedBlocking = false;
      if (resumeCompleted || ["syncZapperRules", "setSiteZapperDisabled", "pauseBlocking", "resumeBlocking",
        "setAllSiteComponentsDisabled", "setSiteDisabledState", "setUserScriptsSiteDisabled", "setUserScriptSiteDisabledState", "setSiteFix"].includes(na)) {
        await syncDynamicContentScripts(true);
      }
      return sendError ? { ok: false, error: errMsg(sendError) } : { ok: true, response };
    }
    if (FRAME_ACTIONS.has(action)) {
      if (!sender || !Number.isSafeInteger(sender.frameId) || sender.frameId < 0 || typeof sender.url !== "string" || !/^https?:\/\//.test(sender.url)) {
        return { ok: false, error: "Userscript request requires a verified frame" };
      }
      const frameURL = frameURLWithoutRootDot(sender.url);
      message = { ...message, url: frameURL, pageURL: frameURL, isTopFrame: sender.frameId === 0 };
    }
    if (action === 'wblock:youtubeQuality') {
      if (sender?.frameId !== 0 || !sender.tab || !sender.url) return;
      const { hostname, protocol } = new URL(sender.url);
      if (protocol !== 'https:' || !/(^|\.)youtube\.com$/.test(hostname)) return;
      const prefs = await browser.storage.local.get(['youtubeWifi', 'youtubeMobile']);
      if (!prefs.youtubeWifi && !prefs.youtubeMobile) return;
      const network = await sendPriorityNativeMessage({ action: 'getYouTubeNetwork', host: hostname });
      if (typeof network?.expensive !== 'boolean') return;
      const height = network.expensive ? prefs.youtubeMobile : prefs.youtubeWifi;
      if (height) await browser.scripting.executeScript({ target: { tabId: sender.tab.id, frameIds: [0] }, world: 'MAIN', func: applyYouTubeQuality, args: [height] }).catch(() => {});
      return;
    }
    if (action === "wblock:alwaysAllowRedirects") {
      const host = sender?.tab && sender.frameId === 0 ? frameHttpHost(sender) : "";
      if (!host) return { ok: false };
      const response = await sendPriorityNativeMessage({ action: "alwaysAllowRedirects", host });
      await syncDynamicContentScripts(true);
      return { ok: response?.ok === true };
    }
    if (action === "wblock:noAutoplay:injectGate") {
      const tabId = sender?.tab?.id;
      if (typeof tabId !== "number" || !browser.scripting || typeof globalThis.__wblockNoAutoplayGate !== "function"
        || typeof message.token !== "string" || isCloudflareChallengeURL(sender?.url)) return { ok: false };
      try {
        await browser.scripting.executeScript({
          target: { tabId, frameIds: [sender.frameId ?? 0] }, func: globalThis.__wblockNoAutoplayGate,
          args: [message.token, httpOrigin(sender?.url) || ""], world: "MAIN", injectImmediately: true
        });
        return { ok: true };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "wblock:filterUpdate:start" || action === "wblock:filterUpdate:getStatus") {
      try {
        return await sendPriorityNativeMessage({ action: action === "wblock:filterUpdate:start" ? "startFilterUpdate" : "getFilterUpdateStatus" });
      } catch (error) {
        return { ok: false, state: "failed", error: errMsg(error) };
      }
    }
    if (action === "wblock:clearCache") {
      configurationGeneration += 1;
      cache.clear();
      dynamicMutationEpoch += 1;
      forgetRecentNativeState();
      engineTimestamp = 0;
      pendingConfigurationRequests.clear();
      await Promise.all([clearPersistedConfigCache(), clearDocumentStartSessionCache(), clearWarmScriptlets(), clearWarmProcedural()]);
      await syncDynamicContentScripts(true);
      await scheduleInstallRemoveParamDNRRules(true);
      await refreshActionStateForActiveTabs();
      return { ok: true };
    }
    if (action === "wblock:installRemoveParamDNRRules") {
      await scheduleInstallRemoveParamDNRRules(message.force === true);
      return { ok: true };
    }
    if (action === "wblock:getCleanURL") {
      const url = typeof message.url === "string" ? message.url : "";
      const senderOrigin = httpOrigin(frameHttpUrl(sender));
      if (!senderOrigin || httpOrigin(url) !== senderOrigin || !url.includes("?") || isCloudflareChallengeURL(url)) return { ok: true, cleanUrl: url };
      const response = await sendPriorityNativeMessage({ action: "getCleanPageURL", url });
      return { ok: true, cleanUrl: typeof response?.cleanUrl === "string" ? response.cleanUrl : url };
    }
    if (action === "wblock:getSiteDisabledState") {
      const host = resolveSenderHost(sender, message.host, true);
      if (!host) return { ok: false, error: "Missing host" };
      try {
        const response = await requestSiteDisabledState(host);
        return { ok: true, disabled: Boolean(response?.disabled) };
      } catch (error) {
        console.warn("[wBlock] Failed to resolve site disabled state for", host, error);
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "wblock:noAutoplay:getState") {
      const host = resolveSenderHost(sender, message.host, true);
      if (!host) return { ok: false, error: "Missing host" };
      try {
        const response = await readNativeRecently({ action: "getNoAutoplayState", host });
        if (typeof response?.enabled !== "boolean" || typeof response?.siteAllowed !== "boolean") throw new Error("Invalid No Autoplay state from native host");
        return { ok: true, enabled: response.enabled, siteAllowed: response.siteAllowed };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "wblock:zapper:syncRules") {
      const hostname = resolveSenderHost(sender, message.hostname);
      const rules = normalizeZapperRulesList(message.rules);
      const added = Array.isArray(message.added) ? normalizeZapperRulesList(message.added) : undefined;
      const removed = Array.isArray(message.removed) ? normalizeZapperRulesList(message.removed) : undefined;
      if (!hostname) return { ok: false, error: "Missing hostname" };
      const scope = normalizeZapperScope(hostname);
      const existing = await readZapperSiteRecord(hostname);
      const editDelta = added !== undefined || removed !== undefined ? { added: added || [], removed: removed || [] } : null;
      const pending = editDelta && !(existing.meta.pendingSync && existing.meta.pendingAdded === null)
        ? mergeZapperDelta(pendingZapperDeltaOf(existing.meta) || { added: [], removed: [] }, editDelta)
        : null;
      const editAt = Math.max(Date.now(), existing.meta.lastLocalEditAt + 1);
      await writeZapperSiteRecord(hostname, {
        rules,
        meta: { ...existing.meta, pendingSync: true, pendingAdded: pending ? pending.added : null, pendingRemoved: pending ? pending.removed : [], lastLocalEditAt: editAt }
      });
      const nativeReq = { action: "syncZapperRules", hostname, rules, ...(pending ? { added: pending.added, removed: pending.removed } : (editDelta ? { added, removed } : {})) };
      const markPendingScope = () => { if (scope && (rules.length > 0 || (added && added.length > 0))) pendingZapperHosts.add(scope); };
      try {
        const response = await sendQueuedNativeMessage(nativeReq);
        if (response?.ok === true && Array.isArray(response.rules)) {
          if (scope) pendingZapperHosts.delete(scope);
          await settleZapperEdit(hostname, nativeReq, response, editAt);
        } else {
          markPendingScope();
        }
        await syncDynamicContentScripts(true);
        return response?.ok === true ? response : { ok: false, error: response?.error || "Zapper sync failed" };
      } catch (error) {
        markPendingScope();
        await syncDynamicContentScripts(true);
        const errorMessage = errMsg(error);
        console.error(`[wBlock] Failed to sync zapper rules via background bridge: ${errorMessage}`, error);
        return { ok: false, error: errorMessage };
      }
    }
    if (action === "wblock:zapper:getRules") {
      await flushAsleepZapperFallback();
      const hostname = resolveSenderHost(sender, message.hostname);
      if (!hostname) return { ok: false, error: "Missing hostname" };
      const local = await readZapperSiteRecord(hostname);
      const localReply = () => ({ ok: true, rules: local.rules, inheritedRules: [], disabled: local.meta.disabled, paused: zapperPausedState });
      try {
        const response = await readNativeRecently({ action: "getZapperRules", hostname }, sendQueuedNativeMessage);
        if (response?.ok === true && Array.isArray(response.rules)) {
          const nativeRules = normalizeZapperRulesList(response.rules), disabled = response.disabled === true;
          if (local.meta.pendingSync && local.rules.join("\u001f") !== nativeRules.join("\u001f")) {
            const pendingDelta = pendingZapperDeltaOf(local.meta);
            const syncReq = { action: "syncZapperRules", hostname, rules: local.rules, ...(pendingDelta ? { added: pendingDelta.added, removed: pendingDelta.removed } : {}) };
            const synced = await sendQueuedNativeMessage(syncReq).catch(() => null);
            if (synced?.ok === true && Array.isArray(synced.rules)) {
              await settleZapperEdit(hostname, syncReq, synced, local.meta.lastLocalEditAt);
              const updated = await readZapperSiteRecord(hostname);
              await writeZapperSiteRecord(hostname, { rules: updated.rules, meta: { ...updated.meta, disabled } });
              return { ...response, rules: synced.rules, disabled };
            }
            return { ...response, rules: local.rules, disabled };
          }
          const latest = await readZapperSiteRecord(hostname);
          const concurrentEdit = latest.meta.pendingSync && latest.meta.lastLocalEditAt !== local.meta.lastLocalEditAt;
          await writeZapperSiteRecord(hostname, {
            rules: concurrentEdit ? latest.rules : nativeRules,
            meta: {
              ...latest.meta,
              ...(concurrentEdit ? {} : { pendingSync: false, pendingAdded: [], pendingRemoved: [] }),
              lastSyncAt: Date.now(),
              disabled
            }
          });
          return concurrentEdit ? { ...response, rules: latest.rules, disabled } : response;
        }
        return local.hasRecord ? localReply() : { ok: false, error: response?.error || "Zapper fetch failed" };
      } catch (error) {
        if (local.hasRecord) return localReply();
        const errorMessage = errMsg(error);
        console.error(`[wBlock] Failed to fetch zapper rules via background bridge: ${errorMessage}`, error);
        return { ok: false, error: errorMessage };
      }
    }
    if (action === "wblock:zapper:setDisabled") {
      const hostname = resolveSenderHost(sender, message.hostname);
      if (!hostname) return { ok: false, error: "Missing hostname" };
      try {
        const response = await sendQueuedNativeMessage({ action: "setSiteZapperDisabled", hostname, disabled: message.disabled === true });
        if (response?.ok === true) {
          const rec = await readZapperSiteRecord(hostname);
          await writeZapperSiteRecord(hostname, { rules: rec.rules, meta: { ...rec.meta, disabled: response.disabled === true } });
        }
        await syncDynamicContentScripts(true);
        return response || { ok: false, error: "Empty response from native host" };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "wblock:zapper:setStyles") {
      const tabId = sender?.tab?.id, frameId = sender?.frameId;
      if (typeof tabId !== "number" || frameId !== 0 || !httpOrigin(frameHttpUrl(sender))
        || isCloudflareChallengeURL(sender.url) || typeof browser.scripting?.insertCSS !== "function") {
        return { ok: false, error: "Invalid zapper style target" };
      }
      const css = (Array.isArray(message.selectors) ? message.selectors : [])
        .filter(sel => isSafeZapperSelector(sel) && !isShadowZapperSelector(sel))
        .slice(0, 200)
        .map(sel => `${sel} { display: none !important; }`).join("\n");
      const target = { tabId, frameIds: [frameId] }, frameKey = `${tabId}:${frameId}`;
      const previous = zapperSheetCssByFrame.get(frameKey) || "";
      try {
        if (previous && typeof browser.scripting.removeCSS === "function") {
          await browser.scripting.removeCSS({ target, origin: "USER", css: previous }).catch(() => {});
        }
        if (css) {
          await browser.scripting.insertCSS({ target, origin: "USER", css });
          zapperSheetCssByFrame.set(frameKey, css);
        } else {
          zapperSheetCssByFrame.delete(frameKey);
        }
        return { ok: true };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "wblock:zapper:broadcastReload") {
      const tabId = sender?.tab?.id;
      if (typeof tabId !== "number" || typeof browser.tabs?.sendMessage !== "function") return { ok: false, error: "Missing tab" };
      try {
        await browser.tabs.sendMessage(tabId, { type: "wblock:zapper:reloadRules" });
        return { ok: true };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "getUserScripts") {
      const epoch = nativeStateEpoch;
      const userScriptRequest = {
        action: "getUserScripts", url: message.url, isTopFrame: message.isTopFrame,
        includeContent: message.includeContent === true, maxInlineContentBytes: message.maxInlineContentBytes || 0
      };
      try {
        const response = await readNativeRecently(userScriptRequest, sendUserScriptRequest, answer => Array.isArray(answer.userScripts) && answer.userScripts.length === 0);
        if (epoch === nativeStateEpoch && !response?.error && response?.emptySubframes === true) {
          readNativeRecently({ ...userScriptRequest, isTopFrame: false }, () => Promise.resolve({ userScripts: [] }));
        }
        const scripts = response?.userScripts || [];
        return response?.error ? { userScripts: scripts, error: response.error } : { userScripts: scripts };
      } catch (error) {
        const errorMessage = errMsg(error);
        console.error(`[wBlock] Failed to get userscripts: ${errorMessage}`, error);
        return { userScripts: [], error: errorMessage };
      }
    }
    if (action === "wblock:openFilterSubscription") {
      const tabId = sender?.tab?.id;
      if (typeof tabId !== "number" || !Number.isSafeInteger(sender.frameId) || sender.frameId < 0
        || typeof sender.url !== "string" || !/^https?:\/\//i.test(sender.url)) {
        return { ok: false, error: "Filter subscription requires a verified web frame" };
      }
      const now = Date.now();
      if (now - lastFilterSubscriptionOpenAt < 1000) return { ok: false, error: "Rate limited" };
      let parsedLocation;
      try { parsedLocation = new URL(typeof message.location === "string" ? message.location.trim() : ""); }
      catch (_) { return { ok: false, error: "Invalid subscription URL" }; }
      if ((parsedLocation.protocol !== "https:" && parsedLocation.protocol !== "http:") || !parsedLocation.hostname
        || parsedLocation.hostname.toLowerCase() === "subscribe.adblockplus.org"
        || /\.(?:user\.js|m?js|cjs)$/i.test(parsedLocation.pathname)) {
        return { ok: false, error: "Disallowed subscription URL" };
      }
      const cleanTitle = typeof message.title === "string" ? message.title.replace(/[\r\n]+/g, " ").trim().slice(0, 200) : "";
      lastFilterSubscriptionOpenAt = now;
      const nativeMessage = { action: "openApp", destination: "subscribe", location: parsedLocation.href, ...(cleanTitle ? { title: cleanTitle } : {}) };
      if ((await sendPriorityNativeMessage(nativeMessage).catch(() => null))?.ok === true) return { ok: true, openedBy: "native" };
      const params = new URLSearchParams({ location: parsedLocation.href, ...(cleanTitle ? { title: cleanTitle } : {}) });
      try {
        if (typeof browser.tabs?.update === "function") {
          await browser.tabs.update(tabId, { url: `wblockapp://subscribe?${params.toString()}` });
          return { ok: true, openedBy: "tab" };
        }
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
      return { ok: false, error: "Unable to open wBlock" };
    }
    if (action === "wblock:popupBlocker:openOptions") {
      const url = typeof message.url === "string" ? message.url : "";
      if (!POPUP_BLOCKER_ALLOWED_OPTIONS_URLS.has(url)) return { ok: false, error: "Disallowed options URL" };
      try {
        if (typeof browser.tabs?.query === "function") {
          const existing = (await browser.tabs.query({ url }))?.[0];
          if (existing?.id != null) {
            await browser.tabs.update(existing.id, { active: true });
            if (existing.windowId != null) await browser.windows?.update?.(existing.windowId, { focused: true }).catch(() => {});
            return { ok: true, reused: true };
          }
        }
        await browser.tabs.create({ url, active: true });
        return { ok: true, reused: false };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (USERSCRIPT_STORAGE_ACTIONS.has(action)) {
      const rawScriptId = typeof message.scriptId === "string" ? message.scriptId : "";
      if (!rawScriptId || /\s/.test(rawScriptId)) return { ok: false, error: "Userscript storage is not authorized" };
      const scriptId = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(rawScriptId) ? rawScriptId.toUpperCase() : rawScriptId;
      if (!consumeFrameNativeTurn(sender.tab?.id ?? 0)) return { ok: false, error: "Native frame request rate limited" };
      const storageRequest = {
        action, requestId: "userscript-storage-" + Date.now(), scriptId,
        pageURL: message.pageURL, isTopFrame: message.isTopFrame, key: message.key,
        ...(action === "setPopupBlockerHost" ? { listed: message.listed === true }
          : (typeof message.rawValue === "string" ? { rawValue: message.rawValue } : {}))
      };
      try {
        const response = await sendQueuedNativeMessage(storageRequest);
        return typeof response?.ok === "boolean" ? response : { ok: false, error: "Empty response from native host" };
      } catch (error) {
        const errorMessage = errMsg(error);
        console.error(`[wBlock] Failed to update userscript storage: ${errorMessage}`, error);
        return { ok: false, error: errorMessage };
      }
    }
    if (action === "wblock:menu:updateFrameCommands") {
      setFrameMenuCommands(sender.tab?.id ?? 0, sender.frameId ?? 0, message.commands);
      return { ok: true };
    }
    if (action === "wblock:menu:getCommands") {
      if (!isPopupSender(sender)) return { ok: false, error: "Invalid popup sender" };
      const tabId = typeof message.tabId === "number" ? message.tabId : (sender.tab?.id ?? 0);
      const liveCommands = await queryLiveTabMenuCommands(tabId);
      return { ok: true, commands: Array.isArray(liveCommands) ? liveCommands : getTabMenuCommands(tabId) };
    }
    if (action === "wblock:menu:invokeCommand") {
      if (!isPopupSender(sender)) return { ok: false, error: "Invalid popup sender" };
      const tabId = typeof message.tabId === "number" ? message.tabId : (sender.tab?.id ?? 0);
      if (!tabId) return { ok: false, error: "Missing tab" };
      try {
        const response = await browser.tabs.sendMessage(tabId, {
          type: "wblock:menu:invokeCommand", bridgeId: message.bridgeId, commandId: message.commandId
        }, { frameId: typeof message.frameId === "number" ? message.frameId : 0 });
        return response || { ok: false, error: "Empty response from content script" };
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "gmXmlhttpRequestStreamRead") {
      const streamId = typeof message.streamId === "string" ? message.streamId : "";
      return streamId ? readGMResponseStream(streamId, sender, message.close === true) : { done: true, messages: [] };
    }
    if (action === "gmXmlhttpRequest") {
      let timeoutId = null, streamOwnsTimer = false;
      try {
        const pageURL = frameURLWithoutRootDot(sender.url);
        if (typeof message.scriptId !== "string" || typeof pageURL !== "string" || !/^https?:/.test(pageURL)) {
          return { error: "GM_xmlhttpRequest requires a verified script and frame" };
        }
        const policy = await sendPriorityNativeMessage({ action: "getUserScriptRequestPolicy", scriptId: message.scriptId, pageURL, isTopFrame: sender.frameId === 0 });
        if (!policy || policy.ok !== true || !Array.isArray(policy.connect)) return { error: "GM_xmlhttpRequest script is no longer authorized" };
        const entries = policy.connect;
        if (!gmConnectAllows(entries, message.url, pageURL)) return { error: "GM_xmlhttpRequest blocked by @connect" };
        const MAX_GM_XHR_BYTES = 25 * 1024 * 1024;
        const requestHeaders = message.headers || {};
        if (Object.keys(requestHeaders).length > 128) return { error: "Too many request headers" };
        let decodedBinaryBody = null;
        if (typeof message.bodyBase64 === "string") {
          if (Math.floor(message.bodyBase64.length * 3 / 4) > MAX_GM_XHR_BYTES + 3) return { error: "Request body is too large" };
          try { decodedBinaryBody = base64ToUint8Array(message.bodyBase64); } catch { return { error: "Invalid base64 request body" }; }
          if (decodedBinaryBody.byteLength > MAX_GM_XHR_BYTES) return { error: "Request body is too large" };
        } else if (typeof message.body === "string" && new TextEncoder().encode(message.body).byteLength > MAX_GM_XHR_BYTES) {
          return { error: "Request body is too large" };
        }
        const streamPortName = typeof message.portName === "string" ? message.portName : "";
        const responseType = normalizeGMResponseType(message.responseType);
        const wantsStreamResponse = Boolean(streamPortName || responseType === "stream" || responseType === "realstream");
        if (shouldUseNativeGMXmlhttpRequest(requestHeaders)) {
          if (wantsStreamResponse) return { error: "Streaming GM_xmlhttpRequest is not available for native-header requests" };
          return (await sendGMNativeMessage(sender.tab?.id ?? 0, {
            action: "gmXmlhttpRequestNative", scriptId: message.scriptId, pageURL, isTopFrame: sender.frameId === 0,
            requestId: "userscript-gmxhr-native-" + Date.now(), url: message.url, method: message.method || 'GET',
            headers: requestHeaders, body: typeof message.bodyBase64 === "string" ? null : (message.body || null),
            bodyBase64: typeof message.bodyBase64 === "string" ? message.bodyBase64 : null,
            anonymous: message.anonymous === true, responseType: message.responseType || 'text',
            redirect: message.redirect || 'follow', timeout: message.timeout || 0, overrideMimeType: message.overrideMimeType || ''
          })) || { error: "Empty response from native host" };
        }
        const rawTimeoutMs = Number(message.timeout || 0);
        const effectiveTimeoutMs = streamPortName
          ? (Number.isFinite(rawTimeoutMs) && rawTimeoutMs > 0 ? rawTimeoutMs : 0)
          : Math.min(Number.isFinite(rawTimeoutMs) && rawTimeoutMs > 0 ? rawTimeoutMs : MAX_GM_XHR_TRANSFER_MS, MAX_GM_XHR_TRANSFER_MS);
        const abortController = effectiveTimeoutMs > 0 || streamPortName ? new AbortController() : null;
        if (abortController && effectiveTimeoutMs > 0) timeoutId = setTimeout(() => abortController.abort(), effectiveTimeoutMs);
        const httpMethod = (message.method || 'GET').toUpperCase();
        const fetchOptions = {
          method: message.method || 'GET', headers: requestHeaders, credentials: 'omit', redirect: "manual",
          ...(abortController ? { signal: abortController.signal } : {}),
          ...(httpMethod !== 'GET' && httpMethod !== 'HEAD' && (decodedBinaryBody || message.body) ? { body: decodedBinaryBody || message.body } : {})
        };
        const fetchResponse = await fetchGMWithConnect(message.url, fetchOptions, entries, pageURL, message.redirect || "follow");
        const responseHeaders = {};
        fetchResponse.headers.forEach((value, key) => { responseHeaders[key] = value; });
        const declaredLength = Number(fetchResponse.headers.get("content-length") || 0);
        if (Number.isFinite(declaredLength) && declaredLength > MAX_GM_XHR_BYTES) return { error: "GM_xmlhttpRequest response is too large" };
        const baseReply = {
          status: fetchResponse.status, statusText: fetchResponse.statusText,
          responseHeaders: formatGMResponseHeaders(responseHeaders), finalUrl: fetchResponse.url
        };
        if (streamPortName) {
          const streamId = openGMResponseStream(fetchResponse, sender, abortController, timeoutId);
          streamOwnsTimer = true;
          return { ...baseReply, streamId, responseText: "", response: null, responseLength: 0, responseTotal: 0 };
        }
        if (responseType === "stream" || responseType === "realstream") return { error: "Streaming GM_xmlhttpRequest requires a portName" };
        const responseBytes = await readGMFetchResponseBytes(fetchResponse, MAX_GM_XHR_BYTES);
        const responseLength = responseBytes.byteLength;
        const binary = isBinaryGMResponseType(responseType);
        const responseText = binary ? "" : decodeGMResponseBytes(responseBytes, fetchResponse, message.overrideMimeType);
        return {
          ...baseReply,
          responseText,
          response: binary ? null : parseGMResponseBody(responseText, responseType),
          responseBase64: binary ? arrayBufferToBase64(responseBytes) : null,
          responseMimeType: fetchResponse.headers.get("content-type") || "",
          responseLength,
          responseTotal: Number.isFinite(declaredLength) && declaredLength > 0 ? declaredLength : responseLength
        };
      } catch (error) {
        return { error: error.message || String(error) };
      } finally {
        if (timeoutId && !streamOwnsTimer) clearTimeout(timeoutId);
      }
    }
    if (action === "wblock:restoreFrameStyles") {
      return isCloudflareChallengeURL(sender?.url) ? { restored: false, state: "inactive" } : restoreFrameStyles(sender);
    }
    if (action === "wblock:injectScriptlets" || action === "wblock:injectProcedural") {
      const isScriptlets = action === "wblock:injectScriptlets";
      const items = isScriptlets ? message.scriptlets : message.procedural;
      const tabId = sender.tab?.id;
      if (!tabId || !Number.isSafeInteger(sender.frameId) || sender.frameId < 0
        || !Array.isArray(items) || isCloudflareChallengeURL(sender.url)) return { injected: false };
      const state = await requestBlockingState(hostOf(sender.tab?.url || sender.url)).catch(() => null);
      if (typeof state?.disabled !== "boolean" || typeof state.paused !== "boolean") {
        return isScriptlets ? { injected: false, failedScriptlets: items } : { injected: false };
      }
      if (state.disabled || state.paused) {
        return isScriptlets ? { injected: false, failedScriptlets: [] } : { injected: false };
      }
      if (!isScriptlets) {
        return { injected: await applyProcedural({ tabId, frameIds: [sender.frameId] }, items, httpOrigin(sender.url)) };
      }
      const topUrl = sender.frameId === 0 ? undefined : sender.tab?.url;
      const exact = cacheKey(sender.url, topUrl);
      const cachedConfig = cache.get(exact) || (hostKey(sender.url, topUrl) && cache.get(hostKey(sender.url, topUrl)));
      const failedScriptlets = await runScriptlets(
        { tabId, frameIds: [sender.frameId] }, items, sender.url, cachedConfig, sender.tab?.incognito === true
      );
      return { injected: failedScriptlets.length === 0, failedScriptlets };
    }
    if (action === "validateUserScriptExecutions") {
      if (!consumeFrameNativeTurn(sender.tab?.id ?? 0)) return { ok: false, error: "Native frame request rate limited" };
      try {
        return await sendPriorityNativeMessage({
          action, requestId: "userscript-validate-" + Date.now(), isTopFrame: message.isTopFrame, url: message.url,
          scripts: Array.isArray(message.scripts) ? message.scripts.slice(0, 256).map(script => ({
            scriptId: script.scriptId, payloadRevision: script.payloadRevision,
            ...(Object.hasOwn(script, "contentDigest") ? { contentDigest: script.contentDigest } : {})
          })) : []
        });
      } catch (error) {
        return { ok: false, error: errMsg(error) };
      }
    }
    if (action === "getUserScriptContentChunk" || action === "getUserScriptResourceChunk") {
      if (!consumeFrameNativeTurn(sender.tab?.id ?? 0)) return { error: "Native frame request rate limited" };
      const chunkRequest = {
        action, requestId: "userscript-chunk-" + Date.now(), isTopFrame: message.isTopFrame,
        scriptId: message.scriptId, chunkIndex: message.chunkIndex, chunkSize: message.chunkSize,
        payloadRevision: message.payloadRevision, url: message.url,
        ...(typeof message.resourceName === "string" && message.resourceName.length > 0 ? { resourceName: message.resourceName } : {})
      };
      try {
        return (await sendPriorityNativeMessage(chunkRequest)) || { error: "Empty response from native host" };
      } catch (error) {
        const errorMessage = errMsg(error);
        console.error(`[wBlock] Failed to get userscript chunk: ${errorMessage}`, error);
        return { error: errorMessage };
      }
    }
    if (action === "wblock:ensureUserscriptInjector") {
      const targetTabId = sender?.tab?.id, targetFrameId = sender?.frameId;
      if (typeof targetTabId === "number" && Number.isSafeInteger(targetFrameId) && !isCloudflareChallengeURL(sender?.url)) {
        await configCacheHydration.catch(() => {});
        await dynamicScriptsSync.catch(() => {});
        if (userScriptsActiveState === null) await syncDynamicContentScripts(true).catch(() => {});
        const active = userScriptsActiveState === null ? lastPersistedUserScriptsActive === true : userScriptsActiveState === true;
        if (!active) return { ok: true, injected: false, active: false };
        if (browser.scripting?.executeScript) {
          const injected = await injectUserScripts({ tabId: targetTabId, frameIds: [targetFrameId] });
          if (canRegisterNoAutoplay) void reRegisterUserscriptsScript();
          return { ok: true, injected, active: true };
        }
      }
      return { ok: true, injected: false, active: false };
    }
    if (action === "gmXmlhttpRequestNative" || action === "getUserScriptRequestPolicy") {
      return { error: "Native userscript networking is only available through the authorized GM bridge" };
    }
    const tabId = sender.tab?.id ?? 0, frameId = sender.frameId ?? 0;
    if (tabId && frameId === 0) contentScriptSeenByTab.add(tabId);
    const wantsUserScripts = request.includeUserScripts === true && Number.isSafeInteger(sender.frameId)
      && sender.frameId >= 0 && /^https?:\/\//.test(sender.url || '');
    const skipCombined = userScriptsActiveState === false && zapperHasAnyHostState === false
      && pendingZapperHosts.size === 0 && dynamicStateEpoch === dynamicMutationEpoch;
    const lookup = frameLookupMessage(sender, wantsUserScripts && !skipCombined);
    let blankFrame = false, url = sender.url || '';
    const topUrl = frameId === 0 ? undefined : sender.tab?.url;
    const incognito = sender.tab?.incognito === true;
    if (!url.startsWith('http') && topUrl) {
      const origin = httpOrigin(sender.origin) ?? httpOrigin(request?.origin);
      if (!origin) return { type: MessageType.InitContentScript, disabled: true, paused: false };
      url = origin === httpOrigin(topUrl) ? topUrl : `${origin}/`;
      blankFrame = true;
    }
    if (isCloudflareChallengeURL(url) || isCloudflareChallengeURL(topUrl)) {
      return { type: MessageType.InitContentScript, disabled: true, paused: false };
    }
    const resolved = await resolveFrameConfiguration(lookup, url, topUrl, false, tabId);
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
    if (!blankFrame && tabId) {
      if (applies) {
        try {
          const failedScriptlets = await applyConfiguration(tabId, frameId, configuration, url, incognito);
          const payload = {};
          if (failedScriptlets.length > 0) payload.scriptlets = failedScriptlets;
          if (frameId !== 0) {
            if (configuration.css?.length > 0) payload.css = configuration.css;
            if (configuration.styles?.length > 0) payload.styles = configuration.styles;
          }
          if (Object.keys(payload).length > 0) response.payload = payload;
        } catch (error) {
          if (!isSkippedTarget(error)) logError('[wBlock] Failed to apply configuration for ', url, errMsg(error));
        }
      }
    } else {
      const { isolated } = partitionProcedural(configuration.procedural);
      if (applies && !incognito && url && isolated.length > 0) syncWarmProcedural(url, isolated);
      response.payload = configuration;
    }
    if (wantsUserScripts && skipCombined) {
      response.userScripts = [];
      response.zapper = { ok: true, rules: [], inheritedRules: [], disabled: false, paused: zapperPausedState };
    }
    await configCacheHydration.catch(() => {});
    const effectiveUserScriptsActive = userScriptsActiveState === null ? lastPersistedUserScriptsActive : userScriptsActiveState;
    if (isCloudflareChallengeURL(url)) response.userScriptsActive = false;
    else if (typeof effectiveUserScriptsActive === "boolean") response.userScriptsActive = effectiveUserScriptsActive;
    return response;
  };
  const POPUP_PATH = "pages/popup/popup.html";
  const SUPPORTED_PAGE_PROTOCOLS = new Set(["http:", "https:"]);
  const makeActionIcons = prefix => Object.fromEntries([16, 19, 32, 38, 48, 96, 128, 256, 512].map(size => [size, `assets/images/${prefix}${size}.png`]));
  const DEFAULT_ACTION_ICON = makeActionIcons("icon-");
  const DISABLED_ACTION_ICON = makeActionIcons("icon-disabled-");
  const canControlActionState = Boolean(browser.action?.enable && browser.action?.disable);
  const canSetActionPopup = Boolean(browser.action?.setPopup);
  const canSetActionIcon = Boolean(browser.action?.setIcon);
  const canSetActionTitle = Boolean(browser.action?.setTitle);
  const canSetActionBadgeText = Boolean(browser.action?.setBadgeText);
  const canSetActionBadgeBackgroundColor = Boolean(browser.action?.setBadgeBackgroundColor);
  const canObserveTabs = Boolean(browser.tabs);
  const canDisplayActionCount = Boolean(browser.declarativeNetRequest?.setExtensionActionOptions);
  const supportStateByTab = new Map();
  const actionSyncGenerationByTab = new Map();
  const menuCommandsByTab = new Map();
  const normalizeMenuCommands = commands => (Array.isArray(commands) ? commands.filter(c => c && typeof c === "object").map(c => ({
    bridgeId: typeof c.bridgeId === "string" ? c.bridgeId : "",
    commandId: typeof c.commandId === "string" ? c.commandId : "",
    caption: typeof c.caption === "string" ? c.caption : "",
    title: typeof c.title === "string" ? c.title : "",
    accessKey: typeof c.accessKey === "string" ? c.accessKey : "",
    scriptName: typeof c.scriptName === "string" ? c.scriptName : "",
    sortOrder: Number.isFinite(Number(c.sortOrder)) ? Number(c.sortOrder) : 0
  })).filter(c => c.bridgeId && c.commandId && c.caption.trim()) : []);
  const setFrameMenuCommands = (tabId, frameId, commands) => {
    if (typeof tabId !== "number") return;
    const normalized = normalizeMenuCommands(commands).map(command => ({ ...command, frameId }));
    const frameCommands = menuCommandsByTab.get(tabId) || new Map();
    if (normalized.length === 0) frameCommands.delete(frameId);
    else frameCommands.set(frameId, normalized);
    if (frameCommands.size === 0) menuCommandsByTab.delete(tabId);
    else menuCommandsByTab.set(tabId, frameCommands);
  };
  const getTabMenuCommands = tabId => {
    const frameCommands = typeof tabId === "number" ? menuCommandsByTab.get(tabId) : null;
    if (!frameCommands) return [];
    const commands = [];
    frameCommands.forEach(frameList => commands.push(...frameList));
    return commands.sort((a, b) => (a.frameId === 0 ? 0 : 1) - (b.frameId === 0 ? 0 : 1)
      || a.frameId - b.frameId || a.sortOrder - b.sortOrder || a.caption.localeCompare(b.caption));
  };
  const queryLiveTabMenuCommands = async tabId => {
    if (!browser.scripting?.executeScript || typeof tabId !== "number" || !tabId) return null;
    try {
      const results = await browser.scripting.executeScript({
        target: { tabId, allFrames: true },
        func: () => (Array.isArray(window.__wBlockUserscriptMenuState) ? window.__wBlockUserscriptMenuState : [])
      });
      const frameCommands = new Map();
      for (const r of results || []) {
        const frameId = typeof r.frameId === "number" ? r.frameId : 0;
        const normalized = normalizeMenuCommands(r.result).map(command => ({ ...command, frameId }));
        if (normalized.length > 0) frameCommands.set(frameId, normalized);
      }
      if (frameCommands.size === 0) menuCommandsByTab.delete(tabId);
      else menuCommandsByTab.set(tabId, frameCommands);
      return getTabMenuCommands(tabId);
    } catch (error) {
      console.warn("[wBlock] Failed to query live menu commands:", error);
      return null;
    }
  };
  const logSupportDiagnostic = async fields => {
    const normalizedFields = Object.fromEntries(
      Object.entries(fields).filter(([, v]) => v !== undefined && v !== null && v !== "").map(([k, v]) => [k, String(v)])
    );
    console.info("[wBlock] Support diagnostic", normalizedFields);
    try {
      await sendQueuedNativeMessage({ action: "logExtensionDiagnostic", fields: normalizedFields });
    } catch (error) {
      console.warn("[wBlock] Failed to forward support diagnostic to native log:", error, normalizedFields);
    }
  };
  const isSupportedActionUrl = urlString => {
    if (typeof urlString !== "string" || !urlString) return { supported: false, reason: "missing_url", url: "" };
    try {
      const url = new URL(urlString);
      if (!SUPPORTED_PAGE_PROTOCOLS.has(url.protocol)) {
        return { supported: false, reason: "unsupported_scheme", url: urlString, protocol: url.protocol, host: url.hostname || "" };
      }
      if (!url.hostname) return { supported: false, reason: "missing_hostname", url: urlString, protocol: url.protocol };
      return { supported: true, reason: "url_supported", url: urlString, protocol: url.protocol, host: url.hostname };
    } catch {
      return { supported: false, reason: "invalid_url", url: urlString };
    }
  };
  const resolveTabSupport = tab => {
    if (!tab || typeof tab.id !== "number") return { supported: false, reason: "missing_tab" };
    const s = isSupportedActionUrl(tab.url);
    if (s.reason === "missing_url") return { supported: true, reason: "pending_url", tabId: tab.id };
    return s.supported ? { supported: true, reason: "supported", tabId: tab.id, url: s.url, protocol: s.protocol, host: s.host } : { ...s, tabId: tab.id };
  };
  const actionMessage = (key, fallback) => {
    try { return (browser.i18n?.getMessage?.(key)) || fallback; } catch { return fallback; }
  };
  const actionTitleForState = (supported, blockingPaused, siteDisabled) => {
    const name = actionMessage("extension_name", "wBlock Scripts");
    if (!supported) return `${name} — ${actionMessage("popup_status_unsupported", "Unsupported")}`;
    if (blockingPaused) return `${name} — ${actionMessage("popup_status_paused", "Paused")}`;
    if (siteDisabled) return `${name} — ${actionMessage("popup_status_disabled", "Disabled")}`;
    return name;
  };
  const getBlockingStateForAction = async (host, tabUrl) => {
    const normalizedHost = normalizeSiteDisabledHost(host);
    if (normalizedHost) {
      const recent = recentHostBlockingState.get(normalizedHost);
      if (recent && Date.now() - recent.at < CONFIG_REVALIDATE_INTERVAL_MS) {
        return { paused: recent.paused, disabled: !recent.paused && recent.disabled };
      }
      const pending = tabUrl ? pendingConfigurationRequests.get(cacheKey(tabUrl, undefined)) : null;
      if (pending) {
        const cfg = await pending.catch(() => null);
        if (typeof cfg?.disabled === "boolean" && typeof cfg?.paused === "boolean") {
          return { paused: cfg.paused, disabled: !cfg.paused && cfg.disabled };
        }
      }
    }
    try {
      const response = await requestBlockingState(normalizedHost);
      const paused = Boolean(response?.paused);
      return { paused, disabled: !paused && Boolean(normalizedHost && response?.disabled) };
    } catch (error) {
      console.warn("[wBlock] Failed to resolve action blocking state:", error);
      return { paused: false, disabled: false };
    }
  };
  const actionUiStateByTab = new Map();
  const popupPathByTab = new Map();
  let supportsTabIdPopupQuery = true;
  const setTabPopup = async (tabId, supported) => {
    if (!canSetActionPopup || typeof tabId !== "number") return;
    const desired = !supported ? "" : (supportsTabIdPopupQuery ? `${POPUP_PATH}?tabId=${tabId}` : POPUP_PATH);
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
      if (popupPathByTab.get(tabId) === desired) popupPathByTab.delete(tabId);
    }
  };
  const bindBackgroundTabPopup = tab => {
    if (!tab || tab.active || typeof tab.id !== "number") return;
    const urlSupport = isSupportedActionUrl(tab.url);
    if (urlSupport.supported) void setTabPopup(tab.id, true);
    else if (urlSupport.reason !== "missing_url" && popupPathByTab.has(tab.id)) void setTabPopup(tab.id, false);
  };
  // Only the active tab shows the action; the rest sync through onActivated (#1040).
  const syncActionStateForTab = async tab => {
    if (!tab || !tab.active || typeof tab.id !== "number") return;
    const generation = (actionSyncGenerationByTab.get(tab.id) || 0) + 1;
    actionSyncGenerationByTab.set(tab.id, generation);
    const support = resolveTabSupport(tab);
    const supported = support.supported;
    const popupUpdate = setTabPopup(tab.id, supported);
    const { paused: blockingPaused, disabled: siteDisabled } = supported
      ? await getBlockingStateForAction(support.host || "", support.url || "")
      : { paused: false, disabled: false };
    if (actionSyncGenerationByTab.get(tab.id) !== generation) return;
    const uiKey = `${supported ? 1 : 0}|${blockingPaused ? 1 : 0}|${siteDisabled ? 1 : 0}`;
    if (actionUiStateByTab.get(tab.id) !== uiKey) {
      const safe = (promise, label) => promise.catch(error => console.warn(`[wBlock] Failed to update action ${label}:`, error));
      const updates = [popupUpdate];
      if (canControlActionState) updates.push(safe(supported ? browser.action.enable(tab.id) : browser.action.disable(tab.id), "enabled state"));
      if (canSetActionIcon) updates.push(safe(browser.action.setIcon({ tabId: tab.id, path: !supported || blockingPaused || siteDisabled ? DISABLED_ACTION_ICON : DEFAULT_ACTION_ICON }), "icon"));
      if (canSetActionBadgeText) updates.push(safe(browser.action.setBadgeText({ tabId: tab.id, text: blockingPaused ? "II" : (canDisplayActionCount ? null : "") }), "badge"));
      if (canSetActionBadgeBackgroundColor && blockingPaused) updates.push(safe(browser.action.setBadgeBackgroundColor({ tabId: tab.id, color: "#F59E0B" }), "badge color"));
      if (canSetActionTitle) updates.push(safe(browser.action.setTitle({ tabId: tab.id, title: actionTitleForState(supported, blockingPaused, siteDisabled) }), "title"));
      await Promise.all(updates);
      if (actionSyncGenerationByTab.get(tab.id) === generation) actionUiStateByTab.set(tab.id, uiKey);
    }
    const fingerprint = JSON.stringify({ supported, blockingPaused, siteDisabled, reason: support.reason, protocol: support.protocol || "", error: support.error || "" });
    if (supportStateByTab.get(tab.id) !== fingerprint) {
      supportStateByTab.set(tab.id, fingerprint);
      if (!supported) {
        await logSupportDiagnostic({
          event: "support_decision", source: "background", outcome: "unsupported",
          reason: support.reason, tabId: tab.id, protocol: support.protocol, error: support.error
        });
      }
    }
  };
  const refreshActionStateForActiveTabs = async () => {
    if (!canObserveTabs || !browser.tabs.query) return;
    try {
      await Promise.all((await browser.tabs.query({ active: true })).map(syncActionStateForTab));
    } catch (error) {
      console.warn("[wBlock] Failed to refresh action state for tabs:", error);
    }
  };
  const MAINTENANCE_PING_INTERVAL_MS = 15 * 60 * 1000;
  const createMaintenancePing = (action, label, onSuccess) => {
    let lastPingAt = 0, inFlight = null;
    return () => {
      const now = Date.now();
      if (inFlight || (now >= lastPingAt && now - lastPingAt < MAINTENANCE_PING_INTERVAL_MS)) return inFlight || Promise.resolve();
      lastPingAt = now;
      inFlight = sendMaintenanceNativeMessage({ action })
        .then(response => { if (onSuccess) onSuccess(response); })
        .catch(error => console.warn(`[wBlock] ${label} failed:`, error))
        .finally(() => { inFlight = null; });
      return inFlight;
    };
  };
  const maybeRefreshUserScripts = createMaintenancePing("maybeUpdateUserScripts", "Userscript refresh ping", response => {
    if (response?.updated > 0) clearDocumentStartSessionCache();
  });
  const maybeStageFilterUpdates = createMaintenancePing("maybeStageFilterUpdates", "Filter staging ping");
  const contentScriptSeenByTab = new Set();
  const checkingShutOutTabs = new Map();
  const replacementTabs = new Set();
  const refusedOrigins = new Set();
  const replaceShutOutTab = async tab => {
    if (!browser.scripting?.executeScript || !/^https?:/i.test(tab.url || "")
      || contentScriptSeenByTab.has(tab.id) || isCloudflareChallengeURL(tab.url) || checkingShutOutTabs.has(tab.id)) return;
    const origin = new URL(tab.url).origin;
    if (refusedOrigins.has(origin)) return;
    // Removal or a new navigation invalidates this particular probe, even if
    // Safari reuses the tab ID before the outstanding API calls finish.
    const probeToken = {};
    checkingShutOutTabs.set(tab.id, probeToken);
    const current = () => checkingShutOutTabs.get(tab.id) === probeToken;
    try {
      const probe = await browser.tabs.sendMessage(tab.id, { type: "wblock:pageSupportProbe" }, { frameId: 0 }).catch(() => null);
      if (probe?.ok) return;
      const allowed = await browser.permissions.contains({ origins: [origin + "/*"] }).catch(() => false);
      const refused = await browser.scripting.executeScript({ target: { tabId: tab.id }, func: () => true }).then(() => false, () => true);
      if (!allowed || !refused || !current() || !browser.tabs.get) return;
      // Safari also rejects injection when a tab was closed while loading.
      const live = await browser.tabs.get(tab.id).catch(() => null);
      if (!current() || live?.id !== tab.id || live.url !== tab.url || live.status === "loading"
        || live.pendingUrl || contentScriptSeenByTab.has(tab.id)) return;
      if (replacementTabs.has(tab.id)) { refusedOrigins.add(origin); return; }
      const replacement = await browser.tabs.create({ url: live.url, index: live.index + 1, active: live.active, windowId: live.windowId });
      if (!current()) {
        await browser.tabs.remove(replacement.id).catch(() => {});
        return;
      }
      replacementTabs.add(replacement.id);
      await browser.tabs.remove(tab.id);
    } finally {
      if (current()) checkingShutOutTabs.delete(tab.id);
    }
  };
  // Default search-engine address-bar redirects and ${decode:1} redirects run via tabs.update instead of DNR.
  const SEARCH_REDIRECTS_STORAGE_KEY = "wblockSearchRedirectsV1";
  let compiledSearchRedirects = null, searchRedirectsHydration = null;
  const recentSearchRedirects = new Map();
  const compileSearchRedirects = raw => {
    if (!Array.isArray(raw)) return [];
    const compileList = (list, flags) => (Array.isArray(list) ? list : []).flatMap(p => { try { return [new RegExp(p, flags)]; } catch { return []; } });
    return raw.flatMap((entry, index) => {
      if (!entry || !Array.isArray(entry.patterns) || typeof entry.replacement !== "string" || !entry.replacement) return [];
      const flags = entry.isCaseSensitive ? "" : "i";
      const patterns = compileList(entry.patterns, flags);
      const priority = Number.isFinite(Number(entry.priority)) ? Number(entry.priority) : 1;
      return patterns.length ? [{ patterns, excludes: compileList(entry.excludePatterns, flags), replacement: entry.replacement, priority, index }] : [];
    }).sort((a, b) => (b.priority - a.priority) || (a.index - b.index));
  };
  const updateSearchRedirects = raw => {
    compiledSearchRedirects = compileSearchRedirects(raw);
    browser.storage?.local?.set?.({ [SEARCH_REDIRECTS_STORAGE_KEY]: Array.isArray(raw) ? raw : [] }).catch(() => {});
  };
  const ensureSearchRedirects = () => {
    if (compiledSearchRedirects !== null) return Promise.resolve(compiledSearchRedirects);
    if (!searchRedirectsHydration) {
      searchRedirectsHydration = (browser.storage?.local?.get?.([SEARCH_REDIRECTS_STORAGE_KEY]).catch(() => ({})) || Promise.resolve({}))
        .then(stored => (compiledSearchRedirects ??= compileSearchRedirects(stored?.[SEARCH_REDIRECTS_STORAGE_KEY])));
    }
    return searchRedirectsHydration;
  };
  const redirectTarget = (url, re, replacement) => {
    if (!replacement.includes("${decode:")) return url.replace(re, replacement);
    const match = re.exec(url), head = url.slice(0, match.index), tail = url.slice(match.index + match[0].length);
    // Expand the text around each token on its own, so `$1${decode:2}` cannot merge into `$10`.
    const expand = text => {
      const expanded = url.replace(re, text);
      return expanded.slice(head.length, expanded.length - tail.length);
    };
    try {
      const parts = replacement.split(/\$\{decode:([1-9]\d?)\}/)
        .map((part, i) => (i % 2 ? decodeURIComponent(match[part] ?? "") : expand(part)));
      // Serialized like the URLs tabs.onUpdated reports, so a rule cannot redirect a page to itself.
      return new URL(head + parts.join("") + tail).href;
    } catch { return null; }
  };
  const matchSearchRedirect = (url, rules) => {
    if (!url || !rules?.length) return null;
    for (const rule of rules) {
      if (rule.excludes.some(re => re.test(url))) continue;
      for (const re of rule.patterns) {
        if (!re.test(url)) continue;
        const target = redirectTarget(url, re, rule.replacement);
        if (target && target !== url && /^https?:\/\//i.test(target)) return target;
      }
    }
    return null;
  };
  const maybeRedirectSearchTab = async (tabId, url) => {
    if (typeof tabId !== "number" || tabId < 0 || typeof url !== "string" || !/^https?:\/\//i.test(url)) return false;
    const target = matchSearchRedirect(url, compiledSearchRedirects ?? await ensureSearchRedirects());
    if (!target) return false;
    const now = Date.now(), prev = recentSearchRedirects.get(tabId);
    if (prev && prev.target === target && now - prev.at < 2000) return true;
    recentSearchRedirects.set(tabId, { target, at: now });
    if (recentSearchRedirects.size > 64) {
      for (const [id, entry] of recentSearchRedirects) if (now - entry.at > 5000) recentSearchRedirects.delete(id);
    }
    if (typeof browser.tabs?.update === "function") {
      try { await browser.tabs.update(tabId, { url: target }); return true; }
      catch (error) { console.warn("[wBlock] Failed to redirect Safari search tab:", error); }
    }
    return false;
  };
  if (canObserveTabs) {
    browser.tabs.onUpdated?.addListener((tabId, changeInfo, tab) => {
      if (changeInfo?.url) {
        if (/^https?:\/\//i.test(changeInfo.url)) {
          void maybeRedirectSearchTab(tabId, changeInfo.url);
          realPageNativeRequestStarted = true;
          void scheduleInstallRemoveParamDNRRules(false);
          if (!isCloudflareChallengeURL(changeInfo.url) && changeInfo.url.length <= CACHE_KEY_MAX_LENGTH && consumeFrameNativeTurn(tabId, { background: true })) {
            void getConfiguration(frameLookupMessage({ url: changeInfo.url, frameId: 0 }, false), changeInfo.url, undefined).catch(() => {});
          }
        }
        void checkPopup(tabId, changeInfo.url);
      }
      if (!tab) return;
      if (changeInfo && (changeInfo.status === "loading" || typeof changeInfo.url === "string")) {
        checkingShutOutTabs.delete(tabId);
        menuCommandsByTab.delete(tab.id);
        actionUiStateByTab.delete(tab.id);
        contentScriptSeenByTab.delete(tab.id);
        clearTabZapperSheets(tab.id);
      }
      if (changeInfo?.status && changeInfo.status !== "complete" && !changeInfo.url) return;
      syncActionStateForTab(tab);
      bindBackgroundTabPopup(tab);
      if (changeInfo?.status === "complete") {
        void replaceShutOutTab(tab).catch(error => console.warn("[wBlock] Failed to replace a tab Safari shut wBlock out of:", error));
        maybeRefreshUserScripts().then(maybeStageFilterUpdates);
      }
    });
    if (browser.tabs.onActivated && browser.tabs.get) {
      browser.tabs.onActivated.addListener(async activeInfo => {
        if (!popupPathByTab.has(activeInfo.tabId)) void setTabPopup(activeInfo.tabId, true);
        try {
          const tab = await browser.tabs.get(activeInfo.tabId);
          await syncActionStateForTab(tab && { ...tab, active: true });
        } catch (error) {
          console.warn("[wBlock] Failed to sync action state for active tab:", error);
        }
      });
    }
    browser.tabs.onCreated?.addListener(tab => {
      registerPopupCandidate(tab);
      syncActionStateForTab(tab);
      bindBackgroundTabPopup(tab);
    });
    browser.tabs.onRemoved?.addListener(tabId => {
      for (const store of [popupCandidates, checkingShutOutTabs, replacementTabs, supportStateByTab, actionUiStateByTab,
        actionSyncGenerationByTab, popupPathByTab, contentScriptSeenByTab, menuCommandsByTab, frameNativeTurnsByTab]) {
        store.delete(tabId);
      }
      clearTabZapperSheets(tabId);
      closeTabGMResponseStreams(tabId);
    });
  }
  const REMOVE_PARAM_DNR_CHUNK_SIZE = 250;
  const REMOVE_PARAM_DNR_STORAGE_KEY = "wblockRemoveParamDNRVersion";
  const REMOVE_PARAM_DNR_CHECK_INTERVAL_MS = 60000;
  const REMOVE_PARAM_DNR_OLD_SAFARI_FALLBACK_LIMIT = 5000;
  const REDIRECT_DNR_STATUS_REPORT_KEY = "wblockRedirectDNRStatusReportV2";
  const REDIRECT_DNR_STATUS_REPORT_THROTTLE_MS = 6 * 60 * 60 * 1000;
  let removeParamDNRInstallPromise = null, removeParamDNRInstallRerun = false, removeParamDNRInstallReconcile = false;
  let lastRemoveParamDNRCheck = 0, verifiedDNRInstall = null, dnrVerifyEpoch = 0;
  const parseSafariVersion = () => {
    const ua = globalThis.navigator?.userAgent || "";
    return { major: Number(ua.match(/Version\/(\d+)/)?.[1]) || 0, minor: Number(ua.match(/Version\/\d+\.(\d+)/)?.[1]) || 0 };
  };
  const getDNRRuntimeKey = () => {
    const reported = Number(browser.declarativeNetRequest?.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES);
    const limit = Number.isFinite(reported) && reported > 0 ? Math.floor(reported) : 0;
    const { major, minor } = parseSafariVersion();
    return `${limit}:${major}.${minor}`;
  };
  const countExtensionPathRedirects = rules => rules.filter(r => typeof r?.action?.redirect?.extensionPath === "string").length;
  const BLOCKED_COUNT_DNR_CHUNK_SIZE = 1000;
  const BLOCKED_COUNT_DNR_ID_BASE = 1660000;
  const BLOCKED_COUNT_DNR_ID_LIMIT = 1700000;
  const DNR_SLICES = {
    removeParam: { action: "getRemoveParamDNRRules", limit: REMOVE_PARAM_DNR_CHUNK_SIZE, base: 1500000, end: 1650000 },
    disabledSites: { action: "getDisabledSitesDNRRules", limit: REMOVE_PARAM_DNR_CHUNK_SIZE, base: 1650000, end: 1660000 },
    blockedCount: { action: "getBlockedCountDNRRules", limit: BLOCKED_COUNT_DNR_CHUNK_SIZE, base: BLOCKED_COUNT_DNR_ID_BASE, end: BLOCKED_COUNT_DNR_ID_LIMIT }
  };
  const DNR_TRANSLATED_RULE_BUDGET = 120000;
  const translatedRuleCost = rule => {
    const c = rule?.condition || {};
    return Math.max(1, Array.isArray(c.requestDomains) ? c.requestDomains.length : 0) + (Array.isArray(c.excludedRequestDomains) ? c.excludedRequestDomains.length : 0);
  };
  const expandIDRanges = str => {
    const parts = str ? String(str).split(",").map(Number) : [], ids = [];
    for (let i = 0; i + 1 < parts.length; i += 2) {
      if (Number.isSafeInteger(parts[i]) && Number.isSafeInteger(parts[i + 1])) {
        for (let id = parts[i]; id <= parts[i + 1]; id += 1) ids.push(id);
      }
    }
    return ids;
  };
  const inSlice = (rules, base, limit) => rules.filter(r => r && r.id >= base && r.id < limit);
  const dnrHeader = async (kind, knownVersion, preloaded) => {
    const slice = DNR_SLICES[kind], isDisabled = kind === "disabledSites", isCounter = kind === "blockedCount";
    if (isDisabled && preloaded === null) return null;
    const chunk = preloaded?.ok === true ? preloaded : await sendQueuedNativeMessage({
      action: slice.action, offset: 0, limit: slice.limit, ...(knownVersion && { knownVersion })
    });
    if (isDisabled && (!chunk || chunk.ok === undefined || (chunk.ok === true && chunk.count === undefined))) return null;
    if (chunk?.ok !== true) throw new Error(chunk?.error || `Failed to load ${slice.action}`);
    if (kind === "removeParam" && Array.isArray(chunk.searchRedirects)) updateSearchRedirects(chunk.searchRedirects);
    const enabled = chunk.enabled === true, version = String(chunk.version || "");
    const count = isCounter && !enabled ? 0 : Number(chunk.count);
    if (!Number.isSafeInteger(count) || count < 0) throw new Error(`Invalid rule count for ${slice.action}`);
    return {
      action: slice.action, limit: slice.limit, kind, counter: isCounter, version, count, enabled,
      countVersion: isCounter ? `${enabled}:${version}` : null, unchanged: chunk.unchanged === true,
      ruleIdBase: Number(chunk.ruleIdBase) || slice.base, ruleIdLimit: Number(chunk.ruleIdLimit) || slice.end,
      rules: Array.isArray(chunk.rules) ? chunk.rules.slice() : []
    };
  };
  const loadDNRRules = async header => {
    if (header.unchanged && header.count) header = await dnrHeader(header.kind);
    const { action, limit, count, version, rules } = header;
    while (rules.length < count) {
      const offset = rules.length;
      if (!offset || (!header.counter && offset % limit)) throw new Error(`${action} returned a short page at ${offset}`);
      const chunk = await sendQueuedNativeMessage({ action, offset, limit });
      if (chunk?.ok !== true || String(chunk.version || "") !== version || !Array.isArray(chunk.rules) || !chunk.rules.length) {
        throw new Error(chunk?.error || `Missing or inconsistent ${action} chunk at ${offset}`);
      }
      rules.push(...chunk.rules);
    }
    if (rules.length !== count) throw new Error(`${action} expected ${count} rules, got ${rules.length}`);
    return header;
  };
  const legacySafariRemoveParamRule = rule => {
    if (!rule || !rule.condition) return rule;
    if (typeof rule.action?.redirect?.regexSubstitution === "string") return null;
    const condition = { ...rule.condition };
    if (condition.initiatorDomains || condition.excludedInitiatorDomains) return null;
    if (Array.isArray(condition.excludedRequestDomains) && condition.excludedRequestDomains.length > 0) return null;
    if (Array.isArray(condition.requestDomains) && condition.requestDomains.length > 0) {
      if (rule.action?.type === "allow" && !condition.urlFilter && condition.requestDomains.length === 1) {
        condition.urlFilter = `||${condition.requestDomains[0]}^`;
        delete condition.requestDomains;
      } else if (!condition.regexFilter && condition.requestDomains.length === 1 && (!condition.urlFilter || condition.urlFilter.startsWith("^"))) {
        condition.urlFilter = `||${condition.requestDomains[0]}^*${condition.urlFilter || ""}`;
        delete condition.requestDomains;
      } else { return null; }
    }
    return { ...rule, condition };
  };
  const reportRedirectDNRStatus = async (installedRedirects, version) => {
    try {
      const hostAccess = await browser.permissions.contains({ origins: ["*://*/*"] }).catch(() => false);
      const privateAccess = typeof browser.extension?.isAllowedIncognitoAccess === "function"
        ? await browser.extension.isAllowedIncognitoAccess().catch(() => null)
        : null;
      const status = { installedRedirects, version, hostAccess, privateAccess, at: Date.now() };
      const lastReport = (await browser.storage.local.get(REDIRECT_DNR_STATUS_REPORT_KEY))?.[REDIRECT_DNR_STATUS_REPORT_KEY];
      const shouldReport = !lastReport || lastReport.version !== version || lastReport.installedRedirects !== installedRedirects
        || lastReport.hostAccess !== hostAccess || lastReport.privateAccess !== privateAccess
        || Date.now() - (lastReport.at || 0) >= REDIRECT_DNR_STATUS_REPORT_THROTTLE_MS;
      if (shouldReport) {
        const response = await sendPriorityNativeMessage({ action: "reportRedirectDNRStatus", version, installedRedirects, hostAccess, privateAccess });
        if (response?.ok !== true) throw new Error("Native host did not save redirect status");
        await browser.storage.local.set({ [REDIRECT_DNR_STATUS_REPORT_KEY]: status });
      }
    } catch (error) {
      console.warn("[wBlock] Failed to report redirect DNR status:", error);
      logSupportDiagnostic({ event: "dnr_status_report_failed", error: errMsg(error) });
    }
  };
  const DNR_REJECTED_RULE_RETRIES = 16;
  const DNR_LOAD_RETRIES = 5;
  const DNR_ASCII_CONDITION_KEYS = ["urlFilter", "regexFilter", "domains", "excludedDomains", "requestDomains", "excludedRequestDomains", "initiatorDomains", "excludedInitiatorDomains"];
  const isASCII = s => typeof s === "string" && !/[^\x00-\x7f]/.test(s);
  const hasASCIICondition = rule => {
    const cond = rule?.condition;
    if (!cond || typeof cond !== "object") return true;
    return DNR_ASCII_CONDITION_KEYS.every(key => {
      const v = cond[key];
      return v === undefined || (typeof v === "string" ? isASCII(v) : !Array.isArray(v) || v.every(isASCII));
    });
  };
  const dnrRulePriority = rule => (Number.isFinite(rule?.priority) ? rule.priority : 1);
  const withoutRedirectsBeneath = (rules, lostAllowPriority) => (
    lostAllowPriority > 0 ? rules.filter(rule => rule?.action?.type === "allow" || dnrRulePriority(rule) > lostAllowPriority) : rules
  );
  const logDroppedDNRRules = (event, ids, fields = {}) => {
    if (ids.length) logSupportDiagnostic({ event, count: ids.length, ids: ids.slice(0, 10).join(","), ...fields });
  };
  const prepareRemoveParamRulesForRuntime = async rules => {
    const dnr = browser.declarativeNetRequest;
    const reported = Number(dnr?.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES);
    const modernConditionSupport = Number.isFinite(reported) && reported > 0;
    let prepared = rules.slice();
    if (!modernConditionSupport) {
      const legacyRules = rules.map(legacySafariRemoveParamRule);
      let lostLegacyAllowPriority = 0;
      for (let i = 0; i < rules.length; i += 1) {
        if (rules[i]?.action?.type === "allow" && !legacyRules[i]) lostLegacyAllowPriority = Math.max(lostLegacyAllowPriority, dnrRulePriority(rules[i]));
      }
      prepared = withoutRedirectsBeneath(legacyRules.filter(Boolean), lostLegacyAllowPriority);
    }
    const checked = [], { major: safariVersion, minor } = parseSafariVersion(), droppedByReason = new Map();
    let lostAllowPriority = 0;
    for (const rule of prepared) {
      const isAllow = rule.action?.type === "allow";
      const hasRegexSubstitution = typeof rule.action?.redirect?.regexSubstitution === "string";
      const regexSubstitutionSupported = !hasRegexSubstitution || safariVersion >= 17;
      const methodSupported = !rule.condition?.requestMethods || safariVersion >= 26;
      const initiatorSupported = !(rule.condition?.initiatorDomains || rule.condition?.excludedInitiatorDomains)
        || safariVersion > 18 || (safariVersion === 18 && minor >= 4);
      const asciiSupported = isAllow || hasASCIICondition(rule);
      const regex = rule.condition?.regexFilter;
      const regexSupported = !regex || typeof dnr.isRegexSupported !== "function"
        || (await dnr.isRegexSupported({ regex, isCaseSensitive: rule.condition?.isUrlFilterCaseSensitive === true, ...(hasRegexSubstitution ? { requireCapturing: true } : {}) })).isSupported;
      if (isAllow && regexSubstitutionSupported && regexSupported && (!methodSupported || !initiatorSupported)) {
        const nextCond = { ...rule.condition };
        if (!methodSupported) delete nextCond.requestMethods;
        if (!initiatorSupported) { delete nextCond.initiatorDomains; delete nextCond.excludedInitiatorDomains; }
        checked.push({ ...rule, condition: nextCond });
        continue;
      }
      if (regexSubstitutionSupported && methodSupported && initiatorSupported && asciiSupported && regexSupported) {
        checked.push(rule);
      } else if (isAllow) {
        const reason = !regexSubstitutionSupported ? "Safari regexSubstitution unavailable"
          : !methodSupported ? "Safari requestMethods unavailable"
          : !initiatorSupported ? "Safari initiatorDomains unavailable" : "Safari regex compiler";
        let ids = droppedByReason.get(reason);
        if (!ids) { ids = []; droppedByReason.set(reason, ids); }
        ids.push(rule.id);
        lostAllowPriority = Math.max(lostAllowPriority, dnrRulePriority(rule));
      }
    }
    for (const [reason, ids] of droppedByReason) logDroppedDNRRules("dnr_rule_unsupported", ids, { reason });
    return {
      prepared: withoutRedirectsBeneath(checked, lostAllowPriority),
      reportedLimit: modernConditionSupport ? Math.floor(reported) : REMOVE_PARAM_DNR_OLD_SAFARI_FALLBACK_LIMIT
    };
  };
  const installRemoveParamDNRRules = async ({ forceReconcile = false, preloaded = null } = {}) => {
    const dnr = browser.declarativeNetRequest;
    if (typeof dnr?.updateDynamicRules !== "function") return;
    const epoch = dnrVerifyEpoch, runtimeKey = getDNRRuntimeKey();
    const finishVerified = async (ver, countVer, installedRedirects, disabledVer) => {
      if (epoch === dnrVerifyEpoch) verifiedDNRInstall = { version: ver, countVersion: countVer, installedRedirects, disabledVersion: disabledVer, runtimeKey };
      await reportRedirectDNRStatus(installedRedirects, ver);
    };
    const stored = preloaded && Object.hasOwn(preloaded, "storedState")
      ? preloaded.storedState
      : (await browser.storage.local.get(REMOVE_PARAM_DNR_STORAGE_KEY))?.[REMOVE_PARAM_DNR_STORAGE_KEY];
    const saved = stored && typeof stored === "object" ? stored : null;
    const [rpHeader, dsHeader] = await Promise.all([
      dnrHeader("removeParam", verifiedDNRInstall?.version || saved?.version, preloaded?.rpResponse),
      dnrHeader("disabledSites", verifiedDNRInstall?.disabledVersion || saved?.disabledVersion, preloaded?.dsResponse)
    ]);
    let bcHeader = null;
    if (canDisplayActionCount && Number(dnr.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES) > 0) {
      bcHeader = await dnrHeader("blockedCount", verifiedDNRInstall?.countVersion || saved?.countVersion, preloaded?.bcResponse)
        .catch(error => console.warn("[wBlock] Failed to load blocked-count DNR rules:", error));
    }
    if (!forceReconcile && verifiedDNRInstall && verifiedDNRInstall.runtimeKey === runtimeKey
      && verifiedDNRInstall.version === rpHeader.version && (!dsHeader || verifiedDNRInstall.disabledVersion === dsHeader.version)
      && saved && saved.version === rpHeader.version && (!dsHeader || saved.disabledVersion === dsHeader.version)
      && (!bcHeader || verifiedDNRInstall.countVersion === bcHeader.countVersion)) {
      await reportRedirectDNRStatus(verifiedDNRInstall.installedRedirects, rpHeader.version);
      return;
    }
    const setActionCountDisplay = enabled => dnr.setExtensionActionOptions({ displayActionCountAsBadgeText: enabled })
      .catch(error => console.warn("[wBlock] Failed to set action count display:", error));
    const baseMatchesHeaders = saved && saved.runtimeKey === runtimeKey && saved.version === rpHeader.version && typeof saved.count === "number"
      && (!bcHeader || (saved.countVersion === bcHeader.countVersion && typeof saved.countCount === "number"));
    const storedMatchesHeaders = baseMatchesHeaders && (!dsHeader || (saved.disabledVersion === dsHeader.version && typeof saved.disabledCount === "number"));
    if (!forceReconcile && storedMatchesHeaders && rpHeader.unchanged && (!dsHeader || dsHeader.unchanged)
      && (!bcHeader || bcHeader.unchanged) && typeof saved.installedRedirects === "number") {
      if (bcHeader) await setActionCountDisplay(bcHeader.enabled);
      await finishVerified(rpHeader.version, bcHeader ? bcHeader.countVersion : saved.countVersion, saved.installedRedirects, dsHeader ? dsHeader.version : saved.disabledVersion);
      return;
    }
    const sameIDs = (actual, expected) => {
      if (actual.length !== expected.length) return false;
      const ids = new Set(expected.map(rule => rule.id));
      return actual.every(rule => ids.delete(rule.id));
    };
    const idRanges = rules => {
      const ranges = [];
      for (const id of rules.map(r => r.id).sort((a, b) => a - b)) {
        if (ranges[ranges.length - 1] === id - 1) ranges[ranges.length - 1] = id;
        else ranges.push(id, id);
      }
      return ranges.join(",");
    };
    if (!forceReconcile && dsHeader && !dsHeader.unchanged && baseMatchesHeaders && rpHeader.unchanged
      && (!bcHeader || bcHeader.unchanged) && typeof saved.installedRedirects === "number" && typeof saved.disabledIDs === "string") {
      try {
        const loadedDisabled = await loadDNRRules(dsHeader);
        const { prepared: preparedDisabled } = await prepareRemoveParamRulesForRuntime(loadedDisabled.rules);
        if (preparedDisabled.length === loadedDisabled.rules.length) {
          const prevIDs = expandIDRanges(saved.disabledIDs);
          const verifyIDs = Array.from(new Set([...prevIDs, ...preparedDisabled.map(r => r.id)]));
          if (verifyIDs.length) {
            verifiedDNRInstall = null;
            await browser.storage.local.remove(REMOVE_PARAM_DNR_STORAGE_KEY);
            await dnr.updateDynamicRules({ ...(prevIDs.length && { removeRuleIds: prevIDs }), addRules: preparedDisabled });
            if (Number(dnr.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES) > 0 && typeof dnr.getDynamicRules === "function") {
              const actualDisabled = await dnr.getDynamicRules({ ruleIds: verifyIDs }).catch(() => null);
              if (Array.isArray(actualDisabled) && !sameIDs(actualDisabled, preparedDisabled)) throw new Error("Disabled-site DNR verification mismatch");
            }
          }
          await browser.storage.local.set({
            [REMOVE_PARAM_DNR_STORAGE_KEY]: { ...saved, disabledVersion: loadedDisabled.version, disabledCount: preparedDisabled.length, disabledIDs: idRanges(preparedDisabled) }
          });
          if (bcHeader) await setActionCountDisplay(bcHeader.enabled);
          await finishVerified(rpHeader.version, bcHeader ? bcHeader.countVersion : saved.countVersion, saved.installedRedirects, loadedDisabled.version);
          return;
        }
      } catch (error) {
        verifiedDNRInstall = null;
        console.warn("[wBlock] Disabled-site DNR fast swap fell back to full reconcile:", error);
      }
    }
    const dynamicRules = typeof dnr.getDynamicRules === "function" ? await dnr.getDynamicRules() : [];
    const trackedRules = inSlice(dynamicRules, rpHeader.ruleIdBase, rpHeader.ruleIdLimit);
    const trackedDisabledRules = dsHeader ? inSlice(dynamicRules, dsHeader.ruleIdBase, dsHeader.ruleIdLimit) : [];
    const trackedCountRules = inSlice(dynamicRules, BLOCKED_COUNT_DNR_ID_BASE, BLOCKED_COUNT_DNR_ID_LIMIT);
    if (storedMatchesHeaders && saved.ruleIDs === idRanges(trackedRules)
      && (!dsHeader || saved.disabledIDs === idRanges(trackedDisabledRules)) && saved.countIDs === idRanges(trackedCountRules)) {
      if (bcHeader) await setActionCountDisplay(bcHeader.enabled);
      await finishVerified(rpHeader.version, saved.countVersion, countExtensionPathRedirects(trackedRules), dsHeader ? dsHeader.version : saved.disabledVersion);
      return;
    }
    const { version, ruleIdBase, ruleIdLimit, rules } = await loadDNRRules(rpHeader);
    const loadedDisabled = dsHeader ? await loadDNRRules(dsHeader) : null;
    const unrelatedDynamicCount = Math.max(0, dynamicRules.length - trackedRules.length - trackedDisabledRules.length - trackedCountRules.length);
    const sessionRules = typeof dnr.getSessionRules === "function" ? await dnr.getSessionRules() : [];
    let translatedBudget = DNR_TRANSLATED_RULE_BUDGET - sessionRules.reduce((n, r) => n + translatedRuleCost(r), 0);
    let byteBudget = 8 * 1024 * 1024;
    const utf8Encoder = new TextEncoder();
    const admitRules = (candidates, capacity) => {
      const admitted = [];
      for (const rule of candidates) {
        const cost = translatedRuleCost(rule), bytes = utf8Encoder.encode(JSON.stringify(rule)).length;
        if (admitted.length >= capacity || cost > translatedBudget || bytes > byteBudget) {
          if (rule.action?.type === "allow") return { admitted: [], allowOverflow: true };
          continue;
        }
        admitted.push(rule); translatedBudget -= cost; byteBudget -= bytes;
      }
      return { admitted, allowOverflow: false };
    };
    const prepDisabled = await prepareRemoveParamRulesForRuntime(loadedDisabled?.rules || []);
    let reportedLimit = prepDisabled.reportedLimit;
    const disabledCapacity = loadedDisabled ? Math.max(0, Math.min(loadedDisabled.ruleIdLimit - loadedDisabled.ruleIdBase, reportedLimit - unrelatedDynamicCount - sessionRules.length)) : 0;
    const disabledAdmit = admitRules(prepDisabled.prepared, disabledCapacity);
    let disabledProtectionFailed = Boolean(loadedDisabled && (prepDisabled.prepared.length < loadedDisabled.rules.length || disabledAdmit.allowOverflow));
    let installDisabledRules = disabledProtectionFailed ? [] : disabledAdmit.admitted;
    let installRules = [];
    if (!disabledProtectionFailed) {
      const { prepared, reportedLimit: rpReportedLimit } = await prepareRemoveParamRulesForRuntime(rules);
      reportedLimit = rpReportedLimit;
      const availableCapacity = Math.max(0, Math.min(ruleIdLimit - ruleIdBase, reportedLimit - unrelatedDynamicCount - sessionRules.length - installDisabledRules.length));
      const protectiveRules = prepared.filter(rule => rule?.action?.type === "allow");
      const redirectRules = prepared.filter(rule => rule?.action?.type !== "allow");
      const rank = rule => (rule.action?.redirect?.extensionPath || typeof rule.action?.redirect?.regexSubstitution === "string") ? 2 :
        (!rule.condition?.domains && !rule.condition?.requestDomains && (!rule.condition?.urlFilter || rule.condition.urlFilter.startsWith("^")) ? 1 : 0);
      redirectRules.sort((a, b) => rank(b) - rank(a));
      installRules = admitRules(protectiveRules.concat(redirectRules), availableCapacity).admitted;
    }
    const blockedCount = bcHeader && !disabledProtectionFailed
      ? await loadDNRRules(bcHeader).catch(error => { console.warn("[wBlock] Failed to load blocked-count DNR rules:", error); return null; })
      : null;
    const otherDynamicCount = unrelatedDynamicCount + installDisabledRules.length + installRules.length;
    const countCapacity = Math.max(0, reportedLimit - sessionRules.length - 2 * otherDynamicCount - 100);
    let translatedRemaining = DNR_TRANSLATED_RULE_BUDGET - installDisabledRules.concat(
      installRules, sessionRules,
      dynamicRules.filter(r => r && !(r.id >= ruleIdBase && r.id < ruleIdLimit)
        && !(dsHeader && r.id >= dsHeader.ruleIdBase && r.id < dsHeader.ruleIdLimit)
        && !(r.id >= BLOCKED_COUNT_DNR_ID_BASE && r.id < BLOCKED_COUNT_DNR_ID_LIMIT))
    ).reduce((sum, rule) => sum + translatedRuleCost(rule), 0);
    let installCountRules = [];
    if (blockedCount?.enabled) {
      const allows = blockedCount.rules.filter(r => r?.action?.type === "allow");
      const allowCost = allows.reduce((sum, rule) => sum + translatedRuleCost(rule), 0);
      if (allows.length <= countCapacity && allowCost <= translatedRemaining) {
        installCountRules = allows.slice();
        translatedRemaining -= allowCost;
        for (const rule of blockedCount.rules) {
          if (installCountRules.length >= countCapacity) break;
          if (!rule?.action || rule.action.type === "allow") continue;
          const cost = translatedRuleCost(rule);
          if (cost > translatedRemaining) continue;
          translatedRemaining -= cost;
          installCountRules.push(rule);
        }
      }
    }
    const countVersion = blockedCount?.countVersion ?? null;
    const sameRuntime = !disabledProtectionFailed && saved?.runtimeKey === runtimeKey;
    const disabledCurrent = !dsHeader || (sameRuntime && saved.disabledVersion === loadedDisabled.version && saved.disabledCount === installDisabledRules.length && sameIDs(trackedDisabledRules, installDisabledRules));
    const removeParamCurrent = sameRuntime && saved.version === version && saved.count === installRules.length && sameIDs(trackedRules, installRules);
    const countCurrent = !disabledProtectionFailed && (blockedCount
      ? sameRuntime && saved.countVersion === countVersion && sameIDs(trackedCountRules, installCountRules)
      : removeParamCurrent && (!bcHeader || saved.countVersion === bcHeader.countVersion) && saved.countIDs === idRanges(trackedCountRules));
    if (blockedCount) await setActionCountDisplay(blockedCount.enabled);
    if (disabledCurrent && removeParamCurrent && countCurrent) {
      const installedRedirects = countExtensionPathRedirects(trackedRules);
      if (saved.ruleIDs == null || (dsHeader && saved.disabledIDs == null) || saved.installedRedirects !== installedRedirects) {
        await browser.storage.local.set({
          [REMOVE_PARAM_DNR_STORAGE_KEY]: {
            ...saved, runtimeKey, installedRedirects, ruleIDs: idRanges(trackedRules),
            ...(dsHeader && { disabledIDs: idRanges(trackedDisabledRules) }), countIDs: idRanges(trackedCountRules)
          }
        });
      }
      await finishVerified(version, saved.countVersion, installedRedirects, dsHeader ? loadedDisabled.version : saved.disabledVersion);
      return;
    }
    verifiedDNRInstall = null;
    if (saved) await browser.storage.local.remove(REMOVE_PARAM_DNR_STORAGE_KEY);
    const replaceCountRules = !countCurrent || ((!removeParamCurrent || !disabledCurrent) && trackedCountRules.length > 0);
    if (replaceCountRules && trackedCountRules.length > 0) {
      await dnr.updateDynamicRules({ removeRuleIds: trackedCountRules.map(r => r.id) });
    }
    const installBatch = async (batchRules, removeRuleIds, { failClosedAllows = false } = {}) => {
      const rejectedIds = [];
      let rejections = 0, loadFailures = 0, lastRejectError = "";
      const halveActions = message => {
        const allows = batchRules.filter(r => r.action?.type === "allow");
        const actions = batchRules.filter(r => r.action?.type !== "allow");
        batchRules = actions.length ? allows.concat(actions.slice(0, Math.floor(actions.length / 2))) : [];
        logSupportDiagnostic({ event: "dnr_budget_reduced", count: batchRules.length, error: message });
      };
      while (batchRules.length || removeRuleIds) {
        try {
          await dnr.updateDynamicRules({ ...(removeRuleIds && { removeRuleIds }), addRules: batchRules });
          // Safari can report success after failing to compile the rules and rolling them back.
          if (batchRules.length && !(await getDynamicRuleById(dnr, batchRules[batchRules.length - 1].id))) {
            throw new Error("Unable to load declarativeNetRequest rules (rolled back)");
          }
          break;
        } catch (error) {
          const message = errMsg(error);
          const id = Number(message.match(/rule with id (\d+)/i)?.[1]);
          const rejected = batchRules.find(r => r.id === id);
          if (rejected) {
            rejectedIds.push(id);
            lastRejectError = message;
            batchRules = rejected.action?.type === "allow"
              ? (failClosedAllows ? [] : withoutRedirectsBeneath(batchRules.filter(r => r.id !== id), dnrRulePriority(rejected)))
              : batchRules.filter(r => r.id !== id);
            if (++rejections > DNR_REJECTED_RULE_RETRIES && batchRules.some(r => r.action?.type !== "allow")) halveActions(message);
          } else if (/quota|limit|maximum|too many|compiled rule/i.test(message) && batchRules.length) {
            halveActions(message);
          } else if (/unable to load declarativeNetRequest/i.test(message) && batchRules.length && ++loadFailures <= DNR_LOAD_RETRIES) {
            // Retry the full set once, then shrink it. If even a small set fails, the rules aren't the problem.
            if (loadFailures > 1) halveActions(message);
            if (!batchRules.length) throw error;
          } else {
            logDroppedDNRRules("dnr_rule_rejected", rejectedIds, { error: lastRejectError });
            throw error;
          }
        }
      }
      logDroppedDNRRules("dnr_rule_rejected", rejectedIds, { error: lastRejectError });
      return batchRules;
    };
    if (dsHeader && !disabledCurrent) {
      const removeDisabledIDs = trackedDisabledRules.length ? trackedDisabledRules.map(r => r.id) : undefined;
      if (installDisabledRules.length || removeDisabledIDs) {
        installDisabledRules = await installBatch(installDisabledRules, removeDisabledIDs, { failClosedAllows: true });
      }
      if (loadedDisabled.rules.length > 0 && installDisabledRules.length < loadedDisabled.rules.length) {
        disabledProtectionFailed = true;
        installDisabledRules = []; installRules = []; installCountRules = [];
      }
    }
    if (!removeParamCurrent || (disabledProtectionFailed && trackedRules.length > 0)) {
      try {
        installRules = await installBatch(installRules, trackedRules.map(r => r.id));
      } catch (error) {
        if (!disabledProtectionFailed && trackedCountRules.length && bcHeader?.enabled && saved?.countVersion === bcHeader.countVersion && saved.countIDs === idRanges(trackedCountRules)) {
          await dnr.updateDynamicRules({ addRules: trackedCountRules }).catch(e => console.warn("[wBlock] Could not restore counters:", e));
        }
        throw error;
      }
    }
    let persistedCountVersion = countVersion;
    if (!disabledProtectionFailed && replaceCountRules && installCountRules.length > 0) {
      try { installCountRules = await installBatch(installCountRules); }
      catch (error) { persistedCountVersion = null; logSupportDiagnostic({ event: "dnr_counter_install_failed", error: String(error) }); }
    }
    const actual = await dnr.getDynamicRules();
    if (dsHeader && !sameIDs(inSlice(actual, dsHeader.ruleIdBase, dsHeader.ruleIdLimit), installDisabledRules)) {
      await reportRedirectDNRStatus(0, version);
      throw new Error("Safari installed a different set of disabled-site dynamic rules than requested");
    }
    if (!sameIDs(inSlice(actual, ruleIdBase, ruleIdLimit), installRules)) {
      await reportRedirectDNRStatus(0, version);
      throw new Error("Safari installed a different set of dynamic rules than requested");
    }
    if (disabledProtectionFailed) { await reportRedirectDNRStatus(0, version); return; }
    const counters = inSlice(actual, BLOCKED_COUNT_DNR_ID_BASE, BLOCKED_COUNT_DNR_ID_LIMIT);
    if (!sameIDs(counters, installCountRules)) {
      persistedCountVersion = null;
      if (counters.length) await dnr.updateDynamicRules({ removeRuleIds: counters.map(r => r.id) });
      installCountRules = [];
    }
    const installedRedirects = countExtensionPathRedirects(installRules);
    await browser.storage.local.set({
      [REMOVE_PARAM_DNR_STORAGE_KEY]: {
        version, count: installRules.length, countVersion: persistedCountVersion, countCount: installCountRules.length,
        ruleIDs: idRanges(installRules), countIDs: idRanges(installCountRules), runtimeKey, installedRedirects,
        ...(dsHeader && { disabledVersion: loadedDisabled.version, disabledCount: installDisabledRules.length, disabledIDs: idRanges(installDisabledRules) })
      }
    });
    await finishVerified(version, persistedCountVersion, installedRedirects, dsHeader ? loadedDisabled.version : undefined);
  };
  const runRemoveParamDNRInstall = options => installRemoveParamDNRRules(options).catch(error => {
    const errorMessage = errMsg(error);
    console.error(`[wBlock] Failed to install removeparam DNR rules: ${errorMessage}`, error);
    logSupportDiagnostic({ event: "dnr_install_failed", error: errorMessage });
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
        await runRemoveParamDNRInstall({ forceReconcile, preloaded: dnrEpoch === dnrVerifyEpoch ? preloadedData : null });
      } while (removeParamDNRInstallRerun);
    })().finally(() => { removeParamDNRInstallPromise = null; });
    return removeParamDNRInstallPromise;
  };
  const resetSyncCachesAndResync = () => {
    clearDocumentStartSessionCache();
    gpcSyncEpoch += 1; dnrVerifyEpoch += 1; dynamicScriptsSyncEpoch += 1; dynamicMutationEpoch += 1;
    lastSyncedGPCEnabled = noAutoplayLoaded = lastSyncedDynamicScriptsSignature = zapperAllUrlsFallbackKey = verifiedDNRInstall = null;
    lastPersistedZapperHasRules = lastPersistedWarmFilterStateKey = null;
    lastGPCSync = lastNoAutoplaySync = lastDynamicScriptsSync = lastUserscriptReRegisterAt = 0;
    sawPausedBlocking = false;
    pendingZapperHosts.clear();
    warmScriptletRegistry.reset();
    warmProceduralRegistry.reset();
    scheduleInstallRemoveParamDNRRules(true, { reconcile: true });
    syncNoAutoplayScripts(true);
    syncGlobalPrivacyControl();
    syncDynamicContentScripts(true, null, { reRegister: true });
  };
  browser.runtime.onInstalled?.addListener(resetSyncCachesAndResync);
  browser.runtime.onStartup?.addListener(resetSyncCachesAndResync);
  const zapContextMenus = browser.contextMenus ?? browser.menus;
  if (zapContextMenus) {
    const ZAP_MENU_ID = "wblock-zap-element";
    let zapMenuSync = Promise.resolve();
    let zapMenuEnabled = null;
    // `enabled` comes from the app's setting (#1304). Without it, the last known choice applies.
    syncZapContextMenu = enabled => {
      const props = {
        title: browser.i18n?.getMessage?.("context_menu_zap_element") || "Element Zapper",
        // Right-clicking text selects the word, so without "selection" the item seems to
        // come and go. Safari may list it twice in text boxes; that is the lesser problem.
        contexts: ["page", "selection", "link", "image", "video", "audio", "frame"],
        documentUrlPatterns: ["http://*/*", "https://*/*"]
      };
      zapMenuSync = zapMenuSync.then(async () => {
        if (typeof enabled === "boolean") {
          if (zapMenuEnabled === enabled) return;
          zapMenuEnabled = enabled;
          await browser.storage?.local?.set?.({ [ZAP_MENU_ENABLED_KEY]: enabled });
        } else if (zapMenuEnabled === null) {
          const stored = await browser.storage?.local?.get?.(ZAP_MENU_ENABLED_KEY);
          zapMenuEnabled = stored?.[ZAP_MENU_ENABLED_KEY] !== false;
        }
        if (!zapMenuEnabled) {
          await zapContextMenus.removeAll();
          return;
        }
        if (typeof zapContextMenus.update === "function") {
          try {
            await zapContextMenus.update(ZAP_MENU_ID, props);
            return;
          } catch (_) {}
        }
        await zapContextMenus.removeAll();
        await zapContextMenus.create({ id: ZAP_MENU_ID, ...props });
      }).catch(error => console.warn("[wBlock] Element Zapper menu setup failed:", error));
    };
    syncZapContextMenu();
    browser.runtime.onInstalled?.addListener(() => syncZapContextMenu());
    browser.runtime.onStartup?.addListener(() => syncZapContextMenu());
    zapContextMenus.onClicked.addListener(async (info, tab) => {
      if (info.menuItemId !== ZAP_MENU_ID || typeof tab?.id !== "number") return;
      if (isCloudflareChallengeURL(info.frameUrl) || isCloudflareChallengeURL(tab.url)) return;
      const frameId = typeof info.frameId === "number" ? info.frameId : 0;
      if (typeof browser.scripting?.executeScript === "function") {
        await injectFiles({ tabId: tab.id, frameIds: [frameId] }, ["zapper-content.js", "zapper-picker.js"]);
      }
      browser.tabs.sendMessage(tab.id, { type: "wblock:zapper:activate", temporary: false, fromContextMenu: true }, { frameId }).catch(() => {});
    });
  }
  const warmUpNativeHost = async () => {
    if (realPageNativeRequestStarted) return;
    try { await requestConfigurationCoalesced({}, NATIVE_WARMUP_URL, undefined); }
    catch (error) { console.warn("[wBlock] Native host warm-up failed:", error); }
  };
  const syncExtensionStartupState = () => {
    const includeBlockedCount = canDisplayActionCount && Number(browser.declarativeNetRequest?.MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES) > 0;
    const startupFetch = (async () => {
      const storage = browser.storage?.local?.get
        ? await browser.storage.local.get([
          REMOVE_PARAM_DNR_STORAGE_KEY, SEARCH_REDIRECTS_STORAGE_KEY, ZAPPER_HAS_RULES_CACHE_KEY,
          USERSCRIPTS_ACTIVE_CACHE_KEY, WARM_FILTER_STATE_CACHE_KEY, NO_AUTOPLAY_ENABLED_KEY, NO_AUTOPLAY_NATIVE_MIGRATED_KEY
        ]).catch(() => ({}))
        : {};
      if (Array.isArray(storage?.[SEARCH_REDIRECTS_STORAGE_KEY]) && compiledSearchRedirects === null) {
        compiledSearchRedirects = compileSearchRedirects(storage[SEARCH_REDIRECTS_STORAGE_KEY]);
      }
      const storedDNRState = storage?.[REMOVE_PARAM_DNR_STORAGE_KEY];
      const str = v => (typeof v === "string" ? v : null);
      const knownRPVersion = str(storedDNRState?.version);
      const knownDSVersion = str(storedDNRState?.disabledVersion);
      const knownBCVersion = includeBlockedCount ? str(storedDNRState?.countVersion) : null;
      const raw = await sendPriorityNativeMessage({
        action: "getExtensionStartupState", includeBlockedCount,
        removeParamLimit: REMOVE_PARAM_DNR_CHUNK_SIZE, disabledSitesLimit: REMOVE_PARAM_DNR_CHUNK_SIZE, blockedCountLimit: BLOCKED_COUNT_DNR_CHUNK_SIZE,
        ...(knownRPVersion ? { knownRemoveParamVersion: knownRPVersion } : {}),
        ...(knownDSVersion ? { knownDisabledSitesVersion: knownDSVersion } : {}),
        ...(knownBCVersion ? { knownBlockedCountVersion: knownBCVersion } : {})
      }).catch(() => null);
      const valid = raw?.ok === true && [raw.dynamicScripts, raw.noAutoplay, raw.globalPrivacyControl, raw.removeParamDNR].every(v => v && typeof v === "object");
      if (valid && Array.isArray(raw.searchRedirects)) updateSearchRedirects(raw.searchRedirects);
      return { storage, storedDNRState, response: valid ? raw : null };
    })();
    scheduleInstallRemoveParamDNRRules(true, {
      preloaded: startupFetch.then(({ storedDNRState, response }) => ({
        storedState: storedDNRState,
        rpResponse: response ? response.removeParamDNR : null,
        dsResponse: response ? (response.disabledSitesDNR ?? null) : undefined,
        bcResponse: response && includeBlockedCount ? response.blockedCountDNR : null
      }))
    });
    syncNoAutoplayScripts(false, startupFetch.then(({ storage, response }) => ({ storage, response: response ? response.noAutoplay : null })));
    syncGlobalPrivacyControl(startupFetch.then(({ response }) => (response ? response.globalPrivacyControl : null)));
    syncDynamicContentScripts(false, startupFetch.then(({ storage, response }) => ({
      storedZapperHasRules: typeof storage?.[ZAPPER_HAS_RULES_CACHE_KEY] === "boolean" ? storage[ZAPPER_HAS_RULES_CACHE_KEY] : undefined,
      storedUserScriptsActive: typeof storage?.[USERSCRIPTS_ACTIVE_CACHE_KEY] === "boolean" ? storage[USERSCRIPTS_ACTIVE_CACHE_KEY] : undefined,
      storedWarmFilterStateKey: typeof storage?.[WARM_FILTER_STATE_CACHE_KEY] === "string" ? storage[WARM_FILTER_STATE_CACHE_KEY] : undefined,
      response: response ? response.dynamicScripts : null
    })));
  };
  configCacheHydration.then(warmUpNativeHost);
  refreshActionStateForActiveTabs();
  syncExtensionStartupState();
  browser.runtime.onMessage.addListener((request, sender, sendResponse) => {
    if (request?.type === MessageType.InitContentScript) {
      realPageNativeRequestStarted = true;
      if (sender?.frameId === 0 && typeof sender.tab?.id === "number" && sender.url) void maybeRedirectSearchTab(sender.tab.id, sender.url);
    }
    scheduleInstallRemoveParamDNRRules(false);
    syncNoAutoplayScripts();
    syncGlobalPrivacyControl();
    syncDynamicContentScripts();
    if (!canRegisterNoAutoplay && request?.type === MessageType.InitContentScript
      && typeof sender?.tab?.id === "number" && Number.isSafeInteger(sender.frameId) && !isCloudflareChallengeURL(sender.url)) {
      const target = { tabId: sender.tab.id, frameIds: [sender.frameId] };
      isNoAutoplayActive().then(active => { if (active) injectNoAutoplay(target); }, () => {});
      dynamicScriptsSync.then(() => {
        if (userScriptsActiveState === true) void injectUserScripts(target);
        if (zapperActiveState && (!Array.isArray(zapperActiveHostsState) || zapperActiveHostsState.length === 0
          || zapperActiveHostsState.length > ZAPPER_MAX_EXPLICIT_HOSTS
          || zapperMatchesForHosts(zapperActiveHostsState).includes("<all_urls>")
          || zapperHostMatchesUrl(sender.url, zapperActiveHostsState))) {
          void injectZapperContent(target);
        }
      }, () => {});
    }
    Promise.resolve().then(() => handleMessages(request, sender)).then(sendResponse, error => sendResponse({ ok: false, error: errMsg(error) }));
    return true;
  });
})(browser);
