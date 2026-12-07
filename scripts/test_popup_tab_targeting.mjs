// Regression tests for popup tab targeting across Safari profiles and Private
// Browsing windows (#1113).
// Run: node scripts/test_popup_tab_targeting.mjs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const popupPath = path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
const rawPopupSource = readFileSync(popupPath, "utf8");

function makeElement(id = "") {
  const listeners = new Map();
  const classes = new Set();
  return {
    id,
    hidden: false,
    disabled: false,
    checked: false,
    textContent: "",
    className: "",
    title: "",
    children: [],
    dataset: {},
    style: {},
    scrollTop: 0,
    classList: {
      add(...names) { names.forEach((n) => classes.add(n)); },
      remove(...names) { names.forEach((n) => classes.delete(n)); },
      contains(n) { return classes.has(n); },
      toggle(n, force) {
        const on = force === undefined ? !classes.has(n) : Boolean(force);
        if (on) classes.add(n); else classes.delete(n);
        return on;
      },
    },
    appendChild(child) { this.children.push(child); return child; },
    replaceChildren(...nodes) { this.children = [...nodes]; },
    contains() { return false; },
    focus() {},
    setAttribute() {},
    getAttribute() { return null; },
    removeAttribute() {},
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener() {},
    dispatchEvent(event) {
      for (const fn of listeners.get(event.type) || []) fn.call(this, event);
      return true;
    },
  };
}

async function runPopupScenario({ search = "", tabsById, queryTabs, probeByTabId }) {
  const elements = new Map();
  const getEl = (id) => {
    if (!elements.has(id)) elements.set(id, makeElement(id));
    return elements.get(id);
  };
  const docListeners = new Map();
  const winListeners = new Map();
  const onActivatedListeners = [];
  const onUpdatedListeners = [];
  const nativeMessages = [];
  const storage = new Map();

  const browser = {
    i18n: { getMessage: () => "" },
    runtime: {
      getPlatformInfo: async () => ({ os: "ios" }),
      sendMessage: async (msg) => {
        if (msg && msg.action === "wblock:popup:nativeMessage") {
          const req = msg.message;
          nativeMessages.push(req);
          if (req.action === "getPopupState") {
            return {
              ok: true,
              response: {
                ok: true,
                pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false },
                siteState: { disabled: false, whitelisted: false, allDisabled: false },
                siteFilterLists: { ok: true, categories: [], lists: [] },
                zapperState: { ok: true, rules: [], disabled: false },
                noAutoplayState: { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: "none" },
                cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
                pageUserScripts: { siteDisabled: false, userScripts: [] },
              },
            };
          }
          if (req.action === "setSiteZapperDisabled") {
            return { ok: true, response: { ok: true, disabled: req.disabled === true } };
          }
          return { ok: true, response: { ok: true } };
        }
        return { ok: true, commands: [] };
      },
    },
    storage: {
      local: {
        get: async (key) => {
          if (typeof key === "string") return storage.has(key) ? { [key]: storage.get(key) } : {};
          return Object.fromEntries(storage.entries());
        },
        set: async (obj) => { Object.entries(obj).forEach(([k, v]) => storage.set(k, v)); },
        remove: async (key) => { storage.delete(key); },
      },
    },
    tabs: {
      query: async (q) => queryTabs(q),
      get: async (id) => {
        const found = tabsById.get(id);
        if (!found) throw new Error(`Tab ${id} not found`);
        return found;
      },
      sendMessage: async (tabId, message) => {
        if (message && message.type === "wblock:pageSupportProbe") {
          const probe = probeByTabId.get(tabId);
          if (!probe) throw new Error("No content script");
          return probe;
        }
        return { ok: true };
      },
      reload: async () => {},
      update: async () => {},
      onActivated: { addListener(fn) { onActivatedListeners.push(fn); } },
      onUpdated: { addListener(fn) { onUpdatedListeners.push(fn); } },
    },
  };

  const sandbox = {
    browser,
    console,
    URL,
    URLSearchParams,
    setTimeout,
    clearTimeout,
    Promise,
    document: {
      hidden: false,
      documentElement: makeElement("html"),
      scrollingElement: makeElement("scrolling"),
      getElementById: getEl,
      querySelector: () => null,
      querySelectorAll: () => [],
      createElement: () => makeElement(),
      addEventListener(type, fn) {
        if (!docListeners.has(type)) docListeners.set(type, []);
        docListeners.get(type).push(fn);
      },
    },
    window: null,
    CSS: { supports: () => true },
    navigator: { userAgent: "Mobile Safari", maxTouchPoints: 5 },
    innerWidth: 390,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    location: { search, href: `safari-web-extension://test/pages/popup/popup.html${search}` },
    close: () => {},
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, []);
      winListeners.get(type).push(fn);
    },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;

  const instrumented = rawPopupSource.replace(
    "const load = refreshUi();",
    "const load = globalThis.__popupLoadPromise = refreshUi();"
  );
  vm.runInNewContext(instrumented, sandbox, { filename: "popup.js" });
  for (const fn of docListeners.get("DOMContentLoaded") || []) fn();
  await sandbox.__popupLoadPromise;

  const settle = async () => {
    await new Promise((resolve) => setTimeout(resolve, 160));
    if (sandbox.__popupLoadPromise) await sandbox.__popupLoadPromise;
  };

  return { elements, nativeMessages, onActivatedListeners, settle, getEl };
}

// 1. Bound ?tabId= points directly at claude.ai even when Safari's currentWindow
//    query erroneously returns the Private window's uguu.se tab.
{
  const tabsById = new Map([
    [11, { id: 11, windowId: 1, active: true, incognito: true, url: "https://uguu.se/" }],
    [42, { id: 42, windowId: 2, active: true, incognito: false, url: "https://claude.ai/chat/1" }],
  ]);
  const probeByTabId = new Map([
    [11, { ok: true, host: "uguu.se", protocol: "https:", visible: false, hasFocus: false }],
    [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: true }],
  ]);
  const { elements, nativeMessages } = await runPopupScenario({
    search: "?tabId=42",
    tabsById,
    queryTabs: (q) => q.currentWindow ? [tabsById.get(11)] : [tabsById.get(11), tabsById.get(42)],
    probeByTabId,
  });
  assert.equal(elements.get("site-host").textContent, "claude.ai");
  assert.ok(nativeMessages.every((m) => m.host !== "uguu.se"), "never queries state for private tab");
  console.log("PASS: ?tabId=42 targets claude.ai despite currentWindow returning private uguu.se");
}

// 2. Without ?tabId=, when currentWindow returns a hidden Private tab (visible: false)
//    while another active tab is actually visible on screen (visible: true), popup
//    self-corrects to the visible tab and routes zapper toggles to it.
{
  const tabsById = new Map([
    [11, { id: 11, windowId: 1, active: true, incognito: true, url: "https://uguu.se/" }],
    [42, { id: 42, windowId: 2, active: true, incognito: false, url: "https://claude.ai/chat/1" }],
  ]);
  const probeByTabId = new Map([
    [11, { ok: true, host: "uguu.se", protocol: "https:", visible: false, hasFocus: false }],
    [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: false }],
  ]);
  const { elements, nativeMessages, settle } = await runPopupScenario({
    search: "",
    tabsById,
    queryTabs: (q) => q.currentWindow ? [tabsById.get(11)] : [tabsById.get(11), tabsById.get(42)],
    probeByTabId,
  });
  assert.equal(elements.get("site-host").textContent, "claude.ai");
  const zapperToggle = elements.get("zapper-enabled-toggle");
  zapperToggle.checked = false;
  zapperToggle.dispatchEvent({ type: "change" });
  await settle();
  const zapperMutation = nativeMessages.find((m) => m.action === "setSiteZapperDisabled");
  assert.ok(zapperMutation, "zapper toggle sends native mutation");
  assert.equal(zapperMutation.hostname, "claude.ai", "zapper mutation targets claude.ai, not uguu.se");
  console.log("PASS: hidden currentWindow tab self-corrects to visible active tab and routes zapper toggle");
}

// 3. Side-by-side visible windows (macOS/iPadOS): when currentWindow's tab is itself
//    visible, popup must stay on it even if another window is also visible & focused.
{
  const tabsById = new Map([
    [20, { id: 20, windowId: 1, active: true, url: "https://left.example/" }],
    [21, { id: 21, windowId: 2, active: true, url: "https://right.example/" }],
  ]);
  const probeByTabId = new Map([
    [20, { ok: true, host: "left.example", protocol: "https:", visible: true, hasFocus: false }],
    [21, { ok: true, host: "right.example", protocol: "https:", visible: true, hasFocus: true }],
  ]);
  const { elements } = await runPopupScenario({
    search: "",
    tabsById,
    queryTabs: (q) => q.currentWindow ? [tabsById.get(20)] : [tabsById.get(20), tabsById.get(21)],
    probeByTabId,
  });
  assert.equal(elements.get("site-host").textContent, "left.example");
  console.log("PASS: visible currentWindow tab is never overridden by another visible window");
}

// 4. Same-window tab switch updates boundTabId so an open popup follows the new tab.
{
  const tabsById = new Map([
    [42, { id: 42, windowId: 2, active: true, url: "https://claude.ai/" }],
    [43, { id: 43, windowId: 2, active: true, url: "https://example.org/" }],
  ]);
  const probeByTabId = new Map([
    [42, { ok: true, host: "claude.ai", protocol: "https:", visible: true, hasFocus: true }],
    [43, { ok: true, host: "example.org", protocol: "https:", visible: true, hasFocus: true }],
  ]);
  const { elements, onActivatedListeners, settle } = await runPopupScenario({
    search: "?tabId=42",
    tabsById,
    queryTabs: () => [tabsById.get(43)],
    probeByTabId,
  });
  assert.equal(elements.get("site-host").textContent, "claude.ai");
  for (const fn of onActivatedListeners) fn({ tabId: 43, windowId: 2 });
  await settle();
  assert.equal(elements.get("site-host").textContent, "example.org");
  console.log("PASS: same-window tabs.onActivated updates boundTabId");
}

// 5. Closed/stale ?tabId= falls back cleanly to active-tab queries.
{
  const tabsById = new Map([
    [50, { id: 50, windowId: 1, active: true, url: "https://fallback.example/" }],
  ]);
  const probeByTabId = new Map([
    [50, { ok: true, host: "fallback.example", protocol: "https:", visible: true, hasFocus: true }],
  ]);
  const { elements } = await runPopupScenario({
    search: "?tabId=999",
    tabsById,
    queryTabs: () => [tabsById.get(50)],
    probeByTabId,
  });
  assert.equal(elements.get("site-host").textContent, "fallback.example");
  console.log("PASS: stale ?tabId= falls back cleanly to tabs.query");
}
