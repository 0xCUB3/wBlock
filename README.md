<div align="center">

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/readme/header-still.svg" />
  <img src="docs/media/readme/header.svg" alt="wBlock is active ad cancellation for Safari." width="900" />
</picture>

<br>
<br>

<a href="https://apps.apple.com/us/app/wblock/id6746388723?itscg=30200&itsct=apps_box_badge&mttnsubad=6746388723">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://toolbox.marketingtools.apple.com/api/v2/badges/download-on-the-app-store/white/en-us?releaseDate=1760313600" width="220" />
    <source media="(prefers-color-scheme: light)" srcset="https://toolbox.marketingtools.apple.com/api/v2/badges/download-on-the-app-store/black/en-us?releaseDate=1760313600" width="220" />
    <img src="https://toolbox.marketingtools.apple.com/api/v2/badges/download-on-the-app-store/black/en-us?releaseDate=1760313600" alt="Download on the App Store" width="220" />
  </picture>
</a>

<br>
<br>

[![Version](https://img.shields.io/github/v/release/0xCUB3/wBlock?style=flat&label=version&color=gray)](https://github.com/0xCUB3/wBlock/releases/latest)
![Platforms](https://img.shields.io/badge/macOS_12.3+_|_iOS_15.4+_|_visionOS_2.0+-gray?style=flat&logo=apple&logoColor=white)
![License](https://img.shields.io/badge/GPL--3.0-gray?style=flat&label=license)
[![Discord](https://img.shields.io/badge/Discord-5865F2?style=flat&logo=discord&logoColor=white)](https://discord.gg/Y3yTFPpbXr)
[![Featured on FMHY](https://img.shields.io/badge/featured_on-FMHY-3E1E56?style=flat&logo=data:image/svg%2bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI+PHBhdGggZmlsbD0id2hpdGUiIGQ9Ik01IDIuNSAyMSAxMiA1IDIxLjV6Ii8+PC9zdmc+)](https://fmhy.net/beginners-guide#browsers)
[![Listed on Awesome Privacy](https://img.shields.io/badge/listed_on-Awesome_Privacy-e03e7a?style=flat&logo=data:image/svg%2bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI+PHBhdGggZmlsbD0id2hpdGUiIGQ9Ik0xMiAyTDQgNXY2LjA5YzAgNS4wNSAzLjQxIDkuNzYgOCAxMC45MSA0LjU5LTEuMTUgOC01Ljg2IDgtMTAuOTFWNWwtOC0zeiIvPjwvc3ZnPg==)](https://awesome-privacy.xyz/networking/ad-blockers/wblock)
[![Mentioned in Open-Source iOS Apps](https://awesome.re/mentioned-badge.svg)](https://github.com/dkhamsing/open-source-ios-apps)

<br>

<img src="docs/media/readme/standard.webp" alt="wBlock in Standard mode on a Mac" width="760" />

<br>
<br>

[Website](https://skula.me/project/wblock/) · [Features](#features) · [Screenshots](#screenshots) · [Install](#install) · [How it works](#how-it-works) · [FAQ](#faq) · [Support](#support)

</div>

## Features

### Blocking

**Standard** gives you a few switches for cookie notices, pop-ups, and app banners. For **advanced controls**, turn on **Show All Lists** in Settings → General. Both layouts use the same blocking engine.

Up to 750,000 Safari content-blocking rules across five content blockers plus 30,000 Declarative Net Request rules, powered by a custom Rust filter engine (`wblock-engine`) built around uBlock Origin defaults with full AdGuard and ABP compatibility.

<details>
<summary>More about blocking</summary>
<br>

- Start in Standard mode with Express Setup, a clean protection overview, category toggles, and an annoyances picker for cookie notices, pop-ups, mobile banners, social widgets, and AI lists. Turn on Show All Lists in Settings anytime for full list management, drag-and-drop ordering, custom lists by URL, pasted text, file import, or one-click `abp:`/`ubo:`/AdGuard subscribe links.
- Rules pack dynamically across five content blockers (`wBlock 1` through `wBlock 5`, up to 150,000 rules each), automatically splitting oversized lists across slots. Safari applies compiled rules outside the app process.
- Scheduled updates from hourly to weekly using uBO diff patches when available, with separate filter and userscript auto-update toggles plus per-item opt-in. On macOS, a launch agent checks for updates while the app is closed.
- Safari Declarative Net Request handles `$removeparam` tracking cleanup, `$uritransform` rewrites, `$redirect` stand-ins, opt-in Global Privacy Control (`Sec-GPC`), and user Regex Redirects with exclusion patterns, a Search Engine builder, and built-in presets (Google Web Search `udm=14`, Forums `udm=18`, Verbatim `tbs=li:1`, AI Mode `udm=50`, Old Reddit, and desktop Wikipedia).
- The Applied Rules sheet breaks down usage by engine (content blockers and DNR) and shows compiled rules, unsupported entries, duplicates, and changes from the latest update.

</details>

### Userscripts

A Greasemonkey-compatible engine, UserCSS themes, and a built-in catalog with Tube Cleaner, DeArrow, Dark Reader, and more.

<details>
<summary>More about userscripts</summary>
<br>

- A separate scripts extension supports scriptlets, cosmetic filtering, userscripts, userstyles, and element hiding.
- A Greasemonkey-compatible engine supporting `GM_*` and `GM.*` APIs and `.tld` magic TLD matching via the Public Suffix List. `GM_xmlhttpRequest` is restricted to hosts declared in a script's `@connect` metadata.
- UserCSS themes (`.user.css`) with Less and Stylus support. See [docs/USERSTYLES.md](docs/USERSTYLES.md).
- A built-in catalog with Tube Cleaner, Player Cleaner, DeArrow, Dark Reader (including OLED mode), Bypass Paywalls Clean, Disable AMP, Cross-Site Redirect Protection (Safari 26.2+), AdGuard Extra, AdGuard Popup Blocker, and TwitchAdSolutions. Catalog scripts are off by default except tinyShield, which handles anti-adblock checks.

</details>

### Native video

Tube Cleaner and Player Cleaner give videos Safari's own controls, with Picture-in-Picture, background audio, and SponsorBlock.

<details>
<summary>More about native video</summary>
<br>

Tube Cleaner and Player Cleaner turn on Safari's native controls for existing video elements before the page renders, including Picture-in-Picture, background audio, fullscreen playback, and Now Playing.

Tube Cleaner puts chapters and captions into Safari's native menus and skips sponsors with SponsorBlock, with settings per category. DeArrow is available separately for alternative titles and thumbnails.

Player Cleaner supports video.js, JW Player, Plyr, Flowplayer, MediaElement, Clappr, Media Chrome, and shadow-root players such as Archive.org's. It saves playback speed, volume, captions, and position per site.

Both scripts update from [wBlock-userscripts](https://github.com/0xCUB3/wBlock-userscripts) independently of app releases. Ad blocking stays with the filter lists.

</details>

### Per-site controls and sync

The Safari popup turns filtering, userscripts, and autoplay on or off for each site, and the Element Zapper hides anything else. Lists, scripts, and settings sync through iCloud.

<details>
<summary>More about per-site controls and sync</summary>
<br>

The Safari toolbar popup has a hostname status dot and switches for master site protection, content filtering, per-site cosmetic filtering, per-list toggles, userscripts, Block Autoplay, and the Element Zapper (with custom selector input and undo/redo right in the picker). Every per-site exception and Zapper rule lives in one searchable Site Overrides ledger in Settings with undo and redo. On iPhone and iPad, Element Zapper is also in the share sheet, so pages from other apps' built-in browsers can be zapped too. Those rules reach other apps after the next Apply in wBlock.

wBlock runs on macOS, iOS, iPadOS, and visionOS. iCloud sync covers filter lists, custom filters, userscripts, site overrides, Regex Redirects, and settings. Local backup export is also available.

</details>

### Private by design

wBlock has no analytics or ad SDKs, and Safari applies the rules locally outside the app (idle memory is about 40 MB). See the [Privacy Statement](PRIVACY_POLICY.md) for details on filter updates, optional scripts, iCloud sync, and TestFlight.

> [!TIP]
> The [comparison guide](Adblock_Comparison.md) ([web version](https://skula.me/blog/safari-ad-blocker-comparison/)) covers wBlock, uBlock Origin Lite, Wipr, and AdGuard.

## Screenshots

<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="docs/media/readme/advanced-dark.webp" /><img src="docs/media/readme/advanced-light.webp" alt="Show All Lists on a Mac, with each filter list and its rule count" width="760" /></picture>
</p>
<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="docs/media/readme/toolbar-dark.webp" /><img src="docs/media/readme/toolbar-light.webp" alt="The Safari toolbar menu, with per-site switches and Element Zapper" width="360" /></picture>
  &nbsp;
  <picture><source media="(prefers-color-scheme: dark)" srcset="docs/media/readme/iphone-dark.webp" /><img src="docs/media/readme/iphone-light.webp" alt="Filter lists on iPhone" width="235" /></picture>
</p>

[iPhone: Standard](AppStoreScreenshots/4.0.2/iphone/02-standard.png) · [iPhone: Advanced](AppStoreScreenshots/4.0.2/iphone/03-advanced.png) · [iPad filters](docs/media/img/filters_ipados_light.png) · [Mac settings](docs/media/img/settings_macos_light.png)

## Install

macOS 12.3+ · iOS and iPadOS 15.4+ · visionOS 2.0+ · [GPL-3.0](LICENSE)

The [App Store](https://apps.apple.com/us/app/wblock-ad-blocker-for-safari/id6746388723) version is the recommended way to install wBlock. It updates automatically and is signed and reviewed by Apple. On iPhone, iPad, and Apple Vision Pro, the App Store is the only way to get it.

On the Mac, you can also download the DMG from the [latest release](https://github.com/0xCUB3/wBlock/releases/latest) or use Homebrew:

```sh
brew install --cask wblock
```

Homebrew installs from [homebrew/cask](https://github.com/Homebrew/homebrew-cask/blob/main/Casks/w/wblock.rb); no extra tap is needed. If you used the old tap, follow the [migration instructions](docs/HOMEBREW.md#move-from-the-old-tap).

On first launch, wBlock walks you through turning on its extensions in Safari.

## How it works

The app downloads filter lists and converts them with a custom Rust engine (`wblock-engine`) built around uBlock Origin filter syntax while staying compatible with AdGuard and ABP rules. Compiled rules pack dynamically across five content blockers (`wBlock 1` through `wBlock 5`), with oversized lists split automatically across slots. Safari compiles and applies them independently of the app. Site-scoped cosmetic hides compile straight into native Safari rules when exceptions allow, and `wBlock Scripts` handles Safari Declarative Net Request rules (up to 30,000 dynamic rules), scriptlets, procedural cosmetics, userscripts, UserCSS, and the Element Zapper.

Filter data is stored in Protocol Buffers with LZ4 compression, and 64-bit target fingerprints rebuild only the content blockers whose output changed. Safari must reload the updated rule sets before changes take effect.

The [comparison guide](Adblock_Comparison.md#how-wblock-works-around-static-rules) includes the rule used to turn off filtering for a specific site.

## FAQ

<details>
<summary>Should wBlock be used alongside another ad blocker?</summary>
<br>

No. Use one general-purpose content blocker at a time.

Multiple blockers can make conflicting changes to the same page or request. Mozilla's [webRequest documentation](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/webRequest/onHeadersReceived) describes how conflicting response modifications may allow only one extension's change to succeed. The [uBlock Origin documentation](https://github.com/gorhill/ublock#all-programs) advises against using another content blocker alongside it. [AdGuard's guidance](https://adguard.com/en/adguard-browser-extension/opera/overview.html) identifies slower loading, broken sites, and video-playback problems as possible consequences.

Disable other ad blockers before reporting a wBlock issue. This allows the cause of a blocking failure or site compatibility problem to be isolated.

<img width="1560" height="176" alt="Skill Issue" src="https://github.com/user-attachments/assets/b9c519bf-bbc7-40c0-bc4c-6a6d1fccb488" />

</details>

<details>
<summary>Should additional filter lists be enabled?</summary>
<br>

The recommended defaults cover most ads and trackers. Additional general-purpose lists often duplicate existing rules, consume Safari's rule capacity, and increase the risk of site compatibility problems. Annoyance lists provide coverage for cookie banners, popups, and social widgets. Regional lists provide additional coverage for non-English sites.

</details>

<details>
<summary>Where did the option to add custom userscripts or filter lists go?</summary>
<br>

Open **Settings** and turn on **Show All Lists**. If you chose the simplified default setup, wBlock hides individual filter lists and custom userscript/filter-list controls to keep the interface cleaner. Turning **Show All Lists** on brings them back.

</details>

<details>
<summary>How do filter list subscribe links work?</summary>
<br>

wBlock has one-click filter list support for Adblock Plus, uBlock Origin, and AdGuard subscribe links. Links clicked in Safari bring up a sheet with the filter list URL and optional title filled out. Outside Safari on macOS and iOS, clicking `abp:`, `ubo:`, or `wblockapp:` subscribe links opens wBlock directly, though userscript URLs are ignored.

You can also paste any subscribe link into the Add Filter List URL field. Pass a URL-encoded `http` or `https` list URL in `location`, and include a `title` if you wish. Use the `https://subscribe.adblockplus.org/` format on sites like GitHub that strip custom URL schemes from Markdown so clicks still work in Safari.

```text
# Custom schemes (abp:, ubo:, wblockapp://; adguard: also works in Safari)
abp:subscribe?location=https%3A%2F%2Fexample.com%2Ffilters.txt&title=My%20Filter%20List

# Markdown-safe link for GitHub and similar sites (intercepted in Safari)
https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Ffilters.txt&title=My%20Filter%20List
```

</details>

<details>
<summary>Why doesn't wBlock offer HaGeZi's blocklists?</summary>
<br>

HaGeZi's lists are good lists made mainly for DNS blocking. In Safari they use rule space that browser-focused lists can put to better use. HaGeZi recommends content filter lists for mobile ad blockers and DNS lists at the DNS level, and wBlock follows the same split. wBlock no longer offers HaGeZi Multi Pro Mini, and updating removes it from devices that had it on.

The full explanation, with sources, is in [docs/HAGEZI.md](docs/HAGEZI.md).

</details>

<details>
<summary>Does wBlock slow down Safari?</summary>
<br>

Not in normal use. Safari applies compiled rules outside the wBlock app process, so page loading does not wait for the app. Idle memory usage is approximately 40 MB.

</details>

<details>
<summary>How can Twitch ads be blocked?</summary>
<br>

Enable TwitchAdSolutions (vaft) or AdGuard Extra in the Userscripts tab, then reload Twitch. TwitchAdSolutions is the dedicated option. Use only one of these scripts at a time. Twitch frequently changes its ad delivery, so blocking may be temporarily affected until the script is updated.

</details>

<details>
<summary>Why are cookie-banner filters or scriptlets not working in Private Browsing?</summary>
<br>

Safari requires explicit permission for extensions to run in Private Browsing. Most cookie-banner filters rely on scriptlets provided by wBlock Scripts. In Safari → Settings → Extensions, enable Allow in Private Browsing for wBlock Scripts and all five content blockers, then reload the private window.

A stored consent cookie may explain why a banner is absent in a normal window. Clear the site's cookies before comparing normal and private browsing behavior.

</details>

<details>
<summary>How are userscript network requests handled?</summary>
<br>

`GM_xmlhttpRequest` requires `@grant GM_xmlhttpRequest` or `@grant GM.xmlHttpRequest`. Requests are restricted to hosts declared in the script's `@connect` metadata. A bare host permits that host and its subdomains; `localhost`, `self`, and `*` are also supported. Without `@connect`, requests are limited to the current host. Per-domain permission prompts are not currently available.

Only HTTP and HTTPS are supported. Redirect destinations are checked before the request follows them. If Safari does not expose a redirect destination to the extension, the request fails rather than bypassing the host restrictions. Requests do not include browser cookies or saved credentials. Requests marked `anonymous` also exclude cookies supplied by the script.

</details>

<details>
<summary>Where are Tube Cleaner and Player Cleaner located?</summary>
<br>

Both scripts are listed at the top of the General section in the Userscripts tab and are disabled by default. After enabling a script, individual features such as chapters, captions, and SponsorBlock can be configured separately. Player Cleaner can be disabled for a specific site through the Safari toolbar popup if compatibility issues occur.

</details>

<details>
<summary>How often do filters update, and must wBlock remain open?</summary>
<br>

Updates can be scheduled from hourly to weekly or performed manually. The app does not need to remain open. On macOS, a launch agent checks for updates while the app is closed; this behavior can be disabled in Settings.

On iOS and iPadOS, background updates are scheduled by the operating system. Disabling Background App Refresh or force-quitting wBlock from the app switcher may reduce update frequency or delay updates until the app is opened.

</details>

## Support

<div align="center">

wBlock is free and open source. If it's useful to you, you can support development on Open Collective.

<br>

<a href="https://opencollective.com/skula/projects/wblock">
  <img src="https://opencollective.com/about-this-hack/donate/button@2x.png?color=blue" alt="Donate on Open Collective" width="220" />
</a>

<br>
<br>

[Website](https://skula.me/project/wblock/) · [Report a bug or request a feature](https://github.com/0xCUB3/wBlock/issues) · [Join the Discord](https://discord.gg/Y3yTFPpbXr) · [Privacy statement](PRIVACY_POLICY.md)

</div>

## Credits

<div align="center">

<sub>Contributors include [@arjunan0](https://github.com/arjunan0), [@ameshkov](https://github.com/ameshkov), [@shindgew](https://github.com/shindgew), and [@braverug](https://github.com/braverug). Default filter lists and scriptlets draw from [uBlock Origin](https://github.com/gorhill/uBlock), [EasyList](https://easylist.to/), and [AdGuard](https://github.com/AdguardTeam). SponsorBlock and DeArrow data come from [Ajay Ramachandran's](https://sponsor.ajay.app/) projects under CC BY-NC-SA 4.0.</sub>

<br>
<br>

</div>

<div align="center">

<a href="https://www.star-history.com/?repos=0xCUB3%2FwBlock&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=0xCUB3/wBlock&type=date&theme=dark&legend=top-left&sealed_token=FHF3tvPu6mhBn3K4_1fpH1nj2W36bTa6aW6_u-990mCb5zN_PRort245hoHzQEhFBRJo38qUYoOzU1huHG4_mHDsYpO7YxzKOIJEUaQI4NQNRDSdt9aZ_T1PVVSIaXqpdYnrBTTIlKhCEkYdneNsXEnpXhiUB3GW2F-tnsMNC4DPQJUKAmJK90omDnb2" />
   <img alt="Star history" src="https://api.star-history.com/chart?repos=0xCUB3/wBlock&type=date&legend=top-left&sealed_token=FHF3tvPu6mhBn3K4_1fpH1nj2W36bTa6aW6_u-990mCb5zN_PRort245hoHzQEhFBRJo38qUYoOzU1huHG4_mHDsYpO7YxzKOIJEUaQI4NQNRDSdt9aZ_T1PVVSIaXqpdYnrBTTIlKhCEkYdneNsXEnpXhiUB3GW2F-tnsMNC4DPQJUKAmJK90omDnb2" />
 </picture>
</a>

</div>
