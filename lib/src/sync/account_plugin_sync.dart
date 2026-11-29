import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/auth_provider.dart';
import '../core/db_path.dart';
import '../rust/api.dart';
import '../plugins/plugin_metadata.dart';
import '../plugins/plugin_runtime.dart';

/// 账号云同步的插件部分。
///
/// 插件脚本与电脑版使用同一份 `plugins.json` 数据格式，脚本内容使用
/// 反转 Base64 保存，避免上传时被网关误判为可执行脚本。下载时会自动
/// 写入移动端插件目录，并恢复云端的启用状态和来源地址。
class AccountPluginSync {
  // v3：v2 时期云端数据可能被清空（如管理端 clear_sync_data）而本地哈希
  // 仍命中，导致插件永久不再上传；升级后强制重传一次重建云端快照。
  static const _lastHashPrefix = 'account_cloud_sync_plugins_hash_v3_';
  static const _enabledKey = 'mobileEnabledPlugins';
  static const _sourceUrlsKey = 'mobilePluginSourceUrlsV1';
  static const _maxPluginBytes = 5 * 1024 * 1024;

  /// 最近一次 plugin_sync_download 拿到的云端插件索引（id → 版本）。
  /// sync() 会把它传给 uploadIfChanged，用于确认云端快照未被清空。
  static Map<String, String>? _lastCloudPlugins;

  static String _key(String accountId) => '$_lastHashPrefix${accountId.trim()}';

  static Future<PluginSyncResult> sync(
    AuthNotifier auth,
    ProviderContainer container,
  ) async {
    // 先下载再上传，避免新设备的空插件目录覆盖云端已有插件。
    final downloaded = await download(auth, container);
    final uploaded = await uploadIfChanged(
      auth,
      container,
      cloudPlugins: _lastCloudPlugins,
    );
    return PluginSyncResult(
      downloadedPlugins: downloaded.downloadedPlugins,
      uploadedPlugins: uploaded?.uploadedPlugins ?? 0,
      noChange: uploaded?.noChange ?? true,
      errors: [...downloaded.errors, ...?uploaded?.errors],
    );
  }

  static Future<PluginSyncResult?> uploadIfChanged(
    AuthNotifier auth,
    ProviderContainer container, {
    Map<String, String>? cloudPlugins,
  }) async {
    final accountId = _accountId(auth);
    final plugins = await _readLocalPlugins(container);
    final hash = _hash(plugins);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_key(accountId)) == hash) {
      if (plugins.isEmpty) return PluginSyncResult(noChange: true);
      // 自动同步路径（无云端快照可比对）或云端快照已覆盖全部本地插件时跳过；
      // 云端数据被清空/回滚后，仅凭本地哈希会让上传永久跳过，
      // 「查看云数据」将一直显示 0，因此云端缺失时强制重传。
      if (cloudPlugins == null || _cloudCovers(cloudPlugins, plugins)) {
        return PluginSyncResult(noChange: true);
      }
    }
    final result = await _upload(auth, accountId, plugins);
    // 只有全部插件都成功上传后才记录哈希；部分失败时保留重试机会，
    // 否则一次网络抖动会让后续自动同步永久跳过这批插件。
    if (result.errors.isEmpty) {
      await prefs.setString(_key(accountId), hash);
    }
    return result;
  }

  /// 云端快照是否已包含全部本地插件（按 id + 版本号比对）。
  static bool _cloudCovers(
    Map<String, String> cloudPlugins,
    List<Map<String, dynamic>> local,
  ) => local.every((plugin) {
    final id = plugin['id']?.toString() ?? '';
    if (id.isEmpty) return false;
    return cloudPlugins[id] == (plugin['version']?.toString() ?? '0');
  });

  static Future<PluginSyncResult> upload(
    AuthNotifier auth,
    ProviderContainer container,
  ) async {
    final accountId = _accountId(auth);
    final plugins = await _readLocalPlugins(container);
    final result = await _upload(auth, accountId, plugins);
    final prefs = await SharedPreferences.getInstance();
    if (result.errors.isEmpty) {
      await prefs.setString(_key(accountId), _hash(plugins));
    }
    return result;
  }

  static Future<PluginSyncResult> _upload(
    AuthNotifier auth,
    String accountId,
    List<Map<String, dynamic>> plugins,
  ) async {
    final result = PluginSyncResult._();
    if (plugins.isEmpty) {
      // 服务端当前接口没有“清空插件快照”操作；空目录不上传，避免
      // 新设备登录时误清除云端数据。删除同步会在后续非空快照上传时
      // 由 is_first=true 重建快照。
      return result;
    }
    for (var index = 0; index < plugins.length; index++) {
      final plugin = plugins[index];
      try {
        await auth.requestBackendAction('plugin_sync_upload_one', {
          'user_id': accountId,
          'plugin': plugin,
          'is_first': index == 0,
        }, fetchTimeoutMs: 60000);
        result.uploadedPlugins++;
      } catch (error) {
        result.errors.add('${plugin['name'] ?? plugin['id']} 上传失败：$error');
      }
    }
    return result;
  }

  static Future<PluginSyncResult> download(
    AuthNotifier auth,
    ProviderContainer container,
  ) async {
    final result = PluginSyncResult._();
    final accountId = _accountId(auth);
    final data = await auth.requestBackendAction('plugin_sync_download', {
      'user_id': accountId,
    }, fetchTimeoutMs: 60000);
    final raw = data['plugins'];
    if (raw is! List || raw.isEmpty) {
      _lastCloudPlugins = const <String, String>{};
      return result;
    }
    // 记录云端插件索引，供 uploadIfChanged 校验云端快照覆盖情况。
    _lastCloudPlugins = {
      for (final value in raw.whereType<Map>())
        if (value['id'] != null)
          value['id'].toString(): value['version']?.toString() ?? '0',
    };

    final dataDir = await container.read(appDataDirProvider.future);
    final pluginDir = Directory(p.join(dataDir, 'plugins'));
    if (!pluginDir.existsSync()) pluginDir.createSync(recursive: true);
    final prefs = await SharedPreferences.getInstance();
    final enabled = (prefs.getStringList(_enabledKey) ?? const <String>[])
        .toSet();
    final sourceUrls = _readSourceUrls(prefs);
    // 插件用户变量（baka 等插件的 QQ音乐 L1/L2 token 等）必须随云同步
    // 一并恢复，否则脚本虽在、来源却不可用，歌单来源标签一直无效。
    final userVariables = readPluginUserVariables(prefs);

    // 云端条目按“脚本内容指纹”去重，而不是按归一化 id：后端可能因重复
    // 上传或插件改名为同一插件保留多条记录（同一脚本、不同 id，例如
    // `animemusic` 与 `animemusic聚合`），按 id 去重识别不出来，逐条处理
    // 会把同一插件恢复成多份，导致重登后插件数翻倍且无法去重。
    // 同一内容只保留一条，优先保留非兜底 id、导入时间更新的那条。
    final uniqueItems = <String, Map<String, dynamic>>{};
    for (final value in raw.whereType<Map>()) {
      final item = Map<String, dynamic>.from(value);
      final requestedId = item['id']?.toString().trim() ?? '';
      final rawScript = item['script']?.toString() ?? '';
      final key = rawScript.isEmpty
          ? 'id:$requestedId|${item['name']}|${item['version']}'
          : 'md5:${_scriptDigest(rawScript)}';
      final existing = uniqueItems[key];
      if (existing == null || _preferCloudItem(item, existing)) {
        uniqueItems[key] = item;
      }
    }

    for (final item in uniqueItems.values) {
      final encoded =
          item['scriptEncoded'] == true || item['script_encoded'] == true;
      final rawScript = item['script']?.toString() ?? '';
      if (rawScript.isEmpty) {
        result.errors.add('${item['name'] ?? item['id'] ?? '未知插件'}缺少脚本');
        continue;
      }
      try {
        final script = encoded ? _decodeScript(rawScript) : rawScript;
        _validateScript(script);
        final metadata = PluginMetadata.parse(script);
        final requestedId = item['id']?.toString().trim() ?? '';
        final id = _safePluginId(
          requestedId.isNotEmpty
              ? requestedId
              : metadata.id ?? metadata.name ?? 'plugin',
          script: script,
        );
        final file = File(p.join(pluginDir.path, '$id.js'));
        final incomingVersion =
            item['version']?.toString() ?? metadata.version ?? '0';
        // 本地可能已用别的文件名保存了同一份脚本（历史归一化规则不同、
        // 中文 id 曾被塌缩等）。内容一致即同一插件，直接复用既有文件，
        // 不再写第二份副本——这是“登录确认云同步后插件数翻倍”的主要来源。
        if (!file.existsSync()) {
          final digest = _scriptDigest(script);
          final scriptLength = utf8.encode(script).length;
          var reused = false;
          for (final candidate in pluginDir.listSync().whereType<File>()) {
            if (p.extension(candidate.path).toLowerCase() != '.js') continue;
            try {
              if (await candidate.length() != scriptLength) continue;
              if (_scriptDigest(await candidate.readAsString()) != digest) {
                continue;
              }
              _restoreState(
                item,
                p.basenameWithoutExtension(candidate.path),
                enabled,
                sourceUrls,
                userVariables,
              );
              reused = true;
              break;
            } catch (_) {
              // 损坏脚本不参与比对。
            }
          }
          if (reused) continue;
        }
        // 本地可能残留旧命名副本（早期版本曾按原始名称落盘，未归一化
        // 成小写连字符 id），扫描同 metadata id 的旧文件：同一插件只保留
        // 一份，避免重登后目录里新旧命名并存导致插件数翻倍。
        File? legacyFile;
        if (!file.existsSync()) {
          for (final f in pluginDir.listSync().whereType<File>()) {
            if (p.extension(f.path).toLowerCase() != '.js') continue;
            if (p.basenameWithoutExtension(f.path) == id) {
              legacyFile = f;
              break;
            }
            try {
              final localMeta =
                  PluginMetadata.parse(await f.readAsString());
              if ((localMeta.id ?? '').isNotEmpty &&
                  _safePluginId(localMeta.id!) == id) {
                legacyFile = f;
                break;
              }
            } catch (_) {
              // 损坏脚本不视为同插件副本。
            }
          }
        }
        if (legacyFile != null && legacyFile.path != file.path) {
          final legacyMeta =
              PluginMetadata.parse(await legacyFile.readAsString());
          if (_compareVersion(
                legacyMeta.version ?? '0',
                incomingVersion,
              ) >=
              0) {
            // 旧副本版本不低于云端：保留本地，只恢复云端状态。
            _restoreState(item, id, enabled, sourceUrls, userVariables);
            continue;
          }
          // 云端版本更新：删除旧命名副本，统一写入归一化文件名。
          await legacyFile.delete();
        }
        if (file.existsSync()) {
          final localMeta = PluginMetadata.parse(await file.readAsString());
          if (_compareVersion(localMeta.version ?? '0', incomingVersion) >= 0) {
            // 同版本不覆盖本地脚本，但仍然恢复云端启用状态和来源地址。
            _restoreState(item, id, enabled, sourceUrls, userVariables);
            continue;
          }
        }
        await savePluginScript(dataDir: dataDir, id: id, script: script);
        // 新下载插件：云端未明确禁用时默认启用，避免重装登录后全部插件
        // 不可用（用户需逐个手动重装才能播放）。
        _restoreState(
          item,
          id,
          enabled,
          sourceUrls,
          userVariables,
          defaultEnabled: true,
        );
        result.downloadedPlugins++;
      } catch (error) {
        result.errors.add('${item['name'] ?? item['id'] ?? '未知插件'}恢复失败：$error');
      }
    }
    await prefs.setStringList(_enabledKey, enabled.toList());
    await prefs.setString(_sourceUrlsKey, jsonEncode(sourceUrls));
    // 下载批次全部处理完后统一持久化用户变量，避免中途失败留下半套变量。
    await prefs.setString(
      pluginUserVariablesKey,
      jsonEncode(userVariables),
    );
    container.invalidate(enabledMusicPluginsProvider);
    container.invalidate(pluginRuntimeProvider);
    return result;
  }

  static void _restoreState(
    Map<String, dynamic> item,
    String id,
    Set<String> enabled,
    Map<String, String> sourceUrls,
    Map<String, Map<String, String>> userVariables, {
    bool defaultEnabled = false,
  }) {
    if (item['enabled'] == true) {
      enabled.add(id);
    } else if (item.containsKey('enabled') && item['enabled'] == false) {
      enabled.remove(id);
    } else if (defaultEnabled) {
      // 云端未携带启用状态（旧数据/后端裁剪字段）时，新恢复的插件默认
      // 启用，避免重装登录后出现“全部插件不可用”而必须手动重装。
      enabled.add(id);
    }
    final source =
        (item['sourceUrl'] ?? item['source_url'] ?? item['url'])
            ?.toString()
            .trim() ??
        '';
    if (source.isNotEmpty) sourceUrls[id] = source;
    // 云端携带的用户变量以云端为准整体覆盖该插件，保留其它插件变量。
    final remoteVariables = item['userVariables'] ?? item['user_variables'];
    if (remoteVariables is Map) {
      final restored = <String, String>{
        for (final entry in remoteVariables.entries)
          entry.key.toString(): entry.value.toString(),
      };
      if (restored.isNotEmpty) userVariables[id] = restored;
    }
  }

  static Future<List<Map<String, dynamic>>> _readLocalPlugins(
    ProviderContainer container,
  ) async {
    final dataDir = await container.read(appDataDirProvider.future);
    final directory = Directory(p.join(dataDir, 'plugins'));
    if (!directory.existsSync()) return const [];
    final prefs = await SharedPreferences.getInstance();
    final enabled = (prefs.getStringList(_enabledKey) ?? const <String>[])
        .toSet();
    final sourceUrls = _readSourceUrls(prefs);
    // 上传时携带用户变量，供其它设备云同步后恢复（账号云同步-插件）。
    final userVariables = readPluginUserVariables(prefs);
    // 分类判定与管理页分栏/搜索来源 Tab/运行时分组同一入口：内容契约 +
    // 手动「其他」归位覆盖，不读插件显示名/作者名。
    final kinds = readPluginKinds(prefs);
    final result = <Map<String, dynamic>>[];
    for (final file in directory.listSync().whereType<File>()) {
      if (p.extension(file.path).toLowerCase() != '.js') continue;
      try {
        final script = await file.readAsString();
        if (utf8.encode(script).length > _maxPluginBytes) continue;
        final metadata = PluginMetadata.parse(script);
        final id = p.basenameWithoutExtension(file.path);
        final kind = resolvePluginKindKey(
          contract: pluginContractOf(
            isLx: metadata.isLx,
            isBakaV2: metadata.isBakaV2,
            isAnimemusic: metadata.isAnimemusic,
          ),
          kindHint: kinds[id],
        );
        final isLxKind = kind == pluginKindLx;
        result.add({
          'id': id,
          'name': metadata.name ?? id,
          // 云端 format 字段只区分 LX / 其它（服务端与其它端按二值读取）。
          'format': isLxKind ? 'lx' : 'musicfree',
          'version': metadata.version ?? '0',
          'author': metadata.author ?? '',
          'description': '',
          'filePath': file.path,
          'importedAt': (await file.stat()).modified.millisecondsSinceEpoch,
          'enabled': enabled.contains(id),
          'sources': const <String>[],
          'sourceUrl': sourceUrls[id] ?? '',
          'userVariables': userVariables[id] ?? const <String, String>{},
          'script': _encodeScript(script),
          'scriptEncoded': true,
          if (isLxKind) 'isLx': true,
        });
      } catch (_) {
        // 单个损坏插件不应阻止其它插件同步。
      }
    }
    result.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
    // 本地目录可能残留同一脚本的多份文件（旧版中文 id 被塌缩后重新落盘、
    // 改名副本等）。上传前按脚本内容去重，只上传一份，否则云端快照会被
    // 同一插件重复占位，换设备/重登后又被完整下载成多份。
    final byDigest = <String, Map<String, dynamic>>{};
    final deduped = <Map<String, dynamic>>[];
    for (final plugin in result) {
      final encodedScript = plugin['script']?.toString() ?? '';
      if (encodedScript.isEmpty) {
        deduped.add(plugin);
        continue;
      }
      final digest = _scriptDigest(encodedScript);
      final existing = byDigest[digest];
      if (existing == null) {
        byDigest[digest] = plugin;
        deduped.add(plugin);
        continue;
      }
      if (_preferLocalPlugin(plugin, existing)) {
        final index = deduped.indexOf(existing);
        if (index >= 0) deduped[index] = plugin;
        byDigest[digest] = plugin;
      }
    }
    return deduped;
  }

  static Map<String, String> _readSourceUrls(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(_sourceUrlsKey);
      if (raw == null) return <String, String>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      return decoded.map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      );
    } catch (_) {
      return <String, String>{};
    }
  }

  static String _hash(List<Map<String, dynamic>> value) =>
      base64UrlEncode(utf8.encode(jsonEncode(value)));

  static String _encodeScript(String script) =>
      base64Encode(utf8.encode(script)).split('').reversed.join();

  static String _decodeScript(String value) =>
      utf8.decode(base64Decode(value.split('').reversed.join()));

  static void _validateScript(String script) {
    final trimmed = script.trim();
    if (trimmed.isEmpty) throw Exception('插件脚本为空');
    if (utf8.encode(script).length > _maxPluginBytes) {
      throw Exception('插件超过 5 MB 安全限制');
    }
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('<html') || lower.startsWith('<!doctype html')) {
      throw Exception('云端返回的不是插件脚本');
    }
    if (!(lower.contains('@name') ||
        lower.contains('module.exports') ||
        lower.contains('export default') ||
        lower.contains('platform') ||
        lower.contains('lx.') ||
        lower.contains('musicfree'))) {
      throw Exception('无法识别插件格式');
    }
  }

  /// 云端插件 id 与本地文件名、启用状态键之间的归一化规则。
  ///
  /// 旧实现把非 ASCII 字符整体替换成 `-`，而中文插件 id 非常常见：
  /// 「咪咕音源-cit」「汽水音源-cit」「网易音源-cit」「酷我音源-cit」
  /// 「酷狗音源-cit」「cit-音源」会被塌缩成同一个 `cit`，多个插件互相
  /// 覆盖；「聆澜音源-赞助版-永久」这类纯中文 id 则被清空成空串，兜底成
  /// `plugin-<毫秒时间戳>`，每次登录都会落一份新文件并上传到云端，插件
  /// 数因此逐次翻倍且无法去重。这里只剔除文件系统非法字符，中文原样
  /// 保留；id 为空时用脚本内容哈希兜底，保证同一插件多次下载得到同一个
  /// 文件名。
  static String _safePluginId(String value, {String? script}) {
    var id = value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]+'), '-')
        .replaceAll(RegExp(r'\s+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (id.endsWith('.js')) id = id.substring(0, id.length - 3);
    if (id.length > 80) id = id.substring(0, 80);
    if (id.isNotEmpty) return id;
    return 'plugin-${_scriptDigest(script ?? value)}';
  }

  /// 插件脚本内容指纹，用于识别“同一插件换了 id / 文件名”的重复条目。
  static String _scriptDigest(String script) =>
      md5.convert(utf8.encode(script)).toString().substring(0, 12);

  /// id 是否来自旧版归一化兜底（纯中文 id 被清空后生成的时间戳/哈希名），
  /// 这类 id 每次下载都可能变化，重复保留会让插件数持续增长。
  static bool _isFallbackPluginId(String id) =>
      RegExp(r'^plugin-[0-9a-f]{12}$').hasMatch(id) ||
      RegExp(r'^plugin-\d{13}$').hasMatch(id);

  /// 云端同一脚本存在多条记录时挑选保留项：优先非兜底 id，其次导入时间
  /// 更晚的一条，避免把用户手动命名/新格式条目丢弃。
  static bool _preferCloudItem(
    Map<String, dynamic> incoming,
    Map<String, dynamic> current,
  ) {
    final a = incoming['id']?.toString() ?? '';
    final b = current['id']?.toString() ?? '';
    final aFallback = _isFallbackPluginId(a);
    final bFallback = _isFallbackPluginId(b);
    if (aFallback != bFallback) return !aFallback;
    final ai = (incoming['importedAt'] as num?)?.toInt() ?? 0;
    final bi = (current['importedAt'] as num?)?.toInt() ?? 0;
    if (ai != bi) return ai > bi;
    return a.compareTo(b) < 0;
  }

  /// 本地同一脚本存在多份文件时挑选上传项：优先非兜底 id，其次文件名更短
  /// （通常是标准 id），最后按字典序，保证每次选到同一份。
  static bool _preferLocalPlugin(
    Map<String, dynamic> incoming,
    Map<String, dynamic> current,
  ) {
    final a = incoming['id']?.toString() ?? '';
    final b = current['id']?.toString() ?? '';
    final aFallback = _isFallbackPluginId(a);
    final bFallback = _isFallbackPluginId(b);
    if (aFallback != bFallback) return !aFallback;
    if (a.length != b.length) return a.length < b.length;
    return a.compareTo(b) < 0;
  }

  static int _compareVersion(String left, String right) {
    final a = left.split(RegExp(r'[.-]'));
    final b = right.split(RegExp(r'[.-]'));
    final length = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final av = i < a.length ? int.tryParse(a[i]) ?? 0 : 0;
      final bv = i < b.length ? int.tryParse(b[i]) ?? 0 : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  static String _accountId(AuthNotifier auth) {
    final value = auth.currentUser?.xymusicId?.trim() ?? '';
    if (value.isEmpty) throw AuthException('请先登录账号');
    return value;
  }
}

class PluginSyncResult {
  PluginSyncResult({
    this.noChange = false,
    this.uploadedPlugins = 0,
    this.downloadedPlugins = 0,
    this.errors = const [],
  });

  PluginSyncResult._()
    : noChange = false,
      uploadedPlugins = 0,
      downloadedPlugins = 0,
      errors = <String>[];

  final bool noChange;
  int uploadedPlugins;
  int downloadedPlugins;
  final List<String> errors;
}
