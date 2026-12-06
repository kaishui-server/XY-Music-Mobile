import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xy_music/src/library/library_provider.dart';
import 'package:xy_music/src/playlists/playlists_provider.dart';

/// 歌单自定义顺序在「云同步往返」中的保留回归测试：同步（上传、下载、
/// 合并）都不能把用户拖拽出来的顺序退回成歌曲添加顺序。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  PlaylistSongSnapshot snapshot(String name) => PlaylistSongSnapshot.fromSong(
    Song(
      path: 'D:/Music/$name.mp3',
      title: name.toUpperCase(),
      artist: '歌手',
      album: '专辑',
      albumKey: '专辑',
      duration: 180,
      format: 'flac',
    ),
  );

  test('本机新建歌单从云端恢复时沿用云端自定义顺序，而非歌曲添加顺序', () async {
    final notifier = PlaylistsNotifier();
    await notifier.ready;

    // 云端快照按用户拖拽后的顺序上传：c、a、b。
    await notifier.mergeCloudPlaylist(
      id: 'cloud-list',
      name: '通勤',
      createdAt: DateTime(2026, 12, 1),
      songs: [snapshot('c'), snapshot('a'), snapshot('b')],
      customOrder: ['D:/Music/c.mp3', 'D:/Music/a.mp3', 'D:/Music/b.mp3'],
    );

    final playlist = notifier.items.single;
    expect(playlist.songPaths, [
      'D:/Music/c.mp3',
      'D:/Music/a.mp3',
      'D:/Music/b.mp3',
    ]);
    expect(playlist.customOrder, [
      'D:/Music/c.mp3',
      'D:/Music/a.mp3',
      'D:/Music/b.mp3',
    ]);
    expect(playlist.orderedSongPaths, playlist.songPaths);
  });

  test('本地已拖拽的排序不被云端旧顺序覆盖，云端新补的歌追加到末尾', () async {
    SharedPreferences.setMockInitialValues({
      'mobilePlaylistsV1': jsonEncode([
        {
          'id': 'list-1',
          'name': '通勤',
          'songPaths': ['D:/Music/a.mp3', 'D:/Music/b.mp3'],
          'createdAt': '2026-12-01T10:00:00.000',
          'customOrder': ['D:/Music/b.mp3', 'D:/Music/a.mp3'],
        },
      ]),
    });
    final notifier = PlaylistsNotifier();
    await notifier.ready;

    // 云端仍是旧的添加顺序 a、b，并多出一首新歌 c。
    await notifier.mergeCloudPlaylist(
      id: 'list-1',
      name: '通勤',
      createdAt: DateTime(2026, 12, 1),
      songs: [snapshot('a'), snapshot('b'), snapshot('c')],
      customOrder: ['D:/Music/a.mp3', 'D:/Music/b.mp3', 'D:/Music/c.mp3'],
    );

    final playlist = notifier.items.single;
    // 本地拖拽顺序保留，新歌排在末尾（不是置顶）。
    expect(playlist.customOrder, [
      'D:/Music/b.mp3',
      'D:/Music/a.mp3',
      'D:/Music/c.mp3',
    ]);
    expect(playlist.orderedSongPaths.last, 'D:/Music/c.mp3');
    expect(playlist.songPaths, [
      'D:/Music/a.mp3',
      'D:/Music/b.mp3',
      'D:/Music/c.mp3',
    ]);
  });

  test('本机从未排序的歌单，合并时采用云端顺序补齐', () async {
    SharedPreferences.setMockInitialValues({
      'mobilePlaylistsV1': jsonEncode([
        {
          'id': 'list-1',
          'name': '通勤',
          'songPaths': ['D:/Music/a.mp3'],
          'createdAt': '2026-12-01T10:00:00.000',
        },
      ]),
    });
    final notifier = PlaylistsNotifier();
    await notifier.ready;

    await notifier.mergeCloudPlaylist(
      id: 'list-1',
      name: '通勤',
      createdAt: DateTime(2026, 12, 1),
      songs: [snapshot('a'), snapshot('b')],
      customOrder: ['D:/Music/b.mp3', 'D:/Music/a.mp3'],
    );

    final playlist = notifier.items.single;
    expect(playlist.customOrder, [
      'D:/Music/b.mp3',
      'D:/Music/a.mp3',
    ]);
    expect(playlist.orderedSongPaths, ['D:/Music/b.mp3', 'D:/Music/a.mp3']);
  });

  test('orderedSongPaths 剔除已移除歌曲并补齐未记录的歌曲', () {
    final playlist = MobilePlaylist(
      id: 'list-1',
      name: '通勤',
      songPaths: const ['D:/Music/x.mp3', 'D:/Music/y.mp3', 'D:/Music/n.mp3'],
      createdAt: DateTime(2026, 12, 1),
      customOrder: const ['D:/Music/y.mp3', 'D:/Music/gone.mp3', 'D:/Music/x.mp3'],
    );

    expect(playlist.orderedSongPaths, [
      'D:/Music/y.mp3',
      'D:/Music/x.mp3',
      'D:/Music/n.mp3',
    ]);
  });

  test('歌单 JSON 往返保留自定义顺序，本地持久化不丢排序', () {
    final playlist = MobilePlaylist(
      id: 'list-1',
      name: '通勤',
      songPaths: const ['D:/Music/a.mp3', 'D:/Music/b.mp3'],
      createdAt: DateTime(2026, 12, 1),
      customOrder: const ['D:/Music/b.mp3', 'D:/Music/a.mp3'],
    );

    final restored = MobilePlaylist.fromJson(
      jsonDecode(jsonEncode(playlist.toJson())) as Map<String, dynamic>,
    );

    expect(restored.customOrder, ['D:/Music/b.mp3', 'D:/Music/a.mp3']);
    expect(restored.orderedSongPaths, ['D:/Music/b.mp3', 'D:/Music/a.mp3']);
  });
}
