import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:rxdart/rxdart.dart';
import 'package:synchronized/synchronized.dart';

export 'package:audio_service/audio_service.dart' show MediaItem;

late SwitchAudioHandler _audioHandler;
late JustAudioPlatform _platform;

/// XY Music 本地补丁：暴露内部 SwitchAudioHandler，宿主应用可用它在
/// just_audio_background 初始化完成后替换/包装 inner handler，例如为
/// “单 URL 播放”模型补上媒体通知的上一首/下一首控件。
/// 未初始化（JustAudioBackground.init 尚未调用）时抛出 LateInitializationError。
SwitchAudioHandler get xySwitchAudioHandler => _audioHandler;

/// XY Music 本地补丁：当前活跃的平台播放 handler（最近一次被创建的
/// `_PlayerAudioHandler`）。
///
/// 宿主若在 inner 上包了一层媒体会话桥接，播放器实例重建（内存治理
/// dispose 后新建 AudioPlayer）时 [_JustAudioPlayer] 不会再把 inner 换回
/// 新 handler（见其构造函数里的保留逻辑），桥接于是继续监听**已释放的旧
/// handler**：PlaybackState 冻结在释放前那一帧，通知栏的播放/暂停图标、
/// 进度条都不再变化（用户看到的就是"点了播放没反应"）。宿主凭本访问器
/// 拿到新的裸 handler 重新包裹即可恢复转发。
AudioHandler? _xyCurrentPlayerHandler;
AudioHandler? get xyCurrentPlayerHandler => _xyCurrentPlayerHandler;

/// XY Music 本地补丁：平台播放 handler 就位探测（混淆安全）。
///
/// 混淆构建（--obfuscate）会把 Dart 类名替换成无意义符号，
/// 宿主不能用 `runtimeType.toString() == '_PlayerAudioHandler'`
/// 识别平台 handler（恒 false，导致媒体会话桥接永远装不上、
/// 通知栏只剩默认三键）。补丁包与宿主同程序编译，`is` 类型判断
/// 不受混淆影响，故经此扩展暴露判断。
extension XySwitchAudioHandlerProbe on SwitchAudioHandler {
  /// inner 是否已是内部 _PlayerAudioHandler（平台播放器完成初始化）。
  bool get xyInnerPlayerReady => inner is _PlayerAudioHandler;
}

/// XY Music 本地补丁：跨代理链的均衡器门面。
///
/// 真实平台播放器在 [_initPlayer] 时被注入原生 AndroidEqualizer（默认
/// 停用），本门面在其首次 load（audio session attach、原生均衡器创建）
/// 之后按需读写。未就绪时缓存开关与增益，load 完成后自动重放；audio
/// session 变化重建均衡器也会触发重放。宿主应用直接读写本门面，外层
/// just_audio 播放器不再挂任何音频效果。
final XyAndroidEqualizer xyAndroidEqualizer = XyAndroidEqualizer();

/// XY Music 本地补丁：响度增益（LoudnessEnhancer）门面。
///
/// 与 [xyAndroidEqualizer] 同机制：真实平台播放器在 [_initPlayer] 时被
/// 注入原生 AndroidLoudnessEnhancer（默认停用），供宿主实现均衡器前级
/// （preamp）、音量增强等整体 dB 增益。未就绪时缓存，load 后重放。
final XyAndroidLoudnessEnhancer xyLoudnessEnhancer =
    XyAndroidLoudnessEnhancer();

/// XY Music 本地补丁：设备原生音频效果可用性。
///
/// 宿主应在初始化音频之前探测并写入结果（见 [xySetAndroidAudioEffectsSupported]）。
/// 部分机型（实测 OnePlus Android 16）的音频 HAL 不提供系统均衡器实现，
/// `android.media.audiofx.AudioEffect` 构造时抛 RuntimeException
/// （"Cannot initialize effect engine for type: 0bed4300-... Error: -3"）。
/// just_audio 只要被注入 AndroidEqualizer/AndroidLoudnessEnhancer，就会在
/// audio session 建立时构造对应效果；该异常发生在主线程且无人捕获，会直接
/// 把整个进程判为崩溃退出。因此不可用时干脆不注入，音效在该机型上降级。
bool xyAndroidEqualizerSupported = true;
bool xyAndroidLoudnessEnhancerSupported = true;

/// 写入原生音频效果能力探测结果（宿主在音频初始化前调用一次）。
void xySetAndroidAudioEffectsSupported({
  required bool equalizer,
  required bool loudnessEnhancer,
}) {
  xyAndroidEqualizerSupported = equalizer;
  xyAndroidLoudnessEnhancerSupported = loudnessEnhancer;
}

/// 均衡器单个频段的可读信息。
class XyEqualizerBandInfo {
  const XyEqualizerBandInfo({
    required this.index,
    required this.centerFrequency,
    required this.gain,
  });

  /// 频段下标（从 0 开始）。
  final int index;

  /// 中心频率（Hz）。
  final double centerFrequency;

  /// 当前增益（dB）。
  final double gain;
}

/// 均衡器整体的可读信息。
class XyEqualizerInfo {
  const XyEqualizerInfo({
    required this.minDecibels,
    required this.maxDecibels,
    required this.bands,
  });

  final double minDecibels;
  final double maxDecibels;
  final List<XyEqualizerBandInfo> bands;
}

class XyAndroidEqualizer {
  AudioPlayerPlatform? _platform;

  /// 是否已完成过至少一次 load（原生均衡器已随 audio session 创建）。
  bool _sourceLoaded = false;

  /// 缓存的开关状态与各频段增益（dB），load 后重放。
  bool _enabled = false;
  final Map<int, double> _bandGains = {};

  /// 最近一次 [applyMapped] 的入参缓存：load 后重放时按（可能更新的）
  /// 原生频段重新插值映射。
  List<double>? _mappedSourceGains;
  List<double>? _mappedSourceFreqs;

  /// 原生均衡器真实频段的中心频率缓存（Hz，按下标对应）。
  /// 首次成功读取后缓存，播放器重建（_bind）时清空。
  List<double>? _nativeBandFreqs;

  void _bind(AudioPlayerPlatform platform) {
    _platform = platform;
    _sourceLoaded = false;
    _nativeBandFreqs = null;
  }

  Future<void> _onSourceLoaded() async {
    _sourceLoaded = true;
    await _refreshNativeBands();
    await _reapply();
  }

  /// 读取原生均衡器真实频段参数并缓存中心频率。失败（均衡器尚未就绪
  /// 或平台不支持）时保持缓存为空，重放退化为按下标直写。
  Future<void> _refreshNativeBands() async {
    final platform = _platform;
    if (platform == null || !_sourceLoaded) return;
    if (_nativeBandFreqs != null) return;
    try {
      final response = await platform.androidEqualizerGetParameters(
          AndroidEqualizerGetParametersRequest());
      final freqs = [
        for (final band in response.parameters.bands) band.centerFrequency,
      ];
      if (freqs.isNotEmpty) _nativeBandFreqs = freqs;
    } catch (_) {
      // 原生均衡器暂不可用：保持缓存为空，下次 load 后重试。
    }
  }

  /// 把缓存的开关与增益写入真实平台播放器上的原生均衡器。
  /// 均衡器尚未创建（切换音源瞬间）时静默失败，下次 load 后重放。
  Future<void> _reapply() async {
    final platform = _platform;
    if (platform == null || !_sourceLoaded) return;
    try {
      await platform.audioEffectSetEnabled(AudioEffectSetEnabledRequest(
        type: 'AndroidEqualizer',
        enabled: _enabled,
      ));
      for (final entry in _bandGains.entries) {
        await platform.androidEqualizerBandSetGain(
          AndroidEqualizerBandSetGainRequest(
            bandIndex: entry.key,
            gain: entry.value,
          ),
        );
      }
    } catch (_) {
      // 原生均衡器暂不可用：保留缓存，待下次 load 完成后重放。
    }
  }

  /// 读取均衡器参数（频段列表、dB 范围、各频段当前增益）。
  /// 播放器尚未 load 或均衡器尚未就绪时返回 null，宿主可稍后重试。
  Future<XyEqualizerInfo?> readInfo() async {
    final platform = _platform;
    if (platform == null || !_sourceLoaded) return null;
    try {
      final response = await platform.androidEqualizerGetParameters(
          AndroidEqualizerGetParametersRequest());
      final message = response.parameters;
      return XyEqualizerInfo(
        minDecibels: message.minDecibels,
        maxDecibels: message.maxDecibels,
        bands: [
          for (final band in message.bands)
            XyEqualizerBandInfo(
              index: band.index,
              centerFrequency: band.centerFrequency,
              gain: band.gain,
            ),
        ],
      );
    } catch (_) {
      return null;
    }
  }

  /// 设置均衡器开关（未就绪时缓存，load 后生效）。
  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    await _reapply();
  }

  /// 设置单个频段增益（dB，未就绪时缓存，load 后生效）。
  Future<void> setBandGain(int index, double gain) async {
    _bandGains[index] = gain;
    await _reapply();
  }

  /// 整份应用：开关 + 按下标排列的各频段增益（多余的忽略，缺失的补 0）。
  Future<void> apply({
    required bool enabled,
    required List<double> gains,
  }) async {
    _enabled = enabled;
    _bandGains
      ..clear()
      ..addAll({
        for (var i = 0; i < gains.length; i++) i: gains[i],
      });
    await _reapply();
  }

  /// 按频段中心频率映射应用：宿主的均衡器 UI 通常是固定频段（如 10 段
  /// 31Hz~16kHz），而原生均衡器频段数由设备决定（常见 5 段）。这里把
  /// 宿主各频段增益在对数频率轴上插值到原生频段，避免下标错位导致
  /// 「低频滑杆改的是中频」甚至越界失败。
  ///
  /// 未就绪时缓存入参，load 后自动重放（重放时会重新读取原生频段）。
  Future<void> applyMapped({
    required bool enabled,
    required List<double> gains,
    required List<double> centerFrequencies,
  }) async {
    _enabled = enabled;
    _mappedSourceGains = List<double>.of(gains);
    _mappedSourceFreqs = List<double>.of(centerFrequencies);
    await _refreshNativeBands();
    await _remapAndReapply();
  }

  Future<void> _remapAndReapply() async {
    final gains = _mappedSourceGains;
    final freqs = _mappedSourceFreqs;
    if (gains == null || freqs == null) return;
    final nativeFreqs = _nativeBandFreqs;
    _bandGains.clear();
    if (nativeFreqs == null || nativeFreqs.isEmpty) {
      // 原生频段未知（均衡器未就绪）：按下标直写，与旧行为兼容。
      _bandGains.addAll({
        for (var i = 0; i < gains.length; i++) i: gains[i],
      });
    } else {
      for (var i = 0; i < nativeFreqs.length; i++) {
        _bandGains[i] = _interpolateGain(freqs, gains, nativeFreqs[i]);
      }
    }
    await _reapply();
  }

  /// 对数频率轴插值：目标频率在 [freqs] 相邻两点之间线性插值，
  /// 超出范围时取端点值。
  static double _interpolateGain(
    List<double> freqs,
    List<double> gains,
    double target,
  ) {
    if (freqs.isEmpty) return 0;
    if (target <= freqs.first) return gains.first;
    if (target >= freqs.last) return gains.last;
    final logTarget = log(target);
    for (var i = 1; i < freqs.length; i++) {
      if (target <= freqs[i]) {
        final span = log(freqs[i]) - log(freqs[i - 1]);
        if (span <= 0) return gains[i];
        final t = (logTarget - log(freqs[i - 1])) / span;
        return gains[i - 1] + (gains[i] - gains[i - 1]) * t;
      }
    }
    return gains.last;
  }
}

/// 响度增益门面：整体 dB 增益（如均衡器前级、音量增强），挂载在真实
/// 平台播放器的原生 AndroidLoudnessEnhancer 上。生命周期与
/// [XyAndroidEqualizer] 一致（bind/load 重放）。
class XyAndroidLoudnessEnhancer {
  AudioPlayerPlatform? _platform;
  bool _sourceLoaded = false;
  bool _enabled = false;
  double _targetGain = 0;

  void _bind(AudioPlayerPlatform platform) {
    _platform = platform;
    _sourceLoaded = false;
  }

  Future<void> _onSourceLoaded() async {
    _sourceLoaded = true;
    await _reapply();
  }

  Future<void> _reapply() async {
    final platform = _platform;
    if (platform == null || !_sourceLoaded) return;
    try {
      await platform.audioEffectSetEnabled(AudioEffectSetEnabledRequest(
        type: 'AndroidLoudnessEnhancer',
        enabled: _enabled,
      ));
      await platform.androidLoudnessEnhancerSetTargetGain(
        AndroidLoudnessEnhancerSetTargetGainRequest(targetGain: _targetGain),
      );
    } catch (_) {
      // 原生响度增益暂不可用：保留缓存，待下次 load 完成后重放。
    }
  }

  /// 应用整体增益（dB）。未就绪时缓存，load 后自动重放。
  Future<void> apply(
      {required bool enabled, required double targetGain}) async {
    _enabled = enabled;
    _targetGain = targetGain;
    await _reapply();
  }
}

/// Provides the [init] method to initialise just_audio for background playback.
class JustAudioBackground {
  /// Initialise just_audio for background playback. This should be called from
  /// your app's `main` method. e.g.:
  ///
  /// ```dart
  /// Future<void> main() async {
  ///   await JustAudioBackground.init(
  ///     androidNotificationChannelId: 'com.ryanheise.bg_demo.channel.audio',
  ///     androidNotificationChannelName: 'Audio playback',
  ///     androidNotificationOngoing: true,
  ///   );
  ///   runApp(MyApp());
  /// }
  /// ```
  ///
  /// Each parameter controls a behaviour in audio_service. Consult
  /// audio_service's `AudioServiceConfig` API documentation for more
  /// information.
  static Future<void> init({
    bool androidResumeOnClick = true,
    String? androidNotificationChannelId,
    String androidNotificationChannelName = 'Notifications',
    String? androidNotificationChannelDescription,
    Color? notificationColor,
    String androidNotificationIcon = 'mipmap/ic_launcher',
    bool androidShowNotificationBadge = false,
    bool androidNotificationClickStartsActivity = true,
    bool androidNotificationOngoing = false,
    bool androidStopForegroundOnPause = true,
    int? artDownscaleWidth,
    int? artDownscaleHeight,
    Duration fastForwardInterval = const Duration(seconds: 10),
    Duration rewindInterval = const Duration(seconds: 10),
    bool preloadArtwork = false,
    Map<String, dynamic>? androidBrowsableRootExtras,
  }) async {
    WidgetsFlutterBinding.ensureInitialized();
    await _JustAudioBackgroundPlugin.setup(
      androidResumeOnClick: androidResumeOnClick,
      androidNotificationChannelId: androidNotificationChannelId,
      androidNotificationChannelName: androidNotificationChannelName,
      androidNotificationChannelDescription:
          androidNotificationChannelDescription,
      notificationColor: notificationColor,
      androidNotificationIcon: androidNotificationIcon,
      androidShowNotificationBadge: androidShowNotificationBadge,
      androidNotificationClickStartsActivity:
          androidNotificationClickStartsActivity,
      androidNotificationOngoing: androidNotificationOngoing,
      androidStopForegroundOnPause: androidStopForegroundOnPause,
      artDownscaleWidth: artDownscaleWidth,
      artDownscaleHeight: artDownscaleHeight,
      fastForwardInterval: fastForwardInterval,
      rewindInterval: rewindInterval,
      preloadArtwork: preloadArtwork,
      androidBrowsableRootExtras: androidBrowsableRootExtras,
    );
  }
}

class _JustAudioBackgroundPlugin extends JustAudioPlatform {
  static Future<void> setup({
    bool androidResumeOnClick = true,
    String? androidNotificationChannelId,
    String androidNotificationChannelName = 'Notifications',
    String? androidNotificationChannelDescription,
    Color? notificationColor,
    String androidNotificationIcon = 'mipmap/ic_launcher',
    bool androidShowNotificationBadge = false,
    bool androidNotificationClickStartsActivity = true,
    bool androidNotificationOngoing = false,
    bool androidStopForegroundOnPause = true,
    int? artDownscaleWidth,
    int? artDownscaleHeight,
    Duration fastForwardInterval = const Duration(seconds: 10),
    Duration rewindInterval = const Duration(seconds: 10),
    bool preloadArtwork = false,
    Map<String, dynamic>? androidBrowsableRootExtras,
  }) async {
    _platform = JustAudioPlatform.instance;
    // XY Music 本地补丁：保留包装器引用，供辅助播放器补丁 API
    // （[xyPromoteAuxiliaryToMain] / [xyHasAuxiliaryPlayer]）访问。
    final plugin = _JustAudioBackgroundPlugin();
    _backgroundPlugin = plugin;
    JustAudioPlatform.instance = plugin;
    _audioHandler = await AudioService.init(
      builder: () => SwitchAudioHandler(BaseAudioHandler()),
      config: AudioServiceConfig(
        androidResumeOnClick: androidResumeOnClick,
        androidNotificationChannelId: androidNotificationChannelId,
        androidNotificationChannelName: androidNotificationChannelName,
        androidNotificationChannelDescription:
            androidNotificationChannelDescription,
        notificationColor: notificationColor,
        androidNotificationIcon: androidNotificationIcon,
        androidShowNotificationBadge: androidShowNotificationBadge,
        androidNotificationClickStartsActivity:
            androidNotificationClickStartsActivity,
        androidNotificationOngoing: androidNotificationOngoing,
        androidStopForegroundOnPause: androidStopForegroundOnPause,
        artDownscaleWidth: artDownscaleWidth,
        artDownscaleHeight: artDownscaleHeight,
        fastForwardInterval: fastForwardInterval,
        rewindInterval: rewindInterval,
        preloadArtwork: preloadArtwork,
        androidBrowsableRootExtras: androidBrowsableRootExtras,
      ),
    );
  }

  /// 主播放器槽（同一时刻最多 1 个）。
  _JustAudioPlayer? _player;
  String? _playerId;

  /// XY Music 本地补丁：辅助播放器槽（同一时刻最多 1 个）。
  ///
  /// 曲终交叉淡变要求第二个原生 player 与主播放器同时出声。辅助实例拥有
  /// **独立的 [_PlayerAudioHandler] 与独立事件流**，不挂到
  /// `_audioHandler.inner`、不广播 playbackState/queue/mediaItem、也不向
  /// 媒体会话推 customEvent——它只是宿主私有的「待升格主播放器」，其事件
  /// 仅由宿主自己创建的 AudioPlayer 对象消费。超过「1 主 + 1 辅」上限仍
  /// 抛错，作为实例泄漏的兜底。
  _JustAudioPlayer? _auxPlayer;
  String? _auxPlayerId;

  _JustAudioBackgroundPlugin();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    // 主槽空闲：常规创建（含内存治理 dispose 后的重建）。
    if (_playerId == null) {
      final player = _JustAudioPlayer(initRequest: request);
      _playerId = request.id;
      _player = player;
      return player;
    }
    // 主槽已占用：允许再补一个辅助实例，超出上限仍抛错（泄漏兜底）。
    if (_auxPlayerId != null) {
      throw PlatformException(
        code: "error",
        message: "just_audio_background supports at most one primary and one "
            "auxiliary player instance",
      );
    }
    final aux = _JustAudioPlayer(initRequest: request, auxiliary: true);
    _auxPlayerId = request.id;
    _auxPlayer = aux;
    return aux;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    // 辅助槽：交叉过渡结束、空闲超时或异常路径释放时走到这里，清空槽位
    // 并释放其原生 player（释放后宿主可重新创建，槽位不会残留）。
    if (request.id == _auxPlayerId) {
      _auxPlayerId = null;
      final aux = _auxPlayer;
      _auxPlayer = null;
      await aux?.release();
      return DisposePlayerResponse();
    }
    if (request.id == _playerId) {
      _playerId = null;
      final player = _player;
      _player = null;
      await player?.release();
    }
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    final player = _player;
    final aux = _auxPlayer;
    _player = null;
    _playerId = null;
    _auxPlayer = null;
    _auxPlayerId = null;
    await aux?.release();
    await player?.release();
    return DisposeAllPlayersResponse();
  }

  /// XY Music 本地补丁：把辅助实例热切换为「主播放器」。
  ///
  /// 只做槽位对调与 inner 顶替，**不重新 init、不重新 load**：复用辅助
  /// 实例已解码的原生 player 与播放位置，切换瞬间无音频断裂（旧主此刻已
  /// 被宿主淡到 0 音量，听感上无缝）。升格后宿主会重新安装媒体会话桥接
  /// （见 [xyCurrentPlayerHandler]），通知栏/锁屏状态由新主继续广播。
  ///
  /// 旧主不在本方法里释放：它落入辅助槽，由宿主在切换完成后 dispose
  /// （宿主持有的旧 AudioPlayer 对象仍带旧 id，disposePlayer 命中辅助槽）。
  bool promoteAuxiliaryToPrimary() {
    final aux = _auxPlayer;
    final auxId = _auxPlayerId;
    final main = _player;
    final mainId = _playerId;
    if (aux == null || auxId == null || main == null || mainId == null) {
      return false;
    }
    _player = aux;
    _playerId = auxId;
    _auxPlayer = main;
    _auxPlayerId = mainId;
    aux._becomePrimary();
    _xyCurrentPlayerHandler = aux._handler;
    _audioHandler.inner = aux._handler;
    return true;
  }

  /// XY Music 本地补丁：辅助槽当前是否被占用。
  bool get hasAuxiliaryPlayer => _auxPlayerId != null;

  /// XY Music 本地补丁：强制回收辅助槽（泄漏自愈兜底）。
  ///
  /// 宿主的辅助释放是「先 stop 再 dispose」，两步都可能超时（原生请求挂起、
  /// handler 锁被在途 load 占住）。一旦超时，宿主侧的引用已被清空，插件槽位
  /// 却可能仍记着旧 id：此后每次建辅助实例都会撞「槽被占但无对应对象」，双实
  /// 例过渡永久失效。
  ///
  /// 这里同步清空槽位引用（槽位立刻可用），再异步拆除实例本体；拆除失败也不
  /// 影响槽位可用性——顶多多留一个待回收的原生 player，由下一次释放路径收拾。
  bool forceReleaseAuxiliary() {
    final aux = _auxPlayer;
    final hadSlot = _auxPlayerId != null;
    _auxPlayer = null;
    _auxPlayerId = null;
    if (aux != null) {
      unawaited(() async {
        try {
          await aux.release().timeout(const Duration(seconds: 5));
        } catch (_) {
          // 拆除超时/异常：槽位已清空，实例交由系统回收，不阻塞宿主重建。
        }
      }());
    }
    return hadSlot;
  }
}

/// XY Music 本地补丁：平台包装器实例（用于暴露辅助播放器的补丁 API）。
_JustAudioBackgroundPlugin? _backgroundPlugin;

/// XY Music 本地补丁：把辅助播放器升格为主播放器（槽位对调 + inner 顶替）。
///
/// 返回 false 表示当前不存在可升格的辅助实例（或插件未初始化），调用方应
/// 回退到常规单实例切歌路径。
bool xyPromoteAuxiliaryToMain() {
  final plugin = _backgroundPlugin;
  if (plugin == null) return false;
  return plugin.promoteAuxiliaryToPrimary();
}

/// XY Music 本地补丁：插件当前是否已占用辅助播放器槽位。
bool get xyHasAuxiliaryPlayer => _backgroundPlugin?.hasAuxiliaryPlayer ?? false;

/// XY Music 本地补丁：强制回收插件侧辅助槽（泄漏自愈）。
///
/// 返回 true 表示确实清掉了一个残留槽位。宿主在「槽被占但本端没有辅助对象」
/// 或「释放后槽位仍被占」时调用，避免双实例过渡被一次残留永久废掉。
bool xyForceReleaseAuxiliaryPlayer() =>
    _backgroundPlugin?.forceReleaseAuxiliary() ?? false;

final _PlayerAudioHandler _playerAudioHandler = _PlayerAudioHandler();

class _JustAudioPlayer extends AudioPlayerPlatform {
  final InitRequest initRequest;
  final eventController =
      StreamController<PlaybackEventMessage>.broadcast(sync: true);
  final playerDataController =
      StreamController<PlayerDataMessage>.broadcast(sync: true);

  /// XY Music 本地补丁：本实例是否为「辅助播放器」。
  ///
  /// 辅助实例拥有独立的 [_PlayerAudioHandler]（[_handler]），事件只送进
  /// 自己的 [eventController]（供宿主私有的 AudioPlayer 对象消费），不参与
  /// 全局媒体会话：不设 `_audioHandler.inner`、不广播
  /// playbackState/queue/mediaItem、不向媒体会话推 customEvent，也不绑定
  /// 均衡器/响度门面（门面只跟随主实例，避免辅助实例的原生效果器把主实例
  /// 已绑定的效果器顶掉）。辅助实例被升格为主实例时由
  /// [_becomePrimary] 接管门面与 inner。
  final bool auxiliary;

  /// 本实例独占的平台 handler（主、辅各一份，互不共享状态）。
  late final _PlayerAudioHandler _handler;

  _JustAudioPlayer({required this.initRequest, this.auxiliary = false})
      : super(initRequest.id) {
    _handler =
        auxiliary ? _PlayerAudioHandler(auxiliary: true) : _playerAudioHandler;
    eventController.onCancel = _handler.cancelStreamSubscriptions;
    if (auxiliary) {
      // 辅助实例：只拉起自己的原生 player 与事件流，不进媒体会话。
      _handler._initPlayer(initRequest);
    } else {
      // 记录当前活跃的平台 handler，供宿主桥接在重建后重新包裹（见
      // [xyCurrentPlayerHandler]）。
      _xyCurrentPlayerHandler = _handler;
      _handler._initPlayer(initRequest);
      // XY Music 本地补丁：重建播放器实例时保留宿主已安装的媒体会话
      // 桥接（_MediaSessionBridge 套在 _playerAudioHandler 外层）。若此时
      // 无条件把 inner 换回裸 handler，通知栏切歌/收藏/播放模式按钮会
      // 静默失效，直到宿主下次点播兜底重装。仅当 inner 仍是初始占位
      // BaseAudioHandler 或裸 _PlayerAudioHandler 时才执行常规挂载。
      final currentInner = _audioHandler.inner;
      if (identical(currentInner, _handler) ||
          currentInner.runtimeType == BaseAudioHandler) {
        _audioHandler.inner = _handler;
      }
    }
    // 主实例沿用媒体会话的 customEvent（含宿主桥接转发），辅助实例只听
    // 自己 handler 的 customEvent，绝不给媒体会话添乱。
    final Stream<dynamic> eventSource =
        auxiliary ? _handler.customEvent : _audioHandler.customEvent;
    eventSource.whereType<PlaybackEventMessage>().listen(eventController.add);
    eventSource
        .whereType<_PlayingEvent>()
        .map((event) => event.playing)
        .distinct()
        .listen((playing) {
      playerDataController.add(PlayerDataMessage(playing: playing));
    });
  }

  /// XY Music 本地补丁：辅助实例升格为主实例时的接管动作。
  ///
  /// 只接管「全局唯一」的那些东西：均衡器/响度门面绑定（并按缓存重放当前
  /// 开关与增益）与媒体会话 inner（由 [_JustAudioBackgroundPlugin]
  /// 的 promoteAuxiliaryToPrimary 完成）。事件流与 handler 全程不变，因此
  /// 宿主持有的 AudioPlayer 对象可用性不受影响。
  void _becomePrimary() {
    final platform = _handler._playerCompleter.value;
    if (platform == null) return;
    xyAndroidEqualizer._bind(platform);
    xyLoudnessEnhancer._bind(platform);
    unawaited(xyAndroidEqualizer._onSourceLoaded());
    unawaited(xyLoudnessEnhancer._onSourceLoaded());
  }

  PlaybackState get playbackState => _handler.playbackState.nvalue!;

  Future<void> release() async {
    await _handler.stop();
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      eventController.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream =>
      playerDataController.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) =>
      _handler.customLoad(request);

  // XY Music 本地补丁（分层隔离）：引擎内部的 play/pause 必须直连裸
  // handler [_handler]，绝不能穿过媒体会话桥接
  // （宿主安装的 _MediaSessionBridge）。桥接的 play()/pause() 会回调宿主
  // 的恢复链路，而宿主恢复链路最终又会调 AudioPlayer.play() 回到这里，
  // 形成「引擎调用 → 桥接 → 宿主 → 引擎调用」的无限重入，软件内点播放
  // 会直接卡死/无声。直连后结构上不可能成环：引擎调用走引擎，只有外部
  // 按键（通知栏/锁屏/耳机/车机）才经过桥接。
  @override
  Future<PlayResponse> play(PlayRequest request) async {
    await _handler.play();
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    await _handler.pause();
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) =>
      _handler.customSetVolume(request);

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    await _handler.setSpeed(request.speed);
    return SetSpeedResponse();
  }

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async {
    await _handler.customSetPitch(request);
    return SetPitchResponse();
  }

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
      SetSkipSilenceRequest request) async {
    await _handler.customSetSkipSilence(request);
    return SetSkipSilenceResponse();
  }

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    await _handler
        .setRepeatMode(AudioServiceRepeatMode.values[request.loopMode.index]);
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
      SetShuffleModeRequest request) async {
    await _handler.setShuffleMode(
        AudioServiceShuffleMode.values[request.shuffleMode.index]);
    return SetShuffleModeResponse();
  }

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) =>
      _handler.customSetShuffleOrder(request);

  @override
  Future<SetWebCrossOriginResponse> setWebCrossOrigin(
      SetWebCrossOriginRequest request) async {
    _handler.customSetWebCrossOrigin(request);
    return SetWebCrossOriginResponse();
  }

  @override
  Future<SetWebSinkIdResponse> setWebSinkId(SetWebSinkIdRequest request) {
    _handler.customSetWebSinkId(request);
    throw SetWebSinkIdResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) =>
      _handler.customPlayerSeek(request);

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
          ConcatenatingInsertAllRequest request) =>
      _handler.customConcatenatingInsertAll(request);

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
          ConcatenatingRemoveRangeRequest request) =>
      _handler.customConcatenatingRemoveRange(request);

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
          ConcatenatingMoveRequest request) =>
      _handler.customConcatenatingMove(request);

  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest request) =>
      _handler.customSetAndroidAudioAttributes(request);

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) =>
          _handler.customSetAutomaticallyWaitsToMinimizeStalling(request);

  @override
  Future<AndroidEqualizerBandSetGainResponse> androidEqualizerBandSetGain(
          AndroidEqualizerBandSetGainRequest request) =>
      _handler.customAndroidEqualizerBandSetGain(request);

  @override
  Future<AndroidEqualizerGetParametersResponse> androidEqualizerGetParameters(
          AndroidEqualizerGetParametersRequest request) =>
      _handler.customAndroidEqualizerGetParameters(request);

  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      androidLoudnessEnhancerSetTargetGain(
              AndroidLoudnessEnhancerSetTargetGainRequest request) =>
          _handler.customAndroidLoudnessEnhancerSetTargetGain(request);

  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(
          AudioEffectSetEnabledRequest request) =>
      _handler.customAudioEffectSetEnabled(request);

  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) =>
      _handler.customSetAllowsExternalPlayback(request);

  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) =>
          _handler.customSetCanUseNetworkResourcesForLiveStreamingWhilePaused(
              request);

  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) =>
      _handler.customSetPreferredPeakBitRate(request);
}

class _PlayerAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  _PlayerAudioHandler({this.auxiliary = false});

  /// XY Music 本地补丁：本 handler 是否属于辅助播放器实例。
  ///
  /// 辅助 handler 不绑定均衡器/响度门面，也不在 load 后触发门面重放——
  /// 否则辅助实例一 load 就会把门面绑到自己的原生 player 上，主实例正在
  /// 生效的音效被顶掉（门面只跟随主实例）。
  final bool auxiliary;

  /// 当前原生播放器（尚未初始化或已释放时为 null）。
  AudioPlayerPlatform? get platformOrNull => _playerCompleter.value;

  final _lock = Lock();
  var _playerCompleter = _ValueCompleter<AudioPlayerPlatform>();
  PlaybackEventMessage _justAudioEvent = PlaybackEventMessage(
    processingState: ProcessingStateMessage.idle,
    updateTime: DateTime.now(),
    updatePosition: Duration.zero,
    bufferedPosition: Duration.zero,
    duration: null,
    icyMetadata: null,
    currentIndex: null,
    androidAudioSessionId: null,
  );
  AudioSourceMessage? _source;
  bool _playing = false;
  double _speed = 1.0;
  _Seeker? _seeker;
  AudioServiceRepeatMode _repeatMode = AudioServiceRepeatMode.none;
  AudioServiceShuffleMode _shuffleMode = AudioServiceShuffleMode.none;
  List<int> _shuffleIndices = [];
  List<int> _shuffleIndicesInv = [];
  List<int> _effectiveIndices = [];
  List<int> _effectiveIndicesInv = [];

  Future<AudioPlayerPlatform> get _player => _playerCompleter.future;
  int? index;
  MediaItem? get currentMediaItem =>
      index != null && index! >= 0 && index! < currentQueue.length
          ? currentQueue[index!]
          : null;

  List<MediaItem> get currentQueue => queue.value;
  StreamSubscription<TrackInfo>? _trackInfoSubscription;

  Future<void> _initPlayer(InitRequest initRequest) =>
      _lock.synchronized(() async {
        // XY Music 本地补丁：外层播放器不能经管线挂 AndroidEqualizer——
        // 其激活请求发生在首次 load 之前，而 Java 侧均衡器要等 ExoPlayer
        // attach 到 audio session（首次 load/prepare）才创建，提前取参
        // getNumberOfBands 空指针会中断 setPlatform，播放链路卡死。
        //
        // 修复方式：在真实平台播放器初始化时注入原生均衡器，但必须提供
        // 非空的默认 parameters，避免 just_audio 在 setPlatform 阶段主动
        // 调用 getNumberOfBands / getBandLevelRange 等方法读取参数。
        // 首次 load 完成后 audio session 建立，再由 xyAndroidEqualizer
        // 门面按需读写真实参数。
        //
        // 默认参数用 5 频段常见值占位（±15dB 范围），仅用于避免空指针，
        // 真实设备参数由 readInfo() 首次 load 后刷新。
        final defaultBands = [
          AndroidEqualizerBandMessage(
            index: 0,
            lowerFrequency: 30,
            upperFrequency: 120,
            centerFrequency: 60,
            gain: 0,
          ),
          AndroidEqualizerBandMessage(
            index: 1,
            lowerFrequency: 120,
            upperFrequency: 460,
            centerFrequency: 230,
            gain: 0,
          ),
          AndroidEqualizerBandMessage(
            index: 2,
            lowerFrequency: 460,
            upperFrequency: 1800,
            centerFrequency: 910,
            gain: 0,
          ),
          AndroidEqualizerBandMessage(
            index: 3,
            lowerFrequency: 1800,
            upperFrequency: 7200,
            centerFrequency: 3600,
            gain: 0,
          ),
          AndroidEqualizerBandMessage(
            index: 4,
            lowerFrequency: 7200,
            upperFrequency: 20000,
            centerFrequency: 14000,
            gain: 0,
          ),
        ];
        final defaultParams = AndroidEqualizerParametersMessage(
          minDecibels: -15,
          maxDecibels: 15,
          bands: defaultBands,
        );
        // 设备能力探测：音频 HAL 不提供对应效果时（见
        // [xyAndroidEqualizerSupported]）不注入，否则原生构造 AudioEffect
        // 会抛未捕获异常直接杀死进程。
        final injectedAudioEffects = <AudioEffectMessage>[
          ...initRequest.androidAudioEffects.where((effect) =>
              effect is! AndroidEqualizerMessage &&
              effect is! AndroidLoudnessEnhancerMessage),
        ];
        if (xyAndroidEqualizerSupported) {
          injectedAudioEffects.add(
            AndroidEqualizerMessage(enabled: false, parameters: defaultParams),
          );
        }
        if (xyAndroidLoudnessEnhancerSupported) {
          // 响度增益（整体 dB）与均衡器同机制注入：默认停用 + 占位
          // 参数，宿主经 xyLoudnessEnhancer 门面在 load 后按需启用。
          injectedAudioEffects.add(
            AndroidLoudnessEnhancerMessage(enabled: false, targetGain: 0),
          );
        }
        final realInit = InitRequest(
          id: initRequest.id,
          audioLoadConfiguration: initRequest.audioLoadConfiguration,
          androidAudioEffects: injectedAudioEffects,
          darwinAudioEffects: initRequest.darwinAudioEffects,
          androidAudioOffloadPreferences:
              initRequest.androidAudioOffloadPreferences,
          androidOffloadSchedulingEnabled:
              initRequest.androidOffloadSchedulingEnabled,
          useLazyPreparation: initRequest.useLazyPreparation,
        );
        final player = await _platform.init(realInit);
        // XY Music 本地补丁：门面只跟随主实例。辅助实例绑上去会把门面从
        // 主实例的原生 player 上摘走，主实例正在生效的音效随之失效。
        if (!auxiliary) {
          xyAndroidEqualizer._bind(player);
          xyLoudnessEnhancer._bind(player);
        }
        _playerCompleter.complete(player);
        final playbackEventMessageStream = player.playbackEventMessageStream;
        _trackInfoSubscription = playbackEventMessageStream
            .map((event) {
              index = event.currentIndex ?? _justAudioEvent.currentIndex;
              _justAudioEvent = event;
              customEvent.add(event);
              _broadcastState();
              return event;
            })
            .map((event) => TrackInfo(event.currentIndex, event.duration))
            .distinct()
            .debounceTime(const Duration(milliseconds: 100))
            .map((track) {
              // Platform may send us a null duration on dispose, which we should
              // ignore.
              final currentMediaItem = this.currentMediaItem;
              if (currentMediaItem != null) {
                if (track.duration == null &&
                    currentMediaItem.duration != null) {
                  return TrackInfo(track.index, currentMediaItem.duration);
                }
              }
              return track;
            })
            .distinct()
            .listen((track) {
              if (currentMediaItem != null && index != null) {
                if (track.duration != currentMediaItem!.duration &&
                    (index! < queue.nvalue!.length && track.duration != null)) {
                  currentQueue[index!] =
                      currentQueue[index!].copyWith(duration: track.duration);
                  queue.add(currentQueue);
                }
                mediaItem.add(currentMediaItem!);
              }
            }, onError: (Object e, [StackTrace? st]) {});
      });

  Future<void> cancelStreamSubscriptions() async {
    final trackInfoSubscription = _trackInfoSubscription;
    if (trackInfoSubscription != null) {
      _trackInfoSubscription = null;
      await trackInfoSubscription.cancel();
    }
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    this.queue.add(queue);
    if (mediaItem.nvalue == null &&
        index != null &&
        index! >= 0 &&
        index! < queue.length) {
      mediaItem.add(queue[index!]);
    }
  }

  Future<LoadResponse> customLoad(LoadRequest request) async {
    _source = request.audioSourceMessage;
    _updateShuffleIndices();
    _updateQueue();
    final response = await (await _player).load(LoadRequest(
      audioSourceMessage: _source!,
      initialPosition: request.initialPosition,
      initialIndex: request.initialIndex,
    ));
    // XY Music 本地补丁：load 完成（audio session attach、原生均衡器就绪）
    // 后重放门面缓存的开关与增益——audio session 变化会重建原生均衡器
    // 并把增益复位为 0。异步执行不阻塞 load 返回。辅助实例不参与（门面只
    // 跟随主实例）。
    if (!auxiliary) {
      unawaited(xyAndroidEqualizer._onSourceLoaded());
      unawaited(xyLoudnessEnhancer._onSourceLoaded());
    }
    return LoadResponse(duration: response.duration);
  }

  Future<SetVolumeResponse> customSetVolume(SetVolumeRequest request) async =>
      await (await _player).setVolume(request);

  Future<SetSpeedResponse> customSetSpeed(SetSpeedRequest request) async =>
      await (await _player).setSpeed(request);

  Future<SetPitchResponse> customSetPitch(SetPitchRequest request) async =>
      await (await _player).setPitch(request);

  Future<SetSkipSilenceResponse> customSetSkipSilence(
          SetSkipSilenceRequest request) async =>
      await (await _player).setSkipSilence(request);

  Future<SeekResponse> customPlayerSeek(SeekRequest request) async =>
      await (await _player).seek(request);

  Future<SetShuffleOrderResponse> customSetShuffleOrder(
      SetShuffleOrderRequest request) async {
    _source = request.audioSourceMessage;
    _updateShuffleIndices();
    _broadcastStateIfActive();
    return await (await _player).setShuffleOrder(SetShuffleOrderRequest(
      audioSourceMessage: _source!,
    ));
  }

  Future<SetWebCrossOriginResponse> customSetWebCrossOrigin(
      SetWebCrossOriginRequest request) async {
    return await (await _player).setWebCrossOrigin(request);
  }

  Future<SetWebSinkIdResponse> customSetWebSinkId(
      SetWebSinkIdRequest request) async {
    return await (await _player).setWebSinkId(request);
  }

  Future<ConcatenatingInsertAllResponse> customConcatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    final cat = _source!.findCat(request.id)!;
    cat.children.insertAll(request.index, request.children);
    cat.shuffleOrder
        .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
    _updateShuffleIndices();
    _broadcastStateIfActive();
    _updateQueue();
    return await (await _player).concatenatingInsertAll(request);
  }

  Future<ConcatenatingRemoveRangeResponse> customConcatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    final cat = _source!.findCat(request.id)!;
    cat.children.removeRange(request.startIndex, request.endIndex);
    cat.shuffleOrder
        .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
    _updateShuffleIndices();
    _broadcastStateIfActive();
    _updateQueue();
    return await (await _player).concatenatingRemoveRange(request);
  }

  Future<ConcatenatingMoveResponse> customConcatenatingMove(
      ConcatenatingMoveRequest request) async {
    final cat = _source!.findCat(request.id)!;
    cat.children
        .insert(request.newIndex, cat.children.removeAt(request.currentIndex));
    cat.shuffleOrder
        .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
    _updateShuffleIndices();
    _broadcastStateIfActive();
    _updateQueue();
    return await (await _player).concatenatingMove(request);
  }

  Future<SetAndroidAudioAttributesResponse> customSetAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest request) async =>
      await (await _player).setAndroidAudioAttributes(request);

  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      customSetAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) async =>
          await (await _player)
              .setAutomaticallyWaitsToMinimizeStalling(request);

  Future<AndroidEqualizerBandSetGainResponse> customAndroidEqualizerBandSetGain(
          AndroidEqualizerBandSetGainRequest request) async =>
      await (await _player).androidEqualizerBandSetGain(request);

  Future<AndroidEqualizerGetParametersResponse>
      customAndroidEqualizerGetParameters(
              AndroidEqualizerGetParametersRequest request) async =>
          await (await _player).androidEqualizerGetParameters(request);

  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      customAndroidLoudnessEnhancerSetTargetGain(
              AndroidLoudnessEnhancerSetTargetGainRequest request) async =>
          await (await _player).androidLoudnessEnhancerSetTargetGain(request);

  Future<AudioEffectSetEnabledResponse> customAudioEffectSetEnabled(
          AudioEffectSetEnabledRequest request) async =>
      await (await _player).audioEffectSetEnabled(request);

  Future<SetAllowsExternalPlaybackResponse> customSetAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) async =>
      await (await _player).setAllowsExternalPlayback(request);

  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      customSetCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) async =>
          await (await _player)
              .setCanUseNetworkResourcesForLiveStreamingWhilePaused(request);

  Future<SetPreferredPeakBitRateResponse> customSetPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) async =>
      await (await _player).setPreferredPeakBitRate(request);

  void _updateQueue() {
    assert(sequence.every((source) => source.tag is MediaItem),
        'Error : When using just_audio_background, you should always set a MediaItem tag on every AudioSource. See AudioSource.uri documentation for more information.');
    queue.add(sequence.map((source) => source.tag as MediaItem).toList());
  }

  void _updateShuffleIndices() {
    _shuffleIndices = _source?.shuffleIndices ?? [];
    _effectiveIndices = _shuffleMode != AudioServiceShuffleMode.none
        ? _shuffleIndices
        : List.generate(sequence.length, (i) => i);
    _shuffleIndicesInv = List.filled(_effectiveIndices.length, 0);
    for (var i = 0; i < _effectiveIndices.length; i++) {
      _shuffleIndicesInv[_effectiveIndices[i]] = i;
    }
    _effectiveIndicesInv = _shuffleMode != AudioServiceShuffleMode.none
        ? _shuffleIndicesInv
        : List.generate(sequence.length, (i) => i);
  }

  List<IndexedAudioSourceMessage> get sequence => _source?.sequence ?? [];
  List<int> get shuffleIndices => _shuffleIndices;
  List<int> get effectiveIndices => _effectiveIndices;
  List<int> get shuffleIndicesInv => _shuffleIndicesInv;
  List<int> get effectiveIndicesInv => _effectiveIndicesInv;
  int? get nextIndex => getRelativeIndex(1);
  int? get previousIndex => getRelativeIndex(-1);
  bool get hasNext => nextIndex != null;
  bool get hasPrevious => previousIndex != null;

  int? getRelativeIndex(int offset) {
    if (currentQueue.isEmpty || index == null) return null;
    if (_repeatMode == AudioServiceRepeatMode.one) return index;
    if (effectiveIndices.isEmpty) return null;
    if (index! >= effectiveIndicesInv.length) return null;
    final invPos = effectiveIndicesInv[index!];
    var newInvPos = invPos + offset;
    if (newInvPos >= effectiveIndices.length || newInvPos < 0) {
      if (_repeatMode == AudioServiceRepeatMode.all) {
        newInvPos %= effectiveIndices.length;
      } else {
        return null;
      }
    }
    final result = effectiveIndices[newInvPos];
    return result;
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    (await _player).seek(SeekRequest(position: Duration.zero, index: index));
  }

  @override
  Future<void> skipToNext() async {
    if (hasNext) {
      await skipToQueueItem(nextIndex!);
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (hasPrevious) {
      await skipToQueueItem(previousIndex!);
    }
  }

  @override
  Future<void> play() async {
    if (_justAudioEvent.processingState == ProcessingStateMessage.completed) {
      await skipToQueueItem(0);
    }
    if (!_playing) {
      _updatePosition();
      customEvent.add(_PlayingEvent(_playing = true));
      _broadcastState();
      // XY Music 本地补丁（不可静默挂起）：平台播放器已释放时
      // `_playerCompleter` 会被 stop()/dispose 重置为未完成，`await
      // (await _player)` 将永不落定——Future 无声挂起，既不报错也不出声，
      // 而上面已经把 `_playing=true` 广播出去，通知栏/UI 反而显示"正在
      // 播放"。这类调用一定发生在实例重建/释放之后，没有任何可以等待的
      // 对象，就地回滚为暂停态把决定权交回调用方（宿主会重走完整音源
      // 加载链），绝不把播放指令挂在空 completer 上。
      final platform = _playerCompleter.value;
      if (platform == null) {
        customEvent.add(_PlayingEvent(_playing = false));
        _broadcastState();
        return;
      }
      await platform.play(PlayRequest());
    }
  }

  @override
  Future<void> pause() async {
    _updatePosition();
    customEvent.add(_PlayingEvent(_playing = false));
    _broadcastState();
    // 同上：平台播放器不存在时暂停已是既成事实，不做空等待。
    final platform = _playerCompleter.value;
    if (platform == null) return;
    await platform.pause(PauseRequest());
  }

  void _updatePosition() {
    _justAudioEvent = _justAudioEvent.copyWith(
      updatePosition: currentPosition,
      updateTime: DateTime.now(),
    );
  }

  @override
  Future<void> seek(Duration position) async =>
      await (await _player).seek(SeekRequest(position: position));

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    await (await _player).setSpeed(SetSpeedRequest(speed: speed));
  }

  @override
  Future<void> fastForward() =>
      _seekRelative(AudioService.config.fastForwardInterval);

  @override
  Future<void> rewind() => _seekRelative(-AudioService.config.rewindInterval);

  @override
  Future<void> seekForward(bool begin) async => _seekContinuously(begin, 1);

  @override
  Future<void> seekBackward(bool begin) async => _seekContinuously(begin, -1);

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _repeatMode = repeatMode;
    _broadcastStateIfActive();
    (await _player).setLoopMode(SetLoopModeRequest(
        loopMode: LoopModeMessage
            .values[min(LoopModeMessage.values.length - 1, repeatMode.index)]));
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    _shuffleMode = shuffleMode;
    _updateShuffleIndices();
    _broadcastStateIfActive();
    (await _player).setShuffleMode(SetShuffleModeRequest(
        shuffleMode: ShuffleModeMessage.values[
            min(ShuffleModeMessage.values.length - 1, shuffleMode.index)]));
  }

  @override
  Future<void> stop() => _lock.synchronized(() async {
        final player = _playerCompleter.value;
        if (player == null) return;
        _updatePosition();
        customEvent.add(_PlayingEvent(_playing = false));
        _justAudioEvent = _justAudioEvent.copyWith(
          processingState: ProcessingStateMessage.idle,
        );
        _broadcastState();
        _playerCompleter = _ValueCompleter<AudioPlayerPlatform>();
        await _platform.disposePlayer(DisposePlayerRequest(id: player.id));
      });

  Duration get currentPosition {
    if (_playing &&
        _justAudioEvent.processingState == ProcessingStateMessage.ready) {
      return Duration(
          milliseconds: (_justAudioEvent.updatePosition.inMilliseconds +
                  ((DateTime.now().millisecondsSinceEpoch -
                          _justAudioEvent.updateTime.millisecondsSinceEpoch) *
                      _speed))
              .toInt());
    } else {
      return _justAudioEvent.updatePosition;
    }
  }

  /// Jumps away from the current position by [offset].
  Future<void> _seekRelative(Duration offset) async {
    var newPosition = currentPosition + offset;
    // Make sure we don't jump out of bounds.
    if (newPosition < Duration.zero) newPosition = Duration.zero;
    if (newPosition > currentMediaItem!.duration!) {
      newPosition = currentMediaItem!.duration!;
    }
    // Perform the jump via a seek.
    await (await _player).seek(SeekRequest(position: newPosition));
  }

  /// Begins or stops a continuous seek in [direction]. After it begins it will
  /// continue seeking forward or backward by 10 seconds within the audio, at
  /// intervals of 1 second in app time.
  void _seekContinuously(bool begin, int direction) {
    _seeker?.stop();
    if (begin) {
      _seeker = _Seeker(this, Duration(seconds: 10 * direction),
          const Duration(seconds: 1), currentMediaItem!.duration!)
        ..start();
    }
  }

  void _broadcastStateIfActive() {
    if (_justAudioEvent.processingState != ProcessingStateMessage.idle) {
      _broadcastState();
    }
  }

  /// Broadcasts the current state to all clients.
  void _broadcastState() {
    final controls = [
      if (hasPrevious) MediaControl.skipToPrevious,
      if (_playing) MediaControl.pause else MediaControl.play,
      if (hasNext) MediaControl.skipToNext,
    ];
    // XY Music 本地补丁：通知栏不再放停止/桌面歌词等按钮。系统媒体
    // 通知由宿主 _MediaSessionBridge 完全重建控件列表（收藏/上一首/
    // 播放暂停/下一首/播放模式五键布局）；未装桥接时原生层也会强制
    // 置位切歌 action bits（AudioService.java），保证 Android 13+
    // 系统媒体卡片仍显示上一首/下一首。
    playbackState.add(playbackState.nvalue!.copyWith(
      controls: controls,
      systemActions: {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: List.generate(
        controls.length,
        (i) => i,
      ),
      processingState: _justAudioEvent.errorCode != null
          ? AudioProcessingState.error
          : const {
                ProcessingStateMessage.idle: AudioProcessingState.idle,
                ProcessingStateMessage.loading: AudioProcessingState.loading,
                ProcessingStateMessage.buffering:
                    AudioProcessingState.buffering,
                ProcessingStateMessage.ready: AudioProcessingState.ready,
                ProcessingStateMessage.completed:
                    AudioProcessingState.completed,
              }[_justAudioEvent.processingState] ??
              AudioProcessingState.idle,
      playing: _playing &&
          !{ProcessingStateMessage.idle, ProcessingStateMessage.completed}
              .contains(_justAudioEvent.processingState),
      updatePosition: currentPosition,
      bufferedPosition: _justAudioEvent.bufferedPosition,
      speed: _speed,
      queueIndex: _justAudioEvent.currentIndex,
      errorCode: _justAudioEvent.errorCode,
      errorMessage: _justAudioEvent.errorMessage,
    ));
  }
}

class _Seeker {
  final _PlayerAudioHandler handler;
  final Duration positionInterval;
  final Duration stepInterval;
  final Duration duration;
  bool _running = false;

  _Seeker(
    this.handler,
    this.positionInterval,
    this.stepInterval,
    this.duration,
  );

  Future<void> start() async {
    _running = true;
    while (_running) {
      Duration newPosition = handler.currentPosition + positionInterval;
      if (newPosition < Duration.zero) newPosition = Duration.zero;
      if (newPosition > duration) newPosition = duration;
      handler.seek(newPosition);
      await Future<dynamic>.delayed(stepInterval);
    }
  }

  void stop() {
    _running = false;
  }
}

extension _PlaybackEventMessageExtension on PlaybackEventMessage {
  PlaybackEventMessage copyWith({
    ProcessingStateMessage? processingState,
    DateTime? updateTime,
    Duration? updatePosition,
    Duration? bufferedPosition,
    Duration? duration,
    IcyMetadataMessage? icyMetadata,
    int? currentIndex,
    int? androidAudioSessionId,
  }) =>
      PlaybackEventMessage(
        processingState: processingState ?? this.processingState,
        updateTime: updateTime ?? this.updateTime,
        updatePosition: updatePosition ?? this.updatePosition,
        bufferedPosition: bufferedPosition ?? this.bufferedPosition,
        duration: duration ?? this.duration,
        icyMetadata: icyMetadata ?? this.icyMetadata,
        currentIndex: currentIndex ?? this.currentIndex,
        androidAudioSessionId:
            androidAudioSessionId ?? this.androidAudioSessionId,
      );
}

extension AudioSourceExtension on AudioSourceMessage {
  ConcatenatingAudioSourceMessage? findCat(String id) {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      if (self.id == id) return self;
      return self.children
          .map((child) => child.findCat(id))
          .firstWhere((cat) => cat != null, orElse: () => null);
    } else if (self is LoopingAudioSourceMessage) {
      return self.child.findCat(id);
    } else {
      return null;
    }
  }

  List<IndexedAudioSourceMessage> get sequence {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      return self.children.expand((child) => child.sequence).toList();
    } else if (self is LoopingAudioSourceMessage) {
      return List.generate(self.count, (i) => self.child.sequence)
          .expand((sequence) => sequence)
          .toList();
    } else {
      return [self as IndexedAudioSourceMessage];
    }
  }

  List<int> get shuffleIndices {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      var offset = 0;
      final childIndicesList = <List<int>>[];
      for (final child in self.children) {
        final childIndices =
            child.shuffleIndices.map((i) => i + offset).toList();
        childIndicesList.add(childIndices);
        offset += childIndices.length;
      }
      final indices = <int>[];
      for (final index in self.shuffleOrder) {
        indices.addAll(childIndicesList[index]);
      }
      return indices;
    } else if (self is LoopingAudioSourceMessage) {
      // TODO: This should combine indices of the children, like ConcatenatingAudioSource.
      // Also should be fixed in the plugin frontend.
      return List.generate(self.count, (i) => i);
    } else {
      return [0];
    }
  }
}

@immutable
class TrackInfo {
  final int? index;
  final Duration? duration;

  const TrackInfo(this.index, this.duration);

  @override
  bool operator ==(Object other) =>
      other is TrackInfo && index == other.index && duration == other.duration;

  @override
  int get hashCode => Object.hash(index, duration);

  @override
  String toString() => '($index, $duration)';
}

/// Backwards compatible extensions on rxdart's ValueStream
extension _ValueStreamExtension<T> on ValueStream<T> {
  /// Backwards compatible version of valueOrNull.
  T? get nvalue => hasValue ? value : null;
}

class _PlayingEvent {
  final bool playing;

  const _PlayingEvent(this.playing);
}

class _ValueCompleter<T> {
  final _completer = Completer<T>();
  T? value;

  void complete(T value) {
    this.value = value;
    _completer.complete(value);
  }

  Future<T> get future => _completer.future;
}
