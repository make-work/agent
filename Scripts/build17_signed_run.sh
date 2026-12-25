#!/usr/bin/env bash
# Temporary. Usage: Scripts/build17_signed_run.sh RUN_ID
# Starts the signed launch check for a release run whose signed app is uploaded. Works while that run waits or after it stops.
set -euo pipefail
cd "$(dirname "$0")/.."
repository=make-work/agent branch=ci/build17-launch file=.github/workflows/build17-signed.yml
run=${1:?release run ID}
[[ $run =~ ^[0-9]+$ ]] || { echo 'The run ID is a number' >&2; exit 1; }
[[ $(git branch --show-current) == "$branch" && -z $(git status --porcelain) ]] || { echo "Needs a clean checkout of $branch" >&2; exit 1; }
IFS=$'\t' read -r commit attempt path < <(gh api "repos/$repository/actions/runs/$run" --jq '[.head_sha, .run_attempt, .path] | @tsv')
[[ $path == .github/workflows/makework-qa.yml ]] || { echo "Run $run is not a release run: $path" >&2; exit 1; }
artifact="MakeWork-UNVERIFIED-$run-$attempt"
found=$(gh api "repos/$repository/actions/runs/$run/artifacts?name=$artifact" --jq '[.artifacts[] | select(.expired | not)] | length')
[[ $found == 1 ]] || { echo "$artifact is not there yet" >&2; exit 1; }
sed -i '' -E "s/^(  SIGNED_RUN: ).*/\1'$run'/; s/^(  SIGNED_ATTEMPT: ).*/\1'$attempt'/; s/^(  APP_COMMIT: ).*/\1$commit/" "$file"
git diff -U0 "$file"
git diff --quiet "$file" && { echo 'The workflow already names this run; re-run it instead' >&2; exit 1; }
[[ ${CHECK_ONLY:-} ]] && { git checkout -q -- "$file"; exit; }
git commit -q -m "Open a build 73 profile with the signed app from run $run" "$file"
gitleaks git --redact --no-banner --log-opts=-1 .
git push "https://github.com/$repository.git" "$branch:$branch"
echo "Started for commit $commit, attempt $attempt"
