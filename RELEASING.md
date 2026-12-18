# Releasing

This repository uses [Changesets](https://github.com/changesets/changesets) for version management and an automated GitHub Actions workflow for releases.

## How to Release

### 1. Add a Changeset

When making changes that should be released, add a changeset:

```bash
pnpm changeset
```

This will prompt you to:
- Select the type of version bump (patch, minor, major)
- Write a summary of the changes

The changeset file will be created in the `.changeset/` directory.

### 2. Create a Pull Request

Create a PR with your changes and the changeset file(s).

### 3. Merge the PR

No release label is required. When the PR is merged to `main`, the release workflow will automatically:

1. Check for changesets
2. Notify the client libraries team in Slack for approval
3. Wait for approval from a maintainer (via GitHub environment protection)
4. Once approved:
   - Apply changesets and bump the version of each package that has one
   - Update each package's `CHANGELOG.md`
   - Sync each version to the package's `pubspec.yaml`. For an adapter, also set its `posthog_flutter` pin (see [Adapter pin on core](#adapter-pin-on-core)). For `posthog_flutter`, also sync iOS (`PostHogFlutterVersion.swift`), Android (`PostHogVersion.kt`) and the Dart version constant
   - Run `flutter pub get` to check that the workspace still resolves, before anything is committed or tagged
   - Commit the version bumps to `main` in one commit
   - Push one git tag per bumped package
5. Each tag push starts the [Publish to pub.dev](.github/workflows/publish-pub-dev.yml) workflow. It publishes that package to pub.dev and creates its GitHub release, except for the first version of a new package (see [New package](#new-package))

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

Do not use pre-release mode for `posthog_flutter`. The adapters pin an exact core version, and the version bump script stops on a core pre-release (see [Adapter pin on core](#adapter-pin-on-core)).

## Packages

This repository publishes these pub.dev packages:

| Package | Directory | Tag |
| --- | --- | --- |
| [`posthog_flutter`](https://pub.dev/packages/posthog_flutter) | `posthog_flutter/` | `X.Y.Z` |
| [`posthog_dio`](https://pub.dev/packages/posthog_dio) | `posthog_dio/` | `posthog_dio-vX.Y.Z` |
| [`posthog_http`](https://pub.dev/packages/posthog_http) | `posthog_http/` | `posthog_http-vX.Y.Z` |

The package name is the directory name.

### Tags

- `posthog_flutter` uses a bare version tag, for example `6.1.2` or `6.2.0-alpha.1`.
- Any other package uses `<package>-vX.Y.Z`, for example `posthog_dio-v0.1.0`.
- The release commit message lists every tag: `chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]`. With only `posthog_flutter` it is `chore: release 6.1.2 [version bump]`.
- The release workflow pushes each tag on its own.

### Publish order

The `posthog_flutter` tag is pushed first, so its publish run starts first. Each adapter pins the new `posthog_flutter` version, and its validation resolves `posthog_flutter` from the workspace, not from pub.dev.

When the release commit also releases `posthog_flutter`, each adapter run waits before it uploads. It checks pub.dev every 30 seconds, for up to 30 minutes, until that `posthog_flutter` version is there. If the version does not appear, the adapter run fails and uploads nothing. Wait until the `posthog_flutter` version is on pub.dev, then re-run the failed job of the adapter run.

If an adapter publish fails for another reason, `posthog_flutter` is on pub.dev without a matching adapter. Fix the cause, then re-run the failed job of that adapter's publish run, the same way. Do this soon, because apps cannot upgrade `posthog_flutter` together with that adapter until it is published. The tag is already pushed, so do not push it again.

### Adapter pin on core

Each adapter (`posthog_dio`, `posthog_http`) pins one exact `posthog_flutter` version, so there is always an adapter that matches each core release. The adapters keep their own version numbers. For example, `posthog_dio` 0.1.1 can pin `posthog_flutter` 6.6.0.

The pin is a range in `pubspec.yaml`, for example `posthog_flutter: '>=6.6.0 <6.6.1'`, not a bare `6.6.0`. With a bare version, `flutter pub publish --dry-run` warns that the dependency "should allow more than one version" and exits 65, which fails the CI dry run and the release's "Validate package" step. The range passes and resolves to the same single version.

- The adapters' `package.json` declares `"posthog_flutter": "workspace:*"`. With `updateInternalDependencies` set to `patch` in `.changeset/config.json`, every `posthog_flutter` release gives both adapters a patch release. Their changelog entry may say only that dependencies were updated.
- The release rewrites each released adapter's pin to the `posthog_flutter` version in that commit.
- An adapter-only change releases only that adapter. Its pin stays on the current `posthog_flutter` version.
- Core pre-release versions are not supported by the pin. The version bump script stops on them.

### New package

pub.dev cannot automate the first publish of a package. A package that is not on pub.dev yet needs these steps:

1. Merge the package directory together with a changeset for it, at a version below the first one to release, for example `0.0.0` with a `minor` changeset for `0.1.0`. The release run tags only packages whose version the changesets change. The directory needs a valid `pubspec.yaml`, `resolution: workspace`, a private `package.json`, an `analysis_options.yaml` that excludes `node_modules/**` (pnpm links `posthog_flutter` there), and a `CHANGELOG.md`. Every package other than `posthog_flutter` also needs the `workspace:*` dependency on `posthog_flutter` in `package.json` and the `posthog_flutter` pin in `pubspec.yaml` (see "Adapter pin on core"). A package that does not depend on `posthog_flutter` would need changes to `scripts/bump-version.sh` and its tests. List it in the root `pubspec.yaml` workspace and in `pnpm-workspace.yaml`. `flutter pub publish --dry-run` must pass. Add the `<name>-v[0-9]+.[0-9]+.[0-9]+*` tag pattern to the `on.push.tags` list in `publish-pub-dev.yml`. A test fails if a workspace package has no pattern. Add `dart_apitool` to the package's `dev_dependencies`, and create its public API snapshot `api/<name>.api.json` with `make updateApiDart PACKAGE=<name>`.
2. The release run tags `<name>-vX.Y.Z`. The pub.dev publish run sees that the package is not on pub.dev. It skips publishing and prints a notice.
3. A person who is an admin of the `posthog.com` verified publisher publishes that first version by hand from the tagged commit: run `flutter pub get` at the repository root, then `cd <name> && flutter pub publish`. This is manual because pub.dev cannot publish a new package straight to a verified publisher.
4. The same person creates the GitHub release by hand, for example `gh release create <name>-vX.Y.Z --title <name>-vX.Y.Z --notes-file <file> --latest=false`, where the file holds that version's section of the package's `CHANGELOG.md`. The publish run created none. `--latest=false` keeps the latest release on `posthog_flutter`.
5. The same person transfers the package to the `posthog.com` publisher on the package's Admin tab ("Transfer to Publisher"). This cannot be undone.
6. A repository admin adds `refs/tags/<name>-v[0-9]*` to the target tags of the `pub.dev tags protection` tag ruleset (Settings, Rules, Rulesets). Do this before the next step: once automated publishing is on, any `<name>-v*` tag push publishes the package, and the ruleset is what limits who can create those tags.
7. A publisher admin enables automated publishing on the package's Admin tab. Set the repository to `PostHog/posthog-flutter` and the tag pattern to `<name>-v{{version}}`. If the `posthog_flutter` setting requires a GitHub environment, use the same one. After this, each tag push publishes the package.
8. The first manual version must not depend on an unreleased `posthog_flutter`.

## Troubleshooting

### No changesets found

If the release workflow fails with "No changesets found", ensure your PR includes at least one changeset file in the `.changeset/` directory.

### No package version changed

If the release workflow fails with "No package version changed", the pending changesets bump no package, for example an empty changeset. Remove them in a new PR. The release fails on every run until they are gone.

### Release not triggered

Make sure the PR includes a changeset file and was merged to `main`, or trigger the workflow manually from the Actions tab.

### Failed or cancelled release

The independent [release failure notification workflow](.github/workflows/release-failure-notification.yml) checks every completed main-branch Release attempt and every completed [Publish to pub.dev](.github/workflows/publish-pub-dev.yml) attempt, and alerts if a job failed, timed out, or was cancelled. It also alerts when a run failed but its expected job never ran (the version bump, commit, and tag job, or the pub.dev publish job), which happens when GitHub Actions stops mid-run. Once the package is on pub.dev, alerts describe follow-up problems rather than claiming the release failed. The workflow still alerts if the package is published but the Slack step in the released notification job was skipped. It only acts on runs that a push or a manual dispatch started in this repository.

Cancelled runs with no jobs are ignored, including superseded queued runs and manual cancellations before any job is created. A version-bump failure before any steps ran is also ignored when the rejection-reply step confirms an explicit rejection in the same attempt and no other job failed.

Job inspection retries transient GitHub API failures up to three times. If inspection still fails, it logs the HTTP status or error type and message, then posts a fallback alert with the overall run status and logs link so the release can be checked manually. Error diagnostics stay in the run log, not in the Slack message.

Alerts for the Release workflow reply to the approval thread in the release approvals Slack channel. The release workflow preserves the thread timestamp in a run artifact for 30 days, independently of release approval. Failed-job reruns reuse the latest available thread from the same or an earlier attempt. If the timestamp is missing, invalid, or unavailable, or the failed run is a pub.dev publish, the alert falls back to a new channel message. The completion workflow must be present on the default branch to run.

A pub.dev publish alert for a package other than `posthog_flutter` names the tag of the run that failed, so you can tell which package to re-run. The `posthog_flutter` alert has no tag, as before.

### Partly pushed tags

The release workflow pushes each tag on its own. If a later push fails, the release commit is already on `main`, so a re-run cannot recover. Find the release commit, the one titled `chore: release ... [version bump]`, and check which of its tags are on the remote. A person cannot push the missing tags: the `pub.dev tags protection` ruleset restricts who can create these tags and requires them to be signed. Have a maintainer review a one-off recovery workflow that runs under the `Release` environment and uses the Releaser App to push each missing annotated tag at that exact commit, not at the current tip of `main`. Each push starts the publish run for that tag. If a tag exists but points at another commit, stop and investigate rather than moving it.

### Manual pub.dev publish (emergency only)

In case of automation failure, you can manually publish a package from its directory. This example uses `posthog_flutter`:

```bash
flutter pub get
cd posthog_flutter
flutter pub publish --force
```

You'll need to be authenticated with pub.dev and have publish access to the package.
