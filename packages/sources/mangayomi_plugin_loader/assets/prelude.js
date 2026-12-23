// Mangayomi JavaScript extension prelude.
// Provides MProvider, Client, Document, Element, SharedPreferences, String
// helpers, crypto/unpack/date/webview/EPUB/HLS globals, and all 18 video/cloud
// extractors over host callbacks installed by MangayomiJsHost.
(function () {
  'use strict';

  String.prototype.substringAfter = function (pattern) {
    const startIndex = this.indexOf(pattern);
    if (startIndex === -1) return this.substring(0);
    return this.substring(startIndex + pattern.length);
  };

  String.prototype.substringAfterLast = function (pattern) {
    const idx = this.lastIndexOf(pattern);
    if (idx === -1) return this.substring(0);
    return this.substring(idx + pattern.length);
  };

  String.prototype.substringBefore = function (pattern) {
    const endIndex = this.indexOf(pattern);
    if (endIndex === -1) return this.substring(0);
    return this.substring(0, endIndex);
  };

  String.prototype.substringBeforeLast = function (pattern) {
    const endIndex = this.lastIndexOf(pattern);
    if (endIndex === -1) return this.substring(0);
    return this.substring(0, endIndex);
  };

  String.prototype.substringBetween = function (left, right) {
    const index = this.indexOf(left);
    if (index === -1) return '';
    const leftIndex = index + left.length;
    const rightIndex = this.indexOf(right, leftIndex);
    if (rightIndex === -1) return '';
    return this.substring(leftIndex, rightIndex);
  };

  class MProvider {
    get source() {
      return globalThis.__mySource;
    }
    get supportsLatest() {
      throw new Error('supportsLatest not implemented');
    }
    getHeaders(url) {
      throw new Error('getHeaders not implemented');
    }
    async getPopular(page) {
      throw new Error('getPopular not implemented');
    }
    async getLatestUpdates(page) {
      throw new Error('getLatestUpdates not implemented');
    }
    async search(query, page, filters) {
      throw new Error('search not implemented');
    }
    async getDetail(url) {
      throw new Error('getDetail not implemented');
    }
    async getPageList(url) {
      throw new Error('getPageList not implemented');
    }
    async getVideoList(url) {
      throw new Error('getVideoList not implemented');
    }
    async getHtmlContent(name, url) {
      throw new Error('getHtmlContent not implemented');
    }
    async cleanHtmlContent(html) {
      throw new Error('cleanHtmlContent not implemented');
    }
    getFilterList() {
      throw new Error('getFilterList not implemented');
    }
    getSourcePreferences() {
      throw new Error('getSourcePreferences not implemented');
    }
  }

  class Client {
    constructor(reqcopyWith) {
      this.reqcopyWith = reqcopyWith || null;
    }
    async head(url, headers) {
      return await globalThis.__myHost.http('HEAD', url, headers || null, null, this.reqcopyWith);
    }
    async get(url, headers) {
      return await globalThis.__myHost.http('GET', url, headers || null, null, this.reqcopyWith);
    }
    async post(url, headers, body) {
      return await globalThis.__myHost.http('POST', url, headers || null, body === undefined ? null : body, this.reqcopyWith);
    }
    async put(url, headers, body) {
      return await globalThis.__myHost.http('PUT', url, headers || null, body === undefined ? null : body, this.reqcopyWith);
    }
    async delete(url, headers, body) {
      return await globalThis.__myHost.http('DELETE', url, headers || null, body === undefined ? null : body, this.reqcopyWith);
    }
    async patch(url, headers, body) {
      return await globalThis.__myHost.http('PATCH', url, headers || null, body === undefined ? null : body, this.reqcopyWith);
    }
  }

  class Element {
    constructor(key) {
      this.key = key;
    }
    getString(type) {
      return globalThis.__myDom.eleString(type, this.key);
    }
    get text() { return this.getString('text'); }
    get outerHtml() { return this.getString('outerHtml'); }
    get innerHtml() { return this.getString('innerHtml'); }
    get className() { return this.getString('className'); }
    get localName() { return this.getString('localName'); }
    get namespaceUri() { return this.getString('namespaceUri'); }
    get getSrc() { return this.getString('getSrc'); }
    get getImg() { return this.getString('getImg'); }
    get getHref() { return this.getString('getHref'); }
    get getDataSrc() { return this.getString('getDataSrc'); }
    get parent() {
      return new Element(globalThis.__myDom.eleSibling('parent', this.key));
    }
    getElementSibling(type) {
      return new Element(globalThis.__myDom.eleSibling(type, this.key));
    }
    get previousElementSibling() { return this.getElementSibling('previousElementSibling'); }
    get nextElementSibling() { return this.getElementSibling('nextElementSibling'); }
    getElementsListBy(type, name) {
      const keys = globalThis.__myDom.eleBy(type, name || '', this.key);
      return keys.map((k) => new Element(k));
    }
    get children() { return this.getElementsListBy('children', ''); }
    getElementsByTagName(name) { return this.getElementsListBy('getElementsByTagName', name); }
    getElementsByClassName(name) { return this.getElementsListBy('getElementsByClassName', name); }
    selectFirst(selector) {
      return new Element(globalThis.__myDom.eleSelectFirst(selector, this.key));
    }
    select(selector) {
      return globalThis.__myDom.eleSelect(selector, this.key).map((k) => new Element(k));
    }
    attr(name) { return globalThis.__myDom.eleAttr(name, this.key); }
    hasAttr(name) { return globalThis.__myDom.eleHasAttr(name, this.key); }
    xpath(expr) { return globalThis.__myDom.eleXpath(expr, this.key); }
    xpathFirst(expr) { return globalThis.__myDom.eleXpathFirst(expr, this.key); }
  }

  class Document {
    constructor(html) {
      this.html = html == null ? '' : String(html);
    }
    getElement(type) {
      return new Element(globalThis.__myDom.docElement(this.html, type));
    }
    get body() { return this.getElement('body'); }
    get documentElement() { return this.getElement('documentElement'); }
    get head() { return this.getElement('head'); }
    get parent() { return this.getElement('parent'); }
    getString(type) { return globalThis.__myDom.docString(this.html, type); }
    get text() { return this.getString('text'); }
    get outerHtml() { return this.getString('outerHtml'); }
    selectFirst(selector) {
      return new Element(globalThis.__myDom.docSelectFirst(this.html, selector));
    }
    select(selector) {
      return globalThis.__myDom.docSelect(this.html, selector).map((k) => new Element(k));
    }
    xpath(expr) { return globalThis.__myDom.docXpath(this.html, expr); }
    xpathFirst(expr) { return globalThis.__myDom.docXpathFirst(this.html, expr); }
    getElementsListBy(type, name) {
      return globalThis.__myDom.docBy(this.html, type, name || '').map((k) => new Element(k));
    }
    get children() { return this.getElementsListBy('children', ''); }
    getElementsByTagName(name) { return this.getElementsListBy('getElementsByTagName', name); }
    getElementsByClassName(name) { return this.getElementsListBy('getElementsByClassName', name); }
    getElementById(id) {
      return new Element(globalThis.__myDom.docById(this.html, id));
    }
    attr(name) { return globalThis.__myDom.docAttr(this.html, name); }
    hasAttr(name) { return globalThis.__myDom.docHasAttr(this.html, name); }
  }

  class SharedPreferences {
    get(key) {
      return globalThis.__myHost.prefGet(String(key));
    }
    getString(key, defaultValue) {
      return globalThis.__myHost.prefGetString(String(key), defaultValue === undefined ? '' : String(defaultValue));
    }
    setString(key, value) {
      return globalThis.__myHost.prefSetString(String(key), value === undefined ? '' : String(value));
    }
  }

  globalThis.MProvider = MProvider;
  globalThis.Client = Client;
  globalThis.Document = Document;
  globalThis.Element = Element;
  globalThis.SharedPreferences = SharedPreferences;
  globalThis.parseHtml = (html) => new Document(html);
  globalThis.xpath = (html, expr) => new Document(html).xpath(expr);

  globalThis.cryptoHandler = (text, iv, secretKeyString, encrypt) =>
    globalThis.__myHost.cryptoHandler(String(text ?? ''), String(iv ?? ''), String(secretKeyString ?? ''), Boolean(encrypt));
  globalThis.encryptAESCryptoJS = (plainText, passphrase) =>
    globalThis.__myHost.encryptAESCryptoJS(String(plainText ?? ''), String(passphrase ?? ''));
  globalThis.decryptAESCryptoJS = (encrypted, passphrase) =>
    globalThis.__myHost.decryptAESCryptoJS(String(encrypted ?? ''), String(passphrase ?? ''));
  globalThis.decryptAESGCM = (encrypted, keyHex, ivHex, tagHex = '') =>
    globalThis.__myHost.decryptAESGCM(String(encrypted ?? ''), String(keyHex ?? ''), String(ivHex ?? ''), String(tagHex ?? ''));
  globalThis.deobfuscateJsPassword = (inputString) =>
    globalThis.__myHost.deobfuscateJsPassword(String(inputString ?? ''));
  globalThis.unpackJs = (packedJS) => globalThis.__myHost.unpackJs(String(packedJS ?? ''));
  globalThis.unpackJsAndCombine = (scriptBlock) => globalThis.__myHost.unpackJsAndCombine(String(scriptBlock ?? ''));
  globalThis.parseDates = (value, dateFormat = '', dateFormatLocale = '') =>
    globalThis.__myHost.parseDates(Array.isArray(value) ? value : [value], String(dateFormat ?? ''), String(dateFormatLocale ?? ''));

  globalThis.substringAfter = (s, p) => String(s ?? '').substringAfter(String(p ?? ''));
  globalThis.substringAfterLast = (s, p) => String(s ?? '').substringAfterLast(String(p ?? ''));
  globalThis.substringBefore = (s, p) => String(s ?? '').substringBefore(String(p ?? ''));
  globalThis.substringBeforeLast = (s, p) => String(s ?? '').substringBeforeLast(String(p ?? ''));
  globalThis.substringBetween = (s, l, r) => String(s ?? '').substringBetween(String(l ?? ''), String(r ?? ''));
  globalThis.getUrlWithoutDomain = (url) => globalThis.__myHost.getUrlWithoutDomain(String(url ?? ''));
  globalThis.getMapValue = (source, attr, encode = false) =>
    globalThis.__myHost.getMapValue(String(source ?? ''), String(attr ?? ''), Boolean(encode));
  globalThis.parseStatus = (status, statusList = []) =>
    globalThis.__myHost.parseStatus(String(status ?? ''), Array.isArray(statusList) ? statusList : []);
  // Executed inside QuickJS so libregexp honours the QuickJS interrupt
  // handler / operation deadline instead of hanging the Dart host isolate.
  globalThis.regExp = (expression, source, replace, type, group) => {
    const expr = String(expression ?? '');
    const src = String(source ?? '');
    const rep = String(replace ?? '');
    const mode = Number(type ?? 0);
    const grp = Number(group ?? 0);
    try {
      if (mode === 0) {
        return src.replace(new RegExp(expr, 'g'), () => rep);
      }
      const match = new RegExp(expr).exec(src);
      if (!match) return '';
      return Number.isInteger(grp) && grp >= 0 && grp < match.length && match[grp] !== undefined
        ? match[grp]
        : '';
    } catch (_) {
      return '';
    }
  };
  globalThis.sortMapList = (list, value, type = 0) =>
    globalThis.__myHost.sortMapList(Array.isArray(list) ? list : [], String(value ?? ''), Number(type ?? 0));

  globalThis.evaluateJavascriptViaWebview = async (url, headers = {}, scripts = [], time = 30) =>
    await globalThis.__myHost.webview(String(url ?? ''), headers || {}, Array.isArray(scripts) ? scripts : [], Number(time ?? 30));

  globalThis.createHlsProxyUrl = async (url, headers = {}) =>
    await globalThis.__myHost.createHlsProxyUrl(String(url ?? ''), headers || {});

  globalThis.parseEpub = async (bookName, url, headers = {}) =>
    await globalThis.__myHost.parseEpub(String(bookName ?? ''), String(url ?? ''), headers || {});

  globalThis.parseEpubChapter = async (bookName, url, headers = {}, chapterTitle = '') =>
    await globalThis.__myHost.parseEpubChapter(String(bookName ?? ''), String(url ?? ''), headers || {}, String(chapterTitle ?? ''));

  const extractorNames = [
    'sibnetExtractor',
    'myTvExtractor',
    'okruExtractor',
    'voeExtractor',
    'vidBomExtractor',
    'streamlareExtractor',
    'sendVidExtractor',
    'yourUploadExtractor',
    'gogoCdnExtractor',
    'doodExtractor',
    'streamTapeExtractor',
    'mp4UploadExtractor',
    'streamWishExtractor',
    'filemoonExtractor',
    'quarkVideosExtractor',
    'ucVideosExtractor',
    'quarkFilesExtractor',
    'ucFilesExtractor',
  ];
  for (const name of extractorNames) {
    globalThis[name] = async (...args) => await globalThis.__myHost.extract(name, args);
  }
})();
