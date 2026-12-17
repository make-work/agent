# Make Work QA signing

This local seed starts at upstream `00bd90a416359119c87ceaa95e6dee99f7c4e05a`. Its only intended destination is `make-work/agent`. The 13 upstream workflows live as inert fixtures in `.github/upstream-workflows`. Keep that separation during upstream syncs. The two active workflows, Make Work QA and Make Work Notary Status, are manual and restricted to protected `main`. Upstream release instructions, publishers and the local self-signed installer do not apply to these builds.

## Apple Silicon builds and cache

Make Work QA supports Apple Silicon only. The app and MCP helper must each contain exactly `arm64`. The build omits Sentry and stages only `aarch64-apple-darwin` for Codex. The signer derives the same policy from `--makework` and rejects extra runtime targets. Vendored Sparkle and its helpers keep their verified universal slices. Ordinary release candidates still build both architectures.

Only the credential-free build job restores and saves `.build/public-release-swiftpm`. The key includes the toolchain, dependency manifests, build policy, workflow and commit. A compatible earlier commit can seed a new build. After stage validation and upload, a cache miss or prefix hit saves the new commit’s entry. A cache hit never skips packaging or verification. Select `clean_cache` at dispatch to clear scratch and skip both restore and save for that run. This leaves existing entries unchanged. Signing and qualification use separate runners and never access this cache.

## Identity and custody

Use the explicit macOS App ID `USTGZADT6L.dev.minibrain.agent`, a `Developer ID Application: Make Work Ltd (USTGZADT6L)` identity with its private key, and a matching unexpired Developer ID provisioning profile. The signed claims `com.apple.application-identifier` and `com.apple.developer.team-identifier` are retained. No extra capabilities, Installer certificate or Keychain Sharing are requested. See [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

The `makework-developer-id` mode uses the classic service `dev.minibrain.agent.developer-id.keychain.v1` with one trusted Developer ID requirement. It does not consult the official migration journal or import existing credentials. Keep the service and requirement stable across renewals. Check profile expiry before distribution.

## Local path for an authorized operator

Work from a clean, reviewed commit. With enough disk space, run `REPOPROMPT_RELEASE_ARCHS=arm64 ./conductor release artifact` without signing credentials. Use an absolute, private output directory outside the checkout. The first command prints the stage SHA-256. Check the SHA and digest against independent build evidence before signing. Never install the ad-hoc candidate.

```sh
python3 -I Scripts/makework_artifact.py stage "$OUT/stage.zip" "$REVIEWED_SHA"
python3 -I Scripts/makework_artifact.py check "$OUT/stage.zip" "$REVIEWED_SHA" "$STAGE_SHA256"
```

For local signing, keep the identity in the operator's Keychain. Set `REPOPROMPT_PROVISIONING_PROFILE` to the absolute external profile path and export it. No P12 export is needed locally. Use a new destination.

```sh
export SIGN_IDENTITY='Developer ID Application: Make Work Ltd (USTGZADT6L)'
python3 -I Scripts/makework_artifact.py sign "$OUT/stage.zip" "$REVIEWED_SHA" "$STAGE_SHA256" "$OUT/RepoPrompt CE.app"
```

This stops before notarization. Use only the qualified QA artifact for distribution.

## Public test builds

**Dispatching Make Work QA can make a signed, notarized build publicly downloadable before MCP testing.** [Signed-in GitHub readers can download workflow artifacts](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts). The intermediate remains available until it expires even if qualification fails or is cancelled. Expiration cannot recall copies already downloaded.

| Artifact | Retention | Use |
| --- | --- | --- |
| `unsigned-<run>-<attempt>` | 1 day | Ad-hoc stage for signing only |
| `MakeWork-UNVERIFIED-<run>-<attempt>` | 1 day | Signed transfer awaiting isolated qualification |
| `MakeWork-QA-<run>-<attempt>` | 7 days | Test build uploaded only after successful qualification |

Use only the QA artifact for testing. Both signed artifacts contain the same five files, `MakeWork-signed.zip`, `MakeWork-Agent-arm64.dmg`, `RepoPrompt-artifact-manifest.json`, `SHA256SUMS` and `receipt.json`. Check the outer artifact name and successful run before installing. The inner ZIP name alone cannot establish qualification.

## Read-only preflight

Use `python3 -I Scripts/setup_makework_signing.py --check "$REVIEWED_SHA"` with an independently reviewed full commit SHA. The read-only check accepts an empty inventory or exactly the six configured names below. It checks GitHub policy and metadata without reading secret values or signing files, prompting for signing inputs or writing secrets.

A nonzero exit identifies the evidence category without printing responses, secret names or input values. An empty repository cannot pass the protected `main` and SHA check. Missing API access also blocks the check. Investigate the named category before relying on the result.

## First-time setup

1. Review the entire immutable revision including the workflow, action pins, dependencies, signing scripts and setup helper. Record its full 40-character lowercase commit SHA independently of the live branch query. Never derive the approval value from the current remote head during setup.
2. Require public `make-work/agent`, default branch `main`, and `crstdr` as sole repository administrator. The helper supports [classic branch protection](https://docs.github.com/en/rest/branches/branch-protection) on `main`. Enforce it for admins, disable force pushes and deletion, require a pull request for every change including workflows, leave PR bypass users, teams and apps empty and restrict pushes and merges to `crstdr` alone. Set the required approving review count to exactly zero and turn off mandatory approval of the most recent reviewable push. Both REST fields must be present. Only when REST omits `bypass_pull_request_allowances` does the helper query the effective GraphQL branch protection rule. It requires the exact repository, default branch `main`, reviewed commit OID and a bypass allowance count of zero. Missing rules, errors and partial results fail the check. Review changes before merging. There is no per-run approval. Ruleset-only protection, missing API fields and unreadable policy evidence stop setup.
3. Require environment `makework-signing`, one custom deployment policy for branch `main`, no tag rules, no required reviewers and admin bypass off. First-time provisioning requires an empty secret inventory. Keep workflow and signing code changes under review because dispatch can immediately use environment secrets.
4. On the operator Mac use an authenticated GitHub CLI with access to read this evidence and manage environment secrets. After verifying the preflight and obtaining authorization, run `python3 -I Scripts/setup_makework_signing.py "$REVIEWED_SHA"` once in an interactive terminal. Avoid concurrent environment changes. The helper checks visibility, main SHA, protections and inventory before prompting and before every write. It cannot establish who reviewed the supplied SHA.
5. Supply canonical absolute paths to owner-controlled regular files outside Git checkouts. Symlinks, hard links and group or world writable files are refused. Use the original `AuthKey_<KeyID>.p8` filename. The hidden prompts also request the export password and issuer UUID. The helper inspects the encrypted P12 in memory with macOS OpenSSL, checks the public key against the certificate, checks the Developer ID label, team, expiry and certificate membership in the decoded profile, and parses the P8. Incompatible tool output stops setup. These local checks cannot prove revocation status, notary access or Apple acceptance. No plaintext files are created. The helper sends values via [GitHub CLI standard input](https://cli.github.com/manual/gh_secret_set).

| Environment secret | Input |
| --- | --- |
| `DEVELOPER_ID_APPLICATION_P12_BASE64` | Encrypted Developer ID Application P12 |
| `DEVELOPER_ID_APPLICATION_P12_PASSWORD` | Export password |
| `REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64` | Original `.provisionprofile` |
| `NOTARYTOOL_PRIVATE_KEY_BASE64` | Dedicated App Store Connect team P8 for notarization |
| `NOTARYTOOL_KEY_ID` | Team key ID from filename |
| `NOTARYTOOL_ISSUER_ID` | App Store Connect issuer UUID |

GitHub secret writes are separate operations. Setup rechecks inventory before each write but cannot atomically exclude concurrent changes. A failure can leave a partial inventory. Inspect names privately before recovery. The helper never deletes or intentionally replaces secrets. The disposable Keychain password is generated inside the job.

## QA gates

Dispatch Make Work QA only for reviewed protected `main`. The signing job starts automatically after a successful build and has a 220-minute limit. It revalidates the stage, removes its disposable Keychain before notarization and never launches the app. The client waits up to 90 minutes per submission. After stapling the app and creating the installer-compatible ZIP, the signer copies the app and an Applications link into a compressed read-only HFS+ disk image. A fresh disposable Keychain signs the image with the same Developer ID certificate. The image gets its own notarization and staple. Only a successful `Accepted` response with a submission UUID permits stapling. Rejections with a valid ID trigger an issue report and fail the job.

### Check an existing submission

On client timeout (exit 124), the job prints the validated submission UUID and `Timeout` when Apple returns an ID, even if the response omits `status`. Apple may still be processing the submission. Before resubmitting, dispatch **Make Work Notary Status** (`makework-notary-status.yml`) on `main` with the original `submission_id` UUID. The 15-minute job uses only the three notary credentials. A successful lookup does not resume a timed-out job, staple an app or upload artifacts.

Public output includes only the UUID and validated status. For `Invalid` or `Rejected`, a report with a matching job ID can also include the rejection status, numeric status code and issue counts by severity. Raw diagnostics, messages and paths stay private and are deleted during cleanup.

The signer checks the five regular files, checksums, reviewed SHA and stage digest before uploading the UNVERIFIED artifact. The qualification job downloads that immutable artifact by ID. It obtains the receipt SHA-256 from the signing job and the stage SHA-256 from the build job independently of the download. A separate runner without signing credentials checks the receipt, ZIP and manifest hashes, extracted bundle, signatures, entitlements, profile, staple and Gatekeeper before running MCP smoke. The arm64 helper must be signed as `repoprompt-mcp` with the app certificate and team and carry no entitlements. The job rechecks the file set and hashes after smoke before uploading QA. The same receipt pins the stapled image digest (`dmg`) and its submission UUID (`dmg_notary`). Before smoke, qualification checks the image signature, staple and Gatekeeper, mounts it read-only, checks the Applications link and signed app, and compares the full mounted app manifest including executable SHA-256 values. It detaches the image even on verification failure.

## Optional GitHub Release

QA alone creates no tag or release. Obtain explicit authorization for the new tag and public release before enabling `publish_release` on protected `main`. Leave `prerelease` enabled unless a regular release is intended. An empty `release_tag` selects `v<marketing_version>-b<build_number>-<first eight commit digits>`. Custom tags must match `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$` and cannot contain `..` or end in `.` or `.lock`.

Only the separate publish job has repository contents write access. It downloads the qualified artifact by ID, checks it against the signing receipt digest and build stage digest, then creates a new tag at the reviewed commit. Existing tags stop publication. If publication fails after tag creation, inspect the tag and any draft before planning recovery. The workflow never replaces or deletes a tag. The release includes the DMG, ZIP, manifest and `SHA256SUMS`. Download all four together to run `shasum -a 256 -c SHA256SUMS`.

For manual installation, open the DMG and drag `RepoPrompt CE.app` to Applications. The publish summary and seven-day `MakeWork-Cask-<run>-<attempt>` artifact provide `make-work-agent.rb` for review in `make-work/homebrew-tap/Casks/`. Reproduce it from the verified QA directory with `python3 -I Scripts/makework_artifact.py render-cask "$OUT/return" "$TAG" > make-work-agent.rb`. No tap or update feed is changed.

## Installation checks

Before daily adoption, verify two distinct builds on supported Macs using disposable test data and a non-sensitive credential. Confirm persistence and permission behavior after restart, including locked Keychain behavior. Prompt-free operation is unproven. Re-enter credentials, permissions and remote pairing deliberately. Defaults start fresh. Reselect any custom storage location before opening workspaces. CE workspace data, saved prompts, `repoprompt-ce://` and the release MCP socket are shared. Avoid concurrent writers and check the URL handler, direct headless preferences and bundled helper path. Stop on an existing socket owner. Verify both Stable and Tip remain disabled, even with previously enabled preferences. Replacing or launching a production app requires separate approval.
