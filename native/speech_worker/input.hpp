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
};

inline bool read_window(std::istream& input, Window& window) {
    std::array<uint8_t, wire::kHeaderSize> header;
    input.read(reinterpret_cast<char*>(header.data()), header.size());
    if (input.eof() && input.gcount() == 0) return false;
    if (!input || !wire::parse_request_header(header.data(), window.header)) {
        throw std::runtime_error("invalid ASR header");
    }
    if (window.header.is_finish()) return false;
    if (window.header.kind != wire::RequestKind::Opal ||
        !wire::validate_sample_count(window.header.sample_count)) {
        throw std::runtime_error("expected a bounded OPAL request");
    }

    std::array<uint8_t, wire::kLiveMetadataSize> metadata;
    input.read(reinterpret_cast<char*>(metadata.data()), metadata.size());
    const auto& meta = window.meta;
    if (!input || !wire::parse_live_metadata(metadata.data(), window.meta) ||
        (meta.flags & 0x30u) == 0x30u ||
        (meta.has_boundary_context() &&
         (meta.span_start_ms >= meta.span_end_ms ||
          meta.span_end_ms > (window.header.sample_count + 8) / 16))) {
        throw std::runtime_error("invalid ASR metadata");
    }
    // Whisper history prompts are not model-independent vocabulary hints.
    input.ignore(meta.prompt_len);
    window.samples.resize(window.header.sample_count);
    input.read(reinterpret_cast<char*>(window.samples.data()), window.samples.size() * sizeof(float));
    if (!input || !std::all_of(window.samples.begin(), window.samples.end(),
                              [](float sample) { return std::isfinite(sample); })) {
        throw std::runtime_error("truncated or non-finite ASR input");
    }
    return true;
}
}  // namespace jimaku_speech
