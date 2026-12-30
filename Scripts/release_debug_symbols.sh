#!/usr/bin/env bash
# Shared deterministic dSYM policy for public release lanes.

# Each pair names a dSYM and its executable path relative to the app's Contents.
configure_release_dsym_mappings() {
    local app_name="$1" helper="${2:-repoprompt-mcp}"
    RELEASE_DSYM_MAPPINGS=(
        "$app_name.dSYM" "MacOS/$app_name"
        "$helper.dSYM" "MacOS/$helper"
        "Sparkle.framework.dSYM" "Frameworks/Sparkle.framework/Versions/B/Sparkle"
    )
}

release_dsyms_fail() {
    printf 'ERROR: %s\n' "$*" >&2
    return 1
}

require_release_dsyms() {
    local symbols_dir="$1"
    shift
    (( $# > 0 && $# % 2 == 0 )) ||
        release_dsyms_fail "Debug-symbol policy requires dSYM/executable name pairs" || return 1
    [[ -d "$symbols_dir" && ! -L "$symbols_dir" ]] ||
        release_dsyms_fail "Release staging did not produce a real debug-symbol directory at $symbols_dir" ||
        return 1

    local nested_symlink
    nested_symlink="$(find "$symbols_dir" -type l -print -quit)"
    [[ -z "$nested_symlink" ]] ||
        release_dsyms_fail "Debug symbols must not contain symlinks: $nested_symlink" || return 1

    local dsym_name executable_path dsym_dir dwarf_payload
    while (( $# > 0 )); do
        dsym_name="$1"
        executable_path="$2"
        shift 2
        dsym_dir="$symbols_dir/$dsym_name"
        dwarf_payload="$dsym_dir/Contents/Resources/DWARF/${executable_path##*/}"
        [[ -d "$dsym_dir" && ! -L "$dsym_dir" ]] ||
            release_dsyms_fail "Release staging is missing required debug symbols: $dsym_dir" ||
            return 1
        [[ -f "$dwarf_payload" && ! -L "$dwarf_payload" ]] ||
            release_dsyms_fail "Release staging is missing required dSYM payload: $dwarf_payload" ||
            return 1
    done
}

stage_release_dsyms() {
    local symbols_dir="$1"
    local staged_symbols_dir="$2"
    shift 2
    require_release_dsyms "$symbols_dir" "$@" || return 1
    command -v ditto >/dev/null 2>&1 ||
        release_dsyms_fail "Missing required command: ditto" || return 1
    mkdir -p "$(dirname "$staged_symbols_dir")"
    ditto "$symbols_dir" "$staged_symbols_dir"
}

release_dsym_uuid_set() {
    local dwarfdump_bin="$1"
    local binary_path="$2"
    local label="$3"
    local raw line uuid_lines=""
    local uuid_pattern='^UUID:[[:space:]]+([[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12})[[:space:]]+\([^)]+\)[[:space:]]+.+$'
    raw="$("$dwarfdump_bin" --uuid "$binary_path" 2>/dev/null)" ||
        release_dsyms_fail "Unable to read Mach-O UUIDs for $label" || return 1

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" =~ $uuid_pattern ]]; then
            uuid_lines+="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:lower:]' '[:upper:]')"$'\n'
        else
            release_dsyms_fail "Malformed Mach-O UUID output for $label"
            return 1
        fi
    done <<< "$raw"

    [[ -n "$uuid_lines" ]] ||
        release_dsyms_fail "Mach-O UUID output was empty for $label" || return 1
    printf '%s' "$uuid_lines" | LC_ALL=C sort -u
}

# UUID validation intentionally lives only at the extracted staged-sign boundary.
# Secret-free staging remains portable and performs structural payload checks only.
verify_release_dsym_uuids_before_signing() {
    local symbols_dir="$1"
    local app_bundle="$2"
    shift 2
    require_release_dsyms "$symbols_dir" "$@" || return 1

    local dwarfdump_bin="${REPOPROMPT_DWARFDUMP_BIN:-dwarfdump}"
    command -v "$dwarfdump_bin" >/dev/null 2>&1 ||
        release_dsyms_fail "Missing required command: $dwarfdump_bin" || return 1

    local dsym_name executable_path dwarf_payload staged_executable symbol_uuids executable_uuids
    while (( $# > 0 )); do
        dsym_name="$1"
        executable_path="$2"
        shift 2
        dwarf_payload="$symbols_dir/$dsym_name/Contents/Resources/DWARF/${executable_path##*/}"
        staged_executable="$app_bundle/Contents/$executable_path"
        [[ -f "$staged_executable" && ! -L "$staged_executable" ]] ||
            release_dsyms_fail "Missing staged executable for dSYM UUID validation: $executable_path" ||
            return 1
        symbol_uuids="$(release_dsym_uuid_set "$dwarfdump_bin" "$dwarf_payload" "$dsym_name payload")" ||
            return 1
        executable_uuids="$(release_dsym_uuid_set "$dwarfdump_bin" "$staged_executable" "$executable_path executable")" ||
            return 1
        [[ "$symbol_uuids" == "$executable_uuids" ]] ||
            release_dsyms_fail "dSYM UUIDs do not match staged executable: $dsym_name -> $executable_path" ||
            return 1
    done
}
