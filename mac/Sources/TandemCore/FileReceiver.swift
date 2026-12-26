import Foundation

public enum FileNames {
    /// Turns a name from the other device into one that is safe to create in a folder and honest to display.
    public static func clean(_ raw: String) -> String {
        var out = ""
        for s in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch s.properties.generalCategory {
            // Control, invisible formatting (such as right-to-left override) and line separators.
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: out += "_"
            default: if "/\\:".unicodeScalars.contains(s) { out += "_" } else { out.unicodeScalars.append(s) }
            }
        }
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        out = out.trimmingCharacters(in: .whitespaces)
        if out.isEmpty { return "file" }
        let ns = out as NSString
        var ext = ns.pathExtension
        if ext.utf8.count > 20 { ext = "" }
        var stem = ext.isEmpty ? out : ns.deletingPathExtension
        while stem.utf8.count > 180 { stem.removeLast() }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }
}

/// Saves one incoming file. The final name appears only once the whole file has arrived.
public final class FileReceiver {
    static let partPrefix = ".tandem-", partSuffix = ".part"
    /// Free space to leave alone, so that a transfer cannot fill the disk.
    static let reserve: Int64 = 1 << 30

    private let folder: URL, partURL: URL, name: String, handle: FileHandle
    public let size: UInt64
    private var received: UInt64 = 0

    public init(folder: URL, rawName: String, size: UInt64) throws {
        let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard size < UInt64(max(0, free - Self.reserve)) else { throw TandemError.noSpace }
        self.folder = folder; self.size = size; name = FileNames.clean(rawName)
        partURL = folder.appending(path: Self.partPrefix + UUID().uuidString + Self.partSuffix)
        let fd = open(partURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    public func write(_ data: Data, at offset: UInt64) throws {
        guard offset == received, UInt64(data.count) <= size - received else { throw TandemError.malformed }
        try handle.write(contentsOf: data)
        received += UInt64(data.count)
    }

    public func finish() throws -> URL {
        guard received == size else { throw TandemError.malformed }
        try handle.close()
        // Makes Gatekeeper check anything that can run. Inside the App Sandbox macOS also adds this mark itself.
        var part = partURL
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Tandem",
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try? part.setResourceValues(values)
        guard getxattr(partURL.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 else {
            abort(); throw CocoaError(.fileWriteNoPermission)
        }
        let ns = name as NSString
        for n in 1...999 {
            let ext = ns.pathExtension.isEmpty ? "" : ".\(ns.pathExtension)"
            let candidate = n == 1 ? name : "\(ns.deletingPathExtension) (\(n))\(ext)"
            let target = folder.appending(path: candidate)
            // Fails instead of replacing if something with that name exists.
            if renamex_np(partURL.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST else { break }
        }
        abort()
        throw CocoaError(.fileWriteFileExists)
    }

    public func abort() {
        try? handle.close()
        unlink(partURL.path)
    }

    /// Deletes parts that an earlier run left behind. Matches only this app's own naming pattern.
    public static func removeStaleParts(in folder: URL) {
        for n in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where n.hasPrefix(partPrefix) && n.hasSuffix(partSuffix)
            && UUID(uuidString: String(n.dropFirst(partPrefix.count).dropLast(partSuffix.count))) != nil {
            unlink(folder.appending(path: n).path)
        }
    }
}
