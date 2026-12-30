import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { CookieJar, JSDOM, VirtualConsole } from 'jsdom';

const dir = mkdtempSync(join(tmpdir(), 'wbe-cookie-conflict-'));
let trustedSetCookieSrc;
let trustedSetCookieReloadSrc;
let trustedSetLocalStorageSrc;
let trustedSetSessionStorageSrc;
try {
    execFileSync(process.execPath, [new URL('../build-scriptlets.mjs', import.meta.url).pathname, dir]);
    trustedSetCookieSrc = readFileSync(join(dir, 'trusted-set-cookie.js'), 'utf8');
    trustedSetCookieReloadSrc = readFileSync(join(dir, 'trusted-set-cookie-reload.js'), 'utf8');
    trustedSetLocalStorageSrc = readFileSync(join(dir, 'trusted-set-local-storage-item.js'), 'utf8');
    trustedSetSessionStorageSrc = readFileSync(join(dir, 'trusted-set-session-storage-item.js'), 'utf8');
} finally { rmSync(dir, { recursive: true, force: true }); }

test('conflicting cookie reload scriptlets settle after one reload instead of looping (#1303)', () => {
    const cookieJar = new CookieJar();
    const uboValue = '{"version":"1","date":"2029_07_03","third_party_consent":"withdrawn","categories":{},"integration_controls":{}}';
    const adgValue = '5_2030_01_01_1';

    const runPageLoad = () => {
        let reloads = 0;
        const virtualConsole = new VirtualConsole();
        virtualConsole.on('jsdomError', err => {
            if (String(err?.message || err).includes('Not implemented: navigation')) reloads += 1;
        });
        const dom = new JSDOM('<!doctype html><html><body></body></html>', {
            url: 'https://www.threads.com/',
            cookieJar,
            virtualConsole,
            runScripts: 'outside-only',
        });
        const w = dom.window;
        w.Request = Request;
        try {
            w.__wbeScriptletCalls = {
                'trusted-set-cookie': [['cb', uboValue, '', '', 'reload', '1']],
                'trusted-set-cookie-reload': [['cb', adgValue]],
            };
            w.eval(trustedSetCookieSrc);
            w.eval(trustedSetCookieReloadSrc);
            return { reloads, cookie: w.document.cookie };
        } finally {
            w.close();
        }
    };

    const first = runPageLoad();
    assert.equal(first.reloads, 1);
    assert.ok(first.cookie.includes(`cb=${uboValue}`), `expected uBO cookie value, got: ${first.cookie}`);
    assert.ok(!first.cookie.includes(adgValue), `second rule must not overwrite cb: ${first.cookie}`);

    const second = runPageLoad();
    assert.equal(second.reloads, 0, 'second load must not reload again');
    assert.ok(second.cookie.includes(`cb=${uboValue}`));
});

test('conflicting storage reload scriptlets only apply the first writer per namespace and key', () => {
    const dom = new JSDOM('<!doctype html><html><body></body></html>', {
        url: 'https://example.com/',
        runScripts: 'outside-only',
    });
    const w = dom.window;
    w.Request = Request;
    const timeouts = [];
    w.setTimeout = (fn, ms) => { timeouts.push(ms); return timeouts.length; };
    try {
        w.__wbeScriptletCalls = {
            'trusted-set-local-storage-item': [
                ['consent', 'first', 'reload', '100'],
                ['consent', 'second', 'reload', '100'],
                ['other', 'kept'],
            ],
            'trusted-set-session-storage-item': [
                ['consent', 'session-first', 'reload', '50'],
                ['consent', 'session-second', 'reload', '50'],
            ],
        };
        w.eval(trustedSetLocalStorageSrc);
        w.eval(trustedSetSessionStorageSrc);
        assert.equal(w.localStorage.getItem('consent'), 'first');
        assert.equal(w.localStorage.getItem('other'), 'kept');
        assert.equal(w.sessionStorage.getItem('consent'), 'session-first');
        assert.deepEqual(timeouts, [100, 50]);
    } finally {
        w.close();
    }
});
