import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/src/core/db_path.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('首次安装无需磁盘插件即可运行自带音源', () async {
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp('xy-built-in-test');
    addTearDown(() => directory.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => directory.path),
      ],
    );
    addTearDown(container.dispose);

    final plugins = await container.read(enabledMusicPluginsProvider.future);
    final plugin = plugins.single;
    expect(plugin.id, bilibiliProPluginId);
    expect(plugin.kindKey, pluginKindMusicFree);
    expect(plugin.availableMethods, contains('importMusicSheet'));
    expect(Directory(p.join(directory.path, 'plugins')).existsSync(), isFalse);
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        expect(request.url.path, '/x/web-interface/view');
        expect(request.url.queryParameters['bvid'], 'BV1CZ4y1T7gC');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 0,
              'data': {'bvid': 'BV1CZ4y1T7gC', 'aid': 11, 'title': '测试视频'},
            }),
          ),
          200,
        );
      }),
    );
    addTearDown(runtime.dispose);
    final results = await runtime.search(plugin, 'BV1CZ4y1T7gC');
    expect(results.single.title, '测试视频');
  });

  test('升级时旧的同 ID 脚本不会盖过或重复展示自带音源', () async {
    SharedPreferences.setMockInitialValues({
      'mobileEnabledPlugins': [bilibiliProPluginId, 'other'],
      pluginOrderKey: ['other', bilibiliProPluginId],
    });
    final directory = await Directory.systemTemp.createTemp('xy-built-in-test');
    addTearDown(() => directory.delete(recursive: true));
    final scripts = Directory(p.join(directory.path, 'plugins'))..createSync();
    final legacy = File(p.join(scripts.path, '$bilibiliProPluginId.js'))
      ..writeAsStringSync("module.exports={platform:'legacy',search(){}}");
    File(
      p.join(scripts.path, 'other.js'),
    ).writeAsStringSync("module.exports={platform:'other',search(){}}");
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => directory.path),
      ],
    );
    addTearDown(container.dispose);

    final plugins = await container.read(enabledMusicPluginsProvider.future);
    expect(plugins.map((plugin) => plugin.id), [bilibiliProPluginId, 'other']);
    expect(plugins.first.path, builtInBilibiliPluginAsset);
    expect(legacy.existsSync(), isTrue);

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(builtInBilibiliEnabledKey, false);
    container.invalidate(enabledMusicPluginsProvider);
    final remaining = await container.read(enabledMusicPluginsProvider.future);
    expect(remaining.map((plugin) => plugin.id), ['other']);
  });
}
