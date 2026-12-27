#include <jni.h>
#include <stddef.h>
#include <stdint.h>

extern void *animefx_create(int rate, int channels);
extern void animefx_destroy(void *engine);
extern void animefx_set_params(void *engine, const char *json);
extern void animefx_set_bypass(void *engine, int bypass);
extern void animefx_process(void *engine, short *pcm, int frames);

JNIEXPORT jlong JNICALL
Java_com_ryanheise_just_1audio_XyAnimeAudioProcessor_nativeCreate(
        JNIEnv *env, jclass type, jint rate, jint channels) {
    if (rate < 8000 || (channels != 1 && channels != 2)) {
        return 0;
    }
    return (jlong)(intptr_t)animefx_create(rate, channels);
}

JNIEXPORT void JNICALL
Java_com_ryanheise_just_1audio_XyAnimeAudioProcessor_nativeConfigure(
        JNIEnv *env, jclass type, jlong handle, jstring params) {
    void *engine = (void *)(intptr_t)handle;
    if (params == NULL) {
        animefx_set_bypass(engine, 1);
        return;
    }
    const char *json = (*env)->GetStringUTFChars(env, params, NULL);
    if (json != NULL) {
        animefx_set_params(engine, json);
        (*env)->ReleaseStringUTFChars(env, params, json);
        animefx_set_bypass(engine, 0);
    }
}

JNIEXPORT void JNICALL
Java_com_ryanheise_just_1audio_XyAnimeAudioProcessor_nativeProcess(
        JNIEnv *env, jclass type, jlong handle, jobject buffer, jint frames, jint channels) {
    short *samples = (*env)->GetDirectBufferAddress(env, buffer);
    jlong capacity = (*env)->GetDirectBufferCapacity(env, buffer);
    if (samples == NULL || frames <= 0 || (channels != 1 && channels != 2) ||
            (jlong)frames * channels * (jlong)sizeof(short) > capacity) {
        return;
    }
    void *engine = (void *)(intptr_t)handle;
    // 与 Rust 输出一致，按固定小块处理，保留连续滤波状态及帧数。
    for (int offset = 0; offset < frames;) {
        int count = frames - offset < 256 ? frames - offset : 256;
        animefx_process(engine, samples + offset * channels, count);
        offset += count;
    }
}

JNIEXPORT void JNICALL
Java_com_ryanheise_just_1audio_XyAnimeAudioProcessor_nativeDestroy(
        JNIEnv *env, jclass type, jlong handle) {
    animefx_destroy((void *)(intptr_t)handle);
}
