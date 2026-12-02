// SPDX-License-Identifier: MIT
#include "air_to_nir/air_cache_cabi.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    const auto mount = std::filesystem::path(argv[1]) / "system";
    const auto cache = mount / "air-v3";
    std::filesystem::create_directories(cache);
    const auto owner = getuid();

    NmAirCacheKey key{};
    std::memset(key.hex, '0', sizeof(key.hex) - 1);
    uint8_t binary[16]{};
    NmAirCompiledShader source{};
    source.ir3_bytes = binary;
    source.ir3_byte_count = sizeof(binary);
    source.reflection.binary_bytes = sizeof(binary);
    source.reflection.chip_id = NM_AIR_CHIP_ADRENO_732;
    source.reflection.stage = NM_AIR_STAGE_COMPUTE;
    source.reflection.branchstack = NM_AIR_MAX_BRANCHSTACK;
    NmAirCompiledShader result{};

    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                    &key, &result) == NM_AIR_CACHE_MISS);
    assert(nm_air_cache_store(cache.c_str(), &key, &source) == NM_AIR_CACHE_STORED);
    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                    &key, &result) == NM_AIR_CACHE_HIT);
    assert(result.ir3_byte_count == sizeof(binary) &&
           std::memcmp(result.ir3_bytes, binary, sizeof(binary)) == 0 &&
           result.reflection.branchstack == NM_AIR_MAX_BRANCHSTACK);
    nm_air_shader_free(&result);
    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_740,
                                    &key, &result) == NM_AIR_CACHE_ERR_MISMATCH);
    source.reflection.branchstack = 91457812;
    assert(nm_air_cache_store(cache.c_str(), &key, &source) == NM_AIR_CACHE_ERR_INVALID);

    const auto shard = cache / "00";
    const auto entry = shard / "00" / (std::string(key.hex) + ".nmir3");
    assert(chmod(entry.c_str(), 0664) == 0);
    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                    &key, &result) == NM_AIR_CACHE_ERR_IO);
    assert(chmod(entry.c_str(), 0644) == 0);
    const auto moved = cache / "saved";
    std::filesystem::rename(shard, moved);
    std::filesystem::create_directory_symlink("saved", shard);
    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                    &key, &result) == NM_AIR_CACHE_ERR_IO);
    std::puts("PASS: system AIR cold/warm reads, chip and branchstack guards, modes and links");
}
