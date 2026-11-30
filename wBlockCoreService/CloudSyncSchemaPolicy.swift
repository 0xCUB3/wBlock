import Foundation

/// Pure compatibility decision for iCloud sync records so older builds refuse
/// to apply or overwrite a schema created by a newer wBlock release.
public enum CloudSyncSchemaPolicy {
    public static let currentSchemaVersion = 7
    public static let maxSupportedSchemaVersion = 7

    @frozen
    public enum Compatibility: Equatable, Sendable {
        case compatible
        case requiresAppUpdate(remoteVersion: Int)
    }

    public static func evaluate(
        remoteSchemaVersion: Int?,
        remoteMinReaderSchema: Int? = nil,
        maxSupported: Int = maxSupportedSchemaVersion
    ) -> Compatibility {
        if let minReader = remoteMinReaderSchema, minReader > maxSupported {
            return .requiresAppUpdate(remoteVersion: minReader)
        }
        if let schemaVersion = remoteSchemaVersion, schemaVersion > maxSupported {
            return .requiresAppUpdate(remoteVersion: schemaVersion)
        }
        return .compatible
    }
}
