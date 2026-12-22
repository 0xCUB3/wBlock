// Every string the UI looks up must exist in every language (#1288). A missing
// key silently shows English, so nothing else catches it.
import { readFileSync, readdirSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const read = (rel) => readFileSync(resolve(root, rel), 'utf8');
const failures = [];
const unescape = (s) => s.replace(/\\n/g, '\n').replace(/\\(["\\])/g, '$1');
const STRING = String.raw`"((?:[^"\\]|\\.)*)"`;
// Languages may reorder arguments by numbering them.
const placeholders = (s) => {
  const found = s.match(/%(?:\d+\$)?(?:@|s|d|lld)/g) ?? [];
  const numbered = found.every((p) => p.includes('$'));
  return (numbered ? found.sort((a, b) => parseInt(a.slice(1)) - parseInt(b.slice(1))) : found).map((p) => p.replace(/\d+\$/, '')).join();
};

const tables = Object.fromEntries(readdirSync(resolve(root, 'wBlock')).filter((d) => d.endsWith('.lproj')).map((d) => [
  d, new Map([...read(`wBlock/${d}/Localizable.strings`).matchAll(new RegExp(`^${STRING}\\s*=\\s*${STRING};`, 'gm'))]
    .map((m) => [unescape(m[1]), unescape(m[2])])),
]));
const english = tables['en.lproj'];
const known = new Set([...english.keys(), ...[...read('wBlock/en.lproj/Localizable.stringsdict').matchAll(/^\t<key>(.*)<\/key>/gm)].map((m) => m[1])]);

for (const [dir, table] of Object.entries(tables)) {
  for (const key of english.keys()) if (!table.has(key)) failures.push(`${dir} is missing "${key}"`);
  for (const [key, value] of table) {
    if (!english.has(key)) failures.push(`${dir} has "${key}", which en.lproj lacks`);
    if (!value) failures.push(`${dir} has an empty "${key}"`);
    if (placeholders(key) !== placeholders(value)) failures.push(`${dir} changes the placeholders in "${key}"`);
  }
}

// Shown as written in every language, or only in the simulator.
const untranslated = new Set(['wBlock', 'wBlock Scripts', 'A', 'Continue without Safari',
  'This simulator can’t check Safari content blockers. You can save your choices without applying them to Safari.']);
const lookups = [
  // Localizing calls and the LocalizedStringKey labels this app's views take.
  new RegExp(String.raw`(?:\b(?:Text|Label|Button|Toggle|Picker|Section|Menu|Link|TextField|LocalizedStringKey|NSLocalizedString|AddContentNote|protectionToggle|LocalizedStrings\.(?:text|format)|String\(\s*localized:|pageTitle|navigationTitle|help|alert)\(?|\b(?:header|title|detail|text|prompt|label):)\s*${STRING}`, 'g'),
  // Switches that return a key, such as ContentView.categorySubtitle.
  new RegExp(String.raw`\bcase \.[^:"\n]+: (?:return )?${STRING}`, 'g'),
  // Either side of a ternary. Labels and dictionary keys have no space before the colon.
  new RegExp(String.raw`\s[?:] ${STRING}`, 'g'),
];
for (const file of readdirSync(resolve(root, 'wBlock')).filter((f) => f.endsWith('.swift') && f !== 'FilterListLoader.swift')) {
  const source = read(`wBlock/${file}`).replace(/^\s*\/\/.*$/gm, '').replace(/comment:\s*"(?:[^"\\]|\\.)*"/g, '');
  for (const [i, pattern] of lookups.entries()) {
    for (const [, raw] of source.matchAll(pattern)) {
      const key = unescape(raw);
      if (raw.includes('\\(') || !/^[A-Z]/.test(key) || known.has(key) || untranslated.has(key)) continue;
      if (i > 0 && !/^[A-Z].* .*[a-z]/.test(key)) continue;
      failures.push(`${file} shows "${key}", which has no translations`);
    }
  }
}

// Text that the app translates but wBlockCoreService declares.
const presets = [...read('wBlockCoreService/RegexRedirectPreference.swift').matchAll(new RegExp(`Preset\\(id: ${STRING}, title: ${STRING},\\s*subtitle: ${STRING}`, 'g'))];
const scripts = [...read('wBlockCoreService/BuiltInUserScripts.swift').matchAll(new RegExp(`static let \\w+Description\\s*=\\s*${STRING}`, 'g'))];
if (!presets.length || !scripts.length) failures.push('found no redirect presets or built-in userscript descriptions to check');
for (const key of [...presets.flatMap((m) => [m[2], m[3]]), ...scripts.map((m) => m[1])].map(unescape)) {
  if (!known.has(key)) failures.push(`wBlockCoreService declares "${key}", which has no translations`);
}

// Messages wBlockCoreService looks up itself. Interpolated values become placeholders in the key.
const anyValue = (key) => key.replace(/\\\((?:[^()]|\([^()]*\))*\)|%(?:\d+\$)?(?:@|d|lld)/g, '%@');
const knownShapes = new Set([...known].map(anyValue));
for (const file of readdirSync(resolve(root, 'wBlockCoreService')).filter((f) => f.endsWith('.swift'))) {
  const source = read(`wBlockCoreService/${file}`);
  const calls = [...source.matchAll(new RegExp(String.raw`(?:String\(\s*localized:|CompileFailure\(\s*message:)\s*${STRING}`, 'g'))];
  const ternaries = [...source.matchAll(new RegExp(String.raw`isExclude\s*\? ${STRING}\s*: ${STRING}`, 'g'))];
  for (const raw of [...calls.map((m) => m[1]), ...ternaries.flatMap((m) => [m[1], m[2]])]) {
    if (!knownShapes.has(unescape(anyValue(raw)))) failures.push(`${file} shows "${raw}", which has no translations`);
  }
}

const resources = 'wBlock Scripts (iOS)/Resources';
const popup = read(`${resources}/pages/popup/popup.js`), html = read(`${resources}/pages/popup/popup.html`);
const popupKeys = new Set([
  ...[...html.matchAll(/data-i18n="([^"]+)"/g)].map((m) => m[1]),
  ...[...popup.matchAll(/\bt\('([^']+)'/g)].map((m) => m[1]),
  ...['ads', 'privacy', 'security', 'multipurpose', 'annoyances', 'regional', 'experimental', 'custom'].map((c) => `popup_category_${c}`),
]);
const englishMessages = JSON.parse(read(`${resources}/_locales/en/messages.json`));
const locales = readdirSync(resolve(root, resources, '_locales'));
const popupLocale = { 'pt-BR': 'pt_BR', 'zh-Hans': 'zh_CN', 'zh-Hant': 'zh_TW' };
for (const language of Object.keys(tables).map((d) => d.replace('.lproj', ''))) {
  if (!locales.includes(popupLocale[language] ?? language)) failures.push(`the Safari popup has no ${language} translation`);
}
for (const locale of locales) {
  const messages = JSON.parse(read(`${resources}/_locales/${locale}/messages.json`));
  for (const key of new Set([...popupKeys, ...Object.keys(englishMessages)])) {
    if (!messages[key]?.message) failures.push(`_locales/${locale} is missing ${key}`);
  }
}

if (failures.length > 0) {
  console.error(`Localization check failed (${failures.length}):`);
  for (const f of new Set(failures)) console.error(`  - ${f}`);
  process.exit(1);
}
console.log(`Localization check passed (${english.size} app strings, ${Object.keys(tables).length} languages).`);
