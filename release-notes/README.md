# Release notes for the stores and F-Droid

One plain-text file per version, named after it (`1.0.10.txt`), in en-GB, up to 500 characters. A release tag uses that file as the "What's new" text on Google Play and the App Store; without one, both get a generic line. Write the file before running `tool/release.sh`, which commits it and copies it to the F-Droid changelogs in `fastlane/metadata/android/en-US/changelogs/`.

A test release (`test-v...`) also sets TestFlight's "What to Test" from `<version>.test.txt` if there is one (up to 4000 characters: what is new and what to try), otherwise from `<version>.txt`.
