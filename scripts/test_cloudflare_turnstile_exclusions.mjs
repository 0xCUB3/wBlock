// Regression tests for Cloudflare Turnstile / challenge exclusions (#1167).
// Run: node scripts/test_cloudflare_turnstile_exclusions.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  BACKGROUND_FILES,
  createSuite,
  makeBackgroundHarness,
  makeWebStorage,
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("Cloudflare Turnstile exclusion checks");
const { check } = suite;

const EXPECTED_EXCLUDES = [
  "*://challenges.cloudflare.com/*",
  "*://*.challenges.cloudflare.com/*",
  "*://*/cdn-cgi/challenge*",
];

// 1. manifest.json excludes Cloudflare challenges from all <all_urls> content_scripts
{
  const manifest = JSON.parse(readFileSync(path.join(resDir, "manifest.json"), "utf8"));
  const allUrl = (manifest.content_scripts || []).filter((e) => Array.isArray(e.matches) && e.matches.includes("<all_urls>"));
  check("manifest has only content.js on <all_urls> with Cloudflare exclude_matches",
    allUrl.length === 1 && JSON.stringify(allUrl[0]?.js) === '["content.js"]'
      && EXPECTED_EXCLUDES.every((p) => allUrl[0].exclude_matches?.includes(p)));
}

// 2. Static DNR rules allow challenges.cloudflare.com at priority 20000
{
  const rules = JSON.parse(readFileSync(path.join(resDir, "rules", "csp_strip_rules.json"), "utf8"));
  check("static DNR rules allow requests & subresources on challenges.cloudflare.com at priority 20000",
    rules.some((r) => r.priority === 20000 && r.action?.type === "allow" && r.condition?.requestDomains?.includes("challenges.cloudflare.com"))
      && rules.some((r) => r.priority === 20000 && r.action?.type === "allow" && r.condition?.domains?.includes("challenges.cloudflare.com")));
}

// 3. gpc.js skips Navigator.prototype mutation on Cloudflare challenge frames
{
  const gpcSource = readFileSync(path.join(resDir, "gpc.js"), "utf8");
  const runGpc = (hostname, pathname) => {
    function Navigator() {}
    vm.runInContext(gpcSource, vm.createContext({ Navigator, location: { hostname, pathname } }));
    return Object.getOwnPropertyDescriptor(Navigator.prototype, "globalPrivacyControl");
  };
  check("gpc.js skips Cloudflare challenge frames and defines globalPrivacyControl on normal pages",
    runGpc("challenges.cloudflare.com", "/cdn-cgi/challenge-platform/h/b") === undefined
      && runGpc("debug.challenges.cloudflare.com", "/") === undefined
      && runGpc("example.com", "/cdn-cgi/challenge-platform/foo") === undefined
      && runGpc("example.com", "/")?.get?.() === true);
}

// 4. no-autoplay.js + no-autoplay-gate.js stay off Cloudflare challenges and avoid ShadowRoot/attachShadow expandos
{
  const combined = readFileSync(path.join(resDir, "no-autoplay-gate.js"), "utf8") + "\n" + readFileSync(path.join(resDir, "no-autoplay.js"), "utf8");
  const runNA = async ({ hostname, pathname = "/", hint = true, hasTurnstileScript = false }) => {
    const local = makeWebStorage(hint ? { __wblock_no_autoplay_arm_v1: "1" } : {});
    const runtimeMessages = [];
    let inlineExecutions = 0;
    const attrs = new Map();
    const documentElement = {
      getAttribute: (k) => (attrs.has(k) ? attrs.get(k) : null),
      setAttribute: (k, v) => attrs.set(k, String(v)),
      removeAttribute: (k) => attrs.delete(k),
      querySelectorAll: () => [],
      appendChild(el) { if (el.textContent) { inlineExecutions += 1; vm.runInContext(el.textContent, ctx); } return el; },
    };
    const createElement = (tag) => ({ tagName: String(tag).toUpperCase(), textContent: "", setAttribute() {}, remove() {} });
    function HTMLMediaElement() {} HTMLMediaElement.prototype.play = () => Promise.resolve();
    function Document() {} Document.prototype.createElement = createElement;
    function Element() {} const origAttach = function () { return { addEventListener() {} }; }; Element.prototype.attachShadow = origAttach;
    const sandbox = {
      console, setTimeout, clearTimeout, WeakSet, WeakRef, HTMLMediaElement, Document, Element,
      Event: class { constructor(t) { this.type = t; } }, DOMException: class extends Error {},
      document: {
        documentElement, head: null, body: { localName: "body", querySelectorAll: () => [] }, title: "", visibilityState: "visible",
        addEventListener() {}, removeEventListener() {}, dispatchEvent: () => true, createElement,
        querySelector: (sel) => (hasTurnstileScript && sel.includes("challenges.cloudflare.com") ? {} : null),
        querySelectorAll: () => [],
      },
      location: { hostname, pathname }, localStorage: local.store, crypto: { getRandomValues: (a) => a }, addEventListener() {},
      browser: {
        runtime: {
          sendMessage: (m) => {
            runtimeMessages.push(m);
            if (m.action === "wblock:noAutoplay:getState") return Promise.resolve({ ok: true, enabled: true, siteAllowed: false });
            if (m.action === "wblock:getSiteDisabledState") return Promise.resolve({ ok: true, disabled: false });
            return Promise.resolve({ ok: true });
          },
        },
        storage: { local: { get: async () => ({ "wblock.noAutoplay.enabled.v1": true }) }, onChanged: { addListener() {}, removeListener() {} } },
      },
    };
    sandbox.window = sandbox;
    const ctx = vm.createContext(sandbox);
    vm.runInContext(combined, ctx);
    await settle();
    return {
      inlineExecutions, runtimeMessages, hintCleared: !local.values.has("__wblock_no_autoplay_arm_v1"),
      attachShadowUntouched: Element.prototype.attachShadow === origAttach,
      createElementUntouched: Document.prototype.createElement === createElement, Element,
    };
  };

  for (const [label, opts] of [
    ["challenges.cloudflare.com", { hostname: "challenges.cloudflare.com", pathname: "/turnstile" }],
    ["debug.challenges.cloudflare.com", { hostname: "debug.challenges.cloudflare.com", pathname: "/" }],
    ["/cdn-cgi/challenge path", { hostname: "example.com", pathname: "/cdn-cgi/challenge-platform/h/b" }],
  ]) {
    const r = await runNA(opts);
    check(`no-autoplay skips ${label} even with warm hint`,
      r.inlineExecutions === 0 && r.runtimeMessages.length === 0 && r.hintCleared && r.attachShadowUntouched && r.createElementUntouched);
  }
  const turnstileHost = await runNA({ hostname: "example.com", pathname: "/login", hint: false, hasTurnstileScript: true });
  const normal = await runNA({ hostname: "example.com", pathname: "/video", hint: true });
  const root = normal.Element.prototype.attachShadow.call({}, { mode: "closed" });
  check("no-autoplay skips Turnstile host pages and leaves no expandos on attachShadow/ShadowRoot",
    turnstileHost.inlineExecutions === 0 && turnstileHost.attachShadowUntouched
      && !Object.hasOwn(normal.Element.prototype.attachShadow, "_wblockNoAutoplayPatched")
      && !Object.hasOwn(root, "_wblockNoAutoplayObserved"));
}

// 5. early/warm-scriptlets.js skips Cloudflare challenge frames
{
  const warmSource = readFileSync(path.join(resDir, "early", "warm-scriptlets.js"), "utf8");
  const runWarm = (hostname, pathname) => {
    const sb = { location: { hostname, pathname }, localStorage: { getItem: () => JSON.stringify({ exp: Date.now() + 60_000, calls: [["set-constant", "foo", "true"]] }) } };
    sb.globalThis = sb;
    vm.runInContext(warmSource, vm.createContext(sb));
    return sb.__wbeScriptletCalls;
  };
  check("warm-scriptlets skips Cloudflare challenge frames and queues normal pages",
    runWarm("challenges.cloudflare.com", "/") === undefined
      && runWarm("debug.challenges.cloudflare.com", "/") === undefined
      && runWarm("example.com", "/cdn-cgi/challenge-platform/x") === undefined
      && Array.isArray(runWarm("example.com", "/")?.["set-constant"]));
}

// 6. Isolated content scripts bail out on debug.challenges.cloudflare.com
{
  for (const rel of ["userscript-injector.js", "zapper-content.js", "zapper-picker.js", "content.js"]) {
    const messages = [];
    const sb = {
      console: { log() {}, warn() {}, error() {}, info() {} }, setTimeout, clearTimeout,
      location: { href: "https://debug.challenges.cloudflare.com/", hostname: "debug.challenges.cloudflare.com", pathname: "/", protocol: "https:" },
      document: { readyState: "loading", title: "", documentElement: { appendChild() {}, removeChild() {} }, addEventListener() {}, removeEventListener() {}, querySelector: () => null, querySelectorAll: () => [] },
      addEventListener() {}, removeEventListener() {},
      browser: { runtime: { sendMessage: (m) => { messages.push(m); return Promise.resolve({}); }, onMessage: { addListener() {}, removeListener() {} } }, storage: { local: { get: async () => ({}) } }, i18n: { getMessage: () => "" } },
    };
    sb.window = sb.self = sb.top = sb;
    vm.runInContext(readFileSync(path.join(resDir, rel), "utf8"), vm.createContext(sb));
    check(`${rel} sends no messages on debug.challenges.cloudflare.com`, messages.length === 0);
  }
}

// 7. background.js (canonical & minified): exclusions upgrade, procedural, shut-out tab, injectGate, about:blank, getCleanURL
for (const [label, filePath] of BACKGROUND_FILES) {
  const h = makeBackgroundHarness({
    source: readFileSync(filePath, "utf8"),
    isAllowedIncognito: true,
    tabsGet: (id) => ({ id, url: "https://debug.challenges.cloudflare.com/" }),
    tabMessageHandler: async () => { throw new Error("no content script"); },
    dynamicRules: [{ id: 1700000, priority: 2, action: { type: "modifyHeaders", requestHeaders: [{ header: "Sec-GPC", operation: "set", value: "1" }] }, condition: { resourceTypes: ["main_frame"] } }],
    initialRegisteredScripts: [
      { id: "wblock-gpc", js: ["gpc.js"], matches: ["<all_urls>"], allFrames: true, runAt: "document_start", world: "MAIN" },
      { id: "wblock-no-autoplay", js: ["no-autoplay-gate.js", "no-autoplay.js"], matches: ["<all_urls>"], allFrames: true, runAt: "document_start" },
      { id: "wblock-userscripts", js: ["userscript-injector.js"], matches: ["<all_urls>"], allFrames: true, runAt: "document_start" },
      { id: "wblock-zapper", js: ["zapper-content.js"], matches: ["*://*.example.com/*"], allFrames: true, runAt: "document_start" },
    ],
    nativeHandler: (m) => {
      if (m.action === "getGlobalPrivacyControlState") return { enabled: true };
      if (m.action === "getNoAutoplayState") return { active: true };
      if (m.action === "getDynamicScriptsState") return { ok: true, userScriptsActive: true, zapperActive: true, zapperHosts: ["example.com"], zapperPaused: false, hasAnyZapperHostState: true };
      if (m.payload?.url === "https://normal.example/") return { payload: { css: [], procedural: ['{"selector":[{"type":"css","arg":"div"}]}'], scriptlets: [], engineTimestamp: 1, disabled: false, paused: false } };
      return undefined;
    },
  });
  await settle(25);

  const gpcRule = h.getInstalledRules().find((r) => r.id === 1700000);
  const allScriptsHaveExcludes = ["wblock-gpc", "wblock-no-autoplay", "wblock-userscripts", "wblock-zapper"]
    .every((id) => EXPECTED_EXCLUDES.every((p) => h.getRegistered().find((s) => s.id === id)?.excludeMatches?.includes(p)));
  check(`[${label}] GPC rule & all dynamic scripts upgrade with Cloudflare exclusions`,
    gpcRule?.condition?.excludedRequestDomains?.includes("challenges.cloudflare.com")
      && gpcRule?.condition?.excludedDomains?.includes("challenges.cloudflare.com") && allScriptsHaveExcludes);

  await h.onMessage({ type: "InitContentScript" }, { tab: { id: 8, url: "https://normal.example/" }, frameId: 0, url: "https://normal.example/" });
  await h.onMessage({ type: "InitContentScript" }, { tab: { id: 7, url: "https://debug.challenges.cloudflare.com/" }, frameId: 0, url: "https://debug.challenges.cloudflare.com/" });
  await settle(20);
  const normalProc = h.getRegistered().find((s) => s.id === "wblock-procedural-https-normal.example");
  check(`[${label}] procedural registers with Cloudflare excludes for normal origins only`,
    !!normalProc && EXPECTED_EXCLUDES.every((p) => normalProc.excludeMatches?.includes(p))
      && !h.getRegistered().some((s) => String(s.id).includes("challenges.cloudflare.com")));

  h.executed.length = 0;
  h.events.onTabUpdated.emit(7, { status: "complete" }, { id: 7, index: 0, active: true, windowId: 1, url: "https://debug.challenges.cloudflare.com/" });
  await settle(20);
  const gateReply = await h.onMessage({ action: "wblock:noAutoplay:injectGate", token: "abc" }, { tab: { id: 7, url: "https://debug.challenges.cloudflare.com/" }, frameId: 2, url: "https://challenges.cloudflare.com/turnstile" });
  const blankInit = await h.onMessage({ type: "InitContentScript" }, { tab: { id: 7, url: "https://debug.challenges.cloudflare.com/" }, frameId: 3, url: "about:blank" });
  const cleanReply = await h.onMessage({ action: "wblock:getCleanURL", url: "https://debug.challenges.cloudflare.com/?utm_source=test" }, { tab: { id: 7 }, frameId: 0, url: "https://debug.challenges.cloudflare.com/?utm_source=test" });
  check(`[${label}] background skips shut-out replacement, injectGate, about:blank, and getCleanURL on Cloudflare challenges`,
    h.executed.length === 0 && h.tabsCreated.length === 0
      && gateReply?.ok === false && blankInit?.disabled === true
      && cleanReply?.cleanUrl === "https://debug.challenges.cloudflare.com/?utm_source=test");
}

suite.finish();
