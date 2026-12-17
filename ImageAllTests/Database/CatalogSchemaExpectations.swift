import Foundation

enum CatalogSchemaExpectations {
    struct ColumnExpectation: Equatable {
        let name: String
        let type: String
        let notNull: Bool
        let defaultValue: String?
        let primaryKeyOrder: Int
    }

    struct ForeignKeyExpectation: Equatable {
        let from: String
        let toTable: String
        let to: String
        let onDelete: String
    }

    struct IndexKeyColumnExpectation: Equatable {
        let name: String
        let descending: Bool
        let collation: String
    }

    struct IndexKeyEntryExpectation: Equatable {
        let name: String?
        let descending: Bool
        let collation: String?
    }

    struct IndexExpectation: Equatable {
        let name: String
        let keyColumns: [IndexKeyColumnExpectation]
        let unique: Bool
        let partialPredicateSQL: String
        let orderedKeyEntries: [IndexKeyEntryExpectation]?
        let keyListSQL: String?

        init(
            name: String,
            keyColumns: [IndexKeyColumnExpectation],
            unique: Bool,
            partialPredicateSQL: String = "",
            orderedKeyEntries: [IndexKeyEntryExpectation]? = nil,
            keyListSQL: String? = nil
        ) {
            self.name = name
            self.keyColumns = keyColumns
            self.unique = unique
            self.partialPredicateSQL = partialPredicateSQL
            self.orderedKeyEntries = orderedKeyEntries
            self.keyListSQL = keyListSQL
        }
    }

    static let assetCurrentTimeEmptyMarkerExpression = """
        (CASE WHEN media_created_at_ms IS NOT NULL OR media_modified_at_ms IS NOT NULL THEN 0 ELSE 1 END)
        """

    static let assetCoalescedMediaTimeExpression = "coalesce(media_created_at_ms, media_modified_at_ms)"
    static let assetEmbeddedTimeEmptyMarkerExpression =
        "(CASE WHEN media_created_at_ms IS NOT NULL THEN 0 ELSE 1 END)"
    static let assetFileModifiedTimeEmptyMarkerExpression =
        "(CASE WHEN file_modified_at_ms IS NOT NULL THEN 0 ELSE 1 END)"

    static let infrastructureTables = [
        "asset_search",
        "asset_search_config",
        "asset_search_data",
        "asset_search_docsize",
        "asset_search_idx",
        "grdb_migrations",
        "sqlite_sequence",
    ]

    static let infrastructureTriggers = [
        "asset_search_after_delete",
        "asset_search_after_insert",
        "asset_search_after_update",
        "asset_tag_decision_revision_delete",
        "asset_tag_decision_revision_insert",
        "asset_tag_decision_revision_update",
        "personal_suggestion_tag_before_insert",
        "personal_tag_model_before_insert",
        "phone_library_no_mutation_insert",
        "phone_library_no_mutation_update",
    ]

    static let allowedSchemaObjectTypes = ["index", "table", "trigger"]

    static let businessTables = [
        "asset",
        "asset_favorite_state",
        "asset_location",
        "asset_original_content_digest",
        "asset_photos_original_video_digest",
        "asset_similarity_fingerprint",
        "asset_tag_decision",
        "asset_tag_decision_revision",
        "catalog_scope",
        "contextual_tag_feed",
        "contextual_tag_feed_evidence",
        "contextual_tag_feed_member",
        "derived_image_cache_entry",
        "feature",
        "file_fingerprint",
        "job",
        "library_slimming_cluster_review",
        "library_slimming_scan_member",
        "library_slimming_scan_result",
        "media_asset_binding",
        "media_asset_binding_event",
        "media_item",
        "media_replica",
        "migration_completion_receipt",
        "migration_import",
        "migration_import_apple_album_catalog",
        "migration_import_apple_album_member",
        "migration_import_collection",
        "migration_import_item",
        "migration_import_resource",
        "migration_import_tag_decision",
        "migration_import_validation",
        "migration_independent_backup",
        "migration_protected_location",
        "ontology_concept",
        "ontology_edge",
        "ontology_pack",
        "personal_prediction",
        "personal_suggestion_model",
        "personal_suggestion_tag",
        "phone_library_asset",
        "phone_library_member",
        "phone_library_publication",
        "phone_library_source",
        "phone_library_tag",
        "phone_tag_alias",
        "phone_tag_alias_event",
        "phone_tag_mac_application_event",
        "phone_tag_mac_outbound_intent",
        "photos_original_cache_entry",
        "place",
        "prediction",
        "recycle_entry",
        "source",
        "source_folder",
        "source_mutation_authorization",
        "source_similarity_bucket_member",
        "source_similarity_index",
        "standard_model_revision",
        "standard_prediction",
        "standard_tag_binding",
        "suggestion_score_threshold_default",
        "suggestion_score_threshold_override",
        "tag",
        "tag_group",
        "tag_model",
        "tag_model_revision",
        "tag_model_sample",
        "tag_place_binding",
        "tag_place_candidate",
        "training_run",
        "training_run_sample",
        "video_analysis_feature",
        "video_analysis_frame",
    ]

    static let businessIndexes = [
        "asset_current_file_locator_uq",
        "asset_current_embedded_time_desc_idx",
        "asset_current_embedded_time_idx",
        "asset_current_file_modified_time_desc_idx",
        "asset_current_file_modified_time_idx",
        "asset_current_file_name_idx",
        "asset_current_file_name_all_idx",
        "asset_current_photos_locator_uq",
        "asset_current_source_media_time_desc_idx",
        "asset_current_source_time_idx",
        "asset_current_time_desc_idx",
        "asset_current_time_idx",
        "asset_favorite_state_favorite_idx",
        "asset_favorite_state_pending_idx",
        "asset_generation_missing_idx",
        "asset_current_media_kind_idx",
        "asset_location_coordinate_idx",
        "asset_similarity_fingerprint_hash_idx",
        "asset_similarity_fingerprint_exact_idx",
        "asset_source_availability_idx",
        "contextual_tag_feed_anchor_idx",
        "contextual_tag_feed_pending_idx",
        "decision_tag_idx",
        "derived_image_cache_key_uq",
        "derived_image_cache_lru_idx",
        "feature_cache_key_uq",
        "file_fingerprint_resource_id_idx",
        "file_fingerprint_sha256_idx",
        "job_active_coalescing_uq",
        "job_queue_idx",
        "library_slimming_cluster_review_queue_idx",
        "migration_import_item_batch_idx",
        "personal_prediction_review_rank_idx",
        "prediction_review_rank_idx",
        "recycle_entry_active_asset_uq",
        "recycle_entry_purge_due_idx",
        "source_similarity_bucket_lookup_idx",
        "source_similarity_cluster_lookup_idx",
        "source_folder_parent_name_idx",
        "standard_prediction_review_rank_idx",
        "tag_group_id_idx",
        "tag_group_name_uq",
        "tag_group_sort_idx",
        "tag_model_sample_feature_idx",
        "tag_normalized_name_uq",
        "tag_place_binding_status_idx",
        "training_run_method_created_idx",
        "training_run_media_kind_method_created_idx",
        "training_run_sample_asset_idx",
        "training_run_state_created_idx",
        "idx_original_content_digest_sha",
        "idx_photos_original_video_digest_sha",
        "idx_video_analysis_frame_age",
        "media_asset_binding_event_pair_idx",
        "media_replica_media_idx",
        "migration_completion_receipt_batch_idx",
        "migration_import_apple_album_item_idx",
        "migration_import_item_replica_fk_idx",
        "migration_import_validation_batch_idx",
        "migration_independent_backup_batch",
        "phone_library_member_asset",
        "phone_tag_alias_event_scope_idx",
        "phone_tag_mac_application_event_asset_idx",
        "phone_tag_mac_outbound_intent_asset_idx",
    ]

    static let columnsByTable: [String: [ColumnExpectation]] = [
        "asset_favorite_state": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "desired_value", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_observed_value", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sync_status", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "intent_revision", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "requested_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_observed_modified_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_write_modified_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "last_error_code", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "catalog_scope": [
            .init(name: "singleton", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "scope_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "ontology_pack": [
            .init(name: "standard_pack_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "standard_pack_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "ontology_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "ontology_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "locale_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "manifest_sha256", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: "'active'", primaryKeyOrder: 0),
            .init(name: "installed_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "ontology_concept": [
            .init(name: "ontology_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "ontology_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "concept_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "canonical_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "normalized_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "ontology_edge": [
            .init(name: "ontology_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "ontology_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "parent_concept_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "child_concept_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
        ],
        "standard_model_revision": [
            .init(name: "standard_pack_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "standard_pack_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "model_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "preprocessing_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "mapping_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "policy_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "weights_sha256", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "standard_tag_binding": [
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "ontology_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "ontology_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "concept_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "standard_prediction": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "standard_pack_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "standard_pack_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "score", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "recommended_state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "derived_from_concept_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "suggestion_score_threshold_default": [
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "min_score", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "suggestion_score_threshold_override": [
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "min_score", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "personal_suggestion_model": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "catalog_scope_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "bundle_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "bundle_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "model_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "model_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "preprocessing_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "element_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "label_vocabulary_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "weights_sha256", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "policy_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "activated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "published_run_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "personal_suggestion_tag": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
        ],
        "personal_prediction": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 5),
            .init(name: "score", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "training_run": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "method", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "started_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "finished_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "catalog_scope_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "job_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sample_summary_json", type: "TEXT", notNull: true, defaultValue: "'{}'", primaryKeyOrder: 0),
            .init(name: "sample_manifest_sha256", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "config_json", type: "TEXT", notNull: true, defaultValue: "'{}'", primaryKeyOrder: 0),
            .init(name: "metrics_json", type: "TEXT", notNull: true, defaultValue: "'{}'", primaryKeyOrder: 0),
            .init(name: "artifact_kind", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "artifact_ref", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "artifact_sha256", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "result_summary_json", type: "TEXT", notNull: true, defaultValue: "'{}'", primaryKeyOrder: 0),
            .init(name: "error_code", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "tag_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 0),
        ],
        "training_run_sample": [
            .init(name: "training_run_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
            .init(name: "role", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "rank", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "source": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "display_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "bookmark", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sync_cursor", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "scan_generation", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "dirty_epoch", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: "'active'", primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "source_folder": [
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "relative_path", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "parent_relative_path", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "source_ordinal", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
        ],
        "contextual_tag_feed": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "anchor_asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "group_key", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "policy_revision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: "'pending'", primaryKeyOrder: 0),
            .init(name: "revision", type: "INTEGER", notNull: true, defaultValue: "1", primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "processed_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "contextual_tag_feed_member": [
            .init(name: "feed_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "role", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "rank", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "evidence_mask", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "contextual_tag_feed_evidence": [
            .init(name: "feed_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "strength", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "delta_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "distance_m", type: "REAL", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sequence_offset", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "provenance", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "source_mutation_authorization": [
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "bookmark", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "asset": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "locator_kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "relative_path", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_local_identifier", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "locator_state", type: "TEXT", notNull: true, defaultValue: "'current'", primaryKeyOrder: 0),
            .init(name: "media_type", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "width", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "height", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "media_created_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "media_modified_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: "1", primaryKeyOrder: 0),
            .init(name: "last_seen_generation", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "availability", type: "TEXT", notNull: true, defaultValue: "'available'", primaryKeyOrder: 0),
            .init(name: "record_created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "record_updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "file_name", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 0),
            .init(name: "duration_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "file_modified_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "video_metadata_version", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "video_technical_metadata_json", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "asset_location": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "latitude", type: "REAL", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "longitude", type: "REAL", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "altitude_m", type: "REAL", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "source_kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "place_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "place": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "canonical_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "subtitle", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "latitude", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "longitude", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_place_binding": [
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "place_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "status", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "resolver_version", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "resolved_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_place_candidate": [
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "place_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "rank", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "file_fingerprint": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "size_bytes", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "modified_at_ns", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "resource_id", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sha256", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "asset_similarity_fingerprint": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "algo_version", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "perceptual_hash", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "content_sha256", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "verification_signature", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "pixel_width", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "pixel_height", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(
                name: "content_digest_origin",
                type: "TEXT",
                notNull: true,
                defaultValue: "'unverifiedLegacy'",
                primaryKeyOrder: 0
            ),
        ],
        "photos_original_cache_entry": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_local_identifier", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "object_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "media_type", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "byte_size", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "encoded_sha256", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "library_slimming_scan_member": [
            .init(name: "job_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "ordinal", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "is_seed", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
        ],
        "library_slimming_scan_result": [
            .init(name: "job_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "result_json", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "library_slimming_cluster_review": [
            .init(name: "job_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "cluster_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "disposition", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "source_similarity_index": [
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "policy_version", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "feature_print_provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "feature_print_request_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "feature_print_preprocessing_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "feature_print_max_l2", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "lsh_bit_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "lsh_planes_json", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "asset_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "indexed_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "cluster_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "pending_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "job_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "built_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "last_error", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "source_similarity_bucket_member": [
            .init(name: "source_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "bucket_key", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "cluster_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "normalized_name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: "'active'", primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "group_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_group": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "name", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sort_order", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "is_system", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "asset_tag_decision": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "decision", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "job": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "payload_version", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "payload", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "source_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "coalescing_key", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "checkpoint_version", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "checkpoint", type: "BLOB", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "scan_generation", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "started_dirty_epoch", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: "'pending'", primaryKeyOrder: 0),
            .init(name: "control_request", type: "TEXT", notNull: true, defaultValue: "'none'", primaryKeyOrder: 0),
            .init(name: "priority", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "attempts", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "max_attempts", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "not_before_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "lease_owner", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "lease_expires_at_ms", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "progress_completed", type: "INTEGER", notNull: true, defaultValue: "0", primaryKeyOrder: 0),
            .init(name: "progress_total", type: "INTEGER", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "last_error_code", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "last_error_message", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "derived_image_cache_entry": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "representation_version", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "variant", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "storage_format", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "pixel_width", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "pixel_height", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "byte_size", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "encoded_sha256", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "last_accessed_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "feature": [
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "request_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "preprocessing_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 5),
            .init(name: "element_type", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "element_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "byte_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "vector_sha256", type: "BLOB", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "cache_key", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_model_revision": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "request_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "preprocessing_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "threshold", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "positive_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "negative_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "neighbor_count", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "sample_budget_per_role", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_model_sample": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "model_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "role", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "rank", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "provider", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "request_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "preprocessing_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "tag_model": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "current_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "prediction": [
            .init(name: "media_kind", type: "TEXT", notNull: true, defaultValue: "'image'", primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 2),
            .init(name: "tag_id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 3),
            .init(name: "content_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 4),
            .init(name: "model_revision", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 5),
            .init(name: "score", type: "REAL", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "video_evidence_json", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
        ],
        "recycle_entry": [
            .init(name: "id", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 1),
            .init(name: "asset_id", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "source_kind", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "trashed_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "purge_after_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "state", type: "TEXT", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "quarantine_relative_path", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "original_relative_path", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "photos_local_identifier", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "error_code", type: "TEXT", notNull: false, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "created_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
            .init(name: "updated_at_ms", type: "INTEGER", notNull: true, defaultValue: nil, primaryKeyOrder: 0),
        ],
    ]

    static let foreignKeysByTable: [String: [ForeignKeyExpectation]] = [
        "asset_favorite_state": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "source": [],
        "source_folder": [
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "CASCADE"),
        ],
        "contextual_tag_feed": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
            .init(from: "anchor_asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "CASCADE"),
        ],
        "contextual_tag_feed_member": [
            .init(from: "feed_id", toTable: "contextual_tag_feed", to: "id", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "contextual_tag_feed_evidence": [
            .init(from: "feed_id", toTable: "contextual_tag_feed_member", to: "feed_id", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "contextual_tag_feed_member", to: "asset_id", onDelete: "CASCADE"),
        ],
        "source_mutation_authorization": [
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "CASCADE"),
        ],
        "ontology_pack": [],
        "ontology_concept": [
            .init(from: "ontology_id", toTable: "ontology_pack", to: "ontology_id", onDelete: "RESTRICT"),
            .init(from: "ontology_revision", toTable: "ontology_pack", to: "ontology_revision", onDelete: "RESTRICT"),
        ],
        "ontology_edge": [
            .init(from: "ontology_id", toTable: "ontology_concept", to: "ontology_id", onDelete: "RESTRICT"),
            .init(from: "ontology_revision", toTable: "ontology_concept", to: "ontology_revision", onDelete: "RESTRICT"),
            .init(from: "parent_concept_id", toTable: "ontology_concept", to: "concept_id", onDelete: "RESTRICT"),
            .init(from: "ontology_id", toTable: "ontology_concept", to: "ontology_id", onDelete: "RESTRICT"),
            .init(from: "ontology_revision", toTable: "ontology_concept", to: "ontology_revision", onDelete: "RESTRICT"),
            .init(from: "child_concept_id", toTable: "ontology_concept", to: "concept_id", onDelete: "RESTRICT"),
        ],
        "standard_model_revision": [
            .init(from: "standard_pack_id", toTable: "ontology_pack", to: "standard_pack_id", onDelete: "RESTRICT"),
            .init(from: "standard_pack_revision", toTable: "ontology_pack", to: "standard_pack_revision", onDelete: "RESTRICT"),
        ],
        "standard_tag_binding": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "RESTRICT"),
            .init(from: "ontology_id", toTable: "ontology_concept", to: "ontology_id", onDelete: "RESTRICT"),
            .init(from: "ontology_revision", toTable: "ontology_concept", to: "ontology_revision", onDelete: "RESTRICT"),
            .init(from: "concept_id", toTable: "ontology_concept", to: "concept_id", onDelete: "RESTRICT"),
        ],
        "standard_prediction": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "tag_id", toTable: "standard_tag_binding", to: "tag_id", onDelete: "CASCADE"),
            .init(from: "standard_pack_id", toTable: "standard_model_revision", to: "standard_pack_id", onDelete: "CASCADE"),
            .init(from: "standard_pack_revision", toTable: "standard_model_revision", to: "standard_pack_revision", onDelete: "CASCADE"),
        ],
        "suggestion_score_threshold_default": [],
        "suggestion_score_threshold_override": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
        ],
        "personal_suggestion_model": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
            .init(from: "catalog_scope_id", toTable: "catalog_scope", to: "scope_id", onDelete: "CASCADE"),
            .init(from: "published_run_id", toTable: "training_run", to: "id", onDelete: "SET NULL"),
        ],
        "personal_suggestion_tag": [
            .init(from: "media_kind", toTable: "personal_suggestion_model", to: "media_kind", onDelete: "CASCADE"),
            .init(from: "method", toTable: "personal_suggestion_model", to: "method", onDelete: "CASCADE"),
            .init(from: "tag_id", toTable: "personal_suggestion_model", to: "tag_id", onDelete: "CASCADE"),
        ],
        "personal_prediction": [
            .init(from: "media_kind", toTable: "personal_suggestion_tag", to: "media_kind", onDelete: "CASCADE"),
            .init(from: "method", toTable: "personal_suggestion_tag", to: "method", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "tag_id", toTable: "personal_suggestion_tag", to: "tag_id", onDelete: "CASCADE"),
        ],
        "training_run": [
            .init(from: "catalog_scope_id", toTable: "catalog_scope", to: "scope_id", onDelete: "CASCADE"),
            .init(from: "job_id", toTable: "job", to: "id", onDelete: "SET NULL"),
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "SET NULL"),
        ],
        "training_run_sample": [
            .init(from: "training_run_id", toTable: "training_run", to: "id", onDelete: "CASCADE"),
        ],
        "asset": [
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "RESTRICT"),
        ],
        "asset_location": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "place_id", toTable: "place", to: "id", onDelete: "RESTRICT"),
        ],
        "place": [],
        "tag_place_binding": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
            .init(from: "place_id", toTable: "place", to: "id", onDelete: "RESTRICT"),
        ],
        "tag_place_candidate": [
            .init(from: "tag_id", toTable: "tag_place_binding", to: "tag_id", onDelete: "CASCADE"),
            .init(from: "place_id", toTable: "place", to: "id", onDelete: "RESTRICT"),
        ],
        "derived_image_cache_entry": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "feature": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "file_fingerprint": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "asset_similarity_fingerprint": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "tag": [
            .init(from: "group_id", toTable: "tag_group", to: "id", onDelete: "RESTRICT"),
        ],
        "tag_group": [],
        "asset_tag_decision": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "RESTRICT"),
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "RESTRICT"),
        ],
        "job": [
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "SET NULL"),
        ],
        "tag_model_revision": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
        ],
        "tag_model_sample": [
            .init(from: "media_kind", toTable: "tag_model_revision", to: "media_kind", onDelete: "CASCADE"),
            .init(from: "tag_id", toTable: "tag_model_revision", to: "tag_id", onDelete: "CASCADE"),
            .init(from: "model_revision", toTable: "tag_model_revision", to: "revision", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "feature", to: "asset_id", onDelete: "CASCADE"),
            .init(from: "provider", toTable: "feature", to: "provider", onDelete: "CASCADE"),
            .init(from: "request_revision", toTable: "feature", to: "request_revision", onDelete: "CASCADE"),
            .init(from: "preprocessing_revision", toTable: "feature", to: "preprocessing_revision", onDelete: "CASCADE"),
            .init(from: "content_revision", toTable: "feature", to: "content_revision", onDelete: "CASCADE"),
        ],
        "tag_model": [
            .init(from: "tag_id", toTable: "tag", to: "id", onDelete: "CASCADE"),
            .init(from: "media_kind", toTable: "tag_model_revision", to: "media_kind", onDelete: "RESTRICT"),
            .init(from: "tag_id", toTable: "tag_model_revision", to: "tag_id", onDelete: "RESTRICT"),
            .init(from: "current_revision", toTable: "tag_model_revision", to: "revision", onDelete: "RESTRICT"),
        ],
        "prediction": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
            .init(from: "media_kind", toTable: "tag_model_revision", to: "media_kind", onDelete: "CASCADE"),
            .init(from: "tag_id", toTable: "tag_model_revision", to: "tag_id", onDelete: "CASCADE"),
            .init(from: "model_revision", toTable: "tag_model_revision", to: "revision", onDelete: "CASCADE"),
        ],
        "recycle_entry": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "SET NULL"),
        ],
        "photos_original_cache_entry": [
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "library_slimming_scan_member": [
            .init(from: "job_id", toTable: "job", to: "id", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
        "library_slimming_scan_result": [
            .init(from: "job_id", toTable: "job", to: "id", onDelete: "CASCADE"),
        ],
        "library_slimming_cluster_review": [
            .init(from: "job_id", toTable: "job", to: "id", onDelete: "CASCADE"),
        ],
        "source_similarity_index": [
            .init(from: "source_id", toTable: "source", to: "id", onDelete: "CASCADE"),
            .init(from: "job_id", toTable: "job", to: "id", onDelete: "SET NULL"),
        ],
        "source_similarity_bucket_member": [
            .init(from: "source_id", toTable: "source_similarity_index", to: "source_id", onDelete: "CASCADE"),
            .init(from: "media_kind", toTable: "source_similarity_index", to: "media_kind", onDelete: "CASCADE"),
            .init(from: "asset_id", toTable: "asset", to: "id", onDelete: "CASCADE"),
        ],
    ]

    static let indexTableByName: [String: String] = [
        "asset_favorite_state_favorite_idx": "asset_favorite_state",
        "asset_favorite_state_pending_idx": "asset_favorite_state",
        "asset_current_file_locator_uq": "asset",
        "asset_current_embedded_time_desc_idx": "asset",
        "asset_current_embedded_time_idx": "asset",
        "asset_current_file_modified_time_desc_idx": "asset",
        "asset_current_file_modified_time_idx": "asset",
        "asset_current_file_name_idx": "asset",
        "asset_current_file_name_all_idx": "asset",
        "asset_current_photos_locator_uq": "asset",
        "asset_current_source_media_time_desc_idx": "asset",
        "asset_current_source_time_idx": "asset",
        "asset_current_time_desc_idx": "asset",
        "asset_current_time_idx": "asset",
        "asset_generation_missing_idx": "asset",
        "asset_current_media_kind_idx": "asset",
        "asset_location_coordinate_idx": "asset_location",
        "tag_place_binding_status_idx": "tag_place_binding",
        "asset_similarity_fingerprint_hash_idx": "asset_similarity_fingerprint",
        "asset_similarity_fingerprint_exact_idx": "asset_similarity_fingerprint",
        "asset_source_availability_idx": "asset",
        "contextual_tag_feed_anchor_idx": "contextual_tag_feed",
        "contextual_tag_feed_pending_idx": "contextual_tag_feed",
        "tag_normalized_name_uq": "tag",
        "tag_group_id_idx": "tag",
        "tag_group_name_uq": "tag_group",
        "tag_group_sort_idx": "tag_group",
        "decision_tag_idx": "asset_tag_decision",
        "derived_image_cache_key_uq": "derived_image_cache_entry",
        "derived_image_cache_lru_idx": "derived_image_cache_entry",
        "feature_cache_key_uq": "feature",
        "file_fingerprint_resource_id_idx": "file_fingerprint",
        "file_fingerprint_sha256_idx": "file_fingerprint",
        "job_queue_idx": "job",
        "job_active_coalescing_uq": "job",
        "library_slimming_cluster_review_queue_idx": "library_slimming_cluster_review",
        "migration_import_item_batch_idx": "migration_import_item",
        "personal_prediction_review_rank_idx": "personal_prediction",
        "prediction_review_rank_idx": "prediction",
        "training_run_method_created_idx": "training_run",
        "training_run_media_kind_method_created_idx": "training_run",
        "training_run_sample_asset_idx": "training_run_sample",
        "training_run_state_created_idx": "training_run",
        "standard_prediction_review_rank_idx": "standard_prediction",
        "tag_model_sample_feature_idx": "tag_model_sample",
        "recycle_entry_active_asset_uq": "recycle_entry",
        "recycle_entry_purge_due_idx": "recycle_entry",
        "source_similarity_bucket_lookup_idx": "source_similarity_bucket_member",
        "source_similarity_cluster_lookup_idx": "source_similarity_bucket_member",
        "source_folder_parent_name_idx": "source_folder",
    ]

    static let indexes: [IndexExpectation] = [
        .init(
            name: "migration_import_item_batch_idx",
            keyColumns: [
                .init(name: "migration_id", descending: false, collation: "BINARY"),
                .init(name: "media_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: ""
        ),
        .init(
            name: "asset_favorite_state_favorite_idx",
            keyColumns: [
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "desired_value = 1 OR photos_observed_value = 1"
        ),
        .init(
            name: "asset_favorite_state_pending_idx",
            keyColumns: [
                .init(name: "sync_status", descending: false, collation: "BINARY"),
                .init(name: "requested_at_ms", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "sync_status IN ('pending', 'failed')"
        ),
        .init(
            name: "asset_current_file_locator_uq",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "relative_path", descending: false, collation: "BINARY"),
            ],
            unique: true,
            partialPredicateSQL: "locator_kind = 'file' AND locator_state = 'current'"
        ),
        .init(
            name: "asset_current_photos_locator_uq",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "photos_local_identifier", descending: false, collation: "BINARY"),
            ],
            unique: true,
            partialPredicateSQL: "locator_kind = 'photos' AND locator_state = 'current'"
        ),
        .init(
            name: "asset_source_availability_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "availability", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "tag_normalized_name_uq",
            keyColumns: [
                .init(name: "normalized_name", descending: false, collation: "BINARY"),
            ],
            unique: true
        ),
        .init(
            name: "decision_tag_idx",
            keyColumns: [
                .init(name: "tag_id", descending: false, collation: "BINARY"),
                .init(name: "decision", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "job_queue_idx",
            keyColumns: [
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "priority", descending: true, collation: "BINARY"),
                .init(name: "not_before_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "job_active_coalescing_uq",
            keyColumns: [
                .init(name: "coalescing_key", descending: false, collation: "BINARY"),
            ],
            unique: true,
            partialPredicateSQL: """
                coalescing_key IS NOT NULL AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                """
        ),
        .init(
            name: "asset_current_time_idx",
            keyColumns: [
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetCurrentTimeEmptyMarkerExpression), \(assetCoalescedMediaTimeExpression), id
                """
        ),
        .init(
            name: "asset_current_time_desc_idx",
            keyColumns: [
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: nil, descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetCurrentTimeEmptyMarkerExpression), \(assetCoalescedMediaTimeExpression) DESC, id DESC
                """
        ),
        .init(
            name: "asset_current_embedded_time_idx",
            keyColumns: [
                .init(name: "media_created_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "media_created_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetEmbeddedTimeEmptyMarkerExpression), media_created_at_ms, id
                """
        ),
        .init(
            name: "asset_current_embedded_time_desc_idx",
            keyColumns: [
                .init(name: "media_created_at_ms", descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "media_created_at_ms", descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetEmbeddedTimeEmptyMarkerExpression), media_created_at_ms DESC, id DESC
                """
        ),
        .init(
            name: "asset_current_file_modified_time_idx",
            keyColumns: [
                .init(name: "file_modified_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "file_modified_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetFileModifiedTimeEmptyMarkerExpression), file_modified_at_ms, id
                """
        ),
        .init(
            name: "asset_current_file_modified_time_desc_idx",
            keyColumns: [
                .init(name: "file_modified_at_ms", descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "file_modified_at_ms", descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            keyListSQL: """
                \(assetFileModifiedTimeEmptyMarkerExpression), file_modified_at_ms DESC, id DESC
                """
        ),
        .init(
            name: "asset_current_source_media_time_desc_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "media_type", descending: false, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "media_type", descending: false, collation: "BINARY"),
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: nil, descending: true, collation: "BINARY"),
                .init(name: "id", descending: true, collation: "BINARY"),
            ],
            keyListSQL: """
                source_id, media_type, \(assetCurrentTimeEmptyMarkerExpression),
                \(assetCoalescedMediaTimeExpression) DESC, id DESC
                """
        ),
        .init(
            name: "asset_current_source_time_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            keyListSQL: """
                source_id, \(assetCurrentTimeEmptyMarkerExpression), \(assetCoalescedMediaTimeExpression), id
                """
        ),
        .init(
            name: "asset_current_file_name_idx",
            keyColumns: [
                .init(name: "file_name", descending: false, collation: "NOCASE"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: """
                locator_kind = 'file' AND locator_state = 'current' AND file_name IS NOT NULL
                """
        ),
        .init(
            name: "asset_current_file_name_all_idx",
            keyColumns: [
                .init(name: "file_name", descending: false, collation: "NOCASE"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_state = 'current'",
            orderedKeyEntries: [
                .init(name: nil, descending: false, collation: "BINARY"),
                .init(name: "file_name", descending: false, collation: "NOCASE"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            keyListSQL: """
                (CASE WHEN file_name IS NOT NULL THEN 0 ELSE 1 END), file_name COLLATE NOCASE, id
                """
        ),
        .init(
            name: "asset_generation_missing_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "last_seen_generation", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "locator_kind = 'file' AND locator_state = 'current'"
        ),
        .init(
            name: "asset_current_media_kind_idx",
            keyColumns: [
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "locator_state", descending: false, collation: "BINARY"),
                .init(name: "availability", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "asset_location_coordinate_idx",
            keyColumns: [
                .init(name: "latitude", descending: false, collation: "BINARY"),
                .init(name: "longitude", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "latitude IS NOT NULL AND longitude IS NOT NULL"
        ),
        .init(
            name: "tag_place_binding_status_idx",
            keyColumns: [
                .init(name: "status", descending: false, collation: "BINARY"),
                .init(name: "tag_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "library_slimming_cluster_review_queue_idx",
            keyColumns: [
                .init(name: "disposition", descending: false, collation: "BINARY"),
                .init(name: "updated_at_ms", descending: true, collation: "BINARY"),
                .init(name: "job_id", descending: false, collation: "BINARY"),
                .init(name: "cluster_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "asset_similarity_fingerprint_hash_idx",
            keyColumns: [
                .init(name: "algo_version", descending: false, collation: "BINARY"),
                .init(name: "perceptual_hash", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "asset_similarity_fingerprint_exact_idx",
            keyColumns: [
                .init(name: "content_digest_origin", descending: false, collation: "BINARY"),
                .init(name: "content_sha256", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "file_fingerprint_resource_id_idx",
            keyColumns: [
                .init(name: "resource_id", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "resource_id IS NOT NULL"
        ),
        .init(
            name: "file_fingerprint_sha256_idx",
            keyColumns: [
                .init(name: "sha256", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "sha256 IS NOT NULL"
        ),
        .init(
            name: "derived_image_cache_key_uq",
            keyColumns: [
                .init(name: "asset_id", descending: false, collation: "BINARY"),
                .init(name: "content_revision", descending: false, collation: "BINARY"),
                .init(name: "representation_version", descending: false, collation: "BINARY"),
                .init(name: "variant", descending: false, collation: "BINARY"),
            ],
            unique: true
        ),
        .init(
            name: "derived_image_cache_lru_idx",
            keyColumns: [
                .init(name: "last_accessed_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "feature_cache_key_uq",
            keyColumns: [
                .init(name: "cache_key", descending: false, collation: "BINARY"),
            ],
            unique: true
        ),
        .init(
            name: "tag_model_sample_feature_idx",
            keyColumns: [
                .init(name: "asset_id", descending: false, collation: "BINARY"),
                .init(name: "provider", descending: false, collation: "BINARY"),
                .init(name: "request_revision", descending: false, collation: "BINARY"),
                .init(name: "preprocessing_revision", descending: false, collation: "BINARY"),
                .init(name: "content_revision", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "personal_prediction_review_rank_idx",
            keyColumns: [
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "method", descending: false, collation: "BINARY"),
                .init(name: "tag_id", descending: false, collation: "BINARY"),
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "score", descending: true, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "tag_group_name_uq",
            keyColumns: [
                .init(name: "name", descending: false, collation: "NOCASE"),
            ],
            unique: true
        ),
        .init(
            name: "tag_group_sort_idx",
            keyColumns: [
                .init(name: "sort_order", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "tag_group_id_idx",
            keyColumns: [
                .init(name: "group_id", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "training_run_method_created_idx",
            keyColumns: [
                .init(name: "method", descending: false, collation: "BINARY"),
                .init(name: "created_at_ms", descending: true, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "training_run_state_created_idx",
            keyColumns: [
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "created_at_ms", descending: true, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "training_run_media_kind_method_created_idx",
            keyColumns: [
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "method", descending: false, collation: "BINARY"),
                .init(name: "created_at_ms", descending: true, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "training_run_sample_asset_idx",
            keyColumns: [
                .init(name: "asset_id", descending: false, collation: "BINARY"),
                .init(name: "content_revision", descending: false, collation: "BINARY"),
                .init(name: "training_run_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "standard_prediction_review_rank_idx",
            keyColumns: [
                .init(name: "tag_id", descending: false, collation: "BINARY"),
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "score", descending: true, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "prediction_review_rank_idx",
            keyColumns: [
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "tag_id", descending: false, collation: "BINARY"),
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "score", descending: true, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "recycle_entry_active_asset_uq",
            keyColumns: [
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: true,
            partialPredicateSQL: "state IN ('pending', 'recycled', 'restoring', 'purging')"
        ),
        .init(
            name: "recycle_entry_purge_due_idx",
            keyColumns: [
                .init(name: "purge_after_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false,
            partialPredicateSQL: "state = 'recycled'"
        ),
        .init(
            name: "source_similarity_bucket_lookup_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "bucket_key", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "source_similarity_cluster_lookup_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "media_kind", descending: false, collation: "BINARY"),
                .init(name: "cluster_id", descending: false, collation: "BINARY"),
                .init(name: "asset_id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "source_folder_parent_name_idx",
            keyColumns: [
                .init(name: "source_id", descending: false, collation: "BINARY"),
                .init(name: "parent_relative_path", descending: false, collation: "BINARY"),
                .init(name: "name", descending: false, collation: "NOCASE"),
            ],
            unique: false
        ),
        .init(
            name: "contextual_tag_feed_pending_idx",
            keyColumns: [
                .init(name: "state", descending: false, collation: "BINARY"),
                .init(name: "created_at_ms", descending: false, collation: "BINARY"),
                .init(name: "id", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
        .init(
            name: "contextual_tag_feed_anchor_idx",
            keyColumns: [
                .init(name: "tag_id", descending: false, collation: "BINARY"),
                .init(name: "anchor_asset_id", descending: false, collation: "BINARY"),
                .init(name: "policy_revision", descending: false, collation: "BINARY"),
            ],
            unique: false
        ),
    ]
}
