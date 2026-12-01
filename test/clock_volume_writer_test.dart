import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/clock_volume_writer.dart';

/// 记录每次真正落地到「引擎」的音量，并可让写入按需挂起，
/// 用于复现「写入乱序 / 落后帧反超」的场景。
class _FakeEngine {
  final List<double> applied = <double>[];
  Completer<void>? gate;
  bool failNext = false;

  Future<void> setVolume(double value) async {
    if (failNext) {
      failNext = false;
      throw StateError('player rebuilding');
    }
    final pending = gate;
    if (pending != null) await pending.future;
    applied.add(value);
  }

  double? get last => applied.isEmpty ? null : applied.last;
}

void main() {
  group('时钟音量串行下发', () {
    test('串行写入按发起顺序落地', () async {
      final engine = _FakeEngine();
      final writer = ClockVolumeWriter(engine.setVolume);

      unawaited(writer.write(0.2));
      unawaited(writer.write(0.6));
      await writer.write(1.0);

      expect(engine.applied, isNotEmpty);
      expect(engine.last, closeTo(1.0, 1e-9));
      expect(writer.appliedValue, closeTo(1.0, 1e-9));
      expect(writer.pendingValue, isNull);
    });

    test('被更新的帧超越时丢弃旧帧，引擎最终停在最新目标值', () async {
      final engine = _FakeEngine();
      final writer = ClockVolumeWriter(engine.setVolume);

      // 第一帧写入被挂起：期间复位路径又把音量改成 1.0。
      engine.gate = Completer<void>();
      unawaited(writer.write(0.0));
      await Future<void>.delayed(Duration.zero);
      // 此时 0.0 已在执行中（await 引擎返回），后续帧排队。
      final resetFuture = writer.write(1.0);
      expect(writer.pendingValue, closeTo(1.0, 1e-9));

      engine.gate!.complete();
      engine.gate = null;
      await resetFuture;

      // 关键断言：旧帧 0.0 之后不会再有一次陈旧的 0.0 把音量顶回静音，
      // 引擎最终状态是复位写入的 1.0。
      expect(engine.applied.last, closeTo(1.0, 1e-9));
      expect(writer.appliedValue, closeTo(1.0, 1e-9));
    });

    test('写入失败不抛出，且不污染已确认落地值', () async {
      final engine = _FakeEngine();
      final writer = ClockVolumeWriter(engine.setVolume);

      await writer.write(0.5);
      expect(writer.appliedValue, closeTo(0.5, 1e-9));

      engine.failNext = true;
      await writer.write(1.0);

      expect(writer.appliedValue, closeTo(0.5, 1e-9));
      expect(engine.last, closeTo(0.5, 1e-9));
      // 失败后允许上层对账补写。
      expect(writer.matches(1.0), isFalse);

      await writer.write(1.0);
      expect(writer.appliedValue, closeTo(1.0, 1e-9));
      expect(writer.matches(1.0), isTrue);
    });

    test('matches 在从未落地过时返回 false', () {
      final writer = ClockVolumeWriter((_) async {});
      expect(writer.matches(1.0), isFalse);
    });

    test('高频淡化帧不会让队列无限增长（跳帧后仍收敛到终值）', () async {
      final engine = _FakeEngine();
      final writer = ClockVolumeWriter(engine.setVolume);

      engine.gate = Completer<void>();
      for (var i = 0; i <= 20; i++) {
        unawaited(writer.write(i / 20));
      }
      engine.gate!.complete();
      engine.gate = null;
      await writer.write(1.0);

      expect(engine.applied.last, closeTo(1.0, 1e-9));
      expect(writer.pendingValue, isNull);
      // 队列是串行 + 跳帧的：实际落地次数远少于发起的 22 次。
      expect(engine.applied.length, lessThan(22));
    });
  });
}
