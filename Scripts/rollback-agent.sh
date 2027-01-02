#!/bin/bash -p
# Local, one-step production rollback. Never start, stop or delete an app.
set -u -o pipefail
export PATH=/usr/bin:/bin LC_ALL=C
unset CDPATH GLOBIGNORE
umask 077

usage() {
    printf '%s\n' 'Usage: rollback-agent.sh [--apply] ["/absolute/path/Minibrain Agent.app"]' \
        'Preview by default. Omit the path to use .rollback-<previous build>.noindex/Minibrain Agent.app beside this script.' \
        'Quit the app and helpers first. Run without sudo. Nothing will be launched.' \
        'Requires completed setup and compatible settings. Build 86 cannot use fresh 87 profiles or schema 16.' \
        '--apply asks before replacing /Applications/Minibrain Agent.app (release 92 to release 91, release 91 to release 90, release 90 to release 89, release 89 to build 88, 88 to 87 or 87 to 86).' \
        'Both originals are kept. Existing grants and changes persist.'
}
die() { printf 'Rollback stopped: %s\n' "$1" >&2; exit 1; }
apply=no
case ${1-} in
    --help|-h) usage; exit 0 ;;
    --apply) apply=yes; shift ;;
esac
[[ $# == 0 || ( $# == 1 && $1 == /* ) ]] || { usage >&2; exit 2; }
(( UID == EUID && UID != 0 )) || die 'Run without elevated privileges.'
apps=/Applications
name='Minibrain Agent.app'
target=$apps/$name
bundle=dev.minibrain.agent
explicit=${1-}
# Resolve the account home without trusting HOME or reading preferences/custom workspace storage.
home=$(/usr/bin/env -i /bin/bash -p -c 'printf "%s" ~') || die 'Cannot resolve home.'
[[ $home == /* && $home != / ]] || die 'Cannot resolve home.'
state="$home/Library/Application Support/Minibrain Agent"
receipt=$state/profile.json
settings=$state/Settings/globalSettings.json

absent() { [[ ! -e $1 && ! -L $1 ]]; }
identity() { /usr/bin/stat -f '%d:%i' "$1"; }
plain() {
    local p=$1
    [[ $p == /* && $p != *//* && $p != */./* && $p != */../* && $p != *[[:cntrl:]]* ]] || return 1
    while [[ -n $p ]]; do
        [[ ! -L $p ]] || return 1
        p=${p%/*}
    done
}
resolve() {
    local dir here candidate=$explicit
    if [[ -z $candidate ]]; then
        [[ ! -L ${BASH_SOURCE[0]} ]] || return 1
        here=$(cd -- "$(/usr/bin/dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 1
        [[ -r $here && ! $here -ef $apps ]] || return 1
        for dir in "$here"/.rollback-*.noindex; do
            local base=${dir##*/}
            [[ $base =~ ^\.rollback-[0-9]+\.noindex$ ]] || continue
            [[ -d $dir && ! -L $dir && -x $dir ]] || return 1
            absent "$dir/$name" && continue
            case $base in
                ".rollback-$to.noindex") candidate=$dir/$name ;;
                .rollback-8[678].noindex|.rollback-9[012].noindex)
                    local sibling=${base#.rollback-}
                    verify "$dir/$name" "${sibling%.noindex}" >/dev/null || return 1 ;;
                *) return 1 ;;
            esac
        done
    fi
    [[ ${candidate##*/} == "$name" && $candidate != *.[aA][pP][pP]/* ]] && plain "$candidate" &&
        [[ -d $candidate && ! $candidate -ef $target ]] && printf '%s' "$candidate"
}
idle() {
    # comm, not argv or the short process name. Keep embedded spaces; pipefail
    # rejects a failed ps even if it produced a partial list of plausible rows.
    /bin/ps -A -ww -o pid=,comm= 2>&1 | /usr/bin/awk '
        !sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "") || !NF {bad=1; next}
        {sub(/[[:space:]]+$/, ""); $0=tolower($0)}
        /^\/[^\/[:space:]]/ {paths=1}
        /^(minibrainagent|minibrain-agent-mcp|repoprompt-mcp|unknown|\(unknown\)|<unknown>|\?+|-)$/ {bad=1}
        /\/contents\/macos\/minibrainagent$/ {busy=1}
        sub(/^.*\/minibrain agent\.app\/contents\//, "") {
            if ($0 == "macos/repoprompt-mcp" || $0 == "macos/minibrain-agent-mcp" ||
                index($0, "frameworks/sparkle.framework/")==1 ||
                index($0, "resources/bundledruntimes/codex/")==1) busy=1
        }
        END {exit (bad || busy || !paths)}'
}
field() {
    # Suppress plutil's terminator and protect any newline in the value from $().
    local value
    value=$(/usr/bin/plutil -extract "$2" raw -expect "${3:-string}" -n -o - "$1" 2>/dev/null && printf .) || return 1
    [[ $value != *[[:cntrl:]]* ]] && printf '%s' "${value%.}"
}

header_ids() { /usr/bin/stat -f '%d:%i:%u:%p:%l:%z:%.9Fm:%.9Fc' "$receipt" "$settings"; }

# Wrap the root dictionary because plutil needs a nonempty key path. Require
# positive proof of the settled key set: requiresOverseerOptIn outlives Setup.
settled_keys() {
    local keys expected=$'createdAt\ndomain\nkind\nphase\ntransactionID\nversion'
    keys=$({ printf '{"receipt":'; /bin/cat "$receipt" && printf '}'; } |
        /usr/bin/plutil -extract receipt raw -expect dictionary -o - - | /usr/bin/sort) || return 1
    [[ $keys == "$expected" ]] ||
        [[ $1 == imported && $keys == $'chooserPending\n'"$expected" && $(field "$receipt" chooserPending bool) == false ]] ||
        [[ $to != 86 && $1 == fresh && $keys == $'createdAt\ndomain\nkind\nphase\nrequiresOverseerOptIn\ntransactionID\nversion' &&
           $(field "$receipt" requiresOverseerOptIn bool) == true ]]
}

compatible() {
    local p mode kind uuid stamp v
    plain "$receipt" && plain "$settings" || return 1
    for p in "$home" "$home/Library" "$home/Library/Application Support" "$state" "$state/Settings" "$receipt" "$settings"; do
        [[ -O $p && -r $p ]] && mode=$(/usr/bin/stat -f '%Op' "$p") && [[ $mode =~ ^[0-7]+[0145][0145]$ ]] || return 1
        if [[ $p == "$receipt" || $p == "$settings" ]]; then
            [[ -f $p && $(/usr/bin/stat -f '%l' "$p") == 1 ]] || return 1
        else
            [[ -d $p && -x $p ]] || return 1
        fi
    done
    local size before
    size=$(/usr/bin/stat -f '%z' "$receipt") && (( size > 0 && size <= 65536 )) || return 1
    before=$(header_ids) || return 1
    # plutil also accepts non-JSON plists.
    /usr/bin/awk 'NF {exit ($0 !~ /^[[:space:]]*\{/)}' "$settings" || return 1
    [[ $(field "$receipt" version integer) == 1 && $(field "$receipt" domain) == "$bundle" &&
       $(field "$receipt" phase) == ready ]] || return 1
    kind=$(field "$receipt" kind) && [[ $kind == fresh || $kind == imported ]] && settled_keys "$kind" || return 1
    uuid=$(field "$receipt" transactionID) && [[ $uuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || return 1
    stamp=$(field "$receipt" createdAt) && [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] &&
        [[ $(/bin/date -ju -f '%Y-%m-%dT%H:%M:%SZ' "$stamp" '+%Y-%m-%dT%H:%M:%SZ') == "$stamp" ]] || return 1
    v=$(field "$settings" schemaVersion integer) && [[ $v =~ ^([1-5]|[7-9]|1[0-5])$ || ( $to != 86 && $v == 16 ) ]] &&
        [[ $(field "$settings" schemaLineage) == repoprompt-ce.global-settings ]] || return 1
    [[ $(header_ids) == "$before" ]] && printf '%s' "$before"
}

# Scripts/makework_artifact.py: deep validation plus independent requirements on both signatures.
signed_hash() {
    local req details
    req="anchor apple generic and identifier \"$2\" and certificate leaf[subject.OU] = \"USTGZADT6L\""
    req+=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.CN] = "Developer ID Application: Make Work Ltd (USTGZADT6L)"'
    /usr/bin/codesign --verify --strict --all-architectures "-R=$req" "$1" || return 1
    details=$(/usr/bin/codesign -d --arch arm64 --verbose=4 "$1" 2>&1) || return 1
    printf '%s\n' "$details" | /usr/bin/awk -F= '/^TeamIdentifier=USTGZADT6L$/ {team=1} /^CDHash=/ {hash=$2}
        END {if (!team || length(hash)!=40 || hash !~ /^[0-9a-fA-F]+$/) exit 1; print hash}'
}
verify() {
    local app=$1 info=$1/Contents/Info.plist bin=$1/Contents/MacOS p
    plain "$app" && [[ -d $app && ! -L $app/Contents && -f $info && ! -L $info && -d $bin && ! -L $bin ]] || return 1
    local helper=$bin/repoprompt-mcp canonical=$bin/minibrain-agent-mcp
    if [[ -e $canonical || -L $canonical ]]; then
        [[ -L $helper && $(/usr/bin/readlink "$helper") == "${canonical##*/}" &&
           $helper -ef $canonical ]] || return 1
        helper=$canonical
    fi
    for p in "$bin/MinibrainAgent" "$helper"; do
        [[ -f $p && -x $p && ! -L $p ]] || return 1
    done
    # Build 90 is always release 89, build 91 release 90 and build 92 release 91. Only the installed app can have a later build.
    case $2 in
        8[678]) ;;
        90) [[ $(field "$info" MakeWorkRelease) == 89 ]] || return 1 ;;
        91) [[ $(field "$info" MakeWorkRelease) == 90 ]] || return 1 ;;
        92) [[ $(field "$info" MakeWorkRelease) == 91 ]] || return 1 ;;
        *) [[ $(field "$info" MakeWorkRelease) == "$release" ]] || return 1 ;;
    esac
    [[ $(field "$info" CFBundleIdentifier) == "$bundle" && $(field "$info" CFBundleVersion) == "$2" &&
       $(field "$info" CFBundleExecutable) == MinibrainAgent && $(field "$info" CFBundleName) == 'minibrain Agent' &&
       $(field "$info" CFBundleDisplayName) == 'minibrain Agent' && $(field "$info" RepoPromptSigningMode) == makework-developer-id &&
       $(field "$info" RepoPromptIdentityMigrationPhase) == disabled && $(field "$info" RepoPromptDebugSecureStorageBackend) == keychain ]] &&
        /usr/bin/codesign --verify --deep --strict --all-architectures "$app" &&
        signed_hash "$app" "$bundle" && signed_hash "$helper" repoprompt-mcp
}

plain "$apps" && [[ -d $apps && -w $apps && -x $apps && -r $apps ]] || die 'Applications is unsafe or not writable.'
idle || die 'App/helper running or process state unknown.'
apps_id=$(identity "$apps") && old_id=$(identity "$target") || die 'Missing app.'
[[ ${old_id%%:*} == "${apps_id%%:*}" ]] || die 'Installed app is not on the Applications volume.'
info=$target/Contents/Info.plist
plain "$info" && [[ -f $info ]] && from=$(field "$info" CFBundleVersion) || die 'Cannot read installed build.'
expected="build $from" release=
case $from in
    88) to=87 ;;
    87) to=86 ;;
    *) [[ $from =~ ^[1-9][0-9]{1,3}$ ]] && (( from >= 89 )) || die 'Expected signed Make Work release 92, 91, 90 or 89, or build 88 or 87 installed.'
       release=89 to=88
       case $(field "$info" MakeWorkRelease) in
           90) (( from > 90 )) && release=90 to=90 ;;
           91) (( from > 91 )) && release=91 to=91 ;;
           92) (( from > 92 )) && release=92 to=92 ;;
       esac
       expected="release $release (build $from)" ;;
esac
# "90", "91" and "92" are each a release and a build, so messages from release 90 on always say which one they mean.
unit=build Unit=Build old=$from new=$to old_label=$from new_label=$to confirmation="ROLLBACK $from TO $to"
if [[ $release == 9[012] ]]; then
    unit=release Unit=Release old=$release new=$((release - 1))
    old_label="release $old, build $from" new_label="release $new, build $to"
    confirmation="ROLLBACK RELEASE $old TO RELEASE $new"
fi
old_sig=$(verify "$target" "$from") || die "Expected signed Make Work $expected installed."
source_app=$(resolve) || die "Supply exactly one distinct, non-symlinked staged app for $unit $new."
source_id=$(identity "$source_app") && new_sig=$(verify "$source_app" "$to") || die "Expected signed Make Work $unit $new staged."
headers=$(compatible 2>/dev/null) || die "Missing, unsafe, pending or incompatible production profile/settings for $unit $new."
printf 'Replace %s (%s) with a verified copy of %s (%s).\n' "$target" "$old_label" "$source_app" "$new_label"
if [[ $to == 87 ]]; then
    printf '%s\n' 'Build 87 can resume Codex, Claude Code and Antigravity even if switched off.' \
        'Mixed GLM, Kimi and custom choices become all off. Saving settings in 87 can reset the split.' \
        'In 87, use one editor for custom HTTP credentials. A stale editor can restore revoked consent.' \
        'Rollback grants no permissions. Map permission for routine model changes ends when the app quits.'
fi
if [[ $release == 90 ]]; then
    printf '%s\n' 'If you switched provider in release 90 and have not sent a message in that chat since, release 89 can leave its most recent turns out of the handover.'
fi
if [[ $release == 91 ]]; then
    printf '%s\n' 'If you saved or changed a Custom API in release 91, release 90 limits its replies to 8192 tokens until you set another limit there.'
    # Build 92 is 91-alpha.1; later release 91 builds keep the other messages of a shortened turn.
    if (( from >= 93 )); then
        printf '%s\n' 'Release 90 keeps only the final message of a shortened turn. Chats saved in release 90 lose the other messages this version kept there, and they do not come back.'
    fi
fi
if [[ $release == 92 ]]; then
    printf '%s\n' 'Release 91 keeps only the final message of a shortened turn. Chats saved in release 91 lose the other messages release 92 kept there, and they do not come back.'
fi
printf '%s\n' 'Both originals are kept. Existing grants (including Full Access) and changes persist.' \
    'Keep the app and helpers closed. Nothing will be launched.'
[[ $apply == yes ]] || { printf 'Preview only. Use --apply to proceed.\n'; exit 0; }
[[ -t 0 && -t 1 ]] || die 'Interactive terminal required.'
printf 'Type %s to confirm: ' "$confirmation"
IFS= read -r reply && [[ $reply == "$confirmation" ]] || die 'Not confirmed.'

same() { local id; plain "$1" && id=$(identity "$1") && [[ $id == "$2" ]]; }
valid() { local sig; same "$1" "$2" && sig=$(verify "$1" "$3") && [[ $sig == "$4" ]] && same "$1" "$2"; }
ready() {
    local check
    same "$apps" "$apps_id" && [[ $(resolve) == "$source_app" ]] &&
        valid "$source_app" "$source_id" "$to" "$new_sig" && valid "$target" "$old_id" "$from" "$old_sig" &&
        check=$(compatible 2>/dev/null) && [[ $check == "$headers" ]] && idle
}
ready || die 'State changed since preview.'
token=$(/usr/bin/uuidgen) || die 'Cannot allocate backup name.'
backup=$apps/.rollback-$from-$token.noindex
stage=$backup/new
/bin/mkdir -m 700 "$backup" || die 'Cannot reserve private backup.'
printf 'Recovery directory: %s (%s at its root, working copy under new/).\n' "$backup" "$old_label"
/bin/mkdir -m 700 "$stage" && backup_id=$(identity "$backup") && stage_id=$(identity "$stage") || die 'Cannot reserve staging directory.'
private_dirs() {
    [[ ${backup_id%%:*} == "${apps_id%%:*}" && ${stage_id%%:*} == "${apps_id%%:*}" ]] &&
        same "$apps" "$apps_id" && same "$backup" "$backup_id" && same "$stage" "$stage_id"
}
private_dirs && absent "$stage/$name" && /usr/bin/ditto "$source_app" "$stage/$name" || die 'Copy failed. Installed app untouched.'
ready && private_dirs && copy_id=$(identity "$stage/$name") && [[ $copy_id != "$source_id" && ${copy_id%%:*} == "${apps_id%%:*}" ]] &&
    valid "$stage/$name" "$copy_id" "$to" "$new_sig" || die 'Copy verification failed or state changed.'

# Give mv the parent, NEVER the final .app: a racing directory must not turn
# the destination into App.app/App.app. -n can skip with success; prove the move.
move_app() {
    # Only the verified original can fill an empty slot without a working ps.
    [[ $1 == "$backup" && $2 == "$apps" && $3 == "$old_id" ]] || idle || return 1
    private_dirs && same "$1/$name" "$3" && absent "$2/$name" &&
        /bin/mv -n "$1/$name" "$2/" && absent "$1/$name" && same "$2/$name" "$3"
}
restore() {
    private_dirs || return 1
    same "$target" "$old_id" && return 0
    valid "$backup/$name" "$old_id" "$from" "$old_sig" || return 1
    if ! absent "$target"; then
        same "$target" "$copy_id" && move_app "$apps" "$stage" "$copy_id" || return 1
    fi
    move_app "$backup" "$apps" "$old_id" && valid "$target" "$old_id" "$from" "$old_sig"
}
on_failure() {
    trap - EXIT
    trap '' HUP INT TERM
    if restore; then printf '%s %s is in place.\n' "$Unit" "$old" >&2
    else printf 'Automatic recovery unsafe or incomplete. Do not launch. Inspect %s and %s.\n' "$target" "$backup" >&2; fi
    exit 1
}
trap on_failure EXIT
trap 'exit 1' HUP INT TERM
[[ $(header_ids 2>/dev/null) == "$headers" ]] && same "$source_app" "$source_id" &&
    move_app "$apps" "$backup" "$old_id" && move_app "$stage" "$apps" "$copy_id" &&
    valid "$target" "$copy_id" "$to" "$new_sig" && valid "$backup/$name" "$old_id" "$from" "$old_sig" &&
    same "$source_app" "$source_id" && [[ $(compatible 2>/dev/null) == "$headers" ]] && idle || die 'Move or final verification failed.'
trap - EXIT HUP INT TERM
printf '%s %s installed, not launched. %s %s retained at %s/%s.\n' "$Unit" "$new" "$Unit" "$old" "$backup" "$name"
