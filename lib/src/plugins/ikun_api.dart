import 'dart:convert';

import 'package:http/http.dart' as http;

/// 洛雪-IKUN 订阅源的官方取流接口（`POST /app/getUrl`）。
///
/// 背景：IKUN 的播放地址接口已从 `POST /music/url` 迁到官方客户端专用
/// `POST /app/getUrl`，老接口对任何请求一律返回 410「外部接口已停用」。
/// 洛雪 v3 脚本（订阅源里整段字节码 + 自解压 VM，宿主无法改写）仍在调
/// 老通道，因此取流必须在宿主侧直连新接口，脚本只负责搜索/歌单/歌词。
///
/// 实测契约（2026-12，卡密 IKM-…）：
/// - 只接受 HTTPS：`http://c.wwwweb.top/app/getUrl` 返回 404「接口不存在」；
/// - 请求体必须 JSON，`Content-Type: application/json; charset=utf-8`，
///   表单提交报「请求体必须为JSON格式」（400）；
/// - 卡密字段名 `authst`（JSON body），不是 header 里的 X-Api-Key ——
///   同一个卡密放 header 会被判「卡密不存在」（403）；
/// - HTTP 状态恒为 200，业务结果看 body 的 `code`：
///   200 成功 / 403 卡密验证失败 / 410 外部接口已停用（走错入口）/
///   500 不支持的源·参数错误·上游无货 / 400 非 JSON 或缺少卡密 /
///   567 被 EdgeOne WAF 拦截（返回 HTML）；
/// - 成功响应是**扁平结构**（无 data 包裹）：
///   `{code, message, url, quality, ekey, _cacheTTL}`；
///   `ekey` 仅 QQ（tx）有值（704B，QMC 加密流），kuwo/kugou 为空明文；
///   `_cacheTTL` 为该直链的可复用秒数（实测 2500~5400）。
class IkunApiResult {
  const IkunApiResult({
    required this.url,
    required this.platform,
    required this.quality,
    this.ekey = '',
    this.cacheTtlSeconds = 0,
  });

  /// 平台 CDN 直链（音频流量不经过 c.wwwweb.top，支持 Range）。
  final String url;

  /// IKUN 平台名：kugou / kuwo / wyy / qq / apple / migu。
  final String platform;

  /// 服务端实际给出的音质档位（128k/320k/flac/flac24bit/hires/master）。
  final String quality;

  /// QQ QMC 加密流的解密密钥（base64），明文档为空串。
  final String ekey;

  /// 直链可复用秒数；0 表示服务端未下发。
  final int cacheTtlSeconds;

  bool get isEncrypted => ekey.trim().isNotEmpty;
}

/// IKUN 接口业务失败。[isCardRejected]/[isEndpointRetired] 属于「换音质
/// 也没用」的确定性失败，调用方应直接放弃该通道而不是逐档重试。
class IkunApiException implements Exception {
  IkunApiException(
    this.message, {
    this.code = 0,
    this.isCardRejected = false,
    this.isEndpointRetired = false,
  });

  final String message;
  final int code;
  final bool isCardRejected;
  final bool isEndpointRetired;

  @override
  String toString() => 'IKUN音源：$message';
}

class IkunApi {
  /// 官方客户端实际访问的入口（必须 HTTPS）。
  static const String defaultBaseUrl = 'https://c.wwwweb.top';

  /// 官方客户端写死的 appKey：新接口对部分平台要求携带，缺省可能被拒。
  static const String defaultAppKey = '0AND0HD6FE4HY80F';

  /// 卡密前缀（订阅源 URL 的 `key` 参数）：`IKM-xxxxxxx-xxxx…`。
  static const String cardPrefix = 'IKM-';

  /// 新接口支持的音质档位（与项目 quality token 同名）。
  static const Set<String> supportedQualities = <String>{
    '128k',
    '320k',
    'flac',
    'flac24bit',
    'hires',
    'master',
  };

  /// 洛雪 `source` 标识 → IKUN `platform`。
  ///
  /// 新接口只认 platform 字段，传 source/type/src 会报「不支持的源」。
  /// migu/soda/joox/bilibili 在服务端返回 500「不支持的源」，此处仍保留
  /// 映射，让服务端给出明确错误而不是静默跳过。
  static String? mapPlatform(String lxSource) {
    switch (lxSource.trim().toLowerCase()) {
      case 'tx':
      case 'qq':
        return 'qq';
      case 'kw':
      case 'kuwo':
        return 'kuwo';
      case 'kg':
      case 'kugou':
        return 'kugou';
      case 'wy':
      case 'wyy':
      case 'netease':
        return 'wyy';
      case 'mg':
      case 'migu':
        return 'migu';
      case 'apple':
      case 'am':
        return 'apple';
      default:
        return null;
    }
  }

  /// 项目 quality token → IKUN quality。
  ///
  /// IKUN 只提供六档；192k/96k/vinyl/dolby/atmos 等无对应档位返回 null，
  /// 由调用方按缺档处理（回落脚本通道），不做静默降档以免误报音质。
  static String? mapQuality(String quality) {
    final lower = quality.trim().toLowerCase();
    if (supportedQualities.contains(lower)) return lower;
    switch (lower) {
      case '320':
      case 'high':
      case 'hq':
        return '320k';
      case '128':
      case 'standard':
        return '128k';
      case 'lossless':
      case 'sq':
      case 'super':
        return 'flac';
      case 'hi-res':
      case 'hires24':
        return 'hires';
      default:
        return null;
    }
  }

  /// 洛雪 musicInfo → 平台内 musicId。
  ///
  /// 各平台 ID 形态：qq=songmid（`0039MnYb0qxYhV`）、kugou=32 位 hash、
  /// kuwo=数字 rid（洛雪偶带 `MUSIC_` 前缀）、wyy=数字 songId、
  /// apple=adamId、migu=copyrightId。
  static String musicIdOf(String platform, Map<String, dynamic> info) {
    String pick(List<String> keys) {
      for (final key in keys) {
        final value = info[key]?.toString().trim() ?? '';
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    switch (platform) {
      case 'qq':
        return pick(<String>['songmid', 'mid', 'songId', 'id']);
      case 'kugou':
        return pick(<String>['hash', 'songmid', 'id']);
      case 'kuwo':
        return _digitsOnly(pick(<String>['rid', 'musicrid', 'id', 'songmid']));
      case 'wyy':
        return _digitsOnly(pick(<String>['songId', 'songmid', 'id']));
      case 'apple':
        return _digitsOnly(pick(<String>['songId', 'adamId', 'id']));
      case 'migu':
        return pick(<String>['copyrightId', 'songmid', 'id']);
      default:
        return pick(<String>['id']);
    }
  }

  static String _digitsOnly(String raw) {
    final matched = RegExp(r'\d+').allMatches(raw);
    if (matched.isEmpty) return '';
    // kuwo 的 `MUSIC_228908`、wyy 的 `186016` 都取连续数字段（最长者）。
    return matched.map((m) => m.group(0)!).reduce(
      (a, b) => b.length >= a.length ? b : a,
    );
  }

  /// 订阅源 URL 里的卡密：`…/script/lxmusic?key=IKM-…`。
  static String cardFromSourceUrl(String sourceUrl) {
    final uri = Uri.tryParse(sourceUrl.trim());
    if (uri == null) return '';
    for (final key in <String>['key', 'authst', 'card', 'kami', 'cdk']) {
      final value = uri.queryParameters[key]?.trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  /// 把订阅源里出现的 `http://` 入口纠正为官方 HTTPS 入口。
  static String normalizeBase(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return defaultBaseUrl;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return defaultBaseUrl;
    final scheme = uri.scheme.toLowerCase() == 'https' ? 'https' : 'https';
    return '$scheme://${uri.host}';
  }

  /// 调用 `POST /app/getUrl` 取一条可播放直链。
  ///
  /// 业务失败统一抛 [IkunApiException]，由调用方决定回落脚本通道还是
  /// 放弃整个 IKUN 通道。
  static Future<IkunApiResult> resolve({
    required String platform,
    required String musicId,
    required String quality,
    required String card,
    String baseUrl = defaultBaseUrl,
    String appKey = defaultAppKey,
    http.Client? client,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final cardValue = card.trim();
    if (cardValue.isEmpty) {
      throw IkunApiException('未找到卡密（订阅源 URL 缺少 key 参数）');
    }
    final id = musicId.trim();
    if (id.isEmpty) {
      throw IkunApiException('缺少 $platform 平台的歌曲标识');
    }
    final mappedQuality = mapQuality(quality);
    if (mappedQuality == null) {
      throw IkunApiException('音质 $quality 无对应档位');
    }
    final endpoint = '${normalizeBase(baseUrl)}/app/getUrl';
    final payload = <String, dynamic>{
      'platform': platform,
      'musicId': id,
      'quality': mappedQuality,
      'authst': cardValue,
      if (appKey.trim().isNotEmpty) 'appKey': appKey.trim(),
    };

    final http.Client owned = client ?? http.Client();
    try {
      final response = await owned
          .post(
            Uri.parse(endpoint),
            headers: const <String, String>{
              'Content-Type': 'application/json; charset=utf-8',
              'Accept': 'application/json',
              // 官方客户端 UA：服务端按 okhttp 做入口风控。
              'User-Agent': 'okhttp/5.5.1',
            },
            body: jsonEncode(payload),
          )
          .timeout(timeout);
      final rawText = utf8.decode(response.bodyBytes, allowMalformed: true);
      final Map<String, dynamic> body;
      try {
        final decoded = jsonDecode(rawText);
        if (decoded is! Map) {
          throw const FormatException('响应不是 JSON 对象');
        }
        body = Map<String, dynamic>.from(decoded);
      } catch (_) {
        // 567 由 EdgeOne WAF 直接返回 HTML 错误页。
        final waf = rawText.contains('EdgeOne') ||
            rawText.toLowerCase().contains('<html');
        throw IkunApiException(
          waf
              ? '被服务端 WAF 拦截（HTTP ${response.statusCode}）'
              : '响应非 JSON（HTTP ${response.statusCode}，'
                  '${response.bodyBytes.length}B）',
          code: response.statusCode,
        );
      }

      final code = body['code'] is num ? (body['code'] as num).toInt() : 0;
      final message = body['message']?.toString().trim() ?? '';
      if (code != 200) {
        final isCard = code == 403 ||
            message.contains('卡密') ||
            message.contains('authst');
        final isRetired = code == 410 || message.contains('外部接口已停用');
        throw IkunApiException(
          message.isEmpty ? 'code=$code' : '$message（code=$code）',
          code: code,
          isCardRejected: isCard,
          isEndpointRetired: isRetired,
        );
      }

      // 成功响应为扁平结构；兼容个别平台把 url 包在 data 里的返回。
      final data = body['data'] is Map
          ? Map<String, dynamic>.from(body['data'] as Map)
          : const <String, dynamic>{};
      final url = (body['url'] ?? data['url'])?.toString().trim() ?? '';
      if (url.isEmpty) {
        throw IkunApiException(
          message.isEmpty ? '直链为空' : '直链为空（$message）',
          code: code,
        );
      }
      final ttl = body['_cacheTTL'] ?? data['_cacheTTL'];
      return IkunApiResult(
        url: url,
        platform: platform,
        quality: (body['quality'] ?? data['quality'])?.toString().trim() ??
            mappedQuality,
        ekey: (body['ekey'] ?? data['ekey'])?.toString().trim() ?? '',
        cacheTtlSeconds: ttl is num ? ttl.toInt() : 0,
      );
    } on IkunApiException {
      rethrow;
    } catch (error) {
      throw IkunApiException(error.toString());
    } finally {
      if (client == null) owned.close();
    }
  }
}

/// 单个 IKUN 洛雪音源的取流通道（宿主直连新接口，失败回落脚本）。
///
/// 只在识别出「洛雪-IKUN 订阅源」时创建：[sourceUrl] 指向 IKUN 分发域
/// （默认 `*.wwwweb.top` 的 `/script/lxmusic`），卡密取自该 URL 的
/// `key` 参数，因此用户安装订阅时的地址就是唯一配置来源，无需另填卡密。
class IkunLxChannel {
  IkunLxChannel._({
    required this.baseUrl,
    required this.card,
    required this.platform,
    required this.musicId,
  });

  /// IKUN 分发域后缀（订阅源与官方接口同域）。
  static const List<String> sourceHostSuffixes = <String>[
    'wwwweb.top',
  ];

  final String baseUrl;
  final String card;
  final String platform;
  final String musicId;

  /// 卡密被拒 / 入口停用 / 平台不支持：本次解析不再尝试该通道。
  bool _exhausted = false;
  bool get exhausted => _exhausted;

  /// 直链缓存：`平台|musicId|音质` → (result, 过期时刻)。服务端
  /// `_cacheTTL` 内直链可直接复用，避免同一首歌升降档来回取流时重复打
  /// 接口；跨通道实例共享，通道按歌曲重建也不会丢缓存。
  static final Map<String, _IkunCachedUrl> _urlCache =
      <String, _IkunCachedUrl>{};

  /// 缓存条目上限：超出即整体清空（直链 TTL 只有几分钟，粗粒度回收足够）。
  static const int _urlCacheLimit = 256;

  /// 已通过可播性探测的直链：同一链接换档/重试时不再重复探测。
  static final Set<String> _playableLinks = <String>{};

  String get _cacheKey => '$platform|$musicId';

  /// 识别 IKUN 洛雪音源并构造通道；非 IKUN 源或缺少必要信息时返回 null。
  ///
  /// [userVariables] 用于兜底：订阅 URL 不带卡密时，用户可能把卡密填在
  /// 插件变量里（键名 key / authst / card / kami）。
  static IkunLxChannel? detect({
    required String sourceUrl,
    required String lxSource,
    required Map<String, dynamic> songInfo,
    Map<String, String> userVariables = const <String, String>{},
  }) {
    final resolved = _resolveSource(sourceUrl, userVariables);
    if (resolved == null) return null;
    final platform = IkunApi.mapPlatform(lxSource);
    if (platform == null) return null;
    final musicId = IkunApi.musicIdOf(platform, songInfo);
    if (musicId.isEmpty) return null;
    return IkunLxChannel._(
      baseUrl: resolved.baseUrl,
      card: resolved.card,
      platform: platform,
      musicId: musicId,
    );
  }

  static _IkunSource? _resolveSource(
    String sourceUrl,
    Map<String, String> userVariables,
  ) {
    final trimmed = sourceUrl.trim();
    if (trimmed.isNotEmpty) {
      final uri = Uri.tryParse(trimmed);
      final host = uri?.host.toLowerCase() ?? '';
      final isIkunHost = sourceHostSuffixes.any(
        (suffix) => host == suffix || host.endsWith('.$suffix'),
      );
      final looksLikeIkunScript =
          (uri?.path.toLowerCase().contains('/script/lxmusic') ?? false) ||
              trimmed.contains(IkunApi.cardPrefix);
      if (isIkunHost && looksLikeIkunScript) {
        final card = IkunApi.cardFromSourceUrl(trimmed);
        if (card.isNotEmpty) {
          return _IkunSource(
            baseUrl: IkunApi.normalizeBase(trimmed),
            card: card,
          );
        }
      }
    }
    for (final key in <String>['key', 'authst', 'card', 'kami', 'cdk']) {
      final value = userVariables[key]?.trim() ?? '';
      if (value.startsWith(IkunApi.cardPrefix)) {
        return _IkunSource(
          baseUrl: IkunApi.defaultBaseUrl,
          card: value,
        );
      }
    }
    return null;
  }

  /// 该音质是否有对应档位（无对应档位时直接返回 null，消耗 0 次请求）。
  bool supportsQuality(String quality) => IkunApi.mapQuality(quality) != null;

  /// 取直链；命中本地缓存直接复用。该档无对应档位时返回 null。
  Future<IkunApiResult?> fetch(String quality) async {
    if (_exhausted) return null;
    final key = quality.trim();
    final cacheKey = '$_cacheKey|$key';
    final cached = _urlCache[cacheKey];
    if (cached != null) {
      if (cached.isFresh) return cached.result;
      _urlCache.remove(cacheKey);
    }
    if (!supportsQuality(key)) return null;
    try {
      final result = await IkunApi.resolve(
        platform: platform,
        musicId: musicId,
        quality: key,
        card: card,
        baseUrl: baseUrl,
      );
      if (result.cacheTtlSeconds > 0) {
        if (_urlCache.length >= _urlCacheLimit) _urlCache.clear();
        _urlCache[cacheKey] = _IkunCachedUrl(
          result,
          DateTime.now().add(Duration(seconds: result.cacheTtlSeconds)),
        );
      }
      return result;
    } on IkunApiException catch (error) {
      if (error.isCardRejected || error.isEndpointRetired) {
        _exhausted = true;
      }
      rethrow;
    }
  }

  /// 明文直链的可播性探测（0-15 字节 Range）。
  ///
  /// 必需：服务端对无货的高档位仍会返回 `code=200` 与直链，但链接实际
  /// 指向 CDN 的 404（实测 QQ flac24bit 返回 quality=hires、HTTP 404、
  /// 正文是 JSON 错误页），不探测就会把死链甩给播放器，用户看到的是
  /// 「加载中 → 失败」而不是透明降档。
  Future<bool> probePlayable(IkunApiResult result) async {
    // 加密流（QQ QMC）首字节是密文头，明文规则判不了；解密由回环代理在
    // 拉流时完成，可播性交给播放器。
    if (result.isEncrypted) return true;
    if (_playableLinks.contains(result.url)) return true;
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(result.url))
        ..headers['Range'] = 'bytes=0-15'
        ..headers['User-Agent'] = 'okhttp/5.5.1';
      final response =
          await client.send(request).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200 && response.statusCode != 206) {
        return false;
      }
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (type.contains('json') || type.contains('html')) return false;
      final head = await response.stream
          .expand((chunk) => chunk)
          .take(1)
          .toList()
          .timeout(const Duration(seconds: 8));
      // 上游把错误信息塞进 200 的 JSON 页时首字节是 `{`。
      if (head.isEmpty || head.first == 0x7b) return false;
      if (_playableLinks.length >= _urlCacheLimit) _playableLinks.clear();
      _playableLinks.add(result.url);
      return true;
    } catch (_) {
      // 探测自身失败（超时/连接抖动）不作为「不可播」证据，交给播放器。
      return true;
    } finally {
      client.close();
    }
  }

  /// 探测该档是否可解析（供音质选择器使用）；任何失败都视为不可用。
  Future<bool> probe(String quality) async {
    try {
      final result = await fetch(quality);
      if (result == null || !result.url.startsWith('http')) return false;
      // 探测也要过关可播性：服务端对无货档位会给出 404 死链，若只看
      // 「有返回」就会把死链档位摆进音质选择器。
      return await probePlayable(result);
    } catch (_) {
      return false;
    }
  }
}

class _IkunSource {
  const _IkunSource({required this.baseUrl, required this.card});
  final String baseUrl;
  final String card;
}

class _IkunCachedUrl {
  const _IkunCachedUrl(this.result, this.expiresAt);
  final IkunApiResult result;
  final DateTime expiresAt;
  bool get isFresh => DateTime.now().isBefore(expiresAt);
}
