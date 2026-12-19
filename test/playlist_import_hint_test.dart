import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/playlists/playlist_import_actions.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

void main() {
  testWidgets('按所选音源显示实际需要的歌单字段', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          enabledMusicPluginsProvider.overrideWith(
            (ref) async => const [
              EnabledMusicPlugin(id: 'other', name: '其他来源', path: ''),
              EnabledMusicPlugin(
                id: bilibiliProPluginId,
                name: '哔哩哔哩Pro',
                path: '',
              ),
            ],
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => showPlaylistImportOptions(context, ref),
                child: const Text('打开导入'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开导入'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从网络导入'));
    await tester.pumpAndSettle();

    InputDecoration? decoration() =>
        tester.widget<TextField>(find.byType(TextField).first).decoration;
    expect(decoration()?.labelText, '歌单 ID');

    await tester.tap(find.text('其他来源（MusicFree）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('哔哩哔哩Pro（MusicFree）').last);
    await tester.pumpAndSettle();
    expect(decoration()?.labelText, '收藏夹ID');
    expect(decoration()?.hintText, '填写链接中 fid= 后的数字');
  });
}
