# Pickture

Pickture is a non-destructive mobile and desktop photography culling and rating application that operates directly on external and network-attached storage via XMP sidecar files.

## Language

### Media & Storage

**MediaItem**:
A single logical photographic or video capture presented to the user in the Grid or Filmstrip, representing either a standalone file or a matched RAW + raster pair sharing a common basename in the same folder.
_Avoid_: Asset, Photo, Entry, Record

**MediaFile**:
An individual physical image or video file on disk (such as a `.ARW` RAW file, a `.JPG` raster file, or a `.MOV` video file) that belongs to a `MediaItem`.
_Avoid_: Source, Blob, Attachment

**MediaPair**:
A `MediaItem` backed by both a RAW `MediaFile` and a raster (e.g. JPEG/HEIC) `MediaFile` in the same directory with the same case-insensitive basename, allowing the user to switch which preview representation is displayed while sharing a single set of rating metadata.
_Avoid_: Stack, Group, Bundle, Duplicate

**Sidecar**:
A standard-conformant `.xmp` file stored alongside a `MediaItem`'s `MediaFile`(s) that persists all non-destructive rating and culling metadata without modifying the original media files. Follows `<basename>.xmp` (shared between RAW+raster pairs in Lightroom and Capture One) or `<filename>.<ext>.xmp` (Darktable sidecar convention). For Capture One workflows, star ratings and color labels (synchronized with `photoshop:Urgency`) are used for culling, as Capture One does not support XMP pick flags.
_Avoid_: Metadata file, Tag file, Companion file

**SubfolderMode**:
A browsing mode in which opening a root folder presents all `MediaItem`s recursively across its entire directory subtree rather than only the immediate folder's contents, while keeping `MediaPair` matching scoped strictly within each individual directory.
_Avoid_: Flat view, Deep scan, Recursive library

**Workspace**:
The active culling and inspection environment bound to an open folder and its associated `MediaItem`s, presenting either the Grid or Filmstrip view alongside synchronization controls.
_Avoid_: Document, Project, Canvas, Window, Gallery

**StorageVolumeProfile**:
The hardware-adaptive performance classification (`InternalSSD`, `RemovableMedia`, or `NetworkShare`) assigned to a `Workspace`'s storage mount, determining worker thread concurrency and speculative prefetch depth.
_Avoid_: Drive type, Speed class, Connection mode

### Culling & Metadata

**CurationMetadata**:
The set of non-destructive culling attributes managed by Pickture for a `MediaItem`—specifically its `StarRating`, `PickFlag`, and `ColorLabel`—alongside read-only camera EXIF attributes used for filtering.
_Avoid_: Adjustments, Edits, Tags

**StarRating**:
An integer rating from `0` (unrated) to `5` assigned to a `MediaItem`.
_Avoid_: Score, Rank, Grade

**PickFlag**:
The ternary selection state of a `MediaItem` during culling: `Picked`, `Unflagged`, or `Rejected`.
_Avoid_: Selection, Bookmark, Favorite, Trash

**ColorLabel**:
A categorical color marker (`None`, `Red`, `Orange`, `Yellow`, `Green`, `Blue`, `Purple`, `Grey`) assigned to a `MediaItem` for workflow organization across desktop tools.
_Avoid_: Color tag, Badge, Swatch

**ExifMetadata**:
Read-only technical capture attributes of a `MediaItem` (camera model, lens model, focal length, aperture, shutter speed, ISO, and capture date) extracted from XMP sidecars and file headers for display and filtering.
_Avoid_: Technical properties, Camera info, File info

**PreviewSource**:
The representation preference for a `MediaPair` (and standalone JPEGs on network shares). `Automatic` uses the raster for Grid thumbnails and local previews. On network shares, Filmstrip looks for an HD camera JPEG inside the JPG and falls back to the RAW embedded preview (for pairs) or full JPEG decode (for standalone JPEGs). An intermediate preview can appear during loading. `PreferRaster` requests the raster image and `PreferRAW` requests the preview embedded in the RAW file.
_Avoid_: Render mode, View source, Image quality

**FilterCriteria**:
A composable query over the current folder or subtree combining filename substring, `StarRating`, `PickFlag`, `ColorLabel`, `ExifMetadata` facets, media kind, and `SyncState` (using OR within a dimension and AND across dimensions).
_Avoid_: Search filter, View query, Facet state

**CullingSequence**:
The ordered sequence of `MediaItem`s matching the active `FilterCriteria` and `SortOption`, serving as the single source of truth for Grid ordering, Filmstrip ordering, sequential navigation, and speculative prefetch lookahead.
_Avoid_: Visible items, Filtered results, View list


### Interaction & Workflows

**CurationAction**:
A single or compound metadata mutation (applying one or more of `PickFlag`, `StarRating`, and `ColorLabel`) invoked via a keyboard shortcut, button, or swipe gesture.
_Avoid_: Edit command, Rating event

**ShortcutProfile**:
A named set of keyboard bindings mapping keys to `CurationAction`s and navigation commands, including built-in `Lightroom` and `CaptureOne` presets as well as a user-customized profile.
_Avoid_: Keymap, Hotkey preset

**SwipeMode**:
An on-the-go culling mode inside the Filmstrip view where left and right swipe gestures execute user-configured `CurationAction`s and automatically advance to the next `MediaItem`.
_Avoid_: Card view, Tinder mode, Quick cull

**BorderTapNavigation**:
A user-toggleable touch interaction in the Filmstrip view that maps taps in the left and right outer border zones of the main viewport to Previous / Next `MediaItem` navigation, which can be disabled to prevent accidental navigation from thumb grip.
_Avoid_: Edge swipe, Margin tap

**SwipeNavigation**:
An interaction in the Filmstrip view active when `SwipeMode` is disabled and the viewport is unzoomed ($1.0\times$), allowing horizontal swipes (swiping left to advance, swiping right to return) to navigate between adjacent `MediaItem`s in the active `CullingSequence`.
_Avoid_: Page flip, Scrub navigation, Pan navigation

**PinchToGrid**:
A two-finger pinch-in gesture interaction in the Filmstrip view that, when executed at unzoomed ($1.0\times$) scale, dismisses the single-item inspection canvas and transitions the Workspace back to the Grid view while preserving the active `MediaItem` selection.
_Avoid_: Zoom exit, Pinch close, Collapse to grid

**ZoomLock**:
The stateful retention of the active zoom magnification scale and normalized focal anchor across sequential `MediaItem` navigation in the Filmstrip view, enabling rapid critical focus and detail comparison between adjacent candidate captures.
_Avoid_: Sticky zoom, Frozen zoom, Fixed crop

### Synchronization & Conflicts

**SyncState**:
The current per-`MediaItem` synchronization status between Pickture's local state and the underlying storage (`Synced`, `Loading`, `PendingWrite`, `Conflicted`, or `SyncError`).
_Avoid_: Network status, Connection state

**BaseSnapshot**:
The last known synchronized `CurationMetadata` state and file digest of a `Sidecar` at the time Pickture read or last wrote it, used as the common ancestor when checking for external edits.
_Avoid_: Backup, Previous version, Original metadata

**MetadataConflict**:
A disagreement about a `MediaItem`’s star rating, pick flag, or color label. A field requires a decision when local and remote edits diverge from the `BaseSnapshot` and from each other. Single-item and batch choices apply only to conflicting fields. Pickture keeps independent edits from both sides.
_Avoid_: Sync error, Collision, Merge failure

**DecodedImageCache**:
The volatile in-memory cache of decoded uncompressed pixel buffers (`CGImage`) held in RAM for instant, zero-I/O navigation and comparison, bounded by device memory limits and purged on memory pressure.
_Avoid_: Memory buffer, Pixel store, RAM disk

**MediaCache**:
The evictable local disk cache of rendered thumbnails and decoded preview images bounded by a user-configurable byte quota (LRU) that can be cleared at any time without affecting unsynchronized metadata.
_Avoid_: Temp folder, Image store

**MetadataSyncStore**:
The durable on-disk journal (surviving app restarts) that stores `BaseSnapshot`s, cached `ExifMetadata`, and queued `PendingWrite` mutations until they are flushed to their target `Sidecar`s or explicitly resolved.
_Avoid_: Offline cache, Temp database

**DirectoryListingCache**:
The session-duration in-memory cache of directory listings populated during folder discovery that enables zero-I/O verification of file presence and sidecar resolution without issuing remote filesystem stat syscalls across network mounts.
_Avoid_: Directory table, File index, Mount cache

**MetadataHydration**:
The asynchronous process of reading an on-disk `.xmp` `Sidecar`, parsing its non-destructive curation and EXIF tags, computing its digest, and updating `CurationMetadata` and `BaseSnapshot` off `@MainActor`.
_Avoid_: Sidecar loading, Tag parsing, Metadata fetch

**ImageDecoderActor**:
The dedicated background actor running on the cooperative thread pool that executes CPU-intensive image decompression off `@MainActor` while honoring cooperative task cancellation (`Task.isCancelled`) and caller priority.
_Avoid_: Background decoder, Image thread, Decompressor queue


