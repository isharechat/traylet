import Foundation
import Darwin

protocol ClipboardArchiving: Sendable {
    func load() async throws -> [ClipboardEntry]
    func replace(_ entries: [ClipboardEntry], revision: UInt64) async throws
    func clear(revision: UInt64) async throws
    func loadSettings() async throws -> ClipboardSettings?
    func saveSettings(_ settings: ClipboardSettings) async throws
    /// Favorites live in their own index so their manual order and protection survive history pruning.
    func loadFavorites() async throws -> [ClipboardEntry]
    func replaceFavorites(_ entries: [ClipboardEntry], revision: UInt64) async throws
    func clearFavorites(revision: UInt64) async throws
    /// Metadata only: bodies stay on disk until `loadBody` asks for them.
    func loadHistoryIndex() async throws -> [ClipboardEntry]
    func loadFavoritesIndex() async throws -> [ClipboardEntry]
    func loadBody(digest: String) async throws -> [ClipboardContent]
}

extension ClipboardArchiving {
    /// In-memory test doubles return resident bodies from `load`, so the lazy surface falls back to them.
    func loadHistoryIndex() async throws -> [ClipboardEntry] { try await load() }
    func loadFavoritesIndex() async throws -> [ClipboardEntry] { try await loadFavorites() }
    func loadBody(digest: String) async throws -> [ClipboardContent] { throw ClipboardArchive.Failure.damaged }
}

/// An actor orders every write. Revision fencing prevents a delayed snapshot from reviving a cleared body.
/// `archive.json` and `favorites.json` hold metadata only; bodies live in `bodies/<digest>` so startup reads a
/// small index and entries load their body on demand instead of decoding the whole history into memory.
actor ClipboardArchive: ClipboardArchiving {
    enum Failure: Error { case unsafePath, io, damaged }
    private struct IndexEnvelope: Codable { let version: Int; let entries: [ClipboardEntryMeta] }
    private struct VersionProbe: Codable { let version: Int }
    private struct LegacyEntry: Codable {
        let id: UUID
        let digest: String
        let items: [ClipboardContent]
        let capturedAt: Date
        let favorite: Bool
        let application: String
    }
    private struct LegacyEnvelope: Codable { let version: Int; let entries: [LegacyEntry] }
    private static let indexLimit = 64 * 1_024 * 1_024
    private static let legacyReadLimit = 128 * 1_024 * 1_024
    private static let bodyOverheadLimit = 65_536
    private static let maxBodyFileBytes = ClipboardPolicy.itemBytes + 65_536
    private static let bodyMagic: [UInt8] = [0x54, 0x4C, 0x42, 0x31]
    let directory: URL
    private var latestRevision: UInt64 = 0
    private var latestFavoritesRevision: UInt64 = 0
    static let favoritesLimit = 200
    private var damaged = false
    /// Tamper-proof validation cache: skips re-running ImageIO/UTF-8 on entries whose exact items and digest match a previously verified SHA-256 digest.
    private var validatedHistory: [UUID: String] = [:]
    private var validatedFavorites: [UUID: String] = [:]
    /// Digests whose body file content was written or verified this session; avoids rewriting unchanged bodies on every save.
    private var verifiedBodies: Set<String> = []
    init(directory: URL) { self.directory = directory }

    private struct StoreSpec {
        let fileName: String
        let damagedPrefix: String
        let limit: Int
        let requireFavorite: Bool
        let isHistory: Bool
    }
    private static let historySpec = StoreSpec(fileName: "archive.json", damagedPrefix: "damaged-", limit: 1000, requireFavorite: false, isHistory: true)
    private static let favoritesSpec = StoreSpec(fileName: "favorites.json", damagedPrefix: "favorites-damaged-", limit: favoritesLimit, requireFavorite: true, isHistory: false)

    func load() async throws -> [ClipboardEntry] {
        try await attachBodies(loadStore(Self.historySpec, cache: &validatedHistory))
    }
    func loadHistoryIndex() async throws -> [ClipboardEntry] { try loadStore(Self.historySpec, cache: &validatedHistory) }
    func replace(_ entries: [ClipboardEntry], revision: UInt64) throws {
        try replaceStore(Self.historySpec, entries: entries, revision: revision, latestRevision: &latestRevision, cache: &validatedHistory)
    }
    func clear(revision: UInt64) throws {
        try clearStore(Self.historySpec, revision: revision, latestRevision: &latestRevision, cache: &validatedHistory)
    }
    func loadFavorites() async throws -> [ClipboardEntry] {
        try await attachBodies(loadStore(Self.favoritesSpec, cache: &validatedFavorites))
    }
    func loadFavoritesIndex() async throws -> [ClipboardEntry] { try loadStore(Self.favoritesSpec, cache: &validatedFavorites) }
    func replaceFavorites(_ entries: [ClipboardEntry], revision: UInt64) throws {
        try replaceStore(Self.favoritesSpec, entries: entries, revision: revision, latestRevision: &latestFavoritesRevision, cache: &validatedFavorites)
    }
    func clearFavorites(revision: UInt64) throws {
        try clearStore(Self.favoritesSpec, revision: revision, latestRevision: &latestFavoritesRevision, cache: &validatedFavorites)
    }

    func loadBody(digest: String) async throws -> [ClipboardContent] {
        guard Self.isDigest(digest) else { throw Failure.unsafePath }
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        let bodies = try openBodies(dir, create: false); defer { Darwin.close(bodies) }
        let fd = openat(bodies, digest, O_RDONLY | O_NOFOLLOW)
        if fd < 0 { throw errno == ENOENT ? Failure.damaged : Failure.unsafePath }
        defer { Darwin.close(fd) }
        let data = try read(fd, limit: Self.maxBodyFileBytes)
        let items = try Self.decodeBody(data)
        guard ClipboardPolicy.valid(items), ClipboardPolicy.digest(items) == digest else { throw Failure.damaged }
        verifiedBodies.insert(digest)
        return items
    }
    private func attachBodies(_ entries: [ClipboardEntry]) async throws -> [ClipboardEntry] {
        var loaded: [ClipboardEntry] = []
        loaded.reserveCapacity(entries.count)
        for var entry in entries {
            if entry.items.isEmpty { entry.items = try await loadBody(digest: entry.digest) }
            loaded.append(entry)
        }
        return loaded
    }

    private func loadStore(_ spec: StoreSpec, cache: inout [UUID: String]) throws -> [ClipboardEntry] {
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        try cleanTemporaryFiles(dir)
        if spec.isHistory, try names(dir).contains(where: { $0.hasPrefix(spec.damagedPrefix) && $0.hasSuffix(".json") }) {
            damaged = true; throw Failure.damaged
        }
        let fd = openat(dir, spec.fileName, O_RDONLY | O_NOFOLLOW)
        if fd < 0 && errno == ENOENT { cache = [:]; return [] }
        guard fd >= 0 else { throw Failure.unsafePath }; defer { Darwin.close(fd) }
        let data: Data
        do { data = try read(fd, limit: Self.legacyReadLimit) }
        catch { if spec.isHistory { damaged = true }; throw error }
        let version = (try? autoreleasepool { try JSONDecoder().decode(VersionProbe.self, from: data) })?.version
        if version == 2 {
            // One-time migration: split the legacy body-carrying JSON into index + body files.
            let legacy: LegacyEnvelope
            do { legacy = try autoreleasepool { try JSONDecoder().decode(LegacyEnvelope.self, from: data) } }
            catch { try quarantine(spec, dir: dir, fileName: spec.fileName); throw Failure.damaged }
            let entries: [ClipboardEntry]
            do { entries = try Self.validatedLegacyEntries(legacy, spec: spec) }
            catch { try quarantine(spec, dir: dir, fileName: spec.fileName); throw Failure.damaged }
            if !entries.isEmpty {
                let bodies = try openBodies(dir, create: true); defer { Darwin.close(bodies) }
                for entry in entries {
                    try writeBody(entry.items, digest: entry.digest, rawByteCount: entry.byteCount, bodies: bodies)
                }
            }
            let encoded = try autoreleasepool { try JSONEncoder().encode(IndexEnvelope(version: 3, entries: entries.map(\.meta))) }
            guard encoded.count <= Self.indexLimit else { throw Failure.damaged }
            try atomicWrite(encoded, name: spec.fileName, directory: dir)
            cache = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.digest) })
            return entries.map { ClipboardEntry(meta: $0.meta) }
        }
        do {
            guard version == 3, data.count <= Self.indexLimit else { throw Failure.damaged }
            let index = try autoreleasepool { try JSONDecoder().decode(IndexEnvelope.self, from: data) }
            let entries = try validatedIndexEntries(index, spec: spec, dir: dir)
            cache = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.digest) })
            return entries
        } catch {
            try quarantine(spec, dir: dir, fileName: spec.fileName)
            throw Failure.damaged
        }
    }
    private func quarantine(_ spec: StoreSpec, dir: Int32, fileName: String) throws {
        if spec.isHistory { damaged = true }
        guard renameat(dir, fileName, dir, "\(spec.damagedPrefix)\(UUID().uuidString).json") == 0 else { throw Failure.io }
    }
    private func validatedIndexEntries(_ index: IndexEnvelope, spec: StoreSpec, dir: Int32) throws -> [ClipboardEntry] {
        guard index.version == 3, index.entries.count <= spec.limit else { throw Failure.damaged }
        var total = 0
        var entries: [ClipboardEntry] = []
        entries.reserveCapacity(index.entries.count)
        for meta in index.entries {
            guard meta.byteCount > 0, meta.byteCount <= ClipboardPolicy.itemBytes,
                  !spec.requireFavorite || meta.favorite,
                  Self.isDigest(meta.digest),
                  meta.application.utf8.count <= 1024,
                  (meta.text?.count ?? 0) <= ClipboardPolicy.indexTextLimit,
                  meta.imageItemIndices.count <= 16,
                  meta.imageItemIndices.allSatisfy({ $0 >= 0 && $0 < 16 }) else { throw Failure.damaged }
            if let w = meta.imagePixelWidth, let h = meta.imagePixelHeight {
                guard w > 0, h > 0, w <= ClipboardPolicy.imagePixels / h else { throw Failure.damaged }
            } else if meta.imagePixelWidth != nil || meta.imagePixelHeight != nil { throw Failure.damaged }
            total += meta.byteCount
            guard total <= ClipboardPolicy.totalBytes else { throw Failure.damaged }
            entries.append(ClipboardEntry(meta: meta))
        }
        guard Set(entries.map(\.id)).count == entries.count, Set(entries.map(\.digest)).count == entries.count else { throw Failure.damaged }
        guard !entries.isEmpty else { return entries }
        let bodies = try openBodies(dir, create: false); defer { Darwin.close(bodies) }
        for entry in entries where !bodyMatches(digest: entry.digest, rawByteCount: entry.byteCount, bodies: bodies) {
            throw Failure.damaged
        }
        return entries
    }
    private static func validatedLegacyEntries(_ legacy: LegacyEnvelope, spec: StoreSpec) throws -> [ClipboardEntry] {
        guard legacy.version == 2, legacy.entries.count <= spec.limit else { throw Failure.damaged }
        let entries = legacy.entries.map { item in
            ClipboardEntry(id: item.id, digest: item.digest, items: item.items, capturedAt: item.capturedAt, favorite: item.favorite, application: item.application)
        }
        guard entries.allSatisfy({ (!spec.requireFavorite || $0.favorite) && $0.byteCount <= ClipboardPolicy.itemBytes && ClipboardPolicy.valid($0.items) && $0.digest == ClipboardPolicy.digest($0.items) && isDigest($0.digest) }),
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.digest)).count == entries.count,
              entries.reduce(0, { $0 + $1.byteCount }) <= ClipboardPolicy.totalBytes else { throw Failure.damaged }
        return entries
    }
    private func replaceStore(_ spec: StoreSpec, entries: [ClipboardEntry], revision: UInt64, latestRevision: inout UInt64, cache: inout [UUID: String]) throws {
        guard revision > latestRevision else { return }; latestRevision = revision
        if spec.isHistory { guard !damaged else { throw Failure.damaged } }
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        if spec.isHistory, try names(dir).contains(where: { $0.hasPrefix(spec.damagedPrefix) && $0.hasSuffix(".json") }) {
            damaged = true; throw Failure.damaged
        }
        try ensureRegularOrAbsent(spec.fileName, directory: dir)
        guard entries.count <= spec.limit else { throw Failure.damaged }
        var bodiesFD: Int32 = -1
        if !entries.isEmpty { bodiesFD = try openBodies(dir, create: true) }
        defer { if bodiesFD >= 0 { Darwin.close(bodiesFD) } }
        var total = 0
        var nextCache: [UUID: String] = Dictionary(minimumCapacity: entries.count)
        var seenIDs: Set<UUID> = [], seenDigests: Set<String> = []
        for entry in entries {
            if spec.requireFavorite && !entry.favorite { throw Failure.damaged }
            let size = entry.byteCount
            guard size > 0, size <= ClipboardPolicy.itemBytes else { throw Failure.damaged }
            total += size
            guard total <= ClipboardPolicy.totalBytes else { throw Failure.damaged }
            guard seenIDs.insert(entry.id).inserted, seenDigests.insert(entry.digest).inserted, Self.isDigest(entry.digest) else { throw Failure.damaged }
            guard bodiesFD >= 0 else { throw Failure.damaged }
            if !entry.items.isEmpty {
                let computed = ClipboardPolicy.digest(entry.items)
                guard computed == entry.digest, cache[entry.id] == computed || ClipboardPolicy.valid(entry.items) else { throw Failure.damaged }
                guard entry.items.reduce(0, { $0 + $1.byteCount }) == size else { throw Failure.damaged }
                try writeBody(entry.items, digest: entry.digest, rawByteCount: size, bodies: bodiesFD)
            } else {
                // Unloaded entries keep the body file written by an earlier save.
                guard bodyMatches(digest: entry.digest, rawByteCount: size, bodies: bodiesFD) else { throw Failure.damaged }
            }
            nextCache[entry.id] = entry.digest
        }
        let encoded = try autoreleasepool { try JSONEncoder().encode(IndexEnvelope(version: 3, entries: entries.map(\.meta))) }
        guard encoded.count <= Self.indexLimit else { throw Failure.damaged }
        try atomicWrite(encoded, name: spec.fileName, directory: dir)
        cache = nextCache
        collectGarbage(dir, keeping: spec, digests: seenDigests)
    }
    private func clearStore(_ spec: StoreSpec, revision: UInt64, latestRevision: inout UInt64, cache: inout [UUID: String]) throws {
        guard revision > latestRevision else { return }; latestRevision = revision
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        try remove(spec.fileName, directory: dir)
        for name in try names(dir) where name.hasPrefix(spec.damagedPrefix) && name.hasSuffix(".json") { try remove(name, directory: dir) }
        if spec.isHistory { try cleanTemporaryFiles(dir) }
        guard fsync(dir) == 0 else { throw Failure.io }
        if spec.isHistory { damaged = false }
        cache = [:]
        collectGarbage(dir, keeping: spec, digests: [])
    }
    func loadSettings() throws -> ClipboardSettings? {
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        let fd = openat(dir, "preferences.json", O_RDONLY | O_NOFOLLOW)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unsafePath }; defer { Darwin.close(fd) }
        var settings = try JSONDecoder().decode(ClipboardSettings.self, from: read(fd, limit: 64 * 1024))
        settings.normalize(); return settings
    }
    func saveSettings(_ settings: ClipboardSettings) throws {
        let dir = try openDirectory(); defer { Darwin.close(dir) }
        let encoded = try JSONEncoder().encode(settings)
        guard encoded.count <= 64 * 1024 else { throw Failure.damaged }
        try atomicWrite(encoded, name: "preferences.json", directory: dir)
    }
    /// Every path component is opened relative to a trusted descriptor, with no symlink traversal.
    /// Keeping the descriptor pins the directory if another process renames a parent during a save.
    private func openDirectory() throws -> Int32 {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.pathComponents.contains("..") else { throw Failure.unsafePath }
        var components = Array(directory.pathComponents.dropFirst())
        // Darwin's system temporary URLs use /var (and callers commonly use /tmp).
        // Recognize only these fixed root aliases; never resolve caller-controlled descendants.
        if let first = components.first, first == "var" || first == "tmp",
           let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/" + first),
           target == "private/" + first || target == "/private/" + first {
            components.insert("private", at: 0)
        }
        var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard current >= 0 else { throw Failure.io }
        do {
            for component in components {
                var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if next < 0 && errno == ENOENT {
                    guard mkdirat(current, component, 0o700) == 0 || errno == EEXIST else { throw Failure.io }
                    next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                guard next >= 0 else { throw Failure.unsafePath }
                Darwin.close(current); current = next
            }
            var info = stat()
            guard fstat(current, &info) == 0, info.st_uid == getuid(), fchmod(current, 0o700) == 0 else { throw Failure.unsafePath }
            return current
        } catch { Darwin.close(current); throw error }
    }
    private func openBodies(_ dir: Int32, create: Bool) throws -> Int32 {
        var next = openat(dir, "bodies", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if next < 0 && errno == ENOENT {
            guard create else { throw Failure.damaged }
            guard mkdirat(dir, "bodies", 0o700) == 0 || errno == EEXIST else { throw Failure.io }
            next = openat(dir, "bodies", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        guard next >= 0 else { throw Failure.unsafePath }
        var info = stat()
        guard fstat(next, &info) == 0, info.st_uid == getuid(), fchmod(next, 0o700) == 0 else { Darwin.close(next); throw Failure.unsafePath }
        return next
    }
    private func read(_ fd: Int32, limit: Int) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_size >= 0, info.st_size <= limit, info.st_nlink == 1, fchmod(fd, 0o600) == 0 else { throw Failure.unsafePath }
        // Bound the read even if another process grows the already-open regular file.
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.unsafePath }; return data
    }
    private func names(_ dir: Int32) throws -> [String] {
        let copy = dup(dir); guard copy >= 0 else { throw Failure.io }
        guard let stream = fdopendir(copy) else { Darwin.close(copy); throw Failure.io }; defer { closedir(stream) }
        // dup shares the directory offset; every independent scan starts from the beginning.
        rewinddir(stream)
        var result: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
        return result
    }
    private func ensureRegularOrAbsent(_ name: String, directory dir: Int32) throws {
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Failure.io }; return
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw Failure.unsafePath }
    }
    private func remove(_ name: String, directory dir: Int32) throws {
        try ensureRegularOrAbsent(name, directory: dir)
        guard unlinkat(dir, name, 0) == 0 || errno == ENOENT else { throw Failure.io }
    }
    private func cleanTemporaryFiles(_ dir: Int32) throws {
        for name in try names(dir) where name.hasPrefix(".clipboard-") && name.hasSuffix(".tmp") { try remove(name, directory: dir) }
        if let bodies = try? openBodies(dir, create: false) {
            defer { Darwin.close(bodies) }
            for name in (try? names(bodies)) ?? [] where name.hasPrefix(".clipboard-") && name.hasSuffix(".tmp") {
                try remove(name, directory: bodies)
            }
        }
    }
    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    private func bodyMatches(digest: String, rawByteCount: Int, bodies: Int32) -> Bool {
        guard Self.isDigest(digest) else { return false }
        var info = stat()
        guard fstatat(bodies, digest, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { return false }
        let size = Int(info.st_size)
        return size >= rawByteCount && size <= min(rawByteCount + Self.bodyOverheadLimit, Self.maxBodyFileBytes)
    }
    private func writeBody(_ items: [ClipboardContent], digest: String, rawByteCount: Int, bodies: Int32) throws {
        guard Self.isDigest(digest) else { throw Failure.unsafePath }
        // Bodies are content-addressed: a body already written or verified this session needs no rewrite.
        if verifiedBodies.contains(digest), bodyMatches(digest: digest, rawByteCount: rawByteCount, bodies: bodies) { return }
        let data = Self.encodeBody(items)
        guard data.count <= Self.maxBodyFileBytes else { throw Failure.damaged }
        try atomicWrite(data, name: digest, directory: bodies)
        verifiedBodies.insert(digest)
    }
    /// Removes body files that neither index references. Skipped when the other index cannot be read,
    /// so a damaged index never loses bodies a later recovery could still use.
    private func collectGarbage(_ dir: Int32, keeping spec: StoreSpec, digests: Set<String>) {
        guard let bodies = try? openBodies(dir, create: false) else { return }
        defer { Darwin.close(bodies) }
        let other = spec.isHistory ? Self.favoritesSpec : Self.historySpec
        guard let otherDigests = readReferencedDigests(other, dir: dir) else { return }
        let referenced = digests.union(otherDigests)
        guard let bodyNames = try? names(bodies) else { return }
        for name in bodyNames where name.hasPrefix(".clipboard-") && name.hasSuffix(".tmp") {
            try? remove(name, directory: bodies)
        }
        for name in bodyNames where !name.hasPrefix(".") && !referenced.contains(name) {
            try? remove(name, directory: bodies)
            verifiedBodies.remove(name)
        }
    }
    private func readReferencedDigests(_ spec: StoreSpec, dir: Int32) -> Set<String>? {
        let fd = openat(dir, spec.fileName, O_RDONLY | O_NOFOLLOW)
        if fd < 0 { return errno == ENOENT ? [] : nil }
        defer { Darwin.close(fd) }
        guard let data = try? read(fd, limit: Self.legacyReadLimit) else { return nil }
        let version = (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version
        // An unmigrated legacy index still references its bodies; skip GC until it is split.
        guard version == 3, let index = try? JSONDecoder().decode(IndexEnvelope.self, from: data) else { return nil }
        return Set(index.entries.map(\.digest))
    }
    private static func encodeBody(_ items: [ClipboardContent]) -> Data {
        var data = Data(bodyMagic)
        func appendUInt32(_ value: UInt32) {
            let big = value.bigEndian
            withUnsafeBytes(of: big) { data.append(contentsOf: $0) }
        }
        func appendUInt64(_ value: UInt64) {
            let big = value.bigEndian
            withUnsafeBytes(of: big) { data.append(contentsOf: $0) }
        }
        appendUInt32(UInt32(items.count))
        for item in items {
            let keys = item.representations.keys.sorted()
            appendUInt32(UInt32(keys.count))
            for key in keys {
                let keyBytes = Data(key.utf8)
                appendUInt32(UInt32(keyBytes.count))
                data.append(keyBytes)
                let value = item.representations[key] ?? Data()
                appendUInt64(UInt64(value.count))
                data.append(value)
            }
        }
        return data
    }
    private static func decodeBody(_ data: Data) throws -> [ClipboardContent] {
        let start = data.startIndex
        var offset = 4
        func readUInt32() throws -> Int {
            guard data.count - offset >= 4 else { throw Failure.damaged }
            let i = start + offset
            offset += 4
            return Int(UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3]))
        }
        func readUInt64() throws -> Int {
            guard data.count - offset >= 8 else { throw Failure.damaged }
            let i = start + offset
            offset += 8
            var value: UInt64 = 0
            for byte in 0..<8 { value = (value << 8) | UInt64(data[i + byte]) }
            guard value <= UInt64(Int32.max) else { throw Failure.damaged }
            return Int(value)
        }
        guard data.count >= 8, data.starts(with: bodyMagic) else { throw Failure.damaged }
        let itemCount = try readUInt32()
        guard itemCount <= 16 else { throw Failure.damaged }
        var items: [ClipboardContent] = []
        items.reserveCapacity(itemCount)
        for _ in 0..<itemCount {
            let repCount = try readUInt32()
            guard repCount <= 8 else { throw Failure.damaged }
            var representations: [String: Data] = [:]
            for _ in 0..<repCount {
                let keyLength = try readUInt32()
                guard keyLength > 0, keyLength <= 256, data.count - offset >= keyLength else { throw Failure.damaged }
                let keySlice = data[(start + offset)..<(start + offset + keyLength)]
                guard let key = String(data: keySlice, encoding: .utf8) else { throw Failure.damaged }
                offset += keyLength
                let valueLength = try readUInt64()
                guard data.count - offset >= valueLength else { throw Failure.damaged }
                representations[key] = Data(data[(start + offset)..<(start + offset + valueLength)])
                offset += valueLength
            }
            guard representations.count == repCount else { throw Failure.damaged }
            items.append(ClipboardContent(representations: representations))
        }
        guard offset == data.count else { throw Failure.damaged }
        return items
    }
    private func atomicWrite(_ data: Data, name: String, directory dir: Int32) throws {
        try ensureRegularOrAbsent(name, directory: dir)
        let temporary = ".clipboard-\(UUID().uuidString).tmp"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.io }; defer { Darwin.close(fd); unlinkat(dir, temporary, 0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.io }; offset += count
            }
        }
        guard fsync(fd) == 0 else { throw Failure.io }
        try ensureRegularOrAbsent(name, directory: dir)
        guard renameat(dir, temporary, dir, name) == 0, fsync(dir) == 0 else { throw Failure.io }
    }
}
