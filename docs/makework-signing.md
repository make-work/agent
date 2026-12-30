# Make Work QA signing

This local seed starts at upstream `00bd90a416359119c87ceaa95e6dee99f7c4e05a`. Its only intended destination is `make-work/agent`. The 13 upstream workflows live as inert fixtures in `.github/upstream-workflows`. Keep that separation during upstream syncs. Make Work QA is the only active workflow. Dispatch it manually on reviewed, protected `main`. Upstream release instructions, publishers and the local self-signed installer do not apply to these builds.

## Which product this builds

One checkout builds two products. Make Work QA builds **Minibrain Agent**: `Minibrain Agent.app`, executable `MinibrainAgent`, bundle ID `dev.minibrain.agent`, command `minibrain-agent`. It keeps its own data, settings, sockets and links. Every other build remains RepoPrompt CE.

`MAKEWORK_PRODUCT=minibrain-agent` selects Minibrain and compiles every target with `MINIBRAIN_AGENT`. The app has no runtime switch. Only an absent variable means RepoPrompt CE; an empty or unknown value stops the build. The build job sets it. The signing scripts refuse to run with it set and take the product from `--makework` instead, so the selector never reaches a job that holds credentials. `MCPFilesystemIdentity` owns the names in Swift, `Scripts/product_identity.py` repeats those the scripts need, and `Scripts/test_minibrain_identity.py` keeps them in step.

Staged paths keep their old names for both products: `.build/release/RepoPrompt.app` and `RepoPrompt-artifact-manifest.json`. The ad-hoc Minibrain candidate uses bundle ID `dev.minibrain.agent.candidate`, so an installed copy can never answer for the real app. At launch a release build opens its data only if its bundle ID, executable, Make Work signature and a build number above 67 all match.

## Apple Silicon builds and cache

Make Work QA supports Apple Silicon only. The app and MCP helper must each contain exactly `arm64`. The build stages only `aarch64-apple-darwin` for Codex. The signer derives the same policy from `--makework` and rejects extra runtime targets. Vendored Sparkle and its helpers keep their verified universal slices. Ordinary release candidates still build both architectures.

Only the credential-free build job restores and saves `.build/public-release-swiftpm`. The key includes the product, toolchain, dependency manifests, build policy, workflow and commit. A compatible earlier commit can seed a new build. After stage validation and upload, a cache miss or prefix hit saves the new commit’s entry. A cache hit never skips packaging or verification. Select `clean_cache` at dispatch to clear scratch and skip both restore and save for that run. This leaves existing entries unchanged. Signing and qualification use separate runners and never access this cache.

## Identity and custody

Use the explicit macOS App ID `USTGZADT6L.dev.minibrain.agent`, a `Developer ID Application: Make Work Ltd (USTGZADT6L)` identity with its private key, and a matching unexpired Developer ID provisioning profile. The signed claims `com.apple.application-identifier` and `com.apple.developer.team-identifier` are retained. No extra capabilities, Installer certificate or Keychain Sharing are requested. See [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

The `makework-developer-id` mode uses the classic service `dev.minibrain.agent.developer-id.keychain.v1` with one trusted Developer ID requirement. It does not consult the official migration journal or import existing credentials. Keep the service and requirement stable across renewals. Builds up to 67 used the same service under the name RepoPrompt CE. Minibrain can still read the provider keys they saved, but it keeps agent permissions and remote pairing under new `b15.` account names, so nobody inherits an approval they gave to the earlier app. Check profile expiry before distribution.

## Local path for an authorized operator

Work from a clean, reviewed commit. With enough disk space, run `MAKEWORK_PRODUCT=minibrain-agent REPOPROMPT_RELEASE_ARCHS=arm64 ./conductor release artifact` without signing credentials. Use an absolute, private output directory outside the checkout. The first command prints the stage SHA-256. Check the SHA and digest against independent build evidence before signing. Never install the ad-hoc candidate.

```sh
python3 -I Scripts/makework_artifact.py stage "$OUT/stage.zip" "$REVIEWED_SHA"
python3 -I Scripts/makework_artifact.py check "$OUT/stage.zip" "$REVIEWED_SHA" "$STAGE_SHA256"
```

For local signing, keep the identity in the operator's Keychain. Set `REPOPROMPT_PROVISIONING_PROFILE` to the absolute external profile path and export it. No P12 export is needed locally. Use a new destination.

```sh
export SIGN_IDENTITY='Developer ID Application: Make Work Ltd (USTGZADT6L)'
python3 -I Scripts/makework_artifact.py sign "$OUT/stage.zip" "$REVIEWED_SHA" "$STAGE_SHA256" "$OUT/Minibrain Agent.app"
```

This stops before notarization and keeps the local stage build number. Never distribute a local stage. CI preflight prints the public release R, alpha attempt A, integer Sparkle build B and metadata predecessor before signing. Verified metadata determines R (last promoted release plus one), B (`alphaHighWater` plus one) and A (B minus the last promoted build). The signer stamps `CFBundleVersion` with B and, for publication only, `MakeWorkRelease` with R as a string. Sparkle orders updates by B. Stop before exceeding 9999.

For example, `89-alpha.1` uses B89 and `89-alpha.2` uses B90. Promoting the latter keeps B90 and its bytes intact as release 89. `90-alpha.1` then uses B91. QA runs and promotion consume no new build. Abandoning an unexecuted alpha reservation burns its build and attempt. A competing run that loses its predecessor must qualify again. Never renumber a signed binary.

## Public test builds

**Dispatching Make Work QA can make a signed, notarized build publicly downloadable before MCP testing.** [Signed-in GitHub readers can download workflow artifacts](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts). The intermediate remains available until it expires even if qualification fails or is cancelled. Expiration cannot recall copies already downloaded.

| Artifact | Retention | Use |
| --- | --- | --- |
| `unsigned-<run>-<attempt>` | 1 day | Ad-hoc stage for signing only |
| `MakeWork-UNVERIFIED-<run>-<attempt>` | 1 day | Signed transfer awaiting isolated qualification |
| `MakeWork-QA-<run>-<attempt>` | 7 days | Test build uploaded only after successful qualification |
| `MakeWork-XML-<run>-<attempt>` | 7 days | Signed alpha or promotion `appcast.xml` alone, not evidence of qualification |
| `MakeWork-Cask-<run>-<attempt>` | 7 days | Promotion only; cask for separate review, not a tap update |

Use only the QA artifact for testing. Both signed artifacts contain the same five files, `MakeWork-signed.zip`, `Minibrain-Agent-arm64.dmg`, `RepoPrompt-artifact-manifest.json`, `SHA256SUMS` and `receipt.json`. Check the outer artifact name and successful run before installing. The inner ZIP name alone cannot establish qualification.

## Read-only preflight

Use `python3 -I Scripts/setup_makework_signing.py --check "$REVIEWED_SHA"` with an independently reviewed full commit SHA. The read-only check accepts an empty inventory or exactly the six configured names below. It checks GitHub policy and metadata without reading secret values or signing files, prompting for signing inputs or writing secrets.

A nonzero exit identifies the evidence category without printing responses, secret names or input values. An empty repository cannot pass the protected `main` and SHA check. Missing API access also blocks the check. Investigate the named category before relying on the result.

For publication, run `python3 -I Scripts/setup_makework_signing.py --check-updates "$REVIEWED_SHA"` on the approved merged SHA after setup and again before each new alpha or promotion. It checks three distinct environment IDs, exact names, policy and complete, unique inventories (6 / 1 / 1). No empty sets. This does not check secret contents, PAT permissions or expiry.

## First-time Apple setup only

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

### Client timeout

On client timeout (exit 124), the job prints the validated submission UUID and `Timeout` when Apple returns an ID, even if the response omits `status`. Apple may still be processing the submission. On either app or DMG timeout, the failed, uncancelled signing job runs one `notary-status` lookup with only the three notary credentials (15 minutes maximum). Even an Accepted lookup leaves the job failed: no resubmit, staple or upload. The standalone `makework-notary-status.yml` is retired. There is no later workflow lookup. Escalate the validated UUID to the Apple team operator for a private status check before attempting another submission.

Public output includes only the UUID and validated status. For `Invalid` or `Rejected`, a report with a matching job ID can also include the rejection status, numeric status code and issue counts by severity. Raw diagnostics, messages and paths stay private and are deleted during cleanup.

The signer checks the five regular files, checksums, reviewed SHA and stage digest before uploading the UNVERIFIED artifact. The qualification job downloads that immutable artifact by ID. It obtains the receipt SHA-256 from the signing job and the stage SHA-256 from the build job independently of the download. A separate runner without signing credentials checks the receipt, ZIP and manifest hashes, extracted bundle, signatures, entitlements, profile, staple and Gatekeeper before running MCP smoke. The arm64 helper at `Contents/MacOS/minibrain-agent-mcp` must retain signing identifier `repoprompt-mcp`, use the app certificate and team and carry no entitlements. Before signing, packaging creates `Contents/MacOS/repoprompt-mcp` as a relative symlink to `minibrain-agent-mcp`. Existing Map installations and managed commands use this path across upgrades and restores. Before shipping the rename, verify a signed, notarized upgrade from Build 88 with Map and existing MCP configurations, then restore Build 88 and verify both clients again. Keep the old layout if this check fails or cannot run. The job rechecks the file set and hashes after smoke before uploading QA. The same receipt pins the stapled image digest (`dmg`) and its submission UUID (`dmg_notary`). Before smoke, qualification checks the image signature, staple and Gatekeeper, mounts it read-only, checks the Applications link and signed app, and compares the full mounted app manifest including executable SHA-256 values. It detaches the image even on verification failure.

## Release custody and setup

Use the restricted **Make Work Signing** 1Password vault. Exact titles follow `<Scope> — <Asset>`:

| Job · GitHub Environment | Secret inventory | Vault items |
| --- | --- | --- |
| `sign` · `makework-signing` | Six Apple names above; leave them untouched | `Make Work — Apple Developer ID Certificate (.p12)`, `Make Work — Apple App Store Connect Notarization API Key (.p8)`, `Make Work Agent — Developer ID Provisioning Profile` |
| `sign_updates` · `makework-sparkle-signing` | `MAKEWORK_SPARKLE_SEED` only | `Make Work Agent — Sparkle Ed25519 Seed` (Document `seed.b64`) |
| `publish` · `makework-updates-publish` | `MAKEWORK_UPDATES_TOKEN` only | `Make Work Agent — Updates GitHub Token` (Password) |

1. Before merge, audit the distributed floor (44). Require immutable releases on `make-work/agent` and an active **all tags** ruleset: restrict updates and deletion, allow creation, no bypass. Verify generated and custom tags are covered. On public `make-work/agent-updates` (ID `1504312782`), disable Actions. Verify genesis `a439da765d6a6c1ae088dadbb4cbc098988ae9bc` contains only `state.json` with `{"schema":1,"highWater":44,"stable":null,"pending":null}`. Protect `main` including admins, restrict pushes to the token owner, allow direct fast-forwards only, no force or deletion. Audit admins and inherited rules. This was the setup for builds up to 67. See *Metadata branches* for later builds.
2. Use a trusted private Mac with tracing, core dumps and recording disabled. Independently review the stdin helper at `233d8bf9c0d1615c5a80cc59f745dc59cf3ed22a` (SHA-256 `78bd5fffda301f84c22812873e43e9b027eadd6ecd89e667b48d826b0f316f95`) and verify the vendored signer. Generate 32 random bytes once, canonical base64 without newline, directly into the Document by stdin. Restore twice by ID into `xcrun swift Scripts/derive_sparkle_public_key.swift -`. Compare the public results and record the public key, feed URL and date in Notes. Pin the derived public key in the template and Python policy. Protect recovery access: losing this seed can require manual bootstrap.
3. **Merge PR 1 before uploading new secrets.** Confirm Apple inventory with `--check`; do not reprovision. Create the two empty environments in `make-work/agent`. All three need Selected branches and tags, one Branch rule `main`, zero tags, zero reviewers, admin bypass off. Use an expiring fine-grained PAT owned by `make-work` for `agent-updates` alone, Contents read/write and implicit Metadata read. Verify approval, record scope and schedule renewal. No source, workflow or tap access.
4. From the clean reviewed revision, verify the helper hash and restored public pin again. Pipe each nonempty value by ID via stdin to `gh secret set` with explicit repository and environment, once, only after checking the name is absent. Never use arguments, files, logs, clipboard, repository or organization secrets. On interruption inspect inventory before resuming. Run `--check-updates`.

## Metadata branches

Builds up to 67 shipped as RepoPrompt CE and read their feed from `main` in `make-work/agent-updates`. Those installations must never be offered Minibrain Agent, because Sparkle would replace the app without moving its data. The two feeds therefore live on separate branches.

| Branch | State | Served to |
| --- | --- | --- |
| `main` | Frozen at build 67, commit `23751510c69178c946a8550e730da09e8ac0b6e6` | Installed builds up to 67 |
| `minibrain-agent` | Starts at that commit and only moves forward | Minibrain Agent |

`Scripts/makework_updates.py` clones only `minibrain-agent`, then requires `main` to equal the pinned commit and the new branch to descend from it. If either check fails, or the branch is missing, publication stops before any write. It never falls back to `main`. Source lookups in `make-work/agent` still use its own `main`.

Creating the branch enables publication, so leave it absent until a release is approved. Then, each with its own explicit approval:

1. Protect `main` in `agent-updates` against every write, including by the publishing token.
2. Protect the name `minibrain-agent` with the rules `main` had: restricted pushes, fast-forward only, no deletion.
3. Confirm no ref of that name exists. Create it at exactly the commit above. Stop if one is already there.

If a build above 67 ever reaches `main`, stop. The pin needs a reviewed change; do not guess a new one.

## Alpha publication and stable promotion

The publisher replays history from genesis through the frozen B67 anchor and the B86 transition to schema 2. The first alpha reservation after completed B88 promotion transitions `minibrain-agent` to schema 3 automatically. Both floors start this transition at 88. Existing B88 records keep their original shape. New records include `release` and `attempt` alongside `build`. Never edit `state.json` to allocate numbers. Both operations share one `pending` reservation and one serialized publisher. Reserving advances only the relevant floor and changes neither feed.

Manually dispatch `makework-qa.yml` on reviewed, protected source `main`. A push never publishes or promotes. Use exactly one mode:

| Mode | `publish_release` | `release_tag` | `promote_alpha` | `clean_cache` |
| --- | --- | --- | --- | --- |
| QA only (default) | `false` | empty | empty | `false` or `true` |
| Build and publish alpha | `true` | empty or new neutral tag | empty | `false` or `true` |
| Promote after dogfooding | `false` | empty | exact existing alpha tag | `false` |

QA only uses Apple signing and qualification, without release, feed or cask writes. Its unreserved preview can share B with different bytes. Test in isolation and identify it by run and artifact ID. Sparkle cannot replace it with an equal build. Only dogfood and promote the exact published alpha. Test both cached and clean runs. **Installer:** use `install-makework-agent.sh --download-only <original-build-run-id>` while that green run's QA artifact is active. Without a run ID the installer selects the latest green run, which may be a promotion with no QA artifact.

### Build and dogfood an alpha

After tests and independent review, dispatch with `publish_release=true`. The neutral tag defaults to `v<marketing>-b<R>.<A>-<sha8>`. Custom tags match `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`; avoid `..`, terminal dots or `.lock`, case-insensitive `tip-`, ambiguous refs, branch names and hex IDs. Do not supply the retired prerelease input.

1. The isolated Sparkle signer signs the opaque final ZIP and a one-item RSS feed with numeric `sparkle:version` B and a direct `<sparkle:channel>alpha</sparkle:channel>` child of the item. Qualification verifies both signatures and the exact enclosure before extraction, runs MCP smoke without keys and rechecks the five root files and separate XML afterward.
2. Publication follows successful qualification automatically. Only the publisher has source contents write. It takes the exact QA and XML artifact IDs, reserves B with the metadata PAT and uses the source workflow token to publish `minibrain Agent <R>-alpha.<A>` as an immutable prerelease, never Latest. Its five assets are the ZIP, DMG, manifest, `SHA256SUMS` and signed `appcast.xml`, **not** `receipt.json`.
3. After verifying the tag, digests, anonymous downloads and unchanged Latest, the publisher commits the completed `alpha` record and [alpha feed](https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/alpha/appcast.xml) together. The stable feed stays byte-for-byte unchanged. Normal Latest downloads and Homebrew stay on stable; no cask is rendered.

Record the SHA, R, A, B, tag, run and artifact IDs, stage/receipt/XML hashes and metadata commits. Dogfood that exact build. **A human decides whether to promote it.** If it fails, leave stable alone and qualify a higher alpha. Publishing another alpha supersedes the earlier candidate.

### Promote the same release

Set only `promote_alpha` to the exact, case-sensitive tag you tested. It must identify the completed alpha at the alpha floor, above the stable floor. Its commit must still be the reviewed source `main` head. If main moved before promotion, qualify and dogfood a new alpha instead. Never select by title or by searching for the latest prerelease.

Promotion skips build, Apple signing and qualification. It uses the completed qualification record, not an expiring QA artifact. It rechecks the immutable tag target, asset inventory, sizes, SHA-256 digests, public downloads, manifest, checksums and signed alpha feed and ZIP. The isolated signer reuses the ZIP's enclosure signature and signs only the new default-channel XML, with the same numeric build and no channel element.

After reserving that exact promotion, the publisher patches only the existing release's prerelease flag, Latest designation and title (`minibrain Agent <R>`). Edited notes survive. **The tag, commit and all five release assets stay unchanged, including the alpha `appcast.xml` asset.** After verifying Latest and the downloads, one metadata commit clears `pending`, advances `stable` and writes identical signed default XML to both the [stable feed](https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml) and its alpha sibling. The next alpha replaces only the latter. After both URLs propagate, review the `auto_updates true` cask in the summary or seven-day artifact. CI has no tap credentials.

### Recovery

Inspect the reservation, immutable release, Latest and feed commits first. Rerun **only `publish`** on the original approved run while its seven-day artifacts remain. A matching alpha reservation can resume an orphan tag, missing draft uploads or a public alpha awaiting feed advancement. Never overwrite, re-sign or delete release assets.

A pending promotion retains the signed default feed's signature and digest. If the PATCH succeeded but its response was lost, retry on the original approved SHA: after verifying the exact promoted release and Latest, the publisher finishes metadata without a second PATCH, even if main has since advanced. A fresh promotion or any source mutation still requires matching live main. If main still matches, a new dispatch with the same `promote_alpha` can recover the signed XML from the reservation or completed record without re-signing. Completed matches repeat verification and, for promotion, cask rendering only. CDN lag calls for read retries, not another write.

Stop on foreign reservations, unknown drafts, `starter` uploads, mismatched bytes or superseding heads. If artifacts expired and automatic recovery is unavailable, require operator review of the approved SHA, qualification evidence, immutable assets and signatures before rolling forward a public change. Only abandon unexecuted work by a reviewed forward commit preserving both floors and feeds. Never force a ref, reuse a burned build or lower either floor.

Bootstrap manually from the DMG (`Minibrain Agent.app` in Applications). Prove a second higher release updates in-app before a separate `make-work/homebrew-tap` PR adds `Casks/minibrain-agent.rb`. The cask conflicts with `make-work-agent`, installs only `Minibrain Agent.app` and has no `zap` stanza, so uninstalling never deletes data. Disable the old cask in its own approved PR. Homebrew does not migrate anyone from one to the other.

## Installation checks

Before daily adoption, verify two distinct builds on supported Macs using disposable test data and a non-sensitive credential. Confirm persistence and permission behavior after restart, including locked Keychain behavior. Prompt-free operation is unproven. Re-enter credentials, permissions and remote pairing deliberately. Minibrain Agent runs beside the original RepoPrompt CE (`com.repoprompt.ce`). It does not run beside a Make Work build up to 67, which is `/Applications/RepoPrompt CE.app` with the bundle identifier `dev.minibrain.agent`. That build has the same signing identity, preferences domain and Keychain items, so quit and remove it before you first open Minibrain Agent. Minibrain Agent will not start while it is running. Removing it leaves its data on disk.

Minibrain Agent has its own workspaces, sessions, saved prompts, socket, `minibrain-agent://` links, worktree folders and command. It starts with an empty profile and does not copy data from either app. Reselect any custom storage location; Minibrain creates its own folder inside it and refuses one that overlaps RepoPrompt CE's data. If that folder later becomes unavailable, Minibrain stops at launch and offers **Use Default Storage**, which forgets the folder without changing it.

Preferences are the exception. Builds up to 67 already used the `dev.minibrain.agent` domain, so harmless choices such as appearance carry over. Approvals, remote access, launch at login and the custom storage location do not.

Two apps can open the same Git clone, but their locks do not see each other. Use separate clones for parallel work. On first launch, check that `~/.minibrain/bin/minibrain-agent` points into the installed app. If another file occupies that path, Minibrain leaves it alone and turns off the integrations that need it until you move the file. If you opened the app from another folder and then moved it, choose **Update** under CLI Tools in Settings > MCP to repair the link. Stop on an existing socket owner. Verify that signed Make Work builds see only stable releases by default and that alpha-capable builds offer alphas only after opt-in. Check that promotion does not offer the same numeric build again, and that updates stay disabled on Debug, test or non-Make-Work builds. Replacing or launching a production app requires separate approval.
