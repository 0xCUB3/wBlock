import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { JSDOM } from 'jsdom';

const dir = mkdtempSync(join(tmpdir(), 'wbe-dom-bypass-'));
let bypassSource;
let jsonEditSource;
let jsonlXhrSource;
try {
    execFileSync(process.execPath, [new URL('../build-scriptlets.mjs', import.meta.url).pathname, dir]);
    bypassSource = readFileSync(join(dir, 'trusted-prevent-dom-bypass.js'), 'utf8');
    jsonEditSource = readFileSync(join(dir, 'json-edit.js'), 'utf8');
    jsonlXhrSource = readFileSync(join(dir, 'jsonl-edit-xhr-response.js'), 'utf8');
} finally { rmSync(dir, { recursive: true, force: true }); }

function createDomWithHooks(calls) {
    const dom = new JSDOM('<!doctype html><html><body><div id="host"></div></body></html>', {
        url: 'https://www.facebook.com/watch/?v=1156824053468284',
        runScripts: 'outside-only',
    });
    const w = dom.window;
    const patchedParse = function parse(text) { return JSON.parse(text); };
    w.JSON.parse = patchedParse;
    class PatchedXHR extends w.XMLHttpRequest {
        get response() { return 'patched'; }
    }
    w.XMLHttpRequest = PatchedXHR;
    Object.assign(w, { Request, __wbeScriptletCalls: { 'trusted-prevent-dom-bypass': calls } });
    w.eval(bypassSource);
    return { dom, w, patchedParse, PatchedXHR };
}

test('trusted-prevent-dom-bypass patches about:blank#g iframes across modern DOM insertion methods and multi-chain targets', () => {
    const targetProps = 'JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype';
    const { w, patchedParse, PatchedXHR } = createDomWithHooks([
        ['Element.prototype.replaceWith', targetProps],
        ['Element.prototype.replaceChildren', targetProps],
        ['Node.prototype.replaceChild', targetProps],
        ['CharacterData.prototype.replaceWith', targetProps],
        ['Range.prototype.insertNode', targetProps],
    ]);
    try {
        const host = w.document.getElementById('host');
        const makeIframe = () => {
            const iframe = w.document.createElement('iframe');
            iframe.src = 'about:blank#g';
            return iframe;
        };
        const assertPatched = (iframe, label) => {
            const cw = iframe.contentWindow;
            assert.ok(cw, `${label}: contentWindow exists`);
            assert.equal(cw.JSON.parse, patchedParse, `${label}: JSON.parse patched`);
            assert.equal(cw.Function.prototype.toString, w.Function.prototype.toString, `${label}: toString patched`);
            assert.equal(cw.Object.getOwnPropertyDescriptor, w.Object.getOwnPropertyDescriptor, `${label}: getOwnPropertyDescriptor patched`);
            assert.equal(cw.XMLHttpRequest.prototype, PatchedXHR.prototype, `${label}: XMLHttpRequest.prototype patched even when non-writable`);
        };

        // 1. Element.prototype.replaceWith
        const span1 = w.document.createElement('span');
        host.appendChild(span1);
        const f1 = makeIframe();
        span1.replaceWith(f1);
        assertPatched(f1, 'replaceWith');

        // 2. Element.prototype.replaceChildren
        const box = w.document.createElement('div');
        host.appendChild(box);
        const f2 = makeIframe();
        box.replaceChildren(f2);
        assertPatched(f2, 'replaceChildren');

        // 3. Node.prototype.replaceChild
        const span2 = w.document.createElement('span');
        host.appendChild(span2);
        const f3 = makeIframe();
        host.replaceChild(f3, span2);
        assertPatched(f3, 'replaceChild');

        // 4. CharacterData.prototype.replaceWith
        const comment = w.document.createComment('');
        host.appendChild(comment);
        const f4 = makeIframe();
        comment.replaceWith(f4);
        assertPatched(f4, 'CharacterData.replaceWith');

        // 5. Range.prototype.insertNode
        const range = w.document.createRange();
        range.setStart(host, host.childNodes.length);
        const f5 = makeIframe();
        range.insertNode(f5);
        assertPatched(f5, 'Range.insertNode');
    } finally { w.close(); }
});

test('Facebook Watch and Reels JSON/JSONL rules strip ad breaks and sponsored entries while preserving organic videos', () => {
    const dom = new JSDOM('', { url: 'https://www.facebook.com/watch/?v=1156824053468284', runScripts: 'outside-only' });
    const w = dom.window;
    try {
        class FakeXHR {
            open(_method, url) { this._url = url; }
            get response() { return this._raw; }
            get responseText() { return this._raw; }
        }
        w.XMLHttpRequest = FakeXHR;
        w.Request = Request;
        w.__wbeScriptletCalls = {
            'json-edit': [
                ['..instream_video_ad_breaks_comet', 'matches', 'instream_video_ad_breaks_comet'],
                ['..node[?.*.__typename=="SposnoredDaat"]', 'matches', 'SposnoredDaat'],
                ['..feed_unit[?.sponsored_data.ad_id]', 'matches', 'sponsored_data'],
                ['..node[?.sponsored_data.ad_id]', 'matches', 'sponsored_data'],
            ],
            'jsonl-edit-xhr-response': [
                ['..instream_video_ad_breaks_comet', 'propsToMatch', '/graphql'],
                ['..node[?.*.__typename=="SposnoredDaat"]', 'propsToMatch', '/graphql'],
                ['..feed_unit[?.sponsored_data.ad_id]', 'propsToMatch', '/graphql'],
                ['..node[?.sponsored_data.ad_id]', 'propsToMatch', '/graphql'],
            ],
        };
        w.eval(jsonEditSource);
        w.eval(jsonlXhrSource);

        // SSR JSON.parse strips instream_video_ad_breaks_comet while keeping video id
        const ssrParsed = w.JSON.parse(JSON.stringify({
            data: {
                id: '1156824053468284',
                instream_video_ad_breaks_comet: { mid_rolls: [{ index: 0, time_offset_in_ms: 60000 }] },
            },
        }));
        assert.equal(ssrParsed.data.id, '1156824053468284');
        assert.equal('instream_video_ad_breaks_comet' in ssrParsed.data, false);

        // GraphQL JSONL strips ad breaks, obfuscated SposnoredDaat, and sponsored Reels/Watch items
        const xhr = new w.XMLHttpRequest();
        xhr.open('POST', 'https://www.facebook.com/api/graphql/');
        xhr._raw = [
            JSON.stringify({
                label: 'VideoPlayerRelay_video$defer$InstreamVideoAdBreaksPlayer_video',
                data: { id: '966030055889595', instream_video_ad_breaks_comet: { mid_rolls: [{ time_offset_in_ms: 60000 }] } },
            }),
            JSON.stringify({
                label: 'FBUnifiedVideoContainer_reels$stream',
                data: { node: { __typename: 'Story', id: 'organic_reel', sponsored_data: null } },
            }),
            JSON.stringify({
                label: 'FBUnifiedVideoContainer_reels$stream',
                data: { node: { __typename: 'Story', id: 'sponsored_reel', sponsored_data: { ad_id: '987654321' } } },
            }),
            JSON.stringify({
                label: 'CometNewsFeed$stream',
                data: { node: { __typename: 'Story', id: 'obfuscated_ad', sp: { __typename: 'SposnoredDaat' } } },
            }),
            JSON.stringify({
                data: {
                    node: {
                        section_components: {
                            edges: [
                                { node: { __typename: 'VideoHomeFeedUnitSectionComponent', feed_unit: { id: 'watch_org', sponsored_data: null } } },
                                { node: { __typename: 'VideoHomeFeedUnitSectionComponent', feed_unit: { id: 'watch_ad', sponsored_data: { ad_id: '111222' } } } },
                            ],
                        },
                    },
                },
            }),
        ].join('\n');

        const lines = xhr.responseText.split('\n').map(line => JSON.parse(line));
        assert.equal('instream_video_ad_breaks_comet' in lines[0].data, false);
        assert.equal(lines[0].data.id, '966030055889595');
        assert.equal(lines[1].data.node?.id, 'organic_reel');
        assert.equal('node' in lines[2].data, false);
        assert.equal('node' in lines[3].data, false);
        assert.equal(lines[4].data.node.section_components.edges[0].node.feed_unit?.id, 'watch_org');
        assert.equal('feed_unit' in lines[4].data.node.section_components.edges[1].node, false);
    } finally { w.close(); }
});
