import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/settings.dart';
import '../favorites/favorites_provider.dart';
import '../library/library_provider.dart';
import '../library/online_cover_overrides.dart';
import '../logging/error_context.dart';
import '../navigation/shell.dart';
import '../player/player_provider.dart';
import '../../pages/library/online_cover_edit_page.dart';
import '../../pages/library/song_edit_page.dart';
import '../playlists/playlist_picker_sheet.dart';
import '../playlists/playlists_provider.dart';
import '../plugins/plugin_runtime.dart';
import '../recognize/recognize_source.dart';
import '../ui/xy_surface.dart';
import 'batch_download.dart';
import 'cover_image.dart';
import 'source_switch.dart';
import 'top_notice.dart';

/// 通用歌曲列表：手机端以 56dp 以上触控行展示，点击播放、长按或右侧
/// 更多按钮打开桌面端右键菜单对应的底部操作面板。
class SongsListView extends ConsumerStatefulWidget {
  final List<Song> songs;
  final Future<void> Function(List<Song> songs, int index)? onPlay;
  final bool showFavoriteButton;
  final bool selectionMode;
  final bool Function(Song song)? isSelected;
  final ValueChanged<Song>? onToggleSelection;
  final ScrollController? controller;
  final bool showBilibiliPostDate;
  final Widget? footer;

  /// 开启后列表支持拖拽排序（行首出现手柄）。回调语义与
  /// ReorderableListView.onReorderItem 一致：newIndex 已按移除
  /// oldIndex 项后的目标位置给出，无需手动减一。传 null 表示当前
  /// 场景不允许拖拽（如搜索过滤中）。
  final void Function(int oldIndex, int newIndex)? onReorder;

  /// 每首歌的“更多”面板里额外注入的操作标题（如最近播放页的
  /// “从最近播放删除”）。回调执行删除，组件负责刷新。
  final Future<void> Function(Song song)? onRemoveAction;

  /// 注入操作显示的菜单标题。
  final String? removeActionLabel;

  /// 列表内边距。全屏页可留出底部安全区，嵌在 shell 内的页面可避让底栏。
  final EdgeInsetsGeometry? padding;

  /// 是否显示右下角浮动按钮组（回到顶部/回到底部/定位正在播放）。
  /// 搜索结果等场景可关闭。
  final bool showFloatingButtons;

  /// 页面是否自绘迷你播放栏（如搜索结果详情页）。Shell 内页面无需
  /// 传值：底栏+迷你播放栏的遮挡高度已注入 MediaQuery.padding.bottom，
  /// 浮动按钮组直接贴其上沿即可；自绘播放栏的页面传 true，按钮组
  /// 额外叠加播放栏高度避让。
  final bool ownMiniPlayerBar;

  /// 是否在每行的时长上方显示来源音源标签。搜索页已在顶部 Tab 显示
  /// 当前音源，行内重复显示冗余，传 false 隐藏。
  final bool showSourceTag;
  const SongsListView({
    super.key,
    required this.songs,
    this.onPlay,
    this.padding,
    this.showFavoriteButton = false,
    this.selectionMode = false,
    this.isSelected,
    this.onToggleSelection,
    this.controller,
    this.showBilibiliPostDate = false,
    this.footer,
    this.onReorder,
    this.onRemoveAction,
    this.removeActionLabel,
    this.showFloatingButtons = true,
    this.ownMiniPlayerBar = false,
    this.showSourceTag = true,
  });

  @override
  ConsumerState<SongsListView> createState() => _SongsListViewState();
}

class _SongsListViewState extends ConsumerState<SongsListView> {
  ScrollController? _internalController;

  /// 定位正在播放歌曲后的短暂高亮行（歌曲路径），超时自动清除。
  String? _highlightPath;
  Timer? _highlightTimer;

  /// 行高按首行实测修正：行内有 48dp 的 IconButton，实际高度可能
  /// 大于估算值（44 + 7×2 + 3×2 = 64）。写死会让定位滚动位置随
  /// 行数累积偏差，越靠下的歌曲偏得越多。
  double _rowExtent = 64;

  /// 首行测量 Key：布局完成后读取真实行高修正 _rowExtent。
  final GlobalKey _firstRowKey = GlobalKey();

  ScrollController get _controller =>
      widget.controller ?? (_internalController ??= ScrollController());

  @override
  void didUpdateWidget(covariant SongsListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _internalController?.dispose();
      _internalController = null;
    }
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    _internalController?.dispose();
    super.dispose();
  }

  /// 定位到正在播放的歌曲：滚动到对应行并短暂高亮。定位按钮的
  /// 显隐由 _FloatingListButtons 根据滚动位置自动维护（接近即隐藏）。
  void _locatePlaying() {
    final path = ref.read(playerProvider).current?.path;
    final index = path == null
        ? -1
        : widget.songs.indexWhere((s) => s.path == path);
    if (index < 0) {
      XyNotice.show(
        context,
        message: '正在播放的歌曲不在此列表中',
        duration: const Duration(seconds: 2),
      );
      return;
    }
    if (!_controller.hasClients) return;
    final target = (index * _rowExtent)
        .clamp(0.0, _controller.position.maxScrollExtent)
        .toDouble();
    _controller.animateTo(
      target,
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
    );
    setState(() => _highlightPath = path);
    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _highlightPath = null);
    });
  }

  /// 布局完成后用首行真实高度修正行高估算值，保证定位滚动准确。
  void _measureFirstRow() {
    if (!mounted) return;
    final size = _firstRowKey.currentContext?.size;
    if (size == null || size.height <= 0) return;
    if ((size.height - _rowExtent).abs() > 0.5) {
      setState(() => _rowExtent = size.height);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.songs.isEmpty) {
      return const Center(child: Text('暂无歌曲'));
    }
    final favorites = ref.watch(favoritesProvider);
    // 插件歌曲在副标题中显示来源插件名（如歌单中的网络音源歌曲）。
    final lxPlugins = ref.watch(enabledMusicPluginsProvider).valueOrNull ??
        const <EnabledMusicPlugin>[];
    final pluginNames = <String, String>{
      for (final plugin in lxPlugins) plugin.id: plugin.name,
    };
    final hasCurrentSong = ref.watch(
      playerProvider.select((state) => state.current != null),
    );
    // “歌单歌曲加载封面”设置：关闭后列表中的网络歌曲不逐首下载封面。
    final loadNetworkCovers = ref.watch(
      settingsProvider.select(
        (state) => state.valueOrNull?.showPlaylistSongCovers ?? true,
      ),
    );
    final playingPath = ref.watch(
      playerProvider.select((state) => state.current?.path),
    );
    // 播放歌曲在列表中时给出目标行位置，定位按钮据此判断远近。
    int playingIndex = -1;
    if (playingPath != null) {
      playingIndex = widget.songs.indexWhere((s) => s.path == playingPath);
    }
    final playingTarget = playingIndex < 0 ? null : playingIndex * _rowExtent;
    // 布局完成后测量首行真实高度，修正定位滚动的行高估算。
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureFirstRow());
    // 列表类型固定为 ReorderableListView（滚动视图不随编辑态切换）：
    // 退出拖拽编辑时 onReorder 变 null，若在此切换 ListView 类型，
    // Element 子树重建会把滚动位置归零——即「自定义排序点击完成后
    // 列表自动滚回顶部」。非编辑态传 no-op 回调并关闭默认拖拽手柄，
    // 交互与普通 ListView 完全一致（长按菜单不受影响）。
    return Stack(
      children: [
        ReorderableListView.builder(
          buildDefaultDragHandles: false,
          scrollController: _controller,
          padding: widget.padding as EdgeInsets?,
          itemCount: widget.songs.length + (widget.footer == null ? 0 : 1),
          onReorderItem: widget.onReorder ?? (_, _) {},
          itemBuilder: (context, i) => _buildRow(
            context,
            i,
            favorites: favorites,
            pluginNames: pluginNames,
            lxPlugins: lxPlugins,
            playingPath: playingPath,
            dragIndex: i < widget.songs.length &&
                    widget.onReorder != null &&
                    !widget.selectionMode
                ? i
                : -1,
            loadNetworkCover: loadNetworkCovers,
          ),
        ),
        if (widget.showFloatingButtons)
          _FloatingListButtons(
            controller: _controller,
            hasMiniPlayer: hasCurrentSong,
            ownMiniPlayerBar: widget.ownMiniPlayerBar,
            playingTarget: playingTarget,
            onLocatePlaying: _locatePlaying,
          ),
      ],
    );
  }

  /// 构建第 i 行（i == songs.length 时为 footer）。dragIndex >= 0 时
  /// 行首显示拖拽手柄；footer 行传 -1 不显示手柄。
  Widget _buildRow(
    BuildContext context,
    int i, {
    required Set<String> favorites,
    required Map<String, String> pluginNames,
    required List<EnabledMusicPlugin> lxPlugins,
    required String? playingPath,
    required int dragIndex,
    required bool loadNetworkCover,
  }) {
    if (i == widget.songs.length) {
      return KeyedSubtree(
        key: const ValueKey('songs-footer'),
        child: widget.footer!,
      );
    }
    final s = widget.songs[i];
    final isFavorite = favorites.contains(s.path);
    final favoriteButton = IconButton(
      tooltip: isFavorite ? '取消收藏' : '收藏',
      icon: Icon(
        isFavorite ? Icons.favorite : Icons.favorite_border,
        size: 21,
        color: const Color(0xFFEC4141),
      ),
      onPressed: () => _toggleFavorite(context, ref, s),
    );
    final showFavorite = !widget.selectionMode && widget.showFavoriteButton;
    final highlighted = _highlightPath == s.path;
    // 正在播放的歌曲歌名以主题色显示，便于在各歌单中快速辨认。
    final isPlaying = playingPath != null && playingPath == s.path;
    // 来源插件名（与导入的插件名一致），以标签形式展示在歌名旁。
    final sourceTag = widget.showBilibiliPostDate
        ? null
        : _sourceTagLabel(s, pluginNames, lxPlugins);
    // RepaintBoundary 把每行圈成独立重绘范围：多选勾选或收藏状态
    // 变化时只重绘对应行，避免整个列表跟着重绘造成卡顿。
    return RepaintBoundary(
      key: ValueKey(s.path),
      child: Padding(
        // 首行挂测量 Key，布局后读取真实行高。
        key: i == 0 ? _firstRowKey : null,
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
        child: Material(
          color: highlighted
              ? Theme.of(context).colorScheme.primary.withValues(alpha: .16)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(13),
          child: InkWell(
            onTap: () => widget.selectionMode
                ? widget.onToggleSelection?.call(s)
                : widget.onPlay?.call(widget.songs, i),
            onLongPress: widget.selectionMode
                ? () => widget.onToggleSelection?.call(s)
                : () => _showSongActions(context, ref, s, i),
            borderRadius: BorderRadius.circular(13),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 7, 4, 7),
              child: Row(
                children: [
                  if (widget.selectionMode)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Checkbox(
                        value: widget.isSelected?.call(s) ?? false,
                        onChanged: (_) => widget.onToggleSelection?.call(s),
                        visualDensity: VisualDensity.compact,
                      ),
                    )
                  else if (dragIndex >= 0) ...[
                    // 与插件管理列表一致的拖拽手柄：只有手柄区域可发起排序。
                    // 手柄与封面之间留出空隙，降低点封面时误触拖拽的概率。
                    ReorderableDragStartListener(
                      index: dragIndex,
                      child: SizedBox(
                        width: 30,
                        height: 44,
                        child: Icon(
                          Icons.drag_indicator_rounded,
                          size: 22,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  SongCover(song: s, loadNetworkCover: loadNetworkCover),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                s.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  color: isPlaying
                                      ? Theme.of(context).colorScheme.primary
                                      : null,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _subtitle(s),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  // 正在播放的歌曲副标题（歌手-专辑）
                                  // 同步主题色，仅降低不透明度保持层级。
                                  color: isPlaying
                                      ? Theme.of(context).colorScheme.primary
                                            .withValues(alpha: .85)
                                      : Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (showFavorite && !widget.showBilibiliPostDate) favoriteButton,
                  // 来源插件名标签（参考 MusicFree）置于时长上端、右对齐，
                  // 与时长组成右侧纵向小列，不再挤压副标题行。
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      if (widget.showSourceTag && sourceTag != null)
                        _SourceTag(label: sourceTag),
                      const SizedBox(height: 2),
                      Text(
                        _fmt(s.duration),
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(
                            context,
                          ).colorScheme.onSurfaceVariant.withValues(alpha: .65),
                        ),
                      ),
                    ],
                  ),
                  if (showFavorite && widget.showBilibiliPostDate) favoriteButton,
                  if (!widget.selectionMode)
                    IconButton(
                      tooltip: '更多',
                      icon: const Icon(Icons.more_vert, size: 20),
                      onPressed: () => _showSongActions(context, ref, s, i),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _subtitle(Song song) {
    if (widget.showBilibiliPostDate) {
      final data = song.pluginData;
      final timestamp = int.tryParse('${data?['pubdate']}');
      final date = timestamp != null && timestamp > 0
          ? DateTime.fromMillisecondsSinceEpoch(timestamp * 1000)
          : DateTime.tryParse('${data?['date']}');
      if (date == null) return '';
      final year = date.year == DateTime.now().year ? '' : '${date.year}年';
      return '$year${date.month}月${date.day}日';
    }
    final parts = [
      song.artist,
      song.album,
    ].where((part) => part.trim().isNotEmpty).toList();
    return parts.isEmpty ? '未知艺术家' : parts.join(' · ');
  }

  /// 来源插件名标签文本：优先显示歌曲自带的插件名（与插件管理一致），
  /// 插件已卸载时回退显示插件 ID；存量识曲/洛雪歌曲 pluginId 为空时，
  /// 按 `lx://` 路径 / `pluginData['lx']` 从已启用洛雪插件推断来源，
  /// 还原插件名标签（修复前持久化的旧数据）。推断不到才不显示标签。
  String? _sourceTagLabel(
    Song song,
    Map<String, String> pluginNames,
    List<EnabledMusicPlugin> lxPlugins,
  ) {
    final id = song.pluginId?.trim() ?? '';
    if (id.isNotEmpty) return pluginNames[id] ?? id;
    final inferred = inferRecognizedLxPluginId(
      path: song.path,
      pluginData: song.pluginData,
      lxPlugins: lxPlugins,
    );
    if (inferred == null) return null;
    return pluginNames[inferred] ?? inferred;
  }

  Future<void> _showSongActions(
    BuildContext context,
    WidgetRef ref,
    Song song,
    int index,
  ) async {
    final isFavorite = ref.read(favoritesProvider).contains(song.path);
    // 操作面板头部副标题与列表行保持一致，同样显示来源插件名。
    var pluginNames = const <String, String>{};
    var lxPlugins = const <EnabledMusicPlugin>[];
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      pluginNames = {for (final plugin in plugins) plugin.id: plugin.name};
      lxPlugins = plugins;
    } catch (_) {}
    final sourceTag = _sourceTagLabel(song, pluginNames, lxPlugins);
    // 网络歌曲才提供下载与换源；本地文件没有插件音源可切换，
    // 批量下载流程本身也会跳过本地文件。
    final isNetworkSong = song.pluginId?.trim().isNotEmpty == true;
    // 本地文件（真实路径，无 :// scheme）支持 tag 编辑，菜单升级为
    // 「编辑歌曲信息」；网络歌曲没有文件可写，保留只读「歌曲信息」。
    final isLocalFile = !song.path.contains('://');
    if (!context.mounted) return;
    final action = await showModalBottomSheet<_SongAction>(
      context: context,
      // 列表位于 Shell 的分支 Navigator 中，而迷你播放栏叠在分支之上。
      // 使用根 Navigator 让操作面板覆盖整个 Shell，避免被播放栏遮挡。
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Row(
                  children: [
                    SongCover(song: song, size: 52),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            song.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _subtitle(song),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              if (sourceTag != null)
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: _SourceTag(label: sourceTag),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              _actionTile(context, _SongAction.play, Icons.play_arrow, '播放'),
              _actionTile(context, _SongAction.playNext, Icons.redo, '下一首播放'),
              _actionTile(
                context,
                _SongAction.addToQueue,
                Icons.playlist_add,
                '添加到播放队列',
              ),
              _actionTile(
                context,
                _SongAction.addToPlaylist,
                Icons.playlist_add_check,
                '添加到歌单',
              ),
              _actionTile(
                context,
                _SongAction.favorite,
                isFavorite ? Icons.favorite : Icons.favorite_border,
                isFavorite ? '取消收藏' : '收藏',
                color: isFavorite ? const Color(0xFFEC4141) : null,
              ),
              if (isNetworkSong) ...[
                _actionTile(
                  context,
                  _SongAction.download,
                  Icons.download_outlined,
                  '下载',
                ),
                _actionTile(
                  context,
                  _SongAction.switchSource,
                  Icons.swap_horiz_rounded,
                  '换源',
                ),
              ],
              _actionTile(
                context,
                _SongAction.info,
                isLocalFile ? Icons.edit_outlined : Icons.info_outline,
                isLocalFile ? '编辑歌曲信息' : '歌曲信息',
              ),
              if (!isLocalFile)
                _actionTile(
                  context,
                  _SongAction.editCover,
                  Icons.image_outlined,
                  '编辑封面',
                ),
              if (widget.onRemoveAction != null)
                _actionTile(
                  context,
                  _SongAction.removeFromRecent,
                  Icons.playlist_remove_outlined,
                  widget.removeActionLabel ?? '移除',
                ),
            ],
          ),
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case _SongAction.play:
        await widget.onPlay?.call(widget.songs, index);
        return;
      case _SongAction.playNext:
        await ref.read(playerProvider.notifier).playNext(song.toQueueItem());
        if (context.mounted) _toast(context, '已添加到下一首');
        return;
      case _SongAction.addToQueue:
        await ref.read(playerProvider.notifier).addToQueue(song.toQueueItem());
        if (context.mounted) _toast(context, '已添加到播放队列');
        return;
      case _SongAction.addToPlaylist:
        if (context.mounted) await _addSongToPlaylist(context, ref, song);
        return;
      case _SongAction.favorite:
        await _toggleFavorite(context, ref, song);
        return;
      case _SongAction.download:
        if (context.mounted) {
          await runBatchDownload(context, ref, songs: [song]);
        }
        return;
      case _SongAction.switchSource:
        if (context.mounted) {
          await _switchSongSource(context, ref, song);
        }
        return;
      case _SongAction.info:
        if (context.mounted) {
          // 本地文件打开编辑页（tag 读写）；网络歌曲保留只读信息面板。
          if (!song.path.contains('://')) {
            await SongEditPage.open(context, song.path);
          } else {
            await _showSongInfo(context, song);
          }
        }
        return;
      case _SongAction.editCover:
        if (context.mounted) {
          await OnlineCoverEditPage.open(
            context,
            songPath: song.path,
            title: song.title,
            artist: song.artist,
            coverUrl: song.coverUrl,
          );
        }
        return;
      case _SongAction.removeFromRecent:
        await widget.onRemoveAction?.call(song);
        return;
    }
  }

  Future<void> _toggleFavorite(
    BuildContext context,
    WidgetRef ref,
    Song song,
  ) async {
    final added = await ref
        .read(favoritesProvider.notifier)
        .toggle(song.path, song: FavoriteSongSnapshot.fromSong(song));
    if (context.mounted) _toast(context, added ? '已收藏' : '已取消收藏');
  }

  /// 单曲“添加到歌单”：弹出歌单选择面板（含新建入口），完成后提示。
  Future<void> _addSongToPlaylist(
    BuildContext context,
    WidgetRef ref,
    Song song,
  ) async {
    final result = await showPlaylistPicker(
      context,
      items: [song.toQueueItem()],
    );
    if (!context.mounted || result == null) return;
    final name = ref
        .read(playlistsProvider)
        .where((value) => value.id == result.playlistId)
        .firstOrNull
        ?.name;
    if (result.existsCount > 0) {
      XyNotice.show(
        context,
        message: name == null ? '该歌曲已在歌单中' : '该歌曲已在歌单“$name”中',
        type: XyNoticeType.warning,
      );
    } else {
      XyNotice.show(
        context,
        message: name == null ? '已添加到歌单' : '已添加到歌单“$name”',
        type: XyNoticeType.success,
      );
    }
  }

  /// 单曲换源：选目标插件 → 挑候选歌曲 → 原位替换播放队列并重播；
  /// 收藏列表里的同一首也同步换源，保持列表数据一致。
  Future<void> _switchSongSource(
    BuildContext context,
    WidgetRef ref,
    Song song,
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
      title: song.title,
      artist: song.artist,
      durationMs: song.duration * 1000,
      excludePath: song.path,
    );
    if (picked == null || !context.mounted) return;
    final (plugin, replacement) = picked;
    // 崩溃现场埋点：记录「正在换源」与目标插件（5623 的 ref-after-dispose
    // 崩溃就发生在这条异步链路里），崩溃文件的上下文行据此收窄候选范围。
    ErrorContext.noteAction('换源:${plugin.id}');
    // 必须在 await 之前取 notifier：同步换源会改动收藏集合，收藏页的
    // FutureBuilder（旧版按收藏集合做 key）会因此整树重建，本列表 State
    // 会在等待期间被销毁；await 之后再走 ref 就会抛
    // 「Bad state: Cannot use "ref" after the widget was disposed.」
    // （5623/7623 崩溃现场就是此处的 ref.read）。
    final playerNotifier = ref.read(playerProvider.notifier);
    // 收藏与歌单里的同一首歌同步原位换源，避免列表仍显示旧音源。
    await syncReplacementToCollections(
      ref,
      originalPath: song.path,
      plugin: plugin,
      replacement: replacement,
    );
    final replaced = await playerNotifier.switchSource(
      song.path,
      replacementToQueueItem(plugin, replacement),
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
        message: '已切换音源，原歌曲不在播放队列中',
        type: XyNoticeType.warning,
      );
    }
  }

  ListTile _actionTile(
    BuildContext context,
    _SongAction action,
    IconData icon,
    String title, {
    Color? color,
  }) => ListTile(
    minTileHeight: 52,
    leading: Icon(icon, color: color),
    title: Text(title, style: TextStyle(color: color)),
    onTap: () => Navigator.pop(context, action),
  );

  void _toast(BuildContext context, String message) => XyNotice.show(
    context,
    message: message,
    duration: const Duration(seconds: 1),
  );

  Future<void> _showSongInfo(BuildContext context, Song song) =>
      showModalBottomSheet<void>(
        context: context,
        useRootNavigator: true,
        showDragHandle: true,
        builder: (context) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '歌曲信息',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 16),
                _infoRow(context, '标题', song.title),
                _infoRow(context, '歌手', song.artist),
                _infoRow(context, '专辑', song.album),
                _infoRow(context, '格式', song.format.toUpperCase()),
                _infoRow(context, '时长', _fmt(song.duration)),
                _infoRow(context, '路径', song.path),
              ],
            ),
          ),
        ),
      );

  Widget _infoRow(BuildContext context, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 52,
          child: Text(
            label,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(child: Text(value.isEmpty ? '未知' : value)),
      ],
    ),
  );

  String _fmt(int s) {
    final m = s ~/ 60;
    final sec = s % 60;
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }
}

/// 歌曲来源插件名标签（参考 MusicFree 的来源标记）：
/// 歌名右侧的小圆角标签，显示导入插件时的名称。
class _SourceTag extends StatelessWidget {
  const _SourceTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ConstrainedBox(
      // 插件名过长时省略，避免挤压歌名。
      constraints: const BoxConstraints(maxWidth: 68),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: scheme.primary.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 10,
            height: 1.5,
            fontWeight: FontWeight.w500,
            color: scheme.primary,
          ),
        ),
      ),
    );
  }
}

class SongCover extends StatelessWidget {
  const SongCover({
    super.key,
    required this.song,
    this.size = 44,
    this.loadNetworkCover = true,
  });
  final Song song;
  final double size;

  /// 是否为网络歌曲加载网络封面。列表行在“歌单歌曲加载封面”设置
  /// 关闭时传 false：网络封面占位显示，跳过逐首下载，加快大歌单
  /// 打开速度。单曲场景（操作面板头部）保持默认加载。
  final bool loadNetworkCover;

  @override
  Widget build(BuildContext context) {
    // 在线歌曲自定义封面：编辑页保存后 revision 自增，此处随之刷新
    // （覆盖值 file:// 本地图或网络 URL）。
    return ValueListenableBuilder<int>(
      valueListenable: onlineCoverRevision,
      builder: (context, _, _) {
        final overrideUrl = resolveOnlineCoverUrl(song.coverUrl, song.path);
        final hasOverride = overrideUrl != song.coverUrl;
        if (!loadNetworkCover &&
            overrideUrl?.trim().isNotEmpty == true &&
            !hasOverride) {
          return _CoverPlaceholder(size: size);
        }
        return CoverImage(
          songPath: song.path,
          imageUrl: overrideUrl,
          width: size,
          height: size,
          radius: 10,
          // 按 3 倍逻辑像素解码即可覆盖主流高清屏；不限制会把 480px 级别的
          // 网络封面整张解码进纹理，长列表滚动时明显增加内存与解码开销。
          cacheWidth: (size * 3).round(),
          icon: Icons.music_note,
        );
      },
    );
  }
}

/// 与 CoverImage 占位样式一致的渐变占位图。
class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder({required this.size});
  final double size;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: size,
        height: size,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFFEC4141), Color(0xFFFF8A5C)],
            ),
          ),
          child: Center(
            child: Icon(
              Icons.music_note,
              color: Colors.white.withValues(alpha: 0.85),
              size: size * 0.4,
            ),
          ),
        ),
      ),
    );
  }
}

/// 长列表统一使用的回到顶部按钮。该组件只能放在 Stack 中，未滚动到
/// 较低位置时不占用空间，避免遮挡列表内容。
class ScrollToTopButton extends StatefulWidget {
  const ScrollToTopButton({
    super.key,
    required this.controller,
    this.hasMiniPlayer = false,
  });

  final ScrollController controller;
  final bool hasMiniPlayer;

  @override
  State<ScrollToTopButton> createState() => _ScrollToTopButtonState();
}

class _ScrollToTopButtonState extends State<ScrollToTopButton> {
  var _visible = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleScroll);
  }

  @override
  void didUpdateWidget(covariant ScrollToTopButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleScroll);
      widget.controller.addListener(_handleScroll);
      _visible = false;
    }
  }

  void _handleScroll() {
    final visible =
        widget.controller.hasClients && widget.controller.offset > 180;
    if (visible != _visible && mounted) setState(() => _visible = visible);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleScroll);
    super.dispose();
  }

  void _scrollToTop() {
    if (!widget.controller.hasClients) return;
    widget.controller.animateTo(
      0,
      duration: const Duration(milliseconds: 360),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    // 与歌曲列表浮动按钮一致的单个毛玻璃圆形按钮（无描边），
    // 左移避开行尾“更多”菜单按钮。
    return Positioned(
      right: 64,
      bottom:
          MediaQuery.paddingOf(context).bottom +
          (widget.hasMiniPlayer ? 104 : 24),
      child: ClipOval(
        // 浮动按钮不再使用 BackdropFilter：滚动时下方内容每帧变化，
        // 模糊随帧重采样是列表掉帧来源之一；高不透明度纯色观感一致。
        child: Material(
          color: scheme.surfaceContainerHighest.withValues(alpha: .78),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _scrollToTop,
            child: const Tooltip(
              message: '回到顶部',
              child: SizedBox(
                width: 42,
                height: 42,
                child: Icon(Icons.keyboard_arrow_up_rounded),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 歌曲列表右下角的浮动按钮组：回到顶部 / 回到底部 / 定位正在播放。
/// 紧贴迷你播放栏上沿；已到顶（或到底）时对应按钮自动隐藏，滚动
/// 位置离正在播放歌曲较远时定位按钮显示，接近（约半屏内）时隐藏。
class _FloatingListButtons extends StatefulWidget {
  const _FloatingListButtons({
    required this.controller,
    required this.hasMiniPlayer,
    required this.ownMiniPlayerBar,
    required this.playingTarget,
    required this.onLocatePlaying,
  });

  final ScrollController controller;

  /// 正在播放歌曲不在列表中（或未播放）时定位按钮整体隐藏。
  final bool hasMiniPlayer;

  /// 页面自绘迷你播放栏（未注入遮挡高度）时，按钮组需叠加播放栏高度。
  final bool ownMiniPlayerBar;

  /// 正在播放歌曲行的目标滚动偏移（index × 行高）。
  final double? playingTarget;
  final VoidCallback onLocatePlaying;

  @override
  State<_FloatingListButtons> createState() => _FloatingListButtonsState();
}

class _FloatingListButtonsState extends State<_FloatingListButtons> {
  bool _canTop = false;
  bool _canBottom = false;
  bool _showLocate = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleScroll);
    // 首帧布局完成后才有 maxScrollExtent / viewport，才能判断状态。
    WidgetsBinding.instance.addPostFrameCallback((_) => _handleScroll());
  }

  @override
  void didUpdateWidget(covariant _FloatingListButtons oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleScroll);
      widget.controller.addListener(_handleScroll);
      _canTop = false;
      _canBottom = false;
      _showLocate = false;
    }
    // 切歌或列表重排后重算远近。
    if (oldWidget.playingTarget != widget.playingTarget) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _handleScroll());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleScroll);
    super.dispose();
  }

  void _handleScroll() {
    if (!mounted || !widget.controller.hasClients) return;
    final position = widget.controller.position;
    final canTop = position.pixels > 24;
    final canBottom = position.maxScrollExtent - position.pixels > 24;
    final target = widget.playingTarget;
    final bool showLocate;
    if (target == null) {
      showLocate = false;
    } else {
      final clamped = target.clamp(0.0, position.maxScrollExtent);
      // 距目标不超过半屏视为“已在播放歌曲附近”。
      showLocate =
          (position.pixels - clamped).abs() > position.viewportDimension * .5;
    }
    if (canTop != _canTop ||
        canBottom != _canBottom ||
        showLocate != _showLocate) {
      setState(() {
        _canTop = canTop;
        _canBottom = canBottom;
        _showLocate = showLocate;
      });
    }
  }

  void _scrollTo(double offset) {
    if (!widget.controller.hasClients) return;
    widget.controller.animateTo(
      offset.clamp(0.0, widget.controller.position.maxScrollExtent),
      duration: const Duration(milliseconds: 360),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_canTop && !_canBottom && !_showLocate) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    return Positioned(
      // 略微左移避开行尾“更多”菜单按钮：按钮宽 48dp + 列表/行内边距
      // 约 62dp，故距右边缘 64dp 起排，悬浮按钮不再压住菜单按钮。
      right: 64,
      // Shell 内页面的 padding.bottom 已注入底栏+迷你播放栏的遮挡
      // 高度（迷你播放栏上沿恰好与之一致，底栏显示时随之抬高），
      // 按钮组留 8px 间距贴在其上侧；自绘播放栏的独立页面则需
      // 叠加播放栏高度（底部间距 20 + 栏高 64）再留 8px 间距。
      // 未播放时贴着 padding 底部即可。
      bottom:
          MediaQuery.paddingOf(context).bottom +
          (widget.hasMiniPlayer
              ? (widget.ownMiniPlayerBar
                        ? kMiniPlayerBottomGap + kMiniPlayerHeight
                        : 0) +
                    8
              : 12),
      // 毛玻璃按钮：单个圆形独立排列（无边框组合容器、无描边），
      // 5px 高斯模糊 + 半透明蒙层，与搜索框观感统一。
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_canTop)
            _frostedButton(
              scheme: scheme,
              tooltip: '回到顶部',
              icon: Icons.keyboard_arrow_up_rounded,
              onPressed: () => _scrollTo(0),
            ),
          if (_canBottom)
            _frostedButton(
              scheme: scheme,
              tooltip: '回到底部',
              icon: Icons.keyboard_arrow_down_rounded,
              onPressed: () =>
                  _scrollTo(widget.controller.position.maxScrollExtent),
            ),
          if (_showLocate)
            _frostedButton(
              scheme: scheme,
              tooltip: '定位正在播放',
              icon: Icons.my_location_rounded,
              iconSize: 20,
              onPressed: widget.onLocatePlaying,
            ),
        ],
      ),
    );
  }

  /// 单个毛玻璃圆形按钮：无描边，纵向排列时留 10px 间距。
  Widget _frostedButton({
    required ColorScheme scheme,
    required String tooltip,
    required IconData icon,
    double iconSize = 24,
    required VoidCallback onPressed,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      // 常驻毛玻璃：5px 高斯模糊 + 半透明蒙层，与搜索框观感统一。
      child: XyBackdropGlass(
        sigma: 5,
        borderRadius: BorderRadius.circular(21),
        glassColor: scheme.surfaceContainerHighest.withValues(alpha: .35),
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: Tooltip(
              message: tooltip,
              child: SizedBox(
                width: 42,
                height: 42,
                child: Icon(icon, size: iconSize),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _SongAction {
  play,
  playNext,
  addToQueue,
  addToPlaylist,
  favorite,
  download,
  switchSource,
  info,
  editCover, // 在线歌曲封面编辑（本地歌曲用 info 打开完整编辑页）
  removeFromRecent,
}

/// 歌曲列表排序键。custom = 自定义顺序（手动拖拽），为默认排序。
enum SongSortKey {
  custom('自定义'),
  added('按添加时间'),
  title('按歌曲名'),
  artist('按艺术家'),
  album('按专辑名'),
  // 以下为参照主流播放器补充的排序键（仅新增，既有键的含义与顺序不变）。
  fileName('按文件名'),
  path('按路径'),
  modified('按修改日期');

  const SongSortKey(this.label);
  final String label;
}

/// 按排序键计算两首歌的升序比较结果（供各列表复用）。
///
/// 拼音键由调用方以 [pinyinKey] 注入，避免各页重复实现；[SongSortKey.custom]
/// 返回 0，自定义顺序由调用方自行处理。不处理正/倒序，调用方按需取反。
int compareSongsBySortKey(
  SongSortKey key,
  Song a,
  Song b,
  String Function(String raw) pinyinKey,
) {
  switch (key) {
    case SongSortKey.title:
      return pinyinKey(a.title).compareTo(pinyinKey(b.title));
    case SongSortKey.fileName:
      return a.fileName.toLowerCase().compareTo(b.fileName.toLowerCase());
    case SongSortKey.path:
      return a.path.toLowerCase().compareTo(b.path.toLowerCase());
    case SongSortKey.artist:
      return pinyinKey(a.artist).compareTo(pinyinKey(b.artist));
    case SongSortKey.album:
      return pinyinKey(a.album).compareTo(pinyinKey(b.album));
    case SongSortKey.added:
      return a.addedAt.compareTo(b.addedAt);
    case SongSortKey.modified:
      return a.fileModifiedAt.compareTo(b.fileModifiedAt);
    case SongSortKey.custom:
      return 0;
  }
}

/// 排序状态：排序键 + 正倒序（custom 无方向，其余键均可正倒序）。
class SongSort {
  const SongSort(this.key, {this.descending = false});

  final SongSortKey key;
  final bool descending;

  /// 单击菜单项时的切换规则：点击已选中的键切换正倒序；首次选择某键
  /// 时使用该键的默认方向（添加时间默认倒序/最新在前，其余键默认正序）。
  SongSort toggle(SongSortKey tapped) {
    if (tapped == key) {
      return SongSort(tapped, descending: !descending);
    }
    return SongSort(tapped, descending: tapped == SongSortKey.added);
  }
}

/// 管理菜单中的附加操作（如收藏页的“清空收藏”）。
class SongMenuAction {
  const SongMenuAction({
    required this.id,
    required this.label,
    this.icon,
    this.isDestructive = false,
  });

  final String id;
  final String label;
  final IconData? icon;
  final bool isDestructive;
}

/// 歌曲列表右上角“排序”菜单：歌曲排序（简化为三个键，单击同类项
/// 切换正倒序）+ 可选的附加管理操作。
class SongSortMenuButton extends StatelessWidget {
  const SongSortMenuButton({
    super.key,
    required this.sort,
    required this.onSortChanged,
    this.actions = const <SongMenuAction>[],
    this.onAction,
  });

  final SongSort sort;
  final ValueChanged<SongSort> onSortChanged;
  final List<SongMenuAction> actions;
  final ValueChanged<SongMenuAction>? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: '歌曲排序',
      icon: const Icon(Icons.sort_rounded),
      position: PopupMenuPosition.under,
      onSelected: (value) {
        if (value.startsWith('sort:')) {
          final key = SongSortKey.values.firstWhere(
            (k) => k.name == value.substring(5),
          );
          onSortChanged(sort.toggle(key));
        } else {
          for (final action in actions) {
            if (action.id == value) onAction?.call(action);
          }
        }
      },
      itemBuilder: (context) => [
        for (final key in SongSortKey.values)
          PopupMenuItem(
            value: 'sort:${key.name}',
            height: 48,
            child: Row(
              children: [
                Icon(
                  key == sort.key
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  size: 20,
                  color: key == sort.key
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Text(key.label),
                if (key == sort.key && key != SongSortKey.custom) ...[
                  const SizedBox(width: 6),
                  Text(
                    sort.descending ? '倒序' : '正序',
                    style: TextStyle(fontSize: 12, color: scheme.primary),
                  ),
                ],
              ],
            ),
          ),
        if (actions.isNotEmpty) const PopupMenuDivider(),
        for (final action in actions)
          PopupMenuItem(
            value: action.id,
            height: 48,
            child: Row(
              children: [
                if (action.icon != null) ...[
                  Icon(
                    action.icon,
                    size: 20,
                    color: action.isDestructive ? scheme.error : null,
                  ),
                  const SizedBox(width: 10),
                ],
                Text(
                  action.label,
                  style: TextStyle(
                    color: action.isDestructive ? scheme.error : null,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
