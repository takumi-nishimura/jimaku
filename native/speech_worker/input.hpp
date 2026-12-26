#pragma once

#include "protocol.hpp"

#include <array>
#include <istream>
#include <stdexcept>

namespace jimaku_speech {
namespace wire = jimaku_whisper;

struct Window {
    wire::RequestHeader header;
    wire::LiveMetadata meta;
    std::vector<float> samples;
    std::string prompt;
};

inline constexpr uint32_t kRecording = 1u << 7;
inline constexpr uint32_t kSpeakers = 1u << 8;
inline constexpr uint32_t kLongSamples = 3600 * wire::kSampleRate;

inline bool read_window(std::istream& input, Window& window, bool streaming = false, bool long_form = false) {
    std::array<uint8_t, wire::kHeaderSize> header;
    input.read(reinterpret_cast<char*>(header.data()), header.size());
    if (input.eof() && input.gcount() == 0) return false;
    if (!input || !wire::parse_request_header(header.data(), window.header)) {
        throw std::runtime_error("invalid ASR header");
    }
    // An incremental OPAL final can flush a draft with no additional samples.
    if (window.header.is_finish() && (!streaming || window.header.kind == wire::RequestKind::Opas)) return false;
    if (window.header.kind != wire::RequestKind::Opal ||
        window.header.sample_count > (long_form ? kLongSamples : wire::kMaxSamples)) {
        throw std::runtime_error("expected a bounded OPAL request");
    }

    std::array<uint8_t, wire::kLiveMetadataSize> metadata;
    input.read(reinterpret_cast<char*>(metadata.data()), metadata.size());
    const auto& meta = window.meta;
    if (!input || !wire::parse_live_metadata(metadata.data(), window.meta) ||
        (long_form && (!(meta.flags & kRecording) || meta.has_boundary_context() || streaming)) ||
        ((meta.flags & kSpeakers) && !long_form) ||
        ((meta.flags & kRecording) && (streaming || meta.is_draft())) ||
        (meta.flags & 0x30u) == 0x30u ||
        (meta.has_boundary_context() &&
         (meta.span_start_ms >= meta.span_end_ms ||
          meta.span_end_ms > (window.header.sample_count + ((meta.flags & kRecording) ? 15 : 8)) / 16))) {
        throw std::runtime_error("invalid ASR metadata");
    }
    window.prompt.resize(meta.prompt_len);
    input.read(window.prompt.data(), meta.prompt_len);
    if (!input || !wire::validate_prompt_bytes(window.prompt)) throw std::runtime_error("invalid prompt");
    window.samples.resize(window.header.sample_count);
    input.read(reinterpret_cast<char*>(window.samples.data()), window.samples.size() * sizeof(float));
    if (!input || !std::all_of(window.samples.begin(), window.samples.end(),
                              [](float sample) { return std::isfinite(sample); })) {
        throw std::runtime_error("truncated or non-finite ASR input");
    }
    return true;
}

struct Cursor {
    uint32_t block = 0;
    uint32_t offset = 0;
    uint64_t start_ns = 0;

    void accept(const Window& window) {
        const auto& h = window.header;
        const auto& m = window.meta;
        if (!h.epoch || m.has_boundary_context() || m.reserved != offset ||
            (offset && (h.epoch != block || h.start_ns != start_ns || m.prompt_len)) ||
            (!h.sample_count && (m.is_draft() || !offset)) ||
            h.sample_count > wire::kMaxSamples - offset) {
            throw std::runtime_error("discontinuous streaming input");
        }
        block = h.epoch;
        start_ns = h.start_ns;
        offset = m.is_draft() ? offset + h.sample_count : 0;
    }
};
}  // namespace jimaku_speech
