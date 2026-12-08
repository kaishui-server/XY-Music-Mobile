import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 预测性返回（predictive back）开关的全局镜像。
///
/// 路由的 transitionsBuilder 无法访问 WidgetRef，与
/// [xyPageTransitionMode] 一样由根组件（app.dart）在设置加载/变化时写入。
/// 关闭时路由层不再向系统注册手势监听，侧滑退回系统默认的「直接返回」。
bool xyPredictiveBackEnabled = true;

/// 预测性返回松手后的补间路由。系统会在 commit/cancel 回调刚触发时关闭
/// `popGestureInProgress`，但路由动画仍在从当前手势进度继续运行。保留这个
/// 引用可以让转场继续使用跟手位移，避免松手瞬间切回普通页面动画而重播。
PageRoute<dynamic>? xyPredictiveBackSettlingRoute;

/// 系统是否具备预测性返回能力。
///
/// 只有 Android 14（API 34）起，系统才会把侧滑的跟手进度通过
/// `SystemChannels.backGesture` 逐帧上报给 Flutter；低版本系统侧滑只产生
/// 一次「返回」按键事件，走不到这里的跟手链路。iOS 的屏幕边缘返回由
/// Cupertino 路由自身处理（XY 已全局关闭整页路由动画），不经过该通道。
bool get xyPredictiveBackSupported =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// 参考桌面端 CurrentMusicX 的 PredictiveBackOptIn 做的 Flutter 侧接入。
///
/// 工作方式（与 Flutter 内置 PredictiveBackPageTransitionsBuilder 同源，
/// 但不替换页面转场、只借用路由的跟手驱动能力）：
/// 1. 注册为 [WidgetsBindingObserver]，接管系统上报的返回手势四分事件
///    （start / update / cancel / commit）；
/// 2. 把系统进度换算成路由动画值（`1 - progress`）写入路由控制器，于是
///    XY 自己的转场（[xyPageTransition]）在手指移动过程中逐帧重算，形成
///    「跟手预览上一页」；
/// 3. 松手后由路由控制器自行补间：commit 走正常反向转场并 pop，cancel
///    回弹到原位。
///
/// 只有「当前栈顶且允许被手势弹出」的路由返回 true 接管事件，其余路由
/// 一律放行，避免多层路由同时抢事件。
class XyPredictiveBackScope extends StatefulWidget {
  const XyPredictiveBackScope({super.key, required this.child});

  final Widget child;

  @override
  State<XyPredictiveBackScope> createState() => _XyPredictiveBackScopeState();
}

/// 系统上报进度的抖动抑制器。
///
/// 系统侧滑的 progress 由触摸采样换算而来，实测带两类噪声：
/// 1. 偶发单帧回退（手指微撤、采样重排），会让控制器值往回跳，画面上
///    就是「页面弹一下又退回去」的毛刺；
/// 2. 亚像素抖动（相邻帧差值 < 0.2%），写进控制器只会白白触发一次
///    build + 光栅化。
///
/// 前者按比例衰减后写入（保留真实回撤的手感，只压毛刺），后者直接丢弃。
class XyBackProgressFilter {
  /// 有效变化阈值：小于该值的帧视为抖动，不写入控制器。
  static const double _kNoiseFloor = 0.002;

  /// 回退帧的保留比例：真实回撤保留 35%，其余视为采样噪声吃掉。
  static const double _kReversalKeep = 0.35;

  double _value = 0;

  /// 当前已采纳的进度（0 = 起始，1 = 完全退出）。
  double get value => _value;

  void reset() => _value = 0;

  double apply(double raw) {
    var next = raw.clamp(0.0, 1.0);
    if (next < _value) {
      final rewind = _value - next;
      next = _value - rewind * _kReversalKeep;
    }
    if ((next - _value).abs() < _kNoiseFloor) return _value;
    _value = next;
    return _value;
  }
}

class _XyPredictiveBackScopeState extends State<XyPredictiveBackScope>
    with WidgetsBindingObserver {
  PageRoute<dynamic>? _route;

  /// 本次手势的进度平滑器。
  final XyBackProgressFilter _filter = XyBackProgressFilter();

  /// 是否已把本路由的 overlay 条目降级为非不透明。
  bool _opaqueLowered = false;

  /// 各 overlay 条目在手势开始前的原始不透明性，用于精确还原。
  List<bool>? _originalOpaque;

  /// 本次手势处于「吸收模式」：路由已在上一次返回的退出动画中
  /// （pop 已提交、`popGestureInProgress` 因导航器级用户手势标记仍为
  /// true）。此时只接管手势本身，不驱动、不 pop——否则 binding 的
  /// 空 claimant 兜底会 `handlePopRoute()` 把下一层路由弹掉，表现为
  /// 一次返回手势连退两页。
  bool _absorbingGesture = false;

  /// 本次手势是否已走过 commit：部分 ROM 在 commit 之后还会补发一次
  /// cancel（同一手势的重复回调），若不拦截，框架的 cancel 处理
  /// （`_handleDragEnd(animateForward: true)`）会把正处退出动画中的
  /// 路由控制器 forward 回 1，路由永远到不了 dismissed（卡屏）。
  bool _gestureCommitted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    _route = route is PageRoute<dynamic> ? route : null;
  }

  /// 本次手势是否该由当前路由接管：必须仍在栈顶，且没有被 PopScope、
  /// 内部 pop 拦截等条件否决（复用 Flutter 自身的 popGestureEnabled 判定，
  /// 与系统侧滑语义保持一致）。
  bool get _canTakeOver {
    final route = _route;
    if (route == null) return false;
    // 系统可能在快速侧滑时还没来得及更新 popGestureEnabled。只要当前路由
    // 仍在栈顶且存在上一页，就提前接管，保证快速返回也能进入跟手动画。
    return route.isCurrent && route.navigator?.canPop() == true;
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    // 按钮触发的返回（导航栏返回键、Android 13 及以下的侧滑）不参与跟手。
    if (backEvent.isButtonEvent || !_canTakeOver) return false;
    final route = _route!;
    if (route.popGestureInProgress) {
      // 路由已在上一次返回的退出动画中：只接管吸收本次手势（让 binding
      // 的 claimant 列表非空，阻断其 `handlePopRoute()` 兜底把下一层
      // 路由弹掉），不驱动控制器、不再 pop，让退出动画自行播完。
      _absorbingGesture = true;
      _gestureCommitted = false;
      return true;
    }
    _absorbingGesture = false;
    _gestureCommitted = false;
    _filter
      ..reset()
      ..apply(backEvent.progress);
    // 参照 CurrentMusicX「源页面永不离场」的做法：跟手期间把本路由的
    // overlay 条目临时降级为非不透明，让下一层页面真正参与绘制。
    // 不这么做的话，本页往右让出的缝隙里没有内容——铺的是导航器底色，
    // 这就是「返回时没有背景」的根因（普通页面路由是不透明的）。
    _lowerOverlayOpaque();
    route.handleStartBackGesture(progress: 1 - backEvent.progress);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    // 吸收模式：不驱动正处退出动画中的路由控制器。
    if (_absorbingGesture) return;
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    final progress = _filter.apply(backEvent.progress);
    route.handleUpdateBackGestureProgress(progress: 1 - progress);
  }

  @override
  void handleCancelBackGesture() {
    // 吸收模式 / commit 已处理过（ROM 补发的重复回调）：吞掉，避免
    // 框架把退出动画中的控制器 forward 回全屏。
    if (_absorbingGesture) {
      _absorbingGesture = false;
      return;
    }
    if (_gestureCommitted) return;
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    _keepPredictiveTransitionDuringSettle(route);
    route.handleCancelBackGesture();
    // 回弹期间仍需看到下一层页面（本页正从半途滑回全屏），落定后再还原
    // 不透明性，避免常驻的双层绘制。
    _restoreOverlayOpaqueWhenSettled();
  }

  @override
  void handleCommitBackGesture() {
    if (_absorbingGesture) {
      _absorbingGesture = false;
      _gestureCommitted = true;
      return;
    }
    if (_gestureCommitted) return;
    _gestureCommitted = true;
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    _keepPredictiveTransitionDuringSettle(route);
    route.handleCommitBackGesture();
    // 提交后路由随即出栈，overlay 条目随路由销毁一并移除，无需还原。
  }

  /// 把本路由的 overlay 条目暂时降级为非不透明，让下一层页面加入绘制。
  ///
  /// [OverlayEntry.opaque] 只影响 Overlay 的绘制裁剪，不改变任何布局，
  /// 手势开始时改一次即可。这里先记录原始值：播放详情页路由本身就是
  /// `opaque: false`（要持续采样其下的壳层做毛玻璃），交还时不能一律
  /// 恢复成 true，否则详情页背景会永久失去采样源。
  void _lowerOverlayOpaque() {
    final route = _route;
    if (route == null || _opaqueLowered) return;
    _originalOpaque = <bool>[for (final entry in route.overlayEntries) entry.opaque];
    for (final entry in route.overlayEntries) {
      if (entry.opaque) entry.opaque = false;
    }
    _opaqueLowered = true;
  }

  /// 按手势开始前记录的原状还原各 overlay 条目的不透明性。
  void _restoreOverlayOpaque() {
    final route = _route;
    final original = _originalOpaque;
    _originalOpaque = null;
    _opaqueLowered = false;
    if (route == null || original == null) return;
    final entries = route.overlayEntries;
    final count = entries.length < original.length
        ? entries.length
        : original.length;
    for (var i = 0; i < count; i++) {
      if (entries[i].opaque != original[i]) entries[i].opaque = original[i];
    }
  }

  /// 取消手势后，等回弹动画落定再还原不透明性。
  void _restoreOverlayOpaqueWhenSettled() {
    final anim = _route?.animation;
    if (anim == null) return;
    void listener(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      anim.removeStatusListener(listener);
      _restoreOverlayOpaque();
    }

    if (anim.status == AnimationStatus.completed) {
      _restoreOverlayOpaque();
      return;
    }
    anim.addStatusListener(listener);
  }

  void _keepPredictiveTransitionDuringSettle(PageRoute<dynamic> route) {
    xyPredictiveBackSettlingRoute = route;
    final animation = route.animation;
    if (animation == null) return;

    void onStatus(AnimationStatus status) {
      if (status != AnimationStatus.completed &&
          status != AnimationStatus.dismissed) {
        return;
      }
      animation.removeStatusListener(onStatus);
      if (identical(xyPredictiveBackSettlingRoute, route)) {
        xyPredictiveBackSettlingRoute = null;
      }
    }

    animation.addStatusListener(onStatus);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    if (identical(xyPredictiveBackSettlingRoute, _route)) {
      xyPredictiveBackSettlingRoute = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    // 兜底：手势被异常中断（路由重建、父级销毁）时还原不透明性，
    // 避免该路由此后一直以双层方式绘制。
    _restoreOverlayOpaque();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
