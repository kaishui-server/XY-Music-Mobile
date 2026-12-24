import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/pages/search/search_page.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

const _bilibili = EnabledMusicPlugin(
  id: bilibiliProPluginId,
  name: '哔哩哔哩Pro',
  path: builtInBilibiliPluginAsset,
);

class _SearchRuntime extends PluginRuntimeService {
  final calls = <String>[];

  @override
  Future<List<PluginSearchSong>> search(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? lxSource,
  }) async {
    final call = 'songs:$keyword';
    final searched = calls.contains(call);
    calls.add(call);
    if (keyword == '另一关键词' || searched) {
      throw Exception('搜索暂时失败。');
    }
    return const [
      PluginSearchSong(
        pluginId: bilibiliProPluginId,
        id: 'BV1CZ4y1T7gC',
        title: '上次查到的视频',
        artist: '测试作者',
        album: '',
        durationMs: 60000,
        coverUrl: '',
        rawData: {'bvid': 'BV1CZ4y1T7gC'},
      ),
    ];
  }

  @override
  Future<List<PluginCatalogResult>> searchArtists(
    EnabledMusicPlugin plugin,
    String keyword, {
    String? lxSource,
  }) async {
    calls.add('artists:$keyword');
    return const [];
  }
}

Future<void> _openSearch(WidgetTester tester, _SearchRuntime runtime) async {
  SharedPreferences.setMockInitialValues({
    'network_search_history_v1': ['另一关键词'],
  });
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        enabledMusicPluginsProvider.overrideWith((ref) async => [_bilibili]),
        pluginRuntimeProvider.overrideWithValue(runtime),
      ],
      child: const MaterialApp(home: SearchPage(initialQuery: '初始词')),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('B 站搜索最终失败时沿用普通错误页面', (tester) async {
    final runtime = _SearchRuntime();
    addTearDown(runtime.dispose);
    await _openSearch(tester, runtime);
    expect(find.text('上次查到的视频'), findsOneWidget);

    await tester.tap(find.byTooltip('清除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('另一关键词'));
    await tester.pumpAndSettle();
    expect(find.text('哔哩哔哩Pro 搜索失败'), findsOneWidget);
    expect(find.text('B 站暂时无法搜索'), findsNothing);
    expect(find.text('上次查到的视频'), findsNothing);
  });

  testWidgets('查询 UP 主时内置音源无需同时发起视频搜索', (tester) async {
    final runtime = _SearchRuntime();
    addTearDown(runtime.dispose);
    await _openSearch(tester, runtime);
    await tester.tap(find.text('UP主'));
    await tester.pumpAndSettle();

    final input = tester.widget<TextField>(find.byType(TextField));
    input.controller!.text = '新作者';
    input.onSubmitted?.call('新作者');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(runtime.calls, ['songs:初始词', 'artists:初始词', 'artists:新作者']);

    await tester.tap(find.text('歌曲'));
    await tester.pumpAndSettle();
    expect(runtime.calls.last, 'songs:新作者');
  });
}
