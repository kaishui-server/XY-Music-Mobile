import 'dart:async';

/// 播放引擎音量（「时钟音量」）的串行下发器。
///
/// 背景：引擎音量由多条路径各自写——歌曲过渡淡化每 50ms 一帧、切歌/复位、
/// DSP 接管期间的静音与恢复、视频桥接的静音与非静音。历史上每一处都是
/// `unawaited(_player.setVolume(...))` 的即发即忘：
///
/// 1. **落地乱序**：复位时写下的「正确音量」可能先到达平台层，随后到达的
///    陈旧帧（例如淡出最后那一帧 0.0）又把它覆盖回去，于是过渡增益变量已经
///    回到 1.0，引擎实际音量却永久停在 0——表现为「播放中突然无声，但进度条
///    继续走」，而且没有任何路径会再写一次音量来自愈；
/// 2. **失败即丢**：淡化末帧恰好撞上播放器重建时写入异常被吞掉，增益已是
///    1.0、引擎还停在上一个更小的值，同样不会有人补写。
///
/// 这里把下发收敛成单一通道，并保证两件事：
///
/// - **串行**：所有写入排队执行，后发起的写入一定后落地，不会被旧帧反超；
/// - **代次丢弃**：排队期间若又出现更新的目标值，被超越的旧帧直接丢弃
///   （淡化本身就是连续逼近曲线，跳过中间帧不改变听感，最终落地的永远是
///   最新目标值），队列不会因为 20 帧/秒的淡化而堆积。
///
/// 同时记录「最近一次确认落地的值」，供上层做落地对账（[appliedValue]）：
/// 增益已回满但引擎音量与之不符时，可以据此补写一次，避免静音残留。
class ClockVolumeWriter {
  ClockVolumeWriter(this._apply);

  /// 真正把音量写到播放器引擎的回调。
  final Future<void> Function(double target) _apply;

  Future<void> _chain = Future<void>.value();
  int _seq = 0;
  double? _applied;
  double? _pending;

  /// 最近一次**确认写入成功**的目标音量；从未成功写入过时为 null。
  double? get appliedValue => _applied;

  /// 已排队但尚未落地的目标音量；没有排队写入时为 null。
  double? get pendingValue => _pending;

  /// 请求把引擎音量写成 [target]。
  ///
  /// 返回的 Future 在「本次写入」或「超越本次的更新写入」落地后完成，
  /// 写入异常在内部被吞掉（播放器正在重建属正常瞬时失败，靠上层对账补写），
  /// 因此调用方无需 try/catch，也不会因音量写失败打断播放链路。
  Future<void> write(double target) {
    final seq = ++_seq;
    _pending = target;
    _chain = _chain.then((_) async {
      // 已有更新的目标值在排队：本帧作废，交给更新的那一帧落地。
      if (seq != _seq) return;
      final value = _pending ?? target;
      try {
        await _apply(value);
      } catch (_) {
        // 播放器正在重建/已释放：忽略，上层对账会补写。
        return;
      }
      if (seq != _seq) return;
      _applied = value;
      _pending = null;
    }).catchError((Object _) {});
    return _chain;
  }

  /// 引擎当前音量是否已等于 [target]（含 0.001 容差）。
  ///
  /// 从未成功落地过时返回 false，让调用方按「需要写入」处理。
  bool matches(double target) {
    final applied = _applied;
    if (applied == null) return false;
    return (applied - target).abs() <= 0.001;
  }

  /// 播放器实例被重建/释放：已落地记录不再代表新实例的真实音量
  /// （新实例的引擎音量回到默认值），必须作废，否则落地对账会误判
  /// 「已经一致」而跳过补写。
  void invalidate() {
    _applied = null;
    _pending = null;
  }
}
