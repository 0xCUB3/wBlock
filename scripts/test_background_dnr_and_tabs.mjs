// Tests for background.js DNR sync/fast-paths/status reporting, GPC sync,
// action state, shut-out tab recovery, and $popup blocking.
//
// Run: node scripts/test_background_dnr_and_tabs.mjs

import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  BACKGROUND_FILES, createSuite, deferred, makeBackgroundHarness, readRepo, resDir, settle, sleep, withMockEnv,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("background DNR, GPC, action-state, shut-out tab, and $popup checks");
const { check } = suite;
const canonicalSource = readRepo("extension-src", "background.js");
const bundleSource = readRepo("wBlock Scripts (iOS)", "Resources", "background.js");
const emptyPayload = { payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 1 } };
const mkRP = (id, param, condition = { urlFilter: `^${param}=` }, priority = 1) => ({
  id, priority, action: { type: "redirect", redirect: { transform: { queryTransform: { removeParams: [param] } } } }, condition,
});
const mkAllow = (id, condition = {}, priority = 10000) => ({ id, priority, action: { type: "allow" }, condition });
const mkExtRedir = (id, extensionPath, priority = 15000, condition = {}) => ({ id, priority, action: { type: "redirect", redirect: { extensionPath } }, condition });
const rpPage = (version, rules, extra = {}) => (m) => ({
  ok: true, version, count: rules.length, rules: m.offset === 0 ? rules : [], ruleIdBase: 1500000, ruleIdLimit: 1650000, ...extra,
});
const paged = (version, list) => (m) => ({
  ok: true, version, count: list.length, rules: list.slice(m.offset, m.offset + (m.limit || 250)), ruleIdBase: 1500000, ruleIdLimit: 1650000,
});
const mkStartupResp = (extra = {}) => ({
  ok: true,
  dynamicScripts: { userScriptsActive: false, zapperActive: false, zapperHosts: [], zapperPaused: false, hasAnyZapperHostState: false },
  noAutoplay: { active: false }, globalPrivacyControl: { enabled: false },
  removeParamDNR: { ok: true, version: "rp-combo", count: 1, rules: [], unchanged: true, ruleIdBase: 1500000, ruleIdLimit: 1650000 },
  blockedCountDNR: { ok: true, enabled: false, version: "", count: 0, rules: [], unchanged: true },
  ...extra,
});

// 1. RemoveParam DNR compatibility, capacity, atomicity, isolation, and Safari 17 regexSubstitution.
{
  for (const [label, source] of [["canonical", canonicalSource], ["bundle", bundleSource]]) {
    const st = makeBackgroundHarness({
      source,
      nativeHandler: (m) => (m.action === "getCleanPageURL" ? { ok: true, cleanUrl: "https://docs.example/?keep=1" } : emptyPayload),
    });
    const sender = { tab: { id: 7, url: "https://docs.example/?utm_new=x&keep=1" }, frameId: 0, url: "https://docs.example/?utm_new=x&keep=1" };
    const res = await st.onMessage({ action: "wblock:getCleanURL", url: "https://docs.example/?utm_new=x&keep=1" }, sender);
    const cross = await st.onMessage({ action: "wblock:getCleanURL", url: "https://other.example/?utm_new=x" }, sender);
    check(`[${label}] wblock:getCleanURL uses native source selectors and rejects cross-origin URLs`,
      res.cleanUrl === "https://docs.example/?keep=1" && cross.cleanUrl === "https://other.example/?utm_new=x");
  }

  // Legacy Safari rule downgrades & atomic replacement
  const legacyRules = [
    mkAllow(1500000, { requestDomains: ["disabled.example"], resourceTypes: ["main_frame"] }, 20000),
    mkRP(1500001, "utm", { initiatorDomains: ["page.example"], urlFilter: "^utm=" }),
    mkRP(1500002, "id", { requestDomains: ["target.example"], urlFilter: "^id=" }),
  ];
  const leg = makeBackgroundHarness({ source: canonicalSource, dnrLimit: null, removeParamHandler: rpPage("legacy", legacyRules) });
  await settle(20);
  const up = leg.dnrUpdates[0];
  check("old Safari DNR uses one atomic replacement with host URL filters and drops initiator rules",
    leg.dnrUpdates.length === 1 && Array.isArray(up?.removeRuleIds) && Array.isArray(up?.addRules)
      && up.addRules.some((r) => r.id === 1500000 && r.condition.urlFilter === "||disabled.example^" && !r.condition.requestDomains)
      && !up.addRules.some((r) => r.id === 1500001)
      && up.addRules.some((r) => r.id === 1500002 && r.condition.urlFilter === "||target.example^*^id="));

  for (const [label, source] of [["canonical", canonicalSource], ["bundle", bundleSource]]) {
    const excRules = [mkAllow(1500000, { excludedRequestDomains: ["exception.example"], urlFilter: "^p=" }), mkRP(1500001, "p")];
    const st = makeBackgroundHarness({ source, dnrLimit: null, removeParamHandler: rpPage("legacy-exc", excRules) });
    await settle(20);
    check(`[${label}] old Safari never widens redirects by dropping unsupported exception`, st.dnrUpdates[0]?.addRules?.length === 0);
  }

  // Capacity bounds: 5000 fallback vs 30000 modern, protective priority, protective overflow
  const manyRules = Array.from({ length: 5100 }, (_, i) => mkRP(1500000 + i, "p", { urlFilter: "^p=", resourceTypes: ["main_frame"] }));
  const capLegacy = makeBackgroundHarness({ source: canonicalSource, dnrLimit: null, removeParamHandler: paged("legacy-cap", manyRules) });
  const capModern = makeBackgroundHarness({ source: canonicalSource, dnrLimit: 30000, removeParamHandler: paged("modern-cap", manyRules) });
  await settle(40);
  check("fallback capacity caps at 5000 while modern runtime keeps 5100",
    capLegacy.dnrUpdates[0]?.addRules?.length === 5000 && capModern.dnrUpdates[0]?.addRules?.length === 5100);

  const redirects6 = Array.from({ length: 6 }, (_, i) => mkRP(1500100 + i, "p", { urlFilter: `^p${i}=`, resourceTypes: ["main_frame"] }));
  const protective2 = [mkAllow(1500000, { urlFilter: "||disabled.example^" }, 20000), mkAllow(1500001, { urlFilter: "||exception.example^" })];
  const protFirst = makeBackgroundHarness({ source: canonicalSource, dnrLimit: 5, removeParamHandler: paged("prot-first", [...redirects6, ...protective2]) });
  const protective6 = Array.from({ length: 6 }, (_, i) => mkAllow(1500000 + i, { urlFilter: `||p${i}.example^` }));
  const protOver = makeBackgroundHarness({ source: canonicalSource, dnrLimit: 5, removeParamHandler: paged("prot-over", protective6) });
  await settle(20);
  check("capacity prioritizes protective allow rules and disables on protective overflow",
    protFirst.dnrUpdates[0]?.addRules?.length === 5 && protFirst.dnrUpdates[0].addRules.slice(0, 2).every((r) => r.action.type === "allow")
      && protOver.dnrUpdates[0]?.addRules?.length === 0);

  // Mixed-generation chunks, count mismatch, and failed atomic replacement
  const chunk250 = Array.from({ length: 250 }, (_, i) => mkAllow(1500000 + i));
  const mixedGen = makeBackgroundHarness({
    source: canonicalSource,
    removeParamHandler: (m) => m.offset === 0
      ? { ok: true, version: "v1", count: 251, rules: chunk250, ruleIdBase: 1500000, ruleIdLimit: 1650000 }
      : { ok: true, version: "v2", count: 251, rules: [mkAllow(1500250)], ruleIdBase: 1500000, ruleIdLimit: 1650000 },
  });
  const shortCount = makeBackgroundHarness({
    source: canonicalSource,
    removeParamHandler: () => ({ ok: true, version: "short", count: 2, rules: [mkAllow(1500000)], ruleIdBase: 1500000, ruleIdLimit: 1650000 }),
  });
  const failedReplace = makeBackgroundHarness({
    source: canonicalSource, dynamicRules: [{ id: 1500000, action: { type: "redirect" }, condition: {} }],
    dnrUpdateHandler: async () => { throw new Error("validation failed"); },
    removeParamHandler: rpPage("replacement", [mkAllow(1500000, { urlFilter: "||new.example^" }, 1)]),
  });
  await settle(20);
  check("mixed-generation and short-count chunks are rejected before install", mixedGen.dnrUpdates.length === 0 && shortCount.dnrUpdates.length === 0);
  check("failed atomic replacement sends one remove+add and does not persist version marker",
    failedReplace.dnrUpdates.length === 1 && failedReplace.dnrUpdates[0].removeRuleIds?.[0] === 1500000
      && failedReplace.dnrUpdates[0].addRules?.[0]?.id === 1500000 && failedReplace.storage.wblockRemoveParamDNRVersion === undefined);

  // Bad regex / rejected redirect isolation (preflight vs install)
  for (const rejectAtInstall of [false, true]) {
    const rules = [mkRP(1500000, "fbclid", { urlFilter: "^fbclid=" }, 4), mkRP(1500001, "x", { regexFilter: "(?=unsupported)" }, 4)];
    const st = makeBackgroundHarness({
      source: canonicalSource, removeParamHandler: () => ({ ok: true, version: "rejected-rule", count: 2, rules }),
      dnrRegexSupported: async () => ({ isSupported: rejectAtInstall }),
      dnrUpdateHandler: async (u) => { if (rejectAtInstall && u.addRules?.some((r) => r.id === 1500001)) throw new Error("Rule with id 1500001 is invalid."); },
    });
    await settle(20);
    check(`unsupported redirect is isolated (${rejectAtInstall ? "install" : "preflight"}) and verified count persisted`,
      st.dnrUpdates.at(-1)?.addRules?.length === 1 && st.dnrUpdates.at(-1).addRules[0].id === 1500000 && st.storage.wblockRemoveParamDNRVersion?.count === 1);
  }

  // Safari 17+ regexSubstitution + requireCapturing preflight vs Safari 16.4
  const transformRules = [
    { id: 1500000, priority: 11000, action: { type: "redirect", redirect: { regexSubstitution: "https://kittygr.am/\\1" } }, condition: { regexFilter: "^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)", resourceTypes: ["main_frame"] } },
    mkAllow(1500001, { regexFilter: "^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath", resourceTypes: ["main_frame"] }, 12000),
    mkRP(1500002, "fbclid", { urlFilter: "^fbclid=" }, 4),
  ];
  await withMockEnv(async (env) => {
    env.setUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15");
    for (const [label, source] of [["canonical", canonicalSource], ["bundle", bundleSource]]) {
      const regexCalls = [];
      const st = makeBackgroundHarness({
        source, dnrRegexSupported: async (opts) => { regexCalls.push(opts); return { isSupported: true }; },
        removeParamHandler: () => ({ ok: true, version: "uritransform-s17", count: transformRules.length, rules: transformRules }),
      });
      await settle(20);
      const installed = st.dnrUpdates.at(-1)?.addRules || [];
      check(`[${label}] Safari 17 installs regexSubstitution with requireCapturing:true and 0 extensionPath redirects`,
        installed.length === 3 && installed.some((r) => r.action?.redirect?.regexSubstitution === "https://kittygr.am/\\1")
          && regexCalls.find((c) => c.regex.includes("(.*)"))?.requireCapturing === true
          && !regexCalls.find((c) => c.regex.includes("specificpath"))?.requireCapturing
          && st.nativeMessages.find((m) => m?.action === "reportRedirectDNRStatus")?.installedRedirects === 0);
    }

    const badCap = makeBackgroundHarness({
      source: canonicalSource, dnrRegexSupported: async (opts) => ({ isSupported: !opts.requireCapturing }),
      removeParamHandler: () => ({ ok: true, version: "uritransform-bad-capture", count: transformRules.length, rules: transformRules }),
    });
    await settle(20);
    const badCapInstalled = badCap.dnrUpdates.at(-1)?.addRules || [];
    check("failed requireCapturing check drops only the regexSubstitution rule",
      badCapInstalled.length === 2 && !badCapInstalled.some((r) => r.action?.redirect?.regexSubstitution));

    env.setUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.4 Safari/605.1.15");
    const s16 = makeBackgroundHarness({ source: canonicalSource, removeParamHandler: () => ({ ok: true, version: "uritransform-s16", count: transformRules.length, rules: transformRules }) });
    await settle(20);
    const s16Installed = s16.dnrUpdates.at(-1)?.addRules || [];
    check("Safari 16.4 skips regexSubstitution while keeping other rules",
      s16Installed.length === 2 && !s16Installed.some((r) => r.action?.redirect?.regexSubstitution));
  });
}

// 2. Redirect DNR status reporting & throttling.
{
  const twoRedirects = [mkExtRedir(1500000, "/redirects/noopjs.js", 15000), mkExtRedir(1500001, "/redirects/noop.html", 15100)];
  const allOrigins = (allowed) => ({ '{"origins":["*://*/*"]}': allowed });
  const twoHandler = () => ({ ok: true, version: "test", count: 2, rules: twoRedirects, ruleIdBase: 1500000, ruleIdLimit: 1650000 });

  const first = makeBackgroundHarness({ source: canonicalSource, permissions: allOrigins(true), isAllowedIncognito: false, removeParamHandler: twoHandler });
  await settle(20);
  const rpt1 = first.nativeMessages.find((m) => m?.action === "reportRedirectDNRStatus");
  check("first install sends and persists redirect DNR status report",
    rpt1?.version === "test" && rpt1.installedRedirects === 2 && rpt1.hostAccess === true && rpt1.privateAccess === false
      && first.storage.wblockRedirectDNRStatusReportV2?.installedRedirects === 2);

  const prev = { version: "test", installedRedirects: 2, hostAccess: true, privateAccess: false, at: Date.now() - 5 * 3600 * 1000 };
  const baseSt = { source: canonicalSource, isAllowedIncognito: false, dynamicRules: twoRedirects, storage: { wblockRemoveParamDNRVersion: { version: "test", count: 2 }, wblockRedirectDNRStatusReportV2: prev }, removeParamHandler: twoHandler };
  const throttled = makeBackgroundHarness({ ...baseSt, permissions: allOrigins(true) });
  const changed = makeBackgroundHarness({ ...baseSt, permissions: allOrigins(false) });
  await settle(20);
  check("unchanged status within 6h throttles; changed hostAccess re-reports",
    !throttled.nativeMessages.some((m) => m?.action === "reportRedirectDNRStatus")
      && changed.nativeMessages.find((m) => m?.action === "reportRedirectDNRStatus")?.hostAccess === false);

  let crashed = false;
  try {
    makeBackgroundHarness({
      source: canonicalSource, permissions: allOrigins(true), isAllowedIncognito: null,
      dnrUpdateHandler: async () => { throw new Error("validation failed"); },
      removeParamHandler: () => ({ ok: true, version: "test", count: 1, rules: [twoRedirects[0]], ruleIdBase: 1500000, ruleIdLimit: 1650000 }),
    });
    await settle(20);
  } catch { crashed = true; }
  check("failed updateDynamicRules does not crash bundle loading", !crashed);

  // #1292: Safari can't load the compiled rules. It either throws or reports success after rolling back.
  const loadRules = Array.from({ length: 200 }, (_, i) => ({ ...twoRedirects[0], id: 1500000 + i }));
  const loadHarness = (options) => makeBackgroundHarness({
    source: canonicalSource, permissions: allOrigins(true), isAllowedIncognito: null,
    removeParamHandler: () => ({ ok: true, version: "load", count: 200, rules: loadRules, ruleIdBase: 1500000, ruleIdLimit: 1650000 }),
    ...options,
  });
  const loadError = () => { throw new Error("Invalid call to declarativeNetRequest.updateDynamicRules(). Unable to load declarativeNetRequest rules."); };
  const isMain = (u) => u.addRules?.some((r) => r.id === 1500000);
  let failedOnce = false;
  const transient = loadHarness({ dnrUpdateHandler: (u) => { if (isMain(u) && !failedOnce) { failedOnce = true; loadError(); } } });
  const oversized = loadHarness({ dnrUpdateHandler: (u) => { if (isMain(u) && u.addRules.length > 60) loadError(); } });
  const rolledBack = loadHarness({ onGetDynamicRules: () => {
    if (rolledBack.getInstalledRules().length > 60) rolledBack.setInstalledRules([]);
  } });
  const broken = loadHarness({ dnrUpdateHandler: (u) => { if (isMain(u)) loadError(); } });
  await settle(60);
  check("a one-off Safari load failure still installs every rule",
    failedOnce && transient.getInstalledRules().length === 200 && transient.storage.wblockRemoveParamDNRVersion?.count === 200);
  for (const [name, h] of [["thrown", oversized], ["silently rolled back", rolledBack]]) {
    check(`a rule set Safari can't load (${name}) shrinks until it fits`,
      h.getInstalledRules().length === 50 && h.storage.wblockRemoveParamDNRVersion?.count === 50);
  }
  check("a permanent Safari load failure stops after a few tries and isn't recorded as installed",
    broken.dnrUpdates.filter(isMain).length === 6 && !broken.storage.wblockRemoveParamDNRVersion);

  const mixed = makeBackgroundHarness({
    source: canonicalSource, permissions: allOrigins(true), isAllowedIncognito: true,
    removeParamHandler: () => ({
      ok: true, version: "test", count: 4, ruleIdBase: 1500000, ruleIdLimit: 1650000,
      rules: [twoRedirects[0], mkRP(1500001, "ref", {}, 15100), mkExtRedir(1500002, "/redirects/noop.html"), mkAllow(1500003, {}, 1)],
    }),
  });
  await settle(20);
  check("redirect status counts only extensionPath redirects",
    mixed.nativeMessages.find((m) => m?.action === "reportRedirectDNRStatus")?.installedRedirects === 2);

  for (const ack of [{ ok: false }, undefined]) {
    let reply = ack;
    const redir = mkExtRedir(1500000, "/redirects/noopmp4.mp4", 15000, { domains: ["open.spotify.com"], resourceTypes: ["media"] });
    const opts = {
      source: canonicalSource, permissions: allOrigins(true), isAllowedIncognito: true, dynamicRules: [redir], passAllNative: true,
      nativeHandler: (m) => m.action === "getRemoveParamDNRRules" ? { ok: true, version: "ack-test", count: 1, rules: [redir] }
        : m.action === "reportRedirectDNRStatus" ? reply : emptyPayload,
    };
    const failed = makeBackgroundHarness({ ...opts, storage: { wblockRedirectDNRStatusReport: { installedRedirects: 1, hostAccess: true, privateAccess: true, at: Date.now() } } });
    await settle(20);
    reply = { ok: true };
    const retry = makeBackgroundHarness({ ...opts, storage: failed.storage });
    await settle(20);
    check(`unacknowledged status (${JSON.stringify(ack)}) is not cached and retries on next startup`,
      failed.nativeMessages.some((m) => m.action === "reportRedirectDNRStatus") && !failed.storage.wblockRedirectDNRStatusReportV2
        && retry.nativeMessages.some((m) => m.action === "reportRedirectDNRStatus") && !!retry.storage.wblockRedirectDNRStatusReportV2);
  }
}

// 3. DNR 60s version-first fast paths & GPC 30s sync fast paths (both canonical & minified).
{
  const makeRule = (id) => ({ id, priority: 10000, action: { type: "redirect", redirect: { regexSubstitution: "\\1" } }, condition: { regexFilter: `^https://example${id}\\.com/(.*)`, resourceTypes: ["main_frame"] } });
  const makeCountRule = (id) => ({ id, priority: 1, action: { type: "block" }, condition: { requestDomains: [`ad-${id}.example`], resourceTypes: ["script"] } });
  const fallbackDnrReply = (m) => {
    if (m?.action === "reportRedirectDNRStatus") return { ok: true };
    if (m?.action === "getBlockingState") return { disabled: false, paused: false };
    return emptyPayload;
  };

  for (const [label, filePath] of BACKGROUND_FILES) {
    const source = readFileSync(filePath, "utf8");
    const triggerMsg = async (h) => { await h.onMessage({ action: "wblock:noop" }, { tab: { id: 1 }, frameId: 0 }); await settle(20); };

    // 3a. GPC 30s sync & edge cases
    await withMockEnv(async (env) => {
      let gpcEnabled = true;
      let failNext = false;
      const h = makeBackgroundHarness({
        source, passAllNative: true,
        dnrUpdateHandler: async () => { if (failNext) { failNext = false; throw new Error("Simulated DNR update failure"); } },
        nativeHandler: (m) => {
          if (m.action === "getGlobalPrivacyControlState") return { enabled: gpcEnabled };
          if (m.action === "getRemoveParamDNRRules") return { ok: true, version: "v0", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
          if (m.action === "getBlockedCountDNRRules") return { ok: true, enabled: false, version: "", count: 0, rules: [] };
          return fallbackDnrReply(m);
        },
      });
      await settle(20);
      check(`[${label}] GPC startup queries ruleIds:[1700000] and installs rule`,
        h.getDynamicRulesCalls.some((a) => a.length === 1 && a[0]?.ruleIds?.[0] === 1700000) && h.getInstalledRules().some((r) => r.id === 1700000));

      h.resetCounters(); env.advanceMs(6000); await triggerMsg(h);
      check(`[${label}] GPC skips native query within 30s window`, !h.nativeMessages.some((m) => m.action === "getGlobalPrivacyControlState"));

      h.resetCounters(); env.advanceMs(25000); await triggerMsg(h);
      check(`[${label}] GPC warm unchanged tick skips getDynamicRules & getRegisteredContentScripts`,
        h.getDynamicRulesCalls.length === 0 && h.getRegisteredScriptsCalls.length === 0);

      gpcEnabled = false; h.resetCounters(); env.advanceMs(31000); await triggerMsg(h);
      check(`[${label}] GPC toggle false removes rule 1700000`, !h.getInstalledRules().some((r) => r.id === 1700000));

      h.resetCounters(); env.advanceMs(31000); await triggerMsg(h);
      check(`[${label}] GPC warm false tick skips getDynamicRules`, h.getDynamicRulesCalls.length === 0);

      gpcEnabled = true; failNext = true; env.advanceMs(31000); await triggerMsg(h);
      const afterFail = h.getInstalledRules().some((r) => r.id === 1700000);
      h.resetCounters(); env.advanceMs(31000); await triggerMsg(h);
      check(`[${label}] GPC retries after update error and installs rule`, !afterFail && h.getInstalledRules().some((r) => r.id === 1700000));

      h.resetCounters(); h.events.onInstalled.emit(); await settle(20);
      check(`[${label}] GPC onInstalled forces filtered re-verification`,
        h.getDynamicRulesCalls.some((a) => a.length === 1 && a[0]?.ruleIds?.[0] === 1700000));
    });

    // 3b. Filtered getDynamicRules fallback
    await withMockEnv(async () => {
      const h = makeBackgroundHarness({
        source, passAllNative: true, throwOnFilteredGetDynamic: true,
        nativeHandler: (m) => {
          if (m.action === "getGlobalPrivacyControlState") return { enabled: true };
          if (m.action === "getRemoveParamDNRRules") return { ok: true, version: "v0", count: 0, rules: [], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
          if (m.action === "getBlockedCountDNRRules") return { ok: true, enabled: false, version: "", count: 0, rules: [] };
          return fallbackDnrReply(m);
        },
      });
      await settle(20);
      check(`[${label}] GPC falls back to unfiltered getDynamicRules()`,
        h.getDynamicRulesCalls.some((a) => a.length === 0) && h.getInstalledRules().some((r) => r.id === 1700000));
    });

    // 3c. DNR 60s version-first fast paths 1 & 2, rule loss recovery, version change, runtimeKey change
    await withMockEnv(async (env) => {
      let rpVer = "rp-v1";
      let rpRules = Array.from({ length: 300 }, (_, i) => makeRule(1500000 + i));
      let bcEnabled = true;
      let bcVer = "bc-v1";
      const bcRules = [makeCountRule(1660000), makeCountRule(1660001)];

      const nativeHandler = (m) => {
        if (m.action === "getGlobalPrivacyControlState") return { enabled: false };
        if (m.action === "getRemoveParamDNRRules") {
          if (m.offset === 0 && m.knownVersion === rpVer) return { ok: true, version: rpVer, count: rpRules.length, rules: [], unchanged: true, ruleIdBase: 1500000, ruleIdLimit: 1650000 };
          return { ok: true, version: rpVer, count: rpRules.length, rules: rpRules.slice(m.offset, m.offset + m.limit), ruleIdBase: 1500000, ruleIdLimit: 1650000 };
        }
        if (m.action === "getBlockedCountDNRRules") {
          const cv = `${bcEnabled}:${bcVer}`;
          if (m.offset === 0 && m.knownVersion === cv) return { ok: true, enabled: bcEnabled, version: bcVer, count: bcEnabled ? bcRules.length : 0, rules: [], unchanged: true };
          const active = bcEnabled ? bcRules : [];
          return { ok: true, enabled: bcEnabled, version: bcVer, count: active.length, rules: active.slice(m.offset, m.offset + 1) };
        }
        return fallbackDnrReply(m);
      };

      for (const type of ["block", "allow"]) {
        bcRules[0].action.type = type;
        const rejected = makeBackgroundHarness({
          source, passAllNative: true, nativeHandler,
          dnrUpdateHandler: ({ addRules }) => {
            if (addRules?.some(r => r.id === 1660000)) {
              throw new Error("Rule with id 1660000 is invalid. The value in the resourceTypes array is invalid.");
            }
          }
        });
        await settle(25);
        const expected = type === "allow" ? 0 : 1;
        check(`[${label}] rejected count ${type} preserves exceptions and the main install`,
          rejected.storage.wblockRemoveParamDNRVersion?.countCount === expected
            && rejected.getInstalledRules().length === rpRules.length + expected
            && rejected.getInstalledRules().some(r => r.id === 1660001) === !!expected);
      }
      bcRules[0].action.type = "block";

      const h = makeBackgroundHarness({ source, passAllNative: true, nativeHandler });
      await settle(25);
      const p = h.storage.wblockRemoveParamDNRVersion;
      check(`[${label}] Initial DNR install persists runtimeKey and counts`,
        p?.version === "rp-v1" && p.count === 300 && p.countVersion === "true:bc-v1" && p.countCount === 2 && p.runtimeKey === "30000:18.4");

      h.resetCounters(); env.advanceMs(61_000); await triggerMsg(h);
      const rpP = h.nativeMessages.filter((m) => m.action === "getRemoveParamDNRRules");
      const bcP = h.nativeMessages.filter((m) => m.action === "getBlockedCountDNRRules");
      check(`[${label}] Warm 60s Fast Path 1 sends knownVersion and skips DNR/regex calls`,
        rpP.length === 1 && rpP[0].knownVersion === "rp-v1" && bcP.length === 1 && bcP[0].knownVersion === "true:bc-v1"
          && h.getDynamicRulesCalls.length === 0 && h.isRegexSupportedCalls === 0 && h.dnrUpdates.length === 0);

      const hCold = makeBackgroundHarness({ source, passAllNative: true, storage: h.storage, dynamicRules: h.getInstalledRules(), nativeHandler });
      await settle(25);
      check(`[${label}] Cold wake trusts storedState (0 unfiltered getDynamicRules, 0 regex/updates)`,
        hCold.getDynamicRulesCalls.filter((a) => a.length === 0).length === 0
          && hCold.nativeMessages.filter((m) => m.action === "getRemoveParamDNRRules").length === 1
          && hCold.isRegexSupportedCalls === 0 && hCold.dnrUpdates.length === 0);

      hCold.resetCounters(); env.advanceMs(61_000); await triggerMsg(hCold);
      check(`[${label}] Warm 60s tick after cold wake hits Fast Path 1`, hCold.getDynamicRulesCalls.length === 0 && hCold.isRegexSupportedCalls === 0);

      const wrong = makeBackgroundHarness({
        source, passAllNative: true, storage: h.storage, nativeHandler,
        dynamicRules: [...rpRules.slice(1), makeRule(1500999), bcRules[0], makeCountRule(1660999)]
      });
      await settle(25);
      wrong.events.onStartup.emit();
      await settle(25);
      check(`[${label}] startup repairs equal-sized sets with wrong IDs`,
        wrong.getInstalledRules().some(r => r.id === 1500000)
          && wrong.getInstalledRules().some(r => r.id === 1660001));

      const interrupted = makeBackgroundHarness({
        source, passAllNative: true, nativeHandler, dynamicRules: [makeRule(1500999), ...bcRules],
        storage: { wblockRemoveParamDNRVersion: { ...p, version: "older" } },
        dnrUpdateHandler: u => {
          if (u.addRules?.some(r => r.id === 1500000)) throw new Error("replacement failed");
        }
      });
      await settle(25);
      check(`[${label}] failed primary replacement restores counters and invalidates the stale marker`,
        interrupted.getInstalledRules().length === 3 && !interrupted.storage.wblockRemoveParamDNRVersion);

      const unsupported = makeBackgroundHarness({
        source, passAllNative: true,
        nativeHandler: m => m.action === "getRemoveParamDNRRules"
          ? { ok: true, version: "unsupported", count: 1, rules: [
              { id: 1500000, action: { type: "allow" }, condition: { requestMethods: ["get"] } }
            ] }
          : nativeHandler(m)
      });
      await settle(25);
      check(`[${label}] unsupported redirect protection does not consume the counter quota`,
        unsupported.storage.wblockRemoveParamDNRVersion?.countCount === 2);

      const missing = makeBackgroundHarness({
        source, passAllNative: true, nativeHandler,
        onGetDynamicRules: () => {
          if (missing.getInstalledRules().some(r => r.id === 1660001)) {
            missing.setInstalledRules(missing.getInstalledRules().filter(r => r.id !== 1660001));
          }
        }
      });
      await settle(25);
      check(`[${label}] partial counter install is never marked verified`,
        missing.storage.wblockRemoveParamDNRVersion?.version === rpVer
          && missing.storage.wblockRemoveParamDNRVersion.countVersion === null
          && missing.getInstalledRules().length === rpRules.length);

      const stale = makeBackgroundHarness({
        source, passAllNative: true, dynamicRules: [makeRule(1500999), ...bcRules],
        storage: { wblockRemoveParamDNRVersion: { ...p, version: "older" } },
        nativeHandler: m => m.action === "getBlockedCountDNRRules" ? { ok: false } : nativeHandler(m)
      });
      await settle(25);
      check(`[${label}] a new primary never inherits unavailable counters`,
        stale.getInstalledRules().length === rpRules.length && stale.storage.wblockRemoveParamDNRVersion?.countVersion === null);

      const outage = makeBackgroundHarness({
        source, passAllNative: true, nativeHandler,
        dnrUpdateHandler: u => {
          if (u.addRules?.some(r => r.id === 1660000)) throw new Error("counters unavailable");
        }
      });
      await settle(25);
      check(`[${label}] failed counter install preserves primary receipt and redirect status`,
        outage.storage.wblockRemoveParamDNRVersion?.version === rpVer
          && outage.storage.wblockRemoveParamDNRVersion.countVersion === null
          && outage.nativeMessages.some(m => m.action === "reportRedirectDNRStatus" && m.version === rpVer));

      const hLost = makeBackgroundHarness({ source, passAllNative: true, storage: h.storage, dynamicRules: [], nativeHandler });
      await settle(25);
      hLost.events.onStartup.emit();
      await settle(25);
      check(`[${label}] onStartup reconciles and recovers when Safari lost rules`,
        hLost.getDynamicRulesCalls.some((a) => a.length === 0)
          && hLost.nativeMessages.some((m) => m.action === "getRemoveParamDNRRules" && m.offset === 0 && !m.knownVersion)
          && hLost.getInstalledRules().filter((r) => r.id >= 1500000 && r.id < 1650000).length === 300
          && hLost.getInstalledRules().filter((r) => r.id >= 1660000 && r.id < 1700000).length === 2);

      rpVer = "rp-v2"; rpRules = Array.from({ length: 260 }, (_, i) => makeRule(1500000 + i));
      bcEnabled = false; bcVer = "";
      hCold.resetCounters(); env.advanceMs(61_000); await triggerMsg(hCold);
      check(`[${label}] Version change reuses chunk 0 and updates storage`,
        hCold.nativeMessages.filter((m) => m.action === "getRemoveParamDNRRules" && m.offset === 0).length === 1
          && hCold.nativeMessages.filter((m) => m.action === "getRemoveParamDNRRules" && m.offset === 250).length === 1
          && hCold.storage.wblockRemoveParamDNRVersion.version === "rp-v2"
          && hCold.storage.wblockRemoveParamDNRVersion.count === 260
          && hCold.storage.wblockRemoveParamDNRVersion.countVersion === "false:"
          && hCold.storage.wblockRemoveParamDNRVersion.countCount === 0);

      const hUp = makeBackgroundHarness({ source, passAllNative: true, storage: hCold.storage, dynamicRules: hCold.getInstalledRules(), dnrLimit: 25000, nativeHandler });
      await settle(25);
      check(`[${label}] Runtime capability change bypasses Fast Path 2 and updates runtimeKey`,
        hUp.isRegexSupportedCalls > 0 && hUp.storage.wblockRemoveParamDNRVersion.runtimeKey === "25000:18.4");
    });

    // 3d. Legacy native mock ignoring knownVersion & onInstalled epoch guard
    await withMockEnv(async (env) => {
      const legacy = makeBackgroundHarness({
        source, passAllNative: true,
        nativeHandler: (m) => {
          if (m.action === "getGlobalPrivacyControlState") return { enabled: false };
          if (m.action === "getRemoveParamDNRRules") return { ok: true, version: "legacy-v1", count: 2, rules: [makeRule(1500000), makeRule(1500001)], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
          if (m.action === "getBlockedCountDNRRules") return { ok: true, enabled: false, version: "", count: 0, rules: [] };
          return fallbackDnrReply(m);
        },
      });
      await settle(20);
      legacy.resetCounters(); env.advanceMs(61_000); await triggerMsg(legacy);
      check(`[${label}] Mock ignoring knownVersion still hits Fast Path 1`, legacy.getDynamicRulesCalls.length === 0 && legacy.isRegexSupportedCalls === 0);

      let holdDnr = true;
      let holdGpc = true;
      const dnrIn = deferred(); const dnrGo = deferred();
      const gpcIn = deferred(); const gpcGo = deferred();
      const raced = makeBackgroundHarness({
        source, passAllNative: true,
        dynamicRules: [makeRule(1500000)],
        storage: { wblockRemoveParamDNRVersion: { version: "rp-race", count: 1, countVersion: "false:", countCount: 0, runtimeKey: "30000:18.4" } },
        onGetDynamicRules: async (args) => { if (holdDnr && args.length === 0) { holdDnr = false; dnrIn.resolve(); await dnrGo.promise; } },
        onGetRegisteredScripts: async () => { if (holdGpc) { holdGpc = false; gpcIn.resolve(); await gpcGo.promise; } },
        nativeHandler: (m) => {
          if (m.action === "getGlobalPrivacyControlState") return { enabled: true };
          if (m.action === "getRemoveParamDNRRules") {
            return m.offset === 0 && m.knownVersion === "rp-race"
              ? { ok: true, version: "rp-race", count: 1, rules: [], unchanged: true, ruleIdBase: 1500000, ruleIdLimit: 1650000 }
              : { ok: true, version: "rp-race", count: 1, rules: [makeRule(1500000)], ruleIdBase: 1500000, ruleIdLimit: 1650000 };
          }
          if (m.action === "getBlockedCountDNRRules") return { ok: true, enabled: false, version: "", count: 0, rules: [] };
          return fallbackDnrReply(m);
        },
      });
      await Promise.all([dnrIn.promise, gpcIn.promise]);
      raced.events.onInstalled.emit();
      raced.resetCounters();
      dnrGo.resolve(); gpcGo.resolve();
      await settle(25);
      check(`[${label}] onInstalled mid-flight forces fresh DNR & GPC verification`,
        raced.getDynamicRulesCalls.some((a) => a.length === 0)
          && raced.getDynamicRulesCalls.some((a) => a.length === 1 && a[0]?.ruleIds?.[0] === 1700000));
    });

    // 3e. Combined getExtensionStartupState collapses startup IPCs and skips getDynamicRules()
    await withMockEnv(async () => {
      const hCombo = makeBackgroundHarness({
        source, passAllNative: true, dynamicRules: [makeRule(1500000)],
        storage: {
          "wblock.zapperHasRules.v1": false,
          wblockRemoveParamDNRVersion: { version: "rp-combo", count: 1, countVersion: "false:", countCount: 0, runtimeKey: "30000:18.4", installedRedirects: 0 },
          wblockRedirectDNRStatusReportV2: { version: "rp-combo", installedRedirects: 0, hostAccess: true, privateAccess: false, at: Date.now() },
        },
        nativeHandler: (m) => m.action === "getExtensionStartupState" ? mkStartupResp() : fallbackDnrReply(m),
      });
      await settle(25);
      const startupReqs = hCombo.nativeMessages.filter((m) => m.action === "getExtensionStartupState");
      const splitActions = new Set(["getDynamicScriptsState", "getNoAutoplayState", "getGlobalPrivacyControlState", "getRemoveParamDNRRules", "getBlockedCountDNRRules"]);
      check(`[${label}] getExtensionStartupState collapses startup syncs into 1 IPC with 0 unfiltered getDynamicRules calls`,
        startupReqs.length === 1 && startupReqs[0].knownRemoveParamVersion === "rp-combo" && startupReqs[0].knownBlockedCountVersion === "false:"
          && hCombo.nativeMessages.filter((m) => splitActions.has(m.action)).length === 0
          && hCombo.getDynamicRulesCalls.filter((a) => a.length === 0).length === 0 && hCombo.storageCalls.set === 0);
    });

    // 3f. Dedicated disabled-site DNR slice fast swap, re-enable removal, quota fallback, and protection invariant
    await withMockEnv(async (env) => {
      const makeDisabledRules = (sites) => sites.flatMap((host, i) => [
        mkAllow(1650000 + i * 2, { requestDomains: [host], resourceTypes: ["main_frame", "sub_frame"] }, 20000),
        mkAllow(1650001 + i * 2, { domains: [host] }, 20000),
      ]);
      const rpRules = Array.from({ length: 300 }, (_, i) => makeRule(1500000 + i));
      const bcRules = [makeCountRule(1660000), makeCountRule(1660001)];
      const sliceCount = (h, lo, hi) => h.getInstalledRules().filter((r) => r.id >= lo && r.id < hi).length;
      const page = (m, version, rules, extra) => m.offset === 0 && m.knownVersion === (extra.enabled ? `true:${version}` : version)
        ? { ok: true, version, count: rules.length, rules: [], unchanged: true, ...extra }
        : { ok: true, version, count: rules.length, rules: rules.slice(m.offset, m.offset + m.limit), ...extra };
      let dsVer = "ds-v1", dsRules = makeDisabledRules(["one.example"]);
      const sliceHandler = (m) => {
        if (m.action === "getGlobalPrivacyControlState") return { enabled: false };
        if (m.action === "getRemoveParamDNRRules") return page(m, "rp-v1", rpRules, { ruleIdBase: 1500000, ruleIdLimit: 1650000 });
        if (m.action === "getDisabledSitesDNRRules") return page(m, dsVer, dsRules, { ruleIdBase: 1650000, ruleIdLimit: 1660000 });
        if (m.action === "getBlockedCountDNRRules") return page(m, "bc-v1", bcRules, { enabled: true });
        return fallbackDnrReply(m);
      };
      const hDS = makeBackgroundHarness({ source, passAllNative: true, permissions: { '{"origins":["*://*/*"]}': true }, isAllowedIncognito: true, nativeHandler: sliceHandler });
      await settle(25);
      check(`[${label}] initial install writes disabledVersion/disabledIDs and all 3 slices`,
        hDS.storage.wblockRemoveParamDNRVersion?.disabledVersion === "ds-v1" && hDS.storage.wblockRemoveParamDNRVersion?.disabledCount === 2
          && hDS.storage.wblockRemoveParamDNRVersion?.disabledIDs === "1650000,1650001"
          && sliceCount(hDS, 1650000, 1660000) === 2 && sliceCount(hDS, 1500000, 1650000) === 300 && sliceCount(hDS, 1660000, 1700000) === 2);

      dsVer = "ds-v2"; dsRules = makeDisabledRules(["one.example", "two.example"]);
      hDS.resetCounters(); env.advanceMs(61_000); await triggerMsg(hDS);
      check(`[${label}] site-toggle fast swap updates only disabled-site slice with 0 unfiltered getDynamicRules`,
        hDS.dnrUpdates.length === 1 && hDS.dnrUpdates[0].removeRuleIds?.length === 2 && hDS.dnrUpdates[0].addRules?.length === 4
          && hDS.dnrUpdates[0].addRules.every((r) => r.id >= 1650000 && r.id < 1660000)
          && hDS.getDynamicRulesCalls.filter((a) => a.length === 0).length === 0
          && !hDS.nativeMessages.some((m) => m.action === "reportRedirectDNRStatus")
          && sliceCount(hDS, 1650000, 1660000) === 4 && sliceCount(hDS, 1500000, 1650000) === 300 && sliceCount(hDS, 1660000, 1700000) === 2
          && hDS.storage.wblockRemoveParamDNRVersion?.disabledIDs === "1650000,1650003");

      dsVer = "ds-v3"; dsRules = [];
      hDS.resetCounters(); env.advanceMs(61_000); await triggerMsg(hDS);
      check(`[${label}] re-enabling last disabled site clears disabled slice without touching base or counters`,
        hDS.dnrUpdates.length === 1 && hDS.dnrUpdates[0].removeRuleIds?.length === 4 && (hDS.dnrUpdates[0].addRules?.length ?? 0) === 0
          && hDS.getDynamicRulesCalls.some((a) => a.length === 1 && a[0]?.ruleIds?.length === 4 && a[0].ruleIds.includes(1650000))
          && hDS.getDynamicRulesCalls.filter((a) => a.length === 0).length === 0
          && sliceCount(hDS, 1650000, 1660000) === 0 && sliceCount(hDS, 1500000, 1650000) === 300 && sliceCount(hDS, 1660000, 1700000) === 2
          && hDS.storage.wblockRemoveParamDNRVersion?.disabledIDs === "");

      dsVer = "ds-v4"; dsRules = makeDisabledRules(["fallback.example"]);
      let failFastSwapOnce = true;
      const hFallback = makeBackgroundHarness({
        source, passAllNative: true, storage: hDS.storage, dynamicRules: hDS.getInstalledRules(), nativeHandler: sliceHandler,
        dnrUpdateHandler: (u) => { if (failFastSwapOnce && u.addRules?.some((r) => r.id === 1650000)) { failFastSwapOnce = false; throw new Error("Quota exceeded"); } },
      });
      await settle(25);
      check(`[${label}] fast swap failure falls back to full reconcile and installs disabled rules`,
        hFallback.getDynamicRulesCalls.some((a) => a.length === 0) && sliceCount(hFallback, 1650000, 1660000) === 2
          && hFallback.storage.wblockRemoveParamDNRVersion?.disabledVersion === "ds-v4");

      const hRejectedDS = makeBackgroundHarness({
        source, passAllNative: true, nativeHandler: sliceHandler,
        dnrUpdateHandler: (u) => { if (u.addRules?.some((r) => r.id === 1650000)) throw new Error("Rule with id 1650000 is invalid."); },
      });
      await settle(25);
      check(`[${label}] rejected disabled-site allow rule clears rp and counter rules`,
        hRejectedDS.getInstalledRules().length === 0 && !hRejectedDS.storage.wblockRemoveParamDNRVersion);

      const hStartupDS = makeBackgroundHarness({
        source, passAllNative: true, dynamicRules: [...rpRules.slice(0, 1), ...makeDisabledRules(["startup.example"])],
        storage: {
          "wblock.zapperHasRules.v1": false,
          wblockRemoveParamDNRVersion: { version: "rp-combo", count: 1, disabledVersion: "ds-combo", disabledCount: 2,
            disabledIDs: "1650000,1650001", countVersion: "false:", countCount: 0, runtimeKey: "30000:18.4", installedRedirects: 0 },
          wblockRedirectDNRStatusReportV2: { version: "rp-combo", installedRedirects: 0, hostAccess: true, privateAccess: false, at: Date.now() },
        },
        nativeHandler: (m) => m.action === "getExtensionStartupState" ? mkStartupResp({
          disabledSitesDNR: { ok: true, version: "ds-combo", count: 2, rules: [], unchanged: true, ruleIdBase: 1650000, ruleIdLimit: 1660000 },
        }) : fallbackDnrReply(m),
      });
      await settle(25);
      check(`[${label}] getExtensionStartupState passes knownDisabledSitesVersion with 0 split IPCs`,
        hStartupDS.nativeMessages.find((m) => m.action === "getExtensionStartupState")?.knownDisabledSitesVersion === "ds-combo"
          && !hStartupDS.nativeMessages.some((m) => m.action === "getDisabledSitesDNRRules")
          && hStartupDS.getDynamicRulesCalls.filter((a) => a.length === 0).length === 0);
    });
  }
}

// 4. Action state (startup, per-site disable/re-enable, tab isolation, pause/resume, unsupported, race, query fallback).
for (const [label, filePath] of BACKGROUND_FILES) {
  const source = readFileSync(filePath, "utf8");
  const tabs = [
    { id: 1, active: true, url: "https://example.com/" },
    { id: 2, active: true, url: "https://other.example/" },
    { id: 3, active: false, url: "https://background.example/" },
  ];
  let actionLookups = 0;
  const disabledHosts = new Set();
  let paused = false;
  let delayMs = 0;
  const h = makeBackgroundHarness({
    source, tabs, withDNR: false,
    nativeHandler: async (m) => {
      if (delayMs && (m.action === "getBlockingPausedState" || m.action === "getBlockingState")) await sleep(delayMs);
      if (m.action === "getBlockingPausedState" || m.action === "getBlockingState") actionLookups += 1;
      if (m.action === "getBlockingPausedState") return { paused };
      if (m.action === "getBlockingState") return { disabled: disabledHosts.has(m.host), paused };
      return undefined;
    },
  });
  await settle();
  const checkAction = (id, disabled, supported = true, title = "") => {
    const a = h.actionState(id);
    assert.equal(a.enabled, supported, "site disable must leave popup accessible");
    assert.equal(a.popup, supported ? `pages/popup/popup.html?tabId=${id}` : "");
    assert.equal(a.title, `wBlock Scripts${title ? ` — ${title}` : ""}`);
    for (const size of [48, 96, 128, 256, 512]) {
      const expected = `assets/images/icon-${disabled ? "disabled-" : ""}${size}.png`;
      assert.equal(a.icon[size], expected);
      assert.ok(existsSync(path.join(resDir, expected)), expected);
    }
  };
  const refresh = async () => assert.equal((await h.onMessage({ action: "wblock:clearCache" }, {})).ok, true);

  checkAction(1, false); checkAction(2, false);
  h.events.onTabUpdated.emit(3, { status: "complete" }, tabs[2]);
  await settle();
  assert.deepEqual(h.actionState(3), { popup: "pages/popup/popup.html?tabId=3" });
  assert.equal(actionLookups, 2, "only active tabs cost one native lookup each");
  await Promise.all(h.events.onTabActivated.emit({ tabId: 3 }));
  checkAction(3, false);

  disabledHosts.add("example.com"); await refresh(); checkAction(1, true, true, "Disabled"); checkAction(2, false);
  paused = true; await refresh(); checkAction(1, true, true, "Paused"); checkAction(2, true, true, "Paused"); assert.equal(h.actionState(2).badge, "II");
  paused = false; await refresh(); checkAction(1, true, true, "Disabled"); checkAction(2, false); assert.equal(h.actionState(2).badge, "");
  disabledHosts.clear(); await refresh(); checkAction(1, false);

  tabs[0].url = "about:blank";
  h.events.onTabUpdated.emit(1, { url: tabs[0].url }, tabs[0]);
  await settle();
  checkAction(1, true, false, "Unsupported");
  tabs[0].url = "https://example.com/";
  await Promise.all(h.events.onTabActivated.emit({ tabId: 1 }));
  checkAction(1, false);

  delayMs = 20;
  tabs[0].url = "https://example.com/next";
  h.events.onTabUpdated.emit(1, { status: "complete" }, tabs[0]);
  tabs[0].url = "favorites://";
  h.events.onTabUpdated.emit(1, { url: tabs[0].url }, tabs[0]);
  await sleep(60);
  checkAction(1, true, false, "Unsupported");
  delayMs = 0;

  let rejectedQueries = 0;
  const fb = makeBackgroundHarness({
    source, tabs: [{ id: 10, active: true, url: "https://example.com/" }],
    actionOverrides: {
      setPopup: async ({ tabId, popup }) => {
        if (popup.includes("?")) { rejectedQueries += 1; throw new Error("popup resource not found"); }
        fb.actionState(tabId).popup = popup;
      },
    },
  });
  await settle();
  check(`[${label}] action state, tab isolation, pause/resume, unsupported race, and setPopup query fallback`,
    rejectedQueries === 1 && fb.actionState(10).popup === "pages/popup/popup.html");
}

// 5. Shut-out tab recovery (both canonical & minified).
{
  const tab = { id: 7, index: 2, active: true, windowId: 1, url: "https://example.com/page" };
  for (const [label, filePath] of BACKGROUND_FILES) {
    const source = readFileSync(filePath, "utf8");
    const loadShutOut = ({ probe = null, allowed = true, refused = true } = {}) => {
      let live;
      const h = makeBackgroundHarness({
        source, permissions: allowed,
        tabsGet: () => live,
        tabMessageHandler: async () => { if (!probe) throw new Error("Could not establish connection"); return probe; },
        executeScript: async () => { if (refused) throw new Error("Invalid call to scripting.executeScript(). Could not execute script on this tab."); return [{ result: true }]; },
      });
      return {
        h,
        complete: async (t) => { live = t; h.events.onTabUpdated.emit(t.id, { status: "complete" }, t); await settle(20); },
      };
    };

    for (const reason of ["closed", "removed during probe", "navigated", "loading", "closed during creation"]) {
      const p = loadShutOut();
      await settle(20);
      const { h } = p;
      const create = h.browser.tabs.create;
      if (reason === "closed") h.browser.tabs.get = async () => { throw new Error("No such tab"); };
      if (reason === "navigated") h.browser.tabs.get = async () => ({ ...tab, url: tab.url + "/next" });
      if (reason === "loading") h.browser.tabs.get = async () => ({ ...tab, status: "loading" });
      if (reason === "closed during creation") {
        h.browser.tabs.create = async props => {
          const replacement = await create(props);
          h.events.onTabRemoved.emit(tab.id);
          return replacement;
        };
      }
      const completing = p.complete(tab);
      if (reason === "removed during probe") h.events.onTabRemoved.emit(tab.id);
      await completing;
      const creating = reason === "closed during creation";
      check(`[${label}] recovery leaves original alone and no copy open when ${reason}`,
        h.tabsCreated.length === Number(creating)
          && JSON.stringify(h.tabsRemoved) === JSON.stringify(creating ? [101] : []));
    }

    const page = loadShutOut();
    await settle(20);
    await page.complete(tab);
    assert.deepEqual(page.h.tabsCreated, [{ url: tab.url, index: 3, active: true, windowId: 1 }]);
    assert.deepEqual(page.h.tabsRemoved, [7]);
    await page.complete({ ...tab, id: 8 });
    assert.equal(page.h.tabsCreated.length, 2);
    await page.complete({ ...tab, id: 102 });
    await page.complete({ ...tab, id: 9 });
    assert.equal(page.h.tabsCreated.length, 2, "replacement and permanently refused site stay put");
    await page.complete({ ...tab, id: 10, url: "https://other.example/" });
    assert.equal(page.h.tabsCreated.length, 3);

    for (const [why, opts, t] of [
      ["probe answered", { probe: { ok: true } }, tab],
      ["site not allowed", { allowed: false }, tab],
      ["executeScript accepted", { refused: false }, tab],
      ["non-web page", {}, { ...tab, url: "about:blank" }],
    ]) {
      const p = loadShutOut(opts);
      await settle(20);
      await p.complete(t);
      assert.equal(p.h.tabsCreated.length + p.h.tabsRemoved.length, 0, `${why} leaves tab alone`);
    }

    const priv = loadShutOut();
    await settle(20);
    await priv.complete({ ...tab, incognito: true, windowId: 9 });
    check(`[${label}] shut-out tab moves, avoids loops, respects guards, and preserves private window`,
      JSON.stringify(priv.h.tabsCreated) === JSON.stringify([{ url: tab.url, index: 3, active: true, windowId: 9 }]));
  }
}

// 6. Popup-only ($popup) rules.
{
  const tabs = new Map([[1, { id: 1, url: "https://example.com/page#section" }]]);
  const requests = [];
  let response = { popup_blocked: true };
  let beforeResponse = () => {};
  const h = makeBackgroundHarness({
    source: canonicalSource,
    tabsGet: (id) => tabs.get(id),
    nativeHandler: async (m) => {
      const url = m?.payload?.url;
      if (typeof url === "string" && url.startsWith("wbe-popup-")) {
        requests.push(url);
        beforeResponse();
        return { payload: { ...response } };
      }
      return undefined;
    },
  });
  const create = async (id, url, openerTabId) => {
    tabs.set(id, { id, url, openerTabId });
    h.events.onTabCreated.emit({ id, url });
    await settle(10);
  };
  await create(2, "https://ads.test/", undefined);
  await create(3, "about:blank", 1);
  assert.deepEqual(h.tabsRemoved, []);
  tabs.get(3).url = "https://ads.test/";
  h.events.onTabUpdated.emit(3, { url: "https://ads.test/" });
  await settle(10);
  assert.deepEqual(h.tabsRemoved, [3]);
  assert.equal(requests[0], "wbe-popup-https://example.com/page#https://ads.test/");

  for (const st of [{ disabled: true }, { paused: true }, { popup_blocked: false }]) {
    response = { popup_blocked: true, ...st };
    await create(4, "https://ads.test/", 1);
    assert.deepEqual(h.tabsRemoved, [3]);
  }
  response = { popup_blocked: true };
  beforeResponse = () => { tabs.get(5).url = "https://news.test/"; };
  await create(5, "https://ads.test/", 1);
  assert.deepEqual(h.tabsRemoved, [3]);

  // Redirected popup & redirect racing native lookup & opener navigating away
  response = { popup_blocked: false }; beforeResponse = () => {};
  await create(6, "about:blank", 1);
  tabs.get(6).url = "https://redirect.test/"; h.events.onTabUpdated.emit(6, { url: "https://redirect.test/" }); await settle(10);
  response = { popup_blocked: true };
  tabs.get(6).url = "https://ads.test/"; h.events.onTabUpdated.emit(6, { url: "https://ads.test/" }); await settle(10);
  assert.deepEqual(h.tabsRemoved, [3, 6]);

  beforeResponse = () => {
    beforeResponse = () => {};
    tabs.get(7).url = "https://ads.test/landing";
    h.events.onTabUpdated.emit(7, { url: "https://ads.test/landing" });
  };
  await create(7, "https://ads.test/", 1);
  assert.deepEqual(h.tabsRemoved, [3, 6, 7]);

  await create(8, "about:blank", 1);
  tabs.get(1).url = "https://elsewhere.test/";
  tabs.get(8).url = "https://ads.test/";
  h.events.onTabUpdated.emit(8, { url: "https://ads.test/" });
  await settle(10);
  assert.equal(requests.at(-1), "wbe-popup-https://example.com/page#https://ads.test/");

  for (const [id, url] of [[9, "blob:https://hqq.tv/1"], [10, "data:text/html,<p>ad</p>"]]) {
    await create(id, url, 1);
    assert.equal(requests.at(-1), `wbe-popup-https://elsewhere.test/#${url}`);
  }
  check("$popup creation, delayed URL, redirects, original opener, and blob:/data: targets",
    JSON.stringify(h.tabsRemoved) === JSON.stringify([3, 6, 7, 8, 9, 10]));
}

for (const [label, source] of [['source', canonicalSource], ['bundle', bundleSource]]) {
  let expensive = false, id = 'first';
  const h = makeBackgroundHarness({ source, nativeHandler: m =>
    m.action === 'getYouTubeNetwork' ? { expensive } : emptyPayload });
  const request = (url = 'https://m.youtube.com/watch?v=first') => h.onMessage(
    { action: 'wblock:youtubeQuality' }, { tab: { id: 9 }, frameId: 0, url });
  await request();
  assert.ok(!h.nativeMessages.some(m => m.action === 'getYouTubeNetwork'));
  Object.assign(h.storage, { youtubeWifi: 2160, youtubeMobile: 1440 });
  await request('https://notyoutube.com/');
  assert.ok(!h.nativeMessages.some(m => m.action === 'getYouTubeNetwork'));
  const calls = [];
  const player = {
    classList: { contains: () => false }, getVideoData: () => ({ video_id: id }),
    getAvailableQualityLevels: () => ['hd720', 'hd2160', 'hd1080'],
    setPlaybackQualityRange: (...args) => calls.push(args),
  };
  const play = async () => {
    await request();
    const injection = h.executed.at(-1);
    assert.equal(injection?.world, 'MAIN');
    vm.runInNewContext(`(${injection.func})(...args)`, { args: injection.args,
      location: { hostname: 'm.youtube.com' }, document: { querySelector: () => player } });
  };
  await play();
  await play(); // Resuming must not undo a manual selection.
  id = 'next';
  expensive = true;
  await play();
  assert.deepEqual(calls, [['hd2160', 'hd2160'], ['hd1080', 'hd1080']]);
  check(`[${label}] YouTube presets follow network cost, fall back and apply once per video`, true);
}

// 9. Scanner hardening: GPC/CSP priority 19000 (HJA3C9JQ), scoped DNR allow fallback & retry cap & summary log
//    (TG2L4EZP/U4U7GN03/NOJS8MY1), diagnostic privacy (PGUDI2ZP), redirect-guard localStorage/debug hardening (M2T5F1WJ).
{
  const cspRules = JSON.parse(readRepo("wBlock Scripts (iOS)", "Resources", "rules", "csp_strip_rules.json"));
  const gpcPri = makeBackgroundHarness({ source: canonicalSource, nativeHandler: (m) => (m.action === "getGlobalPrivacyControlState" ? { enabled: true } : undefined) });
  await settle(20);
  check("GPC and YouTube CSP strip rules use priority 19000 above list exceptions (HJA3C9JQ)",
    gpcPri.dnrUpdates.flatMap((u) => u.addRules || []).find((r) => r.id === 1700000)?.priority === 19000
      && cspRules.find((r) => r.id === 1)?.priority === 19000);

  const mixedRules = [
    mkAllow(1500001, { regexFilter: "(bad", urlFilter: "^x=" }, 100),
    mkRP(1500002, "a", { urlFilter: "^a=" }, 50),
    mkRP(1500003, "b", { urlFilter: "^b=" }, 500),
    mkRP(1500004, "c", { urlFilter: "caf\u00e9" }, 500),
  ];
  const scopedDnr = makeBackgroundHarness({
    source: canonicalSource, dnrRegexSupported: ({ regex }) => ({ isSupported: regex !== "(bad" }), removeParamHandler: rpPage("scoped", mixedRules),
  });
  await settle(25);
  const installedIds = scopedDnr.getInstalledRules().map((r) => r.id);
  const badBatch = Array.from({ length: 40 }, (_, i) => mkRP(1500100 + i, "p", { urlFilter: `^p${i}=` }));
  const halveDnr = makeBackgroundHarness({
    source: canonicalSource, removeParamHandler: rpPage("halve", badBatch),
    dnrUpdateHandler: async (u) => { if (u.addRules?.length > 10) throw new Error(`Invalid rule with id ${u.addRules[0].id}`); },
  });
  await settle(25);
  const rejectLogs = halveDnr.nativeMessages.filter((m) => m.action === "logExtensionDiagnostic" && m.fields?.event === "dnr_rule_rejected");
  check("DNR preserves higher-priority redirects, filters non-ASCII, halves past 16 rejections, and aggregates logs (TG2L4EZP/U4U7GN03/NOJS8MY1)",
    installedIds.length === 1 && installedIds[0] === 1500003 && halveDnr.dnrUpdates.length < 25 && rejectLogs.length === 1);

  const privDiag = makeBackgroundHarness({ source: canonicalSource, tabs: [{ id: 1, url: "safari-extension://secret-host/private-path", active: true }] });
  await settle(20);
  const supDiag = privDiag.nativeMessages.find((m) => m.action === "logExtensionDiagnostic" && m.fields?.event === "support_decision");
  check("support_decision diagnostic omits url and host (PGUDI2ZP)",
    supDiag?.fields?.protocol === "safari-extension:" && !("url" in supDiag.fields) && !("host" in supDiag.fields));

  const rgSrc = readRepo("wBlock Scripts (iOS)", "Resources", "redirect-guard.js");
  let navHandler = null, blocked = false;
  const rgStyles = [];
  const makeEl = () => {
    const props = {};
    const el = {
      setAttribute() {}, appendChild() {}, addEventListener() {},
      attachShadow: () => ({ appendChild() {}, querySelector: () => null }),
      style: { setProperty(k, v) { props[k] = v; } },
      _props: props,
    };
    rgStyles.push(props);
    return el;
  };
  const rgCtx = vm.createContext({
    location: { protocol: "https:", hostname: "site.example", pathname: "/", href: "https://site.example/" },
    localStorage: { getItem: () => "1", setItem() {}, removeItem() {} },
    navigation: { addEventListener: (_t, fn) => { navHandler = fn; } },
    visualViewport: { scale: 0.4, addEventListener() {}, removeEventListener() {} },
    document: { documentElement: null, body: null, addEventListener() {}, querySelectorAll: () => [], createTextNode: () => ({}), createElement: makeEl },
    MutationObserver: class { observe() {} }, addEventListener() {}, removeEventListener() {}, URL, Object, Date, Math, performance: { now: () => 1000 },
  });
  rgCtx.window = rgCtx.top = rgCtx.globalThis = rgCtx;
  vm.runInContext(rgSrc, rgCtx);
  navHandler?.({ destination: { url: "https://evil.example/" }, navigationType: "push", userInitiated: false, cancelable: true, preventDefault: () => { blocked = true; } });
  check("redirect-guard ignores localStorage trusted flag and removes debug bypasses (M2T5F1WJ)",
    blocked && rgCtx.__wblockRedirectGuardDebug.state().trusted === false
      && !("trustSite" in rgCtx.__wblockRedirectGuardDebug) && !("allowPending" in rgCtx.__wblockRedirectGuardDebug));
  check("redirect-guard scales blocked banner for zoomed-out non-viewport pages (#1287)",
    rgStyles.some((p) => p.left === "40px") && rgStyles.some((p) => p["--s"] === "2.5"));

  const guardInstallsOn = (href) => {
    const { protocol, hostname, pathname } = new URL(href);
    const ctx = vm.createContext({
      location: { protocol, hostname, pathname, href },
      navigation: { addEventListener() {} },
      document: { documentElement: null, body: null, addEventListener() {}, querySelectorAll: () => [] },
      MutationObserver: class { observe() {} }, addEventListener() {}, URL, Object, Date, Math, performance: { now: () => 1000 },
    });
    ctx.window = ctx.top = ctx.globalThis = ctx;
    vm.runInContext(rgSrc, ctx);
    return ctx.__wblockRedirectGuardInstalled === true;
  };
  check("redirect-guard skips YouTube /redirect outbound bounce pages (#1287)",
    !guardInstallsOn("https://www.youtube.com/redirect?q=https%3A%2F%2Fstore.steampowered.com%2F&html_redirect=1"));
  check("redirect-guard skips t.co link pages but still covers X and lookalike hosts (#1297)",
    !guardInstallsOn("https://t.co/fvPnva7p4Y") && guardInstallsOn("https://x.com/home") && guardInstallsOn("https://not-t.co/fvPnva7p4Y"));
}

// 10. Safari address-bar search redirects respect per-rule priority (keyword rules beat general search redirect, #1270).
for (const [label, source] of [["extension-src", canonicalSource], ["bundle", bundleSource]]) {
  const searchRedirects = [
    {
      patterns: [
        "^https?://www\\.google\\.(?:com|cn|com\\.hk)/search\\?(?:.*&)?client=safari&(?:.*&)?q=([^&]+)(?:&.*)?$",
        "^https?://www\\.google\\.(?:com|cn|com\\.hk)/search\\?(?:.*&)?q=([^&]+)&(?:.*&)?client=safari(?:&.*)?$",
      ],
      isCaseSensitive: false,
      replacement: "https://kagi.com/search?q=$1",
      excludePatterns: [],
      priority: 1,
    },
    {
      patterns: [
        "^https?://www\\.google\\.(?:com|cn|com\\.hk)/search\\?(?:.*&)?client=safari&(?:.*&)?q=wiki(?:\\+|%20)([^&]+)(?:&.*)?$",
        "^https?://www\\.google\\.(?:com|cn|com\\.hk)/search\\?(?:.*&)?q=([^&]+)(?:\\+|%20)wiki&(?:.*&)?client=safari(?:&.*)?$",
      ],
      isCaseSensitive: false,
      replacement: "https://en.wikipedia.org/wiki/Special:Search?search=$1",
      excludePatterns: [],
      priority: 10,
    },
  ];
  const h = makeBackgroundHarness({
    source,
    removeParamHandler: (m) => rpPage("sr-prio", [], { ...(m.offset === 0 ? { searchRedirects } : {}) })(m),
  });
  await settle(25);
  h.events.onTabUpdated.emit(10, { url: "https://www.google.com/search?client=safari&rls=en&q=wiki+Swift&ie=UTF-8" }, { id: 10, url: "https://www.google.com/search?client=safari&rls=en&q=wiki+Swift&ie=UTF-8" });
  h.events.onTabUpdated.emit(11, { url: "https://www.google.com/search?q=Swift+wiki&client=safari" }, { id: 11, url: "https://www.google.com/search?q=Swift+wiki&client=safari" });
  h.events.onTabUpdated.emit(12, { url: "https://www.google.com/search?client=safari&q=hello+world" }, { id: 12, url: "https://www.google.com/search?client=safari&q=hello+world" });
  await settle(25);
  const byTab = new Map(h.tabUpdates.map((u) => [u.tabId, u.props?.url]));
  check(`[${label}] searchRedirects sort by priority so keyword search beats general engine redirect (#1270)`,
    byTab.get(10) === "https://en.wikipedia.org/wiki/Special:Search?search=Swift"
      && byTab.get(11) === "https://en.wikipedia.org/wiki/Special:Search?search=Swift"
      && byTab.get(12) === "https://kagi.com/search?q=hello+world");
}

// 11. `${decode:1}` redirects decode the destination a forwarding page carries (#1299).
for (const [label, source] of [["extension-src", canonicalSource], ["bundle", bundleSource]]) {
  const rule = (pattern, replacement) => ({ patterns: [pattern], isCaseSensitive: false, replacement, excludePatterns: [], priority: 1 });
  const h = makeBackgroundHarness({
    source,
    removeParamHandler: (m) => rpPage("sr-decode", [], { ...(m.offset === 0 ? { searchRedirects: [
      rule("^https://forward\\.example/\\?(?:.*&)?url=([^&#]+).*$", "${decode:1}"),
      rule("^https://two\\.example/([a-z]+)/([^/]+)$", "https://$1${decode:2}/x"),
      rule("^https://copy\\.example/(.+)$", "https://copied.example/$1"),
    ] } : {}) })(m),
  });
  await settle(25);
  const visit = (id, url) => h.events.onTabUpdated.emit(id, { url }, { id, url });
  visit(20, "https://forward.example/?a=1&url=https%3A%2F%2Fexample.com%2Fa%2Fb.html%3Fq%3D1%2526&b=2");
  visit(21, "https://forward.example/?url=https%3A%2F%2Fexample.com%2F%E0%A4%A");
  visit(22, "https://forward.example/?url=javascript%3Aalert(1)");
  visit(23, "https://forward.example/?url=not-a-url");
  visit(24, "https://two.example/sub/%2Eexample");
  visit(25, "https://copy.example/a%2Fb");
  // Nested forwarders unwrap one level at a time.
  visit(26, "https://forward.example/?url=https%3A%2F%2Fforward.example%2F%3Furl%3Dhttps%253A%252F%252Fexample.com%252Fc");
  await settle(25);
  const byTab = new Map(h.tabUpdates.map((u) => [u.tabId, u.props?.url]));
  check(`[${label}] \${decode:1} redirects to the decoded destination and leaves $1 encoded (#1299)`,
    byTab.get(20) === "https://example.com/a/b.html?q=1%26"
      && byTab.get(24) === "https://sub.example/x"
      && byTab.get(25) === "https://copied.example/a%2Fb"
      && byTab.get(26) === "https://forward.example/?url=https%3A%2F%2Fexample.com%2Fc");
  check(`[${label}] \${decode:1} ignores broken encoding and non-web destinations (#1299)`,
    !byTab.has(21) && !byTab.has(22) && !byTab.has(23));
}

suite.finish();
