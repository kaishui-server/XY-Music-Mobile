/*
 * XY-Music · 洛雪（LX）兼容环境 v2
 * ---------------------------------------------------------------
 * 目标：以官方 lx-music-mobile 的 user-api-preload.js 为蓝本，在 QuickJS
 * 运行时里重建一套「以假乱真」的洛雪宿主环境，使被压缩 / 加密 / VM 化的
 * 订阅源脚本（例如 ikun v3：整段字节码 + 自解压 VM，源码里不存在
 * musicUrl / EVENT_NAMES 等任何明文契约串）无需任何改造即可运行。
 *
 * 与旧版（仅 lx.request + lx.on + lx.send 空实现）的差异：
 *   1. 完整的 lx.utils：crypto(md5 / randomBytes / aesEncrypt / aesDecrypt /
 *      rsaEncrypt) + buffer(from / bufToString)。v3 级脚本普遍在初始化阶段
 *      调 md5 做签名或版本校验，缺一个就是 TypeError + 整体不可用。
 *   2. 完整的 lx.request 契约：method / headers / body / form / formData /
 *      binary / timeout / redirect，返回 abort 函数，回调形如
 *      (err, response, body)，response.headers 为普通对象（脚本按
 *      resp.headers['set-cookie'] 取值）。
 *   3. lx.send('inited', { sources }) 真正被解析：平台、actions、qualitys
 *      回传给宿主（旧版是空实现，宿主只能靠静态正则猜平台）。
 *   4. lx.send('updateAlert', ...) 收集为提示，宿主可读可展示。
 *   5. 请求结果的契约校验（musicUrl / pic 必须是 http(s) 且 ≤2048，
 *      lyric 字段长度上限对齐官方），把脚本的裸错误变成可读原因。
 *   6. 每个插件一份独立 lx 实例；调用前后切换 globalThis.lx，并由宿主
 *      队列保证同一插件串行、不同插件不交叉。
 *
 * 明确不做（与官方移动端 preload 保持一致，避免把脚本骗进桌面分支）：
 *   - 不提供 zlib（移动端洛雪没有，脚本会自行降级）；
 *   - 不提供 Node 的 Buffer / process / require / window，脚本据此识别为
 *     移动端环境，走 lx.env === 'mobile' 分支。
 */
(function () {
  'use strict';

  var G = globalThis;

  /* ============================================================
   * 〇、官方洛雪同款反检测伪装（对齐 user-api-preload.js）
   * ------------------------------------------------------------
   * 官方 preload 会禁 eval / Function 构造器、把 Function.toString
   * 伪装成 native 风格、并定义不可枚举的 __lx_native__。v3 级脚本
   * （如 ikun）会探测这些特征来区分官方客户端与非官方宿主，探测
   * 失败即走降级分支（init 无签名 → 服务器授予受限会话 → 取流
   * 返回"购买卡密"占位语音）。这里逐项对齐，宿主自身改用捕获的
   * 原生 Function 引用执行脚本，不受禁用影响。
   * ============================================================ */
  var __realFunction = Function;
  var __realEval = eval;
  // 本文件随后会把 globalThis.Function / globalThis.eval 换成拒绝函数，这是
  // 给洛雪脚本做特征探测用的伪装。宿主侧的插件加载器（plugin_runtime.js 的
  // __xyLoadMusicFreePlugin、baka_v2_adapter.js 的 evaluateModule）也必须用
  // 捕获的原生构造器执行源码——它们若继续读 globalThis.Function，就会把
  // 伪装作用于自身，任何插件都在初始化阶段直接抛
  // "Dynamic code execution is not allowed."。这里把原生引用非枚举地
  // 暴露给宿主兜底。
  try {
    Object.defineProperty(G, '__xyRealFunction', {
      enumerable: false,
      configurable: true,
      writable: false,
      value: __realFunction,
    });
    Object.defineProperty(G, '__xyRealEval', {
      enumerable: false,
      configurable: true,
      writable: false,
      value: __realEval,
    });
  } catch (e) {
    G.__xyRealFunction = __realFunction;
    G.__xyRealEval = __realEval;
  }
  var __denyDynamicCode = function () {
    throw new Error('Dynamic code execution is not allowed.');
  };
  try {
    // 禁 eval（官方行为）
    G.eval = __denyDynamicCode;
    // 禁 Function 构造器（new Function / Function() 均抛错，typeof 仍为 'function'）
    G.Function = __denyDynamicCode;
    // Function.prototype.toString 伪装：对齐官方 preload 的行为
    var __origToString = Function.prototype.toString;
    // eslint-disable-next-line no-extend-native
    Function.prototype.toString = function () {
      try {
        var name = Object.getOwnPropertyDescriptors(this).name;
        return name && name.configurable
          ? __origToString.apply(this)
          : 'function ' + (this.name || '') + '() { [native code] }';
      } catch (e) {
        return 'function () { [native code] }';
      }
    };
    // 官方 preload 定义的 native 回调入口（脚本以此识别官方宿主；
    // key 校验照抄官方——脚本拿不到正确 key，调用只会得到 Invalid key）
    if (!('__lx_native__' in G)) {
      Object.defineProperty(G, '__lx_native__', {
        enumerable: false,
        configurable: false,
        writable: false,
        value: function (_key, action, data) { return 'Invalid key'; },
      });
    }
  } catch (e) { /* 老引擎不支持相应能力时保持原样 */ }


  var LX_VERSION = '2.0.0';
  var EVENT_NAMES = Object.freeze({
    request: 'request',
    inited: 'inited',
    updateAlert: 'updateAlert',
  });
  var LX_ACTIONS = ['musicUrl', 'lyric', 'pic'];
  /* 官方 user-api-preload.js 的三张基准表：平台白名单、逐源音质白名单、逐源动作白名单。
   * 插件自报的 actions/qualitys 必须与这里的白名单求交集，其余一律丢弃；
   * allSources 之外的平台（如 xm）即使脚本声明也不纳入。 */
  var LX_OFFICIAL_SOURCES = ['kw', 'kg', 'tx', 'wy', 'mg', 'local'];
  var LX_SUPPORT_QUALITYS = {
    kw: ['128k', '320k', 'flac', 'flac24bit'],
    kg: ['128k', '320k', 'flac', 'flac24bit'],
    tx: ['128k', '320k', 'flac', 'flac24bit'],
    wy: ['128k', '320k', 'flac', 'flac24bit'],
    mg: ['128k', '320k', 'flac', 'flac24bit'],
    local: [],
  };
  var LX_SUPPORT_ACTIONS = {
    kw: ['musicUrl'],
    kg: ['musicUrl'],
    tx: ['musicUrl'],
    wy: ['musicUrl'],
    mg: ['musicUrl'],
    xm: ['musicUrl'],
    local: ['musicUrl', 'lyric', 'pic'],
  };
  var LYRIC_LIMITS = { lyric: 51200, tlyric: 5120, rlyric: 5120, lxlyric: 8192 };
  var DEFAULT_TIMEOUT = 20000;

  var states = G.__xyLxPlugins || (G.__xyLxPlugins = new Map());

  /* ============================================================
   * 一、字节/编码基础工具
   * ============================================================ */

  function isBytes(value) {
    return value instanceof Uint8Array ||
      (value && value.constructor && value.constructor.name === 'Uint8Array') ||
      (value && typeof value === 'object' && typeof value.length === 'number' &&
        typeof value.byteLength === 'number');
  }

  function strToUtf8(str) {
    var out = [];
    for (var i = 0; i < str.length; i++) {
      var code = str.charCodeAt(i);
      if (code < 0x80) {
        out.push(code);
      } else if (code < 0x800) {
        out.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
      } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < str.length) {
        var next = str.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          var cp = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
          out.push(
            0xf0 | (cp >> 18),
            0x80 | ((cp >> 12) & 0x3f),
            0x80 | ((cp >> 6) & 0x3f),
            0x80 | (cp & 0x3f)
          );
          i++;
          continue;
        }
        out.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
      } else {
        out.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
      }
    }
    return new Uint8Array(out);
  }

  function utf8ToStr(bytes) {
    var out = '';
    var i = 0;
    while (i < bytes.length) {
      var b = bytes[i++];
      if (b < 0x80) {
        out += String.fromCharCode(b);
      } else if (b >= 0xc0 && b < 0xe0) {
        out += String.fromCharCode(((b & 0x1f) << 6) | (bytes[i++] & 0x3f));
      } else if (b >= 0xe0 && b < 0xf0) {
        out += String.fromCharCode(
          ((b & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f)
        );
      } else {
        var cp = ((b & 0x07) << 18) |
          ((bytes[i++] & 0x3f) << 12) |
          ((bytes[i++] & 0x3f) << 6) |
          (bytes[i++] & 0x3f);
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
      }
    }
    return out;
  }

  var B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var B64_LOOKUP = (function () {
    var table = {};
    for (var i = 0; i < B64_CHARS.length; i++) table[B64_CHARS[i]] = i;
    table['-'] = 62;
    table['_'] = 63;
    return table;
  })();

  function bytesToBase64(bytes) {
    var out = '';
    var i = 0;
    for (; i + 2 < bytes.length; i += 3) {
      var n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
      out += B64_CHARS[(n >> 18) & 63] + B64_CHARS[(n >> 12) & 63] +
        B64_CHARS[(n >> 6) & 63] + B64_CHARS[n & 63];
    }
    var rest = bytes.length - i;
    if (rest === 1) {
      var a = bytes[i] << 16;
      out += B64_CHARS[(a >> 18) & 63] + B64_CHARS[(a >> 12) & 63] + '==';
    } else if (rest === 2) {
      var b2 = (bytes[i] << 16) | (bytes[i + 1] << 8);
      out += B64_CHARS[(b2 >> 18) & 63] + B64_CHARS[(b2 >> 12) & 63] +
        B64_CHARS[(b2 >> 6) & 63] + '=';
    }
    return out;
  }

  function base64ToBytes(text) {
    var clean = String(text == null ? '' : text).replace(/[^A-Za-z0-9+/=_-]/g, '');
    var out = [];
    var buffer = 0;
    var bits = 0;
    for (var i = 0; i < clean.length; i++) {
      var ch = clean[i];
      if (ch === '=') break;
      var val = B64_LOOKUP[ch];
      if (val == null) continue;
      buffer = (buffer << 6) | val;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        out.push((buffer >> bits) & 0xff);
      }
    }
    return new Uint8Array(out);
  }

  function hexToBytes(text) {
    var clean = String(text == null ? '' : text).replace(/[^0-9a-fA-F]/g, '');
    if (clean.length % 2 === 1) clean = '0' + clean;
    var out = new Uint8Array(clean.length / 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = parseInt(clean.substr(i * 2, 2), 16);
    }
    return out;
  }

  function bytesToHex(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      var v = bytes[i].toString(16);
      out += v.length === 1 ? '0' + v : v;
    }
    return out;
  }

  function latin1ToBytes(text) {
    var out = new Uint8Array(text.length);
    for (var i = 0; i < text.length; i++) out[i] = text.charCodeAt(i) & 0xff;
    return out;
  }

  function bytesToLatin1(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  /** 把任意输入统一成 Uint8Array：字符串按编码解码，数组/ArrayBuffer 直接搬运。 */
  function toBytes(input, encoding) {
    if (input == null) return new Uint8Array(0);
    if (typeof input === 'string') {
      var enc = String(encoding || 'utf8').toLowerCase();
      if (enc === 'base64') return base64ToBytes(input);
      if (enc === 'hex') return hexToBytes(input);
      if (enc === 'binary' || enc === 'latin1' || enc === 'ascii') return latin1ToBytes(input);
      return strToUtf8(input);
    }
    if (isBytes(input)) {
      return input instanceof Uint8Array ? input : new Uint8Array(input);
    }
    if (input instanceof ArrayBuffer) return new Uint8Array(input);
    if (Array.isArray(input)) return new Uint8Array(input);
    return strToUtf8(String(input));
  }

  /**
   * 返回带 Buffer 味道的字节序列：洛雪脚本里常见
   * `lx.utils.buffer.from(x).toString('base64')`，原生 Uint8Array 没有
   * 带编码参数的 toString，这里补一个不可枚举的同名方法。
   */
  function makeBuf(bytes) {
    var u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    try {
      Object.defineProperty(u8, 'toString', {
        value: function (format) {
          return bufToString(u8, format);
        },
        enumerable: false,
        configurable: true,
        writable: true,
      });
    } catch (e) { /* 冻结对象时忽略 */ }
    return u8;
  }

  function bufToString(bytes, format) {
    var u8 = toBytes(bytes);
    var fmt = String(format || 'utf8').toLowerCase();
    if (fmt === 'base64') return bytesToBase64(u8);
    if (fmt === 'hex') return bytesToHex(u8);
    if (fmt === 'binary' || fmt === 'latin1') return bytesToLatin1(u8);
    if (fmt === 'utf8' || fmt === 'utf-8') return utf8ToStr(u8);
    return utf8ToStr(u8);
  }

  /* ============================================================
   * 二、MD5
   * ============================================================ */

  var md5Bytes = (function () {
    var SHIFT = [
      7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
      5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
      4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
      6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    var K = new Uint32Array(64);
    for (var i = 0; i < 64; i++) {
      K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296) >>> 0;
    }

    return function md5(input) {
      var bytes = toBytes(input);
      var total = (((bytes.length + 8) >>> 6) << 6) + 64;
      var padded = new Uint8Array(total);
      padded.set(bytes);
      padded[bytes.length] = 0x80;
      var dv = new DataView(padded.buffer);
      var bitLen = bytes.length * 8;
      dv.setUint32(total - 8, bitLen >>> 0, true);
      dv.setUint32(total - 4, Math.floor(bitLen / 4294967296) >>> 0, true);

      var a0 = 0x67452301;
      var b0 = 0xefcdab89;
      var c0 = 0x98badcfe;
      var d0 = 0x10325476;
      var M = new Uint32Array(16);

      for (var off = 0; off < total; off += 64) {
        for (var j = 0; j < 16; j++) M[j] = dv.getUint32(off + j * 4, true);
        var A = a0;
        var B = b0;
        var C = c0;
        var D = d0;
        for (var k = 0; k < 64; k++) {
          var F;
          var g;
          if (k < 16) {
            F = (B & C) | (~B & D);
            g = k;
          } else if (k < 32) {
            F = (D & B) | (~D & C);
            g = (5 * k + 1) % 16;
          } else if (k < 48) {
            F = B ^ C ^ D;
            g = (3 * k + 5) % 16;
          } else {
            F = C ^ (B | ~D);
            g = (7 * k) % 16;
          }
          F = (F + A + K[k] + M[g]) | 0;
          A = D;
          D = C;
          C = B;
          var s = SHIFT[k];
          B = (B + ((F << s) | (F >>> (32 - s)))) | 0;
        }
        a0 = (a0 + A) | 0;
        b0 = (b0 + B) | 0;
        c0 = (c0 + C) | 0;
        d0 = (d0 + D) | 0;
      }

      var out = new Uint8Array(16);
      var odv = new DataView(out.buffer);
      odv.setUint32(0, a0 >>> 0, true);
      odv.setUint32(4, b0 >>> 0, true);
      odv.setUint32(8, c0 >>> 0, true);
      odv.setUint32(12, d0 >>> 0, true);
      return out;
    };
  })();

  /* ============================================================
   * 三、AES（128/192/256 · ECB/CBC · PKCS7）
   * ============================================================ */

  var AES = (function () {
    var SBOX = new Uint8Array(256);
    var ISBOX = new Uint8Array(256);
    var RCON = [0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36, 0x6c, 0xd8, 0xab, 0x4d];

    function xtime(a) {
      a <<= 1;
      if (a & 0x100) a ^= 0x11b;
      return a & 0xff;
    }
    function gmul(a, b) {
      var p = 0;
      for (var i = 0; i < 8; i++) {
        if (b & 1) p ^= a;
        var hi = a & 0x80;
        a = (a << 1) & 0xff;
        if (hi) a ^= 0x1b;
        b >>= 1;
      }
      return p & 0xff;
    }
    function gpow(a, n) {
      var r = 1;
      var base = a;
      while (n > 0) {
        if (n & 1) r = gmul(r, base);
        base = gmul(base, base);
        n >>= 1;
      }
      return r;
    }
    function rotl8(x, s) {
      return ((x << s) | (x >>> (8 - s))) & 0xff;
    }

    (function initTables() {
      for (var i = 0; i < 256; i++) {
        var inv = i === 0 ? 0 : gpow(i, 254);
        var s = (inv ^ rotl8(inv, 1) ^ rotl8(inv, 2) ^ rotl8(inv, 3) ^ rotl8(inv, 4) ^ 0x63) & 0xff;
        SBOX[i] = s;
        ISBOX[s] = i;
      }
    })();

    function expandKey(key) {
      var Nk = key.length / 4;
      var Nr = Nk + 6;
      var w = new Uint8Array(16 * (Nr + 1));
      w.set(key);
      var temp = new Uint8Array(4);
      for (var i = Nk; i < 4 * (Nr + 1); i++) {
        temp[0] = w[(i - 1) * 4];
        temp[1] = w[(i - 1) * 4 + 1];
        temp[2] = w[(i - 1) * 4 + 2];
        temp[3] = w[(i - 1) * 4 + 3];
        if (i % Nk === 0) {
          var t0 = temp[0];
          temp[0] = SBOX[temp[1]];
          temp[1] = SBOX[temp[2]];
          temp[2] = SBOX[temp[3]];
          temp[3] = SBOX[t0];
          temp[0] ^= RCON[i / Nk];
        } else if (Nk > 6 && i % Nk === 4) {
          for (var j = 0; j < 4; j++) temp[j] = SBOX[temp[j]];
        }
        for (var c = 0; c < 4; c++) {
          w[i * 4 + c] = w[(i - Nk) * 4 + c] ^ temp[c];
        }
      }
      return { w: w, nr: Nr };
    }

    function addRoundKey(s, w, round) {
      for (var i = 0; i < 16; i++) s[i] ^= w[round * 16 + i];
    }

    function subBytes(s, box) {
      for (var i = 0; i < 16; i++) s[i] = box[s[i]];
    }

    // state 为列主序：s[r + 4c]
    function shiftRows(s) {
      var t = new Uint8Array(16);
      for (var r = 0; r < 4; r++) {
        for (var c = 0; c < 4; c++) {
          t[r + 4 * c] = s[r + 4 * ((c + r) % 4)];
        }
      }
      s.set(t);
    }

    function invShiftRows(s) {
      var t = new Uint8Array(16);
      for (var r = 0; r < 4; r++) {
        for (var c = 0; c < 4; c++) {
          t[r + 4 * ((c + r) % 4)] = s[r + 4 * c];
        }
      }
      s.set(t);
    }

    function mixColumns(s) {
      for (var c = 0; c < 4; c++) {
        var i = c * 4;
        var a0 = s[i];
        var a1 = s[i + 1];
        var a2 = s[i + 2];
        var a3 = s[i + 3];
        s[i] = xtime(a0) ^ (xtime(a1) ^ a1) ^ a2 ^ a3;
        s[i + 1] = a0 ^ xtime(a1) ^ (xtime(a2) ^ a2) ^ a3;
        s[i + 2] = a0 ^ a1 ^ xtime(a2) ^ (xtime(a3) ^ a3);
        s[i + 3] = (xtime(a0) ^ a0) ^ a1 ^ a2 ^ xtime(a3);
      }
    }

    function invMixColumns(s) {
      for (var c = 0; c < 4; c++) {
        var i = c * 4;
        var a0 = s[i];
        var a1 = s[i + 1];
        var a2 = s[i + 2];
        var a3 = s[i + 3];
        s[i] = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9);
        s[i + 1] = gmul(a0, 9) ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13);
        s[i + 2] = gmul(a0, 13) ^ gmul(a1, 9) ^ gmul(a2, 14) ^ gmul(a3, 11);
        s[i + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9) ^ gmul(a3, 14);
      }
    }

    function encryptBlock(block, key) {
      var s = new Uint8Array(block);
      addRoundKey(s, key.w, 0);
      for (var round = 1; round < key.nr; round++) {
        subBytes(s, SBOX);
        shiftRows(s);
        mixColumns(s);
        addRoundKey(s, key.w, round);
      }
      subBytes(s, SBOX);
      shiftRows(s);
      addRoundKey(s, key.w, key.nr);
      return s;
    }

    function decryptBlock(block, key) {
      var s = new Uint8Array(block);
      addRoundKey(s, key.w, key.nr);
      for (var round = key.nr - 1; round > 0; round--) {
        invShiftRows(s);
        subBytes(s, ISBOX);
        addRoundKey(s, key.w, round);
        invMixColumns(s);
      }
      invShiftRows(s);
      subBytes(s, ISBOX);
      addRoundKey(s, key.w, 0);
      return s;
    }

    return { expandKey: expandKey, encryptBlock: encryptBlock, decryptBlock: decryptBlock };
  })();

  function parseAesMode(mode) {
    var text = String(mode || '').toLowerCase().replace(/\s+/g, '');
    var match = /^aes-?(128|192|256)?-?(cbc|ecb)$/.exec(text);
    if (!match) return null;
    return { bits: Number(match[1] || 128), chain: match[2] };
  }

  function aesEncrypt(data, mode, key, iv) {
    var parsed = parseAesMode(mode);
    if (!parsed) throw new Error('不支持的 AES 模式：' + mode);
    var keyBytes = toBytes(key);
    if (keyBytes.length * 8 !== parsed.bits) {
      throw new Error('AES 密钥长度不符（期望 ' + parsed.bits + 'bit，实际 ' + keyBytes.length * 8 + 'bit）');
    }
    var expanded = AES.expandKey(keyBytes);
    var input = toBytes(data);
    var padded;
    if (parsed.chain === 'ecb') {
      // 官方 preload：ECB 走 native NoPadding（AES_MODE.ECB_128_NoPadding），
      // 明文按整块参与运算，尾部不足一块的数据被丢弃；这里对齐截断语义。
      padded = input.subarray(0, input.length - (input.length % 16));
    } else {
      var padLen = 16 - (input.length % 16);
      padded = new Uint8Array(input.length + padLen);
      padded.set(input);
      for (var p = input.length; p < padded.length; p++) padded[p] = padLen;
    }

    var out = new Uint8Array(padded.length);
    var prev = parsed.chain === 'cbc' ? toBytes(iv) : null;
    if (parsed.chain === 'cbc' && (!prev || prev.length !== 16)) {
      throw new Error('AES-CBC 需要 16 字节 IV');
    }
    for (var off = 0; off < padded.length; off += 16) {
      var block = padded.subarray(off, off + 16);
      if (prev) {
        var mixed = new Uint8Array(16);
        for (var i = 0; i < 16; i++) mixed[i] = block[i] ^ prev[i];
        out.set(AES.encryptBlock(mixed, expanded), off);
      } else {
        out.set(AES.encryptBlock(block, expanded), off);
      }
      prev = out.subarray(off, off + 16);
    }
    return makeBuf(out);
  }

  function aesDecrypt(data, mode, key, iv) {
    var parsed = parseAesMode(mode);
    if (!parsed) throw new Error('不支持的 AES 模式：' + mode);
    var keyBytes = toBytes(key);
    if (keyBytes.length * 8 !== parsed.bits) {
      throw new Error('AES 密钥长度不符（期望 ' + parsed.bits + 'bit，实际 ' + keyBytes.length * 8 + 'bit）');
    }
    var expanded = AES.expandKey(keyBytes);
    var input = toBytes(data);
    if (input.length === 0 || input.length % 16 !== 0) {
      throw new Error('AES 密文长度必须是 16 的整数倍');
    }
    var out = new Uint8Array(input.length);
    var prev = parsed.chain === 'cbc' ? toBytes(iv) : null;
    if (parsed.chain === 'cbc' && (!prev || prev.length !== 16)) {
      throw new Error('AES-CBC 需要 16 字节 IV');
    }
    for (var off = 0; off < input.length; off += 16) {
      var block = input.subarray(off, off + 16);
      var plain = AES.decryptBlock(block, expanded);
      if (prev) {
        for (var i = 0; i < 16; i++) plain[i] ^= prev[i];
      }
      out.set(plain, off);
      prev = block;
    }
    if (parsed.chain !== 'cbc') return makeBuf(out); // ECB NoPadding：不去填充
    var padLen = out[out.length - 1];
    if (padLen > 0 && padLen <= 16) {
      var valid = true;
      for (var k = out.length - padLen; k < out.length; k++) {
        if (out[k] !== padLen) { valid = false; break; }
      }
      if (valid) return makeBuf(out.subarray(0, out.length - padLen));
    }
    return makeBuf(out);
  }

  /* ============================================================
   * 四、RSA（PKCS#1 v1.5，纯 BigInt 实现）
   * ============================================================ */

  function bytesToBigInt(bytes) {
    var value = 0n;
    for (var i = 0; i < bytes.length; i++) {
      value = (value << 8n) | BigInt(bytes[i]);
    }
    return value;
  }

  function bigIntToBytes(value, length) {
    var out = new Uint8Array(length);
    var v = value;
    for (var i = length - 1; i >= 0 && v > 0n; i--) {
      out[i] = Number(v & 0xffn);
      v >>= 8n;
    }
    return out;
  }

  function bitLengthOf(value) {
    var len = 0;
    var v = value;
    while (v > 0n) {
      v >>= 1n;
      len++;
    }
    return len;
  }

  function modPow(base, exp, mod) {
    var result = 1n;
    var b = base % mod;
    var e = exp;
    while (e > 0n) {
      if (e & 1n) result = (result * b) % mod;
      b = (b * b) % mod;
      e >>= 1n;
    }
    return result;
  }

  function derRead(bytes, pos) {
    var tag = bytes[pos++];
    var len = bytes[pos++];
    if (len & 0x80) {
      var count = len & 0x7f;
      len = 0;
      for (var i = 0; i < count; i++) len = (len << 8) | bytes[pos++];
    }
    return { tag: tag, len: len, start: pos, end: pos + len, next: pos + len };
  }

  function parseRsaPublicKey(key) {
    var text = String(key || '');
    if (text.indexOf('-----') === -1) {
      // 允许直接传裸 base64（部分脚本自己拆了 PEM 头）
      return parseRsaDer(base64ToBytes(text));
    }
    var body = text.replace(/-----BEGIN[^-]*-----/g, '').replace(/-----END[^-]*-----/g, '');
    return parseRsaDer(base64ToBytes(body));
  }

  function parseRsaDer(der) {
    var seq = derRead(der, 0);
    if (seq.tag !== 0x30) throw new Error('RSA 公钥格式无效');
    var first = derRead(der, seq.start);
    var modulusNode;
    var expNode;
    if (first.tag === 0x30) {
      // SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier, BIT STRING }
      var bits = derRead(der, first.next);
      var inner = derRead(der, bits.start + 1);
      modulusNode = derRead(der, inner.start);
      expNode = derRead(der, modulusNode.next);
    } else {
      // PKCS#1: SEQUENCE { INTEGER n, INTEGER e }
      modulusNode = first;
      expNode = derRead(der, first.next);
    }
    return {
      n: bytesToBigInt(der.subarray(modulusNode.start, modulusNode.end)),
      e: bytesToBigInt(der.subarray(expNode.start, expNode.end)),
    };
  }

  function rsaEncrypt(data, key) {
    var pub = parseRsaPublicKey(key);
    var size = Math.ceil(bitLengthOf(pub.n) / 8);
    var input = toBytes(data);
    if (input.length > size - 11) {
      throw new Error('RSA 明文过长（最大 ' + (size - 11) + ' 字节）');
    }
    var block = new Uint8Array(size);
    block[0] = 0x00;
    block[1] = 0x02;
    var psLen = size - 3 - input.length;
    var padding = randomBytes(psLen);
    for (var i = 0; i < psLen; i++) {
      var v = padding[i];
      block[2 + i] = v === 0 ? 1 : v;
    }
    block[2 + psLen] = 0x00;
    block.set(input, 3 + psLen);
    var cipher = modPow(bytesToBigInt(block), pub.e, pub.n);
    return makeBuf(bigIntToBytes(cipher, size));
  }

  function randomBytes(size) {
    var count = Math.max(0, Number(size) || 0);
    var out = new Uint8Array(count);
    var cryptoObj = G.crypto && G.crypto.getRandomValues ? G.crypto : null;
    if (cryptoObj) {
      cryptoObj.getRandomValues(out);
      return makeBuf(out);
    }
    for (var i = 0; i < count; i++) out[i] = Math.floor(Math.random() * 256);
    return makeBuf(out);
  }

  /* ============================================================
   * 五、HTTP 请求（lx.request 契约）
   * ============================================================ */

  function headersToObject(rawHeaders) {
    var out = {};
    if (!rawHeaders) return out;
    try {
      if (typeof rawHeaders.forEach === 'function') {
        rawHeaders.forEach(function (value, name) {
          var key = String(name || '').toLowerCase();
          if (!key) return;
          if (out[key] == null) out[key] = value;
          else if (Array.isArray(out[key])) out[key].push(value);
          else out[key] = [out[key], value];
        });
      } else if (typeof rawHeaders === 'object') {
        for (var key2 in rawHeaders) {
          if (Object.prototype.hasOwnProperty.call(rawHeaders, key2)) {
            out[String(key2).toLowerCase()] = rawHeaders[key2];
          }
        }
      }
    } catch (e) { /* 忽略 */ }
    try {
      Object.defineProperty(out, 'get', {
        value: function (name) {
          var v = out[String(name || '').toLowerCase()];
          return v == null ? null : (Array.isArray(v) ? v[v.length - 1] : v);
        },
        enumerable: false,
      });
      Object.defineProperty(out, 'has', {
        value: function (name) {
          return out[String(name || '').toLowerCase()] != null;
        },
        enumerable: false,
      });
      Object.defineProperty(out, 'keys', {
        value: function () { return Object.keys(out); },
        enumerable: false,
      });
    } catch (e) { /* 忽略 */ }
    return out;
  }

  function toUrlEncoded(obj) {
    var parts = [];
    for (var key in obj) {
      if (!Object.prototype.hasOwnProperty.call(obj, key)) continue;
      var value = obj[key];
      var list = Array.isArray(value) ? value : [value];
      for (var i = 0; i < list.length; i++) {
        parts.push(encodeURIComponent(key) + '=' + encodeURIComponent(list[i] == null ? '' : String(list[i])));
      }
    }
    return parts.join('&');
  }

  function buildMultipart(obj) {
    var boundary = '----XYFormBoundary' + Math.random().toString(16).slice(2);
    var chunks = [];
    for (var key in obj) {
      if (!Object.prototype.hasOwnProperty.call(obj, key)) continue;
      var value = obj[key];
      var values = Array.isArray(value) ? value : [value];
      for (var i = 0; i < values.length; i++) {
        var item = values[i];
        chunks.push('--' + boundary + '\r\n');
        if (item && typeof item === 'object' && item.file) {
          chunks.push(
            'Content-Disposition: form-data; name="' + key + '"; filename="' +
            (item.filename || 'blob') + '"\r\n'
          );
          chunks.push('Content-Type: ' + (item.contentType || 'application/octet-stream') + '\r\n\r\n');
          chunks.push(item.file);
          chunks.push('\r\n');
        } else {
          chunks.push('Content-Disposition: form-data; name="' + key + '"\r\n\r\n');
          chunks.push(item == null ? '' : String(item));
          chunks.push('\r\n');
        }
      }
    }
    chunks.push('--' + boundary + '--\r\n');
    var text = '';
    var binaryParts = [];
    for (var j = 0; j < chunks.length; j++) {
      var chunk = chunks[j];
      if (chunk instanceof Uint8Array) {
        text += '\u0000BIN' + binaryParts.length + '\u0000';
        binaryParts.push(chunk);
      } else {
        text += chunk;
      }
    }
    // 用占位符拼接后替换为二进制，避免依赖 Blob。
    if (binaryParts.length === 0) {
      return { body: text, contentType: 'multipart/form-data; boundary=' + boundary };
    }
    var segments = text.split(/(\u0000BIN\d+\u0000)/);
    var totalLen = 0;
    var encoded = [];
    for (var s = 0; s < segments.length; s++) {
      var seg = segments[s];
      if (!seg) continue;
      var m = /^\u0000BIN(\d+)\u0000$/.exec(seg);
      if (m) {
        var bytes = binaryParts[Number(m[1])];
        encoded.push(bytes);
        totalLen += bytes.length;
      } else {
        var strBytes = strToUtf8(seg);
        encoded.push(strBytes);
        totalLen += strBytes.length;
      }
    }
    var buffer = new Uint8Array(totalLen);
    var cursor = 0;
    for (var e = 0; e < encoded.length; e++) {
      buffer.set(encoded[e], cursor);
      cursor += encoded[e].length;
    }
    return { body: buffer, contentType: 'multipart/form-data; boundary=' + boundary };
  }

  function parseResponseBody(text, contentType) {
    var trimmed = String(text == null ? '' : text).trim();
    var looksJson = /json/i.test(contentType || '') ||
      (trimmed.length > 1 &&
        ((trimmed[0] === '{' && trimmed[trimmed.length - 1] === '}') ||
          (trimmed[0] === '[' && trimmed[trimmed.length - 1] === ']')));
    if (!looksJson) return text;
    try {
      return JSON.parse(trimmed);
    } catch (e) {
      return text;
    }
  }

  function lxRequest(state, url, options, callback) {
    if (typeof options === 'function') {
      callback = options;
      options = {};
    }
    var opts = options || {};
    var settled = false;
    var timer = null;
    var controller = null;
    var aborted = false;

    function callbackOnce(err, response, body) {
      if (settled) return;
      settled = true;
      if (timer != null) {
        try { clearTimeout(timer); } catch (e) { /* 忽略 */ }
        timer = null;
      }
      if (typeof callback === 'function') {
        try {
          callback(err, response, body);
        } catch (e2) {
          recordLog(state, 'error', '[lx.request callback] ' + errorText(e2));
        }
      }
    }

    var method = String(opts.method || 'get').toUpperCase();
    var headers = {};
    var rawHeaders = opts.headers || {};
    for (var key in rawHeaders) {
      if (Object.prototype.hasOwnProperty.call(rawHeaders, key)) headers[key] = rawHeaders[key];
    }
    var hasHeader = function (name) {
      for (var k in headers) {
        if (Object.prototype.hasOwnProperty.call(headers, k) && k.toLowerCase() === name) return true;
      }
      return false;
    };

    var body = opts.body;
    if (opts.form && typeof opts.form === 'object') {
      body = toUrlEncoded(opts.form);
      if (!hasHeader('content-type')) headers['Content-Type'] = 'application/x-www-form-urlencoded';
    } else if (opts.formData && typeof opts.formData === 'object') {
      var multi = buildMultipart(opts.formData);
      body = multi.body;
      headers['Content-Type'] = multi.contentType;
    } else if (body != null && typeof body !== 'string' && !isBytes(body)) {
      body = JSON.stringify(body);
      if (!hasHeader('content-type')) headers['Content-Type'] = 'application/json';
    }

    var timeout = Number(opts.timeout);
    if (!isFinite(timeout) || timeout <= 0) timeout = DEFAULT_TIMEOUT;
    timeout = Math.min(timeout, 60000);

    var fetchOptions = {
      method: method,
      headers: headers,
      redirect: 'follow',
    };
    if (method !== 'GET' && method !== 'HEAD' && body != null) fetchOptions.body = body;

    if (typeof AbortController === 'function') {
      try {
        controller = new AbortController();
        fetchOptions.signal = controller.signal;
      } catch (e) { /* 忽略 */ }
    }

    if (typeof G.fetch !== 'function') {
      callbackOnce(new Error('运行时缺少 fetch 实现'));
      return function () {};
    }

    timer = setTimeout(function () {
      timer = null;
      if (settled) return;
      var err = new Error('timeout of ' + timeout + 'ms exceeded');
      err.code = 'ETIMEDOUT';
      try { if (controller) controller.abort(); } catch (e) { /* 忽略 */ }
      if (typeof callback === 'function') callbackOnce(err, null, null);
    }, timeout);

    Promise.resolve()
      .then(function () { return G.fetch(url, fetchOptions); })
      .then(function (response) {
        if (settled) return null;
        var responseHeaders = headersToObject(response.headers);
        var contentType = responseHeaders['content-type'] || '';
        if (opts.binary === true) {
          return Promise.resolve(response.arrayBuffer()).then(function (buffer) {
            var bytes = makeBuf(new Uint8Array(buffer));
            var payload = {
              statusCode: response.status,
              status: response.status,
              statusMessage: response.statusText,
              headers: responseHeaders,
              body: bytes,
              raw: bytes,
              bytes: bytes.length,
            };
            callbackOnce(null, payload, bytes);
            return null;
          });
        }
        return Promise.resolve(response.text()).then(function (text) {
          var parsed = parseResponseBody(text, contentType);
          var payload = {
            statusCode: response.status,
            status: response.status,
            statusMessage: response.statusText,
            headers: responseHeaders,
            body: parsed,
            raw: text,
            bytes: text ? text.length : 0,
          };
          callbackOnce(null, payload, parsed);
          return null;
        });
      })
      .catch(function (error) {
        if (aborted) return;
        if (settled) return;
        var err = error instanceof Error ? error : new Error(errorText(error));
        if (!err.code && /abort/i.test(String(err.message || ''))) err.code = 'ECONNABORTED';
        callbackOnce(err, null, null);
      });

    return function abort() {
      aborted = true;
      try { if (controller) controller.abort(); } catch (e) { /* 忽略 */ }
      var err = new Error('request aborted');
      err.code = 'ECONNABORTED';
      callbackOnce(err, null, null);
    };
  }

  /* ============================================================
   * 六、日志 / 提示
   * ============================================================ */

  function errorText(error) {
    if (!error) return 'unknown error';
    if (typeof error === 'string') return error;
    return String(error.message || error);
  }

  function recordLog(state, level, message) {
    var line = '[' + level + '] ' + message;
    state.logs.push(line);
    if (state.logs.length > 200) state.logs.shift();
    if (state.enableLog && typeof console !== 'undefined' && console) {
      var fn = level === 'error' ? console.error : level === 'warn' ? console.warn : console.log;
      if (typeof fn === 'function') {
        try { fn.call(console, '[' + state.id + '] ' + message); } catch (e) { /* 忽略 */ }
      }
    }
  }

  /* ============================================================
   * 七、lx 实例
   * ============================================================ */

  function createState(id, meta) {
    var info = meta || {};
    var state = {
      id: String(id),
      meta: info,
      requestHandler: null,
      updateAlertHandler: null,
      inited: null,
      alerts: [],
      logs: [],
      enableLog: false,
      api: null,
    };
    state.api = buildApi(state);
    return state;
  }

  function buildApi(state) {
    var scriptInfo = {
      name: state.meta.name || state.id,
      description: state.meta.description || '',
      version: state.meta.version || '',
      author: state.meta.author || '',
      homepage: state.meta.homepage || '',
      rawScript: state.meta.rawScript || '',
    };

    var api = {
      EVENT_NAMES: EVENT_NAMES,
      env: 'mobile',
      version: LX_VERSION,
      apiVersion: 2,
      currentScriptInfo: scriptInfo,
      request: function (url, options, callback) {
        return lxRequest(state, url, options, callback);
      },
      on: function (event, handler) {
        if (event === EVENT_NAMES.request) {
          state.requestHandler = handler;
        } else if (event === EVENT_NAMES.updateAlert) {
          state.updateAlertHandler = handler;
        }
        return function () {
          if (event === EVENT_NAMES.request && state.requestHandler === handler) {
            state.requestHandler = null;
          }
        };
      },
      send: function (event, data) {
        if (event === EVENT_NAMES.inited) {
          applyInited(state, data);
        } else if (event === EVENT_NAMES.updateAlert) {
          var alertInfo = data || {};
          state.alerts.push({
            log: alertInfo.log == null ? '' : String(alertInfo.log),
            updateUrl: alertInfo.updateUrl == null ? '' : String(alertInfo.updateUrl),
            time: Date.now(),
          });
          if (state.alerts.length > 20) state.alerts.shift();
          recordLog(state, 'warn', 'updateAlert: ' + (alertInfo.log || '脚本有可用更新'));
        }
      },
      utils: {
        crypto: {
          // 官方 preload 语义：md5(str) = md5(encodeURIComponent(str))，且仅接受
          // 字符串（user-api-preload.js：nativeFuncs.utils_str2md5(encodeURIComponent(str))）。
          // ikun v3 用它签名 init 载荷：'ikun-lx-v1|<n>' 在官方端实际参与计算的
          // 是 'ikun-lx-v1%7C<n>'；直接对原串计算会得到不同签名，服务器校验
          // 失败后把会话降级为下发"购买卡密"占位音频。
          md5: function (input) {
            if (typeof input !== 'string') throw new Error('param required a string');
            return bytesToHex(md5Bytes(encodeURIComponent(input)));
          },
          randomBytes: randomBytes,
          aesEncrypt: aesEncrypt,
          aesDecrypt: aesDecrypt,
          rsaEncrypt: rsaEncrypt,
        },
        buffer: {
          from: function (input, encoding) {
            return makeBuf(toBytes(input, encoding));
          },
          bufToString: function (buffer, format) {
            return bufToString(buffer, format);
          },
        },
        versionCompare: function (left, right) {
          var a = String(left == null ? '' : left).split('.').map(function (v) { return Number(v) || 0; });
          var b = String(right == null ? '' : right).split('.').map(function (v) { return Number(v) || 0; });
          var len = Math.max(a.length, b.length);
          for (var i = 0; i < len; i++) {
            var x = a[i] || 0;
            var y = b[i] || 0;
            if (x !== y) return x > y ? 1 : -1;
          }
          return 0;
        },
      },
      log: {
        r_info: function () { recordLog(state, 'info', joinArgs(arguments)); },
        r_warn: function () { recordLog(state, 'warn', joinArgs(arguments)); },
        r_error: function () { recordLog(state, 'error', joinArgs(arguments)); },
        info: function () { recordLog(state, 'info', joinArgs(arguments)); },
        warn: function () { recordLog(state, 'warn', joinArgs(arguments)); },
        error: function () { recordLog(state, 'error', joinArgs(arguments)); },
        log: function () { recordLog(state, 'info', joinArgs(arguments)); },
      },
    };

    api.utils.crypto.aesEncrypt = function (buffer, mode, key, iv) {
      return aesEncrypt(buffer, mode, key, iv);
    };
    // 少数脚本会读 lx.setEnv / lx.isEnableLog，提供可写占位避免 undefined 报错。
    Object.defineProperty(api, 'isEnableLog', {
      get: function () { return state.enableLog; },
      set: function (value) { state.enableLog = !!value; },
      enumerable: true,
      configurable: true,
    });
    return api;
  }

  function joinArgs(args) {
    var parts = [];
    for (var i = 0; i < args.length; i++) {
      var v = args[i];
      parts.push(typeof v === 'string' ? v : (function () {
        try { return JSON.stringify(v); } catch (e) { return String(v); }
      })());
    }
    return parts.join(' ');
  }

  /** 解析 lx.send('inited', { sources })：对齐官方 preload 的 handleInit 交集判定。 */
  function applyInited(state, data) {
    var payload = data && typeof data === 'object' ? data : {};
    var rawSources = payload.sources && typeof payload.sources === 'object' ? payload.sources : {};
    var normalized = {};
    for (var s = 0; s < LX_OFFICIAL_SOURCES.length; s++) {
      var sourceId = LX_OFFICIAL_SOURCES[s];
      if (!Object.prototype.hasOwnProperty.call(rawSources, sourceId)) continue;
      var src = rawSources[sourceId];
      if (!src || typeof src !== 'object') continue;
      // 官方裁决：type 必须是 'music'，否则该源直接不成立。
      if (src.type !== 'music') continue;
      var allowedActions = LX_SUPPORT_ACTIONS[sourceId] || ['musicUrl'];
      var actions = Array.isArray(src.actions) ? src.actions : [];
      var keptActions = [];
      for (var i = 0; i < actions.length; i++) {
        var action = String(actions[i]);
        if (allowedActions.indexOf(action) !== -1 && keptActions.indexOf(action) === -1) {
          keptActions.push(action);
        }
      }
      var allowedQualitys = LX_SUPPORT_QUALITYS[sourceId] || [];
      var qualitys = [];
      if (Array.isArray(src.qualitys)) {
        for (var q = 0; q < src.qualitys.length; q++) {
          var quality = String(src.qualitys[q] == null ? '' : src.qualitys[q]).trim();
          if (!quality) continue;
          if (allowedQualitys.indexOf(quality) === -1) continue;
          if (qualitys.indexOf(quality) === -1) qualitys.push(quality);
        }
      }
      normalized[sourceId] = {
        name: src.name ? String(src.name) : sourceId,
        type: 'music',
        actions: keptActions,
        qualitys: qualitys,
      };
    }
    state.inited = {
      status: payload.status !== false,
      sources: normalized,
      message: payload.message == null ? '' : String(payload.message),
      time: Date.now(),
    };
    recordLog(
      state,
      'info',
      'inited: ' + Object.keys(normalized).join(',') +
        '（' + Object.keys(normalized).length + ' 个音源）'
    );
  }

  /* ============================================================
   * 八、结果契约校验（对齐官方 preload 的 handleRequest）
   * ============================================================ */

  /* 与 baka-core `looks_playable` 同口径的假地址拒绝：
   * 空串、占位文本、非 http(s)、无主机、含空白或控制字符、超长一律视为不可播放。 */
  var FAKE_URL_VALUES = ['null', 'undefined', 'nan', 'false', '0', 'none', 'nil', '-'];
  function looksPlayableUrl(value) {
    if (typeof value !== 'string') return false;
    // 首尾空白由调用方 trim 后使用（部分插件返回带换行的直链），
    // 但内嵌空白/控制字符仍视为不可播放。
    var trimmed = value.trim();
    if (!trimmed) return false;
    if (trimmed.length > 2048) return false;
    if (FAKE_URL_VALUES.indexOf(trimmed.toLowerCase()) !== -1) return false;
    if (/[\s\u0000-\u001f\u007f]/.test(trimmed)) return false;
    var match = /^https?:\/\/([^/?#]+)/i.exec(trimmed);
    if (!match) return false;
    var host = match[1];
    // 去掉 userinfo 与端口后主机必须非空且不是纯占位符。
    var at = host.lastIndexOf('@');
    if (at !== -1) host = host.slice(at + 1);
    var colon = host.lastIndexOf(':');
    if (colon !== -1) host = host.slice(0, colon);
    if (!host) return false;
    if (host === '.' || host === '..') return false;
    return true;
  }

  function assertUrl(value, action) {
    if (!looksPlayableUrl(value)) {
      var preview = typeof value === 'string' ? value.slice(0, 64) : String(value);
      throw new Error('插件返回的 ' + action + ' 无效：期望 http(s) 可播放地址，实际 ' + preview);
    }
    return value.trim();
  }

  function assertLyric(value) {
    if (!value || typeof value !== 'object') {
      throw new Error('插件返回的歌词格式无效');
    }
    var hasField = false;
    for (var field in LYRIC_LIMITS) {
      if (!Object.prototype.hasOwnProperty.call(LYRIC_LIMITS, field)) continue;
      var content = value[field];
      if (content == null) continue;
      if (typeof content !== 'string') throw new Error('歌词 ' + field + ' 字段类型无效');
      if (content.length > LYRIC_LIMITS[field]) {
        throw new Error('歌词 ' + field + ' 超过 ' + LYRIC_LIMITS[field] + ' 字符上限');
      }
      hasField = true;
    }
    if (!hasField) throw new Error('插件返回的歌词为空');
    return value;
  }

  function validateResult(action, result) {
    if (action === 'musicUrl' || action === 'pic') return assertUrl(result, action);
    if (action === 'lyric') return assertLyric(result);
    if (result == null) throw new Error('插件未返回结果（' + action + '）');
    return result;
  }

  /* ============================================================
   * 九、宿主桥（Dart 侧调用入口）
   * ============================================================ */

  function withPluginLx(state, runner) {
    var previous = G.lx;
    G.lx = state.api;
    try {
      var result = runner();
      if (result && typeof result.then === 'function') {
        return result.then(
          function (value) {
            G.lx = previous || state.api;
            return value;
          },
          function (error) {
            G.lx = previous || state.api;
            throw error;
          }
        );
      }
      G.lx = previous || state.api;
      return result;
    } catch (error) {
      G.lx = previous || state.api;
      throw error;
    }
  }

  G.__xyLoadLxPlugin = function (id, source, meta) {
    var key = String(id);
    if (states.has(key)) return JSON.stringify({ ok: true, reused: true });
    var metaInfo = meta;
    if (typeof metaInfo === 'string' && metaInfo) {
      try { metaInfo = JSON.parse(metaInfo); } catch (e) { metaInfo = null; }
    }
    if (!metaInfo || typeof metaInfo !== 'object') metaInfo = {};
    var state = createState(key, metaInfo);
    try {
      state.meta.rawScript = state.meta.rawScript || String(source || '');
      var previous = G.lx;
      G.lx = state.api;
      try {
        // new Function 让脚本的顶层 const/let 不污染运行时全局，同时
        // globalThis.lx 已指向本插件的实例，脚本的裸 `lx` 引用可用。
        (new __realFunction(String(source)))();
      } finally {
        G.lx = state.api || previous;
      }
      states.set(key, state);
      var summary = {
        ok: true,
        hasHandler: typeof state.requestHandler === 'function',
        inited: state.inited,
        alerts: state.alerts.slice(0, 5),
        logs: state.logs.slice(-20),
      };
      return JSON.stringify(summary);
    } catch (error) {
      var message = errorText(error);
      var payload = {
        ok: false,
        error: message,
        stack: error && error.stack ? String(error.stack).slice(0, 1200) : '',
        logs: state.logs.slice(-20),
      };
      // 加载失败不占位，允许宿主换契约重试。
      return JSON.stringify(payload);
    }
  };

  G.__xyCallLxPlugin = function (id, request) {
    var state = states.get(String(id));
    if (!state) return Promise.reject(new Error('LX 插件尚未初始化'));
    var handler = state.requestHandler;
    if (typeof handler !== 'function') {
      return Promise.reject(new Error('LX 插件未注册 request 处理器'));
    }
    var action = request && request.action ? String(request.action) : '';
    var startedAt = Date.now();
    return withPluginLx(state, function () {
      return Promise.resolve(handler(request)).then(function (result) {
        var validated = validateResult(action, result);
        recordLog(
          state,
          'info',
          action + ' ok ' + (Date.now() - startedAt) + 'ms' +
            (typeof validated === 'string' ? ' ' + validated.slice(0, 80) : '')
        );
        return validated;
      });
    }).catch(function (error) {
      var message = errorText(error);
      recordLog(state, 'error', action + ' 失败：' + message);
      throw new Error(message);
    });
  };

  /** 插件自报的平台/动作/音质（inited 可能异步到达，宿主可轮询）。 */
  G.__xyLxPluginInfo = function (id) {
    var state = states.get(String(id));
    if (!state) return JSON.stringify({ ok: false, error: 'LX 插件尚未初始化' });
    var sourceIds = state.inited && state.inited.sources
      ? Object.keys(state.inited.sources)
      : [];
    return JSON.stringify({
      ok: true,
      hasHandler: typeof state.requestHandler === 'function',
      inited: state.inited,
      // 声明层平台清单（已按官方 allSources 交集裁剪），宿主判定权以此为准。
      sourceIds: sourceIds,
      alerts: state.alerts.slice(0, 10),
      logs: state.logs.slice(-40),
    });
  };

  /** 等待 inited 声明（异步脚本如 ikun v3 会先请求远端再 send inited）。 */
  G.__xyLxWaitInited = function (id, timeoutMs) {
    var state = states.get(String(id));
    if (!state) return Promise.reject(new Error('LX 插件尚未初始化'));
    if (state.inited) return Promise.resolve(state.inited);
    var limit = Number(timeoutMs) > 0 ? Number(timeoutMs) : 8000;
    return new Promise(function (resolve) {
      var deadline = Date.now() + limit;
      var timer = setInterval(function () {
        if (state.inited || Date.now() > deadline) {
          clearInterval(timer);
          resolve(state.inited || null);
        }
      }, 60);
    });
  };

  G.__xyDisposeLxPlugin = function (id) {
    var key = String(id);
    if (!states.has(key)) return false;
    states.delete(key);
    return true;
  };

  G.__xyLxPluginIds = function () {
    return JSON.stringify(Array.from(states.keys()));
  };

  // 供宿主自检：把内部工具暴露一份只读快照，便于端上排查（不参与插件加载）。
  G.__xyLxCryptoProbe = function () {
    try {
      return JSON.stringify({
        md5: bytesToHex(md5Bytes('abc')),
        base64: bytesToBase64(strToUtf8('abc')),
        aes: bytesToHex(aesEncrypt('0123456789abcdef', 'aes-128-ecb', '0123456789abcdef', null)),
      });
    } catch (error) {
      return JSON.stringify({ error: errorText(error) });
    }
  };
})();
