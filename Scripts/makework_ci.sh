#!/bin/bash
# Only protected jobs on disposable hosted macOS runners invoke this script.
set +x
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${GITHUB_REPOSITORY:-} == make-work/agent && ${GITHUB_REF:-} == refs/heads/main &&
   ${GITHUB_REF_PROTECTED:-} == true && ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]] || exit 1
[[ $# == 1 && ${GITHUB_SHA:-} =~ ^[a-f0-9]{40}$ ]] || exit 1
case "$1" in
sign|sign-dmg|notarize|notarize-dmg) [[ ${STAGE_SHA256:-} =~ ^[a-f0-9]{64}$ ]] || exit 1 ;;
notary-status)
    uuid_pattern='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    [[ ${SUBMISSION_ID:-} =~ $uuid_pattern ]] || { echo 'Invalid submission UUID' >&2; exit 1; }
    ;;
*) exit 1 ;;
esac
app="$RUNNER_TEMP/Minibrain Agent.app"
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
sign|sign-dmg)
    password=${DEVELOPER_ID_APPLICATION_P12_PASSWORD:?}
    unset DEVELOPER_ID_APPLICATION_P12_PASSWORD
    printf '%s' "${DEVELOPER_ID_APPLICATION_P12_BASE64:?}" | base64 -D > "$private/app.p12"
    if [[ $1 == sign ]]; then
        printf '%s' "${REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64:?}" | base64 -D > "$private/app.provisionprofile"
    fi
    unset DEVELOPER_ID_APPLICATION_P12_BASE64 REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64
    security list-keychains -d user > "$private/search"
    previous=()
    while IFS= read -r line; do
        [[ $line =~ ^[[:space:]]*\"([^\"]+)\"[[:space:]]*$ ]] || exit 1
        previous+=("${BASH_REMATCH[1]}")
    done < "$private/search"
    [[ ${#previous[@]} -gt 0 ]] || exit 1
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
    if [[ $1 == sign-dmg ]]; then
        python3 -I Scripts/makework_artifact.py sign-dmg "$app" "$RUNNER_TEMP/return"
        exit 0
    fi
    export SIGN_IDENTITY='Developer ID Application: Make Work Ltd (USTGZADT6L)'
    export REPOPROMPT_PROVISIONING_PROFILE="$private/app.provisionprofile"
    python3 -I Scripts/makework_artifact.py sign "$RUNNER_TEMP/incoming/stage.zip" "$GITHUB_SHA" "$STAGE_SHA256" "$app"
    ;;
notarize|notarize-dmg|notary-status)
    if [[ $1 == notarize ]]; then
        ditto -c -k --keepParent "$app" "$private/submit.zip"
        unset SUBMISSION_ID
        request=(submit "$private/submit.zip" --wait --timeout 90m)
    elif [[ $1 == notarize-dmg ]]; then
        unset SUBMISSION_ID
        request=(submit "$RUNNER_TEMP/return/Minibrain-Agent-arm64.dmg" --wait --timeout 90m)
    else
        request=(info "$SUBMISSION_ID")
    fi
    printf '%s' "${NOTARYTOOL_PRIVATE_KEY_BASE64:?}" | base64 -D > "$private/key.p8"
    auth=(--key "$private/key.p8" --key-id "${NOTARYTOOL_KEY_ID:?}" --issuer "${NOTARYTOOL_ISSUER_ID:?}")
    unset NOTARYTOOL_PRIVATE_KEY_BASE64 NOTARYTOOL_KEY_ID NOTARYTOOL_ISSUER_ID
    # A rejected submission can return both a nonzero exit and a useful JSON response.
    result=0
    xcrun notarytool "${request[@]}" "${auth[@]}" --output-format json \
        > "$private/result.json" 2> "$private/notary.stderr" || result=$?
    if (( result != 0 )) && [[ ! -s $private/result.json ]]; then exit "$result"; fi
    fields=$(python3 -I -B - "$private/result.json" "${SUBMISSION_ID:-}" "$1" "$result" <<'PY'
import json, sys, uuid
try:
    with open(sys.argv[1]) as source:
        data = json.load(source)
    identifier = str(uuid.UUID(data['id']))
    if data['id'].lower() != identifier or (sys.argv[2] and identifier != sys.argv[2].lower()):
        sys.exit('Unexpected submission ID')
    # Exit 124 is a client timeout. Apple may only return an ID and a message.
    if sys.argv[3] in ('notarize', 'notarize-dmg') and sys.argv[4] == '124':
        status = 'Timeout'
    else:
        status = data['status']
        if status not in ('Accepted', 'In Progress', 'Invalid', 'Rejected'):
            sys.exit('Unexpected notarization status')
except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
    sys.exit('Malformed notarization response')
print(identifier + '|' + status)
PY
    ) || exit "$((result ? result : 1))"
    identifier=${fields%%|*}
    status=${fields#*|}
    log_result=0
    if [[ $status == Invalid || $status == Rejected ]]; then
        xcrun notarytool log "${SUBMISSION_ID:-$identifier}" "${auth[@]}" \
            > "$private/issues.json" 2>> "$private/notary.stderr" || log_result=$?
        if [[ ! -s $private/issues.json && $log_result == 0 ]]; then log_result=1; fi
    fi
    rm "$private/key.p8"
    unset auth
    # Both fields are canonical or allowlisted. Never copy Apple text into public logs.
    printf '{"id": "%s", "status": "%s"}\n' "$identifier" "$status"
    if [[ $status == Timeout ]]; then
        printf 'timeout_submission_id=%s\n' "$identifier" >> "${GITHUB_OUTPUT:?}"
        exit 124
    fi
    if (( log_result != 0 )); then exit "$log_result"; fi
    if [[ -s $private/issues.json ]]; then
        python3 -I -B - "$private/issues.json" "$identifier" <<'PY'
import json, sys, uuid
from collections import Counter

try:
    with open(sys.argv[1]) as source:
        report = json.load(source)
    if str(uuid.UUID(report['jobId'])) != sys.argv[2] or report['status'] not in ('Invalid', 'Rejected'):
        sys.exit('Unexpected notarization report identity or status')
    issues = report['issues']
    if not isinstance(issues, list):
        sys.exit('Invalid notarization issues')
    counts = Counter()
    for issue in issues:
        severity = issue.get('severity')
        counts[severity if severity in ('error', 'warning', 'note') else 'other'] += 1
    summary = dict(jobId=sys.argv[2], status=report['status'], issue_count=len(issues), severity_counts=counts)
    if 'statusCode' in report:
        code = report['statusCode']
        if type(code) is not int or not 0 <= code <= 2147483647:
            sys.exit('Unexpected notarization status code')
        summary['statusCode'] = code
except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
    sys.exit('Malformed notarization report')
print(json.dumps(summary))
PY
    fi
    if (( result != 0 )); then exit "$result"; fi
    if [[ $1 != notary-status ]]; then
        [[ $status == Accepted ]] || exit 1
        if [[ $1 == notarize ]]; then
            python3 -I Scripts/makework_artifact.py finish "$app" "$RUNNER_TEMP/return" < "$private/result.json"
        else
            python3 -I Scripts/makework_artifact.py finish-dmg "$RUNNER_TEMP/return" "$GITHUB_SHA" "$STAGE_SHA256" < "$private/result.json"
        fi
    fi
    ;;
esac
