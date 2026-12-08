// jimaku-whisper-worker: high-speed Metal whisper.cpp C API worker.
//
// Initializes whisper_context ONCE at startup (flash_attn enabled by default).
// Speaks binary stdin requests (OPAS / OPAT / OPAL) and JSONL stdout responses
// (ready / segment / chunk_done). All whisper/ggml logging is silenced; fatal
// errors go to stderr only so stdout remains strictly valid JSONL.

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <string>
#include <vector>

#include "whisper.h"
#include "protocol.hpp"

namespace {

using jimaku_whisper::LiveMetadata;
using jimaku_whisper::RequestHeader;
using jimaku_whisper::RequestKind;
using jimaku_whisper::VocabMetadata;
using jimaku_whisper::kHeaderSize;
using jimaku_whisper::kLiveMetadataSize;
using jimaku_whisper::kMaxPromptBytes;
using jimaku_whisper::kMaxSamples;
using jimaku_whisper::kVocabMetadataSize;
using jimaku_whisper::kVocabularyTokenCap;

struct WhisperResources {
    whisper_context* ctx = nullptr;
    whisper_state* non_vad_state = nullptr;
    bool used_vad_on_default_state = false;

    ~WhisperResources() {
        if (non_vad_state) {
            whisper_free_state(non_vad_state);
        }
        if (ctx) {
            whisper_free(ctx);
        }
    }
};

void emit_event(const std::string& json) {
    std::fwrite(json.data(), 1, json.size(), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
}

bool read_exact(void* dst, size_t n) {
    if (n == 0) {
        return true;
    }
    return std::fread(dst, 1, n, stdin) == n;
}

void silence_whisper_log(ggml_log_level, const char*, void*) {}

bool validate_readable_file(const char* path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    std::error_code ec;
    if (!std::filesystem::is_regular_file(path, ec) || ec) {
        return false;
    }
    std::FILE* f = std::fopen(path, "rb");
    if (!f) {
        return false;
    }
    std::fclose(f);
    return true;
}

whisper_full_params make_base_params(const std::string& language) {
    whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.n_threads = 4;
    params.language = language.c_str();
    // "auto" detects language and then transcribes; detect_language=true only detects.
    params.detect_language = false;
    params.translate = false;
    params.no_context = true;
    params.no_timestamps = false;
    params.single_segment = false;
    params.token_timestamps = false;
    params.tdrz_enable = false;
    params.vad = false;
    params.vad_model_path = nullptr;
    params.initial_prompt = nullptr;
    params.prompt_tokens = nullptr;
    params.prompt_n_tokens = 0;
    params.print_special = false;
    params.print_progress = false;
    params.print_realtime = false;
    params.print_timestamps = false;
    params.temperature = 0.0f;
    params.temperature_inc = 0.2f;
    params.entropy_thold = 2.4f;
    params.logprob_thold = -1.0f;
    params.no_speech_thold = 0.6f;
    params.greedy.best_of = 5;
    params.audio_ctx = 0;
    return params;
}

whisper_vad_params make_live_vad_params() {
    whisper_vad_params vad = whisper_vad_default_params();
    vad.threshold = 0.45f;
    vad.min_speech_duration_ms = 120;
    vad.min_silence_duration_ms = 150;
    vad.speech_pad_ms = 120;
    return vad;
}

struct VadProbe {
    whisper_vad_context* ctx = nullptr;

    ~VadProbe() {
        if (ctx) {
            whisper_vad_free(ctx);
        }
    }
};

// This entry point only loads Silero. Its output is ordered half-open ranges in samples.
int segment_file(const char* vad_path, const char* pcm_path) {
    std::ifstream audio(pcm_path, std::ios::binary | std::ios::ate);
    const std::streamoff bytes = audio ? std::streamoff(audio.tellg()) : -1;
    const auto max_samples = std::numeric_limits<int>::max() - WHISPER_SAMPLE_RATE;
    if (bytes < 0 || bytes % sizeof(float) != 0 ||
        bytes > std::streamoff(max_samples) * sizeof(float)) {
        std::fprintf(stderr, "Silero VAD requires readable 16 kHz float32 PCM within its sample limit.\n");
        return 3;
    }
    const auto count = static_cast<int>(bytes / sizeof(float));
    if (count == 0) return 0;
    std::vector<float> samples(count);
    if (!audio.seekg(0).read(reinterpret_cast<char*>(samples.data()), bytes)) {
        std::fprintf(stderr, "Cannot read the complete PCM file for Silero VAD.\n");
        return 3;
    }

    whisper_log_set(silence_whisper_log, nullptr);
    auto context = whisper_vad_default_context_params();
    context.use_gpu = false;
    context.n_threads = 2;
    VadProbe vad{whisper_vad_init_from_file_with_params(vad_path, context)};
    if (!vad.ctx) {
        std::fprintf(stderr, "Cannot load the Silero VAD model.\n");
        return 3;
    }
    auto params = whisper_vad_default_params();
    params.threshold = 0.5f;
    params.min_speech_duration_ms = 120;
    params.min_silence_duration_ms = 160;
    params.max_speech_duration_s = 60;
    params.speech_pad_ms = 0;
    params.samples_overlap = 0;
    std::unique_ptr<whisper_vad_segments, decltype(&whisper_vad_free_segments)> segments(
        whisper_vad_segments_from_samples(vad.ctx, params, samples.data(), count), whisper_vad_free_segments);
    if (!segments) return 4;

    for (int i = 0; i < whisper_vad_segments_n_segments(segments.get()); ++i) {
        const long start = std::lround(whisper_vad_segments_get_segment_t0(segments.get(), i) * (WHISPER_SAMPLE_RATE / 100.0));
        const long end = std::min<long>(count, std::lround(
            whisper_vad_segments_get_segment_t1(segments.get(), i) * (WHISPER_SAMPLE_RATE / 100.0)));
        if (start < end) std::printf("%ld,%ld\n", start, end);
    }
    return std::fflush(stdout) == 0 ? 0 : 4;
}

struct VadActivity {
    bool available = false;
    std::vector<jimaku_whisper::SpeechActivityInterval> speech_intervals;
};

whisper_vad_params make_vad_evidence_params() {
    whisper_vad_params vad = whisper_vad_default_params();
    vad.threshold = 0.35f;
    vad.min_speech_duration_ms = 100;
    vad.min_silence_duration_ms = 150;
    vad.speech_pad_ms = 0;
    return vad;
}

VadActivity measure_vad_activity(whisper_vad_context* ctx, const float* samples, int sample_count) {
    VadActivity activity;
    if (!ctx || !samples || sample_count <= 0) {
        return activity;
    }
    whisper_vad_segments* segments = whisper_vad_segments_from_samples(
        ctx, make_vad_evidence_params(), samples, sample_count);
    if (!segments) {
        return activity;
    }
    const int count = whisper_vad_segments_n_segments(segments);
    activity.speech_intervals.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) {
        activity.speech_intervals.push_back({
            static_cast<int64_t>(std::lround(whisper_vad_segments_get_segment_t0(segments, i))),
            static_cast<int64_t>(std::lround(whisper_vad_segments_get_segment_t1(segments, i))),
        });
    }
    whisper_vad_free_segments(segments);
    activity.available = true;
    return activity;
}

struct SegmentAccessor {
    whisper_context* ctx;
    whisper_state* state;  // nullptr means default ctx state

    int n_segments() const {
        return state ? whisper_full_n_segments_from_state(state)
                     : whisper_full_n_segments(ctx);
    }
    int64_t segment_t0(int i) const {
        return state ? whisper_full_get_segment_t0_from_state(state, i)
                     : whisper_full_get_segment_t0(ctx, i);
    }
    int64_t segment_t1(int i) const {
        return state ? whisper_full_get_segment_t1_from_state(state, i)
                     : whisper_full_get_segment_t1(ctx, i);
    }
    const char* segment_text(int i) const {
        return state ? whisper_full_get_segment_text_from_state(state, i)
                     : whisper_full_get_segment_text(ctx, i);
    }
    int n_tokens(int i) const {
        return state ? whisper_full_n_tokens_from_state(state, i)
                     : whisper_full_n_tokens(ctx, i);
    }
    float segment_no_speech_prob(int i) const {
        return state ? whisper_full_get_segment_no_speech_prob_from_state(state, i)
                     : whisper_full_get_segment_no_speech_prob(ctx, i);
    }
    whisper_token_data token_data(int i, int t) const {
        return state ? whisper_full_get_token_data_from_state(state, i, t)
                     : whisper_full_get_token_data(ctx, i, t);
    }
    const char* token_text(int i, int t) const {
        return state ? whisper_full_get_token_text_from_state(ctx, state, i, t)
                     : whisper_full_get_token_text(ctx, i, t);
    }
};

}  // namespace

int main(int argc, char** argv) {
    if (argc == 4 && std::string(argv[1]) == "--segment-file") {
        return segment_file(argv[2], argv[3]);
    }
    const char* model_path = nullptr;
    const char* draft_model_arg = nullptr;
    const char* vad_model_path = nullptr;
    bool use_gpu = true;
    bool flash_attn = true;
    std::string language = "ja";

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--model" && i + 1 < argc) {
            model_path = argv[++i];
        } else if (arg == "--draft-model" && i + 1 < argc) {
            draft_model_arg = argv[++i];
        } else if (arg == "--language" && i + 1 < argc) {
            language = argv[++i];
        } else if (arg == "--vad-model" && i + 1 < argc) {
            vad_model_path = argv[++i];
        } else if (arg == "--cpu") {
            use_gpu = false;
        } else if (arg == "--no-flash-attn") {
            flash_attn = false;
        } else {
            std::fprintf(stderr, "unknown or incomplete argument: %s\n", arg.c_str());
            return 2;
        }
    }

    if (!jimaku_whisper::valid_language(language)) {
        std::fprintf(stderr, "--language must be ja, en, or auto\n");
        return 2;
    }
    if (!model_path || model_path[0] == '\0') {
        std::fprintf(stderr, "--model is required\n");
        return 2;
    }

    std::string draft_model_path;
    if (draft_model_arg && draft_model_arg[0] != '\0') {
        if (validate_readable_file(draft_model_arg)) {
            draft_model_path = draft_model_arg;
        } else {
            const std::string filename =
                jimaku_whisper::canonical_draft_model_filename(draft_model_arg);
            if (filename.empty()) {
                std::fprintf(stderr, "unknown draft model name or unreadable path: %s\n", draft_model_arg);
                return 3;
            }
            draft_model_path = jimaku_whisper::sibling_model_path(model_path, filename);
            if (!validate_readable_file(draft_model_path.c_str())) {
                std::fprintf(stderr, "draft model not found or unreadable: %s (resolved to %s)\n",
                             draft_model_arg, draft_model_path.c_str());
                return 3;
            }
        }
    }

    bool vad_loaded = false;
    if (vad_model_path != nullptr && !validate_readable_file(vad_model_path)) {
        std::fprintf(stderr, "VAD model not found or unreadable: %s\n", vad_model_path);
        return 3;
    }

    // Silence whisper.cpp and ggml logging before model load so stdout/stderr stay clean.
    whisper_log_set(silence_whisper_log, nullptr);

    VadProbe vad_probe;
    if (vad_model_path != nullptr) {
        vad_probe.ctx = whisper_vad_init_from_file_with_params(
            vad_model_path, whisper_vad_default_context_params());
        if (!vad_probe.ctx) {
            std::fprintf(stderr, "failed to initialize VAD model: %s\n", vad_model_path);
            return 3;
        }
        vad_loaded = true;
    }

    whisper_context_params cparams = whisper_context_default_params();
    cparams.use_gpu = use_gpu;
    cparams.flash_attn = flash_attn;
    cparams.dtw_token_timestamps = false;

    WhisperResources final_res;
    final_res.ctx = whisper_init_from_file_with_params(model_path, cparams);
    if (!final_res.ctx) {
        std::fprintf(stderr, "failed to initialize model: %s\n", model_path);
        return 3;
    }

    WhisperResources draft_res;
    if (!draft_model_path.empty()) {
        draft_res.ctx = whisper_init_from_file_with_params(draft_model_path.c_str(), cparams);
        if (!draft_res.ctx) {
            std::fprintf(stderr, "failed to initialize draft model: %s\n", draft_model_path.c_str());
            return 3;
        }
    }

    const std::string policy_json =
        jimaku_whisper::build_decoder_policy_json(language, flash_attn, vad_loaded);
    emit_event(jimaku_whisper::build_ready_event(
        use_gpu, vad_loaded, policy_json, draft_res.ctx != nullptr));

    std::vector<uint8_t> header_buf(kHeaderSize);
    std::vector<float> pcm(kMaxSamples);
    std::string cached_auto_language;

    while (true) {
        const size_t header_bytes = std::fread(header_buf.data(), 1, kHeaderSize, stdin);
        if (header_bytes == 0 && std::feof(stdin)) {
            break;
        }
        if (header_bytes != kHeaderSize) {
            std::fprintf(stderr, "truncated request header\n");
            return 4;
        }

        RequestHeader req;
        if (!jimaku_whisper::parse_request_header(header_buf.data(), req)) {
            std::fprintf(stderr, "bad request magic\n");
            return 4;
        }
        if (req.is_finish()) {
            break;  // graceful finish sentinel
        }
        if (!jimaku_whisper::validate_sample_count(req.sample_count)) {
            std::fprintf(stderr, "sample_count %u exceeds cap %u\n", req.sample_count, kMaxSamples);
            return 5;
        }

        uint32_t vocabulary_revision = 0;
        std::string prompt;
        LiveMetadata live_meta;

        if (req.kind == RequestKind::Opat) {
            uint8_t meta_buf[kVocabMetadataSize];
            if (!read_exact(meta_buf, sizeof(meta_buf))) {
                std::fprintf(stderr, "truncated OPAT metadata\n");
                return 4;
            }
            VocabMetadata vocab_meta;
            if (!jimaku_whisper::parse_vocab_metadata(meta_buf, vocab_meta)) {
                std::fprintf(stderr, "OPAT prompt length %u exceeds cap %u\n",
                             vocab_meta.prompt_len, kMaxPromptBytes);
                return 4;
            }
            vocabulary_revision = vocab_meta.revision;
            prompt.resize(vocab_meta.prompt_len);
            if (!read_exact(prompt.data(), vocab_meta.prompt_len) ||
                !jimaku_whisper::validate_prompt_bytes(prompt)) {
                std::fprintf(stderr, "invalid or truncated OPAT prompt\n");
                return 4;
            }
        } else if (req.kind == RequestKind::Opal) {
            uint8_t meta_buf[kLiveMetadataSize];
            if (!read_exact(meta_buf, sizeof(meta_buf))) {
                std::fprintf(stderr, "truncated OPAL metadata\n");
                return 4;
            }
            if (!jimaku_whisper::parse_live_metadata(meta_buf, live_meta)) {
                std::fprintf(stderr, "OPAL prompt length %u exceeds cap %u\n",
                             live_meta.prompt_len, kMaxPromptBytes);
                return 4;
            }
            prompt.resize(live_meta.prompt_len);
            if (!read_exact(prompt.data(), live_meta.prompt_len) ||
                !jimaku_whisper::validate_prompt_bytes(prompt)) {
                std::fprintf(stderr, "invalid or truncated OPAL prompt\n");
                return 4;
            }
        }

        const size_t pcm_bytes = static_cast<size_t>(req.sample_count) * sizeof(float);
        if (!read_exact(pcm.data(), pcm_bytes)) {
            std::fprintf(stderr, "truncated PCM payload\n");
            return 6;
        }

        const bool redetect_language =
            req.kind == RequestKind::Opal && live_meta.redetect_language();
        if (redetect_language) {
            cached_auto_language.clear();
        }
        const bool uses_auto_detection = language == "auto" && cached_auto_language.empty();
        std::string request_language = language;
        if (language == "auto" && !cached_auto_language.empty()) {
            request_language = cached_auto_language;
        }

        whisper_full_params params = make_base_params(request_language);
        if (req.kind == RequestKind::Opal) {
            const double duration_s =
                static_cast<double>(req.sample_count) / static_cast<double>(jimaku_whisper::kSampleRate);
            params.suppress_nst = true;
            if (live_meta.is_draft()) {
                params.greedy.best_of = 1;
                params.temperature = 0.0f;
                params.temperature_inc = 0.2f;
                params.audio_ctx = jimaku_whisper::compute_audio_ctx(
                    req.sample_count, live_meta.audio_ctx_hint, true);
                params.max_tokens = std::clamp(static_cast<int>(duration_s * 12.0) + 16, 24, 224);
                params.no_timestamps = false;
                params.token_timestamps = false;
                params.no_context = true;
            } else {
                params.greedy.best_of = 5;
                params.temperature = 0.0f;
                params.temperature_inc = 0.2f;
                params.audio_ctx = jimaku_whisper::compute_audio_ctx(
                    req.sample_count, live_meta.audio_ctx_hint, false);
                params.max_tokens = std::clamp(static_cast<int>(duration_s * 16.0) + 32, 48, 320);
                params.no_timestamps = false;
                params.token_timestamps = live_meta.has_boundary_context();
                params.no_context = true;
            }
            if (live_meta.use_vad() && vad_loaded) {
                params.vad = true;
                params.vad_model_path = vad_model_path;
                params.vad_params = make_live_vad_params();
            }
        }

        WhisperResources& active_res =
            jimaku_whisper::should_use_draft_model(req.kind, live_meta, draft_res.ctx != nullptr)
                ? draft_res
                : final_res;

        std::vector<whisper_token> tokens;
        bool prompt_truncated = false;
        if (!prompt.empty()) {
            tokens.resize(kMaxPromptBytes);
            const int count = whisper_tokenize(
                active_res.ctx, prompt.c_str(), tokens.data(), static_cast<int>(tokens.size()));
            if (count < 0) {
                std::fprintf(stderr, "whisper_tokenize failed for job %u\n", req.job_id);
                return 4;
            }
            prompt_truncated = count > kVocabularyTokenCap;
            tokens.resize(static_cast<size_t>(std::min(count, kVocabularyTokenCap)));
            params.prompt_tokens = tokens.data();
            params.prompt_n_tokens = static_cast<int>(tokens.size());
        }

        // whisper_full() caches VAD timestamp mappings on the default context state and
        // does not clear has_vad_segments on subsequent non-VAD calls. Isolate non-VAD
        // requests onto a dedicated state once VAD has been used on this context.
        whisper_state* active_state = nullptr;
        int rc = 0;
        if (params.vad) {
            active_res.used_vad_on_default_state = true;
            rc = whisper_full(active_res.ctx, params, pcm.data(), static_cast<int>(req.sample_count));
        } else if (active_res.used_vad_on_default_state) {
            if (!active_res.non_vad_state) {
                active_res.non_vad_state = whisper_init_state(active_res.ctx);
                if (!active_res.non_vad_state) {
                    std::fprintf(stderr, "failed to allocate non-VAD whisper state\n");
                    return 7;
                }
            }
            active_state = active_res.non_vad_state;
            rc = whisper_full_with_state(
                active_res.ctx, active_state, params, pcm.data(), static_cast<int>(req.sample_count));
        } else {
            rc = whisper_full(active_res.ctx, params, pcm.data(), static_cast<int>(req.sample_count));
        }

        if (rc != 0) {
            std::fprintf(stderr, "whisper_full failed for job %u (rc=%d)\n", req.job_id, rc);
            return 7;
        }

        const SegmentAccessor accessor{active_res.ctx, active_state};
        const int n_segments = accessor.n_segments();
        const bool apply_boundary_trim =
            req.kind == RequestKind::Opal &&
            live_meta.has_boundary_context() &&
            live_meta.span_end_ms > live_meta.span_start_ms;
        const whisper_token eot_token = whisper_token_eot(active_res.ctx);
        bool vad_activity_measured = false;
        VadActivity vad_activity;

        int emitted_segments = 0;
        for (int i = 0; i < n_segments; ++i) {
            int64_t seg_t0 = accessor.segment_t0(i);
            int64_t seg_t1 = accessor.segment_t1(i);
            const char* raw_cstr = accessor.segment_text(i);
            std::string seg_text = raw_cstr ? raw_cstr : "";
            const int n_tokens = accessor.n_tokens(i);

            double avg_logprob = 0.0;

            if (apply_boundary_trim) {
                bool token_ts_populated = false;
                if (params.token_timestamps && n_tokens > 0) {
                    for (int t = 0; t < n_tokens; ++t) {
                        const whisper_token_data td = accessor.token_data(i, t);
                        if (td.id >= eot_token) {
                            continue;
                        }
                        if (td.t0 >= 0 && td.t1 >= td.t0 && (td.t0 > 0 || td.t1 > 0 || seg_t1 == 0)) {
                            token_ts_populated = true;
                            break;
                        }
                    }
                }

                if (token_ts_populated) {
                    std::string trimmed_text;
                    double kept_logprob_sum = 0.0;
                    int kept_tokens = 0;
                    int64_t kept_t0 = std::numeric_limits<int64_t>::max();
                    int64_t kept_t1 = std::numeric_limits<int64_t>::min();

                    for (int t = 0; t < n_tokens; ++t) {
                        const whisper_token_data td = accessor.token_data(i, t);
                        if (td.id >= eot_token) {
                            continue;
                        }
                        if (jimaku_whisper::midpoint_in_span_ms(
                                td.t0, td.t1, live_meta.span_start_ms, live_meta.span_end_ms)) {
                            const char* tok_text = accessor.token_text(i, t);
                            if (tok_text) {
                                trimmed_text += tok_text;
                            }
                            kept_logprob_sum += td.plog;
                            ++kept_tokens;
                            kept_t0 = std::min(kept_t0, td.t0);
                            kept_t1 = std::max(kept_t1, td.t1);
                        }
                    }

                    if (kept_tokens == 0 || trimmed_text.empty()) {
                        continue;
                    }
                    seg_text = std::move(trimmed_text);
                    avg_logprob = kept_logprob_sum / static_cast<double>(kept_tokens);
                    seg_t0 = kept_t0;
                    seg_t1 = std::max(kept_t0, kept_t1);
                } else {
                    // Fallback to segment midpoint when token timestamps are not active or not populated.
                    if (!jimaku_whisper::midpoint_in_span_ms(
                            seg_t0, seg_t1, live_meta.span_start_ms, live_meta.span_end_ms)) {
                        continue;
                    }
                    double sum = 0.0;
                    for (int t = 0; t < n_tokens; ++t) {
                        sum += accessor.token_data(i, t).plog;
                    }
                    avg_logprob = n_tokens > 0 ? sum / static_cast<double>(n_tokens) : 0.0;
                }
            } else {
                double sum = 0.0;
                for (int t = 0; t < n_tokens; ++t) {
                    sum += accessor.token_data(i, t).plog;
                }
                avg_logprob = n_tokens > 0 ? sum / static_cast<double>(n_tokens) : 0.0;
            }

            const float no_speech_prob = accessor.segment_no_speech_prob(i);
            jimaku_whisper::NonSpeechEvidence evidence;
            evidence.no_speech_prob = no_speech_prob;
            if (!jimaku_whisper::should_suppress_non_speech_segment(seg_text, no_speech_prob) &&
                vad_probe.ctx &&
                (!params.vad || jimaku_whisper::is_known_silence_hallucination(seg_text))) {
                if (!vad_activity_measured) {
                    vad_activity = measure_vad_activity(
                        vad_probe.ctx, pcm.data(), static_cast<int>(req.sample_count));
                    vad_activity_measured = true;
                }
                evidence = jimaku_whisper::non_speech_evidence_for_segment(
                    no_speech_prob,
                    vad_activity.available,
                    vad_activity.speech_intervals,
                    seg_t0,
                    seg_t1);
            }
            if (jimaku_whisper::should_suppress_non_speech_segment(seg_text, evidence)) {
                continue;
            }
            emit_event(jimaku_whisper::build_segment_event(
                req.job_id,
                req.epoch,
                static_cast<double>(seg_t0) / 100.0,
                static_cast<double>(seg_t1) / 100.0,
                seg_text,
                avg_logprob,
                req.sample_count,
                vocabulary_revision,
                static_cast<int>(tokens.size()),
                prompt_truncated,
                no_speech_prob));
            ++emitted_segments;
        }

        const char* detected_lang = nullptr;
        if (language == "auto") {
            const int lang_id = active_state
                ? whisper_full_lang_id_from_state(active_state)
                : whisper_full_lang_id(active_res.ctx);
            detected_lang = whisper_lang_str(lang_id);
            if (uses_auto_detection && emitted_segments > 0 && detected_lang && detected_lang[0] != '\0') {
                cached_auto_language = detected_lang;
            }
        }
        const char* reported_lang =
            req.kind == RequestKind::Opal && emitted_segments > 0 ? detected_lang : nullptr;
        emit_event(jimaku_whisper::build_chunk_done(req.job_id, emitted_segments, reported_lang ? reported_lang : ""));
    }

    return 0;
}
