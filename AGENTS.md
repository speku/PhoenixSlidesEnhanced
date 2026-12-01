# Releasing changes

For each completed feature or change in this repository, package a drag-installable macOS app and push the versioned source to `origin`, unless the user asks for a different workflow.

1. Advance `CURRENT_PROJECT_VERSION` and `MARKETING_VERSION` in both Xcode configurations. Use a minor version for new features and a patch version for fixes. Update `CFBundleGetInfoString` in `Info.plist` and the release entry in `version.html`.
2. Build the universal Release app and package it as a versioned ZIP. The macOS workflow builds and packages pushes to `master` when local Xcode is unavailable.
3. Commit the changes, tag the commit `v<version>`, and push the branch and tag to `origin`.
4. Verify the app bundle or the successful workflow artifact for that commit and give the user the ZIP or the unpacked app. Keep build artifacts out of Git.
