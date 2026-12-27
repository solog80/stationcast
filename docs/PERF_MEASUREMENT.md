# Perf Measurement Runbook (before any Rust/FFI port)

Goal: measure where CPU/heat/memory actually go on real devices so we know
whether porting a subsystem (SRTLA bonding, DSP/histogram) to Rust would buy
anything. Do this first; only port what the numbers justify.

## What is instrumented now

Both engines (Android `PerfMonitor.kt`, iOS `PerfMonitor.swift`) print one
`[Perf]` line every 5 s while the engine is initialized (preview through live)
and log:

```
[Perf] streaming=true cpu=42.3% rss=210.4MB peak=318.0MB
  hist=6.2ms@4.0Hz audioProbe=11.4ms@20.0Hz
  srtla={links=2,in=512.0pkt/s,sends=1024.0/s,out=5.6Mbps,sel=0.004ms,hk=0.3ms}
  threads=[SrtlaLocal=8.1%,1.ui=6.4%,SrtlaLink-wifi=4.2%,...]
```

Field meanings:
- `cpu` — whole-process CPU % (100 = one full core; >100 = multi-thread).
- `rss` / `peak` (Android `VmHWM`, iOS `phys_footprint` + resident) — memory.
- `hist` — wall time of one luminance histogram tick + delivery rate. Android
  includes `PixelCopy` wait (callback runs on the main looper), so check
  `threads` for which thread actually pays it. On iOS it is the `vImage` call.
- `audioProbe` (Android) — wall time of one `AudioRecord.read` + RMS pass at
  ~20–30 Hz. Most of this is blocking wait, not CPU; its real cost is the second
  microphone capture (power), which is not visible in CPU% — see battery/audio
  check below. On iOS `audioLevel` is the in-pipeline mixer RMS computation.
- `srtla` — cumulative counters in `SrtlaBondingProxy` converted to rates:
  `in` app-side SRT packets/s entering the proxy, `sends` per-link UDP sends/s
  (equals `in` × redundancy copies for data packets), `out` Mbps across all
  links, `sel` average time inside `selectLinksLocked` per packet, `hk` average
  time of the 4 Hz housekeeping pass. `links` = active links.
- `threads` — top threads by CPU % over the 5 s window. Names map to subsystems:
  - SRTLA: `SrtlaLocal`, `SrtlaLink-wifi`, `SrtlaLink-cellular`, `SrtlaHousekeeping`
  - Flutter UI: `1.ui`, `1.raster`, `1.io`
  - Camera/encoder: `CCodec_*`, `c2.android.*`, `CodecLooper`, `MediaCodec_*`
  - Return feed: `ExoPlayer:*`
  - Coroutine pool: `DefaultDispatcher-worker-*` (audio probe, stats, WHEP)
  - iOS: `com.apple.avfoundation.*`, `com.apple.coreaudio.*`, `AURemoteIO`,
    `com.apple.VideoToolbox`, `DartWorker`, `io.flutter.*`, `tv.stationcast.srtla`
- On iOS the equivalent line also includes `audioLevel=`.

Overhead of this instrumentation: one `/proc` scan per 5 s, ~2 atomic adds per
packet, two `nanoTime` calls per `selectLinksLocked` (~50 ns). If in doubt,
compare `cpu` with `top -H` (Android script captures both).

## Android capture

1. Build/run the app on a real device: `flutter run -d <android-device>`.
2. Run the capture helper while you exercise the workload:
   ```bash
   tools/perf/capture_android_perf.sh 120
   ```
   It writes `perf.log` (`[Perf]` lines), `top_threads.txt`, `thermalservice_*`,
   `meminfo.txt`, `cpuinfo.txt`, `audio_flinger.txt` into a timestamped dir.
3. For a deeper trace (optional):
   ```bash
   adb shell simpleperf stat -p $(adb shell pidof -s tv.stationcast.station_cast) --duration 60
   adb shell dumpsys thermalservice
   adb shell dumpsys batterystats --charged tv.stationcast.station_cast | head -80
   ```
   Perfetto: record a 60 s system trace from `chrome://tracing` or `perfetto`
   and inspect `Srtla*`, `MediaCodec*`, `ExoPlayer*` thread slices.
4. Check whether two capture streams are active:
   ```bash
   adb shell dumpsys media.audio_flinger | grep -iE "record|Active|Client"
   ```
   During live streaming with the meter running, expect the encoder's mic
   capture **plus** the `audioProbe` `AudioRecord` track.

## iOS capture

1. Run with console attached so `[Perf]` prints: `flutter run -d <ios-device>`
   (or `xcrun devicectl device process launch --console --device <udid> <bundle>`).
2. Time Profiler / Energy / Allocations (device must be visible to Xcode; wireless
   works with Developer Mode on recent Xcode):
   ```bash
   xcrun xctrace list devices
   xcrun xctrace list templates
   xcrun xctrace record --template 'Time Profiler' \
     --attach 'Runner' --time-limit 120s --output ios-time-profile.trace
   xcrun xctrace record --template 'Allocations' \
     --attach 'Runner' --time-limit 120s --output ios-alloc.trace
   xcrun xctrace record --template 'Energy Log' \
     --attach 'Runner' --time-limit 120s --output ios-energy.trace
   ```
   Open traces with `open ios-time-profile.trace`.

## A/B workload protocol

Use the same device, same network, same resolution/bitrate, screen on (dimmed is
fine), and let the device cool to < 35 °C between runs. Record 120 s per case,
and keep a 60 s warm-up before the measurement window.

1. **Preview only** (idle baseline): app open on broadcast screen, not live.
2. **Live direct SRT** (bonding off): camera + mic + encoder + SRT.
3. **Live bonded SRT, redundancy 1** (Wi-Fi + cellular, both links present).
4. **Live bonded SRT, redundancy 2 or 3** (to stress the proxy scheduler).
5. **Histogram on** for 60 s, then **off** for 60 s, during the same live run
   (toggle the overlay; `hist@Hz` drops to 0 when hidden).
6. **Return-feed PiP open** vs closed, during the same live run.

For each case record: `cpu`, `rss`/`peak`, top threads, `srtla` metrics,
`hist`, `audioProbe`/`audioLevel`, battery temperature / thermal state
(Android `[ThermalDiag]` + `thermalservice`, iOS `thermalState`), and battery
drain % over the window.

## How to decide whether Rust is worth it

- **SRTLA**: compute SRTLA CPU share = sum of `Srtla*` threads (Android) or the
  `tv.stationcast.srtla` queue/threads (iOS) ÷ process CPU. Also check
  `sel` ms × sends/s as a sanity check, and look at GC/heap activity on Android
  (`HeapTaskDaemon`, RSS growth). Rules of thumb:
  - SRTLA threads < ~3–5% of process CPU and `sel` < ~0.05 ms/packet
    → a Rust rewrite will not measurably reduce heat. Keep Kotlin/Swift and
    spend effort on structural fixes (audio probe, histogram).
  - SRTLA threads ≥ ~10% of process CPU, or `sel`/allocation churn spikes with
    redundancy copies / high bitrate → Rust core is justified.
- **Audio meter**: if `audioProbe` shows a second active capture track and/or
  the `audioProbe` thread is a noticeable share, the win is removing the second
  `AudioRecord` (derive levels from the existing encoder audio path), not
  rewriting the RMS loop in Rust. Use battery stats / A/B power to confirm.
- **Histogram**: multiply `hist` ms × Hz. If it is a large single-thread share
  (especially Android `PixelCopy`), fix the source (read the Y plane / reuse a
  bitmap / lower rate) before considering Rust; iOS `vImage` should already be
  sub-millisecond.
- **Memory**: `rss`/`peak` + Allocations/meminfo show whether per-packet
  allocations in SRTLA (Kotlin `ByteArray`/`HashMap`, Swift `[UInt8]` copies)
  are material. If memory is stable and GC threads are quiet, Rust's allocation
  benefit is small.

Record the measured baseline here before starting any port, then re-run the
same protocol after to prove the delta.

## Measured results (Samsung SM-F966U, Android 17, Flutter 3.44, release build)

Same setup each run: fresh process, bonded 720p SRT (~2.6 Mbps), return feed playing,
screen on. Approximate stable values after warm-up:

| Configuration | CPU | RSS over 2 min | Key threads |
|---|---|---|---|
| Baseline (classic Hybrid Composition platform views, Flutter meter) | ~110–125% | ~220–242 MB, flat | main/UI ~27–30%, `HeapTaskDaemon` (MarkCompact GC) ~25–28%, `RenderThread` ~16–18%, `SrtlaLocal` ~4.8% |
| + Dart audio meter 30 Hz repaint-only | — | — | main ~23–35%, GC ~18–25%, RenderThread ~9–13% |
| + HCPP (manifest `io.flutter.embedding.android.EnableHcpp=true`) | ~72–84% | climbs 285 → 345–371 MB | GC gone, RenderThread ~4%, `1.raster` ~12%; **RSS grows ~0.5–0.8 MB/s while Flutter repaints** |
| HCPP, meter paused | ~53–63% | stable ~264–293 MB | — |
| HCPP, meter cached painter | ~77–84% | still grows (not painter allocs) | — |
| **HCPP + native Android audio meter (Dart-shared ballistics)** | **~60–69%** | **stable ~254–285 MB, peak ~294 MB** | `SrtlaLocal` ~5.4%, main ~6.4%, RenderThread ~3.8% |
| HCPP off A/B (classic HC) | ~102–105% | flat ~230–247 MB | GC ~15%, RenderThread ~9%; GL mtrack grows in both modes (accounting only) |

Conclusions:
- HCPP removes the continuous ART `MarkCompact` GC and most HWUI `RenderThread` work,
  saving ~30–40% CPU. Its per-frame GPU/RSS growth only occurs when Flutter itself
  repaints continuously; keeping live UI repaint-free (native Android meter, 1 Hz
  stats/timer widgets) keeps RSS/GPU bounded.
- SRTLA is tiny in release (~5% CPU, `sel` ~0.0–0.1 ms/pkt). It is not the heat
  cause; Rust is not needed for SRTLA/DSP. The proxy hot path now reuses
  `DatagramPacket`/receive buffers and rate-limits primary-link logs (2 s).
- Return-feed ExoPlayer is no longer recreated on buffering→playing (keyed player
  child kept in the same Stack shape).
- Remaining low-risk opportunities: derive the Android audio-level meter from the
  encoder audio pipeline instead of the second `AudioRecord` probe (power, not CPU);
  further trimming of SRTLA scheduling allocations.
