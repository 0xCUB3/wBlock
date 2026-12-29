import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { JSDOM } from 'jsdom';

const dir = mkdtempSync(join(tmpdir(), 'wbe-abort-'));
const names = ['abort-current-script', 'abort-on-property-read', 'abort-on-property-write', 'abort-on-stack-trace', 'trusted-suppress-native-method', 'trusted-override-element-method'];
let sources;
try {
    execFileSync(process.execPath, [new URL('../build-scriptlets.mjs', import.meta.url).pathname, dir]);
    sources = Object.fromEntries(names.map(name => [name, readFileSync(join(dir, `${name}.js`), 'utf8')]));
} finally { rmSync(dir, { recursive: true, force: true }); }

function run(name, args, setup = '') {
    const { window } = new JSDOM('<!doctype html><html><body></body></html>', { runScripts: 'dangerously' });
    window.Request = Request;
    // Count the aborts that native code throws.
    let nativeThrows = 0;
    window.AbortSignal = class {
        static abort(reason) { return Object.assign(new this(), { reason }); }
        throwIfAborted() { nativeThrows += 1; throw this.reason; }
    };
    window.eval(setup);
    window.__wbeScriptletCalls = { [name]: args };
    window.eval(sources[name]);
    window.addEventListener('error', event => event.preventDefault());
    const script = text => {
        const element = window.document.createElement('script');
        element.textContent = `window.done = false; ${text}; window.done = true;`;
        window.document.body.append(element);
        return window.done;
    };
    return { window, script, nativeThrows: () => nativeThrows };
}

test('no scriptlet body throws the abort itself', () => {
    for (const name of names) assert.doesNotMatch(sources[name], /throw new ReferenceError\(/, name);
});

test('abort-current-script aborts matching scripts only, on read and write', () => {
    const { window, script, nativeThrows } = run('abort-current-script', [['adVar', 'secretAd'], ['adVar', 'otherAd']], 'var adVar = 1');
    assert.equal(script('/*secretAd*/ adVar'), false);
    assert.equal(script('/*secretAd*/ adVar = 2'), false);
    assert.equal(script('/*otherAd*/ adVar'), false);
    assert.equal(nativeThrows(), 3);
    assert.equal(script('adVar = 5; window.read = adVar'), true);
    assert.equal(window.read, 5);
});

test('abort-on-property-read and -write abort', () => {
    const read = run('abort-on-property-read', [['ads.show']], 'var ads = { show: 1 }');
    assert.equal(read.script('ads.show'), false);
    assert.equal(read.script('ads.show = 2'), true);
    assert.equal(read.nativeThrows(), 1);
    const write = run('abort-on-property-write', [['adVar']]);
    assert.equal(write.script('adVar = 1'), false);
    assert.equal(write.script('adVar'), true);
    assert.equal(write.nativeThrows(), 1);
});

test('abort-on-stack-trace aborts matching callers only', () => {
    const { window, script, nativeThrows } = run('abort-on-stack-trace', [['adVar', 'showAds']], 'var adVar = 1');
    assert.equal(script('(function showAds() { return adVar; })()'), false);
    assert.equal(script('(function showAds() { adVar = 2; })()'), false);
    assert.equal(nativeThrows(), 2);
    assert.equal(script('(function ok() { adVar = 3; window.read = adVar; })()'), true);
    assert.equal(window.read, 3);
});

test('trusted method scriptlets leave the throw to the injected wrapper', () => {
    // The wrapper background.js injects, taken from its source.
    const background = readFileSync(new URL('../../../../extension-src/background.js', import.meta.url), 'utf8');
    const wrapper = /const throwOnMark = ([^]*?\n {6}\});/.exec(background)[1];
    const start = (name, args) => {
        const { window } = new JSDOM('<!doctype html><p class="ad"></p><b></b>', { runScripts: 'dangerously' });
        window.Request = Request;
        const calls = [args];
        calls.throwOnMark = window.eval(`(${wrapper})`);
        window.eval('function load(url) { return "loaded " + url; } class Ad { constructor(url) { this.url = url; } }; window.Ad = Ad;');
        window.__wbeScriptletCalls = { [name]: calls };
        window.eval(sources[name]);
        return window;
    };
    const suppress = start('trusted-suppress-native-method', ['load', '"ads"', 'abort']);
    assert.throws(() => suppress.load('ads.js'), { name: 'ReferenceError' });
    assert.equal(suppress.load('app.js'), 'loaded app.js');
    const quiet = start('trusted-suppress-native-method', ['load', '"ads"', 'prevent']);
    assert.equal(quiet.load('ads.js'), undefined);
    const construct = start('trusted-suppress-native-method', ['Ad', '"ads"', 'abort']);
    assert.throws(() => new construct.Ad('ads.js'), { name: 'ReferenceError' });
    assert.equal(new construct.Ad('app.js').url, 'app.js');
    const override = start('trusted-override-element-method', ['Element.prototype.remove', '.ad', 'throw']);
    assert.throws(() => override.document.querySelector('.ad').remove(), { name: 'ReferenceError' });
    override.document.querySelector('b').remove();
    assert.equal(override.document.querySelector('b'), null);
});
