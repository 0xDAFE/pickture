import SwiftUI

#if os(macOS)
struct MacMediaInspector: ViewModifier {
    let session: CullingSession
    @State private var showsInfo = false

    func body(content: Content) -> some View {
        let available = session.viewMode == .filmstrip && !session.visibleItems.isEmpty
        content
            .focusedSceneValue(\.isMediaInfoPresented, available ? $showsInfo : nil)
            .inspector(isPresented: $showsInfo) {
                MediaInfoView(session: session, isPresented: $showsInfo)
            }
            .toolbar {
                if available {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Info", systemImage: showsInfo ? "info.circle.fill" : "info.circle") {
                            showsInfo.toggle()
                        }
                        .help("Show or hide Info (⌘I)")
                    }
                }
            }
            .onChange(of: available) { _, canInspect in
                if !canInspect { showsInfo = false }
            }
    }
}
#endif

/// Read-only presentation of information already held by the workspace.
struct MediaInfoView: View {
    let session: CullingSession
    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Info")
                    .font(.title2.bold())
                    #if os(macOS)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    #endif
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    isPresented = false
                } label: {
                    Text("Done")
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .keyboardShortcut(.cancelAction)
                .font(.body.weight(.semibold))
                #if os(macOS)
                .frame(minWidth: 44, minHeight: 44)
                #endif
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            List {
                if let item = session.selectedItem {
                    let _ = session.indexedExifCount
                    MediaFileSection(
                        item: item,
                        session: session,
                        capture: session.captureTimestamp(for: item)
                    )
                    CameraSection(
                        metadata: session.exifMetadata(for: item),
                        indexing: session.isExifPreloading
                    )
                    CurationInfoSection(
                        curation: session.curationMetadata(for: item),
                        syncState: session.syncState(for: item)
                    )
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            .foregroundStyle(Color(nsColor: .labelColor), Color(nsColor: .secondaryLabelColor))
            #endif
            .contentMargins(.top, 8, for: .scrollContent)
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .inspectorColumnWidth(min: 300, ideal: 340, max: 440)
    }
}

private struct MediaFileSection: View {
    let item: MediaItem
    let session: CullingSession
    let capture: CaptureTimestamp?
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var environmentTimeZone

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                if let pair = item.mediaPair {
                    Text(pair.rawFile.fileName)
                    Text(pair.rasterFile.fileName)
                } else {
                    Text(item.displayFileName)
                }
                if let folder = session.currentFolderURL?.lastPathComponent {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: "folder")
                            .accessibilityHidden(true)
                        Text(item.relativeDirectoryPath.isEmpty ? folder : "\(folder) / \(item.relativeDirectoryPath)")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
            .font(.headline)
            .textSelection(.enabled)

            if let capture {
                let effectiveTimeZone = capture.timeZone ?? environmentTimeZone
                Label {
                    Text(
                        capture.date.formatted(
                            CaptureDateDisplay.infoDateTimeFormat(
                                locale: locale,
                                calendar: calendar,
                                timeZone: effectiveTimeZone
                            )
                        )
                    )
                } icon: {
                    Image(systemName: "calendar")
                }
            }
            if item.hasRAWFile || (item.isStandaloneJPEG && session.storageVolumeProfile == .networkShare) {
                LabeledContent("Preview", value: session.previewRepresentation(for: item).titleText)
            }
        }
    }
}

private struct CameraSection: View {
    let metadata: ExifMetadata
    let indexing: Bool

    var body: some View {
        if metadata.cameraModel != nil || metadata.lensModel != nil || !settings.isEmpty {
            Section("Camera") {
                if let camera = metadata.cameraModel {
                    Label(camera, systemImage: "camera")
                }
                if let lens = metadata.lensModel {
                    Label(lens, systemImage: "camera.aperture")
                }
                if !settings.isEmpty {
                    Text(settings.joined(separator: "  ·  "))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } else if indexing {
            Section {
                HStack {
                    ProgressView()
                    Text("Reading camera details…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var settings: [String] {
        var result: [String] = []
        if let iso = metadata.isoSpeedRatings.first, iso > 0 {
            result.append("ISO \(iso)")
        }
        if let length = metadata.focalLength, length.isFinite, length > 0 {
            result.append("\(length.formatted(.number.precision(.fractionLength(0...1)))) mm")
        }
        if let aperture = metadata.fNumber, aperture.isFinite, aperture > 0 {
            result.append("ƒ/\(aperture.formatted(.number.precision(.fractionLength(0...1))))")
        }
        if let time = metadata.exposureTime, time.isFinite, time > 0 {
            if time < 0.5, (1 / time).isFinite {
                result.append("1/\((1 / time).rounded().formatted(.number.grouping(.never))) s")
            } else {
                result.append("\(time.formatted(.number.precision(.fractionLength(0...2)))) s")
            }
        }
        return result
    }
}

private struct CurationInfoSection: View {
    let curation: CurationMetadata
    let syncState: SyncState

    var body: some View {
        Section("Curation") {
            LabeledContent("Rating") {
                if curation.starRating.value > 0 {
                    Text(String(repeating: "★", count: curation.starRating.value))
                        #if os(macOS)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        #else
                        .foregroundStyle(.orange)
                        #endif
                        .accessibilityLabel("\(curation.starRating.value) stars")
                } else {
                    Text("Unrated")
                }
            }
            LabeledContent("Flag", value: curation.pickFlag.displayName)
            LabeledContent("Color Label") {
                HStack(spacing: 6) {
                    if curation.colorLabel != .none {
                        ColorLabelIndicatorView(label: curation.colorLabel)
                    }
                    Text(curation.colorLabel.displayName)
                }
            }
            LabeledContent("Sync Status", value: syncState.displayName)
        }
    }
}
