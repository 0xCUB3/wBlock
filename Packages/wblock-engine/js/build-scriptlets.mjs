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
// uBO's remove-attr observes { attributes: true } but omits attribute records in mutationHandler.
const removeAttr = byName.get('remove-attr.js');
if (!removeAttr) throw new Error('missing remove-attr.js');
const removeAttrSrc = source(removeAttr);
const attrLoop = 'for ( const { addedNodes, removedNodes } of mutations ) {';
if (!removeAttrSrc.includes(attrLoop)) {
  throw new Error('missing remove-attr.js mutation loop');
}
removeAttr.content = removeAttrSrc.replace(
  attrLoop,
  `for ( const { type, target, addedNodes, removedNodes } of mutations ) {
            if ( type === 'attributes' ) {
                if ( lazily ) { return rmAttrLazily(); }
                if ( target.nodeType === 1 && target.isConnected ) {
                    if ( target.matches(selector) ) { rmattrFromNode(target); }
                    if ( target.childElementCount ) { rmattr(target.querySelectorAll(selector)); }
                }
                continue;
            }`
);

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
for (const resource of resources) {
  // Scriptlets are `name.js` functions; redirect stand-ins have no function.
  if (!resource.name.endsWith('.js')) continue;
  const fn = /^\s*function\s+([A-Za-z_$][\w$]*)\s*\(/.exec(source(resource));
  if (!fn) continue;
  const name = resource.name.slice(0, -'.js'.length);
  const incremental = resource.name === 'remove-class.js' || resource.name === 'remove-attr.js';
  const body = withDependencies(resource.name).join('\n')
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
