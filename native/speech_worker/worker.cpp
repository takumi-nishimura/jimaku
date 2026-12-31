#include "alignment.hpp"
#include "speech.h"

#include <iostream>
#include <memory>
#include <iomanip>
#include <string_view>

namespace {
using namespace jimaku_speech;

void check(speech_status status) {
    if (status != SPEECH_OK) throw std::runtime_error(speech_last_error());
}

struct Options {
    std::string path;
    std::string language = "auto";
    std::string device = "auto";
    std::string transcript_mode;
    std::string stream;
    bool long_form = false;
};

Options parse(int argc, char** argv) {
    Options options;
    for (int i = 1; i < argc; i += 2) {
        if (i + 1 == argc) throw std::runtime_error("missing option value");
        const std::string_view key = argv[i];
        const char* value = argv[i + 1];
        if (key == "--model") options.path = value;
        else if (key == "--language") options.language = value;
        else if (key == "--device") options.device = value;
        else if (key == "--transcript-mode") options.transcript_mode = value;
        else if (key == "--stream") options.stream = value;
        else if (key == "--long-form") options.long_form = std::string_view(value) == "true";
        else throw std::runtime_error("unknown option");
    }
    if (options.path.empty()) throw std::runtime_error("missing model");
    return options;
}

class Stream {
    Cursor cursor;
    std::unique_ptr<speech_transcription, decltype(&speech_transcription_free)> state{
        nullptr, speech_transcription_free};

public:
    std::string accept(const Window& window, speech_request* request,
                       const Options& options, std::string& language) {
        cursor.accept(window);
        if (!state) {
            check(speech_request_set_int(request, SPEECH_OPT_CHUNK_SIZE_MS, 160));
            if (options.stream == "haas") {
                check(speech_request_set_int(request, SPEECH_OPT_RIGHT_CONTEXT_MS, 320));
            }
            if (!window.prompt.empty()) {
                check(speech_request_set_string(request, SPEECH_OPT_KEYWORDS, window.prompt.c_str()));
            }
            speech_transcription* raw = nullptr;
            check(speech_transcription_start(request, wire::kSampleRate, &raw));
            state.reset(raw);
        }
        if (!window.samples.empty()) {
            check(speech_transcription_push(state.get(), window.samples.data(), window.samples.size()));
        }
        if (window.meta.is_draft()) {
            if (language == "auto") language.clear();
            return speech_transcription_text(state.get());
        }
        check(speech_transcription_end(state.get()));
        const auto* result = speech_transcription_result(state.get());
        if (!result || speech_result_stop(result) != SPEECH_STOP_COMPLETE) {
            throw std::runtime_error("incomplete streaming result");
        }
        if (language == "auto") {
            language = speech_result_language_count(result) ? speech_result_language(result, 0) : "";
        }
        std::string text = speech_result_text(result);
        state.reset();
        return text;
    }
};

struct Piece {
    double start, end;
    std::string text;
    int speaker = -1;
    bool suspect = false;
    struct TimedToken {
        double start, end;
        std::string text;
    };
    std::vector<TimedToken> tokens{};
};

std::string owned_text(const speech_result* result, const Window& window, Boundary& boundary,
                       bool long_form, std::vector<Piece>& pieces) {
    if (!result || speech_result_stop(result) != SPEECH_STOP_COMPLETE) {
        throw std::runtime_error("recognition stopped before completion");
    }
    const std::string full = speech_result_text(result);
    const bool recorded = window.meta.flags & kRecording;
    const bool trim = window.meta.has_boundary_context();
    if ((!recorded && !trim) || full.empty()) return full;
    if (long_form) {
        bool suspect = false;
        for (size_t i = 0; i < speech_result_token_count(result); ++i) {
            double start = 0, end = 0;
            const char* text = nullptr;
            check(speech_result_token(result, i, &start, &end, &text));
            if (end - start > 2.5) suspect = true;
        }
        for (size_t i = 0; i < speech_result_segment_count(result); ++i) {
            double start = 0, end = 0;
            const char* text = nullptr;
            check(speech_result_segment(result, i, &start, &end, &text));
            pieces.push_back({start, end, text, speech_result_segment_speaker(result, i), suspect});
        }
        return full;
    }
    const auto count = speech_result_token_count(result);
    // A failed forced alignment cannot assign context to a caption. Ask the
    // recording pass to retry the owned audio alone, never emit adjacent text.
    if (!count && recorded) return trim ? "" : full;
    if (count == 0) throw std::runtime_error("untimed boundary text");
    const auto base = static_cast<int64_t>(window.header.start_ns / 1000);
    const auto from = base + window.meta.span_start_ms * 1000LL;
    const auto to = base + window.meta.span_end_ms * 1000LL;
    std::vector<Token> tokens;
    std::vector<std::pair<double, double>> times;
    for (size_t i = 0; i < count; ++i) {
        double start = 0, end = 0;
        const char* text = nullptr;
        check(speech_result_token(result, i, &start, &end, &text));
        const auto midpoint = base + std::llround((start + end) * 500000);
        tokens.push_back({midpoint, text});
        if (recorded) times.emplace_back(start, end);
    }
    auto first = trim ? lower_bound(tokens, from) : 0;
    const auto last = trim ? lower_bound(tokens, to) : tokens.size();
    if (window.meta.span_start_ms) first = boundary.align(tokens, first, from);
    if (!window.meta.is_draft()) boundary.remember(tokens, last, to, !recorded);
    std::string selected;
    for (size_t i = first; i < last; ++i) {
        selected += tokens[i].text;
        if (!recorded) continue;
        const auto [start, end] = times[i];
        if (pieces.empty() || start - pieces.back().end >= 0.6) {
            pieces.push_back({start, end, tokens[i].text});
        } else {
            pieces.back().text += tokens[i].text;
            pieces.back().end = std::max(pieces.back().end, end);
        }
        pieces.back().tokens.push_back({start, end, tokens[i].text});
        if (end - start > 2.5) pieces.back().suspect = true;
    }
    return selected;
}

void serve(speech_model* model, const Options& options) {
    std::cout << R"({"type":"ready","backend":"speechcpp","live_protocol":1,"vad_loaded":false})" << std::endl;
    Window window;
    Boundary boundary;
    Stream stream;
    while (read_window(std::cin, window, !options.stream.empty(), options.long_form)) {
        speech_request* raw = nullptr;
        check(speech_request_new(model, &raw));
        std::unique_ptr<speech_request, decltype(&speech_request_free)> request(raw, speech_request_free);
        std::string language = options.language;
        if (language == "auto") {
            if (window.meta.flags & (1u << 4)) language = "ja";
            if (window.meta.flags & (1u << 5)) language = "en";
        }
        check(speech_request_set_string(raw, SPEECH_OPT_LANGUAGE, language.c_str()));
        if (!options.transcript_mode.empty()) {
            check(speech_request_set_string(raw, SPEECH_OPT_TRANSCRIPT_MODE, options.transcript_mode.c_str()));
        }
        std::string text;
        std::string untrimmed;
        std::vector<Piece> pieces;
        if (!options.stream.empty()) {
            text = stream.accept(window, raw, options, language);
        } else {
            if (window.meta.has_boundary_context() || (window.meta.flags & kRecording)) {
                check(speech_request_set_bool(raw, SPEECH_OPT_TIMESTAMPS, 1));
            }
            if (window.meta.flags & kSpeakers) {
                check(speech_request_set_bool(raw, SPEECH_OPT_SPEAKERS, 1));
            }
            check(speech_request_set_audio(raw, window.samples.data(), window.samples.size(), wire::kSampleRate));
            check(speech_transcribe(raw));
            const auto* result = speech_request_result(raw);
            text = owned_text(result, window, boundary, options.long_form, pieces);
            if ((window.meta.flags & kRecording) && window.meta.has_boundary_context()) {
                untrimmed = speech_result_text(result);
            }
            if (language == "auto") {
                language = speech_result_language_count(result) ? speech_result_language(result, 0) : "";
            }
        }
        if (!text.empty()) {
            std::cout << R"({"type":"segment","job_id":)" << window.header.job_id
                      << R"(,"raw_text":")" << wire::json_escape(text) << '"';
            if (!untrimmed.empty()) {
                std::cout << R"(,"untrimmed":")" << wire::json_escape(untrimmed) << '"';
            }
            if (!pieces.empty()) {
                std::cout << R"(,"pieces":[)";
                for (size_t i = 0; i < pieces.size(); ++i) {
                    const auto& piece = pieces[i];
                    if (i) std::cout << ',';
                    std::cout << R"({"start":)" << std::setprecision(12) << piece.start
                              << R"(,"end":)" << piece.end << R"(,"speaker":)" << piece.speaker
                              << R"(,"suspect":)" << (piece.suspect ? "true" : "false")
                              << R"(,"word":")" << wire::json_escape(piece.text) << R"(","tokens":[)";
                    for (size_t j = 0; j < piece.tokens.size(); ++j) {
                        const auto& token = piece.tokens[j];
                        if (j) std::cout << ',';
                        std::cout << R"({"start":)" << token.start << R"(,"end":)" << token.end
                                  << R"(,"word":")" << wire::json_escape(token.text) << R"("})";
                    }
                    std::cout << "]}";
                }
                std::cout << ']';
            }
            std::cout << "}\n";
        }
        std::cout << wire::build_chunk_done(window.header.job_id, text.empty() ? 0 : 1, language) << std::endl;
    }
}
}  // namespace

int main(int argc, char** argv) try {
    const auto options = parse(argc, argv);
    speech_load_params* params = nullptr;
    check(speech_load_params_new(&params));
    std::unique_ptr<speech_load_params, decltype(&speech_load_params_free)> config(params, speech_load_params_free);
    check(speech_load_params_set_device(params, options.device.c_str()));
    // Explicit CPU inference must coexist with translation and other local jobs.
    if (options.device == "cpu") check(speech_load_params_set_threads(params, 2));
    speech_model* model = nullptr;
    check(speech_model_load(options.path.c_str(), params, &model));
    std::unique_ptr<speech_model, decltype(&speech_model_free)> engine(model, speech_model_free);
    serve(model, options);
    return 0;
} catch (const std::exception& error) {
    std::cerr << "speech.cpp: " << error.what() << std::endl;
    return 1;
}
