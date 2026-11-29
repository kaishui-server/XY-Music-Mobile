import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/src/favorites/favorites_provider.dart';
import 'package:xy_music/src/library/library_provider.dart';
import 'package:xy_music/src/playlists/playlists_provider.dart';

/// 账号云同步合并去重回归测试：确认“本地已有数据 + 登录确认云同步”不会
/// 让歌单、收藏、插件在本地翻倍。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('云端同名歌单与本地 id 不同时合并为一份，不新建第二份', () async {
    SharedPreferences.setMockInitialValues({
      'mobilePlaylistsV1': jsonEncode([
        {
          'id': 'local-list',
          'name': '我的收藏',
          'songPaths': ['D:/Music/a.mp3'],
          'createdAt': '2026-11-01T10:00:00.000',
        },
      ]),
    });
    final notifier = PlaylistsNotifier();
    await notifier.ready;

    final cloudSong = PlaylistSongSnapshot.fromSong(
      const Song(
        path: 'D:/Music/b.mp3',
        title: 'B',
        artist: '歌手',
        album: '专辑',
        albumKey: '专辑',
        duration: 180,
        format: 'flac',
      ),
    );
    await notifier.mergeCloudPlaylist(
      id: 'cloud-list',
      name: ' 我的收藏 ',
      createdAt: DateTime(2026, 11, 20),
      songs: [cloudSong],
    );

    expect(notifier.items.length, 1);
    expect(notifier.items.single.id, 'local-list');
    expect(notifier.items.single.songPaths, ['D:/Music/a.mp3', 'D:/Music/b.mp3']);
  });

  test('云端歌单 id 与本地一致时重复合并幂等，不追加重复歌曲', () async {
    final notifier = PlaylistsNotifier();
    await notifier.ready;
    final song = PlaylistSongSnapshot.fromSong(
      const Song(
        path: 'D:/Music/a.mp3',
        title: 'A',
        artist: '歌手',
        album: '专辑',
        albumKey: '专辑',
        duration: 180,
        format: 'flac',
      ),
    );

    await notifier.mergeCloudPlaylist(
      id: 'list-1',
      name: '通勤',
      createdAt: DateTime(2026, 11, 1),
      songs: [song],
    );
    await notifier.mergeCloudPlaylist(
      id: 'list-1',
      name: '通勤',
      createdAt: DateTime(2026, 11, 1),
      songs: [song],
    );

    expect(notifier.items.length, 1);
    expect(notifier.items.single.songPaths, ['D:/Music/a.mp3']);
  });

  test('收藏同一首歌仅签名参数不同时不再重复追加', () async {
    final notifier = FavoritesNotifier();
    await notifier.ready;
    const path = 'https://cdn.example.com/a.mp3?sign=old&expires=1&id=9';
    await notifier.toggle(path);
    expect(notifier.state.length, 1);

    final added = await notifier.mergeCloudFavorites(const [
      FavoriteSongSnapshot(
        path: 'https://cdn.example.com/a.mp3?sign=new&expires=2&id=9',
        title: 'A',
        artist: '歌手',
        album: '专辑',
        duration: 180,
        format: 'mp3',
      ),
    ]);

    expect(added, 0);
    expect(notifier.state.length, 1);
  });

  test('收藏不同歌曲仍会正常追加', () async {
    final notifier = FavoritesNotifier();
    await notifier.ready;
    await notifier.toggle('https://cdn.example.com/a.mp3?id=1');

    final added = await notifier.mergeCloudFavorites(const [
      FavoriteSongSnapshot(
        path: 'https://cdn.example.com/b.mp3?id=2',
        title: 'B',
        artist: '歌手',
        album: '专辑',
        duration: 180,
        format: 'mp3',
      ),
    ]);

    expect(added, 1);
    expect(notifier.state.length, 2);
  });
}
