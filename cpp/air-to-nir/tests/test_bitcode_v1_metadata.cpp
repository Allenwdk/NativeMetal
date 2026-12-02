// SPDX-License-Identifier: MIT
// Regression test for LLVM bitcode v1 VALUE_SYMTAB, function-local METADATA_BLOCK
// isolation, non-slotted metadata records (MD_KIND / MD_GLOBAL_DECL_ATTACHMENT),
// and LLVM < 3.6 MD_OLD_NODE entry metadata resolution (e.g. Unity xlatMtlMain).
#include "air_to_nir/bitcode_reader.hpp"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

namespace {

class BitWriter {
public:
    void write_bits(uint64_t val, unsigned width) {
        for (unsigned i = 0; i < width; ++i) {
            const uint8_t bit = static_cast<uint8_t>((val >> i) & 1u);
            if ((bitpos_ & 7u) == 0) buf_.push_back(0);
            buf_[bitpos_ >> 3] |= static_cast<uint8_t>(bit << (bitpos_ & 7u));
            ++bitpos_;
        }
    }

    void write_vbr(uint64_t val, unsigned width) {
        assert(width >= 2);
        const uint64_t threshold = 1ULL << (width - 1u);
        while (val >= threshold) {
            write_bits((val & (threshold - 1u)) | threshold, width);
            val >>= (width - 1u);
        }
        write_bits(val, width);
    }

    void align32() {
        while ((bitpos_ & 31u) != 0) write_bits(0, 1);
    }

    size_t enter_subblock(unsigned cur_abbrev_w, uint32_t block_id, unsigned new_abbrev_w) {
        write_bits(1, cur_abbrev_w); // ENTER_SUBBLOCK
        write_vbr(block_id, 8);
        write_vbr(new_abbrev_w, 4);
        align32();
        const size_t len_word_offset = buf_.size();
        write_bits(0, 32); // placeholder length in 32-bit words
        return len_word_offset;
    }

    void exit_block(unsigned abbrev_w, size_t len_word_offset) {
        write_bits(0, abbrev_w); // END_BLOCK
        align32();
        const uint32_t words = static_cast<uint32_t>((buf_.size() - (len_word_offset + 4u)) / 4u);
        buf_[len_word_offset + 0] = static_cast<uint8_t>(words & 0xFFu);
        buf_[len_word_offset + 1] = static_cast<uint8_t>((words >> 8) & 0xFFu);
        buf_[len_word_offset + 2] = static_cast<uint8_t>((words >> 16) & 0xFFu);
        buf_[len_word_offset + 3] = static_cast<uint8_t>((words >> 24) & 0xFFu);
    }

    void write_unabbrev(unsigned abbrev_w, uint32_t code, const std::vector<uint64_t> &vals) {
        write_bits(3, abbrev_w); // UNABBREV_RECORD
        write_vbr(code, 6);
        write_vbr(vals.size(), 6);
        for (uint64_t v : vals) write_vbr(v, 6);
    }

    const std::vector<uint8_t> &bytes() const { return buf_; }

private:
    std::vector<uint8_t> buf_;
    size_t bitpos_ = 0;
};

std::vector<uint64_t> str_vals(const char *s) {
    std::vector<uint64_t> out;
    for (const char *p = s; *p; ++p) out.push_back(static_cast<uint8_t>(*p));
    return out;
}

std::vector<uint8_t> build_v1_bitcode(bool use_old_node, bool use_fnentry) {
    BitWriter bw;
    // Raw LLVM bitcode magic: 'B', 'C', 0xC0, 0xDE
    bw.write_bits('B', 8);
    bw.write_bits('C', 8);
    bw.write_bits(0xC0, 8);
    bw.write_bits(0xDE, 8);

    const unsigned top_w = 2;
    const unsigned mod_w = 3;
    const size_t mod_len = bw.enter_subblock(top_w, 8 /*BLK_MODULE*/, mod_w);
    bw.write_unabbrev(mod_w, 1 /*MOD_VERSION*/, {1});

    // TYPE_BLOCK_ID_NEW (17):
    //   0: void
    //   1: metadata
    //   2: fn void()
    //   3: ptr to fn (addrspace 0)
    {
        const unsigned ty_w = 3;
        const size_t ty_len = bw.enter_subblock(mod_w, 17 /*BLK_TYPE_NEW*/, ty_w);
        bw.write_unabbrev(ty_w, 1 /*TYPE_NUMENTRY*/, {4});
        bw.write_unabbrev(ty_w, 2 /*TYPE_VOID*/, {});
        bw.write_unabbrev(ty_w, 16 /*TYPE_METADATA*/, {});
        bw.write_unabbrev(ty_w, 21 /*TYPE_FUNCTION*/, {0 /*vararg*/, 0 /*ret=void*/});
        bw.write_unabbrev(ty_w, 11 /*TYPE_POINTER*/, {2 /*elem=fn*/, 0 /*as*/});
        bw.exit_block(ty_w, ty_len);
    }

    // MOD_FUNCTION (v1 format: [type_id, cc, is_proto, linkage]) -> value_id = 0
    bw.write_unabbrev(mod_w, 8 /*MOD_FUNCTION*/, {3 /*ptr to fn*/, 0, 0 /*defined*/, 0});

    // FUNCTION_BLOCK (12) containing a function-local METADATA_BLOCK (15) BEFORE module metadata!
    // If function-local METADATA_BLOCK erroneously appended to mod.metadata, all module metadata
    // IDs below would shift and fail lookup.
    {
        const unsigned fn_w = 3;
        const size_t fn_len = bw.enter_subblock(mod_w, 12 /*BLK_FUNCTION*/, fn_w);
        bw.write_unabbrev(fn_w, 1 /*FUNC_DECLAREBLOCKS*/, {1});
        {
            const unsigned lmd_w = 3;
            const size_t lmd_len = bw.enter_subblock(fn_w, 15 /*BLK_METADATA*/, lmd_w);
            bw.write_unabbrev(lmd_w, 1 /*MD_STRING_OLD*/, str_vals("fn_local_dummy_1"));
            bw.write_unabbrev(lmd_w, 1 /*MD_STRING_OLD*/, str_vals("fn_local_dummy_2"));
            bw.exit_block(lmd_w, lmd_len);
        }
        bw.write_unabbrev(fn_w, 10 /*FUNC_INST_RET*/, {});
        bw.exit_block(fn_w, fn_len);
    }

    // VALUE_SYMTAB_BLOCK (14): assign name "xlatMtlMain" to value_id 0
    {
        const unsigned vst_w = 3;
        const size_t vst_len = bw.enter_subblock(mod_w, 14 /*BLK_VALUE_SYMTAB*/, vst_w);
        std::vector<uint64_t> rec;
        rec.push_back(0); // value_id 0
        if (use_fnentry) rec.push_back(1234); // dummy bitcode offset for VST_CODE_FNENTRY
        for (uint64_t ch : str_vals("xlatMtlMain")) rec.push_back(ch);
        bw.write_unabbrev(vst_w, use_fnentry ? 3u /*VST_CODE_FNENTRY*/ : 1u /*VST_CODE_ENTRY*/, rec);
        bw.exit_block(vst_w, vst_len);
    }

    // Module-level METADATA_BLOCK (15) with non-slotted MD_KIND (6) and MD_GLOBAL_DECL_ATTACHMENT (36)
    {
        const unsigned md_w = 3;
        const size_t md_len = bw.enter_subblock(mod_w, 15 /*BLK_METADATA*/, md_w);

        // Non-slotted records interleaved BEFORE and BETWEEN slotted nodes:
        bw.write_unabbrev(md_w, 6 /*MD_KIND*/, {0, 'd', 'b', 'g'});
        bw.write_unabbrev(md_w, 36 /*MD_GLOBAL_DECL_ATTACHMENT*/, {0, 0, 1});

        if (use_old_node) {
            // Slot 1 (0-based 0): empty outputs node !{}
            bw.write_unabbrev(md_w, 8 /*MD_OLD_NODE*/, {});
            // Non-slotted record between nodes:
            bw.write_unabbrev(md_w, 11 /*MD_ATTACHMENT*/, {0, 0, 0});
            // Slot 2 (0-based 1): empty inputs node !{}
            bw.write_unabbrev(md_w, 8 /*MD_OLD_NODE*/, {});
            // Slot 3 (0-based 2): entry node !{ptr @xlatMtlMain, !0, !1}
            bw.write_unabbrev(md_w, 8 /*MD_OLD_NODE*/, {
                3 /*ptr to fn*/, 0 /*val_id=0*/,
                1 /*metadata type*/, 0 /*0-based md 0*/,
                1 /*metadata type*/, 1 /*0-based md 1*/,
            });
            bw.write_unabbrev(md_w, 4 /*MD_NAME*/, str_vals("air.fragment"));
            bw.write_unabbrev(md_w, 10 /*MD_NAMED_NODE*/, {2 /*0-based md 2 -> slot 3*/});
        } else {
            // Modern MD_VALUE + MD_NODE in bitcode v1:
            // Slot 1 (0-based 0): MD_VALUE (ptr @xlatMtlMain)
            bw.write_unabbrev(md_w, 2 /*MD_VALUE*/, {3, 0});
            // Slot 2 (0-based 1): empty node !{}
            bw.write_unabbrev(md_w, 3 /*MD_NODE*/, {});
            // Slot 3 (0-based 2): entry node !{slot 1, slot 2, slot 2}
            bw.write_unabbrev(md_w, 3 /*MD_NODE*/, {1, 2, 2});
            bw.write_unabbrev(md_w, 4 /*MD_NAME*/, str_vals("air.fragment"));
            bw.write_unabbrev(md_w, 10 /*MD_NAMED_NODE*/, {2 /*0-based md 2 -> slot 3*/});
        }
        bw.exit_block(md_w, md_len);
    }

    bw.exit_block(mod_w, mod_len);
    return bw.bytes();
}

void run_case(bool use_old_node, bool use_fnentry) {
    const auto bc = build_v1_bitcode(use_old_node, use_fnentry);
    nm::air::AirModule mod;
    std::string err;
    const bool ok_bc = nm::air::parse_air_bitcode(bc.data(), bc.size(), mod, err);
    if (!ok_bc) {
        std::fprintf(stderr, "parse_air_bitcode failed (old=%d fnentry=%d): %s\n",
                     use_old_node, use_fnentry, err.c_str());
        assert(ok_bc);
    }
    const bool ok_md = nm::air::parse_air_metadata(mod, err);
    assert(ok_md);
    assert(mod.functions.size() == 1);
    assert(mod.functions[0].name == "xlatMtlMain");
    assert(mod.entries.size() == 1);
    assert(mod.entries[0].stage == nm::air::AirStage::Fragment);
    assert(mod.entries[0].func_name == "xlatMtlMain");
}

} // namespace

int main() {
    run_case(false, false);
    run_case(false, true);
    run_case(true, false);
    run_case(true, true);
    std::printf("PASS: test_bitcode_v1_metadata (VALUE_SYMTAB + fn-local MD isolation + MD_KIND/MD_GLOBAL_DECL_ATTACHMENT + MD_OLD_NODE, ASan/UBSan clean)\n");
    return 0;
}
