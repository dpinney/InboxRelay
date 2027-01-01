import Foundation

/// A file can only veto automatic startup of this specific approval. Neither
/// its presence nor its absence can authorize a writer. Keychain owns the plan.
public struct ArchiveStop: Sendable {
    public enum Failure: Equatable, Sendable {
        case localOnly, sessionOnly
    }

    private let marker: URL

    public init(root: URL, edition: String, account: String, approval: UUID?) {
        // Prior releases had no approval UUID. Scope their stop to this
        // account and edition without rewriting a working credential.
        let id = ArchiveItem.identifier(["pause", edition, account, approval?.uuidString ?? "legacy"])
        marker = root.appendingPathComponent("Pauses", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: false)
    }

    /// An inaccessible directory is not evidence that there is no stop.
    public var blocksLaunch: Bool {
        guard marker.isFileURL else { return true }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: marker.path)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    /// Persist the stop before attempting to save a disabled writer. A crash
    /// or unavailable Keychain between the two must not undo a pause.
    public func place() -> Bool {
        guard marker.isFileURL else { return false }
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data().write(to: marker, options: .atomic)
            return true
        } catch { return false }
    }

    public func pause(saveDisabled: () throws -> Void) -> Failure? {
        let protected = place()
        do {
            try saveDisabled()
            return nil
        } catch {
            return protected ? .localOnly : .sessionOnly
        }
    }

    /// Only retire AFTER the old credential or approval is no longer valid.
    public func retire() {
        guard marker.isFileURL,
              let fields = try? FileManager.default.attributesOfItem(atPath: marker.path),
              fields[.type] as? FileAttributeType == .typeRegular,
              (fields[.size] as? NSNumber)?.intValue == 0 else { return }
        try? FileManager.default.removeItem(at: marker)
    }
}

extension ArchivePlan {
    /// Removing a source or renewing the same grant keeps the user's chosen
    /// boundary. A new or redirected source requires a fresh history choice.
    public static func retainedStart(_ date: Date?, from old: [ArchiveKind: URL],
                                     to new: [ArchiveKind: URL]) -> Date? {
        guard !new.isEmpty, new.allSatisfy({ old[$0.key] == $0.value }) else { return nil }
        return date
    }
}
