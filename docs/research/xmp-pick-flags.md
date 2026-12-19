# Lightroom pick flags in XMP

Use `xmpDM:pick` with a lowercase `p` for Lightroom interoperability. I found no verified writer of `crs:Pick` outside Pickture.

[Adobe documents XMP flag support since Lightroom Classic 13.2](https://helpx.adobe.com/in/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html). Three published NEF sidecars identify Lightroom Classic 15.4.1 in their edit history. All declare `xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"` and omit `crs:Pick`.

| State | `xmpDM:pick` | `xmpDM:good` | Lightroom sidecar |
| --- | --- | --- | --- |
| Picked | `1` | `true` | [RZ8_3575.xmp](https://github.com/ronbuening/CameraVision/blob/9cb12a4ec991084ffe003ad71bb9618668e16eac/agent_docs/XMP_Samples/Lightroom_Flags/RZ8_3575.xmp#L102-L103) |
| Unflagged | `0` | absent | [RZ8_3573.xmp](https://github.com/ronbuening/CameraVision/blob/9cb12a4ec991084ffe003ad71bb9618668e16eac/agent_docs/XMP_Samples/Lightroom_Flags/RZ8_3573.xmp#L102) |
| Rejected | `-1` | `false` | [RZ8_3574.xmp](https://github.com/ronbuening/CameraVision/blob/9cb12a4ec991084ffe003ad71bb9618668e16eac/agent_docs/XMP_Samples/Lightroom_Flags/RZ8_3574.xmp#L102-L103) |

[Seula's documentation](https://seula.app/help/metadata) and [Pelli's XMP writer](https://github.com/Synapsr/Pelli-Instant/blob/5580fca1f541c155ba8d9717b49c3bfc5b26db2d/crates/cull-analysis/src/xmp.rs) corroborate the three values. The samples establish what Lightroom writes. They do not establish that Lightroom requires `xmpDM:good` on import.

## Limits of the search

Adobe's [Camera Raw reference](https://developer.adobe.com/xmp/docs/xmp-namespaces/crs/) omits `Pick`. Its [Dynamic Media reference](https://developer.adobe.com/xmp/docs/xmp-namespaces/xmp-dm/) also omits `pick`, so omission alone cannot rule out real-world use.

A [GitHub code search for `"crs:Pick"`](https://github.com/search?q=%22crs%3APick%22&type=code) through `gh search code` returned seven files. All matched separate terms. For example, [Unlight](https://github.com/Keatr0n/unlight/blob/bdb0e38ede69137201460b44310ccf80f9d20069/crates/unlight-catalog/src/xmp.rs) preserves Camera Raw settings and writes `unlight:Flag="pick"`. Restricting the search to `.xmp` files returned no matches. This search cannot exclude private or unindexed software.
