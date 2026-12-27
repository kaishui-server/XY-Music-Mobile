//! 变调/变速机架 —— 线性插值重采样（复现 YinDongMusic Rust 后端）。
//!
//! 设计：与 YinDongMusic `src-tauri/src/player/effects/pitch_shift.rs` 一致。
//! YinDongMusic 的 Rust 后端只做简单的线性插值重采样——同时改变音调和速度
//! （黑胶式变调），不做 OLA 时间拉伸。preservesPitch 由前端 WebAudio 处理。
//!
//! 原理：
//! - ratio = pitch_shift / 100（100% = 原调，200% = 升八度，50% = 降八度）
//! - ratio > 1 → 升调+加速（跳过样本，输出更少）
//! - ratio < 1 → 降调+减速（重复样本，输出更多）
//! - 播放速度由 sample_rate 调整（rodio 引擎特性）
//!
//! 流式处理：维护跨帧的浮点读取位置 `read_pos`，保证连续性。
//! 按帧（一个完整通道组）处理，保持立体声声道关系。

use super::SoundEffectSettings;
use std::collections::VecDeque;

/// 变调/变速处理器（线性插值重采样）
pub struct PitchRateProcessor {
    channels: usize,
    sample_rate: f32,

    /// 重采样比率（read_pos 每输出帧推进的输入帧数）
    /// ratio > 1 → 升调+加速，ratio < 1 → 降调+减速
    ratio: f64,
    /// 输入缓冲中的浮点读取位置（帧单位）
    read_pos: f64,
    /// 输入缓冲（交错样本 [L, R, L, R, ...]）
    input_buf: VecDeque<f32>,

    /// 是否激活重采样
    active: bool,
    /// 是否仅调整 sample_rate（纯变速变调，样本直通）
    sample_rate_mode: bool,
    /// sample_rate 倍率
    rate_multiplier: f32,

}

impl PitchRateProcessor {
    pub fn new(channels: u16, sample_rate: u32) -> Self {
        let ch = channels as usize;
        Self {
            channels: ch.max(1),
            sample_rate: sample_rate as f32,
            ratio: 1.0,
            read_pos: 0.0,
            input_buf: VecDeque::with_capacity(8192),
            active: false,
            sample_rate_mode: false,
            rate_multiplier: 1.0,
        }
    }

    pub fn prepare(&mut self, sample_rate: f32, channels: usize) {
        self.sample_rate = sample_rate;
        self.channels = channels.max(1);
        self.input_buf.clear();
        self.read_pos = 0.0;
    }

    pub fn reset(&mut self) {
        self.input_buf.clear();
        self.read_pos = 0.0;
    }

    /// 同步参数（每 64 帧由音频线程调用）。
    pub fn update_params(&mut self, s: &SoundEffectSettings) {
        // 防御：0/负/NaN 视为 100（原调原速）
        let raw_rate = if !s.playback_rate.is_finite() || s.playback_rate <= 0.0 {
            100.0
        } else {
            s.playback_rate
        };
        let raw_pitch = if !s.pitch_shift.is_finite() || s.pitch_shift <= 0.0 {
            100.0
        } else {
            s.pitch_shift
        };
        let rate = (raw_rate / 100.0).clamp(0.25, 4.0);
        let pitch = (raw_pitch / 100.0).clamp(0.25, 4.0);

        let pitch_changed = (pitch - 1.0).abs() >= 0.001;
        let rate_changed = (rate - 1.0).abs() >= 0.001;
        if self.active && !pitch_changed {
            self.reset();
        }

        // ================================================================
        // 复现 YinDongMusic Rust 后端行为：
        // - 变调 = 线性插值重采样（同时改变音调和速度）
        // - 变速 = sample_rate 调整（同时改变速度和音调）
        // - preservesPitch 由前端 WebAudio 处理，Rust 不处理
        //
        // 组合策略：
        // - 只有变调：重采样（ratio=pitch），速度也随之改变
        // - 只有变速：sample_rate 调整（rate_multiplier=rate），音调也随之改变
        // - 两者都有：重采样 + sample_rate 组合
        //   pitch_total = pitch * rate, speed_total = pitch * rate
        // - 都没有：直通
        // ================================================================

        if pitch_changed {
            // 变调：线性插值重采样
            self.ratio = pitch as f64;
            self.active = true;
            // 如果同时有变速，叠加 sample_rate 调整
            if rate_changed {
                self.sample_rate_mode = false;
                self.rate_multiplier = rate;
            } else {
                self.sample_rate_mode = false;
                self.rate_multiplier = 1.0;
            }
        } else if rate_changed {
            // 只有变速：sample_rate 调整（样本直通）
            self.active = false;
            self.sample_rate_mode = true;
            self.rate_multiplier = rate;
            self.ratio = 1.0;
        } else {
            // 直通
            self.active = false;
            self.sample_rate_mode = false;
            self.rate_multiplier = 1.0;
            self.ratio = 1.0;
        }
    }

    /// 有效采样率。
    /// - sample_rate_mode：inner_rate * rate_multiplier
    /// - active + rate_multiplier≠1：inner_rate * rate_multiplier
    /// - 其余：inner_rate
    pub fn effective_sample_rate(&self, inner_rate: u32) -> u32 {
        if self.sample_rate_mode || (self.active && (self.rate_multiplier - 1.0).abs() >= 0.001) {
            ((inner_rate as f32) * self.rate_multiplier)
                .round()
                .max(1.0) as u32
        } else {
            inner_rate
        }
    }

    /// 从当前 PCM 块产生一帧。块用完后保留未消费的样本和相位，
    /// 下一块继续插值，避免把块边界当成整首歌的 EOF。
    pub fn fill<I: Iterator<Item = f32>>(&mut self, inner: &mut I, out: &mut [f32]) -> bool {
        let ch = self.channels;
        if !self.active {
            for sample in &mut out[..ch] {
                let Some(input) = inner.next() else { return false };
                *sample = input;
            }
            return true;
        }

        let index = self.read_pos.floor() as usize;
        let needed = (index + 2) * ch;
        while self.input_buf.len() < needed {
            let frame_start = self.input_buf.len();
            for _ in 0..ch {
                let Some(sample) = inner.next() else {
                    self.input_buf.truncate(frame_start);
                    return false;
                };
                self.input_buf.push_back(sample);
            }
        }

        let fraction = (self.read_pos - index as f64) as f32;
        for (channel, sample) in out[..ch].iter_mut().enumerate() {
            let first = self.input_buf[index * ch + channel];
            let second = self.input_buf[(index + 1) * ch + channel];
            *sample = first + (second - first) * fraction;
        }

        self.read_pos += self.ratio;
        // 升调时可能跳过当前块末尾，保留尚未消费的整帧偏移到下一块。
        let consumed = (self.read_pos.floor() as usize).min(self.input_buf.len() / ch);
        drop(self.input_buf.drain(..consumed * ch));
        self.read_pos -= consumed as f64;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(channels: usize, input: &[f32], block_frames: usize, pitch: f32) -> Vec<f32> {
        let mut processor = PitchRateProcessor::new(channels as u16, 48_000);
        processor.update_params(&SoundEffectSettings {
            pitch_shift: pitch,
            ..SoundEffectSettings::default()
        });
        let mut output = Vec::new();
        let mut frame = vec![0.0; channels];
        for block in input.chunks(block_frames * channels) {
            let mut samples = block.iter().copied();
            while processor.fill(&mut samples, &mut frame) {
                output.extend_from_slice(&frame);
            }
        }
        output
    }

    #[test]
    fn pitch_keeps_producing_audio_across_pcm_blocks() {
        for channels in [1, 2] {
            let frames = 257;
            let input: Vec<_> = (0..frames * channels)
                .map(|i| 0.25 + i as f32 / 4096.0)
                .collect();
            for pitch in [75.0, 125.0, 200.0] {
                let continuous = render(channels, &input, frames, pitch);
                assert!(!continuous.is_empty());
                assert!(continuous.iter().all(|sample| *sample >= 0.25));
                assert_eq!(render(channels, &input, 1, pitch), continuous);
                assert_eq!(render(channels, &input, 32, pitch), continuous);
            }
        }
    }
}
