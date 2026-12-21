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
    \( -name 'test.wblock.*.plist' -o -name 'group.wblock.test.*.plist' -o -name 'wblock.test.*.plist' \
       -o -name 'wblock.list-order-sync.*.plist' -o -name 'CloudSyncSuite.*.plist' -o -name 'policy-probe-pause-*.plist' \) -delete 2>/dev/null || true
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

# Standalone AppKit / WebKit tests (run concurrently with the core framework build).
compile_direct_test macos-ui \
  wBlock/InfoPresentation.swift \
  wBlock/MacReorderableList.swift \
  wBlock/LiquidGlassDesignSystem.swift \
  wBlock/SwiftUICompatibility.swift \
  wBlock/Haptics.swift \
  wBlock/ListDisplayOrder.swift \
  wBlock/StableSnapshot.swift \
  wBlock/AppTabView.swift \
  wBlock/MainWindowFrameRestorer.swift \
  wBlock/SwipeBackNavigation.swift \
  scripts/test_macos_ui.swift
compile_direct_test userscript-world-isolation scripts/test_userscript_world_isolation.swift

# Core-module API tests (linked against the freshly built wBlockCoreService framework).
job core "policy proofs and Swift conformance"
step npm --prefix scripts/proofs ci --ignore-scripts --no-audit --no-fund
step npm --prefix scripts/proofs test

compile_core_test content-blocker-pipeline scripts/test_content_blocker_pipeline.swift \
  scripts/helpers/content_blocker_verdict.swift wBlock/ListDisplayOrder.swift
compile_core_test content-blocker-cache-fast-paths scripts/test_content_blocker_cache_fast_paths.swift
compile_core_test zapper scripts/test_zapper.swift
compile_core_test site-and-feature-preferences scripts/test_site_and_feature_preferences.swift
compile_core_test userscripts scripts/test_userscripts.swift
compile_core_test cloud-sync scripts/test_cloud_sync.swift \
  wBlock/CloudSyncCustomFilterSync.swift \
  wBlock/CloudSyncUserScriptSync.swift \
  wBlock/CloudSyncRemoteUserScriptSync.swift \
  wBlock/CloudSyncStatusPolicy.swift \
  wBlock/CloudSyncRegexRedirectSync.swift
compile_core_test backup-restore scripts/test_backup_restore.swift wBlock/BackupManager.swift
compile_core_test protobuf-and-persistence scripts/test_protobuf_and_persistence.swift
compile_core_test filter-downloads-and-validation scripts/test_filter_downloads_and_validation.swift
compile_core_test apply-state-machine scripts/test_apply_state_machine.swift \
  wBlock/ApplyFilterConfiguration.swift wBlock/ApplyChangesViewModel.swift wBlock/Haptics.swift
compile_core_test auto-update-and-locks scripts/test_auto_update_and_locks.swift
compile_core_test dnr-rules scripts/test_dnr_rules.swift
compile_core_test catalog-and-app-presentation scripts/test_catalog_and_app_presentation.swift \
  wBlock/FilterListSetup.swift \
  wBlock/AnnoyanceTopic.swift \
  wBlock/FilterListLoader.swift \
  wBlock/LocalizationHelpers.swift \
  wBlock/ConcurrentLogManager.swift \
  wBlock/LogTimeZone.swift \
  wBlock/FilterListPresentation.swift \
  wBlock/ListDisplayOrder.swift \
  wBlock/ContentRowMetadata.swift \
  wBlock/LiquidGlassDesignSystem.swift \
  wBlock/Haptics.swift \
  wBlock/SwiftUICompatibility.swift \
  wBlock/FilterListDuplicates.swift \
  wBlock/ApplyFilterConfiguration.swift \
  wBlock/ApplyChangesViewModel.swift \
  wBlock/HomeScreenActions.swift \
  wBlock/SafariExtensionSetupSupport.swift \
  wBlock/AppMode.swift \
  wBlock/BasicBundle.swift \
  wBlock/FilterCategorySupport.swift \
  wBlock/SafariHealth.swift \
  wBlock/AdGuardSyntaxHighlighter.swift

job core "userstyle-compiler (scripts/test_userstyle_compiler.swift)"
step swiftc -parse-as-library \
  -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
  -framework wBlockCoreService -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
  scripts/test_userstyle_compiler.swift -o "$TMP/userstyle-compiler"
step env "${COMPILER_BUNDLES[@]}" "$TMP/userstyle-compiler"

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
