import 'dart:convert';

import '../rust/api.dart';
import 'plugin_metadata.dart';

const _bilibiliGiteeUrl =
    'https://gitee.com/maotoumao/MusicFreePlugins/raw/v0.1/dist/bilibili/index.js';
const _bilibiliGitHubUrl =
    'https://raw.githubusercontent.com/maotoumao/MusicFreePlugins/v0.1/dist/bilibili/index.js';

typedef PluginTextRequest =
    Future<String> Function(Uri uri, {required Duration timeout});

Future<String> downloadPluginText(
  String url, {
  PluginTextRequest request = _requestText,
}) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw Exception('请输入有效的 HTTP 或 HTTPS 地址');
  }
  if (uri.toString() != _bilibiliGiteeUrl) {
    return request(uri, timeout: const Duration(seconds: 20));
  }

  // 只为作者发布的这条固定链接回退到官方仓库的同标签脚本。
  Future<String> requestBilibili(Uri source, Duration timeout) async {
    final script = await request(source, timeout: timeout);
    if (script.trimLeft().startsWith('<') ||
        !PluginMetadata.looksLikeMusicFreeContract(script)) {
      throw const FormatException('服务器未返回 MusicFree 插件脚本');
    }
    return script;
  }

  try {
    return await requestBilibili(uri, const Duration(seconds: 6));
  } catch (_) {
    try {
      return await requestBilibili(
        Uri.parse(_bilibiliGitHubUrl),
        const Duration(seconds: 12),
      );
    } catch (_) {
      throw Exception('无法从 Gitee 或作者的 GitHub 仓库下载哔哩哔哩插件，请检查网络后重试');
    }
  }
}

Future<String> _requestText(Uri uri, {required Duration timeout}) async {
  final responseJson = await pluginHttpRequest(
    method: 'GET',
    url: uri.toString(),
    headersJson: const JsonEncoder().convert({'Accept': '*/*'}),
    timeout: BigInt.from(timeout.inSeconds),
    follow: 10,
  );
  final response = jsonDecode(responseJson) as Map<String, dynamic>;
  final status = (response['status'] as num?)?.toInt() ?? 0;
  if (status < 200 || status >= 300) throw Exception('下载失败：HTTP $status');
  final body = response['body'] as String? ?? '';
  if (body.isEmpty) throw Exception('服务器返回了空内容');
  return body;
}
