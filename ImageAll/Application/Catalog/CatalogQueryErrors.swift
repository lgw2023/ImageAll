import Foundation

enum CatalogQueryError: Error, Equatable, Sendable {
    case invalidPageLimit
    case invalidFolderScope
    case invalidSpatialFilter
    case cursorSortMismatch
    case notFound
    case emptySelection
    case selectionTooLarge
    case archivedTag
    case tagUndoConflict
    case duplicateTag
    case invalidTagName
    case persistenceFailure
    case systemGroupProtected
}
