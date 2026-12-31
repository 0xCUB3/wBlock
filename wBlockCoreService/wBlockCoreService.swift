//
//  wBlockCoreService.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 5/23/25.
//

internal import WBEngine
import CryptoKit
import Darwin
import Foundation
import SafariServices
import os.log

/// ContentBlockerService provides functionality to convert AdGuard rules to Safari content blocking format
/// and manage content blocker extensions.
public enum ContentBlockerService {

public struct ContentBlockerTargetOutcome: Sendable {
    public let safariRulesCount: Int
    public let truncatedRuleCount: Int
    public let advancedRulesText: String?
    public let reusedCachedBase: Bool
    public let outputChanged: Bool
    /// Per-filter source rule lines admitted by the target's real input path
    /// after site scoping, affinity filtering, cosmetic filtering, and the same
    /// identity deduplication used before conversion. This is not a per-filter
    /// Safari JSON output count; the converter only reports target totals.
    public let admittedSourceRuleCountsByFilterID: [UUID: Int]

    public init(
        safariRulesCount: Int,
        advancedRulesText: String?,
        reusedCachedBase: Bool,
        truncatedRuleCount: Int = 0,
        admittedSourceRuleCountsByFilterID: [UUID: Int] = [:]
    ) {
        self.init(
            safariRulesCount: safariRulesCount,
            truncatedRuleCount: truncatedRuleCount,
            advancedRulesText: advancedRulesText,
            reusedCachedBase: reusedCachedBase,
            outputChanged: true,
            admittedSourceRuleCountsByFilterID: admittedSourceRuleCountsByFilterID
        )
    }

    public init(
        safariRulesCount: Int,
        truncatedRuleCount: Int = 0,
        advancedRulesText: String?,
        reusedCachedBase: Bool,
        outputChanged: Bool,
        admittedSourceRuleCountsByFilterID: [UUID: Int] = [:]
    ) {
        self.safariRulesCount = safariRulesCount
        self.truncatedRuleCount = truncatedRuleCount
        self.advancedRulesText = advancedRulesText
        self.reusedCachedBase = reusedCachedBase
        self.outputChanged = outputChanged
        self.admittedSourceRuleCountsByFilterID = admittedSourceRuleCountsByFilterID
    }
}

public struct ContentBlockerSaveResult: Sendable {
    public let ruleCount: Int
    public let outputChanged: Bool
}

private struct StoredTargetSourceRuleProvenance: Codable, Equatable {
    let schemaVersion: Int
    let inputSignature: String
    let admittedSourceRuleCountsByFilterID: [String: Int]

    init(admittedSourceRuleCountsByFilterID: [UUID: Int], inputSignature: String) {
        self.schemaVersion = 1
        self.inputSignature = inputSignature
        self.admittedSourceRuleCountsByFilterID = Dictionary(
            uniqueKeysWithValues: admittedSourceRuleCountsByFilterID.map { ($0.key.uuidString, $0.value) }
        )
    }

    var decodedCounts: [UUID: Int] {
        Dictionary(
            uniqueKeysWithValues: admittedSourceRuleCountsByFilterID.compactMap { key, value in
                guard let id = UUID(uuidString: key) else { return nil }
                return (id, value)
            }
        )
    }
}

    /// A valid Safari content blocker list that performs no blocking.
    ///
    /// Some Safari versions fail to reload an extension backed by a literal empty
    /// array with WKErrorDomain error 6, so pause/clear paths use this inert rule
    /// instead of `[]`.
    public static let inertContentBlockerRulesJSON = """
    [
      {
        "trigger": { "url-filter": "^https?://wblock-pause-never-match[.]invalid/" },
        "action": { "type": "ignore-previous-rules" }
      }
    ]
    """

    public static let inertContentBlockerRuleCount = 1

    /// Safari's documented per-extension content blocker rule limit.
    public static let safariContentBlockerRuleLimit = 150_000

    /// Blockers at or above this many rules are flagged as approaching the limit.
    public static let approachingRuleLimitThreshold = Int(Double(safariContentBlockerRuleLimit) * 0.8)

    /// AdGuard for iOS uses these loader-memory budgets (SafariConverterLib #56).
    /// macOS Safari has no per-extension JSON byte cap, only the 150,000-rule limit.
    public static let safariContentBlockerJSONSizeLimit: Int = {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            if #unavailable(iOS 17.2) { return 10_000_000 }
        }
        return 19_000_000
        #else
        return 0
        #endif
    }()

    /// Leave exact room for the site exceptions Swift appends after compilation.
    static func nativePlanLimits(disabledSites: [String]) -> (rules: Int, bytes: Int) {
        let reserved = finalizeContentBlockerJSON(baseJSON: Data("[]".utf8), disabledSites: disabledSites,
                                                knownBaseCount: 0, ruleLimit: .max)
        // Zero disables engine limits; an exhausted budget must stay bounded.
        let rules = max(1, safariContentBlockerRuleLimit - reserved.ruleCount)
        guard safariContentBlockerJSONSizeLimit > 0 else {
            return (rules, 0)
        }
        // Joining two nonempty arrays adds one comma in place of their brackets.
        let bytes = reserved.ruleCount == 0 ? 0 : reserved.json.count - 1
        return (rules, max(1, safariContentBlockerJSONSizeLimit - bytes))
    }

    public struct ContentBlockerSizeLimitError: Error, Sendable {
        public let byteCount: Int
        public let limit: Int
    }

    static func validateContentBlockerSize(_ byteCount: Int) throws {
        guard safariContentBlockerJSONSizeLimit > 0 else { return }
        guard byteCount <= safariContentBlockerJSONSizeLimit else {
            throw ContentBlockerSizeLimitError(byteCount: byteCount, limit: safariContentBlockerJSONSizeLimit)
        }
    }

    /// Version marker for built-in compatibility rules that are appended to
    /// every conversion. Bump this when changing `embeddedCompatibilityRules`
    /// so cached base JSON gets invalidated.
    // 8: defuse Urban Dictionary's AdShield fallback without triggering its sentinel redirect.
    // 9: remove the Valnet sites' anti-adblock dialog (#895).
    // 10: restart YouTube videos that the server backs off for blocking ads.
    // 11: collapse Pornhub's mobile top ad slot, whose padding outlives a hidden ad.
    // 12: hide Pornhub's ad boxes, from AdGuard Base and Mobile Ads.
    // 13: restore mobile YouTube request timing and guard initial backoff recovery.
    // 14: keep Spotify FairPlay song segments out of media ad replacements.
    // 15: swap Spotify ad tracks for a silent in-page stand-in.
    // 16: let Spotify ad media play audibly when the in-page stand-in misses.
    // 17: cover youtube-nocookie.com embeds with YouTube player response/request rules.
    // 18: disable $redirect stand-in shims on adblock-tester.com/checkadblock.ru so native blocks score 100/100 instead of 99/100.
    // 19: disable $redirect stand-in shims on adblock.turtlecute.org so native blocks score 100% (130/130) instead of 96% (125/130).
    // 20: block Fox News / Fox Business Admiral rotating scripts and fallback modal (#1197).
    // 21: block Admiral rotating CDN domains (maptensor.com, landsizes.com) globally and extend Admiral scriptlet/modal fallbacks to wwmt.com and ABC affiliate sites (#1238).
    // 22: block CBS Admiral ad-reinsertion bootstrap/CDN (clearyoureyes.com) and disable CBS FreeWheel video ads.
    // 23: hide mobile top ad container on xnxx/xvideos.
    // 24: strip Facebook Watch/Reels ad breaks and sponsored entries and close ghost_owl DOM iframe bypasses (#1264).
    // 25: block sgalinski TYPO3 Cookie Optin (sg_cookie_optin / cookieOptin.js) when AdGuard Cookie Notices is enabled so hiding #SgCookieOptin does not leave pages inert (#1209).
    // 26: block Admiral's rotated truescuba.com CDN, disable uBlock's broad .mp4 media redirect on tubitv.com for Safari native HLS fMP4 playback, and restore Paramount+ Google DAI compatibility rules (#1278).
    // 27: hide Generation-NT's reserved-height GAM ad slots via native Content Blocker CSS so SFSafariViewController leaves no blank gaps (#1281).
    // 28: prevent Heise's Kameleoon anti-flicker stylesheet from holding visibility: hidden across Safari Reader detection when EasyPrivacy blocks kameleoon.eu (#1284).
    // 29: block XVideos / XNXX rotating-domain VAST video ads and PopUnder/interstitial popups (including Private Mode) natively and via scriptlets.
    // 30: block Tubi's ad-break requests, lost when the defaults moved from AdGuard Base to uBlock's lists.
    public static let embeddedCompatibilityRulesVersion = "31"
    /// The engine and Safari level outputs are compiled for; see SafariVersionDetection.
    public static var compilerIdentity: String { SafariVersionDetection.compilerIdentity }
    public static var upgradeSignature: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return "\(version)|\(embeddedCompatibilityRulesVersion)|\(compilerIdentity)"
    }

    public static func automaticRebuildDelay(
        signatureMismatch: Bool, failedCurrentUpgrade: Bool,
        handoverPending: Bool, hasPublishedEngine: Bool
    ) -> UInt64? {
        // An interrupted upgrade resumes at once even if its engine was already
        // published. A known failure waits for an explicit retry or new handover.
        guard !failedCurrentUpgrade || handoverPending else { return nil }
        return signatureMismatch || handoverPending || !hasPublishedEngine ? 0 : 60
    }

    private static let contentBlockerOutputLockTimeout: TimeInterval = 10

    /// Built-in compatibility rules that improve blocking of common dynamic ad script
    /// patterns and dynamic ad containers across filter sets.
    ///
    /// YouTube rules use trusted response replacement for pre-parse string
    /// replacement (faster than json-prune-fetch-response which works post-parse).
    /// Sourced from uAssets, translated to AdGuard syntax. Host lists follow
    /// uAssets where it publishes them; music.youtube.com and youtube-nocookie.com
    /// are also applied to the shared player-endpoint rules because they load ads
    /// through the same youtubei/v1/player responses.
    ///
    /// Diagnostic-site rules are scoped to their hostnames so they do not affect
    /// normal browsing.
    static let embeddedCompatibilityRules = """
! Spotify FairPlay uses native HLS media for songs, unlike Chromium's fetch/MSE path.
! These audio paths carry music in Safari and must not become silent ad replacements.
@@||scdn.co/audio/$media,domain=open.spotify.com
@@||spotifycdn.com/audio/$media,domain=open.spotify.com
@@||akamaized.net/audio/$media,domain=open.spotify.com

! Spotify ad tracks load a silent stand-in in the page, so no ad request leaves the player.
open.spotify.com#%#//scriptlet('trusted-spotify-ad-media')

! If that stand-in misses, these ad hosts play audibly instead of stalling the player.
! They are the uBO redirect and block targets for the same hosts, limited to media.
@@||scdn.co/mp3-ad/$media,domain=open.spotify.com
@@||scdn.co/mp3/$media,domain=open.spotify.com
@@||adstudio-assets.scdn.co^$media,domain=open.spotify.com
@@||amillionads.com^$media,domain=open.spotify.com
@@||2mdn.net^$media,domain=open.spotify.com
@@||adxcel.com^$media,domain=open.spotify.com
@@||spotify.com/ad-logic/$media,domain=open.spotify.com

! Common synthetic ad bait paths
/js/widget/ads.js$script
/js/pagead.js$script
/widget/pagead.js$script
##.adbox.banner_ads.adsbox

! Kurashiru's inline recovery handler runs when AdGuard Base blocks the SDK.
kurashiru.com#%#window.addEventListener('error', e => { if (e.target instanceof HTMLScriptElement && e.target.src === 'https://html-load.com/sdk.js') e.stopPropagation(); }, true);

! Urban Dictionary AdShield compatibility
! Keep the loader sentinel: suppressing eval outright triggers a reporting-page redirect.
||html-load.com^$script,domain=urbandictionary.com
urbandictionary.com#%#//scriptlet('trusted-replace-argument', 'eval', '0', 'replace:/^(window[.][a-zA-Z0-9_$]+=true;)(?=[^]*Please allow ads on this site)[^]*/$1/', 'html-load.com')

! Valnet anti-adblock dialog (howtogeek.com and sister sites), from AdGuard Popups
topspeed.com,polygon.com,howtogeek.com,pocket-lint.com,cbr.com,thegamer.com,collider.com,xda-developers.com,gamerant.com,screenrant.com,makeuseof.com,androidpolice.com,fextralife.com#$?#.adblock { remove: true; }
topspeed.com,polygon.com,howtogeek.com,pocket-lint.com,cbr.com,thegamer.com,collider.com,xda-developers.com,gamerant.com,screenrant.com,makeuseof.com,androidpolice.com,fextralife.com#$#body { overflow: auto !important; }
topspeed.com,polygon.com,howtogeek.com,pocket-lint.com,cbr.com,thegamer.com,collider.com,xda-developers.com,gamerant.com,screenrant.com,makeuseof.com,androidpolice.com,fextralife.com#%#//scriptlet('prevent-fetch', 'adsbygoogle.js')

! Admiral anti-adblock compatibility (#1197, #1238, #1278)
! uBO Privacy blocks Admiral's rotating CDN domains with header=/ipaddress=,
! which Safari Content Blocker cannot express, and EasyPrivacy's aeld/nostif
! patterns break when Admiral rotates minified variable names.
||landsizes.com^$script,3p
||maptensor.com^$script,3p
||clearyoureyes.com^$3p
||truescuba.com^$3p
||cbs.com/xhr/admiral/
||succeedscene.com^$script,important,domain=foxnews.com|foxbusiness.com|wwmt.com|wzzm13.com|abcnews4.com|abc6onyourside.com|abc7amarillo.com|abc3340.com|abc45.com|abc10.com
foxnews.com,foxbusiness.com,wwmt.com,wzzm13.com,abcnews4.com,abc6onyourside.com,abc7amarillo.com,abc3340.com,abc45.com,abc10.com##+js(acis, setTimeout, adblockerDisabled)
foxnews.com,foxbusiness.com,wwmt.com,wzzm13.com,abcnews4.com,abc6onyourside.com,abc7amarillo.com,abc3340.com,abc45.com,abc10.com##+js(aeld, /load|error/, /\\,[a-zA-Z]=null\\)\\,clearTimeout\\([a-zA-Z]\\)\\,!/)
foxnews.com,foxbusiness.com,wwmt.com,wzzm13.com,abcnews4.com,abc6onyourside.com,abc7amarillo.com,abc3340.com,abc45.com,abc10.com##+js(nostif, /\\,[a-zA-Z]=null\\)\\,clearTimeout\\([a-zA-Z]\\)\\,!/)
foxnews.com,foxbusiness.com,wwmt.com,wzzm13.com,abcnews4.com,abc6onyourside.com,abc7amarillo.com,abc3340.com,abc45.com,abc10.com##body > div:not(#wrapper):not(#__next):not(#root):not([class*="pageLayout"]):has(a[href*="getadmiral.com"]):remove()
foxnews.com,foxbusiness.com##body > div:not(#wrapper):has(button:has-text(/Allow Ads on Fox/i)):remove()

! CBS video ad compatibility (from AdGuard Base; disables FreeWheel CSAI before player init)
||v.fwmrm.net/ad/$domain=cbs.com
cbs.com##+js(json-prune, freeWheelAds)

! Tubi uses native HLS fMP4 (.mp4) as media in Safari, unlike Chromium's fetch/MSE path (#1278).
! Cancel uBlock's broad .mp4 media redirect on tubitv.com so movie segments are not replaced with noopmp3.
.mp4$media,redirect=noopmp3-0.1s,domain=tubitv.com,badfilter
@@.mp4$redirect,domain=tubitv.com
@@||tubi.video^$media,domain=tubitv.com
@@||cdn.adrise.tv/js/ads.js$domain=tubitv.com
tubitv.com#%#//scriptlet('prevent-fetch', 'adrise.tv/js/ads.js')
! Ad breaks: refuse the ad-server requests and drop ad items from any response that gets through (from AdGuard Base).
||rainmaker.production-public.tubi.io/*/WEB?app_id=tubitv*&pub_id=*&*vpaid_enabled=
||rainmaker4.production-public.tubi.io/*/WEB?app_id=tubitv*&pub_id=*&*vpaid_enabled=
||tubi.io/api/v*/ad_override?
tubitv.com#%#//scriptlet('trusted-json-set', 'Promise.resolve', '$.items[?(@.ad_id)]', '$remove$', '', 'arg:0')

! Paramount+ Google DAI playback compatibility (from AdGuard Base for wBlock 4.0's uBO/EasyList defaults, #1278).
@@||imasdk.googleapis.com/js/sdkloader/ima3_dai.js$domain=cbs.com|paramountplus.com|history.com
@@||imasdk.googleapis.com/js/sdkloader/ima3.js$domain=paramountplus.com|tubitv.com
@@||pubads.g.doubleclick.net/ondemand/*/content/*/vid/*/streams$domain=cbs.com|paramountplus.com|history.com
@@||pubads.g.doubleclick.net/ondemand/hls/$domain=cbs.com|paramountplus.com|history.com
||pubads.g.doubleclick.net/ondemand/*/content/*/vid/*/streams/*/time-events.json$important,domain=cbs.com|paramountplus.com|history.com
@@||ad.doubleclick.net/ddm/ad/$image,domain=paramountplus.com
@@||adservice.google.*/adsid/integrator.js$domain=paramountplus.com
@@||sparrow.paramountplus.com/streamer/$xhr,1p
paramountplus.com#%#//scriptlet('xml-prune', 'Period[id*="-roll-"][id*="-ad-"]', '', '/pubads\\.g\\.doubleclick\\.net\\/ondemand\\/.*\\/content\\/.*\\/vid\\/.*\\/streams\\/.*\\/manifest\\.mpd|pubads\\.g\\.doubleclick\\.net\\/ondemand\\/hls\\/.*\\.m3u8|dai\\.google\\.com\\/ondemand\\/dash\\/content\\/.*\\/manifest\\.mpd/')

! Pornhub mobile: the page pads #mobileContainer while the top ad slot exists,
! so hiding the slot leaves an empty block. Removing it drops the padding.
pornhub.*###mobileContainer > .noBottom:has(> .adsbytrafficjunky):remove()
! The boxes around its ad slots, which keep a "Remove Ads" strip and their size.
pornhub.*##div:has(> ins.adsbytrafficjunky)

! XVideos / XNXX mobile top ad container, in-video VAST ads, and PopUnder/interstitial popups.
! Native Content Blocker rules cover rotating excld domains and Private Mode before JS runs;
! scriptlets disable the bundled PopUnder loader and HTML5Player video ads even if injected late.
xnxx.*,xvideos.*###content-ad-top-zone-contener
xnxx.*,xvideos.*###content-ad-top-zone
/v1/vast.php?$domain=xnxx.*|xnxx-ru.com|xvideos.*|xvideos2.*|xv-ru.com
*/capping-manager/*$xmlhttprequest,domain=xnxx.*|xnxx-ru.com|xvideos.*|xvideos2.*|xv-ru.com
/venor.php?$domain=xnxx.*|xnxx-ru.com|xvideos.*|xvideos2.*|xv-ru.com
||a.opoxv.com/popunder1000.js$script
xnxx.*,xnxx-ru.com,xvideos.*,xvideos2.*,xv-ru.com#%#//scriptlet('set-constant', 'xv.conf.dyn.pps', 'false')
xnxx.*,xnxx-ru.com,xvideos.*,xvideos2.*,xv-ru.com#%#//scriptlet('set-constant', 'xv.sda.pp.bNotCtaClick', 'true')
xnxx.*,xnxx-ru.com,xvideos.*,xvideos2.*,xv-ru.com#%#//scriptlet('set-constant', 'html5player.disableVideoAds', 'true')

! Generation-NT reserves 250px min-height on inline GAM ad slots before gpt.js loads (#1281).
! Collapse them with native Content Blocker CSS so SFSafariViewController (no Web Extension GPT shim) leaves no blank gaps.
generation-nt.com##div.pub
generation-nt.com##div[id^="gam-"]

! Heise injects a 1s anti-flicker stylesheet (* { visibility: hidden !important }) when
! Kameleoon consent is stored, waiting for yxsu5ufd2m.kameleoon.eu/engine.js to remove it.
! When EasyPrivacy blocks kameleoon.eu, the page stays visibility: hidden across page load
! and Safari Reader detection finds no visible article (#1284).
heise.de#%#//scriptlet('set-constant', 'kameleoonDisplayPageTimeOut', 'true')
heise.de##style#kameleoonLoadingStyleSheet:remove()

! NameMC Ad-Shield/Network N compatibility
||html-load.com^$script,domain=namemc.com
||kumo.network-n.com^$script,domain=namemc.com
||btloader.com^$script,domain=namemc.com
||securepubads.g.doubleclick.net/tag/js/gpt.js$script,domain=namemc.com
||ad-delivery.net^$domain=namemc.com
||k.streamrail.com^$domain=namemc.com
namemc.com##.ad-container
namemc.com##[id^="nn_"]
namemc.com##iframe[src*="html-load.com"]

! AdBlock Tester diagnostic bait compatibility
! Suppress $redirect stand-in shims (e.g. googletagmanager_gtm.js from uBlock Privacy) on diagnostic pages so native blocks fail the script load instead of serving a shim that scores likelyBlocked (99/100).
@@||googletagmanager.com/gtag/js$redirect-rule,domain=adblock-tester.com|checkadblock.ru
@@||pagead2.googlesyndication.com/pagead/js/adsbygoogle.js$redirect-rule,domain=adblock-tester.com|checkadblock.ru
@@||an.yandex.ru/system/context.js$redirect-rule,domain=adblock-tester.com|checkadblock.ru
@@||mc.yandex.ru/metrika/tag.js$redirect-rule,domain=adblock-tester.com|checkadblock.ru
||ymatuhin.ru/ads/ads.js$script,domain=adblock-tester.com|checkadblock.ru
||pagead2.googlesyndication.com/pagead/js/adsbygoogle.js$script,domain=adblock-tester.com|checkadblock.ru
||an.yandex.ru/system/context.js$script,domain=adblock-tester.com|checkadblock.ru
||www.googletagmanager.com/gtag/js$script,domain=adblock-tester.com|checkadblock.ru
||static.hotjar.com/c/hotjar-$script,domain=adblock-tester.com|checkadblock.ru
||mc.yandex.ru/metrika/tag.js$script,domain=adblock-tester.com|checkadblock.ru
||js.sentry-cdn.com^$script,domain=adblock-tester.com|checkadblock.ru
||browser.sentry-cdn.com^$script,domain=adblock-tester.com|checkadblock.ru
||d2wy8f7a9ursnm.cloudfront.net/v*/bugsnag.min.js$script,domain=adblock-tester.com|checkadblock.ru
||adblock-tester.com/banners/pr_advertising_ads_banner.$domain=adblock-tester.com
||checkadblock.ru/banners/pr_advertising_ads_banner.$domain=checkadblock.ru
adblock-tester.com,checkadblock.ru##[data-ads]
adblock-tester.com,checkadblock.ru##ins.adsbygoogle
adblock-tester.com,checkadblock.ru##[id^="yandex_rtb_"]
adblock-tester.com,checkadblock.ru##img[src^="/banners/pr_advertising_ads_banner."]
adblock-tester.com,checkadblock.ru##object[data^="/banners/pr_advertising_ads_banner."]
adblock-tester.com,checkadblock.ru##embed[src^="/banners/pr_advertising_ads_banner."]

! Turtlecute diagnostic bait compatibility
! Suppress $redirect stand-in shims (e.g. doubleclick.net noop.txt from uBlock Ads) on Turtlecute so native blocks fail probe fetches instead of serving a shim that scores not blocked (125/130, 96%).
@@||doubleclick.net^$redirect-rule,domain=adblock.turtlecute.org
@@||googlesyndication.com^$redirect-rule,domain=adblock.turtlecute.org
@@||google-analytics.com^$redirect-rule,domain=adblock.turtlecute.org
@@||media.net^$redirect-rule,domain=adblock.turtlecute.org
@@||ads-twitter.com^$redirect-rule,domain=adblock.turtlecute.org
/js/widget/ads.js$script,domain=adblock.turtlecute.org
/js/pagead.js$script,domain=adblock.turtlecute.org
/pagead.js$script,domain=adblock.turtlecute.org
/widget/ads.$script,domain=adblock.turtlecute.org
adblock.turtlecute.org##.adbox.banner_ads.adsbox
adblock.turtlecute.org##.textads
! Turtlecute Ads
||adtago.s3.amazonaws.com^$domain=adblock.turtlecute.org
||analyticsengine.s3.amazonaws.com^$domain=adblock.turtlecute.org
||analytics.s3.amazonaws.com^$domain=adblock.turtlecute.org
||advice-ads.s3.amazonaws.com^$domain=adblock.turtlecute.org
||pagead2.googlesyndication.com^$domain=adblock.turtlecute.org
||adservice.google.com^$domain=adblock.turtlecute.org
||pagead2.googleadservices.com^$domain=adblock.turtlecute.org
||afs.googlesyndication.com^$domain=adblock.turtlecute.org
||stats.g.doubleclick.net^$domain=adblock.turtlecute.org
||ad.doubleclick.net^$domain=adblock.turtlecute.org
||static.doubleclick.net^$domain=adblock.turtlecute.org
||m.doubleclick.net^$domain=adblock.turtlecute.org
||mediavisor.doubleclick.net^$domain=adblock.turtlecute.org
||ads30.adcolony.com^$domain=adblock.turtlecute.org
||adc3-launch.adcolony.com^$domain=adblock.turtlecute.org
||events3alt.adcolony.com^$domain=adblock.turtlecute.org
||wd.adcolony.com^$domain=adblock.turtlecute.org
||static.media.net^$domain=adblock.turtlecute.org
||media.net^$domain=adblock.turtlecute.org
||adservetx.media.net^$domain=adblock.turtlecute.org
! Turtlecute Analytics
||analytics.google.com^$domain=adblock.turtlecute.org
||click.googleanalytics.com^$domain=adblock.turtlecute.org
||google-analytics.com^$domain=adblock.turtlecute.org
||ssl.google-analytics.com^$domain=adblock.turtlecute.org
||adm.hotjar.com^$domain=adblock.turtlecute.org
||identify.hotjar.com^$domain=adblock.turtlecute.org
||insights.hotjar.com^$domain=adblock.turtlecute.org
||script.hotjar.com^$domain=adblock.turtlecute.org
||surveys.hotjar.com^$domain=adblock.turtlecute.org
||careers.hotjar.com^$domain=adblock.turtlecute.org
||events.hotjar.io^$domain=adblock.turtlecute.org
||mouseflow.com^$domain=adblock.turtlecute.org
||cdn.mouseflow.com^$domain=adblock.turtlecute.org
||o2.mouseflow.com^$domain=adblock.turtlecute.org
||gtm.mouseflow.com^$domain=adblock.turtlecute.org
||api.mouseflow.com^$domain=adblock.turtlecute.org
||tools.mouseflow.com^$domain=adblock.turtlecute.org
||cdn-test.mouseflow.com^$domain=adblock.turtlecute.org
||freshmarketer.com^$domain=adblock.turtlecute.org
||claritybt.freshmarketer.com^$domain=adblock.turtlecute.org
||fwtracks.freshmarketer.com^$domain=adblock.turtlecute.org
||luckyorange.com^$domain=adblock.turtlecute.org
||api.luckyorange.com^$domain=adblock.turtlecute.org
||realtime.luckyorange.com^$domain=adblock.turtlecute.org
||cdn.luckyorange.com^$domain=adblock.turtlecute.org
||w1.luckyorange.com^$domain=adblock.turtlecute.org
||upload.luckyorange.net^$domain=adblock.turtlecute.org
||cs.luckyorange.net^$domain=adblock.turtlecute.org
||settings.luckyorange.net^$domain=adblock.turtlecute.org
||stats.wp.com^$domain=adblock.turtlecute.org
! Turtlecute Error Trackers
||notify.bugsnag.com^$domain=adblock.turtlecute.org
||sessions.bugsnag.com^$domain=adblock.turtlecute.org
||api.bugsnag.com^$domain=adblock.turtlecute.org
||app.bugsnag.com^$domain=adblock.turtlecute.org
||browser.sentry-cdn.com^$domain=adblock.turtlecute.org
||app.getsentry.com^$domain=adblock.turtlecute.org
! Turtlecute Social Trackers
||pixel.facebook.com^$domain=adblock.turtlecute.org
||an.facebook.com^$domain=adblock.turtlecute.org
||static.ads-twitter.com^$domain=adblock.turtlecute.org
||ads-api.twitter.com^$domain=adblock.turtlecute.org
||ads.linkedin.com^$domain=adblock.turtlecute.org
||analytics.pointdrive.linkedin.com^$domain=adblock.turtlecute.org
||ads.pinterest.com^$domain=adblock.turtlecute.org
||log.pinterest.com^$domain=adblock.turtlecute.org
||trk.pinterest.com^$domain=adblock.turtlecute.org
||events.reddit.com^$domain=adblock.turtlecute.org
||events.redditmedia.com^$domain=adblock.turtlecute.org
||ads.youtube.com^$domain=adblock.turtlecute.org
||ads-api.tiktok.com^$domain=adblock.turtlecute.org
||analytics.tiktok.com^$domain=adblock.turtlecute.org
||ads-sg.tiktok.com^$domain=adblock.turtlecute.org
||analytics-sg.tiktok.com^$domain=adblock.turtlecute.org
||business-api.tiktok.com^$domain=adblock.turtlecute.org
||ads.tiktok.com^$domain=adblock.turtlecute.org
||log.byteoversea.com^$domain=adblock.turtlecute.org
! Turtlecute Mix
||ads.yahoo.com^$domain=adblock.turtlecute.org
||analytics.yahoo.com^$domain=adblock.turtlecute.org
||geo.yahoo.com^$domain=adblock.turtlecute.org
||udcm.yahoo.com^$domain=adblock.turtlecute.org
||analytics.query.yahoo.com^$domain=adblock.turtlecute.org
||partnerads.ysm.yahoo.com^$domain=adblock.turtlecute.org
||log.fc.yahoo.com^$domain=adblock.turtlecute.org
||gemini.yahoo.com^$domain=adblock.turtlecute.org
||adtech.yahooinc.com^$domain=adblock.turtlecute.org
||extmaps-api.yandex.net^$domain=adblock.turtlecute.org
||appmetrica.yandex.ru^$domain=adblock.turtlecute.org
||adfstat.yandex.ru^$domain=adblock.turtlecute.org
||metrika.yandex.ru^$domain=adblock.turtlecute.org
||offerwall.yandex.net^$domain=adblock.turtlecute.org
||adfox.yandex.ru^$domain=adblock.turtlecute.org
||auction.unityads.unity3d.com^$domain=adblock.turtlecute.org
||webview.unityads.unity3d.com^$domain=adblock.turtlecute.org
||config.unityads.unity3d.com^$domain=adblock.turtlecute.org
||adserver.unityads.unity3d.com^$domain=adblock.turtlecute.org
! Turtlecute OEMs
||iot-eu-logser.realme.com^$domain=adblock.turtlecute.org
||iot-logser.realme.com^$domain=adblock.turtlecute.org
||bdapi-ads.realmemobile.com^$domain=adblock.turtlecute.org
||bdapi-in-ads.realmemobile.com^$domain=adblock.turtlecute.org
||api.ad.xiaomi.com^$domain=adblock.turtlecute.org
||data.mistat.xiaomi.com^$domain=adblock.turtlecute.org
||data.mistat.india.xiaomi.com^$domain=adblock.turtlecute.org
||data.mistat.rus.xiaomi.com^$domain=adblock.turtlecute.org
||sdkconfig.ad.xiaomi.com^$domain=adblock.turtlecute.org
||sdkconfig.ad.intl.xiaomi.com^$domain=adblock.turtlecute.org
||tracking.rus.miui.com^$domain=adblock.turtlecute.org
||adsfs.oppomobile.com^$domain=adblock.turtlecute.org
||adx.ads.oppomobile.com^$domain=adblock.turtlecute.org
||ck.ads.oppomobile.com^$domain=adblock.turtlecute.org
||data.ads.oppomobile.com^$domain=adblock.turtlecute.org
||metrics.data.hicloud.com^$domain=adblock.turtlecute.org
||metrics2.data.hicloud.com^$domain=adblock.turtlecute.org
||grs.hicloud.com^$domain=adblock.turtlecute.org
||logservice.hicloud.com^$domain=adblock.turtlecute.org
||logservice1.hicloud.com^$domain=adblock.turtlecute.org
||logbak.hicloud.com^$domain=adblock.turtlecute.org
||click.oneplus.cn^$domain=adblock.turtlecute.org
||open.oneplus.net^$domain=adblock.turtlecute.org
||samsungads.com^$domain=adblock.turtlecute.org
||smetrics.samsung.com^$domain=adblock.turtlecute.org
||nmetrics.samsung.com^$domain=adblock.turtlecute.org
||samsung-com.112.2o7.net^$domain=adblock.turtlecute.org
||analytics-api.samsunghealthcn.com^$domain=adblock.turtlecute.org
||iadsdk.apple.com^$domain=adblock.turtlecute.org
||metrics.icloud.com^$domain=adblock.turtlecute.org
||metrics.mzstatic.com^$domain=adblock.turtlecute.org
||api-adservices.apple.com^$domain=adblock.turtlecute.org
||books-analytics-events.apple.com^$domain=adblock.turtlecute.org
||weather-analytics-events.apple.com^$domain=adblock.turtlecute.org
||notes-analytics-events.apple.com^$domain=adblock.turtlecute.org

! YouTube compatibility
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-xhr-response', '"adPlacements"', '"no_ads"', 'player?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-xhr-response', '"adSlots"', '"no_ads"', 'player?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-fetch-response', '"adPlacements"', '"no_ads"', 'player?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-fetch-response', '"adSlots"', '"no_ads"', 'player?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-xhr-response', '"adPlacements"', '"no_ads"', 'get_watch?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-xhr-response', '"adSlots"', '"no_ads"', 'get_watch?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-fetch-response', '"adPlacements"', '"no_ads"', 'get_watch?')
www.youtube.com,music.youtube.com,youtube-nocookie.com#%#//scriptlet('trusted-replace-fetch-response', '"adSlots"', '"no_ads"', 'get_watch?')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'ytInitialPlayerResponse.playerAds', 'undefined')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'ytInitialPlayerResponse.adPlacements', 'undefined')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'ytInitialPlayerResponse.adSlots', 'undefined')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'playerResponse.playerAds', 'undefined')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'playerResponse.adPlacements', 'undefined')
m.youtube.com,music.youtube.com,tv.youtube.com,www.youtube.com,youtubekids.com,youtube-nocookie.com#%#//scriptlet('set-constant', 'playerResponse.adSlots', 'undefined')
m.youtube.com#%#//scriptlet('trusted-youtube-player-request')
www.youtube.com#%#//scriptlet('trusted-youtube-backoff-recovery')

! Facebook Watch / Reels in-stream ad breaks, sponsored entries, and ghost_owl DOM bypass (#1264)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-edit, ..instream_video_ad_breaks_comet, matches, instream_video_ad_breaks_comet)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-xhr-response, ..instream_video_ad_breaks_comet, propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-fetch-response, ..instream_video_ad_breaks_comet, propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-prune-xhr-response, data.viewer.instream_video_ads data.scrubber, , propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-prune-fetch-response, data.viewer.instream_video_ads data.scrubber, , propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-edit, ..node[?.*.__typename=="SposnoredDaat"], matches, SposnoredDaat)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-xhr-response, ..node[?.*.__typename=="SposnoredDaat"], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-fetch-response, ..node[?.*.__typename=="SposnoredDaat"], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-edit, ..feed_unit[?.sponsored_data.ad_id], matches, sponsored_data)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-xhr-response, ..feed_unit[?.sponsored_data.ad_id], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-fetch-response, ..feed_unit[?.sponsored_data.ad_id], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(json-edit, ..node[?.sponsored_data.ad_id], matches, sponsored_data)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-xhr-response, ..node[?.sponsored_data.ad_id], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(jsonl-edit-fetch-response, ..node[?.sponsored_data.ad_id], propsToMatch, /graphql)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, Node.prototype.appendChild, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, Element.prototype.replaceWith, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, Element.prototype.replaceChildren, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, Node.prototype.replaceChild, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, CharacterData.prototype.replaceWith, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
web.facebook.com,www.facebook.com,m.facebook.com##+js(trusted-prevent-dom-bypass, Range.prototype.insertNode, JSON.parse Function.prototype.toString Object.getOwnPropertyDescriptor XMLHttpRequest.prototype)
"""

    /// Compatibility rules appended when AdGuard Cookie Notices is enabled.
    /// sgalinski TYPO3 Cookie Optin (`sg_cookie_optin`) marks every `body > *`
    /// sibling `inert` while its modal is open, so AdGuard Cookie Notices'
    /// generic `###SgCookieOptin` hide leaves sites like `kstw.de` unclickable
    /// unless `cookieOptin.js` is blocked before it runs (#1209).
    static let cookieNoticesCompatibilityRules = """
! sgalinski TYPO3 Cookie Optin (sg_cookie_optin) modal inert-lock fix (#1209)
/fileadmin/sg_cookie_optin/$script
/cookieOptin.js$script
"""

    static func includesCookieNoticesCompatibility(in filters: [FilterList]) -> Bool {
        filters.contains { filter in
            filter.name == "AdGuard Cookie Notices"
                || filter.url.absoluteString.contains("/filters/18.txt")
                || filter.url.absoluteString.contains("/filters/18_optimized.txt")
        }
    }

    private static let compatibilityRulesFingerprintHex: String = DigestSupport.sha256Hex(
        "\(embeddedCompatibilityRulesVersion)\n\(embeddedCompatibilityRules)"
    )

    /// Reads the default filter file contents from the main bundle.
    ///
    /// - Returns: The contents of the default filter list or an error message if the file cannot be read.
    public struct ReloadAttemptResult: Sendable {
        public let success: Bool
        public let skipped: Bool
        /// Safari refused the reload because the user has turned this extension
        /// off in Safari settings. The rules are already on disk and Safari loads
        /// them when the extension is enabled again, so callers must not treat
        /// this as an apply failure.
        public let disabledInSafari: Bool
        public let attempts: Int
        public let durationMs: Int
        /// Why the reload failed, in a form that can be shown in the app log.
        /// nil on success or when the reload was skipped.
        public let failureReason: String?
        /// Safari's WebKit compiled the rules and rejected them, the one
        /// failure that dropping the offending rules can fix.
        public let rulesRejected: Bool
        /// The process that loads rules for Safari went away mid-reload, which
        /// iOS does under memory pressure. The rules themselves may be fine.
        public let loaderInterrupted: Bool

        public init(
            success: Bool,
            skipped: Bool = false,
            disabledInSafari: Bool = false,
            attempts: Int,
            durationMs: Int,
            failureReason: String? = nil,
            rulesRejected: Bool = false,
            loaderInterrupted: Bool = false
        ) {
            self.success = success
            self.rulesRejected = rulesRejected
            self.loaderInterrupted = loaderInterrupted
            self.skipped = skipped
            self.disabledInSafari = disabledInSafari
            self.attempts = attempts
            self.durationMs = durationMs
            self.failureReason = failureReason
        }
    }

    /// Stable reasons for reload failures that do not come from Safari itself.
    public enum ReloadFailureReason {
        public static let noAppGroupContainer = "App Group container is unavailable"
        public static let outputUnreadable = "Content blocker rules file could not be read"
        public static let outputChangedDuringReload = "Rules file kept changing while reloading"
        public static let markerWriteFailed = "Could not record the reload result"
        public static let anotherReloadInProgress = "Another reload for this extension was already running"
        public static let cancelled = "Reload was cancelled"
        public static let invalidArguments = "Invalid reload request"
        public static let disabledInSafari = "Extension is turned off in Safari"
        public static let pausedDuringResume = "Blocking was paused while reloading"
    }

    private actor ReloadCoordinator {
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Bool, Never>
        }

        private var activeKeys: Set<String> = []
        private var waiters: [String: [Waiter]] = [:]

        func withGate<T: Sendable>(
            key: String,
            operation: @Sendable () async -> T
        ) async -> T? {
            guard await acquire(key) else { return nil }
            guard !Task.isCancelled else {
                release(key)
                return nil
            }
            defer { release(key) }
            return await operation()
        }

        private func acquire(_ key: String) async -> Bool {
            guard !Task.isCancelled else { return false }
            guard activeKeys.contains(key) else {
                activeKeys.insert(key)
                return true
            }

            let id = UUID()
            return await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                    } else {
                        waiters[key, default: []].append(
                            Waiter(id: id, continuation: continuation)
                        )
                    }
                }
            }, onCancel: {
                Task { await self.cancelWaiter(key: key, id: id) }
            })
        }

        private func cancelWaiter(key: String, id: UUID) {
            guard var keyWaiters = waiters[key],
                  let index = keyWaiters.firstIndex(where: { $0.id == id }) else {
                return
            }
            let waiter = keyWaiters.remove(at: index)
            if keyWaiters.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = keyWaiters
            }
            waiter.continuation.resume(returning: false)
        }

        private func release(_ key: String) {
            guard var keyWaiters = waiters[key], !keyWaiters.isEmpty else {
                activeKeys.remove(key)
                return
            }
            let next = keyWaiters.removeFirst()
            if keyWaiters.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = keyWaiters
            }
            next.continuation.resume(returning: true)
        }
    }

    private struct ReloadMarker: Codable, Equatable {
        let schema: Int
        let outputDigest: String
        let context: ReloadContext
        let outputIdentity: FileStamp?
    }

    private struct ReloadContext: Codable, Equatable {
        let schema: Int
        let platform: String
        let osVersion: String
        let appVersion: String
        let appBuild: String
    }

    private struct ReloadSnapshot {
        let marker: ReloadMarker?
        let outputDigest: String?
        let outputIdentity: FileStamp?
        let context: ReloadContext
    }

    private enum ReloadMarkerWriteResult {
        case written
        case paused
        case changed
        case failed
    }

    private struct PublishedOutputState: Codable, Equatable {
        let schema: Int
        let compilerIdentity: String
        let ruleLimit: Int
        let baseIdentity: FileStamp
        let outputIdentity: FileStamp
        let advancedIdentity: FileStamp?
        let disabledSitesDigest: String
        let baseRuleCount: Int
        let finalRuleCount: Int
        let outputDigest: String
        let elementHidingCount: Int
        let jsonBytes: Int
        let runtimeRuleCount: Int
    }

    private static let publishedOutputStateSchema = 3
    private static let publishedOutputStateFileSuffix = ".published-state.json"

    static func cachedAppliedMetrics(
        targetRulesFilename: String,
        containerURL: URL
    ) -> (elementHidingCount: Int, jsonBytes: Int, runtimeRuleCount: Int)? {
        guard let state = loadPublishedOutputState(targetRulesFilename: targetRulesFilename, containerURL: containerURL),
              state.schema == publishedOutputStateSchema,
              state.compilerIdentity == SafariVersionDetection.compilerIdentity,
              let outputStamp = FileStamp.capture(at: containerURL.appendingPathComponent(targetRulesFilename)),
              state.outputIdentity.matchesContent(of: outputStamp)
        else { return nil }
        let advancedURL = containerURL.appendingPathComponent(
            ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: targetRulesFilename)
        )
        let currentAdvanced = FileStamp.capture(at: advancedURL)
        guard (state.advancedIdentity == nil && currentAdvanced == nil)
            || (state.advancedIdentity != nil && currentAdvanced != nil && state.advancedIdentity!.matchesContent(of: currentAdvanced!))
        else { return nil }
        return (state.elementHidingCount, state.jsonBytes, state.runtimeRuleCount)
    }

    private static func publishedOutputStateURL(
        targetRulesFilename: String,
        containerURL: URL
    ) -> URL {
        containerURL.appendingPathComponent("\(targetRulesFilename)\(publishedOutputStateFileSuffix)")
    }

    private static func disabledSitesDigest(
        _ disabledSites: [String],
        cosmeticDisabledSites: [String] = []
    ) -> String {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: disabledSites)
        let normalizedCosmetic = FilterListSiteExclusion.normalizedDomains(from: cosmeticDisabledSites)
        if normalizedCosmetic.isEmpty {
            let encoded = (try? JSONEncoder().encode(normalized)) ?? Data()
            return DigestSupport.sha256Hex(encoded)
        }
        let encoded = (try? JSONEncoder().encode([normalized, normalizedCosmetic])) ?? Data()
        return DigestSupport.sha256Hex(encoded)
    }

    private static func loadPublishedOutputState(
        targetRulesFilename: String,
        containerURL: URL
    ) -> PublishedOutputState? {
        let url = publishedOutputStateURL(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PublishedOutputState.self, from: data)
    }

    private static func savePublishedOutputState(
        targetRulesFilename: String,
        containerURL: URL,
        baseURL: URL,
        outputURL: URL,
        expectedBaseIdentity: FileStamp? = nil,
        expectedOutputIdentity: FileStamp? = nil,
        disabledSitesDigest: String,
        baseRuleCount: Int,
        finalRuleCount: Int,
        outputDigest: String,
        elementHidingCount: Int,
        jsonBytes: Int,
        runtimeRuleCount: Int
    ) {
        let stateURL = publishedOutputStateURL(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
        let advancedURL = containerURL.appendingPathComponent(
            ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: targetRulesFilename)
        )
        try? withContentBlockerOutputLock(at: containerURL, targetRulesFilename: targetRulesFilename) {
            guard let baseIdentity = FileStamp.capture(at: baseURL),
                  expectedBaseIdentity.map({ baseIdentity.matchesContent(of: $0) }) ?? true,
                  let outputIdentity = FileStamp.capture(at: outputURL),
                  expectedOutputIdentity.map({ outputIdentity.matchesContent(of: $0) }) ?? true
            else {
                try? FileManager.default.removeItem(at: stateURL)
                return
            }
            let state = PublishedOutputState(
                schema: publishedOutputStateSchema,
                compilerIdentity: SafariVersionDetection.compilerIdentity,
                ruleLimit: safariContentBlockerRuleLimit,
                baseIdentity: baseIdentity,
                outputIdentity: outputIdentity,
                advancedIdentity: FileStamp.capture(at: advancedURL),
                disabledSitesDigest: disabledSitesDigest,
                baseRuleCount: baseRuleCount,
                finalRuleCount: finalRuleCount,
                outputDigest: outputDigest,
                elementHidingCount: elementHidingCount,
                jsonBytes: jsonBytes,
                runtimeRuleCount: runtimeRuleCount
            )
            guard let data = try? JSONEncoder().encode(state) else { return }
            try? FilterArtifactStorage.write(data, to: stateURL)
        }
    }

    /// Maps the output without reading it. Parsing and hashing a large output
    /// takes seconds, and a process suspended while holding the output lock is
    /// killed (0xDEAD10CC), so callers take the lock only around this and
    /// identity checks, then parse after unlocking.
    private static func mapOutput(_ url: URL) -> (data: Data, identity: FileStamp)? {
        guard let identity = FileStamp.capture(at: url),
              let data = try? Data(contentsOf: url, options: .alwaysMapped),
              FileStamp.capture(at: url) == identity
        else { return nil }
        return (data, identity)
    }

    private static let reloadMarkerSchema = 1
    private static let reloadMarkerFileSuffix = ".reload-marker.json"
    private static let disabledSitesApplyInProgressFilename = ".disabled-sites-apply-in-progress"
    // Five total attempts can each wait reloadCompletionTimeout; retain one extra timeout as margin.
    private static let disabledSitesApplyInProgressMaximumAge: TimeInterval = reloadCompletionTimeout * 6
    private static let reloadContextAppVersionKey = "wBlock.reloadContext.appVersion"
    private static let reloadContextAppBuildKey = "wBlock.reloadContext.appBuild"
    private static let maxReloadVerificationPasses = 3
    private static let reloadCoordinator = ReloadCoordinator()

    /// Uses the containing app as the sole publisher so all app-group processes
    /// compare reload markers against the same app upgrade identity.
    private static func sharedReloadIdentity() -> (appVersion: String, appBuild: String) {
        let defaults = UserDefaults(suiteName: GroupIdentifier.shared.value)
        if Bundle.main.bundleIdentifier == "skula.wBlock" {
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            defaults?.set(appVersion, forKey: reloadContextAppVersionKey)
            defaults?.set(appBuild, forKey: reloadContextAppBuildKey)
            return (appVersion, appBuild)
        }
        return (
            defaults?.string(forKey: reloadContextAppVersionKey) ?? "",
            defaults?.string(forKey: reloadContextAppBuildKey) ?? ""
        )
    }

    private static var currentReloadContext: ReloadContext {
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let identity = sharedReloadIdentity()
        return ReloadContext(
            schema: reloadMarkerSchema,
            platform: platform,
            osVersion: osVersion,
            appVersion: identity.appVersion,
            appBuild: identity.appBuild
        )
    }

    private static func reloadMarkerURL(
        targetRulesFilename: String,
        containerURL: URL
    ) -> URL {
        containerURL.appendingPathComponent(
            "\(targetRulesFilename)\(reloadMarkerFileSuffix)"
        )
    }

    private static func disabledSitesApplyInProgressURL(groupIdentifier: String) -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        )?.appendingPathComponent(disabledSitesApplyInProgressFilename)
    }

    /// Marks a Scripts-extension disabled-sites update as active so the containing
    /// app does not begin a concurrent reload before Safari finishes the first one.
    public static func markDisabledSitesApplyStarted(groupIdentifier: String) {
        guard let stampURL = disabledSitesApplyInProgressURL(groupIdentifier: groupIdentifier),
              let timestamp = String(Date().timeIntervalSince1970).data(using: .utf8)
        else {
            return
        }
        try? timestamp.write(to: stampURL, options: .atomic)
    }

    /// Clears the Scripts-extension disabled-sites update marker.
    public static func markDisabledSitesApplyFinished(groupIdentifier: String) {
        guard let stampURL = disabledSitesApplyInProgressURL(groupIdentifier: groupIdentifier) else {
            return
        }
        try? FileManager.default.removeItem(at: stampURL)
    }

    /// Returns whether a Scripts-extension disabled-sites update started recently.
    /// A stale or malformed stamp is ignored so a terminated extension cannot
    /// block later app-side updates indefinitely.
    public static func isDisabledSitesApplyInProgress(groupIdentifier: String) -> Bool {
        guard let stampURL = disabledSitesApplyInProgressURL(groupIdentifier: groupIdentifier),
              let data = try? Data(contentsOf: stampURL),
              let timestampString = String(data: data, encoding: .utf8),
              let timestamp = TimeInterval(timestampString.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            return false
        }

        let age = Date().timeIntervalSince1970 - timestamp
        return age >= 0 && age < disabledSitesApplyInProgressMaximumAge
    }

    private static func validOutputDigest(_ data: Data?) throws -> String? {
        try Task.checkCancellation()
        guard let data,
              !data.isEmpty,
              ContentBlockerRuleArray.count(data) != nil
        else { return nil }
        return try ContentBlockerChunkedHasher.hexDigest(
            for: data,
            isCancelled: { Task.isCancelled }
        )
    }

    /// Reuses an unchanged output's verified digest via `previous`, the persisted
    /// `ReloadMarker.outputIdentity`, or `PublishedOutputState.outputDigest`
    /// instead of re-mapping and SHA-256 hashing multi-MB JSON.
    private static func readReloadSnapshot(
        markerURL: URL,
        outputURL: URL,
        appGroupURL: URL,
        previous: ReloadSnapshot? = nil
    ) throws -> ReloadSnapshot {
        let (marker, reused, output, context) = try withContentBlockerOutputLock(
            at: appGroupURL,
            targetRulesFilename: outputURL.lastPathComponent
        ) { () -> (ReloadMarker?, ReloadSnapshot?, (data: Data, identity: FileStamp)?, ReloadContext) in
            let marker = (try? Data(contentsOf: markerURL)).flatMap {
                try? JSONDecoder().decode(ReloadMarker.self, from: $0)
            }
            let context = currentReloadContext
            let currentIdentity = FileStamp.capture(at: outputURL)
            if let previous, let identity = previous.outputIdentity, currentIdentity == identity {
                return (marker, previous, nil, context)
            }
            if let marker,
               marker.schema == reloadMarkerSchema,
               marker.context == context,
               let markerIdentity = marker.outputIdentity,
               currentIdentity == markerIdentity
            {
                let cached = ReloadSnapshot(
                    marker: marker,
                    outputDigest: marker.outputDigest,
                    outputIdentity: markerIdentity,
                    context: context
                )
                return (marker, cached, nil, context)
            }
            if let currentIdentity,
               let published = loadPublishedOutputState(
                   targetRulesFilename: outputURL.lastPathComponent,
                   containerURL: appGroupURL
               ),
               published.schema == publishedOutputStateSchema,
               published.outputIdentity == currentIdentity
            {
                let cached = ReloadSnapshot(
                    marker: marker,
                    outputDigest: published.outputDigest,
                    outputIdentity: currentIdentity,
                    context: context
                )
                return (marker, cached, nil, context)
            }
            return (marker, nil, mapOutput(outputURL), context)
        }
        return ReloadSnapshot(
            marker: marker,
            outputDigest: try reused?.outputDigest ?? validOutputDigest(output?.data),
            outputIdentity: reused?.outputIdentity ?? output?.identity,
            context: context
        )
    }

    #if DEBUG
    static func readReloadSnapshotForTesting(
        markerURL: URL,
        outputURL: URL,
        appGroupURL: URL
    ) throws -> (outputDigest: String?, markerHasIdentity: Bool) {
        let snapshot = try readReloadSnapshot(
            markerURL: markerURL,
            outputURL: outputURL,
            appGroupURL: appGroupURL
        )
        return (snapshot.outputDigest, snapshot.marker?.outputIdentity != nil)
    }

    static func writeReloadMarkerForTesting(
        markerURL: URL,
        outputURL: URL,
        appGroupURL: URL,
        groupIdentifier: String
    ) throws -> Bool {
        let snapshot = try readReloadSnapshot(
            markerURL: markerURL,
            outputURL: outputURL,
            appGroupURL: appGroupURL
        )
        guard let digest = snapshot.outputDigest else { return false }
        let result = try writeReloadMarkerIfUnchanged(
            markerURL: markerURL,
            outputURL: outputURL,
            appGroupURL: appGroupURL,
            expectedDigest: digest,
            expectedIdentity: snapshot.outputIdentity,
            expectedContext: snapshot.context,
            groupIdentifier: groupIdentifier
        )
        return result == .written
    }
    #endif

    private static func writeReloadMarkerIfUnchanged(
        markerURL: URL,
        outputURL: URL,
        appGroupURL: URL,
        expectedDigest: String,
        expectedIdentity: FileStamp?,
        expectedContext: ReloadContext,
        groupIdentifier: String
    ) throws -> ReloadMarkerWriteResult {
        try withContentBlockerOutputLock(at: appGroupURL, targetRulesFilename: outputURL.lastPathComponent) {
            if BlockingPauseStore.isContentBlockingPaused(groupIdentifier: groupIdentifier) {
                try? FileManager.default.removeItem(at: markerURL)
                return .paused
            }

            guard let expectedIdentity,
                  FileStamp.capture(at: outputURL) == expectedIdentity,
                  currentReloadContext == expectedContext
            else {
                try? FileManager.default.removeItem(at: markerURL)
                return .changed
            }

            let newMarker = ReloadMarker(
                schema: reloadMarkerSchema,
                outputDigest: expectedDigest,
                context: expectedContext,
                outputIdentity: expectedIdentity
            )
            do {
                try JSONEncoder().encode(newMarker).write(to: markerURL, options: .atomic)
                return .written
            } catch {
                return .failed
            }
        }
    }

    // SafariServices shares one lazy XPC connection between reloads and
    // state queries. Enter both APIs on the same actor as SafariHealthMonitor.
    @MainActor
    private static func contentBlockerIsEnabled(
        identifier: String,
        timeout: TimeInterval = 3
    ) async -> Bool? {
        await withCheckedContinuation { continuation in
            let gate = ResumeOnceGate()
            let watchdog = Task.detached {
                try? await TaskSleep.sleep(for: .seconds(timeout))
                guard !Task.isCancelled, gate.claim() else { return }
                continuation.resume(returning: nil)
            }
            SFContentBlockerManager.getStateOfContentBlocker(withIdentifier: identifier) { state, error in
                watchdog.cancel()
                guard gate.claim() else { return }
                continuation.resume(returning: error == nil ? state?.isEnabled : nil)
            }
        }
    }

    private static func reloadMarkerMatches(_ snapshot: ReloadSnapshot) -> Bool {
        snapshot.marker?.schema == reloadMarkerSchema
            && snapshot.marker?.outputDigest == snapshot.outputDigest
            && snapshot.marker?.context == snapshot.context
    }

    /// Verifies output around Safari's async API without holding the output lock across an await.
    public static func reloadIfNeeded(
        identifier: String,
        targetRulesFilename: String,
        groupIdentifier: String,
        maxRetries: Int = 5,
        failIfPaused: Bool = false
    ) async -> ReloadAttemptResult {
        let gatedResult = await reloadCoordinator.withGate(key: identifier) {
            let streak = ContentBlockerReloadPolicy.failureStreak(identifier: identifier, groupIdentifier: groupIdentifier)
            let output = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
                .appendingPathComponent(targetRulesFilename)
            let bytes = output.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            await SharedAutoUpdateManager.shared.recordOperation("reload-start", fields: [
                "target": identifier, "outputBytes": bytes.map(String.init) ?? "unknown",
                "failureStreak": String(streak),
                "recovery": String(streak >= ContentBlockerReloadPolicy.recoveryThreshold),
                "timeoutSeconds": String(streak >= ContentBlockerReloadPolicy.recoveryThreshold ? ContentBlockerReloadPolicy.recoveryTimeout : 30)
            ])
            let result = await reloadIfNeededSerially(
                identifier: identifier,
                targetRulesFilename: targetRulesFilename,
                groupIdentifier: groupIdentifier,
                maxRetries: maxRetries,
                failIfPaused: failIfPaused
            )
            ContentBlockerReloadPolicy.record(
                identifier: identifier, groupIdentifier: groupIdentifier, success: result.success,
                attempts: result.attempts, disabledInSafari: result.disabledInSafari
            )
            var fields: [String: String] = [
                "target": identifier, "result": result.disabledInSafari ? "disabled" : result.skipped ? "skipped" : result.success ? "succeeded" : "failed",
                "attempts": String(result.attempts), "durationMs": String(result.durationMs),
                "skipped": String(result.skipped), "disabledInSafari": String(result.disabledInSafari),
                "failureStreak": String(ContentBlockerReloadPolicy.failureStreak(identifier: identifier, groupIdentifier: groupIdentifier))
            ]
            fields["failureReason"] = result.failureReason
            await SharedAutoUpdateManager.shared.recordOperation("reload-result", fields: fields)
            return result
        }
        guard let result = gatedResult else {
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: 0,
                failureReason: ReloadFailureReason.anotherReloadInProgress
            )
        }
        return result
    }

    /// Rewrites the blocker output without the rules WebKit rejects
    /// (ContentBlockerRuleRepair). False when WebKit accepts the output as is,
    /// so the failure had another cause.
    private static func repairRejectedRules(
        outputURL: URL, containerURL: URL, targetRulesFilename: String, groupIdentifier: String
    ) async -> Bool {
        guard let data = try? Data(contentsOf: outputURL),
              let repair = await ContentBlockerRuleRepair.repaired(data)
        else { return false }
        // An unchanged apply rebuilds the output from the base cache, so the base
        // drops the same rules too, or they come back on that apply.
        let baseFilename = ContentBlockerIncrementalCache.baseRulesFilename(for: targetRulesFilename)
        let baseURL = containerURL.appendingPathComponent(baseFilename)
        if let baseData = try? Data(contentsOf: baseURL),
           let baseRepair = await ContentBlockerRuleRepair.repaired(baseData),
           let baseCount = ContentBlockerRuleArray.count(baseRepair.data) {
            _ = try? withContentBlockerOutputLock(at: containerURL, targetRulesFilename: baseFilename) {
                guard (try? Data(contentsOf: baseURL)) == baseData else { return }
                try FilterArtifactStorage.write(baseRepair.data, to: baseURL)
                // The count is written last: a crash before it leaves a mismatch, which reads as no base cache.
                try saveBlockerListFile(contents: String(baseCount), groupIdentifier: groupIdentifier,
                    filename: "\(baseFilename).count", containerURL: containerURL)
            }
        }
        let written = (try? withContentBlockerOutputLock(at: containerURL, targetRulesFilename: targetRulesFilename) {
            // Never overwrite an output another writer replaced meanwhile.
            guard (try? Data(contentsOf: outputURL)) == data else { return false }
            try FilterArtifactStorage.write(repair.data, to: outputURL)
            return true
        }) ?? false
        if written {
            await SharedAutoUpdateManager.shared.recordOperation("reload-repair", fields: [
                "target": targetRulesFilename, "droppedRules": repair.dropped.joined(separator: " | "),
            ])
        }
        return written
    }

    private static func reloadIfNeededSerially(
        identifier: String,
        targetRulesFilename: String,
        groupIdentifier: String,
        maxRetries: Int,
        failIfPaused: Bool = false
    ) async -> ReloadAttemptResult {
        let startTime = Date()
        let elapsedMs = { Int(Date().timeIntervalSince(startTime) * 1000) }
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: elapsedMs(),
                failureReason: ReloadFailureReason.noAppGroupContainer
            )
        }

        let markerURL = reloadMarkerURL(
            targetRulesFilename: targetRulesFilename,
            containerURL: containerURL
        )
        let outputURL = containerURL.appendingPathComponent(targetRulesFilename)
        let invalidateMarker = {
            invalidateReloadMarker(
                groupIdentifier: groupIdentifier,
                targetRulesFilename: targetRulesFilename
            )
        }
        let recovering = ContentBlockerReloadPolicy.needsRecovery(identifier: identifier, groupIdentifier: groupIdentifier)
        if recovering {
            // Read and republish under the same output lock. Never rewrite an
            // earlier snapshot over a concurrent pause or disabled-site update.
            var rewritten = false
            if let output = mapOutput(outputURL), (try? validOutputDigest(output.data)) != nil {
                rewritten = (try? withContentBlockerOutputLock(at: containerURL, targetRulesFilename: targetRulesFilename) {
                    guard FileStamp.capture(at: outputURL) == output.identity else { return false }
                    try FilterArtifactStorage.write(
                        output.data,
                        to: outputURL,
                        sharingBlocksWith: outputURL,
                        knownSharedPrefix: output.data.count,
                        expectedSiblingStamp: output.identity
                    )
                    try? FileManager.default.removeItem(at: markerURL)
                    return true
                }) ?? false
            }
            await SharedAutoUpdateManager.shared.recordOperation("reload-recovery", fields: [
                "target": identifier, "result": rewritten ? "rewritten" : "failed"
            ])
        }
        guard var snapshot = try? readReloadSnapshot(
            markerURL: markerURL,
            outputURL: outputURL,
            appGroupURL: containerURL
        ), snapshot.outputDigest != nil else {
            invalidateMarker()
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: elapsedMs(),
                failureReason: ReloadFailureReason.outputUnreadable
            )
        }

        var totalAttempts = 0
        var mustReloadNewestOutput = false
        var repairedOutput = false
        for _ in 0..<maxReloadVerificationPasses {
            if !recovering, !mustReloadNewestOutput,
               reloadMarkerMatches(snapshot),
               !BlockingPauseStore.isContentBlockingPaused(groupIdentifier: groupIdentifier)
            {
                let enabled = await contentBlockerIsEnabled(identifier: identifier)
                guard let verified = try? readReloadSnapshot(
                    markerURL: markerURL,
                    outputURL: outputURL,
                    appGroupURL: containerURL,
                    previous: snapshot
                ), let verifiedDigest = verified.outputDigest else {
                    invalidateMarker()
                    return ReloadAttemptResult(
                        success: false,
                        attempts: totalAttempts,
                        durationMs: elapsedMs(),
                        failureReason: ReloadFailureReason.outputUnreadable
                    )
                }
                guard verifiedDigest == snapshot.outputDigest,
                      verified.context == snapshot.context else {
                    snapshot = verified
                    mustReloadNewestOutput = true
                    continue
                }
                if enabled == false {
                    // Rules on disk already match the last certified snapshot and Safari
                    // reports the extension disabled. Keep the marker intact and avoid a
                    // redundant reload IPC.
                    return ReloadAttemptResult(
                        success: false,
                        disabledInSafari: true,
                        attempts: 0,
                        durationMs: elapsedMs(),
                        failureReason: ReloadFailureReason.disabledInSafari
                    )
                }
                if enabled == true,
                   !BlockingPauseStore.isContentBlockingPaused(groupIdentifier: groupIdentifier),
                   reloadMarkerMatches(verified)
                {
                    return ReloadAttemptResult(success: true, skipped: true, attempts: 0, durationMs: elapsedMs())
                }
                snapshot = verified
            }

            guard let expectedDigest = snapshot.outputDigest else {
                return ReloadAttemptResult(
                    success: false,
                    attempts: totalAttempts,
                    durationMs: elapsedMs(),
                    failureReason: ReloadFailureReason.outputUnreadable
                )
            }

            // Do not let another caller observe a stale certification while this reload is in flight.
            invalidateMarker()

            // Defer contentBlockerIsEnabled XPC until a reload actually fails so
            // healthy applies avoid 5 unnecessary pre-reload XPC round-trips.
            let reload = await reloadWithRetryRaw(
                identifier: identifier,
                maxRetries: maxRetries,
                timeout: recovering ? ContentBlockerReloadPolicy.recoveryTimeout : reloadCompletionTimeout,
                checkDisabledOnFailure: true
            )
            totalAttempts += reload.attempts
            // A rule this Safari's WebKit rejects fails the whole blocker. Drop
            // such rules and reload once more before reporting a failure. Only
            // a rejection: after a timeout, compiling the whole blocker again in
            // the app ran an iPad 6 out of memory and crashed it.
            if !reload.success, reload.rulesRejected, !reload.disabledInSafari, !repairedOutput,
               await repairRejectedRules(outputURL: outputURL, containerURL: containerURL,
                                         targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier),
               let repaired = try? readReloadSnapshot(markerURL: markerURL, outputURL: outputURL, appGroupURL: containerURL),
               repaired.outputDigest != nil
            {
                repairedOutput = true
                snapshot = repaired
                mustReloadNewestOutput = true
                continue
            }
            guard reload.success else {
                return ReloadAttemptResult(
                    success: false,
                    disabledInSafari: reload.disabledInSafari,
                    attempts: totalAttempts,
                    durationMs: elapsedMs(),
                    failureReason: reload.failureReason,
                    loaderInterrupted: reload.loaderInterrupted
                )
            }

            guard let verified = try? readReloadSnapshot(
                markerURL: markerURL,
                outputURL: outputURL,
                appGroupURL: containerURL,
                previous: snapshot
            ), let verifiedDigest = verified.outputDigest else {
                invalidateMarker()
                return ReloadAttemptResult(
                    success: false,
                    attempts: totalAttempts,
                    durationMs: elapsedMs(),
                    failureReason: ReloadFailureReason.outputUnreadable
                )
            }
            guard verifiedDigest == expectedDigest,
                  verified.context == snapshot.context else {
                snapshot = verified
                mustReloadNewestOutput = true
                continue
            }

            switch try? writeReloadMarkerIfUnchanged(
                markerURL: markerURL,
                outputURL: outputURL,
                appGroupURL: containerURL,
                expectedDigest: expectedDigest,
                expectedIdentity: verified.outputIdentity,
                expectedContext: snapshot.context,
                groupIdentifier: groupIdentifier
            ) {
            case .some(.written):
                return ReloadAttemptResult(
                    success: true,
                    attempts: totalAttempts,
                    durationMs: elapsedMs()
                )
            case .some(.paused):
                if failIfPaused {
                    return ReloadAttemptResult(
                        success: false,
                        attempts: totalAttempts,
                        durationMs: elapsedMs(),
                        failureReason: ReloadFailureReason.pausedDuringResume
                    )
                }
                return ReloadAttemptResult(
                    success: true,
                    attempts: totalAttempts,
                    durationMs: elapsedMs()
                )
            case .some(.changed):
                guard let changed = try? readReloadSnapshot(
                    markerURL: markerURL,
                    outputURL: outputURL,
                    appGroupURL: containerURL
                ), changed.outputDigest != nil else {
                    return ReloadAttemptResult(
                        success: false,
                        attempts: totalAttempts,
                        durationMs: elapsedMs(),
                        failureReason: ReloadFailureReason.outputUnreadable
                    )
                }
                snapshot = changed
                mustReloadNewestOutput = true
            case .some(.failed), .none:
                invalidateMarker()
                return ReloadAttemptResult(
                    success: false,
                    attempts: totalAttempts,
                    durationMs: elapsedMs(),
                    failureReason: ReloadFailureReason.markerWriteFailed
                )
            }
        }

        return ReloadAttemptResult(
            success: false,
            attempts: totalAttempts,
            durationMs: elapsedMs(),
            failureReason: ReloadFailureReason.outputChangedDuringReload
        )
    }


    /// How long to wait for Safari to answer a reload request before treating the
    /// attempt as failed. SFContentBlockerManager occasionally never invokes its
    /// completion handler (e.g. under memory pressure while compiling a large
    /// ruleset); without a watchdog the apply pipeline spins forever.
    public static let reloadCompletionTimeout: TimeInterval = 30

    /// Safari did not invoke the reload completion handler within
    /// reloadCompletionTimeout.
    public struct ReloadTimedOutError: LocalizedError, Sendable {
        public let identifier: String
        public let timeout: TimeInterval

        public init(identifier: String, timeout: TimeInterval = ContentBlockerService.reloadCompletionTimeout) {
            self.identifier = identifier
            self.timeout = timeout
        }

        public var errorDescription: String? {
            "Safari did not respond to the reload request for \(identifier) "
                + "within \(Int(timeout)) seconds."
        }
    }

    /// Guards a checked continuation against being resumed by both the reload
    /// completion handler and the watchdog timeout.
    private final class ResumeOnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if resumed { return false }
            resumed = true
            return true
        }
    }

    /// Reloads the Safari content blocker extension with the specified identifier.
    ///
    /// The wait is bounded by reloadCompletionTimeout: if Safari never calls the
    /// completion handler, the attempt fails with ReloadTimedOutError instead of
    /// hanging the caller indefinitely.
    ///
    /// - Parameters:
    ///   - identifier: Bundle ID of the content blocker extension to reload.
    /// - Returns: A Result indicating success or containing an error if the reload failed.
    @MainActor
    public static func reloadContentBlocker(
        withIdentifier identifier: String,
        timeout: TimeInterval = reloadCompletionTimeout
    ) async -> Result<Void, Error> {
        let timeout = timeout.isFinite ? max(1, min(timeout, 60)) : reloadCompletionTimeout
        os_log(.info, "Start reloading the content blocker")

        let error: Error? = await withCheckedContinuation { continuation in
            let gate = ResumeOnceGate()
            let watchdog = Task.detached {
                try? await TaskSleep.sleep(for: .seconds(timeout))
                guard !Task.isCancelled, gate.claim() else { return }
                continuation.resume(returning: ReloadTimedOutError(identifier: identifier, timeout: timeout))
            }
            SFContentBlockerManager.reloadContentBlocker(withIdentifier: identifier) { error in
                watchdog.cancel()
                guard gate.claim() else { return }
                continuation.resume(returning: error)
            }
        }

        let result: Result<Void, Error> = if let error { .failure(error) } else { .success(()) }

        switch result {
        case .success:
            os_log(.info, "Content blocker reloaded successfully.")
        case .failure(let error):
            // WKErrorDomain error 6 is a common error when the content blocker
            // cannot access the blocker list file.
            if error is ReloadTimedOutError {
                os_log(
                    .error,
                    "Content blocker reload timed out waiting for Safari: %@",
                    identifier
                )
            } else if error.localizedDescription.contains("WKErrorDomain error 6") {
                os_log(
                    .error,
                    "Failed to reload content blocker, could not access blocker list file: %@",
                    error.localizedDescription
                )
            } else {
                os_log(
                    .error,
                    "Failed to reload content blocker: %@",
                    error.localizedDescription
                )
            }
        }

        return result
    }

    public static func reloadWithRetry(
        identifier: String,
        maxRetries: Int = 5,
        groupIdentifier: String? = nil,
        targetRulesFilename: String? = nil
    ) async -> ReloadAttemptResult {
        guard (groupIdentifier == nil) == (targetRulesFilename == nil) else {
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: 0,
                failureReason: ReloadFailureReason.invalidArguments
            )
        }
        let gatedResult = await reloadCoordinator.withGate(key: identifier) {
            if let groupIdentifier, let targetRulesFilename {
                invalidateReloadMarker(groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename)
                let result = await reloadIfNeededSerially(
                    identifier: identifier, targetRulesFilename: targetRulesFilename,
                    groupIdentifier: groupIdentifier, maxRetries: maxRetries
                )
                ContentBlockerReloadPolicy.record(
                    identifier: identifier, groupIdentifier: groupIdentifier, success: result.success,
                    attempts: result.attempts, disabledInSafari: result.disabledInSafari
                )
                return result
            }
            return await reloadWithRetryRaw(identifier: identifier, maxRetries: maxRetries)
        }
        guard let result = gatedResult else {
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: 0,
                failureReason: ReloadFailureReason.anotherReloadInProgress
            )
        }
        return result
    }

    /// WKErrorDomain 6 with no underlying error is WebKit refusing the rules
    /// themselves; with one (such as NSPOSIXErrorDomain 2) the file could not
    /// be read. Timeouts and interrupted loads are neither.
    static func isRuleRejection(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "WKErrorDomain" && error.code == 6 && error.userInfo[NSUnderlyingErrorKey] == nil
    }

    /// NSCocoaErrorDomain 4096-4224 are the NSXPCConnection errors, such as 4097
    /// for a connection to com.apple.SafariServices.ContentBlockerLoader.
    static func isLoaderInterruption(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && (NSXPCConnectionErrorMinimum...NSXPCConnectionErrorMaximum).contains(error.code)
    }

    private static func reloadWithRetryRaw(
        identifier: String,
        maxRetries: Int,
        timeout: TimeInterval = reloadCompletionTimeout,
        checkDisabledOnFailure: Bool = false
    ) async -> ReloadAttemptResult {
        let startTime = Date()
        let elapsedMs = { Int(Date().timeIntervalSince(startTime) * 1000) }

        guard maxRetries > 0 else {
            return ReloadAttemptResult(
                success: false, attempts: 0, durationMs: elapsedMs(),
                failureReason: ReloadFailureReason.invalidArguments
            )
        }

        var lastFailureReason: String?
        var rulesRejected = false
        var loaderInterrupted = false
        for attempt in 1...maxRetries {
            if Task.isCancelled {
                return ReloadAttemptResult(
                    success: false,
                    attempts: max(0, attempt - 1),
                    durationMs: elapsedMs(),
                    failureReason: lastFailureReason ?? ReloadFailureReason.cancelled
                )
            }

            let result = await reloadContentBlocker(withIdentifier: identifier, timeout: timeout)
            if case .success = result {
                return ReloadAttemptResult(
                    success: true,
                    attempts: attempt,
                    durationMs: elapsedMs()
                )
            }
            if case .failure(let error) = result {
                lastFailureReason = LogErrorDescriber.describe(error)
                rulesRejected = isRuleRejection(error)
                loaderInterrupted = isLoaderInterruption(error)

                // Safari refuses to reload an extension turned off in Safari settings
                // (and can also time out on one). Check once on the first failure with a
                // bounded watchdog so we report disabledInSafari without wasting retries
                // or counting a disabled blocker as a timeout streak.
                if attempt == 1 && checkDisabledOnFailure,
                   await contentBlockerIsEnabled(identifier: identifier) == false
                {
                    return ReloadAttemptResult(
                        success: false,
                        disabledInSafari: true,
                        attempts: attempt,
                        durationMs: elapsedMs(),
                        failureReason: ReloadFailureReason.disabledInSafari
                    )
                }

                // A timed-out attempt means Safari is not answering reload requests at
                // all; immediate retries only stack more long waits, so fail fast.
                if error is ReloadTimedOutError {
                    return ReloadAttemptResult(
                        success: false,
                        attempts: attempt,
                        durationMs: elapsedMs(),
                        failureReason: lastFailureReason
                    )
                }

                // WebKit rule rejections are deterministic; fail fast so the caller
                // proceeds straight to repairRejectedRules instead of retrying 5x.
                if rulesRejected {
                    return ReloadAttemptResult(
                        success: false,
                        attempts: attempt,
                        durationMs: elapsedMs(),
                        failureReason: lastFailureReason,
                        rulesRejected: true
                    )
                }
            }

            guard attempt < maxRetries else {
                break
            }

            let delayMs = min(200 * attempt, 1500)
            do {
                try await TaskSleep.sleep(for: .milliseconds(delayMs))
            } catch {
                return ReloadAttemptResult(
                    success: false,
                    attempts: attempt,
                    durationMs: elapsedMs(),
                    failureReason: lastFailureReason ?? ReloadFailureReason.cancelled
                )
            }
        }

        return ReloadAttemptResult(
            success: false,
            attempts: maxRetries,
            durationMs: elapsedMs(),
            failureReason: lastFailureReason,
            rulesRejected: rulesRejected,
            loaderInterrupted: loaderInterrupted
        )
    }

    public struct ClearBlockingOutputsResult: Sendable {
        public let failedSaveNames, failedReloadNames, skippedReloadNames: [String]
        public let failedSaveIDs, failedReloadIDs: Set<String>
    }

    /// Clears the advanced engine, saved removeparam DNR rules, writes inert rules
    /// to every target, and optionally reloads saved targets in parallel.
    public static func clearBlockingOutputs(
        targets: [ContentBlockerTargetInfo],
        ruleCounts: [String: Int] = [:],
        groupIdentifier: String,
        reloadContentBlockers: Bool,
        forceReload: Bool = false,
        abortOnSaveFailure: Bool = false,
        interactive: Bool = true
    ) async throws -> ClearBlockingOutputsResult {
        try publishCombinedFilterEngine(combinedAdvancedRules: "", groupIdentifier: groupIdentifier)
        _ = try RemoveParamDNRRuleGenerator.clearSavedRules(groupIdentifier: groupIdentifier)
        let inertBytes = Data(inertContentBlockerRulesJSON.utf8)
        var savedTargets: [ContentBlockerTargetInfo] = []
        var failedSaveNames: [String] = [], failedReloadNames: [String] = [], skippedReloadNames: [String] = []
        var failedSaveIDs: Set<String> = [], failedReloadIDs: Set<String> = []
        for target in targets {
            let saved = try? saveContentBlockerIfChanged(
                jsonRules: inertBytes, groupIdentifier: groupIdentifier,
                targetRulesFilename: target.rulesFilename, knownRuleCount: inertContentBlockerRuleCount
            )
            if saved?.ruleCount == inertContentBlockerRuleCount {
                savedTargets.append(target)
            } else {
                failedSaveNames.append(target.displayName)
                failedSaveIDs.insert(target.bundleIdentifier)
            }
        }
        if reloadContentBlockers && !savedTargets.isEmpty && !(abortOnSaveFailure && !failedSaveNames.isEmpty) {
            let ordered = ContentBlockerReloadPolicy.orderedTargets(savedTargets, ruleCounts: ruleCounts, groupIdentifier: groupIdentifier)
            let reloadOp: (@Sendable (ContentBlockerTargetInfo) async -> ReloadAttemptResult)?
            if forceReload {
                reloadOp = { target in
                    await ContentBlockerService.reloadWithRetry(
                        identifier: target.bundleIdentifier,
                        groupIdentifier: groupIdentifier,
                        targetRulesFilename: target.rulesFilename
                    )
                }
            } else {
                reloadOp = nil
            }
            let pass = await ContentBlockerReloadPolicy.reloadPass(
                ordered, groupIdentifier: groupIdentifier,
                maxConcurrent: ContentBlockerReloadPolicy.defaultConcurrency(interactive: interactive), reload: reloadOp
            )
            for (target, result) in pass.results.sorted(by: { $0.target.slot < $1.target.slot }) {
                if result.skipped { skippedReloadNames.append(target.displayName) }
                else if !result.success { failedReloadNames.append(target.displayName); failedReloadIDs.insert(target.bundleIdentifier) }
            }
        }
        return ClearBlockingOutputsResult(
            failedSaveNames: failedSaveNames, failedReloadNames: failedReloadNames,
            skippedReloadNames: skippedReloadNames, failedSaveIDs: failedSaveIDs, failedReloadIDs: failedReloadIDs
        )
    }

    public static func invalidateReloadMarker(
        groupIdentifier: String,
        targetRulesFilename: String
    ) {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else { return }

        let markerURL = reloadMarkerURL(
            targetRulesFilename: targetRulesFilename,
            containerURL: containerURL
        )
        let reloadLockURL = containerURL.appendingPathComponent(".\(targetRulesFilename).lock")
        try? withContentBlockerOutputLock(
            at: containerURL,
            targetRulesFilename: targetRulesFilename,
            lockURL: reloadLockURL
        ) {
            try? FileManager.default.removeItem(at: markerURL)
        }
    }

    private static func withContentBlockerOutputLock<T>(
        at appGroupURL: URL,
        targetRulesFilename: String,
        lockURL: URL? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let lockURL = lockURL ?? appGroupURL.appendingPathComponent(".\(targetRulesFilename).lock")
        guard let fileLock = FileLock(filePath: lockURL.path),
              fileLock.lock(before: Date().addingTimeInterval(contentBlockerOutputLockTimeout)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { fileLock.unlock() }
        return try body()
    }

    /// Saves the provided JSON content to the content blocker file in the shared container
    /// without attempting to convert the rules.
    ///
    /// - Parameters:
    ///   - jsonRules: Safari content blocker JSON contents in proper format.
    ///   - groupIdentifier: Group ID to use for the shared container where
    ///                      the file will be saved.
    /// - Returns: The rule count and whether the shared output bytes changed.
    public static func saveContentBlockerIfChanged(
        jsonRules data: Data, groupIdentifier: String, targetRulesFilename: String,
        containerURL explicitContainerURL: URL? = nil, knownRuleCount: Int? = nil, sharingBlocksWith siblingFilename: String? = nil
    ) throws -> ContentBlockerSaveResult {
        try saveContentBlockerIfChangedWithIdentity(
            jsonRules: data, groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename,
            containerURL: explicitContainerURL, knownRuleCount: knownRuleCount, sharingBlocksWith: siblingFilename
        ).result
    }

    private static func saveContentBlockerIfChangedWithIdentity(
        jsonRules data: Data, groupIdentifier: String, targetRulesFilename: String,
        containerURL explicitContainerURL: URL? = nil, knownRuleCount: Int? = nil, sharingBlocksWith siblingFilename: String? = nil,
        knownSharedPrefix: Int? = nil, expectedSiblingStamp: FileStamp? = nil, computeDigest: Bool = false
    ) throws -> (result: ContentBlockerSaveResult, outputIdentity: FileStamp?, outputDigest: String?) {
        os_log(.info, "Saving pre-formatted JSON content blocker rules to %@", targetRulesFilename)
        #if os(iOS)
        try validateContentBlockerSize(data.count)
        #endif
        guard let ruleCount = knownRuleCount ?? ContentBlockerRuleArray.count(data) else { throw CocoaError(.fileReadCorruptFile) }
        guard let appGroupURL = explicitContainerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let sharedFileURL = appGroupURL.appendingPathComponent(targetRulesFilename)
        let unchangedIdentity = mapOutput(sharedFileURL).flatMap { $0.data == data ? $0.identity : nil }
        let (outputChanged, savedIdentity) = try withContentBlockerOutputLock(at: appGroupURL, targetRulesFilename: targetRulesFilename) { () -> (Bool, FileStamp?) in
            let outputChanged = unchangedIdentity == nil || FileStamp.capture(at: sharedFileURL) != unchangedIdentity
            if outputChanged {
                try FilterArtifactStorage.write(
                    data, to: sharedFileURL, sharingBlocksWith: siblingFilename.map { appGroupURL.appendingPathComponent($0) },
                    knownSharedPrefix: knownSharedPrefix, expectedSiblingStamp: expectedSiblingStamp
                )
                os_log(.info, "Successfully saved rules to %@", sharedFileURL.path)
            } else {
                os_log(.info, "Skipped unchanged rules at %@", sharedFileURL.path)
            }
            return (outputChanged, FileStamp.capture(at: sharedFileURL))
        }
        let digest = computeDigest ? try ContentBlockerChunkedHasher.hexDigest(for: data, isCancelled: { Task.isCancelled }) : nil
        return (ContentBlockerSaveResult(ruleCount: ruleCount, outputChanged: outputChanged), savedIdentity, digest)
    }

    public static func finalizeAndSaveContentBlockerIfWithinLimit(
        baseJSON: Data, disabledSites: [String], knownBaseCount: Int? = nil, ruleLimit: Int = safariContentBlockerRuleLimit,
        groupIdentifier: String, targetRulesFilename: String, containerURL: URL? = nil, isCancelled: (() -> Bool)? = nil
    ) throws -> (ruleCount: Int, truncatedRuleCount: Int, outputChanged: Bool) {
        let f = try finalizeAndSaveContentBlockerResult(
            baseJSON: baseJSON, disabledSites: disabledSites, knownBaseCount: knownBaseCount, ruleLimit: ruleLimit,
            groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename, containerURL: containerURL, isCancelled: isCancelled
        )
        return (f.ruleCount, f.truncatedRuleCount, f.outputChanged)
    }

    private static func finalizeAndSaveContentBlockerResult(
        baseJSON: Data, disabledSites: [String], cosmeticDisabledSites: [String] = [], knownBaseCount: Int? = nil,
        ruleLimit: Int = safariContentBlockerRuleLimit, groupIdentifier: String, targetRulesFilename: String,
        containerURL: URL? = nil, expectedBaseStamp: FileStamp? = nil, isCancelled: (() -> Bool)? = nil, computeDigest: Bool = false
    ) throws -> (ruleCount: Int, truncatedRuleCount: Int, outputChanged: Bool, outputIdentity: FileStamp?, outputDigest: String?, jsonBytes: Int) {
        if Task.isCancelled || isCancelled?() == true { throw CancellationError() }
        let finalized = finalizeContentBlockerJSONWithPrefix(
            baseJSON: baseJSON, disabledSites: disabledSites, cosmeticDisabledSites: cosmeticDisabledSites,
            knownBaseCount: knownBaseCount, ruleLimit: ruleLimit
        )
        guard finalized.truncatedRuleCount == 0 else {
            return (finalized.ruleCount, finalized.truncatedRuleCount, false, nil, nil, finalized.json.count)
        }
        if Task.isCancelled || isCancelled?() == true { throw CancellationError() }
        let saved = try saveContentBlockerIfChangedWithIdentity(
            jsonRules: finalized.json, groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename,
            containerURL: containerURL, knownRuleCount: finalized.ruleCount,
            sharingBlocksWith: ContentBlockerIncrementalCache.baseRulesFilename(for: targetRulesFilename),
            knownSharedPrefix: finalized.sharedPrefixLength, expectedSiblingStamp: expectedBaseStamp, computeDigest: computeDigest
        )
        return (finalized.ruleCount, 0, saved.result.outputChanged, saved.outputIdentity, saved.outputDigest, finalized.json.count)
    }

    private static func targetSourceRuleProvenanceFilename(for targetRulesFilename: String) -> String {
        "\(targetRulesFilename).source-rule-provenance.json"
    }

    private static func loadTargetSourceRuleProvenance(
        targetRulesFilename: String,
        inputSignature: String,
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) -> [UUID: Int] {
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else { return [:] }
        let url = containerURL.appendingPathComponent(
            targetSourceRuleProvenanceFilename(for: targetRulesFilename)
        )
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(StoredTargetSourceRuleProvenance.self, from: data),
              stored.schemaVersion == 1, stored.inputSignature == inputSignature
        else { return [:] }
        return stored.decodedCounts
    }

    private static func saveTargetSourceRuleProvenance(
        _ counts: [UUID: Int],
        targetRulesFilename: String,
        inputSignature: String,
        groupIdentifier: String,
        containerURL: URL? = nil
    ) {
        let stored = StoredTargetSourceRuleProvenance(admittedSourceRuleCountsByFilterID: counts, inputSignature: inputSignature)
        let filename = targetSourceRuleProvenanceFilename(for: targetRulesFilename)
        if let dir = containerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier),
           let existingData = try? Data(contentsOf: dir.appendingPathComponent(filename)),
           let existing = try? JSONDecoder().decode(StoredTargetSourceRuleProvenance.self, from: existingData),
           existing == stored {
            return
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? saveBlockerListFile(
            contents: String(decoding: data, as: UTF8.self),
            groupIdentifier: groupIdentifier,
            filename: filename,
            containerURL: containerURL
        )
    }

    private static let incompleteRebuildMarkerFilename = ".content-blocker-rebuild-incomplete"

    static func hasIncompleteRebuild(groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) -> Bool {
        guard let dir = explicitContainerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(incompleteRebuildMarkerFilename).path)
    }

    static func setIncompleteRebuild(_ incomplete: Bool, groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) {
        guard let dir = explicitContainerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else { return }
        let url = dir.appendingPathComponent(incompleteRebuildMarkerFilename)
        if incomplete {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func memoizedRedirectCarveOuts(containerURL: URL) -> String {
        CompilationScope.reading("wbe-carveouts|\(containerURL.path)") {
            RemoveParamDNRRuleGenerator.savedRedirectCarveOuts(containerURL: containerURL)
        }
    }

    private static func plannedCosmeticSites(groupIdentifier: String) -> CosmeticFilteringPreference.Sites {
        CompilationScope.reading("cosmetic-sites|\(groupIdentifier)") {
            CosmeticFilteringPreference.effectiveSites(groupIdentifier: groupIdentifier)
        }
    }

    /// Compiles rules for a specific content blocker target or reuses cached compilation results if available.
    public static func compileTargetRules(
        filters: [FilterList],
        orderedSelectedFilters: [FilterList],
        targetInfo: ContentBlockerTargetInfo,
        allTargets: [ContentBlockerTargetInfo],
        disabledSites: [String],
        extraRulesText: String?,
        groupIdentifier: String,
        containerURL: URL? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> ContentBlockerTargetOutcome {
        // Outside an Apply nothing else drops the parsed lists, so this compile
        // gets a scope of its own; its deinit drops them once the plan is gone.
        if CompilationScope.current == nil {
            return try CompilationScope.$current.withValue(CompilationScope()) {
                try compileTargetRules(
                    filters: filters, orderedSelectedFilters: orderedSelectedFilters, targetInfo: targetInfo,
                    allTargets: allTargets, disabledSites: disabledSites, extraRulesText: extraRulesText,
                    groupIdentifier: groupIdentifier, containerURL: containerURL, isCancelled: isCancelled
                )
            }
        }
        if Task.isCancelled || isCancelled?() == true {
            throw CancellationError()
        }
        // Use a stable ID order so updating one list does not shift indices or #681 ownership.
        let orderedSelectedFilters = ContentBlockerMappingService.orderedForCompilation(orderedSelectedFilters)
        let filters = ContentBlockerIncrementalCache.canonicalFilterOrder(filters)
        let rulesFilename = targetInfo.rulesFilename
        let cosmeticSites = plannedCosmeticSites(groupIdentifier: groupIdentifier)
        // Every selected list can change cross-slot ownership or exception
        // context, even without affinity. Include all of them in cache identity.
        let assignedIDs = Set(filters.map(\.id))
        let affinityContributors = orderedSelectedFilters.filter {
            !assignedIDs.contains($0.id)
        }
        let signatureContainer = containerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
        let carveOuts = signatureContainer.map { memoizedRedirectCarveOuts(containerURL: $0) } ?? ""
        // Built-in compatibility rules are compiled into every blocker too.
        let signatureExtras = compatibilityRulesFingerprintHex + "\n" + (extraRulesText ?? "") + "\n" + carveOuts + "\n"
            + allTargets.map { "\($0.bundleIdentifier):\($0.slot)" }.joined(separator: "|")
        let currentSignature = ContentBlockerIncrementalCache.computeInputSignature(
            filters: filters,
            affinityContributors: affinityContributors,
            groupIdentifier: groupIdentifier,
            extraRulesText: signatureExtras,
            cosmeticSites: cosmeticSites,
            containerURL: containerURL
        )
        let storedSignature = ContentBlockerIncrementalCache.loadInputSignature(
            targetRulesFilename: rulesFilename,
            groupIdentifier: groupIdentifier,
            containerURL: containerURL
        )

        var hasCachedBase = ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(
            targetRulesFilename: rulesFilename,
            groupIdentifier: groupIdentifier,
            containerURL: containerURL
        )
        // Reuses the blocker's last base output, with disabled sites applied
        // again; `provenanceSignature` is the signature its counts were saved under.
        func reuseCachedBase(provenanceSignature: String) throws -> ContentBlockerTargetOutcome {
            let fastUpdate = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                groupIdentifier: groupIdentifier,
                targetRulesFilename: rulesFilename,
                disabledSites: disabledSites,
                containerURL: containerURL,
                allowTruncation: true
            )
            return ContentBlockerTargetOutcome(
                safariRulesCount: fastUpdate.safariRulesCount,
                truncatedRuleCount: fastUpdate.truncatedRuleCount,
                advancedRulesText: fastUpdate.advancedRulesText,
                reusedCachedBase: true,
                outputChanged: fastUpdate.outputChanged,
                admittedSourceRuleCountsByFilterID: loadTargetSourceRuleProvenance(
                    targetRulesFilename: rulesFilename,
                    inputSignature: provenanceSignature,
                    groupIdentifier: groupIdentifier,
                    containerURL: containerURL
                )
            )
        }
        if let currentSignature, currentSignature == storedSignature, hasCachedBase {
            do {
                return try reuseCachedBase(provenanceSignature: currentSignature)
            } catch where !(error is CancellationError) {
                hasCachedBase = false
            }
        }

        guard let containerURL = containerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let inputs = try enginePlanInputs(
            filters: filters, orderedSelectedFilters: orderedSelectedFilters, targetInfo: targetInfo,
            allTargets: allTargets, disabledSites: disabledSites, extraRulesText: extraRulesText, cosmeticSites: cosmeticSites, containerURL: containerURL
        )
        let (plan, targetIndex, extrasJSON) = (inputs.plan, inputs.targetIndex, inputs.extrasJSON)
        // Every blocker is refused when the selection does not fit, so none is
        // saved. On iOS the ones over the byte budget report their size, so the
        // apply sheet can name them and suggest lists to turn off.
        if let capacity = plan.capacity {
            #if os(iOS)
            let bytes = capacity.slots[targetIndex].bytes
            if bytes > capacity.bytes {
                throw ContentBlockerSizeLimitError(byteCount: bytes, limit: safariContentBlockerJSONSizeLimit)
            }
            #endif
            throw WBEngine.EngineError(errorDescription: plan.capacityMessage)
        }
        if Task.isCancelled || isCancelled?() == true { throw CancellationError() }
        let fingerprintIdentity = "|\(SafariVersionDetection.compilerIdentity)"
        let fingerprintFilename = planFingerprintFilename(for: rulesFilename)
        // Another blocker's list changed but nothing this blocker compiles did:
        // the saved output is still current, which the engine tells from the
        // fingerprint saved with it.
        let reuse = currentSignature.flatMap { current in
            storedSignature.flatMap { stored in hasCachedBase ? (current: current, stored: stored) : nil }
        }
        let knownFingerprint = reuse.flatMap { _ in
            savedPlanFingerprint(rulesFilename: rulesFilename, containerURL: containerURL)
        }
        let compiled: WBEngine.Compiled
        let scopeCancellation = CompilationScope.current?.cancellation
        if let fresh = try plan.compileTarget(targetIndex, extras: extrasJSON, knownFingerprint: knownFingerprint, cancellation: scopeCancellation) {
            compiled = fresh
        } else {
            guard let reuse else { preconditionFailure("the engine matches a fingerprint only when one was known") }
            do {
                let outcome = try reuseCachedBase(provenanceSignature: reuse.stored)
                if outcome.truncatedRuleCount == 0 {
                    if let planExtrasJSON = inputs.planExtrasJSON,
                       savedFingerprint(filename: packFingerprintFilename(for: rulesFilename), containerURL: containerURL) == nil,
                       let packFingerprint = try? plan.targetFingerprint(targetIndex, extras: planExtrasJSON) {
                        try? saveBlockerListFile(contents: String(packFingerprint) + fingerprintIdentity,
                            groupIdentifier: groupIdentifier, filename: packFingerprintFilename(for: rulesFilename),
                            containerURL: containerURL)
                    }
                    ContentBlockerIncrementalCache.saveInputSignature(reuse.current, targetRulesFilename: rulesFilename,
                        groupIdentifier: groupIdentifier, containerURL: containerURL)
                    saveTargetSourceRuleProvenance(outcome.admittedSourceRuleCountsByFilterID, targetRulesFilename: rulesFilename,
                        inputSignature: reuse.current, groupIdentifier: groupIdentifier, containerURL: containerURL)
                }
                return outcome
            } catch where !(error is CancellationError) {
                guard let rebuilt = try plan.compileTarget(targetIndex, extras: extrasJSON, knownFingerprint: nil, cancellation: scopeCancellation) else {
                    preconditionFailure("the engine must compile when knownFingerprint is nil")
                }
                compiled = rebuilt
            }
        }
        if Task.isCancelled || isCancelled?() == true { throw CancellationError() }
        let isInert = compiled.stats.nativeRules == 0
        let baseJSON = isInert ? Data(inertContentBlockerRulesJSON.utf8) : compiled.safariRulesJSON
        let baseCount = isInert ? inertContentBlockerRuleCount : compiled.stats.nativeRules
        let advanced = compiled.runtimeRules.isEmpty ? nil : compiled.runtimeRules
        let admitted = Dictionary(uniqueKeysWithValues: (compiled.stats.admitted ?? [:]).compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
        let baseFilename = ContentBlockerIncrementalCache.baseRulesFilename(for: rulesFilename)
        let finalized: (json: Data, ruleCount: Int, truncatedRuleCount: Int, sharedPrefixLength: Int?) = isInert
            ? (json: baseJSON, ruleCount: 0, truncatedRuleCount: 0, sharedPrefixLength: baseJSON.count)
            : finalizeContentBlockerJSONWithPrefix(
                baseJSON: baseJSON,
                disabledSites: disabledSites,
                knownBaseCount: baseCount
            )
        let outputChanged: Bool
        if finalized.truncatedRuleCount == 0 {
            #if os(iOS)
            try validateContentBlockerSize(finalized.json.count)
            #endif
            if Task.isCancelled || isCancelled?() == true { throw CancellationError() }
            // Invalidate old fingerprints and input signature before replacing base.json so an
            // interrupted save can never leave the new base paired with the previous signature.
            let packFingerprintFilename = Self.packFingerprintFilename(for: rulesFilename)
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(fingerprintFilename))
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(packFingerprintFilename))
            ContentBlockerIncrementalCache.removeInputSignature(
                targetRulesFilename: rulesFilename,
                groupIdentifier: groupIdentifier,
                containerURL: containerURL
            )
            let savedBase = try saveContentBlockerIfChangedWithIdentity(
                jsonRules: baseJSON,
                groupIdentifier: groupIdentifier,
                targetRulesFilename: baseFilename,
                containerURL: containerURL,
                knownRuleCount: baseCount
            )
            try saveBlockerListFile(contents: String(baseCount), groupIdentifier: groupIdentifier, filename: "\(baseFilename).count", containerURL: containerURL)
            try saveBlockerListFile(contents: advanced ?? "", groupIdentifier: groupIdentifier, filename: ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: rulesFilename), containerURL: containerURL)
            try saveBlockerListFile(contents: SafariVersionDetection.compilerIdentity, groupIdentifier: groupIdentifier, filename: ContentBlockerIncrementalCache.baseCompilerFilename(for: rulesFilename), containerURL: containerURL)
            let savedOutput = try saveContentBlockerIfChangedWithIdentity(
                jsonRules: finalized.json,
                groupIdentifier: groupIdentifier,
                targetRulesFilename: rulesFilename,
                containerURL: containerURL,
                knownRuleCount: isInert ? inertContentBlockerRuleCount : finalized.ruleCount,
                sharingBlocksWith: baseFilename,
                knownSharedPrefix: finalized.sharedPrefixLength,
                expectedSiblingStamp: savedBase.outputIdentity,
                computeDigest: true
            )
            outputChanged = savedOutput.result.outputChanged
            if let fingerprint = compiled.stats.fingerprint {
                // Lets the next plan's packing take this output's size as
                // saved instead of compiling the blocker without its own rules.
                if let planExtrasJSON = inputs.planExtrasJSON {
                    let packFingerprint = try plan.targetFingerprint(targetIndex, extras: planExtrasJSON)
                    try saveBlockerListFile(contents: String(packFingerprint) + fingerprintIdentity, groupIdentifier: groupIdentifier,
                        filename: packFingerprintFilename, containerURL: containerURL)
                }
                try saveBlockerListFile(contents: fingerprint + fingerprintIdentity, groupIdentifier: groupIdentifier,
                    filename: fingerprintFilename, containerURL: containerURL)
            }
            if let outputDigest = savedOutput.outputDigest {
                savePublishedOutputState(
                    targetRulesFilename: rulesFilename,
                    containerURL: containerURL,
                    baseURL: containerURL.appendingPathComponent(baseFilename),
                    outputURL: containerURL.appendingPathComponent(rulesFilename),
                    expectedBaseIdentity: savedBase.outputIdentity,
                    expectedOutputIdentity: savedOutput.outputIdentity,
                    disabledSitesDigest: disabledSitesDigest(disabledSites),
                    baseRuleCount: baseCount,
                    finalRuleCount: finalized.ruleCount,
                    outputDigest: outputDigest,
                    elementHidingCount: RuleText.count(of: "\"css-display-none\"", in: baseJSON),
                    jsonBytes: finalized.json.count,
                    runtimeRuleCount: RuleText.nonEmptyLineCount(in: advanced ?? "")
                )
            }
        } else {
            outputChanged = false
            try? FileManager.default.removeItem(
                at: publishedOutputStateURL(targetRulesFilename: rulesFilename, containerURL: containerURL)
            )
        }
        let conversion = (safariRulesCount: finalized.ruleCount, truncatedRuleCount: finalized.truncatedRuleCount,
                          advancedRulesText: advanced, outputChanged: outputChanged,
                          admittedSourceRuleCountsByFilterID: admitted)

        if let currentSignature, conversion.truncatedRuleCount == 0 {
            ContentBlockerIncrementalCache.saveInputSignature(
                currentSignature,
                targetRulesFilename: rulesFilename,
                groupIdentifier: groupIdentifier,
                containerURL: containerURL
            )
            saveTargetSourceRuleProvenance(
                conversion.admittedSourceRuleCountsByFilterID,
                targetRulesFilename: rulesFilename,
                inputSignature: currentSignature,
                groupIdentifier: groupIdentifier,
                containerURL: containerURL
            )
        }

        return ContentBlockerTargetOutcome(
            safariRulesCount: conversion.safariRulesCount,
            truncatedRuleCount: conversion.truncatedRuleCount,
            advancedRulesText: conversion.advancedRulesText,
            reusedCachedBase: false,
            outputChanged: conversion.outputChanged,
            admittedSourceRuleCountsByFilterID: conversion.admittedSourceRuleCountsByFilterID
        )
    }


    /// Fast update for disabled sites changes only - skips SafariConverterLib conversion
    /// Reads existing JSON files and re-injects ignore rules without full conversion
    ///
    /// - Parameters:
    ///   - groupIdentifier: Group ID to use for the shared container
    ///   - targetRulesFilename: Target filename for the rules file
    ///   - disabledSites: Sites where wBlock is disabled (ignore rules are injected for these).
    /// - Returns: A tuple containing the number of Safari content blocker rules and advanced rules text
    public static func fastUpdateDisabledSites(
        groupIdentifier: String, targetRulesFilename: String, disabledSites: [String],
        containerURL: URL? = nil, includeAdvancedRules: Bool = true
    ) throws -> (safariRulesCount: Int, advancedRulesText: String?) {
        let r = try fastUpdateDisabledSitesWithOutputChange(
            groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename, disabledSites: disabledSites,
            containerURL: containerURL, allowTruncation: false, includeAdvancedRules: includeAdvancedRules
        )
        return (r.safariRulesCount, r.advancedRulesText)
    }

    private static func loadCachedAdvancedRulesText(targetRulesFilename: String, containerURL: URL) throws -> String? {
        let url = containerURL.appendingPathComponent(ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: targetRulesFilename))
        let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func fastUpdateDisabledSitesWithOutputChange(
        groupIdentifier: String,
        targetRulesFilename: String,
        disabledSites: [String],
        cosmeticDisabledSites: [String]? = nil,
        containerURL explicitContainerURL: URL? = nil,
        allowTruncation: Bool = false,
        includeAdvancedRules: Bool = true
    ) throws -> (safariRulesCount: Int, truncatedRuleCount: Int, advancedRulesText: String?, outputChanged: Bool) {
        let sitesToUse = disabledSites
        let cosmeticSitesToUse = cosmeticDisabledSites
            ?? CosmeticFilteringPreference.currentFastPathDisabledSites(groupIdentifier: groupIdentifier)

        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }

        let baseFilename = ContentBlockerIncrementalCache.baseRulesFilename(for: targetRulesFilename)
        let baseURL = containerURL.appendingPathComponent(baseFilename)
        let baseCountURL = containerURL.appendingPathComponent("\(baseFilename).count")
        let outputURL = containerURL.appendingPathComponent(targetRulesFilename)

        guard ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(
            targetRulesFilename: targetRulesFilename,
            groupIdentifier: groupIdentifier,
            containerURL: containerURL
        ),
           let baseCount = (try? String(contentsOf: baseCountURL, encoding: .utf8))
                .flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
           baseCount >= 0
        else {
            // Without a complete cache this path cannot safely preserve advanced
            // rules. The caller must take the full conversion path instead.
            throw CocoaError(.fileReadCorruptFile)
        }

        let sitesDigest = disabledSitesDigest(sitesToUse, cosmeticDisabledSites: cosmeticSitesToUse)
        let currentBaseIdentity = FileStamp.capture(at: baseURL)
        let publishedState = loadPublishedOutputState(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
        let hasVerifiedBaseState = publishedState.map { state in
            state.schema == publishedOutputStateSchema
                && state.compilerIdentity == SafariVersionDetection.compilerIdentity
                && state.baseRuleCount == baseCount
                && currentBaseIdentity.map { state.baseIdentity.matchesContent(of: $0) } == true
        } ?? false
        if let publishedState,
           hasVerifiedBaseState,
           publishedState.ruleLimit == safariContentBlockerRuleLimit,
           publishedState.disabledSitesDigest == sitesDigest,
           let currentOutputIdentity = FileStamp.capture(at: outputURL),
           publishedState.outputIdentity.matchesContent(of: currentOutputIdentity) {
            let advancedRulesText = includeAdvancedRules
                ? try loadCachedAdvancedRulesText(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
                : nil
            return (publishedState.finalRuleCount, 0, advancedRulesText, false)
        }

        let advancedURL = containerURL.appendingPathComponent(ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: targetRulesFilename))
        func resolveAdvancedRulesAndCount() throws -> (text: String?, runtimeRuleCount: Int) {
            let curAdv = FileStamp.capture(at: advancedURL)
            let advMatches = (publishedState?.advancedIdentity == nil && curAdv == nil)
                || (publishedState?.advancedIdentity != nil && curAdv != nil && publishedState!.advancedIdentity!.matchesContent(of: curAdv!))
            let cachedCount = (publishedState?.schema == publishedOutputStateSchema && advMatches)
                ? publishedState?.runtimeRuleCount : nil
            if !includeAdvancedRules, let cachedCount { return (nil, cachedCount) }
            let text = try loadCachedAdvancedRulesText(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
            return (includeAdvancedRules ? text : nil, cachedCount ?? RuleText.nonEmptyLineCount(in: text ?? ""))
        }

        // Preferred path: use cached base JSON (no ignore rules) + cheap string injection.
        guard let mappedBaseIdentity = currentBaseIdentity,
              let baseJSON = try? Data(contentsOf: baseURL, options: .alwaysMapped),
              FileStamp.capture(at: baseURL) == mappedBaseIdentity
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if !hasVerifiedBaseState {
            guard let parsedBaseCount = ContentBlockerRuleArray.count(baseJSON),
                  baseCount == parsedBaseCount
            else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        func publishState(outputIdentity: FileStamp?, finalRuleCount: Int, outputDigest: String, elementHidingCount: Int, jsonBytes: Int, runtimeRuleCount: Int) {
            savePublishedOutputState(
                targetRulesFilename: targetRulesFilename, containerURL: containerURL, baseURL: baseURL, outputURL: outputURL,
                expectedBaseIdentity: mappedBaseIdentity, expectedOutputIdentity: outputIdentity, disabledSitesDigest: sitesDigest,
                baseRuleCount: baseCount, finalRuleCount: finalRuleCount, outputDigest: outputDigest,
                elementHidingCount: elementHidingCount, jsonBytes: jsonBytes, runtimeRuleCount: runtimeRuleCount
            )
        }

        let inertBytes = Data(inertContentBlockerRulesJSON.utf8)
        if baseCount == inertContentBlockerRuleCount && baseJSON.count == inertBytes.count && baseJSON == inertBytes {
            let saved = try saveContentBlockerIfChangedWithIdentity(
                jsonRules: inertBytes, groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename,
                containerURL: containerURL, knownRuleCount: inertContentBlockerRuleCount,
                sharingBlocksWith: baseFilename, knownSharedPrefix: inertBytes.count,
                expectedSiblingStamp: mappedBaseIdentity, computeDigest: true
            )
            let resolvedAdvanced = try resolveAdvancedRulesAndCount()
            if let outputDigest = saved.outputDigest {
                publishState(outputIdentity: saved.outputIdentity, finalRuleCount: 0, outputDigest: outputDigest,
                             elementHidingCount: 0, jsonBytes: inertBytes.count, runtimeRuleCount: resolvedAdvanced.runtimeRuleCount)
            }
            return (0, 0, resolvedAdvanced.text, saved.result.outputChanged)
        }

        let finalized = try finalizeAndSaveContentBlockerResult(
            baseJSON: baseJSON, disabledSites: sitesToUse, cosmeticDisabledSites: cosmeticSitesToUse,
            knownBaseCount: baseCount, groupIdentifier: groupIdentifier, targetRulesFilename: targetRulesFilename,
            containerURL: containerURL, expectedBaseStamp: mappedBaseIdentity, computeDigest: true
        )
        if finalized.truncatedRuleCount > 0 && !allowTruncation {
            throw CocoaError(.fileReadCorruptFile)
        }

        let resolvedAdvanced = try resolveAdvancedRulesAndCount()
        let finalRuleCount = finalized.ruleCount
        if finalized.truncatedRuleCount == 0, let outputDigest = finalized.outputDigest {
            let elementHidingCount = hasVerifiedBaseState
                ? publishedState!.elementHidingCount
                : RuleText.count(of: "\"css-display-none\"", in: baseJSON)
            publishState(outputIdentity: finalized.outputIdentity, finalRuleCount: finalRuleCount, outputDigest: outputDigest,
                         elementHidingCount: elementHidingCount, jsonBytes: finalized.jsonBytes, runtimeRuleCount: resolvedAdvanced.runtimeRuleCount)
        } else {
            try? FileManager.default.removeItem(
                at: publishedOutputStateURL(targetRulesFilename: targetRulesFilename, containerURL: containerURL)
            )
        }

        os_log(.info, "Fast updated %@ with %d rules for %d disabled sites", targetRulesFilename, finalRuleCount, sitesToUse.count)
        return (finalRuleCount, finalized.truncatedRuleCount, resolvedAdvanced.text, finalized.outputChanged)
    }

    struct EnginePlanInputs {
        let plan: WBEngine.Plan
        let targetIndex: Int
        let requestJSON: String
        let fingerprints: [String]
        /// The extras this blocker compiles with.
        let extrasJSON: String
        /// The extras the plan packs by, when this blocker compiles more than
        /// those; nil when it compiles exactly the plan's.
        let planExtrasJSON: String?
    }

    private struct SharedPlanCacheKey: Hashable {
        let compilerIdentity: String
        let containerPath: String
        let filters: [String]
        let targets: [ContentBlockerTargetInfo]
        let disabledSites: [String]
        let cosmeticMarker: String?
        let packMaxConcurrency: Int
        let targetExtrasBySlot: [Int: String]
    }

    private struct BuiltPlanRequest {
        let requestJSON, planRequestJSON, planExtrasJSON, carveOuts: String
        let includeCookieNoticesCompatibility: Bool
        let fingerprints: [String]
        let savedTargets: [SavedTargetBase?]
    }

    private static func slotExtras(for targets: [ContentBlockerTargetInfo], _ extraRulesText: (ContentBlockerTargetInfo) -> String?) -> [Int: String] {
        Dictionary(targets.compactMap { t in extraRulesText(t).flatMap { $0.isEmpty ? nil : (t.slot, $0) } }, uniquingKeysWith: { _, b in b })
    }

    private static func buildPlanRequest(
        filters: [FilterList] = [], orderedSelectedFilters: [FilterList], distribution: ContentBlockerDistribution,
        followsPlan: Bool = true, targetInfo: ContentBlockerTargetInfo? = nil, allTargets: [ContentBlockerTargetInfo],
        disabledSites: [String], cosmeticSites: CosmeticFilteringPreference.Sites, containerURL: URL,
        targetExtrasBySlot: [Int: String], retainParseCache: Bool = false, cachePackOutputs: Bool = true, skipPack: Bool = false
    ) throws -> BuiltPlanRequest {
        let selectedIDs = Set(orderedSelectedFilters.map(\.id))
        let planFilters = followsPlan ? orderedSelectedFilters : orderedSelectedFilters + filters.filter { !selectedIDs.contains($0.id) }
        let available = planFilters.compactMap { filter -> (FilterList, URL)? in
            // Read each list's signature marker and engine input once per CompilationScope so a
            // concurrent download rename cannot split blockers across two different plans.
            _ = ContentBlockerIncrementalCache.localFileFingerprint(for: filter, containerURL: containerURL)
            let engineURL = CompilationScope.reading("list-file|\(containerURL.path)|\(filter.id.uuidString)") {
                ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL)
                    .map { filter.engineInputURL(at: $0) }
            }
            return engineURL.map { (filter, $0) }
        }
        let indexes = Dictionary(uniqueKeysWithValues: available.enumerated().map { ($0.element.0.id, $0.offset) })
        var lists: [[String: Any]] = [], fingerprintEntries: [String] = []
        for (filter, url) in available {
            let fileKey = CompilationScope.reading("list-file-key|\(url.path)") { WBEngine.Plan.fileKey(url.path) }
            var entry: [String: Any] = [
                "id": filter.id.uuidString, "path": url.path, "trusted": filter.isTrustedSource, "blocks_pages": filter.isCustom,
                "scope": ["exclude": FilterListSiteExclusion.normalizedDomains(from: filter.appliedExcludedSites),
                          "only": filter.appliedSelectedSites.map { FilterListSiteExclusion.normalizedDomains(from: $0) } as Any? ?? NSNull()]
            ]
            if let fileKey { entry["cache_key"] = fileKey }
            lists.append(entry); fingerprintEntries.append(fileKey ?? "missing")
        }
        let carveOuts = memoizedRedirectCarveOuts(containerURL: containerURL)
        let includeCookieNoticesCompatibility = includesCookieNoticesCompatibility(in: planFilters)
        let targets: [[String: Any]] = allTargets.map { target in
            let custom = target == targetInfo && !followsPlan
            let targetLists: [[String: Any]] = (custom ? filters : distribution.filtersByTarget[target] ?? []).compactMap { filter in
                guard let index = indexes[filter.id] else { return nil }
                var item: [String: Any] = ["list": index]
                if !custom, let shard = distribution.shardsByTarget[target]?[filter.id] { item["shard"] = [shard.index, shard.count] }
                return item
            }
            var spec: [String: Any] = ["slot": target.slot, "lists": targetLists]
            if let own = targetExtrasBySlot[target.slot], !own.isEmpty {
                spec["extras"] = engineExtrasObjects(
                    ownRules: own,
                    carveOuts: carveOuts,
                    includeCookieNoticesCompatibility: includeCookieNoticesCompatibility
                )
            }
            return spec
        }
        let safari = SafariVersionDetection.current, limits = nativePlanLimits(disabledSites: disabledSites)
        let planExtras = engineExtrasObjects(
            ownRules: "",
            carveOuts: carveOuts,
            includeCookieNoticesCompatibility: includeCookieNoticesCompatibility
        )
        let planExtrasJSON = try serializedEngineExtras(
            ownRules: "",
            carveOuts: carveOuts,
            includeCookieNoticesCompatibility: includeCookieNoticesCompatibility
        )
        #if os(iOS)
        let defaultMax = ProcessInfo.processInfo.physicalMemory <= 4 * 1024 * 1024 * 1024 ? 24 * 1024 * 1024 : 100 * 1024 * 1024
        #else
        let defaultMax = 100 * 1024 * 1024
        #endif
        let request: [String: Any] = [
            "safari": [safari.major, safari.minor], "lists": lists, "targets": targets, "extras": planExtras,
            "cache_pack_outputs_max_bytes": cachePackOutputs ? defaultMax : 0,
            "pack_max_concurrency": CompilationScope.current?.targetCapacity ?? CompilationScope.targetCapacity(interactive: false),
            "retain_parse_cache": retainParseCache, "skip_pack": skipPack,
            "limits": ["rules": followsPlan ? limits.rules : 0, "bytes": limits.bytes],
            "cosmetics": ["exclude": cosmeticSites.excludedSites,
                          "only": cosmeticSites.onlySelectedSites ? (cosmeticSites.selectedSites ?? []) as Any : NSNull(),
                          "generic": cosmeticSites.includesGeneric]
        ]
        let requestJSON = String(decoding: try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]), as: UTF8.self)
        let savedTargets = allTargets.map { savedTargetBase(rulesFilename: $0.rulesFilename, containerURL: containerURL) }
        let knownTargets: [Any] = zip(allTargets, savedTargets).map { target, saved -> Any in
            guard let saved else { return NSNull() }
            let hasOwn = !(targetExtrasBySlot[target.slot] ?? "").isEmpty
            if !hasOwn, saved.includesOwnRules { return NSNull() }
            return ["fingerprint": String(format: "%016llx", hasOwn ? saved.fingerprint : saved.packFingerprint), "rules": saved.rules, "bytes": saved.bytes] as [String: Any]
        }
        let knownJSON = String(decoding: try JSONSerialization.data(withJSONObject: knownTargets), as: UTF8.self)
        let planRequestJSON = String(requestJSON.dropLast()) + ",\"known_targets\":\(knownJSON)}"
        return BuiltPlanRequest(requestJSON: requestJSON, planRequestJSON: planRequestJSON, planExtrasJSON: planExtrasJSON,
                                carveOuts: carveOuts, includeCookieNoticesCompatibility: includeCookieNoticesCompatibility,
                                fingerprints: fingerprintEntries, savedTargets: savedTargets)
    }

    /// The engine plan that builds every blocker for one selection.
    static func enginePlanInputs(
        filters: [FilterList], orderedSelectedFilters: [FilterList], targetInfo: ContentBlockerTargetInfo,
        allTargets: [ContentBlockerTargetInfo], disabledSites: [String], extraRulesText: String?,
        cosmeticSites: CosmeticFilteringPreference.Sites, containerURL: URL
    ) throws -> EnginePlanInputs {
        guard let targetIndex = allTargets.firstIndex(of: targetInfo) else { throw CocoaError(.fileNoSuchFile) }
        let ownRules = extraRulesText ?? "", effectiveExtraRulesBySlot = CompilationScope.current?.extraRulesBySlot ?? [:]
        let cacheKey = SharedPlanCacheKey(
            compilerIdentity: SafariVersionDetection.compilerIdentity, containerPath: containerURL.path,
            filters: orderedSelectedFilters.map {
                "\($0.id.uuidString)|\($0.isTrustedSource)|\($0.sourceRuleCount ?? -1)|\($0.sourceSizeBytes ?? -1)|\(FilterListSiteExclusion.scopeMarker(excluding: $0.appliedExcludedSites, including: $0.appliedSelectedSites))"
            },
            targets: allTargets, disabledSites: disabledSites, cosmeticMarker: cosmeticSites.cacheMarker,
            packMaxConcurrency: CompilationScope.current?.targetCapacity ?? CompilationScope.targetCapacity(interactive: false),
            targetExtrasBySlot: effectiveExtraRulesBySlot
        )
        func buildPlan(distribution: ContentBlockerDistribution, followsPlan: Bool) throws -> (plan: WBEngine.Plan, built: BuiltPlanRequest) {
            let built = try buildPlanRequest(
                filters: filters, orderedSelectedFilters: orderedSelectedFilters, distribution: distribution,
                followsPlan: followsPlan, targetInfo: targetInfo, allTargets: allTargets,
                disabledSites: disabledSites, cosmeticSites: cosmeticSites, containerURL: containerURL,
                targetExtrasBySlot: effectiveExtraRulesBySlot
            )
            let makePlan = { try WBEngine.Plan(requestJSON: built.planRequestJSON, hasFileKeys: true, cancellation: CompilationScope.current?.cancellation) }
            let planKey = "wbe-plan|\(SafariVersionDetection.compilerIdentity)|\(containerURL.path)|\(built.requestJSON)|\(built.fingerprints.joined(separator: "\n"))"
            let plan = try followsPlan ? makePlan() : (CompilationScope.current.map { try $0.memoized(planKey, makePlan) } ?? makePlan())
            return (plan, built)
        }
        let distribution = ContentBlockerMappingService.plan(selectedFilters: orderedSelectedFilters, across: allTargets)
        let followsPlan = Set((distribution.filtersByTarget[targetInfo] ?? []).map(\.id)) == Set(filters.map(\.id))
        let bundle = (followsPlan ? CompilationScope.current : nil) != nil
            ? try CompilationScope.current!.memoized(cacheKey) { try buildPlan(distribution: distribution, followsPlan: true) }
            : try buildPlan(distribution: distribution, followsPlan: followsPlan)
        let extrasJSON = ownRules.isEmpty ? bundle.built.planExtrasJSON : try serializedEngineExtras(
            ownRules: ownRules,
            carveOuts: bundle.built.carveOuts,
            includeCookieNoticesCompatibility: bundle.built.includeCookieNoticesCompatibility
        )
        return EnginePlanInputs(
            plan: bundle.plan, targetIndex: targetIndex, requestJSON: bundle.built.requestJSON, fingerprints: bundle.built.fingerprints,
            extrasJSON: extrasJSON, planExtrasJSON: ownRules == (effectiveExtraRulesBySlot[targetInfo.slot] ?? "") ? nil : bundle.built.planExtrasJSON
        )
    }

    static func planFingerprintFilename(for rulesFilename: String) -> String {
        "\(ContentBlockerIncrementalCache.baseRulesFilename(for: rulesFilename)).plan-fingerprint"
    }

    /// Saved beside the plan fingerprint only for a blocker compiled with rules
    /// of its own: its fingerprint under the plan's extras, which `pack` measures by.
    static func packFingerprintFilename(for rulesFilename: String) -> String {
        "\(ContentBlockerIncrementalCache.baseRulesFilename(for: rulesFilename)).pack-fingerprint"
    }

    /// The plan fingerprint a blocker's saved output was built with. The file holds it
    /// with the compiler identity appended, so output from another compiler never matches.
    static func savedPlanFingerprint(rulesFilename: String, containerURL: URL) -> UInt64? {
        savedFingerprint(filename: planFingerprintFilename(for: rulesFilename), containerURL: containerURL)
    }

    private static func savedFingerprint(filename: String, containerURL: URL) -> UInt64? {
        let identity = "|\(SafariVersionDetection.compilerIdentity)"
        let fileURL = containerURL.appendingPathComponent(filename)
        guard let saved = try? String(contentsOf: fileURL, encoding: .utf8), saved.hasSuffix(identity) else {
            return nil
        }
        return UInt64(saved.dropLast(identity.count))
    }

    /// A blocker's saved base output: its plan fingerprint, rule count, and JSON size.
    struct SavedTargetBase {
        let fingerprint: UInt64
        /// The fingerprint `pack` gives this output. It differs from `fingerprint`
        /// only for a blocker compiled with rules of its own, which the plan packs without.
        let packFingerprint: UInt64
        /// True when the saved output includes per-target rules absent from the plan's extras.
        let includesOwnRules: Bool
        let rules: Int
        let bytes: Int
    }

    static func savedTargetBase(rulesFilename: String, containerURL: URL) -> SavedTargetBase? {
        guard let fingerprint = savedPlanFingerprint(rulesFilename: rulesFilename, containerURL: containerURL) else { return nil }
        let separatePackFingerprint = savedFingerprint(filename: packFingerprintFilename(for: rulesFilename), containerURL: containerURL)
        let baseFilename = ContentBlockerIncrementalCache.baseRulesFilename(for: rulesFilename)
        guard let countText = try? String(contentsOf: containerURL.appendingPathComponent("\(baseFilename).count"), encoding: .utf8),
              let rules = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let bytes = (try? FileManager.default.attributesOfItem(atPath: containerURL.appendingPathComponent(baseFilename).path))?[.size] as? Int
        else { return nil }
        return SavedTargetBase(fingerprint: fingerprint, packFingerprint: separatePackFingerprint ?? fingerprint,
                               includesOwnRules: separatePackFingerprint != nil, rules: rules, bytes: bytes)
    }

    /// What a rebuild of `allTargets` would change, judged by each blocker's plan
    /// fingerprint against the one saved with its output. Compiles nothing.
    public struct TargetRebuildScan: Sendable {
        /// Indices into `allTargets` whose saved output no longer matches the selection.
        public let dirtyIndices: [Int]
        /// Rule count of each blocker's saved output, nil where none was saved.
        public let savedRuleCounts: [Int?]
        /// False when the selection exceeds a limit, which a compile would refuse.
        public let fitsLimits: Bool
    }

    public static func targetRebuildScan(
        orderedSelectedFilters: [FilterList],
        allTargets: [ContentBlockerTargetInfo],
        disabledSites: [String],
        extraRulesText: (ContentBlockerTargetInfo) -> String?,
        groupIdentifier: String,
        containerURL: URL
    ) throws -> TargetRebuildScan {
        try withLocalCompilationScope {
            let ordered = ContentBlockerMappingService.orderedForCompilation(orderedSelectedFilters)
            let extrasBySlot = slotExtras(for: allTargets, extraRulesText)
            let built = try buildPlanRequest(
                orderedSelectedFilters: ordered, distribution: ContentBlockerMappingService.plan(selectedFilters: ordered, across: allTargets),
                allTargets: allTargets, disabledSites: disabledSites,
                cosmeticSites: plannedCosmeticSites(groupIdentifier: groupIdentifier),
                containerURL: containerURL, targetExtrasBySlot: extrasBySlot, cachePackOutputs: false, skipPack: true
            )
            let plan = try WBEngine.Plan(requestJSON: built.planRequestJSON, hasFileKeys: true, cancellation: CompilationScope.current?.cancellation)
            let dirty = try allTargets.indices.filter { i in
                let own = extrasBySlot[allTargets[i].slot] ?? ""
                let extras = own.isEmpty ? built.planExtrasJSON : try serializedEngineExtras(
                    ownRules: own,
                    carveOuts: built.carveOuts,
                    includeCookieNoticesCompatibility: built.includeCookieNoticesCompatibility
                )
                return built.savedTargets[i]?.fingerprint != (try plan.targetFingerprint(i, extras: extras))
            }
            return TargetRebuildScan(dirtyIndices: dirty, savedRuleCounts: built.savedTargets.map { $0?.rules }, fitsLimits: plan.capacity == nil)
        }
    }

    /// What the blockers would come to with one list turned off.
    public struct ListRemovalPreview: Sendable, Equatable {
        public let filterID: UUID
        public let name: String
        /// The biggest blocker's JSON size and rule count, measured after the
        /// lists are packed again without this one.
        public let largestBytes: Int
        public let largestRules: Int
        public let fits: Bool
    }

    /// Shares one `CompilationScope` across multiple sequential engine calls
    /// (such as `measureListSizes` followed by `previewListRemovals`) so the
    /// parse cache stays warm on iOS.
    public static func withCompilationScope<T>(_ body: () async throws -> T) async rethrows -> T {
        if CompilationScope.current != nil { return try await body() }
        let scope = CompilationScope()
        return try await withTaskCancellationHandler { try await CompilationScope.$current.withValue(scope, operation: body) } onCancel: { scope.cancel() }
    }

    private static func withLocalCompilationScope<T>(_ body: () throws -> T) rethrows -> T {
        CompilationScope.current != nil ? try body() : try CompilationScope.$current.withValue(CompilationScope(), operation: body)
    }

    private static func engineExtrasObjects(
        ownRules: String,
        carveOuts: String,
        includeCookieNoticesCompatibility: Bool = false
    ) -> [[String: Any]] {
        let compatibilityRules = includeCookieNoticesCompatibility
            ? "\(embeddedCompatibilityRules)\n\(cookieNoticesCompatibilityRules)"
            : embeddedCompatibilityRules
        // Own rules are Element Zapper hides from page messages/sync/backups, never trusted scriptlets.
        return [["text": compatibilityRules, "trusted": true, "every_blocker": true], ["text": ownRules, "trusted": false], ["text": carveOuts, "trusted": false]]
    }

    private static func serializedEngineExtras(
        ownRules: String,
        carveOuts: String,
        includeCookieNoticesCompatibility: Bool = false
    ) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: engineExtrasObjects(
            ownRules: ownRules,
            carveOuts: carveOuts,
            includeCookieNoticesCompatibility: includeCookieNoticesCompatibility
        )), as: UTF8.self)
    }

    /// Measures every blocker for `selectedFilters` via `Plan` packing and returns
    /// each one's final JSON size and rule count, untruncated. Nothing is written.
    static func measureBlockers(
        selectedFilters: [FilterList], targets: [ContentBlockerTargetInfo], disabledSites: [String],
        extraRulesText: (ContentBlockerTargetInfo) -> String?, groupIdentifier: String, containerURL: URL, isCancelled: () -> Bool
    ) throws -> [(bytes: Int, rules: Int)] {
        guard !targets.isEmpty else { return [] }
        if isCancelled() { throw CancellationError() }
        let ordered = ContentBlockerMappingService.orderedForCompilation(selectedFilters)
        let built = try buildPlanRequest(
            orderedSelectedFilters: ordered, distribution: ContentBlockerMappingService.plan(selectedFilters: ordered, across: targets),
            allTargets: targets, disabledSites: disabledSites,
            cosmeticSites: plannedCosmeticSites(groupIdentifier: groupIdentifier),
            containerURL: containerURL, targetExtrasBySlot: slotExtras(for: targets, extraRulesText), retainParseCache: true, cachePackOutputs: false
        )
        let plan = try WBEngine.Plan(requestJSON: built.planRequestJSON, hasFileKeys: true, cancellation: CompilationScope.current?.cancellation)
        let slots = plan.capacity?.slots ?? plan.measuredSlots
        guard slots.count == targets.count else { throw CocoaError(.fileReadCorruptFile) }
        let reserved = finalizeContentBlockerJSON(baseJSON: Data("[]".utf8), disabledSites: disabledSites, knownBaseCount: 0, ruleLimit: .max)
        let extraRules = reserved.ruleCount, extraBytes = extraRules == 0 ? 0 : reserved.json.count - 1
        let inert = finalizeContentBlockerJSON(
            baseJSON: Data(inertContentBlockerRulesJSON.utf8), disabledSites: disabledSites, knownBaseCount: inertContentBlockerRuleCount, ruleLimit: .max
        )
        return slots.map { $0.rules == 0 ? (inert.json.count, inert.ruleCount) : ($0.bytes + extraBytes, $0.rules + extraRules) }
    }

    /// Each candidate's own size: what it adds when it is the only list on,
    /// over blockers holding just the built-in rules. Reported as it goes.
    public static func measureListSizes(
        candidates: [FilterList], targets: [ContentBlockerTargetInfo], disabledSites: [String],
        groupIdentifier: String, isCancelled: @escaping () -> Bool, onSize: (_ filterID: UUID, _ bytes: Int, _ rules: Int) -> Void
    ) {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else { return }
        withLocalCompilationScope {
            func measure(_ selection: [FilterList]) -> (bytes: Int, rules: Int)? {
                guard let sizes = try? measureBlockers(
                    selectedFilters: selection, targets: targets, disabledSites: disabledSites,
                    extraRulesText: { _ in nil }, groupIdentifier: groupIdentifier, containerURL: containerURL, isCancelled: isCancelled
                ) else { return nil }
                return (sizes.map(\.bytes).reduce(0, +), sizes.map(\.rules).reduce(0, +))
            }
            guard let empty = measure([]) else { return }
            for candidate in candidates where !isCancelled() {
                if let alone = measure([candidate]) { onSize(candidate.id, max(0, alone.bytes - empty.bytes), max(0, alone.rules - empty.rules)) }
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    /// For each candidate, packs the selection again without it and builds
    /// every blocker, so each preview is what applying that change would give.
    /// Reported as it goes, until done or cancelled.
    public static func previewListRemovals(
        candidates: [FilterList], selectedFilters: [FilterList], targets: [ContentBlockerTargetInfo], disabledSites: [String],
        extraRulesText: @escaping (ContentBlockerTargetInfo) -> String?, groupIdentifier: String,
        isCancelled: @escaping () -> Bool, onPreview: (ListRemovalPreview) -> Void
    ) {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else { return }
        withLocalCompilationScope {
            for candidate in candidates where !isCancelled() {
                guard let sizes = try? measureBlockers(
                    selectedFilters: selectedFilters.filter { $0.id != candidate.id }, targets: targets, disabledSites: disabledSites,
                    extraRulesText: extraRulesText, groupIdentifier: groupIdentifier, containerURL: containerURL, isCancelled: isCancelled
                ) else { continue }
                let bytes = sizes.map(\.bytes).max() ?? 0, rules = sizes.map(\.rules).max() ?? 0
                #if os(iOS)
                let fitsBytes = bytes <= safariContentBlockerJSONSizeLimit
                #else
                let fitsBytes = true
                #endif
                onPreview(ListRemovalPreview(filterID: candidate.id, name: candidate.name, largestBytes: bytes, largestRules: rules,
                                             fits: fitsBytes && rules <= safariContentBlockerRuleLimit))
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    /// Applies disabled-site ignore rules without exceeding Safari's per-extension limit.
    public static func finalizeContentBlockerJSON(
        baseJSON: Data, disabledSites: [String], cosmeticDisabledSites: [String] = [],
        knownBaseCount: Int? = nil, ruleLimit: Int = safariContentBlockerRuleLimit
    ) -> (json: Data, ruleCount: Int, truncatedRuleCount: Int) {
        let f = finalizeContentBlockerJSONWithPrefix(
            baseJSON: baseJSON, disabledSites: disabledSites, cosmeticDisabledSites: cosmeticDisabledSites,
            knownBaseCount: knownBaseCount, ruleLimit: ruleLimit
        )
        return (f.json, f.ruleCount, f.truncatedRuleCount)
    }

    private static func finalizeContentBlockerJSONWithPrefix(
        baseJSON: Data,
        disabledSites: [String],
        cosmeticDisabledSites: [String] = [],
        knownBaseCount: Int? = nil,
        ruleLimit: Int = safariContentBlockerRuleLimit
    ) -> (json: Data, ruleCount: Int, truncatedRuleCount: Int, sharedPrefixLength: Int?) {
        let limit = max(ruleLimit, 0)
        let sites = DisabledSitesNormalizer.normalizedDomains(from: disabledSites)
        let siteRules = Array(batchedIgnoreRuleJSONStrings(for: sites, documentOnly: false).prefix(limit))
        let candidateCosmetic = FilterListSiteExclusion.normalizedDomains(from: cosmeticDisabledSites)
            .filter { !CosmeticFilteringPreference.matchesHost($0, entries: sites) }
        let cosmeticPrefixEnd = candidateCosmetic.isEmpty
            ? nil
            : ContentBlockerRuleArray.leadingCssDisplayNoneEnd(baseJSON)
        let cosmeticRules = cosmeticPrefixEnd != nil
            ? Array(batchedIgnoreRuleJSONStrings(for: candidateCosmetic, documentOnly: true).prefix(max(limit - siteRules.count, 0)))
            : []
        let injectedCount = siteRules.count + cosmeticRules.count
        let baseCount = knownBaseCount ?? ContentBlockerRuleArray.count(baseJSON) ?? 0

        func injectAll(into json: Data, knownCosmeticPrefixEnd: Int?, isBaseBytes: Bool) -> (json: Data, actualInjected: Int, sharedPrefix: Int?) {
            let prefixEnd = cosmeticRules.isEmpty ? nil : (knownCosmeticPrefixEnd ?? ContentBlockerRuleArray.leadingCssDisplayNoneEnd(json))
            let withCosmetic: Data
            let cosmeticInserted: Int
            if let prefixEnd, !cosmeticRules.isEmpty {
                withCosmetic = injectCosmeticIgnoreRules(into: json, rules: cosmeticRules, prefixEnd: prefixEnd)
                cosmeticInserted = cosmeticRules.count
            } else {
                withCosmetic = json
                cosmeticInserted = 0
            }
            let appended = injectIgnoreRulesForDisabledSites(json: withCosmetic, rules: siteRules)
            let sharedPrefix: Int?
            if !isBaseBytes {
                sharedPrefix = nil
            } else if cosmeticInserted > 0 {
                sharedPrefix = prefixEnd
            } else {
                sharedPrefix = appended.sharedPrefix
            }
            return (appended.json, cosmeticInserted + siteRules.count, sharedPrefix)
        }

        guard injectedCount > 0 else {
            if baseCount <= limit {
                return (baseJSON, baseCount, 0, baseJSON.count)
            }
            if let truncated = ContentBlockerRuleArray.truncated(baseJSON, to: limit) {
                return (truncated.json, truncated.ruleCount, max(0, baseCount - truncated.ruleCount), nil)
            }
            return (baseJSON, min(baseCount, limit), max(0, baseCount - limit), nil)
        }

        if baseCount + injectedCount <= limit {
            let applied = injectAll(into: baseJSON, knownCosmeticPrefixEnd: cosmeticPrefixEnd, isBaseBytes: true)
            return (applied.json, baseCount + applied.actualInjected, 0, applied.sharedPrefix)
        }

        let maxBase = max(limit - injectedCount, 0)
        guard let truncated = ContentBlockerRuleArray.truncated(baseJSON, to: maxBase) else {
            if baseCount <= maxBase {
                let applied = injectAll(into: baseJSON, knownCosmeticPrefixEnd: cosmeticPrefixEnd, isBaseBytes: true)
                return (applied.json, baseCount + applied.actualInjected, 0, applied.sharedPrefix)
            }
            return (baseJSON, min(baseCount, limit), max(0, baseCount - maxBase), nil)
        }

        let applied = injectAll(into: truncated.json, knownCosmeticPrefixEnd: nil, isBaseBytes: false)
        return (
            applied.json,
            truncated.ruleCount + applied.actualInjected,
            max(0, baseCount - truncated.ruleCount),
            nil
        )
    }

    private static func escapeForJSONString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Saves the blocker list file contents to the shared directory specified by the group identifier.
    ///
    /// - Parameters:
    ///   - contents: String content to write to the blocker list file.
    ///   - groupIdentifier: App group identifier for accessing the shared container.
    private static func saveBlockerListFile(
        contents: String,
        groupIdentifier: String,
        filename: String,
        containerURL explicitContainerURL: URL? = nil
    ) throws {
        guard
            let appGroupURL = explicitContainerURL ?? FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: groupIdentifier
            )
        else {
            throw CocoaError(.fileNoSuchFile)
        }

        let sharedFileURL = appGroupURL.appendingPathComponent(filename)
        try FilterArtifactStorage.write(Data(contents.utf8), to: sharedFileURL)
        os_log(.info, "Successfully saved rules to %@", sharedFileURL.path)
    }

    /// Batches all site exclusions (plain hosts and `name.*`) into one host-anchored
    /// `if-top-url` rule so N disabled sites consume at most 1 Safari rule slot and never
    /// match query strings the way WebKit's unanchored `if-domain` does.
    private static func batchedIgnoreRuleJSONStrings(
        for sites: [String],
        documentOnly: Bool
    ) -> [String] {
        let topURLPatterns = sites.compactMap { site -> String? in
            let trimmed = site.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return "\"\(escapeForJSONString(FilterListSiteExclusion.topURLPattern(trimmed)))\""
        }
        guard !topURLPatterns.isEmpty else { return [] }
        let resourceType = documentOnly ? "\"resource-type\":[\"document\"]," : ""
        return ["{\"action\":{\"type\":\"ignore-previous-rules\"},\"trigger\":{\"url-filter\":\".*\",\(resourceType)\"if-top-url\":[\(topURLPatterns.joined(separator: ","))]}}"]
    }

    /// Inserts cosmetic-only `ignore-previous-rules` right after the leading
    /// `css-display-none` section (`Tier::GenericHide` through `Tier::SpecificHide`)
    /// so network rules that follow stay active on those sites.
    private static func injectCosmeticIgnoreRules(into json: Data, rules: [String], prefixEnd: Int) -> Data {
        let encoded = Data(rules.joined(separator: ",").utf8)
        var result = Data(capacity: json.count + encoded.count + 1)
        result.append(json.prefix(prefixEnd))
        result.append(0x2C)
        result.append(encoded)
        result.append(json.suffix(from: prefixEnd))
        return result
    }

    /// Injects Safari content blocker ignore-previous-rules for disabled sites into existing JSON.
    /// Whitespace around the array is dropped; bytes without an array are returned as they are.
    private static func injectIgnoreRulesForDisabledSites(json: Data, rules: [String]) -> (json: Data, sharedPrefix: Int?) {
        guard !rules.isEmpty else { return (json, json.count) }
        let ignoreRules = Data(rules.joined(separator: ",").utf8)
        return json.withUnsafeBytes { raw -> (Data, Int?) in
            func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
            var start = raw.startIndex
            var end = raw.endIndex
            while start < end, isSpace(raw[start]) { start += 1 }
            while end > start, isSpace(raw[end - 1]) { end -= 1 }
            var open = start
            while open < end, raw[open] != 0x5B { open += 1 }
            var close = end - 1
            while close > open, raw[close] != 0x5D { close -= 1 }
            guard open < end, close > open, raw[close] == 0x5D, let base = raw.baseAddress else { return (json, nil) }

            var result: Data
            let sharedPrefix: Int?
            if raw[(open + 1)..<close].allSatisfy(isSpace) {
                result = Data([0x5B])
                sharedPrefix = nil
            } else {
                result = Data(capacity: (close - start) + ignoreRules.count + 2)
                result.append(base.assumingMemoryBound(to: UInt8.self) + start, count: close - start)
                result.append(0x2C)
                sharedPrefix = start == raw.startIndex ? (close - start) : nil
            }
            result.append(ignoreRules)
            result.append(0x5D)
            return (result, sharedPrefix)
        }
    }

    /// Whether the Scripts extension has a per-page engine to read. An upgrade
    /// from before wBlock 4 has none until its first apply.
    public static func hasPublishedFilterEngine(groupIdentifier: String) -> Bool {
        FilterEngineStore.currentTimestamp(groupIdentifier: groupIdentifier) > 0
    }

    /// Publishes the per-page engine built from the advanced (runtime) rules of
    /// every blocker. Empty rules publish an empty engine.
    public static func publishCombinedFilterEngine(
        combinedAdvancedRules: String,
        groupIdentifier: String
    ) throws {
        try FilterEngineStore.publish(runtimeRules: combinedAdvancedRules, groupIdentifier: groupIdentifier)
        setIncompleteRebuild(false, groupIdentifier: groupIdentifier)
    }
}

public nonisolated enum ContentBlockerChunkedHasher {
    public static let defaultChunkSize = 64 * 1024

    public static func update(with data: Data, hasher: inout SHA256, chunkSize: Int = defaultChunkSize, isCancelled: (() -> Bool)? = nil) throws {
        precondition(chunkSize > 0)
        if isCancelled?() == true { throw CancellationError() }
        var offset = data.startIndex
        while offset < data.endIndex {
            if isCancelled?() == true { throw CancellationError() }
            let end = min(offset + chunkSize, data.endIndex)
            hasher.update(data: data[offset..<end])
            offset = end
        }
    }

    public static func hexDigest(for data: Data, chunkSize: Int = defaultChunkSize, isCancelled: (() -> Bool)? = nil) throws -> String {
        var hasher = SHA256()
        try update(with: data, hasher: &hasher, chunkSize: chunkSize, isCancelled: isCancelled)
        return DigestSupport.hex(hasher.finalize())
    }
}
