# Phoenix Slides

Official web site: <https://blyt.net/phxslides/>

Phoenix Slides aims to be the fastest way to browse and view the image files
on your disk. Features include the following:

- Fast thumbnailing. Uses embedded EXIF (for jpeg and heic) or JPEG (for raw) previews when appropriate. Otherwise uses macOS's Image I/O framework to scale down images quickly.
- Slideshows (full screen or in a window) with random, loop, and/or auto-advance options
- Special support for sorting files by EXIF (creation) date
- Support for animated GIF and WebP files
- MP4, MOV, and MKV thumbnail previews with hardware decoding when available, hover playback, and modifier-click seeking
- Support for viewing EXIF metadata

And of course, it is open source! After a major code overhaul the source should be
fairly readable now. It's not Swift (this app was started in 2005 when macOS was
called OS X 10.3 and the system frameworks still had very basic bugs in them),
but it's modern!

Enjoy!

## Browsing media

Double-click a video to play it in Phoenix Slides. If videos are excluded
from slideshows, this plays only the clicked file. To use the system player,
right-click a video and choose **Open in Default Video Player**.

Right-click a download or a folder in the upper browser to see available
source links. Phoenix Slides recognizes Raccoon catalogues, explicit
subreddit folders such as `r_pics`, Magpie filenames and website folders.
For Video Downloader it reads the local helper receipts in Application Support.
**Open Video Page** opens the individual video when the downloader identified
a separate page. **Open Video Source Page** returns to the page where the
download started. Missing or ambiguous receipts can leave these links
unavailable. The app opens a URL only when you choose its menu item.

Type part of a name in Search. For example, `sun` matches `WinterSunset.jpg`.
Spaces match intervening text in order, and regular expressions are supported.
Use the magnifier to choose fields and **Subfolders** to include nested files.
The Folder field includes the selected directory and folders below it.

Three download fields are enabled by default. **Original Video Title** searches
the title saved by Video Downloader. **Video Source URL** searches the page
where the download started and the individual video page when available.
Both use matching local receipts. **Magpie Source URL** searches the page
encoded in the image filename, including compressed addresses. You can paste
a complete URL or search for words in its decoded path or query. These lookups
stay on your Mac.

## Localization

If anyone wants to help translate to any currently supported or new languages,
let me know. Lately I've been just plugging new strings into google translate
and massaging those results. (I don't actually speak Italian!)

## Compiling

The master branch will generally require the latest version of Xcode.

Release builds include FFmpeg for video previews and dav1d for software AV1 decoding.
The app bundle contains their source, licenses, and build script in `Contents/Resources/FFmpeg`.
[FFmpeg](https://ffmpeg.org/) · [dav1d](https://www.videolan.org/projects/dav1d.html)

To stage the universal helpers for a local release, install Meson, Ninja, pkgconf,
and NASM, then run `bash scripts/build-ffmpeg.sh`. The macOS workflow shows how to
copy and sign them inside the app.

Commit 7d0cc7e should compile for 10.6+. https://github.com/gobbledegook/creevey/releases/tag/v1.3.1i

Branch xcode326 will compile a universal binary with PPC support but requires Xcode 3.2.6. https://github.com/gobbledegook/creevey/tree/xcode326

## Etymology

`creevey` was the code name for Phoenix Slides when I first started developing it
and code names were cool.
Colin Creevey is the kid in Harry Potter who keeps taking pictures.
