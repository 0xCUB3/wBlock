// wBlock Element Zapper — interactive picker UI (loaded on demand)
//
// - Requires zapper-content.js (__wblockZapperCore)
// - Provides an in-page picker overlay UI when activated from the extension popup,
//   the macOS right-click menu, or the iOS Share Sheet

(function () {
  'use strict';

  try {
    const cfHost = typeof location !== 'undefined' && typeof location.hostname === 'string' ? location.hostname : '';
    const cfPath = typeof location !== 'undefined' && typeof location.pathname === 'string' ? location.pathname : '';
    if (cfHost === 'challenges.cloudflare.com' || cfHost.endsWith('.challenges.cloudflare.com') || cfPath.startsWith('/cdn-cgi/challenge')) {
      return null;
    }
  } catch {}

  if (typeof browser === 'undefined' || !browser.runtime || !browser.runtime.onMessage) {
    return null;
  }

  const core = globalThis.__wblockZapperCore;
  if (!core) return null;

  // One copy per document. A second copy would build its own panel and its
  // own click interceptor, which swallows clicks meant for the first panel.
  if (window.__wblockZapperPickerLoaded) return null;
  window.__wblockZapperPickerLoaded = true;

  const {
    STYLE_ID,
    TEMP_STYLE_ID,
    SHADOW_STYLE_ATTR,
    MAX_RULES_PER_SITE,
    MAX_SELECTOR_LENGTH,
    state: coreState,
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
  } = core;

  const UI_ROOT_ID = 'wblock-zapper-root';
  const HIGHLIGHT_ID = 'wblock-zapper-highlight';
  const TOAST_ID = 'wblock-zapper-toast';
  const CURSOR_STYLE_ID = 'wblock-zapper-cursor';
  const PANEL_POSITION_STORAGE_KEY = 'wblock.zapperPanelPosition.v1';

  const picker = {
    active: false,
    undoStack: [],
    redoStack: [],
    lastPickAt: 0,
    pressPicked: false,
    candidateElement: null,
    candidateSelector: null,
    traversalPath: [],
    cleanupFns: [],
    lastPointerX: -1,
    lastPointerY: -1,
    isScrolling: false,
    cursorStyle: null,
    ui: {
      root: null, host: null, shadow: null, highlight: null, toast: null,
      undoButton: null, redoButton: null, clearSelectionButton: null, addRuleButton: null,
      parentButton: null, childButton: null, hideOnceButton: null, dockHandle: null,
      reclampPanel: null,
    },
  };

  let isFinalizingSession = false;
  const pendingSaveOperations = new Set();

  function trackPendingSave(operationPromise) {
    const tracked = Promise.resolve(operationPromise).catch(() => {}).finally(() => pendingSaveOperations.delete(tracked));
    pendingSaveOperations.add(tracked);
    return tracked;
  }

  async function waitForPendingSaves(timeoutMs = 1500) {
    if (!pendingSaveOperations.size) return;
    await Promise.race([
      Promise.allSettled(Array.from(pendingSaveOperations)),
      new Promise((resolve) => setTimeout(resolve, timeoutMs)),
    ]);
  }

  async function finalizeSession() {
    if (isFinalizingSession) return;
    isFinalizingSession = true;
    try {
      await waitForPendingSaves();
      // Delay teardown until after the current click sequence completes.
      await new Promise((resolve) => setTimeout(resolve, 0));
    } catch {}
    deactivateZapper({ removeUi: true });
    isFinalizingSession = false;
  }

  function cssEscape(value) {
    try {
      if (window.CSS && typeof window.CSS.escape === 'function') return window.CSS.escape(value);
    } catch {}
    return String(value).replace(/[^a-zA-Z0-9_-]/g, (ch) => `\\${ch}`);
  }

  function isUniqueSelectorInRoot(selector, root) {
    try { return Boolean(root && typeof root.querySelectorAll === 'function' && root.querySelectorAll(selector).length === 1); } catch { return false; }
  }

  function selectorInRoot(element, root, { compact = false, isHost = false } = {}) {
    if (!(element instanceof Element) || !root) return null;
    if (root === document && (element === document.documentElement || element === document.body)) return null;
    const isUnique = (selector) => isUniqueSelectorInRoot(selector, root);

    if (element.id) {
      const idSel = `#${cssEscape(element.id)}`;
      if (isUnique(idSel)) return idSel;
    }

    const rawTag = element.tagName.toLowerCase();
    const tag = cssEscape(rawTag);
    if (isHost && rawTag.includes('-') && isUnique(tag)) return tag;

    if (!compact) {
      const classes = Array.from(element.classList || []).filter(Boolean).slice(0, 3);
      if (classes.length) {
        const classSel = `${tag}${classes.map((c) => `.${cssEscape(c)}`).join('')}`;
        if (isUnique(classSel)) return classSel;
      }
      const part = element.getAttribute?.('part');
      if (part && /^[a-zA-Z0-9_-]+$/.test(part.trim())) {
        const partSel = `${tag}[part="${part.trim()}"]`;
        if (isUnique(partSel)) return partSel;
      }
    }

    if (!isHost && rawTag.includes('-') && isUnique(tag)) return tag;

    const segments = [];
    let reachedTop = false;
    for (
      let current = element, depth = 0;
      current instanceof Element && (root !== document || current !== document.documentElement) && depth < 12;
      current = current.parentElement, depth += 1
    ) {
      const currentTag = cssEscape(current.tagName.toLowerCase());
      const currentId = current.id ? `#${cssEscape(current.id)}` : '';
      if (currentId && isUnique(`${currentTag}${currentId}`)) {
        return [`${currentTag}${currentId}`, ...segments].join(' > ');
      }
      let segment = currentTag;
      if (!compact) {
        const firstClass = Array.from(current.classList || []).find(Boolean);
        if (firstClass) segment += `.${cssEscape(firstClass)}`;
      }
      const parent = current.parentElement || (current.parentNode === root ? root : null);
      if (parent && parent.children) {
        const siblings = Array.from(parent.children).filter((child) => child.tagName === current.tagName);
        if (siblings.length > 1) segment += `:nth-of-type(${siblings.indexOf(current) + 1})`;
      }
      segments.unshift(segment);
      const path = segments.join(' > ');
      if (isUnique(path)) return path;
      if (!current.parentElement) reachedTop = true;
    }

    const fallback = segments.join(' > ');
    if (!fallback) return null;
    return !isHost && root !== document && reachedTop ? `:host > ${fallback}` : fallback;
  }

  function shadowChainForElement(element) {
    const chain = [];
    for (let current = element, depth = 0; current instanceof Element && depth < 32; depth += 1) {
      const root = current.getRootNode?.() ?? document;
      if (root === document) {
        chain.unshift({ root: document, element: current });
        return chain;
      }
      if (root && root.host instanceof Element && root.host.shadowRoot === root) {
        chain.unshift({ root, element: current });
        current = root.host;
        continue;
      }
      return null;
    }
    return null;
  }

  function selectorForElement(element) {
    if (!(element instanceof Element) || element === document.documentElement || element === document.body) return null;
    const chain = shadowChainForElement(element);
    if (!chain || chain.length === 0) return null;

    const build = (compact) => {
      const parts = [];
      for (let i = 0; i < chain.length; i += 1) {
        const link = chain[i];
        const seg = selectorInRoot(link.element, link.root, { compact, isHost: i < chain.length - 1 });
        if (!seg) return null;
        parts.push(seg);
      }
      return parts.length > 1 ? parts.join(' >>> ') : parts[0];
    };

    let result = build(false);
    if (result && result.length > MAX_SELECTOR_LENGTH) {
      result = build(true);
    }
    if (!result || result.length > MAX_SELECTOR_LENGTH || !isHideSelector(result)) return null;
    return result;
  }

  function shouldIgnoreTarget(target) {
    for (let cur = target; cur instanceof Element;) {
      if (
        cur === picker.ui.host ||
        cur.id === STYLE_ID ||
        cur.id === TEMP_STYLE_ID ||
        cur.id === CURSOR_STYLE_ID ||
        cur.id === UI_ROOT_ID ||
        cur.getAttribute?.(SHADOW_STYLE_ATTR) === '1'
      ) {
        return true;
      }
      const root = cur.getRootNode?.();
      if (!root || root === document) {
        return Boolean(cur.closest && cur.closest(`#${UI_ROOT_ID}`));
      }
      cur = root.host instanceof Element ? root.host : null;
    }
    return false;
  }

  function createEl(tag, props) {
    return Object.assign(document.createElement(tag), props);
  }

  function listen(target, type, handler, options) {
    target.addEventListener(type, handler, options);
    picker.cleanupFns.push(() => target.removeEventListener(type, handler, options));
  }

  function uiButton(label, className, onActivate) {
    const button = createEl('button', { type: 'button', textContent: label });
    if (className) button.className = className;
    button.addEventListener('click', (event) => {
      interceptEvent(event);
      onActivate();
    });
    return button;
  }

  function iconButton(pathData, label, onActivate) {
    const button = uiButton('', 'wblock-step', onActivate);
    button.title = label;
    button.setAttribute('aria-label', label);
    const ns = 'http://www.w3.org/2000/svg';
    const svg = document.createElementNS(ns, 'svg');
    svg.setAttribute('viewBox', '0 0 16 16');
    svg.setAttribute('aria-hidden', 'true');
    const path = document.createElementNS(ns, 'path');
    path.setAttribute('d', pathData);
    svg.append(path);
    button.append(svg);
    return button;
  }

  function ensureUi() {
    if (picker.ui.root) return;

    // The panel renders in a closed shadow root, so page CSS and extensions
    // that restyle pages (Dark Reader drew a white border on it) can't reach it.
    const host = document.createElement('div');
    host.id = UI_ROOT_ID;
    host.style.cssText = 'all: initial !important; position: fixed !important; top: 0 !important; left: 0 !important; width: 0 !important; height: 0 !important; z-index: 2147483647 !important;';
    const shadow = host.attachShadow({ mode: 'closed' });
    const uiStyle = document.createElement('style');
    uiStyle.textContent = `
      #${UI_ROOT_ID}, #${HIGHLIGHT_ID} { --wb-danger: rgb(215, 0, 21); --wb-danger-fill: rgba(215, 0, 21, 0.14); --wb-highlight-fill: rgba(215, 0, 21, 0.08); }
      #${UI_ROOT_ID} { all: initial; --wb-text: #1d1d1f; --wb-danger: rgb(215, 0, 21); --wb-danger-fill: rgba(215, 0, 21, 0.14); --wb-panel: rgba(255, 255, 255, 0.78); --wb-fill: rgba(120, 120, 128, 0.14); --wb-menu: rgb(246, 246, 248); --wb-line: rgba(0, 0, 0, 0.08); --wb-shadow: rgba(0, 0, 0, 0.18); --wb-highlight: rgba(255, 255, 255, 0.75); --ease: cubic-bezier(0.2, 0.8, 0.2, 1); --dur-fade: 150ms; --dur-move: 250ms; position: fixed; top: 50%; right: calc(10px + env(safe-area-inset-right, 0px)); transform: translateY(-50%); z-index: 2147483647; box-sizing: border-box; width: 108px; padding: 8px; border-radius: 22px; display: flex; flex-direction: column; gap: 6px; font-family: -apple-system, system-ui, sans-serif; font-size: 13px; line-height: 1.15; color: var(--wb-text) !important; background: var(--wb-panel); backdrop-filter: blur(24px) saturate(180%); -webkit-backdrop-filter: blur(24px) saturate(180%); border: 1px solid var(--wb-line); box-shadow: inset 0 1px 0 var(--wb-highlight), 0 10px 30px var(--wb-shadow); cursor: grab; touch-action: none; }
      @media (prefers-color-scheme: dark) {
        #${UI_ROOT_ID}, #${HIGHLIGHT_ID} { --wb-danger: rgb(255, 105, 97); --wb-danger-fill: rgba(255, 105, 97, 0.2); --wb-highlight-fill: rgba(255, 105, 97, 0.12); }
        #${UI_ROOT_ID} { --wb-text: #f5f5f7; --wb-panel: rgba(36, 36, 40, 0.82); --wb-fill: rgba(120, 120, 128, 0.3); --wb-menu: rgb(44, 44, 48); --wb-line: rgba(255, 255, 255, 0.12); --wb-shadow: rgba(0, 0, 0, 0.4); --wb-highlight: rgba(255, 255, 255, 0.14); }
      }
      @media (prefers-reduced-motion: reduce) {
        #${UI_ROOT_ID} { --dur-move: 0ms; }
      }
      #${UI_ROOT_ID}.wblock-dragging { cursor: grabbing; }
      #${UI_ROOT_ID}.wblock-left { right: auto; left: calc(10px + env(safe-area-inset-left, 0px)); }
      #${UI_ROOT_ID}.wblock-left .wblock-overflow { right: auto; left: calc(100% + 8px); transform-origin: bottom left; }
      #${UI_ROOT_ID}.wblock-left #${TOAST_ID} { right: auto; left: 0; }
      #${UI_ROOT_ID}.wblock-stashed { right: 0; left: auto; }
      #${UI_ROOT_ID}.wblock-stashed.wblock-left { right: auto; left: 0; }
      #${UI_ROOT_ID} .wblock-actions { display: flex; flex-direction: column; gap: inherit; }
      #${UI_ROOT_ID} .wblock-dock-handle { position: absolute; top: 50%; right: calc(100% + 2px); transform: translateY(-50%); width: 24px; min-width: 24px; height: 56px; min-height: 56px; padding: 0; border-radius: 12px 0 0 12px; background: var(--wb-panel); backdrop-filter: blur(24px) saturate(180%); -webkit-backdrop-filter: blur(24px) saturate(180%); border: 1px solid var(--wb-line); border-right: 0; box-shadow: -4px 4px 16px var(--wb-shadow); opacity: 0; pointer-events: none; transition: opacity var(--dur-fade) var(--ease); }
      #${UI_ROOT_ID}.wblock-left .wblock-dock-handle { right: auto; left: calc(100% + 2px); border-radius: 0 12px 12px 0; border-right: 1px solid var(--wb-line); border-left: 0; box-shadow: 4px 4px 16px var(--wb-shadow); }
      #${UI_ROOT_ID}.wblock-stashed .wblock-dock-handle { opacity: 1; pointer-events: auto; }
      #${UI_ROOT_ID} .wblock-dock-handle svg { display: block; width: 14px; height: 14px; fill: none; stroke: currentColor; stroke-width: 2.4; stroke-linecap: round; stroke-linejoin: round; }
      #${UI_ROOT_ID}.wblock-left .wblock-dock-handle svg { transform: scaleX(-1); }
      #${UI_ROOT_ID}:focus { outline: none; }
      #${UI_ROOT_ID} button { all: initial; appearance: none; cursor: pointer; display: flex; align-items: center; justify-content: center; box-sizing: border-box; min-width: 0; min-height: 34px; margin: 0; border: 0; border-radius: 13px; padding: 7px 6px; background: var(--wb-fill); color: var(--wb-text) !important; font: inherit; font-size: 13px; font-weight: 600; line-height: 1.15; text-align: center; overflow-wrap: anywhere; touch-action: manipulation; -webkit-tap-highlight-color: transparent; transition: opacity var(--dur-fade) var(--ease), background-color var(--dur-fade) var(--ease); }
      #${UI_ROOT_ID} button:active:not(:disabled) { opacity: 0.78; }
      #${UI_ROOT_ID} button:focus-visible { outline: 2px solid AccentColor; outline-offset: 2px; }
      #${UI_ROOT_ID} button:disabled { opacity: 0.4; cursor: default; }
      #${UI_ROOT_ID} .wblock-grip { width: 28px; height: 4px; margin: 0 auto 2px; border-radius: 2px; background: rgba(120, 120, 128, 0.45); }
      #${UI_ROOT_ID} .wblock-hide { color: var(--wb-danger) !important; }
      #${UI_ROOT_ID} .wblock-hide.wblock-ready { background: var(--wb-danger-fill); }
      #${UI_ROOT_ID} .wblock-footer { position: relative; display: flex; align-items: center; justify-content: space-between; }
      #${UI_ROOT_ID} .wblock-step { flex: 0 0 30px; width: 30px; min-height: 28px; padding: 0; background: transparent; border-radius: 8px; }
      #${UI_ROOT_ID} .wblock-step:active:not(:disabled) { background: var(--wb-fill); opacity: 1; }
      #${UI_ROOT_ID} .wblock-step svg { display: block; width: 16px; height: 16px; fill: none; stroke: currentColor; stroke-width: 2.4; stroke-linecap: round; stroke-linejoin: round; }
      #${UI_ROOT_ID} .wblock-overflow { display: flex; flex-direction: column; gap: 4px; position: absolute; right: calc(100% + 8px); bottom: 0; min-width: 170px; padding: 4px; border-radius: 14px; background: var(--wb-menu); border: 1px solid var(--wb-line); box-shadow: 0 8px 24px var(--wb-shadow); opacity: 0; transform: scale(0.97); transform-origin: bottom right; transition: opacity var(--dur-fade) var(--ease), transform var(--dur-move) var(--ease); pointer-events: none; }
      #${UI_ROOT_ID} .wblock-overflow.wblock-open { opacity: 1; transform: scale(1); pointer-events: auto; }
      #${UI_ROOT_ID} .wblock-history { display: flex; align-items: center; justify-content: space-between; }
      #${UI_ROOT_ID}[dir="rtl"] .wblock-history svg { transform: scaleX(-1); }
      #${UI_ROOT_ID} .wblock-rule-form { display: flex; flex-direction: column; gap: 6px; padding: 0; }
      /* iOS zooms the page into a focused field under 16px, so the field is
         16px drawn at 13px to match the panel. */
      #${UI_ROOT_ID} .wblock-rule-form input { all: initial; box-sizing: border-box; width: calc(100% / 0.8125); height: calc(34px / 0.8125); margin: 0 calc(-100% * 0.1875 / 0.8125) calc(34px - 34px / 0.8125) 0; padding: 0 11px; border-radius: 11px; background: var(--wb-fill); color: var(--wb-text); font: 16px -apple-system, system-ui, sans-serif; transform: scale(0.8125); transform-origin: 0 0; cursor: text; -webkit-user-select: text; user-select: text; }
      #${UI_ROOT_ID} .wblock-rule-form input:not(:placeholder-shown) { direction: ltr; }
      #${UI_ROOT_ID} .wblock-rule-form input:focus-visible { outline: 2px solid AccentColor; outline-offset: -2px; }
      #${UI_ROOT_ID} .wblock-rule-form button { width: 100%; justify-content: center; text-align: center; min-height: 36px; padding: 8px 10px; border-radius: 9px; background: var(--wb-fill); border: 0; font-weight: 600; }
      @media (pointer: coarse) {
        #${UI_ROOT_ID} { width: 138px; gap: 4px; }
        /* Use the side padding for the three 44px tap targets. */
        #${UI_ROOT_ID} .wblock-footer, #${UI_ROOT_ID} .wblock-history { margin-inline: -6px; }
        #${UI_ROOT_ID} button, #${UI_ROOT_ID} .wblock-rule-form button { min-height: 44px; }
        #${UI_ROOT_ID} .wblock-step { flex-basis: 44px; width: 44px; min-height: 44px; }
      }
      @media (pointer: coarse) and (min-height: 420px) {
        #${UI_ROOT_ID} { gap: 8px; }
      }
      @media (pointer: coarse) and (max-height: 460px) {
        #${UI_ROOT_ID} { width: 176px; padding: 6px; gap: 4px; border-radius: 18px; }
        #${UI_ROOT_ID} .wblock-actions { display: grid; grid-template-columns: 1fr 1fr; gap: 4px; }
        #${UI_ROOT_ID} button, #${UI_ROOT_ID} .wblock-rule-form button { min-height: 36px; padding: 5px 4px; font-size: 12px; border-radius: 11px; }
        #${UI_ROOT_ID} .wblock-footer, #${UI_ROOT_ID} .wblock-history { margin-inline: 0; }
        #${UI_ROOT_ID} .wblock-step { flex-basis: 36px; width: 36px; min-height: 36px; }
      }
      #${HIGHLIGHT_ID} { position: fixed; pointer-events: none; z-index: 2147483646; border: 2px solid var(--wb-danger); border-radius: 8px; background: var(--wb-highlight-fill); transform: translate3d(0,0,0); }
      #${TOAST_ID} { position: absolute; right: 0; bottom: calc(100% + 8px); display: none; pointer-events: none; }
      #${TOAST_ID} .wblock-toast-inner { width: max-content; max-width: 200px; padding: 8px 10px; border-radius: 12px; background: var(--wb-menu); color: var(--wb-text); font-size: 12px; line-height: 1.3; text-align: center; box-shadow: 0 8px 24px var(--wb-shadow); }
      @supports (text-box: trim-both cap alphabetic) { #${UI_ROOT_ID} button { text-box: trim-both cap alphabetic; } }
    `.trim();

    const root = createEl('div', { id: UI_ROOT_ID, tabIndex: -1 });
    root.setAttribute('role', 'dialog');
    // `all: initial` keeps the page's direction, so follow the panel's own text instead.
    root.dir = /[\u0590-\u08FF]/.test(t('zapper_button_done')) ? 'rtl' : 'ltr';
    root.setAttribute('aria-label', t('zapper_aria_label', undefined, 'wBlock Element Zapper'));

    const grip = createEl('div', { className: 'wblock-grip' });
    const addRuleButton = uiButton(t('zapper_button_add_rule', undefined, 'Add Rule'), 'wblock-hide', () => confirmHide());
    const hideOnceButton = uiButton(t('zapper_button_hide_once', undefined, 'Hide Once'), 'wblock-hide', () => confirmHide({ temporary: true }));
    addRuleButton.disabled = hideOnceButton.disabled = true;

    const doneButton = uiButton(t('zapper_button_done', undefined, 'Done'), '', () => {
      doneButton.disabled = true;
      finalizeSession().catch(() => {});
    });
    const cancelButton = uiButton(t('zapper_button_cancel', undefined, 'Cancel'), '', () => cancelSession());

    const overflowMenu = createEl('div', { className: 'wblock-overflow' });
    overflowMenu.inert = true;

    // Inline form avoids Safari suppressing window.prompt (#1066).
    const ruleForm = createEl('form', { className: 'wblock-rule-form' });
    const ruleInput = createEl('input', {
      type: 'text',
      autocapitalize: 'off',
      autocomplete: 'off',
      spellcheck: false,
      placeholder: t('zapper_prompt_enter_selector', undefined, 'Enter CSS selector for this site'),
    });
    const ruleSubmit = createEl('button', { type: 'submit', textContent: t('zapper_button_add_rule', undefined, 'Add Rule') });
    ruleForm.append(ruleInput, ruleSubmit);

    const setOverflowOpen = (open) => {
      overflowMenu.classList.toggle('wblock-open', open);
      overflowMenu.inert = !open;
      if (open) ruleInput.focus();
      else ruleInput.blur();
    };
    const closeOverflow = () => setOverflowOpen(false);

    ruleForm.addEventListener('submit', (event) => {
      event.preventDefault();
      event.stopPropagation();
      addManualRule(ruleInput.value).then((added) => {
        if (!added) return;
        ruleInput.value = '';
        closeOverflow();
      }).catch(() => {});
    });
    ruleInput.addEventListener('keydown', (event) => {
      if (event.key !== 'Escape') return;
      event.preventDefault();
      event.stopPropagation();
      closeOverflow();
    });
    overflowMenu.append(ruleForm);

    const footer = createEl('div', { className: 'wblock-footer' });
    const customRuleButton = iconButton('M5.5 4.5 L2.5 8 L5.5 11.5 M10.5 4.5 L13.5 8 L10.5 11.5', t('zapper_button_add_custom_rule', undefined, 'Add Custom CSS Rule…'), () => {
      setOverflowOpen(!overflowMenu.classList.contains('wblock-open'));
    });
    const parentButton = iconButton('M3 10 L8 5 L13 10', t('zapper_button_select_parent', undefined, 'Select parent element'), () => navigateParent());
    const childButton = iconButton('M3 6 L8 11 L13 6', t('zapper_button_select_child', undefined, 'Select child element'), () => navigateChild());
    parentButton.disabled = childButton.disabled = true;
    footer.append(parentButton, customRuleButton, childButton, overflowMenu);

    const historyRow = createEl('div', { className: 'wblock-history' });
    const undoButton = iconButton('M5.5 4.5 L2.5 7.5 L5.5 10.5 M3 7.5 H10 A3 3 0 0 1 10 13.5 H8', t('zapper_button_undo', undefined, 'Undo'), () => {
      closeOverflow();
      undoLastZap().catch(() => {});
    });
    const clearSelectionButton = iconButton('M4.5 4.5 L11.5 11.5 M11.5 4.5 L4.5 11.5', t('zapper_button_clear_selection', undefined, 'Clear selection'), () => {
      closeOverflow();
      selectCandidate(null, true);
    });
    const redoButton = iconButton('M10.5 4.5 L13.5 7.5 L10.5 10.5 M13 7.5 H6 A3 3 0 0 0 6 13.5 H8', t('zapper_button_redo', undefined, 'Redo'), () => {
      closeOverflow();
      redoLastZap().catch(() => {});
    });
    undoButton.disabled = clearSelectionButton.disabled = redoButton.disabled = true;
    historyRow.append(undoButton, clearSelectionButton, redoButton);

    const dockHandle = iconButton('M10 3.5 L5.5 8 L10 12.5', t('zapper_button_show_panel', undefined, 'Show Element Zapper'), () => {
      if (suppressHandleClick) {
        suppressHandleClick = false;
        return;
      }
      setStashed(false);
    });
    dockHandle.className = 'wblock-dock-handle';
    dockHandle.tabIndex = -1;

    const actions = createEl('div', { className: 'wblock-actions' });
    actions.append(addRuleButton, hideOnceButton, doneButton, cancelButton);

    const onOverflowOutside = (event) => {
      if (!overflowMenu.classList.contains('wblock-open')) return;
      if (event.target === host || footer.contains(event.target)) return;
      closeOverflow();
    };
    listen(document, 'pointerdown', onOverflowOutside, true);
    listen(shadow, 'pointerdown', onOverflowOutside, true);

    const highlight = createEl('div', { id: HIGHLIGHT_ID });
    highlight.style.display = 'none';

    const toast = createEl('div', { id: TOAST_ID });
    toast.appendChild(createEl('div', { className: 'wblock-toast-inner' }));

    root.append(dockHandle, grip, actions, footer, historyRow, toast);

    // Drag-to-move: remember side + vertical position, support PiP-style edge stashing,
    // and keep vertical drag bounds valid in short iOS landscape viewports.
    const viewportWidth = () => window.visualViewport?.width || window.innerWidth || 1000;
    const viewportHeight = () => window.visualViewport?.height || window.innerHeight || 800;
    let offsetX = 0;
    let offsetY = 0;
    let stashed = false;
    let suppressHandleClick = false;
    let press = null;
    let dragStart = null;
    const clampOffsetY = (y) => {
      const vh = viewportHeight();
      const h = root.offsetHeight || 220;
      const topMargin = vh < 480 ? 8 : 56;
      const bottomMargin = 8;
      const minY = -(vh / 2 - h / 2 - topMargin);
      const maxY = (vh / 2 - h / 2 - bottomMargin);
      if (minY >= maxY) return (minY + maxY) / 2;
      return Math.max(minY, Math.min(maxY, y));
    };
    const stashedX = () => {
      const width = root.offsetWidth || 138;
      return root.classList.contains('wblock-left') ? -(width + 2) : (width + 2);
    };
    const placePanel = (x, y) => { root.style.transform = `translate(${x}px, calc(-50% + ${y}px))`; };
    const savePanelPosition = () => {
      const vh = viewportHeight();
      const side = root.classList.contains('wblock-left') ? 'left' : 'right';
      const yRatio = vh > 0 ? Math.max(0, Math.min(1, 0.5 + offsetY / vh)) : 0.5;
      try {
        browser.storage?.local?.set?.({ [PANEL_POSITION_STORAGE_KEY]: { side, yRatio } })?.catch?.(() => {});
      } catch {}
    };
    const setStashed = (next, animate = true) => {
      stashed = Boolean(next);
      if (stashed) closeOverflow();
      root.classList.toggle('wblock-stashed', stashed);
      dockHandle.tabIndex = stashed ? 0 : -1;
      offsetY = clampOffsetY(offsetY);
      offsetX = stashed ? stashedX() : 0;
      root.style.transition = animate ? 'transform var(--dur-move) var(--ease)' : 'none';
      placePanel(offsetX, offsetY);
    };
    const reclampPanel = () => {
      if (dragStart) return;
      offsetY = clampOffsetY(offsetY);
      offsetX = stashed ? stashedX() : 0;
      root.style.transition = 'none';
      placePanel(offsetX, offsetY);
    };

    Object.assign(picker.ui, {
      root, host, shadow, highlight, toast,
      undoButton, redoButton, clearSelectionButton, addRuleButton,
      parentButton, childButton, hideOnceButton, dockHandle, reclampPanel,
    });

    function moveDrag(clientX, clientY) {
      if (!press) return false;
      if (!dragStart) {
        if (Math.hypot(clientX - press.x, clientY - press.y) < 6) return false;
        suppressHandleClick = true;
        const rect = root.getBoundingClientRect();
        if (stashed) {
          stashed = false;
          root.classList.remove('wblock-stashed');
          dockHandle.tabIndex = -1;
          const naturalLeft = root.classList.contains('wblock-left') ? 10 : Math.max(0, viewportWidth() - 10 - (root.offsetWidth || rect.width));
          offsetX = rect.left - naturalLeft;
        }
        dragStart = { ...press, offsetX, offsetY, baseLeft: rect.left - offsetX };
        root.style.transition = '';
        root.classList.add('wblock-dragging');
      }
      const vw = viewportWidth();
      const panelW = root.offsetWidth || 138;
      const edgeAllowance = Math.round(panelW * 0.75);
      offsetX = Math.max(-edgeAllowance - dragStart.baseLeft, Math.min(vw + edgeAllowance - panelW - dragStart.baseLeft, dragStart.offsetX + clientX - dragStart.x));
      offsetY = clampOffsetY(dragStart.offsetY + clientY - dragStart.y);
      placePanel(offsetX, offsetY);
      return true;
    }

    function endDrag() {
      const dragged = dragStart !== null;
      press = dragStart = null;
      root.classList.remove('wblock-dragging');
      if (!dragged) return;
      setTimeout(() => { suppressHandleClick = false; }, 0);
      const vw = viewportWidth();
      const before = root.getBoundingClientRect();
      const panelW = before.width || root.offsetWidth || 138;
      const stashThreshold = panelW * 0.35;
      const stashLeft = before.left < -stashThreshold;
      const stashRight = before.right > vw + stashThreshold;
      if (stashLeft || stashRight) {
        root.classList.toggle('wblock-left', stashLeft);
        savePanelPosition();
        setStashed(true, true);
        return;
      }
      root.classList.toggle('wblock-left', before.left + panelW / 2 < vw / 2);
      offsetX = 0;
      offsetY = clampOffsetY(offsetY);
      savePanelPosition();
      placePanel(0, offsetY);
      const shift = before.left - root.getBoundingClientRect().left;
      if (!shift) return;
      root.style.transition = 'none';
      placePanel(shift, offsetY);
      root.getBoundingClientRect();
      root.style.transition = 'transform var(--dur-move) var(--ease)';
      placePanel(0, offsetY);
    }

    const canStartDrag = (target) => Boolean(target && (
      target.closest?.('.wblock-dock-handle') || !target.closest?.('button, .wblock-overflow')
    ));
    listen(root, 'pointerdown', (e) => {
      if (canStartDrag(e.target)) press = { x: e.clientX, y: e.clientY };
    });
    listen(root, 'touchstart', (e) => {
      if (canStartDrag(e.target) && e.touches.length === 1) {
        press = { x: e.touches[0].clientX, y: e.touches[0].clientY };
      }
    }, { passive: true });
    listen(document, 'pointermove', (e) => { if (moveDrag(e.clientX, e.clientY)) e.preventDefault(); }, { passive: false });
    listen(document, 'touchmove', (e) => { if (e.touches[0] && moveDrag(e.touches[0].clientX, e.touches[0].clientY)) e.preventDefault(); }, { passive: false });
    for (const type of ['pointerup', 'pointercancel', 'touchend', 'touchcancel']) {
      listen(document, type, endDrag, true);
    }

    shadow.append(uiStyle, highlight, root);
    (document.documentElement || document).appendChild(host);

    // Restore last saved panel side and vertical position.
    try {
      const readPos = browser.storage?.local?.get?.(PANEL_POSITION_STORAGE_KEY);
      if (readPos && typeof readPos.then === 'function') {
        readPos.then((stored) => {
          if (!picker.ui.root || picker.ui.root !== root || dragStart) return;
          const saved = stored?.[PANEL_POSITION_STORAGE_KEY];
          if (!saved || typeof saved !== 'object') return;
          if (saved.side === 'left' || saved.side === 'right') {
            root.classList.toggle('wblock-left', saved.side === 'left');
          }
          if (typeof saved.yRatio === 'number' && Number.isFinite(saved.yRatio)) {
            const clampedRatio = Math.max(0, Math.min(1, saved.yRatio));
            offsetY = clampOffsetY((clampedRatio - 0.5) * viewportHeight());
            root.style.transition = 'none';
            placePanel(0, offsetY);
          }
        }).catch(() => {});
      }
    } catch {}
  }

  function showToast(message) {
    if (!picker.active) return;
    ensureUi();
    const toast = picker.ui.toast;
    if (!toast) return;
    const inner = toast.querySelector('.wblock-toast-inner');
    if (inner) inner.textContent = message;
    toast.style.display = 'flex';
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => { toast.style.display = 'none'; }, 1400);
  }

  function setHighlightForElement(element) {
    ensureUi();
    const highlight = picker.ui.highlight;
    if (!highlight) return;
    const hide = () => { highlight.style.display = 'none'; };
    if (!(element instanceof Element) || !element.isConnected || shouldIgnoreTarget(element)) return hide();
    const rect = element.getBoundingClientRect();
    if (!rect || rect.width <= 0 || rect.height <= 0) return hide();
    const top = Math.max(0, rect.top);
    const left = Math.max(0, rect.left);
    const right = Math.min(window.innerWidth, rect.right);
    const bottom = Math.min(window.innerHeight, rect.bottom);
    if (bottom <= top || right <= left) return hide();
    Object.assign(highlight.style, {
      display: 'block',
      top: `${top}px`,
      left: `${left}px`,
      width: `${right - left}px`,
      height: `${bottom - top}px`,
    });
  }

  function clearHighlight() {
    if (picker.ui.highlight) picker.ui.highlight.style.display = 'none';
  }

  function getPointFromEvent(event) {
    if (event && typeof event.clientX === 'number' && typeof event.clientY === 'number') {
      return { x: event.clientX, y: event.clientY };
    }
    const touch = event && ((event.touches && event.touches[0]) || (event.changedTouches && event.changedTouches[0]));
    return touch ? { x: touch.clientX, y: touch.clientY } : null;
  }

  function deepElementFromPoint(x, y) {
    let el = document.elementFromPoint(x, y);
    if (!el || !el.shadowRoot) return el;
    const visited = new Set();
    let depth = 0;
    while (el && el.shadowRoot && depth < 32) {
      if (shouldIgnoreTarget(el)) return el;
      visited.add(el);
      const sr = el.shadowRoot;
      if (!sr.elementFromPoint) break;
      let inner = null;
      try { inner = sr.elementFromPoint(x, y); } catch { break; }
      if (!inner || visited.has(inner)) break;
      el = inner;
      depth += 1;
    }
    return el;
  }

  function elementAtPoint(x, y) {
    const shield = picker.cursorStyle;
    const sheet = shield && shield.sheet;
    if (shield) {
      try { shield.disabled = true; } catch {}
      if (sheet) try { sheet.disabled = true; } catch {}
    }
    try {
      return deepElementFromPoint(x, y);
    } catch {
      return null;
    } finally {
      if (shield) {
        try { shield.disabled = false; } catch {}
        if (sheet) try { sheet.disabled = false; } catch {}
      }
    }
  }

  function elementFromEvent(event) {
    const point = getPointFromEvent(event);
    if (!point) return null;
    return elementAtPoint(point.x, point.y);
  }

  function parseManualRuleInput(input) {
    const fail = (key, fallback) => ({ selector: '', error: t(key, undefined, fallback) });
    const raw = String(input || '').trim();
    if (!raw) return fail('zapper_error_enter_selector', 'Enter a CSS selector.');

    let selector = raw;
    if (raw.includes('{')) {
      const openIndex = raw.indexOf('{');
      const closeIndex = raw.lastIndexOf('}');
      if (closeIndex <= openIndex || raw.slice(closeIndex + 1).trim().length > 0) {
        return fail('zapper_error_rule_syntax_invalid', 'CSS rule syntax is invalid.');
      }
      selector = raw.slice(0, openIndex).trim();
    } else if (raw.includes('}')) {
      return fail('zapper_error_rule_syntax_invalid', 'CSS rule syntax is invalid.');
    }

    if (!selector) return fail('zapper_error_enter_selector', 'Enter a CSS selector.');
    if (selector.length > MAX_SELECTOR_LENGTH) return fail('zapper_error_selector_too_long', 'Selector is too long.');
    const parts = parseShadowSelector(selector);
    if (!parts) return fail('zapper_error_selector_syntax_invalid', 'Selector syntax is invalid.');
    const canonical = parts.length > 1 ? parts.join(' >>> ') : parts[0];
    if (canonical.length > MAX_SELECTOR_LENGTH) return fail('zapper_error_selector_too_long', 'Selector is too long.');
    return { selector: canonical, error: '' };
  }

  async function addSelectorRule(selector, options = {}) {
    const normalized = (selector || '').trim();
    if (!normalized || !isHideSelector(normalized)) return false;
    if (coreState.rules.includes(normalized) || coreState.tempRules.includes(normalized)) {
      showToast(options.manual
        ? t('zapper_toast_rule_exists', undefined, 'Rule already exists.')
        : t('zapper_toast_already_hidden', undefined, 'Already hidden.'));
      return false;
    }
    const temporary = options.temporary === true;
    picker.undoStack.push({ selector: normalized, temporary });
    // A new hide forks history; a redo replays it.
    if (!options.redo) picker.redoStack = [];
    if (temporary) {
      coreState.tempRules = coreState.tempRules.concat([normalized]).slice(0, MAX_RULES_PER_SITE);
    } else {
      const prevRules = coreState.rules;
      const nextRules = prevRules.concat([normalized]).slice(0, MAX_RULES_PER_SITE);
      coreState.rules = nextRules;
      const savedRules = await trackPendingSave(saveRulesForHost(coreState.host, nextRules, { added: [normalized], removed: [] }));
      if (!Array.isArray(savedRules)) {
        coreState.rules = prevRules;
        picker.undoStack.pop();
        if (picker.active) {
          syncHistoryButtons();
          showToast(t('zapper_toast_save_failed', undefined, 'Unable to save rule.'));
        }
        return false;
      }
      coreState.rules = savedRules;
    }
    await applyRulesToPage(coreState.rules);
    if (!picker.active) return true;
    syncHistoryButtons();
    showToast(temporary
      ? t('zapper_toast_hidden_until_reload', undefined, 'Hidden until reload.')
      : options.manual
        ? t('zapper_toast_rule_saved', undefined, 'Rule saved for this site.')
        : t('zapper_toast_hidden_and_saved', undefined, 'Hidden. Rule saved for this site.'));
    return true;
  }

  // Returns true once the rule is saved, so the field clears only then.
  async function addManualRule(rawInput) {
    const parsed = parseManualRuleInput(rawInput);
    if (parsed.error) {
      showToast(parsed.error);
      return false;
    }
    return addSelectorRule(parsed.selector, { manual: true });
  }

  // Drops the newest hide, or every hide from this session when `all` is set.
  // Permanent hides leave the saved rules (synced like any edit); temporary
  // hides only leave the in-memory list.
  async function revertZaps(all = false) {
    const entries = all ? picker.undoStack.splice(0) : picker.undoStack.splice(-1);
    if (entries.length === 0) return entries;
    const temporary = new Set(entries.filter((e) => e.temporary).map((e) => e.selector));
    const permanent = new Set(entries.filter((e) => !e.temporary).map((e) => e.selector));
    coreState.tempRules = coreState.tempRules.filter((r) => !temporary.has(r));
    if (permanent.size > 0) {
      coreState.rules = coreState.rules.filter((r) => !permanent.has(r));
      coreState.rules = (await trackPendingSave(saveRulesForHost(coreState.host, coreState.rules, { added: [], removed: [...permanent] }))) ?? coreState.rules;
    }
    await applyRulesToPage(coreState.rules);
    return entries;
  }

  function syncHistoryButtons() {
    if (picker.ui.undoButton) picker.ui.undoButton.disabled = picker.undoStack.length === 0;
    if (picker.ui.redoButton) picker.ui.redoButton.disabled = picker.redoStack.length === 0;
  }

  async function undoLastZap() {
    const entries = await revertZaps();
    if (entries.length === 0) return;
    picker.redoStack.push(...entries);
    if (!picker.active) return;
    syncHistoryButtons();
    showToast(t('zapper_toast_undone', undefined, 'Undone.'));
  }

  async function redoLastZap() {
    const entry = picker.redoStack.pop();
    if (!entry) return;
    await addSelectorRule(entry.selector, { temporary: entry.temporary, redo: true });
    syncHistoryButtons();
  }

  // Cancel closes the panel and reverts every hide made in this session.
  function cancelSession() {
    deactivateZapper({ removeUi: true });
    return revertZaps(true).catch(() => {});
  }

  function teardownUi() {
    clearTimeout(showToast._timer);
    try {
      if (picker.ui.host) picker.ui.host.remove();
      const hostEl = document.getElementById(UI_ROOT_ID);
      if (hostEl) hostEl.remove();
    } catch {}
    for (const key of Object.keys(picker.ui)) picker.ui[key] = null;
  }

  function clearCleanup() {
    for (const fn of picker.cleanupFns.splice(0)) {
      try { fn(); } catch {}
    }
  }

  function interceptEvent(event) {
    if (!event) return;
    event.preventDefault();
    event.stopPropagation();
    if (typeof event.stopImmediatePropagation === 'function') event.stopImmediatePropagation();
  }

  function firstElementInPath(event) {
    if (event && typeof event.composedPath === 'function') {
      for (const node of event.composedPath()) {
        if (node instanceof Element) return node;
      }
    }
    return event && event.target instanceof Element ? event.target : null;
  }

  function realEventTarget(event) {
    const target = event && event.target;
    if (target && target === picker.ui.host && picker.ui.shadow) {
      return picker.ui.shadow.activeElement || target;
    }
    return firstElementInPath(event) || target;
  }

  function isTextEntryTarget(target) {
    return target instanceof Element && (
      target.isContentEditable ||
      target.matches('textarea, select, input:not([type=button]):not([type=checkbox]):not([type=radio]):not([type=submit]):not([type=reset]):not([type=range]):not([type=color]):not([type=file]):not([type=image])')
    );
  }

  function isZapperBoundary(el) {
    return !el || el === document.body || el === document.documentElement;
  }

  function zapperParentElement(el) {
    if (!(el instanceof Element)) return null;
    if (el.parentElement instanceof Element) return el.parentElement;
    const root = el.getRootNode?.();
    if (root && root !== document && root.host instanceof Element) return root.host;
    return null;
  }

  function syncPanelState() {
    const ready = Boolean(picker.candidateElement);
    const inPage = ready && picker.candidateElement.isConnected;
    const parent = inPage ? zapperParentElement(picker.candidateElement) : null;
    for (const button of [picker.ui.addRuleButton, picker.ui.hideOnceButton]) {
      if (!button) continue;
      button.disabled = !ready;
      button.classList.toggle('wblock-ready', ready);
    }
    if (picker.ui.parentButton) picker.ui.parentButton.disabled = !inPage || isZapperBoundary(parent);
    if (picker.ui.childButton) picker.ui.childButton.disabled = !inPage || picker.traversalPath.length === 0;
    if (picker.ui.clearSelectionButton) picker.ui.clearSelectionButton.disabled = !ready;
  }

  function selectCandidate(element, resetPath) {
    picker.candidateElement = element || null;
    picker.candidateSelector = element ? selectorForElement(element) : null;
    if (resetPath) picker.traversalPath = [];
    if (element) setHighlightForElement(element);
    else clearHighlight();
    syncPanelState();
  }

  function navigateParent() {
    const candidate = picker.candidateElement;
    const parent = candidate?.isConnected ? zapperParentElement(candidate) : null;
    if (!parent || isZapperBoundary(parent)) return;
    picker.traversalPath.push(candidate);
    selectCandidate(parent, false);
  }

  function navigateChild() {
    if (!picker.candidateElement?.isConnected || !picker.traversalPath.length) return;
    selectCandidate(picker.traversalPath.pop(), false);
  }

  function confirmHide(options = {}) {
    const el = picker.candidateElement;
    if (!el) return;
    const selector = el.isConnected ? selectorForElement(el) : picker.candidateSelector;
    selectCandidate(null, true);
    if (!selector) {
      showToast(t('zapper_toast_unable_create_rule', undefined, 'Unable to create a rule for that element.'));
      return;
    }
    addSelectorRule(selector, { temporary: options.temporary === true }).catch(() => {});
  }

  let lastContextMenuTarget = null;
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('contextmenu', (event) => {
      if (!event || !event.isTrusted) return;
      lastContextMenuTarget = firstElementInPath(event);
      globalThis.__wblockLastContextMenuTarget = lastContextMenuTarget;
    }, true);
  }

  function preselectContextMenuTarget() {
    const el = lastContextMenuTarget || globalThis.__wblockLastContextMenuTarget || null;
    lastContextMenuTarget = globalThis.__wblockLastContextMenuTarget = null;
    if (el && el.isConnected && !shouldIgnoreTarget(el)) selectCandidate(el, true);
  }

  async function activateZapper(options = {}) {
    if (options.verifiedSiteActive === true) coreState.verifiedSiteActive = true;
    if (typeof configureAsleepFallback === 'function') {
      configureAsleepFallback({ initialRules: options.initialRules, fallbackToken: options.fallbackToken });
    }
    if (picker.active) {
      if (options.fromContextMenu === true) preselectContextMenuTarget();
      return true;
    }
    await reloadRulesAndApplyCoalesced({ forceNative: true }).catch(() => {});
    if (await shouldSuppressZapperRules(coreState.host)) return false;
    if (coreState.rules.length > 0) await applyRulesToPage(coreState.rules).catch(() => {});

    ensureUi();
    const cursorStyle = createEl('style', {
      id: CURSOR_STYLE_ID,
      textContent: '*, *::before, *::after { cursor: crosshair !important; } iframe, object, embed { pointer-events: none !important; }',
    });
    (document.head || document.documentElement || document).appendChild(cursorStyle);
    picker.cursorStyle = cursorStyle;
    picker.cleanupFns.push(() => {
      if (picker.cursorStyle === cursorStyle) picker.cursorStyle = null;
      try {
        cursorStyle.remove();
        const stale = document.getElementById(CURSOR_STYLE_ID);
        if (stale) stale.remove();
      } catch {}
    });

    Object.assign(picker, {
      active: true, undoStack: [], redoStack: [], lastPickAt: 0,
      pressPicked: false, lastPointerX: -1, lastPointerY: -1, isScrolling: false,
    });
    startRuleSyncLoop();
    selectCandidate(null, true);
    syncHistoryButtons();
    showToast(t('zapper_toast_enabled', undefined, 'Element Zapper enabled.'));
    if (options.fromContextMenu === true) preselectContextMenuTarget();

    const focusZapperRoot = () => {
      const rootEl = picker.active && picker.ui.root;
      if (!rootEl || typeof rootEl.focus !== 'function') return;
      try { rootEl.focus({ preventScroll: true }); } catch { rootEl.focus(); }
    };
    focusZapperRoot();
    for (const delay of [0, 50, 150]) setTimeout(focusZapperRoot, delay);

    const TOUCH_TAP_SLOP = 10;
    let touchGesture = null;

    const onMove = (event) => {
      if (!picker.active || !event || !event.isTrusted || event.pointerType === 'touch' || picker.candidateElement || shouldIgnoreTarget(event.target)) return;
      const point = getPointFromEvent(event);
      if (point) {
        picker.lastPointerX = point.x;
        picker.lastPointerY = point.y;
      }
      const el = elementFromEvent(event);
      if (el && !shouldIgnoreTarget(el)) setHighlightForElement(el);
    };

    const pickFromEvent = (event) => {
      if (!picker.active || !event || !event.isTrusted || picker.isScrolling || shouldIgnoreTarget(event.target)) return;
      interceptEvent(event);
      const now = Date.now();
      if (now - picker.lastPickAt < 120) return;
      const el = elementFromEvent(event);
      if (!el || shouldIgnoreTarget(el)) return;
      focusZapperRoot();
      picker.lastPickAt = now;
      if (event.type !== 'click') picker.pressPicked = true;
      selectCandidate(el, true);
    };

    const onPointerDown = (event) => {
      // Let touch gestures scroll natively; pick on touchend only if the finger stayed still.
      if (event && event.pointerType === 'touch') return;
      pickFromEvent(event);
    };

    const onTouchStart = (event) => {
      if (!picker.active || !event || !event.isTrusted || shouldIgnoreTarget(event.target)) return;
      if (picker.isScrolling || !event.touches || event.touches.length !== 1) {
        touchGesture = { x: 0, y: 0, moved: true };
        return;
      }
      touchGesture = { x: event.touches[0].clientX, y: event.touches[0].clientY, moved: false };
    };

    const onTouchMove = (event) => {
      if (!touchGesture) return;
      if (!event.touches || event.touches.length !== 1) {
        touchGesture.moved = true;
        return;
      }
      if (Math.hypot(event.touches[0].clientX - touchGesture.x, event.touches[0].clientY - touchGesture.y) > TOUCH_TAP_SLOP) {
        touchGesture.moved = true;
      }
    };

    const onTouchCancel = () => {
      touchGesture = null;
    };

    const onTouchEnd = (event) => {
      const gesture = touchGesture;
      touchGesture = null;
      if (!picker.active || !event || !event.isTrusted || shouldIgnoreTarget(event.target)) return;
      if (!gesture || gesture.moved || picker.isScrolling || (event.touches && event.touches.length > 0)) return;
      pickFromEvent(event);
    };

    const swallowPageEvent = (event) => {
      if (!picker.active || picker.isScrolling || shouldIgnoreTarget(event && event.target)) return;
      if (event && event.type === 'pointerup' && event.pointerType === 'touch' && (!touchGesture || touchGesture.moved)) return;
      interceptEvent(event);
    };

    // Hover must not reach the page: YouTube moves one shared preview player
    // over whichever video is under the pointer, and it would be picked instead.
    const swallowHover = (event) => {
      if (picker.active && !shouldIgnoreTarget(event.target)) event.stopPropagation();
    };

    const onClick = (event) => {
      if (!picker.active || shouldIgnoreTarget(event && event.target)) return;
      interceptEvent(event);
      if (!event || !event.isTrusted) return;
      if (picker.pressPicked) {
        picker.pressPicked = false;
        return;
      }
      pickFromEvent(event);
    };

    const onKeyDown = (event) => {
      if (!picker.active || !event || !event.isTrusted) return;
      const keyTarget = realEventTarget(event);
      if (shouldIgnoreTarget(event.target) && isTextEntryTarget(keyTarget)) return;
      if (event.key === 'Escape') {
        interceptEvent(event);
        if (picker.candidateElement) selectCandidate(null, true);
        else deactivateZapper({ removeUi: true });
      } else if ((event.key === 'ArrowUp' || event.key === 'ArrowDown') && !isTextEntryTarget(keyTarget)) {
        interceptEvent(event);
        if (event.key === 'ArrowUp') navigateParent();
        else navigateChild();
      } else if (event.key === 'Enter' && picker.candidateElement) {
        interceptEvent(event);
        confirmHide({ temporary: event.shiftKey });
      } else if (event.key === 'Enter' && !event.repeat && keyTarget?.tagName !== 'BUTTON') {
        // Nothing is picked, so Return is Cancel. A held key or a focused panel button is not.
        interceptEvent(event);
        cancelSession();
      } else if ((event.ctrlKey || event.metaKey) && (event.key === 'z' || event.key === 'Z')) {
        interceptEvent(event);
        (event.shiftKey ? redoLastZap() : undoLastZap()).catch(() => {});
      }
    };

    const moveEvent = 'PointerEvent' in window ? 'pointermove' : 'mousemove';
    const downEvent = 'PointerEvent' in window ? 'pointerdown' : 'mousedown';
    const touchPassiveOptions = { capture: true, passive: true };
    const touchActiveOptions = { capture: true, passive: false };
    const swallowEvents = ['mouseup', 'pointerup', 'dblclick', 'auxclick'];
    if (downEvent !== 'mousedown') swallowEvents.unshift('mousedown');

    listen(document, moveEvent, onMove, true);
    listen(document, moveEvent, swallowHover, true);
    for (const type of ['mouseover', 'mouseout', 'mouseenter', 'mouseleave', 'pointerover', 'pointerout', 'pointerenter', 'pointerleave',
      ...(moveEvent === 'mousemove' ? [] : ['mousemove'])]) {
      listen(window, type, swallowHover, true);
    }
    listen(document, downEvent, onPointerDown, true);
    listen(document, 'click', onClick, true);
    listen(document, 'touchstart', onTouchStart, touchPassiveOptions);
    listen(document, 'touchmove', onTouchMove, touchPassiveOptions);
    listen(document, 'touchcancel', onTouchCancel, touchPassiveOptions);
    listen(document, 'touchend', onTouchEnd, touchActiveOptions);
    for (const type of swallowEvents) {
      listen(document, type, swallowPageEvent, true);
    }
    listen(document, 'keydown', onKeyDown, true);
    listen(window, 'keydown', onKeyDown, true);

    let scrollTimer = 0;
    const syncHighlightOnViewportChange = () => {
      if (!picker.active) return;
      picker.ui.reclampPanel?.();
      if (picker.candidateElement) {
        // Reddit takes posts out of the page while they are off screen and puts
        // the same ones back, so a missing element stays picked.
        setHighlightForElement(picker.candidateElement);
        syncPanelState();
        return;
      }
      if (picker.lastPointerX >= 0 && picker.lastPointerY >= 0) {
        try {
          const el = elementAtPoint(picker.lastPointerX, picker.lastPointerY);
          if (el && !shouldIgnoreTarget(el)) return setHighlightForElement(el);
        } catch {}
      }
      clearHighlight();
    };
    const onScroll = () => {
      if (!picker.active) return;
      picker.isScrolling = true;
      if (touchGesture) touchGesture.moved = true;
      clearTimeout(scrollTimer);
      scrollTimer = setTimeout(() => {
        picker.isScrolling = false;
        syncHighlightOnViewportChange();
      }, 150);
      syncHighlightOnViewportChange();
    };

    listen(window, 'scroll', onScroll, { capture: true, passive: true });
    listen(window, 'resize', syncHighlightOnViewportChange, { passive: true });
    listen(window, 'orientationchange', syncHighlightOnViewportChange, { passive: true });
    const vv = window.visualViewport;
    if (vv && typeof vv.addEventListener === 'function') {
      listen(vv, 'scroll', onScroll, { passive: true });
      listen(vv, 'resize', syncHighlightOnViewportChange, { passive: true });
    }
    picker.cleanupFns.push(() => {
      clearTimeout(scrollTimer);
      touchGesture = null;
      picker.isScrolling = false;
    });
    return true;
  }

  function deactivateZapper(options = {}) {
    const removeUi = Boolean(options.removeUi);
    if (!picker.active && !removeUi) return;
    picker.active = false;
    selectCandidate(null, true);
    clearCleanup();
    if (removeUi) teardownUi();
    else showToast(t('zapper_toast_disabled', undefined, 'Element Zapper disabled.'));
  }

  listenWhileShown(browser.runtime.onMessage, (message, _sender, sendResponse) => {
    if (!message || typeof message !== 'object') return;
    const reply = (ok) => {
      const payload = { ok, handledBy: 'zapper-content' };
      if (typeof sendResponse === 'function') sendResponse(payload);
      return payload;
    };
    if (message.type === 'wblock:zapper:activate') {
      if (message.fromContextMenu !== true && window.top !== window) return;
      const done = activateZapper({
        fromContextMenu: message.fromContextMenu === true,
        verifiedSiteActive: message.verifiedSiteActive === true,
        initialRules: message.initialRules,
        fallbackToken: message.fallbackToken,
      }).then((activated) => reply(activated !== false), () => reply(false));
      return typeof sendResponse === 'function' ? true : done;
    }
    if (message.type === 'wblock:zapper:deactivate') {
      deactivateZapper({ removeUi: true });
      const payload = reply(true);
      return typeof sendResponse === 'function' ? true : Promise.resolve(payload);
    }
  });
  return null;
})();
