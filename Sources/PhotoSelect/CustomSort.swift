import Foundation
import Darwin
import CryptoKit

struct CustomSortFolder {
    let url: URL
    let key: String
    let persistentIDs: Bool

    static func read(_ folder: URL) -> Self? {
        let (uuid, relativePath) = BatchRenameEngine.volume(folder)
        guard let uuid, let relativePath, let volume = try? RenameFilesystem.Volume.read(folder) else { return nil }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
        let persistent = volume.persistentIDs ?? (volume.format == "apfs" || volume.format == "hfs")
        let identity = [uuid, relativePath, String(info.st_birthtimespec.tv_sec), String(info.st_birthtimespec.tv_nsec),
                        persistent ? String(info.st_ino) : ""]
        guard let data = try? JSONEncoder().encode(identity) else { return nil }
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Self(url: folder, key: key, persistentIDs: persistent)
    }
}

enum CustomPhotoOrder {
    static func names(_ entries: [BrowserEntry]) -> [String] {
        entries.filter(\.isPhoto).map { $0.url.lastPathComponent }
    }

    static func merge(_ saved: [String], with current: [String]) -> [String] {
        var known = Set(saved)
        return saved + current.filter { known.insert($0).inserted }
    }

    static func move(_ order: [String], names moving: Set<String>, at boundary: Int) -> [String] {
        guard (0...order.count).contains(boundary), !moving.isEmpty else { return order }
        let group = order.filter { moving.contains($0) }
        let insertAt = order.prefix(boundary).filter { !moving.contains($0) }.count
        var result = order.filter { !moving.contains($0) }
        result.insert(contentsOf: group, at: insertAt)
        return result
    }
}

/// Separate from tags and image caches. All disk reads and writes are serialized.
final class CustomSortStore {
    private struct Record: Codable, Equatable {
        var name: String
        var inode: UInt64?
        var bytes: Int64
        var born: Int64
        var bornNanos: Int64
        var modified: Int64
        var modifiedNanos: Int64
        var sample: Data?

        init?(entry: BrowserEntry, persistentIDs: Bool) {
            guard let snapshot = entry.snapshot else { return nil }
            name = entry.url.lastPathComponent
            inode = persistentIDs ? snapshot.identity.inode : nil
            bytes = snapshot.bytes
            born = snapshot.bornSeconds
            bornNanos = snapshot.bornNanos
            modified = snapshot.modifiedSeconds
            modifiedNanos = snapshot.modifiedNanos
        }

        func matches(_ candidate: Record) -> Bool {
            name == candidate.name && inode == candidate.inode && bytes == candidate.bytes &&
                born == candidate.born && bornNanos == candidate.bornNanos &&
                modified == candidate.modified && modifiedNanos == candidate.modifiedNanos
        }

        mutating func verifyContent(of entry: BrowserEntry) -> Bool {
            guard inode == nil else { return true }
            guard let digest = try? Self.sampleContent(entry) else { return false }
            if let sample { return sample == digest }
            sample = digest
            return true
        }

        // exFAT inode numbers may change after reconnect. Combine file metadata
        // with bounded content reads, without handing RAW pixels to ImageIO.
        private static func sampleContent(_ entry: BrowserEntry) throws -> Data {
            guard let expected = entry.snapshot, expected.bytes >= 0,
                  try RenameSourceSnapshot.read(entry.url) == expected else {
                throw CocoaError(.fileReadUnknown)
            }
            let descriptor = Darwin.open(entry.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  UInt64(UInt32(bitPattern: info.st_dev)) == expected.identity.device,
                  UInt64(info.st_ino) == expected.identity.inode else { throw CocoaError(.fileReadUnknown) }
            let block = 4096
            let last = max(0, expected.bytes - Int64(block))
            var hash = SHA256()
            for offset in Set([Int64(0), last / 2, last]).sorted() {
                try handle.seek(toOffset: UInt64(offset))
                let length = Int(min(Int64(block), expected.bytes - offset))
                if length > 0 {
                    guard let data = try handle.read(upToCount: length), data.count == length else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    hash.update(data: data)
                }
            }
            guard try RenameSourceSnapshot.read(entry.url) == expected else { throw CocoaError(.fileReadUnknown) }
            return Data(hash.finalize())
        }
    }

    private static let queue = DispatchQueue(label: "dev.photoselect.custom-sort", qos: .userInitiated)
    private let directory: URL

    init(directory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("dev.photoselect.app/custom-sort", isDirectory: true)
    }

    private func file(_ folder: CustomSortFolder) -> URL {
        directory.appendingPathComponent(folder.key + ".json")
    }

    private func read(_ folder: CustomSortFolder) throws -> [Record]? {
        do { return try JSONDecoder().decode([Record].self, from: Data(contentsOf: file(folder))) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func write(_ records: [Record], folder: CustomSortFolder) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: file(folder), options: .atomic)
    }

    // Called from the folder/rename preparation worker. Read hidden photos
    // when a saved order exists so toggling visibility cannot discard positions.
    func restore(_ folder: CustomSortFolder, entries: [BrowserEntry], includesHidden: Bool,
                 update: Bool, hasPendingRename: () throws -> Bool = { false }) throws -> [String]? {
        try Self.queue.sync {
            guard let saved = try read(folder) else { return nil }
            let complete = includesHidden ? entries : try BrowserEntry.read(folder.url, showHidden: true)
            let byName = Dictionary(complete.map { ($0.url.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
            var retained: [Record] = [], verifiedNames = Set<String>()
            for var previous in saved {
                guard !verifiedNames.contains(previous.name), let entry = byName[previous.name], entry.isPhoto,
                      let current = Record(entry: entry, persistentIDs: folder.persistentIDs), previous.matches(current),
                      previous.verifyContent(of: entry) else { continue }
                retained.append(previous)
                verifiedNames.insert(previous.name)
            }
            let appended = complete.filter { $0.isPhoto && !verifiedNames.contains($0.url.lastPathComponent) }
            if update, try !hasPendingRename() {
                let records = retained + appended.compactMap { entry -> Record? in
                    guard var record = Record(entry: entry, persistentIDs: folder.persistentIDs),
                          record.verifyContent(of: entry) else { return nil }
                    return record
                }
                if records.count == retained.count + appended.count, records != saved { try write(records, folder: folder) }
            }
            return retained.map(\.name) + CustomPhotoOrder.names(appended)
        }
    }

    func save(_ names: [String]?, entries: [BrowserEntry], folder: CustomSortFolder, lease: FolderLease,
              completion: @escaping (Error?) -> Void) {
        Self.queue.async {
            let result = Result {
                try withExtendedLifetime(lease) {
                    guard let current = CustomSortFolder.read(folder.url), current.key == folder.key else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    guard let names else {
                        do { try FileManager.default.removeItem(at: self.file(folder)) }
                        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
                        return
                    }
                    let old = Dictionary((try self.read(folder) ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                    let byName = Dictionary(entries.map { ($0.url.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
                    let records = names.compactMap { name -> Record? in
                        guard let entry = byName[name] else { return old[name] }
                        guard var record = Record(entry: entry, persistentIDs: folder.persistentIDs) else { return nil }
                        if let previous = old[name], previous.matches(record) {
                            // Preserve the digest already verified on folder load.
                            return previous
                        }
                        return record.verifyContent(of: entry) ? record : nil
                    }
                    // Never replace a complete order with a partially readable selection.
                    guard records.count == names.count else { throw CocoaError(.fileReadUnknown) }
                    try self.write(records, folder: folder)
                }
            }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) }
                else { completion(nil) }
            }
        }
    }

    func remap(_ mapping: [URL: URL], folder: CustomSortFolder, lease: FolderLease,
               completion: @escaping (Error?) -> Void) {
        guard !mapping.isEmpty else { return }
        Self.queue.async {
            let result = Result {
                try withExtendedLifetime(lease) {
                    guard let current = CustomSortFolder.read(folder.url), current.key == folder.key else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    guard let old = try self.read(folder) else { return }
                    let names = Dictionary(mapping.map { ($0.key.lastPathComponent, $0.value) }, uniquingKeysWith: { first, _ in first })
                    let records = old.compactMap { saved -> Record? in
                        guard let destination = names[saved.name], destination.lastPathComponent != saved.name else { return saved }
                        let entry = BrowserEntry(url: destination, isDirectory: false, snapshot: try? RenameSourceSnapshot.read(destination))
                        guard var record = Record(entry: entry, persistentIDs: folder.persistentIDs), record.bytes == saved.bytes else { return nil }
                        if folder.persistentIDs {
                            guard record.inode == saved.inode, record.born == saved.born, record.bornNanos == saved.bornNanos else { return nil }
                        } else {
                            record.sample = saved.sample
                            guard record.verifyContent(of: entry) else { return nil }
                        }
                        return record
                    }
                    try self.write(records, folder: folder)
                }
            }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) }
                else { completion(nil) }
            }
        }
    }

    func finish(_ completion: @escaping () -> Void) {
        Self.queue.async { DispatchQueue.main.async(execute: completion) }
    }
}
