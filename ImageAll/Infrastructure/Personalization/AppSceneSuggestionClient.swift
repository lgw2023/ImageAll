import CoreML
import CryptoKit
import Foundation
import ImageIO

/// Runs the single admitted scene package in-process. Both capability discovery and
/// prediction honor the user's current preference, including after enqueue.
actor AppSceneSuggestionClient: LocalModelSuggestionClient {
    static let preferenceKey = "model.tinyclip-scenes.enabled"
    // AppStorage observers must share the same defaults instance for live settings changes.
    nonisolated(unsafe) static let preferences: UserDefaults = {
        #if DEBUG
        if let root = ProcessInfo.processInfo.environment["IMAGEALL_DEVELOPMENT_ROOT"] {
            let scope = SHA256.hash(data: Data(root.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            if let isolated = UserDefaults(suiteName: "ImageAll.SceneReview." + scope) { return isolated }
        }
        #endif
        return .standard
    }()

    private let directory: URL
    private let isEnabled: @Sendable () -> Bool
    private var loaded: LoadedPackage?

    init(directory: URL, isEnabled: @escaping @Sendable () -> Bool = {
        AppSceneSuggestionClient.preferences.bool(forKey: AppSceneSuggestionClient.preferenceKey)
    }) {
        self.directory = directory
        self.isEnabled = isEnabled
    }

    private struct LoadedPackage {
        let model: MLModel
        let concepts: [String?]
        let thresholds: [String: Double]
    }

    private struct Manifest: Decodable {
        let file_sha256: [String: String]
        let conversion_sha256: [String: String]
    }

    private struct Mapping: Decodable {
        struct Entry: Decodable { let provider_label: String; let concept_id: String }
        let entries: [Entry]
    }

    private struct Policy: Decodable {
        struct Entry: Decodable { let concept_id: String; let suggest_at: Double; let auto_assign_at: Double? }
        let concepts: [Entry]
    }

    private func load() throws -> LoadedPackage {
        guard isEnabled() else {
            loaded = nil
            throw LocalModelSuggestionClientError.serviceUnavailable
        }
        if let loaded { return loaded }
        let catalog = StandardOntologyCatalog.tinyCLIPScenes
        let manifestFile = directory.appendingPathComponent("manifest.json")
        let bytes = try Data(contentsOf: manifestFile)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard hash == catalog.manifestSHA256 else { throw LocalModelSuggestionClientError.identityMismatch }
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(Manifest.self, from: bytes)
        let compiled = directory.appendingPathComponent("Scene.mlmodelc")
        for (name, expected) in manifest.file_sha256 where !name.hasPrefix("Scene.mlmodelc/") {
            guard try AppCoreMLEmbeddingService.sha256(of: directory.appendingPathComponent(name)) == expected
            else { throw LocalModelSuggestionClientError.identityMismatch }
        }
        guard try AppCoreMLEmbeddingService.directorySHA256(compiled) == manifest.conversion_sha256["Scene.mlmodelc"]
        else { throw LocalModelSuggestionClientError.identityMismatch }

        func read<T: Decodable>(_ type: T.Type, _ filename: String) throws -> T {
            try decoder.decode(type, from: Data(contentsOf: directory.appendingPathComponent(filename)))
        }
        let labels = try read([String].self, "labels.json")
        let mapping = try read(Mapping.self, "mapping.json")
        let policy = try read(Policy.self, "policy.json")
        guard labels.count == 365, policy.concepts.allSatisfy({ $0.auto_assign_at == nil })
        else { throw LocalModelSuggestionClientError.identityMismatch }
        let mapped = Dictionary(uniqueKeysWithValues: mapping.entries.map { ($0.provider_label, $0.concept_id) })
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let result = LoadedPackage(model: try MLModel(contentsOf: compiled, configuration: configuration),
                                   concepts: labels.map { mapped[$0] },
                                   thresholds: Dictionary(uniqueKeysWithValues: policy.concepts.map { ($0.concept_id, $0.suggest_at) }))
        loaded = result
        return result
    }

    func standardCapability() async throws -> StandardModelSuggestionCapabilityAvailability {
        guard isEnabled() else { loaded = nil; return .unavailable }
        _ = try load()
        return .available(StandardOntologyCatalog.tinyCLIPScenes.capability)
    }

    func suggestions(imageData: Data, requestID _: String, target: ModelSuggestionTarget) async throws -> [LocalModelSuggestion] {
        let identity = StandardOntologyCatalog.tinyCLIPScenes
        guard target == .standard(identity.capability.target) else { throw LocalModelSuggestionClientError.identityMismatch }
        let pack = try load()
        let input = try Self.input(for: imageData)
        let features = try MLDictionaryFeatureProvider(dictionary: ["pixels": MLFeatureValue(multiArray: input)])
        let prediction = try predict(pack.model, features)
        guard isEnabled() else { throw LocalModelSuggestionClientError.serviceUnavailable }
        guard let logits = prediction.featureValue(for: "logits")?.multiArrayValue, logits.count == pack.concepts.count
        else { throw LocalModelSuggestionClientError.invalidResponse }
        let values = (0..<logits.count).map { logits[$0].doubleValue }
        guard values.allSatisfy(\.isFinite), let maximum = values.max() else { throw LocalModelSuggestionClientError.invalidResponse }
        let exponentials = values.map { exp($0 - maximum) }
        let total = exponentials.reduce(0, +)
        var scores: [String: Double] = [:]
        for (weight, concept) in zip(exponentials, pack.concepts) {
            if let concept { scores[concept] = max(scores[concept] ?? 0, weight / total) }
        }
        return scores.compactMap { concept, score -> LocalModelSuggestion? in
            guard let threshold = pack.thresholds[concept], score >= threshold else { return nil }
            return LocalModelSuggestion(
                track: .standard, conceptID: concept, tagID: nil, score: score, recommendedState: .suggested,
                catalogScopeID: nil, bundleID: nil, bundleRevision: nil,
                standardPackID: identity.standardPackID, standardPackRevision: identity.standardPackRevision,
                provider: identity.provider, modelID: identity.modelID, modelRevision: identity.modelRevision,
                preprocessingRevision: identity.preprocessingRevision, elementCount: nil, labelVocabularyRevision: nil,
                weightsSHA256: nil, ontologyID: identity.ontologyID, ontologyRevision: identity.ontologyRevision,
                mappingRevision: identity.mappingRevision, policyRevision: identity.policyRevision
            )
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return (lhs.conceptID ?? "") < (rhs.conceptID ?? "")
        }
    }

    private func predict(_ model: MLModel, _ features: MLFeatureProvider) throws -> MLFeatureProvider {
        try model.prediction(from: features)
    }

    private static func input(for data: Data) throws -> MLMultiArray {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(w, h)
              ] as CFDictionary)
        else { throw LocalModelSuggestionClientError.invalidResponse }
        let side = 224
        // Resize the short edge, then take the same integer-centered crop as CLIP.
        // Pillow's bicubic resizer antialiases decreases in size and rounds to a byte
        // between separable passes. A single Core Graphics draw uses a different filter.
        let xSize = max(side, image.width * side / min(image.width, image.height))
        let ySize = max(side, image.height * side / min(image.width, image.height))
        let columns = Self.cropFilter(sourceSize: image.width, resizedSize: xSize, cropSize: side)
        let rows = Self.cropFilter(sourceSize: image.height, resizedSize: ySize, cropSize: side)
        var decoded = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try decoded.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw LocalModelSuggestionClientError.invalidResponse }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        var horizontal = [UInt8](repeating: 0, count: image.height * side * 3)
        for y in 0..<image.height {
            for (x, filter) in columns.enumerated() {
                let pixel = (y * image.width + filter.first) * 4
                let target = (y * side + x) * 3
                Self.filterRGB(decoded, start: pixel, stride: 4, weights: filter.weights, into: &horizontal, at: target)
            }
        }
        var pixels = [UInt8](repeating: 0, count: side * side * 3)
        for (y, filter) in rows.enumerated() {
            for x in 0..<side {
                Self.filterRGB(horizontal, start: (filter.first * side + x) * 3, stride: side * 3,
                               weights: filter.weights, into: &pixels, at: (y * side + x) * 3)
            }
        }
        let result = try MLMultiArray(shape: [1, 3, 224, 224], dataType: .float32)
        let mean: [Float] = [0.48145466, 0.4578275, 0.40821073]
        let std: [Float] = [0.26862954, 0.26130258, 0.27577711]
        let buffer = result.dataPointer.assumingMemoryBound(to: Float.self)
        let plane = side * side
        for channel in 0..<3 {
            for i in 0..<plane {
                buffer[channel * plane + i] = (Float(pixels[i * 3 + channel]) / 255 - mean[channel]) / std[channel]
            }
        }
        return result
    }
    private struct Filter {
        let first: Int
        let weights: [Int]
    }

    private static func cropFilter(sourceSize: Int, resizedSize: Int, cropSize: Int) -> [Filter] {
        let scale = Double(sourceSize) / Double(resizedSize)
        let width = max(1, scale)
        let offset = (resizedSize - cropSize) / 2
        return (0..<cropSize).map { index in
            let center = (Double(index + offset) + 0.5) * scale
            let first = max(0, Int(center - 2 * width + 0.5))
            let end = min(sourceSize, Int(center + 2 * width + 0.5))
            let factors = (first..<end).map { pixel -> Double in
                let d = abs((Double(pixel) + 0.5 - center) / width)
                if d < 1 { return ((1.5 * d - 2.5) * d) * d + 1 }
                if d < 2 { return ((-0.5 * d + 2.5) * d - 4) * d + 2 }
                return 0
            }
            let sum = factors.reduce(0, +)
            return Filter(first: first, weights: factors.map { Int(($0 / sum * 4_194_304).rounded()) })
        }
    }

    private static func filterRGB(_ input: [UInt8], start: Int, stride: Int, weights: [Int],
                                  into output: inout [UInt8], at destination: Int) {
        var red = 1 << 21
        var green = red
        var blue = red
        var pixel = start
        for weight in weights {
            red += weight * Int(input[pixel])
            green += weight * Int(input[pixel + 1])
            blue += weight * Int(input[pixel + 2])
            pixel += stride
        }
        output[destination] = UInt8(clamping: red >> 22)
        output[destination + 1] = UInt8(clamping: green >> 22)
        output[destination + 2] = UInt8(clamping: blue >> 22)
    }

}
