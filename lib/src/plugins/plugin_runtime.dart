import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:quickjs_engine/quickjs_engine.dart';
import 'package:quickjs_engine/extensions/xhr.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../player/download_quality.dart' show bilibiliOriginalAudioQuality;
import '../core/db_path.dart';
import '../logging/app_log_store.dart';
import '../rust/api.dart';
import '../player/lx_lyrics_builder.dart';
import 'bilibili_pro_credentials.dart';
import 'ikun_api.dart';
import 'lx_playlist_import.dart';
import 'plugin_metadata.dart';
import 'qq_source_api.dart';
import 'qrc_decrypt.dart';

/// 有限并发地执行 [task]，结果按 [items] 的输入顺序返回。
///
/// 搜索并发数（searchConcurrency 1~5）的共享实现：同时最多 [concurrency]
/// 个任务在跑，一个任务失败不影响其他任务（由调用方捕获处理）。
/// [concurrency] 会被收敛到 1..items.length，空列表直接返回空。
Future<List<R>> runWithConcurrency<T, R>(
  List<T> items,
  int concurrency,
  Future<R> Function(T item) task,
) async {
  if (items.isEmpty) return const [];
  final results = List<R?>.filled(items.length, null);
  var next = 0;
  Future<void> worker() async {
    while (true) {
      final index = next++;
      if (index >= items.length) return;
      results[index] = await task(items[index]);
    }
  }

  await Future.wait(
    List.generate(concurrency.clamp(1, items.length), (_) => worker()),
  );
  return [for (final result in results) result as R];
}

class EnabledMusicPlugin {
  const EnabledMusicPlugin({
    required this.id,
    required this.name,
    required this.path,
    this.isLx = false,
    this.lxSources = const [],
    this.isBakaV2 = false,
    this.isAnimemusic = false,
    this.animemusicApi = '',
    this.animemusicApiKey = '',
    this.animemusicActApi = false,
    this.animemusicPlatform = 'wy',
    this.animemusicQualities = const ['128k', '192k', '320k', 'flac'],
    this.userVariables = const {},
    this.sourceUrl = '',
    this.sourceLabel,
    this.availableMethods = const [],
  });

  final String id;
  final String name;
  final String path;
  final bool isLx;
  final List<String> lxSources;

  /// Baka provider **v2** 契约（`{manifest, handlers}`，handler 按
  /// `(request, sdk)` 直接声明或经 `createProvider` 工厂）：由
  /// [PluginMetadata.isBakaV2] 内容识别，运行时走专用适配层
  /// （assets/baka_v2_adapter.js）。旧 BakaMusic V1 契约已移除，
  /// BakaMusic 分栏只承载 v2 插件。
  final bool isBakaV2;

  /// animemusic/1 自有格式插件：CommonJS Node 模块，QuickJS 无法直接
  /// 执行（没有 http/https/zlib 内置模块），宿主按其 REST 契约直连。
  final bool isAnimemusic;

  /// 从插件 META 提取的后端接口地址（可被用户变量 api 覆盖）。
  final String animemusicApi;

  /// 从脚本 `const API_KEY` 提取的网关密钥（惜梦 CIT v2 等 act 风格
  /// 网关要求 `?key=cit_xxx` 鉴权；path 风格网关为空）。
  final String animemusicApiKey;

  /// 后端为 act 风格网关（`?act=search&key=…`，惜梦 CIT v2）：
  /// 路由与参数名与 path 风格不同，由 [_callAnimemusicApi] 统一映射。
  final bool animemusicActApi;

  /// 后端音源平台（wy/kg/…）。
  final String animemusicPlatform;

  /// META.qualities 声明的音质档位。
  final List<String> animemusicQualities;

  /// 用户在插件管理中填写的用户变量值，加载插件时注入 env。
  final Map<String, String> userVariables;

  /// 插件的订阅来源地址（安装/更新时记录），供音源分类按 URL 前缀
  /// 识别（Baka / 惜梦 / MusicFree）。
  final String sourceUrl;

  /// 多租户订阅源标识（IKUN / 聆澜…）。BakaMusic 的多租户订阅按
  /// `?source=` 对同一插件发放不同授权的脚本，名称相同、内容不同，换源
  /// 列表需要据此区分展示（同名音源各带一个来源标签）。
  final String? sourceLabel;

  /// 静态扫描出的 MusicFree 契约方法名（见 PluginMetadata.availableMethods）。
  /// 空集合表示未识别（压缩/混淆插件），此时不做方法门控。
  final List<String> availableMethods;

  /// 插件是否可能实现了 [method]（参照 XianYu 的 `_availableMethods`）。
  /// 未识别方法集合时一律返回 true，保持「尝试调用并靠异常兜底」；
  /// 识别出集合后，缺失的方法由调用方直接走回退链，省下无谓的跨
  /// isolate 调用与错误日志。仅对 MusicFree 族插件有意义。
  bool mayHaveMethod(String method) =>
      availableMethods.isEmpty || availableMethods.contains(method);

  /// 插件契约（分类与格式标签的唯一依据，见 [PluginContract]）。
  /// 只由内容识别出的标记决定，不读插件显示名/备注/作者名。
  PluginContract get contract => pluginContractOf(
    isLx: isLx,
    isBakaV2: isBakaV2,
    isAnimemusic: isAnimemusic,
  );

  /// 分类归属标识（`lx` / `baka` / `animemusic` / `musicfree`）。
  String get kindKey => contract.kindKey;
}

class PluginSearchSong {
  const PluginSearchSong({
    required this.pluginId,
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.coverUrl,
    required this.rawData,
    this.platform = '',
  });

  final String pluginId;
  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String coverUrl;
  final Map<String, dynamic> rawData;

  /// 展示用平台名（洛雪/animemusic 等「单插件多平台」源的子平台，
  /// 如「酷我」「B站」）；单平台插件为空（Tab 已显示插件名，不重复）。
  final String platform;
}

/// 插件分类搜索结果（歌手或专辑）。
///
/// MusicFree 插件可以直接返回 artist/album 搜索结果；LX 的分类结果由
/// 落雪搜索接口提供。点击分类结果后，MusicFree 优先调用详情接口获取作品。
class PluginCatalogResult {
  const PluginCatalogResult({
    required this.pluginId,
    required this.id,
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.rawData,
  });

  final String pluginId;
  final String id;
  final String title;
  final String subtitle;
  final String coverUrl;
  final Map<String, dynamic> rawData;
}

typedef BilibiliArtistProfile = ({String name, int? posts, String bio});
typedef BilibiliArtistPublicStats = ({String avatar, int? followers});

typedef BilibiliCollection = ({
  bool isSeries,
  String id,
  String title,
  String cover,
  String description,
  int? count,
});

class BilibiliRecognizedSong {
  const BilibiliRecognizedSong({
    required this.title,
    required this.artist,
    required this.coverUrl,
  });

  final String title;
  final String artist;
  final String coverUrl;

  String get searchQuery => artist.isEmpty ? title : '$title $artist';
}

class PluginPlaylistImport {
  const PluginPlaylistImport({
    required this.name,
    required this.coverUrl,
    required this.songs,
  });

  final String name;
  final String coverUrl;
  final List<PluginSearchSong> songs;
}

/// Baka QQ 音乐插件的每日推荐结果（getDailyRecommendations）。
///
/// [state] 语义与插件脚本一致：unconfigured（未填用户 ID）/
/// login_required（ID 失效）/ blocked（风控）/ updating（歌单生成中）/
/// error（拉取失败）/ ready（可用）。ready 时 [sheetItem] 为今日歌单
/// 元数据，宿主可交给歌单导入链路加载歌曲。
class DailyRecommendationResult {
  const DailyRecommendationResult({
    required this.state,
    this.title = '',
    this.accountName = '',
    this.connectUrl = '',
    this.date,
    this.refreshAt,
    this.sheetItem,
  });

  final String state;
  final String title;
  final String accountName;
  final String connectUrl;
  final String? date;
  final num? refreshAt;
  final Map<String, dynamic>? sheetItem;

  bool get isReady => state == 'ready' && sheetItem != null;
}

class PluginMediaSource {
  const PluginMediaSource({
    required this.url,
    this.headers = const {},
    this.lyrics = '',
    this.ekey,
    this.cek,
  });
  final String url;
  final Map<String, String> headers;
  final String lyrics;

  /// QQ 音乐 QMC ekey（base64）：MusicFree 插件（L1/L2）的 getMediaSource
  /// 返回 *.mflac 加密流时携带；由回环代理边拉边解密（qmc_crypto.dart）。
  final String? ekey;

  /// v2 契约的 CENC 内容密钥（16 字节内容密钥按 32 位小写 hex 表示，
  /// 不带 0x 前缀）：上游给出 m4a 系加密流（media.prepare/resolve 返回
  /// 顶层 cek）时由适配层透传。播放主链路目前按 QMC（ekey）逐块解密，
  /// cek 在此保留完整通道，避免插件层已经拿到密钥却在跨 isolate 或
  /// 结果整形时被丢掉。
  final String? cek;
}

/// 播放源缓存的条目：inFlight 非空表示解析正在进行（并发调用直接
/// 复用同一 Future）；source 非空表示解析完成（TTL 内直接返回）。
class _MediaSourceCacheEntry {
  _MediaSourceCacheEntry(this.cachedAt);
  DateTime cachedAt;
  Future<PluginMediaSource>? inFlight;
  PluginMediaSource? source;

  /// 该条目的直链被真正提交给播放器（setUrl 成功）的时刻。
  ///
  /// 用于区分两种复用语义：
  /// - 未消费（预取结果，还没播）：URL 刚解析出来，可以直接复用；
  /// - 已消费：URL 已经被用来拉过一次流，之后每过一分钟都更接近
  ///   CDN 签名失效边界。
  DateTime? consumedAt;
}

/// Bilibili 视频流地址。DASH 视频通常需要 Referer 才能在 Android 播放器中
/// 正常打开，因此地址和请求头一起返回给详情页。
class PluginVideoSource {
  const PluginVideoSource({
    required this.url,
    this.backupUrls = const [],
    this.headers = const {},
    this.mimeType = 'video/mp4',
    this.selectedQuality,
    this.availableQualities = const [],
  });

  final String url;
  final List<String> backupUrls;
  final Map<String, String> headers;
  final String mimeType;

  /// 插件实际选中的画质 key（如 baka 系返回的 "1080p"）。
  /// 请求「最高档」时插件会回落到可用档位，此字段即回落后的真实档位。
  final String? selectedQuality;

  /// 插件返回的可用画质 key 列表（如 ["360p","720p","1080p"]），
  /// 供 MV 播放页的画质选择入口动态展示；插件未提供时为空。
  final List<String> availableQualities;
}

String pluginSongPath(EnabledMusicPlugin plugin, PluginSearchSong song) {
  final explicit = song.rawData['_sourcePath']?.toString().trim() ?? '';
  if (explicit.isNotEmpty) return explicit;
  return 'plugin://${Uri.encodeComponent(plugin.id)}/'
      '${Uri.encodeComponent(song.id)}';
}

bool hasBilibiliOriginalAudio({
  String? pluginId,
  Map<String, dynamic>? rawData,
}) {
  if (rawData?['quality'] == bilibiliOriginalAudioQuality) return true;
  final lx = rawData?['lx'];
  final raw = rawData?['rawData'];
  final marker = RegExp(r'bilibili|哔哩|b站|^bili$', caseSensitive: false);
  return [
    pluginId,
    rawData?['platform'],
    rawData?['source'],
    if (lx is Map) lx['source'],
    if (raw is Map) raw['platform'],
  ].whereType<String>().any(marker.hasMatch);
}

List<String> pluginQualityCandidates(String? preferredQuality) => <String>{
  if (preferredQuality?.trim().isNotEmpty == true) preferredQuality!.trim(),
  '320k',
  'high',
  'flac',
  'lossless',
  '128k',
  'standard',
  'super',
}.toList();

/// 音质探测单次结果：qualities 供选择器展示（已与历史探测并集），
/// complete=false 表示本轮探测被起播解析让位/熔断中断，结论不完整——
/// 调用方不得把不完整结果常驻缓存，也不得用它覆盖完整探测结果。
typedef _QualityProbeOutcome = ({List<String> qualities, bool complete});

/// 音质档位的展示标签（设置页、播放页音质选择器共用）。
/// 档位集合对齐 MusicFree：96k / 128k / 192k / 320k / flac / flac24bit /
/// hires / vinyl / dts / dolby / atmos / atmos_plus / atmos_pro / master，
/// 另兼容插件侧仍会返回的 lossless / sq / ape / wav / hi-res / standard /
/// high 等别名。dts 与 atmos_pro 是 Baka[T] 插件声明的档位（QQ 的
/// galaxy916 空间音频、各平台 DTS:X），此前未登记导致显示原始代号。
/// 注意同组别名（如 flac / lossless / sq）必须映射到同一标签，播放页
/// 依赖标签去重；dolby 与 atmos 是两档不同音质，标签必须可区分。
String qualityDisplayLabel(String quality) {
  final lower = quality.trim().toLowerCase();
  if (lower == bilibiliOriginalAudioQuality) return '视频原声';
  // low/super 是 one 系（moro.cn.mt）等插件使用的 MusicFree 语义档：
  // low ≈ 96k 及以下，super 在 high 之上（多对应无损）。
  if (lower == 'low') return '低清 96k';
  if (lower == '96k') return '低清 96k';
  if (lower == '128k' || lower == 'standard') return '标准 128k';
  if (lower == '192k') return '较高 192k';
  if (lower == '320k' || lower == 'high') return '高品质 320k';
  if (lower == 'flac' || lower == 'lossless' || lower == 'sq' || lower == 'super') {
    return '无损 FLAC';
  }
  if (lower == 'flac24bit') return '无损 FLAC Hires';
  if (lower == 'hires' || lower == 'hi-res' || lower.contains('24bit')) {
    return 'Hi-Res 无损';
  }
  if (lower == 'vinyl') return '黑胶转录';
  // 空间音频五档：菜单里带「空间音质」前缀标记分组（对齐 BakaMusic），
  // master 恒为最高档（qualityTierRank 12 > atmos_pro 11）。
  if (lower == 'atmos_pro') return '空间音质 Pro';
  if (lower == 'atmos_plus') return '空间音质 Plus';
  if (lower == 'atmos') return '空间音质 Atmos';
  if (lower == 'dolby') return '空间音质 Dolby';
  if (lower == 'dts' || lower == 'dtshd') return '空间音质 DTS:X';
  if (lower.contains('master')) return '超清母带';
  if (lower == 'ape') return 'APE 无损';
  if (lower == 'wav') return 'WAV 无损';
  return quality;
}

/// 音质档位排序权重（低 → 高），播放页/下载弹窗按此排序展示，
/// 与设置页“在线默认音质”的档位顺序保持一致。未知档位排在最后。
int qualityTierRank(String quality) {
  final lower = quality.trim().toLowerCase();
  const ranks = <String, int>{
    'low': 0,
    '96k': 0,
    '128k': 1,
    'standard': 1,
    '192k': 2,
    '320k': 3,
    'high': 3,
    'flac': 4,
    'lossless': 4,
    'sq': 4,
    'super': 4,
    'ape': 4,
    'wav': 4,
    'flac24bit': 5,
    'hires': 6,
    'hi-res': 6,
    'dts': 7,
    'dtshd': 7,
    'vinyl': 7,
    'dolby': 8,
    'atmos': 9,
    'atmos_plus': 10,
    'atmos_pro': 11,
    'master': 12,
  };
  if (ranks.containsKey(lower)) return ranks[lower]!;
  if (lower.contains('master')) return 12;
  if (lower.contains('24bit')) return 5;
  return 13;
}

const _qualityDiscoveryFallback = [
  '128k',
  '192k',
  '320k',
  'flac',
  'lossless',
  'hires',
  'hi-res',
  'master',
  'sq',
  'ape',
  'wav',
  'dts',
  'dolby',
  'atmos',
  'atmos_plus',
  'atmos_pro',
];

/// 同步读取插件歌曲快照中声明的音质标识（公开包装）。
/// 供下载弹窗秒开时先填充音质列表，无需等待插件逐档联网探测。
List<String> declaredQualityTokens(dynamic value) =>
    _qualityTokensFromRaw(value);

/// 读取插件歌曲快照中声明的音质体积（token → 字节）。LX 歌曲的
/// types/lx_types 在 Rust 搜索阶段就带 QQ 各档位真实体积（size_formate
/// 产物，如 "2.9MB"）；选择器/下载弹窗直接展示，不再逐档联网探测。
Map<String, String> declaredQualitySizes(dynamic value) {
  final result = <String, String>{};
  void put(dynamic token, dynamic size) {
    final key = token?.toString().trim() ?? '';
    final text = size?.toString().trim() ?? '';
    if (key.isEmpty || text.isEmpty) return;
    result.putIfAbsent(key, () => text);
  }

  void visit(dynamic node) {
    if (node is List) {
      for (final entry in node) {
        visit(entry);
      }
      return;
    }
    if (node is! Map) return;
    for (final entry in node.entries) {
      final key = entry.key.toString().toLowerCase();
      final v = entry.value;
      if (key == 'lx_types' || key == '_types') {
        if (v is Map) {
          for (final e in v.entries) {
            if (e.value is Map) {
              put(e.key, (e.value as Map)['size']);
            } else {
              put(e.key, e.value);
            }
          }
        }
      } else if (key == 'types') {
        if (v is List) {
          for (final e in v) {
            if (e is Map) put(e['type'] ?? e['quality_type'], e['size']);
          }
        }
      } else if (v is Map || v is List) {
        visit(v);
      }
    }
  }

  visit(value);
  return result;
}

/// 解析 Rust size_formate 产物（"845B" / "12.3KB" / "2.9MB" / "1.2GB"）
/// 回字节数；无法识别返回 null。
int? parseLxDeclaredSize(String text) {
  final match = RegExp(r'^([\d.]+)\s*(B|KB|MB|GB)$', caseSensitive: false)
      .firstMatch(text.trim());
  if (match == null) return null;
  final value = double.tryParse(match.group(1) ?? '');
  if (value == null) return null;
  switch ((match.group(2) ?? 'B').toUpperCase()) {
    case 'KB':
      return (value * 1024).round();
    case 'MB':
      return (value * 1024 * 1024).round();
    case 'GB':
      return (value * 1024 * 1024 * 1024).round();
    default:
      return value.round();
  }
}

/// 从插件歌曲快照中提取插件声明的音质标识。不同 MusicFree/LX 插件
/// 使用的字段并不统一，因此这里兼容 qualities、formats、_types 等常见
/// 结构，同时保留插件自己的 token（例如 master、hires、24bit）。
List<String> _qualityTokensFromRaw(dynamic value) {
  final result = <String>{};
  const containerKeys = {
    'qualities',
    'quality',
    'formats',
    'format',
    'availablequalities',
    'qualityoptions',
    'audioqualities',
    'types',
    '_types',
    'lx_types',
  };
  const qualityKeyPattern =
      r'^(?:size|bitrate|quality|format|type)[_\-]?(\d+|flac|lossless|ape|wav|master|hires|hi-res|dolby|atmos).*$';

  void add(dynamic token) {
    final text = token?.toString().trim() ?? '';
    if (text.isEmpty || text.length > 40) return;
    if (RegExp(r'^(?:https?|https?)://', caseSensitive: false).hasMatch(text)) {
      return;
    }
    result.add(text);
  }

  void visit(dynamic node, {bool collect = false}) {
    if (node is List) {
      for (final item in node) {
        visit(item, collect: collect);
      }
      return;
    }
    if (node is! Map) {
      if (collect && (node is String || node is num)) add(node);
      return;
    }
    if (collect) {
      add(
        node['quality'] ??
            node['format'] ??
            node['type'] ??
            node['code'] ??
            node['value'] ??
            node['id'],
      );
    }
    for (final entry in node.entries) {
      final key = entry.key.toString();
      final lower = key.toLowerCase().replaceAll('-', '').replaceAll('_', '');
      final value = entry.value;
      if (containerKeys.contains(lower)) {
        if (value is Map) {
          for (final child in value.entries) {
            add(child.key);
            final childValue = child.value;
            if (childValue is Map) {
              add(
                childValue['quality'] ??
                    childValue['format'] ??
                    childValue['type'] ??
                    childValue['code'] ??
                    childValue['value'] ??
                    childValue['id'],
              );
            } else if (childValue is String &&
                !RegExp(
                  r'^https?://',
                  caseSensitive: false,
                ).hasMatch(childValue)) {
              add(childValue);
            }
          }
        } else {
          visit(value, collect: true);
        }
      }
      final match = RegExp(
        qualityKeyPattern,
        caseSensitive: false,
      ).firstMatch(key);
      if (match != null) {
        final suffix = match.group(1) ?? '';
        add(
          suffix == '128' || suffix == '192' || suffix == '320'
              ? '${suffix}k'
              : suffix,
        );
      }
      if (value is Map || value is List) visit(value, collect: false);
    }
  }

  visit(value);
  return result.toList();
}

/// 读取插件管理页记录的插件下载源 URL（id → 安装时的下载地址）。
Map<String, String> _readPluginSourceUrls(
  SharedPreferences prefs,
  String key,
) {
  final raw = prefs.getString(key);
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return {
      for (final entry in decoded.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  } catch (_) {
    return const {};
  }
}

/// animemusic 分发端点生成的插件 META.api 与脚本下载地址同主机但指向
/// 默认端口（80），而后端实际运行在订阅源端口上（如 animemusic 的
/// 19844）。对照插件的下载源 URL：同主机、api 未带显式端口、源 URL
/// 带端口时，把 api 端口改写成源端口。
String _rewriteAnimemusicApiPort(String api, String sourceUrl) {
  if (api.isEmpty || sourceUrl.isEmpty) return api;
  final apiUri = Uri.tryParse(api);
  final sourceUri = Uri.tryParse(sourceUrl);
  if (apiUri == null || sourceUri == null) return api;
  if (!apiUri.hasScheme ||
      apiUri.host.isEmpty ||
      apiUri.host != sourceUri.host) {
    return api;
  }
  final apiDefaultPort = !apiUri.hasPort || apiUri.port == 80;
  if (!apiDefaultPort || !sourceUri.hasPort || sourceUri.port == 80) {
    return api;
  }
  return apiUri.replace(port: sourceUri.port).toString();
}

const builtInBilibiliPluginAsset = 'assets/plugins/bilibili-pro.js';
const builtInBilibiliEnabledKey = 'mobileBuiltInBilibiliEnabledV1';

final builtInBilibiliMetadataProvider = FutureProvider<PluginMetadata>(
  (ref) async => PluginMetadata.parse(
    await rootBundle.loadString(builtInBilibiliPluginAsset),
  ),
);

Future<List<EnabledMusicPlugin>> loadEnabledMusicPlugins(Ref ref) async {
  const enabledKey = 'mobileEnabledPlugins';
  const sourceUrlsKey = 'mobilePluginSourceUrlsV1';
  final dataDir = await ref.read(appDataDirProvider.future);
  final directory = Directory(p.join(dataDir, 'plugins'));
  final prefs = await SharedPreferences.getInstance();
  final enabled = (prefs.getStringList(enabledKey) ?? const []).toSet()
    ..remove(bilibiliProPluginId);
  final builtIn = prefs.getBool(builtInBilibiliEnabledKey) != false
      ? await ref.read(builtInBilibiliMetadataProvider.future)
      : null;
  var bilibiliCredentials = const <String, String>{};
  if (builtIn != null) {
    try {
      bilibiliCredentials = await readBilibiliProCredentials();
    } catch (_) {
      // 安全存储不可用时仍可以匿名使用公开功能。
    }
  }
  final savedVariables = readPluginUserVariables(prefs);
  final sourceUrls = _readPluginSourceUrls(prefs, sourceUrlsKey);
  final displayNames = readPluginDisplayNames(prefs);
  final sourceLabels = readPluginSourceLabels(prefs);
  final orderedIds = prefs.getStringList(pluginOrderKey) ?? const [];
  // 解析（同步 IO + 多条正则全文扫描）整体移入后台 isolate：导入/切换插件
  // 后 invalidate 触发全量重载时，主线程不再执行同步正则解析，避免阻塞 UI
  // 帧导致偶发卡顿（根因：脚本越大、启用插件越多，单次加载同步耗时越长）。
  final maps = await _loadEnabledMusicPluginsInIsolate(
    directoryPath: directory.path,
    enabledIds: enabled.toList(),
    savedVariables: savedVariables,
    sourceUrls: sourceUrls,
    displayNames: displayNames,
    sourceLabels: sourceLabels,
    orderedIds: orderedIds,
  );
  return [
    if (builtIn != null)
      EnabledMusicPlugin(
        id: bilibiliProPluginId,
        name: builtIn.name ?? '哔哩哔哩Pro',
        path: builtInBilibiliPluginAsset,
        userVariables: bilibiliCredentials,
        availableMethods: builtIn.availableMethods,
      ),
    for (final m in maps)
      EnabledMusicPlugin(
        id: m['id']! as String,
        name: m['name']! as String,
        path: m['path']! as String,
        isLx: m['isLx']! as bool,
        lxSources: (m['lxSources'] as List).cast<String>(),
        isBakaV2: m['isBakaV2'] as bool? ?? false,
        isAnimemusic: m['isAnimemusic']! as bool,
        sourceLabel: m['sourceLabel'] as String?,
        animemusicApi: m['animemusicApi']! as String,
        animemusicApiKey: m['animemusicApiKey'] as String? ?? '',
        animemusicActApi: m['animemusicActApi'] as bool? ?? false,
        animemusicPlatform: m['animemusicPlatform']! as String,
        animemusicQualities: (m['animemusicQualities'] as List).cast<String>(),
        userVariables: (m['userVariables'] as Map).cast<String, String>(),
        sourceUrl: m['sourceUrl']! as String,
        availableMethods: (m['availableMethods'] as List).cast<String>(),
      ),
  ];
}

/// 在后台 isolate 中完成启用插件的「读取 + 分类正则扫描 + 元信息解析」，
/// 返回可 send 的 Map 列表（主 isolate 据此重建 [EnabledMusicPlugin]）。
/// 与原实现行为一致：仅把同步 CPU 密集段移出主 isolate。
Future<List<Map<String, Object?>>> _loadEnabledMusicPluginsInIsolate({
  required String directoryPath,
  required List<String> enabledIds,
  required Map<String, Map<String, String>> savedVariables,
  required Map<String, String> sourceUrls,
  required Map<String, String> displayNames,
  required Map<String, String> sourceLabels,
  required List<String> orderedIds,
}) {
  return Isolate.run(() {
    final directory = Directory(directoryPath);
    final enabled = enabledIds.toSet();
    final plugins = <Map<String, Object?>>[];
    if (enabled.isEmpty || !directory.existsSync()) return plugins;
    for (final file in directory.listSync().whereType<File>()) {
      if (p.extension(file.path).toLowerCase() != '.js') continue;
      final id = p.basenameWithoutExtension(file.path);
      if (!enabled.contains(id)) continue;
      final source = file.readAsStringSync();
      final isLx = _looksLikeLxPlugin(source);
      final isAnimemusic = !isLx && _looksLikeAnimemusicPlugin(source);
      final animemusicMeta = isAnimemusic
          ? _extractAnimemusicMeta(source)
          : const <String, String>{};
      // act 风格网关（惜梦 CIT v2）：脚本以 `{ act: act, key: … }` 构造
      // 请求，且密钥为脚本内 `const API_KEY` 常量（path 风格网关不携带）。
      final animemusicActApi =
          isAnimemusic && _looksLikeAnimemusicActGateway(source);
      final animemusicApiKey = isAnimemusic
          ? _extractAnimemusicApiKey(source)
          : '';
      final metadata = PluginMetadata.parse(source);
      // animemusic 的 module.exports 导出的是变量而非对象字面量，
      // PluginMetadata 取不到名称时回退 META.name。
      var pluginName = metadata.name ?? id;
      final metaName = animemusicMeta['name']?.trim() ?? '';
      if (isAnimemusic && metaName.isNotEmpty) pluginName = metaName;
      // 订阅索引声明的显示名优先：脚本混淆/无元信息时也能显示正确名称。
      final overrideName = displayNames[id]?.trim() ?? '';
      if (overrideName.isNotEmpty) pluginName = overrideName;
      // 分类判定统一走 EnabledMusicPlugin.contract / kindKey（与插件管理页
      // 分栏、搜索页来源 Tab 同一入口 resolvePluginKindKey）：只依赖内容
      // 契约与手动「其他」归位，不读显示名/作者名。BakaMusic 分栏只承载
      // v2 契约插件（旧 V1 契约已移除），由 [PluginMetadata.isBakaV2]
      // 内容判定，契约标记随 map 传回主 isolate 重建。
      final isBakaV2 = metadata.isBakaV2;
      plugins.add(<String, Object?>{
        'id': id,
        'name': pluginName,
        'path': file.path,
        'isLx': isLx,
        'lxSources': isLx
            ? _detectLxSources(source, name: pluginName)
            : const <String>[],
        'isBakaV2': isBakaV2,
        'isAnimemusic': isAnimemusic,
        'sourceLabel': sourceLabels[id],
        'animemusicApi':
            (savedVariables[id]?['api']?.trim().isNotEmpty == true
                ? savedVariables[id]!['api']!.trim()
                : _rewriteAnimemusicApiPort(
                    animemusicMeta['api']?.trim().isNotEmpty == true
                        ? animemusicMeta['api']!.trim()
                        // v2/v3 聚合插件没有 META.api，从脚本 API_URL 提取，
                        // 供歌词/评论直连后端兜底。
                        : _extractAnimemusicFallbackApi(source),
                    sourceUrls[id] ?? '',
                  )),
        'animemusicPlatform':
            animemusicMeta['platform']?.trim().isNotEmpty == true
            ? animemusicMeta['platform']!.trim()
            : 'wy',
        'animemusicApiKey': animemusicApiKey,
        'animemusicActApi': animemusicActApi,
        'animemusicQualities':
            animemusicMeta['qualities']?.trim().isNotEmpty == true
            ? (animemusicMeta['qualities']!
                  .split(',')
                  .map((item) => item.trim())
                  .where((item) => item.isNotEmpty)
                  .toList())
            : const ['128k', '192k', '320k', 'flac'],
        'userVariables': _defaultedUserVariables(
          metadata,
          id,
          savedVariables[id] ?? const <String, String>{},
        ),
        'sourceUrl': sourceUrls[id] ?? '',
        'availableMethods': metadata.availableMethods,
      });
    }
    // 插件管理页拖拽保存的顺序即搜索页 Tab 的优先级；未记录顺序的插件
    // （新安装）按名称排序追加在末尾。
    if (orderedIds.isNotEmpty) {
      final byId = {
        for (final plugin in plugins) plugin['id']! as String: plugin,
      };
      final ordered = <Map<String, Object?>>[
        for (final id in orderedIds)
          if (byId.containsKey(id)) byId.remove(id)!,
      ];
      ordered.addAll(
        plugins.where((plugin) => byId.containsKey(plugin['id']! as String)),
      );
      return ordered;
    }
    plugins.sort(
      (a, b) => (a['name']! as String).compareTo(b['name']! as String),
    );
    return plugins;
  });
}

/// QQ 音源插件的默认用户变量：**仅 L2** 的 `USE_SPONSORED_MV_API` 未填
/// 时默认启用官方 MV 通道（插件源码 isUserVariableEnabled 空值视为关闭，
/// 用户要求 L2 免配置即可播 MV）；**L1 需要手动填写 true/1 才开启 MV，
/// 不注入默认值**。判定用名称/ID 含 "l2"（如 "qq - l2"/"qq--l2"），
/// 其余插件（含 L1）变量保持原样。
Map<String, String> _defaultedUserVariables(
  PluginMetadata metadata,
  String id,
  Map<String, String> saved,
) {
  final name = metadata.name?.toLowerCase() ?? '';
  final pid = id.toLowerCase();
  final isL2 = name.contains('l2') || pid.contains('l2');
  if (!isL2) return saved;
  if (saved.containsKey('USE_SPONSORED_MV_API')) return saved;
  return <String, String>{...saved, 'USE_SPONSORED_MV_API': 'true'};
}

/// SharedPreferences 中持久化插件拖拽顺序的键（插件 ID 列表，从上到下）。
const pluginOrderKey = 'mobilePluginOrder';

/// SharedPreferences 中持久化插件用户变量的键：{pluginId: {key: value}}。
const pluginUserVariablesKey = 'mobilePluginUserVariablesV1';

/// SharedPreferences 中持久化插件显示名的键：{pluginId: name}。
/// 订阅索引声明的显示名在安装时写入：脚本被混淆/不含元信息（解析不到
/// 名称）时，重新加载列表仍能显示订阅源给的正确名称，而不是回退成插件 ID。
const pluginDisplayNamesKey = 'mobilePluginDisplayNamesV1';

/// SharedPreferences 中持久化插件订阅来源类型的键：
/// {pluginId: 'baka'|'musicfree'|'lx'|'animemusic'|'other'}。
///
/// 分类以脚本内容契约判定为主（见 [resolvePluginKindKey]）；本表当前只
/// 服务于用户手动归入「其他」的覆盖，历史写入的 baka/musicfree 值不影响
/// 内容判定结果。
const pluginKindsKey = 'mobilePluginKindsV1';

/// 订阅类型标识（与插件管理页 _PluginKind 的分栏名对齐）。
/// `baka` 分栏只承载 BakaMusic v2 契约插件（旧 V1 契约已移除）。
const pluginKindBaka = 'baka';
const pluginKindMusicFree = 'musicfree';
const pluginKindLx = 'lx';
const pluginKindAnimemusic = 'animemusic';

/// 「其他」分栏：不属于上述任一契约族、或用户手动归位的插件。
/// 仅影响插件管理页的分栏展示，播放仍按脚本内容自动识别契约；
/// 运行时按 MusicFree 族处理，不强制 Baka 契约。
const pluginKindOther = 'other';

/// 读取插件订阅类型覆盖表，只保留合法字符串键值。
Map<String, String> readPluginKinds(SharedPreferences prefs) {
  try {
    final raw = prefs.getString(pluginKindsKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is String && (entry.value as String).trim().isNotEmpty)
          entry.key.toString(): (entry.value as String).trim(),
    };
  } catch (_) {
    return {};
  }
}

/// 读取全部插件的显示名覆盖表，只保留合法的字符串键值。
Map<String, String> readPluginDisplayNames(SharedPreferences prefs) {
  try {
    final raw = prefs.getString(pluginDisplayNamesKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is String && (entry.value as String).trim().isNotEmpty)
          entry.key.toString(): (entry.value as String).trim(),
    };
  } catch (_) {
    return {};
  }
}

/// SharedPreferences 中持久化插件「来源标签」的键：{pluginId: 'IKUN'|'聆澜'}。
///
/// 多租户订阅源（如 BakaMusic 的 music.cwo.cc.cd）对同一插件按 `?source=`
/// 发放不同授权的脚本：文件名与 platform 都相同（同名「QQ音乐」），内容却
/// 不同。安装时需在插件 ID 上带来源后缀才能并存（见插件管理页），但 ID 只
/// 用于磁盘文件与内部引用、不适合展示，故额外记录来源标签，由音源列表在
/// 名称旁渲染徽标，用户一眼看出这条音源来自 IKUN 还是聆澜。
const pluginSourceLabelsKey = 'mobilePluginSourceLabelsV1';

/// 读取插件来源标签表，只保留合法的字符串键值。
Map<String, String> readPluginSourceLabels(SharedPreferences prefs) {
  try {
    final raw = prefs.getString(pluginSourceLabelsKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is String && (entry.value as String).trim().isNotEmpty)
          entry.key.toString(): (entry.value as String).trim(),
    };
  } catch (_) {
    return {};
  }
}

/// 读取全部插件的用户变量，只保留合法的字符串键值。
///
/// 已停用的变量键（订阅源的 X-API-KEY，见 [isPluginRetiredUserVariable]）
/// 在这里就被丢弃：老版本写进 SharedPreferences 的存量值即使还在磁盘上，
/// 也不会进入 `env.getUserVariables()`，不会再被任何插件读到。任意一次
/// 变量保存都会把净化后的整表写回，顺带完成磁盘清理。
Map<String, Map<String, String>> readPluginUserVariables(
  SharedPreferences prefs,
) {
  try {
    final raw = prefs.getString(pluginUserVariablesKey);
    if (raw == null) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is Map)
          entry.key.toString(): {
            for (final variable in (entry.value as Map).entries)
              if (variable.value is String &&
                  !isPluginRetiredUserVariable(variable.key.toString()))
                variable.key.toString(): variable.value as String,
          },
    };
  } catch (_) {
    return {};
  }
}

/// 即使插件已停用，也尽量从仍存在的脚本中读取原显示名；插件文件已删除时
/// 返回 null，由调用方使用歌曲快照或插件 ID 兜底。
Future<String?> loadInstalledMusicPluginName(Ref ref, String pluginId) async {
  final normalizedId = pluginId.trim();
  if (normalizedId.isEmpty) return null;
  try {
    final dataDir = await ref.read(appDataDirProvider.future);
    final file = File(p.join(dataDir, 'plugins', '$normalizedId.js'));
    if (!await file.exists()) return null;
    final metadata = PluginMetadata.parse(await file.readAsString());
    return metadata.name?.trim().isNotEmpty == true
        ? metadata.name!.trim()
        : normalizedId;
  } catch (_) {
    return null;
  }
}

bool _looksLikeLxPlugin(String source) {
  // 先排除 MusicFree/BakaMusic 家族契约：混合契约插件（同时支持
  // BakaMusic/MusicFree/LX）只在兼容判断里读取 globalThis.lx，主导出
  // 仍是 MusicFree 对象，若判为 LX 会用错误的契约驱动插件。
  if (PluginMetadata.looksLikeMusicFreeContract(source)) return false;
  // 商业化装载器源（ikun/惜梦/HK）正文是 gzip 字节数组，扫不出任何契约
  // 字面量，只能靠头部 loader 常量指纹归入 LX。规则与 PluginMetadata 共用
  // 同一实现，避免分类分栏与运行期路由判断漂移（漂移会让插件进得了洛雪
  // 分栏却在加载时被当成 MusicFree 解析而失败）。
  if (PluginMetadata.looksLikeLxLoaderTemplate(source)) return true;
  final lower = source.toLowerCase();
  return lower.contains('lx.event.request') ||
      lower.contains('lx.event.on') ||
      lower.contains('globalthis.lx') ||
      // 压缩/混淆后的落雪插件通常写成 globalThis['lx']，不能只依赖
      // 点号形式，否则会被误判为 MusicFree 插件而无法加载。
      RegExp(r'''globalthis\s*\[\s*['"]lx['"]\s*\]''').hasMatch(lower) ||
      lower.contains('event_names.request') ||
      lower.contains('server_script_config') ||
      // 与 PluginMetadata._detectLx 保持一致的混淆变体特征（照搬 XianYu
      // plugin_engine.isLxPluginScript）：lx.on(...)/lx.send(...) 调用形式；
      // 仅同时出现 globalThis 与 EVENT_NAMES；以及 \uXXXX 转义形态。
      RegExp(r'\blx\s*\.\s*(on|send)\s*\(').hasMatch(lower) ||
      (lower.contains('globalthis') && lower.contains('event_names')) ||
      lower.contains(
        r'\u0053\u0043\u0052\u0049\u0050\u0054\u005f\u004d\u0044\u0035',
      ) ||
      (lower.contains(r'\u006c\u0078') &&
          lower.contains(
            r'\u0067\u006c\u006f\u0062\u0061\u006c\u0054\u0068\u0069\u0073',
          ));
}

/// 宿主内置搜索（Rust `lx_search` / `lx_search_playlists`）真正实现的平台。
///
/// 注意：这只是「宿主能搜哪些平台」的能力边界，**不是**插件平台声明的
/// 白名单。订阅源可能声明更多平台（git/bd 等），UI 只展示这里列出的
/// 平台，搜索阶段再按这里降级。
///
/// `jo`（JOOX）由 Rust `search_jo` 直连官方搜索接口，歌词走
/// `fetch_jo_lyric`，取流仍由订阅源按 `musicUrl` 解析。
/// `bili`（哔哩哔哩）由 Rust `search_bili` 直连 web 端综合搜索（搜视频，
/// 视频音轨即音频，songmid 存 bvid），取流同样由订阅源（lx-cit 的
/// `source=bili`）按 `musicUrl` 解析。
///
/// 汽水（qs）由 Rust `search_qs` 直连 luna PC 综合搜索：2026-11 复测匿名
/// 请求仍返回完整 `result_groups`（tracks 分组可用），此前判定的「上游
/// 全面签名门禁」已不成立，故恢复为宿主可搜平台；取流仍由订阅源按
/// `musicUrl` 解析（lx-cit / ceru 的 qs 分支）。
const kHostLxSearchSources = [
  'kw',
  'kg',
  'tx',
  'wy',
  'mg',
  'qs',
  'jo',
  'bili',
];

/// 宿主内置**歌单**搜索（Rust `lx_search_playlists`）真正实现的平台。
/// 汽水只做了单曲搜索，歌单侧未实现，单独成表以免选到汽水歌单时
/// 触发 Rust 的 `Unknown lx source: qs`。
const kHostLxPlaylistSources = ['kw', 'kg', 'tx', 'wy', 'mg'];

/// 官方 `user-api-preload.js` 的 `allSources`：洛雪插件**声明层**的合法平台
/// 全集。插件 `inited` 上报的 sources 只有落在这张表里才成立（`xm` 虽在
/// 官方 `supportActions` 中但不在 `allSources`，永不生效）。
///
/// 与 [kHostLxSearchSources] 分工：
///  - 本表 = 契约层，插件能声明什么；
///  - [kHostLxSearchSources] = 宿主能力层，本机能搜什么（多出 `qs`/`jo`/
///    `bili` 三个宿主直连平台，官方契约里没有，插件侧只能靠宿主能力兜底）。
const kLxOfficialSources = ['kw', 'kg', 'tx', 'wy', 'mg', 'local'];

/// 官方 `supportActions`：逐源动作白名单。插件自报 actions 与之求交集，
/// 交集外的动作一律丢弃（`assets/lx_plugin_runtime.js` 侧执行同一张表）。
const Map<String, List<String>> kLxSupportActions = {
  'kw': ['musicUrl'],
  'kg': ['musicUrl'],
  'tx': ['musicUrl'],
  'wy': ['musicUrl'],
  'mg': ['musicUrl'],
  'xm': ['musicUrl'],
  'local': ['musicUrl', 'lyric', 'pic'],
};

/// 官方 `supportQualitys`：逐源音质白名单。五源四档，`local` 为空。
const Map<String, List<String>> kLxSupportQualitys = {
  'kw': ['128k', '320k', 'flac', 'flac24bit'],
  'kg': ['128k', '320k', 'flac', 'flac24bit'],
  'tx': ['128k', '320k', 'flac', 'flac24bit'],
  'wy': ['128k', '320k', 'flac', 'flac24bit'],
  'mg': ['128k', '320k', 'flac', 'flac24bit'],
  'local': <String>[],
};

/// 订阅源平台代号 → 宿主码的别名归一化。
///
/// 各订阅源对同一平台常用不同代号：lx-cit 用 `sd`（Soda/汽水）+ `bili`，
/// 聆澜用 `qishui` + `bilibili`，joox 侧有 `joox`/`jo` 两种写法。宿主
/// 搜索（Rust `lx_search`）只认 `qs`/`bili`/`jo` 等短码，若不归一化，
/// `sd`/`qishui`/`bilibili` 会被当成「未接入平台」在搜索页下拉里直接
/// 过滤掉（用户反馈：cit-lx 搜不到汽水、哔哩哔哩）。
String _normalizeLxSourceAlias(String raw) {
  final id = raw.trim().toLowerCase();
  switch (id) {
    case 'sd':
    case 'soda':
    case 'sodamusic':
    case 'qishui':
    case 'qishuimusic':
    case 'qsmusic':
      return 'qs';
    case 'bilibili':
    case 'bilivideo':
    case 'bzhan':
    case 'bstation':
      return 'bili';
    case 'joox':
    case 'jooxmusic':
      return 'jo';
    case 'qqmusic':
      return 'tx';
    case 'netease':
    case 'neteasemusic':
    case 'cloudmusic':
      return 'wy';
    case 'kugou':
      return 'kg';
    case 'kuwo':
      return 'kw';
    case 'migu':
      return 'mg';
    default:
      return id;
  }
}

/// 合并多个来源的平台代号：别名归一化、去重、剔除非法标识符，并按宿主
/// 可搜平台的固定顺序优先排列（其余平台保持首次出现顺序）。
List<String> _mergeLxSourceIds(Iterable<String> ids) {
  final seen = <String>{};
  final extra = <String>[];
  final hostOrdered = <String>[];
  for (final raw in ids) {
    final id = _normalizeLxSourceAlias(raw);
    if (id.isEmpty || !RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(id)) continue;
    if (!seen.add(id)) continue;
    if (kHostLxSearchSources.contains(id)) {
      hostOrdered.add(id);
    } else {
      extra.add(id);
    }
  }
  hostOrdered.sort(
    (a, b) => kHostLxSearchSources
        .indexOf(a)
        .compareTo(kHostLxSearchSources.indexOf(b)),
  );
  return [...hostOrdered, ...extra];
}

/// 从脚本里提取「平台 → 音质数组」映射的顶层 key。
///
/// ikun / lx-cit / 聆澜这类订阅源只声明
/// `MUSIC_QUALITY = {"kg":["128k",...],"qs":[...]}`，再由
/// `Object.keys(MUSIC_QUALITY)` 动态生成 `sources`，因此
/// `sources: { ... }` 字面量提取拿不到平台。这里按
/// `key: [包含音质标识的数组]` 反查，值必须出现 128k/320k 之类的音质
/// 标识，避免把 `actions: ["musicUrl"]`、`qualitys: [...]` 等无关字段
/// 误判成平台。
List<String> _extractLxQualitySourceKeys(String source) {
  const blocked = {
    'quality',
    'qualities',
    'qualitys',
    'actions',
    'sources',
    'type',
    'name',
    'id',
    'version',
    'author',
    'platform',
  };
  final keys = <String>[];
  final pattern = RegExp(
    r'''['"]?([A-Za-z][A-Za-z0-9_]{0,23})['"]?\s*:\s*\[([^\]]{0,400})\]''',
  );
  for (final match in pattern.allMatches(source)) {
    final key = match.group(1) ?? '';
    final body = match.group(2) ?? '';
    if (!body.contains('128k') && !body.contains('320k')) continue;
    final normalized = key.toLowerCase();
    if (blocked.contains(normalized)) continue;
    // 平台代号多为 2~6 位纯小写字母（kw/kg/tx/wy/mg/git/qs/jo…），但
    // 也有订阅源写全名（bilibili / qishui / joox），这里放宽到 12 位，
    // 再由 [_normalizeLxSourceAlias] 归一化成宿主码。仍要求纯小写字母，
    // 能挡掉 default_quality、extra_qualitys 这类同样带音质数组的常量名。
    if (!RegExp(r'^[a-z]{2,12}$').hasMatch(normalized)) continue;
    if (!keys.contains(normalized)) keys.add(normalized);
  }
  return keys;
}

@visibleForTesting
List<String> debugDetectLxSources(String source, {String? name}) =>
    _detectLxSources(source, name: name);

/// 纯静态的洛雪平台探测——**只在运行时拿不到 `inited` 时作降级兜底**
/// （见 [PluginRuntimeService.resolveLxSearchSources]）。
///
/// 判定权已改为「运行时 inited 优先」：静态正则只是脚本里能看到的线索，
/// 不能替代插件真正上报的 `lx.send('inited', { sources })`。`name` 参数
/// 保留仅为兼容测试入口，不再参与推断（按显示名猜平台的分支已移除）。
List<String> _detectLxSources(String source, {String? name}) {
  const supported = kHostLxSearchSources;
  // 优先取插件自报的音源：LX 插件通过
  // lx.send(lx.EVENT_NAMES.inited, { sources: { <音源>: {...} } }) 声明它
  // 支持哪些音源。照搬 XianYu 读声明音源的做法（本软件不执行脚本，改为
  // 静态提取）；未适配插件可能只支持五平台中的一部分，声明列表比「脚本
  // 里出现过哪些平台名」更准。
  //
  // 订阅源声明的平台可能超出宿主内置搜索实现的五平台（ikun 的 git、
  // lx-cit 的 qs/jo 等）。这类平台此前被「与五平台取交集」这一步直接
  // 删掉，导致搜索页只显示 QQ/网易/酷狗/酷我/咪咕（用户反馈）。现在全量
  // 保留声明，搜索阶段再按宿主能力降级，UI 严格按订阅源声明展示。
  // 声明有两种常见形态：
  //   1) inited.sources 字面量对象（自定义源模板写法）；
  //   2) 只声明 MUSIC_QUALITY 平台→音质映射、sources 由 Object.keys 动态
  //      生成（ikun / lx-cit / 聆澜等主流付费源都属于这一类，字面量提取
  //      拿不到任何 key）。
  final declared = _mergeLxSourceIds([
    ..._extractLxInitedSources(source),
    ..._extractLxQualitySourceKeys(source),
  ]);
  if (declared.isNotEmpty) return declared;
  final found = <String>[];
  for (final id in supported) {
    if (RegExp("(?:['\"])?$id(?:['\"])?\\s*[:=]").hasMatch(source) ||
        RegExp("['\"]$id['\"]").hasMatch(source)) {
      found.add(id);
    }
  }
  if (found.isNotEmpty) return found;
  // 静态探测到此为止：脚本里既没有 inited.sources 字面量，也没有
  // MUSIC_QUALITY 这类平台→音质映射，也没有任何平台 key。
  // 这里**不再按插件显示名猜平台**（原 XianYu `lxPlatformCodeOf` 等价实现
  // 已移除）：插件名与实际支持平台无契约关系（同名聚合源可能只实现一个
  // 平台，改名后猜错会把平台硬塞给插件），判定权归运行时 `inited`；
  // 静态全部落空时返回宿主能力表，交由搜索阶段按宿主实现降级。
  return supported;
}

/// 从 LX 插件脚本里静态提取 `sources: { ... }` 对象的顶层 key（音源名）。
///
/// 优先取 `inited` 之后的 `sources`（压缩脚本里可能先出现同名对象）；
/// 按花括号配对只收集顶层 key，跳过字符串/注释与嵌套对象。
List<String> _extractLxInitedSources(String source) {
  bool isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x24;
  bool isIdentPart(int c) => isIdentStart(c) || (c >= 0x30 && c <= 0x39);

  final pattern = RegExp(r"""['"]?sources['"]?\s*:\s*\{""");
  final initedIndex = source.indexOf('inited');
  RegExpMatch? chosen;
  for (final match in pattern.allMatches(source)) {
    if (initedIndex >= 0 && match.start < initedIndex) continue;
    chosen = match;
    break;
  }
  chosen ??= pattern.firstMatch(source);
  if (chosen == null) return const [];

  final n = source.length;
  final keys = <String>[];
  var depth = 0;
  var i = chosen.end; // sources 对象的 '{' 之后
  var expectKey = true;
  while (i < n) {
    final ch = source.codeUnitAt(i);
    if (ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D) {
      i++;
      continue;
    }
    if (ch == 0x27 || ch == 0x22 || ch == 0x60) {
      final quote = ch;
      var j = i + 1;
      while (j < n) {
        final c = source.codeUnitAt(j);
        if (c == 0x5C) {
          j += 2;
          continue;
        }
        if (c == quote) {
          j++;
          break;
        }
        j++;
      }
      if (depth == 0 && expectKey) {
        var after = j;
        while (after < n && source.codeUnitAt(after) <= 0x20) {
          after++;
        }
        if (after < n && source.codeUnitAt(after) == 0x3A) {
          keys.add(source.substring(i + 1, j - 1));
          i = after + 1;
          expectKey = false;
          continue;
        }
      }
      i = j;
      expectKey = false;
      continue;
    }
    if (ch == 0x2F && i + 1 < n) {
      final next = source.codeUnitAt(i + 1);
      if (next == 0x2F) {
        while (i < n && source.codeUnitAt(i) != 0x0A) {
          i++;
        }
        continue;
      }
      if (next == 0x2A) {
        i += 2;
        while (i + 1 < n &&
            !(source.codeUnitAt(i) == 0x2A && source.codeUnitAt(i + 1) == 0x2F)) {
          i++;
        }
        i += 2;
        continue;
      }
    }
    if (ch == 0x7B || ch == 0x5B) {
      depth++;
      i++;
      expectKey = false;
      continue;
    }
    if (ch == 0x7D || ch == 0x5D) {
      if (ch == 0x7D && depth == 0) break; // sources 对象结束
      depth--;
      i++;
      expectKey = false;
      continue;
    }
    if (depth == 0 && expectKey && isIdentStart(ch)) {
      var j = i;
      while (j < n && isIdentPart(source.codeUnitAt(j))) {
        j++;
      }
      var after = j;
      while (after < n && source.codeUnitAt(after) <= 0x20) {
        after++;
      }
      if (after < n && source.codeUnitAt(after) == 0x3A) {
        keys.add(source.substring(i, j));
        i = after + 1;
        expectKey = false;
        continue;
      }
      i = j;
      expectKey = false;
      continue;
    }
    if (ch == 0x2C && depth == 0) {
      expectKey = true;
      i++;
      continue;
    }
    expectKey = false;
    i++;
  }

  const blocked = {
    'name',
    'type',
    'actions',
    'qualitys',
    'qualities',
    'id',
    'version',
    'description',
    'author',
    'status',
    'message',
    'sources',
  };
  final result = <String>[];
  for (final key in keys) {
    final normalized = key.trim().toLowerCase();
    if (normalized.isEmpty || blocked.contains(normalized)) continue;
    if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(normalized)) continue;
    if (!result.contains(normalized)) result.add(normalized);
  }
  return result;
}

/// animemusic/1 插件识别：脚本内 META.format 声明自有格式，本体是
/// CommonJS Node 模块（require http/https/zlib），无法在 QuickJS 中执行。
bool _looksLikeAnimemusicPlugin(String source) =>
    RegExp(
      r'''["']format["']\s*:\s*["']animemusic/1["']''',
    ).hasMatch(source) ||
    RegExp(r'''module\.exports\s*=\s*\w+''').hasMatch(source) &&
        source.contains('animemusic/1');

/// act 风格网关识别（惜梦 CIT v2 等）：插件以 `{ act: act, key: … }`
/// 构造请求查询串（path 风格插件走 `/<route>` 或 `?route=`）。
bool _looksLikeAnimemusicActGateway(String source) =>
    RegExp(r'''act:\s*act\b''').hasMatch(source);

/// 提取 animemusic/1 插件的网关密钥（`const API_KEY = "cit_…"`）。
/// act 风格网关要求每次调用携带 `?key=`；path 风格网关无此常量，返回空。
String _extractAnimemusicApiKey(String source) {
  final match = RegExp(
    r'''const\s+API_KEY\s*=\s*["']([^"']+)["']''',
  ).firstMatch(source);
  return match?.group(1)?.trim() ?? '';
}

/// 提取 animemusic/1 插件 `const META = { ... }` 中的关键字段。
/// META 由分发端点实时生成、保证是单行合法 JSON，这里按行截取后解码；
/// 解码失败时退回逐字段正则，尽量拿到 api/platform/qualities。
Map<String, String> _extractAnimemusicMeta(String source) {
  final match = RegExp(
    r'const\s+META\s*=\s*(\{[^\n;]+\})\s*;',
  ).firstMatch(source);
  if (match == null) return const {};
  try {
    final decoded = jsonDecode(match.group(1)!) as Map;
    return {
      for (final key in const ['name', 'platform', 'version', 'author', 'api'])
        if (decoded[key] != null && decoded[key].toString().trim().isNotEmpty)
          key: decoded[key].toString(),
      if (decoded['qualities'] is List)
        'qualities': (decoded['qualities'] as List)
            .map((item) => item.toString())
            .join(','),
    };
  } catch (_) {
    return const {};
  }
}

/// 从惜梦聚合插件（v2 洛雪版 / v3 MusicFree 版）脚本中提取后端地址：
/// 两类脚本都以 `const API_URL = ".../index.php"` 声明后端，并调用
/// `/music/url` 路由解析播放地址；本体只实现播放，歌词与评论由宿主
/// 按该地址直连 REST 兜底。
String _extractAnimemusicFallbackApi(String source) {
  if (!source.contains('/music/url')) return '';
  final match = RegExp(
    r'''API_URL\s*=\s*["'](https?://[^"']*?/index\.php(?:\?[^"']*)?)["']''',
  ).firstMatch(source);
  if (match != null) return match.group(1)!.trim();
  // baka 版（animemusic.bzxhkj.com/baka）：无 API_URL 常量，脚本以
  // FALLBACK_BASE（站点根）拼接 `?route=music/url` 调用；站点根实际
  // 只有数据面板，REST 入口在 /v1/index.php（与 v2/v3/v4 的 API_URL
  // 同源）。提取站点根后补全入口路径。
  final base = RegExp(
    r'''(?:FALLBACK_BASE|DEFAULT_BASE)\s*=\s*["'](https?://[^"']+?)["']''',
  ).firstMatch(source);
  final origin = base?.group(1)?.trim().replaceAll(RegExp(r'/+$'), '');
  if (origin == null || origin.isEmpty) return '';
  return '$origin/v1/index.php';
}

final enabledMusicPluginsProvider = FutureProvider<List<EnabledMusicPlugin>>(
  loadEnabledMusicPlugins,
);

/// 插件 → 分类标识的覆盖表（安装时按订阅结构记录、用户手动归位后更新），
/// 与插件管理页分栏显示保持一致；缺省时按运行时契约标记推断。
final pluginKindOverridesProvider = FutureProvider<Map<String, String>>((
  ref,
) async {
  final prefs = await SharedPreferences.getInstance();
  return readPluginKinds(prefs);
});

/// 已启用插件所属的分类标识（baka / musicfree / lx / animemusic / other），
/// 与插件管理页分栏判定使用同一套标识。
///
/// [overrides] 传 [pluginKindOverridesProvider] 的值时以覆盖表为准（用户
/// 手动归位到「其他」也能被搜索页识别），否则回落到运行时契约标记。
String musicPluginKindKeyOf(
  EnabledMusicPlugin plugin, [
  Map<String, String>? overrides,
]) {
  // 与插件管理页分栏共用 [resolvePluginKindKey]：分类只由契约内容决定
  // （加手动「其他」归位），同一插件两边分类必然一致，搜索来源 Tab 顺序
  // 与管理页分栏顺序对得上。
  return resolvePluginKindKey(
    contract: plugin.contract,
    kindHint: overrides?[plugin.id],
  );
}

/// 插件分类的内置分栏顺序（与插件管理页未自定义时的分栏左右顺序一致）。
const kMusicPluginKindDefaultOrder = <String>[
  pluginKindBaka,
  pluginKindMusicFree,
  pluginKindLx,
  pluginKindAnimemusic,
  pluginKindOther,
];

/// SharedPreferences 中持久化插件分栏（分类页签）左右顺序的键。
///
/// 与 [pluginKindsKey]（插件 → 分类的归属覆盖表）分开存：分栏顺序只决定
/// 页签从左到右的排列，归属表只决定某个插件落在哪一栏，两者互不影响。
const pluginKindOrderKey = 'mobilePluginKindOrderV1';

/// 归一化分栏顺序：丢弃空串 / 非法标识 / 重复项，缺失的分栏按内置顺序
/// [kMusicPluginKindDefaultOrder] 补到末尾；全部非法（含空输入）时直接回落
/// 内置顺序。新增分栏不会因为旧存档缺少它而消失。
List<String> normalizePluginKindOrder([Iterable<String>? stored]) {
  final normalized = <String>[];
  for (final raw in stored ?? const <String>[]) {
    final key = raw.trim().toLowerCase();
    if (!kMusicPluginKindDefaultOrder.contains(key)) continue;
    if (normalized.contains(key)) continue;
    normalized.add(key);
  }
  // 返回可分配的副本：调用方可能就地修改，避免动到 const 常量。
  if (normalized.isEmpty) return [...kMusicPluginKindDefaultOrder];
  for (final key in kMusicPluginKindDefaultOrder) {
    if (!normalized.contains(key)) normalized.add(key);
  }
  return normalized;
}

/// 读取插件分栏顺序（缺失或非法时回落 [kMusicPluginKindDefaultOrder]）。
List<String> readPluginKindOrder(SharedPreferences prefs) =>
    normalizePluginKindOrder(prefs.getStringList(pluginKindOrderKey));

/// 写入插件分栏顺序（写入前先归一化，避免脏值落盘）。
Future<void> writePluginKindOrder(
  SharedPreferences prefs,
  Iterable<String> order,
) =>
    prefs.setStringList(pluginKindOrderKey, normalizePluginKindOrder(order));

/// 插件分栏顺序（插件管理页页签顺序 + 搜索页分栏顺序共用同一份）。
final pluginKindOrderProvider =
    AsyncNotifierProvider<PluginKindOrderNotifier, List<String>>(
  PluginKindOrderNotifier.new,
);

class PluginKindOrderNotifier extends AsyncNotifier<List<String>> {
  @override
  Future<List<String>> build() async {
    final prefs = await SharedPreferences.getInstance();
    return readPluginKindOrder(prefs);
  }

  /// 保存新的分栏顺序：先更新内存状态让界面立即重排，再落盘。
  Future<void> setOrder(Iterable<String> order) async {
    final next = normalizePluginKindOrder(order);
    state = AsyncData(next);
    final prefs = await SharedPreferences.getInstance();
    await writePluginKindOrder(prefs, next);
  }
}

/// 按分类顺序重排插件列表：**整类前移**——分类顺序依次前置，同分类内的
/// 插件整体前移并保持它们在传入列表里的相对顺序（即插件管理页该分栏内
/// 从上到下的顺序）。
///
/// [kindOrder] 为 [pluginKindOrderProvider] 的值（插件管理页页签的左到右
/// 顺序）：传空或非法时回落内置顺序 [kMusicPluginKindDefaultOrder]。
/// [overrides] 仍只决定插件归属哪一栏，不影响分栏顺序。
///
/// 最终顺序 = 分类顺序 + 每栏插件顺序，因此搜索栏里同一分类的插件总是
/// 连续排在一起，而不是按加载顺序平铺。
List<EnabledMusicPlugin> applyMusicPluginKindOrder(
  List<EnabledMusicPlugin> plugins, {
  Map<String, String>? overrides,
  Iterable<String>? kindOrder,
}) {
  if (plugins.length < 2) return plugins;
  final effective = normalizePluginKindOrder(kindOrder);
  final rank = <String, int>{};
  for (var i = 0; i < effective.length; i++) {
    final key = effective[i].trim().toLowerCase();
    if (key.isNotEmpty) rank.putIfAbsent(key, () => i);
  }
  if (rank.isEmpty) return plugins;
  final tail = effective.length;
  final indexed = <(int, EnabledMusicPlugin)>[
    for (var i = 0; i < plugins.length; i++) (i, plugins[i]),
  ];
  indexed.sort((a, b) {
    final rankA = rank[musicPluginKindKeyOf(a.$2, overrides)] ?? tail;
    final rankB = rank[musicPluginKindKeyOf(b.$2, overrides)] ?? tail;
    final byKind = rankA.compareTo(rankB);
    return byKind != 0 ? byKind : a.$1.compareTo(b.$1);
  });
  return [for (final entry in indexed) entry.$2];
}

final pluginRuntimeProvider = Provider<PluginRuntimeService>((ref) {
  final service = PluginRuntimeService();
  ref.onDispose(service.dispose);
  return service;
});

class PluginRuntimeService {
  /// quickjs_engine 的定时器支持不完整，这里补全浏览器语义：
  /// ① setTimeout 把延时原样透传给 Dart 侧 Timer（按 int 解码），插件
  ///   传浮点延时（如 kw.js 歌单分页的 200 + Math.random() * 100）时
  ///   Dart 侧抛类型错误，Timer 永不创建、await 的 Promise 永远挂起，
  ///   表现为歌单导入 30 秒超时——包裹一层先取整再转发；
  /// ② 引擎完全没有 clearTimeout/setInterval/queueMicrotask，插件
  ///   （如 moro/onemusic 混淆系列）在超时控制里调用 clearTimeout 会
  ///   抛 ReferenceError，且被插件自身 catch 后包装成各种误导性错误
  ///   （“unexpected data at the end”、“搜索服务不可用”等）。
  /// clearTimeout 无法真正取消 Dart 侧 Timer，改为把引擎回调表中对
  /// 应回调替换为空函数，Timer 到期时无害执行；setInterval 用
  /// setTimeout 链式调度实现。setTimeout 的返回值取引擎的全局计数
  /// （每次调用自增，与回调表索引一致），setInterval 的 id 用独立
  /// 大偏移序列避免与 setTimeout 撞号。
  static const String timerCompatibilityShim = '''
    (function (nativeSetTimeout) {
      var intervalBase = 1000000000;
      var intervalSeq = 0;
      var intervals = new Map();
      function nativeTimerIndex() {
        var counter = globalThis.__NATIVE_FLUTTER_JS__setTimeoutCount;
        return typeof counter === 'number' ? counter : -1;
      }
      function clearTimer(id) {
        var idx = Number(id);
        if (!Number.isInteger(idx)) return;
        intervals.delete(idx);
        if (idx >= 0 && idx < intervalBase) {
          var table = globalThis.__NATIVE_FLUTTER_JS__setTimeoutCallbacks;
          if (table) {
            var key = String(idx);
            if (key in table) table[key] = function () {};
          }
        }
      }
      function runInterval(id, fn, delay, args) {
        nativeSetTimeout(function () {
          if (!intervals.has(id)) return;
          try {
            fn.apply(null, args);
          } finally {
            if (intervals.has(id)) runInterval(id, fn, delay, args);
          }
        }, delay);
      }
      globalThis.setTimeout = function (fn, delay) {
        var args = Array.prototype.slice.call(arguments, 2);
        nativeSetTimeout(function () {
          if (typeof fn === 'function') fn.apply(null, args);
        }, Math.round(Number(delay) || 0));
        return nativeTimerIndex();
      };
      globalThis.clearTimeout = clearTimer;
      globalThis.setInterval = function (fn, delay) {
        var args = Array.prototype.slice.call(arguments, 2);
        var id = intervalBase + (++intervalSeq);
        intervals.set(id, true);
        runInterval(
            id, fn, Math.max(1, Math.round(Number(delay) || 1)), args);
        return id;
      };
      globalThis.clearInterval = clearTimer;
      if (typeof globalThis.queueMicrotask !== 'function') {
        globalThis.queueMicrotask = function (fn) {
          Promise.resolve().then(fn);
        };
      }
    })(globalThis.setTimeout);
  ''';

  PluginRuntimeService({
    this.httpClient,
    this.runtimeBootstrap,
    this.runtimeLxBootstrap,
    this.runtimeV2Bootstrap,
    this.pluginSources = const {},
  });

  final http.BaseClient? httpClient;
  final String? runtimeBootstrap;
  final String? runtimeLxBootstrap;

  /// BakaMusic provider apiVersion 2 适配层源码（assets/baka_v2_adapter.js）。
  /// 后台 isolate 无法读 rootBundle，必须由主 isolate 解析后随 bootstrap 传入。
  final String? runtimeV2Bootstrap;
  final Map<String, String> pluginSources;
  JavascriptRuntime? _runtime;
  // 常驻插件工作 isolate：QuickJS 运行时与已加载插件全程复用，
  // 消除每次操作都要冷启动 JS 引擎并重新 eval 插件源码的开销
  // （该开销是纯 CPU 负载，省电调度下会被放大数秒，表现为部分
  // 机型播放加载特别慢）。
  _PluginWorker? _pluginWorker;
  Future<_PluginWorker>? _pluginWorkerTask;
  Future<void>? _initializing;
  int _activeRuntimeOperations = 0;
  bool _disposeRequested = false;
  Future<String>? _runtimeBootstrapTask;
  Future<String>? _v2BootstrapTask;
  final Set<String> _loaded = {};
  final Set<String> _loadedLx = {};
  final Set<String> _loadedV2 = {};
  /// 已按 sourceId 做过「找解密器」扫描的 provider：目录扫描 + 逐个求值
  /// manifest 有明显开销，同一 provider 同一 sourceId 在运行时只做一次。
  final Set<String> _resolverLookups = {};
  final Map<String, Future<void>> _loadTasks = {};
  final Map<String, Future<String>> _pluginSourceTasks = {};
  final Map<String, _NeteaseTrackMeta> _neteaseTrackMetaCache = {};
  final _bilibiliArtistCache =
      <String, ({DateTime fetchedAt, List<Map<String, dynamic>> rows})>{};
  final _bilibiliArtistRequests = <String, Future<List<Map<String, dynamic>>>>{};
  final Map<String, Future<_QualityProbeOutcome>> _qualityDiscoveryCache = {};

  /// 已完成的音质探测结果（同步可读）：正式解析音质链时用它裁剪候选档位，
  /// 避免对探测确认不支持的高档位逐一发起完整网络解析（每档失败在插件内部
  /// 还要多接口重试，是未缓存歌起播 10s+ 的主要来源）。只存完整跑完的
  /// 探测结果——被让位的半截结果一旦覆盖这里，解析链与选择器会同时
  /// 丢掉高档位（表现为手动切音质后更高的音质选项消失）。
  final Map<String, List<String>> _qualityDiscoveryDone = {};

  /// 正在进行的起播解析数量：音质探测（preloadQualities）逐档调用 musicUrl
  /// 与起播解析共用同一个 QuickJS 引擎与 fetch 桥，必须让位于起播——
  /// 用户在探测进行中切歌时，新歌的解析不再排在探测队列后面。
  int _activeResolves = 0;

  /// 每插件的 LX 调用串行队列尾：LX 桥用全局 globalThis.lx 切换当前插件
  /// （见 assets/lx_plugin_runtime.js），并发调用会互踩全局状态，按插件
  /// 排队执行，行为可预测且不引入额外时延（QuickJS 引擎本身单线程）。
  final Map<String, Future<void>> _lxCallQueue = {};

  /// LX 插件连接级失败熔断：音源服务器不可达（明文 HTTP 被拦、域名失效、
  /// 服务器宕机）时每档解析都在插件内部走完整超时重试（实测单首歌 12s+，
  /// 期间其他 LX 插件被串行队列阻塞在后面）。连续失败达到阈值后短时冷却，
  /// 冷却期内直接跳过该插件，让 fallback 链立即换下一个源。仅对连接级
  /// 错误计数：无版权/需要会员等业务失败与服务器无关，不计入。
  final Map<String, int> _lxConnectivityFailures = {};
  final Map<String, DateTime> _lxCircuitCooldownUntil = {};
  // 连接级错误（服务器不可达）与歌曲无关：一次失败即熔断，不用等第二首
  // 再白撞一遍（每首歌数秒）。业务失败（无版权/需要会员）不计数。
  static const int _lxCircuitThreshold = 1;
  // 熔断冷却：换网络/服务恢复后应尽快自动重试。原先 5 分钟导致用户
  // 切换 WiFi 后插件持续“不可用”（华为 Mate30Pro 实测），缩短至 45 秒，
  // 并在后续任意一次成功解析时立即解除熔断。
  static const Duration _lxCircuitCooldown = Duration(seconds: 45);

  /// 鉴权类失败熔断（卡密过期/授权过期/鉴权失败）：这类错误是插件配置层
  /// 问题（key/卡密失效），与具体歌曲无关，但此前只被当作业务失败逐档重试，
  /// 每首歌都要白撞整条音质链（2026-11-12 vivo X100s 日志实测：lx-cit 4 档
  /// ~0.5s + HYWmusic 3 档 ~2-4s，全靠后面的可用源兜底，起播被拖到 5s+）。
  /// 冷却期内整插件跳过，时长长于连接熔断（配置修复频率低）；插件重载
  /// （更新 key/订阅）走 dispose 清账立即恢复。
  final Map<String, DateTime> _lxAuthCooldownUntil = {};
  static const Duration _lxAuthCooldown = Duration(minutes: 10);

  /// 判断 LX 解析错误是否为鉴权类（key/卡密/授权配置问题，与歌曲无关）。
  bool _isLxAuthError(String message) {
    final m = message.toLowerCase();
    return m.contains('鉴权失败') ||
        m.contains('鉴权过期') ||
        m.contains('卡密') ||
        m.contains('授权已过期') ||
        m.contains('授权过期') ||
        m.contains('登录已过期') ||
        m.contains('登录失效') ||
        m.contains('unauthorized');
  }

  /// 判断 LX 解析错误是否为连接级（服务器不可达/超时），用于熔断计数。
  bool _isLxConnectivityError(String message) {
    final m = message.toLowerCase();
    return m.contains('无法连接') ||
        m.contains('网络请求失败') ||
        m.contains('服务器不可达') ||
        m.contains('timed out') ||
        m.contains('timeoutexception') ||
        m.contains('socketexception') ||
        m.contains('connection refused') ||
        m.contains('connection reset') ||
        m.contains('failed host lookup') ||
        m.contains('unreachable');
  }

  bool _lxCircuitOpen(EnabledMusicPlugin plugin) {
    final until = _lxCircuitCooldownUntil[plugin.id];
    if (until != null && DateTime.now().isBefore(until)) return true;
    final authUntil = _lxAuthCooldownUntil[plugin.id];
    return authUntil != null && DateTime.now().isBefore(authUntil);
  }

  // ==================== 【P0-1】解析失败账本 ====================

  /// 失败账本键：插件 + 歌曲 + 解析路径 + 音质，歌曲主键复用
  /// `_qualityCacheKey` 的口径（id/mid/hash/标题-歌手兜底），保证同一首歌
  /// 在各条解析路径上命中同一格账。`route` 用于区分「插件脚本」与
  /// 「公共解析」两条独立通路，二者互不短路（否则插件路失败会把公共路
  /// 也一起跳过，等于丢掉兼容兜底）。
  String _sourceFailureKey(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String quality, {
    String route = 'lx',
  }) =>
      '${_qualityCacheKey(plugin, rawData)}|$route|$quality';

  /// 整曲级账键：不带音质，用于「该插件解析这首歌已连续失败」的快速判死。
  String _songFailureKey(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) =>
      _qualityCacheKey(plugin, rawData);

  /// 是否已被判定为确定性失败（本会话永久失败，或窗口内已达重复上限）。
  bool _sourceFailureBlocked(String key) {
    if (_sourcePermanentFailures.contains(key)) return true;
    final count = _sourceFailureCounts[key] ?? 0;
    if (count < _sourceFailureRepeatLimit) return false;
    final firstAt = _sourceFailureFirstAt[key];
    if (firstAt == null) return false;
    if (DateTime.now().difference(firstAt) > _sourceFailureWindow) {
      // 窗口已过：清账重新给机会（网络恢复/上游补货后应能正常解析）。
      _sourceFailureCounts.remove(key);
      _sourceFailureFirstAt.remove(key);
      return false;
    }
    return true;
  }

  /// 记账一次失败；脚本级异常直接升级为本会话永久失败。
  void _noteSourceFailure(String key, Object error) {
    // 上游服务态错误由源级短冷却接管，不写入歌曲级判死账。
    if (_isUpstreamServiceError(error.toString())) return;
    final now = DateTime.now();
    final firstAt = _sourceFailureFirstAt[key];
    if (firstAt == null || now.difference(firstAt) > _sourceFailureWindow) {
      _sourceFailureFirstAt[key] = now;
      _sourceFailureCounts[key] = 1;
    } else {
      _sourceFailureCounts[key] = (_sourceFailureCounts[key] ?? 0) + 1;
    }
    if (_isPermanentSourceError(error.toString())) {
      _sourcePermanentFailures.add(key);
    }
    _pruneSourceFailureLedger();
  }

  /// 脚本级不可恢复错误：脚本内部数据结构缺失/调用了不存在的方法，
  /// 换音质、换解析路径、重试都会复现同一异常，只浪费解析预算。
  static bool _isPermanentSourceError(String message) {
    final m = message.toLowerCase();
    return m.contains('cannot read property') ||
        m.contains('cannot read properties') ||
        m.contains('is not a function') ||
        m.contains('is not defined') ||
        m.contains('undefined is not an object') ||
        m.contains('null is not an object');
  }

  /// 上游服务态错误：插件背后的取流网关整段不可用（lx-cit 的
  /// 「取流服务准备中」、上游 5xx、限速）。换音质、换歌曲、重试都不会
  /// 恢复，只能等服务端补货；这类错误不能计入歌曲级判死账。
  static bool _isUpstreamServiceError(String message) {
    final m = message.toLowerCase();
    return m.contains('取流服务准备中') ||
        m.contains('服务准备中') ||
        m.contains('请求过速') ||
        m.contains('rate limit') ||
        m.contains('too many requests') ||
        m.contains('bad gateway') ||
        m.contains('service unavailable') ||
        m.contains('upstream service') ||
        m.contains('网关错误');
  }

  /// 源级上游冷却键：同一插件下同一平台的取流通道是同一条上游链路。
  String _upstreamServiceKey(EnabledMusicPlugin plugin, String source) =>
      'upstream|${plugin.id}|$source';

  bool _upstreamServiceBlocked(String key) {
    final until = _upstreamServiceCooldownUntil[key];
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    _upstreamServiceCooldownUntil.remove(key);
    return false;
  }

  void _noteUpstreamServiceFailure(String key, Object error) {
    final now = DateTime.now();
    _upstreamServiceCooldownUntil[key] = now.add(_upstreamServiceCooldown);
    _upstreamServiceCooldownUntil.removeWhere((_, until) => until.isBefore(now));
    if (_upstreamServiceCooldownUntil.length > _upstreamServiceScopeLimit) {
      _upstreamServiceCooldownUntil.clear();
    }
    AppLogStore.instance.add(
      '[播放链路] 上游取流服务暂不可用（$key），该源 '
      '${_upstreamServiceCooldown.inSeconds}s 内跳过：'
      '${_friendlyError(error.toString())}',
      level: AppLogLevel.info,
    );
  }

  /// 账本自清理：过期条目 + 超量丢最旧，防止账本自身变成内存增长点。
  void _pruneSourceFailureLedger() {
    if (_sourceFailureFirstAt.length <= _sourceFailureLedgerLimit &&
        _sourcePermanentFailures.length <= _sourceFailureLedgerLimit) {
      return;
    }
    final cutoff = DateTime.now().subtract(_sourceFailureWindow);
    final expired = <String>[
      for (final entry in _sourceFailureFirstAt.entries)
        if (entry.value.isBefore(cutoff)) entry.key,
    ];
    for (final key in expired) {
      // 过期只清计数窗口；脚本级永久失败标记保留（本会话不再重试同一格）。
      _sourceFailureFirstAt.remove(key);
      _sourceFailureCounts.remove(key);
    }
    // 超量淘汰按 firstAt 显式取最旧：Map 的迭代顺序是「首次插入」顺序，
    // 而同一 key 命中后只更新计数、不重排，插入顺序并不等于最早失败时刻。
    while (_sourceFailureFirstAt.length > _sourceFailureLedgerLimit) {
      String? oldest;
      DateTime? oldestAt;
      for (final entry in _sourceFailureFirstAt.entries) {
        if (oldestAt == null || entry.value.isBefore(oldestAt)) {
          oldestAt = entry.value;
          oldest = entry.key;
        }
      }
      if (oldest == null) break;
      _sourceFailureFirstAt.remove(oldest);
      _sourceFailureCounts.remove(oldest);
    }
    if (_sourcePermanentFailures.length > _sourceFailureLedgerLimit) {
      // 永久失败标记无时间信息可淘汰；命中的格子异常地多时整体清空，
      // 用「下次失败重新标记」换内存确定性，避免它自己变成增长点。
      _sourcePermanentFailures.clear();
    }
  }

  /// 【P0-2】单曲解析预算判定：上游调用次数或总耗时任一超限即放弃。
  bool _lxResolveBudgetExceeded(Stopwatch stopwatch, int upstreamCalls) {
    return upstreamCalls >= _lxResolveMaxUpstreamCalls ||
        stopwatch.elapsed >= _lxResolveBudget;
  }

  /// 校验直链是否真实可用：上游无货时部分 LX 源返回 code=200 但 url 仅剩
  /// host（形如 https://aqqmusic.tc.qq.com/ 的空路径假直链）。host-only
  /// 的 URL 必须视为该档音质失败并降级重试，不能当成功直链交给播放器。
  static bool _hasUrlPath(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return false;
    return uri.path.trim().length > 1;
  }

  /// 假音质嗅探的码率下限（bps）：LX 源（ikun/聆澜等）要 320k 实发 128k
  /// 时魔数仍是 mp3，只能靠 Content-Range 总长 ÷ 时长估算平均码率拦截。
  static const Map<String, int> _qualityMinBitrateBps = {
    '320k': 224000,
    'hires': 224000,
  };

  /// 汽水（qs）族音源判定：搜索平台码与订阅源别名混用，需全部覆盖。
  /// 洛雪（lx）订阅源回传的平台名可能是短码 qs、别名 sd/soda、全名
  /// qishui/qishuimusic，也可能是中文「汽水」；直链还可能落在订阅源自建
  /// 中转域名上。任一命中都按汽水处理，避免真实无损档被魔数嗅探误杀。
  static bool _isQishuiLikeSource(String? source, String url) {
    final s = (source ?? '').trim().toLowerCase();
    if (s.isEmpty) {
      // 无平台信息时退回只看 URL。
    } else if (s == 'qs' ||
        s == 'sd' ||
        s == 'soda' ||
        s == 'qishui' ||
        s.contains('qishui') ||
        s.contains('soda') ||
        s.contains('汽水')) {
      return true;
    }
    final u = url.toLowerCase();
    return u.contains('qishui') || u.contains('/luna/') || u.contains('soda');
  }

  /// 加密容器直链：QQ 音乐 .mflac/.mgg 等明文头不是 fLaC，必须先解密
  /// 才成立，按魔数嗅探必然误判成假音质。
  static bool _isEncryptedAudioUrl(String url) =>
      RegExp(r'\.(mflac|mflac0|mgg|mgg1|mgg0)(\?|#|$)')
          .hasMatch(url.toLowerCase());

  /// Ogg 容器承载 FLAC 无损流（Ogg FLAC 映射首个包以 0x7F 'FLAC' 开头，
  /// 部分实现写 'fLaC'）。汽水无损档即以此封装下发，只看容器头会误判。
  static bool _looksOggFlac(List<int> bytes) {
    if (bytes.length < 4) return false;
    final isOgg = bytes[0] == 0x4F &&
        bytes[1] == 0x67 &&
        bytes[2] == 0x67 &&
        bytes[3] == 0x53;
    if (!isOgg) return false;
    for (var i = 0; i + 4 <= bytes.length; i++) {
      if (bytes[i] == 0x7F &&
          bytes[i + 1] == 0x46 &&
          bytes[i + 2] == 0x4C &&
          bytes[i + 3] == 0x41) {
        return true;
      }
      if (bytes[i] == 0x66 &&
          bytes[i + 1] == 0x4C &&
          bytes[i + 2] == 0x61 &&
          bytes[i + 3] == 0x43) {
        return true;
      }
    }
    return false;
  }

  /// 假音质嗅探：上游无货时部分 LX 源仍返回可播 URL，但实际下发低音质
  /// 文件（要 flac 给 mp3/m4a、要 320k 给 128k）。
  /// - flac 系档位：Range 拉前 64 字节验 `fLaC` 魔数（含 Ogg FLAC 容器），
  ///   不符即假；
  /// - 320k/hires：用 Content-Range 总长与歌曲时长估算平均码率，
  ///   低于下限（224kbps，128k/192k 假货均拦）即假。
  /// - 汽水（qs）直链与加密容器（.mflac/.mgg）豁免硬判，只保留可达性
  ///   校验：前者多为 Ogg 容器且 CDN 常忽略 Range，后者需解密后才成立，
  ///   硬判会把真实可播的无损档误杀（播放降档、下载误报「所选无损不可用」）。
  /// 嗅探失败（不支持 Range/网络抖动/无时长）一律放行，不误伤可用直链。
  Future<bool> _verifyLxQualityReal(
    String url,
    String quality,
    int? durationMs, {
    String? source,
  }) async {
    final q = quality.toLowerCase();
    final wantsFlac = q.contains('flac');
    final minBps = _qualityMinBitrateBps[q];
    if (!wantsFlac && minBps == null) return true;
    final uri = Uri.tryParse(url);
    if (uri == null) return true;
    final exempt =
        _isEncryptedAudioUrl(url) || _isQishuiLikeSource(source, url);
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4)
        ..autoUncompress = false;
      final request = await client.getUrl(uri)
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-63')
        ..headers.set(HttpHeaders.userAgentHeader, 'xyplayer');
      final response =
          await request.close().timeout(const Duration(seconds: 6));
      final contentRange = response.headers.value('content-range');
      final bytes = <int>[];
      // break 跳出 await-for 会自动 cancel 订阅并断开连接（拿到魔数即止，
      // 防止服务器忽略 Range 时把整个文件体拖进内存）。
      await for (final chunk in response) {
        bytes.addAll(chunk.take(64 - bytes.length));
        if (bytes.length >= 64) break;
      }
      if (exempt) {
        // 豁免路径只要求「能取到真实字节」，不再按内容判真伪。
        return bytes.isNotEmpty;
      }
      if (wantsFlac) {
        final isFlac = bytes.length >= 4 &&
            bytes[0] == 0x66 &&
            bytes[1] == 0x4C &&
            bytes[2] == 0x61 &&
            bytes[3] == 0x43;
        if (!isFlac && !_looksOggFlac(bytes)) return false;
      }
      if (minBps != null &&
          contentRange != null &&
          durationMs != null &&
          durationMs > 30000) {
        final total = int.tryParse(
            RegExp(r'/(\d+)$').firstMatch(contentRange)?.group(1) ?? '');
        if (total != null && total > 0) {
          final bps = total * 8 * 1000 ~/ durationMs;
          if (bps < minBps) return false;
        }
      }
      return true;
    } catch (_) {
      return true;
    } finally {
      client?.close(force: true);
    }
  }

  /// 直链可达性探测（死链拦截）。
  ///
  /// 背景：墨澜等聚合源的落月后端直链池不稳定（有时返回腾讯官方 CDN，
  /// 有时返回无响应的裸 IP），死链会安然通过假音质嗅探（[_verifyLxQualityReal]
  /// 把连接失败当「通过」），直到 setUrl 15s 超时才报错，用户看到的只有
  /// 一句含糊的 TimeoutException。这里在解析层对明文直链做一次快速
  /// connect+Range 探测：连不上（TCP/超时级失败）即判死链。HTTP 4xx/5xx
  /// 算可达——服务器活着，鉴权/时效类错误由既有错误链处理。
  /// 探测成本：正常 CDN connect 几十毫秒，仅明文直链执行一次。
  Future<bool> _probeUrlReachable(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return true;
    if (uri.host == '127.0.0.1' || uri.host == 'localhost') return true;
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4)
        ..autoUncompress = false;
      final request = await client.getUrl(uri)
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-31')
        ..headers.set(HttpHeaders.userAgentHeader, 'xyplayer');
      final response =
          await request.close().timeout(const Duration(seconds: 6));
      // 拿到响应头即可，立即销毁连接，不读 body。
      response.detachSocket().then<void>(
        (socket) => socket.destroy(),
        onError: (_) {},
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// 死链 host 短名单：探测失败的 host 记入，TTL 内同 host 直链直接按
  /// 死链处理（跳过重复探测的 4s 等待），过期自动移出。
  static const Duration _deadLinkHostTtl = Duration(minutes: 30);
  static const int _deadLinkHostLimit = 16;
  final Map<String, DateTime> _deadLinkHosts = {};

  bool _isDeadLinkHost(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (host.isEmpty) return false;
    final at = _deadLinkHosts[host];
    if (at == null) return false;
    if (DateTime.now().difference(at) > _deadLinkHostTtl) {
      _deadLinkHosts.remove(host);
      return false;
    }
    return true;
  }

  void _markDeadLinkHost(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (host.isEmpty) return;
    _deadLinkHosts[host] = DateTime.now();
    while (_deadLinkHosts.length > _deadLinkHostLimit) {
      _deadLinkHosts.remove(_deadLinkHosts.keys.first);
    }
  }

  /// 死链重试时屏蔽的后端端点：baimusic 的取流接口。实测（2026-12）它
  /// 返回的直链指向无响应的裸 IP（106.0.55.102:80），是聚合源死链的
  /// 实际来源；屏蔽后插件回退到落月 v3（直链池为腾讯官方 CDN，可达）。
  /// 注意屏蔽列表不能加落月 v3：其直链池主体健康，屏蔽只会误伤。
  /// 按路径匹配，不影响其他后端。
  static const List<String> _deadLinkBackendBlockList = [
    'baimusic/qqhoturl.php',
  ];

  /// 重载 LX 插件实例：销毁运行时内的旧实例（脚本内存的 URL 缓存与
  /// 后端轮换状态一并清空）后重新装载。脚本缓存如墨澜的 20 分钟 URL
  /// 缓存会吞掉 blockUrls 屏蔽重试（实测第二次调用 0 请求原样返回死链），
  /// 唯有重建实例才能让屏蔽真正生效。
  Future<void> _reloadLxPluginInstance(EnabledMusicPlugin plugin) async {
    final id = jsonEncode(plugin.id);
    _runtime?.evaluate('__xyDisposeLxPlugin($id)');
    _loadedLx.remove(plugin.id);
    final source = await _loadPluginSource(plugin);
    final result = _runtime!.evaluate(
      '__xyLoadLxPlugin($id,${jsonEncode(source)},null,true)',
      sourceUrl: p.basename(plugin.path),
    );
    if (result.isError) {
      throw Exception(_friendlyError(result.stringResult));
    }
    final decoded = _decodeResult(result.stringResult);
    if (decoded is! Map || decoded['ok'] != true) {
      throw Exception('LX 插件重载失败');
    }
    _loadedLx.add(plugin.id);
  }

  /// 上述两张表都按歌曲/插件维度常驻，长时间在线播放会持续累积；
  /// 加硬上限并按插入顺序淘汰最旧条目，避免常驻内存随播放时长攀升。
  static const int _neteaseTrackMetaCacheLimit = 256;
  static const int _qualityDiscoveryCacheLimit = 64;

  /// 卡顿修复方案①：预取探测逐档之间的间隔（毫秒）。逐档 musicUrl 是
  /// 每档一次完整网络解析，背靠背连发会把出口带宽和 QuickJS 引擎一起
  /// 占满，起播/续缓冲阶段直接被拖成卡顿；留一点间隔把探测摊平。
  static const int _qualityProbeGapMs = 260;

  /// 挂起待探测队列的硬上限：只在缓冲未达标时暂存，避免常驻内存。
  static const int _deferredQualityProbeLimit = 6;

  /// 已解析播放源的短时缓存：同一首歌曲短时间内重复播放（切歌回切、
  /// 下一首预取）时直接复用 URL，跳过插件网络解析。音源返回的 CDN
  /// 地址普遍只有几分钟时效，TTL 取保守的 5 分钟，并限制条目数量。
  static const Duration _mediaSourceCacheTtl = Duration(minutes: 5);
  static const int _mediaSourceCacheMaxEntries = 12;

  /// 已播过的直链复用窗口：超过这个时长就不再「原样复用」。
  ///
  /// 真机症状（本次修复的目标）：一首歌自然播完 → 已切到下一曲 → 用户点
  /// 回刚才那首，界面转半天才出声。原因是回播时命中了本条缓存，下发的却
  /// 是「整首歌播放之前」解析出来的 CDN 直链——多数平台签名只有几分钟
  /// 时效，正好一首歌的时长就把它熬到失效边界。于是起播先用一条注定
  /// 失败的地址去建连（代理等上游、setUrl 还有 15s 超时），失败后才失效
  /// 缓存重新解析，用户感受就是「总是等半天」。
  ///
  /// 这里给「已提交播放过」的条目加一个 90 秒的复用窗：窗内（刚开播马上
  /// 重播、暂停后续播）照旧复用；超窗则重新向插件解析一次，拿新鲜直链。
  /// 预取结果没被消费过（consumedAt == null），不受此限，切歌仍然秒开。
  static const Duration _mediaSourceConsumedReuseWindow =
      Duration(seconds: 90);
  final Map<String, _MediaSourceCacheEntry> _mediaSourceCache = {};

  // 【P0-1】解析失败账本：同一 (插件|歌曲|音质) 反复失败时不再重跑档位链。
  //
  // 现象：LX 脚本级错误（cannot read property 'mdN' of undefined）与上游
  // 无货都属于「重试也不会变」的确定性失败，而播放器的失败策略链（重试 /
  // 降档 / 换源 / 下一首）会把整条 8 档 × 2 路解析重跑一遍，单曲可放大
  // 到上千次上游请求；荣耀机日志里 93 条「LX解析失败」即由此放大而来，
  // 同时是 RSS 阶梯上涨的主因之一。
  // 账本按时间窗口计数并带硬上限，避免自身变成新的常驻内存。
  static const Duration _sourceFailureWindow = Duration(seconds: 90);
  static const int _sourceFailureLedgerLimit = 256;
  static const int _sourceFailureRepeatLimit = 2;
  final Map<String, int> _sourceFailureCounts = {};
  final Map<String, DateTime> _sourceFailureFirstAt = {};
  // 脚本级不可恢复失败：换档、换路、重试都只会复现同一异常，本会话内
  // 直接跳过该 (插件|歌曲|音质)，不再占用解析预算。
  final Set<String> _sourcePermanentFailures = {};

  // 【P0-3】上游服务态错误短冷却：插件背后的取流网关整段不可用
  //（lx-cit 返回「取流服务准备中」、上游 5xx、请求过速）与歌曲、音质、
  // 解析路径都无关，换档重试不会恢复。旧实现把它当普通失败记账，
  // 两次就把整首歌判死进 90s 窗口，弹「解析该歌曲已连续失败」，
  // 既误导用户换源，也让这首歌在窗口内彻底不可用。
  // 这里改为源级短冷却：15s 内跳过该 (插件|平台) 源，过期自动重试。
  static const Duration _upstreamServiceCooldown = Duration(seconds: 15);
  static const int _upstreamServiceScopeLimit = 32;
  final Map<String, DateTime> _upstreamServiceCooldownUntil = {};

  // 【P0-2】单曲解析总预算：一次起播最多 12 次上游调用 / 20 秒。
  // 超出即放弃本次解析交上层换源，避免单曲把整条档位链跑穿（实测未缓存
  // 歌可跑 16+ 次上游请求，单曲耗时 20s+）。
  static const int _lxResolveMaxUpstreamCalls = 12;
  static const Duration _lxResolveBudget = Duration(seconds: 20);

  // 【P1-2】同一插件连续整体失败（整条梯子都没解析出地址）的次数：
  // 达到阈值说明 JS 侧脚本内部状态或运行时堆已劣化，重建 QuickJS 运行时
  // 一次性回收（代价是下次解析需重新加载脚本，数百 ms）。
  static const int _lxRuntimeRecycleStreak = 5;
  int _lxResolveFailureStreak = 0;

  /// 已把插件源码同步给常驻 worker 的插件集合：worker 收到源码后会在
  /// 自身缓存（pluginSources），后续请求无需重复携带——每次搜索/切歌
  /// 都跨 isolate 同步拷贝数百 KB 源码字符串，会在低端机（32 位）主
  /// isolate 上造成可感知的卡顿。worker 崩溃重启后集合清空重新同步。
  final Set<String> _pluginSourceSyncedToWorker = {};

  bool get _runsPluginsInBackground =>
      httpClient == null && runtimeBootstrap == null;

  /// 常驻 worker 的「预热」伪操作名：worker 收到后只初始化自己的
  /// QuickJS 运行时，不加载插件、不发网络请求。真实插件操作名都由
  /// 具体插件方法名给出（search / getMusicUrl …），不会与它撞名。
  static const String _warmupWorkerOperation = '__warmup_runtime';

  Future<void> _ensureRuntime() => _initializing ??= _initializeRuntime();

  Future<void> _initializeRuntime() async {
    final runtime = getJavascriptRuntime(
      xhr: false,
      extraArgs: const {'stackSize': 4 * 1024 * 1024},
    );
    try {
      xhrSetHttpClient(httpClient ?? _PluginProxyHttpClient());
      runtime.enableXhr();
      final bootstrap =
          runtimeBootstrap ??
          await rootBundle.loadString('assets/plugin_runtime.js');
      final result = runtime.evaluate(
        bootstrap,
        sourceUrl: 'xy_plugin_runtime.js',
      );
      if (result.isError) throw Exception(result.stringResult);
      final wrapTimers = runtime.evaluate(timerCompatibilityShim);
      if (wrapTimers.isError) {
        throw Exception(wrapTimers.stringResult);
      }
      final lxBootstrap =
          runtimeLxBootstrap ??
          await rootBundle.loadString('assets/lx_plugin_runtime.js');
      final lxResult = runtime.evaluate(
        lxBootstrap,
        sourceUrl: 'xy_lx_plugin_runtime.js',
      );
      if (lxResult.isError) throw Exception(lxResult.stringResult);
      // v2 适配层必须早于任何插件加载：它把 apiVersion 2 插件包成 MusicFree
      // 形状的门面并注册进 __xyLoadMusicFreePlugin 的实例表，后续调用复用
      // 既有的 __xyCallMusicFreePlugin 通道。
      final v2Bootstrap =
          runtimeV2Bootstrap ??
          await rootBundle.loadString('assets/baka_v2_adapter.js');
      final v2Result = runtime.evaluate(
        v2Bootstrap,
        sourceUrl: 'xy_v2_plugin_adapter.js',
      );
      if (v2Result.isError) throw Exception(v2Result.stringResult);
      _runtime = runtime;
    } catch (_) {
      runtime.dispose();
      _initializing = null;
      rethrow;
    }
  }

  Future<void> _ensurePlugin(EnabledMusicPlugin plugin) {
    // apiVersion 2 插件（module.exports={manifest,handlers} + createProvider）
    // 由适配层加载：适配层按 manifest.capabilities 裁剪出方法集后注册成
    // MusicFree 形状的门面，因此下面的 __xyCallMusicFreePlugin 调用链不用
    // 感知契约差异，既有 lx / musicfree / 惜梦插件行为不变。
    if (plugin.isBakaV2) return _ensureV2Plugin(plugin);
    if (_loaded.contains(plugin.id)) return Future.value();
    return _loadTasks
        .putIfAbsent(plugin.id, () async {
          await _ensureRuntime();
          final source = await _loadPluginSource(plugin);
          final code =
              '__xyLoadMusicFreePlugin('
              '${jsonEncode(plugin.id)},${jsonEncode(source)},'
              '${jsonEncode(jsonEncode(plugin.userVariables))})';
          final result = _runtime!.evaluate(
            code,
            sourceUrl: p.basename(plugin.path),
          );
          if (result.isError) {
            throw Exception(_friendlyError(result.stringResult));
          }
          final decoded = _decodeResult(result.stringResult);
          if (decoded is! Map) throw Exception('插件初始化返回格式无效');
          _loaded.add(plugin.id);
        })
        .whenComplete(() => _loadTasks.remove(plugin.id));
  }

  /// 加载 BakaMusic provider apiVersion 2 插件。
  ///
  /// 适配层负责解析 manifest / handlers / createProvider，按
  /// `manifest.capabilities` 裁剪可用方法（未声明的能力不生成门面方法，调用时
  /// 直接报「插件未提供 X() 方法」，与既有契约的降级语义一致），并把用户变量
  /// 与 sdk（request / storage / env）注入插件。
  Future<void> _ensureV2Plugin(EnabledMusicPlugin plugin) {
    if (_loadedV2.contains(plugin.id)) return Future.value();
    return _loadTasks
        .putIfAbsent('${plugin.id}:v2', () async {
          await _ensureRuntime();
          final source = await _loadPluginSource(plugin);
          final result = _runtime!.evaluate(
            '__xyLoadV2Plugin(${jsonEncode(plugin.id)},'
            '${jsonEncode(source)},'
            '${jsonEncode(jsonEncode(plugin.userVariables))})',
            sourceUrl: p.basename(plugin.path),
          );
          if (result.isError) {
            throw Exception(_friendlyError(result.stringResult));
          }
          final decoded = _decodeResult(result.stringResult);
          if (decoded is! Map || decoded['ok'] != true) {
            final reason = decoded is Map ? decoded['error'] : null;
            final detail = reason == null
                ? '适配层返回格式无效'
                : _friendlyError('$reason');
            throw Exception('插件「${plugin.name}」初始化失败：$detail');
          }
          _loadedV2.add(plugin.id);
          // provider 只声明 media.prepare 时，真正产出播放地址的是另一个
          // resolver 脚本；把同目录里能承接该 sourceId 的解密器一并装载，
          // 适配层的绑定层才能完成 prepare → resolve 的接线。
          if (decoded['needsResolver'] == true &&
              '${decoded['resolverId'] ?? ''}'.trim().isEmpty) {
            await _ensureV2Resolver(
              plugin,
              '${decoded['sourceId'] ?? ''}'.trim(),
            );
          }
        })
        .whenComplete(() => _loadTasks.remove('${plugin.id}:v2'));
  }

  /// 为只声明 `media.prepare` 的 v2 provider 找到并加载解密器（resolver）。
  ///
  /// v2 契约把加密源的播放拆成两个实体：provider 产播放上下文，resolver
  /// 用 `media.resolve` 把上下文换成真实地址，两者的配对依据是
  /// `provider.manifest.sourceId` ∈ `resolver.manifest.sources`。宿主只加载
  /// 用户启用的那一个脚本，于是只启用 provider 时既没有 `media.resolve`
  /// 也没有播放门面，Baka[T] 这类源必然「无声」。这里在插件目录内按
  /// sourceId 找可承接的解密器，找到即装入同一运行时（不改变用户的启用
  /// 列表，仅补齐依赖）。
  Future<void> _ensureV2Resolver(
    EnabledMusicPlugin provider,
    String sourceId,
  ) async {
    if (sourceId.isEmpty) return;
    if (!_resolverLookups.add('${provider.id}|$sourceId')) return;
    final directory = Directory(p.dirname(provider.path));
    if (!directory.existsSync()) return;
    Map<String, Map<String, String>> savedVariables = const {};
    try {
      final prefs = await SharedPreferences.getInstance();
      savedVariables = readPluginUserVariables(prefs);
    } catch (_) {
      // 读不到用户变量时按空变量加载：解密器一般不需要配置。
    }
    final files = directory.listSync().whereType<File>().toList();
    for (final file in files) {
      if (p.extension(file.path).toLowerCase() != '.js') continue;
      final id = p.basenameWithoutExtension(file.path);
      if (id == provider.id) continue;
      String source;
      try {
        source = await file.readAsString();
      } catch (_) {
        continue;
      }
      // 静态快筛：目录里可能有几十个插件，只用正则判断契约类型，
      // 命中后才进 QuickJS 求值 manifest。
      if (!PluginMetadata.parse(source).isBakaV2) continue;
      final inspected = _inspectV2Plugin(id, source);
      if (inspected == null) continue;
      if (inspected['kind'] != 'resolver') continue;
      final sources = inspected['sources'];
      if (sources is! List) continue;
      if (!sources.map((item) => '$item').contains(sourceId)) continue;
      // 用户本就启用了这个解密器（只是加载顺序排在 provider 之后）：
      // 绑定层是运行时动态查找，无需重复装载。
      if (_loadedV2.contains(id)) return;
      final result = _runtime!.evaluate(
        '__xyLoadV2Plugin(${jsonEncode(id)},'
        '${jsonEncode(source)},'
        '${jsonEncode(jsonEncode(savedVariables[id] ?? const <String, String>{}))})',
        sourceUrl: p.basename(file.path),
      );
      if (result.isError) continue;
      final info = _decodeResult(result.stringResult);
      if (info is! Map || info['ok'] != true) continue;
      _loadedV2.add(id);
      return;
    }
  }

  /// 求值单个脚本的 manifest（不注册门面、不建 SDK 会话），用于在加载前
  /// 判断某个插件是不是能承接指定 sourceId 的 resolver。
  Map<String, dynamic>? _inspectV2Plugin(String id, String source) {
    final runtime = _runtime;
    if (runtime == null) return null;
    final result = runtime.evaluate(
      '__xyV2InspectPlugin(${jsonEncode(id)},${jsonEncode(source)})',
      sourceUrl: '$id.inspect.js',
    );
    if (result.isError) return null;
    final decoded = _decodeResult(result.stringResult);
    if (decoded is! Map || decoded['ok'] != true) return null;
    return Map<String, dynamic>.from(decoded);
  }

  Future<String> _loadPluginSource(EnabledMusicPlugin plugin) {
    final bundled = pluginSources[plugin.id];
    if (bundled != null) return Future.value(bundled);
    if (plugin.id == bilibiliProPluginId &&
        plugin.path == builtInBilibiliPluginAsset) {
      return rootBundle.loadString(builtInBilibiliPluginAsset);
    }
    return _pluginSourceTasks.putIfAbsent(
      plugin.id,
      () async {
        // 插件文件可能在订阅更新/去重合并后被重写或删除，而探索页等
        // 缓存仍持有旧插件对象。文件缺失时给出可操作的提示，而不是
        // 抛出裸 PathNotFoundException。
        final file = File(plugin.path);
        if (!await file.exists()) {
          throw Exception(
            '插件「${plugin.name}」的脚本文件已不存在（可能刚被音源更新'
            '或卸载），请刷新页面或到 设置 → 插件 重新启用后重试',
          );
        }
        return file.readAsString();
      },
    );
  }

  /// 运行时 `inited` 上报的平台清单（插件 id → 声明平台），进程内只探测一次。
  final Map<String, List<String>> _lxRuntimeDeclared = {};
  final Set<String> _lxRuntimeDeclaredProbed = {};

  /// 解析洛雪插件**实际支持**的搜索平台：判定权归运行时 `inited`。
  ///
  /// 分层规则：
  ///  - 官方六源（[kLxOfficialSources]）以内：以运行时 `inited.sources` 为
  ///    准——插件没上报的平台即视为不支持。静态正则推断常常把「脚本里
  ///    出现过的常量名」误当成平台，判定权交给脚本自报才与官方 preload
  ///    的 `handleInit` 一致；
  ///  - 官方六源以外（`qs`/`jo`/`bili`）：官方契约里没有这三家，插件侧
  ///    只能靠宿主能力，仍按静态声明 + [kHostLxSearchSources] 兜底；
  ///  - 运行时拿不到 `inited`（脚本初始化失败/超时/引擎不可用）：整体退回
  ///    静态探测结果 [EnabledMusicPlugin.lxSources]，再退回宿主能力表。
  Future<List<String>> resolveLxSearchSources(EnabledMusicPlugin plugin) async {
    final staticSources = plugin.lxSources.isEmpty
        ? kHostLxSearchSources
        : plugin.lxSources;
    final runtime = await _probeLxRuntimeDeclared(plugin);
    // 拿不到声明，或脚本上报的平台被官方白名单全部裁掉（非官方契约写法）：
    // 都视为「运行时没有可用判定」，整体退回静态/宿主能力。
    if (runtime == null || runtime.isEmpty) return staticSources;
    final hostExtras = [
      for (final id in staticSources)
        if (!kLxOfficialSources.contains(id)) id,
    ];
    final declared = [
      for (final id in kHostLxSearchSources)
        if (runtime.contains(id)) id,
    ];
    final merged = <String>[...declared, ...hostExtras];
    return merged.isEmpty ? staticSources : merged;
  }

  /// 探测（并缓存）插件运行时 `inited` 声明的平台；返回 null 表示拿不到。
  Future<List<String>?> _probeLxRuntimeDeclared(
    EnabledMusicPlugin plugin,
  ) async {
    if (!plugin.isLx) return null;
    if (_lxRuntimeDeclaredProbed.contains(plugin.id)) {
      return _lxRuntimeDeclared[plugin.id];
    }
    _lxRuntimeDeclaredProbed.add(plugin.id);
    try {
      // 3s 上限：插件脚本首执行可能触发远端配置请求，不能让「读声明」
      // 把搜索入口拖住；超时即按拿不到处理，走静态兜底。
      await _ensureLxPlugin(plugin).timeout(const Duration(seconds: 3));
    } catch (error) {
      AppLogStore.instance.add(
        '[LX声明] ${plugin.name} 运行时初始化失败，平台判定退回静态探测：$error',
        level: AppLogLevel.warning,
      );
      return null;
    }
    final declared = await _readLxInitedSourceIds(plugin);
    if (declared != null) _lxRuntimeDeclared[plugin.id] = declared;
    return declared;
  }

  /// 读 `inited.sources` 的平台 key；`inited` 尚未到达时短等一次。
  Future<List<String>?> _readLxInitedSourceIds(
    EnabledMusicPlugin plugin,
  ) async {
    final id = jsonEncode(plugin.id);
    final runtime = _runtime;
    if (runtime == null) return null;
    try {
      final info = runtime.evaluate('__xyLxPluginInfo($id)');
      if (!info.isError) {
        final decoded = _decodeResult(info.stringResult);
        if (decoded is Map) {
          final ids = decoded['sourceIds'];
          if (ids is List && ids.isNotEmpty) {
            return [for (final item in ids) item.toString()];
          }
        }
      }
      // inited 是异步事件（聚合源要先拉远端配置），给一次短等；仍拿不到
      // 就按「无声明」处理交给静态兜底，避免搜索入口被插件初始化拖住。
      final promise = runtime.evaluate('__xyLxWaitInited($id,1500)');
      if (promise.isError) return null;
      final waited = await runtime.handlePromise(
        promise,
        timeout: const Duration(seconds: 2),
      );
      if (waited.isError) return null;
      final payload = _decodeResult(waited.stringResult);
      if (payload is! Map) return null;
      final sources = payload['sources'];
      if (sources is! Map) return const <String>[];
      return [for (final key in sources.keys) key.toString()];
    } catch (error) {
      AppLogStore.instance.add(
        '[LX声明] ${plugin.name} 读取 inited 失败：$error',
        level: AppLogLevel.warning,
      );
      return null;
    }
  }

  Future<void> _ensureLxPlugin(EnabledMusicPlugin plugin) {
    if (_loadedLx.contains(plugin.id)) return Future.value();
    return _loadTasks
        .putIfAbsent('${plugin.id}:lx', () async {
          await _ensureRuntime();
          final source = await _loadPluginSource(plugin);
          final result = _runtime!.evaluate(
            '__xyLoadLxPlugin(${jsonEncode(plugin.id)},${jsonEncode(source)})',
            sourceUrl: p.basename(plugin.path),
          );
          if (result.isError) {
            throw Exception(_friendlyError(result.stringResult));
          }
          final decoded = _decodeResult(result.stringResult);
          if (decoded is! Map || decoded['ok'] != true) {
            throw Exception('LX 插件初始化返回格式无效');
          }
          _loadedLx.add(plugin.id);
        })
        .whenComplete(() => _loadTasks.remove('${plugin.id}:lx'));
  }

  Future<dynamic> _callLxOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> request, {
    List<String> blockUrls = const <String>[],
  }) {
    // 按 plugin.id 排队：LX 桥通过全局 globalThis.lx 切换当前插件，并发
    // 调用互踩全局状态（观测到第二首解析原样等待第一首 ~13.5s）；队列
    // 只把既有的隐式排队显式化，同时保证不同 LX 插件调用不交叉执行。
    final previous = _lxCallQueue[plugin.id] ?? Future<void>.value();
    final task = previous.then(
      (_) => _callLxOnCurrentIsolateLocked(
        plugin,
        request,
        blockUrls: blockUrls,
      ),
    );
    _lxCallQueue[plugin.id] = task.then(
      (_) {},
      onError: (_) {},
    );
    return task;
  }

  Future<dynamic> _callLxOnCurrentIsolateLocked(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> request, {
    List<String> blockUrls = const <String>[],
  }) async {
    // 出队后真正执行前复查熔断：排队期间同插件前一个调用已失败并建立
    // 熔断时（观测到第二个调用排队 13s 后又白等 20s 超时），这里直接
    // 抛错让上层立即换源，不再白撞死服务器。
    if (_lxCircuitOpen(plugin)) {
      throw Exception(
        '音源「${plugin.name}」近期解析失败（连接/鉴权类），已临时跳过（稍后自动重试）',
      );
    }
    _activeRuntimeOperations++;
    final stopwatch = Stopwatch()..start();
    final action = request['action']?.toString() ?? '';
    try {
      final ensureStopwatch = Stopwatch()..start();
      await _ensureLxPlugin(plugin);
      if (ensureStopwatch.elapsedMilliseconds > 500) {
        AppLogStore.instance.add(
          '[播放链路] LX插件加载 ${plugin.name} '
          '${ensureStopwatch.elapsedMilliseconds}ms',
        );
      }
      final expression =
          '__xyCallLxPlugin(${jsonEncode(plugin.id)},'
          '${jsonEncode(request)},'
          '${jsonEncode(blockUrls)})';
      final promise = _runtime!.evaluate(expression);
      if (promise.isError) {
        throw Exception(_friendlyError(promise.stringResult));
      }
      final result = await _runtime!.handlePromise(
        promise,
        // 12s：单次 LX 调用的硬上限。插件 JS 自身的网络经 8s HTTP 客户端
        // 掐断，但一次调用可能串多个请求，12s 兜底；再长只会让整条
        // 解析链（多插件×多音质）把起播拖到分钟级。
        timeout: const Duration(seconds: 12),
      );
      if (result.isError) {
        throw Exception(_friendlyError(result.stringResult));
      }
      if (stopwatch.elapsedMilliseconds > 3000) {
        AppLogStore.instance.add(
          '[播放链路] LX调用 ${plugin.name} $action '
          '${stopwatch.elapsedMilliseconds}ms（>3s）',
        );
      }
      return _decodeResult(result.stringResult);
    } finally {
      _activeRuntimeOperations--;
      if (_activeRuntimeOperations == 0 && _disposeRequested) {
        _disposeNow();
      }
    }
  }

  Future<dynamic> _callOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    String method,
    List<dynamic> args, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    _activeRuntimeOperations++;
    try {
      await _ensurePlugin(plugin);
      final expression =
          '__xyCallMusicFreePlugin('
          '${jsonEncode(plugin.id)},${jsonEncode(method)},${jsonEncode(jsonEncode(args))})';
      final promise = _runtime!.evaluate(expression);
      if (promise.isError) {
        throw Exception(_friendlyError(promise.stringResult));
      }
      final result = await _runtime!.handlePromise(
        promise,
        timeout: timeout,
      );
      if (result.isError) {
        throw Exception(_friendlyError(result.stringResult));
      }
      final decoded = _decodeResult(result.stringResult);
      if (decoded is! Map) throw Exception('插件返回格式无效');
      if (decoded['ok'] != true) {
        throw Exception(
          _friendlyError(decoded['error']?.toString() ?? '插件调用失败'),
        );
      }
      return decoded['data'];
    } finally {
      _activeRuntimeOperations--;
      if (_activeRuntimeOperations == 0 && _disposeRequested) {
        _disposeNow();
      }
    }
  }

  Future<dynamic> _runPluginOperation(
    EnabledMusicPlugin plugin,
    String operation,
    dynamic payload,
  ) async {
    final pluginSource = await _loadPluginSource(plugin);
    // 源码只需同步一次：worker 收到请求时会先写入自身缓存再执行操作，
    // 因此 run() 成功返回即可标记已同步；尚未同步时才携带全量源码，
    // 避免每次请求都在主 isolate 上同步拷贝大字符串。
    final sourceAlreadySynced = _pluginSourceSyncedToWorker.contains(
      plugin.id,
    );
    Object? reply;
    try {
      final worker = await _ensurePluginWorker();
      reply = await worker.run(<String, Object?>{
        'operation': operation,
        'pluginId': plugin.id,
        'pluginName': plugin.name,
        'pluginPath': plugin.path,
        'pluginSource': sourceAlreadySynced ? '' : pluginSource,
        // 后台 isolate 里的 EnabledMusicPlugin 需重建，契约标记必须随请求带过去，
        // 否则 v2 插件会被当成 MusicFree 插件加载而报「未提供 search() 方法」。
        'isBakaV2': plugin.isBakaV2,
        'userVariables': jsonEncode(plugin.userVariables),
        'payload': jsonEncode(payload),
      });
      if (!sourceAlreadySynced) {
        _pluginSourceSyncedToWorker.add(plugin.id);
      }
    } on Exception {
      // 常驻工作 isolate 拉起失败或中途崩溃/卡死：回退到一次性
      // 冷启动 isolate，保证插件功能依然可用。
      return _runPluginOperationCold(plugin, operation, payload, pluginSource);
    }
    if (reply is! Map || reply['ok'] != true) {
      throw Exception(
        _friendlyError(
          (reply is Map ? reply['error'] : null)?.toString() ?? '后台插件调用失败',
        ),
      );
    }
    return reply['data'];
  }

  /// 一次性冷启动执行（常驻工作 isolate 不可用时的回退路径）。
  Future<dynamic> _runPluginOperationCold(
    EnabledMusicPlugin plugin,
    String operation,
    dynamic payload,
    String pluginSource,
  ) async {
    final bootstrap = await (_runtimeBootstrapTask ??= rootBundle.loadString(
      'assets/plugin_runtime.js',
    ));
    final lxBootstrap = await rootBundle.loadString(
      'assets/lx_plugin_runtime.js',
    );
    final v2Bootstrap = await (_v2BootstrapTask ??= rootBundle.loadString(
      'assets/baka_v2_adapter.js',
    ));
    final request = <String, String>{
      'operation': operation,
      'pluginId': plugin.id,
      'pluginName': plugin.name,
      'pluginPath': plugin.path,
      'pluginSource': pluginSource,
      'bootstrap': bootstrap,
      'lxBootstrap': lxBootstrap,
      'v2Bootstrap': v2Bootstrap,
      'isBakaV2': plugin.isBakaV2 ? '1' : '0',
      'userVariables': jsonEncode(plugin.userVariables),
      'payload': jsonEncode(payload),
    };
    final responseText = await Isolate.run(
      () => _executePluginOperationInBackground(request),
      debugName: 'music-plugin-${plugin.id}-$operation',
    );
    final response = jsonDecode(responseText);
    if (response is! Map) throw Exception('后台插件返回格式无效');
    if (response['ok'] != true) {
      throw Exception(
        _friendlyError(response['error']?.toString() ?? '后台插件调用失败'),
      );
    }
    return response['data'];
  }

  /// 惰性拉起常驻插件工作 isolate；已存在时直接复用。
  Future<_PluginWorker> _ensurePluginWorker() {
    final worker = _pluginWorker;
    if (worker != null) return Future.value(worker);
    return _pluginWorkerTask ??= _PluginWorker.spawn().then((spawned) {
      spawned.onDead = () {
        if (_pluginWorker == spawned) {
          _pluginWorker = null;
          _pluginWorkerTask = null;
          // 新 worker 的源码缓存为空，源码同步标记一并清空，
          // 下次调用重新携带全量源码。
          _pluginSourceSyncedToWorker.clear();
        }
      };
      _pluginWorker = spawned;
      return spawned;
    }).catchError((Object error) {
      _pluginWorkerTask = null;
      throw error;
    });
  }

  Future<List<PluginSearchSong>> search(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? lxSource,
  }) async {
    if (plugin.isLx) {
      return _searchLxPlugin(plugin, keyword, onlySource: lxSource);
    }
    if (plugin.isAnimemusic) {
      try {
        final animemusicSongs = await _searchAnimemusic(plugin, keyword);
        if (animemusicSongs.isEmpty) {
          AppLogStore.instance.add(
            '[插件搜索] ${plugin.name} 搜索"$keyword"返回空结果（后端空data）',
            level: AppLogLevel.warning,
          );
        }
        return animemusicSongs;
      } catch (error) {
        AppLogStore.instance.add(
          '[插件搜索] ${plugin.name} 搜索"$keyword"后端调用失败: '
          '${_friendlyError(error.toString())}',
          level: AppLogLevel.error,
        );
        rethrow;
      }
    }
    dynamic response;
    Object? pluginError;
    final bool isNetease = _isNeteaseMusicPlugin(plugin);
    // 网易云[T]无 cookie 走 weapi 搜索易被风控返回无 result 的响应或直接
    // 抛错；退避后重试一次通常即可命中（真机实测偶发，非稳定失败）。
    Future<dynamic> invokeSearch() => _runsPluginsInBackground
        ? _runPluginOperation(plugin, 'search', keyword)
        : _callOnCurrentIsolate(plugin, 'search', [
            keyword,
            1,
            'music',
          ]);
    Future<void> backoffRetry() async {
      await Future<void>.delayed(const Duration(milliseconds: 800));
      response = await invokeSearch();
      pluginError = null;
    }

    try {
      response = await invokeSearch();
    } catch (error) {
      AppLogStore.instance.add(
        '[插件搜索] ${plugin.name} 搜索"$keyword"插件调用异常: '
        '${_friendlyError(error.toString())}',
        level: AppLogLevel.error,
      );
      if (isNetease) {
        try {
          await backoffRetry();
        } catch (retryError) {
          AppLogStore.instance.add(
            '[插件搜索] ${plugin.name} 搜索"$keyword"重试仍失败: '
            '${_friendlyError(retryError.toString())}',
            level: AppLogLevel.error,
          );
          rethrow;
        }
      } else if (!_isQqMusicPlugin(plugin)) {
        rethrow;
      } else {
        pluginError = error;
      }
    }

    var list = _extractResultList(response);
    if (list.isEmpty && isNetease) {
      AppLogStore.instance.add(
        '[插件搜索] ${plugin.name} 搜索"$keyword"返回空，退避重试一次',
        level: AppLogLevel.warning,
      );
      try {
        await backoffRetry();
        list = _extractResultList(response);
      } catch (retryError) {
        AppLogStore.instance.add(
          '[插件搜索] ${plugin.name} 搜索"$keyword"重试仍失败: '
          '${_friendlyError(retryError.toString())}',
          level: AppLogLevel.error,
        );
        rethrow;
      }
    }
    if (list.isEmpty && _isQqMusicPlugin(plugin)) {
      try {
        list = await _searchQqWebFallback(keyword);
      } catch (fallbackError) {
        AppLogStore.instance.add(
          '[插件搜索] ${plugin.name} 搜索"$keyword"QQ备用接口失败: '
          '${_friendlyError(fallbackError.toString())}',
          level: AppLogLevel.error,
        );
        if (pluginError != null) {
          throw Exception(
            'QQ音乐搜索失败：${_friendlyError(pluginError.toString())}；'
            '备用接口失败：${_friendlyError(fallbackError.toString())}',
          );
        }
        rethrow;
      }
    }
    if (list.isNotEmpty &&
        (_isNeteaseMusicPlugin(plugin) || list.any(_looksLikeNeteaseTrack))) {
      list = await _backfillNeteaseTrackMeta(list);
    }
    var songs = list
        .map((raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, raw)))
        .toList();
    // 惜梦系插件搜索空结果兜底：baka 版脚本的 FALLBACK_BASE（站点根）
    // 部署上没有 API 路由，插件自身搜索会静默失败返回空，由宿主直连
    // 后端 music/search 补齐。
    if (songs.isEmpty && plugin.animemusicApi.trim().isNotEmpty) {
      try {
        songs = await _searchAnimemusic(plugin, keyword);
      } catch (_) {
        // 后端不可用时维持空结果，但必须留痕：惜梦系主搜索为空时
        // 兜底再失败 = 后端不可用，是用户侧"搜索失败"的关键线索。
        AppLogStore.instance.add(
          '[插件搜索] ${plugin.name} 搜索"$keyword"惜梦后端兜底失败（维持空结果）',
          level: AppLogLevel.warning,
        );
      }
    }
    // 听书类插件（如 one-酷我听书）声明仅支持 album 类型搜索，music
    // 类型永远为空；回退 album 搜索并把最相关专辑的全部章节展平为
    // 歌曲，让默认「歌曲」Tab 也能直接搜到可点播的章节。
    // 内置哔哩哔哩的 music/album 使用同一视频搜索，空结果无需再查。
    if (songs.isEmpty && plugin.path != builtInBilibiliPluginAsset) {
      try {
        final albums = await _searchMusicFreeType(plugin, keyword, 'album');
        if (albums.isNotEmpty) {
          final album = _toCatalogResult(
            plugin.id,
            albums.first,
            artist: false,
          );
          final chapters = await getAlbumSongs(plugin, album);
          if (chapters.isNotEmpty) return chapters;
        }
      } catch (_) {
        // album 兜底失败维持空结果。
      }
    }
    if (songs.isEmpty) {
      AppLogStore.instance.add(
        '[插件搜索] ${plugin.name} 搜索"$keyword"返回空结果（插件空data或解析为空）',
        level: AppLogLevel.warning,
      );
    }
    return songs;
  }

  /// 获取歌手详情中的歌曲，沿用桌面端的 getArtistWorks 逻辑。
  /// 插件未实现详情接口时才回退到按歌手名搜索。
  Future<List<PluginSearchSong>> getArtistSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult artist, {
    String? lxSource,
  }) async {
    if (_isBilibiliPlugin(plugin) || lxSource == 'bili') {
      return _getBilibiliArtistSongs(plugin, artist);
    }
    if (plugin.isLx) {
      return _searchLxPlugin(plugin, artist.title, onlySource: lxSource);
    }
    if (plugin.isAnimemusic) {
      // animemusic/1 单平台插件：suggest 结果带 animeSrc+id 时直连
      // 后端 music/artist 取热门歌曲（qishui 等平台后端未开放时接口
      // 返回空列表，回退按歌手名搜索）。
      final artistPlatform =
          artist.rawData['animeSrc']?.toString().trim() ?? '';
      final artistId = artist.rawData['id']?.toString().trim() ?? '';
      if (artistPlatform.isNotEmpty && artistId.isNotEmpty) {
        try {
          final songs = await _getAnimemusicArtistSongs(
            plugin,
            artistPlatform,
            artistId,
            name: artist.title,
          );
          if (songs.isNotEmpty) return songs;
        } catch (_) {
          // 后端不可用：回退按歌手名搜索。
        }
      }
      return _searchAnimemusic(plugin, artist.title);
    }
    // 惜梦系歌手热门歌曲：searchArtists 的 suggest 结果带 animeSrc+id，
    // 直连后端 music/artist 取热门歌曲（分页）。
    final artistPlatform = artist.rawData['animeSrc']?.toString().trim() ?? '';
    final artistId = artist.rawData['id']?.toString().trim() ?? '';
    if (artistPlatform.isNotEmpty &&
        artistId.isNotEmpty &&
        plugin.animemusicApi.trim().isNotEmpty) {
      final songs = await _getAnimemusicArtistSongs(
        plugin,
        artistPlatform,
        artistId,
        name: artist.title,
      );
      if (songs.isNotEmpty) return songs;
    }
    if (!plugin.mayHaveMethod('getArtistWorks')) {
      // 未适配/精简插件只实现 search + getMediaSource，调用缺失的详情
      // 方法会直接抛错；照 XianYu 逻辑改为按歌手名搜索回退。
      return search(plugin, artist.title);
    }
    try {
      Future<List<Map<String, dynamic>>> fetchPage(int page) async {
        final response = _runsPluginsInBackground
            ? await _runPluginOperation(plugin, 'getArtistWorks', {
                'rawData': artist.rawData,
                'page': page,
                'type': 'music',
              })
            : await _callOnCurrentIsolate(plugin, 'getArtistWorks', [
                artist.rawData,
                page,
                'music',
              ]);
        return _extractResultList(response);
      }

      final pages = <Map<String, dynamic>>[];
      final seenItemKeys = <String>{};
      Object? pageError;
      const maxPages = 1;
      for (var page = 1; page <= maxPages; page++) {
        late final List<Map<String, dynamic>> current;
        try {
          current = await fetchPage(page);
        } catch (error) {
          // 某些插件在后续页触发限流/接口错误；保留已经成功取得的
          // 页面，避免整个详情页回退到只返回 20 首的普通搜索结果。
          pageError = error;
          break;
        }
        if (current.isEmpty) break;
        final newItems = current
            .where((item) {
              final id =
                  item['bvid'] ??
                  item['aid'] ??
                  item['cid'] ??
                  item['videoId'] ??
                  item['id'] ??
                  item['songId'] ??
                  item['musicId'] ??
                  item['mid'];
              final identity = id?.toString().trim() ?? '';
              final description =
                  '${item['title'] ?? item['name'] ?? ''}|'
                  '${item['artist'] ?? item['author'] ?? ''}|'
                  '${item['duration'] ?? item['length'] ?? ''}';
              final key = identity.isNotEmpty ? identity : description;
              return seenItemKeys.add(key);
            })
            .toList(growable: false);
        if (newItems.isEmpty) break;
        pages.addAll(newItems);
      }
      var list = pages;
      if (list.isNotEmpty) {
        // 歌手作品接口与专辑接口同样可能缺封面（网易 hotSongs 的
        // al.picUrl 缺失时只剩数值 picId），这里与搜索路径保持一致补全。
        if (_isNeteaseMusicPlugin(plugin) || list.any(_looksLikeNeteaseTrack)) {
          list = await _backfillNeteaseTrackMeta(list);
        }
        return list
            .map(
              (raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, raw)),
            )
            .toList();
      }
      if (pageError != null) throw pageError;
    } catch (_) {
      // 与桌面端一致：详情接口不可用时回退到普通歌曲搜索。
    }
    return search(plugin, artist.title);
  }

  /// 获取专辑详情中的歌曲，沿用桌面端的 getAlbumInfo 逻辑。
  /// 插件未实现详情接口时才回退到按专辑名搜索并过滤。
  Future<List<PluginSearchSong>> getAlbumSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult album, {
    String? lxSource,
  }) async {
    if (plugin.isLx) {
      return _searchLxPlugin(plugin, album.title, onlySource: lxSource);
    }
    if (plugin.isAnimemusic) {
      // animemusic/1 单平台插件：suggest 结果带 animeSrc+id 时直连
      // 后端 music/album 取专辑曲目；空结果（qishui 等平台后端未
      // 开放）回退按专辑名搜索。
      final albumPlatform =
          album.rawData['animeSrc']?.toString().trim() ?? '';
      final albumId = album.rawData['id']?.toString().trim() ?? '';
      if (albumPlatform.isNotEmpty && albumId.isNotEmpty) {
        try {
          final songs = await _getAnimemusicAlbumSongs(
            plugin,
            albumPlatform,
            albumId,
          );
          if (songs.isNotEmpty) return songs;
        } catch (_) {
          // 后端不可用：回退按专辑名搜索。
        }
      }
      return _searchAnimemusic(plugin, album.title);
    }
    // 惜梦系专辑歌曲：searchAlbums 的 suggest 结果带 animeSrc+id，
    // 直连后端 music/album 取专辑曲目；kw 上游无歌曲列表，空结果
    // 继续走按专辑名搜索的回退。
    final albumPlatform = album.rawData['animeSrc']?.toString().trim() ?? '';
    final albumId = album.rawData['id']?.toString().trim() ?? '';
    if (albumPlatform.isNotEmpty &&
        albumId.isNotEmpty &&
        plugin.animemusicApi.trim().isNotEmpty) {
      final songs = await _getAnimemusicAlbumSongs(
        plugin,
        albumPlatform,
        albumId,
      );
      if (songs.isNotEmpty) return songs;
    }
    if (!plugin.mayHaveMethod('getAlbumInfo')) {
      // 未实现专辑详情接口时直接按专辑名搜索并过滤（照 XianYu 回退逻辑）。
      return _searchAlbumFallback(plugin, album.title);
    }
    try {
      // 听书类插件（如 one-酷我听书）一次只回一页章节，一本有声书
      // 可达数百集；按 isEnd 循环翻页取全量，id 去重 + 页数上限防死循环。
      final collected = <Map<String, dynamic>>[];
      final seenIds = <String>{};
      for (var page = 1; page <= 20; page++) {
        final response = _runsPluginsInBackground
            ? await _runPluginOperation(plugin, 'getAlbumInfo', {
                'rawData': album.rawData,
                'page': page,
              })
            : await _callOnCurrentIsolate(plugin, 'getAlbumInfo', [
                album.rawData,
                page,
              ]);
        final list = _extractResultList(response);
        if (list.isEmpty) break;
        final before = collected.length;
        for (final raw in list) {
          final id = raw['id']?.toString() ?? '';
          if (id.isNotEmpty && !seenIds.add(id)) continue;
          collected.add(raw);
        }
        if (collected.length == before) break;
        if (response is Map && response['isEnd'] == true) break;
        // B 站 MusicFree 的 getAlbumInfo 一次返回全部分 P，未声明分页。
        if (_isBilibiliPlugin(plugin) &&
            (response is! Map || response['isEnd'] != false)) {
          break;
        }
      }
      if (collected.isNotEmpty) {
        // 部分接口（如网易 weapi/v1/album）对 OST 专辑不返回 al.picUrl，
        // 只给超出 JS 安全整数的数值 picId，插件层无法还原封面；统一走
        // song/detail 补全，与搜索路径行为一致。
        var songs = collected;
        if (_isNeteaseMusicPlugin(plugin) || songs.any(_looksLikeNeteaseTrack)) {
          songs = await _backfillNeteaseTrackMeta(songs);
        }
        return songs
            .map(
              (raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, raw)),
            )
            .toList();
      }
    } catch (_) {
      // 与桌面端一致：详情接口不可用时回退到普通歌曲搜索。
    }
    return _searchAlbumFallback(plugin, album.title);
  }

  /// 专辑详情接口缺失或不可用时，按专辑名搜索并过滤同名专辑曲目。
  Future<List<PluginSearchSong>> _searchAlbumFallback(
    EnabledMusicPlugin plugin,
    String title,
  ) async {
    final results = await search(plugin, title);
    final target = title.trim().toLowerCase();
    return results.where((song) {
      final value = song.album.trim().toLowerCase();
      return value == target ||
          value.contains(target) ||
          target.contains(value);
    }).toList();
  }

  /// 搜索插件歌手。MF 直接调用插件的 artist 类型；LX 仅保留歌手名匹配的结果。
  Future<List<PluginCatalogResult>> searchArtists(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? lxSource,
  }) async {
    if (plugin.isLx) {
      final songs = await _searchLxPlugin(
        plugin,
        keyword,
        onlySource: lxSource,
      );
      return _aggregateLxCatalog(
        plugin.id,
        songs,
        keyword: keyword,
        artist: true,
      );
    }
    // animemusic/1 单平台插件：直连后端 music/suggest 的 singers 分组
    // （v4/baka 等聚合插件同样依赖此兜底）；后端未开放该平台
    // （如 qishui）时接口报错，返回空列表优雅降级。
    if (plugin.isAnimemusic) {
      try {
        final artists = await _searchAnimemusicCatalog(plugin, keyword, artist: true);
        if (_isNeteasePlugin(plugin) && artists.isNotEmpty) {
          return await _patchNeteaseArtistAvatars(artists, keyword);
        }
        return artists;
      } catch (_) {
        return const [];
      }
    }
    // 惜梦系插件（v2/v3/v4/baka）：声明 supportedSearchType 仅 music，
    // 歌手搜索走后端 music/suggest 的 singers 分组。
    if (plugin.animemusicApi.trim().isNotEmpty) {
      try {
        final artists = await _searchAnimemusicCatalog(
          plugin,
          keyword,
          artist: true,
        );
        if (artists.isNotEmpty) {
          if (_isNeteasePlugin(plugin)) {
            return await _patchNeteaseArtistAvatars(artists, keyword);
          }
          return artists;
        }
      } catch (_) {
        // suggest 不可用时回退插件 artist 类型搜索。
      }
    }
    // Bilibili 的“歌手”实际上是 UP 主。部分插件把用户搜索暴露为
    // user 类型，另一些插件仍使用 artist 类型；优先尝试 user，并且
    // 只接受带有 mid/uid/uname 等用户字段的结果，避免把视频搜索结果
    // 误显示成歌手。
    List<Map<String, dynamic>> list = const [];
    Object? lastError;
    if (_isBilibiliPlugin(plugin)) {
      // B 站歌手分类实际对应用户/UP 主。即便 user 和 artist 类型都
      // 返回了内容，也只能接受明确带用户身份字段的对象；不能把未匹配
      // 的候选内容继续当作 UP 主，否则会把专辑或歌曲标题显示在这里。
      final types = plugin.path == builtInBilibiliPluginAsset
          ? const ['artist']
          : const ['user', 'artist'];
      for (final type in types) {
        try {
          final candidate = await _searchMusicFreeType(plugin, keyword, type);
          final users = candidate.where(_looksLikeBilibiliUser).toList();
          if (users.isNotEmpty) {
            list = users;
            break;
          }
        } catch (error) {
          lastError = error;
        }
      }
    } else {
      try {
        list = await _searchMusicFreeType(plugin, keyword, 'artist');
      } catch (error) {
        lastError = error;
      }
    }
    if (list.isEmpty && lastError != null) throw lastError;
    final results = list
        .map(
          (raw) => _toCatalogResult(
            plugin.id,
            _resetMediaItem(plugin, raw),
            artist: true,
          ),
        )
        .where((item) => item.title.isNotEmpty)
        .toList();
    // 网易系插件的 artist 结果常缺头像（插件只回 name/id），按名补齐。
    if (_isNeteasePlugin(plugin)) {
      return await _patchNeteaseArtistAvatars(results, keyword);
    }
    return results;
  }

  /// 网易歌手头像兜底缓存（歌手名 → 头像 URL）。
  static final Map<String, String> _neteaseArtistAvatarCache = {};

  /// 归一化歌手名 → 公开头像（含空结果），供 LX 等无头像字段的场景使用。
  static final Map<String, String> _artistAvatarNameCache = {};

  static bool _isNeteasePlugin(EnabledMusicPlugin plugin) {
    final name = plugin.name.toLowerCase();
    final url = plugin.sourceUrl.toLowerCase();
    return name.contains('网易') ||
        name.contains('netease') ||
        url.contains('netease') ||
        url.contains('网易');
  }

  /// 按歌手名查公开歌手头像（网易公开搜索，无需密钥）。
  ///
  /// 洛雪（LX）音源的搜索/播放脚本只返回歌手名字，歌曲条目里没有头像
  /// 字段；歌曲信息面板需要头像时走该兜底。只接受同名歌手（忽略大小写、
  /// 空白与标点），取不到返回空串，由调用方回退占位。
  Future<String> resolveArtistAvatarByName(String artistName) async {
    final name = artistName.trim();
    if (name.isEmpty) return '';
    final key = _normalizeArtistName(name);
    if (key.isEmpty) return '';
    final cached = _artistAvatarNameCache[key];
    if (cached != null) return cached;
    try {
      // 整体名先查（多数歌手名可直接命中）；组合歌手（「林俊杰、G.E.M.
      // 邓紫棋」这类合作条目）在公开平台不存在同名歌手，拆出各歌手名
      // 依次补查，取第一个命中者（通常是主歌手）的头像。用户反馈组合
      // 条目一直显示占位图的根因在此。
      Future<String> queryNetease(String queryName) async {
        final url =
            'https://music.163.com/api/search/get/web?s=${Uri.encodeComponent(queryName)}&type=100&limit=10';
        final response = await http
            .get(
              Uri.parse(url),
              headers: const {
                'Cookie': 'os=pc',
                'Referer': 'https://music.163.com',
              },
            )
            .timeout(const Duration(seconds: 4));
        if (response.statusCode != 200) return '';
        final decoded = jsonDecode(response.body);
        final result = decoded is Map ? decoded['result'] : null;
        final artists = result is Map ? result['artists'] : null;
        if (artists is! List) return '';
        final queryKey = _normalizeArtistName(queryName);
        if (queryKey.isEmpty) return '';
        for (final entry in artists) {
          if (entry is! Map) continue;
          final raw = Map<String, dynamic>.from(entry);
          final matched = _neteaseArtistNames(
            raw,
          ).any((value) => _normalizeArtistName(value) == queryKey);
          if (!matched) continue;
          final avatar = _pickNeteaseArtistAvatar(raw);
          if (avatar.isNotEmpty) return avatar;
        }
        return '';
      }

      var avatar = await queryNetease(name);
      if (avatar.isEmpty) {
        for (final part in _splitCombinedArtistNames(name)) {
          avatar = await queryNetease(part);
          if (avatar.isNotEmpty) break;
        }
      }
      // 空结果也缓存，避免同名歌手反复请求；超量直接清空（量级很小）。
      if (_artistAvatarNameCache.length >= 300) {
        _artistAvatarNameCache.clear();
      }
      _artistAvatarNameCache[key] = avatar;
      return avatar;
    } catch (_) {
      // 接口失败：静默回退，不缓存失败结果，后续仍可重试。
      return '';
    }
  }

  static String _normalizeArtistName(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fa5]+'), '');

  /// 组合歌手名拆分：「林俊杰、G.E.M.邓紫棋」「G.E.M.邓紫棋/艾热AIR」
  /// 「A feat. B」「A & B」等按常见分隔符切开，最多取前 3 个候选
  /// （避免极端长串发起过多请求）。
  static List<String> _splitCombinedArtistNames(String value) => value
      .split(RegExp(r'[、,，/&;；+]|feat\.?|ft\.?'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .take(3)
      .toList();

  /// 网易系歌手结果头像兜底：官方搜索接口（type=100）按搜索词一次
  /// 可取回带 img1v1Url 的歌手数组，按名字（name/alias/trans）匹配
  /// 回填；命中结果按歌手名缓存，避免重复搜索都打接口。接口不可用
  /// 时静默降级（保持无头像原样返回），不阻塞搜索。
  Future<List<PluginCatalogResult>> _patchNeteaseArtistAvatars(
    List<PluginCatalogResult> items,
    String keyword,
  ) async {
    final missing = items
        .where((item) => item.coverUrl.isEmpty && item.title.isNotEmpty)
        .map((item) => item.title)
        .toSet()
        .toList();
    if (missing.isEmpty) return items;

    final unfetched = <String>[];
    for (final title in missing) {
      if (!_neteaseArtistAvatarCache.containsKey(title)) unfetched.add(title);
    }
    if (unfetched.isNotEmpty) {
      try {
        final url =
            'https://music.163.com/api/search/get/web?s=${Uri.encodeComponent(keyword)}&type=100&limit=30';
        final response = await http
            .get(
              Uri.parse(url),
              headers: const {
                'Cookie': 'os=pc',
                'Referer': 'https://music.163.com',
              },
            )
            .timeout(const Duration(seconds: 4));
        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          final result = decoded is Map ? decoded['result'] : null;
          final artists = result is Map ? result['artists'] : null;
          if (artists is List) {
            // 归一化名 → 头像（精确 name 优先入表，alias/trans 随后补位）。
            final nameToAvatar = <String, String>{};
            for (final entry in artists) {
              if (entry is! Map) continue;
              final raw = Map<String, dynamic>.from(entry);
              final avatar = _pickNeteaseArtistAvatar(raw);
              if (avatar.isEmpty) continue;
              final names = _neteaseArtistNames(raw);
              for (var i = 0; i < names.length; i++) {
                nameToAvatar.putIfAbsent(names[i], () => avatar);
              }
            }
            for (final title in unfetched) {
              _neteaseArtistAvatarCache[title] = nameToAvatar[title] ?? '';
            }
            // 缓存上限保护：超量直接清空（歌手名量级小，极少触发）。
            if (_neteaseArtistAvatarCache.length > 300) {
              _neteaseArtistAvatarCache.clear();
            }
          }
        }
      } catch (_) {
        // 网易接口失败：静默降级，维持原样。
      }
    }

    final patched = <PluginCatalogResult>[];
    for (final item in items) {
      if (item.coverUrl.isEmpty) {
        final avatar = _neteaseArtistAvatarCache[item.title] ?? '';
        if (avatar.isNotEmpty) {
          patched.add(PluginCatalogResult(
            pluginId: item.pluginId,
            id: item.id,
            title: item.title,
            subtitle: item.subtitle,
            coverUrl: avatar,
            rawData: item.rawData,
          ));
          continue;
        }
      }
      patched.add(item);
    }
    return patched;
  }

  /// 从网易歌手搜索结果挑头像：img1v1Url/picUrl 均为真实头像，
  /// 过滤官方默认灰色占位图（5639395138885805）。
  static String _pickNeteaseArtistAvatar(Map<String, dynamic> raw) {
    for (final key in const ['img1v1Url', 'picUrl']) {
      final value = raw[key];
      if (value is String && value.isNotEmpty) {
        if (!value.toLowerCase().contains('5639395138885805')) return value;
      }
    }
    return '';
  }

  /// 网易歌手的可匹配名集合：name 优先，其次 alias 数组与 trans。
  static List<String> _neteaseArtistNames(Map<String, dynamic> raw) {
    final names = <String>[];
    void add(dynamic value) {
      final text = value?.toString().trim() ?? '';
      if (text.isNotEmpty && !names.contains(text)) names.add(text);
    }

    add(raw['name']);
    final alias = raw['alias'];
    if (alias is List) {
      for (final item in alias) {
        add(item);
      }
    }
    add(raw['trans']);
    return names;
  }

  static bool _looksLikeBilibiliUser(Map<String, dynamic> raw) {
    const fields = [
      'mid',
      'uid',
      'userId',
      'user_id',
      'uname',
      'upic',
      'userName',
      'nickname',
      'username',
      // B 站插件会把 bili_user 结果标准化成 name/id/avatar，
      // 而不是保留接口原始的 uname/mid 字段。
      'id',
      'name',
      'avatar',
      'avatarUrl',
    ];
    final hasIdentity = fields.any((key) {
      final value = raw[key];
      return value != null && value.toString().trim().isNotEmpty;
    });
    if (!hasIdentity) return false;
    // 搜索接口有时会把视频对象混在 user/artist 响应中；这些字段说明
    // 当前对象是歌曲/视频，而不是 UP 主资料。
    const mediaFields = [
      'bvid',
      'aid',
      'songmid',
      'songId',
      'musicId',
      'duration',
      'durationMs',
      'album',
      'albumId',
      'singer',
      'artist',
      'songName',
      'trackName',
    ];
    return !mediaFields.any(
      (key) => raw[key]?.toString().trim().isNotEmpty == true,
    );
  }

  /// 搜索插件专辑。MF 直接调用插件的 album 类型；LX 仅保留专辑名匹配的结果。
  Future<List<PluginCatalogResult>> searchAlbums(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? lxSource,
  }) async {
    if (plugin.isLx) {
      final songs = await _searchLxPlugin(
        plugin,
        keyword,
        onlySource: lxSource,
      );
      return _aggregateLxCatalog(
        plugin.id,
        songs,
        keyword: keyword,
        artist: false,
      );
    }
    // animemusic/1 单平台插件：直连后端 music/suggest 的 albums 分组；
    // 后端未开放该平台（如 qishui）时返回空列表优雅降级。
    if (plugin.isAnimemusic) {
      try {
        return await _searchAnimemusicCatalog(plugin, keyword, artist: false);
      } catch (_) {
        return const [];
      }
    }
    // 惜梦系插件（v2/v3/v4/baka）：专辑搜索走后端 music/suggest 的
    // albums 分组。
    if (plugin.animemusicApi.trim().isNotEmpty) {
      try {
        final albums = await _searchAnimemusicCatalog(
          plugin,
          keyword,
          artist: false,
        );
        if (albums.isNotEmpty) return albums;
      } catch (_) {
        // suggest 不可用时回退插件 album 类型搜索。
      }
    }
    final list = await _searchMusicFreeType(plugin, keyword, 'album');
    return list
        .map(
          (raw) => _toCatalogResult(
            plugin.id,
            _resetMediaItem(plugin, raw),
            artist: false,
          ),
        )
        .where((item) => item.title.isNotEmpty)
        .toList();
  }

  /// 搜索插件歌单/专辑，用于探索页的个性化歌单推荐和搜索页歌单分类。
  /// 不同 MusicFree 插件对歌单类型的命名并不完全一致，优先尝试
  /// sheet，空结果时再回退 playlist；推荐场景可额外回退 album。
  ///
  /// 洛雪系插件此前直接短路返回空（音源脚本没有 sheet/playlist 动作），
  /// 现走 Rust 侧 lxSearchPlaylists 直连五平台原生歌单接口；
  /// [lxSource] 为空时用酷我兜底（探索页推荐场景无音源上下文）。
  Future<List<PluginCatalogResult>> searchPlaylists(
    EnabledMusicPlugin plugin,
    String keyword, {
    bool includeAlbums = true,
    String? lxSource,
  }) async {
    if (plugin.isLx) {
      return _searchLxPlaylists(plugin, keyword, lxSource);
    }
    if (plugin.isAnimemusic) return const [];
    List<Map<String, dynamic>> list = const [];
    final isBuiltInBilibili = plugin.path == builtInBilibiliPluginAsset;
    final types = isBuiltInBilibili
        ? const ['sheet']
        : includeAlbums
        ? const ['sheet', 'playlist', 'album']
        : const ['sheet', 'playlist'];
    for (final type in types) {
      try {
        list = await _searchMusicFreeType(plugin, keyword, type);
      } catch (_) {
        if (isBuiltInBilibili) rethrow;
        continue;
      }
      if (list.isNotEmpty) break;
    }
    return list
        .map(
          (raw) => _toCatalogResult(
            plugin.id,
            _resetMediaItem(plugin, raw),
            artist: false,
          ),
        )
        .where((item) => item.title.isNotEmpty)
        .toList();
  }

  /// 洛雪歌单搜索：Rust lxSearchPlaylists 直连平台原生接口
  /// （kw/kg/tx/wy/mg，对齐桌面端 searchLxPlaylists），返回归一化
  /// 条目（id 为 `{source}:playlist:{原生ID}` 复合 ID）。rawData 携带
  /// `lxSource` + `playlistId`，搜索页据此走 [importLxPlaylistDirect]
  /// 加载曲目。
  Future<List<PluginCatalogResult>> _searchLxPlaylists(
    EnabledMusicPlugin plugin,
    String keyword,
    String? lxSource,
  ) async {
    final requested = (lxSource ?? '').trim();
    if (requested.isNotEmpty &&
        !kHostLxPlaylistSources.contains(requested)) {
      // 订阅源声明的扩展平台（git/qs/jo…）没有宿主歌单搜索实现。此前的
      // 写法是静默改用 'kw'，选中「Gitcode」却显示酷我歌单，等于数据串台；
      // 现在直接返回空并留日志。
      AppLogStore.instance.add(
        '[LX歌单搜索] 平台$requested 未接入宿主歌单搜索，跳过',
        level: AppLogLevel.warning,
      );
      return const [];
    }
    final source = requested.isNotEmpty ? requested : 'kw';
    try {
      final rawJson = await lxSearchPlaylists(
        source: source,
        keyword: keyword,
        page: 1,
        limit: 30,
      ).timeout(const Duration(seconds: 20));
      final decoded = jsonDecode(rawJson);
      if (decoded is! List) return const [];
      final results = <PluginCatalogResult>[];
      for (final value in decoded.whereType<Map>()) {
        final item = Map<String, dynamic>.from(value);
        final title = item['title']?.toString().trim() ?? '';
        final playlistId = item['playlist_id']?.toString().trim() ?? '';
        if (title.isEmpty || playlistId.isEmpty) continue;
        final artist = item['artist']?.toString().trim() ?? '';
        final trackCount = item['track_count'];
        final countLabel = trackCount is num && trackCount > 0
            ? '${trackCount.toInt()}首'
            : '';
        results.add(
          PluginCatalogResult(
            pluginId: plugin.id,
            id: item['id']?.toString() ?? '$source:playlist:$playlistId',
            title: title,
            subtitle: [
              artist,
              countLabel,
            ].where((s) => s.isNotEmpty).join(' · '),
            coverUrl: item['cover_url']?.toString() ?? '',
            rawData: {
              'id': playlistId,
              'playlistId': playlistId,
              'lxSource': source,
              'title': title,
              'cover': item['cover_url']?.toString() ?? '',
            },
          ),
        );
      }
      return results;
    } catch (error) {
      // 某平台歌单接口不可用时不阻断搜索页（酷我维护中/接口变更等），
      // 记入应用日志便于诊断。
      AppLogStore.instance.add(
        '[LX歌单搜索] 平台$source 搜索"$keyword"失败: '
        '${_friendlyError(error.toString())}',
        level: AppLogLevel.error,
      );
      return const [];
    }
  }

  /// 直接导入洛雪平台歌单（绕过 QuickJS 音源脚本：脚本没有
  /// importMusicSheet 动作）。供搜索页歌单分类结果点开时使用。
  Future<PluginPlaylistImport> importLxPlaylistDirect(
    EnabledMusicPlugin plugin,
    String source,
    String playlistId,
  ) async {
    final result = await importLxPlaylist(
      source: source,
      idOrUrl: playlistId,
    );
    return PluginPlaylistImport(
      name: result.name,
      coverUrl: result.coverUrl,
      songs: result.songs
          .map((raw) => _toSearchSong(plugin.id, raw))
          .toList(),
    );
  }

  /// 获取插件提供的热门榜单。MusicFree 插件统一通过 getTopLists 暴露榜单，
  /// 结果可能是扁平列表，也可能按分类嵌套在 data 中，因此统一转换为目录项。
  Future<List<PluginCatalogResult>> getTopLists(
    EnabledMusicPlugin plugin,
  ) async {
    if (plugin.isLx) return const [];
    // animemusic/1 单平台插件（如 qishui）：直连后端 music/toplist。
    if (plugin.isAnimemusic) return _getAnimemusicTopLists(plugin);
    if (!plugin.mayHaveMethod('getTopLists')) return const [];
    try {
      final response = _runsPluginsInBackground
          ? await _runPluginOperation(plugin, 'getTopLists', null)
          : await _callOnCurrentIsolate(plugin, 'getTopLists', []);
      return _extractTopListItems(response)
          .map(
            (raw) => _toCatalogResult(
              plugin.id,
              _resetMediaItem(plugin, raw),
              artist: false,
            ),
          )
          .where((item) => item.title.isNotEmpty)
          .toList();
    } catch (_) {
      // 目录接口容错：未实现/报错的插件返回空榜单，不阻断推荐页。
      return const [];
    }
  }

  /// 获取音源插件的每日 30 首推荐（getDailyRecommendations）。
  ///
  /// Baka 音乐插件（QQ/酷狗/酷我）与部分 MusicFree 订阅插件（网易云[T]等）
  /// 共用同一接口与返回结构（state/title/sheetItem），依赖插件用户变量中
  /// 的音源连接码（qq_user_id / wy_user_id 等）换取每日歌单；未填时插件
  /// 返回 unconfigured，由 UI 提示引导配置。LX / animemusic 协议不提供该
  /// 接口，直接返回 unsupported，调用方据此隐藏入口。
  Future<DailyRecommendationResult> getDailyRecommendations(
    EnabledMusicPlugin plugin,
  ) async {
    // 静态未识别到 getDailyRecommendations 方法时直接放弃，避免无谓的
    // 跨 isolate 调用；Baka 与声明该方法的 MusicFree 插件走同一条链路。
    if (!plugin.mayHaveMethod('getDailyRecommendations')) {
      return const DailyRecommendationResult(state: 'unsupported');
    }
    try {
      final response = _runsPluginsInBackground
          ? await _runPluginOperation(plugin, 'getDailyRecommendations', null)
          : await _callOnCurrentIsolate(plugin, 'getDailyRecommendations', []);
      if (response is! Map) {
        return const DailyRecommendationResult(state: 'error');
      }
      final sheetRaw = response['sheetItem'];
      return DailyRecommendationResult(
        state: response['state']?.toString().trim() ?? 'error',
        title: response['title']?.toString() ?? '',
        accountName: response['accountName']?.toString() ?? '',
        connectUrl: response['connectUrl']?.toString() ?? '',
        date: response['date']?.toString(),
        refreshAt:
            response['refreshAt'] is num ? response['refreshAt'] as num : null,
        sheetItem: sheetRaw is Map
            ? Map<String, dynamic>.from(sheetRaw)
            : null,
      );
    } catch (_) {
      // 跨 isolate 调用失败/脚本异常统一降级为 error，UI 可重试。
      return const DailyRecommendationResult(state: 'error');
    }
  }

  /// 获取某个热门榜单内的歌曲，用于推荐页混入不依赖个人喜好的
  /// 大众热门内容（类似 BakaMusic 推荐歌单的获取思路）。
  /// [fetchAll] 为 true 时取全榜单曲目（榜单详情页使用，分页拉取到
  /// 后端返回的 total 为止），否则只取前 [limit] 首。
  Future<List<PluginSearchSong>> getTopListSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult chart, {
    int limit = 40,
    bool fetchAll = false,
  }) async {
    if (plugin.isLx) return const [];
    // animemusic/1 单平台插件（如 qishui）：直连 music/toplist/detail。
    if (plugin.isAnimemusic) {
      return _getAnimemusicTopListSongs(
        plugin,
        chart,
        limit: limit,
        fetchAll: fetchAll,
      );
    }
    // 未实现榜单详情接口的插件无榜单可拉，直接返回空。
    if (!plugin.mayHaveMethod('getTopListDetail')) return const [];
    final songs = await _loadMusicFreePlaylistSongs(
      plugin,
      Map<String, dynamic>.from(chart.rawData),
      kind: 'top',
    );
    // 酷我榜单封面兜底：手机网络下插件内 pic.web 明文链路不可靠，
    // 由宿主直连 H5 接口补齐（详见 _patchKuwoTopListArtwork）。
    if (_isKuwoPlugin(plugin)) {
      await _patchKuwoTopListArtwork(songs);
    }
    final limited = fetchAll ? songs : songs.take(limit);
    return limited
        .map((raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, raw)))
        .where((item) => item.title.trim().isNotEmpty)
        .toList();
  }

  /// 酷我 rid → 封面 URL 内存缓存（只存成功结果）。
  static final Map<String, String> _kuwoCoverCache = {};

  /// 插件是否为酷我平台（订阅插件名/来源标识写法不一：酷我音乐、
  /// KW、kuwo 等，任一命中即可）。
  static bool _isKuwoPlugin(EnabledMusicPlugin plugin) {
    const markers = ['酷我', 'kuwo', 'kw'];
    bool hit(String? s) {
      if (s == null || s.isEmpty) return false;
      final lower = s.toLowerCase();
      return markers.any((m) => lower.contains(m));
    }

    return hit(plugin.name) || hit(plugin.id) || hit(plugin.sourceLabel);
  }

  /// 酷我榜单封面兜底补齐（手机网络环境下插件内 pic.web 明文链路不可靠）。
  ///
  /// 复现结论（Windows 宽带）：插件 getPicByRid 用的
  /// artistpicserver.kuwo.cn/pic.web 80 首全成功，瞬时并发并非根因；
  /// 但移动网络下该老域名明文 HTTP 大面积失败（劫持/风控），且 ksong.s
  /// 榜单数据已不返回 albumpic 等兜底字段，手机端封面集体占位。改由
  /// 宿主直连酷我移动端 H5 接口（HTTPS、JSON、风控宽松）：
  /// `m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=<rid>`。
  /// 注意三点：musicId 只认纯数字（MUSIC_ 前缀返回 301，需剥离）；
  /// 返回的封面 URL 保持 http（img*.kwcdn.kuwo.cn 的 HTTPS 证书链
  /// 不可信，不能改写升级，app 内明文图片加载不受影响）；插件返回的
  /// artwork 不直接信任——移动网络下 pic.web 可能返回劫持页里的
  /// 广告 URL（非酷我 host），必须校验 host 才采信。
  Future<void> _patchKuwoTopListArtwork(
    List<Map<String, dynamic>> songs,
  ) async {
    final pending = <MapEntry<Map<String, dynamic>, String>>[];
    var trusted = 0;
    for (final raw in songs) {
      final cover = (raw['artwork'] ?? '').toString().trim();
      final host = Uri.tryParse(cover)?.host.toLowerCase() ?? '';
      if (host.contains('kwcdn') || host.contains('kuwo')) {
        trusted++;
        continue;
      }
      final rid = (raw['id'] ?? '').toString().replaceAll('MUSIC_', '');
      if (rid.isEmpty || !RegExp(r'^\d+$').hasMatch(rid)) continue;
      final cached = _kuwoCoverCache[rid];
      if (cached != null) {
        raw['artwork'] = cached;
        continue;
      }
      pending.add(MapEntry(raw, rid));
    }
    debugPrint(
      '[插件榜单] 酷我封面补齐：总数 ${songs.length}，插件封面可信 $trusted，'
      '待补 ${pending.length}，缓存命中 ${songs.length - trusted - pending.length}',
    );
    if (pending.isEmpty) return;
    var idx = 0;
    var ok = 0;
    var fail = 0;
    Future<void> worker() async {
      while (idx < pending.length) {
        final my = idx++;
        final entry = pending[my];
        try {
          final resp = await http
              .get(
                Uri.parse(
                  'https://m.kuwo.cn/newh5/singles/songinfoandlrc'
                  '?musicId=${entry.value}',
                ),
                headers: const {
                  'user-agent':
                      'Mozilla/5.0 (Linux; Android 14; Pixel 8) '
                          'AppleWebKit/537.36 (KHTML, like Gecko) '
                          'Chrome/120.0.0.0 Mobile Safari/537.36',
                },
              )
              .timeout(const Duration(seconds: 10));
          if (resp.statusCode == 200) {
            final json = jsonDecode(utf8.decode(resp.bodyBytes));
            final pic = ((json['data'] as Map?)?['songinfo'] as Map?)?['pic']
                ?.toString() ??
                '';
            if (pic.startsWith('http')) {
              _kuwoCoverCache[entry.value] = pic;
              entry.key['artwork'] = pic;
              ok++;
              continue;
            }
          }
          fail++;
        } catch (_) {
          fail++;
        }
      }
    }

    // 8 并发 + 整体 15s 上限：超时后放弃等待（已写入的封面仍生效），
    // 不阻塞榜单返回。
    await Future.wait([
      for (var i = 0; i < 8 && i < pending.length; i++) worker(),
    ]).timeout(const Duration(seconds: 15), onTimeout: () {
      debugPrint('[插件榜单] 酷我封面补齐超时放弃（已写入 $ok）');
      return const <Future<void>>[];
    });
    debugPrint(
      '[插件榜单] 酷我封面补齐完成：成功 $ok，失败 $fail（失败不缓存，'
      '下次拉取重试）',
    );
  }

  Future<List<Map<String, dynamic>>> _searchMusicFreeType(
    EnabledMusicPlugin plugin,
    String keyword,
    String type,
  ) async {
    dynamic response;
    if (_runsPluginsInBackground) {
      response = await _runPluginOperation(plugin, 'search', {
        'keyword': keyword,
        'type': type,
      });
    } else {
      response = await _callOnCurrentIsolate(plugin, 'search', [
        keyword,
        1,
        type,
      ]);
    }
    return _extractResultList(response);
  }

  static PluginCatalogResult _toCatalogResult(
    String pluginId,
    Map<String, dynamic> raw, {
    required bool artist,
  }) {
    String valueText(dynamic value) {
      if (value == null) return '';
      if (value is String) {
        return value.replaceAll(RegExp(r'<[^>]*>'), '').trim();
      }
      if (value is num || value is bool) return value.toString();
      if (value is List) {
        return value.map(valueText).where((item) => item.isNotEmpty).join('/');
      }
      if (value is Map) {
        for (final key in const [
          'name',
          'title',
          'value',
          'artist',
          'singer',
          'author',
          'uname',
          'nickname',
          'username',
        ]) {
          final nested = valueText(value[key]);
          if (nested.isNotEmpty) return nested;
        }
      }
      return '';
    }

    String text(List<String> keys) {
      for (final key in keys) {
        final value = valueText(raw[key]);
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    final title = artist
        ? text(const [
            'name',
            'title',
            'artist',
            'singer',
            'artistName',
            // Bilibili 用户搜索结果字段。
            'uname',
            'nickname',
            'username',
            'userName',
            'author_name',
            'authorName',
            'ownerName',
            'author',
          ])
        : text(const ['title', 'name', 'album', 'albumName', 'album_name']);
    final subtitle = artist
        ? text(const [
            'description',
            'desc',
            'usign',
            'sign',
            'albumCount',
            'songCount',
            'videoCount',
            'videos',
            'fans',
          ])
        : text(const ['artist', 'singer', 'artistName', 'albumArtist']);
    final id = text(
      artist
          ? const [
              'id',
              'artistId',
              'singerId',
              'artist_id',
              // Bilibili 用户主键及常见别名。
              'mid',
              'uid',
              'userId',
              'user_id',
            ]
          : const ['id', 'albumId', 'album_id', 'albumMid', 'album_mid'],
    );
    return PluginCatalogResult(
      pluginId: pluginId,
      id: id.isEmpty ? title : id,
      title: title,
      subtitle: subtitle,
      // 歌手/作者场景优先按头像键提取（网易云 img1v1Url 等），
      // 未命中再回退通用封面提取，避免歌手头像漏显示。
      coverUrl: artist ? _extractAvatar(raw) : _extractCover(raw),
      rawData: raw,
    );
  }

  /// MusicFree 桌面端会在每次搜索/详情接口返回后调用 resetMediaItem，
  /// 把插件平台写回原始歌曲对象。部分插件的 getMediaSource 依赖这个
  /// 字段，尤其是 getArtistWorks/getAlbumInfo 返回的歌曲。
  static Map<String, dynamic> _resetMediaItem(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> raw,
  ) {
    final item = <String, dynamic>{...raw, 'platform': plugin.name};
    // 惜梦系插件（animemusicApi 非空）：后端开放 MV 的平台注入 mv
    // 标识让播放页显示 MV 按钮（hasMvIdentifier）；qishui 等平台后端
    // 未开放 MV，不注入以免按钮点击后解析失败。
    if (plugin.animemusicApi.trim().isNotEmpty &&
        item['mv'] == null &&
        item['mvId'] == null &&
        item['mvid'] == null &&
        // platform 被覆盖成插件名前，用原始 raw 判断后端平台。
        _animemusicSupportsMv(raw)) {
      item['mv'] = true;
    }
    return item;
  }

  /// animemusic 后端是否为该歌曲的平台开放 MV（music/mv/search）：
  /// 平台码（_src/_source/animeSrc/platform）需在 MV 画质表
  /// （kg/kw/wy/tx/mg/bilibili）中；qishui 等平台后端未开放 MV。
  static bool _animemusicSupportsMv(Map<String, dynamic> raw) {
    final starSeaSrc =
        raw['_src']?.toString().trim().isNotEmpty == true
            ? raw['_src'].toString().trim()
            : raw['_source']?.toString().trim() ?? '';
    final animeSrc = raw['animeSrc']?.toString().trim() ?? '';
    final rawPlatform = raw['platform']?.toString().trim() ?? '';
    final code = _toAnimemusicPlatformCode(
      starSeaSrc.isNotEmpty
          ? starSeaSrc
          : animeSrc.isNotEmpty
          ? animeSrc
          : rawPlatform,
    );
    return _animemusicMvQuality.containsKey(code);
  }

  static List<PluginCatalogResult> _aggregateLxCatalog(
    String pluginId,
    List<PluginSearchSong> songs, {
    required String keyword,
    required bool artist,
  }) {
    String normalize(String value) => value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll(RegExp(r'[·•]'), '');

    final target = normalize(keyword);
    final seen = <String, PluginCatalogResult>{};
    for (final song in songs) {
      final title = (artist ? song.artist : song.album).trim();
      if (title.isEmpty) continue;
      final normalizedTitle = normalize(title);
      if (target.isNotEmpty &&
          !normalizedTitle.contains(target) &&
          !target.contains(normalizedTitle)) {
        continue;
      }
      final subtitle = artist ? song.album : song.artist;
      // 歌手 tab 按歌手名去重（同一歌手只保留一条，副标题取首个出现的
      // 专辑作代表）：此前 key 含专辑名，洛雪音源下同一歌手会按其每张
      // 专辑重复成多条，列表看起来像专辑而非歌手，且各行封面取自歌曲
      // 封面，与歌手详情页头像不一致（用户反馈）。
      final key = artist
          ? title.toLowerCase()
          : '${title.toLowerCase()}\u0000${subtitle.toLowerCase()}';
      seen.putIfAbsent(
        key,
        () => PluginCatalogResult(
          pluginId: pluginId,
          id: '${song.id}:$key',
          title: title,
          subtitle: subtitle,
          coverUrl: song.coverUrl,
          rawData: song.rawData,
        ),
      );
    }
    return seen.values.toList();
  }

  Future<List<PluginSearchSong>> _searchLxPlugin(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? onlySource,
  }) async {
    // 判定权归运行时 inited（见 [resolveLxSearchSources]）：只有插件真正
    // 上报的平台才参与搜索。静态探测（含 MUSIC_QUALITY 反查）退为兜底，
    // 只在运行时拿不到声明时生效，避免把脚本里出现过的常量名当成平台。
    var sources = (await resolveLxSearchSources(plugin))
        .where(kHostLxSearchSources.contains)
        .toList(growable: false);
    if (onlySource != null && onlySource.isNotEmpty) {
      if (!sources.contains(onlySource)) {
        // 运行时判定插件没有该平台（或该平台不在宿主能力内）：直接说清楚，
        // 不要退回空搜索让界面显示「无结果」。
        throw Exception(
          '${plugin.name} 未声明 $onlySource 平台，'
          '当前可用：${sources.isEmpty ? '无' : sources.join('/')}',
        );
      }
      sources = [onlySource];
    }
    // 宿主内置搜索（Rust `lx_search`）只实现了 kHostLxSearchSources 内的
    // 平台，其余平台（ikun 的 git、lx-cit 的 bd 等）只在取播放
    // 链接时由订阅源解析，搜索没有宿主实现。插件声明了但宿主搜不了的
    // 平台已在上方剥离（搜索页下拉也不展示），这里兜底防御：
    //  - 单平台选中时给出明确提示，避免「Unknown LX source: git」这种内部
    //    报错直接甩到界面上；
    //  - 「全部平台」时跳过未接入平台继续搜已验证平台，不让一个平台把整轮
    //    搜索结果拖成失败。
    final unsupported = sources
        .where((source) => !kHostLxSearchSources.contains(source))
        .toList(growable: false);
    if (unsupported.isNotEmpty) {
      AppLogStore.instance.add(
        '[LX搜索] ${plugin.name} 平台${unsupported.join('/')} 未接入宿主搜索，已跳过',
        level: AppLogLevel.warning,
      );
      sources = sources
          .where(kHostLxSearchSources.contains)
          .toList(growable: false);
      if (sources.isEmpty) {
        throw Exception(
          '${plugin.name} 声明的平台（${unsupported.join('/')}）暂无搜索能力：'
          '宿主当前仅支持酷我/酷狗/QQ音乐/网易云/咪咕/汽水/JOOX/哔哩哔哩',
        );
      }
    }
    // 各平台并行请求：串行时总耗时为全部平台网络延迟之和（默认 5 个
    // 平台在弱网/低端机上搜索明显偏慢）。失败平台不影响其余平台，
    // 错误语义与原串行实现一致（全部失败且存在错误时抛出）。
    // 设置里限制搜索并发数（searchConcurrency 1~5）时改为并发池：
    // 选「全部平台」不再一次请求全部 5 个平台，节省调用次数。
    final prefs = await SharedPreferences.getInstance();
    final concurrency =
        (prefs.getInt('searchConcurrency') ?? 0).clamp(0, 5);
    final responses = concurrency > 0
        ? await runWithConcurrency(sources, concurrency, (source) async {
            try {
              final rawJson = await lxSearch(
                source: source,
                keyword: keyword,
                limit: 30,
              ).timeout(const Duration(seconds: 20));
              return (source, rawJson, null as Object?);
            } catch (error) {
              return (source, null, error as Object?);
            }
          })
        : await Future.wait(
            sources.map((source) async {
              try {
                final rawJson = await lxSearch(
                  source: source,
                  keyword: keyword,
                  limit: 30,
                ).timeout(const Duration(seconds: 20));
                return (source, rawJson, null as Object?);
              } catch (error) {
                return (source, null, error as Object?);
              }
            }),
          );
    final results = <PluginSearchSong>[];
    final seen = <String>{};
    Object? lastError;
    for (final (source, rawJson, error) in responses) {
      if (rawJson == null) {
        if (error != null) {
          lastError = error;
          AppLogStore.instance.add(
            '[LX搜索] 平台$source 搜索"$keyword"失败: '
            '${_friendlyError(error.toString())}',
            level: AppLogLevel.error,
          );
        }
        continue;
      }
      try {
        final decoded = jsonDecode(rawJson);
        if (decoded is! List) continue;
        for (final value in decoded.whereType<Map>()) {
          final raw = _normalizeLxSearchSong(
            source,
            Map<String, dynamic>.from(value),
          );
          final path = raw['_sourcePath']?.toString() ?? '';
          if (path.isEmpty || !seen.add(path)) continue;
          results.add(_toSearchSong(plugin.id, raw));
        }
      } catch (decodeError) {
        lastError = decodeError;
        AppLogStore.instance.add(
          '[LX搜索] 平台$source 搜索"$keyword"响应解析失败: '
          '${_friendlyError(decodeError.toString())}',
          level: AppLogLevel.error,
        );
      }
    }
    if (results.isEmpty) {
      if (lastError != null) {
        throw Exception('LX 搜索失败：${_friendlyError(lastError.toString())}');
      }
      AppLogStore.instance.add(
        '[LX搜索] ${plugin.name} 搜索"$keyword"所有平台返回空结果（空data或解析为空）',
        level: AppLogLevel.warning,
      );
    }
    return results;
  }

  static Map<String, dynamic> _normalizeLxSearchSong(
    String fallbackSource,
    Map<String, dynamic> raw,
  ) {
    final source = (raw['source'] ?? fallbackSource).toString();
    final songmid = (raw['songmid'] ?? raw['song_mid'] ?? raw['id'] ?? '')
        .toString();
    final name = (raw['name'] ?? raw['title'] ?? '').toString();
    final singer = (raw['singer'] ?? raw['artist'] ?? '').toString();
    final album = (raw['album_name'] ?? raw['albumName'] ?? raw['album'] ?? '')
        .toString();
    final rawInterval = raw['interval'] ?? raw['duration'];
    final interval = rawInterval is String
        ? rawInterval
        : rawInterval is num
        ? rawInterval.toString()
        : null;
    final durationMs = _parseDuration(raw);
    final lx = <String, dynamic>{
      'songmid': songmid,
      'source': source,
      'hash': raw['hash'],
      'name': name,
      'singer': singer,
      'albumName': album,
      'albumId': raw['album_id'] ?? raw['albumId'],
      'strMediaMid': raw['str_media_mid'] ?? raw['strMediaMid'],
      'songId': raw['song_id'] ?? raw['songId'],
      'albumMid': raw['album_mid'] ?? raw['albumMid'],
      'copyrightId': raw['copyright_id'] ?? raw['copyrightId'],
      // LyricSongInfo 需要这两个字段来正确识别 LX 返回的歌词和时长。
      'interval': interval,
      '_interval': durationMs > 0 ? durationMs : null,
      '_types': raw['lx_types'] ?? raw['_types'],
    };
    return {
      ...raw,
      'id': songmid,
      'title': name,
      'artist': singer,
      'album': album,
      'duration': raw['interval'] ?? raw['duration'] ?? 0,
      'artwork': raw['img'] ?? raw['artwork'] ?? '',
      'lx': lx,
      '_sourcePath': 'lx://$source/${Uri.encodeComponent(songmid)}',
    };
  }

  /// 按歌单 ID 或分享链接导入插件歌单。
  ///
  /// MusicFree 插件并没有统一的歌单导入实现：部分插件通过
  /// search(sheet) + getMusicSheetInfo 分页读取，另一些只实现
  /// importMusicSheet。这里按桌面端相同的顺序兼容两种协议。
  Future<PluginPlaylistImport> importPlaylist(
    EnabledMusicPlugin plugin,
    String idOrUrl,
  ) async {
    final input = idOrUrl.trim();
    if (input.isEmpty) throw Exception('请输入歌单 ID');
    final response = _runsPluginsInBackground
        ? await _runPluginOperation(plugin, 'importPlaylist', input)
        : await _importPlaylistOnCurrentIsolate(plugin, input);
    if (response is! Map) throw Exception('插件返回的歌单格式无效');
    var songs = _extractResultList(response['songs']);
    if (songs.isNotEmpty &&
        (_isNeteaseMusicPlugin(plugin) || songs.any(_looksLikeNeteaseTrack))) {
      songs = await _backfillNeteaseTrackMeta(songs);
    }
    if (songs.isEmpty) throw Exception('歌单为空，或该插件不支持歌单导入');
    return PluginPlaylistImport(
      name: response['name']?.toString().trim().isNotEmpty == true
          ? response['name'].toString().trim()
          : '${plugin.name}歌单',
      coverUrl: _normalizeImageUrl(response['coverUrl']?.toString() ?? ''),
      songs: songs.map((raw) => _toSearchSong(plugin.id, raw)).toList(),
    );
  }

  Future<Map<String, dynamic>> _importPlaylistOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    String input,
  ) async {
    if (plugin.id == bilibiliProPluginId) {
      if (!plugin.mayHaveMethod('importMusicSheet')) {
        throw Exception('请先更新哔哩哔哩Pro插件后再导入收藏夹');
      }
      final imported = await _importViaImportMusicSheet(
        plugin,
        input,
        timeout: const Duration(seconds: 100),
      );
      if (imported == null) throw Exception('该收藏夹没有可导入的视频歌曲');
      return imported;
    }
    Object? lastError;
    // 分享文案（如「歌单｜我喜欢的音乐 https://qishui.douyin.com/s/xxx/
    // @汽水音乐」）不以 http 开头，不先抠出里面的链接就会整段文案进
    // 搜索路径，按名称巧合搜回无关歌单（汽水「对不上」的根因）。统一
    // 提取文案中第一条链接再走链接导入；提取不到时保留原文交由插件 /
    // 搜索路径处理。
    var effective = input;
    if (!_isHttpUrl(effective)) {
      final match = RegExp(
        r'''https?://[^\s@，,。、"“”'）)】]+''',
        caseSensitive: false,
      ).firstMatch(effective);
      if (match != null) effective = match.group(0)!;
    }
    final isPlainNumericId = RegExp(r'^\d+$').hasMatch(effective);

    // animemusic/1 单平台插件（如惜梦汽水）：脚本是 CommonJS Node 模块，
    // QuickJS 缺 http/https/zlib 内置模块无法执行，importMusicSheet 与
    // 搜索回退都会失败。宿主直连后端 music/import（分享文案 / 短链 /
    // 纯数字歌单 ID 通吃，后端自行解析），失败时给出明确错误，不再落
    // 入 QuickJS 路径产生误导性的报错。
    if (plugin.isAnimemusic) {
      final imported = await _importAnimemusicPlaylist(plugin, effective);
      if (imported != null) return imported;
      throw Exception('歌单为空，或该插件不支持歌单导入');
    }

    // 链接输入优先走插件原生 importMusicSheet：插件自己解析分享链接里的
    // 歌单 ID（如 QQ 链接 ...?id=2784566436），能拿到真实歌单名、封面和
    // 曲目。不能把整条链接当关键词传给 search——QQ 会返回一批以 URL
    // 片段命名的垃圾歌单，_bestMatchingPlaylist 按 ID 匹配不上时取第一条，
    // 最终导成完全无关的歌单（与前身 XianYu-Music-Mobile 相同的 bug）。
    if (_isHttpUrl(effective)) {
      // 短链（qishui.douyin.com/s/xxx 等）不含数字歌单 ID，而 QuickJS 的
      // XHR 是浏览器语义：重定向被自动跟随、插件读不到 3xx Location
      // （axios 的 maxRedirects:0 在浏览器适配器中被忽略），汽水短链必须
      // 由宿主代为解析重定向后用真实 URL 重试。链接里的纯数字歌单 ID 也
      // 作为兜底候选：酷我 newh5app 等新版链接格式插件正则可能未覆盖，
      // 但纯数字 ID 路径一定支持。
      final candidates = <String>[effective];
      final resolved = await _resolvePlaylistShortLink(effective);
      if (resolved != null && !candidates.contains(resolved)) {
        candidates.add(resolved);
      }
      for (final candidate in List.of(candidates)) {
        final id = _extractPlaylistIdFromUrl(candidate);
        if (id != null && !candidates.contains(id)) candidates.add(id);
      }
      // 汽水链接：插件 importMusicSheet 走 QuickJS XHR，大歌单（300KB+
      // 响应）会触发 xhr.dart 静默吞异常缺陷，回调永不执行、30 秒超
      // 时。宿主直连官方接口导入（参考 XianYu-Music-Desktop），直连
      // 失败再回退插件路径，两个方向都保底。
      if (_isQishuiPlugin(plugin) && _isQishuiLink(effective)) {
        try {
          final direct = await _importQishuiSheetDirect(plugin, effective);
          if (direct != null) return direct;
        } catch (_) {
          // 直连失败（接口变更/网络问题）时回退插件路径
        }
      }
      for (final candidate in candidates) {
        try {
          final imported = await _importViaImportMusicSheet(plugin, candidate);
          if (imported != null) return imported;
        } catch (error) {
          lastError = error;
        }
      }
      // URL 作为搜索关键词永远匹配不到目标歌单（QQ 的教训），链接导入
      // 失败时直接给出明确错误，不再落入搜索回退导入无关歌单。
      // 旧版 BakaMusic 契约插件只提供 importPlaylist 而无
      // importMusicSheet，明确引导更新插件而不是笼统地说「链接不匹配」。
      final message = lastError == null
          ? ''
          : _friendlyError(lastError.toString());
      throw Exception(
        message.contains('importMusicSheet')
            ? '该插件不支持链接导入歌单（可能版本较旧），请到 '
              '设置 → 插件 更新插件后重试，或换用其他音源插件'
            : message.isEmpty
                  ? '无法从该链接导入歌单，请确认链接与所选插件匹配'
                  : message,
      );
    }

    // 纯数字输入（酷狗码、歌单 ID）：先走插件整单导入，搜索回退放后。
    // 数字当关键词搜索返回的是名称巧合的无关歌单，按 ID 精确匹配不上
    // 时不应采用。
    if (isPlainNumericId) {
      // 汽水插件 + 纯 ID：同样优先宿主直连（插件 XHR 大响应挂起）
      if (_isQishuiPlugin(plugin)) {
        try {
          final direct = await _importQishuiSheetDirect(plugin, effective);
          if (direct != null) return direct;
        } catch (_) {
          // 直连失败回退插件路径
        }
      }
      try {
        final imported = await _importViaImportMusicSheet(plugin, effective);
        if (imported != null) return imported;
      } catch (error) {
        lastError = error;
      }
      // 纯数字 ID 但插件的 importMusicSheet 不认（如酷狗 kg.js 只支持
      // 酷狗码，搜索歌单返回的 specialid 走它会返回空）：按 ID 构造
      // sheet 对象走 getMusicSheetInfo 详情分页，酷狗等已实现该方法的
      // 插件可直接拉回曲目，避免误报「该插件不支持歌单导入」。
      try {
        final numericSheet = <String, dynamic>{
          'id': effective,
          'title': effective,
        };
        final detailSongs = await _loadMusicFreePlaylistSongs(
          plugin,
          numericSheet,
          kind: 'sheet',
        );
        if (detailSongs.isNotEmpty) {
          return {
            'name': effective,
            'coverUrl': '',
            'songs': detailSongs,
          };
        }
      } catch (error) {
        lastError ??= error;
      }
    }

    // 与电脑版一致：输入歌单名称时先让 MusicFree 插件搜索，这样能保留
    // 真实歌单名称、封面和插件自己的媒体字段。
    for (final type in const ['sheet', 'playlist', 'album']) {
      try {
        final searched = await _callOnCurrentIsolate(plugin, 'search', [
          input,
          1,
          type,
        ]);
        final sheets = _extractResultList(searched);
        if (sheets.isEmpty) continue;
        final sheet = _bestMatchingPlaylist(sheets, input);
        if (sheet == null) continue;
        final songs = await _loadMusicFreePlaylistSongs(
          plugin,
          sheet,
          kind: type == 'album' ? 'album' : 'sheet',
        );
        if (songs.isNotEmpty) {
          return {
            'name': _playlistName(sheet, plugin.name),
            'coverUrl': _extractCover(sheet),
            'songs': songs,
          };
        }
      } catch (error) {
        // 搜索回退的失败不应覆盖主路径错误：数字 ID 输入时
        // importMusicSheet 已失败（如 30 秒超时），若被回退路径里插件
        // 的内部错误（如 kw.js searchAlbum 读错字段报 map of
        // undefined）覆盖，用户看到的报错与真正失败原因完全无关。
        lastError ??= error;
      }
    }

    // 收藏夹/纯 ID 导入兼容路径，B 站、酷狗等插件常只实现此接口。
    // 纯数字输入在上面已经尝试过整单导入，不再重复。
    if (!isPlainNumericId) {
      try {
        final imported = await _importViaImportMusicSheet(plugin, input);
        if (imported != null) return imported;
      } catch (error) {
        lastError = error;
      }
    }

    // 电脑版的最后一层回退：部分插件不能搜索歌单，但提供排行榜列表。
    try {
      final response = await _callOnCurrentIsolate(plugin, 'getTopLists', []);
      final topLists = _extractTopListItems(response);
      if (topLists.isNotEmpty) {
        final sheet = _bestMatchingPlaylist(topLists, input);
        if (sheet != null) {
          final songs = await _loadMusicFreePlaylistSongs(
            plugin,
            sheet,
            kind: 'top',
          );
          if (songs.isNotEmpty) {
            return {
              'name': _playlistName(sheet, plugin.name),
              'coverUrl': _extractCover(sheet),
              'songs': songs,
            };
          }
        }
      }
    } catch (error) {
      // 与搜索回退同理：榜单回退的错误不应覆盖主路径错误。
      lastError ??= error;
    }
    throw Exception(
      lastError == null ? '该插件不支持歌单导入' : _friendlyError(lastError.toString()),
    );
  }

  /// 从歌单分享链接中提取纯数字歌单 ID（playlist_detail/123、
  /// playlist/123、pid=123、dissid=123、id=123 等常见格式）。
  static String? _extractPlaylistIdFromUrl(String url) {
    for (final pattern in [
      RegExp(r'playlist[_a-z]*[/=](\d{4,})', caseSensitive: false),
      RegExp(r'[?&]pid=(\d{4,})', caseSensitive: false),
      RegExp(r'[?&]dissid=(\d{4,})', caseSensitive: false),
      RegExp(r'[?&]id=(\d{4,})', caseSensitive: false),
    ]) {
      final match = pattern.firstMatch(url);
      if (match != null) return match.group(1);
    }
    return null;
  }

  /// 解析不含数字歌单 ID 的短链：宿主逐跳读取 3xx Location，直到拿到
  /// 带数字歌单 ID 的真实地址（最多 5 跳）。QuickJS 的 XHR 读不到重
  /// 定向 Location（浏览器语义自动跟随且 axios 的 maxRedirects:0 被
  /// 忽略），插件自身无法解析短链，必须由宿主代劳。
  ///
  /// 字节系短链服务会按客户端 TLS/请求指纹分流：部分客户端拿到 302，
  /// 另一部分直接返回 200 落地页（内嵌歌单数据）。因此采用三通道：
  /// 先走 Rust HTTP 层（follow:0 逐跳 Location），未拿到时再用
  /// dart:io HttpClient 逐跳重试（指纹不同，分流结果可能不同），仍拿
  /// 不到时最后用 Googlebot UA 重试——字节系服务对搜索引擎爬虫稳定
  /// 放行 302；任一通道遇到 200 页面时都会尝试从页面内容直接提取歌单
  /// ID 兜底（与 XianYu-Music-Desktop 的 resolveRedirectId 对齐）。
  Future<String?> _resolvePlaylistShortLink(String url) async {
    if (_extractPlaylistIdFromUrl(url) != null) return null;
    final viaRust = await _resolveShortLinkViaRust(url);
    if (viaRust != null) return viaRust;
    final viaDart = await _resolveShortLinkViaDartHttp(url);
    if (viaDart != null) return viaDart;
    return _resolveShortLinkViaDartHttp(url, userAgent: _googlebotUserAgent);
  }

  /// 从落地页内容中提取歌单 ID（og:url / 内嵌 JSON 等都会带
  /// playlist_id=xxx 之类的串），复用 URL 提取的同一组正则。
  static String? _extractPlaylistIdFromPage(String body) {
    if (body.isEmpty) return null;
    final id = _extractPlaylistIdFromUrl(body);
    if (id != null) return id;
    return RegExp(
      r'playlist_id[=/]([0-9]{6,})',
      caseSensitive: false,
    ).firstMatch(body)?.group(1);
  }

  /// Rust HTTP 层通道：follow:0 逐跳读 Location；200 时从页面提取 ID。
  Future<String?> _resolveShortLinkViaRust(String url) async {
    var current = url;
    for (var hop = 0; hop < 5; hop++) {
      try {
        final responseJson = await pluginHttpRequestBinary(
          method: 'GET',
          url: current,
          headersJson: jsonEncode(const {
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
            'Accept': '*/*',
          }),
          timeout: BigInt.from(15),
          follow: 0,
        );
        final response = jsonDecode(responseJson) as Map<String, dynamic>;
        final status = (response['status'] as num?)?.toInt() ?? 0;
        if (status >= 300 && status < 400) {
          final headers = response['headers'];
          if (headers is! Map) return null;
          String? location;
          for (final entry in headers.entries) {
            if (entry.key.toString().toLowerCase() == 'location') {
              location = entry.value?.toString();
              break;
            }
          }
          if (location == null || location.trim().isEmpty) return null;
          final base = Uri.tryParse(current);
          final resolved = base?.resolve(location.trim()).toString();
          if (resolved == null || resolved == current) return null;
          if (_extractPlaylistIdFromUrl(resolved) != null) return resolved;
          current = resolved;
          continue;
        }
        if (status == 200) {
          // 不重定向而直接给落地页（指纹分流）：从页面内容提取 ID。
          final bodyBase64 = response['body_base64']?.toString() ?? '';
          final body = bodyBase64.isEmpty
              ? ''
              : utf8.decode(base64Decode(bodyBase64), allowMalformed: true);
          final id = _extractPlaylistIdFromPage(body);
          if (id != null) return id;
        }
        return null;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// dart:io HttpClient 通道：与 Rust 层指纹不同，作为短链被风控分流
  /// 时的第二通道。逐跳读 Location；200 时从页面内容提取 ID。
  /// [userAgent] 默认模拟安卓 Chrome，可传 Googlebot UA 作为第三通道。
  Future<String?> _resolveShortLinkViaDartHttp(
    String url, {
    String userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
  }) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      var current = url;
      for (var hop = 0; hop < 5; hop++) {
        final request = await client.getUrl(Uri.parse(current))
          ..followRedirects = false
          ..maxRedirects = 0;
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        request.headers.set(HttpHeaders.acceptHeader, '*/*');
        final response = await request.close();
        final status = response.statusCode;
        if (status >= 300 && status < 400) {
          final location =
              response.headers.value(HttpHeaders.locationHeader);
          if (location == null || location.trim().isEmpty) return null;
          final resolved =
              Uri.parse(current).resolve(location.trim()).toString();
          if (resolved == current) return null;
          if (_extractPlaylistIdFromUrl(resolved) != null) return resolved;
          current = resolved;
          continue;
        }
        if (status == 200) {
          final body = await response
              .transform(const Utf8Decoder(allowMalformed: true))
              .join();
          return _extractPlaylistIdFromPage(body);
        }
        return null;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client?.close();
    }
  }

  /// 用插件的 importMusicSheet 整单导入（分享链接的优先路径、纯 ID 的兼容路径）。
  ///
  /// 插件返回歌单对象（含真实标题/封面/musicList）时按对象取信息；返回
  /// 裸曲目列表时退回用插件名命名。返回 null 表示插件不支持或结果为空，
  /// 调用方继续走搜索路径。QQ 歌单单次整单导入约 999 首封顶（插件固定
  /// song_num=1000），大歌单用官方接口按 song_begin 偏移增量补齐。
  Future<Map<String, dynamic>?> _importViaImportMusicSheet(
    EnabledMusicPlugin plugin,
    String input, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final imported = await _callOnCurrentIsolate(
      plugin,
      'importMusicSheet',
      [input],
      timeout: timeout,
    );
    final songs = _extractResultList(imported)
        .map((song) => _resetMediaItem(plugin, song))
        .toList();
    if (songs.isEmpty) return null;
    if (imported is Map) {
      final sheet = Map<String, dynamic>.from(imported);
      if (_isQqMusicPlugin(plugin)) {
        songs.addAll(await _topUpQqDissSongs(plugin, sheet, songs));
      }
      return {
        'name': _playlistName(sheet, plugin.name),
        'coverUrl': _extractCover(sheet),
        'songs': songs,
      };
    }
    return {
      'name': '${plugin.name}歌单',
      'coverUrl': _extractCover(songs.first),
      'songs': songs,
    };
  }

  // ==================== 汽水歌单宿主直连导入 ====================
  // 参考 XianYu-Music-Desktop 的 playlistImportQishui.ts：汽水插件的
  // importMusicSheet 走 QuickJS XHR，大歌单响应（300KB 级）会触发
  // quickjs_engine xhr.dart Dart 侧回调链被静默吞异常的缺陷，Promise
  // 永久挂起直至 30 秒超时。因此汽水链接/ID 由宿主直接调官方接口导
  // 入：PC API（LunaPC UA）cursor 翻页取全，失败时 web 分享页
  // （Googlebot UA）兜底。歌曲字段结构与汽水插件 parseTrackItem 完
  // 全一致，播放与音质解析继续走插件管线（getMediaSource 只依赖
  // id 与 qualities）。

  static const String _googlebotUserAgent =
      'Mozilla/5.0 (compatible; Googlebot/2.1; '
      '+http://www.google.com/bot.html)';

  static const String _qishuiPcApiBase = 'https://api.qishui.com/luna/pc';
  static const String _qishuiWebShareUrl =
      'https://music.douyin.com/qishui/share/playlist';
  static const String _qishuiImageBase = 'https://p3-luna.douyinpic.com/img/';

  static const String _qishuiPcQuery =
      'aid=386088&app_name=luna_pc&region=cn&geo_region=cn&os_region=cn'
      '&sim_region=&device_id=2081836196178571&cdid=&iid=2081836182667'
      '&version_name=3.8.0&version_code=30080000&channel=official'
      '&build_mode=master&network_carrier=&ac=wifi&tz_name=Asia/Shanghai'
      '&resolution=&device_platform=windows&device_type=Windows'
      '&os_version=Windows%2011%20Pro%20for%20Workstations'
      '&fp=2081836196178571';

  static const Map<String, String> _qishuiPcHeaders = {
    'Accept': '*/*',
    'Content-Type': 'application/json; charset=utf-8',
    'Accept-Encoding': 'gzip, deflate',
    'User-Agent': 'LunaPC/3.8.0(467160162)',
    'x-luna-background-type': 'foreground',
    'x-luna-is-background-req': '0',
    'x-luna-is-local-user': '0',
  };

  static const Map<String, String> _qishuiWebShareHeaders = {
    'Accept':
        'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    'User-Agent': _googlebotUserAgent,
  };

  /// 汽水原始音质标识 → baka 系音质键（与汽水插件一致）。
  static const Map<String, String> _qishuiQualityToBaka = {
    'medium': '128k',
    'higher': '192k',
    'highest': '320k',
    'lossless': 'flac',
    'hi_res': 'hires',
    'spatial': 'atmos',
  };

  static const Map<String, int> _qishuiQualityFallbackBitrate = {
    'medium': 128000,
    'higher': 192000,
    'highest': 320000,
    'lossless': 1411000,
    'hi_res': 2304000,
    'spatial': 324000,
  };

  /// 是否为汽水系插件（名称含「汽水」/「qishui」）。
  static bool _isQishuiPlugin(EnabledMusicPlugin plugin) {
    final name = plugin.name.toLowerCase();
    return name.contains('汽水') || name.contains('qishui');
  }

  /// 输入是否为汽水链接（qishui / 汽水 / douyin.com 特征）。
  static bool _isQishuiLink(String input) {
    final t = input.toLowerCase();
    return t.contains('qishui') ||
        t.contains('汽水') ||
        t.contains('douyin.com');
  }

  /// 汽水歌单宿主直连导入：解析 ID（短链/分享文案/纯 ID 通吃）→ PC API
  /// 翻页取全 → 格式化为插件同构的曲目列表。返回 null 表示未取到歌单
  /// （ID 不可识别 / 歌单为空 / 接口失败），由调用方回退插件路径。
  Future<Map<String, dynamic>?> _importQishuiSheetDirect(
    EnabledMusicPlugin plugin,
    String input,
  ) async {
    final id = await _extractQishuiPlaylistId(input);
    if (id == null) return null;
    final detail = await _fetchQishuiPlaylistDetail(id);
    if (detail == null) return null;
    final rawTracks = detail['media_resources'];
    if (rawTracks is! List || rawTracks.isEmpty) return null;
    final songs = <Map<String, dynamic>>[];
    for (final raw in rawTracks) {
      if (raw is! Map) continue;
      final item = _formatQishuiTrack(raw);
      if (item != null) songs.add(_resetMediaItem(plugin, item));
    }
    if (songs.isEmpty) return null;
    final sheet = _parseQishuiSheetItem(detail['playlistInfo']);
    final title = sheet?['title']?.toString().trim() ?? '';
    final artwork = sheet?['artwork']?.toString() ?? '';
    return {
      'name': title.isNotEmpty ? title : '${plugin.name}歌单',
      'coverUrl': artwork.isNotEmpty ? artwork : _extractCover(songs.first),
      'songs': songs,
    };
  }

  /// 从输入（纯 ID / 分享链接 / 短链 / 分享文案）提取汽水歌单 ID。
  Future<String?> _extractQishuiPlaylistId(String input) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    if (RegExp(r'^\d+$').hasMatch(trimmed)) return trimmed;
    final direct = _extractPlaylistIdFromUrl(trimmed);
    if (direct != null) return direct;
    // 分享文案中裸露的长数字（歌单 ID 本体）
    final longId = RegExp(r'\d{10,}').firstMatch(trimmed)?.group(0);
    if (longId != null) return longId;
    // 抠出文案中的链接逐条尝试：直接可提取的用 ID，短链交给宿主解析
    final urlMatches = RegExp(
      r'''https?://[^\s@，,。、"“”'）)】]+''',
      caseSensitive: false,
    ).allMatches(trimmed);
    for (final match in urlMatches) {
      final url = match.group(0)!;
      final urlId = _extractPlaylistIdFromUrl(url);
      if (urlId != null) return urlId;
      final lower = url.toLowerCase();
      if (lower.contains('douyin.com/s/') ||
          lower.contains('qishui.douyin.com')) {
        final resolved = await _resolvePlaylistShortLink(url);
        if (resolved != null) {
          final id = _extractPlaylistIdFromUrl(resolved) ??
              (RegExp(r'^\d+$').hasMatch(resolved) ? resolved : null);
          if (id != null) return id;
        }
      }
    }
    return null;
  }

  /// 拉取汽水歌单详情：PC API cursor 翻页取全，失败/为空时 web 分享页
  /// 兜底。返回 {playlistInfo, media_resources}；两条通道都失败返回
  /// null。
  Future<Map<String, dynamic>?> _fetchQishuiPlaylistDetail(String id) async {
    final apiDetail = await _fetchQishuiDetailFromApi(id);
    if (apiDetail != null) return apiDetail;
    return _fetchQishuiDetailFromWeb(id);
  }

  Future<Map<String, dynamic>?> _fetchQishuiDetailFromApi(String id) async {
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      var cursor = '';
      Map<String, dynamic>? playlistInfo;
      final resources = <Map<String, dynamic>>[];
      final seenCursors = <String>{};
      for (var page = 0; page < 10000; page++) {
        final response = await client
            .get(
              Uri.parse(
                '$_qishuiPcApiBase/playlist/detail?$_qishuiPcQuery'
                '&playlist_id=$id'
                '&cursor=${Uri.encodeComponent(cursor)}&count=100',
              ),
              headers: _qishuiPcHeaders,
            )
            .timeout(const Duration(seconds: 20));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return null;
        }
        final decoded = jsonDecode(_decodeResponseBody(response.bodyBytes));
        if (decoded is! Map) return null;
        final mediaResources = decoded['media_resources'];
        if (mediaResources is! List) {
          if (page == 0) return null;
          throw Exception('汽水歌单分页数据异常');
        }
        if (playlistInfo == null && decoded['playlist'] is Map) {
          playlistInfo = Map<String, dynamic>.from(decoded['playlist'] as Map);
        }
        for (final item in mediaResources) {
          if (item is Map) resources.add(Map<String, dynamic>.from(item));
        }
        final hasMore = decoded['has_more'] == true ||
            decoded['has_more'] == 1 ||
            decoded['has_more'] == '1';
        if (!hasMore) {
          return {'playlistInfo': playlistInfo, 'media_resources': resources};
        }
        final next = decoded['next_cursor']?.toString() ?? '';
        if (resources.isEmpty ||
            next.isEmpty ||
            next == cursor ||
            seenCursors.contains(next)) {
          throw Exception('汽水歌单分页游标未推进');
        }
        seenCursors.add(next);
        cursor = next;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// web 分享页兜底：Googlebot UA 拿分享页 HTML，从内嵌 _ROUTER_DATA
  /// 提取歌单信息与曲目（PC API 被风控时的备用通道）。
  Future<Map<String, dynamic>?> _fetchQishuiDetailFromWeb(String id) async {
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client
          .get(
            Uri.parse('$_qishuiWebShareUrl?playlist_id=$id'),
            headers: _qishuiWebShareHeaders,
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final html = _decodeResponseBody(response.bodyBytes);
      final routerData = _extractQishuiRouterData(html);
      if (routerData == null) return null;
      final loaderData = routerData['loaderData'];
      final playlistPage = loaderData is Map ? loaderData['playlist_page'] : null;
      if (playlistPage is! Map) return null;
      final info = playlistPage['playlistInfo'];
      // 校验落地页歌单与请求 ID 一致，防止风控页/错误页误判
      if (info is! Map || info['id']?.toString() != id) return null;
      final medias = playlistPage['medias'];
      return {
        'playlistInfo': Map<String, dynamic>.from(info),
        'media_resources': [
          for (final media in (medias is List ? medias : const []))
            if (media is Map) Map<String, dynamic>.from(media),
        ],
      };
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) client.close();
    }
  }

  static Map<String, dynamic>? _extractQishuiRouterData(String html) {
    const assignment = '_ROUTER_DATA = ';
    final start = html.indexOf(assignment);
    if (start == -1) return null;
    final jsonStart = start + assignment.length;
    var jsonEnd = html.indexOf(';\nfunction runWindowFn', jsonStart);
    if (jsonEnd == -1) jsonEnd = html.indexOf(';</script>', jsonStart);
    if (jsonEnd == -1) return null;
    try {
      final decoded = jsonDecode(html.substring(jsonStart, jsonEnd));
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  /// 汽水 media_resource → 插件 parseTrackItem 同构的媒体条目。
  static Map<String, dynamic>? _formatQishuiTrack(Map raw) {
    final track = _qishuiNormalizeTrack(raw);
    if (track == null) return null;
    final isVideo = _qishuiIsVideoTrack(raw, track);
    final album = track['album'] is Map
        ? Map<String, dynamic>.from(track['album'] as Map)
        : const <String, dynamic>{};
    final videoId = _qishuiFirstText([
      track['video_id'],
      track['ugc_video_id'],
      track['id'],
      track['vid'],
    ]);
    final artwork = _qishuiFirstNonEmpty([
      _qishuiCoverUrl(album['url_cover']),
      _qishuiCoverUrl(track['cover_url']),
      _qishuiFirstUrl(track['image_url']),
      _qishuiFirstUrl(track['share_cover_url']),
      track['coverURL']?.toString() ?? '',
      track['firstFrameURL']?.toString() ?? '',
    ]);
    var artistEntries = [
      for (final artist
          in (track['artists'] is List ? track['artists'] as List : const []))
        if (artist is Map) Map<String, dynamic>.from(artist),
    ];
    if (artistEntries.isEmpty && track['author_info'] is Map) {
      artistEntries = [Map<String, dynamic>.from(track['author_info'] as Map)];
    }
    final singerList = _qishuiSingerList(artistEntries);
    final primary = singerList.isNotEmpty
        ? singerList.first
        : const <String, dynamic>{};
    final labelInfo = track['label_info'] is Map
        ? Map<String, dynamic>.from(track['label_info'] as Map)
        : const <String, dynamic>{};
    final id = track['id']?.toString() ?? '';
    final finalId = id.isNotEmpty ? id : videoId;
    if (finalId.isEmpty) return null;
    final title = _qishuiFirstNonEmpty([
      track['name']?.toString() ?? '',
      track['title']?.toString() ?? '',
      track['videoName']?.toString() ?? '',
      track['desc']?.toString() ?? '',
    ]);
    final artist = _qishuiFirstNonEmpty([
      primary['name']?.toString() ?? '',
      track['artistName']?.toString() ?? '',
      track['author']?.toString() ?? '',
    ]);
    return {
      'id': finalId,
      'title': title,
      'artist': artist,
      'artistId': primary['id']?.toString() ?? '',
      'singerList': singerList,
      'album': album['name']?.toString() ?? '',
      'albumId': album['id']?.toString() ?? '',
      'artwork': artwork,
      'duration': _qishuiDurationSeconds(
        track['duration'] ?? track['duration_ms'],
      ),
      'qualities': _qishuiQualitiesFromBitRates(track['bit_rates']),
      'fee': labelInfo['only_vip_playable'] == true ? 1 : 0,
      if (isVideo) ...{
        'mv': videoId,
        'vid': videoId,
        'is_video': true,
        'videoId': videoId,
      } else
        'vid': _qishuiFirstText([track['vid'], track['video_id']]),
    };
  }

  /// 还原曲目本体：与汽水插件 normalizeTrack 相同的层级解包。
  static Map<String, dynamic>? _qishuiNormalizeTrack(Map raw) {
    final entity = raw['entity'];
    if (entity is Map) {
      final wrapper = entity['track_wrapper'];
      if (wrapper is Map && wrapper['track'] is Map) {
        return Map<String, dynamic>.from(wrapper['track'] as Map);
      }
      for (final key in const ['track', 'video', 'ugc_video']) {
        final inner = entity[key];
        if (inner is Map) return Map<String, dynamic>.from(inner);
      }
    }
    final track = raw['track'];
    if (track is Map) return Map<String, dynamic>.from(track);
    return Map<String, dynamic>.from(raw);
  }

  /// 与汽水插件 isVideoTrack 一致的视频条目判定。
  static bool _qishuiIsVideoTrack(Map raw, Map track) {
    final entity = raw['entity'];
    if (entity is Map &&
        (entity['video'] != null || entity['ugc_video'] != null)) {
      return true;
    }
    if (raw['type'] == 'video' || raw['media_type'] == 'video') return true;
    if (track['video_id'] != null || track['ugc_video_id'] != null) {
      return true;
    }
    if (track['type'] == 'ugc_video' || track['video_type'] == 'ugc_video') {
      return true;
    }
    if (track['media_type'] == 'ugc_video') return true;
    return track['videoName'] != null;
  }

  /// 汽水封面对象（{uri, template_prefix, urls} 或字符串）→ 图片 URL。
  static String _qishuiCoverUrl(dynamic urlCover, [String size = '960:960']) {
    if (urlCover == null) return '';
    if (urlCover is String) return urlCover;
    if (urlCover is! Map) return '';
    final uri = urlCover['uri']?.toString() ?? '';
    final templatePrefix = urlCover['template_prefix']?.toString() ?? '';
    if (uri.isNotEmpty && templatePrefix.isNotEmpty) {
      return '$_qishuiImageBase$uri~$templatePrefix-resize:$size.png';
    }
    final urls = urlCover['urls'];
    if (urls is List && urls.isNotEmpty) {
      final first = urls.first?.toString() ?? '';
      if (first.isNotEmpty) {
        if (uri.isEmpty || first.contains(uri)) return first;
        return '$first$uri';
      }
    }
    return '';
  }

  static String _qishuiFirstUrl(dynamic cover) {
    if (cover is Map) {
      final urls = cover['urls'];
      if (urls is List) {
        for (final url in urls) {
          final s = url?.toString() ?? '';
          if (s.isNotEmpty) return s;
        }
      }
    }
    return '';
  }

  static String _qishuiFirstText(List<dynamic> values) {
    for (final value in values) {
      final s = value?.toString() ?? '';
      if (s.isNotEmpty && s != 'null') return s;
    }
    return '';
  }

  static String _qishuiFirstNonEmpty(List<String> candidates) {
    for (final candidate in candidates) {
      if (candidate.isNotEmpty) return candidate;
    }
    return '';
  }

  /// 与汽水插件 buildSingerList 一致的歌手列表构造。
  static List<Map<String, dynamic>> _qishuiSingerList(
    List<Map<String, dynamic>> artists,
  ) {
    final out = <Map<String, dynamic>>[];
    for (final artist in artists) {
      dynamic info = artist['user_info'];
      if (info is! Map) info = artist['author_info'];
      final userInfo = info is Map ? Map<String, dynamic>.from(info) : artist;
      final id = _qishuiFirstNonEmpty([
        userInfo['id']?.toString() ?? '',
        artist['id']?.toString() ?? '',
      ]);
      final name = _qishuiFirstNonEmpty([
        userInfo['name']?.toString() ?? '',
        userInfo['nickname']?.toString() ?? '',
        artist['name']?.toString() ?? '',
      ]);
      final avatar = _qishuiFirstNonEmpty([
        userInfo['avatar']?.toString() ?? '',
        _qishuiCoverUrl(userInfo['url_avatar'], '100:100'),
        _qishuiCoverUrl(userInfo['medium_avatar_url'], '100:100'),
        _qishuiCoverUrl(userInfo['thumb_avatar_url'], '100:100'),
      ]);
      if (id.isNotEmpty || name.isNotEmpty) {
        out.add({'id': id, 'name': name, 'avatar': avatar});
      }
    }
    return out;
  }

  /// 汽水 bit_rates → 插件同构 qualities（baka 键 →
  /// {size, bitrate, qishuiQuality}），spatial 条目按码率+体积排序映
  /// 射为 atmos / atmos_plus。
  static Map<String, dynamic> _qishuiQualitiesFromBitRates(dynamic bitRates) {
    final qualities = <String, dynamic>{};
    if (bitRates is! List) return qualities;
    final spatialEntries = <Map<String, dynamic>>[];
    for (final entry in bitRates) {
      if (entry is! Map) continue;
      final qishuiQuality = entry['quality']?.toString() ?? '';
      final bitrate = entry['br'] is num
          ? (entry['br'] as num).toInt()
          : _qishuiQualityFallbackBitrate[qishuiQuality] ?? 0;
      if (qishuiQuality == 'spatial') {
        spatialEntries.add({
          'size': entry['size'],
          'bitrate': bitrate,
          'qishuiQuality': qishuiQuality,
        });
        continue;
      }
      final qualityKey = _qishuiQualityToBaka[qishuiQuality];
      if (qualityKey == null || qualities.containsKey(qualityKey)) continue;
      qualities[qualityKey] = {
        'size': entry['size'],
        'bitrate': bitrate,
        'qishuiQuality': qishuiQuality,
      };
    }
    if (spatialEntries.isNotEmpty) {
      num score(Map<String, dynamic> entry) =>
          (entry['bitrate'] as num) * 1000000000 + _qishuiSizeScore(entry['size']);
      spatialEntries.sort((a, b) => score(b).compareTo(score(a)));
      if (spatialEntries.length > 1) {
        qualities['atmos_plus'] = spatialEntries[0];
        qualities['atmos'] = spatialEntries[1];
      } else {
        qualities['atmos'] = spatialEntries[0];
      }
    }
    return qualities;
  }

  static num _qishuiSizeScore(dynamic size) =>
      size is num ? size : (int.tryParse(size?.toString() ?? '') ?? 0);

  static int? _qishuiDurationSeconds(dynamic duration) {
    final n = duration is num ? duration.toInt() : int.tryParse('$duration');
    if (n == null || n <= 0) return null;
    return n > 10000 ? n ~/ 1000 : n;
  }

  /// 汽水 playlist 信息 → 插件 parsePlaylistItem 同构的歌单元数据。
  static Map<String, dynamic>? _parseQishuiSheetItem(dynamic raw) {
    if (raw is! Map) return null;
    final owner = raw['owner'] is Map
        ? Map<String, dynamic>.from(raw['owner'] as Map)
        : const <String, dynamic>{};
    final userArtistInfo = raw['user_artist_info'];
    final userBrief = userArtistInfo is Map && userArtistInfo['user_brief'] is Map
        ? Map<String, dynamic>.from(userArtistInfo['user_brief'] as Map)
        : const <String, dynamic>{};
    final resourceCnt = raw['resource_cnt'];
    final worksNum = _qishuiToInt(raw['count_tracks']) ??
        _qishuiToInt(resourceCnt is Map ? resourceCnt['track_cnt'] : null) ??
        0;
    final labelInfo = raw['label_info'];
    return {
      'id': raw['id']?.toString() ?? '',
      'title': _qishuiFirstNonEmpty([
        raw['title']?.toString() ?? '',
        raw['public_title']?.toString() ?? '',
        raw['name']?.toString() ?? '',
      ]),
      'artist': _qishuiFirstNonEmpty([
        owner['nickname']?.toString() ?? '',
        userBrief['nickname']?.toString() ?? '',
      ]),
      'createUserId': _qishuiFirstNonEmpty([
        owner['id']?.toString() ?? '',
        userBrief['id']?.toString() ?? '',
      ]),
      'description': raw['desc']?.toString() ?? '',
      'artwork': _qishuiCoverUrl(raw['url_cover']),
      'createTime': _qishuiToInt(raw['create_time']) ?? 0,
      'worksNum': worksNum,
      'fee': labelInfo is Map && labelInfo['only_vip_playable'] == true
          ? 1
          : 0,
      '_bakaSourceType': 'playlist',
    };
  }

  static int? _qishuiToInt(dynamic value) {
    if (value is num && value.isFinite) return value.toInt();
    return null;
  }

  /// QQ 歌单超出插件单次整单上限（约 999 首）时，直接调用官方
  /// uniform_get_Dissinfo 接口按 song_begin 偏移补齐剩余曲目。
  /// 补齐的歌曲按 baka 系 QQ 插件 formatMusicItem 的字段结构归一化，
  /// 播放与音质解析继续走插件管线（getMediaSource 只依赖 songmid 与
  /// qualities）。接口失败时静默返回已补齐的部分，不影响导入结果。
  Future<List<Map<String, dynamic>>> _topUpQqDissSongs(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> importedSheet,
    List<Map<String, dynamic>> imported,
  ) async {
    final disstid = importedSheet['id']?.toString().trim() ?? '';
    if (!RegExp(r'^\d+$').hasMatch(disstid)) return const [];
    var total = 0;
    for (final key in const ['worksNum', 'trackCount', 'count', 'total']) {
      final value = importedSheet[key];
      final parsed = value is num
          ? value.toInt()
          : int.tryParse(value?.toString() ?? '');
      if (parsed != null && parsed > total) total = parsed;
    }
    if (total <= imported.length) return const [];
    final seen = <String>{
      for (final song in imported)
        song['songmid']?.toString() ?? song['id']?.toString() ?? '',
    }..remove('');
    final extra = <Map<String, dynamic>>[];
    var begin = imported.length;
    // 安全上限：防止接口异常时无限翻页；正常会因空页/取满提前结束。
    while (begin < total && begin < 10000) {
      final page = await _fetchQqDissSonglist(disstid, begin);
      if (page.isEmpty) break;
      var added = 0;
      for (final raw in page) {
        final item = _normalizeQqDissSong(raw);
        final key = item['songmid']?.toString() ?? '';
        if (key.isEmpty || !seen.add(key)) continue;
        extra.add(_resetMediaItem(plugin, item));
        added++;
      }
      if (added == 0) break;
      begin += page.length;
    }
    return extra;
  }

  /// 拉取 QQ 歌单详情的指定偏移页（uniform_get_Dissinfo）。
  /// song_num 给 2000：接口对单次返回约 999 首封顶，一次取大一些
  /// 可以减少大歌单的请求次数。
  Future<List<Map<String, dynamic>>> _fetchQqDissSonglist(
    String disstid,
    int begin,
  ) async {
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client
          .post(
            Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'),
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/120.0.0.0 Safari/537.36',
              'Referer': 'https://y.qq.com/',
              'Origin': 'https://y.qq.com',
              'Content-Type': 'application/json;charset=UTF-8',
            },
            body: jsonEncode({
              'comm': {'ct': 24, 'cv': 4747474, 'uin': 0},
              'req': {
                'module': 'music.srfDissInfo.aiDissInfo',
                'method': 'uniform_get_Dissinfo',
                'param': {
                  'disstid': int.tryParse(disstid) ?? 0,
                  'userinfo': 1,
                  'tag': 1,
                  'orderlist': 1,
                  'song_begin': begin,
                  'song_num': 2000,
                  'onlysonglist': 0,
                  'enc_host_uin': '',
                },
              },
            }),
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return const [];
      }
      final decoded = jsonDecode(_decodeResponseBody(response.bodyBytes));
      if (decoded is! Map) return const [];
      final req = decoded['req'];
      final data = req is Map ? req['data'] : null;
      final songlist = data is Map ? data['songlist'] : null;
      if (songlist is! List) return const [];
      return songlist.whereType<Map>().map(Map<String, dynamic>.from).toList();
    } catch (_) {
      return const [];
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// QQ uniform_get_Dissinfo 原始歌曲 → 插件媒体条目结构，
  /// 字段对齐 baka 系 QQ 插件的 formatMusicItem / parseQualities。
  static Map<String, dynamic> _normalizeQqDissSong(Map raw) {
    final album = raw['album'] is Map
        ? Map<String, dynamic>.from(raw['album'] as Map)
        : const <String, dynamic>{};
    final rawSingers = raw['singer'] is List ? raw['singer'] as List : const [];
    final singers = [
      for (final singer in rawSingers.whereType<Map>())
        Map<String, dynamic>.from(singer),
    ];
    final artist = singers
        .map((singer) => singer['name']?.toString() ?? '')
        .where((name) => name.isNotEmpty)
        .join(', ');
    final file = raw['file'] is Map
        ? Map<String, dynamic>.from(raw['file'] as Map)
        : const <String, dynamic>{};
    final qualities = <String, Map<String, int>>{};
    void addQuality(String quality, dynamic size, int bitrate) {
      final bytes = size is num ? size.toInt() : int.tryParse('$size') ?? 0;
      if (bytes > 0) {
        qualities[quality] = {'size': bytes, 'bitrate': bitrate};
      }
    }

    addQuality('128k', file['size_128mp3'], 128000);
    addQuality('320k', file['size_320mp3'], 320000);
    addQuality('flac', file['size_flac'], 1411000);
    addQuality('hires', file['size_hires'], 1536000);
    addQuality('dolby', file['size_dolby'], 1411000);
    final sizeNew = file['size_new'];
    if (sizeNew is List) {
      int sizeAt(int index) =>
          index < sizeNew.length && sizeNew[index] is num
          ? (sizeNew[index] as num).toInt()
          : 0;
      addQuality('master', sizeAt(0), 2304000);
      addQuality('atmos', sizeAt(1), 1411000);
      addQuality('atmos_plus', sizeAt(2), 1411000);
      addQuality('vinyl', sizeAt(4), 2500000);
    }
    final albumMid = album['mid']?.toString() ?? '';
    final albumPmid = album['pmid']?.toString() ?? '';
    final coverMid = albumPmid.isNotEmpty ? albumPmid : albumMid;
    return {
      'id': raw['id'],
      'songmid': raw['mid']?.toString() ?? '',
      'title': raw['title'] ?? raw['name'] ?? '',
      'artist': artist,
      'singerList': singers,
      'artwork': coverMid.isEmpty
          ? ''
          : 'https://y.gtimg.cn/music/photo_new/'
                'T002R800x800M000$coverMid.jpg',
      'album': album['title'] ?? album['name'] ?? '',
      'duration': raw['interval'] ?? 0,
      'albumid': album['id']?.toString() ?? '',
      'albummid': albumMid,
      'qualities': qualities,
    };
  }

  Future<List<Map<String, dynamic>>> _loadMusicFreePlaylistSongs(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> sheet, {
    required String kind,
  }) async {
    final method = switch (kind) {
      'album' => 'getAlbumInfo',
      'top' => 'getTopListDetail',
      _ => 'getMusicSheetInfo',
    };
    // 未实现该详情接口的插件无法拉取曲目：榜单无兜底直接返回空；
    // 歌单/专辑的兜底（按标题搜索）由各自调用方负责。
    if (kind == 'top' && !plugin.mayHaveMethod(method)) return const [];
    var songs = <Map<String, dynamic>>[];
    final seen = <String>{};
    // 分页拉取歌单全部曲目（对齐前身 XianYu-Music-mobile 的导入逻辑）。
    // 只以插件返回的 isEnd / 空页 / 全重复 / 曲目数 / 短页判断结束，
    // 不按固定数量猜页大小——QQ 等插件每页不足 30 首时，按 30 猜测会
    // 提前截断导致歌单导入不完整。
    var maxPageSize = 0;
    var total = 0;
    for (final key in const ['trackCount', 'count', 'total', 'worksNum']) {
      final value = sheet[key];
      if (value is num && value > total) total = value.toInt();
      if (value is String) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null && parsed > total) total = parsed;
      }
    }
    for (var page = 1; page <= 50; page++) {
      dynamic detail;
      try {
        detail = await _callOnCurrentIsolate(plugin, method, [sheet, page]);
      } catch (_) {
        if (songs.isNotEmpty) break;
        // 普通歌单详情不可用时，按电脑版逻辑用歌单标题搜索歌曲兜底。
        if (kind == 'sheet' && page == 1) {
          final title = _playlistName(sheet, '').trim();
          if (title.isNotEmpty) {
            final searched = await _callOnCurrentIsolate(plugin, 'search', [
              title,
              1,
              'music',
            ]);
            return _extractResultList(
              searched,
            ).map((song) => _resetMediaItem(plugin, song)).toList();
          }
        }
        rethrow;
      }
      final pageSongs = _extractResultList(detail);
      if (pageSongs.isEmpty) {
        if (songs.isEmpty && kind == 'sheet' && page == 1) {
          final title = _playlistName(sheet, '').trim();
          if (title.isNotEmpty) {
            final searched = await _callOnCurrentIsolate(plugin, 'search', [
              title,
              1,
              'music',
            ]);
            return _extractResultList(
              searched,
            ).map((song) => _resetMediaItem(plugin, song)).toList();
          }
        }
        break;
      }
      var added = 0;
      for (final raw in pageSongs) {
        final song = _resetMediaItem(plugin, raw);
        final key = _songIdentity(song);
        if (seen.add(key)) {
          songs.add(song);
          added++;
        }
      }
      // 榜单详情接口（kind: 'top'）在曲目总数未知且单页返回大结果
      // （≥50 首）时视为全量返回：酷我等插件的 getTopListDetail 固定
      // rn=80 且不支持翻页参数，继续翻页只会原样重拉全榜（80 首 × 2
      // 个封面/音质请求 × 2 轮），白白翻倍请求量。
      if (kind == 'top' && total == 0 && page == 1 && pageSongs.length >= 50) {
        break;
      }
      // 全是重复曲目：插件忽略 page 参数每页返回同一批，视为结束。
      if (added == 0) break;
      if (detail is Map && detail['isEnd'] == true) break;
      // 歌单曲目数已知且已取满，视为结束。
      if (total > 0 && songs.length >= total) break;
      if (pageSongs.length > maxPageSize) maxPageSize = pageSongs.length;
      // 短页：比已见过的最大页短，即最后一页（允许插件自定义页大小）。
      if (pageSongs.length < maxPageSize) break;
    }
    // 网易系歌单/专辑/榜单接口对部分 OST 专辑只返回数值 picId（超出
    // JS 安全整数，插件无法生成封面地址），与搜索/导入路径一致补全。
    if (songs.isNotEmpty &&
        (_isNeteaseMusicPlugin(plugin) || songs.any(_looksLikeNeteaseTrack))) {
      songs = await _backfillNeteaseTrackMeta(songs);
    }
    return songs;
  }

  static List<Map<String, dynamic>> _extractTopListItems(dynamic value) {
    final categories = value is List
        ? value.whereType<Map>().map(Map<String, dynamic>.from)
        : _extractResultList(value);
    final result = <Map<String, dynamic>>[];
    for (final category in categories) {
      final nested = category['data'];
      if (nested is List) {
        for (final item in nested.whereType<Map>()) {
          result.add(Map<String, dynamic>.from(item));
        }
      } else if (category['id'] != null || category['title'] != null) {
        result.add(category);
      }
    }
    return result;
  }

  /// 输入携带数字 ID（分享链接、酷狗码、纯数字歌单 ID）时要求搜索结果
  /// 的 ID 精确一致才采用；对不上返回 null 让调用方继续下一层回退——
  /// 把链接/数字码当关键词搜出的歌单与目标歌单无关（酷狗搜索纯数字
  /// 会返回名称巧合的热门歌单，曾被误导入）。纯文本名称输入仍取第一条。
  static Map<String, dynamic>? _bestMatchingPlaylist(
    List<Map<String, dynamic>> sheets,
    String input,
  ) {
    final matches = RegExp(r'\d+').allMatches(input).toList();
    final wanted = matches.isEmpty ? null : matches.last.group(0);
    if (wanted != null) {
      for (final sheet in sheets) {
        for (final key in const ['id', 'playlistId', 'sheetId', 'musicId']) {
          if (sheet[key]?.toString() == wanted) return sheet;
        }
      }
      return null;
    }
    return sheets.first;
  }

  static String _playlistName(Map<String, dynamic> sheet, String pluginName) {
    for (final key in const ['title', 'name', 'playlistName', 'sheetName']) {
      final value = sheet[key]
          ?.toString()
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .trim();
      if (value?.isNotEmpty == true) return value!;
    }
    return pluginName.trim().isEmpty ? '' : '$pluginName歌单';
  }

  static String _songIdentity(Map<String, dynamic> song) {
    for (final key in const [
      'id',
      'songId',
      'musicId',
      'mid',
      'songmid',
      'hash',
    ]) {
      final value = song[key]?.toString().trim() ?? '';
      if (value.isNotEmpty) return '$key:$value';
    }
    return jsonEncode(song);
  }

  static bool _isQqMusicPlugin(EnabledMusicPlugin plugin) {
    final name = plugin.name.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final id = plugin.id.toLowerCase();
    return name.contains('qq音乐') ||
        name.contains('qqmusic') ||
        name == 'qq' ||
        id.contains('qq-music') ||
        id.contains('qq_music');
  }

  static bool _isNeteaseMusicPlugin(EnabledMusicPlugin plugin) {
    final name = plugin.name.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final id = plugin.id.toLowerCase();
    return name.contains('网易云') ||
        name.contains('netease') ||
        id == 'wy' ||
        id.contains('netease');
  }

  static bool _isBilibiliPlugin(EnabledMusicPlugin plugin) {
    final value = '${plugin.id} ${plugin.name}'.toLowerCase();
    return value.contains('bilibili') ||
        value.contains('哔哩') ||
        value.contains('b站');
  }

  final Map<String, bool> _mvSupportCache = {};

  /// 判断 MusicFree 插件是否声明了 `getMvSource` 扩展。不执行插件脚本，
  /// 直接扫描插件源码，供菜单展示前快速判断（与用户变量声明扫描同一思路）。
  Future<bool> pluginSupportsMvSource(EnabledMusicPlugin plugin) async {
    if (plugin.isLx) return false;
    // animemusic 插件由宿主直连 REST（music/mv/search、music/mv/url）。
    // animemusic/1 单平台插件按其平台查 MV 画质表：qishui 等后端未
    // 开放 MV 的平台返回 false；v2/v3/v4/baka 多平台聚合保持 true。
    if (plugin.animemusicApi.trim().isNotEmpty) {
      if (!plugin.isAnimemusic) return true;
      return _animemusicMvQuality.containsKey(
        _toAnimemusicPlatformCode(plugin.animemusicPlatform),
      );
    }
    final cached = _mvSupportCache[plugin.id];
    if (cached != null) return cached;
    bool supported = false;
    try {
      final source = await _loadPluginSource(plugin);
      supported = source.contains('getMvSource');
    } catch (_) {
      supported = false;
    }
    _mvSupportCache[plugin.id] = supported;
    return supported;
  }

  /// 参考 BakaMusic 的 canPlayMusicVideo：歌曲需携带 MV 标识字段，
  /// 插件才有机会解析出 MV 播放源。
  static bool hasMvIdentifier(Map<String, dynamic>? rawData) {
    if (rawData == null || rawData.isEmpty) return false;
    const keys = [
      'mv',
      'mvId',
      'mvid',
      'mvHash',
      'mvVid',
      'mvCopyrightId',
      'videoId',
      'is_video',
      'bvid',
    ];

    bool check(Map<dynamic, dynamic> data) => keys.any((key) {
      final value = data[key];
      if (value == null) return false;
      if (value is bool) return value;
      if (value is num) return value != 0;
      final text = value.toString().trim();
      return text.isNotEmpty && text != '0' && text != 'false';
    });

    if (check(rawData)) return true;
    final nested = rawData['rawData'];
    return nested is Map && check(nested);
  }

  static bool _looksLikeNeteaseTrack(Map<String, dynamic> raw) {
    for (final node in _nestedTrackNodes(raw)) {
      for (final key in const ['platform', 'source', 'vendor']) {
        final value = node[key]?.toString().toLowerCase() ?? '';
        if (value.contains('网易') || value.contains('netease')) return true;
      }
      // al/ar/dt 是网易云 v3 歌曲对象的特征字段；picId_str
      // 则是搜索接口最常见的封面标识。
      if (node['al'] is Map ||
          node.containsKey('picId_str') ||
          node.containsKey('pic_str')) {
        return true;
      }
    }
    final cover = _extractCover(raw);
    final host = Uri.tryParse(cover)?.host.toLowerCase() ?? '';
    if (host == 'music.126.net' || host.endsWith('.music.126.net')) return true;
    final url = raw['url']?.toString().toLowerCase() ?? '';
    return url.contains('/wy/') || url.contains('music.163.com');
  }

  static String _extractTrackId(Map<String, dynamic> raw) {
    for (final node in _nestedTrackNodes(raw)) {
      for (final key in const [
        'id',
        'songId',
        'songid',
        'musicId',
        'musicid',
        'songmid',
      ]) {
        final id = node[key]?.toString().trim() ?? '';
        if (RegExp(r'^\d+$').hasMatch(id)) return id;
      }
    }
    return '';
  }

  Future<List<Map<String, dynamic>>> _backfillNeteaseTrackMeta(
    List<Map<String, dynamic>> items,
  ) async {
    final ids = <String>{};
    for (final raw in items) {
      final id = _extractTrackId(raw);
      if (id.isEmpty) continue;
      final cached = _neteaseTrackMetaCache[id];
      final needsCover =
          _extractCover(raw).isEmpty && (cached?.coverUrl.isEmpty ?? true);
      final needsDuration =
          _parseDuration(raw) <= 0 && (cached?.durationMs ?? 0) <= 0;
      if (needsCover || needsDuration) ids.add(id);
    }

    if (ids.isNotEmpty) {
      final ownsClient = httpClient == null;
      final client = httpClient ?? http.Client();
      try {
        final numericIds = ids.map(int.parse).toList();
        final requests = [
          Uri.https('music.163.com', '/api/song/detail/', {
            'ids': jsonEncode(numericIds),
          }),
          Uri.https('music.163.com', '/api/v3/song/detail', {
            'c': jsonEncode([
              for (final id in numericIds) {'id': id},
            ]),
          }),
        ];
        for (final uri in requests) {
          await _fetchNeteaseTrackMeta(client, uri);
          if (ids.every((id) {
            final meta = _neteaseTrackMetaCache[id];
            return meta != null &&
                meta.coverUrl.isNotEmpty &&
                meta.durationMs > 0;
          })) {
            break;
          }
        }
      } catch (_) {
        // 详情接口不可用时仍显示插件原搜索结果，不让补封面阻断搜索。
      } finally {
        if (ownsClient) client.close();
      }
    }

    return items.map((raw) {
      final patched = Map<String, dynamic>.from(raw);
      final existingCover = _extractCover(patched);
      if (existingCover.isNotEmpty) {
        // _extractCover 同时负责把网易云明文地址升级为 HTTPS。写回 artwork
        // 可确保播放队列和持久化会话里也不会继续保存失效的 HTTP 地址。
        patched['artwork'] = existingCover;
      }
      final meta = _neteaseTrackMetaCache[_extractTrackId(raw)];
      if (meta == null) return patched;
      if (existingCover.isEmpty && meta.coverUrl.isNotEmpty) {
        patched['artwork'] = meta.coverUrl;
      }
      if (_parseDuration(patched) <= 0 && meta.durationMs > 0) {
        patched['duration'] = meta.durationMs;
      }
      return patched;
    }).toList();
  }

  /// 播放时为缺少封面的网易系歌曲补拉专辑封面。历史会话/歌单里的
  /// OST 歌曲可能带着空 artwork 持久化（接口当时只返回数值 picId），
  /// 播放时通过 song/detail 现场补全。失败返回空串，不影响播放。
  Future<String> fetchNeteaseTrackCover(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    if (!_isNeteaseMusicPlugin(plugin) && !_looksLikeNeteaseTrack(rawData)) {
      return '';
    }
    if (_extractCover(rawData).isNotEmpty) return '';
    final id = _extractTrackId(rawData);
    if (id.isEmpty || !RegExp(r'^\d+$').hasMatch(id)) return '';
    final cached = _neteaseTrackMetaCache[id];
    if (cached?.coverUrl.isNotEmpty == true) return cached!.coverUrl;
    final patched = await _backfillNeteaseTrackMeta([
      Map<String, dynamic>.from(rawData),
    ]);
    return patched.isEmpty ? '' : _extractCover(patched.first);
  }

  /// 后台 isolate 注入的 HTTP 客户端（_PluginBackgroundHttpClient）为
  /// QuickJS XHR 桥接安全把响应体包装成 `__XY_HTTP_BODY_BASE64__` +
  /// Base64。Dart 侧直连接口复用同一客户端时，解析前必须剥离包装，
  /// 否则 jsonDecode 抛异常被上层 catch 吞掉，网易云元数据补全 / QQ
  /// 搜索直连在后台路径会静默失效。
  static String _decodeResponseBody(List<int> bodyBytes) {
    final body = utf8.decode(bodyBytes, allowMalformed: true);
    const prefix = '__XY_HTTP_BODY_BASE64__';
    if (body.startsWith(prefix)) {
      try {
        return utf8.decode(
          base64Decode(body.substring(prefix.length)),
          allowMalformed: true,
        );
      } catch (_) {
        return body;
      }
    }
    return body;
  }

  Future<void> _fetchNeteaseTrackMeta(http.Client client, Uri uri) async {
    final response = await client
        .get(
          uri,
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
            'Referer': 'https://music.163.com/',
          },
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode < 200 || response.statusCode >= 300) return;
    final decoded = jsonDecode(_decodeResponseBody(response.bodyBytes));
    final songs = decoded is Map ? decoded['songs'] : null;
    if (songs is! List) return;
    for (final value in songs.whereType<Map>()) {
      final song = Map<String, dynamic>.from(value);
      final id = song['id']?.toString() ?? '';
      final album = song['album'] ?? song['al'];
      final coverUrl = album is Map
          ? _normalizeImageUrl(album['picUrl']?.toString() ?? '')
          : '';
      final duration = song['duration'] ?? song['dt'];
      final previous = _neteaseTrackMetaCache[id];
      _neteaseTrackMetaCache[id] = _NeteaseTrackMeta(
        coverUrl: coverUrl.isNotEmpty ? coverUrl : previous?.coverUrl ?? '',
        durationMs: duration is num && duration > 0
            ? duration.toInt()
            : previous?.durationMs ?? 0,
      );
    }
    while (_neteaseTrackMetaCache.length > _neteaseTrackMetaCacheLimit) {
      _neteaseTrackMetaCache.remove(_neteaseTrackMetaCache.keys.first);
    }
  }

  Future<List<Map<String, dynamic>>> _searchQqWebFallback(
    String keyword,
  ) async {
    final uri = Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
      'format': 'json',
      'inCharset': 'utf-8',
      'outCharset': 'utf-8',
      'cr': '1',
      'platform': 'h5',
      'catZhida': '0',
      'w': keyword,
      'p': '1',
      'n': '30',
    });
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client
          .get(
            uri,
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) '
                  'AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1',
              'Referer': 'https://y.qq.com/',
            },
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(_decodeResponseBody(response.bodyBytes));
      if (decoded is! Map || decoded['code'] != 0) {
        throw Exception('接口返回状态异常');
      }
      final data = decoded['data'];
      final song = data is Map ? data['song'] : null;
      final rawList = song is Map ? song['list'] : null;
      if (rawList is! List) throw Exception('接口没有返回歌曲列表');
      return rawList
          .whereType<Map>()
          .map(_normalizeQqSearchSong)
          .where((item) => item['songmid'].toString().isNotEmpty)
          .toList();
    } finally {
      if (ownsClient) client.close();
    }
  }

  static Map<String, dynamic> _normalizeQqSearchSong(Map rawValue) {
    final raw = Map<String, dynamic>.from(rawValue);
    final songMid = (raw['songmid'] ?? raw['mid'] ?? raw['media_mid'] ?? '')
        .toString();
    final songId = (raw['songid'] ?? raw['id'] ?? songMid).toString();
    final singers = <Map<String, dynamic>>[];
    final rawSingers = raw['singer'] ?? raw['singers'];
    if (rawSingers is List) {
      for (final singer in rawSingers.whereType<Map>()) {
        singers.add(Map<String, dynamic>.from(singer));
      }
    } else if (rawSingers is Map) {
      singers.add(Map<String, dynamic>.from(rawSingers));
    }
    final artist = singers
        .map((singer) => singer['name']?.toString() ?? '')
        .where((name) => name.isNotEmpty)
        .join(', ');
    final albumMid = (raw['albummid'] ?? raw['album_mid'] ?? '').toString();
    final qualities = <String, Map<String, int>>{};

    void addQuality(String quality, dynamic size, int bitrate) {
      final bytes = size is num ? size.toInt() : int.tryParse('$size') ?? 0;
      if (bytes > 0) {
        qualities[quality] = {'size': bytes, 'bitrate': bitrate};
      }
    }

    addQuality('128k', raw['size128'], 128000);
    addQuality('320k', raw['size320'], 320000);
    addQuality('flac', raw['sizeflac'], 1411000);
    return {
      'id': songId,
      'songmid': songMid,
      'mid': songMid,
      'title': raw['songname'] ?? raw['title'] ?? '',
      'artist': artist,
      'singerList': singers,
      'album': raw['albumname'] ?? '',
      'albumid': raw['albumid']?.toString() ?? '',
      'albummid': albumMid,
      'artwork': albumMid.isEmpty
          ? ''
          : 'https://y.gtimg.cn/music/photo_new/'
                'T002R800x800M000$albumMid.jpg',
      'duration': raw['interval'] ?? 0,
      'qualities': qualities,
    };
  }

  Future<PluginMediaSource> resolveMediaSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
    bool bypassCache = false,
  }) async {
    final quality = _effectiveResolveQuality(plugin, rawData, preferredQuality);
    final cacheKey = _mediaSourceCacheKey(plugin, rawData, quality);
    if (!bypassCache) {
      final entry = _mediaSourceCache[cacheKey];
      if (entry != null) {
        if (entry.source != null &&
            DateTime.now().difference(entry.cachedAt) < _mediaSourceCacheTtl) {
          // 已播过的地址还要再验一次「复用窗口」：播完一首再回播时，
          // 旧直链多半已过 CDN 时效，直接复用等于先让播放器等一次失败。
          if (!_isCachedSourceStale(entry)) {
            return entry.source!;
          }
          AppLogStore.instance.add(
            '[播放链路] ${plugin.name} 直链已提交播放 '
            '${DateTime.now().difference(entry.consumedAt!).inSeconds}s，'
            '超出复用窗口，重新解析以拿到新鲜地址',
          );
        }
        // 解析正在进行：并发调用（预取 + 用户点播）合并为同一请求。
        final inFlight = entry.inFlight;
        if (inFlight != null) return inFlight;
      }
    }
    Future<PluginMediaSource> resolve(String? quality) async {
      _activeResolves++;
      final resolveStopwatch = Stopwatch()..start();
      try {
        final source = await _resolveMediaSourceUncached(
          plugin,
          rawData,
          quality,
        );
        if (resolveStopwatch.elapsedMilliseconds > 3000) {
          AppLogStore.instance.add(
            '[播放链路] 音源解析 ${plugin.name} '
            '音质${quality ?? ''} ${resolveStopwatch.elapsedMilliseconds}ms（>3s）',
          );
        }
        return source;
      } finally {
        _activeResolves--;
      }
    }

    final future = resolve(quality);
    final entry = _mediaSourceCache.putIfAbsent(
      cacheKey,
      () => _MediaSourceCacheEntry(DateTime.now()),
    );
    entry.inFlight = future;
    _trimMediaSourceCache(cacheKey);
    // 命中「密文流无密钥」闸门：标记后不再走底部的 320k 兜底重试（同一结果）。
    var cipherBlocked = false;
    try {
      final source = await future;
      // 【取流层可播放性闸门】任何分支（LX 脚本/公共解析/IKUN 直连/静默插件/
      // 动画源）拿到的密文流（.mgg/.mflac 系列 QMCv2）都必须带 ekey 或 cek 才
      // 能边拉边解密；缺密钥时下发的是一串随机字节，播放器把它当损坏容器，
      // 起播即失败。这类地址绝不能当成功返回、更不能入缓存——一旦入缓存，同一
      // 首歌在 TTL 内每次点播都拿同一个死链，表现为「点了就报错/不出声」，用户
      // 无从自救。命中即自动降级到最兼容的明文档重解析一次；仍拿不到可播地址
      // 就抛带原因的明确错误，交给上层失败策略换源/换歌。
      if (_isCipherStreamWithoutKey(source)) {
        cipherBlocked = true;
        entry.inFlight = null;
        AppLogStore.instance.add(
          '[播放链路] ${plugin.name} 音质${preferredQuality ?? ''} 取到无密钥 '
          'QMC 密文流（${_qmcCipherExtension(source.url)}），不可播放：'
          '不入缓存，降档到 $_plaintextFallbackQuality 重解析',
          level: AppLogLevel.warning,
        );
        final preferred = preferredQuality?.trim().toLowerCase() ?? '';
        if (preferred == _plaintextFallbackQuality) {
          throw PluginUnplayableCipherException(
            '音源「${plugin.name}」返回 QMC 加密流但缺少 ekey/cek，'
            '无法解密播放（已降到 $_plaintextFallbackQuality 仍不可播）',
          );
        }
        final fallback = await resolve(_plaintextFallbackQuality);
        if (_isCipherStreamWithoutKey(fallback)) {
          throw PluginUnplayableCipherException(
            '音源「${plugin.name}」返回 QMC 加密流但缺少 ekey/cek，'
            '无法解密播放（已降到 $_plaintextFallbackQuality 仍不可播）',
          );
        }
        AppLogStore.instance.add(
          '[播放链路] ${plugin.name} 降档 $_plaintextFallbackQuality 取得可播直链'
          '（${_isQmcCipherUrl(fallback.url) ? "密文流已带密钥" : "明文流"}）',
        );
        entry
          ..source = fallback
          ..cachedAt = DateTime.now()
          ..inFlight = null
          ..consumedAt = null;
        return fallback;
      }
      entry
        ..source = source
        ..cachedAt = DateTime.now()
        ..inFlight = null
        ..consumedAt = null;
      return source;
    } catch (error) {
      entry.inFlight = null;
      // 解析失败不留缓存（含 in-flight 占位），下次调用重新走插件。
      if (identical(_mediaSourceCache[cacheKey], entry)) {
        _mediaSourceCache.remove(cacheKey);
      }
      // 密文闸门已给出定论：再跑一遍 320k 兜底只会重复撞同一结果。
      if (cipherBlocked || quality == bilibiliOriginalAudioQuality) rethrow;
      // 连接级错误（LX 音源服务器不可达）与音质无关：用 320k 兜底重试
      // 只会对同一台不可达服务器把整条音质链再撞一遍（多花数秒），直接
      // 上抛，交给 fallback 链换源与熔断处理。
      if (plugin.isLx && _isLxConnectivityError(error.toString())) rethrow;
      // 音质偏好是跨歌曲保存的，但插件支持的档位是逐首歌曲变化的。
      // 某些插件遇到不支持的 super/母带档位会直接抛错，导致原本可播
      // 的歌曲也被判定为播放失败；失败时用最兼容的 320k 再解析一次。
      final preferred = preferredQuality?.trim() ?? '';
      if (preferred.isEmpty || preferred.toLowerCase() == '320k') rethrow;
      try {
        return await resolve('320k');
      } catch (_) {
        rethrow;
      }
    }
  }

  /// 统一推导「解析时实际使用的音质档」，缓存键必须与之对齐。
  ///
  /// B 站音视频固定用原始音质档（不看用户偏好），如果缓存键仍按偏好档
  /// 计算，失效与消费标记就会落到另一个键上：缓存永远删不掉，回播时
  /// 每次都拿到同一条过期直链。
  String? _effectiveResolveQuality(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String? preferredQuality,
  ) {
    final bilibiliOnly = !plugin.isLx &&
        !plugin.isAnimemusic &&
        (_isBilibiliPlugin(plugin) ||
            hasBilibiliOriginalAudio(pluginId: plugin.id, rawData: rawData));
    return bilibiliOnly ? bilibiliOriginalAudioQuality : preferredQuality;
  }

  /// 播放地址 setUrl 失败时使缓存条目失效（地址可能已过 CDN 时效），
  /// 强制下一次解析重新请求插件。
  void invalidateMediaSourceCache(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? quality,
  }) {
    _mediaSourceCache.remove(
      _mediaSourceCacheKey(
        plugin,
        rawData,
        _effectiveResolveQuality(plugin, rawData, quality),
      ),
    );
  }

  /// 标记「这条直链已经被真正提交给播放器」，供缓存复用窗口判定用。
  ///
  /// 只有提交成功（setUrl 返回）后才调用：预取与「解析了但没播」的条目
  /// 不该被当成已消费，否则用户刚点开就切走再点回来会被无谓地重新解析。
  /// 找不到对应条目时静默返回，不影响播放主链路。
  void markMediaSourceConsumed(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? quality,
  }) {
    final entry = _mediaSourceCache[_mediaSourceCacheKey(
      plugin,
      rawData,
      _effectiveResolveQuality(plugin, rawData, quality),
    )];
    if (entry == null || entry.source == null) return;
    entry.consumedAt = DateTime.now();
  }

  /// 缓存条目是否「已播过且超出复用窗口」：命中即为可能过期的直链。
  bool _isCachedSourceStale(_MediaSourceCacheEntry entry) {
    final consumedAt = entry.consumedAt;
    if (consumedAt == null) return false;
    return DateTime.now().difference(consumedAt) >
        _mediaSourceConsumedReuseWindow;
  }

  Future<PluginMediaSource> _resolveMediaSourceUncached(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String? quality,
  ) async {
    if (plugin.isLx) {
      return _resolveLxMediaSource(
        plugin,
        rawData,
        preferredQuality: quality,
      );
    }
    if (plugin.isAnimemusic) {
      return _resolveAnimemusicMediaSource(plugin, rawData, quality);
    }
    if (_runsPluginsInBackground) {
      try {
        final response = await _runPluginOperation(
          plugin,
          'resolveMediaSource',
          {'rawData': rawData, 'preferredQuality': quality},
        );
        final source = _toMediaSource(response);
        if (source == null) throw Exception('插件没有返回可播放地址');
        return source;
      } catch (error) {
        // 惜梦系插件播放兜底：baka 版脚本的 FALLBACK_BASE（站点根）
        // 部署上没有 API 路由，插件解析必然失败，由宿主直连后端
        // music/url 补齐。
        if (plugin.animemusicApi.trim().isNotEmpty) {
          return _resolveAnimemusicMediaSource(plugin, rawData, quality);
        }
        rethrow;
      }
    }
    try {
      return await _resolveMediaSourceOnCurrentIsolate(
        plugin,
        rawData,
        preferredQuality: quality,
      );
    } catch (error) {
      if (plugin.animemusicApi.trim().isNotEmpty) {
        return _resolveAnimemusicMediaSource(plugin, rawData, quality);
      }
      rethrow;
    }
  }

  String _mediaSourceCacheKey(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String? quality,
  ) {
    // 洛雪音源歌曲的歌曲 id 位于 pluginData['lx'] 内层（外层是识曲
    // 快照）；不从内层提取会让同一插件的所有 lx 歌曲共享空 id 键。
    final Map raw = rawData['lx'] is Map
        ? Map<String, dynamic>.from(rawData['lx'] as Map)
        : rawData;
    final songId =
        (raw['id'] ??
                raw['songId'] ??
                raw['songmid'] ??
                raw['mid'] ??
                raw['hash'] ??
                raw['url'] ??
                rawData['url'] ??
                '')
            .toString();
    if (songId.isEmpty) {
      // 兜底：无法提取稳定歌曲 id 时退回整份 rawData 的内容散列，
      // 避免不同歌曲错误共享同一条缓存。
      return '${plugin.id}\u0000${rawData.hashCode}\u0000${quality?.trim() ?? ''}';
    }
    // lx 歌曲的播放解析与平台（kw/kg/tx/wy/mg）绑定，不同平台可能
    // 出现相同歌曲 id，source 也要参与键。
    final source = raw['source']?.toString() ?? '';
    return '${plugin.id}\u0000$source\u0000$songId\u0000${quality?.trim() ?? ''}';
  }

  /// 控制缓存规模：超出上限时按写入时间淘汰最旧条目。
  void _trimMediaSourceCache(String protectedKey) {
    while (_mediaSourceCache.length > _mediaSourceCacheMaxEntries) {
      String? oldestKey;
      DateTime? oldestAt;
      for (final e in _mediaSourceCache.entries) {
        if (e.key == protectedKey) continue;
        if (oldestAt == null || e.value.cachedAt.isBefore(oldestAt)) {
          oldestAt = e.value.cachedAt;
          oldestKey = e.key;
        }
      }
      if (oldestKey == null) break;
      _mediaSourceCache.remove(oldestKey);
    }
  }

  /// 挂起中的预取探测：起播瞬间缓冲还不够 3s，探测必须等播放器上报
  /// 「ready + 提前量达标」后再跑（见 [flushDeferredQualityProbes]）。
  final Map<String, _DeferredQualityProbe> _deferredQualityProbes = {};

  /// 播放器侧缓冲已达标：补跑一条挂起的预取探测。
  ///
  /// 一次只放行一条：两条探测并行会各自跑满整条档位链，等于把卡顿
  /// 修复又还原回去。当前探测结束时（[preloadQualities] 的
  /// whenComplete）会再次调用本方法接力下一条。
  void flushDeferredQualityProbes() {
    if (_deferredQualityProbes.isEmpty) return;
    if (_activeResolves > 0) return;
    if (!QualityProbeGate.instance.settled) return;
    final entry = _deferredQualityProbes.entries.first;
    _deferredQualityProbes.remove(entry.key);
    preloadQualities(
      entry.value.plugin,
      entry.value.rawData,
      preferredQuality: entry.value.preferredQuality,
    );
  }

  /// 当前歌曲+插件的音质探测是否已完成或已发起过（缓存命中）。
  /// 用于 UI 判断是否跳过「正在读取插件支持的音质…」提示——探测完成落
  /// _qualityDiscoveryDone；探测可能因让位起播/全档失败不落 done，但
  /// future 已进 _qualityDiscoveryCache 且不会重跑，同样视为已知，避免
  /// 同一首歌每次点击都重复提示。
  bool hasDiscoveredQualities(EnabledMusicPlugin plugin, Map<String, dynamic> rawData) {
    final key = _qualityCacheKey(plugin, rawData);
    return _qualityDiscoveryDone.containsKey(key) ||
        _qualityDiscoveryCache.containsKey(key);
  }

  /// 探测当前歌曲和插件实际支持的音质。插件没有统一的音质枚举协议，
  /// 所以先读取歌曲返回的音质元数据，再对没有声明的插件 token 调用一次
  /// getMediaSource；只有返回有效 URL 才会展示给用户。
  Future<List<String>> discoverQualities(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
    bool bandwidthAware = false,
  }) {
    if (_isBilibiliPlugin(plugin) ||
        hasBilibiliOriginalAudio(pluginId: plugin.id, rawData: rawData)) {
      return Future.value(const [bilibiliOriginalAudioQuality]);
    }
    final key = _qualityCacheKey(plugin, rawData);
    var future = _qualityDiscoveryCache[key];
    if (future == null) {
      future = _discoverQualitiesUncached(
        plugin,
        rawData,
        bandwidthAware: bandwidthAware,
      );
      _qualityDiscoveryCache[key] = future;
    }
    while (_qualityDiscoveryCache.length > _qualityDiscoveryCacheLimit) {
      final evicted = _qualityDiscoveryCache.keys.first;
      _qualityDiscoveryCache.remove(evicted);
      _qualityDiscoveryDone.remove(evicted);
    }
    return future.then((outcome) {
      final preferred = preferredQuality?.trim() ?? '';
      // 探测结果可能只包含当前音质能够解析出的子集。始终保留歌曲
      // 元数据中声明的全部音质，避免用户切换音质后重新打开选择器时，
      // 未被本次探测返回的母带/Hi-Res 等选项被覆盖掉。
      final declared = _qualityTokensFromRaw(rawData);
      final merged = <String>{...declared, ...outcome.qualities};
      if (preferred.isNotEmpty) merged.add(preferred);
      // 让位/熔断产生的「半截探测」不常驻缓存：丢弃本次 future，下次
      // 打开选择器重新补齐剩余档位（已确认档位经 _qualityDiscoveryDone
      // 并集保留）。否则切音质/起播期间撞上探测让位，选择器会被永久
      // 钉死在半截列表上——表现为手动降级后更高的音质选项消失。
      if (!outcome.complete) {
        _qualityDiscoveryCache.remove(key);
      }
      if (merged.isEmpty) return const ['320k'];
      // 按档位从低到高排序：插件返回的 token 顺序不可控（受 JSON 键序、
      // 探测时序影响），不排序时选择器会出现“母带在无损前面”等乱序。
      return merged.toList()
        ..sort((a, b) {
          final rank = qualityTierRank(a).compareTo(qualityTierRank(b));
          return rank != 0 ? rank : a.compareTo(b);
        });
    });
  }

  /// 在歌曲进入播放流程后预先触发探测，避免打开选择器时再次请求插件。
  ///
  /// 卡顿修复方案①：探测改成「智能延后」——起播阶段（processingState
  /// 未 ready 或缓冲提前量 < 3s）一律先挂起，等播放器上报缓冲达标后
  /// 由 [flushDeferredQualityProbes] 补跑。原因是逐档 musicUrl 与起播
  /// 解析抢同一条出口带宽，起播时探测会直接把「起播 3 秒」拖成
  /// 「起播十秒 + 播放中反复重缓冲」。
  void preloadQualities(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
  }) {
    // 探测逐档调用 musicUrl（每档一次完整网络解析）且与起播解析共用
    // QuickJS 引擎；正在解析播放源时让位，等下一次起播后再补——
    // 探测结果有缓存，晚一轮不影响音质选择器。
    if (_activeResolves > 0) return;
    final key = _qualityCacheKey(plugin, rawData);
    if (_qualityDiscoveryCache.containsKey(key) ||
        _qualityDiscoveryDone.containsKey(key)) {
      return;
    }
    final gate = QualityProbeGate.instance;
    if (!gate.settled) {
      _deferredQualityProbes[key] = _DeferredQualityProbe(
        plugin,
        rawData,
        preferredQuality,
      );
      while (_deferredQualityProbes.length > _deferredQualityProbeLimit) {
        _deferredQualityProbes.remove(_deferredQualityProbes.keys.first);
      }
      AppLogStore.instance.add(
        '[播放链路] 音质探测挂起（ready=${gate.ready} '
        '提前量=${gate.bufferedAheadMs}ms < '
        '${QualityProbeGate.minBufferedAheadMs}ms）$key',
      );
      return;
    }
    unawaited(
      discoverQualities(
        plugin,
        rawData,
        preferredQuality: preferredQuality,
        bandwidthAware: true,
      ).catchError((_) => const <String>[]).whenComplete(() {
        // 本次探测结束（或被重缓冲挂起）后再放行下一条挂起项：
        // 串行化探测，避免并行探测重新把带宽吃满。
        flushDeferredQualityProbes();
      }),
    );
  }

  String _qualityCacheKey(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) {
    final id =
        (rawData['id'] ??
                rawData['songId'] ??
                rawData['songmid'] ??
                rawData['mid'] ??
                rawData['hash'] ??
                rawData['url'] ??
                '${rawData['title'] ?? rawData['name']}:${rawData['artist'] ?? rawData['singer']}')
            .toString();
    return '${plugin.id}|$id';
  }

  Future<_QualityProbeOutcome> _discoverQualitiesUncached(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    bool bandwidthAware = false,
  }) async {
    final key = _qualityCacheKey(plugin, rawData);
    // 预取探测（bandwidthAware）受播放缓冲闸门约束：逐档之间先等间隔，
    // 并在每档前复查「就绪 + 缓冲充足 + 期间无重缓冲」。用户主动打开
    // 音质菜单的探测（UI 在等结果）不设闸门，直接跑完整条档位链。
    final probeEpoch =
        bandwidthAware ? QualityProbeGate.instance.rebufferSeq : 0;
    // 历史已确认的档位直接带入：让位中断后的补测只需探测缺失档，
    // 展示侧也始终保有「曾经验证过」的完整下限。
    final probedBefore =
        _qualityDiscoveryDone[key]?.toList() ?? const <String>[];
    final declared = _qualityTokensFromRaw(rawData);
    if (plugin.isAnimemusic) {
      // REST 后端逐档实测：music/url 返回有效地址才展示给用户。
      final supported = <String>[...probedBefore];
      var yielded = false;
      for (final quality in plugin.animemusicQualities) {
        if (supported.contains(quality)) continue;
        if (_activeResolves > 0) {
          yielded = true;
          break;
        }
        if (bandwidthAware && !await _awaitProbeWindow(probeEpoch)) {
          yielded = true;
          break;
        }
        try {
          final source = await _resolveAnimemusicMediaSource(
            plugin,
            rawData,
            quality,
          ).timeout(const Duration(seconds: 6));
          if (source.url.isNotEmpty) supported.add(quality);
        } catch (_) {
          // 单一音质探测失败不应阻断整个选择器。
        }
      }
      // 只有完整跑完才落 done（done 同时是解析链裁剪梯子的依据）。
      if (!yielded && supported.isNotEmpty) {
        _qualityDiscoveryDone[key] = List<String>.from(supported);
      }
      if (supported.isNotEmpty) {
        return (qualities: supported, complete: !yielded);
      }
      return (qualities: plugin.animemusicQualities, complete: !yielded);
    }
    final candidates = <String>{
      ...declared,
      if (declared.isEmpty) ..._qualityDiscoveryFallback,
    }.toList();
    if (_runsPluginsInBackground && !plugin.isLx) {
      try {
        final response = await _runPluginOperation(
          plugin,
          'discoverQualities',
          {'rawData': rawData, 'qualities': candidates},
        );
        if (response is List) {
          final discovered = response
              .map((value) => value.toString().trim())
              .where((value) => value.isNotEmpty)
              .toList();
          if (discovered.isNotEmpty) {
            // 插件探测通常只报告本次请求成功的音质，不能用它覆盖
            // 歌曲返回的声明列表；两者取并集才能稳定保留所有选项。
            final merged = <String>{...declared, ...discovered,
              ...probedBefore,
            }.toList();
            _qualityDiscoveryDone[key] = List<String>.from(merged);
            return (qualities: merged, complete: true);
          }
        }
      } catch (_) {
        // 后台探测失败时继续走当前 isolate 的兼容路径。
      }
    }
    final supported = <String>[...probedBefore];
    final probeStopwatch = Stopwatch()..start();
    // 让位/熔断会让探测提前终止：yielded=true 时结果只是半截结论。
    var yielded = false;
    // LX 音源熔断期内逐档 musicUrl 必然全档假阴性（连接级失败与档位
    // 无关），此时探测等于没测——按不完整结论返回，冷却后重新补齐。
    if (plugin.isLx && _lxCircuitOpen(plugin)) yielded = true;
    for (final quality in candidates) {
      if (supported.contains(quality)) continue;
      // 探测让位于起播解析：逐档探测是每档一次完整 musicUrl 网络解析
      //（串行，一首歌最多十几秒），用户在探测进行中点歌/切歌时提前
      // 返回已探到的部分，剩余档位留给下一轮探测补齐。
      if (_activeResolves > 0) {
        yielded = true;
        break;
      }
      // 逐档间隔 + 重缓冲挂起（卡顿修复方案①）：重缓冲一旦发生，
      // 继续逐档探测只会让缓冲更追不上，立即挂起等下一轮。
      if (bandwidthAware && !await _awaitProbeWindow(probeEpoch)) {
        yielded = true;
        break;
      }
      try {
        final ok = plugin.isLx
            ? await _probeLxQuality(plugin, rawData, quality)
            : await _probeMusicFreeQuality(plugin, rawData, quality);
        if (ok) supported.add(quality);
      } catch (_) {
        // 单一音质探测失败不应阻断整个选择器。
      }
    }
    // 只有探测完整跑完（未让位/未熔断）才落盘：被让位的半截结果一旦
    // 覆盖完整结果，解析链据此裁剪的候选梯子与选择器会同时丢掉高档位。
    if (!yielded && supported.isNotEmpty) {
      _qualityDiscoveryDone[key] = List<String>.from(supported);
    }
    if (probeStopwatch.elapsedMilliseconds > 5000) {
      AppLogStore.instance.add(
        '[播放链路] 音质探测 ${plugin.name} '
        '${supported.length}/${candidates.length}档 '
        '${probeStopwatch.elapsedMilliseconds}ms',
      );
    }
    if (supported.isNotEmpty) {
      return (qualities: supported, complete: !yielded);
    }
    // 某些插件只在真正解析时返回地址，保留声明值让用户仍可选择；
    // 没有任何声明时至少保留当前档位，播放逻辑会继续执行兼容回退。
    if (declared.isNotEmpty) {
      return (qualities: declared, complete: !yielded);
    }
    return (qualities: const ['320k'], complete: !yielded);
  }

  /// 逐档探测的时间/状态窗口（卡顿修复方案①）。
  ///
  /// 先等 [_qualityProbeGapMs] 把逐档请求摊平，再复查闸门：期间若发生
  /// 重缓冲（[QualityProbeGate.rebufferSeq] 变化）或缓冲提前量跌破 3s，
  /// 返回 false 让调用方挂起本次探测（剩余档位留给下一轮补测）。
  Future<bool> _awaitProbeWindow(int epoch) async {
    final gate = QualityProbeGate.instance;
    if (gate.rebufferSeq != epoch || !gate.settled) return false;
    await Future<void>.delayed(const Duration(milliseconds: _qualityProbeGapMs));
    return gate.rebufferSeq == epoch && gate.settled;
  }

  Future<bool> _probeMusicFreeQuality(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String quality,
  ) async {
    dynamic response;
    if (_runsPluginsInBackground) {
      response = await _runPluginOperation(plugin, 'probeMediaSource', {
        'rawData': rawData,
        'quality': quality,
      }).timeout(const Duration(seconds: 5));
    } else {
      response = await _callOnCurrentIsolate(plugin, 'getMediaSource', [
        rawData,
        quality,
      ]).timeout(const Duration(seconds: 5));
    }
    return _toMediaSource(response) != null;
  }

  Future<bool> _probeLxQuality(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String quality,
  ) async {
    final value = rawData['lx'];
    if (value is! Map) return false;
    final songInfo = Map<String, dynamic>.from(value);
    // 【IKUN 新址】IKUN 洛雪音源改用官方客户端专用接口探测：老入口
    // POST /music/url 对任何请求返回 410「外部接口已停用」，逐档探测
    // 脚本只会白等 8×5s 超时；新接口的六档返回即权威结论。必须排在下面
    // 的熔断检查之前——熔断记的是脚本通道（410）的账，与直连无关。
    final ikunChannel = IkunLxChannel.detect(
      sourceUrl: plugin.sourceUrl,
      lxSource: songInfo['source']?.toString() ?? '',
      songInfo: songInfo,
      userVariables: plugin.userVariables,
    );
    if (ikunChannel != null) return ikunChannel.probe(quality);
    // 熔断中的插件跳过探测：服务器不可达时每档 5s 超时×8 档是纯后台负载。
    if (_lxCircuitOpen(plugin)) return false;
    // tx 歌曲配置了 Source API 卡密时直接探测 Source API：洛雪脚本对 tx
    // 全档失效时逐档脚本探测是 8×5s 纯浪费，且 Source API 档位权威。
    if (songInfo['source']?.toString().trim() == 'tx') {
      final prefs = await SharedPreferences.getInstance();
      final apiKey = prefs.getString('qqSourceApiKey')?.trim() ?? '';
      if (apiKey.isNotEmpty) {
        return QqSourceApi.probe(
          songId: (songInfo['songmid'] ?? songInfo['songId'] ??
                  songInfo['id'])
              ?.toString() ??
              '',
          quality: quality,
          apiKey: apiKey,
          apiUrl: prefs.getString('qqSourceApiUrl'),
        );
      }
    }
    try {
      final response = await _callLxOnCurrentIsolate(plugin, {
        'action': 'musicUrl',
        'source': songInfo['source']?.toString() ?? '',
        'info': {'type': quality, 'musicInfo': songInfo},
      }).timeout(const Duration(seconds: 5));
      // 对象契约（{ url, ekey, ... }）同样算「该档有货」，只认里面的直链。
      final url = _toMediaSource(response)?.url ?? '';
      if (_isHttpUrl(url)) return true;
    } catch (_) {}
    return false;
  }

  /// 获取 Bilibili 视频流。优先调用电脑版 MusicFree 插件提供的
  /// `getMvSource` 扩展；旧版 B 站插件没有该方法时，按电脑版的备用流程
  /// 通过 BV/AV 号查询 CID，再请求 playurl 接口。
  Future<PluginVideoSource> resolveVideoSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? videoQuality,
    String? path,
  }) async {
    if (plugin.isLx) throw Exception('LX 插件不支持视频播放');
    Object? pluginError;
    if (plugin.mayHaveMethod('getMvSource')) {
      try {
        final response = _runsPluginsInBackground
            ? await _runPluginOperation(plugin, 'resolveVideoSource', {
                'rawData': rawData,
                'videoQuality': videoQuality ?? '720P',
              })
            : await _callOnCurrentIsolate(plugin, 'getMvSource', [
                _videoPluginItem(plugin, rawData),
                videoQuality ?? '720P',
              ]);
        final source = _toVideoSource(response);
        if (source != null) return source;
      } catch (error) {
        pluginError = error;
      }
    }

    final fallback = await _resolveBilibiliVideoSource(
      rawData,
      path: path,
      videoQuality: videoQuality,
    );
    if (fallback != null) return fallback;
    final suffix = pluginError == null
        ? ''
        : '：${_friendlyError(pluginError.toString())}';
    throw Exception('未能解析当前 Bilibili 视频$suffix');
  }

  Future<PluginVideoSource?> _resolveVideoSourceOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? videoQuality,
  }) async {
    final response = await _callOnCurrentIsolate(plugin, 'getMvSource', [
      _videoPluginItem(plugin, rawData),
      videoQuality ?? '720P',
    ]);
    return _toVideoSource(response);
  }

  /// 获取非 B 站插件歌曲的 MV 播放源。参考 BakaMusic 的
  /// getMvSource 实现：直接调用 MusicFree 插件的 `getMvSource` 扩展，
  /// 不附加 B 站 Referer 请求头。animemusic/1 插件是 CommonJS Node
  /// 模块，QuickJS 无法执行，宿主按插件契约直连后端 REST。
  Future<PluginVideoSource> resolveMvSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? videoQuality,
  }) async {
    if (plugin.isLx) throw Exception('LX 插件不支持 MV 播放');
    if (plugin.animemusicApi.trim().isNotEmpty) {
      return _resolveAnimemusicMvSource(
        plugin,
        rawData,
        videoQuality: videoQuality,
      );
    }
    final response = _runsPluginsInBackground
        ? await _runPluginOperation(plugin, 'resolveMvSource', {
            'rawData': rawData,
            'videoQuality': videoQuality ?? '1080P',
          })
        : await _callOnCurrentIsolate(plugin, 'getMvSource', [
            _videoPluginItem(plugin, rawData),
            videoQuality ?? '1080P',
          ]);
    final source = _toMvSource(response);
    if (source == null) throw Exception('插件没有返回可播放的 MV 地址');
    return source;
  }

  Future<PluginVideoSource?> _resolveMvSourceOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? videoQuality,
  }) async {
    final response = await _callOnCurrentIsolate(plugin, 'getMvSource', [
      _videoPluginItem(plugin, rawData),
      videoQuality ?? '1080P',
    ]);
    return _toMvSource(response);
  }

  static Map<String, dynamic> _videoPluginItem(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) {
    return <String, dynamic>{
      ...rawData,
      'id': rawData['id'] ?? rawData['bvid'] ?? rawData['aid'] ?? '',
      'title': rawData['title'] ?? rawData['name'] ?? '',
      'artist': rawData['artist'] ?? rawData['author'] ?? '',
      'album': rawData['album'] ?? '',
      'duration': rawData['duration'] ?? rawData['durationMs'] ?? 0,
      'platform': plugin.name,
      'pluginId': plugin.id,
      'rawData': rawData,
    };
  }

  /// IKUN 洛雪音源的专属取流：直连官方 `POST /app/getUrl` 逐档取直链。
  ///
  /// 刻意不经过脚本通道：IKUN 的 `/music/url` 已停用（对任何请求返回 410
  /// 「外部接口已停用」），跑一遍只会白等超时，还会把整曲判死账本、连接
  /// 熔断、上游冷却写成脏数据，反过来拦掉后续直连。返回的 QQ QMC 加密流
  /// 带 ekey，由回环代理边拉边解密（与 Source API 同一条通路）。
  Future<PluginMediaSource> _resolveIkunMediaSource(
    EnabledMusicPlugin plugin,
    IkunLxChannel channel,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
  }) async {
    // 档位顺序：用户首选 → 项目通用档位（高→低）→ 订阅源声明档位 →
    // IKUN 原生六档。订阅源声明的档位顺序是 128k/320k/... （低→高），
    // 放在通用档位前面会在未指定首选时直接掉到 128k 起播，所以顺序上
    // 让通用档位优先。全部按 IKUN 原生档位去重，避免 320k/high、
    // lossless/flac 这类别名对同一档重复请求。
    final preferred = preferredQuality?.trim() ?? '';
    final ordered = <String>[
      if (preferred.isNotEmpty) preferred,
      ...pluginQualityCandidates(null),
      ..._qualityTokensFromRaw(rawData),
      ...IkunApi.supportedQualities,
    ];
    final tried = <String>{};
    Object? lastError;
    for (final quality in ordered) {
      if (channel.exhausted) break;
      final mapped = IkunApi.mapQuality(quality);
      if (mapped == null || !tried.add(mapped)) continue;
      final stopwatch = Stopwatch()..start();
      try {
        final direct = await channel.fetch(quality);
        if (direct == null) continue;
        // 服务端把 QMC 密文档（.mflac/.mgg）当普通直链下发、而 ekey 为空时，
        // 这个地址是解不开的（isEncrypted 只看 ekey 是否非空，识别不出来）。
        // 直接跳过该档，换下一档明文，避免把密文丢给播放器（起播即报错）。
        if (!direct.isEncrypted && _isQmcCipherUrl(direct.url)) {
          AppLogStore.instance.add(
            '[播放链路] IKUN直链为 QMC 密文流但未携带 ekey ${plugin.name} '
            '音质$quality（服务端声明 ${direct.quality}），跳过该档',
            level: AppLogLevel.info,
          );
          continue;
        }
        // 服务端对无货档位也会返回 code=200 的直链（实测 QQ flac24bit
        // 给的是 404 死链），明文流先探一次再交给播放器，加密流跳过。
        if (!await channel.probePlayable(direct)) {
          AppLogStore.instance.add(
            '[播放链路] IKUN直链不可播 ${plugin.name} 音质$quality（服务端声明 '
            '${direct.quality}），降档重试',
            level: AppLogLevel.info,
          );
          continue;
        }
        _lxConnectivityFailures.remove(plugin.id);
        _lxResolveFailureStreak = 0;
        _lxCircuitCooldownUntil.remove(plugin.id);
        _lxAuthCooldownUntil.remove(plugin.id);
        AppLogStore.instance.add(
          '[播放链路] IKUN解析成功 ${plugin.name} 音质${direct.quality} '
          '${direct.isEncrypted ? 'QMC加密' : '明文'} '
          '${stopwatch.elapsedMilliseconds}ms',
        );
        // 直链原样返回，不做 http→https 升级：IKUN 下发的 CDN 段
        //（如 car-er.kuwo.cn）只保证 http 可播，升级会破坏可播性。
        // 也不做假音质嗅探：服务端已声明 quality，且 QMC 加密流按明文
        // Range 探测必然被误判成「诈音质」。
        return PluginMediaSource(
          url: direct.url,
          ekey: direct.isEncrypted ? direct.ekey : null,
        );
      } on IkunApiException catch (error) {
        lastError = error;
        AppLogStore.instance.add(
          '[播放链路] IKUN解析失败 ${plugin.name} 音质$quality '
          '${stopwatch.elapsedMilliseconds}ms ${error.message}',
          level: AppLogLevel.info,
        );
        // 卡密验证失败、入口停用：换档/换歌都不会恢复，立即停止。
        if (error.isCardRejected || error.isEndpointRetired) break;
      }
    }
    throw lastError ??
        Exception('音源「${plugin.name}」未取到可用播放地址（IKUN 接口无返回）');
  }

  Future<PluginMediaSource> _resolveLxMediaSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
  }) async {
    final value = rawData['lx'];
    if (value is! Map) throw Exception('LX 歌曲缺少音源元数据');
    final songInfo = Map<String, dynamic>.from(value);
    // 【IKUN 新址】洛雪-IKUN 订阅源的播放地址接口已从 POST /music/url 迁到
    // 客户端专用 POST /app/getUrl，老入口对任何请求一律返回 410「外部接口
    // 已停用」，而订阅脚本是整段字节码 + 自解压 VM，宿主无法改其内部请求。
    // 因此该源的取流整体改由宿主直连新接口：必须在下面的熔断/上游冷却/
    // 整曲判死之前分流——那三道拦截记的都是脚本通道（410）的账，一旦
    // 先拦下，直连永远走不到。非 IKUN 源 ikunChannel 为 null，行为不变。
    final ikunChannel = IkunLxChannel.detect(
      sourceUrl: plugin.sourceUrl,
      lxSource: songInfo['source']?.toString() ?? '',
      songInfo: songInfo,
      userVariables: plugin.userVariables,
    );
    if (ikunChannel != null) {
      return _resolveIkunMediaSource(
        plugin,
        ikunChannel,
        rawData,
        preferredQuality: preferredQuality,
      );
    }
    if (_lxCircuitOpen(plugin)) {
      throw Exception(
        '音源「${plugin.name}」近期解析失败（连接/鉴权类），已临时跳过（稍后自动重试）',
      );
    }
    // 【P1-1】上游服务态冷却：该 (插件|平台) 的取流通道刚返回过
    //「取流服务准备中」/5xx/限速，逐档重跑只会白等整条音质梯子。
    final lxSourceId = songInfo['source']?.toString().trim() ?? '';
    final upstreamServiceKey = _upstreamServiceKey(plugin, lxSourceId);
    if (_upstreamServiceBlocked(upstreamServiceKey)) {
      throw Exception(
        '音源「${plugin.name}」上游取流服务暂不可用（临时故障），'
        '已跳过该源，稍后自动重试',
      );
    }
    // 【P0-1】整曲判死：此插件解析这首歌短时间内已连续失败，而播放器失败
    // 策略链（重试/降档/换源/下一首）会把本方法反复调用，每次都完整跑
    // 8 档 × 2 路。窗口内已达重复上限就直接抛错，让上层立刻换源。
    final songFailureKey = _songFailureKey(plugin, rawData);
    if (_sourceFailureBlocked(songFailureKey)) {
      throw Exception(
        '音源「${plugin.name}」解析该歌曲已连续失败，暂不再重试'
        '（窗口 ${_sourceFailureWindow.inSeconds}s 后恢复）',
      );
    }
    Object? lastError;
    // 【P0-2】本次解析的总预算（12 次上游调用 / 20s）：超出即放弃本次
    // 解析，交由播放器失败策略换源，避免单曲把整条档位梯子跑穿。
    final resolveStopwatch = Stopwatch()..start();
    var upstreamCalls = 0;
    var qualities = pluginQualityCandidates(preferredQuality);
    // 已完成的音质探测（discoverQualities）记录了该插件+歌曲真实可解析
    // 的档位；盲试 8 档时每个不支持的高档位都要在插件内部走一遍多接口
    // 重试超时（每档数秒，未缓存歌起播 10s+ 的主要来源）。有完整探测结果时
    // 按「首选档 + 探测确认的档位（高→低）」尝试，不盲试未确认档位。
    final discovered = _qualityDiscoveryDone[_qualityCacheKey(plugin, rawData)];
    if (discovered != null && discovered.isNotEmpty) {
      final preferred = preferredQuality?.trim() ?? '';
      final rest = discovered
          .where((q) => q != preferred)
          .toList()
        ..sort((a, b) => qualityTierRank(b).compareTo(qualityTierRank(a)));
      // 用户显式选择的首选档永远排第一，即使探测未确认（探测可能被让位
      // 截断，忽略它等于手动选的高档被静默丢弃）；其后保留全部已确认档位
      // 从高到低——假音质嗅探可能连续否掉多档，只留首选+最高档时没有
      // 更低档可降。这些都是探测验证过有直链的档位，失败是嗅探快速拒绝，
      // 不会像盲试未支持档那样逐档超时。
      qualities = <String>[
        if (preferred.isNotEmpty) preferred,
        ...rest,
      ];
    }
    // 先完整尝试插件自己的接口。自定义 LX 音源通常只支持部分音质，
    // 不能因为第一档音质失败就立刻等待公共接口超时。
    // 连续同因失败快速放弃：插件返回与音质无关的错误（如 unknow error、
    // 无权限）时，换档重试只是把同一错误再撞 N 次（实测 8 档 × 两路
    // 解析白等 20s+），连续 3 档同一错误立即换下一个源。
    // QQ（tx）歌曲优先走 Source API（与 MusicFree L1/L2 插件同通道）：
    // L1/L2 音源更新后洛雪脚本对 tx 全档解析失效，而 Source API 直出
    // 明文 vkey 直链且档位权威（要什么档给什么档，无需假音质嗅探）。
    // 配置了卡密时逐档先试 Source API，失败（该档无货/网络异常）再回退
    // 洛雪脚本；连续 2 档失败视为服务不可达，本轮跳过避免逐档超时拖垮梯子。
    final qqSourceApiUsable = songInfo['source']?.toString().trim() == 'tx';
    String qqApiKey = '';
    String? qqApiUrl;
    if (qqSourceApiUsable) {
      final prefs = await SharedPreferences.getInstance();
      qqApiKey = prefs.getString('qqSourceApiKey')?.trim() ?? '';
      qqApiUrl = prefs.getString('qqSourceApiUrl')?.trim();
    }
    var qqApiConsecutiveFailures = 0;
    var sameErrorStreak = 0;
    String? lastErrorMessage;
    // 歌曲时长（ms，lx musicInfo.interval）用于 320k 假音质码率估算。
    final intervalMs = int.tryParse(
        songInfo['interval']?.toString().split('.').first ?? '');
    for (final quality in qualities) {
      // 【P0-1】确定性失败短路：该档位在本轮解析里已反复失败，或命中
      // 脚本级不可恢复错误时直接跳过，不再白占一次上游调用。
      final failureKey = _sourceFailureKey(plugin, rawData, quality);
      if (_sourceFailureBlocked(failureKey)) {
        lastError ??= Exception(
            '音源「${plugin.name}」音质$quality 已判定不可用（跳过重复重试）');
        continue;
      }
      // 【P0-2】预算耗尽：本次解析不再继续跑档位，交上层换源。
      if (_lxResolveBudgetExceeded(resolveStopwatch, upstreamCalls)) {
        lastError ??= Exception(
            '音源「${plugin.name}」解析超出单曲预算'
            '（${resolveStopwatch.elapsedMilliseconds}ms/$upstreamCalls 次），已中止本次解析');
        break;
      }
      upstreamCalls += 1;
      if (qqApiKey.isNotEmpty && qqApiConsecutiveFailures < 2) {
        try {
          final sourceApiResult = await QqSourceApi.resolve(
            songId: (songInfo['songmid'] ?? songInfo['songId'] ??
                    songInfo['id'])
                ?.toString() ??
                '',
            quality: quality,
            apiKey: qqApiKey,
            apiUrl: qqApiUrl,
          );
          _lxConnectivityFailures.remove(plugin.id);
          // 【P1-2】解析成功即清零连续失败计数：只有真正连续失败的序列
          // 才值得重建运行时，跨歌曲累计会误伤正常播放。
          _lxResolveFailureStreak = 0;
          // 解析成功即视为网络恢复：立即解除熔断，避免换网络/服务恢复
          // 后仍被旧熔断冷却拦截（华为 Mate30Pro 换 WiFi 后插件不可用）。
          _lxCircuitCooldownUntil.remove(plugin.id);
          _lxAuthCooldownUntil.remove(plugin.id);
          AppLogStore.instance.add(
            '[播放链路] Source API解析成功 音质$quality '
            '${sourceApiResult.filename}',
          );
          return PluginMediaSource(
            url: _normalizeMediaUrl(sourceApiResult.url),
          );
        } catch (error) {
          qqApiConsecutiveFailures++;
          AppLogStore.instance.add(
            '[播放链路] Source API解析失败 音质$quality '
            '${_friendlyError(error.toString())}',
            level: AppLogLevel.info,
          );
        }
      }
      final attemptStopwatch = Stopwatch()..start();
      try {
        final lxMusicUrlRequest = <String, dynamic>{
          'action': 'musicUrl',
          'source': songInfo['source']?.toString() ?? '',
          'info': {'type': quality, 'musicInfo': songInfo},
        };
        final response =
            await _callLxOnCurrentIsolate(plugin, lxMusicUrlRequest);
        // 洛雪脚本的 musicUrl 有两种返回契约：裸字符串（多数订阅源）与对象
        // （对齐桌面端 getMusicUrl：{ url, ekey, qmc2_ekey, headers }）。
        // 对象契约专用于 QMCv2/CENC 加密流，密钥必须随直链一起交给播放层，
        // 否则 .mgg/.mflac 只有地址没有 ekey，播放必然失败（墨澜 v2.4 的
        // QQ 源整源不可用即此原因）。runtime 侧已把对象整形为 JSON 字符串，
        // 这里按 Map 解析回直链 + 请求头 + 密钥。
        var resolved = _toMediaSource(response);
        if (_isCipherStreamWithoutKey(resolved)) {
          // 宿主实测：密文头无 fLaC/OggS 魔数，缺 ekey 时播放器必然起播失败
          // 或秒报错。屏蔽「只产密文不产密钥」的后端重试一次，让插件自己
          // 回退到明文后端（墨澜 v2.4 会退到落月 v3 返回明文 mp3/flac）；
          // 仍拿不到可播直链就按该档失败处理，走降档/换源而不是把密文丢给
          // 播放器。
          AppLogStore.instance.add(
            '[播放链路] ${plugin.name} 音质$quality 返回无密钥 QMC 密文流，'
            '屏蔽密文端点后重试（${_cipherOnlyEndpointBlockList.join('/')}）',
            level: AppLogLevel.info,
          );
          try {
            final retryResponse = await _callLxOnCurrentIsolate(
              plugin,
              lxMusicUrlRequest,
              blockUrls: _cipherOnlyEndpointBlockList,
            );
            final retryResolved = _toMediaSource(retryResponse);
            if (retryResolved != null &&
                !_isCipherStreamWithoutKey(retryResolved)) {
              resolved = retryResolved;
              AppLogStore.instance.add(
                '[播放链路] ${plugin.name} 音质$quality 屏蔽密文端点后取得'
                '可播直链 ${_hasUrlPath(retryResolved.url) ? "（含路径）" : ""}',
                level: AppLogLevel.info,
              );
            }
          } catch (retryError) {
            AppLogStore.instance.add(
              '[播放链路] ${plugin.name} 音质$quality 屏蔽密文端点重试失败 '
              '${_friendlyError(retryError.toString())}',
              level: AppLogLevel.info,
            );
          }
          if (_isCipherStreamWithoutKey(resolved)) {
            throw Exception(
                'LX返回QMC加密流但未携带ekey（音质$quality 无法解密播放）');
          }
        }
        final pluginUrl = resolved?.url ?? '';
        final looksHttp = _isHttpUrl(pluginUrl);
        if (looksHttp && !_hasUrlPath(pluginUrl)) {
          // 假直链（仅域名无路径）= 该档音质无货：抛错走统一降级重试。
          throw Exception(
              'LX返回假直链（仅域名无路径，上游无该档音质）音质$quality');
        }
        if (looksHttp) {
          // 加密流（QMCv2 的 .mgg/.mflac、CENC 的 m4a）跳过假音质嗅探：
          // 密文按明文 Range 探测必然判假，会把手上有 ekey/cek 的可播档
          // 误杀成「假音质」。
          final encrypted = (resolved?.ekey?.isNotEmpty ?? false) ||
              (resolved?.cek?.isNotEmpty ?? false);
          // 死链拦截：聚合源后端直链池不稳定（落月 v3 间歇返回无响应裸
          // IP），死链此前会通过嗅探直到 setUrl 15s 超时。这里先探测，
          // 不可达则重载插件实例（清脚本 20 分钟 URL 缓存——实测它会
          // 吞掉 blockUrls 屏蔽重试）并屏蔽产出死链的后端重新取流；
          // 仍拿不到可达直链就报明确错误，交给降档/换源链。
          if (!encrypted &&
              (_isDeadLinkHost(pluginUrl) ||
                  !await _probeUrlReachable(pluginUrl))) {
            _markDeadLinkHost(pluginUrl);
            AppLogStore.instance.add(
              '[播放链路] ${plugin.name} 音质$quality 直链不可达'
              '（${Uri.tryParse(pluginUrl)?.host ?? ''}），'
              '重载插件并屏蔽死链后端重试',
              level: AppLogLevel.info,
            );
            try {
              await _reloadLxPluginInstance(plugin);
              final deadLinkRetry = await _callLxOnCurrentIsolate(
                plugin,
                lxMusicUrlRequest,
                blockUrls: _deadLinkBackendBlockList,
              );
              final retrySource = _toMediaSource(deadLinkRetry);
              final retryUrl = retrySource?.url ?? '';
              if (_isHttpUrl(retryUrl) &&
                  !_isCipherStreamWithoutKey(retrySource) &&
                  await _probeUrlReachable(retryUrl)) {
                resolved = retrySource;
                AppLogStore.instance.add(
                  '[播放链路] ${plugin.name} 音质$quality 死链重试成功，'
                  '改用可达直链',
                  level: AppLogLevel.info,
                );
              } else {
                _markDeadLinkHost(retryUrl);
                throw Exception(
                  'LX直链服务器无法连接（上游后端失效），'
                  '音质$quality 暂不可播',
                );
              }
            } catch (reloadError) {
              // 重载/重试本身失败：原死链错误优先抛出（保留死链语义），
              // 否则抛重试错误，都交给上层降档/换源。
              if (reloadError is Exception &&
                  reloadError.toString().contains('直链服务器无法连接')) {
                rethrow;
              }
              throw Exception(
                'LX直链不可达且重试失败：'
                '${_friendlyError(reloadError.toString())}',
              );
            }
          }
          // 假音质嗅探：URL 可播但实际下发低音质文件（要 flac 给 mp3、
          // 要 320k 给 128k）同样视为该档失败，走降级重试。
          if (!encrypted &&
              !await _verifyLxQualityReal(
                pluginUrl,
                quality,
                intervalMs,
                source: songInfo['source']?.toString(),
              )) {
            throw Exception('LX返回假音质（$quality 实际下发内容不符）');
          }
          _lxConnectivityFailures.remove(plugin.id);
          // 【P1-2】解析成功即清零连续失败计数：只有真正连续失败的序列
          // 才值得重建运行时，跨歌曲累计会误伤正常播放。
          _lxResolveFailureStreak = 0;
          // 解析成功即视为网络恢复：立即解除熔断，避免换网络/服务恢复
          // 后仍被旧熔断冷却拦截（华为 Mate30Pro 换 WiFi 后插件不可用）。
          _lxCircuitCooldownUntil.remove(plugin.id);
          _lxAuthCooldownUntil.remove(plugin.id);
          if (attemptStopwatch.elapsedMilliseconds > 3000) {
            AppLogStore.instance.add(
              '[播放链路] LX解析成功 ${plugin.name} 音质$quality '
              '${attemptStopwatch.elapsedMilliseconds}ms（>3s）',
            );
          }
          return PluginMediaSource(
            url: _normalizeMediaUrl(pluginUrl),
            headers: resolved?.headers ?? const {},
            ekey: resolved?.ekey,
            cek: resolved?.cek,
          );
        }
        sameErrorStreak = 0;
        lastErrorMessage = null;
        AppLogStore.instance.add(
          '[播放链路] LX解析未返回URL ${plugin.name} 音质$quality '
          '${attemptStopwatch.elapsedMilliseconds}ms',
          level: AppLogLevel.info,
        );
      } catch (error) {
        lastError = error;
        final friendly = _friendlyError(error.toString());
        // 与上一次错误相同才累计：错误不同（如逐档报「不支持该音质」）
        // 说明换档有意义，继续试；完全相同则视为源级故障。
        if (lastErrorMessage != null && lastErrorMessage == friendly) {
          sameErrorStreak++;
        } else {
          sameErrorStreak = 1;
          lastErrorMessage = friendly;
        }
        // 【P1-2】上游服务态错误：换音质不会恢复服务端，立即跳出档位
        // 梯子并挂源级短冷却，避免同一源上每首歌都重撞一遍。
        if (_isUpstreamServiceError(error.toString())) {
          _noteUpstreamServiceFailure(upstreamServiceKey, error);
          break;
        }
        // 【P0-1】记账：档位级失败（含脚本级永久失败）写入账本，
        // 后续重试不再重复撞同一格。
        _noteSourceFailure(failureKey, error);
        AppLogStore.instance.add(
          '[播放链路] LX解析失败 ${plugin.name} 音质$quality '
          '${attemptStopwatch.elapsedMilliseconds}ms '
          '$friendly',
          // 中间过程失败（该档音质无链接/接口无权限）不是错误：fallback
          // 会自动换档或换源，最终正常出声时这只是诊断轨迹。只有整条链
          // 走完仍失败（播放真的报错）才由上层以 ERROR 记录。
          level: AppLogLevel.info,
        );
        if (sameErrorStreak >= 3) {
          AppLogStore.instance.add(
            '[播放链路] 音源「${plugin.name}」连续 3 档报同一错误，'
            '提前换下一个源',
            level: AppLogLevel.warning,
          );
          break;
        }
      }
    }
    // Older LX plugins may only expose the public resolver; keep it as a
    // compatibility fallback after the custom handler has been exhausted.
    // 连接级错误连续 2 档即放弃公共解析：公共 API 与插件服务器一样不可达
    // 时，逐档等待超时只会把解析时间拉长数倍（每档最多 15s 超时）。
    var publicConnErrors = 0;
    for (final quality in qualities) {
      // 【P0-1】公共解析通路按 route=public 独立记账，与插件脚本通路互不
      // 短路（两路是独立兜底关系）；【P0-2】预算共用，避免两路叠加把单曲
      // 解析耗时翻倍。
      final publicFailureKey =
          _sourceFailureKey(plugin, rawData, quality, route: 'public');
      if (_sourceFailureBlocked(publicFailureKey)) continue;
      if (_lxResolveBudgetExceeded(resolveStopwatch, upstreamCalls)) {
        lastError ??= Exception(
            '音源「${plugin.name}」公共解析超出单曲预算，已中止本次解析');
        break;
      }
      upstreamCalls += 1;
      final attemptStopwatch = Stopwatch()..start();
      try {
        final response = await lxResolveUrl(
          songInfoJson: jsonEncode(songInfo),
          quality: quality,
        ).timeout(const Duration(seconds: 8));
        final decoded = jsonDecode(response);
        // 公共解析同样可能有对象契约（{ url, ekey, ... }）：QQ 的 QMCv2
        // 加密流只有直链没有 ekey 是播不出来的，密钥必须一起往下传。
        final publicSource =
            decoded is Map ? _toMediaSource(Map<String, dynamic>.from(decoded)) : null;
        final url = publicSource?.url ?? '';
        if (url.isNotEmpty && !_hasUrlPath(url)) {
          // 公共解析同样会出现 host-only 假直链：按该档失败降级重试。
          AppLogStore.instance.add(
            '[播放链路] LX公共解析返回假直链（仅域名无路径）'
            '${plugin.name} 音质$quality',
            level: AppLogLevel.info,
          );
          lastError ??= Exception('LX公共解析返回假直链（仅域名无路径）');
          continue;
        }
        if (url.isNotEmpty && _isCipherStreamWithoutKey(publicSource)) {
          // 密文直链但无 ekey/cek：与插件脚本通路同理，不能把密文交给
          // 播放器，按该档失败降级重试（公共解析侧无屏蔽重试通道）。
          AppLogStore.instance.add(
            '[播放链路] LX公共解析返回无密钥QMC密文流'
            '${plugin.name} 音质$quality',
            level: AppLogLevel.info,
          );
          lastError ??= Exception('LX公共解析返回无密钥QMC加密流（$quality）');
          continue;
        }
        if (url.isNotEmpty) {
          // 公共解析同样做假音质嗅探（要 flac 给 mp3 / 要 320k 给 128k）；
          // 带 ekey 的加密流跳过嗅探，密文按明文探测必然误判。
          final encrypted = (publicSource?.ekey?.isNotEmpty ?? false) ||
              (publicSource?.cek?.isNotEmpty ?? false);
          if (!encrypted &&
              !await _verifyLxQualityReal(
                url,
                quality,
                intervalMs,
                source: songInfo['source']?.toString(),
              )) {
            AppLogStore.instance.add(
              '[播放链路] LX公共解析返回假音质（$quality 实际下发内容不符）'
              '${plugin.name}',
              level: AppLogLevel.info,
            );
            lastError ??= Exception('LX公共解析返回假音质（$quality）');
            continue;
          }
          _lxConnectivityFailures.remove(plugin.id);
          // 【P1-2】解析成功即清零连续失败计数：只有真正连续失败的序列
          // 才值得重建运行时，跨歌曲累计会误伤正常播放。
          _lxResolveFailureStreak = 0;
          // 解析成功即视为网络恢复：立即解除熔断，避免换网络/服务恢复
          // 后仍被旧熔断冷却拦截（华为 Mate30Pro 换 WiFi 后插件不可用）。
          _lxCircuitCooldownUntil.remove(plugin.id);
          _lxAuthCooldownUntil.remove(plugin.id);
          if (attemptStopwatch.elapsedMilliseconds > 3000) {
            AppLogStore.instance.add(
              '[播放链路] LX公共解析成功 ${plugin.name} 音质$quality '
              '${attemptStopwatch.elapsedMilliseconds}ms（>3s）',
            );
          }
          return PluginMediaSource(
            url: _normalizeMediaUrl(url),
            headers: publicSource?.headers ?? const {},
            ekey: publicSource?.ekey,
            cek: publicSource?.cek,
          );
        }
      } catch (error) {
        lastError = error;
        final friendly = _friendlyError(error.toString());
        final isConnError = _isLxConnectivityError(error.toString());
        if (isConnError) publicConnErrors++;
        // 【P1-2】公共通路同样按上游服务态错误提前放弃（公共解析与插件
        // 脚本共用同一条上游网关，换路一样不通）。
        if (_isUpstreamServiceError(error.toString())) {
          _noteUpstreamServiceFailure(upstreamServiceKey, error);
          break;
        }
        // 【P0-1】公共通路同样记账，重试时不再重复撞同一格。
        _noteSourceFailure(publicFailureKey, error);
        AppLogStore.instance.add(
          '[播放链路] LX公共解析失败 ${plugin.name} 音质$quality '
          '${attemptStopwatch.elapsedMilliseconds}ms $friendly',
          level: AppLogLevel.info,
        );
        if (publicConnErrors >= 2) break;
      }
    }
    // 连接级失败计入熔断：音源服务器不可达与歌曲无关，每次解析都白撞
    // 整条音质链（实测 12s+）；达到阈值后冷却期内直接跳过该插件。
    if (lastError != null && _isLxConnectivityError(lastError.toString())) {
      final failures = (_lxConnectivityFailures[plugin.id] ?? 0) + 1;
      _lxConnectivityFailures[plugin.id] = failures;
      if (failures >= _lxCircuitThreshold) {
        _lxCircuitCooldownUntil[plugin.id] =
            DateTime.now().add(_lxCircuitCooldown);
        _lxConnectivityFailures[plugin.id] = 0;
        AppLogStore.instance.add(
          '[播放链路] 音源「${plugin.name}」连续连接失败，'
          '已临时熔断 ${_lxCircuitCooldown.inSeconds} 秒',
          level: AppLogLevel.warning,
        );
      }
    }
    // 鉴权类失败（key/卡密/授权过期）同样与歌曲无关：整条音质链都会失败，
    // 直接熔断 10 分钟，避免每首歌都从死源开始爬梯子（X100s 起播 5s 的
    // 主要构成）。更新 key/订阅重载插件后自动清账恢复。
    if (lastError != null && _isLxAuthError(lastError.toString())) {
      _lxAuthCooldownUntil[plugin.id] = DateTime.now().add(_lxAuthCooldown);
      AppLogStore.instance.add(
        '[播放链路] 音源「${plugin.name}」鉴权类失败（卡密/授权过期），'
        '已跳过 ${_lxAuthCooldown.inMinutes} 分钟，更新配置重载后立即恢复',
        level: AppLogLevel.warning,
      );
    }
    // 【P0-1】整曲记账：两路都失败才算这首歌在该插件解析失败，用于
    // 上层失败策略链反复调用本方法时快速判死。
    // 上游服务态失败已挂源级短冷却，不写整曲判死账（否则会弹
    //「解析该歌曲已连续失败」并让窗口期内本曲重试全被拦）。
    if (lastError == null || !_isUpstreamServiceError(lastError.toString())) {
      _noteSourceFailure(songFailureKey, lastError ?? 'LX 没有返回可播放地址');
    }
    // 【P1-2】连续整体失败计数：达到阈值说明 JS 脚本内部状态或 QuickJS
    // 堆已劣化（异常对象、脚本内部缓存只增不减），重建运行时一次性回收。
    _lxResolveFailureStreak += 1;
    if (_lxResolveFailureStreak >= _lxRuntimeRecycleStreak) {
      _lxResolveFailureStreak = 0;
      AppLogStore.instance.add(
        '[播放链路] 音源连续解析失败 $_lxRuntimeRecycleStreak 次，'
        '重建插件运行时回收内存',
        level: AppLogLevel.warning,
      );
      _recycleRuntimeForMemory();
    }
    throw Exception(lastError ?? 'LX 没有返回可播放地址');
  }

  Future<PluginMediaSource> _resolveMediaSourceOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? preferredQuality,
  }) async {
    final direct = _extractDirectUrl(rawData);
    Object? lastError;
    final qualities = preferredQuality == bilibiliOriginalAudioQuality
        ? const [bilibiliOriginalAudioQuality]
        : pluginQualityCandidates(preferredQuality);
    for (final quality in qualities) {
      try {
        final response = await _callOnCurrentIsolate(plugin, 'getMediaSource', [
          rawData,
          quality,
        ]);
        final media = _toMediaSource(response);
        if (media != null) return media;
      } catch (error) {
        lastError = error;
        if (error.toString().contains('未提供 getMediaSource')) break;
      }
    }
    if (direct != null) return direct;
    throw Exception(lastError?.toString() ?? '插件没有返回可播放地址');
  }

  Future<String> getLyrics(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    if (plugin.isLx) {
      final lxLyrics = await _getLxLyrics(rawData);
      if (lxLyrics.isNotEmpty) return lxLyrics;
      // v2 类 LX 聚合插件（lx-animemusic）：平台直连歌词失败时按脚本
      // 里的后端地址走 REST 兜底。
      return plugin.animemusicApi.trim().isEmpty
          ? ''
          : _getAnimemusicLyrics(plugin, rawData);
    }
    if (plugin.isAnimemusic) return _getAnimemusicLyrics(plugin, rawData);
    // 未实现歌词接口的插件直接返回空串，由调用方回退平台直连歌词。
    // 歌词方法有多个别名（酷狗等 LX 插件导出单数 getLyric），只判
    // getLyrics 会把这类插件误判成「无歌词能力」，连内嵌歌词一并跳过。
    if (!PluginMetadata.lyricMethodNames.any(plugin.mayHaveMethod)) {
      return '';
    }
    if (_runsPluginsInBackground) {
      // worker 按方法名精确取函数，插件未实现时抛「未提供 X() 方法」；
      // 歌词方法有多个别名，逐个尝试而不是写死 getLyrics，否则导出单数
      // getLyric 的插件（酷狗等）永远拿不到歌词。
      for (final method in PluginMetadata.lyricMethodNames) {
        try {
          final response = await _runPluginOperation(plugin, method, rawData);
          final lyrics = await _resolveLyricsResponse(response);
          if (lyrics.isNotEmpty) return lyrics;
        } catch (_) {
          // 该方法未实现或返回异常，继续尝试下一个别名。
        }
      }
      return '';
    }
    return _getLyricsOnCurrentIsolate(plugin, rawData);
  }

  /// MusicFree 插件评论：getMusicComments(musicItem, page, options?)。
  /// options 携带 {replyContext, sort}：replyContext 来自主评论下发的
  /// 楼层信息，用于切到插件的「某条评论的回复」分支（评论加强版）。
  /// 插件未声明该方法时抛出含方法名的异常，由调用方回退平台评论接口。
  Future<dynamic> getMusicComments(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> musicItem,
    int page, {
    Map<String, dynamic>? options,
  }) {
    if (_runsPluginsInBackground) {
      return _runPluginOperation(plugin, 'getMusicComments', {
        'musicItem': musicItem,
        'page': page,
        if (options != null && options.isNotEmpty) 'options': options,
      });
    }
    final args = <dynamic>[musicItem, page];
    if (options != null && options.isNotEmpty) args.add(options);
    return _callOnCurrentIsolate(plugin, 'getMusicComments', args);
  }

  // ==================== animemusic/1 REST 直连 ====================
  // 插件本体是 CommonJS Node 模块，QuickJS 没有其依赖的 http/https/zlib
  // 内置模块；但插件契约只是对后端 REST 的薄封装（{api}/music/search
  // 等，含 PATH_INFO / ?route= / ?act= 三种路由风格自适应），宿主直接
  // 实现等价调用，插件文件仍保留在磁盘上以便后续更新与配置管理。

  /// 每个插件的限流/故障退避截止时间：窗口内所有后端调用直接快速
  /// 失败，不再发网络请求。播放器的换源重试会放大请求频率，把
  /// 限流窗口越撞越长（荣耀 X50i 日志中 33→28→25 秒递减即此现象），
  /// 必须在请求入口熔断。
  final Map<String, DateTime> _animemusicBackoffUntil = {};

  /// 从限流提示中解析「N 秒后再试」的秒数。
  static final RegExp _animemusicRetrySecondsPattern = RegExp(r'(\d+)\s*秒');

  String _animemusicApiBase(EnabledMusicPlugin plugin) => plugin.animemusicApi
      .trim()
      .replaceFirst(RegExp(r'/index\.php(\?.*)?$', caseSensitive: false), '')
      .replaceFirst(RegExp(r'/+$'), '');

  /// animemusic 后端路由风格（按插件记忆，探测成功后优先复用）：
  /// `path` = `<base>/<route>`；`query` = `<base>/index.php?route=<route>`；
  /// `act` = `<base>/index.php?act=<act>&key=…`（惜梦 CIT v2 网关，
  /// 参数名与 path 风格另有差异，见 [_animemusicActParams]）。
  final Map<String, String> _animemusicRouteStyle = {};

  /// act 网关的路由名映射（path 风格调用点 → act 名；未列出的按
  /// `music/` 前缀剥离 + `/`→`_` 兜底）。
  static const Map<String, String> _animemusicActNames = {
    'music/search': 'search',
    'music/url': 'url',
    'music/lyric': 'lyric',
    'music/lyric/word': 'lyric_word',
    'music/toplist': 'toplist',
    'music/toplist/detail': 'toplist_songs',
    'music/album': 'album',
    'music/artist': 'artist',
    'music/artist_desc': 'artist_desc',
    'music/artist_albums': 'artist_albums',
    'music/suggest': 'suggest',
    'music/import': 'import',
    'music/comment': 'comment',
    'music/mv/search': 'mv_search',
    'music/mv/url': 'mv_url',
    'music/hotsearch': 'hotsearch',
    'music/recommend': 'recommend',
    'music/discover': 'discover',
    'music/playlist': 'playlist',
  };

  /// act 网关参数名映射：`source`→`platform`、`musicId`→`id`（取流/
  /// MV/歌词等 act 侧统一用 platform+id）；歌单导入 act 侧只认数字
  /// `id`，从 `url` 参数提取不出数字时保留原值让后端显式报错。
  static Map<String, String> _animemusicActParams(Map<String, String> params) {
    final mapped = <String, String>{};
    params.forEach((key, value) {
      if (key == 'source') {
        mapped['platform'] = value;
      } else if (key == 'musicId') {
        mapped['id'] = value;
      } else {
        mapped[key] = value;
      }
    });
    final urlValue = mapped['url'];
    if (urlValue != null && mapped['id'] == null) {
      final digits = RegExp(r'\d{5,}').firstMatch(urlValue)?.group(0);
      mapped['id'] = digits ?? urlValue;
    }
    return mapped;
  }

  Uri _animemusicUri(
    EnabledMusicPlugin plugin,
    String path,
    Map<String, String> params, {
    required String style,
  }) {
    final base = _animemusicApiBase(plugin);
    if (style == 'act') {
      return Uri.parse('$base/index.php').replace(queryParameters: {
        'act': _animemusicActNames[path] ??
            path.replaceFirst(RegExp(r'^music/'), '').replaceAll('/', '_'),
        if (plugin.animemusicApiKey.isNotEmpty) 'key': plugin.animemusicApiKey,
        ..._animemusicActParams(params),
      });
    }
    if (style == 'query') {
      return Uri.parse('$base/index.php').replace(
        queryParameters: {'route': path, ...params},
      );
    }
    return Uri.parse('$base/$path').replace(queryParameters: params);
  }

  /// 插件的路由探测顺序：act 网关插件（惜梦 CIT v2）先 act；其余维持
  /// path → query 的既有顺序。已确认风格的插件把确认值排在最前，
  /// 404 时仍允许换风格重试（与旧探测语义一致）。
  List<String> _animemusicRouteAttempts(EnabledMusicPlugin plugin) {
    final confirmed = _animemusicRouteStyle[plugin.id];
    final defaults = plugin.animemusicActApi
        ? const ['act', 'path', 'query']
        : const ['path', 'query'];
    if (confirmed == null) return defaults;
    return [
      confirmed,
      ...defaults.where((style) => style != confirmed),
    ];
  }

  /// 调用 animemusic 后端：自动探测并记忆路由风格，404 时换下一种重试。
  Future<Map<String, dynamic>> _callAnimemusicApi(
    EnabledMusicPlugin plugin,
    String path,
    Map<String, String> params,
  ) async {
    if (plugin.animemusicApi.trim().isEmpty) {
      throw Exception('插件缺少后端接口地址');
    }
    // 限流退避：窗口内快速失败，不发请求（换源重试风暴会把窗口
    // 越撞越长，见 _animemusicBackoffUntil 注释）。
    final backoff = _animemusicBackoffUntil[plugin.id];
    if (backoff != null) {
      final remaining = backoff.difference(DateTime.now());
      if (remaining.isNegative) {
        _animemusicBackoffUntil.remove(plugin.id);
      } else {
        throw Exception('音源后端限流中，请 ${remaining.inSeconds + 1} 秒后再试');
      }
    }
    final attempts = _animemusicRouteAttempts(plugin);
    Object? lastError;
    for (final style in attempts) {
      final uri = _animemusicUri(
        plugin,
        path,
        params,
        style: style,
      );
      try {
        // ignore: avoid_print
        print('PROBE_URI[$style]=$uri');
        final response = await _rawGet(uri, headers: const {
          'Accept': 'application/json, text/plain, */*',
          'User-Agent': 'animemusic-plugin/1.0.0',
        });
        // ignore: avoid_print
        print('PROBE_STATUS[$style]=${response.statusCode}');
        if (response.statusCode == 404) {
          // 路由风格不匹配，换另一种再试（与插件 apiCall 一致）。
          lastError = Exception('接口返回 404');
          continue;
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw Exception('接口返回 HTTP ${response.statusCode}');
        }
        final Object decoded;
        try {
          decoded = jsonDecode(
            utf8.decode(response.bodyBytes, allowMalformed: true),
          );
        } catch (_) {
          // 后端偶发返回 HTML 错误页（网关故障/防护页）。直接 jsonDecode
          // 会抛 FormatException: Unexpected character 且上层无从得知
          // 原因；给明确错误并短暂退避，避免立即重试再撞一次。
          _animemusicSetBackoff(plugin.id, const Duration(seconds: 3));
          throw Exception('音源后端暂时不可用（返回了错误页），请稍后再试');
        }
        if (decoded is! Map) throw Exception('接口返回异常');
        final code = (decoded['code'] as num?)?.toInt() ?? 0;
        if (code == 404) {
          lastError = Exception(decoded['message']?.toString() ?? '接口 404');
          continue;
        }
        if (code != 200) {
          final message = decoded['message']?.toString().trim() ?? '';
          // 「当前时段内调用太多了请33秒后再试」等限流提示：解析秒数
          // 进入退避窗口，本轮与后续调用都不再打后端。
          final match = _animemusicRetrySecondsPattern.firstMatch(message);
          if (match != null) {
            final seconds = int.tryParse(match.group(1) ?? '') ?? 0;
            if (seconds > 0) {
              _animemusicSetBackoff(
                plugin.id,
                Duration(seconds: seconds + 2),
              );
            }
          }
          throw Exception(
            message.isNotEmpty ? message : '接口返回失败（$code）',
          );
        }
        _animemusicRouteStyle[plugin.id] = style;
        return Map<String, dynamic>.from(decoded);
      } catch (error) {
        // 业务错误（限流/参数错/后端 5xx）与路由风格无关，换路由重试
        // 只会成倍放大请求频率，直接抛给上层。
        lastError = error;
        rethrow;
      }
    }
    throw lastError ?? Exception('接口调用失败');
  }

  /// 记录插件后端的退避截止时间。
  void _animemusicSetBackoff(String pluginId, Duration duration) {
    _animemusicBackoffUntil[pluginId] = DateTime.now().add(duration);
  }

  /// 歌词响应中的平台与歌曲 id。搜索结果的 mapSong 已带 platform 字段。
  /// 聚合音源（musicfree-animemusic / lx-animemusic）只负责解析播放地址，
  /// 歌词/评论需要拿原始平台的标识请求后端：
  /// - LX 歌曲（v2）：平台码与 id 在 lx 元数据（酷狗用 hash 播放）；
  /// - MusicFree 聚合（v3）：播放其他插件搜到的歌，rawData.platform 是
  ///   搜索插件名（如「QQ音乐[L1]」），映射回后端平台码；id 与插件的
  ///   getMediaSource 一致（hash ?? songmid ?? id）。
  static (String, String) _animemusicSongRef(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) {
    final lxMeta = rawData['lx'];
    if (lxMeta is Map) {
      final source = lxMeta['source']?.toString().trim() ?? '';
      final hash = lxMeta['hash']?.toString().trim() ?? '';
      final songmid = lxMeta['songmid']?.toString().trim() ?? '';
      final lxId = hash.isNotEmpty ? hash : songmid;
      if (source.isNotEmpty && lxId.isNotEmpty) {
        return (source, lxId);
      }
    }
    dynamic idValue =
        rawData['hash'] ??
        rawData['songmid'] ??
        rawData['id'] ??
        rawData['songId'] ??
        rawData['musicId'];
    if (idValue == null && rawData['extra'] is Map) {
      idValue = (rawData['extra'] as Map)['songId'];
    }
    final id = idValue?.toString().trim() ?? '';
    // 来源标记优先级：星海聚合（v4）的 _src/_source、baka 版的
    // animeSrc，值均为后端平台码；缺省回退 platform 字段或插件配置。
    final starSeaSrc =
        rawData['_src']?.toString().trim().isNotEmpty == true
        ? rawData['_src'].toString().trim()
        : rawData['_source']?.toString().trim() ?? '';
    final animeSrc = rawData['animeSrc']?.toString().trim() ?? '';
    final rawPlatform = rawData['platform']?.toString().trim() ?? '';
    final platform = _toAnimemusicPlatformCode(
      starSeaSrc.isNotEmpty
          ? starSeaSrc
          : animeSrc.isNotEmpty
          ? animeSrc
          : rawPlatform.isNotEmpty
          ? rawPlatform
          : plugin.animemusicPlatform,
    );
    return (platform, id);
  }

  /// 平台文本 → animemusic 后端平台码。已是码（kg/kw/wy/tx/mg 等）直接
  /// 返回；中文平台名（含插件名如「QQ音乐[L1]」）映射回标准码。
  ///
  /// 注意 JOOX / B站 / 汽水这三个后接入平台，后端只认全名码
  /// （`joox` / `bilibili` / `qishui`），而订阅源与洛雪插件习惯写短码
  /// （`jo` / `bili` / `qs`）或全大写展示名（`JOOX`）。此前全大写名既不
  /// 匹配纯小写码分支、也落不到任何中文判断，被原样传给后端，后端按
  /// 「不支持的平台」返回空结果（用户反馈：CIT 音源 joox 搜索无结果）。
  static String _toAnimemusicPlatformCode(String text) {
    final value = text.trim();
    if (value.isEmpty) return value;
    final lower = value.toLowerCase();
    switch (lower) {
      case 'jo':
      case 'joox':
      case 'jooxmusic':
        return 'joox';
      case 'bili':
      case 'bilibili':
      case 'bilivideo':
        return 'bilibili';
      case 'qs':
      case 'sd':
      case 'soda':
      case 'qishui':
      case 'qishuimusic':
        return 'qishui';
      default:
        break;
    }
    if (RegExp(r'^[a-z0-9]+$').hasMatch(value)) return value;
    if (value.contains('网易')) return 'wy';
    if (lower.contains('qq')) return 'tx';
    if (value.contains('酷狗')) return 'kg';
    if (value.contains('酷我')) return 'kw';
    if (value.contains('咪咕')) return 'mg';
    if (value.contains('汽水') || lower.contains('soda')) return 'qishui';
    if (lower.contains('joox')) return 'joox';
    if (lower.contains('bilibili') || value.contains('B站')) {
      return 'bilibili';
    }
    return value;
  }

  Future<List<PluginSearchSong>> _searchAnimemusic(
    EnabledMusicPlugin plugin,
    String keyword, {
    int page = 1,
  }) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return const [];
    // 插件声明的平台经后端平台码归一化：全大写展示名（JOOX）、短码
    // （jo/bili/qs）与聚合占位（all）都要转成后端认识的码，否则后端按
    // 「不支持的平台」返回空 data，界面上表现为「该平台搜不到任何歌」。
    var platform = _toAnimemusicPlatformCode(plugin.animemusicPlatform);
    if (platform.isEmpty ||
        platform == 'all' ||
        platform == 'multi' ||
        platform == '*') {
      // v4/baka 等聚合插件无单平台配置（全平台聚合），兜底搜索走 wy。
      platform = 'wy';
    }
    final body = await _callAnimemusicApi(plugin, 'music/search', {
      'platform': platform,
      'keyword': trimmed,
      'page': '$page',
      'limit': '30',
    });
    final data = body['data'];
    if (data is! List) return const [];
    final songs = <PluginSearchSong>[];
    for (final item in data) {
      if (item is! Map) continue;
      final raw = Map<String, dynamic>.from(item);
      // animemusic 后端开放 MV 的平台注入 mv 标识让播放页显示 MV
      // 按钮（hasMvIdentifier）；qishui 等未开放 MV 的平台不注入
      // （_src 已带平台码，按其判断）。
      if (_animemusicSupportsMv(raw)) raw['mv'] = true;
      songs.add(_toSearchSong(plugin.id, raw));
    }
    return songs;
  }

  /// 惜梦系歌手/专辑搜索：music/suggest 的 singers/albums 分组。
  /// v4/baka 等聚合插件声明 supportedSearchType 仅 music，歌手与专辑
  /// 搜索由宿主直连后端 suggest 补齐；条目 rawData 带 animeSrc（平台
  /// 码）+ id，getArtistSongs/getAlbumSongs 据此走详情接口。
  Future<List<PluginCatalogResult>> _searchAnimemusicCatalog(
    EnabledMusicPlugin plugin,
    String keyword, {
    required bool artist,
  }) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return const [];
    final platform = _toAnimemusicPlatformCode(
      plugin.animemusicPlatform.trim().isNotEmpty
          ? plugin.animemusicPlatform
          : 'wy',
    );
    final body = await _callAnimemusicApi(plugin, 'music/suggest', {
      'platform': platform,
      'keyword': trimmed,
    });
    final raw = body[artist ? 'singers' : 'albums'];
    if (raw is! List) return const [];
    final results = <PluginCatalogResult>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final entry = Map<String, dynamic>.from(item);
      final id = entry['id']?.toString().trim() ?? '';
      final title = entry['name']?.toString().trim() ?? '';
      if (id.isEmpty || title.isEmpty) continue;
      results.add(
        PluginCatalogResult(
          pluginId: plugin.id,
          id: id,
          title: title,
          subtitle: artist ? '' : entry['artist']?.toString() ?? '',
          // 歌手场景走头像多字段回退（artwork/avatar/img1v1Url 等，
          // 含默认占位过滤与归一化）；专辑场景保持 artwork 单字段。
          coverUrl: artist
              ? _extractAvatar(entry)
              : _normalizeImageUrl(entry['artwork']?.toString() ?? ''),
          rawData: {
            ...entry,
            'animeSrc': platform,
            'platform': plugin.name,
          },
        ),
      );
    }
    return results;
  }

  /// 惜梦系歌手热门歌曲：music/artist（按歌手 id，分页；tx 需歌名辅助）。
  Future<List<PluginSearchSong>> _getAnimemusicArtistSongs(
    EnabledMusicPlugin plugin,
    String platform,
    String artistId, {
    String? name,
    int page = 1,
  }) async {
    final body = await _callAnimemusicApi(plugin, 'music/artist', {
      'platform': platform,
      'id': artistId,
      'page': '$page',
      'limit': '50',
      if (name?.trim().isNotEmpty == true && platform == 'tx')
        'name': name!.trim(),
    });
    final data = body['list'];
    if (data is! List) return const [];
    return [
      for (final item in data)
        if (item is Map)
          _toSearchSong(
            plugin.id,
            _resetMediaItem(plugin, {
              ...Map<String, dynamic>.from(item),
              'animeSrc': platform,
            }),
          ),
    ];
  }

  /// 惜梦系专辑歌曲：music/album（按专辑 id）。kw 上游无歌曲列表，
  /// 空结果由调用方回退按专辑名搜索。
  Future<List<PluginSearchSong>> _getAnimemusicAlbumSongs(
    EnabledMusicPlugin plugin,
    String platform,
    String albumId, {
    int page = 1,
  }) async {
    final body = await _callAnimemusicApi(plugin, 'music/album', {
      'platform': platform,
      'id': albumId,
      'page': '$page',
      'limit': '50',
    });
    final data = body['list'];
    if (data is! List) return const [];
    return [
      for (final item in data)
        if (item is Map)
          _toSearchSong(
            plugin.id,
            _resetMediaItem(plugin, {
              ...Map<String, dynamic>.from(item),
              'animeSrc': platform,
            }),
          ),
    ];
  }

  /// animemusic 榜单：music/toplist 返回 [{id, name, cover, desc}]，
  /// rawData 记录 animeSrc（平台码）+ id，getTopListSongs 据此直连
  /// music/toplist/detail。
  Future<List<PluginCatalogResult>> _getAnimemusicTopLists(
    EnabledMusicPlugin plugin,
  ) async {
    final platform = _toAnimemusicPlatformCode(
      plugin.animemusicPlatform.trim().isNotEmpty
          ? plugin.animemusicPlatform
          : 'wy',
    );
    final body = await _callAnimemusicApi(plugin, 'music/toplist', {
      'platform': platform,
    });
    final data = body['data'];
    if (data is! List) return const [];
    final results = <PluginCatalogResult>[];
    for (final item in data) {
      if (item is! Map) continue;
      final entry = Map<String, dynamic>.from(item);
      final id = entry['id']?.toString().trim() ?? '';
      final title = entry['name']?.toString().trim() ?? '';
      if (id.isEmpty || title.isEmpty) continue;
      results.add(
        PluginCatalogResult(
          pluginId: plugin.id,
          id: id,
          title: title,
          subtitle: entry['desc']?.toString() ?? '',
          coverUrl: entry['cover']?.toString() ?? '',
          rawData: {...entry, 'animeSrc': platform, 'platform': plugin.name},
        ),
      );
    }
    return results;
  }

  /// animemusic 榜单歌曲：music/toplist/detail（按榜单 id，分页）。
  /// [fetchAll] 为 true 时按 total 分页取全（榜单详情页），每页 100 首，
  /// 与 music/import 相同按 id 去重、防止后端翻页返回重复条目。
  Future<List<PluginSearchSong>> _getAnimemusicTopListSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult chart, {
    int limit = 40,
    bool fetchAll = false,
  }) async {
    final platform =
        chart.rawData['animeSrc']?.toString().trim().isNotEmpty == true
        ? chart.rawData['animeSrc'].toString().trim()
        : plugin.animemusicPlatform;
    final chartId = chart.rawData['id']?.toString().trim() ?? '';
    if (chartId.isEmpty) return const [];
    if (!fetchAll) {
      final body = await _callAnimemusicApi(plugin, 'music/toplist/detail', {
        'platform': platform,
        'id': chartId,
        'page': '1',
        'limit': '$limit',
      });
      final data = body['list'];
      if (data is! List) return const [];
      return [
        for (final item in data)
          if (item is Map)
            _toSearchSong(
              plugin.id,
              _resetMediaItem(plugin, {
                ...Map<String, dynamic>.from(item),
                'animeSrc': platform,
              }),
            ),
      ];
    }
    // 榜单详情页：分页拉全（对齐 music/import 的翻页策略）。
    final songs = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    var total = 0;
    const pageSize = 100;
    for (var page = 1; page <= 50; page++) {
      final body = await _callAnimemusicApi(plugin, 'music/toplist/detail', {
        'platform': platform,
        'id': chartId,
        'page': '$page',
        'limit': '$pageSize',
      });
      final list = body['list'];
      if (list is! List) break;
      if (total <= 0) total = (body['total'] as num?)?.toInt() ?? 0;
      var added = 0;
      for (final item in list) {
        if (item is! Map) continue;
        final raw = Map<String, dynamic>.from(item);
        final id = raw['id']?.toString().trim() ?? '';
        if (id.isEmpty || !seenIds.add(id)) continue;
        songs.add({...raw, 'animeSrc': platform});
        added++;
      }
      final hasMore = total > 0
          ? page * pageSize < total
          : list.length >= pageSize;
      if (!hasMore || added == 0) break;
    }
    return [
      for (final raw in songs)
        _toSearchSong(plugin.id, _resetMediaItem(plugin, raw)),
    ];
  }

  /// animemusic/1 单平台插件的歌单导入：直连后端 music/import。分享文案
  /// / 短链 / 纯数字歌单 ID 均由后端自行解析，宿主只负责分页取全曲目与
  /// 条目归一化：该接口的条目不带 _src（music/search 才有），必须注入
  /// animeSrc（平台码）供播放解析（music/url）使用。
  Future<Map<String, dynamic>?> _importAnimemusicPlaylist(
    EnabledMusicPlugin plugin,
    String input,
  ) async {
    final configured = plugin.animemusicPlatform.trim();
    final params = <String, String>{
      'url': input,
      'page': '1',
      'limit': '100',
      // 聚合插件（platform 为空或 all）不传，由后端按链接自动识别平台。
      if (configured.isNotEmpty && configured != 'all') 'platform': configured,
    };
    var platform = _toAnimemusicPlatformCode(configured);
    final songs = <Map<String, dynamic>>[];
    var title = '';
    var cover = '';
    final seenIds = <String>{};
    // 安全上限：防止接口异常时无限翻页；正常会因取满 total 提前结束。
    for (var page = 1; page <= 100; page++) {
      params['page'] = '$page';
      final body = await _callAnimemusicApi(plugin, 'music/import', params);
      final bodyPlatform = body['platform']?.toString().trim() ?? '';
      if (bodyPlatform.isNotEmpty) {
        platform = _toAnimemusicPlatformCode(bodyPlatform);
      }
      if (title.isEmpty) {
        title = body['title']?.toString().trim() ?? '';
        cover = _normalizeImageUrl(body['cover']?.toString() ?? '');
      }
      final list = body['list'];
      if (list is! List) break;
      var added = 0;
      for (final item in list) {
        if (item is! Map) continue;
        final raw = Map<String, dynamic>.from(item);
        final id = raw['id']?.toString().trim() ?? '';
        // 个别后端翻页时返回重复条目，按 id 去重。
        if (id.isEmpty || !seenIds.add(id)) continue;
        songs.add(_resetMediaItem(plugin, {...raw, 'animeSrc': platform}));
        added++;
      }
      final total = (body['total'] as num?)?.toInt() ?? 0;
      final hasMore = total > 0 ? page * 100 < total : list.length >= 100;
      if (!hasMore || added == 0) break;
    }
    if (songs.isEmpty) return null;
    return {
      'name': title.isNotEmpty ? title : '${plugin.name}歌单',
      'coverUrl': cover,
      'songs': songs,
    };
  }

  String _normalizeAnimemusicQuality(String? quality) {
    final value = quality?.trim().toLowerCase() ?? '';
    if (value.isEmpty) return '320k';
    switch (value) {
      case 'hires':
      case 'hi-res':
      case 'master':
      case 'atmos':
      case 'dolby':
      case 'hifi':
      case '24bit':
        return 'flac24bit';
      case 'flac24bit':
      case 'flac':
      case 'lossless':
      case 'sq':
      case 'ape':
      case 'wav':
        return value == 'flac24bit' ? value : 'flac';
      case '128k':
      case '192k':
      case '320k':
        return value;
      default:
        return '320k';
    }
  }

  Future<PluginMediaSource> _resolveAnimemusicMediaSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
    String? quality,
  ) async {
    final (platform, id) = _animemusicSongRef(plugin, rawData);
    if (id.isEmpty) throw Exception('歌曲缺少 id');
    final body = await _callAnimemusicApi(plugin, 'music/url', {
      'source': platform,
      'musicId': id,
      'quality': _normalizeAnimemusicQuality(quality),
    });
    final url = body['url']?.toString().trim() ?? '';
    if (url.isEmpty) throw Exception('插件没有返回可播放地址');
    return PluginMediaSource(url: _normalizeMediaUrl(url));
  }

  /// animemusic 歌词：优先逐字（lrc-a2，即 Enhanced LRC，直接兼容
  /// Rust 解析器），失败回退逐行；主歌词、翻译、罗马音按与
  /// buildLxLyricsRaw 相同的顺序拼接。
  Future<String> _getAnimemusicLyrics(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    final (platform, id) = _animemusicSongRef(plugin, rawData);
    if (id.isEmpty) return '';
    final params = <String, String>{
      'platform': platform,
      'musicId': id,
      'interval': '200',
      if (rawData['title']?.toString().trim().isNotEmpty == true)
        'name': rawData['title'].toString().trim(),
    };
    String joinLyrics(Map<String, dynamic> body) => [
      body['lyric']?.toString() ?? '',
      body['tlyric']?.toString() ?? '',
      body['rlyric']?.toString() ?? '',
    ]
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .join('\n');

    try {
      final word = await _callAnimemusicApi(
        plugin,
        'music/lyric/word',
        params,
      );
      final joined = joinLyrics(word);
      if (joined.isNotEmpty) return joined;
    } catch (_) {
      // 逐字失败自动回退逐行（与插件 lyricFallback 默认行为一致）。
    }
    final line = await _callAnimemusicApi(plugin, 'music/lyric', params);
    return joinLyrics(line);
  }

  /// animemusic 各平台 MV 画质映射（与插件 MV_QUALITY 一致）：平台不支持
  /// 的画质映射为空串，后端自选可用画质。
  static const Map<String, Map<String, String>> _animemusicMvQuality = {
    'kg': {},
    'kw': {
      '1080p': 'MP4BD',
      '720p': 'MP4UL',
      '480p': 'MP4HV',
      '360p': 'MV700',
      '240p': 'MP4L',
    },
    'wy': {'1080p': '1080', '720p': '720', '480p': '480', '240p': '240'},
    'tx': {'1080p': '1080', '720p': '720', '480p': '480'},
    'mg': {},
    'bilibili': {
      '1080p': '80',
      '720p': '64',
      '480p': '32',
      '360p': '16',
      '240p': '16',
    },
  };

  /// animemusic MV 解析：按标题（+艺术家）搜索 MV（music/mv/search），
  /// 优先取标题完全一致的一条，再解析直链（music/mv/url）。
  Future<PluginVideoSource> _resolveAnimemusicMvSource(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData, {
    String? videoQuality,
  }) async {
    final platform = plugin.animemusicPlatform;
    final title = rawData['title']?.toString().trim() ?? '';
    final artist = rawData['artist']?.toString().trim() ?? '';
    if (title.isEmpty) throw Exception('缺少歌曲标题，无法搜索 MV');
    final keyword = artist.isEmpty ? title : '$title $artist';
    final body = await _callAnimemusicApi(plugin, 'music/mv/search', {
      'platform': platform,
      'keyword': keyword,
      'page': '1',
      'limit': '10',
    });
    final data = body['data'];
    final candidates = [
      if (data is List)
        for (final item in data)
          if (item is Map) Map<String, dynamic>.from(item),
    ];
    if (candidates.isEmpty) throw Exception('没有找到这首歌的 MV');
    var best = candidates.first;
    for (final candidate in candidates) {
      if (candidate['title']?.toString().trim() == title) {
        best = candidate;
        break;
      }
    }
    final mvId = best['id']?.toString().trim() ?? '';
    if (mvId.isEmpty) throw Exception('MV 结果缺少 id');
    final want = (videoQuality ?? '1080p').trim().toLowerCase();
    final upstream = _animemusicMvQuality[platform]?[want] ?? '';
    final urlBody = await _callAnimemusicApi(plugin, 'music/mv/url', {
      'platform': platform,
      'id': mvId,
      'quality': upstream,
    });
    final url = urlBody['url']?.toString().trim() ?? '';
    if (url.isEmpty) throw Exception('插件没有返回可播放的 MV 地址');
    return PluginVideoSource(url: _normalizeMediaUrl(url));
  }

  Future<String> _getLxLyrics(Map<String, dynamic> rawData) async {
    final value = rawData['lx'];
    if (value is! Map) return '';
    final info = Map<String, dynamic>.from(value);
    final source = info['source']?.toString().trim() ?? '';
    if (source.isEmpty) return '';
    final response = await fetchLyricFromSource(
      source: source,
      songInfoJson: jsonEncode(info),
    ).timeout(const Duration(seconds: 25));
    if (response.trim().isEmpty || response.trim() == 'null') return '';
    final decoded = jsonDecode(response);
    if (decoded is! Map) return '';
    return buildLxLyricsRaw(Map<String, dynamic>.from(decoded));
  }

  /// QQ 音乐逐字歌词直连兜底。部分 QQ 音源插件的 getLyric 内部先请求
  /// musicu.fcg（crypt:1 + qrc:1 拿逐字密文），失败时静默降级到老接口，
  /// 只返回普通 LRC——逐字时间轴就此丢失（插件不报错，宿主无从感知）。
  /// 这里改用 Rust 侧 fetchLyricFromSource('tx')（musicu.fcg qrc:1 +
  /// 3DES 解密 + QRC 解析，与 LX 音源同一条已验证链路）按 songmid 重新
  /// 拉取逐字歌词；失败返回空字符串，由调用方维持插件原结果。
  Future<String> _getTxWordLyricsFallback(Map<String, dynamic> rawData) async {
    final songmid = (rawData['songmid'] ??
            rawData['mid'] ??
            rawData['songMid'])
        ?.toString()
        .trim();
    if (songmid == null || songmid.isEmpty) return '';
    try {
      final response = await fetchLyricFromSource(
        source: 'tx',
        songInfoJson: jsonEncode({
          'songmid': songmid,
          if (rawData['id'] != null) 'songId': rawData['id'],
          'name': rawData['title'] ?? rawData['name'] ?? '',
          'singer': rawData['artist'] ?? rawData['singer'] ?? '',
        }),
      ).timeout(const Duration(seconds: 20));
      final trimmed = response.trim();
      if (trimmed.isEmpty || trimmed == 'null') return '';
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return '';
      final raw = buildLxLyricsRaw(Map<String, dynamic>.from(decoded));
      return _hasWordTiming(raw) ? raw : '';
    } catch (_) {
      return '';
    }
  }

  /// 插件返回的 QQ 歌词无逐字时间轴（普通 LRC）时，尝试直连升级为
  /// QRC 逐字版本；无需升级或失败时返回 null（调用方维持原歌词）。
  /// 以 rawData 含 songmid 判定 QQ 歌曲——酷狗用 hash、酷我用 rid、
  /// 网易用纯数字 id，均不会携带 songmid 字段，不会误触发。
  Future<String?> _upgradeQqLyricsToWordTiming(
    Map<String, dynamic> rawData,
    String lyrics,
  ) async {
    if (_hasWordTiming(lyrics) || _isLikelyEncryptedLyrics(lyrics)) {
      return null;
    }
    final songmid = (rawData['songmid'] ??
            rawData['mid'] ??
            rawData['songMid'])
        ?.toString()
        .trim();
    if (songmid == null || songmid.isEmpty) return null;
    final upgraded = await _getTxWordLyricsFallback(rawData);
    return upgraded.isEmpty ? null : upgraded;
  }

  Future<String> _getLyricsOnCurrentIsolate(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    final embedded = _extractLyrics(rawData);
    // 已内嵌逐字歌词时直接使用；只有普通 LRC 时继续询问插件，插件的
    // getLyric/getLrc 可能会返回更高精度的 YRC/QRC/ESLRC。
    if (_hasWordTiming(embedded)) return embedded;
    var bestLyrics = embedded;

    final songId =
        rawData['id'] ??
        rawData['songId'] ??
        rawData['songmid'] ??
        rawData['mid'];
    pluginLyrics:
    for (final method in PluginMetadata.lyricMethodNames) {
      final arguments = <List<dynamic>>[
        [rawData],
        if (songId != null) [songId],
      ];
      for (final args in arguments) {
        try {
          final response = await _callOnCurrentIsolate(plugin, method, args);
          final lyrics = await _resolveLyricsResponse(response);
          // QQ 音源插件（crypt:1 + qrc:1）返回的是加密的 hex 密文：先在
          // Dart 侧解密（与 Rust qrc_decrypt 同算法），成功返回明文
          // （词级时间轴交给下游解析器，行级 LRC 直接展示）；解密失败
          // 走平台老接口兜底，均不可用时返回空串——绝不把密文透传给
          // 下载/备份链路落盘成乱码。
          if (lyrics.isNotEmpty) {
            if (_isLikelyEncryptedLyrics(lyrics)) {
              final decrypted = decryptQrcLyrics(lyrics);
              if (decrypted != null && decrypted.trim().isNotEmpty) {
                return decrypted;
              }
              final fallback = await _getPlatformLyricsFallback(
                plugin,
                rawData,
              );
              if (fallback.isNotEmpty) return fallback;
              return '';
            }
            if (_hasWordTiming(lyrics) || !_isNeteaseMusicPlugin(plugin)) {
              // QQ 歌曲拿到普通 LRC 时先尝试直连升级为逐字版本（插件
              // 内部 musicu.fcg 失败会静默降级老接口丢失逐字）。
              final upgraded = await _upgradeQqLyricsToWordTiming(
                rawData,
                lyrics,
              );
              if (upgraded != null) return upgraded;
              return lyrics;
            }
            bestLyrics = lyrics;
            break pluginLyrics;
          }
        } catch (_) {
          // 不同 MusicFree 版本的方法名和参数不同，继续尝试下一个协议变体。
        }
      }
    }

    // 有些插件把歌词放在 getMusicInfo 返回值里，并未单独导出歌词方法。
    try {
      final info = await _callOnCurrentIsolate(plugin, 'getMusicInfo', [
        rawData,
      ]);
      final lyrics = await _resolveLyricsResponse(info);
      // 密文处理同上：Dart 侧解密，失败走平台兜底。
      if (lyrics.isNotEmpty) {
        if (_isLikelyEncryptedLyrics(lyrics)) {
          final decrypted = decryptQrcLyrics(lyrics);
          if (decrypted != null && decrypted.trim().isNotEmpty) {
            return decrypted;
          }
          final fallback = await _getPlatformLyricsFallback(plugin, rawData);
          if (fallback.isNotEmpty) return fallback;
          return '';
        }
        if (_hasWordTiming(lyrics) || !_isNeteaseMusicPlugin(plugin)) {
          final upgraded = await _upgradeQqLyricsToWordTiming(
            rawData,
            lyrics,
          );
          if (upgraded != null) return upgraded;
          return lyrics;
        }
        bestLyrics = lyrics;
      }
    } catch (_) {
      // getMusicInfo 同样属于可选能力。
    }

    final fallback = await _getPlatformLyricsFallback(plugin, rawData);
    if (fallback.isNotEmpty) return fallback;
    // v3 类 MusicFree 聚合插件（musicfree-animemusic）只声明
    // getMediaSource，平台兜底也失败时按脚本里的后端地址走 REST 兜底。
    if (plugin.animemusicApi.trim().isNotEmpty) {
      try {
        final aggregated = await _getAnimemusicLyrics(plugin, rawData);
        if (aggregated.isNotEmpty) return aggregated;
      } catch (_) {
        // 后端不可用时维持原有返回。
      }
    }
    // bestLyrics 只保留明文：rawData 内嵌 lyric 字段可能就是密文而插件
    // 方法全部失败，这里最后一道拦截解密，失败宁可返回空串也不把密文
    // 透传给下载/备份链路落盘成乱码。
    if (bestLyrics.isNotEmpty && _isLikelyEncryptedLyrics(bestLyrics)) {
      final decrypted = decryptQrcLyrics(bestLyrics);
      if (decrypted != null && decrypted.trim().isNotEmpty) return decrypted;
      return '';
    }
    return bestLyrics;
  }

  Future<String> _resolveLyricsResponse(dynamic response) async {
    final lyrics = _extractLyricsWithTranslation(response);
    if (lyrics.isNotEmpty) return lyrics;
    final url = _extractLyricsUrl(response);
    if (url.isEmpty) return '';
    try {
      final httpResponse = await _rawGet(Uri.parse(url));
      if (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300) {
        return '';
      }
      final body = utf8.decode(httpResponse.bodyBytes, allowMalformed: true);
      try {
        final decoded = jsonDecode(body);
        final nested = _extractLyricsWithTranslation(decoded);
        if (nested.isNotEmpty) return nested;
      } catch (_) {
        // 纯 LRC 文本不是 JSON，直接返回正文。
      }
      return body.trim();
    } catch (_) {
      return '';
    }
  }

  /// 插件歌词全部失效（未声明方法或返回密文/空内容）时的平台直连兜底。
  /// 平台优先按插件名识别；插件是聚合音源（如 musicfree-animemusic、
  /// 只负责解析播放地址）时，改按歌曲 rawData 自带的 platform 字段识别
  /// ——搜索插件写入的平台名（如「QQ音乐[L1]」）会随歌曲数据一起保留；
  /// 星海聚合插件（v4）的歌曲用 _src/_source 标记来源平台码。
  Future<String> _getPlatformLyricsFallback(
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    final platformText =
        '${plugin.id} ${plugin.name} ${rawData['platform'] ?? ''} '
        '${rawData['source'] ?? ''} ${rawData['_src'] ?? ''} '
        '${rawData['_source'] ?? ''} ${rawData['animeSrc'] ?? ''}'
        .toLowerCase();
    if (_isNeteaseMusicPlugin(plugin) ||
        RegExp(r'网易|netease|\bwy\b').hasMatch(platformText)) {
      return _getNeteaseLyricsFallback(rawData);
    }
    if (_isQqMusicPlugin(plugin) ||
        RegExp(r'qq音乐|qqmusic|\bqq\b|(^|[^a-z])tx\b').hasMatch(platformText)) {
      return _getQqLyricsFallback(rawData);
    }
    if (RegExp(r'汽水|qishui|luna').hasMatch(platformText)) {
      return _getQishuiLyricsFallback(rawData);
    }
    return '';
  }

  /// 汽水歌词兜底（baka 等汽水 MusicFree 插件 / 聚合插件 qs 歌曲共用）。
  ///
  /// 汽水官方取词接口（PC track_v2）需要 TTNet 设备签名
  /// （X-Helios/X-Medusa），插件内嵌签名服务的授权 key 已过期
  /// （2026-11-12 实测 code=1004「授权已过期」），插件歌词主路径全断、
  /// legacy 兜底在部分设备也拿不到；宿主直连同样无法实现签名。
  /// 因此走 Rust 侧 fetchLyricFromSource('qs')：按「歌名+歌手」跨源
  /// 聚合 kg/wy/tx/kw/mg 词库（与翻译聚合同模式，Rust 侧带缓存）。
  /// 返回 LyricResult JSON（"null" 表示聚合无命中），歌词/翻译/罗马音
  /// 按轨道哨兵拼接，与密文解密链路同格式。
  Future<String> _getQishuiLyricsFallback(Map<String, dynamic> rawData) async {
    final name = (rawData['title'] ?? rawData['name'])?.toString().trim() ?? '';
    if (name.isEmpty) return '';
    final singer = (rawData['artist'] ?? rawData['singer'])?.toString() ?? '';
    try {
      final response = await fetchLyricFromSource(
        source: 'qs',
        songInfoJson: jsonEncode({
          'songmid': (rawData['songmid'] ?? rawData['id'] ?? '').toString(),
          if (rawData['id'] != null && rawData['id'] != rawData['songmid'])
            'songId': rawData['id'],
          'name': name,
          'singer': singer,
          if (rawData['album'] != null) 'albumName': rawData['album'],
          'source': 'qs',
        }),
      ).timeout(const Duration(seconds: 30));
      if (response.trim().isEmpty || response.trim() == 'null') return '';
      final decoded = jsonDecode(response);
      if (decoded is! Map) return '';
      final main = decoded['lyric']?.toString() ?? '';
      if (main.trim().isEmpty) return '';
      final translation = decoded['tlyric']?.toString() ?? '';
      final romaji = decoded['rlyric']?.toString() ?? '';
      if (translation.isEmpty && romaji.isEmpty) return main;
      return [
        main,
        if (translation.isNotEmpty) ...[
          _kTrackTranslationSentinel,
          translation,
        ],
        if (romaji.isNotEmpty) ...[_kTrackRomanizationSentinel, romaji],
      ].join('\n');
    } catch (_) {
      return '';
    }
  }

  Future<String> _getNeteaseLyricsFallback(Map<String, dynamic> rawData) async {
    final id = (rawData['id'] ?? rawData['songId'] ?? rawData['songmid'])
        ?.toString()
        .trim();
    if (id == null || !RegExp(r'^\d+$').hasMatch(id)) return '';
    try {
      final response = await _rawGet(
        Uri.https('music.163.com', '/api/song/lyric', {
          'id': id,
          'lv': '-1',
          'kv': '-1',
          'tv': '-1',
          'yv': '-1',
        }),
        headers: const {
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
              'AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36',
          'Referer': 'https://music.163.com/',
        },
      );
      if (response.statusCode < 200 || response.statusCode >= 300) return '';
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      return _extractLyricsWithTranslation(decoded);
    } catch (_) {
      return '';
    }
  }

  /// QQ 音乐歌词兜底，两级尝试：
  ///
  /// 1. c.y.qq.com 老接口 fcg_query_lyric_new（按 songmid 查询）：
  ///    返回 base64 明文 LRC 与 trans 翻译，实测稳定可用；
  /// 2. musicu.fcg 的 GetPlayLyricInfo 模块（`crypt:0, qrc:0`）：
  ///    可额外拿到 roma 罗马音，但该模块对部分网络环境要求签名
  ///    （code 500003），仅作老接口失败（仅有数字 id 无 songmid、
  ///    或老接口无返回）时的补充。
  ///
  /// 注意 `crypt:1` 会返回十六进制密文——部分 baka 音源插件 bug 的
  /// 根源（插件不解密直接透传导致整屏乱码），本兜底不使用该组合。
  Future<String> _getQqLyricsFallback(Map<String, dynamic> rawData) async {
    final mid = (rawData['mid'] ?? rawData['songmid'] ?? rawData['songMid'])
        ?.toString()
        .trim();
    if (mid != null && mid.isNotEmpty) {
      final legacy = await _getQqLegacyLyrics(mid);
      if (legacy.isNotEmpty) return legacy;
    }
    final id = (rawData['id'] ?? rawData['songId'] ?? rawData['songid'])
        ?.toString()
        .trim();
    final idIsNumeric = id != null && RegExp(r'^\d+$').hasMatch(id);
    if (!idIsNumeric) return '';
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client
          .post(
            Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'),
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/120.0.0.0 Safari/537.36',
              'Referer': 'https://y.qq.com/',
              'Origin': 'https://y.qq.com',
              'Content-Type': 'application/json;charset=UTF-8',
            },
            body: jsonEncode({
              'comm': {'ct': 19, 'cv': 0},
              'req': {
                'module': 'music.musichallSong.PlayLyricInfo.GetPlayLyricInfo',
                'method': 'GetPlayLyricInfo',
                'param': {
                  'crypt': 0,
                  'qrc': 0,
                  'trans': 1,
                  'roma': 1,
                  'song_id': int.parse(id),
                  if (mid != null && mid.isNotEmpty) 'song_mid': mid,
                },
              },
            }),
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) return '';
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      if (decoded is! Map) return '';
      final req = decoded['req'];
      if (req is! Map || (req['code'] is num && (req['code'] as num) != 0)) {
        return '';
      }
      final data = req['data'];
      if (data is! Map) return '';
      final main = _decodeBase64Text(data['lyric']);
      if (main.isEmpty) return '';
      final translation = _decodeBase64Text(data['trans']);
      final romaji = _decodeBase64Text(data['roma']);
      return [
        main,
        if (translation.isNotEmpty) ...[
          _kTrackTranslationSentinel,
          translation,
        ],
        if (romaji.isNotEmpty) ...[
          _kTrackRomanizationSentinel,
          romaji,
        ],
      ].join('\n');
    } catch (_) {
      return '';
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// QQ 歌词老接口：按 songmid 查询，返回 base64 明文 LRC + trans 翻译。
  Future<String> _getQqLegacyLyrics(String songmid) async {
    try {
      final response = await _rawGet(
        Uri.https('c.y.qq.com', '/lyric/fcgi-bin/fcg_query_lyric_new.fcg', {
          'songmid': songmid,
          'g_tk': '5381',
          'loginUin': '0',
          'hostUin': '0',
          'format': 'json',
          'inCharset': 'utf8',
          'outCharset': 'utf-8',
          'notice': '0',
          'platform': 'yqq.json',
          'needNewCode': '0',
        }),
        headers: const {
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
              'AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36',
          'Referer': 'https://y.qq.com/',
        },
      );
      if (response.statusCode < 200 || response.statusCode >= 300) return '';
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      if (decoded is! Map) return '';
      if (decoded['retcode'] is num && (decoded['retcode'] as num) != 0) {
        return '';
      }
      final main = _decodeBase64Text(decoded['lyric']);
      if (main.isEmpty) return '';
      final translation = _decodeBase64Text(decoded['trans']);
      if (translation.isEmpty) return main;
      return '$main\n$_kTrackTranslationSentinel\n$translation';
    } catch (_) {
      return '';
    }
  }

  /// QQ 歌词接口的字段是 base64 编码文本，解码为 UTF-8 字符串。
  static String _decodeBase64Text(dynamic value) {
    if (value is! String || value.trim().isEmpty) return '';
    try {
      return utf8.decode(base64Decode(value.trim()), allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  Future<http.Response> _rawGet(
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    Future<http.Response> once(Uri target) async {
      final injectedClient = httpClient;
      final canUseInjected =
          injectedClient != null &&
          injectedClient is! _PluginBackgroundHttpClient &&
          injectedClient is! _PluginProxyHttpClient;
      final http.Client client =
          canUseInjected ? injectedClient : http.Client();
      try {
        return await client
            .get(target, headers: headers)
            .timeout(timeout);
      } finally {
        if (!canUseInjected) client.close();
      }
    }

    http.Response? response;
    Object? error;
    try {
      response = await once(uri);
    } catch (e) {
      error = e;
    }
    // 明文 HTTP 被运营商网络劫持（连接失败/超时/text/html 拦截页）时，
    // 自动改用 HTTPS 重试一次；HTTPS 也失败或仍返回 HTML 时维持原结果。
    if (uri.scheme == 'http') {
      final looksHtml =
          (response?.headers['content-type'] ?? '')
              .toLowerCase()
              .contains('text/html');
      if (error != null || looksHtml) {
        try {
          final retry = await once(uri.replace(scheme: 'https'));
          if (!(retry.headers['content-type'] ?? '')
              .toLowerCase()
              .contains('text/html')) {
            response = retry;
            error = null;
          }
        } catch (_) {
          // HTTPS 不可用，维持原结果。
        }
      }
    }
    if (error != null) {
      throw error;
    }
    if (response == null) {
      throw StateError('网络请求失败');
    }
    return response;
  }

  /// QMCv2 密文流的扩展名（.mgg/.mflac 系列）：只有配合 ekey 才能边拉边
  /// 解密播放，缺密钥时拿到的就是一串随机字节（实测 aqqmusic.tc.qq.com
  /// 的 .mgg/.mflac 响应头十六进制无 fLaC/OggS 魔数）。
  static bool _isQmcCipherUrl(String url) {
    final path = url.split('?').first.toLowerCase();
    for (final ext in const ['.mgg', '.mgg0', '.mgg1', '.mggl', '.mflac', '.mflac0', '.mflac1']) {
      if (path.endsWith(ext)) return true;
    }
    return false;
  }

  /// 命中密文扩展名时返回该扩展名（仅用于诊断日志），否则返回「非密文」。
  static String _qmcCipherExtension(String url) {
    final path = url.split('?').first.toLowerCase();
    for (final ext in const ['.mgg', '.mgg0', '.mgg1', '.mggl', '.mflac', '.mflac0', '.mflac1']) {
      if (path.endsWith(ext)) return ext;
    }
    return '非密文扩展名';
  }

  /// 密文流缺密钥时的降档目标：320k 是各源普遍能给出明文 mp3 的最低共同档
  /// （墨澜 v2.4 屏蔽 qmc.php 后落月 v3 在该档稳定返回明文 mp3；QQ Source API
  /// 该档直出明文 vkey 直链）。
  static const String _plaintextFallbackQuality = '320k';

  /// 密文直链但没有任何密钥：交给播放器必然起播失败（ExoPlayer 把密文当
  /// 损坏容器）。这类结果不能当成功返回，必须走「屏蔽只产密文的后端重试
  /// → 再不行就降档/换源」。
  static bool _isCipherStreamWithoutKey(PluginMediaSource? source) {
    if (source == null) return false;
    final hasKey = (source.ekey?.isNotEmpty ?? false) ||
        (source.cek?.isNotEmpty ?? false);
    if (hasKey) return false;
    return _isQmcCipherUrl(source.url);
  }

  /// 「只产密文、不产密钥」的上游端点特征。命中后宿主要求插件跳过该后端
  /// 重试一次：墨澜 v2.4 的 QMCv2 后端（qmc.php）对 exhigh/lossless 一律
  /// 返回 .mgg/.mflac 且 ekey 恒为 null，屏蔽它之后插件会回退到落月 v3，
  /// 实测同曲同档返回明文 mp3（128k/320k）与明文 flac（flac），可正常播放。
  static const List<String> _cipherOnlyEndpointBlockList = ['qmc.php'];

  /// 插件回传的请求头里混着传输层头（B 站插件就带 host/accept-encoding）：
  /// host 会和播放器按 URL 生成的 Host 打架、accept-encoding 会让 ExoPlayer
  /// 拿到没解压的 gzip 流，一律丢弃，只留鉴权/referer 这类真正需要的头。
  static const Set<String> _droppedMediaHeaderNames = {
    'host',
    'connection',
    'content-length',
    'accept-encoding',
    'transfer-encoding',
    'upgrade',
    'keep-alive',
    'te',
    'trailer',
  };

  static Map<String, String> _sanitizeMediaHeaders(dynamic rawHeaders) {
    final headers = <String, String>{};
    if (rawHeaders is! Map) return headers;
    for (final entry in rawHeaders.entries) {
      final name = entry.key.toString().trim();
      if (name.isEmpty) continue;
      if (_droppedMediaHeaderNames.contains(name.toLowerCase())) continue;
      final value = entry.value?.toString() ?? '';
      if (value.trim().isEmpty) continue;
      headers[name] = value;
    }
    return headers;
  }

  static PluginMediaSource? _toMediaSource(dynamic value) {
    if (value is String && _isHttpUrl(value)) {
      return PluginMediaSource(url: _normalizeMediaUrl(value));
    }
    if (value is! Map) return null;
    final url = value['url']?.toString().trim() ?? '';
    if (!_isHttpUrl(url)) return null;
    final headers = _sanitizeMediaHeaders(value['headers']);
    final ekey = value['ekey']?.toString().trim() ?? '';
    // v2 契约的 cek 是 32 位 hex 内容密钥（可能带 0x 前缀）。格式不符说明
    // 上游给的不是有效密钥，按无 cek 处理，不把非法值透传到播放层。
    final rawCek = value['cek']?.toString().trim().toLowerCase() ?? '';
    final cekHex = rawCek.startsWith('0x') ? rawCek.substring(2) : rawCek;
    final validCek = RegExp(r'^[0-9a-f]{32}$').hasMatch(cekHex) ? cekHex : '';
    return PluginMediaSource(
      url: _normalizeMediaUrl(url),
      headers: headers,
      lyrics: _extractLyricsWithTranslation(value),
      ekey: ekey.isEmpty ? null : ekey,
      cek: validCek.isEmpty ? null : validCek,
    );
  }

  static PluginVideoSource? _toVideoSource(dynamic value) {
    if (value is String && _isHttpUrl(value.trim())) {
      return PluginVideoSource(
        url: value.trim(),
        headers: const {
          'Referer': 'https://www.bilibili.com/',
          'Origin': 'https://www.bilibili.com',
        },
      );
    }
    if (value is! Map) return null;
    final url =
        (value['url'] ?? value['baseUrl'] ?? value['base_url'])
            ?.toString()
            .trim() ??
        '';
    if (!_isHttpUrl(url)) return null;
    final headers = _sanitizeMediaHeaders(value['headers']);
    headers.putIfAbsent('Referer', () => 'https://www.bilibili.com/');
    headers.putIfAbsent('Origin', () => 'https://www.bilibili.com');
    final backups = <String>[];
    for (final key in const [
      'backupUrls',
      'backup_urls',
      'backupUrl',
      'backup_url',
    ]) {
      final raw = value[key];
      if (raw is Iterable) {
        backups.addAll(
          raw
              .map((item) => item.toString().trim())
              .where((item) => _isHttpUrl(item)),
        );
      } else if (raw is String && _isHttpUrl(raw.trim())) {
        backups.add(raw.trim());
      }
    }
    return PluginVideoSource(
      url: url,
      backupUrls: backups,
      selectedQuality: value['selectedQuality']?.toString(),
      availableQualities: (value['availableQualities'] as List? ?? const [])
          .whereType<String>()
          .toList(),
      headers: headers,
      mimeType: value['mimeType']?.toString().trim().isNotEmpty == true
          ? value['mimeType'].toString().trim()
          : 'video/mp4',
    );
  }

  /// MV 播放源归一化。与 [_toVideoSource] 的区别：不强制注入 B 站
  /// Referer/Origin，其他插件的 MV 服务器可能校验自己的 Referer。
  static PluginVideoSource? _toMvSource(dynamic value) {
    if (value is String && _isHttpUrl(value.trim())) {
      return PluginVideoSource(url: value.trim());
    }
    if (value is! Map) return null;
    final url =
        (value['url'] ?? value['baseUrl'] ?? value['base_url'])
            ?.toString()
            .trim() ??
        '';
    if (!_isHttpUrl(url)) return null;
    final headers = _sanitizeMediaHeaders(value['headers']);
    final userAgent = value['userAgent']?.toString().trim() ?? '';
    if (userAgent.isNotEmpty) {
      headers.putIfAbsent('User-Agent', () => userAgent);
    }
    final backups = <String>[];
    for (final key in const [
      'backupUrls',
      'backup_urls',
      'backupUrl',
      'backup_url',
    ]) {
      final raw = value[key];
      if (raw is Iterable) {
        backups.addAll(
          raw
              .map((item) => item.toString().trim())
              .where((item) => _isHttpUrl(item)),
        );
      } else if (raw is String && _isHttpUrl(raw.trim())) {
        backups.add(raw.trim());
      }
    }
    // 画质信息（baka 系插件）：videoQuality 为实际选中档位，
    // availableVideoQualities 为可用档位列表（兼容 qualities 别名）。
    final selectedQuality =
        value['videoQuality']?.toString().trim() ?? '';
    final availableQualities = <String>[];
    for (final key in const [
      'availableVideoQualities',
      'available_video_qualities',
      'videoQualities',
    ]) {
      final raw = value[key];
      if (raw is Iterable) {
        for (final entry in raw) {
          final qualityKey = entry is Map
              ? (entry['key'] ?? entry['label'] ?? entry['quality'])
                  ?.toString()
                  .trim() ?? ''
              : entry?.toString().trim() ?? '';
          if (qualityKey.isNotEmpty &&
              !availableQualities.contains(qualityKey)) {
            availableQualities.add(qualityKey);
          }
        }
      }
    }
    for (final entry in value['qualities'] ?? const <dynamic>[]) {
      final qualityKey = entry is Map
          ? (entry['key'] ?? entry['label'] ?? entry['quality'])?.toString().trim() ?? ''
          : entry?.toString().trim() ?? '';
      if (qualityKey.isNotEmpty && !availableQualities.contains(qualityKey)) {
        availableQualities.add(qualityKey);
      }
    }
    return PluginVideoSource(
      url: url,
      backupUrls: backups,
      headers: headers,
      mimeType: value['mimeType']?.toString().trim().isNotEmpty == true
          ? value['mimeType'].toString().trim()
          : 'video/mp4',
      selectedQuality: selectedQuality.isEmpty ? null : selectedQuality,
      availableQualities: availableQualities,
    );
  }

  static String _extractBilibiliMid(Map<String, dynamic> raw) {
    for (final key in const ['mid', 'uid', 'userId', 'user_id', 'artistId', 'id']) {
      final value = raw[key]?.toString().trim() ?? '';
      if (RegExp(r'^[1-9]\d{0,15}$').hasMatch(value)) return value;
    }
    return '';
  }

  Future<String> resolveBilibiliArtistMid(PluginCatalogResult artist) async {
    var mid = _extractBilibiliMid(artist.rawData);
    if (mid.isEmpty) mid = _extractBilibiliMid({'id': artist.id});
    final video = artist.rawData['bilibiliVideo'];
    if (mid.isEmpty && video is Map) {
      final identity = _extractBilibiliIdentity(Map<String, dynamic>.from(video));
      if (identity.bvid.isNotEmpty || identity.aid.isNotEmpty) {
        final response = await _rawGet(
          Uri.https('api.bilibili.com', '/x/web-interface/view',
            identity.bvid.isNotEmpty ? {'bvid': identity.bvid} : {'aid': identity.aid},
          ),
        );
        final owner = _parseBilibiliResponse(response, 'B 站视频作者查询')['owner'];
        if (owner is Map) {
          mid = _extractBilibiliMid(Map<String, dynamic>.from(owner));
        }
      }
    }
    if (mid.isEmpty) throw Exception('无法确认该 UP 主的 B 站 UID');
    return mid;
  }

  Future<Map<String, dynamic>> _getBilibiliSpaceData(
    String mid,
    String path,
    Map<String, String> params,
    String label,
  ) async {
    final response = await _rawGet(
      Uri.https('api.bilibili.com', path, params),
      headers: {
        'Referer': 'https://space.bilibili.com/$mid/',
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 Chrome/121 Safari/537.36',
      },
    );
    return _parseBilibiliResponse(response, label);
  }

  Future<BilibiliArtistPublicStats> getBilibiliArtistPublicStats(String mid) async {
    final data = await _getBilibiliSpaceData(
      mid, '/x/web-interface/card', {'mid': mid}, 'B 站 UP 主头像和粉丝数',
    );
    final card = data['card'];
    if (card is! Map) throw Exception('B 站返回了无效的 UP 主资料');
    return (
      avatar: _normalizeImageUrl(card['face']?.toString() ?? ''),
      followers: int.tryParse('${data['follower'] ?? card['fans']}'),
    );
  }

  Future<dynamic> _callBilibiliArtistPlugin(
    EnabledMusicPlugin plugin, String method, List<dynamic> args,
  ) {
    if (plugin.isLx) {
      throw Exception('此插件未提供 B 站作者详情，请使用新版哔哩哔哩Pro');
    }
    return _runsPluginsInBackground
        ? _runPluginOperation(plugin, 'bilibiliArtistCatalog', {'method': method, 'args': args})
        : _callOnCurrentIsolate(plugin, method, args, timeout: const Duration(seconds: 100));
  }

  static Map<String, dynamic> _bilibiliPluginArtistItem(
    PluginCatalogResult artist,
  ) {
    final mid = _extractBilibiliMid(artist.rawData);
    return {
      'id': artist.id,
      'name': artist.title,
      ...artist.rawData,
      // MusicFree bilibili 读取 id，其他 B 站插件可能读取 mid。
      if (mid.isNotEmpty) 'id': mid,
    };
  }

  // ── MusicFree bilibili 插件（maotoumao v0.1）宿主兜底 ──────────────
  // 该插件只导出 search/getMediaSource/getAlbumInfo/getArtistWorks/
  // getTopLists/getTopListDetail/importMusicSheet/getMusicComments：没有
  // getArtistInfo/getArtistCollections/getCollectionWorks，且 getArtistWorks
  // 打的 /x/space/wbi/arc/search 是强风控接口——只有 buvid3/buvid4 而缺
  // b_nut 时实测稳定返回 -412 request was banned（补 b_nut 后同参数 200）。
  // 因此 UP 主详情、合集、投稿这三项由宿主直连 B 站接口补齐。

  static const String _bilibiliSpaceUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36';

  /// WBI 签名混淆表的官方前 32 位。与 plugin_comments.dart 里的评论签名
  /// 同源，空间接口独立缓存，避免评论/主页互相顶掉有效期。
  static const List<int> _bilibiliWbiOrder = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
  ];

  /// 空间接口要求的浏览器指纹参数（缺任一项有概率被判无头环境）。
  static const Map<String, String> _bilibiliDmParams = {
    'dm_img_list': '[]',
    'dm_img_str': 'V2ViR0wgMS4wIChPcGVuR0wgRVMgMi4wIENocm9taXVtKQ',
    'dm_cover_img_str':
        'QU5HTEUgKE5WSURJQSwgTlZJRElBIEdlRm9yY2UgR1RYIDE2NTAgKDB4MDAwMDFGOTEp'
        'IERpcmVjdDNEMTEgdnNfNV8wIHBzXzVfMCwgRDNEMTEpR29vZ2xlIEluYy4gKE5WSURJQS',
    'dm_img_inter': '{"ds":[],"wh":[0,0,0],"of":[0,0,0]}',
  };

  static String _bilibiliFingerCookie = '';
  static DateTime _bilibiliFingerExpires =
      DateTime.fromMillisecondsSinceEpoch(0);
  static String _bilibiliWbiMixin = '';
  static DateTime _bilibiliWbiExpires = DateTime.fromMillisecondsSinceEpoch(0);

  /// 空间接口所需的指纹 cookie。buvid3/buvid4 来自前端指纹接口，b_nut 必须
  /// 一并带上：实测只给 buvid 时 arc/search 直接 -412，加 b_nut 后 200。
  Future<String> _bilibiliSpaceCookie() async {
    final now = DateTime.now();
    if (now.isBefore(_bilibiliFingerExpires) &&
        _bilibiliFingerCookie.isNotEmpty) {
      return _bilibiliFingerCookie;
    }
    final response = await _rawGet(
      Uri.https('api.bilibili.com', '/x/frontend/finger/spi'),
      headers: {'User-Agent': _bilibiliSpaceUa},
    );
    final data = _parseBilibiliResponse(response, 'B 站指纹信息获取');
    final buvid3 = data['b_3']?.toString().trim() ?? '';
    final buvid4 = data['b_4']?.toString().trim() ?? '';
    if (buvid3.isEmpty) throw Exception('B 站指纹信息获取失败，请稍后重试');
    final buffer = StringBuffer('buvid3=$buvid3;');
    if (buvid4.isNotEmpty) buffer.write(' buvid4=$buvid4;');
    buffer.write(' b_nut=${now.millisecondsSinceEpoch ~/ 1000}');
    _bilibiliFingerCookie = buffer.toString();
    _bilibiliFingerExpires = now.add(const Duration(hours: 6));
    return _bilibiliFingerCookie;
  }

  void _bilibiliResetFingerCookie() {
    _bilibiliFingerCookie = '';
    _bilibiliFingerExpires = DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// WBI mixinKey：nav 未登录时返回 -101，但 wbi_img 仍然可用，所以这里
  /// 不走 _parseBilibiliResponse（它对非 0 code 一律抛错）。
  Future<String> _bilibiliWbiKey() async {
    final now = DateTime.now();
    if (now.isBefore(_bilibiliWbiExpires) && _bilibiliWbiMixin.isNotEmpty) {
      return _bilibiliWbiMixin;
    }
    final response = await _rawGet(
      Uri.https('api.bilibili.com', '/x/web-interface/nav'),
      headers: {'User-Agent': _bilibiliSpaceUa},
    );
    String keyPart(Object? url) {
      final segments = Uri.tryParse(url?.toString() ?? '')?.pathSegments;
      return segments == null || segments.isEmpty
          ? ''
          : segments.last.split('.').first;
    }

    var source = '';
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      final data = decoded is Map ? decoded['data'] : null;
      final images = data is Map ? data['wbi_img'] : null;
      if (images is Map) {
        source = '${keyPart(images['img_url'])}${keyPart(images['sub_url'])}';
      }
    } catch (_) {
      source = '';
    }
    if (source.length < 64) throw Exception('B 站签名信息缺失，请稍后重试');
    _bilibiliWbiMixin = _bilibiliWbiOrder.map((i) => source[i]).join();
    _bilibiliWbiExpires = now.add(const Duration(hours: 1));
    return _bilibiliWbiMixin;
  }

  Future<Map<String, String>> _bilibiliSign(
    Map<String, String> params,
  ) async {
    final mixin = await _bilibiliWbiKey();
    final filter = RegExp(r"[!'()*]");
    final signed = <String, String>{
      for (final entry in params.entries)
        entry.key: entry.value.replaceAll(filter, ''),
      'wts': '${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
    };
    final keys = signed.keys.toList()..sort();
    final query = keys.map((k) => '$k=${Uri.encodeComponent(signed[k]!)}').join('&');
    signed['w_rid'] = md5.convert(utf8.encode('$query$mixin')).toString();
    return signed;
  }

  /// 带 WBI 签名 + 指纹 cookie 的空间接口请求。命中风控时换一份指纹
  /// cookie 重试一次（原地重试同一个 buvid 必然继续 -412）。
  Future<Map<String, dynamic>> _bilibiliSpaceSigned(
    String mid,
    String path,
    Map<String, String> params,
    String label,
  ) async {
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) _bilibiliResetFingerCookie();
      final query = await _bilibiliSign(params);
      final response = await _rawGet(
        Uri.https('api.bilibili.com', path, query),
        headers: {
          'User-Agent': _bilibiliSpaceUa,
          'Referer': 'https://space.bilibili.com/$mid/video',
          'Origin': 'https://space.bilibili.com',
          'Accept': 'application/json, text/plain, */*',
          'Cookie': await _bilibiliSpaceCookie(),
        },
      );
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) {
        final code = int.tryParse('${decoded['code']}') ?? -1;
        if (code == 0) {
          final data = decoded['data'];
          return data is Map
              ? Map<String, dynamic>.from(data)
              : <String, dynamic>{};
        }
        lastError = decoded['message'] ?? '错误码 $code';
      } else {
        lastError = '响应格式异常';
      }
    }
    throw Exception('$label失败：$lastError');
  }

  /// 把空间投稿条目整理成与插件 formatMedia 相同的字段（duration 用秒，
  /// 由 _toSearchSong 的 _parseDuration 统一换算毫秒）。
  static Map<String, dynamic> _bilibiliSpaceRow(
    Map<String, dynamic> raw, {
    required String mid,
    required String author,
  }) {
    final bvid = raw['bvid']?.toString().trim() ?? '';
    final aid = raw['aid']?.toString().trim() ?? '';
    final fallbackAlbum = bvid.isNotEmpty ? bvid : aid;
    return {
      'id': bvid.isNotEmpty ? bvid : aid,
      'aid': aid,
      'bvid': bvid,
      'mid': mid,
      'artist': author,
      'title': raw['title']?.toString().trim() ?? '',
      'album': fallbackAlbum,
      'artwork': _normalizeImageUrl(raw['pic']?.toString().trim() ?? ''),
      'duration': int.tryParse('${raw['duration']}') ?? 0,
    };
  }

  Future<List<Map<String, dynamic>>> _bilibiliHostPosts(
    String mid,
    String author,
  ) async {
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (var page = 1; page <= 20; page++) {
      final data = await _bilibiliSpaceSigned(
        mid,
        '/x/space/wbi/arc/search',
        {
          'mid': mid,
          'ps': '30',
          'pn': '$page',
          'tid': '0',
          'keyword': '',
          'order': 'pubdate',
          'platform': 'web',
          'web_location': '1550101',
          'order_avoided': 'true',
          ..._bilibiliDmParams,
        },
        'B 站 UP 主投稿加载',
      );
      final list = data['list'];
      final vlist = list is Map ? list['vlist'] : null;
      if (vlist is! List || vlist.isEmpty) break;
      var added = 0;
      for (final item in vlist.whereType<Map>()) {
        final row = _bilibiliSpaceRow(
          Map<String, dynamic>.from(item),
          mid: mid,
          author: author,
        );
        final id = '${row['id']}';
        if (id.isNotEmpty && seen.add(id)) {
          rows.add(row);
          added++;
        }
      }
      final pageInfo = data['page'];
      final pageCount = int.tryParse(
            '${pageInfo is Map ? pageInfo['count'] : ''}',
          ) ??
          0;
      if (added == 0 || (pageCount > 0 && page >= pageCount)) break;
    }
    if (rows.isEmpty) throw Exception('该 UP 主没有可播放的投稿');
    return rows;
  }

  Future<BilibiliArtistProfile> _bilibiliHostProfile(
    PluginCatalogResult artist,
    String mid,
  ) async {
    final data = await _getBilibiliSpaceData(
      mid,
      '/x/web-interface/card',
      {'mid': mid},
      'B 站 UP 主资料加载',
    );
    final card = data['card'];
    final name = card is Map ? (card['name']?.toString().trim() ?? '') : '';
    final posts = int.tryParse('${data['archive_count']}') ??
        int.tryParse('${artist.rawData['worksNum']}');
    return (
      name: name.isEmpty ? artist.title : name,
      posts: posts,
      bio: card is Map ? (card['sign']?.toString().trim() ?? '') : '',
    );
  }

  /// UP 主的合集（season_id）与系列（series_id）。插件没有这层能力，
  /// 直连 polymer 的 seasons_series_list（实测免签名可用）。
  Future<List<BilibiliCollection>> _bilibiliHostCollections(
    String mid,
  ) async {
    final data = await _getBilibiliSpaceData(
      mid,
      '/x/polymer/web-space/seasons_series_list',
      {'mid': mid, 'page_num': '1', 'page_size': '20'},
      'B 站 UP 主合集加载',
    );
    final lists = data['items_lists'];
    if (lists is! Map) return const [];
    final result = <BilibiliCollection>[];
    void collect(Object? source, {required bool isSeries}) {
      if (source is! List) return;
      for (final entry in source.whereType<Map>()) {
        final meta = entry['meta'];
        if (meta is! Map) continue;
        final id = isSeries ? meta['series_id'] : meta['season_id'];
        final idText = id?.toString().trim() ?? '';
        if (idText.isEmpty) continue;
        result.add((
          id: idText,
          isSeries: isSeries,
          title: meta['title']?.toString() ?? '',
          cover: _normalizeImageUrl(meta['cover']?.toString() ?? ''),
          description: meta['description']?.toString() ?? '',
          count: int.tryParse('${meta['total']}'),
        ));
      }
    }

    collect(lists['seasons_list'], isSeries: false);
    collect(lists['series_list'], isSeries: true);
    return result;
  }

  Future<List<PluginSearchSong>> _bilibiliHostCollectionSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult artist,
    BilibiliCollection collection,
    String mid,
  ) async {
    final author = artist.title;
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (var page = 1; page <= 10; page++) {
      final data = await _getBilibiliSpaceData(
        mid,
        collection.isSeries
            ? '/x/series/archives'
            : '/x/polymer/web-space/seasons_archives_list',
        collection.isSeries
            ? {
                'mid': mid,
                'series_id': collection.id,
                'only_normal': 'true',
                'sort': 'desc',
                'pn': '$page',
                'ps': '30',
              }
            : {
                'mid': mid,
                'season_id': collection.id,
                'sort_reverse': 'false',
                'page_num': '$page',
                'page_size': '30',
              },
        'B 站合集内容加载',
      );
      final archives = data['archives'];
      if (archives is! List || archives.isEmpty) break;
      var added = 0;
      for (final item in archives.whereType<Map>()) {
        final row = _bilibiliSpaceRow(
          Map<String, dynamic>.from(item),
          mid: mid,
          author: author,
        );
        final id = '${row['id']}';
        if (id.isNotEmpty && seen.add(id)) {
          rows.add(row);
          added++;
        }
      }
      if (added == 0 || archives.length < 30) break;
    }
    if (rows.isEmpty) return const [];
    return rows
        .map((raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, {...raw})))
        .toList();
  }

  Future<BilibiliArtistProfile> getBilibiliArtistProfile(
    EnabledMusicPlugin plugin, PluginCatalogResult artist,
  ) async {
    final mid = _extractBilibiliMid(artist.rawData);
    try {
      final data = await _callBilibiliArtistPlugin(
        plugin, 'getArtistInfo', [_bilibiliPluginArtistItem(artist)],
      );
      if (data is! Map) throw Exception('插件返回的 UP 主资料格式无效');
      final profile = (
        name: (data['name'] ?? data['title'] ?? '').toString(),
        posts: int.tryParse('${data['worksNum']}'),
        bio: (data['description'] ?? data['sign'] ?? '').toString(),
      );
      if (profile.name.trim().isNotEmpty) return profile;
      throw Exception('插件返回的 UP 主资料缺少昵称');
    } catch (error) {
      if (!_isBilibiliPlugin(plugin) || mid.isEmpty) rethrow;
      // MusicFree bilibili 在用户搜索中返回简介和投稿数，没有单独的资料接口。
      final raw = artist.rawData;
      final posts = int.tryParse('${raw['worksNum'] ?? raw['videos']}');
      final bio = raw['description'] ?? raw['sign'] ?? raw['usign'];
      if (posts != null || bio != null) {
        return (name: artist.title, posts: posts, bio: bio?.toString() ?? '');
      }
      return await _bilibiliHostProfile(artist, mid);
    }
  }

  Future<List<BilibiliCollection>> getBilibiliArtistCollections(
    EnabledMusicPlugin plugin, PluginCatalogResult artist,
  ) async {
    final mid = _extractBilibiliMid(artist.rawData);
    try {
      final data = await _callBilibiliArtistPlugin(
        plugin, 'getArtistCollections', [_bilibiliPluginArtistItem(artist)],
      );
      final collections = <BilibiliCollection>[
        for (final row in _extractResultList(data))
          if (row['id']?.toString().isNotEmpty == true)
            (
              id: row['id'].toString(),
              isSeries: row['isSeries'] == true,
              title: row['title']?.toString() ?? '',
              cover: _normalizeImageUrl(row['artwork']?.toString() ?? ''),
              description: row['description']?.toString() ?? '',
              count: int.tryParse('${row['count']}'),
            ),
      ];
      if (collections.isNotEmpty) return collections;
      if (!_isBilibiliPlugin(plugin) || mid.isEmpty) return collections;
      return await _bilibiliHostCollections(mid);
    } catch (error) {
      if (!_isBilibiliPlugin(plugin) || mid.isEmpty) rethrow;
      return await _bilibiliHostCollections(mid);
    }
  }

  Future<List<PluginSearchSong>> getBilibiliCollectionSongs(
    EnabledMusicPlugin plugin, PluginCatalogResult artist, BilibiliCollection collection,
  ) async {
    final mid = _extractBilibiliMid(artist.rawData);
    try {
      final data = await _callBilibiliArtistPlugin(plugin, 'getCollectionWorks', [
        _bilibiliPluginArtistItem(artist),
        {'id': collection.id, 'isSeries': collection.isSeries, 'title': collection.title},
      ]);
      final songs = _extractResultList(data)
          .map((row) => _toSearchSong(plugin.id, _resetMediaItem(plugin, row)))
          .toList();
      if (songs.isNotEmpty) return songs;
      if (!_isBilibiliPlugin(plugin) || mid.isEmpty) return songs;
      return await _bilibiliHostCollectionSongs(plugin, artist, collection, mid);
    } catch (error) {
      if (!_isBilibiliPlugin(plugin) || mid.isEmpty) rethrow;
      return await _bilibiliHostCollectionSongs(plugin, artist, collection, mid);
    }
  }

  Future<List<Map<String, dynamic>>> _getBilibiliPluginPosts(
    EnabledMusicPlugin plugin, PluginCatalogResult artist,
  ) async {
    final rows = <String, Map<String, dynamic>>{};
    for (var page = 1; page <= 100; page++) {
      final Map batch;
      final bool isEnd;
      try {
        final result = await _callBilibiliArtistPlugin(
          plugin, 'getArtistWorks',
          [_bilibiliPluginArtistItem(artist), page, 'music'],
        );
        if (result is! Map) return await _bilibiliHostPostsFallback(plugin, artist);
        batch = result;
        isEnd = result['isEnd'] == true;
      } catch (error) {
        // 第一页就异常（精简版插件裸 buvid 打 arc/search 会被 -412 ban）时
        // 直接整段交给宿主直连，不要在后半页混用两套来源。
        if (page == 1 && plugin.path != builtInBilibiliPluginAsset) {
          return await _bilibiliHostPostsFallback(plugin, artist);
        }
        rethrow;
      }
      final list = _extractResultList(batch);
      final before = rows.length;
      for (final row in list) {
        final identity = row['aid'] ?? row['bvid'] ?? row['id'];
        if (identity != null) rows.putIfAbsent(identity.toString(), () => row);
      }
      if (isEnd) return rows.values.toList();
      if (list.isEmpty || rows.length == before) {
        if (page == 1) return await _bilibiliHostPostsFallback(plugin, artist);
        throw Exception('插件未能完成 B 站投稿分页，请使用新版哔哩哔哩Pro');
      }
    }
    throw Exception('插件未能完成 B 站投稿分页');
  }

  /// 插件投稿接口不可用时的宿主直连兜底；非 bilibili 插件维持原有报错。
  Future<List<Map<String, dynamic>>> _bilibiliHostPostsFallback(
    EnabledMusicPlugin plugin, PluginCatalogResult artist,
  ) async {
    if (plugin.path == builtInBilibiliPluginAsset) {
      throw Exception('自带哔哩哔哩音源暂时无法加载该 UP 主的公开投稿');
    }
    final mid = _extractBilibiliMid(artist.rawData);
    if (!_isBilibiliPlugin(plugin) || mid.isEmpty) {
      throw Exception('插件未能加载该 UP 主的投稿，请使用新版哔哩哔哩Pro');
    }
    return _bilibiliHostPosts(mid, artist.title);
  }

  Future<List<PluginSearchSong>> _getBilibiliArtistSongs(
    EnabledMusicPlugin plugin,
    PluginCatalogResult artist,
  ) async {
    final mid = _extractBilibiliMid(artist.rawData);
    final video = artist.rawData['bilibiliVideo'];
    final key = mid.isNotEmpty
        ? '${plugin.id}/$mid'
        : '${plugin.id}/${artist.id}/${video is Map ? video['bvid'] ?? video['aid'] ?? '' : ''}';
    final cached = _bilibiliArtistCache[key];
    final now = DateTime.now();
    var rows = cached?.rows;
    if (cached == null ||
        now.difference(cached.fetchedAt) >= const Duration(minutes: 5)) {
      final uid = key;
      try {
        rows = await _bilibiliArtistRequests.putIfAbsent(uid, () async {
          try {
            final posts = await _getBilibiliPluginPosts(plugin, artist);
            _bilibiliArtistCache.remove(uid);
            _bilibiliArtistCache[uid] = (fetchedAt: DateTime.now(), rows: posts);
            if (_bilibiliArtistCache.length > 16) {
              _bilibiliArtistCache.remove(_bilibiliArtistCache.keys.first);
            }
            return posts;
          } finally {
            _bilibiliArtistRequests.remove(uid);
          }
        });
      } catch (error) {
        if (cached == null ||
            now.difference(cached.fetchedAt) >= const Duration(hours: 24)) {
          final detail = _friendlyError(error.toString());
          throw Exception('B 站投稿暂时无法加载。$detail');
        }
      }
    }
    return rows!
        .map((raw) => _toSearchSong(plugin.id, _resetMediaItem(plugin, {...raw})))
        .toList();
  }

  static const _recognizedSongCacheKey = 'bilibiliRecognizedSongCacheV1';
  final _recognizedSongRequests = <String, Future<BilibiliRecognizedSong?>>{};

  Future<BilibiliRecognizedSong?> getBilibiliRecognizedSong(
    Map<String, dynamic> rawData, {
    String? path,
  }) {
    final identity = _extractBilibiliIdentity(rawData, path: path);
    final video = identity.bvid.isNotEmpty ? identity.bvid : identity.aid;
    if (video.isEmpty) return Future.value();
    final part = _nestedTrackNodes(rawData)
        .map((node) => int.tryParse('${node['page'] ?? ''}'))
        .whereType<int>()
        .firstOrNull;
    final key = '$video:${identity.cid}:${identity.cid.isEmpty ? part ?? 1 : ''}';
    return _recognizedSongRequests.putIfAbsent(key, () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        Map<String, dynamic> readCache() {
          try {
            final raw = jsonDecode(prefs.getString(_recognizedSongCacheKey) ?? '{}');
            return raw is Map ? Map<String, dynamic>.from(raw) : {};
          } catch (_) {
            return {};
          }
        }

        final cache = readCache();
        final entry = cache[key];
        if (entry is Map) {
          final title = entry['title'];
          if (title is String && title.isNotEmpty) {
            return BilibiliRecognizedSong(
              title: title,
              artist: entry['artist']?.toString() ?? '',
              coverUrl: entry['coverUrl']?.toString() ?? '',
            );
          }
          final checkedAt = entry['checkedAt'];
          if (checkedAt is int &&
              DateTime.now().millisecondsSinceEpoch - checkedAt <
                  const Duration(days: 1).inMilliseconds) {
            return null;
          }
        }

        final song = await _fetchBilibiliRecognizedSong(rawData, path: path);
        // 请求可能并发，写入前重取缓存，避免覆盖另一首歌刚完成的结果。
        final updated = readCache()..remove(key);
        updated[key] = {
          'checkedAt': DateTime.now().millisecondsSinceEpoch,
          if (song != null) ...{
            'title': song.title,
            'artist': song.artist,
            'coverUrl': song.coverUrl,
          },
        };
        while (updated.length > 150) {
          updated.remove(updated.keys.first);
        }
        await prefs.setString(_recognizedSongCacheKey, jsonEncode(updated));
        return song;
      } finally {
        _recognizedSongRequests.remove(key);
      }
    });
  }

  /// 读取对应分 P 的 B 站识曲标签，再查询音乐条目的公开元数据。
  Future<BilibiliRecognizedSong?> _fetchBilibiliRecognizedSong(
    Map<String, dynamic> rawData, {
    String? path,
  }) async {
    final identity = _extractBilibiliIdentity(rawData, path: path);
    final query = <String, String>{
      if (identity.bvid.isNotEmpty) 'bvid': identity.bvid
      else if (identity.aid.isNotEmpty) 'aid': identity.aid,
    };
    if (query.isEmpty) return null;
    final referer = identity.bvid.isNotEmpty ? identity.bvid : 'av${identity.aid}';
    final headers = {
      'User-Agent': _bilibiliSpaceUa,
      'Referer': 'https://www.bilibili.com/video/$referer/',
    };
    Future<http.Response> get(String endpoint, Map<String, String> params) async {
      final uri = Uri.https('api.bilibili.com', endpoint, params);
      try {
        return await _rawGet(
          uri,
          headers: headers,
          timeout: const Duration(seconds: 8),
        );
      } on TimeoutException {
        // 弱网下为同一个阶段补一次请求，不重跑已经成功的分 P 查询。
      } on http.ClientException {
        // 连接临时失败可以重试，明确的 HTTP 拒绝交给原有处理。
      } on SocketException {
        // 某些平台直接抛出 SocketException。
      }
      return _rawGet(
        uri,
        headers: headers,
        timeout: const Duration(seconds: 15),
      );
    }

    final positiveId = RegExp(r'^[1-9]\d*$');
    var cid = identity.cid;
    if (!positiveId.hasMatch(cid)) {
      final view = _parseBilibiliResponse(
        await get('/x/web-interface/view', query),
        'B 站分 P 查询',
      );
      cid = view['cid']?.toString() ?? '';
      final pages = view['pages'];
      final page = _nestedTrackNodes(rawData)
          .map((node) => int.tryParse('${node['page'] ?? ''}'))
          .whereType<int>()
          .firstOrNull;
      if (pages is List && pages.isNotEmpty) {
        if (page != null && page > 0) {
          if (page > pages.length) return null;
          final part = pages[page - 1];
          cid = part is Map ? part['cid']?.toString() ?? '' : '';
        } else if (!positiveId.hasMatch(cid)) {
          final part = pages.first;
          cid = part is Map ? part['cid']?.toString() ?? '' : '';
        }
      }
    }
    if (!positiveId.hasMatch(cid)) return null;

    final response = await get('/x/web-interface/view/detail/tag', {
      ...query,
      'cid': cid,
    });
    if (response.statusCode != 200) throw StateError('B 站识曲接口暂不可用');
    final tags = jsonDecode(utf8.decode(response.bodyBytes));
    if (tags is! Map || tags['code'] != 0 || tags['data'] is! List) {
      throw const FormatException('B 站识曲标签响应无效');
    }
    final musicId = (tags['data'] as List)
        .whereType<Map>()
        .where((tag) => tag['tag_type'] == 'bgm')
        .map((tag) => tag['music_id']?.toString() ?? '')
        .where(RegExp(r'^MA[0-9]+$').hasMatch)
        .firstOrNull;
    if (musicId == null) return null;

    final detail = _parseBilibiliResponse(
      await get('/x/copyright-music-publicity/bgm/detail', {'music_id': musicId}),
      'B 站识曲信息查询',
    );
    final title = detail['music_title']?.toString().trim() ?? '';
    if (title.isEmpty) return null;
    final artist = [
      detail['origin_artist'],
      detail['origin_artist_list'],
      if (detail['artists'] is List)
        (detail['artists'] as List)
            .whereType<Map>()
            .map((artist) => artist['name']?.toString().trim() ?? '')
            .where((name) => name.isNotEmpty)
            .join('、'),
    ].whereType<String>().map((name) => name.trim()).firstWhere(
      (name) => name.isNotEmpty,
      orElse: () => '',
    );
    final cover = _normalizeImageUrl(detail['mv_cover']?.toString() ?? '');
    final coverUri = Uri.tryParse(cover);
    return BilibiliRecognizedSong(
      title: title,
      artist: artist,
      coverUrl: coverUri != null &&
              (coverUri.scheme == 'https' || coverUri.scheme == 'http') &&
              coverUri.host.isNotEmpty
          ? coverUri.replace(scheme: 'https').toString()
          : '',
    );
  }

  Future<PluginVideoSource?> _resolveBilibiliVideoSource(
    Map<String, dynamic> rawData, {
    String? path,
    String? videoQuality,
  }) async {
    final identity = _extractBilibiliIdentity(rawData, path: path);
    if (identity.bvid.isEmpty && identity.aid.isEmpty) return null;
    final identityQuery = identity.bvid.isNotEmpty
        ? {'bvid': identity.bvid}
        : {'aid': identity.aid};
    final headers = const {
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
      'Referer': 'https://www.bilibili.com/',
      'Origin': 'https://www.bilibili.com',
    };

    var cid = identity.cid;
    if (cid.isEmpty) {
      final view = await _rawGet(
        Uri.https('api.bilibili.com', '/x/web-interface/view', identityQuery),
        headers: headers,
      );
      final data = _parseBilibiliResponse(view, 'Bilibili 视频信息解析');
      cid =
          (data['cid'] ??
                  (data['pages'] is List && data['pages'].isNotEmpty
                      ? data['pages'][0]['cid']
                      : null))
              ?.toString()
              .trim() ??
          '';
    }
    if (cid.isEmpty) throw Exception('Bilibili 视频信息中缺少 CID');

    final qn = _bilibiliQualityId(videoQuality);
    final query = <String, String>{
      ...identityQuery,
      'cid': cid,
      'qn': '$qn',
      'fnval': '16',
      'fourk': '1',
    };
    final play = await _rawGet(
      Uri.https('api.bilibili.com', '/x/player/playurl', query),
      headers: headers,
    );
    final data = _parseBilibiliResponse(play, 'Bilibili 视频流解析');
    final dash = data['dash'];
    final videos = dash is Map && dash['video'] is List
        ? (dash['video'] as List).whereType<Map>().toList()
        : const <Map>[];
    bool hasVideoUrl(Map? candidate) =>
        candidate?['baseUrl'] != null || candidate?['base_url'] != null;
    bool isAvc(Map? candidate) =>
        candidate?['codecs']?.toString().toLowerCase().startsWith('avc1') ==
        true;
    Map? selected;
    final target = qn;
    final sorted = [...videos]
      ..sort((left, right) {
        final codecOrder = (isAvc(right) ? 1 : 0).compareTo(
          isAvc(left) ? 1 : 0,
        );
        if (codecOrder != 0) return codecOrder;
        final leftId = (left['id'] as num?)?.toInt() ?? 0;
        final rightId = (right['id'] as num?)?.toInt() ?? 0;
        return rightId.compareTo(leftId);
      });
    selected = videos.cast<Map?>().firstWhere(
      (candidate) =>
          (candidate?['id'] as num?)?.toInt() == target &&
          hasVideoUrl(candidate),
      orElse: () => null,
    );
    selected ??= sorted.cast<Map?>().firstWhere(
      (candidate) =>
          ((candidate?['id'] as num?)?.toInt() ?? 0) <= target &&
          hasVideoUrl(candidate),
      orElse: () => null,
    );
    selected ??= sorted.isEmpty ? null : sorted.first;
    final direct =
        (selected?['baseUrl'] ??
                selected?['base_url'] ??
                (data['durl'] is List && (data['durl'] as List).isNotEmpty
                    ? (data['durl'] as List).first['url']
                    : null))
            ?.toString()
            .trim() ??
        '';
    if (!_isHttpUrl(direct)) return null;
    final backups = <String>[];
    final backup = selected?['backupUrl'] ?? selected?['backup_url'];
    if (backup is Iterable) {
      backups.addAll(
        backup
            .map((item) => item.toString().trim())
            .where((item) => _isHttpUrl(item)),
      );
    }
    // B 站画质 ID → 档位标签，供实际选中画质与可用档位列表展示。
    String? qualityLabel(Object? rawId) {
      final id = (rawId as num?)?.toInt();
      if (id == null) return null;
      const labels = <int, String>{
        16: '360P',
        32: '480P',
        64: '720P',
        74: '720P',
        80: '1080P',
        112: '1080P',
        116: '1080P',
        120: '4K',
        125: '4K',
        126: '4K',
        127: '4K',
      };
      return labels[id];
    }

    final selectedQuality = qualityLabel(selected?['id']);
    final availableQualities = <String>[];
    final acceptQuality = data['accept_quality'];
    if (acceptQuality is Iterable) {
      for (final rawId in acceptQuality) {
        final label = qualityLabel(rawId);
        if (label != null && !availableQualities.contains(label)) {
          availableQualities.add(label);
        }
      }
    }
    if (selectedQuality != null &&
        !availableQualities.contains(selectedQuality)) {
      availableQualities.insert(0, selectedQuality);
    }
    return PluginVideoSource(
      url: direct,
      backupUrls: backups,
      headers: headers,
      mimeType: selected?['mimeType']?.toString().trim().isNotEmpty == true
          ? selected!['mimeType'].toString().trim()
          : 'video/mp4',
      selectedQuality: selectedQuality,
      availableQualities: availableQualities,
    );
  }

  static Map<String, dynamic> _parseBilibiliResponse(
    http.Response response,
    String label,
  ) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('$label失败：HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(
      utf8.decode(response.bodyBytes, allowMalformed: true),
    );
    if (decoded is! Map || decoded['data'] is! Map) {
      throw Exception('$label返回了无效数据');
    }
    if (decoded['code'] is num && decoded['code'] != 0) {
      throw Exception(
        '$label失败${decoded['message'] == null ? '' : '：${decoded['message']}'}',
      );
    }
    return Map<String, dynamic>.from(decoded['data'] as Map);
  }

  static int _bilibiliQualityId(String? quality) {
    final text = quality?.trim().toUpperCase() ?? '';
    final match = RegExp(r'\d+').firstMatch(text);
    final parsed = int.tryParse(match?.group(0) ?? '');
    if (parsed == null) return 64;
    const allowed = {6, 16, 32, 64, 74, 80, 112, 116, 120, 125, 126, 127};
    if (allowed.contains(parsed)) return parsed;
    // 高度值归一：2160→4K(120)、1080→80、720→64、480→32、360→16。
    const heightToId = {
      240: 6,
      360: 16,
      480: 32,
      720: 64,
      1080: 80,
      1440: 112,
      2160: 120,
    };
    return heightToId[parsed] ?? 64;
  }

  static ({String bvid, String aid, String cid}) _extractBilibiliIdentity(
    Map<String, dynamic> raw, {
    String? path,
  }) {
    final values = <String>[];
    for (final node in _nestedTrackNodes(raw)) {
      for (final key in const ['bvid', 'bv', 'aid', 'id', 'videoId']) {
        final value = node[key]?.toString().trim() ?? '';
        if (value.isNotEmpty) values.add(value);
      }
    }
    if (path != null && path.trim().isNotEmpty) {
      values.add(Uri.decodeComponent(path.split('/').last));
    }
    final text = values.join(' ');
    final bvid =
        RegExp(
          r'BV[0-9A-Za-z]{10,}',
          caseSensitive: false,
        ).firstMatch(text)?.group(0) ??
        '';
    final aid =
        RegExp(
          r'(?:^|\W)av?(\d+)(?:\W|$)',
          caseSensitive: false,
        ).firstMatch(text)?.group(1) ??
        (bvid.isEmpty
            ? values.firstWhere(
                (value) => RegExp(r'^\d+$').hasMatch(value),
                orElse: () => '',
              )
            : '');
    var cid = '';
    for (final node in _nestedTrackNodes(raw)) {
      final value = node['cid']?.toString().trim() ?? '';
      if (value.isNotEmpty) {
        cid = value;
        break;
      }
    }
    return (bvid: bvid, aid: aid, cid: cid);
  }

  static String _extractLyrics(dynamic value) {
    if (value is String) {
      final text = value.trim();
      if (text.isEmpty || _isHttpUrl(text)) return '';
      if (text.startsWith('{') || text.startsWith('[')) {
        try {
          final nested = _extractLyrics(jsonDecode(text));
          if (nested.isNotEmpty) return nested;
        } catch (_) {
          // 字幕正文也可能以方括号开头，解析失败后仍按 LRC 返回。
        }
      }
      return text;
    }
    if (value is List) return _formatLyricLineList(value);
    if (value is! Map) return '';
    for (final key in const [
      // 逐字格式必须优先于普通 LRC，否则同一响应同时包含 lrc/yrc 时
      // 会提前返回逐行歌词，播放页永远拿不到 words 时间轴。
      'yrc',
      'qrc',
      'eslrc',
      'lxlyric',
      'lyric',
      'rawLrc',
      'rawLyric',
      'lrc',
      'lyrics',
      'originalLyric',
      'originalLyrics',
      'content',
    ]) {
      final lyric = value[key];
      if (lyric is String || lyric is Map || lyric is List) {
        final nested = _extractLyrics(lyric);
        if (nested.isNotEmpty) return nested;
      }
    }
    for (final key in const ['lrclist', 'lyricList', 'lines']) {
      final lines = _formatLyricLineList(value[key]);
      if (lines.isNotEmpty) return lines;
    }
    final data = value['data'];
    return data is Map || data is List ? _extractLyrics(data) : '';
  }

  static bool _hasWordTiming(String lyrics) {
    if (lyrics.isEmpty) return false;
    return RegExp(
          r'^\[\d+,\d+\].*\(-?\d+,-?\d+',
          multiLine: true,
        ).hasMatch(lyrics) ||
        RegExp(
          r'^\[\d+:\d{2}(?:\.\d+)?\].*<[^>]+>',
          multiLine: true,
        ).hasMatch(lyrics) ||
        RegExp(r'<tt[\s>]', caseSensitive: false).hasMatch(lyrics);
  }

  /// 识别「疑似密文」的歌词文本：部分 QQ 音源插件用 crypt:1 请求歌词，
  /// 接口返回的是未解密的十六进制密文（纯 [0-9a-f] 长串、无任何时间
  /// 标签），插件不解密直接透传。这种文本当作歌词会渲染成整屏乱码，
  /// 需要识别出来跳过，改走平台兜底拿真正的 LRC。正常纯文本歌词
  /// 一定含有十六进制之外的字符（汉字/标点/空格换行以外的字母），
  /// 不会被误伤。
  static bool _isLikelyEncryptedLyrics(String lyrics) {
    final text = lyrics.trim();
    if (text.length < 64) return false;
    // 含 LRC 时间标签或逐字格式的一定是正常歌词。
    if (RegExp(r'\[\d{1,3}:\d{1,2}(?:[.:]\d+)?\]').hasMatch(text) ||
        RegExp(r'^\[\d+,\d+\]', multiLine: true).hasMatch(text) ||
        _hasWordTiming(text)) {
      return false;
    }
    return RegExp(r'^[0-9a-fA-F\s]+$').hasMatch(text);
  }

  /// 翻译/罗马音轨道哨兵：Rust 解析器按此注释行把后续段落识别为独立
  /// 翻译/罗马音轨道。QRC/TTML 等增强主词候选胜出时，无哨兵直拼的
  /// 翻译行会被整体丢弃（real_wy_e2e_test 固化的根因）。
  static const String _kTrackTranslationSentinel = '<!--xym:track:translation-->';
  static const String _kTrackRomanizationSentinel = '<!--xym:track:romanization-->';

  /// 插件歌词响应还原为「主歌词 + 哨兵 + 翻译 + 哨兵 + 罗马音」的拼接
  /// 文本，与 buildLxLyricsRaw 的输出格式一致：Rust 解析器按时间戳与
  /// 哨兵行把翻译/罗马音合并进 displayLine 的对应字段。此前只取主歌词，
  /// MusicFree 插件（ILyricSource.rawLrc + translation，或 LX 风格的
  /// lyric + tlyric）返回的翻译被整段丢弃，表现为插件歌曲无翻译。
  static String _extractLyricsWithTranslation(dynamic value) {
    final main = _extractLyrics(value);
    if (main.isEmpty || value is! Map) return main;
    // 主歌词是密文（QQ crypt:1 等）。旧接口降级响应是「密文主词 + 明文
    // 翻译」（getLyricLegacy 的 trans 经 he.decode 已是明文），此前明文
    // 翻译被整段丢弃（表现：QQ L1/L2、baka 源外文歌无翻译）。现在逐轨道
    // 独立解密（解密器按行处理且保留明文行），再用哨兵显式分轨拼接——
    // 密文/明文混合与全密文都收敛到同一条明文哨兵链路，轨道边界不再靠
    // 时间戳猜测；个别轨道解密失败保留原文，不影响其余轨道。
    if (_isLikelyEncryptedLyrics(main)) {
      final translation = _extractTranslation(value);
      final romaji = _extractRomaji(value);
      final mainText = decryptQrcLyrics(main) ?? main;
      final transText = translation.isEmpty
          ? ''
          : (decryptQrcLyrics(translation) ?? translation);
      final romaText =
          romaji.isEmpty ? '' : (decryptQrcLyrics(romaji) ?? romaji);
      if (mainText == main && transText.isEmpty && romaText.isEmpty) {
        // 主词解密失败且无明文轨道：维持原密文透传（Rust 侧解密兜底）。
        return main;
      }
      return [
        mainText,
        if (transText.isNotEmpty) ...[
          _kTrackTranslationSentinel,
          transText,
        ],
        if (romaText.isNotEmpty) ...[
          _kTrackRomanizationSentinel,
          romaText,
        ],
      ].join('\n');
    }
    final translation = _extractTranslation(value);
    final romaji = _extractRomaji(value);
    if (translation.isEmpty && romaji.isEmpty) return main;
    return [
      main,
      if (translation.isNotEmpty) ...[
        _kTrackTranslationSentinel,
        translation,
      ],
      if (romaji.isNotEmpty) ...[
        _kTrackRomanizationSentinel,
        romaji,
      ],
    ].join('\n');
  }

  static String _extractTranslation(dynamic value) {
    if (value is! Map) return '';
    for (final key in const [
      'tlyric',
      'tLyric',
      'translation',
      'translatedLyric',
      'transLyric',
    ]) {
      final text = _plainLyricText(value[key]);
      if (text.isNotEmpty) return text;
    }
    final data = value['data'];
    return data is Map ? _extractTranslation(data) : '';
  }

  static String _extractRomaji(dynamic value) {
    if (value is! Map) return '';
    for (final key in const [
      'rlyric',
      'rLyric',
      'roman',
      'romalrc',
      'romanization',
    ]) {
      final text = _plainLyricText(value[key]);
      if (text.isNotEmpty) return text;
    }
    final data = value['data'];
    return data is Map ? _extractRomaji(data) : '';
  }

  /// 歌词字段值可能是纯文本，也可能是网易风格的 `{ lyric: "..." }`
  /// 嵌套结构。
  static String _plainLyricText(dynamic value) {
    if (value is String) return value.trim();
    if (value is Map) {
      for (final key in const ['lyric', 'lrc', 'text', 'content']) {
        final nested = value[key];
        if (nested is String && nested.trim().isNotEmpty) {
          return nested.trim();
        }
      }
    }
    return '';
  }

  static String _extractLyricsUrl(dynamic value) {
    if (value is String) {
      final url = value.trim();
      return _isHttpUrl(url) ? url : '';
    }
    if (value is! Map) return '';
    for (final key in const [
      'lyricUrl',
      'lyric_url',
      'lyricsUrl',
      'lyrics_url',
      'lrcUrl',
      'lrc_url',
    ]) {
      final url = value[key]?.toString().trim() ?? '';
      if (_isHttpUrl(url)) return url;
    }
    for (final key in const ['lyric', 'lyrics', 'lrc', 'rawLrc', 'data']) {
      final nested = value[key];
      if (nested is String && _isHttpUrl(nested.trim())) {
        return nested.trim();
      }
      if (nested is Map) {
        final direct = nested['url']?.toString().trim() ?? '';
        if (_isHttpUrl(direct)) return direct;
        final url = _extractLyricsUrl(nested);
        if (url.isNotEmpty) return url;
      }
    }
    return '';
  }

  static String _formatLyricLineList(dynamic value) {
    if (value is! List) return '';
    final result = <String>[];
    for (final entry in value.whereType<Map>()) {
      final text =
          (entry['lineLyric'] ??
                  entry['text'] ??
                  entry['words'] ??
                  entry['lyric'] ??
                  entry['content'])
              ?.toString()
              .trim();
      if (text == null || text.isEmpty) continue;
      final rawTime =
          entry['time'] ??
          entry['timestamp'] ??
          entry['startTime'] ??
          entry['start'];
      final seconds = rawTime is num
          ? rawTime.toDouble()
          : double.tryParse(rawTime?.toString() ?? '');
      if (seconds == null) continue;
      final normalizedSeconds = seconds > 10000 ? seconds / 1000 : seconds;
      final minutes = normalizedSeconds ~/ 60;
      final wholeSeconds = normalizedSeconds.floor() % 60;
      final centiseconds = ((normalizedSeconds % 1) * 100).floor();
      result.add(
        '[${minutes.toString().padLeft(2, '0')}:'
        '${wholeSeconds.toString().padLeft(2, '0')}.'
        '${centiseconds.toString().padLeft(2, '0')}]$text',
      );
    }
    return result.join('\n');
  }

  static PluginMediaSource? _extractDirectUrl(Map<String, dynamic> raw) {
    for (final key in const ['url', 'playUrl', 'play_url', 'src']) {
      final value = raw[key]?.toString().trim() ?? '';
      if (_isHttpUrl(value)) {
        return PluginMediaSource(url: _normalizeMediaUrl(value));
      }
    }
    final qualities = raw['qualities'];
    if (qualities is Map) {
      for (final value in qualities.values) {
        if (value is Map) {
          final url = value['url']?.toString().trim() ?? '';
          if (_isHttpUrl(url)) {
            return PluginMediaSource(url: _normalizeMediaUrl(url));
          }
        }
      }
    }
    return null;
  }

  static bool _isHttpUrl(String value) =>
      value.startsWith('https://') || value.startsWith('http://');

  /// 部分音源服务仍返回酷我 CDN 的明文地址。Android 新版播放器和部分
  /// ROM 会在播放器层拒绝这类地址，即使应用已允许明文请求，最终表现为
  /// 一直加载。该 CDN 同时提供 HTTPS，优先升级到 HTTPS；其他域名保留
  /// 原地址，避免破坏只支持 HTTP 的插件音源。
  static String _normalizeMediaUrl(String value) {
    final normalized = value.trim();
    final uri = Uri.tryParse(normalized);
    final host = uri?.host.toLowerCase() ?? '';
    if (uri?.scheme.toLowerCase() == 'http' &&
        (host == 'car-bj.kuwo.cn' || host.endsWith('.kuwo.cn'))) {
      return uri!.replace(scheme: 'https').toString();
    }
    return normalized;
  }

  /// 封面地址规范化：酷狗等音源仍返回 http:// 封面（imge.kugou.com 已
  /// 支持 HTTPS），统一升级到 HTTPS；本机地址保留原协议。写入 rawData
  /// 的同时也会随收藏/歌单持久化，避免旧数据反复出现失效的明文地址。
  static String _normalizeImageUrl(String value) {
    // MusicFree bilibili 给协议相对的 UP 主头像又拼接了 https://。
    var normalized = value.trim().replaceFirst(
      RegExp(r'^https:/{3,}'),
      'https://',
    );
    if (normalized.startsWith('//')) normalized = 'https:$normalized';
    final uri = Uri.tryParse(normalized);
    final host = uri?.host.toLowerCase() ?? '';
    final isLocalHost =
        host == 'localhost' || host == '127.0.0.1' || host == '[::1]';
    // http→https 升级排除酷我图片 CDN（kwcdn.kuwo.cn）：该域不提供
    // 可信 HTTPS（证书链不可信，TLS 握手直接失败），官方端也走明文
    // http 下发。此前无差别升级导致酷我榜单/搜索/歌手封面在 app 内
    // 全部加载失败显示占位（接口层拿到的 URL 一切正常，属加载层必挂）。
    // app 的 AndroidManifest 已配置 cleartextTrafficPermitted，明文
    // 图片可正常加载。
    const keepPlainHttpHosts = ['kwcdn.kuwo.cn'];
    final keepPlain =
        keepPlainHttpHosts.any((suffix) => host.endsWith(suffix));
    if (normalized.startsWith('http://') && !isLocalHost && !keepPlain) {
      normalized = 'https://${normalized.substring(7)}';
    }
    if (!_isHttpUrl(normalized)) return '';
    normalized = _stripBilibiliImageTransform(normalized);
    return _withNeteaseCoverScale(normalized);
  }

  /// Bilibili 图床（hdslb.com/biliimg.com）会在 /bfs/ 路径尾部追加
  /// `@320w_180h_1c.avif` 之类的缩放后缀，部分接口的 UP 主头像、视频
  /// 封面默认返回 .avif 缩略图。Flutter 图片解码器不支持 AVIF（部分
  /// Android ROM 也缺），这类地址直接解码失败显示占位图。B站插件本想
  /// 剥离该后缀，但其 `stripBilibiliImageTransform` 依赖 quickjs 环境
  /// 不存在的 `URL` 类而静默失效；宿主统一用字符串操作剥离，让所有
  /// 插件的 B站图片地址还原成原图。
  static String _stripBilibiliImageTransform(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return url;
    final host = uri.host.toLowerCase();
    final isBiliCdn =
        host == 'hdslb.com' ||
        host.endsWith('.hdslb.com') ||
        host == 'biliimg.com' ||
        host.endsWith('.biliimg.com');
    if (!isBiliCdn) return url;
    final path = uri.path;
    if (!path.contains('/bfs/')) return url;
    final atIndex = path.lastIndexOf('@');
    if (atIndex <= 0) return url;
    if (path.substring(atIndex + 1).contains('/')) return url;
    return uri.replace(path: path.substring(0, atIndex)).toString();
  }

  /// 与 cover_image.dart 的 normalizeCoverImageUrl 一致：网易云 CDN 封面
  /// 统一追加官方缩放参数，避免大原图超过 Rust 图片代理 5MB 上限。
  static String _withNeteaseCoverScale(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final host = uri.host.toLowerCase();
    if (host != 'music.126.net' && !host.endsWith('.music.126.net')) {
      return url;
    }
    if (uri.queryParameters.containsKey('param')) return url;
    final merged = <String, String>{...uri.queryParameters, 'param': '800y800'};
    return uri.replace(queryParameters: merged).toString();
  }

  static List<Map<String, dynamic>> _extractResultList(dynamic value) {
    if (value is List) {
      return value.whereType<Map>().map(Map<String, dynamic>.from).toList();
    }
    if (value is! Map) return const [];
    for (final key in const [
      'artistList',
      'artistlist',
      'artists',
      'artistResults',
      'albumList',
      'albumlist',
      'albums',
      'albumResults',
      'artistResult',
      'albumResult',
      // Bilibili 用户搜索接口返回 data.result；部分插件直接暴露
      // userList/users，不能只依赖 MusicFree 的 musicList 字段。
      'result',
      'userList',
      'userlist',
      'users',
      'userResults',
      'userResult',
      'resultList',
      'musicList',
      'musiclist',
      'songList',
      'songlist',
      'song_list',
      'songs',
      'tracks',
      'dataList',
      'list',
      'items',
      'data',
      'resData',
      'sheetList',
      'sheetlist',
      'playlists',
      'playlist',
    ]) {
      final nested = value[key];
      final result = _extractResultList(nested);
      if (result.isNotEmpty) return result;
    }
    return const [];
  }

  static PluginSearchSong _toSearchSong(
    String pluginId,
    Map<String, dynamic> raw,
  ) {
    String valueText(dynamic value) {
      if (value == null) return '';
      if (value is String) {
        return value.replaceAll(RegExp(r'<[^>]*>'), '').trim();
      }
      if (value is num || value is bool) return value.toString();
      if (value is List) {
        return value.map(valueText).where((item) => item.isNotEmpty).join('/');
      }
      if (value is Map) {
        for (final key in const [
          'name',
          'title',
          'value',
          'artist',
          'singer',
          'author',
        ]) {
          final nested = valueText(value[key]);
          if (nested.isNotEmpty) return nested;
        }
      }
      return '';
    }

    String text(List<String> keys) {
      for (final key in keys) {
        final value = valueText(raw[key]);
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    final artist = text(const [
      'artist',
      'singer',
      'author',
      'artists',
      'ar',
      'singerList',
      'artistList',
    ]);
    final album = text(const [
      'albumName',
      'album_name',
      'albumname',
      'albumTitle',
      'album',
      'al',
    ]);
    var id = text(const ['id', 'songId', 'musicId', 'mid']);
    if (id.isEmpty) id = _extractTrackId(raw);
    return PluginSearchSong(
      pluginId: pluginId,
      id: id.isEmpty ? raw.hashCode.toString() : id,
      title: text(const ['title', 'name', 'songname', 'songName']),
      artist: artist,
      album: album,
      durationMs: _parseDuration(raw),
      coverUrl: _extractCover(raw),
      rawData: raw,
      platform: _extractSubPlatform(raw),
    );
  }

  /// 提取「单插件多平台」源的子平台展示名：洛雪（lx.source 短码）与
  /// animemusic 后端（animeSrc/_src/_source 短码）。MusicFree 系的
  /// platform 字段已被 _resetMediaItem 覆盖为插件名（冗余），不提取。
  static String _extractSubPlatform(Map<String, dynamic> raw) {
    final lx = raw['lx'];
    if (lx is Map) {
      final code = lx['source']?.toString().trim() ?? '';
      if (code.isNotEmpty) return _platformCodeLabel(code);
    }
    final code = _toAnimemusicPlatformCode(
      (raw['animeSrc'] ?? raw['_src'] ?? raw['_source'] ?? '').toString(),
    );
    return code.isEmpty ? '' : _platformCodeLabel(code);
  }

  /// 平台短码 → 展示名（与洛雪音源命名一致，含 animemusic 的扩展平台）。
  static String _platformCodeLabel(String code) => switch (code) {
    'wy' => '网易云',
    'tx' => 'QQ音乐',
    'kw' => '酷我',
    'kg' => '酷狗',
    'mg' => '咪咕',
    'qs' => '汽水',
    'jo' => 'JOOX',
    // 订阅源（lx-cit / ceru）里 bili 就是平台代号，B 站原生接口侧写作
    // bilibili，两个都映射到同一展示名，避免搜索结果里露出原始代号
    'bili' => 'B站',
    'bilibili' => 'B站',
    _ => code.toUpperCase(),
  };

  static int _parseDuration(Map<String, dynamic> raw) {
    for (final key in const [
      'duration',
      'interval',
      'dt',
      'time',
      'length',
      'timelength',
      'songTime',
    ]) {
      final value = raw[key];
      if (value is num && value > 0) {
        // 听书章节可达 30+ 分钟（1800 秒），阈值取 10000：秒值
        // （16 分钟内）按秒换算，毫秒值（10 秒以上）保持原样。
        return value > 10000 ? value.floor() : (value * 1000).floor();
      }
      if (value is String && value.contains(':')) {
        final parts = value.split(':').map(int.tryParse).toList();
        if (parts.every((item) => item != null)) {
          var seconds = 0;
          for (final part in parts) {
            seconds = seconds * 60 + part!;
          }
          return seconds * 1000;
        }
      }
      final number = value is String ? double.tryParse(value) : null;
      if (number != null && number > 0) {
        return number > 10000 ? number.floor() : (number * 1000).floor();
      }
    }
    return 0;
  }

  static String _extractCover(Map<String, dynamic> raw) {
    for (final node in _nestedTrackNodes(raw)) {
      final cover = _extractCoverFromNode(node);
      if (cover.isNotEmpty) return cover;
    }
    return '';
  }

  /// 仅供回归测试验证封面提取（picId 兜底生成的 URL 含 param 缩放）。
  @visibleForTesting
  static String extractCoverForTest(Map<String, dynamic> raw) =>
      _extractCover(raw);

  /// 提取歌手/作者头像，对齐弦予 _extractAvatar 的候选键序。
  /// 网易云 weapi/search type=100 返回的歌手对象主头像字段为 img1v1Url，
  /// 与歌曲封面的 artwork/cover 等键不同，需独立优先遍历头像键；
  /// 全部未命中时回退通用封面提取（_extractCover，含嵌套与 picId 兜底）。
  static String _extractAvatar(Map<String, dynamic> raw) {
    for (final node in _nestedTrackNodes(raw)) {
      for (final key in const [
        'avatarUrl',
        'avatar',
        'avatar_url',
        'picUrl',
        'pic_url',
        'pic',
        'img1v1Url',
        'headUrl',
        'face',
        'artistPic',
        'coverUrl',
        'img',
        // Bilibili 用户搜索结果常用 upic/face。
        'upic',
        'userFace',
        'user_face',
      ]) {
        final value = node[key];
        if (value is String) {
          final normalized = _normalizeImageUrl(value);
          if (normalized.isEmpty) continue;
          if (_isNeteaseDefaultAvatar(normalized)) continue;
          return normalized;
        }
      }
    }
    return _extractCover(raw);
  }

  /// 仅供回归测试验证歌手头像提取。
  @visibleForTesting
  static String extractAvatarForTest(Map<String, dynamic> raw) =>
      _extractAvatar(raw);

  static String _extractCoverFromNode(Map<String, dynamic> node) {
    for (final key in const [
      'artwork',
      'cover',
      'coverImg',
      'coverUrl',
      'cover_url',
      'coverImgUrl',
      'picUrl',
      'picurl',
      'pic_url',
      'pic',
      'img',
      'imgUrl',
      'imgurl',
      'albumPic',
      'picture',
      'blurPicUrl',
      'avatar',
      'avatarUrl',
      'avatar_url',
      // 网易云歌手搜索主头像字段（weapi/search type=100 返回 img1v1Url），
      // 对齐弦予 _extractAvatar 候选键，避免漏取歌手头像。
      'img1v1Url',
      'artistPic',
      // Bilibili 用户搜索结果常用 upic/face。
      'upic',
      'face',
      'userFace',
      'user_face',
      'headUrl',
      'head_url',
    ]) {
      final value = node[key];
      if (value is String) {
        final normalized = _normalizeImageUrl(value);
        if (normalized.isEmpty) continue;
        // 网易云默认头像占位图（5639395138885805 token / default）不是
        // 有效封面，跳过并继续尝试 picUrl/pic/picId_str 等后续候选，
        // 避免歌手搜索结果把默认灰色人像当成真实头像。
        if (_isNeteaseDefaultAvatar(normalized)) continue;
        return normalized;
      }
    }

    // 网易云 weapi/search 经常只返回 picId_str，由其生成与
    // 电脑端相同的官方 CDN 地址，无需再为每首歌请求详情。
    final picId = _extractReliableNeteasePicId(node);
    if (picId != null) {
      return _neteasePicIdToUrl(picId);
    }
    return '';
  }

  /// 判断是否为网易云默认头像占位图 URL。
  /// 网易云无头像用户会返回带固定 token 5639395138885805 或含 default
  /// 的 CDN 地址（通常形如 …/5639395138885805.jpg 或 …/default.jpg），
  /// 仅对 music.126.net 域名生效，避免误伤其它图床。
  static bool _isNeteaseDefaultAvatar(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host != 'music.126.net' && !host.endsWith('.music.126.net')) {
      return false;
    }
    final lower = url.toLowerCase();
    return lower.contains('5639395138885805') || lower.contains('default');
  }

  /// 按电脑端的字段范围遍历插件数据。限制三层嵌套并做身份去重，
  /// 避免异常插件返回循环对象时无限递归。
  static List<Map<String, dynamic>> _nestedTrackNodes(
    Map<String, dynamic> root,
  ) {
    const nestedKeys = [
      'rawData',
      'raw',
      'song',
      'data',
      'music',
      'musicInfo',
      'detail',
      'album',
      'al',
    ];
    final result = <Map<String, dynamic>>[];
    final seen = <Map>{};
    var level = <Map>[root];
    for (var depth = 0; depth < 4 && level.isNotEmpty; depth++) {
      final next = <Map>[];
      for (final value in level) {
        if (!seen.add(value)) continue;
        final node = Map<String, dynamic>.from(value);
        result.add(node);
        for (final key in nestedKeys) {
          final child = value[key];
          if (child is Map) next.add(child);
        }
      }
      level = next;
    }
    return result;
  }

  static String? _extractReliableNeteasePicId(Map<String, dynamic> node) {
    for (final key in const ['picId_str', 'pic_str', 'picId', 'pic']) {
      final value = node[key];
      if (value is String) {
        final id = value.trim();
        if (id != '0' && RegExp(r'^\d+$').hasMatch(id)) return id;
      }
      // JS Number 超过 2^53-1 时已经丢失精度，不能用错误的 ID
      // 生成看似正常但实际 404 的封面地址。
      if (value is int && value > 0 && value <= 9007199254740991) {
        return value.toString();
      }
    }
    return null;
  }

  static String _neteasePicIdToUrl(String picId) {
    const magic = '3go8&\$8*3*3h0k(2)2';
    final bytes = <int>[
      for (var index = 0; index < picId.length; index++)
        picId.codeUnitAt(index) ^ magic.codeUnitAt(index % magic.length),
    ];
    final encrypted = base64UrlEncode(md5.convert(bytes).bytes);
    // param 缩放避免大原图超过 Rust 图片代理 5MB 上限（见 cover_image.dart）。
    return 'https://p1.music.126.net/$encrypted/$picId.jpg?param=800y800';
  }

  static dynamic _decodeResult(String input) {
    dynamic value = input;
    for (var i = 0; i < 3 && value is String; i++) {
      try {
        value = jsonDecode(value);
      } catch (_) {
        break;
      }
    }
    return value;
  }

  static String _friendlyError(String message) {
    return message
        .replaceFirst(RegExp(r'^Exception:\s*'), '')
        .replaceAll('TypeError: ', '')
        .trim();
  }

  /// 在给定服务实例上执行一次插件操作：一次性冷启动执行器与常驻
  /// 工作 isolate 共用这段分发逻辑。
  static Future<dynamic> _executePluginOperation(
    PluginRuntimeService service,
    EnabledMusicPlugin plugin,
    String operation,
    dynamic payload,
  ) async {
    dynamic data;
    switch (operation) {
      case 'search':
        {
          final searchPayload = payload is Map
              ? Map<String, dynamic>.from(payload)
              : <String, dynamic>{'keyword': payload?.toString() ?? ''};
          data = await service._callOnCurrentIsolate(plugin, 'search', [
            searchPayload['keyword']?.toString() ?? '',
            1,
            searchPayload['type']?.toString() ?? 'music',
          ]);
          break;
        }
      case 'bilibiliArtistCatalog':
        if (payload is! Map ||
            !const {'getArtistInfo', 'getArtistWorks', 'getArtistCollections', 'getCollectionWorks'}
                .contains(payload['method']) ||
            payload['args'] is! List) {
          throw Exception('插件作者详情参数无效');
        }
        data = await service._callOnCurrentIsolate(
          plugin, payload['method'] as String, List<dynamic>.from(payload['args'] as List),
          timeout: const Duration(seconds: 100),
        );
        break;
      case 'getArtistWorks':
        {
          if (payload is! Map || payload['rawData'] is! Map) {
            throw Exception('歌手信息格式无效');
          }
          final payloadMap = Map<String, dynamic>.from(payload);
          data = await service._callOnCurrentIsolate(plugin, 'getArtistWorks', [
            Map<String, dynamic>.from(payloadMap['rawData'] as Map),
            (payloadMap['page'] as num?)?.toInt() ?? 1,
            payloadMap['type']?.toString() ?? 'music',
          ]);
          break;
        }
      case 'getAlbumInfo':
        {
          if (payload is! Map || payload['rawData'] is! Map) {
            throw Exception('专辑信息格式无效');
          }
          final payloadMap = Map<String, dynamic>.from(payload);
          data = await service._callOnCurrentIsolate(plugin, 'getAlbumInfo', [
            Map<String, dynamic>.from(payloadMap['rawData'] as Map),
            (payloadMap['page'] as num?)?.toInt() ?? 1,
          ]);
          break;
        }
      case 'getTopLists':
        data = await service._callOnCurrentIsolate(plugin, 'getTopLists', []);
        break;
      case 'resolveMediaSource':
        if (payload is! Map) throw Exception('歌曲信息格式无效');
        final wrappedRawData = payload['rawData'];
        final rawData = wrappedRawData is Map
            ? Map<String, dynamic>.from(wrappedRawData)
            : Map<String, dynamic>.from(payload);
        final preferredQuality = wrappedRawData is Map
            ? payload['preferredQuality']?.toString()
            : null;
        final source = await service._resolveMediaSourceOnCurrentIsolate(
          plugin,
          rawData,
          preferredQuality: preferredQuality,
        );
        data = {
          'url': source.url,
          'headers': source.headers,
          'lyrics': source.lyrics,
          // ekey 必须随结果跨 isolate 回传：QQ L1/L2 插件返回 *.mflac
          // 加密流时，代理层靠它做 QMC 逐块解密（此前仅序列化
          // url/headers/lyrics，真机上 ekey 恒为 null → Source error）。
          'ekey': source.ekey,
          // cek 同理：v2 加密源（CENC/m4a 系）的密钥若不回传，主 isolate
          // 侧的 PluginMediaSource 会重建为 null，播放层永远拿不到。
          'cek': source.cek,
        };
        break;
      case 'probeMediaSource':
        if (payload is! Map || payload['rawData'] is! Map) {
          throw Exception('歌曲信息格式无效');
        }
        final payloadMap = Map<String, dynamic>.from(payload);
        final rawData = Map<String, dynamic>.from(payloadMap['rawData'] as Map);
        final quality = payloadMap['quality']?.toString() ?? '';
        final response = await service._callOnCurrentIsolate(
          plugin,
          'getMediaSource',
          [rawData, quality],
        );
        data = PluginRuntimeService._toMediaSource(response) != null;
        break;
      case 'discoverQualities':
        if (payload is! Map || payload['rawData'] is! Map) {
          throw Exception('歌曲信息格式无效');
        }
        final payloadMap = Map<String, dynamic>.from(payload);
        final rawData = Map<String, dynamic>.from(payloadMap['rawData'] as Map);
        final values = payloadMap['qualities'] is List
            ? (payloadMap['qualities'] as List)
                  .map((value) => value.toString())
                  .where((value) => value.trim().isNotEmpty)
                  .toList()
            : const <String>[];
        final supported = <String>[];
        for (final quality in values) {
          try {
            final response = await service
                ._callOnCurrentIsolate(plugin, 'getMediaSource', [
                  rawData,
                  quality,
                ])
                .timeout(const Duration(seconds: 4));
            if (PluginRuntimeService._toMediaSource(response) != null) {
              supported.add(quality);
            }
          } catch (_) {
            // 该档位不可用，继续探测其余档位。
          }
        }
        data = supported;
        break;
      case 'resolveVideoSource':
        if (payload is! Map || payload['rawData'] is! Map) {
          throw Exception('视频歌曲信息格式无效');
        }
        final payloadMap = Map<String, dynamic>.from(payload);
        final rawData = Map<String, dynamic>.from(payloadMap['rawData'] as Map);
        final source = await service._resolveVideoSourceOnCurrentIsolate(
          plugin,
          rawData,
          videoQuality: payloadMap['videoQuality']?.toString(),
        );
        if (source == null) throw Exception('插件没有返回视频地址');
        data = {
          'url': source.url,
          'backupUrls': source.backupUrls,
          'headers': source.headers,
          'mimeType': source.mimeType,
          if (source.selectedQuality != null)
            'videoQuality': source.selectedQuality,
          'availableVideoQualities': source.availableQualities,
        };
        break;
      case 'resolveMvSource':
        if (payload is! Map || payload['rawData'] is! Map) {
          throw Exception('MV 歌曲信息格式无效');
        }
        final payloadMap = Map<String, dynamic>.from(payload);
        final rawData = Map<String, dynamic>.from(payloadMap['rawData'] as Map);
        final source = await service._resolveMvSourceOnCurrentIsolate(
          plugin,
          rawData,
          videoQuality: payloadMap['videoQuality']?.toString(),
        );
        if (source == null) throw Exception('插件没有返回 MV 地址');
        data = {
          'url': source.url,
          'backupUrls': source.backupUrls,
          'headers': source.headers,
          'mimeType': source.mimeType,
          if (source.selectedQuality != null)
            'videoQuality': source.selectedQuality,
          'availableVideoQualities': source.availableQualities,
        };
        break;
      case 'getLyrics':
        if (payload is! Map) throw Exception('歌曲信息格式无效');
        data = await service._getLyricsOnCurrentIsolate(
          plugin,
          Map<String, dynamic>.from(payload),
        );
        break;
      case 'getMusicComments':
        if (payload is! Map || payload['musicItem'] is! Map) {
          throw Exception('歌曲信息格式无效');
        }
        final payloadMap = Map<String, dynamic>.from(payload);
        final args = <dynamic>[
          Map<String, dynamic>.from(payloadMap['musicItem'] as Map),
          payloadMap['page'] is num
              ? (payloadMap['page'] as num).toInt()
              : 1,
        ];
        final options = payloadMap['options'];
        if (options is Map) {
          args.add(Map<String, dynamic>.from(options));
        }
        data = await service._callOnCurrentIsolate(
          plugin,
          'getMusicComments',
          args,
        );
        break;
      case 'getDailyRecommendations':
        data = await service._callOnCurrentIsolate(
          plugin,
          'getDailyRecommendations',
          [],
        );
        break;
      case 'importPlaylist':
        data = await service._importPlaylistOnCurrentIsolate(
          plugin,
          payload?.toString().trim() ?? '',
        );
        break;
      default:
        throw Exception('不支持的插件后台操作：$operation');
    }
    return data;
  }

  void dispose() {
    _disposeRequested = true;
    _pluginWorker?.kill();
    if (_activeRuntimeOperations > 0) return;
    _disposeNow();
  }

  void _disposeNow() {
    _runtime?.dispose();
    _runtime = null;
    _initializing = null;
    _disposeRequested = false;
    _loaded.clear();
    _loadedLx.clear();
    // 运行时回收后 inited 声明失效，下次搜索重新探测。
    _lxRuntimeDeclared.clear();
    _lxRuntimeDeclaredProbed.clear();
    _loadedV2.clear();
    _loadTasks.clear();
    _lxCallQueue.clear();
    _pluginSourceTasks.clear();
    _neteaseTrackMetaCache.clear();
    _qualityDiscoveryCache.clear();
    _qualityDiscoveryDone.clear();
    _mediaSourceCache.clear();
    _lxConnectivityFailures.clear();
    _lxCircuitCooldownUntil.clear();
    _lxAuthCooldownUntil.clear();
  }

  /// 【P1-2】解析连续失败后的运行时回收：销毁 QuickJS 运行时并清空
  /// 「运行时派生」状态（已加载插件、音质探测结果、解析失败账本），下次
  /// 解析按需重新初始化。与 [dispose] 的区别：保留服务实例与已解析直链
  /// 缓存 `_mediaSourceCache`，只回收 JS 引擎及其派生内存。
  /// 有其它运行时调用在飞时不回收（避免销毁正在使用的引擎），留待下次触发。
  void _recycleRuntimeForMemory() {
    if (_activeRuntimeOperations > 0) {
      AppLogStore.instance.add(
        '[播放链路] 运行时繁忙，跳过本次运行时回收',
        level: AppLogLevel.info,
      );
      return;
    }
    _pluginWorker?.kill();
    _pluginWorker = null;
    _pluginWorkerTask = null;
    _runtime?.dispose();
    _runtime = null;
    _initializing = null;
    _loaded.clear();
    _loadedLx.clear();
    // 运行时回收后 inited 声明失效，下次搜索重新探测。
    _lxRuntimeDeclared.clear();
    _lxRuntimeDeclaredProbed.clear();
    _loadedV2.clear();
    _loadTasks.clear();
    _lxCallQueue.clear();
    _pluginSourceTasks.clear();
    _pluginSourceSyncedToWorker.clear();
    _qualityDiscoveryCache.clear();
    _qualityDiscoveryDone.clear();
    _sourceFailureCounts.clear();
    _sourceFailureFirstAt.clear();
    _sourcePermanentFailures.clear();
  }

  /// 预热插件运行时：冷启动要创建 QuickJS 引擎并 evaluate 约 800KB 的
  /// 运行时 JS（assets/plugin_runtime.js），若发生在用户第一次点歌的
  /// 解析路径上，会叠加数秒起播延迟；提前到启动空闲期完成，首次解析
  /// 只剩纯网络时间。失败静默：首次使用时还会按原路径重试。
  ///
  /// 必须同时预热「常驻插件工作 isolate」：非 LX 插件的搜索与音源解析
  /// 全部丢进 worker 执行，而 worker 有自己独立的 QuickJS 实例与三份
  /// 引导 JS（plugin_runtime.js / lx_plugin_runtime.js /
  /// baka_v2_adapter.js），且是惰性初始化的——只预热主 isolate 的话，
  /// 冷启动后第一首没缓存的歌仍要在 worker 里现付一次完整的 evaluate，
  /// 表现为「明明点播前等了很久，第一次起播照样转圈」。
  Future<void> warmupRuntime() async {
    final stopwatch = Stopwatch()..start();
    try {
      await _ensureRuntime();
    } catch (_) {
      // 主 isolate 预热失败不阻断：worker 仍按自己的初始化路径预热，
      // 首次真正调用时 `_ensureRuntime` 也会重新尝试。
    }
    if (_runsPluginsInBackground) {
      try {
        final worker = await _ensurePluginWorker();
        // 单独的预热操作：worker 收到后只做 `_ensureRuntime`（建引擎 +
        // evaluate 三份引导 JS），不加载任何插件、不发网络请求，代价
        // 只有一次 evaluate，换来的却是首次解析省掉这段固定开销。
        await worker.run(const {'operation': _warmupWorkerOperation});
      } catch (_) {
        // worker 拉起失败静默：首次调用会自动重试，必要时回退一次性
        // 冷启动 isolate（_runPluginOperationCold）。
      }
    }
    if (stopwatch.elapsedMilliseconds >= 500) {
      AppLogStore.instance.add(
        '[播放链路] 插件运行时预热 ${stopwatch.elapsedMilliseconds}ms',
      );
    }
  }
}

/// 判断一个已启用插件是否为哔哩哔哩音源，供搜索页按平台显示“UP主”分类。
const bilibiliProPluginId = 'bilibili-home-complete';

bool isBilibiliPluginSource(EnabledMusicPlugin plugin) =>
    PluginRuntimeService._isBilibiliPlugin(plugin);

/// 识别音源类别（歌单导入页、换源面板等处的分类标记）。
///
/// 与插件管理页分栏、搜索页来源 Tab、运行时分组同一口径：直接取
/// [EnabledMusicPlugin.contract] 的显示名（见 [PluginContract.label]），
/// 只依赖内容契约（含订阅提示与来源 URL 兜底），**不读插件显示名/作者名**，
/// 也不再单独按来源 URL 嗅探，避免「名称含 baka 的 MusicFree 插件」「托管在
/// animemusic 域名下的 MusicFree 插件」被打上错误标签。
String pluginSourceTag(EnabledMusicPlugin plugin) => plugin.contract.label;

class _NeteaseTrackMeta {
  const _NeteaseTrackMeta({required this.coverUrl, required this.durationMs});

  final String coverUrl;
  final int durationMs;
}

/// 供封面渲染、数据迁移和单元测试复用的插件封面归一化入口。
String extractPluginCoverUrl(Map<String, dynamic> raw) =>
    PluginRuntimeService._extractCover(raw);

/// 由可靠的网易云 picId 生成官方 CDN 封面地址。
String neteasePicIdToCoverUrl(String picId) =>
    PluginRuntimeService._neteasePicIdToUrl(picId);

Map<String, String> _decodeUserVariables(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is String)
          entry.key.toString(): entry.value as String,
    };
  } catch (_) {
    return const {};
  }
}

Future<String> _executePluginOperationInBackground(
  Map<String, String> request,
) async {
  final client = _PluginBackgroundHttpClient();
  final service = PluginRuntimeService(
    httpClient: client,
    runtimeBootstrap: request['bootstrap'],
    runtimeLxBootstrap: request['lxBootstrap'],
    runtimeV2Bootstrap: request['v2Bootstrap'],
    pluginSources: {request['pluginId'] ?? '': request['pluginSource'] ?? ''},
  );
  try {
    final plugin = EnabledMusicPlugin(
      id: request['pluginId'] ?? '',
      name: request['pluginName'] ?? '',
      path: request['pluginPath'] ?? '',
      isBakaV2: request['isBakaV2'] == '1',
      userVariables: _decodeUserVariables(request['userVariables']),
    );
    final payload = jsonDecode(request['payload'] ?? 'null');
    final data = await PluginRuntimeService._executePluginOperation(
      service,
      plugin,
      request['operation'] ?? '',
      payload,
    );
    return jsonEncode({'ok': true, 'data': data});
  } catch (error, stackTrace) {
    return jsonEncode({
      'ok': false,
      'error': error.toString(),
      'stack': stackTrace.toString(),
    });
  } finally {
    service.dispose();
    client.close();
  }
}

/// 常驻插件工作 isolate：QuickJS 运行时与各插件只加载一次，之后
/// 所有操作复用热运行时。此前每次播放/搜索都要在全新 isolate 里
/// 冷启动 JS 引擎并重新 eval 插件源码，纯 CPU 负载在省电调度下
/// 会被显著拖慢（表现为部分机型播放加载特别慢，录屏等高性能
/// 状态下又恢复正常）。
class _PluginWorker {
  _PluginWorker._(this._isolate, this._sendPort, this._responses);

  final Isolate _isolate;
  final SendPort _sendPort;
  final ReceivePort _responses;
  final Map<int, Completer<Object?>> _pending = {};
  int _nextRequestId = 0;

  /// isolate 意外退出或被终止时通知服务清空引用，下次调用重新拉起。
  void Function()? onDead;

  /// 单请求兜底超时：防止插件 JS 死循环或异常把常驻 isolate 永久
  /// 挂死，超时后终止 isolate，下一次调用时自动重启。
  static const _requestTimeout = Duration(seconds: 120);

  static Future<_PluginWorker> spawn() async {
    final bootstrap = await rootBundle.loadString(
      'assets/plugin_runtime.js',
    );
    final lxBootstrap = await rootBundle.loadString(
      'assets/lx_plugin_runtime.js',
    );
    final v2Bootstrap = await rootBundle.loadString(
      'assets/baka_v2_adapter.js',
    );
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(
      _pluginWorkerEntry,
      <String, Object?>{
        'bootstrap': bootstrap,
        'lxBootstrap': lxBootstrap,
        'v2Bootstrap': v2Bootstrap,
        'ready': ready.sendPort,
      },
      debugName: 'music-plugin-worker',
    );
    final sendPort = await ready.first as SendPort;
    final responses = ReceivePort();
    final worker = _PluginWorker._(isolate, sendPort, responses);
    responses.listen(
      worker._handleMessage,
      onDone: worker._handleWorkerGone,
    );
    return worker;
  }

  void _handleMessage(Object? message) {
    if (message is! Map) return;
    final id = message['requestId'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;
    completer.complete(message);
  }

  void _handleWorkerGone() {
    final pending = List<Completer<Object?>>.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(Exception('插件运行时已退出'));
    }
    onDead?.call();
  }

  /// 提交一次操作并等待回复。回复始终以 Map 返回（含 ok 字段），
  /// 只有 isolate 基础设施故障（崩溃/超时）才会让 Future 出错。
  Future<Object?> run(Map<String, Object?> request) {
    final id = ++_nextRequestId;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _sendPort.send({
      ...request,
      'requestId': id,
      'replyTo': _responses.sendPort,
    });
    return completer.future.timeout(_requestTimeout, onTimeout: () {
      kill();
      throw Exception('插件后台调用超时');
    });
  }

  void kill() {
    _handleWorkerGone();
    _responses.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

/// 常驻工作 isolate 入口：创建一个持久化的插件服务实例（QuickJS
/// 运行时与已加载插件全程存活），循环处理主 isolate 的操作请求。
void _pluginWorkerEntry(Map<String, Object?> init) {
  final service = PluginRuntimeService(
    httpClient: _PluginBackgroundHttpClient(),
    runtimeBootstrap: init['bootstrap'] as String?,
    runtimeLxBootstrap: init['lxBootstrap'] as String?,
    runtimeV2Bootstrap: init['v2Bootstrap'] as String?,
    pluginSources: <String, String>{},
  );
  final requests = ReceivePort();
  (init['ready'] as SendPort).send(requests.sendPort);
  requests.listen((message) {
    if (message is! Map) return;
    final replyTo = message['replyTo'];
    if (replyTo is! SendPort) return;
    final requestId = message['requestId'];
    _runPluginWorkerRequest(service, message).then(
      (data) =>
          replyTo.send({'requestId': requestId, 'ok': true, 'data': data}),
      onError: (Object error) => replyTo.send({
        'requestId': requestId,
        'ok': false,
        'error': error.toString(),
      }),
    );
  });
}

Future<dynamic> _runPluginWorkerRequest(
  PluginRuntimeService service,
  Map<Object?, Object?> message,
) async {
  final operation = message['operation']?.toString() ?? '';
  // 预热伪操作：只把 worker 自己的 QuickJS 运行时建起来（含三份引导
  // JS 的 evaluate），提前消化掉冷启动后第一次解析的固定开销。
  // 主 isolate 的 `warmupRuntime` 会发这个请求，见其文档注释。
  if (operation == PluginRuntimeService._warmupWorkerOperation) {
    await service.warmupRuntime();
    return true;
  }
  final pluginId = message['pluginId']?.toString() ?? '';
  final pluginSource = message['pluginSource'];
  if (pluginSource is String && pluginSource.isNotEmpty) {
    // 主 isolate 解析好的插件源码（含内置插件覆盖），注入后由
    // 服务按插件 id 缓存，后续请求直接复用。
    service.pluginSources[pluginId] = pluginSource;
  }
  final plugin = EnabledMusicPlugin(
    id: pluginId,
    name: message['pluginName']?.toString() ?? '',
    path: message['pluginPath']?.toString() ?? '',
    // 契约标记由主 isolate 随请求下发（worker 内无法读插件元数据缓存），
    // v2 插件在 worker 里必须同样走适配层加载路径。
    isBakaV2: message['isBakaV2'] == true,
    userVariables: _decodeUserVariables(message['userVariables']?.toString()),
  );
  final payload = jsonDecode(message['payload']?.toString() ?? 'null');
  return PluginRuntimeService._executePluginOperation(
    service,
    plugin,
    message['operation']?.toString() ?? '',
    payload,
  );
}

bool _isBilibiliApiRequest(http.BaseRequest request) =>
    request.url.scheme == 'https' &&
    request.url.host == 'api.bilibili.com' &&
    request.url.port == 443 &&
    request.url.userInfo.isEmpty;

// B 站会话只发送至原始 API 地址。
bool _hasBilibiliApiCookie(http.BaseRequest request) =>
    _isBilibiliApiRequest(request) && request.headers.containsKey('cookie');

// 与哔哩哔哩Pro 的 Axios 超时保持一致，涵盖响应头和正文。
const _bilibiliAccountLookupTimeout = Duration(seconds: 3);
const _bilibiliSearchPath = '/x/web-interface/search/type';

bool _isBilibiliAccountLookup(http.BaseRequest request) =>
    request.method == 'GET' &&
    _hasBilibiliApiCookie(request) &&
    const {
      _bilibiliSearchPath,
      '/x/web-interface/view',
      '/x/player/playurl',
    }.contains(request.url.path);

/// 后台 isolate 不能复用主 isolate 中已经初始化的 Rust 桥，因此直接使用
/// Dart IO HTTP 客户端。插件响应仍通过 Base64 送进 QuickJS，避免正文中的
/// 反斜杠、反引号和换行被 XHR 扩展二次解释。
class _PluginBackgroundHttpClient extends http.BaseClient {
  _PluginBackgroundHttpClient() : _client = http.Client();

  static const _desktopUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Safari/537.36';

  final http.Client _client;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await _PluginHostThrottle.acquire(request.url.host);
    try {
      final timeout = _isBilibiliAccountLookup(request)
          ? _bilibiliAccountLookupTimeout
          : request.method == 'GET' &&
                _isBilibiliApiRequest(request) &&
                request.url.path == _bilibiliSearchPath
          ? const Duration(seconds: 8)
          : null;
      if (timeout != null) {
        // QuickJS 的 Axios 适配器不会把 timeout 传给 XHR。
        final abort = Completer<void>();
        final boundedRequest = http.AbortableRequest(
          request.method,
          request.url,
          abortTrigger: abort.future,
        )..headers.addAll(request.headers);
        return await _sendThrottled(boundedRequest).timeout(
          timeout,
          onTimeout: () {
            abort.complete();
            return _syntheticPluginNetworkFailure(request, 'B 站请求超时');
          },
        );
      }
      return await _sendThrottled(request);
    } finally {
      _PluginHostThrottle.release(request.url.host);
    }
  }

  Future<http.StreamedResponse> _sendThrottled(
    http.BaseRequest request,
  ) async {
    // 二进制请求体：JS 侧包装成 `__XY_HTTP_BODY_BASE64__` + base64
    // （baka_v2_adapter.js 的 bodyHex / joox protobuf 通道）。XHR 链路
    // 只能安全传 ASCII 文本，这里在发往上游前还原原始字节。
    if (request is http.Request &&
        request.body.startsWith('__XY_HTTP_BODY_BASE64__')) {
      try {
        request.bodyBytes = base64Decode(
          request.body.substring('__XY_HTTP_BODY_BASE64__'.length),
        );
      } catch (_) {
        // 非法标记按原文发送，与 Rust 侧 decode_plugin_request_body 一致。
      }
    }
    request.headers.putIfAbsent('user-agent', () => _desktopUserAgent);
    if (_hasBilibiliApiCookie(request)) request.followRedirects = false;
    // 该客户端由常驻 worker isolate 长期持有，默认复用 keep-alive 连接。
    // 手机在 Wi-Fi/蜂窝间切换或 CDN 静默断开空闲连接后，复用旧 socket 会
    // 在 TLS 层解密失败（BAD_DECRYPT / DECRYPTION_FAILED_OR_BAD_RECORD_MAC）
    // 或被直接重置，表现为「无法连接音源服务器」。插件请求均为用户触发的
    // 低频请求，禁用连接复用带来的握手开销可忽略，却能根除陈旧连接问题。
    request.persistentConnection = false;
    http.StreamedResponse? response;
    Object? error;
    try {
      response = await _client
          .send(request)
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      error = e;
    }
    // 明文 HTTP 被运营商网络劫持（连接失败/超时/text/html 拦截页）时，
    // 自动改用 HTTPS 重试一次；HTTPS 也失败则维持原结果。
    if (request.url.scheme == 'http') {
      final looksHtml = response != null &&
          (response.headers['content-type'] ?? '')
              .toLowerCase()
              .contains('text/html');
      if (error != null || looksHtml) {
        final httpsRequest = http.Request(
          request.method,
          request.url.replace(scheme: 'https'),
        )..headers.addAll(request.headers);
        if (request is http.Request && request.bodyBytes.isNotEmpty) {
          httpsRequest.bodyBytes = request.bodyBytes;
        }
        try {
          final retry = await _client
              .send(httpsRequest)
              .timeout(const Duration(seconds: 20));
          if (!(retry.headers['content-type'] ?? '')
              .toLowerCase()
              .contains('text/html')) {
            response = retry;
            error = null;
          }
        } catch (_) {
          // HTTPS 不可用，维持原结果。
        }
      }
    }
    if (error != null || response == null) {
      return _syntheticPluginNetworkFailure(
        request,
        '网络请求失败：无法连接音源服务器（网络受限或服务器不可达）',
      );
    }
    // 直接按原始字节 Base64 包装，避免 utf8 解码破坏二进制响应
    // （酷我 newlyric 等接口返回二进制歌词，插件以 arraybuffer 消费）。
    List<int> bytes;
    try {
      bytes = await response.stream.toBytes();
    } catch (_) {
      return _syntheticPluginNetworkFailure(
        request,
        '网络请求失败：响应传输中断（网络受限或服务器不可达）',
      );
    }
    return http.StreamedResponse(
      Stream.value(utf8.encode(encodePluginHttpBodyBytes(bytes))),
      response.statusCode,
      contentLength: null,
      request: request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// 网络失败不能向 QuickJS XHR 桥接抛出：桥接（quickjs_engine 的
  /// xhr.dart）Dart 回调链没有异常保护，抛出会让 JS 侧 Promise 永久
  /// 挂起，用户侧表现为播放长时间转圈后失败。与 _PluginProxyHttpClient
  /// 一致返回合成 599 JSON，让插件立即以明确错误 reject。
  static http.StreamedResponse _syntheticPluginNetworkFailure(
    http.BaseRequest request,
    String message,
  ) {
    final body = jsonEncode({'code': 599, 'message': message});
    return http.StreamedResponse(
      Stream.value(utf8.encode(encodePluginHttpBody(body))),
      599,
      headers: const {'content-type': 'application/json'},
      request: request,
      reasonPhrase: 'Plugin network request failed',
    );
  }

  @override
  void close() => _client.close();
}

/// 插件 XHR 请求的同 host 并发限流器。
///
/// 酷我 getTopListDetail 会一次并发 80 首 × 2（封面 pic.web + 音质
/// search）= 160 个请求，瞬时并发过高会被酷我等老接口限流（连接重置/
/// 空响应），封面大面积拿不到。同 host 限制少量在飞请求，其余在 Dart
/// 侧排队，让瞬时压力落在服务端限流阈值之下。
class _PluginHostThrottle {
  static const perHostConcurrency = 8;

  static final Map<String, int> _inFlight = {};
  static final Map<String, List<Completer<void>>> _hostQueues = {};

  static Future<void> acquire(String host) {
    final running = _inFlight[host] ?? 0;
    if (running < perHostConcurrency) {
      _inFlight[host] = running + 1;
      return Future.value();
    }
    final completer = Completer<void>();
    (_hostQueues[host] ??= []).add(completer);
    return completer.future;
  }

  static void release(String host) {
    final queue = _hostQueues[host];
    if (queue != null && queue.isNotEmpty) {
      queue.removeAt(0).complete();
      return;
    }
    final running = (_inFlight[host] ?? 1) - 1;
    if (running <= 0) {
      _inFlight.remove(host);
      _hostQueues.remove(host);
    } else {
      _inFlight[host] = running;
    }
  }
}

class _PluginProxyHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await _PluginHostThrottle.acquire(request.url.host);
    try {
      return await _sendWithRetry(request);
    } finally {
      _PluginHostThrottle.release(request.url.host);
    }
  }

  Future<http.StreamedResponse> _sendWithRetry(
    http.BaseRequest request,
  ) async {
    final bodyBytes = await request.finalize().toBytes();
    final url = request.url.toString();
    final bodyText = bodyBytes.isEmpty
        ? null
        : utf8.decode(bodyBytes, allowMalformed: true);
    Map<String, dynamic>? response = await _pluginBinaryRequest(
      method: request.method,
      url: url,
      headersJson: jsonEncode(request.headers),
      body: bodyText,
      follow: _hasBilibiliApiCookie(request) ? 0 : 10,
      timeout: _isBilibiliAccountLookup(request)
          ? _bilibiliAccountLookupTimeout
          : const Duration(seconds: 8),
    );
    // 部分运营商网络会劫持明文 HTTP：连接直接失败、超时，或返回
    // text/html 拦截页（荣耀等设备实测）。此时自动改用 HTTPS 重试一次；
    // HTTPS 也失败或同样返回 HTML 时维持原结果，不影响仅支持 HTTP 的音源。
    if (url.startsWith('http://')) {
      final intercepted =
          response == null || _pluginResponseIsHtmlPage(response);
      if (intercepted) {
        final retry = await _pluginBinaryRequest(
          method: request.method,
          url: 'https://${url.substring('http://'.length)}',
          headersJson: jsonEncode(request.headers),
          body: bodyText,
        );
        if (retry != null && !_pluginResponseIsHtmlPage(retry)) {
          response = retry;
        }
      }
    }
    if (response == null) {
      // QuickJS XHR expects an HTTP response even when the native request
      // cannot connect. Returning a synthetic 599 response lets the plugin
      // reject the current operation normally instead of creating an
      // unhandled isolate error that replaces the whole app screen.
      final body = jsonEncode({
        'code': 599,
        'message': '网络请求失败：无法连接音源服务器（明文 HTTP 被网络拦截或服务器不可达）',
      });
      return http.StreamedResponse(
        Stream.value(utf8.encode(encodePluginHttpBody(body))),
        599,
        headers: const {'content-type': 'application/json'},
        request: request,
        reasonPhrase: 'Plugin network request failed',
      );
    }
    final bodyBase64 = response['body_base64']?.toString() ?? '';
    final headers = <String, String>{};
    final rawHeaders = response['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        headers[entry.key.toString()] = entry.value.toString();
      }
    }
    return http.StreamedResponse(
      Stream.value(
        utf8.encode('__XY_HTTP_BODY_BASE64__$bodyBase64'),
      ),
      (response['status'] as num?)?.toInt() ?? 500,
      headers: headers,
      request: request,
    );
  }

  /// 调用 Rust 二进制 HTTP 接口；失败（连接错误/超时）返回 null 而非抛错，
  /// 便于上层先尝试 HTTPS 回退再决定最终结果。
  Future<Map<String, dynamic>?> _pluginBinaryRequest({
    required String method,
    required String url,
    required String headersJson,
    String? body,
    int follow = 10,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final responseJson = await pluginHttpRequestBinary(
        method: method,
        url: url,
        headersJson: headersJson,
        body: body,
        // 8s：正常音源 1~3s 返回；死源（明文被拦/服务器挂）等待越久，
        // 起播和它后面的 fallback 源被拖得越久（实测 20s×拦截重试使单
        // 次解析达 40s+，用户全程转圈）。8s 足以覆盖慢速接口，死源由
        // 连接级熔断在首次失败后直接跳过。
        timeout: BigInt.from(timeout.inSeconds),
        follow: follow,
      );
      return jsonDecode(responseJson) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// 判断插件 HTTP 响应是否为 text/html 页面（运营商拦截页特征）。
  static bool _pluginResponseIsHtmlPage(Map<String, dynamic> response) {
    final rawHeaders = response['headers'];
    if (rawHeaders is! Map) return false;
    for (final key in rawHeaders.keys) {
      if (key.toString().toLowerCase() == 'content-type') {
        return rawHeaders[key]
            ?.toString()
            .toLowerCase()
            .contains('text/html') ==
            true;
      }
    }
    return false;
  }
}

/// QuickJS 0.1.3 会把 XHR 正文插入模板字符串，正文中的反斜杠、换行等
/// 可能在 JSON.parse 前被二次解释。使用纯 ASCII Base64 作为桥接传输格式。
String encodePluginHttpBody(String body) =>
    '__XY_HTTP_BODY_BASE64__${base64Encode(utf8.encode(body))}';

/// 音质探测闸门（卡顿修复方案①：智能音质探测）。
///
/// 逐档 `musicUrl` 探测是「每档一次完整网络解析」，与起播解析、续缓冲
/// 共用同一条出口带宽和 QuickJS 引擎。起播阶段探测是把「起播 3 秒」拖
/// 成「起播十秒 + 播放中反复重缓冲」的直接原因，因此由播放器侧上报真实
/// 播放就绪度（processingState == ready + 缓冲提前量），探测侧只在就绪
/// 且缓冲充足时启动，一旦检测到重缓冲立即挂起。
class QualityProbeGate {
  QualityProbeGate._();

  /// 全局单例：播放器（写入方）与插件运行时（读取方）共用。
  static final QualityProbeGate instance = QualityProbeGate._();

  /// 启动探测所需的最小缓冲提前量（图一方案要求 ≥3s）。
  static const int minBufferedAheadMs = 3000;

  /// 重缓冲后的冷却时间：缓冲刚追回来时出口带宽仍然紧张，
  /// 此时立刻重启探测极易把播放再次拖进重缓冲。
  static const Duration rebufferCooldown = Duration(seconds: 3);

  bool _ready = false;
  int _bufferedAheadMs = 0;
  int _rebufferSeq = 0;
  int _lastRebufferAtMs = 0;

  bool get ready => _ready;

  int get bufferedAheadMs => _bufferedAheadMs;

  /// 重缓冲序号：探测循环用它在逐档之间发现「刚刚发生过重缓冲」。
  int get rebufferSeq => _rebufferSeq;

  /// 播放器上报当前播放就绪度。
  void report({required bool ready, required int bufferedAheadMs}) {
    _ready = ready;
    _bufferedAheadMs = bufferedAheadMs < 0 ? 0 : bufferedAheadMs;
  }

  /// 播放器上报一次「播放中重缓冲」。
  void reportRebuffer() {
    _rebufferSeq++;
    _lastRebufferAtMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// 切歌/停止/换源时复位：旧曲的缓冲进度对新曲没有参考价值。
  void reset() {
    _ready = false;
    _bufferedAheadMs = 0;
  }

  /// 当前是否允许发起（或继续）音质探测。
  bool get settled {
    if (!_ready || _bufferedAheadMs < minBufferedAheadMs) return false;
    if (_lastRebufferAtMs == 0) return true;
    return DateTime.now().millisecondsSinceEpoch - _lastRebufferAtMs >=
        rebufferCooldown.inMilliseconds;
  }
}

/// 挂起中的预取探测参数（缓冲达标后按此补跑）。
class _DeferredQualityProbe {
  const _DeferredQualityProbe(
    this.plugin,
    this.rawData,
    this.preferredQuality,
  );

  final EnabledMusicPlugin plugin;
  final Map<String, dynamic> rawData;
  final String? preferredQuality;
}

/// 按原始字节 Base64 包装（二进制安全），供插件以 arraybuffer 消费
/// 二进制响应（酷我 newlyric 等接口）。
String encodePluginHttpBodyBytes(List<int> bytes) =>
    '__XY_HTTP_BODY_BASE64__${base64Encode(bytes)}';

/// 取流层「可播放性校验」不通过：该源这一档只能给 QMC 密文流且没有 ekey/cek，
/// 已降档试过仍不可播。
///
/// 单独建类型而不是抛裸 Exception，是为了让播放链路能一眼分辨「这段地址不可
/// 能播，换源」，与「网络抖动/地址过期，失效缓存重解析」区别处理——后者值得
/// 再解析一次，前者重解析必然复现同一结果（同一首歌同一档位）。
class PluginUnplayableCipherException implements Exception {
  const PluginUnplayableCipherException(this.message);

  final String message;

  @override
  String toString() => message;
}
