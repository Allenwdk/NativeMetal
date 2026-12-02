// SPDX-License-Identifier: MIT
#include "air_to_nir/air_cache_cabi.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    const auto work = std::filesystem::absolute(argv[1]);
    const auto mount = work / "system";
    const auto cache = mount / "air-v3";
    const auto local = work / "private";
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
    NmAirCacheEntry *prepared = nullptr;
    assert(nm_air_cache_encode(&key, &source, &prepared) == NM_AIR_CACHE_ENCODED);
    assert(nm_air_cache_entry_size(prepared) > sizeof(binary));
    binary[0] = 255;
    // The compositor stores the serialized bytes privately before the worker runs.
    const pid_t publisher = fork();
    assert(publisher >= 0);
    if (publisher == 0) {
        const auto status = nm_air_cache_publish(local.c_str(), prepared);
        _exit(status == NM_AIR_CACHE_STORED ? 0 : 1);
    }
    int status = 0;
    assert(waitpid(publisher, &status, 0) == publisher && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    nm_air_cache_entry_free(prepared);
    binary[0] = 0;
    assert(nm_air_cache_load_system(mount.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                    &key, &result) == NM_AIR_CACHE_MISS);
    assert(nm_air_cache_promote_owned(local.c_str(), cache.c_str(), owner, NM_AIR_CHIP_ADRENO_740,
                                      &key) == NM_AIR_CACHE_ERR_MISMATCH);
    const auto local_link = local.parent_path() / "private-link";
    std::filesystem::create_directory_symlink(local, local_link);
    assert(nm_air_cache_promote_owned(local_link.c_str(), cache.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                      &key) == NM_AIR_CACHE_ERR_IO);
    const auto shard = cache / "00";
    std::filesystem::create_directory_symlink(local / "00", shard);
    assert(nm_air_cache_promote_owned(local.c_str(), cache.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                      &key) == NM_AIR_CACHE_ERR_IO);
    std::filesystem::remove(shard);
    assert(nm_air_cache_promote_owned(local.c_str(), cache.c_str(), owner, NM_AIR_CHIP_ADRENO_732,
                                      &key) == NM_AIR_CACHE_STORED);
    std::filesystem::remove_all(local);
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
    std::puts("PASS: private AIR promotion, warm system reads, chip and branchstack guards, modes and links");
}
