// ==UserScript==
// @name         Cross-Site Redirect Protection
// @namespace    com.skula.wblock
// @version      0.1.3
// @description  Blocks unsolicited cross-site redirects on Safari 26.2+ while allowing normal clicks, same-site navigation, and per-site exceptions.
// @description:ar  يحظر عمليات إعادة التوجيه غير المرغوب فيها بين المواقع على Safari 26.2 والأحدث مع السماح بالنقرات العادية والتنقل داخل الموقع نفسه والاستثناءات الخاصة بكل موقع.
// @description:de  Blockiert unerwünschte websiteübergreifende Weiterleitungen ab Safari 26.2 und erlaubt gleichzeitig normale Klicks, Navigation innerhalb derselben Website sowie websitebezogene Ausnahmen.
// @description:el  Αποκλείει ανεπιθύμητες ανακατευθύνσεις μεταξύ ιστοτόπων στο Safari 26.2+ επιτρέποντας παράλληλα κανονικά κλικ, πλοήγηση στον ίδιο ιστότοπο και εξαιρέσεις ανά ιστότοπο.
// @description:es  Bloquea las redirecciones no solicitadas entre sitios en Safari 26.2+ permitiendo los clics normales, la navegación dentro del mismo sitio y las excepciones por sitio.
// @description:fa  تغییر مسیرهای ناخواسته بین وب‌سایت‌ها را در Safari 26.2 و بالاتر مسدود می‌کند و در عین حال کلیک‌های عادی، پیمایش در همان سایت و استثناهای هر سایت را مجاز می‌گذارد.
// @description:fr  Bloque les redirections intersites non sollicitées sur Safari 26.2+ tout en autorisant les clics normaux, la navigation sur le même site et les exceptions par site.
// @description:hu  Blokkolja a kéretlen webhelyek közötti átirányításokat a Safari 26.2+ verzióban, miközben engedélyezi a normál kattintásokat, az azonos webhelyen belüli navigációt és a webhelyenkénti kivételeket.
// @description:it  Blocca i reindirizzamenti cross-site indesiderati su Safari 26.2+ consentendo i clic normali, la navigazione sullo stesso sito e le eccezioni per singolo sito.
// @description:ja  Safari 26.2以降において、通常のクリック、同一サイト内のナビゲーション、およびサイトごとの例外を許可しつつ、迷惑なクロスサイトリダイレクトをブロックします。
// @description:ko  Safari 26.2 이상에서 일반 클릭, 동일 사이트 내 이동, 사이트별 예외를 허용하면서 원치 않는 교차 사이트 리디렉션을 차단합니다.
// @description:pl  Blokuje niechciane przekierowania między witrynami w Safari 26.2+, jednocześnie zezwalając na zwykłe kliknięcia, nawigację w obrębie tej samej witryny i wyjątki dla poszczególnych witryn.
// @description:pt-BR  Bloqueia redirecionamentos indesejados entre sites no Safari 26.2+, permitindo cliques normais, navegação no mesmo site e exceções por site.
// @description:ro  Blochează redirecționările nesolicitate între site-uri pe Safari 26.2+, permițând în același timp clicurile normale, navigarea pe același site și excepțiile pe site.
// @description:ru  Блокирует нежелательные межсайтовые перенаправления в Safari 26.2+, разрешая обычные клики, переходы внутри сайта и исключения для отдельных сайтов.
// @description:tr  Safari 26.2+ üzerinde normal tıklamalara, aynı site içi gezinmeye ve site bazlı istisnalara izin verirken istenmeyen siteler arası yönlendirmeleri engeller.
// @description:zh-Hans  在 Safari 26.2 及更高版本上拦截未经请求的跨站重定向，同时允许正常点击、同站导航以及按站点设置的例外。
// @description:zh-Hant  在 Safari 26.2 及以上版本上封鎖未經請求的跨站重新導向，同時允許正常點擊、同站導覽以及依網站設定的例外。
// @author       wBlock
// @homepageURL  https://github.com/0xCUB3/wBlock-userscripts
// @match        http://*/*
// @match        https://*/*
// @exclude      *://search.brave.com/go/*
// @exclude      *://www.bing.com/ck/a*
// @exclude      *://duckduckgo.com/l/*
// @exclude      *://*.duckduckgo.com/l/*
// @run-at       document-start
// @grant        none
// @downloadURL  https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/redirect-guard/dist/redirect-guard.user.js
// @updateURL    https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/redirect-guard/dist/redirect-guard.meta.js
// ==/UserScript==

(function () {
    'use strict';

    if (window.top !== window) return;
    if (!/^https?:$/.test(location.protocol)) return;

    // Skip search-engine client-side outbound bounce pages (for example Brave
    // Search's WASM URL-cloak /go/v1#<token> page) whose sole purpose is to
    // forward a clicked search result to its destination on a fresh document.
    var pageHost = location.hostname.toLowerCase();
    var pagePath = location.pathname;
    if (
        (pageHost === 'search.brave.com' && pagePath.indexOf('/go/') === 0) ||
        (pageHost === 'www.bing.com' && (pagePath === '/ck/a' || pagePath.indexOf('/ck/a/') === 0)) ||
        ((pageHost === 'duckduckgo.com' || pageHost.endsWith('.duckduckgo.com')) && pagePath.indexOf('/l/') === 0)
    ) return;

    // Requires Safari 26.2+ Navigation API. On older Safari versions, do
    // nothing instead of installing fragile window.location workarounds.
    var nav = window.navigation;
    if (!nav || typeof nav.addEventListener !== 'function') return;

    if (window.__wblockRedirectGuardInstalled) return;
    window.__wblockRedirectGuardInstalled = true;

    var STORAGE_TRUSTED_KEY = 'wblock.redirectGuard.trusted';
    var GESTURE_GRACE_MS = 1500;
    var CONFIG = { gestureGrace: GESTURE_GRACE_MS };

    // Common multi-part public suffixes so subdomain checks treat
    // sub.example.co.uk and example.co.uk as same-site without bundling the
    // full Public Suffix List.
    var MULTI_PART_SUFFIXES = {
        'co.uk': 1, 'org.uk': 1, 'ac.uk': 1, 'gov.uk': 1, 'me.uk': 1, 'net.uk': 1,
        'com.au': 1, 'net.au': 1, 'org.au': 1, 'edu.au': 1, 'gov.au': 1,
        'co.jp': 1, 'ne.jp': 1, 'or.jp': 1, 'ac.jp': 1, 'go.jp': 1,
        'co.kr': 1, 'or.kr': 1, 'go.kr': 1, 'ac.kr': 1,
        'com.br': 1, 'net.br': 1, 'org.br': 1, 'gov.br': 1,
        'com.cn': 1, 'net.cn': 1, 'org.cn': 1, 'gov.cn': 1, 'edu.cn': 1,
        'com.tw': 1, 'org.tw': 1, 'gov.tw': 1, 'edu.tw': 1,
        'com.hk': 1, 'org.hk': 1, 'gov.hk': 1, 'edu.hk': 1,
        'com.sg': 1, 'org.sg': 1, 'gov.sg': 1, 'edu.sg': 1,
        'co.nz': 1, 'org.nz': 1, 'govt.nz': 1, 'ac.nz': 1,
        'co.za': 1, 'org.za': 1, 'gov.za': 1, 'ac.za': 1,
        'com.mx': 1, 'org.mx': 1, 'gob.mx': 1, 'edu.mx': 1,
        'co.in': 1, 'net.in': 1, 'org.in': 1, 'gov.in': 1, 'ac.in': 1,
        'com.tr': 1, 'org.tr': 1, 'gov.tr': 1, 'edu.tr': 1,
        'com.pl': 1, 'net.pl': 1, 'org.pl': 1, 'gov.pl': 1,
        'com.ar': 1, 'org.ar': 1, 'gob.ar': 1,
        'com.es': 1, 'org.es': 1, 'gob.es': 1,
        'co.il': 1, 'org.il': 1, 'gov.il': 1, 'ac.il': 1,
        'com.ua': 1, 'org.ua': 1, 'gov.ua': 1,
        'com.vn': 1, 'org.vn': 1, 'gov.vn': 1,
        'co.id': 1, 'or.id': 1, 'go.id': 1, 'ac.id': 1,
        'co.th': 1, 'or.th': 1, 'go.th': 1, 'ac.th': 1,
        'com.my': 1, 'org.my': 1, 'gov.my': 1,
        'com.ph': 1, 'org.ph': 1, 'gov.ph': 1,
        'com.sa': 1, 'org.sa': 1, 'gov.sa': 1,
        'com.eg': 1, 'org.eg': 1, 'gov.eg': 1,
        'com.co': 1, 'org.co': 1, 'gov.co': 1,
        'com.pe': 1, 'org.pe': 1, 'gob.pe': 1,
        'com.pk': 1, 'org.pk': 1, 'gov.pk': 1,
        'com.ng': 1, 'org.ng': 1, 'gov.ng': 1,
        'co.ke': 1, 'or.ke': 1, 'go.ke': 1
    };

    // Pure decision reducer, proven and held to tests/rules/redirect-guard.rule.mjs.
    // Keep it self-contained; the rule test evaluates its source on its own.
    // @gdp-begin redirectGuardStep
    function redirectGuardStep(config, state, event) {
        var op = event.op, t = event.t;
        var recentGesture = state.gestureSeen && t <= state.gestureAt + config.gestureGrace;
        var shouldBlock = op === 'navigate' && event.cancelable && !state.trusted &&
            !event.sameSite && !event.traversal && !event.userInitiated &&
            !recentGesture && !state.allowOnce;
        return {
            trusted: op === 'trustSite' ? true : op === 'untrustSite' ? false : state.trusted,
            gestureSeen: op === 'gesture' ? true : state.gestureSeen,
            gestureAt: op === 'gesture' ? t : state.gestureAt,
            allowOnce: op === 'allowOnce' ? true : op === 'navigate' ? false : state.allowOnce,
            block: shouldBlock
        };
    }
    // @gdp-end

    function nowMs() {
        return Math.round(typeof performance !== 'undefined' && typeof performance.now === 'function' ? performance.now() : Date.now());
    }

    function readTrusted() {
        try { return localStorage.getItem(STORAGE_TRUSTED_KEY) === '1'; } catch (e) { return false; }
    }

    function writeTrusted(value) {
        try {
            if (value) localStorage.setItem(STORAGE_TRUSTED_KEY, '1');
            else localStorage.removeItem(STORAGE_TRUSTED_KEY);
        } catch (e) { /* ignore storage errors in restricted contexts */ }
    }

    function isIpOrLocal(host) {
        if (!host) return true;
        if (host === 'localhost' || host.indexOf(':') !== -1) return true;
        return /^\d{1,3}(?:\.\d{1,3}){3}$/.test(host);
    }

    function registrableDomain(hostname) {
        var host = String(hostname || '').toLowerCase().replace(/\.+$/, '');
        if (!host || isIpOrLocal(host)) return host;
        var parts = host.split('.');
        if (parts.length <= 2) return host;
        var lastTwo = parts[parts.length - 2] + '.' + parts[parts.length - 1];
        if (MULTI_PART_SUFFIXES[lastTwo] && parts.length >= 3) {
            return parts[parts.length - 3] + '.' + lastTwo;
        }
        return lastTwo;
    }

    function isSameSiteUrl(targetHref) {
        try {
            var dest = new URL(targetHref, location.href);
            if (dest.protocol !== 'http:' && dest.protocol !== 'https:') return true;
            var curHost = location.hostname.toLowerCase();
            var dstHost = dest.hostname.toLowerCase();
            if (curHost === dstHost) return true;
            if (isIpOrLocal(curHost) || isIpOrLocal(dstHost)) return false;
            return registrableDomain(curHost) === registrableDomain(dstHost);
        } catch (e) {
            return true;
        }
    }

    var state = {
        trusted: readTrusted(),
        gestureSeen: false,
        gestureAt: 0,
        allowOnce: false,
        block: false
    };

    function step(event) {
        state = redirectGuardStep(CONFIG, state, {
            op: event.op,
            t: nowMs(),
            sameSite: !!event.sameSite,
            traversal: !!event.traversal,
            userInitiated: !!event.userInitiated,
            cancelable: !!event.cancelable
        });
        return state;
    }

    function recordGesture(event) {
        if (!event || event.isTrusted !== true) return;
        // Clicking Dismiss on our own banner must not arm a gesture grace
        // window that lets a repeating timer redirect slip through.
        if (bannerHost && (event.target === bannerHost || (typeof bannerHost.contains === 'function' && bannerHost.contains(event.target)))) return;
        if (event.type === 'keydown') {
            var key = event.key;
            if (key !== 'Enter' && key !== ' ') return;
        } else if (event.type === 'pointerup') {
            var target = event.target;
            if (!target || typeof target.closest !== 'function' ||
                !target.closest('a[href], button, input, select, textarea, summary, [role="button"], [role="link"]')) {
                return;
            }
        }
        step({ op: 'gesture' });
    }

    ['click', 'auxclick', 'submit', 'keydown', 'pointerup'].forEach(function (type) {
        window.addEventListener(type, recordGesture, true);
    });

    // ------------------------------------------------------------------
    // Blocked-redirect notification banner (closed Shadow DOM)
    // ------------------------------------------------------------------

    var bannerHost = null;
    var bannerShadow = null;
    var pendingUrl = null;
    var blockedCount = 0;

    function dismissBanner() {
        pendingUrl = null;
        blockedCount = 0;
        if (bannerHost && bannerHost.parentNode) bannerHost.parentNode.removeChild(bannerHost);
        bannerHost = null;
        bannerShadow = null;
    }

    function proceedTo(url, trustForever) {
        if (!url) return;
        if (trustForever) {
            writeTrusted(true);
            step({ op: 'trustSite' });
        } else {
            step({ op: 'allowOnce' });
        }
        dismissBanner();
        try {
            location.assign(url);
        } catch (e) {
            location.href = url;
        }
    }

    function showBlockedBanner(url) {
        var displayHost = url;
        try { displayHost = new URL(url, location.href).hostname || url; } catch (e) {}

        if (pendingUrl === url) {
            blockedCount++;
        } else {
            pendingUrl = url;
            blockedCount = 1;
        }

        if (!bannerHost) {
            bannerHost = document.createElement('div');
            bannerHost.setAttribute('data-wblock-redirect-guard', '1');
            bannerHost.style.cssText = 'position:fixed!important;left:16px!important;right:16px!important;bottom:max(16px,env(safe-area-inset-bottom,16px))!important;z-index:2147483647!important;display:flex!important;justify-content:center!important;pointer-events:none!important;';
            bannerShadow = bannerHost.attachShadow({ mode: 'closed' });

            var style = document.createElement('style');
            style.textContent =
                ':host{all:initial}' +
                '.bar{pointer-events:auto;box-sizing:border-box;max-width:520px;width:100%;display:flex;flex-wrap:wrap;align-items:center;gap:8px 10px;padding:10px 12px;border-radius:14px;font:500 13px/1.35 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;color:#111;background:rgba(248,248,250,0.96);border:1px solid rgba(0,0,0,0.12);box-shadow:0 8px 28px rgba(0,0,0,0.18);-webkit-backdrop-filter:blur(16px);backdrop-filter:blur(16px)}' +
                '@media (prefers-color-scheme:dark){.bar{color:#f5f5f7;background:rgba(28,28,30,0.95);border-color:rgba(255,255,255,0.14)}}' +
                '.msg{flex:1 1 180px;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}' +
                '.host{font-weight:700}' +
                '.actions{display:flex;align-items:center;gap:6px;flex-shrink:0}' +
                'button{font:600 12px/1 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;border:0;border-radius:8px;padding:7px 10px;cursor:pointer;touch-action:manipulation}' +
                '.allow{background:#0a84ff;color:#fff}' +
                '.trust{background:rgba(120,120,128,0.18);color:inherit}' +
                '.close{background:transparent;color:inherit;opacity:0.7;padding:6px 8px;font-size:15px}';
            bannerShadow.appendChild(style);

            var bar = document.createElement('div');
            bar.className = 'bar';
            bar.setAttribute('role', 'status');

            var msg = document.createElement('span');
            msg.className = 'msg';
            bar.appendChild(msg);

            var actions = document.createElement('span');
            actions.className = 'actions';

            var allowBtn = document.createElement('button');
            allowBtn.type = 'button';
            allowBtn.className = 'allow';
            allowBtn.textContent = 'Allow';
            allowBtn.addEventListener('click', function () { proceedTo(pendingUrl, false); });

            var trustBtn = document.createElement('button');
            trustBtn.type = 'button';
            trustBtn.className = 'trust';
            trustBtn.textContent = 'Trust site';
            trustBtn.addEventListener('click', function () { proceedTo(pendingUrl, true); });

            var closeBtn = document.createElement('button');
            closeBtn.type = 'button';
            closeBtn.className = 'close';
            closeBtn.setAttribute('aria-label', 'Dismiss');
            closeBtn.textContent = '\u00d7';
            closeBtn.addEventListener('click', dismissBanner);

            actions.appendChild(allowBtn);
            actions.appendChild(trustBtn);
            actions.appendChild(closeBtn);
            bar.appendChild(actions);
            bannerShadow.appendChild(bar);

            var attach = function () {
                var parent = document.body || document.documentElement;
                if (parent && bannerHost && !bannerHost.parentNode) parent.appendChild(bannerHost);
            };
            if (document.body || document.documentElement) attach();
            else document.addEventListener('DOMContentLoaded', attach, { once: true });
        }

        var msgNode = bannerShadow && bannerShadow.querySelector('.msg');
        if (msgNode) {
            msgNode.textContent = '';
            msgNode.appendChild(document.createTextNode('Blocked redirect to '));
            var hostSpan = document.createElement('span');
            hostSpan.className = 'host';
            hostSpan.textContent = displayHost;
            msgNode.appendChild(hostSpan);
            if (blockedCount > 1) {
                msgNode.appendChild(document.createTextNode(' (' + blockedCount + ')'));
            }
            msgNode.title = url;
        }
    }

    // ------------------------------------------------------------------
    // Navigation API interception (Safari 26.2+)
    // ------------------------------------------------------------------

    nav.addEventListener('navigate', function (event) {
        if (!event || !event.destination || !event.destination.url) return;
        var destUrl = event.destination.url;
        var navType = event.navigationType;
        var traversal = navType === 'traverse' || navType === 'reload';
        var sameSite = isSameSiteUrl(destUrl);
        var userInitiated = !!event.userInitiated;

        var next = step({
            op: 'navigate',
            sameSite: sameSite,
            traversal: traversal,
            userInitiated: userInitiated,
            cancelable: !!event.cancelable
        });

        if (next.block) {
            event.preventDefault();
            showBlockedBanner(destUrl);
        }
    });

    // ------------------------------------------------------------------
    // Cross-site <meta http-equiv="refresh"> guard
    // ------------------------------------------------------------------

    function parseMetaRefreshUrl(content) {
        var str = String(content || '').trim();
        // HTML spec "shared declarative refresh steps": optional numeric delay,
        // delimiter (;, comma, or whitespace), optional "url=", and quoted or
        // unquoted target URL.
        var match = /^\d*(?:\.\d+)?\s*(?:[;,]\s*|\s+)(?:url\s*=\s*)?(?:"([^"]*)"|'([^']*)'|(\S+))/i.exec(str);
        if (!match) return null;
        var raw = (match[1] !== undefined ? match[1] : match[2] !== undefined ? match[2] : match[3] || '').trim();
        if (!raw) return null;
        try { return new URL(raw, location.href).href; } catch (e) { return null; }
    }

    function inspectMetaRefresh(node) {
        if (!node || node.nodeType !== 1 || node.tagName !== 'META' || !node.isConnected) return;
        var httpEquiv = node.getAttribute('http-equiv');
        if (!httpEquiv || httpEquiv.toLowerCase() !== 'refresh') return;
        var targetUrl = parseMetaRefreshUrl(node.getAttribute('content'));
        if (!targetUrl || isSameSiteUrl(targetUrl)) return;
        var next = step({
            op: 'navigate',
            sameSite: false,
            traversal: false,
            userInitiated: false,
            cancelable: true
        });
        if (next.block) {
            try { node.remove(); } catch (e) {}
            // WebKit schedules <meta http-equiv="refresh"> in NavigationScheduler
            // as soon as the element is parsed and does not cancel it when the node
            // is removed (nor fire a cancelable Navigation API event cross-origin).
            // window.stop() cancels the pending scheduled redirect.
            try { if (typeof window.stop === 'function') window.stop(); } catch (e) {}
            showBlockedBanner(targetUrl);
        }
    }

    function scanMetaRefresh(root) {
        if (!root) return;
        if (root.nodeType === 1 && root.tagName === 'META') {
            inspectMetaRefresh(root);
            return;
        }
        if (typeof root.querySelectorAll !== 'function') return;
        var metas = root.querySelectorAll('meta[http-equiv]');
        for (var i = 0; i < metas.length; i++) inspectMetaRefresh(metas[i]);
    }

    try {
        var observer = new MutationObserver(function (records) {
            for (var i = 0; i < records.length; i++) {
                var rec = records[i];
                if (rec.type === 'attributes') {
                    inspectMetaRefresh(rec.target);
                    continue;
                }
                var added = rec.addedNodes;
                for (var j = 0; j < added.length; j++) scanMetaRefresh(added[j]);
            }
        });
        // Observe `document` directly so we catch <meta http-equiv="refresh">
        // even at document-start before document.documentElement exists.
        observer.observe(document, {
            childList: true,
            subtree: true,
            attributes: true,
            attributeFilter: ['http-equiv', 'content']
        });
        scanMetaRefresh(document);
        document.addEventListener('DOMContentLoaded', function () {
            scanMetaRefresh(document);
        }, { once: true });
    } catch (e) { /* ignore */ }

    window.__wblockRedirectGuardDebug = {
        state: function () { return Object.assign({}, state, { pendingUrl: pendingUrl, blockedCount: blockedCount }); },
        registrableDomain: registrableDomain,
        isSameSiteUrl: isSameSiteUrl,
        allowPending: function () { proceedTo(pendingUrl, false); },
        trustSite: function () { proceedTo(pendingUrl, true); },
        untrustSite: function () { writeTrusted(false); step({ op: 'untrustSite' }); }
    };
})();
