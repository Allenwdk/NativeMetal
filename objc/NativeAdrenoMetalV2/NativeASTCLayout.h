// SPDX-License-Identifier: MIT
#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstring>
#include <limits>
#include <type_traits>

namespace nm::astc {

struct Region {
    size_t x, y, z, width, height, depth;
};

// Compressed blocks in row order, followed by the other mips of the slice.
// This is the same serialized layout as AdrenoMetal's DVMLinearTextureLayout.
class Layout {
public:
    static constexpr size_t blockBytes = 16;
    static constexpr size_t alignment = 16384;
    static constexpr std::array<char, 16> watermark{
        'D', 'r', 'o', 'i', 'd', 'V', 'M', ' ', 'l', 'i', 'n', 'e', 'a', 'r', ' ', '1'};

    bool initialize(size_t width, size_t height, size_t depth, size_t mipLevels,
                    size_t slices, size_t block) {
        if (!width || !height || !depth || !mipLevels || mipLevels > levels_.size() ||
            !slices || (block != 4 && block != 8)) return false;
        Layout layout;
        layout.block_ = block;
        for (size_t level = 0; level < mipLevels; ++level) {
            const size_t w = std::max(width >> level, size_t{1});
            const size_t h = std::max(height >> level, size_t{1});
            const size_t d = std::max(depth >> level, size_t{1});
            const size_t columns = blocks(w, block);
            const size_t rows = blocks(h, block);
            if (columns > max_ / blockBytes) return false;
            const size_t pitch = columns * blockBytes;
            if (rows > max_ / pitch) return false;
            const size_t image = rows * pitch;
            if (d > (max_ - layout.chain_) / image) return false;
            layout.levels_[level] = {w, h, d, pitch, image, layout.chain_};
            layout.chain_ += d * image;
        }
        if (slices > (max_ - (alignment - 1)) / layout.chain_) return false;
        layout.mips_ = mipLevels;
        layout.slices_ = slices;
        *this = layout;
        return true;
    }

    size_t size() const { return chain_ * slices_; }
    size_t blockWidth() const { return block_; }

    bool copyFromLinear(const void *linear, size_t offset, size_t row, size_t image,
                        void *texture, size_t slice, size_t level, Region region) const {
        return copy<true>(linear, offset, row, image, texture, slice, level, region);
    }

    bool copyToLinear(const void *texture, size_t slice, size_t level, Region region,
                      void *linear, size_t offset, size_t row, size_t image) const {
        return copy<false>(linear, offset, row, image, texture, slice, level, region);
    }

private:
    struct Level { size_t width, height, depth, row, image, offset; };
    static constexpr size_t max_ = std::numeric_limits<size_t>::max();
    static constexpr size_t blocks(size_t pixels, size_t block) {
        return pixels / block + (pixels % block != 0);
    }

    template<bool ToTexture>
    bool copy(std::conditional_t<ToTexture, const void *, void *> linear,
              size_t offset, size_t row, size_t image,
              std::conditional_t<ToTexture, void *, const void *> texture,
              size_t slice, size_t level, Region r) const {
        if (!linear || !texture || slice >= slices_ || level >= mips_) return false;
        const auto &l = levels_[level];
        if (r.x >= l.width || r.y >= l.height || r.z >= l.depth ||
            r.x % block_ || r.y % block_ || !r.width || !r.height || !r.depth) return false;
        const size_t columns = blocks(std::min(r.width, l.width - r.x), block_);
        const size_t rows = blocks(std::min(r.height, l.height - r.y), block_);
        const size_t depth = std::min(r.depth, l.depth - r.z);
        const size_t bytes = columns * blockBytes;
        if (row < bytes || offset > max_ - bytes || rows - 1 > (max_ - offset - bytes) / row) return false;
        const size_t lastRow = (rows - 1) * row + bytes;
        if (depth > 1 && (image < lastRow || depth - 1 > (max_ - offset - lastRow) / image)) return false;
        const size_t textureOffset = slice * chain_ + l.offset + r.z * l.image +
                                     (r.y / block_) * l.row + (r.x / block_) * blockBytes;
        auto *linearBytes = static_cast<std::conditional_t<ToTexture, const char *, char *>>(linear) + offset;
        auto *textureBytes = static_cast<std::conditional_t<ToTexture, char *, const char *>>(texture) + textureOffset;
        for (size_t z = 0; z < depth; ++z) {
            for (size_t y = 0; y < rows; ++y) {
                auto *line = linearBytes + z * image + y * row;
                auto *destination = textureBytes + z * l.image + y * l.row;
                if constexpr (ToTexture) std::memcpy(destination, line, bytes);
                else std::memcpy(line, destination, bytes);
            }
        }
        return true;
    }

    std::array<Level, 16> levels_{};
    size_t block_ = 0, chain_ = 0, mips_ = 0, slices_ = 0;
};

} // namespace nm::astc
