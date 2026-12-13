# Safari ad blocker comparison

_Last checked December 11, 2026, against [wBlock 4.0.1](https://skula.me/project/wblock/), uBlock Origin Lite, Wipr 2, AdGuard Mini, and AdGuard for iOS (also published on [skula.me](https://skula.me/blog/safari-ad-blocker-comparison/)). I build wBlock, so weigh what follows accordingly._

## The short version

- **wBlock 4.0** ships in Standard mode with uBlock Origin's default lists and URL tracking cleanup on, keeping things minimal out of the box. Flip Show All Lists in Settings and you get full list ordering, custom sources, userscripts, UserCSS, Regex Redirects, native video controls, and iCloud sync.
- **uBlock Origin Lite** tries to be uBO with its defaults and not much else, with no digging through settings.
- **Wipr 2** is for anyone who expects to pay once and never touch the app again.
- **AdGuard Mini and AdGuard for iOS** fit if you already use AdGuard's filter lists and can live with the Mac/iOS split or paying extra for Pro/Premium features.

## At a glance

| Feature | wBlock 4.0 | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Price | Free | Free | One-time purchase | Free, Pro/Premium for extras |
| License | GPL-3.0 | GPL-3.0 | Closed | Mini source-available, iOS GPL-3.0 |
| Platforms | macOS, iOS, iPadOS, visionOS | macOS, iOS, iPadOS, visionOS | macOS, iOS, iPadOS, visionOS | Mini on Mac, iOS app elsewhere |
| Rule capacity | 750,000 + 30,000 DNR | Set by browser (MV3) | Not published | 900,000 |
| Custom lists | Yes | No on Safari | No | Mini on Mac: free / iOS: Premium |
| Userscripts | Yes | No | No | No |
| Regex redirects | Yes (Safari DNR) | No | No | No |
| Element picker | Yes | Cosmetic only | No | Yes |
| Native video | Yes | No | No | No |
| Logs | Yes | No | No | Yes |
| Sync | iCloud | No | Settings only | No |

## wBlock

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/img/filters_macos_dark.png" />
    <img src="docs/media/img/filters_macos_light.png" alt="wBlock filters on macOS" width="760" />
  </picture>
</div>

wBlock 4.0 runs on macOS 12.3+, iOS and iPadOS 15.4+, and visionOS 2+ (as the iPad app on Vision Pro). It now relies on a new filter engine written in Rust (`wblock-engine`) rather than AdGuard's SafariConverterLib, built around uBlock Origin's filter syntax and default lists while still translating AdGuard and ABP rules. Compiled rules pack dynamically across five content blockers named `wBlock 1` through `wBlock 5`. Each can hold 150,000 rules, for a total of 750,000 compiled rules, and oversized lists spread across the available slots automatically. Site-scoped cosmetic hides compile straight into native Safari rules when exceptions allow, and the Applied Rules sheet breaks everything down by engine so you can see content-blocker usage, DNR usage, and every line Safari dropped.

What static content blockers cannot express runs in `wBlock Scripts` across two layers. On the network side, Safari's Declarative Net Request engine (up to 30,000 dynamic rules) handles `$removeparam` tracking cleanup, `$uritransform` rewrites, `$redirect` stand-ins from 42 bundled files, opt-in Global Privacy Control (`Sec-GPC`, stepping aside automatically on Safari 27.3+), an optional toolbar blocked-request counter, and user Regex Redirects with exclusions, a Search Engine builder, and presets for Google (Web Search `udm=14`, Forums, Verbatim, and AI Mode), YouTube Shorts, Old Reddit, and desktop Wikipedia. On the page side, a memory-mapped runtime runs procedural cosmetics and 103 uBO scriptlets synchronously at `document_start` per origin (with AdGuard scriptlets lazy-loaded only when a list asks for them), along with userscripts, UserCSS, and the Element Zapper.

wBlock is still the only Safari blocker that runs userscripts. The engine supports both `GM_*` and `GM.*` for common APIs, restricts `GM_xmlhttpRequest` to hosts declared in `@connect`, and uses the Public Suffix List for `.tld` magic TLD matching. The built-in catalog ships with `tinyShield` (on by default), AdGuard Popup Blocker, AdGuard Extra, Disable AMP, Cross-Site Redirect Protection (Safari 26.2+), Bypass Paywalls Clean, Tube Cleaner and Player Cleaner (native Safari video controls on YouTube and other web players, with SponsorBlock plus YouTube toggles for autoplay, stable volume, and ambient mode), TwitchAdSolutions (`vaft`), Return YouTube Dislike, Dark Reader, and DeArrow. Scripts built around unusual Tampermonkey quirks may still need edits.

New installs start in Standard mode with Express Setup, a single protection overview, core category toggles, and an annoyances picker for cookie notices, pop-ups, mobile app banners, social and chat widgets, and AI lists. One switch in Settings opens Show All Lists for full list management, drag-and-drop ordering, custom lists (including one-click `abp:`, `ubo:`, and AdGuard subscribe links), and manual apply. From the Safari toolbar popover you get master protection, content filtering, per-site cosmetic filtering, per-list toggles, userscripts, the Element Zapper (with custom selector input and undo/redo in the picker, plus right-click zap on macOS and Share Sheet zapping in in-app browsers on iOS and iPadOS), and Block Autoplay toggles. Every per-site exception lives in one searchable Site Overrides ledger with undo and redo. Lists and userscripts have separate automatic update controls from hourly to weekly (with per-item opt-in and uBO diff patches when published), and on macOS updates keep running after you close the app.

Even with Standard mode cutting down initial setup, wBlock still has more moving parts than Wipr, and optional userscripts or aggressive lists can break a site in ways a static blocklist will not.

Sources: [wBlock website](https://skula.me/project/wblock/), [wBlock on GitHub](https://github.com/0xCUB3/wBlock), [App Store](https://apps.apple.com/us/app/wblock-ad-blocker-for-safari/id6746388723), [Apple content blocker docs](https://developer.apple.com/documentation/safariservices/creating-a-content-blocker)

## uBlock Origin Lite

<div align="center">
  <img src="docs/media/img/adblock_comparison/ublock_origin_lite.png" alt="uBlock Origin Lite" width="760" />
</div>

uBlock Origin Lite is a separate Manifest V3 project, rather than classic uBO in a smaller UI. It ships on the App Store for Mac, iPhone, iPad, and Vision Pro with uBO's own lists, EasyList, EasyPrivacy, and Peter Lowe's list. Everything is compiled ahead of time so the browser enforces the rules without running anything in the background. Click the toolbar icon and you can pick Basic, Optimal, or Complete mode per site.

Classic uBO gets its power from deciding at runtime what to do on every request, and MV3 strips most of that away. Dynamic filtering, response-body rewrites, some `removeparam` cases, and many regex rules do not carry over, and generic cosmetic filtering stays off unless you switch to Complete.

The [Safari version of uBlock Origin Lite](https://github.com/gorhill/uBlock/blob/master/platform/mv3/safari/ext-offscreen.js) doesn't let you subscribe to a filter list by URL like the Chromium and Firefox versions do, but you can hide elements with the picker or paste a custom filter.

Sources: [uBOL on GitHub](https://github.com/uBlockOrigin/uBOL-home), [README](https://github.com/uBlockOrigin/uBOL-home/blob/main/README.md), [FAQ](https://github.com/uBlockOrigin/uBOL-home/wiki/Frequently-asked-questions-(FAQ)), [App Store](https://apps.apple.com/us/app/ublock-origin-lite/id6745342698)

## Wipr 2

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/img/adblock_comparison/wipr_2_dark.png" />
    <img src="docs/media/img/adblock_comparison/wipr_2_light.png" alt="Wipr 2" width="760" />
  </picture>
</div>

Wipr 2 sits at the opposite end from wBlock. You pay once, flip on four native content-blocker extensions plus Wipr Extra, and walk away. Wipr Extra is a Web Extension for YouTube ads, cookie banners, and anti-adblock scripts (which needs broad site access), and regional lists pick themselves up from your device languages.

Filtr is a separate in-app purchase built on Apple's URL Filters API for iOS and macOS 26. It blocks URLs system-wide without a VPN or DNS server, though it lives outside the Safari blocker and requires the newer OS.

If there is something Wipr misses or breaks, you have no way to fix it: no custom lists, no rule editor, no element picker, and no logs. Wipr's help pages note that it does not strip UTM parameters from links, and they warn iOS users not to force-quit the app because background updates can stall.

Sources: [Wipr 2 on the App Store](https://apps.apple.com/us/app/wipr-2/id1662217862), [Wipr Help](https://kaylees.site/wipr-help.html)

## AdGuard Mini and AdGuard for iOS

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/img/adblock_comparison/adguard_mini_dark.png" />
    <img src="docs/media/img/adblock_comparison/adguard_mini_light.png" alt="AdGuard Mini" width="760" />
  </picture>
</div>

AdGuard splits Safari protection across two apps: AdGuard Mini (formerly AdGuard for Safari) on the Mac, and AdGuard for iOS on iPhone, iPad, and Vision. The full standalone AdGuard for Mac is a separate paid system-wide blocker, so I am leaving it out here.

Mini uses six content blockers (General, Privacy, Social, Security, Other, Custom) for up to 900,000 rules, with filter categories, [custom lists](https://adguard.com/support/adguard-mini-mac/subscription/need_subscription.html), user rules, element blocking, and issue reporting all free. Starting in v3.0, Mini moved to WKWebView to cut memory use and added an experimental system-wide protection option for macOS 26 and later (using Apple's URL Filters API with Private Information Retrieval, with an AdGuard license). Pro unlocks real-time filter updates, AdGuard Extra, and extra advanced filtering features.

AdGuard for iOS uses the same six content blockers plus a Web Extension for per-site toggles and element blocking, with Premium adding [custom filter lists](https://adguard.com/kb/adguard-for-ios/features/free-vs-full/), advanced rules, and scriptlets. It also includes DNS protection to catch ad and tracker domains in other apps, though DNS only sees hostnames and cannot hide elements on a page. AdGuard and AdGuard Pro on the iOS App Store unlock the same features now, so you only need one.

AdGuard maintains a deep filter ecosystem that nobody else in this group really matches, and plenty of Safari blockers still borrow from its syntax. What gets in the way is the Mac/iOS app split and paying to unlock the strongest pieces.

Sources: [AdGuard Mini](https://adguard.com/en/adguard-mini-mac/overview.html), [Mini on GitHub](https://github.com/AdguardTeam/AdGuardMiniForMac), [rule limit](https://adguard.com/kb/adguard-mini-for-mac/solving-problems/rule-limit/), [AdGuard for iOS](https://adguard.com/en/adguard-ios/overview.html), [iOS on GitHub](https://github.com/AdguardTeam/AdguardForiOS), [Safari protection](https://adguard.com/kb/adguard-for-ios/features/safari-protection/), [Web Extension](https://adguard.com/kb/adguard-for-ios/web-extension/), [AdGuard vs AdGuard Pro](https://adguard.com/kb/adguard-for-ios/adguard-and-adguard-pro/)

## Feature by feature

### Blocking

| Capability | wBlock 4.0 | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Filter engine | Custom Rust (uBO-first, AdGuard/ABP compat) | uBOL MV3 | Native content blockers | SafariConverterLib |
| Page scripts | wBlock Scripts | Content scripts | Wipr Extra | Web Extension |
| Scriptlets | uBO + AdGuard (warm start) | Some | Wipr Extra only | Yes, Premium on iOS |
| Cosmetic filtering | Native Safari + procedural | Depends on mode | Yes | Yes |
| YouTube ads | Yes | Yes, breaks often | Yes, via Wipr Extra | Yes, better with Pro |
| Twitch ads | Opt-in scripts | No dedicated option | Not documented | AdGuard Extra (Pro) |
| Strips `utm_*` | Yes (Safari DNR, default) | Yes | No | Yes |
| URL rewrites / redirects | `$uritransform`, `$redirect`, Regex Redirects | Limited | No | Limited |
| System-wide | No | No | Filtr (paid, OS 26) | Mini (experimental, paid, macOS 26+), DNS on iOS |

### Control

| Capability | wBlock 4.0 | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Modes | Standard + Show All Lists | Basic / Optimal / Complete | Single mode | Single mode |
| Custom lists | URL, paste, file, or subscribe link | No on Safari | No | Mini on Mac: free / iOS: Premium |
| User rules | Yes | Custom filters | No | Yes |
| Userscripts | Yes (`.tld` + `GM_*`/`GM.*`) | No | No | No |
| Userstyles | Yes (CSS, USO, Less, Stylus) | No | No | No |
| Regex redirects | Yes, with exclusions & presets | No | No | No |
| Element picker | Popover, right-click, iOS share sheet | Cosmetic only | No | Yes |
| Per-site switches | Master, filtering, cosmetic, lists, scripts, zapper, autoplay | Filtering mode | On/off | On/off |
| Lists for chosen sites | Yes | No | No | No |
| Updates | Hourly to weekly (uBO diffs) | With extension updates | Automatic | Automatic, real-time with Pro |
| Sync | iCloud | No | Settings only | No |
| Logs | Yes | No | No | Yes |

### Project

| Detail | wBlock 4.0 | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Written in | Swift, Rust, JavaScript | JavaScript | Swift | Swift, WKWebView UI (Mini) / Swift (iOS) |
| GitHub stars | 3,376 | 4,149 | n/a | 1,195 / 1,735 |
| Privacy label | Data Not Collected | Data Not Collected | Data Not Collected | Data Not Collected |
| Idle RAM | ~40 MB | ~120 MB | ~50 MB | ~100 MB (Mini v2; v3 moved to WKWebView) |

Star counts are from December 11, 2026. Idle RAM is a rough measurement from a 2023 M2 Pro MacBook Pro with a few tabs open and one blocker active (AdGuard Mini moved from Electron to WKWebView in v3.0 and has not been re-benchmarked yet). Lists, tabs, and sites move memory use around a lot, so treat those numbers as a ballpark.

## How wBlock works around static rules

Static rules cannot do everything on Safari. Every real Safari blocker is a mix of native content blockers inside WebKit (enforced without waking the app) and a Safari Web Extension. Classic uBlock Origin checks each request on the spot, which Safari's content blocker API does not allow, so wBlock combines exception rules, Safari's Declarative Net Request engine, fingerprinted rebuilds, and page scripts.

When you turn content filtering off for a domain, wBlock appends one rule to the content blockers alongside a high-priority DNR `allow` rule for that domain:

```json
{
  "action": { "type": "ignore-previous-rules" },
  "trigger": { "url-filter": ".*", "if-domain": ["*site.com"] }
}
```

Safari then ignores every blocking rule before it on that domain. That is coarser than uBO's dynamic matrix, though it gives you a clean off switch with nothing running in the background. Cosmetic filtering, userscripts, the Element Zapper, and autoplay each keep their own per-site switches, so turning content filtering off leaves the rest running unless you flip the master switch.

wBlock's Rust engine packs lists dynamically across `wBlock 1` through `wBlock 5`, sharding oversized lists when needed, and hashes each target with a 64-bit fingerprint. When you toggle a list or edit a site, only the blockers whose output actually changed get recompiled and reloaded by Safari. An `@@` exception stays in the same blocker as the rule it cancels, even if the two lists would otherwise land in different slots. Safari still has to reload the affected rule sets before a change takes effect, and there is no way around that.

Site-scoped cosmetic hides compile straight into Safari's native `css-display-none` rules whenever exceptions allow. Network rules the content blocker API cannot express (`$removeparam`, `$uritransform`, `$redirect`, user Regex Redirects, and `Sec-GPC`) compile into Safari's Declarative Net Request engine inside `wBlock Scripts`, with a lightweight page fallback only for value-dependent regexes or older Safari top-frame cases. Everything dynamic (procedural cosmetics, warm-replayed scriptlets, userscripts, userstyles, the Element Zapper, and autoplay control) stays in `wBlock Scripts`.

## Notes

Safari caps each content blocker at 150,000 compiled rules. wBlock uses five content blockers (plus up to 30,000 dynamic DNR rules), AdGuard uses six, and Wipr uses four without publishing a total. uBOL's limits come from how the browser enforces MV3 declarative rulesets instead of content blocker slots.

The paid standalone AdGuard for Mac runs userscripts; AdGuard Mini and AdGuard for iOS do not.

GitHub's language bar counts bundled filter data and test harnesses, so the "Written in" row describes the shipped apps rather than raw repository percentages.

I left out ad-block tester scores on purpose since they mostly measure which filter lists you have turned on, and a single list update can shift the score.

## Sources

- [Apple: Creating a content blocker](https://developer.apple.com/documentation/safariservices/creating-a-content-blocker)
- [uBOL README](https://github.com/uBlockOrigin/uBOL-home/blob/main/README.md) and [FAQ](https://github.com/uBlockOrigin/uBOL-home/wiki/Frequently-asked-questions-(FAQ))
- [Wipr Help](https://kaylees.site/wipr-help.html)
- [AdGuard Mini](https://adguard.com/en/adguard-mini-mac/overview.html), [rule limit](https://adguard.com/kb/adguard-mini-for-mac/solving-problems/rule-limit/), [AdGuard for iOS](https://adguard.com/en/adguard-ios/overview.html), [Safari protection](https://adguard.com/kb/adguard-for-ios/features/safari-protection/), [Web Extension](https://adguard.com/kb/adguard-for-ios/web-extension/)
- GitHub API for [wBlock](https://api.github.com/repos/0xCUB3/wBlock), [uBOL](https://api.github.com/repos/uBlockOrigin/uBOL-home), [AdGuard Mini](https://api.github.com/repos/AdguardTeam/AdGuardMiniForMac), and [AdGuard for iOS](https://api.github.com/repos/AdguardTeam/AdguardForiOS)
