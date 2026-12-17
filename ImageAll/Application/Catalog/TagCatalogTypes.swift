import Foundation

struct TagListItem: Sendable, Equatable, Identifiable {
    let id: UUID
    let displayName: String
    let state: TagState
    let groupID: UUID

    init(
        id: UUID,
        displayName: String,
        state: TagState,
        groupID: UUID = TagGroupSeed.other.id
    ) {
        self.id = id
        self.displayName = displayName
        self.state = state
        self.groupID = groupID
    }
}

struct TagGroupListItem: Sendable, Equatable, Identifiable {
    let id: UUID
    let displayName: String
    let sortOrder: Int
    let isSystem: Bool
}

enum TagPresetCatalog {
    static let starterDisplayNames = [
        "人像", "风景", "美食", "动物", "植物", "建筑", "旅行", "截图", "文档",
    ]
}

enum StandardOntologyCatalog {
    static let tinyCLIPScenes = StandardOntologyPackageInput(
        standardPackID: "imageall-tinyclip-scenes",
        standardPackRevision: "commons-v1",
        ontologyID: "imageall-standard-scenes",
        ontologyRevision: "ontology-v1",
        localeRevision: "zh-Hans-v1",
        manifestSHA256: "cb22649f01ae8477a1e6e0ddf9dce1898f21181d45328058661385aab9a35290",
        provider: "tinyclip-yfcc15m-scene",
        modelID: "wkcn/TinyCLIP-ViT-8M-16-Text-3M-YFCC15M",
        modelRevision: "a2a8c6eaa2549ad66eb7c31b85022bf58273a26c",
        preprocessingRevision: "tinyclip-clip-rgb224-v1",
        mappingRevision: "scene-map-v1",
        policyRevision: "commons-cal-v1",
        weightsSHA256: "4f202239d7720560c6eb4d7fadd042a553593df8c2180933c9e546623898227b",
        concepts: bundledSceneFixture.concepts,
        edges: bundledSceneFixture.edges
    )

    static func approvedPackage(
        for capability: StandardModelSuggestionCapability
    ) throws -> StandardOntologyPackageInput {
        let package = capability.target.standardPackID == tinyCLIPScenes.standardPackID
            ? tinyCLIPScenes : bundledSceneFixture
        guard capability == package.capability
        else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
        return package
    }


    static let bundledSceneFixture = StandardOntologyPackageInput(
        standardPackID: "imageall-public-fixture",
        standardPackRevision: "pack-v1",
        ontologyID: "imageall-public-fixture",
        ontologyRevision: "ontology-v1",
        localeRevision: "zh-Hans-v1",
        manifestSHA256: "dc7b0a9a8391978a56b7e55f97c1abc73fe9e9834f1c2dd16152fc13883bd873",
        provider: "rgb-linear",
        modelID: "imageall/fixture-scene-linear",
        modelRevision: "model-v1",
        preprocessingRevision: "rgb-channel-mean-v1",
        mappingRevision: "mapping-v1",
        policyRevision: "policy-v1",
        weightsSHA256: "4129427105a9392e02b5306b657a029f7d0034f05a10d1363254e5f3d579fce9",
        concepts: [
            StandardOntologyConceptInput(conceptID: "scene.environment", canonicalName: "环境"),
            StandardOntologyConceptInput(conceptID: "scene.outdoor", canonicalName: "户外"),
            StandardOntologyConceptInput(conceptID: "scene.water", canonicalName: "水域"),
        ],
        edges: [
            StandardOntologyEdgeInput(
                parentConceptID: "scene.environment",
                childConceptID: "scene.outdoor"
            ),
            StandardOntologyEdgeInput(
                parentConceptID: "scene.outdoor",
                childConceptID: "scene.water"
            ),
        ]
    )
}

struct TagPresetInstallResult: Sendable, Equatable {
    let createdTags: [TagListItem]
}

struct StandardOntologyConceptInput: Sendable, Equatable {
    let conceptID: String
    let canonicalName: String
}

struct StandardOntologyEdgeInput: Sendable, Equatable {
    let parentConceptID: String
    let childConceptID: String
}

struct StandardOntologyPackageInput: Sendable, Equatable {
    var capability: StandardModelSuggestionCapability {
        StandardModelSuggestionCapability(
            target: .init(standardPackID: standardPackID, standardPackRevision: standardPackRevision),
            manifestSHA256: manifestSHA256, ontologyID: ontologyID, ontologyRevision: ontologyRevision,
            provider: provider, modelID: modelID, modelRevision: modelRevision, preprocessingRevision: preprocessingRevision,
            mappingRevision: mappingRevision, policyRevision: policyRevision, weightsSHA256: weightsSHA256
        )
    }

    let standardPackID: String
    let standardPackRevision: String
    let ontologyID: String
    let ontologyRevision: String
    let localeRevision: String
    let manifestSHA256: String
    let provider: String
    let modelID: String
    let modelRevision: String
    let preprocessingRevision: String
    let mappingRevision: String
    let policyRevision: String
    let weightsSHA256: String
    let concepts: [StandardOntologyConceptInput]
    let edges: [StandardOntologyEdgeInput]
}

struct StandardOntologyInstallResult: Sendable, Equatable {
    let installedTags: [TagListItem]
    let wasAlreadyInstalled: Bool
}

enum StandardOntologyCatalogError: Error, Sendable, Equatable {
    case invalidPackage
    case conflictingPackage
    case persistenceFailure
}

struct TagSelectionAggregate: Sendable, Equatable {
    let tagID: UUID
    let acceptedCount: Int
    let rejectedCount: Int
    let unknownCount: Int
}

struct TagMutationPriorState: Sendable, Equatable {
    let assetID: UUID
    let priorState: TagDecisionQueryState
    /// Revision observed in the same transaction after the original command.
    let expectedRevision: Int64?

    init(assetID: UUID, priorState: TagDecisionQueryState, expectedRevision: Int64? = nil) {
        self.assetID = assetID
        self.priorState = priorState
        self.expectedRevision = expectedRevision
    }
}

struct TagMutationResult: Sendable, Equatable {
    let priorStates: [TagMutationPriorState]
}

struct TagCreateAndApplyResult: Sendable, Equatable {
    let tagID: UUID
    let displayName: String
    let normalizedName: String
    let priorStates: [TagMutationPriorState]

    func restoreSnapshot() -> TagMutationPriorStateSnapshot {
        TagMutationPriorStateSnapshot(tagID: tagID, priorStates: priorStates)
    }
}

struct TagMutationPriorStateSnapshot: Sendable, Equatable {
    let tagID: UUID
    let priorStates: [TagMutationPriorState]

    var isVersioned: Bool {
        !priorStates.isEmpty && priorStates.allSatisfy { $0.expectedRevision != nil }
    }
}
