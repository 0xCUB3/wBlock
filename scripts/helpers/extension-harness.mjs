import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { webcrypto } from "node:crypto";
import { fileURLToPath } from "node:url";
import { runtimeMessageListener } from "./runtime-message.mjs";

export const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
export const resDir = path.join(repoRoot, "wBlock Scripts (iOS)", "Resources");
export const readRepo = (...parts) => readFileSync(path.join(repoRoot, ...parts), "utf8");

export const BACKGROUND_FILES = [
  ["extension-src", path.join(repoRoot, "extension-src", "background.js")],
  ["minified bundle", path.join(resDir, "background.js")],
];
export const CONTENT_FILES = [
  ["extension-src", path.join(repoRoot, "extension-src", "content.js")],
  ["minified bundle", path.join(resDir, "content.js")],
];

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const settle = async (ticks = 12) => {
  for (let i = 0; i < ticks; i += 1) await new Promise((r) => setImmediate(r));
};
export const deferred = () => {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
};

export function createSuite(label = "tests") {
  let failures = 0;
  return {
    get failures() { return failures; },
    check(name, cond, detail = "") {
      if (cond) {
        console.log(`PASS: ${name}`);
      } else {
        failures += 1;
        console.error(`FAIL: ${name}${detail ? ` [${detail}]` : ""}`);
      }
    },
    finish() {
      if (failures > 0) { console.error(`\n${failures} check(s) failed`); process.exit(1); }
      console.log(`\nAll ${label} passed`);
      process.exit(0);
    },
  };
}

export function createFakeTimers(startNow = Date.now()) {
  let now = startNow, nextId = 1;
  const tasks = new Map();
  const schedule = (fn, ms, repeat, args) => {
    const id = nextId++, delay = Math.max(0, Number(ms) || 0);
    tasks.set(id, { id, fn, args, delay, at: now + delay, repeat });
    return id;
  };
  const cancel = (id) => { tasks.delete(id); };
  class FakeDate extends Date {
    constructor(...args) { super(...(args.length ? args : [now])); }
    static now() { return now; }
  }
  return {
    now: () => now, Date: FakeDate,
    setTimeout: (fn, ms = 0, ...args) => schedule(fn, ms, false, args),
    clearTimeout: cancel,
    setInterval: (fn, ms = 0, ...args) => schedule(fn, ms, true, args),
    clearInterval: cancel,
    count: () => tasks.size,
    clearAll: () => tasks.clear(),
    async advance(ms) {
      const target = now + ms;
      while (true) {
        let next = null;
        for (const t of tasks.values()) {
          if (t.at <= target && (!next || t.at < next.at || (t.at === next.at && t.id < next.id))) next = t;
        }
        if (!next) break;
        now = next.at;
        if (next.repeat) next.at = now + next.delay; else tasks.delete(next.id);
        next.fn(...next.args);
        await settle(6);
      }
      now = target;
      await settle(6);
    },
  };
}

export async function withMockEnv(fn, initialUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15") {
  const origNow = Date.now;
  const origNav = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  let now = 1_700_000_000_000;
  Date.now = () => now;
  const setUserAgent = (userAgent) => Object.defineProperty(globalThis, "navigator", { value: { userAgent }, configurable: true, writable: true });
  if (initialUA !== null) setUserAgent(initialUA);
  try {
    return await fn({ getNow: () => now, advanceMs: (ms) => { now += ms; }, setUserAgent });
  } finally {
    Date.now = origNow;
    if (origNav) Object.defineProperty(globalThis, "navigator", origNav);
    else delete globalThis.navigator;
  }
}

export function makeEvent(onAdd) {
  const listeners = [];
  return {
    listeners,
    addListener(fn) { listeners.push(fn); onAdd?.(fn); },
    removeListener(fn) { const i = listeners.indexOf(fn); if (i >= 0) listeners.splice(i, 1); },
    emit(...args) { return listeners.map((fn) => fn(...args)); },
  };
}

export function makeStorageLocal(initial = {}, { clone = false } = {}) {
  const data = clone ? structuredClone(initial) : { ...initial };
  const calls = { get: 0, set: 0, remove: 0 };
  const wrap = (v) => (clone ? structuredClone(v) : v);
  return {
    data, calls,
    area: {
      async get(key) {
        calls.get += 1;
        if (typeof key === "string") return Object.hasOwn(data, key) ? { [key]: wrap(data[key]) } : {};
        if (Array.isArray(key)) {
          const out = {};
          for (const k of key) if (Object.hasOwn(data, k)) out[k] = wrap(data[k]);
          return out;
        }
        return wrap({ ...data });
      },
      async set(items) { calls.set += 1; Object.assign(data, wrap(items || {})); },
      async remove(keys) { calls.remove += 1; for (const k of Array.isArray(keys) ? keys : [keys]) delete data[k]; },
    },
  };
}

export function makeWebStorage(initial = {}) {
  const values = new Map(Object.entries(initial).map(([k, v]) => [k, String(v)]));
  const writes = [];
  return {
    values, writes,
    store: {
      getItem: (k) => values.get(k) ?? null,
      setItem: (k, v) => { const s = String(v); writes.push([k, s]); values.set(k, s); },
      removeItem: (k) => { values.delete(k); },
    },
  };
}

export function makeBackgroundHarness({
  source, storage = {}, cloneStorage = false, nativeHandler = null, removeParamHandler = null, disabledSitesHandler = null,
  tabs = [], tabsGet = null, tabMessageHandler = async () => ({}),
  executeScript = async () => [{}], insertCSS = async () => {}, removeCSS = async () => {},
  fetchImpl = globalThis.fetch, dynamicRules = [], sessionRules = [],
  dnrLimit = 30000, withDNR = true, supportsActionCount = true, throwOnFilteredGetDynamic = false,
  onGetDynamicRules = null, dnrRegexSupported = null, dnrUpdateHandler = null,
  canRegister = true, initialRegisteredScripts = [], onGetRegisteredScripts = null, registerScriptValidator = null,
  permissions = true, isAllowedIncognito = false, actionOverrides = {},
  fakeTimers = false, MapImpl = Map, DateImpl = null, passAllNative = false, onListenerAdd = null,
} = {}) {
  const storeObj = makeStorageLocal(storage, { clone: cloneStorage });
  let installedRules = dynamicRules.slice(), registeredScripts = initialRegisteredScripts.slice(), registerCalls = 0;

  const timers = fakeTimers ? createFakeTimers() : null;
  const unrefTimer = (fn, ms, ...a) => { const id = setTimeout(fn, ms, ...a); id.unref?.(); return id; };
  const unrefInterval = (fn, ms, ...a) => { const id = setInterval(fn, ms, ...a); id.unref?.(); return id; };
  const actionStates = new Map();
  const actionState = (id) => (actionStates.get(id) ?? actionStates.set(id, {}).get(id));
  const contextMenuItems = new Map();
  const contextMenuLog = { createCalls: [], updateCalls: [], removeAllCalls: 0, items: contextMenuItems };

  const events = {
    onInstalled: makeEvent(onListenerAdd), onStartup: makeEvent(onListenerAdd),
    onTabUpdated: makeEvent(onListenerAdd), onTabActivated: makeEvent(onListenerAdd),
    onTabCreated: makeEvent(onListenerAdd), onTabRemoved: makeEvent(onListenerAdd),
    onContextMenuClicked: makeEvent(onListenerAdd),
  };

  const state = {
    storage: storeObj.data, storageCalls: storeObj.calls, nativeMessages: [], cssInserted: [], executed: [],
    tabQueries: 0, tabMessages: [], tabsCreated: [], tabsRemoved: [], tabUpdates: [],
    dnrUpdates: [], getDynamicRulesCalls: [], getRegisteredScriptsCalls: [], isRegexSupportedCalls: 0,
    onMessage: null, messageListener: null, nativePortMessage: null, dnrLimit, timers, events, actionState, contextMenus: contextMenuLog,
    getInstalledRules: () => installedRules.slice(),
    setInstalledRules: (rules) => { installedRules = rules.slice(); },
    getRegistered: () => registeredScripts.slice(),
    getRegisterCalls: () => registerCalls,
    resetCounters() {
      state.nativeMessages.length = state.getDynamicRulesCalls.length = state.getRegisteredScriptsCalls.length = state.dnrUpdates.length = 0;
      state.isRegexSupportedCalls = 0;
    },
  };

  const defaultNative = async (message) => {
    if (passAllNative) return nativeHandler(message);
    if (message?.action === "getRemoveParamDNRRules") {
      return removeParamHandler ? removeParamHandler(message) : { ok: true, version: "test", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
    }
    if (message?.action === "getDisabledSitesDNRRules" && disabledSitesHandler) {
      return disabledSitesHandler(message);
    }
    if (nativeHandler) { const res = await nativeHandler(message); if (res !== undefined) return res; }
    switch (message?.action) {
      case "getBlockedCountDNRRules": return { ok: true, enabled: false, version: "", count: 0, rules: [] };
      case "reportRedirectDNRStatus": return { ok: true };
      case "getBlockingState": return { disabled: false, paused: false };
      case "getBlockingPausedState": return { paused: false };
      case "getGlobalPrivacyControlState": return { enabled: false };
      case "getNoAutoplayState": return { active: false };
      default: return { ok: true, payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 1, disabled: false, paused: false } };
    }
  };

  const browser = {
    runtime: {
      getURL: (rel) => `safari-web-extension://test/${rel}`,
      sendNativeMessage: (_id, msg) => { state.nativeMessages.push(msg); return defaultNative(msg); },
      onMessage: { addListener: (fn) => { onListenerAdd?.(fn); state.messageListener = fn; state.onMessage = runtimeMessageListener(fn); } },
      connectNative: () => ({
        onMessage: { addListener: (fn) => { onListenerAdd?.(fn); state.nativePortMessage = fn; } },
        onDisconnect: { addListener: (fn) => { onListenerAdd?.(fn); } },
      }),
      onInstalled: events.onInstalled, onStartup: events.onStartup,
    },
    storage: { local: storeObj.area },
    permissions: {
      contains: async (q) => typeof permissions === "function" ? permissions(q) : (typeof permissions === "object" && permissions !== null ? (permissions[JSON.stringify(q)] ?? false) : Boolean(permissions)),
    },
    extension: isAllowedIncognito === null ? {} : { isAllowedIncognitoAccess: async () => isAllowedIncognito },
    tabs: {
      query: async (q = {}) => { state.tabQueries += 1; return tabs.filter((t) => q.active === undefined || t.active === q.active); },
      get: async (id) => (tabsGet ? tabsGet(id) : (tabs.find((t) => t.id === id) ?? {})),
      sendMessage: async (tabId, message, opts) => { state.tabMessages.push({ tabId, message, opts }); return tabMessageHandler(tabId, message, opts); },
      create: async (props) => { state.tabsCreated.push(props); return { id: 100 + state.tabsCreated.length, ...props }; },
      remove: async (id) => { state.tabsRemoved.push(id); },
      update: async (tabId, props) => { state.tabUpdates.push({ tabId, props }); },
      onUpdated: events.onTabUpdated, onActivated: events.onTabActivated, onCreated: events.onTabCreated, onRemoved: events.onTabRemoved,
    },
    contextMenus: {
      removeAll: async () => { contextMenuLog.removeAllCalls += 1; contextMenuItems.clear(); },
      create: async (props) => {
        if (contextMenuItems.has(props.id)) throw new Error(`duplicate menu id: ${props.id}`);
        contextMenuLog.createCalls.push(props);
        contextMenuItems.set(props.id, { ...props });
      },
      update: async (id, props) => {
        if (!contextMenuItems.has(id)) throw new Error(`menu item not found: ${id}`);
        contextMenuLog.updateCalls.push({ id, ...props });
        contextMenuItems.set(id, { ...contextMenuItems.get(id), ...props });
      },
      onClicked: events.onContextMenuClicked,
    },
    scripting: {
      executeScript: async (inj) => { state.executed.push(inj); return executeScript(inj); },
      insertCSS: async (inj) => { const r = await insertCSS(inj); state.cssInserted.push(inj); return r; },
      removeCSS,
      ...(canRegister ? {
        registerContentScripts: async (scripts) => {
          registerCalls += 1;
          for (const s of scripts) {
            if (registerScriptValidator) registerScriptValidator(s);
            registeredScripts = registeredScripts.filter((x) => x.id !== s.id).concat([s]);
          }
        },
        unregisterContentScripts: async ({ ids }) => { registeredScripts = registeredScripts.filter((x) => !ids.includes(x.id)); },
        getRegisteredContentScripts: async (filter) => {
          state.getRegisteredScriptsCalls.push(filter);
          if (onGetRegisteredScripts) await onGetRegisteredScripts(filter);
          const ids = Array.isArray(filter?.ids) ? filter.ids : null;
          return ids ? registeredScripts.filter((s) => ids.includes(s.id)) : registeredScripts.slice();
        },
      } : {}),
    },
    ...(withDNR ? {
      declarativeNetRequest: {
        ...(dnrLimit == null ? {} : { get MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES() { return state.dnrLimit; } }),
        ...(supportsActionCount ? { setExtensionActionOptions: async () => {} } : {}),
        isRegexSupported: async (opts) => { state.isRegexSupportedCalls += 1; return dnrRegexSupported ? dnrRegexSupported(opts) : { isSupported: true }; },
        getDynamicRules: async (...args) => {
          state.getDynamicRulesCalls.push(args);
          if (onGetDynamicRules) await onGetDynamicRules(args);
          if (throwOnFilteredGetDynamic && args.length > 0) throw new Error("getDynamicRules filter unsupported");
          if (Array.isArray(args[0]?.ruleIds)) {
            const wanted = new Set(args[0].ruleIds);
            return installedRules.filter((r) => wanted.has(r.id));
          }
          return installedRules.slice();
        },
        getSessionRules: async () => sessionRules.slice(),
        updateDynamicRules: async (update) => {
          state.dnrUpdates.push(update);
          if (dnrUpdateHandler) await dnrUpdateHandler(update);
          const removed = new Set(update.removeRuleIds || []);
          installedRules = installedRules.filter((r) => !removed.has(r.id)).concat(update.addRules || []);
        },
      },
    } : {}),
    action: {
      enable: async (id) => { actionState(id).enabled = true; },
      disable: async (id) => { actionState(id).enabled = false; },
      setIcon: async ({ tabId, path: p }) => { actionState(tabId).icon = p; },
      setPopup: async ({ tabId, popup }) => { actionState(tabId).popup = popup; },
      setTitle: async ({ tabId, title }) => { actionState(tabId).title = title; },
      setBadgeText: async ({ tabId, text }) => { actionState(tabId).badge = text; },
      setBadgeBackgroundColor: async () => {},
      ...actionOverrides,
    },
    i18n: { getMessage: () => "" },
  };

  new Function(
    "browser", "window", "self", "fetch", "setTimeout", "clearTimeout", "setInterval", "clearInterval", "Map", "Date", source,
  )(
    browser, globalThis, globalThis, fetchImpl,
    timers ? timers.setTimeout : unrefTimer, timers ? timers.clearTimeout : clearTimeout,
    timers ? timers.setInterval : unrefInterval, timers ? timers.clearInterval : clearInterval,
    MapImpl, DateImpl ?? (timers ? timers.Date : Date),
  );
  if (typeof state.onMessage !== "function") throw new Error("background bundle did not register an onMessage listener");
  state.browser = browser;
  return state;
}

export function makeFakeElement(tagName = "div", id = "") {
  const listeners = new Map(), attributes = new Map(), classes = new Set();
  const el = {
    id, tagName: String(tagName).toUpperCase(), localName: String(tagName).toLowerCase(),
    hidden: false, disabled: false, checked: false, textContent: "", className: "", title: "", type: "", href: "", htmlFor: "", nonce: "",
    children: [], parentNode: null, parentElement: null, isConnected: true, dataset: {}, style: {}, sheet: null,
    scrollTop: 0, innerHtmlSetCount: 0, attributes: {},
    classList: {
      add(...names) { for (const n of names) classes.add(n); },
      remove(...names) { for (const n of names) classes.delete(n); },
      contains: (n) => classes.has(n),
      toggle(n, force) { const on = force === undefined ? !classes.has(n) : Boolean(force); if (on) classes.add(n); else classes.delete(n); return on; },
      toString: () => [...classes].join(" "),
      [Symbol.iterator]: () => classes.values(),
    },
    appendChild(child) { child.parentNode = this; child.parentElement = this; this.children.push(child); return child; },
    add(child) { this.appendChild(child); },
    append(...nodes) { for (const n of nodes) this.appendChild(n); },
    replaceChildren(...nodes) { this.innerHtmlSetCount += 1; this.children = []; for (const n of nodes) this.appendChild(n); },
    remove() { this.parentNode = null; this.parentElement = null; },
    removeChild() {},
    setAttribute(name, value) {
      const s = String(value);
      attributes.set(name, s); this.attributes[name] = s;
      if (name === "id") this.id = s;
      if (name === "class") this.className = s;
      if (name.startsWith("data-")) this.dataset[name.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = s;
    },
    getAttribute(name) {
      if (name === "id") return this.id || null;
      if (name === "class") return this.className || null;
      return attributes.has(name) ? attributes.get(name) : (name in this.attributes ? this.attributes[name] : null);
    },
    removeAttribute(name) { attributes.delete(name); delete this.attributes[name]; if (name === "aria-busy") delete this.dataset.ariaBusy; },
    hasAttribute: (name) => attributes.has(name) || name in this.attributes,
    addEventListener(type, fn) { (listeners.get(type) ?? listeners.set(type, []).get(type)).push(fn); },
    removeEventListener(type, fn) { listeners.set(type, (listeners.get(type) || []).filter((c) => c !== fn)); },
    dispatchEvent(event) {
      event.target ??= this; event.currentTarget = this;
      for (const fn of listeners.get(event.type) || []) fn.call(this, event);
      if (event.bubbles !== false && this.parentNode) this.parentNode.dispatchEvent(event);
      return true;
    },
    contains(cand) { for (let n = cand; n; n = n.parentNode) if (n === this) return true; return false; },
    closest(selector) {
      const m = /^([a-z]+)\.([a-z0-9_-]+)$/i.exec(selector);
      if (!m) return null;
      const [, tag, cls] = m;
      for (let n = this; n; n = n.parentNode) {
        if (n.localName === tag.toLowerCase() && (n.classList?.contains(cls) || String(n.className || "").split(/\s+/).includes(cls))) return n;
      }
      return null;
    },
    attachShadow() { const s = makeFakeElement("#shadow"); s.activeElement = null; return s; },
    querySelector: () => makeFakeElement("div"),
    querySelectorAll() { return [this]; },
    getBoundingClientRect: () => ({ top: 10, left: 10, width: 100, height: 40, bottom: 50, right: 110 }),
    focus() {}, blur() {},
  };
  Object.defineProperty(el, "innerHTML", { set() { el.innerHtmlSetCount += 1; el.children = []; }, get() { return ""; } });
  return el;
}

export function makeContentHarness({
  source = readRepo("wBlock Scripts (iOS)", "Resources", "content.js"),
  href = "https://example.com/", readyState = "complete", title = "page", topLevel = true,
  marker = "", querySelector = () => null, sendMessage = async () => ({}),
  wbeProcedural = null, fakeTimers = false, ElementClass = null, globals = {},
} = {}) {
  const url = new URL(href), timers = fakeTimers ? createFakeTimers() : null;
  const messages = [], appended = [], docListeners = new Map(), winListeners = new Map();
  const replaceStateCalls = [], locationReplaceCalls = [], locationReloadCalls = [];
  let onMessageListener = null;

  const locationObj = {
    href, hostname: url.hostname, pathname: url.pathname, search: url.search, protocol: url.protocol,
    replace: (t) => locationReplaceCalls.push(t), reload: () => locationReloadCalls.push(true),
  };
  const historyObj = { state: { key: "initial" }, replaceState: (state, t, u) => replaceStateCalls.push({ state, title: t, url: u }) };
  const appendEl = (el) => { appended.push(el); el.parentNode = null; return el; };
  const documentObj = {
    readyState, title,
    documentElement: { appendChild: appendEl, removeChild() {}, addEventListener() {} },
    head: { appendChild: appendEl, removeChild() {} },
    createElement: (tag) => makeFakeElement(tag), createTextNode: (text) => ({ text }),
    querySelector, querySelectorAll: () => [], getElementsByTagName: () => [],
    addEventListener: (name, fn) => (docListeners.get(name) ?? docListeners.set(name, []).get(name)).push(fn),
    removeEventListener() {},
  };
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    setTimeout: timers ? timers.setTimeout : setTimeout, clearTimeout: timers ? timers.clearTimeout : clearTimeout,
    requestAnimationFrame: (cb) => (timers ? timers.setTimeout(cb, 0) : setTimeout(cb, 0)),
    URL, URLSearchParams, Promise, Node: class Node {}, Element: ElementClass ?? class Element {}, HTMLElement: class HTMLElement {},
    Event: class Event { constructor(n) { this.name = n; } }, CustomEvent: class CustomEvent { constructor(n) { this.name = n; } },
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({ getPropertyValue: (n) => (n === "--wblock-frame-styles" ? marker : "") }),
    navigator: { userAgent: "test" }, CSS: { supports: () => false },
    location: locationObj, history: historyObj, document: documentObj, frameElement: topLevel ? null : {},
    ...(wbeProcedural ? { wbeProcedural } : {}),
    addEventListener: (name, fn) => (winListeners.get(name) ?? winListeners.set(name, []).get(name)).push(fn),
    removeEventListener() {}, dispatchEvent: () => true,
    browser: {
      runtime: {
        sendMessage: (m) => { messages.push(m); return Promise.resolve(sendMessage(m, { documentObj, locationObj, messages })); },
        onMessage: { addListener: (fn) => { onMessageListener = fn; }, removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox.self = sandbox.globalThis = sandbox;
  sandbox.top = topLevel ? sandbox : {};
  Object.assign(sandbox, globals);
  vm.runInNewContext(source, sandbox, { filename: "content.js" });

  return {
    sandbox, document: documentObj, location: locationObj, messages, appended, docListeners, winListeners,
    replaceStateCalls, locationReplaceCalls, locationReloadCalls, timers,
    onMessage: (msg) => onMessageListener?.(msg),
    pageshow: (persisted) => { for (const fn of winListeners.get("pageshow") || []) fn({ persisted }); },
    styles: () => appended.filter((el) => el.localName === "style"),
    scripts: () => appended.filter((el) => el.localName === "script"),
  };
}

export function makeUserscriptSandbox({
  initialSessionValue = null, initialLocalValue = null, userScripts = [],
  href = "https://example.com/page", cachedUserScripts = [], documentStartCacheAllowed = true,
  cacheRevision = "", readyState = "complete", nativeHandler = null, batchValidation = false,
  appendedScripts = [], windowMessageListeners = [], sentMessages = [], fakeTimers = false,
} = {}) {
  const timers = fakeTimers ? createFakeTimers() : null;
  const docEl = makeFakeElement("html"), head = makeFakeElement("head");
  head.appendChild = (c) => {
    head.children.push(c); c.parentNode = head;
    const inlineProbe = c.textContent.match(/^document\.documentElement\.setAttribute\('([^']+)', '1'\)$/);
    if (inlineProbe) docEl.setAttribute(inlineProbe[1], "1");
    else if (c.textContent && c.tagName !== "STYLE") appendedScripts.push(c.textContent);
    return c;
  };
  docEl.appendChild = head.appendChild;

  const pageURL = new URL(href), windowEvents = new Map();
  const session = makeWebStorage(initialSessionValue !== null ? { __wblock_warm_start_v1: initialSessionValue } : {});
  const local = makeWebStorage(initialLocalValue !== null ? { __wblock_warm_start_v1: initialLocalValue } : {});

  const sandbox = {
    queueMicrotask, URL, TextDecoder, TextEncoder, crypto: webcrypto,
    setTimeout: timers ? timers.setTimeout : setTimeout, clearTimeout: timers ? timers.clearTimeout : clearTimeout,
    Date: timers ? timers.Date : Date,
    atob: (b64) => Buffer.from(b64, "base64").toString("binary"),
    CustomEvent: class CustomEvent { constructor(type, init) { this.type = type; this.detail = init?.detail; } },
    Blob: class Blob { constructor(p, o) { this.parts = p; this.type = o?.type || ""; } },
    console: { log() {}, warn() {}, error() {}, info() {}, debug() {}, trace() {} },
    location: { href, hostname: pageURL.hostname, protocol: pageURL.protocol, pathname: pageURL.pathname },
    addEventListener(type, fn) {
      if (type === "message") windowMessageListeners.push(fn);
      (windowEvents.get(type) ?? windowEvents.set(type, new Set()).get(type)).add(fn);
    },
    __dispatchWindowEvent(type, ev = {}) { for (const fn of [...(windowEvents.get(type) || [])]) fn(ev); },
    removeEventListener() {}, postMessage() {},
    __fetches: [], __sentMessages: [],
    fetch: async (url) => { sandbox.__fetches.push(String(url)); return { ok: true, status: 200, text: async () => "{}" }; },
    sessionStorage: session.store, __sessionValues: session.values, __sessionStorageWrites: session.writes,
    localStorage: local.store, __localValues: local.values, __localStorageWrites: local.writes,
    document: {
      readyState, documentElement: docEl, head, body: readyState === "loading" ? null : makeFakeElement("body"),
      createElement: makeFakeElement, currentScript: null, querySelector: () => null, querySelectorAll: () => [],
      addEventListener() {}, removeEventListener() {},
    },
    __runtimeListeners: new Set(), __timers: timers,
    __onMessage: async (m) => { let r; for (const fn of sandbox.__runtimeListeners) r = (await fn(m)) ?? r; return r; },
    browser: {
      runtime: {
        sendMessage: async (msg) => {
          sentMessages.push(msg); sandbox.__sentMessages.push(msg);
          if (msg.action === "validateUserScriptExecutions") {
            if (nativeHandler) {
              return batchValidation ? nativeHandler(msg, sandbox)
                : { results: await Promise.all(msg.scripts.map((req) => nativeHandler({ ...req, action: msg.action }, sandbox))) };
            }
            return { results: msg.scripts.map(() => ({ ok: true })) };
          }
          if (nativeHandler) return nativeHandler(msg, sandbox);
          if (msg.action === "getUserScripts") return { userScripts: JSON.parse(JSON.stringify(userScripts)), documentStartCacheAllowed, cacheRevision };
          if (msg.action === "getCachedDocumentStartUserScripts") return { userScripts: JSON.parse(JSON.stringify(cachedUserScripts)), cacheRevision, documentStartCacheAllowed };
          if (msg.action === "gmXmlhttpRequest") return { status: 200, responseText: "OK", responseHeaders: "", finalUrl: msg.url };
          return { ok: true };
        },
        onMessage: { addListener: (fn) => sandbox.__runtimeListeners.add(fn), removeListener: (fn) => sandbox.__runtimeListeners.delete(fn) },
        connect: () => ({ onMessage: { addListener() {} }, onDisconnect: { addListener() {} }, postMessage() {}, disconnect() {} }),
      },
    },
  };
  sandbox.window = sandbox.globalThis = sandbox.top = sandbox.self = sandbox;
  return sandbox;
}
