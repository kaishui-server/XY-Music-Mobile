import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/core/settings.dart';
import 'package:xy_music/src/player/song_transition.dart';

void main() {
  group('等功率交叉淡化曲线', () {
    test('起点只有上一首出声', () {
      final gains = songTransitionGainsAt(0);
      expect(gains.outgoing, closeTo(1.0, 1e-9));
      expect(gains.incoming, closeTo(0.0, 1e-9));
    });

    test('终点只有下一首出声', () {
      final gains = songTransitionGainsAt(1);
      expect(gains.outgoing, closeTo(0.0, 1e-9));
      expect(gains.incoming, closeTo(1.0, 1e-9));
    });

    test('中点两路各 -3dB', () {
      final gains = songTransitionGainsAt(0.5);
      expect(gains.outgoing, closeTo(math.sqrt1_2, 1e-9));
      expect(gains.incoming, closeTo(math.sqrt1_2, 1e-9));
    });

    test('全程能量守恒，不会忽大忽小', () {
      for (var i = 0; i <= 100; i++) {
        final gains = songTransitionGainsAt(i / 100);
        final energy =
            gains.outgoing * gains.outgoing + gains.incoming * gains.incoming;
        expect(energy, closeTo(1.0, 1e-9), reason: 'progress=$i%');
      }
    });

    test('越界与非法输入被夹紧', () {
      expect(songTransitionGainsAt(-1).outgoing, closeTo(1.0, 1e-9));
      expect(songTransitionGainsAt(2).outgoing, closeTo(0.0, 1e-9));
      expect(songTransitionGainsAt(double.nan).outgoing, closeTo(1.0, 1e-9));
    });
  });

  group('歌曲过渡设置', () {
    test('三种过渡方式与启用判定', () {
      expect(SongTransitionMode.off.enabled, isFalse);
      expect(SongTransitionMode.crossfade.enabled, isTrue);
      expect(SongTransitionMode.automix.enabled, isTrue);
      expect(SongTransitionMode.values.length, 3);
    });

    test('持久化名称可往返，非法值回落为关闭', () {
      for (final mode in SongTransitionMode.values) {
        expect(SongTransitionMode.fromName(mode.name), mode);
      }
      expect(SongTransitionMode.fromName(null), SongTransitionMode.off);
      expect(SongTransitionMode.fromName('不存在的模式'), SongTransitionMode.off);
    });

    test('时长取值收敛到最近的合法档位', () {
      for (final option in kSongTransitionSecondsOptions) {
        expect(snapSongTransitionSeconds(option), option);
      }
      expect(snapSongTransitionSeconds(0), 2);
      expect(snapSongTransitionSeconds(7), 6);
      expect(snapSongTransitionSeconds(99), 10);
      // 收敛结果必须始终是下拉框里的选项，否则 DropdownButton 会断言失败。
      for (var i = -5; i <= 30; i++) {
        expect(kSongTransitionSecondsOptions, contains(snapSongTransitionSeconds(i)));
      }
    });

    test('单路淡出曲线：起点满值、半程已明显下降、终点归零', () {
      expect(songTransitionFadeOutGain(0), closeTo(1, 1e-9));
      expect(songTransitionFadeOutGain(1), closeTo(0, 1e-9));
      // 半程约 -12dB：曲尾这样才听得出来，等功率曲线半程还有 0.707。
      expect(songTransitionFadeOutGain(0.5), closeTo(0.25, 1e-9));
      // 全程单调不增。
      var last = 1.1;
      for (var i = 0; i <= 100; i++) {
        final g = songTransitionFadeOutGain(i / 100);
        expect(g, lessThanOrEqualTo(last + 1e-9));
        expect(g, inInclusiveRange(0, 1));
        last = g;
      }
      // 越界与 NaN 夹紧。
      expect(songTransitionFadeOutGain(-1), closeTo(1, 1e-9));
      expect(songTransitionFadeOutGain(2), closeTo(0, 1e-9));
      expect(songTransitionFadeOutGain(double.nan), closeTo(1, 1e-9));
    });

    test('默认关闭，默认时长在合法区间内', () {
      const settings = AppSettings();
      expect(settings.songTransitionMode, SongTransitionMode.off);
      expect(
        settings.songTransitionSeconds,
        inInclusiveRange(
          kSongTransitionMinSeconds,
          kSongTransitionMaxSeconds,
        ),
      );
      expect(
        kSongTransitionDefaultSeconds,
        inInclusiveRange(
          kSongTransitionMinSeconds,
          kSongTransitionMaxSeconds,
        ),
      );
    });
  });
}
