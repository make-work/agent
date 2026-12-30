#!/usr/bin/env bash
# Modified by Make Work Ltd.
set -euo pipefail

MODE="${1:-preflight}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${REPOPROMPT_RELEASE_SOURCE_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CONTROL_PLANE_SCRIPTS_DIR="${REPOPROMPT_CONTROL_PLANE_SCRIPTS_DIR:-$ROOT_DIR/Scripts}"
TRUSTED_ROOT="$(cd "$CONTROL_PLANE_SCRIPTS_DIR/.." && pwd)"
APPROVED_SOURCE_ROOT="${REPOPROMPT_APPROVED_SOURCE_ROOT:-$ROOT_DIR}"
CODEX_MANIFEST="$APPROVED_SOURCE_ROOT/Vendor/Codex/manifest.json"
cd "$ROOT_DIR"

source "$CONTROL_PLANE_SCRIPTS_DIR/load_release_metadata.sh"
source "$CONTROL_PLANE_SCRIPTS_DIR/release_debug_symbols.sh"
load_release_metadata "$ROOT_DIR"
identity_assignments="$(python3 -B "$CONTROL_PLANE_SCRIPTS_DIR/product_identity.py" release)" || exit
eval "$identity_assignments"
configure_release_architectures
configure_release_dsym_mappings "$IDENTITY_EXECUTABLE" "$IDENTITY_HELPER"

DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
APP_BUNDLE="$ROOT_DIR/.build/release/$APP_NAME.app"
DISTRIBUTION_APP_BUNDLE_NAME="$IDENTITY_SUPPORT_DIRECTORY.app"
ARCHIVE_BASENAME="${APP_NAME}-${MARKETING_VERSION}-${BUILD_NUMBER}"
UPDATE_ZIP="$DIST_DIR/$ARCHIVE_BASENAME.zip"
DSYMS_ZIP="$DIST_DIR/$ARCHIVE_BASENAME-dSYMs.zip"
DMG="$DIST_DIR/$ARCHIVE_BASENAME.dmg"
APPCAST="$DIST_DIR/appcast.xml"
CHECKSUMS="$DIST_DIR/SHA256SUMS"
BUILD_ARTIFACT_MANIFEST="$ROOT_DIR/.build/release/$APP_NAME-artifact-manifest.json"
DEBUG_SYMBOLS_DIR="$ROOT_DIR/.build/debug-symbols/release"
FINAL_ARTIFACT_MANIFEST="$DIST_DIR/$ARCHIVE_BASENAME-artifact-manifest.json"
STAGE_ARCHIVE="$DIST_DIR/$ARCHIVE_BASENAME-stage.zip"
STAGE_ARCHIVE_CHECKSUM="$STAGE_ARCHIVE.sha256"
RELEASE_TAG="${RELEASE_TAG:-}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-repoprompt/repoprompt-ce}"
SPARKLE_FRAMEWORK_INFO="$ROOT_DIR/Vendor/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/Resources/Info.plist"
TMP_DIR=""
RUN_WITHOUT_GITHUB_TOKENS="$CONTROL_PLANE_SCRIPTS_DIR/run_without_github_tokens.sh"
STABLE_ROLLOUT_TOOL="$CONTROL_PLANE_SCRIPTS_DIR/stable_rollout.py"
APPLE_IDENTITY_POLICY="$CONTROL_PLANE_SCRIPTS_DIR/apple_identity_policy.json"
ROLLOUT_DECLARATION="$APPROVED_SOURCE_ROOT/release-rollout.json"
ROLLOUT_MANIFEST="$DIST_DIR/$ARCHIVE_BASENAME-stable-rollout.json"
SIGN_UPDATE="$TRUSTED_ROOT/Vendor/Sparkle/bin/sign_update"

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# The reviewed declaration remains the activation authority. Archived adoption
# is a separate no-build operation and is never admitted here.
require_dormant_rollout_declaration() {
    require_file "$ROLLOUT_DECLARATION"
    require_file "$APPLE_IDENTITY_POLICY"
    require_file "$STABLE_ROLLOUT_TOOL"
    python3 "$STABLE_ROLLOUT_TOOL" workflow-guard \
        --declaration "$ROLLOUT_DECLARATION" \
        --policy "$APPLE_IDENTITY_POLICY"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "Missing required command: $1"
}

require_file() {
    [[ -f "$1" ]] || fail "Missing required file: $1"
}

require_env() {
    [[ -n "${!1:-}" ]] || fail "Missing required environment variable: $1"
}

require_release_tag_matches_metadata() {
    [[ "$RELEASE_TAG" == "v$MARKETING_VERSION" ]] ||
        fail "Release tag must match release metadata: expected v$MARKETING_VERSION, got ${RELEASE_TAG:-<missing>}"
}

cleanup() {
    [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"
}
trap cleanup EXIT

prepare_dist() {
    [[ "$DIST_DIR" != "/" ]] || fail "DIST_DIR must not be /"
    rm -rf "$DIST_DIR"
    mkdir -p "$DIST_DIR"
}

run_preflight() {
    require_dormant_rollout_declaration
    run_source_preflight
}

# Tip owns its rollout independently of Stable's adoption/build authorization.
# This read-only entry point cannot admit any Stable build or publish operation.
run_tip_preflight() {
    local context
    require_file "$STABLE_ROLLOUT_TOOL"
    require_file "$APPLE_IDENTITY_POLICY"
    require_file "$APPROVED_SOURCE_ROOT/tip-rollout.json"
    context="$(python3 "$STABLE_ROLLOUT_TOOL" packaging-context \
        --declaration "$APPROVED_SOURCE_ROOT/tip-rollout.json" \
        --policy "$APPLE_IDENTITY_POLICY" \
        --version-env "$APPROVED_SOURCE_ROOT/version.env")" || return 1
    (
        eval "$context"
        [[ "$ROLLOUT_CHANNEL" == tip ]] || fail "Tip preflight requires a Tip rollout declaration"
        run_source_preflight
    )
}

# Shared source, legal, vendor, installer-launcher and CLI checks. Channel
# authorization belongs to the explicit wrappers above, never an environment flag.
run_source_preflight() {
    require_command plutil
    require_command shasum
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/swiftpm_notice_guardrails.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/codex_vendor_guardrails.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_packaged_legal.sh"
    require_file "$ROOT_DIR/AppBundle/Info.plist.template"
    require_file "$ROOT_DIR/AppBundle/RepoPrompt.entitlements.template"
    require_file "$ROOT_DIR/AppBundle/RepoPrompt.local-self-signed.entitlements.template"
    require_file "$ROOT_DIR/Vendor/Sparkle/LICENSE"
    require_file "$ROOT_DIR/Vendor/Sparkle/PROVENANCE.md"
    require_file "$ROOT_DIR/Vendor/Sparkle/SHA256SUMS"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/sign_staged_release.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/embedded_provisioning_profile.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/release_debug_symbols.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/build_swiftpm_release_products.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/product_identity.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/compare_swiftpm_release_resources.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/smoke_embedded_mcp_helper.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/smoke_packaged_mcp_roundtrip.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/verify_packaged_mcp_socket_owner.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/sync_mcp_cli_version.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_embedded_mcp_helper_layout.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_required_swiftpm_resource_bundles.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/patch_keyboard_shortcuts_resource_lookup.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/patches/keyboardshortcuts-2.3.0-resource-lookup.patch"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_app_architectures.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_macos_runtime_symbols.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/write_app_artifact_manifest.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/codex_runtime_artifact.py"
    require_file "$CODEX_MANIFEST"
    require_file "$ROOT_DIR/ThirdPartyLicenses/codex/LICENSE"
    require_file "$ROOT_DIR/ThirdPartyLicenses/codex/NOTICE"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/extract_staged_release.py"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_staged_release.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/validate_sparkle_installer_launcher.py"
    require_file "$RUN_WITHOUT_GITHUB_TOKENS"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/verify_remote_release_commit.sh"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/verify_sparkle_vendor.sh"
    require_file "$TRUSTED_ROOT/Vendor/Sparkle/INSTALLED_MANIFEST.tsv"
    require_file "$SIGN_UPDATE"
    require_file "$SPARKLE_FRAMEWORK_INFO"
    require_file "$CONTROL_PLANE_SCRIPTS_DIR/build_identity_transition_pkg.sh"

    local sparkle_version
    sparkle_version="$(plutil -extract CFBundleShortVersionString raw "$SPARKLE_FRAMEWORK_INFO")"
    [[ "$sparkle_version" == "2.9.2" ]] || fail "Expected vendored Sparkle 2.9.2, got $sparkle_version"
    python3 -I "$CONTROL_PLANE_SCRIPTS_DIR/makework_artifact.py" policy "$ROOT_DIR/AppBundle/Info.plist.template" "$IDENTITY_PRODUCT"
    python3 "$CONTROL_PLANE_SCRIPTS_DIR/validate_sparkle_installer_launcher.py" \
        --info-plist "$ROOT_DIR/AppBundle/Info.plist.template" \
        --entitlements "$ROOT_DIR/AppBundle/RepoPrompt.entitlements.template" \
        --label "Release source Sparkle installer launcher"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/verify_sparkle_vendor.sh"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/swiftpm_notice_guardrails.sh"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/codex_vendor_guardrails.sh"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/sync_mcp_cli_version.sh" --check

    printf 'OK: release preflight passed for %s %s (%s) with Sparkle %s.\n' \
        "$IDENTITY_DISPLAY_NAME" "$MARKETING_VERSION" "$BUILD_NUMBER" "$sparkle_version"
}

sync_mcp_cli_version() {
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/sync_mcp_cli_version.sh"
}

resolve_without_lockfile_drift() {
    require_command cmp
    require_command swift

    local before_lockfile
    before_lockfile="$(mktemp)"
    cp "$ROOT_DIR/Package.resolved" "$before_lockfile"
    "$RUN_WITHOUT_GITHUB_TOKENS" swift package resolve
    cmp "$before_lockfile" "$ROOT_DIR/Package.resolved" ||
        fail "swift package resolve changed Package.resolved; commit the intentional lockfile update before packaging"
    rm -f "$before_lockfile"
}

validate_packaged_legal() {
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/validate_packaged_legal.sh" "$1"
}

validate_public_app() {
    local app_bundle="$1"
    local manifest="$2"
    local label="$3"
    local signed_team_identifier="${4:-}"
    "$CONTROL_PLANE_SCRIPTS_DIR/validate_embedded_mcp_helper_layout.sh" "$app_bundle" "$label MCP helper layout" "$IDENTITY_HELPER"
    "$CONTROL_PLANE_SCRIPTS_DIR/validate_app_architectures.sh" "$app_bundle" "$RELEASE_ARCHS" "$label architectures" "$IDENTITY_HELPER"
    python3 "$CONTROL_PLANE_SCRIPTS_DIR/validate_macos_runtime_symbols.py" "$app_bundle"
    local codex_verification_args=(
        --manifest "$CODEX_MANIFEST" verify-bundle
        --arch "$CODEX_BUNDLE_ARCH"
        --bundle "$app_bundle/Contents/Resources/BundledRuntimes/Codex"
    )
    if [[ -n "$signed_team_identifier" ]]; then
        codex_verification_args+=(--signed-team-identifier "$signed_team_identifier")
    fi
    python3 "$CONTROL_PLANE_SCRIPTS_DIR/codex_runtime_artifact.py" "${codex_verification_args[@]}"
    "$CONTROL_PLANE_SCRIPTS_DIR/write_app_artifact_manifest.py" verify \
        --app "$app_bundle" \
        --manifest "$manifest" \
        --expected-architectures "$RELEASE_ARCHS"
}

validate_distribution_zip() {
    local archive="$1"
    local manifest="$2"
    local label="$3"
    local signed_team_identifier="${4:-}"
    local extract_dir="$TMP_DIR/${label//[^A-Za-z0-9]/-}-extract"
    rm -rf "$extract_dir"
    mkdir -p "$extract_dir"
    ditto -x -k "$archive" "$extract_dir"
    local extracted_app="$extract_dir/$DISTRIBUTION_APP_BUNDLE_NAME"
    [[ -d "$extracted_app" ]] || fail "$label ZIP must contain $DISTRIBUTION_APP_BUNDLE_NAME at its root"
    validate_public_app "$extracted_app" "$manifest" "$label extracted app" "$signed_team_identifier"
}

write_final_artifact_manifest() {
    "$CONTROL_PLANE_SCRIPTS_DIR/write_app_artifact_manifest.py" write \
        --app "$APP_BUNDLE" \
        --output "$FINAL_ARTIFACT_MANIFEST" \
        --expected-architectures "$RELEASE_ARCHS"
}

package_release_candidate() {
    configure_release_architectures "${REPOPROMPT_RELEASE_ARCHS:-}"
    local candidate_dsyms=1
    resolve_without_lockfile_drift
    run_preflight
    require_command ditto
    prepare_dist

    "$RUN_WITHOUT_GITHUB_TOKENS" env -u SIGN_IDENTITY \
        REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        REPOPROMPT_CONTROL_PLANE_SCRIPTS_DIR="$CONTROL_PLANE_SCRIPTS_DIR" \
        REPOPROMPT_GENERATE_DSYMS="$candidate_dsyms" \
        RELEASE_ALLOW_ADHOC_SIGNING=1 \
        "$CONTROL_PLANE_SCRIPTS_DIR/package_app.sh" release "$RELEASE_ARCHS"
    run_preflight
    validate_packaged_legal "$APP_BUNDLE"
    validate_public_app "$APP_BUNDLE" "$BUILD_ARTIFACT_MANIFEST" "Release candidate"
    require_release_dsyms "$DEBUG_SYMBOLS_DIR" "${RELEASE_DSYM_MAPPINGS[@]}"
    verify_release_dsym_uuids_before_signing \
        "$DEBUG_SYMBOLS_DIR" \
        "$APP_BUNDLE" \
        "${RELEASE_DSYM_MAPPINGS[@]}"
    write_final_artifact_manifest
    TMP_DIR="$(mktemp -d)"
    ditto "$APP_BUNDLE" "$TMP_DIR/$DISTRIBUTION_APP_BUNDLE_NAME"
    ditto -c -k --norsrc --keepParent "$TMP_DIR/$DISTRIBUTION_APP_BUNDLE_NAME" "$UPDATE_ZIP"
    ditto -c -k --norsrc "$DEBUG_SYMBOLS_DIR" "$DSYMS_ZIP"
    validate_distribution_zip "$UPDATE_ZIP" "$FINAL_ARTIFACT_MANIFEST" "Release candidate archive"
    (
        cd "$DIST_DIR"
        shasum -a 256 \
            "$(basename "$UPDATE_ZIP")" \
            "$(basename "$DSYMS_ZIP")" \
            "$(basename "$FINAL_ARTIFACT_MANIFEST")" \
            > "$(basename "$CHECKSUMS")"
    )

    printf 'Created ad-hoc release-candidate artifact: %s\n' "$UPDATE_ZIP"
    printf 'Created release debug symbols archive: %s\n' "$DSYMS_ZIP"
    printf 'This artifact is for packaging validation only. It is not notarized or distributable.\n'
}

verify_publish_inputs() {
    require_env RELEASE_TAG
    require_env RELEASE_COMMIT
    require_env SIGN_IDENTITY
    require_env REPOPROMPT_PROVISIONING_PROFILE
    require_env SPARKLE_PRIVATE_KEY
    require_env NOTARYTOOL_PRIVATE_KEY
    require_env NOTARYTOOL_KEY_ID
    require_env NOTARYTOOL_ISSUER_ID
    require_env GH_TOKEN
    require_release_tag_matches_metadata
    require_file "$REPOPROMPT_PROVISIONING_PROFILE"
    require_file "$NOTARYTOOL_PRIVATE_KEY"

    "$CONTROL_PLANE_SCRIPTS_DIR/verify_remote_release_commit.sh" "$RELEASE_TAG" "$RELEASE_COMMIT"
}

submit_notarization() {
    xcrun notarytool submit "$1" \
        --key "$NOTARYTOOL_PRIVATE_KEY" \
        --key-id "$NOTARYTOOL_KEY_ID" \
        --issuer "$NOTARYTOOL_ISSUER_ID" \
        --wait \
        --timeout "${NOTARYTOOL_TIMEOUT:-30m}"
}

# The secret-free stage runs as five phases so the Publish Release workflow can
# show each one as its own step. `stage-publish` runs the same phases in the
# same order in one process; the phases share state only through files on disk
# (dist/, .build/release, and the debug symbol directory).
require_stage_inputs() {
    require_env RELEASE_TAG
    require_env RELEASE_COMMIT
    require_command ditto
}

# Phase 1: the only staging phase that may use a GitHub token.
stage_verify_source() {
    require_stage_inputs
    "$CONTROL_PLANE_SCRIPTS_DIR/verify_remote_release_commit.sh" "$RELEASE_TAG" "$RELEASE_COMMIT"
    require_release_tag_matches_metadata
}

# Phase 2: lockfile-stable dependency resolution, preflight, and a fresh dist/.
stage_prepare() {
    require_stage_inputs
    unset GH_TOKEN GITHUB_TOKEN SOURCE_GH_TOKEN
    resolve_without_lockfile_drift
    run_preflight
    prepare_dist
}

# Phase 3: the long universal (arm64 + x86_64) ad-hoc release build.
stage_package() {
    require_stage_inputs
    unset GH_TOKEN GITHUB_TOKEN SOURCE_GH_TOKEN
    "$RUN_WITHOUT_GITHUB_TOKENS" env -u SIGN_IDENTITY \
        REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        REPOPROMPT_CONTROL_PLANE_SCRIPTS_DIR="$CONTROL_PLANE_SCRIPTS_DIR" \
        REPOPROMPT_GENERATE_DSYMS=1 \
        RELEASE_ALLOW_ADHOC_SIGNING=1 \
        "$CONTROL_PLANE_SCRIPTS_DIR/package_app.sh" release
}

# Phase 4: validate the packaged app and its debug symbols.
stage_validate() {
    require_stage_inputs
    unset GH_TOKEN GITHUB_TOKEN SOURCE_GH_TOKEN
    run_preflight
    validate_packaged_legal "$APP_BUNDLE"
    validate_public_app "$APP_BUNDLE" "$BUILD_ARTIFACT_MANIFEST" "Release staging"
    require_release_dsyms "$DEBUG_SYMBOLS_DIR" "${RELEASE_DSYM_MAPPINGS[@]}"
}

# Phase 5: write the secret-free staged archive and its checksum into dist/.
stage_archive() {
    require_stage_inputs
    unset GH_TOKEN GITHUB_TOKEN SOURCE_GH_TOKEN
    TMP_DIR="$(mktemp -d)"
    local stage_root="$TMP_DIR/release-stage"
    mkdir -p "$stage_root/.build/release"
    ditto "$APP_BUNDLE" "$stage_root/.build/release/$APP_NAME.app"
    cp "$BUILD_ARTIFACT_MANIFEST" "$stage_root/.build/release/$APP_NAME-artifact-manifest.json"
    stage_release_dsyms \
        "$DEBUG_SYMBOLS_DIR" \
        "$stage_root/.build/debug-symbols/release" \
        "${RELEASE_DSYM_MAPPINGS[@]}"
    cp "$ROOT_DIR/version.env" "$ROOT_DIR/LICENSE" "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$stage_root/"
    cp -R "$ROOT_DIR/ThirdPartyLicenses" "$stage_root/"
    printf '%s\n' "$RELEASE_COMMIT" > "$stage_root/RELEASE_COMMIT"
    ditto -c -k --norsrc "$stage_root" "$STAGE_ARCHIVE"
    (
        cd "$DIST_DIR"
        shasum -a 256 "$(basename "$STAGE_ARCHIVE")" > "$(basename "$STAGE_ARCHIVE_CHECKSUM")"
    )
    printf 'OK: secret-free release source staged for %s.\n' "$RELEASE_TAG"
    printf 'Created staged release artifact: %s\n' "$STAGE_ARCHIVE"
}

stage_publish_release() {
    stage_verify_source
    stage_prepare
    stage_package
    stage_validate
    stage_archive
}

build_notarized_stable_transition_package() {
    local output="$1"
    REPOPROMPT_ENABLE_IDENTITY_TRANSITION_PKG=1 \
        "$CONTROL_PLANE_SCRIPTS_DIR/build_identity_transition_pkg.sh" build \
        --app "$APP_BUNDLE" --output "$output" --installer-identity "$EXPECTED_INSTALLER_IDENTITY"
    submit_notarization "$output"
    REPOPROMPT_ENABLE_IDENTITY_TRANSITION_PKG=1 \
        "$CONTROL_PLANE_SCRIPTS_DIR/build_identity_transition_pkg.sh" staple "$output"
    REPOPROMPT_ENABLE_IDENTITY_TRANSITION_PKG=1 \
        "$CONTROL_PLANE_SCRIPTS_DIR/build_identity_transition_pkg.sh" validate "$output" --expected-app "$APP_BUNDLE"
}

publish_staged_release() {
    require_command ditto
    require_command gh
    require_command hdiutil
    require_command xcrun
    verify_publish_inputs
    require_env REPOPROMPT_APPROVED_SOURCE_ROOT
    TMP_DIR="$(mktemp -d)"
    # Resolve reviewed predecessors before signing/notarization.
    source "$CONTROL_PLANE_SCRIPTS_DIR/release_observation.sh"
    local predecessor_args=(--declaration "$ROLLOUT_DECLARATION") predecessor_role predecessor_tag predecessor_digest predecessor_channel repository
    while IFS=$'\t' read -r predecessor_role predecessor_tag predecessor_digest predecessor_channel; do
        [[ -n "$predecessor_tag" ]] || continue
        repository="$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["sparkle"]["tipUpdateRepository" if sys.argv[2] == "tip" else "updateRepository"])' "$APPLE_IDENTITY_POLICY" "${predecessor_channel:-stable}")"
        OBSERVATION_GH_TOKEN="$GH_TOKEN" fetch_observed_rollout_pair "$repository" "$predecessor_tag" "${predecessor_channel:-stable}" "$TMP_DIR/predecessor-$predecessor_role"
        [[ "$(shasum -a 256 "$TMP_DIR/predecessor-$predecessor_role/manifest.json" | awk '{print $1}')" == "$predecessor_digest" ]] || fail "Predecessor manifest digest mismatch"
        predecessor_args+=(--predecessor-manifest "$TMP_DIR/predecessor-$predecessor_role/manifest.json")
    done < <(python3 "$STABLE_ROLLOUT_TOOL" predecessor-values --declaration "$ROLLOUT_DECLARATION")

    [[ -d "$APP_BUNDLE" ]] || fail "Missing secret-free staged app bundle: $APP_BUNDLE"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/validate_staged_release.sh"
    verify_release_dsym_uuids_before_signing \
        "$DEBUG_SYMBOLS_DIR" \
        "$APP_BUNDLE" \
        "${RELEASE_DSYM_MAPPINGS[@]}"
    REPOPROMPT_RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        "$CONTROL_PLANE_SCRIPTS_DIR/sign_staged_release.sh"
    prepare_dist
    validate_packaged_legal "$APP_BUNDLE"

    local notary_zip="$TMP_DIR/$ARCHIVE_BASENAME-notarization.zip"
    ditto -c -k --norsrc --keepParent "$APP_BUNDLE" "$notary_zip"
    submit_notarization "$notary_zip"
    xcrun stapler staple "$APP_BUNDLE"
    xcrun stapler validate "$APP_BUNDLE"
    write_final_artifact_manifest
    validate_public_app "$APP_BUNDLE" "$FINAL_ARTIFACT_MANIFEST" "Final Developer ID app" "$SIGNING_TEAM_ID"

    local role primary_artifact
    role="$(python3 "$STABLE_ROLLOUT_TOOL" current-role --declaration "$ROLLOUT_DECLARATION")"
    primary_artifact="$UPDATE_ZIP"
    local distribution_dir="$TMP_DIR/distribution"
    mkdir -p "$distribution_dir"
    ditto "$APP_BUNDLE" "$distribution_dir/$DISTRIBUTION_APP_BUNDLE_NAME"
    if [[ "$role" == transition ]]; then
        primary_artifact="$DIST_DIR/$ARCHIVE_BASENAME.pkg"
        build_notarized_stable_transition_package "$primary_artifact"
    else
        ditto -c -k --norsrc --keepParent "$distribution_dir/$DISTRIBUTION_APP_BUNDLE_NAME" "$UPDATE_ZIP"
        validate_distribution_zip "$UPDATE_ZIP" "$FINAL_ARTIFACT_MANIFEST" "Final distribution" "$SIGNING_TEAM_ID"

        hdiutil create -volname "$DISPLAY_NAME" -srcfolder "$distribution_dir" -ov -format UDZO "$DMG"
        submit_notarization "$DMG"
        xcrun stapler staple "$DMG"
        xcrun stapler validate "$DMG"
    fi

    local enclosure_signature
    enclosure_signature="$(printf '%s' "$SPARKLE_PRIVATE_KEY" |
        "$SIGN_UPDATE" --ed-key-file - -p "$primary_artifact" |
        tr -d '\r\n')"
    [[ -n "$enclosure_signature" ]] || fail "Unable to produce the Sparkle EdDSA signature for the update archive"
    python3 "$STABLE_ROLLOUT_TOOL" generate \
        --policy "$APPLE_IDENTITY_POLICY" \
        --version-env "$ROOT_DIR/version.env" \
        --release-tag "$RELEASE_TAG" \
        --release-commit "$RELEASE_COMMIT" \
        --migration-phase "${REPOPROMPT_IDENTITY_MIGRATION_PHASE:-disabled}" \
        "${predecessor_args[@]}" \
        --enclosure "$primary_artifact" \
        --enclosure-signature "$enclosure_signature" \
        --app-artifact-manifest "$FINAL_ARTIFACT_MANIFEST" \
        --appcast-output "$APPCAST" \
        --manifest-output "$ROLLOUT_MANIFEST"

    local checksum_extras=("$(basename "$primary_artifact")")
    [[ "$role" == transition ]] || checksum_extras+=("$(basename "$DMG")")
    (
        cd "$DIST_DIR"
        shasum -a 256 "${checksum_extras[@]}" \
            "$(basename "$APPCAST")" \
            "$(basename "$FINAL_ARTIFACT_MANIFEST")" \
            "$(basename "$ROLLOUT_MANIFEST")" \
            > "$(basename "$CHECKSUMS")"
    )

    "$CONTROL_PLANE_SCRIPTS_DIR/verify_remote_release_commit.sh" "$RELEASE_TAG" "$RELEASE_COMMIT"
    local release_args=(
        "$RELEASE_TAG"
        "$primary_artifact"
        "$APPCAST"
        "$CHECKSUMS"
        "$FINAL_ARTIFACT_MANIFEST"
        "$ROLLOUT_MANIFEST"
        --verify-tag
        --title "$DISPLAY_NAME $MARKETING_VERSION"
        --generate-notes
        --notes "Release-Commit: \`$RELEASE_COMMIT\`"
        --repo "$GITHUB_REPOSITORY"
        --draft
        --target "$RELEASE_COMMIT"
    )
    [[ "$role" == transition ]] || release_args+=("$DMG")
    local existing_release_state=""
    if existing_release_state="$(gh release view "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --json isDraft --jq .isDraft 2>/dev/null)"; then
        fail "GitHub release $RELEASE_TAG already exists (isDraft=$existing_release_state). Refusing to repeat publish-staged; inspect the existing release."
    fi
    gh release create "${release_args[@]}"
    printf 'Created draft GitHub release assets for %s.\n' "$RELEASE_TAG"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    # The stage and publish modes release RepoPrompt CE. The Make Work workflow signs its own candidate.
    [[ "$IDENTITY_PRODUCT" == repoprompt-ce || "$MODE" == preflight || "$MODE" == artifact ]] ||
        fail "$MODE does not support MAKEWORK_PRODUCT=$IDENTITY_PRODUCT"
    case "$MODE" in
        sync-cli-version) sync_mcp_cli_version ;;
        preflight) run_preflight ;;
        preflight-tip) run_tip_preflight ;;
        artifact) package_release_candidate ;;
        stage-publish) stage_publish_release ;;
        stage-verify-source) stage_verify_source ;;
        stage-prepare) stage_prepare ;;
        stage-package) stage_package ;;
        stage-validate) stage_validate ;;
        stage-archive) stage_archive ;;
        publish-staged) publish_staged_release ;;
        *) fail "Usage: $0 sync-cli-version|preflight|preflight-tip|artifact|stage-publish|stage-verify-source|stage-prepare|stage-package|stage-validate|stage-archive|publish-staged" ;;
    esac
fi
