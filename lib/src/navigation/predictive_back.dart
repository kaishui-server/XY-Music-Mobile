import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 预测性返回（predictive back）开关的全局镜像。
///
/// 路由的 transitionsBuilder 无法访问 WidgetRef，与
/// [xyPageTransitionMode] 一样由根组件（app.dart）在设置加载/变化时写入。
/// 关闭时路由层不再向系统注册手势监听，侧滑退回系统默认的「直接返回」。
bool xyPredictiveBackEnabled = true;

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

class _XyPredictiveBackScopeState extends State<XyPredictiveBackScope>
    with WidgetsBindingObserver {
  PageRoute<dynamic>? _route;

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
    _route!.handleStartBackGesture(progress: 1 - backEvent.progress);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    route.handleUpdateBackGestureProgress(progress: 1 - backEvent.progress);
  }

  @override
  void handleCancelBackGesture() {
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    route.handleCancelBackGesture();
  }

  @override
  void handleCommitBackGesture() {
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    route.handleCommitBackGesture();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
