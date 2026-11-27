#!/bin/sh
set -eu
args=$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || :)
case " $args " in
  *" build-tag=gpu-debug "*) ;;
  *) exit 0 ;;
esac
case " $args " in
  *" m2v-dev=1 "*) exit 0 ;;
esac
/bin/mkdir -p /Users/Shared/unixnu-test /Users/Shared/unixnu-test/gpu-debug
/bin/chmod 1777 /Users/Shared/unixnu-test /Users/Shared/unixnu-test/gpu-debug
# Remove stale per-boot outputs so Aqua user (rinnrei) always owns fresh files and never serves prior-boot data.
/bin/rm -f /Users/Shared/unixnu-test/agent.log \
  /Users/Shared/unixnu-test/graphics-events.log \
  /Users/Shared/unixnu-test/graphics-state.log \
  /Users/Shared/unixnu-test/video-probe.log \
  /Users/Shared/unixnu-test/gpu-debug-report.json \
  /Users/Shared/unixnu-test/api-boundary-report.json \
  /Users/Shared/unixnu-test/ycbcr-probe.json \
  /Users/Shared/unixnu-test/browser-gpu-matrix.json \
  /Users/Shared/unixnu-test/webkit-gpu-recovery.json \
  /Users/Shared/unixnu-test/testufo-report.json
# Clear stale prior-boot GpuDebugRunner crash logs so ProblemReporter never surfaces historical pre-fix dialogs.
/bin/rm -f /Users/rinnrei/Library/Logs/DiagnosticReports/GpuDebugRunner*.ips /Users/rinnrei/Library/Logs/DiagnosticReports/Retired/GpuDebugRunner*.ips /Library/Logs/DiagnosticReports/GpuDebugRunner*.ips 2>/dev/null || :
# Clear stale Saved Application State snapshots so Aqua login renders fresh live windows (not prior-boot screenshots).
/bin/rm -rf   "/Users/rinnrei/Library/Saved Application State/com.apple.TextEdit.savedState"   "/Users/rinnrei/Library/Saved Application State/com.apple.Terminal.savedState"   "/Users/rinnrei/Library/Saved Application State/com.apple.Safari.savedState"   "/Users/rinnrei/Library/Saved Application State/com.apple.finder.savedState"   "/Users/rinnrei/Library/Saved Application State/com.apple.systempreferences.savedState"   "/Users/rinnrei/Library/Containers/com.apple.TextEdit/Data/Library/Saved Application State/com.apple.TextEdit.savedState"   "/Users/rinnrei/Library/Containers/com.apple.Safari/Data/Library/Saved Application State/com.apple.Safari.savedState" 2>/dev/null || :
exec >>/Users/Shared/unixnu-test/daemon.log 2>&1
/bin/date -u
/bin/echo "gpu-debug awake daemon boot=$(/usr/sbin/sysctl -n kern.bootsessionuuid 2>/dev/null || :)"
/bin/ls -ld /Users/Shared/unixnu-test /Users/Shared/unixnu-test/gpu-debug || :
# On native-v2 gpu-debug boots, purge any stale m2v/Turnip dylibs left on the persistent Data volume
# under /private/var/ngpu/addons/NativeAdrenoMetal.bundle (zzy-native-gpu-addon-mount only overwrites
# files in gpuaddon.bin and does not delete pre-existing files from older m2v boots).
case " $args " in
  *" gpu=m2v "*|*" gpu-backend=baseline-m2v "*) ;;
  *)
    ngpu_macos="/private/var/ngpu/addons/NativeAdrenoMetal.bundle/Contents/MacOS"
    if [ -d "$ngpu_macos" ]; then
      /bin/echo "ngpu MacOS before cleanup:"
      /bin/ls -la "$ngpu_macos" || :
      /bin/rm -f "$ngpu_macos"/libvulkan_freedreno.dylib "$ngpu_macos"/libvulkan*.dylib "$ngpu_macos"/libmetal2vulkan*.dylib 2>&1 || :
      /bin/echo "ngpu MacOS after cleanup:"
      /bin/ls -la "$ngpu_macos" || :
    fi
    lib_macos="/Library/GPUBundles/NativeAdrenoMetal.bundle/Contents/MacOS"
    if [ -d "$lib_macos" ]; then
      /bin/echo "Library GPUBundles MacOS:"
      /bin/ls -laO "$lib_macos" 2>&1 || :
    fi
    ;;
esac
/usr/bin/pmset -a displaysleep 0 sleep 0 || /bin/echo "pmset failed"
/usr/bin/defaults read /Library/Preferences/com.apple.loginwindow 2>&1 || :
locked=$(/usr/bin/defaults read /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked 2>/dev/null || :)
if [ "$locked" = "1" ] || [ "$locked" = "true" ]; then
  /usr/bin/defaults write /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked -bool false || :
  /bin/echo "cleared autoLoginUserScreenLocked"
fi
/usr/bin/pmset -g custom 2>&1 || :
# Reset HID idle timer (critical on warm reboots where CNTPCT_EL0 persists) then hold display/system awake.
/usr/bin/caffeinate -u -t 5 >/dev/null 2>&1 &
exec /usr/bin/caffeinate -d -i -s
