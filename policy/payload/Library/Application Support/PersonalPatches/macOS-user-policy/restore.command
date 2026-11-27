#!/bin/sh
set -eu
if [ "$(/usr/bin/id -u)" != 0 ]; then exec /usr/bin/sudo /bin/sh "$0"; fi
state=/private/var/db/personal-macos-user-policy
policy=/private/var/db/SystemPolicyConfiguration/SystemPolicy-prefs.plist
/bin/mkdir -p "$state"
/usr/bin/touch '/Library/Application Support/PersonalPatches/macOS-user-policy/disabled'
if [ -e "$state/SystemPolicy-prefs.before.plist" ]; then
    /bin/cp -p "$state/SystemPolicy-prefs.before.plist" "$policy"
elif [ -e "$state/policy-was-absent" ]; then
    /bin/rm -f "$policy"
fi
/usr/bin/notifyutil -p com.apple.security.assessment.masterswitch
user=$(/usr/bin/stat -f '%Su' /dev/console)
if [ "$user" != root ] && [ "$user" != loginwindow ]; then
    /usr/bin/sudo -H -u "$user" /bin/sh -c '
        state="$HOME/Library/Application Support/PersonalPatches/macOS-user-policy"
        for entry in com.apple.LaunchServices:LSQuarantine com.apple.frameworks.diskimages:skip-verify com.apple.frameworks.diskimages:skip-verify-locked com.apple.frameworks.diskimages:skip-verify-remote; do
            domain=${entry%:*}
            key=${entry#*:}
            if [ ! -e "$state/$domain.saved" ]; then continue; fi
            if value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$state/$domain.before.plist" 2>/dev/null); then
                case "$value" in
                    true|false) /usr/bin/defaults write "$domain" "$key" -bool "$value" ;;
                    *) /usr/bin/defaults write "$domain" "$key" -string "$value" ;;
                esac
            else
                /usr/bin/defaults delete "$domain" "$key" 2>/dev/null || :
            fi
        done'
fi
/usr/sbin/spctl --status
