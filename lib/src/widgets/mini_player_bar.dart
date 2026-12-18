import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:video_player/video_player.dart';

import '../core/settings.dart';
import '../library/online_cover_overrides.dart';
import '../lyrics/lyrics_models.dart';
import '../navigation/animated_page_route.dart';
import '../navigation/player_sheet_morph.dart';
import '../player/lyrics_offset.dart';
import '../player/player_provider.dart';
import '../player/video_playback_session.dart';
import '../ui/xy_theme.dart';
import 'cover_image.dart';
import 'queue_sheet.dart';

double safeMiniPlayerProgress(double position, double duration) {
  if (!position.isFinite || !duration.isFinite || duration <= 0) return 0;
  return (position / duration).clamp(0.0, 1.0);
}

/// 电脑端 PlayerFooter 的手机化版本。
///
/// 展开播放详情页为光锥播放器（LightC）式形变转场：详情页面板从本栏
/// 矩形连续「生长」到全屏。单击直接 push（面板自动生长）；上滑则先
/// push，随后由本栏手势实时驱动路由转场值（面板顶边跟随手指），松手
/// 按进度/速度决定展开或收回。详情页内的下滑手势与顶栏箭头收起走同
/// 一条动画的倒序，四个入口共用同一效果。
class MiniPlayerBar extends ConsumerStatefulWidget {
  const MiniPlayerBar({super.key});

  @override
  ConsumerState<MiniPlayerBar> createState() => _MiniPlayerBarState();
}

class _MiniPlayerBarState extends ConsumerState<MiniPlayerBar> {
  /// 展开转场进行中防抖：push 的 Future 在详情页 pop 时完成，期间播放
  /// 栏已被路由盖住，但转场早期路由尚未盖住播放栏时仍可能收到二次点击，
  /// 避免叠出两个播放页路由。
  bool _opening = false;

  /// 进度条拖动中：外层「上滑展开播放页」手势必须让位。
  ///
  /// 进度条与外层纵向拖动共处一个手势竞技场：手指在栏底横滑调进度时，
  /// 纵向识别器仍可能因轻微上下漂移而赢得竞技场，把详情页一路拉起来。
  /// 拖动开始置位、结束复位，外层纵向回调据此直接返回。
  bool _seeking = false;

  /// 展开看门狗：`_opening` 置位后若迟迟没有存活的详情页路由（push 被
  /// 导航器拒绝 / 竞态 / 异常），到点强制复位，否则播放栏会永久停在
  /// 隐藏态，配合残留的全局标记让整页「卡住」。
  Timer? _openGuardTimer;

  /// 上滑手势已 push 详情页（进入跟手驱动阶段）。
  bool _dragPushed = false;

  /// 上滑手势起始 Y。
  double? _dragStartDy;

  /// 迷你封面锚点：push 前测量封面矩形，供形变转场做封面连续变形。
  final GlobalKey _coverKey = GlobalKey();

  /// 测量并写入形变起点（栏矩形 / 迷你封面矩形 / 页面封面预估矩形）。
  void _prepareOrigin() {
    final barBox = context.findRenderObject();
    if (barBox is! RenderBox || !barBox.attached || !barBox.hasSize) return;
    final barRect = barBox.localToGlobal(Offset.zero) & barBox.size;
    // 封面矩形兜底：按栏内布局推算（6 内边距 + 50 尺寸 + 垂直居中）。
    var coverRect = Rect.fromLTWH(
      barRect.left + 6,
      barRect.top + (barRect.height - 50) / 2,
      50,
      50,
    );
    final coverBox = _coverKey.currentContext?.findRenderObject();
    if (coverBox is RenderBox && coverBox.attached && coverBox.hasSize) {
      coverRect = coverBox.localToGlobal(Offset.zero) & coverBox.size;
    }
    final view = MediaQueryData.fromView(View.of(context));
    final style =
        ref.read(settingsProvider).valueOrNull?.playerCoverStyle ??
        PlayerCoverStyle.classic;
    xyPlayerSheetOrigin = buildPlayerSheetOrigin(
      barRect: barRect,
      coverRect: coverRect,
      screen: view.size,
      statusBarTop: view.padding.top,
      style: style,
    );
  }

  /// 打开播放详情页：与详情页下滑/箭头收起共用 `/player` 路由形变
  /// 转场。转场期间忽略重复入口。
  void _openPlayer({double? dragDistance}) {
    if (_opening || !mounted) return;
    if (ref.read(playerProvider).current == null) return;
    setState(() => _opening = true);
    _prepareOrigin();
    final origin = xyPlayerSheetOrigin;
    final initialProgress = dragDistance != null && origin != null
        ? (dragDistance / math.max(origin.barRect.top, 1)).clamp(0.0, 1.0)
        : null;
    // 看门狗：正常路径下路由 install 后 xyPlayerSheetRouteRef 立即可用，
    // 400ms 足够判定；到点仍没有存活路由说明这次展开没成功，复位标记，
    // 让播放栏回到可点击的常态（而不是永久隐藏 + 壳层冻结卡死）。
    _openGuardTimer?.cancel();
    _openGuardTimer = Timer(const Duration(milliseconds: 400), () {
      final route = xyPlayerSheetRouteRef;
      if (route != null && route.isActive) return;
      healPlayerSheetGlobals();
      if (!mounted) {
        _opening = false;
        return;
      }
      setState(() => _opening = false);
    });
    Future<Object?>? pushing;
    try {
      pushing = context.push('/player', extra: initialProgress);
    } catch (error, stack) {
      _recoverOpenFailure(error, stack);
      return;
    }
    unawaited(
      pushing
          .then<void>((_) {}, onError: (Object error, StackTrace stack) {
            _recoverOpenFailure(error, stack);
          })
          .whenComplete(() {
            _openGuardTimer?.cancel();
            // 收起动画结束（路由 pop 完成）后才恢复显示播放栏本体。
            if (!mounted) {
              _opening = false;
              return;
            }
            setState(() => _opening = false);
            // 路由已离场：若全局转场标记仍有残留（异常收起路径），拉回
            // 静止态，避免下一次展开带着脏标记表现异常。
            healPlayerSheetGlobals();
          }),
    );
  }

  /// 展开失败后的自愈：复位打开标记与所有形变转场全局标记。
  ///
  /// 卡住现象的根因就是这里没做兜底——`_opening` 卡在 true 时播放栏
  /// 永久隐藏且拒绝一切点击；同时 `xySheetRouteActive` / `xyPlayerSheetMorphing`
  /// 残留为 true 会让壳层被快照冻结，画面整页停更。
  void _recoverOpenFailure(Object error, StackTrace stack) {
    _openGuardTimer?.cancel();
    _opening = false;
    healPlayerSheetGlobals();
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    _openGuardTimer?.cancel();
    super.dispose();
  }

  void _onDragStart(DragStartDetails details) {
    if (_seeking) {
      _dragStartDy = null;
      return;
    }
    _dragStartDy = details.globalPosition.dy;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (_seeking) return;
    final startDy = _dragStartDy;
    if (startDy == null) return;
    final dy = startDy - details.globalPosition.dy; // 上滑为正
    if (dy <= 2) return;
    if (!_dragPushed) {
      _dragPushed = true;
      _openPlayer(dragDistance: dy);
    }
    // 面板顶边跟随手指：进度 = 上滑距离 / 栏顶边到屏幕顶的距离。
    final top = math.max(xyPlayerSheetOrigin?.barRect.top ?? 1, 1);
    final value = (dy / top).clamp(0.0, 1.0);
    final route = xyPlayerSheetRouteRef;
    if (route != null) {
      route.dragValue = value;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final pending = xyPlayerSheetRouteRef;
      if (mounted && _dragPushed && pending != null) {
        pending.dragValue = value;
      }
    });
  }

  void _onDragEnd(DragEndDetails details) {
    if (_seeking) {
      _dragStartDy = null;
      _dragPushed = false;
      return;
    }
    final startDy = _dragStartDy;
    _dragStartDy = null;
    final pushed = _dragPushed;
    _dragPushed = false;
    final dy = startDy == null ? 0.0 : startDy - details.globalPosition.dy;
    final velocity = details.primaryVelocity ?? 0;
    if (pushed) {
      final top = math.max(xyPlayerSheetOrigin?.barRect.top ?? 1, 1);
      final progress = (dy / top).clamp(0.0, 1.0);
      _finishOpeningDrag(expand: velocity < -180 || progress > 0.45);
      return;
    }
    // 未进入跟手阶段：快速上滑或拖过一栏高度都触发展开（同一 push）。
    if (velocity < -180 || dy > 64) _openPlayer();
  }

  void _onDragCancel() {
    _dragStartDy = null;
    final pushed = _dragPushed;
    _dragPushed = false;
    if (pushed) _finishOpeningDrag(expand: false);
  }

  void _finishOpeningDrag({required bool expand}) {
    void finish(XyPlayerSheetRoute<dynamic> route) {
      if (expand) {
        route.springBack();
      } else {
        route.collapseAndPop();
      }
    }

    final route = xyPlayerSheetRouteRef;
    if (route != null && route.isActive) {
      finish(route);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final pending = xyPlayerSheetRouteRef;
        if (mounted && _opening && pending != null && pending.isActive) {
          finish(pending);
        }
      });
    }
  }

  /// 进度条跳转：视频曲走视频控制器，音频曲走播放层。
  ///
  /// 音频侧 [playerProvider.seek] 内部已处理 DSP 接管时的出声侧同步 seek，
  /// 视频侧必须单独调 seekTo，否则进度条动了画面不动。
  Future<void> _seekTo(double secs, {VideoPlayerController? video}) async {
    if (!secs.isFinite || secs < 0) return;
    try {
      if (video != null) {
        if (!video.value.isInitialized) return;
        await video.seekTo(Duration(milliseconds: (secs * 1000).round()));
        return;
      }
      await ref.read(playerProvider.notifier).seek(secs);
    } catch (error) {
      // 跳转失败不弹窗：进度条自身会回落到真实进度，不打断当前播放。
      debugPrint('迷你播放栏进度跳转失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = ref.watch(
      playerProvider.select(
        (state) => (
          current: state.current,
          isPlaying: state.isPlaying,
          isLoading: state.isLoading,
          errorMessage: state.errorMessage,
          // 进度也必须订阅：单曲循环由播放器原生回绕，current 等字段不变，
          // 不订阅 position 的话底栏不会重建，循环重播后进度条停在末尾。
          position: state.position,
          duration: state.duration,
        ),
      ),
    );
    final current = player.current;
    if (current == null) return const SizedBox.shrink();

    // 视频播放时音频播放器会暂停，视频控制器自己提供进度和播放状态。
    // revision 负责在视频控制器创建/销毁时让首页底栏重新绑定。
    return ValueListenableBuilder<int>(
      valueListenable: VideoPlaybackSession.revision,
      builder: (context, _, child) {
        final video = VideoPlaybackSession.isFor(current.path)
            ? VideoPlaybackSession.controller
            : null;
        if (video == null) {
          return _buildBar(context, player, current);
        }
        return ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: video,
          builder: (context, value, child) => _buildBar(
            context,
            player,
            current,
            video: video,
            videoValue: value,
          ),
        );
      },
    );
  }

  Widget _buildBar(
    BuildContext context,
    ({
      QueueItem? current,
      bool isPlaying,
      bool isLoading,
      String? errorMessage,
      double position,
      double duration,
    })
    player,
    QueueItem current, {
    VideoPlayerController? video,
    VideoPlayerValue? videoValue,
  }) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final videoLoading =
        VideoPlaybackSession.isFor(current.path) &&
        VideoPlaybackSession.loading &&
        video == null;
    final isPlaying = videoValue?.isPlaying ?? player.isPlaying;
    final isLoading = videoLoading || (video == null && player.isLoading);
    final position = videoValue == null
        ? player.position
        : videoValue.position.inMilliseconds / 1000.0;
    final duration = videoValue == null
        ? player.duration
        : videoValue.duration.inMilliseconds / 1000.0;

    // 形变转场进行中隐藏播放栏本体：毛玻璃面板下方不再透出真实栏
    // 文字重影（过渡视觉由 morph 层的面板复刻与封面形变提供），收起
    // 动画结束（路由 pop 完成）后恢复。Opacity(0) 保留布局占位，
    // 壳层不因栏隐藏/恢复而跳动。
    // 激活态由全局 xySheetRouteActive 驱动——壳层/搜索页/在线目录页
    // 共 3 个 MiniPlayerBar 实例同步隐藏，与触发转场的实例无关；
    // 路由安装前只禁用重复操作，保留真实播放栏直至形变层接管。
    return ValueListenableBuilder<bool>(
      valueListenable: xySheetRouteActive,
      builder: (context, routeActive, _) {
        // 存活守卫：全局激活标记只在形变路由确实在栈里时才生效，
        // 残留脏标记不会把播放栏永久藏起来（用户看到「播放栏消失、
        // 点了没反应」的那种卡住）。
        final sheetAlive = xyPlayerSheetRouteRef?.isActive ?? false;
        final hidden = routeActive && sheetAlive;
        return IgnorePointer(
          ignoring: _opening || hidden,
          child: Opacity(
            opacity: hidden ? 0 : 1,
            child: GestureDetector(
      // 单击 push /player（面板自动生长）；上滑先 push 再由本手势实时
      // 驱动形变转场（面板顶边跟随手指）。
      onTap: _openPlayer,
      onVerticalDragStart: _onDragStart,
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      onVerticalDragCancel: _onDragCancel,
      child: ClipRRect(
        // 胶囊形：半径取栏高（64）的一半，左右两端为半圆。
        borderRadius: BorderRadius.circular(32),
        child: BackdropFilter.grouped(
          // 小型底栏也会在页面滚动时参与合成，降低半径避免低端手机掉帧。
          filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Container(
            height: 64,
            decoration: BoxDecoration(
              color: theme.colorScheme.surface.withValues(
                alpha: dark ? .34 : .48,
              ),
              borderRadius: BorderRadius.circular(32),
              border: Border.all(
                color: dark ? XyColors.darkBorder : XyColors.lightBorder,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.3 : 0.09),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Stack(
              children: [
                Row(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(6),
                      child: SizedBox(
                        key: _coverKey,
                        width: 50,
                        height: 50,
                        // 不按曲目换 key：换 key 会丢弃 CoverImage 的
                        // State，切歌首帧必然回到占位图。封面切换由
                        // CoverImage 内部保留上一帧交叉淡入处理。
                        child: CoverImage(
                          songPath: current.path,
                          imageUrl: resolveOnlineCoverUrl(
                            current.coverUrl,
                            current.path,
                          ),
                          width: 50,
                          height: 50,
                          radius: 25,
                          icon: Icons.music_note_rounded,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            // 歌手名拼进标题行，保证副行滚动歌词时歌手名仍可见。
                            current.artist.isEmpty
                                ? current.title
                                : '${current.title} - ${current.artist}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          if (player.errorMessage != null)
                            Text(
                              player.errorMessage!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: theme.colorScheme.error,
                              ),
                            )
                          else
                            RepaintBoundary(
                              child: MiniBarLyrics(item: current),
                            ),
                        ],
                      ),
                    ),
                    PlayerButton(
                      primary: true,
                      icon: isLoading
                          ? Icons.hourglass_top_rounded
                          : isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      label: isLoading
                          ? '加载中'
                          : isPlaying
                          ? '暂停'
                          : '播放',
                      onTap: isLoading
                          ? () {}
                          : video != null
                          ? () {
                              if (video.value.isPlaying) {
                                unawaited(video.pause());
                              } else {
                                unawaited(video.play());
                              }
                            }
                          : () => ref.read(playerProvider.notifier).toggle(),
                    ),
                    PlayerButton(
                      icon: Icons.queue_music_rounded,
                      label: '播放队列',
                      onTap: () => showQueueSheet(context, ref),
                    ),
                    const SizedBox(width: 3),
                  ],
                ),
                Align(
                  alignment: Alignment.bottomLeft,
                  // 进度条随 position 流（80~120ms）重绘：RepaintBoundary
                  // 把重绘伤害局限在本层，避免连带玻璃层每 tick 重新采样。
                  child: RepaintBoundary(
                    child: MiniPlayerProgress(
                      position: position,
                      duration: duration,
                      onSeekStart: () {
                        if (_seeking || !mounted) return;
                        setState(() => _seeking = true);
                      },
                      onSeekEnd: () {
                        // dispose 阶段的复位会延后到下一帧，父级可能已经没了。
                        if (!_seeking || !mounted) return;
                        setState(() => _seeking = false);
                      },
                      onSeek: (secs) => _seekTo(secs, video: video),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
            ),
          ),
        );
      },
    );
  }
}

/// 迷你播放进度条：也供详情页形变转场的栏内容复刻层复用。
///
/// 传 [onSeek] 即变成可调进度条（点击跳转 + 横向拖动跳转）；不传则保持
/// 原来的纯展示形态——形变转场的复刻层只要视觉，绝不能在转场中途抢手势。
class MiniPlayerProgress extends StatefulWidget {
  const MiniPlayerProgress({
    super.key,
    required this.position,
    required this.duration,
    this.onSeek,
    this.onSeekStart,
    this.onSeekEnd,
  });

  final double position;
  final double duration;

  /// 跳转回调，参数为目标秒数。为 null 表示只展示、不可交互。
  final Future<void> Function(double secs)? onSeek;

  /// 拖动开始 / 结束：外层「上滑展开播放页」手势据此让位。
  final VoidCallback? onSeekStart;
  final VoidCallback? onSeekEnd;

  /// 可交互时的触摸命中高度。
  ///
  /// 视觉条只有 2dp，必须给手指留垂直余量；但底栏只有 64dp 高、右侧按钮
  /// 压到 y≈58，所以命中带只取底部 12dp，与按钮的重叠压到最小。
  static const double hitHeight = 12;

  @override
  State<MiniPlayerProgress> createState() => _MiniPlayerProgressState();
}

class _MiniPlayerProgressState extends State<MiniPlayerProgress> {
  /// 拖动中的目标比例：拖动期间盖住播放进度，松手才真正提交。
  double? _dragFraction;

  /// 松手后到播放层真正到位之间的过渡比例。
  ///
  /// seek 是异步的（DSP 接管曲目还要重建拉流），如果松手即回落真实进度，
  /// 进度条会先弹回旧位置再跳到目标，肉眼可见地抖一下。这里用 700ms 的
  /// 乐观显示兜住这段空窗，真实进度追上后自然接管。
  double? _pendingFraction;
  Timer? _pendingTimer;

  bool get _interactive => widget.onSeek != null && widget.duration > 0;

  @override
  void dispose() {
    _pendingTimer?.cancel();
    // 拖动中途整条进度条被换掉（切歌、时长归零、栏被隐藏）：父级的
    // 「拖动中」标记必须复位，否则播放栏的「上滑展开」手势会被永久关死。
    // 延到下一帧再通知，避开子树销毁阶段触发父级 setState。
    final notify = widget.onSeekEnd;
    if (notify != null && _dragFraction != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => notify());
    }
    super.dispose();
  }

  double _fractionOf(double dx, double inset, double trackWidth) {
    if (trackWidth <= 0) return 0;
    return ((dx - inset) / trackWidth).clamp(0.0, 1.0);
  }

  void _onSeekStartAt(double fraction) {
    widget.onSeekStart?.call();
    setState(() => _dragFraction = fraction);
  }

  void _onSeekUpdateAt(double fraction) {
    setState(() => _dragFraction = fraction);
  }

  void _onSeekCancel() {
    if (_dragFraction == null) return;
    setState(() => _dragFraction = null);
    widget.onSeekEnd?.call();
  }

  void _commit(double? fraction) {
    final target = fraction ?? _dragFraction;
    if (target == null) return;
    final wasDragging = _dragFraction != null;
    _pendingTimer?.cancel();
    setState(() {
      _dragFraction = null;
      _pendingFraction = target;
    });
    _pendingTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      setState(() => _pendingFraction = null);
    });
    if (wasDragging) widget.onSeekEnd?.call();
    unawaited(widget.onSeek!(target * widget.duration));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (!_interactive) {
      // 纯展示形态（形变转场复刻层）：保持原样，2dp 高亮进度。
      return FractionallySizedBox(
        widthFactor: safeMiniPlayerProgress(widget.position, widget.duration),
        child: Container(
          height: 2,
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      );
    }

    final live = safeMiniPlayerProgress(widget.position, widget.duration);
    final dragging = _dragFraction != null;
    var progress = dragging ? _dragFraction! : live;
    final pending = _pendingFraction;
    // 真实进度已经追上目标（差值 <1%）就交还给真实值，不再压着。
    if (!dragging && pending != null && (live - pending).abs() > 0.01) {
      progress = pending;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        // 四角圆角半径较大，进度条两端贴边会被裁成缺口，左右各留一点。
        const inset = 6.0;
        final trackWidth = math.max(width - inset * 2, 0.0);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          // 点击路径刻意不碰 _seeking：点击与拖动共用同一根指针，若 onTapDown
          // 就置位，拖动胜出时先到的 onTapCancel 会把标记复位，外层上滑手势
          // 立刻复活，拖到一半把播放页拉起来。所以只有真正的拖动才置位。
          onTapUp: (details) => _commit(
            _fractionOf(details.localPosition.dx, inset, trackWidth),
          ),
          onHorizontalDragStart: (details) => _onSeekStartAt(
            _fractionOf(details.localPosition.dx, inset, trackWidth),
          ),
          onHorizontalDragUpdate: (details) => _onSeekUpdateAt(
            _fractionOf(details.localPosition.dx, inset, trackWidth),
          ),
          onHorizontalDragEnd: (_) => _commit(null),
          onHorizontalDragCancel: _onSeekCancel,
          child: SizedBox(
            width: width,
            height: MiniPlayerProgress.hitHeight,
            child: CustomPaint(
              painter: _MiniProgressPainter(
                progress: progress,
                color: scheme.primary,
                // 底轨用高光色而非纯黑：底栏是玻璃层，黑轨在深色封面上会消失。
                trackColor: scheme.onSurface.withAlpha(41),
                dragging: dragging,
                inset: inset,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 迷你进度条画笔：底轨 + 已播段 + 拖动时的抓点。
class _MiniProgressPainter extends CustomPainter {
  _MiniProgressPainter({
    required this.progress,
    required this.color,
    required this.trackColor,
    required this.dragging,
    required this.inset,
  });

  final double progress;
  final Color color;
  final Color trackColor;
  final bool dragging;
  final double inset;

  @override
  void paint(Canvas canvas, Size size) {
    // 拖动时条子加粗，手指压在底部 12dp 里也能看清当前落点。
    final barHeight = dragging ? 4.0 : 2.0;
    final top = size.height - barHeight;
    final width = math.max(size.width - inset * 2, 0.0);
    final radius = Radius.circular(barHeight);

    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(inset, top, width, barHeight), radius),
      Paint()..color = trackColor,
    );

    final filled = width * progress.clamp(0.0, 1.0);
    if (filled > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(inset, top, filled, barHeight), radius),
        Paint()..color = color,
      );
    }

    if (dragging) {
      final cx = (inset + filled).clamp(inset + 5, inset + width - 5);
      canvas.drawCircle(
        Offset(cx, top + barHeight / 2),
        5,
        Paint()..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(_MiniProgressPainter old) =>
      old.progress != progress ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.dragging != dragging ||
      old.inset != inset;
}

/// 播放栏圆形操作按钮：也供详情页形变转场的栏内容复刻层复用。
class PlayerButton extends StatelessWidget {
  const PlayerButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final color = primary
        ? Theme.of(context).colorScheme.primary
        : Colors.transparent;
    return Semantics(
      button: true,
      label: label,
      child: InkResponse(
        onTap: onTap,
        radius: 24,
        child: SizedBox(
          width: 44,
          height: 52,
          child: Center(
            child: Container(
              width: primary ? 34 : 32,
              height: primary ? 34 : 32,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              child: Icon(
                icon,
                size: primary ? 22 : 23,
                color: primary
                    ? Colors.white
                    : Theme.of(context).colorScheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底栏迷你歌词：随播放进度滚动显示当前歌词行。
/// 歌手名已并入标题行（歌曲名 - 歌手名）始终显示；本行跟随迷你歌词
/// 字号设置，单行显示、超出省略号截断，无歌词（含插件歌曲未内嵌歌词）
/// 时显示「暂无歌词」占位。也供详情页形变转场的栏内容复刻层复用。
class MiniBarLyrics extends ConsumerWidget {
  const MiniBarLyrics({super.key, required this.item});

  final QueueItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 跟随迷你歌词字号设置；底栏高度有限（64dp，标题行外仅余约 29dp），
    // 上限收紧到 15 防止撑破布局。
    final fontSize =
        (ref.watch(
                  settingsProvider.select(
                    (s) => s.valueOrNull?.miniLyricFontSize,
                  ),
                ) ??
                11.0)
            .clamp(10.0, 15.0);
    final embedded = item.lyricsRaw?.trim() ?? '';
    final AsyncValue<List<LyricLine>> lyrics;
    if (embedded.isNotEmpty) {
      lyrics = ref.watch(embeddedLyricsProvider(embedded));
    } else if (item.pluginId == null) {
      lyrics = ref.watch(songLyricsProvider(item.path));
    } else {
      lyrics = const AsyncData(<LyricLine>[]);
    }
    const fallback = '暂无歌词';
    // 歌词偏移与居中歌词页同源（同一份持久化），偏移一改两处同时生效。
    final offsetTenths =
        ref.watch(lyricsOffsetTenthsProvider(item.path)).valueOrNull ?? 0;
    // 活动行与居中歌词页共用 [lyricActiveIndexAt]：同一行轴、同一播放位置、
    // 同一歌词偏移，换行发生在同一个进度 tick 上，不会出现「底栏先换行、
    // 居中歌词还停在上一行」。用 select 返回索引，10Hz 的进度刷新只在换行
    // 时触发本组件重建。
    final data = lyrics.valueOrNull;
    var active = 0;
    if (data != null && data.isNotEmpty) {
      active = ref.watch(
        playerProvider.select(
          (state) => lyricActiveIndexAt(
            data,
            state.position,
            offsetTenths: offsetTenths,
          ),
        ),
      );
    }
    var lineTime = -1.0;
    var text = lyrics.when(
      // 加载期间保持空白占位，避免「暂无歌词」与歌词间的占位闪烁。
      loading: () => ' ',
      error: (_, _) => fallback,
      data: (lines) {
        if (lines.isEmpty) return fallback;
        lineTime = lines[active].time;
        final line = lines[active].text.trim();
        return line.isEmpty ? fallback : line;
      },
    );
    if (text == fallback) lineTime = -1.0;
    return AnimatedSwitcher(
      // 与居中歌词同一 tick 换行，过渡只做一次短交叉淡入即可；过长会让
      // 底栏文字看起来比居中歌词「慢半拍」。
      duration: const Duration(milliseconds: 150),
      child: Text(
        text,
        key: ValueKey('bar:${item.path}:$lineTime'),
        // 单行显示，超出部分省略号截断，保证底栏高度稳定。
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: fontSize,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
