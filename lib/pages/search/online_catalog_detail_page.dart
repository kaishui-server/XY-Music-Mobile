import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../src/favorites/favorites_provider.dart';
import '../../src/library/library_provider.dart';
import '../../src/navigation/animated_page_route.dart';
import '../../src/player/player_provider.dart';
import '../../src/playlists/playlists_provider.dart';
import '../../src/plugins/artist_avatar_resolver.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/ui/xy_surface.dart';
import '../../src/widgets/bilibili_login_hint.dart';
import '../../src/widgets/batch_action_sheet.dart';
import '../../src/widgets/batch_download.dart';
import '../../src/widgets/batch_source_switch.dart';
import '../../src/widgets/cover_image.dart';
import '../../src/widgets/mini_player_bar.dart';
import '../../src/widgets/song_list_view.dart';
import '../../src/widgets/top_notice.dart';

/// 在线歌单页右上角「更多」菜单项（与音乐库-歌单详情页同款）。
enum _OnlinePlaylistMenuAction {
  batchDownload,
  batchSwitchSource,
  batchSaveToPlaylist,
  batchFavorite,
  refresh,
}

/// 网络歌手、专辑、歌单详情页。
///
/// 分类搜索结果本身只包含摘要信息。页面先立即打开，再在页面内加载歌曲，
/// 避免点击后等待插件接口返回造成明显延迟。
class OnlineCatalogDetailPage extends ConsumerStatefulWidget {
  const OnlineCatalogDetailPage({
    super.key,
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.categoryLabel,
    required this.loadSongs,
    this.resolveCoverUrl,
    this.coverIsFallback = false,
    this.bilibiliArtist,
    this.showBilibiliPostDate = false,
    this.bilibiliCollectionUsesPro = false,
  });

  final String title;
  final String subtitle;
  final String coverUrl;
  final String categoryLabel;
  final Future<List<Song>> Function() loadSongs;

  /// 歌手/UP 主封面缺失时按名补查（平台自带优先、不覆盖；失败回退占位）。
  /// null 表示该分类不补查（专辑/歌单等）。
  final Future<String> Function(String name)? resolveCoverUrl;

  /// 初始封面是否只是兜底图（而非真实歌手头像）。洛雪音源的歌手条目由
  /// 歌曲聚合而来，coverUrl 是歌曲/专辑封面；此时封面必须参与补查，且
  /// 补查到的真头像要覆盖它（「平台头像优先、补查只补缺」的原则只适用
  /// 于真实平台头像，见 _resolveCover 内注释。用户反馈详情页一直显示
  /// 专辑封面的根因就是把兜底图当成了平台头像）。
  final bool coverIsFallback;
  final bool showBilibiliPostDate;
  final bool bilibiliCollectionUsesPro;
  final ({EnabledMusicPlugin plugin, PluginCatalogResult artist})?
  bilibiliArtist;

  @override
  ConsumerState<OnlineCatalogDetailPage> createState() =>
      _OnlineCatalogDetailPageState();
}

class _OnlineCatalogDetailPageState
    extends ConsumerState<OnlineCatalogDetailPage> {
  static const _pageSize = 30;

  List<Song> _songs = const [];
  Object? _error;
  bool _loading = true;
  var _visibleSongCount = _pageSize;
  final ScrollController _songsController = ScrollController();

  /// 当前展示封面：平台值优先，缺失时由补查结果补齐。
  late String _coverUrl;
  BilibiliArtistProfile? _bilibiliProfile;
  BilibiliArtistPublicStats? _bilibiliPublicStats;
  List<BilibiliCollection> _collections = const [];
  String? _collectionsError;
  bool _searchingPosts = false;
  String _postQuery = '';

  // 批量换源进度（右上角「更多」菜单触发）。
  bool _switchingSource = false;
  int _switchingDone = 0;
  int _switchingTotal = 0;

  @override
  void initState() {
    super.initState();
    _coverUrl = widget.coverUrl;
    _loadSongs();
    // 跟随页面自身加载流程：只在这一页首次打开时补查一次，重建/翻页
    // 不重复请求；解析器侧还有缓存与并发去重。
    final bilibili = widget.bilibiliArtist;
    if (bilibili == null) {
      unawaited(_resolveCover());
    } else {
      unawaited(_loadBilibiliPublicStats());
      unawaited(_loadBilibiliProfile());
      unawaited(_loadBilibiliCollections());
    }
  }

  Future<void> _loadBilibiliPublicStats() async {
    final runtime = ref.read(pluginRuntimeProvider);
    try {
      final mid = await runtime.resolveBilibiliArtistMid(
        widget.bilibiliArtist!.artist,
      );
      final stats = await runtime.getBilibiliArtistPublicStats(mid);
      if (!mounted) return;
      setState(() {
        _bilibiliPublicStats = stats;
        if (stats.avatar.isNotEmpty) _coverUrl = stats.avatar;
      });
    } catch (_) {
      // 保留进入详情页时已有的头像和粉丝数据。
    }
  }

  Future<void> _loadBilibiliProfile() async {
    final runtime = ref.read(pluginRuntimeProvider);
    final artist = widget.bilibiliArtist!;
    try {
      final profile = await runtime.getBilibiliArtistProfile(
        artist.plugin,
        artist.artist,
      );
      if (mounted) setState(() => _bilibiliProfile = profile);
    } catch (_) {
      // 资料接口失败时沿用插件搜索返回的昵称和简介。
    }
  }

  Future<void> _loadBilibiliCollections() async {
    final runtime = ref.read(pluginRuntimeProvider);
    try {
      final artist = widget.bilibiliArtist!;
      final collections = await runtime.getBilibiliArtistCollections(
        artist.plugin,
        artist.artist,
      );
      if (mounted) {
        setState(() {
          _collections = collections;
          _collectionsError = null;
        });
      }
    } catch (error) {
      if (!mounted) return;
      final detail = error.toString().replaceFirst('Exception: ', '');
      setState(() {
        _collectionsError = detail.contains('未提供')
            ? '当前插件不支持合集和系列，请更新哔哩哔哩Pro'
            : '合集和系列加载失败';
      });
    }
  }

  Future<void> _openBilibiliCollection(BilibiliCollection collection) async {
    final runtime = ref.read(pluginRuntimeProvider);
    final artist = widget.bilibiliArtist!;
    final plugin = artist.plugin;
    await Navigator.of(context).push<void>(
      XyAnimatedPageRoute<void>(
        builder: (_) => OnlineCatalogDetailPage(
          title: collection.title,
          subtitle: collection.description,
          coverUrl: collection.cover,
          categoryLabel: '歌单',
          showBilibiliPostDate: true,
          bilibiliCollectionUsesPro: plugin.id == bilibiliProPluginId,
          loadSongs: () async {
            final songs = await runtime.getBilibiliCollectionSongs(
              plugin,
              artist.artist,
              collection,
            );
            return [
              for (final song in songs)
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

  Widget _buildBilibiliHero() {
    final profile = _bilibiliProfile;
    final raw = widget.bilibiliArtist!.artist.rawData;
    final followers =
        _bilibiliPublicStats?.followers ??
        int.tryParse('${raw['fans'] ?? raw['follower']}');
    final followerCount = followers == null
        ? '—'
        : followers > 9999
        ? '${(followers / 10000).toStringAsFixed(1)}w'
        : '$followers';
    final posts = !_loading && _error == null
        ? _songs.length
        : profile?.posts ?? (raw['worksNum'] ?? raw['videos']);
    final bio =
        profile?.bio ??
        (raw['description'] ?? raw['sign'] ?? raw['usign'] ?? '').toString();
    final name = profile?.name ?? '';
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 20, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 120,
            child: Column(
              children: [
                _CatalogCover(
                  coverUrl: _coverUrl,
                  isArtist: true,
                  isPlaylist: false,
                  size: 72,
                ),
                const SizedBox(height: 6),
                Text(
                  name.isEmpty ? widget.title : name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.normal,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              children: [
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 28,
                  runSpacing: 8,
                  children: [
                    _BilibiliStat(value: followerCount, label: '粉丝'),
                    _BilibiliStat(value: '${posts ?? '—'}', label: '作品'),
                  ],
                ),
                const SizedBox(height: 16),
                _BilibiliBio(text: bio.trim().isEmpty ? '暂无简介' : bio.trim()),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBilibiliCollections(
    List<BilibiliCollection> collections,
    bool current,
  ) {
    return ListView.builder(
      primary: true,
      padding: EdgeInsets.only(
        bottom: MediaQuery.paddingOf(context).bottom + (current ? 100 : 16),
      ),
      itemCount: collections.length,
      itemBuilder: (context, index) {
        final collection = collections[index];
        return ListTile(
          leading: _CatalogCover(
            coverUrl: collection.cover,
            isArtist: false,
            isPlaylist: true,
            size: 48,
          ),
          title: Text(
            collection.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: collection.count == null
              ? null
              : Text('${collection.count} 个作品'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => unawaited(_openBilibiliCollection(collection)),
        );
      },
    );
  }

  /// 歌手页封面补查：只补缺、不覆盖。
  ///
  /// 平台已带头像时不发请求；缺失时按名补查，失败/无结果保持原占位。
  Future<void> _resolveCover() async {
    final resolve = widget.resolveCoverUrl;
    if (resolve == null) return;
    final name = widget.title.trim();
    // coverIsFallback（洛雪兜底歌曲封面）不视作平台头像：参与补查，且
    // 补查结果优先于它。补查失败时 effectiveArtistAvatar 返回空串，
    // 保持兜底封面展示，视觉不变。
    final platformAvatar = widget.coverIsFallback ? '' : widget.coverUrl;
    final entries = [(name: name, avatar: platformAvatar)];
    if (missingArtistAvatarNames(entries).isEmpty) return;
    final resolved = await resolveMissingArtistAvatars(entries, resolve);
    if (!mounted) return;
    final cover = effectiveArtistAvatar(platformAvatar, resolved[name]);
    if (cover.isEmpty || cover == _coverUrl) return;
    setState(() => _coverUrl = cover);
  }

  Future<void> _loadSongs() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final songs = await widget.loadSongs();
      if (!mounted) return;
      setState(() {
        _songs = songs;
        _visibleSongCount = _pageSize;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _songsController.dispose();
    super.dispose();
  }

  void _showMoreSongs() {
    if (!mounted || _visibleSongCount >= _songs.length) return;
    setState(() {
      _visibleSongCount = (_visibleSongCount + _pageSize).clamp(
        0,
        _songs.length,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isPlaylist = widget.categoryLabel == '歌单';
    final isBilibili = widget.bilibiliArtist != null;
    final usesBilibiliPro =
        widget.bilibiliCollectionUsesPro ||
        widget.bilibiliArtist?.plugin.id == bilibiliProPluginId;
    final seasons = _collections.where((item) => !item.isSeries).toList();
    final series = _collections.where((item) => item.isSeries).toList();
    final tabCount = 1 + (seasons.isEmpty ? 0 : 1) + (series.isEmpty ? 0 : 1);
    final matches = _postQuery.isEmpty
        ? _songs
        : _songs
              .where((song) => song.title.toLowerCase().contains(_postQuery))
              .toList();
    final current = ref.watch(
      playerProvider.select((state) => state.current != null),
    );
    Widget buildPosts(ScrollController controller) => _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
        ? _LoadError(
            message: _error.toString().replaceFirst('Exception: ', ''),
            onRetry: _loadSongs,
            showBilibiliLogin: usesBilibiliPro,
          )
        : matches.isEmpty
        ? Center(
            child: Text(
              isBilibili
                  ? (_postQuery.isEmpty ? '暂无投稿' : '没有匹配的作品')
                  : '未找到“${widget.title}”的歌曲',
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          )
        : SongsListView(
            songs: matches.take(_visibleSongCount).toList(),
            controller: controller,
            showFloatingButtons: !isBilibili,
            showFavoriteButton: true,
            showBilibiliPostDate: isBilibili || widget.showBilibiliPostDate,
            // 本页自绘迷你播放栏（未注入遮挡高度），浮动按钮组
            // 需自行避让播放栏。
            ownMiniPlayerBar: true,
            padding: EdgeInsets.only(
              top: 6,
              // 底部留出迷你播放栏与浮动按钮组的空间。
              bottom:
                  MediaQuery.of(context).padding.bottom + (current ? 148 : 16),
            ),
            footer: _visibleSongCount < matches.length
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
                    child: TextButton(
                      onPressed: _showMoreSongs,
                      child: const Text('继续显示'),
                    ),
                  )
                : const SizedBox(height: 8),
            onPlay: (list, index) =>
                ref.read(libraryProvider.notifier).playList(list, index),
          );
    final page = Scaffold(
      appBar: AppBar(
        // 歌单名称已由顶部信息卡展示，顶栏不再重复；换源时临时显示进度。
        title: _searchingPosts
            ? TextField(
                autofocus: true,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(hintText: '搜索投稿作品'),
                onChanged: (query) => setState(() {
                  _postQuery = query.trim().toLowerCase();
                  _visibleSongCount = _pageSize;
                }),
              )
            : Text(
                isPlaylist
                    ? (_switchingSource
                          ? '换源中 $_switchingDone/$_switchingTotal'
                          : '')
                    : widget.categoryLabel,
              ),
        // 歌单页复用音乐库-歌单详情页的「更多」菜单。
        actions: isPlaylist
            ? [
                PopupMenuButton<_OnlinePlaylistMenuAction>(
                  tooltip: '更多',
                  icon: const Icon(Icons.more_vert_rounded),
                  onSelected: _onMenuAction,
                  itemBuilder: (context) => const [
                    PopupMenuItem(
                      value: _OnlinePlaylistMenuAction.batchDownload,
                      child: Text('批量下载'),
                    ),
                    PopupMenuItem(
                      value: _OnlinePlaylistMenuAction.batchSwitchSource,
                      child: Text('批量换源'),
                    ),
                    PopupMenuItem(
                      value: _OnlinePlaylistMenuAction.batchSaveToPlaylist,
                      child: Text('批量保存到歌单'),
                    ),
                    PopupMenuItem(
                      value: _OnlinePlaylistMenuAction.batchFavorite,
                      child: Text('批量收藏'),
                    ),
                    PopupMenuItem(
                      value: _OnlinePlaylistMenuAction.refresh,
                      child: Text('刷新'),
                    ),
                  ],
                ),
              ]
            : isBilibili
            ? [
                Builder(
                  builder: (context) => IconButton(
                    tooltip: _searchingPosts ? '关闭搜索' : '搜索作品',
                    icon: Icon(
                      _searchingPosts
                          ? Icons.close_rounded
                          : Icons.search_rounded,
                    ),
                    onPressed: () {
                      if (!_searchingPosts) {
                        DefaultTabController.of(context).animateTo(0);
                      }
                      setState(() {
                        _searchingPosts = !_searchingPosts;
                        _postQuery = '';
                        _visibleSongCount = _pageSize;
                      });
                    },
                  ),
                ),
                IconButton(
                  tooltip: '添加到歌单',
                  icon: const Icon(Icons.playlist_add_rounded),
                  onPressed: _loading || _error != null || _songs.isEmpty
                      ? null
                      : _showAddToPlaylist,
                ),
              ]
            : null,
      ),
      body: Stack(
        children: [
          if (isBilibili)
            NestedScrollView(
              headerSliverBuilder: (context, _) => [
                SliverToBoxAdapter(child: _buildBilibiliHero()),
              ],
              body: Column(
                children: [
                  Material(
                    color:
                        xyTranslucentCardColor(context) ?? Colors.transparent,
                    child: Row(
                      children: [
                        Expanded(
                          child: TabBar(
                            tabs: [
                              const Tab(text: '投稿'),
                              if (seasons.isNotEmpty) const Tab(text: '合集'),
                              if (series.isNotEmpty) const Tab(text: '系列'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_collectionsError case final message?)
                    TextButton.icon(
                      onPressed: () {
                        setState(() => _collectionsError = null);
                        unawaited(_loadBilibiliProfile());
                        unawaited(_loadBilibiliCollections());
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(message),
                    ),
                  if (_collectionsError != null &&
                      _error == null &&
                      usesBilibiliPro)
                    const BilibiliLoginHint(),
                  Expanded(
                    child: TabBarView(
                      children: [
                        Builder(
                          builder: (context) {
                            final child = buildPosts(
                              PrimaryScrollController.of(context),
                            );
                            if (child is SongsListView) return child;
                            return CustomScrollView(
                              primary: true,
                              slivers: [
                                SliverFillRemaining(
                                  hasScrollBody: false,
                                  child: child,
                                ),
                              ],
                            );
                          },
                        ),
                        if (seasons.isNotEmpty)
                          _buildBilibiliCollections(seasons, current),
                        if (series.isNotEmpty)
                          _buildBilibiliCollections(series, current),
                      ],
                    ),
                  ),
                ],
              ),
            )
          else
            Column(
              children: [
                isPlaylist
                    ? _OnlinePlaylistHero(
                        title: widget.title,
                        subtitle: widget.subtitle,
                        coverUrl: _coverUrl,
                        songCount: _songs.length,
                        loading: _loading,
                        onPlayAll: _loading || _songs.isEmpty
                            ? null
                            : () => ref
                                  .read(libraryProvider.notifier)
                                  .playAll(_songs),
                        onAddToPlaylist: _loading || _songs.isEmpty
                            ? null
                            : _showAddToPlaylist,
                      )
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            _CatalogCover(
                              coverUrl: _coverUrl,
                              isArtist:
                                  widget.categoryLabel == '歌手' ||
                                  widget.categoryLabel == 'UP主',
                              isPlaylist: false,
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .headlineSmall
                                        ?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                  const SizedBox(height: 7),
                                  Text(
                                    widget.subtitle.trim().isEmpty
                                        ? '网络${widget.categoryLabel}'
                                        : widget.subtitle,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    _loading
                                        ? '正在加载歌曲…'
                                        : '${_songs.length} 首歌曲',
                                    style: TextStyle(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  FilledButton.tonalIcon(
                                    onPressed: _loading || _songs.isEmpty
                                        ? null
                                        : _showAddToPlaylist,
                                    icon: const Icon(
                                      Icons.playlist_add_rounded,
                                    ),
                                    label: const Text('添加到歌单'),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                const Divider(height: 1),
                Expanded(child: buildPosts(_songsController)),
              ],
            ),
          if (current)
            Positioned(
              left: 12,
              right: 12,
              bottom: MediaQuery.paddingOf(context).bottom + 20,
              child: const MiniPlayerBar(),
            ),
        ],
      ),
    );
    return isBilibili
        ? DefaultTabController(length: tabCount, child: page)
        : page;
  }

  Future<void> _showAddToPlaylist() async {
    if (_songs.isEmpty || !mounted) return;
    final target = await showModalBottomSheet<String>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (dialogContext) {
        final playlists = ref.read(playlistsProvider);
        final colors = Theme.of(dialogContext).colorScheme;
        return SizedBox(
          height: MediaQuery.sizeOf(dialogContext).height * .68,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(22, 0, 22, 4),
                child: Text(
                  '添加到歌单',
                  style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 0, 22, 14),
                child: Text(
                  '${_songs.length} 首歌曲 · 选择一个目标歌单',
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: CircleAvatar(
                  backgroundColor: colors.primaryContainer,
                  child: Icon(Icons.add_rounded, color: colors.primary),
                ),
                title: const Text('新建歌单'),
                subtitle: const Text('创建后自动添加这些歌曲'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.pop(dialogContext, '__new__'),
              ),
              const Divider(height: 1),
              Expanded(
                child: playlists.isEmpty
                    ? Center(
                        child: Text(
                          '还没有其他歌单，请先新建一个',
                          style: TextStyle(color: colors.onSurfaceVariant),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 16),
                        itemCount: playlists.length,
                        itemBuilder: (context, index) {
                          final playlist = playlists[index];
                          final firstPath = playlist.songPaths.isEmpty
                              ? playlist.id
                              : playlist.songPaths.first;
                          return ListTile(
                            leading: _PlaylistCoverImage(
                              songPath: firstPath,
                              imageUrl: playlist.effectiveCoverUrl,
                            ),
                            title: Text(
                              playlist.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text('${playlist.songPaths.length} 首歌曲'),
                            trailing: const Icon(
                              Icons.add_circle_outline_rounded,
                            ),
                            onTap: () =>
                                Navigator.pop(dialogContext, playlist.id),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
    if (!mounted || target == null) return;
    final notifier = ref.read(playlistsProvider.notifier);
    if (target == '__new__') {
      final name = await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          final controller = TextEditingController();
          return AlertDialog(
            title: const Text('新建歌单'),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(hintText: '输入歌单名称'),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, controller.text),
                child: const Text('创建'),
              ),
            ],
          );
        },
      );
      if (!mounted || name == null || name.trim().isEmpty) return;
      await notifier.create(name.trim(), songs: _songs);
    } else {
      await notifier.mergeImportedSongs(target, _songs);
    }
    if (mounted) {
      XyNotice.show(context, message: '已添加到歌单', type: XyNoticeType.success);
    }
  }

  /// 右上角「更多」菜单：批量下载 / 批量换源 / 批量保存到歌单 / 批量收藏 /
  /// 刷新（与音乐库-歌单详情页同款）。
  Future<void> _onMenuAction(_OnlinePlaylistMenuAction action) async {
    if (action != _OnlinePlaylistMenuAction.refresh && _songs.isEmpty) {
      XyNotice.show(
        context,
        message: '暂无可操作的歌曲',
        type: XyNoticeType.warning,
        compact: true,
      );
      return;
    }
    switch (action) {
      case _OnlinePlaylistMenuAction.batchDownload:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.download,
          songs: _songs,
          onDownload: (selected, quality) => runBatchDownload(
            context,
            ref,
            songs: selected,
            qualityOverride: quality,
          ),
        );
      case _OnlinePlaylistMenuAction.batchSwitchSource:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.switchSource,
          songs: _songs,
          onSwitchSource: (selected, plugin, lxSource) =>
              _switchSourceFor(selected, plugin, lxSource),
        );
      case _OnlinePlaylistMenuAction.batchSaveToPlaylist:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.saveToPlaylist,
          songs: _songs,
          onSaveToPlaylist: (selected, playlistId) =>
              _saveToPlaylist(selected, playlistId),
        );
      case _OnlinePlaylistMenuAction.batchFavorite:
        await showBatchActionSheet(
          context,
          kind: BatchActionKind.favorite,
          songs: _songs,
          onFavorite: _favoriteSongs,
        );
      case _OnlinePlaylistMenuAction.refresh:
        await _loadSongs();
        if (mounted) {
          XyNotice.show(
            context,
            message: '已刷新',
            type: XyNoticeType.success,
            compact: true,
          );
        }
    }
  }

  /// 批量收藏：把所选歌曲添加到收藏，已在收藏中的自动跳过。
  Future<void> _favoriteSongs(List<Song> selected) async {
    if (selected.isEmpty) return;
    final added = await ref
        .read(favoritesProvider.notifier)
        .addAll(selected.map(FavoriteSongSnapshot.fromSong));
    if (!mounted) return;
    final message = added > 0 ? '已收藏 $added 首歌曲' : '所选歌曲均已在收藏中';
    XyNotice.show(
      context,
      message: message,
      type: added > 0 ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  /// 批量保存到歌单：把所选歌曲加入目标歌单，已存在的自动跳过。
  Future<void> _saveToPlaylist(List<Song> selected, String playlistId) async {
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

  /// 批量换源：后台逐首搜索同名歌曲，原位替换本页歌曲（在线歌单不落库，
  /// 直接更新内存列表）。用户可继续听歌或切换到其他页面，无需前台等待。
  Future<void> _switchSourceFor(
    List<Song> selected,
    EnabledMusicPlugin plugin,
    String? lxSource,
  ) async {
    if (selected.isEmpty || _switchingSource) return;
    setState(() {
      _switchingSource = true;
      _switchingDone = 0;
      _switchingTotal = selected.length;
    });
    // 不 await：换源在后台进行，页面销毁后仍会继续。
    unawaited(
      runBatchSwitchSource(
        context,
        ref,
        songs: selected,
        plugin: plugin,
        lxSource: lxSource,
        replace: (original, replacement) async {
          if (!mounted) return;
          setState(() {
            _songs = [
              for (final song in _songs)
                song.path == original.path ? replacement : song,
            ];
          });
        },
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _switchingDone = done;
              _switchingTotal = total;
            });
          }
        },
        onFinished: () {
          if (mounted) setState(() => _switchingSource = false);
        },
      ),
    );
  }
}

class _LoadError extends StatelessWidget {
  const _LoadError({
    required this.message,
    required this.onRetry,
    required this.showBilibiliLogin,
  });

  final String message;
  final VoidCallback onRetry;
  final bool showBilibiliLogin;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('加载失败：$message', textAlign: TextAlign.center),
            const SizedBox(height: 10),
            OutlinedButton(onPressed: onRetry, child: const Text('重试')),
            if (showBilibiliLogin) const BilibiliLoginHint(),
          ],
        ),
      ),
    );
  }
}

class _BilibiliStat extends StatelessWidget {
  const _BilibiliStat({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _BilibiliBio extends StatelessWidget {
  const _BilibiliBio({required this.text});

  static const _maxLines = 3;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final more = TextSpan(
      text: '查看更多',
      style: TextStyle(color: theme.colorScheme.primary),
    );
    TextSpan preview(String prefix) =>
        TextSpan(text: '$prefix...', style: style, children: [more]);

    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: _maxLines,
        );
        bool fits(TextSpan span) {
          painter.text = span;
          painter.layout(maxWidth: constraints.maxWidth);
          return !painter.didExceedMaxLines;
        }

        try {
          if (fits(TextSpan(text: text, style: style))) {
            return Text(text, style: style, textAlign: TextAlign.center);
          }
          final characters = text.characters.toList();
          var low = 0;
          var high = characters.length;
          while (low < high) {
            final mid = (low + high + 1) ~/ 2;
            final prefix = characters.take(mid).join().trimRight();
            if (fits(preview(prefix))) {
              low = mid;
            } else {
              high = mid - 1;
            }
          }
          final span = preview(characters.take(low).join().trimRight());
          return InkWell(
            onTap: () => showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('作者简介'),
                content: SingleChildScrollView(child: SelectableText(text)),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
            child: Text.rich(
              span,
              textAlign: TextAlign.center,
              maxLines: _maxLines,
              overflow: TextOverflow.ellipsis,
            ),
          );
        } finally {
          painter.dispose();
        }
      },
    );
  }
}

class _CatalogCover extends StatelessWidget {
  const _CatalogCover({
    required this.coverUrl,
    required this.isArtist,
    required this.isPlaylist,
    this.size = 92,
  });

  final String coverUrl;
  final bool isArtist;
  final bool isPlaylist;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = isArtist ? size / 2 : 12.0;
    final icon = isArtist
        ? Icons.person_outline_rounded
        : isPlaylist
        ? Icons.queue_music_rounded
        : Icons.album_outlined;
    // 占位头像与 CoverImage 的加载占位保持一致，补查到头像后原地淡入，
    // 不出现布局跳动或额外闪烁。
    final placeholder = ColoredBox(
      color: scheme.surfaceContainerHighest,
      child: Icon(icon, size: 38, color: scheme.onSurfaceVariant),
    );
    final url = coverUrl.trim();
    if (url.isEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox(width: size, height: size, child: placeholder),
      );
    }
    return CoverImage(
      songPath: '',
      imageUrl: url,
      width: size,
      height: size,
      radius: radius,
      icon: icon,
      placeholder: placeholder,
    );
  }
}

class _OnlinePlaylistHero extends StatelessWidget {
  const _OnlinePlaylistHero({
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.songCount,
    required this.loading,
    required this.onPlayAll,
    required this.onAddToPlaylist,
  });

  final String title;
  final String subtitle;
  final String coverUrl;
  final int songCount;
  final bool loading;
  final VoidCallback? onPlayAll;
  final VoidCallback? onAddToPlaylist;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CatalogCover(
            coverUrl: coverUrl,
            isArtist: false,
            isPlaylist: true,
            size: 124,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '${subtitle.trim().isEmpty ? '网络歌单' : subtitle} · '
                  '${loading ? '正在加载' : '$songCount 首歌曲'}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: onPlayAll,
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: const Text('播放全部'),
                    ),
                    IconButton(
                      tooltip: '添加到歌单',
                      onPressed: onAddToPlaylist,
                      icon: const Icon(Icons.playlist_add_rounded),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PlaylistCoverImage extends StatelessWidget {
  const _PlaylistCoverImage({required this.songPath, required this.imageUrl});

  final String songPath;
  final String? imageUrl;

  @override
  Widget build(BuildContext context) {
    return CoverImage(
      songPath: songPath,
      imageUrl: imageUrl,
      width: 46,
      height: 46,
      radius: 12,
      icon: Icons.queue_music_rounded,
    );
  }
}
