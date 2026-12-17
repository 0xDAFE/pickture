---
name: smb-performance
description: Benchmark Pickture's SMB discovery, thumbnails, previews, XMP edits and cache reuse under latency or bandwidth limits. Use for slow-share investigations, before/after performance comparisons and iPad mini cache or memory regressions.
---

# Pickture SMB performance

Run from the repository root on macOS with Xcode selected, Python 3.9+, FFmpeg with libx264 and ExifTool. The standalone Swift harness compiles the checkout's production pipeline with optimization and Swift 6 isolation settings. It measures pipeline calls. Use the app separately for UI responsiveness and end-to-end sync.

## Measure a share

Use a disposable local Podman share. See [server setup](server/setup.md) for prerequisites and first use. Keep the Podman machine at its default size. Check existing scratch copies and run one job at a time to keep total test media under **2,000,000,000 bytes**. Each run generates about 422 MB locally, streams one copy to Samba and reuses it across trials. No media belongs in Git.

```sh
bench=.agents/skills/smb-performance/scripts/benchmark.py
python3 "$bench"                                      # Loopback smoke test
python3 "$bench" --profiles loopback 500ms 800ms 1mbit mixed revisit --trials 3
```

| Profile | Added round-trip time | Cap per direction | Purpose |
| --- | ---: | ---: | --- |
| loopback | 0 | None | Control with the same relay and SMB stack |
| 500ms, 800ms | 500 or 800 ms | None | Serial metadata or file operations |
| 1mbit | 0 | 1,000,000 bit/s | Read amplification |
| mixed | 650 ms | 1,000,000 bit/s | Combined pressure |
| revisit | 500 ms | 1,000,000 bit/s | Persisted preview to grid after remount |

The loopback relay starts shaping **after mount**, before profile detection. It delays each direction by half the RTT and shares each directional byte budget across connections. Authentication, mount and teardown are outside the measurements. This approximates application-level delay and throughput. It does not simulate packet loss, congestion control or radio behavior.

- Each browse trial starts a process, a mount and an empty app cache. Server and OS caches may remain warm. Keep Finder and other share clients away from the mount.
- Expect 16 synthetic Bayer DNGs, 24 JPEGs, eight H.264 videos and six XMP sidecars. Four RAW/JPEG pairs yield 44 items. DNG SubIFDs alternate inside and beyond the initial 128 KiB. The embedded 1920 px JPEG starts at 512 KiB. These fixtures cover selected layouts only.
- Check profile detection, immediate discovery, cached XMP resolution, one thumbnail per media type, a concurrent six-item burst, its warm repeat, RAW preview and XMP read. The harness resets a test rating to three before each browse. Compare the four-star edit and identical repeat separately.
- For `revisit`, seed only the RAW preview, flush, unmount, then reopen the same path and cache in a new process. Inspect `returnGrid` for a 360 px thumbnail and unexpected SMB reads. Separate this stage from rediscovery.

## Check iPad mini

On Apple silicon, select an available iPad mini simulator by UDID. This pass also works without Podman.

```sh
xcrun simctl list devices available
python3 .agents/skills/smb-performance/scripts/benchmark.py --mini "$UDID" --trials 3
```

The iOS binary uses local fixtures with the network-share profile forced because Simulator can deny access to a host SMB mount. It measures iOS decoding and cache behavior only. Each trial runs a fresh cache and then a new process with that disk cache. Inspect the four individual thumbnails and the remaining 40 in cold and warm bursts. Check edge lengths up to 360 px, the 1920 px preview, worker limits, cache budget and peak resident bytes. The second process can still recompute images from local sources. Confirm hits with cache instrumentation before attributing a speedup to disk reuse. The runner shuts down a simulator it booted.

For device claims, repeat on a physical mini using a separately authorized, reachable test share via Files. Keep the development server loopback-only. Shape that connection externally, record device, OS and actual link conditions, then open the folder, scroll, revisit a preview and edit a test rating. Record stalls, memory pressure and peak footprint with Instruments. Label any missing device coverage explicitly.

## Compare and report

Use the same harness with `--repo /path/to/checkout` for each revision. Hold toolchain, fixture generation, SMB configuration, device and profile fixed. Alternate baseline and candidate runs when practical. Report individual results for smoke runs and medians with sample count and spread for repeats. Reserve tail percentiles for larger samples.

Read the printed temporary results directory. Compare first visits and subsequent mounts separately if discovery traffic differs. Check `environment.txt`, each `run.log` and `checks_passed` before comparing `stages.csv`. Flag missing images, oversized thumbnails, changed write counts and failed runs alongside timings. Peak RSS is per process, repeated across its rows. Blank byte columns mean unmeasured. Preserve results outside the checkout when needed.

- Compare seconds **and** bytes by stage. At 1 Mbit/s, 625,000 received bytes alone cost about five seconds. If latency dominates while bytes stay small, investigate serialized lookups and cache misses.
- `traffic.log` records wall time, direction (0 to server, 1 to client) and forwarded bytes. CSV durations use monotonic time. Stage attribution is approximate because of read-ahead, deferred traffic and other macOS activity. Relay chunks are not SMB request counts. Inspect recurring small exchanges and rerun outliers. Check for unexpected zero traffic on cold reads.
- Review [the ADRs](../../../docs/adr/) before recommending changes. Preserve XMP interoperability and conflict handling (1–3), embedded previews and network concurrency limits (5–6), disk persistence and explicit listing refresh (8–9), targeted TIFF reads, serialized writes, cached sidecars and off-main work (12–15). Report blocked ideas separately. If changing app code, run relevant regression tests through Xcode MCP on Mac and iPad mini and restore the previous destination.
