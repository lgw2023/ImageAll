import Foundation

enum SimilarityVectorMath {
    static func l2PruningLimit(radius: Double) -> Double {
        // Leave room for rounding both the square and the final square root.
        let next = radius.nextUp
        return (next * next).nextUp
    }

    static func l2Distance(_ a: [Float], _ b: [Float], pruningLimit: Double = .infinity) -> Double? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        return a.withUnsafeBufferPointer { left in
            b.withUnsafeBufferPointer { right in
                guard let a = left.baseAddress, let b = right.baseAddress else { return nil }
                var sum = 0.0
                var index = 0
                while index < left.count {
                    let end = index + min(32, left.count - index)
                    while index < end {
                        let delta = Double(a[index] - b[index])
                        sum += delta * delta
                        index += 1
                    }
                    if sum > pruningLimit { return nil }
                }
                return sqrt(sum)
            }
        }
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        return a.withUnsafeBufferPointer { left in
            b.withUnsafeBufferPointer { right in
                guard let a = left.baseAddress, let b = right.baseAddress else { return nil }
                var dot = 0.0
                var normA = 0.0
                var normB = 0.0
                var index = 0
                while index < left.count {
                    let left = Double(a[index])
                    let right = Double(b[index])
                    guard left.isFinite, right.isFinite else { return nil }
                    dot += left * right
                    normA += left * left
                    normB += right * right
                    index += 1
                }
                guard normA > 0, normB > 0 else { return nil }
                return dot / (sqrt(normA) * sqrt(normB))
            }
        }
    }
}
