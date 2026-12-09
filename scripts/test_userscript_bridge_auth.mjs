// Behavioral checks for isolated GM authority, forged page messages,
// ordinary page-network compatibility, and bounded Tube Cleaner preferences.
// Warm caches retain page authority only, even after native reconciliation.
// Genuine native stream messages never pass through window.postMessage.
//
// Run: node scripts/test_userscript_bridge_auth.mjs [path/to/userscript-injector.js]
// Defaults to "wBlock Scripts (iOS)/Resources/userscript-injector.js".

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { webcrypto } from "node:crypto";
import { fileURLToPath } from "node:url";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const injectorPath = process.argv[2]
  ?? path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "userscript-injector.js");
const source = readFileSync(injectorPath, "utf8");
const cacheRevision = (source.match(/WBLOCK_BUNDLED_USERSCRIPT_CACHE_REVISION = ['\"]([^'\"]+)/) || [])[1] || "";

let failures = 0;
const check = (name, cond) => {
  console.log(`${cond ? "PASS" : "FAIL"}: ${name}`);
  if (!cond) failures += 1;
};
const tick = () => new Promise((r) => setTimeout(r, 20));

// The userscript we inject. It exercises GM_xmlhttpRequest (with a portName) and
// opens a runtime port, recording what it observes.
const USER_SCRIPT_CONTENT = `
  GM_xmlhttpRequest({ url: 'https://api.test/data', method: 'GET', portName: 'streamport' });
  immersiveTranslateBrowserAPI = {};
  const port = immersiveTranslateBrowserAPI.runtime.connect('streamport');
  window.__portName = port.name;
  window.__portMessages = [];
  port.onMessage.addListener(function (m) { window.__portMessages.push(m); });
`;

const fakeScript = {
  id: "test-script-1",
  name: "Bridge Auth Test Script",
  content: USER_SCRIPT_CONTENT,
  sourceURL: "https://scripts.test/bridge-auth.user.js",
  isLocal: false,
  matches: ["https://example.com/*"],
  grant: [],
  injectInto: "page",
  runAt: "document-start",
  isEnabled: true,
  payloadRevision: 0,
  cacheCategory: "bundled",
  cacheRevision,
};

// ---------------------------------------------------------------------------
// Phase 1: load the injector as a content script and let it inject fakeScript.
// ---------------------------------------------------------------------------

const windowMessageListeners = [];   // engine-level window 'message' listeners
const appendedScripts = [];          // wrapper sources appended to the DOM
const sentMessages = [];             // browser.runtime.sendMessage calls

function makeElement(tag) {
  return {
    tagName: String(tag).toUpperCase(),
    textContent: "",
    attributes: {},
    nonce: "",
    parentNode: null,
    children: [],
    style: {},
    setAttribute(k, v) { this.attributes[k] = v; },
    getAttribute(k) { return k in this.attributes ? this.attributes[k] : null; },
    removeAttribute(k) { delete this.attributes[k]; },
    appendChild(c) { this.children.push(c); c.parentNode = this; return c; },
    remove() { this.parentNode = null; },
    addEventListener() {},
    removeEventListener() {},
  };
}

function buildContentScriptSandbox(
  initialSessionValue = null,
  userScripts = [fakeScript],
  href = "https://example.com/page",
  cachedUserScripts = [],
  documentStartCacheAllowed = true,
  nativeHandler = null,
) {
  const head = makeElement("head");
  head.appendChild = (c) => {
    head.children.push(c);
    c.parentNode = head;
    const inlineProbe = c.textContent.match(/^document\.documentElement\.setAttribute\('([^']+)', '1'\)$/);
    if (inlineProbe) {
      docEl.setAttribute(inlineProbe[1], "1");
    } else if (c.textContent && c.tagName !== "STYLE") {
      appendedScripts.push(c.textContent);
    }
    return c;
  };
  const docEl = makeElement("html");
  docEl.appendChild = head.appendChild;

  const sandbox = {};
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  sandbox.queueMicrotask = queueMicrotask;
  sandbox.top = sandbox;
  sandbox.self = sandbox;
  const pageURL = new URL(href);
  sandbox.location = { href, hostname: pageURL.hostname, protocol: pageURL.protocol, pathname: pageURL.pathname };
  const windowEvents = new Map();
  sandbox.addEventListener = (type, fn) => {
    if (type === "message") windowMessageListeners.push(fn);
    if (!windowEvents.has(type)) windowEvents.set(type, new Set());
    windowEvents.get(type).add(fn);
  };
  sandbox.__dispatchWindowEvent = (type, event = {}) => {
    for (const fn of [...(windowEvents.get(type) || [])]) fn(event);
  };
  sandbox.removeEventListener = () => {};
  sandbox.postMessage = () => {};
  sandbox.console = { log() {}, warn() {}, error() {}, info() {}, debug() {}, trace() {} };
  sandbox.setTimeout = setTimeout;
  sandbox.clearTimeout = clearTimeout;
  sandbox.atob = (b64) => Buffer.from(b64, "base64").toString("binary");
  sandbox.crypto = webcrypto;
  sandbox.URL = URL;
  sandbox.Blob = class Blob { constructor(p, o) { this.parts = p; this.type = (o && o.type) || ""; } };
  sandbox.TextDecoder = TextDecoder;
  sandbox.TextEncoder = TextEncoder;
  sandbox.__fetches = [];
  sandbox.__sentMessages = [];
  sandbox.fetch = async (url) => {
    sandbox.__fetches.push(String(url));
    return { ok: true, status: 200, text: async () => "{}" };
  };
  const sessionValues = new Map();
  if (initialSessionValue !== null) {
    sessionValues.set("__wblock_warm_start_v1", initialSessionValue);
  }
  const sessionStorageWrites = [];
  sandbox.sessionStorage = {
    getItem: (key) => sessionValues.get(key) ?? null,
    setItem: (key, value) => {
      sessionStorageWrites.push([key, String(value)]);
      sessionValues.set(key, String(value));
    },
    removeItem: (key) => sessionValues.delete(key),
  };
  sandbox.__sessionValues = sessionValues;
  sandbox.__sessionStorageWrites = sessionStorageWrites;
  // The warm-start cache now lives in localStorage (sessionStorage is only a
  // legacy read fallback), so the sandbox mocks both stores separately.
  const localValues = new Map();
  const localStorageWrites = [];
  sandbox.localStorage = {
    getItem: (key) => localValues.get(key) ?? null,
    setItem: (key, value) => {
      localStorageWrites.push([key, String(value)]);
      localValues.set(key, String(value));
    },
    removeItem: (key) => localValues.delete(key),
  };
  sandbox.__localValues = localValues;
  sandbox.__localStorageWrites = localStorageWrites;
  sandbox.document = {
    readyState: "complete",
    documentElement: docEl,
    head,
    body: makeElement("body"),
    createElement: makeElement,
    currentScript: null,
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener: () => {},
    removeEventListener: () => {},
  };
  sandbox.__runtimeListeners = new Set();
  sandbox.__onMessage = async (message) => {
    let response;
    for (const listener of sandbox.__runtimeListeners) response = (await listener(message)) ?? response;
    return response;
  };
  sandbox.browser = {
    runtime: {
      sendMessage: async (msg) => {
        sentMessages.push(msg);
        sandbox.__sentMessages.push(msg);
        if (msg.action === "validateUserScriptExecutions") {
          return { results: await Promise.all(msg.scripts.map(request => nativeHandler
            ? nativeHandler({ ...request, action: msg.action }, sandbox) : { ok: true })) };
        }
        if (nativeHandler) return nativeHandler(msg, sandbox);
        if (msg.action === "getUserScripts") return {
          userScripts: JSON.parse(JSON.stringify(userScripts)),
          documentStartCacheAllowed,
          cacheRevision
        };
        if (msg.action === "getCachedDocumentStartUserScripts") return {
          userScripts: JSON.parse(JSON.stringify(cachedUserScripts)),
          cacheRevision,
          documentStartCacheAllowed
        };
        if (msg.action === "gmXmlhttpRequest") {
          return { status: 200, responseText: "OK", responseHeaders: "", finalUrl: msg.url };
        }
        return { ok: true };
      },
      onMessage: {
        addListener: (fn) => sandbox.__runtimeListeners.add(fn),
        removeListener: (fn) => sandbox.__runtimeListeners.delete(fn),
      },
      connect: () => ({ onMessage: { addListener() {} }, onDisconnect: { addListener() {} }, postMessage() {}, disconnect() {} }),
    },
  };
  return sandbox;
}

const initialSentMessages = sentMessages.length;
const contentSandbox = buildContentScriptSandbox();
vm.createContext(contentSandbox);
vm.runInContext(source, contentSandbox, { filename: "userscript-injector.js" });
let repeatedEvaluationSucceeded = true;
try {
  vm.runInContext(source, contentSandbox, { filename: "userscript-injector-repeat.js" });
} catch {
  repeatedEvaluationSucceeded = false;
}
check("injector can be evaluated repeatedly in one isolated world", repeatedEvaluationSucceeded);

// Fresh frame tokens must not change executable page source and defeat WebKit's code cache.
{
  const wrappers = [];
  for (const menuBridgeId of ['first-frame', 'second-frame']) {
    const sandbox = buildContentScriptSandbox(null, [{...fakeScript, menuBridgeId}]);
    vm.createContext(sandbox);
    vm.runInContext(source, sandbox);
    await tick();
    wrappers.push(sandbox.document.head.children.find(el => el.attributes['data-userscript'] === fakeScript.name));
  }
  check('identical page scripts reuse executable source across frame tokens', wrappers[0].textContent === wrappers[1].textContent);
  check('page menu bridges retain their distinct frame identity', wrappers[0].getAttribute('data-wblock-menu-bridge') === 'first-frame' && wrappers[1].getAttribute('data-wblock-menu-bridge') === 'second-frame');
}

const rydScript = {
  ...fakeScript,
  id: "ryd-test",
  name: "Return YouTube Dislike",
  sourceURL: "https://raw.githubusercontent.com/Anarios/return-youtube-dislike/main/Extensions/UserScript/Return%20Youtube%20Dislike.user.js",
};
const rydSandbox = buildContentScriptSandbox(null, [rydScript], "https://www.youtube.com/watch?v=Z8CtXdQExek");
vm.createContext(rydSandbox);
vm.runInContext(source, rydSandbox, { filename: "userscript-injector-ryd-prefetch.js" });
await tick();
await tick();
check(
  "enabled Return YouTube Dislike primes the votes response cache",
  rydSandbox.__fetches.includes("https://returnyoutubedislikeapi.com/votes?videoId=Z8CtXdQExek"),
);

// Chunked resources must carry the same page/revision authority as content.
{
  const chunkRequests = [];
  const chunkedScript = {
    ...fakeScript,
    id: "chunked-script",
    content: "",
    resourceNames: ["payload"],
    payloadRevision: 42,
  };
  const chunkSandbox = buildContentScriptSandbox(
    null,
    [chunkedScript],
    "https://example.com/page",
    [],
    true,
    async (message) => {
      if (message.action === "getUserScripts") return { userScripts: [chunkedScript] };
      if (message.action === "getUserScriptContentChunk" || message.action === "getUserScriptResourceChunk") {
        chunkRequests.push({ ...message });
        const text = message.action === "getUserScriptContentChunk" ? USER_SCRIPT_CONTENT : "resource-body";
        return {
          chunk: Buffer.from(text).toString("base64"),
          totalChunks: 1,
          payloadRevision: 42,
        };
      }
      if (message.action === "validateUserScriptExecutions") return { ok: true };
      if (message.action === "gmXmlhttpRequest") return { status: 200, responseText: "OK", responseHeaders: "", finalUrl: message.url };
      return { ok: true };
    },
  );
  vm.createContext(chunkSandbox);
  vm.runInContext(source, chunkSandbox, { filename: "userscript-injector-resource-chunks.js" });
  await tick();
  await tick();
  const contentChunk = chunkRequests.find((message) => message.action === "getUserScriptContentChunk");
  const resourceChunk = chunkRequests.find((message) => message.action === "getUserScriptResourceChunk");
  check("content chunk carries page URL and payload revision",
    contentChunk?.url === "https://example.com/page" && contentChunk?.payloadRevision === 42);
  check("resource chunk carries the same page URL and payload revision",
    resourceChunk?.url === "https://example.com/page" && resourceChunk?.payloadRevision === 42);
}

// Dispatch a message event from *inside* the content-script realm so that
// event.source is the same `window` object the listeners compare against
// (Node's vm wraps cross-realm objects, which would otherwise break the
// event.source === window guard that works fine in a real browser).
contentSandbox.__listeners = windowMessageListeners;
vm.runInContext(
  `globalThis.__fire = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`,
  contentSandbox,
);

// Let the async getUserScripts -> inject pipeline settle.
await tick();
await tick();

check("injector appended a userscript wrapper", appendedScripts.length >= 1);
const wrapperSource = appendedScripts[0] || "";

const xhrBridgeId = (wrapperSource.match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
const portBridgeId = (wrapperSource.match(/const portBridgeId = '([^']*)';/) || [])[1] || "";
check("page wrapper carries no XHR authority", xhrBridgeId.length === 0);
check("page wrapper carries no runtime-port authority", portBridgeId.length === 0);

const initialRequests = contentSandbox.__sentMessages.filter((m) => m && m.action === "getUserScripts");
check("initialization makes one authoritative getUserScripts request", initialRequests.length === 1);
check("initialization makes zero cached requests", !contentSandbox.__sentMessages.some((m) => m && m.action === "getCachedDocumentStartUserScripts"));
check(
  "cold initialization writes only the bounded warm-start cache",
  [...contentSandbox.__sessionStorageWrites, ...contentSandbox.__localStorageWrites]
    .every(([key]) => key === "__wblock_warm_start_v1")
);

// ---------------------------------------------------------------------------
// Phase 2: the engine-level XHR bridge must gate on the issued token.
// ---------------------------------------------------------------------------

const gmXhrCalls = () => sentMessages.filter((m) => m && m.action === "gmXmlhttpRequest");

const staleSessionWrapperIndex = appendedScripts.length;
const staleSessionSandbox = buildContentScriptSandbox(
  JSON.stringify({ savedAt: Date.now(), cacheRevision: "old-revision", scripts: [fakeScript] }),
  [],
  "https://example.com/page",
  [],
);
vm.createContext(staleSessionSandbox);
vm.runInContext(source, staleSessionSandbox, { filename: "userscript-injector-stale-session.js" });
await tick();
await tick();
check("injector does not restore stale page sessionStorage directly", appendedScripts.length === staleSessionWrapperIndex);

const freshIOSWrapperIndex = appendedScripts.length;
const freshIOSSandbox = buildContentScriptSandbox(
  null,
  [fakeScript],
  "https://example.com/page",
  [fakeScript],
  false,
);
vm.createContext(freshIOSSandbox);
vm.runInContext(source, freshIOSSandbox, { filename: "userscript-injector-ios-fresh.js" });
await tick();
await tick();
const freshIOSWrapper = appendedScripts[freshIOSWrapperIndex] || "";
check(
  "cache-disabled native response still runs and seeds only quarantined state",
  freshIOSWrapper.includes("const xhrBridgeId = '")
    && freshIOSSandbox.__localStorageWrites.some(([key]) => key === "__wblock_warm_start_v1")
);
check(
  "fresh native scripts still request execution validation",
  freshIOSSandbox.__sentMessages.some(message => message.action === "validateUserScriptExecutions")
);

// A Vencord-sized page-world payload must be seeded even when iOS reports that
// trusted document-start caching is unavailable. On the next navigation it may
// execute after native permission validation, without extension privileges.
const largeWarmScript = {
  ...fakeScript,
  id: "vencord-like",
  name: "Vencord",
  namespace: "https://github.com/Vendicated/Vencord",
  content: "window.__warmPageExecuted = true;\n" + USER_SCRIPT_CONTENT + "\n/*" + "x".repeat(700 * 1024) + "*/",
  sourceURL: "https://raw.githubusercontent.com/Vencord/builds/main/Vencord.user.js",
  matches: ["*://*.discord.com/*"],
  grant: ["GM_xmlhttpRequest", "unsafeWindow"],
};
const seedSandbox = buildContentScriptSandbox(
  null, [largeWarmScript], "https://discord.com/app", [], false,
);
vm.createContext(seedSandbox);
vm.runInContext(source, seedSandbox, { filename: "userscript-injector-warm-seed.js" });
await tick();
await tick();
const seededCache = seedSandbox.__localValues.get("__wblock_warm_start_v1") || "";
const seededPayload = seededCache ? JSON.parse(seededCache) : null;
check(
  "iOS authoritative response seeds the quarantined Vencord warm start",
  seededPayload?.scripts?.length === 1 && seededPayload.scripts[0].id === largeWarmScript.id,
);
check(
  "warm-start cache is bounded by its complete serialized size",
  new TextEncoder().encode(seededCache).length <= 2 * 1024 * 1024,
);
check(
  "warm-start cache persists no storage snapshot or bridge credentials",
  seededPayload?.scripts?.every(script =>
    !("storageSnapshot" in script)
      && !("storageBridgeId" in script)
      && !("menuBridgeId" in script)
      && !("xhrBridgeId" in script)
      && !("portBridgeId" in script)
  ),
);
const reloadSandbox = buildContentScriptSandbox(
  null, [largeWarmScript], "https://discord.com/app", [], false,
);
reloadSandbox.__localValues.set("__wblock_warm_start_v1", seededCache);
vm.createContext(reloadSandbox);
vm.runInContext(source, reloadSandbox, { filename: "userscript-injector-warm-reload.js" });
await tick();
await tick();
check(
  "an unchanged warm-start cache is not rewritten on the next load",
  reloadSandbox.__sentMessages.some(msg => msg.action === "getUserScripts")
    && reloadSandbox.__localStorageWrites.length === 0
    && reloadSandbox.__localValues.get("__wblock_warm_start_v1") === seededCache,
);

let resolveWarmValidation;
const warmValidation = new Promise(resolve => { resolveWarmValidation = resolve; });
let resolveWarmReply;
const warmReply = new Promise((resolve) => { resolveWarmReply = resolve; });
const warmWrapperIndex = appendedScripts.length;
const warmSandbox = buildContentScriptSandbox(
  seededCache, [], "https://discord.com/app", [], false,
  (msg) => msg.action === "validateUserScriptExecutions" ? warmValidation
    : msg.action === "getUserScripts" ? warmReply : { ok: true },
);
vm.createContext(warmSandbox);
vm.runInContext(source, warmSandbox, { filename: "userscript-injector-warm-start.js" });
await tick();
await tick();
check("cached page script waits for current native site permission", appendedScripts.length === warmWrapperIndex);
check("cached page script requests validation before the full payload", warmSandbox.__sentMessages[0]?.action === "validateUserScriptExecutions");
resolveWarmValidation({ ok: true });
await tick(); await tick();
const warmWrapper = appendedScripts[warmWrapperIndex] || "";
check("official Discord wildcard warm-starts on the root discord.com host", warmWrapper.length > 700 * 1024);
let warmPageExecutionSucceeded = true;
try {
  vm.runInContext(warmWrapper, warmSandbox, { filename: "userscript-injector-warm-page.js" });
} catch {
  warmPageExecutionSucceeded = false;
}
check("cached page-world script executes after permission, before the full payload arrives", warmPageExecutionSucceeded && warmSandbox.__warmPageExecuted === true);
check("large warm-start payload executes only once", appendedScripts.slice(warmWrapperIndex).length === 1);

// Dark Reader is the sole content-world warm path. Its descriptor carries the
// native-generated digest, so the page-controlled cache cannot authorize altered
// content before native validation.
const darkReaderSourceURL = "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/dark-reader/dist/dark-reader.user.js";
const darkReaderContent = "globalThis.__darkReaderContentExecuted = true;";
const darkReaderDigestBytes = await webcrypto.subtle.digest("SHA-256", new TextEncoder().encode(darkReaderContent));
const darkReaderDigest = Buffer.from(darkReaderDigestBytes).toString("hex");
const darkReaderScript = {
  ...fakeScript,
  id: "dark-reader-content",
  name: "Dark Reader",
  content: darkReaderContent,
  sourceURL: darkReaderSourceURL,
  injectInto: "content",
  grant: ["GM_xmlhttpRequest"],
  contentDigest: darkReaderDigest,
};
const malformedContentCache = JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [{ ...darkReaderScript, contentDigest: "" }] });
const malformedContentSandbox = buildContentScriptSandbox(
  malformedContentCache, [], "https://example.com/page", [], false,
  (msg) => msg.action === "getUserScripts" ? new Promise(() => {}) : { ok: true },
);
vm.createContext(malformedContentSandbox);
vm.runInContext(source, malformedContentSandbox, { filename: "userscript-injector-dark-reader-malformed.js" });
await tick();
check("malformed Dark Reader content cache is rejected", !malformedContentSandbox.__sentMessages.some((m) => m.action === "validateUserScriptExecutions"));

const tamperedContentSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [{
    ...darkReaderScript,
    content: "globalThis.__darkReaderTamperedExecuted = true;",
  }] }),
  [], "https://example.com/page", [], false,
  (msg) => msg.action === "getUserScripts" ? new Promise(() => {}) : { ok: true },
);
vm.createContext(tamperedContentSandbox);
vm.runInContext(source, tamperedContentSandbox, { filename: "userscript-injector-dark-reader-tampered.js" });
await tick();
await tick();
check("altered cached bytes fail before native validation", !tamperedContentSandbox.__sentMessages.some((m) => m.action === "validateUserScriptExecutions"));
check("altered cached bytes never execute in the content world", tamperedContentSandbox.__darkReaderTamperedExecuted !== true);

let resolveDarkReaderValidation;
const darkReaderValidation = new Promise((resolve) => { resolveDarkReaderValidation = resolve; });
const darkReaderSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [darkReaderScript] }),
  [], "https://example.com/page", [], false,
  (msg) => {
    if (msg.action === "validateUserScriptExecutions") return darkReaderValidation;
    if (msg.action === "getUserScripts") return new Promise(() => {});
    return { ok: true };
  },
);
darkReaderSandbox.matchMedia = () => ({ matches: true });
vm.createContext(darkReaderSandbox);
vm.runInContext(source, darkReaderSandbox, { filename: "userscript-injector-dark-reader-content.js" });
await tick();
const darkReaderGuard = darkReaderSandbox.document.head.children.find((c) => c.textContent.includes("#181a1b"));
check("dark root is painted while Dark Reader awaits validation", !!darkReaderGuard?.parentNode);
const darkReaderActions = darkReaderSandbox.__sentMessages.map((m) => m.action);
check("exact Dark Reader content candidate validates before getUserScripts", darkReaderActions[0] === "validateUserScriptExecutions" && darkReaderActions[1] === "getUserScripts");
check("Dark Reader validation includes the digest of its exact cached bytes", darkReaderSandbox.__sentMessages[0]?.scripts?.[0]?.contentDigest === darkReaderDigest);
check("content warm start does not execute before validation", darkReaderSandbox.__darkReaderContentExecuted !== true);
resolveDarkReaderValidation({ ok: true });
for (let i = 0; i < 10; i++) await tick();
check("content warm start executes after validation succeeds", darkReaderSandbox.__darkReaderContentExecuted === true);
check("dark root guard is gone once Dark Reader runs", darkReaderGuard?.parentNode === null);
check("content warm start has no released XHR privilege before reconciliation", !darkReaderSandbox.__sentMessages.some((m) => m.action === "gmXmlhttpRequest"));

let resolveRejectedValidation;
const rejectedValidation = new Promise((resolve) => { resolveRejectedValidation = resolve; });
const rejectedDarkReaderSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [darkReaderScript] }),
  [], "https://example.com/page", [], false,
  (msg) => msg.action === "validateUserScriptExecutions" ? rejectedValidation
    : msg.action === "getUserScripts" ? { userScripts: [] } : new Promise(() => {}),
);
rejectedDarkReaderSandbox.matchMedia = () => ({ matches: true });
vm.createContext(rejectedDarkReaderSandbox);
vm.runInContext(source, rejectedDarkReaderSandbox, { filename: "userscript-injector-dark-reader-rejected.js" });
await tick();
resolveRejectedValidation({ ok: false, error: "userscript-integrity-mismatch" });
await tick();
await tick();
check("digest rejection prevents content warm execution", rejectedDarkReaderSandbox.__darkReaderContentExecuted !== true);
check("dark root guard is gone once the reply has no Dark Reader", !rejectedDarkReaderSandbox.document.head.children.some((c) => c.textContent.includes("#181a1b") && c.parentNode));

let resolveStaleValidation;
const staleValidation = new Promise((resolve) => { resolveStaleValidation = resolve; });
const staleValidatedSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [darkReaderScript] }),
  [], "https://example.com/page", [], false,
  (msg) => msg.action === "validateUserScriptExecutions" ? staleValidation : new Promise(() => {}),
);
vm.createContext(staleValidatedSandbox);
vm.runInContext(source, staleValidatedSandbox, { filename: "userscript-injector-dark-reader-stale-validation.js" });
await tick();
await staleValidatedSandbox.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
resolveStaleValidation({ ok: true });
await tick();
await tick();
check("invalidation prevents an older successful validation from executing", staleValidatedSandbox.__darkReaderContentExecuted !== true);
const warmToken = (warmWrapper.match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
const warmPortMatch = warmWrapper.match(/const portBridgeId = '([^']*)';/);
check("quarantined warm start receives no runtime-port token", !!warmPortMatch && warmPortMatch[1] === "");
warmSandbox.__listeners = windowMessageListeners;
vm.runInContext(`globalThis.__fire = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`, warmSandbox);
vm.runInContext(`__fire({ type: 'wblock-gm-xhr-request', id: 'warm', bridgeId: ${JSON.stringify(warmToken)}, url: 'https://queued.example/' });`, warmSandbox);
await tick();
check(
  "provisional warm-start XHR waits for native verification",
  !warmSandbox.__sentMessages.some(message => message.action === "gmXmlhttpRequest"),
);
resolveWarmReply({ userScripts: [largeWarmScript], documentStartCacheAllowed: false });
await tick();
await tick();
await tick();
check("exact authority preserves the single warm-start execution", appendedScripts.slice(warmWrapperIndex).length === 1);
check(
  "native reconciliation never promotes a page request to GM authority",
  warmSandbox.__sentMessages.filter(message => message.action === "gmXmlhttpRequest" && message.url === "https://queued.example/").length === 0,
);

let resolveSubdomainReply;
const subdomainReply = new Promise((resolve) => { resolveSubdomainReply = resolve; });
const subdomainWrapperIndex = appendedScripts.length;
const subdomainSandbox = buildContentScriptSandbox(
  seededCache, [], "https://canary.discord.com/channels/1/2", [], false,
  (msg) => msg.action === "getUserScripts" ? subdomainReply : { ok: true },
);
vm.createContext(subdomainSandbox);
vm.runInContext(source, subdomainSandbox, { filename: "userscript-injector-warm-subdomain.js" });
await tick();
await tick();
check(
  "official Discord wildcard warm-starts on Discord subdomains",
  (appendedScripts[subdomainWrapperIndex] || "").length > 700 * 1024,
);
resolveSubdomainReply({ userScripts: [], documentStartCacheAllowed: false });
await tick();

const tamperedScript = {
  ...largeWarmScript,
  resourceContents: { unexpected: "page-controlled descriptor field" },
};
let resolveTamperedReply;
const tamperedReply = new Promise((resolve) => { resolveTamperedReply = resolve; });
const tamperedWrapperIndex = appendedScripts.length;
const tamperedSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [tamperedScript] }),
  [], "https://discord.com/app", [], false,
  (msg) => msg.action === "getUserScripts" ? tamperedReply : { ok: true },
);
vm.createContext(tamperedSandbox);
vm.runInContext(source, tamperedSandbox, { filename: "userscript-injector-warm-tampered.js" });
await tick();
await tick();
const tamperedWrapper = appendedScripts[tamperedWrapperIndex] || "";
const tamperedToken = (tamperedWrapper.match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
tamperedSandbox.__listeners = windowMessageListeners;
vm.runInContext(`globalThis.__fire = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`, tamperedSandbox);
vm.runInContext(`__fire({ type: 'wblock-gm-xhr-request', id: 'tampered', bridgeId: ${JSON.stringify(tamperedToken)}, url: 'https://tampered.example/' });`, tamperedSandbox);
resolveTamperedReply({ userScripts: [largeWarmScript], documentStartCacheAllowed: false });
await tick();
await tick();
check(
  "tampered warm-start descriptor never receives XHR authority",
  !tamperedSandbox.__sentMessages.some(message => message.action === "gmXmlhttpRequest" && message.url === "https://tampered.example/"),
);

for (const [label, cache] of [
  ["expired", { version: 1, savedAt: Date.now() - 31 * 60 * 1000, scripts: [largeWarmScript] }],
  ["oversized", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, content: "x".repeat(2 * 1024 * 1024 + 1) }] }],
  ["disabled host", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, disabledHosts: ["discord.com"] }] }],
  ["empty selected sites", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, allowedHosts: [] }] }],
  ["unselected site", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, allowedHosts: ["other.example"] }] }],
  ["lookalike site", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, allowedHosts: ["cord.com"] }] }],
  ["resource privileged", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, resourceNames: ["payload"] }] }],
  ["storage snapshot", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, storageSnapshot: { secret: "page-controlled" } }] }],
  ["forged bridge", { version: 1, savedAt: Date.now(), scripts: [{ ...largeWarmScript, portBridgeId: "page-controlled" }] }],
]) {
  const wrapperIndex = appendedScripts.length;
  const sandbox = buildContentScriptSandbox(JSON.stringify(cache), [], "https://discord.com/app", [], false);
  vm.createContext(sandbox);
  vm.runInContext(source, sandbox, { filename: `userscript-injector-warm-${label.replaceAll(" ", "-")}.js` });
  await tick();
  await tick();
  check(`${label} warm-start cache is rejected`, appendedScripts.length === wrapperIndex);
}

for (const cached of [largeWarmScript, { ...largeWarmScript, allowedHosts: ["discord.com"] }]) {
  const before = appendedScripts.length;
  const sandbox = buildContentScriptSandbox(
    JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [cached] }),
    [], "https://discord.com/app", [], false,
    msg => msg.action === "validateUserScriptExecutions" ? { ok: false, error: "userscript-state-changed" } : new Promise(() => {}),
  );
  vm.createContext(sandbox); vm.runInContext(source, sandbox);
  await tick(); await tick();
  check("new native restriction blocks even a stale unrestricted or previously allowed cache", appendedScripts.length === before);
}

// (a) An arbitrary page script posting without a valid token is ignored.
const beforeBad = gmXhrCalls().length;
vm.runInContext(
  `__fire({ type: 'wblock-gm-xhr-request', id: 'spoof-1', bridgeId: 'gmxhr-not-a-real-token', url: 'https://evil.example/', method: 'GET' });`,
  contentSandbox,
);
await tick();
check("XHR bridge rejects a request with an unknown token", gmXhrCalls().length === beforeBad);

// (b) A request missing the token field entirely is ignored.
const beforeMissing = gmXhrCalls().length;
vm.runInContext(
  `__fire({ type: 'wblock-gm-xhr-request', id: 'spoof-2', url: 'https://evil.example/', method: 'GET' });`,
  contentSandbox,
);
await tick();
check("XHR bridge rejects a request with no token", gmXhrCalls().length === beforeMissing);

// (c) A request carrying the issued token is proxied.
vm.runInContext(
  `__fire({ type: 'wblock-gm-xhr-request', id: 'legit-1', scriptId: 'forged-script', connect: ['*'], bridgeId: ${JSON.stringify(xhrBridgeId)}, url: 'https://ok.example/', method: 'GET' });`,
  contentSandbox,
);
await tick();
check("XHR bridge rejects page requests even with observed wrapper fields", !gmXhrCalls().some((m) => m.url === "https://ok.example/"));
check("page data cannot select a privileged script identity", !gmXhrCalls().some(m => m.url === "https://ok.example/"));

// (d) Native responses are authoritative; page sessionStorage is ignored.
const authoritativeWrapperIndex = appendedScripts.length;
const authoritativeSandbox = buildContentScriptSandbox(null, [fakeScript], "https://example.com/page", []);
vm.createContext(authoritativeSandbox);
vm.runInContext(source, authoritativeSandbox, { filename: "userscript-injector-authoritative-dedup.js" });
authoritativeSandbox.__listeners = windowMessageListeners;
vm.runInContext(
  `globalThis.__fire = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`,
  authoritativeSandbox,
);
await tick();
await tick();
await tick();
await tick();
const authoritativeWrapper = appendedScripts[authoritativeWrapperIndex] || "";
const authoritativeXhrBridgeId = (authoritativeWrapper.match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
check(
  "authoritative descriptor injects a single userscript wrapper",
  authoritativeWrapper.length > 0
    && authoritativeXhrBridgeId.length === 0
    && appendedScripts.length === authoritativeWrapperIndex + 1
);

const authoritativeWrapperCountBeforeInvalidation = appendedScripts.length;
await authoritativeSandbox.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
await tick();
await tick();
check(
  "invalidation does not hot-run a second copy of an already executed script",
  appendedScripts.length === authoritativeWrapperCountBeforeInvalidation,
);

// (e) A native invalidation creates a new request generation. An old
// authoritative reply must not execute; the post-invalidation reply may run.
const deferred = () => {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  return { promise, resolve };
};
// A native reply, chunk, or validation may settle after pagehide. None may
// execute code or reattach runtime listeners; BFCache restoration must retry.
for (const stage of ['metadata', 'payload', 'validation']) {
  for (const [persisted, restoreBeforeCompletion] of [[false, false], [true, false], [true, true]]) {
    const held = deferred();
    let intercepted = false;
    const content = 'window.__lateInjectionRuns = (window.__lateInjectionRuns || 0) + 1;';
    const script = { ...fakeScript, injectInto: 'content', content: stage === 'payload' ? '' : content };
    const chunk = { chunk: Buffer.from(content).toString('base64'), totalChunks: 1, payloadRevision: 0 };
    const reply = { userScripts: [script] };
    const sandbox = buildContentScriptSandbox(null, [], 'https://example.com/page', [], true, (message) => {
      const response = message.action === 'getUserScripts' ? reply
        : message.action === 'getUserScriptContentChunk' ? chunk : { ok: true };
      const target = { metadata: 'getUserScripts', payload: 'getUserScriptContentChunk', validation: 'validateUserScriptExecutions' }[stage];
      if (!intercepted && message.action === target) {
        intercepted = true;
        return held.promise;
      }
      return response;
    });
    vm.createContext(sandbox);
    vm.runInContext(source, sandbox);
    await tick(); await tick();
    check(`${stage}: request reaches the delayed stage`, intercepted);
    sandbox.__dispatchWindowEvent('pagehide', { persisted });
    if (restoreBeforeCompletion) {
      sandbox.__dispatchWindowEvent('pageshow', { persisted: true });
      await tick(); await tick();
      check(`${stage}: restoration does not wait on abandoned work`, sandbox.__lateInjectionRuns === 1);
    }
    held.resolve(stage === 'metadata' ? reply : stage === 'payload' ? chunk : { ok: true });
    await tick(); await tick();
    check(`${stage}: late completion after pagehide (${persisted}, restored=${restoreBeforeCompletion}) adds no execution or listeners`,
      restoreBeforeCompletion ? sandbox.__lateInjectionRuns === 1 && sandbox.__runtimeListeners.size === 2
        : !sandbox.__lateInjectionRuns && sandbox.__runtimeListeners.size === 0);
    if (persisted) {
      if (!restoreBeforeCompletion) sandbox.__dispatchWindowEvent('pageshow', { persisted: true });
      await tick(); await tick();
      check(`${stage}: BFCache restoration runs the unfinished script once`, sandbox.__lateInjectionRuns === 1);
      sandbox.__dispatchWindowEvent('pagehide', { persisted: true });
      check(`${stage}: restored listeners detach again`, sandbox.__runtimeListeners.size === 0);
      sandbox.__dispatchWindowEvent('pageshow', { persisted: true });
      await tick(); await tick();
      check(`${stage}: another restoration never duplicates execution or listeners`,
        sandbox.__lateInjectionRuns === 1 && sandbox.__runtimeListeners.size === 2);
      sandbox.__dispatchWindowEvent('pagehide', { persisted: false });
    }
  }
}
const oldFreshReply = deferred();
const authoritativeReply = deferred();
let freshRequestCount = 0;
const raceWrapperIndex = appendedScripts.length;
const raceSandbox = buildContentScriptSandbox(null, [], "https://example.com/page", [], true, (msg) => {
  if (msg.action === "getUserScripts") {
    freshRequestCount += 1;
    return freshRequestCount === 1 ? oldFreshReply.promise : authoritativeReply.promise;
  }
  return { ok: true };
});
vm.createContext(raceSandbox);
vm.runInContext(source, raceSandbox, { filename: "userscript-injector-generation-race.js" });
await tick();
check("invalidation race starts one authoritative request", freshRequestCount === 1);
await raceSandbox.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
check("explicit invalidation requests a new generation", freshRequestCount === 2);
oldFreshReply.resolve({ userScripts: [{ ...fakeScript, content: "window.__staleAfterClear = true;" }] });
await tick();
authoritativeReply.resolve({ userScripts: [{ ...fakeScript, content: "window.__authoritativeAfterClear = true;" }] });
await tick();
await tick();
const raceWrappers = appendedScripts.slice(raceWrapperIndex);
check("stale authoritative reply never executes after invalidation", !raceWrappers.some(wrapper => wrapper.includes("window.__staleAfterClear")));
check("post-invalidation authoritative reply executes once", raceWrappers.filter(wrapper => wrapper.includes("window.__authoritativeAfterClear")).length === 1);

// ---------------------------------------------------------------------------
// Phase 3: evaluate the wrapper as the page would, and check GM_xmlhttpRequest
// tags its request with the token + namespaced port, and that ports only accept
// messages on the namespaced channel.
// ---------------------------------------------------------------------------

const pagePosted = [];
const pageMessageListeners = [];
function buildPageSandbox() {
  const s = {};
  s.window = s;
  s.globalThis = s;
  s.top = s;
  s.self = s;
  s.location = { href: "https://example.com/page", hostname: "example.com", protocol: "https:", pathname: "/page" };
  s.addEventListener = (type, fn) => { if (type === "message") pageMessageListeners.push(fn); };
  s.removeEventListener = () => {};
  s.postMessage = (msg) => { pagePosted.push(msg); };
  s.console = { log() {}, warn() {}, error() {}, info() {}, debug() {}, trace() {} };
  s.setTimeout = setTimeout;
  s.clearTimeout = clearTimeout;
  s.atob = (b64) => Buffer.from(b64, "base64").toString("binary");
  s.crypto = webcrypto;
  s.URL = URL;
  s.Blob = class Blob { constructor(p, o) { this.parts = p; this.type = (o && o.type) || ""; } };
  s.TextDecoder = TextDecoder;
  s.TextEncoder = TextEncoder;
  s.navigator = { userAgent: "test", clipboard: { writeText: async () => {} } };
  const head = makeElement("head");
  const docEl = makeElement("html");
  s.document = {
    readyState: "complete",
    documentElement: docEl,
    head,
    body: makeElement("body"),
    createElement: makeElement,
    currentScript: makeElement("script"),
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener: () => {},
    removeEventListener: () => {},
  };
  return s;
}

const pageSandbox = buildPageSandbox();
vm.createContext(pageSandbox);
try {
  vm.runInContext(wrapperSource, pageSandbox, { filename: "wrapper.js" });
} catch (e) {
  check("wrapper evaluates without throwing", false);
  console.log("  wrapper error:", e && e.message);
}
await tick();

// In-realm dispatcher for the page context (same reason as contentSandbox).
pageSandbox.__listeners = pageMessageListeners;
vm.runInContext(
  `globalThis.__firePage = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`,
  pageSandbox,
);

const xhrRequest = pagePosted.find((m) => m && m.type === "wblock-gm-xhr-request");
check("page GM_xmlhttpRequest sends no public request", !xhrRequest);
check("page GM_xmlhttpRequest exposes no bridge credential", !xhrRequest);
check(
  "page GM_xmlhttpRequest cannot open a native stream",
  !xhrRequest,
);

check("runtime port exposes the plain name to the script", pageSandbox.__portName === "streamport");

// A page script guessing the plain port name must NOT reach the port.
vm.runInContext(
  `__firePage({ type: 'wblock:gm-port-message', portName: 'streamport', message: 'SPOOFED' });`,
  pageSandbox,
);
check("port ignores messages on the plain (guessable) name", (pageSandbox.__portMessages || []).length === 0);

// The namespaced channel (what the background echoes back) must reach the port.
vm.runInContext(
  `__firePage({ type: 'wblock:gm-port-message', portName: ${JSON.stringify(`${portBridgeId}::streamport`)}, message: 'REAL' });`,
  pageSandbox,
);
check(
  "page events cannot deliver native stream data even with a known channel",
  !(pageSandbox.__portMessages || []).includes("REAL"),
);

// ---------------------------------------------------------------------------
// Cold-path validation round-trips must overlap, not serialize. With several
// document-start scripts enabled, every script's validateUserScriptExecutions
// must be dispatched up front so a queued script does not lose the race
// against the page's own code (issue #537).
// ---------------------------------------------------------------------------

const parallelScripts = [
  { ...fakeScript, id: "parallel-1", name: "Parallel One", content: "window.__parallelOne = true;" },
  { ...fakeScript, id: "parallel-2", name: "Parallel Two", content: "window.__parallelTwo = true;" },
];
const heldValidations = [];
const parallelWrapperBase = appendedScripts.length;
const parallelSandbox = buildContentScriptSandbox(
  null, parallelScripts, "https://example.com/page", [], true,
  (msg) => {
    if (msg.action === "getUserScripts") {
      return { userScripts: JSON.parse(JSON.stringify(parallelScripts)), documentStartCacheAllowed: true, cacheRevision };
    }
    if (msg.action === "validateUserScriptExecutions") {
      return new Promise((resolve) => { heldValidations.push({ scriptId: msg.scriptId, resolve }); });
    }
    return { ok: true };
  },
);
vm.createContext(parallelSandbox);
vm.runInContext(source, parallelSandbox, { filename: "userscript-injector-parallel-validation.js" });
await tick();
await tick();
check(
  "validation for queued document-start scripts dispatches concurrently",
  heldValidations.length === 2 && parallelSandbox.__sentMessages.filter(m => m.action === "validateUserScriptExecutions").length === 1,
);
check("no script executes before its validation resolves", appendedScripts.length === parallelWrapperBase);
// Resolve out of order: execution must still follow the native script order.
for (const held of [...heldValidations].reverse()) held.resolve({ ok: true });
await tick();
await tick();
const parallelWrappers = appendedScripts.slice(parallelWrapperBase);
check("both scripts execute once validations resolve", parallelWrappers.length === 2);
check(
  "execution preserves native order despite out-of-order validation replies",
  (parallelWrappers[0] || "").includes("__parallelOne") && (parallelWrappers[1] || "").includes("__parallelTwo"),
);

// ---------------------------------------------------------------------------
// Local page-world document-start scripts are warm-start eligible: they
// execute with page authority after native validation, just like remote scripts.
// ---------------------------------------------------------------------------

const localScript = {
  ...fakeScript,
  id: "local-gtm-dummy",
  name: "GTM Dummy Injector",
  content: "window.__localWarmExecuted = true;",
  sourceURL: "",
  isLocal: true,
  grant: [],
};
const localSeedSandbox = buildContentScriptSandbox(null, [localScript], "https://example.com/page");
vm.createContext(localSeedSandbox);
vm.runInContext(source, localSeedSandbox, { filename: "userscript-injector-local-warm-seed.js" });
await tick();
await tick();
const localSeededCache = localSeedSandbox.__localValues.get("__wblock_warm_start_v1") || "";
const localSeededPayload = localSeededCache ? JSON.parse(localSeededCache) : null;
check(
  "authoritative response seeds a local page-world script into the warm-start cache",
  localSeededPayload?.scripts?.some((script) => script.id === localScript.id) === true,
);

const localWarmWrapperIndex = appendedScripts.length;
const localWarmSandbox = buildContentScriptSandbox(
  localSeededCache, [localScript], "https://example.com/page", [], true,
  (msg) => (msg.action === "getUserScripts" ? new Promise(() => {}) : { ok: true }),
);
vm.createContext(localWarmSandbox);
vm.runInContext(source, localWarmSandbox, { filename: "userscript-injector-local-warm-start.js" });
await tick();
const localWarmWrapper = appendedScripts[localWarmWrapperIndex] || "";
check("local script warm-starts after validation without waiting for the full payload", localWarmWrapper.includes("__localWarmExecuted"));
let localWarmExecutionSucceeded = true;
try {
  vm.runInContext(localWarmWrapper, localWarmSandbox, { filename: "userscript-injector-local-warm-page.js" });
} catch {
  localWarmExecutionSucceeded = false;
}
check(
  "cached local page payload executes with page authority",
  localWarmExecutionSucceeded && localWarmSandbox.__localWarmExecuted === true,
);
check(
  "local warm start validates native site permission",
  localWarmSandbox.__sentMessages.some((message) => message.action === "validateUserScriptExecutions"),
);

// Cached userstyles require both native permission and digest validation.
const styleCSS = "html { background: #000 !important; color: #eee !important; }";
const styleDigest = Buffer.from(await webcrypto.subtle.digest("SHA-256", new TextEncoder().encode(styleCSS))).toString("hex");
const cachedStyle = {
  id: "user-style-1", name: "Dark Example", kind: "style", content: styleCSS,
  sourceURL: "https://styles.test/dark.user.css", isLocal: false, matches: ["https://example.com/*"],
  injectInto: "content", runAt: "document-start", isEnabled: true, payloadRevision: 0,
  contentDigest: styleDigest, cacheCategory: "bundled", cacheRevision,
};
const styleElementsIn = (sandbox) => sandbox.document.head.children.filter((c) => c.tagName === "STYLE" && c.parentNode);

let resolveStyleValidation;
const styleValidation = new Promise((resolve) => { resolveStyleValidation = resolve; });
const styleSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [cachedStyle] }),
  [], "https://example.com/page", [], false,
  (msg) => msg.action === "validateUserScriptExecutions" ? styleValidation : new Promise(() => {}),
);
vm.createContext(styleSandbox);
vm.runInContext(source, styleSandbox, { filename: "userscript-injector-style-warm.js" });
for (let i = 0; i < 6; i++) await tick();
check("cached userstyle waits for native site permission", styleElementsIn(styleSandbox).length === 0);
check("userstyle warm start validates with its content digest", styleSandbox.__sentMessages.some((m) => m.action === "validateUserScriptExecutions" && m.scripts?.[0]?.contentDigest === styleDigest));
resolveStyleValidation({ ok: true });
for (let i = 0; i < 10; i++) await tick();
check("validated userstyle stays applied exactly once", styleElementsIn(styleSandbox).length === 1);

let resolveStyleRejection;
const styleRejection = new Promise((resolve) => { resolveStyleRejection = resolve; });
const rejectedStyleSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [cachedStyle] }),
  [], "https://example.com/page", [], false,
  (msg) => msg.action === "validateUserScriptExecutions" ? styleRejection : new Promise(() => {}),
);
vm.createContext(rejectedStyleSandbox);
vm.runInContext(source, rejectedStyleSandbox, { filename: "userscript-injector-style-rejected.js" });
for (let i = 0; i < 6; i++) await tick();
check("unvalidated userstyle is never applied provisionally", styleElementsIn(rejectedStyleSandbox).length === 0);
resolveStyleRejection({ ok: false, error: "userscript-integrity-mismatch" });
for (let i = 0; i < 10; i++) await tick();
check("rejected userstyle remains unapplied", styleElementsIn(rejectedStyleSandbox).length === 0);

const noDigestStyleSandbox = buildContentScriptSandbox(
  JSON.stringify({ version: 1, savedAt: Date.now(), scripts: [{ ...cachedStyle, contentDigest: undefined }] }),
  [], "https://example.com/page", [], false,
  () => new Promise(() => {}),
);
vm.createContext(noDigestStyleSandbox);
vm.runInContext(source, noDigestStyleSandbox, { filename: "userscript-injector-style-nodigest.js" });
for (let i = 0; i < 6; i++) await tick();
check("userstyle without a digest never warm-starts", styleElementsIn(noDigestStyleSandbox).length === 0);

// Privileged code and its responses stay in the isolated extension world.
const privileged = { ...fakeScript, id: 'private-gm', grant: ['GM_xmlhttpRequest', 'GM_setValue'],
  content: USER_SCRIPT_CONTENT + "\nGM_setValue('private-key', { saved: true });" };
const privateWrapperBase = appendedScripts.length;
const privateSandbox = buildContentScriptSandbox(null, [privileged]);
vm.createContext(privateSandbox);
vm.runInContext(source, privateSandbox);
await tick(); await tick();
check('privileged page-requested script executes without a DOM wrapper', appendedScripts.length === privateWrapperBase);
const privateXHR = privateSandbox.__sentMessages.find(m => m.action === 'gmXmlhttpRequest');
check('isolated GM XHR remains functional with native script identity', privateXHR?.scriptId === privileged.id);
check('isolated GM storage remains functional', privateSandbox.__sentMessages.some(m => m.action === 'setUserScriptStorageValue' && m.key === 'private-key'));
privateSandbox.__listeners = windowMessageListeners;
vm.runInContext(`globalThis.__fire = data => { for (const fn of __listeners) fn({source: window, data}); };`, privateSandbox);
const beforeReplay = privateSandbox.__sentMessages.length;
privateSandbox.__replay = { type: 'wblock-gm-xhr-request', bridgeId: privateXHR?.portName?.split('::')[0],
  scriptId: privileged.id, url: 'https://replay.example/', id: 'replayed' };
vm.runInContext('__fire(__replay)', privateSandbox);
vm.runInContext(`__fire({type:'wblock-gm-storage-set',bridgeId:'observed',scriptId:'private-gm',key:'private-key',rawValue:'false',requestId:'forged'})`, privateSandbox);
vm.runInContext(`__fire({type:'wblock:gm-port-message',portName:${JSON.stringify(privateXHR?.portName)},message:'FORGED'})`, privateSandbox);
await tick();
check('observed-token replay, forged storage and stream events have no native effect', privateSandbox.__sentMessages.length === beforeReplay && !privateSandbox.__portMessages?.includes('FORGED'));
await privateSandbox.__onMessage({ type:'wblock:gm-port-message', portName:privateXHR?.portName, message:'NATIVE' });
check('isolated streaming receives genuine runtime messages', privateSandbox.__portMessages?.includes('NATIVE'));

// Tube Cleaner retains page hooks through one explicitly page-writable preference.
const modes = Object.fromEntries(['sponsor','selfpromo','interaction','intro','outro','preview','filler','music_offtopic'].map(key => [key, 'off']));
const preferences = { enabled:true, showNotice:true, minimumDuration:0, modes, excludedChannels:[] };
const tube = { ...fakeScript, id:'official-tube', sourceURL:'https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js',
  matches:['https://*.youtube.com/*'], grant:['GM_getValue','GM_setValue'],
  storageSnapshot: { 'wblock.tubeCleaner.sponsorBlock':JSON.stringify(preferences), 'wblock.tubeCleaner.quality':JSON.stringify('hd1080'), secret:'must-not-reach-page' },
  content:"window.__tubeHooks = true;" };
for (const grants of [['GM.getValue', 'GM.setValue', 'GM.info', 'unsafeWindow'], ['GM_getValue', 'GM_setValue', 'GM_info', 'none']]) {
  const base = appendedScripts.length;
  const aliases = buildContentScriptSandbox(null, [{ ...tube, grant: grants }], 'https://www.youtube.com/watch?v=abc');
  vm.createContext(aliases); vm.runInContext(source, aliases); await tick(); await tick();
  check(`safe Tube aliases retain page hooks: ${grants.join(',')}`, appendedScripts.slice(base).some(code => code.includes('__tubeHooks')));
}
const privilegedTubeBase = appendedScripts.length;
const privilegedTube = buildContentScriptSandbox(null, [{ ...tube, grant: [...tube.grant, 'GM_xmlhttpRequest'] }], 'https://www.youtube.com/watch?v=abc');
vm.createContext(privilegedTube); vm.runInContext(source, privilegedTube); await tick(); await tick();
check('Tube cannot add unrelated native grants while retaining page execution', appendedScripts.length === privilegedTubeBase && privilegedTube.__tubeHooks === true);
const tubeBase = appendedScripts.length;
const tubeSandbox = buildContentScriptSandbox(null, [tube], 'https://www.youtube.com/watch?v=abc');
vm.createContext(tubeSandbox); vm.runInContext(source, tubeSandbox); await tick(); await tick();
const tubeWrapper = appendedScripts[tubeBase] || '';
check('Tube Cleaner page wrapper retains hooks and only its bounded preference snapshot', tubeWrapper.includes('__tubeHooks') && tubeWrapper.includes('hd1080') && !tubeWrapper.includes('must-not-reach-page'));
tubeSandbox.__listeners = windowMessageListeners;
vm.runInContext(`globalThis.__fire = data => { for (const fn of __listeners) fn({source: window,data}); };`, tubeSandbox);
tubeSandbox.__preferences = preferences;
vm.runInContext(`__fire({type:'wblock:tube-preferences',settings:__preferences,scriptId:'victim',key:'arbitrary'})`, tubeSandbox);
await tick();
const tubeWrites = () => tubeSandbox.__sentMessages.filter(m => m.action === 'setUserScriptStorageValue');
check('Tube preferences persist only to the validated script and fixed key', tubeWrites().length === 1 && tubeWrites()[0].scriptId === tube.id && tubeWrites()[0].key === 'wblock.tubeCleaner.sponsorBlock');
vm.runInContext(`__fire({type:'wblock:tube-preferences',settings:{...__preferences,userID:'private'}}); __fire({type:'wblock:tube-preferences',settings:{...__preferences,minimumDuration:Infinity}})`, tubeSandbox);
await tick();
check('unknown or unbounded Tube settings never reach native storage', tubeWrites().length === 1);
vm.runInContext(`__fire({type:'wblock:tube-preferences',quality:'hd720',scriptId:'victim',key:'arbitrary'})`, tubeSandbox);
await new Promise(resolve => setTimeout(resolve, 300));
check('Tube quality preference persists only to the validated script and fixed key', tubeWrites().length === 2 && tubeWrites()[1].scriptId === tube.id && tubeWrites()[1].key === 'wblock.tubeCleaner.quality' && JSON.parse(tubeWrites()[1].rawValue) === 'hd720');
vm.runInContext(`__fire({type:'wblock:tube-preferences',quality:'arbitrary-value'}); __fire({type:'wblock:tube-preferences',quality:123})`, tubeSandbox);
await new Promise(resolve => setTimeout(resolve, 300));
check('invalid Tube quality values never reach native storage', tubeWrites().length === 2);
await tubeSandbox.__onMessage({type:'wblock:clearDocumentStartSessionCache'});
// Revocation is checked synchronously before the fresh native response can authorize again.
vm.runInContext(`__fire({type:'wblock-gm-storage-delete',key:'wblock.tubeCleaner.sponsorBlock',requestId:'delete',bridgeId:'known'})`, tubeSandbox);
await tick();
check('legacy page storage delete has no native route', !tubeSandbox.__sentMessages.some(m => m.action === 'deleteUserScriptStorageValue'));

// AdGuard Popup Blocker hooks page globals, so it runs in MAIN with bounded list storage.
const popupBlocker = { ...fakeScript, id:'official-popup-blocker', sourceURL:'https://userscripts.adtidy.org/release/popup-blocker/2.5/popupblocker.user.js',
  matches:['https://*/*'], grant:['GM_getValue','GM_setValue','GM_deleteValue','GM_listValues','GM_getResourceURL','unsafeWindow'],
  storageSnapshot: { allowed:JSON.stringify('other.com'), silenced:JSON.stringify(''), '#id':JSON.stringify('abc123'), secret:'must-not-reach-page' },
  content:'window.__popupHooks = true;' };
async function popupBlockerSandbox(href, script = popupBlocker) {
  const base = appendedScripts.length;
  const sandbox = buildContentScriptSandbox(null, [script], href);
  vm.createContext(sandbox); vm.runInContext(source, sandbox); await tick(); await tick();
  sandbox.__listeners = windowMessageListeners;
  vm.runInContext(`globalThis.__fire = data => { for (const fn of __listeners) fn({source: window,data}); };`, sandbox);
  const writes = () => sandbox.__sentMessages.filter(m => m.action === 'setUserScriptStorageValue');
  return { sandbox, wrapper: appendedScripts.slice(base).find(code => code.includes('__popupHooks')) || '', writes };
}
const pbPage = await popupBlockerSandbox('https://ads.test/page');
check('Popup Blocker runs in the page with only its list snapshot', pbPage.wrapper.includes('__popupHooks')
  && pbPage.wrapper.includes('other.com') && !pbPage.wrapper.includes('must-not-reach-page'));
const pbOwnNameOnly = await popupBlockerSandbox('https://ads.test/page', { ...popupBlocker, sourceURL:'https://evil.test/popupblocker.user.js', name:'AdGuard Popup Blocker' });
const pbBeta = await popupBlockerSandbox('https://ads.test/page', { ...popupBlocker, id:'official-popup-blocker-beta', sourceURL:'https://userscripts.adtidy.org/beta/popup-blocker/2.5/popupblocker.user.js' });
check('the Popup Blocker beta also runs in the page', pbBeta.wrapper.includes('__popupHooks'));
check('a lookalike Popup Blocker stays isolated', pbOwnNameOnly.wrapper === '' && pbOwnNameOnly.sandbox.__popupHooks === true);
vm.runInContext(`__fire({type:'wblock:popup-blocker-storage',key:'allowed',rawValue:JSON.stringify('evil-ads.test,ads.test')})`, pbPage.sandbox);
await tick();
check('an ordinary page may allow only its own host', pbPage.writes().length === 1 && pbPage.writes()[0].scriptId === popupBlocker.id
  && JSON.parse(pbPage.writes()[0].rawValue) === 'other.com,ads.test');
vm.runInContext(`__fire({type:'wblock:popup-blocker-storage',key:'secret',rawValue:'"x"'}); __fire({type:'wblock:popup-blocker-storage',key:'#id',rawValue:'"replaced"'}); __fire({type:'wblock:popup-blocker-storage',key:'ver',rawValue:'"1"'})`, pbPage.sandbox);
await new Promise(resolve => setTimeout(resolve, 300));
check('Popup Blocker cannot write other keys or replace its instance ID', pbPage.writes().length === 1);
const pbOptions = await popupBlockerSandbox('https://popupblocker.adguard.com/options.html');
vm.runInContext(`__fire({type:'wblock:popup-blocker-storage',key:'silenced',rawValue:JSON.stringify('a.test,B.test')})`, pbOptions.sandbox);
await tick();
check('the options page edits whole lists', pbOptions.writes().length === 1 && JSON.parse(pbOptions.writes()[0].rawValue) === 'a.test,b.test');

// AdGuard Popup Blocker's own Manage Preferences / Show Popup calls must bypass its
// patched unsafeWindow.open, and fall back to opening the official options tab when
// Safari blocks window.open from the alert iframe's <select> change event.
{
  const pbOpenScript = {
    ...popupBlocker,
    content: `
      window.__popupHooks = true;
      unsafeWindow.open = function() { window.__blockedByPopupBlocker = (window.__blockedByPopupBlocker || 0) + 1; return { mocked: true }; };
      window.__openOptions = () => window.open('https://popupblocker.adguard.com/release/v1/options.html', '__popupBlocker_options_page__');
      window.__showPopup = () => window.open('https://dest.test/page', '_blank');
    `,
  };
  const pbOpen = await popupBlockerSandbox('https://ads.test/page', pbOpenScript);
  const nativeCalls = [];
  const posted = [];
  let nativeReturn = { opened: true };
  const pageEnv = {
    location: { protocol: 'https:', hostname: 'ads.test', pathname: '/page', href: 'https://ads.test/page' },
    open(url, target) { nativeCalls.push({ url, target }); return nativeReturn; },
    postMessage(data) { posted.push(data); },
    addEventListener() {},
    removeEventListener() {},
    document: { currentScript: null },
    console,
    setTimeout,
    clearTimeout,
    URL,
    Promise,
    Proxy,
    Reflect,
    Set,
    Map,
    JSON,
    Object,
    Array,
    String,
    Number,
    Error,
  };
  pageEnv.window = pageEnv;
  pageEnv.globalThis = pageEnv;
  pageEnv.self = pageEnv;
  vm.createContext(pageEnv);
  vm.runInContext(pbOpen.wrapper, pageEnv);
  const pageBlocked = pageEnv.open('https://ad-popup.test/', '_blank');
  check('page calls to window.open still hit Popup Blocker trap', pageBlocked && pageBlocked.mocked === true && pageEnv.__blockedByPopupBlocker === 1);
  const optionsResult = pageEnv.__openOptions();
  const showResult = pageEnv.__showPopup();
  check('Popup Blocker own Manage preferences and Show popup bypass its window.open trap',
    optionsResult && optionsResult.opened === true
    && showResult && showResult.opened === true
    && pageEnv.__blockedByPopupBlocker === 1
    && nativeCalls.length === 2
    && nativeCalls[0].url === 'https://popupblocker.adguard.com/release/v1/options.html'
    && nativeCalls[1].url === 'https://dest.test/page');
  nativeReturn = null;
  pageEnv.__openOptions();
  check('blocked native window.open falls back to wblock:popup-blocker-open-options for official options URL',
    posted.length === 1 && posted[0].type === 'wblock:popup-blocker-open-options'
    && posted[0].url === 'https://popupblocker.adguard.com/release/v1/options.html');
  vm.runInContext(`__fire({type:'wblock:popup-blocker-open-options',url:'https://evil.test/options.html'})`, pbOpen.sandbox);
  await tick();
  check('disallowed options URL is rejected by content script bridge',
    !pbOpen.sandbox.__sentMessages.some(m => m.action === 'wblock:popupBlocker:openOptions'));
  vm.runInContext(`__fire({type:'wblock:popup-blocker-open-options',url:'https://popupblocker.adguard.com/release/v1/options.html'})`, pbOpen.sandbox);
  await tick();
  check('official options URL forwards wblock:popupBlocker:openOptions to background',
    pbOpen.sandbox.__sentMessages.filter(m => m.action === 'wblock:popupBlocker:openOptions'
      && m.url === 'https://popupblocker.adguard.com/release/v1/options.html').length === 1);
}

// Sandboxed scripts feature-detect unsafeWindow to pick their page bridge (KISS Translator).
for (const [grants, expected] of [[['GM.setValue', 'GM_getValue'], 'undefined'], [['GM.setValue', 'unsafeWindow'], 'object']]) {
  const probe = buildContentScriptSandbox(null, [{ ...fakeScript, id: `uw-${expected}`, injectInto: 'content', grant: grants,
    content: 'window.__uwType = typeof unsafeWindow; window.__uwOnGM = GM.unsafeWindow !== undefined;' }]);
  vm.createContext(probe); vm.runInContext(source, probe); await tick(); await tick();
  check(`content-context unsafeWindow follows its grant: ${grants.join(',')}`, probe.__uwType === expected && probe.__uwOnGM === (expected === 'object') && !('unsafeWindow' in probe));
}

// Empty frames stay subscribed to changes without installing script machinery.
{
  let scripts = [];
  const probe = buildContentScriptSandbox(null, [], 'https://example.com/empty', [], true,
    async message => message.action === 'getUserScripts' ? { userScripts: scripts } : { ok: true });
  probe.document.readyState = 'loading';
  probe.document.body = null;
  let observers = 0;
  probe.MutationObserver = class { observe() { observers++; } disconnect() {} };
  const listeners = windowMessageListeners.length;
  vm.createContext(probe);
  vm.runInContext(source, probe);
  await tick();
  check('empty configuration installs no readiness observer or GM bridge',
    observers === 0 && !probe.__wBlockMenuCommandBridge && windowMessageListeners.length === listeners);
  await probe.__onMessage({ type: 'wblock:clearDocumentStartSessionCache' });
  await tick();
  check('an empty frame can invalidate before its bridges exist',
    probe.__sentMessages.filter(message => message.action === 'getUserScripts').length === 2);
  probe.document.readyState = 'complete';
  probe.document.body = makeElement('body');
  scripts = [{ ...fakeScript, id: 'later-script', content: 'window.__laterScript = true;' }];
  await probe.__onMessage({ type: 'wblock:clearDocumentStartSessionCache' });
  await tick();
  check('a newly enabled script installs its bridges once',
    !!probe.__wBlockMenuCommandBridge && windowMessageListeners.length === listeners + 1);
  await probe.__onMessage({ type: 'wblock:clearDocumentStartSessionCache' });
  await tick();
  check('further invalidation does not duplicate bridges', windowMessageListeners.length === listeners + 1);
}

// Readiness machinery is only needed by scripts waiting for a document phase.
for (const runAt of ['document-start', 'document-body']) {
  const probe = buildContentScriptSandbox(null, [{ ...fakeScript, runAt, injectInto: 'content',
    content: 'window.__phaseRuns = (window.__phaseRuns || 0) + 1;' }]);
  probe.document.readyState = 'loading';
  probe.document.body = null;
  const observers = [];
  probe.MutationObserver = class {
    constructor(callback) { this.callback = callback; }
    observe() { observers.push(this); }
    disconnect() { this.disconnected = true; }
  };
  vm.createContext(probe); vm.runInContext(source, probe); await tick();
  check(`${runAt} only observes when waiting for body`, observers.length === (runAt === 'document-body' ? 1 : 0));
  check(`${runAt} respects the document phase`, (probe.__phaseRuns || 0) === (runAt === 'document-start' ? 1 : 0));
  probe.document.body = makeElement('body');
  for (const observer of observers) observer.callback();
  await tick();
  check(`${runAt} executes once when ready`, probe.__phaseRuns === 1 && observers.every(observer => observer.disconnected));
}

// Native replies can arrive after DOMContentLoaded but before the load event.
{
  const probe = buildContentScriptSandbox(null, [{ ...fakeScript, runAt: 'document-idle', injectInto: 'content',
    content: 'window.__idleRuns = (window.__idleRuns || 0) + 1;' }]);
  probe.document.readyState = 'interactive';
  const loads = [];
  const add = probe.addEventListener;
  probe.addEventListener = (type, callback) => { if (type === 'load') loads.push(callback); add(type, callback); };
  vm.createContext(probe); vm.runInContext(source, probe); await tick();
  check('document-idle waits when its reply arrives after DOMContentLoaded', !probe.__idleRuns);
  probe.document.readyState = 'complete';
  for (const callback of loads) callback();
  await tick();
  check('document-idle still executes on load after a late reply', probe.__idleRuns === 1);
}

// Readiness waiting and userstyles do not need GM bridges.
for (const kind of ['script', 'style']) {
  const probe = buildContentScriptSandbox(null, [{ ...fakeScript, kind,
    runAt: kind === 'script' ? 'document-end' : 'document-start',
    content: kind === 'style' ? '.ad { display:none }' : 'window.__endRan = true;' }]);
  probe.document.readyState = 'loading';
  vm.createContext(probe); vm.runInContext(source, probe); await tick();
  check(`${kind} avoids GM bridges before executable code runs`, !probe.__wBlockMenuCommandBridge);
}

// document-idle may yield until idle time, but must keep a bounded timeout.
{
  const probe = buildContentScriptSandbox(null, [{ ...fakeScript, runAt: 'document-idle', injectInto: 'content',
    content: 'window.__idleRuns = (window.__idleRuns || 0) + 1;' }]);
  const idle = [];
  probe.requestIdleCallback = (callback, options) => idle.push({callback, options});
  vm.createContext(probe); vm.runInContext(source, probe); await tick();
  check('document-idle yields before executing its body', !probe.__idleRuns && idle.length === 1);
  check('document-idle has a bounded scheduling timeout', idle[0]?.options.timeout === 1000);
  idle[0]?.callback(); await tick();
  check('document-idle executes once at idle time', probe.__idleRuns === 1);
}

// A startup reply is consumed once; invalidation still performs fresh matching.
{
  const probe = buildContentScriptSandbox(null, []);
  probe.__wblockFrameInitialization = Promise.resolve({userScripts:[fakeScript]});
  vm.createContext(probe); vm.runInContext(source, probe);
  await tick(); await tick();
  check('combined startup avoids a separate userscript lookup', !probe.__sentMessages.some(m => m.action === 'getUserScripts'));
  check('combined startup retains native execution validation', probe.__sentMessages.some(m => m.action === 'validateUserScriptExecutions'));
  check('combined startup is consumed only once', !probe.__wblockFrameInitialization);
  await probe.__onMessage({ type: 'wblock:clearDocumentStartSessionCache' });
  await tick();
  check('invalidation requests fresh userscripts after combined startup', probe.__sentMessages.some(m => m.action === 'getUserScripts'));
}

// Every frame persists the warm-start cache; unchanged entries renew at most once a minute.
{
  const load = (scripts, seed) => {
    const probe = buildContentScriptSandbox(null, scripts);
    if (seed !== undefined) probe.__localValues.set("__wblock_warm_start_v1", seed);
    vm.createContext(probe); vm.runInContext(source, probe);
    return probe;
  };
  const first = load([localScript]);
  await tick(); await tick();
  const cached = first.__localValues.get("__wblock_warm_start_v1");
  const repeat = load([localScript], cached);
  await tick(); await tick();
  check('an unchanged warm-start cache is not rewritten within a minute', cached && repeat.__localStorageWrites.length === 0);
  const stale = load([localScript], cached.replace(/"savedAt":\d+/, `"savedAt":${Date.now() - 61000}`));
  await tick(); await tick();
  check('an unchanged warm-start cache renews its lease after a minute', stale.__localStorageWrites.length === 1);
  const changed = load([{ ...localScript, content: "void 0;" }], cached);
  await tick(); await tick();
  check('a changed warm-start cache is rewritten at once', changed.__localValues.get("__wblock_warm_start_v1").includes("void 0;"));
  const none = load([], cached);
  await tick(); await tick();
  check('a page with nothing to cache keeps no entry', !none.__localValues.has("__wblock_warm_start_v1") && none.__localStorageWrites.length === 0);
}

console.log(failures === 0 ? "\nAll checks passed." : `\n${failures} check(s) failed.`);
process.exit(failures === 0 ? 0 : 1);
