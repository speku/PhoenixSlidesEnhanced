# Reddit catalogue codec

Phoenix Slides bundles `reddit-catalogue.js` from [Image Download Core](https://github.com/speku/image-download-core) at revision `babedc56c62846e6d27d76f52ee8e244b816355a`. It reads version 1 catalogues and can recover Reddit destinations from Raccoon filenames and legacy per-post manifests.

Make catalogue format changes in Image Download Core. When updating the codec, copy `reddit-catalogue.js` from a revision compatible with the Raccoon writer and record that revision here. The codec's Node tests cover the exported format and how its metadata and Reddit destinations map to individual media files.

## Video Downloader receipts

Phoenix Slides and Video Downloader both ship `video-receipts.json` from
[Image Download Core](https://github.com/speku/image-download-core/tree/0f711a3ca9bbba169dcbb38d283d35243adf3bac)
at revision `0f711a3ca9bbba169dcbb38d283d35243adf3bac`. Update the shared SQLite library
and tests upstream first. Phoenix Slides uses only the read-only projection.
It never imports browser profiles, runs the downloader or migrates its database.
