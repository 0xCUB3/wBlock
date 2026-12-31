const NO_AUTOPLAY_ENABLED_KEY = 'wblock.noAutoplay.enabled.v1';
const NO_AUTOPLAY_ALLOW_PREFIX = 'wblock.noAutoplayAllow.v1:';
const NO_AUTOPLAY_NATIVE_MIGRATED_KEY = 'wblock.noAutoplay.nativeMigrated.v1';
const SUPPORT_PROBE_TIMEOUT_MS = 1200;
const SUPPORT_PROBE_ATTEMPTS = 5;
const SUPPORT_PROBE_RETRY_DELAY_MS = 200;
const TOP_FRAME_ID = 0;
const NATIVE_MESSAGE_TIMEOUT_MS = 3500;
// Cold native starts on older iPads can take well past the per-message cutoff.
const POPUP_LOAD_TIMEOUT_MS = 15000;
const FILTER_UPDATE_POLL_INTERVAL_MS = 500;
const FILTER_UPDATE_POLL_ATTEMPTS = 120;
const CONFIG_CACHE_DB_NAME = 'wblockConfigCache';
const ZAPPER_STATE_DB_NAME = 'wblockZapperState';
const ZAPPER_STATE_STORE = 'sites';
const ZAPPER_FALLBACK_SESSION_KEY = '__asleepFallbackSession__';
const ZAPPER_FALLBACK_STORAGE_KEY = 'wblock.zapperPendingFallback.v1';
const fallbackZapperStore = new Map();
let resumeInFlight = false;
let backgroundAsleep = false;

const $ = (id) => document.getElementById(id);
const errMsg = (error) => String((error && error.message) || error);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const clearConfigCache = () => browser.runtime.sendMessage({ action: 'wblock:clearCache' }).catch((error) => {
    console.warn('[wBlock] Failed to clear configuration cache:', error);
});

function createEl(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
}

function installPopupAppearanceTracking() {
    const root = document.documentElement;
    const preference = window.matchMedia('(prefers-color-scheme: dark)');
    const sync = () => {
        const scheme = preference.matches ? 'dark' : 'light';
        root.dataset.colorScheme = scheme;
        root.style.colorScheme = scheme;
    };
    const resume = () => {
        sync();
        // Safari can restore its appearance after the initial lifecycle event.
        window.requestAnimationFrame(sync);
    };
    preference.addEventListener('change', sync);
    window.addEventListener('pageshow', resume);
    window.addEventListener('focus', resume);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) resume(); });
    sync();
}
installPopupAppearanceTracking();

function t(key, substitutions, fallback = '') {
    const message = browser.i18n.getMessage(key, substitutions);
    return typeof message === 'string' && message.length > 0 ? message : fallback;
}

// The extension bundle has no Localizable.strings, so native sends English names.
function localizedCategoryName(item) {
    const id = item.category === 'Foreign' ? 'regional' : String(item.category || '').toLowerCase();
    return t(`popup_category_${id}`, undefined, item.categoryName);
}

function localizeStaticPopupText() {
    // Arabic and Persian. Follows the text shown, so an RTL system without a translation stays LTR.
    if (/[\u0590-\u08FF]/.test(t('popup_rules'))) document.documentElement.dir = 'rtl';
    for (const node of document.querySelectorAll('[data-i18n]')) {
        const key = node.getAttribute('data-i18n');
        const localized = key ? t(key, undefined, '') : '';
        if (localized) node.textContent = localized;
    }
}

function withTimeout(promise, timeoutMs, message = 'Operation timed out.') {
    let timer = null;
    return Promise.race([
        Promise.resolve(promise).finally(() => { if (timer !== null) clearTimeout(timer); }),
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(message)), timeoutMs); }),
    ]);
}

function deleteConfigCacheDb() {
    if (typeof indexedDB === 'undefined' || typeof indexedDB.deleteDatabase !== 'function') return Promise.resolve();
    return new Promise((resolve) => {
        try {
            const req = indexedDB.deleteDatabase(CONFIG_CACHE_DB_NAME);
            req.onsuccess = req.onerror = req.onblocked = () => resolve();
        } catch {
            resolve();
        }
    });
}

function withZapperStateStore(mode, fn) {
    if (typeof indexedDB === 'undefined' || typeof indexedDB.open !== 'function') return Promise.resolve(fn(null));
    return new Promise((resolve, reject) => {
        const req = indexedDB.open(ZAPPER_STATE_DB_NAME, 1);
        req.onupgradeneeded = () => {
            if (!req.result.objectStoreNames.contains(ZAPPER_STATE_STORE)) req.result.createObjectStore(ZAPPER_STATE_STORE);
        };
        req.onerror = () => reject(req.error || new Error('IndexedDB open failed'));
        req.onsuccess = () => {
            const db = req.result;
            let settled = false;
            const done = (ok, val) => {
                if (settled) return;
                settled = true;
                try { db.close(); } catch {}
                if (ok) resolve(val); else reject(val);
            };
            try {
                const tx = db.transaction(ZAPPER_STATE_STORE, mode);
                const out = fn(tx.objectStore(ZAPPER_STATE_STORE));
                tx.oncomplete = () => done(true, out && 'result' in out ? out.result : out);
                tx.onerror = tx.onabort = () => done(false, tx.error || new Error('IndexedDB tx failed'));
            } catch (err) {
                done(false, err);
            }
        };
    });
}

async function readZapperSiteRecord(siteHost) {
    if (!siteHost) return { rules: [], meta: normalizeSyncMeta(null) };
    try {
        const raw = await withZapperStateStore('readonly', (store) => (
            store ? store.get(siteHost) : fallbackZapperStore.get(siteHost)
        ));
        return { rules: normalizeRules(raw && raw.rules), meta: normalizeSyncMeta(raw && raw.meta) };
    } catch {
        return { rules: [], meta: normalizeSyncMeta(null) };
    }
}

async function writeZapperSiteRecord(siteHost, record) {
    if (!siteHost) return;
    const next = { rules: normalizeRules(record.rules), meta: normalizeSyncMeta(record.meta) };
    try {
        await withZapperStateStore('readwrite', (store) => (
            store ? store.put(next, siteHost) : fallbackZapperStore.set(siteHost, next)
        ));
    } catch (error) {
        console.warn('[wBlock] Failed to persist zapper state:', error);
    }
}

// The background relays so it can drop its caches around changes; when a Safari
// relaunch leaves it unloaded, fall back directly and drop the persisted cache.
async function sendNativeMessage(message) {
    const response = await browser.runtime.sendMessage({ action: 'wblock:popup:nativeMessage', message });
    if (response === undefined) {
        backgroundAsleep = true;
        const result = await browser.runtime.sendNativeMessage('application.id', message);
        await deleteConfigCacheDb();
        return result;
    }
    backgroundAsleep = false;
    if (!response || response.ok !== true) {
        throw new Error((response && response.error) || 'Native message relay failed');
    }
    return response.response;
}

async function logExtensionDiagnostic(fields) {
    const normalizedFields = Object.fromEntries(
        Object.entries(fields)
            .filter(([, value]) => value !== undefined && value !== null && value !== '')
            .map(([key, value]) => [key, String(value)])
    );
    console.info('[wBlock] Support diagnostic', normalizedFields);
    try {
        await sendNativeMessage({ action: 'logExtensionDiagnostic', fields: normalizedFields });
    } catch (error) {
        console.warn('[wBlock] Failed to forward support diagnostic to native log:', error, normalizedFields);
    }
}

function normalizeRules(rules) {
    return Array.from(new Set((rules || []).filter((r) => typeof r === 'string').map((r) => r.trim()).filter(Boolean)));
}

// Extension-origin IndexedDB stores both rules and pending sync delta so
// content-world userscripts cannot tamper with zapper state via storage.local.
function normalizeSyncMeta(raw) {
    const source = raw && typeof raw === 'object' ? raw : {};
    const pendingSync = Boolean(source.pendingSync);
    const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
    return {
        pendingSync,
        // Null marks pending state saved before edits were kept as deltas.
        pendingAdded: !pendingSync ? [] : Array.isArray(source.pendingAdded) ? normalizeRules(source.pendingAdded) : null,
        pendingRemoved: pendingSync ? normalizeRules(source.pendingRemoved) : [],
        lastLocalEditAt: num(source.lastLocalEditAt),
        lastSyncAt: num(source.lastSyncAt),
        disabled: source.disabled === true,
    };
}

// Pending edits travel as add/remove deltas so a failed sync never erases rules added elsewhere.
function pendingDeltaOf(meta) {
    return meta.pendingAdded === null ? null : { added: meta.pendingAdded, removed: meta.pendingRemoved };
}

function mergeDelta(base, edit) {
    const added = new Set(base.added);
    const removed = new Set(base.removed);
    for (const selector of edit.added) { removed.delete(selector); added.add(selector); }
    for (const selector of edit.removed) { added.delete(selector); removed.add(selector); }
    return { added: [...added], removed: [...removed] };
}

async function setSyncMeta(siteHost, patch) {
    if (!siteHost) return;
    const record = await readZapperSiteRecord(siteHost);
    await writeZapperSiteRecord(siteHost, { rules: record.rules, meta: { ...record.meta, ...patch } });
}

function normalizeNativeZapperState(response) {
    if (!response || response.ok !== true || !Array.isArray(response.rules)) return null;
    return { rules: normalizeRules(response.rules), disabled: response.disabled === true };
}

// Native's list is authoritative after a sync. A pending delta clears only when no
// newer edit merged into it while this sync was in flight.
async function adoptSyncedRules(siteHost, rules, delta) {
    const normalized = normalizeRules(rules);
    const record = await readZapperSiteRecord(siteHost);
    const current = pendingDeltaOf(record.meta);
    const settled = !delta || (current !== null && JSON.stringify([current.added, current.removed]) === JSON.stringify([delta.added, delta.removed]));
    await writeZapperSiteRecord(siteHost, {
        rules: normalized,
        meta: {
            ...record.meta,
            ...(settled ? { pendingSync: false, pendingAdded: [], pendingRemoved: [] } : {}),
            lastSyncAt: Date.now(),
        },
    });
    return normalized;
}

function isSafeZapperSelector(selector) {
    if (typeof selector !== 'string') return false;
    const trimmed = selector.trim();
    return Boolean(trimmed) && trimmed.length <= 512 && !/[{}]|\/\*/.test(trimmed.replace(/\\[^]/g, ''));
}

function isShadowZapperSelector(selector) {
    return typeof selector === 'string' && />>>/.test(selector.replace(/\\[^]|'(?:\\[^]|[^'\\])*'|"(?:\\[^]|[^"\\])*"/g, ' '));
}

function generateFallbackToken() {
    const bytes = new Uint8Array(16);
    if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') crypto.getRandomValues(bytes);
    else for (let i = 0; i < bytes.length; i += 1) bytes[i] = Math.floor(Math.random() * 256);
    return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

async function readFallbackSession() {
    try {
        const raw = await withZapperStateStore('readonly', (store) => (
            store ? store.get(ZAPPER_FALLBACK_SESSION_KEY) : fallbackZapperStore.get(ZAPPER_FALLBACK_SESSION_KEY)
        ));
        return raw && typeof raw === 'object' && typeof raw.token === 'string' && raw.token && typeof raw.host === 'string' && raw.host ? raw : null;
    } catch {
        return null;
    }
}

async function writeFallbackSession(session) {
    try {
        await withZapperStateStore('readwrite', (store) => (
            store ? store.put(session, ZAPPER_FALLBACK_SESSION_KEY) : fallbackZapperStore.set(ZAPPER_FALLBACK_SESSION_KEY, session)
        ));
    } catch {}
}

async function clearFallbackSession() {
    try {
        await withZapperStateStore('readwrite', (store) => (
            store ? store.delete(ZAPPER_FALLBACK_SESSION_KEY) : fallbackZapperStore.delete(ZAPPER_FALLBACK_SESSION_KEY)
        ));
    } catch {}
}

// When Safari 17.5 leaves the background unloaded after force-quit (#1041),
// the picker stages edits under a one-time token held in extension IndexedDB.
let flushAsleepFallbackPromise = null;
function flushAsleepZapperFallback() {
    if (flushAsleepFallbackPromise) return flushAsleepFallbackPromise;
    flushAsleepFallbackPromise = (async () => {
        const session = await readFallbackSession();
        if (!session) return;
        await clearFallbackSession();
        if (!browser.storage?.local?.get) return;
        let raw = null;
        try {
            raw = (await browser.storage.local.get(ZAPPER_FALLBACK_STORAGE_KEY))?.[ZAPPER_FALLBACK_STORAGE_KEY] || null;
        } catch {
            return;
        }
        if (browser.storage.local.remove) await browser.storage.local.remove(ZAPPER_FALLBACK_STORAGE_KEY).catch(() => {});
        if (!raw || typeof raw !== 'object' || raw.token !== session.token || raw.hostname !== session.host) return;
        const added = normalizeRules(raw.added).filter(isSafeZapperSelector);
        const removed = normalizeRules(raw.removed).filter(isSafeZapperSelector);
        const rules = normalizeRules(raw.rules).filter(isSafeZapperSelector);
        if (!added.length && !removed.length) return;
        await saveZapperRules(session.host, rules, { added, removed }).catch(() => {});
    })().finally(() => { flushAsleepFallbackPromise = null; });
    return flushAsleepFallbackPromise;
}

async function applyZapperSheetDirectly(tabId, rules) {
    if (!tabId || !browser.scripting?.insertCSS) return;
    const css = normalizeRules(rules)
        .filter((sel) => isSafeZapperSelector(sel) && !isShadowZapperSelector(sel))
        .slice(0, 200)
        .map((sel) => `${sel} { display: none !important; }`).join('\n');
    if (!css) return;
    await browser.scripting.insertCSS({ target: { tabId, frameIds: [TOP_FRAME_ID] }, origin: 'USER', css }).catch(() => {});
}

async function relayZapperRequest(bgAction, nativeAction, payload, timeoutMessage) {
    try {
        const response = await withTimeout(browser.runtime.sendMessage({ action: bgAction, ...payload }), NATIVE_MESSAGE_TIMEOUT_MS, timeoutMessage);
        if (response !== undefined) {
            backgroundAsleep = false;
            return response;
        }
        backgroundAsleep = true;
    } catch {}
    try {
        return await sendNativeMessage({ action: nativeAction, ...payload });
    } catch {
        return null;
    }
}

// A delta is merged natively; the full list rides along for relays that only forward `rules`.
async function syncRulesToNative(siteHost, rules, delta = null) {
    if (!siteHost) return null;
    const payload = { hostname: siteHost, rules: normalizeRules(rules) };
    if (delta) {
        payload.added = normalizeRules(delta.added);
        payload.removed = normalizeRules(delta.removed);
    }
    const response = await relayZapperRequest('wblock:zapper:syncRules', 'syncZapperRules', payload, 'Zapper sync timed out.');
    return response && response.ok === true && Array.isArray(response.rules)
        ? adoptSyncedRules(siteHost, response.rules, delta)
        : null;
}

async function reconcileNativeZapperState(siteHost, response) {
    const state = normalizeNativeZapperState(response);
    if (!state) return null;
    const { rules: localRules, meta } = await readZapperSiteRecord(siteHost);
    if (meta.pendingSync && localRules.join('\u001f') !== state.rules.join('\u001f')) {
        const reconciled = await syncRulesToNative(siteHost, localRules, pendingDeltaOf(meta));
        await setSyncMeta(siteHost, { disabled: state.disabled });
        return { rules: Array.isArray(reconciled) ? reconciled : localRules, disabled: state.disabled };
    }
    await writeZapperSiteRecord(siteHost, {
        rules: state.rules,
        meta: { ...meta, pendingSync: false, pendingAdded: [], pendingRemoved: [], lastSyncAt: Date.now(), disabled: state.disabled === true },
    });
    return state;
}

async function getAuthoritativeZapperState(host, preloadedNative = undefined) {
    if (!host) return { rules: [], disabled: false };
    let nativeState = null;
    if (preloadedNative !== undefined) {
        nativeState = await reconcileNativeZapperState(host, preloadedNative).catch(() => null);
    } else {
        const response = await relayZapperRequest('wblock:zapper:getRules', 'getZapperRules', { hostname: host }, 'Zapper fetch timed out.');
        nativeState = await reconcileNativeZapperState(host, response);
    }
    if (nativeState && Array.isArray(nativeState.rules)) return nativeState;
    const { rules: localRules, meta } = await readZapperSiteRecord(host);
    // Only a pending edit is pushed; the cached list may be older than native's.
    if (meta.pendingSync) syncRulesToNative(host, localRules, pendingDeltaOf(meta)).catch(() => {});
    return { rules: localRules, disabled: meta.disabled === true };
}

// Unfolded foldable phones present Safari popups as an iPad-style popover even though the UA stays iPhone.
function isIosPopoverHost() {
    if (/iPad/i.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && Number(navigator.maxTouchPoints) > 1)) return true;
    const sw = Number(window.screen && window.screen.width);
    const sh = Number(window.screen && window.screen.height);
    return Number.isFinite(sw) && Number.isFinite(sh) && Math.min(sw, sh) >= 600;
}

function syncIosPopupPresentation() {
    const root = document.documentElement;
    const isTouchIos = CSS.supports('-webkit-touch-callout', 'none');
    const usePopover = isTouchIos && isIosPopoverHost();
    root.classList.toggle('ios-phone-sheet', isTouchIos && !usePopover);
    root.classList.toggle('ios-ipad-popover', usePopover);
}
syncIosPopupPresentation();
window.addEventListener('resize', syncIosPopupPresentation);

// "Open wBlock to finish" stays true after the page reload that refreshes the popup, so that refresh keeps it.
let applyNoticeShown = false;

function setError(message, { scrollToTop = true } = {}) {
    applyNoticeShown = false;
    const el = $('error');
    if (!el) return;
    el.hidden = !message;
    el.textContent = message || '';
    // Only scroll the document on iPhone full-height sheets where the header scrolls away.
    if (message && scrollToTop && CSS.supports('-webkit-touch-callout', 'none') && !isIosPopoverHost() && document.scrollingElement) {
        document.scrollingElement.scrollTop = 0;
    }
}

function replaceChildrenPreservingScroll(container, nodes) {
    const popupBody = document.querySelector('.popup-body');
    const bodyScrollTop = popupBody ? popupBody.scrollTop : 0;
    const docScroller = document.scrollingElement;
    const docScrollTop = docScroller ? docScroller.scrollTop : 0;
    if (typeof container.replaceChildren === 'function') {
        container.replaceChildren(...nodes);
    } else {
        container.innerHTML = '';
        for (const node of nodes) container.appendChild(node);
    }
    if (popupBody && popupBody.scrollTop !== bodyScrollTop) popupBody.scrollTop = bodyScrollTop;
    if (docScroller && docScroller.scrollTop !== docScrollTop) docScroller.scrollTop = docScrollTop;
}

function setStatus(text, kind = 'neutral') {
    const statusEl = $('blocking-status');
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.title = text;
    statusEl.setAttribute('aria-label', text);
    statusEl.classList.remove('is-active', 'is-disabled', 'is-paused', 'is-neutral', 'is-error');
    statusEl.classList.add(`is-${['active', 'disabled', 'paused', 'error'].includes(kind) ? kind : 'neutral'}`);
}

let filterUpdatePollPromise = null;
let filterUpdatePollToken = 0;
let filterUpdateDoneTimer = null;

// The button shows progress and success; the line under the actions only explains a failure.
function renderFilterUpdateStatus(snapshot) {
    const button = $('update-filters');
    const statusEl = $('filter-update-status');
    if (!button || !statusEl) return;
    const state = snapshot && typeof snapshot.state === 'string' ? snapshot.state : 'idle';
    const running = state === 'running';
    const done = (state === 'succeeded' || state === 'no_change') && button.classList.contains('is-running');
    clearTimeout(filterUpdateDoneTimer);
    button.disabled = running;
    button.classList.toggle('is-running', running);
    button.classList.toggle('is-done', done);
    if (running) button.setAttribute('aria-busy', 'true');
    else button.removeAttribute('aria-busy');
    if (done) filterUpdateDoneTimer = setTimeout(() => button.classList.remove('is-done'), 2000);
    statusEl.hidden = state !== 'failed';
    statusEl.classList.toggle('is-error', state === 'failed');
    statusEl.textContent = state === 'failed'
        ? snapshot.error || t('popup_error_filter_update', undefined, 'Filter update failed.')
        : '';
}

async function getFilterUpdateStatus() {
    const response = await withTimeout(
        browser.runtime.sendMessage({ action: 'wblock:filterUpdate:getStatus' }),
        NATIVE_MESSAGE_TIMEOUT_MS,
        'Filter update status timed out.'
    );
    if (!response || response.ok !== true || typeof response.state !== 'string') {
        throw new Error((response && response.error) || 'Invalid filter update status.');
    }
    return response;
}

async function pollFilterUpdateStatus() {
    if (filterUpdatePollPromise) return filterUpdatePollPromise;
    const token = ++filterUpdatePollToken;
    filterUpdatePollPromise = (async () => {
        let waitingForStart = 5;
        for (let attempt = 0; attempt < FILTER_UPDATE_POLL_ATTEMPTS; attempt += 1) {
            if (token !== filterUpdatePollToken) return null;
            const snapshot = await getFilterUpdateStatus();
            if (snapshot.state === 'running') {
                waitingForStart = 0;
                renderFilterUpdateStatus(snapshot);
            } else if (snapshot.state === 'idle' && waitingForStart > 0) {
                // The XPC acknowledgement can arrive just before the shared status write.
                waitingForStart -= 1;
                renderFilterUpdateStatus({ state: 'running' });
            } else {
                renderFilterUpdateStatus(snapshot);
                return snapshot;
            }
            await sleep(FILTER_UPDATE_POLL_INTERVAL_MS);
        }
        throw new Error(t('popup_error_filter_update', undefined, 'Filter update status is unavailable.'));
    })().finally(() => { filterUpdatePollPromise = null; });
    return filterUpdatePollPromise;
}

async function refreshFilterUpdateStatus() {
    try {
        const snapshot = await getFilterUpdateStatus();
        renderFilterUpdateStatus(snapshot);
        if (snapshot.state === 'running') await pollFilterUpdateStatus();
    } catch (error) {
        console.warn('[wBlock] Filter update status unavailable:', error);
    }
}

async function startFilterUpdate() {
    const button = $('update-filters');
    if (!button || button.disabled) return;
    setError('');
    renderFilterUpdateStatus({ state: 'running' });
    try {
        const response = await withTimeout(
            browser.runtime.sendMessage({ action: 'wblock:filterUpdate:start' }),
            NATIVE_MESSAGE_TIMEOUT_MS,
            'Filter update start timed out.'
        );
        if (!response || response.ok !== true || response.state !== 'running') {
            throw new Error((response && response.error) || t('popup_error_filter_update_start', undefined, 'Could not start filter update.'));
        }
        await pollFilterUpdateStatus();
    } catch (error) {
        console.error('[wBlock] Filter update failed:', error);
        renderFilterUpdateStatus({ state: 'failed', error: (error && error.message) || t('popup_error_filter_update', undefined, 'Filter update failed.') });
    }
}

// Hands a wblockapp:// URL to the page's tab (iPad popovers open popup navigations as empty tabs).
async function openWBlockApp(path) {
    const url = `wblockapp://${path}`;
    const active = await getActiveTab();
    if (!hasTabId(active)) {
        window.location.href = url;
        return;
    }
    await browser.tabs.update(active.id, { url });
    window.close();
}

// macOS launches the containing app natively to avoid the custom-scheme prompt; iOS falls back to wblockapp://.
async function openAppWithFallback(nativeMessage, appPath) {
    if (await isMacPlatform()) {
        const response = await sendNativeMessage(nativeMessage).catch(() => null);
        if (response && response.ok === true) {
            window.close();
            return;
        }
    }
    await openWBlockApp(appPath);
}

const hasTabId = (candidate) => Boolean(candidate && candidate.id !== undefined && candidate.id !== null);

function hasUsableHttpUrl(candidate) {
    if (!candidate || typeof candidate.url !== 'string' || !candidate.url) return false;
    try {
        const url = new URL(candidate.url);
        return (url.protocol === 'http:' || url.protocol === 'https:') && Boolean(url.hostname);
    } catch {
        return false;
    }
}

function parsePopupTabId() {
    try {
        const raw = new URLSearchParams((typeof window !== 'undefined' && window.location && window.location.search) || '').get('tabId');
        const parsed = raw && /^\d+$/.test(raw) ? Number(raw) : NaN;
        return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
    } catch {
        return null;
    }
}

let boundTabId = parsePopupTabId();

// Prefer the tabId bound to this popup's action URL (#1113) before falling back to window queries.
async function getActiveTab() {
    if (boundTabId !== null && browser.tabs && typeof browser.tabs.get === 'function') {
        try {
            const boundTab = await browser.tabs.get(boundTabId);
            if (hasTabId(boundTab)) return boundTab;
        } catch {
            boundTabId = null;
        }
    }
    for (const query of [{ active: true, currentWindow: true }, { active: true, lastFocusedWindow: true }, { active: true }]) {
        const found = ((await browser.tabs.query(query)) || []).find(hasTabId);
        if (!found) continue;
        if (hasUsableHttpUrl(found)) return found;
        try { return await browser.tabs.get(found.id); } catch { return found; }
    }
    return null;
}

async function getActiveTabWithRetry() {
    for (let attempt = 0; attempt < SUPPORT_PROBE_ATTEMPTS; attempt += 1) {
        const activeTab = await getActiveTab();
        if (hasUsableHttpUrl(activeTab)) return activeTab;
        if (attempt + 1 < SUPPORT_PROBE_ATTEMPTS) await sleep(SUPPORT_PROBE_RETRY_DELAY_MS);
    }
    return getActiveTab();
}

function getPageSupport(candidate) {
    if (!candidate || !candidate.id || typeof candidate.url !== 'string' || !candidate.url) {
        return { supported: false, host: '', protocol: '' };
    }
    try {
        const url = new URL(candidate.url);
        const supported = (url.protocol === 'http:' || url.protocol === 'https:') && Boolean(url.hostname);
        return { supported, host: supported ? url.hostname : '', protocol: url.protocol };
    } catch {
        return { supported: false, host: '', protocol: '' };
    }
}

const isOkResponse = (response) => Boolean(response && response.ok === true);
const isSupportedProbeResponse = (response) => Boolean(
    isOkResponse(response) && (response.protocol === 'http:' || response.protocol === 'https:')
    && typeof response.host === 'string' && response.host.length > 0
);
const isZapperCommandResponse = (response) => Boolean(isOkResponse(response) && response.handledBy === 'zapper-content');

async function sendTabMessageWithRetry(tabId, message, { attempts = SUPPORT_PROBE_ATTEMPTS, timeoutMs = null, validateResponse = isOkResponse, frameId = TOP_FRAME_ID } = {}) {
    if (!tabId) throw new Error('Missing tab');
    let lastError = null;
    const maxAttempts = Math.max(1, attempts);
    for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
        try {
            const promise = typeof frameId === 'number'
                ? browser.tabs.sendMessage(tabId, message, { frameId })
                : browser.tabs.sendMessage(tabId, message);
            const response = timeoutMs === null ? await promise : await withTimeout(promise, timeoutMs, 'Tab message timed out.');
            if (!validateResponse || validateResponse(response)) return response;
            lastError = new Error('Unexpected tab message response.');
        } catch (error) {
            lastError = error;
        }
        if (attempt + 1 < maxAttempts) await sleep(SUPPORT_PROBE_RETRY_DELAY_MS);
    }
    throw lastError || new Error('Failed to deliver tab message.');
}

async function injectZapperContentScript(tabId) {
    if (!tabId || !browser.scripting || typeof browser.scripting.executeScript !== 'function') return false;
    const files = ['zapper-content.js', 'zapper-picker.js'];
    try {
        await browser.scripting.executeScript({ target: { tabId, frameIds: [TOP_FRAME_ID] }, files });
        return true;
    } catch (frameError) {
        try {
            await browser.scripting.executeScript({ target: { tabId }, files });
            return true;
        } catch {
            console.warn('[wBlock] On-demand zapper injection failed:', frameError);
            return false;
        }
    }
}

async function activateZapperInTab(tabId) {
    // Popup only enables Activate after confirming the site and zapper are active (#1041).
    const message = { type: 'wblock:zapper:activate', verifiedSiteActive: true };
    if (backgroundAsleep && host) {
        try { browser.runtime.getBackgroundPage?.()?.catch?.(() => {}); } catch {}
        const fallbackToken = generateFallbackToken();
        await writeFallbackSession({ token: fallbackToken, host, createdAt: Date.now() });
        message.initialRules = currentZapperRules.slice();
        message.fallbackToken = fallbackToken;
    }
    const injectedUpfront = await injectZapperContentScript(tabId);
    const send = (frameId = TOP_FRAME_ID) => sendTabMessageWithRetry(tabId, message, {
        validateResponse: isZapperCommandResponse,
        frameId,
    });
    try {
        return await send();
    } catch (initialError) {
        if (!injectedUpfront && await injectZapperContentScript(tabId)) {
            try { return await send(); } catch {}
        }
        try { return await send(null); } catch { throw initialError; }
    }
}

async function probeTabSupport(tabId, { attempts = SUPPORT_PROBE_ATTEMPTS, timeoutMs = SUPPORT_PROBE_TIMEOUT_MS } = {}) {
    if (!tabId) return null;
    try {
        const response = await sendTabMessageWithRetry(tabId, { type: 'wblock:pageSupportProbe' }, {
            attempts,
            timeoutMs,
            validateResponse: isSupportedProbeResponse,
        });
        return {
            ok: true,
            host: response.host,
            protocol: response.protocol,
            visible: typeof response.visible === 'boolean' ? response.visible : undefined,
            hasFocus: typeof response.hasFocus === 'boolean' ? response.hasFocus : undefined,
        };
    } catch {
        return null;
    }
}

// If Safari handed the popup a tab from a hidden window, check whether another active tab is visible (#1113).
async function findVisibleActiveTab(excludeTabId) {
    let activeTabs = [];
    try { activeTabs = (await browser.tabs.query({ active: true })) || []; } catch { return null; }
    const candidates = activeTabs.filter((candidate) => (
        hasTabId(candidate) && candidate.id !== excludeTabId
        && (hasUsableHttpUrl(candidate) || typeof candidate.url !== 'string' || !candidate.url)
    ));
    if (!candidates.length) return null;
    const probed = await Promise.all(candidates.map(async (candidate) => ({
        tab: candidate,
        probe: await probeTabSupport(candidate.id, { attempts: 1, timeoutMs: 300 }),
    })));
    const visible = probed.filter(({ probe }) => probe && probe.visible === true);
    if (!visible.length) return null;
    return (visible.find(({ probe }) => probe.hasFocus === true) || visible[0]).tab;
}

function renderZapperCount(siteHost, count) {
    const countEl = $('zapper-count');
    const clearBtn = $('zapper-clear');
    if (countEl) countEl.textContent = siteHost ? String(count) : '—';
    if (clearBtn) clearBtn.disabled = siteControlsLocked || count === 0;
}

// `edit` lists the selectors this change added and removed so stale lists cannot erase rules saved elsewhere.
async function saveZapperRules(siteHost, rules, edit) {
    if (!siteHost) return;
    const normalized = normalizeRules(rules);
    const { meta } = await readZapperSiteRecord(siteHost);
    const pending = meta.pendingSync && meta.pendingAdded === null
        ? null
        : mergeDelta(pendingDeltaOf(meta) || { added: [], removed: [] }, edit);
    await writeZapperSiteRecord(siteHost, {
        rules: normalized,
        meta: {
            ...meta,
            pendingSync: true,
            pendingAdded: pending ? pending.added : null,
            pendingRemoved: pending ? pending.removed : [],
            lastLocalEditAt: Date.now(),
        },
    });
    await syncRulesToNative(siteHost, normalized, pending);
}

async function notifyZapperRulesChanged(tabId) {
    if (!tabId) return;
    try { await browser.tabs.sendMessage(tabId, { type: 'wblock:zapper:reloadRules' }, { frameId: TOP_FRAME_ID }); } catch {}
}

let zapperRulesExpanded = false;
let userscriptsExpanded = false;
let filterListsExpanded = false;
let currentSiteFilterLists = { lists: [] };
let lastCosmeticState = { enabled: null, globalEnabled: true, overrideState: 'none' };
let lastNoAutoplayState = { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: 'none' };
let currentZapperRules = [];
let currentPageUserScripts = [];
let host = '';
let tab = null;
let siteToggleGeneration = 0;
let siteToggleInFlight = false;
let siteControlsLocked = false;

function disclosureDurationMs(panel) {
    try {
        const seconds = parseFloat((getComputedStyle(panel).transitionDuration || '0s').split(',')[0]);
        return Number.isFinite(seconds) && seconds > 0 ? Math.round(seconds * 1000) : 0;
    } catch {
        return 0;
    }
}

function setDisclosureInert(panel, inert) {
    if ('inert' in panel) {
        panel.inert = inert;
        if (!inert) panel.removeAttribute('aria-hidden');
    } else if (inert) {
        panel.setAttribute('aria-hidden', 'true');
    } else {
        panel.removeAttribute('aria-hidden');
    }
}

function setDisclosureOpen(panel, open, toggle) {
    if (!panel) return;
    if (open ? (!panel.hidden && panel.classList.contains('is-open')) : (panel.hidden && !panel.classList.contains('is-open'))) return;
    const token = (Number(panel.dataset.disclosureToken) || 0) + 1;
    panel.dataset.disclosureToken = String(token);
    const cleanup = () => {
        if (panel._disclosureOnEnd) {
            panel.removeEventListener('transitionend', panel._disclosureOnEnd);
            panel._disclosureOnEnd = null;
        }
        if (panel._disclosureTimer) {
            clearTimeout(panel._disclosureTimer);
            panel._disclosureTimer = 0;
        }
    };
    cleanup();
    if (open) {
        setDisclosureInert(panel, false);
        panel.hidden = false;
        // Resolve collapsed style before changing grid tracks so Safari resizes immediately.
        void getComputedStyle(panel).gridTemplateRows;
        panel.classList.add('is-open');
        return;
    }
    setDisclosureInert(panel, true);
    if (toggle && panel.contains(document.activeElement)) toggle.focus();
    const hide = () => {
        if (Number(panel.dataset.disclosureToken) !== token) return;
        cleanup();
        panel.hidden = true;
        panel.classList.remove('is-open');
    };
    const durationMs = disclosureDurationMs(panel);
    if (durationMs === 0) { hide(); return; }
    panel.classList.remove('is-open');
    panel._disclosureOnEnd = (event) => { if (event.target === panel) hide(); };
    panel.addEventListener('transitionend', panel._disclosureOnEnd);
    panel._disclosureTimer = setTimeout(hide, durationMs + 50);
}

function setPanelExpanded(prefix, expanded, hasItems = null) {
    const toggle = $(`${prefix}-toggle`);
    if (toggle) toggle.setAttribute('aria-expanded', expanded ? 'true' : 'false');
    if (hasItems !== null) {
        const list = $(`${prefix}-list`);
        const empty = $(`${prefix}-empty`);
        if (list) list.hidden = !hasItems;
        if (empty) empty.hidden = hasItems;
    }
    setDisclosureOpen($(`${prefix}-panel`), expanded, toggle);
}

function setRulesExpanded(expanded) {
    zapperRulesExpanded = expanded;
    setPanelExpanded('zapper-rules', expanded);
}
function setUserscriptsExpanded(expanded) {
    userscriptsExpanded = expanded;
    setPanelExpanded('userscripts', expanded, currentPageUserScripts.length > 0);
}
function setFilterListsExpanded(expanded) {
    filterListsExpanded = expanded;
    setPanelExpanded('filter-lists', expanded, currentSiteFilterLists.lists.length > 0);
}

function buildSwitchRow({ key, title, subtitle, checked, disabled, inputClass, dataAttr, dataVal, toggleId, nameId, textTag = 'div' }) {
    const row = createEl('div', 'userscript-row');
    if (key) row.dataset.scopeKey = key;
    const textWrap = createEl(textTag, 'userscript-text');
    const nameEl = createEl(textTag, 'userscript-name', title);
    if (nameId) nameEl.id = nameId;
    textWrap.appendChild(nameEl);
    if (subtitle) textWrap.appendChild(createEl('div', 'override-caption', subtitle));

    const sw = createEl('label', 'switch');
    if (toggleId) sw.htmlFor = toggleId;
    const input = createEl('input', inputClass);
    input.type = 'checkbox';
    if (toggleId) input.id = toggleId;
    input.checked = Boolean(checked);
    input.disabled = Boolean(disabled);
    input.setAttribute(dataAttr, dataVal);
    if (nameId) input.setAttribute('aria-labelledby', nameId);
    input.setAttribute('aria-label', title);
    const slider = createEl('span', 'slider');
    slider.setAttribute('aria-hidden', 'true');
    sw.appendChild(input);
    sw.appendChild(slider);

    row.appendChild(textWrap);
    row.appendChild(sw);
    return row;
}

function renderSiteFilterLists(data, locked) {
    const lists = data && typeof data === 'object' && Array.isArray(data.lists) ? data.lists : [];
    currentSiteFilterLists = { lists };
    const countEl = $('filter-lists-count');
    const listEl = $('filter-lists-list');
    const emptyEl = $('filter-lists-empty');
    if (countEl) countEl.textContent = lists.length > 0 ? `${lists.filter((item) => item.enabled).length}/${lists.length}` : '';
    if (!listEl) return;

    if (lists.length === 0) {
        listEl.dataset.viewMode = '';
        replaceChildrenPreservingScroll(listEl, []);
        listEl.hidden = true;
        if (emptyEl) emptyEl.hidden = false;
        return;
    }

    const expectedEntries = [];
    let lastCat = '';
    for (const item of lists) {
        if (item.categoryName !== lastCat) {
            lastCat = item.categoryName;
            expectedEntries.push({ kind: 'heading', key: `head:${item.categoryName}`, title: localizedCategoryName(item) });
        }
        expectedEntries.push({
            kind: 'row',
            key: `list:${item.id}`,
            title: item.name,
            subtitle: item.overridden
                ? (item.enabled ? t('popup_override_on_site', undefined, 'On for this site only') : t('popup_override_off_site', undefined, 'Off on this site'))
                : '',
            checked: Boolean(item.enabled),
            inputClass: 'filter-scope-toggle',
            dataAttr: 'data-filter-id',
            dataVal: item.id,
            disabled: Boolean(locked),
        });
    }

    // Patch existing rows in place when structure is unchanged to keep animations/focus/scroll intact.
    const existingChildren = Array.from(listEl.children || []);
    const canPatchInPlace = listEl.dataset.viewMode === 'lists'
        && existingChildren.length === expectedEntries.length
        && expectedEntries.every((entry, idx) => existingChildren[idx].dataset.scopeKey === entry.key);

    if (canPatchInPlace) {
        for (let idx = 0; idx < expectedEntries.length; idx += 1) {
            const entry = expectedEntries[idx];
            if (entry.kind !== 'row') continue;
            const row = existingChildren[idx];
            const textWrap = row.children && row.children[0];
            if (textWrap && textWrap.children) {
                if (textWrap.children[0]) textWrap.children[0].textContent = entry.title;
                let subEl = textWrap.children[1] || null;
                if (entry.subtitle) {
                    if (!subEl) {
                        subEl = createEl('div', 'override-caption');
                        textWrap.appendChild(subEl);
                    }
                    subEl.textContent = entry.subtitle;
                    subEl.hidden = false;
                } else if (subEl) {
                    subEl.textContent = '';
                    subEl.hidden = true;
                }
            }
            const input = row.children?.[1]?.children?.[0];
            if (input) {
                input.checked = entry.checked;
                input.disabled = entry.disabled;
            }
        }
    } else {
        const nextNodes = expectedEntries.map((entry) => {
            if (entry.kind === 'heading') {
                const head = createEl('div', 'filter-cat-heading', entry.title);
                head.dataset.scopeKey = entry.key;
                return head;
            }
            return buildSwitchRow(entry);
        });
        listEl.dataset.viewMode = 'lists';
        replaceChildrenPreservingScroll(listEl, nextNodes);
    }
    listEl.hidden = false;
    if (emptyEl) emptyEl.hidden = true;
}

function renderZapperRules(rules) {
    const container = $('zapper-rules');
    if (!container) return;
    if (!rules.length) {
        replaceChildrenPreservingScroll(container, [createEl('div', 'rule-empty', t('popup_rules_empty', undefined, 'No rules'))]);
        return;
    }
    const nextNodes = rules.map((rule, index) => {
        const row = createEl('div', 'rule-row');
        const del = createEl('button', 'rule-delete');
        del.type = 'button';
        del.disabled = siteControlsLocked;
        del.setAttribute('data-index', String(index));
        del.setAttribute('aria-label', t('popup_rule_delete_aria', undefined, 'Delete rule'));
        del.innerHTML = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" aria-hidden="true"><path d="M4.5 4.5 11.5 11.5M11.5 4.5 4.5 11.5"/></svg>';
        row.appendChild(createEl('div', 'rule-text', rule));
        row.appendChild(del);
        return row;
    });
    replaceChildrenPreservingScroll(container, nextNodes);
}

function normalizeBlockingPausedState(response) {
    return response && ['paused', 'filtersPaused', 'userScriptsPaused', 'elementZapperPaused', 'resumeAvailable']
        .every((key) => typeof response[key] === 'boolean') ? response : null;
}

async function getBlockingPausedState() {
    try {
        const normalized = normalizeBlockingPausedState(await sendNativeMessage({ action: 'getBlockingPausedState' }));
        if (!normalized) throw new Error('Invalid pause state response');
        return normalized;
    } catch (error) {
        console.error('[wBlock] Failed to get pause state:', error);
        return { error: errMsg(error) };
    }
}

async function getResumeRequestStatus() {
    try {
        const response = await sendNativeMessage({ action: 'getResumeRequestStatus' });
        return response && response.ok === true && typeof response.status === 'string' ? response : null;
    } catch (error) {
        console.warn('[wBlock] Resume status unavailable:', error);
        return null;
    }
}

async function resumeBlocking() {
    let response;
    try {
        response = await sendNativeMessage({ action: 'resumeBlocking' });
    } catch (error) {
        console.warn('[wBlock] Containing app did not answer resume request:', error);
        return { status: 'unavailable' };
    }
    if (!response || response.ok !== true) throw new Error((response && response.error) || 'Resume request failed');
    if (response.status === 'succeeded' && response.paused === false) return { status: 'succeeded' };
    // Keep polling briefly because a resident containing app can still consume the Darwin request.
    if (typeof response.status !== 'string') return { status: 'unavailable' };
    for (let attempt = 0; attempt < 20; attempt += 1) {
        await sleep(300);
        const status = await getResumeRequestStatus();
        if (!status) continue;
        if (status.status === 'succeeded' && status.paused === false) return { status: 'succeeded' };
        if (status.status === 'failed') throw new Error(status.error || 'Resume request failed');
    }
    return { status: 'unavailable' };
}

// Content Filtering (#835) reads/writes the filter-only list; master whitelist locks the switch.
let siteWhitelisted = false;
let allSiteComponentsDisabled = null;

function normalizeSiteDisabledState(response) {
    const whitelisted = Boolean(response && response.whitelisted);
    return {
        disabled: Boolean(response && (response.disabled || whitelisted)),
        whitelisted,
        allDisabled: typeof response?.allDisabled === 'boolean' ? response.allDisabled : null,
    };
}

async function getSiteDisabledState(targetHost) {
    if (!targetHost) return { disabled: false, whitelisted: false, allDisabled: null };
    try {
        return normalizeSiteDisabledState(await sendNativeMessage({ action: 'getSiteFilterDisabledState', host: targetHost }));
    } catch (error) {
        console.error('[wBlock] Failed to get disabled state:', error);
        return { disabled: null, whitelisted: false, allDisabled: null };
    }
}

async function readSiteDisabledStateAfterTimeout(targetHost, allComponents = false) {
    const field = allComponents ? 'allDisabled' : 'disabled';
    let state = await getSiteDisabledState(targetHost);
    for (let attempt = 0; attempt < 2 && typeof state[field] !== 'boolean'; attempt += 1) {
        await sleep(300);
        state = await getSiteDisabledState(targetHost);
    }
    return state[field];
}

async function setSiteDisabledState(targetHost, disabled, allComponents = false) {
    if (!targetHost) return;
    const response = await sendNativeMessage({
        action: allComponents ? 'setAllSiteComponentsDisabled' : 'setSiteFilterDisabledState',
        host: targetHost,
        disabled: Boolean(disabled),
    });
    if (!response || response.error || (allComponents && response.ok !== true)) {
        throw new Error(response?.error || 'Invalid site state response');
    }
    return response;
}

async function setUserScriptsSiteDisabled(targetHost, disabled) {
    if (!targetHost) return { ok: false, disabled: false };
    const response = await sendNativeMessage({ action: 'setUserScriptsSiteDisabled', host: targetHost, disabled: Boolean(disabled) });
    if (!response || response.ok !== true || typeof response.disabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid userscripts site state response');
    }
    await clearConfigCache();
    return response;
}

async function setSiteZapperDisabled(targetHost, disabled) {
    if (!targetHost) return { ok: false, disabled: false };
    const response = await sendNativeMessage({ action: 'setSiteZapperDisabled', hostname: targetHost, disabled: Boolean(disabled), apply: true });
    if (!response || response.ok !== true || typeof response.disabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid Zapper state response');
    }
    await setSyncMeta(targetHost, { disabled: response.disabled });
    return response;
}

const normalizeSiteFilterLists = (response) => ({
    lists: response && response.ok === true && Array.isArray(response.lists) ? response.lists : [],
});

async function getSiteFilterLists(targetHost) {
    if (!targetHost) return { lists: [] };
    try {
        return normalizeSiteFilterLists(await sendNativeMessage({ action: 'getSiteFilterLists', host: targetHost }));
    } catch (error) {
        console.warn('[wBlock] Failed to get site filter lists:', error);
        return { lists: [] };
    }
}

async function setSiteFilterListState(targetHost, filterId, enabled) {
    const response = await sendNativeMessage({ action: 'setSiteFilterListState', host: targetHost, filterId, enabled: Boolean(enabled) });
    if (!response || response.ok !== true) throw new Error((response && response.error) || 'Failed to update filter list');
    return response;
}

function normalizeSiteCosmeticFilteringState(response) {
    if (!response || typeof response.enabled !== 'boolean') return { enabled: null, globalEnabled: true, overrideState: 'none' };
    return {
        enabled: response.enabled,
        globalEnabled: response.globalEnabled !== false,
        overrideState: typeof response.overrideState === 'string' ? response.overrideState : 'none',
    };
}

async function getSiteCosmeticFilteringState(targetHost) {
    if (!targetHost) return { enabled: false, globalEnabled: true, overrideState: 'none' };
    try {
        return normalizeSiteCosmeticFilteringState(await sendNativeMessage({ action: 'getSiteCosmeticFilteringState', host: targetHost }));
    } catch (error) {
        console.error('[wBlock] Failed to get cosmetic filtering state:', error);
        return { enabled: null, globalEnabled: true, overrideState: 'none' };
    }
}

async function setSiteCosmeticFilteringState(targetHost, enabled, options = {}) {
    if (!targetHost) return;
    const message = { action: 'setSiteCosmeticFilteringState', host: targetHost, enabled: Boolean(enabled) };
    if (options.reset === true) message.reset = true;
    const response = await sendNativeMessage(message);
    if (!response || response.ok !== true || typeof response.enabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid cosmetic filtering state response');
    }
    return response;
}

// Fix This Site (#1289). Native owns the fix and its Undo; the row only shows idle, fixing or done.
let siteFixInFlight = false;
let siteFixAvailable = false;
let siteFix = null;

function renderSiteFix() {
    const row = $('site-fix');
    const start = $('site-fix-start');
    if (!row || !start) return;
    const done = !siteFixInFlight && siteFix?.done === true;
    const needsApp = done && siteFix.needsApp === true;
    row.hidden = !siteFixInFlight && !siteFixAvailable;
    start.hidden = done;
    start.disabled = siteFixInFlight;
    start.setAttribute('aria-busy', String(siteFixInFlight));
    start.textContent = siteFixInFlight ? t('popup_fixing_site', undefined, 'Fixing…') : t('popup_fix_site', undefined, 'Fix This Site');
    $('site-fix-result').hidden = !done;
    $('site-fix-undo').hidden = !done || siteFix.changed !== true;
    $('site-fix-status').textContent = done && siteFix.changed !== true
        ? t('popup_fix_reloaded', undefined, 'Page reloaded')
        : t('popup_fix_done', undefined, 'Site reset');
    $('site-fix-open').hidden = !needsApp;
    $('site-fix-report').hidden = needsApp;
}

async function runSiteFix({ undo = false, more = false } = {}) {
    if (siteFixInFlight || !host) return;
    const targetHost = host;
    const targetTab = tab;
    siteFixInFlight = true;
    setError('');
    lockSiteControls();
    renderSiteFix();
    let failure = '';
    try {
        const response = await sendNativeMessage({ action: 'setSiteFix', host: targetHost, undo, more });
        if (!response || response.ok !== true) throw new Error((response && response.error) || 'Invalid site fix response');
        await setSyncMeta(targetHost, { disabled: response.zapperDisabled === true });
        await clearConfigCache();
        if (response.applying) {
            await pollFilterUpdateStatus().catch((error) => console.warn('[wBlock] Site fix is still applying:', error));
        } else if (!undo && response.siteFix?.changed === false && await isMacPlatform()) {
            await withTimeout(startFilterUpdate(), 15000).catch((error) => console.warn('[wBlock] Filter update is still running:', error));
        } else if (undo) {
            reportApplyOutcome(response);
        }
        await reloadActiveTab(targetTab && targetTab.id);
    } catch (error) {
        console.error('[wBlock] Failed to fix site:', error);
        failure = t('popup_error_update_site_setting', undefined, 'Failed to update site setting.');
    } finally {
        siteFixInFlight = false;
        await refreshUi({ preserveError: true });
        // The native write can finish after the reply is lost, so trust what it says now.
        const worked = undo ? !siteFix?.done : siteFix?.done === true && !(more && siteFix.more);
        if (failure && host === targetHost && !worked) setError(failure);
    }
}

async function openSiteReport() {
    // A private window's site stays private.
    const message = { action: 'getSiteReportURL', ...(tab?.incognito ? {} : { host }) };
    const response = await sendNativeMessage(message);
    if (!response?.url) throw new Error('No report link');
    await browser.tabs.create({ url: response.url });
    window.close();
}

async function reloadActiveTab(tabId) {
    if (!tabId) return;
    try {
        await browser.tabs.reload(tabId, { bypassCache: true });
    } catch {
        try { await browser.tabs.reload(tabId); } catch (error) { console.warn('[wBlock] Failed to reload tab:', error); }
    }
}

async function isMacPlatform() {
    try {
        return (await browser.runtime.getPlatformInfo())?.os === 'mac';
    } catch (error) {
        console.warn('[wBlock] Failed to get platform info:', error);
        return false;
    }
}

const getClosestTarget = (event, selector) => (event?.target?.closest ? event.target.closest(selector) : null);

function renderUserscriptCommands(commands) {
    const container = $('userscript-commands');
    if (!container) return;
    const valid = Array.isArray(commands) ? commands.filter((c) => c && typeof c.caption === 'string' && c.caption.trim()) : [];
    if (!valid.length) {
        replaceChildrenPreservingScroll(container, []);
        container.hidden = true;
        return;
    }
    const list = createEl('div', 'command-list');
    for (const command of valid) {
        const button = createEl('button', 'btn command-btn');
        button.type = 'button';
        button.setAttribute('data-bridge-id', command.bridgeId);
        button.setAttribute('data-command-id', command.commandId);
        button.setAttribute('data-frame-id', String(typeof command.frameId === 'number' ? command.frameId : 0));
        button.appendChild(createEl('span', 'command-label', command.caption));
        const metaParts = [
            typeof command.scriptName === 'string' && command.scriptName.trim(),
            typeof command.frameId === 'number' && command.frameId !== 0 && `#${command.frameId}`,
            typeof command.title === 'string' && command.title.trim(),
        ].filter(Boolean);
        if (metaParts.length) button.appendChild(createEl('span', 'command-meta', metaParts.join(', ')));
        list.appendChild(button);
    }
    replaceChildrenPreservingScroll(container, [list]);
    container.hidden = false;
}

async function fetchUserscriptCommands(tabId) {
    if (!tabId) return [];
    try {
        const response = await browser.runtime.sendMessage({ action: 'wblock:menu:getCommands', tabId });
        if (!response || !Array.isArray(response.commands)) return [];
        return response.commands.filter((c) => c && typeof c.bridgeId === 'string' && typeof c.commandId === 'string' && typeof c.caption === 'string' && c.caption.trim().length > 0);
    } catch (error) {
        console.warn('[wBlock] Failed to fetch userscript commands:', error);
        return [];
    }
}

let userScriptsSiteDisabled = false;

function normalizePageUserScripts(response) {
    if (!response || !Array.isArray(response.userScripts)) return { scripts: [], siteDisabled: false };
    return {
        siteDisabled: response.siteDisabled === true,
        scripts: response.userScripts.filter((s) => s && typeof s.id === 'string' && typeof s.name === 'string' && s.name.trim().length > 0),
    };
}

async function fetchPageUserScripts(url) {
    if (!url) return { scripts: [], siteDisabled: false };
    try {
        return normalizePageUserScripts(await sendNativeMessage({ action: 'getPageUserScripts', url }));
    } catch (error) {
        console.warn('[wBlock] Failed to fetch page userscripts:', error);
        return { scripts: [], siteDisabled: false };
    }
}

async function setUserscriptSiteDisabled(scriptId, disabled) {
    if (!scriptId || !host) return { ok: false, error: 'Invalid userscript site setting request' };
    try {
        const response = await sendNativeMessage({ action: 'setUserScriptSiteDisabledState', scriptId, host, disabled: Boolean(disabled) });
        return response || { ok: false, error: 'Userscript setting returned no response' };
    } catch (error) {
        return { ok: false, error: errMsg(error) };
    }
}

function renderPageUserScripts(scripts, controlsDisabled = false) {
    const section = $('userscripts-section');
    const list = $('userscripts-list');
    const empty = $('userscripts-empty');
    const count = $('userscripts-count');
    if (!section || !list) return;

    const normalizedScripts = Array.isArray(scripts) ? scripts : [];
    currentPageUserScripts = normalizedScripts;
    if (count) count.textContent = String(normalizedScripts.filter((s) => s && s.running !== false).length);

    if (!normalizedScripts.length) {
        replaceChildrenPreservingScroll(list, []);
        section.hidden = true;
        setUserscriptsExpanded(false);
        return;
    }

    section.hidden = false;
    if (empty) empty.hidden = true;
    const siteToggle = $('userscripts-site-toggle');
    if (siteToggle) {
        siteToggle.checked = !userScriptsSiteDisabled;
        siteToggle.disabled = controlsDisabled;
    }

    const nextNodes = normalizedScripts.map((script) => {
        const idSuffix = String(script.id).replace(/[^A-Za-z0-9_-]/g, '_');
        return buildSwitchRow({
            title: script.name,
            checked: !script.disabledForSite,
            disabled: controlsDisabled || userScriptsSiteDisabled,
            inputClass: 'userscript-toggle',
            dataAttr: 'data-script-id',
            dataVal: script.id,
            toggleId: `userscript-toggle-${idSuffix}`,
            nameId: `userscript-name-${idSuffix}`,
            textTag: 'span',
        });
    });

    replaceChildrenPreservingScroll(list, nextNodes);
    setUserscriptsExpanded(userscriptsExpanded);
}

async function invokeUserscriptCommand(tabId, frameId, bridgeId, commandId) {
    if (!tabId || !bridgeId || !commandId) return { ok: false, error: 'Invalid menu command request' };
    try {
        const response = await browser.runtime.sendMessage({ action: 'wblock:menu:invokeCommand', tabId, frameId, bridgeId, commandId });
        return response || { ok: false, error: 'Menu command invocation returned no response' };
    } catch (error) {
        return { ok: false, error: errMsg(error) };
    }
}


const noAutoplayAllowKey = (siteHost) => `${NO_AUTOPLAY_ALLOW_PREFIX}${siteHost}`;
const isNativeNoAutoplayState = (response) => Boolean(
    response && typeof response.enabled === 'boolean' && typeof response.siteAllowed === 'boolean' && typeof response.globalEnabled === 'boolean'
);

async function readNoAutoplayLocalCache(siteHost) {
    const keys = siteHost ? [NO_AUTOPLAY_ENABLED_KEY, noAutoplayAllowKey(siteHost)] : [NO_AUTOPLAY_ENABLED_KEY];
    try {
        const result = await browser.storage.local.get(keys);
        return {
            enabled: result[NO_AUTOPLAY_ENABLED_KEY] === true,
            siteAllowed: siteHost ? result[noAutoplayAllowKey(siteHost)] === true : false,
        };
    } catch (error) {
        console.warn('[wBlock] Failed to read No Autoplay local cache:', error);
        return null;
    }
}

async function mirrorNoAutoplayLocalCache(enabled, siteHost, siteAllowed) {
    try {
        await browser.storage.local.set({ [NO_AUTOPLAY_ENABLED_KEY]: enabled === true });
        if (siteHost) {
            const allowKey = noAutoplayAllowKey(siteHost);
            if (siteAllowed === true) await browser.storage.local.set({ [allowKey]: true });
            else await browser.storage.local.remove(allowKey);
        }
    } catch (error) {
        console.warn('[wBlock] Failed to mirror No Autoplay cache:', error);
    }
}

function normalizeNativeNoAutoplayState(response) {
    if (!isNativeNoAutoplayState(response)) return null;
    return {
        enabled: response.enabled,
        siteAllowed: response.siteAllowed,
        globalEnabled: response.globalEnabled,
        overrideState: typeof response.overrideState === 'string' ? response.overrideState : 'none',
    };
}

async function fetchNativeNoAutoplayState(siteHost) {
    try {
        const message = siteHost ? { action: 'getNoAutoplayState', host: siteHost } : { action: 'getNoAutoplayState' };
        return normalizeNativeNoAutoplayState(await sendNativeMessage(message));
    } catch (error) {
        console.warn('[wBlock] Failed to read native No Autoplay state:', error);
        return null;
    }
}

function normalizedLegacyNoAutoplayAllowHost(rawHost) {
    let h = String(rawHost || '').trim().toLowerCase();
    if (!h) return null;
    const scheme = h.indexOf('://');
    if (scheme !== -1) h = h.slice(scheme + 3);
    const sep = h.search(/[/?#]/);
    if (sep !== -1) h = h.slice(0, sep);
    const at = h.lastIndexOf('@');
    if (at !== -1) h = h.slice(at + 1);
    const port = h.indexOf(':');
    if (port !== -1) h = h.slice(0, port);
    return /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$/.test(h) ? h : null;
}

async function migrateLegacyNoAutoplayToNative(local, siteHost) {
    try {
        const flag = await browser.storage.local.get(NO_AUTOPLAY_NATIVE_MIGRATED_KEY);
        if (flag[NO_AUTOPLAY_NATIVE_MIGRATED_KEY] === true) return { ok: true, wrote: false };
    } catch {}
    let wrote = false;
    try {
        const hosts = new Set();
        const addHost = (candidate) => { const h = normalizedLegacyNoAutoplayAllowHost(candidate); if (h) hosts.add(h); };
        if (local.siteAllowed === true) addHost(siteHost);
        const all = await browser.storage.local.get(null);
        for (const [key, value] of Object.entries(all || {})) {
            if (key.startsWith(NO_AUTOPLAY_ALLOW_PREFIX) && value === true) addHost(key.slice(NO_AUTOPLAY_ALLOW_PREFIX.length));
        }
        for (const h of hosts) {
            const siteResponse = await sendNativeMessage({ action: 'setNoAutoplaySiteAllowed', host: h, allowed: true });
            if (siteResponse && siteResponse.error === 'Invalid host') continue;
            if (!siteResponse || siteResponse.ok !== true || typeof siteResponse.enabled !== 'boolean' || typeof siteResponse.siteAllowed !== 'boolean') {
                return { ok: false, wrote };
            }
            wrote = true;
        }
        if (local.enabled === true) {
            const enabledResponse = await sendNativeMessage({ action: 'setNoAutoplayEnabled', enabled: true });
            if (!enabledResponse || enabledResponse.ok !== true || typeof enabledResponse.enabled !== 'boolean') return { ok: false, wrote };
            wrote = true;
        }
        await browser.storage.local.set({ [NO_AUTOPLAY_NATIVE_MIGRATED_KEY]: true }).catch((error) => {
            console.warn('[wBlock] Failed to persist No Autoplay native migration flag:', error);
        });
        return { ok: true, wrote };
    } catch (error) {
        console.warn('[wBlock] Failed to migrate No Autoplay state to native:', error);
        return { ok: false, wrote };
    }
}

async function getNoAutoplayState(siteHost, preloadedNative = undefined) {
    const local = await readNoAutoplayLocalCache(siteHost);
    let native = preloadedNative !== undefined
        ? normalizeNativeNoAutoplayState(preloadedNative)
        : await fetchNativeNoAutoplayState(siteHost);
    if (!native) return local ?? { enabled: false, siteAllowed: false };
    const migration = await migrateLegacyNoAutoplayToNative(local ?? { enabled: false, siteAllowed: false }, siteHost);
    if (!migration.ok) return local !== null ? local : native;
    if (migration.wrote) native = await fetchNativeNoAutoplayState(siteHost) || native;
    await mirrorNoAutoplayLocalCache(native.globalEnabled, siteHost, native.siteAllowed);
    return native;
}

async function setNoAutoplaySiteAllowed(siteHost, allowed, options = {}) {
    if (!siteHost) return;
    const message = { action: 'setNoAutoplaySiteAllowed', host: siteHost, allowed: allowed === true };
    if (options.reset === true) message.reset = true;
    const response = await sendNativeMessage(message);
    if (response?.ok !== true || !isNativeNoAutoplayState(response)) {
        throw new Error('Native No Autoplay site allow write did not persist');
    }
    await mirrorNoAutoplayLocalCache(response.globalEnabled, siteHost, response.siteAllowed);
    return response;
}

const OVERRIDE_META_LABELS = {
    included: ['popup_override_on_site', 'On for this site only'],
    excluded: ['popup_override_off_site', 'Off on this site'],
    dormant: ['popup_override_saved', 'Site choice saved'],
};

function renderOverrideMeta(prefix, overrideState, globalOn, locked) {
    const metaEl = $(`${prefix}-override-meta`);
    const textEl = $(`${prefix}-override-text`);
    const resetEl = $(`${prefix}-override-reset`);
    if (!metaEl || !textEl) return;
    textEl.classList.toggle('is-included', overrideState === 'included');
    const label = OVERRIDE_META_LABELS[overrideState];
    if (label) {
        textEl.textContent = t(label[0], undefined, label[1]);
        metaEl.hidden = false;
        if (resetEl) { resetEl.hidden = false; resetEl.disabled = Boolean(locked); }
    } else if (!globalOn) {
        textEl.textContent = t('popup_override_off_globally', undefined, 'Off in Settings');
        metaEl.hidden = false;
        if (resetEl) resetEl.hidden = true;
    } else {
        metaEl.hidden = true;
        if (resetEl) resetEl.hidden = true;
    }
}

// Both switches read as Block Autoplay (off by default, matching `state.enabled` = gate armed, #835/#1241).
function updateNoAutoplayControls(state, options = {}) {
    lastNoAutoplayState = state || { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: 'none' };
    const siteRow = $('no-autoplay-site-row');
    const siteToggle = $('no-autoplay-site-toggle');
    const disabled = options.locked === true || options.siteDisabled === true;
    if (siteRow) siteRow.hidden = !options.host;
    if (siteToggle) {
        siteToggle.checked = Boolean(lastNoAutoplayState.enabled);
        siteToggle.disabled = disabled;
    }
    renderOverrideMeta('autoplay', options.host ? (lastNoAutoplayState.overrideState || 'none') : 'none', lastNoAutoplayState.globalEnabled === true, disabled);
}

function updateCosmeticControls(state, options = {}) {
    lastCosmeticState = state || { enabled: null, globalEnabled: true, overrideState: 'none' };
    const row = $('cosmetic-site-row');
    const toggle = $('cosmetic-site-toggle');
    const hasHost = Boolean(options.host);
    if (row) row.hidden = !hasHost;
    const enabled = typeof lastCosmeticState.enabled === 'boolean' ? lastCosmeticState.enabled : null;
    const disabled = options.locked === true || options.siteDisabled === true || enabled === null;
    if (toggle) {
        toggle.checked = enabled === true;
        toggle.disabled = disabled;
    }
    renderOverrideMeta('cosmetic', hasHost ? (lastCosmeticState.overrideState || 'none') : 'none', lastCosmeticState.globalEnabled !== false, disabled);
}

function updateSiteOverridesFooter(targetHost, siteState, zapperState) {
    const footer = $('site-overrides-footer');
    const summary = $('site-overrides-summary');
    if (!footer || !summary) return;
    if (!targetHost) { footer.hidden = true; return; }
    let count = 0;
    if (siteState && (siteState.whitelisted || siteState.disabled)) count += 1;
    count += currentSiteFilterLists.lists.filter((l) => l.overridden).length;
    if (lastCosmeticState?.overrideState && lastCosmeticState.overrideState !== 'none') count += 1;
    if (userScriptsSiteDisabled) count += 1;
    count += currentPageUserScripts.filter((s) => s.disabledForSite).length;
    if (zapperState && zapperState.disabled) count += 1;
    count += Array.isArray(currentZapperRules) ? currentZapperRules.length : 0;
    if (lastNoAutoplayState?.overrideState && lastNoAutoplayState.overrideState !== 'none') count += 1;
    summary.textContent = count === 0
        ? t('popup_follows_settings', undefined, 'Follows Settings defaults')
        : count === 1
            ? t('popup_override_count_one', undefined, '1 override on this site')
            : t('popup_override_count_other', [String(count)], `${count} overrides on this site`);
    footer.hidden = false;
}

// The per-site switches act on `host`, so they stay locked until the current site's state is on screen.
function lockSiteControls() {
    siteControlsLocked = true;
    for (const id of [
        'site-enabled-toggle', 'enable-toggle', 'userscripts-site-toggle',
        'zapper-enabled-toggle', 'no-autoplay-site-toggle', 'cosmetic-site-toggle',
        'cosmetic-override-reset', 'autoplay-override-reset',
        'zapper-activate', 'zapper-rules-toggle', 'zapper-clear',
    ]) {
        const control = $(id);
        if (control) control.disabled = true;
    }
    if (typeof document.querySelectorAll === 'function') {
        for (const el of document.querySelectorAll('.filter-scope-toggle, .userscript-toggle, .rule-delete')) el.disabled = true;
    }
}

async function showYouTubeQuality(siteHost) {
    const section = $('youtube-quality');
    if (!section) return;
    section.hidden = !/(^|\.)youtube\.com$/.test(siteHost) || siteHost === 'music.youtube.com';
    if (section.hidden || section.dataset.ready) return;
    const keys = ['youtubeWifi', 'youtubeMobile'];
    const prefs = await browser.storage.local.get(keys);
    for (const key of keys) {
        const select = $(key);
        select.replaceChildren(new Option(t('popup_youtube_auto', undefined, 'Auto'), '0'));
        for (const height of [2160, 1440, 1080, 720, 480, 360, 240, 144]) select.add(new Option(`${height}p`, String(height)));
        select.value = String(prefs[key] || 0);
        select.onchange = () => browser.storage.local.set({ [key]: Number(select.value) });
    }
    section.dataset.ready = 'true';
}

// The page keeps the timer, so an open popup is not needed for it to run (#1305).
async function showSleepTimer(tabId, siteHost) {
    const section = $('youtube-sleep');
    if (!section) return;
    const send = (minutes) => browser.tabs.sendMessage(tabId, { type: 'wblock:sleepTimer', minutes }, { frameId: TOP_FRAME_ID }).catch(() => null);
    const state = /(^|\.)youtube\.com$/.test(siteHost) ? await send() : null;
    if (siteHost !== host) return;
    section.hidden = state?.ok !== true;
    if (section.hidden) return;
    const select = $('youtubeSleep');
    const minutesLabel = new Intl.NumberFormat(undefined, { style: 'unit', unit: 'minute' });
    const render = (remainingMs) => {
        select.replaceChildren(new Option(t('popup_sleep_timer_off', undefined, 'Off'), '0'));
        const left = Math.ceil(remainingMs / 60000);
        for (const minutes of new Set([left, 15, 30, 45, 60, 90].filter(Boolean).sort((a, b) => a - b))) {
            select.add(new Option(minutesLabel.format(minutes), String(minutes)));
        }
        select.value = String(left);
    };
    render(state.remainingMs);
    select.onchange = async () => {
        const reply = await send(Number(select.value));
        if (reply?.ok !== true) setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
        render(reply?.ok === true ? reply.remainingMs : 0);
    };
}

function reportApplyOutcome(result) {
    if (result && result.requiresFullApply) {
        setError(t('popup_warning_open_app_to_apply', undefined, 'Open wBlock to finish applying filters.'), { scrollToTop: false });
        applyNoticeShown = true;
    } else if (Number(result && result.failedTargets) > 0) {
        setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
    }
}

async function runSiteControlUpdate(control, action, { label, revert } = {}) {
    try {
        setError('');
        control.disabled = true;
        await action();
    } catch (error) {
        console.error(`[wBlock] Failed to ${label}:`, error);
        setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
        if (revert) revert();
    } finally {
        await refreshUi({ preserveError: true });
    }
}

function setupListeners() {
    const rulesToggle = $('zapper-rules-toggle');
    const rulesContainer = $('zapper-rules');
    const disableToggle = $('enable-toggle');
    const zapperEnabledToggle = $('zapper-enabled-toggle');
    const zapperActivate = $('zapper-activate');
    const zapperClear = $('zapper-clear');
    const userscriptCommands = $('userscript-commands');
    const userscriptsList = $('userscripts-list');
    const resumeButton = $('resume-blocking');
    const updateFiltersButton = $('update-filters');

    if (updateFiltersButton) {
        const label = t('popup_button_update_filters', undefined, 'Update Filters');
        updateFiltersButton.title = label;
        updateFiltersButton.setAttribute('aria-label', label);
        updateFiltersButton.addEventListener('click', () => {
            (updateFiltersButton.dataset.openInApp === 'true' ? openWBlockApp('update-filters') : startFilterUpdate())
                .catch((error) => console.error('[wBlock] Filter update action failed:', error));
        });
    }

    const openAppButton = $('open-app');
    if (openAppButton) {
        const label = t('popup_button_open_short', undefined, 'Open wBlock');
        openAppButton.title = label;
        openAppButton.setAttribute('aria-label', label);
        openAppButton.addEventListener('click', () => {
            openAppWithFallback({ action: 'openApp' }, 'open').catch((error) => console.error('[wBlock] Could not open wBlock:', error));
        });
    }

    $('userscripts-toggle')?.addEventListener('click', () => setUserscriptsExpanded(!userscriptsExpanded));
    $('filter-lists-toggle')?.addEventListener('click', () => setFilterListsExpanded(!filterListsExpanded));

    $('filter-lists-list')?.addEventListener('change', (event) => {
        const input = getClosestTarget(event, 'input.filter-scope-toggle');
        if (!input || !host) return;
        const filterId = input.getAttribute('data-filter-id');
        const nextEnabled = input.checked;
        void runSiteControlUpdate(input, async () => {
            const response = await setSiteFilterListState(host, filterId, nextEnabled);
            renderSiteFilterLists(response, siteControlsLocked);
            if (response && response.requiresFullApply) reportApplyOutcome(response);
        }, { label: 'update per-site filter scope', revert: () => { input.checked = !nextEnabled; } });
    });

    const cosmeticOverrideReset = $('cosmetic-override-reset');
    cosmeticOverrideReset?.addEventListener('click', () => {
        if (!host) return;
        void runSiteControlUpdate(cosmeticOverrideReset, async () => {
            const result = await setSiteCosmeticFilteringState(host, true, { reset: true });
            await clearConfigCache();
            if (result && result.requiresFullApply) reportApplyOutcome(result);
            await reloadActiveTab(tab && tab.id);
        }, { label: 'reset cosmetic override' });
    });

    const autoplayOverrideReset = $('autoplay-override-reset');
    autoplayOverrideReset?.addEventListener('click', () => {
        if (!host) return;
        void runSiteControlUpdate(autoplayOverrideReset, () => setNoAutoplaySiteAllowed(host, false, { reset: true }), { label: 'reset autoplay override' });
    });

    $('site-fix-start')?.addEventListener('click', () => { void runSiteFix(); });
    $('site-fix-undo')?.addEventListener('click', () => { void runSiteFix({ undo: true }); });
    $('site-fix-open')?.addEventListener('click', () => {
        openAppWithFallback({ action: 'openApp' }, 'open').catch((error) => console.error('[wBlock] Could not open wBlock:', error));
    });
    $('site-fix-report')?.addEventListener('click', () => {
        // Lists beyond the defaults are the last thing worth trying before a report.
        if (siteFix?.more === true) { void runSiteFix({ more: true }); return; }
        openSiteReport().catch((error) => console.error('[wBlock] Could not open the report form:', error));
    });

    $('open-site-overrides')?.addEventListener('click', () => {
        const cleanHost = typeof host === 'string' ? host.trim() : '';
        const message = cleanHost ? { action: 'openApp', destination: 'site-overrides', host: cleanHost } : { action: 'openApp', destination: 'site-overrides' };
        const path = cleanHost ? `site-overrides?host=${encodeURIComponent(cleanHost)}` : 'site-overrides';
        openAppWithFallback(message, path).catch((error) => console.error('[wBlock] Could not open Site Overrides:', error));
    });

    rulesToggle?.addEventListener('click', async () => {
        const targetHost = host;
        try {
            setError('');
            if (zapperRulesExpanded) { setRulesExpanded(false); return; }
            // Lay rows out before the panel grows so the height animation has its final size from frame 1.
            renderZapperRules(currentZapperRules);
            setRulesExpanded(true);
            const fetched = (await getAuthoritativeZapperState(targetHost)).rules;
            const authoritative = Array.isArray(fetched) ? fetched : [];
            if (!zapperRulesExpanded || host !== targetHost) return;
            const changed = authoritative.length !== currentZapperRules.length
                || authoritative.some((rule, index) => rule !== currentZapperRules[index]);
            currentZapperRules = authoritative;
            if (changed) renderZapperRules(currentZapperRules);
        } catch (error) {
            console.error('[wBlock] Failed to toggle rules:', error);
            setError(t('popup_error_load_rules', undefined, 'Failed to load rules.'));
        }
    });

    rulesContainer?.addEventListener('click', async (event) => {
        const element = getClosestTarget(event, 'button.rule-delete');
        if (!element || element.disabled || siteControlsLocked) return;
        const idx = Number(element.getAttribute('data-index'));
        if (!Number.isFinite(idx) || idx < 0 || idx >= currentZapperRules.length) return;
        const targetHost = host;
        const targetTab = tab;
        try {
            setError('');
            const next = currentZapperRules.slice();
            const [deleted] = next.splice(idx, 1);
            await saveZapperRules(targetHost, next, { added: [], removed: [deleted] });
            const updated = (await getAuthoritativeZapperState(targetHost)).rules;
            if (host === targetHost) {
                currentZapperRules = updated;
                renderZapperRules(currentZapperRules);
                renderZapperCount(targetHost, currentZapperRules.length);
            }
            await notifyZapperRulesChanged(targetTab && targetTab.id);
        } catch (error) {
            console.error('[wBlock] Failed to delete rule:', error);
            setError(t('popup_error_delete_rule', undefined, 'Failed to delete rule.'));
        }
    });

    for (const toggle of [disableToggle, $('site-enabled-toggle')].filter(Boolean)) {
        const allComponents = toggle.id === 'site-enabled-toggle';
        toggle.addEventListener('change', async () => {
            const generation = ++siteToggleGeneration;
            siteToggleInFlight = true;
            const next = !toggle.checked;
            const previousChecked = !toggle.checked;
            const targetHost = host;
            const targetTab = tab;
            const setAppliedStatus = (disabled) => setStatus(
                disabled ? t('popup_status_disabled', undefined, 'Disabled') : t('popup_status_active', undefined, 'Active'),
                disabled ? 'disabled' : 'active'
            );
            try {
                if (!targetHost) { toggle.checked = previousChecked; return; }
                setError('');
                lockSiteControls();
                setStatus(next ? t('popup_status_disabling', undefined, 'Disabling…') : t('popup_status_enabling', undefined, 'Enabling…'), 'neutral');
                const updateResult = await setSiteDisabledState(targetHost, next, allComponents);
                await clearConfigCache();
                reportApplyOutcome(updateResult);
                toggle.checked = !next;
                if (updateResult && updateResult.requiresFullApply) {
                    setStatus(t('popup_status_pending', undefined, 'Pending'), 'neutral');
                } else {
                    setAppliedStatus(next);
                }
                await reloadActiveTab(targetTab && targetTab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update disabled state:', error);
                // The native write can finish after the popup times out; re-read before treating as a hard failure.
                const actuallyDisabled = await readSiteDisabledStateAfterTimeout(targetHost, allComponents).catch((reconcileError) => {
                    console.warn('[wBlock] Failed to reconcile site setting after error:', reconcileError);
                    return null;
                });
                if (typeof actuallyDisabled === 'boolean') {
                    toggle.checked = !actuallyDisabled;
                    if (actuallyDisabled === next) {
                        setAppliedStatus(next);
                        await reloadActiveTab(targetTab && targetTab.id);
                        return;
                    }
                } else {
                    toggle.checked = previousChecked;
                }
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                setStatus(t('popup_status_error', undefined, 'Error'), 'error');
            } finally {
                if (generation === siteToggleGeneration) {
                    siteToggleInFlight = false;
                    await refreshUi({ preserveError: true });
                }
            }
        });
    }

    zapperEnabledToggle?.addEventListener('change', async () => {
        const nextEnabled = zapperEnabledToggle.checked;
        const targetHost = host;
        const targetTab = tab;
        let applying = false;
        await runSiteControlUpdate(zapperEnabledToggle, async () => {
            const response = await setSiteZapperDisabled(targetHost, !nextEnabled);
            applying = response.applying === true;
            if (!applying) reportApplyOutcome(response);
            const disabled = Boolean(response && response.disabled);
            zapperEnabledToggle.checked = !disabled;
            if (zapperActivate) zapperActivate.disabled = (disableToggle ? !disableToggle.checked : false) || disabled;
            await reloadActiveTab(targetTab.id);
        }, { label: 'update Zapper state', revert: () => { zapperEnabledToggle.checked = !nextEnabled; } });
        if (!applying) return;
        // Rules compiled before the switch keep hiding things until the app has applied.
        const outcome = await pollFilterUpdateStatus().catch(() => null);
        if (host !== targetHost) return;
        if (!outcome || outcome.state === 'failed') reportApplyOutcome({ requiresFullApply: true });
        else await reloadActiveTab(targetTab.id);
    });

    const userscriptsSiteToggle = $('userscripts-site-toggle');
    userscriptsSiteToggle?.addEventListener('change', () => {
        const nextDisabled = !userscriptsSiteToggle.checked;
        void runSiteControlUpdate(userscriptsSiteToggle, async () => {
            await setUserScriptsSiteDisabled(host, nextDisabled);
            const page = await fetchPageUserScripts(tab && tab.url);
            userScriptsSiteDisabled = page.siteDisabled;
            renderPageUserScripts(page.scripts, siteControlsLocked);
            await reloadActiveTab(tab && tab.id);
        }, { label: 'update userscripts site setting', revert: () => { userscriptsSiteToggle.checked = nextDisabled; } });
    });

    const noAutoplaySiteToggle = $('no-autoplay-site-toggle');
    noAutoplaySiteToggle?.addEventListener('change', () => {
        const nextBlocked = noAutoplaySiteToggle.checked;
        void runSiteControlUpdate(noAutoplaySiteToggle, () => setNoAutoplaySiteAllowed(host, !nextBlocked), {
            label: 'update No Autoplay site setting',
            revert: () => { noAutoplaySiteToggle.checked = !nextBlocked; },
        });
    });

    const cosmeticSiteToggle = $('cosmetic-site-toggle');
    cosmeticSiteToggle?.addEventListener('change', () => {
        const nextEnabled = cosmeticSiteToggle.checked;
        const targetHost = host;
        const targetTab = tab;
        if (!targetHost) { cosmeticSiteToggle.checked = !nextEnabled; return; }
        void runSiteControlUpdate(cosmeticSiteToggle, async () => {
            const updateResult = await setSiteCosmeticFilteringState(targetHost, nextEnabled);
            await clearConfigCache();
            reportApplyOutcome(updateResult);
            cosmeticSiteToggle.checked = Boolean(updateResult && updateResult.enabled);
            await reloadActiveTab(targetTab && targetTab.id);
        }, { label: 'update cosmetic filtering setting', revert: () => { cosmeticSiteToggle.checked = !nextEnabled; } });
    });

    zapperActivate?.addEventListener('click', async () => {
        try {
            setError('');
            await activateZapperInTab(tab.id);
            window.close();
        } catch (error) {
            console.error('[wBlock] Failed to activate zapper:', error);
            setError(t('popup_error_zapper_unavailable', undefined, 'Element Zapper is unavailable on this page.'));
        }
    });

    userscriptsList?.addEventListener('change', async (event) => {
        const input = getClosestTarget(event, 'input.userscript-toggle');
        if (!input || !tab || !tab.id) return;
        const scriptId = input.getAttribute('data-script-id') || '';
        const disabledForSite = !input.checked;
        try {
            setError('');
            input.disabled = true;
            const response = await setUserscriptSiteDisabled(scriptId, disabledForSite);
            if (!response || response.ok === false) {
                throw new Error((response && response.error) || t('popup_error_update_userscript', undefined, 'Failed to update userscript setting.'));
            }
            currentPageUserScripts = currentPageUserScripts.map((script) => (
                script.id === scriptId ? { ...script, disabledForSite, running: !disabledForSite } : script
            ));
            renderPageUserScripts(currentPageUserScripts, siteControlsLocked);
            await reloadActiveTab(tab.id);
        } catch (error) {
            console.error('[wBlock] Failed to update userscript site setting:', error);
            setError((error && error.message) || t('popup_error_update_userscript', undefined, 'Failed to update userscript setting.'));
            input.checked = !input.checked;
            input.disabled = false;
        }
    });

    userscriptCommands?.addEventListener('click', async (event) => {
        const button = getClosestTarget(event, 'button.command-btn');
        if (!button || !tab || !tab.id) return;
        const bridgeId = button.getAttribute('data-bridge-id') || '';
        const commandId = button.getAttribute('data-command-id') || '';
        const frameId = Number(button.getAttribute('data-frame-id'));
        if (!bridgeId || !commandId || !Number.isFinite(frameId)) return;
        try {
            setError('');
            button.disabled = true;
            const response = await invokeUserscriptCommand(tab.id, frameId, bridgeId, commandId);
            if (!response || response.ok === false) {
                throw new Error((response && response.error) || t('popup_error_load_popup', undefined, 'Failed to load popup.'));
            }
            await refreshUi();
        } catch (error) {
            console.error('[wBlock] Failed to invoke userscript menu command:', error);
            setError((error && error.message) || t('popup_error_load_popup', undefined, 'Failed to load popup.'));
            button.disabled = false;
        }
    });

    resumeButton?.addEventListener('click', async () => {
        if (resumeInFlight) return;
        resumeInFlight = true;
        const restorePaused = (errorKey, fallback) => {
            setError(t(errorKey, undefined, fallback));
            resumeButton.disabled = false;
            resumeButton.removeAttribute('aria-busy');
            setStatus(t('popup_status_paused', undefined, 'Paused'), 'disabled');
        };
        try {
            setError('');
            resumeButton.disabled = true;
            resumeButton.setAttribute('aria-busy', 'true');
            setStatus(t('popup_status_resuming', undefined, 'Resuming…'), 'neutral');
            const result = await resumeBlocking();
            if (result.status === 'unavailable') {
                restorePaused('popup_error_resume_unavailable', 'Open wBlock to resume blocking.');
                return;
            }
            await refreshUi();
        } catch (error) {
            console.error('[wBlock] Failed to resume blocking:', error);
            restorePaused('popup_error_resume_blocking', 'Failed to resume blocking.');
        } finally {
            resumeInFlight = false;
        }
    });

    zapperClear?.addEventListener('click', async () => {
        const targetHost = host;
        const targetTab = tab;
        if (!targetHost) return;
        try {
            setError('');
            const { meta } = await readZapperSiteRecord(targetHost);
            await writeZapperSiteRecord(targetHost, {
                rules: [],
                meta: { ...meta, pendingSync: true, pendingAdded: null, pendingRemoved: [], lastLocalEditAt: Date.now() },
            });
            const syncedRules = await syncRulesToNative(targetHost, []);
            if (host === targetHost) {
                currentZapperRules = Array.isArray(syncedRules) ? syncedRules : [];
                renderZapperCount(targetHost, currentZapperRules.length);
                if (zapperRulesExpanded) renderZapperRules(currentZapperRules);
            }
            await notifyZapperRulesChanged(targetTab && targetTab.id);
            await reloadActiveTab(targetTab && targetTab.id);
        } catch (error) {
            console.error('[wBlock] Failed to clear zaps:', error);
            setError(t('popup_error_clear_rules', undefined, 'Failed to clear zapper rules.'));
        }
    });
}

// While the app finishes a resume, recheck so the zapper and switches unlock once it commits.
let resumeRecheckTimer = null;
function scheduleResumeRecheck(resuming) {
    clearTimeout(resumeRecheckTimer);
    resumeRecheckTimer = resuming ? setTimeout(() => { refreshUi({ resumeRecheck: true }).catch(() => {}); }, 2000) : null;
}

// Each load supersedes the ones before it so a slow answer for a previous page cannot overwrite the current one.
let popupLoadGeneration = 0;

async function fetchPopupState(targetHost, targetUrl) {
    const message = { action: 'getPopupState' };
    if (targetHost) message.host = targetHost;
    if (typeof targetUrl === 'string' && targetUrl.length > 0) message.url = targetUrl;
    try {
        const response = await sendNativeMessage(message);
        return response && normalizeBlockingPausedState(response.pauseState)
            ? { supported: true, data: response }
            : { supported: false };
    } catch (error) {
        const reason = errMsg(error);
        // Older background relays reject unknown actions with "Invalid popup native request".
        if (/Invalid popup native request/i.test(reason)) return { supported: false };
        // Preserve raw sender/timeout/transport failures (#896) without issuing 7 redundant calls.
        console.error('[wBlock] Failed to load batched popup state:', error);
        return { supported: true, error: reason };
    }
}

async function refreshUi(options = {}) {
    const generationAtStart = siteToggleGeneration;
    const load = ++popupLoadGeneration;
    const stale = () => load !== popupLoadGeneration;
    if (!siteToggleInFlight && !options.preserveError && !applyNoticeShown) setError('');
    const isMac = await isMacPlatform();
    if (stale()) return;
    const updateFiltersButton = $('update-filters');
    if (updateFiltersButton) {
        updateFiltersButton.hidden = false;
        updateFiltersButton.dataset.openInApp = String(!isMac);
    }
    if (isMac) refreshFilterUpdateStatus().catch((error) => console.warn('[wBlock] Failed to restore filter update status:', error));
    if (!options.resumeRecheck) {
        browser.runtime.sendMessage({ action: 'wblock:installRemoveParamDNRRules', force: false }).catch((error) => {
            console.warn('[wBlock] Failed to refresh removeparam DNR rules:', error);
        });
    }

    const hostEl = $('site-host');
    const disableToggle = $('enable-toggle');
    const siteToggle = $('site-enabled-toggle');
    if (siteToggle) siteToggle.disabled = true;
    const zapperEnabledToggle = $('zapper-enabled-toggle');
    const zapperActivate = $('zapper-activate');
    const rulesToggle = $('zapper-rules-toggle');
    const userscriptsSection = $('userscripts-section');
    const pausedPrompt = $('paused-prompt');
    const pausedPromptTitle = $('paused-prompt-title');
    const pausedPromptMessage = $('paused-prompt-message');
    const resumeButton = $('resume-blocking');

    const activeTab = await getActiveTabWithRetry();
    if (stale()) return;
    let pageSupport = getPageSupport(activeTab);
    let supportProbe = null;
    if (!pageSupport.supported && hasTabId(activeTab) && (typeof activeTab.url !== 'string' || !activeTab.url)) {
        supportProbe = await probeTabSupport(activeTab.id);
        if (stale()) return;
        if (supportProbe) pageSupport = { supported: true, host: supportProbe.host };
    }
    tab = activeTab;
    if (pageSupport.host !== host) lockSiteControls();
    host = pageSupport.host;
    void showYouTubeQuality(host);
    void showSleepTimer(activeTab?.id, host);
    if (hostEl) hostEl.textContent = host || '—';
    siteFixAvailable = false;

    if (!pageSupport.supported) {
        renderSiteFix();
        setStatus(t('popup_status_unsupported', undefined, 'Unsupported'), 'neutral');
        for (const el of [disableToggle, zapperEnabledToggle, zapperActivate, rulesToggle]) if (el) el.disabled = true;
        if (pausedPrompt) pausedPrompt.hidden = true;
        if (resumeButton) resumeButton.hidden = true;
        currentPageUserScripts = [];
        userscriptsExpanded = false;
        renderPageUserScripts([], true);
        if (userscriptsSection) userscriptsSection.hidden = true;
        renderUserscriptCommands([]);
        await logExtensionDiagnostic({
            event: 'popup_support_fallback', source: 'popup', outcome: 'unsupported',
            reason: 'url_unsupported', tabId: tab && tab.id ? tab.id : '', protocol: pageSupport.protocol,
        });
        if (stale()) return;
        renderZapperCount('', 0);
        setRulesExpanded(false);
        setFilterListsExpanded(false);
        renderSiteFilterLists({ categories: [], lists: [] }, true);
        const noAutoplayState = await getNoAutoplayState('');
        if (stale()) return;
        updateNoAutoplayControls(noAutoplayState, { host: '', locked: true });
        updateCosmeticControls({ enabled: false, globalEnabled: true, overrideState: 'none' }, { host: '', locked: true });
        updateSiteOverridesFooter('', null, null);
        return;
    }

    await flushAsleepZapperFallback();
    if (stale()) return;

    const contentScriptReachablePromise = supportProbe ? Promise.resolve(supportProbe) : probeTabSupport(tab.id);
    const popupStatePromise = fetchPopupState(host, tab.url);
    setStatus(t('popup_status_checking', undefined, 'Checking…'), 'neutral');

    const batched = await popupStatePromise;
    if (stale()) return;

    let pauseState, siteState, siteFilterLists, zapperState, noAutoplayState, cosmeticState, page;
    if (batched.supported && batched.error !== undefined) {
        pauseState = { error: batched.error };
        siteState = { disabled: null, whitelisted: false, allDisabled: null };
        siteFilterLists = { categories: [], lists: [] };
        zapperState = { rules: [], disabled: false };
        noAutoplayState = { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: 'none' };
        cosmeticState = { enabled: null, globalEnabled: true, overrideState: 'none' };
        page = { scripts: [], siteDisabled: false };
    } else if (batched.supported && batched.data) {
        const data = batched.data;
        pauseState = normalizeBlockingPausedState(data.pauseState);
        [siteState, siteFilterLists, zapperState, noAutoplayState, cosmeticState, page] = await Promise.all([
            data.siteState && typeof data.siteState === 'object' ? normalizeSiteDisabledState(data.siteState) : getSiteDisabledState(host),
            data.siteFilterLists && typeof data.siteFilterLists === 'object' ? normalizeSiteFilterLists(data.siteFilterLists) : getSiteFilterLists(host),
            getAuthoritativeZapperState(host, normalizeNativeZapperState(data.zapperState) ? data.zapperState : undefined),
            getNoAutoplayState(host, isNativeNoAutoplayState(data.noAutoplayState) ? data.noAutoplayState : undefined),
            data.cosmeticState && typeof data.cosmeticState === 'object' ? normalizeSiteCosmeticFilteringState(data.cosmeticState) : getSiteCosmeticFilteringState(host),
            data.pageUserScripts && Array.isArray(data.pageUserScripts.userScripts) ? normalizePageUserScripts(data.pageUserScripts) : fetchPageUserScripts(tab.url),
        ]);
    } else {
        [pauseState, siteState, siteFilterLists, zapperState, noAutoplayState, cosmeticState, page] = await Promise.all([
            getBlockingPausedState(), getSiteDisabledState(host), getSiteFilterLists(host),
            getAuthoritativeZapperState(host), getNoAutoplayState(host),
            getSiteCosmeticFilteringState(host), fetchPageUserScripts(tab.url),
        ]);
    }
    if (stale()) return;
    const disabled = siteState.disabled;
    siteWhitelisted = siteState.whitelisted;
    allSiteComponentsDisabled = siteState.allDisabled;
    if (pauseState.error !== undefined) {
        renderSiteFix();
        setStatus(t('popup_status_error', undefined, 'Error'), 'disabled');
        // The raw reason tells a support screenshot apart from #896.
        setError(`${t('popup_error_load_popup', undefined, 'Failed to load popup.')} (${pauseState.error})`);
        for (const el of [disableToggle, zapperEnabledToggle, zapperActivate, resumeButton]) if (el) el.disabled = true;
        if (pausedPrompt) pausedPrompt.hidden = true;
        if (resumeButton) resumeButton.hidden = true;
        updateNoAutoplayControls(noAutoplayState, { host, locked: true });
        updateCosmeticControls(cosmeticState, { host, locked: true });
        return;
    }
    siteControlsLocked = false;
    siteFix = batched.data?.siteFix ?? null;
    siteFixAvailable = siteFix !== null && !pauseState.paused && pauseState.needsAppUpgrade !== true;
    renderSiteFix();

    const { paused: blockingPaused, resumeAvailable, filtersPaused, userScriptsPaused, elementZapperPaused: zapperPaused } = pauseState;
    const needsAppUpgrade = pauseState.needsAppUpgrade === true;
    const resuming = blockingPaused && pauseState.resuming === true;
    scheduleResumeRecheck(resuming);
    const allPaused = filtersPaused && userScriptsPaused && zapperPaused;
    const partiallyPaused = blockingPaused && !allPaused;
    const siteDisabled = disabled === true;
    const siteDisabledUnknown = disabled === null;
    const skipSiteToggleCommit = siteToggleInFlight || generationAtStart !== siteToggleGeneration;
    const zapperRulesDisabled = zapperState.disabled === true;
    if (disableToggle) {
        if (siteDisabledUnknown) {
            disableToggle.disabled = true;
        } else if (!skipSiteToggleCommit) {
            disableToggle.checked = !siteDisabled;
            disableToggle.disabled = filtersPaused || siteWhitelisted;
        }
    }
    if (siteToggle && !skipSiteToggleCommit) {
        siteToggle.checked = allSiteComponentsDisabled === false;
        siteToggle.disabled = blockingPaused || siteWhitelisted || allSiteComponentsDisabled === null;
    }
    if (pausedPrompt) pausedPrompt.hidden = !blockingPaused || resuming;
    if (resumeButton) {
        const resumeLabel = t('popup_button_resume_blocking', undefined, 'Resume Blocking');
        resumeButton.title = resumeLabel;
        resumeButton.setAttribute('aria-label', resumeLabel);
        resumeButton.hidden = !(blockingPaused && resumeAvailable) || resuming;
        resumeButton.disabled = !(blockingPaused && resumeAvailable);
        resumeButton.removeAttribute('aria-busy');
    }
    if (pausedPromptTitle) pausedPromptTitle.textContent = t('popup_paused_prompt_title', undefined, 'Protection Paused');
    if (pausedPromptMessage) {
        const pausedNames = partiallyPaused ? [
            filtersPaused && t('popup_content_filtering', undefined, 'Content Filtering'),
            zapperPaused && t('popup_element_zapper', undefined, 'Element Zapper'),
            userScriptsPaused && t('popup_userscripts', undefined, 'Userscripts & Userstyles'),
        ].filter(Boolean) : [];
        pausedPromptMessage.textContent = pausedNames.join(', ');
        pausedPromptMessage.hidden = pausedNames.length === 0;
    }
    if (zapperEnabledToggle) {
        zapperEnabledToggle.checked = !zapperRulesDisabled;
        zapperEnabledToggle.disabled = siteWhitelisted || zapperPaused || siteToggleInFlight;
    }
    updateNoAutoplayControls(noAutoplayState, { host, siteDisabled: siteWhitelisted || allPaused, locked: siteToggleInFlight });
    updateCosmeticControls(cosmeticState, { host, siteDisabled: siteWhitelisted || siteDisabled || filtersPaused, locked: siteToggleInFlight });
    if (needsAppUpgrade && !blockingPaused && !options.preserveError) {
        setError(t('popup_warning_open_app_to_finish_update', undefined, 'Open wBlock to finish updating and restore script and cosmetic blocking.'));
    }
    if (!skipSiteToggleCommit || blockingPaused) {
        if (resuming) setStatus(t('popup_status_resuming', undefined, 'Resuming…'), 'neutral');
        else if (needsAppUpgrade && !blockingPaused) setStatus(t('popup_status_update_pending', undefined, 'Update Pending'), 'neutral');
        else if ((siteDisabledUnknown || allSiteComponentsDisabled === null) && !blockingPaused) setStatus(t('popup_status_unavailable', undefined, 'Unavailable'), 'neutral');
        else setStatus(
            blockingPaused && !partiallyPaused ? t('popup_status_paused', undefined, 'Paused')
                : blockingPaused ? t('popup_status_partially_paused', undefined, 'Partially Paused')
                    : allSiteComponentsDisabled ? t('popup_status_disabled', undefined, 'Disabled')
                        : t('popup_status_active', undefined, 'Active'),
            blockingPaused ? 'paused' : (allSiteComponentsDisabled ? 'disabled' : 'active')
        );
    }

    if (zapperActivate) zapperActivate.disabled = siteWhitelisted || zapperPaused || zapperRulesDisabled;
    if (rulesToggle) rulesToggle.disabled = zapperPaused;
    userScriptsSiteDisabled = page.siteDisabled;
    renderPageUserScripts(page.scripts, siteWhitelisted || userScriptsPaused || siteToggleInFlight);
    currentZapperRules = zapperState.rules;
    if (backgroundAsleep && !siteWhitelisted && !zapperPaused && !zapperRulesDisabled && currentZapperRules.length > 0 && tab?.id) {
        void applyZapperSheetDirectly(tab.id, currentZapperRules);
    }
    renderZapperCount(host, currentZapperRules.length);
    const zapperClear = $('zapper-clear');
    if (zapperClear) zapperClear.disabled = zapperPaused || currentZapperRules.length === 0;
    renderSiteFilterLists(siteFilterLists, filtersPaused || siteWhitelisted || siteDisabled || siteToggleInFlight);
    if (zapperRulesExpanded) renderZapperRules(currentZapperRules);
    updateSiteOverridesFooter(host, siteState, zapperState);
    const contentScriptReachable = await contentScriptReachablePromise;
    if (stale()) return;
    if (!options.visibilityCorrected && contentScriptReachable && contentScriptReachable.visible === false) {
        const visibleTab = await findVisibleActiveTab(tab.id);
        if (stale()) return;
        if (visibleTab) {
            boundTabId = visibleTab.id;
            await refreshUi({ ...options, visibilityCorrected: true });
            return;
        }
    }
    const commands = contentScriptReachable ? await fetchUserscriptCommands(tab.id) : [];
    if (stale()) return;
    renderUserscriptCommands(commands);
}

function loadPopup() {
    const load = refreshUi();
    const generation = popupLoadGeneration;
    return withTimeout(load, POPUP_LOAD_TIMEOUT_MS, 'Popup load timed out.').catch((error) => {
        console.error('[wBlock] Popup load failed:', error);
        setError(t('popup_error_load_popup', undefined, 'Failed to load popup.'));
        // A slow cold start can still finish after the timeout; then the error goes away.
        load.then(() => { if (generation === popupLoadGeneration) setError(''); }, () => {});
    });
}

// An open popup follows its window's tab when that tab navigates or the user switches tabs.
let followTabTimer = null;
let followTabPending = false;
function scheduleTabReload() {
    clearTimeout(followTabTimer);
    if (document.hidden) { followTabPending = true; return; }
    followTabTimer = setTimeout(loadPopup, 100);
}

function followActiveTab() {
    browser.tabs.onActivated.addListener((info) => {
        if (!tab || tab.windowId === undefined || info.windowId === tab.windowId) {
            if (typeof info.tabId === 'number' && info.tabId > 0) boundTabId = info.tabId;
            scheduleTabReload();
        }
    });
    browser.tabs.onUpdated.addListener((tabId, changeInfo, updatedTab) => {
        const followed = tab ? tabId === tab.id : Boolean(updatedTab && updatedTab.active);
        if (followed && (changeInfo.url || changeInfo.status === 'complete')) scheduleTabReload();
    });
    document.addEventListener('visibilitychange', () => {
        if (document.hidden || !followTabPending) return;
        followTabPending = false;
        scheduleTabReload();
    });
    window.addEventListener('pagehide', () => { clearTimeout(followTabTimer); followTabTimer = null; });
}

document.addEventListener('DOMContentLoaded', () => {
    // Safari can autofocus the first toolbar button even on a mouse open.
    document.addEventListener('keydown', () => { document.documentElement.classList.add('keyboard-used'); }, { once: true });
    localizeStaticPopupText();
    setupListeners();
    followActiveTab();
    loadPopup();
});
