import Foundation

nonisolated enum XMPConflictEngine {

    // MARK: - 3-Way Conflict Evaluation & Auto-Merge

    static func evaluateThreeWay(
        itemID: String = "",
        base: BaseSnapshot?,
        local: CurationMetadata,
        remote: CurationMetadata?,
        remoteDigestChanged: Bool
    ) -> ThreeWayMergeResult {
        // 1. If remote file has not changed on disk at all, no merge or conflict needed
        guard remoteDigestChanged else {
            return .noChange
        }

        // 2. If remote file was deleted on disk (remote == nil)
        guard let remote else {
            if let base, !base.fileDigest.isEmpty {
                if local == base.metadata {
                    // Local was not modified, remote deleted the file -> clean reset to default
                    return .cleanMerge(CurationMetadata())
                } else {
                    // Local was modified while remote deleted the file -> recreate with local mutations
                    return .cleanMerge(local)
                }
            } else {
                return .noChange
            }
        }

        return mergeFields(itemID: itemID, base: base?.metadata, local: local, remote: remote)
    }

    // Also used when the user edits the displayed values during an in-flight
    // write. In that case the ancestor is the submitted edit, not a disk file.
    static func mergeFields(
        itemID: String,
        base: CurationMetadata?,
        local: CurationMetadata,
        remote: CurationMetadata
    ) -> ThreeWayMergeResult {
        if local == remote || remote == base { return .cleanMerge(local) }
        if local == base { return .cleanMerge(remote) }

        let diff = MetadataConflict(itemID: itemID, base: base, local: local, remote: remote)
        guard !diff.hasConflict else { return .conflict(diff) }

        return .cleanMerge(CurationMetadata(
            starRating: remote.starRating == base?.starRating ? local.starRating : remote.starRating,
            pickFlag: remote.pickFlag == base?.pickFlag ? local.pickFlag : remote.pickFlag,
            colorLabel: remote.colorLabel == base?.colorLabel ? local.colorLabel : remote.colorLabel
        ))
    }

    static func evaluate(
        itemID: String = "",
        base: BaseSnapshot?,
        local: CurationMetadata,
        remote: CurationMetadata,
        remoteDigestChanged: Bool
    ) -> MetadataConflict? {
        let result = evaluateThreeWay(
            itemID: itemID,
            base: base,
            local: local,
            remote: remote,
            remoteDigestChanged: remoteDigestChanged
        )
        if case .conflict(let conflict) = result {
            return conflict
        }
        return nil
    }

    // MARK: - Conflict Resolution & Merging

    nonisolated struct ReviewRequired: Error {
        let conflict: MetadataConflict
    }

    static func resolvedMetadata(
        conflict: MetadataConflict,
        strategy: ConflictResolutionStrategy,
        latestRemote: CurationMetadata?
    ) throws(ReviewRequired) -> CurationMetadata {
        let latest = latestRemote ?? (strategy == .useRemote ? CurationMetadata() : conflict.local)
        let selection: CurationMetadata
        switch strategy {
        case .useLocal: selection = conflict.local
        case .useRemote: selection = latest
        case .cherryPick(let custom): selection = custom
        }

        if latestRemote != nil, latest != conflict.remote {
            // Keep an agreed choice through a second review. If disk now
            // matches the old local value, compare the actual custom choice.
            func pending<T>(_ diff: FieldDiff<T>, choice: T, latest: T) -> T {
                if diff.isConflicted, choice == latest || diff.local == latest {
                    return choice
                }
                if diff.local == diff.remote, diff.local != diff.base {
                    return latest
                }
                return diff.local
            }
            let local = CurationMetadata(
                starRating: pending(conflict.starRatingDiff, choice: selection.starRating, latest: latest.starRating),
                pickFlag: pending(conflict.pickFlagDiff, choice: selection.pickFlag, latest: latest.pickFlag),
                colorLabel: pending(conflict.colorLabelDiff, choice: selection.colorLabel, latest: latest.colorLabel)
            )
            let updated = MetadataConflict(itemID: conflict.itemID, base: conflict.base, local: local, remote: latest)

            func needsReview<T>(_ shown: FieldDiff<T>, _ current: FieldDiff<T>) -> Bool {
                current.isConflicted && shown.remote != current.remote
            }
            if needsReview(conflict.starRatingDiff, updated.starRatingDiff)
                || needsReview(conflict.pickFlagDiff, updated.pickFlagDiff)
                || needsReview(conflict.colorLabelDiff, updated.colorLabelDiff) {
                throw ReviewRequired(conflict: updated)
            }
        }

        func resolveField<T>(_ diff: FieldDiff<T>, selected: T, latest: T) -> T {
            if diff.isConflicted { return selected }
            if diff.local == diff.remote || diff.local == diff.base { return latest }
            return diff.local
        }

        return CurationMetadata(
            starRating: resolveField(conflict.starRatingDiff, selected: selection.starRating, latest: latest.starRating),
            pickFlag: resolveField(conflict.pickFlagDiff, selected: selection.pickFlag, latest: latest.pickFlag),
            colorLabel: resolveField(conflict.colorLabelDiff, selected: selection.colorLabel, latest: latest.colorLabel)
        )
    }

    static func resolve(
        conflict: MetadataConflict,
        strategy: ConflictResolutionStrategy,
        latestRemoteXMLData: Data
    ) throws -> (mergedMetadata: CurationMetadata, mergedXMLData: Data) {
        let latest = try SidecarCodec.parse(data: latestRemoteXMLData).curation
        let merged = try resolvedMetadata(conflict: conflict, strategy: strategy, latestRemote: latest)
        if merged == latest { return (merged, latestRemoteXMLData) }
        return (merged, try SidecarCodec.update(xmlData: latestRemoteXMLData, with: merged))
    }
}
