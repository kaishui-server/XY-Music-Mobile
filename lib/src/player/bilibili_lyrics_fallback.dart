import 'dart:convert';

import '../plugins/plugin_runtime.dart';

const bilibiliLyricsPluginLimit = 10;

typedef BilibiliLyricsCandidate = ({
  String lyrics,
  String source,
  bool translated,
});

/// 各分栏轮流取一个插件，分栏和栏内顺序与插件管理一致。
List<EnabledMusicPlugin> bilibiliLyricsFallbackPlugins(
  List<EnabledMusicPlugin> enabled, {
  Map<String, String>? overrides,
  Iterable<String>? kindOrder,
}) {
  final groups = {
    for (final kind in normalizePluginKindOrder(kindOrder))
      kind: <EnabledMusicPlugin>[],
  };
  for (final plugin in enabled) {
    if (!isBilibiliPluginSource(plugin)) {
      groups[musicPluginKindKeyOf(plugin, overrides)]!.add(plugin);
    }
  }

  final result = <EnabledMusicPlugin>[];
  for (var row = 0; result.length < bilibiliLyricsPluginLimit; row++) {
    final before = result.length;
    for (final group in groups.values) {
      if (row < group.length) result.add(group[row]);
      if (result.length == bilibiliLyricsPluginLimit) break;
    }
    if (before == result.length) break;
  }
  return result;
}

bool bilibiliLyricsPayloadHasTranslation(String parserJson) {
  final data = jsonDecode(parserJson);
  final lines = data is Map ? data['displayLines'] : null;
  if (lines is! List) return false;
  return lines.whereType<Map>().any((line) {
    final text = line['text'];
    final translation = line['translation'];
    return text is String &&
        text.trim().isNotEmpty &&
        translation is String &&
        translation.trim().isNotEmpty &&
        translation.trim() != text.trim();
  });
}

BilibiliLyricsCandidate? preferBilibiliLyrics(
  BilibiliLyricsCandidate? first,
  BilibiliLyricsCandidate? next,
) {
  if (first == null || (!first.translated && next?.translated == true)) {
    return next;
  }
  return first;
}
