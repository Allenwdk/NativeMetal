#!/bin/sh
set -eu
export LC_ALL=C
base='/Library/Application Support/PersonalPatches/macOS-user-policy'
state=/private/var/db/personal-macos-user-policy
policy=/private/var/db/SystemPolicyConfiguration/SystemPolicy-prefs.plist
test "$(/usr/bin/id -u)" = 0
/usr/bin/install -d -o root -g wheel -m 700 "$state"
exec >>"$state/apply.log" 2>&1
/bin/date -u
if [ -e "$base/disabled" ]; then exit 0; fi
if [ ! -e "$state/saved" ]; then
    if [ -e "$policy" ]; then
        /bin/cp -p "$policy" "$state/SystemPolicy-prefs.before.plist"
    else
        /usr/bin/touch "$state/policy-was-absent"
    fi
    /usr/bin/touch "$state/saved"
fi
/bin/mkdir -p "$(/usr/bin/dirname "$policy")"
temporary=$(/usr/bin/mktemp "${policy}.XXXXXX")
trap '/bin/rm -f "$temporary"' EXIT HUP INT TERM
if [ -e "$policy" ]; then
    /bin/cp "$policy" "$temporary"
else
    /bin/cp "$base/SystemPolicy-prefs.plist" "$temporary"
fi
/usr/libexec/PlistBuddy -c 'Delete :enabled' "$temporary" 2>/dev/null || :
/usr/libexec/PlistBuddy -c 'Add :enabled string no' "$temporary"
/usr/sbin/chown root:wheel "$temporary"
/bin/chmod 644 "$temporary"
/bin/mv -f "$temporary" "$policy"
/usr/bin/notifyutil -p com.apple.security.assessment.masterswitch
/usr/sbin/spctl --status
