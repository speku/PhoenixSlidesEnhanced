# Releasing changes

For each completed feature or change in this repository, package a drag-installable macOS app and push the versioned source and latest app bundle to `origin`, unless the user asks for a different workflow.

1. Advance `CURRENT_PROJECT_VERSION` and `MARKETING_VERSION` in both Xcode configurations. Use a minor version for new features and a patch version for fixes. Update `CFBundleGetInfoString` in `Info.plist` and the release entry in `version.html`.
2. Build the universal Release app and package it as a versioned ZIP. The macOS workflow builds and packages source pushes to `master` when local Xcode is unavailable.
3. Commit the changes, tag the commit `v<version>`, and push the branch and tag to `origin`.
4. Verify the app bundle or the successful workflow artifact for the tagged source commit. Replace `build/Phoenix Slides.app` with the verified app bundle, then commit and push that directory to the release branch. Move older release directories and any older standalone ZIPs in `build/` to the Trash after verifying the new app. Keep versioned ZIPs and intermediate build products out of Git.
5. Give the user the app bundle or the versioned ZIP.
