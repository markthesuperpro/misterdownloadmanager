#!/usr/bin/env bash
# The phone's screens in an Android emulator, each in light and dark, in English, German (a long
# language) and Arabic (right to left), each again at Android's font size 1.3 (and English at
# 2.0, the largest), then on a tablet's screen in light and dark: the pictures a change to the
# phone's layout is looked at with (.github/workflows/android.yml uploads them; compare them
# with the design's screens). Every screen is reached as a person reaches it, or through the
# debug build's test extra (`show:<window>`, the desktop's `/show`); nothing is drawn by hand.
#
#   tools/shots/android.sh <full debug apk> <out folder>
#
# SHOT_LANGS picks the languages (default `en de ar`), so emulators can share them
# (android.yml's shots job): English brings its font size 2.0, the tablet's screen and what
# TalkBack reads.
#
# Needs adb with one emulator, and the lab server (mdm-labserver's `labserver`) listening on the
# host's 127.0.0.1:8090 (the emulator's 10.0.2.2). The app's data is its own and is cleared
# before each language.
set -euo pipefail

APK=$1
OUT=$2
LANGS=${SHOT_LANGS:-en de ar}
for lang in $LANGS; do
  case "$lang" in en|de|ar) ;; *) echo "SHOT_LANGS: unknown language $lang (en, de, ar)" >&2; exit 2 ;; esac
done
mkdir -p "$OUT"

PKG=com.misterdownloadmanager.android.debug
ACTIVITY=com.misterdownloadmanager.android.MainActivity
TEST=com.misterdownloadmanager.android.TEST_DOWNLOAD
LAB=http://10.0.2.2:8090
# Bound ordinary adb calls and provide emulator diagnostics on a hang.
. "$(dirname "$0")/../android/device.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

# `$1` as one argument of a command `adb shell` hands the device's shell: in single quotes.
device_arg() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Bound individual adb calls so a stalled emulator operation cannot consume the job's
# entire 40-minute budget. This is GNU coreutils timeout on the GitHub Actions host.
adb_with_timeout() {
  local seconds=$1
  shift
  if timeout --foreground --signal=TERM --kill-after=5s "${seconds}s" "$ADB_BIN" "$@"; then
    return 0
  else
    local status=$?
    if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
      echo "FAIL: adb $* did not finish in ${seconds}s" >&2
      device_state "adb $*"
    fi
    return "$status"
  fi
}

talkback_mark() {
  printf 'TalkBack: %s\n' "$*" | tee -a "$OUT/talkback-progress.log"
}

fresh_mark() {
  if [ "${TALKBACK_STAGE:-0}" = 1 ]; then
    talkback_mark "fresh app setup: $*"
  fi
}

# The test extra: an address downloaded at once, or `show:<window>`.
send() { adb shell am start -n "$PKG/$ACTIVITY" --es "$TEST" "$(device_arg "$1")" > /dev/null; }
show() { send "show:$1"; sleep "${2:-3}"; }
back() { adb shell input keyevent KEYCODE_BACK; sleep 2; }
# A system dialog over the app (an emulator's "isn't responding") is closed first.
shot() {
  adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS > /dev/null 2>&1 || true
  sleep 1
  adb exec-out screencap -p > "$OUT/$1.png"
  echo "shot $1"
}
night() { adb shell cmd uimode night "$1" > /dev/null; sleep 4; }

# A link handed to MDM as a browser's Share hands it: the "Add a link" sheet opens for it.
share() {
  adb shell am start -n "$PKG/$ACTIVITY" -a android.intent.action.SEND -t text/plain \
    --es android.intent.extra.TEXT "$(device_arg "$1")" > /dev/null
  sleep 4
}

# Whether every activity belonging to the app has reported that its screen stopped.
screens_stopped() {
  local dump
  dump=$(adb_with_timeout 15 shell dumpsys activity -a activities) || return 1
  awk -v pkg="$PKG" '
    /^ *\* / { mine = /\* Hist / && index($0, " u0 " pkg "/") > 0; if (mine) { n++; stopped[n] = 0 } next }
    mine && /mAppStopped=true/ { stopped[n] = 1 }
    END { for (i = 1; i <= n; i++) if (!stopped[i]) exit 1; exit 0 }' <<< "$dump"
}

# The app with its data cleared, in language `$1` (the first start's setup already answered),
# started on an empty list.
fresh_in() {
  local lang=$1
  fresh_mark "returning to the home screen so the app's activity can stop"
  adb_with_timeout 30 shell am start -W -a android.intent.action.MAIN \
    -c android.intent.category.HOME > /dev/null
  if ! wait_for 30 screens_stopped; then
    adb_with_timeout 15 shell dumpsys activity -a activities \
      > "$OUT/$lang-activities-at-teardown.txt" 2>&1 || true
    fail "MDM's screen did not stop within 30 s after the home screen appeared ($lang; see $lang-activities-at-teardown.txt)"
  fi
  fresh_mark "force-stopping the app"
  adb_with_timeout 20 shell am force-stop "$PKG" || true
  fresh_mark "clearing app data"
  adb_with_timeout 30 shell pm clear "$PKG" > /dev/null
  # The last language's files, so these keep their names (and the emulator its room).
  fresh_mark "clearing the previous download folder"
  adb_with_timeout 20 shell rm -rf /sdcard/Download/MisterDownloadManager
  adb_with_timeout 20 shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS || true
  printf '{"next_id":1,"items":[],"settings":{"language":"%s","language_asked":true,"helpers_asked":true,"extension_never_ask":true,"show_progress":false,"cnl_on":true}}' "$lang" > "$OUT/.seed.json"
  fresh_mark "pushing seeded app state"
  adb_with_timeout 30 push "$OUT/.seed.json" /data/local/tmp/mdm-seed.json > /dev/null
  fresh_mark "installing seeded app state"
  adb_with_timeout 20 shell chmod 644 /data/local/tmp/mdm-seed.json
  adb_with_timeout 20 shell run-as "$PKG" mkdir -p files/mdm
  adb_with_timeout 20 shell run-as "$PKG" cp /data/local/tmp/mdm-seed.json files/mdm/downloads.json
  rm -f "$OUT/.seed.json"
  fresh_mark "starting the app and waiting for its first frame"
  adb_with_timeout 45 shell am start -W -n "$PKG/$ACTIVITY" > /dev/null
  sleep 12
  fresh_mark "app startup complete"
}
# The app fresh in language `$1`, and six downloads from the lab server: three finished, one
# paused, two running.
start_in() {
  fresh_in "$1"
  # Finished ones first (fast), then one to pause, then two that run through the pictures.
  send "$LAB/gen/34M/blender-5.0-linux-x64.tar.xz"
  send "$LAB/gen/6M/podcast-episode-142.mp3"
  send "$LAB/gen/3M/annual-report-2026.pdf"
  sleep 10
  send "$LAB/gen/700M/big-buck-bunny.mkv?rate=512K&max_conns=2"
  sleep 6
  send "$LAB/gen/1G/ubuntu-26.04-desktop-amd64.iso?rate=128K"
  send "$LAB/gen/1500M/sintel-4k.mp4?rate=192K"
  sleep 12
}

# Every screen in the mode the phone is in now, named `<lang>-<mode>-<screen>`.
screens() {
  local tag=$1
  show phone-tab:home 3
  shot "$tag-home"
  show phone-tab:downloads 4
  shot "$tag-main"
  share "$LAB/gen/352M/blender-5.0-linux-x64-copy.tar.xz"
  shot "$tag-addlink"
  back
  show progress 5
  shot "$tag-details"
  back
  show video-subs 5
  shot "$tag-video"
  back
  show phone-tab:browser 3
  shot "$tag-browser"
  show phone-tab:settings 3
  shot "$tag-settings"
  show phone-tab:downloads 2
}

# A download a browser hands MDM, its download app (#2173, docs/android.md): Add a link's sheet
# with the name the browser gave, in light and dark.
handed() {
  local lang=$1
  night no
  show phone-tab:downloads 2
  adb shell am start -n "$PKG/$ACTIVITY" -a android.intent.action.VIEW -d "$LAB/gen/48M/get" \
    --es com.android.extra.filename field-recordings-2026.zip > /dev/null
  sleep 5
  shot "$lang-light-handed"
  night yes
  shot "$lang-dark-handed"
  night no
  back
}

# Click'n'Load (docs/android-browser.md), in light and dark: its switch in Settings → Link
# grabber, the question about the site whose page sent links, and Link grabber with them. The page
# is opened once: a site brings MDM in front once a minute.
click_n_load() {
  local lang=$1 mode m clicknload_status

  # This screenshot flow belongs to the upstream Click'n'Load browser feature. The sync-preparation
  # PR itself is tested against fork main, whose labserver deliberately doesn't have this page yet.
  # The upstream integration PR will bring the page and Android implementation together; run the
  # browser interaction test there instead of mistaking an absent fixture for a browser failure.
  clicknload_status="$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --max-time 5 http://127.0.0.1:8090/clicknload || true)"
  if [ "$clicknload_status" != 200 ]; then
    echo "::warning::Click'n'Load browser screenshots skipped: labserver /clicknload returned HTTP $clicknload_status ($lang)."
    return 0
  fi

  for mode in yes no; do
    night "$mode"
    [ "$mode" = yes ] && m=dark || m=light
    show phone-settings:grabber 3
    shot "$lang-$m-clicknload-settings"
  done
  show phone-tab:downloads 2
  # Open it as a real web link, through MainActivity's ordinary ACTION_VIEW handler.
  # This is the same path Android uses when another app opens an HTTP link in MDM.
  adb shell am start -W -n "$PKG/$ACTIVITY" \
    -a android.intent.action.VIEW -d "$LAB/clicknload" \
    > "$OUT/$lang-clicknload-launch.txt" 2>&1 \
    || fail "could not launch the Click'n'Load test page ($lang; see $lang-clicknload-launch.txt)"

  wait_for 60 view_there "Click'n'Load, fetch" || {
    adb shell dumpsys activity activities > "$OUT/$lang-clicknload-activities.txt" 2>&1 || true
    adb shell dumpsys window windows > "$OUT/$lang-clicknload-windows.txt" 2>&1 || true
    adb logcat -d -s mdm mdm-browser chromium AndroidRuntime ActivityTaskManager \
      > "$OUT/$lang-clicknload-logcat.txt" 2>&1 || true
    adb shell uiautomator dump /sdcard/mdm-clicknload.xml \
      > "$OUT/$lang-clicknload-ui-dump.log" 2>&1 || true
    adb shell cat /sdcard/mdm-clicknload.xml \
      > "$OUT/$lang-clicknload-ui.xml" 2>&1 || true
    adb exec-out screencap -p > "$OUT/$lang-clicknload-failed.png" 2>/dev/null || true
    fail "the browser did not render the Click'n'Load test page ($lang; see $lang-clicknload-*)"
  }
  tap_view "Click'n'Load"
  sleep 5
  shot "$lang-light-clicknload-asks"
  night yes
  shot "$lang-dark-clicknload-asks"
  # The main button is at the reading's end: on the left in Arabic.
  if [ "$lang" = ar ]; then tap_sheet_main rtl; else tap_sheet_main; fi
  sleep 4
  shot "$lang-dark-clicknload-list"
  night no
  shot "$lang-light-clicknload-list"
  back
  show phone-tab:downloads 2
}

adb install -r "$APK" > /dev/null
adb shell settings put system accelerometer_rotation 0
adb shell settings put system user_rotation 0
adb shell settings put system font_scale 1.0
adb shell wm size > "$OUT/screen.txt"
adb shell wm density >> "$OUT/screen.txt"

for lang in $LANGS; do
  echo "== $lang"
  start_in "$lang"
  # The download at 512K paused, as its own Pause does (it ran first: its bar is partly there).
  show pause:big-buck-bunny.mkv 2
  for mode in no yes; do
    night "$mode"
    [ "$mode" = yes ] && m=dark || m=light
    screens "$lang-$m"
  done
  # Android's font size (Settings → Display → Font size) at 1.3, and in English at its largest,
  # 2.0: text grows, so rows, bars and sheets must make room, nothing overlapping or cut
  # (`<lang>-<mode>-font130-<screen>`, `en-<mode>-font200-<screen>`).
  for scale in 1.3 2.0; do
    [ "$scale" = 2.0 ] && [ "$lang" != en ] && continue
    adb shell settings put system font_scale "$scale"
    sleep 3
    [ "$scale" = 1.3 ] && f=font130 || f=font200
    for mode in no yes; do
      night "$mode"
      [ "$mode" = yes ] && m=dark || m=light
      screens "$lang-$m-$f"
    done
  done
  adb shell settings put system font_scale 1.0
  sleep 3
  night no
  handed "$lang"
  click_n_load "$lang"
  if [ "$lang" = en ]; then
    echo "== en, a tablet's screen (800 x 1280 dp)"
    adb shell wm size 1600x2560
    adb shell wm density 320
    sleep 6
    for mode in no yes; do
      night "$mode"
      [ "$mode" = yes ] && m=dark || m=light
      show phone-tab:home 3
      shot "tablet-$m-home"
      show phone-tab:downloads 3
      shot "tablet-$m-main"
      share "$LAB/gen/352M/blender-5.0-linux-x64-copy.tar.xz"
      shot "tablet-$m-addlink"
      back
    done
    night no
    adb shell wm size reset
    adb shell wm density reset
    sleep 4
  fi
  adb shell run-as "$PKG" cat files/mdm/logs/mdm.log > "$OUT/$lang-app.log" 2> /dev/null || true
done
# What TalkBack reads (#2492): the app fresh on its empty Downloads screen and on Settings, with
# TalkBack on, their accessibility trees as uiautomator reads them (the tree TalkBack reads),
# kept as `talkback-<screen>.xml`, Settings after a trip to the home screen and back. The
# navigation bar's five tabs and the Add link button must be named there: the app's screen once
# read as one unlabelled view. On an empty list nothing moves, so the tree settles for
# uiautomator. Skipped (said so) where the image has no TalkBack.
TALKBACK=com.google.android.marvin.talkback
talkback_disable() {
  adb_with_timeout 15 shell settings delete secure enabled_accessibility_services > /dev/null 2>&1 || true
  adb_with_timeout 15 shell settings put secure accessibility_enabled 0 > /dev/null 2>&1 || true
}

talkback_fail() {
  local reason=$1 status=${2:-1}
  talkback_mark "FAILED: $reason (exit status $status)"
  # Capture diagnostics before disabling the service; keep every command bounded too.
  adb_with_timeout 15 logcat -b all -d > "$OUT/talkback-failed-logcat.txt" 2>&1 || true
  adb_with_timeout 15 shell dumpsys accessibility > "$OUT/talkback-failed-accessibility.txt" 2>&1 || true
  adb_with_timeout 15 shell dumpsys activity activities > "$OUT/talkback-failed-activities.txt" 2>&1 || true
  adb_with_timeout 15 exec-out screencap -p > "$OUT/talkback-failed-screen.png" 2>/dev/null || true
  talkback_disable
  echo "::error::TalkBack accessibility check failed: $reason (exit status $status)" >&2
  exit 1
}

talkback_open() {
  local screen=$1 status
  talkback_mark "opening the $screen screen"
  if adb_with_timeout 20 shell am start -n "$PKG/$ACTIVITY" --es "$TEST" \
      "$(device_arg "show:phone-tab:$screen")" > /dev/null; then
    sleep 4
  else
    status=$?
    talkback_fail "could not open the $screen screen" "$status"
  fi
}

talkback_dump() {
  local screen=$1 status
  talkback_mark "dumping the $screen accessibility tree (45-second limit)"
  if adb_with_timeout 45 shell uiautomator dump /sdcard/mdm-a11y.xml \
      > "$OUT/talkback-$screen-dump.log" 2>&1; then
    :
  else
    status=$?
    talkback_fail "UIAutomator dump timed out or failed for $screen" "$status"
  fi

  if adb_with_timeout 15 shell cat /sdcard/mdm-a11y.xml > "$OUT/talkback-$screen.xml"; then
    :
  else
    status=$?
    talkback_fail "could not retrieve the $screen accessibility tree" "$status"
  fi
  [ -s "$OUT/talkback-$screen.xml" ] \
    || talkback_fail "the $screen accessibility tree was empty" 1
  if adb_with_timeout 15 shell rm /sdcard/mdm-a11y.xml; then
    :
  else
    status=$?
    talkback_fail "could not remove the temporary $screen accessibility tree" "$status"
  fi
}

talkback() {
  talkback_mark "checking whether this emulator image includes TalkBack"
  if adb_with_timeout 15 shell pm list packages "$TALKBACK" \
      > "$OUT/talkback-packages.txt" 2>&1; then
    :
  else
    local status=$?
    talkback_fail "could not query installed packages" "$status"
  fi
  if ! grep -qF "package:$TALKBACK" "$OUT/talkback-packages.txt"; then
    talkback_mark "TalkBack is not installed; accessibility check skipped"
    echo "::warning::this emulator image has no TalkBack: the screen reader check was skipped"
    return 0
  fi

  : > "$OUT/talkback-progress.log"
  TALKBACK_STAGE=1
  talkback_mark "resetting the app to a fresh English install"
  # Inherit the error trap into fresh_in so a timed-out setup command also saves logcat/state.
  set -E
  trap 'status=$?; trap - ERR; talkback_fail "fresh app setup failed at line $LINENO" "$status"' ERR
  fresh_in en
  trap - ERR
  set +E
  talkback_mark "fresh app setup completed"

  # TalkBack's own first-start question (its notifications) answered, so it covers nothing.
  talkback_mark "granting TalkBack notification permission"
  adb_with_timeout 20 shell pm grant "$TALKBACK" android.permission.POST_NOTIFICATIONS || true
  talkback_mark "enabling the TalkBack accessibility service"
  if adb_with_timeout 20 shell settings put secure enabled_accessibility_services \
      "$TALKBACK/$TALKBACK.TalkBackService"; then
    :
  else
    local status=$?
    talkback_fail "could not enable the TalkBack service" "$status"
  fi
  if adb_with_timeout 20 shell settings put secure accessibility_enabled 1; then
    :
  else
    local status=$?
    talkback_fail "could not enable Android accessibility" "$status"
  fi
  talkback_mark "accessibility enabled; allowing the service to initialize"
  sleep 8

  local missing="" pid now name status
  if adb_with_timeout 15 shell pidof "$PKG" > "$OUT/talkback-app-pid.txt"; then
    pid=$(tr -d '\r\n' < "$OUT/talkback-app-pid.txt")
  else
    status=$?
    talkback_fail "could not read the app process ID" "$status"
  fi
  [ -n "$pid" ] || talkback_fail "the app process is not running after TalkBack initialization" 1

  # Settings is read after the app has been behind the home screen and back: its window is made
  # again then, with a new AccessKit adapter (which once crashed the app, and could have left it
  # unreadable).
  for screen in downloads settings; do
    if [ "$screen" = settings ]; then
      talkback_mark "sending the app to the home screen"
      if adb_with_timeout 20 shell input keyevent KEYCODE_HOME; then
        :
      else
        status=$?
        talkback_fail "could not send the app to the home screen" "$status"
      fi
      sleep 3
      talkback_mark "bringing the app back from the home screen"
      if adb_with_timeout 30 shell am start -n "$PKG/$ACTIVITY" > /dev/null; then
        :
      else
        status=$?
        talkback_fail "could not relaunch the app from the home screen" "$status"
      fi
      sleep 4
      if adb_with_timeout 15 shell pidof "$PKG" > "$OUT/talkback-app-pid-after-home.txt"; then
        now=$(tr -d '\r\n' < "$OUT/talkback-app-pid-after-home.txt")
      else
        status=$?
        talkback_fail "could not read the app process ID after relaunch" "$status"
      fi
      [ "$now" = "$pid" ] || missing="$missing (the app ended or restarted when it came back from the home screen)"
    fi

    talkback_open "$screen"
    talkback_dump "$screen"
    talkback_mark "capturing the $screen screenshot"
    adb_with_timeout 15 shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS \
      > /dev/null 2>&1 || true
    sleep 1
    if adb_with_timeout 20 exec-out screencap -p > "$OUT/talkback-$screen.png"; then
      :
    else
      status=$?
      talkback_fail "could not capture the $screen screenshot" "$status"
    fi
    echo "shot talkback-$screen"
    # Assert all five bottom-navigation destinations and the Add link button exposed to TalkBack.
    for name in Home Downloads Browser Queues Settings "Add link"; do
      [ "$screen" = settings ] && [ "$name" = "Add link" ] && continue
      grep -qE "(text|content-desc)=\"${name}\"" "$OUT/talkback-$screen.xml" \
        || missing="$missing $screen:'$name'"
    done
  done

  talkback_mark "disabling TalkBack after the accessibility checks"
  talkback_disable
  TALKBACK_STAGE=0
  if [ -n "$missing" ]; then
    talkback_mark "accessibility labels missing:$missing"
    echo "TalkBack can't read the app: no node named$missing (see talkback-*.xml)" >&2
    exit 1
  fi
  talkback_mark "Downloads and Settings accessibility trees passed"
  echo "TalkBack reads the Downloads and Settings screens"
}
# In the emulator that takes English (it reads the app in English).
case " $LANGS " in *" en "*) talkback ;; esac

adb logcat -d > "$OUT/shots-logcat.txt" || true
adb uninstall "$PKG" > /dev/null || true
ls "$OUT"
