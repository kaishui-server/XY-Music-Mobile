import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/download_quality.dart';

/// 构造 OggS 头部 + 指定负载，用于验证 Ogg FLAC 识别。
List<int> _oggPayload(List<int> body, {int padTo = 256}) {
  final bytes = <int>[0x4F, 0x67, 0x67, 0x53, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0];
  bytes.addAll(body);
  while (bytes.length < padTo) {
    bytes.add(0x5A);
  }
  return bytes;
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('dl_quality_fmt_');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<String> writeBytes(String name, List<int> bytes) async {
    final file = File('${tmp.path}/$name');
    await file.writeAsBytes(bytes);
    return file.path;
  }

  test('视频原声保留音质名称并按实际容器修正扩展名', () async {
    final path = await writeBytes(
      'bilibili.mp3',
      [0, 0, 0, 24, ...'ftypM4A '.codeUnits, ...List.filled(40, 0)],
    );
    final result = await verifyDownloadedAudioQuality(
      savedPath: path,
      selectedQuality: bilibiliOriginalAudioQuality,
      durationSec: 60,
      songTitle: 'B 站投稿',
    );
    expect(result.quality, bilibiliOriginalAudioQuality);
    expect(result.path, endsWith('.m4a'));
    expect(result.warning, isNull);
  });

  test('Ogg FLAC 容器识别为 oggflac 而非有损 ogg', () async {
    // 汽水无损档以 Ogg 容器承载 FLAC 流：首个音频包以 0x7F 'FLAC' 开头。
    final path = await writeBytes(
      'qishui_flac.ogg',
      _oggPayload([0x7F, 0x46, 0x4C, 0x41, 0x43, 0, 0, 0]),
    );
    expect(await detectAudioFormatByHeader(path), 'oggflac');
  });

  test('Ogg Vorbis 仍判定为有损 ogg', () async {
    final path = await writeBytes(
      'qishui_vorbis.ogg',
      _oggPayload([0x01, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73]),
    );
    expect(await detectAudioFormatByHeader(path), 'ogg');
  });

  test('原生 fLaC 与 ID3 头分别识别为 flac / mp3', () async {
    final flac = <int>[0x66, 0x4C, 0x61, 0x43, ...List.filled(32, 0)];
    final mp3 = <int>[0x49, 0x44, 0x33, ...List.filled(32, 0)];
    expect(
      await detectAudioFormatByHeader(await writeBytes('a.flac', flac)),
      'flac',
    );
    expect(
      await detectAudioFormatByHeader(await writeBytes('b.mp3', mp3)),
      'mp3',
    );
  });

  test('所选无损 + Ogg FLAC 实际文件不报降级、保留无损标识', () async {
    final path = await writeBytes(
      'qishui.ogg',
      _oggPayload([0x7F, 0x46, 0x4C, 0x41, 0x43, 0, 0, 0], padTo: 4096),
    );
    final result = await verifyDownloadedAudioQuality(
      savedPath: path,
      selectedQuality: 'flac',
      durationSec: 200,
      songTitle: '叹云兮',
    );
    expect(result.quality, 'flac');
    expect(result.warning, isNull);
    expect(result.path, path);
  });

  test('所选无损 + Ogg Vorbis 实际文件报降级警告', () async {
    final path = await writeBytes(
      'qishui_lossy.ogg',
      _oggPayload([0x01, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73], padTo: 4096),
    );
    final result = await verifyDownloadedAudioQuality(
      savedPath: path,
      selectedQuality: 'flac',
      durationSec: 200,
      songTitle: '叹云兮',
    );
    expect(result.warning, contains('不可用'));
  });
}
