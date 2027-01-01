import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/download_history_store.dart';

void main() {
  test('音频下载返回 403 后只使用一次新直链', () async {
    final attempts = <String>[];
    var refreshCount = 0;
    final path = await downloadWithRefreshedLink(
      source: '过期',
      download: (source) async {
        attempts.add(source);
        if (source == '过期') throw Exception('下载服务器返回错误状态: 403 Forbidden');
        return 'audio.m4a';
      },
      refresh: () async {
        refreshCount++;
        return '刷新';
      },
      sameSource: (first, second) => first == second,
      isCancelled: () => false,
    );

    expect(path, 'audio.m4a');
    expect(attempts, ['过期', '刷新']);
    expect(refreshCount, 1);
  });

  test('下载权限仍被拒绝或地址没有变更时不会反复重试', () async {
    const error = '下载服务器返回错误状态: 403 Forbidden';
    for (final renewed in ['相同', '新地址']) {
      var attempts = 0;
      final download = downloadWithRefreshedLink(
        source: '相同',
        download: (_) async {
          attempts++;
          throw Exception(error);
        },
        refresh: () async => renewed,
        sameSource: (first, second) => first == second,
        isCancelled: () => false,
      );
      await expectLater(
        download,
        throwsA(predicate((error) => error.toString().contains('403'))),
      );
      expect(attempts, renewed == '相同' ? 1 : 2);
    }
  });
}
