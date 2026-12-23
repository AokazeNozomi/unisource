// Paperback host prelude (U6): web-platform globals shared by the 0.8 and 0.9
// adapters. Evaluated after the Dart host installs `__pbHost` and before any
// source bundle. Only primitives cross into Dart: one HTTP exchange, a timer
// wake-up, a browser call, and synchronous text/byte codecs. Everything a
// source can observe as state (timers, interceptors, selectors, cookies) is
// held here in JS, because the promise bridge drops host calls that are still
// pending when an operation ends.
(function () {
  'use strict';
  const H = globalThis.__pbHost;

  // ---- timers -------------------------------------------------------------
  // Timer state lives in JS. The host call is only a re-armable wake-up: when
  // an operation ends while a wake is pending, the bridge drops it, and the
  // next operation calls `__pbTimers.rearm()` so due timers still fire. A
  // promise parked on `Application.sleep` across operations therefore settles.
  const timers = new Map();
  let nextTimerId = 1;
  let armedFor = Infinity;
  let armToken = 0;

  function arm() {
    let due = Infinity;
    for (const t of timers.values()) if (t.due < due) due = t.due;
    if (due === Infinity || due >= armedFor) return;
    armedFor = due;
    const token = ++armToken;
    H.wake(Math.max(0, due - Date.now())).then(() => {
      if (token !== armToken) return;
      armedFor = Infinity;
      fire();
    });
  }

  function fire() {
    const now = Date.now();
    const due = [...timers.entries()]
      .filter(([, t]) => t.due <= now)
      .sort((a, b) => a[1].due - b[1].due || a[0] - b[0]);
    for (const [id, t] of due) {
      if (!timers.has(id)) continue;
      if (t.interval === null) timers.delete(id);
      else t.due = now + t.interval;
      try {
        t.fn(...t.args);
      } catch (e) {
        console.error('timer callback threw: ' + (e && e.stack ? e.stack : e));
      }
    }
    arm();
  }

  function addTimer(fn, ms, args, repeat) {
    if (typeof fn !== 'function') throw new TypeError('timer callback must be a function');
    const delay = Math.max(0, Number(ms) || 0);
    const id = nextTimerId++;
    timers.set(id, { fn, args, due: Date.now() + delay, interval: repeat ? Math.max(1, delay) : null });
    arm();
    return id;
  }

  globalThis.setTimeout = (fn, ms, ...args) => addTimer(fn, ms, args, false);
  globalThis.setInterval = (fn, ms, ...args) => addTimer(fn, ms, args, true);
  globalThis.clearTimeout = (id) => { timers.delete(id); };
  globalThis.clearInterval = globalThis.clearTimeout;
  globalThis.queueMicrotask = (fn) => { Promise.resolve().then(fn); };
  globalThis.__pbTimers = {
    rearm() {
      armedFor = Infinity;
      armToken++;
      arm();
    },
    get pending() { return timers.size; },
  };

  // ---- bytes and text ------------------------------------------------------
  function toBytes(value) {
    if (value instanceof Uint8Array) return value;
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    if (Array.isArray(value)) return new Uint8Array(value);
    throw new TypeError('expected bytes, got ' + typeof value);
  }
  function toArrayBuffer(bytes) {
    return bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength
      ? bytes.buffer
      : bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  }
  globalThis.__pbBytes = { toBytes, toArrayBuffer };

  class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(input = '') { return H.utf8Encode(String(input)); }
  }
  class TextDecoder {
    constructor(label = 'utf-8') {
      const l = String(label).toLowerCase();
      if (l === 'utf-8' || l === 'utf8') this._enc = 'utf-8';
      else if (l === 'ascii' || l === 'latin1' || l === 'iso-8859-1' || l === 'us-ascii') this._enc = 'latin1';
      else if (l === 'utf-16' || l === 'utf-16le') this._enc = 'utf-16le';
      else throw new RangeError('[capability-unavailable] TextDecoder encoding "' + label + '"');
    }
    get encoding() { return this._enc === 'latin1' ? 'windows-1252' : this._enc; }
    decode(input) {
      if (input === undefined) return '';
      const bytes = toBytes(input);
      if (this._enc === 'utf-8') return H.utf8Decode(bytes);
      if (this._enc === 'latin1') return H.latin1Decode(bytes);
      return H.utf16Decode(bytes);
    }
  }
  globalThis.TextEncoder = TextEncoder;
  globalThis.TextDecoder = TextDecoder;

  globalThis.btoa = (s) => {
    const str = String(s);
    const bytes = new Uint8Array(str.length);
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c > 255) throw new Error('btoa: character out of Latin1 range');
      bytes[i] = c;
    }
    return H.base64Encode(bytes);
  };
  globalThis.atob = (s) => H.latin1Decode(H.base64Decode(String(s).replace(/[\t\n\f\r ]/g, '')));

  // ---- misc ------------------------------------------------------------------
  if (typeof globalThis.structuredClone !== 'function') {
    globalThis.structuredClone = (v) => (v === undefined ? undefined : JSON.parse(JSON.stringify(v)));
  }

  // Normalises a value for the trip to Dart: Dates become ISO strings, byte
  // views become Uint8Arrays, functions and undefined are dropped.
  globalThis.__pbPlain = function plain(v, depth = 0) {
    if (depth > 48) return null;
    if (v === null || v === undefined) return null;
    if (v instanceof Date) return isNaN(v.getTime()) ? null : v.toISOString();
    if (v instanceof ArrayBuffer || ArrayBuffer.isView(v)) return toBytes(v).slice();
    if (Array.isArray(v)) return v.map((x) => plain(x, depth + 1));
    switch (typeof v) {
      case 'string':
      case 'boolean':
        return v;
      case 'number':
        return Number.isFinite(v) ? v : null;
      case 'bigint':
        return v.toString();
      case 'object': {
        const out = {};
        for (const k of Object.keys(v)) {
          const x = v[k];
          if (x === undefined || typeof x === 'function' || typeof x === 'symbol') continue;
          out[k] = plain(x, depth + 1);
        }
        return out;
      }
      default:
        return null;
    }
  };

  function normalizeDomain(raw) {
    return String(raw || '').trim().replace(/^\./, '').toLowerCase();
  }

  function isIpAddress(host) {
    return /^\d+(\.\d+){3}$/.test(host) || host.includes(':');
  }

  function isAllowedCookieDomain(requestHost, rawDomain) {
    const host = String(requestHost || '').toLowerCase();
    const domain = normalizeDomain(rawDomain);
    if (!host || !domain) return false;
    if (host === domain) return true;
    // Reject single-label / TLD-like domains (e.g. ".com") and IP literals.
    if (!domain.includes('.') || isIpAddress(host)) return false;
    return host.endsWith('.' + domain);
  }

  function parseUrlParts(rawUrl) {
    const s = String(rawUrl || '');
    const m = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^/?#]*)([^?#]*)/.exec(s);
    const scheme = m ? m[1].toLowerCase() : '';
    const host = H.hostOf(s).toLowerCase();
    const path = m && m[3] && m[3].startsWith('/') ? m[3] : '/';
    return { scheme, host, path };
  }

  function pathMatches(requestPath, cookiePath) {
    const cp = cookiePath && String(cookiePath).startsWith('/') ? String(cookiePath) : '/';
    const rp = requestPath && String(requestPath).startsWith('/') ? String(requestPath) : '/';
    if (rp === cp) return true;
    if (rp.startsWith(cp)) {
      if (cp.endsWith('/')) return true;
      if (rp[cp.length] === '/') return true;
    }
    return false;
  }

  function isCookieExpired(cookie, nowMs) {
    if (!cookie || cookie.expires === undefined || cookie.expires === null) return false;
    const t = cookie.expires instanceof Date ? cookie.expires.getTime() : Date.parse(String(cookie.expires));
    return Number.isFinite(t) && t <= nowMs;
  }

  globalThis.__pbCookies = {
    normalizeDomain,
    isAllowedCookieDomain,
    parseUrlParts,
    pathMatches,
    isCookieExpired,
  };

  // Parses `Set-Cookie` header values with RFC 6265 domain/path/secure/expiry
  // validation so a host cannot poison cookies for unrelated or TLD domains.
  globalThis.__pbParseSetCookie = function (values, url) {
    const host = H.hostOf(url).toLowerCase();
    const now = Date.now();
    const out = [];
    for (const raw of values || []) {
      const props = String(raw).split(';');
      const first = props.shift();
      const eq = first.indexOf('=');
      if (eq <= 0) continue;
      const name = first.slice(0, eq).trim();
      const value = first.slice(eq + 1).trim();
      if (!name) continue;
      let domain;
      let hasDomain = false;
      let path;
      let expires;
      let maxAge;
      let secure = false;
      let httpOnly = false;
      for (const p of props) {
        const idx = p.indexOf('=');
        const attr = (idx < 0 ? p : p.slice(0, idx)).trim().toLowerCase();
        const val = idx < 0 ? '' : p.slice(idx + 1).trim();
        switch (attr) {
          case 'expires': {
            const d = new Date(val);
            if (!isNaN(d.getTime())) expires = d;
            break;
          }
          case 'max-age': {
            if (/^-?\d+$/.test(val)) {
              const secs = Number(val);
              if (Number.isFinite(secs)) maxAge = secs;
            }
            break;
          }
          case 'domain':
            hasDomain = true;
            domain = val;
            break;
          case 'path':
            if (val.startsWith('/')) path = val;
            break;
          case 'secure':
            secure = true;
            break;
          case 'httponly':
            httpOnly = true;
            break;
        }
      }
      if (hasDomain) {
        if (!isAllowedCookieDomain(host, domain)) continue;
        domain = normalizeDomain(domain);
      } else {
        domain = host;
      }
      // RFC 6265: Max-Age takes precedence over Expires.
      let effectiveExpires = expires;
      if (maxAge !== undefined) {
        effectiveExpires = maxAge <= 0 ? new Date(0) : new Date(now + maxAge * 1000);
      }
      out.push({
        name,
        value,
        domain,
        path: path || '/',
        expires: effectiveExpires,
        secure,
        httpOnly,
      });
    }
    return out;
  };

  function originOf(rawUrl) {
    const m = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^/?#]+)/.exec(String(rawUrl || ''));
    if (!m) return '';
    const scheme = m[1].toLowerCase();
    let authority = m[2].toLowerCase();
    const at = authority.lastIndexOf('@');
    if (at >= 0) authority = authority.slice(at + 1);
    const defaultPort = scheme === 'http' ? ':80' : scheme === 'https' ? ':443' : '';
    if (defaultPort && authority.endsWith(defaultPort)) {
      authority = authority.slice(0, -defaultPort.length);
    }
    return scheme + '://' + authority;
  }

  function stripHeaders(headers, lowerNames) {
    const out = {};
    for (const k of Object.keys(headers || {})) {
      if (!lowerNames.has(k.toLowerCase())) out[k] = headers[k];
    }
    return out;
  }

  // Follows redirects for one logical request. `next(proposed, response)` may
  // replace or cancel (return undefined) the proposed request. Each hop is one
  // host exchange; cookies set by a hop travel with the next same-origin hop.
  // Cross-origin redirects strip Authorization and Cookie headers/cookies;
  // method downgrades (e.g. POST->GET) strip Content-Type and Content-Length.
  globalThis.__pbFetchFollowing = async function (wire, next, maxRedirects = 10) {
    let current = wire;
    // Every hop's cookies, oldest first, for hosts that keep a cookie jar.
    const hops = [];
    for (let hop = 0; ; hop++) {
      const raw = await H.fetch(current);
      hops.push(raw);
      const redirect = raw.redirectUrl;
      if (!redirect || hop >= maxRedirects) return { raw, request: current, hops };
      const method = String(current.method || 'GET').toUpperCase();
      const keepMethod = raw.status === 307 || raw.status === 308 || (method === 'GET' || method === 'HEAD');
      const sameOrigin = originOf(raw.url) !== '' && originOf(raw.url) === originOf(redirect);
      const toStrip = new Set();
      if (!sameOrigin) {
        toStrip.add('authorization');
        toStrip.add('cookie');
      }
      if (!keepMethod) {
        toStrip.add('content-type');
        toStrip.add('content-length');
      }
      const nextHeaders = toStrip.size > 0 ? stripHeaders(current.headers, toStrip) : { ...(current.headers || {}) };
      const nextCookies = sameOrigin ? { ...(current.cookies || {}) } : {};
      if (sameOrigin) {
        const nextParts = parseUrlParts(redirect);
        const now = Date.now();
        for (const c of globalThis.__pbParseSetCookie(raw.setCookie, raw.url)) {
          if (isCookieExpired(c, now)) {
            delete nextCookies[c.name];
          } else if ((!c.secure || nextParts.scheme === 'https') && pathMatches(nextParts.path, c.path)) {
            nextCookies[c.name] = c.value;
          }
        }
      }
      let proposed = {
        url: redirect,
        method: keepMethod ? method : 'GET',
        headers: nextHeaders,
        body: keepMethod ? current.body : undefined,
        cookies: nextCookies,
      };
      if (next) {
        proposed = await next(proposed, raw);
        if (!proposed) return { raw, request: current, hops };
      }
      current = proposed;
    }
  };
})();
