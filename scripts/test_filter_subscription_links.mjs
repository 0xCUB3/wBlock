// Behavioral and security checks for filter-list subscription link handling
// across the shipped (minified) content.js and background.js bundles.
//
// Verifies ABP (abp:subscribe, subscribe.adblockplus.org), uBlock Origin
// (ubo:subscribe), AdGuard (adguard:subscribe), and wBlock (wblockapp://subscribe)
// links, plus trusted-click enforcement, disallowed-URL rejection, native vs tab
// handoff, and rate limiting.
//
// Run: node scripts/test_filter_subscription_links.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";
import { runtimeMessageListener } from "./helpers/runtime-message.mjs";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const contentBundle = readFileSync(
  path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "content.js"),
  "utf8"
);
const backgroundBundle = readFileSync(
  path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "background.js"),
  "utf8"
);

let failures = 0;
const check = (name, cond) => {
  console.log(`${cond ? "PASS" : "FAIL"}: ${name}`);
  if (!cond) failures += 1;
};
const tick = () => new Promise(resolve => setTimeout(resolve, 15));

// ---------------------------------------------------------------------------
// Phase 1: content.js click interception
// ---------------------------------------------------------------------------

const loadContentScript = ({ sendMessageImpl }) => {
  const clickListeners = [];
  const messages = [];
  class FakeElement {
    constructor(href) {
      this.href = href;
    }
    closest(selector) {
      return selector === "a[href]" && this.href ? this : null;
    }
    getAttribute(name) {
      return name === "href" ? this.href : null;
    }
  }

  const windowObj = {
    location: { href: "https://github.com/example/lists", hostname: "github.com", pathname: "/example/lists", protocol: "https:" },
    frameElement: null,
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent: () => true,
    MutationObserver: class { observe() {} disconnect() {} }
  };
  windowObj.top = windowObj;

  const documentObj = {
    readyState: "complete",
    title: "Lists",
    documentElement: { appendChild: el => el, removeChild() {} },
    head: null,
    createElement: () => ({ setAttribute() {}, appendChild() {}, remove() {}, parentNode: null, style: {} }),
    createTextNode: text => ({ text }),
    querySelector: () => null,
    querySelectorAll: () => [],
    getElementsByTagName: () => [],
    addEventListener: (name, fn) => {
      if (name === "click") clickListeners.push(fn);
    },
    removeEventListener() {}
  };

  const browserObj = {
    runtime: {
      sendMessage(message) {
        messages.push(message);
        if (message && message.type === "InitContentScript") {
          return Promise.resolve({ type: "InitContentScript", disabled: false, paused: false });
        }
        return sendMessageImpl(message);
      },
      onMessage: { addListener() {}, removeListener() {} }
    }
  };

  const sandbox = {
    console,
    setTimeout,
    clearTimeout,
    URL,
    URLSearchParams,
    document: documentObj,
    window: windowObj,
    location: windowObj.location,
    Element: FakeElement,
    Node: class Node {},
    browser: browserObj,
    getComputedStyle: () => ({ getPropertyValue: () => "" }),
    globalThis: null
  };
  sandbox.globalThis = sandbox;
  vm.runInNewContext(contentBundle, sandbox);

  const clickLink = (href, overrides = {}) => {
    let prevented = false;
    let stopped = false;
    const event = {
      isTrusted: true,
      button: 0,
      metaKey: false,
      ctrlKey: false,
      shiftKey: false,
      altKey: false,
      defaultPrevented: false,
      target: new FakeElement(href),
      preventDefault() { prevented = true; },
      stopPropagation() { stopped = true; },
      ...overrides
    };
    for (const fn of clickListeners) fn(event);
    return { prevented, stopped };
  };

  return { clickLink, messages, windowObj };
};

{
  const { clickLink, messages, windowObj } = loadContentScript({
    sendMessageImpl: () => Promise.resolve({ ok: true, openedBy: "native" })
  });

  const cases = [
    ["abp:subscribe", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fabp.txt&title=ABP%20List", "https://example.com/abp.txt", "ABP List"],
    ["ubo:subscribe", "ubo:subscribe?location=https%3A%2F%2Fexample.com%2Fubo.txt&amp;title=uBO+List", "https://example.com/ubo.txt", "uBO List"],
    ["adguard:subscribe", "adguard:subscribe?location=https%3A%2F%2Fexample.com%2Fag.txt&title=AdGuard", "https://example.com/ag.txt", "AdGuard"],
    ["subscribe.adblockplus.org", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fgh.txt&title=GitHub%20List", "https://example.com/gh.txt", "GitHub List"],
    ["wblockapp://subscribe url alias", "wblockapp://subscribe?url=https%3A%2F%2Fexample.com%2Fwb.txt", "https://example.com/wb.txt", ""]
  ];

  for (const [label, href, expectedLocation, expectedTitle] of cases) {
    const before = messages.length;
    const result = clickLink(href);
    await tick();
    const sent = messages.slice(before).find(m => m && m.action === "wblock:openFilterSubscription");
    check(
      `content.js intercepts ${label}`,
      result.prevented && result.stopped && sent && sent.location === expectedLocation && sent.title === expectedTitle
    );
  }

  // Ignored cases: untrusted, non-primary button, modifier key, non-subscribe URLs, disallowed targets.
  const ignoredCases = [
    ["untrusted click", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fa.txt", { isTrusted: false }],
    ["right click", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fa.txt", { button: 2 }],
    ["meta-click", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fa.txt", { metaKey: true }],
    ["adguard non-subscribe deep link", "adguard://activate?location=https%3A%2F%2Fexample.com%2Fa.txt", {}],
    ["javascript location", "abp:subscribe?location=javascript%3Aalert(1)", {}],
    ["userscript location", "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Fbad.user.js", {}],
    ["ordinary link", "https://github.com/0xCUB3/wBlock", {}]
  ];

  for (const [label, href, overrides] of ignoredCases) {
    const before = messages.length;
    const result = clickLink(href, overrides);
    await tick();
    const sent = messages.slice(before).find(m => m && m.action === "wblock:openFilterSubscription");
    check(`content.js ignores ${label}`, !result.prevented && !sent);
  }

  check("content.js did not navigate window.location when background succeeded", windowObj.location.href === "https://github.com/example/lists");
}

// Fallback vs rate-limit handling in content.js
{
  const { clickLink, windowObj } = loadContentScript({
    sendMessageImpl: () => Promise.resolve({ ok: false, error: "Rate limited" })
  });
  clickLink("abp:subscribe?location=https%3A%2F%2Fexample.com%2Frl.txt&title=RL");
  await tick();
  check("content.js does not fall back to window.location on rate limit", windowObj.location.href === "https://github.com/example/lists");
}
{
  const { clickLink, windowObj } = loadContentScript({
    sendMessageImpl: () => Promise.resolve({ ok: false, error: "Unavailable" })
  });
  clickLink("abp:subscribe?location=https%3A%2F%2Fexample.com%2Ffb.txt&title=Fallback");
  await tick();
  check(
    "content.js falls back to wblockapp://subscribe when background fails",
    windowObj.location.href === "wblockapp://subscribe?location=https%3A%2F%2Fexample.com%2Ffb.txt&title=Fallback"
  );
}

// ---------------------------------------------------------------------------
// Phase 2: background.js native vs tab handoff and security checks
// ---------------------------------------------------------------------------

const loadBackground = ({ nativeOpenAppResult }) => {
  const nativeMessages = [];
  const tabUpdates = [];
  let now = 10_000;
  let onMessage = null;
  const listenerStub = { addListener() {} };

  const browserObj = {
    runtime: {
      getURL: rel => `safari-web-extension://test/${rel}`,
      sendNativeMessage: (_appId, message) => {
        nativeMessages.push(message);
        if (message && message.action === "openApp") return Promise.resolve(nativeOpenAppResult);
        return Promise.resolve({ ok: true });
      },
      onMessage: { addListener: fn => { onMessage = runtimeMessageListener(fn); } },
      onInstalled: listenerStub,
      onStartup: listenerStub
    },
    storage: {
      local: { get: async () => ({}), set: async () => {}, remove: async () => {} },
      session: { get: async () => ({}), set: async () => {}, remove: async () => {} }
    },
    tabs: {
      query: async () => [],
      update: async (tabId, props) => { tabUpdates.push({ tabId, props }); },
      sendMessage: async () => ({}),
      onUpdated: listenerStub,
      onActivated: listenerStub,
      onRemoved: listenerStub
    },
    windows: { onFocusChanged: listenerStub },
    webNavigation: {
      onCommitted: listenerStub,
      onCompleted: listenerStub,
      onBeforeNavigate: listenerStub,
      onDOMContentLoaded: listenerStub
    },
    scripting: {
      getRegisteredContentScripts: async () => [],
      registerContentScripts: async () => {},
      unregisterContentScripts: async () => {},
      executeScript: async () => [{}],
      insertCSS: async () => {}
    },
    declarativeNetRequest: {
      getDynamicRules: async () => [],
      updateDynamicRules: async () => {},
      getSessionRules: async () => [],
      updateSessionRules: async () => {}
    },
    action: {
      setBadgeText: async () => {},
      setBadgeBackgroundColor: async () => {},
      setIcon: async () => {}
    },
    contextMenus: { create() {}, removeAll: async () => {}, onClicked: listenerStub }
  };

  const FakeDate = class extends Date {
    static now() { return now; }
  };

  const sandbox = {
    console,
    setTimeout,
    clearTimeout,
    setInterval: () => 0,
    clearInterval() {},
    URL,
    URLSearchParams,
    Date: FakeDate,
    browser: browserObj,
    fetch: async () => ({ ok: false, status: 404, text: async () => "" }),
    globalThis: null
  };
  sandbox.globalThis = sandbox;
  vm.runInNewContext(backgroundBundle, sandbox);

  return {
    send: (msg, sender) => onMessage(msg, sender),
    nativeMessages,
    tabUpdates,
    advanceMs: ms => { now += ms; }
  };
};

// macOS native handoff
{
  const bg = loadBackground({ nativeOpenAppResult: { ok: true } });
  const sender = { tab: { id: 7 }, frameId: 0, url: "https://github.com/0xCUB3/wBlock" };
  const res = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://example.com/list.txt", title: "List" },
    sender
  );
  const openMsg = bg.nativeMessages.find(m => m && m.action === "openApp" && m.destination === "subscribe");
  check(
    "background.js opens macOS native openApp without tab update",
    res && res.ok === true && res.openedBy === "native" && openMsg && openMsg.location === "https://example.com/list.txt" && openMsg.title === "List" && bg.tabUpdates.length === 0
  );

  // Rate limit blocks immediate second call
  const limited = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://example.com/list2.txt", title: "List 2" },
    sender
  );
  check("background.js rate-limits rapid subscription requests", limited && limited.ok === false && limited.error === "Rate limited");

  // After cooldown, disallowed URLs and unverified senders are rejected
  bg.advanceMs(1500);
  const badSender = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://example.com/list2.txt", title: "List 2" },
    { frameId: 0, url: "safari-web-extension://test/page.html" }
  );
  check("background.js rejects unverified sender", badSender && badSender.ok === false);

  const badURL = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://example.com/evil.user.js", title: "Evil" },
    sender
  );
  check("background.js rejects .user.js location", badURL && badURL.ok === false);

  const nestedRedirect = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://subscribe.adblockplus.org/?location=https://example.com/a.txt", title: "Nested" },
    sender
  );
  check("background.js rejects nested subscribe.adblockplus.org location", nestedRedirect && nestedRedirect.ok === false);
}

// iOS tab handoff fallback when native openApp declines
{
  const bg = loadBackground({ nativeOpenAppResult: { ok: false, error: "Unavailable" } });
  const sender = { tab: { id: 42 }, frameId: 0, url: "https://filterlists.com/" };
  const res = await bg.send(
    { action: "wblock:openFilterSubscription", location: "https://example.com/ios.txt?x=1&y=2", title: "iOS List" },
    sender
  );
  check(
    "background.js falls back to browser.tabs.update on iOS",
    res && res.ok === true && res.openedBy === "tab"
      && bg.tabUpdates.length === 1
      && bg.tabUpdates[0].tabId === 42
      && bg.tabUpdates[0].props.url === "wblockapp://subscribe?location=https%3A%2F%2Fexample.com%2Fios.txt%3Fx%3D1%26y%3D2&title=iOS+List"
  );
}

if (failures > 0) {
  console.error(`\n${failures} failure(s)`);
  process.exit(1);
}
console.log("\nAll filter subscription link tests passed.");
