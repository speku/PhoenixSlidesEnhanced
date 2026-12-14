/* Portable Reddit catalogue format shared by Raccoon and Phoenix Slides. */
(() => {
  'use strict';

  const CATALOGUE_FILENAME = 'reddit-catalogue.json';
  const schemaVersion = 1;
  const kind = 'reddit-download-catalogue';
  const filenameFormat = 'rd1';
  const maximumSize = 64 * 1024 * 1024;
  const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);
  const isPostId = value => typeof value === 'string' && value.length > 0 && value.length <= 32 && !/[^a-z0-9]/i.test(value);
  const validSubreddit = value => typeof value === 'string' && value.length > 0 && value.length <= 21 && !/[^a-z0-9_]/i.test(value)
    ? value : null;

  function buildEntry(record, imageUrl) {
    const folder = record.folder;
    return {
      ...(record.mediaKind ? { mediaKind: record.mediaKind } : {}),
      post: {
        id: record.postId,
        url: `https://www.reddit.com${record.postPath}/`,
        subreddit: record.subreddit,
        title: record.title,
        author: {
          name: record.author.name,
          id: record.author.id,
          url: record.author.name && record.author.name !== '[deleted]'
            ? `https://www.reddit.com/user/${encodeURIComponent(record.author.name)}/` : null
        }
      },
      images: record.images.map(image => {
        const parts = (image.filename || image.requestedFilename || '').replace(/\\/g, '/').split('/');
        return {
          index: image.index,
          // Relative names keep a whole subreddit folder portable.
          filename: parts[parts.length - 2]?.toLowerCase() === folder.toLowerCase() ? parts[parts.length - 1] : image.filename || null,
          state: image.state,
          sourceUrl: image.sourceUrl,
          ...(image.mediaType === 'video' ? { mediaType: 'video', audioUrl: image.audioUrl, dashUrl: image.dashUrl,
            width: image.width, height: image.height } : {}),
          // Preview-to-original substitutions are candidates until verified.
          originalUrl: image.mediaType !== 'video' && image.url === image.originalUrl && imageUrl(image.url)?.hostname !== 'external-preview.redd.it' ? image.originalUrl : null,
          downloadUrl: image.url,
          mimeType: image.mime || null
        };
      })
    };
  }

  function buildSnapshot(catalogue, records) {
    return catalogue && {
      schemaVersion, kind, filenameFormat,
      subreddit: catalogue.subreddit, revision: catalogue.revision,
      posts: Object.fromEntries(records.filter(record => record.exportEntry)
        .sort((a, b) => a.postId.localeCompare(b.postId)).map(record => [record.postId, record.exportEntry]))
    };
  }

  // Callers check the file's byte count before decoding UTF-8.
  function parseJson(text) {
    if (typeof text !== 'string' || text.length > maximumSize) return null;
    try {
      return JSON.parse(text.replace(/^\uFEFF/, ''));
    } catch {
      return null;
    }
  }

  function parse(text) {
    const data = parseJson(text);
    if (!isObject(data) || data.schemaVersion !== schemaVersion || data.kind !== kind ||
      (data.filenameFormat !== undefined && data.filenameFormat !== filenameFormat) || !isObject(data.posts)) return null;
    return data;
  }

  function portableFilename(path) {
    if (typeof path !== 'string' || !path || /[\x00-\x1F]/.test(path)) return null;
    const parts = path.split(/[/\\]/);
    if (parts.some(part => part === '.' || part === '..')) return null;
    const filename = parts[parts.length - 1];
    // Historical exports can include absolute paths. Only match the name of a
    // file already in the directory containing this catalogue.
    return filename ? filename.normalize() : null;
  }

  function collectText(value, result) {
    const pending = [value];
    while (pending.length) {
      const field = pending.pop();
      if (typeof field === 'string' || typeof field === 'number' || typeof field === 'boolean') {
        if (field !== '') result.add(String(field));
      } else if (field !== null && typeof field === 'object') {
        for (const child of Object.values(field)) pending.push(child);
      }
    }
  }

  function* cataloguePosts(catalogue) {
    if (!catalogue) return;
    for (const [id, entry] of Object.entries(catalogue.posts)) {
      if (isPostId(id) && isObject(entry) && isObject(entry.post) &&
        typeof entry.post.id === 'string' && entry.post.id.toLowerCase() === id.toLowerCase() &&
        Array.isArray(entry.images)) yield [id, entry];
    }
  }

  function* mediaEntries(entry) {
    for (const image of entry.images) {
      const name = isObject(image) && portableFilename(image.filename);
      if (name) yield [name, image];
    }
  }

  function postSearchFields(catalogue, id, entry, groupFields) {
    const redditOther = new Set([id]);
    const fields = { redditOther };
    if (groupFields) {
      const { author, subreddit, title, ...remainingPost } = entry.post;
      fields.redditUser = new Set();
      fields.subreddit = new Set();
      fields.redditTitle = new Set();
      if (isObject(author)) {
        const { name, url, ...remainingAuthor } = author;
        collectText(name, fields.redditUser);
        collectText(url, fields.redditUser);
        collectText(remainingAuthor, redditOther);
      } else {
        collectText(author, redditOther);
      }
      collectText(catalogue.subreddit, fields.subreddit);
      collectText(subreddit, fields.subreddit);
      collectText(title, fields.redditTitle);
      collectText(remainingPost, redditOther);
    } else {
      collectText(catalogue.subreddit, redditOther);
    }
    for (const [key, value] of Object.entries(entry)) {
      if (key !== 'images' && !(groupFields && key === 'post')) collectText(value, redditOther);
    }
    return fields;
  }

  // Both the inputs and the returned records are in the same order. Only the
  // saved media entry and its post contribute fields, even in a gallery.
  function searchMatches(text, filenames, groupFields) {
    const catalogue = parse(text);
    const matchesByName = new Map();
    const names = filenames.map(name => name.normalize());
    const requestedNames = new Set(names);
    for (const [id, entry] of cataloguePosts(catalogue)) {
      let postFields;
      for (const [name, image] of mediaEntries(entry)) {
        if (!requestedNames.has(name)) continue;
        if (!postFields) postFields = postSearchFields(catalogue, id, entry, groupFields);
        let fields = matchesByName.get(name);
        if (!fields) matchesByName.set(name, fields = {});
        for (const [key, values] of Object.entries(postFields)) {
          const field = fields[key] || (fields[key] = new Set());
          for (const value of values) field.add(value);
        }
        if (groupFields) {
          for (const [key, value] of Object.entries(image)) {
            if (key !== 'filename') collectText(value, fields.redditOther);
          }
        } else {
          collectText(image, fields.redditOther);
        }
      }
    }
    return names.map(name => matchesByName.get(name));
  }

  function fieldText(fields, key) {
    return fields ? Array.from(fields[key]).join('\n') : '';
  }

  function searchIndex(text, filenames) {
    return searchMatches(text, filenames, false).map(fields => fieldText(fields, 'redditOther'));
  }

  function fieldSearchIndex(text, filenames) {
    return searchMatches(text, filenames, true).map(fields => ({
      redditUser: fieldText(fields, 'redditUser'),
      subreddit: fieldText(fields, 'subreddit'),
      redditTitle: fieldText(fields, 'redditTitle'),
      redditOther: fieldText(fields, 'redditOther')
    }));
  }

  // Return destination identifiers, never URLs taken from the catalogue.
  function mediaPostCatalogue(text) {
    const catalogue = parse(text);
    if (!catalogue) return null;
    const catalogueSubreddit = validSubreddit(catalogue.subreddit);
    const postsByName = new Map();
    const postSubreddits = new Map();
    let hasPost = false;
    let matchesFolder = catalogueSubreddit !== null;
    for (const [id, entry] of cataloguePosts(catalogue)) {
      const postId = id.toLowerCase();
      const postSubreddit = validSubreddit(entry.post.subreddit);
      const subreddit = postSubreddit || catalogueSubreddit;
      hasPost = true;
      if (postSubreddit) {
        postSubreddits.set(postId, postSubreddit);
        if (postSubreddit.toLowerCase() !== catalogueSubreddit?.toLowerCase()) matchesFolder = false;
      }
      for (const [name, image] of mediaEntries(entry)) {
        if (image.state !== undefined && image.state !== 'complete') continue;
        const namedPost = /^rd1__post-([a-z0-9]+)__/i.exec(name)?.[1].toLowerCase();
        if (!postsByName.has(name) || namedPost === postId) postsByName.set(name, [postId, subreddit]);
      }
    }
    return {
      media: Array.from(postsByName, ([name, post]) => [name, ...post]),
      postSubreddits: Object.fromEntries(postSubreddits),
      subreddit: hasPost && matchesFolder ? catalogueSubreddit : null
    };
  }

  function mediaPostIndex(text) {
    return mediaPostCatalogue(text)?.media || [];
  }

  function mediaFilenamePostId(filename) {
    if (typeof filename !== 'string' || /[\x00-\x1f\x7f/\\]/.test(filename)) return null;
    // Chromium can append a collision counter or sanitize percent escapes to _HH.
    const file = /^(.*?)(?: \([0-9]+\))?\.[a-z0-9]{1,10}$/i.exec(filename);
    const fields = file && /^rd1__post-([a-z0-9]{1,32})__([0-9]+)__(?:src-(.+)|ref-(?:catalogue|manifest))$/i.exec(file[1]);
    if (!fields || !Number.isSafeInteger(Number(fields[2])) || Number(fields[2]) < 1) return null;
    if (fields[3]) {
      try {
        const source = decodeURIComponent(fields[3].replace(/_([a-f0-9]{2})/gi, '%$1'));
        if (!/^(?:i\.redd\.it|preview\.redd\.it|external-preview\.redd\.it|i\.redditmedia\.com|v\.redd\.it)\/[^?#\\\x00-\x20\x7f]+$/i.test(source)) return null;
      } catch {
        return null;
      }
    }
    return fields[1].toLowerCase();
  }

  function legacyManifestSubreddit(text, postId) {
    const manifest = parseJson(text);
    if (!isPostId(postId) || !isObject(manifest) || manifest.schemaVersion !== schemaVersion ||
      manifest.filenameFormat !== filenameFormat || !Array.isArray(manifest.images) || !isObject(manifest.post) ||
      !isPostId(manifest.post.id) || manifest.post.id.toLowerCase() !== postId.toLowerCase()) return null;
    return validSubreddit(manifest.post.subreddit);
  }

  const codec = Object.freeze({ CATALOGUE_FILENAME, buildEntry, buildSnapshot, parse, searchIndex, fieldSearchIndex, mediaPostIndex,
    mediaPostCatalogue, mediaFilenamePostId, legacyManifestSubreddit });
  if (typeof module !== 'undefined' && module.exports) module.exports = codec;
  else globalThis.RedditCatalogueCodec = codec;
})();
