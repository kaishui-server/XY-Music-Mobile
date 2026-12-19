import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/bilibili_inline_video_session.dart';

void main() {
  test('播放中校正半秒音画偏差，忽略小幅时钟采样差', () {
    const audio = Duration(seconds: 10);
    for (final offset in [-500, 500]) {
      expect(
        shouldRealignBilibiliVideo(
          audioPosition: audio,
          videoPosition: audio + Duration(milliseconds: offset),
          playing: true,
        ),
        isTrue,
      );
    }
    expect(
      shouldRealignBilibiliVideo(
        audioPosition: audio,
        videoPosition: audio - const Duration(milliseconds: 110),
        playing: true,
      ),
      isFalse,
    );
  });

  test('暂停时用更窄的同步容差对齐画面', () {
    expect(
      shouldRealignBilibiliVideo(
        audioPosition: const Duration(seconds: 10),
        videoPosition: const Duration(milliseconds: 9890),
        playing: false,
      ),
      isTrue,
    );
  });
}
