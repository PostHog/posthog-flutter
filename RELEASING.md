# Releasing

This repository uses [Changesets](https://github.com/changesets/changesets) for version management and an automated GitHub Actions workflow for releases.

## How to Release

### 1. Add a Changeset

When making changes that should be released, add a changeset:

```bash
pnpm changeset
```

This will prompt you to:
- Select each package whose published code changes
- Select the type of version bump (patch, minor, major)
- Write a summary of the changes

You do not need to select the adapters when only `posthog_flutter` changed: every `posthog_flutter` release automatically gives each adapter a patch release pinned to the new core version (see [Adapter pin on core](#adapter-pin-on-core)).

The changeset file will be created in the `.changeset/` directory.

### 2. Create a Pull Request

Create a PR with your changes and the changeset file(s). On PRs from this repository, the informational `Changeset hygiene` workflow posts a comment if the packages in your changesets do not match the packages your PR modifies.

### 3. Merge the PR

No release label is required. When the PR is merged to `main`, the release workflow will automatically:

1. Check that every version on `main` was released (see [Unfinished releases](#unfinished-releases)), then check for changesets
2. Apply the version bump in a separate checkout and validate each bumped package with `flutter pub publish --dry-run`
3. Notify the client libraries team in Slack for approval
4. Wait for approval from a maintainer (via GitHub environment protection)
5. Once approved:
   - Apply changesets and bump the version of each package that has one
   - Update each package's `CHANGELOG.md`
   - Sync each version to the package's `pubspec.yaml`. For an adapter, also set its `posthog_flutter` pin (see [Adapter pin on core](#adapter-pin-on-core)). For `posthog_flutter`, also sync iOS (`PostHogFlutterVersion.swift`), Android (`PostHogVersion.kt`) and the Dart version constant
   - Run `flutter pub get` to check that the workspace still resolves, before anything is committed or tagged
   - Commit the version bumps to `main` in one commit
   - Push one git tag per bumped package
6. Each tag push starts the [Publish to pub.dev](.github/workflows/publish-pub-dev.yml) workflow. It publishes that package to pub.dev and creates its GitHub release, except for the first version of a new package (see [New package](#new-package))

The `Release` environment gates only the version bump job (`Client Libraries Approvers` and `Team Client Libraries`; you cannot approve a run you started). The tag-triggered publish runs need no approval. Because the version bump job checks out `main` after approval, one approval releases every changeset on `main` at that moment. The Slack approval message does not list packages or versions, so open "View Diff on GitHub" right before approving to see everything on `main` since the last release tag.

### Several merges before an approval

Only one `Release` run is active at a time. While it waits for approval, a later merge with a changeset queues a second run (with no jobs and no Slack message); a third merge replaces and cancels the queued one. Approving the active run releases everything on `main` at that moment, including later merges.

The release commit then deletes the consumed changeset files, which starts another `Release` run. That run replaces any queued run (which shows as cancelled, with no failure alert), waits until the new versions are on pub.dev, and finishes green without releasing anything if no changesets remain. If a changeset merged too late for the first release, this follow-up run asks for a new approval.

### Manual Trigger

You can also manually trigger the release workflow from the [Actions tab](https://github.com/PostHog/posthog-flutter/actions/workflows/publish.yml) by clicking "Run workflow".

## Version Bumping

Changesets handles version bumping automatically based on the changesets you create:

- **patch**: Bug fixes, documentation updates, internal changes (e.g., `5.15.0` → `5.15.1`)
- **minor**: New features, non-breaking changes (e.g., `5.15.0` → `5.16.0`)
- **major**: Breaking changes (e.g., `5.15.0` → `6.0.0`)

## Pre-release Versions

For pre-release versions (alpha, beta, RC), you can manually enter pre-release mode:

```bash
pnpm changeset pre enter alpha  # or beta, rc
pnpm changeset version
```

To exit pre-release mode:

```bash
pnpm changeset pre exit
```

Do not use pre-release mode for `posthog_flutter`. The adapters pin an exact core version, and the version bump script stops on a core pre-release (see [Adapter pin on core](#adapter-pin-on-core)). Pre-release mode applies to the whole repository, not a single package: even if you enter it for an adapter pre-release, any `posthog_flutter` changeset on `main` will fail the version bump until you exit pre-release mode.

## Packages

This repository publishes these pub.dev packages:

| Package | Directory | Tag |
| --- | --- | --- |
| [`posthog_flutter`](https://pub.dev/packages/posthog_flutter) | `posthog_flutter/` | `X.Y.Z` |
| [`posthog_dio`](https://pub.dev/packages/posthog_dio) | `posthog_dio/` | `posthog_dio-vX.Y.Z` |
| [`posthog_http`](https://pub.dev/packages/posthog_http) | `posthog_http/` | `posthog_http-vX.Y.Z` |

The package name is the directory name.

### Tags

- `posthog_flutter` uses a bare version tag, for example `6.1.2`.
- Any other package uses `<package>-vX.Y.Z`, for example `posthog_dio-v0.1.0`.
- The release commit message lists every tag: `chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]`. With only `posthog_flutter` it is `chore: release 6.1.2 [version bump]`.
- The release workflow pushes each tag on its own.

### Publish order

The `posthog_flutter` tag is pushed first, so its publish run starts first. Each adapter pins the new `posthog_flutter` version, and its validation resolves `posthog_flutter` from the workspace, not from pub.dev.

When the release commit also releases `posthog_flutter`, each adapter run waits before it uploads. It checks pub.dev every 30 seconds, for up to 30 minutes, until that `posthog_flutter` version is there. Waiting a few minutes is normal, and adapters can see the new `posthog_flutter` version at different times. If the version does not appear, the adapter run fails and uploads nothing. Wait until the `posthog_flutter` version is on pub.dev, then re-run the failed job of the adapter run.

If an adapter publish fails for another reason, `posthog_flutter` is on pub.dev without a matching adapter. For a transient error or a pub.dev setting outside git, fix it and re-run the failed job (the tag is already pushed, so do not push it again). If the failure is in the tagged package files or workflow, a re-run uses the same tag and will fail again: leave the existing tag unchanged, merge the fix with a changeset, and [abandon the version](#abandon-a-version). Do this soon, because apps cannot upgrade `posthog_flutter` together with that adapter until it is published.

### Adapter pin on core

Each adapter (`posthog_dio`, `posthog_http`) pins one exact `posthog_flutter` version, so there is always an adapter that matches each core release. The adapters keep their own version numbers. For example, `posthog_dio` 0.1.1 can pin `posthog_flutter` 6.6.0.

The pin is a range in `pubspec.yaml`, for example `posthog_flutter: '>=6.6.0 <6.6.1'`, not a bare `6.6.0`. With a bare version, `flutter pub publish --dry-run` warns that the dependency "should allow more than one version" and exits 65, which fails the CI dry run and the release's "Validate package" step. The range passes and resolves to the same single version.

- The adapters' `package.json` declares `"posthog_flutter": "workspace:*"`. With `updateInternalDependencies` set to `patch` in `.changeset/config.json`, every `posthog_flutter` release gives both adapters a patch release. Their changelog entry may say only that dependencies were updated.
- The release rewrites each released adapter's pin to the `posthog_flutter` version in that commit.
- An adapter-only change releases only that adapter. Its pin stays on the current `posthog_flutter` version.
- Core pre-release versions are not supported by the pin. The version bump script stops on them.

### New package

pub.dev cannot automate the first publish of a package, so reserve the name first. Steps 1, 2, 4 and 7 need an admin of the `posthog.com` verified publisher, and step 3 needs a repository admin.

1. Publish a `0.0.1` placeholder by hand from a standalone directory outside this repository, with a `pubspec.yaml` (no `posthog_flutter` dependency), `README.md`, `CHANGELOG.md`, `LICENSE` and an empty library. Log out of the pub CLI afterwards.
2. Transfer the package to the `posthog.com` publisher on the package's Admin tab ("Transfer to Publisher"). This cannot be undone.
3. Add `refs/tags/<name>-v[0-9]*` to the target tags of the `pub.dev tags protection` tag ruleset (Settings, Rules, Rulesets). Rulesets use fnmatch, so do not copy the `+` pattern from the workflow. Do this before step 4: once automated publishing is on, any `<name>-v*` tag push publishes the package, and the ruleset is what limits who can create those tags.
4. Enable automated publishing on the package's Admin tab. Set the repository to `PostHog/posthog-flutter` and the tag pattern to `<name>-v{{version}}`. Leave the GitHub environment setting off, because the publish workflow declares no environment.
5. Add the package directory to this repository at a version below the first one to release, for example `0.0.0` with a `minor` changeset for `0.1.0` (the release run tags only packages whose version the changesets change):
   - Valid `pubspec.yaml` with `resolution: workspace` and the `posthog_flutter` pin (see [Adapter pin on core](#adapter-pin-on-core)). A package that does not depend on `posthog_flutter` needs changes to `scripts/bump-version.sh` and its tests.
   - Private `package.json` with `"posthog_flutter": "workspace:*"` in `dependencies`.
   - `analysis_options.yaml` that excludes `node_modules/**` (pnpm links `posthog_flutter` there).
   - `CHANGELOG.md`.
   - List the package in the root `pubspec.yaml` workspace and in `pnpm-workspace.yaml`.
   - Add `<name>-v[0-9]+.[0-9]+.[0-9]+*` to `on.push.tags` in [`.github/workflows/publish-pub-dev.yml`](.github/workflows/publish-pub-dev.yml). CI fails `node --test scripts/*.test.cjs` if a workspace package has no pattern.
   - Add the package to `scripts/release-state.json`. The same test command fails if it is missing.
   - Add `dart_apitool` to `dev_dependencies`, and create its public API snapshot `api/<name>.api.json` with `make updateApiDart PACKAGE=<name>`.
   - Verify `flutter pub publish --dry-run` passes.
   - Add the package to the Packages table above and to the test commands in [CONTRIBUTING.md](CONTRIBUTING.md).
6. Merge and approve the release. CI publishes `0.1.0` and creates the GitHub release (`--latest=false`).
7. Retract `0.0.1` on pub.dev. Retraction is only possible within 7 days of publishing it.

If the package was merged and tagged before reserving its name, the publish run sees HTTP 404 from pub.dev, prints a notice, and skips publishing. `Release` runs stay blocked until the version is on pub.dev. Finish steps 1 to 4, then select "Re-run all jobs" on that publish run (not "Re-run failed jobs", because the skipped run ended green).

## Troubleshooting

### No changesets found

When no changeset file is present in `.changeset/`, the release workflow does not fail (unless a version on `main` was never released, see [Unfinished releases](#unfinished-releases)): `Check for changesets` prints "No changesets found", skips the remaining jobs, and the run ends green. This is normal for the extra `Release` run triggered by a release commit deleting consumed changesets. If you expected a release, add a changeset file in a new PR.

### No package version changed

If the release workflow fails with "No package version changed", the pending changesets bump no package, for example an empty changeset. Remove them in a new PR. The release fails on every run until they are gone.

### Release not triggered

Make sure the PR includes a changeset file and was merged to `main`, or trigger the workflow manually from the Actions tab.

### Unfinished releases

The version bump is committed to `main` before the packages are published. If publishing then fails, `main` holds a version that never shipped, and the next release would bump past it. So every `Release` run first checks that each version on `main` has its tag and is on pub.dev, even when there are no changesets. If a tag exists but the version is not on pub.dev yet, the check waits up to 10 minutes per package, because the publish run may still be in progress. A version that is still missing fails the run with "Unfinished release(s) on main", before anyone is asked to approve.

The error names the packages. Which run to re-run depends on the tag:

1. **The tag exists**: open the failed [Publish to pub.dev](https://github.com/PostHog/posthog-flutter/actions/workflows/publish-pub-dev.yml) run for that tag, not a `Release` run, and select "Re-run failed jobs". It skips the upload if the version is already on pub.dev, and creates the GitHub release if it is missing. Start with `posthog_flutter`, because the adapter runs wait for it.
2. **The tag is missing**: open the `Release` run that pushed the release commit, select "Re-run failed jobs" (not "Re-run all jobs", which stops at this same check), and approve it. It finds the release commit, pushes only the missing tags, and each tag starts its publish run.

Then re-run the blocked `Release` run with "Re-run failed jobs".

If the runs can no longer be re-run (GitHub allows it for 30 days), use [Partly pushed tags](#partly-pushed-tags) for a missing tag, or [Manual pub.dev publish](#manual-pubdev-publish-emergency-only) from the tagged commit for a missing pub.dev version. Then create the GitHub release by hand.

#### Abandon a version

Do this only if the version can't be published, for example because the tagged files are broken. First check that it is not on pub.dev.

1. Merge the fix with a changeset for each package named in the error. Its `Release` run fails at the check, which is expected.
2. Run [`Release`](https://github.com/PostHog/posthog-flutter/actions/workflows/publish.yml) manually on `main` with `allow_untagged` selected, and approve it. The run fails before it commits anything if an abandoned version would stay on `main`.

Leave any existing tag of the abandoned version unchanged. The GitHub release notes of the next version include every version back to the last tag. If the abandoned version was tagged, its notes are not included, so add them to the GitHub release by hand.

### Recover a failed release

| Where it failed | State | What to do |
| --- | --- | --- |
| Unfinished release check, `Verify release packages`, or any other job before approval | Nothing new committed, tagged, or released | For an unfinished release, see [Unfinished releases](#unfinished-releases). Otherwise re-run the failed jobs, or merge a fix and trigger `Release` manually. |
| Version bump job, before the release commit (including `bump-version.sh`, `flutter pub get`, or `main` moving before commit) | Nothing committed, tagged, or released | Fix the cause if needed (nothing to fix if `main` moved during the job), then re-run the failed job or trigger `Release` manually. |
| Version bump job, some tags missing | Release commit is on `main`; some tags pushed | Select "Re-run failed jobs" on that `Release` run and approve it. It pushes the missing tags. See [Unfinished releases](#unfinished-releases). |
| Version bump job, after all tags pushed (SDK reference generation or commit) | Release commit and all tags are on GitHub; publish runs have started | Do not re-run `Release`. If `references/` is stale, run [`.github/workflows/generate-references.yml`](.github/workflows/generate-references.yml) manually (requires `Release` environment approval). |
| Publish run, before the pub.dev upload (transient error or external pub.dev/OIDC setting) | That package is not on pub.dev | Fix the external setting if needed and re-run the failed job for that package (do not re-push the tag). If an adapter failed, do this promptly so apps can upgrade `posthog_flutter` and the adapter together (see [Publish order](#publish-order)). |
| Publish run, before the pub.dev upload (source, validation, or workflow defect in the tagged commit) | That package is not on pub.dev | Do not re-run: [`.github/workflows/publish-pub-dev.yml`](.github/workflows/publish-pub-dev.yml) checks out the release tag, so retries run the same tagged files and fail again. Leave the existing tag unchanged, merge the fix to `main` with a changeset, and [abandon the version](#abandon-a-version). |
| Publish run, adapter wait timed out | Adapter not uploaded | Wait until `posthog_flutter` is live on pub.dev (or fix its publish run first), then re-run the adapter's failed job. |
| Publish run, after the pub.dev upload (`Create GitHub release` failed) | Package is live on pub.dev | Re-run the failed job for that package. It skips the upload and creates the GitHub release. |

### Failed or cancelled release

The independent [release failure notification workflow](.github/workflows/release-failure-notification.yml) checks every completed main-branch Release attempt and every completed [Publish to pub.dev](.github/workflows/publish-pub-dev.yml) attempt, and alerts if a job failed, timed out, or was cancelled. It also alerts when a run failed but its expected job never ran (the version bump, commit, and tag job, or the pub.dev publish job), which happens when GitHub Actions stops mid-run. Once the package is on pub.dev, alerts describe follow-up problems rather than claiming the release failed. The workflow still alerts if the package is published but the Slack step in the released notification job was skipped. It only acts on runs that a push or a manual dispatch started in this repository.

Cancelled runs with no jobs are ignored, including superseded queued runs and manual cancellations before any job is created. A version-bump failure before any steps ran is also ignored when the rejection-reply step confirms an explicit rejection in the same attempt and no other job failed.

Job inspection retries transient GitHub API failures up to three times. If inspection still fails, it logs the HTTP status or error type and message, then posts a fallback alert with the overall run status and logs link so the release can be checked manually. Error diagnostics stay in the run log, not in the Slack message.

Alerts for the Release workflow reply to the approval thread in the release approvals Slack channel. The release workflow preserves the thread timestamp in a run artifact for 30 days, independently of release approval. Failed-job reruns reuse the latest available thread from the same or an earlier attempt. If the timestamp is missing, invalid, or unavailable, or the failed run is a pub.dev publish, the alert falls back to a new channel message. The completion workflow must be present on the default branch to run.

A pub.dev publish alert for a package other than `posthog_flutter` names the tag of the run that failed, so you can tell which package to re-run. The `posthog_flutter` alert has no tag, as before.

### Partly pushed tags

The release workflow pushes each tag on its own. If a later push fails, the release commit is already on `main`. Re-run the failed jobs of that `Release` run first (see [Unfinished releases](#unfinished-releases)).

If that is not possible, find the release commit, the one titled `chore: release ... [version bump]`, and check which of its tags are on the remote. A person cannot push the missing tags: the `pub.dev tags protection` ruleset restricts who can create these tags and requires them to be signed. Have a maintainer review a one-off recovery workflow that runs under the `Release` environment and uses the Releaser App to push each missing annotated tag at that exact commit, not at the current tip of `main`. Each push starts the publish run for that tag. If a tag exists but points at another commit, stop and investigate rather than moving it.

### Manual pub.dev publish (emergency only)

In case of automation failure, you can manually publish a package from its directory. This example uses `posthog_flutter`:

```bash
flutter pub get
cd posthog_flutter
flutter pub publish --force
```

You'll need to be authenticated with pub.dev and have publish access to the package.
