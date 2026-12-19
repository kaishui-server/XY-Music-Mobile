import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:xy_music/src/core/settings.dart';
import 'package:xy_music/src/navigation/animated_page_route.dart';
import 'package:xy_music/src/navigation/player_bottom_sheet.dart';
import 'package:xy_music/src/navigation/predictive_back.dart';
import 'package:xy_music/src/ui/xy_surface.dart';

/// 与 routes.dart 的 _instantPage 完全一致的页面构造方式。
Page<void> _transitionPage(GoRouterState state, Widget child) =>
    CustomTransitionPage<void>(
      key: state.pageKey,
      transitionDuration: xyPageTransitionDuration,
      reverseTransitionDuration: xyPageReverseTransitionDuration,
      transitionsBuilder: xyPageTransition,
      child: child,
    );

void main() {
  testWidgets('预测返回保留背景，提交从当前进度退出', (tester) async {
    ensurePhantomBackGestureAbsorber();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        builder: (context, child) => XyAppBackground(child: child!),
        home: const Scaffold(body: Text('起始页')),
      ),
    );
    navigator.currentState!.push(
      XyAnimatedPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('上一页')),
      ),
    );
    await tester.pumpAndSettle();
    var mounts = 0;
    final route = XyAnimatedPageRoute<void>(
      builder: (_) => _TrackedPage(onInit: () => mounts++),
    );
    navigator.currentState!.push(route);
    await tester.pumpAndSettle();

    PredictiveBackEvent event(double progress) => PredictiveBackEvent.fromMap({
      'progress': progress,
      'swipeEdge': 0,
      'touchOffset': [progress * 200, 200],
    });
    final binding =
        tester.state(find.byType(XyPredictiveBackScope).last)
            as WidgetsBindingObserver;
    expect(binding.handleStartBackGesture(event(.70)), isTrue);
    await tester.pump();
    expect(route.animation!.value, 1);
    expect(route.overlayEntries.first.opaque, isTrue);
    expect(find.text('当前页面'), findsOneWidget);
    expect(find.text('上一页'), findsNothing);
    binding.handleUpdateBackGestureProgress(event(.82));
    await tester.pump();
    expect(find.byType(XyRouteBackground), findsOneWidget);
    expect(mounts, 1);
    expect(find.text('上一页'), findsOneWidget);
    binding.handleCancelBackGesture();
    await tester.pumpAndSettle();
    expect(route.animation!.value, 1);
    expect(mounts, 1);
    expect(navigator.currentState!.userGestureInProgress, isFalse);

    expect(binding.handleStartBackGesture(event(.1)), isTrue);
    binding.handleUpdateBackGestureProgress(event(.7));
    await tester.pump();
    final before = route.animation!.value;
    expect(before, lessThan(1));
    binding.handleCommitBackGesture();
    expect(route.animation!.value, closeTo(before, .001));
    // 同一手势可能随后又经旧的系统返回通道到达。
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('当前页面'), findsNothing);
    expect(await tester.binding.handlePopRoute(), isTrue);
    expect(find.text('上一页').hitTestable(), findsOneWidget);
    expect(find.text('起始页'), findsNothing);
    expect(navigator.currentState!.userGestureInProgress, isFalse);
  });

  testWidgets('向上拖动播放栏时，播放页不会在首帧自行展开', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('播放栏所在页面')),
      ),
    );
    final route = XyPlayerSheetRoute<void>(
      settings: const RouteSettings(name: '/player'),
      initialDragProgress: .08,
      builder: (_) => const Scaffold(body: Text('播放页')),
    );
    navigator.currentState!.push(route);
    await tester.pump();
    expect(route.animation!.value, closeTo(.08, .0001));
    await tester.pump(const Duration(milliseconds: 90));
    expect(route.animation!.value, closeTo(.08, .0001));
    route.dragValue = .28;
    await tester.pump();
    expect(route.animation!.value, closeTo(.28, .0001));
    route.springBack();
    await tester.pumpAndSettle();
    expect(route.animation!.value, 1);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
  });

  testWidgets('播放底部卡片跟手返回且只关闭卡片', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const Scaffold()),
    );
    final player = XyPlayerSheetRoute<void>(
      settings: const RouteSettings(name: '/player'),
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () => showXyPlayerBottomSheet<void>(
            context: context,
            builder: (_) =>
                const SizedBox(height: 200, child: Center(child: Text('播放设置'))),
          ),
          child: const Text('播放页'),
        ),
      ),
    );
    navigator.currentState!.push(player);
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放页'));
    await tester.pumpAndSettle();
    final sheet = find.text('播放设置');
    final scope = find.ancestor(
      of: sheet,
      matching: find.byType(XyPredictiveBackScope),
    );
    final observer = tester.state(scope) as WidgetsBindingObserver;
    PredictiveBackEvent event(double progress) => PredictiveBackEvent.fromMap({
      'progress': progress,
      'swipeEdge': 0,
      'touchOffset': [progress * 200, 200],
    });
    final before = tester.getTopLeft(sheet).dy;
    expect(observer.handleStartBackGesture(event(.1)), isTrue);
    observer.handleUpdateBackGestureProgress(event(.7));
    await tester.pump();
    expect(tester.getTopLeft(sheet).dy, greaterThan(before));
    observer.handleCommitBackGesture();
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(player.isCurrent, isTrue);
  });

  testWidgets('根页面覆盖分支时，分支路由不重复接管返回', (tester) async {
    final root = GlobalKey<NavigatorState>();
    final branch = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        home: Navigator(
          key: branch,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('分支首页')),
          ),
        ),
      ),
    );
    branch.currentState!.push(
      XyAnimatedPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('分支详情')),
      ),
    );
    await tester.pumpAndSettle();
    final branchScope =
        tester.state(find.byType(XyPredictiveBackScope))
            as WidgetsBindingObserver;
    root.currentState!.push(
      XyAnimatedPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('根导航覆盖页')),
      ),
    );
    await tester.pumpAndSettle();
    final event = PredictiveBackEvent.fromMap({
      'progress': .2,
      'swipeEdge': 0,
      'touchOffset': [40, 200],
    });
    expect(branchScope.handleStartBackGesture(event), isFalse);
    expect(branch.currentState!.canPop(), isTrue);
  });

  for (final mode in PageTransitionMode.values) {
    testWidgets('$mode 模式动画落定后按钮仍可点击', (tester) async {
      xyPageTransitionMode = mode;
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Navigator(
            onGenerateRoute: (_) => XyAnimatedPageRoute<void>(
              builder: (_) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => taps++,
                    child: const Text('按钮'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('按钮').hitTestable(), findsOneWidget);
      await tester.tap(find.text('按钮'));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('$mode 模式真实路由结构下滚动/点击/入栈/返回均正常', (tester) async {
      xyPageTransitionMode = mode;
      var taps = 0;
      final scroll = ScrollController();
      final router = GoRouter(
        initialLocation: '/home',
        routes: [
          GoRoute(
            path: '/home',
            pageBuilder: (context, state) => _transitionPage(
              state,
              Scaffold(
                appBar: AppBar(
                  actions: [
                    IconButton(
                      tooltip: '计数',
                      onPressed: () => taps++,
                      icon: const Icon(Icons.add),
                    ),
                  ],
                ),
                body: ListView(
                  controller: scroll,
                  children: [
                    for (var i = 0; i < 40; i++)
                      ListTile(title: Text('条目$i'), onTap: () {}),
                  ],
                ),
                floatingActionButton: FloatingActionButton(
                  tooltip: '入栈',
                  onPressed: () => context.push('/home/sub'),
                  child: const Icon(Icons.arrow_forward),
                ),
              ),
            ),
            routes: [
              GoRoute(
                path: 'sub',
                pageBuilder: (context, state) => _transitionPage(
                  state,
                  Scaffold(
                    appBar: AppBar(
                      leading: BackButton(onPressed: () => context.pop()),
                    ),
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () => taps++,
                        child: const Text('子页按钮'),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pumpAndSettle();

      // 首页 AppBar 按钮可点击。
      await tester.tap(find.byTooltip('计数'));
      await tester.pump();
      expect(taps, 1);

      // 列表可滚动。
      await tester.drag(find.text('条目5'), const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));

      // 入栈子页后子页按钮可点击。
      await tester.tap(find.byTooltip('入栈'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('子页按钮'));
      await tester.pump();
      expect(taps, 2);

      // 返回后首页按钮仍可点击。
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('计数'));
      await tester.pump();
      expect(taps, 3);
    });
  }
}

class _TrackedPage extends StatefulWidget {
  const _TrackedPage({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_TrackedPage> createState() => _TrackedPageState();
}

class _TrackedPageState extends State<_TrackedPage> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const Scaffold(body: Text('当前页面'));
}
