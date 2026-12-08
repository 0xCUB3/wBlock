const ZAPPER_STORAGE_PREFIX = 'wblock.zapperRules.v1:';
const ZAPPER_META_PREFIX = 'wblock.zapperMeta.v1:';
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
let resumeInFlight = false;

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
    document.addEventListener('visibilitychange', () => {
        if (!document.hidden) resume();
    });
    sync();
}

installPopupAppearanceTracking();

function t(key, substitutions, fallback = '') {
    const message = browser.i18n.getMessage(key, substitutions);
    if (typeof message === 'string' && message.length > 0) {
        return message;
    }
    return fallback;
}

function localizeStaticPopupText() {
    const nodes = document.querySelectorAll('[data-i18n]');
    for (const node of nodes) {
        const key = node.getAttribute('data-i18n');
        if (!key) continue;
        const localized = t(key, undefined, '');
        if (!localized) continue;
        node.textContent = localized;
    }
}

function normalizeDiagnosticFields(fields) {
    return Object.fromEntries(
        Object.entries(fields)
            .filter(([, value]) => value !== undefined && value !== null && value !== '')
            .map(([key, value]) => [key, String(value)])
    );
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

// The background times out each native call by action, with room for the
// native host's slow first launch after an update. A shorter cutoff here
// reported that launch as a failure.
async function sendNativeMessage(message) {
    // The background relays so it can drop its caches around changes.
    const response = await browser.runtime.sendMessage({ action: 'wblock:popup:nativeMessage', message });
    if (response === undefined) {
        // After a Safari relaunch the non-persistent background stays unloaded, so
        // nothing answers the relay. An unloaded background has no in-memory cache,
        // but the persisted config cache survives and would be hydrated on wake, so
        // drop it here (same key the background clears).
        const result = await browser.runtime.sendNativeMessage('application.id', message);
        await browser.storage.local.remove('wblockConfigCacheV2');
        return result;
    }
    if (!response || response.ok !== true) {
        throw new Error((response && response.error) || 'Native message relay failed');
    }
    return response.response;
}

async function logExtensionDiagnostic(fields) {
    const normalizedFields = normalizeDiagnosticFields(fields);
    console.info('[wBlock] Support diagnostic', normalizedFields);
    try {
        await sendNativeMessage({
            action: 'logExtensionDiagnostic',
            fields: normalizedFields,
        }, 1200);
    } catch (error) {
        console.warn('[wBlock] Failed to forward support diagnostic to native log:', error, normalizedFields);
    }
}

function normalizeRules(rules) {
    return Array.from(new Set((rules || [])
        .filter((r) => typeof r === 'string')
        .map((r) => r.trim())
        .filter(Boolean)));
}

function rulesSignature(rules) {
    return normalizeRules(rules).join('\u001f');
}

function zapperMetaKey(host) {
    return `${ZAPPER_META_PREFIX}${host}`;
}

// The content script writes the pending delta into this same meta record, so
// every field it uses must survive a normalize here.
function normalizeSyncMeta(raw) {
    const source = raw && typeof raw === 'object' ? raw : {};
    const lastLocalEditAt = Number(source.lastLocalEditAt);
    const lastSyncAt = Number(source.lastSyncAt);
    const pendingSync = Boolean(source.pendingSync);
    return {
        pendingSync,
        // Null marks pending state saved before edits were kept as deltas.
        pendingAdded: !pendingSync ? [] : Array.isArray(source.pendingAdded) ? normalizeRules(source.pendingAdded) : null,
        pendingRemoved: pendingSync ? normalizeRules(source.pendingRemoved) : [],
        lastLocalEditAt: Number.isFinite(lastLocalEditAt) ? lastLocalEditAt : 0,
        lastSyncAt: Number.isFinite(lastSyncAt) ? lastSyncAt : 0,
        disabled: source.disabled === true,
    };
}

// Pending edits travel as add/remove deltas. Pushing the full local list after a
// failed sync would erase rules added from another surface (Share Sheet, another tab).
function pendingDeltaOf(meta) {
    return meta.pendingAdded === null ? null : { added: meta.pendingAdded, removed: meta.pendingRemoved };
}

function deltaKey(delta) {
    return JSON.stringify([delta.added, delta.removed]);
}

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
    if (!host) return normalizeSyncMeta(null);
    try {
        const key = zapperMetaKey(host);
        const result = await browser.storage.local.get(key);
        return normalizeSyncMeta(result[key]);
    } catch {
        return normalizeSyncMeta(null);
    }
}

async function setSyncMeta(host, patch) {
    if (!host) return;
    const key = zapperMetaKey(host);
    const current = await getSyncMeta(host);
    const next = normalizeSyncMeta({
        ...current,
        ...patch,
    });
    await browser.storage.local.set({ [key]: next });
}

async function cacheZapperState(host, rules, disabled) {
    if (!host) return;
    const key = zapperStorageKey(host);
    await browser.storage.local.set({ [key]: normalizeRules(rules) });
    await setSyncMeta(host, {
        pendingSync: false,
        lastSyncAt: Date.now(),
        disabled: disabled === true,
    });
}

async function migrateLegacyZapperRulesDisabled(host, rules = null) {
    if (!host) return false;
    const key = `wblock.zapperRulesDisabled.v1:${host}`;
    try {
        const result = await browser.storage.local.get(key);
        if (result[key] !== true) {
            return false;
        }
        if (Array.isArray(rules) && rules.length > 0) {
            await syncRulesToNative(host, rules);
        }
        const response = await setSiteZapperDisabled(host, true);
        // Keep the legacy flag unless native confirmed the write, so a failed or timed-out write retries on the next open.
        if (response && response.ok === true) await browser.storage.local.remove(key);
        return Boolean(response && response.disabled);
    } catch (error) {
        console.warn('[wBlock] Failed to migrate legacy Zapper state:', error);
        return false;
    }
}

function normalizeNativeZapperState(response) {
    if (!response || !Array.isArray(response.rules)) {
        return null;
    }
    return {
        rules: normalizeRules(response.rules),
        disabled: response.disabled === true,
    };
}

// Native's list is authoritative after a sync. A pending delta clears only when no
// newer edit merged into it while this sync was in flight.
async function adoptSyncedRules(host, rules, delta) {
    const normalized = normalizeRules(rules);
    await browser.storage.local.set({ [zapperStorageKey(host)]: normalized });
    const current = pendingDeltaOf(await getSyncMeta(host));
    const settled = !delta || (current !== null && deltaKey(current) === deltaKey(delta));
    await setSyncMeta(host, settled
        ? { pendingSync: false, pendingAdded: [], pendingRemoved: [], lastSyncAt: Date.now() }
        : { lastSyncAt: Date.now() });
    return normalized;
}

// A delta is merged natively; the full list rides along for relays that only forward `rules`.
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
        if (response && Array.isArray(response.rules)) {
            return await adoptSyncedRules(host, response.rules, delta);
        }
        return null;
    } catch {
        try {
            const response = await sendNativeMessage({
                action: 'syncZapperRules',
                hostname: host,
                ...payload
            });
            if (response && Array.isArray(response.rules)) {
                return await adoptSyncedRules(host, response.rules, delta);
            }
        } catch {
            return null;
        }
        return null;
    }
}

async function reconcileNativeZapperState(host, response) {
    const state = normalizeNativeZapperState(response);
    if (!state) {
        return null;
    }
    const localRules = await loadZapperRules(host);
    const localSig = rulesSignature(localRules);
    const nativeSig = rulesSignature(state.rules);
    const meta = await getSyncMeta(host);
    if (meta.pendingSync && localSig !== nativeSig) {
        const reconciled = await syncRulesToNative(host, localRules, pendingDeltaOf(meta));
        const rules = Array.isArray(reconciled) ? reconciled : localRules;
        const disabled = state.disabled || await migrateLegacyZapperRulesDisabled(host, rules);
        await setSyncMeta(host, { disabled });
        return { rules, disabled };
    }
    const disabled = state.disabled || await migrateLegacyZapperRulesDisabled(host, state.rules.length === 0 ? localRules : null);
    await cacheZapperState(host, state.rules, disabled);
    return { rules: state.rules, disabled };
}

async function fetchRulesFromNative(host) {
    if (!host) return null;
    try {
        const response = await withTimeout(browser.runtime.sendMessage({
            action: 'wblock:zapper:getRules',
            hostname: host,
        }), NATIVE_MESSAGE_TIMEOUT_MS, 'Zapper fetch timed out.');
        return await reconcileNativeZapperState(host, response);
    } catch {
        try {
            const response = await sendNativeMessage({
                action: 'getZapperRules',
                hostname: host,
            });
            return await reconcileNativeZapperState(host, response);
        } catch {
            return null;
        }
    }
}

async function getAuthoritativeZapperState(host, preloadedNative = undefined) {
    if (!host) return { rules: [], disabled: false };
    const nativeState = preloadedNative !== undefined
        ? await reconcileNativeZapperState(host, preloadedNative).catch(() => null)
        : await fetchRulesFromNative(host);
    if (nativeState && Array.isArray(nativeState.rules)) {
        return nativeState;
    }
    const localRules = await loadZapperRules(host);
    const meta = await getSyncMeta(host);
    // Only a pending edit is pushed; the cached list may be older than native's.
    if (meta.pendingSync) {
        syncRulesToNative(host, localRules, pendingDeltaOf(meta)).catch(() => {});
    }
    return {
        rules: localRules,
        disabled: meta.disabled === true,
    };
}

async function getAuthoritativeZapperRules(host) {
    return (await getAuthoritativeZapperState(host)).rules;
}

function isIpadDevice() {
    return /iPad/i.test(navigator.userAgent) || (
        navigator.platform === 'MacIntel' && Number(navigator.maxTouchPoints) > 1
    );
}

// Unfolded foldable phones (regular-width inner display) present Safari
// extension popups as an iPad-style popover even though the UA stays iPhone.
function isIosPopoverHost() {
    if (isIpadDevice()) return true;
    const screenWidth = Number(window.screen && window.screen.width);
    const screenHeight = Number(window.screen && window.screen.height);
    return Number.isFinite(screenWidth) && Number.isFinite(screenHeight)
        && Math.min(screenWidth, screenHeight) >= 600;
}

function shouldFillIosPhoneSheet() {
    return CSS.supports('-webkit-touch-callout', 'none') && !isIosPopoverHost();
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

function setError(message, { scrollToTop = true } = {}) {
    const el = document.getElementById('error');
    if (!el) return;
    if (!message) {
        el.hidden = true;
        el.textContent = '';
        return;
    }
    el.hidden = false;
    el.textContent = message;
    // `#error` lives inside `.popup-sticky` above `.popup-body`, so scrolling
    // `.popup-body` is never needed on desktop or iPad popovers. Only scroll
    // the document on iPhone full-height sheets where the header scrolls away.
    if (scrollToTop && shouldFillIosPhoneSheet() && document.scrollingElement) {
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
    if (popupBody && popupBody.scrollTop !== bodyScrollTop) {
        popupBody.scrollTop = bodyScrollTop;
    }
    if (docScroller && docScroller.scrollTop !== docScrollTop) {
        docScroller.scrollTop = docScrollTop;
    }
}

function setStatus(text, kind = 'neutral') {
    const statusEl = document.getElementById('blocking-status');
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.classList.remove('is-active', 'is-disabled', 'is-neutral', 'is-error');
    if (kind === 'active') statusEl.classList.add('is-active');
    else if (kind === 'disabled') statusEl.classList.add('is-disabled');
    else if (kind === 'error') statusEl.classList.add('is-error');
    else statusEl.classList.add('is-neutral');
}

let filterUpdatePollPromise = null;
let filterUpdatePollToken = 0;

let filterUpdateDoneTimer = null;

// The button shows progress and success; the line under the actions only
// explains a failure.
function renderFilterUpdateStatus(snapshot) {
    const button = document.getElementById('update-filters');
    const statusEl = document.getElementById('filter-update-status');
    if (!button || !statusEl) return;

    const state = snapshot && typeof snapshot.state === 'string' ? snapshot.state : 'idle';
    const running = state === 'running';
    // The checkmark marks an update finishing while the popup is open, not
    // the result of one that finished earlier.
    const done = (state === 'succeeded' || state === 'no_change') && button.classList.contains('is-running');
    clearTimeout(filterUpdateDoneTimer);
    button.disabled = running;
    button.classList.toggle('is-running', running);
    button.classList.toggle('is-done', done);
    if (running) button.setAttribute('aria-busy', 'true');
    else button.removeAttribute('aria-busy');
    if (done) {
        filterUpdateDoneTimer = setTimeout(() => button.classList.remove('is-done'), 2000);
    }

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
    })().finally(() => {
        filterUpdatePollPromise = null;
    });
    return filterUpdatePollPromise;
}

async function refreshFilterUpdateStatus() {
    try {
        const snapshot = await getFilterUpdateStatus();
        renderFilterUpdateStatus(snapshot);
        if (snapshot.state === 'running') {
            await pollFilterUpdateStatus();
        }
    } catch (error) {
        console.warn('[wBlock] Filter update status unavailable:', error);
    }
}

async function startFilterUpdate() {
    const button = document.getElementById('update-filters');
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
        renderFilterUpdateStatus({
            state: 'failed',
            error: (error && error.message) || t('popup_error_filter_update', undefined, 'Filter update failed.'),
        });
    }
}

// Hands a wblockapp:// URL to the page's tab. Navigating the popup itself works on
// iPhone, but an iPad popover opens it as an empty new tab instead.
async function openWBlockApp(host) {
    const url = `wblockapp://${host}`;
    const tab = await getActiveTab();
    if (!hasTabId(tab)) {
        window.location.href = url;
        return;
    }
    await browser.tabs.update(tab.id, { url });
    window.close();
}

// macOS navigating a tab to a custom scheme shows a prompt, so the containing app
// is launched by the native handler there. iPadOS can also report 'mac', and the
// native handler declines on iOS, so any failure falls back to the wblockapp URL.
async function openAppFromHeader() {
    if (await isMacPlatform()) {
        const response = await sendNativeMessage({ action: 'openApp' }).catch(() => null);
        if (response && response.ok === true) {
            window.close();
            return;
        }
    }
    await openWBlockApp('open');
}

async function openSiteOverridesFromFooter(targetHost) {
    const cleanHost = typeof targetHost === 'string' ? targetHost.trim() : '';
    if (await isMacPlatform()) {
        const message = { action: 'openApp', destination: 'site-overrides' };
        if (cleanHost) message.host = cleanHost;
        const response = await sendNativeMessage(message).catch(() => null);
        if (response && response.ok === true) {
            window.close();
            return;
        }
    }
    const suffix = cleanHost ? `site-overrides?host=${encodeURIComponent(cleanHost)}` : 'site-overrides';
    await openWBlockApp(suffix);
}

function hasTabId(tab) {
    return Boolean(tab && tab.id !== undefined && tab.id !== null);
}

function hasUsableHttpUrl(tab) {
    if (!tab || typeof tab.url !== 'string' || tab.url.length === 0) return false;
    try {
        const url = new URL(tab.url);
        return (url.protocol === 'http:' || url.protocol === 'https:') && Boolean(url.hostname);
    } catch {
        return false;
    }
}

function parsePopupTabId() {
    try {
        const raw = new URLSearchParams((typeof window !== 'undefined' && window.location && window.location.search) || '').get('tabId');
        if (!raw || !/^\d+$/.test(raw)) return null;
        const parsed = Number(raw);
        return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
    } catch {
        return null;
    }
}

let boundTabId = parsePopupTabId();

// Prefer the tabId bound to this popup's action URL (#1113) so Safari's
// frontmost-window/profile desync cannot point the popup at another window's
// tab. Wider queries remain only for popups opened without a tabId or when the
// popup's own window reports no active tab (iPad popovers).
async function getActiveTab() {
    if (boundTabId !== null && browser.tabs && typeof browser.tabs.get === 'function') {
        try {
            const boundTab = await browser.tabs.get(boundTabId);
            if (hasTabId(boundTab)) return boundTab;
        } catch {
            boundTabId = null;
        }
    }
    const queries = [
        { active: true, currentWindow: true },
        { active: true, lastFocusedWindow: true },
        { active: true },
    ];
    for (const query of queries) {
        const tab = ((await browser.tabs.query(query)) || []).find(hasTabId);
        if (!tab) continue;
        if (hasUsableHttpUrl(tab)) return tab;
        try {
            return await browser.tabs.get(tab.id);
        } catch {
            return tab;
        }
    }
    return null;
}

async function getActiveTabWithRetry() {
    for (let attempt = 0; attempt < SUPPORT_PROBE_ATTEMPTS; attempt += 1) {
        const activeTab = await getActiveTab();
        if (hasUsableHttpUrl(activeTab)) {
            return activeTab;
        }
        if (attempt + 1 < SUPPORT_PROBE_ATTEMPTS) {
            await sleep(SUPPORT_PROBE_RETRY_DELAY_MS);
        }
    }

    return getActiveTab();
}

function getPageSupport(tab) {
    if (!tab || !tab.id || typeof tab.url !== 'string' || tab.url.length === 0) {
        return { supported: false, host: '' };
    }

    try {
        const url = new URL(tab.url);
        const supported = (url.protocol === 'http:' || url.protocol === 'https:') && Boolean(url.hostname);
        return {
            supported,
            host: supported ? url.hostname : '',
        };
    } catch {
        return { supported: false, host: '' };
    }
}

function isSuccessfulTabMessageResponse(response) {
    return Boolean(response && response.ok === true);
}

function isSupportedProbeResponse(response) {
    return Boolean(
        isSuccessfulTabMessageResponse(response) &&
        (response.protocol === 'http:' || response.protocol === 'https:') &&
        typeof response.host === 'string' &&
        response.host.length > 0
    );
}

function isZapperCommandResponse(response) {
    return Boolean(
        isSuccessfulTabMessageResponse(response) &&
        response.handledBy === 'zapper-content'
    );
}

async function sendTabMessageWithRetry(tabId, message, { attempts = SUPPORT_PROBE_ATTEMPTS, timeoutMs = null, validateResponse = isSuccessfulTabMessageResponse, frameId = TOP_FRAME_ID } = {}) {
    if (!tabId) throw new Error('Missing tab');
    let lastError = null;
    const maxAttempts = Math.max(1, attempts);

    for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
        try {
            const messageOptions = typeof frameId === 'number' ? { frameId } : undefined;
            const messagePromise = messageOptions
                ? browser.tabs.sendMessage(tabId, message, messageOptions)
                : browser.tabs.sendMessage(tabId, message);
            const response = timeoutMs === null
                ? await messagePromise
                : await withTimeout(messagePromise, timeoutMs, 'Tab message timed out.');

            if (!validateResponse || validateResponse(response)) {
                return response;
            }

            lastError = new Error('Unexpected tab message response.');
        } catch (error) {
            lastError = error;
        }

        if (attempt + 1 < maxAttempts) {
            await sleep(SUPPORT_PROBE_RETRY_DELAY_MS);
        }
    }

    throw lastError || new Error('Failed to deliver tab message.');
}

async function injectZapperContentScript(tabId) {
    if (!tabId || !browser.scripting || typeof browser.scripting.executeScript !== 'function') {
        return false;
    }
    try {
        await browser.scripting.executeScript({
            target: { tabId, frameIds: [TOP_FRAME_ID] },
            files: ['zapper-content.js', 'zapper-picker.js'],
        });
        return true;
    } catch (frameError) {
        try {
            await browser.scripting.executeScript({
                target: { tabId },
                files: ['zapper-content.js', 'zapper-picker.js'],
            });
            return true;
        } catch {
            console.warn('[wBlock] On-demand zapper injection failed:', frameError);
            return false;
        }
    }
}

async function activateZapperInTab(tabId) {
    // Popup only enables Activate after confirming the site and zapper are active
    // (including direct native fallback when Safari 17.5 leaves the background asleep, #1041).
    const message = { type: 'wblock:zapper:activate', verifiedSiteActive: true };
    const injectedUpfront = await injectZapperContentScript(tabId);
    try {
        return await sendTabMessageWithRetry(tabId, message, {
            validateResponse: isZapperCommandResponse,
        });
    } catch (initialError) {
        // When permission is granted on demand (e.g. a second Safari profile
        // or a tab opened before enabling wBlock), zapper-content.js may not
        // have been injected at page load.
        if (!injectedUpfront) {
            const injected = await injectZapperContentScript(tabId);
            if (injected) {
                try {
                    return await sendTabMessageWithRetry(tabId, message, {
                        validateResponse: isZapperCommandResponse,
                    });
                } catch {
                    return await sendTabMessageWithRetry(tabId, message, {
                        validateResponse: isZapperCommandResponse,
                        frameId: null,
                    });
                }
            }
        }
        try {
            return await sendTabMessageWithRetry(tabId, message, {
                validateResponse: isZapperCommandResponse,
                frameId: null,
            });
        } catch {
            throw initialError;
        }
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

// If Safari handed the popup a tab from a hidden window (such as a Private
// Browsing tab behind a regular/profile tab on iOS), check whether another
// active tab is actually visible on screen (#1113).
async function findVisibleActiveTab(excludeTabId) {
    let activeTabs = [];
    try {
        activeTabs = (await browser.tabs.query({ active: true })) || [];
    } catch {
        return null;
    }
    const candidates = activeTabs.filter((candidate) => (
        hasTabId(candidate) &&
        candidate.id !== excludeTabId &&
        (hasUsableHttpUrl(candidate) || typeof candidate.url !== 'string' || candidate.url.length === 0)
    ));
    if (candidates.length === 0) return null;

    const probed = await Promise.all(candidates.map(async (candidate) => ({
        tab: candidate,
        probe: await probeTabSupport(candidate.id, { attempts: 1, timeoutMs: 300 }),
    })));
    const visibleMatches = probed.filter(({ probe }) => probe && probe.visible === true);
    if (visibleMatches.length === 0) return null;
    const focusedMatch = visibleMatches.find(({ probe }) => probe.hasFocus === true);
    return (focusedMatch || visibleMatches[0]).tab;
}

function zapperStorageKey(host) {
    return `${ZAPPER_STORAGE_PREFIX}${host}`;
}

async function getZapperCount(host) {
    if (!host) return 0;
    const key = zapperStorageKey(host);
    const result = await browser.storage.local.get(key);
    return Array.isArray(result[key]) ? result[key].length : 0;
}

function renderZapperCount(host, count) {
    const countEl = document.getElementById('zapper-count');
    const clearBtn = document.getElementById('zapper-clear');
    if (countEl) countEl.textContent = host ? String(count) : '—';
    if (clearBtn) clearBtn.disabled = count === 0;
}

async function updateZapperCount(host) {
    const count = await getZapperCount(host);
    renderZapperCount(host, count);
    return count;
}

async function loadZapperRules(host) {
    if (!host) return [];
    try {
        const key = zapperStorageKey(host);
        const result = await browser.storage.local.get(key);
        const rules = Array.isArray(result[key]) ? result[key] : [];
        return rules
            .filter((r) => typeof r === 'string')
            .map((r) => r.trim())
            .filter(Boolean);
    } catch (error) {
        console.warn('[wBlock] Failed to load zapper rules:', error);
        return [];
    }
}

// `edit` lists the selectors this change added and removed; only that delta is
// sent, so a stale popup list cannot erase rules saved elsewhere.
async function saveZapperRules(host, rules, edit) {
    if (!host) return;
    const normalized = normalizeRules(rules);
    const meta = await getSyncMeta(host);
    const legacyPending = meta.pendingSync && meta.pendingAdded === null;
    const pending = legacyPending ? null : mergeDelta(pendingDeltaOf(meta) || { added: [], removed: [] }, edit);
    await browser.storage.local.set({ [zapperStorageKey(host)]: normalized });
    await setSyncMeta(host, {
        pendingSync: true,
        pendingAdded: pending ? pending.added : null,
        pendingRemoved: pending ? pending.removed : [],
        lastLocalEditAt: Date.now(),
    });
    await syncRulesToNative(host, normalized, pending);
}

async function notifyZapperRulesChanged(tabId) {
    if (!tabId) return;
    try {
        await browser.tabs.sendMessage(tabId, { type: 'wblock:zapper:reloadRules' }, { frameId: TOP_FRAME_ID });
    } catch {
        // Content script may not be reachable on certain pages; ignore.
    }
}

let zapperRulesExpanded = false;
let userscriptsExpanded = false;
let filterListsExpanded = false;
let filterListsViewMode = 'categories';
let currentSiteFilterLists = { categories: [], lists: [] };
let lastCosmeticState = { enabled: null, globalEnabled: true, overrideState: 'none' };
let lastNoAutoplayState = { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: 'none' };
let currentZapperRules = [];
let currentPageUserScripts = [];
let host = '';
let tab = null;
let siteToggleGeneration = 0;
let siteToggleInFlight = false;

function disclosureDurationMs(panel) {
    try {
        const raw = getComputedStyle(panel).transitionDuration || '0s';
        const seconds = parseFloat(raw.split(',')[0]);
        return Number.isFinite(seconds) && seconds > 0 ? Math.round(seconds * 1000) : 0;
    } catch {
        return 0;
    }
}

function setDisclosureInert(panel, inert) {
    if ('inert' in panel) {
        panel.inert = inert;
        if (!inert) panel.removeAttribute('aria-hidden');
        return;
    }
    if (inert) {
        panel.setAttribute('aria-hidden', 'true');
    } else {
        panel.removeAttribute('aria-hidden');
    }
}

function setDisclosureOpen(panel, open, toggle) {
    if (!panel) return;

    const alreadyOpen = !panel.hidden && panel.classList.contains('is-open');
    const alreadyClosed = panel.hidden && !panel.classList.contains('is-open');
    if (open && alreadyOpen) return;
    if (!open && alreadyClosed) return;

    const token = (Number(panel.dataset.disclosureToken) || 0) + 1;
    panel.dataset.disclosureToken = String(token);

    if (panel._disclosureOnEnd) {
        panel.removeEventListener('transitionend', panel._disclosureOnEnd);
        panel._disclosureOnEnd = null;
    }
    if (panel._disclosureTimer) {
        clearTimeout(panel._disclosureTimer);
        panel._disclosureTimer = 0;
    }

    if (open) {
        setDisclosureInert(panel, false);
        panel.hidden = false;
        if (disclosureDurationMs(panel) === 0) {
            panel.classList.add('is-open');
            return;
        }
        panel.classList.remove('is-open');
        requestAnimationFrame(() => {
            if (Number(panel.dataset.disclosureToken) !== token) return;
            requestAnimationFrame(() => {
                if (Number(panel.dataset.disclosureToken) !== token) return;
                panel.classList.add('is-open');
            });
        });
        return;
    }

    setDisclosureInert(panel, true);
    if (toggle && panel.contains(document.activeElement)) {
        toggle.focus();
    }

    const hide = () => {
        if (Number(panel.dataset.disclosureToken) !== token) return;
        if (panel._disclosureOnEnd) {
            panel.removeEventListener('transitionend', panel._disclosureOnEnd);
            panel._disclosureOnEnd = null;
        }
        if (panel._disclosureTimer) {
            clearTimeout(panel._disclosureTimer);
            panel._disclosureTimer = 0;
        }
        panel.hidden = true;
        panel.classList.remove('is-open');
    };

    const durationMs = disclosureDurationMs(panel);
    if (durationMs === 0) {
        hide();
        return;
    }

    panel.classList.remove('is-open');
    panel._disclosureOnEnd = (event) => {
        if (event.target !== panel) return;
        hide();
    };
    panel.addEventListener('transitionend', panel._disclosureOnEnd);
    panel._disclosureTimer = setTimeout(hide, durationMs + 50);
}

function setRulesExpanded(expanded) {
    zapperRulesExpanded = expanded;
    const toggle = document.getElementById('zapper-rules-toggle');
    if (toggle) toggle.setAttribute('aria-expanded', expanded ? 'true' : 'false');
    setDisclosureOpen(document.getElementById('zapper-rules-panel'), expanded, toggle);
}

function setUserscriptsExpanded(expanded) {
    userscriptsExpanded = expanded;
    const toggle = document.getElementById('userscripts-toggle');
    const list = document.getElementById('userscripts-list');
    const empty = document.getElementById('userscripts-empty');
    const hasScripts = currentPageUserScripts.length > 0;
    if (toggle) toggle.setAttribute('aria-expanded', expanded ? 'true' : 'false');
    if (list) list.hidden = !hasScripts;
    if (empty) empty.hidden = hasScripts;
    setDisclosureOpen(document.getElementById('userscripts-panel'), expanded, toggle);
}

function setFilterListsExpanded(expanded) {
    filterListsExpanded = expanded;
    const toggle = document.getElementById('filter-lists-toggle');
    const list = document.getElementById('filter-lists-list');
    const empty = document.getElementById('filter-lists-empty');
    const hasItems = currentSiteFilterLists.categories.length > 0;
    if (toggle) toggle.setAttribute('aria-expanded', expanded ? 'true' : 'false');
    if (list) list.hidden = !hasItems;
    if (empty) empty.hidden = hasItems;
    setDisclosureOpen(document.getElementById('filter-lists-panel'), expanded, toggle);
}

function renderSiteFilterLists(data, locked) {
    const safe = data && typeof data === 'object' ? data : { categories: [], lists: [] };
    currentSiteFilterLists = {
        categories: Array.isArray(safe.categories) ? safe.categories : [],
        lists: Array.isArray(safe.lists) ? safe.lists : [],
    };
    const countEl = document.getElementById('filter-lists-count');
    const modeLabel = document.getElementById('filter-lists-mode-label');
    const modeBtn = document.getElementById('filter-lists-mode');
    const listEl = document.getElementById('filter-lists-list');
    const emptyEl = document.getElementById('filter-lists-empty');

    const totalCats = currentSiteFilterLists.categories.length;
    const enabledCats = currentSiteFilterLists.categories.filter((c) => c.enabled).length;
    if (countEl) {
        countEl.textContent = totalCats > 0 ? `${enabledCats}/${totalCats}` : '';
    }
    if (modeLabel) {
        modeLabel.textContent = filterListsViewMode === 'lists'
            ? t('popup_filter_lists_heading', undefined, 'Filter Lists')
            : t('popup_filter_categories_heading', undefined, 'Categories');
    }
    if (modeBtn) {
        modeBtn.textContent = filterListsViewMode === 'lists'
            ? t('popup_show_categories', undefined, 'Show Categories')
            : t('popup_show_lists', undefined, 'Show Lists');
    }
    if (!listEl) return;

    if (totalCats === 0) {
        listEl.dataset.viewMode = '';
        replaceChildrenPreservingScroll(listEl, []);
        listEl.hidden = true;
        if (emptyEl) emptyEl.hidden = false;
        return;
    }

    const expectedEntries = [];
    if (filterListsViewMode === 'categories') {
        for (const cat of currentSiteFilterLists.categories) {
            const sub = cat.overridden
                ? `${cat.enabledCount}/${cat.totalCount} active`
                : `${cat.totalCount} ${cat.totalCount === 1 ? 'list' : 'lists'}`;
            expectedEntries.push({
                kind: 'row',
                key: `cat:${cat.id}`,
                title: cat.name,
                subtitle: sub,
                checked: Boolean(cat.enabled),
                dataAttr: 'data-category-id',
                dataVal: cat.id,
                disabled: Boolean(locked),
            });
        }
    } else {
        let lastCat = '';
        for (const item of currentSiteFilterLists.lists) {
            if (item.categoryName !== lastCat) {
                lastCat = item.categoryName;
                expectedEntries.push({
                    kind: 'heading',
                    key: `head:${item.categoryName}`,
                    title: item.categoryName,
                });
            }
            const sub = item.overridden
                ? (item.enabled ? t('popup_override_on_site', undefined, 'On for this site only') : t('popup_override_off_site', undefined, 'Off on this site'))
                : '';
            expectedEntries.push({
                kind: 'row',
                key: `list:${item.id}`,
                title: item.name,
                subtitle: sub,
                checked: Boolean(item.enabled),
                dataAttr: 'data-filter-id',
                dataVal: item.id,
                disabled: Boolean(locked),
            });
        }
    }

    // Patch existing rows in place when structure is unchanged so switch
    // animations, keyboard focus, and scroll position stay intact.
    const existingChildren = Array.from(listEl.children || []);
    const canPatchInPlace = listEl.dataset.viewMode === filterListsViewMode
        && existingChildren.length === expectedEntries.length
        && expectedEntries.every((entry, idx) => existingChildren[idx].dataset.scopeKey === entry.key);

    if (canPatchInPlace) {
        for (let idx = 0; idx < expectedEntries.length; idx += 1) {
            const entry = expectedEntries[idx];
            if (entry.kind !== 'row') continue;
            const row = existingChildren[idx];
            const textWrap = row.children && row.children[0];
            if (textWrap && textWrap.children) {
                const nameEl = textWrap.children[0];
                if (nameEl) nameEl.textContent = entry.title;
                let subEl = textWrap.children[1] || null;
                if (entry.subtitle) {
                    if (!subEl) {
                        subEl = document.createElement('div');
                        subEl.className = 'override-caption';
                        textWrap.appendChild(subEl);
                    }
                    subEl.textContent = entry.subtitle;
                    subEl.hidden = false;
                } else if (subEl) {
                    subEl.textContent = '';
                    subEl.hidden = true;
                }
            }
            const sw = row.children && row.children[1];
            const input = sw && sw.children && sw.children[0];
            if (input) {
                input.checked = entry.checked;
                input.disabled = entry.disabled;
            }
        }
        listEl.hidden = false;
        if (emptyEl) emptyEl.hidden = true;
        return;
    }

    const buildSwitchRow = ({ key, title, subtitle, checked, dataAttr, dataVal, disabled }) => {
        const row = document.createElement('div');
        row.className = 'userscript-row';
        row.dataset.scopeKey = key;

        const textWrap = document.createElement('div');
        textWrap.className = 'userscript-text';
        const nameEl = document.createElement('div');
        nameEl.className = 'userscript-name';
        nameEl.textContent = title;
        textWrap.appendChild(nameEl);
        if (subtitle) {
            const subEl = document.createElement('div');
            subEl.className = 'override-caption';
            subEl.textContent = subtitle;
            textWrap.appendChild(subEl);
        }

        const sw = document.createElement('label');
        sw.className = 'switch';
        const input = document.createElement('input');
        input.type = 'checkbox';
        input.className = 'filter-scope-toggle';
        input.checked = Boolean(checked);
        input.disabled = Boolean(disabled);
        input.setAttribute(dataAttr, dataVal);
        input.setAttribute('aria-label', title);
        const slider = document.createElement('span');
        slider.className = 'slider';
        slider.setAttribute('aria-hidden', 'true');
        sw.appendChild(input);
        sw.appendChild(slider);

        row.appendChild(textWrap);
        row.appendChild(sw);
        return row;
    };

    const nextNodes = [];
    for (const entry of expectedEntries) {
        if (entry.kind === 'heading') {
            const head = document.createElement('div');
            head.className = 'filter-cat-heading';
            head.dataset.scopeKey = entry.key;
            head.textContent = entry.title;
            nextNodes.push(head);
        } else {
            nextNodes.push(buildSwitchRow(entry));
        }
    }

    listEl.dataset.viewMode = filterListsViewMode;
    replaceChildrenPreservingScroll(listEl, nextNodes);
    listEl.hidden = false;
    if (emptyEl) emptyEl.hidden = true;
}

function renderZapperRules(rules) {
    const container = document.getElementById('zapper-rules');
    if (!container) return;

    if (!rules.length) {
        const empty = document.createElement('div');
        empty.className = 'rule-empty';
        empty.textContent = t('popup_rules_empty', undefined, 'No rules');
        replaceChildrenPreservingScroll(container, [empty]);
        return;
    }

    const nextNodes = [];
    for (let index = 0; index < rules.length; index += 1) {
        const rule = rules[index];
        const row = document.createElement('div');
        row.className = 'rule-row';

        const text = document.createElement('div');
        text.className = 'rule-text';
        text.textContent = rule;

        const del = document.createElement('button');
        del.type = 'button';
        del.className = 'rule-delete';
        del.setAttribute('data-index', String(index));
        del.setAttribute('aria-label', t('popup_rule_delete_aria', undefined, 'Delete rule'));
        del.innerHTML = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" aria-hidden="true"><path d="M4.5 4.5 11.5 11.5M11.5 4.5 4.5 11.5"/></svg>';

        row.appendChild(text);
        row.appendChild(del);
        nextNodes.push(row);
    }
    replaceChildrenPreservingScroll(container, nextNodes);
}

function normalizeBlockingPausedState(response) {
    if (!response || typeof response.paused !== 'boolean' ||
        typeof response.filtersPaused !== 'boolean' ||
        typeof response.userScriptsPaused !== 'boolean' ||
        typeof response.elementZapperPaused !== 'boolean' ||
        typeof response.resumeAvailable !== 'boolean') {
        return null;
    }
    return response;
}

async function getBlockingPausedState() {
    try {
        const response = await sendNativeMessage({
            action: 'getBlockingPausedState',
        });
        const normalized = normalizeBlockingPausedState(response);
        if (!normalized) {
            throw new Error('Invalid pause state response');
        }
        return normalized;
    } catch (error) {
        console.error('[wBlock] Failed to get pause state:', error);
        return { error: String((error && error.message) || error) };
    }
}

async function getResumeRequestStatus() {
    try {
        const response = await sendNativeMessage({
            action: 'getResumeRequestStatus',
        });
        if (!response || response.ok !== true || typeof response.status !== 'string') {
            return null;
        }
        return response;
    } catch (error) {
        console.warn('[wBlock] Resume status unavailable:', error);
        return null;
    }
}

async function resumeBlocking() {
    let response;
    try {
        response = await sendNativeMessage({
            action: 'resumeBlocking',
        }, 10000);
    } catch (error) {
        console.warn('[wBlock] Containing app did not answer resume request:', error);
        return { status: 'unavailable' };
    }
    if (!response || response.ok !== true) {
        throw new Error((response && response.error) || 'Resume request failed');
    }
    if (response.status === 'succeeded' && response.paused === false) {
        return { status: 'succeeded' };
    }
    // A wake failure only means the app was not launched by this request. Keep polling
    // briefly because a resident containing app can still consume the Darwin request.
    if (typeof response.status !== 'string') {
        return { status: 'unavailable' };
    }

    for (let attempt = 0; attempt < 20; attempt += 1) {
        await sleep(300);
        const status = await getResumeRequestStatus();
        if (!status) continue;
        if (status.status === 'succeeded' && status.paused === false) {
            return { status: 'succeeded' };
        }
        if (status.status === 'failed') {
            throw new Error(status.error || 'Resume request failed');
        }
    }
    // A pending request means the extension bridge is alive, but the containing app
    // may be terminated. Do not claim Active; leave the paused UI authoritative.
    return { status: 'unavailable' };
}

// Content Filtering (#835) reads and writes
// the filter-only list, so userscripts and the zapper keep their own
// switches. A site on the master whitelist reports disabled too, since
// filtering is off there as well, and the switch stays locked for it.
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

// `disabled` and `allDisabled` are null when the state could not be read.
async function getSiteDisabledState(host) {
    if (!host) return { disabled: false, whitelisted: false, allDisabled: null };
    try {
        const response = await sendNativeMessage({
            action: 'getSiteFilterDisabledState',
            host,
        });
        return normalizeSiteDisabledState(response);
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

async function setSiteDisabledState(host, disabled, allComponents = false) {
    if (!host) return;
    const response = await sendNativeMessage({
        action: allComponents ? 'setAllSiteComponentsDisabled' : 'setSiteFilterDisabledState',
        host,
        disabled: Boolean(disabled),
    }, 10000);
    if (!response || response.error || (allComponents && response.ok !== true)) {
        throw new Error(response?.error || 'Invalid site state response');
    }
    return response;
}

async function setUserScriptsSiteDisabled(host, disabled) {
    if (!host) return { ok: false, disabled: false };
    const response = await sendNativeMessage({
        action: 'setUserScriptsSiteDisabled',
        host,
        disabled: Boolean(disabled),
    }, 5000);
    if (!response || response.ok !== true || typeof response.disabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid userscripts site state response');
    }
    try {
        await browser.runtime.sendMessage({ action: 'wblock:clearCache' });
    } catch (error) {
        console.warn('[wBlock] Failed to clear cache after userscripts site change:', error);
    }
    return response;
}

async function setSiteZapperDisabled(host, disabled) {
    if (!host) return { ok: false, disabled: false };
    const response = await sendNativeMessage({
        action: 'setSiteZapperDisabled',
        hostname: host,
        disabled: Boolean(disabled),
    }, 10000);
    if (!response || response.ok !== true || typeof response.disabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid Zapper state response');
    }
    const nextDisabled = response.disabled;
    await setSyncMeta(host, { disabled: nextDisabled });
    return response;
}

function normalizeSiteFilterLists(response) {
    if (!response || response.ok !== true) return { categories: [], lists: [] };
    return {
        categories: Array.isArray(response.categories) ? response.categories : [],
        lists: Array.isArray(response.lists) ? response.lists : [],
    };
}

async function getSiteFilterLists(targetHost) {
    if (!targetHost) return { categories: [], lists: [] };
    try {
        const response = await sendNativeMessage({
            action: 'getSiteFilterLists',
            host: targetHost,
        });
        return normalizeSiteFilterLists(response);
    } catch (error) {
        console.warn('[wBlock] Failed to get site filter lists:', error);
        return { categories: [], lists: [] };
    }
}

async function setSiteFilterCategoryState(targetHost, category, enabled) {
    const response = await sendNativeMessage({
        action: 'setSiteFilterCategoryState',
        host: targetHost,
        category,
        enabled: Boolean(enabled),
    }, 10000);
    if (!response || response.ok !== true) {
        throw new Error((response && response.error) || 'Failed to update filter category');
    }
    return response;
}

async function setSiteFilterListState(targetHost, filterId, enabled) {
    const response = await sendNativeMessage({
        action: 'setSiteFilterListState',
        host: targetHost,
        filterId,
        enabled: Boolean(enabled),
    }, 10000);
    if (!response || response.ok !== true) {
        throw new Error((response && response.error) || 'Failed to update filter list');
    }
    return response;
}

function normalizeSiteCosmeticFilteringState(response) {
    if (!response || typeof response.enabled !== 'boolean') {
        return { enabled: null, globalEnabled: true, overrideState: 'none' };
    }
    return {
        enabled: response.enabled,
        globalEnabled: response.globalEnabled !== false,
        overrideState: typeof response.overrideState === 'string' ? response.overrideState : 'none',
    };
}

async function getSiteCosmeticFilteringState(host) {
    if (!host) return { enabled: false, globalEnabled: true, overrideState: 'none' };
    try {
        const response = await sendNativeMessage({
            action: 'getSiteCosmeticFilteringState',
            host,
        });
        return normalizeSiteCosmeticFilteringState(response);
    } catch (error) {
        console.error('[wBlock] Failed to get cosmetic filtering state:', error);
        return { enabled: null, globalEnabled: true, overrideState: 'none' };
    }
}

async function setSiteCosmeticFilteringState(host, enabled, options = {}) {
    if (!host) return;
    const message = {
        action: 'setSiteCosmeticFilteringState',
        host,
        enabled: Boolean(enabled),
    };
    if (options.reset === true) message.reset = true;
    const response = await sendNativeMessage(message, 10000);
    if (!response || response.ok !== true || typeof response.enabled !== 'boolean') {
        throw new Error((response && response.error) || 'Invalid cosmetic filtering state response');
    }
    return response;
}

function sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
}

async function reloadActiveTab(tabId) {
    if (!tabId) return;
    try {
        await browser.tabs.reload(tabId, { bypassCache: true });
    } catch (error) {
        try {
            await browser.tabs.reload(tabId);
        } catch (fallbackError) {
            console.warn('[wBlock] Failed to reload tab:', fallbackError);
        }
    }
}

async function isMacPlatform() {
    try {
        const info = await browser.runtime.getPlatformInfo();
        return typeof info?.os === 'string' && info.os === 'mac';
    } catch (error) {
        console.warn('[wBlock] Failed to get platform info:', error);
        return false;
    }
}
function getClosestTarget(event, selector) {
    if (!event || !event.target || !event.target.closest) return null;
    return event.target.closest(selector);
}

function renderUserscriptCommands(commands) {
    const container = document.getElementById('userscript-commands');
    if (!container) return;

    if (!Array.isArray(commands) || commands.length === 0) {
        replaceChildrenPreservingScroll(container, []);
        container.hidden = true;
        return;
    }

    const list = document.createElement('div');
    list.className = 'command-list';

    for (const command of commands) {
        if (!command || typeof command.caption !== 'string' || !command.caption.trim()) continue;

        const button = document.createElement('button');
        button.type = 'button';
        button.className = 'btn command-btn';
        button.setAttribute('data-bridge-id', command.bridgeId);
        button.setAttribute('data-command-id', command.commandId);
        button.setAttribute('data-frame-id', String(typeof command.frameId === 'number' ? command.frameId : 0));

        const label = document.createElement('span');
        label.className = 'command-label';
        label.textContent = command.caption;
        button.appendChild(label);

        const metaParts = [];
        if (typeof command.scriptName === 'string' && command.scriptName.trim()) metaParts.push(command.scriptName.trim());
        if (typeof command.frameId === 'number' && command.frameId !== 0) metaParts.push(`#${command.frameId}`);
        if (typeof command.title === 'string' && command.title.trim()) metaParts.push(command.title.trim());
        if (metaParts.length > 0) {
            const meta = document.createElement('span');
            meta.className = 'command-meta';
            meta.textContent = metaParts.join(', ');
            button.appendChild(meta);
        }

        list.appendChild(button);
    }

    if (list.childElementCount === 0) {
        replaceChildrenPreservingScroll(container, []);
        container.hidden = true;
        return;
    }

    replaceChildrenPreservingScroll(container, [list]);
    container.hidden = false;
}

async function fetchUserscriptCommands(tabId) {
    if (!tabId) return [];
    try {
        const response = await browser.runtime.sendMessage({
            action: 'wblock:menu:getCommands',
            tabId,
        });
        if (!response || !Array.isArray(response.commands)) {
            return [];
        }
        return response.commands.filter((command) => (
            command
            && typeof command.bridgeId === 'string'
            && typeof command.commandId === 'string'
            && typeof command.caption === 'string'
            && command.caption.trim().length > 0
        ));
    } catch (error) {
        console.warn('[wBlock] Failed to fetch userscript commands:', error);
        return [];
    }
}

let userScriptsSiteDisabled = false;

function normalizePageUserScripts(response) {
    if (!response || !Array.isArray(response.userScripts)) {
        return { scripts: [], siteDisabled: false };
    }
    return {
        siteDisabled: response.siteDisabled === true,
        scripts: response.userScripts.filter((script) => (
            script
            && typeof script.id === 'string'
            && typeof script.name === 'string'
            && script.name.trim().length > 0
        )),
    };
}

async function fetchPageUserScripts(url) {
    const none = { scripts: [], siteDisabled: false };
    if (!url) return none;
    try {
        const response = await sendNativeMessage({
            action: 'getPageUserScripts',
            url,
        });
        return normalizePageUserScripts(response);
    } catch (error) {
        console.warn('[wBlock] Failed to fetch page userscripts:', error);
        return none;
    }
}

async function setUserscriptSiteDisabled(scriptId, disabled) {
    if (!scriptId || !host) {
        return { ok: false, error: 'Invalid userscript site setting request' };
    }
    try {
        const response = await sendNativeMessage({
            action: 'setUserScriptSiteDisabledState',
            scriptId,
            host,
            disabled: Boolean(disabled),
        }, 5000);
        return response || { ok: false, error: 'Userscript setting returned no response' };
    } catch (error) {
        return { ok: false, error: error && error.message ? error.message : String(error) };
    }
}

function renderPageUserScripts(scripts, controlsDisabled = false) {
    const section = document.getElementById('userscripts-section');
    const list = document.getElementById('userscripts-list');
    const empty = document.getElementById('userscripts-empty');
    const count = document.getElementById('userscripts-count');
    if (!section || !list) return;

    const normalizedScripts = Array.isArray(scripts) ? scripts : [];
    currentPageUserScripts = normalizedScripts;
    if (count) count.textContent = String(normalizedScripts.filter((script) => script && script.running !== false).length);

    if (normalizedScripts.length === 0) {
        replaceChildrenPreservingScroll(list, []);
        section.hidden = true;
        setUserscriptsExpanded(false);
        return;
    }

    section.hidden = false;
    if (empty) empty.hidden = true;
    const siteToggle = document.getElementById('userscripts-site-toggle');
    if (siteToggle) {
        siteToggle.checked = !userScriptsSiteDisabled;
        siteToggle.disabled = controlsDisabled;
    }

    const nextNodes = [];
    for (const script of normalizedScripts) {
        const idSuffix = String(script.id).replace(/[^A-Za-z0-9_-]/g, '_');
        const toggleId = `userscript-toggle-${idSuffix}`;
        const nameId = `userscript-name-${idSuffix}`;

        const row = document.createElement('div');
        row.className = 'userscript-row';

        const text = document.createElement('span');
        text.className = 'userscript-text';

        const name = document.createElement('span');
        name.className = 'userscript-name';
        name.id = nameId;
        name.textContent = script.name;
        text.appendChild(name);

        const control = document.createElement('label');
        control.className = 'switch';
        control.htmlFor = toggleId;

        const input = document.createElement('input');
        input.type = 'checkbox';
        input.id = toggleId;
        input.className = 'userscript-toggle';
        input.setAttribute('data-script-id', script.id);
        input.setAttribute('aria-labelledby', nameId);
        input.setAttribute('aria-label', script.name);
        input.checked = !script.disabledForSite;
        // The site switch already stops every script; the per-script rows
        // show their own state but cannot be flipped until it is back on.
        input.disabled = controlsDisabled || userScriptsSiteDisabled;

        const slider = document.createElement('span');
        slider.className = 'slider';
        slider.setAttribute('aria-hidden', 'true');

        control.appendChild(input);
        control.appendChild(slider);
        row.appendChild(text);
        row.appendChild(control);
        nextNodes.push(row);
    }

    replaceChildrenPreservingScroll(list, nextNodes);
    setUserscriptsExpanded(userscriptsExpanded);
}

async function invokeUserscriptCommand(tabId, frameId, bridgeId, commandId) {
    if (!tabId || !bridgeId || !commandId) {
        return { ok: false, error: 'Invalid menu command request' };
    }
    try {
        const response = await browser.runtime.sendMessage({
            action: 'wblock:menu:invokeCommand',
            tabId,
            frameId,
            bridgeId,
            commandId,
        });
        return response || { ok: false, error: 'Menu command invocation returned no response' };
    } catch (error) {
        return { ok: false, error: error && error.message ? error.message : String(error) };
    }
}


function noAutoplayAllowKey(siteHost) {
    return `${NO_AUTOPLAY_ALLOW_PREFIX}${siteHost}`;
}

function isNativeNoAutoplayState(response) {
    return Boolean(
        response
        && typeof response.enabled === 'boolean'
        && typeof response.siteAllowed === 'boolean'
        && typeof response.globalEnabled === 'boolean'
    );
}

async function readNoAutoplayLocalCache(siteHost) {
    const keys = [NO_AUTOPLAY_ENABLED_KEY];
    if (siteHost) keys.push(noAutoplayAllowKey(siteHost));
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
            if (siteAllowed === true) {
                await browser.storage.local.set({ [allowKey]: true });
            } else {
                await browser.storage.local.remove(allowKey);
            }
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
        const message = { action: 'getNoAutoplayState' };
        if (siteHost) message.host = siteHost;
        const response = await sendNativeMessage(message);
        return normalizeNativeNoAutoplayState(response);
    } catch (error) {
        console.warn('[wBlock] Failed to read native No Autoplay state:', error);
        return null;
    }
}

async function hasMigratedNoAutoplayToNative() {
    try {
        const result = await browser.storage.local.get(NO_AUTOPLAY_NATIVE_MIGRATED_KEY);
        return result[NO_AUTOPLAY_NATIVE_MIGRATED_KEY] === true;
    } catch {
        return false;
    }
}

async function markNoAutoplayNativeMigrated() {
    try {
        await browser.storage.local.set({ [NO_AUTOPLAY_NATIVE_MIGRATED_KEY]: true });
    } catch (error) {
        console.warn('[wBlock] Failed to persist No Autoplay native migration flag:', error);
    }
}

function normalizedLegacyNoAutoplayAllowHost(rawHost) {
    let host = String(rawHost || '').trim().toLowerCase();
    if (!host) return null;
    const schemeIndex = host.indexOf('://');
    if (schemeIndex !== -1) host = host.slice(schemeIndex + 3);
    const separatorIndex = host.search(/[/?#]/);
    if (separatorIndex !== -1) host = host.slice(0, separatorIndex);
    const credentialsIndex = host.lastIndexOf('@');
    if (credentialsIndex !== -1) host = host.slice(credentialsIndex + 1);
    const portIndex = host.indexOf(':');
    if (portIndex !== -1) host = host.slice(0, portIndex);
    return /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$/.test(host) ? host : null;
}

async function collectLegacyNoAutoplayAllowHosts(siteHost, localSiteAllowed) {
    const hosts = new Set();
    const addHost = (candidate) => {
        const host = normalizedLegacyNoAutoplayAllowHost(candidate);
        if (host) hosts.add(host);
    };
    if (localSiteAllowed === true) addHost(siteHost);
    let all;
    try {
        all = await browser.storage.local.get(null);
    } catch (error) {
        console.warn('[wBlock] Failed to enumerate legacy No Autoplay allows:', error);
        throw error;
    }
    for (const [key, value] of Object.entries(all || {})) {
        if (!key.startsWith(NO_AUTOPLAY_ALLOW_PREFIX) || value !== true) continue;
        addHost(key.slice(NO_AUTOPLAY_ALLOW_PREFIX.length));
    }
    return [...hosts];
}

async function migrateLegacyNoAutoplayToNative(local, siteHost) {
    if (await hasMigratedNoAutoplayToNative()) {
        return { ok: true, wrote: false };
    }
    let wrote = false;
    try {
        const hosts = await collectLegacyNoAutoplayAllowHosts(siteHost, local.siteAllowed);
        for (const host of hosts) {
            const siteResponse = await sendNativeMessage({
                action: 'setNoAutoplaySiteAllowed',
                host,
                allowed: true,
            });
            if (siteResponse && siteResponse.error === 'Invalid host') {
                continue;
            }
            if (!siteResponse || siteResponse.ok !== true
                || typeof siteResponse.enabled !== 'boolean'
                || typeof siteResponse.siteAllowed !== 'boolean') {
                return { ok: false, wrote };
            }
            wrote = true;
        }
        if (local.enabled === true) {
            const enabledResponse = await sendNativeMessage({
                action: 'setNoAutoplayEnabled',
                enabled: true,
            });
            if (!enabledResponse || enabledResponse.ok !== true || typeof enabledResponse.enabled !== 'boolean') {
                return { ok: false, wrote };
            }
            wrote = true;
        }
        await markNoAutoplayNativeMigrated();
        return { ok: true, wrote };
    } catch (error) {
        console.warn('[wBlock] Failed to migrate No Autoplay state to native:', error);
        return { ok: false, wrote };
    }
}

async function getNoAutoplayState(siteHost, preloadedNative = undefined) {
    const local = await readNoAutoplayLocalCache(siteHost);
    const localForMigrate = local ?? { enabled: false, siteAllowed: false };
    let native = preloadedNative !== undefined
        ? normalizeNativeNoAutoplayState(preloadedNative)
        : await fetchNativeNoAutoplayState(siteHost);
    if (!native) {
        return local ?? { enabled: false, siteAllowed: false };
    }

    const migration = await migrateLegacyNoAutoplayToNative(localForMigrate, siteHost);
    if (!migration.ok) {
        if (local !== null) {
            return local;
        }
        return native;
    }

    if (migration.wrote) {
        native = await fetchNativeNoAutoplayState(siteHost) || native;
    }
    await mirrorNoAutoplayLocalCache(native.globalEnabled, siteHost, native.siteAllowed);
    return native;
}

async function setNoAutoplayEnabled(enabled) {
    const nextEnabled = enabled === true;
    const response = await sendNativeMessage({
        action: 'setNoAutoplayEnabled',
        enabled: nextEnabled,
    });
    if (!response || response.ok !== true || typeof response.enabled !== 'boolean') {
        throw new Error('Native No Autoplay enabled write did not persist');
    }
    await mirrorNoAutoplayLocalCache(response.enabled, null, false);
}

async function setNoAutoplaySiteAllowed(siteHost, allowed, options = {}) {
    if (!siteHost) return;
    const nextAllowed = allowed === true;
    const message = {
        action: 'setNoAutoplaySiteAllowed',
        host: siteHost,
        allowed: nextAllowed,
    };
    if (options.reset === true) message.reset = true;
    const response = await sendNativeMessage(message);
    if (response?.ok !== true || !isNativeNoAutoplayState(response)) {
        throw new Error('Native No Autoplay site allow write did not persist');
    }
    await mirrorNoAutoplayLocalCache(response.globalEnabled, siteHost, response.siteAllowed);
    return response;
}

function renderOverrideMeta(metaEl, textEl, resetEl, overrideState, globalOn, locked) {
    if (!metaEl || !textEl) return;
    textEl.classList.remove('is-included');
    if (overrideState === 'included') {
        textEl.textContent = t('popup_override_on_site', undefined, 'On for this site only');
        textEl.classList.add('is-included');
        metaEl.hidden = false;
        if (resetEl) { resetEl.hidden = false; resetEl.disabled = Boolean(locked); }
    } else if (overrideState === 'excluded') {
        textEl.textContent = t('popup_override_off_site', undefined, 'Off on this site');
        metaEl.hidden = false;
        if (resetEl) { resetEl.hidden = false; resetEl.disabled = Boolean(locked); }
    } else if (overrideState === 'dormant') {
        textEl.textContent = t('popup_override_saved', undefined, 'Site choice saved');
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

// The global switch reads as Autoplay (on by default); `state.enabled` is
// still the native No Autoplay flag. The site switch is the effective
// per-site answer and is available whatever the global setting (#835).
function updateNoAutoplayControls(state, options = {}) {
    lastNoAutoplayState = state || { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: 'none' };
    const siteRow = document.getElementById('no-autoplay-site-row');
    const siteToggle = document.getElementById('no-autoplay-site-toggle');
    const locked = options.locked === true;
    if (siteRow) siteRow.hidden = !options.host;
    if (siteToggle) {
        siteToggle.checked = Boolean(lastNoAutoplayState.siteAllowed);
        siteToggle.disabled = locked || options.siteDisabled === true;
    }
    const globalAutoplayAllowed = lastNoAutoplayState.globalEnabled !== true;
    renderOverrideMeta(
        document.getElementById('autoplay-override-meta'),
        document.getElementById('autoplay-override-text'),
        document.getElementById('autoplay-override-reset'),
        options.host ? (lastNoAutoplayState.overrideState || 'none') : 'none',
        globalAutoplayAllowed,
        locked || options.siteDisabled === true
    );
}

function updateCosmeticControls(state, options = {}) {
    lastCosmeticState = state || { enabled: null, globalEnabled: true, overrideState: 'none' };
    const row = document.getElementById('cosmetic-site-row');
    const toggle = document.getElementById('cosmetic-site-toggle');
    const hasHost = Boolean(options.host);
    if (row) row.hidden = !hasHost;
    const globalEnabled = lastCosmeticState.globalEnabled !== false;
    const enabled = typeof lastCosmeticState.enabled === 'boolean' ? lastCosmeticState.enabled : null;
    const disabled = options.locked === true || options.siteDisabled === true || enabled === null;
    if (toggle) {
        toggle.checked = enabled === true;
        toggle.disabled = disabled;
    }
    renderOverrideMeta(
        document.getElementById('cosmetic-override-meta'),
        document.getElementById('cosmetic-override-text'),
        document.getElementById('cosmetic-override-reset'),
        hasHost ? (lastCosmeticState.overrideState || 'none') : 'none',
        globalEnabled,
        disabled
    );
}

function updateSiteOverridesFooter(targetHost, siteState, zapperState) {
    const footer = document.getElementById('site-overrides-footer');
    const summary = document.getElementById('site-overrides-summary');
    if (!footer || !summary) return;
    if (!targetHost) {
        footer.hidden = true;
        return;
    }
    let count = 0;
    if (siteState && (siteState.whitelisted || siteState.disabled)) count += 1;
    count += currentSiteFilterLists.lists.filter((l) => l.overridden).length;
    if (lastCosmeticState && lastCosmeticState.overrideState && lastCosmeticState.overrideState !== 'none') count += 1;
    if (userScriptsSiteDisabled) count += 1;
    count += currentPageUserScripts.filter((s) => s.disabledForSite).length;
    if (zapperState && zapperState.disabled) count += 1;
    count += Array.isArray(currentZapperRules) ? currentZapperRules.length : 0;
    if (lastNoAutoplayState && lastNoAutoplayState.overrideState && lastNoAutoplayState.overrideState !== 'none') count += 1;

    if (count === 0) {
        summary.textContent = t('popup_follows_settings', undefined, 'Follows Settings defaults');
    } else if (count === 1) {
        summary.textContent = t('popup_override_count_one', undefined, '1 override on this site');
    } else {
        summary.textContent = t('popup_override_count_other', [String(count)], `${count} overrides on this site`);
    }
    footer.hidden = false;
}

// The per-site switches act on `host`, so they stay locked until the
// current site's state is on screen.
function lockSiteControls() {
    for (const id of ['site-enabled-toggle', 'enable-toggle', 'userscripts-site-toggle', 'zapper-enabled-toggle', 'no-autoplay-site-toggle', 'cosmetic-site-toggle', 'zapper-activate', 'zapper-rules-toggle', 'zapper-clear']) {
        const control = document.getElementById(id);
        if (control) control.disabled = true;
    }
}

function setupListeners() {
    const rulesToggle = document.getElementById('zapper-rules-toggle');
    const rulesContainer = document.getElementById('zapper-rules');
    const disableToggle = document.getElementById('enable-toggle');
    const zapperEnabledToggle = document.getElementById('zapper-enabled-toggle');
    const zapperActivate = document.getElementById('zapper-activate');
    const zapperClear = document.getElementById('zapper-clear');
    const userscriptCommands = document.getElementById('userscript-commands');
    const userscriptsList = document.getElementById('userscripts-list');
    const userscriptsToggle = document.getElementById('userscripts-toggle');
    const resumeButton = document.getElementById('resume-blocking');
    const updateFiltersButton = document.getElementById('update-filters');

    if (updateFiltersButton) {
        const updateLabel = t('popup_button_update_filters', undefined, 'Update Filters');
        updateFiltersButton.title = updateLabel;
        updateFiltersButton.setAttribute('aria-label', updateLabel);
        updateFiltersButton.addEventListener('click', () => {
            if (updateFiltersButton.dataset.openInApp === 'true') {
                openWBlockApp('update-filters').catch((error) => {
                    console.error('[wBlock] Could not open wBlock:', error);
                });
                return;
            }
            startFilterUpdate().catch((error) => {
                console.error('[wBlock] Filter update action failed:', error);
            });
        });
    }

    const openAppButton = document.getElementById('open-app');
    if (openAppButton) {
        const openAppLabel = t('popup_button_open_short', undefined, 'Open wBlock');
        openAppButton.title = openAppLabel;
        openAppButton.setAttribute('aria-label', openAppLabel);
        openAppButton.addEventListener('click', () => {
            openAppFromHeader().catch((error) => {
                console.error('[wBlock] Could not open wBlock:', error);
            });
        });
    }

    if (userscriptsToggle) {
        userscriptsToggle.addEventListener('click', () => {
            setUserscriptsExpanded(!userscriptsExpanded);
        });
    }

    const filterListsToggle = document.getElementById('filter-lists-toggle');
    if (filterListsToggle) {
        filterListsToggle.addEventListener('click', () => {
            setFilterListsExpanded(!filterListsExpanded);
        });
    }

    const filterListsModeBtn = document.getElementById('filter-lists-mode');
    if (filterListsModeBtn) {
        filterListsModeBtn.addEventListener('click', () => {
            filterListsViewMode = filterListsViewMode === 'categories' ? 'lists' : 'categories';
            const locked = Boolean(disableToggle && (disableToggle.disabled || !disableToggle.checked));
            renderSiteFilterLists(currentSiteFilterLists, locked);
        });
    }

    const filterListsContainer = document.getElementById('filter-lists-list');
    if (filterListsContainer) {
        filterListsContainer.addEventListener('change', async (event) => {
            const input = getClosestTarget(event, 'input.filter-scope-toggle');
            if (!input || !host) return;
            const categoryId = input.getAttribute('data-category-id');
            const filterId = input.getAttribute('data-filter-id');
            const nextEnabled = input.checked;
            try {
                setError('');
                input.disabled = true;
                const response = categoryId
                    ? await setSiteFilterCategoryState(host, categoryId, nextEnabled)
                    : await setSiteFilterListState(host, filterId, nextEnabled);
                renderSiteFilterLists(response, false);
                if (response && response.requiresFullApply) {
                    setError(t(
                        'popup_warning_open_app_to_apply',
                        undefined,
                        'Open wBlock to finish applying filters.'
                    ), { scrollToTop: false });
                }
            } catch (error) {
                console.error('[wBlock] Failed to update per-site filter scope:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                input.checked = !nextEnabled;
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    const cosmeticOverrideReset = document.getElementById('cosmetic-override-reset');
    if (cosmeticOverrideReset) {
        cosmeticOverrideReset.addEventListener('click', async () => {
            if (!host) return;
            try {
                setError('');
                cosmeticOverrideReset.disabled = true;
                const result = await setSiteCosmeticFilteringState(host, true, { reset: true });
                try {
                    await browser.runtime.sendMessage({ action: 'wblock:clearCache' });
                } catch {}
                if (result && result.requiresFullApply) {
                    setError(t('popup_warning_open_app_to_apply', undefined, 'Open wBlock to finish applying filters.'), { scrollToTop: false });
                }
                await reloadActiveTab(tab && tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to reset cosmetic override:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    const autoplayOverrideReset = document.getElementById('autoplay-override-reset');
    if (autoplayOverrideReset) {
        autoplayOverrideReset.addEventListener('click', async () => {
            if (!host) return;
            try {
                setError('');
                autoplayOverrideReset.disabled = true;
                await setNoAutoplaySiteAllowed(host, false, { reset: true });
            } catch (error) {
                console.error('[wBlock] Failed to reset autoplay override:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    const openSiteOverridesBtn = document.getElementById('open-site-overrides');
    if (openSiteOverridesBtn) {
        openSiteOverridesBtn.addEventListener('click', () => {
            openSiteOverridesFromFooter(host).catch((error) => {
                console.error('[wBlock] Could not open Site Overrides:', error);
            });
        });
    }

    if (rulesToggle) {
        rulesToggle.addEventListener('click', async () => {
            try {
                setError('');
                const expanding = !zapperRulesExpanded;
                if (!expanding) {
                    setRulesExpanded(false);
                    return;
                }
                // Lay the rows out before the panel starts growing so the
                // height animation has its final size from the first frame.
                renderZapperRules(currentZapperRules);
                setRulesExpanded(true);
                const fetched = await getAuthoritativeZapperRules(host);
                const authoritative = Array.isArray(fetched) ? fetched : [];
                if (!zapperRulesExpanded) return;
                const changed = authoritative.length !== currentZapperRules.length
                    || authoritative.some((rule, index) => rule !== currentZapperRules[index]);
                currentZapperRules = authoritative;
                if (changed) renderZapperRules(currentZapperRules);
            } catch (error) {
                console.error('[wBlock] Failed to toggle rules:', error);
                setError(t('popup_error_load_rules', undefined, 'Failed to load rules.'));
            }
        });
    }

    if (rulesContainer) {
        rulesContainer.addEventListener('click', async (event) => {
            const element = getClosestTarget(event, 'button.rule-delete');
            if (!element) return;
            const idx = Number(element.getAttribute('data-index'));
            if (!Number.isFinite(idx) || idx < 0 || idx >= currentZapperRules.length) return;

            try {
                setError('');
                const next = currentZapperRules.slice();
                const [deleted] = next.splice(idx, 1);
                await saveZapperRules(host, next, { added: [], removed: [deleted] });
                currentZapperRules = await getAuthoritativeZapperRules(host);
                renderZapperRules(currentZapperRules);
                await updateZapperCount(host);
                await notifyZapperRulesChanged(tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to delete rule:', error);
                setError(t('popup_error_delete_rule', undefined, 'Failed to delete rule.'));
            }
        });
    }

    for (const toggle of [disableToggle, document.getElementById('site-enabled-toggle')].filter(Boolean)) {
        const allComponents = toggle.id === 'site-enabled-toggle';
        toggle.addEventListener('change', async () => {
            const generation = ++siteToggleGeneration;
            siteToggleInFlight = true;
            const next = !toggle.checked;
            const previousChecked = !toggle.checked;
            const targetHost = host;
            const targetTab = tab;
            try {
                if (!targetHost) {
                    toggle.checked = previousChecked;
                    return;
                }

                setError('');
                lockSiteControls();
                setStatus(next
                    ? t('popup_status_disabling', undefined, 'Disabling…')
                    : t('popup_status_enabling', undefined, 'Enabling…'), 'neutral');
                const updateResult = await setSiteDisabledState(targetHost, next, allComponents);
                try {
                    await browser.runtime.sendMessage({ action: 'wblock:clearCache' });
                } catch (error) {
                    console.warn('[wBlock] Failed to clear configuration cache:', error);
                }
                const failedTargets = Number(updateResult && updateResult.failedTargets) || 0;
                const requiresFullApply = Boolean(updateResult && updateResult.requiresFullApply);
                if (requiresFullApply) {
                    setError(t(
                        'popup_warning_open_app_to_apply',
                        undefined,
                        'Open wBlock to finish applying filters.'
                    ), { scrollToTop: false });
                } else if (failedTargets > 0) {
                    setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                }
                toggle.checked = !next;
                if (requiresFullApply) {
                    setStatus(t('popup_status_pending', undefined, 'Pending'), 'neutral');
                } else {
                    setStatus(next
                        ? t('popup_status_disabled', undefined, 'Disabled')
                        : t('popup_status_active', undefined, 'Active'),
                    next ? 'disabled' : 'active');
                }
                await reloadActiveTab(targetTab && targetTab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update disabled state:', error);
                // The native write can finish after the popup times out. Re-read
                // the authoritative state before treating this as a hard failure.
                let actuallyDisabled = null;
                try {
                    actuallyDisabled = await readSiteDisabledStateAfterTimeout(targetHost, allComponents);
                } catch (reconcileError) {
                    console.warn('[wBlock] Failed to reconcile site setting after error:', reconcileError);
                    actuallyDisabled = null;
                }
                if (typeof actuallyDisabled === 'boolean') {
                    toggle.checked = !actuallyDisabled;
                    if (actuallyDisabled === next) {
                        setStatus(next
                            ? t('popup_status_disabled', undefined, 'Disabled')
                            : t('popup_status_active', undefined, 'Active'),
                        next ? 'disabled' : 'active');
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

    if (zapperEnabledToggle) {
        zapperEnabledToggle.addEventListener('change', async () => {
            const nextEnabled = zapperEnabledToggle.checked;
            try {
                setError('');
                zapperEnabledToggle.disabled = true;
                const response = await setSiteZapperDisabled(host, !nextEnabled);
                const disabled = Boolean(response && response.disabled);
                zapperEnabledToggle.checked = !disabled;
                if (zapperActivate) {
                    zapperActivate.disabled = (disableToggle ? !disableToggle.checked : false) || disabled;
                }
                await reloadActiveTab(tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update Zapper state:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                zapperEnabledToggle.checked = !nextEnabled;
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    const noAutoplaySiteToggle = document.getElementById('no-autoplay-site-toggle');

    const userscriptsSiteToggle = document.getElementById('userscripts-site-toggle');
    if (userscriptsSiteToggle) {
        userscriptsSiteToggle.addEventListener('change', async () => {
            const nextDisabled = !userscriptsSiteToggle.checked;
            try {
                setError('');
                userscriptsSiteToggle.disabled = true;
                await setUserScriptsSiteDisabled(host, nextDisabled);
                const page = await fetchPageUserScripts(tab && tab.url);
                userScriptsSiteDisabled = page.siteDisabled;
                renderPageUserScripts(page.scripts, false);
                await reloadActiveTab(tab && tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update userscripts site setting:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                userscriptsSiteToggle.checked = nextDisabled;
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    if (noAutoplaySiteToggle) {
        noAutoplaySiteToggle.addEventListener('change', async () => {
            const nextAllowed = noAutoplaySiteToggle.checked;
            try {
                setError('');
                noAutoplaySiteToggle.disabled = true;
                await setNoAutoplaySiteAllowed(host, nextAllowed);
            } catch (error) {
                console.error('[wBlock] Failed to update No Autoplay site setting:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                noAutoplaySiteToggle.checked = !nextAllowed;
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    const cosmeticSiteToggle = document.getElementById('cosmetic-site-toggle');
    if (cosmeticSiteToggle) {
        cosmeticSiteToggle.addEventListener('change', async () => {
            const nextEnabled = cosmeticSiteToggle.checked;
            const targetHost = host;
            const targetTab = tab;
            try {
                if (!targetHost) {
                    cosmeticSiteToggle.checked = !nextEnabled;
                    return;
                }
                setError('');
                cosmeticSiteToggle.disabled = true;
                const updateResult = await setSiteCosmeticFilteringState(targetHost, nextEnabled);
                try {
                    await browser.runtime.sendMessage({ action: 'wblock:clearCache' });
                } catch (error) {
                    console.warn('[wBlock] Failed to clear configuration cache:', error);
                }
                const failedTargets = Number(updateResult && updateResult.failedTargets) || 0;
                const requiresFullApply = Boolean(updateResult && updateResult.requiresFullApply);
                if (requiresFullApply) {
                    setError(t(
                        'popup_warning_open_app_to_apply',
                        undefined,
                        'Open wBlock to finish applying filters.'
                    ), { scrollToTop: false });
                } else if (failedTargets > 0) {
                    setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                }
                cosmeticSiteToggle.checked = Boolean(updateResult && updateResult.enabled);
                await reloadActiveTab(targetTab && targetTab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update cosmetic filtering setting:', error);
                setError(t('popup_error_update_site_setting', undefined, 'Failed to update site setting.'));
                cosmeticSiteToggle.checked = !nextEnabled;
            } finally {
                await refreshUi({ preserveError: true });
            }
        });
    }

    if (zapperActivate) {
        zapperActivate.addEventListener('click', async () => {
            try {
                setError('');
                await activateZapperInTab(tab.id);
                window.close();
            } catch (error) {
                console.error('[wBlock] Failed to activate zapper:', error);
                setError(t('popup_error_zapper_unavailable', undefined, 'Element Zapper is unavailable on this page.'));
            }
        });
    }

    if (userscriptsList) {
        userscriptsList.addEventListener('change', async (event) => {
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
                    script.id === scriptId
                        ? { ...script, disabledForSite, running: !disabledForSite }
                        : script
                ));
                renderPageUserScripts(currentPageUserScripts, false);
                await reloadActiveTab(tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to update userscript site setting:', error);
                setError((error && error.message) || t('popup_error_update_userscript', undefined, 'Failed to update userscript setting.'));
                input.checked = !input.checked;
                input.disabled = false;
            }
        });
    }

    if (userscriptCommands) {
        userscriptCommands.addEventListener('click', async (event) => {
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
    }

    if (resumeButton) {
        resumeButton.addEventListener('click', async () => {
            if (resumeInFlight) return;
            resumeInFlight = true;
            try {
                setError('');
                resumeButton.disabled = true;
                resumeButton.setAttribute('aria-busy', 'true');
                setStatus(t('popup_status_resuming', undefined, 'Resuming…'), 'neutral');
                const result = await resumeBlocking();
                if (result.status === 'unavailable') {
                    setError(t(
                        'popup_error_resume_unavailable',
                        undefined,
                        'Open wBlock to resume blocking.'
                    ));
                    resumeButton.disabled = false;
                    resumeButton.removeAttribute('aria-busy');
                    setStatus(t('popup_status_paused', undefined, 'Paused'), 'disabled');
                    return;
                }
                await refreshUi();
            } catch (error) {
                console.error('[wBlock] Failed to resume blocking:', error);
                setError(t('popup_error_resume_blocking', undefined, 'Failed to resume blocking.'));
                resumeButton.disabled = false;
                resumeButton.removeAttribute('aria-busy');
                setStatus(t('popup_status_paused', undefined, 'Paused'), 'disabled');
            } finally {
                resumeInFlight = false;
            }
        });
    }

    if (zapperClear) {
        zapperClear.addEventListener('click', async () => {
            try {
                setError('');
                const key = zapperStorageKey(host);
                await browser.storage.local.remove(key);
                const syncedRules = await syncRulesToNative(host, []);
                currentZapperRules = Array.isArray(syncedRules) ? syncedRules : [];
                await updateZapperCount(host);
                if (zapperRulesExpanded) renderZapperRules(currentZapperRules);
                await notifyZapperRulesChanged(tab.id);
                await reloadActiveTab(tab.id);
            } catch (error) {
                console.error('[wBlock] Failed to clear zaps:', error);
                setError(t('popup_error_clear_rules', undefined, 'Failed to clear zapper rules.'));
            }
        });
    }
}

// While the app finishes a resume, look again so the zapper and switches
// unlock once it commits.
let resumeRecheckTimer = null;
function scheduleResumeRecheck(resuming) {
    clearTimeout(resumeRecheckTimer);
    resumeRecheckTimer = resuming ? setTimeout(() => { refreshUi({ resumeRecheck: true }).catch(() => {}); }, 2000) : null;
}

// Each load supersedes the ones before it, so a slow answer for the
// previous page cannot overwrite the page the tab shows now.
let popupLoadGeneration = 0;

async function fetchPopupState(targetHost, targetUrl) {
    const message = { action: 'getPopupState' };
    if (targetHost) message.host = targetHost;
    if (typeof targetUrl === 'string' && targetUrl.length > 0) message.url = targetUrl;
    try {
        const response = await sendNativeMessage(message);
        if (!response || !normalizeBlockingPausedState(response.pauseState)) {
            return { supported: false };
        }
        return { supported: true, data: response };
    } catch (error) {
        const reason = String((error && error.message) || error || '');
        // Older background relays reject unknown actions with "Invalid popup native request".
        if (/Invalid popup native request/i.test(reason)) {
            return { supported: false };
        }
        // Preserve raw sender/timeout/transport failures (#896) without issuing 7 redundant calls.
        console.error('[wBlock] Failed to load batched popup state:', error);
        return { supported: true, error: reason };
    }
}

async function refreshUi(options = {}) {
    const generationAtStart = siteToggleGeneration;
    const load = ++popupLoadGeneration;
    const stale = () => load !== popupLoadGeneration;
    if (!siteToggleInFlight && !options.preserveError) {
        setError('');
    }
    const isMac = await isMacPlatform();
    if (stale()) return;
    const updateFiltersButton = document.getElementById('update-filters');
    if (updateFiltersButton) {
        updateFiltersButton.hidden = false;
        updateFiltersButton.dataset.openInApp = String(!isMac);
    }
    if (isMac) {
        refreshFilterUpdateStatus().catch((error) => {
            console.warn('[wBlock] Failed to restore filter update status:', error);
        });
    }
    // The resume poll reruns this every 2 s, and the background forces a reinstall
    // per request, so only a regular load asks for one.
    if (!options.resumeRecheck) {
        browser.runtime.sendMessage({ action: 'wblock:installRemoveParamDNRRules', force: false }).catch((error) => {
            console.warn('[wBlock] Failed to refresh removeparam DNR rules:', error);
        });
    }

    const hostEl = document.getElementById('site-host');
    const disableToggle = document.getElementById('enable-toggle');
    const siteToggle = document.getElementById('site-enabled-toggle');
    if (siteToggle) siteToggle.disabled = true;
    const zapperEnabledToggle = document.getElementById('zapper-enabled-toggle');
    const zapperActivate = document.getElementById('zapper-activate');
    const rulesToggle = document.getElementById('zapper-rules-toggle');
    const userscriptsSection = document.getElementById('userscripts-section');
    const pausedPrompt = document.getElementById('paused-prompt');
    const pausedPromptTitle = document.getElementById('paused-prompt-title');
    const pausedPromptMessage = document.getElementById('paused-prompt-message');
    const resumeButton = document.getElementById('resume-blocking');

    const activeTab = await getActiveTabWithRetry();
    if (stale()) return;
    let pageSupport = getPageSupport(activeTab);
    let supportProbe = null;
    const tabUrlMissing = hasTabId(activeTab) && (
        typeof activeTab.url !== 'string' || activeTab.url.length === 0
    );
    if (!pageSupport.supported && tabUrlMissing) {
        supportProbe = await probeTabSupport(activeTab.id);
        if (stale()) return;
        if (supportProbe) {
            pageSupport = { supported: true, host: supportProbe.host };
        }
    }
    tab = activeTab;
    if (pageSupport.host !== host) lockSiteControls();
    host = pageSupport.host;

    if (hostEl) hostEl.textContent = host || '—';

    if (!pageSupport.supported) {
        setStatus(t('popup_status_unsupported', undefined, 'Unsupported'), 'neutral');
        if (disableToggle) disableToggle.disabled = true;
        if (zapperEnabledToggle) zapperEnabledToggle.disabled = true;
        if (pausedPrompt) pausedPrompt.hidden = true;
        if (resumeButton) resumeButton.hidden = true;
        if (zapperActivate) zapperActivate.disabled = true;
        if (rulesToggle) rulesToggle.disabled = true;
        currentPageUserScripts = [];
        userscriptsExpanded = false;
        renderPageUserScripts([], true);
        if (userscriptsSection) userscriptsSection.hidden = true;
        renderUserscriptCommands([]);
        await logExtensionDiagnostic({
            event: 'popup_support_fallback',
            source: 'popup',
            outcome: 'unsupported',
            reason: 'url_unsupported',
            tabId: tab && tab.id ? tab.id : '',
            url: tab && typeof tab.url === 'string' ? tab.url : '',
            host: pageSupport.host,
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

    const contentScriptReachablePromise = supportProbe
        ? Promise.resolve(supportProbe)
        : probeTabSupport(tab.id);
    const popupStatePromise = fetchPopupState(host, tab.url);

    setStatus(t('popup_status_checking', undefined, 'Checking…'), 'neutral');

    const batched = await popupStatePromise;
    if (stale()) return;

    let pauseState;
    let siteState;
    let siteFilterLists;
    let zapperState;
    let noAutoplayState;
    let cosmeticState;
    let page;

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
            data.siteState && typeof data.siteState === 'object'
                ? Promise.resolve(normalizeSiteDisabledState(data.siteState))
                : getSiteDisabledState(host),
            data.siteFilterLists && typeof data.siteFilterLists === 'object'
                ? Promise.resolve(normalizeSiteFilterLists(data.siteFilterLists))
                : getSiteFilterLists(host),
            getAuthoritativeZapperState(host, normalizeNativeZapperState(data.zapperState) ? data.zapperState : undefined),
            getNoAutoplayState(host, isNativeNoAutoplayState(data.noAutoplayState) ? data.noAutoplayState : undefined),
            data.cosmeticState && typeof data.cosmeticState === 'object'
                ? Promise.resolve(normalizeSiteCosmeticFilteringState(data.cosmeticState))
                : getSiteCosmeticFilteringState(host),
            data.pageUserScripts && Array.isArray(data.pageUserScripts.userScripts)
                ? Promise.resolve(normalizePageUserScripts(data.pageUserScripts))
                : fetchPageUserScripts(tab.url),
        ]);
    } else {
        [pauseState, siteState, siteFilterLists, zapperState, noAutoplayState, cosmeticState, page] = await Promise.all([
            getBlockingPausedState(),
            getSiteDisabledState(host),
            getSiteFilterLists(host),
            getAuthoritativeZapperState(host),
            getNoAutoplayState(host),
            getSiteCosmeticFilteringState(host),
            fetchPageUserScripts(tab.url),
        ]);
    }
    if (stale()) return;
    const disabled = siteState.disabled;
    siteWhitelisted = siteState.whitelisted;
    allSiteComponentsDisabled = siteState.allDisabled;
    if (pauseState.error !== undefined) {
        setStatus(t('popup_status_error', undefined, 'Error'), 'disabled');
        // The raw reason is what tells a support screenshot apart from #896.
        setError(`${t('popup_error_load_popup', undefined, 'Failed to load popup.')} (${pauseState.error})`);
        if (disableToggle) disableToggle.disabled = true;
        if (zapperEnabledToggle) zapperEnabledToggle.disabled = true;
        if (zapperActivate) zapperActivate.disabled = true;
        if (resumeButton) resumeButton.disabled = true;
        if (pausedPrompt) pausedPrompt.hidden = true;
        if (resumeButton) resumeButton.hidden = true;
        updateNoAutoplayControls(noAutoplayState, { host, locked: true });
        updateCosmeticControls(cosmeticState, { host, locked: true });
        return;
    }

    const blockingPaused = pauseState.paused;
    const needsAppUpgrade = pauseState.needsAppUpgrade === true;
    // The app keeps everything paused until a resume's reload commits. Saying
    // Paused then contradicts the app, which already shows blocking on.
    const resuming = blockingPaused && pauseState.resuming === true;
    const resumeAvailable = pauseState.resumeAvailable;
    scheduleResumeRecheck(resuming);
    const filtersPaused = pauseState.filtersPaused;
    const userScriptsPaused = pauseState.userScriptsPaused;
    const zapperPaused = pauseState.elementZapperPaused;
    const partiallyPaused = blockingPaused && !(
        filtersPaused && userScriptsPaused && zapperPaused
    );
    const siteDisabled = disabled === true;
    const siteDisabledUnknown = disabled === null;
    const skipSiteToggleCommit = siteToggleInFlight || generationAtStart !== siteToggleGeneration;
    const zapperRulesDisabled = zapperState.disabled === true;
    if (disableToggle) {
        if (siteDisabledUnknown) {
            disableToggle.disabled = true;
        } else if (!skipSiteToggleCommit) {
            disableToggle.checked = !siteDisabled;
            // A whitelisted site is off as a whole; that is undone in Site Settings.
            disableToggle.disabled = filtersPaused || siteWhitelisted;
        }
    }
    if (siteToggle && !skipSiteToggleCommit) {
        siteToggle.checked = allSiteComponentsDisabled === false;
        siteToggle.disabled = blockingPaused || siteWhitelisted || allSiteComponentsDisabled === null;
    }
    if (pausedPrompt) pausedPrompt.hidden = !blockingPaused || resuming;
    if (resumeButton) resumeButton.hidden = !(blockingPaused && resumeAvailable) || resuming;
    if (pausedPromptTitle) {
        pausedPromptTitle.textContent = partiallyPaused
            ? t('popup_paused_partial_prompt_title', undefined, 'Some blocking components are paused')
            : t('popup_paused_prompt_title', undefined, 'Blocking is paused');
    }
    if (pausedPromptMessage) {
        pausedPromptMessage.textContent = t(
            'popup_paused_prompt_message',
            undefined,
            'Resume restores all components.'
        );
    }
    if (resumeButton) {
        resumeButton.disabled = !(blockingPaused && resumeAvailable);
        resumeButton.removeAttribute('aria-busy');
    }
    // Only the master whitelist turns the rest of the panel off. Content
    // Filtering alone leaves the zapper, autoplay, and userscripts usable.
    if (zapperEnabledToggle) {
        zapperEnabledToggle.checked = !zapperRulesDisabled;
        zapperEnabledToggle.disabled = siteWhitelisted || zapperPaused || siteToggleInFlight;
    }
    const allPaused = filtersPaused && userScriptsPaused && zapperPaused;
    updateNoAutoplayControls(noAutoplayState, { host, siteDisabled: siteWhitelisted || allPaused, locked: siteToggleInFlight });
    updateCosmeticControls(cosmeticState, {
        host,
        siteDisabled: siteWhitelisted || siteDisabled || filtersPaused,
        locked: siteToggleInFlight,
    });
    if (needsAppUpgrade && !blockingPaused && !options.preserveError) {
        setError(t(
            'popup_warning_open_app_to_finish_update',
            undefined,
            'Open wBlock to finish updating and restore script and cosmetic blocking.'
        ));
    }
    const shouldCommitSiteStatus = !skipSiteToggleCommit || blockingPaused;
    if (shouldCommitSiteStatus) {
        if (resuming) {
            setStatus(t('popup_status_resuming', undefined, 'Resuming…'), 'neutral');
        } else if (needsAppUpgrade && !blockingPaused) {
            setStatus(t('popup_status_update_pending', undefined, 'Update Pending'), 'neutral');
        } else if ((siteDisabledUnknown || allSiteComponentsDisabled === null) && !blockingPaused) {
            setStatus(t('popup_status_unavailable', undefined, 'Unavailable'), 'neutral');
        } else {
            setStatus(
                blockingPaused && !partiallyPaused
                    ? t('popup_status_paused', undefined, 'Paused')
                    : blockingPaused
                        ? t('popup_status_partially_paused', undefined, 'Partially Paused')
                        : allSiteComponentsDisabled
                            ? t('popup_status_disabled', undefined, 'Disabled')
                            : t('popup_status_active', undefined, 'Active'),
                blockingPaused || allSiteComponentsDisabled ? 'disabled' : 'active'
            );
        }
    }

    if (zapperActivate) {
        zapperActivate.disabled = siteWhitelisted || zapperPaused || zapperRulesDisabled;
    }
    if (rulesToggle) {
        rulesToggle.disabled = zapperPaused;
    }
    userScriptsSiteDisabled = page.siteDisabled;
    renderPageUserScripts(page.scripts, siteWhitelisted || userScriptsPaused || siteToggleInFlight);
    currentZapperRules = zapperState.rules;
    renderZapperCount(host, currentZapperRules.length);
    const zapperClear = document.getElementById('zapper-clear');
    if (zapperClear) zapperClear.disabled = zapperPaused || currentZapperRules.length === 0;
    renderSiteFilterLists(siteFilterLists, filtersPaused || siteWhitelisted || siteDisabled || siteToggleInFlight);
    if (zapperRulesExpanded) {
        renderZapperRules(currentZapperRules);
    }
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
        load.then(() => {
            if (generation === popupLoadGeneration) setError('');
        }, () => {});
    });
}

// An open popup follows its window's tab when that tab navigates or the user
// switches tabs. A hidden popup waits and loads once it is shown again.
let followTabTimer = null;
let followTabPending = false;
function scheduleTabReload() {
    clearTimeout(followTabTimer);
    if (document.hidden) {
        followTabPending = true;
        return;
    }
    followTabTimer = setTimeout(loadPopup, 100);
}

function followActiveTab() {
    browser.tabs.onActivated.addListener((info) => {
        if (!tab || tab.windowId === undefined || info.windowId === tab.windowId) {
            if (typeof info.tabId === 'number' && info.tabId > 0) {
                boundTabId = info.tabId;
            }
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
    window.addEventListener('pagehide', () => {
        clearTimeout(followTabTimer);
        followTabTimer = null;
    });
}

document.addEventListener('DOMContentLoaded', () => {
    localizeStaticPopupText();
    setupListeners();
    followActiveTab();
    loadPopup();
});
