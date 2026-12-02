// SPDX-License-Identifier: MIT
#include "air_to_nir/air_to_nir_cabi.h"

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <vector>

namespace {

bool check_f32_fine_derivatives(const NmAirCompiledShader &shader, uint8_t has_secondary_textures) {
    const char *code = shader.disasm_utf8;
    const bool precise = code && std::strstr(code, "dsxpp.1.p") && std::strstr(code, "dsypp.1.p") &&
                         !std::strstr(code, "dsx (") && !std::strstr(code, "dsy (");
    if (!precise) {
        std::fprintf(stderr, "Celosia secondary textures=%u: missing precise IR3 derivatives\n",
                     has_secondary_textures);
        return false;
    }
    if (std::strstr(code, "dsxpp.1 (x)hr") || std::strstr(code, "dsxpp.1.p (x)hr") ||
        std::strstr(code, "dsypp.1 (x)hr") || std::strstr(code, "dsypp.1.p (x)hr")) {
        std::fprintf(stderr, "Celosia secondary textures=%u: half-register dsxpp/dsypp emitted\n",
                     has_secondary_textures);
        return false;
    }
    if (!shader.ir3_bytes || shader.ir3_byte_count == 0 || (shader.ir3_byte_count % 8u) != 0) {
        std::fprintf(stderr, "Celosia secondary textures=%u: invalid IR3 binary size %zu\n",
                     has_secondary_textures, shader.ir3_byte_count);
        return false;
    }

    uint32_t dsxpp_count = 0;
    uint32_t dsypp_count = 0;
    for (size_t offset = 0; offset + 8u <= shader.ir3_byte_count; offset += 8u) {
        uint64_t qw = 0;
        std::memcpy(&qw, shader.ir3_bytes + offset, sizeof(qw));
        const uint32_t cat = static_cast<uint32_t>((qw >> 61) & 0x7u);
        const uint32_t opc = static_cast<uint32_t>((qw >> 54) & 0x1fu);
        if (cat != 5u) continue;
        if (opc == 14u || opc == 15u) {
            std::fprintf(stderr, "Celosia secondary textures=%u: coarse dsx/dsy opcode %u encoded\n",
                         has_secondary_textures, opc);
            return false;
        }
        if (opc == 24u || opc == 25u) {
            const uint32_t full = static_cast<uint32_t>(qw & 0x1u);
            const uint32_t type = static_cast<uint32_t>((qw >> 44) & 0x7u);
            if (full != 1u || type != 1u) {
                std::fprintf(stderr,
                             "Celosia secondary textures=%u: non-f32 fine derivative qw=0x%016llx FULL=%u TYPE=%u\n",
                             has_secondary_textures, static_cast<unsigned long long>(qw), full, type);
                return false;
            }
            if (opc == 24u) ++dsxpp_count;
            if (opc == 25u) ++dsypp_count;
        }
    }
    if (dsxpp_count != 2u || dsypp_count != 2u) {
        std::fprintf(stderr, "Celosia secondary textures=%u: expected 2 dsxpp + 2 dsypp, got %u + %u\n",
                     has_secondary_textures, dsxpp_count, dsypp_count);
        return false;
    }
    return true;
}

} // namespace

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    std::ifstream file(argv[1], std::ios::binary);
    const std::vector<uint8_t> metallib((std::istreambuf_iterator<char>(file)), {});
    NmAirCompiler *compiler = nullptr;
    if (metallib.empty() || nm_air_compiler_create(NM_AIR_CHIP_ADRENO_732, &compiler) != NM_AIR_OK) return 2;

    NmAirCompileRequest request{};
    request.metallib_bytes = metallib.data();
    request.metallib_size = metallib.size();
    request.function_name = "celosia::fragmentShader";
    request.flags = NM_AIR_FLAG_ALLOW_FP16 | NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_FS_DESC_SET_1 |
                    NM_AIR_FLAG_CAPTURE_DISASM | NM_AIR_FLAG_RASTER_SAMPLES_4;
    NmAirFuncConstValue constants[2]{};
    for (uint32_t index = 0; index < 2; ++index) {
        constants[index].index = index;
        constants[index].type = NM_AIR_FC_BOOL;
        constants[index].size = 1;
    }
    constants[1].data[0] = 1; // isiPad
    request.func_constants = constants;
    request.func_constant_count = 2;

    bool passed = true;
    for (uint8_t has_secondary_textures : {uint8_t{0}, uint8_t{1}}) {
        constants[0].data[0] = has_secondary_textures;
        NmAirCompiledShader shader{};
        const auto status = nm_air_compile(compiler, &request, &shader);
        if (status != NM_AIR_OK) {
            std::fprintf(stderr, "Celosia secondary textures=%u: compile failed status=%d %s\n",
                         has_secondary_textures, status, shader.error_detail_utf8 ? shader.error_detail_utf8 : "");
            passed = false;
        } else {
            passed &= check_f32_fine_derivatives(shader, has_secondary_textures);
        }
        nm_air_shader_free(&shader);
    }
    nm_air_compiler_destroy(compiler);
    return passed ? 0 : 1;
}
