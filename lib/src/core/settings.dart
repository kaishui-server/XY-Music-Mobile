import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 主题模式
enum ThemeModePreference { system, light, dark }

/// 播放详情页背景样式。
///
/// [coverBlur] 与 [particle]（粒子动效）已从设置中移除，枚举值仅为
/// 兼容旧持久化索引保留，读取时会被归一化为 [flowingLight]。
enum PlayerDetailBackgroundMode {
  coverBlur,
  wallpaperBlur,
  flowingLight,
  customImage,
  particle,
}

/// 播放详情页封面样式：经典方形、圆形旋转（参考 MusicFree）、沉浸式
/// （参考 MusicFree）、黑胶唱片（参考 BakaMusic）。
enum PlayerCoverStyle { classic, circle, immersive, vinyl }

/// 页面切换动画模式：平移（前后页同步推移）、层叠（前页滑入覆盖后页）、
/// 淡入淡出（两页交叉淡化）。
enum PageTransitionMode { slide, stack, fade }

/// 歌曲过渡方式：曲终切歌时的衔接策略。
///
/// - [off]：关闭，曲终直接切歌，与原行为完全一致；
/// - [crossfade]：淡入淡出，曲尾把上一首淡出到静音，新曲起播后淡入；
/// - [automix]：智能过渡，按当前曲长度自动决定过渡时长，短曲短过渡、
///   长曲长过渡，避免 30 秒试听曲被 10 秒过渡吃掉。
///
/// 注意：本工程受 `just_audio_background` 单播放器限制，做不到「上一首
/// 淡出的同时下一首淡入」的真·交叉淡化（见 song_transition.dart 注释），
/// 描述文案不要写成两路同时出声，否则与听感不符。
enum SongTransitionMode {
  off('关闭', '歌曲之间直接衔接，不做淡入淡出'),
  crossfade('淡入淡出', '曲尾淡出上一首，新曲起播后淡入'),
  automix('智能过渡', '按歌曲长度自动决定过渡长度');

  const SongTransitionMode(this.label, this.description);

  /// 设置页展示名。
  final String label;

  /// 设置页一行说明。
  final String description;

  bool get enabled => this != SongTransitionMode.off;

  /// 持久化值解析：未知/损坏值回退关闭，避免旧版本升级后行为突变。
  static SongTransitionMode fromName(String? raw) {
    final name = raw?.trim() ?? '';
    for (final mode in SongTransitionMode.values) {
      if (mode.name == name) return mode;
    }
    return SongTransitionMode.off;
  }
}

/// 歌曲过渡时长的可调范围（秒）：与 olbyine-music 的 2.5~10 秒口径一致，
/// 显式档位放宽到 1~12 秒以覆盖「短曲快速收尾」与「长曲顺滑过渡」两端。
const int kSongTransitionMinSeconds = 1;
const int kSongTransitionMaxSeconds = 12;
const int kSongTransitionDefaultSeconds = 5;

/// 过渡时长的可选档位（秒）：设置页下拉直接用这份清单，取值也统一收敛到
/// 最近的档位，避免出现「下拉框的当前值不在选项里」这类崩溃。
const List<int> kSongTransitionSecondsOptions = [2, 3, 4, 5, 6, 8, 10];

/// 把任意秒数收敛到 [kSongTransitionSecondsOptions] 中最近的一档。
int snapSongTransitionSeconds(int raw) {
  final value = raw.clamp(kSongTransitionMinSeconds, kSongTransitionMaxSeconds);
  var best = kSongTransitionSecondsOptions.first;
  for (final option in kSongTransitionSecondsOptions) {
    if ((option - value).abs() < (best - value).abs()) best = option;
  }
  return best;
}

/// 自定义壁纸（图片或视频动态背景）的铺放方式。
///
/// - [cover] 居中裁剪：等比放大到铺满屏幕后居中裁掉溢出的部分（默认，
///   不改变画面比例）；
/// - [fill] 完全铺满：不保持宽高比，直接拉伸到铺满整个屏幕。
///
/// 图片与视频共用同一份设置，保证两种壁纸外观一致。
enum BackgroundFitMode { cover, fill }

/// 首页顶栏侧边栏按钮的位置。
enum SidebarPosition { left, right }

/// 首页可自定义显隐的模块 id。「猜你想听」推荐面板在探索页固定展示，
/// 不参与首页自定义；首页默认全部开启，可手动关闭。
const kHomeModuleNowPlaying = 'nowPlaying';
const kHomeModuleHotComment = 'hotComment';
const kHomeModuleStatistics = 'statistics';
const kHomeModuleLeaderboard = 'leaderboard';

const kDefaultHomeModules = <String>[
  kHomeModuleNowPlaying,
  kHomeModuleHotComment,
  kHomeModuleStatistics,
  kHomeModuleLeaderboard,
];

/// 全部合法的首页模块 id，按首页默认展示顺序排列。
const kAllHomeModules = <String>[
  kHomeModuleNowPlaying,
  kHomeModuleHotComment,
  kHomeModuleStatistics,
  kHomeModuleLeaderboard,
];

/// 归一化首页模块列表：过滤合法 id 并去重。列表表示「已启用」的模块，
/// 不在列表中的模块视为已关闭，因此不做缺省补回；默认值在读取时判断。
List<String> normalizeHomeModules(Iterable<String> stored) {
  final normalized = <String>[];
  for (final id in stored) {
    if (kAllHomeModules.contains(id) && !normalized.contains(id)) {
      normalized.add(id);
    }
  }
  return normalized;
}

const kSidebarHome = 'home';
const kSidebarExplore = 'explore';
const kSidebarMusicLibrary = 'musicLibrary';
const kSidebarPlugins = 'plugins';
const kSidebarAccount = 'account';
const kSidebarRecognize = 'recognize';
const kSidebarDownloads = 'downloads';
const kSidebarSettings = 'settings';

const kDefaultSidebarItemOrder = <String>[
  kSidebarHome,
  kSidebarExplore,
  kSidebarMusicLibrary,
  kSidebarPlugins,
  kSidebarAccount,
  kSidebarRecognize,
  kSidebarDownloads,
  kSidebarSettings,
];

List<String> normalizeSidebarItemOrder(Iterable<String> stored) {
  final normalized = <String>[];
  for (final id in stored) {
    if (kDefaultSidebarItemOrder.contains(id) && !normalized.contains(id)) {
      normalized.add(id);
    }
  }
  for (final id in kDefaultSidebarItemOrder) {
    if (!normalized.contains(id)) normalized.add(id);
  }
  return normalized;
}

/// 自定义底栏最多同时展示的目的地数量（Material 导航规范：2-5 个）。
const kBottomBarItemLimit = 5;

/// 归一化底栏条目：过滤合法目的地 id、去重并限制数量上限。
List<String> normalizeBottomBarItemIds(Iterable<String> stored) {
  final normalized = <String>[];
  for (final id in stored) {
    if (kDefaultSidebarItemOrder.contains(id) &&
        !normalized.contains(id) &&
        normalized.length < kBottomBarItemLimit) {
      normalized.add(id);
    }
  }
  return normalized;
}

// ---- 音乐库分页（收藏 / 歌单 / 本地音乐 / 最近播放 / 播放列表）----

const kMusicLibraryTabFavorites = 'favorites';
const kMusicLibraryTabPlaylists = 'playlists';
const kMusicLibraryTabLocal = 'local';
const kMusicLibraryTabRecent = 'recent';
const kMusicLibraryTabQueue = 'queue';

/// 音乐库分页的默认顺序（也是合法 id 全集）。
const kDefaultMusicLibraryTabOrder = <String>[
  kMusicLibraryTabFavorites,
  kMusicLibraryTabPlaylists,
  kMusicLibraryTabLocal,
  kMusicLibraryTabRecent,
  kMusicLibraryTabQueue,
];

/// 归一化音乐库分页顺序：过滤合法 id、去重并补齐缺失项。
///
/// 与侧边栏一致——顺序列表始终是全集，隐藏与否由
/// [AppSettings.musicLibraryHiddenTabs] 单独表达，避免新增分页后
/// 老用户的顺序列表缺项而丢分页。
List<String> normalizeMusicLibraryTabOrder(Iterable<String> stored) {
  final normalized = <String>[];
  for (final id in stored) {
    if (kDefaultMusicLibraryTabOrder.contains(id) && !normalized.contains(id)) {
      normalized.add(id);
    }
  }
  for (final id in kDefaultMusicLibraryTabOrder) {
    if (!normalized.contains(id)) normalized.add(id);
  }
  return normalized;
}

/// 播放过程中发生错误时的处理方式。
enum PlaybackFailureAction { playNext, pause }

/// 播放失败策略步骤：降低音质 / 换源播放 / 跳下一首 / 暂停播放。
///
/// 用户可拖动排序；播放失败时按优先级依次尝试（重试次数与各步骤
/// 计数用尽后落到下一档）。旧设置 playbackFailureAction 只有两档，会
/// 迁移到该优先级列表。
enum PlaybackFailureStep { lowerQuality, switchSource, playNext, pause }

/// 点击歌曲播放时的入队方式。
///
/// - [wholeList]：把点中歌曲所在的整个列表加入播放队列（默认，原有行为）；
/// - [singleSong]：仅把点中的这一首加入播放队列。
enum PlaySongQueueMode { wholeList, singleSong }

const kDefaultPlaybackFailurePriority = <PlaybackFailureStep>[
  PlaybackFailureStep.lowerQuality,
  PlaybackFailureStep.switchSource,
  PlaybackFailureStep.playNext,
  PlaybackFailureStep.pause,
];

/// 归一化播放失败策略优先级：过滤非法值、去重，并补全缺失的步骤。
/// 若存储值恰好是旧版默认三步（未含“降低音质”），直接升级为当前
/// 默认顺序，避免升级用户把降音质补到队尾而几乎轮不到。
List<PlaybackFailureStep> normalizePlaybackFailurePriority(
  List<PlaybackFailureStep> stored,
) {
  const legacyDefault = <PlaybackFailureStep>[
    PlaybackFailureStep.switchSource,
    PlaybackFailureStep.playNext,
    PlaybackFailureStep.pause,
  ];
  final storedSet = stored.toSet();
  if (storedSet.length == legacyDefault.length &&
      legacyDefault.every(storedSet.contains)) {
    return [...kDefaultPlaybackFailurePriority];
  }
  final normalized = <PlaybackFailureStep>[...stored];
  for (final step in kDefaultPlaybackFailurePriority) {
    if (!normalized.contains(step)) normalized.add(step);
  }
  return normalized;
}

/// 歌词逐字高亮样式。
///
/// `wordByWord` 是旧版逐词切换高亮，`progressive` 会在每个词内部从左到右
/// 逐渐填充高亮，`none` 则使用普通歌词文本。
enum LyricWordEffectMode { wordByWord, progressive, none }

/// 播放详情页歌词的水平显示位置。
enum LyricDisplayAlignment { left, center, right }

/// 播放详情页歌词默认颜色：已播=纯白，未播=白 55% alpha
/// （0x8C = 140/255 ≈ 0.55，与历史「未播行透明度 .55」渲染观感一致）。
const kDefaultPlayerLyricPlayedColor = 0xFFFFFFFF;
const kDefaultPlayerLyricUnplayedColor = 0x8CFFFFFF;

/// 歌词辉光模糊半径：播放页与首页迷你播放栏共用，保证两处观感一致。
/// 对齐 EchoTide 的 `Shadow(activeColor α=0.65, blurRadius=7)`；Flutter 的
/// `Shadow.blurRadius` 会先折算成高斯 sigma，故取略大的 8 作为等效值。
const double kLyricGlowBlurRadius = 8;

/// 扫描支持的主流音频格式大类（与 Rust 白名单展开对应）。
/// wma/ape 与 MusicFree 的本地音乐支持格式对齐（opus 归入 ogg 大类）。
const kSupportedScanFormats = <String>[
  'flac',
  'mp3',
  'wav',
  'aac',
  'm4a',
  'ogg',
  'aiff',
  'wma',
  'ape',
];

/// WebDAV 备份默认服务器地址（坚果云），新建配置时预填。
const kDefaultWebdavServerUrl = 'https://dav.jianguoyun.com/dav/';

/// WebDAV 备份的远端固定目录（挂载在服务器地址之下）。
const kWebdavBackupDirName = 'XYMusic';

/// 备份内容分段 key：与「备份内容」勾选项一一对应。
const kBackupSectionFavorites = 'favorites';
const kBackupSectionPlaylists = 'playlists';
const kBackupSectionPlugins = 'plugins';
const kBackupSectionSettings = 'settings';

/// 全部备份内容分段（顺序即展示顺序：收藏 → 歌单 → 插件 → 设置）。
const kAllBackupSections = <String>[
  kBackupSectionFavorites,
  kBackupSectionPlaylists,
  kBackupSectionPlugins,
  kBackupSectionSettings,
];

/// 归一化备份内容选择：过滤未知 key 并按展示顺序重排；老用户无该配置
/// （null）或存了非法/空值时回退为四项全选，避免导出空备份。
List<String> normalizeBackupSections(Iterable<String>? stored) {
  if (stored == null) return kAllBackupSections;
  final kept = {
    for (final key in kAllBackupSections)
      if (stored.contains(key)) key,
  };
  if (kept.isEmpty) return kAllBackupSections;
  return kAllBackupSections.where(kept.contains).toList();
}

/// 移动端只使用 0=列表循环、1=单曲循环、2=随机播放。
///
/// 旧版 Rust/桌面端会话曾允许用 3 表示单曲循环；升级或导入旧数据库时
/// 必须迁移为 1，其他损坏值回退为列表循环，避免播放页按图标下标取值崩溃。
int normalizePlayMode(int value) {
  if (value == 3) return 1;
  return value >= 0 && value <= 2 ? value : 0;
}

/// 全局设置（小而美：仅移动端必需项，key 语义与桌面端一致）。
class AppSettings {
  const AppSettings({
    this.volume = 1.0,
    this.playMode = 0, // 0 顺序(列表循环) 1 单曲循环 2 随机
    this.playbackFailureAction = PlaybackFailureAction.pause,
    // 播放失败策略：失败后优先重试当前歌、自动换源、按优先级走后续动作。
    this.playbackRetryCount = 1,
    this.playbackSwitchSourceCount = 2,
    this.playbackFailurePriority = kDefaultPlaybackFailurePriority,
    // 点击歌曲播放时：整列表入队（默认）或仅当前歌曲入队。
    this.playSongQueueMode = PlaySongQueueMode.wholeList,
    this.playOtherAudioWithoutInterruption = false,
    this.lastTab = 0,
    // 默认不常亮：屏幕是播放器耗电排行第一项（30~50%），亮屏连播 2 小时
    // 实测约 18.7mA / 2425mAh，而熄屏放歌只需 2~4mA。需要边看歌词边听时
    // 由用户在设置里主动打开，且仅在播放页可见 + 前台时才真正生效。
    this.keepScreenOn = false,
    // 音量键调节应用内音量（不动系统媒体音量，车机上不影响导航等）。
    this.volumeKeyControlsAppVolume = true,
    this.themeMode = ThemeModePreference.system,
    this.accentColor = 0xFFEC4141,
    this.dynamicColor = false,
    this.fontFamily = '',
    this.sidebarPosition = SidebarPosition.left,
    this.sidebarItemOrder = kDefaultSidebarItemOrder,
    this.sidebarHiddenItems = const <String>[],
    this.landscapeSidebarWidth = 176.0,
    this.bottomBarEnabled = false,
    this.bottomBarItemIds = const <String>[],
    this.bottomBarShowLabels = true,
    this.musicLibraryTabOrder = kDefaultMusicLibraryTabOrder,
    this.musicLibraryHiddenTabs = const <String>[],
    this.musicLibrarySortMemoryEnabled = true,
    this.musicLibraryTabSorts = const <String>[],
    // 首次启动欢迎/初始化向导是否已完成（跳过或走完都算完成）。
    this.welcomeSetupCompleted = false,
    this.customBackgroundPath = '',
    this.backgroundFitMode = BackgroundFitMode.cover,
    this.customBackgroundBlur = 18.0,
    this.customBackgroundFade = 0.0,
    this.playerDetailCustomImagePath = '',
    this.playerDetailBackgroundMode = PlayerDetailBackgroundMode.flowingLight,
    // 自定义图片/壁纸背景上的暗色压暗遮罩开关（关闭后纯色背景不变暗）。
    this.playerDetailBackgroundDim = true,
    this.playerCoverStyle = PlayerCoverStyle.classic,
    this.vinylTonearm = true,
    this.pageTransitionMode = PageTransitionMode.fade,
    // 预测性返回手势（Android 14+）：系统左缘侧滑时，页面跟手后退并预览
    // 上一页，松手后再提交或回弹。关闭后侧滑退回系统默认的直接返回。
    this.predictiveBack = true,
    this.landscapeImmersiveLyrics = false,
    this.portraitImmersiveLyrics = true,
    this.homeModules = kDefaultHomeModules,
    // 列表中的网络歌曲（导入歌单/搜索结果）是否加载网络封面。
    this.showPlaylistSongCovers = true,
    this.onlineDefaultQuality = '320k',
    this.qqSourceApiKey = '',
    this.qqSourceApiUrl = '',
    this.libraryMinDurationSeconds = 0,
    // 网络搜索并发数（搜索线程）：0 = 全部并行（默认），1~5 = 最多同时
    // 请求 N 个平台/插件。洛雪插件选「全部平台」时默认并行请求全部
    // 5 个平台，弱网下影响运行且浪费调用次数，可限制并发。
    this.searchConcurrency = 0,
    this.showLyricsTranslation = true,
    this.showLyricsRomaji = true,
    // 播放详情页歌词页：单击歌词行调整播放进度（默认开启）。
    this.lyricTapSeek = true,
    this.lyricWordEffectMode = LyricWordEffectMode.progressive,
    this.lyricGlowEnabled = false,
    this.lyricDisplayAlignment = LyricDisplayAlignment.left,
    this.lyricFontSize = 22.0,
    this.miniLyricFontSize = 14.0,
    this.playerLyricPlayedColor = kDefaultPlayerLyricPlayedColor,
    this.playerLyricUnplayedColor = kDefaultPlayerLyricUnplayedColor,
    this.desktopLyricsEnabled = false,
    this.bluetoothLyricsEnabled = false,
    this.desktopLyricsHideInApp = true,
    // 暂停时隐藏桌面歌词（悬浮窗歌词内容隐藏，恢复播放重新显示）。
    this.desktopLyricsHideOnPause = false,
    this.desktopLyricsShowWordEffect = true,
    this.desktopLyricsLocked = false,
    this.desktopLyricsNoBackground = true,
    this.desktopLyricsLyricColor = 0xFFFFFFFF,
    this.desktopLyricsTranslationColor = 0xFFE1E1E6,
    this.desktopLyricsLyricFontSize = 24.0,
    this.desktopLyricsTranslationFontSize = 13.0,
    this.desktopLyricsBackgroundColor = 0xFF18181C,
    this.desktopLyricsBackgroundOpacity = .85,
    this.desktopLyricsVerticalPercent = 90.0,
    this.skipHeadSeconds = 0.0,
    this.skipTailSeconds = 0.0,
    // 歌曲过渡（曲尾淡出 + 起播淡入）：默认关闭，保证升级后听感与旧版一致。
    this.songTransitionMode = SongTransitionMode.off,
    this.songTransitionSeconds = kSongTransitionDefaultSeconds,
    this.miniPlayerOverlayEnabled = false,
    this.downloadPath = '',
    this.downloadQuality = '320k',
    this.askDownloadDetails = true,
    this.pluginInstallSkipVersionCheck = false,
    this.pluginKindGroupingEnabled = true,
    this.downloadLyrics = true,
    this.downloadWriteMetadata = true,
    this.downloadFilenameTemplate = '{artist} - {title}',
    this.organizeRule = '{Artist}/{Album}/{Title}',
    this.scanFormats = kSupportedScanFormats,
    this.scanSkipVideoFiles = false,
    this.equalizerEnabled = false,
    this.equalizerGains = const [],
    this.webdavServerUrl = kDefaultWebdavServerUrl,
    this.webdavUsername = '',
    this.webdavKeepLatestOnly = false,
    this.backupSections = kAllBackupSections,
  });

  final double volume;
  final int playMode;
  final PlaybackFailureAction playbackFailureAction;

  /// 播放失败后优先重试当前歌曲的次数（应对偶发网络抖动）。
  final int playbackRetryCount;

  /// 自动换源的最大尝试次数（在已启用的其他音源中找同名歌曲）。
  final int playbackSwitchSourceCount;

  /// 播放失败策略优先级（换源播放 → 跳下一首 → 暂停播放，可排序）。
  final List<PlaybackFailureStep> playbackFailurePriority;

  /// 点击歌曲播放时的入队方式（整列表 / 仅当前歌曲）。
  final PlaySongQueueMode playSongQueueMode;
  final bool playOtherAudioWithoutInterruption;
  final int lastTab;
  /// 播放页可见且前台时保持屏幕常亮。
  ///
  /// 默认关闭。仅作为「用户牌」开关：真正生效还要求播放页处于可见状态
  /// 且 App 在前台（见 player_page 的常亮同步），在列表页浏览时不会因
  /// 歌在播就把屏幕钉亮。
  final bool keepScreenOn;

  /// 音量键调节应用内音量：应用前台时拦截音量键，只调本应用播放音量，
  /// 不动系统媒体音量（车机上不影响导航等其他声音）。
  final bool volumeKeyControlsAppVolume;
  final ThemeModePreference themeMode;
  final int accentColor;

  /// 使用 Android 12+ 系统 Material You 动态取色。
  final bool dynamicColor;

  /// 全局自定义字体的 family 名（'' = 系统默认）。字体文件由设置页
  /// 选择后复制到应用文档目录，启动时通过 FontLoader 注册。
  final String fontFamily;
  final SidebarPosition sidebarPosition;
  final List<String> sidebarItemOrder;
  final List<String> sidebarHiddenItems;

  /// 横屏常驻侧栏宽度（px）：60 为仅图标态，低于 120 自动按仅图标渲染。
  final double landscapeSidebarWidth;

  /// 自定义底栏开关：默认关闭，完成条目自定义（≥2 项）后自动开启。
  final bool bottomBarEnabled;

  /// 底栏展示的目的地 id（顺序即显示顺序，2-5 个）。
  final List<String> bottomBarItemIds;

  /// 底栏是否显示条目文字；关闭后仅显示图标（紧凑样式）。
  final bool bottomBarShowLabels;

  /// 音乐库分页顺序（顺序即 TabBar 显示顺序，始终含全部分页 id）。
  final List<String> musicLibraryTabOrder;

  /// 音乐库中被隐藏的分页 id（不在其中的分页正常显示，至少保留 1 个）。
  final List<String> musicLibraryHiddenTabs;

  /// 是否记住各分页的歌曲排序方式；关闭后每次进入分页回到默认排序。
  final bool musicLibrarySortMemoryEnabled;

  /// 各分页记住的歌曲排序方式，元素编码为 `tabId|sortKey|desc`（1/0）。
  final List<String> musicLibraryTabSorts;

  /// 首次启动欢迎/初始化向导是否已完成（跳过或走完都算完成）。
  /// false 时应用根节点叠加全屏欢迎页（覆盖侧边栏与底栏）。
  final bool welcomeSetupCompleted;
  final String customBackgroundPath;

  /// 自定义壁纸（图片/视频动态背景）的铺放方式，默认居中裁剪。
  final BackgroundFitMode backgroundFitMode;
  final double customBackgroundBlur;

  /// 自定义壁纸的背景淡化强度（0~1），叠加在基础蒙层之上：深色模式加黑
  /// 蒙层、浅色模式加白蒙层，数值越高壁纸越暗（深色）/ 越白（浅色）。
  final double customBackgroundFade;
  final String playerDetailCustomImagePath;
  final PlayerDetailBackgroundMode playerDetailBackgroundMode;

  /// 自定义图片/壁纸背景上的暗色压暗遮罩开关。
  final bool playerDetailBackgroundDim;
  final PlayerCoverStyle playerCoverStyle;

  /// 黑胶唱片封面是否显示唱针（复刻 BakaMusic 经典款唱针）。
  final bool vinylTonearm;
  final PageTransitionMode pageTransitionMode;

  /// 预测性返回手势：系统侧滑时页面是否跟手后退并预览上一页
  /// （仅 Android 14 / API 34 及以上生效）。
  final bool predictiveBack;

  /// 横屏播放页沉浸式歌词：开启后右侧仅显示歌词，点按弹出播放栏。
  final bool landscapeImmersiveLyrics;

  /// 竖屏播放页沉浸式歌词（默认开启）：开启后封面页/歌词页铺满
  /// 内容区，点击原播放栏位置弹出播放栏，左右翻页时播放栏保持
  /// 显示，5 秒无操作自动隐藏（与横屏一致）。
  final bool portraitImmersiveLyrics;

  /// 首页已启用的模块 id（猜你想听固定展示，不在列表中即关闭）。
  final List<String> homeModules;

  /// 列表中的网络歌曲（导入歌单/搜索结果）是否加载网络封面。关闭后
  /// 这类歌曲在列表中显示渐变占位图，跳过逐首下载网络封面，加快
  /// 大歌单的打开速度；本地歌曲封面走本地缓存，不受影响。
  final bool showPlaylistSongCovers;
  final String onlineDefaultQuality;

  /// QQ 音乐 Source API 卡密（X-API-KEY）。配置后 QQ（tx）歌曲的播放
  /// 解析优先走 Source API（与 MusicFree L1/L2 插件同通道），支持
  /// 母带/全景声等全部档位；留空时仅使用洛雪音源脚本解析。
  final String qqSourceApiKey;

  /// Source API 接口地址，留空使用默认地址。
  final String qqSourceApiUrl;
  final int libraryMinDurationSeconds;

  /// 网络搜索并发数（搜索线程）：0 = 全部并行，1~5 = 最多同时请求
  /// N 个平台/插件（作用于洛雪多平台搜索与多插件 tab 并行）。
  final int searchConcurrency;
  final bool showLyricsTranslation;

  /// 播放详情页歌词是否显示罗马音/音译行（有罗马音数据时）。
  final bool showLyricsRomaji;

  /// 播放详情页歌词页：单击歌词行调整播放进度。
  final bool lyricTapSeek;
  final LyricWordEffectMode lyricWordEffectMode;

  /// 逐字歌词（卡拉OK式逐字高亮）是否给已唱部分叠加辉光。默认关闭，
  /// 保持与历史版本一致的纯色渲染。
  final bool lyricGlowEnabled;
  final LyricDisplayAlignment lyricDisplayAlignment;

  /// 播放详情页歌词的基础字号（未选中行）。选中行在此基础上放大。
  final double lyricFontSize;

  /// 播放页封面下方迷你歌词的主行字号；超过单行阈值时自动只显示主行。
  final double miniLyricFontSize;

  /// 播放详情页歌词「已播放」文字颜色（ARGB）。
  final int playerLyricPlayedColor;

  /// 播放详情页歌词「未播放」文字颜色（ARGB）。
  final int playerLyricUnplayedColor;
  final bool desktopLyricsEnabled;
  final bool bluetoothLyricsEnabled;
  final bool desktopLyricsHideInApp;

  /// 暂停时隐藏桌面歌词：开启后播放器暂停（未结束）时悬浮窗歌词内容
  /// 隐藏，恢复播放后重新显示。
  final bool desktopLyricsHideOnPause;
  final bool desktopLyricsShowWordEffect;
  final bool desktopLyricsLocked;
  final bool desktopLyricsNoBackground;
  final int desktopLyricsLyricColor;
  final int desktopLyricsTranslationColor;
  final double desktopLyricsLyricFontSize;
  final double desktopLyricsTranslationFontSize;
  final int desktopLyricsBackgroundColor;
  final double desktopLyricsBackgroundOpacity;

  /// 桌面歌词纵向位置（百分制）：0 = 屏幕最顶端，50 = 屏幕正中，
  /// 100 = 屏幕最底端。原生侧按整屏高度（含状态栏）换算实际像素位置，
  /// 拖动手势也会把结果换算回百分制回传。
  final double desktopLyricsVerticalPercent;

  /// 播放跳过头部秒数：起播时直接定位到该秒（自定义播放起止区间）。
  final double skipHeadSeconds;

  /// 播放跳过尾部秒数：播放到「总时长 - 该秒」时视为播放完成并切歌。
  final double skipTailSeconds;

  /// 歌曲过渡方式：关闭 / 淡入淡出 / 智能过渡（见 [SongTransitionMode]）。
  final SongTransitionMode songTransitionMode;

  /// 歌曲过渡时长（秒）：[SongTransitionMode.crossfade] 下为固定淡化时长；
  /// [SongTransitionMode.automix] 下作为上限参考，实际时长按曲长自动收敛。
  final int songTransitionSeconds;

  /// 迷你播放器悬浮窗：开启后通知栏单击媒体卡片会弹出系统级浮窗，浮窗内的
  /// 封面/标题/进度条与切歌按钮均可直接操作，无需切回应用。默认关闭。
  final bool miniPlayerOverlayEnabled;

  /// 兼容旧调用方：只要不是“不显示逐字”就视为已开启逐字效果。
  bool get enableWordEffect => lyricWordEffectMode != LyricWordEffectMode.none;
  final String downloadPath;
  final String downloadQuality;
  final bool askDownloadDetails;

  /// 安装插件时不校验版本：同名（同 ID）插件来自不同订阅源时也直接覆盖，
  /// 不做版本高低比较。默认关闭（校验版本），避免多个订阅源互相覆盖。
  final bool pluginInstallSkipVersionCheck;

  /// 插件分类管理：搜索页插件 Tab 是否按「插件管理」里的分类分栏顺序重排。
  /// 关闭时搜索页插件顺序完全跟随插件管理页的插件拖动顺序。
  final bool pluginKindGroupingEnabled;
  final bool downloadLyrics;

  /// 下载后向音频文件写入元数据标签（标题/艺术家/专辑/歌词/封面）。
  final bool downloadWriteMetadata;

  /// 在线下载文件命名模板。可用变量：{title} {artist} {album} {quality}
  /// {platform} {id}。空变量会被剔除，分隔符（如 " - "）随变量一起清理。
  final String downloadFilenameTemplate;
  final String organizeRule;
  final List<String> scanFormats;

  /// 扫描时是否排除视频文件（.mp4 / .m4v 等）。m4a 大类默认把 mp4
  /// 扩展名一并纳入白名单（.mp4 容器里确实可能只装纯音频 AAC），但
  /// 实际更常见的是整段 MV：入库后混进歌单，播放又没有可用音轨。
  /// 开启后从扫描白名单剔除视频容器扩展名；Rust 侧扫描是增量 diff，
  /// 磁盘候选集里不再出现的库记录会被 prune，故重扫即可清出旧视频。
  final bool scanSkipVideoFiles;

  /// 均衡器（音效）总开关：关闭时直通原始音频。
  final bool equalizerEnabled;

  /// 均衡器各频段增益（dB）。频段数量随设备而异（常见 5 段），
  /// 应用时按下标对齐，超出设备频段数的部分忽略。
  final List<double> equalizerGains;

  /// WebDAV 备份服务器地址（如坚果云 `https://dav.jianguoyun.com/dav/`）。
  final String webdavServerUrl;

  /// WebDAV 备份账号名（密码不落 shared_preferences，见 SecureStore）。
  final String webdavUsername;

  /// 勾选后每次上传成功只保留服务器上的最新一份备份。
  final bool webdavKeepLatestOnly;

  /// 备份内容选择（收藏 / 歌单 / 插件与用户变量 / 设置与主题）。
  ///
  /// 取值见 [kAllBackupSections]。本地导出与 WebDAV 备份共用这一份选择：
  /// 由「备份内容」行单独编辑并持久化，导出/上传时直接读取，
  /// 不再每次操作前弹框询问。
  final List<String> backupSections;

  AppSettings copyWith({
    double? volume,
    int? playMode,
    PlaybackFailureAction? playbackFailureAction,
    int? playbackRetryCount,
    int? playbackSwitchSourceCount,
    List<PlaybackFailureStep>? playbackFailurePriority,
    PlaySongQueueMode? playSongQueueMode,
    bool? playOtherAudioWithoutInterruption,
    int? lastTab,
    bool? keepScreenOn,
    bool? volumeKeyControlsAppVolume,
    ThemeModePreference? themeMode,
    int? accentColor,
    bool? dynamicColor,
    String? fontFamily,
    SidebarPosition? sidebarPosition,
    List<String>? sidebarItemOrder,
    List<String>? sidebarHiddenItems,
    double? landscapeSidebarWidth,
    bool? bottomBarEnabled,
    List<String>? bottomBarItemIds,
    bool? bottomBarShowLabels,
    List<String>? musicLibraryTabOrder,
    List<String>? musicLibraryHiddenTabs,
    bool? musicLibrarySortMemoryEnabled,
    List<String>? musicLibraryTabSorts,
    bool? welcomeSetupCompleted,
    String? customBackgroundPath,
    BackgroundFitMode? backgroundFitMode,
    double? customBackgroundBlur,
    double? customBackgroundFade,
    String? playerDetailCustomImagePath,
    PlayerDetailBackgroundMode? playerDetailBackgroundMode,
    bool? playerDetailBackgroundDim,
    PlayerCoverStyle? playerCoverStyle,
    bool? vinylTonearm,
    PageTransitionMode? pageTransitionMode,
    bool? predictiveBack,
    bool? landscapeImmersiveLyrics,
    bool? portraitImmersiveLyrics,
    List<String>? homeModules,
    bool? showPlaylistSongCovers,
    String? onlineDefaultQuality,
    String? qqSourceApiKey,
    String? qqSourceApiUrl,
    int? libraryMinDurationSeconds,
    int? searchConcurrency,
    bool? showLyricsTranslation,
    bool? showLyricsRomaji,
    bool? lyricTapSeek,
    LyricWordEffectMode? lyricWordEffectMode,
    bool? lyricGlowEnabled,
    LyricDisplayAlignment? lyricDisplayAlignment,
    double? lyricFontSize,
    double? miniLyricFontSize,
    int? playerLyricPlayedColor,
    int? playerLyricUnplayedColor,
    bool? desktopLyricsEnabled,
    bool? bluetoothLyricsEnabled,
    bool? desktopLyricsHideInApp,
    bool? desktopLyricsHideOnPause,
    bool? desktopLyricsShowWordEffect,
    bool? desktopLyricsLocked,
    bool? desktopLyricsNoBackground,
    int? desktopLyricsLyricColor,
    int? desktopLyricsTranslationColor,
    double? desktopLyricsLyricFontSize,
    double? desktopLyricsTranslationFontSize,
    int? desktopLyricsBackgroundColor,
    double? desktopLyricsBackgroundOpacity,
    double? desktopLyricsVerticalPercent,
    double? skipHeadSeconds,
    double? skipTailSeconds,
    SongTransitionMode? songTransitionMode,
    int? songTransitionSeconds,
    bool? miniPlayerOverlayEnabled,
    String? downloadPath,
    String? downloadQuality,
    bool? askDownloadDetails,
    bool? pluginInstallSkipVersionCheck,
    bool? pluginKindGroupingEnabled,
    bool? downloadLyrics,
    bool? downloadWriteMetadata,
    String? downloadFilenameTemplate,
    String? organizeRule,
    List<String>? scanFormats,
    bool? scanSkipVideoFiles,
    bool? equalizerEnabled,
    List<double>? equalizerGains,
    String? webdavServerUrl,
    String? webdavUsername,
    bool? webdavKeepLatestOnly,
    List<String>? backupSections,
  }) {
    return AppSettings(
      volume: volume ?? this.volume,
      playMode: playMode ?? this.playMode,
      playbackFailureAction:
          playbackFailureAction ?? this.playbackFailureAction,
      playbackRetryCount: playbackRetryCount ?? this.playbackRetryCount,
      playbackSwitchSourceCount:
          playbackSwitchSourceCount ?? this.playbackSwitchSourceCount,
      playbackFailurePriority: playbackFailurePriority != null
          ? normalizePlaybackFailurePriority(playbackFailurePriority)
          : this.playbackFailurePriority,
      playSongQueueMode: playSongQueueMode ?? this.playSongQueueMode,
      playOtherAudioWithoutInterruption:
          playOtherAudioWithoutInterruption ??
          this.playOtherAudioWithoutInterruption,
      lastTab: lastTab ?? this.lastTab,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      volumeKeyControlsAppVolume:
          volumeKeyControlsAppVolume ?? this.volumeKeyControlsAppVolume,
      themeMode: themeMode ?? this.themeMode,
      accentColor: accentColor ?? this.accentColor,
      dynamicColor: dynamicColor ?? this.dynamicColor,
      fontFamily: fontFamily ?? this.fontFamily,
      sidebarPosition: sidebarPosition ?? this.sidebarPosition,
      sidebarItemOrder: sidebarItemOrder ?? this.sidebarItemOrder,
      sidebarHiddenItems: sidebarHiddenItems ?? this.sidebarHiddenItems,
      landscapeSidebarWidth:
          landscapeSidebarWidth ?? this.landscapeSidebarWidth,
      bottomBarEnabled: bottomBarEnabled ?? this.bottomBarEnabled,
      bottomBarItemIds: bottomBarItemIds ?? this.bottomBarItemIds,
      bottomBarShowLabels: bottomBarShowLabels ?? this.bottomBarShowLabels,
      musicLibraryTabOrder:
          musicLibraryTabOrder ?? this.musicLibraryTabOrder,
      musicLibraryHiddenTabs:
          musicLibraryHiddenTabs ?? this.musicLibraryHiddenTabs,
      musicLibrarySortMemoryEnabled:
          musicLibrarySortMemoryEnabled ?? this.musicLibrarySortMemoryEnabled,
      musicLibraryTabSorts:
          musicLibraryTabSorts ?? this.musicLibraryTabSorts,
      welcomeSetupCompleted:
          welcomeSetupCompleted ?? this.welcomeSetupCompleted,
      customBackgroundPath: customBackgroundPath ?? this.customBackgroundPath,
      backgroundFitMode: backgroundFitMode ?? this.backgroundFitMode,
      customBackgroundBlur: customBackgroundBlur ?? this.customBackgroundBlur,
      customBackgroundFade: customBackgroundFade ?? this.customBackgroundFade,
      playerDetailCustomImagePath:
          playerDetailCustomImagePath ?? this.playerDetailCustomImagePath,
      playerDetailBackgroundMode:
          playerDetailBackgroundMode ?? this.playerDetailBackgroundMode,
      playerDetailBackgroundDim:
          playerDetailBackgroundDim ?? this.playerDetailBackgroundDim,
      playerCoverStyle: playerCoverStyle ?? this.playerCoverStyle,
    vinylTonearm: vinylTonearm ?? this.vinylTonearm,
    pageTransitionMode: pageTransitionMode ?? this.pageTransitionMode,
      predictiveBack: predictiveBack ?? this.predictiveBack,
      landscapeImmersiveLyrics:
          landscapeImmersiveLyrics ?? this.landscapeImmersiveLyrics,
      portraitImmersiveLyrics:
          portraitImmersiveLyrics ?? this.portraitImmersiveLyrics,
      homeModules: homeModules ?? this.homeModules,
      showPlaylistSongCovers:
          showPlaylistSongCovers ?? this.showPlaylistSongCovers,
      onlineDefaultQuality: onlineDefaultQuality ?? this.onlineDefaultQuality,
      qqSourceApiKey: qqSourceApiKey ?? this.qqSourceApiKey,
      qqSourceApiUrl: qqSourceApiUrl ?? this.qqSourceApiUrl,
      libraryMinDurationSeconds:
          libraryMinDurationSeconds ?? this.libraryMinDurationSeconds,
      searchConcurrency: searchConcurrency ?? this.searchConcurrency,
      showLyricsTranslation:
          showLyricsTranslation ?? this.showLyricsTranslation,
      showLyricsRomaji: showLyricsRomaji ?? this.showLyricsRomaji,
      lyricTapSeek: lyricTapSeek ?? this.lyricTapSeek,
      lyricWordEffectMode: lyricWordEffectMode ?? this.lyricWordEffectMode,
      lyricGlowEnabled: lyricGlowEnabled ?? this.lyricGlowEnabled,
      lyricDisplayAlignment:
          lyricDisplayAlignment ?? this.lyricDisplayAlignment,
      lyricFontSize: lyricFontSize ?? this.lyricFontSize,
      miniLyricFontSize: miniLyricFontSize ?? this.miniLyricFontSize,
      playerLyricPlayedColor:
          playerLyricPlayedColor ?? this.playerLyricPlayedColor,
      playerLyricUnplayedColor:
          playerLyricUnplayedColor ?? this.playerLyricUnplayedColor,
      desktopLyricsEnabled: desktopLyricsEnabled ?? this.desktopLyricsEnabled,
      bluetoothLyricsEnabled:
          bluetoothLyricsEnabled ?? this.bluetoothLyricsEnabled,
      desktopLyricsHideInApp:
          desktopLyricsHideInApp ?? this.desktopLyricsHideInApp,
      desktopLyricsHideOnPause:
          desktopLyricsHideOnPause ?? this.desktopLyricsHideOnPause,
      desktopLyricsShowWordEffect:
          desktopLyricsShowWordEffect ?? this.desktopLyricsShowWordEffect,
      desktopLyricsLocked: desktopLyricsLocked ?? this.desktopLyricsLocked,
      desktopLyricsNoBackground:
          desktopLyricsNoBackground ?? this.desktopLyricsNoBackground,
      desktopLyricsLyricColor:
          desktopLyricsLyricColor ?? this.desktopLyricsLyricColor,
      desktopLyricsTranslationColor:
          desktopLyricsTranslationColor ?? this.desktopLyricsTranslationColor,
      desktopLyricsLyricFontSize:
          desktopLyricsLyricFontSize ?? this.desktopLyricsLyricFontSize,
      desktopLyricsTranslationFontSize:
          desktopLyricsTranslationFontSize ??
          this.desktopLyricsTranslationFontSize,
      desktopLyricsBackgroundColor:
          desktopLyricsBackgroundColor ?? this.desktopLyricsBackgroundColor,
      desktopLyricsBackgroundOpacity:
          desktopLyricsBackgroundOpacity ?? this.desktopLyricsBackgroundOpacity,
      desktopLyricsVerticalPercent:
          desktopLyricsVerticalPercent ?? this.desktopLyricsVerticalPercent,
      skipHeadSeconds: skipHeadSeconds ?? this.skipHeadSeconds,
      skipTailSeconds: skipTailSeconds ?? this.skipTailSeconds,
      songTransitionMode: songTransitionMode ?? this.songTransitionMode,
      songTransitionSeconds:
          songTransitionSeconds ?? this.songTransitionSeconds,
      miniPlayerOverlayEnabled:
          miniPlayerOverlayEnabled ?? this.miniPlayerOverlayEnabled,
      downloadPath: downloadPath ?? this.downloadPath,
      downloadQuality: downloadQuality ?? this.downloadQuality,
      askDownloadDetails: askDownloadDetails ?? this.askDownloadDetails,
      pluginInstallSkipVersionCheck:
          pluginInstallSkipVersionCheck ?? this.pluginInstallSkipVersionCheck,
      pluginKindGroupingEnabled:
          pluginKindGroupingEnabled ?? this.pluginKindGroupingEnabled,
      downloadLyrics: downloadLyrics ?? this.downloadLyrics,
      downloadWriteMetadata:
          downloadWriteMetadata ?? this.downloadWriteMetadata,
      downloadFilenameTemplate:
          downloadFilenameTemplate ?? this.downloadFilenameTemplate,
      organizeRule: organizeRule ?? this.organizeRule,
      scanFormats: scanFormats ?? this.scanFormats,
      scanSkipVideoFiles: scanSkipVideoFiles ?? this.scanSkipVideoFiles,
      equalizerEnabled: equalizerEnabled ?? this.equalizerEnabled,
      equalizerGains: equalizerGains ?? this.equalizerGains,
      webdavServerUrl: webdavServerUrl ?? this.webdavServerUrl,
      webdavUsername: webdavUsername ?? this.webdavUsername,
      webdavKeepLatestOnly:
          webdavKeepLatestOnly ?? this.webdavKeepLatestOnly,
      backupSections: backupSections == null
          ? this.backupSections
          : normalizeBackupSections(backupSections),
    );
  }
}

class SettingsNotifier extends AsyncNotifier<AppSettings> {
  @override
  Future<AppSettings> build() async {
    final prefs = await _prefs();
    // 覆盖安装的老用户识别：shared_preferences 中已存在任何业务键
    // （全新安装首次启动时为空）则说明来自旧版本升级，直接视为已完成
    // 欢迎向导，避免升级用户再次看到欢迎页。
    final freshInstall = !prefs.getKeys().any(
      (key) => key != 'welcomeSetupCompleted' && !key.startsWith('flutter.'),
    );
    return AppSettings(
      volume: prefs.getDouble('volume') ?? 1.0,
      playMode: normalizePlayMode(prefs.getInt('playMode') ?? 0),
      playbackFailureAction: _playbackFailureActionFromInt(
        prefs.getInt('playbackFailureAction') ??
            PlaybackFailureAction.pause.index,
      ),
      playbackRetryCount:
          (prefs.getInt('playbackRetryCount') ?? 1).clamp(0, 5),
      playbackSwitchSourceCount:
          (prefs.getInt('playbackSwitchSourceCount') ?? 2).clamp(0, 5),
      playbackFailurePriority: _playbackFailurePriorityFromPrefs(prefs),
      playSongQueueMode: _playSongQueueModeFromInt(
        prefs.getInt('playSongQueueMode') ?? 0,
      ),
      playOtherAudioWithoutInterruption:
          prefs.getBool('playOtherAudioWithoutInterruption') ?? false,
      lastTab: prefs.getInt('lastTab') ?? 0,
      keepScreenOn: prefs.getBool('keepScreenOn') ?? false,
      volumeKeyControlsAppVolume:
          prefs.getBool('volumeKeyControlsAppVolume') ?? true,
      themeMode: _themeFromInt(prefs.getInt('themeMode') ?? 0),
      accentColor: prefs.getInt('accentColor') ?? 0xFFEC4141,
      dynamicColor: prefs.getBool('dynamicColor') ?? false,
      fontFamily: prefs.getString('fontFamily') ?? '',
      sidebarPosition: _sidebarPositionFromInt(
        prefs.getInt('sidebarPosition') ?? 0,
      ),
      sidebarItemOrder: normalizeSidebarItemOrder(
        prefs.getStringList('sidebarItemOrder') ?? kDefaultSidebarItemOrder,
      ),
      sidebarHiddenItems:
          (prefs.getStringList('sidebarHiddenItems') ?? const [])
              .where(kDefaultSidebarItemOrder.contains)
              .toSet()
              .toList(),
      welcomeSetupCompleted:
          prefs.getBool('welcomeSetupCompleted') ?? !freshInstall,
      landscapeSidebarWidth: (prefs.getDouble('landscapeSidebarWidth') ?? 176)
          .clamp(60, 420),
      bottomBarEnabled: prefs.getBool('bottomBarEnabled') ?? false,
      bottomBarItemIds: normalizeBottomBarItemIds(
        prefs.getStringList('bottomBarItemIds') ?? const [],
      ),
      bottomBarShowLabels: prefs.getBool('bottomBarShowLabels') ?? true,
      musicLibraryTabOrder: normalizeMusicLibraryTabOrder(
        prefs.getStringList('musicLibraryTabOrder') ??
            kDefaultMusicLibraryTabOrder,
      ),
      musicLibraryHiddenTabs:
          (prefs.getStringList('musicLibraryHiddenTabs') ?? const [])
              .where(kDefaultMusicLibraryTabOrder.contains)
              .toList(),
      musicLibrarySortMemoryEnabled:
          prefs.getBool('musicLibrarySortMemoryEnabled') ?? true,
      musicLibraryTabSorts:
          (prefs.getStringList('musicLibraryTabSorts') ?? const [])
              .where((entry) {
                final tabId = entry.split('|').first;
                return kDefaultMusicLibraryTabOrder.contains(tabId);
              })
              .toList(),
      customBackgroundPath: prefs.getString('customBackgroundPath') ?? '',
      backgroundFitMode: _backgroundFitModeFromInt(
        prefs.getInt('backgroundFitMode') ?? BackgroundFitMode.cover.index,
      ),
      customBackgroundBlur: prefs.getDouble('customBackgroundBlur') ?? 18.0,
      customBackgroundFade:
          (prefs.getDouble('customBackgroundFade') ?? 0.0)
              .clamp(0.0, 1.0)
              .toDouble(),
      playerDetailCustomImagePath:
          prefs.getString('playerDetailCustomImagePath') ?? '',
      playerDetailBackgroundMode: _playerDetailBackgroundModeFromInt(
        prefs.getInt('playerDetailBackgroundMode') ?? 0,
      ),
      playerDetailBackgroundDim: prefs.getBool('playerDetailBackgroundDim') ?? true,
      playerCoverStyle: _playerCoverStyleFromInt(
        prefs.getInt('playerCoverStyle') ?? 0,
      ),
      vinylTonearm: prefs.getBool('vinylTonearm') ?? true,
      pageTransitionMode: _pageTransitionModeFromInt(
        prefs.getInt('pageTransitionMode') ?? PageTransitionMode.fade.index,
      ),
      predictiveBack: prefs.getBool('predictiveBack') ?? true,
      landscapeImmersiveLyrics:
          prefs.getBool('landscapeImmersiveLyrics') ?? false,
      portraitImmersiveLyrics:
          prefs.getBool('portraitImmersiveLyrics') ?? true,
      homeModules: prefs.getStringList('homeModules') == null
          ? kDefaultHomeModules
          : normalizeHomeModules(prefs.getStringList('homeModules')!),
      showPlaylistSongCovers:
          prefs.getBool('showPlaylistSongCovers') ?? true,
      onlineDefaultQuality: prefs.getString('onlineDefaultQuality') ?? '320k',
      qqSourceApiKey: prefs.getString('qqSourceApiKey') ?? '',
      qqSourceApiUrl: prefs.getString('qqSourceApiUrl') ?? '',
      libraryMinDurationSeconds: prefs.getInt('libraryMinDurationSeconds') ?? 0,
      searchConcurrency:
          (prefs.getInt('searchConcurrency') ?? 0).clamp(0, 5),
      showLyricsTranslation: prefs.getBool('showLyricsTranslation') ?? true,
      showLyricsRomaji: prefs.getBool('showLyricsRomaji') ?? true,
      lyricTapSeek: prefs.getBool('lyricTapSeek') ?? true,
      lyricWordEffectMode: _lyricWordEffectModeFromPrefs(prefs),
      lyricGlowEnabled: prefs.getBool('lyricGlowEnabled') ?? false,
      lyricDisplayAlignment: _lyricDisplayAlignmentFromPrefs(prefs),
      lyricFontSize:
          (prefs.getDouble('lyricFontSize') ?? 22.0)
              .clamp(12.0, 32.0)
              .toDouble(),
      miniLyricFontSize:
          (prefs.getDouble('miniLyricFontSize') ?? 14.0)
              .clamp(10.0, 24.0)
              .toDouble(),
      playerLyricPlayedColor:
          prefs.getInt('playerLyricPlayedColor') ??
          kDefaultPlayerLyricPlayedColor,
      playerLyricUnplayedColor:
          prefs.getInt('playerLyricUnplayedColor') ??
          kDefaultPlayerLyricUnplayedColor,
      desktopLyricsEnabled: prefs.getBool('desktopLyricsEnabled') ?? false,
      bluetoothLyricsEnabled: prefs.getBool('bluetoothLyricsEnabled') ?? false,
      desktopLyricsHideInApp: prefs.getBool('desktopLyricsHideInApp') ?? true,
      desktopLyricsHideOnPause:
          prefs.getBool('desktopLyricsHideOnPause') ?? false,
      desktopLyricsShowWordEffect:
          prefs.getBool('desktopLyricsShowWordEffect') ?? true,
      desktopLyricsLocked: prefs.getBool('desktopLyricsLocked') ?? false,
      desktopLyricsNoBackground:
          prefs.getBool('desktopLyricsNoBackground') ?? true,
      desktopLyricsLyricColor:
          prefs.getInt('desktopLyricsLyricColor') ?? 0xFFFFFFFF,
      desktopLyricsTranslationColor:
          prefs.getInt('desktopLyricsTranslationColor') ?? 0xFFE1E1E6,
      desktopLyricsLyricFontSize:
          (prefs.getDouble('desktopLyricsLyricFontSize') ?? 24.0)
              .clamp(16.0, 40.0)
              .toDouble(),
      desktopLyricsTranslationFontSize:
          (prefs.getDouble('desktopLyricsTranslationFontSize') ?? 13.0)
              .clamp(10.0, 28.0)
              .toDouble(),
      desktopLyricsBackgroundColor:
          prefs.getInt('desktopLyricsBackgroundColor') ?? 0xFF18181C,
      desktopLyricsBackgroundOpacity:
          prefs.getDouble('desktopLyricsBackgroundOpacity') ?? .85,
      desktopLyricsVerticalPercent:
          (prefs.getDouble('desktopLyricsVerticalPercent') ?? 90.0)
              .clamp(0.0, 100.0)
              .toDouble(),
      skipHeadSeconds:
          (prefs.getDouble('skipHeadSeconds') ?? 0.0).clamp(0.0, 3600.0).toDouble(),
      skipTailSeconds:
          (prefs.getDouble('skipTailSeconds') ?? 0.0).clamp(0.0, 3600.0).toDouble(),
      songTransitionMode: SongTransitionMode.fromName(
        prefs.getString('songTransitionMode'),
      ),
      songTransitionSeconds: snapSongTransitionSeconds(
        prefs.getInt('songTransitionSeconds') ??
            kSongTransitionDefaultSeconds,
      ),
      miniPlayerOverlayEnabled:
          prefs.getBool('miniPlayerOverlayEnabled') ?? false,
      downloadPath: prefs.getString('downloadPath') ?? '',
      downloadQuality: prefs.getString('downloadQuality') ?? '320k',
      askDownloadDetails: prefs.getBool('askDownloadDetails') ?? true,
      pluginInstallSkipVersionCheck:
          prefs.getBool('pluginInstallSkipVersionCheck') ?? false,
      pluginKindGroupingEnabled:
          prefs.getBool('pluginKindGroupingEnabled') ?? true,
      downloadLyrics: prefs.getBool('downloadLyrics') ?? true,
      downloadWriteMetadata: prefs.getBool('downloadWriteMetadata') ?? true,
      downloadFilenameTemplate:
          prefs.getString('downloadFilenameTemplate') ?? '{artist} - {title}',
      organizeRule:
          prefs.getString('organizeRule') ?? '{Artist}/{Album}/{Title}',
      scanFormats: prefs.getStringList('scanFormats') ?? kSupportedScanFormats,
      scanSkipVideoFiles: prefs.getBool('scanSkipVideoFiles') ?? false,
      equalizerEnabled: prefs.getBool('equalizerEnabled') ?? false,
      equalizerGains: (prefs.getStringList('equalizerGains') ?? const [])
          .map(double.tryParse)
          .whereType<double>()
          .toList(),
      webdavServerUrl:
          prefs.getString('webdavServerUrl') ?? kDefaultWebdavServerUrl,
      webdavUsername: prefs.getString('webdavUsername') ?? '',
      webdavKeepLatestOnly: prefs.getBool('webdavKeepLatestOnly') ?? false,
      backupSections: normalizeBackupSections(
        prefs.getStringList('backupSections'),
      ),
    );
  }

  ThemeModePreference _themeFromInt(int v) {
    switch (v) {
      case 1:
        return ThemeModePreference.light;
      case 2:
        return ThemeModePreference.dark;
      default:
        return ThemeModePreference.system;
    }
  }

  SidebarPosition _sidebarPositionFromInt(int v) =>
      v == SidebarPosition.right.index
      ? SidebarPosition.right
      : SidebarPosition.left;

  PlayerCoverStyle _playerCoverStyleFromInt(int value) {
    if (value >= 0 && value < PlayerCoverStyle.values.length) {
      return PlayerCoverStyle.values[value];
    }
    return PlayerCoverStyle.classic;
  }

  PageTransitionMode _pageTransitionModeFromInt(int value) {
    if (value >= 0 && value < PageTransitionMode.values.length) {
      return PageTransitionMode.values[value];
    }
    return PageTransitionMode.fade;
  }

  BackgroundFitMode _backgroundFitModeFromInt(int value) {
    if (value >= 0 && value < BackgroundFitMode.values.length) {
      return BackgroundFitMode.values[value];
    }
    return BackgroundFitMode.cover;
  }

  PlayerDetailBackgroundMode _playerDetailBackgroundModeFromInt(int value) {
    // coverBlur（旧索引 0）与 particle（旧索引 4，粒子动效）已移除：
    // 统一迁移为氛围背景。
    if (value == PlayerDetailBackgroundMode.coverBlur.index ||
        value == PlayerDetailBackgroundMode.particle.index) {
      return PlayerDetailBackgroundMode.flowingLight;
    }
    if (value >= 0 && value < PlayerDetailBackgroundMode.values.length) {
      return PlayerDetailBackgroundMode.values[value];
    }
    return PlayerDetailBackgroundMode.flowingLight;
  }

  PlaybackFailureAction _playbackFailureActionFromInt(int v) =>
      v == PlaybackFailureAction.playNext.index
      ? PlaybackFailureAction.playNext
      : PlaybackFailureAction.pause;

  PlaySongQueueMode _playSongQueueModeFromInt(int v) =>
      v >= 0 && v < PlaySongQueueMode.values.length
      ? PlaySongQueueMode.values[v]
      : PlaySongQueueMode.wholeList;

  /// 读取播放失败策略优先级：新版存的是步骤名列表；旧版只有
  /// playbackFailureAction 两档（跳下一首/暂停），迁移为对应顺序。
  List<PlaybackFailureStep> _playbackFailurePriorityFromPrefs(
    SharedPreferences prefs,
  ) {
    final stored = prefs.getStringList('playbackFailurePriority');
    if (stored != null) {
      final parsed = <PlaybackFailureStep>[];
      for (final name in stored) {
        for (final step in PlaybackFailureStep.values) {
          if (step.name == name && !parsed.contains(step)) {
            parsed.add(step);
          }
        }
      }
      if (parsed.isNotEmpty) return normalizePlaybackFailurePriority(parsed);
    }
    final legacyAction = _playbackFailureActionFromInt(
      prefs.getInt('playbackFailureAction') ??
          PlaybackFailureAction.pause.index,
    );
    return legacyAction == PlaybackFailureAction.playNext
        ? kDefaultPlaybackFailurePriority
        : const [
            PlaybackFailureStep.lowerQuality,
            PlaybackFailureStep.switchSource,
            PlaybackFailureStep.pause,
            PlaybackFailureStep.playNext,
          ];
  }

  LyricWordEffectMode _lyricWordEffectModeFromPrefs(SharedPreferences prefs) {
    final stored = prefs.getInt('lyricWordEffectMode');
    if (stored != null &&
        stored >= 0 &&
        stored < LyricWordEffectMode.values.length) {
      return LyricWordEffectMode.values[stored];
    }
    // 旧版本只有 bool：已有用户继续保留原来的逐词样式；新用户默认渐进填充。
    final legacy = prefs.getBool('enableWordEffect');
    if (legacy != null) {
      return legacy ? LyricWordEffectMode.wordByWord : LyricWordEffectMode.none;
    }
    return LyricWordEffectMode.progressive;
  }

  LyricDisplayAlignment _lyricDisplayAlignmentFromPrefs(
    SharedPreferences prefs,
  ) {
    final stored = prefs.getInt('lyricDisplayAlignment');
    if (stored != null &&
        stored >= 0 &&
        stored < LyricDisplayAlignment.values.length) {
      return LyricDisplayAlignment.values[stored];
    }
    return LyricDisplayAlignment.left;
  }

  Future<SharedPreferences> _prefs() => SharedPreferences.getInstance();

  Future<void> _save(AppSettings next) async {
    state = AsyncData(next);
    final prefs = await _prefs();
    await Future.wait([
      prefs.setDouble('volume', next.volume),
      prefs.setInt('playMode', next.playMode),
      prefs.setInt('playbackFailureAction', next.playbackFailureAction.index),
      prefs.setInt('playbackRetryCount', next.playbackRetryCount),
      prefs.setInt(
        'playbackSwitchSourceCount',
        next.playbackSwitchSourceCount,
      ),
      prefs.setStringList(
        'playbackFailurePriority',
        [for (final step in next.playbackFailurePriority) step.name],
      ),
      prefs.setInt('playSongQueueMode', next.playSongQueueMode.index),
      prefs.setBool(
        'playOtherAudioWithoutInterruption',
        next.playOtherAudioWithoutInterruption,
      ),
      prefs.setInt('lastTab', next.lastTab),
      prefs.setBool('keepScreenOn', next.keepScreenOn),
      prefs.setBool(
        'volumeKeyControlsAppVolume',
        next.volumeKeyControlsAppVolume,
      ),
      prefs.setInt('themeMode', next.themeMode.index),
      prefs.setInt('accentColor', next.accentColor),
      prefs.setBool('dynamicColor', next.dynamicColor),
      prefs.setString('fontFamily', next.fontFamily),
      prefs.setInt('sidebarPosition', next.sidebarPosition.index),
      prefs.setStringList(
        'sidebarItemOrder',
        normalizeSidebarItemOrder(next.sidebarItemOrder),
      ),
      prefs.setStringList('sidebarHiddenItems', next.sidebarHiddenItems),
      prefs.setDouble('landscapeSidebarWidth', next.landscapeSidebarWidth),
      prefs.setBool('bottomBarEnabled', next.bottomBarEnabled),
      prefs.setStringList('bottomBarItemIds', next.bottomBarItemIds),
      prefs.setBool('bottomBarShowLabels', next.bottomBarShowLabels),
      prefs.setStringList('musicLibraryTabOrder', next.musicLibraryTabOrder),
      prefs.setStringList(
        'musicLibraryHiddenTabs',
        next.musicLibraryHiddenTabs,
      ),
      prefs.setBool(
        'musicLibrarySortMemoryEnabled',
        next.musicLibrarySortMemoryEnabled,
      ),
      prefs.setStringList('musicLibraryTabSorts', next.musicLibraryTabSorts),
      prefs.setBool('welcomeSetupCompleted', next.welcomeSetupCompleted),
      prefs.setString('customBackgroundPath', next.customBackgroundPath),
      prefs.setInt('backgroundFitMode', next.backgroundFitMode.index),
      prefs.setDouble('customBackgroundBlur', next.customBackgroundBlur),
      prefs.setDouble('customBackgroundFade', next.customBackgroundFade),
      prefs.setString(
        'playerDetailCustomImagePath',
        next.playerDetailCustomImagePath,
      ),
      prefs.setInt(
        'playerDetailBackgroundMode',
        next.playerDetailBackgroundMode.index,
      ),
      prefs.setBool('playerDetailBackgroundDim', next.playerDetailBackgroundDim),
      prefs.setInt('playerCoverStyle', next.playerCoverStyle.index),
      prefs.setBool('vinylTonearm', next.vinylTonearm),
      prefs.setInt('pageTransitionMode', next.pageTransitionMode.index),
      prefs.setBool('predictiveBack', next.predictiveBack),
      prefs.setBool(
        'landscapeImmersiveLyrics',
        next.landscapeImmersiveLyrics,
      ),
      prefs.setBool(
        'portraitImmersiveLyrics',
        next.portraitImmersiveLyrics,
      ),
      prefs.setStringList('homeModules', next.homeModules),
      prefs.setBool('showPlaylistSongCovers', next.showPlaylistSongCovers),
      prefs.setString('onlineDefaultQuality', next.onlineDefaultQuality),
      prefs.setString('qqSourceApiKey', next.qqSourceApiKey),
      prefs.setString('qqSourceApiUrl', next.qqSourceApiUrl),
      prefs.setInt('libraryMinDurationSeconds', next.libraryMinDurationSeconds),
      prefs.setInt('searchConcurrency', next.searchConcurrency),
      prefs.setBool('showLyricsTranslation', next.showLyricsTranslation),
      prefs.setBool('showLyricsRomaji', next.showLyricsRomaji),
      prefs.setBool('lyricTapSeek', next.lyricTapSeek),
      prefs.setInt('lyricWordEffectMode', next.lyricWordEffectMode.index),
      prefs.setBool('lyricGlowEnabled', next.lyricGlowEnabled),
      prefs.setInt('lyricDisplayAlignment', next.lyricDisplayAlignment.index),
      prefs.setDouble('lyricFontSize', next.lyricFontSize),
      prefs.setDouble('miniLyricFontSize', next.miniLyricFontSize),
      prefs.setInt('playerLyricPlayedColor', next.playerLyricPlayedColor),
      prefs.setInt('playerLyricUnplayedColor', next.playerLyricUnplayedColor),
      prefs.setBool('desktopLyricsEnabled', next.desktopLyricsEnabled),
      prefs.setBool('bluetoothLyricsEnabled', next.bluetoothLyricsEnabled),
      prefs.setBool('desktopLyricsHideInApp', next.desktopLyricsHideInApp),
      prefs.setBool(
        'desktopLyricsHideOnPause',
        next.desktopLyricsHideOnPause,
      ),
      prefs.setBool(
        'desktopLyricsShowWordEffect',
        next.desktopLyricsShowWordEffect,
      ),
      prefs.setBool('desktopLyricsLocked', next.desktopLyricsLocked),
      prefs.setBool(
        'desktopLyricsNoBackground',
        next.desktopLyricsNoBackground,
      ),
      prefs.setInt('desktopLyricsLyricColor', next.desktopLyricsLyricColor),
      prefs.setInt(
        'desktopLyricsTranslationColor',
        next.desktopLyricsTranslationColor,
      ),
      prefs.setDouble(
        'desktopLyricsLyricFontSize',
        next.desktopLyricsLyricFontSize,
      ),
      prefs.setDouble(
        'desktopLyricsTranslationFontSize',
        next.desktopLyricsTranslationFontSize,
      ),
      prefs.setInt(
        'desktopLyricsBackgroundColor',
        next.desktopLyricsBackgroundColor,
      ),
      prefs.setDouble(
        'desktopLyricsBackgroundOpacity',
        next.desktopLyricsBackgroundOpacity,
      ),
      prefs.setDouble(
        'desktopLyricsVerticalPercent',
        next.desktopLyricsVerticalPercent,
      ),
      prefs.setDouble('skipHeadSeconds', next.skipHeadSeconds),
      prefs.setDouble('skipTailSeconds', next.skipTailSeconds),
      prefs.setString('songTransitionMode', next.songTransitionMode.name),
      prefs.setInt('songTransitionSeconds', next.songTransitionSeconds),
      prefs.setBool(
        'miniPlayerOverlayEnabled',
        next.miniPlayerOverlayEnabled,
      ),
      prefs.setString('downloadPath', next.downloadPath),
      prefs.setString('downloadQuality', next.downloadQuality),
      prefs.setBool('askDownloadDetails', next.askDownloadDetails),
      prefs.setBool(
        'pluginInstallSkipVersionCheck',
        next.pluginInstallSkipVersionCheck,
      ),
      prefs.setBool('pluginKindGroupingEnabled', next.pluginKindGroupingEnabled),
      prefs.setBool('downloadLyrics', next.downloadLyrics),
      prefs.setBool('downloadWriteMetadata', next.downloadWriteMetadata),
      prefs.setString(
        'downloadFilenameTemplate',
        next.downloadFilenameTemplate,
      ),
      prefs.setString('organizeRule', next.organizeRule),
      prefs.setStringList('scanFormats', next.scanFormats),
      prefs.setBool('scanSkipVideoFiles', next.scanSkipVideoFiles),
      prefs.setBool('equalizerEnabled', next.equalizerEnabled),
      prefs.setStringList(
        'equalizerGains',
        next.equalizerGains.map((value) => value.toString()).toList(),
      ),
      prefs.setString('webdavServerUrl', next.webdavServerUrl),
      prefs.setString('webdavUsername', next.webdavUsername),
      prefs.setBool('webdavKeepLatestOnly', next.webdavKeepLatestOnly),
      prefs.setStringList('backupSections', next.backupSections),
    ]);
  }

  Future<void> setVolume(double v) =>
      _save((state.valueOrNull ?? const AppSettings()).copyWith(volume: v));
  Future<void> setPlayMode(int m) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playMode: normalizePlayMode(m),
    ),
  );
  Future<void> setPlaybackFailureAction(PlaybackFailureAction action) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playbackFailureAction: action,
    ),
  );

  /// 设置播放失败策略：优先重试次数 / 最大换源尝试次数 / 优先级顺序。
  Future<void> setPlaybackFailurePolicy({
    int? retryCount,
    int? switchSourceCount,
    List<PlaybackFailureStep>? priority,
  }) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playbackRetryCount: retryCount?.clamp(0, 5),
      playbackSwitchSourceCount: switchSourceCount?.clamp(0, 5),
      playbackFailurePriority: priority,
    ),
  );
  Future<void> setPlaySongQueueMode(PlaySongQueueMode mode) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playSongQueueMode: mode,
    ),
  );
  Future<void> setPlayOtherAudioWithoutInterruption(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playOtherAudioWithoutInterruption: value,
    ),
  );
  Future<void> setLastTab(int t) =>
      _save((state.valueOrNull ?? const AppSettings()).copyWith(lastTab: t));
  Future<void> setKeepScreenOn(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(keepScreenOn: v),
  );
  Future<void> setVolumeKeyControlsAppVolume(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      volumeKeyControlsAppVolume: value,
    ),
  );
  Future<void> setThemeMode(ThemeModePreference m) =>
      _save((state.valueOrNull ?? const AppSettings()).copyWith(themeMode: m));
  Future<void> setAccentColor(int c) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(accentColor: c),
  );
  Future<void> setDynamicColor(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(dynamicColor: value),
  );
  Future<void> setSidebarPosition(SidebarPosition value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(sidebarPosition: value),
  );
  Future<void> setSidebarItemOrder(List<String> order) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      sidebarItemOrder: normalizeSidebarItemOrder(order),
    ),
  );
  Future<void> setSidebarItemVisible(String id, bool visible) {
    final current = state.valueOrNull ?? const AppSettings();
    final hidden = current.sidebarHiddenItems.toSet();
    if (visible) {
      hidden.remove(id);
    } else if (kDefaultSidebarItemOrder.contains(id)) {
      hidden.add(id);
    }
    return _save(current.copyWith(sidebarHiddenItems: hidden.toList()));
  }

  /// 横屏侧栏宽度：拖动分割线实时调用，持久化由防抖后的拖动结束统一完成。
  Future<void> setLandscapeSidebarWidth(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      landscapeSidebarWidth: value.clamp(60, 420),
    ),
  );

  /// 手动开关底栏；条目不足 2 个时无法开启（保持关闭）。
  Future<void> setBottomBarEnabled(bool value) {
    final current = state.valueOrNull ?? const AppSettings();
    if (value && current.bottomBarItemIds.length < 2) {
      return Future.value();
    }
    return _save(current.copyWith(bottomBarEnabled: value));
  }

  /// 更新底栏条目（顺序即显示顺序）。
  ///
  /// 「完成自定义设置后打开」：条目从不足 2 个增加到 ≥2 个时自动开启；
  /// 降回不足 2 个时自动关闭；手动关闭后仅调整顺序/增删（保持 ≥2 个）
  /// 不改变开关状态。
  Future<void> setBottomBarItems(List<String> ids) {
    final current = state.valueOrNull ?? const AppSettings();
    final normalized = normalizeBottomBarItemIds(ids);
    final wasBelowMin = current.bottomBarItemIds.length < 2;
    final nowAtLeastMin = normalized.length >= 2;
    return _save(
      current.copyWith(
        bottomBarItemIds: normalized,
        bottomBarEnabled: nowAtLeastMin && (wasBelowMin || current.bottomBarEnabled),
      ),
    );
  }

  /// 底栏条目文字显示开关：关闭后底栏仅显示图标。
  Future<void> setBottomBarShowLabels(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      bottomBarShowLabels: value,
    ),
  );

  // ---- 音乐库分页（顺序 / 显隐 / 排序记忆）----

  /// 更新音乐库分页顺序：顺序即 TabBar 显示顺序，列表始终含全部分页 id。
  Future<void> setMusicLibraryTabOrder(List<String> order) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      musicLibraryTabOrder: normalizeMusicLibraryTabOrder(order),
    ),
  );

  /// 音乐库分页显隐。至少保留 1 个分页：关到只剩 1 个时忽略本次操作。
  Future<void> setMusicLibraryTabVisible(String id, bool visible) {
    final current = state.valueOrNull ?? const AppSettings();
    if (!kDefaultMusicLibraryTabOrder.contains(id)) {
      return Future.value();
    }
    final hidden = current.musicLibraryHiddenTabs.toSet();
    if (visible) {
      hidden.remove(id);
    } else {
      final visibleCount = kDefaultMusicLibraryTabOrder.length -
          hidden.where(kDefaultMusicLibraryTabOrder.contains).length;
      if (!hidden.contains(id) && visibleCount <= 1) return Future.value();
      hidden.add(id);
    }
    return _save(
      current.copyWith(
        musicLibraryHiddenTabs:
            hidden.where(kDefaultMusicLibraryTabOrder.contains).toList(),
      ),
    );
  }

  /// 记住各分页的歌曲排序方式开关（关闭后各分页回到默认排序）。
  Future<void> setMusicLibrarySortMemoryEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      musicLibrarySortMemoryEnabled: value,
    ),
  );

  /// 记录某个分页的歌曲排序方式。
  ///
  /// 编码为 `tabId|sortKey|desc`（desc 用 1/0），随 [musicLibraryTabSorts]
  /// 一起持久化；排序记忆关闭时直接清空该项，回到默认排序。
  Future<void> setMusicLibraryTabSort(
    String tabId,
    String sortKey, {
    bool descending = false,
  }) {
    final current = state.valueOrNull ?? const AppSettings();
    final next = current.musicLibraryTabSorts
        .where((entry) => !entry.startsWith('$tabId|'))
        .toList();
    if (current.musicLibrarySortMemoryEnabled) {
      next.add('$tabId|$sortKey|${descending ? 1 : 0}');
    }
    return _save(current.copyWith(musicLibraryTabSorts: next));
  }

  /// 完成首次启动欢迎/初始化向导（跳过或走完都调用一次，之后不再出现）。
  Future<void> completeWelcomeSetup() => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      welcomeSetupCompleted: true,
    ),
  );

  Future<void> setCustomBackgroundPath(String path) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      customBackgroundPath: path,
    ),
  );
  Future<void> setCustomBackgroundBlur(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      customBackgroundBlur: value.clamp(0, 40).toDouble(),
    ),
  );

  /// 自定义壁纸（图片/视频）的铺放方式：居中裁剪 / 完全铺满。
  Future<void> setBackgroundFitMode(BackgroundFitMode mode) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(backgroundFitMode: mode),
  );

  /// 自定义壁纸背景淡化强度（0~1），叠加在基础蒙层之上。
  Future<void> setCustomBackgroundFade(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      customBackgroundFade: value.clamp(0.0, 1.0).toDouble(),
    ),
  );
  Future<void> setPlayerDetailCustomImagePath(String path) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playerDetailCustomImagePath: path,
    ),
  );
  Future<void> setPlayerDetailBackgroundMode(PlayerDetailBackgroundMode mode) =>
      _save(
        (state.valueOrNull ?? const AppSettings()).copyWith(
          playerDetailBackgroundMode: mode,
        ),
      );
  Future<void> setPlayerCoverStyle(PlayerCoverStyle style) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playerCoverStyle: style,
    ),
  );
  Future<void> setVinylTonearm(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      vinylTonearm: value,
    ),
  );

  /// 自定义图片/壁纸背景的暗色压暗遮罩开关。
  Future<void> setPlayerDetailBackgroundDim(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playerDetailBackgroundDim: value,
    ),
  );
  Future<void> setPageTransitionMode(PageTransitionMode mode) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      pageTransitionMode: mode,
    ),
  );
  Future<void> setPredictiveBack(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(predictiveBack: value),
  );
  Future<void> setLandscapeImmersiveLyrics(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      landscapeImmersiveLyrics: value,
    ),
  );
  Future<void> setPortraitImmersiveLyrics(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      portraitImmersiveLyrics: value,
    ),
  );

  /// 首页模块显隐：开启时按默认顺序追加，关闭时移除。
  Future<void> setHomeModuleEnabled(String id, bool enabled) {
    final current = state.valueOrNull ?? const AppSettings();
    final modules = current.homeModules.toSet();
    if (enabled) {
      modules.add(id);
    } else {
      modules.remove(id);
    }
    final ordered = kAllHomeModules
        .where(modules.contains)
        .toList(growable: false);
    return _save(current.copyWith(homeModules: ordered));
  }
  Future<void> setShowPlaylistSongCovers(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      showPlaylistSongCovers: v,
    ),
  );
  Future<void> setOnlineDefaultQuality(String q) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      onlineDefaultQuality: q,
    ),
  );
  Future<void> setQqSourceApiKey(String v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(qqSourceApiKey: v),
  );
  Future<void> setQqSourceApiUrl(String v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(qqSourceApiUrl: v),
  );
  Future<void> setLibraryMinDurationSeconds(int s) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      libraryMinDurationSeconds: s,
    ),
  );

  /// 搜索并发数（搜索线程）：0=全部并行，1~5=最多同时 N 个请求。
  Future<void> setSearchConcurrency(int v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      searchConcurrency: v.clamp(0, 5),
    ),
  );
  Future<void> setShowLyricsTranslation(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      showLyricsTranslation: v,
    ),
  );

  Future<void> setShowLyricsRomaji(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(showLyricsRomaji: v),
  );

  /// 播放详情页歌词「已播放」颜色。
  Future<void> setPlayerLyricPlayedColor(int color) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playerLyricPlayedColor: color,
    ),
  );

  /// 播放详情页歌词「未播放」颜色。
  Future<void> setPlayerLyricUnplayedColor(int color) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      playerLyricUnplayedColor: color,
    ),
  );

  Future<void> setLyricTapSeek(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(lyricTapSeek: v),
  );
  Future<void> setLyricWordEffectMode(LyricWordEffectMode mode) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      lyricWordEffectMode: mode,
    ),
  );
  Future<void> setLyricGlowEnabled(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(lyricGlowEnabled: v),
  );
  Future<void> setLyricDisplayAlignment(LyricDisplayAlignment alignment) =>
      _save(
        (state.valueOrNull ?? const AppSettings()).copyWith(
          lyricDisplayAlignment: alignment,
        ),
      );

  /// 歌词字号写入时做范围约束，防止异常值把歌词渲染成不可用状态。
  Future<void> setLyricFontSize(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      lyricFontSize: value.clamp(12.0, 32.0).toDouble(),
    ),
  );

  /// 迷你歌词字号约束在 10~24；封面下方展示区域固定 56dp 高，
  /// 超过 20 时副行（翻译/下一句）自动隐藏，只保留主行。
  Future<void> setMiniLyricFontSize(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      miniLyricFontSize: value.clamp(10.0, 24.0).toDouble(),
    ),
  );

  /// 全局自定义字体 family；传空字符串恢复系统默认。
  Future<void> setFontFamily(String value) =>
      _save((state.valueOrNull ?? const AppSettings()).copyWith(fontFamily: value));
  Future<void> setDesktopLyricsEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsEnabled: value,
    ),
  );
  Future<void> setBluetoothLyricsEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      bluetoothLyricsEnabled: value,
    ),
  );
  Future<void> setMiniPlayerOverlayEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      miniPlayerOverlayEnabled: value,
    ),
  );

  /// 均衡器开关与频段增益。增益值按设备频段数截断，写入后由播放器
  /// 侧的应用方法实时生效。
  Future<void> setEqualizerEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      equalizerEnabled: value,
    ),
  );
  Future<void> setEqualizerGains(List<double> gains) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      equalizerGains: List<double>.unmodifiable(
        gains.map((value) => value.clamp(-15.0, 15.0).toDouble()),
      ),
    ),
  );
  Future<void> setDesktopLyricsHideInApp(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsHideInApp: value,
    ),
  );

  /// 暂停时隐藏桌面歌词：开启后播放器暂停时悬浮窗歌词内容隐藏，
  /// 恢复播放后重新显示。
  Future<void> setDesktopLyricsHideOnPause(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsHideOnPause: value,
    ),
  );
  Future<void> setDesktopLyricsShowWordEffect(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsShowWordEffect: value,
    ),
  );
  Future<void> setDesktopLyricsLocked(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsLocked: value,
    ),
  );
  Future<void> setDesktopLyricsNoBackground(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsNoBackground: value,
    ),
  );
  Future<void> setDesktopLyricsLyricColor(int value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsLyricColor: value,
    ),
  );
  Future<void> setDesktopLyricsTranslationColor(int value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsTranslationColor: value,
    ),
  );
  Future<void> setDesktopLyricsLyricFontSize(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsLyricFontSize: value.clamp(16.0, 40.0).toDouble(),
    ),
  );
  Future<void> setDesktopLyricsTranslationFontSize(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsTranslationFontSize: value.clamp(10.0, 28.0).toDouble(),
    ),
  );
  Future<void> setDesktopLyricsBackgroundColor(int value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsBackgroundColor: value,
    ),
  );
  Future<void> setDesktopLyricsBackgroundOpacity(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      desktopLyricsBackgroundOpacity: value.clamp(0.1, 1.0).toDouble(),
    ),
  );
  Future<void> setDesktopLyricsVerticalPercent(double value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      // 百分制纵向位置：0 = 屏幕最顶端、50 = 屏幕正中、100 = 屏幕最底端。
      desktopLyricsVerticalPercent: value.clamp(0.0, 100.0).toDouble(),
    ),
  );

  /// 设置播放跳过头部/尾部秒数（全局生效，播放时按此区间起播与结束）。
  Future<void> setSkipHeadTail({
    required double headSeconds,
    required double tailSeconds,
  }) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      skipHeadSeconds: headSeconds.clamp(0.0, 3600.0).toDouble(),
      skipTailSeconds: tailSeconds.clamp(0.0, 3600.0).toDouble(),
    ),
  );

  /// 设置歌曲过渡方式（关闭 / 淡入淡出 / 智能过渡）。
  Future<void> setSongTransitionMode(SongTransitionMode mode) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(songTransitionMode: mode),
  );

  /// 设置歌曲过渡时长（秒）：越界值收敛到 1~12 秒，避免 0 秒「过渡」
  /// 与超过短曲长度的过渡时长。
  Future<void> setSongTransitionSeconds(int seconds) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      songTransitionSeconds: snapSongTransitionSeconds(seconds).clamp(
        kSongTransitionMinSeconds,
        kSongTransitionMaxSeconds,
      ),
    ),
  );

  /// 兼容旧调用方，新的设置页面使用三档模式接口。
  Future<void> setEnableWordEffect(bool v) => setLyricWordEffectMode(
    v ? LyricWordEffectMode.wordByWord : LyricWordEffectMode.none,
  );
  Future<void> setDownloadPath(String p) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(downloadPath: p),
  );
  Future<void> setDownloadQuality(String q) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(downloadQuality: q),
  );
  Future<void> setAskDownloadDetails(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      askDownloadDetails: value,
    ),
  );

  /// 安装插件不校验版本（默认关闭）。
  Future<void> setPluginInstallSkipVersionCheck(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      pluginInstallSkipVersionCheck: value,
    ),
  );

  /// 插件分类管理（默认开启）：关闭后搜索页插件顺序跟随插件拖动顺序。
  Future<void> setPluginKindGroupingEnabled(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      pluginKindGroupingEnabled: value,
    ),
  );
  Future<void> setDownloadLyrics(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(downloadLyrics: v),
  );
  Future<void> setDownloadWriteMetadata(bool v) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      downloadWriteMetadata: v,
    ),
  );
  Future<void> setOrganizeRule(String r) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(organizeRule: r),
  );
  Future<void> setDownloadFilenameTemplate(String t) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      downloadFilenameTemplate: t,
    ),
  );
  Future<void> setScanFormats(List<String> f) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(scanFormats: f),
  );

  /// 扫描时是否跳过视频文件（mp4 / m4v 等）。
  Future<void> setScanSkipVideoFiles(bool v) => _save(
    (state.valueOrNull ?? const AppSettings())
        .copyWith(scanSkipVideoFiles: v),
  );

  /// WebDAV 备份连接配置：服务器地址与账号写入 shared_preferences，
  /// 密码由调用方写入 SecureStore（不落明文配置）。
  Future<void> setWebdavConnection({
    String? serverUrl,
    String? username,
  }) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      webdavServerUrl: serverUrl?.trim(),
      webdavUsername: username?.trim(),
    ),
  );

  /// 备份成功后是否只保留服务器上的最新一份备份。
  Future<void> setWebdavKeepLatestOnly(bool value) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      webdavKeepLatestOnly: value,
    ),
  );

  /// 备份内容选择（收藏 / 歌单 / 插件 / 设置）：本地导出与 WebDAV 备份
  /// 共用同一份持久化选择，写入后即时生效。
  Future<void> setBackupSections(List<String> sections) => _save(
    (state.valueOrNull ?? const AppSettings()).copyWith(
      backupSections: sections,
    ),
  );
}

final settingsProvider = AsyncNotifierProvider<SettingsNotifier, AppSettings>(
  SettingsNotifier.new,
);
