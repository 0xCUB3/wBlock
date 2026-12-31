(function (browser) {
  'use strict';

  const MessageType = { InitContentScript: "InitContentScript" };
  if (!browser || !browser.runtime || !browser.runtime.sendMessage) return;

  const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

  // Bail out on Cloudflare managed-challenge and Turnstile frames (#476).
  let cloudflareChallengeContext = false;
  const cloudflareChallengeTitleRegex = /just a moment|verifying you are human|attention required|enable cookies/i;
  const markCloudflareChallenge = () => {
    if (cloudflareChallengeContext) return;
    cloudflareChallengeContext = true;
    console.info("[wBlock] Cloudflare challenge context detected — skipping content script.");
  };
  const isCloudflareChallengeFrameNow = () => {
    try {
      const host = typeof window.location?.hostname === "string" ? window.location.hostname : "";
      const path = typeof window.location?.pathname === "string" ? window.location.pathname : "";
      return host === "challenges.cloudflare.com" || host.endsWith(".challenges.cloudflare.com") || path.startsWith("/cdn-cgi/challenge");
    } catch (_) {
      return false;
    }
  };
  if (isCloudflareChallengeFrameNow()) {
    markCloudflareChallenge();
    return;
  }
  const isCloudflareChallenge = (checkMarkup = false) => {
    if (!cloudflareChallengeContext && (isCloudflareChallengeFrameNow()
      || cloudflareChallengeTitleRegex.test(document.title || "")
      || (checkMarkup && document.querySelector('#challenge-form,#challenge-stage,#challenge-runner')))) {
      markCloudflareChallenge();
    }
    return cloudflareChallengeContext;
  };

  const SCRIPTLET_RETRY_DELAYS_MS = [0, 50, 150, 400, 1000, 2500];
  const MAIN_PROCEDURAL_RE = /"type"\s*:\s*"matches-(?:prop|property)"/;
  const retryBackgroundInjection = async (action, key, items, updateItems) => {
    for (const delay of SCRIPTLET_RETRY_DELAYS_MS) {
      if (delay) await sleep(delay);
      const response = await browser.runtime.sendMessage({ action, [key]: items }).catch(() => null);
      if (response?.injected) return;
      if (updateItems) items = updateItems(response, items);
    }
  };
  let pageStyleApplied = false;
  const requestFrameStyles = async () => {
    for (const delay of SCRIPTLET_RETRY_DELAYS_MS) {
      if (delay) await sleep(delay);
      if (frameStylesApplied() || isCloudflareChallenge(true)) return true;
      const response = await browser.runtime.sendMessage({ action: 'wblock:restoreFrameStyles' }).catch(() => null);
      if (response?.restored || response?.state === 'empty' || response?.state === 'inactive') return true;
    }
    if (document.visibilityState && document.visibilityState !== 'visible') {
      const onVisible = event => {
        if (!event || !event.isTrusted || document.visibilityState !== 'visible') return;
        document.removeEventListener('visibilitychange', onVisible);
        void restoreFrameStyles();
      };
      document.addEventListener('visibilitychange', onVisible);
    }
    return false;
  };
  const splitBlankStyleRule = raw => {
    if (typeof raw !== 'string') return null;
    const text = raw.trim();
    const firstOpen = text.indexOf('{');
    const lastClose = text.lastIndexOf('}');
    if (firstOpen <= 0 || lastClose <= firstOpen) return null;
    const head = text.slice(0, firstOpen).trim();
    const body = text.slice(firstOpen + 1, lastClose).trim();
    if (head.startsWith('@')) {
      const inner = splitBlankStyleRule(body);
      return inner ? { ...inner, prefix: `${head} { ${inner.prefix}`, suffix: `${inner.suffix} }` } : null;
    }
    const pseudoMatch = head.match(/^(.*?)(::[a-z-]+(?:\([^)]*\))?)$/i);
    const selector = (pseudoMatch ? pseudoMatch[1] : head).trim();
    const pseudo = pseudoMatch ? pseudoMatch[2] : '';
    return selector && body ? { prefix: '', suffix: '', selector, pseudo, decl: body } : null;
  };
  // Blank frames cannot receive insertCSS (WebKit bug 296702). Match selectors
  // inside the isolated world and only emit an attribute-keyed style once an
  // element actually matches, keeping raw user selectors out of the DOM.
  const applyBlankFrameRules = (selectors, styles) => {
    const rules = [
      ...styles.map(splitBlankStyleRule).filter(Boolean),
      ...selectors.filter(s => typeof s === 'string' && s.trim()).map(selector => ({
        prefix: '', suffix: '', selector: selector.trim(), pseudo: '', decl: 'display: none !important;'
      }))
    ];
    if (rules.length === 0) return;
    let styleEl = null;
    let scheduled = false;
    const emitted = new Set();
    const sync = () => {
      scheduled = false;
      const host = document.head || document.documentElement;
      if (!host) return;
      let cssChanged = false;
      for (let i = 0; i < rules.length; i += 1) {
        const attr = `data-wblock-r-${i}`;
        let matched = [];
        try { matched = document.querySelectorAll(rules[i].selector); } catch (_) { continue; }
        for (let j = 0; j < matched.length; j += 1) {
          if (typeof matched[j].setAttribute === 'function' && matched[j].getAttribute?.(attr) !== '1') {
            matched[j].setAttribute(attr, '1');
          }
        }
        if (matched.length > 0 && !emitted.has(i)) {
          emitted.add(i);
          cssChanged = true;
        }
      }
      if (!cssChanged) return;
      if (!styleEl) {
        styleEl = document.createElement('style');
        styleEl.setAttribute('type', 'text/css');
        host.appendChild(styleEl);
        pageStyleApplied = true;
      }
      styleEl.textContent = [...emitted].map(i => {
        const r = rules[i];
        return `${r.prefix}[data-wblock-r-${i}="1"]${r.pseudo} { ${r.decl} }${r.suffix}`;
      }).join('\n');
    };
    const schedule = () => {
      if (scheduled) return;
      scheduled = true;
      if (typeof requestAnimationFrame === 'function') requestAnimationFrame(sync);
      else setTimeout(sync, 16);
    };
    const hasAddedElement = records => records.some(r => {
      for (let i = 0, len = r.addedNodes?.length || 0; i < len; i += 1) {
        if (r.addedNodes[i].nodeType === 1 && r.addedNodes[i] !== styleEl) return true;
      }
      return false;
    });
    sync();
    if (typeof MutationObserver === 'function' && (document.documentElement || document)) {
      new MutationObserver(records => { if (hasAddedElement(records)) schedule(); })
        .observe(document.documentElement || document, { childList: true, subtree: true });
    }
  };
  const applyConfiguration = configuration => {
    try {
      const isHttp = location.protocol.startsWith('http');
      const isTopFrame = window.top === window;
      const selectors = configuration.css || [];
      const styles = configuration.styles || [];
      if (selectors.length > 0 || styles.length > 0) {
        if (isHttp && isTopFrame) void requestFrameStyles();
        else applyBlankFrameRules(selectors, styles);
      }
      const procedural = configuration.procedural || [];
      if (procedural.length > 0) {
        const isolated = [];
        const main = [];
        for (const rule of procedural) (MAIN_PROCEDURAL_RE.test(rule) ? main : isolated).push(rule);
        const hasLocal = typeof window.wbeProcedural?.apply === 'function';
        if (hasLocal && isolated.length > 0) window.wbeProcedural.apply(isolated);
        const pendingProcedural = hasLocal ? main : procedural;
        if (pendingProcedural.length > 0 && isHttp) {
          void retryBackgroundInjection('wblock:injectProcedural', 'procedural', pendingProcedural);
        }
      }
      const scriptlets = configuration.scriptlets || [];
      if (scriptlets.length > 0 && isHttp) {
        void retryBackgroundInjection(
          'wblock:injectScriptlets',
          'scriptlets',
          scriptlets,
          (response, current) => (Array.isArray(response?.failedScriptlets) ? response.failedScriptlets : current)
        );
      }
    } catch (error) {
      console.error(`[wBlock] Failed to apply configuration in content script: ${(error && error.stack) || error}`);
    }
  };
  let initializationStatePromise;
  const INIT_RETRY_DELAYS_MS = [250, 1000, 3000, 6000];
  const stateFromInitResponse = response => Promise.resolve(
    response?.state === "error"
    || !(response && typeof response.disabled === "boolean" && typeof response.paused === "boolean")
    || response.disabled
    || response.paused
  );
  const main = async () => {
    if (isCloudflareChallenge()) return;
    const message = { type: MessageType.InitContentScript, includeUserScripts: false, origin: window.origin };
    const requestInitialization = async () => {
      for (let attempt = 0; ; attempt += 1) {
        const response = await browser.runtime.sendMessage(message).catch(error => ({
          type: MessageType.InitContentScript,
          state: "error",
          error: String(error?.message || error)
        }));
        if (response?.state !== "error" || attempt >= INIT_RETRY_DELAYS_MS.length || isCloudflareChallenge()) {
          return response;
        }
        await sleep(INIT_RETRY_DELAYS_MS[attempt]);
      }
    };
    const configPromise = requestInitialization();
    initializationStatePromise = configPromise.then(stateFromInitResponse);
    const response = await configPromise;
    if (response?.userScriptsActive !== false && !window.wBlockUserscriptInjectorHasRun && /^https?:$/.test(location.protocol) && !isCloudflareChallenge()) {
      void (async () => {
        for (const delay of [0, 150, 500, 1500]) {
          if (delay) await sleep(delay);
          if (window.wBlockUserscriptInjectorHasRun || isCloudflareChallenge()) return;
          const reply = await browser.runtime.sendMessage({ action: "wblock:ensureUserscriptInjector" }).catch(() => null);
          if (reply?.injected === true || reply?.active === false) return;
        }
      })();
    }
    if (await initializationStatePromise) {
      if (window.top === window && (response?.disabled === true || response?.paused === true)) {
        try { localStorage.removeItem('__wblock_scriptlets_v1'); } catch (_) {}
      }
      return;
    }
    if (window.top === window && /(^|\.)youtube\.com$/.test(window.location.hostname) && window.location.hostname !== 'music.youtube.com') {
      const requestQuality = () => { void browser.runtime.sendMessage({ action: 'wblock:youtubeQuality' }).catch(() => {}); };
      document.addEventListener('playing', event => { if (event.target.matches?.('video.html5-main-video')) requestQuality(); }, true);
      document.addEventListener('yt-navigate-finish', requestQuality);
      if (document.querySelector('video.html5-main-video')?.readyState >= 2) requestQuality();
      keepTabUnderlineAligned();
    }
    if (response?.payload && !isCloudflareChallenge(true)) applyConfiguration(response.payload);
  };
  // YouTube still counts a tab that a filter hides, such as Shorts, when it
  // places the line under the selected channel tab (#1306).
  const keepTabUnderlineAligned = () => {
    if (typeof ResizeObserver !== 'function') return;
    const align = group => {
      const slider = group.querySelector('.tabGroupShapeSlider');
      const tabs = [...group.querySelectorAll('[role="tab"]')];
      const selected = tabs.find(tab => tab.getAttribute('aria-selected') === 'true');
      if (!slider || !selected?.offsetWidth || tabs.every(tab => tab.offsetWidth)) return;
      const transform = `translateX(${selected.offsetLeft - slider.offsetLeft - (selected.parentElement?.scrollLeft || 0)}px)`;
      const width = `${selected.offsetWidth}px`;
      if (slider.style.transform !== transform) slider.style.transform = transform;
      if (slider.style.width !== width) slider.style.width = width;
    };
    const resizes = new ResizeObserver(entries => {
      for (const group of new Set(entries.map(entry => entry.target.closest('yt-tab-group-shape')))) if (group) align(group);
    });
    const changes = new MutationObserver(records => {
      for (const group of new Set(records.map(record => record.target.closest('yt-tab-group-shape')))) if (group) align(group);
    });
    const watch = () => {
      for (const group of document.querySelectorAll('yt-tab-group-shape')) {
        changes.observe(group, { attributes: true, subtree: true, attributeFilter: ['style', 'aria-selected'] });
        for (const tab of group.querySelectorAll('[role="tab"]')) resizes.observe(tab);
      }
    };
    document.addEventListener('yt-navigate-finish', watch);
    watch();
  };
  // Pauses YouTube once the time picked in the popup is up (#1305). The deadline
  // is kept for the tab, so a reload does not cancel it.
  const createSleepTimer = () => {
    const KEY = 'wblock.sleepTimer.v1';
    const HOLD_MS = 15000;
    let deadline = 0, holdUntil = 0, timeout;
    const set = value => {
      deadline = value;
      clearTimeout(timeout);
      if (value) timeout = setTimeout(check, Math.max(0, value - Date.now()));
      try {
        if (value) sessionStorage.setItem(KEY, String(value));
        else sessionStorage.removeItem(KEY);
      } catch (_) {}
    };
    const check = () => {
      if (!deadline || Date.now() < deadline) return;
      set(0);
      holdUntil = Date.now() + HOLD_MS;
      for (const media of document.querySelectorAll('video, audio')) media.pause();
    };
    // Safari may delay timers in background tabs, but playing media keeps reporting its time.
    document.addEventListener('timeupdate', check, true);
    // The next video can start on its own just after the pause.
    document.addEventListener('playing', event => {
      if (Date.now() < holdUntil && navigator.userActivation?.isActive === false) event.target.pause?.();
    }, true);
    let saved = 0;
    try { saved = Number(sessionStorage.getItem(KEY)) || 0; } catch (_) {}
    if (saved) set(saved > Date.now() ? saved : 0);
    return minutes => {
      if (Number.isFinite(minutes)) {
        holdUntil = 0;
        set(minutes > 0 ? Date.now() + minutes * 60000 : 0);
      }
      return { ok: true, remainingMs: deadline ? Math.max(0, deadline - Date.now()) : 0 };
    };
  };
  let frameStylesRestore;
  const frameStylesApplied = () => getComputedStyle(document.documentElement).getPropertyValue('--wblock-frame-styles').trim() !== '';
  const restoreFrameStyles = () => {
    if (!frameStylesRestore) {
      frameStylesRestore = (async () => {
        for (let attempt = 0; ; attempt += 1) {
          if (pageStyleApplied || frameStylesApplied() || isCloudflareChallenge(true)) return;
          const response = await browser.runtime.sendMessage({ action: 'wblock:restoreFrameStyles' })
            .catch(error => ({ state: 'error', error: String(error?.message || error) }));
          if (response?.state !== 'error' || attempt >= INIT_RETRY_DELAYS_MS.length) return;
          await sleep(INIT_RETRY_DELAYS_MS[attempt]);
        }
      })().finally(() => { frameStylesRestore = undefined; });
    }
    return frameStylesRestore;
  };
  let topFrameMessageListener = null;
  if (window.top === window && typeof browser.runtime.onMessage?.addListener === 'function') {
    const sleepTimer = /(^|\.)youtube\.com$/.test(window.location.hostname) ? createSleepTimer() : null;
    topFrameMessageListener = (message, _sender, sendResponse) => {
      const isSleepTimer = sleepTimer !== null && message?.type === 'wblock:sleepTimer';
      if (!isSleepTimer && message?.type !== 'wblock:pageSupportProbe') return;
      const payload = isSleepTimer ? sleepTimer(message.minutes) : {
        ok: true,
        host: typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '',
        protocol: typeof location !== 'undefined' && typeof location.protocol === 'string' ? location.protocol : '',
        visible: typeof document !== 'undefined' ? document.visibilityState === 'visible' : undefined,
        hasFocus: typeof document?.hasFocus === 'function' ? document.hasFocus() : undefined
      };
      if (typeof sendResponse === 'function') {
        sendResponse(payload);
        return true;
      }
      return Promise.resolve(payload);
    };
    browser.runtime.onMessage.addListener(topFrameMessageListener);
    window.addEventListener('pagehide', event => {
      if (!event || !event.isTrusted) return;
      globalThis.__wblockLastContextMenuTarget = null;
      browser.runtime.onMessage.removeListener?.(topFrameMessageListener);
    });
  }
  if (typeof document?.addEventListener === 'function') {
    const contextMenuElementFromEvent = event => {
      if (typeof Element === 'undefined') return null;
      return event?.composedPath?.().find(node => node instanceof Element) || (event?.target instanceof Element ? event.target : null);
    };
    document.addEventListener('contextmenu', event => {
      if (!event || !event.isTrusted) return;
      globalThis.__wblockLastContextMenuTarget = contextMenuElementFromEvent(event);
    }, { capture: true, passive: true });

    const parseFilterSubscriptionHref = rawHref => {
      if (typeof rawHref !== 'string' || !rawHref) return null;
      const normalized = rawHref.trim().replace(/&amp;(?=(?:location|url|title|requiresLocation|requiresTitle)=)/gi, '&');
      if (!normalized) return null;
      let parsed;
      try { parsed = new URL(normalized); } catch (_) { return null; }
      const protocol = parsed.protocol.toLowerCase();
      let acceptsURLAlias = false;
      if (protocol === 'http:' || protocol === 'https:') {
        if (parsed.hostname.toLowerCase() !== 'subscribe.adblockplus.org' || parsed.pathname.replace(/^\/+|\/+$/g, '') !== '') return null;
      } else if (protocol === 'abp:' || protocol === 'ubo:' || protocol === 'adguard:') {
        if (!/^(?:abp|ubo|adguard):\/*subscribe\/*\?/i.test(normalized)) return null;
      } else if (protocol === 'wblockapp:') {
        if (!/^wblockapp:\/*subscribe\/*\?/i.test(normalized)) return null;
        acceptsURLAlias = true;
      } else {
        return null;
      }
      const getParam = name => {
        for (const [k, v] of parsed.searchParams.entries()) {
          if (k.toLowerCase() === name) return v;
        }
        return null;
      };
      const rawLocation = getParam('location') ?? (acceptsURLAlias ? getParam('url') : null);
      if (typeof rawLocation !== 'string' || !rawLocation.trim()) return null;
      let targetURL;
      try { targetURL = new URL(rawLocation.trim()); } catch (_) { return null; }
      if ((targetURL.protocol !== 'https:' && targetURL.protocol !== 'http:')
        || !targetURL.hostname
        || targetURL.hostname.toLowerCase() === 'subscribe.adblockplus.org'
        || /\.(?:user\.js|m?js|cjs)$/i.test(targetURL.pathname)) return null;
      const rawTitle = getParam('title');
      const title = typeof rawTitle === 'string' ? rawTitle.replace(/[\r\n]+/g, ' ').trim().slice(0, 200) : '';
      return { location: targetURL.href, title };
    };

    if (/^https?:$/i.test(window.location?.protocol || '')) {
      document.addEventListener('click', event => {
        if (!event || event.isTrusted !== true || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.defaultPrevented) return;
        const target = typeof Element !== 'undefined' && event.target instanceof Element ? event.target.closest('a[href]') : null;
        if (!target) return;
        const href = (typeof target.href === 'string' && target.href) || target.getAttribute?.('href') || '';
        const subscription = parseFilterSubscriptionHref(href);
        if (!subscription) return;
        event.preventDefault();
        event.stopPropagation();
        const params = new URLSearchParams({ location: subscription.location });
        if (subscription.title) params.set('title', subscription.title);
        const fallbackURL = `wblockapp://subscribe?${params.toString()}`;
        browser.runtime.sendMessage({
          action: 'wblock:openFilterSubscription',
          location: subscription.location,
          title: subscription.title
        }).then(response => {
          if (!response || (response.ok !== true && response.error !== 'Rate limited')) window.location.href = fallbackURL;
        }).catch(() => { window.location.href = fallbackURL; });
      }, { capture: true });
    }
  }
  window.addEventListener('pageshow', event => {
    if (!event || !event.isTrusted || !event.persisted) return;
    if (topFrameMessageListener) browser.runtime.onMessage.addListener(topFrameMessageListener);
    if (window.top === window) void restoreFrameStyles();
  });
  main().catch(error => {
    console.error(`[wBlock] Error in content script: ${(error && error.stack) || error}`);
  });
  // Top-frame $removeparam fallback via history.replaceState (skipped on whitelisted & Cloudflare pages, #445/#476).
  (async () => {
    try {
      if (window.top !== window || await (initializationStatePromise || Promise.resolve(false)) || isCloudflareChallenge()) return;
      if (!window.location.search || !/^https?:/i.test(window.location.href)) return;
      const originalURL = window.location.href;
      const response = await browser.runtime.sendMessage({ action: "wblock:getCleanURL", url: originalURL });
      const cleanUrl = typeof response?.cleanUrl === "string" ? response.cleanUrl : "";
      if (cleanUrl && cleanUrl !== originalURL && window.location.href === originalURL && !isCloudflareChallenge(true)) {
        console.info("[wBlock] Removing tracking parameters:", window.location.href, "→", cleanUrl);
        if (typeof history?.replaceState === "function") history.replaceState(history.state, "", cleanUrl);
      }
    } catch (error) {
      console.warn("[wBlock] URL cleanup fallback failed:", error);
    }
  })();
})(typeof browser === "undefined" ? undefined : browser);
