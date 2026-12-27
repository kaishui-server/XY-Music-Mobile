package com.ryanheise.just_audio;

import androidx.media3.common.C;
import androidx.media3.common.audio.BaseAudioProcessor;
import java.nio.ByteBuffer;
import java.util.Objects;

/** 在 Media3 的 PCM 阶段应用音效，保留原采样率、声道和帧数。 */
final class XyAnimeAudioProcessor extends BaseAudioProcessor {
    static final boolean AVAILABLE = loadLibrary();

    // Flutter 方法通道在主线程更新，DSP 句柄仅由播放线程访问。
    private volatile String requestedParams;
    private String appliedParams;
    private long handle;
    private int bypassFramesLeft;

    private static boolean loadLibrary() {
        try {
            System.loadLibrary("xy_anime_fx");
            return true;
        } catch (LinkageError unavailable) {
            return false;
        }
    }

    void setParams(String params) {
        requestedParams = params;
    }

    @Override
    protected AudioFormat onConfigure(AudioFormat inputFormat) {
        if (inputFormat.encoding != C.ENCODING_PCM_16BIT
                || inputFormat.sampleRate < 8000
                || inputFormat.channelCount < 1
                || inputFormat.channelCount > 2) {
            return AudioFormat.NOT_SET;
        }
        return inputFormat;
    }

    @Override
    public void queueInput(ByteBuffer input) {
        int size = input.remaining();
        if (size == 0) {
            return;
        }
        ByteBuffer output = replaceOutputBuffer(size);
        output.put(input);
        output.flip();

        String params = requestedParams;
        if (!Objects.equals(params, appliedParams)) {
            appliedParams = params;
            if (params != null && handle == 0) {
                handle = nativeCreate(inputAudioFormat.sampleRate, inputAudioFormat.channelCount);
            }
            if (handle != 0) {
                nativeConfigure(handle, params);
                // 预留引擎湿声淡出时间，随后释放停用的引擎。
                bypassFramesLeft = params == null ? inputAudioFormat.sampleRate / 2 : 0;
            }
        }
        if (handle != 0) {
            int frames = size / inputAudioFormat.bytesPerFrame;
            nativeProcess(handle, output, frames, inputAudioFormat.channelCount);
            if (params == null) {
                bypassFramesLeft -= frames;
                if (bypassFramesLeft <= 0) {
                    releaseEngine();
                }
            }
        }
    }

    @Override
    protected void onFlush(StreamMetadata metadata) {
        releaseEngine();
    }

    @Override
    protected void onReset() {
        releaseEngine();
    }

    private void releaseEngine() {
        if (handle != 0) {
            nativeDestroy(handle);
            handle = 0;
        }
        appliedParams = null;
        bypassFramesLeft = 0;
    }

    private static native long nativeCreate(int rate, int channels);
    private static native void nativeConfigure(long handle, String params);
    private static native void nativeProcess(long handle, ByteBuffer pcm, int frames, int channels);
    private static native void nativeDestroy(long handle);
}
