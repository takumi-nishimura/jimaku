#pragma once

#include "input.hpp"

#include <optional>

namespace jimaku_speech {
struct Token {
    int64_t midpoint_us;
    std::string text;
};

inline size_t lower_bound(const std::vector<Token>& tokens, int64_t at) {
    for (size_t i = 0; i < tokens.size(); ++i) {
        if (tokens[i].midpoint_us >= at) return i;
    }
    return tokens.size();
}

// Preserve both sides of a forced cut when the next window moves a token
// slightly across it. The two windows must share audio, an absolute cut and
// a unique ordered match spanning that cut. No textual suffix is deduplicated.
class Boundary {
    int64_t cut_us = 0;
    std::vector<Token> anchor;

    bool matches(const std::vector<Token>& tokens, size_t start) const {
        const auto close = [&](size_t j, int64_t tolerance) {
            const auto& candidate = tokens[start + j];
            return candidate.text == anchor[j].text &&
                   std::abs(candidate.midpoint_us - anchor[j].midpoint_us) <= tolerance;
        };
        if (!close(0, 200000)) return false;
        if (close(1, 200000) && close(2, 200000)) return true;

        // Token durations can shift inside a word. Allow at most half
        // the 600 ms context for interior tokens only when both outer
        // times still agree and the four-token sequence is unambiguous.
        if (anchor.size() != 4 || start + 3 >= tokens.size() || !close(3, 200000) ||
            !close(1, 300000) || !close(2, 300000)) return false;
        for (size_t i = 0; i < anchor.size(); ++i) {
            if (anchor[i].text.empty()) return false;
            for (size_t j = 0; j < i; ++j) {
                if (anchor[i].text == anchor[j].text) return false;
            }
        }
        return true;
    }

public:
    void remember(const std::vector<Token>& tokens, size_t cut, int64_t at, bool extend = true) {
        anchor.clear();
        if (cut == 0 || cut + 1 >= tokens.size()) return;
        if (tokens[cut - 1].text == tokens[cut].text && tokens[cut].text == tokens[cut + 1].text) return;
        cut_us = at;
        anchor.assign(tokens.begin() + cut - 1, tokens.begin() + cut + 2);
        if (extend && cut + 2 < tokens.size()) anchor.push_back(tokens[cut + 2]);
    }

    size_t align(const std::vector<Token>& tokens, size_t fallback, int64_t at) const {
        if (anchor.empty() || cut_us != at) return fallback;
        std::optional<size_t> match;
        for (size_t i = 1; i + 1 < tokens.size(); ++i) {
            if (i + 1 < fallback || i > fallback + 1) continue;
            if (matches(tokens, i - 1)) {
                if (match) return fallback;
                match = i;
            }
        }
        return match.value_or(fallback);
    }
};
}  // namespace jimaku_speech
