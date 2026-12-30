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

In Standard mode, you are presented with simple switches to enable/disable various types of annoyances such as cookie notices, various types of pop-ups and app banners. If you would like more granular control, you can enable the option to 'Show All Lists' in the Settings -> General section of the app. Both modes (Standard and 'Show All Lists') use the same blocking engine 'under the hood'.

wBlock is capable of loading up to 750,000 rules for use with Safari's content blocking API (spread across up to 5 content blockers) as well as up to 30,000 rules for use with Declarative Net Request. It uses a custom filter engine written in Rust called wblock-engine which is based on the defaults used by uBlock Origin but is fully compatible with ad blocking filter list formats used by AdGuard and ABP.

<details>
<summary>More about blocking</summary>
<br>

You begin in Standard mode with an Express Setup, an overview of what you are protected against, the ability to switch categories of protection on and off, and the ability to select which kinds of annoyances you want to block (such as cookie notices, popups, mobile banners, social widgets, and various lists of AI related sites). If you turn on 'Show All Lists' in the Settings at any time, you will have full control of your list of lists, with the ability to reorder them with drag and drop, add your own custom lists either by URL, by pasting in the contents of a list, or by importing from a file, and with one click subscribe to lists with abp:, ubo:, and AdGuard subscribe links.

Your ruleset is spread dynamically across up to 5 content blockers (called wBlock 1 through wBlock 5) each of which can contain up to 150,000 rules. If a particular list is too large to fit in a single content blocker slot, it will be split across multiple slots. Compiled rules from these content blockers are then applied by Safari, outside of the wBlock app.

You can have your lists updated on a schedule ranging from hourly to weekly, and when available uBO diff patches will be used to update your lists. There are separate switches to have your filters and userscripts auto-updated, and you can also have each individual item in your list of lists auto-update or not. On the Mac there is also a launch agent that will check for updates even when the app is not running.

In Safari, some of the functionality of these content blockers is handled by Safari's Declarative Net Request, including the $removeparam for cleaning up some tracking parameters, $uritransform for some URL rewrites, $redirect as a stand-in for some more advanced features, the opt-in for the Global Privacy Control (Sec-GPC) header, and user defined Regex Redirects (with exclusion patterns). Regex Redirects includes a Search Engine builder, with some built in such as Google Web Search with udm=14, Google Forums with udm=18, Google with verbatim results (tbs=li:1), Google with AI Mode (udm=50), Old Reddit, and the desktop version of Wikipedia.

The Applied Rules sheet also details how many rules from each of the lists above are used in each of the 5 content blockers as well as in DNR, including how many are compiled into rules, which are unsupported or duplicates, and what has changed since the last update of the lists.

</details>

### Userscripts

wBlock also has a Greasemonkey compatible userscript engine and support for UserCSS themes, with a catalog of userscripts and themes including Tube Cleaner, DeArrow, Dark Reader and more.

<details>
<summary>More about userscripts</summary>
<br>

There is also a scripts extension for various kinds of scriptlets and cosmetic filtering (userscripts, userstyles, element hiding etc.). The userscript engine is greasemonkey-compatible and supports the various GM_* and GM.* APIs as well as the .tld magic for matching TLDs via the Public Suffix List. Note that GM_xmlhttpRequest is restricted to hosts which are declared in the @connect metadata of a userscript.

wBlock also has support for UserCSS (themes with the file extension .user.css) with support for some of the features of Less and Stylus. This is documented in [docs/USERSTYLES.md](docs/USERSTYLES.md).

Some of the userscripts which come in the catalog of userscripts which are built into wBlock are Tube Cleaner, Player Cleaner, DeArrow, Dark Reader (including the OLED variant of this), Bypass Paywalls Clean, Disable AMP, Cross-Site Redirect Protection (works on Safari >= 26.2), AdGuard Extra, AdGuard Popup Blocker, and TwitchAdSolutions. All of these userscripts are off by default except for the userscript called tinyShield, which is a userscript which deals with some of the more common anti-adblock checks.

</details>

### Native video

Tube Cleaner and Player Cleaner give you web videos with Safari's native controls, including Picture-in-Picture, the ability to play in the background, and SponsorBlock.

<details>
<summary>More about native video</summary>
<br>

Tube Cleaner and Player Cleaner are userscripts which enable Safari's native video controls for video elements that already exist on the page before it loads, thus enabling features such as Picture-in-Picture, the ability to play in the background with audio, fullscreen playback, and the Now Playing media controls. Tube Cleaner also integrates features such as chapters and captions into the native menus provided by Safari, and can also be configured to skip sponsor segments using SponsorBlock with configurable settings for each category of sponsor. The DeArrow userscript is also available separately to provide alternative titles and thumbnails.

Player Cleaner has support for many popular video players such as video.js, JW Player, Plyr, Flowplayer, MediaElement, Clappr, and Media Chrome, as well as players in shadow-roots such as that used by Archive.org. It will also remember your playback speed, volume, whether or not you have captions enabled, and even your position in the video on a per-site basis.

These userscripts are updated from the wBlock-userscripts repository (https://github.com/0xCUB3/wBlock-userscripts) and are updated independently of releases of the app, while ad blocking is kept up to date with the various filter lists.

</details>

### Per-site controls and sync

The Safari popup allows you to toggle filtering, userscripts, and autoplay on or off per site. The Element Zapper lets you zap (hide) anything else on the page that you don't like.

Your filter lists, userscripts and other settings will be kept in sync across your devices via iCloud.

<details>
<summary>More about per-site controls and sync</summary>
<br>

The Safari toolbar popup has at-a-glance information such as a hostname status dot, as well as switches for whether the site is protected by your master site protection, whether content is filtered, whether you have per-site cosmetic filtering enabled, per-list toggles for what is filtered, userscripts, Block Autoplay, and the Element Zapper. The Element Zapper picker has the ability to type in a custom selector as well as undo and redo right in the picker. All of your per-site exceptions and things you zap with the Zapper live in one place in Settings, a searchable ledger of your Site Overrides, with the ability to undo and redo. On the iPhone and iPad, the Element Zapper is also in the share sheet, so you can zap things on pages in the built in browser of other apps and have those rules propagate to other apps the next time you Apply in wBlock.

wBlock is available on all of Apple's platforms: macOS, iOS, iPadOS, and visionOS. With iCloud sync, your filter lists, custom filters, userscripts, site overrides (including Regex Redirects), and other settings will stay in sync across your devices. You can also export a backup of your data to have a local copy.

</details>

### Private by design

wBlock does not collect any data. In Safari, content blocker rules are compiled and applied outside of the app, so memory usage when idle is around 40 MB.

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

The App Store version (https://apps.apple.com/us/app/wblock-ad-blocker-for-safari/id6746388723) is the recommended way to install wBlock as it will automatically update and is signed and reviewed by Apple. On iPhone, iPad and Apple Vision Pro this is the only way to install wBlock. On Mac you can also download the DMG from the latest release of this GitHub (https://github.com/0xCUB3/wBlock/releases/latest) or install it with Homebrew.

```sh
brew install --cask wblock
```

wBlock is available in Homebrew from the [homebrew/cask](https://github.com/Homebrew/homebrew-cask/blob/main/Casks/w/wblock.rb) tap (so no additional tap is necessary to install). If you used the old tap, please see the instructions in [docs/HOMEBREW.md](docs/HOMEBREW.md#move-from-the-old-tap) for how to migrate.

The first time you launch wBlock it will walk you through the process of enabling its various extensions in Safari.

## How it works

wBlock downloads filter lists and compiles them using a filter list compilation engine written in Rust (wblock-engine) which is based on the filter list syntax used by uBlock Origin but is also compatible with the filter list syntaxes used by AdGuard and ABP. The compiled filter list is spread across up to 5 content blockers (wBlock 1 through wBlock 5) and if a particular content blocker list is too large to fit in a single content blocker then it will be spread across multiple content blockers. These content blockers are compiled and applied by Safari and are independent of the wBlock app. Cosmetic hiding rules which are scoped to specific sites are compiled directly into Safari's native content blocking rules whenever it is permissible to do so.

The wBlock Scripts Safari extension is used to provide support for Safari's Declarative Net Request rules (up to 30000 rules can be applied dynamically), as well as for features such as scriptlets, some types of cosmetic hiding which require procedural logic to be applied, userscripts, UserCSS and the Element Zapper.

The downloaded filter list data is stored using Protocol Buffers and is compressed using LZ4 compression. Each time that the filter lists are compiled a fingerprint is computed for the compiled content of each of the content blockers for the current target (a 64 bit value). This is used to determine which of the content blockers need to be (re)compiled the next time that the filter lists are compiled. In order for changes to take effect Safari will need to reload the updated content blocker rule sets.

You can find the specific rule which needs to be used in order to disable filtering for a particular site in the file [Adblock_Comparison.md](Adblock_Comparison.md#how-wblock-works-around-static-rules).

## FAQ

<details>
<summary>Should wBlock be used alongside another ad blocker?</summary>
<br>

No. You should only have one general purpose content blocker enabled at a time, as it is possible for multiple content blockers to attempt to make conflicting changes to the same page or to the same request. For example, in the documentation of [webRequest](https://developer.Mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/webRequest/onHeadersReceived) provided by mozilla, it is noted that if multiple extensions attempt to make conflicting changes to a response, it is possible that only the changes made by one of the extensions will 'win' and be applied. The documentation for [uBlock Origin](https://github.com/gorhill/ublock#all-programs) also states that you should not have another content blocker enabled along with it, and the documentation for [AdGuard](https://adguard.com/en/adguard-browser-extension/opera/overview.html) also states that having multiple ad blockers enabled can result in slower page loading as well as broken sites and problems with video playback.

If you are going to file an issue with wBlock, please be sure to have any other ad blockers you have installed disabled so that it will be possible to determine whether wBlock is the cause of a failure to block something or of a compatibility problem with a site.

<img width="1560" height="176" alt="Skill Issue" src="https://github.com/user-attachments/assets/b9c519bf-bbc7-40c0-bc4c-6a6d1fccb488" />

</details>

<details>
<summary>Should additional filter lists be enabled?</summary>
<br>

The recommended default lists already block the majority of ads and trackers. Enabling additional general purpose lists will often be redundant, will use up some of Safari's limit on the number of rules that can be enabled, and may increase the likelihood of site breakage.

Annoyance lists will block things like cookie banners, various types of popups, and social widgets. Regional lists will provide additional coverage for non-English language sites.

</details>

<details>
<summary>Where did the option to add custom userscripts or filter lists go?</summary>
<br>

In the Settings, you can enable the option 'Show All Lists'. If you chose the more simple default setup of wBlock, some of the filter lists are hidden as well as the ability to have your own userscripts/filter list, in order to have a cleaner interface. Enabling this option will bring these back.

</details>

<details>
<summary>How do filter list subscribe links work?</summary>
<br>

wBlock supports one-click filter list subscribe links in the same format as those used by Adblock Plus, uBlock Origin, and AdGuard. If you click on one of these subscribe links in Safari, a sheet will be presented with the URL of the filter list and optionally its title already filled in. If you click on an abp:, ubo:, or wblockapp: subscribe link outside of Safari on either macOS or iOS, wBlock will be opened; userscript URLs will be ignored. You can also paste any of these subscribe links into the Add Filter List URL field in wBlock. This will pass the URL of an http or https filter list which is URL encoded in the location parameter of the URL and optionally a title for the filter list.

If you are hosting a filter list on a site such as GitHub which strips custom URL schemes from Markdown, you can use the following form of the https://subscribe.adblockplus.org/ link so that when the link is clicked in Safari it will still work:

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

HaGeZi's blocklists are generally very good lists but they are primarily for use in DNS blocking and therefore in Safari they would take up valuable space that could be better used by more browser-centric lists. HaGeZi also recommends using content filter lists in your mobile ad blocker and DNS lists at the DNS level, and wBlock has these delineated in this way.

wBlock is no longer offering the HaGeZi Multi Pro Mini list and if you have this list enabled on your devices it will be removed the next time you update wBlock. For the full explanation and for some sources you can read [docs/HAGEZI.md](docs/HAGEZI.md).

</details>

<details>
<summary>Does wBlock slow down Safari?</summary>
<br>

No, wBlock doesn't noticeably slow down Safari when you are just normally browsing the web as Safari applies the compiled content blocking rules outside of the wBlock app and hence you don't have to wait for the wBlock app to load a page. It uses about 40 MB of memory when idle.

</details>

<details>
<summary>How can Twitch ads be blocked?</summary>
<br>

You will need to enable either TwitchAdSolutions (vaft) or AdGuard Extra in the Userscripts tab and then reload Twitch. TwitchAdSolutions is the one specifically for this purpose and you should only have one of these enabled at a time.

Note that Twitch changes how they deliver ads often so it is possible that this will break from time to time until the userscript is updated.

</details>

<details>
<summary>Why are cookie-banner filters or scriptlets not working in Private Browsing?</summary>
<br>

In Safari you have to give permission for your extensions to run in Private Browsing. In addition, many of the filters that are used to block cookie banners use scriptlets that are provided by the wBlock Scripts extension. So in Safari -> Settings -> Extensions you will have to enable Allow in Private Browsing for wBlock Scripts as well as for all 5 of the content blockers and then you will have to reload the private browsing window.

It is also possible that you have a consent cookie saved which is why you don't see the banner in a normal window. If you want to compare the behavior in normal vs. private browsing you should clear the cookies for the site in question.

</details>

<details>
<summary>How are userscript network requests handled?</summary>
<br>

GM_xmlhttpRequest requires either @grant GM_xmlhttpRequest or @grant GM.xmlHttpRequest. Additionally, all requests made with this API are restricted to those hosts which are declared in the @connect metadata of the userscript. A bare host permits both that host and all of its subdomains to be contacted. The special values 'localhost', 'self' and '*' are also supported. If no hosts are specified via @connect then only the current host of the page may be contacted. Note that at this time there is no way to prompt the user for permission on a per-domain basis.

Only the HTTP and HTTPS are supported. The destination of any redirects will be checked before the request is allowed to follow the redirect. If for some reason Safari does not expose the destination of a redirect to the extension then the request will fail rather than allow the request to proceed without these host checks.

Note that requests made with this API will never include any cookies or other credentials which are stored by the browser. In addition, any requests which are marked as being 'anonymous' will also not include any cookies which are supplied by the userscript itself.

</details>

<details>
<summary>Where are Tube Cleaner and Player Cleaner located?</summary>
<br>

Both of these are at the top of the General section of the Userscripts tab and are disabled by default. Once you enable one of these, you can then configure which of the features (e.g. chapters, captions, or SponsorBlock) you would like to use. If you find that Player Cleaner breaks something on a particular site, you can disable it for that site in the Safari toolbar popup.

</details>

<details>
<summary>How often do filters update, and must wBlock remain open?</summary>
<br>

You can have wBlock check for updates as frequently as hourly, or as infrequently as weekly. You can also check for updates manually. It is not necessary to keep wBlock open for it to update. On macOS, a launch agent will periodically check for updates even when the app is closed (this can be disabled in the Settings). On iOS/iPadOS, the OS will schedule these updates in the background. If you have Background App Refresh disabled or if you force quit wBlock from the app switcher, updates may occur less frequently or may be delayed until the next time you open the app.

</details>

## Support

<div align="center">

wBlock is free and open source. If you find this program useful, please consider helping to support its continued development on Open Collective.

<br>

<a href="https://opencollective.com/skula/projects/wblock">
  <img src="https://opencollective.com/about-this-hack/donate/button@2x.png?color=blue" alt="Donate on Open Collective" width="220" />
</a>

<br>
<br>

[Website](https://skula.me/project/wblock/) · [Report a bug or request a feature](https://github.com/0xCUB3/wBlock/issues) · [Join the Discord](https://discord.gg/Y3yTFPpbXr) · [Contributing](CONTRIBUTING.md) · [Privacy policy](PRIVACY_POLICY.md)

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
