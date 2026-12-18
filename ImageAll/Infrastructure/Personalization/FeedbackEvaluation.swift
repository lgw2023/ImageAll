import Foundation
import GRDB

/// Retrospective comparison of two FeaturePrint KNN fits. No published model is loaded or changed.
struct FeedbackEvaluation: Sendable {
    struct Sample: Sendable {
        let id: UUID
        let updated: Int64
        let accepted: Bool
        let values: [Float]
    }
    struct Score: Equatable, Sendable {
        let hits: Int
        let evaluated: Int
        let suggestions: Int
    }
    struct Report: Sendable {
        let heldOut: Int
        let initialTraining: Int
        let finalTraining: Int
        let before: Score
        let after: Score
    }

    let database: CatalogDatabase
    let cache: any SyncFeatureVectorLoading

    func evaluate(tag: UUID) throws -> Report {
        let rows = try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                WITH recent AS (
                    SELECT asset.id, asset.content_revision, d.decision, d.updated_at_ms,
                           row_number() OVER (PARTITION BY d.decision ORDER BY d.updated_at_ms DESC, asset.id) AS n
                    FROM asset_tag_decision d
                    JOIN asset ON asset.id = d.asset_id JOIN source ON source.id = asset.source_id
                    JOIN tag ON tag.id = d.tag_id
                    WHERE d.tag_id = ? AND tag.state = 'active' AND d.decision IN ('accepted', 'rejected')
                      AND source.state = 'active' AND asset.media_kind = 'image' AND asset.availability = 'available'
                      AND \(GRDBAssetCatalogQueryRepository.inspectorVisibilitySQL)
                )
                SELECT * FROM recent WHERE n <= 96 ORDER BY updated_at_ms, id
                """, arguments: [tag.uuidString.lowercased()])
        }
        var samples = [Sample]()
        for row in rows {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: row["id"]),
                  let feature = try? cache.loadCachedSync(assetID: id),
                  feature.identity.contentRevision == row["content_revision"] as Int else { continue }
            try PersonalizedSuggestionScoringCore.validateIdentity(feature, assetID: id)
            samples.append(Sample(id: id, updated: row["updated_at_ms"], accepted: row["decision"] as String == "accepted",
                                  values: try PersonalizedSuggestionScoringCore.decode(feature)))
        }
        let threshold = try GRDBSuggestionThresholdRepository(database: database)
            .effectiveMinScore(tagID: tag, method: .featureKnn)
        return try Self.compare(samples, threshold: threshold)
    }

    static func compare(_ samples: [Sample], threshold: Double) throws -> Report {
        let positives = samples.filter(\.accepted)
        let negatives = samples.filter { !$0.accepted }
        guard min(positives.count, negatives.count) >= 4,
              Set(samples.map(\.id)).count == samples.count else { throw PersonalizedSuggestionError.insufficientSamples }
        guard let size = samples.first?.values.count, size > 0, samples.allSatisfy({ $0.values.count == size }) else {
            throw PersonalizedSuggestionError.inconsistentFeatureDimensions
        }
        // Fix a balanced test set by ID, independent of the decision time or score.
        let count = min(20, max(1, min(positives.count, negatives.count) / 3))
        func held(_ group: [Sample]) -> [Sample] {
            Array(group.sorted { $0.id.uuidString < $1.id.uuidString }.prefix(count))
        }
        let test = (held(positives) + held(negatives)).sorted { $0.id.uuidString < $1.id.uuidString }
        let excluded = Set(test.map(\.id))
        let pool = samples.filter { !excluded.contains($0.id) }.sorted {
            $0.updated == $1.updated ? $0.id.uuidString < $1.id.uuidString : $0.updated < $1.updated
        }
        guard let cutoff = Set(pool.map(\.updated)).sorted().dropLast().reversed().first(where: { time in
            let earlier = pool.filter { $0.updated <= time }
            return earlier.filter(\.accepted).count >= 2 && earlier.filter({ !$0.accepted }).count >= 2
                && pool.count - earlier.count >= max(1, pool.count / 4)
        }) else { throw PersonalizedSuggestionError.insufficientSamples }
        func evaluate(_ fit: [Sample]) -> (Int, Score) {
            let pos = fit.filter(\.accepted).suffix(12).map(\.values)
            let neg = fit.filter { !$0.accepted }.suffix(12).map(\.values)
            var ranked = [(score: Double, accepted: Bool)]()
            for sample in test {
                let score = PersonalizedSuggestionScoringCore.scoreCandidate(
                    candidateValues: sample.values, positiveSamples: pos, negativeSamples: neg,
                    neighborCount: min(3, pos.count, neg.count))
                if score > threshold { ranked.append((score, sample.accepted)) }
            }
            let top = ranked.sorted { $0.score > $1.score }.prefix(20)
            return (pos.count + neg.count, Score(hits: top.filter(\.accepted).count,
                                                 evaluated: top.count, suggestions: ranked.count))
        }
        let before = evaluate(pool.filter { $0.updated <= cutoff })
        let after = evaluate(pool)
        return Report(heldOut: test.count, initialTraining: before.0, finalTraining: after.0,
                      before: before.1, after: after.1)
    }
}
