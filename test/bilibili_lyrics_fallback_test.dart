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

  test('翻译优先，同类型候选遵循原有顺序', () {
    const plain = (lyrics: '[00:01]原文', source: 'LRCLIB', translated: false);
    const translated = (lyrics: '[00:01]翻译', source: '先选到的', translated: true);
    const another = (lyrics: '[00:01]另一译文', source: '后选到的', translated: true);
    expect(preferBilibiliLyrics(plain, translated), translated);
    expect(preferBilibiliLyrics(translated, another), translated);
    expect(preferBilibiliLyrics(plain, null), plain);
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
