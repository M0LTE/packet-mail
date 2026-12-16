# Releasing

Pushes to `master` only build and test. A release is a version tag. A test release, tagged `test-v1.0.24`, goes to testers first.

## Make a release

1. Pick a version, one higher than the last tag (`git tag -l 'v*'`), and write its release notes in `release-notes/<version>.txt` (see "Google Play" below).
2. On an up-to-date `master`, run `tool/release.sh <version>`, for example `tool/release.sh 1.0.24`. It sets the version in `pubspec.yaml`, adds one to the version code, copies the release notes to the F-Droid changelogs and commits all of that with the notes themselves. It refuses if you're not on `master`, are behind `origin/master`, or have other uncommitted changes. It doesn't tag or push.
3. Push to `master` and check CI is green on that commit: `gh run list -R m0lte/packet-mail -b master`, or the Actions tab. Copy its full SHA.
4. Tag that exact commit by its full SHA and push the tag:

   ```
   git tag v1.0.24 <full-sha>
   git push origin v1.0.24
   ```

Tag by SHA rather than `master` or `HEAD`, so a stale checkout can't tag the wrong commit.

## Test first

To try a build on testers before it goes public, tag it `test-v1.0.24` instead (steps 1 to 4 otherwise the same). That uploads it to TestFlight and to Google Play's open testing track, and nothing else: no App Store submission, no Play production, no GitHub release. TestFlight's internal testers get it once Apple has processed it. Its "What to Test" comes from `release-notes/<version>.test.txt`, or `<version>.txt` without one.

When it's good, tag the same commit `v1.0.24`. The stores already have that build, so the release run promotes it rather than building it again: it submits the TestFlight build for App Store review (released automatically once approved) and moves the version code to Play production, with the same "What's new". The GitHub release and its APKs are made as usual.

If testing finds a problem, fix it on `master` and make a new version with a new test tag (`test-v1.0.25`). Don't re-tag.

A `v` tag with no test release before it works exactly as described below.

## Version numbers

The version lives in `pubspec.yaml` as `version: 1.0.24+201`: the version name the stores show, then the version code (the build number on iPhone). Every build, release or not, uses it.

- The tag must match the version name (`v1.0.24` or `test-v1.0.24` for 1.0.24). If it doesn't, the "Version" job fails and nothing is built or uploaded; run `tool/release.sh` and tag that commit instead.
- The code goes up by one each release and must never go down: Google Play, the App Store and F-Droid all refuse a code they have already had or a lower one. Up to v1.0.22 the code was the CI run number (v1.0.22 was build 179, and runs reached about 180), so the version in `pubspec.yaml` started again at 200 with 1.0.23. The "Version" job also fails a new tag whose code isn't above every earlier release's or test release's, which catches a suffix tag on a commit whose code wasn't bumped. The one exception is a `v` tag on its own test release's commit.
- The version lives in the source, rather than coming from the tag, because F-Droid builds from the tagged source on its own servers.

## What the tag does

The tag runs CI again, and once the tests pass:

- **iPhone:** a signed build goes up to TestFlight. Apple processes it, usually 10 to 30 minutes, then internal testers get it.
- **App Store:** the "Submit to the App Store" job waits for that processing, creates the App Store version with "What's New" from `release-notes/<version>.txt`, and submits it for review, set to release automatically once Apple approves it. A build of an earlier version still waiting for review is withdrawn in its favour. Review usually takes up to a day; Apple emails if it rejects the build.
- **Android:** a signed app bundle is built, attached to the run and uploaded to Google Play production (see "Google Play" below).

The version name and build number come from `pubspec.yaml` at the tagged commit.

Before uploading, the "Check TestFlight" and "Check Google Play" jobs ask App Store Connect and Google Play whether they already have this build. If one does, that store's build is promoted instead of uploaded (see "Test first").

## Dependency bumps

The "Dependency upgrades" workflow runs daily (and by hand) to keep `ax25`, `modem_host` and `ax25_ble` current, along with whatever those packages need, including `ax25sdl` through `ax25`'s lockfile entry. It leaves other dependencies alone, so native plugins and sqlite3 do not move unattended (store builds and F-Droid's rule against downloaded binaries depend on that). It tries moving the three constraints to the newest published version even across a 0.x minor and runs `flutter pub upgrade ax25 modem_host ax25_ble ax25sdl` at the root and in `packages/mail_core`, then runs `flutter analyze`, `flutter test`, `dart test` and a debug Android build (`flutter build apk --debug`). If all pass and something changed, it commits the pubspec and lockfile changes to `master` as `github-actions[bot]`, with the old and new versions in the commit message. It never changes the app version or tags.

If moving a constraint fails but the within-constraint upgrade passes, it commits that upgrade and opens or updates an issue named like "ax25 0.2.0 needs work" with the failing step and the last 50 log lines. When more than one constraint moved, it retries each moved package alone to find which one is blocked. Opening a new "<package> <version> needs work" issue closes older open "<package> * needs work" issues for the same package, and a blocked issue closes when a later run moves to that version green. If both attempts fail it commits nothing and opens or updates one issue titled "Dependency upgrade failing". Commits made by the workflow's `github-actions[bot]` token do not trigger CI on `master`; the next human push or the release commit runs full CI.

Releases still need Tom: the workflow only commits to `master` and never tags or releases.

## Checking the upload

Open the tag's run: `gh run list -R m0lte/packet-mail -b v0.3.0`, then `gh run view <id> --log`, or find it in the Actions tab. A green "Upload to TestFlight" job means Apple has the build, and a green "Submit to the App Store" job means it is in review. It then shows in App Store Connect under TestFlight, as Processing until Apple is done.

If that job just says "skipped", the signing secrets are missing.

## If Apple rejects a build

Apple emails the account holder and the build shows a problem in App Store Connect. Fix the cause on `master`, wait for green, and tag the fixed commit with a new version, such as `v0.3.1`. Don't move or reuse a tag; Apple won't take the same version and build twice.

If the upload job itself fails, its log says why. A failure from Apple's side can be retried with "Re-run failed jobs" on the same run.

## Another build of the same version

Apple ties a submission to one version number, so a fix before review needs a new build with the same version. Run `tool/release.sh` with the same version, which only adds one to the code, then tag it with a suffix after a hyphen: `v1.0.0-2` builds version 1.0.0 again (the suffix is dropped when checking the tag against `pubspec.yaml`).

## GitHub releases

Each release tag also publishes a GitHub release named after the version and build the stores show, for example "Packet Mail 1.0.0 (81)", with the signed Android APK attached (signed with the upload key, so it installs side by side with nothing and updates itself from later APKs). The text is a short default; edit it on GitHub to add release notes.

Alongside the universal APK (`packet-mail-<ver>-<build>.apk`, about 62 MB) the release has one APK per processor, about a third of the size: `-arm64.apk` for most phones, `-arm32.apk` for older or cheaper ones, and `-x86_64.apk` for emulators and Chromebooks. They all share one version code, so someone can move between them without uninstalling.

After the release, the "Android install test" workflow installs its APKs on Android 7, 9 and 15 emulators: fresh, the x86_64 APK with the universal one over it, and as an update over the previous release, launching the app each time. Run it by hand for any release with `gh workflow run "Android install test" -R m0lte/packet-mail -f release_tag=v1.0.7`.

### If it won't install

"App not installed" after the installer starts almost always means one of these:

- **Not enough storage.** The phone needs room for the APK and the installed app, so two or three times the APK's size. Free some space, or pick the smaller arm64 or arm32 APK.
- **A copy installed from somewhere else**, signed with a different key, for example a build from source or the v0.1.0 test APK. Uninstall that copy first (its local mail goes with it).
- **The wrong processor:** the arm64 APK won't install on a 32-bit phone. Use arm32 or the universal APK.

To redo a release for an existing tag (for example after adding the APK step), run the CI workflow by hand with `release_tag` set to the tag: `gh workflow run CI -R m0lte/packet-mail -f release_tag=v1.0.23`. That rebuilds the Android files from the tag, with the version in its `pubspec.yaml`, and publishes or updates the release; it never uploads to TestFlight, the App Store or Google Play. Tags before v1.0.23 have no real version in `pubspec.yaml`, so for those also set `build_number` to the App Store build number: `-f release_tag=v1.0.0 -f build_number=81`.

## Tag names

Always three parts, matching what the stores show: `v1.0.0`, `v1.0.1`, `v1.1.0`. Every new build that goes out gets a new version (a fix after 1.0.0 is 1.0.1). The hyphen suffix is only for rebuilding a version that is already waiting in App Store review. Tags are never moved or reused once pushed.

## Google Play

A release tag also uploads the signed app bundle to Google Play's **production** track, which rolls it out to everyone once Google's review passes. A test release uses the **open testing** track (`beta`) instead: anyone can join it from the Play listing or its opt-in link, after Google's review of that release. The closed testing track (`alpha`) is no longer used by CI. It uses the `PLAY_SERVICE_ACCOUNT_JSON` secret, a Google Cloud service account with permission to release Packet Mail to production in Play Console. The "What's new" text comes from `release-notes/<version>.txt` (en-GB, up to 500 characters); write it before tagging.

## F-Droid

F-Droid builds the app itself from the tagged source and signs it with its own key, so its copy doesn't update from, or to, the Play or GitHub APKs. Its build recipe lives in F-Droid's own repository (`metadata/m0lte.packetmail.yml` in fdroiddata). It notices new `v*` tags by itself (not `test-v*` ones) and reads the version from `pubspec.yaml`, so a normal release needs nothing extra here.

- The listing text, icon and screenshots are in `fastlane/metadata/android/en-US/`. They are copies of the Google Play listing in `docs/store/`; change both together.
- Each release's "What's new" is in `fastlane/metadata/android/en-US/changelogs/`, three copies named after the F-Droid version codes (below), which `tool/release.sh` copies from `release-notes/`.
- F-Droid won't take ready-built binaries, so SQLite is compiled from `third_party/sqlite/` instead of downloaded (see the README there). Keep any new dependency free of downloaded or bundled binaries too.
- F-Droid builds one APK per processor, with version codes of the `pubspec.yaml` code times ten plus 1 (arm32), 2 (arm64) or 3 (x86_64).
