import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

/// 洛雪插件判定体系的 parity 回归：Dart 侧常量与 JS 运行时
/// （assets/lx_plugin_runtime.js）必须与官方 `user-api-preload.js`
/// 的三张表逐字一致。任何一侧漂移都会让「插件声明了什么」与
/// 「宿主认为它支持什么」出现分歧，进而在搜索/播放链路上表现为
/// 平台凭空多出或凭空消失。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final js = File('assets/lx_plugin_runtime.js').readAsStringSync();

  List<String> jsList(String body) => [
    for (final match in RegExp(r"""['"]([^'"]*)['"]""").allMatches(body))
      match.group(1)!,
  ];

  Map<String, List<String>> jsTable(String name, List<String> keys) {
    final start = js.indexOf('var $name = {');
    expect(start, greaterThan(0), reason: 'JS 缺少 $name 表');
    final table = <String, List<String>>{};
    for (final key in keys) {
      final match = RegExp(
        "\\b$key:\\s*\\[([^\\]]*)\\]",
      ).firstMatch(js.substring(start));
      expect(match, isNotNull, reason: 'JS $name 缺少 $key');
      table[key] = jsList(match!.group(1)!);
    }
    return table;
  }

  test('官方 allSources 与 JS 运行时一致', () {
    final start = js.indexOf('var LX_OFFICIAL_SOURCES = [');
    expect(start, greaterThan(0));
    final match = RegExp(r'\[([^\]]*)\]').firstMatch(js.substring(start))!;
    expect(jsList(match.group(1)!), kLxOfficialSources);
  });

  test('官方 supportActions 与 JS 运行时一致', () {
    final keys = kLxSupportActions.keys.toList();
    expect(jsTable('LX_SUPPORT_ACTIONS', keys), kLxSupportActions);
    // xm 在 supportActions 里但不在 allSources：官方永不生效。
    expect(kLxOfficialSources.contains('xm'), isFalse);
    expect(kLxSupportActions.containsKey('xm'), isTrue);
  });

  test('官方 supportQualitys 与 JS 运行时一致', () {
    final keys = kLxSupportQualitys.keys.toList();
    expect(jsTable('LX_SUPPORT_QUALITYS', keys), kLxSupportQualitys);
    expect(kLxSupportQualitys['local'], isEmpty);
    for (final source in ['kw', 'kg', 'tx', 'wy', 'mg']) {
      expect(kLxSupportQualitys[source], ['128k', '320k', 'flac', 'flac24bit']);
    }
  });

  test('宿主能力表覆盖官方五源并额外带 qs/jo/bili', () {
    for (final source in ['kw', 'kg', 'tx', 'wy', 'mg']) {
      expect(kHostLxSearchSources.contains(source), isTrue);
    }
    expect(kLxOfficialSources.contains('qs'), isFalse);
    expect(kHostLxSearchSources.contains('qs'), isTrue);
  });

  test('静态探测不再按插件显示名猜平台', () {
    // 脚本里没有任何平台线索，只有插件名像「酷我」：旧实现对这类脚本
    // 会直接返回 ['kw']，把插件没有的平台硬塞给它。
    const opaque = 'module.exports = { init: function () {} };';
    final byName = debugDetectLxSources(opaque, name: '酷我音乐');
    final noName = debugDetectLxSources(opaque);
    expect(byName, noName);
    expect(byName, kHostLxSearchSources);
  });

  test('静态探测仍能从 inited.sources 字面量读出平台', () {
    const source = '''
      lx.send('inited', { sources: { kw: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
    ''';
    expect(debugDetectLxSources(source), ['kw']);
  });
}
