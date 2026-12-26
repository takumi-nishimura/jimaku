#include "alignment.hpp"
#include <cassert>
#include <sstream>

using namespace jimaku_speech;

namespace {
void u32(std::string& bytes, uint32_t value) {
    for (int shift = 0; shift < 32; shift += 8) bytes.push_back(static_cast<char>(value >> shift));
}

std::string frame(uint32_t start = 10, uint32_t end = 18) {
    std::string data = "OPAL";
    for (auto value : {7u, 5u, 320u, 0u, 0u, 2u, 0u, start, end, 4u, 0u}) u32(data, value);
    data += "word";
    data.append(320 * sizeof(float), '\0');
    return data;
}

void rejects(const std::string& data) {
    std::istringstream input(data);
    Window window;
    try {
        read_window(input, window);
        assert(false);
    } catch (const std::runtime_error&) {}
}
}  // namespace

int main() {
    // A recording may own only the last sample, not a whole millisecond.
    std::string tail = "OPAL";
    for (auto value : {1u, 0u, 321u, 0u, 0u, kRecording | 2u, 0u, 20u, 21u, 0u, 0u}) u32(tail, value);
    tail.append(321 * sizeof(float), '\0');
    std::istringstream tail_input(tail);
    Window tail_window;
    assert(read_window(tail_input, tail_window));
    assert(tail_window.samples.size() == 321);
    auto oversized = frame();
    oversized[27] = 0;
    oversized[24] = static_cast<char>(kRecording | 2u);
    oversized[36] = 21;
    rejects(oversized);
    std::istringstream wrong_kind(frame());
    try {
        read_window(wrong_kind, tail_window, false, true);
        assert(false);
    } catch (const std::runtime_error&) {}
    Cursor cursor;
    Window draft;
    draft.header.epoch = 2;
    draft.header.sample_count = 2560;
    draft.meta.flags = wire::kLiveFlagDraft;
    cursor.accept(draft);
    assert(cursor.offset == 2560);
    auto invalid = draft;
    invalid.meta.reserved = cursor.offset;
    invalid.header.start_ns = 1;
    try {
        cursor.accept(invalid);
        assert(false);
    } catch (const std::runtime_error&) {}
    draft.meta.flags = 0;
    draft.meta.reserved = cursor.offset;
    draft.header.sample_count = 0;
    cursor.accept(draft);
    assert(cursor.offset == 0);
    Boundary boundary;
    const std::vector<Token> left{{6800000, "ゆ"}, {7080000, "っ"}, {7360000, "く"}};
    const std::vector<Token> right{{6890000, "ゆ"}, {6970000, "っ"}, {7210000, "く"}};
    boundary.remember(left, 1, 7050000);
    assert(boundary.align(right, 2, 7050000) == 1);
    assert(boundary.align(right, 0, 7050000) == 1);
    assert(boundary.align(right, 2, 7150000) == 2);
    auto changed = right;
    changed[2].text = "き";
    assert(boundary.align(changed, 2, 7050000) == 2);
    auto later = right;
    later[0].midpoint_us += 400000;
    assert(boundary.align(later, 2, 7050000) == 2);
    const std::vector<Token> repeat{{0, "はい"}, {10000, "はい"}, {20000, "はい"}};
    boundary.remember(repeat, 1, 15000);
    assert(boundary.align(repeat, 2, 15000) == 2);
    std::istringstream input(frame() + frame() + "OPAS" + std::string(20, 0));
    Window window;
    assert(read_window(input, window));
    assert(window.header.job_id == 7 && window.header.epoch == 5);
    assert(window.samples.size() == 320 && window.samples[0] == 0);
    assert(lower_bound(left, 6800000) == 0);
    assert(lower_bound(left, 7050000) == 1);
    assert(lower_bound(left, 7080000) == 1);
    assert(lower_bound(left, 7360001) == 3);
    assert(read_window(input, window));
    assert(!read_window(input, window));
    rejects(frame().substr(0, 7));
    rejects(frame().substr(0, frame().size() - 1));
    rejects(frame(18, 10));
    rejects(frame(0, 21));
    auto bad = frame();
    bad[24] = 0x30;
    rejects(bad);
    bad = frame();
    bad[41] = 0x11;
    rejects(bad);
    bad = frame();
    bad.back() = 0x7f;
    bad[bad.size() - 2] = static_cast<char>(0xc0);
    rejects(bad);
}
