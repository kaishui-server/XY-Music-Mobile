// 歌曲评论弹层：分页加载 + 点赞/最新排序 + 二级评论展开。
//
// 从播放页「更多菜单-查看评论」进入。数据链路：
// MusicFree 插件 getMusicComments 优先，LX 歌曲或插件不支持时按
// 歌曲平台直连公开评论接口兜底（详见 plugin_comments.dart）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../src/player/player_provider.dart';
import '../../src/plugins/plugin_comments.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/widgets/cover_image.dart';

/// 歌曲评论弹层：传入当前播放队列项（需携带 pluginId + pluginData）。
class CommentSheet extends ConsumerStatefulWidget {
  const CommentSheet({super.key, required this.song});

  final QueueItem song;

  @override
  ConsumerState<CommentSheet> createState() => _CommentSheetState();
}

class _CommentSheetState extends ConsumerState<CommentSheet> {
  List<CommentItem> _comments = [];
  int _page = 1;
  String? _nextCursor;
  int _requestGeneration = 0;
  bool _isEnd = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _loadMoreError = false;
  String? _error;
  bool _unsupported = false;
  int _sortMode = 0; // 0 最多赞 1 最新 2 推荐（仅酷狗）

  /// 当前歌曲是否支持「推荐」排序（酷狗推荐池专用档位）。
  bool _showRecommended = false;
  final Set<String> _expandedReplies = {};

  // 楼层（二级评论）按需分页：key = 主评论 id + 列表下标。
  final Map<String, List<CommentItem>> _replyItems = {};
  final Map<String, int> _replyPage = {};
  final Map<String, bool> _replyEnd = {};
  final Map<String, bool> _replyLoading = {};
  final Map<String, String?> _replyError = {};
  final _scroll = ScrollController();

  /// 当前歌曲所属插件：楼层回复需回传给插件（replyContext 分支）。
  EnabledMusicPlugin? _plugin;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _fetch(1);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.position.pixels >=
            _scroll.position.maxScrollExtent - 200 &&
        !_loading &&
        !_loadingMore &&
        !_loadMoreError &&
        !_isEnd &&
        _comments.isNotEmpty) {
      _fetch(_page + 1);
    }
  }

  Future<void> _fetch(int page) async {
    if (page == 1) _requestGeneration++;
    final generation = _requestGeneration;
    final sortMode = _sortMode;
    final cursor = page == 1 ? null : _nextCursor;
    final song = widget.song;
    final pluginId = song.pluginId?.trim() ?? '';
    final pluginData = song.pluginData;
    if (pluginId.isEmpty || pluginData == null || pluginData.isEmpty) {
      setState(() => _unsupported = true);
      return;
    }
    setState(() {
      if (page == 1) {
        _loading = true;
        _loadingMore = false;
        _error = null;
        _unsupported = false;
      } else {
        _loadingMore = true;
        _loadMoreError = false;
      }
    });
    try {
      final plugins = await ref.read(enabledMusicPluginsProvider.future);
      if (!mounted || generation != _requestGeneration) return;
      final plugin = plugins
          .where((p) => p.id == pluginId)
          .firstOrNull;
      if (plugin == null) {
        if (!mounted || generation != _requestGeneration) return;
        setState(() {
          _loading = false;
          _loadingMore = false;
          _unsupported = true;
          _isEnd = true;
        });
        return;
      }
      _plugin = plugin;
      // 酷狗评论有专用推荐池排序（sort=recommend），其它平台没有该档位。
      final showRecommended =
          commentPlatformOf(plugin: plugin, pluginData: pluginData) == 'kg';
      if (_showRecommended != showRecommended) {
        setState(() => _showRecommended = showRecommended);
      }
      final result = await fetchSongComments(
        plugin: plugin,
        pluginData: pluginData,
        runtime: ref.read(pluginRuntimeProvider),
        page: page,
        cursor: cursor,
        // 排序交给服务端（sort=hot/new/recommend），本地不再重排：
        // 分页拉取时本地排序会让「最多赞」的前几条永远来自已加载的部分。
        sort: switch (sortMode) {
          1 => CommentSort.latest,
          2 => CommentSort.recommended,
          _ => CommentSort.hot,
        },
      );
      if (result == null) {
        if (!mounted || generation != _requestGeneration) return;
        setState(() {
          _loading = false;
          _loadingMore = false;
          _unsupported = true;
          _isEnd = true;
        });
        return;
      }
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        if (page == 1) {
          _comments = [...result.items];
          _expandedReplies.clear();
          _replyItems.clear();
          _replyPage.clear();
          _replyEnd.clear();
          _replyLoading.clear();
          _replyError.clear();
        } else {
          // 按内容去重，个别来源每页重复返回。
          final seen = _comments
              .map((c) => '${c.id}|${c.nickName}|${c.comment}')
              .toSet();
          for (final c in result.items) {
            final key = '${c.id}|${c.nickName}|${c.comment}';
            if (!seen.contains(key)) {
              _comments.add(c);
              seen.add(key);
            }
          }
        }
        _page = page;
        _nextCursor = result.nextCursor;
        _isEnd = result.isEnd || result.items.isEmpty;
        _loading = false;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        // 首页失败展示整页错误态；加载更多失败保留已加载列表，
        // 底部展示可点击重试的提示。
        if (page == 1) {
          _error = e.toString();
        } else {
          _loadMoreError = true;
        }
      });
    }
  }

  /// 排序由接口按 sort 参数下发，本地只保持返回顺序。
  List<CommentItem> get _sorted => _comments;

  /// 展开 / 收起楼层；首次展开时拉第一页楼层回复。
  Future<void> _toggleReplies(CommentItem item, int index) async {
    final key = '${item.id}_$index';
    if (_expandedReplies.contains(key)) {
      setState(() => _expandedReplies.remove(key));
      return;
    }
    setState(() => _expandedReplies.add(key));
    if (_replyItems.containsKey(key) || _replyLoading[key] == true) return;
    await _loadReplies(item, index, 1);
  }

  /// 拉取一页楼层回复（rid 接口）。接口不可用时回退主评论自带 replies。
  Future<void> _loadReplies(CommentItem item, int index, int page) async {
    final key = '${item.id}_$index';
    if (_replyError[key] != null && page > 1) {
      // 加载更多失败后重试：清掉错误标记后重来。
      setState(() => _replyError.remove(key));
    }
    // 翻页游标取已加载楼层的最后一条（上游下发 rank_score 时才有）。
    final loaded = _replyItems[key];
    final cursor = page > 1 && loaded != null && loaded.isNotEmpty
        ? loaded.last.rankScore
        : null;
    setState(() => _replyLoading[key] = true);
    try {
      final result = await fetchCommentReplies(
        item,
        page: page,
        cursor: cursor,
        plugin: _plugin,
        runtime: ref.read(pluginRuntimeProvider),
      );
      if (!mounted) return;
      setState(() {
        _replyLoading[key] = false;
        final list = _replyItems.putIfAbsent(key, () => <CommentItem>[]);
        if (result == null) {
          if (list.isEmpty) list.addAll(item.replies);
          _replyEnd[key] = true;
          _replyPage[key] = 1;
          return;
        }
        final seen = list
            .map((r) => '${r.id}|${r.nickName}|${r.comment}')
            .toSet();
        for (final r in result.items) {
          if (seen.add('${r.id}|${r.nickName}|${r.comment}')) list.add(r);
        }
        if (list.isEmpty && item.replies.isNotEmpty) list.addAll(item.replies);
        _replyPage[key] = page;
        _replyEnd[key] = result.isEnd;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _replyLoading[key] = false;
        _replyError[key] = e.toString();
      });
    }
  }

  String _fmtTime(int? ts) {
    if (ts == null || ts <= 0) return '';
    // 秒级时间戳转毫秒。
    final ms = ts < 100000000000 ? ts * 1000 : ts;
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60000) return '刚刚';
    if (diff < 3600000) return '${diff ~/ 60000}分钟前';
    if (diff < 86400000) return '${diff ~/ 3600000}小时前';
    if (diff < 2592000000) return '${diff ~/ 86400000}天前';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
  }

  String _fmtLike(int? n) {
    if (n == null || n <= 0) return '';
    if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
    return '$n';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sorted = _sorted;

    return SafeArea(
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.8,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 标题 + 排序切换。
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 4),
              child: Row(
                children: [
                  Text(
                    '评论',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (_comments.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      '${_comments.length} 条',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const Spacer(),
                  _buildSortToggle(scheme),
                  IconButton(
                    icon: Icon(
                      Icons.close,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Divider(
              height: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.4),
            ),
            Expanded(child: _buildBody(scheme, sorted)),
          ],
        ),
      ),
    );
  }

  Widget _buildSortToggle(ColorScheme scheme) {
    final labels = ['最多赞', '最新', if (_showRecommended) '推荐'];
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: List.generate(labels.length, (i) {
          final selected = _sortMode == i;
          return GestureDetector(
            onTap: () {
              if (_sortMode == i) return;
              setState(() => _sortMode = i);
              // 排序由服务端决定，切换后从第一页重新拉取。
              _fetch(1);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: selected ? scheme.primary : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                labels[i],
                style: TextStyle(
                  fontSize: 12,
                  color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _buildBody(ColorScheme scheme, List<CommentItem> sorted) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_unsupported) {
      return _placeholder(
        scheme,
        icon: Icons.mode_comment_outlined,
        text: '当前歌曲不支持查看评论',
      );
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.error),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: () => _fetch(1),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (sorted.isEmpty) {
      return _placeholder(
        scheme,
        icon: Icons.mode_comment_outlined,
        text: '暂无评论',
      );
    }
    return ListView.separated(
      controller: _scroll,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: sorted.length + 1,
      separatorBuilder: (_, _) => Divider(
        indent: 64,
        height: 1,
        color: scheme.outlineVariant.withValues(alpha: 0.3),
      ),
      itemBuilder: (context, i) {
        if (i == sorted.length) {
          if (_loadingMore) {
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          }
          if (_loadMoreError) {
            return Padding(
              padding: const EdgeInsets.all(12),
              child: Center(
                child: TextButton.icon(
                  onPressed: () => _fetch(_page + 1),
                  icon: Icon(
                    Icons.refresh,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                  label: Text(
                    '加载失败，点击重试',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            );
          }
          if (_isEnd) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: Text(
                  '没有更多评论了',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            );
          }
          return Center(
            child: TextButton(
              onPressed: () => _fetch(_page + 1),
              child: const Text('加载更多评论'),
            ),
          );
        }
        final item = sorted[i];
        final key = '${item.id}_$i';
        return _CommentTile(
          item: item,
          expanded: _expandedReplies.contains(key),
          onToggleReply: () => _toggleReplies(item, i),
          replies: _replyItems[key] ?? const [],
          replyLoading: _replyLoading[key] ?? false,
          replyEnd: _replyEnd[key] ?? false,
          replyError: _replyError[key],
          onLoadMoreReplies: () => _loadReplies(
            item,
            i,
            (_replyPage[key] ?? 1) + 1,
          ),
          fmtTime: _fmtTime,
          fmtLike: _fmtLike,
        );
      },
    );
  }

  Widget _placeholder(
    ColorScheme scheme, {
    required IconData icon,
    required String text,
  }) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40, color: scheme.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(text, style: TextStyle(color: scheme.onSurfaceVariant)),
        ],
      ),
    );
  }
}

class _CommentTile extends StatelessWidget {
  const _CommentTile({
    required this.item,
    required this.expanded,
    required this.onToggleReply,
    required this.replies,
    required this.replyLoading,
    required this.replyEnd,
    required this.replyError,
    required this.onLoadMoreReplies,
    required this.fmtTime,
    required this.fmtLike,
  });

  final CommentItem item;
  final bool expanded;
  final VoidCallback onToggleReply;

  /// 已加载的楼层回复（分页累积）。
  final List<CommentItem> replies;
  final bool replyLoading;
  final bool replyEnd;
  final String? replyError;
  final VoidCallback onLoadMoreReplies;
  final String Function(int?) fmtTime;
  final String Function(int?) fmtLike;

  /// 楼层总数：接口给的 reply_num 优先，未下发时退回自带 replies 数量。
  int get _replyTotal =>
      item.replyCount > replies.length ? item.replyCount : replies.length;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final time = fmtTime(item.createAt);
    final meta = [
      if (time.isNotEmpty) time,
      if (item.location != null && item.location!.isNotEmpty) item.location!,
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Avatar(url: item.avatar),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        item.nickName.isEmpty ? '匿名用户' : item.nickName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (fmtLike(item.like).isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Icon(
                        Icons.thumb_up_alt_outlined,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        fmtLike(item.like),
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
                if (meta.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      meta,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                    ),
                  ),
                const SizedBox(height: 4),
                Text(
                  item.comment,
                  style: const TextStyle(fontSize: 14, height: 1.45),
                ),
                if (_replyTotal > 0) ...[
                  const SizedBox(height: 6),
                  GestureDetector(
                    onTap: onToggleReply,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$_replyTotal 条回复',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (replyLoading && !expanded)
                          const Padding(
                            padding: EdgeInsets.only(left: 6),
                            child: SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        Icon(
                          expanded
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          size: 16,
                          color: scheme.primary,
                        ),
                      ],
                    ),
                  ),
                  // 二级评论展开：AnimatedSize 平滑过渡。
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topCenter,
                    child: expanded
                        ? _buildReplies(context, scheme)
                        : const SizedBox(width: double.infinity),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 楼层回复列表：分页累积，底部提供「加载更多 / 重试」。
  Widget _buildReplies(BuildContext context, ColorScheme scheme) {
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final r in replies) _replyRow(context, scheme, r),
          if (replyLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else if (replyError != null)
            GestureDetector(
              onTap: onLoadMoreReplies,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '回复加载失败，点击重试',
                  style: TextStyle(fontSize: 12, color: scheme.error),
                ),
              ),
            )
          else if (replies.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                '暂无回复',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            )
          else if (!replyEnd)
            GestureDetector(
              onTap: onLoadMoreReplies,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '加载更多回复',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _replyRow(BuildContext context, ColorScheme scheme, CommentItem r) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Avatar(url: r.avatar, size: 24),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        r.nickName.isEmpty ? '匿名用户' : r.nickName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (fmtLike(r.like).isNotEmpty)
                      Text(
                        fmtLike(r.like),
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                if (fmtTime(r.createAt).isNotEmpty)
                  Text(
                    fmtTime(r.createAt),
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                  ),
                const SizedBox(height: 2),
                Text(
                  r.comment,
                  style: const TextStyle(fontSize: 13, height: 1.4),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 评论头像：在线头像加载失败时回退为占位图标。
class _Avatar extends StatelessWidget {
  const _Avatar({required this.url, this.size = 36});

  final String? url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget fallback() => CircleAvatar(
          radius: size / 2,
          backgroundColor: scheme.surfaceContainerHighest.withValues(
            alpha: .5,
          ),
          child: Icon(
            Icons.person,
            size: size * 0.55,
            color: scheme.onSurfaceVariant,
          ),
        );
    if (url == null || url!.isEmpty) return fallback();
    return ClipOval(
      child: Image.network(
        url!,
        // 评论用户头像多为网易 CDN，对 Dart 默认 UA 返回 403。
        headers: coverImageNetworkHeaders(url!),
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => fallback(),
      ),
    );
  }
}
