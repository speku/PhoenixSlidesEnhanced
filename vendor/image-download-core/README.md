# Reddit catalogue codec

Phoenix Slides bundles `reddit-catalogue.js` from [Image Download Core](https://github.com/speku/image-download-core) at revision `babedc56c62846e6d27d76f52ee8e244b816355a`. It reads version 1 catalogues and can recover Reddit destinations from Raccoon filenames and legacy per-post manifests.

Make catalogue format changes in Image Download Core. When updating the codec, copy `reddit-catalogue.js` from a revision compatible with the Raccoon writer and record that revision here. The codec's Node tests cover the exported format and how its metadata and Reddit destinations map to individual media files.
