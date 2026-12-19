import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/plugins/plugin_download.dart';

const gitee =
    'https://gitee.com/maotoumao/MusicFreePlugins/raw/v0.1/dist/bilibili/index.js';
const github =
    'https://raw.githubusercontent.com/maotoumao/MusicFreePlugins/v0.1/dist/bilibili/index.js';
const script = '''
module.exports = {
  platform: 'bilibili',
  version: '0.3.0',
  getMediaSource() {},
};
''';

void main() {
  test('哔哩哔哩插件原站连接失败后下载作者的 GitHub 版本', () async {
    final urls = <String>[];
    final loaded = await downloadPluginText(
      gitee,
      request: (uri, {required timeout}) async {
        urls.add(uri.toString());
        if (uri.toString() == gitee) {
          expect(timeout, const Duration(seconds: 6));
          throw const HandshakeException('TLS 连接失败');
        }
        return script;
      },
    );
    expect(loaded, script);
    expect(urls, [gitee, github]);
  });

  test('原站返回错误网页时尝试 GitHub，原站成功时只请求一次', () async {
    for (final returnsHtml in [true, false]) {
      final urls = <String>[];
      final loaded = await downloadPluginText(
        gitee,
        request: (uri, {required timeout}) async {
          urls.add(uri.toString());
          return returnsHtml && uri.toString() == gitee
              ? '<html>服务暂不可用</html>'
              : script;
        },
      );
      expect(loaded, script);
      expect(urls, returnsHtml ? [gitee, github] : [gitee]);
    }
  });

  test('其他插件使用自己的来源', () async {
    final other = gitee.replaceFirst('/bilibili/', '/other/');
    final urls = <String>[];
    final loaded = await downloadPluginText(
      other,
      request: (uri, {required timeout}) async {
        urls.add(uri.toString());
        return script;
      },
    );
    expect(loaded, script);
    expect(urls, [other]);
  });
}
