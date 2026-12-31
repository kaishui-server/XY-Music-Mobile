import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/bilibili_lyrics_fallback.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

void main() {
  test('歌词兜底轮流跨分类取音源并遵循每栏顺序', () {
    const plugins = [
      EnabledMusicPlugin(id: 'baka1', name: 'Baka 1', path: '', isBakaV2: true),
      EnabledMusicPlugin(id: 'baka2', name: 'Baka 2', path: '', isBakaV2: true),
      EnabledMusicPlugin(id: 'mf1', name: 'MusicFree 1', path: ''),
      EnabledMusicPlugin(id: 'lx1', name: 'LX 1', path: '', isLx: true),
      EnabledMusicPlugin(
        id: 'anime1',
        name: '惜梦 1',
        path: '',
        isAnimemusic: true,
      ),
      EnabledMusicPlugin(id: 'moved', name: '已移至其他', path: ''),
      EnabledMusicPlugin(id: bilibiliProPluginId, name: '哔哩哔哩Pro', path: ''),
    ];
    final selected = bilibiliLyricsFallbackPlugins(
      plugins,
      overrides: {'moved': pluginKindOther},
      kindOrder: [pluginKindLx, pluginKindBaka],
    );
    expect(selected.map((item) => item.id), [
      'lx1',
      'baka1',
      'mf1',
      'anime1',
      'moved',
      'baka2',
    ]);
  });

  test('音源搜索最多选十个，单分类也可以补足', () {
    final selected = bilibiliLyricsFallbackPlugins([
      for (var i = 0; i < 14; i++)
        EnabledMusicPlugin(id: 'mf$i', name: 'MusicFree $i', path: ''),
    ]);
    expect(selected.length, 10);
    expect(selected.last.id, 'mf9');
  });

  test('首个时长匹配的翻译立即可用，晚到的歌词仍保留为备选', () async {
    final search = BilibiliLyricsSearch();
    addTearDown(search.dispose);
    BilibiliLyricsOption option(String source, bool translated) => (
      candidate: (lyrics: '[00:01]测试', source: source, translated: translated),
      title: '测试曲目',
      artist: '测试歌手',
      durationMs: 180000,
    );
    final plain = option('网易云音乐', false);
    final early = option('快速音源', true);
    final late = option('慢速音源', true);
    search.offer(plain, durationMatched: true, primary: true);
    expect(search.hasWinner, isFalse);

    search.offer(early, durationMatched: true);
    expect(await search.winner.timeout(const Duration(seconds: 1)), early);
    expect(search.finished, isFalse);

    search.offer(late, durationMatched: true);
    search.finish();
    expect(search.value, [plain, early, late]);
    expect(await search.winner, early);
  });

  test('缺少时长的翻译等搜索结束再采用', () async {
    final search = BilibiliLyricsSearch();
    addTearDown(search.dispose);
    const option = (
      candidate: (lyrics: '[00:01]测试', source: '音源', translated: true),
      title: '测试曲目',
      artist: '测试歌手',
      durationMs: 0,
    );
    search.offer(option, durationMatched: false);
    expect(search.hasWinner, isFalse);
    search.finish();
    expect(await search.winner, option);
  });

  test('仅采用解析器确认的有效翻译', () {
    expect(
      bilibiliLyricsPayloadHasTranslation(
        '{"displayLines":[{"text":"Hello","translation":"你好"}]}',
      ),
      isTrue,
    );
    expect(
      bilibiliLyricsPayloadHasTranslation(
        '{"displayLines":[{"text":"Hello","translation":"Hello","romanization":"Herro"}]}',
      ),
      isFalse,
    );
    expect(
      bilibiliLyricsPayloadHasTranslation(
        '{"displayLines":[{"text":"","translation":"你好"}]}',
      ),
      isFalse,
    );
  });
}
