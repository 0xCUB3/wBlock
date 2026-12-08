#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TMP="$(mktemp -d)"
touch "$TMP/started"
# Tests open UserDefaults suites with fresh names, and removing a suite's keys
# leaves its plist behind. Thousands of those left cfprefsd refusing every new
# domain, so drop the ones this run created.
cleanup() {
  find "$HOME/Library/Preferences" -maxdepth 1 -name '*.plist' -newer "$TMP/started" \
    \( -iname '*test*' -o -iname '*probe*' -o -name 'wblock.*' -o -name 'issue-*' \) -delete 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

run() {
  echo "[test] $*"
  "$@"
}

case "${1:-all}" in
  all|--javascript|--native) ;;
  *) echo 'Usage: run-ci-tests.sh [--javascript|--native]' >&2; exit 2 ;;
esac
if [[ "${1:-all}" != --native ]]; then
  for test in scripts/test_*.mjs; do
    run node "$test"
  done
fi
[[ "${1:-all}" == --javascript ]] && exit 0

# CI supplies its cached build directory. Local tests use the signed build
# Safari already uses instead of creating another unsigned app installation.
if [[ -z "${WBLOCK_DERIVED_DATA:-}" ]]; then
  for candidate in "$HOME"/Library/Developer/Xcode/DerivedData/wBlock-*/Build/Products/Debug/wBlock.app; do
    if [[ -d "$candidate" ]]; then
      WBLOCK_DERIVED_DATA="${candidate%/Build/Products/Debug/wBlock.app}"
      break
    fi
  done
fi
: "${WBLOCK_DERIVED_DATA:?Set WBLOCK_DERIVED_DATA to the existing signed Xcode build directory}"
build_args=()
# The app scheme builds wBlockCoreService too, and catches app and extension
# code that no longer compiles against it. CI's build jobs already compile the
# app for macOS and iOS, so here CI builds only the framework, for one
# architecture.
scheme=wBlock
if [[ "${CI:-}" == "true" ]]; then
  scheme=wBlockCoreService
  build_args+=(CODE_SIGNING_ALLOWED=NO COMPILATION_CACHE_ENABLE_CACHING=YES ARCHS=arm64)
fi
CORE_DERIVED_DATA="$WBLOCK_DERIVED_DATA"
# Xcode resolves the WBEngine package against this XCFramework, so it must be
# current before the build starts.
echo "[test] building WBE.xcframework"
"$ROOT/Packages/wblock-engine/scripts/build-xcframework.sh" > "$TMP/wbe-build.log" 2>&1 || {
  cat "$TMP/wbe-build.log"
  exit 1
}
echo "[test] building $scheme"
(
  started=$SECONDS
  xcodebuild -project wBlock.xcodeproj \
    -scheme "$scheme" \
    -configuration Debug \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$CORE_DERIVED_DATA" \
    ${build_args[@]+"${build_args[@]}"} \
    build > "$TMP/core-build.log" 2>&1
  status=$?
  echo "[test] $scheme build finished in $((SECONDS - started))s"
  exit $status
) &
core_build=$!
CORE_PRODUCTS="$CORE_DERIVED_DATA/Build/Products/Debug"
export WBLOCK_CORE_PRODUCTS="$CORE_PRODUCTS"
COMPILER_BUNDLES=(
  WBLOCK_LESS_BUNDLE="$ROOT/wBlockCoreService/Resources/UserStyleCompiler/less.min.js"
  WBLOCK_STYLUS_BUNDLE="$ROOT/wBlockCoreService/Resources/UserStyleCompiler/stylus/stylus-jsc.js"
)

# Native tests are queued as scripts in $TMP/jobs and run in parallel. Jobs of
# kind "core" start once the wBlockCoreService build above has finished.
mkdir "$TMP/jobs"
job_count=0
job() {
  local kind="$1" name="$2"
  job_count=$((job_count + 1))
  JOB="$TMP/jobs/$(printf %03d "$job_count").$kind.sh"
  printf 'set -euo pipefail\ncd %q\necho %q\n' "$ROOT" "[test] $name" > "$JOB"
}
step() {
  printf '%q ' "$@" >> "$JOB"
  echo >> "$JOB"
}
queue() {
  job "$1" "${*:2}"
  step "${@:2}"
}

compile_core_test() {
  local name="$1"
  local test="$2"
  shift 2
  local test_source="$TMP/$name.swift"
  if grep -Eq '^(@testable )?import wBlockCoreService' "$test"; then
    cp "$test" "$test_source"
  else
    {
      echo 'import wBlockCoreService'
      cat "$test"
    } > "$test_source"
  fi
  job core "$name ($test)"
  step swiftc -parse-as-library \
    -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
    -framework wBlockCoreService \
    -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
    "$@" "$test_source" -o "$TMP/$name"
  step "$TMP/$name"
}

compile_direct_test() {
  local name="$1" kind=direct
  shift
  [[ "$*" == *"$CORE_PRODUCTS"* ]] && kind=core
  job "$kind" "$name (${!#})"
  step swiftc -parse-as-library "$@" -o "$TMP/$name"
  step "$TMP/$name"
}

# Standalone Foundation and AppKit tests.
compile_direct_test native-list-reordering \
  wBlock/InfoPresentation.swift wBlock/MacReorderableList.swift wBlock/LiquidGlassDesignSystem.swift wBlock/SwiftUICompatibility.swift wBlock/Haptics.swift wBlock/ListDisplayOrder.swift scripts/test_native_list_reordering.swift
compile_direct_test native-list-header-heights \
  wBlock/InfoPresentation.swift wBlock/MacReorderableList.swift wBlock/LiquidGlassDesignSystem.swift wBlock/SwiftUICompatibility.swift wBlock/Haptics.swift wBlock/ListDisplayOrder.swift scripts/test_native_list_header_heights.swift
compile_direct_test list-display-order-sync \
  wBlock/ListDisplayOrder.swift wBlock/StableSnapshot.swift scripts/test_list_display_order_sync.swift
compile_direct_test popover-window-shield \
  wBlock/InfoPresentation.swift wBlock/MacReorderableList.swift wBlock/LiquidGlassDesignSystem.swift wBlock/SwiftUICompatibility.swift wBlock/Haptics.swift scripts/test_popover_window_shield.swift
compile_direct_test swipe-back-navigation \
  wBlock/SwipeBackNavigation.swift scripts/test_swipe_back_navigation.swift
compile_direct_test info-popover-state \
  wBlock/InfoPresentation.swift scripts/test_info_popover_state.swift
compile_direct_test file-lock-suspension \
  wBlockCoreService/FileLock.swift scripts/test_file_lock_suspension.swift
compile_direct_test main-window-frame-restore \
  wBlock/MainWindowFrameRestorer.swift scripts/test_main_window_frame_restore.swift
compile_direct_test retired-userscript-sources \
  wBlockCoreService/RetiredUserScriptSources.swift scripts/test_retired_userscript_sources.swift
compile_direct_test userscript-update-operation \
  wBlockCoreService/UserScriptUpdateOperation.swift scripts/test_userscript_update_operation.swift

compile_direct_test userscript-world-isolation scripts/test_userscript_world_isolation.swift
compile_direct_test tab-selection-isolation wBlock/Haptics.swift wBlock/SwiftUICompatibility.swift wBlock/LiquidGlassDesignSystem.swift wBlock/AppTabView.swift scripts/test_tab_selection_isolation.swift
compile_direct_test shared-auto-update-lease \
  wBlockCoreService/FileLock.swift wBlockCoreService/SharedAutoUpdateLease.swift scripts/test_shared_auto_update_lease.swift

# Core-module API tests. Source-only wBlock tests add their production source
# explicitly; the remaining tests use the freshly built core framework.
compile_core_test apply-progress-presentation scripts/test_apply_progress_presentation.swift \
  wBlock/ApplyChangesViewModel.swift wBlock/Haptics.swift
compile_core_test safari-setup-query-isolation scripts/test_safari_setup_query_isolation.swift \
  wBlock/SafariExtensionSetupSupport.swift
job core "policy proofs and Swift conformance"
step npm --prefix scripts/proofs ci --ignore-scripts --no-audit --no-fund
step npm --prefix scripts/proofs test
compile_core_test issue-675-rule-analysis scripts/test_issue_675_rule_analysis.swift
compile_core_test issue-679-affinity-cache-behavior scripts/test_issue_679_affinity_cache_behavior.swift
compile_core_test issue-681-dedup-behavior scripts/test_issue_681_dedup_behavior.swift
compile_core_test zapper-rule-editing scripts/test_zapper_rule_editing.swift
compile_core_test zapper-plan-sharing scripts/test_zapper_plan_sharing.swift
compile_core_test issue-836-cross-target-exceptions scripts/test_issue_836_cross_target_exceptions.swift \
  scripts/helpers/content_blocker_verdict.swift
compile_core_test spotify-ad-fallback scripts/test_spotify_ad_fallback.swift \
  scripts/helpers/content_blocker_verdict.swift
compile_core_test content-blocker-slot-overflow scripts/test_content_blocker_slot_overflow.swift \
  scripts/helpers/content_blocker_verdict.swift
compile_core_test issue-681-url-identity scripts/test_issue_681_url_identity.swift
compile_core_test issue-683-reorder-cache scripts/test_issue_683_reorder_cache.swift \
  wBlock/ListDisplayOrder.swift
compile_core_test cosmetic-filtering-preference scripts/test_cosmetic_filtering_preference.swift
compile_core_test cloud-custom-filters scripts/test_cloud_sync_custom_filters.swift \
  wBlock/CloudSyncCustomFilterSync.swift
compile_core_test cloud-local-user-scripts scripts/test_cloud_sync_local_user_scripts.swift \
  wBlock/CloudSyncUserScriptSync.swift \
  wBlock/CloudSyncRemoteUserScriptSync.swift
compile_core_test cloud-remote-user-scripts scripts/test_cloud_sync_remote_user_scripts.swift \
  wBlock/CloudSyncRemoteUserScriptSync.swift
compile_core_test cloud-regex-redirects scripts/test_cloud_sync_regex_redirects.swift \
  wBlock/CloudSyncStatusPolicy.swift \
  wBlock/CloudSyncRegexRedirectSync.swift
compile_core_test dark-reader-appearance scripts/test_dark_reader_appearance_preference.swift
compile_core_test tube-cleaner-dearrow scripts/test_tube_cleaner_dearrow_preference.swift
compile_core_test sponsorblock-settings-transfer scripts/test_sponsorblock_settings_transfer.swift
compile_core_test disabled-sites-normalization scripts/test_disabled_sites_normalization.swift
compile_direct_test filter-update-popup-status \
  wBlockCoreService/FileLock.swift \
  wBlockCoreService/FilterUpdatePopupStatus.swift \
  scripts/test_filter_update_popup_status.swift
compile_core_test filter-list-setup scripts/test_filter_list_setup.swift wBlock/FilterListSetup.swift \
  wBlock/AnnoyanceTopic.swift wBlock/FilterListLoader.swift wBlock/LocalizationHelpers.swift wBlock/ConcurrentLogManager.swift wBlock/LogTimeZone.swift
compile_core_test apply-baseline-acknowledgement scripts/test_apply_baseline_acknowledgement.swift \
  wBlock/ApplyFilterConfiguration.swift
compile_core_test filter-list-site-exclusion scripts/test_filter_list_site_exclusion.swift
compile_core_test site-exclusion-ignore-segment scripts/test_site_exclusion_ignore_segment.swift \
  scripts/helpers/content_blocker_verdict.swift
compile_core_test userscript-pattern-budget scripts/test_userscript_pattern_budget.swift
compile_core_test userscript-stale-extension-cleanup scripts/test_userscript_stale_extension_cleanup.swift
compile_core_test userscript-update-unchanged-source scripts/test_userscript_update_unchanged_source.swift
compile_core_test userscript-dependency-download scripts/test_userscript_dependency_download.swift
compile_core_test userscript-restore-enabled-state scripts/test_userscript_restore_enabled_state.swift
compile_core_test userscript-payload-revision scripts/test_userscript_payload_revision.swift
compile_core_test adguard-extra-host-manifest scripts/test_adguard_extra_host_manifest.swift
compile_core_test userscript-extension-disk-refresh scripts/test_userscript_extension_disk_refresh.swift
compile_core_test popup-state-batch scripts/test_popup_state_batch.swift
compile_core_test userscript-duplicates scripts/test_userscript_duplicates.swift \
  wBlock/CloudSyncUserScriptSync.swift \
  wBlock/CloudSyncRemoteUserScriptSync.swift
compile_core_test issue-645-compile-order scripts/test_issue_645_compile_order.swift
compile_core_test compilation-provenance scripts/test_compilation_provenance.swift
compile_core_test target-compilation scripts/test_target_compilation.swift
compile_core_test reload-pass-timing scripts/test_reload_pass_timing.swift
compile_core_test content-blocker-cache-fast-paths scripts/test_content_blocker_cache_fast_paths.swift
compile_core_test issue-729-headless-rebuild-gate scripts/test_issue_729_headless_rebuild_gate.swift
compile_core_test foreign-filter-groups scripts/test_foreign_filter_groups.swift \
  wBlock/AnnoyanceTopic.swift wBlock/LocalizationHelpers.swift wBlock/FilterListLoader.swift wBlock/ConcurrentLogManager.swift wBlock/LogTimeZone.swift
compile_core_test filter-list-presentation scripts/test_filter_list_presentation.swift \
  wBlock/FilterListPresentation.swift wBlock/ListDisplayOrder.swift wBlock/ContentRowMetadata.swift wBlock/LiquidGlassDesignSystem.swift wBlock/Haptics.swift \
  wBlock/SwiftUICompatibility.swift wBlock/AnnoyanceTopic.swift wBlock/LocalizationHelpers.swift wBlock/FilterListLoader.swift wBlock/ConcurrentLogManager.swift wBlock/LogTimeZone.swift
compile_core_test filter-url-mirrors scripts/test_filter_url_mirrors.swift
compile_core_test filter-list-duplicates scripts/test_filter_list_duplicates.swift \
  wBlock/FilterListDuplicates.swift
compile_core_test filter-catalog-migrations scripts/test_filter_catalog_migrations.swift \
  wBlock/AnnoyanceTopic.swift wBlock/FilterListLoader.swift wBlock/FilterListSetup.swift wBlock/LocalizationHelpers.swift \
  wBlock/ConcurrentLogManager.swift wBlock/LogTimeZone.swift
compile_core_test basic-mode scripts/test_basic_mode.swift \
  wBlock/AppMode.swift wBlock/BasicBundle.swift wBlock/FilterCategorySupport.swift wBlock/SafariHealth.swift \
  wBlock/SafariExtensionSetupSupport.swift wBlock/AnnoyanceTopic.swift wBlock/FilterListLoader.swift \
  wBlock/LocalizationHelpers.swift wBlock/ConcurrentLogManager.swift wBlock/LogTimeZone.swift
compile_core_test filter-list-fetch-chain scripts/test_filter_list_fetch_chain.swift
compile_core_test filter-download-processor scripts/test_filter_download_processor.swift
compile_core_test issue-508-backup scripts/test_issue_508_backup_userscript.swift
compile_core_test backup-restore scripts/test_backup_restore.swift wBlock/BackupManager.swift
compile_core_test protobuf-reliability scripts/test_protobuf_reliability.swift
compile_core_test auto-update-state-store scripts/test_auto_update_state_store.swift
compile_core_test auto-update-rule-counts scripts/test_auto_update_rule_counts.swift
compile_core_test filter-update-work-lifetime scripts/test_filter_update_work_lifetime.swift
compile_core_test issue-508-import-identity scripts/test_issue_508_import_identity.swift
compile_core_test issue-508-oversized-import scripts/test_issue_508_oversized_import.swift
compile_core_test removeparam-dnr scripts/test_removeparam_dnr_rule_generator.swift
compile_core_test redirect-dnr scripts/test_redirect_dnr_rules.swift
compile_core_test blocked-count-dnr scripts/test_blocked_count_dnr_rules.swift
compile_core_test dnr-generation-state scripts/test_dnr_generation_state.swift
compile_core_test safari-rule-limit-cap scripts/test_safari_rule_limit_cap.swift
compile_core_test content-blocker-domain-case scripts/test_content_blocker_domain_case.swift
compile_core_test wbe-upgrade scripts/test_wbe_upgrade.swift
compile_core_test site-component-disable-policy scripts/test_site_component_disable_policy.swift
compile_core_test user-script-url-support scripts/test_userscript_url_support.swift
compile_core_test zapper-native-rules scripts/test_zapper_native_rule_generator.swift

# These tests exercise internal generated/model state and therefore compile the
# production files beside the test. SwiftProtobuf is the package product built
# by the same Xcode invocation.
compile_direct_test issue-508-protobuf-roundtrip \
  -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" "$CORE_PRODUCTS/SwiftProtobuf.o" \
  wBlockCoreService/DataModels.pb.swift scripts/test_issue_508_protobuf_roundtrip.swift
compile_core_test issue-742-provenance-migration scripts/test_issue_742_provenance_migration.swift
compile_direct_test userscript-persistence-race \
  -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" "$CORE_PRODUCTS/SwiftProtobuf.o" \
  wBlockCoreService/DataModels.pb.swift \
  wBlockCoreService/UserScriptPersistence.swift \
  scripts/test_userscript_persistence_race.swift
compile_direct_test stable-record-identifiers \
  wBlockCoreService/StableRecordIdentifier.swift scripts/test_stable_record_identifier.swift
compile_direct_test userscript-matching-payload \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  scripts/test_userscript_matching_and_payload.swift
compile_direct_test userscript-metadata-emoji \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  scripts/test_userscript_metadata_emoji_strip.swift
compile_direct_test userscript-display-metadata \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  scripts/test_userscript_display_metadata.swift
compile_direct_test userscript-download \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  wBlockCoreService/FilterListURLMirror.swift \
  wBlockCoreService/UserScriptContentValidation.swift \
  wBlockCoreService/UserScriptDownload.swift \
  scripts/test_userscript_download.swift
# The timeout test's body is DEBUG-only and drives the real compiler host.
compile_direct_test compiler-timeout -D DEBUG \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  scripts/test_issue_511_compiler_timeout.swift
job direct "userstyle-parsing-matching (scripts/test_userstyle_parsing_and_matching.swift)"
step swiftc -parse-as-library -D DEBUG \
  wBlockCoreService/FilterListCategory.swift \
  wBlockCoreService/UserScript.swift \
  wBlockCoreService/BuiltInUserScripts.swift \
  wBlockCoreService/UserScriptDisplayCategory.swift \
  wBlockCoreService/DeArrowPreference.swift \
  wBlockCoreService/TubeCleanerDeArrowPreference.swift \
  wBlockCoreService/DarkReaderAppearancePreference.swift \
  wBlockCoreService/UserStyle.swift \
  wBlockCoreService/UserStyleCompiler.swift \
  wBlockCoreService/UserStyleCompilerExecutionHost.swift \
  wBlockCoreService/UserStyleRemoteImportInliner.swift \
  scripts/test_userstyle_parsing_and_matching.swift -o "$TMP/userstyle-parsing-matching"
step env "${COMPILER_BUNDLES[@]}" "$TMP/userstyle-parsing-matching"

# This one intentionally remains a script-mode compile: its top-level semaphore
# loop is the test's executable entry point.
job core "packaged-compilers (scripts/test_issue_511_packaged_compilers.swift)"
step swiftc -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
  -framework wBlockCoreService -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
  scripts/test_issue_511_packaged_compilers.swift -o "$TMP/packaged-compilers"
step env "${COMPILER_BUNDLES[@]}" "$TMP/packaged-compilers"

for test in scripts/test_*.sh; do
  if [[ "$test" == scripts/test_apply_sheet_presentation.sh ]]; then
    # This parameterized suite runs in the simulator job in CI.
    if [[ -n "${WBLOCK_UI_TEST_SIMULATOR:-}" ]]; then
      queue direct bash "$test" "$WBLOCK_UI_TEST_SIMULATOR"
    else
      echo "[test] $test runs separately; set WBLOCK_UI_TEST_SIMULATOR to include it locally"
    fi
  else
    queue direct bash "$test"
  fi
done

compile_direct_test adguard-syntax \
  wBlock/AdGuardSyntaxHighlighter.swift \
  scripts/test_adguard_syntax_highlighter.swift

compile_direct_test userscript-content-validation \
  wBlockCoreService/UserScriptContentValidation.swift \
  scripts/test_userscript_content_validation.swift

compile_direct_test filter-artifact-storage \
  wBlockCoreService/FilterArtifactStorage.swift \
  scripts/test_filter_artifact_storage.swift

compile_direct_test userscript-file-storage \
  wBlockCoreService/UserScriptFileStorage.swift \
  scripts/test_userscript_file_storage.swift

compile_direct_test filter-diff \
  wBlockCoreService/FilterDiffUpdater.swift \
  scripts/test_filter_diff_updater.swift

compile_direct_test include-resolution \
  wBlockCoreService/IncludeResolver.swift \
  wBlockCoreService/FilterPreprocessor.swift \
  wBlockCoreService/ConditionalEvaluator.swift \
  wBlockCoreService/PlatformConstants.swift \
  scripts/test_include_resolver_url_encoding.swift

compile_direct_test pending-filter-update-revisions \
  wBlockCoreService/GroupIdentifier.swift \
  wBlockCoreService/FileLock.swift \
  wBlockCoreService/PendingFilterUpdateRevisions.swift \
  scripts/test_pending_filter_update_revisions.swift

compile_direct_test staged-filter-downloads \
  wBlockCoreService/GroupIdentifier.swift \
  wBlockCoreService/FileLock.swift \
  wBlockCoreService/StagedFilterDownloads.swift \
  scripts/test_staged_filter_downloads.swift


compile_core_test filter-validation scripts/test_filter_list_validation.swift
compile_core_test user-list-conditionals scripts/test_user_list_conditionals.swift

compile_core_test filter-remote-metadata-policy scripts/test_filter_list_remote_metadata_policy.swift
compile_core_test remote-filter-metadata scripts/test_remote_filter_list_metadata_loader.swift

JOBS="${WBLOCK_TEST_JOBS:-$(sysctl -n hw.ncpu)}"
run_jobs() {
  local file
  for file in "$TMP"/jobs/*."$1".sh; do
    [[ -e "$file" ]] || continue
    while (( $(jobs -rp | wc -l) >= JOBS )); do sleep 0.05; done
    {
      local started=$SECONDS
      if bash "$file" > "${file%.sh}.log" 2>&1; then status=PASS; else status=FAIL; touch "${file%.sh}.failed"; fi
      echo "$status $(head -1 "${file%.sh}.log" | sed 's/^\[test\] //') ($((SECONDS - started))s)"
    } &
  done
}
run_jobs direct
if wait "$core_build"; then
  run_jobs core
else
  tail -40 "$TMP/core-build.log"
  touch "$TMP/core-build.failed"
fi
wait

failed=0
for log in "$TMP"/jobs/*.log; do
  [[ -e "${log%.log}.failed" ]] || continue
  failed=$((failed + 1))
  echo "=== FAILED: $(head -1 "$log")"
  cat "$log"
done
if [[ -e "$TMP/core-build.failed" ]]; then echo "wBlockCoreService build failed; core tests did not run"; exit 1; fi
if (( failed > 0 )); then echo "$failed of $job_count native tests failed"; exit 1; fi
echo "All $job_count native tests passed"
