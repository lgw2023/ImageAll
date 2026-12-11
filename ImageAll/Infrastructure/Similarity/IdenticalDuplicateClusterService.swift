import Foundation
import GRDB

struct IdenticalDuplicateClusterService: IdenticalDuplicateScanPort {
    let database: CatalogDatabase

    func clusterIdenticalDuplicates(
        assetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> [IdenticalDuplicateCluster] {
        let assetKeys = Set(assetIDs).map { $0.uuidString.lowercased() }.sorted()
        guard !assetKeys.isEmpty else { return [] }

        var (clusters, records) = try database.pool.read { db in
            let originalVideo = mediaKind == .video ? try originalVideoClusters(db, assetKeys: assetKeys) : []
            return (originalVideo, try loadRecords(db, assetKeys: assetKeys, mediaKind: mediaKind))
        }

        var claimed = Set(clusters.flatMap(\.memberAssetIDs))

        // Video exact evidence comes only from the independent original-byte table.
        // Poster hashes below never enter the byte-identical lane.
        if mediaKind == .image {
            var bySHA: [Data: [UUID]] = [:]
            for record in records where record.digestOrigin == .verifiedOriginalBytes {
                bySHA[record.sha256, default: []].append(record.assetID)
            }
            for members in bySHA.values where members.count >= 2 {
                claimed.formUnion(members)
                clusters.append(
                    IdenticalDuplicateCluster(
                        kind: .byteIdentical,
                        memberAssetIDs: members,
                        representativeAssetID: members[0],
                        score: 0
                    )
                )
            }
        }

        // Perceptual duplicates among remaining assets. A dHash match only
        // produces a candidate; every pair in a deletion-grade cluster must
        // also pass normalized RGB and aspect-ratio verification.
        if !claimed.isEmpty { records.removeAll { claimed.contains($0.assetID) } }
        clusters += Self.perceptualClusters(records: records)
        return clusters.sorted(by: Self.clusterSort)
    }

    private func originalVideoClusters(_ db: Database, assetKeys: [String]) throws -> [IdenticalDuplicateCluster] {
        struct Key: Hashable { let digest: Data; let size: Int64 }
        var groups: [Key: [UUID]] = [:]
        for offset in stride(from: 0, to: assetKeys.count, by: 400) {
            try autoreleasepool {
                let batch = assetKeys[offset..<min(offset + 400, assetKeys.count)]
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let rows = try Row.fetchCursor(db, sql: """
                SELECT d.asset_id, d.sha256, d.size_bytes
                FROM asset_original_content_digest d
                JOIN asset a ON a.id = d.asset_id
                JOIN source s ON s.id = a.source_id
                JOIN file_fingerprint f ON f.asset_id = a.id
                WHERE a.id IN (\(placeholders)) AND a.media_kind = 'video'
                  AND a.locator_kind = 'file' AND a.locator_state = 'current'
                  AND a.availability = 'available' AND s.kind = 'folder' AND s.state = 'active'
                  AND d.content_revision = a.content_revision AND d.source_id = a.source_id
                  AND d.relative_path = a.relative_path AND d.size_bytes = f.size_bytes
                  AND d.modified_at_ns = f.modified_at_ns AND d.catalog_resource_id IS f.resource_id
                  AND d.provenance = ?
                UNION ALL
                SELECT d.asset_id, d.sha256, d.size_bytes
                FROM asset_photos_original_video_digest d
                JOIN asset a ON a.id = d.asset_id
                JOIN source s ON s.id = a.source_id
                WHERE a.id IN (\(placeholders)) AND a.media_kind = 'video'
                  AND a.locator_kind = 'photos' AND a.locator_state = 'current'
                  AND a.availability = 'available' AND s.kind = 'photos' AND s.state = 'active'
                  AND d.content_revision = a.content_revision AND d.source_id = a.source_id
                  AND d.photos_local_identifier = a.photos_local_identifier
                  AND d.status = 'verified' AND d.provenance = ?
                """, arguments: StatementArguments(
                    batch + [OriginalVideoDigestService.policy] + batch + [PhotosOriginalVideoDigestService.policy]))
                while let row = try rows.next() {
                    guard let id = UUID(uuidString: row["asset_id"]),
                          let digest: Data = row["sha256"], digest.count == 32 else { continue }
                    groups[Key(digest: digest, size: row["size_bytes"]), default: []].append(id)
                }
            }
        }
        return groups.values.compactMap { members in
            guard members.count > 1 else { return nil }
            let sorted = members.sorted { $0.uuidString.lowercased() < $1.uuidString.lowercased() }
            return IdenticalDuplicateCluster(kind: .byteIdentical, memberAssetIDs: sorted,
                representativeAssetID: sorted[0], score: 0)
        }
    }

    private static func clusterSort(_ lhs: IdenticalDuplicateCluster, _ rhs: IdenticalDuplicateCluster) -> Bool {
        if lhs.kind != rhs.kind {
            return lhs.kind == .byteIdentical
        }
        if lhs.memberAssetIDs.count != rhs.memberAssetIDs.count {
            return lhs.memberAssetIDs.count > rhs.memberAssetIDs.count
        }
        return lhs.representativeAssetID.uuidString.lowercased()
            < rhs.representativeAssetID.uuidString.lowercased()
    }

    private struct FingerprintRecord: Sendable {
        let assetID: UUID
        let sha256: Data
        let digestOrigin: AssetContentDigestOrigin
        let dHash: UInt64
        let verificationSignature: Data
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static func perceptualClusters(records: [FingerprintRecord]) -> [IdenticalDuplicateCluster] {
        guard records.count >= 2 else { return [] }
        let threshold = IdenticalDuplicatePolicy.perceptualDuplicateMaxHammingDistance
        let hashes = records.map(\.dHash)
        let widths = [13, 13, 13, 13, 12]
        let bands: [PerceptualHashBand]
        if records.count >= 512, records.count <= Int(UInt32.max), threshold < 2 * widths.count {
            bands = widths.enumerated().map { offset, width in
                PerceptualHashBand(hashes: hashes, shift: offset * 13, width: width)
            }
        } else {
            bands = []
        }

        let assigned = -2
        var visited = Array(repeating: -1, count: records.count)
        var candidates: [Int] = []
        var clusters: [IdenticalDuplicateCluster] = []
        for seed in records.indices where visited[seed] != assigned {
            var group = [seed]
            var score = 0
            func consider(_ candidateIndex: Int) {
                guard visited[candidateIndex] != assigned else { return }
                let candidate = records[candidateIndex]
                var maximumDistance = 0
                for index in group {
                    let member = records[index]
                    let distance = PerceptualImageHash.hammingDistance(member.dHash, candidate.dHash)
                    guard distance <= threshold,
                          PerceptualImageHash.verificationMatches(
                            leftSignature: member.verificationSignature,
                            leftWidth: member.pixelWidth,
                            leftHeight: member.pixelHeight,
                            rightSignature: candidate.verificationSignature,
                            rightWidth: candidate.pixelWidth,
                            rightHeight: candidate.pixelHeight
                          ) else { return }
                    maximumDistance = max(maximumDistance, distance)
                }
                visited[candidateIndex] = assigned
                group.append(candidateIndex)
                score = max(score, maximumDistance)
            }

            // A match within the distance threshold differs by at most one bit
            // in some band. Dense buckets use the same ordered linear scan.
            let hash = hashes[seed]
            let remaining = (seed + 1)..<records.count
            if !bands.isEmpty,
               bands.reduce(0, { $0 + $1.neighborCount(for: hash) }) <= remaining.count / 3
            {
                candidates.removeAll(keepingCapacity: true)
                for band in bands {
                    let key = band.key(for: hash)
                    for bit in -1..<band.width {
                        for offset in band.range(near: key, flipping: bit) {
                            let index = Int(band.positions[offset])
                            if index > seed, visited[index] != assigned, visited[index] != seed,
                               (hash ^ hashes[index]).nonzeroBitCount <= threshold
                            {
                                visited[index] = seed
                                candidates.append(index)
                            }
                        }
                    }
                }
                candidates.sort()
                for candidate in candidates { consider(candidate) }
            } else {
                for candidate in remaining where (hash ^ hashes[candidate]).nonzeroBitCount <= threshold {
                    consider(candidate)
                }
            }
            guard group.count > 1 else { continue }
            clusters.append(IdenticalDuplicateCluster(
                kind: .perceptualDuplicate,
                memberAssetIDs: group.map { records[$0].assetID },
                representativeAssetID: records[seed].assetID,
                score: score
            ))
        }
        return clusters
    }

    private struct PerceptualHashBand {
        let shift: Int
        let width: Int
        let positions: [UInt32]
        private let offsets: [Int]
        private let mask: UInt64

        init(hashes: [UInt64], shift: Int, width: Int) {
            self.shift = shift
            self.width = width
            let keyCount = 1 << width
            let mask = UInt64(keyCount - 1)
            var offsets = Array(repeating: 0, count: keyCount + 1)
            for hash in hashes {
                offsets[Int(hash >> shift & mask) + 1] += 1
            }
            for index in 1...keyCount { offsets[index] += offsets[index - 1] }
            var insertion = offsets
            var positions = Array(repeating: UInt32(0), count: hashes.count)
            for (index, hash) in hashes.enumerated() {
                let key = Int(hash >> shift & mask)
                positions[insertion[key]] = UInt32(index)
                insertion[key] += 1
            }
            self.mask = mask
            self.offsets = offsets
            self.positions = positions
        }

        func key(for hash: UInt64) -> Int { Int(hash >> shift & mask) }

        func range(near key: Int, flipping bit: Int) -> Range<Int> {
            let neighbor = bit < 0 ? key : key ^ (1 << bit)
            return offsets[neighbor]..<offsets[neighbor + 1]
        }

        func neighborCount(for hash: UInt64) -> Int {
            let key = key(for: hash)
            return (-1..<width).reduce(0) { $0 + range(near: key, flipping: $1).count }
        }
    }

    private func loadRecords(
        _ db: Database,
        assetKeys: [String],
        mediaKind: MediaKind
    ) throws -> [FingerprintRecord] {
        let algorithm = IdenticalDuplicatePolicy.perceptualAlgoVersion(for: mediaKind)
        var records: [FingerprintRecord] = []
        for offset in stride(from: 0, to: assetKeys.count, by: 512) {
            try autoreleasepool {
                let batch = assetKeys[offset..<min(offset + 512, assetKeys.count)]
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                    SELECT
                        p.asset_id,
                        p.content_sha256,
                        p.content_digest_origin,
                        p.perceptual_hash,
                        p.verification_signature,
                        p.pixel_width,
                        p.pixel_height
                    FROM asset_similarity_fingerprint p
                    JOIN asset a ON a.id = p.asset_id
                    WHERE p.asset_id IN (\(placeholders))
                      AND p.content_sha256 IS NOT NULL
                      AND p.verification_signature IS NOT NULL
                      AND p.pixel_width IS NOT NULL
                      AND p.pixel_height IS NOT NULL
                      AND p.algo_version = ?
                      AND p.content_revision = a.content_revision
                      AND a.media_kind = ?
                    ORDER BY p.asset_id
                    """,
                    arguments: StatementArguments(batch + [algorithm, mediaKind.rawValue])
                )
                while let row = try rows.next() {
                    guard let assetID = UUID(uuidString: row["asset_id"]),
                          let sha256: Data = row["content_sha256"],
                          sha256.count == 32,
                          let digestOrigin = AssetContentDigestOrigin(rawValue: row["content_digest_origin"]),
                          let perceptual: Data = row["perceptual_hash"],
                          let hashValue = PerceptualImageHash.decodeHash(perceptual),
                          let verification: Data = row["verification_signature"],
                          verification.count == 768,
                          let pixelWidth: Int = row["pixel_width"],
                          let pixelHeight: Int = row["pixel_height"],
                          pixelWidth > 0,
                          pixelHeight > 0
                    else { continue }
                    records.append(FingerprintRecord(
                        assetID: assetID,
                        sha256: sha256,
                        digestOrigin: digestOrigin,
                        dHash: hashValue,
                        verificationSignature: verification,
                        pixelWidth: pixelWidth,
                        pixelHeight: pixelHeight
                    ))
                }
            }
        }
        return records
    }
}
