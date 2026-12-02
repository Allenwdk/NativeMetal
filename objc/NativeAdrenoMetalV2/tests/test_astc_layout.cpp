// SPDX-License-Identifier: MIT
#include "../NativeASTCLayout.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <vector>

using nm::astc::Layout;

int main() {
    Layout full;
    assert(full.initialize(2136, 3200, 1, 1, 1, 4));
    assert(full.size() == 6835200);
    assert(full.blockWidth() == 4);
    assert(std::memcmp(Layout::watermark.data(), "DroidVM linear 1", 16) == 0);
    const size_t row = 534 * 16;
    std::vector<uint8_t> input(full.size()), memory(full.size()), output(full.size());
    for (size_t i = 0; i < input.size(); ++i) input[i] = uint8_t(i * 13 + i / 251);
    assert(full.copyFromLinear(input.data(), 0, row, 0, memory.data(), 0, 0, {0, 0, 0, 2136, 3200, 1}));
    assert(memory == input);
    assert(full.copyToLinear(memory.data(), 0, 0, {0, 0, 0, 2136, 3200, 1}, output.data(), 0, row, 0));
    assert(output == input);

    Layout pyramid;
    assert(pyramid.initialize(15, 11, 2, 2, 2, 8));
    assert(pyramid.size() == 288);
    memory.assign(pyramid.size(), 0x5a);
    input.assign(96, 0);
    std::fill_n(input.begin() + 9, 16, 0x83);
    std::fill_n(input.begin() + 49, 16, 0x93);
    assert(pyramid.copyFromLinear(input.data(), 9, 32, 40, memory.data(), 1, 0,
                                  {8, 8, 0, 10, 5, 2}));
    assert(memory[191] == 0x5a && memory[192] == 0x83 && memory[207] == 0x83 && memory[208] == 0x5a);
    assert(memory[255] == 0x5a && memory[256] == 0x93 && memory[271] == 0x93 && memory[272] == 0x5a);
    assert(pyramid.copyFromLinear(input.data(), 9, 16, 0, memory.data(), 1, 1, {0, 0, 0, 7, 5, 1}));
    assert(memory[272] == 0x83 && memory[287] == 0x83);
    assert(!pyramid.copyFromLinear(input.data(), 0, 15, 40, memory.data(), 1, 0, {8, 8, 0, 7, 3, 2}));
    assert(!pyramid.copyFromLinear(input.data(), SIZE_MAX, 16, 0, memory.data(), 1, 0, {8, 8, 0, 7, 3, 1}));
    assert(!pyramid.copyFromLinear(input.data(), 0, 16, 0, memory.data(), 1, 0, {1, 8, 0, 7, 3, 1}));
    assert(!pyramid.initialize(SIZE_MAX, 1, 1, 1, 1, 4));
    assert(!pyramid.initialize(3200, 2136, 1, 17, 1, 4));
    std::puts("PASS: native ASTC layout matches row-ordered ATX blocks and validates subresources");
}
