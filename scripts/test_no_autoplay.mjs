// Behavioral test for No Autoplay ("wBlock Scripts (iOS)/Resources/no-autoplay.js").
// Run: node scripts/test_no_autoplay.mjs [path/to/no-autoplay.js]

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  createSuite,
  makeStorageLocal,
  makeWebStorage,
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("No Autoplay checks");
const { check } = suite;

const scriptPath = process.argv[2] ?? path.join(resDir, "no-autoplay.js");
const source = readFileSync(path.join(resDir, "no-autoplay-gate.js"), "utf8") + "\n" + readFileSync(scriptPath, "utf8");

const ENABLED_KEY = "wblock.noAutoplay.enabled.v1";
const ALLOW_PREFIX = "wblock.noAutoplayAllow.v1:";
const NATIVE_MIGRATED_KEY = "wblock.noAutoplay.nativeMigrated.v1";
const HINT_KEY = "__wblock_no_autoplay_arm_v1";
const HOST = "example.com";

function createEnv(options = {}) {
  const local = makeWebStorage(options.hint ? { [HINT_KEY]: "1" } : {});
  const extStore = makeStorageLocal(options.storage || {});
  const storageWrites = [];
  const origSet = extStore.area.set;
  extStore.area.set = async (patch) => { storageWrites.push(patch || {}); return origSet(patch); };

  const env = {
    inlineExecutions: 0, runtimeMessages: [], observers: [], storageListeners: [],
    documentListeners: new Map(), windowListeners: new Map(), mediaInDom: [],
    localStore: local.values, storage: extStore.data, storageWrites,
  };
  const attrsMixin = (t) => {
    const a = new Map();
    t.getAttribute = (k) => (a.has(k) ? a.get(k) : null);
    t.setAttribute = (k, v) => { a.set(k, String(v)); };
    t.removeAttribute = (k) => { a.delete(k); };
    t.hasAttribute = (k) => a.has(k);
    return t;
  };
  function HTMLMediaElement() {}
  HTMLMediaElement.prototype.play = function () { this.playedNatively = true; this.paused = false; return Promise.resolve(); };
  Object.defineProperty(HTMLMediaElement.prototype, "autoplay", {
    configurable: true, enumerable: true,
    get() { return this._autoplay === true; },
    set(v) { this._autoplay = v === true; if (this._autoplay) this.setAttribute("autoplay", ""); else this.removeAttribute("autoplay"); },
  });

  env.makeMedia = (localName = "video") => Object.assign(attrsMixin(Object.create(HTMLMediaElement.prototype)), {
    localName, paused: true, pauseCalls: 0, playedNatively: false,
    pause() { this.pauseCalls += 1; this.paused = true; },
    querySelectorAll: () => [], addEventListener() {},
  });

  const documentElement = attrsMixin({
    querySelectorAll: (sel) => (sel === "video, audio" ? env.mediaInDom : []),
    appendChild(el) {
      if (typeof el.textContent === "string" && el.textContent.length > 0 && !options.cspBlocksInline) {
        env.inlineExecutions += 1;
        vm.runInContext(el.textContent, context);
      }
      return el;
    },
  });
  const bodyElement = attrsMixin({ localName: "body", querySelectorAll: (sel) => (sel === "video, audio" ? env.mediaInDom : []), parentElement: documentElement });
  const documentStub = {
    documentElement: options.deferRoot ? null : documentElement, body: bodyElement, head: null,
    visibilityState: options.visibilityState ?? "visible",
    addEventListener: (t, fn) => { (env.documentListeners.get(t) || env.documentListeners.set(t, []).get(t)).push(fn); },
    removeEventListener() {},
    dispatchEvent(e) { for (const fn of env.documentListeners.get(e.type) || []) fn(e); return true; },
    createElement: (tag) => attrsMixin({ tagName: String(tag).toUpperCase(), textContent: "", remove() {} }),
    querySelector: () => null, querySelectorAll: () => [],
  };
  function MutationObserver(cb) { this.callback = cb; this.roots = []; env.observers.push(this); }
  MutationObserver.prototype.observe = function (root) { this.roots.push(root); this.connected = true; };
  MutationObserver.prototype.disconnect = function () { this.connected = false; };
  function DocumentStubCtor() {}
  DocumentStubCtor.prototype.createElement = documentStub.createElement;
  function ElementStubCtor() {}

  const sandbox = {
    console, setTimeout, clearTimeout, HTMLMediaElement, Document: DocumentStubCtor, Element: ElementStubCtor, MutationObserver,
    DOMException: class extends Error { constructor(m, n) { super(m); this.name = n || "Error"; } },
    Event: class { constructor(type) { this.type = type; } },
    document: documentStub,
    location: { hostname: options.hostname ?? HOST },
    localStorage: local.store,
    crypto: { getRandomValues(arr) { for (let i = 0; i < arr.length; i += 1) arr[i] = (i * 37 + 11) % 256; return arr; } },
    addEventListener: (t, fn) => { (env.windowListeners.get(t) || env.windowListeners.set(t, []).get(t)).push(fn); },
    browser: {
      runtime: {
        sendMessage(m) {
          env.runtimeMessages.push(m);
          if (m?.action === "wblock:getSiteDisabledState") {
            if (options.siteDisabledUnknown) return Promise.reject(new Error("background unavailable"));
            if (options.siteDisabledMalformed) return Promise.resolve({ ok: true });
            if (options.siteDisabledFailed) return Promise.resolve({ ok: false, disabled: false });
            return Promise.resolve({ ok: true, disabled: options.nativeDisabled === true });
          }
          if (m?.action === "wblock:noAutoplay:getState") {
            return Promise.resolve({ ok: true, ...(options.nativeNoAutoplayState ?? { enabled: false, siteAllowed: false }) });
          }
          return Promise.resolve({ ok: true });
        },
      },
      storage: {
        local: extStore.area,
        onChanged: { addListener: (fn) => env.storageListeners.push(fn) },
      },
    },
  };
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  return Object.assign(env, {
    body: bodyElement,
    run: () => vm.runInContext(source, context),
    gateMarker: () => documentElement.getAttribute("data-wblock-no-autoplay-gate") === "1",
    dispatch: (type, e) => { e.type = type; if (e.isTrusted === undefined) e.isTrusted = true; documentStub.dispatchEvent(e); },
    dispatchWindow: (type, e) => { for (const fn of env.windowListeners.get(type) || []) fn(e); },
    setVisibility: (s) => { documentStub.visibilityState = s; },
    notifyStorageChange: (c) => { for (const fn of env.storageListeners) fn(c, "local"); },
    attachRoot: () => { documentStub.documentElement = documentElement; for (const o of env.observers) o.callback([{ type: "childList", addedNodes: [] }]); },
  });
}

const playResult = async (media) => { try { await media.play(); return "ok"; } catch (e) { return e?.name || "error"; } };

// 1. Warm hint arms synchronously, locks play()/autoplay, direct click unlocks single media, live stream exempt (#988)
{
  const env = createEnv({ hint: true, storage: { [ENABLED_KEY]: true } });
  env.run();
  const video = env.makeMedia("video");
  const blocked = await playResult(video);
  const markedBlocked = blocked === "NotAllowedError" && video.getAttribute("data-wblock-no-autoplay") === "1" && video.paused;
  video.autoplay = true;
  const autoplayIgnored = video.autoplay === false && !video.hasAttribute("autoplay");
  env.dispatch("click", { target: video, composedPath: () => [video] });
  const unlockedPlay = (await playResult(video)) === "ok" && video.playedNatively && video.getAttribute("data-wblock-no-autoplay-unlocked") === "1";
  const otherBlocked = (await playResult(env.makeMedia("video"))) === "NotAllowedError";
  const camera = env.makeMedia("video");
  camera.autoplay = true;
  camera.srcObject = { getTracks: () => [] };
  env.dispatch("loadstart", { target: camera });
  const liveOk = camera.hasAttribute("autoplay") && camera.autoplay && (await playResult(camera)) === "ok" && camera.playedNatively;
  await settle();
  check("warm hint arms synchronously, blocks play/autoplay, unlocks clicked media only, and allows live streams (#988)",
    env.gateMarker() && env.inlineExecutions === 1 && markedBlocked && autoplayIgnored
      && unlockedPlay && otherBlocked && liveOk && env.localStore.get(HINT_KEY) === "1");
}

// 2. Player button, playback keys, text-input exclusion (#752), and body gesture isolation
{
  const env = createEnv({ hint: true, storage: { [ENABLED_KEY]: true } });
  env.run();
  const video = env.makeMedia("video");
  const player = { querySelectorAll: (sel) => (sel === "video, audio" ? [video] : []) };
  const btn = { querySelectorAll: () => [], parentElement: player };
  for (const type of ["pointerdown", "touchstart", "click", "keydown"]) {
    env.dispatch(type, { isTrusted: false, key: "k", target: btn, composedPath: () => [btn, player] });
  }
  const untrustedBlocked = (await playResult(video)) === "NotAllowedError";
  env.dispatch("click", { target: btn, composedPath: () => [btn, player] });
  const siblingUnlocked = (await playResult(video)) === "ok";

  const keyed = env.makeMedia("video");
  env.dispatch("keydown", { key: "k", target: keyed, composedPath: () => [keyed] });
  const arrow = env.makeMedia("video");
  env.dispatch("keydown", { key: "ArrowDown", target: arrow, composedPath: () => [arrow] });

  const typed = env.makeMedia("video");
  const typedPlayer = { querySelectorAll: (sel) => (sel === "video, audio" ? [typed] : []) };
  const searchBox = { localName: "input", querySelectorAll: () => [], parentElement: typedPlayer };
  const editable = { localName: "div", isContentEditable: true, querySelectorAll: () => [], parentElement: typedPlayer };
  env.dispatch("keydown", { key: " ", target: searchBox, composedPath: () => [searchBox, typedPlayer] });
  env.dispatch("keydown", { key: "k", target: searchBox, composedPath: () => [searchBox, typedPlayer] });
  env.dispatch("keydown", { key: " ", target: editable, composedPath: () => [editable, typedPlayer] });
  const typedBlocked = (await playResult(typed)) === "NotAllowedError";
  env.dispatch("keydown", { key: "MediaPlayPause", target: searchBox, composedPath: () => [searchBox, typedPlayer] });
  const mediaKeyUnlocked = (await playResult(typed)) === "ok";
  check("player button & playback keys unlock; untrusted gestures, arrows, and text-field typing do not (#752)",
    untrustedBlocked && siblingUnlocked && (await playResult(keyed)) === "ok"
      && (await playResult(arrow)) === "NotAllowedError" && typedBlocked && mediaKeyUnlocked);

  // Page-level gestures never unlock the page's only video
  const env2 = createEnv({ hint: true, storage: { [ENABLED_KEY]: true } });
  env2.run();
  const only = env2.makeMedia("video");
  only.parentElement = env2.body;
  env2.mediaInDom.push(only);
  const unrelated = { localName: "div", querySelectorAll: () => [], parentElement: env2.body };
  env2.dispatch("click", { target: env2.body, composedPath: () => [env2.body] });
  env2.dispatch("keydown", { key: " ", target: env2.body, composedPath: () => [env2.body] });
  env2.dispatch("pointerdown", { target: unrelated, composedPath: () => [unrelated, env2.body] });
  const bodyBlocked = (await playResult(only)) === "NotAllowedError";
  env2.dispatch("click", { target: only, composedPath: () => [only, env2.body] });
  check("page-level gestures stop before body while direct click on only video unlocks", bodyBlocked && (await playResult(only)) === "ok");
}

// 3. Boot scan & loadstart/playing/play event disarming
{
  const env = createEnv({ hint: true, storage: { [ENABLED_KEY]: true } });
  const pre = env.makeMedia("video");
  pre._autoplay = true; pre.setAttribute("autoplay", ""); pre.paused = false;
  env.mediaInDom.push(pre);
  env.run();
  const late = env.makeMedia("audio");
  late._autoplay = true; late.setAttribute("autoplay", ""); late.paused = false;
  env.dispatch("loadstart", { target: late });
  const disarmedLate = !late.hasAttribute("autoplay") && late.getAttribute("data-wblock-no-autoplay") === "autoplay";
  env.dispatch("playing", { target: late });
  const slipped = env.makeMedia("video"); slipped.paused = false;
  env.dispatch("play", { target: slipped });
  check("boot scan and loadstart/playing/play events disarm and pause autoplaying media",
    pre.pauseCalls > 0 && pre.paused && !pre.hasAttribute("autoplay")
      && disarmedLate && late.pauseCalls > 0 && late.paused && slipped.pauseCalls > 0 && slipped.paused);
}

// 4. Authoritative reconciliation matrix (per-site allow, global off, first visit, legacy/native migration, site disabled, empty host, unknown/malformed site state)
{
  // Per-site allow stands down stale hint and restores autoplay setter
  const allow = createEnv({ hint: true, storage: { [ENABLED_KEY]: true, [ALLOW_PREFIX + HOST]: true } });
  allow.run();
  const armedSync = allow.gateMarker();
  await settle();
  const vAllow = allow.makeMedia("video");
  vAllow.autoplay = true;
  check("per-site allow stands down stale hint and restores play/autoplay",
    armedSync && !allow.localStore.has(HINT_KEY) && (await playResult(vAllow)) === "ok" && vAllow.autoplay && vAllow.hasAttribute("autoplay"));

  // Global off vs first visit enabled
  const off = createEnv({ storage: {} }); off.run(); await settle();
  const first = createEnv({ storage: { [ENABLED_KEY]: true } }); first.run();
  const noSyncFirst = !first.gateMarker();
  await settle();
  check("global off stays inert; first visit arms after async check and relays disabled-site lookup",
    !off.gateMarker() && off.inlineExecutions === 0 && !off.localStore.has(HINT_KEY) && (await playResult(off.makeMedia())) === "ok"
      && noSyncFirst && first.gateMarker() && first.localStore.get(HINT_KEY) === "1"
      && first.runtimeMessages.some((m) => m?.action === "wblock:getSiteDisabledState" && m.host === HOST));

  // Unmigrated legacy vs native site allow vs migrated native
  const unmig = createEnv({ storage: { [ENABLED_KEY]: true }, nativeNoAutoplayState: { enabled: false, siteAllowed: false } });
  unmig.run(); await settle();
  const unmigAllow = createEnv({ storage: { [ENABLED_KEY]: true }, nativeNoAutoplayState: { enabled: false, siteAllowed: true } });
  unmigAllow.run(); await settle();
  const mig = createEnv({ storage: { [ENABLED_KEY]: true, [NATIVE_MIGRATED_KEY]: true }, nativeNoAutoplayState: { enabled: false, siteAllowed: false } });
  mig.run(); await settle();
  check("legacy migration precedence honors unmigrated enabled, native site allow, and migrated defaults",
    unmig.gateMarker() && !unmig.storageWrites.some((p) => Object.hasOwn(p, ENABLED_KEY))
      && !unmigAllow.gateMarker() && !mig.gateMarker());

  // Fail-closed stand-down cases
  for (const [label, opts] of [
    ["site disabled", { hint: true, storage: { [ENABLED_KEY]: true }, nativeDisabled: true }],
    ["hostname-less frame", { hint: true, storage: { [ENABLED_KEY]: true }, hostname: "" }],
    ["unknown site-disabled error", { hint: true, storage: { [ENABLED_KEY]: true }, siteDisabledUnknown: true }],
    ["malformed site-disabled response", { hint: true, storage: { [ENABLED_KEY]: true }, siteDisabledMalformed: true }],
    ["ok:false site-disabled response", { hint: true, storage: { [ENABLED_KEY]: true }, siteDisabledFailed: true }],
  ]) {
    const env = createEnv(opts);
    env.run();
    await settle();
    check(`stand-down (${label}) clears hint and allows play`, !env.localStore.has(HINT_KEY) && (await playResult(env.makeMedia())) === "ok");
  }
}

// 5. Live storage toggles, visibilitychange refresh, pageshow persisted vs initial
{
  const live = createEnv({ hint: true, storage: { [ENABLED_KEY]: true } });
  live.run(); await settle();
  const v = live.makeMedia("video");
  const armed0 = (await playResult(v)) === "NotAllowedError";
  live.storage[ENABLED_KEY] = false; live.notifyStorageChange({ [ENABLED_KEY]: { newValue: false } }); await settle();
  const disarmed = (await playResult(v)) === "ok" && !live.localStore.has(HINT_KEY);
  live.storage[ENABLED_KEY] = true; live.notifyStorageChange({ [ENABLED_KEY]: { newValue: true } }); await settle();
  check("live storage toggles disarm and re-arm without injecting a second gate",
    armed0 && disarmed && (await playResult(live.makeMedia())) === "NotAllowedError" && live.inlineExecutions === 1);

  const nativeState = { enabled: true, siteAllowed: false };
  const vis = createEnv({ hint: true, storage: { [NATIVE_MIGRATED_KEY]: true }, nativeNoAutoplayState: nativeState });
  vis.run(); await settle();
  const vv = vis.makeMedia("video");
  const visArmed = (await playResult(vv)) === "NotAllowedError";
  nativeState.siteAllowed = true; vis.setVisibility("visible"); vis.dispatch("visibilitychange", {}); await settle();
  check("visibilitychange refreshes native site allow and stands down", visArmed && (await playResult(vv)) === "ok");

  const ps = createEnv({ hint: true, storage: { [NATIVE_MIGRATED_KEY]: true }, nativeNoAutoplayState: { enabled: true, siteAllowed: false } });
  ps.run(); await settle();
  const count = () => ps.runtimeMessages.filter((m) => m?.action === "wblock:noAutoplay:getState").length;
  const booted = count();
  ps.dispatchWindow("pageshow", { persisted: false, isTrusted: true }); await settle();
  const afterInit = count();
  ps.dispatchWindow("pageshow", { persisted: true, isTrusted: false }); await settle();
  ps.dispatch("visibilitychange", { isTrusted: false }); await settle();
  const afterForged = count();
  ps.dispatchWindow("pageshow", { persisted: true, isTrusted: true }); await settle();
  check("initial/forged pageshow & visibilitychange skip fetches; trusted persisted pageshow refreshes",
    booted === 1 && afterInit === 1 && afterForged === 1 && count() === 2);
}

// 6. CSP fallback (#676), deferred documentElement & cancellation, zero mutation observers on armed gate
{
  const csp = createEnv({ hint: true, storage: { [ENABLED_KEY]: true }, cspBlocksInline: true });
  csp.run();
  const gateReqs = csp.runtimeMessages.filter((m) => m?.action === "wblock:noAutoplay:injectGate");
  const v = csp.makeMedia("video"); v.paused = false; csp.dispatch("play", { target: v });
  const l = csp.makeMedia("video"); l._autoplay = true; l.setAttribute("autoplay", ""); csp.dispatch("loadstart", { target: l });
  csp.dispatch("click", { target: v, composedPath: () => [v] });
  check("CSP fallback requests background page-world gate (#676) and enforces DOM play/autoplay/unlock",
    csp.inlineExecutions === 0 && csp.gateMarker()
      && gateReqs.length === 1 && gateReqs[0].source === undefined && typeof gateReqs[0].token === "string"
      && v.pauseCalls > 0 && v.paused && !l.hasAttribute("autoplay")
      && v.getAttribute("data-wblock-no-autoplay-unlocked") === "1");

  const defOn = createEnv({ hint: true, storage: { [ENABLED_KEY]: true }, deferRoot: true });
  defOn.run();
  const waitedRoot = !defOn.gateMarker() && defOn.inlineExecutions === 0;
  defOn.attachRoot();
  const armedAfterRoot = defOn.gateMarker() && defOn.inlineExecutions === 1 && (await playResult(defOn.makeMedia())) === "NotAllowedError";
  const defOff = createEnv({ hint: true, storage: {}, deferRoot: true });
  defOff.run(); await settle(); defOff.attachRoot();
  check("deferred root arms when element appears and cancels cleanly when feature is off",
    waitedRoot && armedAfterRoot && !defOff.gateMarker() && defOff.inlineExecutions === 0 && !defOff.localStore.has(HINT_KEY));

  const stand = createEnv({ hint: true, nativeNoAutoplayState: { enabled: false, siteAllowed: false } });
  stand.run();
  const noObs = stand.observers.length === 0;
  await settle();
  const m = stand.makeMedia("video"); m.setAttribute("autoplay", ""); stand.dispatch("loadstart", { target: m });
  check("armed gate creates no mutation observers and stood-down gate keeps autoplay", noObs && m.hasAttribute("autoplay"));
}

suite.finish();
