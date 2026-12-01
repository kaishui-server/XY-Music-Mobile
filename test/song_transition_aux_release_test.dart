import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/song_transition.dart';

/// 辅助播放器释放契约的单测。
///
/// 双播放器过渡的「资源泄漏」几乎都发生在语境变化而没人叫停的瞬间：暂停、
/// 进度跳转、用户切歌、起播失败、DSP/视频接管、队列被替换……这里逐条断言
/// [auxTransitionExitReason] 都会判定为「必须退出」，并断言仍在过渡语境时
/// 不会误杀（否则交叉窗口会被中途打断，退化成单实例听感）。
void main() {
  /// 构造一份「仍在正常曲尾过渡中」的基线入参，各用例只改一个维度。
  String? reasonWith({
    bool enabled = true,
    bool paused = false,
    bool loading = false,
    bool mutedClock = false,
    bool manualPause = false,
    bool rebuilding = false,
    bool dspPipelineActive = false,
    bool videoBridgeActive = false,
    int targetIndex = 3,
    int queueLength = 5,
    bool fromPathChanged = false,
  }) {
    return auxTransitionExitReason(
      enabled: enabled,
      paused: paused,
      loading: loading,
      mutedClock: mutedClock,
      manualPause: manualPause,
      rebuilding: rebuilding,
      dspPipelineActive: dspPipelineActive,
      videoBridgeActive: videoBridgeActive,
      targetIndex: targetIndex,
      queueLength: queueLength,
      fromPathChanged: fromPathChanged,
    );
  }

  group('辅助播放器释放：过渡进行中不误杀', () {
    test('正常曲尾交叉窗口内保持存活', () {
      expect(reasonWith(), isNull);
    });

    test('目标曲在队列中间或队首都不算越界', () {
      expect(reasonWith(targetIndex: 0, queueLength: 5), isNull);
      expect(reasonWith(targetIndex: 4, queueLength: 5), isNull);
    });
  });

  group('辅助播放器释放：离开过渡语境必须退出', () {
    test('过渡被关闭', () {
      expect(reasonWith(enabled: false), contains('关闭'));
    });

    test('暂停或停止', () {
      expect(reasonWith(paused: true), contains('暂停'));
    });

    test('主播放器加载中（切歌/跳转后的加载态）', () {
      expect(reasonWith(loading: true), contains('加载'));
    });

    test('用户手动暂停', () {
      expect(reasonWith(manualPause: true), contains('手动暂停'));
    });

    test('DSP 接管：时钟被静音或管线已接管', () {
      expect(reasonWith(mutedClock: true), contains('DSP'));
      expect(reasonWith(dspPipelineActive: true), contains('DSP'));
    });

    test('视频桥接接管伴音', () {
      expect(reasonWith(videoBridgeActive: true), contains('视频桥接'));
    });

    test('主播放器重建（自愈/内存回收）', () {
      expect(reasonWith(rebuilding: true), contains('重建'));
    });

    test('没有在途过渡目标', () {
      expect(reasonWith(targetIndex: -1), contains('无在途'));
    });

    test('过渡目标越界（队列已被换掉或缩短）', () {
      expect(reasonWith(targetIndex: 5, queueLength: 5), contains('越界'));
      expect(reasonWith(targetIndex: 2, queueLength: 0), contains('越界'));
    });

    test('主播放器已换人（用户切歌/跳转）', () {
      expect(reasonWith(fromPathChanged: true), contains('换人'));
    });

    test('多条同时成立时给出确定的唯一原因，便于日志定位', () {
      final reason = reasonWith(
        enabled: false,
        paused: true,
        manualPause: true,
        dspPipelineActive: true,
      );
      expect(reason, '过渡已关闭');
    });
  });
}
