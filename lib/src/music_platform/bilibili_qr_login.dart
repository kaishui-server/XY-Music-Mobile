import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../plugins/bilibili_pro_credentials.dart';

final bilibiliQrLoginProvider = Provider<BilibiliQrLogin>(
  (ref) => const BilibiliQrLogin(),
);

typedef BilibiliQrCode = ({String key, String url});

enum BilibiliQrStatus { waiting, scanned, expired, confirmed }

typedef BilibiliQrResult = ({BilibiliQrStatus status, String? cookie});

class BilibiliQrLogin {
  const BilibiliQrLogin();

  Future<BilibiliQrCode> generate() async {
    final (data, _) = await _request('generate');
    final url = data['url'];
    final key = data['qrcode_key'];
    final uri = url is String ? Uri.tryParse(url) : null;
    if (key is! String ||
        key.isEmpty ||
        uri == null ||
        uri.scheme != 'https' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        !const {
          'account.bilibili.com',
          'passport.bilibili.com',
        }.contains(uri.host)) {
      throw const FormatException('B 站返回了无效的登录二维码');
    }
    return (key: key, url: url as String);
  }

  Future<BilibiliQrResult> poll(String key) async {
    final (data, cookies) = await _request('poll', {'qrcode_key': key});
    final status = switch (data['code']) {
      0 => BilibiliQrStatus.confirmed,
      86101 => BilibiliQrStatus.waiting,
      86090 => BilibiliQrStatus.scanned,
      86038 => BilibiliQrStatus.expired,
      _ => throw const FormatException('B 站返回了未知的扫码状态'),
    };
    final cookie = status == BilibiliQrStatus.confirmed
        ? bilibiliCookieHeader({
            for (final cookie in cookies) cookie.name: cookie.value,
          })
        : null;
    if (status == BilibiliQrStatus.confirmed && cookie == null) {
      throw const FormatException('B 站未返回登录会话');
    }
    return (status: status, cookie: cookie);
  }

  Future<(Map<String, dynamic>, List<Cookie>)> _request(
    String action, [
    Map<String, String>? query,
  ]) async {
    const timeout = Duration(seconds: 8);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final url = Uri.https(
        'passport.bilibili.com',
        '/x/passport-login/web/qrcode/$action',
        query,
      );
      final request = await client.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw const HttpException('B 站登录接口暂时不可用');
      }
      final json = jsonDecode(
        await response.transform(utf8.decoder).join().timeout(timeout),
      );
      if (json is! Map<String, dynamic> ||
          json['code'] != 0 ||
          json['data'] is! Map<String, dynamic>) {
        throw const FormatException('B 站登录接口返回异常');
      }
      return (json['data'] as Map<String, dynamic>, response.cookies);
    } finally {
      client.close(force: true);
    }
  }
}
