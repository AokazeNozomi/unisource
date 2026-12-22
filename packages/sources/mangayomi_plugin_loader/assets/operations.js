// Mangayomi JS operation glue: instantiates DefaultExtension once and routes
// every Mangayomi MProvider operation through structured `{ok}` / `{failure}`
// envelopes without string interpolation.
(function () {
  'use strict';

  let instance = null;

  function isNotImplemented(err) {
    const msg = String((err && err.message) || err || '');
    return /\bnot implemented\b/i.test(msg);
  }

  function failureOf(err) {
    const message = String((err && err.message) || err);
    const tagged = /^\[([a-z-]+)\]\s*(.*)$/s.exec(message);
    if (tagged) return { code: tagged[1], message: tagged[2] };
    const name = (err && err.name) || 'Error';
    return {
      code: 'source-error',
      message: `${name}: ${message}`,
      stack: err && err.stack ? String(err.stack) : undefined,
    };
  }

  function plain(v) {
    if (v === undefined || v === null) return null;
    try {
      return JSON.parse(JSON.stringify(v));
    } catch (_) {
      return v;
    }
  }

  async function guard(body) {
    try {
      return { ok: plain(await body()) };
    } catch (e) {
      return { failure: failureOf(e) };
    } finally {
      globalThis.__myDom.clear();
    }
  }

  function ensureExtension() {
    if (!instance) {
      if (typeof DefaultExtension !== 'function') {
        throw new Error('[artifact-incompatible] Source did not define DefaultExtension');
      }
      instance = new DefaultExtension();
    }
    return instance;
  }

  globalThis.__myOpsLoad = () =>
    guard(async () => {
      const ext = ensureExtension();
      let supportsLatest = true;
      try {
        supportsLatest = Boolean(ext.supportsLatest);
      } catch (e) {
        if (!isNotImplemented(e)) throw e;
        supportsLatest = true;
      }
      let baseUrl = (globalThis.__mySource && globalThis.__mySource.baseUrl) || '';
      try {
        if (typeof ext.getBaseUrl === 'function') {
          const b = ext.getBaseUrl();
          if (typeof b === 'string' && b.length > 0) baseUrl = b;
        } else if (typeof ext.baseUrl === 'string' && ext.baseUrl.length > 0) {
          baseUrl = ext.baseUrl;
        }
      } catch (e) {
        if (!isNotImplemented(e)) throw e;
      }
      let prefs = [];
      try {
        const rawPrefs = ext.getSourcePreferences();
        if (Array.isArray(rawPrefs)) prefs = rawPrefs;
      } catch (e) {
        if (!isNotImplemented(e)) throw e;
      }
      let headers = {};
      try {
        const h = ext.getHeaders(baseUrl);
        if (h && typeof h === 'object') headers = h;
      } catch (e) {
        if (!isNotImplemented(e)) throw e;
      }
      return { supportsLatest, baseUrl, preferences: prefs, headers };
    });

  globalThis.__myOpsGetHeaders = (url) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const h = ext.getHeaders(url || '');
        return h && typeof h === 'object' ? h : {};
      } catch (e) {
        if (isNotImplemented(e)) return {};
        throw e;
      }
    });

  globalThis.__myOpsGetPopular = (page) =>
    guard(async () => {
      const ext = ensureExtension();
      return (await ext.getPopular(Number(page))) || { list: [], hasNextPage: false };
    });

  globalThis.__myOpsGetLatestUpdates = (page) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        return (await ext.getLatestUpdates(Number(page))) || { list: [], hasNextPage: false };
      } catch (e) {
        if (isNotImplemented(e)) {
          throw new Error('[capability-unavailable] Source does not implement getLatestUpdates');
        }
        throw e;
      }
    });

  globalThis.__myOpsSearch = (query, page, filtersJson) =>
    guard(async () => {
      const ext = ensureExtension();
      const filters = filtersJson ? JSON.parse(filtersJson) : [];
      return (await ext.search(String(query ?? ''), Number(page), filters)) || { list: [], hasNextPage: false };
    });

  globalThis.__myOpsGetDetail = (url) =>
    guard(async () => {
      const ext = ensureExtension();
      return (await ext.getDetail(String(url))) || {};
    });

  globalThis.__myOpsGetPageList = (url) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const pages = await ext.getPageList(String(url));
        return Array.isArray(pages) ? pages : [];
      } catch (e) {
        if (isNotImplemented(e)) {
          throw new Error('[capability-unavailable] Source does not implement getPageList');
        }
        throw e;
      }
    });

  globalThis.__myOpsGetVideoList = (url) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const videos = await ext.getVideoList(String(url));
        return Array.isArray(videos) ? videos : [];
      } catch (e) {
        if (isNotImplemented(e)) {
          throw new Error('[capability-unavailable] Source does not implement getVideoList');
        }
        throw e;
      }
    });

  globalThis.__myOpsGetHtmlContent = (name, url) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const fn = ext.getHtmlContent;
        const result = fn.length <= 1 ? await fn.call(ext, String(url)) : await fn.call(ext, String(name ?? ''), String(url));
        return result == null ? '' : String(result);
      } catch (e) {
        if (isNotImplemented(e)) {
          throw new Error('[capability-unavailable] Source does not implement getHtmlContent');
        }
        throw e;
      }
    });

  globalThis.__myOpsCleanHtmlContent = (html) =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const result = await ext.cleanHtmlContent(String(html ?? ''));
        return result == null ? '' : String(result);
      } catch (e) {
        if (isNotImplemented(e)) {
          throw new Error('[capability-unavailable] Source does not implement cleanHtmlContent');
        }
        throw e;
      }
    });

  globalThis.__myOpsGetFilterList = () =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const filters = ext.getFilterList();
        return Array.isArray(filters) ? filters : [];
      } catch (e) {
        if (isNotImplemented(e)) return [];
        throw e;
      }
    });

  globalThis.__myOpsGetSourcePreferences = () =>
    guard(async () => {
      const ext = ensureExtension();
      try {
        const prefs = ext.getSourcePreferences();
        return Array.isArray(prefs) ? prefs : [];
      } catch (e) {
        if (isNotImplemented(e)) return [];
        throw e;
      }
    });
})();
