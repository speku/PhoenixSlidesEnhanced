# Reddit catalogue codec

Phoenix Slides bundles `reddit-catalogue.js` from [Image Download Core](https://github.com/speku/image-download-core) at revision `577db9d50cb45cfec97b5e14ebcf6b0f5ac4ed8c`. This revision adds a reader API for Reddit destinations and reads the version 1 catalogues written by Raccoon.

Make catalogue format changes in Image Download Core. When updating the codec, copy `reddit-catalogue.js` from a revision compatible with the Raccoon writer and record that revision here. The codec's Node tests cover the exported format and how its metadata and Reddit destinations map to individual media files.
