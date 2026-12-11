# posthog_flutter_example

Demonstrates how to use the posthog_flutter plugin.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Lab: Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Cookbook: Useful Flutter samples](https://docs.flutter.dev/cookbook)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## Running web example

Uploading sourcemaps needs [hog](https://posthog.com/docs/cli/migrating), PostHog's CLI. Install it with `npm install -g hog` or `brew install posthog/tap/hog`, then log in with `hog auth login`.

In GitHub Actions, install hog with the [PostHog/setup-hog](https://github.com/PostHog/setup-hog) action. The job can then upload with its OIDC token instead of a personal API key:

1. Run `hog ci setup --scope error_tracking:write` once in the repository, and have an organization admin approve the request.
2. Put the `host` and `projectId` that `hog ci setup` prints in `posthog.json`, or set `HOG_HOST` and `HOG_PROJECT_ID` in the job. A self-hosted PostHog needs `HOG_HOST` either way.
3. Give the job `permissions: id-token: write`.

```bash
# release mode
rm -rf build/web
flutter build web --source-maps
hog error-tracking inject build/web --release-name posthog_flutter_example --release-version 1.0.0 --build 42
# check the sourcemaps have chunk_id injected (*.js.map file). The release goes into the js file, not the map
# check the js file has _posthogChunkIds and _posthogReleaseId injected (*.js file)
# check the chunk_id and _posthogChunkIds match
hog error-tracking upload build/web --kind js --release-name posthog_flutter_example --release-version 1.0.0 --build 42
cd build/web
# https://pub.dev/packages/dhttpd
dhttpd
```

## Running Apple example

```
# needs device pairing - enable debug mode on the device
# make sure you have a valid team in Xcode, go to Signing & Capabilities
flutter devices
flutter run --release -d Manoel --verbose
# replace Manoel with your device's name/id
```
