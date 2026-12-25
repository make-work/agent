#!/usr/bin/env bash
# Temporary. Starts apps on a generated profile, so it only runs on GitHub's disposable machines.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || { echo 'Runs only on a GitHub-hosted machine' >&2; exit 1; }
exec python3 -B "$(dirname "$0")/build17_launch.py" "$@"
