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

  // 官方洛雪移动端跑在 React Native 里，`global` 就是全局对象，音源脚本
  // 及其内置的请求封装（如墨澜 v2.4 的全部后端）会直接引用它。QuickJS
  // 没有这个全局，缺失会让每个后端的请求抛 "ReferenceError: global is
  // not defined"，聚合源整源报「所有后端均失败」。对齐官方宿主语义。
  if (G.global !== G) {
    try {
      Object.defineProperty(G, 'global', {
        value: G,
        writable: true,
        enumerable: false,
        configurable: true,
      });
    } catch (e) { /* 老引擎忽略 */ }
  }

  /* ============================================================
   * 〇·一、Buffer polyfill（官方 shim.js 同款：global.Buffer）
   * ============================================================ */
/*
 * Buffer polyfill（npm buffer@6 + base64-js@1.5 + ieee754@1.2 纯 JS 实现）
 * ---------------------------------------------------------------
 * 官方 lx-music-mobile 在 shim.js 里注入 global.Buffer = require('buffer').Buffer，
 * 音源脚本（如墨澜 v2.4 的请求封装）据此使用 Buffer 做编码转换。QuickJS
 * 没有该全局，这里按官方同款实现补齐，缺失会让聚合源每个后端请求抛
 * "ReferenceError: Buffer is not defined"。
 */
;(function (G) {
  function loadCjs(fn) {
    var module = { exports: {} };
    fn(module, module.exports);
    return module.exports;
  }
  var __modules = {
    'base64-js': loadCjs(function (module, exports) {
      'use strict'
      
      exports.byteLength = byteLength
      exports.toByteArray = toByteArray
      exports.fromByteArray = fromByteArray
      
      var lookup = []
      var revLookup = []
      var Arr = typeof Uint8Array !== 'undefined' ? Uint8Array : Array
      
      var code = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
      for (var i = 0, len = code.length; i < len; ++i) {
        lookup[i] = code[i]
        revLookup[code.charCodeAt(i)] = i
      }
      
      // Support decoding URL-safe base64 strings, as Node.js does.
      // See: https://en.wikipedia.org/wiki/Base64#URL_applications
      revLookup['-'.charCodeAt(0)] = 62
      revLookup['_'.charCodeAt(0)] = 63
      
      function getLens (b64) {
        var len = b64.length
      
        if (len % 4 > 0) {
          throw new Error('Invalid string. Length must be a multiple of 4')
        }
      
        // Trim off extra bytes after placeholder bytes are found
        // See: https://github.com/beatgammit/base64-js/issues/42
        var validLen = b64.indexOf('=')
        if (validLen === -1) validLen = len
      
        var placeHoldersLen = validLen === len
          ? 0
          : 4 - (validLen % 4)
      
        return [validLen, placeHoldersLen]
      }
      
      // base64 is 4/3 + up to two characters of the original data
      function byteLength (b64) {
        var lens = getLens(b64)
        var validLen = lens[0]
        var placeHoldersLen = lens[1]
        return ((validLen + placeHoldersLen) * 3 / 4) - placeHoldersLen
      }
      
      function _byteLength (b64, validLen, placeHoldersLen) {
        return ((validLen + placeHoldersLen) * 3 / 4) - placeHoldersLen
      }
      
      function toByteArray (b64) {
        var tmp
        var lens = getLens(b64)
        var validLen = lens[0]
        var placeHoldersLen = lens[1]
      
        var arr = new Arr(_byteLength(b64, validLen, placeHoldersLen))
      
        var curByte = 0
      
        // if there are placeholders, only get up to the last complete 4 chars
        var len = placeHoldersLen > 0
          ? validLen - 4
          : validLen
      
        var i
        for (i = 0; i < len; i += 4) {
          tmp =
            (revLookup[b64.charCodeAt(i)] << 18) |
            (revLookup[b64.charCodeAt(i + 1)] << 12) |
            (revLookup[b64.charCodeAt(i + 2)] << 6) |
            revLookup[b64.charCodeAt(i + 3)]
          arr[curByte++] = (tmp >> 16) & 0xFF
          arr[curByte++] = (tmp >> 8) & 0xFF
          arr[curByte++] = tmp & 0xFF
        }
      
        if (placeHoldersLen === 2) {
          tmp =
            (revLookup[b64.charCodeAt(i)] << 2) |
            (revLookup[b64.charCodeAt(i + 1)] >> 4)
          arr[curByte++] = tmp & 0xFF
        }
      
        if (placeHoldersLen === 1) {
          tmp =
            (revLookup[b64.charCodeAt(i)] << 10) |
            (revLookup[b64.charCodeAt(i + 1)] << 4) |
            (revLookup[b64.charCodeAt(i + 2)] >> 2)
          arr[curByte++] = (tmp >> 8) & 0xFF
          arr[curByte++] = tmp & 0xFF
        }
      
        return arr
      }
      
      function tripletToBase64 (num) {
        return lookup[num >> 18 & 0x3F] +
          lookup[num >> 12 & 0x3F] +
          lookup[num >> 6 & 0x3F] +
          lookup[num & 0x3F]
      }
      
      function encodeChunk (uint8, start, end) {
        var tmp
        var output = []
        for (var i = start; i < end; i += 3) {
          tmp =
            ((uint8[i] << 16) & 0xFF0000) +
            ((uint8[i + 1] << 8) & 0xFF00) +
            (uint8[i + 2] & 0xFF)
          output.push(tripletToBase64(tmp))
        }
        return output.join('')
      }
      
      function fromByteArray (uint8) {
        var tmp
        var len = uint8.length
        var extraBytes = len % 3 // if we have 1 byte left, pad 2 bytes
        var parts = []
        var maxChunkLength = 16383 // must be multiple of 3
      
        // go through the array every three bytes, we'll deal with trailing stuff later
        for (var i = 0, len2 = len - extraBytes; i < len2; i += maxChunkLength) {
          parts.push(encodeChunk(uint8, i, (i + maxChunkLength) > len2 ? len2 : (i + maxChunkLength)))
        }
      
        // pad the end with zeros, but make sure to not forget the extra bytes
        if (extraBytes === 1) {
          tmp = uint8[len - 1]
          parts.push(
            lookup[tmp >> 2] +
            lookup[(tmp << 4) & 0x3F] +
            '=='
          )
        } else if (extraBytes === 2) {
          tmp = (uint8[len - 2] << 8) + uint8[len - 1]
          parts.push(
            lookup[tmp >> 10] +
            lookup[(tmp >> 4) & 0x3F] +
            lookup[(tmp << 2) & 0x3F] +
            '='
          )
        }
      
        return parts.join('')
      }
      
    }),
    'ieee754': loadCjs(function (module, exports) {
      /*! ieee754. BSD-3-Clause License. Feross Aboukhadijeh <https://feross.org/opensource> */
      exports.read = function (buffer, offset, isLE, mLen, nBytes) {
        var e, m
        var eLen = (nBytes * 8) - mLen - 1
        var eMax = (1 << eLen) - 1
        var eBias = eMax >> 1
        var nBits = -7
        var i = isLE ? (nBytes - 1) : 0
        var d = isLE ? -1 : 1
        var s = buffer[offset + i]
      
        i += d
      
        e = s & ((1 << (-nBits)) - 1)
        s >>= (-nBits)
        nBits += eLen
        for (; nBits > 0; e = (e * 256) + buffer[offset + i], i += d, nBits -= 8) {}
      
        m = e & ((1 << (-nBits)) - 1)
        e >>= (-nBits)
        nBits += mLen
        for (; nBits > 0; m = (m * 256) + buffer[offset + i], i += d, nBits -= 8) {}
      
        if (e === 0) {
          e = 1 - eBias
        } else if (e === eMax) {
          return m ? NaN : ((s ? -1 : 1) * Infinity)
        } else {
          m = m + Math.pow(2, mLen)
          e = e - eBias
        }
        return (s ? -1 : 1) * m * Math.pow(2, e - mLen)
      }
      
      exports.write = function (buffer, value, offset, isLE, mLen, nBytes) {
        var e, m, c
        var eLen = (nBytes * 8) - mLen - 1
        var eMax = (1 << eLen) - 1
        var eBias = eMax >> 1
        var rt = (mLen === 23 ? Math.pow(2, -24) - Math.pow(2, -77) : 0)
        var i = isLE ? 0 : (nBytes - 1)
        var d = isLE ? 1 : -1
        var s = value < 0 || (value === 0 && 1 / value < 0) ? 1 : 0
      
        value = Math.abs(value)
      
        if (isNaN(value) || value === Infinity) {
          m = isNaN(value) ? 1 : 0
          e = eMax
        } else {
          e = Math.floor(Math.log(value) / Math.LN2)
          if (value * (c = Math.pow(2, -e)) < 1) {
            e--
            c *= 2
          }
          if (e + eBias >= 1) {
            value += rt / c
          } else {
            value += rt * Math.pow(2, 1 - eBias)
          }
          if (value * c >= 2) {
            e++
            c /= 2
          }
      
          if (e + eBias >= eMax) {
            m = 0
            e = eMax
          } else if (e + eBias >= 1) {
            m = ((value * c) - 1) * Math.pow(2, mLen)
            e = e + eBias
          } else {
            m = value * Math.pow(2, eBias - 1) * Math.pow(2, mLen)
            e = 0
          }
        }
      
        for (; mLen >= 8; buffer[offset + i] = m & 0xff, i += d, m /= 256, mLen -= 8) {}
      
        e = (e << mLen) | m
        eLen += mLen
        for (; eLen > 0; buffer[offset + i] = e & 0xff, i += d, e /= 256, eLen -= 8) {}
      
        buffer[offset + i - d] |= s * 128
      }
      
    }),
  };
  var __bufferMod = loadCjs(function (module, exports) {
    function require(name) {
      var m = __modules[name];
      if (!m) throw new Error('Buffer polyfill: missing module ' + name);
      return m;
    }
    /*!
     * The buffer module from node.js, for the browser.
     *
     * @author   Feross Aboukhadijeh <https://feross.org>
     * @license  MIT
     */
    /* eslint-disable no-proto */
    
    'use strict'
    
    const base64 = require('base64-js')
    const ieee754 = require('ieee754')
    const customInspectSymbol =
      (typeof Symbol === 'function' && typeof Symbol['for'] === 'function') // eslint-disable-line dot-notation
        ? Symbol['for']('nodejs.util.inspect.custom') // eslint-disable-line dot-notation
        : null
    
    exports.Buffer = Buffer
    exports.SlowBuffer = SlowBuffer
    exports.INSPECT_MAX_BYTES = 50
    
    const K_MAX_LENGTH = 0x7fffffff
    exports.kMaxLength = K_MAX_LENGTH
    
    /**
     * If `Buffer.TYPED_ARRAY_SUPPORT`:
     *   === true    Use Uint8Array implementation (fastest)
     *   === false   Print warning and recommend using `buffer` v4.x which has an Object
     *               implementation (most compatible, even IE6)
     *
     * Browsers that support typed arrays are IE 10+, Firefox 4+, Chrome 7+, Safari 5.1+,
     * Opera 11.6+, iOS 4.2+.
     *
     * We report that the browser does not support typed arrays if the are not subclassable
     * using __proto__. Firefox 4-29 lacks support for adding new properties to `Uint8Array`
     * (See: https://bugzilla.mozilla.org/show_bug.cgi?id=695438). IE 10 lacks support
     * for __proto__ and has a buggy typed array implementation.
     */
    Buffer.TYPED_ARRAY_SUPPORT = typedArraySupport()
    
    if (!Buffer.TYPED_ARRAY_SUPPORT && typeof console !== 'undefined' &&
        typeof console.error === 'function') {
      console.error(
        'This browser lacks typed array (Uint8Array) support which is required by ' +
        '`buffer` v5.x. Use `buffer` v4.x if you require old browser support.'
      )
    }
    
    function typedArraySupport () {
      // Can typed array instances can be augmented?
      try {
        const arr = new Uint8Array(1)
        const proto = { foo: function () { return 42 } }
        Object.setPrototypeOf(proto, Uint8Array.prototype)
        Object.setPrototypeOf(arr, proto)
        return arr.foo() === 42
      } catch (e) {
        return false
      }
    }
    
    Object.defineProperty(Buffer.prototype, 'parent', {
      enumerable: true,
      get: function () {
        if (!Buffer.isBuffer(this)) return undefined
        return this.buffer
      }
    })
    
    Object.defineProperty(Buffer.prototype, 'offset', {
      enumerable: true,
      get: function () {
        if (!Buffer.isBuffer(this)) return undefined
        return this.byteOffset
      }
    })
    
    function createBuffer (length) {
      if (length > K_MAX_LENGTH) {
        throw new RangeError('The value "' + length + '" is invalid for option "size"')
      }
      // Return an augmented `Uint8Array` instance
      const buf = new Uint8Array(length)
      Object.setPrototypeOf(buf, Buffer.prototype)
      return buf
    }
    
    /**
     * The Buffer constructor returns instances of `Uint8Array` that have their
     * prototype changed to `Buffer.prototype`. Furthermore, `Buffer` is a subclass of
     * `Uint8Array`, so the returned instances will have all the node `Buffer` methods
     * and the `Uint8Array` methods. Square bracket notation works as expected -- it
     * returns a single octet.
     *
     * The `Uint8Array` prototype remains unmodified.
     */
    
    function Buffer (arg, encodingOrOffset, length) {
      // Common case.
      if (typeof arg === 'number') {
        if (typeof encodingOrOffset === 'string') {
          throw new TypeError(
            'The "string" argument must be of type string. Received type number'
          )
        }
        return allocUnsafe(arg)
      }
      return from(arg, encodingOrOffset, length)
    }
    
    Buffer.poolSize = 8192 // not used by this implementation
    
    function from (value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        return fromString(value, encodingOrOffset)
      }
    
      if (ArrayBuffer.isView(value)) {
        return fromArrayView(value)
      }
    
      if (value == null) {
        throw new TypeError(
          'The first argument must be one of type string, Buffer, ArrayBuffer, Array, ' +
          'or Array-like Object. Received type ' + (typeof value)
        )
      }
    
      if (isInstance(value, ArrayBuffer) ||
          (value && isInstance(value.buffer, ArrayBuffer))) {
        return fromArrayBuffer(value, encodingOrOffset, length)
      }
    
      if (typeof SharedArrayBuffer !== 'undefined' &&
          (isInstance(value, SharedArrayBuffer) ||
          (value && isInstance(value.buffer, SharedArrayBuffer)))) {
        return fromArrayBuffer(value, encodingOrOffset, length)
      }
    
      if (typeof value === 'number') {
        throw new TypeError(
          'The "value" argument must not be of type number. Received type number'
        )
      }
    
      const valueOf = value.valueOf && value.valueOf()
      if (valueOf != null && valueOf !== value) {
        return Buffer.from(valueOf, encodingOrOffset, length)
      }
    
      const b = fromObject(value)
      if (b) return b
    
      if (typeof Symbol !== 'undefined' && Symbol.toPrimitive != null &&
          typeof value[Symbol.toPrimitive] === 'function') {
        return Buffer.from(value[Symbol.toPrimitive]('string'), encodingOrOffset, length)
      }
    
      throw new TypeError(
        'The first argument must be one of type string, Buffer, ArrayBuffer, Array, ' +
        'or Array-like Object. Received type ' + (typeof value)
      )
    }
    
    /**
     * Functionally equivalent to Buffer(arg, encoding) but throws a TypeError
     * if value is a number.
     * Buffer.from(str[, encoding])
     * Buffer.from(array)
     * Buffer.from(buffer)
     * Buffer.from(arrayBuffer[, byteOffset[, length]])
     **/
    Buffer.from = function (value, encodingOrOffset, length) {
      return from(value, encodingOrOffset, length)
    }
    
    // Note: Change prototype *after* Buffer.from is defined to workaround Chrome bug:
    // https://github.com/feross/buffer/pull/148
    Object.setPrototypeOf(Buffer.prototype, Uint8Array.prototype)
    Object.setPrototypeOf(Buffer, Uint8Array)
    
    function assertSize (size) {
      if (typeof size !== 'number') {
        throw new TypeError('"size" argument must be of type number')
      } else if (size < 0) {
        throw new RangeError('The value "' + size + '" is invalid for option "size"')
      }
    }
    
    function alloc (size, fill, encoding) {
      assertSize(size)
      if (size <= 0) {
        return createBuffer(size)
      }
      if (fill !== undefined) {
        // Only pay attention to encoding if it's a string. This
        // prevents accidentally sending in a number that would
        // be interpreted as a start offset.
        return typeof encoding === 'string'
          ? createBuffer(size).fill(fill, encoding)
          : createBuffer(size).fill(fill)
      }
      return createBuffer(size)
    }
    
    /**
     * Creates a new filled Buffer instance.
     * alloc(size[, fill[, encoding]])
     **/
    Buffer.alloc = function (size, fill, encoding) {
      return alloc(size, fill, encoding)
    }
    
    function allocUnsafe (size) {
      assertSize(size)
      return createBuffer(size < 0 ? 0 : checked(size) | 0)
    }
    
    /**
     * Equivalent to Buffer(num), by default creates a non-zero-filled Buffer instance.
     * */
    Buffer.allocUnsafe = function (size) {
      return allocUnsafe(size)
    }
    /**
     * Equivalent to SlowBuffer(num), by default creates a non-zero-filled Buffer instance.
     */
    Buffer.allocUnsafeSlow = function (size) {
      return allocUnsafe(size)
    }
    
    function fromString (string, encoding) {
      if (typeof encoding !== 'string' || encoding === '') {
        encoding = 'utf8'
      }
    
      if (!Buffer.isEncoding(encoding)) {
        throw new TypeError('Unknown encoding: ' + encoding)
      }
    
      const length = byteLength(string, encoding) | 0
      let buf = createBuffer(length)
    
      const actual = buf.write(string, encoding)
    
      if (actual !== length) {
        // Writing a hex string, for example, that contains invalid characters will
        // cause everything after the first invalid character to be ignored. (e.g.
        // 'abxxcd' will be treated as 'ab')
        buf = buf.slice(0, actual)
      }
    
      return buf
    }
    
    function fromArrayLike (array) {
      const length = array.length < 0 ? 0 : checked(array.length) | 0
      const buf = createBuffer(length)
      for (let i = 0; i < length; i += 1) {
        buf[i] = array[i] & 255
      }
      return buf
    }
    
    function fromArrayView (arrayView) {
      if (isInstance(arrayView, Uint8Array)) {
        const copy = new Uint8Array(arrayView)
        return fromArrayBuffer(copy.buffer, copy.byteOffset, copy.byteLength)
      }
      return fromArrayLike(arrayView)
    }
    
    function fromArrayBuffer (array, byteOffset, length) {
      if (byteOffset < 0 || array.byteLength < byteOffset) {
        throw new RangeError('"offset" is outside of buffer bounds')
      }
    
      if (array.byteLength < byteOffset + (length || 0)) {
        throw new RangeError('"length" is outside of buffer bounds')
      }
    
      let buf
      if (byteOffset === undefined && length === undefined) {
        buf = new Uint8Array(array)
      } else if (length === undefined) {
        buf = new Uint8Array(array, byteOffset)
      } else {
        buf = new Uint8Array(array, byteOffset, length)
      }
    
      // Return an augmented `Uint8Array` instance
      Object.setPrototypeOf(buf, Buffer.prototype)
    
      return buf
    }
    
    function fromObject (obj) {
      if (Buffer.isBuffer(obj)) {
        const len = checked(obj.length) | 0
        const buf = createBuffer(len)
    
        if (buf.length === 0) {
          return buf
        }
    
        obj.copy(buf, 0, 0, len)
        return buf
      }
    
      if (obj.length !== undefined) {
        if (typeof obj.length !== 'number' || numberIsNaN(obj.length)) {
          return createBuffer(0)
        }
        return fromArrayLike(obj)
      }
    
      if (obj.type === 'Buffer' && Array.isArray(obj.data)) {
        return fromArrayLike(obj.data)
      }
    }
    
    function checked (length) {
      // Note: cannot use `length < K_MAX_LENGTH` here because that fails when
      // length is NaN (which is otherwise coerced to zero.)
      if (length >= K_MAX_LENGTH) {
        throw new RangeError('Attempt to allocate Buffer larger than maximum ' +
                             'size: 0x' + K_MAX_LENGTH.toString(16) + ' bytes')
      }
      return length | 0
    }
    
    function SlowBuffer (length) {
      if (+length != length) { // eslint-disable-line eqeqeq
        length = 0
      }
      return Buffer.alloc(+length)
    }
    
    Buffer.isBuffer = function isBuffer (b) {
      return b != null && b._isBuffer === true &&
        b !== Buffer.prototype // so Buffer.isBuffer(Buffer.prototype) will be false
    }
    
    Buffer.compare = function compare (a, b) {
      if (isInstance(a, Uint8Array)) a = Buffer.from(a, a.offset, a.byteLength)
      if (isInstance(b, Uint8Array)) b = Buffer.from(b, b.offset, b.byteLength)
      if (!Buffer.isBuffer(a) || !Buffer.isBuffer(b)) {
        throw new TypeError(
          'The "buf1", "buf2" arguments must be one of type Buffer or Uint8Array'
        )
      }
    
      if (a === b) return 0
    
      let x = a.length
      let y = b.length
    
      for (let i = 0, len = Math.min(x, y); i < len; ++i) {
        if (a[i] !== b[i]) {
          x = a[i]
          y = b[i]
          break
        }
      }
    
      if (x < y) return -1
      if (y < x) return 1
      return 0
    }
    
    Buffer.isEncoding = function isEncoding (encoding) {
      switch (String(encoding).toLowerCase()) {
        case 'hex':
        case 'utf8':
        case 'utf-8':
        case 'ascii':
        case 'latin1':
        case 'binary':
        case 'base64':
        case 'ucs2':
        case 'ucs-2':
        case 'utf16le':
        case 'utf-16le':
          return true
        default:
          return false
      }
    }
    
    Buffer.concat = function concat (list, length) {
      if (!Array.isArray(list)) {
        throw new TypeError('"list" argument must be an Array of Buffers')
      }
    
      if (list.length === 0) {
        return Buffer.alloc(0)
      }
    
      let i
      if (length === undefined) {
        length = 0
        for (i = 0; i < list.length; ++i) {
          length += list[i].length
        }
      }
    
      const buffer = Buffer.allocUnsafe(length)
      let pos = 0
      for (i = 0; i < list.length; ++i) {
        let buf = list[i]
        if (isInstance(buf, Uint8Array)) {
          if (pos + buf.length > buffer.length) {
            if (!Buffer.isBuffer(buf)) buf = Buffer.from(buf)
            buf.copy(buffer, pos)
          } else {
            Uint8Array.prototype.set.call(
              buffer,
              buf,
              pos
            )
          }
        } else if (!Buffer.isBuffer(buf)) {
          throw new TypeError('"list" argument must be an Array of Buffers')
        } else {
          buf.copy(buffer, pos)
        }
        pos += buf.length
      }
      return buffer
    }
    
    function byteLength (string, encoding) {
      if (Buffer.isBuffer(string)) {
        return string.length
      }
      if (ArrayBuffer.isView(string) || isInstance(string, ArrayBuffer)) {
        return string.byteLength
      }
      if (typeof string !== 'string') {
        throw new TypeError(
          'The "string" argument must be one of type string, Buffer, or ArrayBuffer. ' +
          'Received type ' + typeof string
        )
      }
    
      const len = string.length
      const mustMatch = (arguments.length > 2 && arguments[2] === true)
      if (!mustMatch && len === 0) return 0
    
      // Use a for loop to avoid recursion
      let loweredCase = false
      for (;;) {
        switch (encoding) {
          case 'ascii':
          case 'latin1':
          case 'binary':
            return len
          case 'utf8':
          case 'utf-8':
            return utf8ToBytes(string).length
          case 'ucs2':
          case 'ucs-2':
          case 'utf16le':
          case 'utf-16le':
            return len * 2
          case 'hex':
            return len >>> 1
          case 'base64':
            return base64ToBytes(string).length
          default:
            if (loweredCase) {
              return mustMatch ? -1 : utf8ToBytes(string).length // assume utf8
            }
            encoding = ('' + encoding).toLowerCase()
            loweredCase = true
        }
      }
    }
    Buffer.byteLength = byteLength
    
    function slowToString (encoding, start, end) {
      let loweredCase = false
    
      // No need to verify that "this.length <= MAX_UINT32" since it's a read-only
      // property of a typed array.
    
      // This behaves neither like String nor Uint8Array in that we set start/end
      // to their upper/lower bounds if the value passed is out of range.
      // undefined is handled specially as per ECMA-262 6th Edition,
      // Section 13.3.3.7 Runtime Semantics: KeyedBindingInitialization.
      if (start === undefined || start < 0) {
        start = 0
      }
      // Return early if start > this.length. Done here to prevent potential uint32
      // coercion fail below.
      if (start > this.length) {
        return ''
      }
    
      if (end === undefined || end > this.length) {
        end = this.length
      }
    
      if (end <= 0) {
        return ''
      }
    
      // Force coercion to uint32. This will also coerce falsey/NaN values to 0.
      end >>>= 0
      start >>>= 0
    
      if (end <= start) {
        return ''
      }
    
      if (!encoding) encoding = 'utf8'
    
      while (true) {
        switch (encoding) {
          case 'hex':
            return hexSlice(this, start, end)
    
          case 'utf8':
          case 'utf-8':
            return utf8Slice(this, start, end)
    
          case 'ascii':
            return asciiSlice(this, start, end)
    
          case 'latin1':
          case 'binary':
            return latin1Slice(this, start, end)
    
          case 'base64':
            return base64Slice(this, start, end)
    
          case 'ucs2':
          case 'ucs-2':
          case 'utf16le':
          case 'utf-16le':
            return utf16leSlice(this, start, end)
    
          default:
            if (loweredCase) throw new TypeError('Unknown encoding: ' + encoding)
            encoding = (encoding + '').toLowerCase()
            loweredCase = true
        }
      }
    }
    
    // This property is used by `Buffer.isBuffer` (and the `is-buffer` npm package)
    // to detect a Buffer instance. It's not possible to use `instanceof Buffer`
    // reliably in a browserify context because there could be multiple different
    // copies of the 'buffer' package in use. This method works even for Buffer
    // instances that were created from another copy of the `buffer` package.
    // See: https://github.com/feross/buffer/issues/154
    Buffer.prototype._isBuffer = true
    
    function swap (b, n, m) {
      const i = b[n]
      b[n] = b[m]
      b[m] = i
    }
    
    Buffer.prototype.swap16 = function swap16 () {
      const len = this.length
      if (len % 2 !== 0) {
        throw new RangeError('Buffer size must be a multiple of 16-bits')
      }
      for (let i = 0; i < len; i += 2) {
        swap(this, i, i + 1)
      }
      return this
    }
    
    Buffer.prototype.swap32 = function swap32 () {
      const len = this.length
      if (len % 4 !== 0) {
        throw new RangeError('Buffer size must be a multiple of 32-bits')
      }
      for (let i = 0; i < len; i += 4) {
        swap(this, i, i + 3)
        swap(this, i + 1, i + 2)
      }
      return this
    }
    
    Buffer.prototype.swap64 = function swap64 () {
      const len = this.length
      if (len % 8 !== 0) {
        throw new RangeError('Buffer size must be a multiple of 64-bits')
      }
      for (let i = 0; i < len; i += 8) {
        swap(this, i, i + 7)
        swap(this, i + 1, i + 6)
        swap(this, i + 2, i + 5)
        swap(this, i + 3, i + 4)
      }
      return this
    }
    
    Buffer.prototype.toString = function toString () {
      const length = this.length
      if (length === 0) return ''
      if (arguments.length === 0) return utf8Slice(this, 0, length)
      return slowToString.apply(this, arguments)
    }
    
    Buffer.prototype.toLocaleString = Buffer.prototype.toString
    
    Buffer.prototype.equals = function equals (b) {
      if (!Buffer.isBuffer(b)) throw new TypeError('Argument must be a Buffer')
      if (this === b) return true
      return Buffer.compare(this, b) === 0
    }
    
    Buffer.prototype.inspect = function inspect () {
      let str = ''
      const max = exports.INSPECT_MAX_BYTES
      str = this.toString('hex', 0, max).replace(/(.{2})/g, '$1 ').trim()
      if (this.length > max) str += ' ... '
      return '<Buffer ' + str + '>'
    }
    if (customInspectSymbol) {
      Buffer.prototype[customInspectSymbol] = Buffer.prototype.inspect
    }
    
    Buffer.prototype.compare = function compare (target, start, end, thisStart, thisEnd) {
      if (isInstance(target, Uint8Array)) {
        target = Buffer.from(target, target.offset, target.byteLength)
      }
      if (!Buffer.isBuffer(target)) {
        throw new TypeError(
          'The "target" argument must be one of type Buffer or Uint8Array. ' +
          'Received type ' + (typeof target)
        )
      }
    
      if (start === undefined) {
        start = 0
      }
      if (end === undefined) {
        end = target ? target.length : 0
      }
      if (thisStart === undefined) {
        thisStart = 0
      }
      if (thisEnd === undefined) {
        thisEnd = this.length
      }
    
      if (start < 0 || end > target.length || thisStart < 0 || thisEnd > this.length) {
        throw new RangeError('out of range index')
      }
    
      if (thisStart >= thisEnd && start >= end) {
        return 0
      }
      if (thisStart >= thisEnd) {
        return -1
      }
      if (start >= end) {
        return 1
      }
    
      start >>>= 0
      end >>>= 0
      thisStart >>>= 0
      thisEnd >>>= 0
    
      if (this === target) return 0
    
      let x = thisEnd - thisStart
      let y = end - start
      const len = Math.min(x, y)
    
      const thisCopy = this.slice(thisStart, thisEnd)
      const targetCopy = target.slice(start, end)
    
      for (let i = 0; i < len; ++i) {
        if (thisCopy[i] !== targetCopy[i]) {
          x = thisCopy[i]
          y = targetCopy[i]
          break
        }
      }
    
      if (x < y) return -1
      if (y < x) return 1
      return 0
    }
    
    // Finds either the first index of `val` in `buffer` at offset >= `byteOffset`,
    // OR the last index of `val` in `buffer` at offset <= `byteOffset`.
    //
    // Arguments:
    // - buffer - a Buffer to search
    // - val - a string, Buffer, or number
    // - byteOffset - an index into `buffer`; will be clamped to an int32
    // - encoding - an optional encoding, relevant is val is a string
    // - dir - true for indexOf, false for lastIndexOf
    function bidirectionalIndexOf (buffer, val, byteOffset, encoding, dir) {
      // Empty buffer means no match
      if (buffer.length === 0) return -1
    
      // Normalize byteOffset
      if (typeof byteOffset === 'string') {
        encoding = byteOffset
        byteOffset = 0
      } else if (byteOffset > 0x7fffffff) {
        byteOffset = 0x7fffffff
      } else if (byteOffset < -0x80000000) {
        byteOffset = -0x80000000
      }
      byteOffset = +byteOffset // Coerce to Number.
      if (numberIsNaN(byteOffset)) {
        // byteOffset: it it's undefined, null, NaN, "foo", etc, search whole buffer
        byteOffset = dir ? 0 : (buffer.length - 1)
      }
    
      // Normalize byteOffset: negative offsets start from the end of the buffer
      if (byteOffset < 0) byteOffset = buffer.length + byteOffset
      if (byteOffset >= buffer.length) {
        if (dir) return -1
        else byteOffset = buffer.length - 1
      } else if (byteOffset < 0) {
        if (dir) byteOffset = 0
        else return -1
      }
    
      // Normalize val
      if (typeof val === 'string') {
        val = Buffer.from(val, encoding)
      }
    
      // Finally, search either indexOf (if dir is true) or lastIndexOf
      if (Buffer.isBuffer(val)) {
        // Special case: looking for empty string/buffer always fails
        if (val.length === 0) {
          return -1
        }
        return arrayIndexOf(buffer, val, byteOffset, encoding, dir)
      } else if (typeof val === 'number') {
        val = val & 0xFF // Search for a byte value [0-255]
        if (typeof Uint8Array.prototype.indexOf === 'function') {
          if (dir) {
            return Uint8Array.prototype.indexOf.call(buffer, val, byteOffset)
          } else {
            return Uint8Array.prototype.lastIndexOf.call(buffer, val, byteOffset)
          }
        }
        return arrayIndexOf(buffer, [val], byteOffset, encoding, dir)
      }
    
      throw new TypeError('val must be string, number or Buffer')
    }
    
    function arrayIndexOf (arr, val, byteOffset, encoding, dir) {
      let indexSize = 1
      let arrLength = arr.length
      let valLength = val.length
    
      if (encoding !== undefined) {
        encoding = String(encoding).toLowerCase()
        if (encoding === 'ucs2' || encoding === 'ucs-2' ||
            encoding === 'utf16le' || encoding === 'utf-16le') {
          if (arr.length < 2 || val.length < 2) {
            return -1
          }
          indexSize = 2
          arrLength /= 2
          valLength /= 2
          byteOffset /= 2
        }
      }
    
      function read (buf, i) {
        if (indexSize === 1) {
          return buf[i]
        } else {
          return buf.readUInt16BE(i * indexSize)
        }
      }
    
      let i
      if (dir) {
        let foundIndex = -1
        for (i = byteOffset; i < arrLength; i++) {
          if (read(arr, i) === read(val, foundIndex === -1 ? 0 : i - foundIndex)) {
            if (foundIndex === -1) foundIndex = i
            if (i - foundIndex + 1 === valLength) return foundIndex * indexSize
          } else {
            if (foundIndex !== -1) i -= i - foundIndex
            foundIndex = -1
          }
        }
      } else {
        if (byteOffset + valLength > arrLength) byteOffset = arrLength - valLength
        for (i = byteOffset; i >= 0; i--) {
          let found = true
          for (let j = 0; j < valLength; j++) {
            if (read(arr, i + j) !== read(val, j)) {
              found = false
              break
            }
          }
          if (found) return i
        }
      }
    
      return -1
    }
    
    Buffer.prototype.includes = function includes (val, byteOffset, encoding) {
      return this.indexOf(val, byteOffset, encoding) !== -1
    }
    
    Buffer.prototype.indexOf = function indexOf (val, byteOffset, encoding) {
      return bidirectionalIndexOf(this, val, byteOffset, encoding, true)
    }
    
    Buffer.prototype.lastIndexOf = function lastIndexOf (val, byteOffset, encoding) {
      return bidirectionalIndexOf(this, val, byteOffset, encoding, false)
    }
    
    function hexWrite (buf, string, offset, length) {
      offset = Number(offset) || 0
      const remaining = buf.length - offset
      if (!length) {
        length = remaining
      } else {
        length = Number(length)
        if (length > remaining) {
          length = remaining
        }
      }
    
      const strLen = string.length
    
      if (length > strLen / 2) {
        length = strLen / 2
      }
      let i
      for (i = 0; i < length; ++i) {
        const parsed = parseInt(string.substr(i * 2, 2), 16)
        if (numberIsNaN(parsed)) return i
        buf[offset + i] = parsed
      }
      return i
    }
    
    function utf8Write (buf, string, offset, length) {
      return blitBuffer(utf8ToBytes(string, buf.length - offset), buf, offset, length)
    }
    
    function asciiWrite (buf, string, offset, length) {
      return blitBuffer(asciiToBytes(string), buf, offset, length)
    }
    
    function base64Write (buf, string, offset, length) {
      return blitBuffer(base64ToBytes(string), buf, offset, length)
    }
    
    function ucs2Write (buf, string, offset, length) {
      return blitBuffer(utf16leToBytes(string, buf.length - offset), buf, offset, length)
    }
    
    Buffer.prototype.write = function write (string, offset, length, encoding) {
      // Buffer#write(string)
      if (offset === undefined) {
        encoding = 'utf8'
        length = this.length
        offset = 0
      // Buffer#write(string, encoding)
      } else if (length === undefined && typeof offset === 'string') {
        encoding = offset
        length = this.length
        offset = 0
      // Buffer#write(string, offset[, length][, encoding])
      } else if (isFinite(offset)) {
        offset = offset >>> 0
        if (isFinite(length)) {
          length = length >>> 0
          if (encoding === undefined) encoding = 'utf8'
        } else {
          encoding = length
          length = undefined
        }
      } else {
        throw new Error(
          'Buffer.write(string, encoding, offset[, length]) is no longer supported'
        )
      }
    
      const remaining = this.length - offset
      if (length === undefined || length > remaining) length = remaining
    
      if ((string.length > 0 && (length < 0 || offset < 0)) || offset > this.length) {
        throw new RangeError('Attempt to write outside buffer bounds')
      }
    
      if (!encoding) encoding = 'utf8'
    
      let loweredCase = false
      for (;;) {
        switch (encoding) {
          case 'hex':
            return hexWrite(this, string, offset, length)
    
          case 'utf8':
          case 'utf-8':
            return utf8Write(this, string, offset, length)
    
          case 'ascii':
          case 'latin1':
          case 'binary':
            return asciiWrite(this, string, offset, length)
    
          case 'base64':
            // Warning: maxLength not taken into account in base64Write
            return base64Write(this, string, offset, length)
    
          case 'ucs2':
          case 'ucs-2':
          case 'utf16le':
          case 'utf-16le':
            return ucs2Write(this, string, offset, length)
    
          default:
            if (loweredCase) throw new TypeError('Unknown encoding: ' + encoding)
            encoding = ('' + encoding).toLowerCase()
            loweredCase = true
        }
      }
    }
    
    Buffer.prototype.toJSON = function toJSON () {
      return {
        type: 'Buffer',
        data: Array.prototype.slice.call(this._arr || this, 0)
      }
    }
    
    function base64Slice (buf, start, end) {
      if (start === 0 && end === buf.length) {
        return base64.fromByteArray(buf)
      } else {
        return base64.fromByteArray(buf.slice(start, end))
      }
    }
    
    function utf8Slice (buf, start, end) {
      end = Math.min(buf.length, end)
      const res = []
    
      let i = start
      while (i < end) {
        const firstByte = buf[i]
        let codePoint = null
        let bytesPerSequence = (firstByte > 0xEF)
          ? 4
          : (firstByte > 0xDF)
              ? 3
              : (firstByte > 0xBF)
                  ? 2
                  : 1
    
        if (i + bytesPerSequence <= end) {
          let secondByte, thirdByte, fourthByte, tempCodePoint
    
          switch (bytesPerSequence) {
            case 1:
              if (firstByte < 0x80) {
                codePoint = firstByte
              }
              break
            case 2:
              secondByte = buf[i + 1]
              if ((secondByte & 0xC0) === 0x80) {
                tempCodePoint = (firstByte & 0x1F) << 0x6 | (secondByte & 0x3F)
                if (tempCodePoint > 0x7F) {
                  codePoint = tempCodePoint
                }
              }
              break
            case 3:
              secondByte = buf[i + 1]
              thirdByte = buf[i + 2]
              if ((secondByte & 0xC0) === 0x80 && (thirdByte & 0xC0) === 0x80) {
                tempCodePoint = (firstByte & 0xF) << 0xC | (secondByte & 0x3F) << 0x6 | (thirdByte & 0x3F)
                if (tempCodePoint > 0x7FF && (tempCodePoint < 0xD800 || tempCodePoint > 0xDFFF)) {
                  codePoint = tempCodePoint
                }
              }
              break
            case 4:
              secondByte = buf[i + 1]
              thirdByte = buf[i + 2]
              fourthByte = buf[i + 3]
              if ((secondByte & 0xC0) === 0x80 && (thirdByte & 0xC0) === 0x80 && (fourthByte & 0xC0) === 0x80) {
                tempCodePoint = (firstByte & 0xF) << 0x12 | (secondByte & 0x3F) << 0xC | (thirdByte & 0x3F) << 0x6 | (fourthByte & 0x3F)
                if (tempCodePoint > 0xFFFF && tempCodePoint < 0x110000) {
                  codePoint = tempCodePoint
                }
              }
          }
        }
    
        if (codePoint === null) {
          // we did not generate a valid codePoint so insert a
          // replacement char (U+FFFD) and advance only 1 byte
          codePoint = 0xFFFD
          bytesPerSequence = 1
        } else if (codePoint > 0xFFFF) {
          // encode to utf16 (surrogate pair dance)
          codePoint -= 0x10000
          res.push(codePoint >>> 10 & 0x3FF | 0xD800)
          codePoint = 0xDC00 | codePoint & 0x3FF
        }
    
        res.push(codePoint)
        i += bytesPerSequence
      }
    
      return decodeCodePointsArray(res)
    }
    
    // Based on http://stackoverflow.com/a/22747272/680742, the browser with
    // the lowest limit is Chrome, with 0x10000 args.
    // We go 1 magnitude less, for safety
    const MAX_ARGUMENTS_LENGTH = 0x1000
    
    function decodeCodePointsArray (codePoints) {
      const len = codePoints.length
      if (len <= MAX_ARGUMENTS_LENGTH) {
        return String.fromCharCode.apply(String, codePoints) // avoid extra slice()
      }
    
      // Decode in chunks to avoid "call stack size exceeded".
      let res = ''
      let i = 0
      while (i < len) {
        res += String.fromCharCode.apply(
          String,
          codePoints.slice(i, i += MAX_ARGUMENTS_LENGTH)
        )
      }
      return res
    }
    
    function asciiSlice (buf, start, end) {
      let ret = ''
      end = Math.min(buf.length, end)
    
      for (let i = start; i < end; ++i) {
        ret += String.fromCharCode(buf[i] & 0x7F)
      }
      return ret
    }
    
    function latin1Slice (buf, start, end) {
      let ret = ''
      end = Math.min(buf.length, end)
    
      for (let i = start; i < end; ++i) {
        ret += String.fromCharCode(buf[i])
      }
      return ret
    }
    
    function hexSlice (buf, start, end) {
      const len = buf.length
    
      if (!start || start < 0) start = 0
      if (!end || end < 0 || end > len) end = len
    
      let out = ''
      for (let i = start; i < end; ++i) {
        out += hexSliceLookupTable[buf[i]]
      }
      return out
    }
    
    function utf16leSlice (buf, start, end) {
      const bytes = buf.slice(start, end)
      let res = ''
      // If bytes.length is odd, the last 8 bits must be ignored (same as node.js)
      for (let i = 0; i < bytes.length - 1; i += 2) {
        res += String.fromCharCode(bytes[i] + (bytes[i + 1] * 256))
      }
      return res
    }
    
    Buffer.prototype.slice = function slice (start, end) {
      const len = this.length
      start = ~~start
      end = end === undefined ? len : ~~end
    
      if (start < 0) {
        start += len
        if (start < 0) start = 0
      } else if (start > len) {
        start = len
      }
    
      if (end < 0) {
        end += len
        if (end < 0) end = 0
      } else if (end > len) {
        end = len
      }
    
      if (end < start) end = start
    
      const newBuf = this.subarray(start, end)
      // Return an augmented `Uint8Array` instance
      Object.setPrototypeOf(newBuf, Buffer.prototype)
    
      return newBuf
    }
    
    /*
     * Need to make sure that buffer isn't trying to write out of bounds.
     */
    function checkOffset (offset, ext, length) {
      if ((offset % 1) !== 0 || offset < 0) throw new RangeError('offset is not uint')
      if (offset + ext > length) throw new RangeError('Trying to access beyond buffer length')
    }
    
    Buffer.prototype.readUintLE =
    Buffer.prototype.readUIntLE = function readUIntLE (offset, byteLength, noAssert) {
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) checkOffset(offset, byteLength, this.length)
    
      let val = this[offset]
      let mul = 1
      let i = 0
      while (++i < byteLength && (mul *= 0x100)) {
        val += this[offset + i] * mul
      }
    
      return val
    }
    
    Buffer.prototype.readUintBE =
    Buffer.prototype.readUIntBE = function readUIntBE (offset, byteLength, noAssert) {
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) {
        checkOffset(offset, byteLength, this.length)
      }
    
      let val = this[offset + --byteLength]
      let mul = 1
      while (byteLength > 0 && (mul *= 0x100)) {
        val += this[offset + --byteLength] * mul
      }
    
      return val
    }
    
    Buffer.prototype.readUint8 =
    Buffer.prototype.readUInt8 = function readUInt8 (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 1, this.length)
      return this[offset]
    }
    
    Buffer.prototype.readUint16LE =
    Buffer.prototype.readUInt16LE = function readUInt16LE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 2, this.length)
      return this[offset] | (this[offset + 1] << 8)
    }
    
    Buffer.prototype.readUint16BE =
    Buffer.prototype.readUInt16BE = function readUInt16BE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 2, this.length)
      return (this[offset] << 8) | this[offset + 1]
    }
    
    Buffer.prototype.readUint32LE =
    Buffer.prototype.readUInt32LE = function readUInt32LE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
    
      return ((this[offset]) |
          (this[offset + 1] << 8) |
          (this[offset + 2] << 16)) +
          (this[offset + 3] * 0x1000000)
    }
    
    Buffer.prototype.readUint32BE =
    Buffer.prototype.readUInt32BE = function readUInt32BE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
    
      return (this[offset] * 0x1000000) +
        ((this[offset + 1] << 16) |
        (this[offset + 2] << 8) |
        this[offset + 3])
    }
    
    Buffer.prototype.readBigUInt64LE = defineBigIntMethod(function readBigUInt64LE (offset) {
      offset = offset >>> 0
      validateNumber(offset, 'offset')
      const first = this[offset]
      const last = this[offset + 7]
      if (first === undefined || last === undefined) {
        boundsError(offset, this.length - 8)
      }
    
      const lo = first +
        this[++offset] * 2 ** 8 +
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 24
    
      const hi = this[++offset] +
        this[++offset] * 2 ** 8 +
        this[++offset] * 2 ** 16 +
        last * 2 ** 24
    
      return BigInt(lo) + (BigInt(hi) << BigInt(32))
    })
    
    Buffer.prototype.readBigUInt64BE = defineBigIntMethod(function readBigUInt64BE (offset) {
      offset = offset >>> 0
      validateNumber(offset, 'offset')
      const first = this[offset]
      const last = this[offset + 7]
      if (first === undefined || last === undefined) {
        boundsError(offset, this.length - 8)
      }
    
      const hi = first * 2 ** 24 +
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 8 +
        this[++offset]
    
      const lo = this[++offset] * 2 ** 24 +
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 8 +
        last
    
      return (BigInt(hi) << BigInt(32)) + BigInt(lo)
    })
    
    Buffer.prototype.readIntLE = function readIntLE (offset, byteLength, noAssert) {
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) checkOffset(offset, byteLength, this.length)
    
      let val = this[offset]
      let mul = 1
      let i = 0
      while (++i < byteLength && (mul *= 0x100)) {
        val += this[offset + i] * mul
      }
      mul *= 0x80
    
      if (val >= mul) val -= Math.pow(2, 8 * byteLength)
    
      return val
    }
    
    Buffer.prototype.readIntBE = function readIntBE (offset, byteLength, noAssert) {
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) checkOffset(offset, byteLength, this.length)
    
      let i = byteLength
      let mul = 1
      let val = this[offset + --i]
      while (i > 0 && (mul *= 0x100)) {
        val += this[offset + --i] * mul
      }
      mul *= 0x80
    
      if (val >= mul) val -= Math.pow(2, 8 * byteLength)
    
      return val
    }
    
    Buffer.prototype.readInt8 = function readInt8 (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 1, this.length)
      if (!(this[offset] & 0x80)) return (this[offset])
      return ((0xff - this[offset] + 1) * -1)
    }
    
    Buffer.prototype.readInt16LE = function readInt16LE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 2, this.length)
      const val = this[offset] | (this[offset + 1] << 8)
      return (val & 0x8000) ? val | 0xFFFF0000 : val
    }
    
    Buffer.prototype.readInt16BE = function readInt16BE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 2, this.length)
      const val = this[offset + 1] | (this[offset] << 8)
      return (val & 0x8000) ? val | 0xFFFF0000 : val
    }
    
    Buffer.prototype.readInt32LE = function readInt32LE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
    
      return (this[offset]) |
        (this[offset + 1] << 8) |
        (this[offset + 2] << 16) |
        (this[offset + 3] << 24)
    }
    
    Buffer.prototype.readInt32BE = function readInt32BE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
    
      return (this[offset] << 24) |
        (this[offset + 1] << 16) |
        (this[offset + 2] << 8) |
        (this[offset + 3])
    }
    
    Buffer.prototype.readBigInt64LE = defineBigIntMethod(function readBigInt64LE (offset) {
      offset = offset >>> 0
      validateNumber(offset, 'offset')
      const first = this[offset]
      const last = this[offset + 7]
      if (first === undefined || last === undefined) {
        boundsError(offset, this.length - 8)
      }
    
      const val = this[offset + 4] +
        this[offset + 5] * 2 ** 8 +
        this[offset + 6] * 2 ** 16 +
        (last << 24) // Overflow
    
      return (BigInt(val) << BigInt(32)) +
        BigInt(first +
        this[++offset] * 2 ** 8 +
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 24)
    })
    
    Buffer.prototype.readBigInt64BE = defineBigIntMethod(function readBigInt64BE (offset) {
      offset = offset >>> 0
      validateNumber(offset, 'offset')
      const first = this[offset]
      const last = this[offset + 7]
      if (first === undefined || last === undefined) {
        boundsError(offset, this.length - 8)
      }
    
      const val = (first << 24) + // Overflow
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 8 +
        this[++offset]
    
      return (BigInt(val) << BigInt(32)) +
        BigInt(this[++offset] * 2 ** 24 +
        this[++offset] * 2 ** 16 +
        this[++offset] * 2 ** 8 +
        last)
    })
    
    Buffer.prototype.readFloatLE = function readFloatLE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
      return ieee754.read(this, offset, true, 23, 4)
    }
    
    Buffer.prototype.readFloatBE = function readFloatBE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 4, this.length)
      return ieee754.read(this, offset, false, 23, 4)
    }
    
    Buffer.prototype.readDoubleLE = function readDoubleLE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 8, this.length)
      return ieee754.read(this, offset, true, 52, 8)
    }
    
    Buffer.prototype.readDoubleBE = function readDoubleBE (offset, noAssert) {
      offset = offset >>> 0
      if (!noAssert) checkOffset(offset, 8, this.length)
      return ieee754.read(this, offset, false, 52, 8)
    }
    
    function checkInt (buf, value, offset, ext, max, min) {
      if (!Buffer.isBuffer(buf)) throw new TypeError('"buffer" argument must be a Buffer instance')
      if (value > max || value < min) throw new RangeError('"value" argument is out of bounds')
      if (offset + ext > buf.length) throw new RangeError('Index out of range')
    }
    
    Buffer.prototype.writeUintLE =
    Buffer.prototype.writeUIntLE = function writeUIntLE (value, offset, byteLength, noAssert) {
      value = +value
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) {
        const maxBytes = Math.pow(2, 8 * byteLength) - 1
        checkInt(this, value, offset, byteLength, maxBytes, 0)
      }
    
      let mul = 1
      let i = 0
      this[offset] = value & 0xFF
      while (++i < byteLength && (mul *= 0x100)) {
        this[offset + i] = (value / mul) & 0xFF
      }
    
      return offset + byteLength
    }
    
    Buffer.prototype.writeUintBE =
    Buffer.prototype.writeUIntBE = function writeUIntBE (value, offset, byteLength, noAssert) {
      value = +value
      offset = offset >>> 0
      byteLength = byteLength >>> 0
      if (!noAssert) {
        const maxBytes = Math.pow(2, 8 * byteLength) - 1
        checkInt(this, value, offset, byteLength, maxBytes, 0)
      }
    
      let i = byteLength - 1
      let mul = 1
      this[offset + i] = value & 0xFF
      while (--i >= 0 && (mul *= 0x100)) {
        this[offset + i] = (value / mul) & 0xFF
      }
    
      return offset + byteLength
    }
    
    Buffer.prototype.writeUint8 =
    Buffer.prototype.writeUInt8 = function writeUInt8 (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 1, 0xff, 0)
      this[offset] = (value & 0xff)
      return offset + 1
    }
    
    Buffer.prototype.writeUint16LE =
    Buffer.prototype.writeUInt16LE = function writeUInt16LE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 2, 0xffff, 0)
      this[offset] = (value & 0xff)
      this[offset + 1] = (value >>> 8)
      return offset + 2
    }
    
    Buffer.prototype.writeUint16BE =
    Buffer.prototype.writeUInt16BE = function writeUInt16BE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 2, 0xffff, 0)
      this[offset] = (value >>> 8)
      this[offset + 1] = (value & 0xff)
      return offset + 2
    }
    
    Buffer.prototype.writeUint32LE =
    Buffer.prototype.writeUInt32LE = function writeUInt32LE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 4, 0xffffffff, 0)
      this[offset + 3] = (value >>> 24)
      this[offset + 2] = (value >>> 16)
      this[offset + 1] = (value >>> 8)
      this[offset] = (value & 0xff)
      return offset + 4
    }
    
    Buffer.prototype.writeUint32BE =
    Buffer.prototype.writeUInt32BE = function writeUInt32BE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 4, 0xffffffff, 0)
      this[offset] = (value >>> 24)
      this[offset + 1] = (value >>> 16)
      this[offset + 2] = (value >>> 8)
      this[offset + 3] = (value & 0xff)
      return offset + 4
    }
    
    function wrtBigUInt64LE (buf, value, offset, min, max) {
      checkIntBI(value, min, max, buf, offset, 7)
    
      let lo = Number(value & BigInt(0xffffffff))
      buf[offset++] = lo
      lo = lo >> 8
      buf[offset++] = lo
      lo = lo >> 8
      buf[offset++] = lo
      lo = lo >> 8
      buf[offset++] = lo
      let hi = Number(value >> BigInt(32) & BigInt(0xffffffff))
      buf[offset++] = hi
      hi = hi >> 8
      buf[offset++] = hi
      hi = hi >> 8
      buf[offset++] = hi
      hi = hi >> 8
      buf[offset++] = hi
      return offset
    }
    
    function wrtBigUInt64BE (buf, value, offset, min, max) {
      checkIntBI(value, min, max, buf, offset, 7)
    
      let lo = Number(value & BigInt(0xffffffff))
      buf[offset + 7] = lo
      lo = lo >> 8
      buf[offset + 6] = lo
      lo = lo >> 8
      buf[offset + 5] = lo
      lo = lo >> 8
      buf[offset + 4] = lo
      let hi = Number(value >> BigInt(32) & BigInt(0xffffffff))
      buf[offset + 3] = hi
      hi = hi >> 8
      buf[offset + 2] = hi
      hi = hi >> 8
      buf[offset + 1] = hi
      hi = hi >> 8
      buf[offset] = hi
      return offset + 8
    }
    
    Buffer.prototype.writeBigUInt64LE = defineBigIntMethod(function writeBigUInt64LE (value, offset = 0) {
      return wrtBigUInt64LE(this, value, offset, BigInt(0), BigInt('0xffffffffffffffff'))
    })
    
    Buffer.prototype.writeBigUInt64BE = defineBigIntMethod(function writeBigUInt64BE (value, offset = 0) {
      return wrtBigUInt64BE(this, value, offset, BigInt(0), BigInt('0xffffffffffffffff'))
    })
    
    Buffer.prototype.writeIntLE = function writeIntLE (value, offset, byteLength, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) {
        const limit = Math.pow(2, (8 * byteLength) - 1)
    
        checkInt(this, value, offset, byteLength, limit - 1, -limit)
      }
    
      let i = 0
      let mul = 1
      let sub = 0
      this[offset] = value & 0xFF
      while (++i < byteLength && (mul *= 0x100)) {
        if (value < 0 && sub === 0 && this[offset + i - 1] !== 0) {
          sub = 1
        }
        this[offset + i] = ((value / mul) >> 0) - sub & 0xFF
      }
    
      return offset + byteLength
    }
    
    Buffer.prototype.writeIntBE = function writeIntBE (value, offset, byteLength, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) {
        const limit = Math.pow(2, (8 * byteLength) - 1)
    
        checkInt(this, value, offset, byteLength, limit - 1, -limit)
      }
    
      let i = byteLength - 1
      let mul = 1
      let sub = 0
      this[offset + i] = value & 0xFF
      while (--i >= 0 && (mul *= 0x100)) {
        if (value < 0 && sub === 0 && this[offset + i + 1] !== 0) {
          sub = 1
        }
        this[offset + i] = ((value / mul) >> 0) - sub & 0xFF
      }
    
      return offset + byteLength
    }
    
    Buffer.prototype.writeInt8 = function writeInt8 (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 1, 0x7f, -0x80)
      if (value < 0) value = 0xff + value + 1
      this[offset] = (value & 0xff)
      return offset + 1
    }
    
    Buffer.prototype.writeInt16LE = function writeInt16LE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 2, 0x7fff, -0x8000)
      this[offset] = (value & 0xff)
      this[offset + 1] = (value >>> 8)
      return offset + 2
    }
    
    Buffer.prototype.writeInt16BE = function writeInt16BE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 2, 0x7fff, -0x8000)
      this[offset] = (value >>> 8)
      this[offset + 1] = (value & 0xff)
      return offset + 2
    }
    
    Buffer.prototype.writeInt32LE = function writeInt32LE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 4, 0x7fffffff, -0x80000000)
      this[offset] = (value & 0xff)
      this[offset + 1] = (value >>> 8)
      this[offset + 2] = (value >>> 16)
      this[offset + 3] = (value >>> 24)
      return offset + 4
    }
    
    Buffer.prototype.writeInt32BE = function writeInt32BE (value, offset, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) checkInt(this, value, offset, 4, 0x7fffffff, -0x80000000)
      if (value < 0) value = 0xffffffff + value + 1
      this[offset] = (value >>> 24)
      this[offset + 1] = (value >>> 16)
      this[offset + 2] = (value >>> 8)
      this[offset + 3] = (value & 0xff)
      return offset + 4
    }
    
    Buffer.prototype.writeBigInt64LE = defineBigIntMethod(function writeBigInt64LE (value, offset = 0) {
      return wrtBigUInt64LE(this, value, offset, -BigInt('0x8000000000000000'), BigInt('0x7fffffffffffffff'))
    })
    
    Buffer.prototype.writeBigInt64BE = defineBigIntMethod(function writeBigInt64BE (value, offset = 0) {
      return wrtBigUInt64BE(this, value, offset, -BigInt('0x8000000000000000'), BigInt('0x7fffffffffffffff'))
    })
    
    function checkIEEE754 (buf, value, offset, ext, max, min) {
      if (offset + ext > buf.length) throw new RangeError('Index out of range')
      if (offset < 0) throw new RangeError('Index out of range')
    }
    
    function writeFloat (buf, value, offset, littleEndian, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) {
        checkIEEE754(buf, value, offset, 4, 3.4028234663852886e+38, -3.4028234663852886e+38)
      }
      ieee754.write(buf, value, offset, littleEndian, 23, 4)
      return offset + 4
    }
    
    Buffer.prototype.writeFloatLE = function writeFloatLE (value, offset, noAssert) {
      return writeFloat(this, value, offset, true, noAssert)
    }
    
    Buffer.prototype.writeFloatBE = function writeFloatBE (value, offset, noAssert) {
      return writeFloat(this, value, offset, false, noAssert)
    }
    
    function writeDouble (buf, value, offset, littleEndian, noAssert) {
      value = +value
      offset = offset >>> 0
      if (!noAssert) {
        checkIEEE754(buf, value, offset, 8, 1.7976931348623157E+308, -1.7976931348623157E+308)
      }
      ieee754.write(buf, value, offset, littleEndian, 52, 8)
      return offset + 8
    }
    
    Buffer.prototype.writeDoubleLE = function writeDoubleLE (value, offset, noAssert) {
      return writeDouble(this, value, offset, true, noAssert)
    }
    
    Buffer.prototype.writeDoubleBE = function writeDoubleBE (value, offset, noAssert) {
      return writeDouble(this, value, offset, false, noAssert)
    }
    
    // copy(targetBuffer, targetStart=0, sourceStart=0, sourceEnd=buffer.length)
    Buffer.prototype.copy = function copy (target, targetStart, start, end) {
      if (!Buffer.isBuffer(target)) throw new TypeError('argument should be a Buffer')
      if (!start) start = 0
      if (!end && end !== 0) end = this.length
      if (targetStart >= target.length) targetStart = target.length
      if (!targetStart) targetStart = 0
      if (end > 0 && end < start) end = start
    
      // Copy 0 bytes; we're done
      if (end === start) return 0
      if (target.length === 0 || this.length === 0) return 0
    
      // Fatal error conditions
      if (targetStart < 0) {
        throw new RangeError('targetStart out of bounds')
      }
      if (start < 0 || start >= this.length) throw new RangeError('Index out of range')
      if (end < 0) throw new RangeError('sourceEnd out of bounds')
    
      // Are we oob?
      if (end > this.length) end = this.length
      if (target.length - targetStart < end - start) {
        end = target.length - targetStart + start
      }
    
      const len = end - start
    
      if (this === target && typeof Uint8Array.prototype.copyWithin === 'function') {
        // Use built-in when available, missing from IE11
        this.copyWithin(targetStart, start, end)
      } else {
        Uint8Array.prototype.set.call(
          target,
          this.subarray(start, end),
          targetStart
        )
      }
    
      return len
    }
    
    // Usage:
    //    buffer.fill(number[, offset[, end]])
    //    buffer.fill(buffer[, offset[, end]])
    //    buffer.fill(string[, offset[, end]][, encoding])
    Buffer.prototype.fill = function fill (val, start, end, encoding) {
      // Handle string cases:
      if (typeof val === 'string') {
        if (typeof start === 'string') {
          encoding = start
          start = 0
          end = this.length
        } else if (typeof end === 'string') {
          encoding = end
          end = this.length
        }
        if (encoding !== undefined && typeof encoding !== 'string') {
          throw new TypeError('encoding must be a string')
        }
        if (typeof encoding === 'string' && !Buffer.isEncoding(encoding)) {
          throw new TypeError('Unknown encoding: ' + encoding)
        }
        if (val.length === 1) {
          const code = val.charCodeAt(0)
          if ((encoding === 'utf8' && code < 128) ||
              encoding === 'latin1') {
            // Fast path: If `val` fits into a single byte, use that numeric value.
            val = code
          }
        }
      } else if (typeof val === 'number') {
        val = val & 255
      } else if (typeof val === 'boolean') {
        val = Number(val)
      }
    
      // Invalid ranges are not set to a default, so can range check early.
      if (start < 0 || this.length < start || this.length < end) {
        throw new RangeError('Out of range index')
      }
    
      if (end <= start) {
        return this
      }
    
      start = start >>> 0
      end = end === undefined ? this.length : end >>> 0
    
      if (!val) val = 0
    
      let i
      if (typeof val === 'number') {
        for (i = start; i < end; ++i) {
          this[i] = val
        }
      } else {
        const bytes = Buffer.isBuffer(val)
          ? val
          : Buffer.from(val, encoding)
        const len = bytes.length
        if (len === 0) {
          throw new TypeError('The value "' + val +
            '" is invalid for argument "value"')
        }
        for (i = 0; i < end - start; ++i) {
          this[i + start] = bytes[i % len]
        }
      }
    
      return this
    }
    
    // CUSTOM ERRORS
    // =============
    
    // Simplified versions from Node, changed for Buffer-only usage
    const errors = {}
    function E (sym, getMessage, Base) {
      errors[sym] = class NodeError extends Base {
        constructor () {
          super()
    
          Object.defineProperty(this, 'message', {
            value: getMessage.apply(this, arguments),
            writable: true,
            configurable: true
          })
    
          // Add the error code to the name to include it in the stack trace.
          this.name = `${this.name} [${sym}]`
          // Access the stack to generate the error message including the error code
          // from the name.
          this.stack // eslint-disable-line no-unused-expressions
          // Reset the name to the actual name.
          delete this.name
        }
    
        get code () {
          return sym
        }
    
        set code (value) {
          Object.defineProperty(this, 'code', {
            configurable: true,
            enumerable: true,
            value,
            writable: true
          })
        }
    
        toString () {
          return `${this.name} [${sym}]: ${this.message}`
        }
      }
    }
    
    E('ERR_BUFFER_OUT_OF_BOUNDS',
      function (name) {
        if (name) {
          return `${name} is outside of buffer bounds`
        }
    
        return 'Attempt to access memory outside buffer bounds'
      }, RangeError)
    E('ERR_INVALID_ARG_TYPE',
      function (name, actual) {
        return `The "${name}" argument must be of type number. Received type ${typeof actual}`
      }, TypeError)
    E('ERR_OUT_OF_RANGE',
      function (str, range, input) {
        let msg = `The value of "${str}" is out of range.`
        let received = input
        if (Number.isInteger(input) && Math.abs(input) > 2 ** 32) {
          received = addNumericalSeparator(String(input))
        } else if (typeof input === 'bigint') {
          received = String(input)
          if (input > BigInt(2) ** BigInt(32) || input < -(BigInt(2) ** BigInt(32))) {
            received = addNumericalSeparator(received)
          }
          received += 'n'
        }
        msg += ` It must be ${range}. Received ${received}`
        return msg
      }, RangeError)
    
    function addNumericalSeparator (val) {
      let res = ''
      let i = val.length
      const start = val[0] === '-' ? 1 : 0
      for (; i >= start + 4; i -= 3) {
        res = `_${val.slice(i - 3, i)}${res}`
      }
      return `${val.slice(0, i)}${res}`
    }
    
    // CHECK FUNCTIONS
    // ===============
    
    function checkBounds (buf, offset, byteLength) {
      validateNumber(offset, 'offset')
      if (buf[offset] === undefined || buf[offset + byteLength] === undefined) {
        boundsError(offset, buf.length - (byteLength + 1))
      }
    }
    
    function checkIntBI (value, min, max, buf, offset, byteLength) {
      if (value > max || value < min) {
        const n = typeof min === 'bigint' ? 'n' : ''
        let range
        if (byteLength > 3) {
          if (min === 0 || min === BigInt(0)) {
            range = `>= 0${n} and < 2${n} ** ${(byteLength + 1) * 8}${n}`
          } else {
            range = `>= -(2${n} ** ${(byteLength + 1) * 8 - 1}${n}) and < 2 ** ` +
                    `${(byteLength + 1) * 8 - 1}${n}`
          }
        } else {
          range = `>= ${min}${n} and <= ${max}${n}`
        }
        throw new errors.ERR_OUT_OF_RANGE('value', range, value)
      }
      checkBounds(buf, offset, byteLength)
    }
    
    function validateNumber (value, name) {
      if (typeof value !== 'number') {
        throw new errors.ERR_INVALID_ARG_TYPE(name, 'number', value)
      }
    }
    
    function boundsError (value, length, type) {
      if (Math.floor(value) !== value) {
        validateNumber(value, type)
        throw new errors.ERR_OUT_OF_RANGE(type || 'offset', 'an integer', value)
      }
    
      if (length < 0) {
        throw new errors.ERR_BUFFER_OUT_OF_BOUNDS()
      }
    
      throw new errors.ERR_OUT_OF_RANGE(type || 'offset',
                                        `>= ${type ? 1 : 0} and <= ${length}`,
                                        value)
    }
    
    // HELPER FUNCTIONS
    // ================
    
    const INVALID_BASE64_RE = /[^+/0-9A-Za-z-_]/g
    
    function base64clean (str) {
      // Node takes equal signs as end of the Base64 encoding
      str = str.split('=')[0]
      // Node strips out invalid characters like \n and \t from the string, base64-js does not
      str = str.trim().replace(INVALID_BASE64_RE, '')
      // Node converts strings with length < 2 to ''
      if (str.length < 2) return ''
      // Node allows for non-padded base64 strings (missing trailing ===), base64-js does not
      while (str.length % 4 !== 0) {
        str = str + '='
      }
      return str
    }
    
    function utf8ToBytes (string, units) {
      units = units || Infinity
      let codePoint
      const length = string.length
      let leadSurrogate = null
      const bytes = []
    
      for (let i = 0; i < length; ++i) {
        codePoint = string.charCodeAt(i)
    
        // is surrogate component
        if (codePoint > 0xD7FF && codePoint < 0xE000) {
          // last char was a lead
          if (!leadSurrogate) {
            // no lead yet
            if (codePoint > 0xDBFF) {
              // unexpected trail
              if ((units -= 3) > -1) bytes.push(0xEF, 0xBF, 0xBD)
              continue
            } else if (i + 1 === length) {
              // unpaired lead
              if ((units -= 3) > -1) bytes.push(0xEF, 0xBF, 0xBD)
              continue
            }
    
            // valid lead
            leadSurrogate = codePoint
    
            continue
          }
    
          // 2 leads in a row
          if (codePoint < 0xDC00) {
            if ((units -= 3) > -1) bytes.push(0xEF, 0xBF, 0xBD)
            leadSurrogate = codePoint
            continue
          }
    
          // valid surrogate pair
          codePoint = (leadSurrogate - 0xD800 << 10 | codePoint - 0xDC00) + 0x10000
        } else if (leadSurrogate) {
          // valid bmp char, but last char was a lead
          if ((units -= 3) > -1) bytes.push(0xEF, 0xBF, 0xBD)
        }
    
        leadSurrogate = null
    
        // encode utf8
        if (codePoint < 0x80) {
          if ((units -= 1) < 0) break
          bytes.push(codePoint)
        } else if (codePoint < 0x800) {
          if ((units -= 2) < 0) break
          bytes.push(
            codePoint >> 0x6 | 0xC0,
            codePoint & 0x3F | 0x80
          )
        } else if (codePoint < 0x10000) {
          if ((units -= 3) < 0) break
          bytes.push(
            codePoint >> 0xC | 0xE0,
            codePoint >> 0x6 & 0x3F | 0x80,
            codePoint & 0x3F | 0x80
          )
        } else if (codePoint < 0x110000) {
          if ((units -= 4) < 0) break
          bytes.push(
            codePoint >> 0x12 | 0xF0,
            codePoint >> 0xC & 0x3F | 0x80,
            codePoint >> 0x6 & 0x3F | 0x80,
            codePoint & 0x3F | 0x80
          )
        } else {
          throw new Error('Invalid code point')
        }
      }
    
      return bytes
    }
    
    function asciiToBytes (str) {
      const byteArray = []
      for (let i = 0; i < str.length; ++i) {
        // Node's code seems to be doing this and not & 0x7F..
        byteArray.push(str.charCodeAt(i) & 0xFF)
      }
      return byteArray
    }
    
    function utf16leToBytes (str, units) {
      let c, hi, lo
      const byteArray = []
      for (let i = 0; i < str.length; ++i) {
        if ((units -= 2) < 0) break
    
        c = str.charCodeAt(i)
        hi = c >> 8
        lo = c % 256
        byteArray.push(lo)
        byteArray.push(hi)
      }
    
      return byteArray
    }
    
    function base64ToBytes (str) {
      return base64.toByteArray(base64clean(str))
    }
    
    function blitBuffer (src, dst, offset, length) {
      let i
      for (i = 0; i < length; ++i) {
        if ((i + offset >= dst.length) || (i >= src.length)) break
        dst[i + offset] = src[i]
      }
      return i
    }
    
    // ArrayBuffer or Uint8Array objects from other contexts (i.e. iframes) do not pass
    // the `instanceof` check but they should be treated as of that type.
    // See: https://github.com/feross/buffer/issues/166
    function isInstance (obj, type) {
      return obj instanceof type ||
        (obj != null && obj.constructor != null && obj.constructor.name != null &&
          obj.constructor.name === type.name)
    }
    function numberIsNaN (obj) {
      // For IE11 support
      return obj !== obj // eslint-disable-line no-self-compare
    }
    
    // Create lookup table for `toString('hex')`
    // See: https://github.com/feross/buffer/issues/219
    const hexSliceLookupTable = (function () {
      const alphabet = '0123456789abcdef'
      const table = new Array(256)
      for (let i = 0; i < 16; ++i) {
        const i16 = i * 16
        for (let j = 0; j < 16; ++j) {
          table[i16 + j] = alphabet[i] + alphabet[j]
        }
      }
      return table
    })()
    
    // Return not function with Error if BigInt not supported
    function defineBigIntMethod (fn) {
      return typeof BigInt === 'undefined' ? BufferBigIntNotDefined : fn
    }
    
    function BufferBigIntNotDefined () {
      throw new Error('BigInt not supported')
    }
    
  });
  try {
    Object.defineProperty(G, 'Buffer', {
      value: __bufferMod.Buffer || __bufferMod,
      writable: true,
      enumerable: false,
      configurable: true,
    });
  } catch (e) { /* 老引擎忽略 */ }
})(globalThis);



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
    // 宿主端点屏蔽：命中清单的请求不出网，直接按上游 5xx 语义回调。插件
    // 把它当作「该后端失败」并自行回退到其它后端——这是给「只产密文、不
    // 带 ekey」的后端留出的降级通道，不是全局断网开关（只对本次调用生效）。
    var blockedPattern = matchedBlockUrl(state, url);
    if (blockedPattern) {
      recordLog(
        state,
        'warn',
        '端点按宿主策略屏蔽：' + blockedPattern + ' ' + String(url).slice(0, 120)
      );
      var blockedBody = { code: 503, msg: 'endpoint blocked by host' };
      var blockedText = JSON.stringify(blockedBody);
      callbackOnce(null, {
        statusCode: 503,
        status: 503,
        statusMessage: 'Service Unavailable',
        headers: { 'content-type': 'application/json' },
        body: blockedBody,
        raw: blockedText,
        bytes: blockedText.length,
      }, blockedBody);
      return function () {};
    }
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

  function pickMediaString(value) {
    return typeof value === 'string' ? value.trim() : '';
  }

  /* 取流结果兼容对象契约（对齐洛雪桌面端 / XianYu 宿主 getMusicUrl）：
   * 部分订阅源（如墨澜 v2.4 的 QQ 分支）musicUrl 返回的是
   * `{ url, ekey, qmc2_ekey, format, headers }` 对象而不是裸字符串——
   * QMCv2 加密流（.mgg/.mflac）必须连同 ekey 一起交给播放层才能解密，
   * 按裸字符串契约校验会把它判成「无效地址」，整个 QQ 源直接失效。
   * 这里把对象整形为 JSON 字符串返回（宿主 _decodeResult 会解析成 Map），
   * 字段别名与桌面端一致：url/link/playUrl、ekey/qmc2_ekey/qEkey、cek/cencKey。 */
  function normalizeMediaResult(value, action) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) {
      return assertUrl(value, action);
    }
    var url = pickMediaString(value.url) ||
      pickMediaString(value.link) ||
      pickMediaString(value.playUrl);
    if (!looksPlayableUrl(url)) {
      var preview = url ? url.slice(0, 64) : Object.prototype.toString.call(value);
      throw new Error('插件返回的 ' + action + ' 无效：期望 http(s) 可播放地址，实际 ' + preview);
    }
    var out = { url: url.trim() };
    var rawHeaders = value.headers;
    if (rawHeaders && typeof rawHeaders === 'object') {
      var headers = {};
      var hasHeader = false;
      for (var hk in rawHeaders) {
        if (!Object.prototype.hasOwnProperty.call(rawHeaders, hk)) continue;
        var hv = rawHeaders[hk];
        if (hv == null) continue;
        headers[hk] = String(hv);
        hasHeader = true;
      }
      if (hasHeader) out.headers = headers;
    }
    var ekey = pickMediaString(value.ekey) ||
      pickMediaString(value.qmc2_ekey) ||
      pickMediaString(value.qEkey);
    if (ekey) out.ekey = ekey;
    var cek = pickMediaString(value.cek) || pickMediaString(value.cencKey);
    if (cek) out.cek = cek;
    var format = pickMediaString(value.format);
    if (format) out.format = format;
    return JSON.stringify(out);
  }

  function validateResult(action, result) {
    if (action === 'musicUrl') return normalizeMediaResult(result, action);
    if (action === 'pic') return assertUrl(result, action);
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

  // force=true：销毁旧实例后重新装载。用于「直链死链恢复」——脚本
  // 内部的 URL 缓存（如墨澜的 20 分钟缓存）与后端轮换状态都随实例
  // 一起销毁，重载后屏蔽指定后端即可强制换源，而不是拿到同一死链。
  G.__xyLoadLxPlugin = function (id, source, meta, force) {
    var key = String(id);
    if (force === true) states.delete(key);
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

  G.__xyCallLxPlugin = function (id, request, blockUrls) {
    var state = states.get(String(id));
    if (!state) return Promise.reject(new Error('LX 插件尚未初始化'));
    var handler = state.requestHandler;
    if (typeof handler !== 'function') {
      return Promise.reject(new Error('LX 插件未注册 request 处理器'));
    }
    var action = request && request.action ? String(request.action) : '';
    var startedAt = Date.now();
    // 端点屏蔽清单（宿主按需传入，仅影响本次调用）：用于把「只产密文、
    // 不带 ekey」的后端短路掉，逼插件自己回退到明文后端（墨澜 v2.4 的
    // QMCv2 后端返回 .mgg/.mflac 但 ekey 恒为 null，密文无法解密）。
    var blocks = normalizeBlockUrls(blockUrls);
    var previousBlocks = state.blockUrls;
    state.blockUrls = blocks;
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
    }).then(function (value) {
      state.blockUrls = previousBlocks;
      return value;
    }, function (error) {
      state.blockUrls = previousBlocks;
      var message = errorText(error);
      recordLog(state, 'error', action + ' 失败：' + message);
      throw new Error(message);
    });
  };

  function normalizeBlockUrls(input) {
    if (!input) return [];
    var raw = input;
    if (typeof raw === 'string') {
      try { raw = JSON.parse(raw); } catch (e) { raw = [raw]; }
    }
    if (!raw || typeof raw.length !== 'number') return [];
    var out = [];
    for (var i = 0; i < raw.length; i++) {
      var v = raw[i];
      if (typeof v === 'string' && v.trim()) out.push(v.trim());
    }
    return out;
  }

  function matchedBlockUrl(state, url) {
    var blocks = state && state.blockUrls ? state.blockUrls : null;
    if (!blocks || !blocks.length) return '';
    var target = String(url == null ? '' : url);
    for (var i = 0; i < blocks.length; i++) {
      if (target.indexOf(blocks[i]) >= 0) return blocks[i];
    }
    return '';
  }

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
