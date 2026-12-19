import Foundation
import Testing
@testable import Pickture

struct XMPConflictEngineTests {

    // MARK: - Three-Way Conflict Evaluation Matrix

    @Test("Each combination of unchanged, unilateral, converging and conflicting fields merges independently")
    func fieldMergeMatrix() {
        // Include clears to the default value as edits. A nil result denotes a conflict.
        func cases<T>(_ original: T, _ cleared: T, _ other: T) -> [(local: T, remote: T, result: T?)] {
            [
                (original, original, original),
                (cleared, original, cleared),
                (original, cleared, cleared),
                (cleared, cleared, cleared),
                (cleared, other, nil)
            ]
        }
        let original = CurationMetadata(starRating: 2, pickFlag: .picked, colorLabel: .red)
        let base = BaseSnapshot(metadata: original, fileDigest: "base")
        for rating in cases(original.starRating, .unrated, 5) {
            for flag in cases(original.pickFlag, .unflagged, .rejected) {
                for label in cases(original.colorLabel, .none, .blue) {
                    let local = CurationMetadata(starRating: rating.local, pickFlag: flag.local, colorLabel: label.local)
                    let remote = CurationMetadata(starRating: rating.remote, pickFlag: flag.remote, colorLabel: label.remote)
                    let result = XMPConflictEngine.evaluateThreeWay(
                        itemID: "photo", base: base, local: local, remote: remote, remoteDigestChanged: true
                    )
                    if let star = rating.result, let pick = flag.result, let color = label.result {
                        #expect(result == .cleanMerge(CurationMetadata(starRating: star, pickFlag: pick, colorLabel: color)))
                    } else if case .conflict(let conflict) = result {
                        #expect(conflict.starRatingDiff.isConflicted == (rating.result == nil))
                        #expect(conflict.pickFlagDiff.isConflicted == (flag.result == nil))
                        #expect(conflict.colorLabelDiff.isConflicted == (label.result == nil))
                    } else {
                        Issue.record("Expected conflict for \(local) vs \(remote)")
                    }
                }
            }
        }
    }

    @Test("Choosing disk cannot silently discard an edit that was local-only at review time")
    func newlyContestedFlagDuringDiskResolution() {
        let conflict = MetadataConflict(
            itemID: "photo", base: CurationMetadata(starRating: 1),
            local: CurationMetadata(starRating: 5, pickFlag: .picked),
            remote: CurationMetadata(starRating: 2)
        )
        #expect(throws: XMPConflictEngine.ReviewRequired.self) {
            try XMPConflictEngine.resolvedMetadata(
                conflict: conflict, strategy: .useRemote,
                latestRemote: CurationMetadata(starRating: 3, pickFlag: .rejected)
            )
        }
    }

    @Test("A custom rating remains reviewable when disk changes to the old local rating")
    func desktopMatchesOriginalLocalDuringCustomResolution() throws {
        let conflict = MetadataConflict(
            itemID: "photo", base: CurationMetadata(starRating: 1),
            local: CurationMetadata(starRating: 5), remote: CurationMetadata(starRating: 2)
        )
        let choice = CurationMetadata(starRating: 4)
        do {
            _ = try XMPConflictEngine.resolvedMetadata(
                conflict: conflict, strategy: .cherryPick(choice), latestRemote: conflict.local
            )
            Issue.record("Expected another review for the new disk rating")
        } catch {
            let updated = error.conflict
            #expect(updated.starRatingDiff.isConflicted)
            #expect(updated.local == choice)
            #expect(updated.remote == conflict.local)
            let confirmed = try XMPConflictEngine.resolvedMetadata(
                conflict: updated, strategy: .useLocal, latestRemote: updated.remote
            )
            #expect(confirmed == choice)
        }
    }

    @Test("Reviewing a newly disputed flag keeps an agreed custom rating")
    func agreedRatingSurvivesFlagReview() throws {
        let conflict = MetadataConflict(
            itemID: "photo", base: CurationMetadata(starRating: 1),
            local: CurationMetadata(starRating: 5, pickFlag: .picked), remote: CurationMetadata(starRating: 2)
        )
        let latest = CurationMetadata(starRating: 4, pickFlag: .rejected)
        do {
            _ = try XMPConflictEngine.resolvedMetadata(
                conflict: conflict, strategy: .cherryPick(CurationMetadata(starRating: 4)), latestRemote: latest
            )
            Issue.record("Expected another review for the flag")
        } catch {
            let updated = error.conflict
            #expect(!updated.starRatingDiff.isConflicted)
            #expect(updated.pickFlagDiff.isConflicted)
            let confirmed = try XMPConflictEngine.resolvedMetadata(
                conflict: updated, strategy: .useLocal, latestRemote: latest
            )
            #expect(confirmed == CurationMetadata(starRating: 4, pickFlag: .picked))
        }
    }

    @Test("A desktop edit matching the chosen value needs no further review")
    func diskMatchesCustomSelection() throws {
        let conflict = MetadataConflict(
            itemID: "photo", base: CurationMetadata(starRating: 1),
            local: CurationMetadata(starRating: 5), remote: CurationMetadata(starRating: 2)
        )
        let choice = CurationMetadata(starRating: 4)
        let bytes = try SidecarCodec.update(xmlData: nil, with: choice)
        let result = try XMPConflictEngine.resolve(
            conflict: conflict, strategy: .cherryPick(choice), latestRemoteXMLData: bytes
        )
        #expect(result.mergedMetadata == choice)
        #expect(result.mergedXMLData == bytes)
    }

    @Test("Use Remote takes the latest XML unchanged even if the original conflict is stale")
    func useRemoteAfterAnotherEdit() throws {
        let conflict = MetadataConflict(
            itemID: "photo", base: CurationMetadata(), local: CurationMetadata(starRating: 1),
            remote: CurationMetadata(starRating: 2)
        )
        let latest = CurationMetadata(starRating: 3, colorLabel: .green)
        let bytes = try SidecarCodec.update(xmlData: nil, with: latest)
        let result = try XMPConflictEngine.resolve(conflict: conflict, strategy: .useRemote, latestRemoteXMLData: bytes)
        #expect(result.mergedMetadata == latest)
        #expect(result.mergedXMLData == bytes)
    }

    @Test("XMPConflictEngine reports no conflict when remoteDigestChanged is false")
    func conflictEngineNoConflictWhenRemoteDigestUnchanged() {
        let baseMeta = CurationMetadata(starRating: 3, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-1")
        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .red)
        let remoteMeta = CurationMetadata(starRating: 3, pickFlag: .unflagged, colorLabel: .none)

        let conflict = XMPConflictEngine.evaluate(
            itemID: "item-1",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: false
        )
        #expect(conflict == nil)
    }

    @Test("XMPConflictEngine reports no conflict when remote curation equals base metadata even if remote digest changed externally")
    func conflictEngineNoConflictWhenRemoteCurationMatchesBase() {
        let baseMeta = CurationMetadata(starRating: 2, pickFlag: .unflagged, colorLabel: .blue)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-1")
        let localMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .blue)
        // Remote file had external develop edits (digest changed), but curation metadata is unchanged from base
        let remoteMeta = CurationMetadata(starRating: 2, pickFlag: .unflagged, colorLabel: .blue)

        let conflict = XMPConflictEngine.evaluate(
            itemID: "item-2",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )
        #expect(conflict == nil)
    }

    @Test("XMPConflictEngine reports no conflict when remote curation equals local curation")
    func conflictEngineNoConflictWhenRemoteMatchesLocal() {
        let baseMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-1")
        let localMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .green)
        let remoteMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .green)

        let conflict = XMPConflictEngine.evaluate(
            itemID: "item-3",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )
        #expect(conflict == nil)
    }

    @Test("XMPConflictEngine reports no conflict when local has no uncommitted changes (local == base)")
    func conflictEngineNoConflictWhenLocalEqualsBase() {
        let baseMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-1")
        // Local has not changed from base
        let localMeta = baseMeta
        // Remote was modified externally to 5 stars
        let remoteMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .red)

        let conflict = XMPConflictEngine.evaluate(
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )
        #expect(conflict == nil)
    }

    @Test("XMPConflictEngine raises structured MetadataConflict with per-field diffs when remote diverged from base and local")
    func conflictEngineDetectsFieldLevelConflict() {
        let baseMeta = CurationMetadata(starRating: 2, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-1")
        // Local: user picked item, gave 5 stars, labeled blue
        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .blue)
        // Remote: desktop user rejected item, gave 1 star, and labeled red
        let remoteMeta = CurationMetadata(starRating: 1, pickFlag: .rejected, colorLabel: .red)

        let conflict = XMPConflictEngine.evaluate(
            itemID: "item-4",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )

        let unwrapped = try! #require(conflict)
        #expect(unwrapped.itemID == "item-4")
        #expect(unwrapped.hasConflict == true)

        // StarRating diff
        #expect(unwrapped.starRatingDiff.base == 2)
        #expect(unwrapped.starRatingDiff.local == 5)
        #expect(unwrapped.starRatingDiff.remote == 1)
        #expect(unwrapped.starRatingDiff.isConflicted == true)

        // PickFlag diff
        #expect(unwrapped.pickFlagDiff.base == .unflagged)
        #expect(unwrapped.pickFlagDiff.local == .picked)
        #expect(unwrapped.pickFlagDiff.remote == .rejected)
        #expect(unwrapped.pickFlagDiff.isConflicted == true)

        // ColorLabel diff
        #expect(unwrapped.colorLabelDiff.base == ColorLabel.none)
        #expect(unwrapped.colorLabelDiff.local == ColorLabel.blue)
        #expect(unwrapped.colorLabelDiff.remote == ColorLabel.red)
        #expect(unwrapped.colorLabelDiff.isConflicted == true)
    }

    // MARK: - Conflict Resolution & Merging

    @Test("Resolve conflict with useLocal merges local curation into latest remote XML preserving desktop adjustments")
    func resolveConflictUseLocal() throws {
        let remoteXML = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            crs:Exposure2012="+1.20"
            crs:Temperature="4800"
            xmpDM:pick="-1"
            xmp:Rating="1"
            xmp:Label="Red"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let remoteData = Data(remoteXML.utf8)
        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .green)
        let remoteMeta = CurationMetadata(starRating: 1, pickFlag: .rejected, colorLabel: .red)
        let baseMeta = CurationMetadata(starRating: 0, pickFlag: .unflagged, colorLabel: .none)

        let conflict = MetadataConflict(
            itemID: "item-res-1",
            base: baseMeta,
            local: localMeta,
            remote: remoteMeta
        )

        let (mergedMeta, mergedData) = try XMPConflictEngine.resolve(
            conflict: conflict,
            strategy: .useLocal,
            latestRemoteXMLData: remoteData
        )

        #expect(mergedMeta == localMeta)

        let xmlString = String(decoding: mergedData, as: UTF8.self)
        // Desktop develop tags preserved
        #expect(xmlString.contains("crs:Exposure2012=\"+1.20\""))
        #expect(xmlString.contains("crs:Temperature=\"4800\""))
        // Local curation applied
        #expect(xmlString.contains("xmp:Rating=\"5\""))
        #expect(xmlString.contains("xmpDM:pick=\"1\""))
        #expect(xmlString.contains("xmp:Label=\"Green\""))
    }

    @Test("Resolve conflict with cherryPick merges selected fields into latest remote XML")
    func resolveConflictCherryPick() throws {
        let remoteXML = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            crs:Highlights2012="-50"
            xmpDM:pick="1"
            xmp:Rating="2"
            xmp:Label="Blue"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let remoteData = Data(remoteXML.utf8)
        let localMeta = CurationMetadata(starRating: 4, pickFlag: .unflagged, colorLabel: .purple)
        let remoteMeta = CurationMetadata(starRating: 2, pickFlag: .picked, colorLabel: .blue)
        let baseMeta = CurationMetadata(starRating: 0, pickFlag: .unflagged, colorLabel: .none)

        let conflict = MetadataConflict(
            itemID: "item-res-2",
            base: baseMeta,
            local: localMeta,
            remote: remoteMeta
        )

        // User cherry-picks: keep local rating (4), keep remote pick flag (.picked), select none for color label
        let cherryPickedMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .none)

        let (mergedMeta, mergedData) = try XMPConflictEngine.resolve(
            conflict: conflict,
            strategy: .cherryPick(cherryPickedMeta),
            latestRemoteXMLData: remoteData
        )

        #expect(mergedMeta == cherryPickedMeta)

        let xmlString = String(decoding: mergedData, as: UTF8.self)
        #expect(xmlString.contains("crs:Highlights2012=\"-50\""))
        #expect(xmlString.contains("xmp:Rating=\"4\""))
        #expect(xmlString.contains("xmpDM:pick=\"1\""))
        #expect(!xmlString.contains("xmp:Label=\"Blue\""))
        #expect(!xmlString.contains("xmp:Label=\"Purple\""))
    }

    @Test("Resolve conflict with useRemote retains remote curation and updates remote XML")
    func resolveConflictUseRemote() throws {
        let remoteXML = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            crs:Exposure2012="+0.50"
            xmpDM:pick="-1"
            xmp:Rating="1"
            xmp:Label="Red"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let remoteData = Data(remoteXML.utf8)
        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .green)
        let remoteMeta = CurationMetadata(starRating: 1, pickFlag: .rejected, colorLabel: .red)
        let baseMeta = CurationMetadata(starRating: 0, pickFlag: .unflagged, colorLabel: .none)

        let conflict = MetadataConflict(
            itemID: "item-res-3",
            base: baseMeta,
            local: localMeta,
            remote: remoteMeta
        )

        let (mergedMeta, mergedData) = try XMPConflictEngine.resolve(
            conflict: conflict,
            strategy: .useRemote,
            latestRemoteXMLData: remoteData
        )

        #expect(mergedMeta == remoteMeta)

        let xmlString = String(decoding: mergedData, as: UTF8.self)
        #expect(xmlString.contains("crs:Exposure2012=\"+0.50\""))
        #expect(xmlString.contains("xmp:Rating=\"1\""))
        #expect(xmlString.contains("xmpDM:pick=\"-1\""))
        #expect(xmlString.contains("xmp:Label=\"Red\""))
    }

    // MARK: - Three-Way Auto-Merge Evaluation (Spec #22)

    @Test("evaluateThreeWay auto-merges non-overlapping remote and local changes cleanly")
    func evaluateThreeWayAutoMergesDisjointEdits() {
        // Base: star 1, unflagged, none
        let baseMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-base")

        // Local changed: colorLabel to .green
        let localMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .green)

        // Remote changed: starRating to 5
        let remoteMeta = CurationMetadata(starRating: 5, pickFlag: .unflagged, colorLabel: .none)

        let result = XMPConflictEngine.evaluateThreeWay(
            itemID: "item-3way-1",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )

        guard case .cleanMerge(let merged) = result else {
            Issue.record("Expected cleanMerge, got \(result)")
            return
        }

        #expect(merged.starRating == 5) // from remote!
        #expect(merged.pickFlag == .unflagged)
        #expect(merged.colorLabel == .green) // from local!
    }

    @Test("evaluateThreeWay returns conflict when local and remote mutate the same field to different values")
    func evaluateThreeWayReturnsConflictOnConflictingField() {
        let baseMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-base")

        // Both local and remote changed starRating to different values
        let localMeta = CurationMetadata(starRating: 2, pickFlag: .unflagged, colorLabel: .none)
        let remoteMeta = CurationMetadata(starRating: 5, pickFlag: .unflagged, colorLabel: .none)

        let result = XMPConflictEngine.evaluateThreeWay(
            itemID: "item-3way-2",
            base: baseSnapshot,
            local: localMeta,
            remote: remoteMeta,
            remoteDigestChanged: true
        )

        guard case .conflict(let conflict) = result else {
            Issue.record("Expected conflict, got \(result)")
            return
        }

        #expect(conflict.itemID == "item-3way-2")
        #expect(conflict.starRatingDiff.isConflicted == true)
        #expect(conflict.colorLabelDiff.isConflicted == false)
    }

    @Test("evaluateThreeWay returns clean reset when remote file was deleted and local had no mutations")
    func evaluateThreeWayRemoteDeletionWithUnmodifiedLocal() {
        let baseMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .blue)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-deleted")

        let localMeta = baseMeta // No local changes

        let result = XMPConflictEngine.evaluateThreeWay(
            itemID: "item-3way-3",
            base: baseSnapshot,
            local: localMeta,
            remote: nil, // deleted!
            remoteDigestChanged: true
        )

        guard case .cleanMerge(let merged) = result else {
            Issue.record("Expected cleanMerge, got \(result)")
            return
        }

        #expect(merged == CurationMetadata()) // Clean reset!
    }

    @Test("evaluateThreeWay preserves local mutations when remote file was deleted and local has uncommitted mutations")
    func evaluateThreeWayRemoteDeletionWithLocalMutations() {
        let baseMeta = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseSnapshot = BaseSnapshot(metadata: baseMeta, fileDigest: "digest-deleted")

        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .red)

        let result = XMPConflictEngine.evaluateThreeWay(
            itemID: "item-3way-4",
            base: baseSnapshot,
            local: localMeta,
            remote: nil, // deleted!
            remoteDigestChanged: true
        )

        guard case .cleanMerge(let merged) = result else {
            Issue.record("Expected cleanMerge, got \(result)")
            return
        }

        #expect(merged == localMeta) // Local mutations recreated
    }
}
