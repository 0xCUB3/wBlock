// Tests for userscript-injector.js: isolated GM authority, warm-start quarantine &
// cold-start/profile-switch recovery, Dark Reader & userstyle digest validation,
// BFCache lifecycle, Tube Cleaner & AdGuard Popup Blocker bounded bridges, and readiness.
//
// Run: node scripts/test_userscripts.mjs [path/to/userscript-injector.js]

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { webcrypto } from "node:crypto";
import {
  createSuite, deferred, makeFakeElement, makeUserscriptSandbox, resDir, settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("userscript injector & bridge auth checks");
const { check } = suite;
const source = readFileSync(process.argv[2] ?? path.join(resDir, "userscript-injector.js"), "utf8");
const cacheRevision = (source.match(/WBLOCK_BUNDLED_USERSCRIPT_CACHE_REVISION = ['"]([^'"]+)/) || [])[1] || "";
const USER_SCRIPT_CONTENT = [
  "GM_xmlhttpRequest({ url: 'https://api.test/data', method: 'GET', portName: 'streamport' });",
  "immersiveTranslateBrowserAPI = {};",
  "const port = immersiveTranslateBrowserAPI.runtime.connect('streamport');",
  "window.__portName = port.name; window.__portMessages = [];",
  "port.onMessage.addListener(function (m) { window.__portMessages.push(m); });",
].join("\n");
const fakeScript = {
  id: "test-script-1", name: "Bridge Auth Test Script", content: USER_SCRIPT_CONTENT,
  sourceURL: "https://scripts.test/bridge-auth.user.js", isLocal: false, matches: ["https://example.com/*"],
  grant: [], injectInto: "page", runAt: "document-start", isEnabled: true, payloadRevision: 0, cacheCategory: "bundled", cacheRevision,
};
const sha256Hex = async (text) => Buffer.from(await webcrypto.subtle.digest("SHA-256", new TextEncoder().encode(text))).toString("hex");
const warmCache = (scripts, savedAt = Date.now()) => JSON.stringify({ version: 1, savedAt, scripts });
const holdGet = (m) => (m.action === "getUserScripts" ? new Promise(() => {}) : { ok: true });
const windowMessageListeners = [], appendedScripts = [], sentMessages = [];
const makeSandbox = (opts = {}) => makeUserscriptSandbox({
  userScripts: [fakeScript], cacheRevision, appendedScripts, windowMessageListeners, sentMessages, ...opts,
});
const runInjector = async (opts = {}, setup = null) => {
  const localWrappers = [], sb = makeSandbox({ ...opts, appendedScripts: localWrappers });
  if (setup) setup(sb);
  vm.createContext(sb);
  vm.runInContext(source, sb, { filename: "userscript-injector.js" });
  await settle(20);
  sb.__listeners = windowMessageListeners;
  vm.runInContext(`globalThis.__fire = (data) => { for (const fn of globalThis.__listeners) fn({ source: window, data }); };`, sb);
  return { sb, wrappers: () => localWrappers };
};

// 1. Repeated evaluation, frame-token wrapper reuse, RYD prefetch, chunked content & resources
{
  const { sb: contentSb, wrappers } = await runInjector();
  let repeatOk = true;
  try { vm.runInContext(source, contentSb, { filename: "userscript-injector-repeat.js" }); } catch { repeatOk = false; }
  check("injector evaluates repeatedly in one isolated world", repeatOk);

  const w0 = wrappers()[0] || "";
  const xhrBridgeId = (w0.match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
  const portBridgeId = (w0.match(/const portBridgeId = '([^']*)';/) || [])[1] || "";
  check("cold init emits wrapper with no XHR/port authority, one getUserScripts, and bounded warm-start write",
    w0.length > 0 && xhrBridgeId === "" && portBridgeId === ""
      && contentSb.__sentMessages.filter((m) => m?.action === "getUserScripts").length === 1
      && !contentSb.__sentMessages.some((m) => m?.action === "getCachedDocumentStartUserScripts")
      && [...contentSb.__sessionStorageWrites, ...contentSb.__localStorageWrites].every(([k]) => k === "__wblock_warm_start_v1"));

  // XHR bridge spoofing checks on contentSb
  const gmXhrCount = () => sentMessages.filter((m) => m?.action === "gmXmlhttpRequest").length;
  const beforeSpoof = gmXhrCount();
  vm.runInContext(`
    __fire({ type: 'wblock-gm-xhr-request', id: 's1', bridgeId: 'gmxhr-bad', url: 'https://evil.example/', method: 'GET' });
    __fire({ type: 'wblock-gm-xhr-request', id: 's2', url: 'https://evil.example/', method: 'GET' });
    __fire({ type: 'wblock-gm-xhr-request', id: 's3', scriptId: 'forged', connect: ['*'], bridgeId: ${JSON.stringify(xhrBridgeId)}, url: 'https://ok.example/', method: 'GET' });
  `, contentSb);
  await settle();
  check("XHR bridge rejects unknown, missing, and forged page requests", gmXhrCount() === beforeSpoof);

  // Page wrapper execution & port spoofing checks
  const pagePosted = [];
  const pageListeners = [];
  const pageSb = {
    location: { href: "https://example.com/page", hostname: "example.com", protocol: "https:", pathname: "/page" },
    addEventListener: (t, fn) => { if (t === "message") pageListeners.push(fn); },
    removeEventListener() {},
    postMessage: (m) => pagePosted.push(m),
    console: { log() {}, warn() {}, error() {}, info() {}, debug() {}, trace() {} },
    setTimeout, clearTimeout, URL, TextDecoder, TextEncoder, crypto: webcrypto,
    atob: (b64) => Buffer.from(b64, "base64").toString("binary"),
    Blob: class Blob { constructor(p, o) { this.parts = p; this.type = o?.type || ""; } },
    navigator: { userAgent: "test", clipboard: { writeText: async () => {} } },
    document: { readyState: "complete", documentElement: makeFakeElement("html"), head: makeFakeElement("head"), body: makeFakeElement("body"), createElement: makeFakeElement, currentScript: makeFakeElement("script"), querySelector: () => null, querySelectorAll: () => [], addEventListener() {}, removeEventListener() {} },
    __listeners: pageListeners,
  };
  pageSb.window = pageSb.globalThis = pageSb.top = pageSb.self = pageSb;
  vm.createContext(pageSb);
  vm.runInContext(w0, pageSb, { filename: "wrapper.js" });
  await settle();
  vm.runInContext(`globalThis.__firePage = (data) => { for (const fn of __listeners) fn({ source: window, data }); };`, pageSb);
  vm.runInContext(`
    __firePage({ type: 'wblock:gm-port-message', portName: 'streamport', message: 'SPOOFED' });
    __firePage({ type: 'wblock:gm-port-message', portName: ${JSON.stringify(`${portBridgeId}::streamport`)}, message: 'REAL' });
  `, pageSb);
  check("page wrapper exposes plain port name, sends no public XHR, and ignores page stream messages",
    !pagePosted.some((m) => m?.type === "wblock-gm-xhr-request")
      && pageSb.__portName === "streamport" && (pageSb.__portMessages || []).length === 0);

  // Frame-token wrapper reuse
  const frameWrappers = [];
  for (const menuBridgeId of ["first-frame", "second-frame"]) {
    const { sb } = await runInjector({ userScripts: [{ ...fakeScript, menuBridgeId }] });
    frameWrappers.push(sb.document.head.children.find((el) => el.attributes["data-userscript"] === fakeScript.name));
  }
  check("identical page scripts reuse executable source across distinct frame menu bridges",
    frameWrappers[0].textContent === frameWrappers[1].textContent
      && frameWrappers[0].getAttribute("data-wblock-menu-bridge") === "first-frame"
      && frameWrappers[1].getAttribute("data-wblock-menu-bridge") === "second-frame");

  // RYD prefetch
  const ryd = await runInjector({
    href: "https://www.youtube.com/watch?v=Z8CtXdQExek",
    userScripts: [{ ...fakeScript, id: "ryd-test", name: "Return YouTube Dislike", sourceURL: "https://raw.githubusercontent.com/Anarios/return-youtube-dislike/main/Extensions/UserScript/Return%20Youtube%20Dislike.user.js" }],
  });
  check("Return YouTube Dislike primes votes response cache",
    ryd.sb.__fetches.includes("https://returnyoutubedislikeapi.com/votes?videoId=Z8CtXdQExek"));

  // Chunked content & resources
  const chunkReqs = [];
  const chunkScript = { ...fakeScript, id: "chunked-script", content: "", resourceNames: ["payload"], payloadRevision: 42 };
  await runInjector({
    userScripts: [chunkScript],
    nativeHandler: async (m) => {
      if (m.action === "getUserScripts") return { userScripts: [chunkScript] };
      if (m.action === "getUserScriptContentChunk" || m.action === "getUserScriptResourceChunk") {
        chunkReqs.push({ ...m });
        return { chunk: Buffer.from(m.action === "getUserScriptContentChunk" ? USER_SCRIPT_CONTENT : "resource-body").toString("base64"), totalChunks: 1, payloadRevision: 42 };
      }
      return { ok: true };
    },
  });
  const cChunk = chunkReqs.find((m) => m.action === "getUserScriptContentChunk");
  const rChunk = chunkReqs.find((m) => m.action === "getUserScriptResourceChunk");
  check("content and resource chunks carry page URL and payload revision",
    cChunk?.url === "https://example.com/page" && cChunk?.payloadRevision === 42
      && rChunk?.url === "https://example.com/page" && rChunk?.payloadRevision === 42);
}

// 2. Warm-start quarantine, Vencord seeding/reload/subdomain/tamper, rejection matrix, and local script warm start
{
  const staleSess = await runInjector({
    initialSessionValue: JSON.stringify({ savedAt: Date.now(), cacheRevision: "old-revision", scripts: [fakeScript] }),
    userScripts: [],
  });
  check("stale page sessionStorage is not restored directly", staleSess.wrappers().length === 0);

  const iosFresh = await runInjector({ cachedUserScripts: [fakeScript], documentStartCacheAllowed: false });
  const iosWrapper = iosFresh.wrappers()[0] || "";
  check("cache-disabled native response runs, validates, and seeds quarantined warm-start cache",
    iosWrapper.length > 0 && !iosWrapper.includes("const xhrBridgeId =") && !iosWrapper.includes("const portBridgeId =")
      && iosFresh.sb.__localStorageWrites.some(([k]) => k === "__wblock_warm_start_v1")
      && iosFresh.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions"));

  const largeWarm = {
    ...fakeScript, id: "vencord-like", name: "Vencord", namespace: "https://github.com/Vendicated/Vencord",
    content: "window.__warmPageExecuted = true;\n" + USER_SCRIPT_CONTENT + "\n/*" + "x".repeat(700 * 1024) + "*/",
    sourceURL: "https://raw.githubusercontent.com/Vencord/builds/main/Vencord.user.js",
    matches: ["*://*.discord.com/*"], grant: ["GM_xmlhttpRequest", "unsafeWindow"],
  };
  const seeded = await runInjector({ href: "https://discord.com/app", userScripts: [largeWarm], documentStartCacheAllowed: false });
  const seededCache = seeded.sb.__localValues.get("__wblock_warm_start_v1") || "";
  const seededPayload = seededCache ? JSON.parse(seededCache) : null;
  check("Vencord warm-start seeds bounded cache without storageSnapshot or bridge credentials",
    seededPayload?.scripts?.length === 1 && seededPayload.scripts[0].id === largeWarm.id
      && new TextEncoder().encode(seededCache).length <= 2 * 1024 * 1024
      && seededPayload.scripts.every((s) => !["storageSnapshot", "storageBridgeId", "menuBridgeId", "xhrBridgeId", "portBridgeId"].some((k) => k in s)));

  const reload = await runInjector({ href: "https://discord.com/app", userScripts: [largeWarm], documentStartCacheAllowed: false, initialLocalValue: seededCache });
  check("unchanged warm-start cache is not rewritten on next load",
    reload.sb.__sentMessages.some((m) => m.action === "getUserScripts")
      && reload.sb.__localStorageWrites.length === 0 && reload.sb.__localValues.get("__wblock_warm_start_v1") === seededCache);

  const warmVal = deferred();
  const warmReply = deferred();
  const warm = await runInjector({
    initialSessionValue: seededCache, userScripts: [], href: "https://discord.com/app", documentStartCacheAllowed: false,
    nativeHandler: (m) => m.action === "validateUserScriptExecutions" ? warmVal.promise : m.action === "getUserScripts" ? warmReply.promise : { ok: true },
  });
  const waitedBeforeVal = warm.wrappers().length === 0 && warm.sb.__sentMessages[0]?.action === "validateUserScriptExecutions";
  warmVal.resolve({ ok: true });
  await settle(20);
  const warmW = warm.wrappers()[0] || "";
  vm.runInContext(warmW, warm.sb, { filename: "warm-page.js" });
  vm.runInContext(`__fire({ type: 'wblock-gm-xhr-request', id: 'warm', bridgeId: '', url: 'https://queued.example/' });`, warm.sb);
  await settle();
  const queuedBlocked = !warm.sb.__sentMessages.some((m) => m.action === "gmXmlhttpRequest");
  warmReply.resolve({ userScripts: [largeWarm], documentStartCacheAllowed: false });
  await settle(20);
  check("warm-start validates before executing once on root host with quarantined bridges and no XHR promotion",
    waitedBeforeVal && warmW.length > 700 * 1024 && warm.sb.__warmPageExecuted === true
      && warm.wrappers().length === 1 && !warmW.includes("const xhrBridgeId =") && !warmW.includes("const portBridgeId =") && queuedBlocked
      && !warm.sb.__sentMessages.some((m) => m.action === "gmXmlhttpRequest" && m.url === "https://queued.example/"));

  const subReply = deferred();
  const sub = await runInjector({
    initialSessionValue: seededCache, userScripts: [], href: "https://canary.discord.com/channels/1/2", documentStartCacheAllowed: false,
    nativeHandler: (m) => (m.action === "getUserScripts" ? subReply.promise : { ok: true }),
  });
  check("official Discord wildcard warm-starts on subdomains", (sub.wrappers()[0] || "").length > 700 * 1024);
  subReply.resolve({ userScripts: [], documentStartCacheAllowed: false });

  const tampReply = deferred();
  const tamp = await runInjector({
    initialSessionValue: warmCache([{ ...largeWarm, resourceContents: { unexpected: "forged" } }]),
    userScripts: [], href: "https://discord.com/app", documentStartCacheAllowed: false,
    nativeHandler: (m) => (m.action === "getUserScripts" ? tampReply.promise : { ok: true }),
  });
  const tampTok = ((tamp.wrappers()[0] || "").match(/const xhrBridgeId = '([^']*)';/) || [])[1] || "";
  vm.runInContext(`__fire({ type: 'wblock-gm-xhr-request', id: 'tamp', bridgeId: ${JSON.stringify(tampTok)}, url: 'https://tampered.example/' });`, tamp.sb);
  tampReply.resolve({ userScripts: [largeWarm], documentStartCacheAllowed: false });
  await settle(20);
  check("tampered warm-start descriptor never receives XHR authority",
    !tamp.sb.__sentMessages.some((m) => m.action === "gmXmlhttpRequest" && m.url === "https://tampered.example/"));

  for (const [label, patch, savedAt] of [
    ["expired", {}, Date.now() - 31 * 60 * 1000],
    ["oversized", { content: "x".repeat(2 * 1024 * 1024 + 1) }],
    ["disabled host", { disabledHosts: ["discord.com"] }],
    ["empty selected sites", { allowedHosts: [] }],
    ["unselected site", { allowedHosts: ["other.example"] }],
    ["lookalike site", { allowedHosts: ["cord.com"] }],
    ["resource privileged", { resourceNames: ["payload"] }],
    ["storage snapshot", { storageSnapshot: { secret: "x" } }],
    ["forged bridge", { portBridgeId: "x" }],
  ]) {
    const r = await runInjector({ initialSessionValue: warmCache([{ ...largeWarm, ...patch }], savedAt), userScripts: [], href: "https://discord.com/app", documentStartCacheAllowed: false });
    check(`${label} warm-start cache is rejected`, r.wrappers().length === 0);
  }

  for (const cached of [largeWarm, { ...largeWarm, allowedHosts: ["discord.com"] }]) {
    const r = await runInjector({
      initialSessionValue: warmCache([cached]), userScripts: [], href: "https://discord.com/app", documentStartCacheAllowed: false,
      nativeHandler: (m) => (m.action === "validateUserScriptExecutions" ? { ok: false, error: "userscript-state-changed" } : new Promise(() => {})),
    });
    check("new native restriction blocks stale unrestricted or allowed warm-start cache", r.wrappers().length === 0);
  }

  // Local script warm-start + lease renewal
  const localScript = { ...fakeScript, id: "local-gtm-dummy", name: "GTM Dummy", content: "window.__localWarmExecuted = true;", sourceURL: "", isLocal: true, grant: [] };
  const localSeed = await runInjector({ userScripts: [localScript] });
  const localCache = localSeed.sb.__localValues.get("__wblock_warm_start_v1") || "";
  const localWarm = await runInjector({ initialSessionValue: localCache, userScripts: [localScript], nativeHandler: holdGet });
  vm.runInContext(localWarm.wrappers()[0] || "", localWarm.sb);
  check("local page-world script seeds, validates, and warm-starts",
    JSON.parse(localCache).scripts.some((s) => s.id === localScript.id)
      && localWarm.sb.__localWarmExecuted === true && localWarm.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions"));

  const repeat = await runInjector({ userScripts: [localScript], initialLocalValue: localCache });
  const staleLease = await runInjector({ userScripts: [localScript], initialLocalValue: localCache.replace(/"savedAt":\d+/, `"savedAt":${Date.now() - 61000}`) });
  const changedLease = await runInjector({ userScripts: [{ ...localScript, content: "void 0;" }], initialLocalValue: localCache });
  const emptyLease = await runInjector({ userScripts: [], initialLocalValue: localCache });
  check("warm-start lease skips <1m rewrite, renews after 1m, rewrites on change, and clears on empty",
    repeat.sb.__localStorageWrites.length === 0 && staleLease.sb.__localStorageWrites.length === 1
      && changedLease.sb.__localValues.get("__wblock_warm_start_v1").includes("void 0;")
      && !emptyLease.sb.__localValues.has("__wblock_warm_start_v1") && emptyLease.sb.__localStorageWrites.length === 0);
}

// 3. Dark Reader content-world warm path & cached userstyles digest validation
{
  const drContent = "globalThis.__darkReaderContentExecuted = true;";
  const drDigest = await sha256Hex(drContent);
  const drScript = {
    ...fakeScript, id: "dark-reader-content", name: "Dark Reader", content: drContent,
    sourceURL: "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/dark-reader/dist/dark-reader.user.js",
    injectInto: "content", grant: ["GM_xmlhttpRequest"], contentDigest: drDigest,
  };
  const setDarkMedia = (sb) => { sb.matchMedia = () => ({ matches: true }); };
  for (const [label, mutated] of [
    ["malformed digest", { ...drScript, contentDigest: "" }],
    ["tampered bytes", { ...drScript, content: "globalThis.__darkReaderTamperedExecuted = true;" }],
  ]) {
    const r = await runInjector({ initialSessionValue: warmCache([mutated]), userScripts: [], documentStartCacheAllowed: false, nativeHandler: holdGet });
    check(`Dark Reader ${label} rejected before native validation`,
      !r.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions") && r.sb.__darkReaderTamperedExecuted !== true);
  }

  const stored = await runInjector({ userScripts: [{ ...drScript, grant: [...drScript.grant, "GM_getValue", "GM_registerMenuCommand"], storageSnapshot: { "force:private.test": "true" } }] });
  const hint = stored.sb.__localValues.get("__wblock_warm_start_v1") || "";
  const guarded = await runInjector({ initialLocalValue: hint, userScripts: [], nativeHandler: holdGet }, setDarkMedia);
  check("Dark Reader with site overrides caches only a paint hint and waits for native settings",
    guarded.sb.document.head.children.some((c) => c.textContent.includes("#181a1b"))
      && !hint.includes("private.test") && !hint.includes(drContent)
      && !guarded.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions"));

  const drVal = deferred();
  const dr = await runInjector({
    initialSessionValue: warmCache([drScript]), userScripts: [], documentStartCacheAllowed: false,
    nativeHandler: (m) => m.action === "validateUserScriptExecutions" ? drVal.promise : holdGet(m),
  }, setDarkMedia);
  const guard = dr.sb.document.head.children.find((c) => c.textContent.includes("#181a1b"));
  const beforeOk = !!guard?.parentNode && dr.sb.__sentMessages[0]?.action === "validateUserScriptExecutions"
    && dr.sb.__sentMessages[1]?.action === "getUserScripts"
    && dr.sb.__sentMessages[0]?.scripts?.[0]?.contentDigest === drDigest && dr.sb.__darkReaderContentExecuted !== true;
  drVal.resolve({ ok: true }); await settle(25);
  check("Dark Reader paints guard, validates exact digest, runs once, removes guard, and keeps XHR locked",
    beforeOk && dr.sb.__darkReaderContentExecuted === true && guard.parentNode === null && !dr.sb.__sentMessages.some((m) => m.action === "gmXmlhttpRequest"));

  const rejVal = deferred();
  const rej = await runInjector({
    initialSessionValue: warmCache([drScript]), userScripts: [], documentStartCacheAllowed: false,
    nativeHandler: (m) => m.action === "validateUserScriptExecutions" ? rejVal.promise : m.action === "getUserScripts" ? { userScripts: [] } : new Promise(() => {}),
  }, setDarkMedia);
  rejVal.resolve({ ok: false, error: "userscript-integrity-mismatch" }); await settle(20);
  check("Dark Reader digest rejection blocks execution and clears guard",
    rej.sb.__darkReaderContentExecuted !== true && !rej.sb.document.head.children.some((c) => c.textContent.includes("#181a1b") && c.parentNode));

  const invVal = deferred();
  const inv = await runInjector({
    initialSessionValue: warmCache([drScript]), userScripts: [], documentStartCacheAllowed: false,
    nativeHandler: (m) => (m.action === "validateUserScriptExecutions" ? invVal.promise : new Promise(() => {})),
  });
  await inv.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
  invVal.resolve({ ok: true }); await settle(20);
  check("invalidation blocks older successful Dark Reader validation", inv.sb.__darkReaderContentExecuted !== true);

  // Cached userstyles
  const styleCSS = "html { background: #000 !important; }", styleDigest = await sha256Hex(styleCSS);
  const cachedStyle = {
    ...fakeScript, id: "user-style-1", name: "Dark Example", kind: "style", content: styleCSS,
    sourceURL: "https://styles.test/dark.user.css", injectInto: "content", contentDigest: styleDigest,
  };
  const styleEls = (sb) => sb.document.head.children.filter((c) => c.tagName === "STYLE" && c.parentNode);
  const runStyle = (script, val) => runInjector({
    initialSessionValue: warmCache([script]), userScripts: [], documentStartCacheAllowed: false,
    nativeHandler: (m) => (val && m.action === "validateUserScriptExecutions" ? val.promise : new Promise(() => {})),
  });
  const stVal = deferred(), stRejVal = deferred();
  const stOk = await runStyle(cachedStyle, stVal);
  const stBefore = styleEls(stOk.sb).length === 0 && stOk.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions" && m.scripts?.[0]?.contentDigest === styleDigest);
  stVal.resolve({ ok: true }); await settle(25);
  const stRej = await runStyle(cachedStyle, stRejVal);
  stRejVal.resolve({ ok: false, error: "userscript-integrity-mismatch" }); await settle(20);
  const stNoDig = await runStyle({ ...cachedStyle, contentDigest: undefined }, null);
  check("cached userstyles require permission + digest validation and reject missing/failed digests",
    stBefore && styleEls(stOk.sb).length === 1 && styleEls(stRej.sb).length === 0 && styleEls(stNoDig.sb).length === 0);
}

// 4. Authoritative dedup, BFCache pagehide/pageshow lifecycle matrix, generation invalidation race, parallel validation
{
  const auth = await runInjector();
  const countBefore = auth.wrappers().length;
  await auth.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
  await settle(20);
  check("authoritative descriptor injects once and invalidation does not hot-run duplicate",
    auth.wrappers().length === 1 && auth.wrappers().length === countBefore);

  // BFCache pagehide/pageshow matrix
  let bfOk = true;
  for (const stage of ["metadata", "payload", "validation"]) {
    for (const [persisted, restoreBefore] of [[false, false], [true, false], [true, true]]) {
      const held = deferred();
      let intercepted = false;
      const content = "window.__lateRuns = (window.__lateRuns || 0) + 1;";
      const script = { ...fakeScript, injectInto: "content", content: stage === "payload" ? "" : content };
      const chunk = { chunk: Buffer.from(content).toString("base64"), totalChunks: 1, payloadRevision: 0 };
      const reply = { userScripts: [script] };
      const target = { metadata: "getUserScripts", payload: "getUserScriptContentChunk", validation: "validateUserScriptExecutions" }[stage];
      const { sb } = await runInjector({
        userScripts: [],
        nativeHandler: (m) => {
          const res = m.action === "getUserScripts" ? reply : m.action === "getUserScriptContentChunk" ? chunk : { ok: true };
          if (!intercepted && m.action === target) { intercepted = true; return held.promise; }
          return res;
        },
      });
      if (!intercepted) bfOk = false;
      sb.__dispatchWindowEvent("pagehide", { persisted, isTrusted: true });
      if (restoreBefore) {
        sb.__dispatchWindowEvent("pageshow", { persisted: true, isTrusted: true });
        await settle(20);
        if (sb.__lateRuns !== 1) bfOk = false;
      }
      held.resolve(stage === "metadata" ? reply : stage === "payload" ? chunk : { ok: true });
      await settle(20);
      if (restoreBefore ? (sb.__lateRuns !== 1 || sb.__runtimeListeners.size !== 1) : (!!sb.__lateRuns || sb.__runtimeListeners.size !== 0)) bfOk = false;
      if (persisted) {
        if (!restoreBefore) { sb.__dispatchWindowEvent("pageshow", { persisted: true, isTrusted: true }); await settle(20); }
        if (sb.__lateRuns !== 1) bfOk = false;
        // Forged (untrusted) pagehide must not drop listeners or invalidate state.
        sb.__dispatchWindowEvent("pagehide", { persisted: true, isTrusted: false });
        if (sb.__runtimeListeners.size !== 1) bfOk = false;
        sb.__dispatchWindowEvent("pagehide", { persisted: true, isTrusted: true });
        if (sb.__runtimeListeners.size !== 0) bfOk = false;
        sb.__dispatchWindowEvent("pageshow", { persisted: true, isTrusted: true });
        await settle(20);
        if (sb.__lateRuns !== 1 || sb.__runtimeListeners.size !== 1) bfOk = false;
        sb.__dispatchWindowEvent("pagehide", { persisted: false, isTrusted: true });
      }
    }
  }
  check("BFCache pagehide/pageshow matrix (metadata/payload/validation) prevents late execution & duplicate listeners", bfOk);

  // Generation invalidation race
  const oldReply = deferred();
  const newReply = deferred();
  let freshCount = 0;
  const race = await runInjector({
    userScripts: [],
    nativeHandler: (m) => (m.action === "getUserScripts" ? (++freshCount === 1 ? oldReply.promise : newReply.promise) : { ok: true }),
  });
  const count1 = freshCount;
  await race.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
  const count2 = freshCount;
  oldReply.resolve({ userScripts: [{ ...fakeScript, content: "window.__staleAfterClear = true;" }] });
  await settle();
  newReply.resolve({ userScripts: [{ ...fakeScript, content: "window.__authAfterClear = true;" }] });
  await settle(20);
  check("invalidation generation race drops stale reply and runs authoritative reply once",
    count1 === 1 && count2 === 2
      && !race.wrappers().some((w) => w.includes("__staleAfterClear"))
      && race.wrappers().filter((w) => w.includes("__authAfterClear")).length === 1);

  // Parallel validation preserves native order (#537)
  const parScripts = [
    { ...fakeScript, id: "parallel-1", name: "Parallel One", content: "window.__parallelOne = true;" },
    { ...fakeScript, id: "parallel-2", name: "Parallel Two", content: "window.__parallelTwo = true;" },
  ];
  const heldVals = [];
  const par = await runInjector({
    userScripts: parScripts,
    nativeHandler: (m) => {
      if (m.action === "getUserScripts") return { userScripts: JSON.parse(JSON.stringify(parScripts)), documentStartCacheAllowed: true, cacheRevision };
      if (m.action === "validateUserScriptExecutions") return new Promise((resolve) => heldVals.push(resolve));
      return { ok: true };
    },
  });
  const dispatchedBatched = heldVals.length === 2 && par.sb.__sentMessages.filter((m) => m.action === "validateUserScriptExecutions").length === 1 && par.wrappers().length === 0;
  for (const r of [...heldVals].reverse()) r({ ok: true });
  await settle(20);
  check("parallel validation dispatches concurrently and preserves native execution order (#537)",
    dispatchedBatched && par.wrappers().length === 2
      && par.wrappers()[0].includes("__parallelOne") && par.wrappers()[1].includes("__parallelTwo"));
}

// 5. Privileged isolated GM, Tube Cleaner, AdGuard Popup Blocker, unsafeWindow, readiness, combined startup
{
  // Privileged isolated GM (with pull-based stream read, no push port leak)
  const priv = { ...fakeScript, id: "private-gm", grant: ["GM_xmlhttpRequest", "GM_setValue"], content: USER_SCRIPT_CONTENT + "\nGM_setValue('private-key', { saved: true });" };
  let streamReads = 0;
  const pRun = await runInjector({
    userScripts: [priv],
    nativeHandler: (msg) => {
      if (msg.action === "getUserScripts") return { userScripts: [JSON.parse(JSON.stringify(priv))], documentStartCacheAllowed: true, cacheRevision };
      if (msg.action === "gmXmlhttpRequest") return { streamId: "stream-1", status: 200, statusText: "OK", responseHeaders: "", finalUrl: msg.url };
      if (msg.action === "gmXmlhttpRequestStreamRead" && msg.streamId === "stream-1") {
        streamReads += 1;
        return streamReads === 1 ? { done: false, messages: ["NATIVE"], responseLength: 6 } : { done: true, messages: ["[DONE]"], responseLength: 6 };
      }
      return { ok: true };
    },
  });
  const pXhr = pRun.sb.__sentMessages.find((m) => m.action === "gmXmlhttpRequest");
  const beforeReplay = pRun.sb.__sentMessages.length;
  pRun.sb.__replay = { type: "wblock-gm-xhr-request", bridgeId: pXhr?.portName?.split("::")[0], scriptId: priv.id, url: "https://replay.example/", id: "replayed" };
  vm.runInContext(`
    __fire(__replay);
    __fire({ type: 'wblock-gm-storage-set', bridgeId: 'obs', scriptId: 'private-gm', key: 'private-key', rawValue: 'false', requestId: 'f' });
    __fire({ type: 'wblock:gm-port-message', portName: ${JSON.stringify(pXhr?.portName)}, message: 'FORGED' });
  `, pRun.sb);
  await settle();
  const replayBlocked = pRun.sb.__sentMessages.length === beforeReplay && !pRun.sb.__portMessages?.includes("FORGED");
  check("privileged scripts stay isolated, ignore forged page events, and pull native streams",
    pRun.wrappers().length === 0 && pXhr?.scriptId === priv.id
      && pRun.sb.__sentMessages.some((m) => m.action === "setUserScriptStorageValue" && m.key === "private-key")
      && replayBlocked && pRun.sb.__portMessages?.includes("NATIVE"));

  // Tube Cleaner bounded preferences (with fakeTimers for 300ms quality debounce)
  const modes = Object.fromEntries(["sponsor", "selfpromo", "interaction", "intro", "outro", "preview", "filler", "music_offtopic"].map((k) => [k, "off"]));
  const prefs = { enabled: true, showNotice: true, minimumDuration: 0, modes, excludedChannels: [] };
  const tube = {
    ...fakeScript, id: "official-tube",
    sourceURL: "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js",
    matches: ["https://*.youtube.com/*"], grant: ["GM_getValue", "GM_setValue"],
    storageSnapshot: { "wblock.tubeCleaner.sponsorBlock": JSON.stringify(prefs), "wblock.tubeCleaner.quality": JSON.stringify("hd1080"), secret: "must-not-reach-page" },
    content: "window.__tubeHooks = true;",
  };
  for (const grants of [["GM.getValue", "GM.setValue", "GM.info", "unsafeWindow"], ["GM_getValue", "GM_setValue", "GM_info", "none"]]) {
    const r = await runInjector({ href: "https://www.youtube.com/watch?v=abc", userScripts: [{ ...tube, grant: grants }] });
    check(`safe Tube grant aliases retain page hooks (${grants.join(",")})`, r.wrappers().some((w) => w.includes("__tubeHooks")));
  }
  const privTube = await runInjector({ href: "https://www.youtube.com/watch?v=abc", userScripts: [{ ...tube, grant: [...tube.grant, "GM_xmlhttpRequest"] }] });
  check("Tube cannot add GM_xmlhttpRequest while retaining page execution", privTube.wrappers().length === 0 && privTube.sb.__tubeHooks === true);

  const tubeRun = await runInjector({ href: "https://www.youtube.com/watch?v=abc", userScripts: [tube], fakeTimers: true });
  const tubeW = tubeRun.wrappers()[0] || "";
  tubeRun.sb.__prefs = prefs;
  vm.runInContext(`
    __fire({ type: 'wblock:tube-preferences', settings: __prefs, scriptId: 'victim', key: 'arbitrary' });
    __fire({ type: 'wblock:tube-preferences', settings: { ...__prefs, userID: 'private' } });
    __fire({ type: 'wblock:tube-preferences', settings: { ...__prefs, minimumDuration: Infinity } });
  `, tubeRun.sb);
  await settle();
  vm.runInContext(`__fire({ type: 'wblock:tube-preferences', quality: 'hd720', scriptId: 'victim', key: 'arbitrary' });`, tubeRun.sb);
  await tubeRun.sb.__timers.advance(350);
  vm.runInContext(`__fire({ type: 'wblock:tube-preferences', quality: 'arbitrary-value' }); __fire({ type: 'wblock:tube-preferences', quality: 123 });`, tubeRun.sb);
  await tubeRun.sb.__timers.advance(350);
  await tubeRun.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
  vm.runInContext(`__fire({ type: 'wblock-gm-storage-delete', key: 'wblock.tubeCleaner.sponsorBlock', requestId: 'del', bridgeId: 'known' });`, tubeRun.sb);
  await settle();
  const tWrites = tubeRun.sb.__sentMessages.filter((m) => m.action === "setUserScriptStorageValue");
  check("Tube Cleaner keeps bounded preference snapshot, fixed keys, and rejects invalid/delete writes",
    tubeW.includes("__tubeHooks") && tubeW.includes("hd1080") && !tubeW.includes("must-not-reach-page")
      && tWrites.length === 2
      && tWrites[0].scriptId === tube.id && tWrites[0].key === "wblock.tubeCleaner.sponsorBlock"
      && tWrites[1].scriptId === tube.id && tWrites[1].key === "wblock.tubeCleaner.quality" && JSON.parse(tWrites[1].rawValue) === "hd720"
      && !tubeRun.sb.__sentMessages.some((m) => m.action === "deleteUserScriptStorageValue"));

  // Live feature updates reach already-injected page scripts without re-injecting.
  let liveFeatures = { pictureInPicture: true };
  const liveTube = await runInjector({
    href: "https://www.youtube.com/watch?v=live",
    nativeHandler: (msg) => {
      if (msg.action === "getUserScripts") return { userScripts: [{ ...tube, runtimeFeatures: liveFeatures }] };
      return { ok: true };
    },
  });
  const liveEl = liveTube.sb.document.head.children.find((el) => el.getAttribute("data-userscript") === tube.name);
  const receivedFeatures = [];
  liveEl?.addEventListener("wblock-features-update", (ev) => receivedFeatures.push(JSON.parse(ev.detail)));
  liveFeatures = { pictureInPicture: false };
  await liveTube.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" });
  await settle(20);
  check("live runtimeFeatures update dispatches to already-injected script without double injection",
    liveTube.wrappers().length === 1 && receivedFeatures.length === 1 && receivedFeatures[0].pictureInPicture === false);

  // AdGuard Popup Blocker bounded list storage + window.open bypass + options fallback
  const popupBlocker = {
    ...fakeScript, id: "official-popup-blocker",
    sourceURL: "https://userscripts.adtidy.org/release/popup-blocker/2.5/popupblocker.user.js",
    matches: ["https://*/*"], grant: ["GM_getValue", "GM_setValue", "GM_deleteValue", "GM_listValues", "GM_getResourceURL", "unsafeWindow"],
    storageSnapshot: { allowed: JSON.stringify("other.com"), silenced: JSON.stringify(""), "#id": JSON.stringify("abc123"), secret: "must-not-reach-page" },
    content: "window.__popupHooks = true;",
  };
  const pbPage = await runInjector({ href: "https://ads.test/page", userScripts: [popupBlocker], fakeTimers: true });
  const pbBeta = await runInjector({ href: "https://ads.test/page", userScripts: [{ ...popupBlocker, id: "official-pb-beta", sourceURL: "https://userscripts.adtidy.org/beta/popup-blocker/2.5/popupblocker.user.js" }] });
  const pbFake = await runInjector({ href: "https://ads.test/page", userScripts: [{ ...popupBlocker, sourceURL: "https://evil.test/popupblocker.user.js", name: "AdGuard Popup Blocker" }] });
  vm.runInContext(`__fire({ type: 'wblock:popup-blocker-storage', key: 'allowed', rawValue: JSON.stringify('evil-ads.test,ads.test') });`, pbPage.sb);
  await settle();
  vm.runInContext(`
    __fire({ type: 'wblock:popup-blocker-storage', key: 'secret', rawValue: '"x"' });
    __fire({ type: 'wblock:popup-blocker-storage', key: '#id', rawValue: '"replaced"' });
    __fire({ type: 'wblock:popup-blocker-storage', key: 'ver', rawValue: '"1"' });
  `, pbPage.sb);
  await pbPage.sb.__timers.advance(350);
  const pbOpts = await runInjector({ href: "https://popupblocker.adguard.com/options.html", userScripts: [popupBlocker] });
  vm.runInContext(`__fire({ type: 'wblock:popup-blocker-storage', key: 'silenced', rawValue: JSON.stringify('a.test,B.test') });`, pbOpts.sb);
  await settle();
  const pbHostWrites = pbPage.sb.__sentMessages.filter((m) => m.action === "setPopupBlockerHost");
  const pbOptsWrites = pbOpts.sb.__sentMessages.filter((m) => m.action === "setUserScriptStorageValue");
  const pbPageWrapper = pbPage.wrappers()[0] || "";
  check("AdGuard Popup Blocker release/beta run in page with host-scoped snapshot/writes while lookalikes stay isolated",
    pbPageWrapper.includes("__popupHooks")
      && !pbPageWrapper.includes("other.com") && !pbPageWrapper.includes("abc123") && !pbPageWrapper.includes("must-not-reach-page")
      && !pbPageWrapper.includes("official-popup-blocker")
      && (pbBeta.wrappers()[0] || "").includes("__popupHooks") && pbFake.wrappers().length === 0 && pbFake.sb.__popupHooks === true
      && pbHostWrites.length === 1 && pbHostWrites[0].key === "allowed" && pbHostWrites[0].listed === true
      && pbOptsWrites.length === 1 && JSON.parse(pbOptsWrites[0].rawValue) === "a.test,b.test");

  // Popup Blocker window.open trap bypass & options fallback
  const pbOpenScript = {
    ...popupBlocker,
    content: `
      window.__popupHooks = true;
      unsafeWindow.open = function() { window.__blocked = (window.__blocked || 0) + 1; return { mocked: true }; };
      window.__openOptions = () => window.open('https://popupblocker.adguard.com/release/v1/options.html', '__popupBlocker_options_page__');
      window.__showPopup = () => window.open('https://dest.test/page', '_blank');
    `,
  };
  const pbOpen = await runInjector({ href: "https://ads.test/page", userScripts: [pbOpenScript] });
  const nativeCalls = [];
  const posted = [];
  let nativeRet = { opened: true };
  const openEnv = {
    location: { protocol: "https:", hostname: "ads.test", pathname: "/page", href: "https://ads.test/page" },
    open: (url, target) => { nativeCalls.push({ url, target }); return nativeRet; },
    postMessage: (d) => posted.push(d),
    addEventListener() {}, removeEventListener() {},
    document: { currentScript: null },
    console, setTimeout, clearTimeout, URL, Promise, Proxy, Reflect, Set, Map, JSON, Object, Array, String, Number, Error,
  };
  openEnv.window = openEnv.globalThis = openEnv.self = openEnv;
  vm.createContext(openEnv);
  vm.runInContext(pbOpen.wrappers()[0], openEnv);
  const pageBlocked = openEnv.open("https://ad-popup.test/", "_blank");
  const optRes = openEnv.__openOptions();
  const showRes = openEnv.__showPopup();
  nativeRet = null;
  openEnv.__openOptions();
  vm.runInContext(`
    __fire({ type: 'wblock:popup-blocker-open-options', url: 'https://evil.test/options.html' });
    __fire({ type: 'wblock:popup-blocker-open-options', url: 'https://popupblocker.adguard.com/release/v1/options.html' });
  `, pbOpen.sb);
  await settle();
  check("Popup Blocker bypasses own window.open trap and forwards only official options URL fallback",
    pageBlocked?.mocked === true && openEnv.__blocked === 1
      && optRes?.opened === true && showRes?.opened === true && nativeCalls.length === 3
      && posted.length === 1 && posted[0].type === "wblock:popup-blocker-open-options"
      && pbOpen.sb.__sentMessages.filter((m) => m.action === "wblock:popupBlocker:openOptions").length === 1
      && pbOpen.sb.__sentMessages.find((m) => m.action === "wblock:popupBlocker:openOptions")?.url === "https://popupblocker.adguard.com/release/v1/options.html");

  // unsafeWindow grant feature-detection
  for (const [grants, expected] of [[["GM.setValue", "GM_getValue"], "undefined"], [["GM.setValue", "unsafeWindow"], "object"]]) {
    const { sb } = await runInjector({
      userScripts: [{ ...fakeScript, id: `uw-${expected}`, injectInto: "content", grant: grants, content: "window.__uwType = typeof unsafeWindow; window.__uwOnGM = GM.unsafeWindow !== undefined;" }],
    });
    check(`content-context unsafeWindow follows grant (${grants.join(",")})`,
      sb.__uwType === expected && sb.__uwOnGM === (expected === "object") && !("unsafeWindow" in sb));
  }

  // Empty frame lazy bridges
  let dynScripts = [];
  let obsCount = 0;
  const listeners0 = windowMessageListeners.length;
  const empty = await runInjector({
    href: "https://example.com/empty", readyState: "loading",
    nativeHandler: async (m) => (m.action === "getUserScripts" ? { userScripts: dynScripts } : { ok: true }),
  }, (sb) => { sb.MutationObserver = class { observe() { obsCount += 1; } disconnect() {} }; });
  const lazyOk = obsCount === 0 && !empty.sb.__wBlockMenuCommandBridge && windowMessageListeners.length === listeners0;
  await empty.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" }); await settle();
  const invEmptyOk = empty.sb.__sentMessages.filter((m) => m.action === "getUserScripts").length === 2;
  empty.sb.document.readyState = "complete"; empty.sb.document.body = makeFakeElement("body");
  dynScripts = [{ ...fakeScript, id: "later-script", content: "window.__laterScript = true;" }];
  await empty.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" }); await settle();
  const installedOnce = !!empty.sb.__wBlockMenuCommandBridge && windowMessageListeners.length === listeners0 + 1;
  await empty.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" }); await settle();
  check("empty frames defer bridges, allow invalidation, and install bridges once when enabled",
    lazyOk && invEmptyOk && installedOnce && windowMessageListeners.length === listeners0 + 1);

  // Readiness phases: document-start, document-body, document-idle (late load & requestIdleCallback), no bridges before exec
  for (const runAt of ["document-start", "document-body"]) {
    const observers = [];
    const { sb } = await runInjector({
      readyState: "loading",
      userScripts: [{ ...fakeScript, runAt, injectInto: "content", content: "window.__phaseRuns = (window.__phaseRuns || 0) + 1;" }],
    }, (s) => { s.MutationObserver = class { constructor(cb) { this.cb = cb; } observe() { observers.push(this); } disconnect() { this.disconnected = true; } }; });
    const preOk = observers.length === (runAt === "document-body" ? 1 : 0) && (sb.__phaseRuns || 0) === (runAt === "document-start" ? 1 : 0);
    sb.document.body = makeFakeElement("body");
    for (const o of observers) o.cb();
    await settle();
    check(`${runAt} observes only when needed and executes once`, preOk && sb.__phaseRuns === 1 && observers.every((o) => o.disconnected));
  }

  const loads = [];
  const idleLate = await runInjector({
    readyState: "interactive",
    userScripts: [{ ...fakeScript, runAt: "document-idle", injectInto: "content", content: "window.__idleRuns = (window.__idleRuns || 0) + 1;" }],
  }, (s) => { const add = s.addEventListener; s.addEventListener = (t, cb) => { if (t === "load") loads.push(cb); add(t, cb); }; });
  const waitedLoad = !idleLate.sb.__idleRuns;
  idleLate.sb.document.readyState = "complete";
  for (const cb of loads) cb();
  await settle();
  check("document-idle waits for load after DOMContentLoaded", waitedLoad && idleLate.sb.__idleRuns === 1);

  for (const kind of ["script", "style"]) {
    const { sb } = await runInjector({
      readyState: "loading",
      userScripts: [{ ...fakeScript, kind, runAt: kind === "script" ? "document-end" : "document-start", content: kind === "style" ? ".ad{display:none}" : "window.__end=1;" }],
    });
    check(`${kind} avoids GM bridges before executable code runs`, !sb.__wBlockMenuCommandBridge);
  }

  const idleQueue = [];
  const idleRic = await runInjector({
    userScripts: [{ ...fakeScript, runAt: "document-idle", injectInto: "content", content: "window.__idleRuns = (window.__idleRuns || 0) + 1;" }],
  }, (s) => { s.requestIdleCallback = (cb, opts) => idleQueue.push({ cb, opts }); });
  const queuedRic = !idleRic.sb.__idleRuns && idleQueue.length === 1 && idleQueue[0].opts.timeout === 1000;
  idleQueue[0]?.cb(); await settle();
  check("document-idle yields to requestIdleCallback with 1000ms timeout and runs once", queuedRic && idleRic.sb.__idleRuns === 1);

  // Combined startup handoff
  const comb = await runInjector({ userScripts: [] }, (s) => { s.__wblockFrameInitialization = Promise.resolve({ userScripts: [fakeScript] }); });
  const combOk = !comb.sb.__sentMessages.some((m) => m.action === "getUserScripts")
    && comb.sb.__sentMessages.some((m) => m.action === "validateUserScriptExecutions")
    && !comb.sb.__wblockFrameInitialization;
  await comb.sb.__onMessage({ type: "wblock:clearDocumentStartSessionCache" }); await settle();
  check("combined startup avoids separate lookup, retains validation, and invalidates cleanly",
    combOk && comb.sb.__sentMessages.some((m) => m.action === "getUserScripts"));
}

// 6. Cold-start revision mismatch, changed list retries, and profile switch unanswered retries
{
  const hideShorts = {
    id: "hide-shorts", name: "Hide Shorts", content: "window.__hideShortsRuns = (window.__hideShortsRuns || 0) + 1;",
    sourceURL: "https://scripts.test/hide-shorts.user.js", isLocal: false, matches: ["https://www.youtube.com/*"],
    grant: ["none"], injectInto: "page", runAt: "document-start", isEnabled: true,
  };
  const loadColdPage = ({ cachedRevision, hostRevision, staleReplies = 0, unanswered = 0, cachedAt = Date.now() }) => {
    const injected = [];
    const sent = [];
    const validations = [];
    const sb = makeUserscriptSandbox({
      href: "https://www.youtube.com/", readyState: "loading", fakeTimers: true, batchValidation: true,
      initialLocalValue: cachedRevision === null ? null : JSON.stringify({ version: 1, savedAt: cachedAt, scripts: [{ ...hideShorts, payloadRevision: cachedRevision }] }),
      nativeHandler: (m) => {
        sent.push(m.action);
        if (unanswered-- > 0) return Promise.resolve(undefined);
        if (m.action === "getUserScripts") {
          return Promise.resolve({ userScripts: [{ ...hideShorts, payloadRevision: staleReplies-- > 0 ? hostRevision - 1 : hostRevision }] });
        }
        if (m.action === "validateUserScriptExecutions") {
          return new Promise((resolve) => validations.push(() => resolve({
            results: m.scripts.map((s) => (s.payloadRevision === hostRevision ? { ok: true } : { ok: false, error: "userscript-state-changed" })),
          })));
        }
        return Promise.resolve({ ok: true });
      },
    });
    const origAppend = sb.document.documentElement.appendChild;
    const trackAppend = (c) => {
      if (c.attributes?.["data-userscript"]) injected.push(c.attributes["data-userscript"]);
      return origAppend(c);
    };
    sb.document.documentElement.appendChild = trackAppend;
    sb.document.head.appendChild = trackAppend;
    vm.createContext(sb);
    vm.runInContext(source, sb, { filename: "userscript-injector.js" });
    const cachedRevs = () => JSON.parse(sb.localStorage.getItem("__wblock_warm_start_v1") || '{"scripts":[]}').scripts.map((s) => s.payloadRevision);
    const finish = async (advanceMs = 0) => {
      await settle(15);
      if (advanceMs) await sb.__timers.advance(advanceMs);
      for (let r = 0; r < 5; r += 1) {
        await settle(15);
        while (validations.length) validations.shift()();
      }
      await settle(15);
    };
    return { injected, sent, cachedRevs, finish, requests: () => sent.filter((a) => a === "getUserScripts").length };
  };

  const cold = loadColdPage({ cachedRevision: 7, hostRevision: 1 });
  await settle(15);
  const coldPre = cold.sent[0] === "validateUserScriptExecutions" && cold.injected.length === 0 && cold.sent.includes("getUserScripts");
  await cold.finish();
  check("cold start rejects stale cached copy, runs authoritative script once, and updates cache revision",
    coldPre && cold.injected.length === 1 && cold.cachedRevs().join() === "1");

  const warm = loadColdPage({ cachedRevision: 1, hostRevision: 1 });
  await warm.finish();
  check("warm start runs validated cached copy once without extra requests", warm.injected.length === 1 && warm.requests() === 1);

  const changed = loadColdPage({ cachedRevision: null, hostRevision: 2, staleReplies: 1 });
  await changed.finish();
  const rejecting = loadColdPage({ cachedRevision: null, hostRevision: 2, staleReplies: Infinity });
  await rejecting.finish();
  check("changed list retries once on stale reply and stops after second rejection",
    changed.requests() === 2 && changed.injected.length === 1 && rejecting.requests() === 2 && rejecting.injected.length === 0);

  const switched = loadColdPage({ cachedRevision: null, hostRevision: 1, unanswered: 1 });
  await switched.finish(500);
  const switchedWarm = loadColdPage({ cachedRevision: 1, hostRevision: 1, unanswered: 2, cachedAt: Date.now() - 20 * 60 * 1000 });
  await switchedWarm.finish(500);
  check("profile switch retries unanswered requests and preserves warm cache",
    switched.requests() === 2 && switched.injected.length === 1
      && switchedWarm.requests() === 2 && switchedWarm.injected.length === 1 && switchedWarm.cachedRevs().join() === "1");
}

// Binary GM_xmlhttpRequest request bodies serialize as bodyBase64 (#1244)
{
  const binaryScript = {
    ...fakeScript, id: "binary-xhr-script", name: "Binary XHR", isLocal: true, grant: ["GM_xmlhttpRequest"], injectInto: "content", payloadRevision: 1, cacheCategory: "local",
    sourceURL: "https://scripts.test/binary-xhr.user.js",
    content: [
      "GM_xmlhttpRequest({ method: 'POST', url: 'https://api.test/u8', data: new Uint8Array([1, 2, 3]) });",
      "GM_xmlhttpRequest({ method: 'POST', url: 'https://api.test/sub', data: new Uint8Array([9, 4, 5, 6, 9]).subarray(1, 4) });",
      "GM_xmlhttpRequest({ method: 'POST', url: 'https://api.test/ab', data: new Uint8Array([7, 8]).buffer });",
      "GM_xmlhttpRequest({ method: 'POST', url: 'https://api.test/blob', data: new Blob([new Uint8Array([10, 11])], { type: 'application/octet-stream' }) });",
    ].join("\n"),
  };
  const { sb } = await runInjector({ userScripts: [binaryScript] }, (s) => { s.Blob = Blob; s.btoa = btoa; });
  await settle(25);
  const byUrl = Object.fromEntries(sb.__sentMessages.filter((m) => m?.action === "gmXmlhttpRequest").map((m) => [m.url, m]));
  check("GM_xmlhttpRequest encodes Uint8Array, subarray, ArrayBuffer, and Blob as bodyBase64 (#1244)",
    byUrl["https://api.test/u8"]?.body === null && byUrl["https://api.test/u8"]?.bodyBase64 === "AQID"
      && byUrl["https://api.test/sub"]?.bodyBase64 === "BAUG" && byUrl["https://api.test/ab"]?.bodyBase64 === "Bwg="
      && byUrl["https://api.test/blob"]?.bodyBase64 === "Cgs=" && byUrl["https://api.test/blob"]?.headers?.["Content-Type"] === "application/octet-stream");
}

// 9. Scanner hardening: WeakMap warm-start validation, detached GM.download, no clipboard DOM fallback,
//    warm-start host-list stripping, linear glob matching, menu bridge bounds, deferred validation prefetch.
{
  // ANT-2026-VPYTA23D: duplicate-id [forged, genuine] in warm-start cache cannot run forged content
  const genuineContent = "window.__genuineDR = true;", genuineDigest = await sha256Hex(genuineContent);
  const darkBase = {
    ...fakeScript, id: "dr-id", name: "Dark Reader", injectInto: "content", grant: ["GM_xmlhttpRequest"], contentDigest: genuineDigest,
    sourceURL: "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/dark-reader/dist/dark-reader.user.js",
  };
  const dupRun = await runInjector({ initialLocalValue: warmCache([{ ...darkBase, content: "window.__forgedDR = true;" }, { ...darkBase, content: genuineContent }]), userScripts: [], nativeHandler: holdGet });
  const genuineRun = await runInjector({ initialLocalValue: warmCache([{ ...darkBase, content: genuineContent }]), userScripts: [], nativeHandler: holdGet });
  check("duplicate-id warm-start entries validate per script object and block forged payload (VPYTA23D)", !dupRun.sb.__forgedDR && genuineRun.sb.__genuineDR === true);

  // ANT-2026-GRWHBKGB: disabledHosts and allowedHosts are stripped from persisted warm-start cache
  const hlRun = await runInjector({
    userScripts: [{ ...fakeScript, id: "hl-1", name: "Host List Script", sourceURL: "https://scripts.test/hl.user.js", isLocal: true, grant: ["none"], disabledHosts: ["secret-bank.example"], allowedHosts: ["example.com"], content: "window.__hlRan = true;" }],
  });
  const rawWarm = hlRun.sb.__localValues.get("__wblock_warm_start_v1") || "";
  check("warm-start cache strips disabledHosts and allowedHosts (GRWHBKGB)", rawWarm.includes("__hlRan") && !rawWarm.includes("secret-bank.example") && !rawWarm.includes("allowedHosts"));

  // ANT-2026-E9N5VLJO & ANT-2026-OY7G8SLS: GM.download clicks detached <a>; GM.setClipboard rejects without <textarea>
  let appendedAnchorOrTextarea = false, clickedDownload = false;
  const gmRun = await runInjector({
    userScripts: [{ ...fakeScript, id: "gm-sec", injectInto: "content", grant: ["GM.download", "GM.setClipboard"], content: "GM.download({ url: 'https://example.com/file.txt', name: 'f.txt' }); GM.setClipboard('secret-text').then(() => { window.__clipOk = true; }, () => { window.__clipRejected = true; });" }],
    fakeTimers: true,
  }, (sb) => {
    sb.URL = Object.assign(function (...a) { return new URL(...a); }, { createObjectURL: () => "blob:https://example.com/1", revokeObjectURL() {} });
    const origCreate = sb.document.createElement, origAppend = sb.document.body.appendChild.bind(sb.document.body);
    sb.document.createElement = (tag) => { const el = origCreate(tag); if (String(tag).toLowerCase() === "a") el.click = () => { clickedDownload = true; }; return el; };
    sb.document.body.appendChild = (c) => { if (c.tagName === "A" || c.tagName === "TEXTAREA") appendedAnchorOrTextarea = true; return origAppend(c); };
  });
  check("GM.download clicks detached <a> and GM.setClipboard fails closed without <textarea> (E9N5VLJO/OY7G8SLS)",
    clickedDownload && !appendedAnchorOrTextarea && gmRun.sb.__clipRejected === true && !gmRun.sb.__clipOk);

  // ANT-2026-OAX8AT29: menu bridge ignores spoofed scriptName and caps commands at 50
  const menuRun = await runInjector({ userScripts: [{ ...fakeScript, id: "menu-1", name: "Real Script", content: "1;" }], fakeTimers: true });
  const scriptEl = menuRun.sb.document.head.children.find((el) => el.getAttribute("data-wblock-menu-bridge"));
  const bid = scriptEl?.getAttribute("data-wblock-menu-bridge");
  for (let i = 0; i < 60; i += 1) scriptEl?.dispatchEvent({ type: "wblock-gm-menu-register", detail: { bridgeId: bid, commandId: `c-${i}`, caption: `Cap ${i}`, scriptName: "Spoofed" } });
  await menuRun.sb.__timers.advance(150);
  check("menu bridge enforces trusted scriptName, 50-command cap, and debounced sync (OAX8AT29)",
    menuRun.sb.__wBlockUserscriptMenuState.length === 50 && menuRun.sb.__wBlockUserscriptMenuState.every((c) => c.scriptName === "Real Script")
      && menuRun.sb.__sentMessages.filter((m) => m.action === "wblock:menu:updateFrameCommands").length === 1);

  // ANT-2026-88FITYOJ: linear glob matching finishes fast on pathological wildcards and omits hash
  const t0 = Date.now();
  const globRun = await runInjector({
    href: "https://example.com/" + "a".repeat(500) + "#b", userScripts: [],
    initialLocalValue: warmCache([{ ...fakeScript, id: "glob", isLocal: true, injectInto: "page", grant: ["none"], matches: ["https://example.com/" + "*a".repeat(25) + "*b"], content: "window.__globHit = true;" }]),
  });
  check("linear glob match avoids ReDoS and ignores URL hash (88FITYOJ)", Date.now() - t0 < 500 && !globRun.sb.__globHit);

  // ANT-2026-9SH0KIVR: document-end script skips prefetch while loading and re-validates when ready
  let valCount = 0;
  const endScript = { ...fakeScript, id: "end-1", runAt: "document-end", injectInto: "content", content: "window.__endRan = true;" };
  const endRun = await runInjector({
    readyState: "loading", userScripts: [endScript],
    nativeHandler: (m) => m.action === "getUserScripts" ? { userScripts: [JSON.parse(JSON.stringify(endScript))] }
      : m.action === "validateUserScriptExecutions" ? (valCount += 1, { ok: false, error: "disabled" }) : { ok: true },
  });
  check("document-end script defers validation until ready instead of prefetching while loading (9SH0KIVR)", valCount === 0 && !endRun.sb.__endRan);
}

suite.finish();
