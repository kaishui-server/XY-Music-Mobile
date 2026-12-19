import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../plugins/plugin_runtime.dart';
import 'player_provider.dart';

final bilibiliInlineVideoProvider =
    ChangeNotifierProvider<BilibiliInlineVideoSession>((ref) {
      final session = BilibiliInlineVideoSession(ref);
      ref.listen(playerProvider, session.onPlaybackChanged);
      return session;
    });

@visibleForTesting
({bool seek, double rate}) bilibiliVideoClockCorrection({
  required Duration audioPosition,
  required Duration videoPosition,
  required bool playing,
}) {
  final drift = (audioPosition - videoPosition).inMilliseconds;
  if (!playing) return (seek: drift.abs() > 80, rate: 1.0);
  if (drift.abs() > 1500) return (seek: true, rate: 1.0);
  // 连续播放时用无声视频的小幅变速追赶，避免每次偏差都重建缓冲。
  if (drift.abs() <= 120) return (seek: false, rate: 1.0);
  return (seek: false, rate: drift > 0 ? 1.08 : .92);
}

/// 详情页收起时保留视频会话。重新展开时用当前音频时间恢复画面。
class BilibiliInlineVideoSession extends ChangeNotifier {
  BilibiliInlineVideoSession(this._ref);

  final Ref _ref;
  String? _path;
  VideoPlayerController? _controller;
  int _request = 0;
  int _views = 0;
  bool _foreground = true;
  bool _syncing = false;
  bool _clockDirty = false;
  bool _forceSeek = false;
  bool _disposed = false;
  final Stopwatch _syncClock = Stopwatch()..start();
  int _nextPositionCheckMs = 0;
  int? _lastAudioSampleMs;
  double _videoRate = 1.0;

  String? get path => _path;
  VideoPlayerController? get controller => _controller;

  void attach() {
    _views++;
    _foreground = true;
    _scheduleSync(forceSeek: true);
  }

  void detach() {
    _views--;
    _scheduleSync();
  }

  void setForeground(bool foreground) {
    _foreground = foreground;
    _scheduleSync(forceSeek: foreground);
  }

  void onPlaybackChanged(PlaybackState? previous, PlaybackState current) {
    final path = _path;
    if (path == null) return;
    if (path != current.current?.path) {
      _clear();
      return;
    }
    if (_views == 0 || !_foreground) return;
    final now = _syncClock.elapsedMilliseconds;
    final lastSample = _lastAudioSampleMs;
    _lastAudioSampleMs = now;
    final delta = current.position - (previous?.position ?? current.position);
    final expectedAdvance = lastSample == null
        ? 0.0
        : (now - lastSample) * current.playbackSpeed / 1000;
    final jumped = delta < -.25 || delta - expectedAdvance > .85;
    _scheduleSync(forceSeek: jumped);
  }

  Future<void> toggle(QueueItem item) async {
    if (_path == item.path) {
      _clear();
      return;
    }
    final raw = item.pluginData;
    if (raw == null || raw.isEmpty) return;
    final request = ++_request;
    bool isCurrent() =>
        !_disposed &&
        request == _request &&
        _ref.read(playerProvider).current?.path == item.path;
    _path = item.path;
    notifyListeners();
    VideoPlayerController? pending;
    try {
      final plugins = await _ref.read(enabledMusicPluginsProvider.future);
      if (!isCurrent()) return;
      final plugin = plugins
          .where((value) => value.id == item.pluginId)
          .firstOrNull;
      if (plugin == null) throw StateError('哔哩哔哩插件已停用或删除');
      final source = await _ref
          .read(pluginRuntimeProvider)
          .resolveVideoSource(
            plugin,
            raw,
            path: item.path,
            videoQuality: '720P',
          )
          .timeout(const Duration(seconds: 20));
      if (!isCurrent()) return;
      Object? lastError;
      for (final url in [source.url, ...source.backupUrls]) {
        final candidate = VideoPlayerController.networkUrl(
          Uri.parse(url),
          httpHeaders: source.headers,
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
        );
        try {
          await candidate.initialize().timeout(const Duration(seconds: 8));
          pending = candidate;
          break;
        } catch (error) {
          lastError = error;
          await candidate.dispose();
          if (!isCurrent()) return;
        }
      }
      final video = pending;
      if (video == null) throw lastError ?? StateError('视频地址无法播放');
      if (!isCurrent()) return;
      await video.setVolume(0);
      if (!isCurrent()) return;
      final position = _ref.read(playerProvider).position;
      if (position > 0) await video.seekTo(_positionFor(video, position));
      if (!isCurrent()) return;
      _controller = video;
      pending = null;
      notifyListeners();
      _scheduleSync();
    } catch (_) {
      if (!isCurrent()) return;
      _clear();
      rethrow;
    } finally {
      await pending?.dispose();
    }
  }

  Duration _positionFor(VideoPlayerController video, double seconds) {
    final end = math.max(0, video.value.duration.inMilliseconds - 1);
    return Duration(milliseconds: (seconds * 1000).round().clamp(0, end));
  }

  void _clear({bool notify = true}) {
    _request++;
    final video = _controller;
    _controller = null;
    _path = null;
    _clockDirty = false;
    _forceSeek = false;
    _nextPositionCheckMs = 0;
    _lastAudioSampleMs = null;
    _videoRate = 1.0;
    if (video != null) unawaited(video.dispose());
    if (notify) notifyListeners();
  }

  void _scheduleSync({bool forceSeek = false}) {
    if (_controller == null) return;
    _clockDirty = true;
    _forceSeek = _forceSeek || forceSeek;
    if (!_syncing) unawaited(_sync());
  }

  Future<void> _sync() async {
    _syncing = true;
    try {
      while (!_disposed && _clockDirty) {
        _clockDirty = false;
        final forceSeek = _forceSeek;
        _forceSeek = false;
        final video = _controller;
        if (video == null) break;
        final playback = _ref.read(playerProvider);
        final visible = _views > 0 && _foreground;
        final shouldPlay = visible && _shouldPlayVideo(video, playback);
        final playChanged = video.value.isPlaying != shouldPlay;
        try {
          if (!shouldPlay && video.value.isPlaying) await video.pause();
          if (!visible || !identical(_controller, video)) continue;
          final now = _syncClock.elapsedMilliseconds;
          if (forceSeek ||
              playChanged ||
              (now >= _nextPositionCheckMs && !video.value.isBuffering)) {
            _nextPositionCheckMs = now + 500;
            final videoPosition = forceSeek ? null : await video.position;
            if (!identical(_controller, video) || _views == 0 || !_foreground) {
              continue;
            }
            final audio = _ref.read(playerProvider);
            if (audio.current?.path != _path) continue;
            final target = _positionFor(video, audio.position);
            final correction = forceSeek || videoPosition == null
                ? (seek: forceSeek, rate: 1.0)
                : bilibiliVideoClockCorrection(
                    audioPosition: target,
                    videoPosition: videoPosition,
                    playing: _shouldPlayVideo(video, audio),
                  );
            _videoRate = correction.rate;
            if (correction.seek) {
              await video.seekTo(target);
              // 给分段视频足够时间缓冲，避免连续跳转造成顿挫。
              _nextPositionCheckMs = _syncClock.elapsedMilliseconds + 2500;
            }
          }
          if (!identical(_controller, video)) continue;
          final audio = _ref.read(playerProvider);
          final speed =
              audio.playbackSpeed *
              (_shouldPlayVideo(video, audio) ? _videoRate : 1.0);
          if (video.value.playbackSpeed != speed) {
            await video.setPlaybackSpeed(speed);
          }
          if (identical(_controller, video) &&
              _views > 0 &&
              _foreground &&
              !video.value.isPlaying &&
              _shouldPlayVideo(video, _ref.read(playerProvider))) {
            await video.play();
          }
        } catch (_) {
          // 切换歌曲或关闭视频可能正好释放控制器。
        }
      }
    } finally {
      _syncing = false;
    }
  }

  bool _shouldPlayVideo(VideoPlayerController video, PlaybackState playback) =>
      playback.isPlaying &&
      !playback.isLoading &&
      playback.position * 1000 < video.value.duration.inMilliseconds;

  @override
  void dispose() {
    _disposed = true;
    _clear(notify: false);
    super.dispose();
  }
}
