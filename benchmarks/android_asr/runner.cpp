// One process per model. Input: little-endian uint32 sample count and float32 PCM per clip.
#include "speech.h"
#include "tinyasr.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <sys/resource.h>
#include <vector>
#include <thread>

using Clock = std::chrono::steady_clock;
static double elapsed(Clock::time_point start) {
    return std::chrono::duration<double>(Clock::now() - start).count();
}

static void check(speech_status status) {
    if (status != SPEECH_OK) throw std::runtime_error(speech_last_error());
}

static std::string nano_clip(speech_model* model, const std::vector<float>& audio, int& stop) {
    speech_request* raw = nullptr;
    check(speech_request_new(model, &raw));
    std::unique_ptr<speech_request, decltype(&speech_request_free)> request(raw, speech_request_free);
    check(speech_request_set_string(raw, SPEECH_OPT_LANGUAGE, "ja"));
    check(speech_request_set_string(raw, SPEECH_OPT_TRANSCRIPT_MODE, "verbatim"));
    check(speech_request_set_audio(raw, audio.data(), audio.size(), 16000));
    check(speech_transcribe(raw));
    const auto* result = speech_request_result(raw);
    if (!result) throw std::runtime_error("missing ASR result");
    stop = static_cast<int>(speech_result_stop(result));
    if (stop != SPEECH_STOP_COMPLETE) return {};
    const char* text = speech_result_text(result);
    return text ? text : "";
}

static std::string tiny_clip(tinyasr_models* model, const std::vector<float>& audio) {
    char error[512] = {};
    auto* raw = tinyasr_file_new(model, "ja", 4, error, sizeof error);
    if (!raw) throw std::runtime_error(error);
    std::unique_ptr<tinyasr_file, decltype(&tinyasr_file_free)> file(raw, tinyasr_file_free);
    std::string json = "[";
    auto drain = [&] {
        while (const auto* words = tinyasr_file_next(raw)) {
            if (json.size() > 1) json += ',';
            json += words;
        }
    };
    for (size_t i = 0; i < audio.size(); i += 16000) {
        tinyasr_file_push(raw, audio.data() + i, std::min<size_t>(16000, audio.size() - i));
        drain();
    }
    tinyasr_file_finish(raw);
    drain();
    return json + "]";
}

static double monotonic_seconds() {
    return std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
}

// Pace buffered audio on the device, excluding USB transfer and session setup.
static void live_clip(tinyasr_models* model, const std::vector<float>& pcm) {
    char error[512] = {};
    auto* raw = tinyasr_session_new(model, "ja", monotonic_seconds, 4, 1, error, sizeof error);
    if (!raw) throw std::runtime_error(error);
    std::unique_ptr<tinyasr_session, decltype(&tinyasr_session_free)> session(raw, tinyasr_session_free);
    const auto start = Clock::now();
    for (size_t i = 0; i < pcm.size(); i += 1280) {
        const auto n = std::min<size_t>(1280, pcm.size() - i);
        const auto due = start + std::chrono::microseconds((i + n) * 1000000LL / 16000);
        std::this_thread::sleep_until(due);
        const auto before = Clock::now();
        const auto* events = tinyasr_session_push(raw, pcm.data() + i, n);
        const auto done = Clock::now();
        printf("%.9f\t%.9f\t%s\n", std::chrono::duration<double>(done - start).count(),
               std::chrono::duration<double>(done - before).count(), events ? events : "[]");
    }
    const auto before = Clock::now();
    tinyasr_session_finish(raw);
    printf("end\t%.9f\n", elapsed(before));
}

int main(int argc, char** argv) try {
    if (argc != 2) return 2;
    const bool live = !strcmp(argv[1], "live");
    if (!live && strcmp(argv[1], "tiny") && strcmp(argv[1], "nano")) return 2;
    const bool tiny = !strcmp(argv[1], "tiny");
    std::unique_ptr<tinyasr_models, decltype(&tinyasr_free)> asr(nullptr, tinyasr_free);
    std::unique_ptr<speech_model, decltype(&speech_model_free)> nano(nullptr, speech_model_free);
    auto start = Clock::now();
    if (tiny || live) {
        char error[512] = {};
        asr.reset(tinyasr_load_file("ja.tzf", "silero_vad.onnx", error, sizeof error));
        if (!asr) throw std::runtime_error(error);
        tinyasr_set_threads(asr.get(), 2);
    } else {
        speech_load_params* params = nullptr;
        check(speech_load_params_new(&params));
        std::unique_ptr<speech_load_params, decltype(&speech_load_params_free)> config(params, speech_load_params_free);
        check(speech_load_params_set_device(params, "cpu"));
        check(speech_load_params_set_threads(params, 2));
        speech_model* model = nullptr;
        check(speech_model_load("nano.gguf", params, &model));
        nano.reset(model);
    }
    printf("%.9f\n", elapsed(start));
    for (;;) {
        uint32_t samples = 0;
        if (fread(&samples, sizeof samples, 1, stdin) != 1) return 3;
        if (!samples) break;
        if (samples > 30 * 16000) return 4;
        std::vector<float> pcm(samples);
        if (fread(pcm.data(), sizeof(float), samples, stdin) != samples) return 5;
        if (live) {
            live_clip(asr.get(), pcm);
            continue;
        }
        int stop = 0;
        start = Clock::now();
        const auto result = tiny ? tiny_clip(asr.get(), pcm) : nano_clip(nano.get(), pcm, stop);
        const double latency = elapsed(start);
        struct rusage usage{};
        if (getrusage(RUSAGE_SELF, &usage)) return 6;
        long rss = usage.ru_maxrss;
#ifdef __APPLE__
        rss /= 1024;
#endif
        printf("%.9f\t%ld\t%d\t", latency, rss, stop);
        for (unsigned char c : result) printf("%02x", c);
        puts("");
    }
    return fflush(stdout) || ferror(stdout);
} catch (const std::exception& error) {
    fprintf(stderr, "%s\n", error.what());
    return 1;
}
