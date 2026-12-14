# Reddit catalogue codec

Phoenix Slides bundles `reddit-catalogue.js` from [Image Download Core](https://github.com/speku/image-download-core) at revision `02147ef861ee9a0ae0b0d63401a6e0f13012e7ec`. This revision supports Reddit destinations and field-specific searches of the version 1 catalogues written by Raccoon.

Make catalogue format changes in Image Download Core. When updating the codec, copy `reddit-catalogue.js` from a revision compatible with the Raccoon writer and record that revision here. The codec's Node tests cover the exported format and how its metadata and Reddit destinations map to individual media files.
