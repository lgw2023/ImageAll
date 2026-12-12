import Foundation
import GRDB

struct IdenticalDuplicateClusterService: IdenticalDuplicateScanPort {
    let database: CatalogDatabase

    func clusterIdenticalDuplicates(
        assetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> [IdenticalDuplicateCluster] {
        let assets = orderedSimilarityAssetIDs(assetIDs)
        guard !assets.isEmpty else { return [] }

        let (exact, records) = try database.pool.read { db -> ([IdenticalDuplicateCluster], PerceptualRecords) in
            // Video exact evidence comes only from the independent original-byte table.
            let exact: [IdenticalDuplicateCluster]
            switch mediaKind {
            case .image: exact = try originalImageClusters(db, assets: assets)
            case .video: exact = try originalVideoClusters(db, assets: assets)
            }
            if exact.reduce(0, { $0 + $1.memberAssetIDs.count }) == assets.count {
                return (exact, PerceptualRecords())
            }
            let claimed = Set(exact.lazy.flatMap(\.memberAssetIDs))
            return (exact, try loadRecords(db, assets: assets, excluding: claimed, mediaKind: mediaKind))
        }

        // Perceptual duplicates among remaining assets. A dHash match only
        // produces a candidate; every pair in a deletion-grade cluster must
        // also pass normalized RGB and aspect-ratio verification.
        return (exact + Self.perceptualClusters(records: records)).sorted(by: Self.clusterSort)
    }

    private struct ExactImageMembers {
        let first: UUID
        var matches: [UUID] = []

        mutating func include(_ assetID: UUID) {
            guard assetID != first else { return }
            if matches.isEmpty {
                matches = [first, assetID]
            } else {
                matches.append(assetID)
            }
        }
    }

    private func originalImageClusters(_ db: Database, assets: [UUID]) throws -> [IdenticalDuplicateCluster] {
        // Keep all 32 digest bytes in each key without retaining a separate Data allocation.
        typealias DigestKey = SIMD4<UInt64>
        var bySHA: [DigestKey: ExactImageMembers] = [:]
        for offset in stride(from: 0, to: assets.count, by: 512) {
            try autoreleasepool {
                let keys = assets[offset..<min(offset + 512, assets.count)].map { $0.uuidString.lowercased() }
                let rows = try fingerprintRows(db, keys: keys, mediaKind: .image, verifiedOriginalOnly: true)
                while let row = try rows.next() {
                    guard let assetID = UUID(uuidString: row["asset_id"]) else { continue }
                    let digest = try row.withUnsafeData(named: "content_sha256") { bytes -> DigestKey? in
                        guard let bytes, bytes.count == MemoryLayout<DigestKey>.size else { return nil }
                        return bytes.withUnsafeBytes { $0.loadUnaligned(as: DigestKey.self) }
                    }
                    guard let digest else { continue }
                    bySHA[digest, default: ExactImageMembers(first: assetID)].include(assetID)
                }
            }
        }
        return bySHA.values.compactMap { members in
            guard !members.matches.isEmpty else { return nil }
            return IdenticalDuplicateCluster(kind: .byteIdentical, memberAssetIDs: members.matches,
                representativeAssetID: members.first, score: 0)
        }
    }

    private func originalVideoClusters(_ db: Database, assets: [UUID]) throws -> [IdenticalDuplicateCluster] {
        struct Key: Hashable { let digest: Data; let size: Int64 }
        var groups: [Key: [UUID]] = [:]
        for offset in stride(from: 0, to: assets.count, by: 400) {
            try autoreleasepool {
                let batch = assets[offset..<min(offset + 400, assets.count)].map { $0.uuidString.lowercased() }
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
            let sorted = members.sorted()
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
        return lhs.representativeAssetID < rhs.representativeAssetID
    }

    private struct FingerprintRecord: Sendable {
        let assetID: UUID
        let dHash: UInt64
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private struct PerceptualRecords: Sendable {
        static let signatureSize = 768
        private static let recordsPerChunk = 64
        private(set) var records: [FingerprintRecord] = []
        private var signatures: [Data] = []

        mutating func append(_ record: FingerprintRecord, copying signature: Data) {
            // The SQLite buffer is valid only inside the cursor's access closure.
            signature.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                guard let start = bytes.baseAddress else { return }
                if records.count.isMultiple(of: Self.recordsPerChunk) {
                    signatures.append(Data(capacity: Self.recordsPerChunk * Self.signatureSize))
                }
                signatures[signatures.count - 1].append(start, count: bytes.count)
                records.append(record)
            }
        }

        func signature(at index: Int) -> Data {
            let chunk = signatures[index / Self.recordsPerChunk]
            let start = (index % Self.recordsPerChunk) * Self.signatureSize
            return chunk[start..<(start + Self.signatureSize)]
        }
    }

    private static func perceptualClusters(records input: PerceptualRecords) -> [IdenticalDuplicateCluster] {
        let records = input.records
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
                            leftSignature: input.signature(at: index),
                            leftWidth: member.pixelWidth,
                            leftHeight: member.pixelHeight,
                            rightSignature: input.signature(at: candidateIndex),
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
        private let offsets: [UInt32]
        private let mask: UInt64

        init(hashes: [UInt64], shift: Int, width: Int) {
            self.shift = shift
            self.width = width
            let keyCount = 1 << width
            let mask = UInt64(keyCount - 1)
            var offsets = Array(repeating: UInt32(0), count: keyCount + 1)
            for hash in hashes {
                offsets[Int(hash >> shift & mask) + 1] += 1
            }
            for index in 1...keyCount { offsets[index] += offsets[index - 1] }
            var insertion = offsets
            var positions = Array(repeating: UInt32(0), count: hashes.count)
            for (index, hash) in hashes.enumerated() {
                let key = Int(hash >> shift & mask)
                positions[Int(insertion[key])] = UInt32(index)
                insertion[key] += 1
            }
            self.mask = mask
            self.offsets = offsets
            self.positions = positions
        }

        func key(for hash: UInt64) -> Int { Int(hash >> shift & mask) }

        func range(near key: Int, flipping bit: Int) -> Range<Int> {
            let neighbor = bit < 0 ? key : key ^ (1 << bit)
            return Int(offsets[neighbor])..<Int(offsets[neighbor + 1])
        }

        func neighborCount(for hash: UInt64) -> Int {
            let key = key(for: hash)
            return (-1..<width).reduce(0) { $0 + range(near: key, flipping: $1).count }
        }
    }

    private func loadRecords(
        _ db: Database,
        assets: [UUID],
        excluding claimed: Set<UUID>,
        mediaKind: MediaKind
    ) throws -> PerceptualRecords {
        var records = PerceptualRecords()
        for offset in stride(from: 0, to: assets.count, by: 512) {
            try autoreleasepool {
                let keys = assets[offset..<min(offset + 512, assets.count)].lazy
                    .filter { !claimed.contains($0) }.map { $0.uuidString.lowercased() }
                guard !keys.isEmpty else { return }
                let rows = try fingerprintRows(db, keys: Array(keys), mediaKind: mediaKind, verifiedOriginalOnly: false)
                while let row = try rows.next() {
                    guard let assetID = UUID(uuidString: row["asset_id"]),
                          let perceptual: Data = row["perceptual_hash"],
                          let hashValue = PerceptualImageHash.decodeHash(perceptual),
                          let pixelWidth: Int = row["pixel_width"],
                          let pixelHeight: Int = row["pixel_height"],
                          pixelWidth > 0,
                          pixelHeight > 0
                    else { continue }
                    let record = FingerprintRecord(
                        assetID: assetID,
                        dHash: hashValue,
                        pixelWidth: pixelWidth,
                        pixelHeight: pixelHeight
                    )
                    try row.withUnsafeData(named: "verification_signature") { signature in
                        guard let signature, signature.count == PerceptualRecords.signatureSize else { return }
                        records.append(record, copying: signature)
                    }
                }
            }
        }
        return records
    }

    private func fingerprintRows(
        _ db: Database,
        keys: [String],
        mediaKind: MediaKind,
        verifiedOriginalOnly: Bool
    ) throws -> RowCursor {
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let fields = verifiedOriginalOnly
            ? "p.content_sha256"
            : "p.perceptual_hash, p.verification_signature, p.pixel_width, p.pixel_height"
        let verified = verifiedOriginalOnly ? "AND p.content_digest_origin = ?" : ""
        let algorithm = IdenticalDuplicatePolicy.perceptualAlgoVersion(for: mediaKind)
        var arguments = keys + [algorithm, mediaKind.rawValue]
        if verifiedOriginalOnly { arguments.append(AssetContentDigestOrigin.verifiedOriginalBytes.rawValue) }
        // Keep media_kind as a filter so SQLite walks the requested asset keys
        // in order without sorting rows containing verification signatures.
        return try Row.fetchCursor(db, sql: """
            SELECT p.asset_id, \(fields)
            FROM asset a
            CROSS JOIN asset_similarity_fingerprint p ON p.asset_id = a.id
            WHERE a.id IN (\(placeholders)) AND p.algo_version = ? AND +a.media_kind = ?
              AND p.content_revision = a.content_revision
              AND \(SimilarityFingerprintSQL.completedCondition)
              \(verified)
            ORDER BY a.id
            """, arguments: StatementArguments(arguments))
    }
}
