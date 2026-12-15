#!/bin/bash
# Only the protected job on a disposable hosted macOS runner invokes this script.
set +x
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${GITHUB_REPOSITORY:-} == make-work/agent && ${GITHUB_REF:-} == refs/heads/main &&
   ${GITHUB_REF_PROTECTED:-} == true && ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]]
[[ $STAGE_SHA256 =~ ^[a-f0-9]{64}$ && $GITHUB_SHA =~ ^[a-f0-9]{40}$ ]]
app="$RUNNER_TEMP/RepoPrompt CE.app"
private=$(mktemp -d "$RUNNER_TEMP/makework.XXXXXXXX")
keychain="$private/signing.keychain-db"
restore=0
cleanup() {
    local status=$?
    trap - EXIT
    if (( restore )); then
        security list-keychains -d user -s "${previous[@]}" || status=1
    fi
    if [[ -e $keychain ]]; then
        security delete-keychain "$keychain" || status=1
    fi
    rm -rf "$private" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
case "$1" in
sign)
    password=${DEVELOPER_ID_APPLICATION_P12_PASSWORD:?}
    unset DEVELOPER_ID_APPLICATION_P12_PASSWORD
    printf '%s' "${DEVELOPER_ID_APPLICATION_P12_BASE64:?}" | base64 -D > "$private/app.p12"
    printf '%s' "${REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64:?}" | base64 -D > "$private/app.provisionprofile"
    unset DEVELOPER_ID_APPLICATION_P12_BASE64 REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64
    security list-keychains -d user > "$private/search"
    previous=()
    while IFS= read -r line; do
        [[ $line =~ ^[[:space:]]*\"([^\"]+)\"[[:space:]]*$ ]]
        previous+=("${BASH_REMATCH[1]}")
    done < "$private/search"
    [[ ${#previous[@]} -gt 0 ]]
    restore=1
    ephemeral=$(openssl rand -hex 32)
    security create-keychain -p "$ephemeral" "$keychain"
    security list-keychains -d user -s "$keychain"
    security unlock-keychain -p "$ephemeral" "$keychain"
    security import "$private/app.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
    unset password
    rm "$private/app.p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$ephemeral" "$keychain" >/dev/null
    unset ephemeral
    export SIGN_IDENTITY='Developer ID Application: Make Work Ltd (USTGZADT6L)'
    export REPOPROMPT_PROVISIONING_PROFILE="$private/app.provisionprofile"
    python3 -I Scripts/makework_artifact.py sign "$RUNNER_TEMP/incoming/stage.zip" "$GITHUB_SHA" "$STAGE_SHA256" "$app"
    ;;
notarize)
    ditto -c -k --keepParent "$app" "$private/submit.zip"
    printf '%s' "${NOTARYTOOL_PRIVATE_KEY_BASE64:?}" | base64 -D > "$private/key.p8"
    unset NOTARYTOOL_PRIVATE_KEY_BASE64
    xcrun notarytool submit "$private/submit.zip" --key "$private/key.p8" --key-id "${NOTARYTOOL_KEY_ID:?}" \
        --issuer "${NOTARYTOOL_ISSUER_ID:?}" --wait --timeout 30m --output-format json > "$private/result.json"
    rm "$private/key.p8"
    unset NOTARYTOOL_KEY_ID NOTARYTOOL_ISSUER_ID
    python3 -I Scripts/makework_artifact.py finish "$app" "$RUNNER_TEMP/return" "$GITHUB_SHA" "$STAGE_SHA256" < "$private/result.json"
    ;;
*) exit 1 ;;
esac
