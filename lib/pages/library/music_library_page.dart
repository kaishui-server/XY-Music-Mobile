import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lpinyin/lpinyin.dart';

import '../../src/core/settings.dart';
import '../../src/favorites/favorites_provider.dart';
import '../../src/library/library_provider.dart';
import '../../src/navigation/sidebar_controller.dart';
import '../../src/player/player_provider.dart';
import '../../src/playlists/playlist_import_actions.dart';
import '../../src/playlists/playlist_picker_sheet.dart';
import '../../src/playlists/playlist_sync.dart';
import '../../src/playlists/playlists_provider.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/recent/recent_provider.dart';
import '../../src/rust/api.dart';
import '../../src/ui/xy_surface.dart';
import '../../src/widgets/batch_action_sheet.dart';
import '../../src/widgets/batch_download.dart';
import '../../src/widgets/batch_source_switch.dart';
import '../../src/widgets/cover_image.dart';
import '../../src/widgets/frosted_search_field.dart';
import '../../src/widgets/queue_sheet.dart';
import '../../src/widgets/song_list_view.dart';
import '../../src/widgets/top_notice.dart';
import '../settings/scan_folders_page.dart';
import '../../src/navigation/paged_transition.dart';
import '../../src/navigation/animated_page_route.dart';

/// 收藏分页右上角「更多」菜单项。
enum _FavoritesMenuAction {
  batchDownload,
  batchSwitchSource,
  batchSaveToPlaylist,
  batchUnfavorite,
  refresh,
}

/// 音乐库：收藏 / 歌单 / 本地音乐 / 最近播放 / 播放列表
/// 的统一分页入口。单一 AppBar，右上角按钮随当前分页切换；
/// 各分页的搜索 / 排序 / 多选状态统一提升到本 State，切页不丢失。
class MusicLibraryPage extends ConsumerStatefulWidget {
  const MusicLibraryPage({super.key});

  @override
  ConsumerState<MusicLibraryPage> createState() => _MusicLibraryPageState();
}

class _MusicLibraryPageState extends ConsumerState<MusicLibraryPage>
    with TickerProviderStateMixin {
  /// 分页控制器：长度随「自定义音乐库分页」配置变化，因此不能声明为
  /// final——顺序或显隐变化时整体重建（见 [_applyTabConfig]）。
  late TabController _tabController;

  /// 本地音乐分页的子分页控制器：歌曲 / 歌手 / 专辑。
  late final TabController _localTabController = TabController(
    length: 3,
    vsync: this,
  );

  /// 当前可见分页 id 列表（顺序即 TabBar 顺序）。
  ///
  /// 派生规则：先按设置里的 musicLibraryTabOrder 排序，再剔除
  /// musicLibraryHiddenTabs 中的分页；至少保留 1 个分页。
  List<String> _visibleTabIds = kDefaultMusicLibraryTabOrder;

  List<String> _resolveVisibleTabIds(AppSettings settings) {
    final hidden = settings.musicLibraryHiddenTabs.toSet();
    final ids = normalizeMusicLibraryTabOrder(settings.musicLibraryTabOrder)
        .where((id) => !hidden.contains(id))
        .toList();
    return ids.isEmpty ? kDefaultMusicLibraryTabOrder : ids;
  }

  /// 当前分页 id：所有「随分页切换」的标题与按钮改为按 id 判定，
  /// 这样分页顺序/显隐可配置后不会错位。
  String get _currentTabId {
    if (_visibleTabIds.isEmpty) return kMusicLibraryTabFavorites;
    final index = _tabController.index.clamp(0, _visibleTabIds.length - 1);
    return _visibleTabIds[index];
  }

  static String _tabLabel(String id) => switch (id) {
    kMusicLibraryTabFavorites => '收藏',
    kMusicLibraryTabPlaylists => '歌单',
    kMusicLibraryTabLocal => '本地音乐',
    kMusicLibraryTabRecent => '最近播放',
    _ => '播放列表',
  };

  Widget _buildTabPage(String id, BuildContext context) => switch (id) {
    kMusicLibraryTabFavorites => _buildFavoritesTab(context),
    kMusicLibraryTabPlaylists => _buildPlaylistsTab(context),
    kMusicLibraryTabLocal => _buildLocalTab(context),
    kMusicLibraryTabRecent => _buildRecentTab(context),
    _ => _buildQueueTab(context),
  };

  // ---- 收藏分页状态 ----
  String _favQuery = '';
  final TextEditingController _favSearchController = TextEditingController();
  final FocusNode _favSearchFocus = FocusNode();
  bool _favSearchMode = false;
  SongSort _favSort = const SongSort(SongSortKey.custom);

  /// 自定义排序的拖拽编辑模式：已是自定义排序时再次点击「自定义」
  /// 进入，列表行首显示拖拽手柄；点击「完成」退出，手柄消失。
  bool _favDragEditMode = false;

  Future<List<Song>>? _favSongsFuture;
  int? _favSongsFutureKey;
  List<Song> _favSortedSongs = const <Song>[];

  // 批量换源进度（收藏分页「更多」菜单触发）。
  bool _favSwitchingSource = false;
  int _favSwitchingDone = 0;
  int _favSwitchingTotal = 0;

  /// 播放器状态每秒更新一次。没有这个集合时，build 会反复安排同一批
  /// SharedPreferences 写入，进入收藏页时容易出现连续卡顿。
  final Set<String> _snapshotSyncQueued = <String>{};

  /// 悬浮头部（搜索框 + 歌曲数行）的测量 Key 与实测高度：头部悬浮于
  /// 列表上方，列表内容滚动时从毛玻璃下方穿过被模糊，列表顶部让出
  /// 对应高度，避免第一行歌曲被盖住。
  final GlobalKey _favFloatingHeaderKey = GlobalKey();
  double _favFloatingHeaderExtent = 104;

  // ---- 歌单分页状态 ----
  bool _playlistSelectionMode = false;
  final Set<String> _playlistSelectedIds = <String>{};

  // ---- 本地音乐分页状态 ----
  final Set<String> _localSelectedPaths = <String>{};
  bool _localSelectionMode = false;
  bool _localDeleting = false;
  bool _localSearchMode = false;
  String _localQuery = '';
  final TextEditingController _localSearchController = TextEditingController();
  final FocusNode _localSearchFocus = FocusNode();

  /// 歌曲子分页的排序：custom 表示曲库原始顺序（扫描序），其余键
  /// 按拼音排序；歌手 / 专辑子分页固定按拼音分组，不参与排序。
  SongSort _localSort = const SongSort(SongSortKey.custom);

  /// 歌曲子分页排序结果缓存：曲库引用与排序方式均未变化时直接复用，
  /// 避免切页重建时对整库重复做一遍拼音排序。
  List<Song>? _localSortedCacheSongs;
  SongSortKey? _localSortedCacheKey;
  bool? _localSortedCacheDescending;
  List<Song> _localSortedCache = const <Song>[];

  /// 歌手 / 专辑分组结果缓存：曲库引用与分组类别（歌手/专辑）不变时复用，
  /// 避免切页重建时对整库重复分组并拼音排序分组名。
  List<Song>? _localGroupCacheSongs;
  String? _localGroupCacheKind;
  Map<String, List<Song>> _localGroupCache = const <String, List<Song>>{};
  List<String> _localGroupCacheNames = const <String>[];

  /// 曲库重扫进行中（本地音乐分页刷新按钮状态）。
  bool _libraryScanning = false;

  // ---- 最近播放分页状态 ----
  bool _recentSearchMode = false;
  String _recentQuery = '';
  final TextEditingController _recentSearchController = TextEditingController();
  final FocusNode _recentSearchFocus = FocusNode();

  // ---- 播放列表分页状态 ----
  /// 播放列表（播放队列）的滚动控制器：「定位当前播放」按钮用它把正在
  /// 播放的歌曲滚动到可视区中部。
  final ScrollController _queueScrollController = ScrollController();

  /// 队列单行高度（卡片 68 + 上下各 4 的间隙），用于精确定位当前播放曲。
  static const double _queueItemExtent = 76;

  @override
  void initState() {
    super.initState();
    final settings =
        ref.read(settingsProvider).valueOrNull ?? const AppSettings();
    _visibleTabIds = _resolveVisibleTabIds(settings);
    _tabController = TabController(
      length: _visibleTabIds.length,
      vsync: this,
    );
    _tabController.addListener(_onTabChanged);
    _localTabController.addListener(_onTabChanged);
    _restoreSortMemory(settings);
    // 设置页调整分页顺序/显隐后即时生效：配置变化就重建控制器，
    // 无需退出音乐库再进。
    ref.listenManual<AsyncValue<AppSettings>>(settingsProvider, (prev, next) {
      final value = next.valueOrNull;
      if (value == null) return;
      final ids = _resolveVisibleTabIds(value);
      if (!_sameTabIds(ids, _visibleTabIds)) _applyTabConfig(ids);
      if (prev?.valueOrNull?.musicLibrarySortMemoryEnabled == true &&
          !value.musicLibrarySortMemoryEnabled &&
          mounted) {
        // 关闭「记住排序」后立刻回到默认排序，不停留在旧排序上。
        setState(() {
          _favSort = const SongSort(SongSortKey.custom);
          _favDragEditMode = false;
          _localSort = const SongSort(SongSortKey.custom);
        });
      }
    });
  }

  bool _sameTabIds(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 分页配置变化：重建 TabController（长度可能变了），尽量停留在原分页。
  void _applyTabConfig(List<String> ids) {
    if (ids.isEmpty) return;
    final currentId = _currentTabId;
    final nextIndex = ids.indexOf(currentId);
    final oldController = _tabController;
    final nextController = TabController(
      length: ids.length,
      vsync: this,
      initialIndex: nextIndex < 0 ? 0 : nextIndex,
    );
    oldController.removeListener(_onTabChanged);
    nextController.addListener(_onTabChanged);
    setState(() {
      _visibleTabIds = ids;
      _tabController = nextController;
      _lastTabIndex = nextController.index;
    });
    // 旧控制器可能仍被当前帧的 TabBar 引用，销毁延后一帧更稳。
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => oldController.dispose(),
    );
  }

  /// 恢复各分页记住的歌曲排序方式；「记住排序」关闭时保持默认排序。
  void _restoreSortMemory(AppSettings settings) {
    if (!settings.musicLibrarySortMemoryEnabled) return;
    for (final entry in settings.musicLibraryTabSorts) {
      final parts = entry.split('|');
      if (parts.length < 3) continue;
      final key = SongSortKey.values.firstWhere(
        (value) => value.name == parts[1],
        orElse: () => SongSortKey.custom,
      );
      final sort = SongSort(key, descending: parts[2] == '1');
      if (parts[0] == kMusicLibraryTabFavorites) _favSort = sort;
      if (parts[0] == kMusicLibraryTabLocal) _localSort = sort;
    }
  }

  /// 排序变化时写入设置（「记住排序」关闭时不写，避免无效持久化）。
  void _rememberSort(String tabId, SongSort sort) {
    final settings = ref.read(settingsProvider).valueOrNull;
    if (settings == null || !settings.musicLibrarySortMemoryEnabled) return;
    unawaited(
      ref
          .read(settingsProvider.notifier)
          .setMusicLibraryTabSort(
            tabId,
            sort.key.name,
            descending: sort.descending,
          ),
    );
  }

  /// 上一次的分页索引：TabController 的监听在切换动画期间每帧都会触发，
  /// 若每帧都 setState，会让整页（含 6 个分页的构建）在动画期间反复重建，
  /// 这是分页切换卡顿的主因。仅在索引真正变化时刷新一次。
  int _lastTabIndex = 0;
  int _lastLocalTabIndex = 0;

  void _onTabChanged() {
    final changed = _tabController.index != _lastTabIndex ||
        _localTabController.index != _lastLocalTabIndex;
    if (!changed) return;
    _lastTabIndex = _tabController.index;
    _lastLocalTabIndex = _localTabController.index;
    // 离开收藏分页时退出收藏搜索：焦点残留在搜索框（用户未手动退出搜索）
    // 会让输入连接持续存在，后续任意触发页面重建的操作（点歌播放、系统
    // 返回收起键盘后再交互）都会重新唤起键盘，体感即「任意操作都弹键盘」。
    // 一加 ACE 竞速版（ColorOS）实测复现，切页时主动退出最稳妥。
    if (_favSearchMode && _currentTabId != kMusicLibraryTabFavorites) {
      _exitFavSearch();
      return;
    }
    // 切换分页（含本地音乐子分页）时重建 AppBar（右上角按钮跟随变化）。
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _localTabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _localTabController.dispose();
    _favSearchController.dispose();
    _favSearchFocus.dispose();
    _recentSearchController.dispose();
    _recentSearchFocus.dispose();
    _localSearchController.dispose();
    _localSearchFocus.dispose();
    _queueScrollController.dispose();
    super.dispose();
  }

  String _pinyinKey(String text) =>
      PinyinHelper.getPinyinE(text.trim(), separator: ' ').toLowerCase();

  bool _matchesSongQuery(Song song, String query) {
    return song.title.toLowerCase().contains(query) ||
        song.artist.toLowerCase().contains(query) ||
        song.album.toLowerCase().contains(query);
  }

  // ==========================================================================
  // AppBar：标题与右上角按钮随当前分页切换。
  // ==========================================================================

  String get _appBarTitle {
    switch (_currentTabId) {
      case kMusicLibraryTabFavorites:
        if (_favSwitchingSource) {
          return '换源中 $_favSwitchingDone/$_favSwitchingTotal';
        }
      case kMusicLibraryTabPlaylists:
        if (_playlistSelectionMode) return '已选 ${_playlistSelectedIds.length} 个歌单';
      case kMusicLibraryTabLocal:
        if (_localSelectionMode) return '已选 ${_localSelectedPaths.length} 首';
    }
    return '音乐库';
  }

  List<Widget> _buildAppBarActions() {
    switch (_currentTabId) {
      case kMusicLibraryTabFavorites:
        // 收藏：排序 / 搜索 / 更多（批量下载 / 换源 / 保存到歌单 /
        // 取消收藏 / 刷新，与歌单详情页右上角「更多」同款）。
        if (_favSearchMode) {
          return [
            TextButton(onPressed: _exitFavSearch, child: const Text('取消')),
          ];
        }
        return [
          if (_favDragEditMode)
            // 拖拽编辑模式：点击「完成」收起拖拽手柄。
            TextButton(
              onPressed: () => setState(() => _favDragEditMode = false),
              child: const Text('完成'),
            )
          else
            SongSortMenuButton(
              sort: _favSort,
              onSortChanged: (sort) {
                var remember = false;
                setState(() {
                  // 已处于自定义排序时再次点击「自定义」：
                  // 进入/退出拖拽编辑模式（手柄随之显隐）。
                  if (sort.key == SongSortKey.custom &&
                      _favSort.key == SongSortKey.custom) {
                    _favDragEditMode = !_favDragEditMode;
                  } else {
                    _favSort = sort;
                    _favDragEditMode = false;
                    remember = true;
                  }
                });
                // 拖拽编辑模式切换不是排序变更，不写入记忆。
                if (remember) _rememberSort(kMusicLibraryTabFavorites, sort);
              },
            ),
          IconButton(
            tooltip: '搜索',
            onPressed: _enterFavSearch,
            icon: const Icon(Icons.search_rounded),
          ),
          PopupMenuButton<_FavoritesMenuAction>(
            tooltip: '更多',
            icon: const Icon(Icons.more_vert_rounded),
            onSelected: _onFavMenuAction,
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: _FavoritesMenuAction.batchDownload,
                child: Text('批量下载'),
              ),
              PopupMenuItem(
                value: _FavoritesMenuAction.batchSwitchSource,
                child: Text('批量换源'),
              ),
              PopupMenuItem(
                value: _FavoritesMenuAction.batchSaveToPlaylist,
                child: Text('批量保存到歌单'),
              ),
              PopupMenuItem(
                value: _FavoritesMenuAction.batchUnfavorite,
                child: Text('批量取消收藏'),
              ),
              PopupMenuItem(
                value: _FavoritesMenuAction.refresh,
                child: Text('刷新'),
              ),
            ],
          ),
        ];
      case kMusicLibraryTabPlaylists:
        // 歌单：多选（批量清空/删除）+ 导入。
        if (_playlistSelectionMode) {
          return [
            IconButton(
              tooltip: '全选',
              onPressed: () => _selectAllPlaylists(),
              icon: const Icon(Icons.select_all_rounded),
            ),
            IconButton(
              tooltip: '删除所选歌单',
              onPressed: _playlistSelectedIds.isEmpty
                  ? null
                  : () => _deleteSelectedPlaylists(),
              icon: const Icon(Icons.delete_outline_rounded),
            ),
            IconButton(
              tooltip: '取消多选',
              onPressed: _leavePlaylistSelection,
              icon: const Icon(Icons.close_rounded),
            ),
          ];
        }
        return [
          IconButton(
            tooltip: '多选',
            onPressed: ref.read(playlistsProvider).isEmpty
                ? null
                : () => setState(() => _playlistSelectionMode = true),
            icon: const Icon(Icons.checklist_rounded),
          ),
          IconButton(
            tooltip: '导入歌单',
            onPressed: () => showPlaylistImportOptions(context, ref),
            // 导入 ≠ 下载：与歌单页导入入口统一为「加入歌单」语义（5550）。
            icon: const Icon(Icons.playlist_add_rounded),
          ),
        ];
      case kMusicLibraryTabLocal:
        // 本地音乐：搜索 / 多选模式显示取消；常规态右上角只留扫描目录与
        // 搜索，排序 / 多选 / 刷新下沉到歌曲列表顶部的工具行（图三样式）。
        if (_localSelectionMode) {
          return [
            IconButton(
              tooltip: '取消多选',
              onPressed: _localExitSelection,
              icon: const Icon(Icons.close_rounded),
            ),
          ];
        }
        if (_localSearchMode) {
          return [
            TextButton(onPressed: _exitLocalSearch, child: const Text('取消')),
          ];
        }
        return [
          IconButton(
            tooltip: _libraryScanning ? '扫描中...' : '扫描目录',
            onPressed: _libraryScanning
                ? null
                : () => Navigator.of(context).push(
                      XyAnimatedPageRoute<void>(
                        builder: (_) => const ScanFoldersPage(),
                      ),
                    ),
            icon: const Icon(Icons.create_new_folder_outlined),
          ),
          IconButton(
            tooltip: '搜索',
            onPressed: _enterLocalSearch,
            icon: const Icon(Icons.search_rounded),
          ),
        ];
      case kMusicLibraryTabRecent:
        // 最近播放：搜索 + 清空。
        if (_recentSearchMode) {
          return [
            TextButton(onPressed: _exitRecentSearch, child: const Text('取消')),
          ];
        }
        final hasRecent =
            (ref.read(recentSongsProvider).valueOrNull ?? const []).isNotEmpty;
        return [
          IconButton(
            tooltip: '搜索',
            onPressed: _enterRecentSearch,
            icon: const Icon(Icons.search_rounded),
          ),
          IconButton(
            tooltip: '清空最近播放',
            onPressed: hasRecent ? _clearRecent : null,
            icon: const Icon(Icons.delete_sweep_rounded),
          ),
        ];
      default:
        // 播放列表分页暂无附加按钮。
        return const [];
    }
  }

  @override
  Widget build(BuildContext context) {
    final sidebarOnRight = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.sidebarPosition == SidebarPosition.right,
      ),
    );
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !sidebarOnRight,
        leading: sidebarOnRight ? null : const AppSidebarMenuButton(),
        title: Text(_appBarTitle),
        actions: [
          ..._buildAppBarActions(),
          if (sidebarOnRight) const AppSidebarMenuButton(),
        ],
        bottom: TabBar(
          controller: _tabController,
          // 平均分布：可见分页等宽填充，不滚动。
          labelStyle: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
          unselectedLabelStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
          // 等宽平均分布时，单页可用宽度 = 屏宽 / 分页数。窄屏或大字号下
          // 该宽度可能小于标签文字宽度，默认 Tab 会以 fade 方式把超出的字裁掉
          // （例如「本地音乐」只显示成「本地音」、「播放列表」显示成「播放列」）。
          // 这里收紧水平内边距，并用 FittedBox 在空间不足时等比缩小文字，
          // 保证标签文字完整居中显示，同时不改「等宽、不滚动」的分布方式。
          labelPadding: const EdgeInsets.symmetric(horizontal: 4),
          // 分页数量与顺序由设置「音乐库分页」决定，被隐藏的分页不进 TabBar。
          tabs: [
            for (final id in _visibleTabIds)
              Tab(
                height: 54,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    _tabLabel(id),
                    maxLines: 1,
                    softWrap: false,
                  ),
                ),
              ),
          ],
        ),
      ),
      body: XyPageBackground(
        child: XyTabBarView(
          controller: _tabController,
          // 用 _DeferredTab 懒构建：TabBarView 会一次性索要全部子项的 Widget
          // 实例，若在此直接调用各分页的构建方法，每次切页都要把未显示
          // 分页（尤其本地音乐分页的歌手/专辑分组与拼音排序）全部重算一遍，
          // 这是切页卡顿的主因。改为让 PageView 只构建实际挂载的分页。
          children: [
            for (final id in _visibleTabIds)
              _DeferredTab(
                (pageContext) => _buildTabPage(id, pageContext),
                // 带 key：分页顺序/显隐变化后按 id 复用元素，不按位置错位。
                key: ValueKey('music-library-page-$id'),
              ),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // 收藏分页（排序 / 搜索 / 右上角「更多」菜单批量操作，与歌单详情页同款）。
  // ==========================================================================

  void _enterFavSearch() {
    setState(() => _favSearchMode = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _favSearchFocus.requestFocus();
    });
  }

  void _exitFavSearch() {
    _favSearchFocus.unfocus();
    setState(() {
      _favSearchMode = false;
      _favQuery = '';
      _favSearchController.clear();
    });
  }

  /// 布局完成后用真实高度修正悬浮头部占位，字体缩放等场景自适应。
  void _measureFavHeaders() {
    if (!mounted) return;
    final size = _favFloatingHeaderKey.currentContext?.size;
    if (size != null &&
        size.height > 0 &&
        (size.height - _favFloatingHeaderExtent).abs() > 0.5) {
      setState(() => _favFloatingHeaderExtent = size.height);
    }
  }

  /// 搜索框每输入一个字符都会触发一次 setState。缓存查询 Future，避免
  /// FutureBuilder 收到新 Future 而重复查询、短暂显示加载页。
  Future<List<Song>> _favSongsForPaths(List<String> paths) {
    final key = Object.hashAll(paths);
    if (_favSongsFuture == null || _favSongsFutureKey != key) {
      _favSongsFutureKey = key;
      _favSongsFuture = ref.read(libraryProvider.notifier).songsByPaths(paths);
    }
    return _favSongsFuture!;
  }

  /// 拖拽排序回调：基于当前展示顺序重排并持久化为收藏的自定义顺序。
  /// newIndex 已是移除 oldIndex 项后的目标位置（onReorderItem 语义）。
  Future<void> _favOnReorder(int oldIndex, int newIndex) async {
    final paths = [for (final song in _favSortedSongs) song.path];
    if (oldIndex < 0 || oldIndex >= paths.length) return;
    final path = paths.removeAt(oldIndex);
    paths.insert(newIndex.clamp(0, paths.length), path);
    await ref.read(favoritesProvider.notifier).setCustomOrder(paths);
    // customOrder 存在 notifier 私有字段里，不触发 provider 通知，
    // 需手动刷新以按新顺序重建列表。
    if (mounted) setState(() {});
  }

  /// 按当前排序方式整理收藏歌曲。时间排序基于收藏的添加顺序，
  /// 歌名/艺术家/专辑排序使用拼音避免中文乱序，自定义排序优先使用
  /// 拖拽保存的 customOrder，未记录过的新歌按添加顺序追加在末尾。
  List<Song> _applyFavSort(Map<String, Song> songsByPath, List<String> addedOrder) {
    switch (_favSort.key) {
      case SongSortKey.added:
        final ordered = _favSort.descending
            ? addedOrder.reversed
            : addedOrder;
        return [for (final path in ordered) ?songsByPath[path]];
      case SongSortKey.title:
      case SongSortKey.fileName:
      case SongSortKey.path:
      case SongSortKey.artist:
      case SongSortKey.album:
      case SongSortKey.modified:
        final all = [for (final path in addedOrder) ?songsByPath[path]];
        all.sort((a, b) {
          var result = compareSongsBySortKey(_favSort.key, a, b, _pinyinKey);
          if (result == 0) {
            result = _pinyinKey(a.title).compareTo(_pinyinKey(b.title));
          }
          return _favSort.descending ? -result : result;
        });
        return all;
      case SongSortKey.custom:
        final order = ref.read(favoritesProvider.notifier).customOrder;
        if (order == null || order.isEmpty) {
          return [for (final path in addedOrder) ?songsByPath[path]];
        }
        final rank = <String, int>{
          for (var i = 0; i < order.length; i++) order[i]: i,
        };
        final known = <Song>[];
        final appended = <Song>[];
        for (final path in addedOrder) {
          final song = songsByPath[path];
          if (song == null) continue;
          if (rank.containsKey(path)) {
            known.add(song);
          } else {
            appended.add(song);
          }
        }
        known.sort((a, b) => rank[a.path]!.compareTo(rank[b.path]!));
        return [...known, ...appended];
    }
  }

  /// 右上角「更多」菜单：批量下载 / 批量换源 / 批量保存到歌单 /
  /// 批量取消收藏 / 刷新。
  Future<void> _onFavMenuAction(_FavoritesMenuAction action) async {
    switch (action) {
      case _FavoritesMenuAction.batchDownload:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.download,
          songs: _favSortedSongs,
          onDownload: (selected, quality) => runBatchDownload(
            context,
            ref,
            songs: selected,
            qualityOverride: quality,
          ),
        );
      case _FavoritesMenuAction.batchSwitchSource:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.switchSource,
          songs: _favSortedSongs,
          onSwitchSource: (selected, plugin, lxSource) =>
              _favSwitchSourceFor(selected, plugin, lxSource),
        );
      case _FavoritesMenuAction.batchSaveToPlaylist:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.saveToPlaylist,
          songs: _favSortedSongs,
          onSaveToPlaylist: (selected, playlistId) =>
              _favSaveToPlaylist(selected, playlistId),
        );
      case _FavoritesMenuAction.batchUnfavorite:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.unfavorite,
          songs: _favSortedSongs,
          onUnfavorite: _favUnfavoriteSongs,
        );
      case _FavoritesMenuAction.refresh:
        _favRefresh();
    }
  }

  /// 批量取消收藏：仅取消收藏，音乐文件不会被删除。
  Future<void> _favUnfavoriteSongs(List<Song> selected) async {
    if (selected.isEmpty) return;
    final count = selected.length;
    final message = count == 1
        ? '确定取消收藏选中的 1 首歌曲吗？音乐文件不会被删除。'
        : '确定取消收藏选中的 $count 首歌曲吗？音乐文件不会被删除。';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('取消收藏'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('取消收藏'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final removed = await ref
        .read(favoritesProvider.notifier)
        .removeAll([for (final song in selected) song.path]);
    if (!mounted) return;
    XyNotice.show(
      context,
      message: removed > 0 ? '已取消收藏 $removed 首' : '所选歌曲均不在收藏中',
      type: removed > 0 ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  /// 批量保存到歌单：把所选歌曲加入目标歌单，已存在的自动跳过。
  Future<void> _favSaveToPlaylist(
    List<Song> selected,
    String playlistId,
  ) async {
    if (selected.isEmpty) return;
    final (added, exists) = await ref
        .read(playlistsProvider.notifier)
        .addQueueItems(playlistId, [
          for (final song in selected) song.toQueueItem(),
        ]);
    if (!mounted) return;
    final message = added > 0
        ? '已添加 $added 首到歌单${exists > 0 ? '，$exists 首已存在' : ''}'
        : '所选歌曲均已在歌单中';
    XyNotice.show(
      context,
      message: message,
      type: added > 0 ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  /// 刷新收藏：丢弃歌曲加载缓存并重新读取（文件变动后可见最新内容）。
  void _favRefresh() {
    setState(() => _favSongsFuture = null);
    XyNotice.show(
      context,
      message: '已刷新',
      type: XyNoticeType.success,
      compact: true,
    );
  }

  /// 批量换源：后台逐首搜索同名歌曲，原位替换收藏中的歌曲（对齐歌单管理
  /// 的换源交互）。进度写入批量任务，用户可继续听歌或切换到其他页面，
  /// 无需在前台等待。
  Future<void> _favSwitchSourceFor(
    List<Song> selected,
    EnabledMusicPlugin plugin,
    String? lxSource,
  ) async {
    if (selected.isEmpty || _favSwitchingSource) return;
    final favorites = ref.read(favoritesProvider.notifier);
    setState(() {
      _favSwitchingSource = true;
      _favSwitchingDone = 0;
      _favSwitchingTotal = selected.length;
    });
    // 不 await：换源在后台进行，页面销毁后仍会继续。
    unawaited(
      runBatchSwitchSource(
        context,
        ref,
        songs: selected,
        plugin: plugin,
        lxSource: lxSource,
        replace: (original, replacement) => favorites.replacePath(
          original.path,
          FavoriteSongSnapshot.fromSong(replacement),
        ),
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _favSwitchingDone = done;
              _favSwitchingTotal = total;
            });
          }
        },
        onFinished: () {
          if (mounted) setState(() => _favSwitchingSource = false);
        },
      ),
    );
  }

  Widget _buildFavoritesTab(BuildContext context) {
    final favPaths = ref.watch(favoritesProvider);
    if (favPaths.isEmpty) {
      return const _EmptyHint('还没有收藏歌曲\n长按歌曲或点击右侧菜单即可收藏');
    }
    final favorites = ref.read(favoritesProvider.notifier);
    // 播放队列里已收藏的网络歌曲回写快照：跨重启后收藏仍可播放。
    final playbackQueue = ref.watch(
      playerProvider.select((state) => state.queue),
    );
    final queuedSnapshots = <String, FavoriteSongSnapshot>{
      for (final item in playbackQueue)
        if (favPaths.contains(item.path) &&
            favorites.snapshotFor(item.path) == null &&
            (item.pluginId?.isNotEmpty == true ||
                item.path.startsWith('plugin://') ||
                item.path.startsWith('lx://') ||
                item.path.startsWith('http://') ||
                item.path.startsWith('https://')))
          item.path: FavoriteSongSnapshot.fromQueueItem(item),
    };
    final snapshotsToPersist = queuedSnapshots.entries
        .where((entry) => _snapshotSyncQueued.add(entry.key))
        .map((entry) => entry.value)
        .toList(growable: false);
    if (snapshotsToPersist.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final snapshot in snapshotsToPersist) {
          favorites.rememberSnapshot(snapshot);
        }
      });
    }
    final localPaths = favPaths
        .where(
          (path) =>
              favorites.snapshotFor(path) == null &&
              !queuedSnapshots.containsKey(path),
        )
        .toList();
    return FutureBuilder<List<Song>>(
      // 不能按收藏集合给 FutureBuilder 加 key：取消收藏会让 key 变化，
      // 整棵子树（连同 SongsListView 内部的 ScrollController）被丢弃重建，
      // 列表随即滚回顶部。FutureBuilder 换 Future 时会保留上一份 data
      // （_snapshot.inState(none)），配合下方「无数据才显示加载页」即可
      // 原地更新列表、保住当前滚动位置。
      future: _favSongsForPaths(localPaths),
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done && !snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.hasError) {
          return _EmptyHint('加载失败：${snap.error}');
        }
        final songsByPath = <String, Song>{
          for (final song in snap.data ?? const <Song>[]) song.path: song,
        };
        for (final path in favPaths) {
          final snapshot =
              favorites.snapshotFor(path) ?? queuedSnapshots[path];
          if (snapshot != null) songsByPath[path] = snapshot.toSong();
        }
        // favPaths（LinkedHashSet）的迭代顺序即收藏添加顺序。
        final addedOrder = favPaths.toList();
        final songs = _applyFavSort(songsByPath, addedOrder);
        if (songs.isEmpty) {
          return const _EmptyHint('收藏的歌曲已不在音乐库中');
        }
        final query = _favQuery.trim().toLowerCase();
        final filteredSongs = query.isEmpty
            ? songs
            : songs
                  .where((song) => _matchesSongQuery(song, query))
                  .toList();
        // 供拖拽回调与「更多」菜单操作读取当前展示顺序。
        _favSortedSongs = filteredSongs;
        // 布局完成后修正悬浮头部占位高度。
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _measureFavHeaders(),
        );
        return Stack(
          children: [
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.only(top: _favFloatingHeaderExtent),
                child: filteredSongs.isEmpty
                    ? Center(
                        child: Text(
                          '没有找到匹配的收藏歌曲',
                          style: TextStyle(
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    : SongsListView(
                        songs: filteredSongs,
                        padding: EdgeInsets.fromLTRB(
                          10,
                          0,
                          10,
                          MediaQuery.paddingOf(context).bottom + 12,
                        ),
                        // 搜索过滤时下标与全量收藏不一致，禁止拖拽；
                        // 拖拽手柄仅在自定义排序的编辑模式中显示。
                        onReorder:
                            _favSort.key == SongSortKey.custom &&
                                _favDragEditMode &&
                                query.isEmpty
                            ? _favOnReorder
                            : null,
                        onPlay: (list, i) {
                          // 点击列表先收起搜索焦点：搜索框残留焦点时，
                          // 播放触发的页面重建会把输入连接重新挂上，
                          // 键盘随即弹出（见 _onTabChanged 内注释）。
                          if (_favSearchFocus.hasFocus) {
                            _favSearchFocus.unfocus();
                          }
                          return ref
                              .read(libraryProvider.notifier)
                              .playList(list, i);
                        },
                      ),
              ),
            ),
            // 悬浮头部必须 Positioned 定位：若作为非 Positioned 子项，
            // 松约束下 Stack 会 shrink-wrap 到头部高度，
            // Positioned.fill 的列表随之被钳制，歌曲全部消失。
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: KeyedSubtree(
                key: _favFloatingHeaderKey,
                child: Column(
                  children: [
                    if (_favSearchMode)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                        child: FrostedSearchField(
                          controller: _favSearchController,
                          focusNode: _favSearchFocus,
                          hintText: '搜索歌曲、歌手或专辑',
                          onChanged: (value) =>
                              setState(() => _favQuery = value),
                          showClearSuffix: true,
                          padding: EdgeInsets.zero,
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Row(
                        children: [
                          Text(
                            query.isEmpty
                                ? '${filteredSongs.length} 首歌曲'
                                : '${filteredSongs.length} / ${songs.length} 首歌曲',
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const Spacer(),
                          FilledButton.tonalIcon(
                            onPressed: filteredSongs.isEmpty
                                ? null
                                : () => ref
                                      .read(libraryProvider.notifier)
                                      .playAll(filteredSongs),
                            icon: const Icon(Icons.play_arrow, size: 20),
                            label: const Text('播放全部'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // ==========================================================================
  // 歌单分页：歌单卡片列表 + 多选批量删除（清空）。
  // ==========================================================================

  void _togglePlaylistSelection(String id) {
    setState(() {
      if (!_playlistSelectedIds.add(id)) _playlistSelectedIds.remove(id);
    });
  }

  void _enterPlaylistSelection(String id) {
    setState(() {
      _playlistSelectionMode = true;
      _playlistSelectedIds.add(id);
    });
  }

  void _leavePlaylistSelection() {
    setState(() {
      _playlistSelectionMode = false;
      _playlistSelectedIds.clear();
    });
  }

  void _selectAllPlaylists() {
    final playlists = ref.read(playlistsProvider);
    setState(() {
      _playlistSelectedIds
        ..clear()
        ..addAll(playlists.map((playlist) => playlist.id));
    });
  }

  /// 多选批量删除歌单（清空所选）：歌曲文件不会被删除。
  Future<void> _deleteSelectedPlaylists() async {
    final count = _playlistSelectedIds.length;
    if (count == 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('批量删除歌单'),
        content: Text('确定删除选中的 $count 个歌单吗？歌曲文件不会被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(playlistsProvider.notifier).deleteMany(_playlistSelectedIds);
    if (!mounted) return;
    _leavePlaylistSelection();
  }

  Widget _buildPlaylistsTab(BuildContext context) {
    final playlists = ref.watch(playlistsProvider);
    if (playlists.isEmpty) {
      return const _EmptyHint('还没有歌单\n在探索页或本地音乐中长按歌曲即可创建');
    }
    return Column(
      children: [
        _TabHeaderBar(
          countLabel: '${playlists.length} 个歌单',
          onAction: () => _playAllPlaylists(),
        ),
        Expanded(
          child: ListView.builder(
            padding: EdgeInsets.fromLTRB(
              16,
              2,
              16,
              MediaQuery.paddingOf(context).bottom + 12,
            ),
            itemCount: playlists.length,
            itemBuilder: (context, index) =>
                _buildPlaylistTile(context, playlists[index]),
          ),
        ),
      ],
    );
  }

  Widget _buildPlaylistTile(BuildContext context, MobilePlaylist playlist) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: XyPanel(
        padding: EdgeInsets.zero,
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 6,
          ),
          leading: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_playlistSelectionMode)
                Checkbox(
                  value: _playlistSelectedIds.contains(playlist.id),
                  onChanged: (_) => _togglePlaylistSelection(playlist.id),
                ),
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: Theme.of(
                    context,
                  ).colorScheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(13),
                ),
                clipBehavior: Clip.antiAlias,
                child: playlist.songPaths.isNotEmpty
                    ? CoverImage(
                        songPath: playlist.songPaths.first,
                        imageUrl: playlist.effectiveCoverUrl,
                        width: 48,
                        height: 48,
                        radius: 0,
                        icon: Icons.queue_music_rounded,
                      )
                    : Icon(
                        Icons.queue_music_rounded,
                        color: Theme.of(context).colorScheme.primary,
                      ),
              ),
            ],
          ),
          title: Text(
            playlist.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          subtitle: Text(
            playlist.importSources.isEmpty
                ? '${playlist.songPaths.length} 首歌曲'
                : '${playlist.songPaths.length} 首歌曲'
                      ' · ${playlist.importSources.length} 个来源',
          ),
          trailing: _playlistSelectionMode
              ? null
              : PopupMenuButton<String>(
                  tooltip: '更多',
                  onSelected: (action) {
                    switch (action) {
                      case 'sync':
                        syncPlaylistWithNotice(context, ref, playlist);
                      case 'rename':
                        renamePlaylistWithDialog(context, ref, playlist);
                      case 'delete':
                        deletePlaylistWithDialog(context, ref, playlist);
                      case 'export':
                        exportXyPlaylistFile(context, ref, playlist);
                    }
                  },
                  itemBuilder: (context) => [
                    if (playlist.importSources.isNotEmpty)
                      const PopupMenuItem(
                        value: 'sync',
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.sync_rounded),
                          title: Text('同步来源'),
                        ),
                      ),
                    const PopupMenuItem(
                      value: 'rename',
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.edit_outlined),
                        title: Text('重命名'),
                      ),
                    ),
                    const PopupMenuItem(
                      value: 'export',
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.file_upload_outlined),
                        title: Text('导出歌单'),
                      ),
                    ),
                    const PopupMenuItem(
                      value: 'delete',
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.delete_outline),
                        title: Text('删除歌单'),
                      ),
                    ),
                  ],
                  icon: const Icon(Icons.more_horiz_rounded),
                ),
          onTap: () {
            if (_playlistSelectionMode) {
              _togglePlaylistSelection(playlist.id);
            } else {
              context.push('/home/playlists/${playlist.id}');
            }
          },
          onLongPress: _playlistSelectionMode
              ? null
              : () => _enterPlaylistSelection(playlist.id),
        ),
      ),
    );
  }

  /// 播放全部：合并所有歌单的歌曲（按路径去重，首个歌单优先），
  /// 本地歌曲经曲库解析，网络歌曲走歌单快照。
  Future<void> _playAllPlaylists() async {
    final playlists = ref.read(playlistsProvider);
    final paths = <String>[];
    final snapshots = <String, PlaylistSongSnapshot>{};
    for (final playlist in playlists) {
      for (final path in playlist.songPaths) {
        if (!paths.contains(path)) {
          paths.add(path);
          final snapshot = playlist.songSnapshots[path];
          if (snapshot != null) snapshots[path] = snapshot;
        }
      }
    }
    if (paths.isEmpty) return;
    final localPaths = paths
        .where((path) => !snapshots.containsKey(path))
        .toList();
    final songsByPath = <String, Song>{};
    if (localPaths.isNotEmpty) {
      final songs = await ref
          .read(libraryProvider.notifier)
          .songsByPaths(localPaths);
      for (final song in songs) {
        songsByPath[song.path] = song;
      }
    }
    for (final entry in snapshots.entries) {
      songsByPath[entry.key] = entry.value.toSong();
    }
    final songs = [for (final path in paths) ?songsByPath[path]];
    if (songs.isNotEmpty) {
      await ref.read(libraryProvider.notifier).playAll(songs);
    }
  }

  // ==========================================================================
  // 本地音乐分页：歌曲 / 歌手 / 专辑 三个子分页；搜索在右上角，
  // 排序 / 多选 / 刷新在歌曲列表顶部的工具行。
  // ==========================================================================

  void _enterLocalSearch() {
    setState(() => _localSearchMode = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _localSearchFocus.requestFocus();
    });
  }

  void _exitLocalSearch() {
    _localSearchFocus.unfocus();
    setState(() {
      _localSearchMode = false;
      _localQuery = '';
      _localSearchController.clear();
    });
  }

  void _enterLocalSelection() {
    setState(() {
      _localSelectionMode = true;
      // 多选仅在歌曲子分页可用，切过去保证用户能看到勾选效果。
      _localTabController.animateTo(0);
    });
  }

  void _localExitSelection() {
    setState(() {
      _localSelectionMode = false;
      _localSelectedPaths.clear();
    });
  }

  void _localToggleSelection(Song song) {
    setState(() {
      if (!_localSelectedPaths.add(song.path)) {
        _localSelectedPaths.remove(song.path);
      }
    });
  }

  void _localToggleAll() {
    final songs = ref.read(libraryProvider).songs;
    setState(() {
      final allSelected = songs.isNotEmpty &&
          _localSelectedPaths.length == songs.length &&
          songs.every((song) => _localSelectedPaths.contains(song.path));
      if (allSelected) {
        _localSelectedPaths.clear();
      } else {
        _localSelectedPaths
          ..clear()
          ..addAll(songs.map((song) => song.path));
      }
    });
  }

  /// 多选一键收藏：批量添加到收藏，已在收藏中的跳过。
  Future<void> _localFavoriteSelected() async {
    if (_localSelectedPaths.isEmpty) return;
    final songs = ref.read(libraryProvider).songs;
    final selected = songs
        .where((song) => _localSelectedPaths.contains(song.path))
        .toList();
    if (selected.isEmpty) return;
    final added = await ref
        .read(favoritesProvider.notifier)
        .addAll(selected.map(FavoriteSongSnapshot.fromSong));
    if (!mounted) return;
    _localExitSelection();
    XyNotice.show(
      context,
      message: added > 0 ? '已收藏 $added 首歌曲' : '所选歌曲均已在收藏中',
      type: XyNoticeType.success,
    );
  }

  /// 多选批量删除本地音乐：默认仅从列表移除（文件保留在磁盘），勾选
  /// 「同时删除本地文件」才永久删除设备文件，并同步移除收藏与重扫曲库。
  Future<void> _localDeleteSelected() async {
    if (_localDeleting || _localSelectedPaths.isEmpty) return;
    final songs = ref
        .read(libraryProvider)
        .songs
        .where((song) => _localSelectedPaths.contains(song.path))
        .toList();
    if (songs.isEmpty) return;
    final target = songs.length == 1 ? '《${songs.first.title}》' : '选中的 ${songs.length} 首歌曲';
    var alsoDeleteFiles = false;
    final deleteFiles = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('删除歌曲'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('确定删除$target吗？'),
              const SizedBox(height: 8),
              CheckboxListTile(
                value: alsoDeleteFiles,
                onChanged: (value) =>
                    setDialogState(() => alsoDeleteFiles = value ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('同时删除本地文件'),
                subtitle: Text(
                  alsoDeleteFiles ? '文件将被永久删除，不可恢复' : '仅从列表移除，文件保留在设备上',
                  style: TextStyle(
                    fontSize: 12,
                    color: alsoDeleteFiles
                        ? Theme.of(ctx).colorScheme.error
                        : Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      ),
    );
    if (deleteFiles != true || !mounted) return;
    setState(() => _localDeleting = true);
    try {
      if (alsoDeleteFiles) {
        var failed = 0;
        for (final song in songs) {
          try {
            await deleteMusicFile(path: song.path);
          } catch (_) {
            failed++;
          }
        }
        // 同步收藏：已删除文件的收藏项一并移除，避免残留失效路径。
        final favorites = ref.read(favoritesProvider);
        for (final song in songs) {
          if (favorites.contains(song.path)) {
            await ref.read(favoritesProvider.notifier).toggle(song.path);
          }
        }
        // 重扫文件夹把删除同步进数据库（增量 diff，只处理变更）。
        await ref.read(libraryProvider.notifier).scanAllFolders();
        if (!mounted) return;
        _localExitSelection();
        XyNotice.show(
          context,
          message: failed > 0
              ? '已删除 ${songs.length - failed} 首，$failed 首删除失败'
              : '已删除 ${songs.length} 首',
          type: failed > 0 ? XyNoticeType.warning : XyNoticeType.success,
        );
      } else {
        // 仅从列表移除：文件与数据库记录保留，本地音乐列表（含歌手/
        // 专辑分组视图）不再展示。
        await ref
            .read(libraryProvider.notifier)
            .hideSongs([for (final song in songs) song.path]);
        if (!mounted) return;
        _localExitSelection();
        XyNotice.show(
          context,
          message: '已从列表移除 ${songs.length} 首（重新扫描后恢复）',
        );
      }
    } finally {
      if (mounted) setState(() => _localDeleting = false);
    }
  }

  /// 多选批量添加到歌单。
  Future<void> _localAddSelectedToPlaylist() async {
    if (_localSelectedPaths.isEmpty) return;
    final songs = ref.read(libraryProvider).songs;
    final selected = songs
        .where((song) => _localSelectedPaths.contains(song.path))
        .toList();
    if (selected.isEmpty) return;
    final result = await showPlaylistPicker(
      context,
      items: [for (final song in selected) song.toQueueItem()],
    );
    if (!mounted || result == null) return;
    _localExitSelection();
    final name = ref
        .read(playlistsProvider)
        .where((value) => value.id == result.playlistId)
        .firstOrNull
        ?.name;
    final parts = <String>[
      if (result.addedCount > 0) '已添加 ${result.addedCount} 首到歌单“$name”',
      if (result.existsCount > 0) '${result.existsCount} 首已在歌单中',
    ];
    XyNotice.show(
      context,
      message: parts.isEmpty ? '所选歌曲均已在歌单中' : parts.join('，'),
      type: result.addedCount > 0 ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  /// 刷新本地曲库：重扫全部扫描目录（本地音乐 / 文件夹分页共用）。
  Future<void> _refreshLibrary() async {
    if (_libraryScanning) return;
    setState(() => _libraryScanning = true);
    try {
      final count = await ref.read(libraryProvider.notifier).scanAllFolders();
      if (!mounted) return;
      XyNotice.show(
        context,
        message: count > 0 ? '已扫描到 $count 首歌曲' : '未扫描到歌曲',
        duration: const Duration(seconds: 2),
      );
    } on Exception catch (e) {
      if (!mounted) return;
      XyNotice.show(
        context,
        message: '扫描失败：${e.toString().replaceFirst('Exception: ', '')}',
        duration: const Duration(seconds: 2),
      );
    } finally {
      if (mounted) setState(() => _libraryScanning = false);
    }
  }

  /// 按指定键给本地歌曲分组（歌手/专辑视图共用），键按拼音排序。
  Map<String, List<Song>> _groupLocalSongs(
    List<Song> songs,
    String Function(Song song) keyOf,
    String unknownLabel,
  ) {
    final groups = <String, List<Song>>{};
    for (final song in songs) {
      final raw = keyOf(song).trim();
      groups.putIfAbsent(raw.isEmpty ? unknownLabel : raw, () => []).add(song);
    }
    return groups;
  }

  /// 歌曲子分页排序（带缓存）：排序方式为 custom 时直接用扫描序；
  /// 否则按拼音排序，结果按「曲库引用 + 排序方式」缓存复用。
  List<Song> _localSortedSongs(List<Song> songs) {
    if (identical(songs, _localSortedCacheSongs) &&
        _localSortedCacheKey == _localSort.key &&
        _localSortedCacheDescending == _localSort.descending) {
      return _localSortedCache;
    }
    final sorted = _localSort.key == SongSortKey.custom
        ? songs
        : [...songs]..sort((a, b) {
            var result = compareSongsBySortKey(
              _localSort.key,
              a,
              b,
              _pinyinKey,
            );
            if (result == 0) {
              result = _pinyinKey(a.title).compareTo(_pinyinKey(b.title));
            }
            return _localSort.descending ? -result : result;
          });
    _localSortedCacheSongs = songs;
    _localSortedCacheKey = _localSort.key;
    _localSortedCacheDescending = _localSort.descending;
    _localSortedCache = sorted;
    return sorted;
  }

  /// 歌手 / 专辑分组（带缓存）：曲库引用与分组类别不变时复用分组结果与
  /// 已按拼音排好的分组名。
  ({Map<String, List<Song>> groups, List<String> names}) _localGroupsCached(
    List<Song> songs,
    String Function(Song song) keyOf,
    String unknownLabel,
  ) {
    if (identical(songs, _localGroupCacheSongs) &&
        _localGroupCacheKind == unknownLabel) {
      return (groups: _localGroupCache, names: _localGroupCacheNames);
    }
    final groups = _groupLocalSongs(songs, keyOf, unknownLabel);
    final names = groups.keys.toList()
      ..sort((a, b) => _pinyinKey(a).compareTo(_pinyinKey(b)));
    _localGroupCacheSongs = songs;
    _localGroupCacheKind = unknownLabel;
    _localGroupCache = groups;
    _localGroupCacheNames = names;
    return (groups: groups, names: names);
  }

  Widget _buildLocalTab(BuildContext context) {
    final songs = ref.watch(libraryProvider.select((s) => s.songs));
    // 歌曲 / 歌手 / 专辑分类常驻：即使本地库为空也显示三个类目（空态
    // 提示放在各子分页列表区内，不再整页替换掉分类栏）。用户反馈空库
    // 时三个类目消失、扫描完目录分类栏才出现，观感突兀。
    return Column(
      children: [
        TabBar(
          controller: _localTabController,
          // 平均分布：歌曲/歌手/专辑三个子分页等宽填充，不滚动。
          labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          unselectedLabelStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
          tabs: const [
            Tab(text: '歌曲', height: 44),
            Tab(text: '歌手', height: 44),
            Tab(text: '专辑', height: 44),
          ],
        ),
        Expanded(
          child: XyTabBarView(
            controller: _localTabController,
            // 同样懒构建：默认只构建「歌曲」子分页，歌手 / 专辑分组视图
            // （含整库分组与拼音排序）仅在切到该子分页时才计算。
            children: [
              _DeferredTab((context) => _buildLocalSongsTab(context, songs)),
              _DeferredTab(
                (context) => _buildLocalGroupsTab(
                  context,
                  songs,
                  keyOf: (song) => song.artist,
                  unknownLabel: '未知歌手',
                  emptyLabel: '暂无歌手信息',
                  icon: Icons.person_rounded,
                  unitLabel: '位歌手',
                ),
              ),
              _DeferredTab(
                (context) => _buildLocalGroupsTab(
                  context,
                  songs,
                  keyOf: (song) => song.album,
                  unknownLabel: '未知专辑',
                  emptyLabel: '暂无专辑信息',
                  icon: Icons.album_rounded,
                  unitLabel: '张专辑',
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLocalSongsTab(BuildContext context, List<Song> songs) {
    // 排序仅作用于歌曲子分页的展示与播放顺序；custom = 曲库扫描序。
    final sortedSongs = _localSortedSongs(songs);
    // 搜索过滤在排序之后应用：排序缓存不失效，只筛展示与播放集合。
    final query = _localQuery.trim().toLowerCase();
    final visibleSongs = query.isEmpty
        ? sortedSongs
        : sortedSongs.where((s) => _matchesSongQuery(s, query)).toList();
    final allSelected = visibleSongs.isNotEmpty &&
        _localSelectedPaths.length == visibleSongs.length &&
        visibleSongs.every((song) => _localSelectedPaths.contains(song.path));
    return Column(
      children: [
        if (_localSearchMode)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: FrostedSearchField(
              controller: _localSearchController,
              focusNode: _localSearchFocus,
              hintText: '搜索歌曲、歌手、专辑',
              onChanged: (value) => setState(() => _localQuery = value),
              showClearSuffix: true,
            ),
          ),
        _TabHeaderBar(
          countLabel: query.isEmpty
              ? '${visibleSongs.length} 首歌曲'
              : '${visibleSongs.length} / ${sortedSongs.length} 首歌曲',
          onAction: () =>
              ref.read(libraryProvider.notifier).playAll(visibleSongs),
          // 排序 / 多选 / 刷新上移并入本行（原独立工具行移除）。
          leadingTools: [
            SongSortMenuButton(
              sort: _localSort,
              onSortChanged: (sort) {
                setState(() => _localSort = sort);
                _rememberSort(kMusicLibraryTabLocal, sort);
              },
            ),
            IconButton(
              tooltip: '多选',
              onPressed: visibleSongs.isEmpty ? null : _enterLocalSelection,
              icon: const Icon(Icons.checklist_rounded),
            ),
            IconButton(
              tooltip: _libraryScanning ? '扫描中...' : '刷新',
              onPressed: _libraryScanning ? null : _refreshLibrary,
              icon: _libraryScanning
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        Expanded(
          child: songs.isEmpty
              ? const _EmptyHint('本地音乐库为空\n点击右上角「扫描目录」添加本地音乐文件夹')
              : SongsListView(
            songs: visibleSongs,
            padding: EdgeInsets.fromLTRB(
              10,
              0,
              10,
              _localSelectionMode
                  ? 12
                  : MediaQuery.paddingOf(context).bottom + 12,
            ),
            selectionMode: _localSelectionMode,
            isSelected: (song) => _localSelectedPaths.contains(song.path),
            onToggleSelection: _localToggleSelection,
            onPlay: (list, i) =>
                ref.read(libraryProvider.notifier).playList(list, i),
          ),
        ),
        // 多选底部横排菜单：全选 / 收藏 / 加歌单。
        if (_localSelectionMode)
          _SelectionBottomBar(
            actions: [
              _SelectionAction(
                icon: Icon(
                  allSelected
                      ? Icons.deselect_rounded
                      : Icons.select_all_rounded,
                ),
                label: allSelected ? '取消全选' : '全选',
                onTap: _localToggleAll,
              ),
              _SelectionAction(
                icon: const _FavoriteAddIcon(),
                label: '收藏',
                onTap: _localSelectedPaths.isEmpty
                    ? null
                    : _localFavoriteSelected,
              ),
              _SelectionAction(
                icon: const Icon(Icons.playlist_add_check_rounded),
                label: '加歌单',
                onTap: _localSelectedPaths.isEmpty
                    ? null
                    : _localAddSelectedToPlaylist,
              ),
              _SelectionAction(
                icon: const Icon(Icons.delete_outline_rounded),
                label: '删除',
                onTap: _localSelectedPaths.isEmpty || _localDeleting
                    ? null
                    : _localDeleteSelected,
              ),
            ],
          ),
      ],
    );
  }

  /// 歌手 / 专辑分组视图：点击分组播放该组全部歌曲（与文件夹分页一致）。
  Widget _buildLocalGroupsTab(
    BuildContext context,
    List<Song> songs, {
    required String Function(Song song) keyOf,
    required String unknownLabel,
    required String emptyLabel,
    required IconData icon,
    required String unitLabel,
  }) {
    final cached = _localGroupsCached(songs, keyOf, unknownLabel);
    final groups = cached.groups;
    final names = cached.names;
    if (names.isEmpty) {
      return _EmptyHint(emptyLabel);
    }
    return Column(
      children: [
        _TabHeaderBar(
          countLabel: '${names.length} $unitLabel',
          onAction: () => ref.read(libraryProvider.notifier).playAll(songs),
        ),
        Expanded(
          child: ListView.builder(
            padding: EdgeInsets.fromLTRB(
              16,
              2,
              16,
              MediaQuery.paddingOf(context).bottom + 12,
            ),
            itemCount: names.length,
            itemBuilder: (context, index) {
              final name = names[index];
              final groupSongs = groups[name]!;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: XyPanel(
                  padding: EdgeInsets.zero,
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    leading: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: Theme.of(
                          context,
                        ).colorScheme.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(13),
                      ),
                      child: Icon(icon, color: Theme.of(context).colorScheme.primary),
                    ),
                    title: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text('${groupSongs.length} 首'),
                    trailing: Icon(
                      Icons.play_circle_outline_rounded,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    onTap: () =>
                        ref.read(libraryProvider.notifier).playAll(groupSongs),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // ==========================================================================
  // 最近播放分页：搜索 + 清空按钮位于 AppBar。
  // ==========================================================================

  void _enterRecentSearch() {
    setState(() => _recentSearchMode = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _recentSearchFocus.requestFocus();
    });
  }

  void _exitRecentSearch() {
    _recentSearchFocus.unfocus();
    setState(() {
      _recentSearchMode = false;
      _recentQuery = '';
      _recentSearchController.clear();
    });
  }

  Future<void> _clearRecent() async {
    final entries = ref.read(recentSongsProvider).valueOrNull ?? const [];
    if (entries.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空最近播放'),
        content: const Text('确定清空全部最近播放记录吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await clearRecentSongs(ref);
    if (!mounted) return;
    XyNotice.show(context, message: '已清空最近播放', type: XyNoticeType.success);
  }

  Widget _buildRecentTab(BuildContext context) {
    final recent = ref.watch(recentSongsProvider);
    return recent.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, _) => _EmptyHint('加载失败：$error'),
      data: (entries) {
        if (entries.isEmpty) {
          return const _EmptyHint('还没有播放记录');
        }
        final query = _recentQuery.trim().toLowerCase();
        final songs = [
          for (final entry in entries)
            if (query.isEmpty || _matchesSongQuery(entry.song, query))
              entry.song,
        ];
        return Column(
          children: [
            if (_recentSearchMode)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: FrostedSearchField(
                  controller: _recentSearchController,
                  focusNode: _recentSearchFocus,
                  hintText: '搜索最近播放的歌曲',
                  onChanged: (value) => setState(() => _recentQuery = value),
                  showClearSuffix: true,
                ),
              ),
            _TabHeaderBar(
              countLabel: query.isEmpty
                  ? '${songs.length} 首歌曲'
                  : '${songs.length} / ${entries.length} 首歌曲',
              onAction: songs.isEmpty
                  ? null
                  : () => ref.read(libraryProvider.notifier).playAll(songs),
            ),
            Expanded(
              child: songs.isEmpty
                  ? const Center(child: Text('未找到匹配的歌曲'))
                  : SongsListView(
                      songs: songs,
                      showFloatingButtons: false,
                      padding: EdgeInsets.fromLTRB(
                        10,
                        0,
                        10,
                        MediaQuery.paddingOf(context).bottom + 12,
                      ),
                      onPlay: (list, i) => ref
                          .read(libraryProvider.notifier)
                          .playList(list, i),
                      onRemoveAction: (song) => removeRecentSong(ref, song),
                      removeActionLabel: '从最近播放删除',
                    ),
            ),
          ],
        );
      },
    );
  }

  // ==========================================================================
  // 播放列表分页：与播放详情页的播放队列同款条式卡片——点按切歌、
  // 右侧把手拖拽排序、当前曲红色高亮；差异仅在删除方式：用红色删除
  // 按钮（占据原播放图标的位置）替代左滑删除。
  // ==========================================================================

  /// 删除时按歌曲实例（其次按路径）重新定位最新下标，避免连续删除
  /// 时用过期下标误删别的歌。
  int _liveQueueIndex(QueueItem item) {
    final queue = ref.read(playerProvider).queue;
    final byIdentity = queue.indexOf(item);
    if (byIdentity >= 0) return byIdentity;
    return queue.indexWhere((candidate) => candidate.path == item.path);
  }

  /// 「定位当前播放」：把正在播放的歌曲滚动到可视区中部。
  void _scrollToCurrentQueueItem() {
    if (!_queueScrollController.hasClients) return;
    final player = ref.read(playerProvider);
    final index = player.queueIndex;
    if (index < 0 || index >= player.queue.length) return;
    final position = _queueScrollController.position;
    final target = (index * _queueItemExtent -
            (position.viewportDimension - _queueItemExtent) / 2)
        .clamp(0.0, position.maxScrollExtent);
    _queueScrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  Widget _buildQueueTab(BuildContext context) {
    final queue = ref.watch(playerProvider.select((s) => s.queue));
    final queueIndex = ref.watch(playerProvider.select((s) => s.queueIndex));
    if (queue.isEmpty) {
      return const _EmptyHint('播放队列为空\n播放一首歌后这里会显示队列');
    }
    return Column(
      children: [
        _TabHeaderBar(
          countLabel: '${queue.length} 首歌曲',
          onAction: _scrollToCurrentQueueItem,
          actionIcon: Icons.my_location_rounded,
          actionLabel: '定位当前播放',
        ),
        Expanded(
          child: ReorderableListView.builder(
            scrollController: _queueScrollController,
            // 行高固定，指定 itemExtent 让「定位当前播放」的偏移量精确。
            itemExtent: _queueItemExtent,
            // 拖拽只从右侧把手发起，与整行点按切歌的手势互不冲突。
            buildDefaultDragHandles: false,
            padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom + 12,
            ),
            itemCount: queue.length,
            onReorderItem: (oldIndex, newIndex) {
              ref
                  .read(playerProvider.notifier)
                  .moveQueueItem(oldIndex, newIndex);
            },
            proxyDecorator: queueDragProxyDecorator,
            itemBuilder: (context, index) {
              final item = queue[index];
              return QueueRowCard(
                key: ValueKey('library-queue-row-${item.path}#$index'),
                index: index,
                item: item,
                current: index == queueIndex,
                onTap: () =>
                    ref.read(playerProvider.notifier).playIndex(index),
                onDelete: () {
                  final liveIndex = _liveQueueIndex(item);
                  if (liveIndex >= 0) {
                    ref
                        .read(playerProvider.notifier)
                        .removeQueueItem(liveIndex);
                  }
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 分页内容的懒构建壳：TabBarView（内部是 PageView）会一次性索要所有子项
/// 的 Widget 实例，但只把当前页（滑动过场时加上相邻页）真正挂载到元素树。
/// 若在索要时就直接调用各分页的构建方法，未显示的分页也会在每次父级
/// setState 时全量重算——本地音乐分页的歌手/专辑分组与拼音排序尤其昂贵，
/// 这正是分页切换卡顿的主因。本类把真正的构建推迟到该分页被挂载时，
/// 观感与原有完全一致，只是不再做无用功。
class _DeferredTab extends StatelessWidget {
  const _DeferredTab(this.builder, {super.key});

  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) => builder(context);
}

/// 各分页顶部的「数量 + 操作按钮」行。
class _TabHeaderBar extends StatelessWidget {
  const _TabHeaderBar({
    required this.countLabel,
    this.onAction,
    this.actionIcon = Icons.play_arrow,
    this.actionLabel = '播放全部',
    this.leadingTools = const <Widget>[],
  });

  final String countLabel;

  /// null 或列表为空时按钮禁用。
  final VoidCallback? onAction;

  /// 按钮图标与文案；播放列表分页改为「定位当前播放」。
  final IconData actionIcon;
  final String actionLabel;

  /// 数量与操作按钮之间的紧凑工具（本地音乐页的排序 / 多选 / 刷新），
  /// 原独立工具行上移并入本行（用户要求只上移、合理分布）。
  final List<Widget> leadingTools;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              countLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ),
          ...leadingTools,
          if (leadingTools.isNotEmpty) const SizedBox(width: 6),
          FilledButton.tonalIcon(
            onPressed: onAction,
            icon: Icon(actionIcon, size: 20),
            label: Text(actionLabel),
          ),
        ],
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.only(bottom: 60),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}

/// 收藏按钮图标：空心心形 + 右下角加号，表达“添加到收藏”。
class _FavoriteAddIcon extends StatelessWidget {
  const _FavoriteAddIcon();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 24,
      height: 24,
      child: Stack(
        clipBehavior: Clip.none,
        children: const [
          Align(
            alignment: Alignment.center,
            child: Icon(Icons.favorite_border_rounded, size: 22),
          ),
          Positioned(
            right: -2,
            bottom: -2,
            child: Icon(Icons.add_circle_rounded, size: 13),
          ),
        ],
      ),
    );
  }
}

/// 多选底部横排菜单的单个操作项。
class _SelectionAction {
  const _SelectionAction({
    required this.icon,
    required this.label,
    this.onTap,
  });

  final Widget icon;
  final String label;

  /// null 表示禁用（无选中或操作进行中）。
  final VoidCallback? onTap;
}

/// 多选模式的底部横排图标菜单（与歌单详情页同款）：批量操作进行中时
/// 对应按钮显示进度并禁用其余操作。
class _SelectionBottomBar extends StatelessWidget {
  const _SelectionBottomBar({required this.actions});

  final List<_SelectionAction> actions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainer,
      child: SafeArea(
        top: false,
        // Shell 已把自定义底栏+迷你播放栏的遮挡高度注入 MediaQuery.padding，
        // SafeArea 据此把菜单抬到悬浮元素之上。
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
          child: Row(
            children: [
              for (final action in actions)
                Expanded(
                  child: InkWell(
                    onTap: action.onTap,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            height: 26,
                            child: Center(
                              child: IconTheme.merge(
                                data: IconThemeData(
                                  size: 23,
                                  color: action.onTap != null
                                      ? scheme.onSurface
                                      : scheme.onSurfaceVariant.withValues(
                                          alpha: .45,
                                        ),
                                ),
                                child: action.icon,
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            action.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: action.onTap != null
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant.withValues(
                                      alpha: .45,
                                    ),
                            ),
                          ),
                        ],
                      ),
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
