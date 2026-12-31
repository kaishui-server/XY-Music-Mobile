import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/player/cloud_proxy.dart';

void main() {
  test('起播直链被拒时不等上游错误响应体结束', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final releaseUpstream = Completer<void>();
    final client = HttpClient();
    final proxy = CloudPlaybackProxy.instance;
    addTearDown(() async {
      releaseUpstream.complete();
      client.close(force: true);
      await upstream.close(force: true);
    });
    upstream.listen((request) async {
      request.response
        ..statusCode = HttpStatus.forbidden
        ..bufferOutput = false
        ..write('expired');
      await request.response.flush();
      await releaseUpstream.future;
    });

    final rejected = Completer<int>();
    final url = await proxy.register(
      'http://127.0.0.1:${upstream.port}/track.mp3',
      const {},
      '起播失败测试',
      onStartupRejected: rejected.complete,
    );
    addTearDown(() => proxy.releaseByUrl(url));

    final request = await client.getUrl(Uri.parse(url));
    final responseFuture = request.close();
    expect(
      await rejected.future.timeout(const Duration(seconds: 2)),
      HttpStatus.forbidden,
    );
    final response = await responseFuture.timeout(const Duration(seconds: 2));
    expect(response.statusCode, HttpStatus.forbidden);
    await response.drain<void>();
  });

  test('HEAD 和 416 不会使整个起播地址提前失效', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = HttpClient();
    final proxy = CloudPlaybackProxy.instance;
    addTearDown(() async {
      client.close(force: true);
      await upstream.close(force: true);
    });
    upstream.listen((request) async {
      request.response.statusCode = request.method == 'HEAD'
          ? HttpStatus.forbidden
          : HttpStatus.requestedRangeNotSatisfiable;
      await request.response.close();
    });

    final rejected = <int>[];
    final url = await proxy.register(
      'http://127.0.0.1:${upstream.port}/track.mp3',
      const {},
      '请求范围测试',
      onStartupRejected: rejected.add,
    );
    addTearDown(() => proxy.releaseByUrl(url));

    final head = await (await client.headUrl(Uri.parse(url))).close();
    expect(head.statusCode, HttpStatus.forbidden);
    await head.drain<void>();
    final get = await (await client.getUrl(Uri.parse(url))).close();
    expect(get.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    await get.drain<void>();
    expect(rejected, isEmpty);
  });
}
