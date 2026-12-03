# Safari ad blocker comparison (wBlock 4.0 beta)

_Last checked December 3, 2026, against wBlock 4.0 (beta), uBlock Origin Lite, Wipr 2, AdGuard Mini, and AdGuard for iOS. I build wBlock, so weigh what follows accordingly._

## The short version

- **wBlock 4.0 (beta)** starts in Standard mode with uBlock Origin's default lists and URL tracking cleanup on; flipping Show All Lists in Settings exposes full list ordering, custom sources, userscripts, UserCSS, Regex Redirects, native video controls, and iCloud sync.
- **uBlock Origin Lite** is the closest declarative match to running classic uBO on its defaults without touching settings.
- **Wipr 2** is built for people who want to pay once and never open the app again.
- **AdGuard Mini and AdGuard for iOS** fit best if you already rely on AdGuard's filter lists and do not mind the Mac/iOS split or paying for Pro extras.

## At a glance

| Feature | wBlock 4.0 (beta) | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Price | Free | Free | One-time purchase | Free, Pro/Premium for extras |
| License | GPL-3.0 | GPL-3.0 | Closed | Mini source-available, iOS GPL-3.0 |
| Platforms | macOS, iOS, iPadOS, visionOS | macOS, iOS, iPadOS, visionOS | macOS, iOS, iPadOS, visionOS | Mini on Mac, iOS app elsewhere |
| Rule capacity | 750,000 + 30,000 DNR | Set by browser (MV3) | Not published | 900,000 |
| Custom lists | Yes | Yes, within MV3 limits | No | Yes |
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

wBlock runs on macOS 12.3+, iOS and iPadOS 15.4+, and visionOS 2+ (as the iPad app on Vision Pro). In 4.0, wBlock replaced AdGuard's SafariConverterLib with its own Rust filter engine (`wblock-engine`) built around uBlock Origin's filter syntax and default filter lists, while still translating AdGuard and ABP rules. Compiled rules pack dynamically across five Safari content blockers (`wBlock 1` through `wBlock 5`, 150,000 rules each, for up to 750,000 compiled rules), and oversized lists shard across slots automatically. Site-scoped cosmetic hides compile straight into native Safari rules whenever exceptions allow, and the Applied Rules sheet splits everything by engine so you can see content-blocker usage, DNR usage, and every line Safari dropped.

What static content blockers cannot handle runs inside `wBlock Scripts` across two layers. At the network layer, Safari's Declarative Net Request engine (up to 30,000 dynamic rules) strips `$removeparam` tracking parameters, compiles uBO `$uritransform` rewrites, serves `$redirect` stand-in resources from 42 bundled files, sends opt-in Global Privacy Control (`Sec-GPC`, stepping aside automatically on Safari 27.3+), drives an optional toolbar blocked-request counter, and runs user-defined Regex Redirects with exclusion patterns and built-in presets for Google Web Search (`udm=14`), YouTube Shorts as regular videos, Old Reddit, and desktop Wikipedia. On the page itself, a memory-mapped runtime runs procedural cosmetics, 103 uBO scriptlets with warm per-origin synchronous replay at `document_start` (plus lazy-loaded AdGuard scriptlets when a list needs one), userscripts, UserCSS, and the Element Zapper.

wBlock is still the only Safari blocker that runs userscripts. The engine covers both `GM_*` and `GM.*` for common APIs, supports `.tld` magic TLD matching via the Public Suffix List, and restricts `GM_xmlhttpRequest` to hosts declared in `@connect`. The built-in catalog ships with `tinyShield` (enabled by default), AdGuard Popup Blocker, AdGuard Extra, Disable AMP, Cross-Site Redirect Protection on Safari 26.2+, Tube Cleaner and Player Cleaner (native Safari video controls on YouTube and other web players, with SponsorBlock, plus YouTube toggles for autoplay, stable volume, and ambient mode), DeArrow, Dark Reader, Return YouTube Dislike, Bypass Paywalls Clean, and TwitchAdSolutions (`vaft`). Scripts that depend on unusual Tampermonkey quirks may still need edits.

For new installs, 4.0 starts in Standard mode with Express Setup, a single protection overview, core category toggles, and an annoyances picker covering cookie notices, pop-ups, mobile app banners, social widgets, chat widgets, and anti-AI lists. One switch in Settings opens Show All Lists for full list management, drag-and-drop ordering, custom lists, and manual apply. In Safari, the toolbar popover exposes master protection, content filtering, per-site cosmetic filtering, per-list and category controls, userscripts, the Element Zapper, and autoplay switches. Every per-site exception lives in one searchable Site Overrides ledger with undo and redo. On macOS you can right-click any page element to zap it, and on iPhone and iPad the Element Zapper also works from the Share Sheet in other apps' in-app browsers. Lists update on a schedule from hourly to weekly using uBO diff patches when published, and keep updating on macOS even with the app closed.

Even with Standard mode cutting down first-launch setup, wBlock still has more moving parts than Wipr, and turning on optional userscripts or aggressive lists can break a site in ways a static blocklist will not.

Sources: [wBlock on GitHub](https://github.com/0xCUB3/wBlock), [App Store](https://apps.apple.com/us/app/wblock/id6746388723), [Apple content blocker docs](https://developer.apple.com/documentation/safariservices/creating-a-content-blocker)

## uBlock Origin Lite

<div align="center">
  <img src="docs/media/img/adblock_comparison/ublock_origin_lite.png" alt="uBlock Origin Lite" width="760" />
</div>

uBlock Origin Lite is a separate Manifest V3 project, not classic uBO with a smaller interface. Rules are prepared ahead of time and enforced by the browser with nothing filtering in the background. It ships on the App Store for Mac, iPhone, iPad, and Vision Pro with uBO's own lists, EasyList, EasyPrivacy, and Peter Lowe's list. The popup offers Basic, Optimal, and Complete modes to control how much it can do on the current site.

Classic uBO gets its power from deciding on each request at runtime, and MV3 takes most of that away. The uBOL FAQ lists what does not carry over, including dynamic filtering, response-body rewriting, some `removeparam` cases, and many regex rules. Generic cosmetic filtering stays off unless you select Complete.

In June 2026 the FAQ began noting that custom filters and external list subscriptions now work within the declarative model. That narrows the gap, though uBOL remains an install-once blocker you rarely touch afterward.

Sources: [uBOL on GitHub](https://github.com/uBlockOrigin/uBOL-home), [README](https://github.com/uBlockOrigin/uBOL-home/blob/main/README.md), [FAQ](https://github.com/uBlockOrigin/uBOL-home/wiki/Frequently-asked-questions-(FAQ)), [App Store](https://apps.apple.com/us/app/ublock-origin-lite/id6745342698)

## Wipr 2

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/img/adblock_comparison/wipr_2_dark.png" />
    <img src="docs/media/img/adblock_comparison/wipr_2_light.png" alt="Wipr 2" width="760" />
  </picture>
</div>

Wipr 2 sits at the opposite end from wBlock. You pay once, turn on four blocklist extensions and Wipr Extra, and leave it alone. There are no custom lists, rule editor, element picker, or logs, and Wipr's FAQ makes clear those are not planned because having nothing to tweak is the point.

Underneath, it is a real Safari blocker: the blocklists run as native content blockers, and Wipr Extra is a Web Extension that handles YouTube ads, cookie banners, and anti-adblock scripts (which requires broad site access). Regional lists pick themselves up from your device languages. Wipr's help pages note that it does not strip UTM parameters from links, and they warn iOS users not to force-quit the app because background updates can stall.

Filtr is a separate in-app purchase built on Apple's URL Filters API for iOS and macOS 26. It blocks URLs system-wide without a VPN or DNS server. That is useful, though it lives outside the Safari blocker and requires the newer OS.

If Wipr misses an ad or breaks a page, you have nothing to adjust.

Sources: [Wipr 2 on the App Store](https://apps.apple.com/us/app/wipr-2/id1662217862), [Wipr Help](https://kaylees.site/wipr-help.html)

## AdGuard Mini and AdGuard for iOS

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/img/adblock_comparison/adguard_mini_dark.png" />
    <img src="docs/media/img/adblock_comparison/adguard_mini_light.png" alt="AdGuard Mini" width="760" />
  </picture>
</div>

AdGuard splits Safari protection across two apps. AdGuard Mini (formerly AdGuard for Safari) is the Mac app, while AdGuard for iOS covers iPhone, iPad, and Vision. The full standalone AdGuard for Mac is a separate paid system-wide blocker, so I am leaving it out here.

Mini uses six content blockers (General, Privacy, Social, Security, Other, Custom) for a ceiling of 900,000 rules. Filter categories, custom lists, user rules, element blocking, and issue reporting are free. Pro unlocks real-time filter updates, AdGuard Extra for harder anti-adblock cases, and extra advanced filtering features. Starting in v3.0, Mini moved its interface to WKWebView to cut memory use and added an experimental system-wide protection option for macOS 26 and later (with an AdGuard license) built on Apple's URL Filters API with Private Information Retrieval.

AdGuard for iOS uses the same six content blockers plus a Web Extension for per-site toggles and element blocking. Premium adds advanced rules and scriptlets. It also offers DNS protection to catch ad and tracker domains in other apps, though DNS only sees hostnames and cannot hide elements on a page. AdGuard and AdGuard Pro on the iOS App Store unlock the same features now, so you only need one.

AdGuard maintains the deepest filter ecosystem in this group, and many Safari blockers still borrow from its rule syntax. What gets in the way is the two-app split and paying to unlock the strongest pieces.

Sources: [AdGuard Mini](https://adguard.com/en/adguard-mini-mac/overview.html), [Mini on GitHub](https://github.com/AdguardTeam/AdGuardMiniForMac), [rule limit](https://adguard.com/kb/adguard-mini-for-mac/solving-problems/rule-limit/), [AdGuard for iOS](https://adguard.com/en/adguard-ios/overview.html), [iOS on GitHub](https://github.com/AdguardTeam/AdguardForiOS), [Safari protection](https://adguard.com/kb/adguard-for-ios/features/safari-protection/), [Web Extension](https://adguard.com/kb/adguard-for-ios/web-extension/), [AdGuard vs AdGuard Pro](https://adguard.com/kb/adguard-for-ios/adguard-and-adguard-pro/)

## Feature by feature

### Blocking

| Capability | wBlock 4.0 (beta) | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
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

| Capability | wBlock 4.0 (beta) | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Modes | Standard + Show All Lists | Basic / Optimal / Complete | Single mode | Single mode |
| Custom lists | URL, paste, or file | Yes, within MV3 limits | No | Yes |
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

| Detail | wBlock 4.0 (beta) | uBlock Origin Lite | Wipr 2 | AdGuard Mini / iOS |
|---|---|---|---|---|
| Written in | Swift, Rust, JavaScript | JavaScript | Swift | Swift, WKWebView UI (Mini) / Swift (iOS) |
| GitHub stars | 3,308 | 4,118 | n/a | 1,195 / 1,733 |
| Privacy label | Data Not Collected | Data Not Collected | Data Not Collected | Data Not Collected |
| Idle RAM | ~40 MB | ~120 MB | ~50 MB | ~100 MB (Mini v2; v3 moved to WKWebView) |

Star counts are from December 3, 2026. Idle RAM was measured roughly on a 2023 M2 Pro MacBook Pro with a few tabs open and one blocker active (AdGuard Mini moved from Electron to WKWebView in v3.0 and has not been re-benchmarked yet). Lists, tabs, and sites move memory use a lot, so treat those numbers as a ballpark.

## How wBlock works around static rules

Static rules cannot do everything on Safari. Every serious Safari blocker splits the job between native content blockers (compiled rule lists enforced inside WebKit without waking the app) and a Safari Web Extension. Classic uBO looks at each request and decides on the spot, which Safari's content blocker API does not allow, so wBlock combines exception rules, Safari's Declarative Net Request engine, fingerprinted rebuilds, and page scripts.

When you turn content filtering off for a site, wBlock appends one rule to the content blockers alongside a high-priority DNR `allow` rule for that domain:

```json
{
  "action": { "type": "ignore-previous-rules" },
  "trigger": { "url-filter": ".*", "if-domain": ["*site.com"] }
}
```

Safari then ignores every blocking rule before it on that domain. That is coarser than uBO's dynamic matrix, though it gives you a real off switch with nothing running in the background. Cosmetic filtering, userscripts, Element Zapper, and autoplay each keep their own per-site switches in the extension, so turning content filtering off leaves the rest alone unless you flip the master switch.

The Rust engine packs lists dynamically across `wBlock 1` through `wBlock 5`, sharding oversized lists when needed, and hashes each target's output with a 64-bit fingerprint. When you toggle a list or edit a site, only the blockers whose output actually changed get recompiled and reloaded by Safari. An `@@` exception stays in the same blocker as the rule it cancels, even if the two lists would otherwise land in different slots. Safari still has to reload the affected rule sets before a change takes effect, and there is no way around that.

Site-scoped cosmetic hides compile straight into Safari's native `css-display-none` rules whenever exceptions allow. Network rules the content blocker API cannot express (`$removeparam` tracking cleanup, `$uritransform` rewrites, `$redirect` stand-in resources, user Regex Redirects, and `Sec-GPC` headers) compile into Safari's Declarative Net Request engine inside `wBlock Scripts`, with a lightweight page fallback only for value-dependent regexes or older Safari top-frame cases. Everything genuinely dynamic (procedural cosmetics, warm-replayed scriptlets, userscripts, userstyles, the Element Zapper, and autoplay control) stays in `wBlock Scripts`.

## Notes

Safari caps each content blocker at 150,000 compiled rules. wBlock uses five content blockers (plus up to 30,000 dynamic DNR rules), AdGuard uses six, and Wipr uses four without publishing a total. uBOL's limits come from how the browser enforces MV3 declarative rulesets rather than content blocker slots.

The paid standalone AdGuard for Mac does run userscripts. AdGuard Mini and AdGuard for iOS do not.

GitHub's language bars count bundled filter data and test harnesses. The "Written in" row describes the apps as shipped, not raw repository percentages.

I left out ad-block tester scores on purpose. Those sites mostly measure which lists you have turned on, and one list update can move the score.

## Sources

- [Apple: Creating a content blocker](https://developer.apple.com/documentation/safariservices/creating-a-content-blocker)
- [uBOL README](https://github.com/uBlockOrigin/uBOL-home/blob/main/README.md) and [FAQ](https://github.com/uBlockOrigin/uBOL-home/wiki/Frequently-asked-questions-(FAQ))
- [Wipr Help](https://kaylees.site/wipr-help.html)
- [AdGuard Mini](https://adguard.com/en/adguard-mini-mac/overview.html), [rule limit](https://adguard.com/kb/adguard-mini-for-mac/solving-problems/rule-limit/), [AdGuard for iOS](https://adguard.com/en/adguard-ios/overview.html), [Safari protection](https://adguard.com/kb/adguard-for-ios/features/safari-protection/), [Web Extension](https://adguard.com/kb/adguard-for-ios/web-extension/)
- GitHub API for [wBlock](https://api.github.com/repos/0xCUB3/wBlock), [uBOL](https://api.github.com/repos/uBlockOrigin/uBOL-home), [AdGuard Mini](https://api.github.com/repos/AdguardTeam/AdGuardMiniForMac), and [AdGuard for iOS](https://api.github.com/repos/AdguardTeam/AdguardForiOS)
