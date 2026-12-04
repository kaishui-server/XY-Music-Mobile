import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/plugins/plugin_metadata.dart';

/// 洛雪「商业化装载器」源的分类回归。
///
/// 背景：ikun / 惜梦 / HK 这类付费洛雪源并非手写 LX 脚本，而是把业务逻辑
/// 打包成 gzip 字节数组、再在尾部解压重建。正文里没有任何契约字面量
/// （`lx.send`、`globalThis.lx`、`EVENT_NAMES`、`SERVER_SCRIPT_CONFIG`、
/// `getMediaSource` 全缺），静态扫描必然 0 命中，于是 `PluginContract`
/// 静默兜底成 musicfree —— 表现为插件进错分栏、且一加载就按错误契约解析。
///
/// 补救依据是装载器模板固定生成的头部常量三件套：
/// `SCRIPT_MD5` + `SCRIPT_VERSION` + `API_URL`。
void main() {
  // 取 ikun 真实脚本的头部与尾部骨架（正文是上万字节日志级字节数组，此处
  // 截断，不影响指纹判定——指纹只看常量名是否出现）。
  const ikunLoaderScript = r'''
/*!
 * @name ikun音源[赞助][永久]
 * @description QQ群1073165843 过期时间
 * @version v3
 * @author ikunshare
 */

const DEV_ENABLE = false;
const UPDATE_ENABLE = true;
const API_URL = "https://c.wwwweb.top";
const API_KEY = "IKM-P38300001-67useUFPolEBKxgZ-wB";
const SCRIPT_MD5 = "91889fe4900a33730fc05d7f486451a9";
const SCRIPT_VERSION = "v3";
const MUSIC_QUALITY = {"kg":["128k","320k","flac","flac24bit","hires","atmos","master"],"kw":["128k","320k","flac"],"tx":["128k","320k","flac"],"wy":["128k","320k","flac"]};
const S = [31,139,8,0,0,0,0,0,0,3,236,189,9,96,28,73,178,61,247];
(function () { var b = globalThis; b.eval(decode(S)); })();
''';

  test('装载器源：三件套齐全即归入 LX', () {
    final metadata = PluginMetadata.parse(ikunLoaderScript);
    expect(PluginMetadata.looksLikeLxLoaderTemplate(ikunLoaderScript), isTrue);
    expect(metadata.isLx, isTrue);
    expect(metadata.contract.kindKey, 'lx');
    expect(metadata.contract.label, 'LX');
    // 不得再被兜底成 MusicFree
    expect(metadata.contract.kindKey, isNot('musicfree'));
  });

  test('仅有 API_URL 的手写插件不触发指纹', () {
    // API_URL 单独出现非常常见，缺失 SCRIPT_MD5/SCRIPT_VERSION 时不能放行。
    const partial = '''
const API_URL = 'https://api.example.com';
const MUSIC_QUALITY = {"kw":["128k"]};
''';
    expect(PluginMetadata.looksLikeLxLoaderTemplate(partial), isFalse);
    expect(PluginMetadata.parse(partial).isLx, isFalse);
  });

  test('缺任一常量都不算指纹', () {
    const noVersion = '''
const API_URL = 'https://a.example.com';
const SCRIPT_MD5 = 'abc';
''';
    const noUrl = '''
const SCRIPT_MD5 = 'abc';
const SCRIPT_VERSION = 'v3';
''';
    expect(PluginMetadata.looksLikeLxLoaderTemplate(noVersion), isFalse);
    expect(PluginMetadata.looksLikeLxLoaderTemplate(noUrl), isFalse);
  });

  test('MusicFree 契约优先：带三件套的 MusicFree 插件仍判 MusicFree', () {
    // 混合契约脚本即使内嵌装载器常量，主导出仍是 MusicFree 对象，
    // `looksLikeMusicFreeContract` 的前置排除必须先生效。
    const mixed = r'''
const API_URL = 'https://api.example.com';
const SCRIPT_MD5 = 'abc';
const SCRIPT_VERSION = 'v3';

module.exports = {
  platform: '测试源',
  search: async () => [],
  getMediaSource: async () => ({ url: '' }),
};
''';
    expect(PluginMetadata.looksLikeLxLoaderTemplate(mixed), isTrue);
    expect(PluginMetadata.parse(mixed).isLx, isFalse);
    expect(PluginMetadata.parse(mixed).contract.kindKey, 'musicfree');
  });

  test('运行期路由复用同一实现，防止分栏与加载判定漂移', () {
    // plugin_runtime 的 _looksLikeLxPlugin 决定 isLx 运行时分支；若它单独
    // 维护一份规则而漏掉装载器指纹，插件会进得了洛雪分栏却在加载时被当成
    // MusicFree 解析。这里锁定「只允许调用共享实现」。
    final runtime = File(
      'lib/src/plugins/plugin_runtime.dart',
    ).readAsStringSync();
    expect(
      runtime.contains('PluginMetadata.looksLikeLxLoaderTemplate('),
      isTrue,
      reason: 'plugin_runtime 必须复用 PluginMetadata.looksLikeLxLoaderTemplate',
    );
  });
}
