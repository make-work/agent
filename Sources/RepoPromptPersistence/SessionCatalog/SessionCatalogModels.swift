package enum SessionCatalogError: Error, Equatable {
    case database(Int32)
    case filesystem(Int32)
    case futureSchema(Int)
    case corruptSchema
    case invalidRecord
    case unknownWorkspace
    case revisionConflict
    case deletedIdentity
    case operationConflict
    case staleGeneration
}

package struct SessionCatalogReadCounters: Equatable {
    package var statements = 0
    package var returnedRows = 0
}
