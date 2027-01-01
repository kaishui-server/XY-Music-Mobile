import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:audio_service/audio_service.dart' as audio_service;
import 'package:audio_session/audio_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/db_path.dart';
import '../core/safe_state_notifier.dart';
import '../core/settings.dart';
import '../navigation/routes.dart';
import '../cloud/cloud_credentials_store.dart';
import '../cloud/cloud_registry.dart';
import '../cloud/cloud_types.dart';
import '../cloud/direct_link_cache.dart';
import '../effects/effects_provider.dart';
import '../favorites/favorites_provider.dart';
import '../home/listen_stats_uploader.dart';
import '../logging/app_log_store.dart';
import '../playlists/playlists_provider.dart';
import '../plugins/plugin_runtime.dart';
import '../recent/recent_store.dart';
import '../recognize/recognize_source.dart';
import '../rust/api.dart';
import '../rust/api/decode_audio.dart' as decode_audio;
import '../rust/music/types.dart';
import '../widgets/cover_image.dart';
import 'bilibili_lyrics_fallback.dart';
import 'clock_volume_writer.dart';
import 'downloaded_song_store.dart';
import 'download_quality.dart' show bilibiliOriginalAudioQuality;
import 'download_history_store.dart';
import 'desktop_lyrics.dart';
import 'bluetooth_lyrics.dart';
import 'notification_lyrics.dart';
import 'playback_wifi_lock.dart';
import 'cloud_play_context.dart';
import 'cloud_proxy.dart';
import 'lx_lyrics_builder.dart';
import 'playback_chain_log.dart';
import 'player_ui_activity.dart';
import 'song_transition.dart';
import 'song_transition_engine.dart';
import 'video_playback_session.dart';

// playbackChainLog 已抽至独立文件 playback_chain_log.dart（cloud_proxy
// 需共用，避免循环 import）。

/// 播放中的单曲信息（小而美：仅保留 UI 需要的最小字段）。
class QueueItem {
  final String path;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String? pluginId;
  final Map<String, dynamic>? pluginData;
  final String? coverUrl;
  final String? lyricsRaw;
  final bool lyricsAttempted;
  final String? source;
  final String? cloudInfoJson;
  const QueueItem({
    required this.path,
    required this.title,
    required this.artist,
    required this.album,
    this.durationMs = 0,
    this.pluginId,
    this.pluginData,
    this.coverUrl,
    this.lyricsRaw,
    this.lyricsAttempted = false,
    this.source,
    this.cloudInfoJson,
  });

  QueueItem copyWith({
    String? coverUrl,
    String? lyricsRaw,
    bool? lyricsAttempted,
    bool clearLyricsRaw = false,
  }) => QueueItem(
    path: path,
    title: title,
    artist: artist,
    album: album,
    durationMs: durationMs,
    pluginId: pluginId,
    pluginData: pluginData,
    coverUrl: coverUrl ?? this.coverUrl,
    lyricsRaw: clearLyricsRaw ? null : lyricsRaw ?? this.lyricsRaw,
    lyricsAttempted: lyricsAttempted ?? this.lyricsAttempted,
    source: source,
    cloudInfoJson: cloudInfoJson,
  );
}

class PlaybackRelinkProposal {
  const PlaybackRelinkProposal({
    required this.id,
    required this.queueIndex,
    required this.originalPath,
    required this.originalPluginName,
    required this.replacement,
    required this.replacementSourceName,
    required this.isLocal,
  });

  final int id;
  final int queueIndex;
  final String originalPath;
  final String originalPluginName;
  final QueueItem replacement;
  final String replacementSourceName;
  final bool isLocal;
}

class PlaybackNoticeEvent {
  const PlaybackNoticeEvent(this.id, this.message, {this.success = false});

  final int id;
  final String message;
  final bool success;
}

final playbackRelinkProposalProvider = StateProvider<PlaybackRelinkProposal?>(
  (ref) => null,
);
final playbackNoticeEventProvider = StateProvider<PlaybackNoticeEvent?>(
  (ref) => null,
);

/// 队列里存在「所属插件已停用」的残留歌曲时的一次性提示载荷。
///
/// 只描述事实（哪些插件的多少首），清理动作由 UI 侧调用
/// [PlayerNotifier.removeResidualPluginSongs] 执行。
class ResidualPluginQueueNotice {
  const ResidualPluginQueueNotice({
    required this.pluginIds,
    required this.pluginNames,
    required this.songCount,
  });

  final Set<String> pluginIds;
  final String pluginNames;
  final int songCount;
}

final residualPluginQueueNoticeProvider =
    StateProvider<ResidualPluginQueueNotice?>((ref) => null);

/// 插件替代音源必须同时满足同名、同作者和近似同长度。不同平台通常会有
/// 1～2 秒的取整差异，因此把“同时长”限定为最多相差 2 秒。
bool isStrictReplacementMatch({
  required String title,
  required String artist,
  required int durationMs,
  required String candidateTitle,
  required String candidateArtist,
  required int candidateDurationMs,
}) {
  if (durationMs <= 0 || candidateDurationMs <= 0) return false;
  return _normalizeReplacementText(title) ==
          _normalizeReplacementText(candidateTitle) &&
      _normalizeReplacementText(artist) ==
          _normalizeReplacementText(candidateArtist) &&
      (durationMs - candidateDurationMs).abs() <= 2000;
}

String _normalizeReplacementText(String value) =>
    _normalizeRecognizedText(value.trim());

class _PluginUnavailableException implements Exception {
  const _PluginUnavailableException(this.pluginId, this.pluginName);

  final String pluginId;
  final String pluginName;

  @override
  String toString() => '歌曲所属插件“$pluginName”已停用或删除';
}

enum PlaybackSourceType { plugin, lx, networkUrl, localFile }

const _recognizedPluginCacheKey = '_recognizedPluginFallback';

/// 识曲歌曲的队列项 [QueueItem.pluginId] 为空时（无洛雪插件可关联，
/// 或旧版本恢复的会话），读取播放回退链缓存的实际解析插件 ID，供歌曲
/// 信息面板还原来源标识与歌手「查看作品」入口。
String? recognizedFallbackPluginId(QueueItem item) {
  final cache = item.pluginData?[_recognizedPluginCacheKey];
  if (cache is! Map) return null;
  final id = cache['pluginId']?.toString().trim() ?? '';
  return id.isEmpty ? null : id;
}

/// 识曲歌曲在信息面板 / 歌手「查看作品」入口 / 列表来源标签中的
/// 完整插件 ID 回退链（仅显示层兜底，不改播放语义）：
/// 1) 队列项自带 [QueueItem.pluginId]（识曲时已关联洛雪插件）；
/// 2) 播放回退缓存 [_recognizedPluginCacheKey]（上一轮修复写入）；
/// 3) 按 `lx://` 路径前缀 / `pluginData['lx']['source']` 从已启用洛雪
///    插件推断（修复前已持久化的存量旧数据：会话恢复、最近播放、
///    收藏、歌单快照、播放回退关联等 pluginId 为空且无缓存）。
String? recognizedPluginIdForDisplay(
  QueueItem item,
  List<EnabledMusicPlugin> lxPlugins,
) {
  final own = item.pluginId?.trim() ?? '';
  if (own.isNotEmpty) return own;
  final cached = recognizedFallbackPluginId(item);
  if (cached != null) return cached;
  return inferRecognizedLxPluginId(
    path: item.path,
    pluginData: item.pluginData,
    lxPlugins: lxPlugins,
  );
}

const _playbackSourceAssociationsKey = 'playbackSourceAssociationsV1';
const _rememberedLyricsKey = 'rememberedLyricsV1';
const _rememberedLyricsAssociationKey = 'rememberedLyricsAssociationV1';
const _rememberedLyricsOriginalKey = 'rememberedLyricsOriginalV1';

/// 会话歌词格式版本：网络歌词的词级时间转换逻辑变更时递增。
/// 恢复会话时若版本不匹配则丢弃旧版本缓存的网络歌词（lyricsRaw），
/// 重新抓取——否则旧版本转换出的错位逐字时间会被永久复用
/// （如 QQ QRC 绝对时间戳被当相对偏移，只有行时间为 0 的标题行逐字）。
/// 用户手动关联的歌词按路径存在独立的记忆存储中，播放时会重新套用，
/// 不受作废影响；本地文件歌词存的是原文，展示时每次都重新解析。
const _sessionLyricsFormatVersion = 1;

/// 识曲结果只有歌名、歌手等文本信息，回退到插件搜索时必须先做严格匹配，
/// 避免仅因标题里有几个相同字符就播放成另一首歌。
int recognizedSongMatchScore({
  required String title,
  required String artist,
  required String candidateTitle,
  required String candidateArtist,
  int durationMs = 0,
  int candidateDurationMs = 0,
}) {
  final normalizedTitle = _normalizeRecognizedText(title, stripVersion: true);
  final normalizedCandidateTitle = _normalizeRecognizedText(
    candidateTitle,
    stripVersion: true,
  );
  if (normalizedTitle.isEmpty || normalizedCandidateTitle.isEmpty) return -1;

  var score = 0;
  if (normalizedTitle == normalizedCandidateTitle) {
    score += 100;
  } else if (normalizedTitle.length >= 2 &&
      normalizedCandidateTitle.length >= 2 &&
      (normalizedTitle.contains(normalizedCandidateTitle) ||
          normalizedCandidateTitle.contains(normalizedTitle))) {
    score += 70;
  } else {
    return -1;
  }

  final normalizedArtist = _normalizeRecognizedText(artist);
  final normalizedCandidateArtist = _normalizeRecognizedText(candidateArtist);
  if (normalizedArtist.isNotEmpty && normalizedCandidateArtist.isNotEmpty) {
    if (normalizedArtist == normalizedCandidateArtist) {
      score += 40;
    } else if (normalizedArtist.contains(normalizedCandidateArtist) ||
        normalizedCandidateArtist.contains(normalizedArtist)) {
      score += 25;
    }
  }

  if (durationMs > 0 && candidateDurationMs > 0) {
    final difference = (durationMs - candidateDurationMs).abs();
    if (difference <= 5000) {
      score += 20;
    } else if (difference <= 12000) {
      score += 10;
    }
  }
  return score;
}

/// 歌词候选不比较时长，但歌手必须严格一致，避免同名翻唱混入结果。
int pluginLyricsSongMatchScore({
  required String title,
  required String artist,
  required String candidateTitle,
  required String candidateArtist,
}) {
  final normalizedArtist = _normalizeRecognizedText(artist);
  final normalizedCandidateArtist = _normalizeRecognizedText(candidateArtist);
  if (normalizedArtist.isEmpty ||
      normalizedCandidateArtist.isEmpty ||
      normalizedArtist != normalizedCandidateArtist) {
    return -1;
  }
  final normalizedTitle = _normalizeRecognizedText(title, stripVersion: true);
  final normalizedCandidateTitle = _normalizeRecognizedText(
    candidateTitle,
    stripVersion: true,
  );
  if (normalizedTitle.isEmpty || normalizedCandidateTitle.isEmpty) return -1;
  if (normalizedTitle == normalizedCandidateTitle) return 100;
  if (normalizedTitle.length >= 2 &&
      normalizedCandidateTitle.length >= 2 &&
      (normalizedTitle.contains(normalizedCandidateTitle) ||
          normalizedCandidateTitle.contains(normalizedTitle))) {
    return 70;
  }
  return -1;
}

String _normalizeRecognizedText(String value, {bool stripVersion = false}) {
  var normalized = value.toLowerCase();
  if (stripVersion) {
    normalized = normalized.replaceAll(
      RegExp(r'[\(（\[【][^\)）\]】]*[\)）\]】]'),
      '',
    );
  }
  return normalized.replaceAll(
    RegExp(r'[^a-z0-9\u3400-\u9fff]+', unicode: true),
    '',
  );
}

class _RecognizedAudioSource {
  const _RecognizedAudioSource({
    required this.url,
    this.headers = const {},
    this.lyrics = '',
    this.ekey,
    this.plugin,
    this.pluginData,
  });

  final String url;
  final Map<String, String> headers;
  final String lyrics;

  /// QQ 音乐 QMC ekey：mflac/mgg 加密流下载后解密用（播放走回环代理
  /// 边拉边解，下载走 Rust 落盘后整文件解密，两边都不能丢）。
  final String? ekey;
  final EnabledMusicPlugin? plugin;
  final Map<String, dynamic>? pluginData;
}

class PlaybackDownloadSource {
  const PlaybackDownloadSource({
    required this.url,
    this.headers = const {},
    this.lyrics = '',
    this.ekey,
    this.refreshWhenForbidden = false,
  });

  final String url;
  final Map<String, String> headers;

  /// 解析音源时一并取得的歌词。批量下载的歌曲列表项通常尚未加载
  /// 歌词（lyricsRaw 为空），下载落盘 .lrc 时以此兜底。
  final String lyrics;

  /// QMC ekey：下载加密流（mflac 等）后由 Rust 下载器整文件解密。
  /// 缺失时加密流会原样落盘，产物无法播放、无标签无封面。
  final String? ekey;
  final bool refreshWhenForbidden;
}

class PluginLyricsOption {
  const PluginLyricsOption({
    required this.id,
    required this.pluginId,
    required this.pluginName,
    required this.songTitle,
    required this.songArtist,
    required this.songAlbum,
    required this.durationMs,
    required this.rawData,
    this.lyrics = '',
  });

  final String id;
  final String pluginId;
  final String pluginName;
  final String songTitle;
  final String songArtist;
  final String songAlbum;
  final int durationMs;
  final Map<String, dynamic> rawData;
  final String lyrics;

  PluginLyricsOption copyWith({String? lyrics}) => PluginLyricsOption(
    id: id,
    pluginId: pluginId,
    pluginName: pluginName,
    songTitle: songTitle,
    songArtist: songArtist,
    songAlbum: songAlbum,
    durationMs: durationMs,
    rawData: rawData,
    lyrics: lyrics ?? this.lyrics,
  );
}

/// 当前歌曲手动关联歌词的来源信息，用于在“更多 > 关联歌词”中展示并支持取消关联。
class RememberedLyricsAssociation {
  const RememberedLyricsAssociation({
    required this.source,
    this.pluginName,
    this.title = '',
    this.artist = '',
    this.durationMs = 0,
  });

  final String source;
  final String? pluginName;
  final String title;
  final String artist;
  final int durationMs;

  factory RememberedLyricsAssociation.fromJson(Map<String, dynamic> json) =>
      RememberedLyricsAssociation(
        source: json['source']?.toString() ?? 'local',
        pluginName: json['pluginName']?.toString(),
        title: json['title']?.toString() ?? '',
        artist: json['artist']?.toString() ?? '',
        durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
    'source': source,
    'pluginName': pluginName,
    'title': title,
    'artist': artist,
    'durationMs': durationMs,
  };
}

class PluginLyricsSearchProgress {
  const PluginLyricsSearchProgress({
    required this.options,
    required this.completedPlugins,
    required this.totalPlugins,
  });

  final List<PluginLyricsOption> options;
  final int completedPlugins;
  final int totalPlugins;
}

String createDefaultPluginLyricsSearchQuery(String title, String artist) =>
    [title.trim(), artist.trim()].where((value) => value.isNotEmpty).join(' ');

List<PluginLyricsOption> buildPluginLyricsSearchOptions(
  EnabledMusicPlugin plugin,
  Iterable<PluginSearchSong> songs,
) {
  final options = <PluginLyricsOption>[];
  final seen = <String>{};
  for (final song in songs.take(30)) {
    final identity = '${plugin.id}:${song.id}';
    if (!seen.add(identity) || song.title.trim().isEmpty) continue;
    options.add(
      PluginLyricsOption(
        id: identity,
        pluginId: plugin.id,
        pluginName: plugin.name,
        songTitle: song.title,
        songArtist: song.artist,
        songAlbum: song.album,
        durationMs: song.durationMs,
        rawData: song.rawData,
      ),
    );
  }
  return options;
}

class _RecognizedSearchCandidate {
  const _RecognizedSearchCandidate({
    required this.plugin,
    required this.song,
    required this.score,
  });

  final EnabledMusicPlugin plugin;
  final PluginSearchSong song;
  final int score;
}

class _RecognizedSearchBatch {
  const _RecognizedSearchBatch(this.plugin, this.songs);

  final EnabledMusicPlugin plugin;
  final List<PluginSearchSong> songs;
}

/// 播放入口和会话恢复必须使用同一套音源分类，不能把 `plugin://` 虚拟路径
/// 交给本地文件播放器。
PlaybackSourceType playbackSourceTypeFor(QueueItem item) {
  if (item.path.startsWith('lx://')) {
    return PlaybackSourceType.lx;
  }
  if (item.pluginId?.trim().isNotEmpty == true) {
    return PlaybackSourceType.plugin;
  }
  if (item.path.startsWith('http://') || item.path.startsWith('https://')) {
    return PlaybackSourceType.networkUrl;
  }
  return PlaybackSourceType.localFile;
}

bool _usesBilibiliOriginalAudio(QueueItem item) => hasBilibiliOriginalAudio(
  pluginId: item.pluginId,
  rawData: item.pluginData,
);

@visibleForTesting
String playbackQualityForItem(QueueItem item, String requestedQuality) {
  return playbackSourceTypeFor(item) == PlaybackSourceType.plugin &&
          _usesBilibiliOriginalAudio(item)
      ? bilibiliOriginalAudioQuality
      : requestedQuality;
}

String normalizeLocalAudioPath(String rawPath, {bool? windows}) {
  var path = rawPath.trim().replaceFirst('\uFEFF', '');
  if (path.length >= 2 &&
      ((path.startsWith('"') && path.endsWith('"')) ||
          (path.startsWith("'") && path.endsWith("'")))) {
    path = path.substring(1, path.length - 1).trim();
  }
  final uri = Uri.tryParse(path);
  if (uri?.scheme.toLowerCase() == 'file') {
    try {
      return uri!.toFilePath(windows: windows ?? Platform.isWindows);
    } catch (_) {}
  }
  if (path.contains('%')) {
    try {
      return Uri.decodeFull(path);
    } catch (_) {}
  }
  return path;
}

const _playbackErrorNotSet = Object();
const _sleepTimerNotSet = Object();
const minimumSleepTimerDuration = Duration(seconds: 30);
const maximumSleepTimerDuration = Duration(hours: 12);

bool isValidSleepTimerDuration(Duration duration) =>
    duration >= minimumSleepTimerDuration &&
    duration <= maximumSleepTimerDuration;

/// 计算定时关闭弹窗应显示的剩余秒数。单独抽出便于使用固定时间测试。
int sleepTimerRemainingSeconds(DateTime? endsAt, {DateTime? now}) {
  if (endsAt == null) return 0;
  return endsAt.difference(now ?? DateTime.now()).inSeconds + 1;
}

class PlaybackState {
  final QueueItem? current;
  final List<QueueItem> queue;
  /// 原始歌单顺序（歌曲 path 列表）：随机模式洗牌前的快照，用于从
  /// 随机切回列表/单曲时按原顺序重建队列。未开随机时与 queue 顺序一致。
  /// 仅存 path 而不存完整 QueueItem，避免与队列元数据重复膨胀。
  final List<String> queueOriginal;
  final int queueIndex;
  final bool isPlaying;
  final double position;
  final double duration;
  final int playMode; // 0 顺序(列表循环) 1 单曲循环 2 随机
  final bool isLoading;
  final String? errorMessage;
  final DateTime? sleepTimerEndsAt;
  final String currentQuality;
  final double playbackSpeed;
  const PlaybackState({
    this.current,
    this.queue = const [],
    this.queueOriginal = const [],
    this.queueIndex = -1,
    this.isPlaying = false,
    this.position = 0,
    this.duration = 0,
    this.playMode = 0,
    this.isLoading = false,
    this.errorMessage,
    this.sleepTimerEndsAt,
    this.currentQuality = '320k',
    this.playbackSpeed = 1.0,
  });

  PlaybackState copyWith({
    QueueItem? current,
    List<QueueItem>? queue,
    List<String>? queueOriginal,
    int? queueIndex,
    bool? isPlaying,
    double? position,
    double? duration,
    int? playMode,
    bool? isLoading,
    Object? errorMessage = _playbackErrorNotSet,
    Object? sleepTimerEndsAt = _sleepTimerNotSet,
    String? currentQuality,
    double? playbackSpeed,
  }) {
    return PlaybackState(
      current: current ?? this.current,
      queue: queue ?? this.queue,
      queueOriginal: queueOriginal ?? this.queueOriginal,
      queueIndex: queueIndex ?? this.queueIndex,
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      playMode: playMode ?? this.playMode,
      isLoading: isLoading ?? this.isLoading,
      errorMessage: identical(errorMessage, _playbackErrorNotSet)
          ? this.errorMessage
          : errorMessage as String?,
      sleepTimerEndsAt: identical(sleepTimerEndsAt, _sleepTimerNotSet)
          ? this.sleepTimerEndsAt
          : sleepTimerEndsAt as DateTime?,
      currentQuality: currentQuality ?? this.currentQuality,
      playbackSpeed: playbackSpeed ?? this.playbackSpeed,
    );
  }
}

/// 应用播放模式与 just_audio 原生循环模式的映射。
/// 顺序和随机由队列逻辑切歌，只有单曲循环交给播放器原生处理。
LoopMode audioLoopModeForPlayMode(int playMode) =>
    normalizePlayMode(playMode) == 1 ? LoopMode.one : LoopMode.off;

/// 媒体会话桥接。
///
/// 本应用采用“每首歌单独 setUrl”的播放模型，just_audio_background 内部
/// 队列永远只有一项，其 hasNext/hasPrevious 恒为 false，因此系统媒体通知
/// （状态栏/锁屏/灵动岛样式的媒体卡片）只显示播放/暂停按钮，MediaSession
/// 也没有声明 skipToNext/skipToPrevious 能力——蓝牙耳机的上一首/下一首
/// 按键因此失效。
///
/// 该桥接包装 just_audio_background 的内部 handler：
/// - 在 playbackState 中补上上一首/下一首控件与对应的 MediaAction，
///   让媒体卡片显示完整的切歌布局，并让系统知道支持切歌；
/// - 注入「收藏」「播放模式」两个自定义按钮（对齐 QQ 音乐等主流播放器
///   的通知栏五键布局：收藏/上一首/播放暂停/下一首/播放模式），图标随
///   收藏状态与播放模式动态切换；
/// - 把 skipToNext/skipToPrevious 及自定义按键转发回 [PlayerNotifier]，
///   由应用自己的播放队列决定切歌行为。
class _MediaSessionBridge extends audio_service.CompositeAudioHandler {
  _MediaSessionBridge(super.inner) : _innerRef = inner;

  /// 宿主注入的封面完整解析器（HTTPS 升级 + 图床防盗链 headers + 本地
  /// 歌曲内嵌封面缩略图）。[syncMediaItem] 优先用它构造媒体项，未注入
  /// 或解析抛错时回退 [_toMediaItem] 的简化转换。
  Future<audio_service.MediaItem> Function(QueueItem)? mediaItemResolver;

  /// 被包装的 handler（CompositeAudioHandler 不公开 inner 访问器）。
  final audio_service.AudioHandler _innerRef;

  /// 由播放器注入的切歌回调；为空时回退到被包装 handler 的默认行为。
  Future<void> Function()? onSkipToNext;
  Future<void> Function()? onSkipToPrevious;

  /// 查询当前曲目是否已收藏（用于通知栏收藏按钮的实心/空心图标）。
  bool Function()? favoriteStateResolver;

  /// 查询当前播放模式（0 列表循环 1 单曲循环 2 随机）。
  int Function()? playModeResolver;

  /// 由播放器注入的应用播放队列来源（返回 state.queue 的引用）。
  /// 蓝牙 AVRCP/车机/系统媒体界面按 MediaSession 队列长度判定
  /// 上一首/下一首是否可用；单 URL 播放模型的内部队列恒为 1 首，
  /// 必须把应用队列同步给媒体会话，否则蓝牙耳机/车机的切歌键
  /// 会被判定为不可用而吞掉。
  List<QueueItem>? Function()? queueSource;

  /// 当前曲目在应用队列中的下标（写入 PlaybackState.queueIndex，
  /// 供系统媒体界面对队列高亮定位）。
  int? Function()? queueIndexResolver;

  /// 车机/系统媒体界面点击队列中某首歌时跳转播放（应用侧按
  /// 队列下标点播，替代内部 handler 在单曲源上越界 seek 的默认行为）。
  Future<void> Function(int index)? onSkipToQueueItem;

  /// 通知栏/锁屏/耳机/车机的播放键：必须先回到宿主，再由宿主走与软件内
  /// 播放键同一条恢复链（见 [play] 覆写）。
  Future<void> Function()? onPlayPressed;

  /// 通知栏/锁屏/耳机/车机的暂停键。
  Future<void> Function()? onPausePressed;

  /// 通知栏「收藏」按钮：切换当前曲目的收藏状态。
  Future<void> Function()? onToggleFavorite;

  /// 通知栏「播放模式」按钮：循环切换列表循环/单曲循环/随机。
  Future<void> Function()? onCyclePlayMode;

  /// 系统级音量键回调（MediaSession 远程音量模式）：设置「音量键调节
  /// 应用内音量」开启后，媒体会话切到 setPlaybackToRemote，任何界面
  /// （应用后台/桌面悬浮窗/锁屏）按物理音量键都由系统转发到这里，
  /// 复用前台 dispatchKeyEvent 拦截同一条应用内音量路径，不再触碰
  /// 系统媒体音量。direction 为 'up'/'down'。
  Future<void> Function(String direction)? onVolumeKeyDirection;

  /// 系统音量面板绝对值设置（远程音量模式下拖动面板/按键直达值），
  /// volumeIndex 为 0..100。
  Future<void> Function(int volumeIndex)? onVolumeSet;

  /// 上次推送的 playbackInfo 状态（幂等去重：settings 任意字段变化
  /// 都会触发重推，无需每次都下发原生）。
  bool? _lastPushedAppVolumeMode;
  int? _lastPushedProviderVolume;

  /// 被包装的裸 handler（_PlayerAudioHandler extends BaseAudioHandler），
  /// 其 androidPlaybackInfo 是公开 BehaviorSubject；SwitchAudioHandler 在
  /// inner 替换时会重新订阅该流并桥接到 AudioService 的原生下发，所以
  /// 远程/本地音量模式直接 add 到这里即可送达原生 mediaSession。
  audio_service.BaseAudioHandler get _innerBase =>
      _innerRef as audio_service.BaseAudioHandler;

  /// 把媒体会话切到远程音量（appVolumeMode=true，音量键由系统转发到
  /// [onVolumeKeyDirection]，系统音量面板显示应用内音量刻度）或恢复
  /// 本地模式（音量键回归系统媒体音量）。volume 为应用内音量 0..1，
  /// 用于同步面板显示；远程模式下音量变化需重推刷新面板。
  void pushAndroidPlaybackInfo(bool appVolumeMode, double volume) {
    if (appVolumeMode) {
      final v = (volume * 100).round().clamp(0, 100);
      if (_lastPushedAppVolumeMode == true && _lastPushedProviderVolume == v) {
        return;
      }
      _lastPushedAppVolumeMode = true;
      _lastPushedProviderVolume = v;
      _innerBase.androidPlaybackInfo.add(
        audio_service.RemoteAndroidPlaybackInfo(
          volumeControlType: audio_service.AndroidVolumeControlType.absolute,
          maxVolume: 100,
          volume: v,
        ),
      );
    } else {
      if (_lastPushedAppVolumeMode == false) return;
      _lastPushedAppVolumeMode = false;
      _lastPushedProviderVolume = null;
      _innerBase.androidPlaybackInfo
          .add(audio_service.LocalAndroidPlaybackInfo());
    }
  }

  /// 系统级音量键（远程音量模式）：步进调节应用内音量。暂停/后台/
  /// 桌面悬浮窗场景的音量键统一走这里（前台场景优先被
  /// MainActivity.dispatchKeyEvent 拦截，不会重复触发）。
  @override
  Future<void> androidAdjustRemoteVolume(
    audio_service.AndroidVolumeDirection direction,
  ) async {
    super.androidAdjustRemoteVolume(direction);
    final callback = onVolumeKeyDirection;
    if (callback == null) return;
    if (direction == audio_service.AndroidVolumeDirection.raise) {
      await callback('up');
    } else if (direction == audio_service.AndroidVolumeDirection.lower) {
      await callback('down');
    }
  }

  /// 系统音量面板绝对值（远程音量模式）：直接设置应用内音量。
  @override
  Future<void> androidSetRemoteVolume(int volumeIndex) async {
    await super.androidSetRemoteVolume(volumeIndex);
    await onVolumeSet?.call(volumeIndex);
  }

  /// 发布给媒体会话的队列（应用队列转换的 MediaItem 列表）。
  /// 覆写 [queue] 后 SwitchAudioHandler 会把它经平台通道同步到
  /// 原生 mediaSession.setQueue，内部 handler 每次点播重载单曲
  /// 队列的行为不再影响媒体会话侧。
  final BehaviorSubject<List<audio_service.MediaItem>> _bridgeQueue =
      BehaviorSubject<List<audio_service.MediaItem>>.seeded(const []);

  /// 当前曲目的媒体项（通知栏/锁屏的标题封面来源）。切歌时由宿主调用
  /// [syncMediaItem] 单曲增量更新，避免每次状态广播都整表重建队列——
  /// 队列（蓝牙/车机可跳转的 now-playing 列表）只在应用队列真正变化时
  /// 才通过 [_syncQueueIfNeeded] 整表推送。
  final BehaviorSubject<audio_service.MediaItem?> _currentMediaItem =
      BehaviorSubject<audio_service.MediaItem?>.seeded(null);

  int _mediaItemSyncRequest = 0;

  /// 单曲增量同步：把当前曲目推给媒体会话（标题/艺术家/封面/时长），
  /// 供通知栏与锁屏即时刷新；不触发整表队列重建。
  ///
  /// 封面复用 [_systemMediaItem] 的完整解析（HTTPS 升级、网易云/酷狗/
  /// QQ/B站图床防盗链 headers、本地歌曲内嵌封面缩略图 file URI）。原
  /// 实现用裸 coverUrl 构造 artUri 且不带 artHeaders，图床 Referer
  /// 校验或明文 URL 会让 flutter_cache_manager 下载失败，媒体卡片
  /// （ColorOS/鸿蒙播控）永远显示占位音符。异步解析完成前先推无封面
  /// 元数据（audio_service 的 _observeMediaItem 行为），标题/歌手仍
  /// 即时上屏。
  Future<void> syncMediaItem(QueueItem item) async {
    if (_currentMediaItem.isClosed) return;
    final request = ++_mediaItemSyncRequest;
    audio_service.MediaItem mediaItem;
    try {
      mediaItem = await (mediaItemResolver?.call(item) ??
          Future.value(_toMediaItem(item)));
    } catch (_) {
      if (_currentMediaItem.isClosed) return;
      mediaItem = _toMediaItem(item);
    }
    if (_currentMediaItem.isClosed || request != _mediaItemSyncRequest) return;
    _currentMediaItem.add(mediaItem);
  }

  /// 上次同步过的应用队列引用（identical 检测，避免每次状态广播
  /// 都重复整表序列化推送）。
  List<QueueItem>? _lastQueueSourceRef;

  final BehaviorSubject<audio_service.PlaybackState> _patchedPlaybackState =
      BehaviorSubject<audio_service.PlaybackState>();
  StreamSubscription<audio_service.PlaybackState>? _innerSubscription;
  audio_service.PlaybackState? _lastInnerState;
  bool _attached = false;

  /// 是否把「引擎 idle」归一化为「暂停态 ready」再对外发布。
  ///
  /// 播放器实例被内存治理释放（[_releasePlayerForMemory]）后，裸 handler 的
  /// stop() 会广播 processingState=idle（原生 STATE_NONE）。OriginOS 据此
  /// 判定“应用已停止播放”，把系统播控卡片按钮置灰、单击转成拉起应用，
  /// 点击根本到不了 Dart（华为/鸿蒙则仍回调 onPlay）。释放实例只是重建链路
  /// 的一步，应用仍有当前曲目可续播，故释放期间置 true：媒体会话保持可点、
  /// 按钮为「播放」；真正起播（收到非 idle 状态）或清空队列时复位 false。
  // 开关状态由模块级 [_idleNormalizationGate] 承载：宿主
  // ([_PlayerNotifier]) 置位、桥接 ([_publish]) 消费与复位，两边必须是同一份。

  /// 订阅被包装 handler 的播放状态并开始发布补丁后的状态。
  /// 必须在替换 SwitchAudioHandler.inner 之前调用一次。
  void attach() {
    if (_attached) return;
    _attached = true;
    _innerSubscription = _innerRef.playbackState.listen(_publish);
  }

  /// 取消订阅（桥接被重建安装时调用，避免旧实例泄漏监听）。
  void detach() {
    _attached = false;
    _innerSubscription?.cancel();
    _innerSubscription = null;
    _bridgeQueue.close();
  }

  /// 收藏/播放模式等自定义按钮状态变化时主动刷新通知（稳定播放中
  /// inner handler 不会再广播新状态，必须由宿主显式触发重发布）。
  void notifyCustomControlsChanged() {
    final last = _lastInnerState;
    if (last != null && !_patchedPlaybackState.isClosed) {
      _publish(last);
    }
  }

  audio_service.MediaControl _favoriteControl() {
    final favorite = favoriteStateResolver?.call() ?? false;
    return audio_service.MediaControl.custom(
      androidIcon: 'drawable/audio_service_favorite${favorite ? '_filled' : ''}',
      label: favorite ? '取消收藏' : '收藏',
      name: 'toggleFavorite',
    );
  }

  audio_service.MediaControl _playModeControl() {
    const icons = [
      'drawable/audio_service_repeat',
      'drawable/audio_service_repeat_one',
      'drawable/audio_service_shuffle',
    ];
    const labels = ['列表循环', '单曲循环', '随机播放'];
    final mode = (playModeResolver?.call() ?? 0).clamp(0, 2);
    return audio_service.MediaControl.custom(
      androidIcon: icons[mode],
      label: labels[mode],
      name: 'cyclePlayMode',
    );
  }

  /// 应用队列同步到媒体会话的条数上限：队列经 Binder 传给
  /// mediaSession.setQueue，事务上限约 1MB，超大歌单（数千首）整表
  /// 推送会触发 TransactionTooLargeException。切歌已改单曲增量
  /// [syncMediaItem]，整表推送仅剩“应用队列本身变化”的场景，且蓝牙
  /// AVRCP 的 now-playing 列表通常只展示前几十条，截断到 50 条足够。
  static const int _maxSyncQueueLength = 50;

  /// 应用队列引用变化时把队列转换并推送到媒体会话。内部 handler
  /// 每次点播（customLoad）都会把自身队列重置为单曲，但媒体会话
  /// 读的是覆写后的 [queue]，不受影响；只有应用队列真正变化
  /// （点播新列表/增删歌）才重新整表推送。
  void _syncQueueIfNeeded() {
    final source = queueSource?.call();
    if (identical(source, _lastQueueSourceRef)) return;
    _lastQueueSourceRef = source;
    if (_bridgeQueue.isClosed) return;
    if (source == null || source.isEmpty) {
      _bridgeQueue.add(const []);
      return;
    }
    final items = [
      for (final item
          in source.take(_maxSyncQueueLength))
        _toMediaItem(item),
    ];
    _bridgeQueue.add(items);
  }

  /// 应用队列项转换为媒体会话的 MediaItem：id 用歌曲路径（与应用
  /// 侧点播定位一致），时长/封面可用时附带，供车机/蓝牙界面展示。
  audio_service.MediaItem _toMediaItem(QueueItem item) {
    final artUri = Uri.tryParse(item.coverUrl ?? '');
    return audio_service.MediaItem(
      id: item.path,
      title: item.title,
      artist: item.artist,
      album: item.album,
      duration: item.durationMs > 0
          ? Duration(milliseconds: item.durationMs)
          : null,
      artUri: (artUri != null && artUri.hasScheme) ? artUri : null,
    );
  }

  @override
  ValueStream<List<audio_service.MediaItem>> get queue => _bridgeQueue;

  @override
  ValueStream<audio_service.MediaItem?> get mediaItem => _currentMediaItem;

  void _publish(audio_service.PlaybackState state) {
    // 【vivo/OriginOS 兼容，必读】播放器实例被内存治理释放
    // （[_releasePlayerForMemory]）时，裸 handler 的 stop() 会广播
    // processingState=idle，原生侧即 STATE_NONE。华为/鸿蒙的系统播控对
    // STATE_NONE 仍会把单击回调给 onPlay；OriginOS 则据此判定“应用已停止
    // 播放”，把卡片按钮置灰、单击转成"拉起应用"，点击根本到不了 Dart——
    // 这正是“华为好使、vivo 单击无反应”的差异来源。
    // 释放实例只是重建链路的一步，应用仍有当前曲目可从原进度续播，因此
    // 把这类 idle 归一化为 ready（暂停态）：媒体会话保持可点、按钮为
    // “播放”，单击才会照常回调 onPlay 进入宿主恢复链。
    // 真正的停止（清空队列/退出）此时 queueIndex 解析为 null，不会被归一化，
    // 通知照常移除。
    var effective = state;
    if (state.processingState == audio_service.AudioProcessingState.idle) {
      if (_idleNormalizationGate.armed && queueIndexResolver?.call() != null) {
        effective = state.copyWith(
          processingState: audio_service.AudioProcessingState.ready,
        );
      }
    } else {
      // 引擎已恢复真实进度状态（loading/ready/completed）：释放期结束，
      // 后续 idle 一律按真实含义上报。
      _idleNormalizationGate.armed = false;
    }
    _lastInnerState = effective;
    _syncQueueIfNeeded();
    // Android 13+（含澎湃 HyperOS）系统媒体卡片按 PlaybackState 分配
    // 按钮槽位：播放/暂停居中、上一首/下一首按 action bits，两个
    // CustomAction 落在最外侧，最终呈
    // [收藏][上一首][播放暂停][下一首][播放模式] 的五键布局；
    // Android 12 及以下的展开视图按 controls 顺序渲染，紧凑视图取
    // 索引 1/2/3（上一首/播放暂停/下一首）。
    final controls = <audio_service.MediaControl>[
      _favoriteControl(),
      audio_service.MediaControl.skipToPrevious,
      effective.playing
          ? audio_service.MediaControl.pause
          : audio_service.MediaControl.play,
      audio_service.MediaControl.skipToNext,
      _playModeControl(),
    ];
    _patchedPlaybackState.add(
      effective.copyWith(
        controls: controls,
        systemActions: {
          ...effective.systemActions,
          // 【vivo/OriginOS 必读】必须显式声明 play/pause 两个 action：
          // OriginOS 的通知栏「播放」键在 state=PAUSED 时，会先按
          // PlaybackState.actions 里的 ACTION_PLAY 判定该键是否可点；
          // 缺这个 bit 时系统把点击解释为「展开/拉起应用」，回调根本
          // 到不了 Dart（与暂停键走了两条不同判定路径，因此出现
          // 「能暂停、不能恢复」）。controls 里虽然带了 MediaControl，
          // 但 systemActions 才是原生 action bits 的来源。
          audio_service.MediaAction.play,
          audio_service.MediaAction.pause,
          audio_service.MediaAction.skipToPrevious,
          audio_service.MediaAction.skipToNext,
        },
        androidCompactActionIndices: const [1, 2, 3],
        // 应用队列下标（蓝牙/车机界面对 now-playing 队列高亮定位；
        // 单曲播放模型的内部下标恒为 0，直接覆盖）。
        queueIndex: queueIndexResolver?.call(),
      ),
    );
  }

  @override
  ValueStream<audio_service.PlaybackState> get playbackState =>
      _patchedPlaybackState;

  /// 通知栏/锁屏/耳机/车机的播放键。
  ///
  /// 不能交给被包装的裸 handler 直接对平台播放器发 play：后台久置
  /// （onTrimMemory ≥ TRIM_MEMORY_BACKGROUND）后宿主会
  /// [_releasePlayerForMemory] 释放播放器实例并置空「音源已就绪」标记，
  /// 此时平台层 play 打在已释放实例上既不报错也不出声——用户侧就是
  /// 「通知栏能暂停、却再也播不起来」。这里统一路由回宿主的
  /// [onPlayPressed]，由它走与软件内播放键完全一致的恢复链
  /// （音源未就绪重走 _playAt、重建窗口挂起补执行、时钟音量校正、
  /// 播放统计结算），恢复能力与软件内点播放严格对齐。
  ///
  /// 防重入（关键）：just_audio 引擎自身的 play()/pause() 在本地补丁包里
  /// 已改为直连裸 handler（见 _JustAudioPlayer.play/pause 的分层隔离
  /// 注释），不会经过本类，因此宿主恢复链里调 _player.play() 不会再回到
  /// 这里成环——这是「修好通知栏、软件内播放反而卡死」那条错误路线的
  /// 结构性规避，不依赖任何布尔守卫。
  @override
  Future<void> play() async {
    // 【诊断锚点】这条日志是「事件到底有没有到达 Dart」的唯一分界线：
    // 通知栏点击后日志里连这一行都没有 → 事件死在原生/媒体会话层，问题
    // 不在宿主恢复链；有这一行而后续无输出 → 死在宿主链的某个静默出口。
    // 没有 adb 时仅靠这条即可二分，必须保留。
    AppLogStore.instance.add(
      '[通知栏按键] 桥收到 play（回调${onPlayPressed == null ? "未注入" : "已注入"}）',
      level: AppLogLevel.info,
    );
    final callback = onPlayPressed;
    if (callback != null) {
      await callback();
      return;
    }
    await super.play();
  }

  @override
  Future<void> pause() async {
    // 与 [play] 对称的入口锚点：只有这一行能证明「暂停键事件到了 Dart」。
    // 日志里 play/pause 只有其一出现时，即可判定丢失发生在原生媒体会话层，
    // 不必再翻宿主恢复链。
    AppLogStore.instance.add(
      '[通知栏按键] 桥收到 pause（回调${onPausePressed == null ? "未注入" : "已注入"}）',
      level: AppLogLevel.info,
    );
    final callback = onPausePressed;
    if (callback != null) {
      await callback();
      return;
    }
    await super.pause();
  }

  /// 车机方向盘/蓝牙耳机的上一首/下一首按键走系统 KeyEvent → onClick
  /// 路径（区别于通知栏按钮直接调 skipToNext）。默认实现最终在下游的
  /// _PlayerAudioHandler 上就地解析虚方法 skipToNext，因单 URL 播放
  /// 模型 hasNext 恒为 false 而变成 no-op，所以必须在桥接层显式拦截
  /// 并路由到注入的切歌回调。
  @override
  Future<void> click([
    audio_service.MediaButton button = audio_service.MediaButton.media,
  ]) async {
    if (button == audio_service.MediaButton.next) {
      final callback = onSkipToNext;
      if (callback != null) {
        await callback();
        return;
      }
    } else if (button == audio_service.MediaButton.previous) {
      final callback = onSkipToPrevious;
      if (callback != null) {
        await callback();
        return;
      }
    }
    await super.click(button);
  }

  @override
  // ignore: must_call_super
  Future<void> skipToNext() async {
    final callback = onSkipToNext;
    if (callback != null) {
      await callback();
      return;
    }
    await super.skipToNext();
  }

  @override
  // ignore: must_call_super
  Future<void> skipToPrevious() async {
    final callback = onSkipToPrevious;
    if (callback != null) {
      await callback();
      return;
    }
    await super.skipToPrevious();
  }

  /// 车机/系统媒体界面点击 now-playing 队列中的歌曲：路由到应用侧
  /// 按队列下标点播（默认实现会在单曲源上做越界 seek，无效）。
  @override
  // ignore: must_call_super
  Future<void> skipToQueueItem(int index) async {
    final callback = onSkipToQueueItem;
    if (callback != null) {
      await callback(index);
      return;
    }
    await super.skipToQueueItem(index);
  }

  /// 通知栏自定义按钮：custom action 经媒体会话回到这里，拦截后路由到
  /// 注入的回调（收藏/播放模式），其余 custom action 原样转发。
  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    switch (name) {
      case 'toggleFavorite':
        final callback = onToggleFavorite;
        if (callback != null) {
          await callback();
          return;
        }
      case 'cyclePlayMode':
        final callback = onCyclePlayMode;
        if (callback != null) {
          await callback();
          return;
        }
    }
    await super.customAction(name, extras);
  }
}

class PlayerNotifier extends SafeStateNotifier<PlaybackState>
    with WidgetsBindingObserver {
  PlayerNotifier(this._ref) : super(const PlaybackState()) {
    // 内存治理 ⑦：播放器实例以收紧缓冲的 load 配置创建（见
    // [_buildLoadConfiguration]，非 final 便于 [_rebuildPlayer] 重建）。
    _player = AudioPlayer(
      handleInterruptions: false,
      audioLoadConfiguration: _buildLoadConfiguration(),
    );
    // 内存治理 ②：封面/歌词图走 Flutter imageCache（天然 LRU）。
    // 条目数放大到 512、字节水位收紧到 48MB：原先 240 条对歌单页远远
    // 不够（一屏 20 条、滚两屏就溢出），LRU 反复抖动导致同一批封面被
    // 反复驱逐-重解码，表现就是"上下滑一次封面又白一遍"。条目给足 +
    // 字节卡死，才能既留住热图又压住内存。
    PaintingBinding.instance.imageCache.maximumSize = 512;
    PaintingBinding.instance.imageCache.maximumSizeBytes = 48 << 20;
    // 内存治理 ⑥⑪⑫：原生 onTrimMemory / Native Heap 监控 / 机型信息。
    _memoryChannel.setMethodCallHandler((call) async {
      try {
        final args =
            call.arguments is Map ? (call.arguments as Map).cast<String, dynamic>() : const <String, dynamic>{};
        switch (call.method) {
          case 'onTrimMemory':
            _nativeIsXiaomi = args['isXiaomi'] == true;
            _nativeIsHonor = args['isHonor'] == true;
            _handleMemoryPressure(
              level: (args['level'] as num?)?.toInt() ?? 80,
            );
            break;
          case 'nativePressure':
            _nativeIsXiaomi = args['isXiaomi'] == true;
            _nativeIsHonor = args['isHonor'] == true;
            _handleNativeHeapPressure();
            break;
          default:
            break;
        }
      } catch (_) {
        // 内存治理回调失败仅影响降级效果，不影响播放。
      }
      return null;
    });
    // 冷启动：Dart handler 安装前原生的 invoke 会静默丢失，注册后主动
    // 拉取一次初始机型信息（⑫ 小米缓冲档位尽早生效）。
    unawaited(_memoryChannel.invokeMethod<Object?>('getInitialInfo').then((v) {
      if (v is Map && v['isXiaomi'] == true) {
        _nativeIsXiaomi = true;
      }
      if (v is Map && v['isHonor'] == true) {
        _nativeIsHonor = true;
      }
    }).catchError((_) {}));
    WidgetsBinding.instance.addObserver(this);
    // Dart 存活心跳：播放与暂停都要覆盖。原生按上报时间推算 Dart 主 isolate
    // 是否停摆，暂停期间也必须持续上报，否则会被写成 crash-freeze 记录。
    _isolateHeartbeatTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      _reportProbeIdle('app-alive');
    });
    // 播放页进出：采样档位在 600ms 粗档与 200ms 细档之间切换，必须重挂
    // position 流才会按新周期取数，同时重启兜底泵使其重新生效。
    PlayerUiActivity.visible.addListener(_handlePlayerUiActivityChanged);
    // 原生浮窗手动拖动结束后回传纵向位置（百分制），写回设置让滑块跟随
    // 实际位置。否则下一次同步会用旧滑块值把浮窗拉回（拖动后复位）。
    // 写回设定会触发 settingsProvider 监听再次同步，但此时原生收到的
    // 位置与已应用值相同，不会造成位置跳动。
    DesktopLyricsBridge.onPositionChanged = (percent) {
      final current = _ref.read(settingsProvider).valueOrNull;
      if (current == null) return;
      if ((current.desktopLyricsVerticalPercent - percent).abs() < 0.5) {
        return;
      }
      unawaited(
        _ref.read(settingsProvider.notifier)
            .setDesktopLyricsVerticalPercent(percent),
      );
    };
    // 原生浮窗关闭按钮被点击：把「桌面歌词」开关同步为关闭（浮窗已由
    // 原生移除），设置页开关与状态保持一致。
    DesktopLyricsBridge.onCloseRequested = () {
      final current = _ref.read(settingsProvider).valueOrNull;
      if (current == null || !current.desktopLyricsEnabled) return;
      unawaited(
        _ref.read(settingsProvider.notifier).setDesktopLyricsEnabled(false),
      );
    };
    // 浮窗操作栏 ⚙ 设置键：打开桌面歌词设置子页。
    // （通知双击自动开歌词的链路已移除：MagicOS 胶囊单击常被拆成两次
    // 广播误入双击分支，无权限时会弹「显示在其他应用上层」授权页。）
    DesktopLyricsBridge.onOpenSettings = _openDesktopLyricsSettings;
    // 冷启动场景：原生 configureFlutterEngine 的补发早于本构造，浮窗
    // 「打开设置」消息曾被暂存——回调就位后补执行（首帧后 push），
    // 否则用户点一次 ⚙ 只拉起 app 停在原页面，要再点一次才能进设置。
    DesktopLyricsBridge.flushPendingAction();
    // 冷启动场景（进程冷启、原生 configureFlutterEngine 执行早于 Dart
    // 的 setMethodCallHandler 安装）：原生不再立即 invoke 补发（通道无
    // 接收端时消息会静默丢失），改由这里在回调全部就位后主动拉取原生
    // 暂存的打开设置/通知双击动作，保证一次命中。
    unawaited(DesktopLyricsBridge.ensureReady());
    // 浮窗操作栏 A-/A+：字号回写设置（设置页滑块跟随 + 持久化）。
    DesktopLyricsBridge.onFontScaleChanged = (size) {
      final current = _ref.read(settingsProvider).valueOrNull;
      if (current == null ||
          (current.desktopLyricsLyricFontSize - size).abs() < 0.5) {
        return;
      }
      unawaited(
        _ref
            .read(settingsProvider.notifier)
            .setDesktopLyricsLyricFontSize(size),
      );
    };
    // 浮窗操作栏锁定键：锁定状态回写设置（设置页开关跟随）。
    DesktopLyricsBridge.onLockedChanged = (locked) {
      final current = _ref.read(settingsProvider).valueOrNull;
      if (current == null || current.desktopLyricsLocked == locked) return;
      unawaited(
        _ref.read(settingsProvider.notifier).setDesktopLyricsLocked(locked),
      );
    };
    // 桌面歌词操作栏播放三键：进程内通道直接控制播放（绕开系统
    // dispatchMediaKeyEvent 的 ROM 后台派发限制）。
    DesktopLyricsBridge.onMediaKey = (action) {
      switch (action) {
        case 'prev':
          unawaited(previous());
        case 'playPause':
          unawaited(toggle());
        case 'next':
          unawaited(next());
      }
    };
    // 统计周期刷写：后台静默化——退后台后暂停刷写（避免后台持续写盘
    // 唤醒），回前台由生命周期回调补刷一次累积时长。
    _statsFlushTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final inBackground =
          lifecycle != null && lifecycle != AppLifecycleState.resumed;
      if (inBackground) return;
      if (state.current != null && state.isPlaying) {
        _flushCurrentPlaybackStats();
      }
    });
    VideoPlaybackSession.progressRevision.addListener(_syncVideoPlaybackState);
    _ref.listen<AsyncValue<AppSettings>>(settingsProvider, (previous, next) {
      final allowOtherAudio =
          next.valueOrNull?.playOtherAudioWithoutInterruption ?? false;
      unawaited(_configureAudioSession(allowOtherAudio));
      // 开关桌面歌词时会直接启动原生浮窗（此时显示“暂无歌词”），
      // 之前发送过隐藏消息的标记已失效，必须重置后重新判定显隐，
      // 否则“软件内不显示桌面歌词”时浮窗会一直停留在“暂无歌词”。
      _desktopLyricsHiddenSent = false;
      _requestDesktopLyricsSync(immediate: true);
      // 音量：设置页滑杆/悬浮窗音量条只写 settings.volume，这里统一下发
      // 有效播放音量到引擎（volumeProvider：开关关闭时恒 1.0，软件音量
      // 由系统音量全权控制）。比较用有效值，开关切换也能即时生效。
      final nextSettings = next.valueOrNull;
      final prevSettings = previous?.valueOrNull;
      if (nextSettings != null) {
        final nextEff = _ref.read(volumeProvider);
        final prevEff = prevSettings == null
            ? null
            : (prevSettings.volumeKeyControlsAppVolume
                ? prevSettings.volume
                : 1.0);
        if (prevEff == null || nextEff != prevEff) {
          unawaited(_applyAppVolume(nextEff));
        }
      }
    });
    // 音效（均衡器/前级/变速变调）：音效页的全部修改都写入
    // effectsProvider，这里桥接到真实播放引擎——普通输出走系统原生
    // 均衡器 + 响度增益（Android）；变速变调走 just_audio 的
    // setSpeed/setPitch（跨平台）；独占输出由 EffectsNotifier 自行下发
    // Rust DSP。此前均衡器误监听 AppSettings 的旧字段（音效页从不写它），
    // 导致普通输出下全部音效无效果。
    _ref.listen<AsyncValue<EffectsSettings>>(effectsProvider, (previous, next) {
      final fx = next.valueOrNull;
      if (fx == null) return;
      final last = previous?.valueOrNull;
      // last 为 null（首次加载）时视为全量变化。
      var eqChanged = last == null ||
          fx.equalizerEnabled != last.equalizerEnabled ||
          fx.preamp != last.preamp;
      if (!eqChanged) {
        final a = fx.gains, b = last.gains;
        eqChanged = a.length != b.length;
        for (var i = 0; !eqChanged && i < a.length && i < b.length; i++) {
          eqChanged = (a[i] - b[i]).abs() > 0.01;
        }
      }
      if (eqChanged) {
        unawaited(_applyEffectsEqualizer(fx));
      }
      final speedChanged = last == null ||
          fx.playbackRate != last.playbackRate ||
          fx.pitchShift != last.pitchShift ||
          fx.preservesPitch != last.preservesPitch;
      if (speedChanged) {
        unawaited(_applyEffectsSpeedPitch());
      }
      unawaited(_syncEffectsOutput(fx));
    });
    // 收藏在播放页/歌曲列表/通知栏任何一处切换时，刷新通知栏收藏
    // 按钮的实心/空心图标（通知栏按钮见 _MediaSessionBridge）。
    _ref.listen<Set<String>>(favoritesProvider, (previous, next) {
      if (!setEquals(previous, next)) _refreshNotificationCustomControls();
    });
    _init();
    _installCarMediaButtonChannel();
    _installNativeMediaLogChannel();
    _installVolumeKeyChannel();
    // 媒体会话音量模式（远程/本地）随设置开关与音量变化同步。
    _subscribeAndroidPlaybackInfo();
    // just_audio_background 的内部 handler 要等首个 AudioPlayer 完成平台
    // 初始化才会挂到 SwitchAudioHandler 上，延迟安装 + 播放时兜底重试。
    // 用可取消的 Timer 而非 Future.delayed：dispose 时取消，避免测试
    // 环境结束时残留 pending timer。
    _bridgeInstallTimer = Timer(const Duration(seconds: 1), () {
      _installMediaSessionBridge();
    });
  }

  _MediaSessionBridge? _mediaSessionBridge;

  /// 延迟安装媒体会话桥接的一次性定时器（构造时启动，dispose 取消）。
  Timer? _bridgeInstallTimer;

  /// 安装媒体会话桥接（见 [_MediaSessionBridge]），让通知栏/锁屏/灵动岛
  /// 显示上一首/下一首按钮，并把蓝牙耳机的切歌按键转发到本播放器。
  /// 幂等：初始化未完成时静默返回，每次点播时兜底重试（播放器重建可能
  /// 把 inner 换回裸 handler，需要重新安装）。
  void _installMediaSessionBridge() {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      // 本地补丁包暴露的内部 SwitchAudioHandler（upstream 0.0.1-beta.17
      // 将其藏在私有变量中，宿主无法干预媒体会话）。
      final handler = xySwitchAudioHandler;
      final current = handler.inner;
      // 播放器实例重建（内存治理释放后新建 AudioPlayer）时，补丁包有意
      // 保留宿主已装的桥接不覆盖；此时桥接包裹的仍是**已 dispose 的旧
      // handler**，它不再广播 PlaybackState，通知栏图标与进度会冻结在释放
      // 前那一帧——用户点播放键得不到任何视觉反馈，与"按键失效"同义。
      // 因此只要活跃裸 handler 换了，就必须按新 handler 重新包裹。
      final activeRaw = xyCurrentPlayerHandler;
      final installed = _mediaSessionBridge;
      if (installed != null &&
          identical(current, installed) &&
          (activeRaw == null || identical(installed._innerRef, activeRaw))) {
        return;
      }
      // 只有 just_audio_background 的内部 handler 就位后才安装，避免把
      // 桥接套在初始空 handler 上，随后又被平台初始化覆盖。必须用补丁包
      // 的类型判断（is）而非 runtimeType 字符串比较：--obfuscate 构建下
      // 类名被混淆，字符串比较恒 false，桥接永远装不上（通知栏五键变
      // 三键的根因）。
      final target = activeRaw ?? (handler.xyInnerPlayerReady ? current : null);
      if (target == null) return;
      _mediaSessionBridge?.detach();
      final bridge = _MediaSessionBridge(target)
        ..mediaItemResolver = _systemMediaItem
        ..onPlayPressed = _handleExternalPlayPressed
        ..onPausePressed = _handleExternalPausePressed
        ..onSkipToNext = next
        ..onSkipToPrevious = previous
        ..queueSource = () {
          return state.queue;
        }
        ..queueIndexResolver = () {
          return state.queueIndex >= 0 ? state.queueIndex : null;
        }
        ..onSkipToQueueItem = playIndex
        ..favoriteStateResolver = () {
          final path = state.current?.path;
          return path != null && _ref.read(favoritesProvider).contains(path);
        }
        ..playModeResolver = () {
          return normalizePlayMode(state.playMode);
        }
        ..onToggleFavorite = _toggleFavoriteFromNotification
        ..onCyclePlayMode = _cyclePlayModeFromNotification
        ..onVolumeKeyDirection = _handleVolumeKeyDirection
        ..onVolumeSet = _handleVolumeSet;
      bridge.attach();
      handler.inner = bridge;
      _mediaSessionBridge = bridge;
      // 桥接就位后按当前开关/音量推送一次媒体会话音量模式（远程音量
      // 模式需要 mediaSession 就绪后才有意义，settings 订阅早于此时
      // 的推送会被 bridge 去重挡掉，这里兜底补推）。
      _syncAndroidPlaybackInfo();
      // 安装完成后立即补推当前曲目与控件状态：桥接安装时序可能晚于
      // 首次起播（just_audio_background 初始化），若此前 syncMediaItem /
      // _publish 已执行但随后被裸 handler 覆盖，这里重推一次，确保
      // PlaybackState.controls / mediaItem / seekBar 完整及时送达
      // （修复鸿蒙/澎湃首次起播媒体卡片缺按钮、封面、进度条）。
      final playingItem = state.current;
      if (playingItem != null) {
        bridge.syncMediaItem(playingItem);
      }
      bridge.notifyCustomControlsChanged();
    } catch (_) {
      // 媒体服务初始化失败时保持未安装，播放时重试。
    }
  }

  /// 通知栏「收藏」按钮：切换当前曲目的收藏状态，并刷新通知图标。
  Future<void> _toggleFavoriteFromNotification() async {
    final item = state.current;
    if (item == null) return;
    await _ref
        .read(favoritesProvider.notifier)
        .toggle(item.path, song: FavoriteSongSnapshot.fromQueueItem(item));
  }

  /// 通知栏「播放模式」按钮：循环切换播放模式（列表循环→单曲循环→
  /// 随机），通知栏按钮图标随新模式刷新。
  Future<void> _cyclePlayModeFromNotification() => cyclePlayMode();

  /// 收藏状态与播放模式变化时刷新通知栏自定义按钮的图标。稳定播放中
  /// inner handler 不会再广播状态，收藏从播放页/列表切换后必须显式触发
  /// 重发布，否则通知栏心形图标会滞后。
  void _refreshNotificationCustomControls() {
    _mediaSessionBridge?.notifyCustomControlsChanged();
  }

  /// 外部（通知栏/锁屏/耳机/车机）播放键的宿主侧处理。
  ///
  /// 1. 引擎实际已在出声时直接返回：避免重复起播打断 DSP 静音时钟接管、
  ///    重置进度，或把接管时置 0 的时钟音量拉回满值；
  /// 2. `state.isPlaying` 与引擎真实状态可能背离（久置后被
  ///    [_releasePlayerForMemory] 释放实例，或重建后事件流残留），此处置信
  ///    引擎侧 `_player.playing`；状态说在播而引擎没在播时先纠正标志，否则
  ///    [toggle] 会命中「暂停」分支，点播放键反而变成暂停；
  /// 3. 其余全部交给 [toggle]：音源未就绪自动重走 [_playAt]（带当前进度）、
  ///    重建窗口内由 [_pendingPlayRequestId] 补执行、起播前校正时钟音量。
  Future<void> _handleExternalPlayPressed() async {
    // 入口即清静音暂停标记：外部播放键的语义就是「要出声」，此前的任何
    // 手动暂停都不该继续压制恢复（旧实现在这里不清，探活与重建的
    // `_manualPause` 守卫会把整条恢复链静默吃掉，用户点多少次都没反应）。
    _manualPause = false;
    // 播放键同样占一次「外部按键」名额：恢复链耗时可能到 1s 以上，期间
    // ROM 会重复派发同一次点击，不记录就会出现同一串点击反复驱动恢复链。
    _lastExternalStalePauseAt = DateTime.now();
    _lastExternalKeyStateAtPress = _player.playing || state.isPlaying;
    AppLogStore.instance.add(
      '[通知栏按键] 播放键：进入宿主恢复链（'
      'current=${state.current?.path ?? "null"}，'
      'enginePlaying=${_player.playing}，'
      'state.isPlaying=${state.isPlaying}，'
      'processing=${_player.processingState}，'
      'isLoading=${state.isLoading}，'
      'rebuilding=$_rebuildingPlayer，'
      'dsp=$_dspPipelineActive/$_dspPipelinePlaying，'
      'prepared=$_preparedSourceRequestId/$_playRequestId）',
      level: AppLogLevel.info,
    );
    if (state.current == null) {
      // 回前台前队列被重建/清空过时 current 可能暂时为空；只要队列还有项
      // 就按原下标重走 _playAt，而不是静默 return（OriginOS 的单击只会来
      // 一次，丢弃即表现为“点了没反应”）。
      final fallbackIndex = state.queueIndex;
      if (fallbackIndex >= 0 && fallbackIndex < state.queue.length) {
        AppLogStore.instance.add(
          '[通知栏按键] 播放键：无当前曲目，按队列下标重载 $fallbackIndex',
          level: AppLogLevel.info,
        );
        await _playAt(fallbackIndex, startPositionSecs: state.position);
      } else {
        AppLogStore.instance.add(
          '[通知栏按键] 播放键：无当前曲目且队列为空，无法恢复',
          level: AppLogLevel.info,
        );
      }
      return;
    }
    if (_player.playing) {
      // 引擎自报在播不等于在出声：AudioSink 静默失活时 playing 仍为 true、
      // 推算时钟照走。用户此刻点播放键，说明他听到的是静音/暂停，这就是
      // 「无声假播」的确证——不再只是挂探活（旧实现的探活判据靠 position
      // 推进量，而假播时推算时钟照常 +1000ms/秒，判据恒不成立，于是整条
      // 链路静默走完、日志一条没有、声音一声不响）。改为直接重建
      // AudioSink，探活只作二次兜底。
      AppLogStore.instance.add(
        '[通知栏按键] 播放键：引擎自报在播但用户点了播放，判定无声假播，直接重建 AudioSink',
        level: AppLogLevel.info,
      );
      await _reattachAudioSink(0, cause: '外部播放键命中引擎自报在播，');
      _scheduleExternalResumeProbe();
      return;
    }
    AppLogStore.instance.add(
      '[通知栏按键] 播放键：引擎未在出声，转入宿主恢复链 '
      '（state.isPlaying=${state.isPlaying}，'
      'processing=${_player.processingState}，'
      'prepared=$_preparedSourceRequestId/$_playRequestId，'
      'loading=${state.isLoading}）',
      level: AppLogLevel.info,
    );
    if (state.isPlaying) {
      state = state.copyWith(isPlaying: false);
    }
    _manualPause = false;
    // 分岔：引擎仍持有本曲音源（ready + 音源就绪标记匹配）时走直连 resume，
    // 不走 [toggle] 的完整切歌链——后者会重新 setAudioSource（后台重新解析
    // 在线流）、重新校验通知权限，任一环节在后台失败都是静默 return，用户
    // 侧就是「点了没反应」。音源未就绪 / 正在重建 / DSP 接管中才回落完整链。
    final itemPath = state.current?.path;
    final dspBusy = _dspPipelineActive && _dspPipelinePlaying;
    if (itemPath != null &&
        !dspBusy &&
        !_rebuildingPlayer &&
        !state.isLoading &&
        _preparedSourceRequestId == _playRequestId &&
        _player.processingState == ProcessingState.ready) {
      AppLogStore.instance.add(
        '[通知栏按键] 播放键：引擎处于暂停态且音源就绪，直连 resume',
        level: AppLogLevel.info,
      );
      await _resumeEngineDirectly(itemPath);
    } else {
      await toggle();
    }
    _scheduleExternalResumeProbe();
  }

  /// 外部播放键的「暂停态直连恢复」：引擎仍在暂停态且音源就绪时，直接把
  /// 引擎推起来，跳过 [_startPlayback]／[_playAt] 的重新赋源环节。
  ///
  /// 后者的每一环都可能在后台上静默失败（重新解析在线流、申请通知权限、
  /// requestId 校验），而暂停→播放本来不需要它们：缓冲还在、位置还在，
  /// 只需要 play()。音量与 DSP 接管按 [_startPlayback] 同样的口径处理。
  Future<void> _resumeEngineDirectly(String itemPath) async {
    final requestId = _playRequestId;
    // 起播前校正时钟音量：DSP 接管期间时钟被置 0，恢复时必须先按
    // 真实音量出声（接管路径随后再静音）。与 [_startPlayback] 同口径，
    // 见 [_restoreClockVolumeBeforeStart]。
    await _restoreClockVolumeBeforeStart(itemPath);
    if (_dspWanted(itemPath)) {
      if (_dspPipelineActive &&
          _dspPipelinePath == itemPath &&
          await isUsbExclusiveActive()) {
        await _ensureDspPipeline(requestId, itemPath);
      } else {
        _pendingDspTakeover = (requestId: requestId, itemPath: itemPath);
      }
    }
    if (requestId != _playRequestId || state.current?.path != itemPath) return;
    _manualPause = false;
    state = state.copyWith(isPlaying: true, isLoading: false, errorMessage: null);
    final playback = _player.play();
    unawaited(_watchPlayback(playback, requestId, itemPath));
  }

  /// 外部播放键恢复后的无声探活（覆盖「非久置」场景的 AudioSink 静默失活）。
  ///
  /// 判据只看引擎是否真的推进，不做任何机型假设：
  /// 1. 恢复后先给 1.6s 启动窗口（解冻 / 重新填充缓冲需要时间）；
  /// 2. 窗口结束仍在播放但 1.2s 内 position 推进不足 300ms，判定为「无声
  ///    假播」（AudioTrack 已 DEAD_OBJECT，ExoPlayer 推算时钟却照走），
  ///    执行 [_reattachAudioSink] 的 pause→seek→play 重建输出单元；
  /// 3. 窗口结束时引擎根本没在播，说明 play 指令丢失，补推一次 play()。
  ///
  /// 关键点：全程不等回前台。旧实现只有生命周期回调里才做这件事，所以在
  /// 后台点通知栏播放只能出声失败，用户被迫进软件。
  void _scheduleExternalResumeProbe() {
    _externalResumeProbeTimer?.cancel();
    final token = ++_externalResumeProbeToken;
    playbackChainLog('[通知栏按键] 探活：已排期 1.6s 后检查（token=$token）');
    _externalResumeProbeTimer = Timer(const Duration(milliseconds: 1600), () {
      if (token != _externalResumeProbeToken) {
        playbackChainLog('[通知栏按键] 探活：token 失效（已被新的点击/暂停取代），放弃');
        return;
      }
      if (_manualPause || _videoMediaBridgeActive || _rebuildingPlayer) {
        playbackChainLog(
          '[通知栏按键] 探活：进入时命中守卫放弃'
          '（manualPause=$_manualPause，videoBridge=$_videoMediaBridgeActive，'
          'rebuilding=$_rebuildingPlayer）',
        );
        return;
      }
      // 仍在加载（重新赋源/缓冲）时放弃探活：起播链自带 12s 看门狗，
      // 这里插手只会对正在缓冲的实例做 pause/seek，制造一次真实断音。
      if (state.isLoading) {
        playbackChainLog('[通知栏按键] 探活：仍在 loading，交给起播链看门狗，放弃');
        return;
      }
      if (!_player.playing) {
        playbackChainLog('[通知栏按键] 探活：1.6s 后引擎仍未在播，补推一次 play()');
        unawaited(_player.play().catchError((Object error) {
          playbackChainLog('[通知栏按键] 探活补推 play() 失败：$error');
        }));
        _externalResumeProbeTimer = Timer(
          const Duration(milliseconds: 1200),
          () {
            if (token != _externalResumeProbeToken) return;
            if (_manualPause || !_player.playing) return;
            _probeExternalResumeProgress(token);
          },
        );
        return;
      }
      _probeExternalResumeProgress(token);
    });
  }

  /// 探活第二阶段：以引擎实时 position 为基准，看窗口内是否真的推进。
  ///
  /// 【判据修正】position 推进量**不能**用来判定是否出声：AudioSink 写失败
  /// （DEAD_OBJECT）属 non-fatal，ExoPlayer 的推算时钟照常 +1000ms/秒，
  /// 所以 1.2s 窗口内 advanced 恒 ≈1200ms，旧阈值「< 300ms 才算假播」
  /// 永远不成立——探活于是每次都静默放过，这正是「点了没反应且日志一条
  /// 没有」的根因。阈值改为 900ms：推进明显慢于实时（时钟被冻结/追帧）
  /// 同样视为异常，而不推进则直接判假播。
  void _probeExternalResumeProgress(int token) {
    final baseMs = _player.position.inMilliseconds;
    _externalResumeProbeTimer = Timer(const Duration(milliseconds: 1200), () {
      if (token != _externalResumeProbeToken) {
        playbackChainLog('[通知栏按键] 探活二段：token 失效，放弃');
        return;
      }
      if (_manualPause || _videoMediaBridgeActive || _rebuildingPlayer) {
        playbackChainLog(
          '[通知栏按键] 探活二段：命中守卫放弃'
          '（manualPause=$_manualPause，videoBridge=$_videoMediaBridgeActive，'
          'rebuilding=$_rebuildingPlayer）',
        );
        return;
      }
      if (state.isLoading) {
        playbackChainLog('[通知栏按键] 探活二段：仍在 loading，放弃');
        return;
      }
      if (!_player.playing) {
        playbackChainLog('[通知栏按键] 探活二段：引擎已不在播，放弃');
        return;
      }
      final advanced = _player.position.inMilliseconds - baseMs;
      if (advanced >= 900) {
        playbackChainLog(
          '[通知栏按键] 探活二段：1.2s 推进 ${advanced}ms，时钟正常，放行',
        );
        return;
      }
      playbackChainLog(
        '[通知栏按键] 探活：在播但 1.2s 内仅推进 ${advanced}ms，'
        '判定无声假播，重建 AudioSink',
      );
      unawaited(_reattachAudioSink(0, cause: '外部播放键探活未推进，'));
    });
  }

  /// 外部暂停键：引擎在出声时走 [toggle] 的暂停分支（含播放统计结算）；
  /// 引擎已停而状态残留「播放中」时只纠正标志，不做无意义调用。
  ///
  /// 【幂等反转】已完全暂停时又收到 pause，判定为 ROM 播控状态残留——
  /// 2026-11-12 vivo 实测：暂停后用户点「播放」，OriginOS 把 action 报成
  /// pause（按钮语义停留在暂停帧，与 [_scheduleMediaSessionRefreshAfterPause]
  /// 记录的「首次状态更新被丢弃」同源但方向相反），整份日志无一条 play
  /// 锚点。暂停态下 pause 无任何语义，唯一合理意图是播放：反转走恢复链。
  ///
  /// 【统一防抖】2026-11-12 X100s 二次实测：暂停/播放**所有**按键都以
  /// pause 形态到达（含反转恢复成功的播放键），于是「每次按键 = 取反当前
  /// 状态」，双击任何按钮都会切两次。
  ///
  /// 【2026-11-20 V2359A 收紧】固定 3s 窗口在真机上过宽：149 条日志里
  /// 11 次点击有 4 次是间隔 1~2s 的真实重按，被当作回声直接丢弃（用户侧
  /// 表现就是「连点没反应」）。现在改为双判据：
  /// 1. 时间窗收到 1200ms（ROM 的按键回声实测都在 300ms 内）；
  /// 2. 窗口内还要求**播放状态与上次按键时一致**——状态已经变了说明上次
  ///    按键生效，本次是用户的新操作，一律放行。
  Future<void> _handleExternalPausePressed() async {
    // 暂停必须作废在飞的恢复探活：否则探活到点后会把刚暂停的播放重新推起来
    // （或被误判成「无声假播」而触发 AudioSink 重建，用户听到一次爆音）。
    _externalResumeProbeTimer?.cancel();
    _externalResumeProbeTimer = null;
    _externalResumeProbeToken++;
    final now = DateTime.now();
    // 「用户感知在播」：引擎与 UI 任一说在播即算在播（两者背离时以更乐观
    // 的一方为准，用于判断上一次按键是否已经生效）。
    final playingNow = _player.playing || state.isPlaying;
    final last = _lastExternalStalePauseAt;
    if (last != null &&
        now.difference(last) < _externalKeyDedupWindow &&
        _lastExternalKeyStateAtPress == playingNow) {
      playbackChainLog(
        '[通知栏按键] 距上次外部按键 ${now.difference(last).inMilliseconds}ms'
        '（<${_externalKeyDedupWindow.inMilliseconds}ms）且状态未变化'
        '（playing=$playingNow），视为重按/回声忽略',
      );
      _scheduleMediaSessionRefreshAfterPause();
      return;
    }
    _lastExternalStalePauseAt = now;
    _lastExternalKeyStateAtPress = playingNow;
    if (_player.playing) {
      await toggle();
      _scheduleMediaSessionRefreshAfterPause();
      return;
    }
    if (!state.isPlaying &&
        !state.isLoading &&
        state.current != null) {
      playbackChainLog(
        '[通知栏按键] 已暂停时收到 pause，判定 ROM 播控残留（实按播放），幂等反转恢复',
      );
      await _handleExternalPlayPressed();
      return;
    }
    if (state.isPlaying || state.isLoading) {
      // 兜底分支不再静默：2026-11-20 日志里出现过「桥收到 pause 之后无任何
      // 判定分支输出」的记录（起播中 isLoading 且引擎未在播），当时无法
      // 判断是被防抖吞掉还是落到这里。
      playbackChainLog(
        '[通知栏按键] 暂停键：落兜底分支（state.isPlaying=${state.isPlaying}，'
        'isLoading=${state.isLoading}，enginePlaying=${_player.playing}），清播放标志',
      );
      state = state.copyWith(isPlaying: false, isLoading: false);
    }
    _scheduleMediaSessionRefreshAfterPause();
  }

  /// 暂停后主动重推播放状态（vivo/OriginOS 专用加固）。
  ///
  /// 暂停瞬间原生侧会收到一次 PlaybackState(PAUSED)，但 OriginOS 的播控
  /// 卡片存在「首次状态更新被丢弃、按钮语义停留在上一帧」的现象：卡片图标
  /// 已经变成播放键，系统内部仍按 PAUSED 前的 actions 处理点击，于是点
  /// 播放被解释为「展开应用」，回调不进入 Dart（日志里连
  /// `[通知栏按键] 桥收到 play` 都没有）。暂停后延迟补推两次幂等状态，
  /// 逼迫系统按最新 controls/systemActions 重建按钮与点击分支。
  void _scheduleMediaSessionRefreshAfterPause() {
    _mediaSessionRefreshTimer?.cancel();
    final token = ++_mediaSessionRefreshToken;
    void push() {
      if (token != _mediaSessionRefreshToken) return;
      _mediaSessionBridge?.notifyCustomControlsChanged();
      _syncAndroidPlaybackInfo();
    }

    _mediaSessionRefreshTimer = Timer(const Duration(milliseconds: 300), () {
      push();
      _mediaSessionRefreshTimer = Timer(
        const Duration(milliseconds: 1500),
        push,
      );
    });
  }

  /// 上一次车机/方向盘按键的触发时间（节流用）。
  DateTime? _lastCarMediaButtonAt;

  /// 媒体按键通道：原生 → Dart 的车机媒体键事件（onMediaButton），
  /// Dart → 原生的播控卡片点击消费（consumeMediaCardClick）。
  static const MethodChannel _mediaButtonChannel = MethodChannel(
    'com.xymusic.mobile/media_buttons',
  );

  /// 消费一次「系统媒体卡片/播控胶囊被点击」的来源标记（见
  /// MainActivity.handleMediaCardClick）。
  ///
  /// vivo OriginOS（Android 16）实测：暂停后点播控卡片的「播放」，系统按暂停
  /// 帧的 actions 把这次点击解析成「展开应用」——拉起 Activity，却一个媒体键
  /// 都不派发。Dart 侧连 `[通知栏按键] 桥收到 play` 锚点都没有，原生侧也没有
  /// onMediaButton 记录，用户看到的就是「只能暂停、不能播放」。
  ///
  /// 这条链路不依赖 ROM 是否派发媒体键：原生侧给 MediaSession 的
  /// sessionActivity 打了来源标记，点击即记时刻；这里回前台时主动拉取一次，
  /// 命中就把这次点击还原成一次播放请求。原生侧读后即清，一次点击只驱动一次。
  ///
  /// 只在「引擎与状态双双不在播放」时才恢复：卡片点击本身也包含「进应用
  /// 看看」的语义，正在出声时不得打断播放。
  Future<void> _consumeMediaCardClick() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    int elapsedMs;
    try {
      elapsedMs = await _mediaButtonChannel.invokeMethod<int>(
            'consumeMediaCardClick',
          ) ??
          -1;
    } catch (_) {
      // 通道未就绪（极早期的 resumed）/原生未实现时静默跳过。
      return;
    }
    if (elapsedMs < 0) return;
    final enginePlaying = _player.playing;
    final statePlaying = state.isPlaying;
    AppLogStore.instance.add(
      '[播控卡片] 回前台命中媒体卡片点击（${elapsedMs}ms 前），'
      'enginePlaying=$enginePlaying，state.isPlaying=$statePlaying，'
      'current=${state.current?.path ?? "null"}',
      level: AppLogLevel.info,
    );
    if (enginePlaying || statePlaying) {
      AppLogStore.instance.add(
        '[播控卡片] 当前在播，卡片点击按「进应用查看」处理，不打断播放',
        level: AppLogLevel.info,
      );
      return;
    }
    // 冷启动时序：resumed 可能早于 _init() 的会话持久化恢复完成，此刻队列
    // 还是空的，直接调恢复链只会打一条「队列为空，无法恢复」然后放弃——
    // 用户侧依旧「点了没反应」。这里给队列最多 2s 的填充窗口（250ms 一探），
    // 超时后再交给恢复链做最终判定（它自己会记日志说明为什么没起来）。
    for (var i = 0; i < 8; i++) {
      if (state.current != null || state.queue.isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await _handleExternalPlayPressed();
  }

  /// 原生媒体事件日志回流（见 AudioService.btnLog）。
  ///
  /// 现场拿不到 adb，反查「事件死在原生还是死在 Dart」只能依赖 App 内导出
  /// 的日志。把原生的 onStartCommand / onMediaButtonEvent / onPlay / onPause /
  /// onCustomAction 锚点同步进 AppLogStore，导出的日志里就能直接看出断点。
  void _installNativeMediaLogChannel() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    const channel = MethodChannel('com.xymusic.mobile/native_media_log');
    channel.setMethodCallHandler((call) async {
      if (call.method != 'log') return;
      final msg = call.arguments as String?;
      if (msg == null || msg.isEmpty) return;
      AppLogStore.instance.add(msg, level: AppLogLevel.info);
    });
  }

  /// 车机/方向盘媒体按键兜底通道（见 MainActivity.dispatchKeyEvent）：
  /// 部分车机 ROM 不把媒体键交给 MediaSession，而是直接注入前台
  /// Activity。原生层拦截后经此通道转发到 Flutter，路由到播放控制。
  /// 标准 Android 上活跃媒体会话优先消费这些按键（走上面的桥接），
  /// 不会走到这里，因此不会重复触发。
  void _installCarMediaButtonChannel() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _mediaButtonChannel.setMethodCallHandler((call) async {
      if (call.method != 'onMediaButton') return;
      final action = call.arguments as String?;
      if (action == null) return;
      final now = DateTime.now();
      final last = _lastCarMediaButtonAt;
      // 200ms 节流：避免按键在 Activity 与媒体会话两条链路上重复触发，
      // 或车机按键连发导致连续切歌。
      if (last != null &&
          now.difference(last) < const Duration(milliseconds: 200)) {
        return;
      }
      _lastCarMediaButtonAt = now;
      // 【锚点日志】vivo/OriginOS 会把通知栏媒体键以 keyEvent 注入前台
      // Activity（走本通道而非 MediaSession 桥接），2026-11-12 vivo 日志里
      // 暂停成功、播放没反应且全程零日志——没有这行就无法区分「事件没到」
      // 和「到了没处理」。必须保留。
      AppLogStore.instance.add(
        '[媒体键通道] onMediaButton action=$action',
        level: AppLogLevel.info,
      );
      switch (action) {
        case 'next':
          await next();
          break;
        case 'previous':
          await previous();
          break;
        case 'playPause':
        case 'play':
        case 'pause':
        case 'stop':
          // 统一路由到外部按键处理链（带日志锚点、假播重建、暂停态直连
          // 恢复）。旧实现 `case 'play': if (!state.isPlaying) await
          // toggle()` 有一个静默黑洞：AudioSink 失活假播时 state.isPlaying
          // 仍为 true（推算时钟照走、playing 事件未清），此时 isPlaying
          // 恒为 true、连日志都没有；而同通道的暂停走 toggle 暂停分支
          // （无响但能停）——正是 vivo「暂停可以、播放没反应、日志零
          // 痕迹」的组合。
          //
          // 2026-11-20 起改为意图直通：原生 dispatchKeyEvent 已经把标准键码
          // 正向翻译成语义（126→play、127→pause、85/79→playPause），
          // action=='play' 就是「用户要播放」，不能再因为 enginePlaying
          // 为真就翻成暂停（引擎自报在播的无声假播恰恰需要走播放链重建）。
          final wantsPause = action == 'pause' || action == 'stop';
          final wantsPlay = action == 'play';
          if (wantsPlay) {
            await _handleExternalPlayPressed();
          } else if (wantsPause || _player.playing) {
            await _handleExternalPausePressed();
          } else {
            await _handleExternalPlayPressed();
          }
          break;
        case 'fastForward':
          await seek(state.position + 10);
          break;
        case 'rewind':
          await seek(max(0, state.position - 10));
          break;
      }
    });
  }

  /// 上一次音量键事件的触发时间（长按连发节流用）。
  DateTime? _lastVolumeKeyAt;

  /// 音量键应用内音量通道（见 MainActivity.dispatchKeyEvent）：设置
  /// “音量键调节应用内音量”开启时，原生层把前台的音量键转发到这里，
  /// 只调本应用播放音量（0–1），不动系统媒体音量。长按音量键会连发
  /// ACTION_DOWN，节流避免音量跳变过快。
  void _installVolumeKeyChannel() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    const channel = MethodChannel('com.xymusic.mobile/volume_keys');
    channel.setMethodCallHandler((call) async {
      if (call.method != 'onVolumeKey') return;
      final direction = call.arguments as String?;
      await _handleVolumeKeyDirection(direction);
    });
  }

  /// 音量键方向统一处理（前台 dispatchKeyEvent 拦截 + MediaSession 远程
  /// 音量模式两条链路共用）：±5% 步进应用内音量，长按连发 120ms 节流，
  /// 并发 OSD 反馈。
  Future<void> _handleVolumeKeyDirection(String? direction) async {
    if (direction != 'up' && direction != 'down') return;
    final now = DateTime.now();
    final last = _lastVolumeKeyAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 120)) {
      return;
    }
    _lastVolumeKeyAt = now;
    final current = _ref.read(volumeProvider);
    final target =
        (direction == 'up' ? current + .05 : current - .05).clamp(0.0, 1.0);
    if ((target - current).abs() < .001) return;
    await setAppVolume(target);
    // 供应用根节点显示“应用音量 xx%”的 OSD 反馈。
    _ref.read(volumeKeyOscProvider.notifier).state = target;
  }

  /// 音量面板绝对值（MediaSession 远程音量模式）：面板拖动/按键直达值
  /// 直接写应用内音量（不节流、不 OSD——面板本身已是可见反馈）。
  Future<void> _handleVolumeSet(int volumeIndex) async {
    final target = (volumeIndex / 100).clamp(0.0, 1.0);
    await setAppVolume(target);
  }

  /// 同步媒体会话音量模式：始终保持本地（LOCAL）模式——物理音量键在
  /// 任何界面（前台/后台/锁屏/悬浮窗）都由系统直接调节系统媒体音量，
  /// 不再切远程音量模式把按键转发为应用内音量。系统音量对应用响度的
  /// 影响由播放链路自然叠加（单向影响、不同步改写应用内音量）。
  void _syncAndroidPlaybackInfo() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _mediaSessionBridge?.pushAndroidPlaybackInfo(false, 1.0);
  }

  /// settings 变化时维持本地音量模式（幂等，重复 push 会被去重）。
  void _subscribeAndroidPlaybackInfo() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _ref.listen(settingsProvider, (_, _) {
      _mediaSessionBridge?.pushAndroidPlaybackInfo(false, 1.0);
    });
  }

  /// 设置应用内音量（音量键通道使用）：只写设置，真正的下发由
  /// settingsProvider 监听统一完成——音量键与设置页滑杆因此走同一条
  /// 路径，避免两处各自下发导致设置页调节无效。
  Future<void> setAppVolume(double v) async {
    await _ref.read(settingsProvider.notifier).setVolume(v.clamp(0.0, 1.0));
  }

  /// 把应用内音量下发到播放引擎。
  ///
  /// - DSP 管线出声期间：真实音量由 Rust 管线下发，静音时钟保持 0；
  /// - 视频桥接期间：播放器保持 0（画面自带伴音），桥接结束时恢复；
  /// - 其余情况：直接设 just_audio 播放器音量。
  Future<void> _applyAppVolume(double v) async {
    final clamped = v.clamp(0.0, 1.0);
    if (_dspPipelineActive) {
      try {
        // 乘过渡增益并走管线串行通道：音量键/滑杆在淡化途中不会把
        // 淡出/淡入曲线直接抹平，帧序也不会与过渡 ticker 乱序落地。
        await _pipelineVolumeWriter.write(clamped * _transitionEngine.gain);
      } catch (_) {}
      return;
    }
    if (!_videoMediaBridgeActive) {
      // 走串行通道并乘过渡增益：
      // - 乘增益，音量键/滑杆在淡化途中不会把淡出/淡入直接抹平；
      // - 走通道，用户调音量与淡化帧不会乱序落地（旧帧反超新值会把引擎
      //   留在静音，而变量看着一切正常）。
      await _clockVolumeWriter.write(clamped * _transitionEngine.gain);
    }
  }

  final Ref _ref;

  static const _androidAudioEffectsChannel =
      MethodChannel('com.ryanheise.just_audio.methods');
  String? _requestedInlineAnimeParams;
  Future<bool>? _inlineAnimeConfiguration;
  bool _inlineAnimeActive = false;
  int _effectsOutputRevision = 0;

  // 惜梦广场音效本身在 Media3 输出前处理 PCM。叠加仅 Rust 支持的
  // 应用内混响或空间音效时，整条效果链仍交给共享 DSP，避免重复处理。
  String? _inlineAnimeParams(EffectsSettings fx) =>
      fx.hasAnimeEffect &&
          !fx.bypass &&
          fx.reverbKind == 'none' &&
          fx.spatialMode == 'none'
      ? fx.animeParams
      : null;

  Future<bool> _configureInlineAnime(String? params) async {
    try {
      return await _androidAudioEffectsChannel.invokeMethod<bool>(
            'xySetAnimeFx',
            {'params': params},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _syncEffectsOutput(EffectsSettings fx) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final revision = ++_effectsOutputRevision;
    final params = _inlineAnimeParams(fx);
    if (_inlineAnimeConfiguration == null || params != _requestedInlineAnimeParams) {
      _requestedInlineAnimeParams = params;
      _inlineAnimeConfiguration = _configureInlineAnime(params);
    }
    final configured = await _inlineAnimeConfiguration ?? false;
    if (revision != _effectsOutputRevision) return;
    _inlineAnimeActive = configured && params != null;
    if (!_requiresSharedDsp(fx)) {
      _dspTakeoverTimer?.cancel();
      _dspDeferredTakeoverTimer?.cancel();
      _pendingDspTakeover = null;
      await _stopDspPipeline(restoreAfterStop: true);
    } else if (_dspPipelineActive) {
      await _pushDspSoundEffect();
    } else if (state.isPlaying) {
      _scheduleDspTakeover();
    }
  }

  bool _requiresSharedDsp(EffectsSettings? fx) {
    if (fx == null || (_inlineAnimeActive && _inlineAnimeParams(fx) != null)) {
      return false;
    }
    // 变速和变调已有播放器自己的 PCM 处理。仅在需要完整音效链时
    // 启动共享 DSP，单独拖动音调不切换出声的播放器。
    return fx.equalizerEnabled ||
        fx.reverbKind != 'none' ||
        fx.spatialMode != 'none' ||
        fx.hasAnimeEffect;
  }

  bool _dspWanted(String itemPath) {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android ||
        _videoMediaBridgeActive) {
      return false;
    }
    if (!_requiresSharedDsp(_ref.read(effectsProvider).valueOrNull)) {
      if (_dspEffectsOffLogPath != itemPath) {
        _dspEffectsOffLogPath = itemPath;
        playbackChainLog('[DSP] 使用播放器 PCM 输出: $itemPath');
      }
      return false;
    }
    if (_dspStreamUrl != null) {
      // A4：同一在线流只登记一次（本方法被延迟接管、看门狗、音效防抖
      // 多处调用，逐次打印会把链路日志刷成噪音，掩盖真正的失败点）。
      final logUrl = _dspStreamUrl;
      if (_dspTakeoverLogUrl != logUrl) {
        _dspTakeoverLogUrl = logUrl;
        playbackChainLog('[DSP] 在线流延迟接管: $logUrl');
      }
    }
    return true;
  }

  /// 播放中开启高级音效时的接管防抖：音效滑条会连续触发监听，若每次
  /// 都立即重建管线（Rust 侧 stop + 重开 AAudio 流）会爆音/卡顿；等
  /// 300ms 静置窗后再接管一次。接管前复核播放态与音效状态，避免与
  /// 用户后续操作（暂停/关闭音效/切歌）竞争。
  void _scheduleDspTakeover() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    if (_videoMediaBridgeActive) return;
    _dspTakeoverTimer?.cancel();
    _dspTakeoverTimer = Timer(const Duration(milliseconds: 300), () {
      _dspTakeoverTimer = null;
      if (_dspPipelineActive || !state.isPlaying) return;
      final path = state.current?.path;
      if (path == null) return;
      // 默认接管：只要播放中且管线不在出声（含失败冷却过期后的重试），
      // 就重新接管一次，避免一次失败后整段播放都退回无音效的原生输出。
      unawaited(_ensureDspPipeline(_playRequestId, path));
    });
  }

  /// 起播后延迟接管 DSP 管线：just_audio 首次 ready（起播已拿到最小缓冲）
  /// 后再启动 Rust 管线，避免其流缓存下载与 ExoPlayer 的首次缓冲争抢带宽
  /// （见 [_startPlayback] 中登记待办处）。
  void _scheduleDeferredDspTakeover() {
    final pending = _pendingDspTakeover;
    if (pending == null) return;
    _pendingDspTakeover = null;
    if (pending.requestId != _playRequestId ||
        state.current?.path != pending.itemPath ||
        !_dspWanted(pending.itemPath) ||
        _dspPipelineActive) {
      return;
    }
    // 在线流给 ExoPlayer 拉出缓冲领先量后再让管线进场：接管下载从当前
    // 进度位置开始追实时，领先量越大静音切换窗口越短。此前固定 3s
    // （荣耀再 +2s）是「切歌后音效慢好几秒才起效」的主项之一——压到
    // 1.5s（荣耀 +0.6s）：接管后的进度对齐轮询（见
    // [_takeOverDspInBackground]）已经保证不回跳，提前进场只是把「无音效
    // 时钟独奏」的窗口缩短；带宽争抢由对齐轮询吸收，不再依赖固定等待。
    // 本地文件建流即就绪无需等待。
    final baseDelay = _dspStreamUrl != null ? 1500 : 800;
    final delay =
        _dspStreamUrl != null && _nativeIsHonor ? baseDelay + 600 : baseDelay;
    _dspDeferredTakeoverTimer?.cancel();
    _dspDeferredTakeoverTimer = Timer(Duration(milliseconds: delay), () {
      _dspDeferredTakeoverTimer = null;
      if (pending.requestId != _playRequestId ||
          state.current?.path != pending.itemPath ||
          _dspPipelineActive ||
          !state.isPlaying) {
        playbackChainLog(
          '[DSP] 延迟接管到期待办失效: 切歌=${pending.requestId != _playRequestId || state.current?.path != pending.itemPath}, '
          '已激活=$_dspPipelineActive, 未播放=${!state.isPlaying}',
        );
        return;
      }
      unawaited(_takeOverDspInBackground(pending.requestId, pending.itemPath));
    });
  }

  /// 起播/恢复播放前确保 DSP 管线与当前曲目一致（[_startPlayback] 调用）。
  ///
  /// - 管线存活且属于当前曲：保持（播放/暂停由 playerStateStream 同步）。
  /// - 管线已退出（曲终 EOF/断流）或属于旧曲：按当前进度重启。
  /// - 未激活且需要接管：静音时钟后启动，失败则恢复时钟音量回退原生输出。
  Future<void> _ensureDspPipeline(int requestId, String itemPath) async {
    if (!_dspWanted(itemPath)) return;
    if (_dspPipelineActive &&
        _dspPipelinePath == itemPath &&
        await isUsbExclusiveActive()) {
      // 管线存活且属于当前曲：校正漂移。视频桥恢复等路径会把静音时钟
      // seek 回歌曲进度而管线仍停在旧位置，超出阈值时补一次 seek，
      // 后续 play()/pause() 事件照常同步播放态。
      // 漂移校正阈值必须与接管对齐容差（0.3s）同口径：存活期 UI 位置已
      // 由管线驱动，但「与原曲进度的偏差」仍会被这里放过——阈值 1.5s 时
      // 一首歌最多可以整体偏后 1.5s 都不修，听感就是「声音比歌词慢」。
      try {
        final pipelinePos = await getUsbExclusivePositionSecs();
        if ((pipelinePos - state.position).abs() > 0.3) {
          await seekUsbExclusive(
            timeSecs: state.position,
            isPlaying: state.isPlaying,
          );
        }
      } catch (_) {}
      return;
    }
    final ok = await _startDspPipeline(
      itemPath: itemPath,
      startAtSecs: state.position,
      isPlaying: true,
      // 建流期间时钟继续出声：管线静音建流，进度对齐后交叉淡变接管
      // （原实现建流即以真实音量从 startAtSecs 出声，且不 seek——
      // 静音时钟后听感回跳到旧进度且音画永久错位）。
      startMuted: true,
    );
    if (requestId != _playRequestId) return;
    if (!ok) {
      try {
        // 接管失败：保持原生输出，按「当前时钟音量」补写（含过渡增益与
        // 串行通道，避免与淡化帧乱序落地）。
        await _writeClockVolume();
      } catch (_) {}
      return;
    }
    // 对齐 + 交叉淡变接管；对齐超时由 helper 内部放弃接管保持原生输出。
    await _alignPipelineAndFadeIn(requestId, itemPath);
  }

  /// 后台启动 DSP 管线并在就绪后完成接管（不阻塞 play()）。
  ///
  /// 起播时静音时钟先以真实音量立即出声，管线在后台建流；就绪后把管线
  /// 定位到时钟当前进度、恢复管线音量并静音时钟，既避免「从头重放」的
  /// 错位，也避免两路同时出声。接管失败时保持原生输出。
  Future<void> _takeOverDspInBackground(int requestId, String itemPath) async {
    final ok = await _startDspPipeline(
      itemPath: itemPath,
      startAtSecs: state.position,
      isPlaying: true,
      // 建流即静音：时钟还在出声，等对齐进度后再恢复真实音量。
      startMuted: true,
    );
    if (requestId != _playRequestId || state.current?.path != itemPath) {
      // 请求已过期（用户已切歌）：若刚启动的管线仍属于这首旧曲则回收，
      // 避免旧曲管线在新曲准备期间继续出声；已被新曲接管时不动它。
      if (ok && _dspPipelineActive && _dspPipelinePath == itemPath) {
        unawaited(_stopDspPipeline());
      }
      return;
    }
    if (!ok) {
      // 接管失败：静音时钟已按真实音量出声，保持原生输出即可。
      // 注意起播时 startMuted=true 已把时钟静音——此处不恢复音量就是
      // 无声（vivo 无声问题的第二个漏洞），必须交还出声权。
      playbackChainLog('[DSP] 后台接管未成功，保持原生输出');
      _dspOwnsAudible = false;
      try {
        await _writeClockVolume();
      } catch (_) {}
      return;
    }
    // 管线建流耗时期间时钟已推进：先对齐进度（见
    // [_alignPipelineAndFadeIn]）再交叉淡变完成接管。
    await _alignPipelineAndFadeIn(requestId, itemPath);
  }

  /// 接管收尾：等待管线播放位置追上时钟，再切换输出。
  /// 交叉淡变（管线 0→目标音量、时钟 目标→0）完成接管。
  ///
  /// 【回跳修复】seekUsbExclusive 只是下发命令、立即返回：音频线程收到
  /// 后还要重新拉流/冲刷缓冲，期间管线仍在 startAtSecs（接管发起时刻
  /// 的旧进度）出声。原实现（后台接管路径）命令一发就淡变、时钟随即
  /// 静音——听感进度直接拽回建流耗时的秒数；而 [_ensureDspPipeline]
  /// 路径此前干脆不 seek，静音时钟后管线从旧位置出声，回跳 + 音画
  /// 永久错位。追不上（慢源反复重拉）最多补发 3 次 seek，仍不齐则放弃
  /// 本次接管保持原生输出——宁可本曲暂无音效，也不让进度回跳。
  Future<void> _alignPipelineAndFadeIn(int requestId, String itemPath) async {
    var aligned = false;
    var seeks = 0;
    var lastSeekAt = DateTime.now();
    var waitedMs = 0;
    // 立即追发第一条 seek（管线建流耗时期间时钟已走远）。
    try {
      await seekUsbExclusive(
        timeSecs: state.position,
        isPlaying: state.isPlaying,
      );
    } catch (_) {}
    while (waitedMs < 8000 && requestId == _playRequestId &&
        _dspPipelineActive && _dspWanted(itemPath)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      waitedMs += 200;
      double pipelinePos;
      try {
        pipelinePos = await getUsbExclusivePositionSecs();
      } catch (_) {
        break; // 管线线程已退出：交给看门狗/失败冷却路径处理
      }
      // 对齐用原生播放器当前位置，避开 UI 更新的采样延迟。
      // 允许少量设备缓冲差异，接管后的逐字歌词直接跟 DSP 的出声位置。
      final clockPos = _player.position.inMilliseconds / 1000.0;
      if (pipelinePos.isFinite && pipelinePos >= 0 &&
          (pipelinePos - clockPos).abs() <= 0.45) {
        aligned = true;
        break;
      }
      final sinceSeek = DateTime.now().difference(lastSeekAt).inMilliseconds;
      if (seeks < 3 && sinceSeek >= 1200) {
        try {
          await seekUsbExclusive(
            timeSecs: state.position,
            isPlaying: state.isPlaying,
          );
          seeks++;
          lastSeekAt = DateTime.now();
        } catch (_) {}
      }
    }
    if (requestId != _playRequestId || state.current?.path != itemPath) {
      return;
    }
    if (!_dspPipelineActive || !_dspWanted(itemPath)) return;
    if (!aligned) {
      playbackChainLog(
        '[DSP] 管线进度对齐超时（seeks=$seeks），放弃接管保持原生输出（避免回跳）',
        level: AppLogLevel.info,
      );
      _dspOwnsAudible = false;
      _posHook('对齐超时-放弃接管');
      unawaited(_stopDspPipeline());
      // B5 同口径：本曲不再重试接管，避免慢源上反复建流/seek 的抖动。
      _dspSkipTakeoverRequestId = _playRequestId;
      return;
    }
    // B6：接管瞬间原本是「管线音量直接拉到目标值 + 时钟音量直接清零」，
    // 两路硬切会在听感上留下一下突变（荣耀/蓝牙链路上尤其明显）。改为
    // 120ms 互补交叉淡变：管线 0→目标、时钟 目标→0，总响度近似不变。
    // 淡变吞异常永不失败，先翻转再淡变：避免任何 await 间隙被诊断误判
    // 为「建流中」而跳过歌曲过渡。
    _dspOwnsAudible = true;
    unawaited(_setClockCaptureExcluded(true));
    await _crossFadeTakeoverVolume();
    _posHook('接管翻转为出声');
    await _syncPositionFromDspPipeline();
  }

  /// B6：接管音量交叉淡变（6 步 × 20ms）。任一路下发失败立即落到终态，
  /// 保证不会停在半音量；异常不抛出，接管结果不受影响。
  Future<void> _crossFadeTakeoverVolume() async {
    final target = _ref.read(volumeProvider).clamp(0.0, 1.0);
    const steps = 6;
    try {
      for (var i = 1; i <= steps; i++) {
        final t = i / steps;
        if (!_dspOwnsAudible || !_dspPipelineActive) return;
        await setUsbExclusiveVolume(volume: target * t);
        if (!_dspOwnsAudible || !_dspPipelineActive) return;
        // 走串行通道：与淡化帧共用一条下发队列，避免陈旧帧反超把时钟
        // 留在非 0 音量（与管线同时出声）或留在 0（真·静音）。
        await _clockVolumeWriter.write(target * (1 - t));
        if (i < steps) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
    } catch (_) {
      try {
        await setUsbExclusiveVolume(volume: target);
      } catch (_) {}
      if (!_dspOwnsAudible || !_dspPipelineActive) return;
      try {
        await _clockVolumeWriter.write(0.0);
      } catch (_) {}
    }
  }

  /// 启动 Rust 共享模式 DSP 管线。返回是否成功接管。
  Future<bool> _startDspPipeline({
    required String itemPath,
    required double startAtSecs,
    required bool isPlaying,
    bool startMuted = false,
  }) async {
    if (!_dspWanted(itemPath)) return false;
    // A3：冷却按失败原因分类，且只压制「同一首、同一次起播请求」的重复
    // 重建。原实现成功与否都记 60s 一刀切冷却且与请求无关，一次瞬时
    // 失败（OpenSL 资源占用、建流超时）会让整首歌甚至切歌后 60s 内
    // 全部退回无音效的原生输出。
    final failUntil = _dspFailUntil;
    if (failUntil != null &&
        DateTime.now().isBefore(failUntil) &&
        _dspFailRequestId == _playRequestId) {
      playbackChainLog(
        '[DSP] 冷却期内跳过接管（剩'
        '${failUntil.difference(DateTime.now()).inSeconds}s）',
      );
      return false;
    }
    // B5：本曲「续播接管」已失败过 → 不再重试，保持原生输出。
    if (_dspSkipTakeoverRequestId == _playRequestId) {
      return false;
    }
    // DSP 源信息由各音源设置点记录（本地文件/在线直链）。
    final streamUrl = _dspStreamUrl;
    final localPath = _dspLocalPath;
    if (streamUrl == null && localPath == null) {
      // content://（SAF/网盘直链等 Rust 无法直读的源）没有可直读地址，
      // 管线不接管，保持在原生输出。
      playbackChainLog('[DSP] 无可直读播放源（$itemPath），不接管，走原生输出');
      return false;
    }
    // 【无声修复·关键】重建/换曲接管链启动前先交还出声权：上一首交叉淡
    // 变遗留的 _dspOwnsAudible=true（时钟静音态）若不清除，startOnce 内部
    // 会先停掉旧管线——此刻时钟静音、新管线还在建流，慢网上十几秒双路
    // 全无声（vivo「播两秒就没声」根因：12:03:40 接管 → 12:04:05 建流
    // 成功，中间 25s 无声）。交还后时钟以用户音量继续出当前曲的原生
    // 输出，管线静音建流，对齐完成后交叉淡变接管——任何时刻至少一路
    // 在响。注意必须放在所有 return false 守卫之后：冷却/跳过路径下旧
    // 管线仍在出声，不能误清。
    if (_dspOwnsAudible) {
      _dspOwnsAudible = false;
      _posHook('重建管线-交还出声权');
      try {
        await _writeClockVolume();
      } catch (_) {}
    }
    try {
      final fx = _ref.read(effectsProvider).valueOrNull ?? const EffectsSettings();
      // 【N3】流缓存落盘竞态：Rust 侧建流后才开始写流缓存，管线启动抢先
      // 读到不存在的文件。2026-11-04 荣耀日志里 16:15:09.298「LX返回假
      // 音质」后 3 秒即出现
      // `16:15:12.038 [DSP] 共享管线启动失败(60s冷却)… 流缓存读取失败:
      //  No such file or directory (os error 2)`，属时序竞态而非资源/
      // 网络/编解码故障。这里先等一拍（让缓存确认落盘）再重试一次，仍
      // 失败才进入失败分支。
      Future<String> startOnce() => startUsbExclusivePlayback(
        path: streamUrl ?? localPath!,
        deviceId: -1,
        // 后台接管时以 0 音量建流，避免与仍在出声的静音时钟重叠。
        volume: startMuted ? 0.0 : _ref.read(volumeProvider),
        startTimeSecs: startAtSecs,
        isPlaying: isPlaying,
        volumeBalanceGain: 1.0,
        equalizerSettingsJson: jsonEncode(fx.toEqualizerRustJson()),
        soundEffectSettingsJson: jsonEncode(_dspSoundEffectJson(fx)),
        sharedMode: true,
        streamCacheUrl: streamUrl,
        streamCacheHeadersJson: _dspStreamHeaders == null
            ? null
            : jsonEncode(_dspStreamHeaders!),
      );
      var deviceName = '';
      var cacheRaceRetried = false;
      for (var attempt = 0; ; attempt++) {
        try {
          deviceName = await startOnce();
          break;
        } catch (error) {
          final race = _isDspStreamCacheRaceError(error.toString());
          if (!race || attempt >= 1) {
            rethrow;
          }
          cacheRaceRetried = true;
          playbackChainLog(
            '[DSP] 流缓存尚未落盘（启动竞态），等待 400ms 后重试一次（不计冷却）',
            level: AppLogLevel.info,
          );
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      }
      if (!_dspWanted(itemPath)) {
        await stopUsbExclusivePlayback();
        return false;
      }
      _dspPipelineActive = true;
      _dspPipelinePath = itemPath;
      _dspPipelinePlaying = isPlaying;
      dspPipelineOwnsEffects = true;
      _dspOwnsAudible = false; // 对齐+淡变完成后才真正成为出声源
      _posHook('管线激活-待对齐');
      _startDspWatchdog();
      // B1：接管成功后开始轮询缓冲饥饿（Rust BufferedMonitor 早已暴露，
      // 此前 Dart 侧零调用，饥饿灌静音块在链路日志里完全不可见）。
      _startBufferedStarvationMonitor();
      playbackChainLog(
        '[DSP] 共享管线接管成功: $deviceName, '
        'anime参数=${_ref.read(effectsProvider).valueOrNull?.animeEffectId ?? '无'}'
        '${cacheRaceRetried ? '（缓存竞态重试后成功）' : ''}',
      );
      return true;
    } catch (error) {
      // A3：按失败原因给冷却时长（资源类瞬时占用 10s / 网络 20s /
      // seek 30s / 其他 60s），并把冷却绑定到本次起播请求。
      final message = error.toString();
      // 【N3】冷却计数与打点分离：缓存落盘竞态属时序问题，重试后仍失败
      // 也只记一条 INFO，不写 _dspFailUntil / _dspFailRequestId——否则一次
      // 竞态就让整首歌（乃至切歌后）退回无音效的原生输出，且日志里被
      // 误报成 ERROR 级故障。真正的资源/网络/编解码失败仍照 A3 记冷却
      // 并保持 ERROR。
      final cacheRaceFailure = _isDspStreamCacheRaceError(message);
      final cooldown = cacheRaceFailure ? 0 : _dspCooldownSecondsFor(message);
      if (!cacheRaceFailure) {
        _dspFailUntil = DateTime.now().add(Duration(seconds: cooldown));
        _dspFailRequestId = _playRequestId;
      }
      // B5：在线流从中间位置续播的接管，Rust 侧要重新拉流 + seek，超时
      // 概率显著高于从头起播；失败一次即放弃本曲接管，避免周期性重试
      // 反复制造静音/硬切（听感上比丢音效更差）。
      if (streamUrl != null && startAtSecs > 3) {
        _dspSkipTakeoverRequestId = _playRequestId;
      }
      if (cacheRaceFailure) {
        playbackChainLog(
          '[DSP] 共享管线未就绪（流缓存落盘竞态，重试后仍未命中，未计冷却），'
          '保持原生输出: $message',
          level: AppLogLevel.info,
        );
      } else {
        playbackChainLog(
          '[DSP] 共享管线启动失败(${cooldown}s冷却, '
          '原因=${_dspFailKind(message)})，回退原生输出: $message',
        );
        // 【vivo 加固】启动失败可能停在半初始化状态：OpenSL 分支对已建
        // 引擎/输出对象有销毁兜底，但流下载线程与共享槽不在其销毁路径上；
        // vivo(OriginOS) 的音频 HAL 会话配额紧张（CreateOutputMix res=12
        // 即会话数上限），残留会挤占引擎后续的输出会话——暂停→播放打不响、
        // 乃至输出残留缓冲（听感串音）都与之相关。幂等清理一次，失败不追责。
        try {
          await stopUsbExclusivePlayback();
        } catch (_) {}
      }
      return false;
    }
  }

  /// DSP 管线的音效 JSON：变速合成播放页档位 × 音效页百分比
  ///（与静音时钟 setSpeed 一致，进度/曲终才能对齐）。
  Map<String, dynamic> _dspSoundEffectJson(EffectsSettings fx) {
    final speed = _combinedEffectsSpeed();
    return {
      ...fx.toRustJson(),
      'playbackRate': (speed * 100).clamp(25, 400),
    };
  }

  /// 停止 DSP 管线（just_audio 进入 idle 时由 playerStateStream 触发，
  /// 覆盖切歌/停止/换源等所有路径）。
  Future<void> _stopDspPipeline({bool restoreAfterStop = false}) async {
    if (!_dspPipelineActive && !(restoreAfterStop && _dspOwnsAudible)) {
      return;
    }
    _dspPipelineActive = false;
    _dspPipelinePath = null;
    _dspPipelinePlaying = false;
    dspPipelineOwnsEffects = false;
    _dspOwnsAudible = false;
    _posHook('停止管线');
    unawaited(_setClockCaptureExcluded(false));
    _stopDspWatchdog();
    // B1：管线已停，饥饿轮询随之停止。
    _stopBufferedStarvationMonitor();
    if (restoreAfterStop) {
      // 切回内联音效：释放已经出声的轨，再抬升播放器音量。
      try {
        await stopUsbExclusivePlayback();
      } catch (_) {}
    }
    try {
      // 放弃接管/回收时必须把出声权交还时钟：管线停止后若时钟仍被静音，
      // 用户听到的是无声（对齐超时→停管线的路径此前漏了这一步，是 vivo
      // 「开音效直接无声」的直接原因之一）。_dspOwnsAudible 已为 false，
      // _writeClockVolume 此刻必然写时钟而非管线。
      await _writeClockVolume();
    } catch (_) {}
    if (restoreAfterStop) return;
    try {
      await stopUsbExclusivePlayback();
    } catch (_) {}
  }

  /// 管线存活看门狗：设备切换/断流导致 Rust 工作线程退出而静音时钟
  /// 仍在走时，按当前进度重建管线；曲终 EOF（进度已到尾部）不重建，
  /// 交给 just_audio 的 completed 事件正常驱动切歌。
  void _startDspWatchdog() {
    _dspWatchdogTimer?.cancel();
    _dspWatchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_checkDspPipelineAlive());
    });
  }

  void _stopDspWatchdog() {
    _dspWatchdogTimer?.cancel();
    _dspWatchdogTimer = null;
  }

  // ===================================================================
  // A3 / B1：失败原因分类冷却 + 缓冲饥饿轮询
  // 三个入口互相独立（各自独立 hunk），任一可单独回退。
  // ===================================================================

  /// A3：失败原因归类。Rust 侧诊断日志前缀见 android_aaudio.rs /
  /// android_opensl.rs / buffered_source.rs（[RESOURCE]/[NETWORK]/
  /// [CODEC]/[SEEK]）。
  String _dspFailKind(String message) {
    final m = message.toUpperCase();
    if (m.contains('[SEEK]') || m.contains('SEEK') || m.contains('超时')) {
      return 'seek';
    }
    if (m.contains('[RESOURCE]')) return 'resource';
    if (m.contains('[NETWORK]')) return 'network';
    if (m.contains('[CODEC]')) return 'codec';
    return 'unknown';
  }

  /// 【N3】判断一次 DSP 启动失败是否属于「流缓存落盘竞态」：Rust 侧建流
  /// 之后才开始写流缓存，管线启动抢先读到尚不存在的缓存文件时报
  /// `流缓存读取失败: No such file or directory (os error 2)`。该类失败
  /// 只需补一拍等待重试，不应计入 A3 冷却。
  bool _isDspStreamCacheRaceError(String message) {
    final m = message.toLowerCase();
    final cacheHinted =
        message.contains('缓存') || m.contains('cache') || m.contains('stream');
    final missingFile = m.contains('no such file') || m.contains('os error 2');
    return cacheHinted && missingFile;
  }

  /// A3：按失败原因给出冷却秒数。
  /// - 资源类（AAudio 建流 / OpenSL CreateOutputMix 失败）：多为瞬时占用，
  ///   10s 后即可重试；
  /// - 网络类：20s（流缓存下载/缓冲超时）；
  /// - seek 类：30s（同一首续播再试通常仍撞超时）；
  /// - 编解码/未知：60s（重试无益，避免拖慢切歌）。
  int _dspCooldownSecondsFor(String message) {
    switch (_dspFailKind(message)) {
      case 'resource':
        return 10;
      case 'network':
        return 20;
      case 'seek':
        return 30;
      default:
        return 60;
    }
  }

  /// B1：缓冲饥饿轮询间隔（慢档）。
  ///
  /// 耗电优化：原实现恒定 250ms，每次 tick 都要走一次 FRB 调
  /// `getUsbExclusiveDeviceInfo()`，整场播放每秒唤醒 4 次；而实测日志里
  /// `audio(starve=0 dsp=0)` 全程为零，这笔开销绝大部分是白付的。
  /// 改为「慢档 1s 常驻 → 本会话真出过饥饿后临时升到 250ms 细档 60s →
  /// 窗口结束回落 1s」，既保留卡顿时的干预能力，又让常态播放回到
  /// 每秒最多唤醒 1 次。
  static const Duration _starvationSlowPollInterval = Duration(milliseconds: 1000);
  /// B1：命中饥饿后的细档间隔，保持原有干预灵敏度。
  static const Duration _starvationFastPollInterval = Duration(milliseconds: 250);
  /// B1：细档持续时间，过后自动回落慢档。
  static const Duration _starvationFastWindow = Duration(seconds: 60);
  /// B1：两次软降级的最小间隔，防止网络抖动期间反复暂停/恢复。
  static const Duration _starvationInterveneCooldown = Duration(seconds: 30);

  /// 当前生效的轮询间隔（慢档 / 细档）。
  Duration _starvationInterval = _starvationSlowPollInterval;
  /// 细档截止时间（null = 慢档）。
  DateTime? _starvationFastUntil;
  /// 本轮连续饥饿的起始时刻，用于计算真实持续时长（跨档位不失真）。
  DateTime? _starvationStartedAt;

  /// B1/B7：饥饿软降级阈值（轮询次数），按「目标持续时长 ÷ 当前间隔」
  /// 换算，保证改成 1s 慢档后语义仍是「持续约 1s 才干预」而不是 4s。
  ///
  /// 荣耀机型目标 500ms：该 ROM 的调度抖动会让饥饿呈「短脉冲」形态，
  /// 等到 1s 再干预时静音块已经连成可听卡顿，提前一次轮询介入即可
  /// 在听感恶化前把生产者拉回来。
  int get _starvationThreshold {
    final targetMs = _nativeIsHonor ? 500 : 1000;
    final ticks = (targetMs / _starvationInterval.inMilliseconds).ceil();
    return ticks < 1 ? 1 : ticks;
  }

  /// 本轮连续饥饿的真实持续毫秒数。
  int get _starvationStarvedMs {
    final startedAt = _starvationStartedAt;
    if (startedAt == null) return 0;
    return DateTime.now().difference(startedAt).inMilliseconds;
  }

  /// B1：开始轮询缓冲饥饿。
  ///
  /// Rust 侧 BufferedMonitor / BufferedMonitorHandle 早已暴露 is_starved 与
  /// bufferedStarved，但 Dart 侧零调用——管线饥饿时 BufferedSource 会持续
  /// 返回静音块（听感即卡顿/断续），而链路日志里没有任何证据。这里以
  /// 250ms 轮询 getUsbExclusiveDeviceInfo().bufferedStarved：
  /// - 饥饿开始/结束各记一条日志（不刷屏）；
  /// - 连续饥饿 ≥ 1s 且距上次干预 > 30s 时执行一次软降级
  ///   （暂停管线 → 等回填 → 定位回时钟位置 → 恢复）；
  /// - 异常一律吞掉，轮询绝不阻塞/中断播放。
  void _startBufferedStarvationMonitor() {
    _stopBufferedStarvationMonitor();
    _armStarvationTimer(_starvationSlowPollInterval);
  }

  /// 按指定间隔（重）挂饥饿轮询定时器，不重置本轮计数状态。
  void _armStarvationTimer(Duration interval) {
    _dspStarvationTimer?.cancel();
    _starvationInterval = interval;
    _dspStarvationTimer = Timer.periodic(interval, (_) => _onStarvationTick());
  }

  /// 一次轮询 tick：细档窗口到点先回落慢档，否则执行采样。
  void _onStarvationTick() {
    final fastUntil = _starvationFastUntil;
    if (fastUntil != null && !DateTime.now().isBefore(fastUntil)) {
      _starvationFastUntil = null;
      _armStarvationTimer(_starvationSlowPollInterval);
      playbackChainLog('[DSP] 缓冲饥饿细档窗口结束，轮询回落 1s');
      return;
    }
    unawaited(_pollBufferedStarvation());
  }

  /// 本会话首次命中饥饿：临时升到 250ms 细档，保留已累计的 streak。
  void _escalateStarvationPoll() {
    if (_starvationFastUntil != null) return;
    final streak = _starvationStreak;
    _armStarvationTimer(_starvationFastPollInterval);
    _starvationFastUntil = DateTime.now().add(_starvationFastWindow);
    _starvationStreak = streak;
  }

  void _stopBufferedStarvationMonitor() {
    _dspStarvationTimer?.cancel();
    _dspStarvationTimer = null;
    _starvationInterval = _starvationSlowPollInterval;
    _starvationFastUntil = null;
    _starvationStartedAt = null;
    _starvationStreak = 0;
    _starvationIntervening = false;
    _starvationClockAudible = false;
    _pullGatePipelinePos = -1;
  }

  /// B1：读取引擎侧缓冲饥饿标志（null = 不可用/解析失败）。
  Future<bool?> _readBufferedStarved() async {
    try {
      final raw = await getUsbExclusiveDeviceInfo();
      if (raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final starved = decoded['bufferedStarved'];
      return starved is bool ? starved : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _pollBufferedStarvation() async {
    if (!_dspPipelineActive || _starvationIntervening) return;
    final starved = await _readBufferedStarved();
    if (starved == null) return;
    if (!starved) {
      // 饥饿时钟接管期间缓冲已回填：恢复管线并收回出声权。
      if (_starvationClockAudible && state.isPlaying) {
        unawaited(_resumePipelineAfterStarvationClockHandoff());
        return;
      }
      final starvedMs = _starvationStarvedMs;
      if (_starvationStreak >= _starvationThreshold) {
        playbackChainLog('[DSP] 缓冲饥饿恢复（本次持续约 ${starvedMs}ms）');
      }
      _starvationStreak = 0;
      _starvationStartedAt = null;
      return;
    }
    _starvationStreak++;
    if (_starvationStreak == 1) {
      _starvationStartedAt = DateTime.now();
      playbackChainLog('[DSP] 检测到缓冲饥饿（开始计数）');
      // 耗电优化：本会话真出过饥饿才把轮询切到 250ms 细档（60s 后自动回落）。
      _escalateStarvationPoll();
    }
    if (_starvationStreak < _starvationThreshold) return;
    final last = _starvationLastInterveneAt;
    if (last != null &&
        DateTime.now().difference(last) < _starvationInterveneCooldown) {
      return;
    }
    _starvationLastInterveneAt = DateTime.now();
    await _pausePipelineForStarvation();
  }

  /// B1：饥饿软降级——暂停管线让生产者回填，出声权临时交还时钟。
  ///
  /// 只在「持续饥饿 ≥1s」时触发，且每 30s 最多一次。时钟本身有自己的
  /// 缓冲且一直在走，暂停管线的整段时间里由它继续出声（暂无音效），
  /// 绝不静音等待——旧实现在管线上游争抢（双轨同源）时就是「饥饿暂停
  /// + 时钟静音」= 无声，vivo 上表现为开音效后直接没声音。恢复前必须
  /// seek 回时钟位置重新对齐，否则暂停期间时钟照常走会造成渐次错位。
  Future<void> _pausePipelineForStarvation() async {
    if (_starvationIntervening || !_dspPipelineActive) return;
    _starvationIntervening = true;
    final path = _dspPipelinePath;
    final starvedForMs = _starvationStarvedMs;
    try {
      playbackChainLog(
        '[DSP] 饥饿持续约 ${starvedForMs}ms，暂停管线，时钟临时接管出声',
      );
      await pauseUsbExclusivePlayback();
      _dspOwnsAudible = false;
      _starvationClockAudible = true;
      try {
        await _pipelineVolumeWriter.write(0);
      } catch (_) {}
      try {
        await _writeClockVolume();
      } catch (_) {}
      var waitedMs = 0;
      var recovered = false;
      while (waitedMs < 3000) {
        final step = _starvationInterval;
        await Future<void>.delayed(step);
        waitedMs += step.inMilliseconds;
        if (!_dspPipelineActive || _dspPipelinePath != path) return;
        final starved = await _readBufferedStarved();
        if (starved == false) {
          recovered = true;
          break;
        }
      }
      if (!_dspPipelineActive || _dspPipelinePath != path) return;
      if (!state.isPlaying) {
        // 用户已暂停：不自动恢复出声，等播放事件正常同步。
        return;
      }
      if (recovered) {
        playbackChainLog('[DSP] 缓冲回填完成（停顿 ${waitedMs}ms），重新对齐管线');
        try {
          await resumeUsbExclusivePlayback();
        } catch (_) {}
        // 复用接管收尾：seek 到时钟当前位置、对齐后交叉淡变收回出声权；
        // 对齐失败会放弃接管并恢复时钟音量，同样不会静音。
        await _alignPipelineAndFadeIn(_playRequestId, path!);
      } else {
        // 3s 仍未回填：管线保持暂停，时钟继续出声；缓冲回填后由
        // [_pollBufferedStarvation] 的恢复分支重新接管出声。
        playbackChainLog('[DSP] 回填超时（${waitedMs}ms），保持时钟出声等待回填');
      }
    } catch (error) {
      playbackChainLog('[DSP] 饥饿软降级失败: $error');
    } finally {
      _starvationStreak = 0;
      _starvationIntervening = false;
    }
  }

  /// 饥饿时钟接管期间的恢复：缓冲已回填，恢复管线、重新对齐并收回出声权。
  Future<void> _resumePipelineAfterStarvationClockHandoff() async {
    if (_starvationIntervening || !_dspPipelineActive) return;
    _starvationIntervening = true;
    final path = _dspPipelinePath;
    try {
      playbackChainLog('[DSP] 缓冲已回填，管线恢复并重新接管出声');
      try {
        await resumeUsbExclusivePlayback();
      } catch (_) {}
      if (path != null) {
        await _alignPipelineAndFadeIn(_playRequestId, path);
      }
    } catch (error) {
      playbackChainLog('[DSP] 饥饿恢复失败: $error');
    } finally {
      _starvationClockAudible = false;
      _starvationStreak = 0;
      _starvationIntervening = false;
    }
  }

  /// 按当前进度重建 DSP 管线（断流/时钟停滞共用入口）。
  Future<void> _rebuildDspPipelineAtCurrentPosition() async {
    final path = _dspPipelinePath ?? state.current?.path;
    _dspPipelineActive = false;
    dspPipelineOwnsEffects = false;
    _stopDspWatchdog();
    if (path == null || path != state.current?.path) return;
    final ok = await _startDspPipeline(
      itemPath: path,
      startAtSecs: state.position,
      isPlaying: true,
    );
    if (!ok) {
      // 重建失败：解除静音时钟，回退原生输出。按当前时钟音量补写（含过渡
      // 增益、走串行通道），否则接管期间被置 0 的时钟会一直静音。
      await _writeClockVolume();
    }
  }

  /// 回前台自愈：后台久置期间进程被冻结/音频流被回收，解冻后引擎线程
  /// 会在 500ms 内检测断流退出，但恢复播放的重建要等 2s 看门狗——回
  /// 前台立即查一次，已退出则马上按当前进度重建，避免首次点播放无声。
  Future<void> _healDspAfterResume() async {
    try {
      if (await isUsbExclusiveActive()) return;
    } catch (_) {
      return;
    }
    if (!_dspPipelineActive || !state.isPlaying) return;
    debugPrint('[DSP] 回前台发现管线已退出（后台断流），按当前进度重建');
    await _rebuildDspPipelineAtCurrentPosition();
  }

  double _watchdogLastPos = -1;
  int _watchdogStallRounds = 0;

  Future<void> _checkDspPipelineAlive() async {
    if (!_dspPipelineActive || !state.isPlaying) {
      _watchdogLastPos = -1;
      _watchdogStallRounds = 0;
      return;
    }
    final path = _dspPipelinePath;
    if (path == null || state.current?.path != path) return;
    // 曲终窗口（尾部 1.5s）不重建：管线 EOF 退出属正常路径。
    if (state.duration > 0 && state.position >= state.duration - 1.5) {
      _watchdogLastPos = -1;
      _watchdogStallRounds = 0;
      return;
    }
    // 静音时钟停滞检测：isPlaying 而进度连续两个周期（约 4s）不动。
    // 后台久置后时钟（just_audio）可能被内存治理释放/焦点回收，此时
    // 引擎侧 isUsbExclusiveActive 仍为 true，仅靠引擎存活判定发现不了
    // 「状态在播但无声无进度」；第一轮补拉时钟，仍停滞则完整重建。
    final stalled =
        _watchdogLastPos >= 0 && (state.position - _watchdogLastPos).abs() < 0.05;
    _watchdogLastPos = state.position;
    if (stalled) {
      _watchdogStallRounds++;
      if (_watchdogStallRounds == 1) {
        unawaited(_player.play());
        return;
      }
      if (_watchdogStallRounds >= 2) {
        _watchdogStallRounds = 0;
        debugPrint('[DSP] 静音时钟停滞（isPlaying 但进度不动），重建管线');
        await _rebuildDspPipelineAtCurrentPosition();
        return;
      }
    } else {
      _watchdogStallRounds = 0;
    }
    try {
      if (await isUsbExclusiveActive()) return;
    } catch (_) {
      return;
    }
    if (!_dspPipelineActive || state.current?.path != path) return;
    debugPrint('[DSP] 管线异常退出（断流/设备切换），按当前进度重建');
    await _rebuildDspPipelineAtCurrentPosition();
  }

  /// 内存治理 ⑦⑫：构建收紧的 ExoPlayer 缓冲配置。just_audio 默认
  /// min/max 各 50s，长时播放会累积大量解码缓冲（匿名堆/Native Heap
  /// 增长）；普通机型收紧到 15s/20s，小米机型进一步降到 8s/12s。
  AudioLoadConfiguration _buildLoadConfiguration() {
    return AudioLoadConfiguration(
      androidLoadControl: AndroidLoadControl(
        minBufferDuration:
            Duration(seconds: _nativeIsXiaomi ? 8 : 15),
        maxBufferDuration:
            Duration(seconds: _nativeIsXiaomi ? 12 : 20),
        bufferForPlaybackAfterRebufferDuration:
            const Duration(seconds: 3),
        backBufferDuration: Duration.zero,
      ),
    );
  }

  /// 内存治理 ⑥：onTrimMemory 处理。清理非关键图片缓存；后台且未在
  /// 播放时彻底释放播放器（stop→reset→release 语义由 dispose 完成）。
  void _handleMemoryPressure({int level = 80}) {
    // 图片解码缓存按等级处理，不再"来一次 onTrimMemory 就整清"。
    //
    // MainActivity 只要 `level >= TRIM_MEMORY_RUNNING_MODERATE(5)` 就会
    // 通知到这里，而系统在**切后台（UI_HIDDEN=20）**、甚至**前台只是
    // 内存偏紧（RUNNING_MODERATE=5 / RUNNING_LOW=10 / CRITICAL=15）**
    // 时都会回调。原先无条件 clear() 的后果是：用户切一次后台回来看
    // 歌单，几十个封面全部重新解码、在线封面还要重新走一遍网络，肉眼看
    // 就是"封面加载特别慢"。
    //
    // 分级：
    // * < 40：应用还活着，只是系统内存偏紧 → 只收紧水位，保留热图；
    // * >= 40（BACKGROUND/MODERATE/COMPLETE）：进程已在后台 LRU 靠后，
    //   随时可能被杀 → 全清释放。
    try {
      final cache = PaintingBinding.instance.imageCache;
      if (level >= 40) {
        // 只 clear() 不 clearLiveImages()：clear() 不会销毁正在显示的
        // 图（live 图由 widget 单独持有），被清掉的只是可重建的解码缓存；
        // clearLiveImages() 会把正在显示的封面（迷你播放栏/列表可见项）
        // 直接 dispose——切后台时 Android 必发 BACKGROUND(40)+ 级回调，
        // 暂停状态下回前台无重建、Image provider 未变化不重新解码，
        // 表现为播放栏封面一直空白（本地歌曲尤为明显）。
        cache.clear();
      } else {
        cache.maximumSize = 256;
        cache.maximumSizeBytes = 24 << 20;
      }
    } catch (_) {}
    final backgrounded = WidgetsBinding.instance.lifecycleState !=
        AppLifecycleState.resumed;
    if (backgrounded && !state.isPlaying && !_rebuildingPlayer) {
      unawaited(_releasePlayerForMemory());
    }
    // 前台仍在播放：不打断，仅靠收紧缓冲 + 图片缓存清理兜底。
  }

  /// 内存治理 ⑪：Native Heap 超限事件。强制重建播放器释放
  /// Codec/AudioTrack 累积（播放中时逐曲重建会打断，但 Native 溢出
  /// 优先于瞬时打断）；同时清理图片缓存。
  void _handleNativeHeapPressure() {
    _handleMemoryPressure(level: 80);
    if (state.isPlaying && !_rebuildingPlayer) {
      unawaited(_rebuildPlayer('Native Heap 压力（原生 dumpsys 监控）'));
    }
  }

  /// 内存治理 ①：彻底释放播放器实例（等价 stop→reset→release），
  /// 保留状态以便回前台/再播时由 [_playAt] 重建。
  Future<void> _releasePlayerForMemory() async {
    if (_rebuildingPlayer) return;
    _rebuildingPlayer = true;
    try {
      // 主播放器实例即将换新：在途交叉过渡/预载必须先行释放——预载的音源
      // 与队列下标绑定在这次重建之前的上下文中，留着只会成为孤儿实例。
      _cancelAuxCrossfade('主播放器重建');
      _posSub?.cancel();
      _posSub = null;
      _durSub?.cancel();
      _durSub = null;
      _stateSub?.cancel();
      _stateSub = null;
      _audioInterruptionSub?.cancel();
      _audioInterruptionSub = null;
      _becomingNoisySub?.cancel();
      _becomingNoisySub = null;
      // dispose 内部会 stop() → 广播 idle（原生 STATE_NONE）。置位后该 idle
      // 被归一化为 ready 对外发布，OriginOS 的播控卡片才不会因 STATE_NONE
      // 把播放键置灰/把单击转成拉起应用（华为不受影响）。见字段注释。
      _idleNormalizationGate.armed = true;
      try {
        await _player.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {
        // dispose 卡死/超时也继续：旧实例交由 GC 回收。
      }
      _player = AudioPlayer(
        handleInterruptions: false,
        audioLoadConfiguration: _buildLoadConfiguration(),
      );
      _attachPlayerStreams();
      unawaited(_stopDspPipeline());
      _playbackSinceRebuild = Duration.zero;
      // 【P1-1】实例已换新，加载次数归零重新计数。
      _loadAttemptsSinceRebuild = 0;
      // 新实例的引擎音量回到默认值：作废「已落地音量」记录，后续对账才会
      // 真正补写，不会被旧实例的记录骗成「已经一致」。
      _clockVolumeWriter.invalidate();
      // 音源已随旧播放器销毁：必须使「音源已就绪」标记失效。否则回前台
      // 点播放时 toggle 误判就绪走直接 play 分支，打在空播放器上——
      // 无声、进度不走、状态却显示播放中。置空后 toggle 改走 _playAt
      // 完整重载并按当前进度续播。
      _preparedSourceRequestId = null;
      // 新实例的引擎音量回到默认值：作废落地记录并按当前时钟音量补写一次，
      // 避免后续对账被旧记录骗成「已经一致」而让引擎停在错误响度上。
      _clockVolumeWriter.invalidate();
      try {
        await _writeClockVolume();
      } catch (_) {}
    } finally {
      _rebuildingPlayer = false;
      // 释放/重建期间到达的外部播放键请求（见 [_pendingPlayAtIndex]）。
      _flushPendingPlayAt();
    }
  }

  /// 补执行重建期间挂起的「按队列下标重播」请求（见 [_pendingPlayAtIndex]）。
  ///
  /// 必须延后一拍：调用点都在 `finally` 里，[_rebuildingPlayer] 刚复位，
  /// 但同步返回前 [_playAt] 仍会读到旧值把自己再次拦住。
  void _flushPendingPlayAt() {
    final index = _pendingPlayAtIndex;
    if (index == null) return;
    _pendingPlayAtIndex = null;
    final secs = _pendingPlayAtSecs;
    _pendingPlayAtSecs = 0;
    playbackChainLog('[自愈] 重建结束，补执行挂起的重播请求（index=$index）');
    Future<void>.microtask(() async {
      await _playAt(index, startPositionSecs: secs);
    });
  }

  /// 告知原生「本轮不探测」并附原因（对应 FreezeProbe.noteDartProbeIdle）。
  ///
  /// 「停止观测」和「停止呼吸」必须区分开：原生按 `lastDartProbeAt` 推算
  /// Dart 主 isolate 是否停摆，暂停播放/无音源/退后台时心跳沉默本是正常
  /// 行为，但沉默到阈值就会被写成 crash-freeze 记录。这条上报本身是一次
  /// 方法通道往返（要经原生主线程处理），能送达即等价于存活证明。
  void _reportProbeIdle(String reason) {
    unawaited(
      _diagChannel
          .invokeMethod<Object?>('dartProbeIdle', <String, dynamic>{
            'reason': reason,
          })
          // 后台被冻结时这条调用可能长时间挂着，3s 超时兜底，避免
          // future 无限累积（超时本身不影响存活判定的正确性）。
          .timeout(const Duration(seconds: 3))
          .catchError((Object _) => null),
    );
  }

  /// 主线程楔死自愈探针：播放中周期性 ping 原生主线程（复用设备信息
  /// 通道的 audioProbe，走主线程响应），2s 无响应判定主线程响应异常，
  /// 重建 just_audio 播放器以恢复链路（参考 XianYu-Music-Mobile 的
  /// _probeAndRebuild，本地复用现有通道，不新增原生代码）。
  Future<void> _probeAndRebuild(String reason) async {
    if (_rebuildingPlayer) {
      _reportProbeIdle('rebuilding');
      return;
    }
    // 【核心修复①】前后台守卫：audioProbe 需一次主线程 MethodChannel
    // 往返，而后台（paused/hidden）一旦被 MagicOS/ColorOS 冻结或降频，
    // 主线程必然无法在 2s 内响应——不加守卫会把「后台主线程被压」稳定
    // 误判成「主线程楔死」，导致每次后台约 20s 就自伤重建一次（实测
    // 日志：后台窗口内触发 [自愈]，8s 后「预期 28933ms 实际 13ms」，
    // 此后再无任何音源解析，播放彻底无声但状态仍显示播放中）。
    // 后台不做楔死探测：真楔死在回前台后的第一个心跳即会被识别。
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      _reportProbeIdle('background');
      return;
    }
    final current = state.current;
    if (current == null) {
      _reportProbeIdle('no-source');
      return;
    }
    if (!state.isPlaying) {
      _reportProbeIdle('paused');
      return;
    }
    try {
      await _diagChannel
          .invokeMethod<Object?>('audioProbe')
          .timeout(const Duration(seconds: 2));
      // 主线程正常响应，无需处理。
      _wedgeProbeTimeoutStreak = 0;
      return;
    } on TimeoutException {
      // 前台重负载（大列表滚动、批量封面解码）同样可能让主线程一次
      // 往返超过 2s，单次超时不足以判定楔死；连续两个心跳周期（约 40s）
      // 都无响应才重建，避免「做常规操作就被误伤重建打断」。
      _wedgeProbeTimeoutStreak++;
      if (_wedgeProbeTimeoutStreak < _wedgeProbeConfirmCycles) {
        playbackChainLog(
          '[自愈] 主线程探测超时（第 $_wedgeProbeTimeoutStreak 次），'
          '等待下一周期二次确认',
        );
        return;
      }
      _wedgeProbeTimeoutStreak = 0;
      playbackChainLog(
        '[自愈] $reason（主线程连续 $_wedgeProbeConfirmCycles 次未响应），'
        '重建播放器',
      );
    } on PlatformException {
      // 通道不可用环境（非 Android 调试机等）不做楔死探测。
      return;
    } on MissingPluginException {
      return;
    }
    await _rebuildPlayer(reason);
  }

  /// 重建 just_audio 播放器实例：先释放旧实例与全部事件订阅，再创建
  /// 新实例并重挂流；若重建时正在播放，按当前进度重新加载音源并续播，
  /// 避免用户只听到静音。DSP/Rust 出声管线不在此重建（重建的是
  /// 供 UI/媒体会话使用的静音时钟），其状态由 [_syncDspPipelinePlaying]
  /// 等继续维持。
  Future<void> _rebuildPlayer(String reason) async {
    if (_rebuildingPlayer) return;
    _rebuildingPlayer = true;
    // 【核心修复②c】先快照播放态与进度：下面会 cancel 位置流并 dispose
    // 旧实例，`state.isPlaying` / `state.position` 在 await 之后可能已被
    // 并发事件改写（尤其重建期间的 playerStateStream 回调），用可变 state
    // 判定续播会漏播（实例重建了但从不恢复播放），或用被污染的位置续播。
    final wasPlaying = state.isPlaying;
    final rebuildPosMs = (state.position * 1000).round();
    // 【核心修复②a】立即让「音源已就绪」标记失效：旧实例 dispose 后音源
    // 不复存在，而该标记仍指向本次请求，_startPlayback 的守卫会误判
    // 「音源就绪」直接放行 play()——打在空实例上，表现为无声、进度不动、
    // 状态却显示播放中。（_releasePlayerForMemory 已有同样处理，重建路径
    // 此前漏了这一步。）
    _preparedSourceRequestId = null;
    // 日志打点⑥-1/4：重建开始（原因 / position / wasPlaying）。
    playbackChainLog(
      '[自愈] 重建播放器：$reason'
      '（position=${rebuildPosMs}ms wasPlaying=$wasPlaying）',
    );
    var sourcePrepared = false;
    try {
      // 取消旧实例全部订阅，避免重建期间旧流回调污染状态。
      _posSub?.cancel();
      _posSub = null;
      _durSub?.cancel();
      _durSub = null;
      _stateSub?.cancel();
      _stateSub = null;
      _audioInterruptionSub?.cancel();
      _audioInterruptionSub = null;
      _becomingNoisySub?.cancel();
      _becomingNoisySub = null;
      final old = _player;
      final disposeStartedAt = DateTime.now();
      try {
        await old.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {
        // dispose 卡死/超时也继续重建：旧实例交由 GC 回收。
      }
      // 日志打点⑥-2/4：旧实例 dispose 完成（耗时；超时视为 3000ms+）。
      playbackChainLog(
        '[自愈] 重建阶段：dispose 完成，耗时 '
        '${DateTime.now().difference(disposeStartedAt).inMilliseconds}ms',
      );
      _player = AudioPlayer(
        handleInterruptions: false,
        audioLoadConfiguration: _buildLoadConfiguration(),
      );
      _attachPlayerStreams();
      // 重建即重置长时播放累计（⑨）：新实例缓冲从零开始。
      _playbackSinceRebuild = Duration.zero;
      // 【P1-1】加载次数同样归零：新实例的 native 残留已随旧实例释放。
      _loadAttemptsSinceRebuild = 0;
      // 实例换了，旧的落地记录随之作废，见 [ClockVolumeWriter.invalidate]。
      _clockVolumeWriter.invalidate();
      // 新实例刚创建时引擎音量是默认值，必须补写当前时钟音量（乘过渡增益），
      // 否则要么响度不对，要么在新曲待淡入时先爆一声再被砸回静音。
      await _restoreClockVolumeBeforeStart(state.current?.path ?? '');
      final item = state.current;
      // 【核心修复②c】续播判定改用 dispose 前的 wasPlaying 快照。
      if (item != null && wasPlaying) {
        final requestId = _playRequestId;
        try {
          await _prepareAudioSource(item, queueIndex: state.queueIndex);
          if (requestId != _playRequestId ||
              state.current?.path != item.path) {
            return;
          }
          sourcePrepared = true;
          // 日志打点⑥-3/4：音源重新加载完成。
          playbackChainLog('[自愈] 重建阶段：prepare 完成（requestId=$requestId）');
          _preparedSourceRequestId = requestId;
          final posMs = rebuildPosMs;
          if (posMs > 0) {
            await _player.seek(Duration(milliseconds: posMs));
          }
          // 【核心修复②c】只有确实完成音源准备（sourcePrepared）才提交
          // play()。此前是无条件 `unawaited(_player.play())`，在 prepare 被
          // 提前 return 或抛错的路径上，这条指令会打在空实例上——无声、
          // 进度不动，状态却显示「播放中」，正是用户看到的「按播放没声音」。
          if (sourcePrepared) {
            unawaited(_player.play());
            // 日志打点⑥-4/4：seek+play 已提交（实际 position）。
            playbackChainLog(
              '[自愈] 重建阶段：seek+play 已提交，目标 ${posMs}ms，'
              '实际 ${_player.position.inMilliseconds}ms',
            );
          }
        } catch (error, stackTrace) {
          playbackChainLog('[自愈] 重建后恢复播放失败：$error');
          debugPrintStack(stackTrace: stackTrace);
        }
      }
    } finally {
      _rebuildingPlayer = false;
      // 【核心修复②b】补执行重建期间被挂起的播放请求：仅当音源确已就绪
      // （_preparedSourceRequestId 与本请求一致）才放行，否则保持静默——
      // 在空实例上 play() 会退化成「显示播放中却无声」，比不动作更糟。
      final pending = _pendingPlayRequestId;
      _pendingPlayRequestId = null;
      final pendingPath = state.current?.path;
      if (pending != null &&
          pendingPath != null &&
          pending == _playRequestId &&
          _preparedSourceRequestId == pending) {
        playbackChainLog('[自愈] 重建结束，补执行重建期间挂起的播放请求');
        unawaited(_startPlayback(pending, pendingPath));
      }
      // 外部播放键走 [_playAt] 时挂起的重播请求（与上面按 requestId 挂起
      // 的 [_pendingPlayRequestId] 是两条独立路径，互斥命中）。
      _flushPendingPlayAt();
    }
  }

  /// 播放心跳：播放中每 20s 探测一次主线程响应。正常时开销极小
  /// （一次 MethodChannel 往返），仅响应超时才触发重建。
  ///
  /// 心跳同时承担「进度停滞」兜底（覆盖 DSP/普通两种输出模式）：
  /// 后台久置进程被冻结后，ExoPlayer/静音时钟可能出现「状态在播、
  /// 无声、进度卡死」的死锁——主线程响应正常（audioProbe 探不出），
  /// 只有 position 不前进能识别。两个心跳周期（约 40s，扣除一个
  /// 确认周期）内进度前进不足 2s 且不在曲终窗口，按当前进度重建
  /// 播放器恢复（DSP 管线另有 2s 存活/停滞看门狗更快自愈）。
  double _heartbeatLastPos = -1;

  /// 主线程楔死探测连续超时计数（心跳周期为粒度）：连续
  /// [_wedgeProbeConfirmCycles] 次无响应才判定楔死并重建。
  int _wedgeProbeTimeoutStreak = 0;

  /// 楔死判定所需的心跳周期数：2 次（约 40s）。前台重负载的单次超时
  /// 不再直接触发重建（重建即可听打断，误伤代价高）。
  static const int _wedgeProbeConfirmCycles = 2;

  /// 心跳停滞检测连续命中计数：连续 2 个周期（约 40s）都「20s 只前进
  /// 不足 2s」才重建，前台重负载导致 UI 快照滞后的单周期误判不再打断。
  int _heartbeatStallStreak = 0;

  /// 停滞判定所需的连续周期数。
  static const int _heartbeatStallConfirmCycles = 2;

  void _startPlayerHeartbeat() {
    _playerHeartbeatTimer?.cancel();
    _playerHeartbeatTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_rebuildingPlayer) return;
      final current = state.current;
      if (current == null) return;
      if (state.isPlaying) {
        // 内存治理 ⑨：连续播放满 1.5h 择机重建播放器，避开系统
        // Codec/AudioTrack 缓存累积（重建即重置累计）。
        _playbackSinceRebuild += const Duration(seconds: 20);
        if (_playbackSinceRebuild >= _rebuildAfterPlay) {
          _heartbeatLastPos = -1;
          unawaited(_rebuildPlayer('长时播放缓冲累积（≥90 分钟）'));
          return;
        }
      }
      if (!state.isPlaying) {
        // 暂停期间不检测停滞：恢复播放心跳重新从下一周期起算，
        // 避免用暂停前的旧 position 误判。
        _heartbeatLastPos = -1;
        _heartbeatStallStreak = 0;
        _wedgeProbeTimeoutStreak = 0;
        return;
      }
      // 进度停滞检测（通用，双周期确认）。
      final pos = state.position;
      final last = _heartbeatLastPos;
      _heartbeatLastPos = pos;
      if (last >= 0) {
        final advanced = pos - last;
        final nearEnd = state.duration > 0 && pos >= state.duration - 2.0;
        // 进度倒退（advanced<0）是切歌/单曲循环回绕/拖动进度条的合法
        // 表现：20s 心跳窗口跨过切歌点时，position 会从旧曲尾部直接跳回
        // 新曲开头（日志实测 -177s~-251s）。把它误判成「停滞」会在切歌
        // 瞬间重建播放器，与切歌流程竞争造成突然停播无声。倒退只重置
        // 基准，真实停滞（advanced≈0）交给下一周期判定。
        if (advanced >= 0 && advanced < 2.0 && !nearEnd) {
          _heartbeatStallStreak++;
          _heartbeatLastPos = -1;
          if (_heartbeatStallStreak < _heartbeatStallConfirmCycles) {
            // 单周期停滞不重建：前台重负载（大列表/图片解码）可能让
            // UI 快照滞后一个周期，二次确认避免误伤。
            playbackChainLog(
              '[心跳] 疑似停滞（20s 仅前进 ${advanced.toStringAsFixed(1)}s），'
              '等待下一周期二次确认',
            );
            return;
          }
          _heartbeatStallStreak = 0;
          unawaited(
            _rebuildPlayer(
              '播放进度停滞（连续 $_heartbeatStallConfirmCycles 个周期 '
              '仅前进 ${advanced.toStringAsFixed(1)}s）',
            ),
          );
          return;
        } else if (advanced >= 2.0 || nearEnd) {
          _heartbeatStallStreak = 0;
        }
      }
      unawaited(_probeAndRebuild('播放心跳探测超时（主线程疑似楔死）'));
    });
  }

  /// 把 just_audio 的播放态同步给 DSP 管线（playerStateStream 触发）。
  /// 通知栏/蓝牙/车机的播放暂停命令作用于 just_audio（静音时钟），
  /// 此处反向转发给真正出声的管线，两端状态保持一致。
  Future<void> _syncDspPipelinePlaying(bool playing) async {
    if (!_dspPipelineActive || _dspPipelinePlaying == playing) return;
    _dspPipelinePlaying = playing;
    try {
      if (playing) {
        await resumeUsbExclusivePlayback();
        // 恢复请求发出后管线可能已死（暂停期间车机/蓝牙断流，Rust
        // 侧已退出线程并记录 lastError）：立即验证并按当前进度重建，
        // 不等 2 秒看门狗的静音窗口。
        if (!await isUsbExclusiveActive()) {
          debugPrint('[DSP] resume 时管线已死（暂停期间断流），按当前进度重建');
          await _rebuildDspPipelineAtCurrentPosition();
        }
      } else {
        await pauseUsbExclusivePlayback();
      }
    } catch (_) {
      _dspPipelinePlaying = !playing;
    }
  }

  /// DSP 管线激活时重发完整音效设置（EQ + 音效链 JSON）。倍速/变调/
  /// 任一音效参数变化后调用，管线侧与静音时钟保持一致才能进度对齐。
  Future<void> _pushDspSoundEffect() async {
    if (!_dspPipelineActive) return;
    try {
      final fx = _ref.read(effectsProvider).valueOrNull ?? const EffectsSettings();
      await setUsbExclusiveEqualizer(
        settingsJson: jsonEncode(fx.toEqualizerRustJson()),
      );
      await setUsbExclusiveSoundEffect(
        settingsJson: jsonEncode(_dspSoundEffectJson(fx)),
      );
      playbackChainLog(
        '[DSP] 运行时音效更新: anime=${fx.animeEffectId?.toString() ?? '无'}, '
        'animeParams非空=${fx.animeParams.isNotEmpty}',
      );
    } catch (error) {
      playbackChainLog('[DSP] 运行时音效更新失败: $error');
    }
  }

  /// DSP 管线出声期的静音时钟音量（0）；普通输出用用户音量。
  ///
  /// 【关键】判据必须是「管线已经成为出声源」而不是「管线已激活」：
  /// 建流成功（静音建流 volume=0）到对齐+交叉淡变接管完成之间有一段
  /// 最长 8s 的窗口，这期间真正出声的仍是时钟。旧实现一看到 _dspPipelineActive
  /// 就把时钟音量算成 0，任何一次音量下发（过渡淡出、暂停恢复、音量键、
  /// 对账）都会把唯一在出声的时钟写成 0，而管线此时音量也是 0——
  /// 听感就是切歌/开音效时突然没声音，随后淡变才恢复。
  double _effectiveClockVolume() =>
      (_dspPipelineActive && _dspOwnsAudible)
          ? 0.0
          : _ref.read(volumeProvider);

  /// 主播放器（静音时钟）此刻是否真的不出声 —— 过渡据此判断「有无可淡
  /// 对象」。与 [_effectiveClockVolume] 严格同口径：只有管线已接管出声
  /// 或视频桥接接管伴音时，时钟才是静音。
  bool get _clockMuted =>
      _videoMediaBridgeActive || (_dspPipelineActive && _dspOwnsAudible);

  // ───────────────────── 歌曲过渡（曲尾淡出 + 起播淡入） ─────────────────────
  //
  // 【为什么不做双播放器交叉淡化】
  // just_audio_background 只允许一个 AudioPlayer 实例（日志：
  // `just_audio_background supports only a single player instance`），
  // 第二个实例创建即失败；而为了赶上淡化窗口去「预热」下一曲音源，又会
  // 在曲尾几秒内抢跑插件解析，把下一曲真正的起播解析挤到队尾——用户看到
  // 的就是切歌转圈好几秒，严重时 `TimeoutException: 下一曲音源解析超时`。
  //
  // 所以过渡改为单实例实现：曲尾 fade 秒内把主播放器淡出到静音，切歌出声
  // 后再淡入。全程只有一个播放器、只有主播放器那一次音源解析，不接管起播
  // 链路，也不会为了过渡额外打一次插件请求。

  /// 歌曲过渡状态机：阶段迁移、增益曲线、放弃条件全在纯 Dart 里
  /// （见 [SongTransitionEngine]，方案参考 CurrentMusicX 的 `PlaybackTransitions.tick`）。
  ///
  /// 本文件只做三件事：组装状态快照喂给状态机、按状态机给出的增益下发引擎
  /// 音量、在各条离开过渡语境的路径上复位。历史上这些状态散落在十几个字段里，
  /// 再由「播放态事件 + 定时器 + 看门狗」三方各自维护，任何一条事件链断掉
  /// 就是「进度条在走却没有声音」；现在只剩状态机一个真源。
  final SongTransitionEngine _transitionEngine = SongTransitionEngine();

  /// 过渡用的单调时钟（毫秒）：只用于判超时，不参与淡化进度——淡化进度按
  /// 播放位置推进，位置不动时淡化也停住，不会「没人听得到却已经走完淡入」。
  final Stopwatch _transitionClock = Stopwatch()..start();

  /// 过渡斜坡 ticker：只在过渡进行中运行，空闲时不存在定时器，零周期开销。
  Timer? _transitionTicker;

  /// 淡化 tick：50ms 一档，与 position tick 解耦才能拿到平滑曲线。
  static const Duration _transitionTick = Duration(milliseconds: 50);

  /// 引擎音量的唯一下发通道（串行 + 跳帧）。
  ///
  /// 淡化每 50ms 一帧、复位/切歌/静音时钟又各自写音量，历史上全是
  /// 即发即忘：复位写的「正确音量」可能先落地，随后到达的陈旧帧（例如淡出
  /// 末帧 0.0）又把它覆盖回去——增益变量回到 1.0，引擎却永久停在 0，
  /// 表现为「播放中突然无声但进度条继续走」，且没有任何路径再写音量来自愈。
  /// 详见 [ClockVolumeWriter]。
  late final ClockVolumeWriter _clockVolumeWriter = ClockVolumeWriter(
    (target) => _player.setVolume(target),
  );

  /// DSP 管线出声期的过渡增益下发通道（串行 + 跳帧，与时钟同语义）：
  /// 增益帧写到听感通道（管线音量）而不是静音时钟，且与接管交叉淡变、
  /// 用户音量写入互不乱序（淡出末帧不得反超复位帧）。
  late final ClockVolumeWriter _pipelineVolumeWriter = ClockVolumeWriter(
    (target) => setUsbExclusiveVolume(volume: target),
  );

  /// 诊断去重键（path|原因）：同一首歌的同一种跳过原因只记一条日志。
  String? _transitionDiagKey;

  /// 过渡没触发的诊断日志：关闭过渡时零开销，开启后按「每曲每原因一次」
  /// 记录，便于复测时从播放链路日志直接看到卡在哪一步。
  void _transitionDiagOnce(String path, String reason, String detail) {
    final key = '$path|$reason';
    if (_transitionDiagKey == key) return;
    _transitionDiagKey = key;
    playbackChainLog('[歌曲过渡] 未触发（$reason）：$detail');
  }

  // ── 曲终交叉过渡：辅助播放器（同一时刻最多 1 个） ──
  //
  // just_audio_background 原版只允许单播放器；本工程 third_party 补丁已放开
  // 「1 主 + 1 辅」。辅助实例拥有独立的 _PlayerAudioHandler 与事件流、不挂
  // `_audioHandler.inner`、不广播 playbackState/queue/mediaItem，只在曲尾窗口
  // 内预载下一曲：主播放器淡出、辅助从 0 淡入，交叉完成后经
  // [xyPromoteAuxiliaryToMain] 完成槽位对调（辅助升为主、旧主立即释放）。
  // 任何一步失败都回退原有单实例淡出/淡入路径，过渡能力不退化。

  /// 辅助播放器实例（过渡结束后留一个空闲窗口再释放，便于紧接着复用）。
  AudioPlayer? _auxPlayer;

  /// 辅助实例已预载好的曲目路径；为空表示槽位内没有可用音源。
  String? _auxLoadedPath;

  /// 辅助实例预载时正在过渡的「当前曲」路径：主播放器换人后该预载即作废。
  String? _auxFromPath;

  /// 辅助实例当前音源为本地回环代理 URL 时记录该 URL（QMC 加密流）：
  /// 释放辅助实例时必须凭它注销代理任务，否则残留 token 会占满 LRU，
  /// 把仍在播放的主路 token 挤出去（主路续传随即落到未知 token → 播放失败）。
  String? _auxProxyUrl;

  /// 辅助实例正在交叉出声：此期间它是准主播放器，禁止被空闲释放。
  bool _auxCrossfading = false;

  /// 辅助实例淡入起点（单调时钟毫秒）。
  int? _auxFadeInStartedMs;

  /// 辅路淡入已到达过的最大进度（0–1）。
  ///
  /// 引擎进度在升格前后会重排（tailFadeOut 的 p 回到 0、awaitingSwitch 直接给
  /// 1.0），曲终交接的那一帧若直接采信新进度，辅路会被瞬间拉回起点、紧接着
  /// 又跳到满音量，产生一次断崖和一次爆音。用峰值单调锁住，只允许前进。
  double _auxProgressPeak = 0.0;

  /// 辅助实例当前已下发的音量（去重，避免 50ms 一帧的无意义写）。
  double _auxVolume = 0.0;

  /// 交叉过渡目标队列下标（-1 表示没有在途过渡）。
  int _auxTargetIndex = -1;

  /// 辅助预载进行中（防重入）。
  bool _auxPreloading = false;

  /// 升格进行中（防重入）。
  bool _auxPromoting = false;

  /// 插件是否支持双实例：首次创建被拒后置否，本进程内不再尝试（回退单实例）。
  bool _auxSupported = true;

  /// 预载失败的「下一曲路径 + 当时的当前曲路径」：同一组不重复尝试，
  /// 防止 50ms 一帧的过渡 ticker 在失败后反复建/拆实例。
  String? _auxPreloadFailedPath;
  String? _auxPreloadFailedFrom;

  /// 同一组曲目的预载尝试次数上限（失败两次即放弃双实例，走单实例过渡）。
  int _auxPreloadAttempts = 0;

  /// 辅助实例空闲释放定时器。
  Timer? _auxReleaseTimer;

  /// 辅助释放代次：每次进入 [_releaseAuxPlayer] 自增。
  ///
  /// 释放是「先置空引用再异步拆除」，期间的槽位自愈必须以「没有更新的释放
  /// 在途」为前提，否则会把刚建好的实例误回收。代次不匹配即放弃兜底。
  int _auxReleaseGeneration = 0;

  /// 连续读到「插件辅助槽被占但本端没有辅助对象」的次数。
  ///
  /// 一次自愈失败就永久放弃双实例是不可接受的（使用者感受是「前两首能交叉、
  /// 之后一直卡加载」）；这里累计失败次数，超过阈值才认定插件侧真的不可用。
  int _auxSlotStuckHits = 0;

  /// 交叉窗口推进定时器（只在交叉出声期间存在）。
  Timer? _auxTicker;

  /// 曲终事件已到的时刻（单调时钟毫秒）：交叉迟迟不完成时兜底升格。
  int? _auxTrackEndedAtMs;

  /// 交叉淡入时长（秒）：主路进度可得时以引擎进度为准（见 [_tickAuxCrossfade]），
  /// 这个值只作墙钟兜底——引擎已复位、进度源缺失时才用它算辅路的爬坡进度。
  static const double _auxFadeInSeconds = 1.2;

  /// 辅助预载提前量（秒）：距离曲尾还有这么多秒就开始解码下一曲。
  ///
  /// 预载是一条长链路（音源解析 → 代理登记 → setAudioSource 解码），实测
  /// 常落在 1–4s，静默一段时间后音源解析会劣化到 5–23s。固定窗口必然
  /// 装不下长尾：窗口一过，交叉就退化成单实例切歌。因此这里改成可变值，
  /// 按最近成功的预载耗时自适应（见 [_adaptAuxPreloadLead]），下限 12s。
  double _auxPreloadLeadSeconds = 12;

  /// 预载提前量的下限/上限（秒）。
  static const double _auxPreloadLeadMinSeconds = 12;
  static const double _auxPreloadLeadMaxSeconds = 26;

  /// 允许加入交叉的最大主路淡出进度。
  ///
  /// 等功率曲线要求两路从同一起点出发；主路淡出走到 15% 之后才加入，主路会
  /// 从平方曲线上抬、辅路以可观音量突然弹出，听感就是一次爆音。宁可这次退回
  /// 单实例淡出。
  static const double _auxCrossfadeJoinLimit = 0.15;

  /// 辅助实例空闲释放窗口：过渡结束后留这么久再 dispose，让紧接着的下一次
  /// 过渡能复用同一实例，避免「暂停→播放」往返把原生 player 反复建拆。
  static const Duration _auxIdleReleaseDelay = Duration(seconds: 8);

  /// 单次预载默认超时（下限）：窗口更宽时按窗口放宽，见 [_auxPreloadTimeoutNow]。
  static const Duration _auxPreloadTimeout = Duration(seconds: 8);

  /// 当前预载超时：必须小于预载窗口，给淡出+并轨留出 3s 余量。
  ///
  /// 窗口按实际预载耗时自适应后（最长 [_auxPreloadLeadMaxSeconds]），固定 8s
  /// 会把「音源解析要 10s+」的情况一律判超时——那正是长会话里第三首起退化
  /// 单实例的直接原因，所以超时要跟着窗口走。
  Duration get _auxPreloadTimeoutNow {
    final floor = _auxPreloadTimeout.inSeconds.toDouble();
    final seconds = (_auxPreloadLeadSeconds - 3).clamp(floor, 22.0);
    return Duration(milliseconds: (seconds * 1000).round());
  }

  /// 辅助实例 stop 超时：插件侧 stop 走串行锁，锁被在途 load 占住时会一直
  /// 不返回；不设上限整个释放流程（含 dispose）就永远走不到，槽位再也清不掉。
  static const Duration _auxStopTimeout = Duration(seconds: 2);

  /// 辅助实例 dispose 超时：原生拆除 + 事件流收尾，留足余量；超时后由槽位
  /// 自愈兜底强制回收，不在这里死等。
  static const Duration _auxDisposeTimeout = Duration(seconds: 6);

  /// 交叉窗口兜底时长：曲终事件已到但这么久内仍未完成升格时，强制按完成
  /// 处理，绝不留下「主播放器已停、辅助仍在低音量」的滞留状态。
  static const Duration _auxCrossfadeDeadline = Duration(seconds: 3);

  /// 引擎实际音量：满增益 × 过渡增益。
  double _clockVolume() => _effectiveClockVolume() * _transitionEngine.gain;

  /// 组装一帧过渡判定所需的快照。
  SongTransitionInput _transitionInput(AppSettings settings) {
    final current = state.current;
    return SongTransitionInput(
      enabled: settings.songTransitionMode.enabled,
      smart: settings.songTransitionMode == SongTransitionMode.automix,
      configuredSeconds: settings.songTransitionSeconds.toDouble(),
      path: current?.path ?? '',
      position: state.position,
      duration: state.duration,
      playing: state.isPlaying,
      loading: state.isLoading,
      // 「手动暂停」要排除起播加载窗口：_playAt 在解析音源前置位
      // _manualPause，此时若把它当成用户暂停，状态机会立刻放弃过渡，
      // 淡入就永远轮不到；加载语义由 loading 字段单独表达。
      paused: _manualPause && !state.isLoading,
      skipTailSeconds: settings.skipTailSeconds,
      hasNext:
          state.queue.length >= 2 && normalizePlayMode(state.playMode) != 1,
      // 只有时钟真的不出声（管线已接管出声 / 视频桥接接管伴音）才判定
      // 无可淡对象。原实现把「管线已激活但尚未接管完成」也算成静音，
      // 于是开启音效后每次切歌都落在建流窗口里，过渡被整体跳过——
      // 表现就是「音效开着时过渡失效」。接管完成后淡出走管线音量
      // （见 [_writeClockVolume]），窗口内走时钟音量，两段都真实可听。
      mutedClock: _clockMuted,
      // 辅路正在出声：主路这段淡出必须和辅路的淡入走同一条等功率曲线，
      // 否则两路各算各的进度，重叠窗口里能量和既不守恒也不连贯。
      crossfadeWithAux: _auxCrossfading,
      nowMs: _transitionClock.elapsedMilliseconds,
    );
  }

  /// 过渡主循环：position 流每 tick 与过渡 ticker 都走这里。
  ///
  /// 全程不做任何音源解析、不预热、不碰第二个播放器：下一曲怎么播完全交给
  /// 常规曲终切歌链路，过渡不参与起播，因此不可能拖慢起播。
  void _checkSongTransition() {
    final settings = _ref.read(settingsProvider).valueOrNull;
    if (settings == null) return;
    final input = _transitionInput(settings);
    if (settings.songTransitionMode.enabled &&
        _transitionEngine.phase == SongTransitionPhase.idle) {
      _diagnoseSongTransitionSkip(input);
    }
    _consumeTransitionOutput(_transitionEngine.advance(input));
    // 交替换手：曲尾淡出窗口内让辅助实例预载/淡入下一曲；离开过渡语境的
    // 任何状态变化都在 _maintainAuxPlayer 里统一回收辅助实例。
    _maybeStartAuxCrossfade(input);
    _maintainAuxPlayer(input);
  }

  /// 过渡未触发的诊断：只在「已开启且当前没有过渡」时记录，关闭时零开销。
  ///
  /// 判据与状态机同源（[SongTransitionInput.mutedClock]）：只在时钟真的
  /// 不出声时才报「无可淡对象」。旧实现额外用「管线已激活但未接管」兜底，
  /// 会在音效开启期间无条件打印该诊断并把原因归到 DSP 上，掩盖真正的
  /// 跳过原因（无下一曲、时长达不到等），也让人误以为过渡必须关音效。
  void _diagnoseSongTransitionSkip(SongTransitionInput input) {
    if (input.mutedClock) {
      _transitionDiagOnce(
        input.path,
        '时钟静音',
        '主播放器已静音（管线/视频桥接接管出声），本轮无可淡对象',
      );
      return;
    }
    if (!input.hasNext) {
      _transitionDiagOnce(input.path, '无下一曲', '播放模式为单曲循环或队列不足，没有可过渡的下一曲');
    }
  }

  /// 落地一次状态机输出：写日志、下发音量、维护 ticker 生命周期。
  void _consumeTransitionOutput(SongTransitionOutput out) {
    final notice = out.notice;
    if (out.writeVolume) _applyTransitionGain();
    // 日志带上「引擎音量」=用户音量 × 过渡增益：复测时能直接看出增益是否
    // 真被下发到引擎，而不是只在状态机里算了一遍。
    if (notice != null) {
      playbackChainLog(
        '[歌曲过渡] $notice（引擎音量 ${_clockVolume().toStringAsFixed(3)}）',
      );
    }
    _syncTransitionTicker();
  }

  /// ticker 只在实际过渡期间运行。
  void _syncTransitionTicker() {
    if (_transitionEngine.active) {
      _transitionTicker ??= Timer.periodic(_transitionTick, (_) {
        _checkSongTransition();
      });
    } else if (_transitionTicker != null) {
      _transitionTicker!.cancel();
      _transitionTicker = null;
    }
  }

  /// 新曲音源已就绪、即将出声：交给状态机从静音开始淡入。
  ///
  /// 只在常规切歌链路（[_playAt] 加载完音源后）调用，避免「靠猜」何时换曲。
  void _beginTransitionHeadFadeIn(String path) {
    _consumeTransitionOutput(
      _transitionEngine.beginHeadFadeIn(
        path,
        _transitionClock.elapsedMilliseconds,
      ),
    );
  }

  /// 曲终事件已到（淡出可能还没走完）：直接进入等切歌阶段。
  void _finishTransitionTail() {
    _consumeTransitionOutput(
      _transitionEngine.finishTail(_transitionClock.elapsedMilliseconds),
    );
  }

  /// 把当前过渡增益写到引擎（读 [_clockVolume] 保证与其他音量路径同口径）。
  void _applyTransitionGain() {
    unawaited(_writeClockVolume());
  }

  /// 走串行通道下发一次音量：DSP 管线出声期写入管线音量（听感通道，
  /// 时钟保持静音），否则写主播放器。串行执行、旧帧自动作废，因此
  /// 「复位写的满音量」不会再被淡出末帧的 0.0 反超。
  Future<void> _writeClockVolume() {
    if (_dspOwnsAudible && _dspPipelineActive) {
      return _pipelineVolumeWriter.write(_clockVolume());
    }
    return _clockVolumeWriter.write(_clockVolume());
  }

  /// 增益已是满值时，若引擎音量与之不符就补写一次（落地对账）。
  void _reconcileClockVolume() {
    if (_clockVolumeWriter.matches(_clockVolume())) return;
    unawaited(_writeClockVolume());
  }

  /// 起播/恢复前的时钟音量校正。
  ///
  /// 目的有两个：
  /// 1. 上一曲 DSP 接管期间时钟被置 0，切到不接管的源（在线流/视频桥接）
  ///    后没人恢复音量会完全无声；
  /// 2. 必须乘过渡增益：否则「起播淡入预留的 0 增益」会被这一行顶到满音量，
  ///    听感上是先爆一下再被淡入第一帧砸回静音。
  ///
  /// 同一首曲子的管线仍在出声、或视频桥接接管画面伴音时，时钟保持静音。
  Future<void> _restoreClockVolumeBeforeStart(String itemPath) async {
    final keepClockMuted =
        _videoMediaBridgeActive ||
        (_dspPipelineActive && _dspPipelinePath == itemPath);
    final target = keepClockMuted
        ? 0.0
        : _ref.read(volumeProvider).clamp(0.0, 1.0) * _transitionEngine.gain;
    try {
      await _clockVolumeWriter.write(target);
    } catch (_) {
      // 播放器正在重建：忽略，接管/淡化路径随后会再写。
    }
  }

  /// 复位过渡增益：阶段回 idle、增益回满，并保证引擎音量落地。
  ///
  /// 这是所有「离开过渡语境」路径的统一出口——暂停/停止、进度跳转、用户
  /// 上下一首、起播失败、曲终未淡出、队列播完、过渡被关闭、状态机超时。
  /// 漏掉任何一条的后果都是增益停在低值，即「进度条在走却没有声音」。
  void _resetTransitionGain(String reason, {bool applyVolume = true}) {
    final out = _transitionEngine.reset(reason);
    _consumeTransitionOutput(out);
    // 增益本来就是满值时 reset 不产生写盘请求，但引擎仍可能停在旧值
    // （陈旧帧、重建失败）：补一次对账，避免变量与引擎长期不一致。
    if (!out.writeVolume && applyVolume) _reconcileClockVolume();
    // 所有「离开过渡语境」的路径（暂停/停止、进度跳转、上下首、起播失败、
    // 曲终未淡出、队列结束、关闭过渡）都收敛到本方法：在途交叉过渡与预载
    // 必须随之释放，否则会留下一个还在出声或常驻的辅助实例。
    _cancelAuxCrossfade(reason);
  }

  /// 取一个可用的辅助播放器：优先复用现存空闲实例，其次新建。
  ///
  /// 创建时关闭打断处理与 audio session 激活——辅助实例再申请一次音频焦点
  /// 会触发系统焦点转移，把正在出声的主实例打断（部分机型直接掉成静音）。
  Future<AudioPlayer?> _obtainAuxPlayer() async {
    _auxReleaseTimer?.cancel();
    _auxReleaseTimer = null;
    final existing = _auxPlayer;
    if (existing != null) {
      playbackChainLog('[歌曲过渡] 辅助播放器复用现存实例');
      return existing;
    }
    if (!_auxSupported) return null;
    if (xyHasAuxiliaryPlayer) {
      // 插件辅助槽被占但本端没有任何辅助对象：只有一种来源——上一次释放是
      // 「先置空引用、再异步拆除」，拆除超时（原生请求挂起 / handler 锁被在途
      // load 占住）后槽位记着旧 id 而实例已经没人持有。若在这里直接跳过，之后
      // 每次过渡都会跳过，双实例过渡就此永久失效（表现为「前两首能交叉，第三
      // 首起一直卡加载」）。因此先强制回收残留槽位，回收成功就继续建实例。
      final reclaimed = _forceReclaimAuxSlot('新建前发现残留槽位');
      if (!reclaimed || xyHasAuxiliaryPlayer) {
        _auxSlotStuckHits += 1;
        playbackChainLog(
          '[歌曲过渡] 插件辅助槽仍被占用（自愈失败第 $_auxSlotStuckHits 次），'
          '本次跳过多实例过渡',
        );
        if (_auxSlotStuckHits >= 3) {
          // 连续三次连强制回收都清不掉：认定插件侧槽位不可用，本进程回退单实例，
          // 避免每帧都打印同一条日志把链路日志刷爆。
          _auxSupported = false;
          playbackChainLog('[歌曲过渡] 插件辅助槽自愈连续失败，本进程回退单实例过渡');
        }
        return null;
      }
      playbackChainLog('[歌曲过渡] 插件辅助槽残留已回收，继续创建辅助实例');
      _auxSlotStuckHits = 0;
    }
    try {
      final player = AudioPlayer(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        audioLoadConfiguration: _buildLoadConfiguration(),
      );
      _auxPlayer = player;
      _auxLoadedPath = null;
      _auxFromPath = null;
      _auxProxyUrl = null;
      _auxVolume = 0.0;
      playbackChainLog('[歌曲过渡] 辅助播放器已创建（主+辅双实例）');
      return player;
    } catch (error) {
      _auxSupported = false;
      playbackChainLog('[歌曲过渡] 辅助播放器创建失败，回退单实例过渡：$error');
      return null;
    }
  }

  /// 释放辅助播放器（幂等）。这是「辅助实例生命周期」的唯一出口：
  /// 所有正常/异常路径最终都必须走到这里，否则原生 player 常驻内存构成泄漏。
  Future<void> _releaseAuxPlayer(
    String reason, {
    bool scheduleWhenBusy = false,
  }) async {
    final aux = _auxPlayer;
    if (aux == null) {
      // 本端已经没有辅助对象，但插件槽位可能因上一次拆除超时而残留：顺手兜一下，
      // 否则下一次建实例又会被「槽被占用」挡住。
      if (xyHasAuxiliaryPlayer) {
        _forceReclaimAuxSlot('释放时本端无实例（$reason）');
      }
      return;
    }
    if (_auxCrossfading || _auxPromoting) {
      if (scheduleWhenBusy) {
        _auxReleaseTimer?.cancel();
        _auxReleaseTimer = Timer(_auxIdleReleaseDelay, () {
          _auxReleaseTimer = null;
          if (_auxPreloading) {
            // 预载在途：实例正在被使用，重置空闲窗口，等预载收敛后再评估。
            _scheduleAuxIdleRelease();
            return;
          }
          unawaited(_releaseAuxPlayer('空闲超时'));
        });
      }
      return;
    }
    final generation = ++_auxReleaseGeneration;
    _auxReleaseTimer?.cancel();
    _auxReleaseTimer = null;
    _stopAuxTicker();
    _auxPlayer = null;
    _auxLoadedPath = null;
    _auxFromPath = null;
    _auxTargetIndex = -1;
    _auxFadeInStartedMs = null;
    _auxTrackEndedAtMs = null;
    _auxVolume = 0.0;
    // 记下辅助路的代理任务，实例真正 dispose 之后才注销：先注销会让
    // 实例拆除过程中的残余请求落到「未知 token」而报错。
    final auxProxyUrl = _auxProxyUrl;
    _auxProxyUrl = null;
    playbackChainLog('[歌曲过渡] 辅助播放器释放（$reason）');
    try {
      // stop 必须带超时：`_handler.stop()` 走插件内的串行锁，锁被在途 load
      // 占住时它会一直不返回；不设超时的话整个释放（含后面的 dispose）永远
      // 卡在这里，插件槽位再也清不掉，双实例过渡就此永久失效。
      await aux.stop().timeout(_auxStopTimeout);
    } catch (error) {
      playbackChainLog('[歌曲过渡] 辅助播放器 stop 失败（继续 dispose）：$error');
    }
    var disposed = false;
    try {
      // 插件侧 disposePlayer 会先清空槽位再拆原生 player；超时说明原生拆除
      // 没走完，此时槽位状态不可信任，交给下面的兜底统一核查。
      await aux.dispose().timeout(_auxDisposeTimeout);
      disposed = true;
    } catch (error) {
      playbackChainLog('[歌曲过渡] 辅助播放器 dispose 失败：$error');
    }
    if (auxProxyUrl != null) {
      // QMC 加密流的 token 只服务本辅助实例，退役后它再无用途；不注销会
      // 一直占着代理的 LRU 一格，把仍在播放的主路 token 挤向淘汰线。
      CloudPlaybackProxy.instance.releaseByUrl(auxProxyUrl, label: '辅助释放');
    }
    // 槽位兜底：无论 stop/dispose 成败，只要本端已无辅助对象、也没有更新的
    // 释放/新建在途，而插件仍占着槽位，就强制回收，保证下一次过渡一定能再建
    // 实例。
    if (generation == _auxReleaseGeneration &&
        _auxPlayer == null &&
        xyHasAuxiliaryPlayer) {
      _forceReclaimAuxSlot('释放后槽位残留（$reason）');
    }
    if (!disposed) {
      playbackChainLog('[歌曲过渡] 辅助播放器拆除未确认完成（$reason），已走槽位兜底');
    }
  }

  /// 强制回收插件侧残留的辅助槽（自愈兜底，返回是否确实回收到了槽位）。
  ///
  /// 只清槽位引用、异步拆除实例本体：槽位立刻可用，避免「槽被占但无对应对象」
  /// 把后续所有过渡永久挡在单实例路径上。
  bool _forceReclaimAuxSlot(String reason) {
    try {
      final reclaimed = xyForceReleaseAuxiliaryPlayer();
      playbackChainLog(
        '[歌曲过渡] 插件辅助槽强制回收（$reason）：'
        '${reclaimed ? '已清空残留槽位' : '插件侧本就空闲'}',
      );
      return reclaimed;
    } catch (error) {
      playbackChainLog('[歌曲过渡] 插件辅助槽强制回收失败（$reason）：$error');
      return false;
    }
  }

  /// 安排一次空闲释放（过渡结束后的兜底回收）。
  void _scheduleAuxIdleRelease() {
    final aux = _auxPlayer;
    if (aux == null || _auxCrossfading || _auxPromoting) return;
    // 已预载好下一曲的实例保留到空闲窗口结束，让紧邻的下一次过渡直接复用。
    _auxReleaseTimer?.cancel();
    _auxReleaseTimer = Timer(_auxIdleReleaseDelay, () {
      _auxReleaseTimer = null;
      if (_auxPreloading) {
        // 预载在途：实例正在被使用（音源解析可能长达十余秒），此时回收会让
        // 预载结果作废、并在拆除窗口里把槽位搅成残留。重置窗口，等预载收敛。
        _scheduleAuxIdleRelease();
        return;
      }
      unawaited(_releaseAuxPlayer('空闲超时'));
    });
  }

  /// 取消在途的交叉过渡（离开过渡语境时必须调用）：
  /// 停掉辅助出声、清空预载槽，预载实例保留下来等待空闲回收。
  void _cancelAuxCrossfade(String reason) {
    if (!_auxCrossfading &&
        _auxLoadedPath == null &&
        _auxTargetIndex < 0 &&
        _auxFadeInStartedMs == null) {
      return;
    }
    final aux = _auxPlayer;
    final wasCrossfading = _auxCrossfading;
    _auxCrossfading = false;
    _auxFadeInStartedMs = null;
    _auxTrackEndedAtMs = null;
    _auxTargetIndex = -1;
    _auxLoadedPath = null;
    _auxFromPath = null;
    _stopAuxTicker();
    if (aux != null && wasCrossfading) {
      playbackChainLog('[歌曲过渡] 交叉过渡取消（$reason），辅助实例受控释放');
      unawaited(_releaseAuxPlayer(reason));
      return;
    }
    playbackChainLog('[歌曲过渡] 交叉过渡语境失效（$reason）');
    _scheduleAuxIdleRelease();
  }

  /// 解析辅助实例要加载的音源。
  ///
  /// 刻意只覆盖「本地文件」与「插件/在线直链」两类：需要走 Rust 空间音频
  /// 解码、QMC 回环代理、本地 HTTP 代理的音源一律返回 null 回退单实例路径，
  /// 这些链路共用主实例的代理/缓存与 DSP 管线，双实例会互相打架。
  Future<AudioSource?> _auxAudioSourceFor(QueueItem item) async {
    final type = playbackSourceTypeFor(item);
    final mediaItem = await _systemMediaItem(item);
    switch (type) {
      case PlaybackSourceType.localFile:
        return AudioSource.file(item.path, tag: mediaItem);
      case PlaybackSourceType.networkUrl:
        final uri = Uri.tryParse(item.path);
        if (uri == null || !uri.hasScheme) return null;
        return AudioSource.uri(uri, tag: mediaItem);
      case PlaybackSourceType.plugin:
      case PlaybackSourceType.lx:
        final pluginData = item.pluginData;
        if (pluginData == null || pluginData.isEmpty) return null;
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        final plugin = plugins
            .where((candidate) => candidate.id == item.pluginId)
            .firstOrNull;
        if (plugin == null) return null;
        final quality =
            _ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ??
            '320k';
        final resolved = await _ref
            .read(pluginRuntimeProvider)
            .resolveMediaSource(plugin, pluginData, preferredQuality: quality);
        final uri = Uri.tryParse(resolved.url);
        if (uri == null || !uri.hasScheme) return null;
        final ekey = resolved.ekey;
        if ((ekey ?? '').isNotEmpty) {
          // QMC 加密流（在线音源主力）必须经本地回环代理边拉边解密。代理侧
          // 按 token 分派任务：每条任务持有自己的 ekey 与解密游标、按
          // Content-Range 起点重新定位密钥流，两路并发互不干扰——所以
          // 「双实例与代理通道互斥」的前提并不成立，此前若据此直接跳过，
          // 结果就是全部在线曲目退化为曲尾淡出后静音再起播。
          // 辅助路登记成功后，同一 token 必须在辅助实例释放时注销
          // （见 _releaseAuxPlayer），否则会挤占主路的 LRU 名额。
          try {
            final proxyUrl = await CloudPlaybackProxy.instance.register(
              resolved.url,
              resolved.headers,
              '辅助预载',
              ekey: ekey,
            );
            _auxProxyUrl = proxyUrl;
            return AudioSource.uri(Uri.parse(proxyUrl), tag: mediaItem);
          } catch (error) {
            playbackChainLog('[歌曲过渡] 辅助代理登记失败，回退单实例过渡：$error');
            return null;
          }
        }
        return AudioSource.uri(
          uri,
          headers: resolved.headers.isEmpty ? null : resolved.headers,
          tag: mediaItem,
        );
    }
  }

  /// 预载下一曲到辅助实例（曲尾窗口内完成解码，交叉时能立即出声）。
  Future<void> _preloadAuxFor(int index) async {
    if (_auxPreloading || _auxPromoting) return;
    if (index < 0 || index >= state.queue.length) return;
    final item = state.queue[index];
    final fromPath = state.current?.path;
    // 同一组曲目失败过就不再重试（避免 ticker 反复建/拆辅助实例）。
    if (_auxPreloadFailedPath == item.path &&
        _auxPreloadFailedFrom == fromPath) {
      return;
    }
    _auxPreloading = true;
    _auxTargetIndex = index;
    _auxPreloadAttempts += 1;
    final stopwatch = Stopwatch()..start();
    try {
      final aux = await _obtainAuxPlayer();
      if (aux == null) {
        _auxTargetIndex = -1;
        return;
      }
      final source = await _auxAudioSourceFor(item);
      if (source == null) {
        playbackChainLog(
          '[歌曲过渡] 辅助预载跳过（音源类型不支持双实例）：'
          '${p.basename(item.path)}',
        );
        _auxTargetIndex = -1;
        _markAuxPreloadFailed(item.path, fromPath);
        _scheduleAuxIdleRelease();
        return;
      }
      await aux
          .setAudioSource(source, preload: true)
          .timeout(_auxPreloadTimeoutNow);
      // 预载期间语境已变（用户切歌/暂停/自愈重建）：这份预载结果不能用于
      // 交叉，但实例本身仍然健康——保留实例供下一次预载直接覆盖，别在这里
      // 拆掉：拆建窗口正是槽位残留的高发地。
      if (state.current?.path != fromPath || _auxPlayer != aux) {
        playbackChainLog('[歌曲过渡] 辅助预载结果作废（语境已变）');
        _auxLoadedPath = null;
        _auxTargetIndex = -1;
        return;
      }
      _auxLoadedPath = item.path;
      _auxFromPath = fromPath;
      _auxVolume = 0.0;
      try {
        await aux.setVolume(0.0);
        await aux.setSpeed(_combinedEffectsSpeed());
        await aux.setPitch(_combinedEffectsPitch());
      } catch (_) {
        // 归属参数下发失败不影响「预载完成」这一事实，起播时再校正。
      }
      playbackChainLog(
        '[歌曲过渡] 辅助预载完成 ${stopwatch.elapsedMilliseconds}ms：'
        '${p.basename(item.path)}',
      );
      _adaptAuxPreloadLead(stopwatch.elapsedMilliseconds);
    } catch (error) {
      playbackChainLog('[歌曲过渡] 辅助预载失败，回退单实例过渡：$error');
      _auxTargetIndex = -1;
      _markAuxPreloadFailed(item.path, fromPath);
      if (_auxPlayer != null) {
        await _releaseAuxPlayer('预载失败');
      }
    } finally {
      _auxPreloading = false;
    }
  }

  /// 记录一次预载失败：同一组曲目累计两次即本段过渡不再尝试双实例。
  void _markAuxPreloadFailed(String nextPath, String? fromPath) {
    _auxPreloadFailedPath = nextPath;
    _auxPreloadFailedFrom = fromPath;
    if (_auxPreloadAttempts >= 2) {
      playbackChainLog('[歌曲过渡] 双实例预载连续失败，本段过渡回退单实例路径');
    }
  }

  /// 按本次实际预载耗时自适应预载提前量。
  ///
  /// 提前量必须装得下「音源解析 + 代理登记 + setAudioSource 解码」整条链路，
  /// 并留出并轨所需的淡入余量。音源解析会随会话变慢（实测 297ms → 10s+），
  /// 固定 12s 一旦装不下，交叉就退化为单实例切歌，听感上就是「卡一下再出声」。
  /// 变慢时立刻拉长窗口，变快时缓慢回收，避免窗口围绕临界值来回抖动。
  void _adaptAuxPreloadLead(int elapsedMs) {
    final needed = elapsedMs / 1000.0 + 4;
    final target =
        needed.clamp(_auxPreloadLeadMinSeconds, _auxPreloadLeadMaxSeconds);
    final next = target > _auxPreloadLeadSeconds
        ? target
        : _auxPreloadLeadSeconds - (_auxPreloadLeadSeconds - target) * 0.2;
    if ((next - _auxPreloadLeadSeconds).abs() < 0.5) return;
    _auxPreloadLeadSeconds = next;
    playbackChainLog(
      '[歌曲过渡] 预载提前量自适应：${next.toStringAsFixed(1)}s'
      '（本次预载 ${elapsedMs}ms）',
    );
  }

  /// 曲尾窗口内的交叉过渡前置判断（由 [_checkSongTransition] 每 tick 驱动）。
  void _maybeStartAuxCrossfade(SongTransitionInput input) {
    if (!_auxSupported || _auxCrossfading || _auxPromoting) return;
    if (!input.enabled || !input.hasNext) return;
    if (input.paused || input.loading || input.mutedClock) return;
    if (_dspPipelineActive || _videoMediaBridgeActive || _rebuildingPlayer) {
      return;
    }
    // 预载允许在淡出窗口之前（idle 相位）就开始：预载链路实测 1.5–7s，若等到
    // 主路真正开始淡出才启动，完成时主路早已淡出过半，并轨窗口（15%）必然错过，
    // 最终退化成「主路淡到静音 → 下一首硬起」，听感就是根本没有过渡。
    final phase = _transitionEngine.phase;
    final inFadeOut = phase == SongTransitionPhase.tailFadeOut;
    if (!inFadeOut && phase != SongTransitionPhase.idle) return;
    if (state.queue.length < 2) return;
    final next = _pickNextIndex();
    if (next < 0) return;
    final item = state.queue[next];
    // 预载窗口：距曲尾只剩 _auxPreloadLeadSeconds 就先解码下一曲，不再等
    // 主路开始压音量。预载链路（解析音源 → 登记代理 → setAudioSource 解码）
    // 实测常落在 1–4s，等窗口真正打开才动手，辅路十有八九赶不上并轨。
    final remaining = state.duration - state.position;
    final inPreloadWindow =
        state.duration > 0 &&
        remaining <= _auxPreloadLeadSeconds &&
        remaining >= -1.0;
    if (_auxLoadedPath != item.path) {
      if (!inPreloadWindow) return;
      if (!_auxPreloading && _auxTargetIndex != next) {
        unawaited(_preloadAuxFor(next));
      }
      return;
    }
    if (!inPreloadWindow) return;
    // 并轨只发生在主路淡出窗口内：idle 阶段只做预载。
    if (!inFadeOut) return;
    // 并轨时机：主路淡出必须刚起步才允许加入。主路已经压到很低再加入，
    // 辅路会以可观音量凭空弹出；宁可不并轨、退回单实例淡出。
    final progress = _transitionEngine.crossfadeProgress;
    if (progress != null) {
      if (progress > _auxCrossfadeJoinLimit) return;
    } else if (remaining > _auxFadeInSeconds || remaining < -0.5) {
      // 拿不到引擎进度（相位切换那一帧）：退回「剩余秒数落在淡入时长内」。
      return;
    }
    _beginAuxFadeIn(next);
  }

  /// 辅助实例开始从 0 淡入（此时主实例已按等功率曲线淡出）。
  void _beginAuxFadeIn(int index) {
    final aux = _auxPlayer;
    if (aux == null || index < 0 || index >= state.queue.length) return;
    final item = state.queue[index];
    if (_auxLoadedPath != item.path) return;
    _auxTargetIndex = index;
    _auxFromPath = state.current?.path;
    _auxCrossfading = true;
    _auxFadeInStartedMs = _transitionClock.elapsedMilliseconds;
    _auxProgressPeak = 0.0;
    _auxTrackEndedAtMs = null;
    // 并轨瞬间先把辅路音量摆到「主路当前进度对应的 incoming」：两路能量和
    // 从此保证为 1，不会出现辅路从 0 起跳、主路却已压掉一半的空洞。
    final joinProgress = _transitionEngine.crossfadeProgress;
    if (joinProgress != null && joinProgress > 0) {
      _auxProgressPeak = joinProgress;
      unawaited(_writeAuxVolume(songTransitionGainsAt(joinProgress).incoming));
    }
    playbackChainLog('[歌曲过渡] 交叉淡入开始：${p.basename(item.path)}');
    _startAuxTicker();
    unawaited(() async {
      final player = aux;
      try {
        await player.seek(Duration.zero);
        // 升格往往就在这次 seek 期间完成（曲终帧的过渡进度直接是 1.0）：
        // 此时 _auxCrossfading 已被清掉，但 player 恰恰已经是主播放器，
        // 这一次 play() 正是「新曲自然起播」的唯一来源，绝不能跳过。
        if (!_auxCrossfading && !identical(_player, player)) return;
        await player.play();
      } catch (error) {
        // 异步起播失败时曲终事件早已返回（_onTrackEnd 已经把接棒权交给
        // 辅助实例），此刻必须自己把常规切歌补回来，否则会停在「曲终后
        // 无任何播放器出声」的静默态。
        // 但若已被升格（player 现在是主播放器），接棒权已经完成交接，
        // 这里再 _playAt 会把刚升上来的新主又切一次，直接放弃即可。
        if (!identical(_auxPlayer, player)) {
          playbackChainLog('[歌曲过渡] 升格后起播失败，交由常规链路重试：$error');
          return;
        }
        final stillOurs = _auxCrossfading;
        playbackChainLog('[歌曲过渡] 辅助起播失败，回退单实例过渡：$error');
        _cancelAuxCrossfade('辅助起播失败');
        if (stillOurs && !_manualPause && index < state.queue.length) {
          playbackChainLog(
            '[歌曲过渡] 辅助起播失败，回落常规切歌：'
            '${p.basename(state.queue[index].path)}',
          );
          await _playAt(index);
        }
      }
    }());
  }

  void _startAuxTicker() {
    _auxTicker?.cancel();
    _auxTicker = Timer.periodic(const Duration(milliseconds: 50), (_) {
      _tickAuxCrossfade();
    });
  }

  void _stopAuxTicker() {
    _auxTicker?.cancel();
    _auxTicker = null;
  }

  /// 交叉窗口推进：辅助从 0 升到满，满增益即完成升格。
  void _tickAuxCrossfade() {
    if (!_auxCrossfading) {
      _stopAuxTicker();
      return;
    }
    final startedMs = _auxFadeInStartedMs;
    if (startedMs == null) return;
    final elapsedMs = _transitionClock.elapsedMilliseconds - startedMs;
    // 曲终事件已到但迟迟没完成：按截止时间强制推进到满增益，避免
    // 「主播放器已停、辅助还停在低音量」滞留。
    final trackEndedAt = _auxTrackEndedAtMs;
    final forcedDone =
        trackEndedAt != null &&
        _transitionClock.elapsedMilliseconds - trackEndedAt >
            _auxCrossfadeDeadline.inMilliseconds;
    double progress;
    if (forcedDone) {
      progress = 1.0;
    } else {
      // 与主路共用同一个进度源：主路的 outgoing 与辅路的 incoming 取自同一
      // 条等功率曲线，重叠窗口里两路能量和恒为 1，这才是「听得出」的交叉。
      // 引擎进度缺失（相位切换那一帧、引擎复位）才退回墙钟估算。
      final engineProgress = _transitionEngine.crossfadeProgress;
      // 墙钟只作「主路淡出已走完 / 曲终已到」之后的兜底：早并轨时引擎进度
      // 可能短暂缺失，若按 1.2s 墙钟直接判满，会在主路还有好几秒淡出时就
      // 升格，两路同时满响就是一次爆音。此时宁可停在当前进度等下一帧。
      final allowWallClock =
          _transitionEngine.phase == SongTransitionPhase.awaitingSwitch ||
          _transitionEngine.phase == SongTransitionPhase.headFadeIn ||
          _auxTrackEndedAtMs != null;
      final wallClock = (elapsedMs / 1000.0 / _auxFadeInSeconds).clamp(
        0.0,
        1.0,
      );
      final candidate = engineProgress ?? (allowWallClock ? wallClock : 0.0);
      // 峰值锁：进度只许前进。升格前后引擎进度会重排，直接采信会让辅路
      // 先掉回起点再跳满，听感是一次断崖加一次爆音。
      if (candidate > _auxProgressPeak) _auxProgressPeak = candidate;
      progress = _auxProgressPeak;
    }
    unawaited(_writeAuxVolume(songTransitionGainsAt(progress).incoming));
    if (progress >= 1.0) {
      _stopAuxTicker();
      unawaited(_promoteAuxToPrimary(forcedDone ? '交叉超时兜底' : '交叉完成'));
    }
  }

  Future<void> _writeAuxVolume(double gain) async {
    final aux = _auxPlayer;
    if (aux == null) return;
    final target = (_effectiveClockVolume() * gain).clamp(0.0, 1.0);
    if ((target - _auxVolume).abs() < 0.0015) return;
    _auxVolume = target;
    try {
      await aux.setVolume(target);
    } catch (_) {
      // 实例重建中：忽略，下一帧会再写。
    }
  }

  /// 交叉完成：辅助升为主播放器，旧主降级释放。
  ///
  /// 槽位对调在插件内完成（[xyPromoteAuxiliaryToMain]：辅助的原生实例换到
  /// 主 id、均衡器/响度门面重新 bind 到它、旧主转入辅助槽），宿主侧再镜像
  /// 字段、重挂事件流、重装媒体会话桥接，通知栏/锁屏由新主继续广播。
  Future<void> _promoteAuxToPrimary(String reason) async {
    if (_auxPromoting) return;
    final aux = _auxPlayer;
    final targetIndex = _auxTargetIndex;
    if (aux == null || !_auxCrossfading || targetIndex < 0) return;
    if (targetIndex >= state.queue.length) {
      _cancelAuxCrossfade('升格目标越界');
      return;
    }
    _auxPromoting = true;
    _stopAuxTicker();
    final item = state.queue[targetIndex];
    final oldMain = _player;
    var swapped = false;
    try {
      swapped = xyPromoteAuxiliaryToMain();
    } catch (error) {
      playbackChainLog('[歌曲过渡] 槽位对调异常，回退单实例过渡：$error');
      swapped = false;
    }
    if (!swapped) {
      _auxCrossfading = false;
      _auxFadeInStartedMs = null;
      _auxTargetIndex = -1;
      _auxLoadedPath = null;
      _auxFromPath = null;
      _auxTrackEndedAtMs = null;
      await _releaseAuxPlayer('槽位对调失败');
      _auxPromoting = false;
      await _playAt(targetIndex);
      return;
    }
    try {
      // ① 宿主镜像：原生句柄已经跟着对象走，字段直接交换即可。
      _player = aux;
      _auxPlayer = oldMain;
      _auxLoadedPath = null;
      _auxFromPath = null;
      // 原辅助路的代理 token 从此由「新主」持有并持续刷新 lastUsed，归
      // 代理 LRU 管理；不能再挂在辅助释放路径上，否则旧主退役时会把它注销，
      // 正在出声的新主下一次 Range 续传就会落到未知 token。
      _auxProxyUrl = null;
      _auxCrossfading = false;
      _auxFadeInStartedMs = null;
      _auxTrackEndedAtMs = null;
      _auxTargetIndex = -1;
      _auxVolume = 0.0;
      // ② 状态层接管：与常规切歌保持同一套账面（统计/队列下标/播放态），
      //    否则进度条、歌词、通知栏仍停在上一曲。
      final previous = state;
      _flushPlaybackStats(previous);
      _beginStatsSession(item, initialPositionMs: 0);
      _statsPlayEventRecorded = true;
      _skipTailHandled = false;
      _manualPause = false;
      _consecutivePlaybackFailures = 0;
      _resetFailureStrategyCounters();
      _playRequestId += 1;
      _preparedSourceRequestId = _playRequestId;
      state = state.copyWith(
        queueIndex: targetIndex,
        current: item,
        isPlaying: true,
        position: 0,
        duration: item.durationMs / 1000.0,
        isLoading: false,
        errorMessage: null,
      );
      // ③ 主态事件链路重挂：旧的三条订阅指向旧主，必须摘掉后在新主上重建。
      await _detachPlayerStreamsForSwap();
      _attachPlayerStreams();
      _startPositionFallbackPump();
      // ④ 音量归位：过渡增益回满，新主按用户音量出声。
      _resetTransitionGain('交叉过渡接管');
      _syncTransitionTicker();
      // 起播兜底：并轨早期（淡出刚起步就接管）时，_beginAuxFadeIn 里的
      // seek+play 协程还没跑到 play()，升格后就没有任何人命令新主出声，
      // 结果就是「旧主已淡到静音、新主停在 0s 不出声」。这里补一次 play，
      // 保证升格完成即出声；已在播放时 play() 是幂等的。
      if (!_player.playing) {
        try {
          await _player.play();
          playbackChainLog('[歌曲过渡] 升格后补发起播（新主此前未开始播放）');
        } catch (error) {
          playbackChainLog('[歌曲过渡] 升格后补发起播失败：$error');
        }
      }
      // 引擎对象换了：作废串行通道的「已落地值」记录，避免对账骗过自己。
      _clockVolumeWriter.invalidate();
      await _writeClockVolume();
      _auxPreloadAttempts = 0;
      _auxPreloadFailedPath = null;
      _auxPreloadFailedFrom = null;
      // ⑤ 媒体会话：桥接按 handler 身份重装，通知栏/锁屏状态与控件从此由
      //    新主继续广播（不重装会冻结在旧主的最后一帧）。
      _installMediaSessionBridge();
      _mediaSessionBridge?.syncMediaItem(item);
      // ⑥ 旧主退役：它已落在插件辅助槽，dispose 会命中辅助槽并清空原生实例。
      //    先解除「升格中」标记，否则释放入口会把本次释放当成忙时跳过。
      _auxPromoting = false;
      await _releaseAuxPlayer('交叉完成，旧主退役');
      unawaited(_addToRecentHistory(item));
      _schedulePersistSession();
      playbackChainLog(
        '[歌曲过渡] 交叉过渡完成（$reason）：辅助升为主播放器，'
        '旧主已释放；当前曲=${p.basename(item.path)}',
      );
    } catch (error) {
      playbackChainLog('[歌曲过渡] 升格后续处理失败，回退单实例切歌：$error');
      _auxCrossfading = false;
      _auxFadeInStartedMs = null;
      _auxTrackEndedAtMs = null;
      await _releaseAuxPlayer('升格异常');
      await _playAt(targetIndex);
    } finally {
      _auxPromoting = false;
    }
  }

  /// 语境维护：只要主播放器离开「曲尾过渡」语境，在途交叉过渡与预载一律释放。
  void _maintainAuxPlayer(SongTransitionInput input) {
    // 当前曲换了人：上一组「失败即放弃」的记录随之作废，新一组重新给机会。
    if (_auxPreloadFailedFrom != null &&
        state.current?.path != _auxPreloadFailedFrom) {
      _auxPreloadFailedPath = null;
      _auxPreloadFailedFrom = null;
      _auxPreloadAttempts = 0;
    }
    if (_auxPlayer == null) return;
    if (_auxPreloading || _auxPromoting) return;
    // 退出条件收敛在纯函数里（song_transition.dart），既能单测覆盖每一条
    // 「离开过渡语境」的路径，也保证日志能看出是哪一条触发了释放。
    final exitReason = auxTransitionExitReason(
      enabled: input.enabled,
      paused: input.paused,
      loading: input.loading,
      mutedClock: input.mutedClock,
      manualPause: _manualPause,
      rebuilding: _rebuildingPlayer,
      dspPipelineActive: _dspPipelineActive,
      videoBridgeActive: _videoMediaBridgeActive,
      targetIndex: _auxTargetIndex,
      queueLength: state.queue.length,
      // 主播放器已换人（用户切歌/跳转）：预载与交叉都作废。
      fromPathChanged:
          _auxFromPath != null && state.current?.path != _auxFromPath,
    );
    if (exitReason != null) {
      _cancelAuxCrossfade('离开过渡语境：$exitReason');
    }
  }

  /// 换主前摘掉旧主的三条事件订阅（新主随后用 [_attachPlayerStreams] 重建）。
  Future<void> _detachPlayerStreamsForSwap() async {
    await _posSub?.cancel();
    _posSub = null;
    await _durSub?.cancel();
    _durSub = null;
    await _errorSub?.cancel();
    _errorSub = null;
    await _stateSub?.cancel();
    _stateSub = null;
  }

  /// 把音效页的均衡器/前级应用到播放引擎。
  ///
  /// 普通输出（扬声器/蓝牙）走系统原生音效：10 段均衡器增益按对数频率
  /// 轴插值映射到设备实际频段（常见 5 段），前级（preamp）作为整体 dB
  /// 增益走原生响度增益器。均衡器未随
  /// audio session 创建（首次 load 前）时门面自动缓存，load 后重放。
  Future<void> _applyEffectsEqualizer(EffectsSettings fx) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await xyAndroidEqualizer.applyMapped(
        enabled: fx.equalizerEnabled,
        gains: fx.gains,
        centerFrequencies: eqCenterFrequencies,
      );
      final boost = fx.preamp;
      // 前级随均衡器开关。
      final loudness = fx.equalizerEnabled
          ? boost
          : 0.0;
      await xyLoudnessEnhancer.apply(
        enabled: loudness.abs() > 0.01,
        targetGain: loudness,
      );
    } catch (error) {
      debugPrint('音效均衡器应用失败：$error');
    }
  }

  /// 音效页变速变调与播放页倍速的合成速度：播放页倍速为档位式
  /// （0.5/0.8/1.0/1.5/2.0），音效页变速为连续百分比，两者相乘。
  double _combinedEffectsSpeed() {
    final fx = _ref.read(effectsProvider).valueOrNull;
    final rate = fx?.playbackRate ?? 100;
    return (state.playbackSpeed * rate / 100).clamp(0.25, 4.0);
  }

  /// 合成变调：音效页变调百分比；「保持音调」关闭时变速会连带变调
  /// （与 ExoPlayer 的 PlaybackParameters 语义一致）。
  double _combinedEffectsPitch() {
    final fx = _ref.read(effectsProvider).valueOrNull;
    var pitch = (fx?.pitchShift ?? 100) / 100;
    if (fx?.preservesPitch == false) {
      pitch *= _combinedEffectsSpeed();
    }
    return pitch.clamp(0.5, 2.0);
  }

  Future<void> _effectsPlaybackParams = Future<void>.value();
  int _effectsPlaybackParamsRevision = 0;

  /// 连续拖动滑条时跳过已经过期的设置，避免旧参数在切歌或重建后落地。
  Future<void> _applyEffectsSpeedPitch() {
    final revision = ++_effectsPlaybackParamsRevision;
    _effectsPlaybackParams = _effectsPlaybackParams.then((_) async {
      if (revision != _effectsPlaybackParamsRevision) return;
      final player = _player;
      final speed = _combinedEffectsSpeed();
      final pitch = _combinedEffectsPitch();
      try {
        if (player.speed != speed) await player.setSpeed(speed);
        if (revision != _effectsPlaybackParamsRevision ||
            !identical(player, _player)) {
          return;
        }
        if (player.pitch != pitch) await player.setPitch(pitch);
      } catch (error) {
        debugPrint('音效变速变调应用失败：$error');
      }
    });
    return _effectsPlaybackParams;
  }
  // 音频中断由本类按设置处理：开启“不中断”时忽略其他应用的音频焦点
  // 中断，避免 just_audio 默认行为直接暂停当前歌曲。
  // 均衡器音效经 xyAndroidEqualizer 门面驱动真实平台播放器上的原生
  // 均衡器（fork 注入）；不能挂入本播放器管线：经 just_audio_background
  // 代理的激活发生在首次 load 前，Java 侧均衡器尚未随 audio session
  // 创建，空指针会中断 setPlatform 使播放卡死。
  // 非 final：主线程楔死自愈会重建播放器实例（见 [_rebuildPlayer]），
  // 新实例同样以 handleInterruptions:false 创建，行为与原实例一致。
  // 内存治理 ⑦：创建时收紧 ExoPlayer 缓冲（见 [_buildLoadConfiguration]）。
  late AudioPlayer _player;

  // ---- 内存治理（图1/图2 方案落地）----
  /// 原生内存压力通道：onTrimMemory（⑥）/ Native Heap 监控（⑪）事件。
  static const _memoryChannel =
      MethodChannel('com.xymusic.mobile/memory_pressure');
  /// 小米机型单独降低缓冲（⑫）：匿名堆/Native Heap 增长在小米 ROM 上
  /// 不回退，缓冲再收紧一档（见 [_buildLoadConfiguration]）。
  bool _nativeIsXiaomi = false;
  /// B7：荣耀（HONOR）机型标记（原生侧按 Build.MANUFACTURER 判定）。
  /// 荣耀 ROM 在长时前台音频下对线程调度与网络栈的收敛更激进，在线流
  /// 接管时更容易出现「双轨下载互抢带宽 → 管线饥饿 → 静音块卡顿」，
  /// 因此该类机型单独放宽接管延迟、提前饥饿干预（见
  /// [_scheduleDeferredDspTakeover] / [_starvationThreshold]）。
  bool _nativeIsHonor = false;
  /// 长时播放累计时长：连续播放满 [_rebuildAfterPlay] 后重建播放器（⑨），
  /// 避开系统 Codec/AudioTrack 缓存累积。
  Duration _playbackSinceRebuild = Duration.zero;
  static const _rebuildAfterPlay = Duration(minutes: 90);

  /// 【P1-1】自上次重建以来的「音源加载次数」：失败重试、降档、换源都会
  /// 让同一播放器实例反复 setUrl，而每次加载都会在 native 侧新建 loader
  /// 与解码器（Dart 堆看不到这部分占用）。连续播放时长判据
  /// [_rebuildAfterPlay] 在失败-重试循环里永远攒不满，因此补一条按次数的
  /// 重建判据，达阈值即重建实例回收 native 残留。
  int _loadAttemptsSinceRebuild = 0;
  static const int _loadAttemptsBeforeRebuild = 6;
  /// 正在重建播放器（防止 probe 重入）。
  bool _rebuildingPlayer = false;
  /// 【核心修复②a】重建期间到达的播放请求：重建时旧实例已 dispose、新实例
  /// 音源尚未 prepare，此时放行 `_startPlayback` 的 play() 会打在空实例上
  /// （无声、进度不动、状态却显示播放中）。改动由 [_startPlayback] 入口
  /// 记录、[_rebuildPlayer] 结束时按就绪情况补执行。
  int? _pendingPlayRequestId;
  /// 重建窗口内到达的「按队列下标重播」请求（外部播放键走 [_playAt] 时）：
  /// [_playAt] 入口发现 [_rebuildingPlayer] 为真就记下标与进度，重建结束由
  /// [_flushPendingPlayAt] 补执行。此前 [_playAt] 没有这层守卫，重建（内存
  /// 治理释放 / 主线程楔死自愈）与通知栏播放键撞车时会在旧实例刚 dispose 的
  /// 同时刻 setAudioSource，表现为「点了没反应，进软件再点才行」。
  int? _pendingPlayAtIndex;
  double _pendingPlayAtSecs = 0;
  /// 外部媒体按键去重窗口（见 [_handleExternalPausePressed]）。
  ///
  /// 2026-11-20 vivo V2359A 实测：vivo/OriginOS 的按键回声与重复广播都在
  /// 300ms 内，而用户真实连按的间隔普遍 ≥800ms。原 3s 窗口过宽，把 11 次
  /// 点击里的 4 次真实重按当回声吞掉；取 1200ms 并在窗口内追加「播放状态
  /// 是否变化」判据，既能挡住回声，又不会吃掉用户的新按键。
  static const Duration _externalKeyDedupWindow = Duration(milliseconds: 1200);

  /// 外部（通知栏/锁屏/耳机）播放键恢复后的无声探活计时器与令牌。
  ///
  /// 非久置场景（只是暂停了一会儿）在部分 ROM 上 ExoPlayer 的 AudioSink 已经
  /// 静默失活：play() 不报错、推算时钟照走，但完全没有声音；原实现只有
  /// 「回前台」的生命周期回调才会触发 [_reattachAudioSink] 修它——用户侧
  /// 现象正是「通知栏能暂停，必须进软件才能继续播放」。这里把探活挂到外部
  /// 按键路径上，不等回前台。
  Timer? _externalResumeProbeTimer;
  int _externalResumeProbeToken = 0;
  /// 最近一次外部媒体按键（含播放/暂停，X100s 上两者都以 pause 形态到达）
  /// 被受理的时刻。窗口内且播放状态未变化才视为重按/回声忽略
  /// （见 [_handleExternalPausePressed] 的统一防抖）。
  DateTime? _lastExternalStalePauseAt;

  /// 最近一次外部媒体按键被受理时的「用户感知在播」快照。
  ///
  /// 2026-11-20 vivo V2359A 实测：固定 3s 时间窗会把间隔 1~2s 的真实重按
  /// 当成回声吞掉（149 条日志里 11 次点击有 4 次被忽略）。改为「时间窗 +
  /// 状态是否变化」双判据——上次按键之后播放状态已经变了，说明那一次生效
  /// 了，本次是用户的新操作，必须放行。
  bool? _lastExternalKeyStateAtPress;
  /// 暂停后补推播放状态的计时器与令牌（见
  /// [_scheduleMediaSessionRefreshAfterPause]）。
  Timer? _mediaSessionRefreshTimer;
  int _mediaSessionRefreshToken = 0;
  /// 主线程心跳探测定时器（见 [_startPlayerHeartbeat]）。
  Timer? _playerHeartbeatTimer;

  /// 楔死探测复用设备信息通道的 audioProbe（原生主线程处理，2s 超时即
  /// 视为主线程响应异常；无需新增原生通道）。
  static const _diagChannel = MethodChannel('com.xymusic.mobile/device_info');
  /// Dart root isolate 存活心跳（原生 FreezeProbe 按此推算 isolate 是否停摆）。
  Timer? _isolateHeartbeatTimer;

  final Random _rand = Random();
  StreamSubscription<Duration?>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<dynamic>? _stateSub;
  StreamSubscription<AudioInterruptionEvent>? _audioInterruptionSub;
  StreamSubscription<void>? _becomingNoisySub;
  Timer? _sleepTimer;
  Timer? _sleepTimerTicker;
  Timer? _statsFlushTimer;
  Timer? _desktopLyricsSyncTimer;
  bool _manualPause = false;
  bool _wasInterrupted = false;
  bool _handlingTrackEnd = false;
  // 自定义播放区间的尾部跳过防重复触发标记：播放进度到达「总时长 -
  // 跳过尾部秒数」时置位并只触发一次切歌/循环；每次起播（_playAt）复位，
  // 单曲循环重播后进度回落到区间内时也会自动复位。
  bool _skipTailHandled = false;
  bool _notificationPermissionChecked = false;
  int _playRequestId = 0;
  // 标识当前 just_audio 音频源属于哪一次切歌请求。切歌时网络音源解析和
  // 系统媒体权限请求都可能异步完成，过期请求不能再调用 play()，否则会
  // 出现界面已经显示新歌但实际仍播放旧歌（或下一首）的错位。
  int? _preparedSourceRequestId;
  Future<void>? _clockSeekInFlight;

  bool get _isPreparingTrackPosition =>
      state.isLoading && _preparedSourceRequestId != _playRequestId;

  // just_audio 的 setUrl/setFilePath 必须按顺序执行，避免两个并发切歌请求
  // 在原生层交错完成，最后把旧音源覆盖到新歌曲上。
  Future<void> _sourceOperation = Future<void>.value();
  ({int requestId, Stopwatch watch})? _startupReadyTrace;
  String? _lastFailureKey;
  // 连续播放失败计数：起播成功（音源就绪）时清零。换源重试风暴会
  // 把后端限流窗口越撞越长，连续失败达到阈值后停止自动切下一首，
  // 停止扩散并明确报错（见 _handlePlaybackFailure）。
  int _consecutivePlaybackFailures = 0;
  static const int _maxConsecutivePlaybackFailures = 3;
  // 播放失败策略计数（按当前失败歌曲归组，切歌后自动重置）：
  // 优先重试当前歌的次数、自动换源次数与已尝试过的音源（防止在
  // 两个坏源之间来回切换形成死循环）。起播成功时整体清零。
  String _failureStrategyPath = '';
  int _playbackRetryAttempts = 0;
  int _playbackSwitchAttempts = 0;
  final Set<String> _switchAttemptedPluginIds = {};
  // “降低音质”步骤已尝试过的档位（防止同一档反复重解析死循环）。
  final Set<String> _qualityDropAttemptedTiers = {};
  // 连续自动本地替换次数：在线音源失败后换成同名本地文件，若本地文件
  // 仍失败又会再次触发替换，必须在有限次后停手，否则「失败→替换→再
  // 失败」会把主 isolate 拖死并耗尽内存。起播成功时清零。
  int _autoRelinkAttempts = 0;
  static const int _maxAutoRelinkAttempts = 2;
  int _relinkProposalId = 0;
  int _noticeId = 0;
  DateTime _lastPosPersist = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastVideoPath;
  bool _videoMediaBridgeActive = false;
  bool _syncingVideoMediaBridge = false;

  // ---- DSP 共享模式管线（混响/空间等高级音效）----
  // 高级音效系统原生 EQ（仅 5 段）无法实现：启用混响或空间音效时由
  // Rust AAudio 共享模式 DSP 管线出声（EQ/混响/空间/变速变调全链生效），
  // just_audio 同步转为静音时钟驱动媒体会话与进度（复用 B 站视频桥
  // 模式：通知栏/蓝牙/车机的播放暂停经 playerStateStream 自动同步管线，
  // 曲终由 just_audio 的 completed 事件照常驱动切歌）。
  bool _dspPipelineActive = false;
  // 管线已交叉淡变接管、成为实际出声源：此时 UI 进度（逐字歌词/进度条）
  // 改由管线音频位置驱动（见 [_syncPositionFromDspPipeline]），just_audio
  // 只是静音时钟——接管对齐存在残差（≤1.5s），若继续按时钟驱动歌词，
  // 歌词会领先声音最多 1.5s（用户反馈"声音好像慢一点"）。视频桥同款。
  bool _dspOwnsAudible = false;
  // 管线当前出声的歌曲路径（切歌/换源重启判定用）。
  String? _dspPipelinePath;
  // 管线启动失败冷却（60s）：坏源反复重建会拖慢切歌。
  DateTime? _dspFailUntil;
  // 最近一次交给 just_audio 的在线直链与防盗链头：DSP 流缓存直读复用
  // 同一直链（Rust 侧单连接流式下载，ExoPlayer 各自连接 CDN）。
  String? _dspStreamUrl;
  Map<String, String>? _dspStreamHeaders;
  // 最近一次交给 just_audio 的本地文件路径（Rust 管线直接 File::open）。
  // content:// 等 SAF 路径 Rust 无法读取，保持 null（不接管）。
  String? _dspLocalPath;
  // 管线播放态同步标记：避免 playerStateStream 每次事件重复下发
  // pause/resume（Rust 侧幂等但省一次 FFI 往返）。
  bool _dspPipelinePlaying = false;
  // 管线存活看门狗（断流重建，见 [_checkDspPipelineAlive]）。
  Timer? _dspWatchdogTimer;
  // 播放中开启高级音效时的接管防抖定时器（见 [_scheduleDspTakeover]）。
  Timer? _dspTakeoverTimer;
  // 起播后延迟接管的待办：just_audio 首次 ready（已拿到最小缓冲）后再启动
  // Rust 管线，避免其流缓存下载与 ExoPlayer 首次缓冲从 0 字节开始抢带宽
  // （见 [_startPlayback] / [_scheduleDeferredDspTakeover]）。
  ({int requestId, String itemPath})? _pendingDspTakeover;
  Timer? _dspDeferredTakeoverTimer;
  // A3：冷却绑定的起播请求号（同一首、同一次起播内才压制重建）。
  int? _dspFailRequestId;
  // B5：本曲「续播接管」已失败过 → 本请求号内不再重试接管。
  int? _dspSkipTakeoverRequestId;
  // A4：已登记过接管日志的在线流地址（同一流只记一条，避免日志刷屏）。
  String? _dspTakeoverLogUrl;
  // A6：已登记过「音效全关跳过接管」日志的曲目路径。
  String? _dspEffectsOffLogPath;
  // B1：缓冲饥饿轮询定时器（250ms 读引擎 bufferedStarved）。
  Timer? _dspStarvationTimer;
  // B1：连续饥饿计数（250ms/次，达到阈值即约 2s 才软降级）。
  int _starvationStreak = 0;
  // B1：软降级进行中标记（防止轮询重入）。
  bool _starvationIntervening = false;
  // B1：上次软降级时间（30s 内不重复干预）。
  DateTime? _starvationLastInterveneAt;

  /// MV 播放前歌曲自身的进度/时长（见 [enableVideoMediaBridge]）。
  /// 桥接期间静音音频被 seek 到视频时间线，关闭视频时用这里记录的值
  /// 把歌曲进度恢复到开启 MV 之前，MV 的播放进度不污染歌曲进度。
  Duration? _songPositionBeforeVideo;
  String? _songPositionBeforeVideoPath;
  int? _songDurationBeforeVideoMs;
  bool _desktopLyricsSyncInFlight = false;
  bool _desktopLyricsSyncPending = false;
  bool _desktopLyricsHiddenSent = false;
  DateTime _lastDesktopLyricsSync = DateTime.fromMillisecondsSinceEpoch(0);
  bool? _expectedAudioPlayingFromVideo;
  DateTime _lastVideoMediaSeek = DateTime.fromMillisecondsSinceEpoch(0);
  // 脏回跳过滤的解卡状态：连续被过滤事件的上一值与计数。
  int _staleStreakPrevMs = -1;
  int _staleStreakCount = 0;
  /// 【N1】回跳基准重置日志的节流时间戳（毫秒）。生命周期切换会连续重挂
  /// position 流，重置日志必须节流，否则又会把链路日志刷成噪音。
  int _staleBaselineResetLogAtMs = 0;

  /// 引擎推算失效诊断：上一次 position 流事件位置（ms）。播放态下连续
  /// 事件增量异常大（正常 200ms 档前进 ~0.2s；>1.2s 且 <10s 且非 seek）
  /// 说明 just_audio 的 position getter 走了「playing/processingState
  /// 异常」分支、退回原生最后上报值（updatePosition），进度条退化为一跳
  /// 一跳。此检测只打日志辅助定位，不自动修复（seek/循环/脏回跳已有
  /// 各自豁免，避免误伤）。
  int _lastTickPosMs = -1;
  // 听歌统计按会话增量刷写，避免定时刷写把累计 position 重复计算。
  String? _statsSessionPath;
  int _statsRecordedPositionMs = 0;
  bool _statsPlayEventRecorded = false;
  Future<void> _statsWriteChain = Future<void>.value();
  // 统计墙钟（单调时钟，不受系统时间跳变影响）：估算“自上次刷写以来
  // 最多可能真实听了多久”。脏回跳/错误时长元数据（如在线源返回数小时
  // 的 durationMs）会让单次结算产生数小时的 listenedMs，用墙钟上限
  // 把每次结算钳制在物理可能的范围内。
  final Stopwatch _statsWallClock = Stopwatch()..start();
  int _statsLastFlushElapsedMs = 0;

  // ---- 播放中重缓冲（卡顿）事件记录 ----
  /// 上一次 playerStateStream 事件的处理状态：识别「ready→buffering」跌落。
  ProcessingState? _lastStreamProcessingState;
  /// 当前曲的重缓冲次数与本次进入时间（null 表示当前不在缓冲中）。
  int _rebufferCount = 0;
  DateTime? _rebufferEnteredAt;

  // ---- 流断自动恢复 ----
  /// 播放中流被上游掐断（音源 URL 时效过期/CDN 断流）后的自动重解析
  /// 恢复：连续恢复计数（正常起播 ready 后清零）与重缓冲卡死看门狗。
  int _streamRecoverCount = 0;
  /// 上一次流断恢复时的播放进度（ms）：用于判断「是否在同一位置反复断流」
  /// ——若是，说明该区段是坏点（被限速打死/数据损坏），原地续播只会无限
  /// 重试，需要跳过一段。
  int? _lastStreamRecoverPosMs;
  Timer? _bufferingWatchdog;
  StreamSubscription<PlayerException>? _errorSub;

  Future<void> _init() async {
    final allowOtherAudio =
        _ref
            .read(settingsProvider)
            .valueOrNull
            ?.playOtherAudioWithoutInterruption ??
        false;
    await _configureAudioSession(allowOtherAudio);
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      final session = await AudioSession.instance;
      _audioInterruptionSub = session.interruptionEventStream.listen(
        _handleAudioInterruption,
      );
      _becomingNoisySub = session.becomingNoisyEventStream.listen((_) {
        _manualPause = true;
        _flushCurrentPlaybackStats();
        unawaited(_player.pause());
      });
    }
    final fx = _ref.read(effectsProvider).valueOrNull;
    if (fx != null) await _syncEffectsOutput(fx);
    _attachPlayerStreams();
    _startPlayerHeartbeat();
    await _restoreSession();
    // 会话恢复后再检查队列残留：此时 queue 才是用户上次的真实队列，
    // 若其中有歌曲所属插件已被停用/删除，给出一次性清理提示。
    unawaited(_maybeNotifyResidualPluginSongs());
  }

  /// position 采样周期随界面可见性自适应（内存卡顿修复放宽后）：
  /// - 前台逐字歌词需要比默认 200ms 更细的进度采样，但 40ms 会让全局播放
  ///   状态在手机上以 25fps 重建，首页、底栏和歌词页会同时承受不必要的
  ///   开销；200~250ms 已足够逐词/渐进效果使用，能明显降低主 isolate 的
  ///   重建频率与逐字 saveLayer 重绘负担（长期播放时内存与 CPU 双降）。
  /// - 仅「确定不可见」（AppLifecycleState.hidden：切走全屏 App / 锁屏 /
  ///   onStop）才降频：界面不再刷新，高频广播只会持续唤醒渲染引擎（后台
  ///   CPU 高占用的主因）。无桌面歌词时放宽到 2~3s，仅够进度持久化/睡眠
  ///   定时器使用；开启桌面歌词才保留 250~300ms（原生浮窗需平滑驱动，
  ///   且歌词内容本身已做增量推送，低频位置校正不会拖累主 isolate）。
  /// - paused/inactive 不降频：其他应用悬浮窗/分屏/小窗抢焦点时宿主
  ///   Activity 会 paused，但播放页仍可见，若此时退到 2s 后台档进度条
  ///   会 2 秒一跳（一加 Ace5 ColorOS 实测）。Trae CN 旧修复（7a28eb3
  ///   position 流降频）只按 resumed 判前后台，未覆盖此场景。
  ({Duration min, Duration max}) _positionStreamPeriods() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    // 降频只看 hidden：paused/inactive（悬浮窗抢焦点但界面仍可见）必须
    // 保持前台采样档，否则播放页进度条退化为 2 秒一跳。lifecycle 为
    // null（启动早期）视为可见，与旧逻辑一致。
    final definitelyHidden = lifecycle == AppLifecycleState.hidden;
    final desktopLyrics =
        _ref.read(settingsProvider).valueOrNull?.desktopLyricsEnabled == true;
    if (!definitelyHidden) {
      // 播放页可见：进度条 + 逐字歌词都要跟手，保留 200~250ms 细档。
      if (PlayerUiActivity.isVisible) {
        return (
          min: const Duration(milliseconds: 200),
          max: const Duration(milliseconds: 250),
        );
      }
      // 桌面歌词浮窗需要平滑驱动，App 在前台但不在播放页时仍维持细档。
      if (desktopLyrics) {
        return (
          min: const Duration(milliseconds: 250),
          max: const Duration(milliseconds: 300),
        );
      }
      // 其它页面（首页/歌单/设置…）只有迷你播放器的进度提示，没有任何
      // 逐字渲染需求。600ms 足够跟上观感，同时把主 isolate 的播放状态
      // 重建频率从 4~5Hz 降到 1.7Hz。
      return (
        min: const Duration(milliseconds: 600),
        max: const Duration(milliseconds: 650),
      );
    }
    if (desktopLyrics) {
      return (
        min: const Duration(milliseconds: 250),
        max: const Duration(milliseconds: 300),
      );
    }
    return (
      min: const Duration(seconds: 2),
      max: const Duration(milliseconds: 2100),
    );
  }

  /// 上一次 position 流事件到达时间（前台 2s 采样档滞留自愈用）。
  DateTime? _lastPositionEventAt;

  /// 自愈重挂连击数：若重挂后的流仍是 2s 档（异常持续），连击达 3 次
  /// 后停止自愈，避免无限重挂循环；正常节奏（间隔 <1.5s）会重置连击。
  int _posSubHealStreak = 0;

  /// 上一次 position 流事件到达时是否处于播放态（排除暂停间隙的间隔）。
  bool _lastPositionEventWasPlaying = false;

  /// 前台进度兜底泵：每 250ms 直接读引擎推算进度，发现 UI 落后 >=0.35s
  /// 就地校正。position 流（200ms 前台 / 2s 后台采样档）无论因何种路径
  /// 在界面可见时丢更新（后台档滞留、悬浮窗 paused 判定、事件降频、
  /// 重挂间隙），泵都能保证播放页进度条平滑走动；流健康时泵静默空转。
  /// 只推前进方向（引擎推算基准被污染的回跳交给流监听里的回跳过滤
  /// 处理，泵不参与以免放大脏数据）。
  ///
  /// 泵频率与阈值按「应用内长时间无触摸 / 悬浮窗抢焦点」实测收紧：
  /// 200ms 采样档若因引擎推算周期性失效（playing/processingState 抖动
  /// 时 position getter 退回原生最后上报值，进度随原生事件频率一跳一跳）
  /// 而丢失平滑性，500ms/0.9s 的旧泵只能在落后半秒以上才介入，观感上
  /// 仍会出现 2 秒一跳；250ms/0.35s 保证流失效后至多 250ms 即被引擎
  /// 平滑推算值校正，进度条不出现可感知跳档。
  Timer? _positionFallbackTimer;

  /// 启动前台进度兜底泵（起播/回前台时调用，泵自身按播放态空转）。
  void _startPositionFallbackPump() {
    _positionFallbackTimer?.cancel();
    _positionFallbackTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) {
        if (!state.isPlaying || _isPreparingTrackPosition) return;
        // 泵只服务播放页：进度条/歌词不可见时不再校正（无人观看的
        // position 写入只会白白触发状态广播与重建）。
        if (!PlayerUiActivity.isVisible) return;
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        // 兜底泵只服务「UI 仍可能可见」的窗口：确定不可见（hidden）才
        // 空转。paused/inactive 悬浮窗场景仍须校正——若此处按 resumed
        // 判定，position 流滞留 2s 后台档时播放页进度条依旧 2 秒一跳。
        if (lifecycle == AppLifecycleState.hidden) return;
        if (_videoMediaBridgeActive &&
            VideoPlaybackSession.isFor(state.current?.path)) {
          return;
        }
        // DSP 管线出声期：音频位置才是听感基准（歌词/进度条跟声音对齐），
        // 时钟推算值不再参与校正。
        if (_dspOwnsAudible && _dspPipelineActive) {
          _posHook('泵-DSP分支转管线同步');
          unawaited(_syncPositionFromDspPipeline());
          return;
        }
        final enginePos = _player.position.inMilliseconds / 1000.0;
        if (enginePos > state.position + 0.35) {
          _posHook('泵-时钟分支写UI', writePos: enginePos);
          state = state.copyWith(position: enginePos);
        }
      },
    );
  }

  /// DSP 管线出声期：从管线读取真实音频位置驱动 UI 进度。
  ///
  /// 250ms 采样与兜底泵同频；管线缓冲停滞时位置冻结，歌词/进度条随之
  /// 停住——这与听感一致（音频确实卡住了），比时钟空跑领先歌词更正确。
  ///
  /// 时钟回拉（animemusic 单时钟思想在本架构内的落地）：just_audio 是
  /// 静音时钟，若任其自由走，接管残差 + 管线缓冲停滞会让时钟系统性领先
  /// 音频——曲终判定提前掐音频尾、媒体会话进度领先、统计时长虚增。偏差
  /// >0.35s 时把时钟直接 seek 回音频位置（直呼 _player.seek 不经过公开
  /// seek 包装，不会反噬管线触发重拉），限频 2s/次防 seek 风暴。
  ///
  /// 阈值从 0.6s 收紧到 0.35s：与接管对齐容差同量级。0.6s 时
  /// 残差 0.35~0.6s 的曲目永远不会被校正，而这个量级的偏差在中文歌词
  /// 上正好是「整句差半个字」的显著不同步。
  DateTime? _lastClockAlignAt;
  // 管线输出延迟（AAudio 缓冲 + BT 链路）：管线 position 是「已提交到
  // AAudio」的口径，真实出声 = position + 输出延迟。歌词/进度/时钟回拉
  // 都用「出声时间」口径，否则音效听感恒落后歌词几百毫秒。
  double? _dspOutputLatencySecs;
  DateTime? _lastLatencyQueryAt;
  static const MethodChannel _audioLatencyChannel =
      MethodChannel('com.xymusic.mobile/audio_latency');

  /// 饥饿软降级期间出声权在时钟：管线暂停、时钟出声（见
  /// [_pausePipelineForStarvation]），歌词/进度回落时钟分支。
  bool _starvationClockAudible = false;

  /// 时钟回拉闸门：上一拍管线位置。饥饿/停滞期间管线位置冻结，时钟
  /// 领先是预期状态——此时回拉会让静音时钟反复 seek 回旧区间重拉上游，
  /// 加剧共享代理通道的带宽争抢（vivo 无声循环的推手之一）。只在管线
  /// 真正推进时才允许回拉。
  double _pullGatePipelinePos = -1;

  /// 查询当前输出设备的延迟估算（原生桥，含 BT 附加）。失败保持旧值。
  Future<void> _refreshDspOutputLatency() async {
    final now = DateTime.now();
    final last = _lastLatencyQueryAt;
    if (last != null && now.difference(last).inMilliseconds < 1000) return;
    _lastLatencyQueryAt = now;
    try {
      final ms = await _audioLatencyChannel.invokeMethod<int>(
        'getOutputLatencyMs',
      );
      if (ms != null && ms >= 0) {
        _dspOutputLatencySecs = ms / 1000.0;
      }
    } catch (_) {
      // 桥未就绪/非 Android：保持旧值或无补偿。
    }
  }

  /// DSP 出声期把静音时钟的 Android 音频用法切到 assistanceSonification：
  /// 屏幕录制（MediaProjection AudioPlaybackCapture）默认只捕获 MEDIA/
  /// GAME/UNKNOWN 用法的轨，轨增益（音量 0）在捕获链路里不生效，原声轨
  /// 会以满音量进录屏并与音效轨错位。切到不可捕获用法后录屏只留音效一路。
  /// 释放接管时恢复 media（本函数吞异常，属性切换重建的是 0 音量轨，无感）。
  Future<void> _setClockCaptureExcluded(bool excluded) async {
    try {
      await _player.setAndroidAudioAttributes(AndroidAudioAttributes(
        contentType: AndroidAudioContentType.music,
        flags: AndroidAudioFlags.none,
        usage: excluded
            ? AndroidAudioUsage.assistanceSonification
            : AndroidAudioUsage.media,
      ));
    } catch (_) {
      // 属性切换失败不影响播放：时钟轨仍为 0 音量，只是录屏仍会带上原声。
    }
  }

  // ==== [临时位置验证钩子] 定位「DSP 接管后主播放器位置漂移」根因，验证完
  // 成后可整段删除：仅输出日志，不参与任何播放/同步/校正判定。 ====
  double _lastPipelinePosSecs = -1;

  void _posHook(String tag, {double? pipelinePos, double? writePos}) {
    final p = pipelinePos ?? _lastPipelinePosSecs;
    debugPrint(
      '[位置钩子] $tag owns=$_dspOwnsAudible active=$_dspPipelineActive '
      'isPlaying=${state.isPlaying} '
      'clockPos=${(_player.position.inMilliseconds / 1000.0).toStringAsFixed(3)} '
      'pipelinePos=${p < 0 ? 'NA' : p.toStringAsFixed(3)} '
      'statePos=${state.position.toStringAsFixed(3)} '
      'writePos=${writePos == null ? 'NA' : writePos.toStringAsFixed(3)}',
    );
  }
  // ==== [临时位置验证钩子] 结束 ====

  Future<void> _syncPositionFromDspPipeline() async {
    final requestId = _playRequestId;
    try {
      final pipelinePos = await getUsbExclusivePositionSecs();
      if (requestId != _playRequestId || _isPreparingTrackPosition) return;
      _lastPipelinePosSecs = pipelinePos;
      if (!_dspOwnsAudible || !_dspPipelineActive || !state.isPlaying) {
        _posHook('管线同步-被门禁拦截', pipelinePos: pipelinePos);
        return;
      }
      await _refreshDspOutputLatency();
      if (requestId != _playRequestId || _isPreparingTrackPosition ||
          !_dspOwnsAudible || !_dspPipelineActive || !state.isPlaying) {
        return;
      }
      final latency = _dspOutputLatencySecs ?? 0.0;
      // 出声时间（耳中/歌词应卡的时间点）= 管线提交位置 − 输出延迟。
      // 不补偿的话音效听感恒落后歌词几百毫秒（录屏里原声轨与音效轨的
      // 错位量就是它）。
      final audiblePos = (pipelinePos - latency).clamp(0.0, double.infinity);
      if ((audiblePos - state.position).abs() > 0.1) {
        _posHook('管线同步-写UI', pipelinePos: audiblePos);
        state = state.copyWith(position: audiblePos);
      }
      final now = DateTime.now();
      final last = _lastClockAlignAt;
      final throttled = last != null &&
          now.difference(last).inMilliseconds < 2000;
      // 回拉闸门：饥饿/停滞（管线位置未推进）时不回拉，避免静音时钟
      // 反复 seek 回旧区间重拉上游加剧带宽争抢；时钟接管出声期间同理。
      final advanced = _pullGatePipelinePos < 0 ||
          pipelinePos > _pullGatePipelinePos + 0.01;
      _pullGatePipelinePos = pipelinePos;
      final clockPos = _player.position.inMilliseconds / 1000.0;
      if (!throttled &&
          advanced &&
          !_starvationClockAudible &&
          (clockPos - audiblePos).abs() > 0.35) {
        _lastClockAlignAt = now;
        await _player.seek(Duration(
          milliseconds: (audiblePos * 1000).round(),
        ));
      }
    } catch (_) {
      // 管线线程已退出：交由看门狗重建/回收，泵下一拍自然回落时钟分支。
    }
  }

  /// 播放页可见性变化：采样档在粗档（600ms）与细档（200ms）之间切换，
  /// 必须重挂 position 流才会按新周期取数；兜底泵同步重启，保证从列表页
  /// 回到播放页后第一个 tick 就恢复校正能力。
  void _handlePlayerUiActivityChanged() {
    if (_posSub == null) return;
    _posSub?.cancel();
    _posSub = null;
    _attachPositionStream();
    _startPositionFallbackPump();
  }

  /// 单独挂接 position 流：前后台切换时仅重挂这一条订阅（见
  /// [_handleAppLifecycleChanged]），duration/playerState 订阅不受影响。
  void _attachPositionStream() {
    // 新流建立，重置事件间隔基准，避免把旧流的间隔带入自愈判定。
    _lastPositionEventAt = null;
    _lastPositionEventWasPlaying = false;
    final periods = _positionStreamPeriods();
    _posSub = _player
        .createPositionStream(
          steps: 3600,
          minPeriod: periods.min,
          maxPeriod: periods.max,
        )
        .listen((p) {
          // 2s 采样档滞留自愈：后台降频档（min 2s）的流若在界面仍可见
          // 时滞留（悬浮窗抢焦点触发 paused、个别机型 lifecycle 事件
          // 丢失或迟到、App 与其他应用同时开始悬浮窗的竞态等），表现为
          // 播放中事件间隔稳定 ≈2s（进度条 2 秒 2 秒地跳，音频不受影响）。
          // 检测到该特征立即重挂为当前可见性对应档位，进度条恢复平滑。
          final now = DateTime.now();
          final lastEventAt = _lastPositionEventAt;
          final wasPlaying = _lastPositionEventWasPlaying;
          _lastPositionEventAt = now;
          _lastPositionEventWasPlaying = state.isPlaying;
          // 仅当前后两个事件都处于播放态才参与自愈判定：暂停几秒再
          // 恢复的间隔（1.5~5s）是正常现象，不能当成 2s 档滞留。
          if (wasPlaying && state.isPlaying && lastEventAt != null) {
            final gap = now.difference(lastEventAt);
            final lifecycle = WidgetsBinding.instance.lifecycleState;
            // 自愈不看 resumed：ColorOS 悬浮窗场景宿主 App 会长时间停在
            // paused（界面仍可见），按 resumed 判定永远不会触发重挂，
            // 2s 后台档会一直滞留。仅确定不可见（hidden）才允许滞留。
            final uiMayBeVisible = lifecycle != AppLifecycleState.hidden;
            if (gap < const Duration(milliseconds: 1500)) {
              // 正常节奏，重置自愈连击。
              _posSubHealStreak = 0;
            } else if (uiMayBeVisible &&
                gap <= const Duration(seconds: 5) &&
                _posSubHealStreak < 3) {
              _posSubHealStreak++;
              debugPrint(
                '[播放链路] 前台检测到 2s 采样档滞留'
                '（事件间隔 ${gap.inMilliseconds}ms，'
                '连击 $_posSubHealStreak/3），重挂 position 流',
              );
              _posSub?.cancel();
              _posSub = null;
              _attachPositionStream();
              return;
            }
          }
          // B 站视频播放时，just_audio 只是供系统媒体会话使用的静音时钟。
          // 它与视频解码时钟存在微小偏差，不能再反向更新歌词位置，否则在
          // 句子边界会在上一句和下一句之间反复横跳。
          if (_videoMediaBridgeActive &&
              VideoPlaybackSession.isFor(state.current?.path)) {
            return;
          }
          // DSP 管线出声期同理：just_audio 是静音时钟，其位置含接管对齐
          // 残差（≤1.5s），反向更新会让逐字歌词领先声音；进度改由兜底泵
          // 从管线音频位置驱动（见 [_syncPositionFromDspPipeline]）。
          if (_dspOwnsAudible && _dspPipelineActive) {
            _posHook('position流-DSP分支丢弃');
            return;
          }
          if (_isPreparingTrackPosition) return;
          final positionMs = p.inMilliseconds;
          // 引擎推算失效诊断（见 _lastTickPosMs 注释）：播放态下事件
          // 增量异常大（非 seek/循环/回跳）时提示原生只按事件频率上报。
          if (state.isPlaying) {
            final prevTick = _lastTickPosMs;
            _lastTickPosMs = positionMs;
            final deltaMs = positionMs - prevTick;
            if (prevTick >= 0 && deltaMs > 1200 && deltaMs < 10000) {
              debugPrint(
                '[播放链路] position 事件增量异常 ${deltaMs}ms'
                '（${prevTick}ms → $positionMs，引擎推算疑似失效，'
                '进度随原生事件频率一跳），若伴随 2 秒一跳请抓取'
                ' processingState/playing 变化日志',
              );
            }
          } else {
            _lastTickPosMs = -1;
          }
          // 大幅回跳过滤（纯过滤，不做 seek 修复——旧方案的修复 seek 会
          // 重写原生基准引发新问题，已移除）：
          // - 单曲循环的自然回绕（上次可信进度已逼近末尾、新进度回到
          //   开头）必须放行，否则歌曲会在开头几秒无限循环；
          // - 其余远离当前进度的回跳（熄屏/系统控件暂停恢复时原生可能
          //   上报滞后或被重置为 0 的基准事件）视为脏数据：忽略并记
          //   日志，等待原生以正确基准重新上报。参考的 XianYu 架构下
          //   原生基准不会被播放器重建/媒体会话交接污染，故无需此层；
          //   本应用存在重建与桥接路径，需要这层最小防护。
          // 以 state.position（本回调是播放期唯一写者）为参照基准。
          final lastMs = (state.position * 1000).round();
          final durationMs = state.duration * 1000;
          final isNaturalWrap = state.isPlaying &&
              positionMs < 5000 &&
              durationMs > 10000 &&
              lastMs >= durationMs - 5000;
          // 【N1】引擎未就绪 / 暂停态零位上报：重置基准，而不是当作回跳
          // 反复拦截。2026-11-04 荣耀日志（xy_music_all_logs_1793794716753）
          // 出现 123 次同构丢弃日志
          // `position 回跳被丢弃 170211ms（0ms < 基准 170211ms，连续 1 次，
          //  播放态 false）`，集中在 32 个生命周期切换簇：每次重挂
          // position 流（_attachPositionStream），引擎先上报 0ms 被本过滤器
          // 拦截，而暂停态 state.position 停在 170211ms 不再更新 → 基准被
          // 永久固定；原「连续 8 次严格递增才判定基准过期」的兜底在 0→0
          // 上永不成立，污染一直持续到下次起播。
          // 触发条件严格限定「非播放态 + 引擎零位/未就绪」：播放中的真实
          // 进度回退（熄屏/系统控件恢复时的滞后事件、异常 seek）不满足该
          // 条件，仍走下方回跳过滤被拦截，真回跳保护不受影响。
          final engineIdleLike =
              _player.processingState == ProcessingState.idle ||
                  _player.processingState == ProcessingState.completed;
          if (lastMs > 0 &&
              !state.isPlaying &&
              (engineIdleLike || positionMs == 0)) {
            _staleStreakPrevMs = -1;
            _staleStreakCount = 0;
            final resetLogNowMs = DateTime.now().millisecondsSinceEpoch;
            if (resetLogNowMs - _staleBaselineResetLogAtMs >= 5000) {
              _staleBaselineResetLogAtMs = resetLogNowMs;
              playbackChainLog(
                '【N1】position 回跳基准已重置：旧基准 ${lastMs}ms → '
                '引擎上报 ${positionMs}ms（原因：'
                '${engineIdleLike ? "引擎 idle/completed" : "暂停态零位上报"}，'
                'processingState=${_player.processingState.name}，'
                '播放态 ${state.isPlaying}）',
              );
            }
            // 只有引擎确实已 idle/completed（会话已结束）才同步位置——此时
            // 0ms 是有效的新基准；仅「暂停态零位上报」（引擎仍 ready）不
            // 采纳该 0ms，保持界面进度，等下一次可信上报再校正。
            if (engineIdleLike) {
              _posHook('position流-写UI(1)', writePos: positionMs / 1000.0);
              state = state.copyWith(position: positionMs / 1000.0);
            }
            return;
          }
          if (positionMs + 3000 < lastMs && !isNaturalWrap) {
            // 解卡判定（beta15 实测：恢复播放后先有一条滞后的前进事件
            // 污染基准，随后真实进度流全部被当作回跳过滤，界面卡死）：
            // 被滤事件若持续严格递增，说明原生确实在从更低基准实时前进，
            // 连续 8 次（约 0.7s）后重新接受并重同步基准；杂乱脏数据
            // （如 0 风暴）不满足递增，继续过滤。
            // 【N1】原判定用严格递增 `positionMs > prev`：0→0 这类持平上
            // 报永远不推进计数，兜底形同虚设。改为 `>=`（持平也推进），
            // 让「连续 8 次被滤」在零位风暴下也能到点；但到点时只在
            // positionMs > 0 时重同步基准，0ms 绝不写进 state.position，
            // 避免退回 beta15「界面从 0 开始」的卡死。
            if (_staleStreakPrevMs >= 0 && positionMs >= _staleStreakPrevMs) {
              _staleStreakCount++;
            } else {
              _staleStreakPrevMs = positionMs;
              _staleStreakCount = 1;
            }
            if (_staleStreakCount >= 8) {
              _staleStreakPrevMs = -1;
              _staleStreakCount = 0;
              if (positionMs > 0) {
                debugPrint(
                  '[播放链路] 连续递增的被滤事件判定为真实进度流，'
                  '重同步基准 ${lastMs}ms → ${positionMs}ms',
                );
              } else {
                playbackChainLog(
                  '【N1】连续 8 次零位被滤事件判定为引擎侧基准重置，'
                  '不采纳 0ms（保持界面进度 ${lastMs}ms），等待可信上报',
                );
                return;
              }
            } else {
              // 日志打点⑦：回跳被丢弃时此前几乎静默（只有一条不带基准与
              // 次数的 debugPrint，且不进 AppLogStore）——state.position
              // 僵死 8 分钟却无人知晓。这里补齐丢弃量、基准与连续次数。
              playbackChainLog(
                '[播放链路] position 回跳被丢弃 ${lastMs - positionMs}ms'
                '（${positionMs}ms < 基准 ${lastMs}ms，连续 $_staleStreakCount 次，'
                '播放态 ${state.isPlaying}）',
              );
              return;
            }
          } else {
            _staleStreakPrevMs = -1;
            _staleStreakCount = 0;
          }
          _posHook('position流-写UI(2)', writePos: positionMs / 1000.0);
          state = state.copyWith(position: positionMs / 1000.0);
          _persistPositionDebounced();
          _requestDesktopLyricsSync();
          // 歌曲过渡：进入曲终窗口就按播放位置推进曲尾淡出，必须在跳过
          // 尾部之前判定（跳尾同样走曲终切歌链路）。这里只压主播放器增益，
          // 不解析下一曲、不起第二个播放器，起播时序完全不受影响。
          _checkSongTransition();
          _checkSkipTail();
        });
  }

  /// 挂接 just_audio 的 position / duration / playerState 订阅。
  /// 重建 AudioPlayer 实例（起播卡死自愈）后必须重新挂接。
  void _attachPlayerStreams() {
    _attachPositionStream();
    _durSub = _player.durationStream.listen((d) {
      if (_videoMediaBridgeActive &&
          VideoPlaybackSession.isFor(state.current?.path)) {
        return;
      }
      final dur = (d ?? Duration.zero).inMilliseconds / 1000.0;
      // 参考 XianYu-Music-Mobile：恢复/重挂期间原生可能上报 null 或 0
      // 时长。已经拿到正时长时忽略 0，防止进度条 max 被冲掉、
      // position 被按 max=1.0 错误钳制。
      if (dur <= 0 && state.duration > 0) return;
      state = state.copyWith(duration: dur);
    });
    // 播放器错误（ExoPlayer Source error/网络流中断）自动重解析恢复。
    // 不恢复的表现：卡在暂停态，用户点播放只是 play() 复用旧源——
    // 音源 URL 已失效时进度与声音都不会恢复（单曲循环第二遍音源
    // URL 过期后流断的典型场景）。
    _errorSub = _player.errorStream.listen((error) {
      if (_manualPause) return;
      _recoverFromStalledStream(
        '播放器错误 code=${error.code} ${error.message}',
      );
    });
    _stateSub = _player.playerStateStream.listen((ps) {
      final playing = ps.playing;
      // 耗电优化：Wi-Fi 高性能锁跟随播放态（内部已去重，高频回调无额外开销）。
      unawaited(PlaybackWifiLock.sync(playing));
      final completed = ps.processingState == ProcessingState.completed;
      // 音质探测闸门上报（卡顿修复方案①）：插件运行时据此判断能否启动
      // 或继续逐档 musicUrl 探测——只有 playing-ready 且缓冲提前量 ≥3s
      // 才允许，重缓冲立即挂起。探测与起播/续缓冲抢同一条出口带宽，
      // 起播阶段探测是「起播慢 + 播放中反复重缓冲」的直接成因。
      final probeGate = QualityProbeGate.instance;
      probeGate.report(
        ready: ps.processingState == ProcessingState.ready,
        bufferedAheadMs:
            _player.bufferedPosition.inMilliseconds -
            _player.position.inMilliseconds,
      );
      if (ps.processingState == ProcessingState.ready) {
        // 缓冲已达标：补跑起播阶段被挂起的音质预取探测（内部自行判断
        // 是否真的达标，空队列时立即返回）。
        _ref.read(pluginRuntimeProvider).flushDeferredQualityProbes();
      }
      // 播放中重缓冲（卡顿）事件：从 ready 跌回 buffering 是媒体层
      // 供流不足的直接证据。起播/换歌加载阶段的 buffering 不算
      // （前一状态不是 ready，天然被挡掉）。
      final prevStreamState = _lastStreamProcessingState;
      _lastStreamProcessingState = ps.processingState;
      if (playing &&
          prevStreamState == ProcessingState.ready &&
          ps.processingState == ProcessingState.buffering &&
          !state.isLoading) {
        _rebufferCount++;
        _rebufferEnteredAt = DateTime.now();
        // 重缓冲立即挂起音质探测：逐档 musicUrl 会进一步抢带宽 +
        // 抢占 QuickJS 引擎，让本来就供流不足的播放雪上加霜。
        probeGate.reportRebuffer();
        // 卡死看门狗：重缓冲持续 30s 无任何状态跃迁即视为流已断
        // （上游掐流后 ExoPlayer 可能不上报 error，只无限 buffering），
        // 强制重新解析当前曲。
        _armBufferingWatchdog();
        // 防刷屏：每首歌前 6 次逐条记录，之后每 6 次留一条汇总线索。
        if (_rebufferCount <= 6 || _rebufferCount % 6 == 0) {
          final posMs = _player.position.inMilliseconds;
          final aheadMs = _player.bufferedPosition.inMilliseconds - posMs;
          AppLogStore.instance.add(
            '[卡顿] 进入重缓冲 #$_rebufferCount '
            'pos=${posMs}ms 提前量=${aheadMs}ms',
            level: AppLogLevel.warning,
          );
        }
      } else if (_rebufferEnteredAt != null &&
          ps.processingState != ProcessingState.buffering) {
        _cancelBufferingWatchdog();
        final tookMs =
            DateTime.now().difference(_rebufferEnteredAt!).inMilliseconds;
        _rebufferEnteredAt = null;
        if (_rebufferCount <= 6 || _rebufferCount % 6 == 0) {
          final posMs = _player.position.inMilliseconds;
          final aheadMs = _player.bufferedPosition.inMilliseconds - posMs;
          AppLogStore.instance.add(
            '[卡顿] 缓冲恢复 耗时${tookMs}ms pos=${posMs}ms 提前量=${aheadMs}ms',
            level: AppLogLevel.warning,
          );
        }
      }
      // DSP 管线同步：idle（_playAt 切歌先 stop()、重建播放器、手动停止）
      // 时释放管线，杜绝旧曲管线在新曲准备期间继续出声；其余状态把
      // 播放态转发给真正出声的 Rust 管线（通知栏/蓝牙/车机控制的
      // 是 just_audio 静音时钟）。
      if (ps.processingState == ProcessingState.idle) {
        // 切歌/停止/换源：释放管线，并丢弃尚未执行的延迟接管待办。
        _pendingDspTakeover = null;
        // 【P0-0】切歌/停止时同样作废尚未执行的惰性检测：旧曲的
        // position 基准对新曲毫无意义，留着只会误判「未推进」。
        _audioSinkLazyProbeTimer?.cancel();
        _audioSinkLazyProbeTimer = null;
        _audioSinkProbeToken++;
        _dspDeferredTakeoverTimer?.cancel();
        _dspDeferredTakeoverTimer = null;
        _cancelBufferingWatchdog();
        // 重缓冲计数随新歌清零：防刷屏的「前 6 次逐条」窗口对新歌重新生效。
        _rebufferCount = 0;
        _rebufferEnteredAt = null;
        unawaited(_stopDspPipeline());
      } else {
        // 首次 ready 且已起播：此时 ExoPlayer 已拿到最小缓冲，可以安全
        // 启动 Rust 管线（见 [_scheduleDeferredDspTakeover]）。
        if (playing && ps.processingState == ProcessingState.ready) {
          final trace = _startupReadyTrace;
          if (trace != null &&
              trace.requestId == _playRequestId &&
              _preparedSourceRequestId == trace.requestId) {
            _startupReadyTrace = null;
            playbackChainLog(
              '[播放链路] 请求 ${trace.requestId} 已进入 playing/ready '
              '${trace.watch.elapsedMilliseconds}ms',
            );
            unawaited(_prefetchNextSource(trace.requestId));
          }
          _streamRecoverCount = 0;
          // 真正恢复播放后清掉「坏点」记忆，下一次断流重新按原位续播。
          _lastStreamRecoverPosMs = null;
          _scheduleDeferredDspTakeover();
        }
        unawaited(_syncDspPipelinePlaying(playing));
      }
      // 【P0-4】AudioSink 重建期间屏蔽 playing 的瞬时翻转：重建里的
      // pause() 会让 playing 立刻变 false，若直接透出，播放按钮会翻成
      // 三角、桌面歌词/通知栏同步停摆，用户感知为「播放被暂停了」。
      // 重建只是内部链路修复，对外必须保持重挂前的播放态。
      final bool maskedPlaying =
          _reattachInProgress && !playing && state.isPlaying;
      final bool effectivePlaying = maskedPlaying ? true : playing;
      if (completed ||
          effectivePlaying != state.isPlaying ||
          (playing && state.isLoading)) {
        if (playing) {
          // 恢复播放时重新起算统计墙钟窗口：暂停期间不产生新的收听
          // 时长，若不重置，长时间暂停后的首次结算上限会包含暂停
          // 时长，脏回跳产生的错误尾部就能穿透钳制。
          _statsLastFlushElapsedMs = _statsWallClock.elapsedMilliseconds;
        }
        state = state.copyWith(
          isPlaying: completed ? false : effectivePlaying,
          // just_audio 的 play() 要等暂停或播放结束才完成。播放器已经进入
          // playing 时必须立刻结束加载态，否则详情页按钮会一直转圈。
          isLoading: playing ? false : state.isLoading,
        );
      }
      // just_audio 播放到末尾时可能仍保持 playing=true，必须明确监听
      // ProcessingState.completed，不能只等待 playing 变为 false。
      if (_videoMediaBridgeActive) {
        if (completed) {
          unawaited(_recoverVideoMediaBridge());
        } else if (_expectedAudioPlayingFromVideo == playing) {
          // 这是视频状态同步产生的音频事件，不要再反向操作视频。
          _expectedAudioPlayingFromVideo = null;
        } else if (!playing && _expectedAudioPlayingFromVideo == true) {
          // 桥接起播序列：音频尚未真正播放前，seek/buffering 会发出
          // playing=false 事件。它不是系统媒体的暂停命令，若在此反向
          // 暂停视频，MV 会在起播瞬间被误暂停。忽略并等待起播事件。
        } else {
          // 通知栏、锁屏或灵动岛直接控制的是 just_audio。视频播放期间
          // 将该操作反向转发给视频控制器，系统按钮才能真正生效。
          unawaited(_applySystemMediaControlToVideo(playing));
        }
      }
      // 歌曲过渡：状态机按「播放位置 + 播放态」推进，这里用播放态事件再做
      // 一次即时判定——真正出声或暂停的瞬间就能响应，不必等下一个 position
      // tick。推进、放弃还是复位全由状态机决定（含「暂停或停止」路径），
      // 本文件不再各自记账，避免出现「事件链断掉 → 增益永久停在 0」。
      _checkSongTransition();
      if (completed && !_manualPause && !_videoMediaBridgeActive) {
        unawaited(_handleTrackEndOnce());
      }
      _requestDesktopLyricsSync(immediate: true);
    });
  }

  /// 【核心修复③】「长后台窗口」阈值（毫秒）：回前台统一走惰性探测，
  /// 该阈值只用于放宽长后台的探测窗口（解冻后引擎恢复推进更慢，短窗口
  /// 的 1.8s 探测容易把「解冻慢」误判成「失活」）。
  ///
  /// 【P0-1】历史教训（荣誉机实测 89 分钟日志）：5s 阈值下单机触发 19 次
  /// 重建，绝大多数后台窗口只有 8~27s，AudioSink 实际并未被回收，
  /// pause→seek→play 纯属误伤；每次误伤都制造一次可听断音，seek 落入
  /// 未缓存区间时还会阻塞 6~28s。曾按 60s 分级「超阈值立即重建」，但
  /// 实际上 AudioSink 未失活的 ≥60s 窗口同样被误伤——回前台必断一下。
  /// 最终改为任何时长都先惰性探测（引擎推进 → 零动作），见 P0-0。
  static const int _audioSinkLongBackgroundMs = 60000;

  /// 【P0-0】回前台惰性检测的延迟（毫秒）：回前台后不立即判定，先记
  /// 一次引擎 position 快照，等这么久再看是否推进。取 1800ms 的原因：
  /// 太小会撞上 ExoPlayer 解冻后重新填充缓冲的启动期（position 尚未恢复
  /// 推进，容易误判为「未推进」）；太大则真失活场景的静默时间过长。
  static const int _audioSinkLazyProbeDelayMs = 1800;

  /// 长后台（≥[_audioSinkLongBackgroundMs]）回前台的探测延迟（毫秒）：
  /// 省电冻结解冻后 ExoPlayer 重新填充缓冲更慢，放宽到 3s 再判定。
  static const int _audioSinkLazyProbeDelayLongMs = 3000;

  /// 【P0-0】判定「引擎未推进」的容忍量（毫秒）：延迟窗口内引擎 position
  /// 推进量小于该值即视为停摆，才执行 AudioSink 重建。1800ms 窗口内正常
  /// 播放应推进约 1800ms，取 200ms 留足调度抖动与低频采样误差。
  static const int _audioSinkLazyProbeStallMs = 200;

  /// 【P0-2】位置偏差容忍量（毫秒）：UI 快照位置与引擎实时位置的偏差
  /// 超过该值即判定快照不可信（冻结期间 UI 快照不更新，实测偏差
  /// 297168ms），此时跳过 seek，只 play()，由 Dart 侧校正逐步收敛。
  static const int _audioSinkReattachSeekDriftToleranceMs = 3000;

  /// 【P0-3】pause+seek 所需的缓冲余量（毫秒）：bufferedPosition 与
  /// position 的差值不足该值时，seek 会落入未缓存区间并阻塞等数据，
  /// 此时只 play()，不做 pause+seek。
  static const int _audioSinkReattachMinBufferedAheadMs = 2000;

  /// 进入非前台状态的最早时刻（一次后台窗口只记一次），用于计算后台
  /// 停留时长；回前台惰性探测完成后复位。
  DateTime? _backgroundedAt;

  /// 【P0-0】惰性检测计时器：回前台后延迟 [_audioSinkLazyProbeDelayMs]
  /// 复检引擎是否真的在推进。同一时刻只允许一个探测在飞。
  Timer? _audioSinkLazyProbeTimer;

  /// 【P0-0】惰性检测令牌：切后台 / 切歌停止 / 撤销生命周期窗口时自增，
  /// 让已排队的探测回调识别自己已过期并直接放弃，避免对错误的曲目或
  /// 错误的生命周期阶段执行重建。
  int _audioSinkProbeToken = 0;

  /// 【P0-4】AudioSink 重建进行中标记：重建里的 pause() 会让 just_audio
  /// 的 playing 立刻变 false，若直接透出会令按钮翻成三角，用户误以为
  /// 播放被暂停（实测"反复暂停"听感的观感来源之一）。该标记置位期间
  /// 对外 isPlaying 保持重挂前的值，屏蔽这次纯内部的瞬时翻转。
  bool _reattachInProgress = false;

  /// 【核心修复③】回前台强制重建 ExoPlayer 的 AudioSink（输出单元）。
  ///
  /// 背景：AudioTrack 写返回 DEAD_OBJECT / ERROR_INVALID_OPERATION 属
  /// non-fatal，ExoPlayer 不把它转成 PlaybackException，just_audio 的
  /// errorStream 收不到，[_recoverFromStalledStream] 也永不启动；而
  /// ExoPlayer 的推算时钟仍照常前进（进度条在走），实际完全没有声音，
  /// 同一实例上重复 play() 只会复用已坏的 AudioTrack。唯一可靠的恢复
  /// 手段是 pause → seek → play：pause 让 AudioSink 释放音频输出，seek
  /// 触发 renderer 重建并重新填充缓冲，play 用全新的 AudioTrack 出声。
  Future<void> _reattachAudioSink(
    int backgroundMs, {
    String cause = '回前台',
  }) async {
    if (_rebuildingPlayer) {
      playbackChainLog('[音频] $cause跳过 AudioSink 重建：播放器正在重建');
      return;
    }
    if (_manualPause || _videoMediaBridgeActive) {
      playbackChainLog(
        '[音频] $cause跳过 AudioSink 重建'
        '（manualPause=$_manualPause，videoBridge=$_videoMediaBridgeActive）',
      );
      return;
    }
    // DSP 接管时真声由 Rust 管线输出（just_audio 只是静音时钟），管线另有
    // 2s 存活看门狗与饥饿干预；此处 pause/play 时钟会被
    // [_syncDspPipelinePlaying] 转发给管线，反而制造一次真实断音。
    if (_dspPipelineActive && _dspPipelinePlaying) {
      playbackChainLog('[音频] $cause跳过 AudioSink 重建：DSP 管线正在出声');
      return;
    }
    final current = state.current;
    if (current == null || !state.isPlaying) {
      playbackChainLog(
        '[音频] $cause跳过 AudioSink 重建'
        '（current=${current?.path ?? "null"}，state.isPlaying=${state.isPlaying}）',
      );
      return;
    }
    // 【P0-2】seek 基准必须取引擎实时位置。state.position 是 UI 快照，
    // 后台冻结期间根本不更新：实测日志里同一时刻 UI 快照 18932ms、
    // 引擎实际 316100ms，偏差 297168ms。用快照 seek 会把播放瞬间拉回
    // 几分钟前，紧接着连续「position 回跳被丢弃」——这是进度错乱的铁证。
    final actualPosMs = _player.position.inMilliseconds;
    final snapshotMs = (state.position * 1000).round();
    final driftMs = (snapshotMs - actualPosMs).abs();
    // 偏差过大说明两者已不可信地分歧（冻结/推算时钟漂移），此时不做
    // seek，保持引擎当前位置不动，交给 Dart 侧校正（回跳丢弃 + 兜底泵）
    // 逐步收敛，绝不主动制造一次大跨度跳转。
    final bool skipSeek =
        driftMs > _audioSinkReattachSeekDriftToleranceMs;
    // 【P0-3】pause+seek 的前置条件：只有「引擎已 ready 且前方已有足够
    // 缓冲（>2s）」时才值得 pause→seek。否则 seek 落在未缓存区间，
    // ExoPlayer 会阻塞等网络数据 6~28 秒（实测），用户听到的就是一段
    // 真实的静音「暂停」——这正是「反复暂停又继续」听感的直接来源。
    // 条件不满足时只 play()：不动现有缓冲与输出链路，代价仅是可能
    // 修不好已死的 AudioSink（由下一次真失活窗口兜底）。
    final processingReady =
        _player.processingState == ProcessingState.ready;
    final bufferedAheadMs =
        _player.bufferedPosition.inMilliseconds - actualPosMs;
    final bool canPauseSeek = processingReady &&
        bufferedAheadMs > _audioSinkReattachMinBufferedAheadMs &&
        !skipSeek;
    playbackChainLog(
      '[音频] $cause重建 AudioSink'
      '（后台停留 ${backgroundMs}ms，引擎 position=${actualPosMs}ms，'
      'UI 快照=${snapshotMs}ms，偏差=${driftMs}ms，'
      'processingState=${_player.processingState.name}，'
      '缓冲余量=${bufferedAheadMs}ms）',
    );
    // 【P0-4】重建期间屏蔽 playing 的瞬时翻转（见 [_reattachInProgress]）。
    _reattachInProgress = true;
    try {
      if (canPauseSeek) {
        await _player.pause();
        if (actualPosMs > 0) {
          await _player.seek(Duration(milliseconds: actualPosMs));
        }
        await _player.play();
      } else {
        playbackChainLog(
          '[音频] 跳过 pause+seek（processingState='
          '${_player.processingState.name}，缓冲余量=${bufferedAheadMs}ms，'
          '位置偏差=${driftMs}ms），仅 play() 维持链路',
        );
        await _player.play();
      }
      playbackChainLog(
        '[音频] AudioSink 重建完成，实际 position='
        '${_player.position.inMilliseconds}ms',
      );
    } catch (error) {
      playbackChainLog('[音频] AudioSink 重建失败（保持原链路）：$error');
    } finally {
      _reattachInProgress = false;
      // 异常路径下 pause() 已生效而 play() 未执行，屏蔽期结束时必须把
      // 对外状态拉回引擎真实值，避免出现「按钮显示播放中、实际已暂停」
      // 的假态；正常路径 play() 后 playing 为 true，此分支不会触发。
      if (!_player.playing && state.isPlaying && !state.isLoading) {
        state = state.copyWith(isPlaying: false);
      }
    }
  }

  /// 【P0-0】回前台惰性检测：AudioSink 失活的安全网。
  ///
  /// 阈值抬到 60s（P0-1）后，8~27s 这类「AudioSink 其实并未被回收」的
  /// 窗口不再无脑重建，误伤大幅下降。但阈值抬高必须配套安全网，否则真
  /// 被系统回收的窗口会出现「回前台无声、进度条却照走」（ExoPlayer 的
  /// 推算时钟继续前进，AudioTrack 已 DEAD_OBJECT 也不报错）。
  ///
  /// 判据不依赖任何机型假设，只看引擎是否真的在推进：
  /// 1. 回前台瞬间记一次引擎实时 position 快照；
  /// 2. 延迟 [_audioSinkLazyProbeDelayMs] 后再取一次；
  /// 3. 推进量 < [_audioSinkLazyProbeStallMs] 视为「未推进」→ 执行重建；
  /// 4. 推进量达标 → 完全不动，零副作用（不进 pause、不进 seek）。
  ///
  /// 快照必须取 [_player.position] 而非 state.position：后者是 UI 快照，
  /// 冻结期间不更新，用它做基准会把「引擎正常在走」误判成「未推进」。
  void _scheduleLazySinkProbe(int backgroundMs) {
    _audioSinkLazyProbeTimer?.cancel();
    _audioSinkLazyProbeTimer = null;
    final baselineMs = _player.position.inMilliseconds;
    final probeToken = ++_audioSinkProbeToken;
    // 长后台解冻更慢，探测窗口放宽，避免「解冻慢」被误判成「失活」。
    final delayMs = backgroundMs >= _audioSinkLongBackgroundMs
        ? _audioSinkLazyProbeDelayLongMs
        : _audioSinkLazyProbeDelayMs;
    _audioSinkLazyProbeTimer = Timer(Duration(milliseconds: delayMs), () {
      _audioSinkLazyProbeTimer = null;
      // 探测排到队后，期间若切了后台、切了歌或停止了播放，一律作废：
      // 对新的曲目/新的生命周期阶段做重建判断没有意义且有害。
      if (probeToken != _audioSinkProbeToken) return;
      if (_manualPause || _videoMediaBridgeActive) return;
      if (_rebuildingPlayer || !state.isPlaying) return;
      final advancedMs = _player.position.inMilliseconds - baselineMs;
      if (advancedMs >= _audioSinkLazyProbeStallMs) {
        playbackChainLog(
          '[音频] 惰性检测：引擎仍在推进（${advancedMs}ms ≥ '
          '$_audioSinkLazyProbeStallMs ms），跳过 AudioSink 重建',
        );
        return;
      }
      playbackChainLog(
        '[音频] 惰性检测：引擎未推进（${advancedMs}ms < '
        '$_audioSinkLazyProbeStallMs ms，后台停留 $backgroundMs ms），'
        '判定 AudioSink 失活',
      );
      unawaited(_reattachAudioSink(backgroundMs, cause: '惰性检测未推进，'));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 日志打点⑤：前后台切换留痕。此前日志完全没有这条线——进度增量为 +0
    // 时无法判断是「切了后台」还是「引擎停摆」，也无法核对切后台时刻的
    // 播放态/进度/处理态。
    playbackChainLog(
      '[生命周期] $state isPlaying=${this.state.isPlaying} '
      'position=${(this.state.position * 1000).round()}ms '
      'processingState=${_player.processingState.name}',
    );
    // 后台播放仍会继续计时，但在进入后台/非激活状态时先保存一次，
    // 避免系统回收进程后丢失最后一段播放时长。
    if (state != AppLifecycleState.resumed) {
      // 【核心修复③】记录本次后台窗口的最早时刻（首个非 resumed 事件为准，
      // 后续 inactive/paused/hidden 重复事件不覆盖），回前台据此计算后台
      // 停留时长，判断是否需要强制重建 AudioSink。
      _backgroundedAt ??= DateTime.now();
      // 【P0-0】切后台立即作废尚未执行的惰性检测：那是一次针对「上一个
      // 前台窗口」的判断，跨后台窗口执行只会对错误的阶段做重建。
      _audioSinkLazyProbeTimer?.cancel();
      _audioSinkLazyProbeTimer = null;
      _audioSinkProbeToken++;
      _flushCurrentPlaybackStats();
      // 切后台时先等本地写链落库，再强制上报一次：熄屏/后台听歌期间
      // 云端排行榜也能拿到最新时长，而不是等下次回前台才补。
      unawaited(
        _statsWriteChain.then((_) => uploadListenStats(_ref, force: true)),
      );
      // 后台期间不做曲尾滞留自愈（冻结中触发的切歌会与解冻后的引擎事件
      // 竞争），挂起中的计时器直接取消。
      _trackEndSwallowHealTimer?.cancel();
      _trackEndSwallowHealTimer = null;
      // 内存治理 ⑩：后台且未在播放时停止 DSP/频谱计算管线，避免
      // 后台持续占用 Native 内存。
      if (!this.state.isPlaying) {
        unawaited(_stopDspPipeline());
      }
      // 退出/切后台前把引擎实时进度并入状态并强制落库。只靠播放中的 5s
      // 防抖写入，退出瞬间最后一段进度会丢；进程被系统回收时更是整段丢失，
      // 表现为重进后“记不住上次播放位置”。
      _syncPositionFromEngine();
      _schedulePersistSession();
    } else {
      // 【播控卡片】vivo OriginOS（Android 16）会把「暂停后点播放」解析成
      // 「展开应用」：拉起 Activity 但一个媒体键都不派发，Dart 侧连
      // `[通知栏按键] 桥收到 play` 都没有。原生侧给 sessionActivity 打了
      // 来源标记，回前台先消费一次，命中即还原成一次播放请求。
      // 必须放在 resumed 分支最前：后续的 AudioSink 惰性探测/重建都要先有
      // 「用户想播放」这个前提。
      unawaited(_consumeMediaCardClick());
      // 【核心修复③】回前台：若本次后台停留已超过阈值且仍处于播放态，
      // 强制重建 AudioSink（pause→seek→play），修复「切后台再回来没声音、
      // 进度条却还在走」的 AudioTrack 静默失活（详见 [_reattachAudioSink]）。
      // 短暂切出（<阈值）不重建，避免可听断音。
      final backgroundedAt = _backgroundedAt;
      _backgroundedAt = null;
      if (backgroundedAt != null) {
        final backgroundMs =
            DateTime.now().difference(backgroundedAt).inMilliseconds;
        if (this.state.isPlaying) {
          // 统一走惰性探测：先看引擎是否真的在推进，未推进才重建。
          // 不再按 60s 阈值立即 pause→seek→play——AudioSink 未失活时
          // 这是一次纯误伤的可听打断（「回前台就断一下」的主要来源）。
          _scheduleLazySinkProbe(backgroundMs);
        }
      }
      // 回前台：统计周期刷写后台暂停期间累积的时长一次补齐（见
      // _statsFlushTimer 的后台静默分支）。
      _flushCurrentPlaybackStats();
      // 浮窗 ⚙ 挂起的「打开桌面歌词设置页」：Activity 恢复前台后补 push。
      _consumePendingDesktopLyricsSettings();
      // 后台久置解冻后曲终事件可能被冻结吞掉（状态在播、进度滞留曲尾、
      // 无声假播），回前台主动检查一次。
      _armTrackEndSwallowHeal();
    }
    // 前后台切换时重挂 position 流，按当前生命周期选择采样周期
    // （后台降频，降低后台 CPU 占用）。无条件重挂：若此前因播放器
    // 重建等原因流未挂上（_posSub == null），旧逻辑回前台不会补挂。
    _posSub?.cancel();
    _posSub = null;
    _attachPositionStream();
    // 回前台重跑兜底泵：覆盖「后台起播（泵被 lifecycle 判定挡住）→
    // 回前台」路径，泵在回前台后的第一个 500ms tick 即恢复校正能力。
    _startPositionFallbackPump();
    _guardVideoSessionOnLifecycle(state);
    // 前后台切换立即重判定桌面歌词显隐：hideInApp 开启时，回前台瞬间
    // 若还保留着后台态推的 enabled:true，浮窗会继续悬浮在 App 内直到
    // 下一次随机 sync（可能很久不来）——这里强制立即同步一次，按
    // resumed 状态发 enabled:false 隐藏 / 退后台发 enabled:true 显示。
    _requestDesktopLyricsSync(immediate: true);
  }

  /// 曲终被后台冻结吞掉的自愈计时器：后台久置（MagicOS/ColorOS 冻结
  /// Dart isolate）期间歌曲播完，completed 事件被冻结吞掉或延迟处理；
  /// 回前台后状态仍是「播放中」、进度滞留曲尾，而 DSP 2s 看门狗与 20s
  /// 心跳的停滞重建都有「曲终窗口不重建」保护（正常曲终 EOF 属合法
  /// 状态），会永久停在无声假播。回前台若发现 isPlaying 且进度已在
  /// 曲尾窗口，宽限 3s（正常曲终会在此窗口内自然切歌推进）后仍卡在
  /// 原地，按正常曲终驱动切歌（复用 [_handleTrackEndOnce] 全链路）。
  Timer? _trackEndSwallowHealTimer;

  void _armTrackEndSwallowHeal() {
    _trackEndSwallowHealTimer?.cancel();
    _trackEndSwallowHealTimer = null;
    final duration = state.duration;
    if (!state.isPlaying || duration <= 0) return;
    if (state.position < duration - 1.5) return;
    _trackEndSwallowHealTimer = Timer(const Duration(seconds: 3), () {
      _trackEndSwallowHealTimer = null;
      if (_manualPause || _videoMediaBridgeActive) return;
      if (!state.isPlaying || state.isLoading) return;
      final duration = state.duration;
      if (duration <= 0 || state.position < duration - 1.5) return;
      playbackChainLog(
        '[自愈] 回前台进度滞留曲尾（曲终事件疑似被后台冻结吞掉），按曲终切歌',
      );
      unawaited(_handleTrackEndOnce());
    });
  }

  /// 浮窗 ⚙ 打开桌面歌词设置页：app 尚未恢复前台（原生 startActivity
  /// 拉起 MainActivity 的过程中）时 push 的页面转场不渲染——用户切回
  /// app 只看到空白页，要二次进入才正常。非 resumed 时先挂起，等
  /// didChangeAppLifecycleState 回前台再 push。
  bool _pendingDesktopLyricsSettings = false;

  void _openDesktopLyricsSettings() {
    if (_pendingDesktopLyricsSettings) return;
    _pendingDesktopLyricsSettings = true;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _consumePendingDesktopLyricsSettings();
    }
  }

  /// 消费挂起的「打开桌面歌词设置页」：延后到下一帧绘制完成后 push。
  /// 回前台过渡期/冷启动早期 shell navigator 尚未挂载完成，此刻 push
  /// 的页面会渲染空白（二次进入才正常），随后按返回键还会触发
  /// go_router `_findCurrentNavigators` 空指针崩溃。
  void _consumePendingDesktopLyricsSettings() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pendingDesktopLyricsSettings) return;
      _pendingDesktopLyricsSettings = false;
      appRouter.push('/settings/desktop-lyrics');
    });
  }

  /// 后台久置挂起视频（应用级守护）。挂在 PlayerNotifier 而非播放
  /// 详情页上：详情页退出后视频会话仍存活，页面级监听随 dispose 失效，
  /// 覆盖不了“离开详情页后切后台久置”的场景。ExoPlayer 的 MediaCodec
  /// 表面在后台久置后会被系统回收，恢复渲染时抛 MediaCodecVideoRenderer
  /// error。不再直接关闭视频退回音频播放页，而是保留 MV 会话进入
  /// 错误态：用户回到软件仍停在 MV 界面，可重新加载或手动切换画质。
  DateTime? _videoBackgroundedAt;
  static const _videoBackgroundCloseThreshold = Duration(seconds: 90);

  void _guardVideoSessionOnLifecycle(AppLifecycleState state) {
    final hasVideo = VideoPlaybackSession.controller != null ||
        VideoPlaybackSession.songPath != null;
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        if (hasVideo) _videoBackgroundedAt = DateTime.now();
      case AppLifecycleState.resumed:
        // 后台久置解冻后管线可能已断流退出：正在播放时立即自愈，
        // 不等 2s 看门狗（回前台首次点播放无声的直接来源）。
        if (_dspPipelineActive && this.state.isPlaying) {
          unawaited(_healDspAfterResume());
        }
        final backgroundedAt = _videoBackgroundedAt;
        _videoBackgroundedAt = null;
        if (backgroundedAt == null || !hasVideo) break;
        if (DateTime.now().difference(backgroundedAt) <
            _videoBackgroundCloseThreshold) {
          break;
        }
        unawaited(_suspendVideoAfterBackgroundIdle());
      default:
        break;
    }
  }

  Future<void> _suspendVideoAfterBackgroundIdle() async {
    final suspended = await VideoPlaybackSession.suspendForBackgroundIdle();
    if (!suspended) return;
    // 视频控制器已释放，静音桥接不再有意义：暂停音频并恢复用户音量、
    // 歌曲进度，但保持歌曲暂停——重新加载成功后会重新接入桥接。
    await disableVideoMediaBridge();
  }

  Future<void> _syncDesktopLyrics() async {
    final settings = _ref.read(settingsProvider).valueOrNull;
    final item = state.current;
    final isAppForeground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (settings == null ||
        !settings.desktopLyricsEnabled ||
        item == null ||
        (settings.desktopLyricsHideInApp && isAppForeground)) {
      // 禁用/隐藏同步：verticalPercent 必须沿用用户真实位置（设置值），
      // 不能写死默认 90——否则进出软件（软件内隐藏）会把 Kotlin 侧位置
      // 真源 appliedPercent 覆盖成 90%，回到桌面歌词从顶部漂到底部。
      await DesktopLyricsBridge.sync(
        enabled: false,
        title: '',
        artist: '',
        lyrics: '',
        position: 0,
        isPlaying: false,
        hideOnPause: false,
        noBackground: true,
        lyricColor: 0xFFFFFFFF,
        translationColor: 0xFFE1E1E6,
        lyricFontSize: 24,
        translationFontSize: 13,
        backgroundColor: 0xFF18181C,
        backgroundOpacity: .85,
        wordEffectMode: LyricWordEffectMode.none.index,
        locked: false,
        verticalPercent: settings?.desktopLyricsVerticalPercent ?? 90,
        lyricFontPath: '',
      );
      return;
    }
    final lyricFontPath = settings.fontFamily.trim().isEmpty
        ? ''
        : await DesktopLyricsBridge.resolveCustomFontPath();
    await DesktopLyricsBridge.sync(
      enabled: true,
      title: item.title,
      artist: item.artist,
      lyrics: item.lyricsRaw ?? '',
      position: state.position,
      isPlaying: state.isPlaying,
      hideOnPause: settings.desktopLyricsHideOnPause,
      noBackground: settings.desktopLyricsNoBackground,
      lyricColor: settings.desktopLyricsLyricColor,
      translationColor: settings.desktopLyricsTranslationColor,
      lyricFontSize: settings.desktopLyricsLyricFontSize,
      translationFontSize: settings.desktopLyricsTranslationFontSize,
      backgroundColor: settings.desktopLyricsBackgroundColor,
      backgroundOpacity: settings.desktopLyricsBackgroundOpacity,
      wordEffectMode: settings.desktopLyricsShowWordEffect
          ? settings.lyricWordEffectMode.index
          : LyricWordEffectMode.none.index,
      locked: settings.desktopLyricsLocked,
      verticalPercent: settings.desktopLyricsVerticalPercent,
      lyricFontPath: lyricFontPath,
    );
  }

  Future<void> _syncBluetoothLyrics() async {
    final settings = _ref.read(settingsProvider).valueOrNull;
    final item = state.current;
    if (settings == null || item == null) {
      await BluetoothLyricsBridge.sync(
        enabled: false,
        title: '',
        artist: '',
        lyrics: '',
        position: 0,
        isPlaying: false,
        duration: 0,
      );
      return;
    }
    // 蓝牙链路无歌词状态概念（对端仅在 lyric payload 为空时显示「暂无歌词」）。
    // 歌词仍在异步加载时推空串会被对端误报为「暂无歌词」，用占位文本区分；
    // 只有确认无歌词（探测完成）才推空串，此时显示「暂无歌词」语义正确。
    final rawLyrics = item.lyricsRaw ?? '';
    final stillLoading =
        rawLyrics.trim().isEmpty && item.lyricsAttempted != true;
    // 歌词偏移（每首歌独立，播放页设置，SharedPreferences 按 path 存储）：
    // 车载/蓝牙端按 position 与行时间戳比对滚行，若不叠加偏移，车机上的
    // 歌词等于没有偏移。语义对齐播放页 applyLyricsOffset（有效歌词进度
    // = 播放进度 + 偏移十分之一秒），蓝牙端通过前移 position 等效实现。
    var position = state.position;
    final path = item.path;
    if (path.isNotEmpty) {
      try {
        final preferences = await SharedPreferences.getInstance();
        final raw = preferences.getString('playerLyricsOffsetsTenthsV1');
        final decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
        final stored = decoded is Map ? decoded[path] : null;
        final tenths =
            ((stored as num?)?.toInt() ?? 0).clamp(-100, 100);
        position += tenths / 10;
      } catch (_) {
        // 偏移读取失败按无偏移推送，不影响蓝牙歌词。
      }
    }
    await BluetoothLyricsBridge.sync(
      enabled: settings.bluetoothLyricsEnabled,
      title: item.title,
      artist: item.artist,
      lyrics: stillLoading ? '歌词加载中…' : await _bridgeLyricsText(rawLyrics),
      position: position,
      isPlaying: state.isPlaying,
      duration: state.duration,
    );
  }

  /// 蓝牙/通知栏歌词推送前的规整：QQ 的 QRC 容器 XML（`<QrcInfos>…`）、
  /// QRC/KRC/YRC 裸毫秒词级行、hex 密文等非标准原文，桌面歌词链路经
  /// Rust parseLyrics 解析正常，但蓝牙/通知栏链路此前直接推送
  /// item.lyricsRaw 原文 —— 对端（原生 parseLyrics）解析不出 `[mm:ss]`
  /// 行级标签，回退「取首个非空正文行」时就显示成 `<QrcInfos>` 之类的
  /// 容器标签或乱码。此处统一经 Rust 解析器重组为标准 LRC 再推送；
  /// 标准 LRC 原样透传。同一原文只转换一次（缓存）。
  static String? _bridgeLyricsCacheRaw;
  static String? _bridgeLyricsCacheText;

  Future<String> _bridgeLyricsText(String raw) async {
    if (raw.trim().isEmpty) return raw;
    if (_bridgeLyricsCacheRaw == raw) {
      return _bridgeLyricsCacheText ?? raw;
    }
    var result = raw;
    // 无条件经规整链：needsLyricNormalization 的「过半行含词级标签」
    // 判定对部分洛雪形态会漏判（行级+字级标签混排、翻译行稀释词级标签
    // 占比），原始 `<mm:ss.mmm>` 标签直接透传到蓝牙端（一加媒体控制中心
    // 实测：显示 `<00:09.580>Written<00:09.963>…`），同刻度去重也被跳过
    // 导致部分歌显示翻译。规整链对标准 LRC 是等价重组（纯文本行级 LRC），
    // 不会破坏普通歌词。
    try {
      result = await _normalizeBridgeLyrics(raw);
    } catch (_) {
      result = _stripLxTagsToLineLrc(raw);
    }
    _bridgeLyricsCacheRaw = raw;
    _bridgeLyricsCacheText = result;
    return result;
  }

  /// 经 Rust parseLyrics 解析（剥离 QRC 容器并反义 XML 实体 / 解密 hex /
  /// 展开词级时间轴），将 displayLines 重组为行级明文 LRC；解析失败或无
  /// 展示行时回退原文，避免推送空串。
  static Future<String> _normalizeBridgeLyrics(String raw) async {
    try {
      final payloadJson = await parseLyrics(rawLyrics: raw);
      final decoded = jsonDecode(payloadJson);
      final lines = (decoded is Map ? decoded['displayLines'] : null);
      if (lines is! List || lines.isEmpty) {
        // Rust 解析器未识别洛雪逐字标签时（版本落后/异常），Dart 兜底
        // 直接剥标签重组为行级 LRC，保证蓝牙/通知栏不再透传原始标签。
        // 不再用 hasLxWordTiming 做前置判定（漏判会原样透传标签）——
        // _stripLxTagsToLineLrc 对普通 LRC 行等价保留。
        return _stripLxTagsToLineLrc(raw);
      }
      final sb = StringBuffer();
      for (final line in lines) {
        if (line is! Map) continue;
        final time = (line['time'] as num?)?.toDouble() ?? 0;
        // 原文优先、翻译兜底：洛雪逐字解析后 text 是原文（如
        // "A Little Love"），translation 仅在原文为空时才使用，
        // 避免外文歌蓝牙歌词只显示中文翻译。
        var text = (line['text'] as String?)?.trim() ?? '';
        if (text.isEmpty) {
          text = (line['translation'] as String?)?.trim() ?? '';
        }
        if (text.isEmpty) continue;
        // Rust 解析产物可能仍携带字级时间标签（洛雪混合增强形态：行首
        // `[mm:ss]` 行级时间戳 + 字级 `<mm:ss.mmm>`，Rust 按普通 LRC 行
        // 处理时词级标签留在正文里），重组前统一剥净，保证蓝牙/通知栏
        // 只收到纯文本。
        text = text
            .replaceAll(_lxTagPattern, ' ')
            .replaceAll(_spaceCollapse, ' ')
            .trim();
        if (text.isEmpty) continue;
        final mm = time ~/ 60;
        final ss = (time % 60).floor();
        final frac = ((time - time.floor()) * 100).round();
        sb.writeln(
            '[${mm.toString().padLeft(2, '0')}:${ss.toString().padLeft(2, '0')}.${frac.toString().padLeft(2, '0')}]$text');
      }
      final rebuilt = _dedupeSameStampLines(sb.toString().trim());
      return rebuilt.isNotEmpty ? rebuilt : _stripLxTagsToLineLrc(raw);
    } catch (_) {
      return _stripLxTagsToLineLrc(raw);
    }
  }

  /// 同刻度行去重（保留首行）。
  ///
  /// lyricsRaw 是「原文 LRC + \n + 翻译 LRC」整段拼接形态（插件翻译透传，
  /// 见 plugin_runtime _extractLyricsWithTranslation），翻译行与原文行同
  /// 时间轴并存；Rust 解析后两者都成为独立 displayLine（text=各自内容），
  /// 上方「原文优先」取 text 不会落到 translation 字段——翻译行原样进
  /// 输出。蓝牙/通知栏端按时间滚行只显示单行，同刻度命中后一行（翻译），
  /// 外文歌蓝牙歌词只显示中文翻译（一加媒体控制中心实测）。按行首时间戳
  /// （百分秒）去重，保留首行即原文。
  static String _dedupeSameStampLines(String lrc) {
    final seen = <String>{};
    final out = <String>[];
    for (final line in lrc.split('\n')) {
      final m = _lrcStampKey.firstMatch(line);
      if (m == null) {
        out.add(line);
        continue;
      }
      final key =
          '${m.group(1)!.padLeft(3, '0')}:${m.group(2)}.${m.group(3)}';
      if (!seen.add(key)) continue;
      out.add(line);
    }
    return out.join('\n');
  }

  static final RegExp _lrcStampKey = RegExp(r'^\[(\d{1,3}):(\d{2})\.(\d{2})\]');

  /// 洛雪 `<mm:ss.mmm>词…` 逐字标签行的 Dart 兜底清洗：每行取首个标签
  /// 时间作为行时间戳，正文剥掉全部时间标签并折叠空白，重组为行级明文
  /// LRC（`[mm:ss.xx]原文`）。仅当 Rust parseLyrics 未能解析时启用。
  static final RegExp _lxTagPattern =
      RegExp(r'<(\d{1,3}):(\d{2})\.(\d{2,3})>');
  static final RegExp _spaceCollapse = RegExp(r'\s+');
  // 混合增强行行首的行级时间戳（`[00:08.69]`），重组时随字级标签一并剥掉。
  static final RegExp _lrcLineStamp =
      RegExp(r'^\[(\d{1,3}):(\d{2})(?:\.(\d{1,3}))?\]');

  static String _stripLxTagsToLineLrc(String raw) {
    final out = <String>[];
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final match = _lxTagPattern.firstMatch(line);
      if (match != null) {
        final mins = int.parse(match.group(1)!);
        final secs = int.parse(match.group(2)!);
        // 毫秒可能是 2 位（百分秒）或 3 位，统一补齐 3 位再取百分位。
        final millis = int.parse(match.group(3)!.padRight(3, '0'));
        final text = line
            .replaceFirst(_lrcLineStamp, ' ')
            .replaceAll(_lxTagPattern, ' ')
            .replaceAll(_spaceCollapse, ' ')
            .trim();
        if (text.isEmpty) continue;
        final stamp = '[${mins.toString().padLeft(2, '0')}:'
            '${secs.toString().padLeft(2, '0')}.'
            '${(millis / 10).round().toString().padLeft(2, '0')}]';
        out.add('$stamp$text');
      } else {
        out.add(line);
      }
    }
    // 兜底链路同样做同刻度去重：拼接双语 LRC 的翻译行在这里同样会与
    // 原文行同时间轴并存（见 _dedupeSameStampLines 注释）。
    return _dedupeSameStampLines(out.join('\n'));
  }

  /// 通知栏&锁屏实时歌词（任务A）：与蓝牙歌词共用同一份歌词解析与进度
  /// 同步链路，开关跟随 settings.bluetoothLyricsEnabled——开启蓝牙歌词即
  /// 在通知栏/锁屏显示滚动歌词，不新增设置项。Bridge 内部节流：切歌/
  /// 播放态变化立即推送，播放中仅 ≥500ms 低频校准锚点，行滚动由原生
  /// 侧按墙钟推进。
  Future<void> _syncNotificationLyrics() async {
    final settings = _ref.read(settingsProvider).valueOrNull;
    final item = state.current;
    if (settings == null || item == null) {
      await NotificationLyricsBridge.disable();
      return;
    }
    // 歌词状态：已加载 / 探测完成确认为无歌词 / 仍在异步加载。
    // 有歌词的歌曲在加载完成前以 loading 占位（原生显示「歌词加载中」），
    // 加载完成后 status 变 loaded 且 lyrics 非空，内容签名变化必补推，
    // 通知栏自动切换为滚动歌词；只有确认无歌词才显示「暂无歌词」。
    final lyricsStatus = item.lyricsRaw?.trim().isNotEmpty == true
        ? 'loaded'
        : (item.lyricsAttempted == true ? 'none' : 'loading');
    await NotificationLyricsBridge.sync(
      enabled: settings.bluetoothLyricsEnabled,
      title: item.title,
      artist: item.artist,
      lyrics: await _bridgeLyricsText(item.lyricsRaw ?? ''),
      lyricsStatus: lyricsStatus,
      position: state.position,
      isPlaying: state.isPlaying,
      duration: state.duration,
    );
  }

  /// B站视频播放时 just_audio 处于暂停状态，普通进度流不会再更新。
  /// 将视频控制器的状态镜像到播放状态，桌面歌词即可继续按视频进度刷新。
  void _syncVideoPlaybackState() {
    final controller = VideoPlaybackSession.controller;
    final path = VideoPlaybackSession.songPath;
    if (controller == null || path == null || path.isEmpty) {
      if (_videoMediaBridgeActive) {
        unawaited(disableVideoMediaBridge());
      }
      if (_lastVideoPath != null && state.current?.path == _lastVideoPath) {
        _lastVideoPath = null;
        // MV 播放期间 state.position/duration 由视频时钟覆盖，关闭视频后
        // 必须立即切回音频真源：歌曲在 MV 期间保持 pauseForVideo 的暂停态，
        // 音频 position 流一直上报同一位置、不会产生「严格递增」事件，
        // 进度流的回跳过滤不会放行修正 —— 不显式复位，进度条会一直保留
        // MV 进度。
        final audioPositionMs = _player.position.inMilliseconds;
        final audioDurationMs = _player.duration?.inMilliseconds ?? 0;
        state = state.copyWith(
          position: audioPositionMs / 1000.0,
          duration:
              audioDurationMs > 0 ? audioDurationMs / 1000.0 : state.duration,
          isPlaying: false,
          isLoading: false,
        );
        _requestDesktopLyricsSync(immediate: true);
      }
      return;
    }
    if (state.current?.path != path) return;
    _lastVideoPath = path;
    final value = controller.value;
    if (value.isCompleted && normalizePlayMode(state.playMode) == 1) {
      // 视频不是 just_audio 的音频源，不能依赖 AudioPlayer 的 LoopMode.one。
      // 单曲循环时直接重播共享的视频控制器，避免结束后退回音频播放。
      unawaited(VideoPlaybackSession.restartSingleLoop());
    }
    final duration = value.duration.inMilliseconds > 0
        ? value.duration.inMilliseconds / 1000.0
        : state.duration;
    state = state.copyWith(
      position: value.position.inMilliseconds / 1000.0,
      duration: duration,
      isPlaying: value.isPlaying,
      isLoading: false,
    );
    _persistPositionDebounced();
    if (_videoMediaBridgeActive) {
      unawaited(_mirrorVideoStateToSystemMedia());
    }
    _requestDesktopLyricsSync();
  }

  /// 桌面歌词是附加能力，不能随着每次播放进度更新都跨 MethodChannel。
  /// 关闭桌面歌词时只发送一次隐藏消息；开启时最多每 100ms 同步一次，
  /// 并且不会让旧的异步同步任务和新的任务同时堆积。
  void _requestDesktopLyricsSync({bool immediate = false}) {
    unawaited(_syncBluetoothLyrics());
    unawaited(_syncNotificationLyrics());
    final settings = _ref.read(settingsProvider).valueOrNull;
    final shouldShow =
        settings?.desktopLyricsEnabled == true &&
        !(settings?.desktopLyricsHideInApp == true &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    if (!shouldShow) {
      _desktopLyricsSyncPending = false;
      _desktopLyricsSyncTimer?.cancel();
      _desktopLyricsSyncTimer = null;
      if (!_desktopLyricsHiddenSent) {
        _desktopLyricsHiddenSent = true;
        if (!_desktopLyricsSyncInFlight) {
          _desktopLyricsSyncInFlight = true;
          unawaited(
            _syncDesktopLyrics().whenComplete(
              () => _desktopLyricsSyncInFlight = false,
            ),
          );
        }
      }
      return;
    }

    _desktopLyricsHiddenSent = false;
    _desktopLyricsSyncPending = true;
    if (immediate) {
      _desktopLyricsSyncTimer?.cancel();
      _desktopLyricsSyncTimer = null;
      if (!_desktopLyricsSyncInFlight) _startDesktopLyricsSync();
      return;
    }
    if (_desktopLyricsSyncInFlight || _desktopLyricsSyncTimer != null) return;
    final elapsed = DateTime.now().difference(_lastDesktopLyricsSync);
    final delay = elapsed >= const Duration(milliseconds: 100)
        ? Duration.zero
        : const Duration(milliseconds: 100) - elapsed;
    _desktopLyricsSyncTimer = Timer(delay, () {
      _desktopLyricsSyncTimer = null;
      if (!_desktopLyricsSyncInFlight) _startDesktopLyricsSync();
    });
  }

  void _startDesktopLyricsSync() {
    if (_desktopLyricsSyncInFlight || !_desktopLyricsSyncPending) return;
    _desktopLyricsSyncPending = false;
    _desktopLyricsSyncInFlight = true;
    _lastDesktopLyricsSync = DateTime.now();
    unawaited(
      _syncDesktopLyrics().whenComplete(() {
        _desktopLyricsSyncInFlight = false;
        if (_desktopLyricsSyncPending) _requestDesktopLyricsSync();
      }),
    );
  }

  /// 用已经加载的音频源作为 Android 系统媒体会话的“静音时钟”。
  ///
  /// video_player 自己没有接入 audio_service，直接暂停音频后系统媒体卡片
  /// 会停在旧进度，系统播放按钮也只能控制音频。视频播放期间让音频静音并
  /// 与视频保持同一进度，即可复用稳定的系统媒体会话，同时避免双重声音。
  Future<void> enableVideoMediaBridge() async {
    final controller = VideoPlaybackSession.controller;
    final path = VideoPlaybackSession.songPath;
    if (controller == null || path == null || state.current?.path != path) {
      return;
    }
    _videoMediaBridgeActive = true;
    _lastVideoMediaSeek = DateTime.fromMillisecondsSinceEpoch(0);
    // 歌曲进度与 MV 进度分离：桥接会把静音音频 seek 到视频时间线驱动
    // 系统媒体会话，这里先记下歌曲自身的进度/时长（此时音频仍是
    // pauseForVideo 暂停时的位置），关闭视频时恢复，MV 的播放进度
    // 不会影响歌曲播放进度。
    _songPositionBeforeVideo = _player.position;
    _songPositionBeforeVideoPath = path;
    _songDurationBeforeVideoMs = _player.duration?.inMilliseconds;
    // 必须在进入 await 前登记预期播放态：setVolume/seek 期间视频进度
    // 监听会触发镜像同步并提前起播音频，若此刻才写标记，起播序列中
    // 的 seek 事件（playing=false）会与标记不匹配而被当作暂停命令。
    final videoPlaying = controller.value.isPlaying;
    if (videoPlaying) {
      _manualPause = false;
      _expectedAudioPlayingFromVideo = true;
    }
    // 静音时钟让位给画面伴音：走串行通道，避免与淡化帧乱序落地。
    await _clockVolumeWriter.write(0.0);
    await _player.seek(controller.value.position);
    if (videoPlaying) {
      unawaited(_startPlayback(_playRequestId, path));
    } else {
      _manualPause = true;
      _expectedAudioPlayingFromVideo = false;
      await _player.pause();
    }
  }

  /// 结束视频媒体桥接并恢复用户音量。关闭视频、切歌和视频初始化失败均可
  /// 重复调用，因此这里保持幂等。
  Future<void> disableVideoMediaBridge() async {
    final wasActive = _videoMediaBridgeActive;
    _videoMediaBridgeActive = false;
    _syncingVideoMediaBridge = false;
    _expectedAudioPlayingFromVideo = null;
    if (wasActive && _player.playing) {
      _manualPause = true;
      await _player.pause();
    }
    await _writeClockVolume();
    await _restoreSongProgressAfterVideo();
  }

  /// 关闭 MV/视频后把歌曲进度恢复到开启前（见 [enableVideoMediaBridge]）。
  /// MV 关闭即终止播放：视频进度条不再残留，播放页回到歌曲自身进度。
  /// 切歌等场景下当前歌曲已变化时跳过恢复（新歌曲自行加载），仅清空记录。
  Future<void> _restoreSongProgressAfterVideo() async {
    final savedPath = _songPositionBeforeVideoPath;
    final savedPosition = _songPositionBeforeVideo;
    final savedDurationMs = _songDurationBeforeVideoMs;
    _songPositionBeforeVideoPath = null;
    _songPositionBeforeVideo = null;
    _songDurationBeforeVideoMs = null;
    if (savedPath == null || savedPosition == null) return;
    if (state.current?.path != savedPath) return;
    try {
      await _player.seek(savedPosition);
      // seek 期间可能已经切歌（异步关闭视频的路径），恢复前再校验一次，
      // 避免旧歌曲的进度覆盖新歌曲的状态。
      if (state.current?.path != savedPath) return;
      var restored = state.copyWith(
        position: savedPosition.inMilliseconds / 1000.0,
      );
      if (savedDurationMs != null && savedDurationMs > 0) {
        restored = restored.copyWith(duration: savedDurationMs / 1000.0);
      }
      state = restored;
      if (_statsSessionPath == state.current?.path) {
        _statsRecordedPositionMs = savedPosition.inMilliseconds;
      }
      _persistPositionDebounced();
      _requestDesktopLyricsSync(immediate: true);
    } catch (error) {
      debugPrint('关闭视频后恢复歌曲进度失败：$error');
    }
  }

  Future<void> _mirrorVideoStateToSystemMedia() async {
    if (!_videoMediaBridgeActive || _syncingVideoMediaBridge) return;
    final controller = VideoPlaybackSession.controller;
    final path = VideoPlaybackSession.songPath;
    if (controller == null || path == null || state.current?.path != path) {
      return;
    }
    _syncingVideoMediaBridge = true;
    try {
      final value = controller.value;
      final shouldPlay = value.isPlaying && !value.isCompleted;
      if (shouldPlay != _player.playing) {
        _expectedAudioPlayingFromVideo = shouldPlay;
        _manualPause = !shouldPlay;
        if (shouldPlay) {
          unawaited(_startPlayback(_playRequestId, path));
        } else {
          await _player.pause();
        }
      }

      // 视频和音频来自同一条 B 站内容，但两套解码时钟仍可能产生小幅漂移。
      // 每秒最多校准一次；小于 600ms 不 seek，避免造成系统进度条抖动。
      final now = DateTime.now();
      if (now.difference(_lastVideoMediaSeek) >= const Duration(seconds: 1)) {
        _lastVideoMediaSeek = now;
        final drift = (_player.position - value.position).inMilliseconds.abs();
        if (drift > 600) {
          final audioDurationMs = _player.duration?.inMilliseconds ?? 0;
          // MV 视频与音频是两路不同时长的内容，漂移校准不得把静音音频
          // 拖过其自然末尾：音频一旦提前 completed，关闭视频后 play()
          // 会把整曲从头重播。
          if (audioDurationMs <= 0 ||
              value.position.inMilliseconds < audioDurationMs - 250) {
            await _player.seek(value.position);
          }
        }
      }
    } finally {
      _syncingVideoMediaBridge = false;
    }
  }

  Future<void> _applySystemMediaControlToVideo(bool shouldPlay) async {
    if (!_videoMediaBridgeActive) return;
    final controller = VideoPlaybackSession.controller;
    if (controller == null ||
        VideoPlaybackSession.songPath != state.current?.path ||
        controller.value.isPlaying == shouldPlay) {
      return;
    }
    try {
      if (shouldPlay) {
        await controller.play();
      } else {
        await controller.pause();
      }
      VideoPlaybackSession.progressChanged();
    } catch (error) {
      debugPrint('系统媒体按钮控制 B 站视频失败：$error');
    }
  }

  Future<void> _recoverVideoMediaBridge() async {
    if (!_videoMediaBridgeActive) return;
    final controller = VideoPlaybackSession.controller;
    final path = VideoPlaybackSession.songPath;
    if (controller == null || path == null || state.current?.path != path) {
      return;
    }
    if (controller.value.isCompleted) return;
    // MV 视频常比音频长。视频进度越过音频末尾后不再 seek+play：
    // just_audio 在 completed 状态下 play() 会把静音音频从头重播，
    // 与每秒一次的进度校准 seek 相互触发，形成无声的重播循环。
    final audioDurationMs = _player.duration?.inMilliseconds ?? 0;
    final videoMs = controller.value.position.inMilliseconds;
    if (audioDurationMs > 0 && videoMs >= audioDurationMs - 250) {
      return;
    }
    try {
      await _player.seek(controller.value.position);
      if (controller.value.isPlaying) {
        _expectedAudioPlayingFromVideo = true;
        unawaited(_startPlayback(_playRequestId, path));
      }
    } catch (error) {
      debugPrint('B 站视频系统媒体进度恢复失败：$error');
    }
  }

  /// 配置系统音频焦点。开启后使用“可降低音量”的焦点类型，并在 iOS
  /// 使用 mixWithOthers，使其他音乐播放时本应用不会被自动暂停。
  Future<void> _configureAudioSession(bool allowOtherAudio) async {
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS) return;
    try {
      final session = await AudioSession.instance;
      await session.configure(
        AudioSessionConfiguration.music().copyWith(
          androidAudioFocusGainType: allowOtherAudio
              ? AndroidAudioFocusGainType.gainTransientMayDuck
              : AndroidAudioFocusGainType.gain,
          // 必须显式置 true：置 false/null 时，其他应用发起
          // AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK（导航播报、通知音、语音
          // 助手等）会让系统直接对本应用这条音乐流施加 duck 衰减——那是
          // 乘法压低 track 音量，应用侧 setVolume 无法抵消——表现为播放
          // 中音量突然变小、对方结束后又自动回升的跳变。声明
          // willPauseWhenDucked 后，框架改发 AUDIOFOCUS_LOSS_TRANSIENT，
          // 由本应用自行决定是否让位（见 _handleAudioInterruption）。
          androidWillPauseWhenDucked: true,
          avAudioSessionCategoryOptions: allowOtherAudio
              ? AVAudioSessionCategoryOptions.mixWithOthers
              : AVAudioSessionCategoryOptions.none,
        ),
      );
    } catch (error) {
      debugPrint('音频焦点配置失败：$error');
    }
  }

  void _handleAudioInterruption(AudioInterruptionEvent event) {
    final allowOtherAudio =
        _ref
            .read(settingsProvider)
            .valueOrNull
            ?.playOtherAudioWithoutInterruption ??
        false;
    // 日志打点④：本函数此前零日志，是「突然停播」最大的黑盒——华为切
    // 后台、通知栏操作、蓝牙/耳机接管都会走音频中断，pause 型中断会直接
    // 让播放停止。先记入口全部入参，再记最终决策。
    playbackChainLog(
      '[中断] 收到${event.begin ? 'begin' : 'end'} type=${event.type.name} '
      'allowOtherAudio=$allowOtherAudio playing=${_player.playing} '
      'wasInterrupted=$_wasInterrupted',
    );
    if (allowOtherAudio) {
      // 日志打点④：放行其他音频的开关打开时直接忽略中断。
      playbackChainLog('[中断] 决策：忽略（设置项允许与其他音频共存）');
      return;
    }
    // pause 型中断在 Android 上有两个来源，且在 audio_session 的事件流里
    // 无法区分：①别的应用请求 GAIN_TRANSIENT（导航播报、语音助手、录音）；
    // ②别的应用想 duck 我们（已被 androidWillPauseWhenDucked 从 duck 语义
    //    转成 pause 语义）。本应用的诉求是「其他应用发声时保持原音量继续
    //    播放」，所以 pause 型只留痕不暂停；只有 unknown 型（真正的
    //    AUDIOFOCUS_LOSS，例如另一个音乐应用开播把焦点拿走）才让位。
    final shouldPause = event.type == AudioInterruptionType.unknown;
    if (event.begin) {
      if (shouldPause && _player.playing) {
        // 日志打点④：决策为暂停（这是「突然停播」最直接的动作源）。
        playbackChainLog('[中断] 决策：暂停播放（焦点被其他应用拿走）');
        _wasInterrupted = true;
        _flushCurrentPlaybackStats();
        unawaited(_player.pause());
      } else {
        // 日志打点④：不暂停的原因留痕（duck 型中断 / 本来就没在播）。
        playbackChainLog(
          '[中断] 决策：不暂停（shouldPause=$shouldPause，'
          'playing=${_player.playing}）',
        );
      }
    } else if (_wasInterrupted) {
      // 日志打点④：中断结束后的恢复决策。
      // 注意：这里不能再要求 shouldPause。恢复事件由 audio_session 按
      // 「是否 ducked」映射成 pause/gain 型，与开始时的 unknown 型不同名；
      // 若沿用同一判定，因焦点被拿走而暂停的播放会在中断结束后再也起不来。
      playbackChainLog('[中断] 决策：中断结束，恢复播放');
      _wasInterrupted = false;
      // 与手动恢复播放一致走 _startPlayback：中断期间（通话/熄屏）
      // 原生同样可能上报错误基准，恢复前先按暂停锚点校正。
      final path = state.current?.path;
      if (path != null && _preparedSourceRequestId == _playRequestId) {
        _manualPause = false;
        unawaited(_startPlayback(_playRequestId, path));
      } else {
        unawaited(_player.play());
      }
    }
  }

  /// 启动时从 SQLite 恢复上次播放会话。
  Future<void> _restoreSession() async {
    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      final jsonStr = await loadPlaybackSession(dbPath: dbPath);
      // 旧版本会把整个队列（含完整歌词与插件原始数据）写进会话，体积可达
      // 数百 MB；直接 jsonDecode 会生成比字符串本身更大的对象图，启动即把
      // 内存打满。这类遗留会话直接放弃恢复，并用最小会话覆盖使其自愈
      // （队列仅丢失这一次，之后按新预算写入，不会再膨胀）。
      if (jsonStr.length > _sessionMaxRestoreChars) {
        debugPrint('[会话] 丢弃超大遗留会话：${jsonStr.length} 字符');
        await savePlaybackSession(dbPath: dbPath, sessionJson: '{}');
        return;
      }
      final j = jsonDecode(jsonStr) as Map<String, dynamic>;
      final paths = (j['playQueuePaths'] as List? ?? const []).cast<String>();
      if (paths.isEmpty) return;
      final queueMeta = j['queueSongMeta'] is Map
          ? Map<String, dynamic>.from(j['queueSongMeta'] as Map)
          : const <String, dynamic>{};
      // 旧会话没有版本号（默认 0）：网络歌词的词级时间转换逻辑已变更，
      // 旧缓存的逐字时间整体错位（表现为只有标题行逐字），必须作废重抓。
      final savedLyricsVersion =
          (j['lyricsFormatVersion'] as num?)?.toInt() ?? 0;
      final keepSessionLyrics = savedLyricsVersion >= _sessionLyricsFormatVersion;
      final items = paths.map((p) {
        final raw = queueMeta[p];
        final meta = raw is Map
            ? Map<String, dynamic>.from(raw)
            : const <String, dynamic>{};
        final pluginData = meta['pluginData'] is Map
            ? Map<String, dynamic>.from(meta['pluginData'] as Map)
            : null;
        final savedCover = meta['coverUrl']?.toString().trim() ?? '';
        final recoveredCover = pluginData == null
            ? ''
            : extractPluginCoverUrl(pluginData);
        final savedLyricsRaw = meta['lyricsRaw']?.toString();
        return QueueItem(
          path: p,
          title: _restoredTitle(meta, p),
          artist: meta['artist']?.toString() ?? '',
          album: meta['album']?.toString() ?? '',
          durationMs: (meta['durationMs'] as num?)?.toInt() ?? 0,
          pluginId: meta['pluginId']?.toString(),
          pluginData: pluginData,
          // 旧版会话可能已把网易云封面保存为空值，
          // 启动恢复时直接从完整的插件快照重建。
          coverUrl: savedCover.isNotEmpty
              ? savedCover
              : (recoveredCover.isEmpty ? null : recoveredCover),
          lyricsRaw: keepSessionLyrics ? savedLyricsRaw : null,
          // 作废旧歌词时 lyricsAttempted 必须一并复位，否则播放链和
          // ensureCurrentLyricsChecked 都会因“已探测”跳过重新抓取。
          lyricsAttempted: keepSessionLyrics &&
              (meta['lyricsAttempted'] == true || savedLyricsRaw != null),
        );
      }).toList();
      // 本地歌曲（含网盘挂载）的会话只保存路径，元数据不入会话
      // （见 buildPlaybackSessionPayload）。恢复时按路径回查曲库补齐
      // 标题/歌手/专辑/时长/封面，避免队列里显示文件名且没有歌手。
      final missingMetaIndexes = [
        for (var i = 0; i < items.length; i++)
          if (queueMeta[items[i].path] is! Map) i,
      ];
      if (missingMetaIndexes.isNotEmpty) {
        try {
          final songsJson = await getLibrarySongsByPaths(
            dbPath: dbPath,
            paths: [
              for (final i in missingMetaIndexes) items[i].path,
            ],
          );
          final decoded = jsonDecode(songsJson);
          if (decoded is List) {
            final byPath = {
              for (final value in decoded.whereType<Map>())
                (value['path']?.toString() ?? ''):
                    Map<String, dynamic>.from(value),
            };
            for (final i in missingMetaIndexes) {
              final songJson = byPath[items[i].path];
              if (songJson == null) continue;
              final enriched = _queueItemFromLibraryJson(songJson);
              if (enriched == null || enriched.title.trim().isEmpty) {
                continue;
              }
              // 保留会话恢复的字段优先级：曲库只补缺失的显示元数据，
              // 歌词等运行时字段以恢复结果为准。
              items[i] = QueueItem(
                path: items[i].path,
                title: enriched.title,
                artist: enriched.artist,
                album: enriched.album,
                durationMs: enriched.durationMs > 0
                    ? enriched.durationMs
                    : items[i].durationMs,
                pluginId: items[i].pluginId,
                pluginData: items[i].pluginData,
                coverUrl: enriched.coverUrl ?? items[i].coverUrl,
                lyricsRaw: items[i].lyricsRaw,
                lyricsAttempted: items[i].lyricsAttempted,
              );
            }
          }
        } catch (_) {
          // 曲库不可用时保留路径回退的文件名标题。
        }
      }
      final currentPath = j['currentSongPath'] as String?;
      final startIndex = currentPath == null ? 0 : paths.indexOf(currentPath);
      final idx = startIndex < 0 ? 0 : startIndex;
      final mode = normalizePlayMode((j['playMode'] as num?)?.toInt() ?? 0);
      final originalPaths = (j['queueOriginalPaths'] as List? ?? const [])
          .cast<String>();
      final pos = (j['currentPositionSecs'] as num?)?.toDouble() ?? 0;
      final restoredQuality =
          j['sessionQualityOverride']?.toString().trim().isNotEmpty == true
          ? j['sessionQualityOverride'].toString().trim()
          : (_ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ??
                '320k');

      // 快速恢复队列与歌曲信息，不设 isLoading：插件音源解析可能需要
      // 数秒甚至超时，阻塞在 loading 态会让用户以为起播卡死。
      state = state.copyWith(
        queue: items,
        // 恢复原始顺序快照：随机模式下洗牌会丢失原序，切回列表时需
        // 此快照还原；旧会话没有该字段时置空，切出随机走兜底分支。
        queueOriginal:
            originalPaths.isNotEmpty ? List<String>.of(originalPaths) : const [],
        queueIndex: idx,
        current: items[idx],
        playMode: mode,
        position: pos,
        // 进度条 max 立即用队列元数据时长占位：不设的话进入播放页时
        // 恢复的 position 会被按 max=1.0 钳到尾端，起播后才跳回真实
        // 进度（表现为进度条先满格再回跳）。真实时长仍由引擎事件更正。
        duration: items[idx].durationMs / 1000.0,
        isPlaying: false,
        isLoading: false,
        errorMessage: null,
        currentQuality: playbackQualityForItem(items[idx], restoredQuality),
      );
      _beginStatsSession(items[idx], initialPositionMs: (pos * 1000).round());
      await _ref.read(settingsProvider.notifier).setPlayMode(mode);
      // 后台异步预加载音源：成功则用户点播放即可直接起播；失败也不
      // 污染 UI 状态，toggle() 检测到音源未就绪会自动重走切歌链。
      // 记录本次恢复请求：预加载期间用户若已点播（_playAt 递增请求号），
      // 过期预加载不能再改写 _preparedSourceRequestId / seek，否则会与
      // 新的切歌请求竞争、把播放位置改回恢复点。
      final restoreRequestId = _playRequestId;
      unawaited(() async {
        try {
          await _player.setLoopMode(audioLoopModeForPlayMode(mode));
          final plugin = await _prepareAudioSource(
            items[idx],
            queueIndex: idx,
            preferredQualityOverride: restoredQuality,
          );
          if (restoreRequestId != _playRequestId) return;
          if (idx != state.queueIndex) return; // 期间已切歌，放弃
          _preparedSourceRequestId = restoreRequestId;
          await _writeClockVolume();
          await seek(pos);
          // 进程重新启动时只恢复队列、歌曲和进度，不自动恢复“正在播放”。
          // 自动播放会在首页首帧同时启动媒体服务、网络音源和高频 UI 更新，
          // 部分旧设备可能因此被系统终止；用户点击播放后再正常继续。
          _manualPause = true;
          if (plugin != null &&
              (!(state.current?.lyricsAttempted ?? false) ||
                  (plugin.id == bilibiliProPluginId &&
                      state.current?.lyricsRaw?.trim().isNotEmpty != true))) {
            unawaited(
              _loadPluginLyrics(idx, plugin, state.current ?? items[idx]),
            );
          }
          _schedulePersistSession();
        } catch (error, stackTrace) {
          debugPrint('播放会话预加载失败：$error');
          debugPrintStack(stackTrace: stackTrace);
          // 预加载失败不设置 errorMessage / isLoading：
          // 静默等待用户点击播放时由 toggle() 触发重试。
        }
      }());
    } catch (_) {
      // 无有效会话，忽略。
    }
  }

  String _titleFromPath(String p) {
    // 云盘歌 path = cloud://<provider>/<account>/<urlEncodedFileJson>：
    // 直接按「/」取末段得到的是 URL 编码 JSON（%7B%22id%22…），即用户
    // 反馈的「切后台/息屏恢复后标题变乱码」——会话存储缺失 title 时
    // 走到这里把 path 当了标题并写回持久化。反解出文件名去扩展名显示。
    if (p.startsWith('cloud://')) {
      final segs = p.split('/');
      if (segs.length > 3) {
        try {
          final fileJson =
              jsonDecode(Uri.decodeComponent(segs.sublist(3).join('/')))
                  as Map<String, dynamic>;
          final name = (fileJson['name'] ?? '').toString().trim();
          if (name.isNotEmpty) {
            final dot = name.lastIndexOf('.');
            return dot > 0 ? name.substring(0, dot) : name;
          }
        } catch (_) {}
      }
      return '云盘音频';
    }
    final name = p.split(RegExp(r'[\\/]')).last;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  /// 会话/存储恢复标题：缺失、空串、或已被旧版污染成 URL 编码 JSON
  /// （%7B 开头）时按 path 反解兜底。
  String _restoredTitle(Map<String, dynamic> meta, String p) {
    final t = meta['title']?.toString() ?? '';
    if (t.trim().isEmpty || t.startsWith('%7B') || t.startsWith('%7b')) {
      return _titleFromPath(p);
    }
    return t;
  }

  /// 防抖持久化进度（每 5 秒一次），供重启恢复。
  void _persistPositionDebounced() {
    if (state.current == null) return;
    final now = DateTime.now();
    if (now.difference(_lastPosPersist).inSeconds < 5) return;
    _lastPosPersist = now;
    Future(() async {
      try {
        final dbPath = await _ref.read(dbPathProvider.future);
        await updatePlaybackPosition(
          dbPath: dbPath,
          positionSecs: state.position,
          isPlaying: state.isPlaying,
        );
      } catch (_) {}
    });
  }

  /// 把引擎实时进度并入 state（仅供退出/切后台前落库使用）。
  ///
  /// 只接受“前进且漂移不大”的值：切源瞬间原生基准可能为 0，直接采用会把
  /// 已记录的进度改小；不允许回退也能避免把恢复出来的进度抹掉。
  void _syncPositionFromEngine() {
    final item = state.current;
    if (item == null) return;
    if (_preparedSourceRequestId != _playRequestId) return;
    if (_videoMediaBridgeActive && VideoPlaybackSession.isFor(item.path)) return;
    final engineMs = _player.position.inMilliseconds;
    final stateMs = (state.position * 1000).round();
    if (engineMs > stateMs && engineMs - stateMs <= 10000) {
      _posHook('引擎校正-写UI', writePos: engineMs / 1000.0);
      state = state.copyWith(position: engineMs / 1000.0);
    }
  }

  /// 播放一组歌曲（替换队列）。随机模式下使用一次洗牌，保证一轮内
  /// 每首歌只出现一次，而不是每次切歌都重新抽签。
  ///
  /// [randomizeStart] 用于“播放全部”：随机模式下整组歌曲洗牌后从
  /// 洗牌后的第一首开始。普通点击单曲时保留用户点中的歌曲为第一首，
  /// 再将剩余歌曲洗牌。
  Future<void> playQueue(
    List<QueueItem> items, {
    int startIndex = 0,
    bool randomizeStart = false,
  }) async {
    if (items.isEmpty) return;
    var queue = List<QueueItem>.of(items);
    // 记录本次入队的歌单原始顺序：随机模式下洗牌后会丢失原序，此快照
    // 供切回列表/单曲时还原；未开随机时与 queue 顺序保持一致。
    final original = items.map((q) => q.path).toList();
    var effectiveStartIndex = startIndex.clamp(0, queue.length - 1).toInt();
    if (normalizePlayMode(state.playMode) == 2) {
      if (randomizeStart) {
        _shuffleInPlace(queue);
        effectiveStartIndex = 0;
      } else {
        final selected = queue.removeAt(effectiveStartIndex);
        _shuffleInPlace(queue);
        queue.insert(0, selected);
        effectiveStartIndex = 0;
      }
    }
    state = state.copyWith(queue: queue, queueOriginal: original);
    await _playAt(effectiveStartIndex);
  }

  void _shuffleInPlace<T>(List<T> values) {
    for (var i = values.length - 1; i > 0; i--) {
      final j = _rand.nextInt(i + 1);
      if (i == j) continue;
      final item = values[i];
      values[i] = values[j];
      values[j] = item;
    }
  }

  /// 将歌曲插到当前曲目之后，不打断正在播放的歌曲。
  Future<void> playNext(QueueItem item) async {
    final queue = [...state.queue];
    final insertAt = state.queueIndex < 0 ? queue.length : state.queueIndex + 1;
    queue.insert(insertAt.clamp(0, queue.length).toInt(), item);
    // 原始顺序同步插入：随机模式下切回列表时新增歌曲仍需保留。
    // 以当前曲在原始顺序中的位置定位，避免随机序与原始序下标错位。
    final original = [...state.queueOriginal];
    final currentPath = state.current?.path;
    final currentOrigIndex = currentPath == null
        ? -1
        : original.indexOf(currentPath);
    final origInsertAt = currentOrigIndex < 0
        ? original.length
        : currentOrigIndex + 1;
    original.insert(origInsertAt.clamp(0, original.length).toInt(), item.path);
    state = state.copyWith(queue: queue, queueOriginal: original);
    await _persistSession();
  }

  /// 将歌曲追加到播放队列末尾。
  Future<void> addToQueue(QueueItem item) async {
    final queue = [...state.queue, item];
    final original = [...state.queueOriginal, item.path];
    state = state.copyWith(queue: queue, queueOriginal: original);
    await _persistSession();
  }

  /// 清空播放队列并停止播放。播放模式、倍速、音质、睡眠定时等
  /// 设置项保留，仅重置队列与播放状态。
  Future<void> clearQueue() async {
    if (state.queue.isEmpty && state.current == null) return;
    // 结束临时视频会话，避免视频伴音残留。
    if (VideoPlaybackSession.controller != null) {
      await VideoPlaybackSession.stopForTrackAction();
      await disableVideoMediaBridge();
    }
    _flushPlaybackStats(state);
    // stop() 会发出 playing=false，先抑制自动下一首。
    _manualPause = true;
    // 这里是真正的停止（用户清空队列）：idle 必须按真实含义上报，
    // 通知/媒体会话才会正常移除，不能归一化成「暂停态」残留卡片。
    _idleNormalizationGate.armed = false;
    ++_playRequestId;
    _preparedSourceRequestId = null;
    try {
      await _player.stop();
    } catch (_) {}
    state = PlaybackState(
      playMode: state.playMode,
      playbackSpeed: state.playbackSpeed,
      currentQuality: state.currentQuality,
      sleepTimerEndsAt: state.sleepTimerEndsAt,
    );
    await _persistSession();
    unawaited(_syncDesktopLyrics());
  }

  /// 拖拽调整播放队列顺序。[newIndex] 为移动后的最终下标（ReorderableListView
  /// 的 onReorderItem 已自动换算）。queueIndex 始终指向当前播放的歌曲，
  /// 移动后重新计算其新下标，不打断播放。
  Future<void> moveQueueItem(int oldIndex, int newIndex) async {
    final queue = [...state.queue];
    if (oldIndex < 0 || oldIndex >= queue.length) return;
    final target = newIndex.clamp(0, queue.length - 1).toInt();
    if (oldIndex == target) return;
    final item = queue.removeAt(oldIndex);
    queue.insert(target, item);
    var currentIndex = state.queueIndex;
    if (currentIndex == oldIndex) {
      currentIndex = target;
    } else if (currentIndex >= 0) {
      if (oldIndex < currentIndex && target >= currentIndex) {
        currentIndex -= 1;
      } else if (oldIndex > currentIndex && target <= currentIndex) {
        currentIndex += 1;
      }
    }
    // 原始顺序同步移动，保证切回列表后手动排序结果仍然保留。
    final original = [...state.queueOriginal];
    if (oldIndex < original.length) {
      final origItem = original.removeAt(oldIndex);
      original.insert(target.clamp(0, original.length).toInt(), origItem);
    }
    state = state.copyWith(
      queue: queue,
      queueIndex: currentIndex,
      queueOriginal: original,
    );
    await _persistSession();
  }

  /// 从播放队列中移除一首歌（队列弹窗左滑删除）。移除的是正在播放的
  /// 歌曲时，自动接着播放顶替其位置的歌曲；队列因此被清空时停止播放。
  Future<void> removeQueueItem(int index) async {
    final queue = [...state.queue];
    if (index < 0 || index >= queue.length) return;
    if (queue.length == 1) {
      await clearQueue();
      return;
    }
    final wasCurrent = index == state.queueIndex;
    queue.removeAt(index);
    var currentIndex = state.queueIndex;
    if (wasCurrent) {
      currentIndex = index.clamp(0, queue.length - 1).toInt();
    } else if (index < currentIndex) {
      currentIndex -= 1;
    }
    // 原始顺序同步移除，保持快照与队列长度一致。
    final original = [...state.queueOriginal];
    if (index < original.length) original.removeAt(index);
    state = state.copyWith(
      queue: queue,
      queueIndex: currentIndex,
      current: wasCurrent ? queue[currentIndex] : state.current,
      queueOriginal: original,
    );
    await _persistSession();
    if (wasCurrent) await _playAt(currentIndex);
  }

  /// 一次性残留提示的落盘标记（每个安装只提示一次，用户处理后不再打扰）。
  static const _residualPluginNoticeKey = 'queueResidualPluginNoticeShown';

  /// 移除队列中来自「已停用/已删除插件」的残留歌曲，返回实际移除数量。
  ///
  /// 正在播放的那一首不会被移除（避免清理动作把正在听的歌直接掐断），
  /// 用户可自行处理。清理后同步 [queueOriginal] 快照，保证切回列表顺序时
  /// 不会把这些残留再次带回队列。
  Future<int> removeResidualPluginSongs(Set<String> disabledPluginIds) async {
    if (disabledPluginIds.isEmpty) return 0;
    final queue = [...state.queue];
    if (queue.isEmpty) return 0;
    final current = state.queueIndex >= 0 && state.queueIndex < queue.length
        ? queue[state.queueIndex]
        : null;
    bool isResidual(QueueItem item) {
      final id = item.pluginId?.trim() ?? '';
      if (id.isEmpty || !disabledPluginIds.contains(id)) return false;
      return !identical(item, current);
    }

    final removed = queue.where(isResidual).length;
    if (removed == 0) return 0;
    queue.removeWhere(isResidual);
    // queueOriginal 存的是 path 快照：只保留仍在队列中出现的路径，
    // 否则切回列表顺序时会把这些残留重新带回队列。
    final remainingPaths = queue.map((item) => item.path).toSet();
    final original = state.queueOriginal
        .where(remainingPaths.contains)
        .toList();
    final currentIndex = current == null ? -1 : queue.indexOf(current);
    state = state.copyWith(
      queue: queue,
      queueIndex: currentIndex,
      current: current,
      queueOriginal: original,
    );
    await _persistSession();
    playbackChainLog(
      '[播放链路] 已清理队列中来自已停用插件的残留歌曲 $removed 首 '
      '(plugins=${disabledPluginIds.join(",")} 剩余=${queue.length})',
    );
    return removed;
  }

  /// 启动时检查队列里是否有「插件已停用」导致的残留歌曲，并给出一次性
  /// 清理提示（图一方案④）。
  ///
  /// 只提示一次：命中后在偏好设置里落标记，避免每次冷启动都弹同一条提示。
  /// 用户点击「清理」即从队列移除这些歌（不影响正在播放的那一首）。
  Future<void> _maybeNotifyResidualPluginSongs() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool(_residualPluginNoticeKey) ?? false) return;
      final queue = state.queue;
      if (queue.isEmpty) return;
      final plugins = await _ref.read(enabledMusicPluginsProvider.future);
      final enabledIds = plugins.map((plugin) => plugin.id).toSet();
      final residualIds = <String>{};
      for (final item in queue) {
        final id = item.pluginId?.trim() ?? '';
        if (id.isEmpty || enabledIds.contains(id)) continue;
        // 只有插件歌曲（带 pluginData）才算残留；本地/网络直链不受影响。
        if (item.pluginData == null) continue;
        residualIds.add(id);
      }
      if (residualIds.isEmpty) return;
      final residualCount = queue
          .where(
            (item) =>
                residualIds.contains(item.pluginId?.trim() ?? '') &&
                item.pluginData != null,
          )
          .length;
      if (residualCount == 0) return;
      await preferences.setBool(_residualPluginNoticeKey, true);
      final names = residualIds.map(_residualPluginDisplayName).join('、');
      playbackChainLog(
        '[播放链路] 检测到队列残留歌曲 $residualCount 首，'
        '所属插件已停用: ${residualIds.join(",")}',
      );
      _ref.read(residualPluginQueueNoticeProvider.notifier).state =
          ResidualPluginQueueNotice(
            pluginIds: residualIds,
            pluginNames: names,
            songCount: residualCount,
          );
    } catch (error) {
      // 提示属于附带能力，任何异常都不应影响起播/恢复流程。
      playbackChainLog('[播放链路] 残留歌曲检查失败: $error');
    }
  }

  /// 残留歌曲提示文案里的插件名：优先用已安装记录的显示名。
  String _residualPluginDisplayName(String pluginId) {
    const fallback = {
      'kw': '酷我音乐',
      'kg': '酷狗音乐',
      'tx': 'QQ音乐',
      'wy': '网易云音乐',
      'mg': '咪咕音乐',
    };
    return fallback[pluginId] ?? pluginId;
  }

  /// [startPositionSecs] 非空时从指定进度继续播放（恢复会话后重试起播用）；
  /// 为空表示从头播放，普通切歌/点播行为不变。
  Future<void> _playAt(
    int index, {
    double? startPositionSecs,
    String? qualityOverride,
  }) async {
    if (index < 0 || index >= state.queue.length) return;
    // 曲终切歌（状态机已进入「等切歌/淡入」）之外的所有切歌来源都不该继承
    // 上一曲的淡出增益：用户点播、失败重试、跳尾、恢复会话一律复位。
    if (!_transitionEngine.keepGainForNextTrack) {
      _resetTransitionGain('切歌', applyVolume: false);
    }
    // 重建窗口内不得直接 setAudioSource：[_rebuildingPlayer] 为真时旧实例
    // 正在 dispose、新实例尚未就绪，此刻赋源会在两个实例间交错，既不报错
    // 也不出声。通知栏播放键在久置场景必然撞上这个窗口（释放即发生在点按
    // 之前），所以先记账，重建结束后补执行。
    if (_rebuildingPlayer) {
      _pendingPlayAtIndex = index;
      _pendingPlayAtSecs = startPositionSecs ?? state.position;
      _manualPause = false;
      playbackChainLog(
        '[自愈] 重建进行中，重播请求挂起（index=$index，'
        'position=${_pendingPlayAtSecs.toStringAsFixed(1)}s）',
      );
      return;
    }
    _installMediaSessionBridge();
    // 下面用 _player.stop() 释放旧曲缓冲，会广播 idle（原生 STATE_NONE）。
    // OriginOS 会据此把播控卡片置灰、单击转成拉起应用，用户连点第二次
    // 播放键的机会都没有；起播前把它当作「暂停态」上报，收到真实 ready
    // 后自动复位（见 _publish）。清空队列/停止仍按真实 idle 上报。
    _idleNormalizationGate.armed = true;
    // 重新点播歌曲（包括正在以视频形式播放的 B 站歌曲）时，先结束
    // 临时视频会话并退出媒体桥接。否则视频画面自带的伴音会与新启动
    // 的音频流同时播放，出现两路重复的声音。
    if (VideoPlaybackSession.controller != null) {
      await VideoPlaybackSession.stopForTrackAction();
      await disableVideoMediaBridge();
    }
    final playAtStopwatch = Stopwatch()..start();
    _startupReadyTrace = null;
    final requestId = ++_playRequestId;
    _preparedSourceRequestId = null;
    // 新曲起播：复位音质探测闸门（旧曲的缓冲提前量对新曲无参考价值），
    // 逐档探测必须等新曲真正 ready 且缓冲 ≥3s 后才允许启动。
    QualityProbeGate.instance.reset();
    var item = state.queue[index];
    final associated = await _loadAssociatedReplacement(item.path);
    if (requestId != _playRequestId) return;
    if (associated != null && !associated.autoLocal) {
      // 手动换源/接受提案保存的关联：维持原有行为，直接替换为替代音源。
      final queue = [...state.queue];
      queue[index] = associated.item;
      item = associated.item;
      // 换源后歌曲 path 可能变化：同步原始顺序快照中的路径，避免切回
      // 列表重建队列时该曲因路径失配被追加到末尾。
      final original = [...state.queueOriginal];
      if (index < original.length) original[index] = associated.item.path;
      state = state.copyWith(queue: queue, queueOriginal: original);
    }
    // 音源失败自动回退产生的关联（autoLocal）不在此替换：先按原音源
    // 正常起播，原音源已恢复时自然走回音源；仍失败则由失败处理链
    // （_handlePlaybackFailure → _autoRelinkToLocal）再次回退本地，
    // 且重复回退不会再次弹提示。
    // 关联歌词同时适用于插件歌曲、普通网络歌曲和本地歌曲。
    // 以稳定的歌曲路径（插件 ID + 歌曲 ID）作为键，覆盖搜索结果自带的默认歌词。
    final rememberedLyrics = await _loadRememberedLyrics(item.path);
    if (rememberedLyrics != null && rememberedLyrics.trim().isNotEmpty) {
      item = item.copyWith(lyricsRaw: rememberedLyrics, lyricsAttempted: true);
      final queue = [...state.queue];
      queue[index] = item;
      state = state.copyWith(queue: queue);
    }
    final resumeSecs = max(0.0, startPositionSecs ?? 0.0);
    // 自定义播放区间·跳过头部：起播定位取「续播位置」与「跳过头部秒数」
    // 的较大值——有续播记忆时继续用户上次进度，没有时直接从头部噪音之后
    // 开始；两个值都为 0 时与原有行为完全一致（不产生额外 seek）。
    final skipHead =
        _ref.read(settingsProvider).valueOrNull?.skipHeadSeconds ?? 0.0;
    final startSecs = skipHead > 0 ? max(resumeSecs, skipHead) : resumeSecs;
    // 新曲起播复位尾部跳过标记（单曲循环由 _checkSkipTail 自动复位）。
    _skipTailHandled = false;
    final previous = state;
    _flushPlaybackStats(previous);
    _beginStatsSession(item, initialPositionMs: (startSecs * 1000).round());
    // stop() 会发出 playing=false；切换音源期间先抑制自动下一首，真正
    // 开始新歌曲前再复位，否则手动点开的歌曲播放结束后永远不会循环。
    _manualPause = true;
    final playbackQuality =
        _ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ?? '320k';
    state = state.copyWith(
      queueIndex: index,
      current: item,
      isPlaying: false,
      position: startSecs,
      duration: item.durationMs / 1000.0,
      isLoading: true,
      errorMessage: null,
      // 必须带上本曲音质覆盖：失败策略降档重试时会以 qualityOverride 再次
      // 进入本方法，若这里一律回填全局默认音质，`_handlePlaybackFailure`
      // 就永远看不到「已降到 320k」，同一条“不支持 super 音质”会在
      // 「320k 重试→又被标回 super→再次 320k 重试」之间无限循环（真机
      // 日志实测 110 秒内 253 次失败、200+ 次重建播放器实例）。
      currentQuality: playbackQualityForItem(
        item,
        qualityOverride ?? playbackQuality,
      ),
    );
    // 起播重置 position 流「大幅回跳过滤」的基准：上一曲进度（尤其用户把
    // 进度条拖到后半段后就切歌）会作为过滤基准，把新曲从 0 起播的全部真实
    // 上报当成回跳丢弃，歌词与进度条都停在上曲位置、不回开头。
    _staleStreakPrevMs = -1;
    _staleStreakCount = 0;
    _lastTickPosMs = -1;
    // 媒体会话单曲增量同步：切歌只推当前曲目（标题/艺术家/封面/时长），
    // 不再整表重建媒体会话队列（蓝牙/车机首屏队列仍由 _syncQueueIfNeeded
    // 在队列引用变化时推送）。
    _mediaSessionBridge?.syncMediaItem(item);
    try {
      // 切歌接管：无论手动点播、上下首、失败降档重试还是续播恢复，主播放器
      // 都要重新加载音源，在途交叉过渡必须立即释放（含正在淡入的辅助实例），
      // 否则它会带着上一首的下一曲继续出声，与新主形成双声源。
      _cancelAuxCrossfade('切歌接管');
      final previousSeek = _clockSeekInFlight;
      if (previousSeek != null) {
        try {
          await previousSeek;
        } catch (_) {
          // 旧曲跳转失败不影响下一首的加载。
        }
        if (requestId != _playRequestId) return;
      }
      final stopWatch = Stopwatch()..start();
      await _player.stop();
      if (requestId != _playRequestId) return;
      playbackChainLog(
        '[播放链路] 请求 $requestId 停止旧播放器 ${stopWatch.elapsedMilliseconds}ms',
      );
      _playbackSinceRebuild = Duration.zero;
      // 【P1-1】按次数重建：本次加载计入计数，达阈值先重建实例再照常加载。
      // 用 [_releasePlayerForMemory]（等价 stop→reset→release 后新建空实例）
      // 而不是 [_rebuildPlayer]：后者自带「prepare + 续播」，在 _playAt 流程
      // 中会与本方法接下来的加载重复，反而多一份 source。
      _loadAttemptsSinceRebuild += 1;
      if (_loadAttemptsSinceRebuild >= _loadAttemptsBeforeRebuild &&
          !_rebuildingPlayer) {
        playbackChainLog(
          '[自愈] 加载次数达阈值（$_loadAttemptsSinceRebuild 次），'
          '重建播放器实例回收 native 残留',
        );
        _loadAttemptsSinceRebuild = 0;
        final rebuildWatch = Stopwatch()..start();
        await _releasePlayerForMemory();
        if (requestId != _playRequestId) return;
        playbackChainLog(
          '[播放链路] 请求 $requestId 重建播放器 ${rebuildWatch.elapsedMilliseconds}ms',
        );
      }
      final plugin = await _prepareAudioSource(
        item,
        queueIndex: index,
        // 本曲音质覆盖（手动切音质/播放失败降档重试）：仅对当前歌曲
        // 生效，不写回设置里的默认音质——每次切歌都按默认音质重新解析。
        preferredQualityOverride: qualityOverride,
        requestId: requestId,
      );
      if (requestId != _playRequestId) return;
      _preparedSourceRequestId = requestId;
      _consecutivePlaybackFailures = 0;
      _resetFailureStrategyCounters();
      // 起播总耗时（从 _playAt 入口到音源就绪）：冷启动首播慢时用它区分
      // 是「插件解析慢 / setUrl 慢」还是「前置的关联与歌词读取慢」。
      playbackChainLog(
        '[播放链路] ${item.path} 起播总耗时 '
        '${playAtStopwatch.elapsedMilliseconds}ms（含音源解析+setUrl）',
      );
      // 曲尾淡出过（或曲终事件已到）：新曲音源就绪后交给状态机从静音淡入。
      // 淡入进度按播放位置推进，解析慢、缓冲时它保持静音等待而不是空转，
      // 真正出声那一刻才开始推——因此不存在「进度条在走却没有声音」。
      // 从记录进度续播（startSecs > 0）不属于切歌，不做淡入：随后的定位
      // seek 本就离开过渡语境，先在这里复位，省掉「写 0 再写满」的抖动。
      if (startSecs <= 0 && _transitionEngine.keepGainForNextTrack) {
        _beginTransitionHeadFadeIn(item.path);
      } else if (_transitionEngine.keepGainForNextTrack) {
        _resetTransitionGain('续播定位', applyVolume: false);
      }
      await _writeClockVolume();
      await _applyEffectsSpeedPitch();
      if (requestId != _playRequestId) return;
      // 恢复会话后重试起播：先把播放器定位到记录的进度再起播，否则会从
      // 0 开始，用户感受为“记不住上次播放位置”。普通切歌 resumeSecs 为 0，
      // 但开启自定义播放区间（跳过头部）时 startSecs 会定位到头部之后。
      if (startSecs > 0) {
        await seek(startSecs);
        if (requestId != _playRequestId) return;
      }
      // 最近播放是“开始播放”即记录，与桌面端行为一致。统计写入失败不应
      // 阻断音频播放，因此放到独立异步任务中执行。
      // 注意读 state.current 而非局部变量 item：识曲歌曲的 pluginId 要等
      // _prepareAudioSource 内的回退解析成功后才回写进队列项（见
      // _cacheRecognizedPluginSource），item 仍是起播前的旧值；用旧值记录
      // 会让最近播放快照丢失插件 ID，列表右侧就显示不出插件名标签。
      unawaited(_addToRecentHistory(state.current ?? item));
      _manualPause = false;
      _startupReadyTrace = (requestId: requestId, watch: playAtStopwatch);
      unawaited(_startPlayback(requestId, item.path));
      if (requestId != _playRequestId) return;
      // play() 已成功发起。不要 await：它只会在暂停、停止或播放结束后完成。
      state = state.copyWith(isLoading: false, errorMessage: null);
      if (plugin != null &&
          (!(state.current?.lyricsAttempted ?? false) ||
              (plugin.id == bilibiliProPluginId &&
                  state.current?.lyricsRaw?.trim().isNotEmpty != true))) {
        unawaited(_loadPluginLyrics(index, plugin, item));
      } else if (plugin == null &&
          playbackSourceTypeFor(item) == PlaybackSourceType.localFile &&
          !(state.current?.lyricsAttempted ?? false)) {
        // 本地歌曲没有嵌入歌词时也要完成一次探测，避免详情页一直显示
        // “正在获取歌词”，并让界面可以明确提示用户手动关联歌词。
        unawaited(_loadLocalLyrics(index, item.path));
      }
    } catch (error, stackTrace) {
      if (requestId != _playRequestId) return;
      // 起播失败：清掉为淡入预留的零增益，否则下一次起播会从静音开始。
      _resetTransitionGain('起播失败', applyVolume: false);
      // 真·播放失败必须进日志库（debugPrint 在 release 不可见）：与解析
      // 中间的换档/换源轨迹（INFO）区分，用户导出日志时只看到真错误。
      AppLogStore.instance.add(
        '歌曲播放失败：${_friendlyPlaybackError(error)}',
        level: AppLogLevel.error,
      );
      debugPrint('歌曲播放失败：$error');
      debugPrintStack(stackTrace: stackTrace);
      if (error is _PluginUnavailableException) {
        await _handleUnavailablePlugin(
          item,
          index,
          error,
          requestId: requestId,
        );
        return;
      }
      await _handlePlaybackFailure(
        error,
        requestId: requestId,
        queueIndex: index,
      );
    }
    _schedulePersistSession();
  }

  /// 起播成功后预解析队列中下一首歌曲的播放地址（写入运行时短时
  /// 缓存）。插件 getMusicUrl 网络解析是切歌加载的大头，HyperOS 等
  /// 系统的省电策略可能拖慢网络线程；播放期间的空闲预取让切歌时
  /// 直接命中缓存，仅需 setUrl 连接 CDN。
  Future<void> _prefetchNextSource(int requestId) async {
    // 治无声卡死：回退内存治理 ⑩ 的「后台停止预加载」极端逻辑。后台
    // 切歌（列表/单曲循环自动下一首）若无预取，需临时走完整解析链，
    // 而 HyperOS 等系统的省电策略会显著拖慢后台网络线程，表现为切歌
    // 后长时间无声转圈。预取仅解析下一首音源 URL 写入运行时短时缓存
    // （不下载音频、不解码封面），内存/流量开销极小，改为前后台常开；
    // 播放中的内存治理仍由缓冲收紧 + 定时重建兜底，不受影响。
    final queue = state.queue;
    final nextIndex = state.queueIndex + 1;
    if (nextIndex < 0 || nextIndex >= queue.length) return;
    final item = queue[nextIndex];
    final type = playbackSourceTypeFor(item);
    if (type != PlaybackSourceType.plugin && type != PlaybackSourceType.lx) {
      return;
    }
    final pluginData = item.pluginData;
    final pluginId = item.pluginId?.trim() ?? '';
    if (pluginData == null || pluginData.isEmpty || pluginId.isEmpty) return;
    try {
      final plugins = await _ref.read(enabledMusicPluginsProvider.future);
      if (requestId != _playRequestId ||
          _player.processingState != ProcessingState.ready) return;
      final plugin = plugins
          .where((candidate) => candidate.id == pluginId)
          .firstOrNull;
      if (plugin == null) return;
      final preferredQuality =
          _ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ??
          '320k';
      await _ref
          .read(pluginRuntimeProvider)
          .resolveMediaSource(
            plugin,
            pluginData,
            preferredQuality: preferredQuality,
          );
    } catch (_) {
      // 预取失败静默：切歌时会按原路径重新解析。
    }
  }

  Future<EnabledMusicPlugin?> _prepareAudioSource(
    QueueItem item, {
    required int queueIndex,
    String? preferredQualityOverride,
    int? requestId,
  }) async {
    // 系统媒体会话会独立补齐封面，音频引擎的标签不用等待缩略图生成。
    final mediaItem = _mediaItemForPlayback(item);
    final requestedQuality = preferredQualityOverride?.trim().isNotEmpty == true
        ? preferredQualityOverride!.trim()
        : (_ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ??
              '320k');
    var preferredQuality = playbackQualityForItem(item, requestedQuality);
    switch (playbackSourceTypeFor(item)) {
      case PlaybackSourceType.plugin:
        final pluginData = item.pluginData;
        if (pluginData == null || pluginData.isEmpty) {
          throw Exception('网络歌曲缺少插件元数据，无法重新获取播放地址');
        }
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        final plugin = plugins
            .where((candidate) => candidate.id == item.pluginId)
            .firstOrNull;
        if (plugin == null) {
          final pluginId = item.pluginId?.trim() ?? '';
          final installedName = await loadInstalledMusicPluginName(
            _ref,
            pluginId,
          );
          throw _PluginUnavailableException(
            pluginId,
            installedName ?? _pluginNameFromSnapshot(item) ?? pluginId,
          );
        }
        final originalAudio =
            _usesBilibiliOriginalAudio(item) || isBilibiliPluginSource(plugin);
        if (originalAudio) {
          if (requestId != null && requestId != _playRequestId) return null;
          preferredQuality = bilibiliOriginalAudioQuality;
          state = state.copyWith(currentQuality: preferredQuality);
        }
        final runtime = _ref.read(pluginRuntimeProvider);
        // 空间音频档（dolby/dts/atmos 系）本地解码尝试开关：插件明确降级
        // 320k（当前歌曲不支持空间档）时置否，避免白下载一遍普通有损流。
        var spatialAllowed = !originalAudio;
        // 各阶段计时日志：真机上排查“加载慢”时通过 logcat 观察是插件
        // 解析（getMusicUrl 网络请求）慢还是 setUrl（CDN 连接）慢。
        final resolveStopwatch = Stopwatch()..start();
        late PluginMediaSource source;
        try {
          source = await runtime.resolveMediaSource(
            plugin,
            pluginData,
            preferredQuality: preferredQuality,
          );
        } catch (error) {
          // 默认音质是跨歌曲的，当前歌曲可能并不支持上首歌使用的
          // super/母带档位。若插件明确返回“不支持音质”，自动降到 320k
          // 重试（仅本曲生效并同步 UI，不改全局默认音质），后续歌曲
          // 仍按默认音质尝试，避免默认值被偶发的降档请求永久污染。
          final lower = error.toString().toLowerCase();
          // Baka V2 契约错误码 quality_unavailable 与插件自带文案
          // 「不支持音质」都表示当前档位不可用，进入 320k 降级重试。
          final unsupportedQuality =
              lower.contains('quality_unavailable') ||
              (lower.contains('不支持') && lower.contains('音质'));
          if (originalAudio ||
              !unsupportedQuality ||
              preferredQuality.toLowerCase() == '320k') {
            rethrow;
          }
          source = await runtime.resolveMediaSource(
            plugin,
            pluginData,
            preferredQuality: '320k',
          );
          spatialAllowed = false;
          state = state.copyWith(currentQuality: '320k');
        }
        playbackChainLog(
          '[播放链路] ${item.path} 音源解析 ${resolveStopwatch.elapsedMilliseconds}ms',
        );
        // DNS 预热提前到「拿到直链」这一刻，而不是等 setUrl 内部再发起：
        // CDN 域名首次解析在部分运营商网络上要几百毫秒甚至更久，而
        // setUrl 那条路径里预热与建连是同时起跑（预热结果还没进 netd
        // 缓存，连接已经先做了自己的解析），等于白做。这里发起后，中间
        // 还会经过空间音频探测（整曲下载/本地解码，纯本地有几百毫秒到
        // 数秒）与本地代理登记，等真正 setUrl 时缓存多半已就绪——对
        // 「打开软件后第一首没缓存的歌」这类冷解析尤其明显。
        unawaited(_warmUpPlaybackDns(source.url));
        final setUrlStopwatch = Stopwatch()..start();
        Future<void> submitUrl(PluginMediaSource resolved) => _setPlayerUrl(
          resolved.url,
          // just_audio treats even an empty map as an instruction to route
          // the request through its local Dart proxy.  LX plugins (including
          // 长青) normally return no headers; that proxy performs the TLS
          // request with Dart's HttpClient and some Android networks abort
          // the connection, resulting in a generic `(0) Source error`.
          // Leave headers null when none are required so ExoPlayer opens the
          // URL natively.  Keep the proxy for plugins that really need
          // custom headers (for example Bilibili DASH streams).
          headers: resolved.headers.isEmpty ? null : resolved.headers,
          tag: mediaItem,
          requestId: requestId,
          // QQ QMC 加密流（*.mflac + ekey）：由回环代理边拉边解密。
          ekey: resolved.ekey,
          // B3：该曲后续会被 Rust DSP 接管时，也把播放器改走同一本地
          // 代理，双轨共用一条上游通道，避免接管窗口内两路直连抢带宽。
          shareProxyWithDsp: _dspWanted(item.path),
          // 卡顿修复方案②：以解析出的真实直链作为同源判据。
          dedupKey: resolved.url,
          origin: 'playAt:plugin',
        );
        // 空间音频档（dolby/dts/atmos 系）返回的 AC-4/AV3A/多声道 OGG-
        // Vorbis 编码流（含 QMC 加密流，vsaa 等网关空间档全部带 ekey）
        // Android 播放器解不了：先整曲下载进 Rust 流缓存（加密流经本地
        // 代理解密）并本地解码成 WAV 再播放；探测不是空间格式（dtsx 等
        // 本机无解码器的编码也识别出来回退）或解码链路任何一步失败都
        // 静默回退原直链，保证空间音质「能试」不会变成「必挂」。
        Future<void> submitResolved(PluginMediaSource resolved) async {
          var pending = resolved;
          if (spatialAllowed) {
            final outcome = await _tryPlaySpatialDecoded(
              pending,
              quality: preferredQuality,
              mediaItem: mediaItem,
              requestId: requestId,
            );
            if (outcome == _spatialOutcomePlayed) return;
            // DTS:X（DTS Express LBR）本机没有解码器：原流交给播放器只会
            // 静音，必须换档重解析。320k 是本机一定能出声的档位，降档同时
            // 同步 UI 当前音质（与上面「不支持音质」的降级口径一致）。
            if (outcome == _spatialOutcomeUnsupported &&
                preferredQuality.toLowerCase() != '320k') {
              try {
                pending = await runtime.resolveMediaSource(
                  plugin,
                  pluginData,
                  preferredQuality: '320k',
                  bypassCache: true,
                );
                spatialAllowed = false;
                state = state.copyWith(currentQuality: '320k');
                playbackChainLog('[空间音频] 本机无法解码该空间编码，已降级 320k 播放');
              } catch (error) {
                playbackChainLog('[空间音频] 降档解析失败，回退原流: $error');
              }
            }
          }
          await submitUrl(pending);
        }
        try {
          await submitResolved(source);
        } catch (error) {
          if (requestId != null && requestId != _playRequestId) rethrow;
          // 取流层可播放性校验判定「该档只能给无密钥 QMC 密文」：这不是地址
          // 过期，失效缓存重解析必然复现同一结果（同一首歌同一档位），直接上
          // 抛交给换源，别让用户白等一次完整取流。
          if (error is PluginUnplayableCipherException) rethrow;
          // 短时缓存（预取/切歌回切）的地址可能已过 CDN 时效：失效缓存
          // 并绕过缓存强制重新解析一次，避免把地址过期误判为不可播。
          runtime.invalidateMediaSourceCache(
            plugin,
            pluginData,
            quality: preferredQuality,
          );
          source = await runtime.resolveMediaSource(
            plugin,
            pluginData,
            preferredQuality: preferredQuality,
            bypassCache: true,
          );
          await submitResolved(source);
        }
        // 提交成功：给这条直链记上「已播过」的时刻。回播同一条目时，
        // 运行时据此判断是否已超出复用窗口——播完一整首再点回来，旧地址
        // 多半已过 CDN 时效，会重新解析而不是拿死链去建连空等。
        runtime.markMediaSourceConsumed(
          plugin,
          pluginData,
          quality: preferredQuality,
        );
        playbackChainLog(
          '[播放链路] ${item.path} setUrl ${setUrlStopwatch.elapsedMilliseconds}ms',
        );
        // 歌曲开始准备播放后立即后台探测当前插件支持的音质，结果由运行时
        // 缓存；播放和下载菜单重复打开时直接读取缓存，不再现场等待网络。
        _ref
            .read(pluginRuntimeProvider)
            .preloadQualities(
              plugin,
              pluginData,
              preferredQuality: preferredQuality,
            );
        // 历史队列里的网易系 OST 歌曲可能持久化了空封面（当时接口只返回
        // 数值 picId），播放时现场补拉专辑封面，避免播放页一直无封面。
        if (item.coverUrl?.trim().isNotEmpty != true) {
          unawaited(_backfillPluginCover(queueIndex, item, plugin, pluginData));
        }
        // 已存在用户记忆的歌词时，不要被插件返回的默认歌词覆盖。
        if (source.lyrics.isNotEmpty &&
            state.queue[queueIndex].lyricsRaw?.trim().isEmpty != false) {
          _updateQueueLyrics(queueIndex, source.lyrics);
        }
        return plugin;
      case PlaybackSourceType.lx:
        final rawLx = item.pluginData?['lx'];
        if (rawLx is! Map) {
          throw Exception('识曲结果缺少播放元数据');
        }
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        // 存量洛雪歌曲（修复前持久化，队列项 pluginId 为空）此前会落到
        // 通用回退链按插件管理页顺序解析，同一首歌的音源跟着插件顺序
        // 漂移。改为按音源代号推断归属插件（MusicFree 式来源固定），
        // 推断出的插件解析成功后才固化到队列项与收藏/歌单快照；失败
        // 仍走通用回退链，不会把歌曲锁死在解析不了的插件上。
        var ownedItem = item;
        if (item.pluginId?.trim().isEmpty ?? true) {
          final inferredId = inferRecognizedLxPluginId(
            path: item.path,
            pluginData: item.pluginData,
            lxPlugins: plugins.where((candidate) => candidate.isLx).toList(),
          );
          if (inferredId != null) {
            final inferred = plugins
                .where(
                  (candidate) =>
                      candidate.id == inferredId && candidate.isLx,
                )
                .firstOrNull;
            if (inferred != null) {
              try {
                final media = await _ref
                    .read(pluginRuntimeProvider)
                    .resolveMediaSource(
                      inferred,
                      item.pluginData ?? const <String, dynamic>{},
                      preferredQuality: preferredQuality,
                    )
                    .timeout(const Duration(seconds: 30));
                if (media.url.trim().isNotEmpty) {
                  _cacheRecognizedPluginSource(
                    queueIndex,
                    inferred,
                    item.pluginData ?? const <String, dynamic>{},
                  );
                  ownedItem = state.queue[queueIndex];
                }
              } catch (_) {
                // 推断插件解析失败：保持原样落入通用回退链。
              }
            }
          }
        }
        // 洛雪插件自有歌曲只走洛雪命名空间（见 _resolveOwnedLxSource）。
        final resolveStopwatch = Stopwatch()..start();
        var owned = await _resolveOwnedLxSource(
          ownedItem,
          Map<String, dynamic>.from(rawLx),
          plugins,
          preferredQuality: preferredQuality,
        );
        playbackChainLog(
          '[播放链路] ${item.path} lx 音源解析 ${resolveStopwatch.elapsedMilliseconds}ms',
        );
        if (owned != null) {
          // 同 plugin 分支：直链一拿到就先把 CDN 域名解析塞进系统 DNS
          // 缓存，后面的代理登记与建连才能命中，省掉冷解析的首次查询。
          unawaited(_warmUpPlaybackDns(owned.url));
          final setUrlStopwatch = Stopwatch()..start();
          // 洛雪直链与网盘同病：ExoPlayer 直连部分 CDN（如酷我
          // car-er.kuwo.cn 明文 http）会报 (0) Source error，而 Dart 网络栈
          // 请求同一 URL 正常。统一走本地回环代理转发，播放器只连
          // 127.0.0.1，真实 CDN 请求由 Dart 网络栈发起并流式转发。
          Future<void> submitOwnedUrl(_RecognizedAudioSource resolved) async {
            // QMC 加密流（IKUN/墨澜等聚合源 QQ/酷我加密档）必须把 ekey 交给
            // 代理逐块解密：此前 lx-owned 链漏传 ekey，代理对密文原样转发，
            // 播放器嗅探密文直接 (0) Source error（日志佐证：失败场景
            // 没有「QMC 解密启动」行，而 plugin 链带 ekey 时正常）。
            final ekey = resolved.ekey?.trim() ?? '';
            final proxyUrl = await CloudPlaybackProxy.instance.register(
              resolved.url,
              resolved.headers,
              'lx:${item.path.hashCode}',
              ekey: ekey.isEmpty ? null : ekey,
            );
            await _setPlayerUrl(
              proxyUrl,
              headers: null, // 鉴权头已由代理注入
              tag: mediaItem,
              requestId: requestId,
              dedupKey: resolved.url,
              origin: 'playAt:lx-owned',
            );
          }
          try {
            await submitOwnedUrl(owned);
          } catch (error) {
            if (requestId != null && requestId != _playRequestId) rethrow;
            // 短时缓存的地址可能已过 CDN 时效：绕过缓存重新解析一次。
            final fresh = await _resolveOwnedLxSource(
              item,
              Map<String, dynamic>.from(rawLx),
              plugins,
              preferredQuality: preferredQuality,
              bypassCache: true,
            );
            if (fresh == null) rethrow;
            owned = fresh;
            await submitOwnedUrl(owned);
          }
          // 同 plugin 分支：标记该直链已提交播放，回播超出复用窗口时
          // 运行时重新解析，避免用整首歌之前的旧地址去建连空等。
          final consumedPlugin = owned.plugin;
          if (consumedPlugin != null) {
            _ref
                .read(pluginRuntimeProvider)
                .markMediaSourceConsumed(
                  consumedPlugin,
                  item.pluginData ?? const <String, dynamic>{},
                  quality: preferredQuality,
                );
          }
          playbackChainLog(
            '[播放链路] ${item.path} setUrl ${setUrlStopwatch.elapsedMilliseconds}ms',
          );
          unawaited(() async {
            if (!(state.current?.lyricsAttempted ?? false) ||
                await _shouldRefreshStaleLyrics(queueIndex)) {
              if (requestId != null && requestId != _playRequestId) return;
              await _loadLxLyrics(
                queueIndex,
                item.path,
                Map<String, dynamic>.from(rawLx),
              );
            }
          }());
          if (owned.lyrics.trim().isNotEmpty &&
              state.queue[queueIndex].lyricsRaw?.trim().isEmpty != false) {
            _updateQueueLyrics(queueIndex, owned.lyrics);
          }
          final lxPlugin = owned.plugin;
          if (lxPlugin != null) {
            _ref
                .read(pluginRuntimeProvider)
                .preloadQualities(
                  lxPlugin,
                  item.pluginData ?? const <String, dynamic>{},
                  preferredQuality: preferredQuality,
                );
          }
          return null;
        }
        // 识曲等没有对应洛雪插件的歌曲保持原有回退链：缓存、全插件
        // 标题搜索与洛雪公共解析并行竞速。
        final cached = await _resolveCachedRecognizedPlugin(
          item,
          plugins,
          preferredQuality: preferredQuality,
        );
        final source =
            cached ??
            await _firstRecognizedSource([
              _resolveRecognizedWithPlugins(
                item,
                plugins,
                preferredQuality: preferredQuality,
              ),
              _resolveRecognizedWithLx(
                Map<String, dynamic>.from(rawLx),
                plugins: plugins,
                preferredQuality: preferredQuality,
              ),
            ]).timeout(const Duration(seconds: 30), onTimeout: () => null);
        if (source == null) {
          throw Exception('无法获取识曲结果的播放地址，请确认至少启用了一个可用音乐插件');
        }
        final lxProxyUrl = await CloudPlaybackProxy.instance.register(
          source.url,
          source.headers,
          'lx-recognized:${item.path.hashCode}',
        );
        await _setPlayerUrl(
          lxProxyUrl,
          headers: null, // 鉴权头已由代理注入
          tag: mediaItem,
          requestId: requestId,
          dedupKey: source.url,
          origin: 'playAt:lx-recognized',
        );
        if (!(state.current?.lyricsAttempted ?? false)) {
          unawaited(
            _loadLxLyrics(
              queueIndex,
              item.path,
              Map<String, dynamic>.from(rawLx),
            ),
          );
        }
        if (source.plugin != null && source.pluginData != null) {
          _cacheRecognizedPluginSource(
            queueIndex,
            source.plugin!,
            source.pluginData!,
          );
          if (source.lyrics.trim().isNotEmpty &&
              state.queue[queueIndex].lyricsRaw?.trim().isEmpty != false) {
            _updateQueueLyrics(queueIndex, source.lyrics);
          } else if (!(state.current?.lyricsAttempted ?? false)) {
            unawaited(
              _loadRecognizedPluginLyrics(
                queueIndex,
                item.path,
                source.plugin!,
                source.pluginData!,
              ),
            );
          }
        }
        return null;
      case PlaybackSourceType.networkUrl:
        await _setPlayerUrl(
          item.path,
          tag: mediaItem,
          requestId: requestId,
          // B3：网络直链同样按接管意图决定是否改走本地代理（双轨同源）。
          shareProxyWithDsp: _dspWanted(item.path),
          dedupKey: item.path,
          origin: 'playAt:networkUrl',
        );
        return null;
      case PlaybackSourceType.localFile:
        await _setLocalAudioSource(
          item.path,
          mediaItem,
          cloudInfoJson: item.cloudInfoJson,
          requestId: requestId,
        );
        return null;
    }
  }

  /// 将原生音频源设置操作串行化，并在真正提交前检查请求是否仍然有效。
  /// 这样快速点击上一首/下一首时，旧请求即使晚于新请求完成解析，也不会
  /// 把旧音源重新写回播放器。
  Future<T> _enqueueSourceOperation<T>(Future<T> Function() operation) {
    final result = _sourceOperation.then((_) => operation());
    _sourceOperation = result.then<void>(
      (_) {},
      onError: (error, stackTrace) {},
    );
    return result;
  }

  /// 播放地址 Java 层 DNS 预热：解析结果写入系统 netd 缓存（与
  /// ExoPlayer 共享同一缓存）。实测部分厂商 ROM 上 CDN 域名冷解析
  /// 可达数秒（如 tx 音源 isure 节点 setUrl 8 秒），预热后 setUrl 的
  /// 连接阶段直接命中缓存。回传的耗时与地址同时写入日志，用于诊断
  /// 慢连接根因（DNS 慢 / 连接慢 / 代理慢）。
  Future<void> _warmUpPlaybackDns(String url) async {
    if (!Platform.isAndroid) return;
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (uri == null || !uri.hasScheme || host.isEmpty) return;
    // 同一域名 30 秒内只查一次：直链拿到时会先预热一遍，`_setPlayerUrl`
    // 内部还会再预热一遍，没有这层去重等于同一域名连查两次（第二次纯
    // MethodChannel 往返开销）。TTL 取 30 秒，足以覆盖「解析 → setUrl」
    // 这段间隔，又不会让长时间播放后的 CDN 轮换一直沿用旧结果。
    final now = DateTime.now();
    final lastAt = _dnsWarmupAt[host];
    if (lastAt != null && now.difference(lastAt) < _dnsWarmupTtl) return;
    if (_dnsWarmupAt.length >= 32) {
      // 单纯控制表大小：先清掉已过期的历史域名，再记录新域名，不清空
      // 整表（清空会让正在播的域名下首歌又重查一遍）。
      _dnsWarmupAt.removeWhere(
        (key, at) => now.difference(at) >= _dnsWarmupTtl,
      );
    }
    _dnsWarmupAt[host] = now;
    try {
      final result = await const MethodChannel(
        'com.xymusic.mobile/dns_lookup',
      ).invokeMethod<Map<dynamic, dynamic>>('lookup', {
        'host': host,
      }).timeout(const Duration(seconds: 4));
      playbackChainLog(
        '[播放链路] DNS预热 $host ${result?['elapsedMs']}ms '
        '${result?['error'] ?? result?['addresses']}',
      );
    } catch (_) {
      // 预热失败（超时/无服务）不阻塞播放链路。
    }
  }

  /// 已预热过的域名 → 最近一次预热时间，见 [_warmUpPlaybackDns]。
  final Map<String, DateTime> _dnsWarmupAt = {};
  static const Duration _dnsWarmupTtl = Duration(seconds: 30);


  Future<void> _setPlayerUrl(
    String url, {
    Map<String, String>? headers,
    Object? tag,
    int? requestId,
    String? ekey,
    bool shareProxyWithDsp = false,
    String? dedupKey,
    String origin = 'unknown',
  }) async {
    await _enqueueSourceOperation(() async {
      if (requestId != null && requestId != _playRequestId) return;
      // 卡顿修复方案②：播放中重复 setUrl 去重。
      //
      // 同一首歌在「引擎仍在推进」时被重复提交同一音源，会把已经建好
      // 的缓冲整体丢弃、从头重新拉流，是真机上「播放中突发重缓冲」的
      // 直接触发点。此处同源 + 在播时直接跳过；进度由引擎自然保留，
      // 若上层预期位置与引擎位置有明显偏差则用 seek 补齐。
      if (dedupKey != null && _shouldSkipDuplicateSetUrl(dedupKey, tag)) {
        return;
      }
      Completer<int>? startupRejection;
      // DSP 源记录：在线直链交给 Rust 流缓存直读（与 ExoPlayer 各自
      // 连接 CDN）。与 setUrl 同在串行队列内，切歌时不会记录到旧曲 URL。
      if (url.startsWith('http')) {
        final dspHost = Uri.tryParse(url)?.host ?? '';
        final dspViaProxy = dspHost == '127.0.0.1' || dspHost == 'localhost';
        // DNS 预热必须在登记代理前做：登记后 URL 变 127.0.0.1，真实
        // CDN 域名就丢了。预热失败不阻塞播放链路。
        if (!dspViaProxy) {
          unawaited(_warmUpPlaybackDns(url));
        }
        // QMC 加密流（*.mflac）不能交给 Rust DSP 直读（读回的是密文），
        // DSP 记录置空走纯播放器链路。
        if (ekey != null) {
          _dspStreamUrl = null;
          _dspStreamHeaders = null;
          _dspLocalPath = null;
        } else {
          _dspStreamUrl = url;
          _dspStreamHeaders = headers;
          _dspLocalPath = null;
        }
        if (requestId != null && requestId != _playRequestId) return;
        // 无头直链统一改走本地回环代理：ExoPlayer 直连部分 CDN 会因
        // 撒谎 Content-Type / TLS 兼容性报 (0) Source error（QQ L1
        // 直链 fLaC 内容带 audio/x-ogg，真机日志证实此前走无头直连
        // 从未经过代理的 CT 改写），代理转发时改写 Content-Type 且
        // 路径携带真实扩展名，播放器按扩展名选提取器。QMC 加密流
        // （ekey 非空）必须走代理边拉边解密——即使插件带 headers，
        // 加密流直连也必然失败。登记失败则回退原直连行为，不阻塞
        // 播放。无 ekey 的有头直连保持原行为。
        if ((headers == null || ekey != null || shareProxyWithDsp) &&
            !dspViaProxy) {
          try {
            startupRejection = Completer<int>();
            url = await CloudPlaybackProxy.instance.register(
              url,
              headers ?? const <String, String>{},
              'setUrl',
              ekey: ekey,
              onStartupRejected: (status) => startupRejection?.complete(status),
            );
            // 鉴权头已交由代理注入，直连重试不需要再带。
            headers = null;
          } catch (e) {
            startupRejection = null;
            playbackChainLog('[播放链路] 代理登记失败，回退直连: $e');
          }
        }
        final host = Uri.tryParse(url)?.host ?? '';
        final viaProxy = host == '127.0.0.1' || host == 'localhost';
        // 5569：QMC 加密流（ekey 非空）此前把 DSP 源置空——Rust 直读
        // .mflac 只能拿到密文。但加密流走本地回环代理时，代理已边拉
        // 边解密转发明文，Rust 流缓存直读本机代理 URL 拿到的就是明文，
        // 与 ExoPlayer 同源。登记成功即回填 DSP 源，anime 音效在
        // QMC 加密歌上恢复生效。
        if (ekey != null && viaProxy) {
          _dspStreamUrl = url;
          _dspStreamHeaders = const <String, String>{};
          playbackChainLog('[DSP] QMC加密流经本地代理解密，纳入接管');
        }
        // B3：双轨（ExoPlayer + Rust 流缓存）统一复用同一本地代理通道。
        //
        // 此前无 ekey 的插件直链两边各自连一次 CDN：接管窗口内两条链路
        // 抢同一出口带宽，弱网/荣耀等调度偏保守的机型上直接表现为
        // 「接管后断续」或建流 seek 超时。登记代理后两条链路都指向
        // 127.0.0.1，由代理侧统一向上游取流，DSP 源同步改写成代理 URL
        // （头由代理注入），语义与此前 QMC 分支一致。
        if (viaProxy && ekey == null && shareProxyWithDsp) {
          _dspStreamUrl = url;
          _dspStreamHeaders = const <String, String>{};
          playbackChainLog('[DSP] 接管流与播放器共用本地代理通道（双轨同源）');
        }
        playbackChainLog(
          '[播放链路] setUrl 开始 ${viaProxy ? '本地代理通道' : host} '
          '(${headers == null ? (viaProxy ? '头由代理注入' : '无头直连') : '直连 ${headers?.length ?? 0} 头'})'
          '${ekey != null ? ' QMC加密' : ''} 触发者=$origin'
          '${dedupKey != null ? ' 源键=${_shortDedupKey(dedupKey)}' : ''}',
        );
      }
      // setUrl 加超时保护：部分机型上 ExoPlayer 加载特定 URL 可能卡死
      // （既不抛错也不完成），导致 isLoading 永久为 true。超过 15 秒
      // 主动放弃并抛出超时，交由上层错误处理链路统一兜底。
      final setUrlWatch = Stopwatch()..start();
      try {
        final load = _player.setUrl(url, headers: headers, tag: tag);
        final rejection = startupRejection;
        await (rejection == null
                ? load
                : Future.any<Duration?>([
                    load,
                    rejection.future.then<Duration?>((status) {
                      playbackChainLog(
                        '[播放链路] 上游拒绝 HTTP $status，提前结束起播加载 '
                        '${setUrlWatch.elapsedMilliseconds}ms 触发者=$origin',
                      );
                      throw HttpException('音源直链被拒绝（HTTP $status）');
                    }),
                  ]))
            .timeout(const Duration(seconds: 15));
        // 记录本次真正生效的音源键与触发者：同源重复提交据此去重，
        // 日志里也能一眼看出「谁在反复重放」。
        if (dedupKey != null && tag is MediaItem) {
          _lastAppliedSourceKey = '$dedupKey|${tag.id}';
          _lastAppliedSourceAtMs = DateTime.now().millisecondsSinceEpoch;
        }
        playbackChainLog(
          '[播放链路] setUrl 完成 ${setUrlWatch.elapsedMilliseconds}ms '
          '触发者=$origin'
          '${dedupKey != null ? ' 源键=${_shortDedupKey(dedupKey)}' : ''}',
        );
      } on TimeoutException {
        playbackChainLog(
          '[播放链路] setUrl 超时 15s，主动中断并上报错误 触发者=$origin',
        );
        rethrow;
      } finally {
        startupRejection = null;
      }
    });
  }

  /// 上一次真正提交给引擎的音源键（`源键|mediaItemId`），用于方案②去重。
  String? _lastAppliedSourceKey;
  int _lastAppliedSourceAtMs = 0;

  /// 日志里只打源键尾部：完整直链可能带鉴权参数，不宜落盘。
  static String _shortDedupKey(String key) =>
      key.length <= 48 ? key : '…${key.substring(key.length - 48)}';

  /// 判断本次 setUrl 是否属于「播放中重复提交同一音源」（卡顿修复方案②）。
  ///
  /// 命中即跳过：引擎仍在推进时重建数据源会把已建好的缓冲整体丢弃，
  /// 表现为播放中毫无征兆地重新缓冲。同源且引擎未推进（idle/completed、
  /// 位置为 0）时不跳过，保证真正的重新起播仍然生效。
  bool _shouldSkipDuplicateSetUrl(String dedupKey, Object? tag) {
    if (tag is! MediaItem) return false;
    final key = '$dedupKey|${tag.id}';
    if (_lastAppliedSourceKey != key) return false;
    final processingState = _player.processingState;
    if (processingState == ProcessingState.idle ||
        processingState == ProcessingState.completed) {
      return false;
    }
    final enginePosMs = _player.position.inMilliseconds;
    if (!_player.playing && enginePosMs < 1000) return false;
    // 进度兜底：跳过 setUrl 时进度本应自然连续，但上层（重试路径）
    // 可能期望从某个已知位置续播；偏差明显时用 seek 补齐，避免
    // 「跳过重放」被误读成「从头重播」。
    // state.position 为秒（double），换算成毫秒再与引擎位置比较。
    final expectedMs = (state.position * 1000).round();
    final driftMs = expectedMs - enginePosMs;
    if (driftMs.abs() > 1500) {
      unawaited(() async {
        try {
          await _player.seek(Duration(milliseconds: expectedMs));
          playbackChainLog(
            '[播放链路] 跳过重复 setUrl 后 seek 对齐进度 '
            '${enginePosMs}ms→${expectedMs}ms',
          );
        } catch (_) {
          // 对齐失败不影响播放：引擎位置本来就是连续的。
        }
      }());
    }
    playbackChainLog(
      '[播放链路] 跳过重复 setUrl（同源在播）源键=${_shortDedupKey(dedupKey)} '
      'tag=${tag.id} pos=${enginePosMs}ms state=$processingState '
      '距上次提交=${DateTime.now().millisecondsSinceEpoch - _lastAppliedSourceAtMs}ms',
    );
    return true;
  }

  String? _pluginNameFromSnapshot(QueueItem item) {
    final data = item.pluginData;
    if (data == null) return null;
    for (final key in const [
      'pluginName',
      'platform',
      'sourceName',
      'source',
    ]) {
      final value = data[key]?.toString().trim() ?? '';
      if (value.isNotEmpty && value.length <= 80) return value;
    }
    return null;
  }

  Future<void> _handleUnavailablePlugin(
    QueueItem item,
    int queueIndex,
    _PluginUnavailableException error, {
    required int requestId,
  }) async {
    final localReplacement = await _findLocalReplacement(item);
    if (requestId != _playRequestId) return;
    if (localReplacement != null) {
      _publishRelinkProposal(
        queueIndex: queueIndex,
        original: item,
        originalPluginName: error.pluginName,
        replacement: localReplacement,
        replacementSourceName: '本地音乐',
        isLocal: true,
      );
      return;
    }

    final pluginReplacement = await _findPluginReplacement(item);
    if (requestId != _playRequestId) return;
    if (pluginReplacement != null) {
      _publishRelinkProposal(
        queueIndex: queueIndex,
        original: item,
        originalPluginName: error.pluginName,
        replacement: pluginReplacement.item,
        replacementSourceName: pluginReplacement.pluginName,
        isLocal: false,
      );
      return;
    }

    final message = '该歌曲所属“${error.pluginName}”插件无法使用，无法找到代替音源';
    state = state.copyWith(
      isPlaying: false,
      isLoading: false,
      errorMessage: message,
    );
    _publishNotice(message);
    _schedulePersistSession();
  }

  void _publishRelinkProposal({
    required int queueIndex,
    required QueueItem original,
    required String originalPluginName,
    required QueueItem replacement,
    required String replacementSourceName,
    required bool isLocal,
  }) {
    state = state.copyWith(
      isPlaying: false,
      isLoading: false,
      errorMessage: null,
    );
    _ref
        .read(playbackRelinkProposalProvider.notifier)
        .state = PlaybackRelinkProposal(
      id: ++_relinkProposalId,
      queueIndex: queueIndex,
      originalPath: original.path,
      originalPluginName: originalPluginName,
      replacement: replacement,
      replacementSourceName: replacementSourceName,
      isLocal: isLocal,
    );
  }

  void _publishNotice(String message, {bool success = false}) {
    _ref.read(playbackNoticeEventProvider.notifier).state = PlaybackNoticeEvent(
      ++_noticeId,
      message,
      success: success,
    );
  }

  Future<void> acceptRelinkProposal(PlaybackRelinkProposal proposal) async {
    final pending = _ref.read(playbackRelinkProposalProvider);
    if (pending?.id != proposal.id) return;
    _ref.read(playbackRelinkProposalProvider.notifier).state = null;
    final index = proposal.queueIndex;
    if (index < 0 || index >= state.queue.length) return;
    final currentAtIndex = state.queue[index];
    if (currentAtIndex.path != proposal.originalPath) return;

    await _saveAssociatedReplacement(
      proposal.originalPath,
      proposal.replacement,
      original: currentAtIndex,
    );
    final queue = [...state.queue];
    queue[index] = proposal.replacement;
    state = state.copyWith(
      queue: queue,
      current: index == state.queueIndex ? proposal.replacement : state.current,
      duration: index == state.queueIndex
          ? proposal.replacement.durationMs / 1000.0
          : state.duration,
      errorMessage: null,
    );
    _schedulePersistSession();
    await _playAt(index);
  }

  /// 手动换源：把队列中 path 为 [originalPath] 的歌曲替换为 [replacement]
  /// （其他插件的搜索结果），持久保存关联并立即重新播放。返回是否找到
  /// 对应队列项。
  Future<bool> switchSource(
    String originalPath,
    QueueItem replacement,
  ) async {
    final index = state.queue.indexWhere((item) => item.path == originalPath);
    if (index < 0) return false;
    await _saveAssociatedReplacement(
      originalPath,
      replacement,
      original: state.queue[index],
    );
    final queue = [...state.queue];
    queue[index] = replacement;
    state = state.copyWith(
      queue: queue,
      current: index == state.queueIndex ? replacement : state.current,
      duration: index == state.queueIndex
          ? replacement.durationMs / 1000.0
          : state.duration,
      errorMessage: null,
    );
    _schedulePersistSession();
    if (index == state.queueIndex) {
      await _playAt(index);
    }
    return true;
  }

  /// 无网络/在线音源失败时直接切换到本地替代并续播，不弹提案询问：
  /// 替换会像手动接受提案一样持久保存关联（带 autoLocal 标记），下次
  /// 播放同一首时先重试原音源，仍失败才再次回退本地，且回退提示只弹
  /// 第一次。
  Future<void> _autoRelinkToLocal({
    required int queueIndex,
    required QueueItem original,
    required QueueItem replacement,
  }) async {
    if (queueIndex < 0 || queueIndex >= state.queue.length) return;
    if (state.queue[queueIndex].path != original.path) return;
    // 替换项与原始项是同一路径（自己替换自己）时毫无意义，且会形成
    // 「播放失败→替换成自己→再播放失败」的死循环，必须直接拒绝。
    if (replacement.path.trim() == original.path.trim()) return;
    // 连续自动替换达到上限：本地文件同样播不了，继续替换只会在同名文件
    // 之间来回打转，交给后续失败策略（重试/换源/下一首/暂停）处理。
    if (_autoRelinkAttempts >= _maxAutoRelinkAttempts) return;
    _autoRelinkAttempts += 1;

    // 该首歌此前已自动回退过（关联已带 autoLocal 标记）：回退提示只弹
    // 第一次，后续回退保持安静，避免反复打扰。
    final previous = await _loadAssociatedReplacement(original.path);
    final isRepeatAutoFallback = previous?.autoLocal == true;
    await _saveAssociatedReplacement(
      original.path,
      replacement,
      original: original,
      autoLocal: true,
    );
    final queue = [...state.queue];
    queue[queueIndex] = replacement;
    state = state.copyWith(
      queue: queue,
      current: queueIndex == state.queueIndex
          ? replacement
          : state.current,
      duration: queueIndex == state.queueIndex
          ? replacement.durationMs / 1000.0
          : state.duration,
      errorMessage: null,
    );
    _schedulePersistSession();
    if (!isRepeatAutoFallback) {
      _publishNotice('在线音源不可用，已自动切换为本地文件播放');
    }
    await _playAt(queueIndex);
  }

  void dismissRelinkProposal(PlaybackRelinkProposal proposal) {
    final pending = _ref.read(playbackRelinkProposalProvider);
    if (pending?.id != proposal.id) return;
    _ref.read(playbackRelinkProposalProvider.notifier).state = null;
    state = state.copyWith(
      isPlaying: false,
      isLoading: false,
      errorMessage: '歌曲所属插件“${proposal.originalPluginName}”无法使用',
    );
  }

  Future<QueueItem?> _findLocalReplacement(QueueItem original) async {
    final candidates = <({QueueItem item, bool downloaded})>[];
    final originalPath = original.path.trim();
    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      final raw = await searchLibrarySongs(
        dbPath: dbPath,
        query: original.title.trim(),
        limit: BigInt.from(80),
      );
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final value in decoded.whereType<Map>()) {
          final item = _queueItemFromLibraryJson(
            Map<String, dynamic>.from(value),
          );
          // 排除失败项自身：本地文件播放失败时按标题搜索会命中它自己，
          // 若把它当作「替代音源」返回，就会自己替换自己形成死循环。
          if (item == null ||
              item.path.trim() == originalPath ||
              !_sameReplacementTitle(original.title, item.title)) {
            continue;
          }
          if (await _localItemExists(item)) {
            candidates.add((item: item, downloaded: false));
          }
        }
      }
    } catch (_) {
      // 本地库不可用时仍继续检查下载记录和下载目录。
    }

    try {
      final snapshots = await loadDownloadedSongSnapshots();
      for (final snapshot in snapshots) {
        if (snapshot.path.trim() == originalPath ||
            !_sameReplacementTitle(original.title, snapshot.title) ||
            !await File(normalizeLocalAudioPath(snapshot.path)).exists()) {
          continue;
        }
        candidates.add((
          item: QueueItem(
            path: snapshot.path,
            title: snapshot.title,
            artist: snapshot.artist,
            album: snapshot.album,
            durationMs: snapshot.durationMs,
            coverUrl: snapshot.coverUrl,
            lyricsRaw: snapshot.lyricsRaw,
            lyricsAttempted: snapshot.lyricsRaw?.trim().isNotEmpty == true,
          ),
          downloaded: true,
        ));
      }
    } catch (_) {}

    if (candidates.isEmpty) {
      final legacy = await _findLegacyDownloadedReplacement(original);
      if (legacy != null) candidates.add((item: legacy, downloaded: true));
    }
    if (candidates.isEmpty) return null;

    candidates.sort(
      (left, right) =>
          _localReplacementScore(
            original,
            right.item,
            downloaded: right.downloaded,
          ).compareTo(
            _localReplacementScore(
              original,
              left.item,
              downloaded: left.downloaded,
            ),
          ),
    );
    var selected = candidates.first.item;
    if (selected.lyricsRaw?.trim().isNotEmpty != true) {
      try {
        final dbPath = await _ref.read(dbPathProvider.future);
        final lyrics = await getSongLyrics(dbPath: dbPath, path: selected.path);
        if (lyrics.trim().isNotEmpty) {
          selected = selected.copyWith(
            lyricsRaw: lyrics,
            lyricsAttempted: true,
          );
        }
      } catch (_) {}
    }
    return selected;
  }

  /// 深链分享播放等场景的公开入口：按标题/歌手/时长在启用的插件中
  /// 搜索可用音源并解析出可播放的 QueueItem（复用重连的匹配逻辑）。
  Future<({QueueItem item, String pluginName})?> findOnlineReplacement(
    QueueItem original,
  ) =>
      _findPluginReplacement(original);

  Future<({QueueItem item, String pluginName})?> _findPluginReplacement(
    QueueItem original, {
    Set<String> excludePluginIds = const {},
  }) async {
    if (original.title.trim().isEmpty ||
        original.artist.trim().isEmpty ||
        original.durationMs <= 0) {
      return null;
    }
    final plugins = await _ref.read(enabledMusicPluginsProvider.future);
    final candidates = [
      for (final plugin in plugins)
        if (!excludePluginIds.contains(plugin.id)) plugin,
    ];
    if (candidates.isEmpty) return null;
    final runtime = _ref.read(pluginRuntimeProvider);
    final batches = await Future.wait(
      candidates.map((plugin) async {
        try {
          final songs = await runtime
              .search(plugin, original.title.trim())
              .timeout(const Duration(seconds: 15));
          return _RecognizedSearchBatch(plugin, songs);
        } catch (_) {
          return _RecognizedSearchBatch(plugin, const []);
        }
      }),
    );
    final matches = <({EnabledMusicPlugin plugin, PluginSearchSong song})>[];
    for (final batch in batches) {
      for (final song in batch.songs) {
        if (isStrictReplacementMatch(
          title: original.title,
          artist: original.artist,
          durationMs: original.durationMs,
          candidateTitle: song.title,
          candidateArtist: song.artist,
          candidateDurationMs: song.durationMs,
        )) {
          matches.add((plugin: batch.plugin, song: song));
        }
      }
    }
    matches.sort((left, right) {
      final duration = (original.durationMs - left.song.durationMs)
          .abs()
          .compareTo((original.durationMs - right.song.durationMs).abs());
      return duration != 0
          ? duration
          : left.plugin.name.compareTo(right.plugin.name);
    });
    final quality =
        _ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ?? '320k';
    for (final match in matches.take(10)) {
      try {
        final media = await runtime
            .resolveMediaSource(
              match.plugin,
              match.song.rawData,
              preferredQuality: quality,
            )
            .timeout(const Duration(seconds: 20));
        if (media.url.trim().isEmpty) continue;
        final cover = match.song.coverUrl.trim().isNotEmpty
            ? match.song.coverUrl.trim()
            : extractPluginCoverUrl(match.song.rawData);
        return (
          item: QueueItem(
            path:
                'plugin://${Uri.encodeComponent(match.plugin.id)}/'
                '${Uri.encodeComponent(match.song.id)}',
            title: match.song.title,
            artist: match.song.artist,
            album: match.song.album,
            durationMs: match.song.durationMs,
            pluginId: match.plugin.id,
            pluginData: match.song.rawData,
            coverUrl: cover.isEmpty ? null : cover,
            lyricsRaw: media.lyrics.trim().isEmpty ? null : media.lyrics,
            lyricsAttempted: media.lyrics.trim().isNotEmpty,
          ),
          pluginName: match.plugin.name,
        );
      } catch (_) {
        // 搜索命中但无法解析播放地址时继续尝试其它插件。
      }
    }
    return null;
  }

  bool _sameReplacementTitle(String left, String right) =>
      _normalizeReplacementText(left).isNotEmpty &&
      _normalizeReplacementText(left) == _normalizeReplacementText(right);

  int _localReplacementScore(
    QueueItem original,
    QueueItem candidate, {
    required bool downloaded,
  }) {
    var score = downloaded ? 400 : 300;
    if (_normalizeReplacementText(original.artist) ==
        _normalizeReplacementText(candidate.artist)) {
      score += 100;
    }
    if (original.durationMs > 0 && candidate.durationMs > 0) {
      final difference = (original.durationMs - candidate.durationMs).abs();
      if (difference <= 2000) {
        score += 80;
      } else if (difference <= 5000) {
        score += 40;
      }
    }
    return score;
  }

  QueueItem? _queueItemFromLibraryJson(Map<String, dynamic> json) {
    final path = json['path']?.toString().trim() ?? '';
    if (path.isEmpty) return null;
    final cover = json['cover_url']?.toString().trim().isNotEmpty == true
        ? json['cover_url'].toString().trim()
        : json['cover_thumb_path']?.toString().trim() ?? '';
    return QueueItem(
      path: path,
      title: _restoredTitle(json, path),
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      durationMs: ((json['duration'] as num?)?.toInt() ?? 0) * 1000,
      coverUrl: cover.isEmpty ? null : cover,
    );
  }

  Future<bool> _localItemExists(QueueItem item) async {
    if (item.path.startsWith('content://')) return true;
    return File(normalizeLocalAudioPath(item.path)).exists();
  }

  Future<QueueItem?> _findLegacyDownloadedReplacement(
    QueueItem original,
  ) async {
    try {
      final settings = _ref.read(settingsProvider).valueOrNull;
      final directoryPath = await resolveMusicDownloadDirectory(settings);
      final directory = Directory(directoryPath);
      if (!await directory.exists()) return null;
      final normalizedTitle = _normalizeReplacementText(original.title);
      final paths = <String>[];
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File || paths.length >= 30) continue;
        final extension = p.extension(entity.path).toLowerCase();
        if (!const {
          '.flac',
          '.mp3',
          '.wav',
          '.aac',
          '.m4a',
          '.ogg',
          '.opus',
          '.aiff',
        }.contains(extension)) {
          continue;
        }
        if (_normalizeReplacementText(
          p.basenameWithoutExtension(entity.path),
        ).contains(normalizedTitle)) {
          paths.add(entity.path);
        }
      }
      if (paths.isEmpty) return null;
      final parsed = jsonDecode(
        await parseAudioFiles(pathsJson: jsonEncode(paths)),
      );
      if (parsed is! List) return null;
      final candidates = parsed
          .whereType<Map>()
          .map(
            (value) =>
                _queueItemFromLibraryJson(Map<String, dynamic>.from(value)),
          )
          .whereType<QueueItem>()
          .where((item) => _sameReplacementTitle(original.title, item.title))
          .toList();
      if (candidates.isEmpty) return null;
      candidates.sort(
        (a, b) => _localReplacementScore(
          original,
          b,
          downloaded: true,
        ).compareTo(_localReplacementScore(original, a, downloaded: true)),
      );
      return candidates.first;
    } catch (_) {
      return null;
    }
  }

  /// 读取原音源 [originalPath] 的持久化关联。返回的 autoLocal 表示该
  /// 关联是「音源失败自动回退本地」产生的：重新播放同一首时应优先重试
  /// 原音源，而非永久绑定本地文件。
  Future<({QueueItem item, bool autoLocal})?> _loadAssociatedReplacement(
    String originalPath,
  ) async {
    // 空路径不作为关联键：否则所有空路径歌曲会共用同一条替换记录，
    // 表现为「点任何歌都用同一个替代音源」。
    final key = originalPath.trim();
    if (key.isEmpty) return null;
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_playbackSourceAssociationsKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded[key] is! Map) return null;
      final entry = Map<String, dynamic>.from(decoded[key] as Map);
      final item = _queueItemFromAssociation(entry);
      if (item == null) return null;
      return (item: item, autoLocal: entry['autoLocal'] == true);
    } catch (_) {
      return null;
    }
  }

  /// 读取音源失败自动回退时保存的本地替代项，文件仍存在才返回。
  /// 手动换源产生的关联（autoLocal 为假）不是本地回退，不参与复用。
  Future<QueueItem?> _loadAutoLocalReplacement(String originalPath) async {
    final associated = await _loadAssociatedReplacement(originalPath);
    if (associated == null || !associated.autoLocal) return null;
    if (playbackSourceTypeFor(associated.item) != PlaybackSourceType.localFile) {
      return null;
    }
    if (!await _localItemExists(associated.item)) return null;
    return associated.item;
  }

  Future<void> _saveAssociatedReplacement(
    String originalPath,
    QueueItem replacement, {
    QueueItem? original,
    bool autoLocal = false,
  }) async {
    final key = originalPath.trim();
    if (key.isEmpty) return;
    final preferences = await SharedPreferences.getInstance();
    final associations = <String, dynamic>{};
    try {
      final raw = preferences.getString(_playbackSourceAssociationsKey);
      final decoded = raw == null ? null : jsonDecode(raw);
      if (decoded is Map) {
        associations.addAll(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    final entry = _queueItemToAssociation(replacement);
    // 记录换源前的原始音源，供「还原」功能恢复。
    if (original != null) {
      entry['original'] = _queueItemToAssociation(original);
    }
    // 标记为「音源失败自动回退本地」的关联：重新播放同一首时优先重试
    // 原音源，恢复可用即走回音源；仍失败才再次回退本地（提示只弹首次）。
    if (autoLocal) {
      entry['autoLocal'] = true;
    }
    associations[key] = entry;
    await preferences.setString(
      _playbackSourceAssociationsKey,
      jsonEncode(associations, toEncodable: (value) => value.toString()),
    );
  }

  /// 在持久化关联中查找替代音源 path 为 [replacementPath] 的记录，
  /// 返回（原始音源 path, 关联条目）。
  Future<(String, Map<String, dynamic>)?> _findReplacementEntry(
    String replacementPath,
  ) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_playbackSourceAssociationsKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value is Map && value['path']?.toString() == replacementPath) {
          return (entry.key.toString(), Map<String, dynamic>.from(value));
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _removeAssociatedReplacement(String originalPath) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_playbackSourceAssociationsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded[originalPath] == null) return;
      final associations = Map<String, dynamic>.from(decoded);
      associations.remove(originalPath);
      await preferences.setString(
        _playbackSourceAssociationsKey,
        jsonEncode(associations, toEncodable: (value) => value.toString()),
      );
    } catch (_) {}
  }

  /// 当前歌曲是否为换源后的替代音源且保存了可还原的原始音源，
  /// 用于决定播放页更多菜单是否展示「还原」入口。
  Future<bool> hasSwitchedSource(String currentPath) async {
    final matched = await _findReplacementEntry(currentPath);
    return matched?.$2['original'] is Map;
  }

  /// 还原换源：把队列中 path 为 [currentPath]（换源后的替代音源）的歌曲
  /// 恢复为换源前的原始音源，并删除持久化关联（之后按原音源播放不再
  /// 自动换回替代音源）。返回是否成功还原。
  Future<bool> restoreSource(String currentPath) async {
    final matched = await _findReplacementEntry(currentPath);
    if (matched == null) return false;
    final (originalPath, entry) = matched;
    final originalJson = entry['original'];
    if (originalJson is! Map) return false;
    final original = _queueItemFromAssociation(
      Map<String, dynamic>.from(originalJson),
    );
    if (original == null) return false;
    await _removeAssociatedReplacement(originalPath);
    final index = state.queue.indexWhere((item) => item.path == currentPath);
    if (index >= 0) {
      final queue = [...state.queue];
      queue[index] = original;
      state = state.copyWith(
        queue: queue,
        current: index == state.queueIndex ? original : state.current,
        duration: index == state.queueIndex
            ? original.durationMs / 1000.0
            : state.duration,
      );
      _schedulePersistSession();
      if (index == state.queueIndex) {
        await _playAt(index);
      }
    }
    return true;
  }

  // ---- 记忆歌词分条存储 ----
  // 旧版把整份歌词表存成单个 JSON 字符串（上限 100 首 × 300KB ≈ 30MB）：
  // 读一条要整表解码、写一条要整表编码；即使解码/编码挪到后台 isolate，
  // 30MB 结构的跨 isolate 深拷贝仍全部落在主 isolate 上（实测心跳 isolate
  // 延迟 5s）。改为每条歌词一个独立 key（rememberedLyricsV2:<path>），
  // 读写都是单条操作（≤300KB，毫秒级），彻底消除整表读写与拷贝；LRU
  // 顺序由一个小索引 key 维护；旧整表 key 首次访问时一次性迁移后删除。
  static const _rememberedLyricsPrefix = 'rememberedLyricsV2:';
  static const _rememberedLyricsIndexKey = 'rememberedLyricsV2Index';
  List<String>? _rememberedLyricsIndex;
  bool _rememberedLyricsMigrated = false;
  Timer? _rememberedLyricsIndexTimer;

  /// 旧整表格式（rememberedLyricsV1）一次性迁移到分条 key，完成后删除
  /// 旧 key。30MB 级解码在后台 isolate 进行，仅首次执行。
  Future<void> _ensureRememberedLyricsMigrated() async {
    if (_rememberedLyricsMigrated) return;
    _rememberedLyricsMigrated = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_rememberedLyricsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = await Isolate.run(() => jsonDecode(raw));
      if (decoded is Map) {
        final index = _ensureRememberedLyricsIndexLoaded(preferences);
        for (final entry in decoded.entries) {
          final key = entry.key.toString().trim();
          final value = entry.value?.toString() ?? '';
          if (key.isEmpty || value.isEmpty) continue;
          await preferences.setString('$_rememberedLyricsPrefix$key', value);
          index
            ..remove(key)
            ..add(key);
        }
        await _writeRememberedLyricsIndex(preferences, index);
      }
      await preferences.remove(_rememberedLyricsKey);
    } catch (_) {
      // 迁移失败时旧 key 保留，下次启动重试。
      _rememberedLyricsMigrated = false;
    }
  }

  List<String> _ensureRememberedLyricsIndexLoaded(
    SharedPreferences preferences,
  ) {
    return _rememberedLyricsIndex ??= () {
      try {
        final raw = preferences.getString(_rememberedLyricsIndexKey);
        final decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
        return decoded is List
            ? decoded
                  .map((e) => e.toString())
                  .where((k) => k.isNotEmpty)
                  .toList()
            : <String>[];
      } catch (_) {
        return <String>[];
      }
    }();
  }

  Future<void> _writeRememberedLyricsIndex(
    SharedPreferences preferences,
    List<String> index,
  ) async {
    try {
      await preferences.setString(_rememberedLyricsIndexKey, jsonEncode(index));
    } catch (_) {}
  }

  /// 把 [key] 标记为最近使用（LRU 末尾）并把索引落盘（3 秒防抖合并，
  /// 索引只是几百字节的小 JSON）。超限淘汰的最老条目连同其分条 key
  /// 一并删除，避免偏好设置中累积死数据。
  void _touchRememberedLyricsIndex(String key) {
    final index = _rememberedLyricsIndex;
    if (index == null) return;
    index
      ..remove(key)
      ..add(key);
    if (index.length > 100) {
      final evicted = index.sublist(0, index.length - 100).toList();
      index.removeRange(0, index.length - 100);
      unawaited(() async {
        try {
          final preferences = await SharedPreferences.getInstance();
          for (final k in evicted) {
            await preferences.remove('$_rememberedLyricsPrefix$k');
          }
        } catch (_) {}
      }());
    }
    _rememberedLyricsIndexTimer?.cancel();
    _rememberedLyricsIndexTimer = Timer(const Duration(seconds: 3), () {
      _rememberedLyricsIndexTimer = null;
      final snapshot = List<String>.of(index);
      unawaited(() async {
        try {
          final preferences = await SharedPreferences.getInstance();
          await _writeRememberedLyricsIndex(preferences, snapshot);
        } catch (_) {}
      }());
    });
  }

  /// 启动空闲期触发旧表迁移检查（见 app.dart 预热）：把可能的 30MB 级
  /// 迁移从第一次点歌挪到启动 5 秒后的空闲期。
  Future<void> prewarmRememberedLyrics() async {
    await _ensureRememberedLyricsMigrated();
  }

  Future<String?> _loadRememberedLyrics(String path) async {
    final key = path.trim();
    if (key.isEmpty) return null;
    await _ensureRememberedLyricsMigrated();
    try {
      final preferences = await SharedPreferences.getInstance();
      final lyrics =
          preferences.getString('$_rememberedLyricsPrefix$key')?.trim() ?? '';
      if (lyrics.isEmpty) return null;
      // 仅为触发索引加载的副作用，返回值不使用。
      _ensureRememberedLyricsIndexLoaded(preferences);
      _touchRememberedLyricsIndex(key);
      return lyrics;
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveRememberedLyrics(String path, String lyrics) async {
    final key = path.trim();
    final value = lyrics.trim();
    if (key.isEmpty || value.isEmpty || value.length > 300 * 1024) return;
    await _ensureRememberedLyricsMigrated();
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('$_rememberedLyricsPrefix$key', value);
      // 仅为触发索引加载的副作用，返回值不使用。
      _ensureRememberedLyricsIndexLoaded(preferences);
      _touchRememberedLyricsIndex(key);
    } catch (_) {}
  }

  Future<void> _saveRememberedLyricsAssociation(
    String path,
    RememberedLyricsAssociation association,
    String originalLyrics,
  ) async {
    final key = path.trim();
    if (key.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final associations = <String, dynamic>{};
      final originals = <String, dynamic>{};
      final rawAssociations = preferences.getString(
        _rememberedLyricsAssociationKey,
      );
      final rawOriginals = preferences.getString(_rememberedLyricsOriginalKey);
      final decodedAssociations = rawAssociations == null
          ? null
          : jsonDecode(rawAssociations);
      final decodedOriginals = rawOriginals == null
          ? null
          : jsonDecode(rawOriginals);
      if (decodedAssociations is Map) {
        associations.addAll(Map<String, dynamic>.from(decodedAssociations));
      }
      if (decodedOriginals is Map) {
        originals.addAll(Map<String, dynamic>.from(decodedOriginals));
      }
      associations[key] = association.toJson();
      // 重新选择歌词时保留第一次关联前的默认歌词，取消关联才能真正恢复默认内容。
      originals.putIfAbsent(key, () => originalLyrics);
      while (associations.length > 100) {
        final oldest = associations.keys.first;
        associations.remove(oldest);
        originals.remove(oldest);
      }
      await Future.wait([
        preferences.setString(
          _rememberedLyricsAssociationKey,
          jsonEncode(associations),
        ),
        preferences.setString(
          _rememberedLyricsOriginalKey,
          jsonEncode(originals),
        ),
      ]);
    } catch (_) {}
  }

  Future<RememberedLyricsAssociation?> rememberedLyricsAssociation(
    String path,
  ) async {
    final key = path.trim();
    if (key.isEmpty) return null;
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_rememberedLyricsAssociationKey);
      final decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
      final value = decoded is Map ? decoded[key] : null;
      if (value is! Map) return null;
      return RememberedLyricsAssociation.fromJson(
        Map<String, dynamic>.from(value),
      );
    } catch (_) {
      return null;
    }
  }

  Future<String?> _removeRememberedLyricsAssociation(String path) async {
    final key = path.trim();
    if (key.isEmpty) return null;
    try {
      final preferences = await SharedPreferences.getInstance();
      final rawOriginals = preferences.getString(_rememberedLyricsOriginalKey);
      final decodedOriginals = rawOriginals == null || rawOriginals.isEmpty
          ? null
          : jsonDecode(rawOriginals);
      final originals = decodedOriginals is Map
          ? Map<String, dynamic>.from(decodedOriginals)
          : <String, dynamic>{};
      final original = originals.remove(key)?.toString();
      final rawAssociations = preferences.getString(
        _rememberedLyricsAssociationKey,
      );
      final decodedAssociations =
          rawAssociations == null || rawAssociations.isEmpty
          ? null
          : jsonDecode(rawAssociations);
      final associations = decodedAssociations is Map
          ? Map<String, dynamic>.from(decodedAssociations)
          : <String, dynamic>{};
      associations.remove(key);
      // 分条存储下取消关联直接删对应条目，无整表操作。
      await _ensureRememberedLyricsMigrated();
      await preferences.remove('$_rememberedLyricsPrefix$key');
      final index = _ensureRememberedLyricsIndexLoaded(preferences);
      index.remove(key);
      await Future.wait([
        associations.isEmpty
            ? preferences.remove(_rememberedLyricsAssociationKey)
            : preferences.setString(
                _rememberedLyricsAssociationKey,
                jsonEncode(associations),
              ),
        originals.isEmpty
            ? preferences.remove(_rememberedLyricsOriginalKey)
            : preferences.setString(
                _rememberedLyricsOriginalKey,
                jsonEncode(originals),
              ),
        _writeRememberedLyricsIndex(preferences, index),
      ]);
      return original;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _queueItemToAssociation(QueueItem item) => {
    'path': item.path,
    'title': item.title,
    'artist': item.artist,
    'album': item.album,
    'durationMs': item.durationMs,
    'pluginId': item.pluginId,
    'pluginData': item.pluginData,
    'coverUrl': item.coverUrl,
    'lyricsRaw': item.lyricsRaw,
    'lyricsAttempted': item.lyricsAttempted,
  };

  QueueItem? _queueItemFromAssociation(Map<String, dynamic> json) {
    final path = json['path']?.toString() ?? '';
    if (path.isEmpty) return null;
    return QueueItem(
      path: path,
      title: _restoredTitle(json, path),
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      pluginId: json['pluginId']?.toString(),
      pluginData: json['pluginData'] is Map
          ? Map<String, dynamic>.from(json['pluginData'] as Map)
          : null,
      coverUrl: json['coverUrl']?.toString(),
      lyricsRaw: json['lyricsRaw']?.toString(),
      lyricsAttempted: json['lyricsAttempted'] == true,
    );
  }

  /// 网盘曲目播放：直链缓存 → getDirectLink/getShareDirectLink → 在线管线。
  ///
  /// 上下文优先取 queue 条目携带的 cloudInfoJson，缺失时从 cloud:// path
  /// 反解（兼容旧队列/外部唤起）。直链起播失败清缓存重取一次。
  Future<void> _setCloudAudioSource(
    String rawPath,
    MediaItem mediaItem, {
    String? cloudInfoJson,
    int? requestId,
  }) async {
    var ctx = CloudPlayContext.tryParse(cloudInfoJson) ??
        CloudPlayContext.tryParsePath(rawPath);
    if (ctx == null) {
      throw const _LocalPlaybackException('网盘歌曲信息缺失，请重新添加');
    }
    final provider = cloudProviderById(ctx.provider);
    if (provider == null) {
      throw const _LocalPlaybackException('该网盘暂未支持');
    }

    // 凭据：先按绑定的 accountId 精确取，再退该盘单账号便捷读取。
    var cred = ctx.accountId == '_' || ctx.accountId.isEmpty
        ? null
        : await CloudCredentialsStore.instance
              .credFor(provider.id, ctx.accountId);
    cred ??= await CloudCredentialsStore.instance.soleCredFor(provider.id);

    final fromShare = ctx.share != null && ctx.share!.directPlayable;
    if (cred == null && !fromShare) {
      throw const _LocalPlaybackException('网盘账号未绑定或已失效');
    }

    Future<CloudDirectLink> resolve() => fromShare
        ? provider.getShareDirectLink(cred, ctx.share!, ctx.file)
        : provider.getDirectLink(cred ?? const <String, String>{}, ctx.file);

    final key = rawPath;
    var link = await DirectLinkCache.instance.get(key, provider.directLinkTtl);
    if (link == null) {
      link = await resolve();
      DirectLinkCache.instance.put(key, link);
    }

    // 网盘直链一律走本地代理转发（CloudPlaybackProxy）：部分网盘 CDN
    // （百度 d.pcs / 123 自建 CDN）对 ExoPlayer 的 Conscrypt TLS 栈存在
    // 握手/特征兼容问题——同一 URL Dart HttpClient 探测成功、ExoPlayer
    // 直连报 (0) Source error。播放器只连 127.0.0.1，真实 CDN 请求由
    // Dart 网络栈发起（headers 由代理注入，转发层异常打进播放链路日志）。
    Future<void> startWith(CloudDirectLink direct) async {
      final proxyUrl = await CloudPlaybackProxy.instance.register(
        direct.url,
        direct.headers,
        Uri.tryParse(direct.url)?.host ?? '直链',
      );
      await _setPlayerUrl(
        proxyUrl,
        headers: null,
        tag: mediaItem,
        requestId: requestId,
        origin: 'cloud:direct-link',
      );
    }

    try {
      await startWith(link);
    } catch (e) {
      // 直链可能已过期：清缓存重取一次；仍失败交上层按播放失败处理。
      debugPrint('[cloud] 网盘直链起播失败，重取一次: $e');
      DirectLinkCache.instance.invalidate(key);
      final fresh = await resolve();
      DirectLinkCache.instance.put(key, fresh);
      // 诊断日志：重取后的落地域名 / 撺带的请求头 / 首次起播错误详情，
      // 定位 403 防盗链 / 域名劫持 / 过期直链等真实原因。
      playbackChainLog(
        '[播放链路] 网盘直链重取 host=${Uri.tryParse(fresh.url)?.host} '
        'headers=${fresh.headers.keys.toList()} 首次错误=$e',
      );
      await startWith(fresh);
    }
  }

  Future<void> _setLocalAudioSource(
    String rawPath,
    MediaItem mediaItem, {
    String? cloudInfoJson,
    int? requestId,
  }) async {
    final trimmed = rawPath.trim();
    // 网盘曲目（cloud:// URI）：解析直链后走在线播放管线。
    if (trimmed.startsWith('cloud://')) {
      await _setCloudAudioSource(
        trimmed,
        mediaItem,
        cloudInfoJson: cloudInfoJson,
        requestId: requestId,
      );
      return;
    }
    if (trimmed.startsWith('content://')) {
      try {
        await _enqueueSourceOperation(() async {
          if (requestId != null && requestId != _playRequestId) return;
          // SAF 路径 Rust 无法直接读取，DSP 不接管该曲。
          _dspStreamUrl = null;
          _dspStreamHeaders = null;
          _dspLocalPath = null;
          await _player.setAudioSource(
            AudioSource.uri(Uri.parse(trimmed), tag: mediaItem),
          );
        });
        return;
      } catch (_) {
        throw const _LocalPlaybackException('本地歌曲无法播放，请重新选择文件或重新授予文件访问权限');
      }
    }

    final path = normalizeLocalAudioPath(trimmed);
    var exists = await File(path).exists();
    if (!exists && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      await _requestAndroidAudioPermission();
      exists = await File(path).exists();
    }
    if (!exists) {
      throw const _LocalPlaybackException('本地歌曲文件不存在或没有访问权限，请重新扫描歌曲');
    }
    try {
      await _enqueueSourceOperation(() async {
        if (requestId != null && requestId != _playRequestId) return;
        // DSP 源记录：本地文件路径直接交给 Rust File::open。
        _dspStreamUrl = null;
        _dspStreamHeaders = null;
        _dspLocalPath = path;
        await _player.setFilePath(path, tag: mediaItem);
      });
    } catch (_) {
      throw const _LocalPlaybackException('本地歌曲无法播放，请确认文件未损坏且格式受支持');
    }
  }

  // =========================================================================
  // 空间音频档本地解码播放（AC-4 / AV3A → WAV）
  //
  // Baka[T] 等插件在 dolby/dts 返回 AC-4 流、atmos 系返回 AV3A 流（多为
  // MP4 容器），Android 播放器（ExoPlayer）没有这两种编码的软解器。播放
  // 时先整曲下载进 Rust 流缓存，probe 确认编码后交给 Rust 解码成 f32
  // WAV，再由 just_audio 直接播本地文件；任何失败静默回退原直链。
  // =========================================================================

  /// 走本地解码链路的音质档位（Baka 系插件声明的空间音频档）。
  static const _spatialDecodeQualities = <String>{
    'dolby',
    'dts',
    'atmos',
    'atmos_plus',
    'atmos_pro',
  };

  bool _isSpatialDecodeQuality(String quality) =>
      _spatialDecodeQualities.contains(quality.trim().toLowerCase());

  /// 空间档本地解码的结果。三种结局必须分开：`unsupportedFormat` 是
  /// 「DTS:X 这类本机没有解码器的编码」，播原直链只会静音（ExoPlayer 不
  /// 报错也不出音），必须换档；`direct` 才允许回退原直链。
  static const _spatialOutcomePlayed = 'played';
  static const _spatialOutcomeDirect = 'direct';
  static const _spatialOutcomeUnsupported = 'unsupported';

  /// AV3A 解码参数资产的 sha256（与打包进 APK 的 android assets 一致，
  /// 运行时解压副本据此校验，损坏即重解）。
  static const _av3aAssetSha256 = <String, String>{
    'model.bin': '55d56a17dbfa22da21f2fa945ebe13824d246fe8b2669a63e0440316282ae068',
    'lsf.bin': '684bd1e6450d240aed9e0621d9bbb3306ffff454d251cfc73610f84e751afd80',
  };

  /// 空间音频档解码播放入口。
  ///
  /// 返回 '_spatialOutcomePlayed' 表示已把解码出的 WAV 提交给播放器
  /// （跳过原 setUrl 直链）；'_spatialOutcomeDirect' 表示不适用或任何一步
  /// 失败，调用方回退直链播放；'_spatialOutcomeUnsupported' 表示编码本机
  /// 无解码器（DTS:X/LBR），播原流只会静音，调用方必须换档。所有异常都在
  /// 本方法内消化，不向上抛——空间音质「能试」不能变成「必挂」。
  Future<String> _tryPlaySpatialDecoded(
    PluginMediaSource resolved, {
    required String quality,
    required MediaItem mediaItem,
    int? requestId,
  }) async {
    String? wavPath;
    try {
      // 首道门禁：仅 Baka 系插件声明的空间音频档尝试本地解码。普通音质
      // 直接回退直链，避免每首歌都被整曲下载一遍再探测。
      if (!_isSpatialDecodeQuality(quality)) return _spatialOutcomeDirect;
      final url = resolved.url.trim();
      if (!url.startsWith('http')) return _spatialOutcomeDirect;
      // QMC 加密流（*.mflac/*.mgg/*.mmp4）也可以是空间音频编码流（vsaa
      // 等网关的空间档全部带 ekey 加密）：经 CloudPlaybackProxy 逐块解密
      // 后让 Rust 下载明文。代理 token 每次登记随机，缓存键随之变化会重
      // 下载整曲——但解码产物 WAV 按**原始直链** hash 缓存，切回同曲不
      // 重复解码，重下成本可接受。
      var downloadUrl = url;
      if (resolved.ekey != null && resolved.ekey!.trim().isNotEmpty) {
        downloadUrl = await CloudPlaybackProxy.instance.register(
          url,
          resolved.headers,
          Uri.tryParse(url)?.host ?? '空间音频',
          ekey: resolved.ekey!.trim(),
        );
      }
      final stopwatch = Stopwatch()..start();
      // ① 整曲下载进 Rust 流式缓存（与 DSP 接管共用同一缓存设施）。
      final snapshotJson = await startStreamingDownload(
        url: downloadUrl,
        headersJson:
            downloadUrl == url && resolved.headers.isEmpty
                ? ''
                : jsonEncode(resolved.headers),
      );
      final snapshot = jsonDecode(snapshotJson) as Map<String, dynamic>;
      final cachedPath = (snapshot['path'] as String?) ?? '';
      if (cachedPath.isEmpty) return _spatialOutcomeDirect;
      final finished = await waitUrlComplete(
        url: downloadUrl,
        timeoutSecs: BigInt.from(120),
      );
      if (!finished) {
        playbackChainLog(
          '[空间音频] 下载未在 120s 内完成，回退直链 '
          '耗时${stopwatch.elapsedMilliseconds}ms',
        );
        return _spatialOutcomeDirect;
      }
      // ② 探测真实编码：插件标的档位未必真是空间音频编码（可能是普通
      // 有损流的改名档），非空间格式直接回退直链；dtsx（DTS Express
      // LBR）本机无解码器，识别出来也回退交由音质降级链处理。
      final format = await decode_audio.probeSpatialFormat(path: cachedPath);
      if (format == 'dtsx') {
        // DTS Express LBR：本机无解码器，回退原直链会「有进度条没声音」
        // （ExoPlayer 对不支持的音轨是静默丢弃），必须由调用方换档重解析。
        playbackChainLog('[空间音频] DTS:X（LBR）本机无解码器，需换档播放');
        return _spatialOutcomeUnsupported;
      }
      if (format != 'ac4' && format != 'av3a' && format != 'vorbis') {
        return _spatialOutcomeDirect;
      }
      // ③ 解码（产物按直链 hash 缓存复用；先写 .part 再落位，避免上次
      // 解码中断留下的半成品被误复用）。
      final cacheDir = await getStreamCacheDir();
      final key = sha256.convert(utf8.encode(url)).toString().substring(0, 16);
      wavPath = p.join(cacheDir, 'xy-spatial-$key.wav');
      final wavFile = File(wavPath);
      final reusable =
          await wavFile.exists() && await wavFile.length() > 44;
      if (reusable) {
        playbackChainLog('[空间音频] 复用已解码 WAV（$key）');
      } else {
        final partPath = '$wavPath.part';
        if (format == 'ac4') {
          final result = await decode_audio.decodeAc4ToWav(
            inputPath: cachedPath,
            outputPath: partPath,
            render: 'stereo',
          );
          playbackChainLog(
            '[空间音频] AC-4 解码完成 ${result.sampleRate}Hz/'
            '${result.channels}ch/${result.durationMs}ms '
            '耗时${stopwatch.elapsedMilliseconds}ms',
          );
        } else if (format == 'av3a') {
          final (modelPath, lsfPath) = await _ensureAv3aAssets();
          final result = await decode_audio.decodeAv3AToWav(
            inputPath: cachedPath,
            outputPath: partPath,
            modelPath: modelPath,
            lsfPath: lsfPath,
          );
          playbackChainLog(
            '[空间音频] AV3A 解码完成 ${result.sampleRate}Hz/'
            '${result.channels}ch/${result.durationMs}ms '
            '耗时${stopwatch.elapsedMilliseconds}ms',
          );
        } else {
          // QQ 系网关空间音质档 = QMC 加密的 OGG-Vorbis 多声道流
          // （galaxy916=16ch / galaxy714=12ch），symphonia 解码后按
          // ITU 系数下混立体声。
          final result = await decode_audio.decodeOggVorbisToWav(
            inputPath: cachedPath,
            outputPath: partPath,
          );
          playbackChainLog(
            '[空间音频] OGG-Vorbis 解码完成 ${result.sampleRate}Hz/'
            '${result.channels}ch/${result.durationMs}ms '
            '耗时${stopwatch.elapsedMilliseconds}ms',
          );
        }
        try {
          if (await wavFile.exists()) await wavFile.delete();
        } catch (_) {}
        await File(partPath).rename(wavPath);
        _sweepStaleSpatialWavs(cacheDir, keep: wavPath);
      }
      // ④ 提交本地 WAV：DSP 接管源置空（解码产物不经 Rust 流直读链路，
      // 也不与空间解码双重处理音效）。
      var applied = false;
      await _enqueueSourceOperation(() async {
        if (requestId != null && requestId != _playRequestId) return;
        _dspStreamUrl = null;
        _dspStreamHeaders = null;
        _dspLocalPath = null;
        await _player.setFilePath(wavPath!, tag: mediaItem);
        applied = true;
      });
      if (!applied) return _spatialOutcomeDirect;
      playbackChainLog(
        '[空间音频] ${format.toUpperCase()} 本地解码播放 '
        '耗时${stopwatch.elapsedMilliseconds}ms',
      );
      return _spatialOutcomePlayed;
    } catch (error) {
      playbackChainLog('[空间音频] 解码播放失败，回退直链: $error');
      // 清理可能残留的半成品（完整产物按上面的原子落位保证只存在整文件）。
      if (wavPath != null) {
        try {
          final part = File('$wavPath.part');
          if (await part.exists()) await part.delete();
        } catch (_) {}
      }
      return _spatialOutcomeDirect;
    }
  }

  /// 把 APK 内置的 AV3A 参数资产（hyper model / LSF 码本）解到流缓存目录
  /// 并做 sha256 校验，返回 (model 路径, lsf 路径)。副本已校验通过时直接
  /// 复用；系统清理缓存目录后下次调用自动重新解压。
  Future<(String, String)> _ensureAv3aAssets() async {
    final dir = Directory(p.join(await getStreamCacheDir(), 'av3a'));
    await dir.create(recursive: true);
    final paths = <String>[];
    for (final entry in _av3aAssetSha256.entries) {
      final file = File(p.join(dir.path, entry.key));
      var valid = false;
      if (await file.exists()) {
        valid =
            sha256.convert(await file.readAsBytes()).toString() == entry.value;
      }
      if (!valid) {
        final data = await rootBundle.load('assets/av3a/${entry.key}');
        final bytes = data.buffer
            .asUint8List(data.offsetInBytes, data.lengthInBytes);
        final digest = sha256.convert(bytes).toString();
        if (digest != entry.value) {
          throw Exception('AV3A 资产校验失败: ${entry.key}');
        }
        await file.writeAsBytes(bytes, flush: true);
      }
      paths.add(file.path);
    }
    return (paths[0], paths[1]);
  }

  /// 清扫其他歌曲遗留的空间音频 WAV 产物（每曲数 MB，只保留当前一首，
  /// 避免缓存目录无限膨胀）。删除失败（文件被占用）静默跳过。
  void _sweepStaleSpatialWavs(String cacheDir, {required String keep}) {
    try {
      final dir = Directory(cacheDir);
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.startsWith('xy-spatial-') || !name.endsWith('.wav')) continue;
        if (entity.path == keep) continue;
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _requestAndroidAudioPermission() async {
    if (await Permission.audio.isGranted ||
        await Permission.storage.isGranted ||
        await Permission.manageExternalStorage.isGranted) {
      return;
    }
    if ((await Permission.audio.request()).isGranted) return;
    if ((await Permission.storage.request()).isGranted) return;
    await Permission.manageExternalStorage.request();
  }

  /// 洛雪插件自有歌曲的解析（对齐 BakaMusic 的命名空间隔离：洛雪音源
  /// 与 MusicFree 插件是两个独立命名空间，互不接管对方的歌曲）。
  ///
  /// 歌曲携带的 pluginId 对应一个已启用的洛雪插件时，由该插件自己解析
  /// 播放地址；失败也只在洛雪命名空间内回退（其它洛雪插件与公共解析
  /// 器），不再按标题搜索 MusicFree 插件，避免洛雪歌单的歌曲被聆澜等
  /// 聚合插件的 QQ 音源接管。
  ///
  /// 返回 null 表示该歌曲不属于任何已启用的洛雪插件（识曲等场景），
  /// 调用方应继续走通用回退链。
  Future<_RecognizedAudioSource?> _resolveOwnedLxSource(
    QueueItem item,
    Map<String, dynamic> rawLx,
    List<EnabledMusicPlugin> plugins, {
    String? preferredQuality,
    bool bypassCache = false,
  }) async {
    final lxPluginId = item.pluginId?.trim() ?? '';
    if (lxPluginId.isEmpty) return null;
    final lxPlugin = plugins
        .where((candidate) => candidate.id == lxPluginId && candidate.isLx)
        .firstOrNull;
    if (lxPlugin == null) return null;
    Object? lxError;
    try {
      final media = await _ref
          .read(pluginRuntimeProvider)
          .resolveMediaSource(
            lxPlugin,
            item.pluginData ?? const <String, dynamic>{},
            preferredQuality: preferredQuality,
            bypassCache: bypassCache,
          )
          .timeout(const Duration(seconds: 30));
      if (media.url.trim().isNotEmpty) {
        return _RecognizedAudioSource(
          url: media.url,
          headers: media.headers,
          lyrics: media.lyrics,
          ekey: media.ekey,
          plugin: lxPlugin,
        );
      }
    } catch (error) {
      lxError = error;
    }
    final fallback = await _resolveRecognizedWithLx(
      Map<String, dynamic>.from(rawLx),
      plugins: plugins
          .where((candidate) => candidate.id != lxPlugin.id)
          .toList(),
      preferredQuality: preferredQuality,
    ).timeout(const Duration(seconds: 30), onTimeout: () => null);
    if (fallback != null && fallback.url.trim().isNotEmpty) return fallback;
    final reason = lxError == null
        ? '洛雪音源解析失败，请检查洛雪插件是否可用'
        : '洛雪音源解析失败：'
              '${lxError.toString().replaceFirst('Exception: ', '')}';
    throw Exception(reason);
  }

  Future<_RecognizedAudioSource?> _resolveCachedRecognizedPlugin(
    QueueItem item,
    List<EnabledMusicPlugin> plugins, {
    String? preferredQuality,
  }) async {
    final rawCache = item.pluginData?[_recognizedPluginCacheKey];
    if (rawCache is! Map) return null;
    final cache = Map<String, dynamic>.from(rawCache);
    final pluginId = cache['pluginId']?.toString() ?? '';
    final rawData = cache['rawData'];
    if (pluginId.isEmpty || rawData is! Map) return null;
    final plugin = plugins
        .where((candidate) => candidate.id == pluginId)
        .firstOrNull;
    if (plugin == null) return null;
    try {
      final data = Map<String, dynamic>.from(rawData);
      final media = await _ref
          .read(pluginRuntimeProvider)
          .resolveMediaSource(plugin, data, preferredQuality: preferredQuality)
          .timeout(const Duration(seconds: 20));
      return _RecognizedAudioSource(
        url: media.url,
        headers: media.headers,
        lyrics: media.lyrics,
        ekey: media.ekey,
        plugin: plugin,
        pluginData: data,
      );
    } catch (_) {
      // 插件更新或歌曲地址规则变化时，继续重新搜索，不让旧缓存阻断播放。
      return null;
    }
  }

  Future<_RecognizedAudioSource?> _resolveRecognizedWithPlugins(
    QueueItem item,
    List<EnabledMusicPlugin> plugins, {
    String? preferredQuality,
  }) async {
    if (plugins.isEmpty || item.title.trim().isEmpty) return null;
    final runtime = _ref.read(pluginRuntimeProvider);
    final batches = await Future.wait(
      plugins.map((plugin) async {
        try {
          final songs = await runtime
              .search(plugin, item.title.trim())
              .timeout(const Duration(seconds: 18));
          return _RecognizedSearchBatch(plugin, songs);
        } catch (_) {
          return _RecognizedSearchBatch(plugin, const []);
        }
      }),
    );
    final candidates = <_RecognizedSearchCandidate>[];
    for (final batch in batches) {
      for (final song in batch.songs) {
        final score = recognizedSongMatchScore(
          title: item.title,
          artist: item.artist,
          candidateTitle: song.title,
          candidateArtist: song.artist,
          durationMs: item.durationMs,
          candidateDurationMs: song.durationMs,
        );
        if (score >= 90) {
          candidates.add(
            _RecognizedSearchCandidate(
              plugin: batch.plugin,
              song: song,
              score: score,
            ),
          );
        }
      }
    }
    candidates.sort((a, b) => b.score.compareTo(a.score));
    for (final candidate in candidates.take(8)) {
      try {
        final media = await runtime
            .resolveMediaSource(
              candidate.plugin,
              candidate.song.rawData,
              preferredQuality: preferredQuality,
            )
            .timeout(const Duration(seconds: 20));
        if (media.url.trim().isEmpty) continue;
        return _RecognizedAudioSource(
          url: media.url,
          headers: media.headers,
          lyrics: media.lyrics,
          ekey: media.ekey,
          plugin: candidate.plugin,
          pluginData: candidate.song.rawData,
        );
      } catch (_) {
        // 搜索命中不代表当前插件一定能解析该音质，继续尝试下一个候选。
      }
    }
    return null;
  }

  Future<_RecognizedAudioSource?> _resolveRecognizedWithLx(
    Map<String, dynamic> songInfo, {
    List<EnabledMusicPlugin> plugins = const [],
    String? preferredQuality,
  }) async {
    // LX 歌曲可能来自导入/听歌识曲，路径中没有原始插件 ID。优先让已
    // 安装的 LX 插件自己解析播放地址（例如自定义 API 音源），再回退
    // 到公共 Rust 地址解析器。
    final source = songInfo['source']?.toString().trim() ?? '';
    final runtime = _ref.read(pluginRuntimeProvider);
    for (final plugin in plugins.where((item) => item.isLx)) {
      if (source.isNotEmpty &&
          plugin.lxSources.isNotEmpty &&
          !plugin.lxSources.contains(source)) {
        continue;
      }
      try {
        final media = await runtime
            .resolveMediaSource(plugin, {
              'lx': songInfo,
            }, preferredQuality: preferredQuality)
            .timeout(const Duration(seconds: 20));
        if (media.url.trim().isNotEmpty) {
          return _RecognizedAudioSource(
            url: media.url,
            headers: media.headers,
            lyrics: media.lyrics,
            ekey: media.ekey,
            plugin: plugin,
            pluginData: {'lx': songInfo},
          );
        }
      } catch (_) {
        // 当前 LX 插件不支持该来源时继续尝试其它插件/公共接口。
      }
    }
    final types = songInfo['_types'] is Map
        ? Map<String, dynamic>.from(songInfo['_types'] as Map)
        : const <String, dynamic>{};
    final qualities = <String>{
      if (preferredQuality?.trim().isNotEmpty == true) preferredQuality!.trim(),
      if (types.containsKey('flac')) 'flac',
      if (types.containsKey('320k')) '320k',
      '128k',
    };
    for (final quality in qualities) {
      try {
        final raw = await lxResolveUrl(
          songInfoJson: jsonEncode(songInfo),
          quality: quality,
        ).timeout(const Duration(seconds: 12));
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final url = decoded['url']?.toString().trim() ?? '';
          if (url.isNotEmpty) return _RecognizedAudioSource(url: url);
        }
      } catch (_) {
        // 当前音质或公共代理不可用时继续降级。
      }
    }
    return null;
  }

  Future<_RecognizedAudioSource?> _firstRecognizedSource(
    List<Future<_RecognizedAudioSource?>> operations,
  ) {
    if (operations.isEmpty) return Future.value();
    final completer = Completer<_RecognizedAudioSource?>();
    var remaining = operations.length;
    for (final operation in operations) {
      operation.then(
        (source) {
          if (source != null && !completer.isCompleted) {
            completer.complete(source);
          }
          remaining--;
          if (remaining == 0 && !completer.isCompleted) {
            completer.complete(null);
          }
        },
        onError: (_) {
          remaining--;
          if (remaining == 0 && !completer.isCompleted) {
            completer.complete(null);
          }
        },
      );
    }
    return completer.future;
  }

  void _cacheRecognizedPluginSource(
    int index,
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) {
    if (index < 0 || index >= state.queue.length) return;
    final old = state.queue[index];
    // 识曲结果未关联洛雪插件（pluginId 为空）时，把实际解析成功的插件
    // 回写到队列项：歌曲信息面板据此显示插件平台名而不是「本地音乐」，
    // 歌手行也才能提供「查看作品」入口。播放类型判定与洛雪自有解析均
    // 以 lx:// 路径和洛雪插件为准，回退插件 ID 不会改变播放行为。
    final pluginId = (old.pluginId ?? '').trim().isEmpty
        ? plugin.id
        : old.pluginId;
    final queue = [...state.queue];
    queue[index] = QueueItem(
      path: old.path,
      title: old.title,
      artist: old.artist,
      album: old.album,
      durationMs: old.durationMs,
      pluginId: pluginId,
      pluginData: {
        ...?old.pluginData,
        _recognizedPluginCacheKey: {'pluginId': plugin.id, 'rawData': rawData},
      },
      coverUrl: old.coverUrl,
      lyricsRaw: old.lyricsRaw,
      lyricsAttempted: old.lyricsAttempted,
    );
    state = state.copyWith(
      queue: queue,
      current: index == state.queueIndex ? queue[index] : state.current,
    );
    if (old.pluginId?.trim().isNotEmpty != true) {
      // 识曲歌曲收藏或加入歌单时 pluginId 为空，收藏/歌单快照里存的
      // 插件 ID 也就是空的，列表右侧显示不出插件名标签。这里把回写
      // 结果同步回填到两类快照；已有插件 ID 的快照会被跳过，普通
      // 插件歌曲不经过该分支，不受影响。
      final backfillData = queue[index].pluginData;
      unawaited(
        _ref
            .read(favoritesProvider.notifier)
            .backfillPluginMeta(old.path, plugin.id, backfillData),
      );
      unawaited(
        _ref
            .read(playlistsProvider.notifier)
            .backfillSongPluginMeta(old.path, plugin.id, backfillData),
      );
    }
    _schedulePersistSession();
  }

  Future<void> _loadRecognizedPluginLyrics(
    int index,
    String path,
    EnabledMusicPlugin plugin,
    Map<String, dynamic> rawData,
  ) async {
    try {
      final lyrics = await _ref
          .read(pluginRuntimeProvider)
          .getLyrics(plugin, rawData)
          .timeout(const Duration(seconds: 20));
      if (index < 0 ||
          index >= state.queue.length ||
          state.queue[index].path != path) {
        return;
      }
      if (lyrics.trim().isNotEmpty) {
        _updateQueueLyrics(index, lyrics);
      } else {
        _markLyricsAttempted(index);
      }
      _schedulePersistSession();
    } catch (_) {
      if (index >= 0 &&
          index < state.queue.length &&
          state.queue[index].path == path) {
        _markLyricsAttempted(index);
        _schedulePersistSession();
      }
    }
  }

  Future<MediaItem> _systemMediaItem(QueueItem item) async {
    final artwork = await _systemArtwork(item);
    return _mediaItemForPlayback(
      item,
      artworkUri: artwork.uri,
      artworkHeaders: artwork.headers,
    );
  }

  MediaItem _mediaItemForPlayback(
    QueueItem item, {
    Uri? artworkUri,
    Map<String, String>? artworkHeaders,
  }) => MediaItem(
    id: item.path,
    title: item.title.trim().isEmpty ? _titleFromPath(item.path) : item.title,
    artist: item.artist.trim().isEmpty ? '未知歌手' : item.artist,
    album: item.album.trim().isEmpty ? null : item.album,
    duration: item.durationMs > 0
        ? Duration(milliseconds: item.durationMs)
        : null,
    artUri: artworkUri,
    artHeaders: artworkHeaders,
    displayTitle: item.title,
    displaySubtitle: item.artist,
    playable: true,
  );

  Future<({Uri? uri, Map<String, String>? headers})> _systemArtwork(
    QueueItem item,
  ) async {
    // 复用 normalizeCoverImageUrl：HTTPS 升级 + 网易云 CDN param 缩放
    // （大原图会让系统媒体会话封面加载失败）。
    final text = normalizeCoverImageUrl(item.coverUrl);
    var uri = Uri.tryParse(text);
    if (uri != null && const {'http', 'https'}.contains(uri.scheme)) {
      return (uri: uri, headers: _systemArtworkHeaders(uri));
    }
    if (uri != null && const {'file', 'content'}.contains(uri.scheme)) {
      return (uri: uri, headers: null);
    }
    // 部分本地歌曲把封面缩略图保存为普通绝对路径，没有 file:// 前缀。
    if (text.isNotEmpty && File(text).existsSync()) {
      return (uri: Uri.file(text), headers: null);
    }
    if (playbackSourceTypeFor(item) != PlaybackSourceType.localFile) {
      return (uri: null, headers: null);
    }
    // 本地歌曲通常只有音频路径，Flutter 页面会临时提取内嵌封面；系统
    // 媒体服务无法读取 Flutter 图片对象，因此生成缩略图并传 file URI。
    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      final cacheRoot = await _ref.read(appDataDirProvider.future);
      final thumbnail = await getSongCoverThumbnail(
        dbPath: dbPath,
        cacheRoot: cacheRoot,
        path: normalizeLocalAudioPath(item.path),
      );
      if (thumbnail.trim().isNotEmpty && File(thumbnail).existsSync()) {
        return (uri: Uri.file(thumbnail), headers: null);
      }
    } catch (error) {
      debugPrint('系统媒体封面提取失败：$error');
    }
    // 兜底：无可用封面时用应用图标占位，保证 MediaSession 元数据始终
    // 携带 bitmap——鸿蒙播控中心（com.huawei.mediacontr）对无 bitmap
    // 的媒体会话整个不渲染条目（实测 XY 完全不出现在播控列表），
    // ColorOS 等其他 ROM 也能借 bitmap 稳定显示封面区。
    try {
      final cacheRoot = await _ref.read(appDataDirProvider.future);
      final fallback = File(p.join(cacheRoot, 'media_fallback_art.png'));
      if (!fallback.existsSync()) {
        final data = await rootBundle.load('assets/icon/app_icon.png');
        await fallback.writeAsBytes(data.buffer.asUint8List(), flush: true);
      }
      if (fallback.existsSync()) {
        return (uri: Uri.file(fallback.path), headers: null);
      }
    } catch (_) {}
    return (uri: null, headers: null);
  }

  Map<String, String>? _systemArtworkHeaders(Uri uri) {
    final host = uri.host.toLowerCase();
    const userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
    if (host == 'music.126.net' || host.endsWith('.music.126.net')) {
      return const {
        'User-Agent': userAgent,
        'Referer': 'https://music.163.com/',
      };
    }
    if (host.endsWith('.hdslb.com') || host.endsWith('.bilivideo.com')) {
      return const {
        'User-Agent': userAgent,
        'Referer': 'https://www.bilibili.com/',
      };
    }
    if (host.endsWith('.qq.com')) {
      return const {'User-Agent': userAgent, 'Referer': 'https://y.qq.com/'};
    }
    if (host.endsWith('.kugou.com')) {
      return const {
        'User-Agent': userAgent,
        'Referer': 'https://www.kugou.com/',
      };
    }
    return const {'User-Agent': userAgent};
  }

  Future<void> _startPlayback(int requestId, String itemPath) async {
    // 【核心修复②b】重建期间禁止直接起播：旧实例已 dispose、新实例音源
    // 尚未 prepare，此刻 play() 不报错也不出声（just_audio 对空实例的
    // play 是 no-op，状态却已置 isPlaying）——正是「按播放没声音、进度条
    // 还在走」的直接成因。挂起请求，由 [_rebuildPlayer] 结束时按就绪情况
    // 补执行；重建窗口只有几百毫秒到 3s，用户侧无需感知。
    if (_rebuildingPlayer) {
      _pendingPlayRequestId = requestId;
      playbackChainLog(
        '[自愈] 重建进行中，播放请求挂起（requestId=$requestId，'
        '路径=${p.basename(itemPath)}）',
      );
      return;
    }
    // 起播即重置停滞检测基准：上一曲的心跳基准对新曲毫无意义（新曲从
    // 0 起播时 advanced 为大负数），不重置会与「进度倒退不判停滞」的
    // 修正叠加造成一次多余的空窗口。双保险。
    _heartbeatLastPos = -1;
    // 起播即启动前台进度兜底泵（每切歌都会重新起跑，幂等）。
    _startPositionFallbackPump();
    // 真正起播前确保媒体会话桥接已安装。此前只在 _playAt（切歌链）里安装，
    // 而恢复会话后点播放走的是 toggle() → _startPlayback 的直连 resume 分支，
    // 绕过了 _playAt；构造期的 1s 兜底定时器又可能在平台 handler 就位前触发
    // 而安装失败，导致「应用打开后第一次播放，任务栏只显示单个播放/暂停键，
    // 切歌后才出现上/下一首」。这里作为所有起播路径的唯一汇聚点补装。
    _installMediaSessionBridge();
    // Android 13+ 要求先获得通知权限，媒体服务才能把 MediaStyle 通知写入
    // 状态栏、锁屏和系统媒体中心。之前这里与 play() 并发执行，权限弹窗
    // 尚未完成时音频服务已经启动，部分系统会直接丢弃首个媒体通知。
    await _ensureMediaNotificationPermission();
    // 权限请求期间用户可能已经切换了歌曲；同时确认播放器音源仍是本次
    // 请求准备的音源，避免过期的 play() 把实际音频推进到错误的歌曲。
    if (requestId != _playRequestId ||
        state.current?.path != itemPath ||
        _preparedSourceRequestId != requestId) {
      return;
    }
    // 参考 XianYu-Music-Mobile：恢复播放就是纯粹的 play()。此前这里的
    // “先 seek 回锚点重写原生基准 + 起播后漂移校验再 seek”会在部分系统
    // （如 ColorOS 系统控件暂停→熄屏→恢复）上触发原生基准重置，反而
    // 造成 UI 进度从 0 开始走。原生 positionStream 会持续上报真实进度。
    final expectedMs = (state.position * 1000).round();
    // 起播进入加载态：play() 发起到引擎真正出声（playing 事件）之间，
    // 迷你播放栏/播放页按钮显示“加载中”而非滞留播放图标；出声后由
    // playerStateStream 监听统一清除。兜底：引擎极端挂死不上报 playing
    // 时 3 秒后强制结束，避免按钮永久停在“加载中”且不可点。
    state = state.copyWith(isLoading: true);
    _clearLoadingWhenStalled(
      requestId: requestId,
      itemPath: itemPath,
    );
    // 高级音效接管：Rust 共享管线出声 + just_audio 转静音时钟。
    // 不再在 play() 之前等待管线启动：在线流的最小缓冲等待与本地文件的
    // 解码器/AAudio 建流都可能耗时数秒（Rust 侧最坏 15s），阻塞在 play()
    // 之前会让用户看到「转圈十几秒才出声」。改为静音时钟先以真实音量立即
    // 出声，管线后台启动、就绪后对齐进度并静音时钟完成接管；接管失败或
    // 无需接管（视频桥接/无直读源）时保持原生输出。
    // 起播前校正时钟音量：上一曲接管成功时时钟被静音（setVolume(0)），
    // 切到不接管的源（在线流/视频桥接）后没人恢复音量会完全无声；接管路径
    // 同样需要先以真实音量出声、就绪后再静音。
    // 必须走 [_restoreClockVolumeBeforeStart]：它既乘过渡增益（否则「起播淡入
    // 预留的 0 增益」会被顶到满音量，听感是先爆一下再被淡入第一帧砸回静音），
    // 又经 [ClockVolumeWriter] 串行下发（否则这里的写入与淡入第一帧并发，
    // 落地顺序不确定，可能留下引擎静音而增益已是满值）。
    await _restoreClockVolumeBeforeStart(itemPath);
    if (_dspWanted(itemPath)) {
      if (_dspPipelineActive &&
          _dspPipelinePath == itemPath &&
          await isUsbExclusiveActive()) {
        // 同一首歌的恢复播放：管线仍在出声，时钟保持静音，只校正漂移。
        await _ensureDspPipeline(requestId, itemPath);
      } else {
        // 不在 play() 之前立刻接管：Rust 共享管线启动时会用
        // start_streaming_download 另开一路下载同一个在线流并等最小缓冲，
        // 与 ExoPlayer 的首次缓冲都从 0 字节开始，两路互相抢带宽——既把
        // 起播拖到十几秒，又让管线自身 8s 缓冲超时失败（日志里 dsp 始终
        // 为 false 就是这么来的）。改为登记待办，等 just_audio 首次 ready
        // （起播已拿到最小缓冲）后再接管，起播走满带宽、接管下载落在其后。
        _pendingDspTakeover = (requestId: requestId, itemPath: itemPath);
      }
    }
    if (requestId != _playRequestId || state.current?.path != itemPath) {
      return;
    }
    final playback = _player.play();
    unawaited(_watchPlayback(playback, requestId, itemPath));
    // 诊断日志：play() 返回后核对预期与实际进度（A5：原名「恢复播放完成」
    // 与实际语义不符——play() 只是把播放指令交给引擎，此刻并未真正恢复
    // 出声，旧文案在日志里极易被误读为「续播已完成」）。若出现“音频在
    // 正确位置但界面从 0 开始”的复现，此日志可直接区分是原生基准被重置
    // （实际≈0）还是事件流被污染（实际正常但事件脏）。
    unawaited(
      playback.then(
        (_) => playbackChainLog(
          '[播放链路] 播放指令已返回：预期 $expectedMs ms，'
          '实际 ${_player.position.inMilliseconds} ms',
        ),
      ),
    );
  }

  /// 起播加载态兜底：3 秒内 playing 事件仍未到来（引擎挂死等极端情况）
  /// 时强制结束 loading，避免按钮永久停在“加载中”且不可点。出声正常
  /// 时 playing 事件已先行清除，此处不做任何事。
  void _clearLoadingWhenStalled({
    required int requestId,
    required String itemPath,
  }) {
    Timer(const Duration(seconds: 3), () {
      if (requestId != _playRequestId || state.current?.path != itemPath) {
        return;
      }
      if (state.isLoading) {
        state = state.copyWith(isLoading: false);
      }
    });
  }

  Future<void> _ensureMediaNotificationPermission() async {
    if (_notificationPermissionChecked ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _notificationPermissionChecked = true;
    try {
      if (await Permission.notification.isDenied) {
        await Permission.notification.request();
      }
    } catch (_) {
      // 媒体会话在多数 Android 版本不依赖通知权限；请求失败不能阻断播放。
    }
  }

  Future<void> _watchPlayback(
    Future<void> playback,
    int requestId,
    String itemPath,
  ) async {
    try {
      await playback;
    } catch (error, stackTrace) {
      // 停止旧歌曲后，它遗留的播放 Future 可能稍后才报错，不能覆盖新歌曲。
      if (requestId != _playRequestId || state.current?.path != itemPath) {
        return;
      }
      // 同 _playAt 的失败记录：起播后引擎中途报错（解码失败/流断开）也
      // 属于真·播放失败，写入日志库便于导出诊断。
      AppLogStore.instance.add(
        '歌曲播放失败：${_friendlyPlaybackError(error)}',
        level: AppLogLevel.error,
      );
      debugPrint('歌曲播放失败：$error');
      debugPrintStack(stackTrace: stackTrace);
      // 失败处理链（重试/换源/自动切下一首）自己也可能抛（如重试时重新
      // 解析同一非法直链）。catch 块内抛出的异常不会被本层捕获，会一路
      // 逃逸到 main zone——终端用户侧表现为每次重试都记一条崩溃记录
      // （实测同一首歌连记 14 条）且自动换源策略全部失效。这里兜住，
      // 让失败处理链的内部错误只留痕、不逃逸。
      try {
        await _handlePlaybackFailure(
          error,
          requestId: requestId,
          queueIndex: state.queueIndex,
        );
      } catch (failureError, failureStack) {
        playbackChainLog(
          '[播放链路] 播放失败处理链自身出错（已拦截，不再重试）：$failureError',
        );
        debugPrintStack(stackTrace: failureStack);
      }
    }
  }

  void _updateQueueLyrics(int index, String lyrics) {
    if (lyrics.trim().isEmpty || index < 0 || index >= state.queue.length) {
      return;
    }
    final queue = [...state.queue];
    queue[index] = queue[index].copyWith(
      lyricsRaw: lyrics,
      lyricsAttempted: true,
    );
    state = state.copyWith(
      queue: queue,
      current: index == state.queueIndex ? queue[index] : state.current,
    );
    // 视频播放期间 just_audio 没有进度流，歌词补全后要主动刷新桌面歌词。
    _requestDesktopLyricsSync(immediate: true);
  }

  /// 播放时为空封面的网易系插件歌曲补拉专辑封面（fire-and-forget）。
  Future<void> _backfillPluginCover(
    int index,
    QueueItem item,
    EnabledMusicPlugin plugin,
    Map<String, dynamic> pluginData,
  ) async {
    try {
      final cover = await _ref
          .read(pluginRuntimeProvider)
          .fetchNeteaseTrackCover(plugin, pluginData)
          .timeout(const Duration(seconds: 15));
      if (cover.trim().isEmpty) return;
      if (index < 0 || index >= state.queue.length) return;
      final current = state.queue[index];
      if (current.path != item.path ||
          current.coverUrl?.trim().isNotEmpty == true) {
        return;
      }
      final queue = [...state.queue];
      queue[index] = current.copyWith(coverUrl: cover);
      state = state.copyWith(
        queue: queue,
        current: index == state.queueIndex ? queue[index] : state.current,
      );
      _schedulePersistSession();
      // 补拉结果回写持久化快照：收藏/歌单/最近播放里这些歌曲仍是空
      // 封面，导出备份迁移到其他设备（如 PC 桌面版）后封面与手机上
      // 实际显示的不一致（另一端走 pluginData 兜底拿到的是另一张图）。
      unawaited(_backfillSnapshotCovers(item.path, cover));
    } catch (_) {
      // 封面补全失败不影响播放。
    }
  }

  /// 把补拉到的封面回写最近播放/收藏/歌单快照（均只在快照存在且
  /// 封面为空时填入），保证列表显示与备份迁移后的封面一致。
  Future<void> _backfillSnapshotCovers(String path, String cover) async {
    try {
      await Future.wait([
        backfillRecentSongCover(path, cover),
        _ref.read(favoritesProvider.notifier).backfillCover(path, cover),
        _ref.read(playlistsProvider.notifier).backfillSongCover(path, cover),
      ]);
    } catch (_) {
      // 快照回写失败不影响播放。
    }
  }

  static const _bilibiliAutoLyricsOptOutKey = 'bilibiliAutoLyricsOptOutV1';
  (int, String)? _bilibiliAutoLyricsAttempt;
  (int, String)? _bilibiliAutoLyricsInFlight;
  final _bilibiliLyricsSearches = <String, BilibiliLyricsSearch>{};
  int _lyricsChoiceRevision = 0;
  Future<void> _lyricsAssociationWrites = Future.value();

  Future<void> _queueLyricsAssociationWrite(Future<void> Function() action) {
    final write = _lyricsAssociationWrites.then((_) => action());
    _lyricsAssociationWrites = write.catchError((Object _) {});
    return write;
  }

  /// 「更多」页拿到较晚的识曲结果时，补跑之前没能开始的歌词匹配。
  Future<void> onBilibiliSongRecognized(
    String path,
    BilibiliRecognizedSong song,
  ) async {
    final item = state.current;
    final requestId = _playRequestId;
    final revision = _lyricsChoiceRevision;
    if (item == null ||
        item.path != path ||
        item.pluginId != bilibiliProPluginId ||
        item.lyricsRaw?.trim().isNotEmpty == true) {
      return;
    }
    try {
      final plugins = await _ref.read(enabledMusicPluginsProvider.future);
      if (!mounted ||
          requestId != _playRequestId ||
          revision != _lyricsChoiceRevision ||
          state.current?.path != path) {
        return;
      }
      final plugin = plugins
          .where((plugin) => plugin.id == bilibiliProPluginId)
          .firstOrNull;
      if (plugin == null) return;
      await _loadBilibiliAutoLyrics(
        state.queueIndex,
        plugin,
        item,
        recognized: song,
      );
    } catch (_) {
      // 插件列表暂不可用时，不影响播放和识曲结果展示。
    }
  }

  Future<void> _loadBilibiliAutoLyrics(
    int index,
    EnabledMusicPlugin plugin,
    QueueItem item, {
    BilibiliRecognizedSong? recognized,
  }) async {
    if (state.current?.path != item.path ||
        state.queueIndex != index ||
        state.current?.lyricsRaw?.trim().isNotEmpty == true) {
      return;
    }
    final request = (_playRequestId, item.path);
    if (_bilibiliAutoLyricsInFlight == request ||
        (recognized == null && _bilibiliAutoLyricsAttempt == request)) return;
    _bilibiliAutoLyricsAttempt = request;
    _bilibiliAutoLyricsInFlight = request;
    final revision = _lyricsChoiceRevision;
    bool stillCurrent() =>
        mounted &&
        request.$1 == _playRequestId &&
        revision == _lyricsChoiceRevision &&
        state.queueIndex == index &&
        state.current?.path == item.path;

    try {
      final prefs = await SharedPreferences.getInstance();
      if (!stillCurrent() ||
          (prefs.getStringList(_bilibiliAutoLyricsOptOutKey) ?? []).contains(item.path) ||
          await rememberedLyricsAssociation(item.path) != null ||
          !stillCurrent()) {
        return;
      }
      final result = await bilibiliLyricsOptions(
        item,
        plugin: plugin,
        recognized: recognized,
      ).winner;
      if (!stillCurrent() || result == null) return;

      await setCurrentLyrics(
        result.candidate.lyrics,
        association: RememberedLyricsAssociation(
          source: 'bilibili-auto',
          pluginName: result.candidate.source,
          title: result.title,
          artist: result.artist,
          durationMs: result.durationMs,
        ),
      );
      if (mounted &&
          request.$1 == _playRequestId &&
          revision + 1 == _lyricsChoiceRevision &&
          state.current?.path == item.path) {
        _publishNotice('已自动识别并关联歌词', success: true);
      }
    } catch (_) {
      // 识曲和歌词搜索均不阻塞播放。
    } finally {
      if (_bilibiliAutoLyricsInFlight == request) {
        _bilibiliAutoLyricsInFlight = null;
      }
      if (stillCurrent()) {
        _markLyricsAttemptedForPath(index, item.path);
      }
    }
  }

  BilibiliLyricsSearch bilibiliLyricsOptions(
    QueueItem item, {
    EnabledMusicPlugin? plugin,
    BilibiliRecognizedSong? recognized,
  }) {
    final cached = _bilibiliLyricsSearches.remove(item.path);
    if (cached != null) {
      _bilibiliLyricsSearches[item.path] = cached;
      return cached;
    }
    final search = BilibiliLyricsSearch();
    _bilibiliLyricsSearches[item.path] = search;
    if (_bilibiliLyricsSearches.length > 8) {
      _bilibiliLyricsSearches.remove(_bilibiliLyricsSearches.keys.first);
    }
    unawaited(_collectBilibiliLyrics(item, search, plugin, recognized));
    return search;
  }

  Future<void> _collectBilibiliLyrics(
    QueueItem item,
    BilibiliLyricsSearch search,
    EnabledMusicPlugin? plugin,
    BilibiliRecognizedSong? recognized,
  ) async {
    bool isCurrent() => mounted && state.current?.path == item.path;
    final duration = state.current?.path == item.path && state.duration > 0
        ? (state.duration * 1000).round()
        : item.durationMs;
    try {
      final runtime = _ref.read(pluginRuntimeProvider);
      final song = recognized ?? await runtime.getBilibiliRecognizedSong(
        item.pluginData ?? const {},
        path: item.path,
      );
      if (!isCurrent() || song == null || song.artist.isEmpty) return;
      final plugins = await _ref.read(enabledMusicPluginsProvider.future);
      if (!isCurrent()) return;
      final source = plugin ?? plugins
          .where((plugin) => plugin.id == bilibiliProPluginId)
          .firstOrNull;
      if (source == null) return;
      await _findBilibiliLyrics(
        runtime, source, item, song, duration, plugins, search, isCurrent,
      );
    } catch (_) {
      // 手动面板仍可使用已有备选，识曲失败可在下次打开时重试。
    } finally {
      search.finish();
      if (search.value.isEmpty &&
          identical(_bilibiliLyricsSearches[item.path], search)) {
        _bilibiliLyricsSearches.remove(item.path);
      }
    }
  }

  Future<void> _findBilibiliLyrics(
    PluginRuntimeService runtime,
    EnabledMusicPlugin plugin,
    QueueItem item,
    BilibiliRecognizedSong song,
    int durationMs,
    List<EnabledMusicPlugin> plugins,
    BilibiliLyricsSearch search,
    bool Function() stillCurrent,
  ) async {
    final timed = RegExp(r'\[\d{1,3}:\d{2}|\[\d+,\d+\]|<\d{1,3}:\d{2}');
    Future<BilibiliLyricsCandidate?> readLyrics(
      EnabledMusicPlugin source,
      Map<String, dynamic> track,
      String label,
      Duration timeout, {
      int? matchedDurationMs,
      bool primary = false,
    }) async {
      try {
        final lyrics = await runtime.getLyrics(source, track).timeout(timeout);
        if (!timed.hasMatch(lyrics)) return null;
        var translated = false;
        try {
          translated = bilibiliLyricsPayloadHasTranslation(
            await parseLyrics(rawLyrics: lyrics),
          );
        } catch (_) {
          // 解析失败时仍保留能用的同步歌词候选。
        }
        final candidate = (lyrics: lyrics, source: label, translated: translated);
        if (stillCurrent()) {
          search.offer(
            (
              candidate: candidate,
              title: song.title,
              artist: song.artist,
              durationMs: matchedDurationMs ?? durationMs,
            ),
            durationMatched: durationMs > 0,
            primary: primary,
          );
        }
        return candidate;
      } catch (_) {
        return null;
      }
    }

    final primary = readLyrics(
      plugin,
      {
        ...?item.pluginData,
        'durationMs': durationMs,
        'bilibiliRecognizedSong': {'title': song.title, 'artist': song.artist},
      },
      '网易云音乐',
      const Duration(seconds: 16),
      primary: true,
    );

    final List<EnabledMusicPlugin> others;
    try {
      others = bilibiliLyricsFallbackPlugins(
        plugins,
        overrides: await _ref.read(pluginKindOverridesProvider.future),
        kindOrder: await _ref.read(pluginKindOrderProvider.future),
      );
    } catch (_) {
      await primary;
      return;
    }
    const batchSize = 4;
    final fallbackWatch = Stopwatch()..start();
    Duration timeLeft() {
      final remaining = const Duration(seconds: 24) - fallbackWatch.elapsed;
      const perRequest = Duration(seconds: 5);
      return remaining < perRequest ? remaining : perRequest;
    }

    Future<void> searchPlugin(EnabledMusicPlugin candidate) async {
      try {
        final songs = await runtime.search(candidate, song.searchQuery)
            .timeout(timeLeft());
        var checked = 0;
        for (final track in songs) {
          if (pluginLyricsSongMatchScore(
                title: song.title,
                artist: song.artist,
                candidateTitle: track.title,
                candidateArtist: track.artist,
              ) != 100 ||
              (durationMs > 0 &&
                  (track.durationMs <= 0 ||
                      (track.durationMs - durationMs).abs() > max(8000, durationMs * .05)))) {
            continue;
          }
          final timeout = timeLeft();
          if (!stillCurrent() ||
              timeout <= Duration.zero ||
              checked >= 2 ||
              (checked > 0 && search.hasWinner)) {
            break;
          }
          checked++;
          final lyrics = await readLyrics(
            candidate, track.rawData, candidate.name, timeout,
            matchedDurationMs: track.durationMs,
          );
          if (lyrics?.translated == true) break;
        }
      } catch (_) {
        // 单个音源失败时保留其他音源已返回的候选。
      }
    }

    for (var i = 0; i < others.length && stillCurrent(); i += batchSize) {
      if (search.hasWinner || timeLeft() <= Duration.zero) break;
      await Future.wait(others.skip(i).take(batchSize).map(searchPlugin));
    }
    await primary;
  }

  Future<void> _loadPluginLyrics(
    int index,
    EnabledMusicPlugin plugin,
    QueueItem item,
  ) async {
    if (plugin.id == bilibiliProPluginId) {
      await _loadBilibiliAutoLyrics(index, plugin, item);
      return;
    }
    if (item.pluginData == null) return;
    try {
      final lyrics = await _ref
          .read(pluginRuntimeProvider)
          .getLyrics(plugin, item.pluginData!);
      if (index >= 0 &&
          index < state.queue.length &&
          state.queue[index].path == item.path) {
        if (lyrics.trim().isNotEmpty) {
          _updateQueueLyrics(index, lyrics);
        } else {
          _markLyricsAttempted(index);
        }
        _schedulePersistSession();
      }
    } catch (_) {
      if (index >= 0 &&
          index < state.queue.length &&
          state.queue[index].path == item.path) {
        _markLyricsAttempted(index);
        _schedulePersistSession();
      }
    }
  }

  Future<void> _loadLxLyrics(
    int index,
    String path,
    Map<String, dynamic> songInfo,
  ) async {
    try {
      final source = songInfo['source']?.toString().trim() ?? '';
      if (source.isEmpty) {
        _markLyricsAttemptedForPath(index, path);
        return;
      }
      final response = await fetchLyricFromSource(
        source: source,
        songInfoJson: jsonEncode(songInfo),
      ).timeout(const Duration(seconds: 25));
      if (response.trim().isEmpty || response.trim() == 'null') {
        _markLyricsAttemptedForPath(index, path);
        return;
      }
      final decoded = jsonDecode(response);
      if (decoded is! Map) {
        _markLyricsAttemptedForPath(index, path);
        return;
      }
      final lyrics = buildLxLyricsRaw(Map<String, dynamic>.from(decoded));
      if (lyrics.isEmpty) {
        _markLyricsAttemptedForPath(index, path);
        return;
      }
      if (index >= 0 &&
          index < state.queue.length &&
          state.queue[index].path == path) {
        _updateQueueLyrics(index, lyrics);
        _schedulePersistSession();
      }
    } catch (_) {
      // LX 歌词属于附加能力，失败时不影响已经开始的音频播放。
      _markLyricsAttemptedForPath(index, path);
    }
  }

  Future<void> _loadLocalLyrics(int index, String path) async {
    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      final lyrics = await getSongLyrics(dbPath: dbPath, path: path);
      if (index < 0 ||
          index >= state.queue.length ||
          state.queue[index].path != path) {
        return;
      }
      if (lyrics.trim().isNotEmpty) {
        _updateQueueLyrics(index, lyrics);
      } else {
        _markLyricsAttempted(index);
      }
      _schedulePersistSession();
    } catch (_) {
      _markLyricsAttemptedForPath(index, path);
    }
  }

  /// 进入播放详情页时主动完成一次歌词探测，不依赖歌词页是否已经滑到。
  /// 网络歌曲、LX 音源和本地歌曲分别走各自的歌词来源；没有歌词时也会
  /// 标记为已探测，交给详情页提示用户在歌词页关联歌词。
  /// 5536 前自动拉取的歌词把翻译/罗马音行直接拼在主词后（无哨兵分段），
  /// Rust 解析器在 yrc/qrc 增强主词胜出时会整体丢弃这类行——升级前已缓存
  /// 队列的设备（如长期测试机）表现为外文歌有原文无翻译。判断当前歌曲：
  /// 已有歌词缺哨兵分段且未手动关联歌词 → 允许重新拉取刷新（会话内每首
  /// 只尝试一次，避免音源本身无翻译时反复请求）。
  static const _kTranslationSentinel = '<!--xym:track:translation-->';
  static const _kRomanizationSentinel = '<!--xym:track:romanization-->';
  final Set<String> _staleLyricsRefreshTried = {};

  Future<bool> _shouldRefreshStaleLyrics(int index) async {
    if (index < 0 || index >= state.queue.length) return false;
    final item = state.queue[index];
    final raw = item.lyricsRaw?.trim() ?? '';
    if (raw.isEmpty) return false;
    if (raw.contains(_kTranslationSentinel) ||
        raw.contains(_kRomanizationSentinel)) {
      return false;
    }
    if (_staleLyricsRefreshTried.contains(item.path)) return false;
    try {
      final remembered = await _loadRememberedLyrics(item.path);
      if (remembered != null && remembered.trim().isNotEmpty) return false;
    } catch (_) {
      // 关联记录读取失败时按未关联处理，允许刷新。
    }
    _staleLyricsRefreshTried.add(item.path);
    return true;
  }

  Future<void> ensureCurrentLyricsChecked() async {
    final index = state.queueIndex;
    final item = state.current;
    if (item == null || index < 0) return;
    final hasLyrics = item.lyricsRaw?.trim().isNotEmpty == true;
    var refreshStale = false;
    if (hasLyrics) {
      refreshStale = await _shouldRefreshStaleLyrics(index);
      if (!refreshStale) return;
    } else if (item.lyricsAttempted && item.pluginId != bilibiliProPluginId) {
      return;
    }

    switch (playbackSourceTypeFor(item)) {
      case PlaybackSourceType.localFile:
        // 本地歌词无翻译来源，旧格式刷新没有意义。
        if (refreshStale) return;
        await _loadLocalLyrics(index, item.path);
      case PlaybackSourceType.plugin:
        final pluginData = item.pluginData;
        if (pluginData == null || pluginData.isEmpty) {
          if (!refreshStale) _markLyricsAttemptedForPath(index, item.path);
          return;
        }
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        final plugin = plugins
            .where((candidate) => candidate.id == item.pluginId)
            .firstOrNull;
        if (plugin == null) {
          if (!refreshStale) _markLyricsAttemptedForPath(index, item.path);
          return;
        }
        await _loadPluginLyrics(index, plugin, item);
      case PlaybackSourceType.lx:
        final raw = item.pluginData?['lx'];
        if (raw is Map) {
          await _loadLxLyrics(index, item.path, Map<String, dynamic>.from(raw));
        } else {
          if (!refreshStale) _markLyricsAttemptedForPath(index, item.path);
        }
      case PlaybackSourceType.networkUrl:
        if (!refreshStale) _markLyricsAttemptedForPath(index, item.path);
    }
  }

  void _markLyricsAttemptedForPath(int index, String path) {
    if (index < 0 ||
        index >= state.queue.length ||
        state.queue[index].path != path) {
      return;
    }
    _markLyricsAttempted(index);
    _schedulePersistSession();
  }

  void _markLyricsAttempted(int index) {
    if (index < 0 || index >= state.queue.length) return;
    final queue = [...state.queue];
    queue[index] = queue[index].copyWith(lyricsAttempted: true);
    state = state.copyWith(
      queue: queue,
      current: index == state.queueIndex ? queue[index] : state.current,
    );
    // 歌词探测完成（确认无歌词）需要把歌词状态补推给通知栏/蓝牙歌词，
    // 否则通知栏会一直停留在「歌词加载中」占位而不会切换到「暂无歌词」。
    if (index == state.queueIndex) {
      _requestDesktopLyricsSync(immediate: true);
    }
  }

  String _friendlyPlaybackError(Object error) {
    if (error is _LocalPlaybackException) return error.message;
    var message = error.toString().replaceFirst('Exception: ', '').trim();
    if (message.contains('Source error') ||
        message.contains('PlayerException')) {
      // 保留底层错误关键详情（错误码 / HTTP 状态 / host），不再整体吞掉：
      // 网盘直链播放失败的根因（403 防盗链 / 404 过期 / 证书 / 超时）
      // 只有从这里才能定位（用户要求透出详细失败信息）。
      final compact = message.replaceAll(RegExp(r'\s+'), ' ');
      final detail =
          compact.length > 180 ? '${compact.substring(0, 180)}…' : compact;
      message = '音频地址无法播放或已经失效（$detail）';
    }
    return message.isEmpty ? '歌曲播放失败，请重试' : message;
  }

  bool _isUnsupportedQualityError(Object error) {
    final message = error.toString().toLowerCase();
    return message.contains('不支持') &&
        (message.contains('音质') || message.contains('quality'));
  }

  /// 根据“播放失败后”设置决定是停在当前歌曲还是自动尝试下一首。
  /// 队列只有一首歌时不自动重试，避免同一首失败歌曲无限循环。
  Future<void> _handlePlaybackFailure(
    Object error, {
    required int requestId,
    required int queueIndex,
  }) async {
    if (requestId != _playRequestId ||
        queueIndex < 0 ||
        queueIndex >= state.queue.length) {
      return;
    }
    // errorStream 与 play() Future 可能同时报告同一个错误，避免重复切歌。
    final failureKey = '$requestId:$queueIndex';
    if (_lastFailureKey == failureKey) return;

    // 有些插件会先返回一个看似有效的 URL，真正开始播放时才返回
    // “不支持 super 音质”。这类错误无法在解析阶段发现，先按 320k
    // 重试当前歌曲（仅本曲生效，不改全局默认音质），避免误跳到下一首。
    final currentQuality = state.currentQuality.trim();
    final originalAudio =
        currentQuality == bilibiliOriginalAudioQuality ||
        _usesBilibiliOriginalAudio(state.queue[queueIndex]);
    if (!originalAudio &&
        _isUnsupportedQualityError(error) &&
        currentQuality.isNotEmpty &&
        currentQuality.toLowerCase() != '320k') {
      _lastFailureKey = failureKey;
      if (requestId != _playRequestId || state.queueIndex != queueIndex) {
        return;
      }
      await _playAt(queueIndex, qualityOverride: '320k');
      return;
    }
    _lastFailureKey = failureKey;
    _consecutivePlaybackFailures += 1;
    // 【P0-3】失败即回收：失败-重试循环里旧实例不会被释放——播放器重建的
    // 判据是「连续播放满 [_rebuildAfterPlay]」，而失败循环里这个计时永远
    // 攒不满，ExoPlayer 的 loader / HttpDataSource / 解码残留只增不减。
    // 这里先停掉当前实例（此刻本就无播放，stop 无副作用），重试过一次后
    // 再彻底释放并重建播放器，让后续重试从干净链路开始。
    try {
      await _player.stop().timeout(const Duration(seconds: 2));
    } catch (_) {
      // stop 失败/超时不影响后续策略链，旧实例交由重建路径回收。
    }
    if (_playbackRetryAttempts >= 1 && !_rebuildingPlayer) {
      await _releasePlayerForMemory();
    }
    if (requestId != _playRequestId) return;
    // 无网络或在线音源获取失败：优先在本地（下载目录、本地曲库）找
    // 同名歌曲替代，找到则直接自动切换播放并弹通知提示（不再弹“本地
    // 替代”提案询问），找不到才按播放失败设置停止或跳下一首。
    QueueItem? failedItem;
    if (queueIndex < state.queue.length) {
      failedItem = state.queue[queueIndex];
      // 仅对在线音源（插件/洛雪/网络直链）做本地替代。失败项本身已是本地
      // 文件时不再替换：本地文件播不了再换成另一个同名本地文件同样播不了，
      // 只会形成「失败→替换→再失败」的死循环，拖死主 isolate 并耗尽内存。
      // 本地文件失败直接落到后续策略（重试/换源/下一首/暂停）。
      if (playbackSourceTypeFor(failedItem) != PlaybackSourceType.localFile) {
        // 优先复用此前自动回退保存的本地替代（文件仍在时生效），免去
        // 每次重新搜索本地曲库；没有可复用记录时再现场搜索。
        var localReplacement = await _loadAutoLocalReplacement(failedItem.path);
        if (requestId != _playRequestId) return;
        localReplacement ??= await _findLocalReplacement(failedItem);
        if (requestId != _playRequestId) return;
        if (localReplacement != null) {
          await _autoRelinkToLocal(
            queueIndex: queueIndex,
            original: failedItem,
            replacement: localReplacement,
          );
          return;
        }
      }
    }
    final settings = _ref.read(settingsProvider).valueOrNull;
    final retryLimit = settings?.playbackRetryCount ?? 1;
    final switchLimit = settings?.playbackSwitchSourceCount ?? 2;
    final priority = settings?.playbackFailurePriority ??
        kDefaultPlaybackFailurePriority;
    state = state.copyWith(
      isPlaying: false,
      isLoading: false,
      errorMessage: _friendlyPlaybackError(error),
    );
    // 优先重试：网络抖动导致的偶发失败，直接重试当前歌（原音源）。
    if (failedItem != null && _failureStrategyPath != failedItem.path) {
      _failureStrategyPath = failedItem.path;
      _playbackRetryAttempts = 0;
      _playbackSwitchAttempts = 0;
      _switchAttemptedPluginIds.clear();
      _qualityDropAttemptedTiers.clear();
    }
    if (retryLimit > 0 && _playbackRetryAttempts < retryLimit) {
      _playbackRetryAttempts += 1;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (requestId != _playRequestId || state.queueIndex != queueIndex) {
        return;
      }
      // 重试沿用本曲当前档位：本曲若已因「不支持 super 音质」降到 320k，
      // 这里再回退到全局默认音质只会把同一个必然失败的档位重新试一遍。
      final retryQuality = state.currentQuality.trim();
      await _playAt(
        queueIndex,
        qualityOverride: retryQuality.isEmpty ? null : retryQuality,
      );
      return;
    }
    // 策略优先级：降低音质 → 换源播放 → 跳下一首 → 暂停播放（可排序）。
    for (final step in priority) {
      switch (step) {
        case PlaybackFailureStep.lowerQuality:
          if (originalAudio ||
              failedItem == null ||
              playbackSourceTypeFor(failedItem) != PlaybackSourceType.plugin) {
            break;
          }
          final nextTier = _nextLowerQualityTier();
          if (nextTier == null) break;
          _qualityDropAttemptedTiers.add(nextTier);
          if (requestId != _playRequestId || state.queueIndex != queueIndex) {
            return;
          }
          _publishNotice(
            '当前音质播放失败，自动降到「${qualityDisplayLabel(nextTier)}」重试',
          );
          // 降档仅对本曲生效（qualityOverride 覆盖解析音质并同步 UI），
          // 不写全局默认音质；再失败会回到本策略链逐档下降（已试档位
          // 会被 _qualityDropAttemptedTiers 跳过）。
          state = state.copyWith(currentQuality: nextTier);
          if (requestId != _playRequestId || state.queueIndex != queueIndex) {
            return;
          }
          await _playAt(queueIndex, qualityOverride: nextTier);
          return;
        case PlaybackFailureStep.switchSource:
          if (failedItem == null ||
              switchLimit <= 0 ||
              _playbackSwitchAttempts >= switchLimit) {
            break;
          }
          _playbackSwitchAttempts += 1;
          final currentPluginId = failedItem.pluginId;
          if (currentPluginId != null && currentPluginId.isNotEmpty) {
            _switchAttemptedPluginIds.add(currentPluginId);
          }
          try {
            final replacement = await _findPluginReplacement(
              failedItem,
              excludePluginIds: _switchAttemptedPluginIds,
            );
            if (replacement == null) break;
            if (requestId != _playRequestId ||
                queueIndex < 0 ||
                queueIndex >= state.queue.length ||
                state.queue[queueIndex].path != failedItem.path) {
              return;
            }
            _publishNotice('音源不可用，已自动换源到「${replacement.pluginName}」');
            await switchSource(failedItem.path, replacement.item);
            return;
          } catch (_) {
            // 换源失败继续尝试下一档策略。
          }
        case PlaybackFailureStep.playNext:
          if (state.queue.length <= 1) break;
          // 连败熔断：连续多首失败（后端限流/断网/音源整体故障）时继续
          // 自动切下一首只会把请求风暴扩散到整张队列，停止自动切换，
          // 保留最后一首的错误提示等用户手动处理。
          if (_consecutivePlaybackFailures >= _maxConsecutivePlaybackFailures) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
          if (requestId != _playRequestId || state.queueIndex != queueIndex) {
            return;
          }
          final nextIndex = _pickNextIndex();
          if (nextIndex < 0 || nextIndex == queueIndex) break;
          await _playAt(nextIndex);
          return;
        case PlaybackFailureStep.pause:
          return;
      }
    }
  }

  /// 起播成功后清空播放失败策略计数（重试/换源/已试音源/降音质档位）。
  void _resetFailureStrategyCounters() {
    _failureStrategyPath = '';
    _playbackRetryAttempts = 0;
    _playbackSwitchAttempts = 0;
    _switchAttemptedPluginIds.clear();
    _qualityDropAttemptedTiers.clear();
    _autoRelinkAttempts = 0;
  }

  /// “降低音质”步骤：从当前档位往下（qualityTierRank）找第一个尚未
  /// 尝试过的更低标准档；已到最低档或全部试过返回 null（本步骤放弃，
  /// 落到策略列表的下一档）。
  String? _nextLowerQualityTier() {
    const tiersByRankDesc = <String>[
      'master',
      'atmos_pro',
      'atmos_plus',
      'atmos',
      'dolby',
      'dts',
      'vinyl',
      'hires',
      'flac24bit',
      'flac',
      '320k',
      '192k',
      '128k',
      '96k',
    ];
    final currentQuality = state.currentQuality.trim();
    var currentRank = qualityTierRank(
      currentQuality.isEmpty ? '320k' : currentQuality,
    );
    for (final tier in tiersByRankDesc) {
      if (qualityTierRank(tier) >= currentRank) continue;
      if (_qualityDropAttemptedTiers.contains(tier)) continue;
      return tier;
    }
    return null;
  }

  Future<void> _addToRecentHistory(QueueItem item) async {
    try {
      await rememberRecentSongSnapshot(
        RecentSongSnapshot(
          path: item.path,
          title: item.title,
          artist: item.artist,
          album: item.album,
          durationMs: item.durationMs,
          playedAt: DateTime.now().millisecondsSinceEpoch,
          pluginId: item.pluginId,
          pluginData: item.pluginData,
          coverUrl: item.coverUrl,
        ),
      );
    } catch (_) {
      // 快照写入失败时，本地歌曲仍可依靠曲库记录显示。
    }

    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      await statsAddToHistory(dbPath: dbPath, songPath: item.path);
      _ref.read(recentHistoryRevisionProvider.notifier).state++;
    } catch (_) {
      // 播放历史属于附加能力，数据库异常时保持播放器可用。
    }
  }

  void _beginStatsSession(QueueItem item, {int initialPositionMs = 0}) {
    _statsSessionPath = item.path;
    // Dart 的 int 和 SQLite 的 INTEGER 都是 64 位（在 Android/iOS 上不会
    // 因播放超过 2^31 毫秒而溢出）。旧代码把恢复位置硬限制在 2^31 ms，
    // 恰好约 35.8 分钟，长时间播放/恢复时会造成排行榜时长停止累计。
    _statsRecordedPositionMs = initialPositionMs < 0 ? 0 : initialPositionMs;
    _statsPlayEventRecorded = false;
    // 新会话重新起算墙钟窗口。
    _statsLastFlushElapsedMs = _statsWallClock.elapsedMilliseconds;
  }

  int _statsPositionMs(PlaybackState snapshot) {
    var positionMs = (snapshot.position * 1000).round();
    // 只有播放器音源已明确属于当前切歌请求时才读取原生进度。切歌/换音质
    // 的异步过程中，just_audio 可能暂时仍返回上一首的 position，直接取
    // max 会把旧歌曲的大段进度误记到新歌曲，进而放大排行榜时长。
    if (snapshot.current?.path == state.current?.path &&
        _preparedSourceRequestId == _playRequestId) {
      final playerPositionMs = _player.position.inMilliseconds;
      final statePositionMs = (snapshot.position * 1000).round();
      // positionStream 最多只会滞后约一个采样周期；差距过大通常意味着
      // 原生播放器仍在切源或刚刚切换，宁可等待下一次刷写也不采用它。
      if (playerPositionMs >= statePositionMs &&
          playerPositionMs - statePositionMs <= 2000) {
        positionMs = max(positionMs, playerPositionMs);
      }
    }
    final video = VideoPlaybackSession.controller;
    if (video != null && VideoPlaybackSession.isFor(snapshot.current?.path)) {
      positionMs = max(positionMs, video.value.position.inMilliseconds);
    }
    final item = snapshot.current;
    final durationMs = item != null && item.durationMs > 0
        ? item.durationMs
        : (snapshot.duration * 1000).round();
    if (durationMs > 0) positionMs = min(positionMs, durationMs);
    return max(0, positionMs);
  }

  void _enqueueStatsChunk(
    QueueItem item,
    PlaybackState snapshot,
    int listenedMs,
    bool countAsPlay,
  ) {
    if (listenedMs <= 0) return;
    final payload = jsonEncode({
      'songPath': item.path,
      'listenedMs': listenedMs,
      'durationMs': item.durationMs > 0
          ? item.durationMs
          : (snapshot.duration * 1000).round(),
      'title': item.title,
      'artist': item.artist,
      'album': item.album,
      'countAsPlay': countAsPlay,
    });
    _statsWriteChain = _statsWriteChain.then((_) async {
      try {
        final dbPath = await _ref.read(dbPathProvider.future);
        await statsRecordPlay(dbPath: dbPath, payloadJson: payload);
        // 落库成功后把最新时长同步到云端排行榜（内部有 60s 节流）。
        // 此前上报只挂在首页日榜 provider 的构建里，用户长时间停留在
        // 播放页不动首页时，云端时长会一直停在旧值。
        unawaited(uploadListenStats(_ref));
      } catch (_) {
        // 统计失败不影响播放；下一次刷写继续尝试记录新增时长。
      }
    });
  }

  /// 将当前会话相对上次刷写的新增时长写入统计。
  void _flushPlaybackStats(PlaybackState snapshot) {
    final item = snapshot.current;
    if (item == null) return;
    // 先结算墙钟窗口：无论本次走哪个分支（含早退），下一次结算的
    // 上限都从现在重新起算。上限按最高 3 倍速 + 15s 容差估算——
    // 定时刷写周期为 15s，正常增量远小于上限，不会被误伤。
    final nowElapsedMs = _statsWallClock.elapsedMilliseconds;
    final wallCapMs = (nowElapsedMs - _statsLastFlushElapsedMs) * 3 + 15000;
    _statsLastFlushElapsedMs = nowElapsedMs;
    // 已暂停且没有正在播放的原生音频时，不会产生新的听歌时长。过滤这类
    // 调用可避免暂停期间残留的 position 被重复结算。
    if (!snapshot.isPlaying && !_player.playing) return;
    if (_statsSessionPath != item.path) {
      _beginStatsSession(item);
    }
    final positionMs = _statsPositionMs(snapshot);
    if (positionMs < 500) return;

    // just_audio 的单曲循环可能在原生层直接把 position 从末尾跳回 0，
    // 不一定经过 ProcessingState.completed。先补齐上一轮的尾部，再开启
    // 新一轮会话，避免循环播放时后续时长全部被当成负增量丢弃。
    if (positionMs + 1000 < _statsRecordedPositionMs) {
      final durationMs = item.durationMs > 0
          ? item.durationMs
          : (snapshot.duration * 1000).round();
      // 尾部时长同样受墙钟钳制：时长元数据错误（在线源可能返回数小时）
      // 或脏回跳（熄屏恢复进度归零）时，避免一次结算记出数小时。
      final tailMs = min(
        max(0, durationMs - _statsRecordedPositionMs),
        wallCapMs,
      );
      if (tailMs > 0) {
        _enqueueStatsChunk(item, snapshot, tailMs, !_statsPlayEventRecorded);
      }
      _statsRecordedPositionMs = positionMs;
      _statsPlayEventRecorded = false;
      return;
    }

    final deltaMs = min(positionMs - _statsRecordedPositionMs, wallCapMs);
    if (deltaMs <= 0) return;

    _statsRecordedPositionMs = positionMs;
    final countAsPlay = !_statsPlayEventRecorded;
    _statsPlayEventRecorded = true;
    _enqueueStatsChunk(item, snapshot, deltaMs, countAsPlay);
  }

  void _flushCurrentPlaybackStats() {
    _flushPlaybackStats(state);
  }

  Future<void> setCurrentLyrics(
    String lyrics, {
    RememberedLyricsAssociation? association,
  }) async {
    final index = state.queueIndex;
    if (lyrics.trim().isEmpty || index < 0 || index >= state.queue.length) {
      return;
    }
    final item = state.queue[index];
    _lyricsChoiceRevision++;
    _updateQueueLyrics(index, lyrics);
    await _queueLyricsAssociationWrite(() async {
      await _saveRememberedLyrics(item.path, lyrics);
      if (association != null) {
        await _saveRememberedLyricsAssociation(
          item.path,
          association,
          item.lyricsRaw ?? '',
        );
      }
    });
    if (mounted) await _persistSession();
  }

  /// 取消关联并恢复原歌词。主动取消时保留用户选择，避免自动重新关联。
  Future<void> clearCurrentLyricsAssociation() async {
    final item = state.current;
    if (item == null) return;
    final revision = ++_lyricsChoiceRevision;
    String? original;
    await _queueLyricsAssociationWrite(() async {
      if (item.pluginId == bilibiliProPluginId) {
        final prefs = await SharedPreferences.getInstance();
        final paths = [...?prefs.getStringList(_bilibiliAutoLyricsOptOutKey)]
          ..remove(item.path)
          ..add(item.path);
        await prefs.setStringList(
          _bilibiliAutoLyricsOptOutKey,
          paths.length > 150 ? paths.sublist(paths.length - 150) : paths,
        );
      }
      original = await _removeRememberedLyricsAssociation(item.path);
    });
    if (!mounted || revision != _lyricsChoiceRevision ||
        state.current?.path != item.path) return;
    final index = state.queueIndex;
    if (index < 0 || index >= state.queue.length) return;
    final restoredLyrics = original?.trim() ?? '';
    final queue = [...state.queue];
    queue[index] = item.copyWith(
      lyricsRaw: restoredLyrics.isEmpty ? null : restoredLyrics,
      clearLyricsRaw: restoredLyrics.isEmpty,
      lyricsAttempted: restoredLyrics.isNotEmpty || item.pluginId == bilibiliProPluginId,
    );
    state = state.copyWith(queue: queue, current: queue[index]);
    if (playbackSourceTypeFor(item) == PlaybackSourceType.localFile &&
        !item.path.startsWith('content://')) {
      try {
        final sidecarPath = p.setExtension(item.path, '.lrc');
        if (restoredLyrics.isEmpty) {
          final sidecar = File(sidecarPath);
          if (await sidecar.exists()) await sidecar.delete();
        } else {
          await saveSongLyrics(
            path: item.path,
            lyrics: restoredLyrics,
            source: LyricsStorageSource.sidecar,
          );
        }
      } catch (_) {
        // 恢复歌词文件失败时仍保留内存中的默认歌词，不能影响播放。
      }
    }
    await _persistSession();
    if (restoredLyrics.isEmpty && item.pluginId != bilibiliProPluginId) {
      await ensureCurrentLyricsChecked();
    }
  }

  Future<void> setCurrentQuality(String quality) async {
    final normalized = quality.trim();
    if (normalized.isEmpty) return;
    // 手动切音质仅对当前歌曲生效（preferredQualityOverride），不再
    // 改写设置里的「在线默认音质」——默认音质只在设置页修改，每次
    // 切歌都按默认音质重新解析，避免上一首的音质被带进下一首。
    final item = state.current;
    final index = state.queueIndex;
    if (item == null ||
        index < 0 ||
        playbackSourceTypeFor(item) == PlaybackSourceType.localFile) {
      return;
    }

    // 视频播放期间切换音质时，先结束临时视频会话并退出媒体桥接。
    // 否则视频画面自带的伴音会与新解析的音频流（且已恢复音量）同时
    // 播放，出现两路声音。
    if (VideoPlaybackSession.controller != null) {
      await VideoPlaybackSession.stopForTrackAction();
      await disableVideoMediaBridge();
    }

    final requestId = ++_playRequestId;
    _preparedSourceRequestId = null;
    final position = state.position;
    final wasPlaying = state.isPlaying;
    _manualPause = true;
    state = state.copyWith(isLoading: true, errorMessage: null);
    try {
      await _player.stop();
      await _prepareAudioSource(
        item,
        queueIndex: index,
        preferredQualityOverride: normalized,
        requestId: requestId,
      );
      if (requestId != _playRequestId) return;
      _preparedSourceRequestId = requestId;
      _consecutivePlaybackFailures = 0;
      _resetFailureStrategyCounters();
      await _writeClockVolume();
      await seek(position);
      _manualPause = !wasPlaying;
      if (wasPlaying) _startPlayback(requestId, item.path);
      if (requestId == _playRequestId) {
        state = state.copyWith(
          isLoading: false,
          errorMessage: null,
          currentQuality: normalized,
        );
      }
    } catch (error, stackTrace) {
      if (requestId != _playRequestId) return;
      debugPrint('切换播放音质失败：$error');
      debugPrintStack(stackTrace: stackTrace);
      state = state.copyWith(
        isPlaying: false,
        isLoading: false,
        errorMessage: _friendlyPlaybackError(error),
      );
    }
    _schedulePersistSession();
  }

  Future<PlaybackDownloadSource> resolveCurrentDownloadSource(
    String quality,
  ) async {
    final item = state.current;
    if (item == null) throw Exception('当前没有正在播放的歌曲');
    return resolveDownloadSourceFor(item, quality);
  }

  Future<String> downloadSongWithProgress({
    required QueueItem item,
    required String quality,
    required PlaybackDownloadSource source,
    required String destPath,
    required DownloadProgressSink sink,
  }) {
    final bilibili =
        source.refreshWhenForbidden || _usesBilibiliOriginalAudio(item);
    Future<String> download(PlaybackDownloadSource media) => trackDownloadProgress(
      sink: sink,
      url: media.url,
      headers: media.headers,
      destPath: destPath,
      probeSize: !bilibili,
      download: () => downloadOnlineSong(
        url: media.url,
        destPath: destPath,
        ekey: media.ekey,
        headersJson: jsonEncode(media.headers),
      ),
    );
    if (!bilibili) return download(source);
    return downloadWithRefreshedLink(
      source: source,
      download: download,
      refresh: () => resolveDownloadSourceFor(
        item,
        quality,
        includeLyrics: false,
      ).timeout(const Duration(seconds: 30)),
      sameSource: (first, next) =>
          first.url == next.url && mapEquals(first.headers, next.headers),
      isCancelled: sink.isCancelled,
    );
  }

  /// Resolve a downloadable source without changing the current playback item.
  /// This is used by playlist batch downloads so downloading does not interrupt playback.
  Future<PlaybackDownloadSource> resolveDownloadSourceFor(
    QueueItem item,
    String quality, {
    bool includeLyrics = true,
  }) async {
    final preferredQuality = quality.trim().isEmpty ? '320k' : quality.trim();
    switch (playbackSourceTypeFor(item)) {
      case PlaybackSourceType.plugin:
        final data = item.pluginData;
        if (data == null || data.isEmpty) throw Exception('歌曲缺少插件元数据');
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        final plugin = plugins
            .where((candidate) => candidate.id == item.pluginId)
            .firstOrNull;
        if (plugin == null) throw Exception('歌曲所属插件已停用或删除');
        final runtime = _ref.read(pluginRuntimeProvider);
        final bilibili = _usesBilibiliOriginalAudio(item) ||
            isBilibiliPluginSource(plugin);
        final source = await runtime.resolveMediaSource(
          plugin,
          data,
          preferredQuality: preferredQuality,
          bypassCache: bilibili,
        );
        // 列表歌曲在下载前通常没加载过歌词；音源解析没带歌词时
        // 主动请求一次 getLyric，保证「同时下载歌词」能落盘 .lrc。
        // 仅探测文件大小时跳过，避免为无关的歌词请求阻塞。
        var lyrics = includeLyrics ? source.lyrics : '';
        if (includeLyrics && !bilibili && lyrics.trim().isEmpty) {
          try {
            lyrics = await runtime
                .getLyrics(plugin, data)
                .timeout(const Duration(seconds: 20));
          } catch (_) {
            lyrics = '';
          }
        }
        return PlaybackDownloadSource(
          url: source.url,
          headers: source.headers,
          lyrics: lyrics,
          ekey: source.ekey,
          refreshWhenForbidden: bilibili,
        );
      case PlaybackSourceType.lx:
        final rawLx = item.pluginData?['lx'];
        if (rawLx is! Map) throw Exception('识曲结果缺少播放元数据');
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        // 洛雪插件自有歌曲只走洛雪命名空间，下载不并入 MusicFree 插件。
        final owned = await _resolveOwnedLxSource(
          item,
          Map<String, dynamic>.from(rawLx),
          plugins,
          preferredQuality: preferredQuality,
        );
        if (owned != null) {
          return PlaybackDownloadSource(
            url: owned.url,
            headers: owned.headers,
            lyrics: owned.lyrics,
            ekey: owned.ekey,
          );
        }
        final cached = await _resolveCachedRecognizedPlugin(
          item,
          plugins,
          preferredQuality: preferredQuality,
        );
        final source =
            cached ??
            await _firstRecognizedSource([
              _resolveRecognizedWithPlugins(
                item,
                plugins,
                preferredQuality: preferredQuality,
              ),
              _resolveRecognizedWithLx(
                Map<String, dynamic>.from(rawLx),
                plugins: plugins,
                preferredQuality: preferredQuality,
              ),
            ]).timeout(const Duration(seconds: 30), onTimeout: () => null);
        if (source == null) throw Exception('无法获取歌曲下载地址');
        return PlaybackDownloadSource(
          url: source.url,
          headers: source.headers,
          lyrics: source.lyrics,
          ekey: source.ekey,
        );
      case PlaybackSourceType.networkUrl:
        return PlaybackDownloadSource(url: item.path);
      case PlaybackSourceType.localFile:
        throw Exception('本地歌曲无需重复下载');
    }
  }

  Future<List<PluginLyricsOption>> findCurrentLyricsFromPlugins({
    String? query,
  }) async {
    final options = <PluginLyricsOption>[];
    await for (final progress in findCurrentLyricsFromPluginsProgress(
      query: query,
    )) {
      options.addAll(progress.options);
    }
    options.sort((a, b) => a.pluginName.compareTo(b.pluginName));
    return options;
  }

  Stream<PluginLyricsSearchProgress> findCurrentLyricsFromPluginsProgress({
    String? query,
  }) {
    late final StreamController<PluginLyricsSearchProgress> controller;
    var cancelled = false;
    controller = StreamController<PluginLyricsSearchProgress>(
      onCancel: () => cancelled = true,
    );

    Future<void> search() async {
      try {
        final item = state.current;
        if (item == null) return;
        final keyword =
            (query ??
                    createDefaultPluginLyricsSearchQuery(
                      item.title,
                      item.artist,
                    ))
                .trim();
        if (keyword.isEmpty) return;
        final plugins = await _ref.read(enabledMusicPluginsProvider.future);
        if (plugins.isEmpty) return;
        final runtime = _ref.read(pluginRuntimeProvider);
        var completed = 0;
        if (!cancelled && !controller.isClosed) {
          controller.add(
            PluginLyricsSearchProgress(
              options: const [],
              completedPlugins: 0,
              totalPlugins: plugins.length,
            ),
          );
        }

        Future<void> resolvePlugin(EnabledMusicPlugin plugin) async {
          List<PluginSearchSong> songs;
          try {
            songs = await runtime
                .search(plugin, keyword)
                .timeout(const Duration(seconds: 8));
          } catch (_) {
            songs = const [];
          }
          completed++;
          if (cancelled || controller.isClosed) return;
          controller.add(
            PluginLyricsSearchProgress(
              options: buildPluginLyricsSearchOptions(plugin, songs),
              completedPlugins: completed,
              totalPlugins: plugins.length,
            ),
          );
        }

        await Future.wait(plugins.map(resolvePlugin));
      } catch (error, stackTrace) {
        if (!cancelled && !controller.isClosed) {
          controller.addError(error, stackTrace);
        }
      } finally {
        if (!cancelled && !controller.isClosed) await controller.close();
      }
    }

    controller.onListen = () => unawaited(search());
    return controller.stream;
  }

  Future<PluginLyricsOption> loadLyricsForOption(
    PluginLyricsOption option,
  ) async {
    if (option.lyrics.trim().isNotEmpty) return option;
    final plugins = await _ref.read(enabledMusicPluginsProvider.future);
    final plugin = plugins
        .where((candidate) => candidate.id == option.pluginId)
        .firstOrNull;
    if (plugin == null) throw Exception('歌词插件已停用或删除');
    final lyrics = await _ref
        .read(pluginRuntimeProvider)
        .getLyrics(plugin, option.rawData)
        .timeout(const Duration(seconds: 20));
    if (lyrics.trim().isEmpty) throw Exception('该搜索结果没有返回歌词');
    return option.copyWith(lyrics: lyrics);
  }

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerTicker?.cancel();
    _sleepTimerTicker = null;
    if (duration == null || duration <= Duration.zero) {
      state = state.copyWith(sleepTimerEndsAt: null);
      return;
    }
    if (!isValidSleepTimerDuration(duration)) {
      throw ArgumentError.value(duration, 'duration', '定时时长必须在 30 秒至 12 小时之间');
    }
    final endsAt = DateTime.now().add(duration);
    state = state.copyWith(sleepTimerEndsAt: endsAt);
    // 定时关闭菜单会直接展示剩余时长。每秒推送一次状态，
    // 让弹窗右侧文字与实际倒计时同步，而不必关闭后重新打开。
    _sleepTimerTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (state.sleepTimerEndsAt != endsAt) return;
      if (DateTime.now().isBefore(endsAt)) {
        state = state.copyWith(sleepTimerEndsAt: endsAt);
      }
    });
    _sleepTimer = Timer(duration, () {
      _sleepTimer = null;
      _sleepTimerTicker?.cancel();
      _sleepTimerTicker = null;
      state = state.copyWith(sleepTimerEndsAt: null);
      _manualPause = true;
      _flushCurrentPlaybackStats();
      unawaited(_player.pause());
    });
  }

  Future<void> toggle() async {
    if (state.current == null) return;
    final video = VideoPlaybackSession.isFor(state.current?.path)
        ? VideoPlaybackSession.controller
        : null;
    if (video != null) {
      if (video.value.isPlaying) {
        await video.pause();
      } else {
        await video.play();
      }
      VideoPlaybackSession.progressChanged();
      return;
    }
    if (state.errorMessage != null && state.queueIndex >= 0) {
      await _playAt(state.queueIndex);
      return;
    }
    try {
      if (state.isPlaying) {
        _manualPause = true;
        _flushCurrentPlaybackStats();
        await _player.pause();
        // 暂停即结算：等最后一段时长落库后立即同步云端排行榜。
        unawaited(
          _statsWriteChain.then((_) => uploadListenStats(_ref, force: true)),
        );
      } else {
        // 音源未就绪（恢复会话失败、上首播放失败等）时不能直接
        // _startPlayback：_preparedSourceRequestId 校验不通过会静默返回，
        // 用户看到「点播放没反应」，形同卡死。此时重新走完整切歌链。
        if (_preparedSourceRequestId != _playRequestId) {
          // 音源未就绪（恢复会话的预加载未完成或失败、上首播放失败等）时
          // 重走切歌链，但必须带上当前进度：否则“退出重进”后点播放会从 0
          // 开始，表现为记不住上次播放位置（插件/在线音源预加载慢或失败时
          // 每次都会走到这里，所以这个分支是高频路径）。
          await _playAt(state.queueIndex, startPositionSecs: state.position);
          return;
        }
        _manualPause = false;
        _startPlayback(_playRequestId, state.current!.path);
      }
    } catch (error) {
      state = state.copyWith(
        isPlaying: false,
        isLoading: false,
        errorMessage: _friendlyPlaybackError(error),
      );
    }
  }

  /// 播放详情页临时播放视频时暂停音频，但保留当前音源和进度，
  /// 关闭视频后可以无缝恢复原歌曲。
  Future<bool> pauseForVideo() async {
    final wasPlaying = _player.playing || state.isPlaying;
    _manualPause = true;
    _flushCurrentPlaybackStats();
    if (_player.playing) await _player.pause();
    return wasPlaying;
  }

  Future<void> resumeAfterVideo() async {
    final current = state.current;
    if (current == null || state.errorMessage != null) return;
    await _writeClockVolume();
    _manualPause = false;
    unawaited(_startPlayback(_playRequestId, current.path));
  }

  /// 设置当前播放速度。音频和 B 站视频共用同一速度状态，切换视频或
  /// 关闭视频后仍保持用户刚刚选择的倍速。实际音频速度还要乘上音效页
  /// 的连续变速系数（见 [_combinedEffectsSpeed]），档位值只作为 UI 真源。
  Future<void> setPlaybackSpeed(double speed) async {
    const supported = <double>[0.5, 0.8, 1.0, 1.5, 2.0];
    final normalized = supported.reduce(
      (a, b) => (a - speed).abs() <= (b - speed).abs() ? a : b,
    );
    state = state.copyWith(playbackSpeed: normalized);
    try {
      await _applyEffectsSpeedPitch();
      // 管线变速合成随档位变化，静音时钟与出声侧保持同速。
      unawaited(_pushDspSoundEffect());
      final video = VideoPlaybackSession.isFor(state.current?.path)
          ? VideoPlaybackSession.controller
          : null;
      if (video != null) await video.setPlaybackSpeed(normalized);
    } catch (error) {
      debugPrint('设置播放倍速失败：$error');
    }
  }

  Future<void> seek(double secs) async {
    if (_isPreparingTrackPosition) return;
    // 用户拖动进度意味着离开曲终位置：淡出增益立即复位，否则拖回中间
    // 播放时会一直停在半音量。
    _resetTransitionGain('进度跳转');
    final targetMs = max(0, (secs * 1000).round());
    _flushCurrentPlaybackStats();
    // 用户 seek 是权威位置：立即写进 UI 状态，并把 position 流「大幅回跳
    // 过滤」的基准重置到目标值。否则往回拖（尤其拖回开头）时，原生随后
    // 上报的低位置会命中回跳过滤被丢弃，state.position 卡在旧进度，歌词的
    // 高亮行与视口完全不跟随（回滚丢失）；目标为 0ms 时该兜底永不采纳零值，
    // 会一直卡到下次起播，表现为「歌词就是不回滚到开头」。
    _staleStreakPrevMs = -1;
    _staleStreakCount = 0;
    _lastTickPosMs = -1;
    final requestId = _playRequestId;
    if (state.current != null) {
      state = state.copyWith(position: targetMs / 1000.0);
      _requestDesktopLyricsSync();
    }
    final seek = _player.seek(Duration(milliseconds: targetMs));
    _clockSeekInFlight = seek;
    try {
      await seek;
    } finally {
      if (identical(_clockSeekInFlight, seek)) _clockSeekInFlight = null;
    }
    // 切歌竞态：拖完进度条立刻点下一首时，这个 await 可能在新曲已开始加载
    // 之后才返回，接着再写 DSP 管线就会把新曲拉回旧曲的进度位置（新曲从
    // 中间起播、歌词停在旧进度对应的行）。代际不一致直接放弃后续动作。
    if (requestId != _playRequestId) return;
    // DSP 管线出声侧同步 seek（静音时钟已到位），失败不阻断 UI 进度。
    if (_dspPipelineActive) {
      try {
        await seekUsbExclusive(
          timeSecs: targetMs / 1000.0,
          isPlaying: _player.playing,
        );
      } catch (_) {}
      if (requestId != _playRequestId) return;
    }
    if (_statsSessionPath == state.current?.path) {
      _statsRecordedPositionMs = targetMs;
    }
  }

  Future<void> next() async {
    _resetTransitionGain('用户切下一首');
    if (VideoPlaybackSession.controller != null) {
      _flushCurrentPlaybackStats();
      await VideoPlaybackSession.stopForTrackAction();
      await disableVideoMediaBridge();
    }
    final i = _pickNextIndex();
    if (i >= 0) await _playAt(i);
  }

  Future<void> playIndex(int index) => _playAt(index);

  Future<void> previous() async {
    _resetTransitionGain('用户切上一首');
    final video = VideoPlaybackSession.isFor(state.current?.path)
        ? VideoPlaybackSession.controller
        : null;
    if (video != null) {
      final videoPosition = video.value.position.inMilliseconds / 1000.0;
      if (max(state.position, videoPosition) > 3) {
        _flushCurrentPlaybackStats();
        final restartSecs = _restartSeekSeconds();
        await video.seekTo(Duration(seconds: restartSecs.round()));
        await _player.seek(Duration(seconds: restartSecs.round()));
        if (_statsSessionPath == state.current?.path) {
          _statsRecordedPositionMs = (restartSecs * 1000).round();
        }
        _posHook('起播重置(1)', writePos: restartSecs);
        state = state.copyWith(position: restartSecs);
        VideoPlaybackSession.progressChanged();
        return;
      }
      await VideoPlaybackSession.stopForTrackAction();
      await disableVideoMediaBridge();
    }
    // 常见播放器行为：当前歌曲已经播放超过几秒时，第一次点“上一首”
    // 先回到本曲开头；只有再次点击才切换到队列上一首。不要只依赖
    // positionStream 的状态值，它在切歌、后台播放或快速点击时可能滞后。
    final playerPosition = _player.position.inMilliseconds / 1000.0;
    final position = max(state.position, playerPosition);
    if (position > 3) {
      // 自定义播放区间开启时重播落回头部起播点（skipHead）而非 0。
      final restartSecs = _restartSeekSeconds();
      await seek(restartSecs);
      // 立即同步状态，避免用户快速再次点击时仍被旧进度判定为重播。
      _posHook('起播重置(2)', writePos: restartSecs);
      state = state.copyWith(position: restartSecs);
      return;
    }
    final n = state.queue.length;
    if (n == 0) return;
    final i = state.queueIndex <= 0 ? n - 1 : state.queueIndex - 1;
    await _playAt(i);
  }

  Future<void> cyclePlayMode() async {
    final current = normalizePlayMode(state.playMode);
    final next = (current + 1) % 3;
    if (next == 2 && state.queue.length > 1) {
      // 进入随机：先保存原始顺序快照（已存在则沿用，避免覆盖歌单原序），
      // 再对队列洗牌并把当前曲置顶。
      final original = state.queueOriginal.isNotEmpty
          ? List<String>.of(state.queueOriginal)
          : state.queue.map((q) => q.path).toList();
      final currentItem = state.current;
      final queue = List<QueueItem>.of(state.queue);
      final currentIndex = currentItem == null
          ? -1
          : queue.indexWhere((item) => item.path == currentItem.path);
      if (currentIndex >= 0) {
        final selected = queue.removeAt(currentIndex);
        _shuffleInPlace(queue);
        queue.insert(0, selected);
      } else {
        _shuffleInPlace(queue);
      }
      state = state.copyWith(
        playMode: next,
        queue: queue,
        queueOriginal: original,
        queueIndex: currentItem == null ? state.queueIndex : 0,
      );
    } else if (current == 2) {
      // 从随机切回列表/单曲：按保存的原始顺序重建队列，当前曲定位到
      // 其在原始顺序中的位置；原始顺序缺失（旧会话等）时保留现状。
      if (state.queueOriginal.isNotEmpty) {
        final currentItem = state.current;
        final byPath = {for (final q in state.queue) q.path: q};
        final originalQueue = <QueueItem>[];
        final seen = <String>{};
        for (final p in state.queueOriginal) {
          final q = byPath[p];
          if (q == null) continue;
          originalQueue.add(q);
          seen.add(p);
        }
        // 原始快照缺失的项（如洗牌后才入队的歌曲）追加到末尾，保证队列完整。
        for (final q in state.queue) {
          if (!seen.contains(q.path)) originalQueue.add(q);
        }
        final idx = currentItem == null
            ? state.queueIndex
            : originalQueue.indexWhere((item) => item.path == currentItem.path);
        state = state.copyWith(
          playMode: next,
          queue: originalQueue,
          queueIndex: idx < 0 ? 0 : idx,
        );
      } else {
        state = state.copyWith(playMode: next);
      }
    } else {
      state = state.copyWith(playMode: next);
    }
    await _player.setLoopMode(audioLoopModeForPlayMode(next));
    await _ref.read(settingsProvider.notifier).setPlayMode(next);
    _schedulePersistSession();
    // 通知栏「播放模式」按钮图标随新模式刷新（列表循环/单曲循环/随机）。
    _refreshNotificationCustomControls();
  }

  /// 重播当前曲的起播点：开启「跳过头部」时从 skipHead 开始，否则从 0
  /// 开始，与 _playAt 起播语义（startSecs = max(resumeSecs, skipHead)）
  /// 保持一致。供单曲循环与「上一首回到本曲开头」路径复用。
  double _restartSeekSeconds() {
    final skipHead =
        _ref.read(settingsProvider).valueOrNull?.skipHeadSeconds ?? 0.0;
    return skipHead > 0 ? skipHead : 0.0;
  }

  /// 自定义播放区间·尾部跳过：播放进度到达「总时长 - 跳过尾部秒数」时，
  /// 按本曲播放完成处理并复用 [_handleTrackEndOnce]（自动下一首/单曲循环/
  /// 队列环绕等既有逻辑，不另写一套切歌）。
  ///
  /// 不生效的情况：跳过尾部为 0、时长未知（duration <= 0，含直播类源）、
  /// 或「跳过头部 + 跳过尾部 >= 总时长」（区间非法）。每曲只触发一次：
  /// 达到阈值后由 [_skipTailHandled] 挡住重复事件，进度回落到区间内
  /// （例如单曲循环 seek(0) 重播）时自动复位。
  void _checkSkipTail() {
    final settings = _ref.read(settingsProvider).valueOrNull;
    if (settings == null) return;
    final skipTail = settings.skipTailSeconds;
    if (skipTail <= 0) return;
    final duration = state.duration;
    if (duration <= 0) return;
    if (settings.skipHeadSeconds + skipTail >= duration) return;
    if (state.position < duration - skipTail) {
      // 尚未进入尾部区间（含单曲循环重播回落）：复位标记，允许下轮触发。
      _skipTailHandled = false;
      return;
    }
    if (_skipTailHandled) return;
    _skipTailHandled = true;
    unawaited(_handleTrackEndOnce());
  }

  /// 流断自动恢复：重新走 [_playAt] 全链路解析当前曲（拿到新 URL/新流）。
  ///
  /// 适用场景：单曲循环第二遍流被上游掐断（音源 URL 时效过期、CDN
  /// 断流、代理转发失败）后，ExoPlayer 停在 buffering/error 态，play()
  /// 复用旧源无法自愈。连续恢复超过 5 次停止自动重试（坏源/断网时
  /// 防止无限循环），正常起播 ready 后计数清零。自定义播放区间开启时
  /// 重解析后落回头部起播点。
  void _recoverFromStalledStream(String reason) {
    _cancelBufferingWatchdog();
    final index = state.queueIndex;
    if (index < 0 || state.queue.isEmpty) return;
    if (_manualPause) return;
    // 起播链进行中（_playAt 加载态）的错误由起播链自身的失败处理上报，
    // 这里不再叠加一次重解析，避免两条 _playAt 并发竞争。
    if (state.isLoading) return;
    if (_streamRecoverCount >= 5) {
      AppLogStore.instance.add(
        '[卡顿] 流断自动恢复已达上限（连续 $_streamRecoverCount 次），'
        '停止自动重试：$reason',
        level: AppLogLevel.warning,
      );
      return;
    }
    _streamRecoverCount++;
    // 断点续播：记下此刻进度，重解析拿到新直链后 seek 回来。
    //
    // 旧实现重解析后只 seek 到「跳过头部」（多数用户为 0），于是每次断流
    // 自愈都把播放位置打回开头——用户视角就是「卡几秒 → 进度条复位 →
    // 接着播」，只要上游周期性掐流就是一个无限循环。流断属于网络层问题，
    // 与播放位置无关，没有任何理由丢掉已经播过的进度。
    final liveMs = _player.position.inMilliseconds;
    final fallbackMs = (state.position * 1000).round();
    final resumeMs = liveMs > 0 ? liveMs : fallbackMs;
    final lastMs = _lastStreamRecoverPosMs;
    // 同一位置（±15s）连续第二次断流：当作坏点，跳过 30s 越过它，
    // 否则原地重试会一直撞在同一段坏数据上。
    final sameSpot = lastMs != null && (resumeMs - lastMs).abs() < 15000;
    _lastStreamRecoverPosMs = resumeMs;
    var targetMs = resumeMs;
    if (sameSpot) targetMs = resumeMs + 30000;
    // 不超过曲尾：超出时交给正常的播完逻辑（避免 seek 到 duration 之后
    // 触发 completed 抖动）。
    final durationMs = (state.duration * 1000).round();
    if (durationMs > 0 && targetMs > durationMs - 1000) {
      targetMs = durationMs > 2000 ? durationMs - 1000 : durationMs;
    }
    AppLogStore.instance.add(
      '[卡顿] 流断自动恢复 #$_streamRecoverCount：$reason，'
      '重新解析当前曲「${state.current?.title ?? state.current?.path}」'
      '断点=${resumeMs}ms → 续播=${targetMs}ms${sameSpot ? '（同点位反复断流，跳过坏点）' : ''}',
      level: AppLogLevel.warning,
    );
    unawaited(() async {
      await _playAt(index);
      final restartSecs = _restartSeekSeconds();
      final targetSecs = targetMs > 0 ? targetMs / 1000.0 : restartSecs;
      if (targetSecs > 0) {
        try {
          await seek(targetSecs);
        } catch (_) {
          // 起播失败时位置无从谈起：交上层按播放失败处理。
        }
      }
    }());
  }

  /// 重缓冲卡死看门狗：进入 buffering 后 30s 内无任何状态跃迁
  /// （仍在 buffering）即视为流已断，强制重解析。
  void _armBufferingWatchdog() {
    _cancelBufferingWatchdog();
    _bufferingWatchdog = Timer(const Duration(seconds: 30), () {
      if (_lastStreamProcessingState == ProcessingState.buffering &&
          _rebufferEnteredAt != null) {
        _recoverFromStalledStream('重缓冲持续 30s 未恢复（流疑似已断）');
      }
    });
  }

  void _cancelBufferingWatchdog() {
    _bufferingWatchdog?.cancel();
    _bufferingWatchdog = null;
  }

  Future<void> _handleTrackEndOnce() async {
    if (_handlingTrackEnd) return;
    _handlingTrackEnd = true;
    try {
      await _onTrackEnd();
    } finally {
      _handlingTrackEnd = false;
    }
  }

  Future<void> _onTrackEnd() async {
    // 曲终事件已到：淡出若还没走完就直接进入「等切歌」；没淡过则保持满增益
    // （没有可淡入的语义）。两种情况都交给状态机判断，曲终切歌卡住时由它
    // 按超时把音量还回去，不再依赖额外的看门狗。
    if (_transitionEngine.phase == SongTransitionPhase.tailFadeOut) {
      _finishTransitionTail();
    } else if (!_transitionEngine.keepGainForNextTrack) {
      _resetTransitionGain('曲终（未淡出）', applyVolume: false);
    }
    // 交叉过渡已就绪/已开始：曲终由辅助实例接棒，主实例绝不能再走 _playAt
    // 切歌，否则会把刚出声的下一曲 stop 掉（听感上就是交叉后突然断声）。
    final auxIndex = _auxTargetIndex;
    if (_auxSupported &&
        auxIndex >= 0 &&
        auxIndex < state.queue.length &&
        (_auxCrossfading || _auxLoadedPath == state.queue[auxIndex].path)) {
      if (!_auxCrossfading) {
        _beginAuxFadeIn(auxIndex);
        if (!_auxCrossfading) {
          // 淡入未成立（实例状态异常）：落回常规切歌链路。
          _cancelAuxCrossfade('曲终淡入未成立');
        }
      }
      if (_auxCrossfading) {
        _auxTrackEndedAtMs ??= _transitionClock.elapsedMilliseconds;
        playbackChainLog('[歌曲过渡] 曲终事件到达，等待交叉过渡完成接管');
        return;
      }
    }
    if (normalizePlayMode(state.playMode) == 1) {
      // 单曲循环：重播当前曲。原生 LoopMode.one 正常循环时 completed
      // 不会触发这里；走到此分支说明引擎已离开播放态（loop 失效或流
      // 提前断开），复用旧源 play() 无法自愈（音源 URL 时效过期后流
      // 断会无声卡死），必须重新走 _playAt 全链路解析新 URL。自定义
      // 播放区间开启时落回头部起播点（skipHead），与 _playAt 起播语义
      // 保持一致。
      final index = state.queueIndex;
      if (index >= 0) {
        _manualPause = false;
        _statsPlayEventRecorded = false;
        await _playAt(index);
        final restartSecs = _restartSeekSeconds();
        if (restartSecs > 0) {
          await seek(restartSecs);
        }
      }
      return;
    }
    final next = _pickNextIndex();
    if (next < 0) {
      // 队列到此为止：不会再有下一曲来消费淡入，增益必须还回去，否则这首
      // 歌的「静音」会被带进下一次手动起播。
      _resetTransitionGain('队列播放结束');
      await _player.pause();
      if (state.current != null) await seek(0);
      return;
    }
    await _playAt(next);
  }

  int _pickNextIndex() {
    final n = state.queue.length;
    if (n == 0) return -1;
    if (state.queueIndex < 0) return 0;
    return (state.queueIndex + 1) % n; // 顺序：列表循环环绕
  }

  /// 会话写回防抖：一次切歌会接连触发多次 _persistSession（队列更新、
  /// 歌词写回、起播完成……），每次都要在主 isolate 构建载荷并深拷贝给编码
  /// isolate，短窗口内合并成一次写，降低主 isolate 负载。暂停/停止等
  /// 需要立即落盘的路径仍直接 await _persistSession()。
  Timer? _sessionPersistDebounce;

  void _schedulePersistSession() {
    _sessionPersistDebounce?.cancel();
    _sessionPersistDebounce = Timer(const Duration(seconds: 4), () {
      _sessionPersistDebounce = null;
      unawaited(_persistSession());
    });
  }

  Future<void> _persistSession() async {
    final startedAt = Stopwatch();
    var buildMicros = 0;
    var encodeMicros = 0;
    var saveMicros = 0;
    try {
      final dbPath = await _ref.read(dbPathProvider.future);
      final settings = _ref.read(settingsProvider).valueOrNull;
      if (state.current == null) return;
      startedAt.start();
      final payload = buildPlaybackSessionPayload(
        state: state,
        volume: settings?.volume ?? 1.0,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      buildMicros = startedAt.elapsedMicroseconds;
      // jsonEncode 在主 isolate 编码大队列元数据会卡顿数百毫秒到数秒
      // （历史实测 dartLag 15.8s），移到后台 isolate 编码。注意闭包捕获
      // 的 payload 仍会在主 isolate 上深拷贝进 isolate 消息，故预算上限
      // 已收紧到 2MB（见 _sessionQueueMetaBudgetChars 注释）。
      final sessionJson = await Isolate.run(() => jsonEncode(payload));
      encodeMicros = startedAt.elapsedMicroseconds;
      await savePlaybackSession(dbPath: dbPath, sessionJson: sessionJson);
      saveMicros = startedAt.elapsedMicroseconds;
    } catch (_) {
      // 会话保存失败不能中断或结束正在播放的歌曲。
    }
    // 分段计时（>100ms 才记）：构建与消息拷贝发生在主 isolate，是卡顿
    // 嫌疑；编码在后台 isolate。若下轮日志仍见「构建/拷贝」数百 ms 以上，
    // 说明队列元数据仍超预期，需进一步收紧预算。
    if (startedAt.isRunning &&
        startedAt.elapsedMicroseconds > 100 * 1000 &&
        saveMicros > 0) {
      playbackChainLog(
        '[会话写回] 总${_fmtMicros(saveMicros)} 构建${_fmtMicros(buildMicros)} '
        '编码+拷贝${_fmtMicros(encodeMicros - buildMicros)} '
        '落盘${_fmtMicros(saveMicros - encodeMicros)}',
      );
    }
  }

  static String _fmtMicros(int micros) =>
      micros <= 0 ? '0ms' : '${(micros / 1000).toStringAsFixed(0)}ms';

  @override
  void dispose() {
    _effectsOutputRevision++;
    _effectsPlaybackParamsRevision++;
    _flushCurrentPlaybackStats();
    // 销毁前尽力落库一次（Provider 容器销毁等路径）。_persistSession 内部
    // 已吞掉 ref 已失效的异常，失败不影响后续释放流程。防抖待办的写回
    // 改为立即执行：dispose 后定时器不会再跑。
    _syncPositionFromEngine();
    _sessionPersistDebounce?.cancel();
    unawaited(_persistSession());
    // 分条存储下无整表 flush：只把挂起的 LRU 索引写盘防抖提前到此刻执行。
    _rememberedLyricsIndexTimer?.cancel();
    final rememberedIndex = _rememberedLyricsIndex;
    if (rememberedIndex != null && rememberedIndex.isNotEmpty) {
      final snapshot = List<String>.of(rememberedIndex);
      unawaited(() async {
        try {
          final preferences = await SharedPreferences.getInstance();
          await _writeRememberedLyricsIndex(preferences, snapshot);
        } catch (_) {}
      }());
    }
    WidgetsBinding.instance.removeObserver(this);
    PlayerUiActivity.visible.removeListener(_handlePlayerUiActivityChanged);
    _bridgeInstallTimer?.cancel();
    VideoPlaybackSession.progressRevision.removeListener(
      _syncVideoPlaybackState,
    );
    _isolateHeartbeatTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTimerTicker?.cancel();
    _statsFlushTimer?.cancel();
    _desktopLyricsSyncTimer?.cancel();
    _dspWatchdogTimer?.cancel();
    _positionFallbackTimer?.cancel();
    _trackEndSwallowHealTimer?.cancel();
    _audioInterruptionSub?.cancel();
    _becomingNoisySub?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    _errorSub?.cancel();
    _bufferingWatchdog?.cancel();
    _dspTakeoverTimer?.cancel();
    _dspDeferredTakeoverTimer?.cancel();
    unawaited(_stopDspPipeline());
    _playerHeartbeatTimer?.cancel();
    _externalResumeProbeTimer?.cancel();
    _externalResumeProbeTimer = null;
    _externalResumeProbeToken++;
    _transitionTicker?.cancel();
    _transitionTicker = null;
    // 辅助播放器（双实例过渡）：dispose 期间必须同步释放，否则 Provider
    // 容器销毁后原生 player 仍常驻（真机表现为拖后台后音频进程不退出）。
    _stopAuxTicker();
    _auxReleaseTimer?.cancel();
    _auxReleaseTimer = null;
    final auxAtDispose = _auxPlayer;
    _auxPlayer = null;
    _auxLoadedPath = null;
    _auxFromPath = null;
    final auxProxyAtDispose = _auxProxyUrl;
    _auxProxyUrl = null;
    _auxCrossfading = false;
    _auxPromoting = false;
    _auxTargetIndex = -1;
    _auxFadeInStartedMs = null;
    _auxTrackEndedAtMs = null;
    if (auxAtDispose != null) {
      playbackChainLog('[歌曲过渡] 辅助播放器释放（Provider dispose）');
      unawaited(() async {
        try {
          await auxAtDispose.stop().timeout(_auxStopTimeout);
        } catch (_) {}
        var disposed = false;
        try {
          await auxAtDispose.dispose().timeout(_auxDisposeTimeout);
          disposed = true;
        } catch (_) {}
        if (auxProxyAtDispose != null) {
          CloudPlaybackProxy.instance
              .releaseByUrl(auxProxyAtDispose, label: 'Provider dispose');
        }
        if (!disposed && xyHasAuxiliaryPlayer) {
          _forceReclaimAuxSlot('Provider dispose 未确认拆除');
        }
      }());
    } else if (auxProxyAtDispose != null) {
      CloudPlaybackProxy.instance
          .releaseByUrl(auxProxyAtDispose, label: 'Provider dispose');
    }
    _player.dispose();
    super.dispose();
  }
}

/// 「释放/重载窗口把 idle 归一化为 ready」的共享开关（见 [_MediaSessionBridge._publish]）。
///
/// 置位方在宿主 [_PlayerNotifier]（释放实例前、[playAt] 停旧源前），消费与
/// 复位方在媒体会话桥接的状态发布逻辑里——两者是不同类，必须共享同一份
/// 状态，故用模块级可变对象承载，而不是各自持有字段。
class _IdleNormalizationGate {
  /// 为 true 时，桥接把 idle 上报为 ready（暂停态），避免 OriginOS 把系统
  /// 播控卡片判定为「应用已停止播放」而置灰按钮、吞掉单击。
  bool armed = false;
}

final _IdleNormalizationGate _idleNormalizationGate = _IdleNormalizationGate();

class _LocalPlaybackException implements Exception {
  const _LocalPlaybackException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 会话队列元数据的体积预算（按字符粗估）。
///
/// 会话 JSON 原先会把整个播放队列逐首写入插件原始数据与完整歌词，体积随
/// 队列线性膨胀：设备日志实测会话可达数百 MB，`_persistSession` 在主 isolate
/// 上一次 `jsonEncode` 会把界面卡住十几秒（`dartLag` 15.8s / 主线程卡顿
/// 12.2s），匿名内存尖峰逼近 2GB（`pvDirty` 1.9GB），进程随后被系统按
/// `LOW_MEMORY` 击杀。这里给元数据总量设上限：超出预算的队列项不再写入
/// 元数据，恢复时本地歌按路径回查曲库补齐、在线歌退回重新解析，从而把
/// 会话体积与队列长度解耦。
///
/// 预算从 16MB 收紧到 2MB：后台 isolate 编码省了主 isolate 的 CPU，但
/// `Isolate.run` 的闭包捕获仍要在主 isolate 上把整个 payload 逐字节深
/// 拷贝进 isolate 消息（Dart 不共享堆），16MB 结构在低端机上拷贝秒级
/// （实测心跳 isolate 延迟 5.1~5.3s）。2MB 内拷贝降到几十毫秒；超出
/// 预算的远端队列项本来就是恢复时重新解析的，体验无损。
const int _sessionQueueMetaBudgetChars = 2 * 1024 * 1024;

/// 队列元数据里单个插件数据字段的体积上限（字符粗估）。
/// 插件原始数据除歌词外仍可能携带 MB 级快照字段；超限整字段丢弃，
/// 恢复时在线歌重新解析，无功能损失。
const int _sessionPluginDataFieldBudgetChars = 64 * 1024;

/// 恢复会话时允许解析的最大字符数。超过即视为旧版本遗留的超大会话，
/// 直接放弃恢复（见 [_restoreSession]）。
const int _sessionMaxRestoreChars = 32 * 1024 * 1024;

/// 插件原始数据里可能内嵌的歌词字段。这些只是歌词缓存，播放时会按需重新
/// 抓取；单首逐字歌词（QRC/YRC）可达数百 KB，是队列元数据里最大的单项，
/// 且与 `lyricsRaw` 重复，没必要随会话落盘。
const List<String> _embeddedLyricKeys = <String>[
  'yrc',
  'qrc',
  'eslrc',
  'lxlyric',
  'lyric',
  'rawLrc',
  'lrc',
  'lyrics',
];

/// 复制插件原始数据并剥掉内嵌歌词字段（缓存，播放时会重新抓取）；
/// 超过 [_sessionPluginDataFieldBudgetChars] 的非歌词字段一并丢弃，
/// 防止单项快照把会话预算占满。
Map<String, dynamic>? _slimPluginData(Map<String, dynamic>? data) {
  if (data == null || data.isEmpty) return data;
  final slim = <String, dynamic>{};
  for (final entry in data.entries) {
    if (_embeddedLyricKeys.contains(entry.key)) continue;
    if (_approximateJsonChars(entry.value) >
        _sessionPluginDataFieldBudgetChars) {
      continue;
    }
    slim[entry.key] = entry.value;
  }
  return slim;
}

/// 粗略估算一段 JSON 值的文本体积（只做遍历，不分配字符串，避免为估算
/// 再编码一次）。
int _approximateJsonChars(Object? value) {
  if (value == null) return 4;
  if (value is String) return value.length + 2;
  if (value is num || value is bool) return 8;
  if (value is Map) {
    var total = 2;
    for (final entry in value.entries) {
      total += (entry.key is String ? (entry.key as String).length : 8) + 4;
      total += _approximateJsonChars(entry.value);
    }
    return total;
  }
  if (value is Iterable) {
    var total = 2;
    for (final element in value) {
      total += _approximateJsonChars(element) + 1;
    }
    return total;
  }
  return 16;
}

Map<String, dynamic> buildPlaybackSessionPayload({
  required PlaybackState state,
  required double volume,
  required int updatedAt,
}) {
  final item = state.current;
  final queueMeta = <String, dynamic>{};
  var budget = _sessionQueueMetaBudgetChars;

  /// 写入一首在线歌的元数据。[keepLyrics] 仅对当前歌为 true：其余歌曲的
  /// 歌词不进会话（见 [_embeddedLyricKeys]），恢复后按需重新抓取。
  void addMeta(QueueItem queueItem, {bool keepLyrics = false}) {
    // 本地歌（含网盘挂载）只存路径，恢复时按路径回查曲库补齐元数据。
    if (playbackSourceTypeFor(queueItem) == PlaybackSourceType.localFile) {
      return;
    }
    if (queueMeta.containsKey(queueItem.path)) return;
    final entry = <String, dynamic>{
      'title': queueItem.title,
      'artist': queueItem.artist,
      'album': queueItem.album,
      'durationMs': queueItem.durationMs,
      'pluginId': queueItem.pluginId,
      'pluginData': _slimPluginData(queueItem.pluginData),
      'coverUrl': queueItem.coverUrl,
      'lyricsRaw': keepLyrics ? queueItem.lyricsRaw : null,
      // 未随会话保留歌词时必须复位探测标记，否则恢复后播放链会认为
      // “歌词已探测过”而跳过重新抓取，表现为一直无歌词。
      'lyricsAttempted': keepLyrics && queueItem.lyricsAttempted,
    };
    final cost = _approximateJsonChars(entry);
    if (cost > budget) return;
    budget -= cost;
    queueMeta[queueItem.path] = entry;
  }

  // 当前歌优先（歌词一并保留），再以它为中心向两侧扩散：无论队列多大，
  // 恢复后正在播放的这首与就近切歌都必须完整可用；预算耗尽后更远的项
  // 不再写入元数据。
  if (item != null) addMeta(item, keepLyrics: true);
  if (state.queue.isNotEmpty) {
    final center = state.queueIndex.clamp(0, state.queue.length - 1);
    for (var step = 1; step < state.queue.length; step++) {
      if (budget <= 0) break;
      final ahead = center + step;
      final behind = center - step;
      if (ahead < state.queue.length) addMeta(state.queue[ahead]);
      if (behind >= 0) addMeta(state.queue[behind]);
    }
  }

  return {
    'currentSongPath': item?.path,
    'playQueuePaths': state.queue.map((q) => q.path).toList(),
    // 原始歌单顺序：随机模式下洗牌队列会丢失原序，落盘快照供恢复后
    // 切回列表/单曲时还原；未开随机时与 playQueuePaths 一致。
    'queueOriginalPaths': state.queueOriginal,
    'sourceSongPaths': const <String>[],
    'playMode': normalizePlayMode(state.playMode),
    'volume': volume,
    'currentPositionSecs': state.position,
    'isPlaying': state.isPlaying,
    'sessionQualityOverride': state.currentQuality,
    'queueSongMeta': queueMeta,
    // 记录写入时的歌词转换版本，恢复时版本不一致则作废旧歌词缓存。
    'lyricsFormatVersion': _sessionLyricsFormatVersion,
    'updatedAt': updatedAt,
  };
}

/// 应用内音量（播放引擎实际下发的有效值）。
///
/// 「音量键调节应用内音量」开启：应用内音量条独立控制软件音量，
/// 系统媒体音量只影响最终响度（单向叠加、不改写该值）；
/// 关闭：软件音量直接被系统音量控制——播放器音量恒为 1.0，
/// 响度完全跟随系统媒体音量。
final volumeProvider = Provider<double>((ref) {
  final s = ref.watch(settingsProvider).valueOrNull;
  if (s != null && !s.volumeKeyControlsAppVolume) return 1.0;
  return s?.volume ?? 1.0;
});

/// 音量键调节应用内音量后的最新值（仅音量键通道写入）。应用根节点
/// 监听它显示“应用音量 xx%”的 OSD 反馈——音量键被拦截时系统音量
/// 面板不会出现，需要自己提示当前音量。
final volumeKeyOscProvider = StateProvider<double?>((ref) => null);

/// 最近播放写入成功后的修订号，让已打开的最近播放页在异步落库完成后刷新。
final recentHistoryRevisionProvider = StateProvider<int>((ref) => 0);

final playerProvider = StateNotifierProvider<PlayerNotifier, PlaybackState>((
  ref,
) {
  return PlayerNotifier(ref);
});
