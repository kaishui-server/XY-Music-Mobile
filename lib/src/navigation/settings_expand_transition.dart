import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../ui/xy_surface.dart';
import 'animated_page_route.dart' show XyStableRouteTransition;
import 'predictive_back.dart';

/// 设置项 → 子页面的「卡片展开」转场时长：正向 620ms、反向 460ms，
/// 缓动 FastOutSlowIn（对齐 CurrentMusicX 的 PageContainerTransform：
/// 展开 600ms / 收起 460ms）。
const xySettingsExpandDuration = Duration(milliseconds: 620);
const xySettingsExpandReverseDuration = Duration(milliseconds: 460);

/// 设置项被点击时的源行快照：转场从该行的矩形生长为整页。
@immutable
class SettingsExpandOrigin {
  const SettingsExpandOrigin({required this.rect, required this.radius});

  /// 源行在屏幕坐标系中的矩形（转场起点）。
  final Rect rect;

  /// 源行圆角：随展开进度收平到 0。
  final double radius;
}

/// 源行快照登记表：入口行被点击时写入，设置子页面构建时取走。
///
/// 深链直达、搜索直达或从别处进入设置子页面时快照为空，路由层
/// （routes.dart 的 `_settingsExpandPage`）据此回退到全局页面切换动画。
class SettingsExpandOriginRegistry {
  SettingsExpandOriginRegistry._();

  static SettingsExpandOrigin? _pending;
  static int _pendingAt = 0;

  /// 登记起点时用户所在的页面（`matchedLocation`）。
  ///
  /// go_router 导航时会把**整条匹配链**的 pageBuilder 全部重跑一遍，且父页
  /// 先于子页构建，两者的 `GoRouterState` 都还能拿到旧的 `uri`——单看页面
  /// 自己的 state 无法判断"谁是本次导航的落点"。因此在点击时用 Router 当前
  /// 配置记下来源页，构建时只要 `matchedLocation` 等于来源页，就说明这一页
  /// 是被顺带重跑的父页。
  static String? _pendingSource;

  /// 快照有效期：点击到路由构建之间正常只有几毫秒，超时即视为陈旧数据，
  /// 避免"点了会弹层的行"留下的快照被后续无关导航误用。
  static const int _ttlMs = 1500;

  static int get _now => DateTime.now().millisecondsSinceEpoch;

  /// 记录 [context] 对应渲染对象的屏幕矩形作为展开起点。
  static void capture(BuildContext context, {double radius = 18}) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    final size = renderObject.size;
    if (size.width <= 1 || size.height <= 1) return;
    _pending = SettingsExpandOrigin(
      rect: renderObject.localToGlobal(Offset.zero) & size,
      radius: radius,
    );
    _pendingAt = _now;
    _pendingSource = GoRouter.maybeOf(
      context,
    )?.routerDelegate.currentConfiguration.uri.path;
  }

  static void _clearPending() {
    _pending = null;
    _pendingSource = null;
  }

  /// 取走快照（消费即清空）；不存在或已陈旧时返回 null。
  ///
  /// 有效快照同时写入 [_active]：根页的挖洞裁剪（见
  /// [xySettingsRootCoverTransition]）需要与详情页同一个矩形，而 take()
  /// 只会被详情页调用一次，根页只能事后读取。陈旧 / 缺失时同步清空，
  /// 避免上一次展开的矩形被无关导航误用。
  static SettingsExpandOrigin? take() {
    final origin = _pending;
    _clearPending();
    if (origin == null) {
      _active = null;
      return null;
    }
    final age = _now - _pendingAt;
    if (age < 0 || age > _ttlMs) {
      _active = null;
      return null;
    }
    _active = origin;
    _activeAt = _now;
    return origin;
  }

  /// 本次导航进入的页面专用的取起点入口。
  ///
  /// 判定规则：页面自己的 `matchedLocation` 只要不等于 [capture] 时记录的
  /// 来源页，就说明它是这次导航要进入的新页面；等于来源页的则一定是被
  /// go_router 顺带重跑一遍的父页（账号根页 / 设置根页），只做被覆盖方，
  /// 既不能消费起点，也不写 [_active]。
  ///
  /// 早前按「`state.uri.path == state.matchedLocation`」判断叶子页的做法不可
  /// 靠：导航构建期间父页与子页拿到的 `uri` 都是旧地址，父页会被误判成落点
  /// 并把起点取走，真正的子页只能退回全局转场，同时父页已按展开矩形挖洞，
  /// 两层转场叠加——这正是账号子页动画错乱的原因。
  static SettingsExpandOrigin? claimForNavigation(GoRouterState state) {
    final pending = _pending;
    if (pending == null) return null;
    final source = _pendingSource;
    if (source != null && source == state.matchedLocation) return null;
    final age = _now - _pendingAt;
    if (age < 0 || age > _ttlMs) {
      _clearPending();
      return null;
    }
    _clearPending();
    _active = pending;
    _activeAt = _now;
    return pending;
  }

  /// 落点是普通页时丢弃尚未被消费的起点。
  ///
  /// 父页不再抢起点后，若这次导航落在普通页（`/account/cloud-sync/cloud-data`
  /// 这类），就没有任何页面会消费它，必须当场丢弃，否则 [_ttlMs] 窗口内的
  /// 下一次无关导航可能误用这次点击的矩形。
  static void discardPendingForNavigation(GoRouterState state) {
    if (_pending == null) return;
    final source = _pendingSource;
    if (source != null && source == state.matchedLocation) return;
    _clearPending();
  }

  /// 当前生效的展开起点：由 [claimForNavigation] / [take] 写入，根页挖洞
  /// 裁剪读取，覆盖转场从正数归零（详情页完全收尾）时清空。
  ///
  /// 带有效期兜底，但只在「当前没有覆盖转场在跑」时生效（[_lastCoverProgress]
  /// 为 0）：起点被认领后如果根本没有页面去播覆盖转场（落点页的父页不是
  /// 一级页），陈旧矩形不能让之后每一次无关渲染都按它挖洞。详情页展开
  /// 停留期间覆盖进度恒为 1，此时绝不能过期，否则收起阶段根页拿不到矩形、
  /// 文字会透过透明的详情页叠在一起。
  static SettingsExpandOrigin? get active {
    final origin = _active;
    if (origin == null) return null;
    if (_lastCoverProgress <= 0 && _now - _activeAt > _ttlMs) {
      _active = null;
      return null;
    }
    return origin;
  }

  static SettingsExpandOrigin? _active;
  static int _activeAt = 0;

  /// 根页上一帧上报的覆盖进度（见 [updateCoverProgress]）。
  static double _lastCoverProgress = 0;

  /// 根页每帧上报覆盖它的详情页转场进度；进度**从正数归零**（转场完全
  /// 收尾）时清空生效起点。
  ///
  /// 不能见 0 就清：详情页刚 push 的首帧 secondaryAnimation 同样是 0，
  /// 无脑清会把 [take] 刚写入的起点抹掉——展开期表现为「碰巧」没事
  /// （origin 为 null 走旧的显隐口径），收起阶段根页就拿不到矩形、退回
  /// 整页绘制，文字透过透明的详情页叠在一起（文字重叠复现的根因）。
  static void updateCoverProgress(double value) {
    if (value <= 0) {
      if (_lastCoverProgress > 0) {
        _active = null;
      }
      _lastCoverProgress = 0;
      return;
    }
    _lastCoverProgress = value;
  }
}

/// 设置子页面的「页面展开」转场：源行矩形在 [xySettingsExpandDuration] 内
/// 生长为全屏、圆角收平，收起为完全倒序。
///
/// 过渡内容就是**详情页本体**（设置项 + 背景）——不做内容淡入淡出窗口，
/// 页面直接参与矩形的生长 / 收缩。卡片形态只存在于贴近设置条目的首尾：
/// 刚要展开时是一个带源行圆角的小矩形视口（卡片观感），随着进度推进矩形
/// 迅速放大为整页；收起对称，末段缩回源行大小。
///
/// 矩形之外什么都不画（下层根页按同一矩形做互补挖洞裁剪，见
/// [xySettingsRootCoverTransition]），两层拼起来就是完整的 container
/// transform：根页被矩形覆盖的部分让位给详情页，矩形缩到哪根页就露出
/// 到哪。壳层浮层（自定义底栏、迷你播放条）绘制在导航器之上，不归本
/// 转场管，始终保持显示。
///
/// 缺少起点快照时不会走到这里：路由层（routes.dart 的 `_settingsExpandPage`）
/// 会直接回退到全局「页面切换动画」。
Widget xySettingsExpandTransition(
  BuildContext context,
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
  SettingsExpandOrigin? origin,
) {
  final route = ModalRoute.of(context);
  final pageTransition = XyStableRouteTransition(
    animation: animation,
    child: RepaintBoundary(child: child),
    builder: (context, child) {
      final page = child!;
      // 落定后裸返回页面本体：不再保留裁剪层，既省掉常驻重绘，也从结构上
      // 保证不会遮挡点击。
      if (animation.value >= 1) return page;
      final t = Curves.fastOutSlowIn.transform(animation.value.clamp(0.0, 1.0));
      return LayoutBuilder(
        builder: (context, constraints) {
          final full = Offset.zero & constraints.biggest;
          // 无快照时的兜底起点（防御性分支，正常不会命中）：屏幕中上部
          // 一块卡片尺寸矩形，避免退化成"从 0 面积生长"的怪异观感。
          final startRect =
              origin?.rect ??
              Rect.fromCenter(
                center: Offset(full.width / 2, full.height * .42),
                width: full.width - 32,
                height: 56,
              );
          final rect = Rect.lerp(startRect, full, t) ?? full;
          // 圆角只用源行圆角，随展开进度收平到整页。
          final radius = (origin?.radius ?? 18) * (1 - t);
          // 详情页本体随矩形裁剪：矩形之内是页面（设置项 + 背景），
          // 矩形之外什么都不画，留给根页露出。
          return ClipPath(
            clipper: _ExpandingRectClipper(rect: rect, radius: radius),
            child: XyRouteBackground(child: page),
          );
        },
      );
    },
  );
  if (route is PageRoute<dynamic> &&
      xyPredictiveBackEnabled &&
      xyPredictiveBackSupported) {
    return XyPredictiveBackScope(child: pageTransition);
  }
  return pageTransition;
}

/// 设置根页被展开详情页覆盖时的二级转场：按同一矩形做**挖洞互补裁剪**——
/// 矩形之外绘制根页（作为卡片缩回的落点，矩形缩到哪就露出到哪），矩形之内
/// 留给详情页（本页在该区域不绘制，避免两层设置项文字叠加）。
///
/// 收尾处理：覆盖进度从正数归零（详情页转场完全收尾）时清空生效起点；
/// 被普通页面覆盖（无展开起点）时维持旧的显隐口径（展开中隐藏、收起露出）。
Widget xySettingsRootCoverTransition(
  BuildContext context,
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
) {
  final route = ModalRoute.of(context);
  return AnimatedBuilder(
    animation: secondaryAnimation,
    child: child,
    builder: (context, child) {
      final secondary = secondaryAnimation;
      // 每帧上报覆盖进度：进度从正数归零（详情页转场完全收尾）时清空
      // 生效起点（见 [SettingsExpandOriginRegistry.updateCoverProgress]
      // 的注释——首帧不能清，否则收起阶段拿不到矩形）。
      SettingsExpandOriginRegistry.updateCoverProgress(secondary.value);
      if (secondary.value <= 0) {
        return child!;
      }
      final origin = SettingsExpandOriginRegistry.active;
      // 非展开覆盖（普通页面盖在设置根页上）：布尔阶跃显隐——0 值时 Opacity
      // 直接跳过绘制，不产生每帧 saveLayer 的合成开销。
      if (origin == null) {
        if (route?.popGestureInProgress == true) return child!;
        final hidden =
            secondary.status == AnimationStatus.forward || secondary.value >= 1;
        return Opacity(opacity: hidden ? 0.0 : 1.0, child: child);
      }
      final t = Curves.fastOutSlowIn.transform(secondary.value.clamp(0.0, 1.0));
      return LayoutBuilder(
        builder: (context, constraints) {
          final full = Offset.zero & constraints.biggest;
          final rect = Rect.lerp(origin.rect, full, t) ?? full;
          final radius = origin.radius * (1 - t);
          // 已完全覆盖（矩形=全屏）时挖洞为空，本页自然不绘制，无需特判。
          return ClipPath(
            clipper: _HoleRoundedRectClipper(rect: rect, radius: radius),
            child: child,
          );
        },
      );
    },
  );
}

/// 按插值矩形 + 圆角裁剪展开容器（矩形**之内**）。
class _ExpandingRectClipper extends CustomClipper<Path> {
  const _ExpandingRectClipper({required this.rect, required this.radius});

  final Rect rect;
  final double radius;

  @override
  Path getClip(Size size) {
    // 圆角收平到 0 之后用直边矩形裁剪，省掉圆角路径的栅格化开销。
    if (radius <= .5) return Path()..addRect(rect);
    final effective = radius.clamp(0.0, rect.shortestSide / 2);
    return Path()
      ..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(effective)));
  }

  @override
  bool shouldReclip(_ExpandingRectClipper oldClipper) =>
      oldClipper.rect != rect || oldClipper.radius != radius;
}

/// 全屏挖去圆角矩形（矩形**之外**）：根页互补裁剪用。
class _HoleRoundedRectClipper extends CustomClipper<Path> {
  const _HoleRoundedRectClipper({required this.rect, required this.radius});

  final Rect rect;
  final double radius;

  @override
  Path getClip(Size size) {
    final outer = Path()..addRect(Offset.zero & size);
    final effective = radius.clamp(0.0, rect.shortestSide / 2);
    final hole = radius <= .5
        ? (Path()..addRect(rect))
        : (Path()..addRRect(
            RRect.fromRectAndRadius(rect, Radius.circular(effective)),
          ));
    return Path.combine(PathOperation.difference, outer, hole);
  }

  @override
  bool shouldReclip(_HoleRoundedRectClipper oldClipper) =>
      oldClipper.rect != rect || oldClipper.radius != radius;
}
