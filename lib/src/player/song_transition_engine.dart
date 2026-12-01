import 'dart:math' as math;

import '../core/settings.dart';
import 'song_transition.dart';

/// 歌曲过渡所处的阶段。
///
/// 单实例（just_audio + just_audio_background 只允许一个 AudioPlayer）下没有
/// 第二路可以出声，所以过渡只能是「旧曲淡出 → 常规曲终切歌 → 新曲淡入」三段，
/// 每一段都必须能在任何异常里立刻把增益还给引擎，否则就会留下「进度条在走、
/// 却没有声音」的静音残留。
enum SongTransitionPhase {
  /// 未在过渡：增益必须为满值。
  idle,

  /// 曲尾淡出：增益沿感知均匀的平方曲线压到 0（见
  /// [songTransitionFadeOutGain]）。
  tailFadeOut,

  /// 已淡到静音，等常规曲终切歌把新曲送上来。
  awaitingSwitch,

  /// 新曲已出声：增益沿正弦分支从 0 推回满值。
  headFadeIn,
}

/// 一次过渡判定的输入快照。
///
/// 由播放器侧每帧组装，状态机本身不读任何全局状态、不起定时器、不做 IO，
/// 因此阶段迁移可以被单测穷举。
class SongTransitionInput {
  const SongTransitionInput({
    required this.enabled,
    required this.smart,
    required this.configuredSeconds,
    required this.path,
    required this.position,
    required this.duration,
    required this.playing,
    required this.loading,
    required this.paused,
    required this.skipTailSeconds,
    required this.hasNext,
    required this.mutedClock,
    required this.nowMs,
    this.crossfadeWithAux = false,
  });

  /// 用户是否开启了过渡。
  final bool enabled;

  /// 智能过渡（按曲长自适应）还是固定时长。
  final bool smart;

  /// 设置里的固定过渡秒数。
  final double configuredSeconds;

  /// 当前曲目路径（用来识别「曲目已换」）。
  final String path;

  /// 当前播放位置（秒）。
  final double position;

  /// 当前曲目时长（秒）。
  final double duration;

  /// 引擎是否处于播放态。
  final bool playing;

  /// 是否在起播加载中（音源解析 / 缓冲）。
  final bool loading;

  /// 用户是否手动暂停。
  final bool paused;

  /// 「跳过尾部」秒数：有效曲终点要提前这么多。
  final double skipTailSeconds;

  /// 是否存在可过渡的下一曲（队列 ≥2 且非单曲循环）。
  final bool hasNext;

  /// 主播放器是否只是静音时钟（DSP 音效接管或视频桥接期间）。
  ///
  /// 这时出声的不是主播放器，压它的增益既听不出淡出，又会留下「增益被压低
  /// 但没人接管」的残留，因此一律不启动过渡。
  final bool mutedClock;

  /// 单调时钟（毫秒），仅用于判超时。
  final int nowMs;

  /// 是否有辅助实例正在同一个曲尾窗口内出声（双实例交叉过渡）。
  ///
  /// 影响曲尾阶段用哪条曲线：
  /// - true：两路同时出声，用等功率曲线 [songTransitionGainsAt] 的 outgoing
  ///   分支，与辅助路 incoming 共用同一 progress，能量和恒为 1——这才是真正
  ///   的交叉淡入，重叠段两首都听得见；
  /// - false（单实例回退）：只有主路出声，仍用感知均匀的平方曲线
  ///   [songTransitionFadeOutGain]，否则等功率曲线前半段几乎不降，听感等于
  ///   没有过渡。
  final bool crossfadeWithAux;
}

/// 一次过渡判定的输出。
class SongTransitionOutput {
  const SongTransitionOutput({
    required this.gain,
    required this.writeVolume,
    required this.phase,
    this.notice,
  });

  /// 目标增益（1.0 满增益 / 0.0 静音）。
  final double gain;

  /// 是否需要把增益下发到引擎。
  final bool writeVolume;

  /// 判定后的阶段。
  final SongTransitionPhase phase;

  /// 需要写进播放链路日志的事件（无事件为 null）。
  final String? notice;
}

/// 单实例「曲尾淡出 + 起播淡入」状态机。
///
/// 设计取自 CurrentMusicX 的 `PlaybackTransitions.tick` 思路，并针对单实例约束
/// 做了改写——它那里有两台 ExoPlayer 可以同时出声，这里只有一台，所以：
///
/// 1. **进度按播放位置增量推进，不按墙钟**。位置不动（缓冲、卡顿、解析慢）时
///    淡化也停住，不会「没人听得到却已经把淡入走完」；位置回跳或跳变超过
///    [maxPositionJumpSeconds] 一律视为 seek/切歌，直接放弃过渡。
/// 2. **不接管起播链路**。状态机里没有音源解析、没有预热、没有第二个播放器，
///    下一曲仍然只在常规曲终切歌时解析一次，因此过渡不可能拖慢起播。
/// 3. **异常一律回满增益**。淡出后等切歌超时、淡入等出声超时、淡出总时长
///    超时、阶段与增益不自洽，全部立刻把增益还给引擎：宁可没有过渡，也不能
///    留下静音。
class SongTransitionEngine {
  SongTransitionPhase _phase = SongTransitionPhase.idle;
  double _gain = 1;
  String? _path;
  double _fadeFrom = 1;
  double _fadeSecs = 0;
  double _fadeInSecs = maxHeadFadeInSeconds;
  double _elapsedSecs = 0;
  double _lastPosition = 0;

  /// 曲尾淡出进度（0→1）。辅助路的淡入进度直接取它（见 [crossfadeProgress]），
  /// 两路共用同一个时间窗，不再各算各的。
  double _progress = 0;

  /// 连续「位置不动」的帧数：判定位置是否停更，决定是否切到墙钟兜底。
  int _stillFrames = 0;
  bool _awaitFirstPosition = false;
  int _phaseStartMs = 0;

  /// 下一次要上报淡出进度的阈值（0.25 起、每 25% 一条）。
  ///
  /// 复测时最怕「日志说淡出开始了，但听不出来——到底是没下发还是曲线太缓」，
  /// 所以每档把当前增益打进播放链路日志，两条日志一比就能确证增益真的在降。
  double _reportAt = 0.25;

  /// 淡入上限（秒）：起播淡入过长会被当成「起播慢」。
  static const double maxHeadFadeInSeconds = 1.2;

  /// 允许的最大位置跳变（秒）：超过即视为 seek/切歌，放弃过渡。
  static const double maxPositionJumpSeconds = 1.5;

  /// 淡出必须给曲终切歌留出的余量（秒）。
  static const double tailGuardSeconds = 0.15;

  /// 曲长下限（秒）：太短的曲子淡完就没了，不做过渡。
  static const double minDurationSeconds = 6;

  /// 淡出完成后等常规曲终切歌的上限（毫秒）。
  static const int awaitSwitchLimitMs = 5000;

  /// 淡入起点后等音频真正推进的上限（毫秒）。超过仍未出声说明切歌链路
  /// 出了别的状况，把增益还回去，交给上层报错/自愈。
  ///
  /// 线上日志里出现过「淡出完成后 12s 才复位」的样本（切歌链路整段卡住），
  /// 12s 静音比「没有过渡」难听得太多，收敛到 6s：正常解析/缓冲都在 4s 内。
  static const int headFadeInResolveLimitMs = 6000;

  /// 当前增益。
  double get gain => _gain;

  /// 当前阶段。
  SongTransitionPhase get phase => _phase;

  /// 交叉窗口进度（0→1）：曲尾淡出阶段返回主路淡出进度，等切歌阶段为 1，
  /// 其余阶段返回 null（不在交叉窗口内，调用方回退到自己的兜底计时）。
  ///
  /// 双实例交叉的全部要害就在这里：主路 outgoing 与辅助路 incoming 必须取
  /// 同一条 progress，两路才是「同一时间窗内的交叉」；各自按墙钟计时的话，
  /// 主路已经 -25dB 辅助才开始爬坡，重叠段根本听不见。
  double? get crossfadeProgress {
    switch (_phase) {
      case SongTransitionPhase.tailFadeOut:
        return _progress;
      case SongTransitionPhase.awaitingSwitch:
        // 主路已到静音，交叉窗口走完：辅助路直接满增益升格。
        return 1.0;
      case SongTransitionPhase.idle:
      case SongTransitionPhase.headFadeIn:
        return null;
    }
  }

  /// 是否处于「增益被压低、下一首起播要接淡入」的语义里。
  ///
  /// 切歌路径据此决定「保留低增益继续淡入」还是「复位回满音量」。
  bool get keepGainForNextTrack =>
      _phase != SongTransitionPhase.idle && _gain < 0.999;

  /// 是否正在过渡（淡出 / 等切歌 / 淡入任一阶段）。
  bool get active => _phase != SongTransitionPhase.idle;

  /// 过渡淡化时长（秒）：固定档位，或智能过渡按曲长自适应。
  double fadeOutSeconds(SongTransitionInput input) {
    final base = input.configuredSeconds
        .clamp(kSongTransitionMinSeconds, kSongTransitionMaxSeconds)
        .toDouble();
    if (!input.smart) return base;
    final upper = math.min(base, input.duration * 0.2);
    if (upper <= 0.5) return upper;
    final lower = math.min(2.5, upper);
    return (input.duration * 0.08).clamp(lower, upper).toDouble();
  }

  /// 每帧推进一次状态机。
  SongTransitionOutput advance(SongTransitionInput input) {
    if (!input.enabled) {
      // 淡出途中用户关掉过渡：立即还原增益，否则会一直停在半音量。
      if (_gain < 0.999 || _phase != SongTransitionPhase.idle) {
        return reset('过渡已关闭');
      }
      return _quiet();
    }
    // 非法终态自愈：没有任何阶段持有，增益却被压低 → 一定是某条路径漏了
    // 复位（陈旧音量帧、事件丢失、播放器重建）。立刻还回去。
    if (_phase == SongTransitionPhase.idle && _gain < 0.999) {
      return reset('非法终态：无阶段持有低增益');
    }
    switch (_phase) {
      case SongTransitionPhase.idle:
        return _advanceIdle(input);
      case SongTransitionPhase.tailFadeOut:
        return _advanceTailFadeOut(input);
      case SongTransitionPhase.awaitingSwitch:
        return _advanceAwaitingSwitch(input);
      case SongTransitionPhase.headFadeIn:
        return _advanceHeadFadeIn(input);
    }
  }

  /// 新曲音源已就绪、即将出声：从静音开始淡入。
  ///
  /// 由常规切歌路径（`_playAt`）在音源加载完成后显式调用，避免「靠猜」曲目
  /// 何时切换。
  SongTransitionOutput beginHeadFadeIn(String path, int nowMs) {
    if (_phase == SongTransitionPhase.idle) return _quiet();
    _phase = SongTransitionPhase.headFadeIn;
    _path = path;
    _gain = 0;
    _fadeInSecs = _fadeSecs <= 0
        ? maxHeadFadeInSeconds
        : math.min(_fadeSecs, maxHeadFadeInSeconds);
    _elapsedSecs = 0;
    _awaitFirstPosition = true;
    _phaseStartMs = nowMs;
    return SongTransitionOutput(
      gain: _gain,
      writeVolume: true,
      phase: _phase,
      notice: '起播淡入开始（${_fadeInSecs.toStringAsFixed(1)}s）',
    );
  }

  /// 抵达有效曲终点（曲终事件已到，但淡出还没走完）：直接进入等切歌阶段。
  SongTransitionOutput finishTail(int nowMs) {
    if (_phase != SongTransitionPhase.tailFadeOut) return _quiet();
    // 曲终事件先到、淡出还没走完：这一步会把增益直接砸到 0——听感上是「尾音
    // 被硬切」，也就是用户反馈的「过渡听不出来」。把已走时长与实际增益写进
    // 日志，复测时一眼能看出淡出是不是被切歌提前掐断的。
    return _enterAwaitingSwitch(
      nowMs,
      notice: '曲终先到，淡出被截断（已走 ${_elapsedSecs.toStringAsFixed(2)}s / '
          '计划 ${_fadeSecs.toStringAsFixed(2)}s，'
          '当前增益 ${_gain.toStringAsFixed(2)}）',
    );
  }

  /// 复位：增益回满、阶段回 idle。
  SongTransitionOutput reset(String reason) {
    final hadFade = _gain < 0.999;
    final wasActive = _phase != SongTransitionPhase.idle;
    _phase = SongTransitionPhase.idle;
    _gain = 1;
    _path = null;
    _fadeFrom = 1;
    _fadeSecs = 0;
    _fadeInSecs = maxHeadFadeInSeconds;
    _elapsedSecs = 0;
    _progress = 0;
    _awaitFirstPosition = false;
    _stillFrames = 0;
    _reportAt = 0.25;
    if (!hadFade && !wasActive) return _quiet();
    return SongTransitionOutput(
      gain: 1,
      writeVolume: true,
      phase: _phase,
      notice: '复位淡出增益（$reason）',
    );
  }

  /// 曲尾窗口外：增益必须已是满值，这里只做一致性收敛。
  SongTransitionOutput _advanceIdle(SongTransitionInput input) {
    // 静音时钟（DSP 音效 / 视频桥接）没有可淡的对象，不启动。
    if (input.mutedClock) return _quiet();
    if (!input.playing ||
        input.loading ||
        input.paused ||
        !input.hasNext ||
        input.duration <= minDurationSeconds) {
      return _quiet();
    }
    final fade = fadeOutSeconds(input);
    if (fade <= 0.3) return _quiet();
    // 有效曲终点：开了「跳过尾部」时淡到跳过点，而不是文件真正结尾。
    final skipTail = input.skipTailSeconds;
    final endAt =
        (skipTail > 0 && skipTail < input.duration)
            ? input.duration - skipTail
            : input.duration;
    final remaining = endAt - input.position;
    // 还没进窗口 / 已经越过窗口（交给曲终切歌）：都不启动。
    if (remaining > fade + 0.2 || remaining <= tailGuardSeconds) {
      return _quiet();
    }
    // 淡出时长同时受曲长与剩余时长夹紧，绝不允许「淡完了歌还在放」或
    // 「淡出没结束就被曲终切断」。
    final seconds = math
        .min(math.min(fade, input.duration / 3), remaining - tailGuardSeconds)
        .toDouble();
    if (seconds <= 0.2) return _quiet();
    _phase = SongTransitionPhase.tailFadeOut;
    _path = input.path;
    _fadeFrom = _gain;
    _fadeSecs = seconds;
    _elapsedSecs = 0;
    _progress = 0;
    _lastPosition = input.position;
    _awaitFirstPosition = false;
    _stillFrames = 0;
    _reportAt = 0.25;
    _phaseStartMs = input.nowMs;
    return SongTransitionOutput(
      gain: _gain,
      writeVolume: false,
      phase: _phase,
      notice: '曲尾淡出开始（${seconds.toStringAsFixed(1)}s，'
          '位置 ${input.position.toStringAsFixed(1)}s / '
          '${input.duration.toStringAsFixed(1)}s）',
    );
  }

  /// 曲尾淡出：按播放位置增量推进平方曲线；位置停更时切墙钟兜底。
  SongTransitionOutput _advanceTailFadeOut(SongTransitionInput input) {
    if (input.paused || !input.playing || input.loading) {
      return reset('暂停或停止');
    }
    // 万一切歌路径没走 `finishTail`，也能靠路径变化兜住。
    if (_path != null && input.path != _path) {
      return _enterAwaitingSwitch(input.nowMs);
    }
    if (input.nowMs - _phaseStartMs >
        (_fadeSecs * 3 * 1000).round() + 2000) {
      return reset('淡出超时');
    }
    final delta = input.position - _lastPosition;
    if (delta < -0.05 || delta > maxPositionJumpSeconds) {
      return reset('进度跳变');
    }
    _lastPosition = input.position;
    if (delta > 0) {
      _elapsedSecs += delta;
      _stillFrames = 0;
    } else {
      _stillFrames++;
    }
    // 曲尾位置可能停更（引擎收尾段不再发 position、重缓冲、或上报被「回跳
    // 丢弃」挡掉）。此时若只按位置推进，淡出会卡在原地直到曲终事件到达才一
    // 次性跳到静音——听感上等于没有过渡。连续 3 帧（约 150ms）位置不动就切
    // 墙钟兜底，且只补到墙钟值（1.0x 实时），不会超速，也不会出现「没人听
    // 得到却已经淡完」。
    if (_stillFrames >= 3) {
      final wallSecs = (input.nowMs - _phaseStartMs) / 1000.0;
      if (wallSecs > _elapsedSecs) {
        _elapsedSecs = math.min(wallSecs, _elapsedSecs + 0.25);
      }
    }
    final progress = (_elapsedSecs / _fadeSecs).clamp(0.0, 1.0).toDouble();
    _progress = progress;
    // 双实例交叉时两路同时出声，必须用等功率曲线（主降辅升能量和恒定）；
    // 单实例回退只有主路出声，仍用感知均匀的平方曲线。
    final curveGain = input.crossfadeWithAux
        ? songTransitionGainsAt(progress).outgoing
        : songTransitionFadeOutGain(progress);
    _gain = (_fadeFrom * curveGain).clamp(0.0, 1.0);
    if (progress < 1.0) {
      // 每 25% 打一条进度日志：淡出是否真的下发、曲线走了多少，复测时
      // 对着这几条日志就能判定，不用再猜「没生效是没下发还是听不出」。
      if (progress >= _reportAt) {
        final percent = (_reportAt * 100).round();
        _reportAt += 0.25;
        return SongTransitionOutput(
          gain: _gain,
          writeVolume: true,
          phase: _phase,
          notice: '曲尾淡出 $percent%（增益 ${_gain.toStringAsFixed(3)}，'
              '${input.crossfadeWithAux ? '等功率交叉' : '单路淡出'}，'
              '已走 ${_elapsedSecs.toStringAsFixed(2)}s / '
              '${_fadeSecs.toStringAsFixed(2)}s）',
        );
      }
      return SongTransitionOutput(
        gain: _gain,
        writeVolume: true,
        phase: _phase,
      );
    }
    return _enterAwaitingSwitch(input.nowMs);
  }

  /// 已淡到静音：等常规曲终切歌把新曲送上来。
  SongTransitionOutput _enterAwaitingSwitch(
    int nowMs, {
    String? notice,
  }) {
    _phase = SongTransitionPhase.awaitingSwitch;
    _gain = 0;
    _progress = 1;
    _elapsedSecs = 0;
    _awaitFirstPosition = true;
    _phaseStartMs = nowMs;
    return SongTransitionOutput(
      gain: 0,
      writeVolume: true,
      phase: SongTransitionPhase.awaitingSwitch,
      notice: notice ?? '曲尾淡出完成，等待曲终切歌',
    );
  }

  SongTransitionOutput _advanceAwaitingSwitch(SongTransitionInput input) {
    if (input.paused) return reset('暂停或停止');
    // 切歌已发生但没走 beginHeadFadeIn（例如恢复会话重试起播）：自己接上。
    if (_path != null && input.path != _path) {
      if (input.loading) {
        // 新曲还在解析：保持静音等它出声，超时由下面统一兜。
        if (input.nowMs - _phaseStartMs > headFadeInResolveLimitMs) {
          return reset('等新曲出声超时');
        }
        return _quiet();
      }
      return beginHeadFadeIn(input.path, input.nowMs);
    }
    // 曲终切歌链路卡住（解析超时回退、队列异常）：先把音量还回去，
    // 宁可结尾多响一下，也不留永久静音。
    if (input.nowMs - _phaseStartMs > awaitSwitchLimitMs) {
      return reset('等切歌超时');
    }
    return _quiet();
  }

  SongTransitionOutput _advanceHeadFadeIn(SongTransitionInput input) {
    if (input.paused) return reset('暂停或停止');
    if (input.path != _path) {
      // 又换曲了：重新锚定，当前增益作为起点继续推。
      _path = input.path;
      _fadeFrom = _gain;
      _elapsedSecs = 0;
      _awaitFirstPosition = true;
      _phaseStartMs = input.nowMs;
      return _quiet();
    }
    if (input.nowMs - _phaseStartMs > headFadeInResolveLimitMs) {
      return reset('淡入等待超时');
    }
    if (_awaitFirstPosition) {
      // 首个位置上报只用来锚定位置：新曲的 position 从 0 起算，而上一次的
      // 记录还停在旧曲尾部，若先算增量会被误判成「进度跳变」。
      //
      // 但切歌窗口里 `state.position` 往往还停在旧曲尾部（position 流的回跳
      // 基准要等引擎重置后才切换），拿它当基线就必然把新曲的首个真实上报
      // （≈0）算成 -250s 的回跳——线上日志里「起播淡入开始」之后 0.3s 就
      // 「复位淡出增益（进度跳变）」，正是这条路径。听感上等于新曲毫无淡入、
      // 直接从满音量炸出来。所以只接受「像新曲起点」的位置当基线，明显偏大
      // 就继续等（超时由 headFadeInResolveLimitMs 兜底复位）。
      if (input.position > 3) return _quiet();
      _awaitFirstPosition = false;
      _lastPosition = input.position;
      return _quiet();
    }
    final delta = input.position - _lastPosition;
    // 淡入阶段的跳变不构成静音风险（增益本就在从 0 爬升），因此一律重新
    // 锚定继续淡入，不再复位：旧曲尾部 → 新曲起点的基准切换、用户在新曲
    // 开头附近拖动进度，都应该表现为「接着淡入」而不是「瞬间满音量」。
    // 真正的 seek 由 player_provider 的 seek() 显式复位，无需在这里兜。
    if (delta < -0.05 || delta > maxPositionJumpSeconds) {
      _lastPosition = input.position;
      return _quiet();
    }
    _lastPosition = input.position;
    if (delta <= 0) {
      // 位置没动：还没真正出声，保持静音等它推进。
      return _quiet();
    }
    _elapsedSecs += delta;
    final progress = (_elapsedSecs / _fadeInSecs).clamp(0.0, 1.0).toDouble();
    _gain = (_fadeFrom +
            (1 - _fadeFrom) * songTransitionGainsAt(progress).incoming)
        .clamp(0.0, 1.0);
    if (progress < 1.0) {
      return SongTransitionOutput(
        gain: _gain,
        writeVolume: true,
        phase: _phase,
      );
    }
    _phase = SongTransitionPhase.idle;
    _gain = 1;
    _path = null;
    _fadeSecs = 0;
    _elapsedSecs = 0;
    _awaitFirstPosition = false;
    return const SongTransitionOutput(
      gain: 1,
      writeVolume: true,
      phase: SongTransitionPhase.idle,
      notice: '起播淡入完成',
    );
  }

  SongTransitionOutput _quiet() => SongTransitionOutput(
    gain: _gain,
    writeVolume: false,
    phase: _phase,
  );
}
