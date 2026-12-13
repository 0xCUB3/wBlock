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
      return;
    }
  } catch {}

  if (typeof browser === 'undefined' || !browser.runtime || !browser.runtime.onMessage) {
    return;
  }

  const core = globalThis.__wblockZapperCore;
  if (!core) return;

  // One copy per document. A second copy would build its own panel and its
  // own click interceptor, which swallows clicks meant for the first panel.
  if (window.__wblockZapperPickerLoaded) return;
  window.__wblockZapperPickerLoaded = true;

  const {
    STYLE_ID,
    MAX_RULES_PER_SITE,
    state: coreState,
    t,
    shouldSuppressZapperRules,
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

  const picker = {
    active: false,
    undoStack: [],
    redoStack: [],
    lastPickAt: 0,
    pressPicked: false,
    candidateElement: null,
    traversalPath: [],
    cleanupFns: [],
    lastPointerX: -1,
    lastPointerY: -1,
    isScrolling: false,
    ui: {
      root: null,
      host: null,
      shadow: null,
      highlight: null,
      toast: null,
      undoButton: null,
      redoButton: null,
      addRuleButton: null,
      parentButton: null,
      childButton: null,
      hideOnceButton: null,
    },
  };

  let isFinalizingSession = false;
  const pendingSaveOperations = new Set();

  function trackPendingSave(operationPromise) {
    let trackedPromise;
    trackedPromise = Promise.resolve(operationPromise)
      .catch(() => {})
      .finally(() => {
        pendingSaveOperations.delete(trackedPromise);
      });
    pendingSaveOperations.add(trackedPromise);
    return trackedPromise;
  }

  async function waitForPendingSaves(timeoutMs = 1500) {
    if (pendingSaveOperations.size === 0) return;
    const pending = Array.from(pendingSaveOperations);
    await Promise.race([
      Promise.allSettled(pending),
      new Promise((resolve) => setTimeout(resolve, timeoutMs))
    ]);
  }

  async function finalizeSession() {
    if (isFinalizingSession) return;
    isFinalizingSession = true;

    try {
      await waitForPendingSaves();
      // Delay teardown until after the current input/click sequence completes
      // so we don't accidentally retarget the synthetic click to the page.
      await new Promise((resolve) => setTimeout(resolve, 0));
      // The hide stylesheet stays in place, so no page reload is needed;
      // the native content blocker rules take over on the next navigation.
      deactivateZapper({ removeUi: true });
    } catch {
      deactivateZapper({ removeUi: true });
    } finally {
      isFinalizingSession = false;
    }
  }

  function cssEscape(value) {
    try {
      if (window.CSS && typeof window.CSS.escape === 'function') {
        return window.CSS.escape(value);
      }
    } catch {}
    return String(value).replace(/[^a-zA-Z0-9_-]/g, (ch) => `\\${ch}`);
  }

  function isUniqueSelector(selector) {
    try {
      return document.querySelectorAll(selector).length === 1;
    } catch {
      return false;
    }
  }

  function selectorForElement(element) {
    if (!(element instanceof Element)) return null;
    if (element === document.documentElement || element === document.body) return null;
    if (element.id) {
      const idSel = `#${cssEscape(element.id)}`;
      if (isUniqueSelector(idSel)) return idSel;
    }

    const tag = element.tagName.toLowerCase();
    const classes = Array.from(element.classList || []).filter(Boolean).slice(0, 3);
    if (classes.length > 0) {
      const classSel = `${tag}${classes.map((c) => `.${cssEscape(c)}`).join('')}`;
      if (isUniqueSelector(classSel)) return classSel;
    }

    const segments = [];
    let current = element;
    let depth = 0;
    while (current && current instanceof Element && current !== document.documentElement && depth < 12) {
      const currentTag = current.tagName.toLowerCase();
      let segment = currentTag;

      const currentId = current.id ? `#${cssEscape(current.id)}` : '';
      // A unique id anchors the path collected below it, not the ancestor itself.
      if (currentId && isUniqueSelector(`${currentTag}${currentId}`)) {
        return [`${currentTag}${currentId}`, ...segments].join(' > ');
      }

      const currentClasses = Array.from(current.classList || []).filter(Boolean).slice(0, 1);
      if (currentClasses.length) {
        segment += `.${cssEscape(currentClasses[0])}`;
      }

      const parent = current.parentElement;
      if (parent) {
        const siblingsOfType = Array.from(parent.children).filter(
          (child) => child.tagName === current.tagName
        );
        if (siblingsOfType.length > 1) {
          const index = siblingsOfType.indexOf(current) + 1;
          segment += `:nth-of-type(${index})`;
        }
      }

      segments.unshift(segment);
      const candidatePath = segments.join(' > ');
      if (isUniqueSelector(candidatePath)) return candidatePath;

      current = current.parentElement;
      depth += 1;
    }

    const fallback = segments.join(' > ');
    return fallback || null;
  }

  function shouldIgnoreTarget(target) {
    if (!(target instanceof Element)) return false;
    if (target.id === STYLE_ID || target.id === CURSOR_STYLE_ID) return true;
    return Boolean(target.closest && target.closest(`#${UI_ROOT_ID}`));
  }

  function uiButton(label, className, onActivate) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = label;
    if (className) button.className = className;
    button.addEventListener('click', (event) => {
      event.preventDefault();
      event.stopPropagation();
      event.stopImmediatePropagation();
      onActivate();
    });
    return button;
  }

  // Footer icons share one size and baseline; text glyphs like ··· sat low.
  function iconButton(pathData, label, onActivate) {
    const button = uiButton('', 'wblock-step', onActivate);
    button.title = label;
    button.setAttribute('aria-label', label);
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('viewBox', '0 0 16 16');
    svg.setAttribute('aria-hidden', 'true');
    const line = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    line.setAttribute('d', pathData);
    svg.append(line);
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
      #${UI_ROOT_ID} .wblock-history { display: flex; align-items: center; justify-content: space-evenly; }
      #${UI_ROOT_ID} .wblock-rule-form { display: flex; flex-direction: column; gap: 6px; padding: 0; }
      /* iOS zooms the page into a focused field under 16px, so the field is
         16px drawn at 13px to match the panel. */
      #${UI_ROOT_ID} .wblock-rule-form input { all: initial; box-sizing: border-box; width: calc(100% / 0.8125); height: calc(34px / 0.8125); margin: 0 calc(-100% * 0.1875 / 0.8125) calc(34px - 34px / 0.8125) 0; padding: 0 11px; border-radius: 11px; background: var(--wb-fill); color: var(--wb-text); font: 16px -apple-system, system-ui, sans-serif; transform: scale(0.8125); transform-origin: 0 0; cursor: text; -webkit-user-select: text; user-select: text; }
      #${UI_ROOT_ID} .wblock-rule-form input:focus-visible { outline: 2px solid AccentColor; outline-offset: -2px; }
      #${UI_ROOT_ID} .wblock-rule-form button { width: 100%; justify-content: center; text-align: center; min-height: 36px; padding: 8px 10px; border-radius: 9px; background: var(--wb-fill); border: 0; font-weight: 600; }
      @media (pointer: coarse) {
        #${UI_ROOT_ID} { width: 138px; gap: 4px; }
        /* Use the side padding for the three 44px tap targets. */
        #${UI_ROOT_ID} .wblock-footer { margin-inline: -6px; }
        #${UI_ROOT_ID} button, #${UI_ROOT_ID} .wblock-rule-form button { min-height: 44px; }
        #${UI_ROOT_ID} .wblock-step { flex-basis: 44px; width: 44px; min-height: 44px; }
      }
      @media (pointer: coarse) and (min-height: 420px) {
        #${UI_ROOT_ID} { gap: 8px; }
      }
      #${HIGHLIGHT_ID} { position: fixed; pointer-events: none; z-index: 2147483646; border: 2px solid var(--wb-danger); border-radius: 8px; background: var(--wb-highlight-fill); transform: translate3d(0,0,0); }
      #${TOAST_ID} { position: absolute; right: 0; bottom: calc(100% + 8px); display: none; pointer-events: none; }
      #${TOAST_ID} .wblock-toast-inner { width: max-content; max-width: 200px; padding: 8px 10px; border-radius: 12px; background: var(--wb-menu); color: var(--wb-text); font-size: 12px; line-height: 1.3; text-align: center; box-shadow: 0 8px 24px var(--wb-shadow); }
      @supports (text-box: trim-both cap alphabetic) { #${UI_ROOT_ID} button { text-box: trim-both cap alphabetic; } }
    `.trim();

    const root = document.createElement('div');
    root.id = UI_ROOT_ID;
    root.tabIndex = -1;
    root.setAttribute('role', 'dialog');
    root.setAttribute('aria-label', t('zapper_aria_label', undefined, 'wBlock Element Zapper'));

    const grip = document.createElement('div');
    grip.className = 'wblock-grip';

    const addRuleButton = uiButton(t('zapper_button_add_rule', undefined, 'Add Rule'), 'wblock-hide', () => confirmHide());
    addRuleButton.disabled = true;

    const hideOnceButton = uiButton(t('zapper_button_hide_once', undefined, 'Hide Once'), 'wblock-hide', () => confirmHide({ temporary: true }));
    hideOnceButton.disabled = true;

    const doneButton = uiButton(t('zapper_button_done', undefined, 'Done'), '', () => {
      doneButton.disabled = true;
      finalizeSession().catch(() => {});
    });

    const cancelButton = uiButton(t('zapper_button_cancel', undefined, 'Cancel'), '', () => cancelSession());

    // --- Custom CSS selector popover opens beside the picker ---
    const overflowMenu = document.createElement('div');
    overflowMenu.className = 'wblock-overflow';
    overflowMenu.inert = true;

    // The custom rule field lives in the popover. window.prompt could be
    // suppressed by Safari, which left the item with no response (#1066).
    const ruleForm = document.createElement('form');
    ruleForm.className = 'wblock-rule-form';
    const ruleInput = document.createElement('input');
    ruleInput.type = 'text';
    ruleInput.autocapitalize = 'off';
    ruleInput.autocomplete = 'off';
    ruleInput.spellcheck = false;
    ruleInput.placeholder = t('zapper_prompt_enter_selector', undefined, 'Enter CSS selector for this site');
    const ruleSubmit = document.createElement('button');
    ruleSubmit.type = 'submit';
    ruleSubmit.textContent = t('zapper_button_add_rule', undefined, 'Add Rule');
    ruleForm.append(ruleInput, ruleSubmit);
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

    function setOverflowOpen(open) {
      overflowMenu.classList.toggle('wblock-open', open);
      overflowMenu.inert = !open;
      if (open) ruleInput.focus();
      else ruleInput.blur();
    }

    function closeOverflow() {
      setOverflowOpen(false);
    }

    const footer = document.createElement('div');
    footer.className = 'wblock-footer';
    const customRuleButton = iconButton('M5.5 4.5 L2.5 8 L5.5 11.5 M10.5 4.5 L13.5 8 L10.5 11.5', t('zapper_button_add_custom_rule', undefined, 'Add Custom CSS Rule…'), () => {
      setOverflowOpen(!overflowMenu.classList.contains('wblock-open'));
    });
    const parentButton = iconButton('M3 10 L8 5 L13 10', t('zapper_button_select_parent', undefined, 'Select parent element'), () => navigateParent());
    const childButton = iconButton('M3 6 L8 11 L13 6', t('zapper_button_select_child', undefined, 'Select child element'), () => navigateChild());
    parentButton.disabled = true;
    childButton.disabled = true;
    footer.append(parentButton, customRuleButton, childButton, overflowMenu);

    const historyRow = document.createElement('div');
    historyRow.className = 'wblock-history';
    const undoButton = iconButton('M5.5 4.5 L2.5 7.5 L5.5 10.5 M3 7.5 H10 A3 3 0 0 1 10 13.5 H8', t('zapper_button_undo', undefined, 'Undo'), () => {
      closeOverflow();
      undoLastZap().catch(() => {});
    });
    undoButton.disabled = true;
    const redoButton = iconButton('M10.5 4.5 L13.5 7.5 L10.5 10.5 M13 7.5 H6 A3 3 0 0 0 6 13.5 H8', t('zapper_button_redo', undefined, 'Redo'), () => {
      closeOverflow();
      redoLastZap().catch(() => {});
    });
    redoButton.disabled = true;
    historyRow.append(undoButton, redoButton);

    const onOverflowOutside = (event) => {
      if (!overflowMenu.classList.contains('wblock-open')) return;
      if (event.target === host || footer.contains(event.target)) return;
      closeOverflow();
    };
    // Page taps reach document with the host as target; panel taps are
    // checked inside the shadow root, where the real target is visible.
    document.addEventListener('pointerdown', onOverflowOutside, true);
    shadow.addEventListener('pointerdown', onOverflowOutside, true);
    picker.cleanupFns.push(
      () => document.removeEventListener('pointerdown', onOverflowOutside, true),
      () => shadow.removeEventListener('pointerdown', onOverflowOutside, true),
    );

    const highlight = document.createElement('div');
    highlight.id = HIGHLIGHT_ID;
    highlight.style.display = 'none';

    const toast = document.createElement('div');
    toast.id = TOAST_ID;
    const toastInner = document.createElement('div');
    toastInner.className = 'wblock-toast-inner';
    toast.appendChild(toastInner);

    root.append(grip, addRuleButton, hideOnceButton, doneButton, cancelButton, footer, historyRow, toast);

    picker.ui.root = root;
    picker.ui.host = host;
    picker.ui.shadow = shadow;
    picker.ui.highlight = highlight;
    picker.ui.toast = toast;
    picker.ui.undoButton = undoButton;
    picker.ui.redoButton = redoButton;
    picker.ui.addRuleButton = addRuleButton;
    picker.ui.parentButton = parentButton;
    picker.ui.childButton = childButton;
    picker.ui.hideOnceButton = hideOnceButton;

    // --- Drag-to-move logic ---
    // A press on the panel body only arms a drag. The panel moves once the
    // pointer has travelled DRAG_THRESHOLD_PX, so taps and small jitters on
    // the panel never move it, and buttons never arm a drag at all. On release
    // it settles against the nearer side edge.
    const DRAG_THRESHOLD_PX = 6;
    let offsetX = 0;
    let offsetY = 0;
    let press = null;
    let dragStart = null;

    const placePanel = (x, y) => {
      root.style.transform = `translate(${x}px, calc(-50% + ${y}px))`;
    };

    function moveDrag(clientX, clientY) {
      if (!press) return false;
      if (!dragStart) {
        if (Math.hypot(clientX - press.x, clientY - press.y) < DRAG_THRESHOLD_PX) return false;
        const rect = root.getBoundingClientRect();
        dragStart = { ...press, offsetX, offsetY, baseLeft: rect.left - offsetX };
        root.style.transition = '';
        root.classList.add('wblock-dragging');
      }
      const width = root.offsetWidth;
      offsetX = Math.max(4 - dragStart.baseLeft, Math.min(window.innerWidth - 4 - width - dragStart.baseLeft,
        dragStart.offsetX + clientX - dragStart.x));
      // Keep room above the panel for the toast, which sits there.
      const room = window.innerHeight / 2 - root.offsetHeight / 2;
      offsetY = Math.max(-(room - 56), Math.min(room - 4, dragStart.offsetY + clientY - dragStart.y));
      placePanel(offsetX, offsetY);
      return true;
    }

    function endDrag() {
      const dragged = dragStart !== null;
      press = null;
      dragStart = null;
      root.classList.remove('wblock-dragging');
      if (!dragged) return;
      const before = root.getBoundingClientRect();
      root.classList.toggle('wblock-left', before.left + before.width / 2 < window.innerWidth / 2);
      offsetX = 0;
      placePanel(0, offsetY);
      const shift = before.left - root.getBoundingClientRect().left;
      if (!shift) return;
      // Start from where the finger let go and glide to the edge.
      root.style.transition = 'none';
      placePanel(shift, offsetY);
      root.getBoundingClientRect();
      root.style.transition = 'transform var(--dur-move) var(--ease)';
      placePanel(0, offsetY);
    }

    const onPanelPointerDown = (e) => {
      if (e.target.closest('button, .wblock-overflow')) return;
      press = { x: e.clientX, y: e.clientY };
    };
    const onPanelTouchStart = (e) => {
      if (e.target.closest('button, .wblock-overflow')) return;
      if (e.touches.length !== 1) return;
      press = { x: e.touches[0].clientX, y: e.touches[0].clientY };
    };
    const onDocPointerMove = (e) => { if (moveDrag(e.clientX, e.clientY)) e.preventDefault(); };
    const onDocTouchMove = (e) => { if (e.touches[0] && moveDrag(e.touches[0].clientX, e.touches[0].clientY)) e.preventDefault(); };
    const onDocPointerEnd = () => endDrag();

    root.addEventListener('pointerdown', onPanelPointerDown);
    root.addEventListener('touchstart', onPanelTouchStart, { passive: true });
    document.addEventListener('pointermove', onDocPointerMove, { passive: false });
    document.addEventListener('touchmove', onDocTouchMove, { passive: false });
    document.addEventListener('pointerup', onDocPointerEnd, true);
    document.addEventListener('pointercancel', onDocPointerEnd, true);
    document.addEventListener('touchend', onDocPointerEnd, true);
    document.addEventListener('touchcancel', onDocPointerEnd, true);

    picker.cleanupFns.push(
      () => root.removeEventListener('pointerdown', onPanelPointerDown),
      () => root.removeEventListener('touchstart', onPanelTouchStart),
      () => document.removeEventListener('pointermove', onDocPointerMove, { passive: false }),
      () => document.removeEventListener('touchmove', onDocTouchMove, { passive: false }),
      () => document.removeEventListener('pointerup', onDocPointerEnd, true),
      () => document.removeEventListener('pointercancel', onDocPointerEnd, true),
      () => document.removeEventListener('touchend', onDocPointerEnd, true),
      () => document.removeEventListener('touchcancel', onDocPointerEnd, true),
    );

    shadow.append(uiStyle, highlight, root);
    (document.documentElement || document).appendChild(host);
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
    showToast._timer = setTimeout(() => {
      toast.style.display = 'none';
    }, 1400);
  }

  function setHighlightForElement(element) {
    ensureUi();
    const highlight = picker.ui.highlight;
    if (!highlight) return;
    if (!(element instanceof Element) || !element.isConnected || shouldIgnoreTarget(element)) {
      highlight.style.display = 'none';
      return;
    }
    const rect = element.getBoundingClientRect();
    if (!rect || rect.width <= 0 || rect.height <= 0) {
      highlight.style.display = 'none';
      return;
    }
    const top = Math.max(0, rect.top);
    const left = Math.max(0, rect.left);
    const right = Math.min(window.innerWidth, rect.right);
    const bottom = Math.min(window.innerHeight, rect.bottom);
    if (bottom <= top || right <= left) {
      highlight.style.display = 'none';
      return;
    }
    highlight.style.display = 'block';
    highlight.style.top = `${top}px`;
    highlight.style.left = `${left}px`;
    highlight.style.width = `${right - left}px`;
    highlight.style.height = `${bottom - top}px`;
  }

  function clearHighlight() {
    if (picker.ui.highlight) picker.ui.highlight.style.display = 'none';
  }

  function getPointFromEvent(event) {
    if (event && typeof event.clientX === 'number' && typeof event.clientY === 'number') {
      return { x: event.clientX, y: event.clientY };
    }
    if (event && event.touches && event.touches[0]) {
      return { x: event.touches[0].clientX, y: event.touches[0].clientY };
    }
    return null;
  }

  function elementFromEvent(event) {
    const point = getPointFromEvent(event);
    if (!point) return null;
    try {
      return document.elementFromPoint(point.x, point.y);
    } catch {
      return null;
    }
  }

  function isValidCssSelector(selector) {
    try {
      document.createDocumentFragment().querySelector(selector);
      return true;
    } catch {
      return false;
    }
  }

  function parseManualRuleInput(input) {
    const raw = String(input || '').trim();
    if (!raw) {
      return { selector: '', error: t('zapper_error_enter_selector', undefined, 'Enter a CSS selector.') };
    }

    let selector = raw;
    if (raw.includes('{')) {
      const openIndex = raw.indexOf('{');
      const closeIndex = raw.lastIndexOf('}');
      if (closeIndex <= openIndex) {
        return { selector: '', error: t('zapper_error_rule_syntax_invalid', undefined, 'CSS rule syntax is invalid.') };
      }
      if (raw.slice(closeIndex + 1).trim().length > 0) {
        return { selector: '', error: t('zapper_error_rule_syntax_invalid', undefined, 'CSS rule syntax is invalid.') };
      }
      selector = raw.slice(0, openIndex).trim();
    } else if (raw.includes('}')) {
      return { selector: '', error: t('zapper_error_rule_syntax_invalid', undefined, 'CSS rule syntax is invalid.') };
    }

    if (!selector) {
      return { selector: '', error: t('zapper_error_enter_selector', undefined, 'Enter a CSS selector.') };
    }
    if (selector.length > 512) {
      return { selector: '', error: t('zapper_error_selector_too_long', undefined, 'Selector is too long.') };
    }
    if (!isValidCssSelector(selector)) {
      return { selector: '', error: t('zapper_error_selector_syntax_invalid', undefined, 'Selector syntax is invalid.') };
    }

    return { selector, error: '' };
  }

  async function addSelectorRule(selector, options = {}) {
    const normalized = (selector || '').trim();
    if (!normalized) return false;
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
      coreState.rules = coreState.rules.concat([normalized]).slice(0, MAX_RULES_PER_SITE);
      coreState.rules = (await trackPendingSave(saveRulesForHost(coreState.host, coreState.rules, { added: [normalized], removed: [] }))) ?? coreState.rules;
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

  function addCleanup(fn) {
    picker.cleanupFns.push(fn);
  }

  function teardownUi() {
    clearTimeout(showToast._timer);
    // The host carries the shadow root with the panel, highlight, and toast.
    try {
      if (picker.ui.host) picker.ui.host.remove();
      const hostEl = document.getElementById(UI_ROOT_ID);
      if (hostEl) hostEl.remove();
    } catch {}

    for (const key of Object.keys(picker.ui)) picker.ui[key] = null;
  }

  function clearCleanup() {
    const fns = picker.cleanupFns.slice();
    picker.cleanupFns = [];
    for (const fn of fns) {
      try {
        fn();
      } catch {}
    }
  }

  function interceptEvent(event) {
    if (!event) return;
    event.preventDefault();
    event.stopPropagation();
    if (typeof event.stopImmediatePropagation === 'function') {
      event.stopImmediatePropagation();
    }
  }

  // Events from the closed shadow root reach document with the host as
  // target; the focused field inside is the real one.
  function realEventTarget(event) {
    const target = event && event.target;
    if (target && target === picker.ui.host && picker.ui.shadow) {
      return picker.ui.shadow.activeElement || target;
    }
    return target;
  }

  function isTextEntryTarget(target) {
    if (!(target instanceof Element)) return false;
    if (target.isContentEditable) return true;
    return target.matches('textarea, select, input:not([type=button]):not([type=checkbox]):not([type=radio]):not([type=submit]):not([type=reset]):not([type=range]):not([type=color]):not([type=file]):not([type=image])');
  }

  function isZapperBoundary(el) {
    return !el || el === document.body || el === document.documentElement;
  }

  function syncPanelState() {
    const ready = Boolean(picker.candidateElement);
    for (const button of [picker.ui.addRuleButton, picker.ui.hideOnceButton]) {
      if (!button) continue;
      button.disabled = !ready;
      button.classList.toggle('wblock-ready', ready);
    }
    if (picker.ui.parentButton) picker.ui.parentButton.disabled = !ready || isZapperBoundary(picker.candidateElement.parentElement);
    if (picker.ui.childButton) picker.ui.childButton.disabled = picker.traversalPath.length === 0;
  }

  function enterRefineMode(element) {
    picker.candidateElement = element;
    picker.traversalPath = [];
    setHighlightForElement(element);
    syncPanelState();
  }

  function clearSelection() {
    picker.candidateElement = null;
    picker.traversalPath = [];
    clearHighlight();
    syncPanelState();
  }

  function navigateParent() {
    const candidate = picker.candidateElement;
    if (!candidate) return;
    const parent = candidate.parentElement;
    if (isZapperBoundary(parent)) return;
    picker.traversalPath.push(candidate);
    picker.candidateElement = parent;
    setHighlightForElement(parent);
    syncPanelState();
  }

  function navigateChild() {
    if (picker.traversalPath.length === 0) return;
    picker.candidateElement = picker.traversalPath.pop();
    setHighlightForElement(picker.candidateElement);
    syncPanelState();
  }

  // Add Rule saves a permanent rule; Hide Once (temporary) lasts until reload.
  function confirmHide(options = {}) {
    const el = picker.candidateElement;
    if (!el) return;
    const selector = selectorForElement(el);
    clearSelection();
    if (!selector) {
      showToast(t('zapper_toast_unable_create_rule', undefined, 'Unable to create a rule for that element.'));
      return;
    }
    addSelectorRule(selector, { temporary: options.temporary === true }).catch(() => {});
  }

  // Element under the last right click, used by the "Zap Element" context
  // menu to preselect its target. Cleared as soon as it is consumed.
  let lastContextMenuTarget = null;
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('contextmenu', (event) => {
      lastContextMenuTarget = event.target instanceof Element ? event.target : null;
      globalThis.__wblockLastContextMenuTarget = lastContextMenuTarget;
    }, true);
  }

  function preselectContextMenuTarget() {
    const el = lastContextMenuTarget || globalThis.__wblockLastContextMenuTarget || null;
    lastContextMenuTarget = null;
    globalThis.__wblockLastContextMenuTarget = null;
    if (!el || !el.isConnected || shouldIgnoreTarget(el)) return;
    enterRefineMode(el);
  }

  async function activateZapper(options = {}) {
    if (options.verifiedSiteActive === true) {
      coreState.verifiedSiteActive = true;
    }
    if (picker.active) {
      if (options.fromContextMenu === true) preselectContextMenuTarget();
      return true;
    }
    // Refresh from native before activating so site-disable / pause state is current.
    await reloadRulesAndApplyCoalesced({ forceNative: true }).catch(() => {});
    if (await shouldSuppressZapperRules(coreState.host)) {
      return false;
    }
    ensureUi();
    const cursorStyle = document.createElement('style');
    cursorStyle.id = CURSOR_STYLE_ID;
    cursorStyle.textContent = '*, *::before, *::after { cursor: crosshair !important; }';
    (document.head || document.documentElement || document).appendChild(cursorStyle);
    addCleanup(() => {
      try {
        cursorStyle.remove();
        const stale = document.getElementById(CURSOR_STYLE_ID);
        if (stale) stale.remove();
      } catch {}
    });
    picker.active = true;
    startRuleSyncLoop();
    picker.undoStack = [];
    picker.redoStack = [];
    picker.lastPickAt = 0;
    picker.pressPicked = false;
    clearSelection();
    picker.lastPointerX = -1;
    picker.lastPointerY = -1;
    picker.isScrolling = false;
    syncHistoryButtons();
    showToast(t('zapper_toast_enabled', undefined, 'Element Zapper enabled.'));
    if (options.fromContextMenu === true) preselectContextMenuTarget();

    // After the popup closes, keyboard focus stays on Safari's chrome.
    // Without explicit focus, keydown events (like Escape) never reach our
    // listeners. Retry briefly so Activate works even if the first focus is stolen.
    const focusZapperRoot = () => {
      if (!picker.active) return;
      const rootEl = picker.ui.root;
      if (rootEl && typeof rootEl.focus === 'function') {
        try {
          rootEl.focus({ preventScroll: true });
        } catch {
          rootEl.focus();
        }
      }
    };
    focusZapperRoot();
    setTimeout(focusZapperRoot, 0);
    setTimeout(focusZapperRoot, 50);
    setTimeout(focusZapperRoot, 150);

    const onMove = (event) => {
      if (!picker.active) return;
      if (picker.candidateElement) return;
      if (shouldIgnoreTarget(event && event.target)) return;
      const point = getPointFromEvent(event);
      if (point) {
        picker.lastPointerX = point.x;
        picker.lastPointerY = point.y;
      }
      const el = elementFromEvent(event);
      if (!el || shouldIgnoreTarget(el)) return;
      setHighlightForElement(el);
    };

    const pickFromEvent = (event) => {
      if (!picker.active) return;
      if (picker.isScrolling) return;
      if (shouldIgnoreTarget(event && event.target)) return;
      interceptEvent(event);
      const now = Date.now();
      if (now - picker.lastPickAt < 120) return;
      const el = elementFromEvent(event);
      if (!el || shouldIgnoreTarget(el)) return;
      focusZapperRoot();
      picker.lastPickAt = now;
      // The click that ends this press must not count as a second tap.
      if (event.type !== 'click') picker.pressPicked = true;
      const current = picker.candidateElement;
      if (current && current.contains(el)) {
        navigateParent();
      } else {
        enterRefineMode(el);
      }
    };

    // Swallow secondary pointer/mouse/double-click events on page elements so
    // media players (e.g. YouTube fullscreen on dblclick, YouTube Music play on
    // mousedown/pointerup) cannot react while picking.
    const swallowPageEvent = (event) => {
      if (!picker.active) return;
      if (picker.isScrolling) return;
      if (shouldIgnoreTarget(event && event.target)) return;
      interceptEvent(event);
    };

    // Prevent navigation/actions that fire on click (e.g. <a href=...>) while
    // the zapper is active. On iOS Safari, preventing pointer/touch events
    // alone does not always cancel the subsequent click.
    const onClick = (event) => {
      if (!picker.active) return;
      if (shouldIgnoreTarget(event && event.target)) return;
      interceptEvent(event);

      // A slow tap's click lands well after its press; a timer let it through
      // as a second tap, which climbed one parent per slow tap.
      if (picker.pressPicked) {
        picker.pressPicked = false;
        return;
      }
      pickFromEvent(event);
    };

    const onKeyDown = (event) => {
      if (!picker.active) return;
      if (!event) return;
      // Typing in the panel's rule field must not pick, hide, or close.
      const keyTarget = realEventTarget(event);
      if (shouldIgnoreTarget(event.target) && isTextEntryTarget(keyTarget)) return;
      if (event.key === 'Escape') {
        interceptEvent(event);
        if (picker.candidateElement) {
          clearSelection();
        } else {
          deactivateZapper({ removeUi: true });
        }
        return;
      }
      // ArrowUp selects the parent, ArrowDown returns to the child picked last.
      // Arrows typed into page fields keep their normal caret movement.
      if ((event.key === 'ArrowUp' || event.key === 'ArrowDown') && !isTextEntryTarget(keyTarget)) {
        interceptEvent(event);
        if (event.key === 'ArrowUp') navigateParent();
        else navigateChild();
        return;
      }
      if (event.key === 'Enter' && picker.candidateElement) {
        interceptEvent(event);
        confirmHide({ temporary: event.shiftKey });
        return;
      }
      if ((event.ctrlKey || event.metaKey) && (event.key === 'z' || event.key === 'Z')) {
        interceptEvent(event);
        (event.shiftKey ? redoLastZap() : undoLastZap()).catch(() => {});
      }
    };

    const moveEvent = 'PointerEvent' in window ? 'pointermove' : 'mousemove';
    const downEvent = 'PointerEvent' in window ? 'pointerdown' : 'mousedown';
    const touchOptions = { capture: true, passive: false };
    const swallowEvents = ['mouseup', 'pointerup', 'dblclick', 'auxclick', 'touchend'];
    if (downEvent !== 'mousedown') swallowEvents.unshift('mousedown');

    document.addEventListener(moveEvent, onMove, true);
    document.addEventListener(downEvent, pickFromEvent, true);
    document.addEventListener('click', onClick, true);
    // Ensure preventDefault works for touch-driven clicks.
    document.addEventListener('touchstart', pickFromEvent, touchOptions);
    for (const type of swallowEvents) {
      document.addEventListener(type, swallowPageEvent, type === 'touchend' ? touchOptions : true);
    }
    document.addEventListener('keydown', onKeyDown, true);
    window.addEventListener('keydown', onKeyDown, true);

    addCleanup(() => document.removeEventListener(moveEvent, onMove, true));
    addCleanup(() => document.removeEventListener(downEvent, pickFromEvent, true));
    addCleanup(() => document.removeEventListener('click', onClick, true));
    addCleanup(() => document.removeEventListener('touchstart', pickFromEvent, touchOptions));
    for (const type of swallowEvents) {
      addCleanup(() => document.removeEventListener(type, swallowPageEvent, type === 'touchend' ? touchOptions : true));
    }
    addCleanup(() => document.removeEventListener('keydown', onKeyDown, true));
    addCleanup(() => window.removeEventListener('keydown', onKeyDown, true));

    let scrollTimer = 0;
    const syncHighlightOnViewportChange = () => {
      if (!picker.active) return;
      if (picker.candidateElement) {
        if (!picker.candidateElement.isConnected) clearSelection();
        else setHighlightForElement(picker.candidateElement);
      } else if (picker.lastPointerX >= 0 && picker.lastPointerY >= 0) {
        try {
          const el = document.elementFromPoint(picker.lastPointerX, picker.lastPointerY);
          if (el && !shouldIgnoreTarget(el)) setHighlightForElement(el);
          else clearHighlight();
        } catch {
          clearHighlight();
        }
      } else {
        clearHighlight();
      }
    };
    const onScroll = () => {
      if (!picker.active) return;
      picker.isScrolling = true;
      clearTimeout(scrollTimer);
      scrollTimer = setTimeout(() => {
        picker.isScrolling = false;
        syncHighlightOnViewportChange();
      }, 150);
      syncHighlightOnViewportChange();
    };

    window.addEventListener('scroll', onScroll, { capture: true, passive: true });
    window.addEventListener('resize', syncHighlightOnViewportChange, { passive: true });
    const vv = window.visualViewport;
    if (vv && typeof vv.addEventListener === 'function') {
      vv.addEventListener('scroll', onScroll, { passive: true });
      vv.addEventListener('resize', syncHighlightOnViewportChange, { passive: true });
    }
    addCleanup(() => {
      window.removeEventListener('scroll', onScroll, true);
      window.removeEventListener('resize', syncHighlightOnViewportChange);
      if (vv && typeof vv.removeEventListener === 'function') {
        vv.removeEventListener('scroll', onScroll);
        vv.removeEventListener('resize', syncHighlightOnViewportChange);
      }
      clearTimeout(scrollTimer);
      picker.isScrolling = false;
    });
    return true;
  }

  function deactivateZapper(options = {}) {
    const removeUi = Boolean(options.removeUi);
    if (!picker.active && !removeUi) return;
    picker.active = false;
    clearSelection();
    clearCleanup();
    if (removeUi) {
      teardownUi();
      return;
    }

    showToast(t('zapper_toast_disabled', undefined, 'Element Zapper disabled.'));
  }

  listenWhileShown(browser.runtime.onMessage, (message, _sender, sendResponse) => {
    if (!message || typeof message !== 'object') return;
    if (message.type === 'wblock:zapper:activate') {
      // Activation may reach every frame of the tab. Only the top frame builds
      // the panel; a context-menu activation targets the frame that was clicked.
      if (message.fromContextMenu !== true && window.top !== window) return;
      const reply = (payload) => {
        if (typeof sendResponse === 'function') sendResponse(payload);
        return payload;
      };
      const done = activateZapper({
        fromContextMenu: message.fromContextMenu === true,
        verifiedSiteActive: message.verifiedSiteActive === true,
      }).then(
        (activated) => reply({ ok: activated !== false, handledBy: 'zapper-content' }),
        () => reply({ ok: false, handledBy: 'zapper-content' })
      );
      return typeof sendResponse === 'function' ? true : done;
    }
    if (message.type === 'wblock:zapper:deactivate') {
      deactivateZapper({ removeUi: true });
      const payload = { ok: true, handledBy: 'zapper-content' };
      if (typeof sendResponse === 'function') {
        sendResponse(payload);
        return true;
      }
      return Promise.resolve(payload);
    }
  });
})();
