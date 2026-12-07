import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/core/loose_uri.dart';
void main() {
  group('tryParseLooseUri', () {
    test('标准 URL 直接解析', () {
      final uri = tryParseLooseUri('http://a.com/b.mp3?x=1');
      expect(uri, isNotNull);
      expect(uri!.host, 'a.com');
    });

    test('裸 %（非十六进制序列）自动转义为 %25', () {
      // 百度 dlink 常见形态：文件名段带未编码的 %（如「50%.mp3」）
      const raw = 'http://d.pcs.baidu.com/file/%E6%AD%8C50%.mp3';
      final uri = tryParseLooseUri(raw);
      expect(uri, isNotNull);
      expect(uri!.toString(), contains('50%25.mp3'));
    });

    test('截断的 percent 序列（结尾单个 %E）也能修复', () {
      const raw = 'http://a.com/%E6%AD%8.mp3';
      expect(tryParseLooseUri(raw), isNotNull);
    });

    test('完整合法的 percent 序列保持原样', () {
      const raw = 'http://a.com/%E6%AD%8C.mp3';
      final uri = tryParseLooseUri(raw);
      expect(uri!.toString(), raw);
    });

    test('彻底非法的输入返回 null', () {
      expect(tryParseLooseUri(''), isNull);
      expect(tryParseLooseUri('   '), isNull);
      expect(tryParseLooseUri('http://[::zzz]/a.mp3'), isNull);
    });

    test('parseLooseUri 失败时抛 FormatException 而非 ArgumentError', () {
      expect(
        () => parseLooseUri('http://[::zzz]/a.mp3'),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
