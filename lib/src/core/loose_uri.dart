/// 宽松的 URL 解析工具：播放链上的外部 URL（音源直链、网盘 dlink 等）
/// 经常携带不规范的百分号编码（裸 `%`、`%zz` 这类非十六进制序列）。
/// Dart 的 `Uri.parse` 遇到即抛 `ArgumentError: Illegal percent encoding
/// in URI`，而 `Uri.tryParse` 只返回 null——直接判死一条本可播放的直链。
///
/// [tryParseLooseUri] 先按标准解析；失败时把不合法的裸 `%` 转义为 `%25`
/// 再试一次（服务端绝大多数接受双重转义的字节序列），仍失败才返回 null。
Uri? tryParseLooseUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final direct = Uri.tryParse(trimmed);
  if (direct != null) return direct;
  // 裸 %（后面不是两位十六进制）→ %25；已完整的 %xx 序列保持原样。
  final fixed = trimmed.replaceAllMapped(
    RegExp('%(?![0-9A-Fa-f]{2})'),
    (m) => '%25',
  );
  if (fixed == trimmed) return null;
  return Uri.tryParse(fixed);
}

/// [tryParseLooseUri] 的抛错版：解析彻底失败时抛出可读的
/// [FormatException]（而非 Dart 内部的 percent 编码 ArgumentError），
/// 调用方的 catch 能拿到「地址无效」这类用户可理解的描述。
Uri parseLooseUri(String raw) {
  final uri = tryParseLooseUri(raw);
  if (uri == null) {
    throw FormatException('音频地址无效（URL 编码异常）: ${raw.trim()}');
  }
  return uri;
}
