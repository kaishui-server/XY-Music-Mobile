import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/bilibili_inline_video_session.dart';

void main() {
  const audio = Duration(seconds: 10);

  test('连续播放时半秒偏差用变速追赶，不跳转视频', () {
    for (final offset in [-500, 500]) {
      expect(
        bilibiliVideoClockCorrection(
          audioPosition: audio,
          videoPosition: audio + Duration(milliseconds: offset),
          playing: true,
        ),
        (seek: false, rate: offset < 0 ? 1.08 : .92),
      );
    }
  });

  test('小偏差保持速度，大偏差允许重新对齐', () {
    expect(
      bilibiliVideoClockCorrection(
        audioPosition: audio,
        videoPosition: audio - const Duration(milliseconds: 110),
        playing: true,
      ),
      (seek: false, rate: 1.0),
    );
    expect(
      bilibiliVideoClockCorrection(
        audioPosition: audio,
        videoPosition: audio - const Duration(seconds: 2),
        playing: true,
      ),
      (seek: true, rate: 1.0),
    );
  });

  test('暂停时对齐画面，不进行变速', () {
    expect(
      bilibiliVideoClockCorrection(
        audioPosition: audio,
        videoPosition: audio - const Duration(milliseconds: 110),
        playing: false,
      ),
      (seek: true, rate: 1.0),
    );
  });
}
