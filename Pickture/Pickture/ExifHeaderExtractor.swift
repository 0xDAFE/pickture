import CoreGraphics
import Foundation
import ImageIO

nonisolated enum ExifHeaderExtractor {
    /// Extracts ExifMetadata for a MediaItem by reading headers only (CGImageSourceCopyPropertiesAtIndex),
    /// preferring the smaller raster file in a MediaPair before falling back to RAW header bytes.
    /// On `.networkShare`, skips opening 40-80 MB paired RAW files whenever the paired raster already yields EXIF metadata.
    nonisolated static func extractHeaderExif(
        for item: MediaItem,
        volumeProfile: StorageVolumeProfile = .internalSSD
    ) -> ExifMetadata {
        guard item.kind != .video else {
            return ExifMetadata()
        }
        if let pair = item.mediaPair {
            let rasterExif = extract(from: pair.rasterFile.url)
            if volumeProfile == .networkShare && !rasterExif.isEmpty {
                return rasterExif
            }
            let isRasterComplete = rasterExif.cameraModel != nil
                && rasterExif.lensModel != nil
                && rasterExif.focalLength != nil
                && rasterExif.fNumber != nil
                && rasterExif.exposureTime != nil
                && !rasterExif.isoSpeedRatings.isEmpty
                && rasterExif.dateTimeOriginal != nil

            if isRasterComplete {
                return rasterExif
            }
            // Supplement from RAW header if raster was missing information
            let rawExif = extract(from: pair.rawFile.url)
            return rasterExif.supplementing(with: rawExif)
        } else {
            return extract(from: item.primaryFile.url)
        }
    }

    /// Asynchronously extracts ExifMetadata in batch off `@MainActor` and off Swift's cooperative
    /// thread pool (via `BlockingIOExecutor`), using a bounded TaskGroup worker pool that dynamically
    /// scales based on StorageVolumeProfile while supporting pause/resume checks during active culling
    /// navigation and streaming progress.
    @concurrent
    nonisolated static func extractBatch(
        for items: [MediaItem],
        volumeProfile: StorageVolumeProfile = .internalSSD,
        isHighSpeedLAN: Bool = false,
        isPaused: @escaping @Sendable () async -> Bool = { false },
        onProgress: (@Sendable (Int, String, ExifMetadata) async -> Void)? = nil
    ) async -> [(String, ExifMetadata)] {
        await extractBatchInternal(
            for: items,
            volumeProfile: volumeProfile,
            isHighSpeedLAN: isHighSpeedLAN,
            isPaused: isPaused,
            extractItem: { item in
                await BlockingIOExecutor.run(qos: .utility) {
                    extractHeaderExif(for: item, volumeProfile: volumeProfile)
                }
            },
            onProgress: onProgress
        )
    }

    @concurrent
    internal nonisolated static func extractBatchInternal(
        for items: [MediaItem],
        volumeProfile: StorageVolumeProfile = .internalSSD,
        isHighSpeedLAN: Bool = false,
        isPaused: @escaping @Sendable () async -> Bool = { false },
        extractItem: @escaping @Sendable (MediaItem) async -> ExifMetadata,
        onProgress: (@Sendable (Int, String, ExifMetadata) async -> Void)? = nil
    ) async -> [(String, ExifMetadata)] {
        guard !items.isEmpty else { return [] }

        var results: [(String, ExifMetadata)?] = Array(repeating: nil, count: items.count)
        let maxWorkers = max(1, volumeProfile.effectiveExifPreloadWorkers(isHighSpeedLAN: isHighSpeedLAN))
        var nextIndex = 0
        var processed = 0

        // Single coordinator-level pause wait with progressive backoff (25ms -> 150ms)
        // avoids N workers independently polling @MainActor every 50ms.
        @Sendable func waitWhilePaused() async {
            var sleepNs: UInt64 = 25_000_000
            let maxSleepNs: UInt64 = 150_000_000
            while !Task.isCancelled {
                let paused = await isPaused()
                guard paused else { break }
                try? await Task.sleep(nanoseconds: sleepNs)
                sleepNs = min(maxSleepNs, sleepNs * 2)
            }
        }

        await withTaskGroup(of: (Int, String, ExifMetadata)?.self) { group in
            func enqueueNextWorker(into group: inout TaskGroup<(Int, String, ExifMetadata)?>) {
                guard !Task.isCancelled, nextIndex < items.count else { return }
                let index = nextIndex
                let item = items[index]
                nextIndex += 1
                group.addTask {
                    if Task.isCancelled { return nil }
                    let exif = await extractItem(item)
                    return (index, item.id, exif)
                }
            }

            await waitWhilePaused()
            let initialCount = min(maxWorkers, items.count)
            while nextIndex < initialCount && !Task.isCancelled {
                enqueueNextWorker(into: &group)
            }

            for await taskResult in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let (index, itemID, exif) = taskResult {
                    results[index] = (itemID, exif)
                    processed += 1
                    await onProgress?(processed, itemID, exif)
                }
                if nextIndex < items.count && !Task.isCancelled {
                    await waitWhilePaused()
                    if !Task.isCancelled {
                        enqueueNextWorker(into: &group)
                    }
                }
            }
        }

        return results.compactMap { $0 }
    }

    /// Header-only extraction from a single file URL using CGImageSourceCopyPropertiesAtIndex
    /// with caching disabled so full rasters are never decoded into memory.
    nonisolated static func extract(from fileURL: URL) -> ExifMetadata {
        let ext = fileURL.pathExtension.lowercased()
        if MediaFormatKind.classify(fileExtension: ext) == .video {
            return ExifMetadata()
        }

        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ] as CFDictionary

        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options) else {
            return ExifMetadata()
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
            return ExifMetadata()
        }

        var cameraModel: String?
        var lensModel: String?
        var focalLength: Double?
        var fNumber: Double?
        var exposureTime: Double?
        var isoSpeedRatings: [Int] = []
        var parsedDateTime: ParsedExifDate?

        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]

        // 1. TIFF Dictionary (Camera Model)
        if let tiff {
            if let model = tiff[kCGImagePropertyTIFFModel] as? String {
                let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { cameraModel = trimmed }
            }
        }

        // 2. EXIF Dictionary (Lens, Focal Length, Aperture, Shutter Speed, ISO, Capture Date & OffsetTime)
        if let exif {
            if let lens = exif[kCGImagePropertyExifLensModel] as? String {
                let trimmed = lens.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lensModel = trimmed }
            }

            if let fl = exif[kCGImagePropertyExifFocalLength] as? NSNumber {
                focalLength = fl.doubleValue
            } else if let fl = exif[kCGImagePropertyExifFocalLength] as? Double {
                focalLength = fl
            }

            if let fn = exif[kCGImagePropertyExifFNumber] as? NSNumber {
                fNumber = fn.doubleValue
            } else if let fn = exif[kCGImagePropertyExifFNumber] as? Double {
                fNumber = fn
            }

            if let et = exif[kCGImagePropertyExifExposureTime] as? NSNumber {
                exposureTime = et.doubleValue
            } else if let et = exif[kCGImagePropertyExifExposureTime] as? Double {
                exposureTime = et
            }

            if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber] {
                isoSpeedRatings = isos.map { $0.intValue }
            } else if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int] {
                isoSpeedRatings = isos
            } else if let single = exif[kCGImagePropertyExifISOSpeedRatings] as? NSNumber {
                isoSpeedRatings = [single.intValue]
            }

            // Capture date priority: DateTimeOriginal -> DateTimeDigitized -> TIFF DateTime,
            // each paired with its corresponding EXIF 2.31+ OffsetTime* tag.
            if let dtStr = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                let offsetStr = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
                parsedDateTime = ExifDateParser.parseWithTimeZone(dtStr, offsetTime: offsetStr)
            }
            if parsedDateTime == nil, let dtStr = exif[kCGImagePropertyExifDateTimeDigitized] as? String {
                let offsetStr = exif[kCGImagePropertyExifOffsetTimeDigitized] as? String
                parsedDateTime = ExifDateParser.parseWithTimeZone(dtStr, offsetTime: offsetStr)
            }
        }

        if parsedDateTime == nil, let dtStr = tiff?[kCGImagePropertyTIFFDateTime] as? String {
            let offsetStr = exif?[kCGImagePropertyExifOffsetTime] as? String
            parsedDateTime = ExifDateParser.parseWithTimeZone(dtStr, offsetTime: offsetStr)
        }

        // 3. ExifAux Dictionary (Auxiliary Lens Model fallback)
        if lensModel == nil, let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] {
            if let lens = aux[kCGImagePropertyExifAuxLensModel] as? String {
                let trimmed = lens.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lensModel = trimmed }
            }
        }

        return ExifMetadata(
            cameraModel: cameraModel,
            lensModel: lensModel,
            focalLength: focalLength,
            fNumber: fNumber,
            exposureTime: exposureTime,
            isoSpeedRatings: isoSpeedRatings,
            dateTimeOriginal: parsedDateTime?.date,
            dateTimeOriginalTimeZoneOffsetSeconds: parsedDateTime?.timeZoneOffsetSeconds
        )
    }

    nonisolated static func parseDate(_ string: String) -> Date? {
        ExifDateParser.parse(string)
    }
}

/// Parsed capture timestamp along with the explicit UTC offset (in seconds) when
/// present in the source EXIF or XMP metadata.
nonisolated struct ParsedExifDate: Hashable, Sendable {
    let date: Date
    let timeZoneOffsetSeconds: Int?
}

/// Thread-safe parser for EXIF and ISO-8601 metadata date strings.
/// Supports EXIF 2.31+ `OffsetTime*` tags, embedded ISO-8601/EXIF timezone offsets,
/// and interprets offset-less wall-clock timestamps in `defaultTimeZone` (`TimeZone.current`).
nonisolated enum ExifDateParser {
    private static let lock = NSLock()
    private static let gregorianCalendar = Calendar(identifier: .gregorian)

    static func parse(_ string: String) -> Date? {
        parseWithTimeZone(string)?.date
    }

    static func parseWithTimeZone(
        _ string: String,
        offsetTime: String? = nil,
        defaultTimeZone: TimeZone = .current
    ) -> ParsedExifDate? {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
        let trimmed = string.trimmingCharacters(in: trimSet)
        guard trimmed.count >= 10 else { return nil }

        let bytes = Array(trimmed.utf8)
        let (bodyEndIndex, explicitOffset, hasInvalidEmbeddedOffset) = splitTrailingTimeZone(bytes)
        if hasInvalidEmbeddedOffset {
            return nil
        }

        let resolvedOffsetSeconds: Int?
        if let explicitOffset {
            resolvedOffsetSeconds = explicitOffset
        } else if let offsetTime {
            resolvedOffsetSeconds = parseTimeZoneOffsetSeconds(offsetTime)
        } else {
            resolvedOffsetSeconds = nil
        }

        let parseTimeZone: TimeZone
        if let resolvedOffsetSeconds {
            guard let fixedTZ = TimeZone(secondsFromGMT: resolvedOffsetSeconds) else {
                return nil
            }
            parseTimeZone = fixedTZ
        } else {
            parseTimeZone = defaultTimeZone
        }

        guard let parsed = parseDateTimeComponents(bytes[..<bodyEndIndex]) else {
            return nil
        }

        var comps = DateComponents()
        comps.year = parsed.year
        comps.month = parsed.month
        comps.day = parsed.day
        comps.hour = parsed.hour
        comps.minute = parsed.minute
        comps.second = parsed.second
        comps.timeZone = parseTimeZone

        let baseDate: Date? = lock.withLock {
            gregorianCalendar.date(from: comps)
        }
        guard let baseDate else { return nil }

        let finalDate = parsed.fractionalSeconds > 0
            ? baseDate.addingTimeInterval(parsed.fractionalSeconds)
            : baseDate
        return ParsedExifDate(date: finalDate, timeZoneOffsetSeconds: resolvedOffsetSeconds)
    }

    /// Parses an EXIF `OffsetTime*` or ISO-8601 timezone offset string (`Z`, `±HH:MM`, `±HHMM`, `±HH`)
    /// into seconds from GMT. Returns `nil` for blank camera placeholders (`"   :  "`, `"+  :  "`)
    /// or out-of-range offsets.
    static func parseTimeZoneOffsetSeconds(_ raw: String) -> Int? {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
        let trimmed = raw.trimmingCharacters(in: trimSet)
        guard !trimmed.isEmpty else { return nil }

        let bytes = Array(trimmed.utf8)
        return parseOffsetBytes(bytes[...])
    }

    private struct RawDateTimeParts {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int
        let fractionalSeconds: Double
    }

    /// Detects a trailing timezone designator (`Z`, `±HH:MM`, `±HHMM`, `±HH`) in the time portion
    /// (past index 10 so date `-` separators are never confused with a negative offset).
    private static func splitTrailingTimeZone(_ bytes: [UInt8]) -> (bodyEnd: Int, offsetSeconds: Int?, invalidEmbedded: Bool) {
        let count = bytes.count
        guard count > 10 else {
            return (count, nil, false)
        }

        let last = bytes[count - 1]
        if last == UInt8(ascii: "Z") || last == UInt8(ascii: "z") {
            return (count - 1, 0, false)
        }

        // Search backwards in the time portion (strictly after index 10) for '+' or '-'
        var idx = count - 1
        while idx > 10 {
            let b = bytes[idx]
            if b == UInt8(ascii: "+") || b == UInt8(ascii: "-") {
                if let parsed = parseOffsetBytes(bytes[idx..<count]) {
                    return (idx, parsed, false)
                } else {
                    return (count, nil, true)
                }
            }
            idx -= 1
        }

        return (count, nil, false)
    }

    private static func parseOffsetBytes(_ slice: ArraySlice<UInt8>) -> Int? {
        let count = slice.count
        guard count >= 1 else { return nil }
        let start = slice.startIndex

        if count == 1 {
            let ch = slice[start]
            if ch == UInt8(ascii: "Z") || ch == UInt8(ascii: "z") {
                return 0
            }
            return nil
        }

        let signByte = slice[start]
        let sign: Int
        if signByte == UInt8(ascii: "+") {
            sign = 1
        } else if signByte == UInt8(ascii: "-") {
            sign = -1
        } else {
            return nil
        }

        let hours: Int
        let minutes: Int
        switch count {
        case 6: // ±HH:MM
            guard slice[start + 3] == UInt8(ascii: ":"),
                  let h = parseTwoDigits(slice[start + 1], slice[start + 2]),
                  let m = parseTwoDigits(slice[start + 4], slice[start + 5]) else {
                return nil
            }
            hours = h
            minutes = m
        case 5: // ±HHMM
            guard let h = parseTwoDigits(slice[start + 1], slice[start + 2]),
                  let m = parseTwoDigits(slice[start + 3], slice[start + 4]) else {
                return nil
            }
            hours = h
            minutes = m
        case 3: // ±HH
            guard let h = parseTwoDigits(slice[start + 1], slice[start + 2]) else {
                return nil
            }
            hours = h
            minutes = 0
        default:
            return nil
        }

        guard hours <= 14, minutes < 60, !(hours == 14 && minutes > 0) else {
            return nil
        }
        let totalSeconds = sign * (hours * 3600 + minutes * 60)
        guard TimeZone(secondsFromGMT: totalSeconds) != nil else {
            return nil
        }
        return totalSeconds
    }

    private static func parseDateTimeComponents(_ slice: ArraySlice<UInt8>) -> RawDateTimeParts? {
        let count = slice.count
        guard count >= 10 else { return nil }
        let s = slice.startIndex

        let sep1 = slice[s + 4]
        let sep2 = slice[s + 7]
        guard (sep1 == UInt8(ascii: ":") || sep1 == UInt8(ascii: "-")), sep1 == sep2 else {
            return nil
        }
        guard let year = parseFourDigits(slice[s], slice[s + 1], slice[s + 2], slice[s + 3]),
              let month = parseTwoDigits(slice[s + 5], slice[s + 6]),
              let day = parseTwoDigits(slice[s + 8], slice[s + 9]) else {
            return nil
        }
        guard year >= 1, (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day) else {
            return nil
        }

        if count == 10 {
            return RawDateTimeParts(year: year, month: month, day: day, hour: 0, minute: 0, second: 0, fractionalSeconds: 0)
        }

        // Date + Time: separator at index 10 must be ' ', 'T', or 't'
        let dtSep = slice[s + 10]
        guard dtSep == UInt8(ascii: " ") || dtSep == UInt8(ascii: "T") || dtSep == UInt8(ascii: "t") else {
            return nil
        }

        // Minimum HH:MM -> 16 chars
        guard count >= 16,
              slice[s + 13] == UInt8(ascii: ":"),
              let hour = parseTwoDigits(slice[s + 11], slice[s + 12]),
              let minute = parseTwoDigits(slice[s + 14], slice[s + 15]),
              hour <= 23, minute <= 59 else {
            return nil
        }

        if count == 16 {
            return RawDateTimeParts(year: year, month: month, day: day, hour: hour, minute: minute, second: 0, fractionalSeconds: 0)
        }

        // Expect :SS
        guard count >= 19,
              slice[s + 16] == UInt8(ascii: ":"),
              let second = parseTwoDigits(slice[s + 17], slice[s + 18]),
              second <= 59 else {
            return nil
        }

        if count == 19 {
            return RawDateTimeParts(year: year, month: month, day: day, hour: hour, minute: minute, second: second, fractionalSeconds: 0)
        }

        // Optional fractional seconds (.fff or ,fff)
        let fracSep = slice[s + 19]
        guard (fracSep == UInt8(ascii: ".") || fracSep == UInt8(ascii: ",")), count > 20 else {
            return nil
        }

        var fraction = 0.0
        var scale = 0.1
        for i in (s + 20)..<slice.endIndex {
            let b = slice[i]
            guard b >= UInt8(ascii: "0"), b <= UInt8(ascii: "9") else {
                return nil
            }
            fraction += Double(b - UInt8(ascii: "0")) * scale
            scale *= 0.1
        }

        return RawDateTimeParts(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            fractionalSeconds: fraction
        )
    }

    private static func parseTwoDigits(_ b0: UInt8, _ b1: UInt8) -> Int? {
        let zero = UInt8(ascii: "0")
        let nine = UInt8(ascii: "9")
        guard b0 >= zero, b0 <= nine, b1 >= zero, b1 <= nine else { return nil }
        return Int(b0 - zero) * 10 + Int(b1 - zero)
    }

    private static func parseFourDigits(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Int? {
        guard let hi = parseTwoDigits(b0, b1), let lo = parseTwoDigits(b2, b3) else { return nil }
        return hi * 100 + lo
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }
}
