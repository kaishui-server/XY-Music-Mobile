import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xy_music/src/backup/webdav_client.dart';

/// 备份上传的「成功被误判为失败」回归测试：
/// 服务器已经收完并落盘，但客户端在响应阶段断连 / 超时，此时界面原本会
/// 弹出「网络异常」，而文件其实已经备份成功。
void main() {
  WebdavClient buildClient(
    Future<http.Response> Function(http.Request request) handler,
  ) {
    return WebdavClient(
      serverUrl: 'https://dav.example.com/dav/',
      username: 'user',
      password: 'pass',
      httpClient: MockClient(handler),
    );
  }

  /// PROPFIND 单文件响应（Depth:0），[length] 为服务端记录的字节数。
  http.Response propfindResponse(int? length) {
    final lengthXml = length == null
        ? ''
        : '<d:getcontentlength>$length</d:getcontentlength>';
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<d:multistatus xmlns:d="DAV:"><d:response>'
        '<d:href>/dav/XYMusic/xy_music_backup_20261204_120000.json</d:href>'
        '<d:propstat><d:prop>$lengthXml</d:prop>'
        '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
        '</d:response></d:multistatus>';
    return http.Response(body, 207, headers: {'content-type': 'application/xml'});
  }

  test('上传中断但远端字节数一致时视为成功', () async {
    final content = jsonEncode({'tracks': List.filled(50, 'song')});
    final expectedBytes = utf8.encode(content).length;
    final client = buildClient((request) async {
      if (request.method == 'PUT') {
        // 请求体已被服务端接收，但连接在回响应前被重置。
        throw http.ClientException('Connection closed before full header was received');
      }
      if (request.method == 'PROPFIND') {
        return propfindResponse(expectedBytes);
      }
      return http.Response('', 200);
    });

    await expectLater(
      client.uploadFile('XYMusic/xy_music_backup_20261204_120000.json', content),
      completes,
    );
  });

  test('远端字节数不一致时仍按失败抛出', () async {
    final content = jsonEncode({'tracks': List.filled(50, 'song')});
    final client = buildClient((request) async {
      if (request.method == 'PUT') {
        throw http.ClientException('Connection closed before full header was received');
      }
      if (request.method == 'PROPFIND') {
        // 只写进去一半，属于真的失败，必须如实报错。
        return propfindResponse(utf8.encode(content).length ~/ 2);
      }
      return http.Response('', 200);
    });

    await expectLater(
      client.uploadFile('XYMusic/xy_music_backup_20261204_120000.json', content),
      throwsA(isA<WebdavException>()),
    );
  });

  test('服务器明确拒绝（401）时不复核，直接报错', () async {
    var propfindCalls = 0;
    final client = buildClient((request) async {
      if (request.method == 'PUT') {
        return http.Response('', 401);
      }
      if (request.method == 'PROPFIND') {
        propfindCalls++;
        return propfindResponse(1024);
      }
      return http.Response('', 200);
    });

    await expectLater(
      client.uploadFile('XYMusic/xy_music_backup_20261204_120000.json', '{}'),
      throwsA(isA<WebdavException>()),
    );
    expect(propfindCalls, 0);
  });

  test('PUT 响应体读取异常但状态码 2xx 时视为成功', () async {
    final client = buildClient((request) async {
      if (request.method == 'PUT') {
        return http.Response('', 201);
      }
      return http.Response('', 200);
    });

    await expectLater(
      client.uploadFile('XYMusic/xy_music_backup_20261204_120000.json', '{}'),
      completes,
    );
  });

  test('网关回 502 但文件已完整落盘时视为成功', () async {
    final content = jsonEncode({'tracks': List.filled(80, 'song')});
    final expectedBytes = utf8.encode(content).length;
    final client = buildClient((request) async {
      if (request.method == 'PUT') {
        // 反向代理在上传超时后回 502，服务端其实已经写完。
        return http.Response('', 502);
      }
      if (request.method == 'PROPFIND') {
        return propfindResponse(expectedBytes);
      }
      return http.Response('', 200);
    });

    await expectLater(
      client.uploadFile('XYMusic/xy_music_backup_20261204_120000.json', content),
      completes,
    );
  });
}
