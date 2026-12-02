// SPDX-License-Identifier: MIT
#include "air_to_nir/air_cache_cabi.h"
#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <os/log.h>
#include <string>
#include <sys/stat.h>
#include <sys/mount.h>
#include <unordered_set>
#include <unistd.h>

namespace {

constexpr uid_t kOwner = 501;
constexpr uint32_t kChip = NM_AIR_CHIP_ADRENO_732;
constexpr char kSource[] = "/private/var/mobile/tmp/com.apple.backboardd/NativeAdrenoMetalV2-air-cache";
constexpr char kBacking[] = "/private/var/mobile/Library/Caches/org.unixnu.metal";
constexpr char kDestination[] = "/private/var/mobile/Library/Caches/org.unixnu.metal/air-v3";
constexpr char kSourceFcManifest[] =
    "/private/var/mobile/tmp/com.apple.backboardd/NativeAdrenoMetalV2-air-cache/fc-manifest.jsonl";
constexpr char kDestFcManifestTmp[] =
    "/private/var/mobile/Library/Caches/org.unixnu.metal/.backboardd-fc-manifest.jsonl.tmp";
constexpr char kDestFcManifest[] =
    "/private/var/mobile/Library/Caches/org.unixnu.metal/backboardd-fc-manifest.jsonl";
constexpr char kMount[] = "/System/Library/Extensions/NativeAdrenoMetal.cache";
constexpr char kMountedCache[] = "/System/Library/Extensions/NativeAdrenoMetal.cache/air-v3";
constexpr unsigned kMaxTracked = 4096;
constexpr off_t kMaxBytesPerScan = 8 * 1024 * 1024;

bool trusted(const struct stat &st) {
    return (st.st_uid == kOwner || st.st_uid == 0) && !(st.st_mode & 0022);
}

DIR *open_directory(int parent, const char *path) {
    const int fd = openat(parent, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return nullptr;
    struct stat st{};
    if (fstat(fd, &st) || !trusted(st)) {
        close(fd);
        errno = EACCES;
        return nullptr;
    }
    DIR *dir = fdopendir(fd);
    if (!dir) close(fd);
    return dir;
}

int hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

bool shard_name(const char *name) {
    return strlen(name) == 2 && hex_digit(name[0]) >= 0 && hex_digit(name[1]) >= 0;
}

bool entry_key(const char *name, const char *first, const char *second, NmAirCacheKey &key) {
    constexpr size_t digits = NM_AIR_CACHE_KEY_HEX_LEN - 1;
    if (strlen(name) != digits + 6 || strcmp(name + digits, ".nmir3") ||
        strncmp(name, first, 2) || strncmp(name + 2, second, 2)) return false;
    for (size_t i = 0; i < digits; i += 2) {
        const int hi = hex_digit(name[i]);
        const int lo = hex_digit(name[i + 1]);
        if (hi < 0 || lo < 0) return false;
        key.bytes[i / 2] = static_cast<uint8_t>((hi << 4) | lo);
    }
    memcpy(key.hex, name, digits);
    return true;
}

template <typename Visit>
void scan_entries(DIR *root, Visit visit) {
    while (const auto *first = readdir(root)) {
        if (!shard_name(first->d_name)) continue;
        DIR *level1 = open_directory(dirfd(root), first->d_name);
        if (!level1) continue;
        while (const auto *second = readdir(level1)) {
            if (!shard_name(second->d_name)) continue;
            DIR *level2 = open_directory(dirfd(level1), second->d_name);
            if (!level2) continue;
            while (const auto *item = readdir(level2)) {
                NmAirCacheKey key{};
                if (!entry_key(item->d_name, first->d_name, second->d_name, key)) continue;
                struct stat st{};
                if (!fstatat(dirfd(level2), item->d_name, &st, AT_SYMLINK_NOFOLLOW) &&
                    S_ISREG(st.st_mode) && trusted(st)) visit(key, st.st_size);
            }
            closedir(level2);
        }
        closedir(level1);
    }
}

bool prepare_destination() {
    struct statfs mount{};
    if (statfs(kMount, &mount) || !(mount.f_flags & MNT_RDONLY) ||
        strcmp(mount.f_fstypename, "bindfs") || strcmp(mount.f_mntonname, kMount)) return false;
    DIR *backing = open_directory(AT_FDCWD, kBacking);
    if (!backing) return false;
    const int fd = dirfd(backing);
    if (mkdirat(fd, "air-v3", 0755) == 0) (void)fsync(fd);
    DIR *destination = open_directory(fd, "air-v3");
    closedir(backing);
    if (!destination) return false;
    closedir(destination);
    return true;
}

bool shared_hit(const NmAirCacheKey &key) {
    NmAirCompiledShader shader{};
    if (nm_air_cache_load_system(kMount, kOwner, kChip, &key, &shader) != NM_AIR_CACHE_HIT) return false;
    nm_air_shader_free(&shader);
    return true;
}

void mirror_backboardd_fc_manifest() {
    const int inFd = open(kSourceFcManifest, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (inFd < 0) return;
    struct stat st{};
    if (fstat(inFd, &st) != 0 || !S_ISREG(st.st_mode) || !trusted(st) ||
        st.st_size <= 0 || st.st_size > 4 * 1024 * 1024) {
        close(inFd);
        return;
    }
    static off_t lastSize = -1;
    static time_t lastMtimeSec = 0;
    static long lastMtimeNsec = -1;
    if (st.st_size == lastSize &&
        st.st_mtimespec.tv_sec == lastMtimeSec &&
        st.st_mtimespec.tv_nsec == lastMtimeNsec) {
        close(inFd);
        return;
    }
    std::string buf(static_cast<size_t>(st.st_size), '\0');
    size_t got = 0;
    while (got < buf.size()) {
        const ssize_t n = read(inFd, buf.data() + got, buf.size() - got);
        if (n <= 0) break;
        got += static_cast<size_t>(n);
    }
    close(inFd);
    if (got == 0) return;
    buf.resize(got);

    (void)unlink(kDestFcManifestTmp);
    const int outFd = open(kDestFcManifestTmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (outFd < 0) return;
    size_t put = 0;
    bool ok = true;
    while (put < buf.size()) {
        const ssize_t n = write(outFd, buf.data() + put, buf.size() - put);
        if (n <= 0) {
            ok = false;
            break;
        }
        put += static_cast<size_t>(n);
    }
    if (ok && (fchmod(outFd, 0644) != 0 || fsync(outFd) != 0)) {
        ok = false;
    }
    close(outFd);
    if (!ok || rename(kDestFcManifestTmp, kDestFcManifest) != 0) {
        (void)unlink(kDestFcManifestTmp);
        return;
    }
    lastSize = st.st_size;
    lastMtimeSec = st.st_mtimespec.tv_sec;
    lastMtimeNsec = st.st_mtimespec.tv_nsec;
    os_log(OS_LOG_DEFAULT, "NativeMetal AIR worker mirrored fc-manifest bytes=%zu path=%{public}s",
           buf.size(), kDestFcManifest);
}

void publish_new_entries() {
    static unsigned poll = 0;
    static int last_state = -1;
    static int last_source_error = -1;
    static unsigned shared_entries = 0;
    static std::unordered_set<std::string> verified;
    if (!prepare_destination()) {
        if (last_state != 0) os_log_error(OS_LOG_DEFAULT, "NativeMetal AIR worker waiting for shared mount/backing");
        last_state = 0;
        return;
    }
    const bool refresh = last_state != 1 || ++poll % 20 == 0;
    if (refresh) {
        DIR *mounted = open_directory(AT_FDCWD, kMountedCache);
        if (!mounted) {
            if (last_state != 2) os_log_error(OS_LOG_DEFAULT, "NativeMetal AIR worker shared namespace unavailable");
            last_state = 2;
            return;
        }
        unsigned on_disk = 0;
        scan_entries(mounted, [&](const NmAirCacheKey &, off_t) { ++on_disk; });
        closedir(mounted);
        if (last_state != 1 || on_disk != shared_entries) {
            os_log(OS_LOG_DEFAULT, "NativeMetal AIR worker shared_entries=%u path=%{public}s",
                   on_disk, kMountedCache);
        }
        shared_entries = on_disk;
        verified.clear();
    }
    last_state = 1;

    DIR *source = open_directory(AT_FDCWD, kSource);
    if (!source) {
        const int error = errno;
        if (error != ENOENT && last_source_error != error) {
            os_log_error(OS_LOG_DEFAULT, "NativeMetal AIR worker private cache unavailable errno=%d", error);
        }
        last_source_error = error;
        return;
    }
    last_source_error = 0;
    unsigned stored = 0, rejected = 0;
    NmAirCacheStatus last_error = NM_AIR_CACHE_HIT;
    off_t bytes_left = kMaxBytesPerScan;
    scan_entries(source, [&](const NmAirCacheKey &key, off_t size) {
        if (size < 128 || size > bytes_left || verified.contains(key.hex)) return;
        bytes_left -= size;
        if (!shared_hit(key)) {
            const auto status = nm_air_cache_promote_owned(kSource, kDestination, kOwner, kChip, &key);
            if (status != NM_AIR_CACHE_STORED || !shared_hit(key)) {
                ++rejected;
                last_error = status == NM_AIR_CACHE_STORED ? NM_AIR_CACHE_ERR_IO : status;
                return;
            }
            ++stored;
        }
        if (verified.size() < kMaxTracked) verified.emplace(key.hex);
    });
    closedir(source);
    static NmAirCacheStatus previous_error = NM_AIR_CACHE_HIT;
    if (rejected && (refresh || previous_error != last_error)) {
        os_log_error(OS_LOG_DEFAULT, "NativeMetal AIR worker rejected=%u status=%d", rejected, int(last_error));
    }
    previous_error = last_error;
    if (stored) {
        os_log(OS_LOG_DEFAULT, "NativeMetal AIR worker published=%u verified_in_shared_mount=%zu",
               stored, verified.size());
    }
    mirror_backboardd_fc_manifest();
}

} // namespace

int main() {
    if (geteuid() != kOwner) return 77;
    umask(0022);
    const auto queue = dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0);
    static const auto timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (!timer) return 69;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                              15 * NSEC_PER_SEC, 3 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ publish_new_entries(); });
    dispatch_resume(timer);
    dispatch_main();
}
