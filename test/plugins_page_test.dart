import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/pages/settings/plugins_page.dart';
import 'package:xy_music/src/core/db_path.dart';
import 'package:xy_music/src/plugins/bilibili_pro_credentials.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';
import 'package:xy_music/src/plugins/plugin_metadata.dart';

void main() {
  final metadata = PluginMetadata.parse(
    File(builtInBilibiliPluginAsset).readAsStringSync(),
  );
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
