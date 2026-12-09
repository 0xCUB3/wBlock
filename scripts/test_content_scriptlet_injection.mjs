// Behavioral checks for the shipped (minified) content script. It applies the
// per-page payload in frames the background page hands back (blank frames):
// selectors as a style element, procedural filters through wbeProcedural, and
// no page-context scripts (scriptlets need the background). It also covers the wBlock lifecycle,
// Init-handoff, and tracking-cleanup behavior that must not change.
//
// Run: node scripts/test_content_scriptlet_injection.mjs [path/to/content.js]
// Defaults to "wBlock Scripts (iOS)/Resources/content.js".

import { readFileSync, statSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const bundlePath = process.argv[2]
  ?? path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "content.js");
const source = readFileSync(bundlePath, "utf8");

let failures = 0;
const check = (name, cond) => {
  console.log(`${cond ? "PASS" : "FAIL"}: ${name}`);
  if (!cond) failures += 1;
};
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

// --- DOM stubs ---
const appended = [];
const makeEl = tag => ({
  tagName: tag,
  attributes: {},
  textContent: "",
  setAttribute(k, v) { this.attributes[k] = v; },
  appendChild(c) { (this.children ||= []).push(c); return c; },
  removeChild() {},
  remove() {},
  addEventListener() {},
  style: {},
  sheet: null,
  parentNode: null,
});
const documentStub = {
  readyState: "loading",
  documentElement: {
    appendChild(el) {
      appended.push(el);
      // Real script tags execute synchronously on append and remove
      // themselves (the bundle detects success via parentNode === null).
      el.parentNode = null;
      return el;
    },
    removeChild() {},
    addEventListener() {},
  },
  head: null,
  createElement: tag => makeEl(tag),
  createTextNode: text => ({ text }),
  addEventListener() {},
  removeEventListener() {},
  getElementsByTagName: () => [],
  querySelector: () => null,
  querySelectorAll: () => [],
};

const windowStub = {
  addEventListener() {},
  removeEventListener() {},
  dispatchEvent() { return true; },
};
const saved = {};
const globals = {
  document: documentStub,
  Node: class Node {},
  Element: class Element {},
  HTMLElement: class HTMLElement {},
  MutationObserver: class { observe() {} disconnect() {} },
  getComputedStyle: () => ({}),
  navigator: { userAgent: "test" },
  location: { href: "https://example.com/", hostname: "example.com" },
  Event: class Event { constructor(name) { this.name = name; } },
  CustomEvent: class CustomEvent { constructor(name) { this.name = name; } },
  CSS: { supports: () => false },
  requestAnimationFrame: cb => setTimeout(cb, 0),
};
for (const [k, v] of Object.entries(globals)) {
  saved[k] = Object.getOwnPropertyDescriptor(globalThis, k);
  Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true });
}

const withGlobals = async (globals, fn) => {
  const saved = {};
  for (const [k, v] of Object.entries(globals)) {
    saved[k] = Object.getOwnPropertyDescriptor(globalThis, k);
    Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true });
  }
  try {
    return await fn();
  } finally {
    for (const [k, desc] of Object.entries(saved)) {
      if (desc === undefined) delete globalThis[k];
      else Object.defineProperty(globalThis, k, desc);
    }
  }
};
const frameGlobals = document => ({
  document,
  Node: class Node {},
  Element: class Element {},
  HTMLElement: class HTMLElement {},
  MutationObserver: class { observe() {} disconnect() {} },
  getComputedStyle: () => ({}),
  navigator: { userAgent: "test" },
  location: { href: "about:blank", hostname: "", protocol: "about:" },
  Event: class Event { constructor(name) { this.name = name; } },
  CustomEvent: class CustomEvent { constructor(name) { this.name = name; } },
  CSS: { supports: () => false },
  requestAnimationFrame: cb => setTimeout(cb, 0),
});

// Blank frames: the background page returns the payload and this script applies it.
const runBlankFrameWithPayload = async payload => {
  appended.length = 0;
  const applied = [];
  const win = {
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() { return true; },
    location: { href: "about:blank", hostname: "", protocol: "about:" },
    wbeProcedural: { apply: filters => applied.push(filters) },
  };
  const browserPayload = {
    runtime: {
      onMessage: { addListener() {} },
      sendMessage(message) {
        if (message && message.type === "InitContentScript") {
          return Promise.resolve({ type: "InitContentScript", disabled: false, paused: false, payload });
        }
        return Promise.resolve({});
      },
    },
  };
  await withGlobals(frameGlobals(documentStub), async () => {
    new Function("browser", "window", "self", source)(browserPayload, win, win);
    await sleep(20);
  });
  return { applied, styles: appended.filter(el => el.tagName === "style"), scripts: appended.filter(el => el.tagName === "script") };
};

{
  const selectorsOnly = await runBlankFrameWithPayload({
    css: ["#blank-probe", "div.ad"],
    procedural: ['{"selector":[{"type":"css","arg":"div"}]}'],
    scriptlets: [["set-constant", "payloadProbe", "1"]],
  });
  check(
    "blank frame hides each selector as its own rule",
    selectorsOnly.styles.length === 1
      && selectorsOnly.styles[0].textContent === "#blank-probe { display: none !important; }\ndiv.ad { display: none !important; }"
  );
  check(
    "blank frame hands procedural filters to wbeProcedural",
    selectorsOnly.applied.length === 1 && selectorsOnly.applied[0][0] === '{"selector":[{"type":"css","arg":"div"}]}'
  );
  check(
    "blank frame adds no page script (scriptlets need the background's injection)",
    selectorsOnly.scripts.length === 0
  );

  const media = '@media (max-width: 768px) { .ad { margin: 0 !important; } }';
  const styled = await runBlankFrameWithPayload({ css: [], styles: [media], procedural: [], scriptlets: [] });
  check("blank frame preserves conditional stylesheets", styled.styles.length === 1 && styled.styles[0].textContent === media);

  const empty = await runBlankFrameWithPayload({ css: [], procedural: [], scriptlets: [] });
  check(
    "empty blank-frame payload injects nothing",
    empty.styles.length === 0 && empty.scripts.length === 0 && empty.applied.length === 0
  );
}

// --- InitContentScript state handoff ---
// Contract: authoritative native state in the Init response removes the
// redundant per-frame disabled-state lookup, while old responses still use the
// compatibility lookup.
try {
  const raceAppended = [];
  const raceMakeEl = tag => ({
    tagName: tag,
    attributes: {},
    textContent: "",
    setAttribute(k, v) { this.attributes[k] = v; },
    appendChild(c) { (this.children ||= []).push(c); return c; },
    removeChild() {},
    remove() {},
    addEventListener() {},
    style: {},
    sheet: null,
    parentNode: null,
  });
  const raceDoc = {
    readyState: "loading",
    documentElement: {
      appendChild(el) {
        raceAppended.push(el);
        el.parentNode = null;
        return el;
      },
      removeChild() {},
      addEventListener() {},
    },
    head: null,
    createElement: tag => raceMakeEl(tag),
    createTextNode: text => ({ text }),
    addEventListener() {},
    removeEventListener() {},
    getElementsByTagName: () => [],
    querySelector: () => null,
    querySelectorAll: () => [],
  };
  const raceLocation = { href: "https://youtube.com/", hostname: "youtube.com" };
  const raceWindow = {
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() { return true; },
    location: raceLocation,
  };
  const raceGlobals = {
    document: raceDoc,
    Node: class Node {},
    Element: class Element {},
    HTMLElement: class HTMLElement {},
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({}),
    navigator: { userAgent: "test" },
    location: raceLocation,
    Event: class Event { constructor(name) { this.name = name; } },
    CustomEvent: class CustomEvent { constructor(name) { this.name = name; } },
    CSS: { supports: () => false },
    requestAnimationFrame: cb => setTimeout(cb, 0),
  };
  const raceSaved = {};
  for (const [k, v] of Object.entries(raceGlobals)) {
    raceSaved[k] = Object.getOwnPropertyDescriptor(globalThis, k);
    Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true });
  }

  // Recorded sendMessage calls so we can assert the Init request happened.
  const sentMessages = [];
  let fallbackRequested = false;
  const raceBrowser = {
    runtime: {
      onMessage: { addListener() {} },
      sendMessage(msg) {
        sentMessages.push(msg);
        if (msg.action === "wblock:getBlockingState") {
          fallbackRequested = true;
          return Promise.resolve({ disabled: true, paused: false });
        }
        // InitContentScript: return a real payload so scriptlet injection is
        // observable downstream.
        if (msg.type === "InitContentScript") {
          return Promise.resolve({
            disabled: false,
            paused: false,
            payload: {
              css: ["#race-probe"],
              procedural: [],
              scriptlets: [],
            },
          });
        }
        return Promise.resolve({});
      },
    },
  };

  try {
    const run = new Function("browser", "window", "self", source);
    run(raceBrowser, raceWindow, raceWindow);

    // Flush microtasks so the Init response and applyConfiguration settle.
    await new Promise(resolve => setTimeout(resolve, 50));

    const initSent = sentMessages.some(m => m && m.type === "InitContentScript");
    check(
      "InitContentScript sent with authoritative state response",
      initSent,
    );

    const disabledRequested = sentMessages.some(m => m && m.action === "wblock:getSiteDisabledState");
    check(
      "authoritative Init response avoids disabled-state lookup",
      !disabledRequested && !fallbackRequested,
    );

    const raceStyleEls = raceAppended.filter(el => el.tagName === "style");
    check(
      "payload from authoritative Init response is applied",
      raceStyleEls.some(el => (el.textContent || "").includes("#race-probe")),
    );

    const errorMessages = [];
    const errorBrowser = {
      runtime: {
        onMessage: { addListener() {} },
        sendMessage(message) {
          errorMessages.push(message);
          if (message.type === "InitContentScript") {
            return Promise.resolve({ type: "InitContentScript", state: "error", error: "native failed" });
          }
          return Promise.resolve({ ok: true, cleanUrl: "https://youtube.com/?utm_source=test" });
        },
      },
    };
    const errorRun = new Function("browser", "window", "self", source);
    errorRun(errorBrowser, raceWindow, raceWindow);
    await new Promise(resolve => setTimeout(resolve, 20));
    check(
      "native Init error suppresses removeparam cleanup",
      !errorMessages.some(message => message && message.action === "wblock:getCleanURL"),
    );
  } finally {
    for (const [k, desc] of Object.entries(raceSaved)) {
      if (desc === undefined) delete globalThis[k];
      else Object.defineProperty(globalThis, k, desc);
    }
  }
} catch (err) {
  check("timing-race block ran without throwing", false);
  console.error(err);
}

// --- Lifecycle event fidelity ---
// Configuration latency must not install listeners that replace native events.
// Passive pageshow/pagehide observers (bfcache restore and top-frame #861
// onMessage detach) and passive contextmenu target capture (Zap Element) are
// allowed; page lifecycle events (DOMContentLoaded, load, readystatechange) are never stopped or wrapped.
const runLifecycleScenario = async ({ href, readyState, topLevel = true, title = "", pendingInit = false }) => {
  const documentListeners = [];
  const windowListeners = [];
  const sentMessages = [];
  const url = new URL(href);
  const documentScenario = {
    readyState,
    title,
    documentElement: {
      appendChild() {},
      removeChild() {}
    },
    addEventListener: name => documentListeners.push(name),
    removeEventListener() {},
    createElement: () => ({
      setAttribute() {},
      appendChild() {},
      remove() {},
      parentNode: null,
      style: {}
    }),
    createTextNode: text => ({ text }),
    querySelector: () => null,
    querySelectorAll: () => [],
    getElementsByTagName: () => [],
    head: null
  };
  const windowScenario = {
    location: { href, hostname: url.hostname, pathname: url.pathname, protocol: url.protocol },
    frameElement: topLevel ? null : {},
    addEventListener: name => windowListeners.push(name),
    removeEventListener() {},
    dispatchEvent: () => true
  };
  windowScenario.top = topLevel ? windowScenario : {};
  const saved = {};
  const globals = {
    document: documentScenario,
    window: windowScenario,
    location: windowScenario.location,
    Node: class Node {},
    Element: class Element {},
    HTMLElement: class HTMLElement {},
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({}),
    navigator: { userAgent: "test" },
    Event: class Event { constructor(name) { this.name = name; } },
    CustomEvent: class CustomEvent { constructor(name) { this.name = name; } },
    CSS: { supports: () => false },
    requestAnimationFrame: cb => setTimeout(cb, 0)
  };
  for (const [key, value] of Object.entries(globals)) {
    saved[key] = Object.getOwnPropertyDescriptor(globalThis, key);
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
  }
  try {
    const browserScenario = {
      runtime: {
        sendMessage(message) {
          sentMessages.push(message);
          if (pendingInit && message && message.type === "InitContentScript") {
            return new Promise(() => {});
          }
          return Promise.resolve({});
        },
        onMessage: { addListener() {} }
      }
    };
    const run = new Function("browser", "window", "self", source);
    run(browserScenario, windowScenario, windowScenario);
    await sleep(10);
    return { documentListeners, windowListeners, sentMessages };
  } finally {
    for (const [key, descriptor] of Object.entries(saved)) {
      if (descriptor === undefined) delete globalThis[key];
      else Object.defineProperty(globalThis, key, descriptor);
    }
  }
};

try {
  const isAllowedHTTPDocumentListener = name => name === "contextmenu" || name === "click";
  const loading = await runLifecycleScenario({ href: "https://example.com/", readyState: "loading", pendingInit: true });
  check("top-level HTTP(S) documents preserve native lifecycle events",
    loading.documentListeners.every(isAllowedHTTPDocumentListener)
    && loading.windowListeners.every(name => name === "pageshow" || name === "pagehide"));

  const subframe = await runLifecycleScenario({ href: "https://example.com/frame", readyState: "loading", topLevel: false, pendingInit: true });
  check("HTTP(S) subframes preserve native lifecycle events",
    subframe.documentListeners.every(isAllowedHTTPDocumentListener)
    && subframe.windowListeners.every(name => name === "pageshow"));

  const blankTop = await runLifecycleScenario({ href: "about:blank", readyState: "loading" });
  check("top-level blank documents preserve native lifecycle events",
    blankTop.documentListeners.every(name => name === "contextmenu")
    && blankTop.windowListeners.every(name => name === "pageshow" || name === "pagehide"));

  const blankFrame = await runLifecycleScenario({ href: "about:blank", readyState: "loading", topLevel: false, pendingInit: true });
  check("blank frames preserve native lifecycle events",
    blankFrame.documentListeners.every(name => name === "contextmenu")
    && blankFrame.windowListeners.every(name => name === "pageshow"));

  const dataFrame = await runLifecycleScenario({ href: "data:text/html,frame", readyState: "loading", topLevel: false });
  check("data frames preserve native lifecycle events",
    dataFrame.documentListeners.every(name => name === "contextmenu")
    && dataFrame.windowListeners.every(name => name === "pageshow"));

  const interactive = await runLifecycleScenario({ href: "https://example.com/interactive", readyState: "interactive" });
  check("interactive HTTP(S) documents do not add lifecycle listeners",
    interactive.documentListeners.every(isAllowedHTTPDocumentListener)
    && interactive.windowListeners.every(name => name === "pageshow" || name === "pagehide"));

  const complete = await runLifecycleScenario({ href: "https://example.com/complete", readyState: "complete" });
  check("complete documents do not add lifecycle listeners",
    complete.documentListeners.every(isAllowedHTTPDocumentListener)
    && complete.windowListeners.every(name => name === "pageshow" || name === "pagehide"));

  const cloudflareFrame = await runLifecycleScenario({ href: "https://challenges.cloudflare.com/turnstile", readyState: "loading", topLevel: false });
  check("Cloudflare frames still skip initialization", !cloudflareFrame.sentMessages.some(message => message && message.type === "InitContentScript"));
} catch (error) {
  check("lifecycle interception scope checks ran without throwing", false);
  console.error(error);
}

// --- Tracking URL cleanup non-reload verification ---
// Removing tracking parameters in-place must use history.replaceState and must
// never invoke location.replace / location.reload to avoid infinite reload loops.
const runTrackingCleanupScenario = async ({ href, cleanUrlResponse, runtimeError = false, challengeDuringCleanup = false, navigateDuringCleanup = false }) => {
  let replaceStateCalls = [];
  let locationReplaceCalls = [];
  let locationReloadCalls = [];
  const url = new URL(href);
  const locationScenario = {
    href,
    hostname: url.hostname,
    pathname: url.pathname,
    search: url.search,
    protocol: url.protocol,
    replace: target => { locationReplaceCalls.push(target); },
    reload: () => { locationReloadCalls.push(true); }
  };
  const historyScenario = {
    state: { key: "initial" },
    replaceState: (state, title, url) => {
      replaceStateCalls.push({ state, title, url });
    }
  };
  const documentScenario = {
    readyState: "loading",
    title: "Example Page",
    documentElement: {
      appendChild() {},
      removeChild() {}
    },
    addEventListener() {},
    removeEventListener() {},
    createElement: () => ({
      setAttribute() {},
      appendChild() {},
      remove() {},
      parentNode: null,
      style: {}
    }),
    createTextNode: text => ({ text }),
    querySelector: () => null,
    querySelectorAll: () => [],
    getElementsByTagName: () => [],
    head: null
  };
  const windowScenario = {
    location: locationScenario,
    history: historyScenario,
    frameElement: null,
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent: () => true
  };
  windowScenario.top = windowScenario;

  const saved = {};
  const globals = {
    document: documentScenario,
    window: windowScenario,
    location: locationScenario,
    history: historyScenario,
    Node: class Node {},
    Element: class Element {},
    HTMLElement: class HTMLElement {},
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({}),
    navigator: { userAgent: "test" },
    Event: class Event { constructor(name) { this.name = name; } },
    CustomEvent: class CustomEvent { constructor(name) { this.name = name; } },
    CSS: { supports: () => false },
    requestAnimationFrame: cb => setTimeout(cb, 0)
  };
  for (const [key, value] of Object.entries(globals)) {
    saved[key] = Object.getOwnPropertyDescriptor(globalThis, key);
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
  }

  try {
    const browserScenario = {
      runtime: {
        sendMessage(message) {
          if (message && message.type === "InitContentScript") {
            return Promise.resolve({ type: "InitContentScript", disabled: false, paused: false, payload: { css: [], procedural: [], scriptlets: [] } });
          }
          if (message && message.action === "wblock:getCleanURL") {
            if (runtimeError) {
              return Promise.reject(new Error("runtime disconnected"));
            }
            if (challengeDuringCleanup) documentScenario.querySelector = () => ({});
            if (navigateDuringCleanup) locationScenario.href = "https://example.com/another-page";
            return Promise.resolve({ ok: true, cleanUrl: cleanUrlResponse });
          }
          return Promise.resolve({});
        },
        onMessage: { addListener() {} }
      }
    };
    const run = new Function("browser", "window", "self", source);
    run(browserScenario, windowScenario, windowScenario);
    await sleep(20);
    return { replaceStateCalls, locationReplaceCalls, locationReloadCalls };
  } finally {
    for (const [key, descriptor] of Object.entries(saved)) {
      if (descriptor === undefined) delete globalThis[key];
      else Object.defineProperty(globalThis, key, descriptor);
    }
  }
};

try {
  const cleanUrlResult = await runTrackingCleanupScenario({
    href: "https://example.com/page?utm_source=newsletter&utm_medium=email",
    cleanUrlResponse: "https://example.com/page"
  });
  check(
    "URL tracking cleanup uses history.replaceState",
    cleanUrlResult.replaceStateCalls.length === 1 && cleanUrlResult.replaceStateCalls[0].url === "https://example.com/page"
  );
  check(
    "URL tracking cleanup never triggers location.replace or reload",
    cleanUrlResult.locationReplaceCalls.length === 0 && cleanUrlResult.locationReloadCalls.length === 0
  );

  const challengeResult = await runTrackingCleanupScenario({
    href: "https://example.com/page?token=keep",
    cleanUrlResponse: "https://example.com/page",
    challengeDuringCleanup: true
  });
  check("challenge markup arriving during cleanup prevents URL rewriting", challengeResult.replaceStateCalls.length === 0);

  const movedResult = await runTrackingCleanupScenario({ href: "https://example.com/?utm_source=x",
    cleanUrlResponse: "https://example.com/", navigateDuringCleanup: true });
  check("navigation during cleanup cannot restore an old URL", movedResult.replaceStateCalls.length === 0);

  const unchangedResult = await runTrackingCleanupScenario({
    href: "https://example.com/landing?utm_source=keep&x=1",
    cleanUrlResponse: "https://example.com/landing?utm_source=keep&x=1"
  });
  check("unchanged filter result preserves tracking parameters", unchangedResult.replaceStateCalls.length === 0);

  const fallbackResult = await runTrackingCleanupScenario({
    href: "https://example.com/landing?fbclid=IwAR123456&gclid=789",
    runtimeError: true
  });
  check(
    "URL tracking cleanup fails closed when rules are unavailable",
    fallbackResult.replaceStateCalls.length === 0
  );
  check(
    "URL tracking fallback cleanup never triggers location.replace or reload",
    fallbackResult.locationReplaceCalls.length === 0 && fallbackResult.locationReloadCalls.length === 0
  );
} catch (error) {
  check("tracking cleanup non-reload checks ran without throwing", false);
  console.error(error);
}

// Retry only the scriptlets that the background could not execute.
{
  const calls = [["set-constant", "probe", "1"], ["prevent-fetch", "adsbygoogle"]];
  const requests = [];
  const location = { href: "https://example.com/", hostname: "example.com", protocol: "https:" };
  const win = { ...windowStub, location };
  win.top = win;
  await withGlobals({ ...frameGlobals(documentStub), location }, async () => {
    new Function("browser", "window", "self", source)({ runtime: {
      onMessage: { addListener() {} },
      sendMessage: async message => {
        if (message.type === "InitContentScript") return { disabled: false, paused: false, payload: { scriptlets: calls } };
        if (message.action === "wblock:injectScriptlets") {
          requests.push(message.scriptlets);
          return requests.length === 1 ? { injected: false, failedScriptlets: [calls[1]] } : { injected: true };
        }
        return {};
      }
    } }, win, win);
    await sleep(100);
  });
  check("failed scriptlet handoff retries until acknowledged", requests.length === 2);
  check("scriptlet retry excludes already successful calls", JSON.stringify(requests[1]) === JSON.stringify([calls[1]]));
}

// Normal pages with Turnstile / Cloudflare precursor scripts still apply local
// payload styles and retry procedural handoff when procedural.js is not loaded.
{
  const rules = ['{"selector":[{"type":"css-selector","arg":"div"},{"type":"has-text","arg":"Ad"}]}'];
  const proceduralRequests = [];
  const appendedStyles = [];
  const location = { href: "https://www.artnet.com/", hostname: "www.artnet.com", protocol: "https:" };
  const doc = {
    ...documentStub,
    title: "Artnet",
    head: { appendChild(el) { appendedStyles.push(el.textContent); } },
    querySelector: sel => sel.includes("challenges.cloudflare.com") || sel.includes("challenge-platform") ? {} : null,
  };
  const win = { ...windowStub, location };
  win.top = win;
  await withGlobals({ ...frameGlobals(doc), location }, async () => {
    new Function("browser", "window", "self", source)({ runtime: {
      onMessage: { addListener() {} },
      sendMessage: async message => {
        if (message.type === "InitContentScript") {
          return {
            disabled: false,
            paused: false,
            payload: { styles: ["#newsletterModal { display: none !important; }"], procedural: rules },
          };
        }
        if (message.action === "wblock:injectProcedural") {
          proceduralRequests.push(message.procedural);
          return proceduralRequests.length === 1 ? { injected: false } : { injected: true };
        }
        return {};
      }
    } }, win, win);
    await sleep(100);
  });
  check("Turnstile/precursor pages still apply fallback styles", appendedStyles.some(css => css.includes("#newsletterModal")));
  check("preloaded frame without procedural.js retries wblock:injectProcedural until acknowledged", proceduralRequests.length === 2);
}

// Real Cloudflare interstitial challenge containers still skip fallback payload application.
{
  const appendedStyles = [];
  const location = { href: "https://challenge.example/", hostname: "challenge.example", protocol: "https:" };
  const doc = {
    ...documentStub,
    title: "Site",
    head: { appendChild(el) { appendedStyles.push(el.textContent); } },
    querySelector: sel => sel.includes("#challenge-form") ? {} : null,
  };
  const win = { ...windowStub, location };
  win.top = win;
  await withGlobals({ ...frameGlobals(doc), location }, async () => {
    new Function("browser", "window", "self", source)({ runtime: {
      onMessage: { addListener() {} },
      sendMessage: async message => message.type === "InitContentScript"
        ? { disabled: false, paused: false, payload: { styles: ["#ad { display: none !important; }"] } }
        : {},
    } }, win, win);
    await sleep(40);
  });
  check("real Cloudflare interstitial (#challenge-form) still skips fallback payload", appendedStyles.length === 0);
}

if (failures > 0) {
  console.error(`\n${failures} content scriptlet injection check(s) failed`);
  process.exit(1);
}
console.log("\nAll content scriptlet injection checks passed");
process.exit(0);
