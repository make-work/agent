#!/usr/bin/env bash
set -euo pipefail

APP_BUNDLE="${1:-}"
SMOKE_LABEL="${2:-Embedded MCP helper}"
# The command the compiled product calls itself, when the caller knows which product it expects.
EXPECTED_COMMAND="${3:-}"

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

[[ -n "$APP_BUNDLE" ]] || fail "Usage: $0 <app-bundle> [label]"
[[ -d "$APP_BUNDLE" ]] || fail "Missing app bundle: $APP_BUNDLE"

HELPER_NAME="${4:-repoprompt-mcp}"
MCP_HELPER="$(python3 - "$APP_BUNDLE" "$HELPER_NAME" <<'PYTHON'
import stat
import sys
from pathlib import Path

app = Path(sys.argv[1]).resolve(strict=True)
helper = (app / "Contents" / "MacOS" / sys.argv[2]).resolve(strict=True)
if not helper.is_relative_to(app):
    raise SystemExit(f"ERROR: canonical MCP helper escapes app bundle: {helper}")
mode = helper.lstat().st_mode
if not stat.S_ISREG(mode) or not mode & 0o111:
    raise SystemExit(f"ERROR: canonical MCP helper is not an executable regular file: {helper}")
print(helper)
PYTHON
)"
[[ -n "$MCP_HELPER" ]] || fail "Could not resolve contained executable MCP helper"

status=0
version="$("$MCP_HELPER" --version)" || status=$?
printf '%s\n' "$version"
(( status == 0 )) ||
    fail "$SMOKE_LABEL failed --version smoke (exit $status): $MCP_HELPER"
[[ -z "$EXPECTED_COMMAND" || "$version" == "$EXPECTED_COMMAND ($HELPER_NAME) "* ]] ||
    fail "$SMOKE_LABEL is not $EXPECTED_COMMAND: $version"

if [[ "$HELPER_NAME" != repoprompt-mcp ]]; then
    legacy="$APP_BUNDLE/Contents/MacOS/repoprompt-mcp"
    [[ -L "$legacy" && "$legacy" -ef "$MCP_HELPER" ]] || fail "Incorrect legacy helper: $legacy"
    legacy_version="$("$legacy" --version)" || fail "Legacy helper failed --version"
    [[ "$legacy_version" == "$version" ]] || fail "Legacy helper version mismatch"
fi

printf 'OK: %s passed --version smoke.\n' "$SMOKE_LABEL"
