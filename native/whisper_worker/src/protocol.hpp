#pragma once

// Shared wire protocol for jimaku-whisper-worker and its unit tests.
//
// All stdin requests start with a 24-byte little-endian header '<4sIIIQ':
//   magic[4], job_id: u32, epoch: u32, sample_count: u32 (max 480000), start_ns: u64
//   sample_count == 0 is the graceful finish sentinel; > kMaxSamples is fatal.
//
// Supported magics:
//   OPAS: header + sample_count LE float32 PCM samples.
//   OPAT: header + revision: u32 + prompt_len: u32 (<= 4096) + UTF-8 prompt (no NUL) + PCM.
//   OPAL: header + 24-byte LE LiveMetadata + UTF-8 prompt (no NUL) + PCM.
//
// Responses are JSONL lines on stdout: ready / segment / chunk_done.

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iomanip>
#include <locale>
#include <limits>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace jimaku_whisper {

inline constexpr char kMagicOpas[4] = {'O', 'P', 'A', 'S'};
inline constexpr char kMagicOpat[4] = {'O', 'P', 'A', 'T'};
inline constexpr char kMagicOpal[4] = {'O', 'P', 'A', 'L'};

inline constexpr uint32_t kSampleRate = 16000;
inline constexpr uint32_t kMaxSamples = 480000;   // 30 s @ 16 kHz
inline constexpr uint32_t kMaxPromptBytes = 4096;
inline constexpr int kVocabularyTokenCap = 192;

inline constexpr size_t kHeaderSize = 24;         // '<4sIIIQ'
inline constexpr size_t kVocabMetadataSize = 8;   // '<II'
inline constexpr size_t kLiveMetadataSize = 24;   // '<IIIIII'

inline constexpr uint32_t kLiveFlagDraft = 1u << 0;
inline constexpr uint32_t kLiveFlagBoundaryContext = 1u << 1;
inline constexpr uint32_t kLiveFlagUseVad = 1u << 2;
inline constexpr uint32_t kLiveFlagRedetectLanguage = 1u << 3;

inline constexpr uint32_t kMinAudioCtx = 256;
inline constexpr uint32_t kMaxAudioCtx = 1500;

enum class RequestKind {
    Invalid = 0,
    Opas,
    Opat,
    Opal,
};

struct RequestHeader {
    RequestKind kind = RequestKind::Invalid;
    uint32_t job_id = 0;
    uint32_t epoch = 0;
    uint32_t sample_count = 0;
    uint64_t start_ns = 0;

    bool is_finish() const { return sample_count == 0; }
};

struct VocabMetadata {
    uint32_t revision = 0;
    uint32_t prompt_len = 0;
};

struct LiveMetadata {
    uint32_t flags = 0;
    uint32_t audio_ctx_hint = 0;
    uint32_t span_start_ms = 0;
    uint32_t span_end_ms = 0;
    uint32_t prompt_len = 0;
    uint32_t reserved = 0;

    bool is_draft() const { return (flags & kLiveFlagDraft) != 0; }
    bool has_boundary_context() const { return (flags & kLiveFlagBoundaryContext) != 0; }
    bool use_vad() const { return (flags & kLiveFlagUseVad) != 0; }
    bool redetect_language() const { return (flags & kLiveFlagRedetectLanguage) != 0; }
};


inline constexpr float kNonSpeechSuppressionThreshold = 0.90f;
inline constexpr double kKnownHallucinationMaxVadCoverage = 0.35;
inline constexpr double kKnownHallucinationMinContinuousSpeechS = 0.80;

struct NonSpeechEvidence {
    float no_speech_prob = 0.0f;
    bool vad_available = false;
    double vad_speech_coverage = 1.0;
    double vad_max_contiguous_speech_s = 10.0;
};

struct SpeechActivityInterval {
    int64_t t0_cs = 0;
    int64_t t1_cs = 0;
};

inline NonSpeechEvidence non_speech_evidence_for_segment(
    float no_speech_prob,
    bool vad_available,
    const std::vector<SpeechActivityInterval>& vad_intervals,
    int64_t segment_t0_cs,
    int64_t segment_t1_cs) {
    NonSpeechEvidence evidence;
    evidence.no_speech_prob = no_speech_prob;
    evidence.vad_available = vad_available;
    if (!vad_available) {
        return evidence;
    }

    const double segment_duration_s = static_cast<double>(segment_t1_cs - segment_t0_cs) / 100.0;
    if (segment_duration_s <= 0.0) {
        evidence.vad_speech_coverage = 0.0;
        evidence.vad_max_contiguous_speech_s = 0.0;
        return evidence;
    }

    std::vector<std::pair<double, double>> overlaps;
    overlaps.reserve(vad_intervals.size());
    for (const SpeechActivityInterval& interval : vad_intervals) {
        const int64_t start_cs = std::max(interval.t0_cs, segment_t0_cs);
        const int64_t end_cs = std::min(interval.t1_cs, segment_t1_cs);
        if (end_cs > start_cs) {
            overlaps.emplace_back(static_cast<double>(start_cs) / 100.0,
                                  static_cast<double>(end_cs) / 100.0);
        }
    }
    std::sort(overlaps.begin(), overlaps.end());

    double speech_seconds = 0.0;
    double max_contiguous_seconds = 0.0;
    double active_start = 0.0;
    double active_end = 0.0;
    bool active = false;
    const auto flush_active = [&] {
        if (!active) {
            return;
        }
        const double duration = active_end - active_start;
        speech_seconds += duration;
        max_contiguous_seconds = std::max(max_contiguous_seconds, duration);
        active = false;
    };

    for (const auto& [start, end] : overlaps) {
        if (active && start <= active_end) {
            active_end = std::max(active_end, end);
            continue;
        }
        flush_active();
        active = true;
        active_start = start;
        active_end = end;
    }
    flush_active();

    evidence.vad_speech_coverage = std::clamp(speech_seconds / segment_duration_s, 0.0, 1.0);
    evidence.vad_max_contiguous_speech_s = max_contiguous_seconds;
    return evidence;
}

inline bool starts_with(const std::string& text, const std::string& prefix) {
    return text.size() >= prefix.size() && text.compare(0, prefix.size(), prefix) == 0;
}

inline bool ends_with(const std::string& text, const std::string& suffix) {
    return text.size() >= suffix.size() &&
           text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

inline std::string normalize_canned_hallucination(const std::string& text) {
    std::string out;
    out.reserve(text.size());
    for (size_t i = 0; i < text.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(text[i]);
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            continue;
        }
        if (c == 0xE3 && i + 2 < text.size() &&
            static_cast<unsigned char>(text[i + 1]) == 0x80 &&
            static_cast<unsigned char>(text[i + 2]) == 0x80) {
            i += 2;  // U+3000 ideographic space
            continue;
        }
        out.push_back(c < 0x80 ? static_cast<char>(std::tolower(c)) : static_cast<char>(c));
    }

    static constexpr const char* kPunctuation[] = {
        ".", ",", "!", "?", "\xE3\x80\x81", "\xE3\x80\x82", "\xEF\xBC\x81", "\xEF\xBC\x9F", "\xE2\x80\xA6",
    };
    bool changed = true;
    while (changed && !out.empty()) {
        changed = false;
        for (const char* punctuation : kPunctuation) {
            const std::string mark(punctuation);
            if (starts_with(out, mark)) {
                out.erase(0, mark.size());
                changed = true;
            }
            if (!out.empty() && ends_with(out, mark)) {
                out.erase(out.size() - mark.size());
                changed = true;
            }
        }
    }
    return out;
}

inline bool is_known_silence_hallucination(const std::string& text) {
    static constexpr const char* kKnownPhrases[] = {
        "ご視聴ありがとうございました",
        "ご視聴ありがとうございます",
        "最後までご視聴ありがとうございました",
        "最後までご視聴ありがとうございます",
        "ご清聴ありがとうございました",
        "ご清聴ありがとうございます",
        "チャンネル登録お願いします",
        "チャンネル登録をお願いします",
        "また次の動画でお会いしましょう",
        "thankyouforwatching",
        "thanksforwatching",
    };
    const std::string normalized = normalize_canned_hallucination(text);
    if (normalized.empty()) {
        return false;
    }
    for (const char* phrase : kKnownPhrases) {
        if (normalized == phrase) {
            return true;
        }
    }
    return false;
}

inline bool should_suppress_non_speech_segment(const std::string& text, float no_speech_prob) {
    if (!std::isfinite(no_speech_prob) || no_speech_prob < kNonSpeechSuppressionThreshold) {
        return false;
    }
    return text.find_first_not_of(" \t\r\n") != std::string::npos;
}

inline bool should_suppress_non_speech_segment(const std::string& text,
                                               const NonSpeechEvidence& evidence) {
    if (should_suppress_non_speech_segment(text, evidence.no_speech_prob)) {
        return true;
    }
    if (!evidence.vad_available) {
        return false;
    }
    if (evidence.vad_speech_coverage <= 0.0) {
        return text.find_first_not_of(" \t\r\n") != std::string::npos;
    }
    if (!is_known_silence_hallucination(text)) {
        return false;
    }
    return evidence.vad_speech_coverage < kKnownHallucinationMaxVadCoverage ||
           evidence.vad_max_contiguous_speech_s < kKnownHallucinationMinContinuousSpeechS;
}

inline bool should_use_draft_model(RequestKind kind,
                                   const LiveMetadata& live_meta,
                                   bool draft_model_loaded) {
    return kind == RequestKind::Opal && live_meta.is_draft() && draft_model_loaded;
}

inline uint32_t read_u32_le(const uint8_t* buf, size_t off) {
    return static_cast<uint32_t>(buf[off]) |
           (static_cast<uint32_t>(buf[off + 1]) << 8) |
           (static_cast<uint32_t>(buf[off + 2]) << 16) |
           (static_cast<uint32_t>(buf[off + 3]) << 24);
}

inline uint64_t read_u64_le(const uint8_t* buf, size_t off) {
    const uint64_t lo = static_cast<uint64_t>(read_u32_le(buf, off));
    const uint64_t hi = static_cast<uint64_t>(read_u32_le(buf, off + 4));
    return lo | (hi << 32);
}

inline bool valid_language(const std::string& language) {
    return language == "ja" || language == "en" || language == "auto";
}

inline bool has_bin_suffix(const std::string& name) {
    return name.size() >= 4 && name.compare(name.size() - 4, 4, ".bin") == 0;
}

inline std::string canonical_draft_model_filename(const std::string& spec) {
    if (spec == "tiny" || spec == "tiny-q5_1") {
        return "ggml-tiny-q5_1.bin";
    }
    if (spec == "base" || spec == "base-q5_1") {
        return "ggml-base-q5_1.bin";
    }
    if (spec == "small" || spec == "small-q5_1") {
        return "ggml-small-q5_1.bin";
    }
    if (spec.find('/') == std::string::npos && has_bin_suffix(spec)) {
        return spec;
    }
    return "";
}

inline std::string sibling_model_path(const std::string& final_model_path,
                                      const std::string& filename) {
    const size_t slash = final_model_path.find_last_of('/');
    if (slash == std::string::npos) {
        return filename;
    }
    return final_model_path.substr(0, slash + 1) + filename;
}

inline bool validate_sample_count(uint32_t sample_count) {
    return sample_count <= kMaxSamples;
}

inline bool validate_prompt_bytes(const std::string& prompt) {
    return prompt.size() <= kMaxPromptBytes && prompt.find('\0') == std::string::npos;
}

// Explicit little-endian decode of a 24-byte request header.
// Returns true iff the magic is OPAS, OPAT, or OPAL.
// Caller must separately check `out.is_finish()` and `validate_sample_count(out.sample_count)`.
inline bool parse_request_header(const uint8_t* buf, RequestHeader& out) {
    if (std::memcmp(buf, kMagicOpas, 4) == 0) {
        out.kind = RequestKind::Opas;
    } else if (std::memcmp(buf, kMagicOpat, 4) == 0) {
        out.kind = RequestKind::Opat;
    } else if (std::memcmp(buf, kMagicOpal, 4) == 0) {
        out.kind = RequestKind::Opal;
    } else {
        out = RequestHeader{};
        return false;
    }
    out.job_id = read_u32_le(buf, 4);
    out.epoch = read_u32_le(buf, 8);
    out.sample_count = read_u32_le(buf, 12);
    out.start_ns = read_u64_le(buf, 16);
    return true;
}

// Decode 8-byte OPAT metadata. Returns false if prompt_len exceeds kMaxPromptBytes.
inline bool parse_vocab_metadata(const uint8_t* buf, VocabMetadata& out) {
    out.revision = read_u32_le(buf, 0);
    out.prompt_len = read_u32_le(buf, 4);
    return out.prompt_len <= kMaxPromptBytes;
}

// Decode 24-byte OPAL metadata. Returns false if prompt_len exceeds kMaxPromptBytes.
inline bool parse_live_metadata(const uint8_t* buf, LiveMetadata& out) {
    out.flags = read_u32_le(buf, 0);
    out.audio_ctx_hint = read_u32_le(buf, 4);
    out.span_start_ms = read_u32_le(buf, 8);
    out.span_end_ms = read_u32_le(buf, 12);
    out.prompt_len = read_u32_le(buf, 16);
    out.reserved = read_u32_le(buf, 20);
    return out.prompt_len <= kMaxPromptBytes;
}

// Compute audio_ctx for OPAL draft decoding.
// If hint > 0, clamp to [256, 1500].
// Otherwise, compute frames = ceil((sample_count / 16000.0) * 50.0) + 96,
// round up to a multiple of 64, clamp lower bound to 256, and return 0 if >= 1500
// so whisper uses full audio context.
inline int compute_draft_audio_ctx(uint32_t sample_count, uint32_t hint) {
    if (hint > 0) {
        return static_cast<int>(std::clamp<uint32_t>(hint, kMinAudioCtx, kMaxAudioCtx));
    }
    const double duration_s = static_cast<double>(sample_count) / static_cast<double>(kSampleRate);
    const int frames = static_cast<int>(std::ceil(duration_s * 50.0)) + 96;
    const int rounded = ((frames + 63) / 64) * 64;
    if (rounded >= static_cast<int>(kMaxAudioCtx)) {
        return 0;
    }
    if (rounded < static_cast<int>(kMinAudioCtx)) {
        return static_cast<int>(kMinAudioCtx);
    }
    return rounded;
}

// Finals always use the full trained context; drafts use the dynamic/hinted context.
inline int compute_audio_ctx(uint32_t sample_count, uint32_t hint, bool is_draft) {
    return is_draft ? compute_draft_audio_ctx(sample_count, hint) : 0;
}

// Check whether a whisper centisecond span [t0_cs, t1_cs] has its midpoint
// inside the half-open ownership span [span_start_ms, span_end_ms).
inline bool midpoint_in_span_ms(int64_t t0_cs, int64_t t1_cs,
                                uint32_t span_start_ms, uint32_t span_end_ms) {
    const double mid_ms = (static_cast<double>(t0_cs) + static_cast<double>(t1_cs)) * 0.5 * 10.0;
    return mid_ms >= static_cast<double>(span_start_ms) &&
           mid_ms < static_cast<double>(span_end_ms);
}

struct BoundaryTokenPiece {
    std::string text;
    int64_t t0_cs = 0;
    int64_t t1_cs = 0;
    double plog = 0.0;
};

struct BoundaryTrimResult {
    std::string text;
    double avg_logprob = 0.0;
    int64_t t0_cs = 0;
    int64_t t1_cs = 0;
    int kept_token_count = 0;
};

inline bool boundary_token_timestamps_reliable(const std::vector<BoundaryTokenPiece>& pieces) {
    bool any_text = false;
    int64_t previous_t0 = std::numeric_limits<int64_t>::min();
    int64_t first_t0 = std::numeric_limits<int64_t>::max();
    int64_t last_t1 = std::numeric_limits<int64_t>::min();
    for (const BoundaryTokenPiece& piece : pieces) {
        if (piece.text.empty()) {
            continue;
        }
        any_text = true;
        if (piece.t0_cs < 0 || piece.t1_cs < piece.t0_cs) {
            return false;
        }
        if (previous_t0 != std::numeric_limits<int64_t>::min() && piece.t0_cs < previous_t0) {
            return false;
        }
        previous_t0 = piece.t0_cs;
        first_t0 = std::min(first_t0, piece.t0_cs);
        last_t1 = std::max(last_t1, piece.t1_cs);
    }
    return any_text && last_t1 > first_t0;
}

// Returns the length of the valid UTF-8 sequence starting at pos, or zero for
// invalid input. The explicit leading-byte checks reject overlong sequences,
// UTF-16 surrogates, and scalar values above U+10FFFF.
inline size_t valid_utf8_sequence_length(const std::string& text, size_t pos) {
    if (pos >= text.size()) {
        return 0;
    }
    const auto byte = [&](size_t offset) {
        return static_cast<unsigned char>(text[pos + offset]);
    };
    const auto continuation = [&](size_t offset) {
        const unsigned char c = byte(offset);
        return c >= 0x80 && c <= 0xbf;
    };
    const unsigned char first = byte(0);
    if (first <= 0x7f) {
        return 1;
    }
    const size_t remaining = text.size() - pos;
    if (first >= 0xc2 && first <= 0xdf) {
        return remaining >= 2 && continuation(1) ? 2 : 0;
    }
    if (first == 0xe0) {
        return remaining >= 3 && byte(1) >= 0xa0 && byte(1) <= 0xbf && continuation(2) ? 3 : 0;
    }
    if ((first >= 0xe1 && first <= 0xec) || (first >= 0xee && first <= 0xef)) {
        return remaining >= 3 && continuation(1) && continuation(2) ? 3 : 0;
    }
    if (first == 0xed) {
        return remaining >= 3 && byte(1) >= 0x80 && byte(1) <= 0x9f && continuation(2) ? 3 : 0;
    }
    if (first == 0xf0) {
        return remaining >= 4 && byte(1) >= 0x90 && byte(1) <= 0xbf && continuation(2) && continuation(3) ? 4 : 0;
    }
    if (first >= 0xf1 && first <= 0xf3) {
        return remaining >= 4 && continuation(1) && continuation(2) && continuation(3) ? 4 : 0;
    }
    if (first == 0xf4) {
        return remaining >= 4 && byte(1) >= 0x80 && byte(1) <= 0x8f && continuation(2) && continuation(3) ? 4 : 0;
    }
    return 0;
}

inline bool is_valid_utf8(const std::string& text) {
    size_t pos = 0;
    while (pos < text.size()) {
        const size_t length = valid_utf8_sequence_length(text, pos);
        if (length == 0) {
            return false;
        }
        pos += length;
    }
    return true;
}

// Select whole UTF-8 scalar values rather than byte-level token pieces. A
// scalar split across pieces is assigned using the midpoint of the combined
// time interval of every piece that contributes one of its bytes. If the full
// token text itself is not valid UTF-8, return false so the caller can use its
// segment-level fallback instead of emitting malformed JSON text.
inline bool trim_boundary_tokens_utf8(const std::vector<BoundaryTokenPiece>& pieces,
                                      uint32_t span_start_ms,
                                      uint32_t span_end_ms,
                                      BoundaryTrimResult& out) {
    out = BoundaryTrimResult{};
    if (!boundary_token_timestamps_reliable(pieces)) {
        return false;
    }

    std::string combined;
    std::vector<size_t> offsets;
    offsets.reserve(pieces.size() + 1);
    offsets.push_back(0);
    for (const BoundaryTokenPiece& piece : pieces) {
        combined += piece.text;
        offsets.push_back(combined.size());
    }
    if (combined.empty()) {
        return true;
    }

    std::vector<bool> kept(pieces.size(), false);
    int64_t kept_t0 = std::numeric_limits<int64_t>::max();
    int64_t kept_t1 = std::numeric_limits<int64_t>::min();
    size_t pos = 0;
    while (pos < combined.size()) {
        const size_t length = valid_utf8_sequence_length(combined, pos);
        if (length == 0) {
            return false;
        }
        const size_t end = pos + length;
        size_t first_piece = pieces.size();
        size_t last_piece = pieces.size();
        for (size_t index = 0; index < pieces.size(); ++index) {
            if (offsets[index] < end && pos < offsets[index + 1]) {
                if (first_piece == pieces.size()) {
                    first_piece = index;
                }
                last_piece = index;
            }
        }
        if (first_piece == pieces.size()) {
            return false;
        }

        int64_t unit_t0 = std::numeric_limits<int64_t>::max();
        int64_t unit_t1 = std::numeric_limits<int64_t>::min();
        for (size_t index = first_piece; index <= last_piece; ++index) {
            unit_t0 = std::min(unit_t0, pieces[index].t0_cs);
            unit_t1 = std::max(unit_t1, pieces[index].t1_cs);
        }
        if (midpoint_in_span_ms(unit_t0, unit_t1, span_start_ms, span_end_ms)) {
            out.text.append(combined, pos, length);
            for (size_t index = first_piece; index <= last_piece; ++index) {
                kept[index] = true;
            }
            kept_t0 = std::min(kept_t0, unit_t0);
            kept_t1 = std::max(kept_t1, unit_t1);
        }
        pos = end;
    }

    double logprob_sum = 0.0;
    for (size_t index = 0; index < pieces.size(); ++index) {
        if (!kept[index]) {
            continue;
        }
        logprob_sum += pieces[index].plog;
        ++out.kept_token_count;
    }
    if (out.kept_token_count > 0) {
        out.avg_logprob = logprob_sum / static_cast<double>(out.kept_token_count);
        out.t0_cs = kept_t0;
        out.t1_cs = std::max(kept_t0, kept_t1);
    }
    return true;
}

// Without trustworthy token timestamps, keep a whole segment only when its
// midpoint is owned by the target span and at least half of its duration
// overlaps that span. This avoids copying a long boundary-crossing segment
// wholesale into whichever side happens to contain its midpoint.
inline bool segment_fallback_in_span(int64_t t0_cs, int64_t t1_cs,
                                     uint32_t span_start_ms, uint32_t span_end_ms) {
    if (t0_cs < 0 || t1_cs <= t0_cs || span_end_ms <= span_start_ms ||
        !midpoint_in_span_ms(t0_cs, t1_cs, span_start_ms, span_end_ms)) {
        return false;
    }
    const double segment_start_ms = static_cast<double>(t0_cs) * 10.0;
    const double segment_end_ms = static_cast<double>(t1_cs) * 10.0;
    const double overlap_ms = std::max(
        0.0,
        std::min(segment_end_ms, static_cast<double>(span_end_ms)) -
            std::max(segment_start_ms, static_cast<double>(span_start_ms)));
    const double duration_ms = segment_end_ms - segment_start_ms;
    return overlap_ms * 2.0 >= duration_ms;
}

inline std::string json_escape(const std::string& in) {
    std::string out;
    out.reserve(in.size() + 8);
    for (unsigned char c : in) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char tmp[8];
                    std::snprintf(tmp, sizeof(tmp), "\\u%04x", c);
                    out += tmp;
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out;
}

inline std::string build_decoder_policy_json(const std::string& language,
                                             bool flash_attn,
                                             bool vad_loaded) {
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << "{\"sampling\":\"greedy\""
        << ",\"threads\":4"
        << ",\"language\":\"" << json_escape(language) << "\""
        << ",\"detect_language\":false"
        << ",\"translate\":false"
        << ",\"no_context\":true"
        << ",\"segment_timestamps\":true"
        << ",\"token_timestamps\":false"
        << ",\"diarization\":false"
        << ",\"vad\":" << (vad_loaded ? "true" : "false")
        << ",\"initial_prompt\":null"
        << ",\"temperature\":0.0"
        << ",\"temperature_inc\":0.2"
        << ",\"entropy_thold\":2.4"
        << ",\"logprob_thold\":-1.0"
        << ",\"no_speech_thold\":0.6"
        << ",\"best_of\":5"
        << ",\"flash_attn\":" << (flash_attn ? "true" : "false")
        << ",\"per_job_vocabulary\":true"
        << ",\"vocabulary_token_cap\":" << kVocabularyTokenCap
        << ",\"policy_version\":1}";
    return out.str();
}

inline std::string build_ready_event(bool gpu,
                                     bool vad_loaded,
                                     const std::string& policy_json,
                                     bool draft_model_loaded = false) {
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << "{\"type\":\"ready\""
        << ",\"gpu\":" << (gpu ? "true" : "false")
        << ",\"vocabulary_protocol\":1"
        << ",\"live_protocol\":1"
        << ",\"backend\":\"whisper.cpp\""
        << ",\"vad_loaded\":" << (vad_loaded ? "true" : "false")
        << ",\"draft_model_loaded\":" << (draft_model_loaded ? "true" : "false")
        << ",\"decoder_policy\":" << policy_json << "}";
    return out.str();
}

inline double normalize_zero(double value) {
    return value == 0.0 ? 0.0 : value;
}

inline std::string build_segment_event(uint32_t job_id,
                                       uint32_t epoch,
                                       double start_s,
                                       double end_s,
                                       const std::string& raw_text,
                                       double avg_logprob,
                                       uint32_t sample_count,
                                       uint32_t vocabulary_revision = 0,
                                       int prompt_tokens = 0,
                                       bool prompt_truncated = false,
                                       double no_speech_prob = 0.0) {
    const double duration_s = static_cast<double>(sample_count) / static_cast<double>(kSampleRate);
    const bool raw_finite = std::isfinite(start_s) && std::isfinite(end_s);
    const double clamped_start = normalize_zero(
        std::isfinite(start_s) ? std::clamp(start_s, 0.0, duration_s) : 0.0);
    const double clamped_end = normalize_zero(
        std::isfinite(end_s) ? std::clamp(end_s, clamped_start, duration_s) : clamped_start);
    const double safe_raw_start = normalize_zero(std::isfinite(start_s) ? start_s : clamped_start);
    const double safe_raw_end = normalize_zero(std::isfinite(end_s) ? end_s : clamped_end);
    const double safe_avg_logprob = normalize_zero(std::isfinite(avg_logprob) ? avg_logprob : 0.0);
    const double safe_no_speech_prob = normalize_zero(std::isfinite(no_speech_prob) ? no_speech_prob : 0.0);
    const bool clipped = !raw_finite || start_s != clamped_start || end_s != clamped_end;

    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << "{\"type\":\"segment\""
        << ",\"job_id\":" << job_id
        << ",\"epoch\":" << epoch
        << ",\"start_s\":" << std::fixed << std::setprecision(6) << clamped_start
        << ",\"end_s\":" << std::setprecision(6) << clamped_end
        << ",\"raw_text\":\"" << json_escape(raw_text) << "\""
        << ",\"diagnostics\":{\"avg_logprob\":" << std::setprecision(4) << safe_avg_logprob
        << ",\"no_speech_prob\":" << std::setprecision(4) << safe_no_speech_prob
        << ",\"worker_raw_start_s\":" << std::setprecision(6) << safe_raw_start
        << ",\"worker_raw_end_s\":" << safe_raw_end
        << ",\"chunk_duration_s\":" << duration_s
        << ",\"vocabulary_revision\":" << vocabulary_revision
        << ",\"prompt_tokens\":" << prompt_tokens
        << ",\"prompt_truncated\":" << (prompt_truncated ? "true" : "false")
        << ",\"timestamp_bounds_clipped\":" << (clipped ? "true" : "false") << "}}";
    return out.str();
}

inline std::string build_chunk_done(uint32_t job_id, int segments, const std::string& language = "") {
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << "{\"type\":\"chunk_done\""
        << ",\"job_id\":" << job_id
        << ",\"segments\":" << segments;
    if (!language.empty()) {
        out << ",\"language\":\"" << json_escape(language) << "\"";
    }
    out << "}";
    return out.str();
}

}  // namespace jimaku_whisper
