// Behavioral checks for zapper-content.js per-site disable, coalesced reloads,
// polling policy, legacy migration, combined startup, and Share Sheet delta sync.
//
// Run: node scripts/test_zapper_site_disable.mjs [path/to/zapper-content.js]

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  createFakeTimers,
  createSuite,
  makeStorageLocal,
  readRepo,
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("zapper site-disable checks");
const { check } = suite;

const source = readFileSync(process.argv[2] ?? path.join(resDir, "zapper-content.js"), "utf8");
const HOST = "example.com";
const STYLE_ID = "wblock-zapper-style";
const LEGACY_KEY = `wblock.zapperRulesDisabled.v1:${HOST}`;

function makeZapper({
  nativeRules = [], nativeDisabled = false, inheritedRules = [],
  localStorageSeed = {}, isTopFrame = true, getRulesDelayMs = 0, siteStateDelayMs = 0,
  broadcastReload = null, setup = null,
} = {}) {
  const timers = createFakeTimers();
  const storeObj = makeStorageLocal(localStorageSeed);
  const elementsById = new Map();
  const native = { rules: [...nativeRules], disabled: nativeDisabled, setDisabledCalls: [], syncCalls: [], getRulesCalls: 0, siteStateCalls: 0, sheetSelectors: [], setStylesCalls: 0 };
  let onMessageListener = null;
  const intervalDelays = [];
  const intervalCallbacks = [];
  const winListeners = new Map();

  const handleNative = (m) => {
    if (m.action === "getZapperRules") {
      native.getRulesCalls += 1;
      const reply = () => ({ ok: true, rules: [...native.rules], inheritedRules, disabled: native.disabled });
      return getRulesDelayMs ? new Promise((r) => timers.setTimeout(() => r(reply()), getRulesDelayMs)) : reply();
    }
    if (m.action === "setSiteZapperDisabled") {
      native.disabled = Boolean(m.disabled);
      native.setDisabledCalls.push({ hostname: m.hostname, disabled: native.disabled });
      return { ok: true, disabled: native.disabled };
    }
    if (m.action === "syncZapperRules") {
      native.syncCalls.push({ rules: m.rules, added: m.added, removed: m.removed });
      if (m.added !== undefined || m.removed !== undefined) {
        const rem = new Set(m.removed ?? []);
        native.rules = native.rules.filter((r) => !rem.has(r));
        for (const r of m.added ?? []) if (!native.rules.includes(r)) native.rules.push(r);
      } else {
        native.rules = [...(m.rules ?? [])];
      }
      return { ok: true, rules: [...native.rules] };
    }
    if (m.action === "getSiteDisabledState") return { disabled: false };
    return {};
  };

  const windowStub = {
    setInterval: (fn, delay) => { intervalDelays.push(delay); intervalCallbacks.push(fn); return 1; },
    clearInterval() {},
    addEventListener(type, fn) { (winListeners.get(type) ?? winListeners.set(type, []).get(type)).push(fn); },
    removeEventListener(type, fn) { winListeners.set(type, (winListeners.get(type) || []).filter((f) => f !== fn)); },
    location: { hostname: HOST, protocol: "https:" },
  };
  windowStub.top = isTopFrame ? windowStub : {};

  const sandbox = {
    browser: {
      i18n: { getMessage: (k) => k },
      storage: { local: storeObj.area },
      runtime: {
        sendMessage: async (m) => {
          if (m.action === "wblock:zapper:getRules") return handleNative({ ...m, action: "getZapperRules" });
          if (m.action === "wblock:zapper:syncRules") return handleNative({ ...m, action: "syncZapperRules" });
          if (m.action === "wblock:zapper:setDisabled") return handleNative({ ...m, action: "setSiteZapperDisabled" });
          if (m.action === "wblock:zapper:setStyles") {
            native.setStylesCalls += 1;
            native.sheetSelectors = Array.isArray(m.selectors) ? [...m.selectors] : [];
            return { ok: true };
          }
          if (m.action === "wblock:getSiteDisabledState") {
            native.siteStateCalls += 1;
            if (siteStateDelayMs) await new Promise((r) => timers.setTimeout(r, siteStateDelayMs));
            return { ok: true, ...handleNative({ ...m, action: "getSiteDisabledState" }) };
          }
          if (m.action === "wblock:zapper:broadcastReload") return typeof broadcastReload === "function" ? broadcastReload() : { ok: true };
          return {};
        },
        onMessage: { addListener: (fn) => { onMessageListener = fn; } },
      },
    },
    document: {
      getElementById: (id) => elementsById.get(id) ?? null,
      createElement: (tag) => ({ id: "", tagName: tag, textContent: "", appendChild() {} }),
      documentElement: { appendChild: (el) => { elementsById.set(el.id, el); } },
      querySelectorAll: () => [], addEventListener() {},
    },
    window: windowStub, location: windowStub.location,
    setTimeout: timers.setTimeout, clearTimeout: timers.clearTimeout,
    setInterval: windowStub.setInterval, clearInterval: windowStub.clearInterval,
    Date: timers.Date, console, Promise, Math, Number, Array, Set, Map, String, Boolean, Object, JSON,
  };
  sandbox.globalThis = sandbox;
  if (setup) setup(sandbox);
  vm.createContext(sandbox);
  vm.runInContext(source, sandbox, { filename: "zapper-content.js" });

  return {
    sandbox, native, storage: storeObj.data, storageCalls: storeObj.calls, timers,
    intervalDelays, intervalCallbacks, winListeners,
    styleText: () => elementsById.get(STYLE_ID)?.textContent ?? null,
    sheet: () => native.sheetSelectors,
    reload: () => onMessageListener?.({ type: "wblock:zapper:reloadRules" }),
  };
}

// 1. Enabled rules go via USER sheet (never DOM <style>), clear on disable with coalesced reload, zero storage.local access, 5m poll
{
  const env = makeZapper({ nativeRules: [".ad-banner", "#promo", "div{background:url(https://evil.test)}"], localStorageSeed: { [`wblock.zapperRules.v1:${HOST}`]: [".poisoned"] } });
  await settle(20);
  const applied = env.sheet().includes(".ad-banner") && env.sheet().includes("#promo")
    && !env.sheet().some((s) => s.includes("{"))
    && env.styleText() === null
    && env.storageCalls.get === 0 && env.storageCalls.set === 0;
  env.native.disabled = true;
  await Promise.all([env.reload(), env.reload()]);
  await settle(20);
  check("applies native CSS via USER sheet without DOM leak or CSS injection, ignores storage.local, clears on disable, and polls every 5m",
    applied && env.sheet().length === 0 && env.native.getRulesCalls === 2
      && env.intervalDelays.length === 1 && env.intervalDelays[0] === 5 * 60 * 1000);
}

// 2. Empty subframe / empty top frame / inherited rules / dynamic add & remove
{
  const sub = makeZapper({ isTopFrame: false });
  await settle(20);
  const emptyOk = sub.intervalDelays.length === 0 && sub.storageCalls.get === 0 && sub.storageCalls.set === 0
    && sub.styleText() === null && sub.native.setStylesCalls === 0 && sub.native.siteStateCalls === 0;
  sub.native.rules = [".later"]; await sub.reload(); await settle(15);
  const addedOk = sub.sheet().includes(".later") && sub.styleText() === null;
  sub.native.rules = []; await sub.reload(); await settle(15);
  const clearedOk = sub.sheet().length === 0;
  const stateBefore = sub.native.siteStateCalls;
  await sub.reload(); await settle(15);
  const topEmpty = makeZapper(); await settle(20);
  const inherited = makeZapper({ inheritedRules: [".parent-ad"], isTopFrame: false }); await settle(20);
  check("empty frames skip polling/writes, apply dynamic/inherited rules via USER sheet, and skip extra state lookups on empty clear",
    emptyOk && addedOk && clearedOk && sub.native.siteStateCalls === stateBefore
      && topEmpty.intervalDelays.length === 0
      && inherited.sheet().includes(".parent-ad") && inherited.styleText() === null && inherited.native.siteStateCalls > 0);
}

// 3. Top-frame broadcast tick refreshes iframe; in-flight invalidation coalesces into 1 follow-up read
{
  const iframe = makeZapper({ nativeRules: [".old"], isTopFrame: false });
  await settle(20);
  iframe.native.rules = [".fresh-frame"];
  const top = makeZapper({ nativeRules: [".top-rule"], broadcastReload: () => iframe.reload() });
  await settle(20);
  await top.intervalCallbacks[0]();
  await settle(20);
  check("coarse top-frame tick refreshes iframe via background broadcast", iframe.sheet().includes(".fresh-frame"));

  const inflight = makeZapper({ nativeRules: [".initial"], getRulesDelayMs: 30 });
  await settle();
  inflight.native.rules = [".updated"];
  const reloads = Promise.all([inflight.reload(), inflight.reload()]);
  await inflight.timers.advance(100);
  await reloads;
  await settle(20);
  check("in-flight invalidation coalesces into one fresh follow-up read",
    inflight.sheet().includes(".updated") && inflight.native.getRulesCalls === 2);
}

// 4. Disabled at load, slow site-state (>800ms), combined startup, ok:false rejection, forged pagehide ignored
{
  const dis = makeZapper({ nativeRules: [".ad-banner"], nativeDisabled: true });
  await settle(20);
  const slow = makeZapper({ nativeRules: [".slow-ad"], siteStateDelayMs: 1000 });
  await settle(); await slow.timers.advance(1100);
  const comb = makeZapper({
    nativeRules: [".later-ad"],
    setup: (sb) => { sb.__wblockZapperInitialization = Promise.resolve({ ok: true, rules: [".startup-ad"], inheritedRules: [], disabled: false }); },
  });
  await settle(20);
  const badReply = makeZapper({
    nativeRules: [".keep"],
    setup: (sb) => { sb.__wblockZapperInitialization = Promise.resolve({ ok: false, rules: [] }); },
  });
  await settle(20);
  // Forged untrusted pagehide must not clear ruleSyncIntervalId
  for (const fn of [...(comb.winListeners.get("pagehide") || [])]) fn({ isTrusted: false });
  check("disabled load suppresses CSS, slow site-state >800ms applies, combined startup skips fetch, ok:false ignored",
    dis.sheet().length === 0
      && slow.sheet().includes(".slow-ad")
      && comb.sheet().includes(".startup-ad") && comb.native.getRulesCalls === 0
      && badReply.sheet().length === 0);
}

// 5. Share Sheet shim delta & Share Sheet inline style fallback
{
  const posted = [];
  const shim = { WBLOCK_MESSAGES: {}, window: { webkit: { messageHandlers: { wblock: { postMessage: (m) => { posted.push(m); return { ok: true, rules: [] }; } } } } } };
  vm.createContext(shim);
  vm.runInContext(readRepo("wBlock Zapper (iOS)", "zapper-share-shim.js"), shim, { filename: "zapper-share-shim.js" });
  await shim.window.browser.runtime.sendMessage({ action: "wblock:zapper:syncRules", hostname: HOST, rules: [".kept"], added: [".kept"], removed: [".dropped"] });
  const fwd = posted.at(-1);

  const shareEnv = makeZapper({
    nativeRules: [".share-rule"],
    setup: (sb) => { sb.window.wblockShareDispatch = () => {}; },
  });
  await settle(20);
  check("Share Sheet shim delta forwards added/removed and Share Sheet applies rules cleanly",
    fwd?.action === "syncZapperRules" && JSON.stringify(fwd.added) === '[".kept"]' && JSON.stringify(fwd.removed) === '[".dropped"]'
      && (shareEnv.styleText() ?? "").includes(".share-rule") && shareEnv.native.setStylesCalls === 0);
}

suite.finish();
