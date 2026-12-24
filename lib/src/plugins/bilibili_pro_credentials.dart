import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const _storage = FlutterSecureStorage();
const _storageKey = 'xymusic.bilibili_pro.credentials.v1';
const _credentialKeys = ['cookie', 'sessdata'];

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
