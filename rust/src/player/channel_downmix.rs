//! 多声道 → 立体声下混。
//!
//! 共享模式（系统混音器）下 >2 声道流（如伪 6ch「全景声」FLAC）不做
//! 声道映射会直接破音，在样本层按帧混成立体声后放行，混音系数参考
//! ITU-R BS.775。

/// 软膝限幅：|x| ≤ 0.9 完全线性，超出后以指数曲线渐近到 ±1.0。
///
/// 高位声道布局（12ch / 16ch 全景声）下混后峰值容易超过满刻度，硬
/// clamp 会削出方波（听感即「杂音」），软膝只在高电平处压缩。
fn saturate(x: f32) -> f32 {
    const KNEE: f32 = 0.9;
    let a = x.abs();
    if a <= KNEE {
        return x;
    }
    let head = 0.1 * (1.0 - (-(a - KNEE) / 0.1).exp());
    x.signum() * (KNEE + head)
}

/// 单帧下混：交错样本帧 → (左, 右)。输入不足 2 声道时原样返回。
pub fn downmix_frame(frame: &[f32]) -> (f32, f32) {
    let l = frame.first().copied().unwrap_or(0.0);
    let r = frame.get(1).copied().unwrap_or(l);
    match frame.len() {
        0 | 1 | 2 => (l, r),
        3 => {
            // L R C
            let c = frame[2] * std::f32::consts::FRAC_1_SQRT_2;
            (saturate(l + c), saturate(r + c))
        }
        4 => {
            // FL FR BL BR
            let bl = frame[2] * std::f32::consts::FRAC_1_SQRT_2;
            let br = frame[3] * std::f32::consts::FRAC_1_SQRT_2;
            (saturate(l + bl), saturate(r + br))
        }
        6 => {
            // 5.1（symphonia 布局：FL FR FC LFE SL SR）
            let c = frame[2] * std::f32::consts::FRAC_1_SQRT_2;
            let lfe = frame[3] * 0.5;
            let sl = frame[4] * std::f32::consts::FRAC_1_SQRT_2;
            let sr = frame[5] * std::f32::consts::FRAC_1_SQRT_2;
            (
                saturate(l + c + sl + lfe),
                saturate(r + c + sr + lfe),
            )
        }
        n => {
            // 未知布局兜底（7.1 / 7.1.4 / 12ch / 16ch 全景声等）：前两声道
            // 为基，其余按奇偶对称以 0.707 混入，再按参与声道数做功率归一。
            // 旧实现固定 0.5 且不归一，12/16 声道相加后可达满刻度数倍，
            // 削波即用户听到的「空间音质 Pro 杂音」。
            let mut lm = l;
            let mut rm = r;
            let extra = (n as f32) - 2.0;
            for (i, s) in frame.iter().enumerate().skip(2) {
                if i % 2 == 0 {
                    lm += s * std::f32::consts::FRAC_1_SQRT_2;
                } else {
                    rm += s * std::f32::consts::FRAC_1_SQRT_2;
                }
            }
            // 功率和：1 + 0.5·n（0.707² ≈ 0.5），响度与立体声源大致持平。
            let norm = 1.0 / (1.0 + 0.5 * extra).sqrt();
            (saturate(lm * norm), saturate(rm * norm))
        }
    }
}

/// 把交错样本块规整为立体声：>2 声道下混、单声道上混（复制到左右）、
/// 立体声原样拷贝。共享流的 DSP 链固定按 2 声道处理，故源为单声道时
/// 必须上混，否则请求 1ch 会被系统混音器重协商成 2ch 而无法建流。
pub fn downmix_block(samples: &[f32], channels: u16) -> Vec<f32> {
    if channels == 0 {
        return Vec::new();
    }
    if channels == 1 {
        let mut out = Vec::with_capacity(samples.len() * 2);
        for &s in samples {
            out.push(s);
            out.push(s);
        }
        return out;
    }
    if channels == 2 {
        return samples.to_vec();
    }
    let ch = channels as usize;
    let frames = samples.len() / ch;
    let mut out = Vec::with_capacity(frames * 2);
    for frame in samples.chunks(ch).take(frames) {
        let (l, r) = downmix_frame(frame);
        out.push(l);
        out.push(r);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn downmix_5_1_side_layout() {
        // FL=1.0 FR=0.0 FC=0.5 LFE=0.4 SL=0.6 SR=0.8
        let frame = [1.0, 0.0, 0.5, 0.4, 0.6, 0.8];
        let (l, r) = downmix_frame(&frame);
        let s = std::f32::consts::FRAC_1_SQRT_2;
        // 系数正确性：断言与软膝限幅组合后的值（下混和超过 0.9 会进软膝）
        assert!((l - saturate(1.0 + 0.5 * s + 0.6 * s + 0.2)).abs() < 1e-6);
        assert!((r - saturate(0.0 + 0.5 * s + 0.8 * s + 0.2)).abs() < 1e-6);
    }

    #[test]
    fn downmix_stereo_passthrough() {
        assert_eq!(downmix_frame(&[0.25, -0.5]), (0.25, -0.5));
    }

    #[test]
    fn block_interleaves_frames_in_order() {
        // 两个 6ch 帧：帧1 = 1..6，帧2 = 0.1..0.6
        let mut samples = Vec::new();
        for base in [0.0f32, 0.1] {
            for i in 0..6u32 {
                samples.push(base + i as f32 * 0.1);
            }
        }
        let out = downmix_block(&samples, 6);
        // 12 输入样本 = 2 个 6ch 帧 → 输出 2 个立体声帧 = 4 样本
        assert_eq!(out.len(), 4);
        // 顺序应为 [L1, R1, L2, R2]
        assert!(out[0] < out[1]);
        assert!(out[2] < out[3]);
    }

    #[test]
    fn downmix_16ch_stays_within_full_scale() {
        // 16ch 全满幅：旧实现相加到 1 + 14×0.5 = 8 倍，削波成噪音；
        // 现在必须落在 ±1 内（软膝限幅不允许越界）。
        let frame = vec![1.0f32; 16];
        let (l, r) = downmix_frame(&frame);
        assert!(l.abs() <= 1.0 && r.abs() <= 1.0, "l={l} r={r}");
        assert!((l - r).abs() < 1e-6, "对称输入左右应相等");
    }

    #[test]
    fn downmix_12ch_keeps_quiet_signal_linear() {
        // 小幅信号（每声道 0.02）不应被归一压掉太多，也不应被限幅扭曲。
        let mut frame = vec![0.02f32; 12];
        frame[0] = 0.5; // FL
        let (l, _r) = downmix_frame(&frame);
        assert!(l > 0.05 && l < 0.5, "l={l}");
    }

    #[test]
    fn saturate_keeps_linear_region_untouched() {
        assert_eq!(saturate(0.5), 0.5);
        assert_eq!(saturate(-0.9), -0.9);
        assert!(saturate(5.0) <= 1.0 && saturate(5.0) > 0.99);
        assert!(saturate(-5.0) >= -1.0 && saturate(-5.0) < -0.99);
    }

    #[test]
    fn block_stereo_passthrough() {
        let samples = [0.1, -0.2, 0.3, -0.4];
        assert_eq!(downmix_block(&samples, 2), samples.to_vec());
    }
}
