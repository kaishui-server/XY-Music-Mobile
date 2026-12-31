import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../../src/navigation/player_bottom_sheet.dart';
import '../../src/core/db_path.dart';
import '../../src/core/settings.dart';
import '../../src/auth/auth_provider.dart';
import '../../src/effects/effects_provider.dart';
import '../../src/favorites/favorites_provider.dart';
import '../../src/library/library_provider.dart';
import '../../src/library/online_cover_overrides.dart';
import '../../src/library/song_cover_edit_actions.dart';
import '../../src/logging/error_context.dart';
import '../../src/lyrics/lyrics_models.dart';
import '../../src/navigation/animated_page_route.dart';
import '../../src/navigation/player_sheet_morph.dart';
import '../../src/player/lyrics_offset.dart';
import '../../src/player/player_provider.dart';
import '../../src/player/artist_avatar_preload.dart';
import '../../src/player/player_ui_activity.dart';
import '../../src/player/desktop_lyrics.dart';
import '../../src/player/mini_player_overlay.dart';
import '../../src/player/download_history_store.dart';
import '../../src/player/downloaded_song_store.dart';
import '../../src/player/android_storage.dart';
import '../../src/player/download_lyrics.dart';
import '../../src/player/download_quality.dart';
import '../../src/player/video_playback_session.dart';
import '../../src/player/bilibili_inline_video_session.dart';
import '../../src/player/bilibili_lyrics_fallback.dart';
import '../../src/playlists/playlists_provider.dart';
import '../../src/playlists/playlist_picker_sheet.dart';
import '../../src/plugins/artist_avatar_resolver.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/rust/api.dart';
import '../../src/rust/music/types.dart';
import '../../src/ui/xy_theme.dart';
import '../../src/ui/xy_video_wallpaper.dart';
import '../../src/share/share_sheet.dart';
import 'vinyl_tonearm.dart';
import '../../src/widgets/bilibili_login_hint.dart';
import '../../src/widgets/batch_download.dart';
import '../../src/widgets/cover_edit_sheet.dart';
import '../../src/widgets/cover_disk_cache.dart';
import '../../src/widgets/cover_image.dart';
import '../../src/widgets/lyric_settings_sheet.dart';
import '../../src/widgets/queue_sheet.dart';
import '../../src/widgets/source_switch.dart';
import '../../src/widgets/top_notice.dart';
import 'comment_sheet.dart';
import '../search/online_catalog_detail_page.dart';
import '../../src/navigation/paged_transition.dart';

const _pluginLyricsSearchMemoryKey = 'pluginLyricsSearchQueriesV1';

/// 有些插件会把 QRC/KRC 等歌词的密文直接放进播放结果，解码逻辑统一
/// 放在 download_lyrics.dart，单曲下载与批量下载共用。
enum _LyricsSourceAction { plugin, local, cancel }

/// 详情页统一手势仲裁模式（见 _PlayerPageState._detailGestureMode）。
enum _DetailGestureMode {
  /// 位移未过斜率或处于斜向模糊带：继续观察，松手回退到翻页距离判定。
  undecided,

  /// 横向主导：交给松手时的横划翻页判定。
  flip,

  /// 纵向主导下移（仅竖屏封面页）：驱动底栏预览层收起。
  collapse,

  /// 纵向主导下移但预览层建立失败（底栏不存在/动画未收尾）：本手势作废。
  none,
}

enum _SleepTimerOption {
  off,
  minutes15,
  minutes30,
  minutes45,
  minutes60,
  minutes90,
  custom,
}

class _DownloadOptions {
  const _DownloadOptions({
    required this.directory,
    required this.quality,
    this.dontAskAgain = false,
    this.writeMetadata = true,
  });

  final String directory;
  final String quality;
  final bool dontAskAgain;

  /// 下载后向音频文件写入元数据标签（标题/艺术家/专辑/歌词/封面）。
  final bool writeMetadata;
}

/// 音质对应的下载大小：有损档位按码率估算（estimated=true），
/// 无损档位为直链实测值。
class _QualitySize {
  const _QualitySize(this.bytes, {this.estimated = false});

  final int bytes;
  final bool estimated;
}

String _formatSleepDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = totalSeconds.remainder(3600) ~/ 60;
  final seconds = totalSeconds.remainder(60);
  final parts = <String>[];
  if (hours > 0) parts.add('$hours 小时');
  if (minutes > 0) parts.add('$minutes 分钟');
  if (seconds > 0 || parts.isEmpty) parts.add('$seconds 秒');
  return parts.join(' ');
}

const _lyricsOffsetsPreferenceKey = 'playerLyricsOffsetsTenthsV1';
// 播放详情页可能被反复打开（B 站视频尤其常见）；同一首歌的无歌词提示
// 只在当前应用运行期间首次进入时显示一次，避免每次返回页面都打扰用户。
final _noLyricsNoticeShownPaths = <String>{};

int clampLyricsOffsetTenths(int value) => value.clamp(-100, 100);

double applyLyricsOffset(double playbackPosition, int offsetTenths) =>
    playbackPosition + clampLyricsOffsetTenths(offsetTenths) / 10;

double playbackPositionForLyric(double lyricTime, int offsetTenths) =>
    math.max(0, lyricTime - clampLyricsOffsetTenths(offsetTenths) / 10);

String lyricsOffsetLabel(int offsetTenths) {
  final normalized = clampLyricsOffsetTenths(offsetTenths);
  if (normalized == 0) return '无偏移';
  final seconds = (normalized.abs() / 10).toStringAsFixed(1);
  return normalized > 0 ? '提前 $seconds 秒' : '延后 $seconds 秒';
}

/// 音质选项的展示标签（更多菜单与下载选项弹窗共用）。
String _qualityLabel(String quality) => qualityDisplayLabel(quality);

/// 文件大小展示：≥1MB 保留一位小数，其余按 KB 取整。
String _formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

const String _probeUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

/// 用 `Range: bytes=0-0` 请求探测直链的真实文件大小（字节）。
/// 关键点：必须带上解析音源时拿到的请求头（Referer/Cookie 等），否则部分
/// CDN 会返回错误页，导致 hi-res/杜比/母带这类直链的大小失真。同时排除
/// HLS 播放列表与错误页等非音频响应；无法确定时返回 null（界面显示“未知”）。
Future<int?> _probeDirectSize(String url, Map<String, String> headers) async {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  final client = http.Client();
  try {
    final request = http.Request('GET', uri);
    // 直链自带的请求头优先（Referer/Cookie/UA 等），缺失时补默认值。
    request.headers.addAll(headers);
    request.headers.putIfAbsent('User-Agent', () => _probeUserAgent);
    request.headers.putIfAbsent('Accept', () => 'audio/*,*/*;q=0.5');
    // Range 与禁用压缩是探测准确性的关键，必须由我们覆盖。
    request.headers['Range'] = 'bytes=0-0';
    request.headers['Accept-Encoding'] = 'identity';
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 10));
    // 206 Partial Content：总大小在 Content-Range 的 `bytes 0-0/<total>` 尾部。
    final contentRange = response.headers['content-range'];
    if (contentRange != null) {
      final total = int.tryParse(contentRange.split('/').last.trim());
      if (total != null && total > 0) return total;
    }
    // 200：服务器忽略了 Range，Content-Length 即整文件大小；需排除播放列表
    // 与错误页，避免把几 KB 的清单/HTML 当成音频大小。
    if (response.statusCode == 200 &&
        !_isNonAudioResponse(response.headers['content-type'], uri)) {
      final length = response.contentLength;
      if (length != null && length > 0) return length;
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}

bool _isNonAudioResponse(String? contentType, Uri uri) {
  final path = uri.path.toLowerCase();
  if (path.endsWith('.m3u8') || path.endsWith('.m3u')) return true;
  final ct = (contentType ?? '').toLowerCase();
  if (ct.isEmpty) return false;
  return ct.contains('mpegurl') ||
      ct.contains('text/html') ||
      ct.contains('text/plain') ||
      ct.contains('application/json') ||
      ct.contains('dash+xml');
}

/// 播放页封面样式的展示标签（样式切换按钮提示共用）。
String coverStyleLabel(PlayerCoverStyle style) => switch (style) {
  PlayerCoverStyle.classic => '经典方形',
  PlayerCoverStyle.circle => '圆形旋转',
  PlayerCoverStyle.immersive => '沉浸式',
  PlayerCoverStyle.vinyl => '黑胶唱片',
};

/// 播放页封面样式切换按钮的图标。
IconData coverStyleIcon(PlayerCoverStyle style) => switch (style) {
  PlayerCoverStyle.classic => Icons.crop_square_rounded,
  PlayerCoverStyle.circle => Icons.circle_outlined,
  PlayerCoverStyle.immersive => Icons.blur_on_rounded,
  PlayerCoverStyle.vinyl => Icons.album_rounded,
};

/// 定时关闭剩余时长的展示标签（随倒计时实时变化）。
String _sleepTimerLabel(DateTime? endsAt) {
  if (endsAt == null) return '未开启';
  final seconds = sleepTimerRemainingSeconds(endsAt);
  return seconds <= 0
      ? '即将停止'
      : '剩余 ${_formatSleepDuration(Duration(seconds: seconds))}';
}

bool _isBilibiliQueueItem(QueueItem item) {
  final raw = item.pluginData;
  if (hasBilibiliOriginalAudio(pluginId: item.pluginId, rawData: raw)) {
    return true;
  }
  final values = <String>[
    item.path,
    item.pluginId ?? '',
    if (raw != null) ...[
      raw['platform']?.toString() ?? '',
      raw['source']?.toString() ?? '',
      raw['pluginId']?.toString() ?? '',
      raw['bvid']?.toString() ?? '',
      raw['aid']?.toString() ?? '',
      if (raw['rawData'] is Map) ...[
        (raw['rawData'] as Map)['platform']?.toString() ?? '',
        (raw['rawData'] as Map)['bvid']?.toString() ?? '',
        (raw['rawData'] as Map)['aid']?.toString() ?? '',
      ],
    ],
  ];
  return RegExp(
    r'bilibili|哔哩哔哩|哔哩|b站',
    caseSensitive: false,
  ).hasMatch(values.join(' '));
}

/// 正在播放页：现代毛玻璃风格。
/// 封面大圆角浮于详情页背景之上，下方播放栏直接叠加在背景上。
class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({super.key, this.coverHidden = false, this.coverAnchorKey});

  /// 拖动展开预览模式下隐藏详情页自带封面（封面区域留空/透明，
  /// 由播放栏迷你封面放大层持续提供），默认 false 不影响真实路由页。
  final bool coverHidden;

  /// 封面区域占位锚点：拖动预览时用于读取真实封面最终矩形，使
  /// 放大层目标与路由页封面无缝衔接。仅预览层传入，真实页为 null。
  final GlobalKey? coverAnchorKey;

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends ConsumerState<PlayerPage>
    with WidgetsBindingObserver {
  static const _screenAwakeChannel = MethodChannel(
    'com.xymusic.mobile/screen_awake',
  );
  static const _galleryChannel = MethodChannel('com.xymusic.mobile/gallery');

  /// 状态栏原生兜底通道（与可视化页同款）：Android 15 强制 edge-to-edge
  /// 后 SystemChrome 的 immersiveSticky 在部分机型失效，API 30+ 用原生
  /// WindowInsetsController 硬隐藏状态栏；否则沉浸式下状态栏残留为
  /// 不透明黑条（挖孔屏上表现为挖孔高度一条黑）。
  static const _systemUiChannel = MethodChannel('com.xymusic.mobile/system_ui');

  late final PageController _detailPageController = PageController();

  /// 正在播放歌曲的作者头像预取已上移到全局 provider
  /// （currentArtistAvatarsProvider）：跟播放切换走，播放页未挂载也会
  /// 解析头像 URL 并落封面磁盘缓存。播放页只负责最后一环——结果就绪时
  /// 按面板显示宽度预解码进 ImageCache（见 build 里的 ref.listen）。

  ProviderSubscription<bool>? _playingSubscription;
  ProviderSubscription<bool?>? _keepScreenOnSubscription;
  bool _screenAwake = false;
  bool _showLyrics = false;

  /// 横屏沉浸式歌词下临时弹出的播放控制栏（单击弹出，5 秒无操作自动隐藏）。
  bool _landscapeControlsVisible = false;

  /// 竖屏沉浸式歌词页下临时弹出的播放控制栏（点击原播放栏位置弹出，
  /// 5 秒无操作自动隐藏，逻辑与横屏一致）。
  bool _portraitControlsVisible = false;
  Timer? _immersiveBarTimer;

  /// 竖屏沉浸式播放栏的自然高度：布局后测量。播放栏弹出时内容区据此
  /// 收缩让位（恢复沉浸式开启前的排版，播放栏位置不再叠在歌词上）。
  double _portraitImmersiveBarHeight = 0;
  final GlobalKey _portraitImmersiveBarKey = GlobalKey();

  /// 横屏沉浸式播放栏的自然高度（用途同上）。
  double _landscapeImmersiveBarHeight = 0;
  final GlobalKey _landscapeImmersiveBarKey = GlobalKey();
  int? _detailPointerId;
  Offset? _detailPointerStart;
  Offset? _detailPointerLast;

  /// 详情页统一手势仲裁模式。横划翻页由外层 Listener 裸指针驱动（不进
  /// 手势竞技场）；封面页下滑收起若再用 GestureDetector(onVerticalDrag)
  /// 就会叠成两套体系——竞技场里没有水平识别器竞争，右划/左划切歌词时
  /// 手指带一点纵向漂移垂直识别器就会获胜，收起被误触发。因此收起也
  /// 收敛到裸指针：一根手指一个模式，位移首次过斜率时按主导方向一次性
  /// 锁向，翻页与收起构造上互斥。
  _DetailGestureMode _detailGestureMode = _DetailGestureMode.undecided;

  /// 收起模式下的路由转场值（1 → 0，与展开拖动同一比例换算）：
  /// 直接驱动 `/player` 路由的动画控制器（见 XyPlayerSheetRoute.dragValue），
  /// 页面实时跟随手指，与单击收起共用同一路由转场。
  double _collapseProgress = 1.0;

  /// 当前承载本页的播放详情页路由（含手势驱动接口）；本页只挂在
  /// `/player` 路由上，取不到时（理论不可达）收起手势整体作废。
  XyPlayerSheetRoute? get _sheetRoute =>
      ModalRoute.of(context) as XyPlayerSheetRoute?;

  /// 收起方向速度采样（事件时间戳 + 累计 dy），松手时替代
  /// DragEndDetails.primaryVelocity 计算滑动速度。
  final List<(Duration, double)> _collapseSamples = [];

  String? _lyricsOffsetSongPath;
  int _lyricsOffsetTenths = 0;
  int _lyricsOffsetLoadRequest = 0;
  String? _lyricsCheckSongPath;
  String? _noLyricsNoticePath;
  late final BilibiliInlineVideoSession _inlineVideoSession;
  bool _inlineVideoControlsVisible = true;
  Timer? _inlineVideoControlsTimer;

  VideoPlayerController? _videoController;
  String? _videoSongPath;
  bool _videoLoading = false;
  bool _videoClosing = false;
  bool _resumeAudioAfterVideo = false;

  /// MV 横屏播放开关：开启后锁定横向屏幕方向，关闭或退出视频时恢复。
  bool _videoLandscape = false;

  /// 当前视频分辨率（B 站/插件解析时的画质档位，如 1080P），顶部副标题
  /// 与画质切换入口使用。MV 默认请求最高档（2160P），插件按可用档位
  /// 回落并返回实际选中画质；B 站视频歌曲初始请求 1080P。
  String _videoQuality = '1080P';

  /// 插件返回的当前 MV 可用画质 key 列表（如 ["360p","720p","1080p"]），
  /// 画质选择入口动态展示；插件未提供时回退到内置档位。
  List<String> _videoAvailableQualities = const [];

  /// 视频画质展示文案：插件回传了实际档位（含回落结果）时显示该档位；
  /// 插件未回传时把「最高档」请求哨兵值显示为「自动」，避免误导。
  String get _displayVideoQuality {
    if (_videoQuality == '2160P' && _videoAvailableQualities.isEmpty) {
      return '自动';
    }
    return _videoQuality.toUpperCase();
  }

  /// 视频静音开关（控制栏音量按钮）。
  bool _videoMuted = false;

  /// 当前视频是否为插件 MV（画质切换时决定走 resolveMvSource 还是
  /// resolveVideoSource，后者需要传 path）。
  bool _videoIsMv = false;
  String? _videoError;
  VoidCallback? _videoControllerListener;
  // 后台久置自动关闭视频的守护已上移到应用级 PlayerNotifier
  //（lib/src/player/player_provider.dart）：本页面退出后视频会话仍存活，
  // 页面级监听随 dispose 失效，无法覆盖“离开详情页后切后台”的场景。
  /// 当前歌曲的 MV 可用性检测结果缓存（与更多菜单的判定一致）：
  /// 插件需声明 getMvSource 扩展且歌曲携带 MV 标识才显示 MV 按钮。
  String? _mvCheckPath;
  bool _mvAvailable = false;

  /// B 站歌曲视频始终可播；插件歌曲按检测结果；本地歌曲不可播。
  bool _mvButtonVisible(QueueItem item) =>
      _isBilibiliQueueItem(item) || (_mvCheckPath == item.path && _mvAvailable);

  /// 换歌时异步检测 MV 可用性并缓存，避免按钮与更多菜单判定不一致。
  /// 检测前先同步重置旧结果：build 中先调用本方法再取按钮可见性，
  /// 上一首的按钮状态可在同一帧内撤下，检测完成后再决定是否显示。
  Future<void> _refreshMvAvailability(QueueItem? item) async {
    if (item == null || _isBilibiliQueueItem(item)) return;
    if (_mvCheckPath == item.path) return;
    _mvCheckPath = item.path;
    _mvAvailable = false;
    final available = await _checkMvAvailable(item);
    if (!mounted || _mvCheckPath != item.path) return;
    if (_mvAvailable != available) {
      _mvAvailable = available;
      setState(() {});
    }
  }

  Animation<double>? _playerRouteAnimation;
  bool _statusBarHidden = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final animation = ModalRoute.of(context)?.animation;
    if (!identical(animation, _playerRouteAnimation)) {
      _playerRouteAnimation?.removeStatusListener(_onPlayerRouteStatus);
      _playerRouteAnimation = animation;
      animation?.addStatusListener(_onPlayerRouteStatus);
    }
    _onPlayerRouteStatus(animation?.status ?? AnimationStatus.completed);
  }

  void _onPlayerRouteStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || _statusBarHidden) return;
    // 跟手展开时保留原页面的系统栏布局，等播放页覆盖全屏再切换。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _statusBarHidden ||
          (_playerRouteAnimation?.isCompleted == false)) return;
      _statusBarHidden = true;
      unawaited(_hideStatusBar());
    });
  }

  /// 沉浸式隐藏状态栏：SystemChrome 兜底旧机型，API 30+ 用原生
  /// WindowInsetsController 硬隐藏（Android 15 强制 edge-to-edge 后
  /// SystemChrome 的 immersiveSticky 在部分机型失效，visualizer 页已用
  /// 同款兜底）；切换 SystemUiMode 会重置系统栏样式，需重新声明透明
  /// 状态栏，呼出状态栏时不出现黑条。
  Future<void> _hideStatusBar() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await _systemUiChannel.invokeMethod<bool>('setStatusBarHidden', {
      'hidden': true,
    });
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(statusBarColor: Colors.transparent),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inlineVideoSession.setForeground(state == AppLifecycleState.resumed);
    // 前台恢复/路由过渡后 insets 状态可能被重置，重新声明沉浸隐藏。
    if (state == AppLifecycleState.resumed) {
      if (_statusBarHidden) unawaited(_hideStatusBar());
      // 回前台强制重建一次。两个作用：
      // 1) 逐字/进度条 Ticker 的启停判断挂在 build 上，重建才能走到
      //    _ensureTicker() 的真实状态校验（Ticker 已在后台被 mute/stop
      //    而标志未更新时，只有这里能把它拉回 active）；
      // 2) 重建本身会请求一帧，可把「已请求帧但引擎未回调」而卡死的
      //    帧管线踢活（后台漏发 resumed 时 framesEnabled 可能停留在
      //    false，表现为回前台后画面完全不动、声音正常）。
      if (mounted) setState(() {});
    }
    // 切后台/回前台都重算常亮：进入 hidden 立即放开 FLAG_KEEP_SCREEN_ON，
    // 否则锁屏那一刻窗口上残留的标记会让系统无法按息屏策略走。
    unawaited(_syncScreenAwake());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inlineVideoSession = ref.read(bilibiliInlineVideoProvider);
    _inlineVideoSession.attach();
    ref.listenManual(bilibiliInlineVideoProvider, (_, session) {
      if (session.controller != null) _showInlineVideoControls();
    });
    _showInlineVideoControls();
    // 播放页可见期才需要细粒度进度采样（进度条 + 逐字歌词）；离开本页后
    // player_provider 会降到 600ms 粗档，减少无人观看的 UI 刷新。
    // 封面覆盖表变更（更多菜单里「搜索并关联封面」）后重建本页，
    // 让大封面/迷你封面立即换图，而不是等下次切歌才刷新。
    onlineCoverRevision.addListener(_onOnlineCoverChanged);
    PlayerUiActivity.acquire();
    // 常亮需同时满足：设置开关打开 + 正在播放 + 本页可见 + App 非 hidden。
    // 设置项与播放态任一变化都重算一次，避免「歌在播就在任何页面钉亮屏幕」。
    _keepScreenOnSubscription = ref.listenManual<bool?>(
      settingsProvider.select((value) => value.valueOrNull?.keepScreenOn),
      (_, _) => unawaited(_syncScreenAwake()),
      fireImmediately: true,
    );
    _playingSubscription = ref.listenManual<bool>(
      playerProvider.select((state) => state.isPlaying),
      (_, _) => unawaited(_syncScreenAwake()),
      fireImmediately: true,
    );
    _videoController = VideoPlaybackSession.controller;
    _videoSongPath = VideoPlaybackSession.songPath;
    _videoLoading = VideoPlaybackSession.loading;
    _resumeAudioAfterVideo = VideoPlaybackSession.resumeAudioAfterVideo;
    _videoError = VideoPlaybackSession.error;
    // 详情页销毁重建（如后台久置挂起后再进入）时恢复 MV 上下文：
    // 画质切换走 resolveMvSource 还是 resolveVideoSource 取决于 isMv。
    _videoIsMv = VideoPlaybackSession.isMv;
    _videoQuality = VideoPlaybackSession.quality;
    _videoAvailableQualities = VideoPlaybackSession.availableQualities;
    VideoPlaybackSession.revision.addListener(_syncVideoSession);
    final controller = _videoController;
    if (controller != null) _bindVideoController(controller);
  }

  /// 常亮判定：设置开关打开 + 正在播放 + 本页可见 + App 未进入 hidden。
  ///
  /// 此前直接把 `isPlaying` 接到原生 FLAG_KEEP_SCREEN_ON 上，等于「只要歌
  /// 在播，浏览任何页面都钉住屏幕」，熄屏时间永远不生效——亮屏连播 2h
  /// 实测 2425mAh / 约 18.7mA，是播放器排第一的耗电来源。这里改为四条件
  /// 同时满足才请求常亮，其余情况一律放开让系统按息屏时间走。
  Future<void> _syncScreenAwake() async {
    final keepScreenOn =
        ref.read(settingsProvider).valueOrNull?.keepScreenOn ?? false;
    final lifecycleHidden =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.hidden;
    final shouldWake =
        keepScreenOn &&
        PlayerUiActivity.isVisible &&
        !lifecycleHidden &&
        ref.read(playerProvider).isPlaying;
    await _setScreenAwake(shouldWake);
  }

  Future<void> _setScreenAwake(bool enabled) async {
    if (!Platform.isAndroid || _screenAwake == enabled) return;
    _screenAwake = enabled;
    try {
      await _screenAwakeChannel.invokeMethod<bool>('setKeepScreenOn', {
        'enabled': enabled,
      });
    } catch (error) {
      // 防熄屏属于体验增强；平台通道不可用时不能影响播放详情页。
      debugPrint('播放详情页防熄屏设置失败：$error');
    }
  }

  void _syncVideoSession() {
    // 共享会话在释放原生纹理前会先置空控制器；及时解除 listener，避免
    // 释放过程中再次读取 controller.value 导致 native peer 错误。
    var controllerRemoved = false;
    if (VideoPlaybackSession.controller == null && _videoController != null) {
      final old = _videoController!;
      _unbindVideoController(old);
      _videoController = null;
      controllerRemoved = true;
    }
    // 同步会话状态，覆盖两类外部写入：后台久置挂起（保留 songPath、
    // 写入错误态）与切歌/外部收尾（清空整个会话），页面与会话始终一致。
    var sessionChanged = false;
    if (_videoSongPath != VideoPlaybackSession.songPath) {
      _videoSongPath = VideoPlaybackSession.songPath;
      sessionChanged = true;
    }
    if (_videoLoading != VideoPlaybackSession.loading) {
      _videoLoading = VideoPlaybackSession.loading;
      sessionChanged = true;
    }
    if (_videoError != VideoPlaybackSession.error) {
      _videoError = VideoPlaybackSession.error;
      sessionChanged = true;
    }
    if (_videoIsMv != VideoPlaybackSession.isMv) {
      _videoIsMv = VideoPlaybackSession.isMv;
      sessionChanged = true;
    }
    if (sessionChanged && _videoSongPath == null) {
      _resumeAudioAfterVideo = VideoPlaybackSession.resumeAudioAfterVideo;
    }
    if (mounted && !_videoClosing && (controllerRemoved || sessionChanged)) {
      setState(() {});
    }
  }

  void _bindVideoController(VideoPlayerController controller) {
    _unbindVideoController(_videoController);
    void listener() {
      if (VideoPlaybackSession.controller == controller) {
        VideoPlaybackSession.progressChanged();
      }
      if (!mounted || _videoController != controller) return;
      if (controller.value.hasError) {
        final error = controller.value.errorDescription;
        VideoPlaybackSession.error = error;
        if (_videoError != error) setState(() => _videoError = error);
      } else if (controller.value.isCompleted &&
          !_videoClosing &&
          !VideoPlaybackSession.restarting) {
        if (normalizePlayMode(ref.read(playerProvider).playMode) == 1) {
          // 播放器状态监听通常会先触发共享会话重播；这里保留兜底，
          // 防止详情页单独收到完成事件时切回音频。
          unawaited(VideoPlaybackSession.restartSingleLoop());
        } else {
          unawaited(_closeBilibiliVideo());
        }
      }
    }

    _videoControllerListener = listener;
    controller.addListener(listener);
  }

  void _unbindVideoController(VideoPlayerController? controller) {
    final listener = _videoControllerListener;
    if (controller != null && listener != null) {
      controller.removeListener(listener);
    }
    _videoControllerListener = null;
  }

  void _toggleLyrics() {
    _showDetailPage(!_showLyrics);
  }

  /// 播放页封面样式一键切换：经典 → 圆形 → 沉浸式 → 黑胶 循环，
  /// 与外观设置里的下拉选择共用同一份持久化配置。
  void _cycleCoverStyle() {
    final current =
        ref.read(settingsProvider).valueOrNull?.playerCoverStyle ??
        PlayerCoverStyle.classic;
    final next = PlayerCoverStyle
        .values[(current.index + 1) % PlayerCoverStyle.values.length];
    unawaited(ref.read(settingsProvider.notifier).setPlayerCoverStyle(next));
    XyNotice.show(
      context,
      message: '封面样式：${coverStyleLabel(next)}',
      type: XyNoticeType.success,
      compact: true,
      blur: true,
    );
  }

  void _loadLyricsOffsetFor(QueueItem? item) {
    final path = item?.path;
    if (_lyricsOffsetSongPath == path) return;
    _lyricsOffsetSongPath = path;
    _lyricsOffsetTenths = 0;
    final requestId = ++_lyricsOffsetLoadRequest;
    if (path == null || path.isEmpty) return;
    unawaited(() async {
      try {
        final preferences = await SharedPreferences.getInstance();
        final raw = preferences.getString(_lyricsOffsetsPreferenceKey);
        final decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
        final stored = decoded is Map ? decoded[path] : null;
        final offset = clampLyricsOffsetTenths((stored as num?)?.toInt() ?? 0);
        if (!mounted ||
            requestId != _lyricsOffsetLoadRequest ||
            _lyricsOffsetSongPath != path) {
          return;
        }
        setState(() => _lyricsOffsetTenths = offset);
      } catch (_) {
        // 单曲偏移读取失败时使用无偏移，不影响歌词显示。
      }
    }());
  }

  Future<void> _saveLyricsOffset(String path, int offsetTenths) async {
    final normalized = clampLyricsOffsetTenths(offsetTenths);
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_lyricsOffsetsPreferenceKey);
    Map<String, dynamic> offsets;
    try {
      final decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
      offsets = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } catch (_) {
      offsets = <String, dynamic>{};
    }
    if (normalized == 0) {
      offsets.remove(path);
    } else {
      offsets[path] = normalized;
    }
    await preferences.setString(
      _lyricsOffsetsPreferenceKey,
      jsonEncode(offsets),
    );
  }

  void _startDetailSwipe(PointerDownEvent event) {
    if (_detailPointerId != null) return;
    _detailPointerId = event.pointer;
    _detailPointerStart = event.position;
    _detailPointerLast = event.position;
    _detailGestureMode = _DetailGestureMode.undecided;
    _collapseProgress = 1.0;
    _collapseSamples.clear();
  }

  void _updateDetailSwipe(PointerMoveEvent event) {
    if (_detailPointerId != event.pointer) return;
    _detailPointerLast = event.position;
    final start = _detailPointerStart;
    if (start == null) return;
    final offset = event.position - start;
    final dy = offset.dy;
    final dx = offset.dx.abs();
    switch (_detailGestureMode) {
      case _DetailGestureMode.undecided:
        // 位移过斜率（24px）后按主导方向一次性锁向；斜向 1.3 倍模糊带
        // 内继续等待，直到出现主导方向或松手（松手回退到翻页距离判定）。
        // 收起仅限竖屏封面页（歌词页让位给滚动，横屏无收起手势）。
        // 锁向距离 12 → 24px：12px 处主导轴尚不可靠，横划起手常见的
        // 轻微下弧线会先满足「纵向主导」误锁收起（页面被拖动、翻页
        // 被吞）；反向下滑起手带横向漂移也会误锁翻页。24px 处主导轴已
        // 稳定，且收起转场值仅走到 ≈0.99，页面与静止详情页视觉重合，
        // 锁向延迟无感知成本，横划与收起因此真正互斥。
        if (dy <= 24 && dx <= 24) return;
        // 收起手势：全页任意位置下滑响应（用户确认的最终行为）。
        if (dy > 24 && dy > dx * 1.3) {
          final size = MediaQuery.sizeOf(context);
          if (size.height >= size.width &&
              !_showLyrics &&
              !widget.coverHidden) {
            // 收起直接驱动 /player 路由转场控制器（XyPlayerSheetRoute），
            // 路由必然存在；取不到时（理论不可达）本手势作废。
            _detailGestureMode = _sheetRoute != null
                ? _DetailGestureMode.collapse
                : _DetailGestureMode.none;
          }
        } else if (dx > 24 && dx > dy * 1.3) {
          _detailGestureMode = _DetailGestureMode.flip;
        }
      case _DetailGestureMode.collapse:
        // 误锁自愈：快速滑动的单帧跳变仍可能把横划误锁进收起。若收起
        // 尚未产生可见位移（累计纵向 <24px）而当前样本已强横向主导，
        // 回弹路由转场并作废收起（mode=none），松手走翻页距离判定。
        if (dy < 24 && dx > 40 && dx > dy * 1.5) {
          _sheetRoute?.springBack();
          _detailGestureMode = _DetailGestureMode.none;
          break;
        }
        // 手势直接驱动路由形变转场（转场值 1 → 0），页面实时跟随手指；
        // 壳层静止由转场冻结标记保证。
        final route = _sheetRoute;
        if (route == null) {
          _detailGestureMode = _DetailGestureMode.none;
          break;
        }
        // 面板顶边跟随手指：进度 = 1 - 手指Y / 播放栏顶边（形变起点），
        // 手指滑到播放栏顶边时面板恰好缩回播放栏矩形。无起点信息
        // （深链直达详情页）时退回屏高估算。
        final barTop =
            xyPlayerSheetOrigin?.barRect.top ??
            MediaQuery.sizeOf(context).height * .85;
        final value = dy <= 0 ? 1.0 : (1 - dy / barTop).clamp(0.0, 1.0);
        route.dragValue = value;
        _collapseProgress = value;
        _collapseSamples.add((event.timeStamp, dy));
        if (_collapseSamples.length > 32) _collapseSamples.removeAt(0);
      case _DetailGestureMode.flip || _DetailGestureMode.none:
        break;
    }
  }

  void _finishDetailSwipe(PointerEvent event, double viewportWidth) {
    if (_detailPointerId != event.pointer) return;
    final mode = _detailGestureMode;
    final start = _detailPointerStart;
    final end = event is PointerCancelEvent
        ? null
        : (_detailPointerLast ?? event.position);
    // 速度采样必须在清空手势状态前读取：_clearDetailSwipe 会
    // _collapseSamples.clear()，先清后读会让速度判定恒为 0，松手收起
    // /回弹只能靠位移阈值兜底——慢速拖到中间松手时两者都可能不满足，
    // 面板无人驱动停在中间（收不回也弹不回）。
    final collapseVelocity = _collapseVelocity();
    _clearDetailSwipe();
    // 收起模式：松手按速度/进度决定收起或回弹；被系统取消（如通知栏
    // 手势抢走指针）时回弹。阈值与展开侧灵敏度对齐：快速下滑，或拖过
    // 96px（约 1/8 屏）即收起——短距轻拖也能收回，仅极短误触弹回；
    // 收起提交走 pop，转场从当前值反向播放——与单击收起同一条动画。
    if (mode == _DetailGestureMode.collapse) {
      if (event is PointerCancelEvent) {
        _sheetRoute?.springBack();
        return;
      }
      final barTop =
          xyPlayerSheetOrigin?.barRect.top ??
          MediaQuery.sizeOf(context).height * .85;
      final collapse =
          collapseVelocity > 180 || _collapseProgress <= 1 - 96 / barTop;
      if (collapse) {
        // 收起提交走路由自身的安全路径（与播放栏收起同一实现）：
        // 先播完收起动画（转场值到 0、status=dismissed）再移除路由。
        // 直接 Navigator.pop 会让 reverse 动画在久播帧预算被挤占或
        // 残留手势抢断时停在中途，路由永不 dispose → 半透明面板残影。
        final route = _sheetRoute;
        if (route != null) {
          route.collapseAndPop();
        } else {
          Navigator.of(context).pop();
        }
      } else {
        _sheetRoute?.springBack();
      }
      return;
    }
    if (start == null || end == null) return;

    final delta = end - start;
    final horizontalDistance = delta.dx.abs();
    final verticalDistance = delta.dy.abs();
    // Keep the gesture easy to trigger on narrow phones.  The previous
    // 84px/24% threshold made short, deliberate swipes get ignored.  A
    // smaller distance still requires a clear horizontal direction so the
    // vertical lyric scrolling gesture does not switch the page by accident.
    final requiredDistance = math.max(
      56.0,
      math.min(96.0, viewportWidth * .18),
    );
    if (horizontalDistance < requiredDistance ||
        horizontalDistance < verticalDistance * 1.3) {
      return;
    }
    if (delta.dx < 0 && !_showLyrics) {
      _showDetailPage(true);
    } else if (delta.dx > 0 && _showLyrics) {
      _showDetailPage(false);
    }
  }

  void _clearDetailSwipe() {
    _detailPointerId = null;
    _detailPointerStart = null;
    _detailPointerLast = null;
    _detailGestureMode = _DetailGestureMode.undecided;
    _collapseSamples.clear();
  }

  /// 收起松手速度：取最近 ≤100ms 采样估算（px/s），正值表示向下滑动。
  double _collapseVelocity() {
    final samples = _collapseSamples;
    if (samples.length < 2) return 0;
    final (t1, y1) = samples.last;
    var t0 = t1;
    var y0 = y1;
    for (final (t, y) in samples.reversed) {
      if (t1 - t >= const Duration(milliseconds: 100)) {
        t0 = t;
        y0 = y;
        break;
      }
      t0 = t;
      y0 = y;
    }
    final ms = (t1 - t0).inMilliseconds;
    if (ms <= 0) return 0;
    return (y1 - y0) / ms * 1000;
  }

  /// 启动视频画面。B 站插件歌曲走 [resolveVideoSource]；其他插件歌曲
  /// 在 [isMv] 为 true 时参考 BakaMusic 调用插件 `getMvSource` 解析 MV，
  /// 其余流程（视频层、进度同步、媒体通知桥接）与 B 站视频完全一致。
  Future<void> _startBilibiliVideo(QueueItem item, {bool isMv = false}) async {
    if (_videoLoading || _videoSongPath == item.path) return;
    if (!isMv && !_isBilibiliQueueItem(item)) {
      XyNotice.show(
        context,
        message: '当前歌曲不是哔哩哔哩插件歌曲',
        type: XyNoticeType.warning,
      );
      return;
    }
    final pluginData = item.pluginData;
    if (pluginData == null || pluginData.isEmpty) {
      XyNotice.show(
        context,
        message: isMv ? '当前歌曲缺少 MV 信息' : '当前歌曲缺少 B 站视频信息',
        type: XyNoticeType.error,
      );
      return;
    }
    List<EnabledMusicPlugin> plugins;
    try {
      plugins = await ref.read(enabledMusicPluginsProvider.future);
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: isMv
              ? '读取歌曲插件失败：${_errorText(error)}'
              : '读取哔哩哔哩插件失败：${_errorText(error)}',
          type: XyNoticeType.error,
        );
      }
      return;
    }
    final plugin = plugins
        .where((value) => value.id == item.pluginId)
        .firstOrNull;
    if (!mounted) return;
    if (plugin == null) {
      XyNotice.show(
        context,
        message: isMv ? '歌曲所属插件已停用或删除' : '哔哩哔哩插件已停用或删除',
        type: XyNoticeType.error,
      );
      return;
    }

    final notifier = ref.read(playerProvider.notifier);
    final resumeAudio = await notifier.pauseForVideo();
    if (!mounted || ref.read(playerProvider).current?.path != item.path) {
      if (resumeAudio) await notifier.resumeAfterVideo();
      return;
    }
    setState(() {
      _videoSongPath = item.path;
      _videoLoading = true;
      _videoClosing = false;
      _videoIsMv = isMv;
      _resumeAudioAfterVideo = resumeAudio;
      _videoError = null;
    });
    VideoPlaybackSession.songPath = item.path;
    VideoPlaybackSession.controller = null;
    VideoPlaybackSession.loading = true;
    VideoPlaybackSession.isMv = isMv;
    VideoPlaybackSession.resumeAudioAfterVideo = resumeAudio;
    VideoPlaybackSession.error = null;
    VideoPlaybackSession.changed();
    try {
      // 让位时序：上面的 setState 只是把 MV 覆盖层排进下一帧构建，动态
      // 壁纸的挂起与解码器释放在那一帧才真正发生。先等这一帧结束再取流
      // 起播，避免 MV 解码器与尚未释放的背景解码器在起播瞬间并存争抢。
      await WidgetsBinding.instance.endOfFrame;
      // MV 请求「最高档」哨兵值 2160P：baka 系插件按可用档位自动回落
      // 并在返回值里给出实际画质；B 站视频歌曲请求 1080P（匿名最高档）。
      final initialQuality = isMv ? '2160P' : '1080P';
      _videoQuality = initialQuality;
      _videoAvailableQualities = const [];
      VideoPlaybackSession.quality = initialQuality;
      VideoPlaybackSession.availableQualities = const [];
      _videoMuted = false;
      final controller = await _loadVideoControllerWithFallback(
        plugin: plugin,
        pluginData: pluginData,
        path: item.path,
        isMv: isMv,
        requestedQuality: initialQuality,
      );
      if (!mounted || _videoSongPath != item.path) {
        await controller.dispose();
        return;
      }
      await _attachVideoController(controller);
    } catch (error) {
      if (!mounted || _videoSongPath != item.path) return;
      // 失败不再退回音频播放页：保留 MV 覆盖层进入错误态，面板上可
      // 重新加载（自动降档搜索低画质）或手动切换画质。
      _enterVideoErrorState(error);
    }
  }

  /// 低于 [failedQuality] 的画质候选，按清晰度从高到低排列。优先取
  /// 插件回传的可用档位；插件未提供时回退内置档位。
  List<String> _lowerVideoQualityCandidates(String failedQuality) {
    final base = _videoAvailableQualities.isNotEmpty
        ? _videoAvailableQualities
        : const ['1080P', '720P', '480P'];
    final failedRank = _videoQualityRank(failedQuality);
    if (failedRank <= 0) return const [];
    final candidates =
        base
            .where(
              (quality) =>
                  _videoQualityRank(quality) > 0 &&
                  _videoQualityRank(quality) < failedRank,
            )
            .toList()
          ..sort(
            (a, b) => _videoQualityRank(b).compareTo(_videoQualityRank(a)),
          );
    return candidates;
  }

  /// 解析播放地址并初始化控制器：主地址失败时逐一尝试备用地址。
  /// 全部失败时抛出最后一个错误。
  Future<VideoPlayerController> _initVideoController(
    PluginVideoSource source,
  ) async {
    Object? lastVideoError;
    for (final url in <String>[source.url, ...source.backupUrls]) {
      VideoPlayerController? candidate;
      try {
        candidate = VideoPlayerController.networkUrl(
          Uri.parse(url),
          httpHeaders: source.headers,
          videoPlayerOptions: VideoPlayerOptions(
            // video_player 默认会在锁屏/切后台时暂停自身；视频歌曲需要
            // 和普通歌曲一样保持后台播放。
            allowBackgroundPlayback: true,
            mixWithOthers: true,
          ),
        );
        await candidate.initialize();
        return candidate;
      } catch (error) {
        lastVideoError = error;
        // 初始化失败的候选地址也要释放，避免连续尝试备用地址时泄漏
        // ExoPlayer/纹理资源。
        try {
          await candidate?.dispose();
        } catch (_) {}
      }
    }
    throw lastVideoError ?? Exception('视频地址无法播放');
  }

  /// 解析指定画质并初始化控制器；起播失败（地址失效/解码失败）时自动
  /// 搜索更低画质档位逐档回落重试（最多 3 档），全部失败抛出最后一次
  /// 错误。成功期间同步 [_videoQuality]、[_videoAvailableQualities] 与
  /// 共享会话的画质记录。
  Future<VideoPlayerController> _loadVideoControllerWithFallback({
    required EnabledMusicPlugin plugin,
    required Map<String, dynamic> pluginData,
    required String path,
    required bool isMv,
    required String requestedQuality,
  }) async {
    final runtime = ref.read(pluginRuntimeProvider);
    final source =
        await (isMv
                ? runtime.resolveMvSource(
                    plugin,
                    pluginData,
                    videoQuality: requestedQuality,
                  )
                : runtime.resolveVideoSource(
                    plugin,
                    pluginData,
                    videoQuality: requestedQuality,
                    path: path,
                  ))
            .timeout(const Duration(seconds: 25));
    if (source.availableQualities.isNotEmpty) {
      _videoAvailableQualities = source.availableQualities;
    }
    // 插件实际选中的画质优先于请求值（回落后的真实档位）。
    final appliedQuality = source.selectedQuality?.trim().isNotEmpty == true
        ? source.selectedQuality!.trim()
        : requestedQuality;
    _videoQuality = appliedQuality;
    Object? lastError;
    VideoPlayerController? controller;
    try {
      controller = await _initVideoController(source);
    } catch (error) {
      lastError = error;
    }
    if (controller != null) {
      VideoPlaybackSession.quality = _videoQuality;
      VideoPlaybackSession.availableQualities = _videoAvailableQualities;
      return controller;
    }
    // 起播失败：自动搜索更低画质逐档回落，给用户抢救出可播的档位。
    for (final quality in _lowerVideoQualityCandidates(
      appliedQuality,
    ).take(3)) {
      try {
        final fallback =
            await (isMv
                    ? runtime.resolveMvSource(
                        plugin,
                        pluginData,
                        videoQuality: quality,
                      )
                    : runtime.resolveVideoSource(
                        plugin,
                        pluginData,
                        videoQuality: quality,
                        path: path,
                      ))
                .timeout(const Duration(seconds: 25));
        if (fallback.availableQualities.isNotEmpty) {
          _videoAvailableQualities = fallback.availableQualities;
        }
        final candidate = await _initVideoController(fallback);
        _videoQuality = fallback.selectedQuality?.trim().isNotEmpty == true
            ? fallback.selectedQuality!.trim()
            : quality;
        VideoPlaybackSession.quality = _videoQuality;
        VideoPlaybackSession.availableQualities = _videoAvailableQualities;
        return candidate;
      } catch (error) {
        lastError = error;
        // 回落失败后恢复原档位，错误面板的手动画质切换以它为基准。
        _videoQuality = appliedQuality;
      }
    }
    throw lastError ?? Exception('视频地址无法播放');
  }

  /// 控制器初始化成功后的收尾：恢复倍速、绑定监听与共享会话并起播。
  /// 首次启动与错误面板重新加载共用。
  Future<void> _attachVideoController(VideoPlayerController controller) async {
    // MV/视频默认从头播放：不再同步音频播放进度（用户此前反馈
    // 同步进度导致 MV 起始位置随机），仅保留倍速跟随。
    final playbackSpeed = ref.read(playerProvider).playbackSpeed;
    await controller.setPlaybackSpeed(playbackSpeed);
    _bindVideoController(controller);
    _videoController = controller;
    VideoPlaybackSession.controller = controller;
    VideoPlaybackSession.loading = false;
    VideoPlaybackSession.error = null;
    VideoPlaybackSession.changed();
    VideoPlaybackSession.progressChanged();
    if (mounted) {
      setState(() {
        _videoLoading = false;
        _videoError = null;
      });
    }
    await controller.play();
    // MV/视频播放期间歌曲保持 pauseForVideo 的暂停态（不再静音起播做
    // 系统媒体时钟），关闭视频时由 _closeBilibiliVideo 调用
    // resumeAfterVideo 从歌曲自身位置无缝续播。
  }

  /// 视频加载/起播失败：保留 MV 覆盖层进入错误态（不退回音频播放页、
  /// 不恢复音频），错误面板提供重新加载与手动切换画质；关闭视频时
  /// 才按原逻辑恢复音频播放。
  void _enterVideoErrorState(Object error) {
    final errorText = _errorText(error);
    _videoController = null;
    VideoPlaybackSession.controller = null;
    VideoPlaybackSession.loading = false;
    VideoPlaybackSession.error = errorText;
    VideoPlaybackSession.quality = _videoQuality;
    VideoPlaybackSession.availableQualities = _videoAvailableQualities;
    VideoPlaybackSession.changed();
    if (!mounted) return;
    setState(() {
      _videoLoading = false;
      _videoError = errorText;
    });
  }

  /// 错误面板「重新加载」：释放失效控制器（MediaCodec 可能已被系统
  /// 回收）后按当前画质重新解析起播，失败时自动降档搜索低画质。
  Future<void> _reloadVideoPlayback() async {
    final item = ref.read(playerProvider).current;
    if (item == null || _videoSongPath != item.path) return;
    if (_videoLoading || _videoError == null) return;
    final pluginData = item.pluginData;
    if (pluginData == null || pluginData.isEmpty) return;
    EnabledMusicPlugin? plugin;
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      plugin = plugins.where((value) => value.id == item.pluginId).firstOrNull;
    } catch (_) {
      plugin = null;
    }
    if (plugin == null) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '歌曲所属插件已停用或删除',
          type: XyNoticeType.error,
        );
      }
      return;
    }
    // 释放已失效的控制器，腾出解码器资源再重新起播。
    final broken = _videoController;
    if (broken != null) {
      _unbindVideoController(broken);
      _videoController = null;
      VideoPlaybackSession.controller = null;
      try {
        await broken.dispose();
      } catch (_) {}
    }
    final quality = _videoQuality;
    setState(() {
      _videoError = null;
      _videoLoading = true;
    });
    VideoPlaybackSession.error = null;
    VideoPlaybackSession.loading = true;
    VideoPlaybackSession.changed();
    try {
      final controller = await _loadVideoControllerWithFallback(
        plugin: plugin,
        pluginData: pluginData,
        path: item.path,
        isMv: _videoIsMv,
        requestedQuality: quality,
      );
      if (!mounted || _videoSongPath != item.path) {
        await controller.dispose();
        return;
      }
      await _attachVideoController(controller);
    } catch (error) {
      if (!mounted || _videoSongPath != item.path) return;
      _enterVideoErrorState(error);
    }
  }

  /// 控制栏「画质」入口：优先展示插件返回的可用档位，未提供时回退
  /// 到内置档位；按需切换。
  Future<void> _pickVideoQuality() async {
    final qualities = _videoAvailableQualities.isNotEmpty
        ? _videoAvailableQualities
        : const ['1080P', '720P', '480P'];
    bool isSameQuality(String left, String right) =>
        left.toLowerCase() == right.toLowerCase();
    final picked = await showXyPlayerBottomSheet<String>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('画质选择'),
              ),
            ),
            for (final quality in qualities)
              ListTile(
                dense: true,
                title: Text(
                  isSameQuality(quality, _videoQuality)
                      ? '${quality.toUpperCase()}（当前）'
                      : quality.toUpperCase(),
                ),
                trailing: isSameQuality(quality, _videoQuality)
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(quality),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || isSameQuality(picked, _videoQuality)) return;
    await _switchVideoQuality(picked);
  }

  /// 切换视频画质：重新解析目标档位的播放地址，无缝替换控制器
  /// （保持播放进度与播放/暂停状态）；解析或起播失败时提示并保留原画质。
  Future<void> _switchVideoQuality(String quality) async {
    final item = ref.read(playerProvider).current;
    if (item == null || _videoSongPath != item.path || _videoLoading) return;
    final pluginData = item.pluginData;
    if (pluginData == null || pluginData.isEmpty) return;
    EnabledMusicPlugin? plugin;
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      plugin = plugins.where((value) => value.id == item.pluginId).firstOrNull;
    } catch (_) {
      plugin = null;
    }
    if (plugin == null) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '歌曲所属插件已停用或删除',
          type: XyNoticeType.error,
        );
      }
      return;
    }
    final oldController = _videoController;
    final resumePosition = oldController?.value.position ?? Duration.zero;
    final wasPlaying = oldController?.value.isPlaying ?? true;
    // 从错误面板切换时没有旧控制器，倍速跟随播放器全局设置。
    final previousSpeed =
        oldController?.value.playbackSpeed ??
        ref.read(playerProvider).playbackSpeed;
    setState(() => _videoLoading = true);
    try {
      final runtime = ref.read(pluginRuntimeProvider);
      final source = _videoIsMv
          ? await runtime
                .resolveMvSource(plugin, pluginData, videoQuality: quality)
                .timeout(const Duration(seconds: 25))
          : await runtime
                .resolveVideoSource(
                  plugin,
                  pluginData,
                  videoQuality: quality,
                  path: item.path,
                )
                .timeout(const Duration(seconds: 25));
      if (!mounted || _videoSongPath != item.path) return;
      VideoPlayerController? nextController;
      Object? lastError;
      for (final url in <String>[source.url, ...source.backupUrls]) {
        VideoPlayerController? candidate;
        try {
          candidate = VideoPlayerController.networkUrl(
            Uri.parse(url),
            httpHeaders: source.headers,
            videoPlayerOptions: VideoPlayerOptions(
              allowBackgroundPlayback: true,
              mixWithOthers: true,
            ),
          );
          await candidate.initialize();
          nextController = candidate;
          break;
        } catch (error) {
          lastError = error;
          try {
            await candidate?.dispose();
          } catch (_) {}
        }
      }
      if (nextController == null) {
        throw lastError ?? Exception('该画质暂不可用');
      }
      if (!mounted || _videoSongPath != item.path) {
        await nextController.dispose();
        return;
      }
      // 新控制器承接旧状态：进度、播放状态、倍速、静音，切换无感。
      await nextController.setPlaybackSpeed(previousSpeed);
      if (_videoMuted) {
        await nextController.setVolume(0);
      }
      if (resumePosition > Duration.zero) {
        await nextController.seekTo(resumePosition);
      }
      _bindVideoController(nextController);
      _videoController = nextController;
      VideoPlaybackSession.controller = nextController;
      VideoPlaybackSession.loading = false;
      VideoPlaybackSession.changed();
      VideoPlaybackSession.progressChanged();
      // 实际选中画质优先（插件可能对请求档位回落），并刷新可用档位。
      final appliedQuality = source.selectedQuality?.trim().isNotEmpty == true
          ? source.selectedQuality!.trim()
          : quality;
      if (source.availableQualities.isNotEmpty) {
        _videoAvailableQualities = source.availableQualities;
      }
      setState(() {
        _videoQuality = appliedQuality;
        _videoLoading = false;
        // 从错误面板手动切换画质成功：收起错误面板继续播放。
        _videoError = null;
      });
      VideoPlaybackSession.quality = appliedQuality;
      VideoPlaybackSession.availableQualities = _videoAvailableQualities;
      VideoPlaybackSession.error = null;
      if (wasPlaying) {
        await nextController.play();
      } else {
        await nextController.pause();
      }
      // 旧控制器已解绑，直接释放其原生纹理。
      _unbindVideoController(oldController);
      if (oldController != null &&
          VideoPlaybackSession.controller != oldController) {
        await oldController.dispose();
      }
    } catch (error) {
      if (!mounted || _videoSongPath != item.path) return;
      setState(() => _videoLoading = false);
      XyNotice.show(
        context,
        message: '切换 $quality 失败：${_errorText(error)}',
        type: XyNoticeType.error,
      );
    }
  }

  /// 控制栏「倍速」入口：弹出速度选择（仅作用于当前视频）。
  Future<void> _pickVideoSpeed() async {
    final controller = _videoController;
    if (controller == null) return;
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final current = controller.value.playbackSpeed;
    final picked = await showXyPlayerBottomSheet<double>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('倍速选择'),
              ),
            ),
            for (final speed in speeds)
              ListTile(
                dense: true,
                title: Text(
                  speed == 1.0
                      ? '1x（正常）'
                      : '${speed == speed.truncateToDouble() ? speed.truncate() : speed}x',
                ),
                trailing: (speed - current).abs() < 0.01
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(speed),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await controller.setPlaybackSpeed(picked);
  }

  /// 控制栏音量按钮：静音/恢复切换（视频音量归一为 0 或 1）。
  Future<void> _toggleVideoMute() async {
    final controller = _videoController;
    if (controller == null) return;
    setState(() => _videoMuted = !_videoMuted);
    await controller.setVolume(_videoMuted ? 0 : 1);
  }

  /// 控制栏「下载」入口：下载当前画质的视频到音乐下载目录。
  /// 复用歌曲下载链路（下载历史进度 + SAF 目录授权 + staging 中转），
  /// 但不写音频元数据、不进入「已下载歌曲」库。
  Future<void> _downloadCurrentVideo() async {
    // 视频下载同样可能跨越页面生命周期，统一用 ProviderContainer 读写
    // provider，避免 widget 销毁后 `ref.read` 抛 Bad state 把任务记为失败。
    final container = ProviderScope.containerOf(context, listen: false);
    final item = container.read(playerProvider).current;
    if (item == null || _videoSongPath != item.path) return;
    final pluginData = item.pluginData;
    if (pluginData == null || pluginData.isEmpty) {
      XyNotice.show(context, message: '该视频不支持下载', type: XyNoticeType.warning);
      return;
    }
    // 视频下载在历史记录中以「#video」后缀与音频下载区分。
    final videoSourcePath = '${item.path}#video';
    final historyNotifier = container.read(downloadHistoryProvider.notifier);
    if (historyNotifier.hasActiveDownload(videoSourcePath)) {
      XyNotice.show(context, message: '该 MV 正在下载中，可在“下载管理”查看进度');
      return;
    }
    final settings = container.read(settingsProvider).valueOrNull;
    final initialDirectory = await resolveMusicDownloadDirectory(settings);
    if (!mounted) return;
    final downloadDirectory = await ensureSafDirectoryAccess(
      context,
      ref,
      initialDirectory,
    );
    if (!mounted) return;
    if (downloadDirectory == null) {
      XyNotice.show(
        context,
        message: '已取消下载：下载目录未授权',
        type: XyNoticeType.warning,
      );
      return;
    }
    EnabledMusicPlugin? plugin;
    try {
      final plugins = await container.read(enabledMusicPluginsProvider.future);
      plugin = plugins.where((value) => value.id == item.pluginId).firstOrNull;
    } catch (_) {
      plugin = null;
    }
    if (plugin == null) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '歌曲所属插件已停用或删除',
          type: XyNoticeType.error,
        );
      }
      return;
    }
    final videoDuration =
        _videoController?.value.duration ??
        Duration(milliseconds: item.durationMs);
    final historyId = historyNotifier.begin(
      title: '${item.title}（MV）',
      artist: item.artist,
      album: item.album,
      quality: _displayVideoQuality,
      durationMs: videoDuration.inMilliseconds,
      sourcePath: videoSourcePath,
      pluginId: item.pluginId,
      pluginData: item.pluginData,
      coverUrl: item.coverUrl,
    );
    try {
      final runtime = container.read(pluginRuntimeProvider);
      // 重新解析当前画质拿最新地址：播放中的 URL 可能已接近过期。
      final source = _videoIsMv
          ? await runtime
                .resolveMvSource(
                  plugin,
                  pluginData,
                  videoQuality: _videoQuality,
                )
                .timeout(const Duration(seconds: 25))
          : await runtime
                .resolveVideoSource(
                  plugin,
                  pluginData,
                  videoQuality: _videoQuality,
                  path: item.path,
                )
                .timeout(const Duration(seconds: 25));
      if (container.read(playerProvider).current?.path != item.path) {
        throw Exception('歌曲已切换，请重新选择下载');
      }
      final usesSafDirectory = AndroidStorage.isTreeUri(downloadDirectory);
      final workDirectory = usesSafDirectory
          ? await resolveDownloadStagingDirectory()
          : downloadDirectory;
      await Directory(workDirectory).create(recursive: true);
      final videoTemplate =
          container
              .read(settingsProvider)
              .valueOrNull
              ?.downloadFilenameTemplate ??
          kDefaultDownloadFilenameTemplate;
      // 视频基名同样走命名模板；画质后缀保持原有行为（模板里 {quality}
      // 留空，避免与后缀重复）。
      final basename = renderDownloadFilename(
        videoTemplate,
        title: item.title,
        artist: item.artist,
        album: item.album,
        platform: item.pluginId ?? '',
        pluginData: item.pluginData,
      );
      final fileName = '$basename [$_displayVideoQuality].mp4';
      final destination = await resolveDownloadPath(
        directory: workDirectory,
        fileName: fileName,
        overwriteExisting: false,
      );
      final savedPath = await trackDownloadProgress(
        sink: historyProgressSink(historyNotifier, historyId),
        url: source.url,
        headers: source.headers,
        destPath: destination,
        download: () => downloadOnlineSong(
          url: source.url,
          destPath: destination,
          headersJson: jsonEncode(source.headers),
        ),
      );
      var finalPath = savedPath;
      if (usesSafDirectory) {
        finalPath = await AndroidStorage.copyFileToDirectory(
          directoryUri: downloadDirectory,
          sourcePath: savedPath,
          fileName: p.basename(savedPath),
          mimeType: 'video/*',
        );
        try {
          await File(savedPath).delete();
        } catch (_) {}
      }
      historyNotifier.complete(
        historyId,
        savedPath: finalPath,
        actualQuality: _displayVideoQuality,
      );
      if (mounted) {
        XyNotice.show(
          context,
          message: '下载完成：${p.basename(finalPath)}',
          type: XyNoticeType.success,
          duration: const Duration(milliseconds: 2600),
        );
      }
    } catch (error) {
      if (error is DownloadPausedSignal) {
        if (mounted) {
          XyNotice.show(context, message: '已暂停：${item.title}（MV）');
        }
      } else {
        historyNotifier.fail(historyId, _errorText(error));
        if (mounted) {
          XyNotice.show(
            context,
            message: '下载失败：${_errorText(error)}',
            type: XyNoticeType.error,
          );
        }
      }
    }
  }

  Future<void> _closeBilibiliVideo() async {
    if (_videoClosing) return;
    _videoClosing = true;
    _resetVideoOrientation();
    // 在后续释放原生视频纹理期间页面可能被移除；先缓存应用级播放器
    // notifier 与 ProviderContainer，避免 await 返回后再次访问已销毁页面的
    // WidgetRef（会抛 Bad state: Cannot use 'ref' after the widget was
    // disposed!）。
    final container = ProviderScope.containerOf(context, listen: false);
    final notifier = container.read(playerProvider.notifier);
    final controller = _videoController;
    final sessionOwnsController =
        controller != null && VideoPlaybackSession.controller == controller;
    final shouldResume = _resumeAudioAfterVideo;
    final songPath = _videoSongPath;
    await notifier.disableVideoMediaBridge();
    _videoController = null;
    _videoSongPath = null;
    _videoLoading = false;
    _videoError = null;
    _resumeAudioAfterVideo = false;
    VideoPlaybackSession.songPath = null;
    VideoPlaybackSession.controller = null;
    VideoPlaybackSession.loading = false;
    VideoPlaybackSession.isMv = false;
    VideoPlaybackSession.resumeAudioAfterVideo = false;
    VideoPlaybackSession.error = null;
    VideoPlaybackSession.resetQuality();
    VideoPlaybackSession.changed();
    VideoPlaybackSession.progressChanged();
    if (mounted) setState(() {});
    // 首页/迷你播放栏切歌时可能已经负责释放控制器，避免二次 dispose。
    _unbindVideoController(controller);
    if (sessionOwnsController) await controller.dispose();
    if (!mounted) {
      _videoClosing = false;
      return;
    }
    final current = container.read(playerProvider).current;
    if (shouldResume && current?.path == songPath) {
      // 桥接期间静音音频与歌曲共享同一时间线，直接从音频自身位置继续。
      // 不能用视频进度定位音频：MV 视频与音频时长不同，视频时钟越过
      // 音频自然末尾后音频已 completed，此时定位回跳/重播都会出错。
      await notifier.resumeAfterVideo();
    }
    _videoClosing = false;
  }

  /// 参考 BakaMusic 的 canPlayMusicVideo：非 B 站插件歌曲需要插件
  /// 声明 `getMvSource` 扩展，且歌曲携带 mv/mvId/videoId 等 MV 标识，
  /// 才在更多菜单中提供“播放MV”。
  Future<bool> _checkMvAvailable(QueueItem item) async {
    final pluginData = item.pluginData;
    if (item.pluginId == null || pluginData == null) return false;
    if (!PluginRuntimeService.hasMvIdentifier(pluginData)) return false;
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      final plugin = plugins
          .where((value) => value.id == item.pluginId)
          .firstOrNull;
      if (plugin == null || plugin.isLx) return false;
      return await ref
          .read(pluginRuntimeProvider)
          .pluginSupportsMvSource(plugin);
    } catch (_) {
      return false;
    }
  }

  /// 更多菜单：底部弹层（截图样式）。顶部为 5 个圆形快捷按钮
  /// （下载——本地歌曲时为歌词偏移/加到歌单/换源+还原/音质/关联歌词），
  /// 下方为设置列表。开关行与封面样式切换在弹层内直接生效；其余条目
  /// 收起弹层后由本页面拉起对应面板。
  Future<void> _showMoreMenu(QueueItem item) async {
    final notifier = ref.read(playerProvider.notifier);
    final restorable = await notifier.hasSwitchedSource(item.path);
    if (!mounted) return;
    final associated = await notifier.rememberedLyricsAssociation(item.path);
    if (!mounted) return;
    final viewport = MediaQuery.sizeOf(context);
    await showXyPlayerBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _PlayerMoreSheet(
        item: item,
        initialOffsetTenths: _lyricsOffsetTenths,
        isLandscape: viewport.width > viewport.height,
        restorableSource: restorable,
        hasLyricsAssociation: associated != null,
        onDownload: () => unawaited(_downloadCurrent(item)),
        onAddToPlaylist: () => unawaited(_addToPlaylist(item)),
        onSwitchSource: () => unawaited(_switchSource(item)),
        onRestoreSource: () => unawaited(_restoreSource(item)),
        onPickQuality: () => unawaited(_pickPlaybackQuality()),
        onLyricSettings: _showLyricSettings,
        onShare: () => unawaited(_showShareSheet(item)),
        onToggleDesktopLyrics: () => unawaited(_toggleDesktopLyrics()),
        onShowEffects: () => unawaited(_showEffectsSheet()),
        onLinkLyrics: () => unawaited(_linkLyrics(item)),
        onUnlinkLyrics: () => unawaited(_unlinkLyrics(item)),
        onShowLyricsOffset: () => unawaited(_showLyricsOffsetSheet(item)),
        onCycleCoverStyle: _cycleCoverStyle,
        onShowComments: () => _showComments(item),
        onPickSleepTimer: () => unawaited(_pickSleepTimer()),
        onShowSongInfo: () => unawaited(_showSongInfoSheet(item)),
        onShowSkipRange: () => unawaited(_showSkipRangeDialog()),
      ),
    );
  }

  /// 更多菜单「自定义播放区间」：按当前曲目时长弹出双滑块区间设置
  /// （左滑块=起始位置、右滑块=结束位置），确定后写回全局跳过头部/尾部秒数。
  Future<void> _showSkipRangeDialog() async {
    final durationSecs = ref.read(playerProvider).duration.round();
    if (durationSecs <= 0) {
      XyNotice.show(
        context,
        message: '请先开始播放再设置播放区间',
        type: XyNoticeType.warning,
      );
      return;
    }
    final settings = ref.read(settingsProvider).valueOrNull;
    final maxSec = durationSecs.toDouble();
    var head = settings?.skipHeadSeconds ?? 0.0;
    var end = maxSec - (settings?.skipTailSeconds ?? 0.0);
    // 初值越界/非法（如跳过时长超过曲长、尾部大于头部）时回退到整段区间。
    if (head < 0 || head > maxSec || end < head || end > maxSec) {
      head = 0.0;
      end = maxSec;
    }
    final result = await showDialog<(double, double)>(
      context: context,
      builder: (_) => _SkipRangeDialog(
        maxSeconds: durationSecs,
        initialHeadSeconds: head,
        initialEndSeconds: end,
      ),
    );
    if (result == null) return;
    await ref
        .read(settingsProvider.notifier)
        .setSkipHeadTail(headSeconds: result.$1, tailSeconds: result.$2);
  }

  /// 歌曲信息面板：展示平台、歌曲 ID/MID 与作者信息（作者可点进
  /// 作品列表页）。数据取自当前队列项的插件元数据。
  Future<void> _showSongInfoSheet(QueueItem item) async {
    // 识曲歌曲未关联洛雪插件时 pluginId 为空：按「自带 pluginId →
    // 播放回退缓存 → lx:// 路径/pluginData 推断」完整回退链兜底，
    // 否则来源会误显示为「本地音乐」且歌手行不可点（兼容修复前已
    // 持久化、无回退缓存的存量旧数据）。
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    final pluginId = recognizedPluginIdForDisplay(item, plugins);
    String? platform;
    if (pluginId != null && pluginId.isNotEmpty) {
      platform = plugins
          .where((plugin) => plugin.id == pluginId)
          .firstOrNull
          ?.name;
    }
    if (!mounted) return;
    final preload = ref.read(currentArtistAvatarsProvider);
    await showXyPlayerBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _SongInfoSheet(
        item: item,
        platform: platform ?? '本地音乐',
        onOpenArtist: pluginId == null || pluginId.isEmpty
            ? null
            : (artist) {
                Navigator.of(sheetContext).pop();
                unawaited(_openArtistWorks(item, artist));
              },
        // 歌曲条目只带歌手名时，按名走所属插件（万象等）的歌手搜索
        // 接口补头像；失败由解析器静默回退占位。解析器为全局实例，
        // 与 provider 层预取共享缓存，不会重复打接口。
        resolveAvatar: pluginId == null || pluginId.isEmpty
            ? null
            : (artistName) => ref
                  .read(artistAvatarResolverProvider)
                  .resolve(pluginId, artistName),
        // 预取结果：面板挂载即用，不再等补查完成。
        initialAvatars: item.path == preload.path ? preload.avatars : const {},
      ),
    );
  }

  /// 信息面板头像预解码（预取链路的最后一环）：
  /// provider 层已完成「URL 解析 + 封面磁盘缓存落盘 + 代理字节预热」，
  /// 这里补 precacheImage——按面板 38dp 头像的显示宽度解码进 ImageCache。
  /// 缺了这步，首帧仍要等一次解码（低端机上是几十毫秒的白位）。
  Future<void> _precacheAvatars(
    ({String path, Map<String, String> avatars}) preload,
  ) async {
    final cacheRoot = await ref.read(appDataDirProvider.future);
    if (!mounted) return;
    final dpr = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 3.0;
    final decodeWidth = coverDecodeWidthFor(38, devicePixelRatio: dpr);
    for (final raw in preload.avatars.values) {
      final url = normalizeCoverImageUrl(raw);
      if (url.isEmpty) continue;
      ImageProvider? provider;
      final cached = CoverDiskCache.peek(url);
      if (cached != null && cached.isNotEmpty) {
        provider = coverFileImageProvider(cached, decodeWidth);
      } else {
        final path = await CoverDiskCache.resolve(
          url,
          headers: coverImageNetworkHeaders(url),
          cacheRoot: cacheRoot,
        );
        if (!mounted) return;
        if (path != null && path.isNotEmpty) {
          provider = coverFileImageProvider(path, decodeWidth);
        } else if (needsCoverImageProxy(url)) {
          // 网易云 CDN 直连 403：代理字节已在 provider 层预热进共享缓存，
          // 这里取同一份 MemoryImage 并解码。
          provider = await coverPrewarmProxiedImage(
            url,
            decodeWidth: decodeWidth,
          );
          if (!mounted) return;
        }
      }
      if (provider == null) continue;
      try {
        await precacheImage(provider, context);
      } catch (_) {
        // 预解码失败无副作用：面板仍会自行加载并回退占位。
      }
      if (!mounted) return;
    }
  }

  /// 查看作者发布的歌曲：以歌曲数据里的歌手条目为目录项，复用搜索页
  /// 的歌手详情页加载作品。
  Future<void> _openArtistWorks(QueueItem item, SongArtistInfo artist) async {
    // 与 _showSongInfoSheet 一致：识曲歌曲按完整回退链兜底，保证
    // 「作品」入口打开后仍能定位到实际解析该歌的插件。
    final preload = ref.read(currentArtistAvatarsProvider);
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    final pluginId = recognizedPluginIdForDisplay(item, plugins);
    if (pluginId == null || pluginId.isEmpty) return;
    final plugin = plugins.where((plugin) => plugin.id == pluginId).firstOrNull;
    if (!mounted) return;
    if (plugin == null) {
      XyNotice.show(
        context,
        message: '歌曲所属插件已停用或删除',
        type: XyNoticeType.warning,
      );
      return;
    }
    final runtime = ref.read(pluginRuntimeProvider);
    // 歌手条目即平台原始歌手对象（name/id/mid 等），可直接作为
    // getArtistWorks 的 rawData；补齐 title/id 保证旧插件取到字段。
    final raw = Map<String, dynamic>.from(artist.raw);
    if (artist.name.isNotEmpty) {
      raw['name'] = artist.name;
      raw.putIfAbsent('title', () => artist.name);
    }
    if (artist.artistId.isNotEmpty) {
      raw.putIfAbsent('id', () => artist.artistId);
    }
    final isBilibili = isBilibiliPluginSource(plugin);
    if (isBilibili) {
      final video = item.pluginData;
      if (video != null) {
        final owner = video['owner'];
        final mid = video['mid'] ?? (owner is Map ? owner['mid'] : null);
        if (mid != null) raw.putIfAbsent('mid', () => mid);
        raw['bilibiliVideo'] = video;
      }
    }
    final catalog = PluginCatalogResult(
      pluginId: plugin.id,
      id: artist.artistId.isNotEmpty ? artist.artistId : artist.name,
      title: artist.name,
      subtitle: plugin.name,
      coverUrl: '',
      rawData: raw,
    );
    if (isBilibili) {
      try {
        // MusicFree bilibili 的视频搜索结果不一定带作者 UID，先通过原视频确认。
        raw['mid'] = await runtime.resolveBilibiliArtistMid(catalog);
      } catch (_) {
        // 网络失败时仍可打开页面，详情页的各入口各自处理错误和重试。
      }
      if (!mounted) return;
    }
    await Navigator.of(context).push<void>(
      XyAnimatedPageRoute(
        builder: (_) => OnlineCatalogDetailPage(
          title: artist.name,
          subtitle: plugin.name,
          coverUrl: effectiveArtistAvatar(
            artist.avatar,
            item.path == preload.path ? preload.avatars[artist.name] : null,
          ),
          categoryLabel: isBilibili ? 'UP主' : '歌手',
          bilibiliArtist: isBilibili ? (plugin: plugin, artist: catalog) : null,
          // 与歌曲信息面板一致：平台头像优先；缺失时按名补查（LX 源走
          // 公开搜索兜底），解析器缓存保证重复进入页面不重复打接口。
          resolveCoverUrl: (name) =>
              ref.read(artistAvatarResolverProvider).resolve(plugin.id, name),
          loadSongs: () async {
            final results = await runtime.getArtistSongs(plugin, catalog);
            return [
              for (final song in results)
                if (song.title.trim().isNotEmpty)
                  Song(
                    path: pluginSongPath(plugin, song),
                    title: song.title,
                    artist: song.artist,
                    album: song.album,
                    albumKey: song.album,
                    duration: (song.durationMs / 1000).round(),
                    format: '网络',
                    coverUrl: song.coverUrl,
                    pluginId: plugin.id,
                    pluginData: song.rawData,
                  ),
            ];
          },
        ),
      ),
    );
  }

  /// 歌词偏移子面板：滑杆 + 细调按钮 + 重置，实时生效并保存。
  void _showComments(QueueItem item) {
    unawaited(showXyPlayerBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      builder: (_) => CommentSheet(song: item),
    ));
  }

  /// 歌词偏移子面板：滑杆 + 细调 + 重置，实时生效并保存。
  Future<void> _showLyricsOffsetSheet(QueueItem item) async {
    await showXyPlayerBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _LyricsOffsetSheet(
        initialTenths: _lyricsOffsetTenths,
        onApply: (tenths) => unawaited(_applyLyricsOffset(item, tenths)),
      ),
    );
  }

  /// 解除当前歌曲的歌词关联（更多菜单「关联歌词」行的尾部按钮）。
  Future<void> _unlinkLyrics(QueueItem item) async {
    if (ref.read(playerProvider).current?.path != item.path) return;
    await ref.read(playerProvider.notifier).clearCurrentLyricsAssociation();
    if (!mounted) return;
    XyNotice.show(context, message: '已解除歌词关联', type: XyNoticeType.success);
  }

  /// 音效页面：跳转到完整音效设置页（均衡器/变速变调/混响/空间音效/高级音效）。
  Future<void> _showEffectsSheet() async {
    context.push('/effects-page');
  }

  /// 换源：选择目标插件搜索同名歌曲，替换当前播放并保存关联。
  Future<void> _switchSource(QueueItem item) async {
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    if (!mounted) return;
    if (plugins.isEmpty) {
      XyNotice.show(
        context,
        message: '请先在 设置 → 插件 中启用插件',
        type: XyNoticeType.warning,
      );
      return;
    }
    final picked = await showSourceSwitchSheet(
      context,
      ref,
      title: item.title,
      artist: item.artist,
      durationMs: item.durationMs,
      excludePath: item.path,
    );
    if (picked == null || !mounted) return;
    final (plugin, replacement) = picked;
    // 崩溃现场埋点：记录「正在换源」与目标插件，崩溃文件的上下文行据此
    // 能把候选范围收窄到这段异步链路。
    ErrorContext.noteAction('换源:${plugin.id}');
    // 提前取 notifier：等待期间页面可能被销毁，届时 ref 已失效，
    // await 之后再 ref.read 会抛「Cannot use "ref" after the widget was
    // disposed.」。notifier 不随 widget 生命周期销毁，提前取出仍可完成换源。
    final playerNotifier = ref.read(playerProvider.notifier);
    // 收藏与歌单里的同一首歌同步原位换源，保持列表数据一致。
    await syncReplacementToCollections(
      ref,
      originalPath: item.path,
      plugin: plugin,
      replacement: replacement,
    );
    final applied = await playerNotifier.switchSource(
      item.path,
      replacementToQueueItem(plugin, replacement),
    );
    if (!mounted) return;
    XyNotice.show(
      context,
      message: applied ? '已切换到 ${plugin.name} 音源' : '当前播放队列中已没有这首歌',
      type: applied ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  /// 还原换源：恢复为换源前的原始音源并立即重播。
  Future<void> _restoreSource(QueueItem item) async {
    final restored = await ref
        .read(playerProvider.notifier)
        .restoreSource(item.path);
    if (!mounted) return;
    XyNotice.show(
      context,
      message: restored ? '已还原为原始音源' : '当前歌曲未换过源，无法还原',
      type: restored ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  Future<void> _showShareSheet(QueueItem item) async {
    await showSongShareSheet(
      context,
      ref: ref,
      song: item,
      extraActions: [
        Builder(
          builder: (rowContext) => shareMenuRow(
            rowContext,
            leading: const Icon(Icons.image_outlined),
            title: '保存为分享图片',
            onTap: () {
              Navigator.of(rowContext, rootNavigator: true).pop();
              unawaited(_createShareImagePreview(item));
            },
          ),
        ),
      ],
    );
  }

  Future<void> _createShareImagePreview(QueueItem item) async {
    try {
      final bytes = await _buildShareImage(item);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('分享图片预览'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 560, maxWidth: 420),
            child: InteractiveViewer(
              minScale: .8,
              maxScale: 3,
              child: Image.memory(bytes, fit: BoxFit.contain),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final saved = await _saveShareImage(bytes);
                if (saved && dialogContext.mounted) {
                  Navigator.pop(dialogContext);
                }
              },
              child: const Text('保存到本地'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '生成分享图片失败：${_errorText(error)}',
          type: XyNoticeType.error,
        );
      }
    }
  }

  Future<bool> _saveShareImage(Uint8List bytes) async {
    try {
      final fileName =
          'xy_music_share_${DateTime.now().millisecondsSinceEpoch}.png';
      bool saved;
      if (Platform.isAndroid) {
        saved =
            await _galleryChannel.invokeMethod<bool>('saveImage', {
              'bytes': bytes,
              'fileName': fileName,
            }) ??
            false;
      } else {
        // 其他桌面平台保留文件保存能力；Android 直接写入系统相册，
        // 不再弹出目录选择器。
        final path = await FilePicker.platform.saveFile(
          dialogTitle: '保存分享图片',
          fileName: fileName,
          type: FileType.custom,
          allowedExtensions: const ['png'],
          bytes: bytes,
        );
        saved = path != null && path.isNotEmpty;
      }
      if (!mounted || !saved) return false;
      XyNotice.show(context, message: '分享图片已保存', type: XyNoticeType.success);
      return true;
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '保存分享图片失败：${_errorText(error)}',
          type: XyNoticeType.error,
        );
      }
      return false;
    }
  }

  Future<Uint8List> _buildShareImage(QueueItem item) async {
    const width = 450.0;
    const height = 600.0;
    final accentColor = Theme.of(context).colorScheme.primary;
    final settings = ref.read(settingsProvider).valueOrNull;
    final backgroundBytes = await _shareBackgroundBytes(item, settings);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final bounds = const Rect.fromLTWH(0, 0, width, height);
    if (backgroundBytes != null && backgroundBytes.isNotEmpty) {
      final codec = await ui.instantiateImageCodec(
        backgroundBytes,
        targetWidth: width.toInt(),
      );
      final frame = await codec.getNextFrame();
      final image = frame.image;
      final source = Rect.fromLTWH(
        0,
        0,
        image.width.toDouble(),
        image.height.toDouble(),
      );
      final scale = math.max(width / image.width, height / image.height);
      final destination = Rect.fromCenter(
        center: bounds.center,
        width: image.width * scale,
        height: image.height * scale,
      );
      final paint = Paint()
        ..filterQuality = FilterQuality.high
        ..imageFilter = ui.ImageFilter.blur(sigmaX: 2, sigmaY: 2);
      canvas.drawImageRect(image, source, destination, paint);
      image.dispose();
    } else {
      final gradient = LinearGradient(
        colors: [
          accentColor.withValues(alpha: .9),
          const Color(0xFF171323),
          const Color(0xFF0A0A0F),
        ],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      );
      canvas.drawRect(bounds, Paint()..shader = gradient.createShader(bounds));
    }
    canvas.drawRect(
      bounds,
      Paint()..color = Colors.black.withValues(alpha: .34),
    );
    final user = ref.read(authProvider).user;
    final userName = user?.nickname.trim() ?? '';
    final greeting = userName.isEmpty
        ? 'XY Music 给你分享了一首歌'
        : '$userName 给你分享了一首歌';
    _paintText(
      canvas,
      greeting,
      const Offset(30, 30),
      maxWidth: width - 60,
      fontSize: 18,
      color: Colors.white.withValues(alpha: .94),
      fontWeight: userName.isEmpty ? FontWeight.w600 : FontWeight.w800,
      maxLines: 3,
    );
    _paintText(
      canvas,
      item.title.trim().isEmpty ? '未知歌曲' : item.title.trim(),
      const Offset(30, 475),
      maxWidth: width - 60,
      fontSize: 38,
      color: Colors.white,
      fontWeight: FontWeight.w800,
      maxLines: 2,
    );
    _paintText(
      canvas,
      item.artist.trim().isEmpty ? '未知歌手' : item.artist.trim(),
      const Offset(32, 545),
      maxWidth: width - 64,
      fontSize: 18,
      color: Colors.white.withValues(alpha: .78),
      fontWeight: FontWeight.w500,
      maxLines: 1,
    );
    final picture = recorder.endRecording();
    final image = await picture.toImage(width.toInt(), height.toInt());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    if (data == null) throw Exception('图片编码失败');
    return data.buffer.asUint8List();
  }

  void _paintText(
    Canvas canvas,
    String text,
    Offset offset, {
    required double maxWidth,
    required double fontSize,
    required Color color,
    required FontWeight fontWeight,
    int maxLines = 1,
    TextAlign textAlign = TextAlign.left,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: fontWeight,
          shadows: const [Shadow(color: Colors.black54, blurRadius: 8)],
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: textAlign,
      maxLines: maxLines,
      ellipsis: '…',
    )..layout(maxWidth: maxWidth);
    painter.paint(canvas, offset);
  }

  Future<Uint8List?> _shareBackgroundBytes(
    QueueItem item,
    AppSettings? settings,
  ) async {
    final coverUrl = normalizeCoverImageUrl(item.coverUrl);
    if (coverUrl.startsWith('http://') || coverUrl.startsWith('https://')) {
      // 在线封面：先带浏览器 UA/Referer 直连（网易云等 CDN 对默认 UA 返回 403），
      // 失败后再走 Rust 图片代理兜底（部分运营商网络直连 126.net 也会 403）。
      try {
        final response = await http
            .get(
              Uri.parse(coverUrl),
              headers: coverImageNetworkHeaders(coverUrl),
            )
            .timeout(const Duration(seconds: 8));
        if (response.statusCode >= 200 &&
            response.statusCode < 300 &&
            response.bodyBytes.isNotEmpty) {
          return response.bodyBytes;
        }
      } catch (_) {}
      try {
        final dataUrl = await proxyImage(
          url: coverUrl,
          referer: 'https://music.163.com/',
        );
        final comma = dataUrl.indexOf(',');
        if (comma > 0 && dataUrl.substring(0, comma).contains(';base64')) {
          final decoded = base64Decode(dataUrl.substring(comma + 1));
          if (decoded.isNotEmpty) return decoded;
        }
      } catch (_) {}
    } else if (coverUrl.isNotEmpty && !coverUrl.startsWith('content://')) {
      // 本地路径封面：插件歌曲可能携带 file:// 或绝对路径的缓存封面。
      try {
        var path = coverUrl;
        if (path.startsWith('file://')) path = path.substring('file://'.length);
        final file = File(path);
        if (await file.exists()) return await file.readAsBytes();
      } catch (_) {}
    }
    if (playbackSourceTypeFor(item) == PlaybackSourceType.localFile) {
      try {
        final dbPath = await ref.read(dbPathProvider.future);
        final cacheRoot = await ref.read(appDataDirProvider.future);
        final path = await getSongCover(
          dbPath: dbPath,
          cacheRoot: cacheRoot,
          path: item.path,
        );
        if (path.trim().isNotEmpty && await File(path).exists()) {
          return await File(path).readAsBytes();
        }
      } catch (_) {}
    }
    final wallpaper = settings?.customBackgroundPath.trim() ?? '';
    // 壁纸可能是动态视频：这里要的是「一张图」的字节，视频一旦
    // readAsBytes 会整段落进内存，直接跳过走默认色。
    if (wallpaper.isNotEmpty &&
        !xyIsVideoWallpaperPath(wallpaper) &&
        await File(wallpaper).exists()) {
      return await File(wallpaper).readAsBytes();
    }
    return null;
  }

  Future<void> _toggleDesktopLyrics() async {
    final currentlyEnabled =
        ref.read(settingsProvider).valueOrNull?.desktopLyricsEnabled ?? false;
    final nextEnabled = !currentlyEnabled;

    if (nextEnabled) {
      if (!Platform.isAndroid) {
        if (mounted) {
          XyNotice.show(
            context,
            message: '当前平台不支持桌面歌词',
            type: XyNoticeType.warning,
          );
        }
        return;
      }
      // 权限规范：手动开启小窗类功能时才检测并询问跳转授权页。
      if (!await MiniPlayerOverlayBridge.hasOverlayPermission()) {
        if (mounted) {
          XyNotice.show(
            context,
            message: '请授予悬浮窗权限后再开启桌面歌词',
            type: XyNoticeType.warning,
          );
          await MiniPlayerOverlayBridge.requestOverlayPermission();
        }
        return;
      }
      final started = await DesktopLyricsBridge.setEnabled(true);
      if (!started) {
        if (mounted) {
          XyNotice.show(
            context,
            message: '桌面歌词启动失败，请重试',
            type: XyNoticeType.warning,
          );
        }
        return;
      }
    } else {
      await DesktopLyricsBridge.setEnabled(false);
    }

    await ref
        .read(settingsProvider.notifier)
        .setDesktopLyricsEnabled(nextEnabled);
    if (!mounted) return;
    XyNotice.show(
      context,
      message: nextEnabled ? '桌面歌词样式请在设置中修改' : '桌面歌词已关闭',
      type: XyNoticeType.success,
    );
  }

  /// 歌词设置底部面板：颜色（未播/已播）、字号（主/迷你）、翻译/罗马音
  /// 开关、逐字动效、对齐方式集中一处调整，即时写入设置。
  /// 设置页「播放详情页歌词-歌词设置」共用同一面板与同一份数据。
  Future<void> _showLyricSettings() {
    return showLyricSettingsSheet(context);
  }

  /// 播放/关闭 MV 或 Bilibili 视频：当前正在播放则关闭，否则按类型启动。
  Future<void> _toggleInlineBilibiliVideo(QueueItem item) async {
    _showInlineVideoControls(hideAfterDelay: false);
    try {
      await _inlineVideoSession.toggle(item);
    } catch (error) {
      if (!mounted) return;
      XyNotice.show(
        context,
        message: '视频加载失败：${_errorText(error)}',
        type: XyNoticeType.warning,
      );
    }
  }

  void _showInlineVideoControls({bool hideAfterDelay = true}) {
    _inlineVideoControlsTimer?.cancel();
    if (!_inlineVideoControlsVisible) {
      setState(() => _inlineVideoControlsVisible = true);
    }
    if (!hideAfterDelay) return;
    _inlineVideoControlsTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _inlineVideoControlsVisible = false);
    });
  }

  void _toggleInlineVideoControls() {
    if (!_inlineVideoControlsVisible) {
      _showInlineVideoControls();
      return;
    }
    _inlineVideoControlsTimer?.cancel();
    setState(() => _inlineVideoControlsVisible = false);
  }

  Widget _collapsePlayerButton() => IconButton(
    tooltip: '收起播放页',
    icon: const Icon(Icons.keyboard_arrow_down, size: 28, color: Colors.white),
    onPressed: () {
      final route = _sheetRoute;
      if (route != null) {
        route.collapseAndPop();
      } else {
        Navigator.of(context).pop();
      }
    },
  );

  Widget _buildInlineVideoBackground(Widget controls, QueueItem current) {
    final controller = _inlineVideoSession.controller;
    final visible = _inlineVideoControlsVisible;
    final size = controller?.value.size;
    return XyVideoWallpaperSuspendScope(
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (controller == null)
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            if (controller != null && size != null &&
                size.width > 0 && size.height > 0)
              Center(
                child: SizedBox.expand(
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: SizedBox(
                      width: size.width,
                      height: size.height,
                      child: VideoPlayer(controller),
                    ),
                  ),
                ),
              ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleInlineVideoControls,
              child: const SizedBox.expand(),
            ),
            if (visible)
              Positioned(
                top: 0,
                left: 4,
                right: 4,
                child: SafeArea(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _collapsePlayerButton(),
                      IconButton(
                        tooltip: '更多',
                        icon: const Icon(
                          Icons.more_horiz_rounded,
                          color: Colors.white,
                        ),
                        onPressed: () {
                          _inlineVideoControlsTimer?.cancel();
                          unawaited(_showMoreMenu(current).whenComplete(() {
                            if (mounted) _showInlineVideoControls();
                          }));
                        },
                      ),
                    ],
                  ),
                ),
              ),
            Align(
              alignment: Alignment.bottomCenter,
              child: IgnorePointer(
                ignoring: !visible,
                child: AnimatedSlide(
                  offset: visible ? Offset.zero : const Offset(0, 1),
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: const Duration(milliseconds: 260),
                    child: Listener(
                      onPointerDown: (_) => _showInlineVideoControls(),
                      child: SafeArea(
                        top: false,
                        minimum: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: const Color(0x993C3C3C),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: controls,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleMvOrVideo(QueueItem item) async {
    if (_isBilibiliQueueItem(item)) {
      await _toggleInlineBilibiliVideo(item);
      return;
    }
    if (_videoSongPath == item.path) {
      await _closeBilibiliVideo();
      return;
    }
    if (!await _checkMvAvailable(item)) {
      if (!mounted) return;
      XyNotice.show(context, message: '暂无可播放的 MV', type: XyNoticeType.info);
      return;
    }
    await _startBilibiliVideo(item, isMv: true);
  }

  /// MV 横竖屏切换：横屏时锁定横向并进入沉浸式全屏（隐藏状态栏/导航栏，
  /// 视频铺满整屏）；切回竖屏时恢复系统默认方向。播放详情页常态即
  /// immersiveSticky 沉浸（initState 设置），竖屏分支保持同一模式即可。
  Future<void> _toggleVideoOrientation() async {
    final next = !_videoLandscape;
    if (!mounted) return;
    setState(() => _videoLandscape = next);
    await SystemChrome.setPreferredOrientations(
      next
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : DeviceOrientation.values,
    );
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // 模式切换会重置系统栏样式，重新声明透明状态栏（同 initState 注释）；
    // 同时叠加原生硬隐藏兜底（Android 15 部分机型 SystemChrome 失效）。
    await _systemUiChannel.invokeMethod<bool>('setStatusBarHidden', {
      'hidden': true,
    });
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(statusBarColor: Colors.transparent),
    );
  }

  /// 视频关闭或页面退出时解除横屏锁定。播放详情页仍在前台（视频关闭
  /// 场景）时保持 immersiveSticky 沉浸；页面退出由 dispose 统一恢复
  /// edgeToEdge。
  void _resetVideoOrientation() {
    if (!_videoLandscape) return;
    _videoLandscape = false;
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    unawaited(_hideStatusBar());
  }

  Future<void> _addToPlaylist(QueueItem item) async {
    final result = await showPlaylistPicker(context, items: [item]);
    if (!mounted || result == null) return;
    final playlist = ref
        .read(playlistsProvider)
        .where((value) => value.id == result.playlistId)
        .firstOrNull;
    final name = playlist?.name;
    XyNotice.show(
      context,
      message: result.existsCount > 0
          ? (name == null ? '该歌曲已在歌单中' : '该歌曲已在歌单“$name”中')
          : (name == null ? '已添加到歌单' : '已添加到歌单“$name”'),
      type: result.existsCount > 0
          ? XyNoticeType.warning
          : XyNoticeType.success,
    );
  }

  /// 歌词偏移实时应用（偏移子面板的滑杆/chip 每次变动都会调用）：
  /// 静默保存并更新页面状态，不弹提示——弹窗内的偏移标签本身就是反馈。
  Future<void> _applyLyricsOffset(QueueItem item, int tenths) async {
    if (ref.read(playerProvider).current?.path != item.path) return;
    try {
      await _saveLyricsOffset(item.path, tenths);
      if (!mounted || ref.read(playerProvider).current?.path != item.path) {
        return;
      }
      setState(() => _lyricsOffsetTenths = clampLyricsOffsetTenths(tenths));
      // 底栏迷你歌词读的是同一份偏移（lyricsOffsetTenthsProvider），这里让
      // 它立即失效重读，避免「居中歌词已按新偏移换行、迷你歌词还按旧偏移」。
      ref.invalidate(lyricsOffsetTenthsProvider(item.path));
    } catch (_) {
      // 保存失败保持现状：子面板展示的值可能与持久化值短暂不一致，
      // 下次重进弹窗会从页面状态重新读取。
    }
  }

  Future<void> _pickPlaybackQuality() async {
    final item = ref.read(playerProvider).current;
    if (item == null) return;
    if (_isBilibiliQueueItem(item)) {
      XyNotice.show(context, message: qualityDisplayLabel(bilibiliOriginalAudioQuality));
      return;
    }
    // 当前音质取播放器实际状态（正在播放歌曲的档位），无记录时回退
    // 设置的在线默认音质——弹窗勾选回显与播放页徽标保持一致。
    final playbackQuality = ref.read(playerProvider).currentQuality.trim();
    final current = playbackQuality.isNotEmpty
        ? playbackQuality
        : ref.read(settingsProvider).valueOrNull?.onlineDefaultQuality ??
              '320k';
    // 同一首歌+插件的音质探测有缓存：缓存命中时跳过提示，只有首次真正
    // 需要联网探测才显示「正在读取插件支持的音质…」，避免每次点击弹窗。
    final runtime = ref.read(pluginRuntimeProvider);
    final raw = item.pluginData;
    final pluginId = item.pluginId?.trim() ?? '';
    bool cached = false;
    if (raw != null && raw.isNotEmpty && pluginId.isNotEmpty) {
      try {
        final plugins = await ref.read(enabledMusicPluginsProvider.future);
        final plugin = plugins
            .where((value) => value.id == pluginId)
            .firstOrNull;
        if (plugin != null && runtime.hasDiscoveredQualities(plugin, raw)) {
          cached = true;
        }
      } catch (_) {}
    }
    final qualities = await _discoverQualityOptions(item, preferred: current);
    if (!mounted) return;
    if (!cached) XyNotice.show(context, message: '正在读取插件支持的音质…');
    // 音质菜单右侧文件大小：有损档位先用码率×时长估算占位，无损/未知
    // 档位随后异步探测真实直链大小（成功无 ≈ 前缀，探测中显示进度圈）。
    final qualitySizes = <String, _QualitySize?>{};
    final probing = <String>{};
    // 优先用搜索阶段已声明的真实体积（Rust 搜索随 types/lx_types 下发
    // QQ 全档位大小），声明缺失的档位再按码率估算。
    final declaredSizes = declaredQualitySizes(item.pluginData);
    for (final value in qualities) {
      final declaredBytes = parseLxDeclaredSize(declaredSizes[value] ?? '');
      if (declaredBytes != null && declaredBytes > 0) {
        qualitySizes[value] = _QualitySize(declaredBytes);
        continue;
      }
      final bytes = estimateLossyDownloadSizeBytes(value, item.durationMs);
      if (bytes != null) {
        qualitySizes[value] = _QualitySize(bytes, estimated: true);
      }
    }
    var probingStarted = false;
    Widget sizeTrailing(BuildContext sheetContext, String value) {
      final size = qualitySizes[value];
      if (size == null) {
        if (probing.contains(value)) {
          return const SizedBox.square(
            dimension: 12,
            child: CircularProgressIndicator(strokeWidth: 1.6),
          );
        }
        return Text(
          '未知',
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(sheetContext).colorScheme.onSurfaceVariant,
          ),
        );
      }
      final text = '${size.estimated ? '≈' : ''}${_formatFileSize(size.bytes)}';
      return Text(
        text,
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(sheetContext).colorScheme.onSurfaceVariant,
        ),
      );
    }

    Future<void> startProbing(
      BuildContext sheetContext,
      StateSetter setSheetState,
    ) async {
      for (final value in qualities) {
        if (qualitySizes.containsKey(value)) continue;
        probing.add(value);
        unawaited(
          _probeDownloadSize(item, value).then((bytes) {
            if (!sheetContext.mounted) return;
            setSheetState(() {
              probing.remove(value);
              qualitySizes[value] = bytes != null && bytes > 0
                  ? _QualitySize(bytes)
                  : null;
            });
          }),
        );
      }
    }

    final quality = await showXyPlayerBottomSheet<String>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      builder: (context) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          if (!probingStarted) {
            probingStarted = true;
            unawaited(startProbing(sheetContext, setSheetState));
          }
          return SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final value in qualities)
                    _qualityOptionTile(
                      sheetContext,
                      value: value,
                      selected: value == current,
                      trailing: sizeTrailing(sheetContext, value),
                      onTap: () => Navigator.pop(sheetContext, value),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (!mounted || quality == null || quality == current) return;
    XyNotice.show(context, message: '正在切换为 ${_qualityLabel(quality)}…');
    await ref.read(playerProvider.notifier).setCurrentQuality(quality);
    if (!mounted) return;
    final error = ref.read(playerProvider).errorMessage;
    XyNotice.show(
      context,
      message: error ?? '已切换为 ${_qualityLabel(quality)}',
      type: error == null ? XyNoticeType.success : XyNoticeType.error,
    );
  }

  /// 音质菜单单选行（图三样式）：选中项为圆角主题色填充块 + 主题色文字，
  /// 未选中项无填充、文字仍用常规前景色。
  Widget _qualityOptionTile(
    BuildContext context, {
    required String value,
    required bool selected,
    required Widget trailing,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Ink(
            decoration: BoxDecoration(
              color: selected ? scheme.primary.withValues(alpha: .16) : null,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _qualityLabel(value),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected ? scheme.primary : scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  trailing,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 按显示名称去重音质选项。插件可能同时返回 flac/lossless/sq 等映射到
  /// 同一档位名称的别名 token（master 系列同理），不去重时选择器会出现
  /// 两个“无损 FLAC”或两个“超清母带”。同组别名若包含当前选中的
  /// token，则用选中 token 替换该组保留项，保证勾选状态能正确回显；
  /// 最终顺序由调用方按档位排序。
  List<String> _dedupeQualityByLabel(List<String> qualities, String preferred) {
    final trimmed = preferred.trim();
    final seenLabels = <String>{};
    final result = <String>[];
    for (final value in qualities) {
      final label = _qualityLabel(value);
      if (!seenLabels.add(label)) continue;
      // 同组别名的第一个保留项：若之后发现选中的 token 同组，会替换它。
      result.add(value);
    }
    if (trimmed.isNotEmpty &&
        qualities.contains(trimmed) &&
        !result.contains(trimmed)) {
      final label = _qualityLabel(trimmed);
      final index = result.indexWhere((v) => _qualityLabel(v) == label);
      if (index >= 0) result[index] = trimmed;
    }
    return result;
  }

  Future<List<String>> _discoverQualityOptions(
    QueueItem item, {
    String? preferred,
  }) async {
    if (_isBilibiliQueueItem(item)) return const [bilibiliOriginalAudioQuality];
    final current = preferred?.trim() ?? '';
    final fallback = <String>{if (current.isNotEmpty) current};
    final raw = item.pluginData;
    final pluginId = item.pluginId?.trim() ?? '';
    if (raw == null || raw.isEmpty || pluginId.isEmpty) {
      return fallback.isEmpty ? const ['320k'] : fallback.toList();
    }
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      final plugin = plugins.where((value) => value.id == pluginId).firstOrNull;
      if (plugin == null) {
        return fallback.isEmpty ? const ['320k'] : fallback.toList();
      }
      final discovered = await ref
          .read(pluginRuntimeProvider)
          .discoverQualities(plugin, raw, preferredQuality: current)
          // 逐音质探测可能因插件网络问题长时间无响应，超时后回退到
          // 当前音质，保证下载/切音质弹窗一定能弹出。
          .timeout(
            const Duration(seconds: 12),
            onTimeout: () => const <String>[],
          );
      final result = <String>{...discovered, ...fallback};
      final list = result.isEmpty ? const ['320k'] : result.toList();
      // 去重后再按档位（高 → 低）排序：与播放详情页音质菜单期望顺序一致
      // （Master → Atmos 2.0 → Atmos → Dolby → Vinyl → Hires → FLAC Hires
      // → FLAC → 320K → 192K → 128K → 96K），超时/异常路径返回未排序
      // 列表，统一排一次保证选择器始终“高清在上、流畅在最下”。
      return _dedupeQualityByLabel(list, current)..sort((a, b) {
        final rank = qualityTierRank(b).compareTo(qualityTierRank(a));
        return rank != 0 ? rank : a.compareTo(b);
      });
    } catch (_) {
      return fallback.isEmpty ? const ['320k'] : fallback.toList();
    }
  }

  /// 同步构造音质下拉框的初始列表：只取插件快照里声明的音质与当前音质，
  /// 不发起任何网络请求，保证下载弹窗立即弹出；完整列表随后由
  /// [_discoverQualityOptions] 在弹窗内异步补齐。
  List<String> _declaredQualityOptions(QueueItem item, String preferred) {
    if (_isBilibiliQueueItem(item)) return const [bilibiliOriginalAudioQuality];
    final current = preferred.trim();
    final tokens = <String>{
      ...declaredQualityTokens(item.pluginData),
      if (current.isNotEmpty) current,
    };
    if (tokens.isEmpty) tokens.add('320k');
    final list = _dedupeQualityByLabel(tokens.toList(), current);
    // 与 [_discoverQualityOptions] 一致：按档位高 → 低排序。
    list.sort((a, b) {
      final rank = qualityTierRank(b).compareTo(qualityTierRank(a));
      return rank != 0 ? rank : a.compareTo(b);
    });
    return list;
  }

  /// 有损档位按码率×时长给出的即时估算值；无损/未知档位返回 null。
  _QualitySize? _estimateDownloadSize(QueueItem item, String quality) {
    final bytes = estimateLossyDownloadSizeBytes(quality, item.durationMs);
    return bytes == null ? null : _QualitySize(bytes, estimated: true);
  }

  /// 提取插件快照中声明的音质真实体积（token → 字节）。Rust 搜索随
  /// types/lx_types 下发 QQ 全档位大小，弹窗直接展示、无需逐档实测。
  Map<String, int> _declaredQualitySizeMap(QueueItem item) {
    final result = <String, int>{};
    declaredQualitySizes(item.pluginData).forEach((token, text) {
      final bytes = parseLxDeclaredSize(text);
      if (bytes != null && bytes > 0) result[token] = bytes;
    });
    return result;
  }

  /// 解析该音质真实直链并探测其文件大小（字节）。解析失败或无法确定时
  /// 返回 null，由弹窗回退到估算值或显示“未知”。
  Future<int?> _probeDownloadSize(QueueItem item, String quality) async {
    try {
      final source = await ref
          .read(playerProvider.notifier)
          .resolveDownloadSourceFor(item, quality, includeLyrics: false)
          .timeout(const Duration(seconds: 20));
      return await _probeDirectSize(source.url, source.headers);
    } catch (_) {
      // 单档位探测失败：保留估算值或显示“未知”，不打断下载弹窗。
    }
    return null;
  }

  Future<void> _linkLyrics(QueueItem item) async {
    final associated = await ref
        .read(playerProvider.notifier)
        .rememberedLyricsAssociation(item.path);
    if (!mounted || ref.read(playerProvider).current?.path != item.path) return;
    final search = item.pluginId == bilibiliProPluginId
        ? ref.read(playerProvider.notifier).bilibiliLyricsOptions(item)
        : null;
    final source = await showXyPlayerBottomSheet<Object>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '关联歌词',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              if (associated != null)
                _AssociatedLyricsCard(
                  association: associated,
                  onCancel: () =>
                      Navigator.pop(context, _LyricsSourceAction.cancel),
                ),
              if (search != null)
                ValueListenableBuilder<List<BilibiliLyricsOption>>(
                  valueListenable: search,
                  builder: (context, options, _) => Column(
                    children: [
                      for (final option in options)
                        ListTile(
                          leading: Icon(option.candidate.translated
                              ? Icons.translate_rounded
                              : Icons.lyrics_outlined),
                          title: Text(option.title),
                          subtitle: Text([
                            option.artist,
                            option.candidate.source,
                            if (option.durationMs > 0)
                              _formatAssociatedLyricsDuration(option.durationMs),
                            if (option.candidate.translated) '带翻译',
                          ].join(' · ')),
                          onTap: () => Navigator.pop(context, option),
                        ),
                      if (!search.finished)
                        const ListTile(
                          leading: SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          title: Text('正在寻找歌词备选…'),
                        ),
                    ],
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.extension_outlined),
                title: const Text('从插件获取'),
                subtitle: const Text('搜索所有已启用插件提供的歌词'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(context, _LyricsSourceAction.plugin),
              ),
              ListTile(
                leading: const Icon(Icons.upload_file_outlined),
                title: const Text('从本地上传'),
                subtitle: const Text('选择 LRC、YRC、QRC 等歌词文件'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(context, _LyricsSourceAction.local),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || source == null) return;
    if (ref.read(playerProvider).current?.path != item.path) {
      XyNotice.show(
        context,
        message: '歌曲已切换，请重新关联歌词',
        type: XyNoticeType.warning,
      );
      return;
    }
    if (source is BilibiliLyricsOption) {
      final candidate = source.candidate;
      await ref.read(playerProvider.notifier).setCurrentLyrics(
        candidate.lyrics,
        association: RememberedLyricsAssociation(
          source: 'plugin',
          pluginName: candidate.source,
          title: source.title,
          artist: source.artist,
          durationMs: source.durationMs,
        ),
      );
      if (mounted) {
        XyNotice.show(
          context,
          message: '已应用 ${candidate.source} 提供的歌词',
          type: XyNoticeType.success,
        );
      }
    } else if (source == _LyricsSourceAction.cancel) {
      await ref.read(playerProvider.notifier).clearCurrentLyricsAssociation();
      if (mounted) {
        XyNotice.show(context, message: '已取消关联歌词', type: XyNoticeType.success);
      }
    } else if (source == _LyricsSourceAction.plugin) {
      await _linkLyricsFromPlugin(item);
    } else {
      await _linkLyricsFromLocal(item);
    }
  }

  Future<void> _linkLyricsFromPlugin(QueueItem item) async {
    final selected = await showXyPlayerBottomSheet<PluginLyricsOption>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => _PluginLyricsSearchSheet(item: item),
    );
    if (!mounted || selected == null) return;
    if (ref.read(playerProvider).current?.path != item.path) {
      XyNotice.show(
        context,
        message: '歌曲已切换，请重新选择歌词',
        type: XyNoticeType.warning,
      );
      return;
    }
    // 在线歌词也要像本地上传歌词一样写入本地 sidecar。
    // 这样下次从本地音乐再次播放时，会自动读取上次关联的歌词，
    // 不需要用户重新搜索并选择插件结果。
    if (playbackSourceTypeFor(item) == PlaybackSourceType.localFile) {
      try {
        await saveSongLyrics(
          path: item.path,
          lyrics: selected.lyrics,
          source: LyricsStorageSource.sidecar,
        );
      } catch (error) {
        if (mounted) {
          XyNotice.show(
            context,
            message: '歌词已应用，但记忆保存失败：${_errorText(error)}',
            type: XyNoticeType.warning,
          );
        }
      }
    }
    await ref
        .read(playerProvider.notifier)
        .setCurrentLyrics(
          selected.lyrics,
          association: RememberedLyricsAssociation(
            source: 'plugin',
            pluginName: selected.pluginName,
            title: selected.songTitle,
            artist: selected.songArtist,
            durationMs: selected.durationMs,
          ),
        );
    if (mounted) {
      XyNotice.show(
        context,
        message: '已应用 ${selected.pluginName} 提供的歌词',
        type: XyNoticeType.success,
      );
    }
  }

  Future<void> _linkLyricsFromLocal(QueueItem item) async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['lrc', 'yrc', 'qrc', 'lys', 'ttml', 'txt'],
      allowMultiple: false,
    );
    final path = picked?.files.single.path;
    if (!mounted || path == null || path.isEmpty) return;
    try {
      final lyrics = await readLyricsFile(path: path);
      if (lyrics.trim().isEmpty) throw Exception('歌词文件内容为空');
      if (playbackSourceTypeFor(item) == PlaybackSourceType.localFile) {
        await saveSongLyrics(
          path: item.path,
          lyrics: lyrics,
          source: LyricsStorageSource.sidecar,
        );
      }
      if (ref.read(playerProvider).current?.path != item.path) {
        throw Exception('歌曲已切换，请重新关联歌词');
      }
      await ref
          .read(playerProvider.notifier)
          .setCurrentLyrics(
            lyrics,
            association: RememberedLyricsAssociation(
              source: 'local',
              title: item.title,
              artist: item.artist,
              durationMs: item.durationMs,
            ),
          );
      if (mounted) {
        XyNotice.show(context, message: '歌词关联成功', type: XyNoticeType.success);
      }
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '关联歌词失败：${_errorText(error)}',
          type: XyNoticeType.error,
        );
      }
    }
  }

  Future<void> _pickSleepTimer() async {
    final option = await showXyPlayerBottomSheet<_SleepTimerOption>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.timer_off_outlined),
                title: const Text('关闭定时'),
                onTap: () => Navigator.pop(context, _SleepTimerOption.off),
              ),
              for (final entry in const [
                (_SleepTimerOption.minutes15, 15),
                (_SleepTimerOption.minutes30, 30),
                (_SleepTimerOption.minutes45, 45),
                (_SleepTimerOption.minutes60, 60),
                (_SleepTimerOption.minutes90, 90),
              ])
                ListTile(
                  leading: const Icon(Icons.timer_outlined),
                  title: Text('${entry.$2} 分钟后停止播放'),
                  onTap: () => Navigator.pop(context, entry.$1),
                ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.tune_rounded),
                title: const Text('自定义'),
                subtitle: const Text('30 秒至 12 小时'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.pop(context, _SleepTimerOption.custom),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || option == null) return;

    Duration? duration;
    if (option == _SleepTimerOption.custom) {
      duration = await showDialog<Duration>(
        context: context,
        useRootNavigator: true,
        builder: (context) => const _CustomSleepTimerDialog(),
      );
      if (!mounted || duration == null) return;
    } else {
      duration = switch (option) {
        _SleepTimerOption.off => null,
        _SleepTimerOption.minutes15 => const Duration(minutes: 15),
        _SleepTimerOption.minutes30 => const Duration(minutes: 30),
        _SleepTimerOption.minutes45 => const Duration(minutes: 45),
        _SleepTimerOption.minutes60 => const Duration(minutes: 60),
        _SleepTimerOption.minutes90 => const Duration(minutes: 90),
        _SleepTimerOption.custom => throw StateError('自定义定时应已单独处理'),
      };
    }
    ref.read(playerProvider.notifier).setSleepTimer(duration);
    XyNotice.show(
      context,
      message: duration == null
          ? '已关闭定时停止'
          : '将在 ${_formatSleepDuration(duration)}后停止播放',
      type: XyNoticeType.success,
    );
  }

  Future<String> _lyricsForDownload(
    ProviderContainer container,
    QueueItem item,
  ) async {
    final raw = item.lyricsRaw?.trim() ?? '';
    if (raw.isNotEmpty && !needsLyricNormalization(raw)) return raw;
    if (raw.isNotEmpty) {
      // 先用 Rust 歌词解析器解码 QRC/KRC 密文、QRC 容器 XML 与非标准词级
      // 时间轴，再把展示行写成标准增强 LRC（`[行]<词起>词…<词束>`），
      // 保证第三方播放器也能显示逐字。
      final decoded = await convertLyricsToEnhancedLrc(raw);
      if (decoded.isNotEmpty) return decoded;
      if (!isUnreadableLyrics(raw)) return raw;
    }
    // 歌词为空（列表/批量下载场景 lyricsRaw 常为空，且 QQ/wy 等插件的
    // getMediaSource 不带歌词）或密文不可解码时走统一获取入口：
    // 本插件 getLyrics → 跨插件兜底（同名词取词），再规范化落盘。
    try {
      final plugins = await container.read(enabledMusicPluginsProvider.future);
      return await fetchLyricsForDownload(
        runtime: container.read(pluginRuntimeProvider),
        plugins: plugins,
        pluginId: item.pluginId?.trim(),
        pluginData: item.pluginData,
        title: item.title,
        artist: item.artist,
      );
    } catch (_) {
      // 歌词属于下载附加项，获取失败不应影响音频下载。
      return isUnreadableLyrics(raw) ? '' : raw;
    }
  }

  Future<void> _downloadCurrent(QueueItem item) async {
    if (playbackSourceTypeFor(item) == PlaybackSourceType.localFile) {
      XyNotice.show(context, message: '当前歌曲已经是本地文件');
      return;
    }
    // 整个下载流程都可能抛出异常（设置写入、地址解析、文件下载等），
    // 必须整体兜底，否则用户点击下载后没有任何反馈。
    try {
      await _downloadCurrentInner(item);
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '下载失败：${_errorText(error)}',
          type: XyNoticeType.error,
        );
      }
    }
  }

  Future<void> _downloadCurrentInner(QueueItem item) async {
    // 单曲下载耗时可达数分钟，用户中途退出播放页后 widget 已销毁，此时再
    // 调 `ref.read` 会抛 Bad state: Cannot use 'ref' after the widget was
    // disposed!，导致已下载的歌曲被记为失败。这里先抓住 ProviderContainer，
    // 后续异步链路一律通过 container 读写 provider。
    final container = ProviderScope.containerOf(context, listen: false);
    // 同一首歌已有下载中的任务时直接拦截，避免重复下载与重复记录。
    final historyNotifier = container.read(downloadHistoryProvider.notifier);
    if (historyNotifier.hasActiveDownload(item.path)) {
      XyNotice.show(context, message: '《${item.title}》正在下载中，可在“下载管理”查看进度');
      return;
    }
    final settings = container.read(settingsProvider).valueOrNull;
    final initialDirectory = await resolveMusicDownloadDirectory(settings);
    if (!mounted) return;
    // 先检查是否已下载过；已下载时由用户确认是否重新下载。
    final existing = await _existingDownloadFor(item);
    if (!mounted) return;
    final reDownloading = existing != null;
    if (existing != null) {
      final reDownload = await showDialog<bool>(
        context: context,
        useRootNavigator: true,
        builder: (context) => AlertDialog(
          title: const Text('歌曲已下载过'),
          content: Text(
            '《${existing.title}》已下载过'
            '${existing.quality == null || existing.quality!.isEmpty ? '' : '（${_qualityLabel(existing.quality!)}）'}，'
            '是否重新下载？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('重新下载'),
            ),
          ],
        ),
      );
      if (!mounted || reDownload != true) return;
    }
    final playback = container.read(playerProvider);
    final isBilibili = _isBilibiliQueueItem(item);
    final initialQuality = isBilibili
        ? bilibiliOriginalAudioQuality
        : settings?.downloadQuality ?? playback.currentQuality;
    final shouldAsk = settings?.askDownloadDetails ?? true;
    _DownloadOptions? options;
    if (shouldAsk) {
      // 秒开：先用插件快照声明的音质填充下拉框，完整音质列表与各档文件
      // 大小都在弹窗内异步补齐，避免点击下载后长时间无响应。
      options = await showDialog<_DownloadOptions>(
        context: context,
        useRootNavigator: true,
        builder: (context) => _DownloadOptionsDialog(
          initialDirectory: initialDirectory,
          initialQuality: initialQuality,
          qualities: _declaredQualityOptions(item, playback.currentQuality),
          initialWriteMetadata: settings?.downloadWriteMetadata ?? true,
          discoverQualities: isBilibili
              ? null
              : () => _discoverQualityOptions(item, preferred: playback.currentQuality),
          estimateSize: (quality) => _estimateDownloadSize(item, quality),
          probeSize: (quality) => _probeDownloadSize(item, quality),
          declaredSizes: _declaredQualitySizeMap(item),
        ),
      );
    } else {
      options = _DownloadOptions(
        directory: initialDirectory,
        quality: initialQuality,
        writeMetadata: settings?.downloadWriteMetadata ?? true,
      );
    }
    if (!mounted || options == null) return;
    if (container.read(playerProvider).current?.path != item.path) {
      XyNotice.show(
        context,
        message: '歌曲已切换，请重新选择下载',
        type: XyNoticeType.warning,
      );
      return;
    }
    final quality = options.quality;
    final directory = options.directory.trim();
    final settingsNotifier = container.read(settingsProvider.notifier);
    await settingsNotifier.setDownloadPath(directory);
    if (!isBilibili) await settingsNotifier.setDownloadQuality(quality);
    await settingsNotifier.setDownloadWriteMetadata(options.writeMetadata);
    if (options.dontAskAgain) {
      await settingsNotifier.setAskDownloadDetails(false);
    }
    if (!mounted) return;
    // SAF 目录授权校验：重装应用或恢复备份后持久化授权会丢失，直接写入
    // 会被系统以 MANAGE_DOCUMENTS 权限拒绝；失效时引导重新选择目录。
    final downloadDirectory = await ensureSafDirectoryAccess(
      context,
      ref,
      directory,
    );
    if (!mounted) return;
    if (downloadDirectory == null) {
      XyNotice.show(
        context,
        message: '已取消下载：下载目录未授权',
        type: XyNoticeType.warning,
      );
      return;
    }
    final usesSafDirectory = AndroidStorage.isTreeUri(downloadDirectory);
    XyNotice.show(
      context,
      message: '下载已开始 ${item.title}',
      type: XyNoticeType.success,
    );
    // 下载历史记录：进度、实际音质、失败原因均可在“下载管理”页回溯。
    final historyId = historyNotifier.begin(
      title: item.title,
      artist: item.artist,
      album: item.album,
      quality: quality,
      durationMs: item.durationMs,
      sourcePath: item.path,
      pluginId: item.pluginId,
      pluginData: item.pluginData,
      coverUrl: item.coverUrl,
    );
    try {
      final workDirectory = usesSafDirectory
          ? await resolveDownloadStagingDirectory()
          : downloadDirectory;
      await Directory(workDirectory).create(recursive: true);
      final source = await container
          .read(playerProvider.notifier)
          .resolveCurrentDownloadSource(quality)
          // 插件解析可能因网络卡死永久挂起，超时后转成可提示的错误。
          .timeout(const Duration(seconds: 60));
      if (container.read(playerProvider).current?.path != item.path) {
        throw Exception('歌曲已切换，请重新选择下载');
      }
      // 文件名按设置页命名模板渲染（默认「歌手 - 标题」，与旧行为一致）。
      final settings = container.read(settingsProvider).valueOrNull;
      final filenameBase = renderDownloadFilename(
        settings?.downloadFilenameTemplate ?? kDefaultDownloadFilenameTemplate,
        title: item.title,
        artist: item.artist,
        album: item.album,
        quality: quality,
        platform: item.pluginId ?? '',
        pluginData: item.pluginData,
      );
      final destination = await resolveDownloadFullPath(
        directory: workDirectory,
        title: filenameBase,
        artist: '',
        album: '',
        url: source.url,
        quality: quality,
        keepSourceFilename: false,
        fileNameStyle: 'artist-title',
        // 用户已确认重新下载时直接覆盖旧文件，避免生成 "(1)" 副本。
        overwriteExisting: reDownloading,
      );
      final savedPath = await trackDownloadProgress(
        sink: historyProgressSink(historyNotifier, historyId),
        url: source.url,
        headers: source.headers,
        destPath: destination,
        download: () => downloadOnlineSong(
          url: source.url,
          destPath: destination,
          ekey: source.ekey,
          headersJson: jsonEncode(source.headers),
        ),
      );
      // 校验真实音质：magic bytes 检测实际格式，纠正扩展名并记录降级。
      final verified = await verifyDownloadedAudioQuality(
        savedPath: savedPath,
        selectedQuality: quality,
        durationSec: (item.durationMs / 1000).round(),
        songTitle: item.title,
      );
      // 正在播放的歌通常已加载歌词；lyricsRaw 为空（如刚启动就下载）
      // 时用音源解析带回的歌词兜底。
      var lyrics = await _lyricsForDownload(container, item);
      if (lyrics.isEmpty && source.lyrics.trim().isNotEmpty) {
        lyrics = await normalizeLyricsForDownload(source.lyrics);
      }
      final coverUrl = item.coverUrl?.trim() ?? '';
      // 「下载歌词」管 .lrc 旁车文件，「写入元数据」把歌词写进音频标签；
      // 只开后者时也需要带上歌词文本，否则下载出来的文件没有内嵌歌词。
      final wantLyricsFile = settings?.downloadLyrics ?? true;
      await finalizeDownloadExtras(
        requestJson: jsonEncode({
          if (wantLyricsFile && lyrics.isNotEmpty) 'lyricsText': lyrics,
          if (wantLyricsFile && lyrics.isNotEmpty)
            'lyricsPath': p.setExtension(verified.path, '.lrc'),
          if (coverUrl.startsWith('http://') || coverUrl.startsWith('https://'))
            'coverUrl': coverUrl,
          'embedCover': options.writeMetadata,
          if (options.writeMetadata)
            'metadata': {
              'filePath': verified.path,
              'title': item.title,
              'artist': item.artist,
              'album': item.album,
              if (lyrics.isNotEmpty) 'lyrics': lyrics,
            },
        }),
      );
      var finalPath = verified.path;
      if (usesSafDirectory) {
        finalPath = await AndroidStorage.copyFileToDirectory(
          directoryUri: downloadDirectory,
          sourcePath: verified.path,
          fileName: p.basename(verified.path),
          mimeType: 'audio/*',
        );
        final lrcPath = p.setExtension(verified.path, '.lrc');
        if (await File(lrcPath).exists()) {
          await AndroidStorage.copyFileToDirectory(
            directoryUri: downloadDirectory,
            sourcePath: lrcPath,
            fileName: p.basename(lrcPath),
            mimeType: 'text/plain',
          );
        }
        try {
          await File(verified.path).delete();
          if (await File(lrcPath).exists()) await File(lrcPath).delete();
        } catch (_) {}
      }
      await rememberDownloadedSongSnapshot(
        DownloadedSongSnapshot(
          path: finalPath,
          title: item.title,
          artist: item.artist,
          album: item.album,
          durationMs: item.durationMs,
          downloadedAt: DateTime.now().millisecondsSinceEpoch,
          sourcePath: item.path,
          quality: verified.quality,
          coverUrl: item.coverUrl,
          lyricsRaw: lyrics.isEmpty ? null : lyrics,
        ),
      );
      historyNotifier.complete(
        historyId,
        savedPath: finalPath,
        actualQuality: verified.quality,
      );
      if (mounted) {
        XyNotice.show(
          context,
          message: verified.warning ?? '下载完成：${p.basename(verified.path)}',
          type: verified.warning == null
              ? XyNoticeType.success
              : XyNoticeType.warning,
          duration: verified.warning == null
              ? const Duration(milliseconds: 2600)
              : const Duration(milliseconds: 5000),
        );
      }
    } catch (error) {
      if (error is DownloadPausedSignal) {
        // 用户在下载管理中暂停/删除了任务：状态已标记，不提示失败。
        if (mounted) {
          XyNotice.show(context, message: '已暂停：${item.title}');
        }
      } else {
        historyNotifier.fail(historyId, _errorText(error));
        if (mounted) {
          XyNotice.show(
            context,
            message: '下载失败：${_errorText(error)}',
            type: XyNoticeType.error,
          );
        }
      }
    }
  }

  Future<DownloadedSongSnapshot?> _existingDownloadFor(QueueItem item) async {
    final snapshots = await loadDownloadedSongSnapshots();
    final title = item.title.trim().toLowerCase();
    final artist = item.artist.trim().toLowerCase();
    snapshots.sort((a, b) => b.downloadedAt.compareTo(a.downloadedAt));
    for (final snapshot in snapshots) {
      final sourceMatches = snapshot.sourcePath?.trim().isNotEmpty == true
          ? snapshot.sourcePath == item.path
          : snapshot.title.trim().toLowerCase() == title &&
                snapshot.artist.trim().toLowerCase() == artist;
      if (!sourceMatches) continue;
      final path = snapshot.path.trim();
      if (path.toLowerCase().startsWith('content://') ||
          await File(path).exists()) {
        return snapshot;
      }
    }
    return null;
  }

  String _errorText(Object error) =>
      error.toString().replaceFirst('Exception: ', '').trim();

  /// 竖屏沉浸式播放栏可见时重置 5 秒隐藏倒计时（封面页 ↔ 歌词页
  /// 翻页时调用）：封面页与歌词页共用同一弹出播放栏，翻页不打断
  /// 播放栏显示（旧版翻页会收起播放栏，切到歌词页后播放栏消失，
  /// 需要再点一次才能唤出）。
  void _keepPortraitImmersiveBar() {
    if (!_portraitControlsVisible) return;
    _immersiveBarTimer?.cancel();
    _immersiveBarTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _portraitControlsVisible) {
        setState(() => _portraitControlsVisible = false);
      }
    });
  }

  /// 布局完成后测量沉浸式播放栏的自然高度（播放栏常驻布局、仅视觉
  /// 隐藏，因此隐藏状态下也可测量）。高度变化时 setState 生效，
  /// 供播放栏弹出时内容区收缩让位（恢复沉浸式开启前的排版）。
  void _measureImmersiveBars() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final portrait = _barHeightOf(_portraitImmersiveBarKey);
      final landscape = _barHeightOf(_landscapeImmersiveBarKey);
      if (portrait == null && landscape == null) return;
      if (portrait == _portraitImmersiveBarHeight &&
          landscape == _landscapeImmersiveBarHeight) {
        return;
      }
      setState(() {
        if (portrait != null) _portraitImmersiveBarHeight = portrait;
        if (landscape != null) _landscapeImmersiveBarHeight = landscape;
      });
    });
  }

  double? _barHeightOf(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize && box.size.height > 0) {
      return box.size.height;
    }
    return null;
  }

  void _showDetailPage(bool showLyrics) {
    if (_showLyrics != showLyrics) {
      // 竖屏沉浸式翻页时保持弹出播放栏显示，仅重置 5 秒隐藏倒计时。
      _keepPortraitImmersiveBar();
      setState(() => _showLyrics = showLyrics);
    }
    final page = showLyrics ? 1 : 0;
    if (_detailPageController.hasClients) {
      _detailPageController.animateToPage(
        page,
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _detailPageController.hasClients) {
          _detailPageController.jumpToPage(page);
        }
      });
    }
  }

  void _checkLyricsOnEntry(QueueItem? current) {
    if (current == null || current.path.trim().isEmpty) return;
    final path = current.path;
    final notifier = ref.read(playerProvider.notifier);
    if (_lyricsCheckSongPath != path) {
      _lyricsCheckSongPath = path;
      unawaited(notifier.ensureCurrentLyricsChecked());
    }
    if (current.lyricsAttempted &&
        current.lyricsRaw?.trim().isNotEmpty != true &&
        !_noLyricsNoticeShownPaths.contains(path) &&
        _noLyricsNoticePath != path) {
      _noLyricsNoticePath = path;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final latest = ref.read(playerProvider).current;
        if (latest?.path != path ||
            latest?.lyricsRaw?.trim().isNotEmpty == true ||
            latest?.lyricsAttempted != true) {
          return;
        }
        _noLyricsNoticeShownPaths.add(path);
        XyNotice.show(
          context,
          message: '未检测到歌词，可在歌词页关联歌词',
          type: XyNoticeType.success,
          compact: true,
          blur: true,
        );
      });
    }
  }

  /// 封面覆盖表变更（关联/编辑封面）后重建播放页，让封面立即生效。
  void _onOnlineCoverChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    _inlineVideoControlsTimer?.cancel();
    _inlineVideoSession.detach();
    onlineCoverRevision.removeListener(_onOnlineCoverChanged);
    // 视频控制器由会话对象持有，退出详情页只销毁页面 UI，不暂停或释放视频。
    // 这样从详情页返回后，视频仍可继续播放；重新进入详情页时会重新绑定。
    // 横屏锁定跟随详情页生命周期，离开页面即解除；同时恢复系统状态栏
    // （展开落定后才会进入 immersiveSticky 常驻沉浸）。
    _resetVideoOrientation();
    WidgetsBinding.instance.removeObserver(this);
    _playerRouteAnimation?.removeStatusListener(_onPlayerRouteStatus);
    if (_statusBarHidden) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge).then((_) {
          SystemChrome.setSystemUIOverlayStyle(
            const SystemUiOverlayStyle(statusBarColor: Colors.transparent),
          );
        }),
      );
      // 恢复状态栏显示（与沉浸时隐藏成对）。
      unawaited(
        _systemUiChannel.invokeMethod<bool>('setStatusBarHidden', {
          'hidden': false,
        }),
      );
    }
    VideoPlaybackSession.revision.removeListener(_syncVideoSession);
    _playingSubscription?.close();
    _playingSubscription = null;
    _keepScreenOnSubscription?.close();
    _keepScreenOnSubscription = null;
    // 离开播放页：进度采样回落到粗档（进度条/歌词已无人观看）。
    PlayerUiActivity.release();
    if (_screenAwake) {
      unawaited(_setScreenAwake(false));
    }
    _unbindVideoController(_videoController);
    _detailPageController.dispose();
    _immersiveBarTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 播放进度每 40–80ms 更新一次；这里只监听歌曲对象，避免进度变化导致
    // 全屏背景、封面和模糊层一起高频重建。
    final current = ref.watch(playerProvider.select((state) => state.current));
    final video = ref.watch(bilibiliInlineVideoProvider);
    final inlineVideo = current != null && video.path == current.path;
    // 播放页封面样式：经典方形 / 圆形旋转 / 沉浸式 / 黑胶唱片（外观设置）。
    final coverStyle =
        ref.watch(
          settingsProvider.select((s) => s.valueOrNull?.playerCoverStyle),
        ) ??
        PlayerCoverStyle.classic;
    _loadLyricsOffsetFor(current);
    // 作者头像预取在 provider 层随播放切换自动执行（无需播放页挂载）；
    // 这里监听结果并做最后一环预解码，信息面板首帧即真实头像。
    ref.listen(currentArtistAvatarsProvider, (prev, next) {
      if (next.path.isEmpty || next.avatars.isEmpty) return;
      if (prev != null &&
          prev.path == next.path &&
          mapEquals(prev.avatars, next.avatars)) {
        return;
      }
      unawaited(_precacheAvatars(next));
    });
    // 换歌时检测 MV 可用性（同步前缀先重置旧结果，按钮判定见
    // _mvButtonVisible），检测完成后再通过 setState 刷新按钮显隐。
    unawaited(_refreshMvAvailability(current));
    if (_videoSongPath != null &&
        _videoSongPath != current?.path &&
        !_videoClosing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_videoClosing) unawaited(_closeBilibiliVideo());
      });
    }
    final notifier = ref.read(playerProvider.notifier);
    _checkLyricsOnEntry(current);
    final scheme = Theme.of(context).colorScheme;

    // MV/视频播放时全屏覆盖（参考 MusicFree 短视频横竖屏效果）：整屏纯黑
    // 背景，视频画面居中，播放/进度/横竖屏切换/关闭等控制层全部内置于
    // 视频视图，不再复用详情页头部与底部控制卡。
    final videoActive =
        _videoSongPath != null && _videoSongPath == current?.path;
    if (videoActive) {
      // 顶部标题栏副标题：歌手 · 画质（QQ 音乐 MV 播放页排版）。
      final videoSubtitle = [
        if (current?.artist.isNotEmpty == true) current!.artist,
        _displayVideoQuality,
      ].join(' · ');
      // MV 独占解码器：本页全屏黑底 + 一路视频，背景动态壁纸既不可见，
      // 又会与 MV 争抢硬件解码器、参与纹理合成（MV 默认 2160P），表现就是
      // MV 画面闪烁掉帧。用让位作用域把视频壁纸整体挂起并释放，退出 MV
      // 回到详情页时自动恢复，两者彻底隔开、不再同窗口并存。
      return XyVideoWallpaperSuspendScope(
        child: Scaffold(
          backgroundColor: Colors.black,
          body: _BilibiliVideoView(
            controller: _videoController,
            loading: _videoLoading,
            error: _videoError,
            showBilibiliLogin: current?.pluginId == bilibiliProPluginId,
            landscape: _videoLandscape,
            onToggleOrientation: () => unawaited(_toggleVideoOrientation()),
            onClose: () => unawaited(_closeBilibiliVideo()),
            title: current?.title ?? '',
            subtitle: videoSubtitle,
            onPickSpeed: () => unawaited(_pickVideoSpeed()),
            onPickQuality: () => unawaited(_pickVideoQuality()),
            onToggleMute: () => unawaited(_toggleVideoMute()),
            onDownload: () => unawaited(_downloadCurrentVideo()),
            onReload: () => unawaited(_reloadVideoPlayback()),
            onSelectQuality: (quality) {
              if (_videoLoading) return;
              unawaited(_switchVideoQuality(quality));
            },
            qualityChoices: _videoAvailableQualities.isNotEmpty
                ? _videoAvailableQualities
                : const ['1080P', '720P', '480P'],
            currentQuality: _videoQuality,
          ),
        ),
      );
    }

    final viewport = MediaQuery.sizeOf(context);
    final isLandscape = viewport.width > viewport.height;

    final detailHeader = Padding(
      // 竖屏沉浸态下系统状态栏隐藏，SafeArea 顶部内边距为 0，顶栏会贴着
      // 屏幕上缘；额外增加 16px 下移留白（状态栏呼出时 SafeArea 会叠加，
      // 视觉上仍协调）。横屏空间紧张，维持原样。
      padding: EdgeInsets.fromLTRB(4, isLandscape ? 0 : 16, 4, 0),
      child: Row(
        children: [
          _collapsePlayerButton(),
          // 竖屏封面页顶栏不显示歌名/歌手（标题由底部控制卡承载）；
          // 歌词页与横屏（控制卡无标题区）仍保留顶栏标题。
          Expanded(
            child: (isLandscape || _showLyrics)
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        current?.title ?? '正在播放',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if ((current?.artist ?? '').isNotEmpty)
                        Text(
                          current!.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: .58),
                            fontSize: 11,
                          ),
                        ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
          // 收藏按钮仅保留：竖屏底部控制卡内 + 横屏封面右上角（见
          // _BigCover landscape 分支），顶部栏不再放收藏入口。
          // 封面样式切换已移入“更多”菜单；关联歌词由歌词页自带入口提供。
          IconButton(
            tooltip: '更多',
            icon: const Icon(Icons.more_horiz_rounded, color: Colors.white),
            onPressed: current == null ? null : () => _showMoreMenu(current),
          ),
        ],
      ),
    );

    // 竖屏沉浸式歌词：开启后封面页/歌词页铺满内容区，播放栏隐藏、
    // 单击原播放栏位置弹出（上浮动画），5 秒无操作自动隐藏。
    final portraitImmersive =
        ref.watch(
          settingsProvider.select(
            (s) => s.valueOrNull?.portraitImmersiveLyrics,
          ),
        ) ??
        false;
    // 沉浸模式下迷你歌词行数：播放栏隐藏时展示四行（当前 + 后续歌词，
    // 翻译单独占行），播放栏弹出（上浮动画）时自然收为两行，自动隐藏
    // 后恢复四行。展示区预留行数恒为 4，避免封面随行数抖动。
    final immersiveMiniLyrics = portraitImmersive && current != null;
    final miniLyricRows = immersiveMiniLyrics && !_portraitControlsVisible
        ? 4
        : 2;
    final miniLyricReserveRows = immersiveMiniLyrics ? 4 : 2;

    // 封面页下滑收起不再挂 GestureDetector：收起与横划翻页统一由外层
    // Listener 的裸指针仲裁（见 _updateDetailSwipe 的 _DetailGestureMode）。
    // 此前的 GestureDetector(onVerticalDrag) 在竞技场里没有水平识别器
    // 竞争，横划切歌词时手指带纵向漂移就会获胜而误建预览层，吞掉整屏
    // 手势（右划切歌词失效）。

    final detailPager = LayoutBuilder(
      builder: (context, constraints) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: current == null ? null : _startDetailSwipe,
        onPointerMove: current == null ? null : _updateDetailSwipe,
        onPointerUp: current == null
            ? null
            : (event) => _finishDetailSwipe(event, constraints.maxWidth),
        onPointerCancel: current == null
            ? null
            : (event) => _finishDetailSwipe(event, constraints.maxWidth),
        // 封面 ↔ 歌词分页：固定走原生水平滑动，不跟随全局「页面切换动画」。
        //
        // 淡化模式下每页要套 Opacity + 抵消分页位移的 Transform：整页因此
        // 变成离屏合成层，正文（歌词/制作信息）在过渡期间是半透明叠加在
        // 背景渐变上的，观感就是「整块内容发虚」；过渡收尾还有一帧整页
        // 空白的图层重建（录屏逐帧可复现：文字层边缘能量掉到 1）。而这两
        // 页本就是同一首歌的两种形态，参考实现（原生 PageView）一直是横滑，
        // 滑动期间文本由滚动层平移完成、不重采样，全程清晰。
        child: XyPageView(
          controller: _detailPageController,
          transitionMode: PageTransitionMode.slide,
          physics: const NeverScrollableScrollPhysics(),
          // 提前构建相邻页（与参考实现一致）：否则歌词页整棵子树要在
          // 翻页动画第一帧才开始 build/layout/首次栅格化，和过渡层
          // 的合成叠在同一帧，表现为切页瞬间内容发虚一跳。
          allowImplicitScrolling: true,
          onPageChanged: (page) {
            final showLyrics = page == 1;
            if (_showLyrics != showLyrics) {
              // 竖屏沉浸式翻页时保持弹出播放栏显示，仅重置 5 秒隐藏
              // 倒计时：封面页与歌词页共用同一播放栏，翻页不应收起。
              _keepPortraitImmersiveBar();
              setState(() => _showLyrics = showLyrics);
            }
          },
          children: [
            if (coverStyle == PlayerCoverStyle.immersive)
              // 不按曲目换 key：否则整个封面子树重建，CoverImage 内部
              // 的「上一帧垫底 + 交叉淡入」失效，切歌会先闪占位图。
              _ImmersiveCoverPage(
                item: current,
                offsetTenths: _lyricsOffsetTenths,
                // 竖屏时封面本体由外层 Stack 的 _ImmersiveTopCover 绘制
                //（铺到屏幕顶端），这里恒为透明手势占位。此前 paintCover
                // 随 coverHidden 翻转：真实详情页把封面在内容区又画一遍，
                // 与顶部封面错位叠放——顶部出现两份错位裁切（重复裁切），
                // 且与 _ImmersiveTopCover 重复挂同一 coverAnchorKey。
                miniLyricRows: miniLyricRows,
                miniLyricReserveRows: miniLyricReserveRows,
                // 歌词页在前时封面（含迷你歌词）不可见：停迷你歌词逐字
                // Ticker，回封面页时由 _TimedLyricText.didUpdateWidget 恢复。
                miniLyricsActive: !_showLyrics,
                onTap: current == null ? null : _toggleLyrics,
                onLongPress: current == null
                    ? null
                    : () => unawaited(_showMoreMenu(current)),
              )
            else
              _BigCover(
                item: current,
                offsetTenths: _lyricsOffsetTenths,
                style: coverStyle,
                coverHidden: widget.coverHidden,
                coverAnchorKey: widget.coverAnchorKey,
                miniLyricRows: miniLyricRows,
                miniLyricReserveRows: miniLyricReserveRows,
                // 歌词页在前时封面（含迷你歌词）不可见：停迷你歌词逐字
                // Ticker，回封面页时由 _TimedLyricText.didUpdateWidget 恢复。
                miniLyricsActive: !_showLyrics,
                onTap: current == null ? null : _toggleLyrics,
                // 长按封面直接弹出“更多”菜单，与右上角更多按钮一致。
                onLongPress: current == null
                    ? null
                    : () => unawaited(_showMoreMenu(current)),
              ),
            if (current == null)
              const Center(
                child: Text('暂无歌词', style: TextStyle(color: Colors.white54)),
              )
            else
              // RepaintBoundary 隔离歌词页：换行重建、逐字动画与渐隐
              // ShaderMask 只重绘本层，不波及封面页/背景层。渐变绘制
              // 基于自身布局矩形，不跨边界，视觉不受影响。
              RepaintBoundary(
                child: _LyricsView(
                  key: ValueKey('lyrics:${current.path}'),
                  item: current,
                  offsetTenths: _lyricsOffsetTenths,
                  // 封面页在前时歌词页不可见：停活动行逐字 Ticker。
                  showLyrics: _showLyrics,
                  immersive:
                      ref
                          .read(settingsProvider)
                          .valueOrNull
                          ?.portraitImmersiveLyrics ??
                      false,
                  onLinkLyrics: () => unawaited(_linkLyrics(current)),
                ),
              ),
          ],
        ),
      ),
    );

    Widget buildShortcuts({required bool showMetadata}) {
      if (current == null) return const SizedBox.shrink();
      return _TitleRow(
        current: current,
        showMetadata: showMetadata,
        inlineVideo: inlineVideo,
        onDownload: current == null
            ? null
            : () => unawaited(_downloadCurrent(current)),
        onLyricsOffset: current == null
            ? null
            : () => unawaited(_showLyricsOffsetSheet(current)),
        onLinkLyrics: current == null
            ? null
            : () => unawaited(_linkLyrics(current)),
        onDesktopLyrics: () => unawaited(_toggleDesktopLyrics()),
        onQuality: () => unawaited(_pickPlaybackQuality()),
        onComments: current != null && _isBilibiliQueueItem(current)
            ? () => _showComments(current)
            : null,
        onLyricSettings: _showLyricSettings,
        onPlayMv: current == null || !_mvButtonVisible(current)
            ? null
            : () => unawaited(_toggleMvOrVideo(current)),
      );
    }

    Widget buildControlCard({Widget? header, bool compact = false}) =>
        _GlassControlCard(
          notifier: notifier,
          current: current,
          header: header,
          compact: compact,
        );

    final detailControls = Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      child: buildControlCard(
        header: buildShortcuts(showMetadata: !_showLyrics && !inlineVideo),
      ),
    );
    final detailContent = detailPager;

    // 横屏沉浸式歌词：开启后右半屏只显示歌词，点按弹出播放栏。
    final landscapeImmersive =
        ref.watch(
          settingsProvider.select(
            (s) => s.valueOrNull?.landscapeImmersiveLyrics,
          ),
        ) ??
        false;

    final landscapeImmersiveCover =
        isLandscape && coverStyle == PlayerCoverStyle.immersive;

    // 竖屏沉浸式：封面页与歌词页统一铺满内容区（封面 + 迷你歌词 /
    // 纯歌词），播放栏隐藏，单击原播放栏位置弹出，5 秒无操作自动
    // 隐藏（与横屏逻辑一致）。portraitImmersive 已在 detailPager
    // 构建前求出（迷你歌词行数需要）。

    Widget landscapeShortcuts() => LayoutBuilder(
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        child: SizedBox(
          width: math.max(260.0, constraints.maxWidth),
          child: buildShortcuts(showMetadata: false),
        ),
      ),
    );

    Widget buildLandscapeAudioControls({Widget? header}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: buildControlCard(header: header, compact: true),
    );

    Widget buildLandscapeLeftPane() {
      if (landscapeImmersiveCover && current != null) {
        // 封面在背景层铺满屏高，这里只保留长按入口。
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: () => unawaited(_showMoreMenu(current)),
          child: const SizedBox.expand(),
        );
      }
      return Column(
        children: [
          Expanded(
            child: _BigCover(
              item: current,
              offsetTenths: _lyricsOffsetTenths,
              style: coverStyle,
              landscape: true,
              coverHidden: widget.coverHidden,
              coverAnchorKey: widget.coverAnchorKey,
              onLongPress: current == null
                  ? null
                  : () => unawaited(_showMoreMenu(current)),
            ),
          ),
          if (!landscapeImmersive && !landscapeImmersiveCover)
            buildLandscapeAudioControls(),
        ],
      );
    }

    Widget buildLandscapeLyrics() {
      if (current == null) {
        return const Center(
          child: Text('暂无歌词', style: TextStyle(color: Colors.white54)),
        );
      }
      // RepaintBoundary 隔离横屏歌词区（同竖屏策略）：换行重建与逐字
      // 动画只重绘本层，不波及封面/控制栏。ShaderMask 渐变基于自身
      // 布局矩形，不跨边界，视觉不受影响。
      return RepaintBoundary(
        child: _LyricsView(
          key: ValueKey('lyrics:${current.path}'),
          item: current,
          offsetTenths: _lyricsOffsetTenths,
          immersive: landscapeImmersive,
          onLinkLyrics: () => unawaited(_linkLyrics(current)),
        ),
      );
    }

    // 普通横屏只把快捷操作留在歌词下方；沉浸式保留点按唤出的播放栏。
    Widget buildLandscapeRightPane() {
      final lyrics = buildLandscapeLyrics();
      if (landscapeImmersiveCover) {
        return Column(
          children: [
            Expanded(child: lyrics),
            buildLandscapeAudioControls(),
          ],
        );
      }
      if (!landscapeImmersive) {
        return Column(
          children: [
            Expanded(child: lyrics),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: landscapeShortcuts(),
            ),
          ],
        );
      }
      // 布局后测量播放栏自然高度（隐藏状态也可测：常驻布局仅视觉隐藏）。
      _measureImmersiveBars();
      // 显示控制栏：设 visible=true + 启动/重启 5 秒隐藏定时器。
      void showBar() {
        _immersiveBarTimer?.cancel();
        setState(() => _landscapeControlsVisible = true);
        _immersiveBarTimer = Timer(const Duration(seconds: 5), () {
          if (mounted) setState(() => _landscapeControlsVisible = false);
        });
      }

      // 隐藏控制栏：取消定时器 + 设 visible=false。
      void hideBar() {
        _immersiveBarTimer?.cancel();
        _immersiveBarTimer = null;
        if (mounted) setState(() => _landscapeControlsVisible = false);
      }

      // 重置倒计时（控制栏内任何交互都触发）。
      void keepBar() {
        if (!_landscapeControlsVisible) return;
        _immersiveBarTimer?.cancel();
        _immersiveBarTimer = Timer(const Duration(seconds: 5), () {
          if (mounted && _landscapeControlsVisible) {
            setState(() => _landscapeControlsVisible = false);
          }
        });
      }

      final barVisible = _landscapeControlsVisible;
      // 播放栏弹出时歌词底部收缩让位（与上浮动画同步），恢复沉浸式
      // 开启前的排版：歌词不再叠在播放栏底下；隐藏时歌词铺满全屏。
      final barHeight = _landscapeImmersiveBarHeight;
      return Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // 播放栏可见时，点歌词空白处立即收起。
              onTap: barVisible ? hideBar : null,
              child: AnimatedPadding(
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                padding: EdgeInsets.only(bottom: barVisible ? barHeight : 0),
                child: lyrics,
              ),
            ),
          ),
          if (!barVisible)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 72,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: showBar,
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              key: _landscapeImmersiveBarKey,
              ignoring: !barVisible,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                opacity: barVisible ? 1 : 0,
                // 上浮动画：弹出时整栏自底部上浮滑入并淡入，
                // 隐藏时下滑沉出内容区并淡出。
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  offset: barVisible ? Offset.zero : const Offset(0, 1),
                  // Listener 监听控制栏内任意 PointerDown，重置 5 秒倒计时，
                  // 避免用户正在操作时栏突然消失。
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (_) => keepBar(),
                    // 沉浸式歌词的弹出播放栏不带背景，直接浮在歌词上。
                    child: buildLandscapeAudioControls(header: landscapeShortcuts()),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    // 竖屏沉浸式内容（封面页与歌词页通用）：内容铺满整个区域
    //（封面 + 迷你歌词 / 纯歌词），播放栏隐藏，单击原播放栏位置
    // 弹出（上浮动画），弹出期间左右翻页（封面页 ↔ 歌词页）播放栏
    // 保持显示，5 秒无操作自动隐藏（与横屏逻辑一致）。
    Widget buildPortraitImmersiveContent() {
      // 布局后测量播放栏自然高度（隐藏状态也可测：常驻布局仅视觉隐藏）。
      _measureImmersiveBars();
      // 显示控制栏：设 visible=true + 启动/重启 5 秒隐藏定时器。
      void showBar() {
        _immersiveBarTimer?.cancel();
        setState(() => _portraitControlsVisible = true);
        _immersiveBarTimer = Timer(const Duration(seconds: 5), () {
          if (mounted) setState(() => _portraitControlsVisible = false);
        });
      }

      final barVisible = _portraitControlsVisible;
      // 播放栏弹出时内容区底部收缩让位（与上浮动画同步），恢复沉浸式
      // 开启前的排版：播放栏位置的歌词隐藏，不再叠在栏底下；隐藏时
      // 歌词翻页区铺满整个内容区（含原播放栏区域）。
      final barHeight = _portraitImmersiveBarHeight;
      return Stack(
        fit: StackFit.expand,
        children: [
          AnimatedPadding(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.only(bottom: barVisible ? barHeight : 0),
            child: detailContent,
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Stack(
              key: _portraitImmersiveBarKey,
              children: [
                // 播放栏隐藏时仍保留布局尺寸，确保与原位置完全
                // 一致；不可见且不响应点击。上浮动画：弹出时整栏
                // 自底部上浮滑入并淡入，隐藏时下滑沉出内容区并淡出。
                IgnorePointer(
                  ignoring: !barVisible,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    opacity: barVisible ? 1 : 0,
                    child: AnimatedSlide(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      offset: barVisible ? Offset.zero : const Offset(0, 1),
                      // Listener 监听控制栏内任意 PointerDown，重置 5 秒
                      // 倒计时，避免用户正在操作时栏突然消失。
                      child: Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (_) => _keepPortraitImmersiveBar(),
                        // 沉浸式歌词的弹出播放栏不带背景，直接浮在歌词上。
                        child: detailControls,
                      ),
                    ),
                  ),
                ),
                // 隐藏时原播放栏区域为点按热区：单击弹出播放栏。
                if (!barVisible)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 72,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: showBar,
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    // 竖屏沉浸式：封面页与歌词页都铺满内容区，播放栏隐藏，
    // 单击原播放栏位置弹出，5 秒无操作自动隐藏。
    if (inlineVideo && current != null) {
      final controls = isLandscape
          ? ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: buildControlCard(
                header: landscapeShortcuts(),
                compact: true,
              ),
            )
          : detailControls;
      return _buildInlineVideoBackground(controls, current);
    }

    final portraitImmersiveActive = portraitImmersive && current != null;

    return PopScope(
      child: Scaffold(
        // 页面主体由 [PlayerDetailBackground] 铺满，这里的兜底色只在背景
        // 层尚未就绪的那几帧可见。详情页在所有主题下都是「封面模糊 +
        // 深色压暗」的暗色调，浅色主题若继续用 surface（纯白），封面模糊
        // 层的 220ms 淡入期间就会透出纯白（形变转场里即表现为闪白）。
        // 形变面板内的背景垫层取同一个值，保证两处底色逐像素一致。
        backgroundColor: playerBackdropBaseColor(scheme),
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 电脑版详情页同款：封面铺满、重度模糊并叠加暗色氛围层。
            // 形变转场未落定期间改走轻量背景（跳过全屏重度模糊）：
            // 面板每帧变形会让背景子树每帧重栅格化，是全屏模糊的主要
            // 浪费点；落定后再延迟一拍切回完整背景，避免落定那一帧同时
            // 承担网络封面解码 + 模糊首帧栅格化（表现为动画结束又卡一下）。
            _MorphAwareBackdrop(current: current),
            if (landscapeImmersiveCover && current != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: .56,
                    heightFactor: 1,
                    child: LayoutBuilder(
                      builder: (context, constraints) => _ImmersiveTopCover(
                        item: current,
                        width: constraints.maxWidth,
                        height: constraints.maxHeight,
                        fadeTowardLyrics: true,
                        coverHidden: widget.coverHidden,
                        coverAnchorKey: widget.coverAnchorKey,
                      ),
                    ),
                  ),
                ),
              ),
            // 沉浸式竖屏：封面顶到屏幕顶端，标题行浮在封面上（否则
            // header 区域露出背景，显得封面“没有覆盖上部”）。
            // 仅封面页显示；歌词页不叠沉浸式封面，露出模糊背景。
            if (coverStyle == PlayerCoverStyle.immersive &&
                !isLandscape &&
                current != null &&
                !_showLyrics)
              Positioned(
                top: 0,
                left: 0,
                child: _ImmersiveTopCover(
                  item: current,
                  width: viewport.width,
                  coverHidden: widget.coverHidden,
                  coverAnchorKey: widget.coverAnchorKey,
                ),
              ),
            SafeArea(
              child: isLandscape
                  ? Column(
                      children: [
                        detailHeader,
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(child: buildLandscapeLeftPane()),
                              Expanded(child: buildLandscapeRightPane()),
                            ],
                          ),
                        ),
                      ],
                    )
                  : Column(
                      children: [
                        detailHeader,
                        Expanded(
                          // 竖屏沉浸式：封面页/歌词页铺满内容区，播放栏
                          // 浮在原位置；其余情况保持常驻播放栏布局。
                          child: portraitImmersiveActive
                              ? buildPortraitImmersiveContent()
                              : detailContent,
                        ),
                        if (!portraitImmersiveActive) detailControls,
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DownloadOptionsDialog extends StatefulWidget {
  const _DownloadOptionsDialog({
    required this.initialDirectory,
    required this.initialQuality,
    required this.qualities,
    this.initialWriteMetadata = true,
    this.discoverQualities,
    this.estimateSize,
    this.probeSize,
    this.declaredSizes,
  });

  final String initialDirectory;
  final String initialQuality;

  /// 秒开用的初始音质列表（插件声明的音质 + 当前音质），不含联网探测。
  final List<String> qualities;
  final bool initialWriteMetadata;

  /// 异步补齐插件实际支持的完整音质列表；为 null 时不做补齐。
  final Future<List<String>> Function()? discoverQualities;

  /// 有损档位的即时估算大小（同步，可能为 null）；先显示、后由实测替换。
  final _QualitySize? Function(String)? estimateSize;

  /// 搜索阶段已声明的音质真实体积（token → 字节，随 types/lx_types 下发）；
  /// 有声明时直接展示真实值，不再联网实测。
  final Map<String, int>? declaredSizes;

  /// 探测某音质的真实文件大小（字节），供下拉框右侧展示。
  final Future<int?> Function(String quality)? probeSize;

  @override
  State<_DownloadOptionsDialog> createState() => _DownloadOptionsDialogState();
}

class _DownloadOptionsDialogState extends State<_DownloadOptionsDialog> {
  late final TextEditingController _directoryController;
  late String _directoryValue;
  late List<String> _qualities;
  late String _quality;
  bool _dontAskAgain = false;
  bool _choosingDirectory = false;
  bool _discovering = false;
  String? _error;

  /// 各音质当前展示的大小；null 表示暂无（探测中或失败）。
  final Map<String, _QualitySize?> _qualitySizes = {};
  final Set<String> _probingQualities = {};
  final Set<String> _probedQualities = {};

  @override
  void initState() {
    super.initState();
    _directoryValue = widget.initialDirectory;
    _directoryController = TextEditingController(
      text: AndroidStorage.displayPath(widget.initialDirectory),
    );
    _qualities = _dedupeQualities(
      widget.qualities.isEmpty ? const ['320k'] : widget.qualities,
    );
    _quality = _normalizeQuality(widget.initialQuality, _qualities);
    // 先用声明体积/估算值填位，保证下拉框一打开就有大小可看，随后实测替换。
    for (final quality in _qualities) {
      final declared = widget.declaredSizes?[quality];
      if (declared != null && declared > 0) {
        _qualitySizes[quality] = _QualitySize(declared);
        continue;
      }
      final estimate = widget.estimateSize?.call(quality);
      if (estimate != null) _qualitySizes[quality] = estimate;
    }
    _probeSizesFor(_qualities);
    unawaited(_startDiscovery());
  }

  /// 在弹窗内异步补齐完整音质列表：完成后合并去重、按档位排序，
  /// 并只为新增档位补发大小探测。
  Future<void> _startDiscovery() async {
    final discover = widget.discoverQualities;
    if (discover == null) return;
    _discovering = true;
    List<String> found;
    try {
      found = await discover();
    } catch (_) {
      if (mounted) setState(() => _discovering = false);
      return;
    }
    if (!mounted) return;
    final merged = _dedupeQualities([..._qualities, ...found])
      ..sort((a, b) {
        final rank = qualityTierRank(a).compareTo(qualityTierRank(b));
        return rank != 0 ? rank : a.compareTo(b);
      });
    final added = merged.where((q) => !_qualities.contains(q)).toList();
    for (final quality in added) {
      final declared = widget.declaredSizes?[quality];
      if (declared != null && declared > 0) {
        _qualitySizes[quality] = _QualitySize(declared);
        continue;
      }
      final estimate = widget.estimateSize?.call(quality);
      if (estimate != null) _qualitySizes[quality] = estimate;
    }
    setState(() {
      _qualities = merged;
      _quality = _normalizeQuality(_quality, merged);
      _discovering = false;
    });
    _probeSizesFor(added);
  }

  /// 并行实测各音质大小：先展示估算值，实测成功后替换为准确值；实测失败
  /// 时保留估算值，无估算则显示“未知”。不阻塞弹窗交互。
  void _probeSizesFor(List<String> qualities) {
    final probe = widget.probeSize;
    if (probe == null) return;
    for (final quality in qualities) {
      if (_probedQualities.contains(quality) ||
          _probingQualities.contains(quality)) {
        continue;
      }
      // 声明体积已是搜索阶段下发的真实值，无需实测。
      final declared = widget.declaredSizes?[quality];
      if (declared != null && declared > 0) continue;
      _probingQualities.add(quality);
      unawaited(
        probe(quality).then((bytes) {
          if (!mounted) return;
          setState(() {
            _probingQualities.remove(quality);
            _probedQualities.add(quality);
            if (bytes != null && bytes > 0) {
              _qualitySizes[quality] = _QualitySize(bytes);
            } else if (!_qualitySizes.containsKey(quality)) {
              _qualitySizes[quality] = null;
            }
          });
        }),
      );
    }
  }

  List<String> _dedupeQualities(List<String> input) {
    final seenLabels = <String>{};
    final result = <String>[];
    for (final quality in input) {
      if (seenLabels.add(_qualityLabel(quality))) result.add(quality);
    }
    return result;
  }

  @override
  void dispose() {
    _directoryController.dispose();
    super.dispose();
  }

  Future<void> _chooseDirectory() async {
    if (_choosingDirectory) return;
    setState(() {
      _choosingDirectory = true;
      _error = null;
    });
    try {
      final selected = Platform.isAndroid
          ? await AndroidStorage.pickDirectory()
          : await FilePicker.platform.getDirectoryPath();
      if (!mounted || selected == null) return;
      _directoryValue = selected;
      final displayPath = AndroidStorage.displayPath(selected);
      _directoryController.text = displayPath;
      _directoryController.selection = TextSelection.collapsed(
        offset: displayPath.length,
      );
      setState(() {});
    } catch (error) {
      if (mounted) setState(() => _error = '选择文件夹失败：$error');
    } finally {
      if (mounted) setState(() => _choosingDirectory = false);
    }
  }

  void _submit() {
    final directory = _directoryValue.trim();
    if (directory.isEmpty) {
      setState(() => _error = '请输入或选择下载文件夹');
      return;
    }
    Navigator.pop(
      context,
      _DownloadOptions(
        directory: directory,
        quality: _quality,
        dontAskAgain: _dontAskAgain,
        writeMetadata: widget.initialWriteMetadata,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('下载歌曲'),
      content: SizedBox(
        width: 360,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '下载位置',
                  style: Theme.of(
                    context,
                  ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _directoryController,
                        maxLines: 1,
                        style: const TextStyle(fontSize: 13),
                        onChanged: (value) {
                          _directoryValue = value;
                          if (_error != null) setState(() => _error = null);
                        },
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: '/storage/emulated/0/Music',
                          prefixIcon: Icon(Icons.folder_outlined, size: 19),
                          prefixIconConstraints: BoxConstraints(minWidth: 38),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 11,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      height: 40,
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                        ),
                        onPressed: _choosingDirectory ? null : _chooseDirectory,
                        icon: _choosingDirectory
                            ? const SizedBox.square(
                                dimension: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.folder_open_rounded, size: 18),
                        label: Text(
                          _choosingDirectory ? '选择中' : '选择',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Text(
                      '下载音质',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_discovering) ...[
                      const SizedBox(width: 8),
                      const SizedBox.square(
                        dimension: 12,
                        child: CircularProgressIndicator(strokeWidth: 1.6),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                _buildQualityDropdown(context),
                CheckboxListTile(
                  value: _dontAskAgain,
                  onChanged: (value) =>
                      setState(() => _dontAskAgain = value == true),
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('不再弹出此窗口', style: TextStyle(fontSize: 13)),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('开始下载')),
      ],
    );
  }

  /// 音质下拉框：沿用全局 InputDecoration 主题（填充圆角），与上方
  /// 「下载位置」输入框风格一致；左侧音质名称，右侧该音质文件大小。
  Widget _buildQualityDropdown(BuildContext context) {
    return DropdownButtonFormField<String>(
      // 音质列表异步补齐后重建表单字段，避免内部选中值停留在旧列表。
      key: ValueKey(_qualities.join('|')),
      initialValue: _quality,
      isDense: true,
      isExpanded: true,
      decoration: const InputDecoration(
        isDense: true,
        prefixIcon: Icon(Icons.graphic_eq_rounded, size: 19),
        prefixIconConstraints: BoxConstraints(minWidth: 38),
        contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 11),
      ),
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 13),
      items: [
        for (final quality in _qualities)
          DropdownMenuItem<String>(
            value: quality,
            child: _buildQualityRow(quality),
          ),
      ],
      onChanged: (value) {
        if (value != null) setState(() => _quality = value);
      },
    );
  }

  Widget _buildQualityRow(String quality) {
    return Row(
      children: [
        Expanded(
          child: Text(
            _qualityLabel(quality),
            style: const TextStyle(fontSize: 13),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 12),
        _buildSizeTrailing(quality),
      ],
    );
  }

  /// 右侧文件大小：已有估算/实测值直接显示（估算前缀 ≈）；尚无值时，
  /// 探测中显示进度圈，探测结束仍无值则显示“未知”。
  Widget _buildSizeTrailing(String quality) {
    final size = _qualitySizes[quality];
    if (size == null) {
      if (_probingQualities.contains(quality)) {
        return const SizedBox.square(
          dimension: 12,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        );
      }
      return Text(
        '未知',
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
    }
    final text = '${size.estimated ? '≈' : ''}${_formatFileSize(size.bytes)}';
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  static String _normalizeQuality(String quality, List<String> available) {
    final value = quality.trim();
    if (available.contains(value)) return value;
    final alias = switch (value.toLowerCase()) {
      'standard' => '128k',
      'lossless' || 'sq' => 'flac',
      'high' => '320k',
      _ => value,
    };
    if (available.contains(alias)) return alias;
    return available.first;
  }
}

/// 播放页更多菜单底部弹层：顶部 5 个圆形快捷按钮（下载——本地歌曲时为
/// 歌词偏移/加到歌单/换源+还原/音质/关联歌词）+ 下方设置列表。开关行与
/// 封面样式切换在弹层内直接生效（watch 设置即时刷新）；其余条目收起弹层
/// 后由宿主页面拉起对应面板。
class _PlayerMoreSheet extends ConsumerStatefulWidget {
  const _PlayerMoreSheet({
    required this.item,
    required this.initialOffsetTenths,
    required this.isLandscape,
    required this.restorableSource,
    required this.hasLyricsAssociation,
    required this.onDownload,
    required this.onAddToPlaylist,
    required this.onSwitchSource,
    required this.onRestoreSource,
    required this.onPickQuality,
    required this.onLyricSettings,
    required this.onShare,
    required this.onToggleDesktopLyrics,
    required this.onShowEffects,
    required this.onLinkLyrics,
    required this.onUnlinkLyrics,
    required this.onShowLyricsOffset,
    required this.onCycleCoverStyle,
    required this.onShowComments,
    required this.onPickSleepTimer,
    required this.onShowSongInfo,
    required this.onShowSkipRange,
  });

  final QueueItem item;

  /// 打开菜单时的歌词偏移快照（在线歌曲的「歌词偏移」行展示用）。
  final int initialOffsetTenths;

  /// 打开菜单时的屏幕方向：决定沉浸式歌词开关读写哪个设置。
  final bool isLandscape;

  /// 当前歌曲换过源时展示「还原」小按钮。
  final bool restorableSource;

  /// 当前歌曲存在歌词关联时展示「解除关联」入口。
  final bool hasLyricsAssociation;

  final VoidCallback onDownload;
  final VoidCallback onAddToPlaylist;
  final VoidCallback onSwitchSource;
  final VoidCallback onRestoreSource;
  final VoidCallback onPickQuality;
  final VoidCallback onLyricSettings;
  final VoidCallback onShare;
  final VoidCallback onToggleDesktopLyrics;
  final VoidCallback onShowEffects;
  final VoidCallback onLinkLyrics;
  final VoidCallback onUnlinkLyrics;
  final VoidCallback onShowLyricsOffset;
  final VoidCallback onCycleCoverStyle;
  final VoidCallback onShowComments;
  final VoidCallback onPickSleepTimer;

  /// 打开歌曲信息面板（顶栏信息卡点击）。
  final VoidCallback onShowSongInfo;

  /// 打开自定义播放区间（跳过头部/尾部）设置弹窗。
  final VoidCallback onShowSkipRange;

  @override
  ConsumerState<_PlayerMoreSheet> createState() => _PlayerMoreSheetState();
}

class _PlayerMoreSheetState extends ConsumerState<_PlayerMoreSheet> {
  /// 解除关联后行内即时移除入口（弹层不收起）。
  late bool _hasLyricsAssociation = widget.hasLyricsAssociation;

  /// 封面编辑四动作共用的执行器（大图 / 相册 / 跨插件搜索 / 相册选择）。
  late final SongCoverEditor _coverEditor = SongCoverEditor(
    songPath: widget.item.path,
    title: widget.item.title,
    artist: widget.item.artist,
    originalCoverUrl: widget.item.coverUrl,
    pluginId: widget.item.pluginId,
    durationMs: widget.item.durationMs,
  );

  /// 当前是否已存在自定义封面（行内当前值展示用）。
  late final bool _hasCustomCover = _coverEditor.hasOverride;

  /// 收起弹层后执行宿主动作（子面板由宿主页面拉起）。
  void _popThen(VoidCallback action) {
    Navigator.pop(context);
    action();
  }

  /// 「编辑封面」行：整行点击收起更多菜单后拉起底部面板（查看大图 /
  /// 保存到相册 / 搜索封面 / 从相册选择），面板与「歌词设置」同构。
  Widget _coverEditRow(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _settingRow(
      context,
      icon: Icons.image_outlined,
      title: '编辑封面',
      value: _hasCustomCover ? '已自定义' : '跨插件检索',
      trailing: Icon(
        Icons.chevron_right_rounded,
        size: 20,
        color: scheme.outline,
      ),
      onTap: () {
        // 面板由根 Navigator 拉起：先留存其 context，本弹层 pop 后自身
        // context 就失效了，仍需一个可用 context 去打开底部面板。
        final hostContext = Navigator.of(context, rootNavigator: true).context;
        _popThen(() {
          unawaited(showCoverEditSheet(hostContext, _coverEditor));
        });
      },
    );
  }

  /// 圆形快捷按钮：圆形底 + 图标 + 下方文字标签（可选附加小按钮）。
  Widget _quickButton(
    BuildContext context, {
    IconData? icon,
    Widget? iconOverride,
    required String label,
    required VoidCallback onTap,
    Widget? extra,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: scheme.surfaceContainerHighest,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              width: widget.isLandscape ? 38 : 52,
              height: widget.isLandscape ? 38 : 52,
              child:
                  iconOverride ??
                  Icon(icon!, size: widget.isLandscape ? 19 : 23, color: scheme.onSurface),
            ),
          ),
        ),
        SizedBox(height: widget.isLandscape ? 4 : 7),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
        ),
        ?extra,
      ],
    );
  }

  /// 换源按钮下方的「还原」小按钮：恢复换源前的原始音源。
  Widget _restorePill(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _popThen(widget.onRestoreSource),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
          decoration: BoxDecoration(
            border: Border.all(color: scheme.outlineVariant),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '还原',
            style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  /// 设置行：图标 + 标题 + 当前值 + 尾部控件（开关/解除关联/箭头）。
  /// 统一最小行高并垂直居中，保证开关行、纯文字行、带小按钮的行
  /// 行高完全一致。
  Widget _settingRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? value,
    Widget? trailing,
    VoidCallback? onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        constraints: const BoxConstraints(minHeight: 52),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          children: [
            Icon(icon, size: 20, color: scheme.onSurfaceVariant),
            const SizedBox(width: 11),
            // 标题用 Expanded 占满剩余宽度，保证当前值小字与尾部控件
            // 始终紧贴行右缘，各行右缘完全对齐。
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            if (value?.isNotEmpty == true) ...[
              const SizedBox(width: 8),
              Text(
                value!,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ],
            ?trailing,
          ],
        ),
      ),
    );
  }

  /// 打开子面板的行：当前值 + 右箭头，收起弹层后由宿主拉起面板。
  Widget _panelRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? value,
    required VoidCallback onOpen,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return _settingRow(
      context,
      icon: icon,
      title: title,
      value: value,
      trailing: Icon(
        Icons.chevron_right_rounded,
        size: 20,
        color: scheme.outline,
      ),
      onTap: () => _popThen(onOpen),
    );
  }

  /// 开关行：整行可点，开关自身也响应（Switch 消费自身点击不冒泡）。
  /// Switch 收缩点击区避免撑高行，与其他行保持一致行高。
  Widget _switchRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return _settingRow(
      context,
      icon: icon,
      title: title,
      trailing: SwitchTheme(
        data: SwitchThemeData(
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: Switch(value: value, onChanged: onChanged),
      ),
      onTap: () => onChanged(!value),
    );
  }

  /// 关联歌词行的「解除关联」小按钮：解除后行内移除入口，弹层不收起。
  Widget _unlinkButton(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          setState(() => _hasLyricsAssociation = false);
          widget.onUnlinkLyrics();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            border: Border.all(color: scheme.outlineVariant),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '解除关联',
            style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  late final Future<BilibiliRecognizedSong?>? _recognizedSong =
      _isBilibiliQueueItem(widget.item) ? _loadRecognizedSong() : null;

  Future<BilibiliRecognizedSong?> _loadRecognizedSong() async {
    final item = widget.item;
    final song = await ref.read(pluginRuntimeProvider).getBilibiliRecognizedSong(
      item.pluginData ?? const {},
      path: item.path,
    );
    if (mounted && song != null && item.pluginId == bilibiliProPluginId) {
      unawaited(
        ref.read(playerProvider.notifier).onBilibiliSongRecognized(item.path, song),
      );
    }
    return song;
  }

  Widget _withRecognizedSong(
    Widget Function(BilibiliRecognizedSong?) builder,
  ) {
    final lookup = _recognizedSong;
    if (lookup == null) return builder(null);
    return FutureBuilder<BilibiliRecognizedSong?>(
      future: lookup,
      builder: (_, snapshot) => builder(snapshot.data),
    );
  }

  Widget _recognizedSongCard(
    ColorScheme scheme,
    BilibiliRecognizedSong song,
  ) {
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: .55),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          final router = GoRouter.of(context);
          final location = Uri(
            path: '/search',
            queryParameters: {'q': song.searchQuery},
          ).toString();
          _popThen(() => unawaited(router.push<void>(location)));
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '已识别到歌曲：',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  CoverImage(
                    songPath: '',
                    imageUrl: song.coverUrl,
                    width: 40,
                    height: 40,
                    radius: 8,
                    icon: Icons.music_note_rounded,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        if (song.artist.isNotEmpty)
                          Text(
                            song.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.search_rounded, size: 20, color: scheme.primary),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _landscapeSongCard(ColorScheme scheme) {
    final subtitle = widget.item.album.trim().isEmpty
        ? widget.item.artist
        : '${widget.item.artist} · ${widget.item.album.trim()}';
    final linkColor = scheme.brightness == Brightness.dark
        ? Colors.lightBlueAccent
        : Colors.blue.shade800;

    Widget action(IconData icon, String label, VoidCallback callback) =>
        TextButton.icon(
          style: TextButton.styleFrom(
            foregroundColor: linkColor,
            visualDensity: VisualDensity.compact,
          ),
          onPressed: () => _popThen(callback),
          icon: Icon(icon, size: 16),
          label: Text(label),
        );

    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: .55),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
        child: Column(
          children: [
            Text(
              widget.item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 5),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final side = math.min(
                    constraints.maxWidth,
                    constraints.maxHeight,
                  ) * .88;
                  return Center(
                    child: CoverImage(
                      songPath: widget.item.path,
                      imageUrl: resolveOnlineCoverUrl(
                        widget.item.coverUrl,
                        widget.item.path,
                      ),
                      width: side,
                      height: side,
                      radius: 10,
                      icon: Icons.music_note_rounded,
                    ),
                  );
                },
              ),
            ),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                children: [
                  action(Icons.info_outline, '歌曲信息', widget.onShowSongInfo),
                  SizedBox(
                    height: 14,
                    child: VerticalDivider(width: 1, color: scheme.outlineVariant),
                  ),
                  action(Icons.share_outlined, '分享歌曲', widget.onShare),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final settings = ref.watch(settingsProvider).valueOrNull;
    final desktopLyricsEnabled = settings?.desktopLyricsEnabled ?? false;
    final immersiveEnabled = widget.isLandscape
        ? (settings?.landscapeImmersiveLyrics ?? false)
        : (settings?.portraitImmersiveLyrics ?? false);
    final coverStyle = settings?.playerCoverStyle ?? PlayerCoverStyle.classic;
    // 音效开/关指示以完整音效系统（均衡器/变速变调/混响/空间/高级）
    // 是否有任一启用为准；旧的 settings.equalizerEnabled 已不再参与。
    final effectsActive = ref.watch(
      effectsProvider.select(
        (value) => value.valueOrNull?.hasActiveEffects ?? false,
      ),
    );
    final lyricFontSize = settings?.lyricFontSize ?? 22.0;
    final sleepTimerEndsAt = ref.watch(
      playerProvider.select((state) => state.sleepTimerEndsAt),
    );
    // 本地歌曲无下载意义，快捷按钮位的「下载」改为「歌词偏移」。
    final isLocal =
        playbackSourceTypeFor(widget.item) == PlaybackSourceType.localFile;

    final shortcuts = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: isLocal
              ? _quickButton(
                  context,
                  icon: Icons.sync_alt_rounded,
                  label: '歌词偏移',
                  onTap: () => _popThen(widget.onShowLyricsOffset),
                )
              : _quickButton(
                  context,
                  icon: Icons.download_rounded,
                  label: '下载',
                  onTap: () => _popThen(widget.onDownload),
                ),
        ),
        Expanded(
          child: _quickButton(
            context,
            icon: Icons.playlist_add_rounded,
            label: '加到歌单',
            onTap: () => _popThen(widget.onAddToPlaylist),
          ),
        ),
        Expanded(
          child: _quickButton(
            context,
            icon: Icons.swap_horiz_rounded,
            label: '换源',
            onTap: () => _popThen(widget.onSwitchSource),
            extra: widget.restorableSource
                ? _restorePill(context)
                : null,
          ),
        ),
        Expanded(
          child: _quickButton(
            context,
            icon: Icons.high_quality_outlined,
            label: '音质',
            onTap: () => _popThen(widget.onPickQuality),
          ),
        ),
        Expanded(
          child: _quickButton(
            context,
            iconOverride: Center(
              child: Text(
                '词',
                style: TextStyle(
                  fontSize: 20,
                  height: 1,
                  fontWeight: FontWeight.w800,
                  color: scheme.onSurface,
                ),
              ),
            ),
            label: '关联歌词',
            onTap: () => _popThen(widget.onLinkLyrics),
            extra: _hasLyricsAssociation
                ? _unlinkButton(context)
                : null,
          ),
        ),
      ],
    );
    final settingsRows = <Widget>[
      _coverEditRow(context),
      _switchRow(
        context,
        icon: Icons.subtitles_outlined,
        title: '桌面歌词',
        value: desktopLyricsEnabled,
        onChanged: (_) => widget.onToggleDesktopLyrics(),
      ),
      _settingRow(
        context,
        icon: Icons.format_size_rounded,
        title: '歌词设置',
        value: '${lyricFontSize.toInt()}号',
        trailing: Icon(
          Icons.chevron_right_rounded,
          size: 20,
          color: scheme.outline,
        ),
        onTap: () => _popThen(widget.onLyricSettings),
      ),
      _switchRow(
        context,
        icon: Icons.fullscreen_rounded,
        title: '沉浸式歌词',
        value: immersiveEnabled,
        onChanged: (next) {
          // 横屏控制右半屏“仅歌词”形态，竖屏控制歌词页播放栏的
          // 弹出/隐藏（各自的设置互不影响）。
          widget.isLandscape
              ? ref
                    .read(settingsProvider.notifier)
                    .setLandscapeImmersiveLyrics(next)
              : ref
                    .read(settingsProvider.notifier)
                    .setPortraitImmersiveLyrics(next);
        },
      ),
      // 本地歌曲的歌词偏移入口已移到上方快捷按钮位，
      // 此处仅在在线歌曲时保留设置行。
      if (!isLocal)
        _panelRow(
          context,
          icon: Icons.sync_alt_rounded,
          title: '歌词偏移',
          value: lyricsOffsetLabel(widget.initialOffsetTenths),
          onOpen: widget.onShowLyricsOffset,
        ),
      _panelRow(
        context,
        icon: Icons.equalizer_rounded,
        title: '音效',
        value: effectsActive ? '开' : '关',
        onOpen: widget.onShowEffects,
      ),
      // 全屏音乐可视化页（粒子地形/星云 + 歌词 + 脉冲触发）。
      _panelRow(
        context,
        icon: Icons.graphic_eq_rounded,
        title: '音乐可视化',
        value: '',
        onOpen: () => context.push('/visualizer'),
      ),
      // 应用内音量：与设置页滑杆/音量键同源（settingsProvider.
      // setVolume），拖动实时下发、弹层不收起；悬浮窗音量条
      // 同源跟随。行高与 _settingRow 对齐（52），避免弹层
      // 行高不均。
      Container(
        constraints: const BoxConstraints(minHeight: 52),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          children: [
            Icon(
              Icons.volume_up_rounded,
              size: 20,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 11),
            Text(
              '应用内音量',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 3,
                  overlayShape: SliderComponentShape.noOverlay,
                ),
                child: Slider(
                  value: (settings?.volume ?? 1.0).clamp(
                    0.0,
                    1.0,
                  ),
                  onChanged: (v) => ref
                      .read(settingsProvider.notifier)
                      .setVolume(v),
                ),
              ),
            ),
            SizedBox(
              width: 40,
              child: Text(
                '${((settings?.volume ?? 1.0) * 100).round()}%',
                textAlign: TextAlign.end,
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
      _settingRow(
        context,
        icon: coverStyleIcon(coverStyle),
        title: '封面样式',
        value: coverStyleLabel(coverStyle),
        onTap: widget.onCycleCoverStyle,
      ),
      _panelRow(
        context,
        icon: Icons.mode_comment_outlined,
        title: '查看评论',
        onOpen: widget.onShowComments,
      ),
      _panelRow(
        context,
        icon: Icons.timer_outlined,
        title: '定时关闭',
        value: _sleepTimerLabel(sleepTimerEndsAt),
        onOpen: widget.onPickSleepTimer,
      ),
      _panelRow(
        context,
        icon: Icons.content_cut_rounded,
        title: '自定义播放区间',
        value: '跳过头部/尾部',
        onOpen: widget.onShowSkipRange,
      ),
    ];

    if (widget.isLandscape) {
      return SafeArea(
        top: false,
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * .84,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: _withRecognizedSong((song) {
                    if (song == null) return _landscapeSongCard(scheme);
                    return LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              height: math.max(130.0, constraints.maxHeight - 88),
                              child: _landscapeSongCard(scheme),
                            ),
                            const SizedBox(height: 8),
                            _recognizedSongCard(scheme, song),
                          ],
                        ),
                      ),
                    );
                  }),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: ListView(
                    children: [
                      shortcuts,
                      const SizedBox(height: 8),
                      ...settingsRows,
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // 竖屏将顶部卡片、快捷按钮和设置放进同一个滚动区。
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .76,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: ListView(
            shrinkWrap: true,
            children: [
              // 顶部当前歌曲信息卡：封面缩略图 + 歌名/副标题 + 分享，
              // 整卡可点进入歌曲信息面板（平台/ID/作者）。参考 BakaMusic
              // 弹层排版，卡片化后与下方圆形快捷按钮区拉开层次。
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Material(
                  color: scheme.surfaceContainerHighest.withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => _popThen(widget.onShowSongInfo),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 10, 2, 10),
                      child: Row(
                        children: [
                          CoverImage(
                            songPath: widget.item.path,
                            imageUrl: resolveOnlineCoverUrl(
                              widget.item.coverUrl,
                              widget.item.path,
                            ),
                            width: 48,
                            height: 48,
                            radius: 10,
                            icon: Icons.music_note_rounded,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  widget.item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurface,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  widget.item.album.trim().isEmpty
                                      ? widget.item.artist
                                      : '${widget.item.artist} · '
                                            '${widget.item.album.trim()}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '分享',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              Icons.share_outlined,
                              size: 20,
                              color: scheme.onSurfaceVariant,
                            ),
                            onPressed: () => _popThen(widget.onShare),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: Icon(
                              Icons.chevron_right_rounded,
                              size: 20,
                              color: scheme.outline,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              _withRecognizedSong((song) {
                if (song == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
                  child: _recognizedSongCard(scheme, song),
                );
              }),
              const SizedBox(height: 14),
              // 5 个圆形快捷按钮。
              shortcuts,
              const SizedBox(height: 14),
              ...settingsRows,
            ],
          ),
        ),
      ),
    );
  }
}

/// 歌曲信息面板的作者条目：平台原始歌手对象 + 提取后的展示字段
/// （SongArtistInfo 及提取逻辑在 src/player/artist_avatar_preload.dart，
/// 与全局预取共用同一份实现）。
typedef _SongArtistInfo = SongArtistInfo;

/// 歌曲信息面板：平台 + 歌曲（名称/ID/MID）+ 作者列表（点击作者查看
/// 其发布的歌曲）。ID 类文本用 SelectableText 方便直接长按复制。
class _SongInfoSheet extends StatefulWidget {
  const _SongInfoSheet({
    required this.item,
    required this.platform,
    this.onOpenArtist,
    this.resolveAvatar,
    this.initialAvatars = const {},
  });

  final QueueItem item;

  /// 所属平台（插件名）；本地歌曲为「本地音乐」。
  final String platform;

  /// 点击作者查看作品；null（本地歌曲/插件缺失）时作者行不可点。
  final void Function(_SongArtistInfo artist)? onOpenArtist;

  /// 按歌手名补查头像；null 时不查询，直接使用平台数据或占位。
  final Future<String> Function(String artistName)? resolveAvatar;

  /// 播放页预加载好的头像（歌手名 → URL）：面板首帧直接可用，无需等
  /// 补查接口返回，也不会先显示人形占位再淡入。
  final Map<String, String> initialAvatars;

  @override
  State<_SongInfoSheet> createState() => _SongInfoSheetState();
}

class _SongInfoSheetState extends State<_SongInfoSheet> {
  /// 补查到的头像（歌手名 → URL）；空串表示查询无结果，仍回退占位。
  /// 初始值来自播放页预加载结果，其余缺项仍走面板内补查兜底。
  final Map<String, String> _resolvedAvatars = {};

  @override
  void initState() {
    super.initState();
    _resolvedAvatars.addAll(widget.initialAvatars);
    unawaited(_loadMissingAvatars());
  }

  /// 平台条目没带头像时按名补查，结果一次性合并到 [_resolvedAvatars]。
  /// 只补缺、不覆盖：平台已带头像的歌手不会触发请求。占位与真实头像
  /// 尺寸一致，补查完成后在原位置淡入，不引起布局跳动。
  Future<void> _loadMissingAvatars() async {
    final resolve = widget.resolveAvatar;
    if (resolve == null) return;
    final avatars = await resolveMissingArtistAvatars([
      for (final artist in songArtistsOf(widget.item))
        (name: artist.name, avatar: artist.avatar),
    ], resolve);
    if (!mounted || avatars.isEmpty) return;
    setState(() => _resolvedAvatars.addAll(avatars));
  }

  Widget _infoRow(
    BuildContext context, {
    required String label,
    String? value,
  }) {
    if (value == null || value.trim().isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 46,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              value,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 头像：优先用平台条目自带头像，其次用补查结果；都没有时回退人形
  /// 占位。图片加载完成前沿用同一占位并在原位淡入，避免闪烁与跳动。
  Widget _artistAvatar(_SongArtistInfo artist, ColorScheme scheme) {
    final url = effectiveArtistAvatar(
      artist.avatar,
      _resolvedAvatars[artist.name],
    );
    final placeholder = Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .14),
        shape: BoxShape.circle,
      ),
      child: Icon(Icons.person_rounded, size: 20, color: scheme.primary),
    );
    if (url.isEmpty) return placeholder;
    return CoverImage(
      songPath: '',
      imageUrl: url,
      width: 38,
      height: 38,
      radius: 19,
      icon: Icons.person_rounded,
      placeholder: placeholder,
      gradient: [scheme.primary.withValues(alpha: .7), scheme.primary],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final data = widget.item.pluginData;
    final artists = songArtistsOf(widget.item);
    final rawTitle = firstTextOf(data ?? const {}, const [
      'title',
      'name',
      'songname',
      'songName',
    ]);
    final songName = rawTitle.isNotEmpty ? rawTitle : widget.item.title;
    final songId = firstTextOf(data ?? const {}, const [
      'id',
      'songId',
      'songid',
      'musicId',
    ]);
    final songMid = firstTextOf(data ?? const {}, const [
      'mid',
      'songmid',
      'songMid',
    ]);
    final rawAlbum = firstTextOf(data ?? const {}, const [
      'album',
      'albumname',
      'albumName',
      'album_name',
    ]);
    final albumName = rawAlbum.isNotEmpty ? rawAlbum : widget.item.album;
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: 20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.info_outline_rounded, color: scheme.primary),
              const SizedBox(width: 12),
              const Text('歌曲信息', style: TextStyle(fontSize: 16)),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  widget.platform,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // 歌曲卡：名称 / ID / MID / 专辑。
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: .5),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                _infoRow(context, label: '名称', value: songName),
                _infoRow(context, label: 'ID', value: songId),
                _infoRow(context, label: 'MID', value: songMid),
                _infoRow(context, label: '专辑', value: albumName),
              ],
            ),
          ),
          const SizedBox(height: 10),
          // 作者卡：每位作者一行，点击查看其发布的歌曲。
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: .5),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final artist in artists)
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: widget.onOpenArtist == null
                        ? null
                        : () => widget.onOpenArtist!(artist),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          _artistAvatar(artist, scheme),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  artist.name.isEmpty ? '未知作者' : artist.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurface,
                                  ),
                                ),
                                if (artist.artistId.isNotEmpty)
                                  Text(
                                    'artistId：${artist.artistId}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                if (artist.artistMid.isNotEmpty)
                                  Text(
                                    'artistMid：${artist.artistMid}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (widget.onOpenArtist != null) ...[
                            Text(
                              '作品',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.primary,
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: scheme.primary,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                if (artists.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '未知作者',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 歌词偏移子面板：当前值 + 滑杆 + 细调按钮 + 重置，实时生效并保存。
class _LyricsOffsetSheet extends StatefulWidget {
  const _LyricsOffsetSheet({
    required this.initialTenths,
    required this.onApply,
  });

  final int initialTenths;

  /// 每次变动的实时应用回调（由宿主页面静默保存）。
  final ValueChanged<int> onApply;

  @override
  State<_LyricsOffsetSheet> createState() => _LyricsOffsetSheetState();
}

class _LyricsOffsetSheetState extends State<_LyricsOffsetSheet> {
  late int _offsetTenths = clampLyricsOffsetTenths(widget.initialTenths);

  void _changeOffset(int delta) {
    final next = clampLyricsOffsetTenths(_offsetTenths + delta);
    if (next == _offsetTenths) return;
    setState(() => _offsetTenths = next);
    widget.onApply(next);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: 20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.sync_alt_rounded, color: scheme.primary),
              const SizedBox(width: 12),
              const Text('歌词偏移', style: TextStyle(fontSize: 16)),
              const Spacer(),
              TextButton(
                onPressed: _offsetTenths == 0
                    ? null
                    : () => _changeOffset(-_offsetTenths),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('重置', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: .5),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              lyricsOffsetLabel(_offsetTenths),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
          ),
          Slider(
            value: _offsetTenths.toDouble(),
            min: -100,
            max: 100,
            divisions: 200,
            label: lyricsOffsetLabel(_offsetTenths),
            onChanged: (next) {
              final tenths = next.round();
              if (tenths == _offsetTenths) return;
              setState(() => _offsetTenths = tenths);
              widget.onApply(tenths);
            },
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('延后 10 秒', style: TextStyle(fontSize: 10)),
                Text('同步', style: TextStyle(fontSize: 10)),
                Text('提前 10 秒', style: TextStyle(fontSize: 10)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final (label, delta) in [
                ('-1秒', -10),
                ('-0.5秒', -5),
                ('-0.1秒', -1),
                ('+0.1秒', 1),
                ('+0.5秒', 5),
                ('+1秒', 10),
              ])
                ActionChip(
                  label: Text(label, style: const TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _changeOffset(delta),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '偏移实时保存，仅对当前歌曲生效并记忆。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 10, color: scheme.outline),
          ),
        ],
      ),
    );
  }
}

class _CustomSleepTimerDialog extends StatefulWidget {
  const _CustomSleepTimerDialog();

  @override
  State<_CustomSleepTimerDialog> createState() =>
      _CustomSleepTimerDialogState();
}

class _CustomSleepTimerDialogState extends State<_CustomSleepTimerDialog> {
  late final TextEditingController _hoursController = TextEditingController(
    text: '0',
  );
  late final TextEditingController _minutesController = TextEditingController(
    text: '0',
  );
  late final TextEditingController _secondsController = TextEditingController(
    text: '30',
  );
  String? _error;

  @override
  void dispose() {
    _hoursController.dispose();
    _minutesController.dispose();
    _secondsController.dispose();
    super.dispose();
  }

  void _submit() {
    final hours = int.tryParse(_hoursController.text) ?? 0;
    final minutes = int.tryParse(_minutesController.text) ?? 0;
    final seconds = int.tryParse(_secondsController.text) ?? 0;
    if (minutes > 59 || seconds > 59) {
      setState(() => _error = '分钟和秒数需填写 0–59');
      return;
    }
    final duration = Duration(hours: hours, minutes: minutes, seconds: seconds);
    if (!isValidSleepTimerDuration(duration)) {
      setState(() => _error = '定时时长必须在 30 秒至 12 小时之间');
      return;
    }
    Navigator.pop(context, duration);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('自定义定时关闭'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('设置停止播放前的等待时间'),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: _durationField(
                      controller: _hoursController,
                      label: '小时',
                      nextAction: TextInputAction.next,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _durationField(
                      controller: _minutesController,
                      label: '分钟',
                      nextAction: TextInputAction.next,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _durationField(
                      controller: _secondsController,
                      label: '秒',
                      nextAction: TextInputAction.done,
                      onSubmitted: (_) => _submit(),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: Text(
                  _error ?? '最短 30 秒，最长 12 小时',
                  key: ValueKey(_error),
                  style: TextStyle(
                    fontSize: 12,
                    color: _error == null
                        ? Theme.of(context).colorScheme.onSurfaceVariant
                        : Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('确定')),
      ],
    );
  }

  Widget _durationField({
    required TextEditingController controller,
    required String label,
    required TextInputAction nextAction,
    ValueChanged<String>? onSubmitted,
  }) {
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      textInputAction: nextAction,
      textAlign: TextAlign.center,
      selectAllOnFocus: true,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(2),
      ],
      decoration: InputDecoration(labelText: label, counterText: ''),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: onSubmitted,
    );
  }
}

/// 跳过头尾弹窗：头部/尾部两个点状刻度滑块（参考弦予样式，每秒一个
/// 刻度点、把手上方气泡显示秒数），实时显示跳过秒数与剩余区间时长。
/// 确定时通过 Navigator 返回 `(跳过头部秒数, 跳过尾部秒数)`。
class _SkipRangeDialog extends StatefulWidget {
  const _SkipRangeDialog({
    required this.maxSeconds,
    required this.initialHeadSeconds,
    required this.initialEndSeconds,
  });

  /// 滑块上限：当前曲目时长（秒，取整）。
  final int maxSeconds;
  final double initialHeadSeconds;
  final double initialEndSeconds;

  @override
  State<_SkipRangeDialog> createState() => _SkipRangeDialogState();
}

class _SkipRangeDialogState extends State<_SkipRangeDialog> {
  /// 头/尾滑块的上限秒数：每秒一个刻度点、共 60 格；短曲不超过
  /// 半曲长，且至少留 5 格保证可拖动。
  late final int _sliderMax = () {
    final half = widget.maxSeconds ~/ 2;
    if (half < 5) return half < 1 ? 1 : half;
    return half > 60 ? 60 : half;
  }();

  late int _head = widget.initialHeadSeconds.round().clamp(0, _sliderMax);
  late int _tail = (widget.maxSeconds - widget.initialEndSeconds).round().clamp(
    0,
    _sliderMax,
  );

  // 头尾之和不能超过曲长：拖动时把另一侧夹回允许范围。
  int get _headMax => (_sliderMax - _tail).clamp(0, _sliderMax);
  int get _tailMax => (_sliderMax - _head).clamp(0, _sliderMax);

  static String _format(int seconds) {
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final span = widget.maxSeconds - _head - _tail;
    return AlertDialog(
      title: const Text('跳过头尾'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('头部', style: TextStyle(fontSize: 13)),
            _DottedSlider(
              value: _head,
              max: _sliderMax,
              maxEffective: _headMax,
              onChanged: (v) => setState(() => _head = v),
            ),
            const SizedBox(height: 10),
            const Text('尾部', style: TextStyle(fontSize: 13)),
            _DottedSlider(
              value: _tail,
              max: _sliderMax,
              maxEffective: _tailMax,
              onChanged: (v) => setState(() => _tail = v),
            ),
            const SizedBox(height: 6),
            Text(
              '跳过头部 ${_head}s · 跳过尾部 ${_tail}s · '
              '剩余区间 ${_format(span)}',
              style: const TextStyle(fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, (_head.toDouble(), _tail.toDouble())),
          child: const Text('确定'),
        ),
      ],
    );
  }
}

/// 参考弦予「跳过头尾」的点状刻度滑块：每秒一个小圆点（已选段蓝色、
/// 未选段灰蓝），把手为蓝色竖线，正上方白色圆形气泡显示当前秒数。
/// 整条轨道可按下/拖动（把手跟随落点吸附到最近刻度）。
class _DottedSlider extends StatelessWidget {
  const _DottedSlider({
    required this.value,
    required this.max,
    required this.maxEffective,
    required this.onChanged,
  });

  /// 当前值与刻度上限（秒）。
  final int value;
  final int max;

  /// 受另一侧滑块约束的实际可用上限（头尾之和不超过曲长）。
  final int maxEffective;
  final ValueChanged<int> onChanged;

  static const _trackHeight = 64.0;
  static const _hPadding = 8.0;

  void _handleOffset(double localDx, double width) {
    final usable = width - _hPadding * 2;
    if (usable <= 0) return;
    final ratio = ((localDx - _hPadding) / usable).clamp(0.0, 1.0);
    final next = (ratio * maxEffective).round().clamp(0, maxEffective);
    if (next != value) onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    // 滑块配色跟随主题：已选刻度/把手用 colorScheme.primary，未选刻度
    // 取同色低透明度，气泡保持白底黑字（参考样式）。
    final primary = Theme.of(context).colorScheme.primary;
    final activeDot = primary;
    final inactiveDot = primary.withValues(alpha: 0.28);
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (d) =>
              _handleOffset(d.localPosition.dx, width),
          onHorizontalDragUpdate: (d) =>
              _handleOffset(d.localPosition.dx, width),
          child: SizedBox(
            height: _trackHeight,
            width: width,
            child: CustomPaint(
              painter: _DottedSliderPainter(
                value: value,
                max: max,
                activeDot: activeDot,
                inactiveDot: inactiveDot,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 点状刻度滑块的绘制：顶行白色圆形气泡（当前秒数）、中部蓝色竖线
/// 把手、底部刻度点轨道（value 段内蓝点、其余灰点），三者在把手
/// 位置对齐。
class _DottedSliderPainter extends CustomPainter {
  _DottedSliderPainter({
    required this.value,
    required this.max,
    required this.activeDot,
    required this.inactiveDot,
  });

  final int value;
  final int max;
  final Color activeDot;
  final Color inactiveDot;

  static const _hPadding = 8.0;
  static const _bubbleCy = 15.0;
  static const _thumbTop = 31.0;
  static const _thumbBottom = 57.0;

  double _xFor(int seconds, double usableWidth) =>
      _hPadding + (max <= 0 ? 0 : usableWidth * seconds / max);

  @override
  void paint(Canvas canvas, Size size) {
    final usableWidth = size.width - _hPadding * 2;
    final thumbX = _xFor(value, usableWidth);

    // 刻度点轨道（每秒一个点）。
    final dotPaint = Paint();
    for (var i = 0; i <= max; i++) {
      dotPaint.color = i <= value ? activeDot : inactiveDot;
      canvas.drawCircle(Offset(_xFor(i, usableWidth), 44), 2.4, dotPaint);
    }

    // 竖线把手（白色描边增强与刻度点的对比）。
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(thumbX - 2.2, _thumbTop, thumbX + 2.2, _thumbBottom),
        const Radius.circular(2.2),
      ),
      Paint()..color = activeDot,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(
          thumbX - 3.2,
          _thumbTop - 1,
          thumbX + 3.2,
          _thumbBottom + 1,
        ),
        const Radius.circular(3.2),
      ),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..color = Colors.white70,
    );

    // 白色圆形气泡（数字随把手，边缘处向内收防溢出）。
    final bubbleX = thumbX.clamp(18.0, size.width - 18.0);
    canvas.drawCircle(
      Offset(bubbleX, _bubbleCy),
      13,
      Paint()..color = Colors.white,
    );
    final tp = TextPainter(
      text: TextSpan(
        text: '$value',
        style: const TextStyle(
          color: Colors.black,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(bubbleX - tp.width / 2, _bubbleCy - tp.height / 2));
  }

  @override
  bool shouldRepaint(_DottedSliderPainter old) =>
      old.value != value || old.max != max;
}

class _AssociatedLyricsCard extends StatelessWidget {
  const _AssociatedLyricsCard({
    required this.association,
    required this.onCancel,
  });

  final RememberedLyricsAssociation association;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final source = association.source == 'bilibili-auto'
        ? '自动关联 · '
        : association.source == 'plugin'
        ? (association.pluginName?.trim().isNotEmpty == true
              ? '插件：${association.pluginName}'
              : '插件歌词')
        : '本地歌词';
    final title = association.title.trim().isEmpty
        ? '当前歌曲歌词'
        : association.title;
    final artist = association.artist.trim().isEmpty
        ? '未知作者'
        : association.artist;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer.withValues(alpha: .35),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.link_rounded, color: theme.colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '已关联歌词',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 3),
                Text(
                  '$source · $title',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  '$artist · ${_formatAssociatedLyricsDuration(association.durationMs)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          TextButton(onPressed: onCancel, child: const Text('取消关联')),
        ],
      ),
    );
  }
}

String _formatAssociatedLyricsDuration(int durationMs) {
  if (durationMs <= 0) return '--:--';
  final seconds = durationMs ~/ 1000;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

class _PluginLyricsSearchSheet extends ConsumerStatefulWidget {
  const _PluginLyricsSearchSheet({required this.item});

  final QueueItem item;

  @override
  ConsumerState<_PluginLyricsSearchSheet> createState() =>
      _PluginLyricsSearchSheetState();
}

class _PluginLyricsSearchSheetState
    extends ConsumerState<_PluginLyricsSearchSheet> {
  late final TextEditingController _controller;
  late final String _defaultQuery;
  List<PluginLyricsOption> _options = const [];
  bool _searching = false;
  bool _searched = false;
  bool _queryEdited = false;
  int _completedPlugins = 0;
  int _totalPlugins = 0;
  String? _applyingId;
  String? _error;
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    _defaultQuery = createDefaultPluginLyricsSearchQuery(
      widget.item.title,
      widget.item.artist,
    );
    _controller = TextEditingController(text: _defaultQuery)
      ..selection = TextSelection.collapsed(offset: _defaultQuery.length);
    WidgetsBinding.instance.addPostFrameCallback((_) => _initializeSearch());
  }

  @override
  void dispose() {
    _requestId++;
    _controller.dispose();
    super.dispose();
  }

  String get _searchMemoryId {
    final path = widget.item.path.trim();
    if (path.isNotEmpty) return path;
    return '${widget.item.title}\u0000${widget.item.artist}';
  }

  Future<String?> _loadRememberedQuery() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pluginLyricsSearchMemoryKey);
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final value = decoded[_searchMemoryId]?.toString().trim() ?? '';
      return value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberQueryIfEdited(String query) async {
    if (!_queryEdited || query.isEmpty || query == _defaultQuery) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final decoded = jsonDecode(
        prefs.getString(_pluginLyricsSearchMemoryKey) ?? '{}',
      );
      final values = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
      values[_searchMemoryId] = query;
      // 避免极少数设备积累大量歌曲查询记录，保留最近 200 首即可。
      while (values.length > 200) {
        values.remove(values.keys.first);
      }
      await prefs.setString(_pluginLyricsSearchMemoryKey, jsonEncode(values));
    } catch (_) {
      // 搜索本身不应因偏好记忆写入失败而中断。
    }
  }

  /// 关联歌词候选排序打分：标题 > 时长（秒级完全一致）> 作者。
  /// 标题归一化完全相等 3 分、互相包含 2 分；时长与当前歌曲秒级完全
  /// 一致 2 分；作者互相包含 1 分。
  int _lyricsOptionScore(PluginLyricsOption option) {
    var score = 0;
    final targetTitle = _normalizeLyricsMatchText(widget.item.title);
    final title = _normalizeLyricsMatchText(option.songTitle);
    if (title.isNotEmpty && targetTitle.isNotEmpty) {
      if (title == targetTitle) {
        score += 3;
      } else if (title.contains(targetTitle) || targetTitle.contains(title)) {
        score += 2;
      }
    }
    final targetSeconds = widget.item.durationMs ~/ 1000;
    final seconds = option.durationMs ~/ 1000;
    if (targetSeconds > 0 && seconds == targetSeconds) score += 2;
    final targetArtist = _normalizeLyricsMatchText(widget.item.artist);
    final artist = _normalizeLyricsMatchText(option.songArtist);
    if (artist.isNotEmpty &&
        targetArtist.isNotEmpty &&
        (artist.contains(targetArtist) || targetArtist.contains(artist))) {
      score += 1;
    }
    return score;
  }

  String _normalizeLyricsMatchText(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();

  Future<void> _initializeSearch() async {
    final remembered = await _loadRememberedQuery();
    if (!mounted) return;
    if (remembered != null && remembered != _controller.text) {
      _controller.value = TextEditingValue(
        text: remembered,
        selection: TextSelection.collapsed(offset: remembered.length),
      );
    }
    await _search();
  }

  Future<void> _search() async {
    final query = _controller.text.trim();
    if (query.isEmpty || _searching) return;
    await _rememberQueryIfEdited(query);
    final requestId = ++_requestId;
    setState(() {
      _searching = true;
      _searched = true;
      _options = const [];
      _completedPlugins = 0;
      _totalPlugins = 0;
      _error = null;
    });
    try {
      await for (final progress
          in ref
              .read(playerProvider.notifier)
              .findCurrentLyricsFromPluginsProgress(query: query)) {
        if (!mounted || requestId != _requestId) break;
        final merged = <String, PluginLyricsOption>{
          for (final option in _options) option.id: option,
          for (final option in progress.options) option.id: option,
        };
        final options = merged.values.toList()
          ..sort((a, b) {
            // 匹配优先：标题 > 时长（秒级完全一致）> 作者；同分按
            // 插件名稳定排序（保持各插件结果相对顺序）。
            final score = _lyricsOptionScore(
              b,
            ).compareTo(_lyricsOptionScore(a));
            if (score != 0) return score;
            final pluginOrder = a.pluginName.compareTo(b.pluginName);
            return pluginOrder != 0 ? pluginOrder : a.id.compareTo(b.id);
          });
        setState(() {
          _options = options;
          _completedPlugins = progress.completedPlugins;
          _totalPlugins = progress.totalPlugins;
        });
      }
    } catch (error) {
      if (!mounted || requestId != _requestId) return;
      setState(() => _error = _errorMessage(error));
    } finally {
      if (mounted && requestId == _requestId) {
        setState(() => _searching = false);
      }
    }
  }

  Future<void> _apply(PluginLyricsOption option) async {
    if (_applyingId != null) return;
    setState(() {
      _applyingId = option.id;
      _error = null;
    });
    try {
      final loaded = await ref
          .read(playerProvider.notifier)
          .loadLyricsForOption(option);
      if (!mounted) return;
      if (ref.read(playerProvider).current?.path != widget.item.path) {
        throw Exception('歌曲已切换，请重新选择歌词');
      }
      Navigator.pop(context, loaded);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _applyingId = null;
        _error = _errorMessage(error);
      });
    }
  }

  String _errorMessage(Object error) =>
      error.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');

  @override
  Widget build(BuildContext context) {
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final availableHeight =
        MediaQuery.sizeOf(context).height - viewInsets.bottom;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: math.min(availableHeight * .82, 720),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '选择插件歌词',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${widget.item.title} · ${widget.item.artist}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        enabled: !_searching && _applyingId == null,
                        textInputAction: TextInputAction.search,
                        onChanged: (_) {
                          _queryEdited = true;
                          setState(() {});
                        },
                        onSubmitted: (_) => _search(),
                        decoration: const InputDecoration(
                          hintText: '输入歌名、歌手或其他搜索内容',
                          prefixIcon: Icon(Icons.search_rounded),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      onPressed:
                          _searching ||
                              _applyingId != null ||
                              _controller.text.trim().isEmpty
                          ? null
                          : _search,
                      child: _searching
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('搜索'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '各插件结果会逐个显示，点击候选歌曲后再获取歌词。',
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (_searching && _totalPlugins > 0)
                      Text(
                        '$_completedPlugins/$_totalPlugins 个插件',
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      )
                    else if (_options.isNotEmpty)
                      Text(
                        '共 ${_options.length} 个候选',
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              if (_error != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(
                      context,
                    ).colorScheme.errorContainer.withValues(alpha: .55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              Expanded(child: _buildResults(context)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResults(BuildContext context) {
    if (_options.isNotEmpty) {
      return Column(
        children: [
          if (_searching)
            LinearProgressIndicator(
              minHeight: 2,
              value: _totalPlugins > 0
                  ? _completedPlugins / _totalPlugins
                  : null,
            ),
          Expanded(
            child: _PluginLyricsTabs(
              key: ValueKey(
                _options.map((option) => option.pluginId).toSet().join('|'),
              ),
              options: _options,
              applyingId: _applyingId,
              onSelected: _apply,
            ),
          ),
        ],
      );
    }
    if (_searching) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              _totalPlugins > 0
                  ? '正在搜索插件（$_completedPlugins/$_totalPlugins）…'
                  : '正在启动插件搜索…',
            ),
          ],
        ),
      );
    }
    if (_searched && _error == null) {
      return const Center(child: Text('已启用插件均未返回搜索结果'));
    }
    return const Center(child: Text('输入搜索内容后查看插件结果'));
  }
}

class _PluginLyricsTabs extends StatelessWidget {
  const _PluginLyricsTabs({
    super.key,
    required this.options,
    required this.applyingId,
    required this.onSelected,
  });

  final List<PluginLyricsOption> options;
  final String? applyingId;
  final ValueChanged<PluginLyricsOption> onSelected;

  @override
  Widget build(BuildContext context) {
    final grouped = <String, List<PluginLyricsOption>>{};
    final pluginNames = <String, String>{};
    for (final option in options) {
      grouped.putIfAbsent(option.pluginId, () => []).add(option);
      pluginNames[option.pluginId] = option.pluginName;
    }
    final pluginIds = grouped.keys.toList();
    return DefaultTabController(
      length: pluginIds.length,
      child: Column(
        children: [
          Material(
            color: Colors.transparent,
            child: TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              tabs: [
                for (final id in pluginIds)
                  Tab(text: '${pluginNames[id]} (${grouped[id]!.length})'),
              ],
            ),
          ),
          Expanded(
            child: XyTabBarView(
              children: [
                for (final id in pluginIds)
                  _pluginLyricsList(context, grouped[id]!),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _pluginLyricsList(
    BuildContext context,
    List<PluginLyricsOption> items,
  ) {
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1, indent: 72),
      itemBuilder: (context, index) {
        final option = items[index];
        final artist = option.songArtist.trim().isEmpty
            ? '未知歌手'
            : option.songArtist;
        final album = option.songAlbum.trim();
        return ListTile(
          minTileHeight: 76,
          leading: CircleAvatar(
            backgroundColor: Theme.of(context).colorScheme.primaryContainer,
            child: Text(
              '${index + 1}',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onPrimaryContainer,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          title: Text(
            option.songTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            album.isEmpty ? artist : '$artist · $album',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: option.id == applyingId
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _formatLyricsDuration(option.durationMs),
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '应用',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
          enabled: applyingId == null,
          onTap: () => onSelected(option),
        );
      },
    );
  }

  static String _formatLyricsDuration(int durationMs) {
    if (durationMs <= 0) return '--:--';
    final seconds = durationMs ~/ 1000;
    final minutes = seconds ~/ 60;
    final remainder = seconds % 60;
    return '$minutes:${remainder.toString().padLeft(2, '0')}';
  }
}

/// 形变转场感知的详情页背景。
///
/// 转场未落定（`xyPlayerSheetMorphing` 为 true）时用轻量背景；落定后**延迟**
/// 一小段再切回完整背景，而不是落定当帧立刻切换：完整背景要新建封面
/// （在线封面还要走 Rust 代理 + base64 全量解码）并做一次全屏 sigma 32
/// 模糊的首帧栅格化，放在落定帧会和「转场结束」叠成一次新的卡顿。
class _MorphAwareBackdrop extends StatefulWidget {
  const _MorphAwareBackdrop({required this.current});

  final QueueItem? current;

  @override
  State<_MorphAwareBackdrop> createState() => _MorphAwareBackdropState();
}

class _MorphAwareBackdropState extends State<_MorphAwareBackdrop> {
  /// 落定后延迟一小段再启动「完整背景淡入」：完整背景要新建封面（在线
  /// 封面还要走 Rust 代理 + base64 全量解码）并做一次全屏 sigma 32 模糊的
  /// 首帧栅格化，放在落定帧会和「转场结束」叠成一次新的卡顿。
  ///
  /// 160ms → 60ms：切回完整背景现在由 [_BackdropCrossfade] 用 340ms 的
  /// 交叉淡化完成，延迟只为错开那一帧的首栅格化，不必再留这么长的空白
  /// （否则落定后近半秒背景仍是纯色，观感同样像「分两段」）。
  static const _restoreDelay = Duration(milliseconds: 60);

  bool _lite = xyPlayerSheetMorphing.value;
  Timer? _restoreTimer;

  @override
  void initState() {
    super.initState();
    xyPlayerSheetMorphing.addListener(_onMorphingChanged);
  }

  @override
  void dispose() {
    _restoreTimer?.cancel();
    xyPlayerSheetMorphing.removeListener(_onMorphingChanged);
    super.dispose();
  }

  void _onMorphingChanged() {
    final morphing = xyPlayerSheetMorphing.value;
    _restoreTimer?.cancel();
    if (morphing) {
      if (!_lite) setState(() => _lite = true);
      return;
    }
    _restoreTimer = Timer(_restoreDelay, () {
      if (mounted && _lite) setState(() => _lite = false);
    });
  }

  @override
  Widget build(BuildContext context) =>
      PlayerDetailBackground(current: widget.current, lite: _lite);
}

/// 播放详情页背景：封面模糊 + 深色压暗/渐变，所有主题下都是暗色调。
///
/// 公开是因为播放详情页的形变转场（`XyPlayerSheetMorph`）需要在面板内
/// 复刻同一层背景：浅色主题下面板底色是纯白 surface，而页面正文要到
/// 转场后段才淡入，中间会出现整块近白面板（展开/收起闪白）。转场里
/// 用同一组件、同样的底部对齐与尺寸溢出，可以保证面板背景与页面背景
/// 逐像素连续。
class PlayerDetailBackground extends ConsumerWidget {
  const PlayerDetailBackground({
    super.key,
    required this.current,
    this.lite = false,
  });

  final QueueItem? current;

  /// 轻量模式：跳过「全屏封面重度模糊（sigma 32）」这一层重打底，改用
  /// 不透明兜底色 + 氛围 blob 提供同色调暗底。
  ///
  /// 用于播放详情页的形变转场期间（`xyPlayerSheetMorphing`）：面板矩形
  /// 与圆角每帧变化，整棵面板子树每帧重新栅格化，而全屏模糊单份要
  /// 7~14ms，转场期垫层与页面本体各有一份 → 尾段单帧 50~100ms。落定后
  /// 恢复完整背景，静止画面与原先一致。
  final bool lite;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider).valueOrNull;
    final mode =
        settings?.playerDetailBackgroundMode ??
        PlayerDetailBackgroundMode.flowingLight;
    final wallpaperPath = settings?.customBackgroundPath.trim() ?? '';
    final detailImagePath = settings?.playerDetailCustomImagePath.trim() ?? '';
    final wallpaperBlur = settings?.customBackgroundBlur ?? 18.0;
    // 壁纸显示方式只作用于自定义壁纸；详情页自定义图片保持原有等比裁剪。
    final wallpaperFit = switch (settings?.backgroundFitMode) {
      BackgroundFitMode.fill => BoxFit.fill,
      _ => BoxFit.cover,
    };

    // 背景本体分「轻量 / 完整」两版构建，交给 [_BackdropCrossfade] 交叉
    // 淡化。此前是按 lite 布尔直接换 widget：展开转场落定（lite→false）
    // 那一帧纯色底会硬切成封面模糊背景、收起起步（lite→true）那一帧又
    // 硬切回纯色底，两端都没有过渡，观感就是「颜色突然变成播放页背景」。
    Widget buildBackdrop(bool light) {
      final blurred = !light;
      return switch (mode) {
        // 封面模糊背景已移除：统一回退为氛围背景。
        PlayerDetailBackgroundMode.coverBlur => _ambientBackdrop(
          current,
          light,
        ),
        PlayerDetailBackgroundMode.wallpaperBlur =>
          wallpaperPath.isEmpty
              ? _ambientBackdrop(current, light)
              // 轻量模式下去掉壁纸模糊（转场期每帧重栅格化太贵），
              // 图片本体保留，落定后再叠回模糊。
              : _wallpaperBackdrop(
                  wallpaperPath,
                  wallpaperBlur,
                  blurred: blurred,
                  fit: wallpaperFit,
                ),
        PlayerDetailBackgroundMode.flowingLight => _ambientBackdrop(
          current,
          light,
        ),
        PlayerDetailBackgroundMode.customImage =>
          detailImagePath.isEmpty
              ? _ambientBackdrop(current, light)
              : _wallpaperBackdrop(
                  detailImagePath,
                  wallpaperBlur,
                  blurred: false,
                ),
        // 粒子动效已移除：持久化旧值归一化为氛围背景。
        PlayerDetailBackgroundMode.particle => _ambientBackdrop(current, light),
      };
    }

    // 完整版只在淡化进度 > 0 时才真正挂载（见 [_BackdropCrossfade]），
    // 转场期间不会多出一份全屏 sigma-32 模糊栅格化。
    final backdrop = _BackdropCrossfade(
      lite: lite,
      liteChild: buildBackdrop(true),
      fullChild: buildBackdrop(false),
    );

    // 氛围背景模式：底色是不透明封面模糊，亮色封面本身就很亮，再叠加
    // plus 混合的彩色 blob 后极易整屏过曝。保留深色压暗遮罩 + 底部
    // 深色渐变对齐参考应用的暗色氛围，但较 beta10 略微调亮（.30 → .24）。其余
    // 背景模式维持原有可读性遮罩。
    final flowing =
        mode == PlayerDetailBackgroundMode.flowingLight ||
        mode == PlayerDetailBackgroundMode.coverBlur ||
        mode == PlayerDetailBackgroundMode.particle ||
        (mode == PlayerDetailBackgroundMode.wallpaperBlur &&
            wallpaperPath.isEmpty) ||
        (mode == PlayerDetailBackgroundMode.customImage &&
            detailImagePath.isEmpty);

    // 自定义背景压暗遮罩开关：关闭后自定义图片/壁纸背景不再叠加暗色
    // 遮罩与深色渐变（纯色背景保持原色，5547）；氛围背景模式与回退场景的
    // 可读性遮罩不受该开关影响。
    // 5550 减淡：开启时的压暗只需保证顶部图标与播放栏同背景可区分，
    // 纯白背景不应明显发灰（原 .58 全屏罩 + .16/.65 渐变过重）。
    final dimOverlay = flowing || (settings?.playerDetailBackgroundDim ?? true);

    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(child: backdrop),
          if (dimOverlay) ...[
            // 氛围背景模式：深色压暗，blob 的 plus 叠加负责提供色彩。
            if (flowing)
              ColoredBox(color: Colors.black.withValues(alpha: .24))
            else
              ColoredBox(color: Color(0xFF080A0F).withValues(alpha: .26)),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: flowing
                      ? [
                          Color(0x10000000),
                          Color(0x26000000),
                          Color(0x55000000),
                        ]
                      : [
                          Color(0x14000000),
                          Color(0x0A000000),
                          Color(0x78000000),
                        ],
                  stops: [0, .48, 1],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _wallpaperBackdrop(
    String path,
    double blur, {
    required bool blurred,
    BoxFit fit = BoxFit.cover,
  }) {
    // 自定义壁纸/详情页图片可以是动态视频。视频层在转场期（lite）暂停，
    // 避免每帧换纹理把整棵面板子树拖进逐帧重栅格化。
    final isVideo = xyIsVideoWallpaperPath(path);
    Widget image = isVideo
        ? XyVideoWallpaper(path: path, paused: lite, fit: fit)
        : Image.file(
            File(path),
            fit: fit,
            cacheWidth: 1440,
            gaplessPlayback: true,
            filterQuality: FilterQuality.low,
            errorBuilder: (_, _, _) => const SizedBox.expand(),
          );
    if (blurred) {
      // 静态图片壁纸的模糊结果恒定：独立 RepaintBoundary 让它只栅格化
      // 一次（兄弟层逐帧重绘不再拖累）；视频壁纸内容逐帧变化，边界无法
      // 缓存，但也不会比无边界更差。
      image = RepaintBoundary(
        child: ImageFiltered(
          imageFilter: ui.ImageFilter.blur(
            sigmaX: blur.clamp(0, 40),
            sigmaY: blur.clamp(0, 40),
          ),
          child: image,
        ),
      );
    }
    return image;
  }

  /// 氛围背景。lite / full 两版会被同时构造（交叉淡化用），为了不让两份
  /// 实例互相抢 Element，按 lite 打 key。
  Widget _ambientBackdrop(QueueItem? item, bool lite) =>
      _AmbientBackground(key: ValueKey<bool>(lite), item: item, lite: lite);
}

/// 轻量背景 ↔ 完整背景的交叉淡化。
///
/// 形变转场期间详情页背景会降级为「不透明兜底色 + 氛围 blob」（见
/// [PlayerDetailBackground.lite]），落定后再切回完整背景（封面重度模糊 /
/// 模糊壁纸）。这个切换原先是一个布尔直接换 widget，落定那一帧纯色底会
/// 一步跨到封面模糊背景、收起起步那一帧再一步跨回纯色底，两端都没有任何
/// 中间态——用户看到的就是「动画中途颜色突然变成播放页背景」。
///
/// 这里让完整版按动画淡入淡出：轻量版常驻底层（成本只是一块纯色 + 一次已
/// 缓存的 CustomPaint），完整版只在淡化进度 > 0 时挂载——转场期间仍只渲染
/// 轻量那一份，不会多出一次全屏 sigma-32 模糊栅格化（这正是当初做 lite
/// 降级的原因）；落定后从 0 渐显，收起时逐帧淡出，两端都连续。
class _BackdropCrossfade extends StatefulWidget {
  const _BackdropCrossfade({
    required this.lite,
    required this.liteChild,
    required this.fullChild,
  });

  final bool lite;
  final Widget liteChild;
  final Widget fullChild;

  /// 淡化时长：略长于展开转场的 420ms 尾段能在视觉上衔接，又不至于让
  /// 落定后的背景显形拖沓。
  static const Duration duration = Duration(milliseconds: 340);

  @override
  State<_BackdropCrossfade> createState() => _BackdropCrossfadeState();
}

class _BackdropCrossfadeState extends State<_BackdropCrossfade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _blend;

  @override
  void initState() {
    super.initState();
    _blend = AnimationController(
      vsync: this,
      duration: _BackdropCrossfade.duration,
      // 初值直接对齐当前状态：非转场进入详情页（morphing 为假）时首帧就是
      // 完整背景，不额外播一次淡入。
      value: widget.lite ? 0 : 1,
    );
  }

  @override
  void didUpdateWidget(covariant _BackdropCrossfade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lite == widget.lite) return;
    if (widget.lite) {
      // 收起起步：完整版逐帧淡出，交出纯色轻量底。
      _blend.animateBack(
        0,
        duration: _BackdropCrossfade.duration,
        curve: Curves.easeInCubic,
      );
    } else {
      // 转场落定：完整版逐帧淡入。
      _blend.animateTo(
        1,
        duration: _BackdropCrossfade.duration,
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  void dispose() {
    _blend.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _blend,
      builder: (context, _) {
        final v = _blend.value;
        return Stack(
          fit: StackFit.expand,
          children: [
            // 轻量版常驻到淡化结束：它保证任何中间态都有一层不透明底，
            // 不会因两层都不满而透出 Scaffold 底色。
            if (v < 1) widget.liteChild,
            if (v > 0) Opacity(opacity: v, child: widget.fullChild),
          ],
        );
      },
    );
  }
}

/// 氛围背景取色未就绪或无封面时的回退色板。
const _kAmbientFallbackColors = <Color>[
  Color(0xFF4C6FFF),
  Color(0xFF48C6EF),
  Color(0xFFEC4141),
];

/// 解析 `hsl(220, 28%, 34%)` 格式的调色板字符串。
Color? _parseHslColor(dynamic value) {
  if (value is! String) return null;
  final match = RegExp(
    r'hsl\(\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)%\s*,\s*(\d+(?:\.\d+)?)%\s*\)',
  ).firstMatch(value);
  if (match == null) return null;
  final hue = double.tryParse(match.group(1)!) ?? 0;
  final saturation = (double.tryParse(match.group(2)!) ?? 0) / 100;
  final lightness = (double.tryParse(match.group(3)!) ?? 0) / 100;
  return HSLColor.fromAHSL(1, hue, saturation, lightness).toColor();
}

class _AmbientBackground extends ConsumerStatefulWidget {
  const _AmbientBackground({super.key, required this.item, this.lite = false});

  final QueueItem? item;
  final bool lite;

  @override
  ConsumerState<_AmbientBackground> createState() => _AmbientBackgroundState();
}

class _AmbientBackgroundState extends ConsumerState<_AmbientBackground> {
  /// 静态相位：氛围背景完全不随时间变化，blob 固定在美观位置，
  /// 无任何动画/Ticker，CustomPaint 仅构建一次（零每帧开销）。
  static const double _kAmbientPhase = 0.25;

  List<Color> _to = _kAmbientFallbackColors;
  int _paletteRequest = 0;

  /// 已解析色板缓存（按取色源），避免同一封面反复解码。
  static final Map<String, List<Color>> _paletteCache = {};

  @override
  void initState() {
    super.initState();
    _resolvePalette();
  }

  @override
  void didUpdateWidget(covariant _AmbientBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item?.path != widget.item?.path ||
        oldWidget.item?.coverUrl != widget.item?.coverUrl) {
      _resolvePalette();
    }
  }

  /// 解析取色源：优先网络封面（网易云 CDN 需经代理转 data URI），
  /// 本地歌曲读取缩略图缓存文件路径；两者皆无时返回 null 走回退色板。
  Future<String?> _coverPaletteSource(QueueItem? item) async {
    if (item == null) return null;
    final coverUrl = normalizeCoverImageUrl(item.coverUrl);
    if (coverUrl.isNotEmpty) {
      if (needsCoverImageProxy(coverUrl)) {
        try {
          final dataUrl = await proxyImage(
            url: coverUrl,
            referer: 'https://music.163.com/',
          );
          if (dataUrl.contains(',')) return dataUrl;
        } catch (_) {
          // 代理失败时退回直连地址。
        }
      }
      return coverUrl;
    }
    try {
      final dbPath = await ref.read(dbPathProvider.future);
      final cacheRoot = await ref.read(appDataDirProvider.future);
      final path = await getSongCoverThumbnail(
        dbPath: dbPath,
        cacheRoot: cacheRoot,
        path: item.path,
      );
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }

  Future<void> _resolvePalette() async {
    final request = ++_paletteRequest;
    final item = widget.item;
    final source = await _coverPaletteSource(item);
    if (!mounted || request != _paletteRequest) return;
    if (source == null) {
      _applyPalette(_kAmbientFallbackColors);
      return;
    }
    final cached = _paletteCache[source];
    if (cached != null) {
      _applyPalette(cached);
      return;
    }
    try {
      // colorBoost 适中即可：过高会让色板过亮，叠加 plus 混合的
      // blob 后整屏过曝（beta8 曝光事故）。
      final raw = await extractPalette(
        source: source,
        count: BigInt.from(4),
        colorBoost: 46,
        depth: 30,
      );
      if (!mounted || request != _paletteRequest) return;
      final decoded = jsonDecode(raw);
      final colors = decoded is List
          ? decoded.map(_parseHslColor).whereType<Color>().toList()
          : const <Color>[];
      final palette = colors.length >= 3 ? colors : _kAmbientFallbackColors;
      if (_paletteCache.length >= 24) {
        _paletteCache.remove(_paletteCache.keys.first);
      }
      _paletteCache[source] = palette;
      _applyPalette(palette);
    } catch (_) {
      if (mounted && request == _paletteRequest) {
        _applyPalette(_kAmbientFallbackColors);
      }
    }
  }

  void _applyPalette(List<Color> palette) {
    if (!mounted) return;
    setState(() {
      _to = palette;
    });
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    // 封面模糊打底：放大 + 重度模糊，不透明地铺满，色调纯来自
    // 封面本身；提亮/压暗交给外层遮罩控制，避免底色串白过曝。
    // 该子树与动画无关，放在 AnimatedBuilder 外只构建一次，
    // 避免每帧重建比对整棵模糊子树（低端机上可感知的无效开销）。
    Widget blurCover;
    if (widget.lite) {
      // 轻量模式（形变转场期间 / 转场垫层）：封面重度模糊是全屏 sigma 32
      // 的一次大采样，单份 7~14ms，而转场期面板每帧变形会让本层每帧重新
      // 栅格化（转场垫层 + 页面本体两份叠加 → 尾段单帧 50~100ms）。
      // 这里改用与详情页 Scaffold 兜底同一色的不透明底，色相由上面的
      // 氛围 blob 提供，落定（lite=false）后自动切回完整模糊打底。
      blurCover = ColoredBox(
        color: playerBackdropBaseColor(Theme.of(context).colorScheme),
      );
    } else if (item == null) {
      // 无曲目兜底同样不能用纯白：详情页正文是白字暗底，白底会让整页
      // 反色——深色主题下也成立，转场中即表现为一帧整屏闪白。
      blurCover = const ColoredBox(color: XyColors.playerBackdropBase);
    } else {
      blurCover = RepaintBoundary(
        // 【性能关键】全屏 sigma-32 模糊单次栅格化 7~14ms，且内容恒定
        // （只在切歌时变）。没有独立边界时，黑胶旋转/逐字歌词等兄弟层
        // 的每帧重绘会冒泡到页面级边界，把这份静态全屏模糊拖着重跑
        // ——播放页任何动画期间 raster 都多背 7~14ms/帧，中低端 GPU
        // 直接持续掉帧（多机型复现的黑胶+逐字卡顿共同根因）。独立
        // 边界后切歌才重缓存一次。
        child: Transform.scale(
          scale: 1.24,
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 32, sigmaY: 32),
            child: CoverImage(
              songPath: item.path,
              imageUrl: resolveOnlineCoverUrl(item.coverUrl, item.path),
              width: double.infinity,
              height: double.infinity,
              radius: 0,
              cacheWidth: 256,
              icon: Icons.music_note_rounded,
            ),
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: blurCover),
        // RepaintBoundary 隔离氛围层：氛围自绘只局限在本层，
        // 不会把重绘传播到模糊封面层或外层页面。
        Positioned.fill(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _AmbientBackgroundPainter(_kAmbientPhase, _to),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ],
    );
  }
}

class _AmbientBackgroundPainter extends CustomPainter {
  const _AmbientBackgroundPainter(this.progress, this.colors);

  final double progress;
  final List<Color> colors;

  Color _blobColor(int index, double alpha) {
    final palette = colors.length >= 3 ? colors : _kAmbientFallbackColors;
    return palette[index % palette.length].withValues(alpha: alpha);
  }

  @override
  void paint(Canvas canvas, Size size) {
    // 不再画深色底——底色由外层封面模糊层提供；blob 以极低 alpha 的
    // plus 叠加提供流动色彩即可，alpha 过高会在亮色底上整屏过曝。
    final phase = progress * math.pi * 2;
    final points = [
      (
        Offset(size.width * (.18 + .18 * math.sin(phase)), size.height * .12),
        _blobColor(0, .13),
      ),
      (
        Offset(size.width * (.82 + .16 * math.cos(phase)), size.height * .62),
        _blobColor(1, .10),
      ),
      (
        Offset(
          size.width * (.45 + .2 * math.sin(phase + 1)),
          size.height * .95,
        ),
        _blobColor(2, .07),
      ),
      if (colors.length > 3)
        (
          Offset(
            size.width * (.32 + .22 * math.cos(phase + 2)),
            size.height * (.38 + .18 * math.sin(phase + 3)),
          ),
          _blobColor(3, .05),
        ),
    ];
    // plus 混合让重叠区域亮度叠加，形成氛围的通透感。
    for (final (center, color) in points) {
      final radius = math.max(size.width, size.height) * .68;
      final paint = Paint()
        ..shader = ui.Gradient.radial(center, radius, [
          color,
          color.withValues(alpha: 0),
        ])
        ..blendMode = BlendMode.plus;
      canvas.drawRect(Offset.zero & size, paint);
    }
  }

  @override
  bool shouldRepaint(_AmbientBackgroundPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      !listEquals(oldDelegate.colors, colors);
}

class _BilibiliVideoView extends StatefulWidget {
  const _BilibiliVideoView({
    required this.controller,
    required this.loading,
    required this.error,
    this.showBilibiliLogin = false,
    this.landscape = false,
    this.onToggleOrientation,
    this.onClose,
    this.title = '',
    this.subtitle = '',
    this.onPickSpeed,
    this.onPickQuality,
    this.onToggleMute,
    this.onDownload,
    this.onReload,
    this.onSelectQuality,
    this.qualityChoices = const [],
    this.currentQuality = '',
  });

  final VideoPlayerController? controller;
  final bool loading;
  final String? error;
  final bool showBilibiliLogin;
  final bool landscape;
  final VoidCallback? onToggleOrientation;
  final VoidCallback? onClose;
  final String title;
  final String subtitle;
  final VoidCallback? onPickSpeed;
  final VoidCallback? onPickQuality;
  final VoidCallback? onToggleMute;
  final VoidCallback? onDownload;
  final VoidCallback? onReload;
  final void Function(String quality)? onSelectQuality;

  /// 错误面板展示的可选画质档位（插件回传或内置档位）。
  final List<String> qualityChoices;

  /// 当前画质档位，错误面板的档位胶囊以此为选中态。
  final String currentQuality;

  @override
  State<_BilibiliVideoView> createState() => _BilibiliVideoViewState();
}

/// MV/视频全屏覆盖播放层（排版参考 QQ 音乐 MV 播放页）：
/// - 整屏纯黑背景，视频画面按原始比例居中
/// - 点击画面切换控制层显隐（播放中 3 秒无操作自动隐藏）
/// - 控制层：顶部标题/副标题（歌手 · 画质），右上角常驻关闭按钮；
///   底部一行式控制栏：进度条 + 播放/音量/时间/倍速/画质/横竖屏切换
class _BilibiliVideoViewState extends State<_BilibiliVideoView> {
  bool _showControls = true;
  bool _dragging = false;
  double _dragValue = 0;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    widget.controller?.addListener(_onVideoChanged);
  }

  /// 播放/暂停等状态变化时刷新中央播放按钮的显隐。
  void _onVideoChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _BilibiliVideoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?.removeListener(_onVideoChanged);
      widget.controller?.addListener(_onVideoChanged);
    }
    // 换视频或切换横竖屏时重新展示控制栏并重新计时。
    if (oldWidget.controller != widget.controller ||
        oldWidget.landscape != widget.landscape) {
      _hideTimer?.cancel();
      _showControls = true;
      _scheduleHide();
    }
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_onVideoChanged);
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      if (widget.controller?.value.isPlaying == true && !_dragging) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
      if (_showControls) {
        _scheduleHide();
      } else {
        _hideTimer?.cancel();
      }
    });
  }

  Future<void> _togglePlay(VideoPlayerController player) async {
    if (player.value.isPlaying) {
      await player.pause();
    } else {
      await player.play();
    }
    if (mounted) setState(() {});
  }

  String _fmtDuration(Duration duration) {
    final seconds = duration.inSeconds.clamp(0, 359999);
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.controller;
    final initialized = player?.value.isInitialized == true;
    return ColoredBox(
      // 全屏覆盖层：除视频画面外全部黑底（参考 MusicFree 短视频效果）。
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 视频画面按原始比例居中，四周留黑。
          if (initialized)
            Center(
              child: AspectRatio(
                aspectRatio: player!.value.aspectRatio > 0
                    ? player.value.aspectRatio
                    : 16 / 9,
                child: VideoPlayer(player),
              ),
            ),
          // 单击切换控制层显隐；双击播放/暂停（QQ 音乐 MV 播放页手势）。
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              onDoubleTap: initialized ? () => _togglePlay(player!) : null,
            ),
          ),
          // 暂停时中央展示描边圆环 + 实心三角的大播放按钮。
          if (initialized && !player!.value.isPlaying)
            Center(
              child: GestureDetector(
                onTap: () => _togglePlay(player),
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.black.withValues(alpha: .35),
                    border: Border.all(color: Colors.white, width: 2.5),
                  ),
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 44,
                  ),
                ),
              ),
            ),
          // 播放失败/后台久置挂起：中央错误面板（参考 BakaMusic），提供
          // 重新加载与画质切换。置于关闭按钮之前：面板铺满时右上角的
          // 常驻关闭按钮仍绘制在其上，可直接点按退回音频播放页。
          if (widget.error?.trim().isNotEmpty == true)
            Positioned.fill(
              child: _VideoErrorPanel(
                error: widget.error!,
                showBilibiliLogin: widget.showBilibiliLogin,
                choices: widget.qualityChoices,
                currentQuality: widget.currentQuality,
                onReload: widget.onReload,
                onSelectQuality: widget.onSelectQuality,
              ),
            ),
          // 右上角常驻关闭按钮：控制层隐藏时也能退出视频。
          if (widget.onClose != null)
            Positioned(
              top: 0,
              right: 0,
              child: SafeArea(
                child: IconButton(
                  tooltip: '关闭视频',
                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                  onPressed: widget.onClose,
                ),
              ),
            ),
          // 顶部标题栏（随控制层显隐）：歌名 + 「歌手 · 画质」。
          // 右侧留出常驻关闭按钮的宽度，标题不会被遮挡。
          if (_showControls &&
              (widget.title.isNotEmpty || widget.subtitle.isNotEmpty))
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: .6),
                        Colors.transparent,
                      ],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 56, 20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (widget.title.isNotEmpty)
                            Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                height: 1.2,
                              ),
                            ),
                          if (widget.subtitle.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              widget.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                height: 1.2,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // 底部控制栏（QQ 音乐式）：进度条 + 播放/音量/时间/倍速/画质/全屏。
          if (_showControls && initialized)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(top: false, child: _buildControlBar(player!)),
            ),
          if (widget.loading)
            const Center(child: CircularProgressIndicator(color: Colors.white)),
        ],
      ),
    );
  }

  /// 底部控制栏（QQ 音乐式两行布局）：
  /// 第一行全宽进度条；第二行播放/音量 +「当前 / 总时长」+ 倍速/画质/全屏。
  Widget _buildControlBar(VideoPlayerController player) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: player,
      builder: (context, value, _) {
        final durationMs = value.duration.inMilliseconds;
        final positionMs = value.position.inMilliseconds;
        final max = durationMs <= 0 ? 0.0 : durationMs.toDouble();
        final current = _dragging
            ? _dragValue * durationMs
            : positionMs.clamp(0, durationMs <= 0 ? 0 : durationMs).toDouble();
        final muted = value.volume == 0;
        final speedText = _speedLabel(value.playbackSpeed);
        return DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black.withValues(alpha: .55)],
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 28, 12, 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 第一行：全宽进度条。
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                    trackShape: const _VideoProgressTrackShape(),
                  ),
                  child: Slider(
                    value: max <= 0 ? 0 : (current / max).clamp(0.0, 1.0),
                    onChanged: durationMs <= 0
                        ? null
                        : (ratio) {
                            setState(() {
                              _dragging = true;
                              _dragValue = ratio;
                            });
                            _hideTimer?.cancel();
                          },
                    onChangeEnd: durationMs <= 0
                        ? null
                        : (ratio) {
                            _dragging = false;
                            final target = Duration(
                              milliseconds: (ratio * durationMs).round(),
                            );
                            unawaited(player.seekTo(target));
                            _scheduleHide();
                          },
                  ),
                ),
                const SizedBox(height: 2),
                // 第二行：功能按钮（统一 40x40 触摸区 + 22 图标基准对齐）。
                Row(
                  children: [
                    IconButton(
                      tooltip: value.isPlaying ? '暂停' : '播放',
                      iconSize: 26,
                      padding: const EdgeInsets.all(8),
                      constraints: const BoxConstraints.tightFor(
                        width: 40,
                        height: 40,
                      ),
                      icon: Icon(
                        value.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: Colors.white,
                      ),
                      onPressed: () => _togglePlay(player),
                    ),
                    if (widget.onToggleMute != null)
                      IconButton(
                        tooltip: muted ? '取消静音' : '静音',
                        iconSize: 22,
                        padding: const EdgeInsets.all(8),
                        constraints: const BoxConstraints.tightFor(
                          width: 40,
                          height: 40,
                        ),
                        icon: Icon(
                          muted
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                          color: Colors.white,
                        ),
                        onPressed: widget.onToggleMute,
                      ),
                    const SizedBox(width: 4),
                    Text(
                      '${_fmtDuration(Duration(milliseconds: current.round()))}'
                      ' / ${_fmtDuration(value.duration)}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontFeatures: [ui.FontFeature.tabularFigures()],
                      ),
                    ),
                    const Spacer(),
                    if (widget.onPickSpeed != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: GestureDetector(
                          onTap: widget.onPickSpeed,
                          behavior: HitTestBehavior.opaque,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: 8,
                              horizontal: 6,
                            ),
                            child: Text(
                              speedText,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontFeatures: [ui.FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (widget.onDownload != null)
                      IconButton(
                        tooltip: '下载视频',
                        iconSize: 22,
                        padding: const EdgeInsets.all(8),
                        constraints: const BoxConstraints.tightFor(
                          width: 40,
                          height: 40,
                        ),
                        icon: const Icon(
                          Icons.file_download_outlined,
                          color: Colors.white,
                        ),
                        onPressed: widget.onDownload,
                      ),
                    if (widget.onPickQuality != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: GestureDetector(
                          onTap: widget.onPickQuality,
                          behavior: HitTestBehavior.opaque,
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              vertical: 8,
                              horizontal: 6,
                            ),
                            child: Text(
                              '画质',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (widget.onToggleOrientation != null)
                      IconButton(
                        tooltip: widget.landscape ? '切换竖屏' : '全屏',
                        iconSize: 22,
                        padding: const EdgeInsets.all(8),
                        constraints: const BoxConstraints.tightFor(
                          width: 40,
                          height: 40,
                        ),
                        icon: Icon(
                          widget.landscape
                              ? Icons.fullscreen_exit_rounded
                              : Icons.fullscreen_rounded,
                          color: Colors.white,
                        ),
                        onPressed: widget.onToggleOrientation,
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 倍速显示文案：1.0 → 「1x」、1.25 → 「1.25x」。
  static String _speedLabel(double speed) {
    final v = speed == 0 ? 1.0 : speed;
    final text = v == v.truncateToDouble()
        ? v.truncate().toString()
        : v.toStringAsFixed(2);
    return '$text${'x'}';
  }
}

/// 视频进度条轨道：细圆角轨道，已播段白色、未播段半透明白。
class _VideoProgressTrackShape extends RoundedRectSliderTrackShape {
  const _VideoProgressTrackShape();

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
    double additionalActiveTrackHeight = 2,
  }) {
    final height = sliderTheme.trackHeight ?? 2.5;
    final radius = Radius.circular(height / 2);
    final trackRect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isDiscrete: isDiscrete,
      isEnabled: isEnabled,
    );
    final canvas = context.canvas;
    // 未播放段
    canvas.drawRRect(
      RRect.fromRectAndRadius(trackRect, radius),
      Paint()..color = Colors.white.withValues(alpha: .3),
    );
    // 已播放段
    final played = Rect.fromLTRB(
      trackRect.left,
      trackRect.top,
      thumbCenter.dx,
      trackRect.bottom,
    );
    if (played.width > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(played, radius),
        Paint()..color = Colors.white,
      );
    }
  }
}

class _BigCover extends ConsumerWidget {
  const _BigCover({
    this.item,
    required this.offsetTenths,
    this.style = PlayerCoverStyle.classic,
    this.onTap,
    this.onLongPress,
    this.landscape = false,
    this.miniLyricRows = 2,
    this.miniLyricReserveRows = 2,
    this.miniLyricsActive = true,
    this.coverHidden = false,
    this.coverAnchorKey,
  });
  final QueueItem? item;
  final int offsetTenths;
  final PlayerCoverStyle style;
  final VoidCallback? onTap;

  /// 长按封面弹出播放页“更多”菜单（分享/收藏到歌单/关联歌词等）。
  final VoidCallback? onLongPress;

  /// 横屏平分式布局：封面在左半屏正中缩放，不排迷你歌词与桌面反光。
  final bool landscape;

  /// 迷你歌词当前展示行数（沉浸模式播放栏隐藏 4 行、弹出 2 行）。
  final int miniLyricRows;

  /// 迷你歌词展示区预留行数：沉浸模式恒按 4 行预留，播放栏弹出
  /// 收为 2 行时封面不随之抖动。
  final int miniLyricReserveRows;

  /// 迷你歌词逐字推进是否可见（歌词页在前时传 false 停 Ticker）。
  final bool miniLyricsActive;

  /// 隐藏封面图像（保留同尺寸透明占位，供预览层锚定最终封面位置）。
  final bool coverHidden;

  /// 封面占位锚点：拖动预览时读取封面最终矩形，与放大层目标对齐。
  final GlobalKey? coverAnchorKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 圆形旋转 / 黑胶需要感知播放状态：播放时旋转、暂停时停在当前角度。
    final playing = ref.watch(playerProvider.select((s) => s.isPlaying));
    // 黑胶唱针开关（设置 → 播放）。
    final showTonearm = ref.watch(
      settingsProvider.select((s) => s.valueOrNull?.vinylTonearm ?? true),
    );
    // 竖屏沉浸态（控制卡隐藏、翻页区铺满内容区）：封面组居中会明显
    // 偏下，整体上移一些让视觉重心回到中上部；非沉浸态保持居中。
    final portraitImmersiveActive =
        !landscape &&
        item != null &&
        (ref.watch(
              settingsProvider.select(
                (s) => s.valueOrNull?.portraitImmersiveLyrics,
              ),
            ) ??
            true);
    // 封面下缘迷你歌词展示区高度（按预留行数取），及其占用的总高度
    //（43dp 间距 + 展示区）。
    final lyricArea = _MiniLyrics.heightFor(miniLyricReserveRows);
    final extrasHeight = 43 + lyricArea;
    return LayoutBuilder(
      builder: (context, constraints) {
        final double side;
        final bool showCoverExtras;
        if (landscape) {
          side = math.max(
            1.0,
            math.min(
              420.0,
              math.min(constraints.maxWidth * .8, constraints.maxHeight * .8),
            ),
          );
          showCoverExtras = false;
        } else {
          final normalSide = math.min(
            420.0,
            math.min(
              constraints.maxWidth * .8,
              constraints.maxHeight - extrasHeight,
            ),
          );
          showCoverExtras = normalSide >= 150;
          side = showCoverExtras
              ? normalSide
              : math.max(
                  1.0,
                  math.min(
                    420.0,
                    math.min(constraints.maxWidth * .8, constraints.maxHeight),
                  ),
                );
        }
        return Stack(
          fit: StackFit.expand,
          // 唱臂/高光/反光会伸出封面边界，默认 Clip.hardEdge 会把唱臂
          // 截断；沉浸式布局概率性“唱臂消失/盘面残缺”与此相关。
          clipBehavior: Clip.none,
          children: [
            Align(
              alignment: Alignment(0, portraitImmersiveActive ? -.4 : 0),
              child: SizedBox(
                width: side,
                height: side + (showCoverExtras ? extrasHeight : 0),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // 方形封面下缘的“桌面反光”，仅经典样式使用。
                    // 属于封面样式的装饰，随 [_CoverStyleReveal] 只在转场
                    // 落定前才显现，动画过程中不提前出现。
                    if (showCoverExtras && style == PlayerCoverStyle.classic)
                      Positioned(
                        top: side - 2,
                        left: 7,
                        right: 7,
                        height: 58,
                        child: IgnorePointer(
                          child: _CoverStyleReveal(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(22),
                                gradient: const LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Color(0x24FFFFFF),
                                    Colors.transparent,
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      top: 0,
                      left: 0,
                      // RepaintBoundary 隔离封面动画层：圆形旋转/黑胶旋转
                      // 与唱针动画每帧重绘只局限在本层，不波及歌词页与
                      // 背景层。RepaintBoundary 不裁剪，唱臂/阴影/高光
                      // 伸出封面边界的绘制不受影响。
                      child: RepaintBoundary(
                        // 封面样式层：转场期间隐藏，随飞行封面淡出、封面落到
                        // 详情页既定位置后才渐显（见 [_CoverStyleReveal]）。
                        // 封面本体作为 child 缓存传入，交接窗口每帧只变不透明
                        // 度，不重建带旋转 Ticker 的封面。
                        child: _CoverStyleReveal(
                          child: coverHidden
                              // 预览层：封面区域留空，仅保留同尺寸透明占位
                              //（放大层持续提供封面视觉，占位用于锚定目标矩形）。
                              ? SizedBox(
                                  key: coverAnchorKey,
                                  width: side,
                                  height: side,
                                )
                              : switch (style) {
                                  // 圆形旋转封面（参考 MusicFree）：25 秒一圈，
                                  // 播放时匀速旋转、暂停时停住，切歌（key 变化）归零。
                                  PlayerCoverStyle.circle => _buildCircle(
                                    playing,
                                    side,
                                  ),
                                  // 黑胶唱片（参考 BakaMusic）：盘面 24 秒一圈。
                                  // phaseSink：把盘面实时相位回写给形变转场层，
                                  // 收起时飞行层按同一角度接续（不跳角度）。
                                  PlayerCoverStyle.vinyl => VinylCover(
                                    item: item,
                                    playing: playing,
                                    size: side,
                                    showTonearm: showTonearm,
                                    onTap: onTap,
                                    onLongPress: onLongPress,
                                    phaseSink: xyCoverSpinPhase,
                                  ),
                                  _ => _buildClassic(side),
                                },
                        ),
                      ),
                    ),
                    if (item != null && showCoverExtras)
                      Positioned(
                        top: side + 43,
                        // 与封面同宽（不再向两侧溢出 28dp），歌词不贴屏边。
                        left: 0,
                        right: 0,
                        height: lyricArea,
                        // RepaintBoundary 隔离迷你歌词层：换行重建与
                        // AnimatedSize/AnimatedSwitcher 动画只重绘本层，
                        // 不与封面动画层互相污染。
                        child: RepaintBoundary(
                          child: AbsorbPointer(
                            child: _MiniLyrics(
                              item: item!,
                              offsetTenths: offsetTenths,
                              maxRows: miniLyricRows,
                              miniLyricsActive: miniLyricsActive,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            // 横屏：收藏按钮悬停在封面右上方（唯一的横屏收藏入口），
            // 放在外层全屏 Stack 里定位，不叠在封面图上、也可正常命中点击。
            // 黑胶样式的唱针配重块会伸出盘面上方约 5.4% 边长，按钮需整体
            // 让出唱针区域；矮横屏上方空间不足时退到封面左上侧留白处，
            // 保证任何封面样式（方形/圆形/黑胶）都不与封面或唱针重叠。
            if (item != null && landscape)
              () {
                final coverTop = (constraints.maxHeight - side) / 2;
                final coverLeft = (constraints.maxWidth - side) / 2;
                // 唱针伸出盘面上方的高度（非黑胶样式只需常规间隙）。
                final armClear = style == PlayerCoverStyle.vinyl && showTonearm
                    ? side * .056 + 6
                    : 10.0;
                final aboveTop = coverTop - armClear - 38;
                if (aboveTop >= 8) {
                  return Positioned(
                    top: aboveTop,
                    left: coverLeft + side - 38,
                    child: _LandscapeCoverFavorite(item: item!),
                  );
                }
                return Positioned(
                  top: math.max(8, coverTop - 38),
                  left: math.max(2, coverLeft - 44),
                  child: _LandscapeCoverFavorite(item: item!),
                );
              }(),
          ],
        );
      },
    );
  }

  Widget _buildClassic(double side) {
    return Semantics(
      button: onTap != null,
      label: onTap == null ? null : '显示歌词',
      child: Container(
        width: side,
        height: side,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(24),
          boxShadow: const [
            BoxShadow(
              color: Color(0x99000000),
              blurRadius: 44,
              spreadRadius: -8,
              offset: Offset(0, 24),
            ),
          ],
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(24),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            child: _cover(side, radius: 24),
          ),
        ),
      ),
    );
  }

  Widget _buildCircle(bool playing, double side) {
    return Semantics(
      button: onTap != null,
      label: onTap == null ? null : '显示歌词',
      child: Container(
        width: side,
        height: side,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Color(0x99000000),
              blurRadius: 44,
              spreadRadius: -8,
              offset: Offset(0, 24),
            ),
          ],
        ),
        child: SpinningCover(
          playing: playing,
          period: const Duration(seconds: 25),
          // 相位回写给形变转场层：收起时飞行层的圆图按同一角度接着转。
          phaseSink: xyCoverSpinPhase,
          child: Material(
            color: Colors.transparent,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              onLongPress: onLongPress,
              child: _cover(side, radius: side / 2),
            ),
          ),
        ),
      ),
    );
  }

  Widget _cover(double size, {required double radius, int? cacheWidth}) {
    final current = item;
    if (current == null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: const ColoredBox(
          color: Color(0xFF272A31),
          child: Center(
            child: Icon(Icons.music_note_rounded, color: Colors.white54),
          ),
        ),
      );
    }
    return CoverImage(
      songPath: current.path,
      imageUrl: resolveOnlineCoverUrl(current.coverUrl, current.path),
      width: size,
      height: size,
      radius: radius,
      cacheWidth: cacheWidth,
      highQuality: true,
      icon: Icons.music_note_rounded,
    );
  }
}

/// 横屏封面右上角的收藏按钮：深色半透明圆底保证在亮色封面上也可见。
class _LandscapeCoverFavorite extends ConsumerWidget {
  const _LandscapeCoverFavorite({required this.item});

  final QueueItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isFav = ref.watch(favoritesProvider).contains(item.path);
    return IconButton(
      tooltip: isFav ? '取消收藏' : '收藏',
      icon: Icon(
        isFav ? Icons.favorite : Icons.favorite_border,
        // 收藏状态使用固定红色，不随用户自定义主题色变化。
        color: isFav ? const Color(0xFFEC4141) : Colors.white,
        size: 20,
      ),
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: .32),
        foregroundColor: Colors.white,
        minimumSize: const Size(38, 38),
        padding: EdgeInsets.zero,
      ),
      onPressed: () => ref
          .read(favoritesProvider.notifier)
          .toggle(item.path, song: FavoriteSongSnapshot.fromQueueItem(item)),
    );
  }
}

/// 匀速旋转容器：播放时转、暂停时停在当前角度；换歌时由父级的
/// ValueKey 触发重建，角度自然归零。手势命中区域不受旋转影响。
///
/// 转场复用：形变转场层的封面飞行层也用它绘制旋转（圆形样式）。飞行层
/// 是新的 State，若一律从 0 度起转，收起转场时详情页封面已经转了任意
/// 角度，封面会在动画开始的一帧「跳角度」。为此提供 [initialPhase]
/// （挂载时接续相位）与 [phaseSink]（详情页封面把实时相位回写
/// `xyCoverSpinPhase`，飞行层据此接续）。
class SpinningCover extends StatefulWidget {
  const SpinningCover({
    super.key,
    required this.child,
    required this.playing,
    this.period = const Duration(seconds: 25),
    this.initialPhase = 0,
    this.phaseSink,
  });

  final Widget child;
  final bool playing;
  final Duration period;

  /// 起转相位（0~1 为一圈）。
  final double initialPhase;

  /// 相位回写目标，详见类文档。
  final ValueNotifier<double>? phaseSink;

  @override
  State<SpinningCover> createState() => SpinningCoverState();
}

class SpinningCoverState extends State<SpinningCover>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.period,
    value: widget.initialPhase % 1.0,
  );

  @override
  void initState() {
    super.initState();
    _controller.addListener(_writePhase);
    if (widget.playing) _controller.repeat();
  }

  @override
  void didUpdateWidget(SpinningCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing == oldWidget.playing) return;
    if (widget.playing) {
      _controller.repeat();
    } else {
      // stop() 保留当前角度，恢复播放时从停住的位置继续转。
      _controller.stop();
    }
  }

  /// 把相位写回 [SpinningCover.phaseSink]（值未变不通知）。Ticker 阶段
  /// 写入，不会在 build 中触发 markNeedsBuild。
  void _writePhase() {
    final sink = widget.phaseSink;
    if (sink == null) return;
    final phase = _controller.value % 1.0;
    if (sink.value == phase) return;
    sink.value = phase;
  }

  @override
  void dispose() {
    _controller.removeListener(_writePhase);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) => Transform.rotate(
        angle: _controller.value * 2 * math.pi,
        child: child,
      ),
      // 【性能关键】盘面+标签包内层 RepaintBoundary：子树内容恒定（旋转
      // 只改 transform），Impeller 把它缓存成纹理后每帧只做一次纹理变换
      // 合成；没有这层边界时，旋转每帧重录重绘整棵子树——盘面径向渐变、
      // ~36 圈音轨细环、封面 ColorFiltered 的 saveLayer 全部逐帧重跑，
      // 中低端 GPU（华为/vivo 实测）直接持续掉帧。切歌时 CoverImage 变化
      // 会自动触发该边界重缓存，无需手动失效。
      child: RepaintBoundary(child: widget.child),
    );
  }
}

/// 沉浸式封面页（参考 MusicFree）：屏宽方形清晰封面铺在内容区顶部，
/// 底部渐隐融入模糊背景，下方保留迷你歌词。点击封面切换歌词页。
class _ImmersiveCoverPage extends StatelessWidget {
  const _ImmersiveCoverPage({
    this.item,
    required this.offsetTenths,
    this.onTap,
    this.onLongPress,
    this.miniLyricRows = 2,
    this.miniLyricReserveRows = 2,
    this.miniLyricsActive = true,
  });

  final QueueItem? item;
  final int offsetTenths;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 迷你歌词当前展示行数（沉浸模式播放栏隐藏 4 行、弹出 2 行）。
  final int miniLyricRows;

  /// 迷你歌词展示区预留行数：沉浸模式恒按 4 行预留，播放栏弹出
  /// 收为 2 行时封面不随之抖动。
  final int miniLyricReserveRows;

  /// 迷你歌词逐字推进是否可见（歌词页在前时传 false 停 Ticker）。
  final bool miniLyricsActive;

  @override
  Widget build(BuildContext context) {
    final current = item;
    final lyricArea = _MiniLyrics.heightFor(miniLyricReserveRows);
    return LayoutBuilder(
      builder: (context, constraints) {
        // 封面尽量铺满内容区宽度（MusicFree 的沉浸式封面高=屏宽），
        // 但要给迷你歌词留出空间（展示区 + 12dp 余量）；空间不足
        // 时按高度收缩。
        final side = math.min(
          constraints.maxWidth,
          math.max(80.0, constraints.maxHeight - (lyricArea + 12)),
        );
        return Column(
          children: [
            // 透明手势占位：尺寸与封面一致，迷你歌词位置稳定；封面本体
            // 由外层 Stack 的 _ImmersiveTopCover 绘制（铺到屏幕顶端），
            // 整页只有一份封面裁切。
            Semantics(
              button: onTap != null,
              label: onTap == null ? null : '显示歌词',
              child: SizedBox(
                width: side,
                height: side,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(onTap: onTap, onLongPress: onLongPress),
                ),
              ),
            ),
            if (current != null)
              SizedBox(
                height: lyricArea,
                // 左右各留 26dp：歌词不贴屏幕两侧，长句换行更从容。
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 26),
                  child: AbsorbPointer(
                    child: _MiniLyrics(
                      item: current,
                      offsetTenths: offsetTenths,
                      maxRows: miniLyricRows,
                      miniLyricsActive: miniLyricsActive,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 详情页封面样式层的显现开关。
///
/// 播放栏 → 详情页的形变转场期间，封面视觉由转场层的封面飞行层提供
/// （圆角方图，形态与详情页更多菜单的封面卡一致）；本页的封面样式
/// （黑胶盘、圆图、直角沉浸式、24 圆角方图，以及唱臂/反光等样式装饰）
/// 只在封面飞到详情页既定位置、动画落定前的一段才渐显，落定即完全显现。
/// 显现度来源是 [xyPlayerPageCoverReveal]：无转场时恒为 1，直接透传子节点
/// （不额外付一层 Opacity 合成开销）。
class _CoverStyleReveal extends StatelessWidget {
  const _CoverStyleReveal({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: xyPlayerPageCoverReveal,
      child: child,
      builder: (context, reveal, child) =>
          reveal >= 1 ? child! : Opacity(opacity: reveal, child: child),
    );
  }
}

/// 沉浸式封面铺在标题下方，渐隐方向随屏幕布局变化。
class _ImmersiveTopCover extends StatelessWidget {
  const _ImmersiveTopCover({
    required this.item,
    required this.width,
    this.height,
    this.fadeTowardLyrics = false,
    this.coverHidden = false,
    this.coverAnchorKey,
  });

  final QueueItem item;
  final double width;
  final double? height;
  final bool fadeTowardLyrics;

  /// 预览层隐藏封面：保留同尺寸透明占位（放大层提供封面视觉）。
  final bool coverHidden;

  /// 封面占位锚点：拖动预览时读取封面最终矩形，与放大层目标对齐。
  final GlobalKey? coverAnchorKey;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      key: coverAnchorKey,
      width: width,
      height: height ?? width,
      child: coverHidden
          ? const SizedBox.shrink()
          // 沉浸式封面同样是“封面样式”，转场期间由飞行层持有封面视觉，
          // 落定前才渐显，避免动画过程中详情页顶部已经铺上封面图。
          : _CoverStyleReveal(
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (bounds) {
                  final gradient = fadeTowardLyrics
                      ? const LinearGradient(
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                          colors: [
                            Colors.white,
                            Colors.white,
                            Color(0xB3FFFFFF),
                            Color(0x26FFFFFF),
                            Colors.transparent,
                          ],
                          stops: [0, .54, .72, .89, 1],
                        )
                      : const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.white,
                            Colors.white,
                            Colors.transparent,
                          ],
                          stops: [0, .62, 1],
                        );
                  return gradient.createShader(bounds);
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CoverImage(
                      songPath: item.path,
                      imageUrl: resolveOnlineCoverUrl(item.coverUrl, item.path),
                      width: width,
                      height: height ?? width,
                      radius: 0,
                      highQuality: true,
                      icon: Icons.music_note_rounded,
                    ),
                    // 顶部可读性渐变（标题文字浮在封面上）。
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0x59000000), Colors.transparent],
                          stops: [0, .28],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

/// 黑胶唱片封面（参考 BakaMusic）：旋转唱片（盘面纹理 + 61.8% 标签，
/// 对齐网易手机版无中心孔）。公开给播放栏预览层复用：展开/收起动画中
/// 放大层必须绘制完整黑胶（盘体镶封面），否则收口瞬间与真实页「分家」。
class VinylCover extends StatelessWidget {
  const VinylCover({
    super.key,
    this.item,
    required this.playing,
    required this.size,
    this.showTonearm = true,
    this.onTap,
    this.onLongPress,
    this.initialPhase = 0,
    this.phaseSink,
  });

  final QueueItem? item;
  final bool playing;
  final double size;
  final bool showTonearm;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 盘面起转相位（0~1 为一圈）：形变转场层复用本组件时接续详情页
  /// 封面当前角度，收起瞬间盘面不跳角度。语义见 [SpinningCover]。
  final double initialPhase;

  /// 盘面相位回写目标，语义见 [SpinningCover]。
  final ValueNotifier<double>? phaseSink;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: onTap != null,
      label: onTap == null ? null : '显示歌词',
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 防御非正方形父级约束（转场中间帧/外部容器可能给矩形）：
          // 盘面与唱臂按内切正方形绘制并居中，任何输入矩形都只等比缩放，
          // 不会把唱片拉成椭圆（用户实测黑胶盘面/唱臂变形、比例失调）。
          final bounded =
              constraints.hasBoundedWidth && constraints.hasBoundedHeight;
          final boxWidth = bounded && constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : size;
          final boxHeight = bounded && constraints.maxHeight.isFinite
              ? constraints.maxHeight
              : size;
          final side = math.min(boxWidth, boxHeight);
          return SizedBox(
            width: side,
            height: side,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // 投影固定在屏幕空间：真实黑胶的投影由固定光源决定，始终朝
                // 下方，不随盘面旋转。此前阴影包在旋转子树内，模糊黑影随
                // 盘 24 秒一圈游走（Skia 模糊层的 saveLayer 边界是方形），
                // 表现为唱片外围一块边界可见的方形浅黑模糊。
                // 【独立边界】44px 高斯模糊是整棵封面子树最贵的单次栅格化，
                // 必须有专属 RepaintBoundary：否则旋转层每帧重绘会冒泡到
                // 外层边界（7818），把这份静态投影也拖着重栅格化（华为/vivo
                // 实测黑胶播放期间持续掉帧的主因，多机型复现）。
                RepaintBoundary(
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Color(0xB2000000),
                          blurRadius: 44,
                          spreadRadius: -10,
                          offset: Offset(0, 22),
                        ),
                      ],
                    ),
                    // 唱片本体：播放时 24 秒匀速转一圈，暂停时停住。
                    child: SpinningCover(
                      playing: playing,
                      period: const Duration(seconds: 24),
                      initialPhase: initialPhase,
                      phaseSink: phaseSink,
                      child: CustomPaint(
                        size: Size.square(side),
                        painter: _VinylDiscPainter(),
                        child: Center(
                          child: _VinylLabel(item: item, size: side),
                        ),
                      ),
                    ),
                  ),
                ),
                // 扇形高光固定在屏幕空间（光源不随唱片旋转），叠加在盘面之上。
                Positioned.fill(
                  child: IgnorePointer(
                    // 静态绘制层同样给独立边界，旋转重绘不再拖累它。
                    child: RepaintBoundary(
                      child: CustomPaint(painter: _VinylSheenPainter()),
                    ),
                  ),
                ),
                // 唱针（复刻 BakaMusic 经典款）：播放 -12 度搭在盘缘内侧，
                // 暂停 -20 度悬在盘缘外，720ms 回弹过渡；不拦截点击。
                if (showTonearm)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: RepaintBoundary(
                        child: VinylTonearm(playing: playing),
                      ),
                    ),
                  ),
                // 手势层盖在最上，避免旋转层干扰点击。
                Positioned.fill(
                  child: InkWell(onTap: onTap, onLongPress: onLongPress),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 黑胶标签区：61.8% 直径的深色圆底 + 92% 封面（对齐网易手机版，
/// 无中心孔）。
class _VinylLabel extends StatelessWidget {
  const _VinylLabel({required this.item, required this.size});

  final QueueItem? item;
  final double size;

  @override
  Widget build(BuildContext context) {
    final label = size * .618;
    final current = item;
    return SizedBox(
      width: label,
      height: label,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 标签圆底（移除深色环，消除封面外圈黑边）。
          DecoratedBox(
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: Color(0xFF1A1A1E),
            ),
          ),
          // 封面（92%）叠一层轻微压暗/提饱和，模拟唱片印刷质感。
          SizedBox(
            width: label * .92,
            height: label * .92,
            child: current == null
                ? const Center(
                    child: Icon(
                      Icons.music_note_rounded,
                      color: Colors.white54,
                    ),
                  )
                : ClipOval(
                    // 压暗层：与原 ColorFilter.matrix(RGB×0.9) 视觉等效
                    // （该矩阵只做线性压暗，无跨通道混合，不提饱和），但
                    // 纯色透明叠加不产生 saveLayer——ColorFiltered 在
                    // Impeller 下每次重栅格化都要开离屏层，是黑胶缓存
                    // 重建（切歌/内存压力逐出纹理）时的单帧大头。
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CoverImage(
                          songPath: current.path,
                          imageUrl: resolveOnlineCoverUrl(
                            current.coverUrl,
                            current.path,
                          ),
                          width: label * .92,
                          height: label * .92,
                          radius: label * .46,
                          highQuality: true,
                          icon: Icons.music_note_rounded,
                        ),
                        const IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(0x1A000000),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 黑胶盘面：径向渐变底色 + 密集音轨环 + 斜向高光 + 边缘描边。
class _VinylDiscPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final side = size.width;
    final center = Offset(side / 2, side / 2);
    final radius = side / 2;

    // 盘面底色（BakaMusic：中心 #111 → 52% #080808 → 边缘 #171717）。
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0xFF111111), Color(0xFF080808), Color(0xFF171717)],
          stops: [0, .52, 1],
        ).createShader(Offset.zero & size),
    );

    // 音轨环：从标签外缘到盘沿，每 3.5px 一圈 1px 细环。
    final groove = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x0DFFFFFF);
    for (var r = radius * .36; r < radius * .99; r += 3.5) {
      canvas.drawCircle(center, r, groove);
    }

    // 高光不画在旋转层：真实黑胶的反光来自固定光源与音轨衍射，
    // 在唱片上呈现为固定的扇形亮区（见 _VinylSheenPainter），随盘面
    // 一起旋转的线性高光会显得“反光跟着唱片转”，不自然。

    // 边缘 1px 白描边（移除内侧压暗环，消除内圈黑边）。
    canvas.drawCircle(
      center,
      radius - .5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0x14FFFFFF),
    );
  }

  @override
  bool shouldRepaint(covariant _VinylDiscPainter oldDelegate) => false;
}

/// 黑胶扇形高光：固定在屏幕空间的两个对称楔形亮区（左上/右下对角）。
/// 细密音轨像衍射光栅一样把光源反射成沿径向的扇形光芒，只出现在
/// 标签外侧的音轨环带上，且不随唱片旋转。
class _VinylSheenPainter extends CustomPainter {
  const _VinylSheenPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.width;
    final center = Offset(side / 2, side / 2);
    final radius = side / 2;
    final labelRadius = side * .618 / 2;

    // 角度渐变（屏幕坐标 0°=右、90°=下）：两峰相差 180°，峰位在 45°
    // （右下）/225°（左上）对角，各宽约 60°，对应左上光源的衍射反射。
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = radius - labelRadius
      ..blendMode = BlendMode.plus
      ..shader = const SweepGradient(
        colors: [
          Color(0x00FFFFFF),
          Color(0x22FFFFFF),
          Color(0x00FFFFFF),
          Color(0x00FFFFFF),
          Color(0x22FFFFFF),
          Color(0x00FFFFFF),
        ],
        stops: [.04, .125, .21, .54, .625, .71],
      ).createShader(Offset.zero & size);
    canvas.drawCircle(center, (radius + labelRadius) / 2, paint);
  }

  @override
  bool shouldRepaint(covariant _VinylSheenPainter oldDelegate) => false;
}

/// 歌词换行提前量：进度 tick 与滚动动画叠加会造成视觉滞后，
/// 居中歌词与迷你歌词共用同一提前量保证换行同步。
const double kLyricLeadSeconds = .22;

class _MiniLyrics extends ConsumerWidget {
  const _MiniLyrics({
    required this.item,
    required this.offsetTenths,
    this.maxRows = 2,
    this.miniLyricsActive = true,
  });

  final QueueItem item;
  final int offsetTenths;

  /// 迷你歌词逐字推进是否可见：歌词页在前时封面页（含迷你歌词）被盖住，
  /// 活动行逐字 Ticker 不可见仍空转，传 false 停掉（隐藏页 60fps 空转）。
  final bool miniLyricsActive;

  /// 展示的最大行数（按视觉行计，歌词与翻译各占一行）：普通页面 2 行；
  /// 沉浸模式（播放栏隐藏）4 行，播放栏弹出（上浮动画）时回落 2 行，
  /// 自动隐藏后恢复 4 行。因此有翻译时 4 行窗口只放得下当前句 + 下一句。
  final int maxRows;

  /// 翻译跟随歌词展示的字号上限：超过则只显示歌词行，避免展示区
  /// 被小字挤满。
  static const double _singleLineThreshold = 20;

  /// 迷你歌词展示区高度：2 行 78dp、4 行 144dp。父容器按「预留行数」
  /// 取用，保证沉浸模式下播放栏弹出/隐藏时封面不随歌词行数抖动。
  static double heightFor(int rows) => rows >= 4 ? 144 : 78;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fontSize = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.miniLyricFontSize ?? 14.0,
      ),
    );
    final embedded = item.lyricsRaw?.trim() ?? '';
    if (embedded.isNotEmpty) {
      return _buildAsync(
        ref,
        ref.watch(embeddedLyricsProvider(embedded)),
        fontSize,
      );
    }
    if (item.pluginId != null && !item.lyricsAttempted) {
      return _message('正在获取歌词…', fontSize);
    }
    if (item.pluginId != null) {
      return _message('暂无歌词', fontSize);
    }
    return _buildAsync(ref, ref.watch(songLyricsProvider(item.path)), fontSize);
  }

  Widget _buildAsync(
    WidgetRef ref,
    AsyncValue<List<LyricLine>> lyrics,
    double fontSize,
  ) {
    // 逐字渲染与颜色跟随歌词设置（与歌词页同一套配置）。
    final effectMode = ref.watch(
      settingsProvider.select(
        (value) =>
            value.valueOrNull?.lyricWordEffectMode ??
            LyricWordEffectMode.progressive,
      ),
    );
    final playedColor = Color(
      ref.watch(
        settingsProvider.select(
          (value) =>
              value.valueOrNull?.playerLyricPlayedColor ??
              kDefaultPlayerLyricPlayedColor,
        ),
      ),
    );
    final unplayedColor = Color(
      ref.watch(
        settingsProvider.select(
          (value) =>
              value.valueOrNull?.playerLyricUnplayedColor ??
              kDefaultPlayerLyricUnplayedColor,
        ),
      ),
    );
    // 逐字发光开关：默认关闭，保持历史纯色观感。
    final glow = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.lyricGlowEnabled ?? false,
      ),
    );
    return lyrics.when(
      loading: () => _message('正在获取歌词…', fontSize),
      error: (_, _) => _message('暂无歌词', fontSize),
      data: (lines) {
        if (lines.isEmpty) return _message('暂无歌词', fontSize);
        // 与歌词页同策略：select 活动行索引，position 10Hz 更新只在
        // 换行时触发本组件重建。
        final raw = ref.watch(
          playerProvider.select(
            (state) => lines.lastIndexWhere(
              (line) =>
                  line.time <=
                  applyLyricsOffset(state.position, offsetTenths) +
                      kLyricLeadSeconds,
            ),
          ),
        );
        final active = raw < 0 ? 0 : raw;
        final rows = _collectRows(lines, active, fontSize);
        if (rows.isEmpty) return _message('暂无歌词', fontSize);
        return _surface(
          AnimatedSize(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            alignment: Alignment.center,
            // 换行＝整块歌词向上滚动一行（旧行从上边界滑出、新行从下边界
            // 滑入）。此前用 AnimatedSwitcher + SlideTransition 表达滚动，
            // 但 transitionBuilder 只在 child 入场时求值一次（那时
            // animation.status 恒为 forward），退出方向永远判断不到：
            // 新旧两段同向下移，旧首行被下一行硬切顶替。录屏逐帧即
            // 「先整块下顿约一行、再缓出上滑归位，旧行瞬间消失」。
            child: _MiniLyricRoller(
              contentKey: '${item.path}:$maxRows',
              rows: rows,
              rowBuilder: (row) => _rowText(
                row,
                fontSize,
                effectMode: effectMode,
                playedColor: playedColor,
                unplayedColor: unplayedColor,
                glow: glow,
              ),
            ),
          ),
        );
      },
    );
  }

  /// 收集窗口内的歌词行。歌词与翻译各占一行，按「行」而非「句」控制预算：
  /// - 有翻译（字号 ≤ 阈值且当前句带译文）：4 行窗口 = 当前句 + 下一句
  ///   （各含歌词与翻译，共 4 行）；2 行窗口 = 仅当前句（歌词 + 翻译）。
  /// - 无翻译：4 行窗口 = 上一行 + 当前行 + 下两行；2 行窗口 = 当前 + 下一行。
  List<_MiniLyricRow> _collectRows(
    List<LyricLine> lines,
    int active,
    double fontSize,
  ) {
    final showTranslation = fontSize <= _singleLineThreshold;
    final activeHasTranslation =
        showTranslation && lines[active].translation.trim().isNotEmpty;
    // 有翻译时窗口从当前句起算（上一句不占额度），无翻译时保留上一句做上下文。
    final start = activeHasTranslation
        ? active
        : (maxRows >= 4 ? math.max(0, active - 1) : active);
    final rows = <_MiniLyricRow>[];
    var used = 0;
    for (var i = start; i < lines.length; i++) {
      final text = lines[i].text.trim();
      if (text.isEmpty) continue;
      final translation = showTranslation ? lines[i].translation.trim() : '';
      // 歌词恒占 1 行；有译文再加 1 行，超出窗口预算即停止。
      final cost = translation.isEmpty ? 1 : 2;
      if (used + cost > maxRows) break;
      used += cost;
      rows.add(
        _MiniLyricRow(
          text: text,
          isActive: i == active,
          line: lines[i],
          translation: translation,
        ),
      );
    }
    return rows;
  }

  /// 单行渲染：当前行高亮加粗，其余行淡色小字；两者都可在下方跟随
  /// 一行小字翻译（翻译同样占用展示行数）。
  ///
  /// 活动行逐字渲染：与歌词页同一套词级管线（[_TimedLyricText]，
  /// Ticker 帧间插值 + position 校准），颜色/效果模式跟随歌词设置；
  /// 行无词级时间轴或逐字动效关闭时回落静态文本。
  Widget _rowText(
    _MiniLyricRow row,
    double fontSize, {
    required LyricWordEffectMode effectMode,
    required Color playedColor,
    required Color unplayedColor,
    required bool glow,
  }) {
    final isActive = row.isActive;
    final line = row.line;
    final wordTimed =
        isActive &&
        effectMode != LyricWordEffectMode.none &&
        line != null &&
        line.words.isNotEmpty;
    // 迷你区每行高度固定：逐字行用 ClipRect 裁掉超宽换行（与旧
    // maxLines:1 的裁切行为一致），单行时 Align 顶对齐即自然居中。
    final lyric = wordTimed
        ? SizedBox(
            height: fontSize * 1.3,
            child: ClipRect(
              child: Align(
                alignment: Alignment.topCenter,
                child: _TimedLyricText(
                  line: line,
                  offsetTenths: offsetTenths,
                  selected: true,
                  effectMode: effectMode,
                  textAlign: TextAlign.center,
                  baseFontSize: fontSize,
                  playedColor: playedColor,
                  unplayedColor: unplayedColor,
                  glow: glow,
                  active: miniLyricsActive,
                ),
              ),
            ),
          )
        : Text(
            row.text,
            // 当前行换行上限：四行窗口每行单行；两行窗口仅在无翻译且字号
            // 不大时允许软换行（否则「当前行两行 + 翻译 + 下一行」会超出
            // 展示区高度）。
            maxLines:
                isActive &&
                    maxRows <= 2 &&
                    row.translation.isEmpty &&
                    fontSize <= _singleLineThreshold
                ? 2
                : 1,
            softWrap: true,
            overflow: isActive && maxRows <= 2
                ? TextOverflow.clip
                : TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: isActive
                ? TextStyle(
                    color: Colors.white,
                    fontSize: fontSize,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    shadows: [
                      const Shadow(color: Colors.black54, blurRadius: 10),
                      // 非逐字行（无逐字时间戳）拿不到词级进度：按预期，
                      // 激活时整行叠加已播色辉光；逐字行由词级进度驱动，
                      // 不走这段静态样式。
                      if (glow && (line?.words.isEmpty ?? false))
                        Shadow(
                          color: playedColor.withValues(alpha: .65),
                          blurRadius: kLyricGlowBlurRadius,
                        ),
                    ],
                  )
                : TextStyle(
                    color: Colors.white.withValues(alpha: .5),
                    fontSize: fontSize * .82,
                    height: 1.3,
                  ),
          );
    if (row.translation.isEmpty) return lyric;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        lyric,
        const SizedBox(height: 2),
        Text(
          row.translation,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white.withValues(alpha: isActive ? .62 : .4),
            fontSize: fontSize * (isActive ? .78 : .72),
            height: 1.3,
          ),
        ),
      ],
    );
  }

  Widget _message(String text, double fontSize) {
    return _surface(
      Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          color: Colors.white.withValues(alpha: .5),
          fontSize: fontSize,
        ),
      ),
    );
  }

  Widget _surface(Widget child) {
    return Center(child: child);
  }
}

/// 迷你歌词的整块滚动：换行时把「上一窗口」整体上推一步——旧首行从上边界
/// 滑出、新行从下边界滑入，与列表滚动一格的观感一致。
///
/// 不再用 [AnimatedSwitcher]：它的 `transitionBuilder` 在每个 child 入场时
/// 只求值一次，那一刻 `animation.status` 恒为 forward，「退出方向」永远拿不到
/// reverse，新旧两段因此同向位移，旧首行被下一行直接顶替（硬切）。录屏逐帧
/// 即「先整块下顿约一行、再缓出上滑归位，旧行瞬间消失」——方向与真实滚动
/// 相反，且滚完还有残余位移没归零。
class _MiniLyricRoller extends StatefulWidget {
  const _MiniLyricRoller({
    required this.contentKey,
    required this.rows,
    required this.rowBuilder,
  });

  /// 换歌 / 窗口行数变化：内容整体换掉，不做滚动动画。
  final String contentKey;
  final List<_MiniLyricRow> rows;
  final Widget Function(_MiniLyricRow row) rowBuilder;

  @override
  State<_MiniLyricRoller> createState() => _MiniLyricRollerState();
}

class _MiniLyricRollerState extends State<_MiniLyricRoller>
    with SingleTickerProviderStateMixin {
  static const double _rowGap = 3;
  static const Duration _rollDuration = Duration(milliseconds: 260);
  static const Curve _rollCurve = Curves.easeOutCubic;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _rollDuration,
  );

  /// 滚动中的「被推出段」：只保留旧窗口最前面的一两步，用来把旧内容
  /// 送出上边界，滚完即丢（非空即处于滚动过程）。
  ///
  /// 滚动内容＝旧窗口被推出的前几步 + 新窗口全部，绝不能拼「旧窗口全部 +
  /// 新窗口全部」：两个窗口是同一份歌词的滑动窗口，重叠部分会被渲染两遍，
  /// 视口里同一句歌词同时占两行（滚完再被顶掉），逐帧看就是「两句一样的
  /// 歌词一起往上挤、到位后又跳成下一句」，是迷你歌词滚动的抖动来源。
  List<_MiniLyricRow>? _previous;

  /// 上推距离＝被推出行的实测总高。
  double _pushDistance = 0;

  /// 稳态内容高度：滚动期间拿它当视口高度，前后不跳。
  double _steadyHeight = 0;

  bool _rolling = false;
  late List<_MiniLyricRow> _lastRows = widget.rows;
  late String _lastKey = widget.contentKey;

  /// 稳态逐行的实测高度（按行身份缓存）：换行当帧即可算出上推距离并启动
  /// 动画。若等 postFrame 回调再启动，「新窗口内容已就位、位移仍是 0」的
  /// 中间态会先渲染一帧——录屏里每次换行前的那一下闪烁就是这么来的。
  final Map<Object, double> _rowHeights = <Object, double>{};

  /// 行身份：歌词行对象在同一份歌词里唯一，跨窗口复用同一实例；
  /// 必须连 [isActive] 一起作为身份——同一句歌词「活动态」与「非活动态」
  /// 字号不同、行高也不同，只按行对象缓存会互相覆盖。
  Object _rowId(_MiniLyricRow row) => row.line == null
      ? '${row.text}|${row.translation}|${row.isActive}'
      : (row.line!, row.isActive);

  /// 上推距离＝被推出各行的实测高度之和（含行间距）。
  double _distanceFor(List<_MiniLyricRow> rows, int steps) {
    var sum = 0.0;
    for (var i = 0; i < steps && i < rows.length; i++) {
      final height = _rowHeights[_rowId(rows[i])];
      if (height == null) return 0;
      sum += height + _rowGap;
    }
    return sum;
  }

  @override
  void initState() {
    super.initState();
    _lastRows = widget.rows;
    _lastKey = widget.contentKey;
    _controller.addStatusListener(_onStatus);
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_onStatus);
    _controller.dispose();
    super.dispose();
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || !mounted) return;
    _rolling = false;
    setState(() {
      _previous = null;
      _pushDistance = 0;
    });
  }

  @override
  void didUpdateWidget(_MiniLyricRoller oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = _lastRows;
    final contentChanged = widget.contentKey != _lastKey;
    _lastRows = widget.rows;
    _lastKey = widget.contentKey;
    if (contentChanged) _rowHeights.clear();
    // 滚动过程中又换行（极少数短句）：让本步走完，结束后按最新窗口收敛。
    if (_rolling) return;
    final steps = contentChanged ? 0 : _stepsFor(previous, widget.rows);
    if (steps <= 0) {
      _previous = null;
      _pushDistance = 0;
      return;
    }
    _previous = steps >= previous.length
        ? previous
        : previous.sublist(0, steps);
    // 行高已缓存（稳态期测过）：本帧直接给出位移并起动画，不经历位移为 0
    // 的中间帧；测不到时才退回 postFrame 兜底（[_onHeadMeasured]）。
    final distance = _distanceFor(previous, steps);
    if (distance > .5) {
      _pushDistance = distance;
      _rolling = true;
      _controller.forward(from: 0);
    } else {
      _pushDistance = 0;
    }
  }

  /// 新窗口首行落在上一窗口的第几行（1..3）；对不上说明是跳转/回退，不滚动。
  int _stepsFor(List<_MiniLyricRow> previous, List<_MiniLyricRow> next) {
    if (previous.length < 2 || next.isEmpty) return 0;
    for (var i = 1; i <= 3 && i < previous.length; i++) {
      if (_sameRow(previous[i], next.first)) return i;
    }
    return 0;
  }

  bool _sameRow(_MiniLyricRow a, _MiniLyricRow b) =>
      a.text == b.text && a.translation == b.translation;

  /// 推出段实测完成：拿到位移再开动画，避免用估算值跳动。
  void _onHeadMeasured(double height) {
    if (!mounted || _rolling || _previous == null) return;
    if (height <= .5) {
      _rolling = false;
      setState(() {
        _previous = null;
        _pushDistance = 0;
      });
      return;
    }
    _rolling = true;
    // 上推段高度不含它自己末尾的行间距，补上 [_rowGap] 才能让新窗口首行
    // 精确落到视口顶部（少算这一段，收尾会整体错位 3dp 再跳一下）。
    setState(() => _pushDistance = height + _rowGap);
    _controller.forward(from: 0);
  }

  List<Widget> _rows(
    List<_MiniLyricRow> rows,
    String tag, {
    int start = 0,
    int? end,
    bool leadingGap = false,
    bool measure = false,
  }) {
    final widgets = <Widget>[];
    final stop = end ?? rows.length;
    for (var i = start; i < stop; i++) {
      if (i > start || leadingGap) {
        widgets.add(const SizedBox(height: _rowGap));
      }
      Widget child = widget.rowBuilder(rows[i]);
      if (measure) {
        final id = _rowId(rows[i]);
        child = _HeightProbe(
          onHeight: (height) {
            if (height > .5) _rowHeights[id] = height;
          },
          child: child,
        );
      }
      widgets.add(
        KeyedSubtree(
          key: ValueKey('$tag:$i:${rows[i].text}:${rows[i].isActive}'),
          child: child,
        ),
      );
    }
    return widgets;
  }

  @override
  Widget build(BuildContext context) {
    final previous = _previous;
    if (previous == null) {
      return _HeightProbe(
        onHeight: (height) => _steadyHeight = height,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _rows(widget.rows, 'n', measure: true),
        ),
      );
    }
    // 上推段只有被推出视口的那几步，新窗口整体接在它后面：位移走完后，
    // 视口顶部正好是新窗口首行，与稳态像素一致，收尾不会再有一下位移动画。
    Widget head = Column(
      mainAxisSize: MainAxisSize.min,
      children: _rows(previous, 'p'),
    );
    if (_pushDistance <= 0) {
      // 行高缓存缺失时的兜底：测完当帧再起动画。
      head = _HeightProbe(onHeight: _onHeadMeasured, child: head);
    }
    return ClipRect(
      child: SizedBox(
        height: _steadyHeight > 0 ? _steadyHeight : null,
        child: OverflowBox(
          alignment: Alignment.topCenter,
          minHeight: 0,
          maxHeight: double.infinity,
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              final t = _rollCurve.transform(_controller.value);
              return Transform.translate(
                offset: Offset(0, -_pushDistance * t),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    head,
                    ..._rows(widget.rows, 'n', leadingGap: true),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 帧末回传子树高度：滚动位移按实测行高计算，不依赖字号/翻译行数推算。
class _HeightProbe extends StatefulWidget {
  const _HeightProbe({required this.onHeight, required this.child});

  final ValueChanged<double> onHeight;
  final Widget child;

  @override
  State<_HeightProbe> createState() => _HeightProbeState();
}

class _HeightProbeState extends State<_HeightProbe> {
  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(_HeightProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    _schedule();
  }

  void _schedule() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) widget.onHeight(box.size.height);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 迷你歌词单行数据：一行歌词，可携带随行小字翻译（翻译另占一行）。
/// [line] 保留原始行引用：活动行逐字渲染需要词级时间轴（words）。
class _MiniLyricRow {
  const _MiniLyricRow({
    required this.text,
    required this.isActive,
    this.line,
    this.translation = '',
  });

  final String text;
  final bool isActive;

  /// 原始歌词行（含词级时间轴）；迷你歌词自建行时可为 null。
  final LyricLine? line;
  final String translation;
}

class _LyricsView extends ConsumerStatefulWidget {
  const _LyricsView({
    super.key,
    required this.item,
    required this.offsetTenths,
    this.onLinkLyrics,
    this.showLyrics = true,
    this.immersive = false,
  });
  final QueueItem item;
  final int offsetTenths;

  /// 歌词页是否当前展示页（PageView 第二页）：封面页在前时歌词页被盖住
  /// 但仍常驻树上，活动行逐字 Ticker 不可见空转——传 false 停 Ticker。
  final bool showLyrics;
  final bool immersive;

  /// 歌词页“暂无歌词”空态下的快捷关联歌词回调。
  final VoidCallback? onLinkLyrics;

  @override
  ConsumerState<_LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends ConsumerState<_LyricsView>
    with
        AutomaticKeepAliveClientMixin<_LyricsView>,
        SingleTickerProviderStateMixin {
  final ScrollController _scrollController = ScrollController(keepScrollOffset: false);
  final Map<int, GlobalKey> _lineKeys = {};
  bool _scrollScheduled = false;
  int _pendingScrollTarget = -1;
  bool _userScrolling = false;
  bool _showReturnToActive = false;
  Timer? _resumeAutoScrollTimer;
  List<LyricLine> _latestLines = const [];

  /// 行位置实测表：`index -> (行内容顶端相对滚动内容坐标, 行高)`。
  /// 由 [_MeasuredLyricLine] 在帧末测量后回填，滚动落位一律以此为准
  /// （不再依赖 GlobalKey + getOffsetToReveal）。
  final Map<int, (double, double)> _lineLayouts = {};

  /// 上一次已发起滚动的活动行：用于判断换行方向（只有下行才做拽动跟随）。
  int _lastScrolledActive = -1;

  /// 上一次已知的播放进度：与本次差值 > 1.2s 视为 seek / 切歌跳变，
  /// 此时瞬时重排，不做滚动动画。
  double _lastPosition = 0;

  /// 下一次落位跳过动画（瞬时跳转），用于 seek / 切歌的跳变。
  bool _skipAnimationOnce = false;

  // ---- 换行「拽动跟随」（下行时逐行延迟追随，避免整块硬移）----
  bool _pullActive = false;
  int _pullAnchor = 0;
  double _pullDistance = 0;
  int _pullDelayMs = 50;
  final Map<int, double> _pullOffsets = {};
  final ValueNotifier<int> _pullRevision = ValueNotifier<int>(0);
  late final Ticker _pullTicker;

  /// 目标行尚未构建（[ListView.builder] 懒构建，换歌/首次进入时远处目标行
  /// 还没布局）时先按整首比例落位，随后重试精确校正的次数上限，防止极端
  /// 情况下每帧无限重试。
  int _alignRetry = 0;

  /// 尚未完成首次落位：此时整层不可见。
  ///
  /// 首次进入歌词页、换歌（外层按曲目换 key，state 会重建）时，列表首帧
  /// 必然停在 offset 0（顶部），要等下一帧才落到当前行；这段「从顶部跳到
  /// 中部」的中间态如果可见，就是用户看到的瞬间闪屏。落位完成前保持透明，
  /// 落位后一次性揭示，中间态永远不呈现。
  bool _awaitingAlign = true;
  Timer? _alignFallbackTimer;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _pullTicker = createTicker(_onPullTick);
    _startAlignFallback();
  }

  @override
  void didUpdateWidget(_LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.showLyrics && widget.showLyrics) {
      // 封面页 → 歌词页：视口可能还停在旧位置（切页过渡帧里 ScrollPosition
      // 被换挂、用户此前手动滚过、或切页期间发生过 seek / 换歌），必须按
      // 当前进度重算目标行，并重新走一次「不可见阶段瞬时落位」。
      //
      // 早期实现只重置重试计数就调 [_align]，目标行仍沿用 [_pendingScrollTarget]：
      // 切页窗口内一旦有跳变（seek），视口会停在旧行，随后被 [_finishAlign]
      // 原样揭示——这就是「封面↔歌词切换期间拖动进度条、歌词不回滚」的高发路径。
      _alignRetry = 0;
      // 进入歌词页是用户明确的查看意图，优先于「手动滚动暂停自动跟随」锁，
      // 否则落位会被整段跳过，只能等 _handleScrollNotification 里的 10min 兜底。
      _userScrolling = false;
      _resumeAutoScrollTimer?.cancel();
      _showReturnToActive = false;
      _lastScrolledActive = -1;
      _skipAnimationOnce = false;
      _cancelPull();
      final playback = ref.read(playerProvider);
      final position = playback.current?.path == widget.item.path ? playback.position : 0.0;
      _lastPosition = position;
      final lines = _latestLines;
      if (lines.isNotEmpty) {
        final idx = lines.lastIndexWhere(
          (line) =>
              line.time <=
              applyLyricsOffset(
                    position,
                    widget.offsetTenths,
                  ) +
                  kLyricLeadSeconds,
        );
        _pendingScrollTarget = idx < 0 ? 0 : idx;
        // 落位完成前整层透明（[_awaitingAlign]），避免看到列表从旧位置跳到
        // 当前行；兜底定时器同时重挂，防止拿不到 clients 时歌词层永远透明。
        // 歌词尚未加载（lines 为空）时不进这个窗口：否则 [_finishAlign] 会
        // 立刻揭示，随后首次落位反倒变成 550ms 动画，出现「从顶部滚下来」。
        _awaitingAlign = true;
        _startAlignFallback();
      }
      _align();
    }
    if (oldWidget.item.path != widget.item.path) {
      _pendingScrollTarget = -1;
      _userScrolling = false;
      // 手动滚动的「暂停自动跟随」锁（见 _handleScrollNotification 的
      // 10min 兜底）必须随换歌一并解除，否则换歌后自动跟随仍被锁住，
      // 歌词停在旧曲尾不回位；返回按钮也要同步隐藏。
      _resumeAutoScrollTimer?.cancel();
      if (_showReturnToActive && mounted) {
        setState(() => _showReturnToActive = false);
      }
      _showReturnToActive = false;
      _alignRetry = 0;
      _skipAnimationOnce = false;
      _lastScrolledActive = -1;
      _lastPosition = 0;
      _cancelPull();
      _lineLayouts.clear();
      _resumeAutoScrollTimer?.cancel();
      _lineKeys.clear();
      // 换歌：先把视口拉回顶部，新歌词到达后的本帧 [build] 里 [_syncScroll]
      // 会瞬时落到新歌词的当前行（同样的跳转之前会先看到「从顶部滚到中部」）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _scrollController.jumpTo(0);
      });
    } else if (oldWidget.offsetTenths != widget.offsetTenths) {
      // 偏移变化（含恢复同步）会移动活动行；重置重试计数，让下一次对齐
      // 重新按比例落位。
      _alignRetry = 0;
    }
  }

  @override
  void dispose() {
    _pullTicker.dispose();
    _pullRevision.dispose();
    _resumeAutoScrollTimer?.cancel();
    _alignFallbackTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  /// 活动行索引（select 派生）：position 流 10Hz 更新，但索引只在歌词
  /// 行切换时变化，因此整个歌词页只在换行时重建（约数秒一次），而不是
  /// 每个进度 tick 全量重建。O(n) 的行查找每 tick 一次，几百行的代价
  /// 在微秒级，可忽略。
  ///
  /// 行判定带 0.22s 提前量：进度 tick（约 250ms 粒度）+ 滚动动画
  /// （340ms 起）叠加会让换行视觉滞后近半秒（「换行跟不上、像卡了」，
  /// 而行内逐字按词时间轴渲染不受影响）。提前切行后，新行逐字高亮
  /// 仍从真实播放进度起步（首词未唱则等待），不会出现抢拍感。
  int _activeIndex(List<LyricLine> lines) {
    final raw = ref.watch(
      playerProvider.select(
        (state) => state.current?.path != widget.item.path
            ? -1
            : lines.lastIndexWhere(
                (line) => line.time <=
                    applyLyricsOffset(state.position, widget.offsetTenths) + kLyricLeadSeconds,
              ),
      ),
    );
    return raw < 0 ? 0 : raw;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // 进度跳变检测（seek / 切歌）：位置与上一帧差值 > 1.2s 说明不是自然
    // 推进，此时瞬时重排到活动行，不做 550ms 滚动动画，避免「从远处滚过来」。
    ref.listen(playerProvider.select((s) => (s.current?.path, s.position)), (_, sample) {
      final (path, next) = sample;
      if (path != widget.item.path) return;
      final jumped = (next - _lastPosition).abs() > 1.2;
      _lastPosition = next;
      if (!jumped) return;
      // 跳变（手动拖动进度、切歌、单曲循环回绕）后的目标行一律按新进度重算：
      // [_pendingScrollTarget] 仍是上一帧的活动行，拿它落位会把视口停在旧行，
      // 再等下一次 build 用 550ms 动画慢慢拉回——手动把进度条拖回开头时，
      // 观感就是「歌词不及时回滚到开头」。
      //
      // 早期实现把这个分支限定成 `jumped && !_awaitingAlign`：正处在「首次进入 /
      // 封面↔歌词切页 / 换歌」的对齐窗口内时，跳变被整段丢弃——目标行不更新、
      // 落位不触发，随后 [_finishAlign] 把停在旧位置的视口原样揭示出来。切页
      // 期间拖动进度条「歌词不回滚」正是这条路径。现在无论是否在等待对齐，
      // 都必须更新目标行。
      _skipAnimationOnce = true;
      _cancelPull();
      // 用户明确的跳转意图优先于「手动滚动暂停自动跟随」锁，否则落位会被
      // 整段跳过，只能等 _handleScrollNotification 里的 10min 兜底。
      _userScrolling = false;
      _resumeAutoScrollTimer?.cancel();
      _alignRetry = 0;
      if (_showReturnToActive && mounted) {
        setState(() => _showReturnToActive = false);
      } else {
        _showReturnToActive = false;
      }
      final idx = _latestLines.lastIndexWhere(
        (line) =>
            line.time <=
            applyLyricsOffset(next, widget.offsetTenths) + kLyricLeadSeconds,
      );
      final target = idx < 0 ? 0 : idx;
      _pendingScrollTarget = target;
      if (_awaitingAlign) {
        // 对齐窗口内列表整体不可见：直接走瞬时落位（[_align] 会按新目标行
        // 在隐藏状态下重排），并重挂兜底定时器，避免持续跳变把揭示时机
        // 无限推后、歌词层一直停在透明状态。
        _skipAnimationOnce = false;
        _startAlignFallback();
        _align();
      } else {
        _scrollToActiveLine(target);
      }
    });
    final effectMode =
        ref.watch(settingsProvider).valueOrNull?.lyricWordEffectMode ??
        LyricWordEffectMode.progressive;
    final lyricAlignment =
        ref.watch(settingsProvider).valueOrNull?.lyricDisplayAlignment ??
        LyricDisplayAlignment.left;
    final baseFontSize =
        ref.watch(settingsProvider).valueOrNull?.lyricFontSize ?? 18.0;
    final showTranslation =
        ref.watch(settingsProvider).valueOrNull?.showLyricsTranslation ?? true;
    final showRomaji =
        ref.watch(settingsProvider).valueOrNull?.showLyricsRomaji ?? true;
    // 歌词颜色（歌词设置面板可自定义）：已播/未播两色贯穿主歌词、翻译与
    // 逐字动效。默认值即历史渲染（已播纯白 / 未播白 55%）。
    final playedColor = Color(
      ref.watch(settingsProvider).valueOrNull?.playerLyricPlayedColor ??
          kDefaultPlayerLyricPlayedColor,
    );
    final unplayedColor = Color(
      ref.watch(settingsProvider).valueOrNull?.playerLyricUnplayedColor ??
          kDefaultPlayerLyricUnplayedColor,
    );
    // 逐字发光开关：只影响词级时间轴的活动行已唱部分。
    final glow =
        ref.watch(settingsProvider).valueOrNull?.lyricGlowEnabled ?? false;
    final tapSeek =
        ref.watch(settingsProvider).valueOrNull?.lyricTapSeek ?? true;
    final textAlign = switch (lyricAlignment) {
      LyricDisplayAlignment.left => TextAlign.left,
      LyricDisplayAlignment.center => TextAlign.center,
      LyricDisplayAlignment.right => TextAlign.right,
    };
    final embedded = widget.item.lyricsRaw?.trim() ?? '';
    late final Widget content;
    if (embedded.isNotEmpty) {
      final lyrics = ref.watch(embeddedLyricsProvider(embedded));
      content = lyrics.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, _) => _lyricsEmpty(context, '歌词解析失败'),
        data: (lines) => _buildLines(
          lines,
          effectMode,
          textAlign,
          baseFontSize,
          showTranslation,
          showRomaji,
          tapSeek,
          playedColor,
          unplayedColor,
          glow,
        ),
      );
    } else if (widget.item.pluginId != null && !widget.item.lyricsAttempted) {
      content = _lyricsEmpty(context, '正在获取歌词…');
    } else if (widget.item.pluginId != null) {
      content = _lyricsEmpty(
        context,
        '暂无歌词',
        onLinkLyrics: widget.onLinkLyrics,
      );
    } else {
      final lyrics = ref.watch(songLyricsProvider(widget.item.path));
      content = lyrics.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, _) =>
            _lyricsEmpty(context, '暂无歌词', onLinkLyrics: widget.onLinkLyrics),
        data: (lines) => _buildLines(
          lines,
          effectMode,
          textAlign,
          baseFontSize,
          showTranslation,
          showRomaji,
          tapSeek,
          playedColor,
          unplayedColor,
          glow,
        ),
      );
    }
    return Stack(
      children: [
        content,
        if (_showReturnToActive)
          Positioned(
            left: 0,
            right: 0,
            bottom: widget.immersive ? 76 : 12,
            child: Center(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(22),
                  onTap: _returnToActiveLine,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: .72),
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: const Text(
                      '回到当前歌词',
                      style: TextStyle(
                        color: Color(0xFF252525),
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildLines(
    List<LyricLine> lines,
    LyricWordEffectMode effectMode,
    TextAlign textAlign,
    double baseFontSize,
    bool showTranslation,
    bool showRomaji,
    bool tapSeek,
    Color playedColor,
    Color unplayedColor,
    bool glow,
  ) {
    if (lines.isEmpty) {
      return _lyricsEmpty(context, '暂无歌词', onLinkLyrics: widget.onLinkLyrics);
    }
    _latestLines = lines;
    final active = _activeIndex(lines);
    _syncScroll(active, lines);
    final size = MediaQuery.sizeOf(context);
    final compactVertical = size.width > size.height;
    final indicatorOnRight = textAlign == TextAlign.right;
    return LayoutBuilder(
      builder: (context, constraints) {
        return Stack(
          children: [
            Positioned.fill(
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (rect) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.transparent,
                    Colors.white,
                    Colors.white,
                    Colors.transparent,
                  ],
                  stops: [0, .28, .72, 1],
                ).createShader(rect),
                // 落位完成前整层透明（见 [_awaitingAlign]）：首次进入歌词页
                // 与换歌时列表首帧都停在顶部，那一帧若可见就是用户看到的
                // 「瞬间闪屏 / 跳一下」；用不带动画的 Opacity 一次性揭示，
                // AnimatedOpacity 反倒会多出「先透明再淡入」的二次闪。
                child: Opacity(
                  opacity: _awaitingAlign ? 0 : 1,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _handleScrollNotification,
                    child: ListView.builder(
                      controller: _scrollController,
                      padding: EdgeInsets.fromLTRB(
                        26,
                        compactVertical ? 28 : 124,
                        26,
                        compactVertical ? 28 : 124,
                      ),
                      itemCount: lines.length,
                      itemBuilder: (context, index) {
                        final line = lines[index];
                        final selected = index == active;
                        // 本行基色：已播/未播由歌词设置的两色表达。
                        final lineColor = selected
                            ? playedColor
                            : unplayedColor;
                        // 行内容本体（InkWell + 逐字文本 + 翻译/罗马音）保持原样，
                        // 只在最外层套「实测行位置」与「换行拽动位移」两层：
                        // 位移走 ValueNotifier 局部重建，不整页 setState。
                        final row = InkWell(
                          key: _lineKeys.putIfAbsent(index, GlobalKey.new),
                          // 设置关闭“单击歌词调整进度”时禁用点击跳转。
                          onTap: tapSeek
                              ? () => ref
                                    .read(playerProvider.notifier)
                                    .seek(
                                      playbackPositionForLyric(
                                        line.time,
                                        widget.offsetTenths,
                                      ),
                                    )
                              : null,
                          borderRadius: BorderRadius.circular(12),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            padding: EdgeInsets.fromLTRB(
                              selected && !indicatorOnRight ? 14 : 8,
                              10,
                              selected && indicatorOnRight ? 14 : 8,
                              10,
                            ),
                            decoration: BoxDecoration(
                              border: selected
                                  ? Border(
                                      // 当前歌词指示线跟随主题色；歌词靠右时
                                      // 指示线同步移动到右侧。
                                      left: indicatorOnRight
                                          ? BorderSide.none
                                          : BorderSide(
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                              width: 3,
                                            ),
                                      right: indicatorOnRight
                                          ? BorderSide(
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                              width: 3,
                                            )
                                          : BorderSide.none,
                                    )
                                  : null,
                            ),
                            // 行内颜色即状态：已播/未播由歌词设置的两色表达
                            // （默认=历史观感：纯白 / 白 55%）。不再用
                            // AnimatedOpacity 调透明度——自定义颜色会被
                            // 二次衰减导致选色失真；翻译/罗马音按行基色的
                            // alpha 比例派生，保持原层次。
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _TimedLyricText(
                                  line: line,
                                  offsetTenths: widget.offsetTenths,
                                  selected: selected,
                                  effectMode: effectMode,
                                  textAlign: textAlign,
                                  baseFontSize: baseFontSize,
                                  playedColor: playedColor,
                                  unplayedColor: unplayedColor,
                                  glow: glow,
                                  active: widget.showLyrics,
                                ),
                                if (line.translation.isNotEmpty &&
                                    showTranslation) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    line.translation,
                                    textAlign: textAlign,
                                    style: TextStyle(
                                      // 主歌词的一半（约 9sp）在手机上
                                      // 几乎不可见，用户反馈“翻译不见了”，
                                      // 恢复 baseFontSize - 5；字重用
                                      // ExtraBold 强化加粗观感。
                                      fontSize: (baseFontSize - 5).clamp(
                                        10.0,
                                        26.0,
                                      ),
                                      fontWeight: FontWeight.w800,
                                      color: lineColor.withValues(
                                        alpha: lineColor.a * .68,
                                      ),
                                    ),
                                  ),
                                ],
                                if (line.romaji.isNotEmpty && showRomaji) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    line.romaji,
                                    textAlign: textAlign,
                                    style: TextStyle(
                                      fontSize: (baseFontSize - 6).clamp(
                                        9.0,
                                        24.0,
                                      ),
                                      color: lineColor.withValues(
                                        alpha: lineColor.a * .48,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                        return _MeasuredLyricLine(
                          index: index,
                          onMeasured: _onLineMeasured,
                          child: ListenableBuilder(
                            listenable: _pullRevision,
                            builder: (context, child) {
                              final dy = _pullOffsets[index] ?? 0.0;
                              if (dy == 0) return child!;
                              return Transform.translate(
                                offset: Offset(0, dy),
                                child: child,
                              );
                            },
                            child: row,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 换行滚动入口。
  ///
  /// - 首次进入 / 换歌走 [_align]：瞬时落位，整个过程在 [_awaitingAlign] 的
  ///   不可见状态内完成；
  /// - 正常换行走 [_scrollToActiveLine]：550ms 缓动滚动，下行且活动行位置
  ///   已知时叠加「拽动跟随」，后续行逐行延迟追随，观感是歌词稳定上移；
  /// - seek / 切歌的跳变（见 [build] 中的位置监听）走一次瞬时跳转。
  void _syncScroll(int active, List<LyricLine> lines) {
    _latestLines = lines;
    _pendingScrollTarget = active;
    if (_awaitingAlign) {
      _align();
    } else {
      _scrollToActiveLine(active);
    }
  }

  /// 把活动行滚到视口 42% 处：换行用动画，跳变用瞬时跳转。
  void _scrollToActiveLine(int active) {
    if (!mounted || !_scrollController.hasClients) return;
    // 跳变（seek / 切歌）必须落位：[_userScrolling] 只该拦自然换行的自动跟随，
    // 不能拦跳变——否则拖动进度条后歌词停在旧行，等 10min 兜底才回位。
    if (_userScrolling && !_skipAnimationOnce) return;
    final position = _scrollController.position;
    final viewport = position.viewportDimension;
    final exact = _centerOffsetFor(active, viewport);
    final target = (exact ?? _proportionalOffset(active, _latestLines)).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    final delta = target - position.pixels;
    if (_skipAnimationOnce) {
      _skipAnimationOnce = false;
      _cancelPull();
      _lastScrolledActive = active;
      if (delta.abs() >= .5) _scrollController.jumpTo(target);
      return;
    }
    if (delta.abs() < .5) return;
    final playing = ref.read(playerProvider).isPlaying;
    if (playing && active > _lastScrolledActive && exact != null) {
      _beginPull(active, delta, viewport);
    } else {
      _cancelPull();
    }
    _lastScrolledActive = active;
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 550),
      curve: _pullActive
          ? Curves.easeOutQuad
          : const Cubic(0.40, 0.10, 0.00, 1.00),
    );
  }

  // ==================== 换行拽动跟随 ====================

  static double _pullEase(double p) {
    p = p.clamp(0.0, 1.0);
    return 1.0 - (1.0 - p) * (1.0 - p);
  }

  /// 开始一次拽动：后续行位移延迟随滚动距离占比收缩（滚得远延迟更短）。
  void _beginPull(int anchor, double distancePx, double viewport) {
    if (distancePx <= 1 || viewport <= 0) {
      _cancelPull();
      return;
    }
    _pullActive = true;
    _pullAnchor = anchor;
    _pullDistance = distancePx;
    _pullOffsets.clear();
    final ratio = (distancePx.abs() / viewport).clamp(0.0, 1.0);
    _pullDelayMs = (50 + ratio * (4 - 50)).round();
    if (_pullTicker.isActive) _pullTicker.stop();
    _pullTicker.start();
  }

  void _cancelPull() {
    if (_pullTicker.isActive) _pullTicker.stop();
    if (!_pullActive && _pullOffsets.isEmpty) return;
    _pullActive = false;
    _pullOffsets.clear();
    _notifyPull();
  }

  /// 通知各行的位移刷新；若正处在 build 阶段（provider 回调触发）则推迟到
  /// 帧末，避免在 build 期间 markNeedsBuild 触发框架断言。
  void _notifyPull() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pullRevision.value++;
      });
      return;
    }
    _pullRevision.value++;
  }

  /// 拽动推进：活动行之后最多 16 行按 [_pullDelayMs] 逐行延迟追随，
  /// 位移量单调不减，保证行序不错乱；视口滚动动画结束后自然收敛。
  void _onPullTick(Duration elapsed) {
    if (!_pullActive) return;
    const durationMs = 550;
    final t = elapsed.inMilliseconds;
    final globalE = _pullEase(t / durationMs);
    final contribution = _pullDistance * globalE;
    var changed = _pullOffsets.isNotEmpty;
    var previous = 0.0;
    for (var i = _pullAnchor + 1; i <= _pullAnchor + 16; i++) {
      if (i >= _latestLines.length) break;
      final startMs = _pullDelayMs * (i - _pullAnchor);
      double offset;
      if (t < startMs) {
        offset = contribution;
      } else {
        final itemE = _pullEase((t - startMs) / durationMs);
        offset = (contribution - _pullDistance * itemE).clamp(
          0.0,
          double.infinity,
        );
      }
      final clamped = math.max(offset, previous);
      previous = clamped;
      if (_pullOffsets[i] != clamped) {
        _pullOffsets[i] = clamped;
        changed = true;
      }
    }
    if (t >= durationMs + _pullDelayMs * 16) {
      _pullActive = false;
      _pullOffsets.clear();
      _pullTicker.stop();
      changed = true;
    }
    if (changed && mounted) _notifyPull();
  }

  /// 行实测回调：把行顶端换算成滚动内容坐标缓存，供落位直接取用。
  void _onLineMeasured(int index, double viewportDy, double height) {
    if (!mounted || !_scrollController.hasClients) return;
    _lineLayouts[index] = (viewportDy + _scrollController.offset, height);
    if (_awaitingAlign && !_userScrolling && index == _pendingScrollTarget) {
      // 首次进入 / 换歌时目标行刚被测到：立刻精确落位，仍在 [_awaitingAlign]
      // 的不可见阶段内完成，用户看不到中间态。
      _alignRetry = 0;
      _align();
    }
  }

  /// 活动行落在视口 42% 处所需的滚动偏移；行尚未实测到返回 null。
  double? _centerOffsetFor(int index, double viewport) {
    final layout = _lineLayouts[index];
    if (layout == null || viewport <= 0) return null;
    return layout.$1 - (viewport - layout.$2) * .42;
  }

  /// 排到帧末执行一次对齐：行位置只有布局完成后才拿得到。
  ///
  /// 每次 build（换行、歌词重新布局、字号变化）都会调一次；对齐是幂等的，
  /// 视口已在位时 [_jumpToOffset] 直接返回，不会产生额外抖动。
  void _align() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted) return;
      final active = _pendingScrollTarget;
      final lines = _latestLines;
      if (active < 0 || lines.isEmpty) {
        _finishAlign();
        return;
      }
      if (!_scrollController.hasClients) {
        _retryAlignOrFinish();
        return;
      }
      if (_userScrolling) {
        _finishAlign();
        return;
      }

      final exact = _centerOffsetFor(
        active,
        _scrollController.position.viewportDimension,
      );
      if (exact != null) {
        _alignRetry = 0;
        _jumpToOffset(exact);
        _finishAlign();
        return;
      }
      // 目标行还没实测到（[ListView.builder] 懒构建、刚切歌等）：先按整首
      // 比例落位，随后重试，拿到真实行位置后再精确校正一次。两次落位都在
      // [_awaitingAlign] 的不可见状态内完成。
      _jumpToOffset(_proportionalOffset(active, lines));
      _retryAlignOrFinish();
    });
  }

  /// 本轮没落到位：还能重试就再排一帧，否则直接揭示（宁可位置差一点，
  /// 也不能让歌词一直不显示）。
  void _retryAlignOrFinish() {
    if (_alignRetry >= 6) {
      _finishAlign();
      return;
    }
    _alignRetry++;
    _align();
  }

  /// 重新挂一次「一定要把歌词露出来」的兜底定时器。
  ///
  /// 首次进入、封面↔歌词切页、对齐窗口内再次发生跳变都会重新入队；只要
  /// 到时还没落位（列表迟迟拿不到 clients、目标行始终未构建）就直接揭示，
  /// 宁可位置差一点，也不能让歌词层一直停在 [Opacity] 0 的透明状态。
  void _startAlignFallback() {
    _alignFallbackTimer?.cancel();
    _alignFallbackTimer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      _finishAlign();
    });
  }

  /// 落位完成，揭示歌词列表。
  void _finishAlign() {
    _alignFallbackTimer?.cancel();
    _alignFallbackTimer = null;
    if (!mounted || !_awaitingAlign) return;
    // 揭示时刻的进度即新的基准，避免下一 tick 被误判为 seek 跳变。
    _lastPosition = ref.read(playerProvider).position;
    setState(() => _awaitingAlign = false);
  }

  /// 与 [_centerOffsetFor] 目标同为「行落视口 42%」，只是行未实测时按整首比例估算。
  double _proportionalOffset(int index, List<LyricLine> lines) {
    final position = _scrollController.position;
    final ratio = lines.length <= 1 ? 0.0 : index / (lines.length - 1);
    return (position.maxScrollExtent * ratio).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
  }

  /// 瞬时落到目标偏移（无滚动动画），并 clamp 到可滚动范围。
  void _jumpToOffset(double rawTarget) {
    if (!mounted || !_scrollController.hasClients) return;
    _cancelPull();
    final position = _scrollController.position;
    final target = rawTarget.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() < .5) return;
    _scrollController.jumpTo(target);
  }

  /// 用户手动拖动歌词：拖动期间停掉拽动跟随，松手 1.8s 后自动滚回活动行。
  void _returnToActiveLine() {
    if (!mounted) return;
    _resumeAutoScrollTimer?.cancel();
    _userScrolling = false;
    setState(() => _showReturnToActive = false);
    final active = _pendingScrollTarget;
    if (active >= 0 && active < _latestLines.length) {
      _scrollToActiveLine(active);
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _resumeAutoScrollTimer?.cancel();
      _cancelPull();
      _userScrolling = true;
      if (!_showReturnToActive && mounted) {
        setState(() => _showReturnToActive = true);
      }
    } else if (notification is ScrollEndNotification && _userScrolling) {
      _resumeAutoScrollTimer?.cancel();
      _resumeAutoScrollTimer = Timer(const Duration(minutes: 10), () {
        if (!mounted) return;
        _userScrolling = false;
        if (_showReturnToActive) {
          setState(() => _showReturnToActive = false);
        }
        final active = _pendingScrollTarget;
        if (active >= 0 && active < _latestLines.length) {
          // 走换行滚动入口（而非 _syncScroll）：此时不重新落位，
          // 只把视口平滑滚回当前活动行。
          _scrollToActiveLine(active);
        }
      });
    }
    return false;
  }

  /// 空态文案；传入 [onLinkLyrics] 时（暂无歌词）不显示 logo，
  /// 改为显示“关联歌词”快捷按钮。
  Widget _lyricsEmpty(
    BuildContext context,
    String message, {
    VoidCallback? onLinkLyrics,
  }) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onLinkLyrics == null) ...[
          Icon(
            Icons.lyrics_outlined,
            size: 52,
            color: Colors.white.withValues(alpha: .3),
          ),
          const SizedBox(height: 12),
        ],
        Text(
          message,
          style: TextStyle(color: Colors.white.withValues(alpha: .5)),
        ),
        if (onLinkLyrics != null) ...[
          const SizedBox(height: 20),
          OutlinedButton.icon(
            onPressed: onLinkLyrics,
            icon: const Icon(Icons.lyrics_outlined, size: 20),
            label: const Text('关联歌词'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white,
              side: BorderSide(color: Colors.white.withValues(alpha: .4)),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
            ),
          ),
        ],
      ],
    ),
  );
}

/// 行位置实测包装：帧末把行相对视口的 dy 与行高回传给歌词页，
/// 滚动落位据此精确计算，不依赖 GlobalKey 的 getOffsetToReveal。
class _MeasuredLyricLine extends StatefulWidget {
  const _MeasuredLyricLine({
    required this.index,
    required this.onMeasured,
    required this.child,
  });

  final int index;
  final void Function(int index, double viewportDy, double height) onMeasured;
  final Widget child;

  @override
  State<_MeasuredLyricLine> createState() => _MeasuredLyricLineState();
}

class _MeasuredLyricLineState extends State<_MeasuredLyricLine> {
  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || box.hasSize == false) return;
      final viewport = RenderAbstractViewport.of(box);
      final dy = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      widget.onMeasured(widget.index, dy, box.size.height);
    });
    return widget.child;
  }
}

class _TimedLyricText extends ConsumerStatefulWidget {
  const _TimedLyricText({
    required this.line,
    required this.offsetTenths,
    required this.selected,
    required this.effectMode,
    required this.textAlign,
    required this.baseFontSize,
    required this.playedColor,
    required this.unplayedColor,
    this.glow = false,
    this.active = true,
  });

  final LyricLine line;

  /// 歌词偏移（十分秒）：仅活动行订阅 position 后计算逐字进度时使用。
  final int offsetTenths;
  final bool selected;
  final LyricWordEffectMode effectMode;
  final TextAlign textAlign;

  /// 设置中的歌词基础字号：所有行统一字号，不再对当前行放大。
  final double baseFontSize;

  /// 歌词设置中的已播/未播颜色：主歌词、逐字动效高亮用已播色，未播行
  /// 与词内未唱部分用未播色。
  final Color playedColor;
  final Color unplayedColor;

  /// 发光效果开关（歌词设置）：逐字行按词级进度给已唱部分叠加辉光；
  /// 非逐字行（无逐字时间戳）激活时整行叠加辉光。
  final bool glow;

  /// 逐字推进是否可见（页面级）：PageView 双页常驻树上，封面页在前时
  /// 歌词页活动行、歌词页在前时封面迷你歌词行都不可见——不可见即停
  /// Ticker（隐藏页 60fps 空转仍占帧预算，久播累积）。false→true 时
  /// 由 didUpdateWidget 重置基准、build 活动分支 _ensureTicker() 重启。
  final bool active;

  @override
  ConsumerState<_TimedLyricText> createState() => _TimedLyricTextState();
}

class _TimedLyricTextState extends ConsumerState<_TimedLyricText>
    with TickerProviderStateMixin {
  /// 活动行共享的播放进度（已应用歌词偏移）。逐字淡入模式下 position
  /// 每个 tick 只写入这个 ValueNotifier，由各词的 [_ProgressiveLyricWordState]
  /// 做局部更新（阶段切换/淡入中 setState），本行 TextSpan 树与
  /// RenderParagraph 不再每个进度 tick 重建/重排版。
  final ValueNotifier<double> _positionNotifier = ValueNotifier<double>(0);

  /// 帧间插值（对齐桌面版 XianYuMusic 的 rAF 推进）：position 源通常
  /// 10Hz 采样，直接喂给词级淡入会出现 100ms 一跳的顿挫。Ticker 以
  /// 60fps 在两个采样点间本地推算进度（基于播放中时钟匀速前进，每次
  /// position 广播校准基准），淡入过渡平滑且只在活动行生效。
  late final Ticker _ticker = createTicker(_onTick);

  /// 行尾收束渐变（0 = 已播色，1 = 未播色）。
  ///
  /// 行切走时旧逻辑是「扫到行尾的整行亮字一帧内硬切成未播色」——亮字在
  /// 一帧里整体掉到 55% 透明度，观感就是逐字渲染到末尾抽搐一下（视频里
  /// 亮像素 33ms 内从 5856 直接归零）。这里把这一帧的突变改成 300ms 的
  /// 颜色渐变，结尾和扫光一样平滑收掉；停在同一颜色上不做任何额外重绘。
  late final AnimationController _dimFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    value: 1,
  );
  double _basePositionMs = 0;
  Duration _baseClock = Duration.zero;
  Duration _lastElapsed = Duration.zero;
  // 已用 position 快照初始化过基准（防首帧从 0 秒起算闪跳）。
  bool _calibratedOnce = false;
  bool _tickerStarted = false;

  @override
  void dispose() {
    // 必须经 _stopTicker：探针的活跃 Ticker 计数只在 _stopTicker 内递减，
    // 直接 _ticker.dispose() 会让计数单调泄漏（实测 act(tickers=234) 而
    // words 仅 4、listeners 仅 4，全是「销毁时仍 started」的残留）。同时
    // 先 stop 再 dispose 也避免 Ticker 在 active 状态下被释放。
    _stopTicker();
    _dimFade.dispose();
    _positionNotifier.dispose();
    _ticker.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_TimedLyricText oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 行尾收束：活动行切走时不再一帧硬切到未播色，改为颜色渐变收尾。
    // 元素被复用给另一行（换行/切歌/seek 跨行）时不渐变——那行的颜色
    // 与上一行的已播色无关，直接按新行状态渲染。
    if (oldWidget.line != widget.line) {
      _dimFade.value = 1;
    } else if (oldWidget.selected && !widget.selected) {
      _dimFade.forward(from: 0);
    } else if (!oldWidget.selected && widget.selected) {
      _dimFade.value = 1;
    }
    // 页面可见性恢复（封面页↔歌词页切换回来）：隐藏期间 Ticker 已停、
    // 帧时钟不再推进，恢复时基准归零让推算从隐藏前进度继续（与暂停
    // 恢复同语义），position 采样照常平滑校准，无闪跳。
    if (!oldWidget.active && widget.active) {
      _baseClock = Duration.zero;
      _lastElapsed = Duration.zero;
    }
    // 换行 / 切歌 / 歌词偏移调整：旧曲进度基准对新时间轴无意义，整体
    // 重置，防止旧 position 污染新行首帧（久播跨曲累积漂移）。
    if (oldWidget.line != widget.line ||
        oldWidget.offsetTenths != widget.offsetTenths) {
      // 但也不能把进度留在 0 等下一次采样：position 只有 10Hz，重建出来
      // 的行会先以「全未播色」渲染两三帧——迷你歌词每次换行时字先灰掉
      // 再亮起来、旧活动行被推走时突然褪色，都是这一下。这里直接用当前
      // 播放快照落定，行一出现就是它该有的进度。
      final pos = ref.read(playerProvider).position;
      _basePositionMs = pos * 1000.0;
      _baseClock = Duration.zero;
      _lastElapsed = Duration.zero;
      _calibratedOnce = true;
      _positionNotifier.value = applyLyricsOffset(pos, widget.offsetTenths);
      return;
    }
    // 行恢复为活动行（selected false→true，同歌上下行切换）：立即用
    // 当前播放快照校准，避免沿用旧行的过期进度。
    if (!oldWidget.selected && widget.selected) {
      final pos = ref.read(playerProvider).position;
      _basePositionMs = pos * 1000.0;
      _baseClock = Duration.zero;
      _lastElapsed = Duration.zero;
      _calibratedOnce = true;
      _positionNotifier.value = applyLyricsOffset(pos, widget.offsetTenths);
    }
  }

  /// 启动逐字 Ticker（幂等）。
  ///
  /// 真源必须是 `Ticker.isActive`，不能只用自维护的 `_tickerStarted`：
  /// Ticker 被 `TickerMode` mute（父级 Offstage / 非活动分支）时
  /// `isActive` 仍为 true 却收不到 tick，若这期间发生过 stop/dispose，
  /// 就会形成「标志说还活着、实际永久不产帧」的死状态——此后
  /// `_ensureTicker()` 全部直接 return，Ticker 再也不会重启，与久播后
  /// 帧侧零增长（paint/ticker/anim 同时归零）的表现完全一致。
  void _ensureTicker() {
    // TickerMode 关闭时不该 start：那时 start 只能得到一个 muted 的
    // 「假 active」Ticker（isActive=true 但永不 tick），反而让上面的
    // 幂等判断失效；恢复可见后由 build 重新调用本方法重启。
    final _tm = TickerMode.valuesOf(context);
    if (!_tm.enabled) {
      // 已经 active 的 Ticker 被 TickerMode mute 后会长期停在
      // 「isActive=true 但零 tick」的假活状态：既白占探针的活跃计数
      // （act(tickers) 虚高、与 frames 不成比例），又让上面的幂等短路
      // 一直命中。这里显式停掉，状态与真实产帧能力严格对齐；恢复可见
      // 后由 build 重新 start，elapsed 从 0 起算，_onTick 现有的
      // deltaMs<0 保护会就地重置基准，推算无跳变。
      _stopTicker();
      return;
    }
    if (_tickerStarted && _ticker.isActive) return;
    if (!_ticker.isActive) _ticker.start();
    if (!_tickerStarted) {
      _tickerStarted = true;
    }
  }

  void _stopTicker() {
    // 同样以 isActive 为准：即便 _tickerStarted 被外部改过，只要 Ticker
    // 还 active 就必须 stop，否则残留的逐帧回调会一直向引擎请求帧。
    if (_ticker.isActive) _ticker.stop();
    if (!_tickerStarted) return;
    _tickerStarted = false;
  }

  /// 整行扫光结束时刻（最后一个词扫光右缘，秒，与 position 同坐标系）。
  ///
  /// 词级扫光时长语义见 [_ProgressiveLyricWordState._sweepDur]：取
  /// `max(0.15, end - start)`，这里必须用同一公式，否则判定会比真实
  /// 结束时刻早 0~150ms，提前停 Ticker 会把最后一个词冻在扫光中途。
  double get _lineEndPos {
    final words = widget.line.words;
    if (words.isEmpty) return 0;
    final last = words.last;
    return last.start + math.max(0.15, last.end - last.start);
  }

  /// 每帧推进：非活动行 / 非逐字效果模式 / 暂停态 / 整行已唱完直接早退
  /// （成本趋近 0）。
  ///
  /// 播放中按「基准 position + 本帧流逝时长」估算进度写入共享 notifier。
  ///
  /// 时间源语义对齐 BakaMusic（AMLL）timeline：帧间推进是「当前播放
  /// 时刻」的纯函数，暂停冻结、seek 由校准瞬间回正。**单位一律为秒**
  /// （playerProvider.position 是秒；此前推算写毫秒、校准写秒，两源
  /// 混写导致播放时词进度计算全错——暂停时 Ticker 停写只剩校准值，
  /// 反而正常，即「播放看不出逐字、暂停能看到」的根因）。
  void _onTick(Duration elapsed) {
    _lastElapsed = elapsed;
    if (!widget.selected ||
        (widget.effectMode != LyricWordEffectMode.progressive &&
            widget.effectMode != LyricWordEffectMode.wordByWord)) {
      return;
    }
    if (!ref.read(playerProvider).isPlaying) {
      // 暂停：基准时钟跟随帧时钟，恢复播放后从暂停点继续推进。
      _baseClock = elapsed;
      return;
    }
    final deltaMs = (elapsed - _baseClock).inMilliseconds;
    // 帧中断保护：帧管线停摆（>1s 无 tick）或时钟回绕时不做跨停摆推算。
    // 否则恢复后的第一帧会把整段停摆时长一次性加到进度上，进度瞬间跳
    // 几十秒，触发全部活动词 setState + 整行重排，正好在「刚卡完」的时
    // 候再造一次卡顿。基准就地归零，等下一次 position 采样校准。
    if (deltaMs < 0 || deltaMs > 1000) {
      _baseClock = elapsed;
      return;
    }
    final estimateMs = _basePositionMs + deltaMs;
    final next = applyLyricsOffset(estimateMs / 1000.0, widget.offsetTenths);
    // 整行唱完：最后一个词的扫光也走完了，行内全部词都已是 stage2
    // 静态文本，后续每一帧推进都不再产生任何可见变化。此前在这种状态下
    // Ticker 仍按 60/120fps 一路请求帧到行切换为止——长间奏、尾奏、
    // 最后一行歌词一直唱到歌曲结束，都是纯白烧的帧预算；久播时这类
    // 「有人在跑但画面完全静止」的源会和其它动画源叠加吃满帧预算。
    // 这里落定最后一次进度（保证末词进入 stage2、不会冻在扫光中途）
    // 后停掉 Ticker；进度一旦回退（seek / 偏移调整 / 循环回绕），
    // position 采样回调会把 Ticker 重新拉起来。
    if (next >= _lineEndPos) {
      // 落定到「末词扫光恰好走完」的时刻（而不是 next），确保末词一定
      // 跨过 _sweepEnd 进入 stage2，不会因为差最后一帧而冻在 stage1。
      final done = math.max(next, _lineEndPos);
      if (done != _positionNotifier.value) {
        _positionNotifier.value = done;
      }
      _stopTicker();
      return;
    }
    if ((next - _positionNotifier.value).abs() > 0.01) {
      _positionNotifier.value = next;
    }
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    final textAlign = widget.textAlign;
    // 行基色=已播色（活动行）或未播色（非活动行），来自歌词设置。
    final baseStyle = TextStyle(
      color: widget.selected ? widget.playedColor : widget.unplayedColor,
      fontSize: widget.baseFontSize,
      height: 1.3,
      fontWeight: FontWeight.w600,
    );
    // 非逐字行（没有逐字时间戳）拿不到词级进度：按预期，激活行整行
    // 一次性叠加已播色辉光，非激活行保持纯色；逐字行仍由词级进度
    // 驱动发光，不走这里。
    final wholeLineGlow =
        widget.glow && widget.selected && widget.active && line.words.isEmpty;
    final lineStyle = wholeLineGlow
        ? baseStyle.copyWith(
            shadows: [
              Shadow(
                color: widget.playedColor.withValues(alpha: .65),
                blurRadius: kLyricGlowBlurRadius,
              ),
            ],
          )
        : baseStyle;
    // 不可见（PageView 另一页在前）等同非活动行：停 Ticker + 静态文本，
    // 恢复可见时由 didUpdateWidget 重置基准、build 活动分支重启。
    if (!widget.active ||
        !widget.selected ||
        line.words.isEmpty ||
        widget.effectMode == LyricWordEffectMode.none) {
      // 非活动行是静态文本，不订阅 position：避免整页每个进度 tick
      // 重建全部行（10Hz × 视口行数曾把 Dart 堆撑到 GB 级，老年代
      // GC 单次数秒，是久播卡顿的根因）。
      // 非活动行停 Ticker：行从活动行切走后 _onTick 直接早退，60fps
      // 空转仍持续占帧预算（换行后旧行留在视口/复用池，久播累积）。
      // 恢复活动行时 didUpdateWidget 重置基准 + build 活动分支
      // _ensureTicker() 重启，推算连续无跳变。仅本 hunk，可独立回退。
      _stopTicker();
      // 行尾收束渐变：只有「刚从活动行切走」的这一小段才做颜色过渡，其余
      // 非活动行（滚入视口、页面不可见）直接走静态文本。渐变期间每帧只
      // 重建这一个 Text（18 帧左右），不改布局、不涉及词级 Painter。
      if (_dimFade.isAnimating) {
        return AnimatedBuilder(
          animation: _dimFade,
          builder: (context, _) {
            final color = Color.lerp(
              widget.playedColor,
              widget.unplayedColor,
              Curves.easeOutCubic.transform(_dimFade.value),
            );
            return Text(
              line.text,
              textAlign: textAlign,
              style: color == null
                  ? lineStyle
                  : lineStyle.copyWith(color: color),
            );
          },
        );
      }
      return Text(line.text, textAlign: textAlign, style: lineStyle);
    }

    // 逐字/逐词效果模式：活动行不 watch position（避免每个进度 tick 重建
    // 整行 TextSpan 树、触发 RenderParagraph 整行重新排版 + 全部词 element
    // 重建）；改用 listen 把进度写入共享 ValueNotifier，由每个词自身做最
    // 小范围更新。逐字=字符依次淡入，逐词=渐进填充+扫光带（_buildSweepText）。
    if (widget.effectMode == LyricWordEffectMode.progressive ||
        widget.effectMode == LyricWordEffectMode.wordByWord) {
      ref.listen(playerProvider.select((state) => state.position), (_, next) {
        // position 采样（前台 200~250ms 一跳）只用于校准 Ticker 推算
        // 基准，且不能每次都硬拉回：采样点的引擎位置相对当下时刻天然
        // 滞后（采样误差 ±100ms），硬校准会让扫光每 200ms 锯齿回跳。
        // 对齐 BakaMusic（AMLL）timeline 的校准语义：seek/恢复播放等
        // 大跳变瞬间回正（commitPlayerTimeState 的 seeking 分支），
        // 普通漂移按 30% 平滑收敛，推算保持单调推进。
        // 基准单位统一毫秒（_baseClock 相对系），对外 notifier 写秒。
        final estimateMs =
            _basePositionMs + (_lastElapsed - _baseClock).inMilliseconds;
        final driftSec = next - estimateMs / 1000.0;
        _baseClock = _lastElapsed;
        if (driftSec.abs() > 0.5) {
          _basePositionMs = next * 1000.0;
          _positionNotifier.value = applyLyricsOffset(
            next,
            widget.offsetTenths,
          );
        } else {
          _basePositionMs = estimateMs + driftSec * 300.0;
        }
        // 整行唱完后 Ticker 已由 _onTick 停掉：一旦进度回退到扫光区间内
        // （seek 回退、列表循环回绕、歌词偏移被调大），必须把逐帧推进
        // 重新拉起来，否则该行会永久停在「已唱完」的静态态，回退后扫光
        // 不再重现。前进方向的采样不重启，避免「采样重启→下帧又判定
        // 已唱完→再停」的起停抖动。
        if (mounted &&
            !_ticker.isActive &&
            applyLyricsOffset(next, widget.offsetTenths) < _lineEndPos) {
          _ensureTicker();
        }
      });
      if (!_calibratedOnce) {
        // 首帧基准：不等下一次 position 采样（200ms 后才到），直接用
        // 当前快照初始化，避免挂载瞬间从 0 秒起算造成扫光闪跳。
        _basePositionMs = ref.read(playerProvider).position * 1000.0;
        _calibratedOnce = true;
      }
      // 暂停即停 Ticker：暂停态进度冻结、无动画可推，60fps 空转只会
      // 持续占帧预算（久播/低端机尤其明显）。恢复播放时 Ticker 重启、
      // 基准时钟归零（elapsed 重新从 0 起算），推算从暂停点继续，由
      // position 采样照常平滑校准。
      ref.listen(playerProvider.select((state) => state.isPlaying), (
        _,
        playing,
      ) {
        if (playing) {
          _baseClock = Duration.zero;
          _ensureTicker();
        } else {
          _stopTicker();
        }
      });
      _ensureTicker();
      // 两种效果模式自此分道：逐字=整字依次淡入（无字内过渡）；逐词=
      // 渐进填充 + 填充前沿一道渐变扫光带（字内可见填充过程）。此前两者
      // 共用同一字符淡入渲染，切换模式观感完全相同（用户反馈「区别不大」
      // 的根因）。
      if (widget.effectMode == LyricWordEffectMode.wordByWord) {
        return _buildSweepText(baseStyle);
      }
      return _buildProgressiveText(baseStyle);
    }

    // effectMode == none 已在上方短路返回，此处不可达。
    return Text(line.text, textAlign: textAlign, style: lineStyle);
  }

  Widget _buildProgressiveText(TextStyle baseStyle) {
    return Text.rich(
      TextSpan(
        children: [
          for (final word in widget.line.words)
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              // 词级 RepaintBoundary：逐字淡入每帧重绘被隔离在单个词的
              // layer 内，不再沿渲染树传播到整页（整页含全屏高斯模糊
              // 背景重算，是低端机掉帧/换行跟不上的主因）。
              child: RepaintBoundary(
                child: _ProgressiveLyricWord(
                  text: word.text,
                  style: baseStyle,
                  position: _positionNotifier,
                  start: word.start,
                  end: word.end,
                  effectMode: LyricWordEffectMode.progressive,
                  playedColor: widget.playedColor,
                  unplayedColor: widget.unplayedColor,
                  glow: widget.glow,
                ),
              ),
            ),
        ],
      ),
      textAlign: widget.textAlign,
      style: baseStyle,
    );
  }

  /// 逐词模式（渐进填充 + 扫光带）：结构同逐字，但词的 stage1 渲染走
  /// 字内扫光 Painter（_SweepWordPainter）。
  Widget _buildSweepText(TextStyle baseStyle) {
    return Text.rich(
      TextSpan(
        children: [
          for (final word in widget.line.words)
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: RepaintBoundary(
                child: _ProgressiveLyricWord(
                  text: word.text,
                  style: baseStyle,
                  position: _positionNotifier,
                  start: word.start,
                  end: word.end,
                  effectMode: LyricWordEffectMode.wordByWord,
                  playedColor: widget.playedColor,
                  unplayedColor: widget.unplayedColor,
                  glow: widget.glow,
                ),
              ),
            ),
        ],
      ),
      textAlign: widget.textAlign,
      style: baseStyle,
    );
  }
}

class _ProgressiveLyricWord extends StatefulWidget {
  const _ProgressiveLyricWord({
    required this.text,
    required this.style,
    required this.position,
    required this.start,
    required this.end,
    required this.effectMode,
    required this.playedColor,
    required this.unplayedColor,
    required this.glow,
  });

  final String text;
  final TextStyle style;

  /// 效果模式：progressive=整字依次淡入；wordByWord=渐进填充+扫光带。
  final LyricWordEffectMode effectMode;

  /// 歌词设置的已播/未播颜色：已唱（stage2 与扫光亮档）用已播色，未唱
  /// （stage0 与扫光底）用未播色。
  final Color playedColor;
  final Color unplayedColor;

  /// 发光效果开关：已唱（stage1 亮档 + stage2）叠加已播色辉光，
  /// 未唱（stage0 与扫光暗底）保持纯色。
  final bool glow;

  /// 行级共享进度（已应用歌词偏移）。词只监听这个 ValueListenable 做
  /// 局部更新，不参与整行 TextSpan 树重建。
  final ValueListenable<double> position;
  final double start;
  final double end;

  @override
  State<_ProgressiveLyricWord> createState() => _ProgressiveLyricWordState();
}

class _ProgressiveLyricWordState extends State<_ProgressiveLyricWord> {
  /// 已唱词上浮：位移随扫光进度推进——stage1 填充期间按 0~1 进度渐进
  /// 上浮（easeOutCubic 缓动：填充前段上浮稍快、后段趋缓），唱到
  /// stage2 时已自然达到最大量并稳定，不再需要切换时触发动画；
  /// seek/换行回退时位移随进度回退复位。仅绘制期位移（stage1 由扫光
  /// Painter 的 canvas.translate 完成、stage2 由 Transform.translate），
  /// 不改布局、不触发行高变化。
  static const double _liftPx = 1.8;

  /// 扫光亮档排版缓存（跨帧复用；文本/样式变化才重排，每帧仅 1 次亮区
  /// clipRect draw + 带内窄条 saveLayer，零重复排版）。
  List<TextPainter>? _tpStops;
  // 暗底文字排版缓存（stage1 由 Painter 一并绘制，child 透明占位）。
  TextPainter? _tpDim;
  // 缓存比对字段（文本/样式/双色），避免每帧拼接 key 字符串：久播逐字
  // 60fps 持续触发 _ensureSweepPainters，字符串拼接会累积每帧小对象
  // 分配，加重低端机 GC 压力。
  String? _tpText;
  TextStyle? _tpStyle;
  Color? _tpPlayed;
  Color? _tpUnplayed;
  bool? _tpGlow;

  /// 排版缓存代次：缓存一旦失效就自增，供 [_SweepWordPainter.shouldRepaint]
  /// 判定「新 painter 画出来的像素是否与上一帧不同」。不靠 shouldRepaint
  /// 恒 true 兜底，父级每次 rebuild（换行、页面切换、可见性变化）都会
  /// 触发整词重绘 + 带内 saveLayer，久播下白白累积。
  int _paintEpoch = 0;

  /// 扫光总时长：跟随词的演唱时长（词唱多久填多久）。曾 clamp 上限 0.45s，
  /// 导致时长 >0.45s 的词未唱完扫光就提前结束、观感固定速度——恢复为
  /// 逐字重构前的进度语义：词唱完（pos==end）扫光恰好完成。快字下限
  /// 0.15s 仅防一闪而过（短词唱完扫光稍作收尾，不造成提前扫过）。
  double get _sweepDur => math.max(0.15, widget.end - widget.start);

  /// 扫光带右缘到达词尾的时刻。
  double get _sweepEnd => widget.start + _sweepDur;

  /// 当前上浮位移：随扫光进度（start→_sweepEnd 的 0~1）用 easeOutCubic
  /// 缓动推进，填充前段上浮稍快、后段趋缓；未唱为 0，唱完稳定在最大。
  double get _liftOffset {
    final pos = widget.position.value;
    if (pos <= widget.start) return 0;
    final progress = ((pos - widget.start) / _sweepDur).clamp(0.0, 1.0);
    return _liftPx * Curves.easeOutCubic.transform(progress);
  }

  void _invalidateSweepPainters() {
    _tpStops?.forEach((tp) => tp.dispose());
    _tpStops = null;
    _tpDim?.dispose();
    _tpDim = null;
    _tpText = null;
    _tpStyle = null;
    _tpPlayed = null;
    _tpUnplayed = null;
    _tpGlow = null;
    _paintEpoch++;
  }

  /// 已唱文字样式：开启发光时叠加已播色 65% 辉光（对齐 EchoTide 的
  /// `Shadow(activeColor.copy(alpha = 0.65f), blurRadius = 7)`），关闭时
  /// 保持历史纯色。辉光取已播色，浅色/深色主题下都由用户配色决定，
  /// 不会出现固定白/黑光晕。
  TextStyle _playedStyle(TextStyle style) {
    final base = style.copyWith(color: widget.playedColor);
    if (!widget.glow) return base;
    return base.copyWith(
      shadows: [
        Shadow(
          color: widget.playedColor.withValues(alpha: .65),
          blurRadius: kLyricGlowBlurRadius,
        ),
      ],
    );
  }

  void _ensureSweepPainters() {
    final style = _resolved ?? widget.style;
    // 字段级比对（文本/样式引用/双色/发光开关），避免每帧拼接 key 字符串。
    if (_tpStops != null &&
        _tpText == widget.text &&
        _tpStyle == style &&
        _tpPlayed == widget.playedColor &&
        _tpUnplayed == widget.unplayedColor &&
        _tpGlow == widget.glow) {
      return;
    }
    _invalidateSweepPainters();
    _tpStops = [
      TextPainter(
        text: TextSpan(text: widget.text, style: _playedStyle(style)),
        textDirection: TextDirection.ltr,
      )..layout(),
    ];
    _tpDim = TextPainter(
      text: TextSpan(
        text: widget.text,
        style: style.copyWith(color: widget.unplayedColor),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _tpText = widget.text;
    _tpStyle = style;
    _tpPlayed = widget.playedColor;
    _tpUnplayed = widget.unplayedColor;
    _tpGlow = widget.glow;
  }

  /// DefaultTextStyle 合并后的最终渲染样式（一次合并跨帧复用）。
  TextStyle? _resolved;

  /// 阶段：0=未唱（纯暗静态）、1=扫光填充过渡（Painter 叠画）、2=已唱
  /// （纯白静态）。同阶段内只有填充中的词按帧 setState，其余零成本。
  int _stage = 0;

  @override
  void initState() {
    super.initState();
    _stage = _stageFor(widget.position.value);
    widget.position.addListener(_onPositionChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveStyle();
  }

  @override
  void didUpdateWidget(_ProgressiveLyricWord oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.start != widget.start ||
        oldWidget.end != widget.end) {
      // 换行 / 偏移变化：按新时间轴重算阶段，避免沿用旧阶段。
      _invalidateSweepPainters();
      _recomputeStage();
    }
    if (oldWidget.style != widget.style ||
        oldWidget.effectMode != widget.effectMode) {
      _resolveStyle();
      _invalidateSweepPainters();
      _recomputeStage();
    }
    if (oldWidget.playedColor != widget.playedColor ||
        oldWidget.unplayedColor != widget.unplayedColor) {
      // 颜色设置变化：重建扫光亮档排版缓存（未唱色在 build 直读无需缓存）。
      _invalidateSweepPainters();
    }
    if (oldWidget.glow != widget.glow) {
      // 发光开关变化：亮档 TextPainter 的辉光样式随开关重建。
      _invalidateSweepPainters();
    }
    if (oldWidget.position != widget.position) {
      oldWidget.position.removeListener(_onPositionChanged);
      widget.position.addListener(_onPositionChanged);
    }
  }

  void _resolveStyle() {
    _resolved = DefaultTextStyle.of(context).style.merge(widget.style);
  }

  int _stageFor(double pos) {
    if (pos <= widget.start) return 0;
    if (pos >= _sweepEnd || widget.end <= widget.start) return 2;
    return 1;
  }

  /// 重算阶段：只负责阶段切换，不再驱动上浮动画（上浮位移由
  /// [_liftOffset] 随扫光进度逐帧推进，天然跟随 seek/换行回退复位）。
  void _recomputeStage() {
    final nextStage = _stageFor(widget.position.value);
    if (nextStage == _stage) return;
    setState(() {
      _stage = nextStage;
    });
  }

  void _onPositionChanged() {
    if (!mounted) return;
    // 只做阶段切换（低频）；填充中的词进度推进由扫光 Painter 的
    // repaint: position 直接驱动 markNeedsPaint，不再每帧 setState
    // 重建整词子树（消除久播逐字每帧 60fps rebuild 的持续开销）。
    _recomputeStage();
  }

  @override
  void dispose() {
    widget.position.removeListener(_onPositionChanged);
    _invalidateSweepPainters();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resolved = _resolved ?? widget.style;
    // 未唱=歌词设置的未播色（默认白 55%），已唱=已播色（默认纯白）。
    final dimColor = widget.unplayedColor;
    if (_stage == 0) {
      return Text(widget.text, style: resolved.copyWith(color: dimColor));
    }
    if (_stage == 2) {
      // 已唱：上浮已随扫光进度推进到最大并稳定，直接绘制期位移。
      return Transform.translate(
        offset: Offset(0, -_liftOffset),
        child: Text(widget.text, style: _playedStyle(resolved)),
      );
    }
    // 扫光填充（两种效果模式共用，参数不同）：暗底、亮区与过渡带全部
    // 由 Painter 按填充前沿绘制（child 仅作透明占位提供尺寸与基线），
    // 上浮位移并入 Painter 的 canvas.translate（绘制期位移，与原
    // Transform.translate 视觉完全一致、同样不占布局）。Painter 通过
    // repaint: position 绑定进度，每帧推进只触发词级 RepaintBoundary
    // 内重绘，零 Widget 重建——久播逐字不再每帧 60fps 重建词子树。
    return CustomPaint(
      painter: _SweepWordPainter(this, _paintEpoch, repaint: widget.position),
      child: Text(
        widget.text,
        style: resolved.copyWith(color: Colors.transparent),
      ),
    );
  }
}

/// 词级扫光 Painter（渐进/逐词两种效果模式的填充过渡渲染）。
///
/// 底层是暗色静态 Text（WidgetSpan 的基线/尺寸由它提供），Painter 叠画
/// 「亮区 + 过渡带」：填充前沿 front 从词首推进到词尾，前沿前（已唱）
/// 全亮、前沿处一道连续 alpha 渐变过渡带（saveLayer+dstIn 白→透明，非
/// 阶梯近似）、前沿后（未唱）保持暗色。渐进模式宽带淡入轻扫光，逐词
/// 模式窄带干脆。零重复排版：亮区零离屏，saveLayer 仅覆盖带内窄条；
/// 重绘被词级 RepaintBoundary 圈在词内，不传播到整页。
class _SweepWordPainter extends CustomPainter {
  _SweepWordPainter(this.state, this.epoch, {super.repaint});
  final _ProgressiveLyricWordState state;

  /// 排版缓存代次（见 `_ProgressiveLyricWordState._paintEpoch`）：
  /// 只有缓存内容真正变化时才需要重绘，见 [shouldRepaint]。
  final int epoch;

  @override
  void paint(Canvas canvas, Size size) {
    state._ensureSweepPainters();
    final w = state.widget;
    final pos = w.position.value;
    // 渐进=宽带（词宽 50%，clamp 14~30px）：连续渐变带淡入轻扫光，观感
    // 柔和；逐词=窄带（词宽 18%，clamp 5~12px）：过渡几乎瞬时，填充前沿
    // 干脆利落（不加淡入）。
    final progressive = w.effectMode == LyricWordEffectMode.progressive;
    final band = (size.width * (progressive ? 0.50 : 0.18)).clamp(
      progressive ? 14.0 : 5.0,
      progressive ? 30.0 : 12.0,
    );
    final front =
        ((pos - w.start) / state._sweepDur).clamp(0.0, 1.0) *
        (size.width + band);
    final stops = state._tpStops!;
    void seg(double x0, double x1, TextPainter tp) {
      if (x1 <= 0 || x1 <= x0) return;
      canvas.save();
      canvas.clipRect(Rect.fromLTWH(x0, 0, x1 - x0, size.height));
      tp.paint(canvas, Offset.zero);
      canvas.restore();
    }

    // 上浮位移并入绘制：与原先 Transform.translate(0, -_liftOffset) 完全
    // 等效（绘制期位移、不占布局），暗底、亮区、过渡带整体上浮。
    canvas.save();
    canvas.translate(0, -state._liftOffset);
    // 暗底文字：child 已改为透明占位（仅提供尺寸与基线），实际暗底由
    // 缓存 TextPainter 绘制，亮区/过渡带叠画其上（层次与原布局一致）。
    state._tpDim?.paint(canvas, Offset.zero);
    // 亮区（前沿渐变带之前）：直接 clipRect 叠亮档，零离屏。
    seg(0, math.min(front - band, size.width), stops[0]);
    // 过渡带：带内小范围 saveLayer + 白→透明渐变遮罩（dstIn）做连续
    // alpha 过渡，替换 5 档阶梯的可见台阶。带内左侧 alpha=1 无缝接亮
    // 区，右侧渐降到 alpha=0 露出暗底，自然衔接未唱区；RGB 恒白仅变
    // alpha 防 dstIn 乘法偏色。带宽被词边界压缩为 0 时该段自动跳过，
    // 退化回纯 clipRect，逻辑等效。
    final gx0 = math.max(0.0, front - band);
    final gx1 = math.min(front, size.width);
    if (gx1 > gx0 && gx1 > 0) {
      final bandRect = Rect.fromLTWH(gx0, 0, gx1 - gx0, size.height);
      canvas.save();
      canvas.clipRect(bandRect);
      canvas.saveLayer(bandRect, Paint());
      stops[0].paint(canvas, Offset.zero);
      canvas.drawRect(
        bandRect,
        Paint()
          ..shader = ui.Gradient.linear(Offset(gx0, 0), Offset(gx1, 0), [
            Colors.white,
            Colors.white.withValues(alpha: 0),
          ])
          ..blendMode = BlendMode.dstIn,
      );
      canvas.restore();
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SweepWordPainter oldDelegate) {
    // 帧间推进不经过这里：进度由 `repaint: position` 直接驱动
    // markNeedsPaint。本方法只在 painter 实例被替换（父级 rebuild）时
    // 被问一次，只要渲染依据（所属 state 与排版缓存代次）没变，新实例
    // 画出来的像素与旧实例完全一致——返回 true 会让每次父级 rebuild
    // 都白跑一遍整词重绘 + 过渡带 saveLayer。
    return oldDelegate.state != state || oldDelegate.epoch != epoch;
  }
}

/// 毛玻璃控制卡：标题 + 进度 + 播放控制。
class _GlassControlCard extends ConsumerWidget {
  const _GlassControlCard({
    required this.notifier,
    required this.current,
    this.header,
    this.compact = false,
  });
  final PlayerNotifier notifier;
  final QueueItem? current;
  final Widget? header;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final errorMessage = ref.watch(
      playerProvider.select((state) => state.errorMessage),
    );

    // 播放栏直接叠加在详情页背景上，不再使用整块半透明卡片，
    // 让封面背景能够连续延伸到屏幕底部。
    // 播放栏整体放大：标题/时间字号、进度条与控制按钮同步加大，
    // 内边距收窄配合外层让播放栏更贴近屏幕边缘。
    return Padding(
      padding: compact
          ? const EdgeInsets.symmetric(horizontal: 8)
          : const EdgeInsets.fromLTRB(14, 16, 14, 12),
      child: current == null
          ? const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('暂无播放')),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (header != null) header!,
                if (errorMessage != null) ...[
                  const SizedBox(height: 10),
                  _PlaybackError(
                    message: errorMessage,
                    onRetry: notifier.toggle,
                    onSwitchSource: current == null
                        ? null
                        : () => _switchCurrentSource(context, ref, current!),
                  ),
                  if (current!.pluginId == bilibiliProPluginId)
                    const BilibiliLoginHint(),
                ],
                if (!compact) const SizedBox(height: 16),
                _ProgressBar(notifier: notifier, compact: compact),
                if (!compact) const SizedBox(height: 8),
                _Controls(notifier: notifier, compact: compact),
              ],
            ),
    );
  }

  /// 报错框「换源」：选目标插件 → 挑候选歌曲 → 原位替换队列并立即重播。
  Future<void> _switchCurrentSource(
    BuildContext context,
    WidgetRef ref,
    QueueItem item,
  ) async {
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    if (!context.mounted) return;
    if (plugins.isEmpty) {
      XyNotice.show(
        context,
        message: '请先在 设置 → 插件 中启用插件',
        type: XyNoticeType.warning,
      );
      return;
    }
    final picked = await showSourceSwitchSheet(
      context,
      ref,
      title: item.title,
      artist: item.artist,
      durationMs: item.durationMs,
      excludePath: item.path,
    );
    if (picked == null || !context.mounted) return;
    final (plugin, song) = picked;
    // 崩溃现场埋点：同上，记录「正在换源」与目标插件。
    ErrorContext.noteAction('换源:${plugin.id}');
    // 提前取 notifier：等待期间页面可能被销毁，await 后再 ref.read 会抛
    // 「Cannot use "ref" after the widget was disposed.」。
    final playerNotifier = ref.read(playerProvider.notifier);
    // 收藏与歌单里的同一首歌同步原位换源，保持列表数据一致。
    await syncReplacementToCollections(
      ref,
      originalPath: item.path,
      plugin: plugin,
      replacement: song,
    );
    final replaced = await playerNotifier.switchSource(
      item.path,
      replacementToQueueItem(plugin, song),
    );
    if (!context.mounted) return;
    if (replaced) {
      XyNotice.show(
        context,
        message: '已切换到 ${plugin.name} 音源',
        type: XyNoticeType.success,
      );
    } else {
      XyNotice.show(
        context,
        message: '原歌曲已不在播放队列中',
        type: XyNoticeType.warning,
      );
    }
  }
}

class _PlaybackError extends StatelessWidget {
  const _PlaybackError({
    required this.message,
    required this.onRetry,
    this.onSwitchSource,
  });
  final String message;
  final VoidCallback onRetry;
  final VoidCallback? onSwitchSource;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: const Color(0xFFEC4141).withValues(alpha: .16),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFFEC4141).withValues(alpha: .32),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: Color(0xFFFF8A8A), size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          if (onSwitchSource != null)
            TextButton(
              onPressed: onSwitchSource,
              child: const Text('换源', style: TextStyle(color: Colors.white)),
            ),
          TextButton(
            onPressed: onRetry,
            child: const Text('重试', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }
}

class _TitleRow extends ConsumerWidget {
  const _TitleRow({
    required this.current,
    this.showMetadata = true,
    this.inlineVideo = false,
    this.onDownload,
    this.onLinkLyrics,
    this.onDesktopLyrics,
    this.onQuality,
    this.onComments,
    this.onLyricSettings,
    this.onPlayMv,
    this.onLyricsOffset,
  });
  final QueueItem current;
  final bool showMetadata;
  final bool inlineVideo;
  final VoidCallback? onDownload;
  final VoidCallback? onLinkLyrics;
  final VoidCallback? onDesktopLyrics;
  final VoidCallback? onQuality;
  final VoidCallback? onComments;
  final VoidCallback? onLyricSettings;
  final VoidCallback? onPlayMv;

  /// 本地歌曲时快捷按钮位的「歌词偏移」入口。
  final VoidCallback? onLyricsOffset;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isFav = ref.watch(favoritesProvider).contains(current.path);
    final desktopLyricsEnabled = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.desktopLyricsEnabled == true,
      ),
    );
    final isLocal =
        playbackSourceTypeFor(current) == PlaybackSourceType.localFile;
    return Row(
      mainAxisAlignment: showMetadata
          ? MainAxisAlignment.start
          : MainAxisAlignment.spaceBetween,
      children: [
        if (showMetadata)
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  current.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    // Flexible 让歌手名较短时 MV 按钮紧贴在歌手名右侧，
                    // 而不是被推到行末（收藏按钮下方）。
                    Flexible(
                      child: Text(
                        current.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: Colors.white.withValues(alpha: .56),
                        ),
                      ),
                    ),
                    if (onPlayMv != null)
                      IconButton(
                        tooltip: _isBilibiliQueueItem(current) ? '播放视频' : '播放 MV',
                        icon: const Icon(
                          Icons.ondemand_video_outlined,
                          size: 18,
                          color: Colors.white70,
                        ),
                        padding: const EdgeInsets.only(left: 6),
                        constraints: const BoxConstraints.tightFor(
                          width: 30,
                          height: 24,
                        ),
                        onPressed: onPlayMv,
                      ),
                  ],
                ),
              ],
            ),
          ),
        // 封面页：标题区右侧仅保留收藏按钮。
        if (showMetadata)
          IconButton(
            icon: Icon(
              isFav ? Icons.favorite : Icons.favorite_border,
              // 收藏状态使用固定红色，不随用户自定义主题色变化。
              color: isFav ? const Color(0xFFEC4141) : Colors.white70,
            ),
            onPressed: () => ref
                .read(favoritesProvider.notifier)
                .toggle(
                  current.path,
                  song: FavoriteSongSnapshot.fromQueueItem(current),
                ),
          ),
        // 歌词页快捷按钮：音质（当前歌曲实际音质缩写）→ 下载（本地歌曲
        // 无下载意义，改为歌词偏移）→ 关联歌词 → 字号调整 → 桌面歌词。
        if (!showMetadata)
          if (onComments != null)
            _quickAction(
              context,
              icon: Icons.mode_comment_outlined,
              tooltip: '查看评论',
              onPressed: onComments,
            )
          else
            _qualityBadgeAction(
              context,
              ref,
              tooltip: '音质调节',
              onPressed: isLocal ? null : onQuality,
            ),
        if (!showMetadata)
          isLocal
              ? _quickAction(
                  context,
                  icon: Icons.sync_alt_rounded,
                  tooltip: '歌词偏移',
                  onPressed: onLyricsOffset,
                )
              : _quickAction(
                  context,
                  icon: Icons.download_rounded,
                  tooltip: '下载',
                  onPressed: onDownload,
                ),
        if (!showMetadata)
          _charAction(
            context,
            text: '词',
            tooltip: '关联歌词',
            onPressed: onLinkLyrics,
          ),
        if (!showMetadata)
          if (_isBilibiliQueueItem(current))
            _quickAction(
              context,
              icon: Icons.ondemand_video_outlined,
              tooltip: inlineVideo ? '切回音频' : '播放视频',
              color: inlineVideo ? Colors.lightBlueAccent : Colors.white70,
              onPressed: onPlayMv,
            )
          else
            _quickAction(
              context,
              icon: Icons.format_size_rounded,
              tooltip: '歌词设置',
              onPressed: onLyricSettings,
            ),
        // 桌面歌词按钮：图标表达「当前状态」，开着显示桌面图标并提亮、
        // 关着显示禁用图标；tooltip 表达「点击后的动作」。此前图标用
        // 动作语义（开着时反而画禁用图标），容易被误读成没开启。
        if (!showMetadata)
          _quickAction(
            context,
            icon: desktopLyricsEnabled
                ? Icons.desktop_windows_outlined
                : Icons.desktop_access_disabled_outlined,
            color: desktopLyricsEnabled ? Colors.white : Colors.white54,
            tooltip: desktopLyricsEnabled ? '关闭桌面歌词' : '开启桌面歌词',
            onPressed: onDesktopLyrics,
          ),
      ],
    );
  }

  /// 音质按钮：显示正在播放歌曲的实际音质缩写（参考桌面端），颜色与
  /// 同排其他快捷按钮保持统一；无音质信息（本地/未知）时回退 HQ。
  Widget _qualityBadgeAction(
    BuildContext context,
    WidgetRef ref, {
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    final quality = ref
        .watch(playerProvider.select((state) => state.currentQuality))
        .trim();
    final label = qualityShortLabel(quality);
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      visualDensity: VisualDensity.standard,
      padding: const EdgeInsets.all(8),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      icon: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
        style: const TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w800,
          letterSpacing: .5,
          color: Colors.white70,
        ),
      ),
    );
  }

  Widget _quickAction(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    double size = 26,
    Color color = Colors.white70,
  }) {
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: size, color: color),
      onPressed: onPressed,
      // 与封面界面的收藏按钮保持同一尺寸和内边距，切换页面时图标
      // 中心位置不会发生跳动；所有快捷按钮也因此保持同一水平基线。
      visualDensity: VisualDensity.standard,
      padding: const EdgeInsets.all(8),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
    );
  }

  /// 汉字图标按钮：用单个中文字（如“词”）代替图标字形，视觉大小
  /// 按字号对齐同排的 [Icon] 快捷按钮。
  Widget _charAction(
    BuildContext context, {
    required String text,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      icon: Text(
        text,
        style: const TextStyle(
          fontSize: 22,
          height: 1,
          fontWeight: FontWeight.w800,
          color: Colors.white70,
        ),
      ),
      onPressed: onPressed,
      visualDensity: VisualDensity.standard,
      padding: const EdgeInsets.all(8),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
    );
  }
}

class _ProgressBar extends ConsumerStatefulWidget {
  const _ProgressBar({required this.notifier, this.compact = false});
  final PlayerNotifier notifier;
  final bool compact;

  @override
  ConsumerState<_ProgressBar> createState() => _ProgressBarState();
}

class _ProgressBarState extends ConsumerState<_ProgressBar>
    with SingleTickerProviderStateMixin {
  // 拖动中的本地预览位置：拖动期间滑块只跟随手指，暂时隔离进度流
  // 的更新；松手（onChangeEnd）才真正 seek。旧实现把 onChanged 直接
  // 接到原生 seek，每个拖动 tick 都执行一次 seek，既造成音频卡顿，
  // 又让滑块在手指位置与流式位置之间来回打架（表现为拖拽失误）。
  double? _dragValue;

  // 本地时钟推算基准：界面可见且在播时，进度条显示不依赖 position 流
  // 事件频率。悬浮窗抢焦点会把宿主 Activity 打成 paused/hidden，导致
  // Flutter 帧调度暂停或 position 流退化为 2 秒档；应用内长时间无触摸
  // 时引擎推算也可能周期性失效（playing/processingState 抖动使 just_audio
  // position getter 退回原生最后上报值），流事件变成 2 秒一跳。Ticker
  // 每帧计算「基准 + 流逝时间」，position 流只做校准（大偏差硬同步、
  // 小漂移渐进收敛），保证「界面可见且在播」时进度条始终平滑走动。
  double? _basePosSec;
  DateTime? _baseAt;
  bool _wasPlaying = false;
  double _lastStreamPos = 0;
  double? _lastShownPos;
  late final Ticker _ticker;

  /// 探针是否已把本 Ticker 计入「进度条 Ticker 活跃数」。
  ///
  /// [_calibrate] 会随播放态反复启停本 Ticker，计数必须与 isActive 严格
  /// 配对；漏减会让摘要里的 progress 数单调虚高，反过来把「没有帧驱动源」
  /// 误判成「驱动源活着」，直接毁掉 FRAME_STALL 的判读。
  bool _progressTickerCounted = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    _syncProgressTicker(true);
  }

  @override
  void dispose() {
    // 先 stop 再 dispose：active 状态直接释放会留下悬挂的帧回调请求，
    // 同时漏减探针计数（与逐字歌词 Ticker 曾经的泄漏同一类问题）。
    _ticker.stop();
    _syncProgressTicker(false);
    _ticker.dispose();
    super.dispose();
  }

  /// 进度条 Ticker 启停与探针计数严格同步（幂等）。
  void _syncProgressTicker(bool active) {
    if (!active) {
      if (!_progressTickerCounted) return;
      _progressTickerCounted = false;
      return;
    }
    if (_progressTickerCounted) return;
    _progressTickerCounted = true;
  }

  void _onTick(Duration _) {
    final shown = _displayPos();
    if (shown == null) return;
    final last = _lastShownPos;
    // 每 100ms 至少刷新一次（约 10Hz 节拍），避免每帧 setState 造成
    // 无谓重建；RepaintBoundary 已隔离本层，不连带重绘控制卡其余区域。
    if (last == null || (shown - last).abs() >= 0.1) {
      _lastShownPos = shown;
      if (mounted) setState(() {});
    }
  }

  /// 当前应显示的位置（秒）：拖动中返回手指位置；播放态本地推算；
  /// 非播放态回退基准位置；基准未建立时回退最近流位置。
  double? _displayPos() {
    if (_dragValue != null) return _dragValue;
    final base = _basePosSec;
    final at = _baseAt;
    if (base == null || at == null) return null;
    final playing = ref.read(playerProvider.select((s) => s.isPlaying));
    if (!playing) return base;
    return base + DateTime.now().difference(at).inMilliseconds / 1000.0;
  }

  /// position 流校准：大偏差（seek/切歌/恢复）硬同步基准；小漂移渐进
  /// 收敛 30%，保持推算单调平滑；暂停/起播直接以流位置为基准。
  void _calibrate(double streamPos, bool playing) {
    _lastStreamPos = streamPos;
    final now = DateTime.now();
    final base = _basePosSec;
    final at = _baseAt;
    if (base != null && at != null && playing && _wasPlaying) {
      final estimate = base + now.difference(at).inMilliseconds / 1000.0;
      final drift = streamPos - estimate;
      if (drift.abs() > 0.5) {
        _basePosSec = streamPos;
        _baseAt = now;
      } else if (drift > 0.03) {
        _basePosSec = base + drift * 0.3;
        _baseAt = now;
      }
      // drift <= 0.03：推算与流一致，保持不动。
    } else {
      _basePosSec = streamPos;
      _baseAt = now;
    }
    _wasPlaying = playing;
    // 动画启停（第二批）：暂停即停 Ticker（_displayPos 暂停态返回固定
    // 基准，Ticker 空转无意义），恢复播放时基准已在 else 分支硬同步为
    // 流位置再重启，进度显示连续无跳变。仅本 hunk，可独立回退。
    if (playing && !_ticker.isActive) {
      _ticker.start();
      _syncProgressTicker(true);
    } else if (!playing && _ticker.isActive) {
      _ticker.stop();
      _syncProgressTicker(false);
    }
    final shown = _displayPos();
    if (shown != null && mounted) {
      final last = _lastShownPos;
      if (last == null || (shown - last).abs() >= 0.03) {
        _lastShownPos = shown;
        setState(() {});
      }
    }
  }

  String _fmt(double s) {
    if (!s.isFinite || s < 0) s = 0;
    final m = s ~/ 60;
    final sec = (s % 60).floor();
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    // 校准不触发本组件重建：监听 position 与播放态变化刷新本地推算基准，
    // 显示由 Ticker/校准 setState 驱动，不再逐 position 事件重建。
    ref.listen(
      playerProvider.select(
        (state) => (position: state.position, isPlaying: state.isPlaying),
      ),
      (prev, next) => _calibrate(next.position, next.isPlaying),
    );
    // 低频 watch：duration 变化（切歌/元数据到达）才重建本层。
    final meta = ref.watch(
      playerProvider.select(
        (state) => (duration: state.duration, isPlaying: state.isPlaying),
      ),
    );
    final shown = _dragValue ?? (_displayPos() ?? _lastStreamPos);
    // RepaintBoundary 隔离进度条：滑块/时间文本重绘只局限在本层，不连带
    // 重绘标题/按钮等控制卡其余区域。
    return RepaintBoundary(
      child: _buildProgress(
        context,
        shown.clamp(0.0, meta.duration > 0 ? meta.duration : double.infinity),
        meta.duration,
        onChanged: (value) => setState(() => _dragValue = value),
        onChangeEnd: (value) {
          setState(() => _dragValue = null);
          widget.notifier.seek(value);
        },
      ),
    );
  }

  Widget _buildProgress(
    BuildContext context,
    double rawPosition,
    double rawDuration, {
    required ValueChanged<double>? onChanged,
    ValueChanged<double>? onChangeEnd,
  }) {
    final scheme = Theme.of(context).colorScheme;
    // 时长未知（恢复会话/插件歌曲元数据缺时长）时进度归零：若仍按
    // max=1.0 钳制，恢复的 position 会让滑块先停在尾端，时长事件到达
    // 后再跳回真实进度。
    final hasDuration = rawDuration.isFinite && rawDuration > 0;
    final dur = hasDuration ? rawDuration : 1.0;
    final position = hasDuration && rawPosition.isFinite
        ? rawPosition.clamp(0.0, dur)
        : 0.0;
    // 自定义播放区间（跳过头部/跳过尾部）：把滑块可拖动范围映射到
    // [skipHead, 总时长 - skipTail]，避免把用户拖到将被跳过的头部噪音区
    // 或尾部片尾区；拖动后 seek 的目标值就是滑块所在秒数（Slider 的
    // min/max 已映射，无需反变换）。与 _checkSkipTail 的非法区间判定
    // 保持一致：head + tail >= 总时长时不映射，保持全区间。
    final settings = ref.read(settingsProvider).valueOrNull;
    final head = hasDuration && settings != null
        ? (settings.skipHeadSeconds > 0 ? settings.skipHeadSeconds : 0.0)
        : 0.0;
    final tailStart =
        hasDuration && settings != null && settings.skipTailSeconds > 0
        ? dur - settings.skipTailSeconds
        : dur;
    final useRange =
        hasDuration && (head > 0 || tailStart < dur) && head < tailStart;
    final lo = useRange ? head : 0.0;
    final hi = useRange ? tailStart : dur;
    final sliderPosition = useRange ? position.clamp(lo, hi) : position;
    final compact = widget.compact;
    Widget time(double value) => Text(
      _fmt(value),
      style: TextStyle(
        fontSize: compact ? 11 : 12.5,
        color: Colors.white.withValues(alpha: compact ? .65 : .52),
      ),
    );
    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: compact ? 2.5 : 4,
        activeTrackColor: scheme.primary,
        inactiveTrackColor: Colors.white.withValues(alpha: .16),
        thumbColor: scheme.primary,
        overlayColor: scheme.primary.withValues(alpha: 0.16),
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: compact ? 5 : 6.5),
        overlayShape: RoundSliderOverlayShape(overlayRadius: compact ? 12 : 16),
      ),
      child: Slider(
        value: sliderPosition,
        min: lo,
        max: hi,
        onChanged: onChanged,
        onChangeEnd: onChangeEnd,
      ),
    );
    if (compact) {
      return SizedBox(
        height: 30,
        child: Row(
          children: [time(sliderPosition), Expanded(child: slider), time(dur)],
        ),
      );
    }
    return Column(
      children: [
        slider,
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [time(sliderPosition), time(dur)],
          ),
        ),
      ],
    );
  }
}

class _Controls extends ConsumerWidget {
  const _Controls({required this.notifier, this.compact = false});
  final PlayerNotifier notifier;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(
      playerProvider.select(
        (state) => (
          isPlaying: state.isPlaying,
          isLoading: state.isLoading,
          playMode: normalizePlayMode(state.playMode),
          hasQueue: state.queue.isNotEmpty,
        ),
      ),
    );
    return _buildControls(context, ref, player);
  }

  Widget _buildControls(
    BuildContext context,
    WidgetRef ref,
    ({bool isPlaying, bool isLoading, int playMode, bool hasQueue}) player,
  ) {
    final icons = [Icons.repeat, Icons.repeat_one, Icons.shuffle];
    final buttons = <Widget>[
      IconButton(
        iconSize: compact ? 22 : 30,
        icon: Icon(icons[player.playMode], color: Colors.white70),
        onPressed: notifier.cyclePlayMode,
      ),
      IconButton(
        iconSize: compact ? 28 : 36,
        icon: const Icon(Icons.skip_previous, color: Colors.white),
        onPressed: notifier.previous,
      ),
      // 播放键：去掉主题色圆形底与投影，只保留图标本身。
      IconButton(
        iconSize: compact ? 38 : 54,
        icon: player.isLoading
            ? const SizedBox(
                width: 34,
                height: 34,
                child: CircularProgressIndicator(
                  strokeWidth: 2.8,
                  color: Colors.white,
                ),
              )
            : Icon(
                player.isPlaying ? Icons.pause : Icons.play_arrow,
                color: Colors.white,
                shadows: const [
                  Shadow(color: Colors.black54, blurRadius: 12),
                ],
              ),
        onPressed: player.isLoading ? null : notifier.toggle,
      ),
      IconButton(
        iconSize: compact ? 28 : 36,
        icon: const Icon(Icons.skip_next, color: Colors.white),
        onPressed: notifier.next,
      ),
      IconButton(
        iconSize: compact ? 22 : 30,
        icon: const Icon(Icons.queue_music, color: Colors.white70),
        onPressed: !player.hasQueue ? null : () => _showQueue(context, ref),
      ),
    ];
    if (!compact) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: buttons,
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        child: SizedBox(
          width: math.max(260.0, constraints.maxWidth),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              buttons.first,
              Row(
                mainAxisSize: MainAxisSize.min,
                children: buttons.sublist(1, 4),
              ),
              buttons.last,
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showQueue(BuildContext context, WidgetRef ref) {
    return showQueueSheet(context, ref);
  }
}

/// 视频画质档位数值（'1080P' → 1080、'720p' → 720），无法解析返回 0。
/// 供起播失败的自动降档与错误面板的档位排序共用。
int _videoQualityRank(String label) {
  final match = RegExp(r'(\d{3,4})').firstMatch(label);
  return match == null ? 0 : int.parse(match.group(1)!);
}

/// MV/视频错误面板（参考 BakaMusic 的播放失败页）：中央描边圆环警示
/// 图标 + 标题/说明 +「重新加载」按钮 + 画质档位胶囊快捷切换。用于
/// 起播失败（自动降档也失败）与后台久置挂起两种场景。
class _VideoErrorPanel extends StatelessWidget {
  const _VideoErrorPanel({
    required this.error,
    required this.showBilibiliLogin,
    required this.choices,
    required this.currentQuality,
    this.onReload,
    this.onSelectQuality,
  });

  final String error;
  final bool showBilibiliLogin;
  final List<String> choices;
  final String currentQuality;
  final VoidCallback? onReload;
  final void Function(String quality)? onSelectQuality;

  @override
  Widget build(BuildContext context) {
    // 档位按清晰度从高到低排序、去重。
    final ranked = <String>[];
    for (final quality in choices) {
      if (!ranked.any(
        (existing) => existing.toLowerCase() == quality.toLowerCase(),
      )) {
        ranked.add(quality);
      }
    }
    ranked.sort((a, b) => _videoQualityRank(b).compareTo(_videoQualityRank(a)));
    return ColoredBox(
      color: Colors.black.withValues(alpha: .82),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.black.withValues(alpha: .35),
                  border: Border.all(color: Colors.white, width: 2.5),
                ),
                child: const Icon(
                  Icons.error_outline_rounded,
                  color: Colors.white,
                  size: 42,
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'MV 播放失败',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '请重新加载，或选择其他清晰度',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 28),
              OutlinedButton.icon(
                onPressed: onReload,
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white, width: 1.2),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 10,
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text(
                  '重新加载',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              if (ranked.length > 1 && onSelectQuality != null) ...[
                const SizedBox(height: 28),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final quality in ranked)
                      _buildQualityChip(quality, onSelectQuality!),
                  ],
                ),
              ],
              const SizedBox(height: 20),
              Text(
                error,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white38, fontSize: 11),
              ),
              if (showBilibiliLogin)
                Theme(
                  data: ThemeData.dark(),
                  child: const BilibiliLoginHint(),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQualityChip(
    String quality,
    void Function(String quality) onSelect,
  ) {
    final selected = quality.toLowerCase() == currentQuality.toLowerCase();
    return GestureDetector(
      onTap: selected ? null : () => onSelect(quality),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(
            color: selected ? Colors.white : Colors.white38,
            width: 1,
          ),
        ),
        child: Text(
          quality.toUpperCase(),
          style: TextStyle(
            color: selected ? Colors.black : Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
