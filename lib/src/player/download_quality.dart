import 'dart:io';

const bilibiliOriginalAudioQuality = 'bilibili_original_audio';

/// 下载音质校验结果。
class DownloadQualityVerification {
  const DownloadQualityVerification({
    required this.path,
    required this.quality,
    this.warning,
  });

  /// 最终文件路径（扩展名被纠正时与下载路径不同）。
  final String path;

  /// 实际音质标识（flac / 320k / 128k 等，检测失败时回退为所选音质）。
  final String quality;

  /// 实际音质低于所选音质时的警告文案，无降级时为 null。
  final String? warning;
}

const Set<String> _losslessQualityTokens = {
  'flac',
  'flac24bit',
  'hires',
  'hi-res',
  'master',
  'vinyl',
  'ape',
  'wav',
  'sq',
  'lossless',
};

bool _isLosslessQuality(String quality) =>
    _losslessQualityTokens.contains(quality.trim().toLowerCase());

bool isLosslessQuality(String quality) => _isLosslessQuality(quality);

/// 播放页音质按钮的缩写标签（对齐 MusicFree builtinQualityAbbr）：
/// 96k/128k→LQ、192k→MQ、320k→HQ、flac→SQ、flac24bit/hires→HR、
/// vinyl→VN、dts→DX、dolby→DB、atmos→AT、atmos_plus→A+、
/// atmos_pro→AP、master→MS。
/// 同组别名（flac/lossless/sq/super 等）映射到同一缩写；未知档位
/// 回退前两字符大写；无音质信息（本地/未知）时回退 HQ。
String qualityShortLabel(String quality) {
  final lower = quality.trim().toLowerCase();
  if (lower.isEmpty) return 'HQ';
  switch (lower) {
    case bilibiliOriginalAudioQuality:
      return '视频原声';
    case '96k':
    case '128k':
    case 'standard':
    case 'low':
    case 'mgg':
      return 'LQ';
    case '192k':
      return 'MQ';
    case '320k':
    case 'high':
      return 'HQ';
    case 'flac':
    case 'lossless':
    case 'sq':
    case 'super':
      return 'SQ';
    case 'flac24bit':
    case 'hires':
    case 'hi-res':
      return 'HR';
    case 'vinyl':
      return 'VN';
    case 'dts':
    case 'dtshd':
      return 'DX';
    case 'dolby':
      return 'DB';
    case 'atmos':
      return 'AT';
    case 'atmos_plus':
      return 'A+';
    case 'atmos_pro':
      return 'AP';
    case 'ape':
      return 'APE';
    case 'wav':
      return 'WAV';
    default:
      if (lower.contains('master')) return 'MS';
      if (lower.contains('24bit')) return 'HR';
      // MusicFree 兜底规则：未知档位取前两字符大写。
      final raw = quality.trim();
      return raw.length <= 2 ? raw.toUpperCase() : raw.substring(0, 2).toUpperCase();
  }
}

bool _isLosslessFormat(String? format) =>
    format == 'flac' || format == 'wav' || format == 'oggflac';

/// Ogg 容器是否承载 FLAC 无损流：Ogg FLAC 映射的首个包以 0x7F 'FLAC'
/// 开头，部分封装实现直接写 'fLaC'。汽水（qs）等源的无损档即以该容器
/// 下发，只看 OggS 容器头会被误判成有损 OGG。
bool _oggCarriesFlac(List<int> bytes) {
  for (var i = 0; i + 4 <= bytes.length; i++) {
    if (bytes[i] == 0x7F &&
        bytes[i + 1] == 0x46 &&
        bytes[i + 2] == 0x4C &&
        bytes[i + 3] == 0x41) {
      return true;
    }
    if (bytes[i] == 0x66 &&
        bytes[i + 1] == 0x4C &&
        bytes[i + 2] == 0x61 &&
        bytes[i + 3] == 0x43) {
      return true;
    }
  }
  return false;
}

/// 读取文件头 magic bytes 判断真实音频格式。
/// 返回 flac / mp3 / ogg / m4a / wav，无法识别时返回 null。
Future<String?> detectAudioFormatByHeader(String path) async {
  final file = File(path);
  if (!await file.exists()) return null;
  RandomAccessFile? raf;
  try {
    raf = await file.open(mode: FileMode.read);
    final bytes = await raf.read(16384);
    if (bytes.length < 12) return null;
    // fLaC
    if (bytes[0] == 0x66 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x61 &&
        bytes[3] == 0x43) {
      return 'flac';
    }
    // ID3
    if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) {
      return 'mp3';
    }
    // MPEG audio sync bits
    if (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
      return 'mp3';
    }
    // OggS（读 16KB 头部才能区分内部编码，见 _oggCarriesFlac）
    if (bytes[0] == 0x4F &&
        bytes[1] == 0x67 &&
        bytes[2] == 0x67 &&
        bytes[3] == 0x53) {
      return _oggCarriesFlac(bytes) ? 'oggflac' : 'ogg';
    }
    // ....ftyp
    if (bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return 'm4a';
    }
    // RIFF....WAVE
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x41 &&
        bytes[10] == 0x56 &&
        bytes[11] == 0x45) {
      return 'wav';
    }
    return null;
  } finally {
    await raf?.close();
  }
}

String? _extForFormat(String format) => switch (format) {
  'flac' => '.flac',
  'oggflac' => '.ogg',
  'mp3' => '.mp3',
  'ogg' => '.ogg',
  'm4a' => '.m4a',
  'wav' => '.wav',
  _ => null,
};

/// 按文件大小和时长估算实际码率（kbps），时长未知时返回 null。
Future<int?> _estimateBitrateKbps(String path, int durationSec) async {
  if (durationSec <= 0) return null;
  final size = await File(path).length();
  if (size <= 0) return null;
  return (size * 8 / durationSec / 1000).round();
}

/// 将估算码率归到常见档位，误差 15% 以内认为匹配。
String _normalizeLossyQuality(int kbps) {
  for (final tier in const [128, 192, 320]) {
    if ((kbps - tier).abs() <= tier * 0.15) return '${tier}k';
  }
  return '${kbps}k';
}

/// 下载完成后校验实际音质：
/// 1. magic bytes 检测真实格式，扩展名不符时重命名纠正；
/// 2. 按大小/时长估算实际码率，回写真实音质标识；
/// 3. 实际音质低于所选（如选无损拿到 MP3）时生成警告文案。
Future<DownloadQualityVerification> verifyDownloadedAudioQuality({
  required String savedPath,
  required String selectedQuality,
  required int durationSec,
  required String songTitle,
}) async {
  final format = await detectAudioFormatByHeader(savedPath);
  if (format == null) {
    return DownloadQualityVerification(
      path: savedPath,
      quality: selectedQuality,
    );
  }

  // 扩展名纠正：所选无损但实际是有损流时，按真实格式重命名文件。
  var finalPath = savedPath;
  final correctExt = _extForFormat(format);
  final currentExt = savedPath.toLowerCase().endsWith('.flac')
      ? '.flac'
      : savedPath.toLowerCase().endsWith('.mp3')
      ? '.mp3'
      : savedPath.toLowerCase().endsWith('.ogg')
      ? '.ogg'
      : savedPath.toLowerCase().endsWith('.m4a')
      ? '.m4a'
      : savedPath.toLowerCase().endsWith('.wav')
      ? '.wav'
      : '';
  if (correctExt != null && currentExt.isNotEmpty && currentExt != correctExt) {
    final renamed = savedPath.substring(
      0,
      savedPath.length - currentExt.length,
    ) + correctExt;
    try {
      final target = File(renamed);
      if (await target.exists()) await target.delete();
      await File(savedPath).rename(renamed);
      finalPath = renamed;
    } catch (_) {
      // 重命名失败时保留原文件名，仅影响展示，不影响内容。
    }
  }

  if (selectedQuality == bilibiliOriginalAudioQuality) {
    return DownloadQualityVerification(
      path: finalPath,
      quality: bilibiliOriginalAudioQuality,
    );
  }

  // 实际音质标识。
  String actualQuality;
  if (_isLosslessFormat(format)) {
    actualQuality = 'flac';
  } else {
    final kbps = await _estimateBitrateKbps(finalPath, durationSec);
    actualQuality = kbps == null ? format : _normalizeLossyQuality(kbps);
  }

  // 降级判断。
  String? warning;
  final selected = selectedQuality.trim().toLowerCase();
  if (_isLosslessQuality(selected) && !_isLosslessFormat(format)) {
    final label = '${format.toUpperCase()} $actualQuality';
    warning = '《$songTitle》所选${_qualityDisplayName(selected)}不可用，'
        '实际已下载 $label';
  } else if (selected == '320k' && !_isLosslessFormat(format)) {
    final kbps = await _estimateBitrateKbps(finalPath, durationSec);
    if (kbps != null && kbps < 250) {
      warning = '《$songTitle》所选 320k 不可用，实际已下载 $actualQuality';
    }
  }

  return DownloadQualityVerification(
    path: finalPath,
    quality: actualQuality,
    warning: warning,
  );
}

String _qualityDisplayName(String quality) => switch (quality) {
  'flac' => '无损 FLAC',
  'flac24bit' => '无损 FLAC Hires',
  'hires' || 'hi-res' => 'Hi-Res 无损',
  'master' => '超清母带',
  'vinyl' => '黑胶转录',
  _ => quality,
};

/// 有损音质的标称码率（kbps）；无损/未知档位返回 null。
int? _lossyBitrateKbps(String quality) {
  switch (quality.trim().toLowerCase()) {
    case 'low':
    case '96k':
      return 96;
    case '128k':
    case 'standard':
      return 128;
    case '192k':
      return 192;
    case '320k':
    case 'high':
      return 320;
  }
  return null;
}

/// 按标称码率与时长估算有损音质的下载大小（字节）。
/// 无损/未知档位或时长未知时返回 null，由调用方改为探测真实直链大小。
int? estimateLossyDownloadSizeBytes(String quality, int durationMs) {
  if (durationMs <= 0) return null;
  final kbps = _lossyBitrateKbps(quality);
  if (kbps == null) return null;
  return (kbps * 1000 / 8 * (durationMs / 1000)).round();
}
