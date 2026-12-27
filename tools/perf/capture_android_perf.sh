#!/usr/bin/env bash
# Capture a StationCast perf window from a connected Android device.
#
# Usage:
#   tools/perf/capture_android_perf.sh [seconds] [output_dir] [package]
#
# Defaults: 90 s, ./perf-capture-<timestamp>, tv.stationcast.station_cast
#
# While you exercise the app (preview -> GO LIVE -> toggle features), this
# records:
#   - the app's own [Perf] 5 s lines (CPU, per-thread CPU, RSS, subsystem cost)
#   - periodic `top -H` thread snapshots (independent cross-check)
#   - thermal service state at start/end
#   - meminfo / cpuinfo / audio_flinger at the end
set -euo pipefail

DURATION="${1:-90}"
OUT="${2:-perf-capture-$(date +%Y%m%d-%H%M%S)}"
PKG="${3:-tv.stationcast.station_cast}"

mkdir -p "$OUT"
echo "Capturing ${DURATION}s for ${PKG} into ${OUT}"

PID="$(adb shell pidof -s "$PKG" 2>/dev/null | tr -d '\r' || true)"
if [ -z "$PID" ]; then
  echo "ERROR: ${PKG} is not running. Start the app (e.g. 'flutter run') first." >&2
  exit 1
fi
echo "App pid: ${PID}"

adb logcat -c || true
adb shell dumpsys thermalservice > "$OUT/thermalservice_start.txt" 2>&1 || true

# App's own [Perf] lines (written by PerfMonitor.kt every 5 s).
adb logcat -v time -s Perf:V > "$OUT/perf.log" 2>&1 &
LOGCAT_PID=$!

# Independent per-thread snapshot every 5 s.
(
  for _ in $(seq 1 $(( (DURATION + 4) / 5 ))); do
    date "+=== %Y-%m-%d %H:%M:%S ==="
    adb shell top -H -b -n 1 -p "$PID" 2>/dev/null || true
    sleep 5
  done
) > "$OUT/top_threads.txt" 2>&1 &
TOP_PID=$!

sleep "$DURATION"

kill "$LOGCAT_PID" "$TOP_PID" 2>/dev/null || true
wait "$LOGCAT_PID" "$TOP_PID" 2>/dev/null || true

adb shell dumpsys thermalservice > "$OUT/thermalservice_end.txt" 2>&1 || true
adb shell dumpsys meminfo "$PKG" > "$OUT/meminfo.txt" 2>&1 || true
adb shell dumpsys cpuinfo > "$OUT/cpuinfo.txt" 2>&1 || true
adb shell dumpsys media.audio_flinger > "$OUT/audio_flinger.txt" 2>&1 || true

echo "Done. Files:"
ls -1 "$OUT"
echo
echo "Quick summary of [Perf] lines:"
grep -E "cpu=|streaming=" "$OUT/perf.log" | tail -n 20 || true
