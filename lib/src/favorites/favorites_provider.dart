import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/safe_state_notifier.dart';
import '../library/library_provider.dart';
import '../player/player_provider.dart';
import '../plugins/plugin_runtime.dart';

/// 网络歌曲不在本地 SQLite 曲库中，收藏时必须一并保存展示与重新播放所需信息。
class FavoriteSongSnapshot {
  const FavoriteSongSnapshot({
    required this.path,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    required this.format,
    this.coverUrl,
    this.pluginId,
    this.pluginData,
    this.lyricsRaw,
  });

  final String path;
  final String title;
  final String artist;
  final String album;
  final int duration;
  final String format;
  final String? coverUrl;
  final String? pluginId;
  final Map<String, dynamic>? pluginData;
  final String? lyricsRaw;

  factory FavoriteSongSnapshot.fromSong(Song song) => FavoriteSongSnapshot(
    path: song.path,
    title: song.title,
    artist: song.artist,
    album: song.album,
    duration: song.duration,
    format: song.format,
    coverUrl: song.coverUrl,
    pluginId: song.pluginId,
    pluginData: song.pluginData,
    lyricsRaw: song.lyricsRaw,
  );

  factory FavoriteSongSnapshot.fromQueueItem(QueueItem item) =>
      FavoriteSongSnapshot(
        path: item.path,
        title: item.title,
        artist: item.artist,
        album: item.album,
        duration: (item.durationMs / 1000).round(),
        format: item.pluginId == null ? '网络' : '插件',
        coverUrl: item.coverUrl,
        pluginId: item.pluginId,
        pluginData: item.pluginData,
        lyricsRaw: item.lyricsRaw,
      );

  factory FavoriteSongSnapshot.fromJson(Map<String, dynamic> json) =>
      FavoriteSongSnapshot(
        path: json['path'] as String? ?? '',
        title: json['title'] as String? ?? '',
        artist: json['artist'] as String? ?? '',
        album: json['album'] as String? ?? '',
        duration: (json['duration'] as num?)?.toInt() ?? 0,
        format: json['format'] as String? ?? '网络',
        coverUrl: json['coverUrl'] as String?,
        pluginId: json['pluginId'] as String?,
        pluginData: json['pluginData'] is Map
            ? Map<String, dynamic>.from(json['pluginData'] as Map)
            : null,
        lyricsRaw: json['lyricsRaw'] as String?,
      );

  Map<String, dynamic> toJson() => {
    'path': path,
    'title': title,
    'artist': artist,
    'album': album,
    'duration': duration,
    'format': format,
    'coverUrl': coverUrl,
    'pluginId': pluginId,
    'pluginData': pluginData,
    'lyricsRaw': lyricsRaw,
  };

  FavoriteSongSnapshot withCover(String newCoverUrl) => FavoriteSongSnapshot(
    path: path,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    format: format,
    coverUrl: newCoverUrl,
    pluginId: pluginId,
    pluginData: pluginData,
    lyricsRaw: lyricsRaw,
  );

  /// 回填插件元数据（播放后补齐）。format 一并按插件歌曲语义修正，
  /// 与 fromQueueItem 的判定保持一致。
  FavoriteSongSnapshot withPluginMeta(
    String newPluginId,
    Map<String, dynamic>? newPluginData,
  ) => FavoriteSongSnapshot(
    path: path,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    format: newPluginId.isEmpty ? format : '插件',
    coverUrl: coverUrl,
    pluginId: newPluginId,
    pluginData: newPluginData ?? pluginData,
    lyricsRaw: lyricsRaw,
  );

  Song toSong() {
    final savedCover = coverUrl?.trim() ?? '';
    final recoveredCover = pluginData == null
        ? ''
        : extractPluginCoverUrl(pluginData!);
    return Song(
      path: path,
      title: title,
      artist: artist,
      album: album,
      albumKey: album,
      duration: duration,
      format: format,
      coverUrl: savedCover.isNotEmpty
          ? savedCover
          : (recoveredCover.isEmpty ? null : recoveredCover),
      pluginId: pluginId,
      pluginData: pluginData,
      lyricsRaw: lyricsRaw,
    );
  }
}

/// 收藏歌曲路径集合。
///
/// 本地歌曲仍按路径交给 Rust 查询；网络歌曲额外在 SharedPreferences 中保存快照，
/// 避免把 `plugin://` 虚拟路径误当成本地曲库路径后丢失。
class FavoritesNotifier extends SafeStateNotifier<Set<String>> {
  FavoritesNotifier() : super(const {}) {
    _loaded = _load();
  }

  static const _key = 'favoritePaths';
  static const _songMetadataKey = 'favoriteSongMetadataV1';
  static const _customOrderKey = 'favoriteCustomOrderV1';

  late final Future<void> _loaded;
  final Map<String, FavoriteSongSnapshot> _songSnapshots = {};

  /// 用户手动拖拽后的自定义顺序；null 表示从未自定义过。
  List<String>? _customOrder;

  Future<void> get ready => _loaded;

  /// 当前收藏路径的只读快照，供账号云同步读取。
  Set<String> get paths => Set.unmodifiable(state);

  /// 「自定义」排序顺序（拖拽排序后的完整路径顺序）。
  List<String>? get customOrder =>
      _customOrder == null ? null : List.unmodifiable(_customOrder!);

  Future<SharedPreferences> _prefs() => SharedPreferences.getInstance();

  Future<void> _load() async {
    final prefs = await _prefs();
    final paths = (prefs.getStringList(_key) ?? const <String>[]).toSet();
    final order = prefs.getStringList(_customOrderKey);
    if (order != null && order.isNotEmpty) _customOrder = order;
    final rawMetadata = prefs.getString(_songMetadataKey);
    if (rawMetadata != null && rawMetadata.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMetadata);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.value is! Map) continue;
            final snapshot = FavoriteSongSnapshot.fromJson(
              Map<String, dynamic>.from(entry.value as Map),
            );
            if (snapshot.path.isNotEmpty && paths.contains(snapshot.path)) {
              _songSnapshots[snapshot.path] = snapshot;
            }
          }
        }
      } catch (_) {
        // 旧版本或损坏的元数据不应影响本地收藏路径加载。
      }
    }
    state = paths;
  }

  bool isFavorite(String path) => state.contains(path);

  FavoriteSongSnapshot? snapshotFor(String path) => _songSnapshots[path];

  /// 为旧版本只保存了路径的网络收藏补齐歌曲快照，不改变收藏状态。
  Future<void> rememberSnapshot(FavoriteSongSnapshot song) async {
    await _loaded;
    if (!state.contains(song.path) ||
        !_needsSnapshot(song.path, song.pluginId) ||
        _songSnapshots.containsKey(song.path)) {
      return;
    }
    _songSnapshots[song.path] = song;
    await _persist();
  }

  /// 补拉封面回写：收藏快照存在且封面为空时填入补拉结果。
  /// 不回写的话，收藏列表与备份迁移到其他设备后的封面都会和
  /// 播放页实际显示的不一致。仅更新持久化快照，不触发收藏集合变更。
  Future<void> backfillCover(String path, String coverUrl) async {
    await _loaded;
    final trimmed = coverUrl.trim();
    final snapshot = _songSnapshots[path];
    if (trimmed.isEmpty ||
        snapshot == null ||
        snapshot.coverUrl?.trim().isNotEmpty == true) {
      return;
    }
    _songSnapshots[path] = snapshot.withCover(trimmed);
    await _persist();
  }

  /// 播放后回填插件元数据：识曲页收藏的歌曲 pluginId 为空，回退解析
  /// 成功后补齐，收藏列表右侧才能显示插件名标签。仅更新持久化快照，
  /// 不触发收藏集合变更；已有插件 ID 的快照直接跳过。
  Future<void> backfillPluginMeta(
    String path,
    String pluginId,
    Map<String, dynamic>? pluginData,
  ) async {
    await _loaded;
    final id = pluginId.trim();
    final snapshot = _songSnapshots[path];
    if (id.isEmpty ||
        snapshot == null ||
        snapshot.pluginId?.trim().isNotEmpty == true) {
      return;
    }
    _songSnapshots[path] = snapshot.withPluginMeta(id, pluginData);
    await _persist();
  }

  /// 切换收藏状态，返回切换后的结果（true 表示已收藏）。
  /// 新收藏插入最前（默认排序下新歌置顶），已有顺序保持不变。
  Future<bool> toggle(String path, {FavoriteSongSnapshot? song}) async {
    await _loaded;
    final added = !state.contains(path);
    if (added) {
      if (song != null && _needsSnapshot(path, song.pluginId)) {
        _songSnapshots[path] = song;
      }
      // 用户拖拽过排序时同步前置，保证新收藏在「自定义」排序下也置顶。
      if (_customOrder != null && !_customOrder!.contains(path)) {
        _customOrder = [path, ..._customOrder!];
      }
      state = {path, ...state};
    } else {
      _songSnapshots.remove(path);
      _customOrder = _customOrder?.where((value) => value != path).toList();
      state = {...state}..remove(path);
    }
    await _persist();
    return added;
  }

  /// 批量取消收藏（多选删除）。返回实际移除的数量。
  Future<int> removeAll(Iterable<String> paths) async {
    await _loaded;
    final next = state.toSet();
    var removed = 0;
    for (final path in paths) {
      if (next.remove(path)) {
        removed++;
        _songSnapshots.remove(path);
      }
    }
    if (removed == 0) return 0;
    _customOrder = _customOrder?.where(next.contains).toList();
    state = next;
    await _persist();
    return removed;
  }

  /// 换源：把收藏中的旧路径原位替换为新歌曲（收藏页批量换源用）。
  /// 保持收藏顺序与自定义排序位置不变；返回是否替换成功。
  Future<bool> replacePath(String oldPath, FavoriteSongSnapshot newSong) async {
    await _loaded;
    if (!state.contains(oldPath) || oldPath == newSong.path) return false;
    state = {
      for (final path in state) path == oldPath ? newSong.path : path,
    };
    _songSnapshots.remove(oldPath);
    if (_needsSnapshot(newSong.path, newSong.pluginId)) {
      _songSnapshots[newSong.path] = newSong;
    }
    if (_customOrder != null && _customOrder!.contains(oldPath)) {
      _customOrder = [
        for (final path in _customOrder!) path == oldPath ? newSong.path : path,
      ];
    }
    await _persist();
    return true;
  }

  /// 保存「自定义」排序结果（拖拽排序后的完整路径顺序）。
  Future<void> setCustomOrder(List<String> order) async {
    await _loaded;
    // 只保留仍在收藏中的路径，保持与收藏集合一致。
    _customOrder = order.where(state.contains).toList();
    await _persist();
  }

  /// 批量添加收藏（多选一键收藏）。已在收藏中的跳过，返回实际新增数量。
  /// 新收藏按传入顺序批量置顶，已有顺序保持不变。
  Future<int> addAll(Iterable<FavoriteSongSnapshot> songs) async {
    await _loaded;
    final newPaths = <String>{};
    var added = 0;
    for (final song in songs) {
      if (state.contains(song.path) || newPaths.contains(song.path)) continue;
      newPaths.add(song.path);
      added++;
      if (_needsSnapshot(song.path, song.pluginId)) {
        _songSnapshots[song.path] = song;
      }
    }
    if (added == 0) return 0;
    // 用户拖拽过排序时同步批量前置，保证新收藏在「自定义」排序下也置顶。
    if (_customOrder != null) {
      final known = _customOrder!.toSet();
      final fresh = [
        for (final path in newPaths)
          if (known.add(path)) path,
      ];
      if (fresh.isNotEmpty) _customOrder = [...fresh, ..._customOrder!];
    }
    state = {...newPaths, ...state};
    await _persist();
    return added;
  }

  bool _needsSnapshot(String path, String? pluginId) =>
      pluginId?.trim().isNotEmpty == true ||
      path.startsWith('plugin://') ||
      path.startsWith('lx://') ||
      path.startsWith('http://') ||
      path.startsWith('https://');

  Future<void> _persist() async {
    final prefs = await _prefs();
    await prefs.setStringList(_key, state.toList());
    if (_customOrder == null || _customOrder!.isEmpty) {
      await prefs.remove(_customOrderKey);
    } else {
      await prefs.setStringList(_customOrderKey, _customOrder!);
    }
    if (_songSnapshots.isEmpty) {
      await prefs.remove(_songMetadataKey);
    } else {
      await prefs.setString(
        _songMetadataKey,
        jsonEncode(
          _songSnapshots.map(
            (path, snapshot) => MapEntry(path, snapshot.toJson()),
          ),
          toEncodable: (value) => value.toString(),
        ),
      );
    }
  }

  Future<void> clear() async {
    await _loaded;
    state = const {};
    _songSnapshots.clear();
    _customOrder = null;
    final prefs = await _prefs();
    await prefs.remove(_key);
    await prefs.remove(_songMetadataKey);
    await prefs.remove(_customOrderKey);
  }

  /// 合并云端收藏。收藏在云端是独立数据，不会创建或写入“我喜欢”歌单。
  Future<int> mergeCloudFavorites(
    Iterable<FavoriteSongSnapshot> incoming,
  ) async {
    await _loaded;
    final next = state.toSet();
    // 同一首歌可能以不同写法存在：音源 URL 的签名/时效参数每次刷新都变，
    // http 与 https 混用，本地路径分隔符与大小写不一致。只按原始 path 判重
    // 会漏掉这些同义条目，表现为“确认云同步后收藏翻倍”。这里额外用归一化
    // 键判重，已有任一等价写法时不再追加入口。
    final keys = next.map(_favoriteKey).toSet();
    var added = 0;
    var changed = false;
    for (final song in incoming) {
      final path = song.path.trim();
      if (path.isEmpty) continue;
      if (next.contains(path)) {
        if (_songSnapshots[path] != song) changed = true;
        _songSnapshots[path] = song;
        continue;
      }
      if (!keys.add(_favoriteKey(path))) continue;
      next.add(path);
      added++;
      changed = true;
      _songSnapshots[path] = song;
    }
    if (changed) {
      state = next;
      await _persist();
    }
    return added;
  }

  /// 收藏去重的归一化键：仅抹平与歌曲身份无关的差异（协议、片段、
  /// 签名/时效查询参数、路径分隔符与大小写），其余参数保留，避免误合并。
  static String _favoriteKey(String path) {
    var value = path.trim();
    if (value.isEmpty) return value;
    final lower = value.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      final hashIndex = value.indexOf('#');
      if (hashIndex >= 0) value = value.substring(0, hashIndex);
      final queryIndex = value.indexOf('?');
      if (queryIndex < 0) return value.toLowerCase();
      final base = value.substring(0, queryIndex).toLowerCase();
      const volatile = {
        'token',
        'sign',
        'signature',
        'expires',
        'expire',
        'exp',
        'ts',
        't',
        'timestamp',
        'auth',
        'auth_key',
        'nonce',
      };
      final kept = <String>[];
      for (final param in value.substring(queryIndex + 1).split('&')) {
        if (param.isEmpty) continue;
        final name = param.split('=').first.toLowerCase();
        if (volatile.contains(name)) continue;
        kept.add(param);
      }
      kept.sort();
      return kept.isEmpty ? base : '$base?${kept.join('&')}';
    }
    return value.replaceAll('\\', '/').toLowerCase();
  }
}

final favoritesProvider = StateNotifierProvider<FavoritesNotifier, Set<String>>(
  (ref) {
    return FavoritesNotifier();
  },
);

/// 主页首帧后预热本地收藏歌曲查询。网络收藏使用已保存的快照，不需要
/// 访问曲库；本地收藏则提前完成一次批量查询，避免进入收藏页时和转场同帧
/// 触发数据库读取。
void preloadFavoriteSongs(WidgetRef ref) {
  unawaited(
    () async {
      final notifier = ref.read(favoritesProvider.notifier);
      await notifier.ready;
      final localPaths = notifier.paths
          .where((path) => notifier.snapshotFor(path) == null)
          .toList(growable: false);
      if (localPaths.isEmpty) return;
      await ref.read(libraryProvider.notifier).songsByPaths(localPaths);
    }().catchError((_) {}),
  );
}
