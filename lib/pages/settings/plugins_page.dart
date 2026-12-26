import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../src/core/db_path.dart';
import '../../src/core/settings.dart';
import '../../src/favorites/favorites_provider.dart';
import '../../src/logging/app_log_store.dart';
import '../../src/player/player_provider.dart';
import '../../src/playlists/playlists_provider.dart';
import '../../src/plugins/bilibili_pro_credentials.dart';
import '../../src/plugins/plugin_download.dart';
import '../../src/plugins/plugin_metadata.dart';
import '../../src/plugins/plugin_meta_loader.dart';
import '../../src/plugins/plugin_reference_migration.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/recent/recent_provider.dart';
import '../../src/ui/xy_surface.dart';
import '../../src/ui/xy_theme.dart';
import '../../src/widgets/top_notice.dart';
import '../../src/navigation/sidebar_controller.dart';
import '../music_platform/music_platform_login_entry.dart';

/// 插件分类：按契约与后端分为四页展示。
enum _PluginKind {
  /// BakaMusic v2 契约插件（`@baka-provider 2`，旧 V1 契约已移除）。
  baka,

  /// 标准 MusicFree 插件（module.exports 契约、无特殊后端标记）。
  musicfree,

  /// LX（洛雪）音源插件（globalThis.lx 契约）。
  lx,

  /// animemusic 后端插件（直连 animemusic.bzxhkj.com，惜梦 v3/v4 等）。
  animemusic,

  /// 其他：不属于上述契约族、或用户手动归位的插件。仅影响分栏展示，
  /// 播放时仍按脚本内容识别契约。
  other,
}

class _PluginInfo {
  const _PluginInfo({
    required this.id,
    required this.name,
    required this.version,
    required this.path,
    required this.enabled,
    required this.kind,
    this.author,
    this.remark,
    this.sourceUrl,
    this.sourceLabel,
    this.userVariables = const [],
    this.isStarSea = false,
  });

  final String id;
  final String name;
  final String version;
  final String path;
  final bool enabled;
  final String? author;
  final String? remark;
  final String? sourceUrl;

  /// 多租户订阅源标识（IKUN / 聆澜…）：同一订阅里按 `?source=` 发放的
  /// 专属脚本，安装时记下来源，列表中在名称旁以小标签展示。
  final String? sourceLabel;
  final List<PluginUserVariable> userVariables;

  /// 星海格式插件（带 _src 来源标记的聚合变体，如惜梦 v4）。
  final bool isStarSea;

  /// 插件分类（BakaMusic/MusicFree/LX/animemusic/其他）。
  final _PluginKind kind;

  bool get isBuiltIn => path == builtInBilibiliPluginAsset;

  bool get isOnline => sourceUrl?.trim().isNotEmpty == true;
}

// 已停用的插件用户变量（如订阅源的 X-API-KEY）不再由本页处理：
// plugin_metadata.dart 的 [isPluginRetiredUserVariable] 在解析阶段就把
// 这类键剔除，因此 [_PluginInfo.userVariables] 里不会出现它们，弹窗、
// 保存、持久化、运行时注入全链路都拿不到该变量。

class _InstallSummary {
  const _InstallSummary({
    required this.installed,
    required this.skipped,
    required this.failed,
    required this.names,
    required this.errors,
  });

  final int installed;
  final int skipped;
  final int failed;
  final List<String> names;
  final List<String> errors;

  String get message {
    if (installed == 1 && skipped == 0 && failed == 0) {
      return '已安装并启用 ${names.first}';
    }
    final parts = <String>['成功 $installed 个'];
    if (skipped > 0) parts.add('跳过 $skipped 个');
    if (failed > 0) parts.add('失败 $failed 个');
    return parts.join('，');
  }
}

class _MutableInstallSummary {
  int installed = 0;
  int skipped = 0;
  int failed = 0;
  final names = <String>[];
  final errors = <String>[];

  _InstallSummary freeze() => _InstallSummary(
    installed: installed,
    skipped: skipped,
    failed: failed,
    names: List.unmodifiable(names),
    errors: List.unmodifiable(errors),
  );
}

/// 批量安装期间的插件目录索引：把「插件 ID → 磁盘文件」的映射只扫描
/// 解析一次，并在写入新文件后增量维护。
///
/// 原实现每安装一个插件都全目录 `readAsStringSync` + `PluginMetadata
/// .parse`（几十个正则跑在整段脚本上）来查重；批量导入 N 个插件会退化
/// 成 O(N²) 次读取与解析。脚本可达数百 KB 时，主线程被长时间占满，
/// 中低端机上直接 ANR / 闪退（用户实测导入到第 15 个左右崩溃）。
class _PluginIdIndex {
  _PluginIdIndex(this.directory);

  final Directory directory;
  Map<String, List<File>>? _index;

  /// 首次调用时全量扫描一次；index 为 null 表示尚未扫描。
  Future<Map<String, List<File>>> _ensure() async {
    final cached = _index;
    if (cached != null) return cached;
    final index = <String, List<File>>{};
    if (directory.existsSync()) {
      final files =
          directory
              .listSync()
              .whereType<File>()
              .where((file) => p.extension(file.path).toLowerCase() == '.js')
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      for (final file in files) {
        String id;
        try {
          // 与旧逻辑保持一致：按「脚本内容 + 来源路径」算出 ID 后查重。
          id = PluginMetadata.resolvePluginId(
            await file.readAsString(),
            file.path,
          );
        } catch (_) {
          id = p.basenameWithoutExtension(file.path);
        }
        index.putIfAbsent(id, () => <File>[]).add(file);
      }
    }
    _index = index;
    return index;
  }

  /// 返回磁盘上 ID 相同的全部副本（含主文件）。尚未扫描时不触发扫描，
  /// 由调用方决定是否查询。
  Future<List<File>> duplicatesOf(String id) async {
    final index = await _ensure();
    return List<File>.unmodifiable(index[id] ?? const <File>[]);
  }

  /// 新写入插件后登记，避免同批次后续插件重复扫描目录。
  void register(String id, File file) {
    final index = _index;
    if (index == null) return;
    index.putIfAbsent(id, () => <File>[]).add(file);
  }

  /// 删除/合并后移除登记，保持索引与磁盘一致。
  void unregister(Iterable<File> files) {
    final index = _index;
    if (index == null) return;
    final paths = files.map((file) => file.path).toSet();
    for (final entry in index.entries) {
      entry.value.removeWhere((file) => paths.contains(file.path));
    }
    index.removeWhere((_, value) => value.isEmpty);
  }
}

class _PluginsNotifier extends AsyncNotifier<List<_PluginInfo>> {
  static const _enabledKey = 'mobileEnabledPlugins';
  static const _sourceUrlsKey = 'mobilePluginSourceUrlsV1';
  static const _maxPluginBytes = 5 * 1024 * 1024;
  static const _maxIndexItems = 100;

  @override
  Future<List<_PluginInfo>> build() => _load();

  Future<List<_PluginInfo>> _load() async {
    final dataDir = await ref.read(appDataDirProvider.future);
    final directory = Directory(p.join(dataDir, 'plugins'));
    final prefs = await SharedPreferences.getInstance();
    final builtIn = await ref.read(builtInBilibiliMetadataProvider.future);
    final enabled = (prefs.getStringList(_enabledKey) ?? const []).toSet();
    final sourceUrls = _readSourceUrls(prefs);
    final displayNames = readPluginDisplayNames(prefs);
    final sourceLabels = readPluginSourceLabels(prefs);
    final kinds = readPluginKinds(prefs);
    final orderedIds = prefs.getStringList(pluginOrderKey) ?? const [];
    // 列目录 → 读脚本 → 元数据正则解析 → 分类判定 → 排序整体放到后台
    // isolate 并带「文件名+size+mtime」持久化缓存（见 plugin_meta_loader）：
    // 几十个插件时主线程逐个 readAsString + PluginMetadata.parse 会卡出
    // 数秒白屏转圈（脚本可达数百 KB，解析是纯 CPU）；缓存命中后进页面
    // 毫秒级，只有安装/更新过的文件才重新解析一次。
    final rows = directory.existsSync()
        ? await loadPluginRowsInBackground(
            pluginsDir: directory.path,
            enabled: enabled,
            sourceUrls: sourceUrls,
            displayNames: displayNames,
            sourceLabels: sourceLabels,
            kinds: kinds,
            orderedIds: orderedIds,
          )
        : const <Map<String, Object?>>[];
    return [
      _PluginInfo(
        id: bilibiliProPluginId,
        name: builtIn.name ?? '哔哩哔哩Pro',
        version: builtIn.version ?? '',
        author: builtIn.author,
        remark: builtIn.remark,
        path: builtInBilibiliPluginAsset,
        enabled: prefs.getBool(builtInBilibiliEnabledKey) != false,
        kind: _PluginKind.musicfree,
        userVariables: builtIn.userVariables,
      ),
      for (final row in rows)
        if (row['id'] != bilibiliProPluginId)
          _PluginInfo(
            id: row['id'] as String,
            name: row['name'] as String,
            version: row['version'] as String,
            author: row['author'] as String?,
            remark: row['remark'] as String?,
            path: row['path'] as String,
            enabled: row['enabled'] as bool,
            sourceUrl: row['sourceUrl'] as String?,
            sourceLabel: row['sourceLabel'] as String?,
            userVariables: [
              for (final raw in (row['userVariables'] as List? ?? const []))
                if (raw is Map)
                  PluginUserVariable(
                    key: raw['key']?.toString() ?? '',
                    name: raw['name']?.toString(),
                    hint: raw['hint']?.toString(),
                  ),
            ],
            isStarSea: row['isStarSea'] == true,
            kind: _kindFromKey(row['kind'] as String),
          ),
    ];
  }

  /// 分类标识字符串 → 枚举（后台 loader 返回 plain map 用的桥接）。
  static _PluginKind _kindFromKey(String key) => switch (key) {
    'baka' => _PluginKind.baka,
    'lx' => _PluginKind.lx,
    'animemusic' => _PluginKind.animemusic,
    'other' => _PluginKind.other,
    _ => _PluginKind.musicfree,
  };

  static Map<String, String> _readSourceUrls(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(_sourceUrlsKey);
      if (raw == null) return {};
      return (jsonDecode(raw) as Map<String, dynamic>).map(
        (key, value) => MapEntry(key, value.toString()),
      );
    } catch (_) {
      return {};
    }
  }

  /// 创建一次批量安装共享的插件目录索引：同批次所有插件复用同一份
  /// 扫描结果，避免逐个插件重复全目录读取 + 正则解析（O(N²)）。
  Future<_PluginIdIndex> _newInstallIndex() async {
    final dataDir = await ref.read(appDataDirProvider.future);
    return _PluginIdIndex(Directory(p.join(dataDir, 'plugins')));
  }

  /// 批量安装的每个插件之间让出一次事件循环，避免长时间独占主线程
  /// 导致界面无响应（导入几十个插件时尤为明显）。
  Future<void> _yieldToUi() => Future<void>.delayed(Duration.zero);

  static void _validateScript(String script) {
    final trimmed = script.trim();
    if (trimmed.isEmpty) throw Exception('插件内容为空');
    if (utf8.encode(script).length > _maxPluginBytes) {
      throw Exception('插件超过 5 MB 安全限制');
    }
    final lower = trimmed.toLowerCase();
    // 插件脚本（JS）不可能以 `<` 开头：以 `<` 开头的一定是 HTML 网页或
    // 服务端错误页。早期只拦 `<!doctype html` / `<html`，漏掉了 PHP
    // 致命错误页（以 `<br />` / `<b>` 开头、HTTP 200 返回），用户看到的
    // 只有含糊的「无法识别受支持的插件格式」，无法判断是源站挂了。
    if (lower.startsWith('<')) {
      final serverError = RegExp(
        r'<b>(fatal error|parse error|warning|deprecated|notice)</b>([^<]*)',
        caseSensitive: false,
      ).firstMatch(trimmed);
      if (serverError != null) {
        final detail = serverError
            .group(0)!
            .replaceAll(RegExp(r'<[^>]+>'), '')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        throw Exception('插件源服务端脚本异常：$detail');
      }
      throw Exception('链接返回了网页，不是插件脚本');
    }
    final looksLikePlugin =
        lower.contains('@name') ||
        lower.contains('module.exports') ||
        lower.contains('export default') ||
        lower.contains('platform') ||
        lower.contains('musicfree') ||
        lower.contains('lx.') ||
        lower.contains('globalthis.lx') ||
        lower.contains('event_names.request') ||
        lower.contains('server_script_config');
    if (!looksLikePlugin) throw Exception('无法识别受支持的插件格式');
  }

  /// 订阅源索引单条插件下载：URL 与订阅源同主机但未带显式端口
  /// （即默认 80）且下载失败时，改用订阅源端口重试一次。animemusic
  /// 这类订阅源的 JSON 里插件 URL 指向 80 端口，服务实际运行在订阅
  /// 源端口（如 19844）。返回脚本内容与最终生效的 URL（用于记录
  /// 插件来源，保证后续更新可用）。
  Future<(String, String)> _downloadIndexPlugin(
    String pluginUrl,
    Uri base,
  ) async {
    try {
      return (await downloadPluginText(pluginUrl), pluginUrl);
    } catch (firstError) {
      final uri = Uri.tryParse(pluginUrl);
      final sameHost =
          uri != null && uri.host.isNotEmpty && uri.host == base.host;
      final defaultPort = uri == null || !uri.hasPort || uri.port == 80;
      if (!sameHost || !defaultPort || !base.hasPort || base.port == 80) {
        rethrow;
      }
      final rewritten = uri.replace(port: base.port).toString();
      try {
        return (await downloadPluginText(rewritten), rewritten);
      } catch (_) {
        rethrow;
      }
    }
  }

  Future<bool> _persistScript(
    String script,
    String origin,
    _MutableInstallSummary summary, {
    String? displayName,
    String? kindHint,
    String? subscriptionSource,
    _PluginIdIndex? index,
  }) async {
    _validateScript(script);
    // 一次解析复用：ID 推导、显示名与版本读取共用同一份元数据，避免对
    // 同一段（可能数百 KB 的）脚本反复跑整套正则。
    final metadata = PluginMetadata.parse(script);
    final id = PluginMetadata.resolvePluginIdFromMetadata(metadata, origin);
    if (id == bilibiliProPluginId) {
      throw Exception('哔哩哔哩Pro已作为软件自带音源，随软件更新');
    }
    final indexName = displayName?.trim() ?? '';
    final source = subscriptionSource?.trim() ?? '';
    final sourceLabel = source.isEmpty ? '' : _subscriptionSourceLabel(source);
    // 多租户订阅源（BakaMusic 的 music.cwo.cc.cd 按 `?source=` 对同一插件
    // 发放不同授权的脚本）只记录来源标签用于界面区分，**不**改动插件 ID：
    // ID 一旦带后缀，歌曲/歌单里记录的旧 ID（如 `qq音乐`）就对不上新插件
    // （`qq音乐-ikun`），播放时报「歌曲所属插件已停用或删除」。同名插件按
    // 后装覆盖前装，界面上以来源标签标明当前装的是哪个渠道的版本。
    final name = indexName.isNotEmpty
        ? indexName
        : (metadata.name?.trim().isNotEmpty == true
              ? metadata.name!.trim()
              : id);

    // 分类标识：写入订阅类型表的值必须经统一入口 [resolvePluginKindKey]
    // 归一化——脚本契约（LX / BakaMusic v2 / 惜梦 / MusicFree）判定优先，
    // 调用方给的提示仅保留手动「其他」归位语义。调用方没给提示时不写入，
    // 避免把「内容层暂未识别」固化成分类，后续插件更新后仍能按契约重新
    // 归类。
    final hintValue = kindHint?.trim() ?? '';
    final resolvedKind = hintValue.isEmpty
        ? ''
        : resolvePluginKindKey(
            contract: metadata.contract,
            kindHint: hintValue,
          );

    final dataDir = await ref.read(appDataDirProvider.future);
    // 本地导入不依赖 Rust bridge。插件管理页可能在应用启动初始化 bridge
    // 完成前就被打开，直接调用 RustLib.instance 会触发
    // LateInitializationError；插件目录本身由 Dart 写入即可。
    final pluginsDir = Directory(p.join(dataDir, 'plugins'));
    await pluginsDir.create(recursive: true);

    final prefs = await SharedPreferences.getInstance();
    // 来源标签（IKUN / 聆澜…）随安装写入，供列表在音源名旁展示来源徽标。
    if (sourceLabel.isNotEmpty) {
      await _saveSourceLabel(prefs, id, sourceLabel);
    }

    // 磁盘级去重：批量安装中途 state 不会刷新，列表项名称与订阅索引的
    // 显示名也可能不一致，仅靠 state 匹配会漏判，重复导入订阅就会产生
    // xxx.js / xxx-2.js 多组副本。改用批内索引（同批次只全目录扫描解析
    // 一次）找出归一化 ID 相同的文件，一次性合并成一个。
    final session = index ?? _PluginIdIndex(pluginsDir);
    final duplicates = List<File>.from(await session.duplicatesOf(id));

    if (duplicates.isNotEmpty) {
      // 版本校验（默认开启）：同 ID 插件来自不同订阅源时，旧版本不应覆盖
      // 已安装的新版本。开启「安装插件不校验版本」后始终以新内容覆盖。
      final skipVersionCheck =
          ref
              .read(settingsProvider)
              .valueOrNull
              ?.pluginInstallSkipVersionCheck ??
          false;
      if (!skipVersionCheck) {
        final existingVersion = await _latestExistingVersion(duplicates);
        final incomingVersion = metadata.version?.trim() ?? '';
        // 仅当两边都是可比较的数字版本时才判断「旧版本不覆盖」。
        // 描述性 version（部分 MusicFree 改造器插件写成人名/说明文案）
        // 无法比较，若参与校验会被折算成 0.0.0 而永远被跳过。
        if (existingVersion.isNotEmpty &&
            incomingVersion.isNotEmpty &&
            PluginMetadata.isComparableVersion(incomingVersion) &&
            PluginMetadata.isComparableVersion(existingVersion) &&
            PluginMetadata.compareVersions(incomingVersion, existingVersion) <
                0) {
          summary.skipped++;
          return false;
        }
      }
      return _mergeDuplicates(
        duplicates,
        script,
        origin,
        id,
        name,
        metadata,
        pluginsDir,
        prefs,
        summary,
        session,
        displayName: indexName.isNotEmpty ? name : null,
        kindHint: resolvedKind.isEmpty ? null : resolvedKind,
      );
    }

    final file = File(p.join(pluginsDir.path, '$id.js'));
    await file.writeAsString(script);
    session.register(id, file);
    final enabled = (prefs.getStringList(_enabledKey) ?? const []).toSet()
      ..add(id);
    await prefs.setStringList(_enabledKey, enabled.toList());
    if (origin.startsWith('http://') || origin.startsWith('https://')) {
      final sources = _readSourceUrls(prefs)..[id] = origin;
      await prefs.setString(_sourceUrlsKey, jsonEncode(sources));
    }
    // 显示名覆盖表：订阅索引给的名字写入后，脚本被混淆/无元信息时也能
    // 显示正确名称。
    if (indexName.isNotEmpty) {
      await _saveDisplayName(prefs, id, name);
    }
    if (resolvedKind.isNotEmpty) {
      await _savePluginKind(prefs, id, resolvedKind);
    }
    summary.installed++;
    // 星海格式插件在安装提示中标注，让用户知道这是聚合变体。
    summary.names.add(metadata.isStarSea ? '$name（星海）' : name);
    return true;
  }

  /// 取磁盘上某组同 ID 副本中最高的版本号（用于安装前的版本校验）。
  Future<String> _latestExistingVersion(List<File> duplicates) async {
    var latest = '';
    for (final file in duplicates) {
      try {
        final version = PluginMetadata.parse(
          await file.readAsString(),
        ).version?.trim();
        if (version == null || version.isEmpty) continue;
        if (latest.isEmpty ||
            PluginMetadata.compareVersions(version, latest) > 0) {
          latest = version;
        }
      } catch (_) {
        // 读取/解析失败的文件不参与版本比较。
      }
    }
    return latest;
  }

  /// 写入/覆盖插件显示名覆盖表（仅在订阅索引提供了显式名称时调用）。
  Future<void> _saveDisplayName(
    SharedPreferences prefs,
    String id,
    String name,
  ) async {
    final names = readPluginDisplayNames(prefs)..[id] = name;
    await prefs.setString(pluginDisplayNamesKey, jsonEncode(names));
  }

  /// 写入/覆盖插件来源标签表（仅多租户订阅源的专属脚本调用）。
  Future<void> _saveSourceLabel(
    SharedPreferences prefs,
    String id,
    String label,
  ) async {
    final labels = readPluginSourceLabels(prefs)..[id] = label;
    await prefs.setString(pluginSourceLabelsKey, jsonEncode(labels));
  }

  /// 写入/覆盖插件订阅类型表（仅在线导入时调用）。
  Future<void> _savePluginKind(
    SharedPreferences prefs,
    String id,
    String kind,
  ) async {
    final kinds = readPluginKinds(prefs)..[id] = kind;
    await prefs.setString(pluginKindsKey, jsonEncode(kinds));
  }

  // 订阅源类型提示已随 BakaMusic V1 契约一并移除：旧 V1 订阅靠
  // yourinfo / subscription.json / baka URL 结构判定家族，v2 体系（vsaa
  // 与 cwo 订阅）下所有契约（BakaMusic v2 / LX / 惜梦 / MusicFree）都能
  // 由脚本内容可靠识别（见 PluginMetadata._detectBakaV2），订阅导入不再
  // 需要家族提示，分类统一在 _persistScript 走 resolvePluginKindKey 判定。

  /// 从插件脚本 URL 提取多租户订阅源标识（`?source=ikun`）。
  ///
  /// BakaMusic 的多租户订阅（如 music.cwo.cc.cd）对**同一插件**按 source
  /// 发放不同授权的脚本：文件名相同（qq.js）、`platform` 相同（QQ音乐），
  /// 只有内嵌的授权不同。不带上 source 就会算出同一个插件 ID，导入第二个
  /// 订阅时把第一个覆盖掉（IKUN 与聆澜只能留下最后一个）。
  static String _subscriptionSourceTag(String url) {
    final uri = Uri.tryParse(url.trim());
    return uri?.queryParameters['source']?.trim() ?? '';
  }

  /// 多租户订阅源标识的展示名：已知来源给出规范写法，未知来源原样展示。
  static String _subscriptionSourceLabel(String source) {
    final trimmed = source.trim();
    return switch (trimmed.toLowerCase()) {
      'ikun' => 'IKUN',
      'linglan' => '聆澜',
      _ => trimmed,
    };
  }

  /// 把磁盘上已存在的同 ID 插件副本合并为一个文件：主文件以新脚本
  /// 覆盖，其余后缀变体删除，启用状态/订阅来源/用户变量/排序等偏好
  /// 一并迁移到主 ID 上。内容与磁盘一致时仅清理多余副本并跳过安装。
  Future<bool> _mergeDuplicates(
    List<File> duplicates,
    String script,
    String origin,
    String id,
    String name,
    PluginMetadata metadata,
    Directory pluginsDir,
    SharedPreferences prefs,
    _MutableInstallSummary summary,
    _PluginIdIndex session, {
    String? displayName,
    String? kindHint,
  }) async {
    final primaryPath = p.join(pluginsDir.path, '$id.js');
    final primaryExists = duplicates.any((file) => file.path == primaryPath);
    // 无论主文件是否在副本集合里，最终都归一到 $id.js 承载新脚本。
    final removedIds = duplicates
        .where((file) => file.path != primaryPath)
        .map((file) => p.basenameWithoutExtension(file.path))
        .toSet();
    if (!primaryExists) {
      // 主文件缺失时第一个副本的偏好也要迁移到主 ID。
      removedIds.add(p.basenameWithoutExtension(duplicates.first.path));
    }

    final enabled = (prefs.getStringList(_enabledKey) ?? const []).toSet();
    final wasEnabled = enabled.contains(id) || removedIds.any(enabled.contains);
    enabled.removeAll(removedIds);
    if (wasEnabled) enabled.add(id);
    await prefs.setStringList(_enabledKey, enabled.toList());

    final sources = _readSourceUrls(prefs);
    for (final removedId in removedIds) {
      final value = sources.remove(removedId);
      if (value != null && sources[id]?.isNotEmpty != true) {
        sources[id] = value;
      }
    }
    if (origin.startsWith('http://') || origin.startsWith('https://')) {
      sources[id] = origin;
    }
    await prefs.setString(_sourceUrlsKey, jsonEncode(sources));

    final variables = readPluginUserVariables(prefs);
    var variablesChanged = false;
    for (final removedId in removedIds) {
      final value = variables.remove(removedId);
      if (value != null && !variables.containsKey(id)) {
        variables[id] = value;
        variablesChanged = true;
      }
    }
    if (variablesChanged) {
      await prefs.setString(pluginUserVariablesKey, jsonEncode(variables));
    }

    final order = prefs.getStringList(pluginOrderKey);
    if (order != null && order.any(removedIds.contains)) {
      await prefs.setStringList(
        pluginOrderKey,
        order.where((item) => !removedIds.contains(item)).toList(),
      );
    }

    // 显示名覆盖表：旧 ID 的名称迁移到主 ID，订阅索引给的新名称优先。
    final names = readPluginDisplayNames(prefs);
    var namesChanged = false;
    for (final removedId in removedIds) {
      final value = names.remove(removedId);
      if (value != null && !names.containsKey(id)) {
        names[id] = value;
        namesChanged = true;
      }
    }
    final overrideName = displayName?.trim() ?? '';
    if (overrideName.isNotEmpty && names[id] != overrideName) {
      names[id] = overrideName;
      namesChanged = true;
    }
    if (namesChanged) {
      await prefs.setString(pluginDisplayNamesKey, jsonEncode(names));
    }

    // 订阅类型表：旧 ID 的类型迁移到主 ID，本次导入的来源类型优先。
    final kinds = readPluginKinds(prefs);
    var kindsChanged = false;
    for (final removedId in removedIds) {
      final value = kinds.remove(removedId);
      if (value != null && !kinds.containsKey(id)) {
        kinds[id] = value;
        kindsChanged = true;
      }
    }
    final hint = kindHint?.trim() ?? '';
    if (hint.isNotEmpty && kinds[id] != hint) {
      kinds[id] = hint;
      kindsChanged = true;
    }
    if (kindsChanged) {
      await prefs.setString(pluginKindsKey, jsonEncode(kinds));
    }

    // 来源标签表：旧 ID 的标签迁移到主 ID（本次导入已按新 ID 写入来源，
    // 存在时不覆盖）。
    final labels = readPluginSourceLabels(prefs);
    var labelsChanged = false;
    for (final removedId in removedIds) {
      final value = labels.remove(removedId);
      if (value != null && !labels.containsKey(id)) {
        labels[id] = value;
        labelsChanged = true;
      }
    }
    if (labelsChanged) {
      await prefs.setString(pluginSourceLabelsKey, jsonEncode(labels));
    }

    final removedFiles = <File>[];
    for (final file in duplicates) {
      if (file.path == primaryPath) continue;
      try {
        await file.delete();
        removedFiles.add(file);
      } catch (_) {
        // 删除失败时以刷新后的实际列表为准，不阻断安装。
      }
    }
    session.unregister(removedFiles);

    // 旧 ID 变体已删除、偏好已迁移到新 ID，存量歌曲数据（歌单/收藏/
    // 最近播放里的旧 ID 引用）必须一并迁移，否则旧歌单全部断链。
    await _migrateRenamedPluginReferences(removedIds, id);

    final primary = File(primaryPath);
    if (primary.existsSync() && await primary.readAsString() == script) {
      session.register(id, primary);
      summary.skipped++;
      return false;
    }
    await primary.writeAsString(script);
    session.register(id, primary);
    summary.installed++;
    summary.names.add(metadata.isStarSea ? '$name（星海）' : name);
    return true;
  }

  /// 插件 ID 漂移时迁移存量歌曲数据：旧 ID 文件被合并删除后，歌单、
  /// 收藏与最近播放里 `plugin://旧ID/` 路径和 pluginId 字段会全部
  /// 断链（订阅插件更新后 name 加上赞助后缀、旧版本回退哈希 ID 等
  /// 都会造成 ID 变化）。迁移完成后重建相关 provider 的内存快照。
  Future<void> _migrateRenamedPluginReferences(
    Set<String> removedIds,
    String id,
  ) async {
    if (removedIds.isEmpty) return;
    try {
      final migrated = await migratePluginReferences({
        for (final removedId in removedIds) removedId: id,
      });
      if (migrated > 0) {
        ref.invalidate(playlistsProvider);
        ref.invalidate(favoritesProvider);
        ref.invalidate(recentSongsProvider);
      }
    } catch (_) {
      // 迁移失败不阻断安装；下次合并同一插件时会再次尝试。
    }
  }

  Future<_InstallSummary> _refreshInstalledPlugins(
    _MutableInstallSummary summary,
  ) async {
    final items = await _load();
    if (summary.installed > 0) {
      // 同 ID 更新后，后台运行时仍持有旧脚本，刷新启用列表不足以重新载入。
      ref.invalidate(pluginRuntimeProvider);
    }
    ref.invalidate(enabledMusicPluginsProvider);
    state = AsyncData(items);
    return summary.freeze();
  }

  /// [kindHint] 为安装时用户所在分栏的分类标识：当前仅「其他」分栏的
  /// 手动归位语义生效（见 resolvePluginKindKey），其余分栏一律以脚本
  /// 内容契约判定归类。
  Future<_InstallSummary> installFromUrl(String url, {String? kindHint}) async {
    final summary = _MutableInstallSummary();
    final content = await downloadPluginText(url);
    final trimmed = content.trim();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        final decoded = jsonDecode(trimmed);
        final dynamic rawItems = decoded is List
            ? decoded
            : decoded is Map<String, dynamic>
            ? (decoded['plugins'] ?? decoded['plugin'])
            : null;
        if (rawItems is List && rawItems.isNotEmpty) {
          final base = Uri.parse(url);
          // 订阅索引不再携带家族提示（旧 V1 的 yourinfo / baka URL 判族
          // 已移除）：每条插件下载后由 _persistScript 按脚本契约统一判定
          // 分栏，vsaa / cwo 的 v2 订阅与 MusicFree 索引同一套规则。
          // 整批共用一份目录索引，且每装完一个让出一次事件循环。
          final index = await _newInstallIndex();
          for (final raw in rawItems.take(_maxIndexItems)) {
            if (raw is! Map) continue;
            final item = Map<String, dynamic>.from(raw);
            final rawUrl = item['url']?.toString().trim() ?? '';
            if (rawUrl.isEmpty) continue;
            final pluginUrl = base.resolve(rawUrl).toString();
            try {
              final (script, effectiveUrl) = await _downloadIndexPlugin(
                pluginUrl,
                base,
              );
              await _persistScript(
                script,
                effectiveUrl,
                summary,
                displayName: item['name']?.toString(),
                // 多租户订阅：按脚本 URL 的 source 区分同一插件的不同授权，
                // 避免 IKUN / 聆澜 等来源互相覆盖。
                subscriptionSource: _subscriptionSourceTag(effectiveUrl),
                index: index,
              );
            } catch (error) {
              summary.failed++;
              summary.errors.add('${item['name'] ?? pluginUrl}：$error');
            }
            await _yieldToUi();
          }
          return await _refreshInstalledPlugins(summary);
        }
      } catch (_) {
        // 不是插件索引时，继续按单个脚本处理并给出准确的格式错误。
      }
    }

    try {
      // 直链也可能是多租户订阅的源专属脚本（带 ?source=），同样带上来源
      // 标识，保证与订阅批量安装算出的 ID 一致、互不覆盖。
      await _persistScript(
        content,
        url,
        summary,
        kindHint: kindHint,
        subscriptionSource: _subscriptionSourceTag(url),
      );
    } catch (error) {
      summary.failed++;
      summary.errors.add(error.toString());
    }
    return _refreshInstalledPlugins(summary);
  }

  Future<_InstallSummary> importPlugin({String? kindHint}) async {
    final result = await FilePicker.platform.pickFiles(
      // 不用 FileType.custom + allowedExtensions：js 的 MIME 类型
      // （text/javascript）在华为/荣耀等魔改 ROM 的文件选择器上
      // 不被支持，直接抛 "Unsupported filter"。改为不限制类型，
      // 选中后在下方按扩展名自行校验。
      type: FileType.any,
      // 支持一次选多个插件脚本批量导入。
      allowMultiple: true,
      // Android 的 Storage Access Framework 对外部文件有时不会返回可直接
      // 读取的 path，只返回文件内容；同时请求 bytes 兼容这类文件选择结果。
      withData: true,
    );
    final files = result?.files ?? const <PlatformFile>[];
    final summary = _MutableInstallSummary();
    // 整批共用一份目录索引，且每装完一个让出一次事件循环（批量选几十个
    // 脚本时避免主线程长时间独占导致无响应/闪退）。
    final index = files.isEmpty ? null : await _newInstallIndex();
    for (final file in files) {
      try {
        final extension = p.extension(file.name).toLowerCase();
        if (extension != '.js') {
          throw Exception('仅支持 .js 插件脚本，所选为 $file.name');
        }
        final path = file.path;
        final script = file.bytes != null
            ? utf8.decode(file.bytes!, allowMalformed: true)
            : path != null
            ? await File(path).readAsString()
            : '';
        if (script.isEmpty) {
          throw Exception('无法读取所选插件文件，请重新选择');
        }
        // path 为空时使用文件名作为来源，保证插件 ID 仍能稳定生成。
        await _persistScript(
          script,
          path ?? file.name,
          summary,
          kindHint: kindHint,
          index: index,
        );
      } catch (error) {
        summary.failed++;
        summary.errors.add('${file.name}：$error');
      }
      await _yieldToUi();
    }
    if (files.isEmpty) {
      return const _InstallSummary(
        installed: 0,
        skipped: 0,
        failed: 0,
        names: [],
        errors: [],
      );
    }
    return _refreshInstalledPlugins(summary);
  }

  Future<void> toggle(_PluginInfo plugin, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    if (plugin.isBuiltIn) {
      await prefs.setBool(builtInBilibiliEnabledKey, value);
    } else {
      final enabled = (prefs.getStringList(_enabledKey) ?? const []).toSet();
      value ? enabled.add(plugin.id) : enabled.remove(plugin.id);
      await prefs.setStringList(_enabledKey, enabled.toList());
    }
    state = AsyncData(await _load());
    ref.invalidate(enabledMusicPluginsProvider);
  }

  /// 拖拽排序：同步更新列表并持久化顺序，该顺序即插件列表默认展示顺序；
  /// 搜索页音源 Tab 另有一份独立顺序（设置 › 布局 › 搜索页音源排序），
  /// 未自定义时沿用本顺序。
  /// 注意：onReorderItem 回调的 newIndex 已为移除 oldIndex 项后的目标位置，
  /// 无需手动减一。
  Future<void> reorder(int oldIndex, int newIndex) async {
    final items = [...?state.valueOrNull];
    if (oldIndex < 0 || oldIndex >= items.length) return;
    if (newIndex < 0) newIndex = 0;
    if (newIndex > items.length) newIndex = items.length;
    if (newIndex == oldIndex) return;
    final item = items.removeAt(oldIndex);
    items.insert(newIndex, item);
    await applyOrder(items);
  }

  /// 按给定顺序整体保存（分页 Tab 内拖拽时由调用方换算好全量顺序）。
  Future<void> applyOrder(List<_PluginInfo> ordered) async {
    state = AsyncData(ordered);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      pluginOrderKey,
      ordered.map((plugin) => plugin.id).toList(),
    );
    ref.invalidate(enabledMusicPluginsProvider);
  }

  /// 重新读取插件目录与分类表（手动更改分类后刷新列表）。
  Future<void> reload() async {
    state = AsyncData(await _load());
  }

  /// 保存插件用户变量并让运行时按新值重新加载插件。
  Future<void> saveUserVariables(
    _PluginInfo plugin,
    Map<String, String> values,
  ) async {
    if (plugin.isBuiltIn) {
      await saveBilibiliProCredentials(values);
      ref.invalidate(bilibiliLoginConfiguredProvider);
      ref.invalidate(pluginRuntimeProvider);
      ref.invalidate(enabledMusicPluginsProvider);
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final stored = readPluginUserVariables(prefs);
    // 只保留插件当前声明的变量键，卸载或插件更新后消失的键会被清理。
    // 已停用的键（如订阅源的 X-API-KEY）不在声明里，因此存量值也一并
    // 被清掉——不再像以前那样“隐藏但仍保留注入”。
    final declared = plugin.userVariables.map((v) => v.key).toSet();
    final filtered = {
      for (final entry in values.entries)
        if (declared.contains(entry.key) &&
            !isPluginRetiredUserVariable(entry.key) &&
            entry.value.isNotEmpty)
          entry.key: entry.value,
    };
    if (filtered.isEmpty) {
      stored.remove(plugin.id);
    } else {
      stored[plugin.id] = filtered;
    }
    await prefs.setString(pluginUserVariablesKey, jsonEncode(stored));
    // 已加载的插件实例持有旧的 env.userVariables，必须让运行时重建。
    ref.invalidate(pluginRuntimeProvider);
    ref.invalidate(enabledMusicPluginsProvider);
  }

  Future<_InstallSummary> updatePlugin(_PluginInfo plugin) async {
    final url = plugin.sourceUrl;
    if (url == null || url.isEmpty) throw Exception('本地导入的插件没有在线更新地址');
    return installFromUrl(url);
  }

  /// 一键更新全部订阅插件：逐个从安装时记录的来源地址重新拉取安装，
  /// 内容未变的跳过，单个失败不中断其余更新。与单曲更新一致走
  /// _persistScript 的去重合并链路（含偏好与歌单引用迁移）。
  Future<_InstallSummary> updateAll() async {
    final summary = _MutableInstallSummary();
    final online = (state.valueOrNull ?? const <_PluginInfo>[])
        .where((plugin) => plugin.isOnline)
        .toList();
    // 与批量安装一致：整批共用一份目录索引，逐个之间让出事件循环。
    final index = await _newInstallIndex();
    for (final plugin in online) {
      final url = plugin.sourceUrl!.trim();
      try {
        final content = await downloadPluginText(url);
        // 不传 displayName：保留已存在的显示名覆盖，新脚本的名称由元数据
        // 决定（若插件来源后来改名，ID 漂移由去重合并链路负责迁移）。
        await _persistScript(content, url, summary, index: index);
      } catch (error) {
        summary.failed++;
        summary.errors.add('${plugin.name}：$error');
      }
      await _yieldToUi();
    }
    return _refreshInstalledPlugins(summary);
  }

  /// 检测在线音源是否有新版本：只从来源地址拉取比对，**不写盘不安装**。
  ///
  /// 判定口径与安装链路保持一致——双方版本号都可比较时按版本号比大小；
  /// 版本号缺失或为描述性文案时退回内容比对（内容确实变了才算更新），
  /// 避免作者忘改版本号导致「明明更新了却检测不到」。
  /// 单个音源拉取失败只跳过自身，不阻断其余音源的检测。
  Future<List<_PluginUpdate>> checkUpdates() async {
    // 自动检测在启动早期触发，首次加载可能尚未完成，这里等一次 future。
    final plugins = await future;
    final online = plugins
        .where((plugin) => plugin.isOnline)
        .toList(growable: false);
    if (online.isEmpty) return const <_PluginUpdate>[];

    final found = <_PluginUpdate>[];
    for (final plugin in online) {
      try {
        final content = await downloadPluginText(plugin.sourceUrl!.trim());
        final remoteVersion =
            PluginMetadata.parse(content).version?.trim() ?? '';
        final localVersion = plugin.version.trim();
        var newer = false;
        if (remoteVersion.isNotEmpty &&
            PluginMetadata.isComparableVersion(remoteVersion) &&
            PluginMetadata.isComparableVersion(localVersion)) {
          newer =
              PluginMetadata.compareVersions(remoteVersion, localVersion) > 0;
        } else {
          final file = File(plugin.path);
          final localContent = file.existsSync()
              ? await file.readAsString()
              : null;
          newer = localContent == null
              ? false
              : localContent.trim() != content.trim();
        }
        if (newer) {
          found.add(
            _PluginUpdate(
              plugin: plugin,
              remoteVersion: remoteVersion,
              contentHash: content.hashCode,
            ),
          );
        }
      } catch (_) {
        // 断网、源站改版、脚本被墙都只影响单个音源，静默跳过。
      }
      await _yieldToUi();
    }
    return found;
  }

  Future<void> remove(_PluginInfo plugin) async {
    await removeMany([plugin]);
  }

  Future<void> removeMany(Iterable<_PluginInfo> plugins) async {
    final targets = plugins.where((plugin) => !plugin.isBuiltIn).toList();
    if (targets.isEmpty) return;
    for (final plugin in targets) {
      try {
        final file = File(plugin.path);
        if (file.existsSync()) await file.delete();
      } catch (_) {
        // 继续删除其它插件，最后以刷新后的实际列表为准。
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final ids = targets.map((plugin) => plugin.id).toSet();
    final enabled = (prefs.getStringList(_enabledKey) ?? const []).toSet()
      ..removeAll(ids);
    await prefs.setStringList(_enabledKey, enabled.toList());
    final sources = _readSourceUrls(prefs);
    for (final id in ids) {
      sources.remove(id);
    }
    await prefs.setString(_sourceUrlsKey, jsonEncode(sources));
    final variables = readPluginUserVariables(prefs);
    if (variables.isNotEmpty) {
      variables.removeWhere((id, _) => ids.contains(id));
      await prefs.setString(pluginUserVariablesKey, jsonEncode(variables));
    }
    // 显示名覆盖表随插件卸载清理，避免重装同 ID 时残留旧名称。
    final names = readPluginDisplayNames(prefs);
    if (names.isNotEmpty && names.keys.any(ids.contains)) {
      names.removeWhere((id, _) => ids.contains(id));
      await prefs.setString(pluginDisplayNamesKey, jsonEncode(names));
    }
    // 来源标签表同理随卸载清理。
    final labels = readPluginSourceLabels(prefs);
    if (labels.isNotEmpty && labels.keys.any(ids.contains)) {
      labels.removeWhere((id, _) => ids.contains(id));
      await prefs.setString(pluginSourceLabelsKey, jsonEncode(labels));
    }
    state = AsyncData(await _load());
    ref.invalidate(enabledMusicPluginsProvider);
  }

  Future<void> removeAll() async {
    await removeMany(state.valueOrNull ?? const []);
  }
}

final _pluginsProvider =
    AsyncNotifierProvider<_PluginsNotifier, List<_PluginInfo>>(
      _PluginsNotifier.new,
    );

class PluginsPage extends ConsumerStatefulWidget {
  const PluginsPage({super.key, this.showSidebarButton = false});

  final bool showSidebarButton;

  @override
  ConsumerState<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends ConsumerState<PluginsPage> {
  final TextEditingController _installUrlController = TextEditingController();
  bool _busy = false;
  bool _selectionMode = false;
  final Set<String> _selectedIds = <String>{};

  /// 当前选中分栏在「分栏顺序」中的下标。分栏顺序由用户拖动页签自定义
  /// （见 [pluginKindOrderProvider]，缺省回落 [kMusicPluginKindDefaultOrder]），
  /// 因此该下标只相对当前顺序有效，顺序变化后需按分栏标识重新定位。
  int _tabIndex = 0;

  @override
  void dispose() {
    _installUrlController.dispose();
    super.dispose();
  }

  void _showResult(_InstallSummary result) {
    if (!mounted ||
        (result.installed == 0 && result.skipped == 0 && result.failed == 0)) {
      return;
    }
    final details = result.errors.isEmpty
        ? ''
        : '\n${result.errors.take(2).join('\n')}';
    XyNotice.show(
      context,
      message: '${result.message}$details',
      type: result.errors.isEmpty ? XyNoticeType.success : XyNoticeType.warning,
    );
  }

  Future<void> _importLocal() async {
    setState(() => _busy = true);
    try {
      _showResult(
        await ref
            .read(_pluginsProvider.notifier)
            .importPlugin(kindHint: _currentKindHint()),
      );
    } catch (error) {
      // 文件选择器、系统存储权限或插件解析失败都不能静默吞掉，
      // 否则用户点击“本地导入”后看起来像按钮没有反应。
      if (mounted) {
        XyNotice.show(
          context,
          message: '本地导入失败：$error',
          type: XyNoticeType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installFromUrl([String? kindHint]) async {
    final controller = _installUrlController..clear();
    final url = await showDialog<String>(
      context: context,
      useSafeArea: true,
      builder: (sheetContext) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420, maxHeight: 560),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: Theme.of(
                          sheetContext,
                        ).colorScheme.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        Icons.language_rounded,
                        color: Theme.of(sheetContext).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(width: 11),
                    const Expanded(
                      child: Text(
                        '从网络安装插件',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(sheetContext),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  '支持单个 JS 插件直链，以及包含 plugins 数组的 JSON 插件索引。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(sheetContext).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: controller,
                  autofocus: true,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '插件地址',
                    hintText: 'https://example.com/plugin.js',
                    prefixIcon: Icon(Icons.link_rounded),
                  ),
                  onSubmitted: (value) => Navigator.pop(sheetContext, value),
                ),
                const SizedBox(height: 12),
                const Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 17,
                      color: Color(0xFFEC9A29),
                    ),
                    SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '插件拥有网络访问能力，请只安装你信任的来源。',
                        style: TextStyle(
                          fontSize: 11,
                          color: Color(0xFF9A6A29),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(sheetContext),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        onPressed: () =>
                            Navigator.pop(sheetContext, controller.text.trim()),
                        icon: const Icon(Icons.download_rounded),
                        label: const Text('下载并安装'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (url == null || url.trim().isEmpty) return;
    setState(() => _busy = true);
    try {
      final result = await ref
          .read(_pluginsProvider.notifier)
          .installFromUrl(url, kindHint: kindHint);
      _showResult(result);
    } catch (error) {
      if (mounted) {
        XyNotice.show(
          context,
          message: '安装失败：$error',
          type: XyNoticeType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _update(_PluginInfo plugin) async {
    setState(() => _busy = true);
    try {
      _showResult(
        await ref.read(_pluginsProvider.notifier).updatePlugin(plugin),
      );
    } catch (error) {
      if (mounted) {
        XyNotice.show(context, message: '$error', type: XyNoticeType.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 一键更新全部订阅插件：逐个从来源地址重新拉取，内容未变的跳过。
  Future<void> _updateAll() async {
    if (_busy) return;
    final onlineCount =
        ref.read(_pluginsProvider).valueOrNull
            ?.where((plugin) => plugin.isOnline)
            .length ??
        0;
    if (onlineCount == 0) {
      XyNotice.show(
        context,
        message: '没有订阅插件可更新',
        type: XyNoticeType.warning,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      _showResult(await ref.read(_pluginsProvider.notifier).updateAll());
    } catch (error) {
      if (mounted) {
        XyNotice.show(context, message: '$error', type: XyNoticeType.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showPluginInfo(_PluginInfo plugin) async {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('插件信息'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _PluginInfoRow(label: '名称', value: plugin.name),
              _PluginInfoRow(
                label: '格式',
                value: plugin.isStarSea
                    ? '星海（聚合来源标记 _src，一次搜索聚合多平台）'
                    : 'MusicFree 兼容',
              ),
              _PluginInfoRow(label: '作者', value: _displayValue(plugin.author)),
              _PluginInfoRow(label: '版本', value: plugin.version),
              _PluginInfoRow(
                label: '分类',
                value: _kindLabel(plugin.kind),
              ),
              if (plugin.sourceLabel?.trim().isNotEmpty == true)
                _PluginInfoRow(
                  label: '来源',
                  value: plugin.sourceLabel!.trim(),
                ),
              if (plugin.isBuiltIn) const Text('此插件为软件自带音源。'),
              _PluginInfoRow(label: '备注', value: _displayValue(plugin.remark)),
              if (plugin.isOnline) ...[
                const SizedBox(height: 4),
                Text('导入链接', style: TextStyle(fontSize: 12, color: muted)),
                const SizedBox(height: 4),
                SelectableText(
                  plugin.sourceUrl!.trim(),
                  style: TextStyle(
                    fontSize: 13,
                    color: theme.colorScheme.primary,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (!plugin.isBuiltIn)
            TextButton(
              onPressed: () {
                // 先关闭信息弹窗，再弹分类选择，避免两个弹窗叠在一起。
                Navigator.pop(dialogContext);
                _changePluginKind(plugin);
              },
              child: const Text('更改分类'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  static String _displayValue(String? value) {
    final text = value?.trim() ?? '';
    return text.isEmpty ? '暂无' : text;
  }

  Future<void> _showUserVariables(_PluginInfo plugin) async {
    // 「用户 ID」（qq_user_id）是 Baka 音源插件（QQ/酷狗/酷我）的每日
    // 30 首必要变量，三家插件共用同一个变量键：非 Baka 协议插件即使
    // 脚本声明了该变量也隐藏输入行，避免误导。保存时该键随过滤后的
    // variables 一起被清理，不会残留在其它插件上。
    // 订阅源的 X-API-KEY 变量已彻底移除（解析阶段即剔除），不会出现在
    // plugin.userVariables 里，这里无需再额外过滤。
    final variables = plugin.userVariables
        .where(
          (variable) =>
              !(variable.key == 'qq_user_id' &&
                  plugin.kind != _PluginKind.baka),
        )
        .toList();
    if (variables.isEmpty) return;
    final Map<String, String> saved;
    if (plugin.isBuiltIn) {
      try {
        saved = await readBilibiliProCredentials();
      } catch (_) {
        if (mounted) {
          XyNotice.show(context, message: '暂时无法读取本机保存的 B 站登录信息');
        }
        return;
      }
    } else {
      final prefs = await SharedPreferences.getInstance();
      saved = readPluginUserVariables(prefs)[plugin.id] ?? const {};
    }
    if (!mounted) return;
    final controllers = {
      for (final variable in variables)
        variable.key: TextEditingController(text: saved[variable.key] ?? ''),
    };
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('用户变量'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                plugin.isBuiltIn
                    ? 'B 站登录信息仅保存在本机。清空后保存即可恢复匿名使用。'
                    : '${plugin.name} 声明了以下变量，填写后插件可通过 env.getUserVariables() 读取。',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              for (final variable in variables) ...[
                Text(
                  variable.displayName,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (variable.hint?.isNotEmpty == true) ...[
                  const SizedBox(height: 2),
                  Text(
                    variable.hint!,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(
                        dialogContext,
                      ).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                TextField(
                  controller: controllers[variable.key],
                  obscureText: plugin.isBuiltIn,
                  autocorrect: !plugin.isBuiltIn,
                  enableSuggestions: !plugin.isBuiltIn,
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    hintText: variable.hint ?? '请输入 ${variable.displayName}',
                    suffixIcon: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: controllers[variable.key]!,
                      builder: (context, value, _) => value.text.isEmpty
                          ? const SizedBox.shrink()
                          : IconButton(
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () =>
                                  controllers[variable.key]!.clear(),
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(_pluginsProvider.notifier).saveUserVariables(plugin, {
        for (final variable in variables)
          variable.key: controllers[variable.key]!.text.trim(),
      });
    } catch (_) {
      if (mounted) {
        XyNotice.show(context, message: '暂时无法保存插件用户变量');
      }
      return;
    }
    if (mounted) {
      XyNotice.show(
        context,
        message: '已保存 ${plugin.name} 的用户变量',
        type: XyNoticeType.success,
      );
    }
  }

  Future<void> _remove(_PluginInfo plugin) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除插件'),
        content: Text('确定删除“${plugin.name}”吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(_pluginsProvider.notifier).remove(plugin);
    }
  }

  Future<void> _removeSelected(List<_PluginInfo> items) async {
    final selected = items
        .where((plugin) => !plugin.isBuiltIn && _selectedIds.contains(plugin.id))
        .toList();
    if (selected.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('批量删除插件'),
        content: Text('确定删除选中的 ${selected.length} 个插件吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await ref.read(_pluginsProvider.notifier).removeMany(selected);
      if (mounted) {
        setState(() {
          _selectedIds.clear();
          _selectionMode = false;
        });
        XyNotice.show(context, message: '已删除 ${selected.length} 个插件');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeAll(List<_PluginInfo> items) async {
    final removable = items.where((plugin) => !plugin.isBuiltIn).toList();
    if (removable.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除全部插件'),
        content: Text('确定删除全部 ${removable.length} 个插件吗？此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('全部删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await ref.read(_pluginsProvider.notifier).removeAll();
      if (mounted) {
        setState(() {
          _selectedIds.clear();
          _selectionMode = false;
        });
        XyNotice.show(context, message: '已删除全部插件');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final plugins = ref.watch(_pluginsProvider);
    final sidebarOnRight = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.sidebarPosition == SidebarPosition.right,
      ),
    );
    // 当前播放歌曲的来源插件，用于卡片上的「播放中」解析指示。
    final playingPluginId = ref.watch(
      playerProvider.select((state) => state.current?.pluginId),
    );
    // 订阅插件数：决定一键更新按钮是否可用。
    final onlineCount =
        plugins.valueOrNull?.where((plugin) => plugin.isOnline).length ?? 0;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !widget.showSidebarButton || !sidebarOnRight,
        leading: widget.showSidebarButton && !sidebarOnRight
            ? const AppSidebarMenuButton()
            : widget.showSidebarButton
            ? null
            : const BackButton(),
        title: const Text('插件管理'),
        actions: [
          IconButton(
            tooltip: _busy ? '更新中...' : '一键更新订阅插件',
            onPressed: _busy || onlineCount == 0 ? null : _updateAll,
            icon: _busy
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.cloud_sync_rounded),
          ),
          if (widget.showSidebarButton && sidebarOnRight)
            const AppSidebarMenuButton(),
        ],
      ),
      body: XyPageBackground(
        child: plugins.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(child: Text('插件加载失败：$error')),
          data: (items) {
            _selectedIds.removeWhere(
              (id) => !items.any((plugin) => plugin.id == id),
            );
            // 各分类分页计数：BakaMusic/MusicFree/LX/animemusic/其他。
            // 分栏顺序由用户拖动页签自定义并独立持久化（[pluginKindOrderProvider]），
            // 缺失或非法时回落内置顺序 [kMusicPluginKindDefaultOrder]。
            final scheme = Theme.of(context).colorScheme;
            final kinds = [
              for (final key in normalizePluginKindOrder(
                ref.watch(pluginKindOrderProvider).valueOrNull,
              ))
                _kindOfKey(key),
            ];
            final kindCounts = {
              for (final kind in kinds)
                kind: items.where((item) => item.kind == kind).length,
            };
            // 当前分类为空时回退到第一个非空分类，避免停留空页。
            var tabIndex = _tabIndex.clamp(0, kinds.length - 1);
            if (kindCounts[kinds[tabIndex]] == 0) {
              final fallback = kinds
                  .where((kind) => kindCounts[kind]! > 0)
                  .firstOrNull;
              if (fallback != null) {
                tabIndex = kinds.indexOf(fallback);
              }
            }
            // 只显示有插件的分类；全部为空（首次安装、清空插件）时保留
            // 完整分类展示，避免页签整体消失。
            final nonEmptyKinds = kinds
                .where((kind) => kindCounts[kind]! > 0)
                .toList();
            final shownKinds = nonEmptyKinds.isEmpty ? kinds : nonEmptyKinds;
            final visible = items
                .where((item) => item.kind == kinds[tabIndex])
                .toList();
            return Stack(
              children: [
                CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const _PluginHeroBanner(),
                            const SizedBox(height: 10),
                            const _SecurityNotice(),
                            const SizedBox(height: 14),
                            Material(
                              color: scheme.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(16),
                              clipBehavior: Clip.antiAlias,
                              child: const MusicPlatformLoginEntry(),
                            ),
                            const SizedBox(height: 14),
                            _InstallPanel(
                              busy: _busy,
                              onOnline: () =>
                                  _installFromUrl(_currentKindHint()),
                              onLocal: _importLocal,
                              skipVersionCheck: ref.watch(
                                settingsProvider.select(
                                  (value) =>
                                      value
                                          .valueOrNull
                                          ?.pluginInstallSkipVersionCheck ??
                                      false,
                                ),
                              ),
                              onSkipVersionCheckChanged: (value) => ref
                                  .read(settingsProvider.notifier)
                                  .setPluginInstallSkipVersionCheck(value),
                            ),
                            const SizedBox(height: 22),
                            Row(
                              children: [
                                Expanded(
                                  // 分类页签横向排布，窄屏放不下时滚动；空分类
                                  // 不显示（见 shownKinds）。页签支持长按拖动
                                  // 排序，顺序写入 pluginKindOrderProvider。
                                  child: SizedBox(
                                    height: 40,
                                    child: ReorderableListView.builder(
                                      scrollDirection: Axis.horizontal,
                                      buildDefaultDragHandles: false,
                                      padding: EdgeInsets.zero,
                                      itemCount: shownKinds.length,
                                      onReorderItem: _busy
                                          ? (_, _) {}
                                          : _reorderKindTabs,
                                      proxyDecorator:
                                          (child, index, animation) => Material(
                                            color: Colors.transparent,
                                            child: child,
                                          ),
                                      itemBuilder: (context, index) {
                                        final kind = shownKinds[index];
                                        return _KindTab(
                                          key: ValueKey(_kindKey(kind)),
                                          index: index,
                                          icon: _kindIcon(kind),
                                          label:
                                              '${_kindLabel(kind)} ${kindCounts[kind]}',
                                          selected: kinds[tabIndex] == kind,
                                          onTap: _busy
                                              ? null
                                              : () => setState(() {
                                                  _tabIndex = kinds.indexOf(
                                                    kind,
                                                  );
                                                }),
                                        );
                                      },
                                    ),
                                  ),
                                ),
                                if (shownKinds.length > 1)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 4),
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Icon(
                                          Icons.drag_indicator_rounded,
                                          size: 15,
                                          color: scheme.onSurfaceVariant
                                              .withValues(alpha: 0.7),
                                        ),
                                        Text(
                                          '长按拖动',
                                          style: TextStyle(
                                            fontSize: 9,
                                            height: 1.1,
                                            color: scheme.onSurfaceVariant
                                                .withValues(alpha: 0.7),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                            if (visible.any((plugin) => !plugin.isBuiltIn)) ...[
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  OutlinedButton.icon(
                                    onPressed: _busy
                                        ? null
                                        : () => setState(() {
                                            _selectionMode = !_selectionMode;
                                            if (!_selectionMode) {
                                              _selectedIds.clear();
                                            }
                                          }),
                                    icon: Icon(
                                      _selectionMode
                                          ? Icons.close_rounded
                                          : Icons.checklist_rounded,
                                    ),
                                    label: Text(
                                      _selectionMode ? '退出选择' : '批量管理',
                                    ),
                                  ),
                                  if (_selectionMode)
                                    OutlinedButton.icon(
                                      onPressed: _busy
                                          ? null
                                          : () => setState(() {
                                              final visibleIds = visible
                                                  .where(
                                                    (plugin) => !plugin.isBuiltIn,
                                                  )
                                                  .map((plugin) => plugin.id)
                                                  .toSet();
                                              if (visibleIds.every(
                                                _selectedIds.contains,
                                              )) {
                                                _selectedIds.removeAll(
                                                  visibleIds,
                                                );
                                              } else {
                                                _selectedIds.addAll(visibleIds);
                                              }
                                            }),
                                      icon: const Icon(
                                        Icons.select_all_rounded,
                                      ),
                                      label: const Text('全选'),
                                    ),
                                  if (_selectionMode)
                                    FilledButton.icon(
                                      onPressed: _busy || _selectedIds.isEmpty
                                          ? null
                                          : () => _removeSelected(items),
                                      icon: const Icon(
                                        Icons.delete_outline_rounded,
                                      ),
                                      label: Text(
                                        '删除选中（${_selectedIds.length}）',
                                      ),
                                    ),
                                  OutlinedButton.icon(
                                    onPressed: _busy
                                        ? null
                                        : () => _removeAll(items),
                                    icon: const Icon(
                                      Icons.delete_sweep_outlined,
                                    ),
                                    label: const Text('删除全部'),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '拖动插件左侧的手柄排序，从上到下即插件列表顺序；分类 Tab 的左右顺序可在 设置 › 布局 中调整。',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                            const SizedBox(height: 12),
                          ],
                        ),
                      ),
                    ),
                    if (visible.isEmpty)
                      SliverPadding(
                        // 读取注入的悬浮元素遮挡高度（底栏/迷你播放栏），
                        // 最后一个插件不被悬浮元素盖住。
                        padding: EdgeInsets.fromLTRB(
                          16,
                          0,
                          16,
                          MediaQuery.paddingOf(context).bottom + 24,
                        ),
                        sliver: SliverToBoxAdapter(
                          child: _EmptyPlugins(
                            onOnline: () =>
                                _installFromUrl(_currentKindHint()),
                            onLocal: _importLocal,
                            hint: items.isEmpty
                                ? '还没有安装插件'
                                : '还没有${_kindLabel(kinds[tabIndex])}音源',
                            actionLabel: items.isEmpty ? '输入插件地址' : '安装到当前分类',
                          ),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          16,
                          0,
                          16,
                          MediaQuery.paddingOf(context).bottom + 24,
                        ),
                        sliver: SliverReorderableList(
                          onReorderItem: (oldIndex, newIndex) =>
                              _reorderInTab(items, visible, oldIndex, newIndex),
                          itemCount: visible.length,
                          itemBuilder: (context, index) {
                            final plugin = visible[index];
                            return Padding(
                              key: ValueKey(plugin.id),
                              padding: EdgeInsets.only(
                                bottom: index == visible.length - 1 ? 0 : 10,
                              ),
                              // 批量选择模式下不显示拖拽手柄，避免与勾选冲突。
                              child: _PluginCard(
                                plugin: plugin,
                                dragIndex: _selectionMode || plugin.isBuiltIn
                                    ? -1
                                    : index,
                                busy: _busy,
                                selectable: _selectionMode && !plugin.isBuiltIn,
                                selected: _selectedIds.contains(plugin.id),
                                isPlaying: playingPluginId == plugin.id,
                                onSelect: (value) => setState(() {
                                  value
                                      ? _selectedIds.add(plugin.id)
                                      : _selectedIds.remove(plugin.id);
                                }),
                                onToggle: (value) => ref
                                    .read(_pluginsProvider.notifier)
                                    .toggle(plugin, value),
                                onInfo: () => _showPluginInfo(plugin),
                                onUserVariables: plugin.userVariables.isEmpty
                                    ? null
                                    : () => _showUserVariables(plugin),
                                onUpdate: !plugin.isOnline
                                    ? null
                                    : () => _update(plugin),
                                onRemove: () => _remove(plugin),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
                if (_busy)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: LinearProgressIndicator(
                      minHeight: 2,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 分页 Tab 内拖拽排序：先在当前分类子列表内完成移动，再把新顺序
  /// 回填到全量列表中同类插件占用的位置槽，最后整体持久化，保证四个
  /// Tab 的相对顺序互不干扰。
  void _reorderInTab(
    List<_PluginInfo> all,
    List<_PluginInfo> visible,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 || oldIndex >= visible.length) return;
    if (visible[oldIndex].isBuiltIn) return;
    if (visible.first.isBuiltIn && newIndex < 1) newIndex = 1;
    if (newIndex < 0) newIndex = 0;
    if (newIndex > visible.length) newIndex = visible.length;
    if (newIndex == oldIndex) return;
    final moved = visible.removeAt(oldIndex);
    visible.insert(newIndex, moved);
    final positions = <int>[
      for (var i = 0; i < all.length; i++)
        if (all[i].kind == moved.kind) i,
    ];
    final merged = [...all];
    for (var v = 0; v < visible.length && v < positions.length; v++) {
      merged[positions[v]] = visible[v];
    }
    ref.read(_pluginsProvider.notifier).applyOrder(merged);
  }

  /// 分类显示名（空态文案用）。
  static String _kindLabel(_PluginKind kind) => switch (kind) {
    _PluginKind.baka => 'BakaMusic',
    _PluginKind.musicfree => 'MusicFree',
    _PluginKind.lx => 'LX',
    _PluginKind.animemusic => 'animemusic',
    _PluginKind.other => '其他',
  };

  /// 分类页签图标（与此前固定 ButtonSegment 的图标保持一致）。
  static IconData _kindIcon(_PluginKind kind) => switch (kind) {
    _PluginKind.baka => Icons.hub_rounded,
    _PluginKind.musicfree => Icons.extension_rounded,
    _PluginKind.lx => Icons.cable_rounded,
    _PluginKind.animemusic => Icons.cloud_rounded,
    _PluginKind.other => Icons.category_rounded,
  };

  /// 分栏分类对应的持久化标识（写入插件分类覆盖表用）。
  static String _kindKey(_PluginKind kind) => switch (kind) {
    _PluginKind.baka => pluginKindBaka,
    _PluginKind.musicfree => pluginKindMusicFree,
    _PluginKind.lx => pluginKindLx,
    _PluginKind.animemusic => pluginKindAnimemusic,
    _PluginKind.other => pluginKindOther,
  };

  /// 分栏标识 → 枚举（把 [normalizePluginKindOrder] 的结果转成页签用的枚举）。
  static _PluginKind _kindOfKey(String key) => switch (key) {
    pluginKindBaka => _PluginKind.baka,
    pluginKindMusicFree => _PluginKind.musicfree,
    pluginKindLx => _PluginKind.lx,
    pluginKindAnimemusic => _PluginKind.animemusic,
    _ => _PluginKind.other,
  };

  /// 当前分栏顺序对应的枚举列表（读 [pluginKindOrderProvider]，缺失或非法
  /// 时由 [normalizePluginKindOrder] 回落内置顺序）。
  List<_PluginKind> _orderedKinds() => [
    for (final key in normalizePluginKindOrder(
      ref.read(pluginKindOrderProvider).valueOrNull,
    ))
      _kindOfKey(key),
  ];

  /// 页签拖动排序：只在「当前显示的分栏」（空分类不显示）之间重排，隐藏的
  /// 空分栏保持它在完整顺序里的槽位不动；写盘后把 [_tabIndex] 重新指向
  /// 拖动前的选中分栏，避免顺序变化把选中项挪到别的分类上。
  ///
  /// [newIndex] 来自 `ReorderableListView.onReorderItem`，已是「移除源项后」
  /// 的目标位置，无需再修正。
  Future<void> _reorderKindTabs(int oldIndex, int newIndex) async {
    final plugins = ref.read(_pluginsProvider).valueOrNull;
    if (plugins == null) return;
    final kinds = _orderedKinds();
    final nonEmpty = [
      for (final kind in kinds)
        if (plugins.any((item) => item.kind == kind)) kind,
    ];
    final shown = nonEmpty.isEmpty ? kinds : nonEmpty;
    if (oldIndex < 0 || oldIndex >= shown.length) return;
    final target = newIndex;
    if (target < 0 || target >= shown.length || target == oldIndex) return;
    final reordered = [...shown];
    final moved = reordered.removeAt(oldIndex);
    reordered.insert(target, moved);
    // 显示分栏在完整顺序里的槽位：把重排结果按槽位写回，空分栏原位保留。
    final slots = [
      for (var i = 0; i < kinds.length; i++)
        if (shown.contains(kinds[i])) i,
    ];
    final next = [...kinds];
    for (var i = 0; i < slots.length && i < reordered.length; i++) {
      next[slots[i]] = reordered[i];
    }
    final selectedKind = kinds[_tabIndex.clamp(0, kinds.length - 1)];
    await ref.read(pluginKindOrderProvider.notifier).setOrder([
      for (final kind in next) _kindKey(kind),
    ]);
    if (!mounted) return;
    setState(() => _tabIndex = next.indexOf(selectedKind));
  }

  /// 当前分栏的分类标识：单文件安装（直链/本地文件）无法从脚本内容区分
  /// BakaMusic 与 MusicFree，用用户所在分栏作为分类提示。
  String _currentKindHint() {
    final kinds = _orderedKinds();
    final index = _tabIndex.clamp(0, kinds.length - 1);
    return _kindKey(kinds[index]);
  }

  /// 手动更改插件分类：多契约插件（同时兼容 BakaMusic/MusicFree/LX）
  /// 脚本内容完全重叠、自动识别无法可靠区分，提供手动归位入口。
  Future<void> _changePluginKind(_PluginInfo plugin) async {
    final chosen = await showDialog<_PluginKind>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text('${plugin.name} 的分类'),
        children: [
          for (final kind in _orderedKinds())
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, kind),
              child: Row(
                children: [
                  Icon(_kindIcon(kind), size: 20),
                  const SizedBox(width: 12),
                  Text(
                    _kindLabel(kind),
                    style: TextStyle(
                      fontWeight: kind == plugin.kind
                          ? FontWeight.w800
                          : FontWeight.w400,
                    ),
                  ),
                  if (kind == plugin.kind) ...[
                    const Spacer(),
                    const Icon(Icons.check_rounded, size: 18),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
    if (chosen == null || chosen == plugin.kind) return;
    final prefs = await SharedPreferences.getInstance();
    final kinds = readPluginKinds(prefs)..[plugin.id] = _kindKey(chosen);
    await prefs.setString(pluginKindsKey, jsonEncode(kinds));
    if (!mounted) return;
    await ref.read(_pluginsProvider.notifier).reload();
    ref.invalidate(enabledMusicPluginsProvider);
  }
}

/// 分类页签：外观与此前的分段按钮一致（图标 + 名称 + 插件数），但承载
/// 「点击切换分栏 + 长按拖动排序」两种交互。SegmentedButton 的段是纯数据，
/// 无法挂拖动监听，故改用自绘胶囊 + [ReorderableDelayedDragStartListener]。
class _KindTab extends StatelessWidget {
  const _KindTab({
    super.key,
    required this.index,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  /// 在可重排列表中的下标（拖动监听按它定位）。
  final int index;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return ReorderableDelayedDragStartListener(
      index: index,
      child: Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Material(
          color: selected
              ? scheme.secondaryContainer
              : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
          shape: StadiumBorder(
            side: BorderSide(
              color: selected
                  ? scheme.secondary.withValues(alpha: 0.45)
                  : scheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 16, color: foreground),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: foreground,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SecurityNotice extends StatelessWidget {
  const _SecurityNotice();

  @override
  Widget build(BuildContext context) {
    return XyPanel(
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.security_rounded,
            size: 21,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '插件脚本可访问网络并参与在线音乐解析。关闭插件会保留文件，但不会将其列为启用来源。',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InstallPanel extends StatelessWidget {
  const _InstallPanel({
    required this.busy,
    required this.onOnline,
    required this.onLocal,
    required this.skipVersionCheck,
    required this.onSkipVersionCheckChanged,
  });

  final bool busy;
  final VoidCallback onOnline;
  final VoidCallback onLocal;

  /// 安装插件不校验版本：开启后新内容始终覆盖已安装的同 ID 插件。
  final bool skipVersionCheck;
  final ValueChanged<bool> onSkipVersionCheckChanged;

  @override
  Widget build(BuildContext context) {
    return XyPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '安装插件',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 5),
          Text(
            '与电脑端一致，支持网络直链、JSON 插件索引和本地文件。'
            '单文件插件无法自动区分 BakaMusic/MusicFree，按当前分栏归入对应分类。',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: busy ? null : onOnline,
                  icon: const Icon(Icons.language_rounded),
                  label: const Text('在线安装'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: busy ? null : onLocal,
                  icon: const Icon(Icons.file_open_outlined),
                  label: const Text('本地导入'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 关闭时（默认）同 ID 插件的新内容版本更低则不覆盖，避免多个
          // 订阅源互相覆盖；开启后始终以最新拉取的内容覆盖。
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile.adaptive(
              value: skipVersionCheck,
              onChanged: busy ? null : onSkipVersionCheckChanged,
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('安装插件不校验版本', style: TextStyle(fontSize: 14)),
              subtitle: Text(
                '开启后新内容始终覆盖同 ID 插件（可能被低版本订阅源覆盖）',
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyPlugins extends StatelessWidget {
  const _EmptyPlugins({
    required this.onOnline,
    required this.onLocal,
    this.hint = '还没有安装插件',
    this.actionLabel = '输入插件地址',
  });

  final VoidCallback onOnline;
  final VoidCallback onLocal;

  /// 空态文案：整个插件目录为空与当前分页（普通插件/LX 音源）为空
  /// 提示不同。
  final String hint;
  final String actionLabel;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Icon(
            Icons.extension_off_outlined,
            size: 54,
            color: Theme.of(
              context,
            ).colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
          ),
          const SizedBox(height: 12),
          Text(hint, style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            '从网络地址或本地文件安装兼容插件',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          TextButton(onPressed: onOnline, child: Text(actionLabel)),
        ],
      ),
    );
  }
}

class _PluginCard extends StatelessWidget {
  const _PluginCard({
    required this.plugin,
    required this.dragIndex,
    required this.busy,
    required this.selectable,
    required this.selected,
    required this.isPlaying,
    required this.onSelect,
    required this.onToggle,
    required this.onInfo,
    required this.onUserVariables,
    required this.onUpdate,
    required this.onRemove,
  });

  final _PluginInfo plugin;

  /// 拖拽手柄对应的列表下标；小于 0（批量选择模式）时不显示手柄。
  final int dragIndex;
  final bool busy;
  final bool selectable;
  final bool selected;

  /// 当前播放歌曲正由该插件解析（播放解析指示）。
  final bool isPlaying;
  final ValueChanged<bool> onSelect;
  final ValueChanged<bool> onToggle;
  final VoidCallback onInfo;
  final VoidCallback? onUserVariables;
  final VoidCallback? onUpdate;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final builtInNameColor = dark
        ? const Color(0xFFD6AF65)
        : const Color(0xFF8C6424);
    return Container(
      padding: const EdgeInsets.fromLTRB(7, 12, 7, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(XyRadii.large),
        border: Border.all(
          color: dark ? XyColors.darkBorder : XyColors.lightBorder,
        ),
      ),
      child: Row(
        children: [
          if (selectable)
            Checkbox(
              value: selected,
              onChanged: busy ? null : (value) => onSelect(value ?? false),
            )
          else if (dragIndex >= 0)
            // 只有拖拽手柄区域可以发起排序拖拽，卡片其它位置不响应。
            ReorderableDragStartListener(
              index: dragIndex,
              child: SizedBox(
                width: 36,
                height: 46,
                child: Icon(
                  Icons.drag_indicator_rounded,
                  size: 22,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (plugin.isBuiltIn)
                  Text(
                    '此插件为软件自带音源。',
                    style: TextStyle(
                      fontSize: 11,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        plugin.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: plugin.isBuiltIn ? builtInNameColor : null,
                        ),
                      ),
                    ),
                    if (plugin.isStarSea) ...[
                      const SizedBox(width: 6),
                      _StarSeaBadge(),
                    ],
                    if (plugin.sourceLabel?.trim().isNotEmpty == true) ...[
                      const SizedBox(width: 6),
                      _PluginSourceBadge(label: plugin.sourceLabel!.trim()),
                    ],
                    if (isPlaying) ...[
                      const SizedBox(width: 6),
                      const _PlayingBadge(),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  [
                    'v${plugin.version}',
                    if (plugin.author?.isNotEmpty == true) plugin.author!,
                    if (!plugin.isBuiltIn) plugin.isOnline ? '在线' : '本地',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          // 在线插件在卡片上直接暴露更新入口（三点菜单里也有同项），
          // 订阅插件频繁迭代，藏太深用户找不到更新导致旧版本越用越旧。
          if (onUpdate != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 20,
              tooltip: '检查并安装更新',
              onPressed: busy ? null : onUpdate,
              icon: const Icon(Icons.refresh_rounded),
            ),
          Switch(value: plugin.enabled, onChanged: busy ? null : onToggle),
          PopupMenuButton<String>(
            enabled: !busy,
            onSelected: (value) {
              if (value == 'info') onInfo();
              if (value == 'variables') onUserVariables?.call();
              if (value == 'update') onUpdate?.call();
              if (value == 'remove') onRemove();
            },
            itemBuilder: (context) => [
              const PopupMenuItem(value: 'info', child: Text('插件信息')),
              if (onUserVariables != null)
                const PopupMenuItem(value: 'variables', child: Text('用户变量')),
              if (onUpdate != null)
                const PopupMenuItem(value: 'update', child: Text('检查并安装更新')),
              if (!plugin.isBuiltIn)
                const PopupMenuItem(value: 'remove', child: Text('卸载插件')),
            ],
          ),
        ],
      ),
    );
  }
}

class _StarSeaBadge extends StatelessWidget {
  const _StarSeaBadge();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        '星海',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 音源来源徽标（IKUN / 聆澜…）。
///
/// 多租户订阅源里同一插件（如「QQ音乐」）按 `?source=` 有多个授权版本，
/// 它们名称完全相同、靠 ID 后缀区分才能并存。ID 不适合展示，故在名称旁
/// 挂一个来源小标签，让用户在列表里一眼分辨这条音源来自哪个渠道。
class _PluginSourceBadge extends StatelessWidget {
  const _PluginSourceBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.tertiary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 当前播放歌曲正由该插件解析的指示徽章。
class _PlayingBadge extends StatelessWidget {
  const _PlayingBadge();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.tertiary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.graphic_eq_rounded, size: 10, color: color),
          const SizedBox(width: 3),
          Text(
            '播放中',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: color,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
  }
}

/// 插件管理页顶部横幅：说明插件把搜索范围扩展到全网音源。
class _PluginHeroBanner extends StatelessWidget {
  const _PluginHeroBanner();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.primary;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(XyRadii.large),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            color.withValues(alpha: 0.14),
            color.withValues(alpha: 0.04),
          ],
        ),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(Icons.library_music_rounded, size: 24, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '你的音乐，更多来源',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 3),
                Text(
                  '安装普通插件或 LX 音源，聚合搜索、播放全网歌曲',
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PluginInfoRow extends StatelessWidget {
  const _PluginInfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 3),
          Text(value),
        ],
      ),
    );
  }
}

/// 自动检测音源更新的忽略表键：记录用户点过「取消」的音源版本，
/// 同一版本不再重复弹窗；源站再出新版本时照常提示。
const _autoUpdateIgnoredKey = 'pluginAutoUpdateIgnoredVersions';

/// 自动检测在单次进程内只跑一次（根节点可能因主题/背景切换重建）。
bool _autoUpdateStarted = false;

/// 自动检测发现的待更新音源。
class _PluginUpdate {
  const _PluginUpdate({
    required this.plugin,
    required this.remoteVersion,
    required this.contentHash,
  });

  final _PluginInfo plugin;
  final String remoteVersion;
  final int contentHash;

  /// 用户「取消」后用于去重的指纹：有版本号用版本号，否则用内容指纹，
  /// 这样作者忘升版本号时也不会每次启动都弹。
  String get fingerprint =>
      remoteVersion.isNotEmpty ? remoteVersion : 'content-$contentHash';

  /// 弹窗中的一行描述：`QQ音乐 1.0.0 → 1.1.0`。
  String get description {
    final local = plugin.version.trim();
    final remote = remoteVersion.isNotEmpty ? remoteVersion : '新内容';
    if (local.isEmpty) return '${plugin.name} → $remote';
    return '${plugin.name} $local → $remote';
  }
}

/// 更新弹窗的用户选择：
/// - [update] 立即更新（沿用音源栏更新链路）；
/// - [later] 下次再说——不记录任何状态，只要没更新，下次启动继续弹；
/// - [ignore] 忽略此版本——记下当前版本指纹，同一版本不再提醒。
enum _AutoUpdateChoice { update, later, ignore }

/// 读取「取消过的版本」表；损坏或缺失时按空表处理。
Map<String, String> _readAutoUpdateIgnored(SharedPreferences prefs) {
  final raw = prefs.getString(_autoUpdateIgnoredKey);
  if (raw == null || raw.trim().isEmpty) return <String, String>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return <String, String>{};
    return <String, String>{
      for (final entry in decoded.entries)
        if (entry.value is String) entry.key.toString(): entry.value as String,
    };
  } catch (_) {
    return <String, String>{};
  }
}

/// 等待可用的弹窗 context：自动检测在启动早期触发，路由/Overlay 可能
/// 尚未挂载完成，这里最多等约 6 秒，期间每 300ms 重试一次。
Future<BuildContext?> _waitDialogContext(
  BuildContext? Function() contextOf,
) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    final ctx = contextOf();
    if (ctx != null && ctx.mounted) return ctx;
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  return null;
}

/// 启动后自动检测音源更新：发现新版本时弹窗，三个按钮：
/// 「更新」直接复用音源栏更新按钮的同一条链路；「忽略此版本」记下当前
/// 版本指纹，同一版本不再打扰；「下次再说」不记录状态，只要没更新，
/// 下次启动继续弹窗提醒。
///
/// 「更新」按钮**不跳转任何网页**，直接复用音源栏更新按钮的同一条链路
/// （`updatePlugin` → 从来源地址重新拉取 → 版本校验/去重合并 → 刷新列表
/// 与启用列表），因此行为与手动更新完全一致。
///
/// [contextOf] 延迟取弹窗用的 context：根节点自身位于 MaterialApp 之上，
/// 没有 Navigator，必须由调用方提供路由内的 context。
Future<void> autoCheckSourceUpdates(
  BuildContext? Function() contextOf,
  WidgetRef ref,
) async {
  if (_autoUpdateStarted) return;
  _autoUpdateStarted = true;

  List<_PluginUpdate> updates;
  try {
    updates = await ref.read(_pluginsProvider.notifier).checkUpdates();
  } catch (error) {
    AppLogStore.instance.add(
      '[音源自动更新] 检测失败：$error',
      level: AppLogLevel.warning,
    );
    return;
  }
  if (updates.isEmpty) return;

  final prefs = await SharedPreferences.getInstance();
  final ignored = _readAutoUpdateIgnored(prefs);
  final pending = updates
      .where((update) => ignored[update.plugin.id] != update.fingerprint)
      .toList(growable: false);
  if (pending.isEmpty) return;

  final dialogContext = await _waitDialogContext(contextOf);
  if (dialogContext == null || !dialogContext.mounted) return;

  final topChoice = await showTopUpdateNotice(
    dialogContext,
    title: pending.length == 1
        ? '插件有新版本 ${pending.first.remoteVersion}'
        : '插件有新版本',
    content: pending.map((update) => update.description).join('；'),
    publishedAt: '',
    primaryLabel: '更新',
    onPrimary: () {},
    // 插件更新提醒必须由用户明确选「更新」或「忽略」：点卡片以外区域
    // 不关闭，避免随手点屏幕就把提醒弄丢后又反复弹。
    dismissible: false,
  );
  final choice = topChoice == true ? _AutoUpdateChoice.update : _AutoUpdateChoice.ignore;

  if (choice == _AutoUpdateChoice.ignore) {
    for (final update in pending) {
      ignored[update.plugin.id] = update.fingerprint;
    }
    await prefs.setString(_autoUpdateIgnoredKey, jsonEncode(ignored));
    return;
  }
  if (choice != _AutoUpdateChoice.update) {
    // 「下次再说」：什么都不记，下次启动只要音源仍未更新就继续弹窗。
    return;
  }

  // 与音源栏「更新」按钮同一链路：逐个更新，单个失败不中断其余。
  final summary = _MutableInstallSummary();
  for (final update in pending) {
    try {
      final result = await ref
          .read(_pluginsProvider.notifier)
          .updatePlugin(update.plugin);
      summary.installed += result.installed;
      summary.skipped += result.skipped;
      summary.failed += result.failed;
      summary.names.addAll(result.names);
      summary.errors.addAll(result.errors);
    } catch (error) {
      summary.failed++;
      summary.errors.add('${update.plugin.name}：$error');
    }
  }
  // 更新完成后清掉这些音源的忽略记录，后续新版本可继续提示。
  for (final update in pending) {
    ignored.remove(update.plugin.id);
  }
  await prefs.setString(_autoUpdateIgnoredKey, jsonEncode(ignored));

  final noticeContext = await _waitDialogContext(contextOf);
  if (noticeContext == null || !noticeContext.mounted) return;
  final frozen = summary.freeze();
  XyNotice.show(
    noticeContext,
    message: frozen.errors.isEmpty
        ? frozen.message
        : '${frozen.message}；${frozen.errors.first}',
    type: frozen.errors.isEmpty ? XyNoticeType.success : XyNoticeType.warning,
  );
}
