import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/pages/music_platform/bilibili_login_page.dart';
import 'package:xy_music/pages/music_platform/platform_account_page.dart';
import 'package:xy_music/pages/settings/plugins_page.dart';
import 'package:xy_music/src/core/db_path.dart';
import 'package:xy_music/src/music_platform/bilibili_qr_login.dart';
import 'package:xy_music/src/plugins/bilibili_pro_credentials.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';
import 'package:xy_music/src/plugins/plugin_metadata.dart';

import 'package:xy_music/src/widgets/bilibili_login_hint.dart';

void main() {
  final metadata = PluginMetadata.parse(
    File(builtInBilibiliPluginAsset).readAsStringSync(),
  );
  test('B 站只导入支持的会话 Cookie', () {
    expect(
      bilibiliCookieHeader({
        'SESSDATA': 'example%2Cvalue',
        'DedeUserID': '123',
        'bili_jct': 'example-csrf',
      }),
      'SESSDATA=example%2Cvalue; DedeUserID=123',
    );
    expect(bilibiliCookieHeader({'DedeUserID': '123'}), isNull);
    expect(bilibiliCookieHeader({'SESSDATA': 'bad; value'}), isNull);
  });

  testWidgets('插件管理可打开含哔哩哔哩的第三方登录页', (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const PluginsPage()),
        GoRoute(
          path: '/account/music-platform',
          builder: (_, _) => const PlatformAccountPage(),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bilibiliQrLoginProvider.overrideWithValue(
            const _TestBilibiliQrLogin(),
          ),
          builtInBilibiliMetadataProvider.overrideWith((ref) async => metadata),
          appDataDirProvider.overrideWith((ref) async => 'missing-plugin-test'),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    final entry = find.text('第三方音乐平台登录');
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('第三方音乐平台'), findsOneWidget);
    expect(find.text('哔哩哔哩'), findsOneWidget);
    final bilibili = find.ancestor(
      of: find.text('哔哩哔哩'),
      matching: find.byType(ListTile),
    );
    await tester.ensureVisible(bilibili);
    await tester.tap(find.descendant(of: bilibili, matching: find.text('登录')));
    await tester.pumpAndSettle();
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    expect(find.byType(BilibiliLoginSheet), findsOneWidget);
    expect(find.text('扫码登录'), findsOneWidget);
    expect(find.text('短信登录'), findsOneWidget);
    expect(find.text('密码登录'), findsOneWidget);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.text('请用哔哩哔哩 App 扫码'), findsOneWidget);

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(find.text('账户信息已保存至哔哩哔哩Pro'), findsOneWidget);
    expect(await readBilibiliProCredentials(), {
      'cookie': 'SESSDATA=test-session; DedeUserID=123',
    });
  });

  testWidgets('加载失败登录入口只对未登录用户显示，并定位到哔哩哔哩', (tester) async {
    final provider = StateProvider((ref) => false);
    final container = ProviderContainer(
      overrides: [
        bilibiliLoginConfiguredProvider.overrideWith(
          (ref) async => ref.watch(provider),
        ),
      ],
    );
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: BilibiliLoginHint()),
        ),
        GoRoute(
          path: '/account/music-platform',
          builder: (_, state) =>
              Text(state.uri.queryParameters['platform'] ?? ''),
        ),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    final login = find.text('前往哔哩哔哩登录');
    expect(login, findsOneWidget);
    await tester.tap(login);
    await tester.pumpAndSettle();
    expect(find.text('bilibili'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();

    container.read(provider.notifier).state = true;
    await tester.pumpAndSettle();
    expect(login, findsNothing);
  });

  testWidgets('新装时 MusicFree 自带音源默认启用且可停用', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const dataDirectory = r'Z:\xymusic-built-in-test-missing';
    final container = ProviderContainer(
      overrides: [
        builtInBilibiliMetadataProvider.overrideWith((ref) async => metadata),
        appDataDirProvider.overrideWith((ref) async => dataDirectory),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PluginsPage()),
      ),
    );
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey(bilibiliProPluginId));
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    expect(find.text('MusicFree 1'), findsOneWidget);
    expect(find.text('官方音源'), findsNothing);
    expect(find.text('此插件为软件自带音源。'), findsOneWidget);
    final switchFinder = find.descendant(
      of: card,
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(switchFinder).value, isTrue);

    await tester.tap(switchFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(switchFinder).value, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(builtInBilibiliEnabledKey), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });

  testWidgets('点击在线安装会打开网址输入弹窗', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          builtInBilibiliMetadataProvider.overrideWith((ref) async => metadata),
          appDataDirProvider.overrideWith(
            (ref) async => r'Z:\xymusic-plugin-page-test-missing',
          ),
        ],
        child: const MaterialApp(home: PluginsPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('在线安装'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('从网络安装插件'), findsOneWidget);
    expect(find.text('下载并安装'), findsOneWidget);
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('下载并安装').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 关闭弹窗，结束 autofocus 光标和弹窗持有的异步 Future。
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('自带音源可保存隐藏显示的 B 站用户变量', (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          builtInBilibiliMetadataProvider.overrideWith((ref) async => metadata),
          appDataDirProvider.overrideWith(
            (ref) async => r'Z:\xymusic-plugin-page-test-missing',
          ),
        ],
        child: const MaterialApp(home: PluginsPage()),
      ),
    );
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey(bilibiliProPluginId));
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: card, matching: find.byType(PopupMenuButton<String>)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('用户变量'));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    expect(
      tester.widgetList<TextField>(fields).every((field) => field.obscureText),
      isTrue,
    );
    await tester.enterText(fields.last, 'mock-session');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(await readBilibiliProCredentials(), {'sessdata': 'mock-session'});
    final prefs = await SharedPreferences.getInstance();
    expect(readPluginUserVariables(prefs), isEmpty);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });
}

class _TestBilibiliQrLogin extends BilibiliQrLogin {
  const _TestBilibiliQrLogin();

  @override
  Future<BilibiliQrCode> generate() async =>
      (key: 'test-key', url: 'https://account.bilibili.com/test');

  @override
  Future<BilibiliQrResult> poll(String key) async => (
    status: BilibiliQrStatus.confirmed,
    cookie: 'SESSDATA=test-session; DedeUserID=123',
  );
}
