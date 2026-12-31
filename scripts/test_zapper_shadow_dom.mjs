// Behavioral tests for Element Zapper Shadow DOM support across zapper-content.js,
// zapper-picker.js, content.js, background.js, popup.js, and the iOS Share Sheet shim.
//
// Run: node scripts/test_zapper_shadow_dom.mjs

import path from "node:path";
import vm from "node:vm";
import { readFileSync } from "node:fs";
import {
  createFakeTimers,
  createSuite,
  makeBackgroundHarness,
  makeStorageLocal,
  readRepo,
  repoRoot,
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("zapper shadow DOM checks");
const { check } = suite;
const VARIANTS = [["extension-src", path.join(repoRoot, "extension-src")], ["minified bundle", resDir]];

function isValidCss(raw) {
  const sel = String(raw || "").trim();
  if (!sel || /[\0\r\n{}]/.test(sel) || /\/\*/.test(sel.replace(/\\[^]/g, ""))) return false;
  let q = "", p = 0, b = 0;
  for (let i = 0; i < sel.length; i += 1) {
    const ch = sel[i];
    if (q) { if (ch === "\\") i += 1; else if (ch === q) q = ""; continue; }
    if (ch === "\\") { i += 1; continue; }
    if (ch === "'" || ch === "\"") q = ch;
    else if (ch === "(") p += 1;
    else if (ch === ")") { if (!p--) return false; }
    else if (ch === "[") b += 1;
    else if (ch === "]") { if (!b--) return false; }
  }
  return !q && !p && !b && !/^[>+~]|[>+~]$|[>+~]{2,}/.test(sel.replace(/'[^']*'|"[^"]*"/g, ""));
}

function matchCompound(el, compound) {
  if (!el || el.nodeType !== 1) return false;
  let rest = compound.trim();
  if (!rest) return false;
  if (rest === "*") return true;
  const nth = /:nth-of-type\((\d+)\)/.exec(rest);
  if (nth) {
    const parent = el.parentElement || (el.parentNode?.isShadowRoot ? el.parentNode : null);
    if (!parent || parent.children.filter((c) => c.tagName === el.tagName).indexOf(el) + 1 !== Number(nth[1])) return false;
    rest = rest.replace(nth[0], "");
  }
  rest = rest.replace(/\[\s*([a-zA-Z0-9_:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\]]+)))?\s*\]/g, (_, name, dq, sq, bare) => {
    const val = el.getAttribute(name), exp = dq ?? sq ?? bare;
    if (val === null || (exp !== undefined && val !== exp)) rest = "\0";
    return "";
  });
  if (rest.includes("\0")) return false;
  rest = rest.replace(/#([a-zA-Z0-9_-]+)/g, (_, id) => (el.id === id ? "" : "\0"));
  rest = rest.replace(/\.([a-zA-Z0-9_-]+)/g, (_, cls) => (el.classList.contains(cls) ? "" : "\0"));
  if (rest.includes("\0")) return false;
  rest = rest.trim();
  return !rest || rest === "*" || el.localName === rest.toLowerCase();
}

function matchSelector(el, sel, boundary) {
  return sel.split(",").some((branch) => {
    const tokens = branch.trim().replace(/\s*>\s*/g, " > ").split(/\s+/).filter(Boolean);
    if (!tokens.length || !matchCompound(el, tokens[tokens.length - 1])) return false;
    let cur = el;
    for (let i = tokens.length - 2; i >= 0; i -= 1) {
      if (tokens[i] === ">") {
        cur = cur.parentElement;
        if (!cur || cur === boundary || !matchCompound(cur, tokens[--i])) return false;
      } else {
        while ((cur = cur.parentElement) && cur !== boundary && !matchCompound(cur, tokens[i]));
        if (!cur || cur === boundary) return false;
      }
    }
    return true;
  });
}

function createHarness({ hostname = "www.reddit.com", nativeRules = [], inheritedRules = [], timers = null } = {}) {
  const docL = new Map(), winL = new Map(), rtL = [], observers = new Set();
  const native = { rules: [...nativeRules], inheritedRules: [...inheritedRules], disabled: false, failGetRules: false, siteDisabledResponder: null, syncCalls: [], setStylesCalls: [], getRulesCalls: 0 };
  let storageData = {}, docPointHit = null;
  const addL = (m) => (t, fn) => (m.get(t) ?? m.set(t, []).get(t)).push(fn);
  const remL = (m) => (t, fn) => m.set(t, (m.get(t) || []).filter((c) => c !== fn));

  function notify(record, target) {
    const chain = [];
    for (let n = target; n; n = n.parentNode) chain.push(n);
    for (const obs of observers) {
      if (obs.targets.some((e) => (e.target === target || (e.opts.subtree && chain.includes(e.target)))
        && ((record.type === "childList" && e.opts.childList) || (record.type === "attributes" && e.opts.attributes && (!e.opts.attributeFilter || e.opts.attributeFilter.includes(record.attributeName)))))) {
        obs.enqueue(record);
      }
    }
  }

  class NodeBase {
    constructor(nodeType) { this.nodeType = nodeType; this.parentNode = null; this.children = []; this.childNodes = []; }
    get parentElement() { return this.parentNode instanceof El ? this.parentNode : null; }
    get isConnected() {
      for (let n = this; n; n = n.parentNode) {
        if (n === doc || n === html) return true;
        if (n.isShadowRoot) return Boolean(n.host?.isConnected);
      }
      return false;
    }
    getRootNode() { let n = this; while (n.parentNode) n = n.parentNode; return n === html ? doc : n; }
  }

  class TreeContainer extends NodeBase {
    appendChild(n) {
      if (n.parentNode) n.parentNode.removeChild(n);
      n.parentNode = this; this.childNodes.push(n);
      if (n.nodeType === 1) this.children.push(n);
      notify({ type: "childList", target: this, addedNodes: [n], removedNodes: [] }, this);
      return n;
    }
    append(...nodes) { for (const n of nodes) this.appendChild(n); }
    removeChild(n) {
      this.childNodes = this.childNodes.filter((c) => c !== n);
      this.children = this.children.filter((c) => c !== n);
      n.parentNode = null;
      notify({ type: "childList", target: this, addedNodes: [], removedNodes: [n] }, this);
      return n;
    }
    querySelectorAll(sel) {
      if (!isValidCss(sel)) throw new Error(`Invalid selector: ${sel}`);
      const out = [];
      const walk = (n) => { for (const c of n.children) { if (matchSelector(c, sel, this)) out.push(c); walk(c); } };
      walk(this);
      return out;
    }
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  }

  class TextNode extends NodeBase { constructor(t = "") { super(3); this.textContent = t; } }

  class ShadowRootNode extends TreeContainer {
    constructor(host, mode) { super(11); this.isShadowRoot = true; this.host = host; this.mode = mode; this.activeElement = null; this._hit = null; }
    elementFromPoint(x, y) { return typeof this._hit === "function" ? this._hit(x, y) : this._hit; }
    addEventListener() {} removeEventListener() {}
  }

  class El extends TreeContainer {
    constructor(tag) {
      super(1);
      this.localName = String(tag).toLowerCase(); this.tagName = this.localName.toUpperCase();
      this.id = this.textContent = this.value = "";
      this.style = {}; this.sheet = this.shadowRoot = this._closedShadow = null;
      this.tabIndex = 0; this.disabled = this.inert = false; this._attrs = new Map(); this._cls = new Set(); this._ls = new Map();
      const cls = this._cls;
      this.classList = {
        add(...names) { for (const n of names) if (n) cls.add(n); },
        remove(...names) { for (const n of names) cls.delete(n); },
        contains: (n) => cls.has(n),
        toggle(n, force) { const on = force === undefined ? !cls.has(n) : Boolean(force); if (on) cls.add(n); else cls.delete(n); return on; },
        [Symbol.iterator]: () => cls.values(),
      };
    }
    get className() { return [...this._cls].join(" "); }
    set className(val) { this._cls.clear(); for (const c of String(val || "").split(/\s+/).filter(Boolean)) this._cls.add(c); }
    setAttribute(name, value) {
      const val = String(value); this._attrs.set(name, val);
      if (name === "id") this.id = val;
      if (name === "class") this.className = val;
      notify({ type: "attributes", target: this, attributeName: name }, this);
    }
    getAttribute(name) { return name === "id" ? (this.id || null) : name === "class" ? (this.className || null) : (this._attrs.get(name) ?? null); }
    hasAttribute(name) { return this.getAttribute(name) !== null; }
    remove() { this.parentNode?.removeChild(this); }
    attachShadow({ mode } = { mode: "open" }) {
      const sr = new ShadowRootNode(this, mode); this._closedShadow = sr; this.shadowRoot = mode === "open" ? sr : null; return sr;
    }
    addEventListener(t, fn) { (this._ls.get(t) ?? this._ls.set(t, []).get(t)).push(fn); }
    removeEventListener(t, fn) { this._ls.set(t, (this._ls.get(t) || []).filter((c) => c !== fn)); }
    matches(sel) { return isValidCss(sel) && matchSelector(this, sel, null); }
    closest(sel) { for (let n = this; n instanceof El; n = n.parentElement) if (n.matches(sel)) return n; return null; }
    getBoundingClientRect() { return { top: 20, left: 20, width: 120, height: 40, right: 140, bottom: 60 }; }
    focus() { const r = this.getRootNode(); if (r) r.activeElement = this; }
    blur() {}
  }

  class Observer {
    constructor(cb) { this.cb = cb; this.targets = []; this.q = []; this.sched = false; }
    observe(target, opts = {}) { this.targets.push({ target, opts }); observers.add(this); }
    disconnect() { this.targets = []; this.q = []; observers.delete(this); }
    takeRecords() { return this.q.splice(0); }
    enqueue(r) {
      this.q.push(r);
      if (!this.sched) {
        this.sched = true;
        queueMicrotask(() => { this.sched = false; if (this.q.length) this.cb(this.q.splice(0), this); });
      }
    }
  }

  const html = new El("html"), head = new El("head"), body = new El("body");
  html.append(head, body);
  const doc = {
    nodeType: 9, documentElement: html, head, body, readyState: "complete", visibilityState: "visible", title: "Test",
    createElement: (t) => new El(t), createElementNS: (_, t) => new El(t), createTextNode: (t) => new TextNode(t),
    createDocumentFragment: () => ({ querySelector(s) { if (!isValidCss(s)) throw new Error(`Invalid: ${s}`); return null; } }),
    getElementById: (id) => { const f = (n) => { for (const c of n.children) { if (c.id === id) return c; const r = f(c); if (r) return r; } return null; }; return f(html); },
    querySelectorAll: (s) => html.querySelectorAll(s), querySelector: (s) => html.querySelector(s),
    elementFromPoint: (x, y) => (typeof docPointHit === "function" ? docPointHit(x, y) : docPointHit),
    addEventListener: addL(docL), removeEventListener: remL(docL),
  };
  html.parentNode = doc;

  const setT = timers ? timers.setTimeout : setTimeout, clrT = timers ? timers.clearTimeout : clearTimeout;
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} }, setTimeout: setT, clearTimeout: clrT,
    setInterval: timers ? timers.setInterval : (() => 1), clearInterval: timers ? timers.clearInterval : (() => {}),
    requestAnimationFrame: (cb) => setT(cb, 0), cancelAnimationFrame: (id) => clrT(id), Date: timers ? timers.Date : Date,
    Promise, Math, Number, Array, Set, Map, String, Boolean, Object, JSON, URL, URLSearchParams,
    Element: El, Node: NodeBase, PointerEvent: function PointerEvent() {}, MutationObserver: Observer,
    CSS: { escape: (v) => String(v).replace(/([^a-zA-Z0-9_-])/g, "\\$1") },
    getComputedStyle: () => ({ getPropertyValue: () => "" }), navigator: { userAgent: "test" },
    location: { hostname, protocol: "https:", pathname: "/", href: `https://${hostname}/`, origin: `https://${hostname}`, search: "" },
    history: { state: null, replaceState() {} }, innerWidth: 1000, innerHeight: 800, document: doc,
    addEventListener: addL(winL), removeEventListener: remL(winL),
    browser: {
      i18n: { getMessage: () => "" },
      storage: { local: { get: async (k) => (typeof k === "string" ? { [k]: storageData[k] } : { ...storageData }), set: async (o) => Object.assign(storageData, o), remove: async (k) => delete storageData[k] } },
      runtime: {
        sendMessage: async (msg) => {
          if (msg.action === "wblock:getSiteDisabledState") {
            return native.siteDisabledResponder ? native.siteDisabledResponder(msg) : { ok: true, disabled: false };
          }
          if (msg.action === "wblock:zapper:getRules") {
            native.getRulesCalls += 1;
            if (native.failGetRules) return { ok: false };
            return { ok: true, rules: [...native.rules], inheritedRules: [...native.inheritedRules], disabled: native.disabled, paused: false };
          }
          if (msg.action === "wblock:zapper:syncRules") {
            native.syncCalls.push(msg);
            if (msg.added !== undefined || msg.removed !== undefined) {
              const rem = new Set(msg.removed ?? []);
              native.rules = native.rules.filter((r) => !rem.has(r));
              for (const r of msg.added ?? []) if (!native.rules.includes(r)) native.rules.push(r);
            } else native.rules = [...(msg.rules ?? [])];
            return { ok: true, rules: [...native.rules] };
          }
          if (msg.action === "wblock:zapper:setStyles") { native.setStylesCalls.push([...(msg.selectors || [])]); return { ok: true }; }
          return { ok: true };
        },
        onMessage: { addListener: (fn) => rtL.push(fn), removeListener: (fn) => { const i = rtL.indexOf(fn); if (i >= 0) rtL.splice(i, 1); } },
      },
    },
  };
  sandbox.window = sandbox.top = sandbox.globalThis = sandbox;
  vm.createContext(sandbox);

  const pathFor = (node) => {
    const path = []; let closedHost = null;
    for (let n = node; n; n = n.parentNode || (n.isShadowRoot ? n.host : null)) {
      path.push(n);
      if (n.isShadowRoot && n.mode === "closed") closedHost = n.host;
    }
    path.push(sandbox);
    return closedHost ? path.slice(path.indexOf(closedHost)) : path;
  };
  const dispatchDoc = (type, { target = body, deepTarget = null, isTrusted = true, ...extra } = {}) => {
    const cp = pathFor(deepTarget || target);
    const ev = { type, target: cp[0] instanceof NodeBase ? cp[0] : target, clientX: 40, clientY: 40, isTrusted,
      defaultPrevented: false, stopped: false, immediateStopped: false, composedPath: () => cp,
      preventDefault() { this.defaultPrevented = true; }, stopPropagation() { this.stopped = true; }, stopImmediatePropagation() { this.immediateStopped = true; }, ...extra };
    for (const fn of [...(docL.get(type) ?? [])]) fn(ev);
    return ev;
  };
  const dispatchWin = (type, extra = {}) => { const ev = { type, isTrusted: true, ...extra }; for (const fn of [...(winL.get(type) ?? [])]) fn(ev); return ev; };
  const dispatchRuntime = async (msg) => {
    for (const fn of [...rtL]) {
      const res = await new Promise((resolve) => {
        let done = false; const fin = (v) => { if (!done) { done = true; resolve(v); } };
        const ret = fn(msg, {}, fin);
        if (ret === true) return;
        if (ret?.then) ret.then(fin, () => fin(undefined));
        else fin(ret);
      });
      if (res !== undefined) return res;
    }
  };
  return { sandbox, document: doc, body, native, observers, setDocPointHit: (fn) => { docPointHit = fn; }, el: (t) => new El(t), txt: (t) => new TextNode(t), dispatchDoc, dispatchWin, dispatchRuntime };
}

const getPanel = (env) => {
  const host = env.document.getElementById("wblock-zapper-root"), sr = host?._closedShadow;
  const root = sr?.children?.find((c) => c.id === "wblock-zapper-root");
  const acts = root?.children?.find((c) => c.className === "wblock-actions")?.children || [];
  const foot = root?.children?.find((c) => c.className === "wblock-footer")?.children || [];
  const hist = root?.children?.find((c) => c.className === "wblock-history")?.children || [];
  const toast = root?.children?.find((c) => c.id === "wblock-zapper-toast")?.children?.[0];
  const form = foot[3]?.children?.[0];
  return { host, highlight: sr?.children?.find((c) => c.id === "wblock-zapper-highlight"), addRule: acts[0], hideOnce: acts[1], cancel: acts[3], parent: foot[0], child: foot[2], undo: hist[0], clear: hist[1], redo: hist[2], ruleInput: form?.children?.[0], form, toast };
};
const clickBtn = (btn) => { for (const fn of btn?._ls?.get("click") || []) fn({ type: "click", target: btn, isTrusted: true, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {} }); };
const shadowStyle = (sr, attr = "data-wblock-zapper-shadow-style") => sr?.children?.find((c) => c.getAttribute(attr) === "1");
const submitRule = async (ui, value) => {
  ui.ruleInput.value = value;
  for (const fn of ui.form._ls.get("submit") || []) fn({ preventDefault() {}, stopPropagation() {} });
  await settle();
};

for (const [label, dir] of VARIANTS) {
  // 1. Parsing, nested Shadow DOM hover/click/tap/right-click, closed fallback, stepping, Hide Once/Undo/Redo/Cancel, manual entry
  {
    const timers = createFakeTimers(), env = createHarness({ timers });
    vm.runInContext(readFileSync(path.join(dir, "zapper-content.js"), "utf8"), env.sandbox, { filename: "zapper-content.js" });
    vm.runInContext(readFileSync(path.join(dir, "zapper-picker.js"), "utf8"), env.sandbox, { filename: "zapper-picker.js" });
    await settle();
    const core = env.sandbox.__wblockZapperCore;

    check(`[${label}] parses single, nested, compact, and quoted >>> selectors accurately`,
      JSON.stringify(core.parseShadowSelector("shreddit-app >>> .banner")) === '["shreddit-app",".banner"]'
        && JSON.stringify(core.parseShadowSelector("a>>>b>>>.c")) === '["a","b",".c"]'
        && JSON.stringify(core.parseShadowSelector("shreddit-app>>>shreddit-post   >>>   .promo")) === '["shreddit-app","shreddit-post",".promo"]'
        && JSON.stringify(core.parseShadowSelector('div[data-x="a>>>b"]')) === '["div[data-x=\\"a>>>b\\"]"]');

    const bad = ["", "   ", ">>> .a", "a >>>", "a >>>> b", "a >>> >>> b", 'a[x="unclosed] >>> b', "a:has(b >>> c", "a{display:none}", "a /*comment*/", "a" + ".x".repeat(260)];
    check(`[${label}] rejects malformed and oversized shadow selectors`, bad.every((s) => !core.isHideSelector(s) && core.parseShadowSelector(s) === null));

    const app = env.el("shreddit-app"), appSr = app.attachShadow({ mode: "open" });
    const post1 = env.el("shreddit-post"), post2 = env.el("shreddit-post"), closedWidget = env.el("closed-widget");
    closedWidget.attachShadow({ mode: "closed" }).appendChild(env.el("div"));
    appSr.append(post1, post2, closedWidget);

    const post1Sr = post1.attachShadow({ mode: "open" }), banner = env.el("div");
    banner.classList.add("banner"); banner.setAttribute("part", "promo-box");
    const bannerText = env.txt("Promoted"), innerSpan = env.el("span");
    innerSpan.classList.add("badge"); innerSpan.appendChild(bannerText);
    banner.appendChild(innerSpan);
    const p1 = env.el("p"), p2 = env.el("p");
    post1Sr.append(banner, p1, p2);

    const topClosed = env.el("top-closed");
    topClosed.attachShadow({ mode: "closed" }).appendChild(env.el("span"));
    env.body.append(app, topClosed);

    env.setDocPointHit((x) => (x === 90 ? topClosed : app));
    appSr._hit = (x) => (x === 70 ? closedWidget : post1);
    post1Sr._hit = () => innerSpan;

    env.dispatchDoc("contextmenu", { target: app, deepTarget: bannerText, isTrusted: true });
    await env.dispatchRuntime({ type: "wblock:zapper:activate", fromContextMenu: true });
    await settle();
    const ui = getPanel(env);
    check(`[${label}] right-click preselects element inside nested open shadow root and highlights it`,
      ui.highlight?.style?.display === "block" && !ui.addRule?.disabled && !ui.parent?.disabled);

    env.dispatchDoc("keydown", { key: "ArrowUp", target: ui.host });
    env.dispatchDoc("keydown", { key: "ArrowUp", target: ui.host });
    const atPost1 = !ui.parent.disabled && !ui.child.disabled;
    env.dispatchDoc("keydown", { key: "ArrowUp", target: ui.host });
    const atAppBoundary = ui.parent.disabled === true && !ui.child.disabled;
    env.dispatchDoc("keydown", { key: "ArrowDown", target: ui.host });
    env.dispatchDoc("keydown", { key: "ArrowDown", target: ui.host });
    env.dispatchDoc("keydown", { key: "ArrowDown", target: ui.host });
    check(`[${label}] Up/Down steps smoothly across nested shadow boundaries and stops at body`,
      atPost1 && atAppBoundary && ui.child.disabled === true && !ui.parent.disabled);

    clickBtn(ui.clear);
    env.dispatchDoc("pointermove", { clientX: 40, clientY: 40, pointerType: "mouse", target: app });
    const hoveredHighlight = ui.highlight?.style?.display === "block";

    const pick = async (clientX, target, btn = ui.addRule) => {
      await timers.advance(150);
      env.dispatchDoc("pointerdown", { clientX, clientY: 40, pointerType: "mouse", target });
      clickBtn(btn);
      await settle();
    };

    await pick(90, topClosed);
    await pick(70, app);
    check(`[${label}] hover highlights deep shadow target and closed shadow roots fall back cleanly to their hosts`,
      hoveredHighlight && env.native.rules.includes("top-closed") && env.native.rules.some((r) => r.startsWith("shreddit-app >>> ") && r.includes("closed-widget")));

    await timers.advance(150);
    env.dispatchDoc("touchstart", { target: app, touches: [{ clientX: 40, clientY: 40 }] });
    env.dispatchDoc("touchmove", { target: app, touches: [{ clientX: 60, clientY: 40 }] });
    env.dispatchDoc("touchend", { target: app, touches: [] });
    const dragIgnored = ui.addRule.disabled === true;
    env.dispatchDoc("touchstart", { target: app, touches: [{ clientX: 40, clientY: 40 }] });
    env.dispatchDoc("touchend", { target: app, touches: [] });
    const tapPicked = ui.addRule.disabled === false;

    clickBtn(ui.parent); clickBtn(ui.addRule); await settle();
    const nestedSaved = env.native.rules.find((r) => r.includes(" >>> ") && r.endsWith(".banner"));
    const post1Style = shadowStyle(post1Sr, core.SHADOW_STYLE_ATTR);
    check(`[${label}] touch tap picks deep element, saves nested >>> rule, injects shadow <style>, and excludes >>> from setStyles`,
      dragIgnored && tapPicked && Boolean(nestedSaved) && Boolean(post1Style?.textContent?.includes("div.banner { display: none !important; }"))
        && !env.native.setStylesCalls.some((sels) => sels.some((s) => s.includes(">>>"))));

    post1Sr._hit = () => p2;
    await pick(40, app, ui.hideOnce);
    const tempOn = post1Style.textContent.includes("p:nth-of-type(2) { display: none !important; }");
    clickBtn(ui.undo); await settle();
    const tempOff = !post1Style.textContent.includes("p:nth-of-type(2)") && post1Style.textContent.includes("div.banner");
    clickBtn(ui.redo); await settle();
    check(`[${label}] generates :nth-of-type for direct shadow children and supports Hide Once, Undo, and Redo`,
      tempOn && tempOff && post1Style.textContent.includes("p:nth-of-type(2)"));

    await submitRule(ui, "  shreddit-app>>>shreddit-post >>> p.manual { display: none !important; } ");
    const manualSaved = env.native.rules.includes("shreddit-app >>> shreddit-post >>> p.manual") && post1Style.textContent.includes("p.manual { display: none !important; }");

    // 511-char compact selector expanding past 512 after " >>> " spacing shows a length error instead of failing silently
    await submitRule(ui, "a>>>" + "b".repeat(507));
    const expandedTooLongToast = ui.toast?.textContent === "Selector is too long." && ui.ruleInput.value.length === 511;

    // Non-unique direct shadow-root child anchors to `:host > ...`, and slotted light-DOM element stays plain
    const keepSec = env.el("section"), keepAside = env.el("aside"), directAside = env.el("aside");
    keepSec.appendChild(keepAside);
    post1Sr.append(keepSec, directAside);
    post1Sr._hit = () => directAside;
    await pick(40, app);
    const hostAnchored = env.native.rules.find((r) => r.endsWith(" >>> :host > aside"));

    // Intermediate shadow hosts omit `:host >` (even for non-unique direct children), while manual `:host >` intermediate rules still match direct children only
    app.classList.add("hydrated");
    const deepCardNested = env.el("nested-card"), deepCardDirect = env.el("nested-card");
    const deepCardNestedSr = deepCardNested.attachShadow({ mode: "open" });
    deepCardNestedSr.appendChild(env.el("div")).classList.add("deep-ad");
    const deepCardDirectSr = deepCardDirect.attachShadow({ mode: "open" });
    const deepAdDirect = env.el("div"); deepAdDirect.classList.add("deep-ad");
    deepCardDirectSr.appendChild(deepAdDirect);
    const wrapSec = env.el("section"); wrapSec.appendChild(deepCardNested);
    appSr.append(wrapSec, deepCardDirect);
    appSr._hit = (x) => (x === 80 ? deepCardDirect : (x === 70 ? closedWidget : post1));
    deepCardDirectSr._hit = () => deepAdDirect;
    await pick(80, app);
    const intermediateHostRule = env.native.rules.find((r) => r === "shreddit-app >>> nested-card >>> div.deep-ad");
    const directCardHidden = Boolean(shadowStyle(deepCardDirectSr, core.SHADOW_STYLE_ATTR)?.textContent?.includes("div.deep-ad"));

    await submitRule(ui, "shreddit-app >>> :host > nested-card >>> .direct-only");
    const manualDirectHostHidden = Boolean(shadowStyle(deepCardDirectSr, core.SHADOW_STYLE_ATTR)?.textContent?.includes(".direct-only"));
    const manualNestedHostUntouched = !shadowStyle(deepCardNestedSr, core.SHADOW_STYLE_ATTR)?.textContent?.includes(".direct-only");

    // Custom element with classes: host simplifies to bare tag, while target preserves `.class`
    const promoCard = env.el("promo-card"); promoCard.classList.add("sponsored");
    const slottedAd = env.el("div"); slottedAd.classList.add("slotted-ad");
    env.body.appendChild(promoCard);
    app.appendChild(slottedAd);
    env.setDocPointHit((x) => (x === 65 ? promoCard : (x === 55 ? slottedAd : x === 90 ? topClosed : app)));
    await pick(65, promoCard);
    const customTargetKeptClass = env.native.rules.includes("promo-card.sponsored") && !env.native.rules.includes("promo-card");
    const customHostUsedBareTag = Boolean(intermediateHostRule) && !intermediateHostRule.includes("shreddit-app.hydrated");

    await pick(55, slottedAd);
    const slottedSavedPlain = env.native.rules.includes("div.slotted-ad");

    // Deleting a plain rule updates setStyles cleanly while preserving shadow <style>
    clickBtn(ui.undo); await settle();
    const undidSlotted = !env.native.rules.includes("div.slotted-ad")
      && !env.native.setStylesCalls.at(-1)?.includes("div.slotted-ad")
      && Boolean(shadowStyle(post1Sr, core.SHADOW_STYLE_ATTR));

    clickBtn(ui.cancel); await settle();
    check(`[${label}] manual shadow rule, 512-char expansion error, :host > anchoring & fallback, custom-tag class preservation, slotted element, and Cancel work cleanly`,
      manualSaved && expandedTooLongToast && Boolean(hostAnchored)
        && Boolean(intermediateHostRule) && directCardHidden
        && manualDirectHostHidden && manualNestedHostUntouched
        && customTargetKeptClass && customHostUsedBareTag
        && slottedSavedPlain && undidSlotted
        && !env.native.rules.includes(nestedSaved) && !env.native.rules.includes("shreddit-app >>> shreddit-post >>> p.manual")
        && !env.native.rules.includes(hostAnchored) && !env.native.rules.includes(intermediateHostRule)
        && !env.native.rules.includes("shreddit-app >>> :host > nested-card >>> .direct-only") && !env.native.rules.includes("promo-card.sponsored")
        && !shadowStyle(post1Sr, core.SHADOW_STYLE_ATTR));
  }

  // 2. Lazy attachShadow via adaptive poll, attribute mutations, poll healing, last-plain delete, visibility/bfcache, site disable/enable
  {
    const timers = createFakeTimers(), env = createHarness({ timers, nativeRules: [".only-plain", "shreddit-app >>> shreddit-post[data-ad] >>> .ad-slot"] });
    vm.runInContext(readFileSync(path.join(dir, "zapper-content.js"), "utf8"), env.sandbox, { filename: "zapper-content.js" });
    await settle();
    const core = env.sandbox.__wblockZapperCore, app = env.el("shreddit-app"), appSr = app.attachShadow({ mode: "open" });
    env.body.appendChild(app); await settle();

    const lazyPost = env.el("shreddit-post"); lazyPost.setAttribute("data-ad", "1"); appSr.appendChild(lazyPost); await settle(); await timers.advance(20);
    const lazySr = lazyPost.attachShadow({ mode: "open" }); lazySr.appendChild(env.el("div")).classList.add("ad-slot");
    await timers.advance(1000);
    const hiddenAfterLazyAttach = Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR)?.textContent?.includes(".ad-slot"));

    const latePost = env.el("shreddit-post"), lateSr = latePost.attachShadow({ mode: "open" });
    lateSr.appendChild(env.el("div")).classList.add("ad-slot"); appSr.appendChild(latePost); await settle();
    const notBeforeAttr = !shadowStyle(lateSr, core.SHADOW_STYLE_ATTR);
    latePost.setAttribute("data-ad", "true"); await settle(); await timers.advance(20);
    const hiddenAfterAttr = Boolean(shadowStyle(lateSr, core.SHADOW_STYLE_ATTR)?.textContent?.includes(".ad-slot"));

    shadowStyle(lazySr, core.SHADOW_STYLE_ATTR).remove();
    await timers.advance(1100);
    const healedByPoll = Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR));

    // Background tab pauses poll; returning to visible tab heals immediately; bfcache pageshow force-reapplies plain sheet and recovers on native failure
    env.document.visibilityState = "hidden";
    env.dispatchDoc("visibilitychange", { isTrusted: true });
    shadowStyle(lazySr, core.SHADOW_STYLE_ATTR).remove();
    await timers.advance(2000);
    const noPollWhileHidden = !shadowStyle(lazySr, core.SHADOW_STYLE_ATTR);
    env.document.visibilityState = "visible";
    env.dispatchDoc("visibilitychange", { isTrusted: true });
    await settle();
    const healedOnVisible = Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR));

    // Unrelated DOM mutations must not pin pollDelay at 1000ms
    await timers.advance(1000); // 1000ms poll -> backoff 2000ms
    await timers.advance(2000); // 2000ms poll -> backoff 4000ms
    env.body.appendChild(env.el("div"));
    await settle();
    await timers.advance(20);
    shadowStyle(lazySr, core.SHADOW_STYLE_ATTR).remove();
    await timers.advance(1000);
    const backoffNotResetByUnrelatedMutation = !shadowStyle(lazySr, core.SHADOW_STYLE_ATTR);
    await timers.advance(3000);
    const healedAtBackedOffInterval = Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR));
    shadowStyle(lazySr, core.SHADOW_STYLE_ATTR).remove();
    await timers.advance(1000);
    const resetToMinAfterChange = Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR));

    const setStylesBeforeBfcache = env.native.setStylesCalls.length;
    env.dispatchWin("pagehide", { persisted: true });
    env.dispatchWin("pageshow", { persisted: true });
    await settle();
    const bfcacheForceReappliedPlain = env.native.setStylesCalls.length > setStylesBeforeBfcache
      && env.native.setStylesCalls.at(-1)?.includes(".only-plain")
      && env.observers.size > 0;

    // Native getRules failure on bfcache pageshow still force-reapplies plain sheet and restarts shadow observer
    const setStylesBeforeFailedBfcache = env.native.setStylesCalls.length;
    env.dispatchWin("pagehide", { persisted: true });
    env.native.failGetRules = true;
    env.dispatchWin("pageshow", { persisted: true });
    await settle();
    env.native.failGetRules = false;
    const bfcacheRecoveredOnNativeFailure = env.native.setStylesCalls.length > setStylesBeforeFailedBfcache
      && env.native.setStylesCalls.at(-1)?.includes(".only-plain")
      && env.observers.size > 0;

    env.dispatchWin("pagehide", { persisted: true });
    env.native.disabled = true;
    env.dispatchWin("pageshow", { persisted: true });
    await settle();
    const bfcacheCleared = !shadowStyle(lazySr, core.SHADOW_STYLE_ATTR);
    env.native.disabled = false;
    env.dispatchWin("pageshow", { persisted: true });
    await settle();

    // Deleting the last plain rule clears setStyles while keeping shadow <style>
    env.native.rules = ["shreddit-app >>> shreddit-post[data-ad] >>> .ad-slot"];
    await env.dispatchRuntime({ type: "wblock:zapper:reloadRules" });
    await settle();
    const clearedLastPlainKeptShadow = env.native.setStylesCalls.at(-1)?.length === 0
      && Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR));

    latePost.remove(); await settle(); await timers.advance(20);
    env.native.disabled = true; await env.dispatchRuntime({ type: "wblock:zapper:reloadRules" }); await settle();
    const clearedOnDisable = !shadowStyle(lazySr, core.SHADOW_STYLE_ATTR) && env.observers.size === 0;
    env.native.disabled = false; await env.dispatchRuntime({ type: "wblock:zapper:reloadRules" }); await settle();
    const newApp = env.el("shreddit-app"), newAppSr = newApp.attachShadow({ mode: "open" });
    const newPost = env.el("shreddit-post"); newPost.setAttribute("data-ad", "1");
    const newPostSr = newPost.attachShadow({ mode: "open" }); newPostSr.appendChild(env.el("div")).classList.add("ad-slot");
    newAppSr.appendChild(newPost); env.body.appendChild(newApp); await settle(); await timers.advance(20);
    const hiddenViaReattachedDocObserver = Boolean(shadowStyle(newPostSr, core.SHADOW_STYLE_ATTR)?.textContent?.includes(".ad-slot"));
    check(`[${label}] dynamic shadow hosts via lazy attachShadow, attribute mutations, poll healing/backoff, plain delete, visibility/bfcache, and site disable/enable work consistently`,
      hiddenAfterLazyAttach && notBeforeAttr && hiddenAfterAttr && healedByPoll && noPollWhileHidden && healedOnVisible
        && backoffNotResetByUnrelatedMutation && healedAtBackedOffInterval && resetToMinAfterChange
        && bfcacheForceReappliedPlain && bfcacheRecoveredOnNativeFailure && bfcacheCleared && clearedLastPlainKeptShadow && clearedOnDisable
        && Boolean(shadowStyle(lazySr, core.SHADOW_STYLE_ATTR)) && env.observers.size > 0 && hiddenViaReattachedDocObserver);
  }

  // 2b. Older in-flight applyRulesToPage cannot resurrect shadow style/observer after Undo/Cancel
  {
    const timers = createFakeTimers(), env = createHarness({ timers });
    vm.runInContext(readFileSync(path.join(dir, "zapper-content.js"), "utf8"), env.sandbox, { filename: "zapper-content.js" });
    await settle();
    const core = env.sandbox.__wblockZapperCore;
    const raceApp = env.el("race-app"), raceSr = raceApp.attachShadow({ mode: "open" });
    raceSr.appendChild(env.el("div")).classList.add("ad");
    env.body.appendChild(raceApp);

    let resolveSiteState;
    env.native.siteDisabledResponder = () => new Promise((resolve) => { resolveSiteState = resolve; });
    const staleApply = core.applyRulesToPage(["race-app >>> .ad"]);
    await settle();
    await core.applyRulesToPage([]);
    resolveSiteState({ ok: true, disabled: false });
    await staleApply;
    await settle();
    check(`[${label}] stale async applyRulesToPage does not overwrite synchronous Undo/Cancel`,
      !shadowStyle(raceSr, core.SHADOW_STYLE_ATTR) && env.observers.size === 0);
  }

  // 3. content.js composedPath() capture + real iOS Share Sheet shim (`zapper-share-shim.js`)
  {
    const env = createHarness(), host = env.el("ytd-app"), sr = host.attachShadow({ mode: "open" }), promo = env.el("ytd-promo"), txt = env.txt("Try Premium");
    promo.appendChild(txt); sr.appendChild(promo); env.body.appendChild(host);
    vm.runInContext(readFileSync(path.join(dir, "content.js"), "utf8"), env.sandbox, { filename: "content.js" });
    await settle();
    env.dispatchDoc("contextmenu", { target: host, deepTarget: txt, isTrusted: false });
    const ignoredUntrusted = env.sandbox.__wblockLastContextMenuTarget == null;
    env.dispatchDoc("contextmenu", { target: host, deepTarget: txt, isTrusted: true });
    const captured = env.sandbox.__wblockLastContextMenuTarget === promo;

    const shareMsgs = [], shareRules = [".light-ad", "ytd-app >>> ytd-promo"];
    env.sandbox.WBLOCK_MESSAGES = {};
    env.sandbox.webkit = {
      messageHandlers: {
        wblock: {
          postMessage: async (m) => {
            shareMsgs.push(m);
            if (m.action === "getSiteDisabledState") return { disabled: false };
            if (m.action === "getZapperRules") return { ok: true, rules: [...shareRules], inheritedRules: [], disabled: false, paused: false };
            if (m.action === "syncZapperRules") return { ok: true, rules: [...shareRules, ...(m.added || [])] };
            return { ok: true };
          },
        },
      },
    };
    vm.runInContext(readRepo("wBlock Zapper (iOS)", "zapper-share-shim.js"), env.sandbox, { filename: "zapper-share-shim.js" });
    vm.runInContext(readFileSync(path.join(dir, "zapper-content.js"), "utf8"), env.sandbox, { filename: "zapper-content.js" });
    vm.runInContext(readFileSync(path.join(dir, "zapper-picker.js"), "utf8"), env.sandbox, { filename: "zapper-picker.js" });
    await settle();
    const actReply = await env.sandbox.wblockShareDispatch({ type: "wblock:zapper:activate" });
    await settle();
    const inlineStyle = env.document.getElementById("wblock-zapper-style")?.textContent || "";
    const shareShadowCss = shadowStyle(sr, env.sandbox.__wblockZapperCore.SHADOW_STYLE_ATTR)?.textContent || "";
    check(`[${label}] content.js composedPath() captures shadow element and real Share Sheet shim activates & applies plain + shadow rules`,
      ignoredUntrusted && captured && actReply?.ok === true
        && inlineStyle.includes(".light-ad { display: none !important; }")
        && !inlineStyle.includes(">>>") && shareShadowCss.includes("ytd-promo { display: none !important; }")
        && shareMsgs.some((m) => m.action === "getZapperRules") && !env.native.setStylesCalls.length);
  }
}

// 4. background.js & popup.js exclude >>> shadow selectors from insertCSS while keeping them in sync/fallback
{
  const bg = makeBackgroundHarness({ source: readRepo("extension-src", "background.js") });
  const reply = await bg.onMessage({ action: "wblock:zapper:setStyles", selectors: [".plain-ad", "shreddit-app >>> .shadow-ad", 'div[data-x="a>>>b"]', "a >\\>>> b"] },
    { tab: { id: 12, url: "https://www.reddit.com/r/all" }, frameId: 0, url: "https://www.reddit.com/r/all" });
  const bgCss = bg.cssInserted.at(-1)?.css || "";
  check("background.js excludes >>> shadow rules from insertCSS while keeping plain, quoted, and escaped > selectors",
    reply?.ok === true && bgCss.includes(".plain-ad { display: none !important; }")
      && bgCss.includes('div[data-x="a>>>b"] { display: none !important; }')
      && bgCss.includes("a >\\>>> b { display: none !important; }")
      && !bgCss.includes("shreddit-app >>> .shadow-ad"));

  const inserted = [], synced = [], store = makeStorageLocal({
    "wblock.zapperPendingFallback.v1": { token: "tok-shadow", hostname: "reddit.com", rules: [".plain-ad", "shreddit-app >>> .shadow-ad"], added: ["shreddit-app >>> .shadow-ad"], removed: [] },
  });
  const ps = {
    console: { log() {}, warn() {}, error() {}, info() {} }, URL, URLSearchParams, Promise, Math, Number, Array, Set, Map, String, Boolean, Object, JSON, setTimeout, clearTimeout,
    crypto: { getRandomValues: (b) => b.fill(7) }, CSS: { supports: () => false }, navigator: { userAgent: "test" }, innerWidth: 1000, innerHeight: 800,
    document: { documentElement: { dataset: {}, style: {}, classList: { toggle() {} } }, getElementById: () => null, addEventListener() {} },
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }), requestAnimationFrame: (cb) => setTimeout(cb, 0), addEventListener() {}, close() {},
    browser: {
      i18n: { getMessage: () => "" }, storage: { local: store.area },
      runtime: { getPlatformInfo: async () => ({ os: "mac" }), sendMessage: async (m) => (synced.push(m), { ok: true, rules: m.rules ?? [] }), sendNativeMessage: async () => ({ ok: true }) },
      tabs: { query: async () => [], sendMessage: async () => ({}) }, scripting: { insertCSS: async (arg) => inserted.push(arg.css) },
    },
  };
  ps.window = ps.globalThis = ps;
  vm.createContext(ps);
  vm.runInContext(readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js").replace("document.addEventListener('DOMContentLoaded', loadPopup);", ""), ps, { filename: "popup.js" });

  await ps.applyZapperSheetDirectly(12, [".plain-ad", "shreddit-app >>> .shadow-ad", 'div[data-x="a>>>b"]', "a >\\>>> b"]);
  const pCss = inserted.at(-1) || "", shadowOnly = await ps.applyZapperSheetDirectly(12, ["shreddit-app >>> .shadow-ad"]);
  ps.readFallbackSession = async () => ({ token: "tok-shadow", host: "reddit.com" });
  ps.clearFallbackSession = async () => {};
  await ps.flushAsleepZapperFallback();
  check("popup.js excludes >>> shadow rules from applyZapperSheetDirectly (without gluing escaped >) and preserves them in asleep fallback flush",
    pCss.includes(".plain-ad") && pCss.includes('div[data-x="a>>>b"]') && pCss.includes("a >\\>>> b")
      && !pCss.includes("shreddit-app >>> .shadow-ad")
      && inserted.length === 1 && shadowOnly === undefined && (synced.find((m) => m.action === "wblock:zapper:syncRules")?.added || []).includes("shreddit-app >>> .shadow-ad"));
}

suite.finish();
