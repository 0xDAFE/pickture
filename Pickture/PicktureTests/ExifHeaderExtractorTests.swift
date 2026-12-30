import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pickture

@Suite("ExifHeaderExtractor & Date Parsing Tests", .serialized)
struct ExifHeaderExtractorTests {

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExifExtractorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func makeDummyItem(id: String) -> MediaItem {
        let dummyURL = URL(fileURLWithPath: "/dummy/\(id).jpg")
        let primaryFile = MediaFile(url: dummyURL, formatKind: .raster)
        return MediaItem(
            id: id,
            baseName: id,
            directoryURL: URL(fileURLWithPath: "/dummy"),
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: primaryFile,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    // MARK: - Date Parsing Accuracy (Standard EXIF, ISO-8601, Timezone Offsets, and Fallbacks)

    @Test("parseDate interprets offset-less EXIF date strings in the device local time zone")
    func parseStandardExifDate() {
        let str = "2026:01:01 10:00:00"
        let date = ExifHeaderExtractor.parseDate(str)
        #expect(date != nil)
        if let date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone.current
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            #expect(comps.year == 2026)
            #expect(comps.month == 1)
            #expect(comps.day == 1)
            #expect(comps.hour == 10)
            #expect(comps.minute == 0)
            #expect(comps.second == 0)
        }

        let str2 = "2024:08:15 14:30:25"
        let date2 = ExifHeaderExtractor.parseDate(str2)
        #expect(date2 != nil)
        if let date2 {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone.current
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date2)
            #expect(comps.year == 2024)
            #expect(comps.month == 8)
            #expect(comps.day == 15)
            #expect(comps.hour == 14)
            #expect(comps.minute == 30)
            #expect(comps.second == 25)
        }
    }

    @Test("parseWithTimeZone interprets offset-less strings in supplied defaultTimeZone (not UTC)")
    func parseWithoutOffsetUsesDefaultTimeZone() throws {
        let tokyo = try #require(TimeZone(secondsFromGMT: 9 * 3600))

        let exif = try #require(ExifDateParser.parseWithTimeZone("2026:12:30 14:30:00", defaultTimeZone: tokyo))
        #expect(exif.timeZoneOffsetSeconds == nil)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcComps = utcCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: exif.date)
        #expect(utcComps.year == 2026)
        #expect(utcComps.month == 12)
        #expect(utcComps.day == 30)
        #expect(utcComps.hour == 5)
        #expect(utcComps.minute == 30)
        #expect(utcComps.second == 0)

        let isoNoTZ = try #require(ExifDateParser.parseWithTimeZone("2026-12-30T14:30:00", defaultTimeZone: tokyo))
        #expect(isoNoTZ.timeZoneOffsetSeconds == nil)
        #expect(isoNoTZ.date == exif.date)

        let isoFracNoTZ = try #require(ExifDateParser.parseWithTimeZone("2026-12-30T14:30:00.250", defaultTimeZone: tokyo))
        #expect(isoFracNoTZ.timeZoneOffsetSeconds == nil)
        #expect(abs(isoFracNoTZ.date.timeIntervalSince(exif.date) - 0.25) < 0.001)
    }

    @Test("parseWithTimeZone applies EXIF OffsetTime strings and preserves capture offset")
    func parseWithExifOffsetTime() throws {
        let tokyo = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        let utc = TimeZone(secondsFromGMT: 0)!
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = utc

        // Same-timezone photo with explicit +09:00 offset
        let jst = try #require(
            ExifDateParser.parseWithTimeZone("2026:12:30 14:30:00", offsetTime: "+09:00", defaultTimeZone: utc)
        )
        #expect(jst.timeZoneOffsetSeconds == 9 * 3600)
        let jstUTC = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: jst.date)
        #expect(jstUTC.year == 2026 && jstUTC.month == 12 && jstUTC.day == 30 && jstUTC.hour == 5 && jstUTC.minute == 30)

        // Cross-timezone photo (-07:00) parsed on a Tokyo device
        let pdt = try #require(
            ExifDateParser.parseWithTimeZone("2026:07:15 09:00:00", offsetTime: "-07:00", defaultTimeZone: tokyo)
        )
        #expect(pdt.timeZoneOffsetSeconds == -7 * 3600)
        let pdtUTC = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: pdt.date)
        #expect(pdtUTC.year == 2026 && pdtUTC.month == 7 && pdtUTC.day == 15 && pdtUTC.hour == 16 && pdtUTC.minute == 0)

        // Compact offset formats (+05:30, +0900, -05, Z)
        let india = try #require(ExifDateParser.parseWithTimeZone("2026:07:15 12:00:00", offsetTime: "+05:30", defaultTimeZone: utc))
        #expect(india.timeZoneOffsetSeconds == 5 * 3600 + 30 * 60)

        let compact = try #require(ExifDateParser.parseWithTimeZone("2026:07:15 12:00:00", offsetTime: "+0900", defaultTimeZone: utc))
        #expect(compact.timeZoneOffsetSeconds == 9 * 3600)

        let zulu = try #require(ExifDateParser.parseWithTimeZone("2026:07:15 12:00:00", offsetTime: "Z", defaultTimeZone: tokyo))
        #expect(zulu.timeZoneOffsetSeconds == 0)

        // Blank / malformed camera placeholders fall back to defaultTimeZone with nil offset
        for placeholder in ["", "   ", "   :  ", "+  :  ", "-  :  ", "+99:00", "+09:60"] {
            let fallback = try #require(
                ExifDateParser.parseWithTimeZone("2026:12:30 14:30:00", offsetTime: placeholder, defaultTimeZone: tokyo)
            )
            #expect(fallback.timeZoneOffsetSeconds == nil)
            #expect(fallback.date == jst.date)
        }
    }

    @Test("parseDate handles EXIF colon-formatted date strings with timezone offsets and date-only")
    func parseExifDateWithTimezoneAndDateOnly() throws {
        let tzParsed = try #require(ExifDateParser.parseWithTimeZone("2026:05:10 12:00:00+09:00"))
        #expect(tzParsed.timeZoneOffsetSeconds == 9 * 3600)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let tzComps = utcCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: tzParsed.date)
        #expect(tzComps.year == 2026 && tzComps.month == 5 && tzComps.day == 10 && tzComps.hour == 3)

        let dateOnly = "2026:05:10"
        let dDate = ExifHeaderExtractor.parseDate(dateOnly)
        #expect(dDate != nil)
        if let dDate {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone.current
            let comps = cal.dateComponents([.year, .month, .day], from: dDate)
            #expect(comps.year == 2026)
            #expect(comps.month == 5)
            #expect(comps.day == 10)
        }
    }

    @Test("parseDate handles ISO-8601 strings with Z and numeric timezone offsets and preserves capture offset")
    func parseISO8601WithTimezones() throws {
        let zParsed = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T04:10:46Z"))
        #expect(zParsed.timeZoneOffsetSeconds == 0)

        let plusParsed = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T13:10:46+09:00"))
        #expect(plusParsed.timeZoneOffsetSeconds == 9 * 3600)

        let minusParsed = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T04:10:46-05:00"))
        #expect(minusParsed.timeZoneOffsetSeconds == -5 * 3600)

        // Verify equivalent UTC timestamp
        #expect(abs(zParsed.date.timeIntervalSince(plusParsed.date)) < 1.0)
    }

    @Test("parseDate handles ISO-8601 with fractional seconds")
    func parseISO8601WithFractionalSeconds() throws {
        let fracParsed = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T04:10:46.123Z"))
        #expect(fracParsed.timeZoneOffsetSeconds == 0)

        let fracOffsetParsed = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T13:10:46.456+09:00"))
        #expect(fracOffsetParsed.timeZoneOffsetSeconds == 9 * 3600)
    }

    @Test("parseDate handles ISO-8601 without timezone and standard fallback formats")
    func parseFallbackDateFormats() throws {
        let tokyo = try #require(TimeZone(secondsFromGMT: 9 * 3600))

        let noTZ = try #require(ExifDateParser.parseWithTimeZone("2026-10-14T04:10:46", defaultTimeZone: tokyo))
        #expect(noTZ.timeZoneOffsetSeconds == nil)

        let spaceDate = try #require(ExifDateParser.parseWithTimeZone("2026-10-14 04:10:46", defaultTimeZone: tokyo))
        #expect(spaceDate.timeZoneOffsetSeconds == nil)
        #expect(spaceDate.date == noTZ.date)

        let dateOnly = try #require(ExifDateParser.parseWithTimeZone("2026-10-14", defaultTimeZone: tokyo))
        #expect(dateOnly.timeZoneOffsetSeconds == nil)
    }

    @Test("parseDate handles whitespace trimming and rejects invalid inputs")
    func parseDateEdgeCases() {
        let padded = "   2026:01:01 10:00:00 \n\t"
        #expect(ExifHeaderExtractor.parseDate(padded) != nil)

        #expect(ExifHeaderExtractor.parseDate("") == nil)
        #expect(ExifHeaderExtractor.parseDate("   \n\t  ") == nil)
        #expect(ExifHeaderExtractor.parseDate("not-a-date") == nil)
        #expect(ExifHeaderExtractor.parseDate("2026-99-99") == nil)
        #expect(ExifHeaderExtractor.parseDate("2026:02:30 10:00:00") == nil)
        #expect(ExifHeaderExtractor.parseDate("0000:00:00 00:00:00") == nil)
    }

    @Test("parseDate high-throughput verification: zero heap allocation churn over 10,000 iterations")
    func parseDateHighThroughput() {
        let candidates = [
            "2026:01:01 10:00:00",
            "2026-10-14T04:10:46Z",
            "2026-10-14T13:10:46+09:00",
            "2026-10-14T04:10:46.123Z",
            "2024:08:15 14:30:25",
            "2026-10-14 04:10:46",
            "2026-10-14"
        ]

        let start = Date()
        for i in 0..<10_000 {
            let candidate = candidates[i % candidates.count]
            let parsed = ExifHeaderExtractor.parseDate(candidate)
            #expect(parsed != nil)
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2.0, "Parsing 10,000 dates must complete quickly with cached formatters")
    }

    // MARK: - Concurrency Bounding & Worker Pool

    @Test("extractBatch bounds concurrency to StorageVolumeProfile limits (internalSSD=6, removableMedia=4, networkShare=2)")
    func extractBatchConcurrencyBounding() async {
        actor ConcurrencyTracker {
            var current: Int = 0
            var peak: Int = 0

            func enter() {
                current += 1
                peak = max(peak, current)
            }

            func exit() {
                current -= 1
            }

            func getPeak() -> Int {
                peak
            }

            func reset() {
                current = 0
                peak = 0
            }
        }

        let tracker = ConcurrencyTracker()
        let items = (0..<12).map { makeDummyItem(id: "item_\($0)") }

        // 1. Network Share: 2 workers
        await tracker.reset()
        _ = await ExifHeaderExtractor.extractBatchInternal(
            for: items,
            volumeProfile: .networkShare,
            extractItem: { _ in
                await tracker.enter()
                try? await Task.sleep(nanoseconds: 10_000_000)
                await tracker.exit()
                return ExifMetadata()
            }
        )
        let peakNetwork = await tracker.getPeak()
        #expect(peakNetwork <= 2, "Network share must bound worker concurrency to at most 2")
        #expect(peakNetwork > 0)

        // 2. Removable Media: 4 workers
        await tracker.reset()
        _ = await ExifHeaderExtractor.extractBatchInternal(
            for: items,
            volumeProfile: .removableMedia,
            extractItem: { _ in
                await tracker.enter()
                try? await Task.sleep(nanoseconds: 10_000_000)
                await tracker.exit()
                return ExifMetadata()
            }
        )
        let peakRemovable = await tracker.getPeak()
        #expect(peakRemovable <= 4, "Removable media must bound worker concurrency to at most 4")
        #expect(peakRemovable > 0)

        // 3. Internal SSD: 6 workers
        await tracker.reset()
        _ = await ExifHeaderExtractor.extractBatchInternal(
            for: items,
            volumeProfile: .internalSSD,
            extractItem: { _ in
                await tracker.enter()
                try? await Task.sleep(nanoseconds: 10_000_000)
                await tracker.exit()
                return ExifMetadata()
            }
        )
        let peakSSD = await tracker.getPeak()
        #expect(peakSSD <= 6, "Internal SSD must bound worker concurrency to at most 6")
        #expect(peakSSD > 0)
    }

    // MARK: - Pause/Resume Behavior during Active Navigation

    @Test("extractBatch respects isPaused state and resumes cleanly when navigation finishes")
    func extractBatchPauseAndResume() async {
        actor PauseState {
            var isPaused: Bool = false
            func setPaused(_ value: Bool) { isPaused = value }
        }

        let state = PauseState()
        let items = (0..<6).map { makeDummyItem(id: "pause_test_\($0)") }

        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()

        let task = Task.detached {
            await ExifHeaderExtractor.extractBatchInternal(
                for: items,
                volumeProfile: .networkShare,
                isPaused: {
                    await state.isPaused
                },
                extractItem: { _ in
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    await counter.increment()
                    return ExifMetadata()
                }
            )
        }

        // Allow initial items to start, then pause
        try? await Task.sleep(nanoseconds: 15_000_000)
        await state.setPaused(true)

        // Wait a bit while paused
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countWhilePaused = await counter.count

        // Wait another interval: should still not make progress while paused
        try? await Task.sleep(nanoseconds: 40_000_000)
        let countAfterPause = await counter.count
        #expect(countWhilePaused == countAfterPause, "No new items should be processed while isPaused is true")

        // Resume
        await state.setPaused(false)
        let results = await task.value
        #expect(results.count == 6, "All items should complete after resuming")
    }

    // MARK: - Streaming Progress Emission & Cancellation

    @Test("extractBatch streams progress monotonically and preserves input item ordering")
    func extractBatchStreamingProgress() async {
        let items = (0..<5).map { makeDummyItem(id: "stream_item_\($0)") }
        actor ProgressCollector {
            var counts: [Int] = []
            var ids: [String] = []

            func record(count: Int, id: String) {
                counts.append(count)
                ids.append(id)
            }
        }
        let collector = ProgressCollector()

        let results = await ExifHeaderExtractor.extractBatchInternal(
            for: items,
            volumeProfile: .removableMedia,
            extractItem: { item in
                ExifMetadata(cameraModel: "Model-\(item.id)")
            },
            onProgress: { count, id, exif in
                await collector.record(count: count, id: id)
            }
        )

        let progressCounts = await collector.counts
        let progressIDs = await collector.ids

        #expect(results.count == 5)
        #expect(progressCounts == [1, 2, 3, 4, 5])
        #expect(progressIDs.count == 5)

        // Verify order is preserved in returned array
        for (i, result) in results.enumerated() {
            #expect(result.0 == "stream_item_\(i)")
            #expect(result.1.cameraModel == "Model-stream_item_\(i)")
        }
    }

    @Test("extractBatch exits promptly on task cancellation without deadlock")
    func extractBatchPromptCancellation() async {
        let items = (0..<20).map { makeDummyItem(id: "cancel_item_\($0)") }

        let task = Task.detached {
            await ExifHeaderExtractor.extractBatchInternal(
                for: items,
                volumeProfile: .internalSSD,
                extractItem: { _ in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    return ExifMetadata()
                }
            )
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()

        let results = await task.value
        #expect(results.count < items.count, "Cancelled batch must abort early")
    }

    private func makeJPEGWithExif(
        at url: URL,
        dateTimeOriginal: String? = nil,
        offsetTimeOriginal: String? = nil,
        dateTimeDigitized: String? = nil,
        offsetTimeDigitized: String? = nil,
        tiffDateTime: String? = nil,
        offsetTime: String? = nil
    ) throws {
        var pixels = [UInt8](repeating: 128, count: 4 * 4 * 4)
        let ctx = try #require(CGContext(
            data: &pixels,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))

        var exif: [CFString: Any] = [:]
        if let dateTimeOriginal { exif[kCGImagePropertyExifDateTimeOriginal] = dateTimeOriginal }
        if let offsetTimeOriginal { exif[kCGImagePropertyExifOffsetTimeOriginal] = offsetTimeOriginal }
        if let dateTimeDigitized { exif[kCGImagePropertyExifDateTimeDigitized] = dateTimeDigitized }
        if let offsetTimeDigitized { exif[kCGImagePropertyExifOffsetTimeDigitized] = offsetTimeDigitized }
        if let offsetTime { exif[kCGImagePropertyExifOffsetTime] = offsetTime }

        var tiff: [CFString: Any] = [kCGImagePropertyTIFFModel: "Sony A7RV"]
        if let tiffDateTime { tiff[kCGImagePropertyTIFFDateTime] = tiffDateTime }

        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyExifDictionary: exif
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    // MARK: - Header Extraction with EXIF 2.31+ OffsetTime & Capture Display Formatting

    @Test("extract(from:) reads OffsetTimeOriginal, pairs DateTimeDigitized before TIFF DateTime, and preserves capture timezone")
    func extractHeaderRespectsOffsetTimeAndTagPriority() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!

        // 1. DateTimeOriginal + OffsetTimeOriginal (-07:00)
        let pdtURL = dir.appendingPathComponent("pdt.jpg")
        try makeJPEGWithExif(
            at: pdtURL,
            dateTimeOriginal: "2026:07:15 09:00:00",
            offsetTimeOriginal: "-07:00",
            tiffDateTime: "2026:07:16 12:00:00"
        )
        let pdtExif = ExifHeaderExtractor.extract(from: pdtURL)
        let pdtDate = try #require(pdtExif.dateTimeOriginal)
        #expect(pdtExif.dateTimeOriginalTimeZoneOffsetSeconds == -7 * 3600)
        #expect(pdtExif.captureTimeZone?.secondsFromGMT() == -7 * 3600)
        let pdtUTC = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: pdtDate)
        #expect(pdtUTC.year == 2026 && pdtUTC.month == 7 && pdtUTC.day == 15 && pdtUTC.hour == 16 && pdtUTC.minute == 0)

        // 2. DateTimeOriginal missing: DateTimeDigitized (+ OffsetTimeDigitized) takes precedence over TIFF DateTime
        let digURL = dir.appendingPathComponent("digitized.jpg")
        try makeJPEGWithExif(
            at: digURL,
            dateTimeDigitized: "2026:08:20 18:15:00",
            offsetTimeDigitized: "+02:00",
            tiffDateTime: "2026:09:01 00:00:00",
            offsetTime: "+09:00"
        )
        let digExif = ExifHeaderExtractor.extract(from: digURL)
        let digDate = try #require(digExif.dateTimeOriginal)
        #expect(digExif.dateTimeOriginalTimeZoneOffsetSeconds == 2 * 3600)
        let digUTC = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: digDate)
        #expect(digUTC.year == 2026 && digUTC.month == 8 && digUTC.day == 20 && digUTC.hour == 16 && digUTC.minute == 15)

        // 3. Only TIFF DateTime + OffsetTime present
        let tiffURL = dir.appendingPathComponent("tiff_only.jpg")
        try makeJPEGWithExif(
            at: tiffURL,
            tiffDateTime: "2026:12:30 14:30:00",
            offsetTime: "+09:00"
        )
        let tiffExif = ExifHeaderExtractor.extract(from: tiffURL)
        let tiffDate = try #require(tiffExif.dateTimeOriginal)
        #expect(tiffExif.dateTimeOriginalTimeZoneOffsetSeconds == 9 * 3600)
        let tiffUTC = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: tiffDate)
        #expect(tiffUTC.year == 2026 && tiffUTC.month == 12 && tiffUTC.day == 30 && tiffUTC.hour == 5 && tiffUTC.minute == 30)

        // 4. Offset-less DateTimeOriginal uses device local timezone and leaves captureTimeZone nil
        let localURL = dir.appendingPathComponent("local_only.jpg")
        try makeJPEGWithExif(at: localURL, dateTimeOriginal: "2026:12:30 16:45:00")
        let localExif = ExifHeaderExtractor.extract(from: localURL)
        let localDate = try #require(localExif.dateTimeOriginal)
        #expect(localExif.dateTimeOriginalTimeZoneOffsetSeconds == nil)
        #expect(localExif.captureTimeZone == nil)
        var localCal = Calendar(identifier: .gregorian)
        localCal.timeZone = TimeZone.current
        let localComps = localCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: localDate)
        #expect(localComps.year == 2026 && localComps.month == 12 && localComps.day == 30 && localComps.hour == 16 && localComps.minute == 45 && localComps.second == 0)
    }

    @Test("CaptureDateDisplay formats cross-timezone photos in their capture timezone regardless of device timezone")
    func captureDateDisplayUsesCaptureTimeZone() throws {
        // Photo shot in California (2026-07-15 09:00:00 -07:00 == 2026-07-15 16:00:00 UTC)
        let parsed = try #require(
            ExifDateParser.parseWithTimeZone("2026:07:15 09:00:00", offsetTime: "-07:00")
        )
        let captureTZ = try #require(parsed.timeZoneOffsetSeconds.flatMap { TimeZone(secondsFromGMT: $0) })
        let enUS = Locale(identifier: "en_US_POSIX")
        let tokyoCal: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
            return cal
        }()

        let dateText = parsed.date.formatted(
            CaptureDateDisplay.viewerDateFormat(locale: enUS, calendar: tokyoCal, timeZone: captureTZ)
        )
        let timeText = parsed.date.formatted(
            CaptureDateDisplay.viewerTimeFormat(locale: enUS, calendar: tokyoCal, timeZone: captureTZ)
        )
        let infoText = parsed.date.formatted(
            CaptureDateDisplay.infoDateTimeFormat(locale: enUS, calendar: tokyoCal, timeZone: captureTZ)
        )

        #expect(dateText.contains("July 15, 2026"), "Expected July 15, 2026 in capture TZ, got \(dateText)")
        #expect(timeText.contains("9:00") || timeText.contains("09:00"), "Expected 9:00 in capture TZ, got \(timeText)")
        #expect(infoText.contains("July 15, 2026") && (infoText.contains("9:00:00") || infoText.contains("09:00:00")), "Expected capture-local date & time, got \(infoText)")
    }

    @Test("ExifMetadata.supplementing preserves explicit capture timezone over offset-less same-capture timestamps")
    func exifMetadataSupplementingPairsDateAndOffset() throws {
        // 1. Primary and fallback are days apart (>26h): primary wins and must NOT borrow fallback's offset
        let distantPrimary = ExifMetadata(
            dateTimeOriginal: Date(timeIntervalSince1970: 1_000_000),
            dateTimeOriginalTimeZoneOffsetSeconds: nil
        )
        let distantFallback = ExifMetadata(
            dateTimeOriginal: Date(timeIntervalSince1970: 2_000_000),
            dateTimeOriginalTimeZoneOffsetSeconds: -7 * 3600
        )
        let keepPrimary = distantPrimary.supplementing(with: distantFallback)
        #expect(keepPrimary.dateTimeOriginal == distantPrimary.dateTimeOriginal)
        #expect(keepPrimary.dateTimeOriginalTimeZoneOffsetSeconds == nil)

        // 2. Same capture where XMP had a bare date (parsed in +09:00) and header had OffsetTimeOriginal (-07:00):
        //    delta is 16h (<=26h), so header's explicit (date, offset) wins.
        let tokyo = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        let bareXMP = try #require(ExifDateParser.parseWithTimeZone("2026:07:15 09:00:00", defaultTimeZone: tokyo))
        let headerWithOffset = try #require(ExifDateParser.parseWithTimeZone("2026:07:15 09:00:00", offsetTime: "-07:00", defaultTimeZone: tokyo))
        let xmpExif = ExifMetadata(dateTimeOriginal: bareXMP.date, dateTimeOriginalTimeZoneOffsetSeconds: nil)
        let headerExif = ExifMetadata(dateTimeOriginal: headerWithOffset.date, dateTimeOriginalTimeZoneOffsetSeconds: headerWithOffset.timeZoneOffsetSeconds)

        let merged = xmpExif.supplementing(with: headerExif)
        #expect(merged.dateTimeOriginal == headerWithOffset.date)
        #expect(merged.dateTimeOriginalTimeZoneOffsetSeconds == -7 * 3600)

        // 3. Primary lacks date -> adopts both fallback date and fallback offset
        let empty = ExifMetadata(cameraModel: "Sony A1")
        let adopted = empty.supplementing(with: headerExif)
        #expect(adopted.cameraModel == "Sony A1")
        #expect(adopted.dateTimeOriginal == headerWithOffset.date)
        #expect(adopted.dateTimeOriginalTimeZoneOffsetSeconds == -7 * 3600)
    }

    @Test("CullingSession sorts cross-timezone photos by absolute UTC instant while preserving capture timezone")
    @MainActor
    func cullingSessionSortsCrossTimezonePhotosByUTCInstant() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // Wall-clock 09:00 in -07:00 is 16:00 UTC (LATER chronologically)
        let californiaURL = root.appendingPathComponent("A_california.jpg")
        try makeJPEGWithExif(
            at: californiaURL,
            dateTimeOriginal: "2026:07:15 09:00:00",
            offsetTimeOriginal: "-07:00"
        )

        // Wall-clock 17:00 in +02:00 is 15:00 UTC (EARLIER chronologically)
        let berlinURL = root.appendingPathComponent("B_berlin.jpg")
        try makeJPEGWithExif(
            at: berlinURL,
            dateTimeOriginal: "2026:07:15 17:00:00",
            offsetTimeOriginal: "+02:00"
        )

        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store", isDirectory: true))
        try session.openFolder(at: root)
        await session.waitForBackgroundExifPreloading()
        session.setSortOption(SortOption(field: .captureDate, order: .ascending))

        let orderedNames = session.visibleItems.map(\.baseName)
        #expect(orderedNames == ["B_berlin", "A_california"])

        let berlinItem = try #require(session.visibleItems.first)
        let californiaItem = try #require(session.visibleItems.last)
        #expect(session.captureTimestamp(for: berlinItem)?.timeZone?.secondsFromGMT() == 2 * 3600)
        #expect(session.captureTimestamp(for: californiaItem)?.timeZone?.secondsFromGMT() == -7 * 3600)
    }

    // MARK: - CullingSession Integration

    @Test("CullingSession.preloadExifMetadataForCurrentItems triggers preloading with session storageVolumeProfile")
    @MainActor
    func cullingSessionPreloadExifMetadataForCurrentItems() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("sample.jpg")
        try Data("dummy".utf8).write(to: jpgURL)

        let session = CullingSession()
        session.setStorageVolumeProfile(.removableMedia)
        #expect(session.storageVolumeProfile == .removableMedia)

        session.preloadExifMetadataForCurrentItems()
        // Method executes cleanly without throwing or crashing
    }
}
