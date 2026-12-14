# Reddit catalogue codec

Phoenix Slides bundles `reddit-catalogue.js` from [Image Download Core](https://github.com/speku/image-download-core) at revision `52a9efebe6232b5988428012ff0039e1ecfdc4e8`. Raccoon loads the same file from its Image Download Core submodule.

Make catalogue format changes in Image Download Core. When updating the codec, copy `reddit-catalogue.js` from the revision pinned by Raccoon and record that revision here. The codec's Node tests cover the exported format and how its metadata maps to individual media files.
