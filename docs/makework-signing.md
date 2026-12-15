# Make Work QA signing

This local seed starts at upstream `00bd90a416359119c87ceaa95e6dee99f7c4e05a`. Its only intended destination is `make-work/agent`. The 13 upstream workflows live as inert fixtures in `.github/upstream-workflows`. Keep that separation during upstream syncs. The only active workflow is manual Make Work QA. Upstream release instructions, publishers and the local self-signed installer do not apply to these builds.

## Identity and custody

Use the explicit macOS App ID `USTGZADT6L.dev.minibrain.agent`, a `Developer ID Application: Make Work Ltd (USTGZADT6L)` identity with its private key, and a matching unexpired Developer ID provisioning profile. The signed claims `com.apple.application-identifier` and `com.apple.developer.team-identifier` are retained. No extra capabilities, Installer certificate or Keychain Sharing are requested. See [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

The `makework-developer-id` mode uses the classic service `dev.minibrain.agent.developer-id.keychain.v1` with one trusted Developer ID requirement. It does not consult the official migration journal or import existing credentials. Keep the service and requirement stable across renewals. Check profile expiry before distribution.

## Local path for an authorized operator

Work from a clean, reviewed commit. With enough disk space, run `make dev-release-artifact` without signing credentials. Use an absolute, private output directory outside the checkout. The first command prints the stage SHA-256. Check the SHA and digest against independent build evidence before signing. Never install the ad-hoc candidate.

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

**Approving signing makes a signed, notarized build publicly downloadable before MCP testing.** [Signed-in GitHub readers can download workflow artifacts](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts). The intermediate remains available until it expires even if qualification fails or is cancelled. Expiration cannot recall copies already downloaded.

| Artifact | Retention | Use |
| --- | --- | --- |
| `unsigned-<run>-<attempt>` | 1 day | Ad-hoc stage for signing only |
| `MakeWork-UNVERIFIED-<run>-<attempt>` | 1 day | Signed transfer awaiting isolated qualification |
| `MakeWork-QA-<run>-<attempt>` | 7 days | Test build uploaded only after successful qualification |

Use only the QA artifact for testing. Both signed artifacts contain the same four files, `MakeWork-signed.zip`, `RepoPrompt-artifact-manifest.json`, `SHA256SUMS` and `receipt.json`. Check the outer artifact name and successful run before installing. The inner ZIP name alone cannot establish qualification.

## Read-only preflight

Use `python3 -I Scripts/setup_makework_signing.py --check "$REVIEWED_SHA"` before first provisioning with an independently reviewed full commit SHA. The check reads GitHub policy and secret inventory metadata through the authenticated GitHub CLI. It requires an empty signing environment and never prompts for signing inputs, reads signing files or writes secrets.

A nonzero exit identifies the evidence category without printing responses, secret names or input values. An empty repository cannot pass the protected `main` and SHA check. Missing API access also blocks the check. Investigate the named category before relying on the result.

## First-time setup

1. Review the entire immutable revision including the workflow, action pins, dependencies, signing scripts and setup helper. Record its full 40-character lowercase commit SHA independently of the live branch query. Never derive the approval value from the current remote head during setup.
2. Require public `make-work/agent`, default branch `main`, and `crstdr` as sole repository administrator. The helper supports [classic branch protection](https://docs.github.com/en/rest/branches/branch-protection) on `main`. Enforce it for admins, disable force pushes and deletion, require a pull request for every change including workflows, leave PR bypass users, teams and apps empty and restrict pushes and merges to `crstdr` alone. Set the required approving review count to exactly zero and turn off mandatory approval of the most recent reviewable push. Both REST fields must be present. Only when REST omits `bypass_pull_request_allowances` does the helper query the effective GraphQL branch protection rule. It requires the exact repository, default branch `main`, reviewed commit OID and a bypass allowance count of zero. Missing rules, errors and partial results fail the check. The owner reviews the changes before merging and separately approves signing of the reviewed SHA. Neither branch protection nor a PR alone proves review. Ruleset-only protection, missing API fields and unreadable policy evidence stop setup.
3. Require environment `makework-signing`, one custom deployment policy for branch `main`, no tag rules, only `crstdr` as required reviewer, self-review allowed, admin bypass off and an empty secret inventory. Review these controls again before approving any run. Reject unexpected workflows, SHA changes and unreviewed reruns.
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

Dispatch Make Work QA only for reviewed protected `main`. Build and qualification need no deployment approval. Check the build SHA and digest before approving the single signing job. Signing revalidates the stage, uses a disposable Keychain and removes it before notarization. Notarization requires an Accepted response and submission UUID within 30 minutes. Investigate timeouts or rejection with the notary service before retrying. The signing job never launches the app.

The signer checks the four regular files, checksums, reviewed SHA and stage digest before uploading the UNVERIFIED artifact. The qualification job downloads that immutable artifact by ID. It obtains the receipt SHA-256 from the signing job and the stage SHA-256 from the build job independently of the download. A separate runner without signing credentials checks the receipt, ZIP and manifest hashes, extracted bundle, signatures, entitlements, profile, staple and Gatekeeper before running MCP smoke. The helper must be universal, signed as `repoprompt-mcp` with the app certificate and team and carry no entitlements on either slice. The job rechecks the file set and hashes after smoke before uploading QA. No GitHub Release, tag or update feed is generated.

Before daily adoption, verify two distinct builds on supported Macs using disposable test data and a non-sensitive credential. Confirm persistence and permission behavior after restart, including locked Keychain behavior. Prompt-free operation is unproven. Re-enter credentials, permissions and remote pairing deliberately. Defaults start fresh. Reselect any custom storage location before opening workspaces. CE workspace data, saved prompts, `repoprompt-ce://` and the release MCP socket are shared. Avoid concurrent writers and check the URL handler, direct headless preferences and bundled helper path. Stop on an existing socket owner. Verify both Stable and Tip remain disabled, even with previously enabled preferences. Replacing or launching a production app requires separate approval.
