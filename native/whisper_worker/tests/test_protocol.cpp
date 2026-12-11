// Standalone C++ protocol unit tests for jimaku-whisper-worker.
// Compiled without whisper.cpp; exercises production protocol.hpp directly.

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <string>
#include <vector>

#include "protocol.hpp"

namespace {

using jimaku_whisper::LiveMetadata;
using jimaku_whisper::RequestHeader;
using jimaku_whisper::RequestKind;
using jimaku_whisper::VocabMetadata;
using jimaku_whisper::build_chunk_done;
using jimaku_whisper::build_decoder_policy_json;
using jimaku_whisper::build_ready_event;
using jimaku_whisper::build_segment_event;
using jimaku_whisper::canonical_draft_model_filename;
using jimaku_whisper::compute_audio_ctx;
using jimaku_whisper::compute_draft_audio_ctx;
using jimaku_whisper::is_valid_utf8;
using jimaku_whisper::json_escape;
using jimaku_whisper::kHeaderSize;
using jimaku_whisper::kLiveFlagBoundaryContext;
using jimaku_whisper::kLiveFlagDraft;
using jimaku_whisper::kLiveFlagUseVad;
using jimaku_whisper::kLiveFlagRedetectLanguage;
using jimaku_whisper::kLiveMetadataSize;
using jimaku_whisper::kMaxPromptBytes;
using jimaku_whisper::kMaxSamples;
using jimaku_whisper::kVocabMetadataSize;
using jimaku_whisper::should_suppress_non_speech_segment;
using jimaku_whisper::should_use_draft_model;
using jimaku_whisper::BoundaryTokenPiece;
using jimaku_whisper::BoundaryTrimResult;
using jimaku_whisper::NonSpeechEvidence;
using jimaku_whisper::boundary_token_timestamps_reliable;
using jimaku_whisper::midpoint_in_span_ms;
using jimaku_whisper::segment_fallback_in_span;
using jimaku_whisper::trim_boundary_tokens_utf8;
using jimaku_whisper::non_speech_evidence_for_segment;
using jimaku_whisper::sibling_model_path;
using jimaku_whisper::SpeechActivityInterval;
using jimaku_whisper::parse_live_metadata;
using jimaku_whisper::parse_request_header;
using jimaku_whisper::parse_vocab_metadata;
using jimaku_whisper::valid_language;
using jimaku_whisper::validate_prompt_bytes;
using jimaku_whisper::validate_sample_count;

int failures = 0;

#define CHECK(cond)                                                         \
    do {                                                                    \
        if (!(cond)) {                                                      \
            std::fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #cond);    \
            ++failures;                                                     \
        }                                                                   \
    } while (0)

void write_u32_le(uint8_t* dst, size_t off, uint32_t v) {
    dst[off + 0] = static_cast<uint8_t>(v & 0xFFu);
    dst[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFFu);
    dst[off + 2] = static_cast<uint8_t>((v >> 16) & 0xFFu);
    dst[off + 3] = static_cast<uint8_t>((v >> 24) & 0xFFu);
}

void write_u64_le(uint8_t* dst, size_t off, uint64_t v) {
    for (size_t i = 0; i < 8; ++i) {
        dst[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
    }
}

void test_headers() {
    uint8_t buf[24] = {'O', 'P', 'A', 'S'};
    write_u32_le(buf, 4, 42);
    write_u32_le(buf, 8, 3);
    write_u32_le(buf, 12, 480000);
    write_u64_le(buf, 16, 1500000000ULL);

    RequestHeader req;
    CHECK(parse_request_header(buf, req));
    CHECK(req.kind == RequestKind::Opas);
    CHECK(req.job_id == 42);
    CHECK(req.epoch == 3);
    CHECK(req.sample_count == 480000);
    CHECK(!req.is_finish());
    CHECK(validate_sample_count(req.sample_count));
    CHECK(req.start_ns == 1500000000ULL);

    // OPAT
    buf[3] = 'T';
    CHECK(parse_request_header(buf, req));
    CHECK(req.kind == RequestKind::Opat);
    CHECK(req.job_id == 42);
    CHECK(req.epoch == 3);
    CHECK(req.sample_count == 480000);
    CHECK(req.start_ns == 1500000000ULL);

    // OPAL
    buf[3] = 'L';
    CHECK(parse_request_header(buf, req));
    CHECK(req.kind == RequestKind::Opal);
    CHECK(req.job_id == 42);
    CHECK(req.epoch == 3);
    CHECK(req.sample_count == 480000);
    CHECK(req.start_ns == 1500000000ULL);

    // Invalid magic rejected
    buf[0] = 'X';
    CHECK(!parse_request_header(buf, req));
    CHECK(req.kind == RequestKind::Invalid);

    // Unknown 4th byte rejected
    buf[0] = 'O';
    buf[3] = 'Z';
    CHECK(!parse_request_header(buf, req));
    CHECK(req.kind == RequestKind::Invalid);

    // Sample count over cap flagged by validate_sample_count
    buf[3] = 'S';
    write_u32_le(buf, 12, kMaxSamples + 1);
    CHECK(parse_request_header(buf, req));
    CHECK(!validate_sample_count(req.sample_count));

    // Graceful finish sentinel: sample_count == 0
    write_u32_le(buf, 12, 0);
    CHECK(parse_request_header(buf, req));
    CHECK(req.is_finish());
    CHECK(validate_sample_count(req.sample_count));
}

void test_vocab_and_live_metadata() {
    uint8_t vocab_buf[8] = {};
    write_u32_le(vocab_buf, 0, 7);
    write_u32_le(vocab_buf, 4, 128);
    VocabMetadata vm;
    CHECK(parse_vocab_metadata(vocab_buf, vm));
    CHECK(vm.revision == 7);
    CHECK(vm.prompt_len == 128);

    // Boundary: exact max prompt length accepted
    write_u32_le(vocab_buf, 4, kMaxPromptBytes);
    CHECK(parse_vocab_metadata(vocab_buf, vm));
    CHECK(vm.prompt_len == kMaxPromptBytes);

    // Over max prompt length rejected
    write_u32_le(vocab_buf, 4, kMaxPromptBytes + 1);
    CHECK(!parse_vocab_metadata(vocab_buf, vm));

    // LiveMetadata (24 bytes LE)
    uint8_t live_buf[24] = {};
    const uint32_t flags = kLiveFlagDraft | kLiveFlagBoundaryContext | kLiveFlagUseVad | kLiveFlagRedetectLanguage;
    write_u32_le(live_buf, 0, flags);
    write_u32_le(live_buf, 4, 512);
    write_u32_le(live_buf, 8, 1200);
    write_u32_le(live_buf, 12, 6400);
    write_u32_le(live_buf, 16, 64);
    write_u32_le(live_buf, 20, 0);

    LiveMetadata lm;
    CHECK(parse_live_metadata(live_buf, lm));
    CHECK(lm.flags == flags);
    CHECK(lm.is_draft());
    CHECK(lm.has_boundary_context());
    CHECK(lm.use_vad());
    CHECK(lm.redetect_language());
    CHECK(lm.audio_ctx_hint == 512);
    CHECK(lm.span_start_ms == 1200);
    CHECK(lm.span_end_ms == 6400);
    CHECK(lm.prompt_len == 64);
    CHECK(lm.reserved == 0);
    CHECK(should_use_draft_model(RequestKind::Opal, lm, true));
    CHECK(!should_use_draft_model(RequestKind::Opal, lm, false));
    CHECK(!should_use_draft_model(RequestKind::Opat, lm, true));
    CHECK(!should_use_draft_model(RequestKind::Opas, lm, true));

    // Non-draft without VAD
    write_u32_le(live_buf, 0, kLiveFlagBoundaryContext);
    CHECK(parse_live_metadata(live_buf, lm));
    CHECK(!lm.is_draft());
    CHECK(lm.has_boundary_context());
    CHECK(!lm.use_vad());
    CHECK(!lm.redetect_language());
    CHECK(!should_use_draft_model(RequestKind::Opal, lm, true));

    // Over max prompt length rejected
    write_u32_le(live_buf, 16, kMaxPromptBytes + 1);
    CHECK(!parse_live_metadata(live_buf, lm));

    // Prompt validation: NUL byte rejected, valid UTF-8 accepted, oversize rejected
    CHECK(validate_prompt_bytes("Whisper, Metal, \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e"));
    std::string with_nul = "abc";
    with_nul.push_back('\0');
    with_nul += "def";
    CHECK(!validate_prompt_bytes(with_nul));
    CHECK(validate_prompt_bytes(std::string(kMaxPromptBytes, 'a')));
    CHECK(!validate_prompt_bytes(std::string(kMaxPromptBytes + 1, 'a')));
}

void test_draft_model_resolution() {
    CHECK(canonical_draft_model_filename("tiny") == "ggml-tiny-q5_1.bin");
    CHECK(canonical_draft_model_filename("tiny-q5_1") == "ggml-tiny-q5_1.bin");
    CHECK(canonical_draft_model_filename("base") == "ggml-base-q5_1.bin");
    CHECK(canonical_draft_model_filename("base-q5_1") == "ggml-base-q5_1.bin");
    CHECK(canonical_draft_model_filename("small") == "ggml-small-q5_1.bin");
    CHECK(canonical_draft_model_filename("small-q5_1") == "ggml-small-q5_1.bin");
    CHECK(canonical_draft_model_filename("custom.bin") == "custom.bin");
    CHECK(canonical_draft_model_filename("unknown") == "");
    CHECK(canonical_draft_model_filename("models/base.bin") == "");

    CHECK(sibling_model_path("/models/ggml-large.bin", "ggml-base-q5_1.bin") ==
          "/models/ggml-base-q5_1.bin");
    CHECK(sibling_model_path("ggml-large.bin", "ggml-base-q5_1.bin") == "ggml-base-q5_1.bin");
    CHECK(sibling_model_path("/models/", "custom.bin") == "/models/custom.bin");
}

void test_compute_draft_audio_ctx() {
    // Explicit hint clamped to [256, 1500]
    CHECK(compute_draft_audio_ctx(16000, 1) == 256);
    CHECK(compute_draft_audio_ctx(16000, 128) == 256);
    CHECK(compute_draft_audio_ctx(16000, 256) == 256);
    CHECK(compute_draft_audio_ctx(16000, 512) == 512);
    CHECK(compute_draft_audio_ctx(16000, 1500) == 1500);
    CHECK(compute_draft_audio_ctx(16000, 2000) == 1500);

    // Auto mode (hint == 0):
    // 0s -> ceil(0) + 96 = 96 -> round64 = 128 -> clamped to 256
    CHECK(compute_draft_audio_ctx(0, 0) == 256);
    // 1.0s -> ceil(50) + 96 = 146 -> round64 = 192 -> clamped to 256
    CHECK(compute_draft_audio_ctx(16000, 0) == 256);
    // 3.0s -> ceil(150) + 96 = 246 -> round64 = 256
    CHECK(compute_draft_audio_ctx(48000, 0) == 256);
    // 4.0s -> ceil(200) + 96 = 296 -> round64 = 320
    CHECK(compute_draft_audio_ctx(64000, 0) == 320);
    // 10.0s -> ceil(500) + 96 = 596 -> round64 = 640
    CHECK(compute_draft_audio_ctx(160000, 0) == 640);
    // 26.8s -> ceil(1340) + 96 = 1436 -> round64 = 1472 (< 1500)
    CHECK(compute_draft_audio_ctx(428800, 0) == 1472);
    // 28.0s -> ceil(1400) + 96 = 1496 -> round64 = 1536 (>= 1500 -> 0)
    CHECK(compute_draft_audio_ctx(448000, 0) == 0);
    // 30.0s -> ceil(1500) + 96 = 1596 -> round64 = 1600 (>= 1500 -> 0)
    CHECK(compute_draft_audio_ctx(480000, 0) == 0);

    // Effective policy: drafts use the dynamic context, finals always use full context.
    CHECK(compute_audio_ctx(64000, 0, true) == 320);
    CHECK(compute_audio_ctx(64000, 512, true) == 512);
    CHECK(compute_audio_ctx(64000, 0, false) == 0);
    CHECK(compute_audio_ctx(64000, 512, false) == 0);
    CHECK(compute_audio_ctx(480000, 0, false) == 0);
}

void test_boundary_midpoint() {
    // 100 cs = 1000 ms, 200 cs = 2000 ms -> midpoint = 1500 ms
    CHECK(midpoint_in_span_ms(100, 200, 1000, 2000));
    CHECK(midpoint_in_span_ms(100, 200, 1500, 2000));
    CHECK(!midpoint_in_span_ms(100, 200, 1000, 1500));
    CHECK(!midpoint_in_span_ms(100, 200, 1501, 2000));
    CHECK(!midpoint_in_span_ms(100, 200, 500, 1499));
}


void test_utf8_safe_boundary_trimming() {
    // UTF-8 for 虚 is e8 99 9a. Split it across two token pieces; token-level
    // midpoint selection alone would keep only the leading byte at a 1.5 s cut.
    const std::vector<BoundaryTokenPiece> split_character{
        {"\xe8", 100, 140, -0.2},
        {"\x99\x9a", 140, 180, -0.3},
        {"構", 180, 220, -0.1},
    };
    BoundaryTrimResult trimmed;
    CHECK(boundary_token_timestamps_reliable(split_character));
    CHECK(trim_boundary_tokens_utf8(split_character, 1000, 1500, trimmed));
    CHECK(trimmed.text == "虚");
    CHECK(trimmed.kept_token_count == 2);
    CHECK(trimmed.t0_cs == 100);
    CHECK(trimmed.t1_cs == 180);
    CHECK(std::abs(trimmed.avg_logprob - (-0.25)) < 1e-9);

    // When the whole character's combined midpoint belongs to the next span,
    // no partial byte sequence may be emitted in this span.
    CHECK(trim_boundary_tokens_utf8(split_character, 1000, 1300, trimmed));
    CHECK(trimmed.text.empty());
    CHECK(trimmed.kept_token_count == 0);

    const std::vector<BoundaryTokenPiece> invalid{
        {"\xe8", 100, 140, 0.0},
        {"x", 140, 180, 0.0},
    };
    CHECK(!trim_boundary_tokens_utf8(invalid, 1000, 2000, trimmed));
    CHECK(!is_valid_utf8(invalid[0].text + invalid[1].text));
    CHECK(is_valid_utf8(split_character[0].text + split_character[1].text + split_character[2].text));

    const std::vector<BoundaryTokenPiece> missing_timestamps{
        {"あ", -1, 20, 0.0},
        {"い", 20, 40, 0.0},
    };
    CHECK(!boundary_token_timestamps_reliable(missing_timestamps));
    const std::vector<BoundaryTokenPiece> flat_timestamps{
        {"あ", 20, 20, 0.0},
        {"い", 20, 20, 0.0},
    };
    CHECK(!boundary_token_timestamps_reliable(flat_timestamps));
}

void test_clean_pause_boundary_spans_partition_tokens_without_loss() {
    // Tokens before and after a 200 ms silent pause at 2.0 s must be emitted
    // exactly once across the neighboring half-open ownership spans.
    const std::vector<BoundaryTokenPiece> pieces{
        {"前", 100, 130, -0.1},
        {"の", 130, 160, -0.1},
        {"語", 160, 180, -0.1},
        {"次", 200, 230, -0.1},
        {"の", 230, 260, -0.1},
        {"語", 260, 280, -0.1},
    };
    BoundaryTrimResult left;
    BoundaryTrimResult right;
    CHECK(trim_boundary_tokens_utf8(pieces, 0, 2000, left));
    CHECK(trim_boundary_tokens_utf8(pieces, 2000, 4000, right));
    CHECK(left.text == "前の語");
    CHECK(right.text == "次の語");
    CHECK(left.text + right.text == "前の語次の語");
    CHECK(left.kept_token_count == 3);
    CHECK(right.kept_token_count == 3);
}

void test_segment_fallback_requires_majority_overlap() {
    // Normal fallback: the segment midpoint is owned by this span and most of
    // the segment is inside it.
    CHECK(segment_fallback_in_span(100, 200, 1000, 2000));
    // Exact end midpoints belong to the next half-open span, not both sides.
    CHECK(!segment_fallback_in_span(150, 250, 1000, 2000));
    CHECK(segment_fallback_in_span(150, 250, 2000, 3000));
    // A long segment whose midpoint is technically inside a small span but
    // whose audio mostly belongs elsewhere must not be copied wholesale.
    CHECK(!segment_fallback_in_span(0, 200, 1000, 1100));
    CHECK(!segment_fallback_in_span(-1, 200, 1000, 2000));
    CHECK(!segment_fallback_in_span(100, 100, 1000, 2000));
}

void test_segment_scoped_vad_evidence() {
    const auto nearly = [](double actual, double expected) {
        return std::abs(actual - expected) < 1e-9;
    };

    // A genuine two-second closing phrase inside a longer request is judged
    // against its own candidate span, not diluted by the surrounding request.
    const std::vector<SpeechActivityInterval> genuine_activity{{600, 800}};
    const NonSpeechEvidence genuine = non_speech_evidence_for_segment(
        0.0f, true, genuine_activity, 600, 800);
    CHECK(nearly(genuine.vad_speech_coverage, 1.0));
    CHECK(nearly(genuine.vad_max_contiguous_speech_s, 2.0));
    CHECK(!should_suppress_non_speech_segment("ご視聴ありがとうございました", genuine));

    // Strong speech elsewhere in the request must not protect a hallucinated
    // candidate segment whose own span has no overlapping speech activity.
    const std::vector<SpeechActivityInterval> elsewhere_activity{{0, 500}};
    const NonSpeechEvidence hallucination = non_speech_evidence_for_segment(
        0.0f, true, elsewhere_activity, 800, 900);
    CHECK(nearly(hallucination.vad_speech_coverage, 0.0));
    CHECK(nearly(hallucination.vad_max_contiguous_speech_s, 0.0));
    CHECK(should_suppress_non_speech_segment("ご視聴ありがとうございました", hallucination));

    // Overlaps are clipped to the candidate span.
    const std::vector<SpeechActivityInterval> partial_activity{{550, 700}};
    const NonSpeechEvidence partial = non_speech_evidence_for_segment(
        0.0f, true, partial_activity, 600, 800);
    CHECK(nearly(partial.vad_speech_coverage, 0.5));
    CHECK(nearly(partial.vad_max_contiguous_speech_s, 1.0));
    CHECK(!should_suppress_non_speech_segment("ご視聴ありがとうございました", partial));

    // Overlapping VAD intervals form one contiguous support interval without
    // double-counting coverage.
    const std::vector<SpeechActivityInterval> overlapping_activity{{0, 150}, {100, 200}};
    const NonSpeechEvidence overlapping = non_speech_evidence_for_segment(
        0.0f, true, overlapping_activity, 0, 200);
    CHECK(nearly(overlapping.vad_speech_coverage, 1.0));
    CHECK(nearly(overlapping.vad_max_contiguous_speech_s, 2.0));
}

void test_non_speech_segment_suppression() {
    // Strong decoder no-speech evidence suppresses hallucinated text generically.
    // The text itself is never sufficient evidence; the same words during actual
    // speech must remain visible.
    CHECK(should_suppress_non_speech_segment("ご視聴ありがとうございました", 0.95f));
    CHECK(should_suppress_non_speech_segment("はい", 0.95f));
    CHECK(should_suppress_non_speech_segment(
        "ご視聴ありがとうございました。次回も見てください", 0.95f));
    CHECK(!should_suppress_non_speech_segment("ご視聴ありがとうございました", 0.20f));
    CHECK(!should_suppress_non_speech_segment("はい", 0.20f));
    CHECK(should_suppress_non_speech_segment("ん", 0.90f));
    CHECK(!should_suppress_non_speech_segment("ん", 0.50f));

    // large-v3-turbo does not produce useful no_speech_prob values. For a small
    // set of whole-segment canned closing phrases, use independent Silero speech
    // activity as evidence: sparse or very short speech-like activity means the
    // confident canned phrase is a noise hallucination.
    NonSpeechEvidence no_speech_activity{0.0f, true, 0.0, 0.0};
    CHECK(should_suppress_non_speech_segment("はい", no_speech_activity));
    CHECK(should_suppress_non_speech_segment("こんにちは", no_speech_activity));

    NonSpeechEvidence weak_noise{0.0f, true, 0.04, 0.18};
    CHECK(should_suppress_non_speech_segment("ご視聴ありがとうございました", weak_noise));
    CHECK(should_suppress_non_speech_segment(" ご視聴ありがとうございました。\n", weak_noise));
    CHECK(should_suppress_non_speech_segment("ご清聴ありがとうございます", weak_noise));

    // Continuous speech evidence preserves the same sentence when somebody really
    // says it, and embedded uses are never removed.
    NonSpeechEvidence continuous_speech{0.0f, true, 0.72, 2.40};
    CHECK(!should_suppress_non_speech_segment("ご視聴ありがとうございました", continuous_speech));
    CHECK(!should_suppress_non_speech_segment(
        "ご視聴ありがとうございました。次回も見てください", weak_noise));
    CHECK(!should_suppress_non_speech_segment("こんにちは", weak_noise));

    // Without independent speech activity, do not use the canned phrase as a
    // standalone blacklist entry.
    NonSpeechEvidence no_vad{0.0f, false, 0.0, 0.0};
    CHECK(!should_suppress_non_speech_segment("ご視聴ありがとうございました", no_vad));
}

void test_json_escaping_and_events() {
    CHECK(valid_language("ja"));
    CHECK(valid_language("en"));
    CHECK(valid_language("auto"));
    CHECK(!valid_language("fr"));
    CHECK(!valid_language(""));

    CHECK(json_escape("a\"b") == "a\\\"b");
    CHECK(json_escape("back\\slash") == "back\\\\slash");
    CHECK(json_escape("line\nfeed\rcarriage\ttab") == "line\\nfeed\\rcarriage\\ttab");
    CHECK(json_escape("\b\f") == "\\b\\f");
    std::string ctrl;
    ctrl.push_back('\x01');
    ctrl.push_back('\x1f');
    CHECK(json_escape(ctrl) == "\\u0001\\u001f");
    CHECK(json_escape("utf8 \xe3\x81\x82\xe3\x81\x84") == "utf8 \xe3\x81\x82\xe3\x81\x84");

    // Ready event
    const std::string policy = build_decoder_policy_json("ja", true, true);
    const std::string ready = build_ready_event(true, true, policy);
    CHECK(ready.find("\"type\":\"ready\"") != std::string::npos);
    CHECK(ready.find("\"gpu\":true") != std::string::npos);
    CHECK(ready.find("\"vocabulary_protocol\":1") != std::string::npos);
    CHECK(ready.find("\"live_protocol\":1") != std::string::npos);
    CHECK(ready.find("\"backend\":\"whisper.cpp\"") != std::string::npos);
    CHECK(ready.find("\"vad_loaded\":true") != std::string::npos);
    CHECK(ready.find("\"draft_model_loaded\":false") != std::string::npos);
    CHECK(ready.find("\"decoder_policy\":{") != std::string::npos);
    CHECK(ready.find("\"flash_attn\":true") != std::string::npos);

    const std::string ready_cpu =
        build_ready_event(false, false, build_decoder_policy_json("en", false, false), true);
    CHECK(ready_cpu.find("\"gpu\":false") != std::string::npos);
    CHECK(ready_cpu.find("\"vad_loaded\":false") != std::string::npos);
    CHECK(ready_cpu.find("\"draft_model_loaded\":true") != std::string::npos);
    CHECK(ready_cpu.find("\"language\":\"en\"") != std::string::npos);
    CHECK(ready_cpu.find("\"flash_attn\":false") != std::string::npos);

    // Segment event with timestamp clamping
    const std::string clipped =
        build_segment_event(4, 2, -0.25, 29.98, "hello \"world\"\n\xe3\x81\x82", -0.25, 464000, 9, 12, true, 0.9165);
    CHECK(clipped.find("\"type\":\"segment\"") != std::string::npos);
    CHECK(clipped.find("\"job_id\":4") != std::string::npos);
    CHECK(clipped.find("\"epoch\":2") != std::string::npos);
    CHECK(clipped.find("\"start_s\":0.000000") != std::string::npos);
    CHECK(clipped.find("\"end_s\":29.000000") != std::string::npos);
    CHECK(clipped.find("\"raw_text\":\"hello \\\"world\\\"\\n\xe3\x81\x82\"") != std::string::npos);
    CHECK(clipped.find("\"avg_logprob\":-0.2500") != std::string::npos);
    CHECK(clipped.find("\"no_speech_prob\":0.9165") != std::string::npos);
    CHECK(clipped.find("\"worker_raw_start_s\":-0.250000") != std::string::npos);
    CHECK(clipped.find("\"worker_raw_end_s\":29.980000") != std::string::npos);
    CHECK(clipped.find("\"chunk_duration_s\":29.000000") != std::string::npos);
    CHECK(clipped.find("\"vocabulary_revision\":9") != std::string::npos);
    CHECK(clipped.find("\"prompt_tokens\":12") != std::string::npos);
    CHECK(clipped.find("\"prompt_truncated\":true") != std::string::npos);
    CHECK(clipped.find("\"timestamp_bounds_clipped\":true") != std::string::npos);

    // Segment event within bounds
    const std::string unclipped =
        build_segment_event(5, 0, 1.25, 28.5, "unchanged", -0.1, 480000, 0, 0, false);
    CHECK(unclipped.find("\"start_s\":1.250000") != std::string::npos);
    CHECK(unclipped.find("\"end_s\":28.500000") != std::string::npos);
    CHECK(unclipped.find("\"timestamp_bounds_clipped\":false") != std::string::npos);
    CHECK(unclipped.find("\"prompt_truncated\":false") != std::string::npos);

    // Padding beyond chunk duration
    const std::string padding =
        build_segment_event(6, 0, 29.5, 29.98, "pad", -0.5, 464000);
    CHECK(padding.find("\"start_s\":29.000000") != std::string::npos);
    CHECK(padding.find("\"end_s\":29.000000") != std::string::npos);
    CHECK(padding.find("\"timestamp_bounds_clipped\":true") != std::string::npos);

    // Non-finite numbers do not produce NaN/Inf in JSON
    const double nan_val = std::numeric_limits<double>::quiet_NaN();
    const std::string nan_seg =
        build_segment_event(7, 1, nan_val, nan_val, "safe", nan_val, 16000);
    CHECK(nan_seg.find("nan") == std::string::npos);
    CHECK(nan_seg.find("NaN") == std::string::npos);
    CHECK(nan_seg.find("inf") == std::string::npos);
    CHECK(nan_seg.find("\"timestamp_bounds_clipped\":true") != std::string::npos);

    // chunk_done event
    CHECK(build_chunk_done(42, 0) == "{\"type\":\"chunk_done\",\"job_id\":42,\"segments\":0}");
    CHECK(build_chunk_done(42, 3) == "{\"type\":\"chunk_done\",\"job_id\":42,\"segments\":3}");
    CHECK(build_chunk_done(42, 3, "ja") == "{\"type\":\"chunk_done\",\"job_id\":42,\"segments\":3,\"language\":\"ja\"}");
}

}  // namespace

static_assert(kHeaderSize == 24, "wire header must be exactly 24 bytes");
static_assert(kVocabMetadataSize == 8, "OPAT metadata must be exactly 8 bytes");
static_assert(kLiveMetadataSize == 24, "OPAL metadata must be exactly 24 bytes");

int main() {
    test_headers();
    test_vocab_and_live_metadata();
    test_draft_model_resolution();
    test_compute_draft_audio_ctx();
    test_boundary_midpoint();
    test_utf8_safe_boundary_trimming();
    test_clean_pause_boundary_spans_partition_tokens_without_loss();
    test_segment_fallback_requires_majority_overlap();
    test_segment_scoped_vad_evidence();
    test_non_speech_segment_suppression();
    test_json_escaping_and_events();

    if (failures == 0) {
        std::fprintf(stderr, "all whisper worker protocol tests passed\n");
        return 0;
    }
    std::fprintf(stderr, "%d protocol test(s) failed\n", failures);
    return 1;
}
