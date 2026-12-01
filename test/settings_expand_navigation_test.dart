import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:xy_music/src/core/settings.dart';
import 'package:xy_music/src/navigation/animated_page_route.dart';
import 'package:xy_music/src/navigation/routes.dart';
import 'package:xy_music/src/navigation/settings_expand_transition.dart';

/// 「展开-收起动画」优先级的回归测试。
///
/// 复刻真实结构：账号根页（_expandPage 同款，一级页）→ 账号编辑 / 云同步
/// （_settingsExpandPage 同款）；云同步再往下是普通页（_instantPage 同款）。
/// go_router push 时会把**整条匹配链**的 pageBuilder 全部重跑一遍，而展开
/// 起点只能被本次导航的落点页消费——否则子页退回全局「页面切换动画」，同时
/// 父页已按展开矩形挖洞，两层叠加。
void main() {
  late Map<String, CustomTransitionPage<void>> pages;
  late GoRouter router;

  Widget row(BuildContext context, String route) => InkWell(
    key: ValueKey<String>('row-$route'),
    onTap: () {
      SettingsExpandOriginRegistry.capture(context);
      router.push(route);
    },
    child: const SizedBox(height: 56, width: 320, child: Text('入口行')),
  );

  Page<void> record(String path, Page<void> page) {
    pages[path] = page as CustomTransitionPage<void>;
    return page;
  }

  setUp(() {
    // 全局过渡动画处于「平移」模式：展开页必须无视它。
    xyPageTransitionMode = PageTransitionMode.slide;
    // 清掉跨用例残留的起点与生效矩形。
    SettingsExpandOriginRegistry.take();
    pages = <String, CustomTransitionPage<void>>{};
    router = GoRouter(
      initialLocation: '/account',
      routes: <RouteBase>[
        GoRoute(
          path: '/account',
          pageBuilder: (BuildContext context, GoRouterState state) => record(
            state.matchedLocation,
            debugExpandPageFor(
              state,
              Scaffold(
                body: Column(
                  children: <Widget>[
                    row(context, '/account/edit'),
                    row(context, '/account/cloud-sync/cloud-data'),
                  ],
                ),
              ),
            ),
          ),
          routes: <RouteBase>[
            GoRoute(
              path: 'edit',
              pageBuilder: (BuildContext context, GoRouterState state) =>
                  record(
                    state.matchedLocation,
                    debugSettingsExpandPageFor(
                      state,
                      const Scaffold(body: Text('账号编辑')),
                    ),
                  ),
            ),
            GoRoute(
              path: 'cloud-sync',
              pageBuilder: (BuildContext context, GoRouterState state) =>
                  record(
                    state.matchedLocation,
                    debugSettingsExpandPageFor(
                      state,
                      const Scaffold(body: Text('云同步')),
                    ),
                  ),
              routes: <RouteBase>[
                GoRoute(
                  path: 'cloud-data',
                  pageBuilder: (BuildContext context, GoRouterState state) =>
                      record(
                        state.matchedLocation,
                        debugInstantPageFor(
                          state,
                          const Scaffold(body: Text('云同步数据')),
                        ),
                      ),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  });

  testWidgets('账号根页 -> 账号编辑：只播展开动画，根页不抢起点', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('row-/account/edit')));
    // 转场进行中：不 settle，直接看两页的页面参数。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final CustomTransitionPage<void>? edit = pages['/account/edit'];
    final CustomTransitionPage<void>? account = pages['/account'];
    expect(edit, isNotNull);
    expect(account, isNotNull);

    // 落点页走展开动画：正反向时长都是设置页那一套，转场函数不是全局的
    // 「页面切换动画」（此刻全局为 slide 模式）。
    expect(edit!.transitionDuration, xySettingsExpandDuration);
    expect(edit.reverseTransitionDuration, xySettingsExpandReverseDuration);
    expect(edit.transitionsBuilder, isNot(same(xyPageTransition)));

    // 父页（账号根页）这次只是被顺带重跑，不能消费起点、也不参与入场动画。
    expect(account!.transitionDuration, xyPageTransitionDuration);
    // 生效矩形来自详情页那一次 take，根页据此做挖洞裁剪。
    expect(SettingsExpandOriginRegistry.active, isNotNull);

    await tester.pumpAndSettle();
    expect(find.text('账号编辑'), findsOneWidget);
  });

  testWidgets('账号根页 -> 云同步 -> 云同步数据：中间层不抢起点，普通落点丢弃起点', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('row-/account/cloud-sync/cloud-data')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // 中间层云同步属于「被重跑的父页」，即便被重跑也不消费起点 → 回退全局转场。
    // （go_router 在这一跳里可能根本不重建中间层页面，因此只在重建时校验。）
    final CustomTransitionPage<void>? sync = pages['/account/cloud-sync'];
    if (sync != null) {
      expect(sync.transitionDuration, xyPageTransitionDuration);
    }

    // 落点是普通页：没有人会消费这次登记的起点，必须当场丢弃。
    final CustomTransitionPage<void>? data =
        pages['/account/cloud-sync/cloud-data'];
    expect(data, isNotNull);
    expect(data!.transitionDuration, xyPageTransitionDuration);
    expect(SettingsExpandOriginRegistry.active, isNull);

    await tester.pumpAndSettle();
    expect(find.text('云同步数据'), findsOneWidget);
  });

  testWidgets('从账号编辑返回：根页仍不叠加全局转场', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('row-/account/edit')));
    await tester.pumpAndSettle();
    expect(find.text('账号编辑'), findsOneWidget);

    router.pop();
    await tester.pumpAndSettle();

    expect(find.text('入口行'), findsWidgets);
    expect(pages['/account']!.transitionDuration, xyPageTransitionDuration);
  });
}
