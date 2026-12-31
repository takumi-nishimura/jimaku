#include <algorithm>
#include <jni.h>
#include <chrono>
#include <cstring>
#include <string>
#include "tinyasr.h"

static double now() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

struct Engine {
    tinyasr_models *models;
    tinyasr_session *session;
    ~Engine() {
        if (session) tinyasr_session_free(session);
        if (models) tinyasr_free(models);
    }
};

extern "C" JNIEXPORT jlong JNICALL Java_jp_jimaku_mobile_Meeting_open(JNIEnv *env, jclass, jstring path) {
    char error[512] = {};
    auto *e = new Engine{};
    const char *file = env->GetStringUTFChars(path, nullptr);
    if (!file) { delete e; return 0; }
    e->models = tinyasr_load_file(file, (std::string(file) + ".vad").c_str(), error, sizeof error);
    env->ReleaseStringUTFChars(path, file);
    if (e->models) {
        tinyasr_set_threads(e->models, 2);
        e->session = tinyasr_session_new(e->models, "ja", now, 4, 1, error, sizeof error);
    }
    if (!e->session) { delete e; return 0; }
    return reinterpret_cast<jlong>(e);
}

extern "C" JNIEXPORT jbyteArray JNICALL Java_jp_jimaku_mobile_Meeting_push(
        JNIEnv *env, jclass, jlong handle, jbyteArray audio, jint size) {
    auto *s = reinterpret_cast<Engine *>(handle)->session;
    const char *events;
    if (!size) {
        events = tinyasr_session_finish(s);
    } else {
        int16_t pcm[1280];
        float samples[1280];
        if (size < 0 || size > sizeof pcm || size % 2) return nullptr;
        env->GetByteArrayRegion(audio, 0, size, reinterpret_cast<jbyte *>(pcm));
        if (env->ExceptionCheck()) return nullptr;
        for (int i = 0; i < size / 2; ++i) samples[i] = pcm[i] / 32768.f;
        events = tinyasr_session_push(s, samples, size / 2);
    }
    if (!events) return nullptr;
    auto length = strlen(events);
    auto result = env->NewByteArray(length);
    if (result) env->SetByteArrayRegion(result, 0, length, reinterpret_cast<const jbyte *>(events));
    return result;
}

extern "C" JNIEXPORT void JNICALL Java_jp_jimaku_mobile_Meeting_close(JNIEnv *, jclass, jlong handle) {
    delete reinterpret_cast<Engine *>(handle);
}

// Reuse the loaded model on the recognition thread, without mutating the live session.
extern "C" JNIEXPORT jbyteArray JNICALL Java_jp_jimaku_mobile_Meeting_decodeGap(
        JNIEnv *env, jclass, jlong handle, jbyteArray audio) {
    const int size = env->GetArrayLength(audio);
    if (size <= 0 || size > 32000 * 9 || size % 2) return nullptr;
    char error[512] = {};
    auto *file = tinyasr_file_new(reinterpret_cast<Engine *>(handle)->models, "ja", 4, error, sizeof error);
    if (!file) return nullptr;
    for (int pos=0; pos<size;) {
        int16_t pcm[1280];
        float samples[1280];
        int n = std::min(size-pos, static_cast<int>(sizeof pcm));
        env->GetByteArrayRegion(audio,pos,n,reinterpret_cast<jbyte *>(pcm));
        if (env->ExceptionCheck()) { tinyasr_file_free(file); return nullptr; }
        for (int i=0; i<n/2; i++) samples[i]=pcm[i]/32768.f;
        tinyasr_file_push(file,samples,n/2);
        pos+=n;
    }
    tinyasr_file_finish(file);
    std::string pieces="[";
    while (const char *piece=tinyasr_file_next(file)) {
        if (pieces.size()>1) pieces+=",";
        pieces+=piece;
    }
    tinyasr_file_free(file);
    pieces+="]";
    auto result=env->NewByteArray(pieces.size());
    if (result) env->SetByteArrayRegion(result,0,pieces.size(),reinterpret_cast<const jbyte *>(pieces.data()));
    return result;
}
