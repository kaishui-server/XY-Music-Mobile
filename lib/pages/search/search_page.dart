import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../src/auth/auth_provider.dart';
import '../../src/core/settings.dart';
import '../../src/library/library_provider.dart';
import '../../src/navigation/animated_page_route.dart';
import '../../src/navigation/sidebar_controller.dart';
import '../../src/player/player_provider.dart';
import '../../src/plugins/artist_avatar_resolver.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/ui/xy_surface.dart';
import '../../src/widgets/bilibili_login_hint.dart';
import '../../src/widgets/cover_image.dart';
import '../../src/widgets/frosted_search_field.dart';
import '../../src/widgets/mini_player_bar.dart';
import '../../src/widgets/song_list_view.dart';
import '../../src/widgets/top_notice.dart';
import 'online_catalog_detail_page.dart';
import '../../src/navigation/paged_transition.dart';

bool isCurrentSearchSong(QueueItem? current, Song song) =>
    current?.path == song.path;

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({
    super.key,
    this.initialQuery = '',
    this.showSidebarButton = false,
    this.embeddedInShell = false,
    this.exploreMode = false,
  });

  final String initialQuery;
  final bool showSidebarButton;
  final bool embeddedInShell;
  final bool exploreMode;

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _PluginSearchState {
  const _PluginSearchState({
    this.songs = const [],
    this.catalog = const [],
    this.loading = false,
    this.searched = false,
    this.error,
  });

  final List<Song> songs;
  final List<PluginCatalogResult> catalog;
  final bool loading;
  final bool searched;
  final String? error;

  bool get hasResults => songs.isNotEmpty || catalog.isNotEmpty;
}

enum _SearchCategory { songs, artists, albums, playlists }

/// 搜索来源 Tab 的展示模型：一个插件一个 Tab，Tab 显示插件原名。
///
/// 多平台 LX 插件（kw/kg/tx/wy/mg）不拆分成多个 Tab，而是在 Tab
/// 右侧提供下拉按钮切换平台；搜索请求按当前选中平台过滤。
class _SearchSourceTab {
  const _SearchSourceTab({
    required this.plugin,
    required this.name,
    this.lxSources = const [],
  });

  final EnabledMusicPlugin plugin;

  /// Tab 标题：始终显示插件原名。
  final String name;

  /// LX 插件支持的平台列表（多平台时 Tab 提供下拉切换）。
  final List<String> lxSources;

  /// 是否需要显示平台下拉按钮。
  bool get canSwitchSource => lxSources.length > 1;

  bool get isBuiltInBilibili => plugin.path == builtInBilibiliPluginAsset;
}

/// LX 平台显示名，使用各平台的直接名称。
///
/// 下拉只展示宿主有搜索实现的平台（[kHostLxSearchSources]）：插件可能
/// 声明宿主搜不了的平台（如 lx-cit 的 bd、ikun 的 git），展示出来只会
/// 「选了就报错」，因此直接过滤掉，不留无效站点。汽水（qs）与哔哩哔哩
/// （bili）现已由宿主接入搜索，会正常出现在下拉里。
/// 未登记的代号走 [_lxSourceDisplayName] 兜底显示代号本身。
const _lxSourceNames = <String, String>{
  'kw': '酷我音乐',
  'kg': '酷狗音乐',
  'tx': 'QQ音乐',
  'wy': '网易云音乐',
  'mg': '咪咕音乐',
  'git': 'Gitcode',
  'qs': '汽水音乐',
  'jo': 'JOOX',
  'bili': '哔哩哔哩',
};

String _lxSourceDisplayName(String source) =>
    _lxSourceNames[source] ?? source.toUpperCase();

/// 把已启用插件列表转换成搜索 Tab 列表：一插件一 Tab。
///
/// [groupByKind] 为「设置 › 布局 › 插件分类显示 › 插件分类管理」开关：开启时
/// 按分类顺序重排（[kindOrder] 即插件管理页页签的自定义顺序，缺失/非法时
/// 回落内置顺序；同类插件内部保持原有顺序），关闭时 Tab 顺序完全跟随插件
/// 管理页里的插件拖动顺序。
List<_SearchSourceTab> _buildSearchSourceTabs(
  List<EnabledMusicPlugin> plugins, {
  Map<String, String> kindOverrides = const <String, String>{},
  List<String>? kindOrder,
  bool groupByKind = true,
}) {
  final ordered = groupByKind
      ? applyMusicPluginKindOrder(
          plugins,
          overrides: kindOverrides,
          kindOrder: kindOrder,
        )
      : plugins;
  return [
    for (final plugin in ordered)
      _SearchSourceTab(
        plugin: plugin,
        name: plugin.name,
        lxSources: plugin.isLx
            ? (plugin.lxSources.isEmpty
                  ? kHostLxSearchSources
                  // 只保留宿主有搜索实现的平台：插件声明的 bd/git/qs 等
                  // 平台没有宿主搜索，展示出来选了必报错（用户反馈「凭空
                  // 多了 BD 这类新站点」）。bili 已由 Rust `search_bili`
                  // 接入，所以会正常出现在这里。
                  : plugin.lxSources
                        .where(kHostLxSearchSources.contains)
                        .toList(growable: false))
            : const [],
      ),
  ];
}

class _SearchPageState extends ConsumerState<SearchPage>
    with SingleTickerProviderStateMixin {
  static const _historyKey = 'network_search_history_v1';
  static const _historyLimit = 50;

  late final TextEditingController _controller = TextEditingController(
    text: widget.initialQuery,
  );
  final Map<String, _PluginSearchState> _states = {};
  final Map<(String, _SearchCategory), Future<_PluginSearchState>>
      _bilibiliRequests = {};
  int? _readyBilibiliQuery;

  /// 歌手详情页头像补查：会话级缓存 + 并发去重，重复进入页面不重复打接口。
  late final ArtistAvatarResolver _artistAvatarResolver = ArtistAvatarResolver(
    fetchAvatar: _fetchArtistAvatar,
  );
  // 多平台 LX 插件的当前选中平台：plugin.id → 'all' 或平台 id。
  // 缺省视为“全部平台”。
  final Map<String, String> _lxChoice = {};
  late final TabController _categoryController;
  int _selectedPluginIndex = 0;

  /// 当前选中的来源插件 id：Tab 顺序会随分类重排/开关变化，只按
  /// 下标记录会把选中项挪到别的插件上，故以 id 为准（下标仅作当前帧索引）。
  String? _selectedPluginId;
  _SearchCategory _selectedCategory = _SearchCategory.songs;
  List<String> _history = const [];
  late final Future<void> _historyReady;
  final ScrollController _historyController = ScrollController();
  final FocusNode _searchFocusNode = FocusNode();
  // 来源菜单展开引起的失焦：跳过一次“失焦补发搜索”。
  bool _suppressFocusSearch = false;
  int _inputRevision = 0;
  int _searchedRevision = -1;
  int _queryToken = 0;
  DateTime _lastInputAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _submitConfirmTimer;
  // 同关键词防抖：键盘搜索动作与失焦回调可能对同一关键词双发提交，
  // 短窗口内重复提交直接忽略，避免高频冲击上游接口触发风控（5547）。
  String _lastSearchKeyword = '';
  DateTime _lastSearchAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _categoryController = TabController(
      length: _SearchCategory.values.length,
      vsync: this,
    );
    _searchFocusNode.addListener(_onSearchFocusChanged);
    _historyReady = _loadHistory();
    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _search(widget.initialQuery);
      });
    }
  }

  Future<void> _loadHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final loaded = _normalizeHistory(
      prefs.getStringList(_historyKey) ?? const [],
    );
    if (!mounted) return;
    setState(() => _history = loaded);
  }

  List<String> _normalizeHistory(Iterable<String> values) {
    final seen = <String>{};
    final normalized = <String>[];
    for (final value in values) {
      final keyword = value.trim();
      if (keyword.isEmpty || !seen.add(keyword.toLowerCase())) continue;
      normalized.add(keyword);
      if (normalized.length == _historyLimit) break;
    }
    return normalized;
  }

  void _recordHistory(String keyword) {
    unawaited(_recordHistoryWhenReady(keyword));
  }

  Future<void> _recordHistoryWhenReady(String keyword) async {
    await _historyReady;
    if (!mounted) return;
    final next = _normalizeHistory([keyword, ..._history]);
    if (next.length == _history.length &&
        next.indexed.every((entry) => entry.$2 == _history[entry.$1])) {
      return;
    }
    setState(() => _history = next);
    await _saveHistory(next);
  }

  Future<void> _saveHistory(List<String> history) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_historyKey, history);
  }

  void _removeHistory(String keyword) {
    final next = _history.where((item) => item != keyword).toList();
    setState(() => _history = next);
    unawaited(_saveHistory(next));
  }

  void _clearHistory() {
    setState(() => _history = const []);
    unawaited(_saveHistory(const []));
  }

  void _searchFromHistory(String keyword) {
    _controller.value = TextEditingValue(
      text: keyword,
      selection: TextSelection.collapsed(offset: keyword.length),
    );
    setState(() {});
    FocusScope.of(context).unfocus();
    unawaited(_search(keyword));
  }

  @override
  void dispose() {
    _submitConfirmTimer?.cancel();
    _searchFocusNode
      ..removeListener(_onSearchFocusChanged)
      ..dispose();
    _categoryController.dispose();
    _controller.dispose();
    _historyController.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _lastInputAt = DateTime.now();
    // 部分输入法的“搜索”动作先于字符提交到达：确认期内文本又发生了
    // 变化，说明该动作是随本次字符误发的，取消挂起的提交。
    _submitConfirmTimer?.cancel();
    _submitConfirmTimer = null;
    _inputRevision++;
    setState(() {});
    final keyword = value.trim();
    if (keyword.isEmpty) {
      _queryToken++;
      setState(() {
        _states.clear();
        _selectedCategory = _SearchCategory.songs;
        _categoryController.index = 0;
      });
      return;
    }
  }

  /// 键盘“搜索”动作的提交处理（带误报甄别）。
  ///
  /// 部分中文输入法（搜狗等）在候选字上屏时会随字符误发一次“搜索”
  /// 动作，且动作与字符提交的先后顺序不定：
  /// 1. 动作在字符提交**之后**到达——距最近一次输入不足 100ms，直接忽略；
  /// 2. 动作在字符提交**之前**到达——先挂起 200ms 确认定时器，若期间
  ///    文本发生变化（字符随后到达）则取消，视为误报。
  /// 只有确认期内文本始终未变的动作才视为用户真实按下搜索键，此时才
  /// 收起键盘并执行搜索。
  void _onSubmitted(String value) {
    if (DateTime.now().difference(_lastInputAt) <
        const Duration(milliseconds: 100)) {
      return;
    }
    _submitConfirmTimer?.cancel();
    _submitConfirmTimer = Timer(const Duration(milliseconds: 200), () {
      _submitConfirmTimer = null;
      if (!mounted) return;
      final keyword = _controller.text.trim();
      if (keyword.isEmpty) return;
      _searchFocusNode.unfocus();
      unawaited(_search(keyword));
    });
  }

  void _onSearchFocusChanged() {
    if (_searchFocusNode.hasFocus) return;
    if (_suppressFocusSearch) {
      _suppressFocusSearch = false;
      return;
    }
    final keyword = _controller.text.trim();
    if (keyword.isNotEmpty && _searchedRevision != _inputRevision) {
      unawaited(_search(keyword));
    }
  }

  String _stateKey(String tabKey, _SearchCategory category) =>
      '$tabKey:${category.name}';

  /// Tab 当前生效的平台：单平台 LX 返回该平台；多平台按用户选择，
  /// “全部”或未选返回 null（搜索全部平台）；非 LX 返回 null。
  String? _lxSourceFor(_SearchSourceTab tab) {
    final sources = tab.lxSources;
    if (sources.isEmpty) return null;
    if (sources.length == 1) return sources.first;
    final choice = _lxChoice[tab.plugin.id];
    if (choice == null || choice == 'all' || !sources.contains(choice)) {
      return null;
    }
    return choice;
  }

  /// Tab 的状态存储键：未筛选平台时用插件 id，筛选平台时附加平台 id，
  /// 保证各平台搜索结果互不覆盖、切换后可保留已加载的内容。
  String _tabKeyFor(_SearchSourceTab tab) {
    final source = _lxSourceFor(tab);
    return source == null ? tab.plugin.id : '${tab.plugin.id}__$source';
  }

  _PluginSearchState _stateForTab(
    _SearchSourceTab tab,
    _SearchCategory category,
  ) =>
      _states[_stateKey(_tabKeyFor(tab), category)] ??
      const _PluginSearchState();

  Future<void> _search(String input) async {
    final keyword = input.trim();
    if (keyword.isEmpty) return;
    final now = DateTime.now();
    if (keyword == _lastSearchKeyword &&
        now.difference(_lastSearchAt) < const Duration(milliseconds: 600)) {
      return;
    }
    _lastSearchKeyword = keyword;
    _lastSearchAt = now;
    _searchedRevision = _inputRevision;
    _recordHistory(keyword);
    final token = ++_queryToken;
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    if (!mounted || token != _queryToken) return;
    final kindOverrides = await ref.read(pluginKindOverridesProvider.future);
    // 分类页签顺序（插件管理页拖动排序后持久化），分类管理关闭时不参与重排。
    final kindOrder = await ref.read(pluginKindOrderProvider.future);
    final groupByKind =
        ref.read(settingsProvider).valueOrNull?.pluginKindGroupingEnabled ??
        true;
    if (!mounted || token != _queryToken) return;
    final tabs = _buildSearchSourceTabs(
      plugins,
      kindOverrides: kindOverrides,
      kindOrder: kindOrder,
      groupByKind: groupByKind,
    );
    _readyBilibiliQuery = token;
    final category = _selectedCategory;
    final songTabs = tabs
        .where((tab) => !tab.isBuiltInBilibili || category == _SearchCategory.songs)
        .toList();
    setState(() {
      for (final tab in tabs) {
        final tabKey = _tabKeyFor(tab);
        for (final item in _SearchCategory.values) {
          _states[_stateKey(tabKey, item)] = const _PluginSearchState();
        }
        if (songTabs.contains(tab)) {
          _states[_stateKey(tabKey, _SearchCategory.songs)] =
              const _PluginSearchState(loading: true, searched: true);
        }
      }
    });
    if (category != _SearchCategory.songs) {
      for (var tabIndex = 0; tabIndex < tabs.length; tabIndex++) {
        _ensureCategorySearch(tabs, pluginIndex: tabIndex, category: category);
      }
    }
    // 搜索并发数（搜索线程）：0=全部并行（默认），1~5=最多同时请求 N 个平台。
    final concurrency =
        ref.read(settingsProvider).valueOrNull?.searchConcurrency ?? 0;
    Future<void> searchSongs(_SearchSourceTab tab) =>
        _searchSource(tab, _SearchCategory.songs, keyword, token);
    if (concurrency > 0) {
      await runWithConcurrency(songTabs, concurrency, searchSongs);
    } else {
      await Future.wait(songTabs.map(searchSongs));
    }
  }

  Future<void> _searchSource(
    _SearchSourceTab tab,
    _SearchCategory category,
    String keyword,
    int token,
  ) async {
    if (!mounted || token != _queryToken) return;
    final stateKey = _stateKey(_tabKeyFor(tab), category);
    final lxSource = _lxSourceFor(tab);
    setState(() {
      _states[stateKey] = const _PluginSearchState(loading: true, searched: true);
    });
    final cacheKey = (keyword, category);
    Future<_PluginSearchState> fetch() =>
        _fetchSearchState(tab.plugin, category, keyword, lxSource);
    final request = tab.isBuiltInBilibili
        ? _bilibiliRequests.putIfAbsent(cacheKey, fetch)
        : fetch();
    try {
      final result = await request;
      if (!mounted || token != _queryToken) return;
      setState(() => _states[stateKey] = result);
      if (category == _SearchCategory.songs) {
        unawaited(
          ref
              .read(authProvider.notifier)
              .reportSearch(
                keyword: keyword,
                source: tab.plugin.id,
                resultCount: result.songs.length,
              )
              .catchError((_) {}),
        );
      }
    } catch (error) {
      if (!mounted || token != _queryToken) return;
      setState(() {
        _states[stateKey] = _PluginSearchState(
          searched: true,
          error: error.toString().replaceFirst('Exception: ', ''),
        );
      });
    } finally {
      if (tab.isBuiltInBilibili &&
          identical(_bilibiliRequests[cacheKey], request)) {
        _bilibiliRequests.remove(cacheKey);
      }
    }
  }

  Future<_PluginSearchState> _fetchSearchState(
    EnabledMusicPlugin plugin,
    _SearchCategory category,
    String keyword,
    String? lxSource,
  ) async {
    final runtime = ref.read(pluginRuntimeProvider);
    if (category == _SearchCategory.songs) {
      final songs = await runtime.search(plugin, keyword, lxSource: lxSource);
      return _PluginSearchState(
        songs: [
          for (final item in songs)
            if (item.title.trim().isNotEmpty) _songFromPlugin(plugin, item),
        ],
        searched: true,
      );
    }
    final catalog = switch (category) {
      _SearchCategory.artists =>
        await runtime.searchArtists(plugin, keyword, lxSource: lxSource),
      _SearchCategory.albums =>
        await runtime.searchAlbums(plugin, keyword, lxSource: lxSource),
      _SearchCategory.playlists => await runtime.searchPlaylists(
        plugin,
        keyword,
        includeAlbums: false,
        lxSource: lxSource,
      ),
      _SearchCategory.songs => const <PluginCatalogResult>[],
    };
    return _PluginSearchState(catalog: catalog, searched: true);
  }

  Song _songFromPlugin(EnabledMusicPlugin plugin, PluginSearchSong item) {
    return Song(
      path: pluginSongPath(plugin, item),
      title: item.title,
      artist: item.artist,
      album: item.album,
      albumKey: item.album,
      duration: (item.durationMs / 1000).round(),
      format: '网络',
      coverUrl: item.coverUrl,
      pluginId: plugin.id,
      pluginData: item.rawData,
      lyricsRaw: _embeddedLyrics(item.rawData),
    );
  }

  /// 歌手详情页头像补查：与播放页歌曲信息面板同一套兜底逻辑。
  Future<String> _fetchArtistAvatar(
    String pluginId,
    String artistName,
  ) async {
    if (!mounted) return '';
    final plugins = await ref.read(enabledMusicPluginsProvider.future);
    if (!mounted) return '';
    EnabledMusicPlugin? target;
    for (final plugin in plugins) {
      if (plugin.id == pluginId) {
        target = plugin;
        break;
      }
    }
    if (target == null) return '';
    final runtime = ref.read(pluginRuntimeProvider);
    return resolveArtistAvatar(
      isLx: target.isLx,
      artistName: artistName,
      searchPluginArtists: () => runtime.searchArtists(target!, artistName),
      resolvePublicAvatar: () => runtime.resolveArtistAvatarByName(artistName),
    );
  }

  Future<void> _openCatalogResult(
    _SearchSourceTab tab,
    _SearchCategory category,
    PluginCatalogResult item,
  ) async {
    final plugin = tab.plugin;
    final keyword = item.title.trim();
    if (keyword.isEmpty) return;
    // 与电脑版一致：先进入详情页，再在详情页内调用插件详情接口，
    // 避免点击后等待网络请求完成才发生页面跳转。
    final runtime = ref.read(pluginRuntimeProvider);
    final lxSource = _lxSourceFor(tab);
    final isBilibiliArtist = category == _SearchCategory.artists &&
        (isBilibiliPluginSource(plugin) || lxSource == 'bili');
    await Navigator.of(context).push<void>(
      XyAnimatedPageRoute(
        builder: (_) => OnlineCatalogDetailPage(
          title: keyword,
          subtitle: item.subtitle,
          coverUrl: item.coverUrl,
          categoryLabel: isBilibiliArtist
              ? 'UP主'
              : _categoryLabelForPlugin(category, plugin),
          bilibiliArtist: isBilibiliArtist ? (plugin: plugin, artist: item) : null,
          // 歌手封面缺失时按名补查（LX 走公开搜索，其余走插件歌手搜索）；
          // 专辑/歌单不补查。LX 的歌手条目 coverUrl 是聚合来的歌曲封面
          // 而非真头像，标记为兜底图让详情页用补查结果覆盖（用户反馈
          // 详情页与列表头像不统一的根因）。
          resolveCoverUrl: category == _SearchCategory.artists
              ? (name) => _artistAvatarResolver.resolve(plugin.id, name)
              : null,
          coverIsFallback:
              category == _SearchCategory.artists && plugin.isLx,
          loadSongs: () async {
            final results = switch (category) {
              _SearchCategory.artists => await runtime.getArtistSongs(
                plugin,
                item,
                lxSource: lxSource,
              ),
              _SearchCategory.albums => await runtime.getAlbumSongs(
                plugin,
                item,
                lxSource: lxSource,
              ),
              _SearchCategory.playlists => await _loadPlaylistSongs(
                runtime,
                plugin,
                item,
              ),
              _SearchCategory.songs => const <PluginSearchSong>[],
            };
            return results
                .where((song) => song.title.trim().isNotEmpty)
                .map((song) => _songFromPlugin(plugin, song))
                .toList();
          },
        ),
      ),
    );
  }

  Future<List<PluginSearchSong>> _loadPlaylistSongs(
    PluginRuntimeService runtime,
    EnabledMusicPlugin plugin,
    PluginCatalogResult item,
  ) async {
    final raw = item.rawData;
    // 洛雪歌单（searchPlaylists LX 分支）：rawData 带 lxSource，走宿主
    // 直连导入（音源脚本没有 importMusicSheet 动作）。
    final lxSource = raw['lxSource']?.toString().trim() ?? '';
    if (lxSource.isNotEmpty) {
      final playlistId =
          raw['playlistId']?.toString().trim() ??
          raw['id']?.toString().trim() ??
          '';
      final imported = await runtime.importLxPlaylistDirect(
        plugin,
        lxSource,
        playlistId,
      );
      return imported.songs;
    }
    final input = <String>[
      for (final key in const [
        'id',
        'playlistId',
        'playlist_id',
        'sheetId',
        'sheet_id',
        'albumId',
        'album_id',
        'url',
        'link',
      ])
        if (raw[key]?.toString().trim().isNotEmpty == true)
          raw[key].toString().trim(),
      if (item.id.trim().isNotEmpty) item.id.trim(),
      item.title.trim(),
    ].firstWhere((value) => value.isNotEmpty);
    final imported = await runtime.importPlaylist(plugin, input);
    return imported.songs;
  }

  Future<void> _retryBilibiliSearch(
    _SearchSourceTab tab,
    _SearchCategory category,
  ) async {
    final keyword = _controller.text.trim();
    if (keyword.isEmpty) return;
    if (keyword != _lastSearchKeyword) {
      await _search(keyword);
      return;
    }
    if (_readyBilibiliQuery != _queryToken ||
        _stateForTab(tab, category).loading) {
      return;
    }
    await _searchSource(tab, category, keyword, _queryToken);
  }

  void _ensureCategorySearch(
    List<_SearchSourceTab> tabs, {
    int? pluginIndex,
    _SearchCategory? category,
  }) {
    final index = pluginIndex ?? _selectedPluginIndex;
    final selected = category ?? _selectedCategory;
    if (index < 0 || index >= tabs.length) return;
    final tab = tabs[index];
    if (selected == _SearchCategory.songs && !tab.isBuiltInBilibili) return;
    final keyword = _controller.text.trim();
    if (tab.isBuiltInBilibili &&
        (_readyBilibiliQuery != _queryToken || keyword != _lastSearchKeyword)) {
      return;
    }
    final state = _stateForTab(tab, selected);
    if (state.loading || state.searched || keyword.isEmpty) return;
    unawaited(_searchSource(tab, selected, keyword, _queryToken));
  }

  /// 展开来源菜单前清掉搜索框的焦点记忆。
  ///
  /// PopupMenuRoute 收起时会把焦点还原到打开前的焦点节点及其所在
  /// FocusScope 记录的 focusedChild。若那里仍记着搜索框，点空白收起
  /// 菜单就会让焦点落回输入框并重新唤起键盘（此处预期是收起键盘、
  /// 保持无焦点）。因此在 push 菜单路由之前先让所在 FocusScope 失焦。
  ///
  /// 这次失焦只是展开菜单的副作用，不该按“用户离开输入框”补发搜索，
  /// 否则会与选中平台后的加载请求双发（易触发上游风控）。
  void _releaseSearchFocusForMenu() {
    final hadFocus = _searchFocusNode.hasFocus;
    _suppressFocusSearch = hadFocus;
    FocusScope.of(context).unfocus();
  }

  /// 菜单收起后的兜底：焦点若仍被还原到搜索框，立即收回。
  void _keepSearchFocusClosedAfterMenu() {
    _suppressFocusSearch = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_searchFocusNode.hasFocus) _searchFocusNode.unfocus();
    });
  }

  /// 切换多平台 LX 插件的搜索平台并按需加载新平台的搜索结果。
  void _switchLxSource(_SearchSourceTab tab, String choice) {
    if (_lxChoice[tab.plugin.id] == choice) return;
    setState(() => _lxChoice[tab.plugin.id] = choice);
    final keyword = _controller.text.trim();
    if (keyword.isEmpty) return;
    final token = _queryToken;
    final songsState = _stateForTab(tab, _SearchCategory.songs);
    if (!songsState.searched) {
      unawaited(_searchSource(tab, _SearchCategory.songs, keyword, token));
    }
    if (_selectedCategory != _SearchCategory.songs) {
      final categoryState = _stateForTab(tab, _selectedCategory);
      if (!categoryState.searched) {
        unawaited(
          _searchSource(tab, _selectedCategory, keyword, token),
        );
      }
    }
  }

  /// 构建一级来源 Tab：普通插件显示插件名；多平台 LX 插件在名称右侧
  /// 附带下拉按钮，点击弹出平台选择菜单（不触发 Tab 切换）。
  Widget _buildSourceTab(_SearchSourceTab tab) {
    if (!tab.canSwitchSource) return Tab(text: tab.name);
    final current = _lxChoice[tab.plugin.id] ?? 'all';
    return Tab(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: Text(tab.name, overflow: TextOverflow.ellipsis)),
          PopupMenuButton<String>(
            tooltip: '选择音源平台',
            initialValue: current,
            onOpened: _releaseSearchFocusForMenu,
            onCanceled: _keepSearchFocusClosedAfterMenu,
            onSelected: (value) {
              _switchLxSource(tab, value);
              _keepSearchFocusClosedAfterMenu();
            },
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 156),
            itemBuilder: (context) => [
              _sourceMenuEntry('all', '全部平台', current == 'all'),
              for (final source in tab.lxSources)
                _sourceMenuEntry(
                  source,
                  _lxSourceDisplayName(source),
                  current == source,
                ),
            ],
            child: const Icon(Icons.arrow_drop_down),
          ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _sourceMenuEntry(
    String value,
    String label,
    bool selected,
  ) {
    return PopupMenuItem<String>(
      value: value,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: selected
                ? const Icon(Icons.check, size: 18)
                : const SizedBox.shrink(),
          ),
          Text(label),
        ],
      ),
    );
  }

  String? _embeddedLyrics(Map<String, dynamic> raw) {
    for (final key in const [
      'yrc',
      'qrc',
      'eslrc',
      'lxlyric',
      'lyric',
      'rawLrc',
      'lrc',
      'lyrics',
    ]) {
      final value = raw[key];
      if (value is String && value.trim().isNotEmpty) return value;
    }
    return null;
  }

  void _clear() {
    _controller.clear();
    _queryToken++;
    setState(() {
      _states.clear();
      _selectedCategory = _SearchCategory.songs;
      _categoryController.index = 0;
    });
  }

  Widget _historyBody({required bool showMiniPlayer}) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      children: [
        ListView(
          controller: _historyController,
          padding: EdgeInsets.fromLTRB(
            20,
            22,
            20,
            MediaQuery.of(context).padding.bottom + (showMiniPlayer ? 104 : 24),
          ),
          children: [
            if (_history.isNotEmpty) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '搜索历史',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _clearHistory,
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: const Text('清空'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // 使用竖直列表展示历史，避免关键词被挤成块状标签。
              for (var index = 0; index < _history.length; index++) ...[
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  minTileHeight: 46,
                  leading: Icon(
                    Icons.history_rounded,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                  title: Text(
                    _history[index],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(
                    tooltip: '删除 ${_history[index]}',
                    icon: const Icon(Icons.close_rounded, size: 19),
                    onPressed: () => _removeHistory(_history[index]),
                  ),
                  onTap: () => _searchFromHistory(_history[index]),
                ),
              ],
              const SizedBox(height: 34),
            ],
            Icon(
              Icons.manage_search_rounded,
              size: 48,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
            ),
            const SizedBox(height: 12),
            Text(
              _history.isEmpty ? '搜索网络音乐' : '继续搜索',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 7),
            Text(
              '输入歌曲、歌手、专辑或歌单名称，结果将按插件分类展示',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
            if (widget.exploreMode) ...[
              const SizedBox(height: 34),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '推荐',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 72),
            ],
          ],
        ),
        ScrollToTopButton(
          controller: _historyController,
          hasMiniPlayer: showMiniPlayer,
        ),
      ],
    );
  }

  Widget _tabBody(
    _SearchSourceTab tab, {
    required bool showMiniPlayer,
    required _SearchCategory category,
  }) {
    final plugin = tab.plugin;
    final scheme = Theme.of(context).colorScheme;
    final state = _stateForTab(tab, category);
    if (!state.searched) {
      return Center(
        child: Text(
          category == _SearchCategory.songs
              ? '输入关键词，从 ${tab.name} 搜索网络音乐'
              : '点击上方“${_categoryLabelForPlugin(category, plugin)}”开始搜索 ${tab.name} 分类结果',
          textAlign: TextAlign.center,
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    if (state.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (state.error != null) {
      return _MessageState(
        icon: Icons.cloud_off_outlined,
        title: '${tab.name} 搜索失败',
        message: state.error!,
        actionLabel: '重试',
        showBilibiliLogin: plugin.id == bilibiliProPluginId,
        onAction: tab.isBuiltInBilibili
            ? () => _retryBilibiliSearch(tab, category)
            : () => _search(_controller.text),
      );
    }
    if (!state.hasResults) {
      return const _MessageState(
        icon: Icons.search_off_rounded,
        title: '没有搜索到结果',
        message: '可以换一个关键词再试，或切换其他插件',
      );
    }
    return _searchResults(tab, category, state, showMiniPlayer);
  }

  Widget _searchResults(
    _SearchSourceTab tab,
    _SearchCategory category,
    _PluginSearchState state,
    bool showMiniPlayer,
  ) {
    final plugin = tab.plugin;
    if (category != _SearchCategory.songs) {
      return _CatalogListView(
        items: state.catalog,
        category: category,
        categoryLabel: _categoryLabelForPlugin(category, plugin),
        showMiniPlayer: showMiniPlayer,
        onTap: (item) => _openCatalogResult(tab, category, item),
        // LX 音源的歌手条目由歌曲聚合而来，coverUrl 是歌曲封面而非歌手
        // 头像，与详情页补查出的头像不一致（用户反馈）。这里对 LX 歌手
        // tab 接入同一套头像补查（resolver 带内存缓存，同名歌手只查一次）；
        // 非 LX 插件的歌手搜索本身就返回真实歌手头像，无需补查。
        resolveAvatar:
            category == _SearchCategory.artists && tab.plugin.isLx
            ? (name) => _artistAvatarResolver.resolve(tab.plugin.id, name)
            : null,
      );
    }
    return SongsListView(
      songs: state.songs,
      showFavoriteButton: true,
      // 顶部 Tab 已显示当前搜索音源，行内不再重复显示音源标签。
      showSourceTag: false,
      // 搜索结果列表不显示右下角浮动按钮组（定位/回顶/回底）。
      showFloatingButtons: false,
      padding: EdgeInsets.only(
        top: 6,
        // 底部留出迷你播放栏的空间（上沿约 safeBottom+84，再留少量余量）。
        bottom:
            MediaQuery.of(context).padding.bottom +
            (ref.read(playerProvider).current != null ? 104 : 12),
      ),
      onPlay: _playNetworkSongs,
    );
  }

  String _categoryLabelForPlugin(
    _SearchCategory category,
    EnabledMusicPlugin? plugin,
  ) {
    switch (category) {
      case _SearchCategory.songs:
        return '歌曲';
      case _SearchCategory.artists:
        return plugin != null && isBilibiliPluginSource(plugin) ? 'UP主' : '歌手';
      case _SearchCategory.albums:
        return '专辑';
      case _SearchCategory.playlists:
        return '歌单';
    }
  }

  Future<void> _playNetworkSongs(List<Song> songs, int index) async {
    final selected = songs[index];
    if (isCurrentSearchSong(ref.read(playerProvider).current, selected)) {
      if (mounted) unawaited(context.push<void>('/player'));
      return;
    }
    // playList 会先同步写入当前歌曲和播放队列，再异步解析插件音源。
    // 因此这里立即打开详情页，让用户直接看到加载、歌词或失败状态。
    final playback = ref.read(libraryProvider.notifier).playList(songs, index);
    if (mounted) unawaited(context.push<void>('/player'));
    await playback;
    if (!mounted) return;
    final error = ref.read(playerProvider).errorMessage;
    // 失效插件的替代音源搜索由全局播放器统一展示顶部提示，避免这里再用
    // “播放失败”覆盖更准确的“无法找到代替音源”说明。
    if (error != null && !error.contains('无法找到代替音源')) {
      XyNotice.show(
        context,
        message: '播放失败：$error',
        type: XyNoticeType.error,
        duration: const Duration(seconds: 5),
        actionLabel: '重试',
        onAction: () => ref.read(playerProvider.notifier).toggle(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pluginsValue = ref.watch(enabledMusicPluginsProvider);
    final plugins = pluginsValue.valueOrNull ?? const <EnabledMusicPlugin>[];
    final kindOverrides =
        ref.watch(pluginKindOverridesProvider).valueOrNull ??
        const <String, String>{};
    // 分类页签顺序：插件管理页拖动排序后写入 pluginKindOrderProvider，
    // 搜索页分栏模式读同一份顺序（缺失/非法时回落内置顺序）。
    final kindOrder = ref.watch(pluginKindOrderProvider).valueOrNull;
    // 分类管理开关（设置 › 布局 › 插件分类管理）：关闭时插件列表不再按
    // 分类重排，直接用插件管理页的拖动顺序。
    final groupByKind = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.pluginKindGroupingEnabled ?? true,
      ),
    );
    // 插件列表按分类顺序重排（可关闭），再一插件一个搜索 Tab。
    final tabs = _buildSearchSourceTabs(
      plugins,
      kindOverrides: kindOverrides,
      kindOrder: kindOrder,
      groupByKind: groupByKind,
    );
    // 分类顺序变化会让同一个插件换到下标记：按插件 id 校准当前选中项。
    if (_selectedPluginId != null) {
      final selected = tabs.indexWhere(
        (tab) => tab.plugin.id == _selectedPluginId,
      );
      if (selected >= 0) _selectedPluginIndex = selected;
    }
    final showingHistory = _controller.text.trim().isEmpty;
    final showMiniPlayer =
        ref.watch(playerProvider.select((state) => state.current != null)) &&
        !widget.embeddedInShell;
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final sidebarOnRight = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.sidebarPosition == SidebarPosition.right,
      ),
    );
    final backgroundSettings = ref.watch(
      settingsProvider.select(
        (value) => (
          path: value.valueOrNull?.customBackgroundPath ?? '',
          blur: value.valueOrNull?.customBackgroundBlur ?? 18.0,
          fade: value.valueOrNull?.customBackgroundFade ?? 0.0,
          fit: value.valueOrNull?.backgroundFitMode ?? BackgroundFitMode.cover,
        ),
      ),
    );
    final scaffold = Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading:
            !widget.showSidebarButton && !widget.embeddedInShell,
        leading: widget.showSidebarButton && !sidebarOnRight
            ? const AppSidebarMenuButton()
            : null,
        title: FrostedSearchField(
          controller: _controller,
          focusNode: _searchFocusNode,
          autofocus: widget.initialQuery.isEmpty,
          hintText: '搜索网络歌曲、歌手、专辑、歌单',
          onChanged: _onChanged,
          onSubmitted: _onSubmitted,
          // 空实现：覆盖框架默认的“收到键盘动作即失焦收起键盘”行为，
          // 由 _onSubmitted 自行决定何时收起键盘。
          onEditingComplete: () {},
          showClearSuffix: true,
          onCleared: _clear,
          padding: EdgeInsets.zero,
        ),
        actions: [
          if (widget.showSidebarButton && sidebarOnRight)
            const AppSidebarMenuButton(),
        ],
        // TabBar 始终挂载（只要插件列表非空），不随输入文本有无变化。
        // 否则输入第一个字符时 AppBar 底部从无到有挂载（高度突增 92px），
        // 输入法组词期间发生布局重排会导致键盘被强制收起，输入被打断。
        // body 仍按是否有文本在历史页/结果页之间切换。
        bottom: tabs.isEmpty
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(92),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TabBar(
                      isScrollable: true,
                      tabAlignment: TabAlignment.start,
                      onTap: (index) {
                        setState(() {
                          _selectedPluginIndex = index;
                          if (index >= 0 && index < tabs.length) {
                            _selectedPluginId = tabs[index].plugin.id;
                          }
                        });
                        _ensureCategorySearch(tabs, pluginIndex: index);
                      },
                      tabs: [for (final tab in tabs) _buildSourceTab(tab)],
                    ),
                    TabBar(
                      controller: _categoryController,
                      onTap: (index) {
                        final category = _SearchCategory.values[index];
                        setState(() {
                          _selectedCategory = category;
                        });
                        // 分类搜索结果按来源 Tab 分别展示，切换分类时预取
                        // 所有 Tab，这样用户左右切换一级 Tab 不会看到
                        // 未加载的空页。
                        for (
                          var tabIndex = 0;
                          tabIndex < tabs.length;
                          tabIndex++
                        ) {
                          _ensureCategorySearch(
                            tabs,
                            pluginIndex: tabIndex,
                            category: category,
                          );
                        }
                      },
                      tabs: [
                        const Tab(text: '歌曲'),
                        Tab(
                          text:
                              tabs.isNotEmpty &&
                                  _selectedPluginIndex >= 0 &&
                                  _selectedPluginIndex < tabs.length &&
                                  isBilibiliPluginSource(
                                    tabs[_selectedPluginIndex].plugin,
                                  )
                              ? 'UP主'
                              : '歌手',
                        ),
                        const Tab(text: '专辑'),
                        const Tab(text: '歌单'),
                      ],
                    ),
                  ],
                ),
              ),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: pluginsValue.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => _MessageState(
                icon: Icons.error_outline,
                title: '插件列表加载失败',
                message: error.toString(),
                actionLabel: '重试',
                onAction: () => ref.invalidate(enabledMusicPluginsProvider),
              ),
              data: (loadedPlugins) {
                if (loadedPlugins.isEmpty) {
                  return const _MessageState(
                    icon: Icons.extension_off_outlined,
                    title: '没有可搜索的插件',
                    message: '请先在插件管理中安装并启用 MF 或 LX 插件',
                  );
                }
                if (showingHistory) {
                  return _historyBody(showMiniPlayer: showMiniPlayer);
                }
                return XyTabBarView(
                  children: [
                    for (final tab in tabs)
                      _tabBody(
                        tab,
                        category: _selectedCategory,
                        showMiniPlayer: showMiniPlayer,
                      ),
                  ],
                );
              },
            ),
          ),
          if (showMiniPlayer)
            Positioned(
              left: 12,
              right: 12,
              bottom: safeBottom + 20,
              child: const MiniPlayerBar(),
            ),
        ],
      ),
    );
    // /search 是根导航上的全屏覆盖路由，Scaffold 本身保持透明让壁纸
    // 贯穿；但转场动画期间下层页面（探索页）仍在绘制，会透过透明的
    // 搜索页形成“两页叠加”。这里为覆盖路由重绘一份不透明的应用
    // 背景（与根背景共享同一张解码图，视觉完全一致），使入场页在
    // 动画期间即可完全遮挡下层页面。
    return DefaultTabController(
      length: tabs.isEmpty ? 1 : tabs.length,
      // 点击搜索框以外的空白处：收起键盘并取消输入框选中态。没有这层
      // 时焦点一直滞留在搜索框，失焦回调迟迟不触发，表现为「输入完点
      // 其他地方搜索框不取消选中、反复触发搜索」。translucent：空白处
      // 的点击由这里接管失焦；按钮/列表项等子节点仍优先响应自身点击。
      child: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        behavior: HitTestBehavior.translucent,
        child: !widget.embeddedInShell
            ? XyAppBackground(
                imagePath: backgroundSettings.path,
                blur: backgroundSettings.blur,
                fade: backgroundSettings.fade,
                fit: backgroundSettings.fit,
                child: scaffold,
              )
            : scaffold,
      ),
    );
  }
}

class _CatalogListView extends StatefulWidget {
  const _CatalogListView({
    required this.items,
    required this.category,
    required this.categoryLabel,
    required this.showMiniPlayer,
    required this.onTap,
    this.resolveAvatar,
  });

  final List<PluginCatalogResult> items;
  final _SearchCategory category;
  final String categoryLabel;
  final bool showMiniPlayer;
  final ValueChanged<PluginCatalogResult> onTap;

  /// 歌手头像补查回调（仅 LX 音源歌手 tab 非空，见构造处的注释）。
  final Future<String> Function(String artistName)? resolveAvatar;

  @override
  State<_CatalogListView> createState() => _CatalogListViewState();
}

class _CatalogListViewState extends State<_CatalogListView> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bottom =
        MediaQuery.of(context).padding.bottom +
        (widget.showMiniPlayer ? 104 : 16);
    final isArtist = widget.category == _SearchCategory.artists;
    final isPlaylist = widget.category == _SearchCategory.playlists;
    return Stack(
      children: [
        ListView.separated(
          controller: _controller,
          padding: EdgeInsets.fromLTRB(16, 8, 16, bottom),
          itemCount: widget.items.length,
          separatorBuilder: (_, _) => const SizedBox(height: 4),
          itemBuilder: (context, index) {
            final item = widget.items[index];
            final cover = item.coverUrl.trim();
            // LX 歌手条目走头像补查：补查完成前显示占位图标，不先闪一张
            // 错误的歌曲封面（resolver 有缓存，重复搜索同一歌手秒回）。
            final resolveArtistAvatar =
                isArtist && widget.resolveAvatar != null;
            final placeholder = Icon(
              isArtist
                  ? Icons.person_outline_rounded
                  : isPlaylist
                  ? Icons.queue_music_rounded
                  : Icons.album_outlined,
              color: scheme.onSurfaceVariant,
              size: 26,
            );
            return ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 4,
              ),
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(isArtist ? 28 : 8),
                child: SizedBox(
                  width: 52,
                  height: 52,
                  child: resolveArtistAvatar
                      ? _ArtistAvatar(
                          artistName: item.title,
                          resolve: widget.resolveAvatar!,
                          scheme: scheme,
                          placeholder: placeholder,
                        )
                      : cover.isEmpty
                      ? ColoredBox(
                          color: scheme.surfaceContainerHighest,
                          child: Center(child: placeholder),
                        )
                      : Image.network(
                          cover,
                          // 网易等音源 CDN 会对 Dart 默认 UA 返回 403，
                          // 必须带上浏览器请求头，否则头像/封面一律占位图。
                          headers: coverImageNetworkHeaders(cover),
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => ColoredBox(
                            color: scheme.surfaceContainerHighest,
                            child: Center(child: placeholder),
                          ),
                        ),
                ),
              ),
              title: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: item.subtitle.trim().isEmpty
                  ? Text(widget.categoryLabel)
                  : Text(
                      item.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => widget.onTap(item),
            );
          },
        ),
        ScrollToTopButton(
          controller: _controller,
          hasMiniPlayer: widget.showMiniPlayer,
        ),
      ],
    );
  }
}

/// LX 歌手条目的补查头像：初始占位，resolve 返回真头像后替换显示。
/// resolver 自带内存缓存，同一（插件, 歌手名）只发起一次查询。
class _ArtistAvatar extends StatefulWidget {
  const _ArtistAvatar({
    required this.artistName,
    required this.resolve,
    required this.scheme,
    required this.placeholder,
  });

  final String artistName;
  final Future<String> Function(String artistName) resolve;
  final ColorScheme scheme;
  final Widget placeholder;

  @override
  State<_ArtistAvatar> createState() => _ArtistAvatarState();
}

class _ArtistAvatarState extends State<_ArtistAvatar> {
  String? _url;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  Future<void> _resolve() async {
    final url = await widget.resolve(widget.artistName);
    if (!mounted || url.isEmpty || url == _url) return;
    setState(() => _url = url);
  }

  @override
  Widget build(BuildContext context) {
    final url = _url;
    if (url == null || url.isEmpty) {
      return ColoredBox(
        color: widget.scheme.surfaceContainerHighest,
        child: Center(child: widget.placeholder),
      );
    }
    return Image.network(
      url,
      // 与列表其它网络封面同口径：CDN 校验 UA，必须带浏览器请求头。
      headers: coverImageNetworkHeaders(url),
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => ColoredBox(
        color: widget.scheme.surfaceContainerHighest,
        child: Center(child: widget.placeholder),
      ),
    );
  }
}

class _MessageState extends StatelessWidget {
  const _MessageState({
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.showBilibiliLogin = false,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool showBilibiliLogin;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 42, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 7),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 16),
              FilledButton.tonal(
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
            if (showBilibiliLogin) const BilibiliLoginHint(),
          ],
        ),
      ),
    );
  }
}
