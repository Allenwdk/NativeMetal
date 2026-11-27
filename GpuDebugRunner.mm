// GpuDebugRunner.mm - Isolated gpu-debug automated verification runner for sheng (Adreno 740).
// Supports NativeMetal (NativeAdrenoMetalV2) verification with zero silent fallback,
// ShengApiBoundary (7 bit-exact cases), live YCbCr NV12 video pacing, Desktop/WindowServer
// drag + Control Center, and live Safari/Chromium https://testufo.com/ 120 Hz verification.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <IOSurface/IOSurface.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <mach/mach_time.h>
#include <libproc.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <signal.h>
#import <errno.h>
#import <math.h>
#import <unistd.h>
#import <mach-o/dyld.h>
#include <algorithm>
#include <memory>
#include <mutex>
#include <vector>

static FILE *reportFile = NULL;
static FILE *diagMirror = NULL;
static unsigned failures = 0;
static volatile sig_atomic_t timeoutFD = STDERR_FILENO;
static volatile sig_atomic_t mirrorFD = -1;
static double launchMonotonic = 0.0;
static time_t bootEpoch = 0;

// Keep 6-minute autoreset=360 watchdog intact: BootDiagExport runs ~25s before reset (t~335s),
// so runner MUST finish cleanly before FinishByUptime (325s).
enum { InitializationSeconds = 20, ActionSeconds = 225, FinishByUptime = 325 };

static NSString *const kSupportDir = @"/Library/Application Support/PersonalPatches/gpu-debug";
static NSString *const kTestRoot   = @"/Users/Shared/unixnu-test";
static NSString *const kBundleDir  = @"/Library/GPUBundles/NativeAdrenoMetal.bundle";
static NSString *const kTestUfoURL = @"https://testufo.com/";

static double nowSec(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_continuous_time() * (double)tb.numer / (double)tb.denom / 1e9;
}

static double elapsedSinceBoot(void) {
    double sinceLaunch = [NSProcessInfo processInfo].systemUptime - launchMonotonic;
    if (!isfinite(sinceLaunch) || sinceLaunch < 0) sinceLaunch = 0;
    time_t now = time(NULL);
    if (bootEpoch > 0 && now >= bootEpoch) {
        double wall = (double)(now - bootEpoch);
        if (wall >= sinceLaunch && wall <= sinceLaunch + 240.0) {
            return wall;
        }
    }
    return sinceLaunch + 60.0;
}

static double wiredMemoryMiB(void) {
    vm_statistics64_data_t vmstat = {};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t pageSize = 4096;
    host_page_size(mach_host_self(), &pageSize);
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vmstat, &count) != KERN_SUCCESS) {
        return -1.0;
    }
    return ((double)vmstat.wire_count * (double)pageSize) / (1024.0 * 1024.0);
}

static pid_t findProcessPidByName(NSString *targetName) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return -1;
    std::vector<uint8_t> buf(size);
    if (sysctl(mib, 4, buf.data(), &size, NULL, 0) != 0) return -1;
    size_t count = size / sizeof(struct kinfo_proc);
    const struct kinfo_proc *procs = reinterpret_cast<const struct kinfo_proc *>(buf.data());
    const char *needle = targetName.UTF8String;
    for (size_t i = 0; i < count; ++i) {
        if (strcmp(procs[i].kp_proc.p_comm, needle) == 0) {
            return procs[i].kp_proc.p_pid;
        }
    }
    return -1;
}

static NSArray<NSNumber *> *findPidsContaining(NSString *substr) {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return out;
    std::vector<uint8_t> buf(size);
    if (sysctl(mib, 4, buf.data(), &size, NULL, 0) != 0) return out;
    size_t count = size / sizeof(struct kinfo_proc);
    const struct kinfo_proc *procs = reinterpret_cast<const struct kinfo_proc *>(buf.data());
    NSString *lower = substr.lowercaseString;
    for (size_t i = 0; i < count; ++i) {
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 0) continue;
        // Avoid MAXCOMLEN=16 truncation of kp_proc.p_comm by querying full proc_pidpath and proc_name.
        char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {0};
        char nameBuf[256] = {0};
        NSString *fullPath = (proc_pidpath(pid, pathBuf, sizeof(pathBuf)) > 0)
            ? ([NSString stringWithUTF8String:pathBuf] ?: @"") : @"";
        NSString *fullName = (proc_name(pid, nameBuf, sizeof(nameBuf)) > 0)
            ? ([NSString stringWithUTF8String:nameBuf] ?: @"") : @"";
        NSString *comm = [NSString stringWithUTF8String:procs[i].kp_proc.p_comm] ?: @"";
        if ([fullPath.lowercaseString containsString:lower] ||
            [fullName.lowercaseString containsString:lower] ||
            [comm.lowercaseString containsString:lower]) {
            [out addObject:@(pid)];
        }
    }
    return out;
}

static void recordStatus(NSString *step, NSString *status, NSString *detail) {
    if ([status isEqualToString:@"FAIL"]) ++failures;
    NSDictionary *row = @{@"time": [[NSDate date] description], @"step": step,
                          @"result": status, @"detail": detail ?: @""};
    NSData *data = [NSJSONSerialization dataWithJSONObject:row options:0 error:NULL];
    fprintf(reportFile ?: stderr, "%.*s\n", (int)data.length, (const char *)data.bytes);
    fflush(reportFile ?: stderr);
    if (diagMirror) {
        fprintf(diagMirror, "%.*s\n", (int)data.length, (const char *)data.bytes);
        fflush(diagMirror);
    }
}

static void record(NSString *step, BOOL ok, NSString *detail) {
    recordStatus(step, ok ? @"PASS" : @"FAIL", detail);
}

static void recordSessionState(NSString *step) {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) {
        recordStatus(step, @"INFO", @"CGSessionCopyCurrentDictionary returned NULL");
        return;
    }
    NSDictionary *dict = (__bridge NSDictionary *)session;
    id locked = dict[@"CGSSessionScreenIsLocked"];
    id onConsole = dict[(__bridge NSString *)kCGSessionOnConsoleKey];
    id loginDone = dict[(__bridge NSString *)kCGSessionLoginDoneKey];
    NSString *detail = [NSString stringWithFormat:@"locked=%@ onConsole=%@ loginDone=%@ rawUptime=%.1f elapsedBoot=%.1f wiredMiB=%.1f",
                        locked ?: @"nil", onConsole ?: @"nil", loginDone ?: @"nil",
                        [NSProcessInfo processInfo].systemUptime, elapsedSinceBoot(), wiredMemoryMiB()];
    CFRelease(session);
    recordStatus(step, @"INFO", detail);
}

static unsigned remainingBudget(double uptime, unsigned limit) {
    if (!isfinite(uptime) || uptime < 0 || uptime >= FinishByUptime) return 0;
    unsigned remaining = (unsigned)floor(FinishByUptime - uptime);
    return remaining < limit ? remaining : limit;
}

static void deadlineExpired(int signalNumber) {
    (void)signalNumber;
    const char row[] = "{\"step\":\"deadline\",\"result\":\"FAIL\","
                       "\"detail\":\"Time budget exhausted; see the last START event\"}\n";
    ssize_t ignored = write((int)timeoutFD, row, sizeof(row) - 1);
    (void)ignored;
    if (mirrorFD >= 0) {
        ssize_t ignoredMirror = write((int)mirrorFD, row, sizeof(row) - 1);
        (void)ignoredMirror;
    }
    _exit(124);
}

static unsigned armBudget(NSString *phase, unsigned limit) {
    double rawUptime = [NSProcessInfo processInfo].systemUptime;
    double elapsed = elapsedSinceBoot();
    unsigned seconds = remainingBudget(elapsed, limit);
    record(@"time-budget", seconds > 0,
           [NSString stringWithFormat:@"%@ - %u seconds available at boot+%.1fs (rawUptime=%.1f); finish before %u",
            phase, seconds, elapsed, rawUptime, FinishByUptime]);
    if (seconds) alarm(seconds);
    return seconds;
}

static NSString *bootArgsString(void) {
    char args[2048] = {0};
    size_t size = sizeof(args) - 1;
    if (sysctlbyname("kern.bootargs", args, &size, NULL, 0)) return @"";
    return [NSString stringWithUTF8String:args] ?: @"";
}

static NSString *bootArgValue(NSString *key) {
    NSString *prefix = [key stringByAppendingString:@"="];
    NSArray *tokens = [bootArgsString() componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    for (NSString *tok in tokens) {
        if ([tok hasPrefix:prefix]) return [tok substringFromIndex:prefix.length];
    }
    return nil;
}

static BOOL selected(void) {
    NSArray *tokens = [bootArgsString() componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    return [tokens containsObject:@"build-tag=gpu-debug"] &&
           [tokens containsObject:@"autoreset=360"] && ![tokens containsObject:@"m2v-dev=1"];
}

static NSString *appleScriptWithTimeout(NSString *source, NSString *step, unsigned timeoutSec, BOOL *okOut) {
    recordStatus(step, @"START", [NSString stringWithFormat:@"Apple event timeout: %u seconds", timeoutSec]);
    NSDictionary *error = nil;
    NSString *bounded = [NSString stringWithFormat:@"with timeout of %u seconds\n%@\nend timeout", timeoutSec, source];
    NSAppleScript *script = [[NSAppleScript alloc] initWithSource:bounded];
    NSAppleEventDescriptor *result = [script executeAndReturnError:&error];
    BOOL ok = result != nil && error == nil;
    if (okOut) *okOut = ok;
    record(step, ok, ok ? (result.stringValue ?: @"Apple event completed") : error.description);
    return ok ? (result.stringValue ?: @"") : @"";
}

static NSString *appleScriptWithOutput(NSString *source, NSString *step, BOOL *okOut) {
    return appleScriptWithTimeout(source, step, 25, okOut);
}

static BOOL appleScript(NSString *source, NSString *step) {
    BOOL ok = NO;
    (void)appleScriptWithTimeout(source, step, 15, &ok);
    return ok;
}

static void pumpRunLoop(double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    [[NSRunLoop currentRunLoop] runUntilDate:until];
}

// ============================================================================
// Standard 06_FINAL_ACCEPTANCE_MATRIX.md JSON Case Builder
// ============================================================================
struct RunEnvMeta {
    NSString *driverRev;
    NSString *backend;
    NSString *buildType;
    NSString *displayMode;
    NSString *powerMode;
    NSString *thermalState;
    NSString *rawLogPath;
};

static NSMutableDictionary *makeAcceptanceCase(
    const RunEnvMeta &env,
    NSString *caseName,
    NSString *result,
    NSString *errorClass,
    int frames,
    double deadlineMs,
    double avgFps,
    double p50Ms,
    double p95Ms,
    double p99Ms,
    double onePctLowFps,
    double pointOnePctLowFps,
    double longestFrameMs,
    int missedDeadlines,
    double cpuSubmitP95,
    double gpuExecP95,
    double presentLatencyP95,
    int windowserverCrashes,
    double wiredDeltaMb,
    NSString *notes
) {
    double missRatio = (frames > 0) ? ((double)missedDeadlines / (double)frames) : 0.0;
    return [NSMutableDictionary dictionaryWithDictionary:@{
        @"case": caseName ?: @"unknown",
        @"driver_rev": env.driverRev ?: @"unknown",
        @"backend": env.backend ?: @"unknown",
        @"build_type": env.buildType ?: @"debug_diagnostic",
        @"display_mode": env.displayMode ?: @"unknown",
        @"power_mode": env.powerMode ?: @"unknown",
        @"thermal_state": env.thermalState ?: @"initial",
        @"result": result ?: @"not_tested",
        @"error_class": errorClass ?: @"none",
        @"frames": @(frames),
        @"deadline_ms": @(deadlineMs),
        @"avg_fps": @(avgFps),
        @"p50_ms": @(p50Ms),
        @"p95_ms": @(p95Ms),
        @"p99_ms": @(p99Ms),
        @"one_percent_low_fps": @(onePctLowFps),
        @"point_one_percent_low_fps": @(pointOnePctLowFps),
        @"longest_frame_ms": @(longestFrameMs),
        @"missed_deadlines": @(missedDeadlines),
        @"missed_deadline_ratio": @(missRatio),
        @"cpu_submit_ms_p95": @(cpuSubmitP95),
        @"gpu_exec_ms_p95": @(gpuExecP95),
        @"present_latency_ms_p95": @(presentLatencyP95),
        @"gmem_hit_ratio": [NSNull null],
        @"ubwc_ratio": [NSNull null],
        @"ext_bw_gbps": [NSNull null],
        @"cache_maint_mb_s": [NSNull null],
        @"gmem_passes": [NSNull null],
        @"gmem_fused_pass_count": [NSNull null],
        @"sysmem_passes": [NSNull null],
        @"bo_memory": [NSNull null],
        @"gpu_faults": @0,
        @"windowserver_crashes": @(windowserverCrashes),
        @"wired_delta_mb": @(wiredDeltaMb),
        @"raw_log_path": env.rawLogPath ?: @"",
        @"notes": notes ?: @"",
    }];
}

static double percentile(const std::vector<double> &sorted, double pct) {
    if (sorted.empty()) return 0.0;
    double idx = (pct / 100.0) * (double)(sorted.size() - 1);
    size_t lo = (size_t)floor(idx);
    size_t hi = (size_t)ceil(idx);
    if (lo >= sorted.size()) lo = sorted.size() - 1;
    if (hi >= sorted.size()) hi = sorted.size() - 1;
    double frac = idx - (double)lo;
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

static void writeJsonFile(id obj, NSString *path) {
    if (!obj || !path.length) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted error:NULL];
    if (data) [data writeToFile:path atomically:YES];
}

// ============================================================================
// NativeAdrenoMetalV2 Telemetry Snapshot & Acceptance Matrix Metrics
// ============================================================================
@protocol NMV2TelemetryDevice <NSObject>
@optional
- (NSDictionary<NSString *, NSNumber *> *)nmTelemetrySnapshot;
- (void)nmResetTelemetry;
@end

static NSDictionary *queryDeviceTelemetry(id<MTLDevice> dev) {
    if (!dev || ![dev respondsToSelector:@selector(nmTelemetrySnapshot)]) return nil;
    id snap = [(id<NMV2TelemetryDevice>)dev nmTelemetrySnapshot];
    return [snap isKindOfClass:[NSDictionary class]] ? (NSDictionary *)snap : nil;
}

static uint64_t telemetryU64(NSDictionary *snap, NSString *key) {
    if (![snap isKindOfClass:[NSDictionary class]]) return 0ULL;
    id v = snap[key];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v unsignedLongLongValue] : 0ULL;
}

static uint64_t telemetryDeltaU64(NSDictionary *before, NSDictionary *after, NSString *key) {
    uint64_t b = telemetryU64(before, key);
    uint64_t a = telemetryU64(after, key);
    return (a >= b) ? (a - b) : a;
}

static NSDictionary *computeTelemetryMetrics(NSDictionary *before, NSDictionary *after, double elapsedSec) {
    BOOL hasAfter = ([after isKindOfClass:[NSDictionary class]] && after.count > 0);
    BOOL hasBefore = ([before isKindOfClass:[NSDictionary class]] && before.count > 0);
    if (!hasAfter && !hasBefore) return nil;
    NSDictionary *endSnap = hasAfter ? after : before;

    uint64_t gmemPasses = telemetryDeltaU64(before, endSnap, @"gmem_pass_count");
    uint64_t gmemFusedPasses = telemetryDeltaU64(before, endSnap, @"gmem_fused_pass_count");
    uint64_t sysmemPasses = telemetryDeltaU64(before, endSnap, @"sysmem_pass_count");
    uint64_t logicalGmemPasses = gmemPasses + gmemFusedPasses;
    uint64_t totalPasses = logicalGmemPasses + sysmemPasses;
    uint64_t ubwcPasses = telemetryDeltaU64(before, endSnap, @"ubwc_pass_count");

    uint64_t ubwcAllocs = telemetryDeltaU64(before, endSnap, @"ubwc_alloc_count");
    uint64_t linearAllocs = telemetryDeltaU64(before, endSnap, @"linear_alloc_count");
    uint64_t tiledAllocs = telemetryDeltaU64(before, endSnap, @"tiled_alloc_count");
    uint64_t totalAllocs = ubwcAllocs + linearAllocs + tiledAllocs;

    uint64_t cleanCalls = telemetryDeltaU64(before, endSnap, @"cache_clean_calls");
    uint64_t cleanBytes = telemetryDeltaU64(before, endSnap, @"cache_clean_bytes");
    uint64_t invCalls = telemetryDeltaU64(before, endSnap, @"cache_invalidate_calls");
    uint64_t invBytes = telemetryDeltaU64(before, endSnap, @"cache_invalidate_bytes");
    uint64_t totalCacheBytes = cleanBytes + invBytes;

    uint64_t submitCount = telemetryDeltaU64(before, endSnap, @"submit_count");
    uint64_t completedCount = telemetryDeltaU64(before, endSnap, @"completed_count");

    id gmemHitRatio = (totalPasses > 0) ? @((double)logicalGmemPasses / (double)totalPasses) : [NSNull null];
    id ubwcAllocRatio = (totalAllocs > 0) ? @((double)ubwcAllocs / (double)totalAllocs) : [NSNull null];
    id ubwcPassRatio = (totalPasses > 0) ? @((double)ubwcPasses / (double)totalPasses) : [NSNull null];
    id ubwcRatio = (totalAllocs > 0) ? ubwcAllocRatio : ubwcPassRatio;
    id cacheMaintMbS = (elapsedSec > 0.0 && isfinite(elapsedSec))
        ? @(((double)totalCacheBytes / (1024.0 * 1024.0)) / elapsedSec)
        : [NSNull null];

    uint64_t allocatedBytes = telemetryU64(endSnap, @"allocated_bytes");
    uint64_t residentBytes = telemetryU64(endSnap, @"resident_bytes");
    uint64_t inflightBytes = telemetryU64(endSnap, @"inflight_bytes");
    BOOL hasDriverReclaimable = [endSnap[@"reclaimable_bytes"] isKindOfClass:[NSNumber class]];
    uint64_t reclaimableBytes = hasDriverReclaimable
        ? telemetryU64(endSnap, @"reclaimable_bytes")
        : ((residentBytes >= inflightBytes) ? (residentBytes - inflightBytes) : 0ULL);
    NSString *reclaimableSource = hasDriverReclaimable ? @"driver" : @"derived_resident_minus_inflight";

    NSDictionary *boMem = @{
        @"allocated_bytes": @(allocatedBytes),
        @"resident_bytes": @(residentBytes),
        @"in_flight_bytes": @(inflightBytes),
        @"reclaimable_bytes": @(reclaimableBytes),
        @"allocated_mb": @((double)allocatedBytes / (1024.0 * 1024.0)),
        @"resident_mb": @((double)residentBytes / (1024.0 * 1024.0)),
        @"in_flight_mb": @((double)inflightBytes / (1024.0 * 1024.0)),
        @"reclaimable_mb": @((double)reclaimableBytes / (1024.0 * 1024.0)),
        @"reclaimable_source": reclaimableSource,
        @"active_resources": @(telemetryU64(endSnap, @"active_resources")),
        @"inflight_batches": @(telemetryU64(endSnap, @"inflight_batches")),
    };

    return @{
        @"elapsed_sec": @(elapsedSec),
        @"gmem_hit_ratio": gmemHitRatio,
        @"ubwc_ratio": ubwcRatio,
        @"ubwc_alloc_ratio": ubwcAllocRatio,
        @"ubwc_pass_ratio": ubwcPassRatio,
        @"cache_maint_mb_s": cacheMaintMbS,
        @"gmem_passes": @(gmemPasses),
        @"gmem_fused_pass_count": @(gmemFusedPasses),
        @"sysmem_passes": @(sysmemPasses),
        @"ubwc_passes": @(ubwcPasses),
        @"ubwc_allocs": @(ubwcAllocs),
        @"linear_allocs": @(linearAllocs),
        @"tiled_allocs": @(tiledAllocs),
        @"cache_clean_calls": @(cleanCalls),
        @"cache_clean_bytes": @(cleanBytes),
        @"cache_invalidate_calls": @(invCalls),
        @"cache_invalidate_bytes": @(invBytes),
        @"submit_count": @(submitCount),
        @"completed_count": @(completedCount),
        @"last_submit_ns": @(telemetryU64(endSnap, @"last_submit_ns")),
        @"last_complete_ns": @(telemetryU64(endSnap, @"last_complete_ns")),
        @"bo_memory": boMem,
    };
}

static NSDictionary *applyTelemetryToCase(NSMutableDictionary *caseObj, NSDictionary *before, NSDictionary *after, double elapsedSec) {
    NSDictionary *metrics = computeTelemetryMetrics(before, after, elapsedSec);
    if (!metrics) return nil;
    caseObj[@"gmem_hit_ratio"] = metrics[@"gmem_hit_ratio"];
    caseObj[@"ubwc_ratio"] = metrics[@"ubwc_ratio"];
    caseObj[@"cache_maint_mb_s"] = metrics[@"cache_maint_mb_s"];
    caseObj[@"gmem_passes"] = metrics[@"gmem_passes"];
    caseObj[@"gmem_fused_pass_count"] = metrics[@"gmem_fused_pass_count"];
    caseObj[@"sysmem_passes"] = metrics[@"sysmem_passes"];
    caseObj[@"bo_memory"] = metrics[@"bo_memory"];
    caseObj[@"telemetry"] = metrics;
    return metrics;
}

static NSString *formatTelemetryLine(NSDictionary *metrics) {
    if (!metrics) return @"telemetry=unsupported";
    NSDictionary *bo = metrics[@"bo_memory"];
    NSString *gmemStr = [metrics[@"gmem_hit_ratio"] isKindOfClass:[NSNumber class]]
        ? [NSString stringWithFormat:@"%.3f", [metrics[@"gmem_hit_ratio"] doubleValue]] : @"null";
    NSString *ubwcStr = [metrics[@"ubwc_ratio"] isKindOfClass:[NSNumber class]]
        ? [NSString stringWithFormat:@"%.3f", [metrics[@"ubwc_ratio"] doubleValue]] : @"null";
    NSString *cacheStr = [metrics[@"cache_maint_mb_s"] isKindOfClass:[NSNumber class]]
        ? [NSString stringWithFormat:@"%.2f", [metrics[@"cache_maint_mb_s"] doubleValue]] : @"null";
    return [NSString stringWithFormat:
        @"gmem_hit_ratio=%@ ubwc_ratio=%@ cache_maint_mb_s=%@ gmem_passes=%llu gmem_fused_pass_count=%llu sysmem_passes=%llu bo_mb(alloc=%.2f res=%.2f inflight=%.2f reclaim=%.2f)",
        gmemStr, ubwcStr, cacheStr,
        [metrics[@"gmem_passes"] unsignedLongLongValue],
        [metrics[@"gmem_fused_pass_count"] unsignedLongLongValue],
        [metrics[@"sysmem_passes"] unsignedLongLongValue],
        [bo[@"allocated_mb"] doubleValue], [bo[@"resident_mb"] doubleValue],
        [bo[@"in_flight_mb"] doubleValue], [bo[@"reclaimable_mb"] doubleValue]];
}

// ============================================================================
// Accessibility / Window Drag / Control Center (preserved from bot-debug)
// ============================================================================
static CFTypeRef attribute(AXUIElementRef element, CFStringRef key) {
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue(element, key, &value);
    return value;
}

static BOOL pointAttribute(AXUIElementRef element, CGPoint *point) {
    CFTypeRef value = attribute(element, kAXPositionAttribute);
    BOOL ok = value && CFGetTypeID(value) == AXValueGetTypeID() &&
        AXValueGetValue((AXValueRef)value, (AXValueType)kAXValueCGPointType, point);
    if (value) CFRelease(value);
    return ok;
}

static BOOL sizeAttribute(AXUIElementRef element, CGSize *size) {
    CFTypeRef value = attribute(element, kAXSizeAttribute);
    BOOL ok = value && CFGetTypeID(value) == AXValueGetTypeID() &&
        AXValueGetValue((AXValueRef)value, (AXValueType)kAXValueCGSizeType, size);
    if (value) CFRelease(value);
    return ok;
}

static NSString *stringAttribute(AXUIElementRef element, CFStringRef key) {
    CFTypeRef value = attribute(element, key);
    if (!value) return nil;
    NSString *result = nil;
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)value copy];
    }
    CFRelease(value);
    return result;
}

static BOOL elementHasAction(AXUIElementRef element, CFStringRef action) {
    CFArrayRef actions = NULL;
    AXUIElementCopyActionNames(element, &actions);
    BOOL found = actions && CFArrayContainsValue(actions,
        CFRangeMake(0, CFArrayGetCount(actions)), action);
    if (actions) CFRelease(actions);
    return found;
}

static BOOL postMouse(CGEventSourceRef source, CGEventType type, CGPoint position, int64_t deltaX, int64_t deltaY) {
    CGEventRef event = CGEventCreateMouseEvent(source, type, position, kCGMouseButtonLeft);
    if (!event) return NO;
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseDragged || type == kCGEventLeftMouseUp) {
        CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
    }
    if (type == kCGEventLeftMouseDragged) {
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, deltaX);
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, deltaY);
    }
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
    return YES;
}

static BOOL postClick(CGEventSourceRef source, CGPoint position) {
    BOOL sent = postMouse(source, kCGEventMouseMoved, position, 0, 0);
    usleep(120000);
    sent = postMouse(source, kCGEventLeftMouseDown, position, 0, 0) && sent;
    usleep(120000);
    sent = postMouse(source, kCGEventLeftMouseUp, position, 0, 0) && sent;
    return sent;
}

static BOOL performDrag(CGEventSourceRef source, CGPoint from, CGPoint to, unsigned ticks, useconds_t tickUs) {
    BOOL sent = postMouse(source, kCGEventMouseMoved, from, 0, 0);
    usleep(150000);
    sent = postMouse(source, kCGEventLeftMouseDown, from, 0, 0) && sent;
    usleep(150000);
    CGPoint prev = from;
    double dx = to.x - from.x;
    double dy = to.y - from.y;
    for (unsigned tick = 1; tick <= ticks; ++tick) {
        CGPoint p = CGPointMake(round(from.x + dx * tick / (double)ticks),
                                round(from.y + dy * tick / (double)ticks));
        int64_t stepX = (int64_t)llround(p.x - prev.x);
        int64_t stepY = (int64_t)llround(p.y - prev.y);
        sent = postMouse(source, kCGEventLeftMouseDragged, p, stepX, stepY) && sent;
        prev = p;
        usleep(tickUs);
    }
    sent = postMouse(source, kCGEventLeftMouseUp, to, 0, 0) && sent;
    usleep(250000);
    return sent;
}

static BOOL finderWindowBoundsFromCG(pid_t finderPid, int *ioWindowNumber, CGRect *outBounds) {
    if (finderPid <= 0 || !outBounds) return NO;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return NO;
    BOOL found = NO;
    CGRect bestBounds = CGRectZero;
    int bestNum = 0;
    int wantedNum = ioWindowNumber ? *ioWindowNumber : 0;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; ++i) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        if ([info[(__bridge NSString *)kCGWindowOwnerPID] intValue] != (int)finderPid) continue;
        if ([info[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
        NSDictionary *bdict = info[(__bridge NSString *)kCGWindowBounds];
        if (![bdict isKindOfClass:[NSDictionary class]]) continue;
        CGRect r = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &r)) continue;
        if (r.size.width < 240.0 || r.size.height < 120.0) continue;
        int wnum = [info[(__bridge NSString *)kCGWindowNumber] intValue];
        if (wantedNum > 0 && wnum == wantedNum) {
            bestBounds = r;
            bestNum = wnum;
            found = YES;
            break;
        }
        if (!found) {
            bestBounds = r;
            bestNum = wnum;
            found = YES;
        }
    }
    CFRelease(list);
    if (found) {
        *outBounds = bestBounds;
        if (ioWindowNumber && *ioWindowNumber <= 0) *ioWindowNumber = bestNum;
    }
    return found;
}

static BOOL openSystemSettings(void) {
    recordStatus(@"open-system-settings", @"START", @"Launching System Settings (General pane) for visual regression capture");
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    task.arguments = @[@"x-apple.systempreferences:com.apple.SystemPreferences.GeneralSettings"];
    BOOL launched = [task launchAndReturnError:NULL];
    int rc = -1;
    if (launched) { [task waitUntilExit]; rc = task.terminationStatus; }
    if (!launched || rc != 0) {
        NSTask *fb = [NSTask new];
        fb.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        fb.arguments = @[@"-a", @"System Settings"];
        launched = [fb launchAndReturnError:NULL];
        if (launched) { [fb waitUntilExit]; rc = fb.terminationStatus; }
    }
    BOOL visible = NO;
    CGRect winRect = CGRectZero;
    pid_t sysPid = 0;
    for (int poll = 0; poll < 16 && !visible; ++poll) {
        NSRunningApplication *app = [NSRunningApplication
            runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject;
        if (app) {
            sysPid = app.processIdentifier;
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
            CFArrayRef wlist = CGWindowListCopyWindowInfo(
                kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
            if (wlist) {
                for (CFIndex i = 0; i < CFArrayGetCount(wlist); ++i) {
                    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(wlist, i);
                    if ([info[(__bridge NSString *)kCGWindowOwnerPID] intValue] != (int)sysPid) continue;
                    if ([info[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
                    CGRect r = CGRectZero;
                    NSDictionary *bd = info[(__bridge NSString *)kCGWindowBounds];
                    if ([bd isKindOfClass:[NSDictionary class]] &&
                        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &r) &&
                        r.size.width >= 400.0 && r.size.height >= 300.0) {
                        winRect = r;
                        visible = YES;
                        break;
                    }
                }
                CFRelease(wlist);
            }
        }
        if (!visible) usleep(500000);
    }
    if (visible) {
        // Hold 8s on screen so 5s-interval 1080p /dev/video0 webcam reliably captures General pane capsules/icons/translucency.
        sleep(8);
    }
    BOOL ok = (launched && rc == 0 && visible);
    record(@"open-system-settings", ok,
           [NSString stringWithFormat:@"rc=%d pid=%d visible=%d bounds=%.0fx%.0f@%.0f,%.0f",
            rc, (int)sysPid, visible ? 1 : 0,
            winRect.size.width, winRect.size.height, winRect.origin.x, winRect.origin.y]);
    return ok;
}

static BOOL dragFinder(void) {
    recordStatus(@"window-drag", @"START", nil);
    NSRunningApplication *finder = [NSRunningApplication
        runningApplicationsWithBundleIdentifier:@"com.apple.finder"].firstObject;
    if (!finder) { record(@"window-drag", NO, @"Finder is not running"); return NO; }
    [finder activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    usleep(300000);

    int cgWinNum = 0;
    CGRect initRect = CGRectZero;
    for (int wait = 0; wait < 20; ++wait) {
        if (finderWindowBoundsFromCG(finder.processIdentifier, &cgWinNum, &initRect)) break;
        usleep(200000);
    }
    if (cgWinNum <= 0) {
        record(@"window-drag", NO, @"No on-screen Finder window in CGWindowList");
        return NO;
    }

    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    BOOL all = YES;
    unsigned preferredCand = 0;
    const double prefDx[3] = { 140.0, -160.0, 140.0 };
    const double prefDy[3] = {  70.0,   60.0, -80.0 };
    double dragDeadline = nowSec() + 35.0;

    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        if (nowSec() >= dragDeadline) {
            record([NSString stringWithFormat:@"window-drag-%u", attempt + 1], NO, @"drag budget cap exceeded");
            all = NO;
            break;
        }
        CGRect beforeRect = CGRectZero;
        if (!finderWindowBoundsFromCG(finder.processIdentifier, &cgWinNum, &beforeRect) ||
            beforeRect.size.width < 240.0 || beforeRect.size.height < 120.0) {
            record(@"window-drag", NO, @"Window bounds unavailable in CGWindowList");
            all = NO;
            break;
        }
        CGPoint before = beforeRect.origin;
        CGSize size = beforeRect.size;
        CGRect screen = CGDisplayBounds(CGMainDisplayID());
        double minX = CGRectGetMinX(screen) + 20.0;
        double maxX = CGRectGetMaxX(screen) - 20.0;
        double minY = CGRectGetMinY(screen) + 44.0;
        double maxY = CGRectGetMaxY(screen) - 110.0;
        double dx = prefDx[attempt];
        if (dx > 0 && before.x + size.width + dx > maxX) dx = -fabs(dx);
        else if (dx < 0 && before.x + dx < minX) dx = fabs(dx);
        double dy = prefDy[attempt];
        if (dy > 0 && before.y + size.height + dy > maxY) dy = -fabs(dy);
        else if (dy < 0 && before.y + dy < minY) dy = fabs(dy);

        // Proven button-free macOS 27 Finder titlebar grip zones (ordered by Run #13 empirical reliability):
        //  0: window title text center (0.60*w, y+18) — succeeded immediately in Run #13 drag-1 & drag-3
        //  1: mid-titlebar spacer (0.45*w, y+18)
        //  2: empty dark sidebar header (0.28*w, y+18)
        CGPoint candidates[3] = {
            CGPointMake(before.x + size.width * 0.60, before.y + 18.0),
            CGPointMake(before.x + size.width * 0.45, before.y + 18.0),
            CGPointMake(before.x + size.width * 0.28, before.y + 18.0),
        };
        BOOL moved = NO;
        CGPoint after = before;
        CGPoint usedFrom = candidates[preferredCand % 3];
        CGPoint usedTo = CGPointMake(usedFrom.x + dx, usedFrom.y + dy);
        unsigned usedCand = preferredCand % 3;
        for (unsigned offset = 0; offset < 3; ++offset) {
            if (nowSec() >= dragDeadline) break;
            unsigned idx = (preferredCand + offset) % 3;
            CGPoint from = candidates[idx];
            CGPoint to = CGPointMake(from.x + dx, from.y + dy);
            usedFrom = from;
            usedTo = to;
            usedCand = idx;
            // 8 smooth ticks (11 HID events vs 39) avoids CGEventPost HID-tap latency buildup
            BOOL sent = performDrag(source, from, to, 8, 25000);
            CGRect afterRect = beforeRect;
            BOOL gotAfter = NO;
            // Poll CGWindowListCopyWindowInfo up to 10x150ms (1.5s) so async Finder/WS frame commits settle
            for (int poll = 0; poll < 10; ++poll) {
                gotAfter = finderWindowBoundsFromCG(finder.processIdentifier, &cgWinNum, &afterRect);
                after = gotAfter ? afterRect.origin : before;
                moved = sent && gotAfter &&
                    (fabs(after.x - before.x) > 8.0 || fabs(after.y - before.y) > 8.0);
                if (moved) break;
                usleep(150000);
            }
            if (moved) {
                preferredCand = idx;
                usleep(250000); // let Finder finish mouseUp commit before next drag attempt
                break;
            }
        }
        record([NSString stringWithFormat:@"window-drag-%u", attempt + 1], moved,
               [NSString stringWithFormat:@"position %.0f,%.0f -> %.0f,%.0f size %.0fx%.0f from %.0f,%.0f to %.0f,%.0f cand=%u src=cg->cg win=%d",
                before.x, before.y, after.x, after.y, size.width, size.height,
                usedFrom.x, usedFrom.y, usedTo.x, usedTo.y, usedCand, cgWinNum]);
        all = all && moved;
    }
    if (source) CFRelease(source);
    return all;
}

static BOOL isControlCenterText(NSString *text) {
    if (!text.length) return NO;
    NSString *lower = [text lowercaseString];
    return [lower containsString:@"bentobox"] || [lower containsString:@"bento"] ||
           [lower containsString:@"controlcenter"] || [lower containsString:@"control center"] ||
           [lower containsString:@"控制中心"];
}

static BOOL isMenuBarOwnerName(NSString *text) {
    if (!text.length) return NO;
    NSString *lower = [text lowercaseString];
    return [lower containsString:@"controlcenter"] || [lower containsString:@"control center"] ||
           [lower containsString:@"menubaragent"] || [lower containsString:@"menubar"] ||
           [lower containsString:@"systemuiserver"];
}

static BOOL isControlCenterPanelOwner(NSString *text) {
    if (!text.length) return NO;
    NSString *lower = [text lowercaseString];
    return [lower containsString:@"controlcenter"] || [lower containsString:@"control center"] ||
           [lower containsString:@"menubaragent"];
}

static BOOL isExcludedStatusText(NSString *text) {
    if (!text.length) return NO;
    NSString *lower = [text lowercaseString];
    return [lower containsString:@"spotlight"] || [lower containsString:@"search"] ||
           [lower containsString:@"siri"] || [lower containsString:@"battery"] ||
           [lower containsString:@"clock"] || [lower containsString:@"wi-fi"] ||
           [lower containsString:@"wifi"] || [lower containsString:@"bluetooth"] ||
           [lower containsString:@"sound"] || [lower containsString:@"focus"];
}

@interface ControlCenterSearch : NSObject
@property (nonatomic, assign) AXUIElementRef matched;
@property (nonatomic, copy) NSString *matchReason;
@property (nonatomic, strong) NSMutableArray<NSString *> *probes;
@property (nonatomic, assign) CFMutableArrayRef narrowItems;
@property (nonatomic, strong) NSMutableArray<NSValue *> *narrowRects;
@property (nonatomic, assign) BOOL hasClock;
@property (nonatomic, assign) CGFloat clockMinX;
@end

@implementation ControlCenterSearch
- (instancetype)init {
    self = [super init];
    if (self) {
        _probes = [NSMutableArray array];
        _narrowItems = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        _narrowRects = [NSMutableArray array];
    }
    return self;
}
- (void)dealloc {
    if (_matched) CFRelease(_matched);
    if (_narrowItems) CFRelease(_narrowItems);
}
@end

static void inspectControlCenterElement(AXUIElementRef elem, ControlCenterSearch *state,
                                        NSString *tag, CGFloat rightHalfMinX) {
    NSString *role = stringAttribute(elem, kAXRoleAttribute);
    NSString *subrole = stringAttribute(elem, kAXSubroleAttribute);
    NSString *ident = stringAttribute(elem, kAXIdentifierAttribute);
    NSString *desc = stringAttribute(elem, kAXDescriptionAttribute);
    NSString *title = stringAttribute(elem, kAXTitleAttribute);
    NSString *help = stringAttribute(elem, kAXHelpAttribute);
    NSString *label = stringAttribute(elem, CFSTR("AXLabel"));
    CGPoint pos = {};
    CGSize size = {};
    BOOL hasRect = pointAttribute(elem, &pos) && sizeAttribute(elem, &size) &&
                   size.width > 4.0 && size.height > 4.0;
    BOOL isMenuItem = [role isEqualToString:@"AXMenuBarItem"] ||
                      [subrole isEqualToString:@"AXMenuExtra"] ||
                      ([role isEqualToString:@"AXButton"] && hasRect && pos.y < 60.0 && size.height <= 60.0);
    BOOL matchedText = isControlCenterText(ident) || isControlCenterText(desc) ||
                       isControlCenterText(title) || isControlCenterText(help) || isControlCenterText(label);
    BOOL excludedText = isExcludedStatusText(ident) || isExcludedStatusText(desc) || isExcludedStatusText(title);
    if ((isMenuItem || matchedText) && state.probes.count < 24) {
        BOOL canPress = elementHasAction(elem, kAXPressAction);
        BOOL canShow = elementHasAction(elem, CFSTR("AXShowMenu"));
        NSString *entry = [NSString stringWithFormat:@"%@[%@/%@ id=%@ desc=%@ title=%@ act=%s%s rect=%.0f,%.0f+%.0fx%.0f]",
            tag ?: @"ax", role ?: @"", subrole ?: @"", ident ?: @"", desc ?: @"", title ?: @"",
            canPress ? "P" : "", canShow ? "M" : "",
            pos.x, pos.y, size.width, size.height];
        if (![state.probes containsObject:entry]) [state.probes addObject:entry];
    }
    if (!state.matched && matchedText) {
        BOOL isContainer = [role isEqualToString:@"AXApplication"] || [role isEqualToString:@"AXMenuBar"] ||
                           [role isEqualToString:@"AXWindow"] || [role isEqualToString:@"AXScrollArea"] ||
                           [role isEqualToString:@"AXSplitGroup"] || [role isEqualToString:@"AXWebArea"];
        BOOL sizeOK = !hasRect || (pos.y < 60.0 && size.width <= 120.0 && size.height <= 60.0);
        BOOL actionable = !isContainer && sizeOK && (elementHasAction(elem, kAXPressAction) ||
                                                     elementHasAction(elem, CFSTR("AXShowMenu")) || hasRect);
        if (actionable) {
            state.matched = (AXUIElementRef)CFRetain(elem);
            state.matchReason = [NSString stringWithFormat:@"%@(id=%@ desc=%@ title=%@)",
                tag ?: @"ax-match", ident ?: @"", desc ?: @"", title ?: @""];
        }
    }
    if (isMenuItem && hasRect && pos.x >= rightHalfMinX && pos.y < 60.0 && size.height <= 60.0) {
        if (size.width >= 70.0 && (!state.hasClock || pos.x > state.clockMinX)) {
            state.hasClock = YES;
            state.clockMinX = pos.x;
        } else if (size.width <= 56.0 && !excludedText && state.narrowItems) {
            CFArrayAppendValue(state.narrowItems, elem);
            [state.narrowRects addObject:[NSValue valueWithRect:NSMakeRect(pos.x, pos.y, size.width, size.height)]];
        }
    }
}

static void searchControlCenterAX(AXUIElementRef root, unsigned depth, unsigned *budget,
                                  ControlCenterSearch *state, NSString *tag, CGFloat rightHalfMinX) {
    if (!depth || !*budget) return;
    --*budget;
    inspectControlCenterElement(root, state, tag, rightHalfMinX);
    CFTypeRef children = attribute(root, kAXChildrenAttribute);
    if (children && CFGetTypeID(children) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)children) && *budget; ++i) {
            searchControlCenterAX((AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)children, i),
                                  depth - 1, budget, state, tag, rightHalfMinX);
        }
    }
    if (children) CFRelease(children);
}

static AXUIElementRef selectNarrowFallbackAX(ControlCenterSearch *state) {
    if (!state.narrowItems || state.narrowRects.count == 0) return NULL;
    NSInteger bestIdx = -1;
    CGFloat bestX = -1.0;
    for (NSUInteger i = 0; i < state.narrowRects.count; ++i) {
        CGRect r = NSRectToCGRect(state.narrowRects[i].rectValue);
        if (state.hasClock && CGRectGetMaxX(r) > state.clockMinX + 8.0) continue;
        if (bestIdx < 0 || r.origin.x > bestX) { bestIdx = (NSInteger)i; bestX = r.origin.x; }
    }
    if (bestIdx < 0) {
        for (NSUInteger i = 0; i < state.narrowRects.count; ++i) {
            CGRect r = NSRectToCGRect(state.narrowRects[i].rectValue);
            if (bestIdx < 0 || r.origin.x > bestX) { bestIdx = (NSInteger)i; bestX = r.origin.x; }
        }
    }
    return bestIdx >= 0 ? (AXUIElementRef)CFArrayGetValueAtIndex(state.narrowItems, bestIdx) : NULL;
}

static CFIndex totalAXWindowCount(CFArrayRef watchedApps) {
    if (!watchedApps) return 0;
    CFIndex total = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(watchedApps); ++i) {
        AXUIElementRef app = (AXUIElementRef)CFArrayGetValueAtIndex(watchedApps, i);
        CFTypeRef windows = attribute(app, kAXWindowsAttribute);
        if (windows && CFGetTypeID(windows) == CFArrayGetTypeID()) total += CFArrayGetCount((CFArrayRef)windows);
        if (windows) CFRelease(windows);
    }
    return total;
}

static BOOL controlCenterPanelVisible(CFArrayRef watchedApps, CFIndex beforeAxCount,
                                      NSSet<NSNumber *> *panelOwnerPids,
                                      NSSet<NSNumber *> *beforeLargeWinIDs,
                                      NSString **infoOut) {
    CFIndex axCount = totalAXWindowCount(watchedApps);
    BOOL axOpened = axCount > beforeAxCount;
    BOOL cgVisible = NO;
    CGRect cgBounds = CGRectZero;
    NSString *cgOwner = @"";
    CGRect screen = CGDisplayBounds(CGMainDisplayID());
    CGFloat rightHalfMinX = CGRectGetMidX(screen);
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (list) {
        for (CFIndex i = 0; i < CFArrayGetCount(list); ++i) {
            NSDictionary *win = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            NSNumber *winNum = win[(__bridge NSString *)kCGWindowNumber];
            NSNumber *ownerPid = win[(__bridge NSString *)kCGWindowOwnerPID];
            NSString *ownerName = win[(__bridge NSString *)kCGWindowOwnerName] ?: @"";
            NSNumber *alphaNum = win[(__bridge NSString *)kCGWindowAlpha];
            if (alphaNum && alphaNum.doubleValue < 0.05) continue;
            BOOL ownerMatch = (ownerPid && [panelOwnerPids containsObject:ownerPid]) ||
                              isControlCenterPanelOwner(ownerName);
            NSDictionary *boundsDict = win[(__bridge NSString *)kCGWindowBounds];
            CGRect r = CGRectZero;
            if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &r)) continue;
            if (r.size.width < 180.0 || r.size.height < 150.0) continue;
            BOOL isNewWin = !(winNum && [beforeLargeWinIDs containsObject:winNum]);
            // Accept either (a) a newly created panel window owned by ControlCenter/MenuBarAgent, OR
            // (b) a newly appeared top-right popover panel (handles WindowManager/re-parented macOS 27 panels), OR
            // (c) an existing ControlCenter/MenuBarAgent panel now visible in top-right below menu bar.
            BOOL topRightPopover = (r.origin.x >= rightHalfMinX - 80.0 && r.origin.y >= 18.0 && r.origin.y <= 120.0 &&
                                    r.size.width <= 700.0 && r.size.height <= 900.0);
            if ((isNewWin && (ownerMatch || topRightPopover)) || (ownerMatch && topRightPopover)) {
                cgVisible = YES; cgBounds = r; cgOwner = ownerName; break;
            }
        }
        CFRelease(list);
    }
    if (infoOut) {
        *infoOut = cgVisible
            ? [NSString stringWithFormat:@"axWins=%ld->%ld newCgPanel=%@(%.0fx%.0f@%.0f,%.0f)",
                (long)beforeAxCount, (long)axCount, cgOwner,
                cgBounds.size.width, cgBounds.size.height, cgBounds.origin.x, cgBounds.origin.y]
            : [NSString stringWithFormat:@"axWins=%ld->%ld newCgPanel=none",
                (long)beforeAxCount, (long)axCount];
    }
    return axOpened || cgVisible;
}

static BOOL controlCenter(void) {
    recordStatus(@"control-center", @"START", nil);
    CGRect screen = CGDisplayBounds(CGMainDisplayID());
    CGFloat rightHalfMinX = CGRectGetMidX(screen);

    ControlCenterSearch *search = [ControlCenterSearch new];
    NSMutableOrderedSet<NSNumber *> *ownerPids = [NSMutableOrderedSet orderedSet];
    NSMutableDictionary<NSNumber *, NSString *> *ownerLabels = [NSMutableDictionary dictionary];
    NSMutableSet<NSNumber *> *panelOwnerPids = [NSMutableSet set];
    NSMutableSet<NSNumber *> *beforeLargeWinIDs = [NSMutableSet set];

    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bid = app.bundleIdentifier ?: @"";
        NSString *name = app.localizedName ?: @"";
        if (isMenuBarOwnerName(bid) || isMenuBarOwnerName(name)) {
            NSNumber *pidNum = @(app.processIdentifier);
            [ownerPids addObject:pidNum];
            ownerLabels[pidNum] = name.length ? name : bid;
            if (isControlCenterPanelOwner(bid) || isControlCenterPanelOwner(name)) {
                [panelOwnerPids addObject:pidNum];
            }
        }
    }

    BOOL hasCgMatch = NO, hasCgNameMatch = NO, hasCgClock = NO;
    CGRect cgMatchRect = CGRectZero, cgClockRect = CGRectZero;
    NSString *cgReason = nil;
    NSMutableArray<NSValue *> *cgNarrowRects = [NSMutableArray array];
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (list) {
        for (CFIndex i = 0; i < CFArrayGetCount(list); ++i) {
            NSDictionary *win = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            NSNumber *winNum = win[(__bridge NSString *)kCGWindowNumber];
            NSNumber *ownerPid = win[(__bridge NSString *)kCGWindowOwnerPID];
            NSString *ownerName = win[(__bridge NSString *)kCGWindowOwnerName] ?: @"";
            NSNumber *layerNum = win[(__bridge NSString *)kCGWindowLayer];
            int layer = layerNum ? layerNum.intValue : 0;
            NSDictionary *boundsDict = win[(__bridge NSString *)kCGWindowBounds];
            CGRect r = CGRectZero;
            if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &r)) continue;
            if (winNum && r.size.width >= 180.0 && r.size.height >= 150.0) [beforeLargeWinIDs addObject:winNum];
            if (ownerPid && isMenuBarOwnerName(ownerName)) {
                [ownerPids addObject:ownerPid];
                if (!ownerLabels[ownerPid]) ownerLabels[ownerPid] = ownerName;
                if (isControlCenterPanelOwner(ownerName)) [panelOwnerPids addObject:ownerPid];
            }
            if (layer < 20 || r.origin.y >= 50.0 || r.size.height <= 4.0 || r.size.height > 50.0 ||
                r.size.width <= 8.0 || r.size.width > 260.0 || r.origin.x < rightHalfMinX) continue;
            NSString *name = win[(__bridge NSString *)kCGWindowName] ?: @"";
            if (!hasCgNameMatch && r.size.width <= 120.0 && isControlCenterText(name)) {
                hasCgMatch = YES; hasCgNameMatch = YES; cgMatchRect = r;
                cgReason = [NSString stringWithFormat:@"cg-name(%@/%@)", ownerName, name];
            }
            if (r.size.width >= 70.0 && (!hasCgClock || r.origin.x > cgClockRect.origin.x)) {
                hasCgClock = YES; cgClockRect = r;
            } else if (r.size.width <= 56.0 && !isExcludedStatusText(name) && !isExcludedStatusText(ownerName)) {
                [cgNarrowRects addObject:[NSValue valueWithRect:NSRectFromCGRect(r)]];
            }
        }
        CFRelease(list);
    }
    if (!hasCgMatch && cgNarrowRects.count > 0) {
        CGRect best = CGRectZero;
        BOOL foundBest = NO;
        for (NSValue *v in cgNarrowRects) {
            CGRect r = NSRectToCGRect(v.rectValue);
            if (hasCgClock && CGRectGetMaxX(r) > cgClockRect.origin.x + 8.0) continue;
            if (!foundBest || r.origin.x > best.origin.x) { best = r; foundBest = YES; }
        }
        if (foundBest) { hasCgMatch = YES; cgMatchRect = best; cgReason = hasCgClock ? @"cg-left-of-clock" : @"cg-rightmost-narrow"; }
    }

    CFMutableArrayRef watchedApps = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    for (NSNumber *pidNum in ownerPids) {
        pid_t ownerPid = (pid_t)pidNum.intValue;
        NSString *label = ownerLabels[pidNum] ?: [NSString stringWithFormat:@"pid%d", ownerPid];
        AXUIElementRef ownerApp = AXUIElementCreateApplication(ownerPid);
        if (!ownerApp) continue;
        AXUIElementSetMessagingTimeout(ownerApp, 1.5f);
        if (watchedApps && [panelOwnerPids containsObject:pidNum]) CFArrayAppendValue(watchedApps, ownerApp);
        if (!search.matched) {
            for (NSString *key in @[@"AXExtrasMenuBar", @"AXMenuBar", @"AXMenuBars"]) {
                unsigned budget = 400;
                CFTypeRef bar = attribute(ownerApp, (__bridge CFStringRef)key);
                if (bar) {
                    if (CFGetTypeID(bar) == CFArrayGetTypeID()) {
                        for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)bar) && budget; ++i)
                            searchControlCenterAX((AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)bar, i), 7, &budget, search, label, rightHalfMinX);
                    } else if (CFGetTypeID(bar) == AXUIElementGetTypeID()) {
                        searchControlCenterAX((AXUIElementRef)bar, 7, &budget, search, label, rightHalfMinX);
                    }
                    CFRelease(bar);
                }
                if (search.matched) break;
            }
        }
        CFRelease(ownerApp);
    }

    AXUIElementRef narrowFallback = selectNarrowFallbackAX(search);
    AXUIElementRef button = search.matched ? search.matched : (hasCgNameMatch ? NULL : narrowFallback);
    if (button) CFRetain(button);
    NSString *matchSource = search.matched ? search.matchReason
                          : (hasCgNameMatch ? cgReason
                          : (narrowFallback ? @"ax-narrow-fallback"
                          : (hasCgMatch ? cgReason : @"none")));
    BOOL hasClickPoint = NO;
    CGPoint clickPt = CGPointZero;
    if (button) {
        CGPoint pos = {}; CGSize size = {};
        if (pointAttribute(button, &pos) && sizeAttribute(button, &size) && size.width > 4.0 && size.height > 4.0) {
            clickPt = CGPointMake(pos.x + size.width * 0.5, pos.y + size.height * 0.5);
            hasClickPoint = YES;
        }
    }
    if (!hasClickPoint && hasCgMatch) {
        clickPt = CGPointMake(CGRectGetMidX(cgMatchRect), CGRectGetMidY(cgMatchRect));
        hasClickPoint = YES;
    }

    BOOL visible = NO;
    if (!button && !hasClickPoint) {
        record(@"control-center", NO, @"Control Center menu button was not found");
    } else {
        CFIndex beforeAxCount = totalAXWindowCount(watchedApps);
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        NSString *panelInfo = @"";
        NSString *triggerInfo = @"none";
        if (button) {
            CFStringRef action = elementHasAction(button, kAXPressAction) ? kAXPressAction
                               : (elementHasAction(button, CFSTR("AXShowMenu")) ? CFSTR("AXShowMenu") : NULL);
            if (action) {
                AXError err = AXUIElementPerformAction(button, action);
                triggerInfo = [NSString stringWithFormat:@"%@=%d", (__bridge NSString *)action, err];
                for (int poll = 0; poll < 4 && !visible; ++poll) {
                    usleep(500000);
                    visible = controlCenterPanelVisible(watchedApps, beforeAxCount, panelOwnerPids, beforeLargeWinIDs, &panelInfo);
                }
            }
        }
        if (!visible && hasClickPoint) {
            BOOL clicked = postClick(source, clickPt);
            triggerInfo = [NSString stringWithFormat:@"%@,CGClick(%.0f,%.0f)=%d", triggerInfo, clickPt.x, clickPt.y, clicked ? 1 : 0];
            for (int poll = 0; poll < 4 && !visible; ++poll) {
                usleep(500000);
                visible = controlCenterPanelVisible(watchedApps, beforeAxCount, panelOwnerPids, beforeLargeWinIDs, &panelInfo);
            }
        }
        record(@"control-center", visible,
               [NSString stringWithFormat:@"match=%@ trigger=%@ %@", matchSource, triggerInfo, panelInfo]);
        if (visible) {
            sleep(10); // Hold 10s for 10s camera capture
            CGEventRef down = CGEventCreateKeyboardEvent(source, 53, true);
            CGEventRef up = CGEventCreateKeyboardEvent(source, 53, false);
            if (down) { CGEventPost(kCGHIDEventTap, down); CFRelease(down); }
            usleep(60000);
            if (up) { CGEventPost(kCGHIDEventTap, up); CFRelease(up); }
            usleep(400000);
        }
        if (source) CFRelease(source);
    }
    if (button) CFRelease(button);
    if (watchedApps) CFRelease(watchedApps);
    return visible;
}

// ============================================================================
// Scenario 1: ShengApiBoundary (7 bit-exact Tier 1 cases + probe_tile_pipeline)
// ============================================================================
static NSDictionary *runApiBoundaryScenario(NSString *bootDir, const RunEnvMeta &env, NSMutableArray *allCases) {
    recordStatus(@"sheng-api-boundary", @"START", @"Running 7 bit-exact cases via ShengApiBoundary");
    NSString *binPath = [kSupportDir stringByAppendingPathComponent:@"ShengApiBoundary"];
    NSString *outDir  = [bootDir stringByAppendingPathComponent:@"api-boundary"];
    [[NSFileManager defaultManager] createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:NULL];

    if (![[NSFileManager defaultManager] isExecutableFileAtPath:binPath]) {
        record(@"sheng-api-boundary", NO, [NSString stringWithFormat:@"Missing binary: %@", binPath]);
        [allCases addObject:makeAcceptanceCase(env, @"sheng_api_boundary_tier1", @"missing", @"missing_binary",
                                               0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                               @"ShengApiBoundary binary missing from payload")];
        return @{@"result": @"missing", @"passed": @0, @"total": @7};
    }

    double wiredBefore = wiredMemoryMiB();
    double t0 = nowSec();
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:binPath];
    task.arguments = @[@"--out", outDir, @"--save-pixels"];
    NSError *launchErr = nil;
    BOOL launched = [task launchAndReturnError:&launchErr];
    BOOL timedOut = NO;
    if (launched) {
        double deadline = nowSec() + 45.0;
        while (task.isRunning && nowSec() < deadline) usleep(100000);
        if (task.isRunning) {
            timedOut = YES;
            [task terminate];
            usleep(500000);
            if (task.isRunning) kill(task.processIdentifier, SIGKILL);
        }
    }
    double elapsedMs = (nowSec() - t0) * 1000.0;
    double wiredDelta = wiredMemoryMiB() - wiredBefore;

    if (!launched || timedOut || task.terminationStatus != 0) {
        NSString *errClass = timedOut ? @"hang" : @"fault";
        NSString *detail = [NSString stringWithFormat:@"launched=%d timedOut=%d status=%d err=%@",
                            launched ? 1 : 0, timedOut ? 1 : 0,
                            launched ? task.terminationStatus : -1,
                            launchErr.localizedDescription ?: @""];
        record(@"sheng-api-boundary", NO, detail);
        [allCases addObject:makeAcceptanceCase(env, @"sheng_api_boundary_tier1", timedOut ? @"hang" : @"fault",
                                               errClass, 0, 8.333, 0, elapsedMs, elapsedMs, elapsedMs,
                                               0, 0, elapsedMs, 0, 0, 0, 0, 0, wiredDelta, detail)];
        return @{@"result": timedOut ? @"hang" : @"fault", @"detail": detail};
    }

    NSString *reportPath = [outDir stringByAppendingPathComponent:@"api_boundary_report.json"];
    NSData *jsonData = [NSData dataWithContentsOfFile:reportPath];
    if (jsonData) {
        [jsonData writeToFile:[kTestRoot stringByAppendingPathComponent:@"api-boundary-report.json"] atomically:YES];
    }
    NSDictionary *parsed = jsonData ? [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:NULL] : nil;
    NSArray *rawCases = [parsed isKindOfClass:[NSDictionary class]] ? parsed[@"cases"] : nil;
    NSMutableDictionary<NSString *, NSDictionary *> *byName = [NSMutableDictionary dictionary];
    for (id item in rawCases) {
        if ([item isKindOfClass:[NSDictionary class]] && [item[@"case"] isKindOfClass:[NSString class]]) {
            byName[item[@"case"]] = item;
        }
    }

    // Bit-exact golden SHA256 references for the 5 valid m2v baseline captures.
    // Note: msaa4x_depth_stencil_16vp and swizzle_blit_heap_indirect use strict analytical pixel
    // verification inside ShengApiBoundary (proven broken m2v goldens: m2v forced 1x MSAA with
    // zero edge AA on msaa4x_depth_stencil_16vp, and drew 100% solid black on swizzle_blit_heap_indirect).
    NSDictionary<NSString *, NSString *> *goldenSha = @{
        @"function_constants_solid": @"9eda9550c03c1d346016367834d606e9c12b80259e20fedbbb0cbce5b4f616f8",
        @"edr_rgba16f_nocopy_linear": @"57cb1bec127cab3636a27cd206e1960feb43f85a1f092342737d84690472aa26",
        @"420v": @"07ce1b17b89d5968d996b33110b09ea7c0227629359304717a345665c8d70cf1",
        @"420f": @"07ce1b17b89d5968d996b33110b09ea7c0227629359304717a345665c8d70cf1",
        @"p010_x420": @"9fef888785dd2e489bed6bb46108b2054856cbc5ddb9255c3a48e6b68ce01677",
    };

    NSArray<NSString *> *ordered = @[
        @"function_constants_solid", @"msaa4x_depth_stencil_16vp",
        @"swizzle_blit_heap_indirect", @"edr_rgba16f_nocopy_linear",
        @"420v", @"420f", @"p010_x420"
    ];

    int passCount = 0;
    int mismatchCount = 0;
    int missingCount = 0;
    int faultCount = 0;

    for (NSString *name in ordered) {
        NSDictionary *entry = byName[name];
        NSString *expected = goldenSha[name];
        NSString *res = @"missing";
        NSString *errCls = @"missing_case";
        NSString *note = @"case missing from api_boundary_report.json";
        if (entry) {
            BOOL ok = [entry[@"ok"] boolValue];
            NSDictionary *golden = [entry[@"golden"] isKindOfClass:[NSDictionary class]] ? entry[@"golden"] : nil;
            NSDictionary *analytical = [entry[@"analytical"] isKindOfClass:[NSDictionary class]] ? entry[@"analytical"] : nil;
            NSString *actualSha = [golden[@"sha256"] isKindOfClass:[NSString class]] ? golden[@"sha256"] : @"";
            if (!ok) {
                res = @"fault"; errCls = @"api_boundary_exec_failed";
                note = [NSString stringWithFormat:@"ok=false sha=%@", actualSha];
                faultCount++;
            } else if (!actualSha.length) {
                res = @"missing"; errCls = @"missing_golden_readback";
                note = @"ok=true but golden sha256 missing";
                missingCount++;
            } else if (expected) {
                if ([actualSha.lowercaseString isEqualToString:expected]) {
                    res = @"pass"; errCls = @"none";
                    note = [NSString stringWithFormat:@"bit-exact sha256=%@", actualSha];
                    passCount++;
                } else {
                    res = @"pixel_mismatch"; errCls = @"sha256_mismatch";
                    note = [NSString stringWithFormat:@"expected=%@ actual=%@", expected, actualSha];
                    mismatchCount++;
                }
            } else if (analytical) {
                BOOL aPass = [analytical[@"pass"] boolValue];
                NSString *aMethod = [analytical[@"method"] isKindOfClass:[NSString class]] ? analytical[@"method"] : @"analytical";
                NSString *aReason = [analytical[@"reason"] isKindOfClass:[NSString class]] ? analytical[@"reason"] : @"unknown";
                if (aPass) {
                    res = @"pass"; errCls = @"none";
                    note = [NSString stringWithFormat:@"analytical_pass(%@) sha256=%@", aMethod, actualSha];
                    passCount++;
                } else {
                    res = @"pixel_mismatch"; errCls = @"analytical_pixel_mismatch";
                    note = [NSString stringWithFormat:@"analytical_fail(%@:%@) sha256=%@", aMethod, aReason, actualSha];
                    mismatchCount++;
                }
            } else {
                res = @"missing"; errCls = @"missing_analytical_report";
                note = [NSString stringWithFormat:@"analytical report missing sha=%@", actualSha];
                missingCount++;
            }
        } else {
            missingCount++;
        }
        record([NSString stringWithFormat:@"api-boundary-%@", name], [res isEqualToString:@"pass"],
               [NSString stringWithFormat:@"result=%@ %@", res, note]);
        [allCases addObject:makeAcceptanceCase(env, [NSString stringWithFormat:@"api_boundary_%@", name],
                                               res, errCls, 1, 8.333, 0, 0, 0, 0, 0, 0, 0, 0,
                                               0, 0, 0, 0, 0, note)];
    }

    // Contract 7: probe_tile_pipeline is honestly classified as unsupported (NEVER counted as pass)
    NSDictionary *tileEntry = byName[@"probe_tile_pipeline"];
    BOOL tileSupported = tileEntry && [tileEntry[@"supported"] boolValue];
    NSString *tileRes = tileSupported ? @"pass" : @"unsupported";
    recordStatus(@"api-boundary-probe_tile_pipeline", tileSupported ? @"PASS" : @"INFO",
                 [NSString stringWithFormat:@"result=%@ (known Apple imageblock boundary; unsupported != pass)", tileRes]);
    [allCases addObject:makeAcceptanceCase(env, @"api_boundary_probe_tile_pipeline", tileRes,
                                           tileSupported ? @"none" : @"unsupported_apple_imageblock",
                                           0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                           @"Honest Contract 7 boundary classification")];

    BOOL all7Pass = (passCount == 7 && mismatchCount == 0 && missingCount == 0 && faultCount == 0);
    NSString *aggResult = all7Pass ? @"pass" : (mismatchCount > 0 ? @"pixel_mismatch" : (faultCount > 0 ? @"fault" : @"missing"));
    NSString *summary = [NSString stringWithFormat:@"pass=%d/7 mismatch=%d missing=%d fault=%d elapsed=%.1fms",
                         passCount, mismatchCount, missingCount, faultCount, elapsedMs];
    record(@"sheng-api-boundary", all7Pass, summary);
    NSMutableDictionary *aggCase = makeAcceptanceCase(
        env, @"sheng_api_boundary_tier1", aggResult,
        all7Pass ? @"none" : aggResult,
        7, 8.333, 0, elapsedMs, elapsedMs, elapsedMs,
        0, 0, elapsedMs, 0, 0, 0, 0, 0, wiredDelta, summary);
    NSDictionary *apiTeleBefore = [parsed[@"telemetry_before"] isKindOfClass:[NSDictionary class]] ? parsed[@"telemetry_before"] : nil;
    NSDictionary *apiTeleAfter = [parsed[@"telemetry_after"] isKindOfClass:[NSDictionary class]] ? parsed[@"telemetry_after"] : nil;
    double apiTeleSec = [parsed[@"elapsed_sec"] isKindOfClass:[NSNumber class]] ? [parsed[@"elapsed_sec"] doubleValue] : (elapsedMs / 1000.0);
    NSDictionary *apiTele = applyTelemetryToCase(aggCase, apiTeleBefore, apiTeleAfter, apiTeleSec);
    recordStatus(@"telemetry-api-boundary", @"INFO", formatTelemetryLine(apiTele));
    [allCases addObject:aggCase];
    return @{@"result": aggResult, @"passed": @(passCount), @"total": @7,
             @"mismatch": @(mismatchCount), @"missing": @(missingCount), @"fault": @(faultCount),
             @"telemetry": apiTele ?: @{}};
}

// ============================================================================
// Scenario 2: Live YCbCr NV12 (420v) Video Test on CAMetalLayer @ 120 Hz
// ============================================================================
static const char *kYCbCrVideoMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut ycbcr_vs(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
    VOut o; o.pos = float4(p[vid], 0, 1); o.uv = p[vid] * 0.5 + 0.5; return o;
}
fragment float4 ycbcr_fs(VOut in [[stage_in]],
                         texture2d<float> yTex [[texture(0)]],
                         texture2d<float> uvTex [[texture(1)]],
                         sampler s [[sampler(0)]]) {
    float y  = yTex.sample(s, in.uv).r;
    float2 cbcr = uvTex.sample(s, in.uv).rg - float2(0.5, 0.5);
    float yAdj = (y - 16.0/255.0) * (255.0/219.0);
    float r = yAdj + 1.5748 * cbcr.y;
    float g = yAdj - 0.1873 * cbcr.x - 0.4681 * cbcr.y;
    float b = yAdj + 1.8556 * cbcr.x;
    return float4(saturate(float3(r, g, b)), 1.0);
}
)MSL";

static void terminateSafariIfRunning(NSString *reason) {
    NSArray<NSRunningApplication *> *safaris = [NSRunningApplication
        runningApplicationsWithBundleIdentifier:@"com.apple.Safari"];
    if (safaris.count == 0) return;
    for (NSRunningApplication *app in safaris) {
        [app terminate];
    }
    double deadline = nowSec() + 3.0;
    while (nowSec() < deadline) {
        BOOL anyAlive = NO;
        for (NSRunningApplication *app in safaris) {
            if (!app.terminated) { anyAlive = YES; break; }
        }
        if (!anyAlive) break;
        usleep(100000);
    }
    int forced = 0;
    for (NSRunningApplication *app in safaris) {
        if (!app.terminated) { [app forceTerminate]; forced++; }
    }
    if (forced > 0) usleep(300000);
    recordStatus(@"safari-preclean", @"INFO",
                 [NSString stringWithFormat:@"reason=%@ terminated=%lu forced=%d",
                  reason ?: @"", (unsigned long)safaris.count, forced]);
}

static NSDictionary *runYCbCrVideoScenario(id<MTLDevice> dev, NSString *bootDir, const RunEnvMeta &env, NSMutableArray *allCases) {
    recordStatus(@"ycbcr-video-test", @"START", @"8.0s live NV12 (420v) IOSurface -> Metal CAMetalLayer @ 120Hz");
    if (!dev) {
        record(@"ycbcr-video-test", NO, @"MTLCreateSystemDefaultDevice returned nil");
        [allCases addObject:makeAcceptanceCase(env, @"ycbcr_nv12_live_video_120hz", @"fault", @"no_metal_device",
                                               0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                               @"No Metal device")];
        return @{@"result": @"fault"};
    }

    double wiredBefore = wiredMemoryMiB();
    NSDictionary *teleBefore = queryDeviceTelemetry(dev);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(kYCbCrVideoMSL) options:[MTLCompileOptions new] error:&err];
    if (!lib) {
        NSString *msg = [NSString stringWithFormat:@"Shader compile failed: %@", err.localizedDescription ?: @""];
        record(@"ycbcr-video-test", NO, msg);
        [allCases addObject:makeAcceptanceCase(env, @"ycbcr_nv12_live_video_120hz", @"fault", @"shader_compile_failed",
                                               0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg)];
        return @{@"result": @"fault", @"error": msg};
    }

    MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
    rpd.vertexFunction = [lib newFunctionWithName:@"ycbcr_vs"];
    rpd.fragmentFunction = [lib newFunctionWithName:@"ycbcr_fs"];
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

    const uint32_t W = 640, H = 360;
    const int kRingSlots = 3;
    size_t p0bpr = (W + 63) & ~63ul;
    size_t p1bpr = (W + 63) & ~63ul;
    IOSurfaceRef ySurfs[kRingSlots] = {NULL, NULL, NULL};
    id<MTLTexture> texYs[kRingSlots] = {nil, nil, nil};
    id<MTLTexture> texUVs[kRingSlots] = {nil, nil, nil};
    BOOL ringOk = (pso != nil);
    for (int s = 0; s < kRingSlots && ringOk; ++s) {
        ySurfs[s] = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H),
            (id)kIOSurfacePixelFormat: @((uint32_t)'420v'),
            (id)kIOSurfaceAllocSize: @(p0bpr * H + p1bpr * (H / 2)),
            (id)kIOSurfacePlaneInfo: @[
                @{ (id)kIOSurfacePlaneWidth: @(W), (id)kIOSurfacePlaneHeight: @(H),
                   (id)kIOSurfacePlaneBytesPerElement: @1, (id)kIOSurfacePlaneBytesPerRow: @(p0bpr),
                   (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @(p0bpr * H) },
                @{ (id)kIOSurfacePlaneWidth: @(W / 2), (id)kIOSurfacePlaneHeight: @(H / 2),
                   (id)kIOSurfacePlaneBytesPerElement: @2, (id)kIOSurfacePlaneBytesPerRow: @(p1bpr),
                   (id)kIOSurfacePlaneOffset: @(p0bpr * H), (id)kIOSurfacePlaneSize: @(p1bpr * (H / 2)) },
            ],
        });
        if (!ySurfs[s]) { ringOk = NO; break; }
        MTLTextureDescriptor *tdY = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:W height:H mipmapped:NO];
        tdY.usage = MTLTextureUsageShaderRead;
        MTLTextureDescriptor *tdUV = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:W/2 height:H/2 mipmapped:NO];
        tdUV.usage = MTLTextureUsageShaderRead;
        texYs[s] = [dev newTextureWithDescriptor:tdY iosurface:ySurfs[s] plane:0];
        texUVs[s] = [dev newTextureWithDescriptor:tdUV iosurface:ySurfs[s] plane:1];
        if (!texYs[s] || !texUVs[s]) { ringOk = NO; break; }
    }

    if (!ringOk) {
        for (int s = 0; s < kRingSlots; ++s) {
            if (ySurfs[s]) CFRelease(ySurfs[s]);
        }
        NSString *msg = [NSString stringWithFormat:@"Setup failed: pso=%d ringOk=%d", pso != nil, ringOk];
        record(@"ycbcr-video-test", NO, msg);
        [allCases addObject:makeAcceptanceCase(env, @"ycbcr_nv12_live_video_120hz", @"fault", @"ycbcr_setup_failed",
                                               0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg)];
        return @{@"result": @"fault", @"error": msg};
    }

    // Quit any session-restored Safari window so our YCbCr CAMetalLayer is never occluded
    // (macOS CoreAnimation throttles occluded CAMetalLayer nextDrawable to 15 fps!).
    terminateSafariIfRunning(@"pre-ycbcr-unocclude");

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    NSRect frame = NSMakeRect(160, 140, 960, 540);
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                  backing:NSBackingStoreBuffered defer:NO];
    win.releasedWhenClosed = NO; // Critical under ARC: prevents AppKit [win close] double-release SIGSEGV at @autoreleasepool exit
    win.title = @"gpu-debug YCbCr NV12 120Hz Test";
    win.level = NSPopUpMenuWindowLevel;
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSView *view = [[NSView alloc] initWithFrame:frame];
    view.wantsLayer = YES;
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.presentsWithTransaction = NO;
    layer.displaySyncEnabled = YES;
    layer.maximumDrawableCount = kRingSlots;
    layer.drawableSize = CGSizeMake(960, 540);
    view.layer = layer;
    win.contentView = view;
    [win makeKeyAndOrderFront:nil];
    [win orderFrontRegardless];
    [NSApp activateIgnoringOtherApps:YES];
    // Warm up 2 frames & wait until WindowServer maps the window on screen BEFORE starting the
    // 8.0s measurement loop so we never flood CoreAnimation with unmapped drawables.
    for (int wu = 0; wu < 2; ++wu) {
        @autoreleasepool {
            id<CAMetalDrawable> wdrw = [layer nextDrawable];
            if (wdrw) {
                MTLRenderPassDescriptor *wrp = [MTLRenderPassDescriptor renderPassDescriptor];
                wrp.colorAttachments[0].texture = wdrw.texture;
                wrp.colorAttachments[0].loadAction = MTLLoadActionClear;
                wrp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.08, 1.0);
                wrp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> wcb = [queue commandBuffer];
                id<MTLRenderCommandEncoder> wenc = [wcb renderCommandEncoderWithDescriptor:wrp];
                [wenc setRenderPipelineState:pso];
                [wenc setFragmentTexture:texYs[0] atIndex:0];
                [wenc setFragmentTexture:texUVs[0] atIndex:1];
                [wenc setFragmentSamplerState:smp atIndex:0];
                [wenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [wenc endEncoding];
                [wcb presentDrawable:wdrw];
                [wcb commit];
                [wcb waitUntilCompleted];
            }
            pumpRunLoop(0.15);
        }
    }
    BOOL windowVisible = NO;
    for (int wpoll = 0; wpoll < 8 && !windowVisible; ++wpoll) {
        if ((win.occlusionState & NSWindowOcclusionStateVisible) != 0) { windowVisible = YES; break; }
        if (win.windowNumber > 0) {
            CFArrayRef wlist = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
            if (wlist) {
                for (CFIndex wi = 0; wi < CFArrayGetCount(wlist); ++wi) {
                    NSDictionary *winfo = (__bridge NSDictionary *)CFArrayGetValueAtIndex(wlist, wi);
                    if ([winfo[(__bridge NSString *)kCGWindowNumber] integerValue] == win.windowNumber) {
                        NSNumber *onscreen = winfo[(__bridge NSString *)kCGWindowIsOnscreen];
                        if (!onscreen || onscreen.boolValue) { windowVisible = YES; break; }
                    }
                }
                CFRelease(wlist);
            }
        }
        if (!windowVisible) pumpRunLoop(0.10);
    }
    teleBefore = queryDeviceTelemetry(dev);

    struct YCbCrStats {
        std::mutex mtx;
        std::vector<double> frameMs;
        std::vector<double> gpuExecMs;
        std::vector<double> waitSemMs;
        std::vector<double> fillMs;
        std::vector<double> nextDrawableMs;
        std::vector<double> cpuSubmitMs;
        int missedDeadlines = 0;
        int gpuCbFaults = 0;
        int frameIdx = 0;
        double tLastComplete = 0.0;
        NSString *lastCbError = @"";
    };
    auto stats = std::make_shared<YCbCrStats>();
    const double deadlineMs = 8.333;

    // Dedicated high-priority render queue keeps the main thread 100% free to pump NSRunLoop /
    // CoreAnimation Mach messages every 2ms (preventing the ~120ms main-thread nextDrawable stall!).
    dispatch_semaphore_t inflightSem = dispatch_semaphore_create(kRingSlots);
    dispatch_group_t inflightGroup = dispatch_group_create();
    dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_t renderQueue = dispatch_queue_create("local.gpu-debug.ycbcr.render", qattr);

    double tStart = nowSec();
    stats->tLastComplete = tStart;
    __block volatile BOOL renderDone = NO;

    IOSurfaceRef surf0 = ySurfs[0], surf1 = ySurfs[1], surf2 = ySurfs[2];
    id<MTLTexture> ty0 = texYs[0], ty1 = texYs[1], ty2 = texYs[2];
    id<MTLTexture> tuv0 = texUVs[0], tuv1 = texUVs[1], tuv2 = texUVs[2];

    dispatch_async(renderQueue, ^{
        IOSurfaceRef surfs[3] = {surf0, surf1, surf2};
        id<MTLTexture> tys[3] = {ty0, ty1, ty2};
        id<MTLTexture> tuvs[3] = {tuv0, tuv1, tuv2};
        int submittedIdx = 0;
        while ((nowSec() - tStart) < 8.0) {
            @autoreleasepool {
                double tW0 = nowSec();
                dispatch_semaphore_wait(inflightSem, DISPATCH_TIME_FOREVER);
                double tW1 = nowSec();

                int slot = submittedIdx % kRingSlots;
                IOSurfaceRef curSurf = surfs[slot];
                IOSurfaceLock(curSurf, 0, NULL);
                uint8_t *yb = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(curSurf, 0);
                uint8_t *ub = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(curSurf, 1);
                size_t ys = IOSurfaceGetBytesPerRowOfPlane(curSurf, 0);
                size_t us = IOSurfaceGetBytesPerRowOfPlane(curSurf, 1);
                uint8_t shift = (uint8_t)(submittedIdx * 4);
                for (uint32_t y = 0; y < H; ++y) {
                    memset(yb + y * ys, (uint8_t)(32 + ((y + shift) & 127)), W);
                }
                for (uint32_t y = 0; y < H / 2; ++y) {
                    uint8_t v = (uint8_t)(192 - ((y + shift) & 127));
                    uint16_t *row = (uint16_t *)(ub + y * us);
                    for (uint32_t x = 0; x < W / 2; ++x) {
                        uint8_t u = (uint8_t)(64 + ((x + shift) & 127));
                        row[x] = (uint16_t)u | ((uint16_t)v << 8);
                    }
                }
                IOSurfaceUnlock(curSurf, 0, NULL);
                double tF1 = nowSec();

                id<CAMetalDrawable> drw = [layer nextDrawable];
                double tD1 = nowSec();

                if (drw) {
                    double tSub0 = nowSec();
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = drw.texture;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.08, 1.0);
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                    [enc setRenderPipelineState:pso];
                    [enc setFragmentTexture:tys[slot] atIndex:0];
                    [enc setFragmentTexture:tuvs[slot] atIndex:1];
                    [enc setFragmentSamplerState:smp atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    [cb presentDrawable:drw];
                    dispatch_group_enter(inflightGroup);
                    std::shared_ptr<YCbCrStats> statsRef = stats;
                    [cb addCompletedHandler:^(id<MTLCommandBuffer> completedCb) {
                        double doneNow = nowSec();
                        {
                            std::lock_guard<std::mutex> lock(statsRef->mtx);
                            if (completedCb.status != MTLCommandBufferStatusCompleted || completedCb.error != nil) {
                                statsRef->gpuCbFaults++;
                                statsRef->lastCbError = [NSString stringWithFormat:@"status=%lu err=%@",
                                                         (unsigned long)completedCb.status,
                                                         completedCb.error.localizedDescription ?: @""];
                            } else {
                                double gs = completedCb.GPUStartTime, ge = completedCb.GPUEndTime;
                                if (ge > gs) statsRef->gpuExecMs.push_back((ge - gs) * 1000.0);
                                double dtMs = (doneNow - statsRef->tLastComplete) * 1000.0;
                                statsRef->tLastComplete = doneNow;
                                if (statsRef->frameIdx > 0) {
                                    statsRef->frameMs.push_back(dtMs);
                                    if (dtMs > deadlineMs) statsRef->missedDeadlines++;
                                }
                                statsRef->frameIdx++;
                            }
                        }
                        dispatch_semaphore_signal(inflightSem);
                        dispatch_group_leave(inflightGroup);
                    }];
                    [cb commit];
                    double tSub1 = nowSec();
                    {
                        std::lock_guard<std::mutex> lock(stats->mtx);
                        stats->waitSemMs.push_back((tW1 - tW0) * 1000.0);
                        stats->fillMs.push_back((tF1 - tW1) * 1000.0);
                        stats->nextDrawableMs.push_back((tD1 - tF1) * 1000.0);
                        stats->cpuSubmitMs.push_back((tSub1 - tSub0) * 1000.0);
                    }
                    submittedIdx++;
                } else {
                    {
                        std::lock_guard<std::mutex> lock(stats->mtx);
                        stats->waitSemMs.push_back((tW1 - tW0) * 1000.0);
                        stats->fillMs.push_back((tF1 - tW1) * 1000.0);
                        stats->nextDrawableMs.push_back((tD1 - tF1) * 1000.0);
                    }
                    dispatch_semaphore_signal(inflightSem);
                }
            }
        }
        renderDone = YES;
    });

    // Pump main runloop smoothly every 2ms while renderQueue submits frames (keeps WindowServer/CA alive!)
    while (!renderDone && (nowSec() - tStart) < 12.0) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
        }
    }
    dispatch_sync(renderQueue, ^{});
    // Wait for all in-flight command buffers via dispatch_group_wait so inflightSem returns to kRingSlots!
    long drainRc = dispatch_group_wait(inflightGroup, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    double totalSec = nowSec() - tStart;
    NSDictionary *teleAfter = queryDeviceTelemetry(dev);
    [win orderOut:nil];
    [win close];
    pumpRunLoop(0.05);
    for (int s = 0; s < kRingSlots; ++s) {
        if (ySurfs[s]) CFRelease(ySurfs[s]);
    }

    std::vector<double> frameMs, gpuExecMs, waitSemMs, fillMs, nextDrawableMs, cpuSubmitMs;
    int frameIdx = 0, missedDeadlines = 0, gpuCbFaults = 0;
    NSString *lastCbError = @"";
    {
        std::lock_guard<std::mutex> lock(stats->mtx);
        frameMs = stats->frameMs;
        gpuExecMs = stats->gpuExecMs;
        waitSemMs = stats->waitSemMs;
        fillMs = stats->fillMs;
        nextDrawableMs = stats->nextDrawableMs;
        cpuSubmitMs = stats->cpuSubmitMs;
        frameIdx = stats->frameIdx;
        missedDeadlines = stats->missedDeadlines;
        gpuCbFaults = stats->gpuCbFaults;
        lastCbError = stats->lastCbError ?: @"";
    }
    std::sort(frameMs.begin(), frameMs.end());
    std::sort(cpuSubmitMs.begin(), cpuSubmitMs.end());
    std::sort(gpuExecMs.begin(), gpuExecMs.end());
    std::sort(waitSemMs.begin(), waitSemMs.end());
    std::sort(fillMs.begin(), fillMs.end());
    std::sort(nextDrawableMs.begin(), nextDrawableMs.end());

    double avgFps = (totalSec > 0.0) ? ((double)frameIdx / totalSec) : 0.0;
    double p50 = percentile(frameMs, 50.0);
    double p95 = percentile(frameMs, 95.0);
    double p99 = percentile(frameMs, 99.0);
    double p99_9 = percentile(frameMs, 99.9);
    double longest = frameMs.empty() ? 0.0 : frameMs.back();
    double onePctLowFps = (p99 > 0.0) ? (1000.0 / p99) : 0.0;
    double pointOnePctLowFps = (p99_9 > 0.0) ? (1000.0 / p99_9) : 0.0;
    double cpuP95 = percentile(cpuSubmitMs, 95.0);
    double gpuP95 = percentile(gpuExecMs, 95.0);
    double waitSemP95 = percentile(waitSemMs, 95.0);
    double fillP95 = percentile(fillMs, 95.0);
    double nextDrwP95 = percentile(nextDrawableMs, 95.0);
    double wiredDelta = wiredMemoryMiB() - wiredBefore;

    BOOL ok = (frameIdx >= 60 && gpuCbFaults == 0 && drainRc == 0);
    NSString *res = ok ? @"pass" : @"fault";
    NSString *errCls = ok ? @"none" : (drainRc != 0 ? @"ycbcr_drain_timeout" : (gpuCbFaults > 0 ? @"metal_cb_fault" : @"low_frame_count"));
    NSString *detail = [NSString stringWithFormat:@"frames=%d cb_faults=%d vis=%d drain=%ld avg_fps=%.1f p50=%.2fms p95=%.2fms p99=%.2fms longest=%.2fms gpu_p95=%.2fms sub_p95=%.2fms nextDrw_p95=%.2fms fill_p95=%.2fms waitSem_p95=%.2fms wired_delta=%.1fMiB last_err=%@",
                        frameIdx, gpuCbFaults, windowVisible ? 1 : 0, drainRc, avgFps, p50, p95, p99, longest,
                        gpuP95, cpuP95, nextDrwP95, fillP95, waitSemP95, wiredDelta, lastCbError];
    record(@"ycbcr-video-test", ok, detail);

    NSMutableDictionary *caseObj = makeAcceptanceCase(
        env, @"ycbcr_nv12_live_video_120hz", res, errCls,
        frameIdx, deadlineMs, avgFps, p50, p95, p99, onePctLowFps, pointOnePctLowFps,
        longest, missedDeadlines, cpuP95, gpuP95, p95, 0, wiredDelta, detail);
    caseObj[@"gpu_faults"] = @(gpuCbFaults);
    caseObj[@"window_visible"] = @(windowVisible);
    caseObj[@"stage_p95_ms"] = @{
        @"wait_sem": @(waitSemP95),
        @"nv12_fill": @(fillP95),
        @"next_drawable": @(nextDrwP95),
        @"cpu_submit": @(cpuP95),
        @"gpu_exec": @(gpuP95),
    };
    NSDictionary *ycbcrTele = applyTelemetryToCase(caseObj, teleBefore, teleAfter, totalSec);
    recordStatus(@"telemetry-ycbcr", @"INFO", formatTelemetryLine(ycbcrTele));
    [allCases addObject:caseObj];

    writeJsonFile(caseObj, [bootDir stringByAppendingPathComponent:@"ycbcr_probe.json"]);
    writeJsonFile(caseObj, [kTestRoot stringByAppendingPathComponent:@"ycbcr-probe.json"]);
    writeJsonFile(caseObj, [kTestRoot stringByAppendingPathComponent:@"video-probe.log"]);
    return caseObj;
}

// ============================================================================
// Scenario 3B: Local HTML5 Browser GPU Matrix (WebGL1/2, Canvas2D, CSS Liquid Glass,
//              120 Hz rAF) + Safari com.apple.WebKit.GPU Crash Recovery Check
// ============================================================================
static NSDictionary *parseMatrixTitleJson(NSString *title) {
    NSString *prefix = @"GPU_MATRIX_DONE:";
    if (![title isKindOfClass:[NSString class]] || ![title hasPrefix:prefix]) return nil;
    NSString *jsonStr = [title substringFromIndex:prefix.length];
    NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [parsed isKindOfClass:[NSDictionary class]] ? (NSDictionary *)parsed : nil;
}

static BOOL runBrowserMatrixPage(BOOL safariPresent,
                                 NSDictionary *secondaryChromium,
                                 NSString *pageUrl,
                                 NSString *stepPrefix,
                                 int maxWaitSec,
                                 NSDictionary **parsedOut,
                                 NSString **rawTitleOut) {
    if (parsedOut) *parsedOut = nil;
    if (rawTitleOut) *rawTitleOut = @"";

    CGRect bounds = CGDisplayBounds(CGMainDisplayID());
    int winX = (int)bounds.origin.x + 80;
    int winY = (int)bounds.origin.y + 60;
    int winR = winX + (int)fmin(bounds.size.width - 160.0, 1280.0);
    int winB = winY + (int)fmin(bounds.size.height - 140.0, 820.0);

    BOOL launchedOk = NO;
    if (safariPresent) {
        NSString *script = [NSString stringWithFormat:
            @"tell application \"Safari\"\n"
            @"  activate\n"
            @"  if (count of documents) = 0 then\n"
            @"    make new document with properties {URL:\"%@\"}\n"
            @"  else\n"
            @"    set URL of front document to \"%@\"\n"
            @"  end if\n"
            @"  try\n"
            @"    set bounds of front window to {%d, %d, %d, %d}\n"
            @"  end try\n"
            @"end tell", pageUrl, pageUrl, winX, winY, winR, winB];
        (void)appleScriptWithTimeout(script, [stepPrefix stringByAppendingString:@"-open"], 35, &launchedOk);
    } else if (secondaryChromium) {
        NSTask *openTask = [NSTask new];
        openTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        openTask.arguments = @[@"-a", secondaryChromium[@"path"], pageUrl];
        launchedOk = [openTask launchAndReturnError:NULL];
        if (launchedOk) [openTask waitUntilExit];
        launchedOk = launchedOk && (openTask.terminationStatus == 0);
        record([stepPrefix stringByAppendingString:@"-open"], launchedOk,
               [NSString stringWithFormat:@"open %@ -> %@", secondaryChromium[@"name"], pageUrl]);
    }
    if (!launchedOk) return NO;

    NSString *lastTitle = @"";
    NSDictionary *parsed = nil;
    for (int sec = 0; sec < maxWaitSec; ++sec) {
        sleep(1);
        BOOL qOk = NO;
        NSString *title = @"";
        if (safariPresent) {
            title = appleScriptWithOutput(
                @"tell application \"Safari\"\n"
                @"  if (count of documents) > 0 then\n"
                @"    return name of front document\n"
                @"  else\n"
                @"    return \"NO_DOC\"\n"
                @"  end if\n"
                @"end tell",
                [NSString stringWithFormat:@"%@-poll-%d", stepPrefix, sec + 1], &qOk);
        } else if (secondaryChromium) {
            title = appleScriptWithOutput(
                [NSString stringWithFormat:
                 @"tell application \"%@\"\n"
                 @"  if (count of windows) > 0 then\n"
                 @"    return title of active tab of front window\n"
                 @"  else\n"
                 @"    return \"NO_DOC\"\n"
                 @"  end if\n"
                 @"end tell", secondaryChromium[@"name"]],
                [NSString stringWithFormat:@"%@-poll-%d", stepPrefix, sec + 1], &qOk);
        }
        if (qOk && title.length > 0) {
            lastTitle = title;
            parsed = parseMatrixTitleJson(title);
            if (parsed) break;
        }
    }
    if (parsedOut) *parsedOut = parsed;
    if (rawTitleOut) *rawTitleOut = lastTitle ?: @"";
    return parsed != nil;
}

static NSDictionary *runBrowserGpuMatrixAndRecoveryScenario(id<MTLDevice> dev,
                                                            NSString *bootDir,
                                                            const RunEnvMeta &env,
                                                            NSMutableArray *allCases) {
    recordStatus(@"browser-gpu-matrix", @"START",
                 @"Local HTML5 WebGL1/2+FBO, Canvas2D, CSS backdrop-filter/Liquid Glass, 120Hz rAF + WebKit.GPU recovery");
    NSString *matrixPath = [kSupportDir stringByAppendingPathComponent:@"browser-gpu-matrix.html"];
    BOOL safariPresent = [[NSFileManager defaultManager] fileExistsAtPath:@"/Applications/Safari.app"];
    NSDictionary *secondaryChromium = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/Applications/Chromium.app"]) {
        secondaryChromium = @{@"name": @"Chromium", @"path": @"/Applications/Chromium.app", @"bid": @"org.chromium.Chromium"};
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:@"/Applications/Google Chrome.app"]) {
        secondaryChromium = @{@"name": @"Google Chrome", @"path": @"/Applications/Google Chrome.app", @"bid": @"com.google.Chrome"};
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:matrixPath]) {
        NSString *msg = [NSString stringWithFormat:@"Missing %@", matrixPath];
        record(@"browser-gpu-matrix", NO, msg);
        NSMutableDictionary *mCase = makeAcceptanceCase(
            env, @"browser_gpu_matrix", @"missing", @"missing_matrix_html",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
        NSMutableDictionary *rCase = makeAcceptanceCase(
            env, @"safari_webkit_gpu_recovery", @"not_tested", @"missing_matrix_html",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
        [allCases addObject:mCase];
        [allCases addObject:rCase];
        return @{@"matrix": mCase, @"recovery": rCase};
    }

    if (!safariPresent && !secondaryChromium) {
        NSString *msg = @"No browser (Safari/Chromium/Chrome) installed";
        recordStatus(@"browser-gpu-matrix", @"INFO", msg);
        NSMutableDictionary *mCase = makeAcceptanceCase(
            env, @"browser_gpu_matrix", @"not_tested", @"no_browser_installed",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
        NSMutableDictionary *rCase = makeAcceptanceCase(
            env, @"safari_webkit_gpu_recovery", @"not_tested", @"safari_not_installed",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
        [allCases addObject:mCase];
        [allCases addObject:rCase];
        return @{@"matrix": mCase, @"recovery": rCase};
    }

    if (safariPresent) {
        // Ensure Safari is not already running (e.g. from session restore) so it reads fresh 120Hz prefs on cold start.
        terminateSafariIfRunning(@"pre-browser-matrix-120hz-prefs");
        // Safari/WebKit defaults PreferPageRenderingUpdatesNear60FPSEnabled=true on 120Hz displays,
        // throttling requestAnimationFrame (both browser-gpu-matrix and TestUFO) to 60fps.
        // Disable it before launching Safari so 120Hz rAF is honestly exercised.
        NSArray<NSString *> *keys = @[
            @"WebKitPreferences.preferPageRenderingUpdatesNear60FPSEnabled",
            @"WebKitExperimentalPreferPageRenderingUpdatesNear60FPSEnabled",
            @"WebKitPreferPageRenderingUpdatesNear60FPSEnabled",
        ];
        NSString *containerPlist = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Containers/com.apple.Safari/Data/Library/Preferences/com.apple.Safari.plist"];
        int okWrites = 0;
        for (NSString *key in keys) {
            NSTask *t = [NSTask new];
            t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/defaults"];
            t.arguments = @[@"write", @"com.apple.Safari", key, @"-bool", @"false"];
            if ([t launchAndReturnError:NULL]) {
                [t waitUntilExit];
                if (t.terminationStatus == 0) okWrites++;
            }
            if ([[NSFileManager defaultManager] fileExistsAtPath:containerPlist]) {
                NSTask *tc = [NSTask new];
                tc.executableURL = [NSURL fileURLWithPath:@"/usr/bin/defaults"];
                tc.arguments = @[@"write", containerPlist, key, @"-bool", @"false"];
                if ([tc launchAndReturnError:NULL]) [tc waitUntilExit];
            }
        }
        recordStatus(@"safari-120hz-pref", @"INFO",
                     [NSString stringWithFormat:@"disabled PreferPageRenderingUpdatesNear60FPSEnabled writes=%d containerExists=%d",
                      okWrites, [[NSFileManager defaultManager] fileExistsAtPath:containerPlist] ? 1 : 0]);
        // Pre-launch Safari cleanly via LaunchServices so AppleScript does not time out waiting on cold start.
        NSTask *preOpen = [NSTask new];
        preOpen.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        preOpen.arguments = @[@"-a", @"Safari"];
        if ([preOpen launchAndReturnError:NULL]) [preOpen waitUntilExit];
        for (int w = 0; w < 16; ++w) {
            if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Safari"].count > 0) break;
            usleep(250000);
        }
        sleep(2);
    }

    NSString *matrixUrl = [NSURL fileURLWithPath:matrixPath].absoluteString;
    NSString *activeBrowser = safariPresent ? @"Safari" : secondaryChromium[@"name"];
    NSString *gpuQuery = safariPresent ? @"WebKit.GPU" : @"Helper (GPU)";

    // ---- Part A: Primary Local HTML5 Browser GPU Matrix (4.5s rAF window) ----
    double wiredBefore = wiredMemoryMiB();
    double tMat0 = nowSec();
    NSDictionary *teleBefore = queryDeviceTelemetry(dev);
    pid_t wsBefore = findProcessPidByName(@"WindowServer");

    NSDictionary *parsed = nil;
    NSString *rawTitle = @"";
    (void)runBrowserMatrixPage(safariPresent, secondaryChromium,
                               [matrixUrl stringByAppendingString:@"?dur=4500"],
                               @"browser-matrix", 12, &parsed, &rawTitle);

    NSArray<NSNumber *> *gpuPids = findPidsContaining(gpuQuery);
    pid_t wsAfter = findProcessPidByName(@"WindowServer");
    int wsCrashes = (wsBefore > 0 && wsAfter != wsBefore) ? 1 : (wsAfter <= 0 ? 1 : 0);
    double wiredDelta = wiredMemoryMiB() - wiredBefore;

    BOOL webglOk = [parsed[@"webgl_ok"] boolValue];
    BOOL swRenderer = [parsed[@"sw_renderer"] boolValue];
    BOOL canvas2dOk = [parsed[@"canvas2d_ok"] boolValue];
    BOOL cssBackdropOk = [parsed[@"css_backdrop_ok"] boolValue];
    int frames = [parsed[@"frames"] intValue];
    double avgFps = [parsed[@"avg_fps"] doubleValue];
    double p50 = [parsed[@"p50_ms"] doubleValue];
    double p95 = [parsed[@"p95_ms"] doubleValue];
    double p99 = [parsed[@"p99_ms"] doubleValue];
    double onePctLow = [parsed[@"one_pct_low_fps"] doubleValue];
    double ptOnePctLow = [parsed[@"pt_one_pct_low_fps"] doubleValue];
    double longestMs = [parsed[@"longest_ms"] doubleValue];
    int missed = [parsed[@"missed"] intValue];

    BOOL matrixOk = (parsed != nil && webglOk && !swRenderer && canvas2dOk && cssBackdropOk &&
                     frames >= 30 && gpuPids.count > 0 && wsCrashes == 0);
    NSString *mRes = matrixOk ? @"pass" : @"fault";
    NSString *mErr = @"none";
    if (wsCrashes > 0) mErr = @"windowserver_crash";
    else if (!parsed) mErr = @"matrix_timeout_or_no_result";
    else if (swRenderer) mErr = @"webgl_software_fallback";
    else if (!webglOk) mErr = @"webgl_fbo_or_shader_failed";
    else if (!canvas2dOk) mErr = @"canvas2d_failed";
    else if (!cssBackdropOk) mErr = @"css_backdrop_filter_failed";
    else if (frames < 30) mErr = @"low_raf_frame_count";
    else if (gpuPids.count == 0) mErr = @"gpu_process_missing";

    NSString *mDetail = [NSString stringWithFormat:
        @"browser=%@ result=%@ webgl=%d(ver=%d sw=%d renderer=%@) canvas2d=%d css_backdrop=%d frames=%d avg_fps=%.1f p95=%.2fms p99=%.2fms gpuPids=%@ wsCrashes=%d",
        activeBrowser, mRes, webglOk ? 1 : 0, [parsed[@"webgl_ver"] intValue], swRenderer ? 1 : 0,
        parsed[@"webgl_renderer"] ?: @"", canvas2dOk ? 1 : 0, cssBackdropOk ? 1 : 0,
        frames, avgFps, p95, p99, gpuPids, wsCrashes];
    record(@"browser-gpu-matrix", matrixOk, mDetail);

    NSMutableDictionary *matrixCase = makeAcceptanceCase(
        env, @"browser_gpu_matrix", mRes, mErr,
        frames, 8.333, avgFps, p50, p95, p99, onePctLow, ptOnePctLow,
        longestMs, missed, 0, 0, p95, wsCrashes, wiredDelta, mDetail);
    matrixCase[@"browser"] = activeBrowser;
    matrixCase[@"gpu_pids"] = gpuPids;
    matrixCase[@"matrix_metrics"] = parsed ?: @{};
    matrixCase[@"raw_title"] = rawTitle ?: @"";
    applyTelemetryToCase(matrixCase, teleBefore, queryDeviceTelemetry(dev), nowSec() - tMat0);
    [allCases addObject:matrixCase];
    writeJsonFile(matrixCase, [bootDir stringByAppendingPathComponent:@"browser_gpu_matrix.json"]);
    writeJsonFile(matrixCase, [kTestRoot stringByAppendingPathComponent:@"browser-gpu-matrix.json"]);

    // ---- Part B: Safari com.apple.WebKit.GPU Crash Recovery + Post-Recovery Functional Render ----
    NSMutableDictionary *recoveryCase = nil;
    if (!safariPresent) {
        NSString *msg = @"Safari not installed; WebKit.GPU recovery not tested";
        recordStatus(@"safari-webkit-gpu-recovery", @"INFO", msg);
        recoveryCase = makeAcceptanceCase(
            env, @"safari_webkit_gpu_recovery", @"not_tested", @"safari_not_installed",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
    } else if (gpuPids.count == 0) {
        NSString *msg = @"No com.apple.WebKit.GPU PID active prior to recovery test";
        record(@"safari-webkit-gpu-recovery", NO, msg);
        recoveryCase = makeAcceptanceCase(
            env, @"safari_webkit_gpu_recovery", @"fault", @"no_webkit_gpu_process",
            0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, wsCrashes, 0, msg);
    } else {
        recordStatus(@"safari-webkit-gpu-recovery", @"START",
                     @"Injecting SIGKILL on com.apple.WebKit.GPU and verifying respawn + live WebGL/Canvas2D/CSS recovery");
        double wiredPreRec = wiredMemoryMiB();
        pid_t wsPreKill = findProcessPidByName(@"WindowServer");
        pid_t victimPid = (pid_t)[gpuPids[0] intValue];
        double tKill = nowSec();
        int krc = kill(victimPid, SIGKILL);
        int kerr = errno;

        if (krc != 0 && kerr == EPERM) {
            NSString *msg = [NSString stringWithFormat:@"kill(%d, SIGKILL) returned EPERM; recovery not tested", victimPid];
            recordStatus(@"safari-webkit-gpu-recovery", @"INFO", msg);
            recoveryCase = makeAcceptanceCase(
                env, @"safari_webkit_gpu_recovery", @"not_tested", @"kill_eperm",
                0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, msg);
        } else {
            usleep(400000);
            NSDictionary *recParsed = nil;
            NSString *recRawTitle = @"";
            (void)runBrowserMatrixPage(YES, nil,
                                       [matrixUrl stringByAppendingString:@"?recovery=1&dur=2500"],
                                       @"webkit-recovery", 10, &recParsed, &recRawTitle);
            double recoveryMs = (nowSec() - tKill) * 1000.0;
            NSArray<NSNumber *> *postKillPids = findPidsContaining(@"WebKit.GPU");
            BOOL newGpuPidSpawned = NO;
            for (NSNumber *p in postKillPids) {
                if ((pid_t)p.intValue != victimPid && p.intValue > 0) {
                    newGpuPidSpawned = YES;
                    break;
                }
            }
            pid_t wsPostKill = findProcessPidByName(@"WindowServer");
            int recWsCrashes = (wsPreKill > 0 && wsPostKill != wsPreKill) ? 1 : (wsPostKill <= 0 ? 1 : 0);
            double recWiredDelta = wiredMemoryMiB() - wiredPreRec;

            BOOL recWebglOk = [recParsed[@"webgl_ok"] boolValue];
            BOOL recSw = [recParsed[@"sw_renderer"] boolValue];
            BOOL recC2dOk = [recParsed[@"canvas2d_ok"] boolValue];
            BOOL recCssOk = [recParsed[@"css_backdrop_ok"] boolValue];
            int recFrames = [recParsed[@"frames"] intValue];
            BOOL recRenderOk = (recParsed != nil && recWebglOk && !recSw && recC2dOk && recCssOk && recFrames >= 20);
            BOOL recoveryOk = (recWsCrashes == 0 && newGpuPidSpawned && recRenderOk);

            NSString *rRes = recoveryOk ? @"pass" : @"fault";
            NSString *rErr = @"none";
            if (recWsCrashes > 0) rErr = @"windowserver_crash_on_gpu_kill";
            else if (!newGpuPidSpawned) rErr = @"webkit_gpu_failed_to_respawn";
            else if (recSw) rErr = @"post_recovery_software_fallback";
            else if (!recRenderOk) rErr = @"post_recovery_render_failed";

            NSString *rDetail = [NSString stringWithFormat:
                @"killed_pid=%d kill_rc=%d new_gpu_pids=%@ respawned=%d render_ok=%d recovery_ms=%.1f wsCrashes=%d frames=%d avg_fps=%.1f",
                victimPid, krc, postKillPids, newGpuPidSpawned ? 1 : 0, recRenderOk ? 1 : 0,
                recoveryMs, recWsCrashes, recFrames, [recParsed[@"avg_fps"] doubleValue]];
            record(@"safari-webkit-gpu-recovery", recoveryOk, rDetail);

            recoveryCase = makeAcceptanceCase(
                env, @"safari_webkit_gpu_recovery", rRes, rErr,
                recFrames, 8.333, [recParsed[@"avg_fps"] doubleValue],
                [recParsed[@"p50_ms"] doubleValue], [recParsed[@"p95_ms"] doubleValue],
                [recParsed[@"p99_ms"] doubleValue], [recParsed[@"one_pct_low_fps"] doubleValue],
                [recParsed[@"pt_one_pct_low_fps"] doubleValue], [recParsed[@"longest_ms"] doubleValue],
                [recParsed[@"missed"] intValue], 0, 0, recoveryMs, recWsCrashes, recWiredDelta, rDetail);
            recoveryCase[@"killed_pid"] = @(victimPid);
            recoveryCase[@"recovered_pids"] = postKillPids;
            recoveryCase[@"recovery_ms"] = @(recoveryMs);
            recoveryCase[@"post_recovery_matrix"] = recParsed ?: @{};
        }
    }
    [allCases addObject:recoveryCase];
    writeJsonFile(recoveryCase, [bootDir stringByAppendingPathComponent:@"webkit_gpu_recovery.json"]);
    writeJsonFile(recoveryCase, [kTestRoot stringByAppendingPathComponent:@"webkit-gpu-recovery.json"]);
    return @{@"matrix": matrixCase, @"recovery": recoveryCase};
}

// ============================================================================
// Scenario 4: Browser Live 120 Hz Verification (https://testufo.com/)
// ============================================================================
static NSDictionary *runTestUfoBrowserScenario(NSString *bootDir, const RunEnvMeta &env, NSMutableArray *allCases) {
    recordStatus(@"browser-testufo", @"START", @"Detecting browsers and launching https://testufo.com/");
    double wiredBefore = wiredMemoryMiB();

    NSArray<NSDictionary *> *candidates = @[
        @{@"name": @"Safari",        @"path": @"/Applications/Safari.app",        @"bid": @"com.apple.Safari",       @"gpuProc": @"WebKit.GPU"},
        @{@"name": @"Chromium",      @"path": @"/Applications/Chromium.app",      @"bid": @"org.chromium.Chromium",  @"gpuProc": @"Chromium"},
        @{@"name": @"Google Chrome", @"path": @"/Applications/Google Chrome.app", @"bid": @"com.google.Chrome",      @"gpuProc": @"Chrome"},
    ];
    NSMutableArray<NSString *> *installed = [NSMutableArray array];
    NSDictionary *secondaryChromium = nil;
    for (NSDictionary *c in candidates) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:c[@"path"]]) {
            [installed addObject:c[@"name"]];
            if (![c[@"name"] isEqualToString:@"Safari"] && !secondaryChromium) secondaryChromium = c;
        }
    }
    recordStatus(@"browser-inventory", @"INFO",
                 [NSString stringWithFormat:@"installed=[%@]", [installed componentsJoinedByString:@", "]]);

    BOOL safariPresent = [[NSFileManager defaultManager] fileExistsAtPath:@"/Applications/Safari.app"];
    if (!safariPresent && !secondaryChromium) {
        record(@"browser-testufo", NO, @"No supported browser installed (Safari/Chromium/Chrome)");
        NSMutableDictionary *c = makeAcceptanceCase(env, @"browser_testufo_120hz", @"missing", @"no_browser_installed",
                                                    0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                                    @"No browser app found in /Applications");
        [allCases addObject:c];
        return c;
    }

    NSString *activeBrowser = safariPresent ? @"Safari" : secondaryChromium[@"name"];
    CGRect screen = CGDisplayBounds(CGMainDisplayID());
    int winX = (int)(screen.origin.x + 20);
    int winY = (int)(screen.origin.y + 36);
    int winR = (int)(CGRectGetMaxX(screen) - 20);
    int winB = (int)(CGRectGetMaxY(screen) - 60);

    BOOL launchedOk = NO;
    if (safariPresent) {
        NSString *script = [NSString stringWithFormat:
            @"tell application \"Safari\"\n"
            @"  activate\n"
            @"  if (count of documents) = 0 then\n"
            @"    make new document with properties {URL:\"%@\"}\n"
            @"  else\n"
            @"    set URL of front document to \"%@\"\n"
            @"  end if\n"
            @"  try\n"
            @"    set bounds of front window to {%d, %d, %d, %d}\n"
            @"  end try\n"
            @"end tell", kTestUfoURL, kTestUfoURL, winX, winY, winR, winB];
        (void)appleScriptWithTimeout(script, @"open-safari-testufo", 25, &launchedOk);
    } else {
        NSTask *openTask = [NSTask new];
        openTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        openTask.arguments = @[@"-a", secondaryChromium[@"path"], kTestUfoURL];
        launchedOk = [openTask launchAndReturnError:NULL];
        if (launchedOk) [openTask waitUntilExit];
        record(@"open-chromium-testufo", launchedOk && openTask.terminationStatus == 0,
               [NSString stringWithFormat:@"open %@ -> %@", secondaryChromium[@"name"], kTestUfoURL]);
    }

    // Hold ~22 seconds so the 10-second camera captures >=2 crisp frames of live https://testufo.com/
    // while checking browser & GPU process health at +10s and +20s.
    NSString *gpuQuery = safariPresent ? @"WebKit.GPU" : @"Helper (GPU)";
    sleep(10);
    NSArray<NSNumber *> *gpuPidsT10 = findPidsContaining(gpuQuery);
    BOOL appAliveT10 = [NSRunningApplication runningApplicationsWithBundleIdentifier:
                        (safariPresent ? @"com.apple.Safari" : secondaryChromium[@"bid"])].count > 0;
    recordStatus(@"testufo-health-10s", @"INFO",
                 [NSString stringWithFormat:@"browser=%@ alive=%d gpuPids=%@", activeBrowser, appAliveT10 ? 1 : 0, gpuPidsT10]);

    sleep(12);
    NSArray<NSNumber *> *gpuPidsT22 = findPidsContaining(gpuQuery);
    BOOL appAliveT22 = [NSRunningApplication runningApplicationsWithBundleIdentifier:
                        (safariPresent ? @"com.apple.Safari" : secondaryChromium[@"bid"])].count > 0;

    NSString *loadedUrl = @"";
    NSString *loadedTitle = @"";
    BOOL urlQueryOk = NO;
    if (safariPresent && appAliveT22) {
        NSString *probe = appleScriptWithOutput(
            @"tell application \"Safari\"\n"
            @"  if (count of documents) > 0 then\n"
            @"    return (URL of front document) & \" | \" & (name of front document)\n"
            @"  else\n"
            @"    return \"NO_DOC\"\n"
            @"  end if\n"
            @"end tell", @"probe-safari-testufo-url", &urlQueryOk);
        NSArray *parts = [probe componentsSeparatedByString:@" | "];
        if (parts.count >= 1) loadedUrl = parts[0];
        if (parts.count >= 2) loadedTitle = parts[1];
    } else if (!safariPresent && appAliveT22 && secondaryChromium) {
        NSString *probe = appleScriptWithOutput(
            [NSString stringWithFormat:
             @"tell application \"%@\"\n"
             @"  if (count of windows) > 0 then\n"
             @"    return (URL of active tab of front window) & \" | \" & (title of active tab of front window)\n"
             @"  else\n"
             @"    return \"NO_DOC\"\n"
             @"  end if\n"
             @"end tell", secondaryChromium[@"name"]],
            @"probe-chromium-testufo-url", &urlQueryOk);
        NSArray *parts = [probe componentsSeparatedByString:@" | "];
        if (parts.count >= 1) loadedUrl = parts[0];
        if (parts.count >= 2) loadedTitle = parts[1];
    }

    // Require GPU process alive across checks (both T10 and T22) AND verified page load for Contract 7 pass.
    BOOL gpuProcessAlive = (gpuPidsT10.count > 0 && gpuPidsT22.count > 0);
    BOOL gpuProcessSeen  = (gpuPidsT10.count > 0 || gpuPidsT22.count > 0);
    BOOL pageLoaded = (urlQueryOk &&
                       [loadedUrl.lowercaseString containsString:@"testufo.com"] &&
                       loadedTitle.length > 0 &&
                       ![loadedTitle.lowercaseString containsString:@"failed to open"] &&
                       ![loadedTitle.lowercaseString containsString:@"not connected"] &&
                       ![loadedTitle.lowercaseString containsString:@"can\u2019t be reached"] &&
                       ![loadedTitle.lowercaseString containsString:@"no_doc"]);
    double wiredDelta = wiredMemoryMiB() - wiredBefore;

    // Contract 7 honesty: never mark pass unless BOTH page load AND GPU process liveness are verified!
    NSString *caseResult = @"not_tested";
    NSString *errClass = @"none";
    BOOL stepPass = NO;
    if (!launchedOk || !appAliveT10 || !appAliveT22) {
        caseResult = @"fault";
        errClass = @"browser_crash_or_launch_fail";
        stepPass = NO;
    } else if (!gpuProcessAlive) {
        caseResult = @"fault";
        errClass = gpuProcessSeen ? @"gpu_process_died_during_run" : @"gpu_process_not_detected";
        stepPass = NO;
    } else if (!pageLoaded) {
        caseResult = @"not_tested";
        errClass = urlQueryOk ? @"network_unavailable_or_page_not_loaded" : @"page_load_unverified";
        stepPass = YES;
    } else {
        caseResult = @"pass";
        errClass = @"none";
        stepPass = YES;
    }

    NSString *detail = [NSString stringWithFormat:@"browser=%@ installed=[%@] alive10=%d alive22=%d gpuProc=%d url=%@ title=%@ result=%@",
                        activeBrowser, [installed componentsJoinedByString:@","],
                        appAliveT10 ? 1 : 0, appAliveT22 ? 1 : 0, gpuProcessSeen ? 1 : 0,
                        loadedUrl, loadedTitle, caseResult];
    recordStatus(@"browser-testufo",
                 [caseResult isEqualToString:@"pass"] ? @"PASS" : ([caseResult isEqualToString:@"not_tested"] ? @"INFO" : @"FAIL"),
                 detail);
    (void)stepPass;

    NSMutableDictionary *caseObj = makeAcceptanceCase(
        env, @"browser_testufo_120hz", caseResult, errClass,
        0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, wiredDelta, detail);
    caseObj[@"installed_browsers"] = installed;
    caseObj[@"active_browser"] = activeBrowser;
    caseObj[@"target_url"] = kTestUfoURL;
    caseObj[@"observed_url"] = loadedUrl;
    caseObj[@"observed_title"] = loadedTitle;
    caseObj[@"gpu_process_detected"] = @(gpuProcessSeen);
    [allCases addObject:caseObj];

    writeJsonFile(caseObj, [bootDir stringByAppendingPathComponent:@"testufo_report.json"]);
    writeJsonFile(caseObj, [kTestRoot stringByAppendingPathComponent:@"testufo-report.json"]);
    return caseObj;
}

// ============================================================================
// Main Entrypoint
// ============================================================================
int main(void) {
    @autoreleasepool {
        fprintf(stderr, "[GpuDebugRunner] start pid=%d uid=%u euid=%u args=%s\n",
                getpid(), (unsigned)getuid(), (unsigned)geteuid(), bootArgsString().UTF8String);
        fflush(stderr);
        if (!selected()) {
            fprintf(stderr, "[GpuDebugRunner] not selected by boot-args; exiting 0\n");
            fflush(stderr);
            return 0;
        }
        struct timeval boot = {};
        size_t length = sizeof(boot);
        if (sysctlbyname("kern.boottime", &boot, &length, NULL, 0)) {
            fprintf(stderr, "[GpuDebugRunner] sysctl kern.boottime failed: %s\n", strerror(errno));
            fflush(stderr);
            return 1;
        }

        NSString *bootDir = [NSString stringWithFormat:@"%@/gpu-debug/%lld-%d",
                             kTestRoot, (long long)boot.tv_sec, boot.tv_usec];
        NSError *dirErr = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:bootDir.stringByDeletingLastPathComponent
                                 withIntermediateDirectories:YES attributes:nil error:&dirErr];
        if (mkdir(bootDir.fileSystemRepresentation, 0755)) {
            int mkErr = errno;
            if (mkErr == EEXIST) {
                fprintf(stderr, "[GpuDebugRunner] bootDir already exists (%s); exiting 0\n",
                        bootDir.UTF8String);
                fflush(stderr);
                return 0;
            }
            fprintf(stderr, "[GpuDebugRunner] mkdir(%s) failed: %s (parentErr=%s); falling back to NSTemporaryDirectory()\n",
                    bootDir.UTF8String, strerror(mkErr),
                    dirErr ? dirErr.localizedDescription.UTF8String : "none");
            fflush(stderr);
            bootDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"gpu-debug-%lld-%d", (long long)boot.tv_sec, boot.tv_usec]];
            if (mkdir(bootDir.fileSystemRepresentation, 0755) && errno != EEXIST) {
                fprintf(stderr, "[GpuDebugRunner] fallback mkdir(%s) failed: %s\n",
                        bootDir.UTF8String, strerror(errno));
                fflush(stderr);
                return 1;
            }
        }

        reportFile = fopen([bootDir stringByAppendingPathComponent:@"events.jsonl"].fileSystemRepresentation, "a");
        if (!reportFile) {
            fprintf(stderr, "[GpuDebugRunner] fopen(%s/events.jsonl) failed: %s\n",
                    bootDir.UTF8String, strerror(errno));
            fflush(stderr);
            return 1;
        }
        fprintf(stderr, "[GpuDebugRunner] initialized bootDir=%s\n", bootDir.UTF8String);
        fflush(stderr);
        setvbuf(reportFile, NULL, _IOLBF, 0);
        timeoutFD = fileno(reportFile);

        diagMirror = fopen([kTestRoot stringByAppendingPathComponent:@"graphics-events.log"].fileSystemRepresentation, "w");
        if (diagMirror) {
            setvbuf(diagMirror, NULL, _IOLBF, 0);
            mirrorFD = fileno(diagMirror);
        }

        struct sigaction action = {};
        action.sa_handler = deadlineExpired;
        sigemptyset(&action.sa_mask);
        launchMonotonic = [NSProcessInfo processInfo].systemUptime;
        bootEpoch = boot.tv_sec;
        if (sigaction(SIGALRM, &action, NULL)) {
            record(@"watchdog", NO, @"Cannot install the deadline handler");
            if (diagMirror) fclose(diagMirror);
            fclose(reportFile);
            return 1;
        }

        IOPMAssertionID displayAssertion = kIOPMNullAssertionID;
        IOPMAssertionID systemAssertion = kIOPMNullAssertionID;
        IOPMAssertionID activityAssertion = kIOPMNullAssertionID;
        IOReturn dispRes = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
            CFSTR("gpu-debug display awake"), &displayAssertion);
        IOReturn sysRes = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
            CFSTR("gpu-debug system awake"), &systemAssertion);
        IOReturn actRes = IOPMAssertionDeclareUserActivity(
            CFSTR("gpu-debug startup"), kIOPMUserActiveLocal, &activityAssertion);
        record(@"display-awake", dispRes == kIOReturnSuccess && sysRes == kIOReturnSuccess,
               [NSString stringWithFormat:@"display=%d system=%d activity=%d", dispRes, sysRes, actRes]);
        recordSessionState(@"session-startup");

        if (armBudget(@"initialization", FinishByUptime) <= InitializationSeconds) {
            record(@"initialization", NO, @"Insufficient time for startup settle wait before boot deadline");
            alarm(0);
            if (displayAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(displayAssertion);
            if (systemAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(systemAssertion);
            if (diagMirror) fclose(diagMirror);
            fclose(reportFile);
            return 124;
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];
        unsigned settleSec = (elapsedSinceBoot() >= 95.0) ? 10 : InitializationSeconds;
        record(@"startup", YES, [NSString stringWithFormat:@"Waiting %u seconds after Aqua login (boot+%.1fs)", settleSec, elapsedSinceBoot()]);
        unsigned remaining = settleSec;
        while (remaining > 0) {
            unsigned slice = remaining > 25 ? 25 : remaining;
            unsigned left = sleep(slice);
            remaining -= (slice - left);
            if (remaining > 0) {
                (void)IOPMAssertionDeclareUserActivity(
                    CFSTR("gpu-debug keepawake"), kIOPMUserActiveLocal, &activityAssertion);
            }
        }
        (void)IOPMAssertionDeclareUserActivity(CFSTR("gpu-debug gui"), kIOPMUserActiveLocal, &activityAssertion);
        recordSessionState(@"session-pre-gui");

        if (!selected()) {
            record(@"profile", NO, @"gpu-debug is no longer selected");
            if (diagMirror) fclose(diagMirror);
            fclose(reportFile);
            return 1;
        }
        if (!armBudget(@"GPU + GUI actions", ActionSeconds)) {
            alarm(0);
            if (displayAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(displayAssertion);
            if (systemAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(systemAssertion);
            if (diagMirror) fclose(diagMirror);
            fclose(reportFile);
            return 124;
        }

        // ---- Step 0: Backend & Display Verification (Zero Silent Fallback) ----
        double wiredStart = wiredMemoryMiB();
        pid_t wsPidStart = findProcessPidByName(@"WindowServer");
        NSString *gpuShort = bootArgValue(@"gpu");
        NSString *requestedBackend = bootArgValue(@"gpu-backend");
        if (!requestedBackend) {
            if ([gpuShort isEqualToString:@"m2v"]) requestedBackend = @"baseline-m2v";
            else if (!gpuShort || [gpuShort isEqualToString:@"v2"]) requestedBackend = @"native-v2";
            else requestedBackend = gpuShort;
        }

        NSString *gpuBuildPath = [kBundleDir stringByAppendingPathComponent:@"Contents/Resources/gpu-build.json"];
        NSData *gpuBuildData = [NSData dataWithContentsOfFile:gpuBuildPath];
        NSDictionary *gpuBuild = gpuBuildData ? [NSJSONSerialization JSONObjectWithData:gpuBuildData options:0 error:NULL] : nil;
        BOOL turnipDylibOnDisk = [[NSFileManager defaultManager] fileExistsAtPath:
            [kBundleDir stringByAppendingPathComponent:@"Contents/MacOS/libvulkan_freedreno.dylib"]];

        id<MTLDevice> mtlDev = MTLCreateSystemDefaultDevice();
        NSString *mtlName = mtlDev ? (mtlDev.name ?: @"unnamed") : @"<nil>";
        double sessionTeleStartSec = nowSec();
        NSDictionary *sessionTeleStart = queryDeviceTelemetry(mtlDev);
        recordStatus(@"telemetry-init", @"INFO",
                     sessionTeleStart ? @"nmTelemetrySnapshot selector available" : @"nmTelemetrySnapshot unavailable on current backend");
        BOOL looksSoftware = (!mtlDev || [mtlName.lowercaseString containsString:@"software"] ||
                              [mtlName.lowercaseString containsString:@"cpu"]);
        BOOL mtlNameIsNativeV2 = (mtlDev != nil && [mtlName containsString:@"NativeMetal V2"]);

        // Inspect actual dyld loaded images in this process AFTER MTLCreateSystemDefaultDevice().
        // A stale unreferenced file on persistent UFS cannot fool dyld; conversely, any loaded
        // Vulkan/Turnip/m2v image immediately fails zero-fallback verification.
        BOOL nativeBundleLoaded = NO;
        BOOL turnipDylibLoaded = NO;
        uint32_t imgCount = _dyld_image_count();
        for (uint32_t idx = 0; idx < imgCount; ++idx) {
            const char *cpath = _dyld_get_image_name(idx);
            if (!cpath) continue;
            NSString *path = [NSString stringWithUTF8String:cpath];
            NSString *lower = path.lowercaseString;
            if ([path hasSuffix:@"NativeAdrenoMetal.bundle/Contents/MacOS/NativeAdrenoMetal"]) {
                nativeBundleLoaded = YES;
            }
            if ([lower containsString:@"libvulkan"] || [lower containsString:@"freedreno"] ||
                [lower containsString:@"turnip"] || [lower containsString:@"metal2vulkan"]) {
                turnipDylibLoaded = YES;
            }
        }
        BOOL linkedDylibsClean = NO;
        NSArray *linkedDylibs = [gpuBuild[@"linked_dylibs"] isKindOfClass:[NSArray class]] ? gpuBuild[@"linked_dylibs"] : nil;
        if (linkedDylibs.count > 0) {
            linkedDylibsClean = YES;
            for (id entry in linkedDylibs) {
                if (![entry isKindOfClass:[NSString class]]) continue;
                NSString *lower = [(NSString *)entry lowercaseString];
                if ([lower containsString:@"vulkan"] || [lower containsString:@"freedreno"] ||
                    [lower containsString:@"turnip"] || [lower containsString:@"metal2vulkan"]) {
                    linkedDylibsClean = NO;
                    break;
                }
            }
        }

        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
        size_t dispW = mode ? CGDisplayModeGetPixelWidth(mode) : 0;
        size_t dispH = mode ? CGDisplayModeGetPixelHeight(mode) : 0;
        double dispHz = mode ? CGDisplayModeGetRefreshRate(mode) : 0.0;
        if (mode) CGDisplayModeRelease(mode);
        NSString *displayModeStr = [NSString stringWithFormat:@"%zux%zu@%.0fhz", dispW, dispH, dispHz > 0 ? dispHz : 120.0];
        recordStatus(@"display-refresh", @"INFO", [NSString stringWithFormat:@"width=%zu height=%zu rawRefreshHz=%.2f", dispW, dispH, dispHz]);

        NSString *declaredBackend = [gpuBuild[@"backend"] isKindOfClass:[NSString class]] ? gpuBuild[@"backend"] : @"unknown";
        NSString *driverRev = [gpuBuild[@"driver_rev"] isKindOfClass:[NSString class]] ? gpuBuild[@"driver_rev"]
                            : ([gpuBuild[@"component"] isKindOfClass:[NSString class]] ? gpuBuild[@"component"] : @"unknown");
        BOOL m2vRuntimeFlag = gpuBuild[@"m2v_runtime"] ? [gpuBuild[@"m2v_runtime"] boolValue] : turnipDylibLoaded;
        BOOL turnipRuntimeFlag = gpuBuild[@"turnip_runtime"] ? [gpuBuild[@"turnip_runtime"] boolValue] : turnipDylibLoaded;

        BOOL backendOk = NO;
        NSString *effectiveBackend = @"unknown";
        NSString *backendErrorClass = @"none";
        if ([requestedBackend isEqualToString:@"native-v2"]) {
            BOOL nativeDeclared = [declaredBackend isEqualToString:@"native_adreno740"];
            backendOk = (!looksSoftware && mtlNameIsNativeV2 && nativeDeclared &&
                         nativeBundleLoaded && !turnipDylibLoaded && linkedDylibsClean &&
                         !m2vRuntimeFlag && !turnipRuntimeFlag);
            effectiveBackend = backendOk ? @"native_adreno740" : @"invalid_or_fallback";
            if (!backendOk) backendErrorClass = @"silent_fallback_or_wrong_backend";
        } else if ([requestedBackend isEqualToString:@"baseline-m2v"]) {
            backendOk = !looksSoftware;
            effectiveBackend = @"m2v_turnip_baseline";
            if (!backendOk) backendErrorClass = @"no_metal_device";
        } else {
            backendOk = NO;
            effectiveBackend = @"unknown";
            backendErrorClass = @"unknown_gpu_backend_arg";
        }

        NSString *backendDetail = [NSString stringWithFormat:
            @"requested=%@ declared=%@ effective=%@ mtlDevice=%@ nativeLoaded=%d turnipLoaded=%d turnipOnDisk=%d linkedClean=%d m2v=%d turnip=%d display=%@",
            requestedBackend, declaredBackend, effectiveBackend, mtlName,
            nativeBundleLoaded ? 1 : 0, turnipDylibLoaded ? 1 : 0, turnipDylibOnDisk ? 1 : 0,
            linkedDylibsClean ? 1 : 0, m2vRuntimeFlag ? 1 : 0, turnipRuntimeFlag ? 1 : 0, displayModeStr];
        record(@"backend-verify", backendOk, backendDetail);

        RunEnvMeta env;
        env.driverRev = driverRev;
        env.backend = effectiveBackend;
        BOOL noSamplingFlag = [bootArgValue(@"gpu-ns") isEqualToString:@"1"];
        BOOL diagOrTraceActive = [bootArgValue(@"diag") isEqualToString:@"1"] ||
                                 [bootArgValue(@"gpu-trace") isEqualToString:@"1"];
        env.buildType = (noSamplingFlag && !diagOrTraceActive) ? @"release_no_sampling" : @"debug_diagnostic";
        env.displayMode = displayModeStr;
        env.powerMode = @"unknown";
        env.thermalState = @"initial";
        env.rawLogPath = bootDir;

        NSMutableArray *allCases = [NSMutableArray array];
        [allCases addObject:makeAcceptanceCase(env, @"backend_identity_no_fallback",
                                               backendOk ? @"pass" : @"fault", backendErrorClass,
                                               0, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, backendDetail)];

        // Quit any session-restored Safari before Step 1 so it never competes with ShengApiBoundary or YCbCr.
        terminateSafariIfRunning(@"pre-step1-clean");

        // ---- Step 1: ShengApiBoundary (7 bit-exact Tier 1 cases) ----
        NSDictionary *boundarySummary = runApiBoundaryScenario(bootDir, env, allCases);

        // ---- Step 2: Live YCbCr NV12 Video Test ----
        NSDictionary *ycbcrSummary = runYCbCrVideoScenario(mtlDev, bootDir, env, allCases);

        // Write incremental checkpoint report so completed Step 0/1/2 results always persist even if a later GUI step times out
        {
            NSDictionary *ckpt = @{
                @"schema": @"sheng-gpu-debug-report/v1",
                @"checkpoint": @"post_ycbcr",
                @"device": @"sheng",
                @"chip_id": @"0x43050a01",
                @"requested_backend": requestedBackend,
                @"effective_backend": effectiveBackend,
                @"driver_rev": driverRev,
                @"gpu_device_name": mtlName,
                @"display_mode": displayModeStr,
                @"elapsed_boot_sec": @(elapsedSinceBoot()),
                @"summaries": @{
                    @"api_boundary": boundarySummary ?: @{},
                    @"ycbcr_video": ycbcrSummary ?: @{},
                },
                @"cases": allCases,
            };
            writeJsonFile(ckpt, [kTestRoot stringByAppendingPathComponent:@"gpu-debug-report.json"]);
        }

        // ---- Step 3: Desktop / WindowServer Smoke (apps + drag + Control Center) ----
        {
            NSTask *termTask = [NSTask new];
            termTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
            termTask.arguments = @[@"-a", @"Terminal"];
            BOOL termOk = [termTask launchAndReturnError:NULL];
            if (termOk) [termTask waitUntilExit];
            record(@"open-terminal", termOk && termTask.terminationStatus == 0,
                   [NSString stringWithFormat:@"open -a Terminal rc=%d", termOk ? termTask.terminationStatus : -1]);
        }
        sleep(1);
        appleScript(@"tell application \"TextEdit\"\nactivate\nmake new document with properties {text:\"gpu-debug NativeMetal verification\"}\nend tell", @"open-textedit");
        sleep(1);
        {
            NSTask *fTask = [NSTask new];
            fTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
            fTask.arguments = @[@"-a", @"Finder", @"/Users/Shared"];
            BOOL fOk = [fTask launchAndReturnError:NULL];
            if (fOk) [fTask waitUntilExit];
            record(@"open-finder", fOk && fTask.terminationStatus == 0,
                   [NSString stringWithFormat:@"open -a Finder /Users/Shared rc=%d", fOk ? fTask.terminationStatus : -1]);
        }
        sleep(2);

        BOOL accessibility = AXIsProcessTrusted();
        BOOL events = CGPreflightPostEventAccess();
        record(@"accessibility", accessibility, @"AXIsProcessTrusted");
        record(@"input-events", events, @"CGPreflightPostEventAccess");

        double wiredPreDrag = wiredMemoryMiB();
        double tDrag0 = nowSec();
        NSDictionary *telePreDrag = queryDeviceTelemetry(mtlDev);
        BOOL dragOk = NO;
        if (accessibility && events) dragOk = dragFinder();
        else record(@"window-drag", NO, @"Required scoped GUI permission is unavailable");
        NSMutableDictionary *dragCase = makeAcceptanceCase(env, @"desktop_window_drag",
                                               dragOk ? @"pass" : @"fault", dragOk ? @"none" : @"drag_failed",
                                               3, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                               wiredMemoryMiB() - wiredPreDrag, @"3x Finder window drag");
        applyTelemetryToCase(dragCase, telePreDrag, queryDeviceTelemetry(mtlDev), nowSec() - tDrag0);
        [allCases addObject:dragCase];

        double wiredPreCC = wiredMemoryMiB();
        double tCC0 = nowSec();
        NSDictionary *telePreCC = queryDeviceTelemetry(mtlDev);
        BOOL ccOk = NO;
        if (accessibility) ccOk = controlCenter();
        else record(@"control-center", NO, @"Required scoped GUI permission is unavailable");
        NSMutableDictionary *ccCase = makeAcceptanceCase(env, @"desktop_control_center",
                                               ccOk ? @"pass" : @"fault", ccOk ? @"none" : @"control_center_failed",
                                               1, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                               wiredMemoryMiB() - wiredPreCC, @"Control Center panel open + 10s camera hold");
        applyTelemetryToCase(ccCase, telePreCC, queryDeviceTelemetry(mtlDev), nowSec() - tCC0);
        [allCases addObject:ccCase];

        double wiredPreSS = wiredMemoryMiB();
        double tSS0 = nowSec();
        NSDictionary *telePreSS = queryDeviceTelemetry(mtlDev);
        BOOL ssOk = openSystemSettings();
        NSMutableDictionary *ssCase = makeAcceptanceCase(env, @"desktop_system_settings",
                                               ssOk ? @"pass" : @"fault", ssOk ? @"none" : @"system_settings_failed",
                                               1, 8.333, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                               wiredMemoryMiB() - wiredPreSS, @"System Settings General pane open + 8s camera hold");
        applyTelemetryToCase(ssCase, telePreSS, queryDeviceTelemetry(mtlDev), nowSec() - tSS0);
        [allCases addObject:ssCase];

        // Checkpoint after Step 3 (Desktop drag + Control Center)
        writeJsonFile(@{
            @"schema": @"sheng-gpu-debug-report/v1",
            @"checkpoint": @"post_desktop",
            @"device": @"sheng", @"chip_id": @"0x43050a01",
            @"requested_backend": requestedBackend, @"effective_backend": effectiveBackend,
            @"driver_rev": driverRev, @"gpu_device_name": mtlName, @"display_mode": displayModeStr,
            @"elapsed_boot_sec": @(elapsedSinceBoot()),
            @"summaries": @{ @"api_boundary": boundarySummary ?: @{}, @"ycbcr_video": ycbcrSummary ?: @{} },
            @"cases": allCases,
        }, [kTestRoot stringByAppendingPathComponent:@"gpu-debug-report.json"]);

        // ---- Step 4A: Local HTML5 Browser GPU Matrix + Safari WebKit.GPU Recovery ----
        NSDictionary *browserMatrixSummary = runBrowserGpuMatrixAndRecoveryScenario(mtlDev, bootDir, env, allCases);

        // Checkpoint after Step 4A (Browser GPU Matrix + WebKit.GPU Recovery)
        writeJsonFile(@{
            @"schema": @"sheng-gpu-debug-report/v1",
            @"checkpoint": @"post_browser",
            @"device": @"sheng", @"chip_id": @"0x43050a01",
            @"requested_backend": requestedBackend, @"effective_backend": effectiveBackend,
            @"driver_rev": driverRev, @"gpu_device_name": mtlName, @"display_mode": displayModeStr,
            @"elapsed_boot_sec": @(elapsedSinceBoot()),
            @"summaries": @{
                @"api_boundary": boundarySummary ?: @{},
                @"ycbcr_video": ycbcrSummary ?: @{},
                @"browser_gpu_matrix": browserMatrixSummary[@"matrix"] ?: @{},
                @"safari_webkit_gpu_recovery": browserMatrixSummary[@"recovery"] ?: @{},
            },
            @"cases": allCases,
        }, [kTestRoot stringByAppendingPathComponent:@"gpu-debug-report.json"]);

        // ---- Step 4B: Browser Live 120 Hz Verification (https://testufo.com/) ----
        NSDictionary *ufoSummary = runTestUfoBrowserScenario(bootDir, env, allCases);

        // ---- Step 5: Final Telemetry & Structured Report Output ----
        pid_t wsPidEnd = findProcessPidByName(@"WindowServer");
        int wsCrashes = (wsPidStart > 0 && wsPidEnd > 0 && wsPidStart != wsPidEnd) ? 1 : (wsPidEnd <= 0 ? 1 : 0);
        double wiredEnd = wiredMemoryMiB();
        double wiredDeltaTotal = (wiredStart >= 0 && wiredEnd >= 0) ? (wiredEnd - wiredStart) : 0.0;

        char bootUuidBuf[128] = {0};
        size_t uuidLen = sizeof(bootUuidBuf) - 1;
        sysctlbyname("kern.bootsessionuuid", bootUuidBuf, &uuidLen, NULL, 0);

        NSMutableDictionary<NSString *, NSNumber *> *caseCounts = [NSMutableDictionary dictionaryWithDictionary:@{
            @"pass": @0, @"pixel_mismatch": @0, @"sync_mismatch": @0,
            @"missing": @0, @"unsupported": @0, @"not_tested": @0,
            @"fault": @0, @"hang": @0,
        }];
        for (NSDictionary *c in allCases) {
            NSString *r = [c[@"result"] isKindOfClass:[NSString class]] ? c[@"result"] : @"fault";
            NSNumber *cur = caseCounts[r] ?: @0;
            caseCounts[r] = @(cur.intValue + 1);
        }
        BOOL hasHardFailure = (failures > 0 || wsCrashes > 0 ||
                               caseCounts[@"pixel_mismatch"].intValue > 0 ||
                               caseCounts[@"sync_mismatch"].intValue > 0 ||
                               caseCounts[@"missing"].intValue > 0 ||
                               caseCounts[@"fault"].intValue > 0 ||
                               caseCounts[@"hang"].intValue > 0);
        NSString *overallResult = hasHardFailure ? @"fail"
            : (caseCounts[@"not_tested"].intValue > 0 ? @"pass_with_not_tested" : @"pass");

        double sessionTeleElapsed = nowSec() - sessionTeleStartSec;
        NSDictionary *sessionTeleEnd = queryDeviceTelemetry(mtlDev);
        NSDictionary *sessionTele = computeTelemetryMetrics(sessionTeleStart, sessionTeleEnd, sessionTeleElapsed);
        recordStatus(@"telemetry-final", @"INFO", formatTelemetryLine(sessionTele));

        unsigned failed = failures;
        NSDictionary *finalReport = @{
            @"schema": @"sheng-gpu-debug-report/v1",
            @"acceptance_matrix_ref": @"06_FINAL_ACCEPTANCE_MATRIX.md",
            @"device": @"sheng",
            @"chip_id": @"0x43050a01",
            @"boot_uuid": [NSString stringWithUTF8String:bootUuidBuf] ?: @"",
            @"boot_args": bootArgsString(),
            @"requested_backend": requestedBackend,
            @"effective_backend": effectiveBackend,
            @"driver_rev": driverRev,
            @"gpu_device_name": mtlName,
            @"gpu_build": gpuBuild ?: @{},
            @"turnip_dylib_present": @(turnipDylibOnDisk),
            @"turnip_dylib_loaded": @(turnipDylibLoaded),
            @"native_bundle_loaded": @(nativeBundleLoaded),
            @"linked_dylibs_clean": @(linkedDylibsClean),
            @"display_mode": displayModeStr,
            @"build_type": env.buildType,
            @"windowserver_pid_start": @(wsPidStart),
            @"windowserver_pid_end": @(wsPidEnd),
            @"windowserver_crashes": @(wsCrashes),
            @"wired_start_mb": @(wiredStart),
            @"wired_end_mb": @(wiredEnd),
            @"wired_delta_mb": @(wiredDeltaTotal),
            @"telemetry_supported": @(sessionTeleStart != nil || sessionTeleEnd != nil),
            @"gmem_hit_ratio": sessionTele ? sessionTele[@"gmem_hit_ratio"] : [NSNull null],
            @"ubwc_ratio": sessionTele ? sessionTele[@"ubwc_ratio"] : [NSNull null],
            @"cache_maint_mb_s": sessionTele ? sessionTele[@"cache_maint_mb_s"] : [NSNull null],
            @"gmem_passes": sessionTele ? sessionTele[@"gmem_passes"] : [NSNull null],
            @"gmem_fused_pass_count": sessionTele ? sessionTele[@"gmem_fused_pass_count"] : [NSNull null],
            @"sysmem_passes": sessionTele ? sessionTele[@"sysmem_passes"] : [NSNull null],
            @"bo_memory": sessionTele ? sessionTele[@"bo_memory"] : [NSNull null],
            @"telemetry": @{
                @"supported": @(sessionTeleStart != nil || sessionTeleEnd != nil),
                @"runner_session": sessionTele ?: @{},
                @"runner_before": sessionTeleStart ?: @{},
                @"runner_after": sessionTeleEnd ?: @{},
                @"api_boundary": boundarySummary[@"telemetry"] ?: @{},
                @"ycbcr_video": ycbcrSummary[@"telemetry"] ?: @{},
            },
            @"elapsed_boot_sec": @(elapsedSinceBoot()),
            @"failed_checks": @(failed),
            @"case_counts": caseCounts,
            @"overall_result": overallResult,
            @"summaries": @{
                @"api_boundary": boundarySummary ?: @{},
                @"ycbcr_video": ycbcrSummary ?: @{},
                @"browser_gpu_matrix": browserMatrixSummary[@"matrix"] ?: @{},
                @"safari_webkit_gpu_recovery": browserMatrixSummary[@"recovery"] ?: @{},
                @"testufo_browser": ufoSummary ?: @{},
            },
            @"cases": allCases,
        };

        writeJsonFile(finalReport, [bootDir stringByAppendingPathComponent:@"gpu-debug-report.json"]);
        writeJsonFile(finalReport, [kTestRoot stringByAppendingPathComponent:@"gpu-debug-report.json"]);
        writeJsonFile(finalReport, [kTestRoot stringByAppendingPathComponent:@"graphics-state.log"]);

        record(@"complete", failed == 0 && wsCrashes == 0,
               [NSString stringWithFormat:@"%u failed checks, wsCrashes=%d, wiredDelta=%.1fMiB",
                failed, wsCrashes, wiredDeltaTotal]);

        alarm(0);
        if (displayAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(displayAssertion);
        if (systemAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(systemAssertion);
        timeoutFD = STDERR_FILENO;
        mirrorFD = -1;
        if (diagMirror) fclose(diagMirror);
        fclose(reportFile);
        return (failed || wsCrashes) ? 1 : 0;
    }
}
