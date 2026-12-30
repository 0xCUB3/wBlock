// Writes one self-contained file per uBO scriptlet (resources/resources.json)
// into OUT_DIR, for wBlock Scripts to inject with
// `scripting.executeScript({ files, world: 'MAIN' })`, which page CSP does not
// block. Each file runs every call queued for it under
// `globalThis.__wbeScriptletCalls[name]` (set by background.js just before)
// and removes the queue.
//
//   node build-scriptlets.mjs OUT_DIR
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const out = process.argv[2];
if (!out) {
  console.error('usage: node build-scriptlets.mjs OUT_DIR');
  process.exit(2);
}
const resources = JSON.parse(readFileSync(path.join(here, '../resources/resources.json'), 'utf8'));
resources.push({
  name: 'trusted-youtube-player-request.js',
  content: readFileSync(path.join(here, 'youtube-player-request.js'), 'utf8'),
});
resources.push({
  name: 'trusted-youtube-backoff-recovery.js',
  content: readFileSync(path.join(here, 'youtube-backoff-recovery.js'), 'utf8'),
});
// The silent stand-ins are the bundled noop files, so the page and the redirect rules share one copy of each.
const bundledRedirect = name => readFileSync(path.join(here, '../../../wBlock Scripts (iOS)/Resources/redirects', name)).toString('base64');
resources.push({
  name: 'trusted-spotify-ad-media.js',
  content: readFileSync(path.join(here, 'spotify-ad-media.js'), 'utf8')
    .replace('__SILENT_MP4__', bundledRedirect('noopmp4.mp4'))
    .replace('__SILENT_MP3__', bundledRedirect('noopmp3.mp3')),
});
const byName = new Map(resources.map(r => [r.name, r]));
// Keep literal response replacements streaming; full-body predicates still use uBO's path.
const responseHook = byName.get('replace-fetch-response.fn');
if (!responseHook) throw new Error('missing replace-fetch-response.fn');
responseHook.content = readFileSync(path.join(here, 'replace-fetch-response.js'), 'utf8');
// Share one Function.prototype.toString proxy per page and guard against recursive page wrappers.
const proxyApply = byName.get('proxy-apply.fn');
if (!proxyApply) throw new Error('missing proxy-apply.fn');
proxyApply.content = readFileSync(path.join(here, 'proxy-apply.js'), 'utf8');
const source = r => (/^[A-Za-z0-9+/=\s]+$/.test(r.content) ? Buffer.from(r.content, 'base64').toString('utf8') : r.content);
// Each scriptlet runs in its own file, so later scriptlets (e.g.
// jsonl-edit-xhr-response after json-edit) would otherwise bind safe.JSON_parse
// to an already-wrapped JSON.parse and miss edits when the inner parse prunes first.
const safeSelfRes = byName.get('safe-self.fn');
if (!safeSelfRes) throw new Error('missing safe-self.fn');
const safeSelfSrc = source(safeSelfRes).replace(/\r\n/g, '\n');
const safeJsonAnchor = `        'JSON_parse': Function.prototype.call.bind(self.JSON.parse, self.JSON),
        'JSON_stringify': Function.prototype.call.bind(self.JSON.stringify, self.JSON),`;
if (!safeSelfSrc.includes(safeJsonAnchor)) {
  throw new Error('missing safe-self.fn JSON anchor');
}
safeSelfRes.content = safeSelfSrc.replace(
  safeJsonAnchor,
  `        'JSON_parse': (() => {
            const k = Symbol.for('wbe.nativeJSONParse');
            if ( typeof self[k] !== 'function' ) {
                try { Object.defineProperty(self, k, { value: Function.prototype.call.bind(self.JSON.parse, self.JSON), configurable: true }); } catch {}
            }
            return typeof self[k] === 'function' ? self[k] : Function.prototype.call.bind(self.JSON.parse, self.JSON);
        })(),
        'JSON_stringify': (() => {
            const k = Symbol.for('wbe.nativeJSONStringify');
            if ( typeof self[k] !== 'function' ) {
                try { Object.defineProperty(self, k, { value: Function.prototype.call.bind(self.JSON.stringify, self.JSON), configurable: true }); } catch {}
            }
            return typeof self[k] === 'function' ? self[k] : Function.prototype.call.bind(self.JSON.stringify, self.JSON);
        })(),`
);
// uBO's remove-attr observes { attributes: true } but omits attribute records in mutationHandler,
// and with `asap` strips inside the observer callback (risking an endless microtask loop with
// pages that restore the attribute). Defer every mutation response to rmAttrLazily().
const removeAttr = byName.get('remove-attr.js');
if (!removeAttr) throw new Error('missing remove-attr.js');
const removeAttrSrc = source(removeAttr);
const recordLoop = /for \( const \{ addedNodes, removedNodes \} of mutations \) \{\n[^]*?\n {8}\}\n/;
if (!recordLoop.test(removeAttrSrc)) {
  throw new Error('missing remove-attr.js mutation loop');
}
removeAttr.content = removeAttrSrc.replace(
  recordLoop,
  `for ( const { type, addedNodes } of mutations ) {
            if ( type === 'attributes' ) { return rmAttrLazily(); }
            for ( const node of addedNodes ) {
                if ( node.nodeType === 1 ) { return rmAttrLazily(); }
            }
        }
`
);
// uBO's trusted-prevent-dom-bypass checks exact 'about:blank' (misses
// 'about:blank#...' used by Facebook's ghost_owl), fails to reset me/it across
// space-separated property chains, and cannot overwrite non-writable WebIDL
// constructor `.prototype` properties (e.g. XMLHttpRequest.prototype).
const preventDomBypass = byName.get('trusted-prevent-dom-bypass.js');
if (!preventDomBypass) throw new Error('missing trusted-prevent-dom-bypass.js');
const preventDomBypassSrc = source(preventDomBypass).replace(/\r\n/g, '\n');
const bypassTarget = `        if ( elems.length === 0 ) { return r; }
        for ( const elem of elems ) {
            try {
                if ( \`\${elem.contentWindow}\` !== '[object Window]' ) { continue; }
                if ( elem.contentWindow.location.href !== 'about:blank' ) {
                    if ( elem.contentWindow.location.href !== self.location.href ) {
                        continue;
                    }
                }
                if ( targetProp !== '' ) {
                    const chains = targetProp.split(/\\s+/);
                    let me = self, it = elem.contentWindow;
                    for ( let chain of chains ) {
                        for (;;) {
                            const pos = chain.indexOf('.');
                            if ( pos === -1 ) { break; }
                            const prop = chain.slice(0, pos);
                            me = me[prop]; it = it[prop];
                            chain = chain.slice(pos+1);
                        }
                        it[chain] = me[chain];
                    }
                } else {`;
if (!preventDomBypassSrc.includes(bypassTarget)) {
  throw new Error('missing trusted-prevent-dom-bypass.js patch anchor');
}
preventDomBypass.content = preventDomBypassSrc.replace(
  bypassTarget,
  `        if ( elems.size === 0 ) { return r; }
        for ( const elem of elems ) {
            try {
                if ( \`\${elem.contentWindow}\` !== '[object Window]' ) { continue; }
                const href = elem.contentWindow.location.href;
                if ( href !== 'about:blank' && !href.startsWith('about:blank#') && !href.startsWith('about:blank?') && href !== self.location.href ) {
                    continue;
                }
                if ( targetProp !== '' ) {
                    const chains = targetProp.split(/\\s+/);
                    for ( let chain of chains ) {
                        if ( !chain ) { continue; }
                        try {
                            let me = self, it = elem.contentWindow;
                            let parentMe = null, parentIt = null, parentProp = '';
                            for (;;) {
                                const pos = chain.indexOf('.');
                                if ( pos === -1 ) { break; }
                                const prop = chain.slice(0, pos);
                                parentMe = me; parentIt = it; parentProp = prop;
                                me = me[prop]; it = it[prop];
                                chain = chain.slice(pos+1);
                            }
                            try {
                                it[chain] = me[chain];
                            } catch {
                                if ( chain === 'prototype' && parentIt && parentMe && parentProp ) {
                                    parentIt[parentProp] = parentMe[parentProp];
                                }
                            }
                            if ( chain === 'prototype' && it[chain] !== me[chain] && parentIt && parentMe && parentProp ) {
                                parentIt[parentProp] = parentMe[parentProp];
                            }
                        } catch {
                        }
                    }
                } else {`
);

// Let native code do the throw that aborts a page script (see abort-natively.js).
function patch(name, replacements) {
  const resource = byName.get(name);
  if (!resource) throw new Error(`missing ${name}`);
  resource.content = replacements.reduce((src, [from, to]) => {
    if (!src.includes(from)) throw new Error(`missing ${name} abort anchor: ${from}`);
    return src.replaceAll(from, () => to);
  }, source(resource).replace(/\r\n/g, '\n'));
}
patch('abort-on-property-read.js', [
  ['const abort = function() {', 'const abort = new Proxy(function() {}, { get apply() {'],
  ['throw new ReferenceError(exceptionToken);\n    };', 'return abortNatively(exceptionToken);\n    } });'],
]);
patch('abort-on-property-write.js', [
  ['set: function() {', 'set: new Proxy(function() {}, { get apply() {'],
  ['throw new ReferenceError(exceptionToken);\n        }', 'return abortNatively(exceptionToken);\n        } })'],
]);
// Matching inside the `apply` lookup keeps the stack depth that rules can match on.
patch('abort-on-stack-trace.js', [
  ['get: function() {\n                    const log', 'get: new Proxy(function() { return v; }, { get apply() {\n                    const log'],
  ['set: function(a) {\n                    const log', 'set: new Proxy(function(a) { v = a; }, { get apply() {\n                    const log'],
  ['throw new ReferenceError(getExceptionTokenFn());', 'return abortNatively(getExceptionTokenFn());'],
  ['}\n                    return v;\n                },', '}\n                } }),'],
  ['}\n                    v = a;\n                },', '}\n                } }),'],
]);
// These decide from the call's arguments, so background.js's injected wrapper throws once they return.
for (const name of ['trusted-suppress-native-method.js', 'trusted-override-element-method.js']) {
  patch(name, [
    ['proxyApplyFn(methodPath, function(context) {', 'const abortMark = {};\n    proxyApplyFn(methodPath, function(context) {'],
    ['throw new ReferenceError();', 'return abortMark;'],
    ['\n    });\n}', '\n    }, { wrapTrap: trap => calls.throwOnMark(trap, abortMark) });\n}'],
  ]);
}
patch('abort-current-script.fn', [
  ['throw new ReferenceError(exceptionToken);', 'return abortNatively(exceptionToken);'],
  ['get: function() {\n            validate();', 'abort: validate,\n        get: function() {'],
  ['set: function(a) {\n            validate();', 'set: function(a) {'],
]);
patch('trap-property-access.fn', [
  ['        safe.Object_defineProperty(owner, prop, {\n            get() {\n                return trapPropertyFn.getter(owner, prop);\n            },\n            set(value) {\n                trapPropertyFn.setter(owner, prop, value);\n            }\n        });',
    `        const get = function() { return trapPropertyFn.getter(owner, prop); };
        const set = function(value) { trapPropertyFn.setter(owner, prop, value); };
        const aborting = {
            get apply() {
                for ( const desc of entry.stack ) {
                    const abort = desc.abort?.();
                    if ( abort ) { return abort; }
                }
            }
        };
        safe.Object_defineProperty(owner, prop, handler.abort
            ? { get: new Proxy(get, aborting), set: new Proxy(set, aborting) }
            : { get, set });`],
]);
// Guard against two conflicting cookie/storage rules (for example cached
// uBlock + AdGuard Cookie Notices entries) overwriting the same key on one
// page load and causing a reload loop (#1303).
patch('set-cookie.fn', [
  ['    const cookieBefore = getCookieFn(name);\n    if ( cookieBefore !== undefined && options.dontOverwrite ) { return; }\n    if ( cookieBefore === value && options.reload ) { return; }',
    `    if ( path !== '' && path !== '/' && path !== 'none' ) { return; }
    const claimedKey = Symbol.for('wbe.cookiesClaimed');
    let claimed = globalThis[claimedKey];
    if ( !claimed || typeof claimed !== 'object' ) {
        claimed = Object.create(null);
        try { Object.defineProperty(globalThis, claimedKey, { value: claimed, configurable: true }); } catch {}
    }
    if ( claimed[name] ) { return; }
    claimed[name] = 1;

    const cookieBefore = getCookieFn(name);
    if ( cookieBefore !== undefined && options.dontOverwrite ) { return; }
    if ( cookieBefore === value && options.reload ) { return; }`],
]);
patch('set-local-storage-item.fn', [
  ['    let modified = false;\n\n    try {\n        const storage = self[`${which}Storage`];',
    `    const claimedKey = Symbol.for('wbe.storageClaimed');
    let claimed = globalThis[claimedKey];
    if ( !claimed || typeof claimed !== 'object' ) {
        claimed = Object.create(null);
        try { Object.defineProperty(globalThis, claimedKey, { value: claimed, configurable: true }); } catch {}
    }
    const slot = \`\${which}:\${key}\`;
    if ( claimed[slot] ) { return; }
    claimed[slot] = 1;

    let modified = false;

    try {
        const storage = self[\`\${which}Storage\`];`],
]);

// Dependencies first, each once.
function withDependencies(name, seen = new Set(), parts = []) {
  if (seen.has(name)) return parts;
  seen.add(name);
  const resource = byName.get(name);
  if (!resource) throw new Error(`missing resource ${name}`);
  for (const dependency of resource.dependencies ?? []) withDependencies(dependency, seen, parts);
  parts.push(source(resource));
  return parts;
}

rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
let count = 0;
const abortNatively = readFileSync(path.join(here, 'abort-natively.js'), 'utf8');
for (const resource of resources) {
  // Scriptlets are `name.js` functions; redirect stand-ins have no function.
  if (!resource.name.endsWith('.js')) continue;
  const fn = /^\s*function\s+([A-Za-z_$][\w$]*)\s*\(/.exec(source(resource));
  if (!fn) continue;
  const name = resource.name.slice(0, -'.js'.length);
  const incremental = resource.name === 'remove-class.js' || resource.name === 'remove-attr.js';
  const scriptletSource = withDependencies(resource.name).join('\n');
  const body = (scriptletSource.includes('abortNatively(') ? abortNatively : '') + scriptletSource
    + (incremental ? '\n' + readFileSync(path.join(here, 'dom-token-removal.js'), 'utf8') : '');
  const file = `(function () {
try {
const queue = globalThis.__wbeScriptletCalls;
const calls = queue && queue[${JSON.stringify(name)}];
if (!calls) return null;
delete queue[${JSON.stringify(name)}];
${body}
for (const args of calls) {
try { ${incremental ? `if (removeDOMTokens(${JSON.stringify(name)}, ...args)) continue; ` : ''}${fn[1]}(...args); } catch (_) {}
}
} catch (_) {}
return null;
})();
`;
  writeFileSync(path.join(out, `${name}.js`), file);
  count++;
}
console.log(`wrote ${count} scriptlets to ${out}`);
