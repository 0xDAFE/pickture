# Shared decoded image memory budget

Filmstrip inspection and browsing share one byte budget. On iOS, 4, 6, 8 and 12+ GiB devices target 256, 320, 384 and 512 MiB respectively. The macOS budget continues to scale with physical RAM. Disk cache quotas remain independent.

Charge each retained CGImage once using its row stride and height. Evict least recently used entries across thumbnails, previews and Full RAW. Keep independent item count ceilings so small grid items do not consume the preview prefetch count. Pressure clears inactive entries. Visible grid and Filmstrip images remain charged across cache eviction. Hand off the output reservation to the decoded bitmap before encoding it for disk or delivering it to the viewer. A bitmap larger than the budget can be displayed but cannot remain in the cache after navigation.

Before a full decode (including a local RAW preview fallback) or a Full RAW disk reload, reserve space for the output and evict inactive images first. Estimate process headroom using three RGBA buffers for demosaicing or two for raster decoding, with 64 MiB of margin. If headroom is still insufficient after purging inactive entries, keep the preview and explain the refusal. These estimates do not bound transient decoder allocations, Metal textures or other app memory.

Only native-size demosaiced output qualifies for the Full RAW label. Do not stream RAW data in response to zooming. The user must explicitly request the decode.

## Verification

For the optional Sony tests, place a landscape A7R III capture with a 7952 × 5304 output at `Pickture/PicktureTests/Fixtures/RAW/sony_a7r_iii_24.arw` (original sample: https://img.photographyblog.com/reviews/sony_a7r_iii/photos/sony_a7r_iii_24.arw) before building the test target. Run `RAWPreviewExtractionTests` on macOS and an iPhone simulator. Without the private fixture, Swift Testing skips the two Sony tests. The synthetic tests exercise budget enforcement, refusal, navigation and cache eviction without a camera file.
