// Run: node scripts/test_action_state.mjs
import assert from 'node:assert/strict';
import { runtimeMessageListener } from './helpers/runtime-message.mjs';
import { readFileSync, existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const root = new URL('../', import.meta.url);
const resources = new URL('wBlock Scripts (iOS)/Resources/', root);
const event = () => ({ listeners: [], addListener(fn) { this.listeners.push(fn); } });
const settle = async () => {
  for (let i = 0; i < 10; i++) await new Promise(resolve => setImmediate(resolve));
};

for (const file of ['extension-src/background.js', 'wBlock Scripts (iOS)/Resources/background.js']) {
  // Tab 3 is a background tab: syncing it would cost native calls, and Safari
  // refuses all native messages after ~150 in 5 s (#1040).
  const tabs = [
    { id: 1, active: true, url: 'https://example.com/' },
    { id: 2, active: true, url: 'https://other.example/' },
    { id: 3, active: false, url: 'https://background.example/' }
  ];
  let actionLookups = 0;
  const disabledHosts = new Set();
  let paused = false;
  let nativeDelayMs = 0;
  const states = new Map();
  const state = id => {
    if (!states.has(id)) states.set(id, {});
    return states.get(id);
  };
  const storage = {};
  const browser = {
    runtime: {
      onMessage: event(), onInstalled: event(), onStartup: event(),
      sendNativeMessage: async (_app, message) => {
        if (nativeDelayMs && (message.action === 'getBlockingPausedState' || message.action === 'getBlockingState')) {
          await new Promise(resolve => setTimeout(resolve, nativeDelayMs));
        }
        if (message.action === 'getBlockingPausedState' || message.action === 'getBlockingState') actionLookups++;
        if (message.action === 'getBlockingPausedState') return { paused };
        if (message.action === 'getBlockingState') return { disabled: disabledHosts.has(message.host), paused };
        if (message.action === 'getRemoveParamDNRRules') return { ok: true, version: 'test', rules: [], count: 0 };
        return { ok: true, payload: { css: [], procedural: [], scriptlets: [], engineTimestamp: 1 } };
      }
    },
    storage: { local: {
      get: async () => ({ ...storage }),
      set: async values => Object.assign(storage, values),
      remove: async key => { delete storage[key]; }
    } },
    tabs: {
      query: async ({ active } = {}) => tabs.filter(tab => active === undefined || tab.active === active),
      get: async id => tabs.find(tab => tab.id === id),
      onUpdated: event(), onActivated: event(), onCreated: event(), onRemoved: event()
    },
    action: {
      enable: async id => { state(id).enabled = true; },
      disable: async id => { state(id).enabled = false; },
      setIcon: async ({ tabId, path }) => { state(tabId).icon = path; },
      setPopup: async ({ tabId, popup }) => { state(tabId).popup = popup; },
      setTitle: async ({ tabId, title }) => { state(tabId).title = title; },
      setBadgeText: async ({ tabId, text }) => { state(tabId).badge = text; },
      setBadgeBackgroundColor: async () => {}
    },
    i18n: { getMessage: () => '' }
  };
  new Function('browser', 'window', 'self', readFileSync(new URL(file, root), 'utf8'))(browser, globalThis, globalThis);
  await settle();
  const check = (id, disabled, supported = true, title = '') => {
    const actual = state(id);
    assert.equal(actual.enabled, supported, 'site disable must leave the popup accessible');
    assert.equal(actual.popup, supported ? `pages/popup/popup.html?tabId=${id}` : '');
    assert.equal(actual.title, `wBlock Scripts${title ? ` — ${title}` : ''}`);
    for (const size of [48, 96, 128, 256, 512]) {
      const expected = `assets/images/icon-${disabled ? 'disabled-' : ''}${size}.png`;
      assert.equal(actual.icon[size], expected);
      assert.ok(existsSync(fileURLToPath(new URL(expected, resources))), expected);
    }
  };
  const refresh = async () => {
    const result = await runtimeMessageListener(browser.runtime.onMessage.listeners[0])({ action: 'wblock:clearCache' }, {});
    assert.equal(result.ok, true);
  };
  check(1, false);
  check(2, false);
  for (const listener of browser.tabs.onUpdated.listeners) listener(3, { status: 'complete' }, tabs[2]);
  await settle();
  assert.deepEqual(state(3), { popup: 'pages/popup/popup.html?tabId=3' }, 'background tabs only bind their tabId popup URL without full sync');
  assert.equal(actionLookups, 2, 'only active tabs cost one native lookup each');
  // Safari's tabs.get can report the tab inactive inside onActivated.
  for (const listener of browser.tabs.onActivated.listeners) await listener({ tabId: 3 });
  check(3, false);
  disabledHosts.add('example.com');
  await refresh();
  check(1, true, true, 'Disabled');
  check(2, false);
  paused = true;
  await refresh();
  check(1, true, true, 'Paused');
  check(2, true, true, 'Paused');
  assert.equal(state(2).badge, 'II');
  paused = false;
  await refresh();
  check(1, true, true, 'Disabled');
  check(2, false);
  assert.equal(state(2).badge, '');
  disabledHosts.clear();
  await refresh();
  check(1, false);
  tabs[0].url = 'about:blank';
  for (const listener of browser.tabs.onUpdated.listeners) listener(1, { url: tabs[0].url }, tabs[0]);
  await settle();
  check(1, true, false, 'Unsupported');
  tabs[0].url = 'https://example.com/';
  for (const listener of browser.tabs.onActivated.listeners) await listener({ tabId: 1 });
  check(1, false);
  // A slow lookup for the page being left must not overwrite the start page.
  nativeDelayMs = 20;
  tabs[0].url = 'https://example.com/next';
  for (const listener of browser.tabs.onUpdated.listeners) listener(1, { status: 'complete' }, tabs[0]);
  tabs[0].url = 'favorites://';
  for (const listener of browser.tabs.onUpdated.listeners) listener(1, { url: tabs[0].url }, tabs[0]);
  await new Promise(resolve => setTimeout(resolve, 100));
  check(1, true, false, 'Unsupported');
  nativeDelayMs = 0;

  // Older Safari builds that reject query strings in action.setPopup fall back to plain POPUP_PATH.
  {
    const fallbackStates = new Map();
    const fallbackState = id => {
      if (!fallbackStates.has(id)) fallbackStates.set(id, {});
      return fallbackStates.get(id);
    };
    let rejectedQueries = 0;
    const fallbackBrowser = {
      ...browser,
      runtime: { ...browser.runtime, onMessage: event(), onInstalled: event(), onStartup: event() },
      tabs: {
        query: async () => [{ id: 10, active: true, url: 'https://example.com/' }],
        get: async () => ({ id: 10, active: true, url: 'https://example.com/' }),
        onUpdated: event(), onActivated: event(), onCreated: event(), onRemoved: event()
      },
      action: {
        enable: async id => { fallbackState(id).enabled = true; },
        disable: async id => { fallbackState(id).enabled = false; },
        setIcon: async ({ tabId, path }) => { fallbackState(tabId).icon = path; },
        setPopup: async ({ tabId, popup }) => {
          if (popup.includes('?')) {
            rejectedQueries++;
            throw new Error('popup resource not found');
          }
          fallbackState(tabId).popup = popup;
        },
        setTitle: async ({ tabId, title }) => { fallbackState(tabId).title = title; },
        setBadgeText: async ({ tabId, text }) => { fallbackState(tabId).badge = text; },
        setBadgeBackgroundColor: async () => {}
      }
    };
    new Function('browser', 'window', 'self', readFileSync(new URL(file, root), 'utf8'))(fallbackBrowser, globalThis, globalThis);
    await settle();
    assert.equal(rejectedQueries, 1);
    assert.equal(fallbackState(10).popup, 'pages/popup/popup.html');
  }

  console.log(`PASS: ${file}: startup, per-site disable/re-enable, tab isolation, pause/resume, unsupported navigation, activation, query fallback`);
}
