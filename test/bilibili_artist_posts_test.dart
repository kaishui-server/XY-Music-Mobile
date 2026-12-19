import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xy_music/src/plugins/plugin_runtime.dart';
import 'package:xy_music/src/player/download_quality.dart'
    show bilibiliOriginalAudioQuality;

const plugin = EnabledMusicPlugin(id: 'bilibili', name: '哔哩哔哩', path: '');

PluginCatalogResult artist(Map<String, dynamic> raw, {String id = '测试作者'}) =>
    PluginCatalogResult(
      pluginId: plugin.id,
      id: id,
      title: '测试作者',
      subtitle: '',
      coverUrl: '',
      rawData: raw,
    );

http.Response response(Map<String, dynamic> data) => http.Response.bytes(
  utf8.encode(jsonEncode({'code': 0, 'data': data})),
  200,
);

Map<String, dynamic> row(int id) => {
  'id': id,
  'type': 2,
  'tid': id == 34 ? '28' : 95,
  'title': '投稿 $id',
  'duration': 60,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sources = {plugin.id: File('bilibili-pro-1.0.10.js').readAsStringSync()};
  group('哔哩哔哩Pro收藏夹导入', () {
    const pro = EnabledMusicPlugin(
      id: bilibiliProPluginId,
      name: '哔哩哔哩Pro',
      path: '',
    );
    for (final input in [
      '123456789',
      'https://space.bilibili.com/123/favlist?fid=123456789',
      'https://www.bilibili.com/list/ml123456789',
    ]) {
      test('导入 $input 并保留收藏夹资料', () async {
        final pages = <String>[];
        final service = PluginRuntimeService(
          pluginSources: {pro.id: sources[plugin.id]!},
          httpClient: MockClient((request) async {
            expect(request.url.path, '/x/v3/fav/resource/list');
            final params = request.url.queryParameters;
            expect(params['media_id'], '123456789');
            pages.add(params['pn']!);
            return response({
              'info': {'title': '我的公开收藏', 'cover': '//i0.hdslb.com/cover.jpg'},
              'has_more': params['pn'] == '1',
              'medias': [
                {
                  ...row(11),
                  'bvid': 'BV1xx411c7mD',
                  'upper': {'mid': 456, 'name': 'UP主'},
                  'cover': '//i0.hdslb.com/song.jpg',
                },
                if (params['pn'] == '1') ...[
                  {...row(12), 'attr': 9},
                  {...row(13), 'type': 21},
                ] else
                  row(21),
              ],
            });
          }),
        );
        addTearDown(service.dispose);
        final imported = await service.importPlaylist(pro, input);

        expect(pages, ['1', '2']);
        expect(imported.name, '我的公开收藏');
        expect(imported.coverUrl, 'https://i0.hdslb.com/cover.jpg');
        expect(imported.songs.map((song) => song.title), ['投稿 11', '投稿 21']);
        expect(imported.songs.first.artist, 'UP主');
        expect(imported.songs.first.rawData['aid'], 11);
        expect(imported.songs.first.rawData['quality'], bilibiliOriginalAudioQuality);
      });
    }

    test('后续页面失败时保留收藏夹错误，不导入部分结果或搜索结果', () async {
      var calls = 0;
      final service = PluginRuntimeService(
        pluginSources: {pro.id: sources[plugin.id]!},
        httpClient: MockClient((request) async {
          expect(request.url.path, '/x/v3/fav/resource/list');
          if (++calls == 1) {
            return response({'has_more': true, 'medias': [row(1)]});
          }
          return http.Response('{"code":-403,"message":"forbidden"}', 200);
        }),
      );
      addTearDown(service.dispose);
      await expectLater(
        service.importPlaylist(pro, '123456789'),
        throwsA(predicate((Object error) => error.toString().contains('第 2 页'))),
      );
      expect(calls, 2);
    });
  });

  test('MusicFree bilibili 使用搜索资料和真实 UID 加载投稿', () async {
    final service = PluginRuntimeService(
      pluginSources: {
        plugin.id: r'''
          module.exports = {
            async search(keyword, page, type) {
              if (type !== 'artist') return;
              return {data: [{
                name: '测试作者', id: 123, worksNum: 2, description: '作者简介',
                avatar: 'https:////i0.hdslb.com/bfs/face/avatar.jpg',
              }]};
            },
            async getArtistWorks(artist) {
              if (String(artist.id) !== '123') throw Error('需要 B 站真实 UID');
              return {isEnd: true, data: [{id: 1, title: '一条投稿'}]};
            },
          };
        ''',
      },
      httpClient: MockClient((request) async {
        fail('插件已有作者资料与投稿，不需要额外请求：${request.url}');
      }),
    );
    addTearDown(service.dispose);

    final match = (await service.searchArtists(plugin, '测试作者')).single;
    expect(match.coverUrl, 'https://i0.hdslb.com/bfs/face/avatar.jpg');
    expect(
      await service.getBilibiliArtistProfile(plugin, match),
      (name: '测试作者', posts: 2, bio: '作者简介'),
    );
    final songs = await service.getArtistSongs(
      plugin,
      artist({'id': '测试作者', 'mid': 123}),
    );
    expect(songs.single.title, '一条投稿');
  });

  test('MusicFree bilibili 的分 P 列表只请求一次', () async {
    var requests = 0;
    final service = PluginRuntimeService(
      pluginSources: {
        plugin.id: r'''
          const axios = require('axios');
          module.exports = {
            async search() { return []; },
            async getAlbumInfo() {
              return (await axios.get('https://example.org/parts')).data;
            },
          };
        ''',
      },
      httpClient: MockClient((_) async {
        requests++;
        return http.Response(
          jsonEncode({
            'musicList': [
              {'id': 101, 'cid': 101, 'title': '上集'},
              {'id': 102, 'cid': 102, 'title': '下集'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(service.dispose);

    final parts = await service.getAlbumSongs(plugin, artist({'id': 'BV1'}));
    expect(parts.map((part) => part.rawData['cid']), [101, 102]);
    expect(requests, 1);
  });

  test('旧版 B 站歌曲忽略全局下载档位，只显示视频原声', () async {
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((_) async {
        fail('声明的单档音质不需要联网探测');
      }),
    );
    addTearDown(service.dispose);
    final options = await service.discoverQualities(plugin, {
      'id': '123',
      'qualities': ['flac', '320k'],
    }, preferredQuality: '320k');
    expect(options, [bilibiliOriginalAudioQuality]);
    expect(qualityDisplayLabel(options.single), '视频原声');
  });

  test('宿主只获取头像和粉丝，其余作者资料由插件返回', () async {
    int directCalls = 0;
    final service = PluginRuntimeService(
      pluginSources: {
        plugin.id:
            "module.exports = { search: async () => [], getArtistInfo: async () => "
            "({name:'插件昵称', description:'插件简介', worksNum:7}) };",
      },
      httpClient: MockClient((request) async {
        directCalls++;
        expect(request.url.path, '/x/web-interface/card');
        return response({
          'card': {
            'name': '接口昵称',
            'face': 'https://example.org/avatar.jpg',
            'sign': '接口简介',
          },
          'follower': 123,
          'archive_count': 999,
        });
      }),
    );
    addTearDown(service.dispose);

    final profile = await service.getBilibiliArtistProfile(
      plugin,
      artist({'mid': 123}),
    );
    expect(directCalls, 0);
    expect(profile, (name: '插件昵称', posts: 7, bio: '插件简介'));
    final stats = await service.getBilibiliArtistPublicStats('123');
    expect(directCalls, 1);
    expect(stats, (avatar: 'https://example.org/avatar.jpg', followers: 123));
  });

  test('从旧歌曲补查作者 UID 并合并跨页投稿', () async {
    final requested = <String>[];
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((request) async {
        final uri = request.url;
        if (uri.path == '/x/web-interface/view') {
          expect(uri.queryParameters['aid'], '456');
          return response({
            'owner': {'mid': 123},
          });
        }
        expect(uri.path, '/x/v2/medialist/resource/list');
        expect(uri.queryParameters['biz_id'], '123');
        final oid = uri.queryParameters['oid'] ?? '';
        requested.add(oid);
        return response({
          'total_count': 34,
          'has_more': oid.isEmpty,
          'media_list': [
            for (
              var id = oid.isEmpty ? 1 : 30;
              id <= (oid.isEmpty ? 30 : 34);
              id++
            )
              row(id),
          ],
        });
      }),
    );
    addTearDown(service.dispose);

    final songs = await service.getArtistSongs(
      plugin,
      artist({
        'name': '测试作者',
        'bilibiliVideo': {'aid': '456'},
      }),
    );
    expect(songs.map((song) => song.title), [
      '投稿 34',
      for (var i = 1; i <= 33; i++) '投稿 $i',
    ]);
    await service.getArtistSongs(
      plugin,
      artist({
        'name': '测试作者',
        'bilibiliVideo': {'aid': '456'},
      }),
    );
    expect(requested, ['', '30']);
  });

  test('合集列表跨过只有系列的页，合集作品完整分页', () async {
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((request) async {
        final params = request.url.queryParameters;
        final page = int.parse((params['page_num'] ?? params['pn'])!);
        expect(request.url.queryParameters['mid'], '123');
        final pagination = {'page_num': page, 'page_size': 1, 'total': 2};
        if (request.url.path.endsWith('/seasons_series_list')) {
          return response({
            'items_lists': {
              'page': pagination,
              'series_list': [
                if (page == 1)
                  {
                    'meta': {'series_id': 1},
                  },
              ],
              'seasons_list': [
                if (page == 2)
                  {
                    'meta': {'season_id': 2, 'title': '合集一', 'total': 2},
                  },
              ],
            },
          });
        }
        if (request.url.path == '/x/series/archives') {
          expect(params['series_id'], '1');
          return response({
            'page': {'num': page, 'size': 1, 'total': 2},
            'archives': [
              {'aid': 200 + page, 'title': '系列作品 $page', 'duration': 60},
            ],
          });
        }
        expect(request.url.path, '/x/polymer/web-space/seasons_archives_list');
        expect(request.url.queryParameters['season_id'], '2');
        return response({
          'page': pagination,
          'archives': [
            {'aid': 100 + page, 'title': '作品 $page', 'duration': 60},
          ],
        });
      }),
    );
    addTearDown(service.dispose);

    final profile = artist({'mid': 123, 'name': '测试作者'});
    final catalog = await service.getBilibiliArtistCollections(plugin, profile);
    final series = catalog.where((item) => item.isSeries).single;
    final seriesSongs = await service.getBilibiliCollectionSongs(
      plugin,
      profile,
      series,
    );
    expect(seriesSongs.map((song) => song.id), ['201', '202']);
    final collection = catalog.where((item) => !item.isSeries).single;
    expect(collection.title, '合集一');
    final songs = await service.getBilibiliCollectionSongs(
      plugin,
      profile,
      collection,
    );
    expect(songs.map((song) => song.title), ['作品 1', '作品 2']);
    expect(songs.map((song) => song.id), ['101', '102']);
  });

  test('1249 条投稿跨页且接口总数波动时仍然取齐', () async {
    var requests = 0;
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((request) async {
        final cursor = request.url.queryParameters['oid'];
        final first = int.tryParse(cursor ?? '') ?? 1;
        final last = first + 49 < 1249 ? first + 49 : 1249;
        requests++;
        return response({
          'total_count': requests.isEven ? 1248 : 1249,
          'has_more': last < 1249,
          'media_list': [for (var id = first; id <= last; id++) row(id)],
        });
      }),
    );
    addTearDown(service.dispose);
    final songs = await service.getArtistSongs(plugin, artist({'mid': 123}));
    expect(songs, hasLength(1249));
    expect(requests, 26);
  });

  test('播单计数 1717，空间投稿计数 1715，按末页结果展示', () async {
    var statsRequests = 0;
    var expectedPosts = 1715;
    var emptyLastPage = false;
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((request) async {
        if (request.url.path == '/x/space/navnum') {
          statsRequests++;
          expect(request.url.queryParameters['mid'], '123');
          return response({'video': expectedPosts});
        }
        final cursor =
            int.tryParse(request.url.queryParameters['oid'] ?? '') ?? 1;
        final last = cursor + 49 < 1715 ? cursor + 49 : 1715;
        final end = cursor == 1715 || (emptyLastPage && cursor > 1000);
        return response({
          'total_count': emptyLastPage && end ? 0 : 1717,
          'has_more': !end,
          'media_list': [
            if (!emptyLastPage || !end)
              for (var id = cursor; id <= last; id++) row(id),
          ],
        });
      }),
    );
    addTearDown(service.dispose);

    // 意外空页仍不足以将部分结果当成完整列表。
    emptyLastPage = true;
    await expectLater(
      service.getArtistSongs(plugin, artist({'mid': 123})),
      throwsException,
    );
    emptyLastPage = false;
    expectedPosts = 1717;
    await expectLater(
      service.getArtistSongs(plugin, artist({'mid': 123})),
      throwsException,
    );
    expectedPosts = 1715;
    final songs = await service.getArtistSongs(plugin, artist({'mid': 123}));
    expect(songs, hasLength(1715));
    expect(statsRequests, 3);
  });

  test('分页重复按加载故障处理，重试可以恢复', () async {
    var broken = true;
    final service = PluginRuntimeService(
      pluginSources: sources,
      httpClient: MockClient((request) async {
        expect(request.url.path, '/x/v2/medialist/resource/list');
        final first = request.url.queryParameters['oid'] == null;
        return response({
          'total_count': 2,
          'has_more': first || broken,
          'media_list': [row(first || broken ? 1 : 2)],
        });
      }),
    );
    addTearDown(service.dispose);
    final catalog = artist({}, id: '123');
    await expectLater(service.getArtistSongs(plugin, catalog), throwsException);
    broken = false;
    expect(await service.getArtistSongs(plugin, catalog), hasLength(2));
  });
}
