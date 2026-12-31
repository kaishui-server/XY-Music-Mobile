import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/src/core/db_path.dart';
import 'package:xy_music/src/plugins/bilibili_pro_credentials.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('首次安装无需磁盘插件即可运行自带音源', () async {
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp('xy-built-in-test');
    addTearDown(() => directory.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => directory.path),
      ],
    );
    addTearDown(container.dispose);

    final plugins = await container.read(enabledMusicPluginsProvider.future);
    final plugin = plugins.single;
    expect(plugin.id, bilibiliProPluginId);
    expect(plugin.kindKey, pluginKindMusicFree);
    expect(plugin.availableMethods, contains('importMusicSheet'));
    expect(Directory(p.join(directory.path, 'plugins')).existsSync(), isFalse);
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        expect(request.url.path, '/x/web-interface/view');
        expect(request.url.queryParameters['bvid'], 'BV1CZ4y1T7gC');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 0,
              'data': {'bvid': 'BV1CZ4y1T7gC', 'aid': 11, 'title': '测试视频'},
            }),
          ),
          200,
        );
      }),
    );
    addTearDown(runtime.dispose);
    final results = await runtime.search(plugin, 'BV1CZ4y1T7gC');
    expect(results.single.title, '测试视频');
  });

  test('登录搜索的超时或会话过期可恢复，收藏夹继续使用本机会话', () async {
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp('xy-built-in-test');
    addTearDown(() => directory.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => directory.path),
      ],
    );
    addTearDown(container.dispose);

    const session = 'SESSDATA=test%2Csession; DedeUserID=42';
    await saveBilibiliProCredentials({'cookie': session});
    final prefs = await SharedPreferences.getInstance();
    expect(readPluginUserVariables(prefs), isEmpty);

    final favoriteCookies = <String?>[];
    final searchRequests = <(String?, String?)>[];
    final client = MockClient((request) async {
      expect(request.url.host, 'api.bilibili.com');
      final cookie = request.headers['cookie'];
      switch (request.url.path) {
        case '/x/web-interface/search/type':
          final type = request.url.queryParameters['search_type'];
          searchRequests.add((type, cookie));
          if (cookie != null) {
            if (type == 'video') {
              return http.Response('{"code":599,"message":"timeout"}', 599);
            }
            return http.Response(
              '{"code":-101,"message":"session expired"}',
              200,
            );
          }
          final result = type == 'bili_user'
              ? {'mid': 42, 'uname': '测试作者'}
              : {'aid': 11, 'title': '公开视频'};
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'data': {
                  'result': [result],
                },
              }),
            ),
            200,
          );
        case '/x/v3/fav/resource/list':
          favoriteCookies.add(cookie);
          return http.Response.bytes(
            utf8.encode(
              '{"code":0,"data":{"info":{"title":"收藏夹"},"has_more":false,'
              '"medias":[{"id":11,"type":2,"title":"收藏视频"}]}}',
            ),
            200,
          );
        default:
          fail('意外请求 ${request.url.path}');
      }
    });
    final runtime = PluginRuntimeService(httpClient: client);
    addTearDown(runtime.dispose);
    final loggedIn = (await container.read(
      enabledMusicPluginsProvider.future,
    )).single;
    expect((await runtime.search(loggedIn, '测试')).single.title, '公开视频');
    expect((await runtime.searchArtists(loggedIn, '测试')).single.title, '测试作者');
    expect(searchRequests, [
      ('video', session),
      ('video', null),
      ('bili_user', session),
      ('bili_user', null),
    ]);
    expect((await runtime.importPlaylist(loggedIn, '1052622027')).name, '收藏夹');

    await saveBilibiliProCredentials({});
    container.invalidate(enabledMusicPluginsProvider);
    final loggedOut = (await container.read(
      enabledMusicPluginsProvider.future,
    )).single;
    // 退出账号后，页面会重建插件运行时并重新加载插件变量。
    final loggedOutRuntime = PluginRuntimeService(httpClient: client);
    addTearDown(loggedOutRuntime.dispose);
    expect(
      (await loggedOutRuntime.importPlaylist(loggedOut, '1052622027')).name,
      '收藏夹',
    );
    expect(favoriteCookies, [session, null]);
  });
  test('识曲使用当前分 P 且跨运行时复用缓存', () async {
    SharedPreferences.setMockInitialValues({});
    final requests = <String>[];
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        expect(request.url.host, 'api.bilibili.com');
        requests.add(request.url.path);
        final params = request.url.queryParameters;
        final Object data;
        switch (request.url.path) {
          case '/x/web-interface/view':
            expect(params['bvid'], 'BV1M741177Kg');
            data = {
              'cid': 100,
              'pages': [
                {'cid': 100},
                {'cid': 200},
              ],
            };
          case '/x/web-interface/view/detail/tag':
            expect(params['bvid'], 'BV1M741177Kg');
            expect(params['cid'], '200');
            data = [
              {'tag_type': 'old_channel', 'music_id': ''},
              {'tag_type': 'bgm', 'music_id': 'MA42'},
            ];
          case '/x/copyright-music-publicity/bgm/detail':
            expect(params['music_id'], 'MA42');
            data = {
              'music_title': '测试歌曲',
              'origin_artist': '测试歌手',
              'mv_cover':
                  '//i0.hdslb.com/bfs/station_src/music_metadata/test.jpg',
            };
          default:
            fail('意外请求 ${request.url}');
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({'code': 0, 'data': data})),
          200,
        );
      }),
    );
    addTearDown(runtime.dispose);

    final song = await runtime.getBilibiliRecognizedSong({
      'rawData': {'bvid': 'BV1M741177Kg', 'page': 2},
    });

    expect(song?.title, '测试歌曲');
    expect(song?.artist, '测试歌手');
    expect(song?.searchQuery, '测试歌曲 测试歌手');
    expect(song?.coverUrl, startsWith('https://i0.hdslb.com/'));
    final reopened = PluginRuntimeService(
      httpClient: MockClient((_) async => fail('缓存命中不应发请求')),
    );
    addTearDown(reopened.dispose);
    final cached = await reopened.getBilibiliRecognizedSong({
      'rawData': {'bvid': 'BV1M741177Kg', 'page': 2},
    });
    expect(cached?.title, '测试歌曲');
    expect(cached?.artist, '测试歌手');
    expect(requests, [
      '/x/web-interface/view',
      '/x/web-interface/view/detail/tag',
      '/x/copyright-music-publicity/bgm/detail',
    ]);
  });

  test('识曲首次超时后补请求，歌词和更多页共享晚到结果', () async {
    SharedPreferences.setMockInitialValues({});
    final pendingDetail = Completer<http.Response>();
    final detailRequested = Completer<void>();
    var tagCalls = 0;
    var detailCalls = 0;
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        switch (request.url.path) {
          case '/x/web-interface/view/detail/tag':
            if (++tagCalls == 1) throw TimeoutException('模拟弱网');
            return http.Response(
              '{"code":0,"data":[{"tag_type":"bgm","music_id":"MA42"}]}',
              200,
            );
          case '/x/copyright-music-publicity/bgm/detail':
            if (++detailCalls == 1) detailRequested.complete();
            return pendingDetail.future;
          default:
            fail('意外请求 ${request.url}');
        }
      }),
    );
    addTearDown(runtime.dispose);

    final raw = {'aid': 1234, 'cid': 5678};
    final lyricsLookup = runtime.getBilibiliRecognizedSong(raw);
    await detailRequested.future.timeout(const Duration(seconds: 2));
    final moreLookup = runtime.getBilibiliRecognizedSong(raw);
    expect(identical(lyricsLookup, moreLookup), isTrue);
    pendingDetail.complete(http.Response.bytes(
      utf8.encode('{"code":0,"data":{"music_title":"测试歌曲","origin_artist":"测试歌手"}}'),
      200,
    ));

    expect((await lyricsLookup)?.searchQuery, '测试歌曲 测试歌手');
    expect((await moreLookup)?.title, '测试歌曲');
    expect((await runtime.getBilibiliRecognizedSong(raw))?.artist, '测试歌手');
    expect(tagCalls, 2);
    expect(detailCalls, 1);
  });

  test('无识曲结果同样缓存并跳过歌曲详情', () async {
    SharedPreferences.setMockInitialValues({});
    var calls = 0;
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        calls++;
        expect(request.url.path, '/x/web-interface/view/detail/tag');
        expect(request.url.queryParameters, {'aid': '1234', 'cid': '5678'});
        return http.Response(
          '{"code":0,"data":[{"tag_type":"topic","music_id":"MA42"}]}',
          200,
        );
      }),
    );
    addTearDown(runtime.dispose);

    expect(
      await runtime.getBilibiliRecognizedSong({'aid': 1234, 'cid': 5678}),
      isNull,
    );
    expect(
      await runtime.getBilibiliRecognizedSong({'aid': 1234, 'cid': 5678}),
      isNull,
    );
    expect(calls, 1);
  });
  test('已识曲的 B 站歌曲从网易云取原文与翻译', () async {
    const plugin = EnabledMusicPlugin(
      id: bilibiliProPluginId,
      name: '哔哩哔哩Pro',
      path: builtInBilibiliPluginAsset,
    );
    final requests = <String>[];
    final runtime = PluginRuntimeService(
      httpClient: MockClient((request) async {
        requests.add(request.url.path);
        expect(request.url.host, 'music.163.com');
        expect(request.headers['cookie'], isNull);
        if (request.url.path == '/api/search/get/web') {
          expect(request.url.queryParameters['s'], '测试曲目 测试歌手');
          return http.Response.bytes(utf8.encode(jsonEncode({
            'result': {
              'songs': [
                {
                  'id': 123,
                  'name': '测试曲目',
                  'artists': [{'name': '测试歌手'}],
                  'duration': 180000,
                },
              ],
            },
          })), 200);
        }
        expect(request.url.path, '/api/song/lyric');
        expect(request.url.queryParameters['id'], '123');
        expect(request.url.queryParameters['tv'], '-1');
        return http.Response.bytes(utf8.encode(jsonEncode({
          'lrc': {'lyric': '[00:01.00]Test original'},
          'tlyric': {'lyric': '[00:01.00]测试译文'},
        })), 200);
      }),
    );
    addTearDown(runtime.dispose);
    final lyrics = await runtime.getLyrics(plugin, {
      'durationMs': 180000,
      'bilibiliRecognizedSong': {'title': '测试曲目', 'artist': '测试歌手'},
    });
    expect(lyrics, contains('[00:01.00]Test original'));
    expect(lyrics, contains('<!--xym:track:translation-->'));
    expect(lyrics, contains('[00:01.00]测试译文'));
    expect(requests, ['/api/search/get/web', '/api/song/lyric']);
  });
  group('B 站公开关键词搜索', () {
    const plugin = EnabledMusicPlugin(
      id: bilibiliProPluginId,
      name: '哔哩哔哩Pro',
      path: builtInBilibiliPluginAsset,
    );
    const rejected = '{"code":-412,"message":"request was banned"}';

    test('首次与第二次失败后，第三次成功会返回 UP 主', () async {
      var requests = 0;
      final runtime = PluginRuntimeService(
        httpClient: MockClient((request) async {
          expect(request.url.path, '/x/web-interface/search/type');
          expect(request.url.queryParameters['search_type'], 'bili_user');
          if (++requests < 3) return http.Response(rejected, 200);
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'data': {
                  'result': [
                    {'mid': 42, 'uname': '测试作者'},
                  ],
                },
              }),
            ),
            200,
          );
        }),
      );
      addTearDown(runtime.dispose);
      final authors = await runtime.searchArtists(plugin, '测试作者');
      expect(authors.single.title, '测试作者');
      expect(requests, 3);
    });

    test('第一次返回空的响应正文时自动重试 UP 主搜索', () async {
      var requests = 0;
      final runtime = PluginRuntimeService(
        httpClient: MockClient((request) async {
          expect(request.url.queryParameters['search_type'], 'bili_user');
          if (++requests == 1) {
            return http.Response('{"code":0,"data":null}', 200);
          }
          return http.Response.bytes(
            utf8.encode(
              '{"code":0,"data":{"result":[{"mid":42,"uname":"测试作者"}]}}',
            ),
            200,
          );
        }),
      );
      addTearDown(runtime.dispose);
      final authors = await runtime.searchArtists(plugin, '测试作者');
      expect(authors.single.title, '测试作者');
      expect(requests, 2);
    });

    test('连续失败时最多发三次请求，不从歌单分类重复重试', () async {
      var requests = 0;
      final runtime = PluginRuntimeService(
        httpClient: MockClient((request) async {
          expect(request.url.path, '/x/web-interface/search/type');
          requests++;
          return http.Response(rejected, 200);
        }),
      );
      addTearDown(runtime.dispose);
      await expectLater(
        runtime.searchPlaylists(plugin, '测试关键词'),
        throwsA(
          predicate((Object error) => error.toString().contains('搜索暂时失败')),
        ),
      );
      expect(requests, 3);
    });
  });

  test('升级时旧的同 ID 脚本不会盖过或重复展示自带音源', () async {
    SharedPreferences.setMockInitialValues({
      'mobileEnabledPlugins': [bilibiliProPluginId, 'other'],
      pluginOrderKey: ['other', bilibiliProPluginId],
    });
    final directory = await Directory.systemTemp.createTemp('xy-built-in-test');
    addTearDown(() => directory.delete(recursive: true));
    final scripts = Directory(p.join(directory.path, 'plugins'))..createSync();
    final legacy = File(p.join(scripts.path, '$bilibiliProPluginId.js'))
      ..writeAsStringSync("module.exports={platform:'legacy',search(){}}");
    File(
      p.join(scripts.path, 'other.js'),
    ).writeAsStringSync("module.exports={platform:'other',search(){}}");
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => directory.path),
      ],
    );
    addTearDown(container.dispose);

    final plugins = await container.read(enabledMusicPluginsProvider.future);
    expect(plugins.map((plugin) => plugin.id), [bilibiliProPluginId, 'other']);
    expect(plugins.first.path, builtInBilibiliPluginAsset);
    expect(legacy.existsSync(), isTrue);

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(builtInBilibiliEnabledKey, false);
    container.invalidate(enabledMusicPluginsProvider);
    final remaining = await container.read(enabledMusicPluginsProvider.future);
    expect(remaining.map((plugin) => plugin.id), ['other']);
  });
}
