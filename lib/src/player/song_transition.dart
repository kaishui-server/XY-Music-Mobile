import 'dart:math' as math;

/// 歌曲过渡的等功率增益曲线。
///
/// 【当前用法：主路淡出 + 副路淡入】
/// 本地魔改版 just_audio_background 放开为「1 个主实例 + 最多 1 个辅助实例」
/// 后，交叉窗口内两路同时出声：
/// - 主路（主播放器）取 [outgoing]（1→0）：尾音收得自然，不像线性那样中途
///   「掉音量」；
/// - 副路（辅助播放器）取 [incoming]（0→1）：新曲推上来不突兀。
///
/// 双实例不可用（插件拒绝、音源类型不支持、预载失败）时回退单实例路径，
/// 只取同一条曲线的单路分支，听感差别仅在「有无重叠」而不在音量曲线本身。
/// 抽成顶层纯函数便于单测覆盖曲线与增益调度。
({double outgoing, double incoming}) songTransitionGainsAt(double progress) {
  final p = progress.isNaN ? 0.0 : progress.clamp(0.0, 1.0).toDouble();
  final theta = p * math.pi / 2;
  return (outgoing: math.cos(theta), incoming: math.sin(theta));
}

/// 单路淡出用的「感知均匀」增益曲线。
///
/// 为什么不能直接用等功率曲线的 [outgoing] 分支：等功率曲线是为「两路同时
/// 出声、能量和恒定」设计的，它的前半段几乎不降——5 秒淡出里前 3 秒只掉
/// 不到 4dB，而曲尾本身多已渐弱，人耳根本听不出差别，实测就是「打开过渡
/// 和关闭听感一样」。
///
/// 这里改用平方曲线：进度走到一半时已是 -12dB（约四分之一幅度），再往后
/// 到 80% 处 -28dB，听感上是一条从头就开始收的均匀渐弱，同时终点严格归零，
/// 不会留下尾音。
double songTransitionFadeOutGain(double progress) {
  final p = progress.isNaN ? 0.0 : progress.clamp(0.0, 1.0).toDouble();
  final remain = 1 - p;
  return remain * remain;
}

/// 辅助播放器「离开过渡语境」判定（纯函数）。
///
/// 双播放器过渡的释放契约里，最容易被漏掉的是「语境变了但没人叫停」：暂停、
/// 进度跳转、用户切歌、起播失败、DSP 接管、视频桥接……每一种都会让辅助实例
/// 变成没人管理的后台出声者或常驻内存。这里把所有退出条件收敛成一处判定，
/// 返回 null 表示「仍可继续过渡」，否则返回供日志使用的退出原因。
String? auxTransitionExitReason({
  required bool enabled,
  required bool paused,
  required bool loading,
  required bool mutedClock,
  required bool manualPause,
  required bool rebuilding,
  required bool dspPipelineActive,
  required bool videoBridgeActive,
  required int targetIndex,
  required int queueLength,
  required bool fromPathChanged,
}) {
  if (!enabled) return '过渡已关闭';
  if (paused) return '暂停或停止';
  if (loading) return '主播放器加载中';
  if (manualPause) return '手动暂停';
  if (mutedClock || dspPipelineActive) return 'DSP 接管';
  if (videoBridgeActive) return '视频桥接接管';
  if (rebuilding) return '主播放器重建';
  if (targetIndex < 0) return '无在途过渡目标';
  if (targetIndex >= queueLength) return '过渡目标越界';
  if (fromPathChanged) return '主播放器已换人';
  return null;
}
