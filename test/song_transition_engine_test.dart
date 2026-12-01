import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/song_transition.dart';
import 'package:xy_music/src/player/song_transition_engine.dart';

/// 构造一帧判定输入（默认：正常播放中、曲长 200s、位置在窗口外）。
SongTransitionInput frame({
  bool enabled = true,
  bool smart = false,
  double configuredSeconds = 5,
  String path = 'a.flac',
  double position = 0,
  double duration = 200,
  bool playing = true,
  bool loading = false,
  bool paused = false,
  double skipTailSeconds = 0,
  bool hasNext = true,
  bool mutedClock = false,
  bool crossfadeWithAux = false,
  int nowMs = 0,
}) => SongTransitionInput(
  enabled: enabled,
  smart: smart,
  configuredSeconds: configuredSeconds,
  path: path,
  position: position,
  duration: duration,
  playing: playing,
  loading: loading,
  paused: paused,
  skipTailSeconds: skipTailSeconds,
  hasNext: hasNext,
  mutedClock: mutedClock,
  crossfadeWithAux: crossfadeWithAux,
  nowMs: nowMs,
);

void main() {
  group('曲尾淡出', () {
    test('窗口外不启动', () {
      final engine = SongTransitionEngine();
      final out = engine.advance(frame(position: 100));
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
      expect(out.writeVolume, isFalse);
    });

    test('进入窗口启动淡出', () {
      final engine = SongTransitionEngine();
      final out = engine.advance(frame(position: 196));
      expect(engine.phase, SongTransitionPhase.tailFadeOut);
      expect(out.notice, contains('曲尾淡出开始'));
    });

    test('按播放位置推进，增益单调下降到静音', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      var lastGain = 1.0;
      var elapsed = 0.0;
      // 每次前进 0.25s，推进 6s（够 5s 淡出走完）。
      for (var i = 0; i < 24; i++) {
        elapsed += 0.25;
        engine.advance(frame(position: 196 + elapsed, nowMs: i * 50));
        if (engine.phase != SongTransitionPhase.tailFadeOut) break;
        expect(engine.gain, lessThanOrEqualTo(lastGain + 1e-9));
        lastGain = engine.gain;
      }
      expect(engine.phase, SongTransitionPhase.awaitingSwitch);
      expect(engine.gain, 0);
    });

    test('时钟冻结且位置停滞时淡出停住，不空转', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      engine.advance(frame(position: 196.5, nowMs: 50));
      final held = engine.gain;
      expect(held, lessThan(1.0));
      // 时钟也停住：没有任何「真实流逝的播放时间」，不得空转淡完。
      for (var i = 1; i <= 10; i++) {
        engine.advance(frame(position: 196.5, nowMs: 50));
        expect(engine.gain, closeTo(held, 1e-9));
      }
      expect(engine.phase, SongTransitionPhase.tailFadeOut);
    });

    test('位置停更但时钟前进时按墙钟继续淡出（曲尾不发 position 的兜底）', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      engine.advance(frame(position: 196.3, nowMs: 50));
      var last = engine.gain;
      var now = 50;
      for (var i = 0; i < 140; i++) {
        if (engine.phase != SongTransitionPhase.tailFadeOut) break;
        now += 50;
        engine.advance(frame(position: 196.3, nowMs: now));
        expect(engine.gain, lessThanOrEqualTo(last + 1e-9));
        last = engine.gain;
      }
      expect(engine.phase, SongTransitionPhase.awaitingSwitch);
      expect(engine.gain, 0);
    });

    test('淡出曲线前段就明显下降（听感可辨），不是等功率曲线的慢起手', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      // 分小步推进到一半（2.5s / 5s）：每步都在位置跳变上限以内。
      var elapsed = 0.0;
      var t = 0;
      while (elapsed < 2.5) {
        elapsed += 0.25;
        t += 50;
        engine.advance(frame(position: 196 + elapsed, nowMs: t));
      }
      // 位置 196 起淡出，窗口被剩余 4s 夹到 3.85s；走 2.5s 时约 65%，
      // 平方曲线已到 0.12（-18dB）——前段就该有明显渐弱。
      expect(engine.gain, lessThan(0.3));
      expect(engine.gain, greaterThan(0.05));
    });

    test('辅路并轨时主路改走等功率曲线，与辅路 incoming 同源', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0, crossfadeWithAux: true));
      expect(engine.phase, SongTransitionPhase.tailFadeOut);
      expect(engine.crossfadeProgress, 0);
      var elapsed = 0.0;
      var t = 0;
      var checked = 0;
      while (elapsed < 2.5) {
        elapsed += 0.25;
        t += 50;
        engine.advance(
          frame(position: 196 + elapsed, nowMs: t, crossfadeWithAux: true),
        );
        if (engine.phase != SongTransitionPhase.tailFadeOut) break;
        final p = engine.crossfadeProgress!;
        // 主路 outgoing 与辅路 incoming 取自同一条等功率曲线：两路能量和恒为 1。
        expect(engine.gain, closeTo(songTransitionGainsAt(p).outgoing, 1e-6));
        checked += 1;
      }
      expect(checked, greaterThan(3));
      // 等功率曲线前半段降得慢：走到一半主路仍明显可闻，与单实例平方曲线
      // （同点已约 -18dB）形成对照。
      expect(engine.gain, greaterThan(0.3));
    });

    test('交叉进度只在曲尾淡出与等切歌阶段给出', () {
      final engine = SongTransitionEngine();
      expect(engine.crossfadeProgress, isNull);
      engine.advance(frame(position: 196, nowMs: 0, crossfadeWithAux: true));
      expect(engine.crossfadeProgress, 0);
      var elapsed = 0.0;
      var t = 0;
      while (engine.phase == SongTransitionPhase.tailFadeOut && t < 3000) {
        elapsed += 0.25;
        t += 50;
        engine.advance(
          frame(position: 196 + elapsed, nowMs: t, crossfadeWithAux: true),
        );
      }
      expect(engine.phase, SongTransitionPhase.awaitingSwitch);
      expect(engine.crossfadeProgress, 1.0);
    });

    test('位置回跳视为 seek，立即回满增益', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      engine.advance(frame(position: 196.5, nowMs: 50));
      expect(engine.gain, lessThan(1.0));
      final out = engine.advance(frame(position: 120, nowMs: 100));
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
      expect(out.notice, contains('进度跳变'));
    });

    test('淡出窗口内暂停立即回满增益', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      engine.advance(frame(position: 196.5, nowMs: 50));
      engine.advance(frame(position: 196.5, paused: true, nowMs: 100));
      expect(engine.gain, 1);
      expect(engine.phase, SongTransitionPhase.idle);
    });

    test('曲长过短、无下一曲、加载中都不启动', () {
      for (final input in [
        frame(position: 3, duration: 5),
        frame(position: 196, hasNext: false),
        frame(position: 196, loading: true),
        frame(position: 196, playing: false),
        frame(position: 196, enabled: false),
      ]) {
        final engine = SongTransitionEngine();
        engine.advance(input);
        expect(engine.phase, SongTransitionPhase.idle);
        expect(engine.gain, 1);
      }
    });

    test('静音时钟（DSP 音效 / 视频桥接）不启动', () {
      final engine = SongTransitionEngine();
      for (var i = 0; i < 5; i++) {
        engine.advance(frame(position: 197, mutedClock: true, nowMs: i * 50));
      }
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
    });

    test('跳过尾部时按跳过点算窗口', () {
      // 曲长 200、跳过尾部 20 → 有效终点 180：位置 176 已在窗口内，
      // 位置 170（离真结尾 30s）在窗口外。
      final inside = SongTransitionEngine();
      inside.advance(frame(position: 176, skipTailSeconds: 20));
      expect(inside.phase, SongTransitionPhase.tailFadeOut);
      final outside = SongTransitionEngine();
      outside.advance(frame(position: 170, skipTailSeconds: 20));
      expect(outside.phase, SongTransitionPhase.idle);
    });

    test('淡出时长被剩余时长夹紧，不会淡完歌还在放', () {
      final engine = SongTransitionEngine();
      // 只剩 1s，配置 5s：淡出要压到 1 - 0.15 余量 = 0.85s。
      final out = engine.advance(frame(position: 199, nowMs: 0));
      expect(engine.phase, SongTransitionPhase.tailFadeOut);
      expect(out.notice, contains('曲尾淡出开始'));
      // 0.5s 位置增量走了 0.5/0.85 ≈ 59%：平方曲线约 0.17（-15dB），
      // 已经不是「听不出来」的幅度。
      engine.advance(frame(position: 199.5, nowMs: 50));
      expect(engine.gain, closeTo(0.17, 0.05));
    });
  });

  group('等切歌与淡入', () {
    SongTransitionEngine fadedToSilence() {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      var elapsed = 0.0;
      var t = 0;
      while (engine.phase == SongTransitionPhase.tailFadeOut && t < 20000) {
        elapsed += 0.25;
        t += 50;
        engine.advance(frame(position: 196 + elapsed, nowMs: t));
      }
      return engine;
    }

    test('等切歌超时把音量还回去，不留永久静音', () {
      final engine = fadedToSilence();
      expect(engine.gain, 0);
      final out = engine.advance(frame(position: 200, nowMs: 60000));
      expect(engine.gain, 1);
      expect(engine.phase, SongTransitionPhase.idle);
      expect(out.notice, contains('等切歌超时'));
    });

    test('新曲就绪后从静音淡入到满增益', () {
      final engine = fadedToSilence();
      expect(engine.keepGainForNextTrack, isTrue);
      engine.beginHeadFadeIn('b.flac', 0);
      expect(engine.phase, SongTransitionPhase.headFadeIn);
      expect(engine.gain, 0);
      // 首个位置上报只锚定。
      engine.advance(frame(path: 'b.flac', position: 0.1, duration: 180, nowMs: 50));
      expect(engine.gain, 0);
      var pos = 0.1;
      var t = 50;
      var lastGain = 0.0;
      while (engine.phase == SongTransitionPhase.headFadeIn && t < 5000) {
        pos += 0.1;
        t += 50;
        engine.advance(frame(path: 'b.flac', position: pos, duration: 180, nowMs: t));
        expect(engine.gain, greaterThanOrEqualTo(lastGain - 1e-9));
        lastGain = engine.gain;
      }
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
      // 淡入不超过 1.2s：1.3s 位置增量足够走完。
      expect(pos, lessThan(1.6));
    });

    test('淡入期间缓冲不推进时保持静音等待，超时才回满', () {
      final engine = fadedToSilence();
      engine.beginHeadFadeIn('b.flac', 0);
      engine.advance(frame(path: 'b.flac', position: 0, duration: 180, nowMs: 50));
      // 一直没声音（位置不动）：增益保持 0，直到超时。
      final out = engine.advance(
        frame(
          path: 'b.flac',
          position: 0,
          duration: 180,
          nowMs: SongTransitionEngine.headFadeInResolveLimitMs + 1,
        ),
      );
      expect(out.notice, contains('淡入等待超时'));
      expect(engine.gain, 1);
    });

    test('切歌路径未显式通知时，靠路径变化自愈进入淡入', () {
      final engine = fadedToSilence();
      final out = engine.advance(
        frame(path: 'b.flac', position: 0, duration: 180, nowMs: 100),
      );
      expect(engine.phase, SongTransitionPhase.headFadeIn);
      expect(out.notice, contains('起播淡入开始'));
      expect(engine.gain, 0);
    });

    test('淡入首帧仍是旧曲尾部位置时不锚定，也不误判成进度跳变', () {
      final engine = fadedToSilence();
      engine.beginHeadFadeIn('b.flac', 0);
      // 线上日志（16:41:51）的真实序列：淡入开始后首帧 state.position 还停在
      // 旧曲尾部 251.6s（position 流的基准要等引擎重置后才切换）。修复前这一帧
      // 被当成锚点，下一帧新曲 0.05s 就成了 -251s 回跳，立刻复位满增益——
      // 听感上新曲毫无淡入。
      final out = engine.advance(
        frame(path: 'b.flac', position: 251.6, duration: 180, nowMs: 50),
      );
      expect(engine.phase, SongTransitionPhase.headFadeIn);
      expect(engine.gain, 0);
      expect(out.notice ?? '', isNot(contains('跳变')));
      // 新曲真实位置到达后才锚定，并正常淡入到满增益。
      engine.advance(
        frame(path: 'b.flac', position: 0.05, duration: 180, nowMs: 100),
      );
      var pos = 0.05;
      var t = 100;
      while (engine.phase == SongTransitionPhase.headFadeIn && t < 5000) {
        pos += 0.1;
        t += 50;
        engine.advance(
          frame(path: 'b.flac', position: pos, duration: 180, nowMs: t),
        );
      }
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
    });

    test('淡入阶段位置抖动只重新锚定，不复位成瞬间满音量', () {
      final engine = fadedToSilence();
      engine.beginHeadFadeIn('b.flac', 0);
      engine.advance(
        frame(path: 'b.flac', position: 0.05, duration: 180, nowMs: 50),
      );
      engine.advance(
        frame(path: 'b.flac', position: 0.15, duration: 180, nowMs: 100),
      );
      final gainBefore = engine.gain;
      // 前跳超阈值（基准确认滞后时的脏事件）。
      final out = engine.advance(
        frame(path: 'b.flac', position: 6, duration: 180, nowMs: 150),
      );
      expect(engine.phase, SongTransitionPhase.headFadeIn);
      expect(engine.gain, gainBefore);
      expect(out.writeVolume, isFalse);
      // 回到真实位置后仍能继续淡入到满。
      engine.advance(
        frame(path: 'b.flac', position: 0.25, duration: 180, nowMs: 200),
      );
      var pos = 0.25;
      var t = 200;
      while (engine.phase == SongTransitionPhase.headFadeIn && t < 5000) {
        pos += 0.1;
        t += 50;
        engine.advance(
          frame(path: 'b.flac', position: pos, duration: 180, nowMs: t),
        );
      }
      expect(engine.phase, SongTransitionPhase.idle);
      expect(engine.gain, 1);
    });
  });

  group('复位与自洽', () {
    test('关闭过渡立即回满增益', () {
      final engine = SongTransitionEngine();
      engine.advance(frame(position: 196, nowMs: 0));
      engine.advance(frame(position: 196.5, nowMs: 50));
      expect(engine.gain, lessThan(1.0));
      final out = engine.advance(frame(position: 196.5, enabled: false, nowMs: 100));
      expect(engine.gain, 1);
      expect(engine.phase, SongTransitionPhase.idle);
      expect(out.writeVolume, isTrue);
    });

    test('空闲时复位不写音量、无日志', () {
      final engine = SongTransitionEngine();
      final out = engine.reset('切歌');
      expect(out.writeVolume, isFalse);
      expect(out.notice, isNull);
      expect(engine.keepGainForNextTrack, isFalse);
    });
  });

  group('过渡时长', () {
    test('固定档位直接使用配置值', () {
      final engine = SongTransitionEngine();
      expect(engine.fadeOutSeconds(frame(configuredSeconds: 4)), 4);
      expect(engine.fadeOutSeconds(frame(configuredSeconds: 99)), 12);
      expect(engine.fadeOutSeconds(frame(configuredSeconds: 0)), 1);
    });

    test('智能过渡按曲长收敛', () {
      final engine = SongTransitionEngine();
      // 短曲：曲长 40s → 0.2×40=8，0.08×40=3.2 → 取 3.2。
      expect(
        engine.fadeOutSeconds(frame(smart: true, duration: 40)),
        closeTo(3.2, 1e-9),
      );
      // 超短曲：0.2×20=4，0.08×20=1.6 → 下限 2.5 与上限 4 之间取 2.5。
      expect(
        engine.fadeOutSeconds(frame(smart: true, duration: 20)),
        closeTo(2.5, 1e-9),
      );
      // 长曲：0.08×600=48 超过配置上限 5 → 取 5。
      expect(
        engine.fadeOutSeconds(frame(smart: true, duration: 600)),
        closeTo(5, 1e-9),
      );
    });
  });
}
