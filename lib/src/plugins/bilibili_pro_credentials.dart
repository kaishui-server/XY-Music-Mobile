import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const _storage = FlutterSecureStorage();
const _storageKey = 'xymusic.bilibili_pro.credentials.v1';
const _credentialKeys = ['cookie', 'sessdata'];

final bilibiliLoginConfiguredProvider = FutureProvider<bool>(
  (ref) async => (await readBilibiliProCredentials()).isNotEmpty,
);

/// 只保留插件请求所需的登录 Cookie。
String? bilibiliCookieHeader(Map<String, String> cookies) {
  final session = cookies['SESSDATA'];
  final cookieValue = RegExp(r'^[\x21-\x3a\x3c-\x5b\x5d-\x7e]+$');
  if (session == null || !cookieValue.hasMatch(session)) return null;
  final uid = cookies['DedeUserID'];
  final validUid = uid != null && RegExp(r'^[1-9][0-9]*$').hasMatch(uid);
  return validUid ? 'SESSDATA=$session; DedeUserID=$uid' : 'SESSDATA=$session';
}

// B 站会话只写入平台安全存储，不进入插件偏好、备份或云同步。
Future<Map<String, String>> readBilibiliProCredentials() async {
  final raw = await _storage.read(key: _storageKey);
  if (raw == null) return const {};
  final data = jsonDecode(raw) as Map<String, dynamic>;
  return {
    for (final key in _credentialKeys)
      if (data[key] case final String value when value.isNotEmpty) key: value,
  };
}

Future<void> saveBilibiliProCredentials(Map<String, String> values) async {
  final credentials = {
    for (final key in _credentialKeys)
      if (values[key] case final String value when value.isNotEmpty) key: value,
  };
  if (credentials.isEmpty) {
    await _storage.delete(key: _storageKey);
  } else {
    await _storage.write(key: _storageKey, value: jsonEncode(credentials));
  }
}
