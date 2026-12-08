// Exercises popup initialization and refresh behavior for userscript site state.
// Run: node scripts/test_popup_userscript_site_state.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const repoRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const popupPath = path.join(repoRoot, "wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
let popupSource = readFileSync(popupPath, "utf8");
popupSource = popupSource.replace(
  "const load = refreshUi();",
  "const load = globalThis.__popupInitPromise = refreshUi();"
);

let failures = 0;
const check = (name, condition) => {
  console.log(`${condition ? "PASS" : "FAIL"}: ${name}`);
  if (!condition) failures += 1;
};

function makeClassList() {
  const classes = new Set();
  return {
    add(...names) { for (const name of names) classes.add(name); },
    remove(...names) { for (const name of names) classes.delete(name); },
    contains(name) { return classes.has(name); },
    toggle(name, force) {
      const enabled = force === undefined ? !classes.has(name) : Boolean(force);
      if (enabled) classes.add(name);
      else classes.delete(name);
      return enabled;
    },
    toString() { return [...classes].join(" "); },
  };
}

function makeElement(tagName = "div", id = "") {
  const listeners = new Map();
  const attributes = new Map();
  const element = {
    id,
    tagName: tagName.toUpperCase(),
    localName: tagName.toLowerCase(),
    hidden: false,
    disabled: false,
    checked: false,
    textContent: "",
    className: "",
    type: "",
    href: "",
    htmlFor: "",
    children: [],
    parentNode: null,
    dataset: {},
    style: {},
    scrollTop: 0,
    classList: makeClassList(),
    appendChild(child) {
      child.parentNode = this;
      this.children.push(child);
      return child;
    },
    replaceChildren(...nodes) {
      this.innerHtmlSetCount = (this.innerHtmlSetCount || 0) + 1;
      this.children = [];
      for (const child of nodes) this.appendChild(child);
    },
    setAttribute(name, value) {
      attributes.set(name, String(value));
      if (name === "id") this.id = String(value);
      if (name === "class") this.className = String(value);
      if (name.startsWith("data-")) {
        const key = name.slice(5).replace(/-([a-z])/g, (_, letter) => letter.toUpperCase());
        this.dataset[key] = String(value);
      }
    },
    getAttribute(name) {
      if (name === "id") return this.id || null;
      if (name === "class") return this.className || null;
      return attributes.get(name) ?? null;
    },
    removeAttribute(name) {
      attributes.delete(name);
      if (name === "aria-busy") delete this.dataset.ariaBusy;
    },
    addEventListener(type, listener) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(listener);
    },
    removeEventListener(type, listener) {
      listeners.set(type, (listeners.get(type) || []).filter((candidate) => candidate !== listener));
    },
    dispatchEvent(event) {
      event.target ??= this;
      event.currentTarget = this;
      for (const listener of listeners.get(event.type) || []) listener.call(this, event);
      if (event.bubbles !== false && this.parentNode) this.parentNode.dispatchEvent(event);
      return true;
    },
    contains(candidate) {
      for (let node = candidate; node; node = node.parentNode) {
        if (node === this) return true;
      }
      return false;
    },
    closest(selector) {
      for (let node = this; node; node = node.parentNode) {
        if (selector === "input.userscript-toggle") {
          const classes = String(node.className || "").split(/\s+/);
          if (node.localName === "input" && classes.includes("userscript-toggle")) return node;
        }
        if (selector === "input.filter-scope-toggle") {
          const classes = String(node.className || "").split(/\s+/);
          if (node.localName === "input" && classes.includes("filter-scope-toggle")) return node;
        }
        if (selector === "button.rule-delete") {
          const classes = String(node.className || "").split(/\s+/);
          if (node.localName === "button" && classes.includes("rule-delete")) return node;
        }
        if (selector === "button.command-btn") {
          const classes = String(node.className || "").split(/\s+/);
          if (node.localName === "button" && classes.includes("command-btn")) return node;
        }
      }
      return null;
    },
    focus() {},
  };
  Object.defineProperty(element, "innerHTML", {
    set() {
      element.innerHtmlSetCount = (element.innerHtmlSetCount || 0) + 1;
      element.children = [];
    },
    get() { return ""; },
  });
  element.innerHtmlSetCount = 0;
  return element;
}

const documentListeners = new Map();
const elements = new Map();
const requiredIds = [
  "blocking-status",
  "enable-toggle",
  "site-enabled-toggle",
  "userscripts-site-toggle",
  "error",
  "filter-update-status",
  "no-autoplay-enabled-toggle",
  "no-autoplay-site-row",
  "no-autoplay-site-toggle",
  "autoplay-override-meta",
  "autoplay-override-text",
  "autoplay-override-reset",
  "filter-lists-section",
  "filter-lists-toggle",
  "filter-lists-panel",
  "filter-lists-count",
  "filter-lists-mode-label",
  "filter-lists-mode",
  "filter-lists-list",
  "filter-lists-empty",
  "cosmetic-site-row",
  "cosmetic-site-toggle",
  "cosmetic-override-meta",
  "cosmetic-override-text",
  "cosmetic-override-reset",
  "site-overrides-footer",
  "site-overrides-summary",
  "open-site-overrides",
  "paused-prompt",
  "paused-prompt-message",
  "paused-prompt-title",
  "resume-blocking",
  "site-host",
  "update-filters",
  "userscript-commands",
  "userscripts-count",
  "userscripts-empty",
  "userscripts-list",
  "userscripts-panel",
  "userscripts-section",
  "userscripts-toggle",
  "popup-body",
  "zapper-activate",
  "zapper-clear",
  "zapper-count",
  "zapper-enabled-toggle",
  "zapper-rules",
  "zapper-rules-panel",
  "zapper-rules-toggle",
];
for (const id of requiredIds) elements.set(id, makeElement("div", id));
for (const id of ["enable-toggle", "no-autoplay-enabled-toggle", "no-autoplay-site-toggle", "cosmetic-site-toggle", "userscripts-toggle", "zapper-enabled-toggle"]) {
  elements.get(id).localName = "input";
  elements.get(id).tagName = "INPUT";
}
for (const id of ["resume-blocking", "update-filters", "zapper-activate", "zapper-clear", "zapper-rules-toggle", "filter-lists-toggle", "filter-lists-mode", "cosmetic-override-reset", "autoplay-override-reset", "open-site-overrides"]) {
  elements.get(id).localName = "button";
  elements.get(id).tagName = "BUTTON";
}
elements.get("userscripts-panel").hidden = true;
elements.get("zapper-rules-panel").hidden = true;
elements.get("filter-lists-panel").hidden = true;
elements.get("cosmetic-override-meta").hidden = true;
elements.get("cosmetic-override-reset").hidden = true;
elements.get("autoplay-override-meta").hidden = true;
elements.get("autoplay-override-reset").hidden = true;
elements.get("site-overrides-footer").hidden = true;

const storage = new Map();
const nativeMessages = [];
const runtimeMessages = [];
const tabMessages = [];
const reloads = [];
const siteScripts = [
  { id: "script-enabled", name: "Enabled Script", disabledForSite: false, running: true },
  { id: "script-disabled", name: "Disabled Script", disabledForSite: true, running: false },
];

let componentsDisabled = false;
let filterDisabled = true;
let whitelisted = false;
let paused = false;
let rejectCombined = false;
let relayAsleep = false;
let failAfterCombinedSave = false;
let combinedApplyWarning = false;
let zapperMutationResponse = { ok: true, disabled: true };
let zapperRules = [];
let noAutoplayGlobalEnabled = true;
let noAutoplaySiteAllowedOverride = null;
let cosmeticGlobalEnabled = true;
let cosmeticSiteEnabled = true;
let cosmeticRequiresFullApply = false;
let siteStateHook = null;
let supportBatchedPopupState = false;
let batchedPopupHook = null;
const tabListeners = { activated: [], updated: [] };
const sandbox = {
  browser: {
    i18n: { getMessage: () => "" },
    runtime: {
      getPlatformInfo: async () => ({ os: "mac" }),
      sendMessage: async (message) => {
        runtimeMessages.push(message);
        if (message?.action === "wblock:popup:nativeMessage") {
          if (relayAsleep) return undefined;
          return { ok: true, response: await nativeHandler(message.message) };
        }
        if (message?.action === "wblock:filterUpdate:getStatus") return { ok: true, state: "idle" };
        if (message?.action === "wblock:installRemoveParamDNRRules") return { ok: true };
        if (message?.action === "wblock:menu:getCommands") return { ok: true, commands: [] };
        if (message?.action === "wblock:zapper:getRules") return { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled };
        if (message?.action === "wblock:clearCache") return { ok: true };
        return { ok: true };
      },
      sendNativeMessage: async (_host, message) => {
        if (!relayAsleep) throw new Error("Native messaging is unavailable in the popup");
        return nativeHandler(message);
      },
      testNativeHandler: async (message) => {
        nativeMessages.push(message);
        if (message?.action === "getPopupState") {
          if (!supportBatchedPopupState) {
            throw new Error("Invalid popup native request");
          }
          if (batchedPopupHook) return batchedPopupHook(message);
          const siteAllowed = noAutoplaySiteAllowedOverride ?? componentsDisabled;
          const noAutoplayOverrideState = noAutoplayGlobalEnabled
            ? (siteAllowed ? "excluded" : "none")
            : (siteAllowed ? "none" : "included");
          const cosmeticOverrideState = cosmeticGlobalEnabled
            ? (cosmeticSiteEnabled ? "none" : "excluded")
            : (cosmeticSiteEnabled ? "included" : "none");
          return {
            ok: true,
            pauseState: { paused, filtersPaused: paused, userScriptsPaused: paused, elementZapperPaused: paused, resumeAvailable: false },
            siteState: { disabled: filterDisabled, whitelisted, allDisabled: whitelisted || componentsDisabled },
            siteFilterLists: {
              ok: true,
              categories: [
                { id: "Ads", name: "Ads", enabledCount: 1, totalCount: 1, enabled: true, overridden: false },
                { id: "Annoyances", name: "Annoyances", enabledCount: 0, totalCount: 1, enabled: false, overridden: true },
              ],
              lists: [
                { id: "list-ads", name: "AdGuard Base", category: "Ads", categoryName: "Ads", enabled: true, overridden: false },
                { id: "list-annoy", name: "Cookie Notices", category: "Annoyances", categoryName: "Annoyances", enabled: false, overridden: true },
              ],
            },
            zapperState: { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled },
            noAutoplayState: { enabled: !siteAllowed, siteAllowed, globalEnabled: noAutoplayGlobalEnabled, overrideState: noAutoplayOverrideState },
            cosmeticState: { ok: true, enabled: cosmeticSiteEnabled, globalEnabled: cosmeticGlobalEnabled, overrideState: cosmeticOverrideState },
            pageUserScripts: { siteDisabled: componentsDisabled, userScripts: siteScripts.map((script) => ({ ...script })) },
          };
        }
        if (message?.action === "getBlockingPausedState") {
          return { paused, filtersPaused: paused, userScriptsPaused: paused, elementZapperPaused: paused, resumeAvailable: false };
        }
        if (message?.action === "getSiteFilterDisabledState" && siteStateHook) return siteStateHook(message);
        if (message?.action === "getSiteFilterDisabledState") return { disabled: filterDisabled, whitelisted, allDisabled: whitelisted || componentsDisabled };
        if (message?.action === "getPageUserScripts") return { siteDisabled: componentsDisabled, userScripts: siteScripts.map((script) => ({ ...script })) };
        if (message?.action === "getZapperRules") return { ok: true, rules: zapperRules.slice(), disabled: componentsDisabled };
        if (message?.action === "getNoAutoplayState") {
          const siteAllowed = noAutoplaySiteAllowedOverride ?? componentsDisabled;
          return { enabled: !siteAllowed, siteAllowed, globalEnabled: noAutoplayGlobalEnabled };
        }
        if (message?.action === "setNoAutoplayEnabled") {
          noAutoplayGlobalEnabled = message.enabled === true;
          return { ok: true, enabled: noAutoplayGlobalEnabled };
        }
        if (message?.action === "setNoAutoplaySiteAllowed") {
          noAutoplaySiteAllowedOverride = message.allowed === true;
          return {
            ok: true,
            enabled: !noAutoplaySiteAllowedOverride,
            siteAllowed: noAutoplaySiteAllowedOverride,
            globalEnabled: noAutoplayGlobalEnabled,
          };
        }
        if (message?.action === "setAllSiteComponentsDisabled") {
          if (rejectCombined) return { ok: false, error: "Save failed" };
          componentsDisabled = filterDisabled = message.disabled;
          if (failAfterCombinedSave) throw new Error("Response lost after save");
          return { ok: true, disabled: componentsDisabled, requiresFullApply: combinedApplyWarning };
        }
        if (message?.action === "setSiteFilterDisabledState") {
          filterDisabled = message.disabled;
          componentsDisabled = false;
          return { disabled: filterDisabled };
        }
        if (message?.action === "setUserScriptSiteDisabledState") return { ok: true };
        if (message?.action === "setSiteZapperDisabled") return zapperMutationResponse;
        if (message?.action === "getSiteFilterLists") {
          return {
            ok: true,
            categories: [
              { id: "Ads", name: "Ads", enabledCount: 1, totalCount: 1, enabled: true, overridden: false },
              { id: "Annoyances", name: "Annoyances", enabledCount: 0, totalCount: 1, enabled: false, overridden: true },
            ],
            lists: [
              { id: "list-ads", name: "AdGuard Base", category: "Ads", categoryName: "Ads", enabled: true, overridden: false },
              { id: "list-annoy", name: "Cookie Notices", category: "Annoyances", categoryName: "Annoyances", enabled: false, overridden: true },
            ],
          };
        }
        if (message?.action === "setSiteFilterCategoryState" || message?.action === "setSiteFilterListState") {
          return {
            ok: true,
            categories: [
              { id: "Ads", name: "Ads", enabled: true, totalCount: 2, enabledCount: 2, overridden: false },
              { id: "Annoyances", name: "Annoyances", enabled: message.enabled === true, totalCount: 1, enabledCount: message.enabled === true ? 1 : 0, overridden: true },
            ],
            lists: [
              { id: "list-ads", name: "EasyList", category: "Ads", categoryName: "Ads", enabled: true, overridden: false },
              { id: "list-annoy", name: "Cookie Notices", category: "Annoyances", categoryName: "Annoyances", enabled: message.enabled === true, overridden: true },
            ],
            changed: true,
            requiresFullApply: true,
          };
        }
        if (message?.action === "getSiteCosmeticFilteringState") {
          const overrideState = cosmeticGlobalEnabled
            ? (cosmeticSiteEnabled ? "none" : "excluded")
            : (cosmeticSiteEnabled ? "included" : "none");
          return { ok: true, enabled: cosmeticSiteEnabled, globalEnabled: cosmeticGlobalEnabled, overrideState };
        }
        if (message?.action === "setSiteCosmeticFilteringState") {
          cosmeticSiteEnabled = message.reset ? cosmeticGlobalEnabled : (message.enabled === true);
          const overrideState = message.reset
            ? "none"
            : (cosmeticGlobalEnabled ? (cosmeticSiteEnabled ? "none" : "excluded") : (cosmeticSiteEnabled ? "included" : "none"));
          return {
            ok: true,
            enabled: cosmeticSiteEnabled,
            globalEnabled: cosmeticGlobalEnabled,
            overrideState,
            changed: true,
            failedTargets: 0,
            requiresFullApply: cosmeticRequiresFullApply,
          };
        }
        return { ok: true };
      },
    },
    tabs: {
      query: async () => [{ id: 9, url: "https://example.com/page", active: true }],
      get: async () => ({ id: 9, url: "https://example.com/page", active: true }),
      sendMessage: async (tabId, message, options) => {
        tabMessages.push({ tabId, message, options });
        if (message?.type === "wblock:pageSupportProbe") return { ok: true, protocol: "https:", host: "example.com" };
        return { ok: true };
      },
      reload: async (tabId, options) => { reloads.push({ tabId, options }); },
      onActivated: { addListener: (listener) => tabListeners.activated.push(listener) },
      onUpdated: { addListener: (listener) => tabListeners.updated.push(listener) },
    },
    storage: {
      local: {
        get: async (keys) => {
          if (keys === null) return Object.fromEntries(storage.entries());
          const wanted = Array.isArray(keys) ? keys : [keys];
          return Object.fromEntries(wanted.map((key) => [key, storage.get(key)]));
        },
        set: async (values) => { for (const [key, value] of Object.entries(values)) storage.set(key, value); },
        remove: async (keys) => { for (const key of Array.isArray(keys) ? keys : [keys]) storage.delete(key); },
      },
    },
  },
  document: {
    hidden: false,
    activeElement: null,
    body: makeElement("body"),
    documentElement: makeElement("html"),
    scrollingElement: makeElement("html"),
    getElementById: (id) => elements.get(id) ?? null,
    createElement: (tagName) => makeElement(tagName),
    querySelector: (selector) => (selector === ".popup-body" ? elements.get("popup-body") ?? null : null),
    querySelectorAll: () => [],
    addEventListener(type, listener) {
      if (!documentListeners.has(type)) documentListeners.set(type, []);
      documentListeners.get(type).push(listener);
    },
  },
  window: {
    innerHeight: 640,
    matchMedia: () => ({ matches: true, addEventListener() {} }),
    requestAnimationFrame: (fn) => fn(),
    addEventListener() {},
    close() {},
    location: { href: "" },
  },
  navigator: { userAgent: "Mac", platform: "MacIntel", maxTouchPoints: 0 },
  CSS: { supports: () => false },
  URL,
  console,
  setTimeout,
  clearTimeout,
  Promise,
  Array,
  Boolean,
  Date,
  Error,
  Map,
  Number,
  Object,
  RegExp,
  Set,
  String,
};
sandbox.globalThis = sandbox;
sandbox.requestAnimationFrame = sandbox.window.requestAnimationFrame;

const nativeHandler = sandbox.browser.runtime.testNativeHandler;
delete sandbox.browser.runtime.testNativeHandler;
vm.createContext(sandbox);
vm.runInContext(`${popupSource}\nglobalThis.__refreshPopupForTest = refreshUi;`, sandbox, { filename: "popup.js" });
for (const listener of documentListeners.get("DOMContentLoaded") || []) listener();
await sandbox.__popupInitPromise;

const rows = elements.get("userscripts-list").children;
const inputs = rows.map((row) => row.children[1].children[0]);
check("popup initialization requests page userscripts from native", nativeMessages.some((message) => message.action === "getPageUserScripts" && message.url === "https://example.com/page"));
check("userscript controls stay visible when the site is disabled", elements.get("userscripts-section").hidden === false && rows.length === 2);
check("userscript controls are configurable when site blocking is disabled", inputs.every((input) => input.disabled === false));
check("enabled per-script site state renders as checked", inputs[0].checked === true);
check("disabled per-script site state renders as unchecked", inputs[1].checked === false);
check("running count ignores scripts disabled for the site", elements.get("userscripts-count").textContent === "1");
check("content filtering still reflects the disabled site", elements.get("enable-toggle").checked === false);
check("whole-site switch stays on when only content filtering is disabled", elements.get("site-enabled-toggle").checked === true);

await sandbox.__refreshPopupForTest();
const refreshedInputs = elements.get("userscripts-list").children.map((row) => row.children[1].children[0]);
check("popup refresh keeps userscript controls configurable on disabled sites", refreshedInputs.every((input) => input.disabled === false));
check("popup refresh preserves per-script disabled state", refreshedInputs[0].checked === true && refreshedInputs[1].checked === false);

refreshedInputs[1].checked = true;
refreshedInputs[1].dispatchEvent({ type: "change" });
await new Promise((resolve) => setTimeout(resolve, 0));
await new Promise((resolve) => setTimeout(resolve, 0));

const toggleRequest = nativeMessages.find((message) => message.action === "setUserScriptSiteDisabledState");
check("userscript site toggle writes through native handler", toggleRequest?.scriptId === "script-disabled" && toggleRequest.host === "example.com" && toggleRequest.disabled === false);
check("successful userscript site toggle refreshes rendered state", elements.get("userscripts-list").children[1].children[1].children[0].checked === true);
check("userscript site toggle reloads the active tab", reloads.some((entry) => entry.tabId === 9));

check("popup loads without direct native messaging", elements.get("error").textContent === "");
await vm.runInContext("setSiteZapperDisabled('example.com', true)", sandbox);
check("zapper toggle persists the native acknowledgment", storage.get("wblock.zapperMeta.v1:example.com")?.disabled === true);
zapperMutationResponse = {};
let rejected = false;
try { await vm.runInContext("setSiteZapperDisabled('example.com', false)", sandbox); } catch { rejected = true; }
check("invalid zapper acknowledgment cannot overwrite cached state", rejected && storage.get("wblock.zapperMeta.v1:example.com")?.disabled === true);
zapperMutationResponse = { ok: true, disabled: false };
await vm.runInContext("setSiteZapperDisabled('example.com', false)", sandbox);
check("zapper can be re-enabled through the relay", storage.get("wblock.zapperMeta.v1:example.com")?.disabled === false);

relayAsleep = true;
storage.set("wblockConfigCacheV2", { engineTimestamp: 1, entries: [] });
const asleepState = await vm.runInContext("sendNativeMessage({ action: 'getBlockingPausedState' })", sandbox);
relayAsleep = false;
check("popup falls back to direct native when the relay has no listener", asleepState?.paused === false);
check("the fallback drops the persisted config cache", !storage.has("wblockConfigCacheV2"));

storage.set("wblock.zapperRules.v1:example.com", []);
zapperRules = [".ad", ".banner"];
await sandbox.__refreshPopupForTest();
check("popup renders authoritative zapper count even when local cache starts stale",
  elements.get("zapper-count").textContent === "2" && elements.get("zapper-clear").disabled === false);
storage.set("wblock.zapperRules.v1:example.com", [".stale"]);
zapperRules = [];
await sandbox.__refreshPopupForTest();
check("popup clears zapper count and disables Clear when authoritative rules are empty",
  elements.get("zapper-count").textContent === "0" && elements.get("zapper-clear").disabled === true);

noAutoplayGlobalEnabled = false;
noAutoplaySiteAllowedOverride = false;
await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
check("getNoAutoplayState keeps global cache false when site overrides it to blocked",
  storage.get("wblock.noAutoplay.enabled.v1") === false && !storage.has("wblock.noAutoplayAllow.v1:example.com"));
await vm.runInContext("setNoAutoplaySiteAllowed('example.com', false)", sandbox);
check("setNoAutoplaySiteAllowed keeps global cache false when blocking site autoplay",
  storage.get("wblock.noAutoplay.enabled.v1") === false && !storage.has("wblock.noAutoplayAllow.v1:example.com"));

noAutoplayGlobalEnabled = true;
noAutoplaySiteAllowedOverride = true;
await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
check("getNoAutoplayState keeps global cache true when site overrides it to allowed",
  storage.get("wblock.noAutoplay.enabled.v1") === true && storage.get("wblock.noAutoplayAllow.v1:example.com") === true);
await vm.runInContext("setNoAutoplaySiteAllowed('example.com', true)", sandbox);
check("setNoAutoplaySiteAllowed keeps global cache true when allowing site autoplay",
  storage.get("wblock.noAutoplay.enabled.v1") === true && storage.get("wblock.noAutoplayAllow.v1:example.com") === true);
noAutoplaySiteAllowedOverride = null;

async function changeToggle(id, checked) {
  elements.get(id).checked = checked;
  elements.get(id).dispatchEvent({ type: "change" });
  for (let i = 0; i < 10; i += 1) await new Promise(resolve => setTimeout(resolve, 0));
}

await changeToggle("site-enabled-toggle", false);
check("whole-site switch uses one native mutation", nativeMessages.filter(m => m.action === "setAllSiteComponentsDisabled").length === 1);
check("whole-site off refreshes every component, with autoplay allowed", !elements.get("site-enabled-toggle").checked
  && !elements.get("enable-toggle").checked && !elements.get("userscripts-site-toggle").checked
  && !elements.get("zapper-enabled-toggle").checked && elements.get("no-autoplay-site-toggle").checked);
check("whole-site off reports Disabled", elements.get("blocking-status").textContent === "Disabled");
await changeToggle("site-enabled-toggle", true);
check("whole-site on restores all components, with autoplay blocked", elements.get("site-enabled-toggle").checked
  && elements.get("enable-toggle").checked && elements.get("userscripts-site-toggle").checked
  && elements.get("zapper-enabled-toggle").checked && !elements.get("no-autoplay-site-toggle").checked);
await changeToggle("enable-toggle", false);
check("independent content filtering keeps the whole-site switch on", elements.get("site-enabled-toggle").checked && !elements.get("enable-toggle").checked);
check("mixed state reports Active", elements.get("blocking-status").textContent === "Active");
rejectCombined = true;
await changeToggle("site-enabled-toggle", false);
check("failed combined save restores the authoritative switch and reports an error", elements.get("site-enabled-toggle").checked && elements.get("error").textContent.length > 0);
rejectCombined = false;
failAfterCombinedSave = true;
const reloadsBeforeLostResponse = reloads.length;
await changeToggle("site-enabled-toggle", false);
check("lost response reconciles committed whole-site state and reloads", !elements.get("site-enabled-toggle").checked && reloads.length > reloadsBeforeLostResponse);
failAfterCombinedSave = false;
combinedApplyWarning = true;
await changeToggle("site-enabled-toggle", true);
check("whole-site toggle preserves the content filtering apply warning", elements.get("error").textContent === "Open wBlock to finish applying filters.");
combinedApplyWarning = false;
whitelisted = true;
await sandbox.__refreshPopupForTest();
check("master-whitelisted hosts keep the combined switch off and locked", !elements.get("site-enabled-toggle").checked && elements.get("site-enabled-toggle").disabled);
whitelisted = false;
paused = true;
await sandbox.__refreshPopupForTest();
check("paused blocking locks the combined switch", elements.get("site-enabled-toggle").disabled);
paused = false;
sandbox.browser.tabs.query = async () => [{ id: 9, url: "about:blank", active: true }];
sandbox.browser.tabs.get = async () => ({ id: 9, url: "about:blank", active: true });
await sandbox.__refreshPopupForTest();
check("unsupported pages lock the combined switch", elements.get("site-enabled-toggle").disabled);

// An open popup follows the tab it belongs to.
const settle = () => new Promise((resolve) => setTimeout(resolve, 250));
const showTab = (url, id = 9, windowId = 1) => {
  sandbox.browser.tabs.query = async () => [{ id, url, active: true, windowId }];
  sandbox.browser.tabs.get = async () => ({ id, url, active: true, windowId });
};
const fireUpdated = (tabId, changeInfo, url) => {
  for (const listener of tabListeners.updated) listener(tabId, changeInfo, { id: tabId, url, active: true, windowId: 1 });
};
const fireActivated = (tabId, windowId) => {
  for (const listener of tabListeners.activated) listener({ tabId, windowId });
};

showTab("https://example.com/page");
await sandbox.__refreshPopupForTest();
showTab("https://other.test/a");
fireUpdated(9, { url: "https://other.test/a" }, "https://other.test/a");
await settle();
check("navigating the tab reloads the popup for the new host", elements.get("site-host").textContent === "other.test");
check("the reload asks native about the new page", nativeMessages.some((m) => m.action === "getPageUserScripts" && m.url === "https://other.test/a"));

const loadsBefore = nativeMessages.filter((m) => m.action === "getBlockingPausedState").length;
fireUpdated(42, { url: "https://elsewhere.test/" }, "https://elsewhere.test/");
fireActivated(43, 2);
fireUpdated(9, { title: "Title only" }, "https://other.test/a");
await settle();
check("other tabs, other windows, and title changes leave the popup alone",
  nativeMessages.filter((m) => m.action === "getBlockingPausedState").length === loadsBefore);

showTab("https://switched.test/", 10);
fireActivated(10, 1);
await settle();
check("switching tabs in the popup's window reloads it", elements.get("site-host").textContent === "switched.test");

// A slow answer for the previous page must not overwrite the current one.
let releaseSlow;
siteStateHook = (message) => message.host === "slow.test"
  ? new Promise((resolve) => { releaseSlow = () => resolve({ disabled: true, whitelisted: true, allDisabled: true }); })
  : { disabled: false, whitelisted: false, allDisabled: false };
showTab("https://slow.test/", 10);
fireUpdated(10, { url: "https://slow.test/" }, "https://slow.test/");
await settle();
check("the controls stay locked while the new site's state loads", elements.get("enable-toggle").disabled && elements.get("zapper-enabled-toggle").disabled);
showTab("https://fast.test/", 10);
fireUpdated(10, { url: "https://fast.test/" }, "https://fast.test/");
await settle();
releaseSlow();
await settle();
check("a stale load cannot overwrite the newer host", elements.get("site-host").textContent === "fast.test");
check("a stale load cannot overwrite the newer site state", elements.get("enable-toggle").checked
  && !elements.get("enable-toggle").disabled && !elements.get("zapper-enabled-toggle").disabled
  && elements.get("blocking-status").textContent === "Active");
siteStateHook = null;

sandbox.document.hidden = true;
showTab("https://background.test/", 10);
fireUpdated(10, { status: "complete" }, "https://background.test/");
await settle();
check("a hidden popup does not reload", elements.get("site-host").textContent === "fast.test");
sandbox.document.hidden = false;
for (const listener of documentListeners.get("visibilitychange") || []) listener();
await settle();
check("a hidden popup catches up once shown", elements.get("site-host").textContent === "background.test");

// Content Filtering disclosure + promoted per-site Cosmetic Filtering + Site Overrides footer.
filterDisabled = false;
whitelisted = false;
componentsDisabled = false;
paused = false;
cosmeticGlobalEnabled = true;
cosmeticSiteEnabled = true;
elements.get("filter-lists-panel").hidden = true;
await sandbox.__refreshPopupForTest();
await settle();
check("Content Filtering disclosure starts collapsed and reports category ratio",
  elements.get("filter-lists-panel").hidden === true
  && elements.get("filter-lists-count").textContent === "1/2");
elements.get("filter-lists-toggle").dispatchEvent({ type: "click" });
await settle();
check("clicking Content Filtering expands the categories panel",
  elements.get("filter-lists-panel").hidden === false
  && elements.get("filter-lists-toggle").getAttribute("aria-expanded") === "true");
check("Cosmetic Filtering switch is on and enabled when active",
  elements.get("cosmetic-site-toggle").checked === true
  && elements.get("cosmetic-site-toggle").disabled === false
  && elements.get("cosmetic-override-meta").hidden === true);

const reloadsBeforeCosmetic = reloads.length;
const clearsBeforeCosmetic = runtimeMessages.filter((m) => m.action === "wblock:clearCache").length;
elements.get("cosmetic-site-toggle").checked = false;
elements.get("cosmetic-site-toggle").dispatchEvent({ type: "change" });
await settle();
check("toggling Cosmetic Filtering off sends native mutation, clears cache, and reloads tab",
  nativeMessages.some((m) => m.action === "setSiteCosmeticFilteringState" && m.enabled === false)
  && runtimeMessages.filter((m) => m.action === "wblock:clearCache").length > clearsBeforeCosmetic
  && reloads.length > reloadsBeforeCosmetic
  && elements.get("cosmetic-site-toggle").checked === false);

cosmeticGlobalEnabled = false;
cosmeticSiteEnabled = false;
await sandbox.__refreshPopupForTest();
await settle();
check("global Cosmetic Filtering off stays toggleable for per-site include and shows Settings caption",
  elements.get("cosmetic-site-toggle").checked === false
  && elements.get("cosmetic-site-toggle").disabled === false
  && elements.get("cosmetic-override-meta").hidden === false
  && elements.get("cosmetic-override-text").textContent === "Off in Settings");

elements.get("cosmetic-site-toggle").checked = true;
elements.get("cosmetic-site-toggle").dispatchEvent({ type: "change" });
await settle();
check("enabling Cosmetic Filtering while globally off marks site as included with reset pill",
  elements.get("cosmetic-site-toggle").checked === true
  && elements.get("cosmetic-override-text").textContent === "On for this site only"
  && elements.get("cosmetic-override-reset").hidden === false);

elements.get("cosmetic-override-reset").dispatchEvent({ type: "click" });
await settle();
check("clicking Reset on Cosmetic Filtering clears the site override",
  nativeMessages.some((m) => m.action === "setSiteCosmeticFilteringState" && m.reset === true)
  && elements.get("cosmetic-site-toggle").checked === false);

cosmeticGlobalEnabled = true;
cosmeticSiteEnabled = true;
filterDisabled = true;
await sandbox.__refreshPopupForTest();
await settle();
check("Content Filtering off on this site locks the Cosmetic Filtering switch",
  elements.get("cosmetic-site-toggle").disabled === true);
check("Site Overrides footer is shown for supported sites",
  elements.get("site-overrides-footer").hidden === false);

// 1. renderPageUserScripts renders once per refreshUi() (no early unlocked pass + second locked pass).
showTab("https://render-once.test/", 9);
elements.get("userscripts-list").innerHtmlSetCount = 0;
await sandbox.__refreshPopupForTest();
check("fallback refreshUi renders userscripts list exactly once",
  elements.get("userscripts-list").innerHtmlSetCount === 1);

// 2. getNoAutoplayState avoids duplicate native fetch unless legacy migration wrote data.
storage.set("wblock.noAutoplay.nativeMigrated.v1", true);
const noAutoplayCallsBeforeMigrated = nativeMessages.filter((m) => m.action === "getNoAutoplayState").length;
await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
check("getNoAutoplayState does not re-fetch when already migrated",
  nativeMessages.filter((m) => m.action === "getNoAutoplayState").length === noAutoplayCallsBeforeMigrated + 1);

storage.delete("wblock.noAutoplay.nativeMigrated.v1");
for (const key of [...storage.keys()]) {
  if (key.startsWith("wblock.noAutoplayAllow.v1:")) storage.delete(key);
}
storage.set("wblock.noAutoplay.enabled.v1", false);
const noAutoplayCallsBeforeEmptyMigrate = nativeMessages.filter((m) => m.action === "getNoAutoplayState").length;
await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
check("getNoAutoplayState does not re-fetch when no legacy keys needed migration",
  nativeMessages.filter((m) => m.action === "getNoAutoplayState").length === noAutoplayCallsBeforeEmptyMigrate + 1
  && storage.get("wblock.noAutoplay.nativeMigrated.v1") === true);

storage.delete("wblock.noAutoplay.nativeMigrated.v1");
storage.set("wblock.noAutoplayAllow.v1:legacy.test", true);
const noAutoplayCallsBeforeWriteMigrate = nativeMessages.filter((m) => m.action === "getNoAutoplayState").length;
const siteAllowWritesBeforeMigrate = nativeMessages.filter((m) => m.action === "setNoAutoplaySiteAllowed" && m.host === "legacy.test").length;
await vm.runInContext("getNoAutoplayState('example.com')", sandbox);
check("getNoAutoplayState migrates legacy allow host and re-fetches once",
  nativeMessages.filter((m) => m.action === "setNoAutoplaySiteAllowed" && m.host === "legacy.test").length === siteAllowWritesBeforeMigrate + 1
  && nativeMessages.filter((m) => m.action === "getNoAutoplayState").length === noAutoplayCallsBeforeWriteMigrate + 2);
storage.delete("wblock.noAutoplayAllow.v1:legacy.test");

// 3. Batched getPopupState loading path.
supportBatchedPopupState = true;
filterDisabled = false;
whitelisted = false;
componentsDisabled = false;
paused = false;
cosmeticGlobalEnabled = true;
cosmeticSiteEnabled = false;
noAutoplayGlobalEnabled = true;
noAutoplaySiteAllowedOverride = true;
zapperRules = [".ad-slot"];
storage.set("wblock.noAutoplay.nativeMigrated.v1", true);
storage.delete("wblock.zapperRules.v1:batched.test");
storage.delete("wblock.zapperMeta.v1:batched.test");
showTab("https://batched.test/article", 12);

const msgStart = nativeMessages.length;
const runtimeStart = runtimeMessages.length;
elements.get("userscripts-list").innerHtmlSetCount = 0;
await sandbox.__refreshPopupForTest();

const batchedNativeSlice = nativeMessages.slice(msgStart);
const batchedRuntimeSlice = runtimeMessages.slice(runtimeStart);
const individualActions = new Set([
  "getBlockingPausedState",
  "getSiteFilterDisabledState",
  "getSiteFilterLists",
  "getZapperRules",
  "getNoAutoplayState",
  "getSiteCosmeticFilteringState",
  "getPageUserScripts",
]);
check("batched popup load sends exactly one getPopupState native message",
  batchedNativeSlice.filter((m) => m.action === "getPopupState" && m.host === "batched.test" && m.url === "https://batched.test/article").length === 1);
check("batched popup load avoids all individual state native round-trips",
  batchedNativeSlice.every((m) => !individualActions.has(m.action)));
check("batched popup load avoids background zapper getRules round-trip",
  !batchedRuntimeSlice.some((m) => m.action === "wblock:zapper:getRules"));
check("batched refreshUi renders userscripts list exactly once",
  elements.get("userscripts-list").innerHtmlSetCount === 1);
check("batched popup load populates all controls and Site Overrides footer",
  elements.get("site-host").textContent === "batched.test"
  && elements.get("blocking-status").textContent === "Active"
  && elements.get("enable-toggle").checked === true
  && elements.get("site-enabled-toggle").checked === true
  && elements.get("filter-lists-count").textContent === "1/2"
  && elements.get("cosmetic-site-toggle").checked === false
  && elements.get("cosmetic-override-text").textContent === "Off on this site"
  && elements.get("no-autoplay-site-toggle").checked === true
  && elements.get("zapper-count").textContent === "1"
  && elements.get("userscripts-count").textContent === "1"
  && elements.get("site-overrides-footer").hidden === false);

// Stale batched load cannot overwrite a newer tab.
let releaseStaleBatch;
batchedPopupHook = (message) => message.host === "slow-batch.test"
  ? new Promise((resolve) => {
    releaseStaleBatch = () => resolve({
      ok: true,
      pauseState: { paused: true, filtersPaused: true, userScriptsPaused: true, elementZapperPaused: true, resumeAvailable: false },
      siteState: { disabled: true, whitelisted: true, allDisabled: true },
      siteFilterLists: { ok: true, categories: [], lists: [] },
      zapperState: { ok: true, rules: [], disabled: true },
      noAutoplayState: { enabled: false, siteAllowed: true, globalEnabled: false, overrideState: "none" },
      cosmeticState: { ok: true, enabled: false, globalEnabled: true, overrideState: "excluded" },
      pageUserScripts: { siteDisabled: true, userScripts: [] },
    });
  })
  : {
    ok: true,
    pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false },
    siteState: { disabled: false, whitelisted: false, allDisabled: false },
    siteFilterLists: { ok: true, categories: [], lists: [] },
    zapperState: { ok: true, rules: [], disabled: false },
    noAutoplayState: { enabled: true, siteAllowed: false, globalEnabled: true, overrideState: "none" },
    cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
    pageUserScripts: { siteDisabled: false, userScripts: siteScripts.map((s) => ({ ...s })) },
  };
showTab("https://slow-batch.test/", 12);
fireUpdated(12, { url: "https://slow-batch.test/" }, "https://slow-batch.test/");
await settle();
showTab("https://fast-batch.test/", 12);
fireUpdated(12, { url: "https://fast-batch.test/" }, "https://fast-batch.test/");
await settle();
releaseStaleBatch();
await settle();
check("stale batched load cannot overwrite newer host or controls",
  elements.get("site-host").textContent === "fast-batch.test"
  && elements.get("enable-toggle").checked === true
  && elements.get("blocking-status").textContent === "Active");

// Raw sender and transport failures surface directly without falling back to 7 redundant calls.
const beforeSenderFail = nativeMessages.length;
batchedPopupHook = () => { throw new Error("Invalid popup sender {\"tab\":false}"); };
await sandbox.__refreshPopupForTest();
const senderFailActions = nativeMessages.slice(beforeSenderFail).map((m) => m.action);
check("Invalid popup sender error surfaces without fallback calls",
  senderFailActions.length === 1
  && senderFailActions[0] === "getPopupState"
  && elements.get("error").textContent.includes("Invalid popup sender"));

const beforeTransportFail = nativeMessages.length;
batchedPopupHook = () => { throw new Error("Native message relay failed"); };
await sandbox.__refreshPopupForTest();
const transportFailActions = nativeMessages.slice(beforeTransportFail).map((m) => m.action);
check("transport error surfaces directly without falling back to individual calls",
  transportFailActions.length === 1
  && transportFailActions[0] === "getPopupState"
  && elements.get("error").textContent.includes("Native message relay failed"));

// Storage write errors during preloaded zapper reconciliation fall back gracefully instead of aborting popup load.
batchedPopupHook = null;
const originalStorageSet = sandbox.browser.storage.local.set;
sandbox.browser.storage.local.set = async () => { throw new Error("QuotaExceededError"); };
await sandbox.__refreshPopupForTest();
sandbox.browser.storage.local.set = originalStorageSet;
check("storage failure during batched zapper reconciliation does not abort popup load",
  elements.get("blocking-status").textContent === "Active"
  && elements.get("error").textContent === "");

// Toggling inside Content Filtering must preserve scroll position even when requiresFullApply shows a warning banner.
{
  const popupBody = elements.get("popup-body");
  const scroller = sandbox.document.scrollingElement;
  const filterListEl = elements.get("filter-lists-list");
  await sandbox.__refreshPopupForTest();
  const initialFirstRow = filterListEl.children[0];
  const secondRow = filterListEl.children[1];
  const toggleInput = secondRow?.children?.[1]?.children?.[0];
  popupBody.scrollTop = 180;
  scroller.scrollTop = 180;
  if (toggleInput) {
    toggleInput.checked = true;
    toggleInput.dispatchEvent({ type: "change" });
    await settle();
  }
  check("toggling inside Content Filtering preserves popup scroll position",
    popupBody.scrollTop === 180
    && scroller.scrollTop === 180
    && filterListEl.children[0] === initialFirstRow
    && elements.get("error").hidden === false);
}

// Full pause disables the per-site autoplay switch; filters-only pause leaves it usable (#1227).
batchedPopupHook = () => ({
  ok: true,
  pauseState: { paused: true, filtersPaused: true, userScriptsPaused: true, elementZapperPaused: true, resumeAvailable: true },
  siteState: { disabled: false, whitelisted: false, allDisabled: false },
  siteFilterLists: { ok: true, categories: [], lists: [] },
  zapperState: { ok: true, rules: [], disabled: false },
  noAutoplayState: { enabled: false, siteAllowed: true, globalEnabled: true, overrideState: "none" },
  cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
  pageUserScripts: { siteDisabled: false, userScripts: [] },
});
await sandbox.__refreshPopupForTest();
check("full pause disables per-site autoplay and cosmetic switches",
  elements.get("no-autoplay-site-toggle").disabled === true
  && elements.get("cosmetic-site-toggle").disabled === true);

batchedPopupHook = () => ({
  ok: true,
  pauseState: { paused: true, filtersPaused: true, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: true },
  siteState: { disabled: false, whitelisted: false, allDisabled: false },
  siteFilterLists: { ok: true, categories: [], lists: [] },
  zapperState: { ok: true, rules: [], disabled: false },
  noAutoplayState: { enabled: true, siteAllowed: false, globalEnabled: true, overrideState: "none" },
  cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
  pageUserScripts: { siteDisabled: false, userScripts: [] },
});
await sandbox.__refreshPopupForTest();
check("filters-only pause disables cosmetic switch but keeps per-site autoplay usable",
  elements.get("no-autoplay-site-toggle").disabled === false
  && elements.get("cosmetic-site-toggle").disabled === true);

batchedPopupHook = null;
supportBatchedPopupState = false;
noAutoplaySiteAllowedOverride = null;
cosmeticGlobalEnabled = true;
cosmeticSiteEnabled = true;
zapperRules = [];

if (failures > 0) process.exitCode = 1;
