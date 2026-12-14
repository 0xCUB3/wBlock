// wBlock No Autoplay controller (WebExtension content script)
(function () {
    'use strict';

    var ENABLED_KEY = 'wblock.noAutoplay.enabled.v1';
    var ALLOW_PREFIX = 'wblock.noAutoplayAllow.v1:';
    var NATIVE_MIGRATED_KEY = 'wblock.noAutoplay.nativeMigrated.v1';
    var HINT_KEY = '__wblock_no_autoplay_arm_v1';
    var NATIVE_MESSAGE_TIMEOUT_MS = 3500;

    if (typeof browser === 'undefined' || !browser.runtime || typeof browser.runtime.sendMessage !== 'function' || !browser.storage || !browser.storage.local) {
        return;
    }

    function isCloudflareChallengeLocation() {
        try {
            var host = typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '';
            var path = typeof location !== 'undefined' && typeof location.pathname === 'string' ? location.pathname : '';
            return host === 'challenges.cloudflare.com' || host.endsWith('.challenges.cloudflare.com') || path.startsWith('/cdn-cgi/challenge');
        } catch (e) {
            return false;
        }
    }

    if (isCloudflareChallengeLocation()) {
        try { localStorage.removeItem(HINT_KEY); } catch (e) {}
        return;
    }

    var cloudflareChallengeTitleRegex = /just a moment|verifying you are human|attention required|enable cookies/i;
    function isCloudflareChallengePage() {
        try {
            return cloudflareChallengeTitleRegex.test(typeof document.title === 'string' ? document.title : '')
                || (typeof document.querySelector === 'function'
                    && !!document.querySelector('script[src^="/cdn-cgi/challenge-platform"],script[src*="challenges.cloudflare.com"],#challenge-form,#challenge-stage,#challenge-runner'));
        } catch (e) {
            return false;
        }
    }

    var noAutoplayGate = globalThis.__wblockNoAutoplayGate;
    if (typeof noAutoplayGate !== 'function' || globalThis.__wblockNoAutoplayController) return;
    globalThis.__wblockNoAutoplayController = true;

    var armed = false;
    var desired = false;
    var waitingForRoot = false;
    var token = null;
    var reconcileSeq = 0;

    function readHint() {
        try { return localStorage.getItem(HINT_KEY) === '1'; } catch (e) { return false; }
    }

    function writeHint(shouldArm) {
        try {
            if (shouldArm) localStorage.setItem(HINT_KEY, '1');
            else localStorage.removeItem(HINT_KEY);
        } catch (e) {}
    }

    function makeToken() {
        try {
            var bytes = new Uint8Array(16);
            crypto.getRandomValues(bytes);
            var out = '';
            for (var i = 0; i < bytes.length; i++) out += (bytes[i] + 256).toString(16).slice(1);
            return out;
        } catch (e) {
            return String(Date.now()) + '-' + String(Math.random()).slice(2);
        }
    }

    function dispatchControl(action) {
        if (!token) return;
        try { document.dispatchEvent(new Event('wblock-no-autoplay-' + action + '-' + token)); } catch (e) {}
    }

    function injectPageGate(gateToken) {
        try {
            var parent = document.head || document.documentElement;
            if (!parent) return false;
            var el = document.createElement('script');
            el.textContent = '(' + noAutoplayGate.toString() + ')(' + JSON.stringify(gateToken) + ');';
            el.setAttribute('type', 'text/javascript');
            var nonceEl = document.querySelector('script[nonce]');
            var nonce = nonceEl ? (nonceEl.nonce || nonceEl.getAttribute('nonce') || '') : '';
            if (nonce) el.nonce = nonce;
            parent.appendChild(el);
            el.remove();
            return !!(document.documentElement && document.documentElement.getAttribute('data-wblock-no-autoplay-gate') === '1');
        } catch (e) {
            return false;
        }
    }

    function armNow() {
        if (armed) {
            dispatchControl('enable');
            return;
        }
        token = makeToken();
        if (!injectPageGate(token)) {
            noAutoplayGate(token);
            try {
                browser.runtime.sendMessage({ action: 'wblock:noAutoplay:injectGate', token: token })
                    .then(function () { dispatchControl(desired ? 'enable' : 'disable'); })
                    .catch(function () {});
            } catch (e) {}
        }
        armed = true;
    }

    function ensureArmed() {
        if (armed) { dispatchControl('enable'); return; }
        if (document.head || document.documentElement) { armNow(); return; }
        if (waitingForRoot) return;
        waitingForRoot = true;
        try {
            var rootObserver = new MutationObserver(function () {
                if (!document.documentElement) return;
                rootObserver.disconnect();
                waitingForRoot = false;
                if (desired && !armed) armNow();
            });
            rootObserver.observe(document, { childList: true });
        } catch (e) {
            waitingForRoot = false;
            armNow();
        }
    }

    function sendNative(message) {
        return new Promise(function (resolve) {
            var timer = setTimeout(function () { resolve(null); }, NATIVE_MESSAGE_TIMEOUT_MS);
            Promise.resolve(browser.runtime.sendMessage(message)).then(
                function (value) { clearTimeout(timer); resolve(value); },
                function () { clearTimeout(timer); resolve(null); }
            );
        });
    }

    async function computeShouldArm() {
        var host = location.hostname;
        if (!host || isCloudflareChallengePage()) return false;
        var allowKey = ALLOW_PREFIX + host;
        var stored = await browser.storage.local.get([NATIVE_MIGRATED_KEY, ENABLED_KEY, allowKey]);
        var hasLegacyEnabled = !!(stored && Object.prototype.hasOwnProperty.call(stored, ENABLED_KEY));
        var legacyAllowed = !!(stored && stored[allowKey] === true);
        var migrated = !!(stored && stored[NATIVE_MIGRATED_KEY] === true);
        var nativeResp = await sendNative({ action: 'wblock:noAutoplay:getState', host: host });
        var native = nativeResp && typeof nativeResp.enabled === 'boolean' && typeof nativeResp.siteAllowed === 'boolean' ? nativeResp : null;

        var enabled, siteAllowed;
        if (!migrated && hasLegacyEnabled) {
            enabled = stored[ENABLED_KEY] === true;
            siteAllowed = legacyAllowed || !!(native && native.siteAllowed === true);
        } else if (native) {
            enabled = native.enabled === true;
            siteAllowed = native.siteAllowed === true;
        } else {
            enabled = !!(stored && stored[ENABLED_KEY] === true);
            siteAllowed = legacyAllowed;
        }
        if (!enabled || siteAllowed) return false;
        var siteResp = await sendNative({ action: 'wblock:getSiteDisabledState', host: host });
        var siteDisabled = siteResp && siteResp.ok === true && typeof siteResp.disabled === 'boolean' ? siteResp.disabled : null;
        return siteDisabled === false;
    }

    async function reconcile() {
        var seq = ++reconcileSeq;
        var shouldArm = false;
        try { shouldArm = await computeShouldArm(); } catch (e) { shouldArm = false; }
        if (seq !== reconcileSeq) return;
        writeHint(shouldArm);
        desired = shouldArm;
        if (shouldArm) ensureArmed();
        else if (armed) dispatchControl('disable');
    }

    if (readHint()) {
        desired = true;
        ensureArmed();
    }
    reconcile();

    try {
        document.addEventListener('visibilitychange', function (event) {
            if (event && event.isTrusted && document.visibilityState === 'visible') reconcile();
        });
        window.addEventListener('pageshow', function (event) {
            if (event && event.isTrusted && event.persisted) reconcile();
        });
    } catch (e) {}

    try {
        const listenWhileShown = (event, listener) => {
            event.addListener(listener);
            window.addEventListener('pagehide', (e) => { if (e && e.isTrusted) event.removeListener(listener); });
            window.addEventListener('pageshow', (e) => { if (e && e.isTrusted && e.persisted) event.addListener(listener); });
        };
        listenWhileShown(browser.storage.onChanged, function (changes, area) {
            if (area !== 'local') return;
            if ((NATIVE_MIGRATED_KEY in changes) || (ENABLED_KEY in changes) || ((ALLOW_PREFIX + location.hostname) in changes)) {
                reconcile();
            }
        });
    } catch (e) {}
})();
