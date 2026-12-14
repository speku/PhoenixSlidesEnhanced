/* Portable Reddit catalogue format shared by Raccoon and Phoenix Slides. */
(() => {
  'use strict';

  const CATALOGUE_FILENAME = 'reddit-catalogue.json';
  const schemaVersion = 1;
  const kind = 'reddit-download-catalogue';
  const filenameFormat = 'rd1';
  const maximumSize = 64 * 1024 * 1024;
  const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);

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
  function parse(text) {
    if (typeof text !== 'string' || text.length > maximumSize) return null;
    let data;
    try {
      data = JSON.parse(text.replace(/^\uFEFF/, ''));
    } catch {
      return null;
    }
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
      if (id.length > 0 && id.length <= 32 && !/[^a-z0-9]/i.test(id) && isObject(entry) && isObject(entry.post) &&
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
  function mediaPostIndex(text) {
    const catalogue = parse(text);
    const postsByName = new Map();
    for (const [id, entry] of cataloguePosts(catalogue)) {
      const postId = id.toLowerCase();
      const subreddit = [entry.post.subreddit, catalogue.subreddit]
        .find(value => typeof value === 'string' && value.length > 0 && value.length <= 21 && !/[^a-z0-9_]/i.test(value)) || null;
      for (const [name, image] of mediaEntries(entry)) {
        if (image.state !== undefined && image.state !== 'complete') continue;
        const namedPost = /^rd1__post-([a-z0-9]+)__/i.exec(name)?.[1].toLowerCase();
        if (!postsByName.has(name) || namedPost === postId) postsByName.set(name, [postId, subreddit]);
      }
    }
    return Array.from(postsByName, ([name, post]) => [name, ...post]);
  }

  const codec = Object.freeze({ CATALOGUE_FILENAME, buildEntry, buildSnapshot, parse, searchIndex, fieldSearchIndex, mediaPostIndex });
  if (typeof module !== 'undefined' && module.exports) module.exports = codec;
  else globalThis.RedditCatalogueCodec = codec;
})();
