import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../plugins/plugin_runtime.dart';

const bilibiliLyricsPluginLimit = 10;

typedef BilibiliLyricsCandidate = ({
  String lyrics,
  String source,
  bool translated,
});

typedef BilibiliLyricsOption = ({
  BilibiliLyricsCandidate candidate,
  String title,
  String artist,
  int durationMs,
});

/// 首个合格翻译立即用于自动关联，在途的其他结果仍可供手动选择。
class BilibiliLyricsSearch extends ValueNotifier<List<BilibiliLyricsOption>> {
  BilibiliLyricsSearch() : super(const []);

  final _winner = Completer<BilibiliLyricsOption?>();
  Future<BilibiliLyricsOption?> get winner => _winner.future;
  bool get hasWinner => _winner.isCompleted;
  bool get finished => _finished;
  bool _finished = false;
  BilibiliLyricsOption? _primary;
  BilibiliLyricsOption? _fallback;

  void offer(
    BilibiliLyricsOption option, {
    required bool durationMatched,
    bool primary = false,
  }) {
    if (_finished) return;
    final candidate = option.candidate;
    if (!value.any(
      (saved) =>
          saved.candidate.source == candidate.source &&
          saved.candidate.lyrics == candidate.lyrics,
    )) {
      value = List.unmodifiable([...value, option]);
    }
    if (primary) _primary = option;
    final fallback = _fallback;
    if (fallback == null ||
        (candidate.translated && !fallback.candidate.translated)) {
      _fallback = option;
    }
    if (!hasWinner && candidate.translated && durationMatched) {
      _winner.complete(option);
    }
  }

  void finish() {
    if (_finished) return;
    _finished = true;
    if (!hasWinner) {
      final fallback = _fallback;
      _winner.complete(
        fallback?.candidate.translated == true
            ? fallback
            : _primary ?? fallback,
      );
    }
    notifyListeners();
  }
}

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
