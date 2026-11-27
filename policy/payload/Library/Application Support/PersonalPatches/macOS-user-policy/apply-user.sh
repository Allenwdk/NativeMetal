#!/bin/sh
set -eu
state="$HOME/Library/Application Support/PersonalPatches/macOS-user-policy"
/bin/mkdir -p "$state"
exec >>"$state/apply.log" 2>&1
/bin/date -u
if [ -e '/Library/Application Support/PersonalPatches/macOS-user-policy/disabled' ]; then exit 0; fi
for domain in com.apple.LaunchServices com.apple.frameworks.diskimages; do
    if [ ! -e "$state/$domain.saved" ]; then
        if /usr/bin/defaults export "$domain" "$state/$domain.before.plist"; then
            /bin/chmod 600 "$state/$domain.before.plist"
        else
            /usr/bin/touch "$state/$domain.was-absent"
        fi
        /usr/bin/touch "$state/$domain.saved"
    fi
done
/usr/bin/defaults write com.apple.LaunchServices LSQuarantine -bool false
/usr/bin/defaults write com.apple.frameworks.diskimages skip-verify -bool true
/usr/bin/defaults write com.apple.frameworks.diskimages skip-verify-locked -bool true
/usr/bin/defaults write com.apple.frameworks.diskimages skip-verify-remote -bool true
/usr/bin/defaults read com.apple.frameworks.diskimages
