import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logging/app_log_store.dart';

/// 预测性返回（predictive back）开关的全局镜像。
///
/// 路由的 transitionsBuilder 无法访问 WidgetRef，与
/// [xyPageTransitionMode] 一样由根组件（app.dart）在设置加载/变化时写入。
/// 关闭时路由层不再向系统注册手势监听，侧滑退回系统默认的「直接返回」。
bool xyPredictiveBackEnabled = true;

PageRoute<dynamic>? _predictiveBackExitRoute;
_XyPredictiveBackScopeState? _predictiveBackOwner;

/// 从当前进度提交一次返回，并在该路由离场期间吸收重复的系统返回。
void xyCommitPredictiveBack(PageRoute<dynamic> route) {
  final navigator = route.navigator;
  if (navigator == null || !route.isCurrent || _predictiveBackExitRoute != null)
    return;
  final animation = route.animation;
  _predictiveBackExitRoute = route;
  _markBackGestureCommitted();

  void finish() {
    if (identical(_predictiveBackExitRoute, route)) {
      _predictiveBackExitRoute = null;
      _markBackGestureCommitted();
    }
    if (navigator.mounted && navigator.userGestureInProgress) {
      navigator.didStopUserGesture();
    }
  }

  navigator.pop();
  if (animation == null || !animation.isAnimating) {
    finish();
    return;
  }
  void onStatus(AnimationStatus status) {
    if (status != AnimationStatus.dismissed) return;
    animation.removeStatusListener(onStatus);
    finish();
  }

  animation.addStatusListener(onStatus);
}

/// 预测性返回松手后的补间路由。系统会在 commit/cancel 回调刚触发时关闭
/// `popGestureInProgress`，但路由动画仍在从当前手势进度继续运行。保留这个
/// 引用可以让转场继续使用跟手位移，避免松手瞬间切回普通页面动画而重播。
PageRoute<dynamic>? xyPredictiveBackSettlingRoute;

/// 最近一次**真实接管的返回手势提交（commit）**的时刻。
///
/// 部分 ROM（实测一加 ACE5 竞速版 / ColorOS）对同一次物理侧滑会补发
/// 一整段重复的手势事件（start / update / commit 全套）。上一版防护只在
/// 「上一个路由的退出动画期间」吸收补发（[XyPredictiveBackScope] 的
/// 吸收模式），但补发序列一旦在退出动画播完、路由销毁之后才到达——
/// 旧路由的 scope 已随路由卸载，吸收失效，补发事件会被新栈顶路由当成
/// 一次全新的返回手势：驱动跟手动画、commit 时 `navigator.pop()` 再弹
/// 一层——这正是「一次返回手势连退两页」在一加 ACE5 竞速版上仍然复现
/// 的路径。
///
/// 三条铁律（缺任何一条，防护要么失效、要么变成常态误吸收）：
///
/// 1. **只有 commit 才开窗**。commit 是「pop 已发生」的唯一信号，ROM 的
///    补发序列也只跟在 commit 之后；cancel 之后用户很可能立刻重滑（取消
///    本来就是「我改主意、再试一次」的语义），给 cancel 开窗等于把重试判
///    成补发。旧版 cancel / commit 都开窗、且开窗语句排在吸收分支之前，
///    是「连滑三四次都没反应」的直接来源。
/// 2. **窗口只作兜底，主判据是 scope 内的 `exiting`**（见
///    [handleStartBackGesture]）。窗口只是为「补发晚于退出动画播完、旧
///    scope 已卸载」这一种跨 scope 场景兜底，命中后还要经过第三层的翻身
///    观测才能吞掉整次手势。
/// 3. **窗口内持续观察、允许翻身**（见
///    [handleUpdateBackGestureProgress]）。被吸收的手势若进度在 100ms 内
///    单调净推进超过 0.15，说明是真手指在滑，立即切回接管并补调
///    `route.handleStartBackGesture` 把跟手接上。
///
/// **已撤销「兜底原则」**：旧文档把「窗口内用户真实的再次侧滑不生效」
/// 当作「远轻于连退两页的硬故障」的代价接受，这等于用常态失灵换罕见连退。
/// ACE5 探针日志（20.txt）里 4 次失灵距上一手势收尾是 311 / 383 / 473 /
/// 482ms，全部落在原 500ms 窗口内，而 B 组吸收帧间隔（15.8ms/帧）与真手
/// 指 A 组（15ms/帧）一致——证明被吞的是真实手势。既然真手指可被帧间隔
/// 与进度单调性识别，就不应再作此取舍。
DateTime? _lastBackGestureCommittedAt;

/// 幽灵补发手势的**兜底**吸收窗口时长。
///
/// 原为 500ms，实测（一加 ACE5 竞速版 / ColorOS 15 探针日志）过宽：用户
/// 连续侧滑的自然间隔只有 0.31~0.48s，全部落在窗口内被判成补发并整段
/// 吸收，表现为「连滑三四次都没反应」。ROM 的补发序列是紧跟原手势的
/// 同一套事件，延迟远小于 120ms，因此收窄到 120ms 仍能覆盖补发，同时把
/// 用户真实连滑的正常节奏（0.31s 起）完整让出来。
const Duration _kPhantomBackGestureWindow = Duration(milliseconds: 120);

/// 吸收态翻身窗口：观测时长达到该值才允许判定「这是真手指」。
const Duration _kAbsorbTakeOverAfter = Duration(milliseconds: 100);

/// 吸收态翻身阈值：观测窗口内 raw 进度的单调净推进量。
const double _kAbsorbTakeOverDelta = 0.15;

/// 吸收态翻身容差：观测窗口内允许的最大回退量，超出即视为抖动/补发重放。
const double _kAbsorbTakeOverReversal = 0.06;

/// 是否处于幽灵补发的**兜底**吸收窗口内（主判据始终是 `exiting`）。
bool withinPhantomBackGestureWindow() {
  final committedAt = _lastBackGestureCommittedAt;
  if (committedAt == null) return false;
  return DateTime.now().difference(committedAt) < _kPhantomBackGestureWindow;
}

/// 记录一次「真实接管的 commit」，开启兜底吸收窗口。
///
/// 仅在真实返回提交及该路由退场落定时记录。吸收路径与
/// cancel 路径一律不调用，因此窗口不会被补发事件、也不会被取消手势
/// 自我续期（旧版把 mark 放在 cancel 开头，ACE5 日志里窗口被续到 3.4 秒）。
void _markBackGestureCommitted() {
  _lastBackGestureCommittedAt = DateTime.now();
}

/// 返回手势事件日志总开关。
///
/// 默认开启（含 release）：该故障只在真机安装包上复现，而排查现场没有 ADB。
/// 只能靠用户自行「设置 → 日志 → 导出全部日志」取回现场。需要彻底静音时
/// 改 false 即可，两处门禁（本函数与 [_XyPredictiveBackScopeState._logGesture]）
/// 同时生效，连字符串拼接都不会发生。
bool xyBackGestureLogEnabled = true;

/// 返回手势事件日志。
///
/// 系统上报的 start / update / cancel / commit 序列在 ColorOS 这类 ROM 时
/// 会出现补发、缺项，光看现象无法判断是哪一环没配对。对齐「几次 start / 几次 commit」即可确认计数是否残留。
///
/// 双路输出：
/// 1. `debugPrint`（仅 debug 构建会接管，控制台可见）。
/// 2. [AppLogStore] 的 general 通道 ——「导出全部日志」只走 general 通道。
///    release 包下 `AppLogStore.install()` 不接管 debugPrint，因此必须显式
///    落一份，否则探针在真机上等于不存在。
///
/// 等级固定为 warning：general 通道的 info 级会被「只记录警告和报错」
/// 开关整体丢弃，探针在用户调过该开关后就会静默消失。
void xyBackGestureLog(String event, String detail) {
  if (!xyBackGestureLogEnabled) return;
  final line = '[xyBack] $event | $detail';
  debugPrint(line);
  AppLogStore.instance.add(line, level: AppLogLevel.warning);
}

/// 系统是否具备预测性返回能力。
///
/// 只有 Android 14（API 34）起，系统才会把侧滑的跟手进度通过
/// `SystemChannels.backGesture` 逐帧上报给 Flutter；低版本系统侧滑只产生
/// 一次「返回」按键事件，走不到这里的跟手链路。iOS 的屏幕边缘返回由
/// Cupertino 路由自身处理（XY 已全局关闭整页路由动画），不经过该通道。
bool get xyPredictiveBackSupported =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// 全局幽灵补发手势吸收器：覆盖没有带 [XyPredictiveBackScope] 的路由
/// （设置展开转场页等）以及新栈顶不允许手势弹出（`canPop` 为假）的场景。
///
/// 只在吸收窗口内认领手势（认领后什么都不做，binding 的 commit 兜底
/// `handlePopRoute()` 因此被阻断），其余时刻一律放行，绝不干扰正常手势。
/// 路由的 scope 已在窗口内改为吸收，两者认领互不冲突（binding 会把
/// commit/cancel 广播给所有认领者，吸收路径均为 no-op）。
class _PhantomBackGestureAbsorber with WidgetsBindingObserver {
  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (backEvent.isButtonEvent) return false;
    return _predictiveBackExitRoute != null || withinPhantomBackGestureWindow();
  }

  @override
  Future<bool> didPopRoute() async {
    // 部分系统会在预测返回提交后再发一个旧式 popRoute。
    return xyPredictiveBackSupported &&
        (_predictiveBackExitRoute != null || withinPhantomBackGestureWindow());
  }
}

bool _phantomAbsorberRegistered = false;

/// 注册全局幽灵补发手势吸收器（幂等），app.dart 启动时调用一次。
void ensurePhantomBackGestureAbsorber() {
  if (_phantomAbsorberRegistered) return;
  _phantomAbsorberRegistered = true;
  WidgetsBinding.instance.addObserver(_PhantomBackGestureAbsorber());
}

/// 参考桌面端 CurrentMusicX 的 PredictiveBackOptIn 做的 Flutter 侧接入。
///
/// 工作方式（与 Flutter 内置 PredictiveBackPageTransitionsBuilder 同源，
/// 但不替换页面转场、只借用路由的跟手驱动能力）。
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
  double _gestureStartProgress = 0;

  /// 是否已把本路由的 overlay 条目降级为非不透明。
  bool _opaqueLowered = false;

  /// 各 overlay 条目在手势开始前的原始不透明性，用于精确还原。
  List<bool>? _originalOpaque;

  /// 本次手势处于「吸收模式」：路由已在上一次返回的退出动画中
  /// （pop 已提交、`popGestureInProgress` 因导航器级用户手势标记仍为
  /// true）。此时只接管手势本身，不驱动、不 pop——否则 binding 的
  /// 空 claimant 兜底的 `handlePopRoute()` 把下一层路由弹掉，表现为
  /// 一次返回手势连退两页。
  bool _absorbingGesture = false;

  /// 本次手势是否已走过 commit：部分 ROM 被 commit 之后还会补发一次
  /// cancel（同一手势的重复回调），若不拦截，框架的 cancel 处理
  /// （`_handleDragEnd(animateForward: true)`）会把正处退出动画中的
  /// 路由控制器 forward 回 1，路由永远到不了 dismissed（卡屏）。
  bool _gestureCommitted = false;

  /// 进入吸收模式的原因是否为「补发兜底窗口」，而非「本 scope 正在退出」。
  ///
  /// 只有这一种吸收允许翻身接管：`exiting` 为真时上一页的退出动画正在播放，
  /// 此时若去 `handleStartBackGesture` 会把控制器从 dismissed 途中拉回来，
  /// 直接破坏 pop 语义。
  bool _absorbReasonPhantom = false;

  /// 吸收态翻身观测：raw 进度起点、观测中的最小值 / 最大值、观测起点时刻。
  ///
  /// 只在 [_absorbReasonPhantom] 为真时累积，用于判断被吞的手势到底是 ROM
  /// 的补发重放，还是一根真手指（判定见 [_shouldTakeOverAbsorbed]）。
  double? _absorbFirstProgress;
  double _absorbMinProgress = 1;
  DateTime? _absorbWatchStart;

  /// update 事件的日志节流计数（一次手势会来几十上百个 update）。
  int _logUpdateTick = 0;

  /// 打印一条返回手势事件日志（受 [xyBackGestureLogEnabled] 控制，release 亦输出）。
  ///
  /// 附带转场与计数快照，方便在 ACE5 这类会补发序列的机型上直接比对：
  /// `status` 看控制器停在哪、`inProgress` 看导航器计数是否残留。
  /// `absorbing/committed` 看本次手势走了哪条分支。
  void _logGesture(String event, {String extra = ''}) {
    if (!xyBackGestureLogEnabled) return;
    final route = _route;
    final animation = route?.animation;
    xyBackGestureLog(
      event,
      'status=${animation?.status.name ?? 'null'} '
      'value=${animation?.value.toStringAsFixed(3) ?? 'null'} '
      'animating=${animation?.isAnimating ?? false} '
      'inProgress=${route?.navigator?.userGestureInProgress ?? false} '
      'absorbing=$_absorbingGesture '
      'committed=$_gestureCommitted '
      'current=${route?.isCurrent ?? false}'
      '${extra.isEmpty ? '' : ' $extra'}',
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    _route = route is PageRoute<dynamic> ? route : null;
  }

  bool _isForeground(PageRoute<dynamic> route) {
    if (!route.isCurrent) return false;
    // 分支 Navigator 的栈顶仍可能被根 Navigator 的另一页覆盖。
    // 上层路由不在前台时，分支不能同时提交同一次手势。
    var navigator = route.navigator;
    while (navigator != null) {
      final parent = ModalRoute.of(navigator.context);
      if (parent == null) break;
      if (!parent.isCurrent) return false;
      final outer = parent.navigator;
      if (identical(outer, navigator)) break;
      navigator = outer;
    }
    return true;
  }

  /// 本次手势是否该由当前路由接管：必须仍在栈顶，且没有被 PopScope、
  /// 内部 pop 拦截等条件否决（复用 Flutter 自身的 popGestureEnabled 判定，
  /// 与系统侧滑语义保持一致）。
  bool get _canTakeOver {
    final route = _route;
    if (route == null) return false;
    // 系统可能在快速侧滑时还没来得及更新 popGestureEnabled。只要当前路由
    // 仍在栈顶且存在上一页，就提前接管，保证快速返回也能进入跟手动画。
    return _isForeground(route) &&
        !route.willHandlePopInternally &&
        route.popDisposition == RoutePopDisposition.pop &&
        route.navigator?.canPop() == true;
  }

  /// 修复系统返回手势计数的残留。
  ///
  /// [Route.popGestureInProgress] 并不是路由自己的标记位，它在 Flutter 中
  /// 直接读 Navigator 的全局计数（routes.dart：`popGestureInProgress =>
  /// navigator!.userGestureInProgress`）。这个计数由
  /// [TransitionRoute.handleStartBackGesture] 自增，只在退出/回弹动画真正
  /// 落定（completed / dismissed）时由框架挂的状态监听自减。
  ///
  /// 关键后果：只要某一次手势的收尾动画没走到终点就被 `stop()`（本项目
  /// 播放详情页的帧级自愈 `settleIfCollapsed`、收起补间、面板拖拽都会
  /// 直接 stop 控制器），自减就永远不会执行，计数永久停在 >0。此时
  /// **所有**路由的 `popGestureInProgress` 恒为 true，本 scope 的 `exiting`
  /// 判定随之恒真，于是每一次侧滑都被当成「上一个手势的余波」吸收掉。
  /// 用户看到的就是「预返回手势触发一次之后就不会再触发」。
  ///
  /// 这里在每次手势起点做一次自愈：只要导航器还挂着用户手势计数，就说明
  /// 上一次手势没有配对收尾，靠 didStopUserGesture 抵掉。
  ///
  /// 判定刻意**不再依赖转场动画状态**。旧实现要求「`!isAnimating` 或
  /// status == completed」，在一加 ACE5 竞速版（ColorOS 15）上会漏掉
  /// 被 ROM 的控制器被 stop() 抢断后可能永久停在 reverse（既不 completed
  /// 也不会再落定），收尾动画也可能在下一次手势的 start 到达时还没跑完。
  /// 这两种情况下残留计数明明是死的，旧判定却全部跳过自愈，于是故障依旧。
  ///
  /// 新的判据只有两条，均为「新手势起点」这一语义安全的时刻：
  /// 1. 导航器当次 `userGestureInProgress` 为真；
  /// 2. 正在处理一次新的 start（真实手势进行中不会再有 start）。
  ///
  /// 边界与下溢说明：框架的延迟 stop 只在 `_handleDragEnd` 时控制器仍在
  /// 播放才会登记，且触发一次即自我移除。这里抵消发生在动画静止（或已
  /// 落定）的残留上，最坏情况下若某条延迟 stop 稍后仍被触发，计数会被
  /// 多减一次而变成 -1，随后一次真实手势的 +1 恰好回到 0——表现为那一次
  /// 侧滑不跟手、但会由 binding 的 `handlePopRoute()` 兜底返回，不会连退
  /// 两页，也不会累积。相比「永久吸收所有侧滑」，这是必须接受的代价。
  void _healStaleUserGesture(PageRoute<dynamic> route) {
    final navigator = route.navigator;
    if (navigator == null || !navigator.userGestureInProgress) return;
    // 计数是累加的，必要时按残留次数逐次抵消（正常只会残留 1 次）。
    var healed = 0;
    var guard = 8;
    while (navigator.userGestureInProgress && guard-- > 0) {
      navigator.didStopUserGesture();
      healed++;
    }
    _logGesture('heal', extra: 'healed=$healed');
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    _logGesture(
      backEvent.isButtonEvent ? 'start(button ignored)' : 'start',
      extra: 'raw=${backEvent.progress.toStringAsFixed(3)}',
    );
    _logUpdateTick = 0;
    // 按钮触发的返回（导航栏返回键、Android 13 及以下的侧滑）不参与跟手。
    if (backEvent.isButtonEvent) return false;
    final route = _route;
    if (route == null) {
      _logGesture('start.out', extra: 'branch=no-route');
      return false;
    }
    // 只有栈顶路由参与本次手势的认领。非栈顶路由一律放行：它们既不会
    // 驱动跟手，也不该替别人的退出动画吸收手势——放行后若栈顶确实无人
    // 认领（栈顶是对话框等没有 scope 的路由），binding 的 handlePopRoute
    // 兜底才是正确出路。
    if (!_isForeground(route)) {
      _logGesture('start.out', extra: 'branch=not-current');
      return false;
    }
    // 先修掉上一次手势遗留的全局计数，再判定是否处于退出态（见方法注释）。
    final owner = _predictiveBackOwner;
    if (owner != null &&
        !identical(owner, this) &&
        owner._route != null &&
        owner._isForeground(owner._route!)) {
      return false;
    }
    final exitInProgress = _predictiveBackExitRoute != null;
    if (!exitInProgress) _healStaleUserGesture(route);
    // 路由正在退出动画中：pop 已提交后框架会保持用户手势标记
    // （popGestureInProgress）直到动画播完；反向状态判定额外覆盖非预测性
    // 路径发起的 pop（面板拖拽收起、代理 pop 等，用户手势标记为 false 时
    // 控制器正在反向播放）。此时只接管吸收本次手势（让 binding 的
    // claimant 列表非空，阻断其 `handlePopRoute()` 兜底把下一层路由弹掉），
    // 不驱动控制器、不再 pop，让退出动画自行播完。
    final exiting =
        exitInProgress ||
        route.popGestureInProgress ||
        route.animation?.status == AnimationStatus.reverse;
    // 兜底窗口（见文件头 _lastBackGestureCommittedAt）：只在真实 commit
    // 之后开启，且只用来覆盖「补发晚于退出动画播完、旧 scope 已卸载」这一
    // 种跨 scope 场景。主判据始终是本 scope 的 `exiting`——它精确、无时间
    // 歧义，不会把用户的下一次真实侧滑误判成补发。
    final phantom = withinPhantomBackGestureWindow();
    if (exiting || phantom) {
      _absorbingGesture = true;
      _gestureCommitted = false;
      // `exiting` 吸收绝不允许翻身（上一页正在退场）；只有时间窗兜底吸收
      // 才有「其实是一根真手指」的可能，需要开观测。
      _absorbReasonPhantom = !exiting && phantom;
      _absorbFirstProgress = backEvent.progress;
      _absorbMinProgress = backEvent.progress;
      _absorbWatchStart = _absorbReasonPhantom ? DateTime.now() : null;
      _logGesture(
        'start.out',
        extra:
            'branch=absorb exiting=$exiting phantom=$phantom '
            'flippable=$_absorbReasonPhantom',
      );
      return true;
    }
    if (!_canTakeOver) {
      _logGesture('start.out', extra: 'branch=cannot-take-over');
      return false;
    }
    _absorbingGesture = false;
    _absorbReasonPhantom = false;
    _gestureCommitted = false;
    _absorbWatchStart = null;
    _absorbFirstProgress = null;
    _logGesture('start.out', extra: 'branch=take-over');
    _beginTracking(route, backEvent);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    // update 一帧一个，日志按序号节流：首帧必打，之后每 5 条打一条。
    _logUpdateTick++;
    if (_logUpdateTick == 1 || _logUpdateTick % 5 == 0) {
      _logGesture(
        'update#$_logUpdateTick',
        extra: 'raw=${backEvent.progress.toStringAsFixed(3)}',
      );
    }
    // 吸收模式：正常不驱动控制器。但若这次吸收是「时间窗兜底」误判，
    // 且观测到真手指特征，则翻身为正常接管（见 _shouldTakeOverAbsorbed）。
    if (_absorbingGesture) {
      // 先把当前帧纳入观测，再判定——判定要用含本帧在内的极值。
      _observeAbsorbed(backEvent);
      if (_shouldTakeOverAbsorbed(backEvent)) {
        final route = _route;
        if (route != null) {
          _takeOverAbsorbedGesture(route, backEvent);
          return;
        }
      }
      return;
    }
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    final remaining = 1 - _gestureStartProgress;
    final relative = remaining > 0
        ? (backEvent.progress - _gestureStartProgress) / remaining
        : 0.0;
    final progress = _filter.apply(relative);
    if (progress > 0) _lowerOverlayOpaque();
    route.handleUpdateBackGestureProgress(progress: 1 - progress);
  }

  void _beginTracking(PageRoute<dynamic> route, PredictiveBackEvent event) {
    _predictiveBackOwner = this;
    _gestureStartProgress = event.progress;
    _filter.reset();
    // ROM 的 start 可能带着已经累积的进度，首帧仍停在当前页。
    route.handleStartBackGesture(progress: 1);
  }

  /// 累积吸收态观测数据（仅兜底窗口吸收、且仍可翻身时）。
  void _observeAbsorbed(PredictiveBackEvent backEvent) {
    if (!_absorbReasonPhantom) return;
    _absorbFirstProgress ??= backEvent.progress;
    _absorbWatchStart ??= DateTime.now();
    final p = backEvent.progress;
    if (p < _absorbMinProgress) _absorbMinProgress = p;
  }

  /// 被吸收的手势是否其实是真手指：满足则翻身为正常接管。
  ///
  /// 判据（全部满足才翻身，宁可多等一帧也不误翻）：
  /// 1. 本次吸收来自时间窗兜底（`_absorbReasonPhantom`）——`exiting` 吸收
  ///    是在等上一页退场，绝不能碰控制器；
  /// 2. 当前 scope 仍可接管（栈顶且有上一页），否则翻身也无处可去；
  /// 3. 观测时长 ≥ [_kAbsorbTakeOverAfter]（100ms）。ACE5 日志里真手指的
  ///    update 帧间隔是 15~16ms，100ms 足够积累 6 帧以上，而 ROM 补发重放
  ///    的进度序列是原手势的复制、不会在 100ms 内持续单调推进；
  /// 4. 净推进（最新 - 起点）≥ [_kAbsorbTakeOverDelta]（0.15）；
  /// 5. 观测窗口内的最大回退不超过 [_kAbsorbTakeOverReversal]（0.06），
  ///    排除「先退再进」的抖动序列。
  ///
  /// 这组判据是「撤销兜底原则」的落点：窗口判错时，代价从「整次手势丢失、
  /// 用户以为失灵」降为「接上之前少了约 100ms 的跟手」。
  bool _shouldTakeOverAbsorbed(PredictiveBackEvent backEvent) {
    if (!_absorbReasonPhantom) return false;
    if (!_canTakeOver) return false;
    final start = _absorbWatchStart;
    final first = _absorbFirstProgress;
    if (start == null || first == null) return false;
    if (DateTime.now().difference(start) < _kAbsorbTakeOverAfter) return false;
    final latest = backEvent.progress;
    if (latest - first < _kAbsorbTakeOverDelta) return false;
    // 单调性：起点之后从未大幅回撤（低于起点超过容差即视为抖动序列，
    // 例如 ROM 把同一段位移重放一遍时常见的「先退再进」）。
    if (first - _absorbMinProgress > _kAbsorbTakeOverReversal) return false;
    return true;
  }

  /// 吸收态重新接管时也从当前画面起步，后续位移继续跟手。
  void _takeOverAbsorbedGesture(
    PageRoute<dynamic> route,
    PredictiveBackEvent backEvent,
  ) {
    _absorbingGesture = false;
    _absorbReasonPhantom = false;
    _gestureCommitted = false;
    _absorbWatchStart = null;
    _absorbFirstProgress = null;
    _beginTracking(route, backEvent);
    _logGesture(
      'heal.absorb',
      extra: 'raw=${backEvent.progress.toStringAsFixed(3)}',
    );
  }

  @override
  void handleCancelBackGesture() {
    _logGesture('cancel', extra: 'updates=$_logUpdateTick');
    // 吸收模式 / commit 已处理过（ROM 补发的重复回调）：吞掉，避免
    // 框架把退出动画中的控制器 forward 回全屏。
    //
    // 注意：吸收路径**不刷新吸收窗口**（见 [_markBackGestureCommitted] 的
    // 唯一调用点）。旧实现把开窗语句放在最前面，被吸收的补发手势会不断
    // 重置窗口，形成自我续期的死区——ACE5 竞速版日志里窗口被续到 3.4 秒，
    // 期间用户每一次真实侧滑都被判成补发整段吞掉。
    if (_absorbingGesture) {
      _absorbingGesture = false;
      _absorbReasonPhantom = false;
      _absorbWatchStart = null;
      return;
    }
    if (_gestureCommitted || !identical(_predictiveBackOwner, this)) return;
    _predictiveBackOwner = null;
    // 第一层：**cancel 不开窗**。取消意味着「用户改主意、很可能立刻重滑」，
    // 若在这里开窗，紧接着的重滑会被判成补发整段吞掉——这正是 ACE5 上
    // 「连滑三四次没反应」的主因之一。只有 commit（pop 已发生）才开窗。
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
    _logGesture('commit', extra: 'updates=$_logUpdateTick');
    if (_absorbingGesture) {
      _absorbingGesture = false;
      _absorbReasonPhantom = false;
      _absorbWatchStart = null;
      _gestureCommitted = true;
      return;
    }
    if (_gestureCommitted || !identical(_predictiveBackOwner, this)) return;
    _predictiveBackOwner = null;
    _gestureCommitted = true;
    // 与 cancel 相反：只有真实接管的 commit 才开启兜底吸收窗口（commit 时
    // pop 已发生，窗口从这一刻起覆盖可能迟到、且旧 scope 已卸载的补发序列）。
    final route = _route;
    if (route == null || !route.popGestureInProgress) return;
    _keepPredictiveTransitionDuringSettle(route);
    if (!_canTakeOver) {
      route.handleCancelBackGesture();
      _restoreOverlayOpaqueWhenSettled();
      return;
    }
    xyCommitPredictiveBack(route);
    // 提交后路由随即出栈，overlay 条目随路由销毁一并移除，无需还原。
  }

  /// 把本路由的 overlay 条目暂时降级为非不透明，让下一层页面加入绘制。
  ///
  /// [OverlayEntry.opaque] 只影响 Overlay 的绘制裁剪，不改变任何布局。
  /// 手势开始时改一次即可。这里先记录原始值：播放详情页路由本身就是
  /// `opaque: false`（要持续采样其下的壳层做毛玻璃），交还时不能一律
  /// 恢复为 true，否则详情页背景会永久失去采样源。
  void _lowerOverlayOpaque() {
    final route = _route;
    if (route == null || _opaqueLowered) return;
    _originalOpaque = <bool>[
      for (final entry in route.overlayEntries) entry.opaque,
    ];
    for (final entry in route.overlayEntries) {
      if (entry.opaque) entry.opaque = false;
    }
    _opaqueLowered = true;
    _logGesture('overlay.lower', extra: 'original=$_originalOpaque');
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
    if (anim == null) {
      _logGesture('settle.opaque', extra: 'branch=no-animation');
      return;
    }
    void listener(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      anim.removeStatusListener(listener);
      _logGesture('settle.opaque', extra: 'branch=completed');
      _restoreOverlayOpaque();
    }

    if (anim.status == AnimationStatus.completed) {
      _logGesture('settle.opaque', extra: 'branch=already');
      _restoreOverlayOpaque();
      return;
    }
    // 回弹动画停在了 completed 时不会再有回调，这条日志用于确认还原是否
    // 永远悬挂（此后本页以双层方式常驻绘制）。
    _logGesture(
      'settle.opaque',
      extra: 'branch=waiting status=${anim.status.name}',
    );
    anim.addStatusListener(listener);
  }

  void _keepPredictiveTransitionDuringSettle(PageRoute<dynamic> route) {
    xyPredictiveBackSettlingRoute = route;
    final animation = route.animation;
    if (animation == null) {
      _logGesture('settle.keep', extra: 'branch=no-animation');
      return;
    }

    void onStatus(AnimationStatus status) {
      if (status != AnimationStatus.completed &&
          status != AnimationStatus.dismissed) {
        return;
      }
      animation.removeStatusListener(onStatus);
      if (identical(xyPredictiveBackSettlingRoute, route)) {
        xyPredictiveBackSettlingRoute = null;
      }
      // 松手后补间真正收尾的时刻：这条日志缺失即说明控制器被 stop 抢断，
      // 导航器计数不会自减（故障根因）。
      _logGesture('settle.release', extra: 'status=${status.name}');
    }

    _logGesture(
      'settle.keep',
      extra: 'branch=watching status=${animation.status.name}',
    );
    animation.addStatusListener(onStatus);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    // 兜底还原路径也必须留痕：手势被路由重建/父级销毁硬中断时，只会在
    // 这里还原不透明性，且不会有任何 settle.* 收尾日志。
    _logGesture(
      'dispose',
      extra:
          'opaqueLowered=$_opaqueLowered '
          'settling=${identical(xyPredictiveBackSettlingRoute, _route)}',
    );
    if (identical(xyPredictiveBackSettlingRoute, _route)) {
      xyPredictiveBackSettlingRoute = null;
    }
    if (identical(_predictiveBackOwner, this)) _predictiveBackOwner = null;
    if (identical(_predictiveBackExitRoute, _route))
      _predictiveBackExitRoute = null;
    WidgetsBinding.instance.removeObserver(this);
    // 兜底：手势被异常中断（路由重建、父级销毁）时还原不透明性，
    // 避免该路由此后一直以双层方式绘制。
    _restoreOverlayOpaque();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
