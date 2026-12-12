/**
 * wBlock Userscript Injector
 * Injects and manages userscripts from the native app
 */

(() => {

try {
    const cfHost = typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '';
    const cfPath = typeof location !== 'undefined' && typeof location.pathname === 'string' ? location.pathname : '';
    if (cfHost === 'challenges.cloudflare.com' || cfHost.endsWith('.challenges.cloudflare.com') || cfPath.startsWith('/cdn-cgi/challenge')) {
        return;
    }
} catch (_) {}

// iOS Safari keeps a frame alive while an extension event still holds its
// listener, so detach on pagehide or iframe-heavy pages run out of memory (#861).
const listenWhileShown = (event, listener) => {
    event.addListener(listener);
    window.addEventListener('pagehide', () => event.removeListener(listener));
    window.addEventListener('pageshow', (e) => { if (e.persisted) event.addListener(listener); });
};

// Debug logging flag - set to false to disable verbose console output
var WBLOCK_DEBUG_LOGGING = false;
var WBLOCK_WARM_START_CACHE_KEY = '__wblock_warm_start_v1';
var WBLOCK_WARM_START_LEASE_MS = 30 * 60 * 1000;
var WBLOCK_WARM_START_MAX_SCRIPTS = 4;
var WBLOCK_WARM_START_MAX_BYTES = 2 * 1024 * 1024;
var WBLOCK_DARK_READER_URL = 'https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/dark-reader/dist/dark-reader.user.js';

// The warm-start cache lives in localStorage so a brand-new tab still gets the
// before-first-paint injection of eligible document-start scripts; the old
// sessionStorage cache was per-tab, which left the first navigation of every
// new tab on the slow native path. The trust model is unchanged: both stores
// are page-writable, the cache carries no bridge secrets, page-world entries
// only ever gain page authority, and content-world entries (Dark Reader) still
// require the digest check plus native validation before executing. The legacy
// sessionStorage entry is read as a fallback once and cleared on write.
function readWarmStartCache() {
    var raw = null;
    try { raw = localStorage.getItem(WBLOCK_WARM_START_CACHE_KEY); } catch (_) {}
    if (raw !== null) return raw;
    try { raw = sessionStorage.getItem(WBLOCK_WARM_START_CACHE_KEY); } catch (_) {}
    return raw;
}
function writeWarmStartCache(serialized) {
    try { localStorage.setItem(WBLOCK_WARM_START_CACHE_KEY, serialized); } catch (_) {}
    try { sessionStorage.removeItem(WBLOCK_WARM_START_CACHE_KEY); } catch (_) {}
}
function removeWarmStartCache() {
    try { localStorage.removeItem(WBLOCK_WARM_START_CACHE_KEY); } catch (_) {}
    try { sessionStorage.removeItem(WBLOCK_WARM_START_CACHE_KEY); } catch (_) {}
}

var wBlockLog = (...args) => {
    if (WBLOCK_DEBUG_LOGGING) {
        console.log(...args);
    }
};

var wBlockWarn = (...args) => {
    if (WBLOCK_DEBUG_LOGGING) {
        console.warn(...args);
    }
};

var wBlockError = (...args) => {
    // Always log errors
    console.error(...args);
};

// Helper to build a per-script GM runtime. Must remain self-contained (no outer
// closures) because page-world wrappers serialize it with .toString() so esbuild
// minifies it once and content-world scripts invoke it directly without re-parsing.
function createGMRuntime(cfg, hooks) {
    const isContent = !!hooks;
    const debug = !!cfg.debug;
    const wBlockLog = (...args) => { if (debug) console.log(...args); };
    const wBlockWarn = (...args) => { if (debug) console.warn(...args); };
    const wBlockError = (...args) => console.error(...args);

    wBlockLog(`[wBlock UserScript] Executing: ${cfg.name} in ${isContent ? 'content' : 'page'} context`);

    const scriptResources = cfg.resources || {};
    const storageListeners = new Map();
    const menuCommandCallbacks = new Map();
    let listenerIdCounter = 0;
    const pageMenuBridgeElement = isContent ? null : (typeof document !== 'undefined' ? document.currentScript : null);
    const menuBridgeId = isContent
        ? (hooks.menuBridgeId || '')
        : (pageMenuBridgeElement && typeof pageMenuBridgeElement.getAttribute === 'function'
            ? (pageMenuBridgeElement.getAttribute('data-wblock-menu-bridge') || '') : '');
    const portBridgeId = isContent ? (hooks.portBridgeId || '') : '';
    const contentMenuBridge = isContent ? (hooks.contentMenuBridge || null) : null;
    const scriptStorageState = Object.assign({}, cfg.storageSnapshot || {});
    const runtimePorts = isContent ? new Map() : null;

    const makeRuntimeEvent = () => {
        const listeners = new Set();
        return {
            addListener(listener) { if (typeof listener === 'function') listeners.add(listener); },
            removeListener(listener) { listeners.delete(listener); },
            hasListener(listener) { return listeners.has(listener); },
            dispatch(...args) {
                listeners.forEach(listener => {
                    try { listener(...args); }
                    catch (error) { wBlockError('[wBlock] Runtime port listener error:', error); }
                });
            }
        };
    };

    const channelNameForPort = (userPortName) => (portBridgeId && userPortName ? portBridgeId + '::' + userPortName : userPortName);

    const createRuntimePort = (connectInfo) => {
        const userPortName = typeof connectInfo === 'string'
            ? connectInfo
            : (connectInfo && typeof connectInfo.name === 'string' ? connectInfo.name : '');
        const onMessage = makeRuntimeEvent();
        const onDisconnect = makeRuntimeEvent();
        if (!portBridgeId || !runtimePorts) {
            return {
                name: userPortName,
                onMessage,
                onDisconnect,
                postMessage() {},
                disconnect() {}
            };
        }
        const channelName = channelNameForPort(userPortName);
        const port = {
            name: userPortName,
            onMessage,
            onDisconnect,
            postMessage() {},
            disconnect() {
                const ports = runtimePorts.get(channelName);
                if (ports) {
                    ports.delete(port);
                    if (ports.size === 0) runtimePorts.delete(channelName);
                }
                onDisconnect.dispatch(port);
            }
        };
        if (!runtimePorts.has(channelName)) runtimePorts.set(channelName, new Set());
        runtimePorts.get(channelName).add(port);
        return port;
    };

    if (isContent && hooks.listenPort) {
        hooks.listenPort((data) => {
            if (!data || data.type !== 'wblock:gm-port-message') return;
            const ports = runtimePorts.get(data.portName || '');
            if (ports && ports.size > 0) ports.forEach(port => port.onMessage.dispatch(data.message, port));
        });
    }

    const resolveUserscriptRequestURL = (url) => {
        try { return new URL(String(url || ''), location.href).href; }
        catch (_) { return url; }
    };

    const patchRuntimeConnect = (api) => {
        if (!api || typeof api !== 'object') return api;
        if (!api.runtime || typeof api.runtime !== 'object') api.runtime = {};
        if (typeof api.runtime.connect !== 'function') {
            api.runtime.connect = (connectInfo) => createRuntimePort(connectInfo);
        }
        return api;
    };

    try {
        let immersiveBrowserAPI = patchRuntimeConnect(globalThis.immersiveTranslateBrowserAPI);
        Object.defineProperty(globalThis, 'immersiveTranslateBrowserAPI', {
            configurable: true,
            get() { return immersiveBrowserAPI; },
            set(value) { immersiveBrowserAPI = patchRuntimeConnect(value); }
        });
    } catch (error) {
        wBlockWarn('[wBlock] Failed to install runtime port shim:', error);
    }

    const parseStoredValue = (rawValue) => {
        if (rawValue === null || typeof rawValue === 'undefined') return undefined;
        try { return JSON.parse(rawValue); }
        catch (error) {
            wBlockWarn('[wBlock] Failed to parse stored GM value, returning raw string:', error);
            return rawValue;
        }
    };

    const serializeStoredValue = (value) => {
        const serialized = JSON.stringify(value);
        return typeof serialized === 'undefined' ? 'undefined' : serialized;
    };

    const notifyStorageListeners = (key, oldValue, newValue, remote) => {
        const listeners = storageListeners.get(key);
        if (!listeners || listeners.size === 0) return;
        listeners.forEach((callback) => {
            try { callback(key, oldValue, newValue, remote); }
            catch (error) { wBlockError('[wBlock] Storage listener error:', error); }
        });
    };

    const postMenuCommandResult = (requestId, success, error) => {
        if (!pageMenuBridgeElement || typeof requestId !== 'string' || requestId.length === 0) return;
        pageMenuBridgeElement.dispatchEvent(new CustomEvent('wblock-gm-menu-invoke-result', {
            detail: {
                bridgeId: menuBridgeId,
                requestId,
                success: success !== false,
                error: typeof error === 'string' ? error : ''
            }
        }));
    };

    const normalizeMenuCommandOptions = (accessKey) => {
        if (typeof accessKey === 'string') return { accessKey, title: '' };
        if (accessKey && typeof accessKey === 'object') {
            return {
                accessKey: typeof accessKey.accessKey === 'string' ? accessKey.accessKey : '',
                title: typeof accessKey.title === 'string' ? accessKey.title : ''
            };
        }
        return { accessKey: '', title: '' };
    };

    const publishMenuCommand = (kind, commandId, details, callback) => {
        if (!menuBridgeId || typeof commandId !== 'string' || commandId.length === 0) return;
        const normalizedDetails = {
            caption: typeof details.caption === 'string' ? details.caption : String(details.caption ?? ''),
            title: typeof details.title === 'string' ? details.title : '',
            accessKey: typeof details.accessKey === 'string' ? details.accessKey : '',
            scriptName: cfg.name
        };
        if (contentMenuBridge && kind === 'register' && typeof contentMenuBridge.registerMenuCommand === 'function') {
            contentMenuBridge.registerMenuCommand(menuBridgeId, commandId, normalizedDetails, callback);
            return;
        }
        if (contentMenuBridge && kind === 'unregister' && typeof contentMenuBridge.unregisterMenuCommand === 'function') {
            contentMenuBridge.unregisterMenuCommand(menuBridgeId, commandId);
            return;
        }
        if (!pageMenuBridgeElement) return;
        pageMenuBridgeElement.dispatchEvent(new CustomEvent(
            kind === 'register' ? 'wblock-gm-menu-register' : 'wblock-gm-menu-unregister',
            {
                detail: kind === 'register'
                    ? { bridgeId: menuBridgeId, commandId, ...normalizedDetails }
                    : { bridgeId: menuBridgeId, commandId }
            }
        ));
    };

    if (pageMenuBridgeElement) {
        pageMenuBridgeElement.addEventListener('wblock-gm-menu-invoke', (event) => {
            const detail = event && event.detail ? event.detail : {};
            if (detail.bridgeId !== menuBridgeId || typeof detail.commandId !== 'string') return;
            const callback = menuCommandCallbacks.get(detail.commandId);
            if (!callback) {
                postMenuCommandResult(detail.requestId, false, 'Menu command not found');
                return;
            }
            try {
                Promise.resolve(callback())
                    .then(() => postMenuCommandResult(detail.requestId, true, ''))
                    .catch((error) => postMenuCommandResult(detail.requestId, false, error && error.message ? error.message : String(error)));
            } catch (error) {
                postMenuCommandResult(detail.requestId, false, error && error.message ? error.message : String(error));
            }
        });
    }

    const persistStorageChange = (kind, key, rawValue, onFailure) => {
        if (!key) {
            if (typeof onFailure === 'function') onFailure('Missing GM storage key');
            return;
        }
        if (isContent) {
            if (!hooks.sendMessage) {
                if (typeof onFailure === 'function') onFailure('No messaging API available for GM storage persistence');
                return;
            }
            const message = {
                action: kind === 'set' ? 'setUserScriptStorageValue' : 'deleteUserScriptStorageValue',
                scriptId: cfg.id,
                key
            };
            if (kind === 'set') message.rawValue = rawValue;
            hooks.sendMessage(message)
                .then((result) => {
                    if ((!result || result.ok === false) && typeof onFailure === 'function') {
                        onFailure((result && result.error) || 'Failed to persist GM storage change');
                    }
                })
                .catch((error) => {
                    if (typeof onFailure === 'function') onFailure(error && error.message ? error.message : String(error));
                });
            return;
        }
        if (cfg.storageBridgeKind === 'tube') {
            if (kind === 'set' && key === 'wblock.tubeCleaner.sponsorBlock') {
                try { window.postMessage({ type: 'wblock:tube-preferences', settings: JSON.parse(rawValue) }, '*'); } catch (_) {}
                return;
            }
            if (kind === 'set' && key === 'wblock.tubeCleaner.quality') {
                try { window.postMessage({ type: 'wblock:tube-preferences', quality: JSON.parse(rawValue) }, '*'); } catch (_) {}
                return;
            }
        }
        if (cfg.storageBridgeKind === 'popup') {
            if (kind === 'set') window.postMessage({ type: 'wblock:popup-blocker-storage', key, rawValue }, '*');
            return;
        }
        if (typeof onFailure === 'function') onFailure('Missing GM storage bridge identifier');
    };

    const inferResourceMimeType = (resourceName, resourceValue) => {
        const ext = String(resourceName || '').toLowerCase().match(/\.([a-z0-9]+)$/)?.[1] || '';
        const extTypes = {
            css: 'text/css', js: 'text/javascript', mjs: 'text/javascript', json: 'application/json',
            xml: 'application/xml', svg: 'image/svg+xml', png: 'image/png', jpg: 'image/jpeg',
            jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', mp3: 'audio/mpeg',
            ogg: 'audio/ogg', wav: 'audio/wav', woff2: 'font/woff2', woff: 'font/woff', ttf: 'font/ttf'
        };
        if (extTypes[ext]) return extTypes[ext];
        const trimmedValue = typeof resourceValue === 'string' ? resourceValue.trim() : '';
        if (!trimmedValue) return 'text/plain';
        if ((trimmedValue.startsWith('{') && trimmedValue.endsWith('}')) || (trimmedValue.startsWith('[') && trimmedValue.endsWith(']'))) return 'application/json';
        if (trimmedValue.startsWith('<svg')) return 'image/svg+xml';
        if (/(^|\n)\s*(?:const|let|var|function|class|export|import)\b/.test(trimmedValue) || trimmedValue.includes('=>')) return 'text/javascript';
        if (/(^|\n)\s*[@.#a-zA-Z0-9_-]+\s*\{/.test(trimmedValue) || /:\s*[^;]+;/.test(trimmedValue)) return 'text/css';
        return 'text/plain';
    };

    const decodeDataUrlText = (dataUrl) => {
        const match = String(dataUrl || '').match(/^data:([^;,]+)?(?:;charset=[^;,]+)?(;base64)?,([\s\S]*)$/i);
        if (!match) return undefined;
        const mimeType = String(match[1] || 'text/plain').toLowerCase();
        if (!(mimeType.startsWith('text/') || mimeType.includes('json') || mimeType.includes('javascript')
            || mimeType.includes('xml') || mimeType === 'image/svg+xml')) return undefined;
        try {
            if (match[2]) {
                const binary = atob(match[3] || '');
                const bytes = new Uint8Array(binary.length);
                for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
                return new TextDecoder('utf-8').decode(bytes);
            }
            return decodeURIComponent(match[3] || '');
        } catch (error) {
            wBlockWarn('[wBlock] Failed to decode data URL resource text:', error);
            return undefined;
        }
    };

    const resolveResourceValue = (resourceName) => (
        scriptResources && Object.prototype.hasOwnProperty.call(scriptResources, resourceName)
            ? scriptResources[resourceName]
            : undefined
    );

    const makeResourceURL = (resourceName) => {
        const resourceValue = resolveResourceValue(resourceName);
        if (typeof resourceValue !== 'string' || resourceValue.length === 0) return undefined;
        if (/^(data:|blob:|https?:)/i.test(resourceValue)) return resourceValue;
        return 'data:' + inferResourceMimeType(resourceName, resourceValue) + ';charset=utf-8,' + encodeURIComponent(resourceValue);
    };

    const unsafeWindow = isContent
        ? (cfg.definesUnsafeWindow ? window : undefined)
        : (() => {
            try { return typeof window.wrappedJSObject !== 'undefined' ? window.wrappedJSObject : window; }
            catch (_) { return window; }
        })();

    const legacyGM = {
        getValue(key, defaultValue) {
            try {
                return Object.prototype.hasOwnProperty.call(scriptStorageState, key)
                    ? parseStoredValue(scriptStorageState[key])
                    : defaultValue;
            } catch (e) {
                wBlockWarn('[wBlock] Failed to get value for key:', key, e);
                return defaultValue;
            }
        },
        setValue(key, value) {
            try {
                const hadValue = Object.prototype.hasOwnProperty.call(scriptStorageState, key);
                const previousRawValue = hadValue ? scriptStorageState[key] : undefined;
                const oldValue = hadValue ? parseStoredValue(previousRawValue) : undefined;
                const rawValue = serializeStoredValue(value);
                scriptStorageState[key] = rawValue;
                notifyStorageListeners(key, oldValue, value, false);
                persistStorageChange('set', key, rawValue, (error) => {
                    if (hadValue) scriptStorageState[key] = previousRawValue;
                    else delete scriptStorageState[key];
                    wBlockWarn('[wBlock] Failed to persist value for key:', key, error);
                    notifyStorageListeners(key, value, oldValue, true);
                });
            } catch (e) {
                wBlockWarn('[wBlock] Failed to save value for key:', key, e);
            }
        },
        deleteValue(key) {
            try {
                if (!Object.prototype.hasOwnProperty.call(scriptStorageState, key)) return;
                const previousRawValue = scriptStorageState[key];
                const oldValue = parseStoredValue(previousRawValue);
                delete scriptStorageState[key];
                notifyStorageListeners(key, oldValue, undefined, false);
                persistStorageChange('delete', key, undefined, (error) => {
                    scriptStorageState[key] = previousRawValue;
                    wBlockWarn('[wBlock] Failed to delete value for key:', key, error);
                    notifyStorageListeners(key, undefined, oldValue, true);
                });
            } catch (e) {
                wBlockWarn('[wBlock] Failed to delete value for key:', key, e);
            }
        },
        listValues() {
            try { return Object.keys(scriptStorageState); }
            catch (e) { wBlockWarn('[wBlock] Failed to list values:', e); return []; }
        },
        getResourceURL(resourceName) {
            const resolvedURL = makeResourceURL(resourceName);
            if (resolvedURL) return resolvedURL;
            wBlockWarn('[wBlock] Resource URL not found:', resourceName);
            return undefined;
        },
        getResourceText(resourceName) {
            const resourceValue = resolveResourceValue(resourceName);
            if (typeof resourceValue === 'string') {
                return /^data:/i.test(resourceValue) ? decodeDataUrlText(resourceValue) : resourceValue;
            }
            wBlockWarn('[wBlock] Resource not found:', resourceName);
            return undefined;
        },
        xmlhttpRequest(details) {
            if (!details || !details.url) {
                wBlockError('[wBlock] GM_xmlhttpRequest: No URL provided');
                return;
            }
            const method = (details.method || 'GET').toUpperCase();
            let completed = false;
            let timeoutId = null;
            const clearRequestTimeout = () => { if (timeoutId) { clearTimeout(timeoutId); timeoutId = null; } };
            const normalizeHeaders = (headers) => {
                if (typeof headers === 'string') return headers;
                if (!headers || typeof headers !== 'object') return '';
                return Object.entries(headers).map(([k, v]) => k + ': ' + v).join('\r\n');
            };
            const makeTypedResponseBody = (result) => {
                const responseType = String(details.responseType || 'text').trim().toLowerCase();
                if (!result || typeof result.responseBase64 !== 'string') return result ? result.response : undefined;
                const binary = atob(result.responseBase64 || '');
                const bytes = new Uint8Array(binary.length);
                for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
                if (responseType === 'arraybuffer') return bytes.buffer;
                if (responseType === 'blob') {
                    const mimeType = typeof result.responseMimeType === 'string' ? result.responseMimeType : '';
                    return typeof Blob !== 'undefined' ? new Blob([bytes.buffer], { type: mimeType }) : bytes.buffer;
                }
                return result.response;
            };
            const onResult = (result) => {
                if (completed) return;
                completed = true;
                clearRequestTimeout();
                const loaded = Number(result.responseLength || 0);
                const total = Number(result.responseTotal || loaded || 0);
                const response = {
                    status: result.status,
                    statusText: result.statusText,
                    responseHeaders: normalizeHeaders(result.responseHeaders),
                    responseText: typeof result.responseText === 'string' ? result.responseText : '',
                    response: makeTypedResponseBody(result),
                    readyState: 4,
                    loaded,
                    total,
                    lengthComputable: total > 0,
                    finalUrl: result.finalUrl || details.url,
                    responseURL: result.finalUrl || details.url
                };
                if (typeof details.onprogress === 'function') details.onprogress(response);
                if (typeof details.onreadystatechange === 'function') details.onreadystatechange(response);
                if (typeof details.onload === 'function') details.onload(response);
                if (typeof details.onloadend === 'function') details.onloadend(response);
            };
            const onFail = (errorMsg, callbackName = 'onerror') => {
                if (completed) return;
                completed = true;
                clearRequestTimeout();
                wBlockError('[wBlock] GM_xmlhttpRequest error:', errorMsg);
                const response = { error: errorMsg, statusText: errorMsg, readyState: 4 };
                if (typeof details[callbackName] === 'function') details[callbackName](response);
                else if (callbackName !== 'onerror' && typeof details.onerror === 'function') details.onerror(response);
                if (typeof details.onloadend === 'function') details.onloadend(response);
            };
            const bytesToBase64 = (bytes) => {
                let binary = '';
                for (let i = 0; i < bytes.length; i += 8192) {
                    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
                }
                return btoa(binary);
            };
            const serializeRequestBody = async (data) => {
                if (data == null) return { body: null, bodyBase64: null };
                if (typeof data === 'string') return { body: data, bodyBase64: null };
                const tag = Object.prototype.toString.call(data);
                if (tag === '[object URLSearchParams]') {
                    return { body: data.toString(), bodyBase64: null, contentType: 'application/x-www-form-urlencoded;charset=UTF-8' };
                }
                if (tag === '[object ArrayBuffer]') {
                    return { body: null, bodyBase64: bytesToBase64(new Uint8Array(data)) };
                }
                if (ArrayBuffer.isView(data)) {
                    return { body: null, bodyBase64: bytesToBase64(new Uint8Array(data.buffer, data.byteOffset, data.byteLength)) };
                }
                if ((tag === '[object Blob]' || tag === '[object File]') && typeof data.arrayBuffer === 'function') {
                    const buf = await data.arrayBuffer();
                    return { body: null, bodyBase64: bytesToBase64(new Uint8Array(buf)), contentType: data.type || '' };
                }
                return { body: String(data), bodyBase64: null };
            };
            const requestPayload = {
                scriptId: cfg.id,
                url: resolveUserscriptRequestURL(details.url),
                method,
                headers: details.headers || {},
                body: details.data || null,
                anonymous: !!details.anonymous,
                responseType: details.responseType || 'text',
                redirect: details.redirect || 'follow',
                timeout: details.timeout || 0,
                overrideMimeType: details.overrideMimeType || '',
                portName: channelNameForPort(details.portName || (details.extra && details.extra.portName) || '')
            };
            const timeoutMs = Number(details.timeout || 0);
            if (Number.isFinite(timeoutMs) && timeoutMs > 0) {
                timeoutId = setTimeout(() => onFail('GM_xmlhttpRequest timed out', 'ontimeout'), timeoutMs);
            }
            if (typeof details.onloadstart === 'function') details.onloadstart({ readyState: 1, loaded: 0, total: 0, lengthComputable: false });
            if (typeof details.onreadystatechange === 'function') details.onreadystatechange({ readyState: 1, status: 0, statusText: '', finalUrl: details.url, responseURL: details.url });

            if (isContent) {
                (async () => {
                    try {
                        if (!hooks.sendMessage) { onFail('No messaging API available'); return; }
                        const serialized = await serializeRequestBody(details.data);
                        if (completed) return;
                        const headers = Object.assign({}, requestPayload.headers);
                        if (serialized.contentType && !Object.keys(headers).some(k => k.toLowerCase() === 'content-type')) {
                            headers['Content-Type'] = serialized.contentType;
                        }
                        const result = await hooks.sendMessage({
                            action: 'gmXmlhttpRequest',
                            ...requestPayload,
                            headers,
                            body: serialized.body,
                            bodyBase64: serialized.bodyBase64
                        });
                        if (result && result.error) onFail(result.error);
                        else onResult(result);
                    } catch (error) {
                        onFail(error && error.message ? error.message : String(error));
                    }
                })();
                return { abort() { onFail('GM_xmlhttpRequest aborted', 'onabort'); } };
            }
            const pageAbort = typeof AbortController === 'function' ? new AbortController() : null;
            Promise.resolve().then(() => fetch(requestPayload.url, {
                method, headers: requestPayload.headers, body: requestPayload.body,
                mode: 'cors', credentials: requestPayload.anonymous ? 'omit' : 'same-origin',
                redirect: requestPayload.redirect, signal: pageAbort ? pageAbort.signal : undefined
            })).then(async response => onResult({
                status: response.status, statusText: response.statusText,
                responseText: await response.text(), finalUrl: response.url,
                responseHeaders: Array.from(response.headers.entries()).map(pair => pair.join(': ')).join('\r\n')
            })).catch(error => onFail(error && error.message ? error.message : String(error)));
            return { abort() { if (pageAbort) pageAbort.abort(); onFail('GM_xmlhttpRequest aborted', 'onabort'); } };
        }
    };
    legacyGM.getResourceUrl = legacyGM.getResourceURL;

    const gmRequestPromise = (details) => {
        let requestHandle = null;
        const promise = new Promise((resolve, reject) => {
            const req = Object.assign({}, details || {});
            const wrapCb = (orig, settle) => function(response) {
                try { if (typeof orig === 'function') orig.call(this, response); }
                finally { settle(response); }
            };
            req.onload = wrapCb(req.onload, resolve);
            req.onerror = wrapCb(req.onerror, reject);
            req.ontimeout = wrapCb(req.ontimeout, reject);
            req.onabort = wrapCb(req.onabort, reject);
            requestHandle = legacyGM.xmlhttpRequest(req);
        });
        promise.abort = () => { if (requestHandle && typeof requestHandle.abort === 'function') requestHandle.abort(); };
        return promise;
    };

    const GM = {
        info: {
            script: {
                name: cfg.name,
                version: cfg.version,
                description: cfg.description,
                namespace: cfg.namespace,
                updateURL: cfg.updateURL,
                downloadURL: cfg.downloadURL
            },
            scriptUpdateURL: cfg.updateURL,
            scriptDownloadURL: cfg.downloadURL,
            scriptHandler: 'wBlock Injector',
            version: '0.2.0'
        },
        log(...args) { wBlockLog(`[UserScript:${cfg.name}]`, ...args); },
        getValue(key, defaultValue) { return Promise.resolve(legacyGM.getValue(key, defaultValue)); },
        setValue(key, value) { legacyGM.setValue(key, value); return Promise.resolve(); },
        deleteValue(key) { legacyGM.deleteValue(key); return Promise.resolve(); },
        listValues() { return Promise.resolve(legacyGM.listValues()); },
        getResourceURL(resourceName) { return Promise.resolve(legacyGM.getResourceURL(resourceName)); },
        getResourceUrl(resourceName) { return Promise.resolve(legacyGM.getResourceURL(resourceName)); },
        getResourceText(resourceName) { return Promise.resolve(legacyGM.getResourceText(resourceName)); },
        xmlhttpRequest: gmRequestPromise,
        xmlHttpRequest: gmRequestPromise,
        addElement(parentOrTagName, tagNameOrAttributes, maybeAttributes) {
            try {
                let parent = null;
                let tagName = parentOrTagName;
                let attributes = tagNameOrAttributes;
                if (parentOrTagName && typeof parentOrTagName.appendChild === 'function') {
                    parent = parentOrTagName;
                    tagName = tagNameOrAttributes;
                    attributes = maybeAttributes;
                }
                const element = document.createElement(tagName);
                if (attributes) {
                    for (const [key, value] of Object.entries(attributes)) {
                        if (key === 'textContent') element.textContent = value;
                        else if (key === 'innerHTML') element.innerHTML = value;
                        else if (key !== 'parentNode') element.setAttribute(key, value);
                    }
                }
                parent = parent || (attributes && attributes.parentNode ? attributes.parentNode : (document.head || document.documentElement));
                if (parent) parent.appendChild(element);
                return element;
            } catch (e) {
                wBlockError('[wBlock] GM_addElement failed:', e);
                return null;
            }
        },
        addValueChangeListener(key, callback) {
            const listenerId = ++listenerIdCounter;
            if (!storageListeners.has(key)) storageListeners.set(key, new Map());
            storageListeners.get(key).set(listenerId, callback);
            return listenerId;
        },
        removeValueChangeListener(listenerId) {
            for (const [key, listeners] of storageListeners.entries()) {
                if (listeners.has(listenerId)) {
                    listeners.delete(listenerId);
                    if (listeners.size === 0) storageListeners.delete(key);
                    return;
                }
            }
        },
        registerMenuCommand(caption, callback, accessKey) {
            if (typeof callback !== 'function') return null;
            const menuCommandId = 'menu-' + (++listenerIdCounter);
            const options = normalizeMenuCommandOptions(accessKey);
            menuCommandCallbacks.set(menuCommandId, callback);
            publishMenuCommand('register', menuCommandId, {
                caption: typeof caption === 'string' ? caption : String(caption ?? ''),
                title: options.title,
                accessKey: options.accessKey
            }, callback);
            return menuCommandId;
        },
        unregisterMenuCommand(menuCommandId) {
            if (!menuCommandCallbacks.has(menuCommandId)) return;
            menuCommandCallbacks.delete(menuCommandId);
            publishMenuCommand('unregister', menuCommandId, {}, null);
        },
        addStyle(css) {
            try {
                const style = document.createElement('style');
                style.textContent = css;
                (document.head || document.documentElement).appendChild(style);
                return style;
            } catch (e) {
                wBlockError('[wBlock] GM.addStyle failed:', e);
                return null;
            }
        },
        setClipboard(data, _info, callback) {
            const text = typeof data === 'string' ? data : String(data ?? '');
            const finish = () => { if (typeof callback === 'function') callback(); };
            const fallbackCopy = () => {
                const textarea = document.createElement('textarea');
                textarea.value = text;
                textarea.setAttribute('readonly', 'readonly');
                textarea.style.position = 'fixed';
                textarea.style.opacity = '0';
                (document.body || document.documentElement).appendChild(textarea);
                if (typeof textarea.select === 'function') textarea.select();
                if (typeof textarea.setSelectionRange === 'function') textarea.setSelectionRange(0, text.length);
                if (typeof document.execCommand === 'function') document.execCommand('copy');
                textarea.remove();
                finish();
            };
            if (typeof navigator !== 'undefined' && navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
                return navigator.clipboard.writeText(text).then(finish).catch(() => fallbackCopy());
            }
            fallbackCopy();
            return Promise.resolve();
        },
        openInTab(url, options) {
            const newWindow = window.open(url, '_blank');
            if (!(options && options.active === false) && newWindow) newWindow.focus();
            return newWindow;
        },
        notification(options) {
            wBlockLog('[wBlock] GM_notification:', typeof options === 'string' ? options : options && options.text);
        },
        download(details, name) {
            const normalized = typeof details === 'string' ? { url: details, name } : (details || {});
            const downloadURL = normalized.url || normalized.href;
            const fileName = normalized.name || normalized.filename || name || '';
            if (!downloadURL) {
                const error = new Error('GM_download requires a URL');
                if (typeof normalized.onerror === 'function') normalized.onerror(error);
                throw error;
            }
            const clickDownloadLink = (href, revokeURL) => {
                const link = document.createElement('a');
                link.href = href;
                if (fileName) link.download = fileName;
                link.rel = 'noopener';
                link.style.display = 'none';
                (document.body || document.documentElement).appendChild(link);
                if (typeof link.click === 'function') link.click();
                link.remove();
                if (revokeURL && typeof URL !== 'undefined' && typeof URL.revokeObjectURL === 'function') {
                    setTimeout(() => URL.revokeObjectURL(href), 60000);
                }
            };
            if (typeof URL === 'undefined' || typeof URL.createObjectURL !== 'function') {
                clickDownloadLink(downloadURL, false);
                if (typeof normalized.onload === 'function') setTimeout(() => normalized.onload(), 0);
                return { abort() {} };
            }
            const request = legacyGM.xmlhttpRequest({
                method: normalized.method || 'GET',
                url: downloadURL,
                headers: normalized.headers || {},
                data: normalized.data,
                anonymous: normalized.anonymous === true,
                timeout: normalized.timeout || 0,
                responseType: 'blob',
                onloadstart: normalized.onloadstart,
                onprogress: normalized.onprogress,
                onload(response) {
                    try {
                        const body = response && response.response;
                        const blob = typeof Blob !== 'undefined' && body instanceof Blob ? body : new Blob([body || response.responseText || '']);
                        clickDownloadLink(URL.createObjectURL(blob), true);
                        if (typeof normalized.onload === 'function') normalized.onload(response);
                    } catch (error) {
                        if (typeof normalized.onerror === 'function') normalized.onerror(error);
                        else wBlockError('[wBlock] GM_download failed:', error);
                    }
                },
                onerror: normalized.onerror,
                ontimeout(response) {
                    if (typeof normalized.ontimeout === 'function') normalized.ontimeout(response);
                    else if (typeof normalized.onerror === 'function') normalized.onerror(response);
                },
                onabort: normalized.onabort
            });
            return { abort() { if (request && typeof request.abort === 'function') request.abort(); } };
        }
    };
    if (cfg.definesUnsafeWindow) GM.unsafeWindow = unsafeWindow;

    const env = {
        GM,
        GM_info: GM.info,
        GM_getValue: legacyGM.getValue,
        GM_setValue: legacyGM.setValue,
        GM_deleteValue: legacyGM.deleteValue,
        GM_listValues: legacyGM.listValues,
        GM_getResourceURL: legacyGM.getResourceURL,
        GM_getResourceUrl: legacyGM.getResourceUrl,
        GM_getResourceText: legacyGM.getResourceText,
        GM_addElement: GM.addElement,
        GM_addValueChangeListener: GM.addValueChangeListener,
        GM_removeValueChangeListener: GM.removeValueChangeListener,
        GM_addStyle: GM.addStyle,
        GM_setClipboard: GM.setClipboard,
        GM_openInTab: GM.openInTab,
        GM_notification: GM.notification,
        GM_download: GM.download,
        GM_xmlhttpRequest: legacyGM.xmlhttpRequest,
        GM_xmlHttpRequest: legacyGM.xmlhttpRequest,
        GM_registerMenuCommand: GM.registerMenuCommand,
        GM_unregisterMenuCommand: GM.unregisterMenuCommand,
        unsafeWindow
    };

    if (cfg.exposeGMGlobals && (!cfg.exposePageGlobals || (location.hostname === 'popupblocker.adguard.com' && location.pathname.endsWith('/options.html')))) {
        for (const key of Object.keys(env)) {
            if (key !== 'unsafeWindow') window[key] = env[key];
        }
    }

    if (cfg.exposePageGlobals) {
        const origOpen = window.open;
        const origAnchorClick = typeof HTMLAnchorElement !== 'undefined' && HTMLAnchorElement.prototype ? HTMLAnchorElement.prototype.click : null;
        const optionsURLs = new Set([
            'https://popupblocker.adguard.com/release/v1/options.html',
            'https://popupblocker.adguard.com/beta/v1/options.html',
            'https://popupblocker.adguard.com/options.html'
        ]);
        env.__runWindow = typeof Proxy === 'function'
            ? new Proxy(unsafeWindow, {
                get(target, prop) {
                    if (prop === 'open') {
                        return function(url, targetName, features) {
                            let opened = null;
                            try { opened = origOpen.call(target, url, targetName, features); } catch (_) {}
                            if (opened) return opened;
                            const href = typeof url === 'string' ? url : '';
                            if (optionsURLs.has(href)) {
                                window.postMessage({ type: 'wblock:popup-blocker-open-options', url: href }, '*');
                                return null;
                            }
                            if (href && origAnchorClick && typeof document !== 'undefined' && document.createElement) {
                                try {
                                    const link = document.createElement('a');
                                    link.href = href;
                                    link.target = targetName || '_blank';
                                    link.rel = 'noopener';
                                    origAnchorClick.call(link);
                                } catch (_) {}
                            }
                            return null;
                        };
                    }
                    const value = Reflect.get(target, prop, target);
                    return typeof value === 'function' && prop !== 'Proxy' && !('prototype' in value) ? value.bind(target) : value;
                },
                set(target, prop, value) { return Reflect.set(target, prop, value, target); }
            })
            : unsafeWindow;
    }

    return env;
}

const CONTENT_GM_PARAMS = [
    'GM', 'GM_info', 'GM_getValue', 'GM_setValue', 'GM_deleteValue', 'GM_listValues',
    'GM_getResourceURL', 'GM_getResourceUrl', 'GM_getResourceText', 'GM_addElement',
    'GM_addValueChangeListener', 'GM_removeValueChangeListener', 'GM_addStyle',
    'GM_setClipboard', 'GM_openInTab', 'GM_notification', 'GM_download',
    'GM_xmlhttpRequest', 'GM_xmlHttpRequest', 'GM_registerMenuCommand', 'GM_unregisterMenuCommand'
];
const CONTENT_GM_PARAMS_WITH_UNSAFE = [...CONTENT_GM_PARAMS, 'unsafeWindow'];
const PAGE_GM_RUNTIME_SRC = createGMRuntime.toString();

// Page hooks may share these playback preferences, never a general GM capability.
const TUBE_SETTINGS_KEY = 'wblock.tubeCleaner.sponsorBlock';
const TUBE_QUALITY_KEY = 'wblock.tubeCleaner.quality';
const TUBE_QUALITY_VALUES = new Set(['auto', 'hd2160', 'hd1440', 'hd1080', 'hd720', 'large', 'medium', 'small', 'tiny']);
function boundedTubeQuality(raw) {
    return typeof raw === 'string' && TUBE_QUALITY_VALUES.has(raw) ? raw : null;
}
function isTubeCleanerPageScript(script) {
    return script && script.isLocal === false
        && script.sourceURL === 'https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js'
        && /(^|\.)youtube\.com$/i.test(location.hostname) && location.protocol === 'https:'
        && (script.grant || []).every(grant => ['none', 'unsafewindow', 'gm_info', 'gm.info',
            'gm_getvalue', 'gm.getvalue', 'gm_setvalue', 'gm.setvalue'].includes(String(grant).toLowerCase()));
}
function usesPageOnlyNetwork(script) {
    const grants = (script.grant || []).map(grant => String(grant).toLowerCase());
    // Loaders such as Vencord need page globals, but their public downloads do
    // not need extension authority. Keep normal page CSP/CORS checks intact.
    return script.injectInto !== 'content' && grants.includes('unsafewindow')
        && grants.every(grant => ['none', 'unsafewindow', 'gm_info', 'gm.info', 'gm_xmlhttprequest', 'gm.xmlhttprequest'].includes(grant));
}
// AdGuard Popup Blocker patches page globals (window.open, click) and exports its
// options API there, so it must run in MAIN. Its page storage persists only bounded
// allow/silence lists, and ordinary pages may change only their own host.
const POPUP_BLOCKER_URLS = new Set(['release', 'beta'].map(channel =>
    `https://userscripts.adtidy.org/${channel}/popup-blocker/2.5/popupblocker.user.js`));
const POPUP_BLOCKER_OPTIONS_URLS = new Set([
    'https://popupblocker.adguard.com/release/v1/options.html',
    'https://popupblocker.adguard.com/beta/v1/options.html',
    'https://popupblocker.adguard.com/options.html'
]);
const POPUP_BLOCKER_ID = /^[A-Za-z0-9+/=]{1,64}$/;
function isPopupBlockerPageScript(script) {
    return script && script.isLocal === false && POPUP_BLOCKER_URLS.has(script.sourceURL)
        && (script.grant || []).every(grant => ['unsafewindow', 'gm_getvalue', 'gm_setvalue', 'gm_deletevalue',
            'gm_listvalues', 'gm_getresourceurl'].includes(String(grant).toLowerCase()));
}
function isPopupBlockerOptionsPage() {
    return location.protocol === 'https:' && location.hostname === 'popupblocker.adguard.com'
        && /\/options\.html$/.test(location.pathname || '');
}
function popupBlockerHosts(value) {
    if (typeof value !== 'string' || value.length > 65536) return null;
    return [...new Set(value.toLowerCase().split(','))].filter(host => /^[a-z0-9.-]{1,253}$/.test(host)).slice(0, 2000);
}
function popupBlockerStorage(snapshot) {
    const state = {};
    for (const key of ['allowed', 'silenced', '#id']) {
        try {
            const value = JSON.parse((snapshot || {})[key]);
            if (key === '#id' ? typeof value === 'string' && POPUP_BLOCKER_ID.test(value) : popupBlockerHosts(value)) {
                state[key] = key === '#id' ? value : popupBlockerHosts(value).join(',');
            }
        } catch (_) { /* Missing or malformed values start empty. */ }
    }
    return state;
}
function pageStorageSnapshot(script) {
    // No arbitrary stored value is exposed to the page.
    if (isTubeCleanerPageScript(script)) {
        const state = {};
        const snapshot = script.storageSnapshot || {};
        try {
            const parsed = boundedTubeSettings(JSON.parse(snapshot[TUBE_SETTINGS_KEY]));
            if (parsed) state[TUBE_SETTINGS_KEY] = JSON.stringify(parsed);
        } catch (_) { /* Fall through without SponsorBlock snapshot. */ }
        try {
            const quality = boundedTubeQuality(JSON.parse(snapshot[TUBE_QUALITY_KEY]));
            if (quality) state[TUBE_QUALITY_KEY] = JSON.stringify(quality);
        } catch (_) { /* Fall through without quality snapshot. */ }
        return state;
    }
    if (!isPopupBlockerPageScript(script)) return {};
    // Version 3 skips migrations, which would delete and rewrite every key.
    return Object.fromEntries([['ver', '3'], ...Object.entries(popupBlockerStorage(script.storageSnapshot))]
        .map(([key, value]) => [key, JSON.stringify(value)]));
}
function requiresIsolatedGM(script) {
    return !isTubeCleanerPageScript(script) && !isPopupBlockerPageScript(script) && !usesPageOnlyNetwork(script) && (script.grant || []).some(grant => {
        const name = String(grant).toLowerCase();
        return name.startsWith('gm') && name !== 'gm_info' && name !== 'gm.info';
    });
}
function boundedTubeSettings(value) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
    const keys = ['enabled', 'showNotice', 'minimumDuration', 'modes', 'excludedChannels'];
    if (Object.keys(value).some(key => !keys.includes(key))) return null;
    if (typeof value.enabled !== 'boolean' || typeof value.showNotice !== 'boolean'
        || !Number.isFinite(value.minimumDuration) || value.minimumDuration < 0 || value.minimumDuration > 86400
        || !value.modes || typeof value.modes !== 'object' || Array.isArray(value.modes)
        || !Array.isArray(value.excludedChannels) || value.excludedChannels.length > 200) return null;
    const categories = ['sponsor', 'selfpromo', 'interaction', 'intro', 'outro', 'preview', 'filler', 'music_offtopic'];
    if (Object.keys(value.modes).some(key => !categories.includes(key))) return null;
    const modes = {};
    for (const key of categories) {
        if (!['auto', 'ask', 'off'].includes(value.modes[key])) return null;
        modes[key] = value.modes[key];
    }
    if (value.excludedChannels.some(id => typeof id !== 'string' || id.length >= 200)) return null;
    return { enabled: value.enabled, showNotice: value.showNotice, minimumDuration: value.minimumDuration,
        modes, excludedChannels: value.excludedChannels.slice() };
}

let wBlockTrustedScriptPolicy = null;
let wBlockTrustedScriptPolicyChecked = false;
function assignScriptText(scriptElement, code) {
    if (!wBlockTrustedScriptPolicyChecked) {
        wBlockTrustedScriptPolicyChecked = true;
        try {
            if (typeof window !== 'undefined' && window.trustedTypes && typeof window.trustedTypes.createPolicy === 'function') {
                wBlockTrustedScriptPolicy = window.trustedTypes.createPolicy('wblock-userscripts', { createScript: s => s });
            }
        } catch (_) {
            wBlockTrustedScriptPolicy = null;
        }
    }
    scriptElement.textContent = wBlockTrustedScriptPolicy ? wBlockTrustedScriptPolicy.createScript(code) : code;
}

// Best-effort CSP nonce detection for script-tag injection on strict CSP pages
var wBlockCachedCspNonce = null;
function getCspNonce() {
    if (wBlockCachedCspNonce) return wBlockCachedCspNonce;
    try {
        const el = document.querySelector('script[nonce]');
        const nonce = el ? (el.nonce || el.getAttribute('nonce') || '') : '';
        if (nonce) {
            wBlockCachedCspNonce = nonce;
        }
        return nonce || '';
    } catch (e) {
        return '';
    }
}

// Prevent multiple executions of this entire script in the same context
if (window.wBlockUserscriptInjectorHasRun) {
    wBlockLog('[wBlock] Userscript injector already ran in this frame.');
} else {
    window.wBlockUserscriptInjectorHasRun = true;
    wBlockLog('[wBlock] Initializing Userscript Injector for this frame.');

    // Userscript execution engine
    class UserScriptEngine {
        constructor() {
            this.injectedScripts = new Set();
            this.injectingScripts = new Map();
            this.scriptInjections = new Map(); // execution key -> settled promise of its latest injection
            this.pendingScripts = []; // Scripts waiting for document to be ready
            this.messageListenerAttached = false; // Ensure listener is attached only once
            this.extensionContextAvailable = false;
            this.extensionContextUnavailableLogged = false;
            this.hadWarmStartCache = false;
            this.pageMenuBridgeElements = new Map(); // bridgeId -> script element
            this.pageFeatureBridges = new Map(); // execution key -> script element
            this.contentMenuCommandCallbacks = new Map(); // bridgeId -> Map(commandId, callback)
            this.registeredMenuCommands = new Map(); // bridgeId -> Map(commandId, descriptor)
            this.pendingMenuInvocations = new Map(); // requestId -> { resolve, timeoutId }
            this.scriptPayloadPromises = new Map(); // scriptId -> Promise<hydrated script>
            this.warmStartValidationPromises = new Map(); // script key -> native validation promise
            this.validationPrefetches = new Map(); // execution key -> { url, promise } for cold-path scripts
            this.documentStartRequestGeneration = 0;
            this.documentRootPromise = null; // earliest safe page-world injection point
            this.rydPrefetchEnabled = false;
            this.menuCommandSequence = 0;
            // Short, even steps: a failure that clears after 2 s should not
            // wait for an 8 s slot. The old 0.5/1.5/4/8 s ladder turned four
            // quick failures into a 14 s late injection (#991).
            this.userScriptRequestRetryDelays = [250, 500, 1000, 1000, 1000, 1000, 2000, 2000, 2000, 2000, 2000];
            this.pageHidden = false;
            window.addEventListener('pagehide', () => {
                this.pageHidden = true;
                this.invalidatePendingScripts();
            });
            window.addEventListener('pageshow', (event) => {
                if (!event.persisted) return;
                this.pageHidden = false;
                this.requestUserScripts();
            });
            wBlockLog('[wBlock] UserScriptEngine constructor called.');
            this.init();
        }

        init() {
            wBlockLog('[wBlock] UserScriptEngine init.');
            // Listen for response from native app before making any requests.
            // On Safari App Extensions, responses can arrive very quickly and be missed
            // if the listener isn't attached yet.
            this.setupMessageListener();
            if (!this.extensionContextAvailable) return;

            // Validate cached permissions before executing, with no native bridge privileges.
            const warmStartValidationDispatch = this.loadWarmStartScripts();
            if (warmStartValidationDispatch) {
                warmStartValidationDispatch
                    .catch(error => wBlockWarn('[wBlock] Warm-start integrity check failed:', error))
                    .finally(() => this.requestUserScripts());
            } else {
                this.requestUserScripts();
            }
        }

        invalidatePendingScripts() {
            this.pendingScripts = [];
            this.scriptPayloadPromises.clear();
            this.warmStartValidationPromises.clear();
            this.validationPrefetches.clear();
            this.injectingScripts.clear();
            this.scriptInjections.clear();
            return ++this.documentStartRequestGeneration;
        }

        invalidateDocumentStartSessionCache() {
            // Revoke privileges and every in-flight result from the previous
            // generation, then fetch one new authoritative result. Completed
            // execution keys stay intact so scripts are never hot-run twice.
            const generation = this.invalidatePendingScripts();
            this.hadWarmStartCache = true;
            this.tubeCleanerSettingsScript = null;
            this.popupBlockerScript = null;
            this.pendingPageWrites?.clear();
            this.requestUserScripts(0, generation);
        }

        waitForDocumentRoot() {
            if (document.documentElement) {
                return Promise.resolve(document.documentElement);
            }
            if (this.documentRootPromise) {
                return this.documentRootPromise;
            }

            // Safari can run a document_start content script before the parser has
            // created <html>. The engine and native request should still start now;
            // only the final <script>/<style> insertion needs to wait. Observing the
            // Document resolves at the first parser mutation, well before
            // DOMContentLoaded and before page scripts in <head> execute.
            this.documentRootPromise = new Promise((resolve) => {
                let observer = null;
                const finishIfReady = () => {
                    if (!document.documentElement) return false;
                    if (observer) observer.disconnect();
                    resolve(document.documentElement);
                    return true;
                };

                if (finishIfReady()) return;
                if (typeof MutationObserver !== 'undefined') {
                    observer = new MutationObserver(finishIfReady);
                    observer.observe(document, { childList: true });
                    finishIfReady(); // close the check/observe race
                } else {
                    document.addEventListener('DOMContentLoaded', finishIfReady, { once: true });
                }
            });
            return this.documentRootPromise;
        }

        inlinePageScriptsCanRun(useNonce = false) {
            try {
                const marker = `data-wblock-inline-${Math.random().toString(36).slice(2)}`;
                const probe = document.createElement('script');
                assignScriptText(probe, `document.documentElement.setAttribute('${marker}', '1')`);
                if (useNonce) {
                    const nonce = getCspNonce();
                    if (nonce) probe.nonce = nonce;
                }
                (document.head || document.documentElement).appendChild(probe);
                probe.remove();
                const executed = document.documentElement && document.documentElement.getAttribute(marker) === '1';
                if (document.documentElement) document.documentElement.removeAttribute(marker);
                return executed;
            } catch (_) {
                return false;
            }
        }

        waitForCspNonce(timeoutMs = 1500) {
            const currentNonce = getCspNonce();
            if (currentNonce) return Promise.resolve(currentNonce);
            return new Promise(resolve => {
                const finish = () => {
                    const nonce = getCspNonce();
                    if (!nonce) return false;
                    observer.disconnect();
                    clearTimeout(timeoutId);
                    resolve(nonce);
                    return true;
                };
                const observer = new MutationObserver(finish);
                observer.observe(document, { childList: true, subtree: true });
                const timeoutId = setTimeout(() => {
                    observer.disconnect();
                    resolve('');
                }, timeoutMs);
                finish();
            });
        }

        setupStorageBridge() {
            this.tubeCleanerSettingsScript = null;
            this.popupBlockerScript = null;
            this.lastPopupBlockerOptionsOpenAt = 0;
            this.pendingPageWrites = new Map();
            this.pageWritesFlushing = false;
            window.addEventListener('message', event => {
                if (event.source !== window || !event.data) return;
                if (event.data.type === 'wblock:popup-blocker-open-options') {
                    this.handlePopupBlockerOpenOptions(event.data);
                    return;
                }
                const write = event.data.type === 'wblock:tube-preferences' ? this.tubePreferenceWrite(event.data)
                    : event.data.type === 'wblock:popup-blocker-storage' ? this.popupBlockerWrite(event.data) : null;
                if (!write) return;
                // These values are intentionally page-writable, like localStorage.
                // Coalesce floods; the page cannot choose an action, script or identity.
                this.pendingPageWrites.set(write.key, { ...write, generation: this.documentStartRequestGeneration });
                if (!this.pageWritesFlushing) this.flushPageWrites();
            });
        }

        handlePopupBlockerOpenOptions(data) {
            const script = this.popupBlockerScript;
            if (!script || !isPopupBlockerPageScript(script)) return;
            const url = typeof data.url === 'string' ? data.url : '';
            if (!POPUP_BLOCKER_OPTIONS_URLS.has(url)) return;
            if (typeof navigator !== 'undefined' && navigator.userActivation && !navigator.userActivation.hasBeenActive) return;
            const now = Date.now();
            if (now - this.lastPopupBlockerOptionsOpenAt < 2000) return;
            this.lastPopupBlockerOptionsOpenAt = now;
            browser.runtime.sendMessage({ action: 'wblock:popupBlocker:openOptions', url }).catch(() => {});
        }

        tubePreferenceWrite(data) {
            const script = this.tubeCleanerSettingsScript;
            if (!script || !isTubeCleanerPageScript(script)) return null;
            if (Object.prototype.hasOwnProperty.call(data, 'quality') && !Object.prototype.hasOwnProperty.call(data, 'settings')) {
                const quality = boundedTubeQuality(data.quality);
                return quality ? { script, key: TUBE_QUALITY_KEY, rawValue: JSON.stringify(quality) } : null;
            }
            const settings = boundedTubeSettings(data.settings);
            return settings ? { script, key: TUBE_SETTINGS_KEY, rawValue: JSON.stringify(settings) } : null;
        }

        popupBlockerWrite(data) {
            const script = this.popupBlockerScript;
            if (!script || !isPopupBlockerPageScript(script) || typeof data.rawValue !== 'string') return null;
            let value;
            try { value = JSON.parse(data.rawValue); } catch (_) { return null; }
            const state = this.popupBlockerState;
            if (data.key === '#id') {
                // The instance ID is generated once and never replaced.
                if (state['#id'] || typeof value !== 'string' || !POPUP_BLOCKER_ID.test(value)) return null;
                state['#id'] = value;
            } else if (data.key === 'allowed' || data.key === 'silenced') {
                const hosts = popupBlockerHosts(value);
                if (!hosts) return null;
                if (isPopupBlockerOptionsPage()) {
                    state[data.key] = hosts.join(',');
                } else {
                    const host = location.hostname.toLowerCase();
                    const others = popupBlockerHosts(state[data.key] || '').filter(entry => entry !== host);
                    state[data.key] = (hosts.includes(host) ? [...others, host] : others).join(',');
                }
            } else {
                return null;
            }
            return { script, key: data.key, rawValue: JSON.stringify(state[data.key]) };
        }

        async flushPageWrites() {
            this.pageWritesFlushing = true;
            try {
                for (let next; (next = this.pendingPageWrites.values().next().value);) {
                    this.pendingPageWrites.delete(next.key);
                    if (next.generation !== this.documentStartRequestGeneration) continue;
                    try {
                        await this.sendNativeRequest('setUserScriptStorageValue', {
                            scriptId: next.script.id, key: next.key, rawValue: next.rawValue
                        });
                    } catch (_) { /* Page-local settings still work offline. */ }
                    await new Promise(resolve => setTimeout(resolve, 250));
                }
            } finally {
                this.pageWritesFlushing = false;
            }
        }

        setupMenuCommandBridge() {
            window.__wBlockMenuCommandBridge = {
                registerMenuCommand: (bridgeId, commandId, details, callback) => {
                    if (typeof callback !== 'function') return;

                    let callbacks = this.contentMenuCommandCallbacks.get(bridgeId);
                    if (!callbacks) {
                        callbacks = new Map();
                        this.contentMenuCommandCallbacks.set(bridgeId, callbacks);
                    }
                    callbacks.set(commandId, callback);
                    this.registerMenuCommandDescriptor(bridgeId, commandId, details);
                },
                unregisterMenuCommand: (bridgeId, commandId) => {
                    const callbacks = this.contentMenuCommandCallbacks.get(bridgeId);
                    if (callbacks) {
                        callbacks.delete(commandId);
                        if (callbacks.size === 0) {
                            this.contentMenuCommandCallbacks.delete(bridgeId);
                        }
                    }
                    this.unregisterMenuCommandDescriptor(bridgeId, commandId);
                }
            };
            window.__wBlockUserscriptMenuState = this.getRegisteredMenuCommands();

            window.addEventListener('pagehide', () => {
                this.pageMenuBridgeElements.clear();
                this.contentMenuCommandCallbacks.clear();
                this.registeredMenuCommands.clear();
                window.__wBlockUserscriptMenuState = [];
                this.syncMenuCommandsToBackground();
            }, { once: true });
        }

        registerMenuCommandDescriptor(bridgeId, commandId, details = {}) {
            if (typeof bridgeId !== 'string' || typeof commandId !== 'string') {
                return;
            }

            const bridgeCommands = this.registeredMenuCommands.get(bridgeId) || new Map();
            const existing = bridgeCommands.get(commandId);
            bridgeCommands.set(commandId, {
                bridgeId,
                commandId,
                caption: typeof details.caption === 'string' ? details.caption : '',
                title: typeof details.title === 'string' ? details.title : '',
                accessKey: typeof details.accessKey === 'string' ? details.accessKey : '',
                scriptName: typeof details.scriptName === 'string' ? details.scriptName : '',
                sortOrder: existing ? existing.sortOrder : (++this.menuCommandSequence)
            });
            this.registeredMenuCommands.set(bridgeId, bridgeCommands);
            this.syncMenuCommandsToBackground();
        }

        unregisterMenuCommandDescriptor(bridgeId, commandId) {
            if (typeof bridgeId !== 'string' || typeof commandId !== 'string') {
                return;
            }

            const bridgeCommands = this.registeredMenuCommands.get(bridgeId);
            if (!bridgeCommands) {
                return;
            }

            bridgeCommands.delete(commandId);
            if (bridgeCommands.size === 0) {
                this.registeredMenuCommands.delete(bridgeId);
            }
            this.syncMenuCommandsToBackground();
        }

        syncMenuCommandsToBackground() {
            const commands = this.getRegisteredMenuCommands();
            window.__wBlockUserscriptMenuState = commands;

            if (!(typeof browser !== 'undefined' && browser.runtime && browser.runtime.sendMessage)) {
                return;
            }

            browser.runtime.sendMessage({
                action: 'wblock:menu:updateFrameCommands',
                commands
            }).catch((error) => {
                wBlockWarn('[wBlock] Failed to sync menu commands to background:', error);
            });
        }

        attachPageMenuCommandBridge(scriptElement, script) {
            const bridgeId = script && script.menuBridgeId;
            if (!bridgeId || !scriptElement) {
                return;
            }

            scriptElement.setAttribute('data-wblock-menu-bridge', bridgeId);
            this.pageMenuBridgeElements.set(bridgeId, scriptElement);
            scriptElement.addEventListener('wblock-gm-menu-register', (event) => {
                const detail = event && event.detail ? event.detail : {};
                if (detail.bridgeId !== bridgeId || typeof detail.commandId !== 'string' || typeof detail.caption !== 'string') {
                    return;
                }
                this.registerMenuCommandDescriptor(bridgeId, detail.commandId, detail);
            });

            scriptElement.addEventListener('wblock-gm-menu-unregister', (event) => {
                const detail = event && event.detail ? event.detail : {};
                if (detail.bridgeId !== bridgeId || typeof detail.commandId !== 'string') {
                    return;
                }
                this.unregisterMenuCommandDescriptor(bridgeId, detail.commandId);
            });

            scriptElement.addEventListener('wblock-gm-menu-invoke-result', (event) => {
                const detail = event && event.detail ? event.detail : {};
                if (detail.bridgeId !== bridgeId || typeof detail.requestId !== 'string') {
                    return;
                }

                const pending = this.pendingMenuInvocations.get(detail.requestId);
                if (!pending) {
                    return;
                }

                this.pendingMenuInvocations.delete(detail.requestId);
                clearTimeout(pending.timeoutId);
                pending.resolve({
                    ok: detail.success !== false,
                    error: typeof detail.error === 'string' ? detail.error : ''
                });
            });
        }

        getRegisteredMenuCommands() {
            const commands = [];
            this.registeredMenuCommands.forEach((bridgeCommands) => {
                bridgeCommands.forEach((descriptor) => {
                    commands.push(descriptor);
                });
            });

            commands.sort((left, right) => left.sortOrder - right.sortOrder);
            return commands.map(({ bridgeId, commandId, caption, title, accessKey, scriptName, sortOrder }) => ({
                bridgeId,
                commandId,
                caption,
                title,
                accessKey,
                scriptName,
                sortOrder
            }));
        }

        async invokeMenuCommand(bridgeId, commandId) {
            if (typeof bridgeId !== 'string' || typeof commandId !== 'string') {
                return { ok: false, error: 'Invalid menu command request' };
            }

            const contentCallbacks = this.contentMenuCommandCallbacks.get(bridgeId);
            if (contentCallbacks && contentCallbacks.has(commandId)) {
                try {
                    await Promise.resolve(contentCallbacks.get(commandId)());
                    return { ok: true, error: '' };
                } catch (error) {
                    return {
                        ok: false,
                        error: error && error.message ? error.message : String(error)
                    };
                }
            }

            const bridgeElement = this.pageMenuBridgeElements.get(bridgeId);
            if (!bridgeElement) {
                return { ok: false, error: 'Menu command not found' };
            }

            const requestId = this.generateRequestId('gmmenuinvoke');
            return await new Promise((resolve) => {
                const timeoutId = setTimeout(() => {
                    this.pendingMenuInvocations.delete(requestId);
                    resolve({ ok: false, error: 'Menu command timed out' });
                }, 15000);

                this.pendingMenuInvocations.set(requestId, { resolve, timeoutId });
                bridgeElement.dispatchEvent(new CustomEvent('wblock-gm-menu-invoke', {
                    detail: { bridgeId, commandId, requestId }
                }));
            });
        }



        generateRequestId(prefix) {
            return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2)}`;
        }

        // Unique identifiers for popup commands and isolated runtime streams.
        // These are not authentication for messages from the page.
        generateSecret(prefix) {
            const bytes = new Uint8Array(16);
            if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') {
                crypto.getRandomValues(bytes);
            } else {
                for (let i = 0; i < bytes.length; i += 1) {
                    bytes[i] = Math.floor(Math.random() * 256);
                }
            }
            let hex = '';
            for (let i = 0; i < bytes.length; i += 1) {
                hex += bytes[i].toString(16).padStart(2, '0');
            }
            return `${prefix}-${hex}`;
        }

        async sendNativeRequest(action, payload = {}) {
            if (action === 'getUserScripts' && globalThis.__wblockFrameInitialization) {
                const initialization = globalThis.__wblockFrameInitialization;
                delete globalThis.__wblockFrameInitialization;
                const response = await initialization;
                // No reply at all is asked again below, directly.
                if (response) {
                    const hasScripts = Array.isArray(response.userScripts);
                    return {
                        userScripts: hasScripts ? response.userScripts : [],
                        error: hasScripts ? response.userScriptsError : (response.userScriptsError || response.error)
                    };
                }
            }
            const requestId = payload.requestId || this.generateRequestId(action);
            const messagePayload = { ...payload, requestId };

            if (typeof browser !== 'undefined' && browser.runtime && browser.runtime.sendMessage) {
                const reply = await browser.runtime.sendMessage({ action, ...messagePayload });
                // Safari resolves with undefined when no background listener
                // answered, as on the first page of a profile whose background
                // has not loaded yet. The background answers every request, so
                // this is a failure to retry, never an empty script list.
                if (reply === undefined) throw new Error(`[wBlock] No reply from the background: ${action}`);
                return reply;
            }

            throw new Error('[wBlock] No suitable messaging API found for native requests.');
        }

        getPreferredChunkSize() {
            // 32 KB chunks were too conservative and forced dozens of native round-trips
            // for large scripts. 512 KB keeps chunked hydration bounded without making
            // individual native messages unusually large.
            return 512 * 1024; // bytes, before base64 expansion
        }

        base64ToBytes(base64) {
            const binary = atob(base64);
            const bytes = new Uint8Array(binary.length);
            for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
            return bytes;
        }

        concatBytes(arrays) {
            const totalLength = arrays.reduce((sum, arr) => sum + arr.length, 0);
            const out = new Uint8Array(totalLength);
            let offset = 0;
            for (const arr of arrays) {
                out.set(arr, offset);
                offset += arr.length;
            }
            return out;
        }

        async fetchTextFromChunks(action, params) {
            const decoder = new TextDecoder('utf-8');
            const chunkSize = this.getPreferredChunkSize();
            const first = await this.sendNativeRequest(action, { ...params, chunkIndex: 0, chunkSize });
            if (first && first.error) throw new Error(first.error);

            const totalChunks = (first && typeof first.totalChunks === 'number') ? first.totalChunks : 1;
            if (!Number.isInteger(totalChunks) || totalChunks < 1 || totalChunks > 256) {
                throw new Error('Invalid userscript chunk response');
            }
            const payloadRevision = first && first.payloadRevision;
            if (!Number.isSafeInteger(payloadRevision) || payloadRevision < 0) {
                throw new Error('Missing userscript payload revision');
            }

            const chunks = new Array(totalChunks);
            if (!first || typeof first.chunk !== 'string') {
                throw new Error('Missing userscript chunk data');
            }
            chunks[0] = first.chunk;

            // Read remaining chunks concurrently, with six workers per transfer.
            // Responses are assembled by index regardless of completion order.
            const maxConcurrentChunkRequests = 6;
            let nextChunkIndex = 1;
            const fetchChunkWorker = async () => {
                for (;;) {
                    const i = nextChunkIndex++;
                    if (i >= totalChunks) return;
                    const resp = await this.sendNativeRequest(action, { ...params, chunkIndex: i, chunkSize, payloadRevision });
                    if (resp && resp.error) throw new Error(resp.error);
                    if (!resp || typeof resp.chunk !== 'string') {
                        throw new Error('Missing userscript chunk data');
                    }
                    chunks[i] = resp.chunk;
                }
            };
            const workerCount = Math.min(maxConcurrentChunkRequests, Math.max(0, totalChunks - 1));
            const workers = [];
            for (let w = 0; w < workerCount; w++) {
                workers.push(fetchChunkWorker());
            }
            await Promise.all(workers);

            const byteArrays = chunks.map(c => this.base64ToBytes(c));
            return decoder.decode(this.concatBytes(byteArrays));
        }

        async ensureScriptPayload(script) {
            if (script && typeof script.content === 'string' && script.content.length > 0) {
                // Hydrated payload may already include content/resources.
                if (script.resources == null && script.resourceContents != null) {
                    script.resources = script.resourceContents;
                }
                return script;
            }

            if (!script || !script.id) {
                throw new Error('Userscript descriptor missing id');
            }

            if (this.scriptPayloadPromises.has(script.id)) {
                return await this.scriptPayloadPromises.get(script.id);
            }

            const payloadPromise = (async () => {
                const chunkParams = {
                    scriptId: script.id,
                    payloadRevision: script.payloadRevision
                };
                // Native validates the page URL and revision for the first request.
                // Repeat the URL on every request so a chunk cannot cross pages.
                chunkParams.url = window.location.href;
                const content = await this.fetchTextFromChunks('getUserScriptContentChunk', chunkParams);
                const resourceNames = Array.isArray(script.resourceNames) ? script.resourceNames : [];
                const resources = {};
                for (const resourceName of resourceNames) {
                    resources[resourceName] = await this.fetchTextFromChunks('getUserScriptResourceChunk', {
                        ...chunkParams,
                        resourceName
                    });
                }

                return { ...script, content, resources };
            })();

            this.scriptPayloadPromises.set(script.id, payloadPromise);
            try {
                return await payloadPromise;
            } catch (error) {
                this.scriptPayloadPromises.delete(script.id);
                throw error;
            }
        }

        setupDocumentEventListeners() {
            if (this.documentEventsReady) return;
            this.documentEventsReady = true;
            // Listen for document ready states to inject pending scripts
            if (document.readyState !== 'complete') {
                wBlockLog('[wBlock] Waiting for document readiness.');
                
                document.addEventListener('DOMContentLoaded', () => {
                    wBlockLog('[wBlock] DOMContentLoaded event fired, retrying pending scripts.');
                    this.retryPendingScripts();
                });
                
                window.addEventListener('load', () => {
                    wBlockLog('[wBlock] Window load event fired, retrying pending scripts.');
                    this.retryPendingScripts();
                });

                if (!document.body && typeof MutationObserver !== 'undefined') {
                    const bodyObserver = new MutationObserver(() => {
                        if (!document.body) return;
                        bodyObserver.disconnect();
                        wBlockLog('[wBlock] document.body appeared, retrying pending scripts.');
                        this.retryPendingScripts();
                    });
                    bodyObserver.observe(document.documentElement || document, { childList: true, subtree: true });
                }
            } else {
                wBlockLog(`[wBlock] Document already ready (${document.readyState}), no need for event listeners.`);
            }
        }

        async retryPendingScripts() {
            if (this.pendingScripts.length === 0) {
                wBlockLog('[wBlock] No pending scripts to retry.');
                return;
            }

            wBlockLog(`[wBlock] Retrying ${this.pendingScripts.length} pending scripts...`);
            const scriptsToRetry = [...this.pendingScripts];
            this.pendingScripts = [];
            for (const script of scriptsToRetry) {
                await this.injectUserScript(script);
            }
        }
        scriptMatchesCurrentURL(script) {
            try {
                const pageURL = new URL(window.location.href);
                const host = pageURL.hostname.toLowerCase();
                if (Object.prototype.hasOwnProperty.call(script, 'allowedHosts')
                    && (!Array.isArray(script.allowedHosts) || !script.allowedHosts.some(value => {
                        const allowed = String(value).trim().toLowerCase();
                        return allowed && (host === allowed || host.endsWith('.' + allowed));
                    }))) return false;
                const disabled = Array.isArray(script.disabledHosts) ? script.disabledHosts : [];
                if (disabled.some(value => {
                    const blocked = String(value).trim().toLowerCase();
                    return blocked && (host === blocked || host.endsWith('.' + blocked));
                })) return false;

                return (Array.isArray(script.matches) ? script.matches : []).some(pattern => {
                    const match = String(pattern).match(/^([^:]+):\/\/([^/]+)(\/.*)$/);
                    if (!match) return false;
                    const scheme = match[1].toLowerCase();
                    const schemeMatches = scheme === '*'
                        ? pageURL.protocol === 'http:' || pageURL.protocol === 'https:'
                        : pageURL.protocol === scheme + ':';
                    if (!schemeMatches) return false;

                    const hostPattern = match[2].toLowerCase();
                    const hostMatches = hostPattern === '*'
                        || hostPattern === host
                        || (hostPattern.startsWith('*.')
                            && (host === hostPattern.slice(2) || host.endsWith('.' + hostPattern.slice(2))));
                    if (!hostMatches) return false;

                    const pathPattern = match[3].replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*');
                    return new RegExp('^' + pathPattern + '$').test(pageURL.pathname + pageURL.search + pageURL.hash);
                });
            } catch (_) { return false; }
        }

        isWarmStartEligible(script) {
            if (!script || script.isEnabled !== true) return false;
            if (script.runAt !== 'document-start'
                || script.noframes === true && window !== window.top) return false;
            if (script.kind === 'style') return this.isStyleWarmStartEligible(script);
            const isRemote = script.isLocal === false && /^https:\/\//i.test(script.sourceURL || '');
            // Cached page scripts retain page authority only, even after validation.
            const isPageWarmStart = script.injectInto === 'page' && (isRemote || script.isLocal === true);
            const isDarkReaderContentWarmStart = isRemote
                && script.injectInto === 'content'
                && script.sourceURL === WBLOCK_DARK_READER_URL
                && typeof script.contentDigest === 'string'
                && /^[0-9a-f]{64}$/.test(script.contentDigest);
            if (!isPageWarmStart && !isDarkReaderContentWarmStart) return false;
            if (isPageWarmStart && requiresIsolatedGM(script)) return false;
            if (typeof script.content !== 'string' || !script.content) return false;
            if (!this.scriptMatchesCurrentURL(script)) return false;
            if ((script.includes || []).length || (script.excludes || []).length || (script.excludeMatches || []).length) return false;
            if ((script.resourceNames || []).length || (script.resourceURLs || []).length
                || script.resources && Object.keys(script.resources).length
                || Object.prototype.hasOwnProperty.call(script, 'storageSnapshot')) return false;
            if (script.storageBridgeId || script.menuBridgeId || script.xhrBridgeId || script.portBridgeId) return false;
            const safeGrants = new Set(['none', 'unsafewindow', 'gm_info', 'gm.info']);
            // Content-world GM_xmlhttpRequest holds no secret; the background
            // checks each request against native policy for this script and page.
            if (usesPageOnlyNetwork(script) || isDarkReaderContentWarmStart) {
                safeGrants.add('gm_xmlhttprequest'); safeGrants.add('gm.xmlhttprequest');
            }
            const grants = Array.isArray(script.grant) ? script.grant : [];
            return grants.every(grant => safeGrants.has(String(grant).toLowerCase()));
        }

        // Cached CSS needs both a matching digest and current site permission.
        isStyleWarmStartEligible(style) {
            if (typeof style.content !== 'string' || !style.content) return false;
            if (typeof style.contentDigest !== 'string' || !/^[0-9a-f]{64}$/.test(style.contentDigest)) return false;
            if (!this.scriptMatchesCurrentURL(style)) return false;
            if ((style.includes || []).length || (style.excludes || []).length || (style.excludeMatches || []).length) return false;
            return true;
        }

        loadWarmStartScripts() {
            try {
                const raw = readWarmStartCache();
                if (!raw) return null;
                this.hadWarmStartCache = true;
                // A UTF-16 unit is at most 3 UTF-8 bytes; encode only near the limit.
                if (raw.length * 3 > WBLOCK_WARM_START_MAX_BYTES
                    && new TextEncoder().encode(raw).length > WBLOCK_WARM_START_MAX_BYTES) {
                    removeWarmStartCache();
                    this.hadWarmStartCache = false;
                    return;
                }
                const cache = JSON.parse(raw);
                const age = cache && Number.isFinite(cache.savedAt) ? Date.now() - cache.savedAt : -1;
                const readable = cache && cache.version === 1 && Array.isArray(cache.scripts);
                // The guard is plain CSS, so it needs no trust and outlives the lease.
                const darkReader = readable && cache.scripts.find(script => script && script.isEnabled === true
                    && script.sourceURL === WBLOCK_DARK_READER_URL && this.scriptMatchesCurrentURL(script));
                if (darkReader) this.showDarkReaderGuard(darkReader);
                if (!readable || age < 0 || age > WBLOCK_WARM_START_LEASE_MS) {
                    removeWarmStartCache();
                    this.hadWarmStartCache = false;
                    return;
                }
                const scripts = cache.scripts
                    .filter(script => this.isWarmStartEligible(script))
                    .slice(0, WBLOCK_WARM_START_MAX_SCRIPTS)
                    .map(script => {
                        const {
                            storageBridgeId, menuBridgeId, xhrBridgeId, portBridgeId,
                            storageSnapshot, __wblockWarmStart, ...cached
                        } = script;
                        return { ...cached, __wblockWarmStart: true };
                    });
                if (scripts.length) {
                    const validationDispatch = this.prepareWarmStartValidations(scripts);
                    this.injectUserScripts(scripts);
                    return validationDispatch;
                }
            } catch (error) {
                wBlockWarn('[wBlock] Warm-start cache rejected:', error);
                removeWarmStartCache();
                this.hadWarmStartCache = false;
            }
            return null;
        }

        // Dark Reader waits on native validation, which lands well after first
        // paint. Paint the root dark meanwhile (#973). The guard goes just before
        // Dark Reader runs, since its adapter installs its own and must not
        // measure ours, or once this load turns out not to run it.
        darkReaderFollowsSystem(script) {
            return script.followsSystem !== false
                && !String(script.content).startsWith('const __wblockDarkReaderFollowsSystemAppearance = false;');
        }

        showDarkReaderGuard(script) {
            if (window !== window.top) return;
            const followsSystem = this.darkReaderFollowsSystem(script);
            if (followsSystem && !(typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: dark)').matches)) return;
            const guard = document.createElement('style');
            // Dark Reader's own fallback, so the page looks the same once it takes over.
            guard.textContent = 'html { color-scheme: dark !important; } html, body, body :not(iframe) { background-color: #181a1b !important; border-color: #776e62 !important; color: #e8e6e3 !important; }';
            this.darkReaderGuard = guard;
            this.waitForDocumentRoot().then(root => {
                if (this.darkReaderGuard === guard) root.appendChild(guard);
            });
            setTimeout(() => this.removeDarkReaderGuard(), 3000);
        }

        removeDarkReaderGuard(script) {
            if (!this.darkReaderGuard || script && script.sourceURL !== WBLOCK_DARK_READER_URL) return;
            this.darkReaderGuard.remove();
            this.darkReaderGuard = null;
        }

        async warmStartContentDigest(content) {
            if (typeof crypto === 'undefined' || !crypto.subtle || typeof crypto.subtle.digest !== 'function') {
                return null;
            }
            const bytes = new TextEncoder().encode(content);
            const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
            return Array.from(digest, byte => byte.toString(16).padStart(2, '0')).join('');
        }

        prepareWarmStartValidations(scripts) {
            const validationDispatches = [];
            for (const script of scripts) {
                if (!this.isWarmStartEligible(script)) continue;
                const key = this.scriptExecutionKey(script);
                let markDispatched;
                const dispatched = new Promise(resolve => { markDispatched = resolve; });
                const validation = (async () => {
                    try {
                        if (script.injectInto === 'content' || script.kind === 'style') {
                            const actualDigest = await this.warmStartContentDigest(script.content);
                            if (actualDigest !== script.contentDigest) return { ok: false, error: 'userscript-integrity-mismatch' };
                        }
                        const nativeValidation = this.requestScriptValidation(script);
                        markDispatched();
                        return await nativeValidation;
                    } finally {
                        markDispatched();
                    }
                })();
                this.warmStartValidationPromises.set(key, validation);
                validationDispatches.push(dispatched);
            }
            return validationDispatches.length > 0 ? Promise.all(validationDispatches) : null;
        }

        persistWarmStartScripts(scripts) {
            try {
                if ((!scripts || scripts.length === 0) && !this.hadWarmStartCache) return;
                // Serialize and measure each script once; the cache is the
                // JSON of { version, savedAt, scripts } built from these parts.
                const savedAt = Date.now();
                const head = JSON.stringify({ version: 1, savedAt, scripts: [] }).slice(0, -2);
                const encoder = new TextEncoder();
                const parts = [];
                let bytes = encoder.encode(head).length + 2;
                for (const script of scripts) {
                    if (parts.length >= WBLOCK_WARM_START_MAX_SCRIPTS) break;
                    let part;
                    if (this.isWarmStartEligible(script)) {
                        const {
                            storageBridgeId, menuBridgeId, xhrBridgeId, portBridgeId,
                            storageSnapshot, __wblockWarmStart, ...cached
                        } = script;
                        part = JSON.stringify(cached);
                    } else if (script?.sourceURL === WBLOCK_DARK_READER_URL && script.isEnabled && script.storageSnapshot) {
                        // Site overrides require fresh native storage. Cache only enough to paint before it arrives.
                        part = JSON.stringify({
                            sourceURL: script.sourceURL, isEnabled: true, matches: script.matches,
                            followsSystem: this.darkReaderFollowsSystem(script)
                        });
                    } else continue;
                    const partBytes = encoder.encode(part).length + (parts.length > 0 ? 1 : 0);
                    if (bytes + partBytes <= WBLOCK_WARM_START_MAX_BYTES) {
                        parts.push(part);
                        bytes += partBytes;
                    }
                }
                // Every frame lands here. A page with nothing to cache keeps no
                // entry, and an unchanged cache is rewritten only to renew its
                // lease, at most once a minute.
                if (parts.length === 0) {
                    if (this.hadWarmStartCache) {
                        removeWarmStartCache();
                        this.hadWarmStartCache = false;
                    }
                    return;
                }
                const previous = readWarmStartCache();
                const scriptsJSON = parts.join(',') + ']}';
                const previousAt = previous && /^\{"version":1,"savedAt":(\d+),"scripts":\[/.exec(previous);
                if (previousAt && savedAt - previousAt[1] >= 0 && savedAt - previousAt[1] < 60 * 1000
                    && previous.length === previousAt[0].length + scriptsJSON.length
                    && previous.endsWith(scriptsJSON)) return;
                writeWarmStartCache(head + scriptsJSON);
                this.hadWarmStartCache = true;
            } catch (_) { /* page storage is optional */ }
        }

        requestUserScripts(attempt = 0, generation = this.documentStartRequestGeneration) {
            if (this.pageHidden || generation !== this.documentStartRequestGeneration) return;
            const url = window.location.href;
            wBlockLog(`[wBlock] Requesting userscripts for URL: ${url}`);

            this.sendNativeRequest('getUserScripts', {
                url,
                includeContent: true,
                // Keep ordinary scripts within one chunk-sized response. Native grants
                // document-start scripts a larger allowance so timing-critical shims arrive
                // inline (no chunked round-trips) and can run before the page's own code.
                maxInlineContentBytes: 512 * 1024
            })
                .then((response) => {
                    if (generation !== this.documentStartRequestGeneration) return;
                    if (response && response.error) {
                        throw new Error(response.error);
                    }

                    const scripts = response && response.userScripts ? response.userScripts : [];
                    this.persistWarmStartScripts(scripts);
                    if (!scripts.some(script => script && script.sourceURL === WBLOCK_DARK_READER_URL)) this.removeDarkReaderGuard();
                    this.enableReturnYouTubeDislikePrefetch(scripts);
                    if (scripts.length === 0) wBlockLog('[wBlock] No userscripts found in getUserScripts response.');
                    this.injectUserScripts(scripts, generation);
                })
                .catch((error) => {
                    this.retryUserScriptRequest(attempt, error, generation);
                });
        }

        enableReturnYouTubeDislikePrefetch(scripts) {
            if (this.rydPrefetchEnabled || typeof fetch !== 'function') return;
            const hasRYD = scripts.some((script) =>
                script && script.name === 'Return YouTube Dislike'
                    && /^https:\/\/raw\.githubusercontent\.com\/Anarios\/return-youtube-dislike\//i.test(script.sourceURL || '')
            );
            if (!hasRYD) return;

            this.rydPrefetchEnabled = true;
            const prefetchCurrentVideo = () => setTimeout(() => this.prefetchReturnYouTubeDislike(), 0);
            document.addEventListener('yt-navigate-start', prefetchCurrentVideo, true);
            this.prefetchReturnYouTubeDislike();
        }

        prefetchReturnYouTubeDislike() {
            const pageURL = new URL(window.location.href);
            if (!/(^|\.)youtube\.com$/i.test(pageURL.hostname) || pageURL.hostname === 'music.youtube.com') return;
            const videoId = pageURL.pathname.startsWith('/shorts/')
                ? pageURL.pathname.split('/')[2]
                : pageURL.searchParams.get('v');
            if (!/^[A-Za-z0-9_-]{11}$/.test(videoId || '')) return;

            const url = `https://returnyoutubedislikeapi.com/votes?videoId=${encodeURIComponent(videoId)}`;
            fetch(url).then(response => response.text()).catch(() => {});
        }

        retryUserScriptRequest(attempt, error, generation = this.documentStartRequestGeneration) {
            const delay = this.userScriptRequestRetryDelays[attempt];
            if (typeof delay !== 'number') {
                wBlockError('[wBlock] Failed to request userscripts:', error);
                return;
            }
            wBlockError(`[wBlock] Userscript request ${attempt + 1} failed, retrying in ${delay} ms:`, error);

            setTimeout(() => {
                if (generation === this.documentStartRequestGeneration) {
                    this.requestUserScripts(attempt + 1, generation);
                }
            }, delay);
        }

        setupMessageListener() {
            if (this.messageListenerAttached) {
                wBlockLog('[wBlock] Message listener already attached.');
                return;
            }
            wBlockLog('[wBlock] Setting up message listener.');

            if (typeof browser !== 'undefined' && browser.runtime && browser.runtime.onMessage) {
                wBlockLog('[wBlock] Using browser.runtime.onMessage for listening.');
                listenWhileShown(browser.runtime.onMessage, (message) => {
                    wBlockLog('[wBlock] Received message via browser.runtime.onMessage:', message);

                    if (message && message.type === 'wblock:clearDocumentStartSessionCache') {
                        this.invalidateDocumentStartSessionCache();
                        return Promise.resolve({ ok: true });
                    }

                    if (message && message.type === 'wblock:menu:invokeCommand') {
                        return this.invokeMenuCommand(message.bridgeId, message.commandId);
                    }

                    if (message && message.type === 'wblock:menu:syncState') {
                        this.syncMenuCommandsToBackground();
                        return Promise.resolve({ ok: true });
                    }

                    if (message && message.type === 'wblock:gm-port-message') {
                        // Isolated wrappers receive this directly from runtime.onMessage.
                        return Promise.resolve({ ok: true });
                    }

                    let scriptsToInject = null;
                    if (message && message.userScripts) {
                        scriptsToInject = message.userScripts;
                    } else if (message && message.payload && message.payload.userScripts) {
                        scriptsToInject = message.payload.userScripts;
                    }

                    if (scriptsToInject) {
                        wBlockLog('[wBlock] Extracted userscripts from message (browser.runtime.onMessage):', scriptsToInject);
                        this.injectUserScripts(scriptsToInject);
                    } else {
                        wBlockLog('[wBlock] No userscripts found in received message (browser.runtime.onMessage).');
                    }

                });
                this.messageListenerAttached = true;
                this.extensionContextAvailable = true;
                wBlockLog('[wBlock] browser.runtime.onMessage listener attached.');
            } else {
                if (!this.extensionContextUnavailableLogged) {
                    this.extensionContextUnavailableLogged = true;
                    wBlockWarn('[wBlock] Extension context is unavailable in this frame.');
                }
            }
        }

        injectUserScripts(userScripts, generation = this.documentStartRequestGeneration) {
            if (this.pageHidden || generation !== this.documentStartRequestGeneration) return;
            wBlockLog('[wBlock] injectUserScripts called with:', userScripts);
            if (!Array.isArray(userScripts)) {
                wBlockWarn('[wBlock] injectUserScripts called with non-array:', userScripts);
                return;
            }
            if (userScripts.length === 0) {
                wBlockLog('[wBlock] No userscripts to inject.');
                return;
            }
            const runAtPriority = { 'document-start': 0, 'document-body': 1, 'document-end': 2, 'document-idle': 3 };
            const orderedScripts = [...userScripts].sort((left, right) => {
                const leftPriority = runAtPriority[left && left.runAt] ?? 2;
                const rightPriority = runAtPriority[right && right.runAt] ?? 2;
                return leftPriority - rightPriority;
            });

            // Hydrate payloads and dispatch native execution validation for every
            // script up front. The ordered loop below still executes
            // scripts one at a time, but their native round-trips overlap instead of
            // serializing, so a queued script no longer loses the race against the
            // page's own code just because other scripts are enabled (issue #537).
            orderedScripts
                .filter(script => script && script.id)
                .forEach(script => {
                    this.ensureScriptPayload(script)
                        .then(fullScript => this.prefetchScriptValidation(fullScript))
                        .catch(error => {
                            wBlockWarn(`[wBlock] Failed to preload userscript payload for ${script.name}:`, error);
                        });
                });

            // Await each script: payload hydration and execution must preserve native order.
            const runInOrder = async () => {
                for (const script of orderedScripts) {
                    if (generation !== this.documentStartRequestGeneration) return;
                    await this.injectUserScript(script, generation);
                }
            };
            runInOrder().catch(error => wBlockWarn('[wBlock] Ordered userscript injection failed:', error));
        }

        scriptExecutionKey(script) {
            return script && script.id ? String(script.id) : String(script && script.name || '');
        }

        async injectUserScript(script, generation = this.documentStartRequestGeneration) {
            if (generation !== this.documentStartRequestGeneration) return;
            if (!script || !script.name) {
                wBlockWarn('[wBlock] Attempted to inject invalid script object:', script);
                return;
            }
            wBlockLog(`[wBlock] Processing userscript: ${script.name}`);

            const executionKey = this.scriptExecutionKey(script);
            if (this.injectedScripts.has(executionKey)) {
                this.notifyPageFeatures(executionKey, script.runtimeFeatures);
                wBlockLog(`[wBlock] Userscript ${script.name} already injected. Skipping.`);
                return;
            }
            // A copy of this script may still be in flight, usually a warm-start
            // copy waiting on native validation. Run after it, not instead of
            // it: native rejects a copy cached under an earlier native host
            // (first page after Safari starts), and this one must then run.
            const previous = this.scriptInjections.get(executionKey);
            const injection = (async () => {
                await previous;
                if (generation !== this.documentStartRequestGeneration || this.injectedScripts.has(executionKey)) return;
                await this.injectSingleScriptAsync(script, generation);
            })();
            this.scriptInjections.set(executionKey, injection.catch(() => {}));
            await injection;
        }

        requestScriptValidation(script) {
            if (!this.pendingValidations) {
                this.pendingValidations = [];
                queueMicrotask(async () => {
                    const pending = this.pendingValidations;
                    this.pendingValidations = null;
                    for (let offset = 0; offset < pending.length; offset += 256) {
                        const batch = pending.slice(offset, offset + 256);
                        try {
                            const reply = await this.sendNativeRequest('validateUserScriptExecutions', {
                                scripts: batch.map(entry => entry.request)
                            });
                            batch.forEach((entry, index) => entry.resolve(reply?.results?.[index] || { ok: false }));
                        } catch (error) {
                            batch.forEach(entry => entry.reject(error));
                        }
                    }
                });
            }
            return new Promise((resolve, reject) => this.pendingValidations.push({ resolve, reject, request: {
                scriptId: script.id,
                payloadRevision: script.payloadRevision,
                ...(typeof script.contentDigest === 'string' && script.contentDigest.length > 0
                    ? { contentDigest: script.contentDigest } : {})
            }}));
        }

        prefetchScriptValidation(script) {
            if (!script || !script.id || script.__wblockWarmStart === true) return;
            if (!Number.isSafeInteger(script.payloadRevision) || script.payloadRevision < 0) return;
            const executionKey = this.scriptExecutionKey(script);
            if (this.injectedScripts.has(executionKey)) return;
            const url = window.location.href;
            const existing = this.validationPrefetches.get(executionKey);
            if (existing && existing.url === url && existing.payloadRevision === script.payloadRevision) return;
            const promise = this.requestScriptValidation(script);
            // The outcome is consumed (or the request retried) in
            // validateScriptForExecution; never surface an unhandled rejection here.
            promise.catch(() => {});
            this.validationPrefetches.set(executionKey, { url, payloadRevision: script.payloadRevision, promise });
        }

        async validateScriptForExecution(script, generation) {
            if (!script || !script.id || !Number.isSafeInteger(script.payloadRevision) || script.payloadRevision < 0) {
                return false;
            }
            const executionKey = this.scriptExecutionKey(script);
            const warmValidation = script.__wblockWarmStart === true
                ? this.warmStartValidationPromises.get(executionKey)
                : null;
            let result;
            if (warmValidation) {
                result = await warmValidation;
            } else {
                const prefetched = this.validationPrefetches.get(executionKey);
                this.validationPrefetches.delete(executionKey);
                if (prefetched && prefetched.url === window.location.href
                    && prefetched.payloadRevision === script.payloadRevision) {
                    try {
                        result = await prefetched.promise;
                    } catch (_) {
                        result = await this.requestScriptValidation(script);
                    }
                } else {
                    result = await this.requestScriptValidation(script);
                }
            }
            if (!result || result.ok !== true) {
                if (result && result.error) wBlockLog(`[wBlock] Native execution validation rejected ${script.name}: ${result.error}`);
                // The script list changed after native sent this copy. Ask for
                // the current one, once: a copy from that request never asks again.
                if (result && result.error === 'userscript-state-changed' && script.__wblockWarmStart !== true
                    && generation === this.documentStartRequestGeneration
                    && generation !== this.stateChangeRetryGeneration) {
                    this.stateChangeRetryGeneration = generation + 1;
                    this.invalidateDocumentStartSessionCache();
                }
                return false;
            }
            return true;
        }

        async injectSingleScriptAsync(script, generation = this.documentStartRequestGeneration) {
            if (generation !== this.documentStartRequestGeneration) return;
            // Check @noframes directive - skip if in iframe
            if (script.noframes && window !== window.top) {
                wBlockLog(`[wBlock] Skipping ${script.name} in iframe due to @noframes directive`);
                return;
            }
            // Userstyles bypass the userscript machinery entirely: the payload is
            // ready-to-apply CSS, so inject a <style> element and stop.
            if (script.kind === 'style') {
                const executionKey = this.scriptExecutionKey(script);
                if (this.injectedScripts.has(executionKey) || this.injectingScripts.get(executionKey) === generation) {
                    return;
                }
                this.injectingScripts.set(executionKey, generation);
                try {
                    const fullStyle = await this.ensureScriptPayload(script);
                    if (generation !== this.documentStartRequestGeneration) return;
                    const css = typeof fullStyle.content === 'string' ? fullStyle.content : '';
                    if (css.length > 0) {
                        await this.waitForDocumentRoot();
                        if (generation !== this.documentStartRequestGeneration) return;
                        const validated = await this.validateScriptForExecution(fullStyle, generation);
                        if (generation !== this.documentStartRequestGeneration || !validated) return;
                        this.injectStyleElement(fullStyle, css);
                        if (generation === this.documentStartRequestGeneration) {
                            this.injectedScripts.add(executionKey);
                        }
                    }
                } finally {
                    if (this.injectingScripts.get(executionKey) === generation) {
                        this.injectingScripts.delete(executionKey);
                    }
                }
                return;
            }

            if (!this.shouldRunScript(script)) {
                // Add to pending scripts if it's not ready to run
                if (!this.pendingScripts.some(s => s.name === script.name)) {
                    wBlockLog(`[wBlock] Adding ${script.name} to pending scripts list.`);
                    this.pendingScripts.push(script);
                    this.setupDocumentEventListeners();
                }
                return;
            }

            const executionKey = this.scriptExecutionKey(script);
            this.injectingScripts.set(executionKey, generation);
            const warmStart = script.__wblockWarmStart === true;
            if (warmStart) {
                // The warm-start cache belongs to the page. Strip every bridge field
                // before the first await. Cached page code receives no native capability.
                delete script.storageBridgeId;
                delete script.menuBridgeId;
                delete script.xhrBridgeId;
                delete script.portBridgeId;
                delete script.storageSnapshot;
            }
            try {
                if (script.runAt === 'document-idle' && typeof requestIdleCallback === 'function') {
                    await new Promise(resolve => requestIdleCallback(resolve, { timeout: 1000 }));
                    if (generation !== this.documentStartRequestGeneration) return;
                }
                const fullScript = await this.ensureScriptPayload(script);
                if (generation !== this.documentStartRequestGeneration) return;
                if (warmStart) fullScript.storageSnapshot = {};
                if (!warmStart && fullScript.id && !fullScript.menuBridgeId) {
                    fullScript.menuBridgeId = this.generateSecret('gmmenu');
                }
                // Token used to namespace this script's GM runtime ports so other
                // page scripts cannot guess the channel name and spoof port
                // messages (see channelNameForPort in the wrapper).
                if (!warmStart && !fullScript.portBridgeId) {
                    fullScript.portBridgeId = this.generateSecret('gmport');
                }

                const injectInto = requiresIsolatedGM(fullScript) ? 'content' : (fullScript.injectInto || 'page');
                if (injectInto !== 'content') {
                    // No secret, arbitrary storage snapshot or native capability enters MAIN.
                    delete fullScript.storageBridgeId;
                    delete fullScript.xhrBridgeId;
                    delete fullScript.portBridgeId;
                }
                wBlockLog(`[wBlock] Injecting userscript: ${fullScript.name} (mode: ${injectInto})`);

                // Page-world injection requires an element parent. Start fetching
                // document-start scripts immediately, but wait only until <html>
                // exists—not until DOMContentLoaded—before appending the wrapper.
                if (injectInto !== 'content') {
                    await this.waitForDocumentRoot();
                    if (generation !== this.documentStartRequestGeneration) return;
                    if (fullScript.runAt === 'document-start' && !getCspNonce()) {
                        if (fullScript.wblockWaitForCspNonce || !this.inlinePageScriptsCanRun()) {
                            await this.waitForCspNonce();
                        }
                    }
                }

                if (generation !== this.documentStartRequestGeneration) return;
                // Cached code must obey current site permissions before it runs, too.
                const validated = await this.validateScriptForExecution(fullScript, generation);
                if (generation !== this.documentStartRequestGeneration || !validated) return;
                // Styles and scripts waiting for their run-at phase need no GM bridges.
                if (!this.scriptRuntimeReady) {
                    this.scriptRuntimeReady = true;
                    this.setupMenuCommandBridge();
                    this.setupStorageBridge();
                }
                this.removeDarkReaderGuard(fullScript);
                if (!warmStart && injectInto !== 'content' && isTubeCleanerPageScript(fullScript)) {
                    this.tubeCleanerSettingsScript = fullScript;
                }
                if (!warmStart && injectInto !== 'content' && isPopupBlockerPageScript(fullScript)) {
                    this.popupBlockerScript = fullScript;
                    this.popupBlockerState = popupBlockerStorage(fullScript.storageSnapshot);
                }
                if (injectInto === 'content') {
                    // Execute directly in content script context (CSP-safe)
                    this.injectInContentContext(fullScript);
                } else if (injectInto === 'auto') {
                    // Try page context first, fall back to content if CSP blocks
                    if (!this.tryInjectInPageContext(fullScript)) {
                        wBlockLog(`[wBlock] Page injection blocked (likely CSP), falling back to content context for ${fullScript.name}`);
                        this.injectInContentContext(fullScript);
                    }
                } else {
                    // Default: page context
                    this.injectInPageContext(fullScript);
                }

                if (generation === this.documentStartRequestGeneration) {
                    this.injectedScripts.add(executionKey);
                    wBlockLog(`[wBlock] Successfully injected and registered userscript: ${fullScript.name} at ${fullScript.runAt || 'document-end'}`);
                }
            } finally {
                if (this.injectingScripts.get(executionKey) === generation) {
                    this.injectingScripts.delete(executionKey);
                }
            }
        }

        buildGMConfig(script, isContent) {
            const exposePageGlobals = !isContent && isPopupBlockerPageScript(script);
            const grants = (script.grant || []).map(grant => String(grant).toLowerCase());
            const definesUnsafeWindow = !isContent || grants.includes('unsafewindow') || grants.every(grant => grant === 'none');
            return {
                name: script.name || 'Unknown Script',
                id: script.id || '',
                version: script.version || '1.0.0',
                description: script.description || '',
                namespace: script.namespace || 'wblock',
                updateURL: script.updateURL || '',
                downloadURL: script.downloadURL || '',
                resources: script.resources || {},
                storageSnapshot: isContent ? (script.storageSnapshot || {}) : pageStorageSnapshot(script),
                definesUnsafeWindow,
                exposeGMGlobals: isContent || exposePageGlobals,
                exposePageGlobals,
                storageBridgeKind: isContent ? 'content' : (isTubeCleanerPageScript(script) ? 'tube' : (exposePageGlobals ? 'popup' : 'none')),
                debug: WBLOCK_DEBUG_LOGGING
            };
        }

        notifyPageFeatures(executionKey, features) {
            if (!features || typeof features !== 'object') return;
            const scriptElement = this.pageFeatureBridges.get(executionKey);
            if (!scriptElement || typeof scriptElement.dispatchEvent !== 'function') return;
            scriptElement.dispatchEvent(new CustomEvent('wblock-features-update', {
                detail: JSON.stringify(features)
            }));
        }

        // Page context injection (default behavior - via <script> tag)
        injectInPageContext(script) {
            const scriptElement = document.createElement('script');
            assignScriptText(scriptElement, this.wrapUserScript(script));
            scriptElement.setAttribute('data-userscript', script.name);
            scriptElement.setAttribute('type', 'text/javascript');
            const nonce = getCspNonce();
            if (nonce) {
                scriptElement.nonce = nonce;
            }
            if (script.menuBridgeId) {
                this.attachPageMenuCommandBridge(scriptElement, script);
            }
            if (script.runtimeFeatures && typeof script.runtimeFeatures === 'object') {
                this.pageFeatureBridges.set(this.scriptExecutionKey(script), scriptElement);
            }
            (document.head || document.documentElement).appendChild(scriptElement);
            scriptElement.remove();
            wBlockLog(`[wBlock] Injected ${script.name} in page context via <script> tag`);
        }

        // Try page context, return false if CSP blocks
        tryInjectInPageContext(script) {
            if (!this.inlinePageScriptsCanRun(true)) return false;
            this.injectInPageContext(script);
            return true;
        }

        // Content script context injection (CSP-safe, runs in extension context)
        injectInContentContext(script) {
            try {
                const cfg = this.buildGMConfig(script, true);
                const env = createGMRuntime(cfg, {
                    menuBridgeId: script.menuBridgeId || '',
                    portBridgeId: script.portBridgeId || '',
                    contentMenuBridge: window.__wBlockMenuCommandBridge || null,
                    sendMessage: typeof browser !== 'undefined' && browser.runtime && browser.runtime.sendMessage
                        ? (msg) => browser.runtime.sendMessage(msg) : null,
                    listenPort: typeof browser !== 'undefined' && browser.runtime && browser.runtime.onMessage
                        ? (fn) => listenWhileShown(browser.runtime.onMessage, fn) : null
                });
                const params = cfg.definesUnsafeWindow ? CONTENT_GM_PARAMS_WITH_UNSAFE : CONTENT_GM_PARAMS;
                const executeScript = new Function(...params, `'use strict';\n${script.content}\n`);
                try {
                    executeScript(...params.map(name => env[name]));
                    wBlockLog(`[wBlock UserScript] Finished executing: ${cfg.name}`);
                } catch (error) {
                    wBlockError(`[wBlock UserScript Execution Error] in ${cfg.name}:`, error);
                    wBlockError('[wBlock UserScript Error Stack]:', error && error.stack);
                    wBlockWarn(`[wBlock] Error in userscript "${cfg.name}": ${error && error.message ? error.message : String(error)}`);
                }
                wBlockLog(`[wBlock] Injected ${script.name} in content context (CSP-safe)`);
            } catch (error) {
                wBlockError(`[wBlock] Content context execution failed for ${script.name}:`, error);
            }
        }

        // Userstyle injection: CSS applied through a <style> element. Works under any
        // CSP (style-src does not block extension-inserted inline styles in Safari
        // content-script worlds the way script-src blocks scripts) and applies before
        // first paint when injected at document_start.
        injectStyleElement(style, css) {
            const styleElement = document.createElement('style');
            styleElement.textContent = css;
            styleElement.setAttribute('data-wblock-userstyle', style.name || '');
            (document.head || document.documentElement).appendChild(styleElement);
            wBlockLog(`[wBlock] Injected userstyle ${style.name} (${css.length} chars)`);
            return styleElement;
        }

        shouldRunScript(script) {
            const runAt = script.runAt || 'document-end'; 
            const readyState = document.readyState;
            let shouldRun = false;

            wBlockLog(`[wBlock] Checking shouldRunScript for ${script.name}: runAt='${runAt}', document.readyState='${readyState}'`);

            switch (runAt) {
                case 'document-start':
                    shouldRun = true; 
                    break;
                case 'document-end':
                    shouldRun = readyState === 'interactive' || readyState === 'complete';
                    break;
                case 'document-body':
                    shouldRun = !!document.body;
                    break;
                case 'document-idle':
                    shouldRun = readyState === 'complete';
                    break;
                default:
                    wBlockWarn(`[wBlock] Unknown runAt value: '${runAt}' for script ${script.name}. Defaulting to document-end behavior.`);
                    shouldRun = readyState === 'interactive' || readyState === 'complete';
                    break;
            }
            
            if (!shouldRun) {
                wBlockLog(`[wBlock] Userscript ${script.name} will NOT run at this time (runAt: '${runAt}', readyState: '${readyState}').`);
            } else {
                wBlockLog(`[wBlock] Userscript ${script.name} WILL run at this time (runAt: '${runAt}', readyState: '${readyState}').`);
            }
            return shouldRun;
        }

        wrapUserScript(script) {
            const cfg = this.buildGMConfig(script, false);
            const exposePageGlobals = cfg.exposePageGlobals;
            return `(function() {
    const __g = (${PAGE_GM_RUNTIME_SRC})(${JSON.stringify(cfg)});
    const { GM, GM_info, GM_getValue, GM_setValue, GM_deleteValue, GM_listValues, GM_getResourceURL, GM_getResourceUrl, GM_getResourceText, GM_addElement, GM_addValueChangeListener, GM_removeValueChangeListener, GM_addStyle, GM_setClipboard, GM_openInTab, GM_notification, GM_download, GM_xmlhttpRequest, GM_xmlHttpRequest, GM_registerMenuCommand, GM_unregisterMenuCommand, unsafeWindow, __runWindow } = __g;
    var __wBlockRunUserScript = function(${exposePageGlobals ? 'window' : ''}) {
${script.content}
    };
    try {
        __wBlockRunUserScript(${exposePageGlobals ? '__runWindow' : ''});
    } catch (error) {
        console.error('[wBlock UserScript Execution Error] in', ${JSON.stringify(cfg.name)}, error);
    }
})();`;
        }
    }

    // Start native lookup immediately even when Safari runs us before the parser
    // has created <html>. waitForDocumentRoot() gates only the final DOM insertion.
    new UserScriptEngine();
}

// Ensure that if this script is injected multiple times (e.g. in iframes),
// each frame gets its own engine, but a single frame doesn't run it multiple times.
// The window.wBlockUserscriptInjectorHasRun flag handles the single-frame case.
})();
