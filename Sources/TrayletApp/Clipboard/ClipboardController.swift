import Foundation
import Combine

@MainActor final class ClipboardController: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var ignoringNextCopy = false
    @Published private(set) var entries: [ClipboardEntry] = [] {
        didSet {
            visibleEntriesCache = nil
            if !displays.isEmpty {
                if entries.isEmpty {
                    displays.removeAll(keepingCapacity: false)
                } else {
                    let ids = Set(entries.map(\.id))
                    if displays.keys.contains(where: { !ids.contains($0) }) {
                        displays = displays.filter { ids.contains($0.key) }
                    }
                }
            }
        }
    }
    /// Row text, kind and search text derived once per entry; entry bodies never change after capture.
    private var displays: [UUID: ClipboardDisplay] = [:]
    func display(_ entry: ClipboardEntry) -> ClipboardDisplay {
        if let cached = displays[entry.id] { return cached }
        let value = ClipboardDisplay(entry); displays[entry.id] = value; return value
    }
    @Published private(set) var settings: ClipboardSettings
    @Published var query = "" { didSet { if query != oldValue { visibleEntriesCache = nil; reconcileVisibleSelection() } } }
    @Published var favoritesOnly = false { didSet { if favoritesOnly != oldValue { visibleEntriesCache = nil; reconcileVisibleSelection() } } }
    @Published var kindFilter: ClipboardKindFilter = .all { didSet { if kindFilter != oldValue { visibleEntriesCache = nil; reconcileVisibleSelection() } } }
    @Published var selectedID: UUID?
    @Published private(set) var pendingDeletionID: UUID?
    @Published private(set) var message: String?
    @Published private(set) var canRetryFavoritesLoading = false
    @Published private(set) var isHibernated = false
    static let defaultHibernationThresholdBytes = 4 * 1_024 * 1_024
    /// Bodies loaded on demand stay resident until this many bytes; the oldest bodies drop first.
    static let bodyCacheBudgetBytes = 8 * 1_024 * 1_024
    var onDidBackgroundMutation: (() -> Void)?
    private var hydrationTask: Task<Void, Never>?
    private var hydrationGeneration: UInt64 = 0
    private var bodyTasks: [String: Task<[ClipboardContent]?, Never>] = [:]
    private var bodyGeneration: UInt64 = 0
    private let source: any ClipboardSource
    private let writer: any ClipboardWriting
    private let archive: (any ClipboardArchiving)?
    private let clock: () -> Date
    private var baseline = 0
    private var revision: UInt64 = 0
    private var lifecycle: UInt64 = 0
    private var runRevision: UInt64 = 0
    private var settingsRevision: UInt64 = 0
    private var persistenceRevision: UInt64 = 0
    private var favoritesRevision: UInt64 = 0
    private var favoritesLoaded = false
    private var favoritesNeedPersistence = false
    /// Local per-item decisions made before the separate favorites snapshot returns.
    private var pendingFavoriteDigests: Set<String> = []
    // An empty view before startup finishes is not an authoritative empty archive.
    private var bodyReady = false
    private var historyNeedsPersistence = false
    private var needsBudgetPrune = true
    private var nextExpirationCheck: Date?
    private var newestNonFavoriteCapture: Date?
    private var lastPruneNow: Date?
    private let marker = UUID().uuidString
    private var selfGeneration: Int?
    private var timer: Task<Void, Never>?

    init(source: any ClipboardSource, writer: any ClipboardWriting, archive: (any ClipboardArchiving)? = nil,
         settings: ClipboardSettings = .init(), clock: @escaping () -> Date = Date.init) {
        self.source = source; self.writer = writer; self.archive = archive; self.settings = settings; self.clock = clock
        favoritesLoaded = archive == nil
        self.settings.normalize()
    }
    private var visibleEntriesCache: [ClipboardEntry]?
    var filteredEntries: [ClipboardEntry] {
        if let visibleEntriesCache { return visibleEntriesCache }
        let visible: [ClipboardEntry]
        if favoritesOnly {
            visible = entries.filter {
                $0.favorite
                && kindFilter.matches(display($0).kind)
                && (query.isEmpty || display($0).text.localizedCaseInsensitiveContains(query) || $0.application.localizedCaseInsensitiveContains(query))
            }
        } else {
            visible = entries.enumerated()
                .filter { _, entry in
                    kindFilter.matches(display(entry).kind)
                    && (query.isEmpty || display(entry).text.localizedCaseInsensitiveContains(query) || entry.application.localizedCaseInsensitiveContains(query))
                }
                .sorted { lhs, rhs in
                    if lhs.element.capturedAt != rhs.element.capturedAt {
                        return lhs.element.capturedAt > rhs.element.capturedAt
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)
        }
        visibleEntriesCache = visible
        return visible
    }
    var selectedEntry: ClipboardEntry? { filteredEntries.first { $0.id == selectedID } }
    func reconcileVisibleSelection() {
        guard let selectedID else { return }
        if !filteredEntries.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
    }
    func moveVisibleSelection(by offset: Int) {
        let visible = filteredEntries
        guard !visible.isEmpty else { selectedID = nil; return }
        guard let index = visible.firstIndex(where: { $0.id == selectedID }) else { selectedID = visible.first?.id; return }
        guard offset != 0 else { return }
        selectedID = visible[min(visible.count - 1, max(0, index + (offset < 0 ? -1 : 1)))].id
    }
    func enable(poll: Bool = false) async {
        guard !enabled else { return }
        enabled = true; lifecycle &+= 1; runRevision &+= 1
        isHibernated = false; hydrationTask?.cancel(); hydrationTask = nil
        favoritesLoaded = archive == nil
        canRetryFavoritesLoading = false
        let run = runRevision
        defer { if poll, enabled, run == runRevision { startPolling() } }
        let token = lifecycle
        let persistenceToken = persistenceRevision
        let favoritesToken = favoritesRevision
        let settingsToken = settingsRevision
        baseline = source.generation // Start after the current content; never backfill.
        if let archive {
            do {
                let loaded = try await archive.loadHistoryIndex()
                guard enabled, token == lifecycle else { return }
                if persistenceToken == persistenceRevision {
                    // Favorite mutations during startup supersede copies in the full-history snapshot.
                    var restored = favoritesToken == favoritesRevision ? loaded : loaded.filter { !$0.favorite }
                    if !pendingFavoriteDigests.isEmpty {
                        restored.removeAll { pendingFavoriteDigests.contains($0.digest) }
                        restored += entries.filter { pendingFavoriteDigests.contains($0.digest) }
                    }
                    // Keep a favorite prefix even if the separate favorites file cannot be read.
                    entries = restored.filter(\.favorite) + restored.filter { !$0.favorite }
                    bodyReady = true; needsBudgetPrune = true; prune()
                    if historyNeedsPersistence || settingsToken != settingsRevision || favoritesToken != favoritesRevision || !pendingFavoriteDigests.isEmpty {
                        await persist()
                    }
                }
            } catch { message = "本机历史无法读取，已隔离或暂停保存。可清空后重新开始。" }
        } else {
            bodyReady = true
        }
        await loadFavorites(token: token)
        if enabled, token == lifecycle, !isHibernated {
            await preloadBodies(budget: Self.defaultHibernationThresholdBytes)
        }
        reconcileVisibleSelection()
    }
    /// Favorites saved earlier return independently of the full history; they are merged by digest, never duplicated.
    private func loadFavorites(token: UInt64) async {
        guard let archive else { return }
        let version = favoritesRevision
        do {
            let saved = try await archive.loadFavoritesIndex()
            guard enabled, token == lifecycle, version == favoritesRevision else { return }
            canRetryFavoritesLoading = false
            if message == "收藏文件无法读取；收藏保存已暂停。" { message = nil }
            var orderedIDs: [UUID] = []
            for var favorite in saved {
                guard !pendingFavoriteDigests.contains(favorite.digest) else { continue }
                favorite.favorite = true
                if let index = entries.firstIndex(where: { $0.digest == favorite.digest }) {
                    entries[index].favorite = true; orderedIDs.append(entries[index].id)
                }
                else { entries.append(favorite); orderedIDs.append(favorite.id) }
            }
            let favorites = entries.filter(\.favorite)
            let byID = Dictionary(uniqueKeysWithValues: favorites.map { ($0.id, $0) })
            let orderedSet = Set(orderedIDs)
            entries = orderedIDs.compactMap { byID[$0] } + favorites.filter { !orderedSet.contains($0.id) }
                + entries.filter { !$0.favorite }.sorted { $0.capturedAt > $1.capturedAt }
            favoritesLoaded = true; pendingFavoriteDigests.removeAll(); needsBudgetPrune = true; prune()
            reconcileVisibleSelection()
            if favoritesNeedPersistence { await persistFavorites() }
            if historyNeedsPersistence { await persist() }
        } catch {
            guard enabled, token == lifecycle, version == favoritesRevision else { return }
            if let failure = error as? ClipboardArchive.Failure, case .damaged = failure {
                canRetryFavoritesLoading = false
                // The archive has preserved the damaged original separately; a new file is safe.
                message = "收藏文件无法读取，已隔离；新收藏仍会保存。"; favoritesLoaded = true
                pendingFavoriteDigests.removeAll()
                if favoritesNeedPersistence { await persistFavorites() }
                if historyNeedsPersistence { await persist() }
            } else {
                // A transient/unsafe read gives no authoritative saved set. Keep local decisions for a retry.
                message = "收藏文件无法读取；收藏保存已暂停。"
                canRetryFavoritesLoading = true
            }
        }
    }
    /// Retry only the failed favorites read; recording state and the clipboard baseline stay intact.
    func retryFavoritesLoading() async {
        guard enabled, canRetryFavoritesLoading else { return }
        canRetryFavoritesLoading = false
        await loadFavorites(token: lifecycle)
    }
    private func startPolling() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700), tolerance: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                await self.refresh()
            }
        }
    }
    func setIgnoringNextCopy(_ value: Bool) {
        guard enabled || !value else { return }
        if value || ignoringNextCopy { baseline = source.generation }
        ignoringNextCopy = value
    }
    func releaseCaches() {
        displays.removeAll(keepingCapacity: false)
        visibleEntriesCache = nil
    }

    /// Drops body bytes while keeping metadata so the list, search and pruning still work without disk reads.
    func hibernateIfHeavy(thresholdBytes: Int = ClipboardController.defaultHibernationThresholdBytes) {
        guard enabled, !isHibernated, bodyReady, favoritesLoaded,
              !historyNeedsPersistence, !favoritesNeedPersistence,
              archive is ClipboardArchive else { return }
        let totalBytes = entries.reduce(0) { $0 + $1.byteCount }
        guard totalBytes > thresholdBytes else { return }
        bodyGeneration &+= 1
        entries = entries.map { var entry = $0; entry.items = []; return entry }
        isHibernated = true
        displays.removeAll(keepingCapacity: false)
        visibleEntriesCache = nil
        MemoryReclaimer.reclaimDeferred()
    }

    /// Restores only the newest bodies that fit the preload budget; the rest load on demand.
    func hydrateIfNeeded() async {
        guard enabled, isHibernated, archive != nil else { return }
        if let existing = hydrationTask {
            await existing.value
            return
        }
        let token = lifecycle
        hydrationGeneration &+= 1
        let gen = hydrationGeneration
        let task = Task { @MainActor [weak self] in
            guard let self, self.enabled, token == self.lifecycle, self.isHibernated else { return }
            await self.preloadBodies(budget: Self.defaultHibernationThresholdBytes)
            guard self.enabled, token == self.lifecycle, self.isHibernated else { return }
            self.isHibernated = false
            self.reconcileVisibleSelection()
        }
        hydrationTask = task
        await task.value
        if hydrationGeneration == gen { hydrationTask = nil }
    }

    private func preloadBodies(budget: Int) async {
        let order = entries.sorted { $0.capturedAt > $1.capturedAt }
        var loaded = entries.reduce(0) { $0 + ($1.items.isEmpty ? 0 : $1.byteCount) }
        for entry in order where loaded < budget {
            guard let current = entries.first(where: { $0.id == entry.id }), current.items.isEmpty else { continue }
            guard loaded + current.byteCount <= budget else { continue }
            guard await loadBody(for: entry.id) != nil else { continue }
            loaded += current.byteCount
        }
    }

    /// True when the entry exists but its body still lives on disk.
    func needsBodyLoad(_ id: UUID) -> Bool {
        guard let entry = entries.first(where: { $0.id == id }) else { return false }
        return entry.items.isEmpty
    }

    /// Loads one entry body from disk on demand, coalescing concurrent requests and bounding resident bodies.
    @discardableResult
    func loadBody(for id: UUID) async -> [ClipboardContent]? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        if !entries[index].items.isEmpty { return entries[index].items }
        guard let archive else { return nil }
        let entry = entries[index]
        let gen = bodyGeneration
        let task: Task<[ClipboardContent]?, Never>
        if let existing = bodyTasks[entry.digest] {
            task = existing
        } else {
            task = Task {
                guard let items = try? await archive.loadBody(digest: entry.digest),
                      ClipboardPolicy.digest(items) == entry.digest else { return nil }
                return items
            }
            bodyTasks[entry.digest] = task
        }
        let items = await task.value
        bodyTasks[entry.digest] = nil
        guard let items, gen == bodyGeneration,
              let current = entries.firstIndex(where: { $0.id == id }), entries[current].digest == entry.digest else { return items }
        if entries[current].items.isEmpty {
            entries[current].items = items
            displays.removeValue(forKey: id)
            evictBodiesIfNeeded(keeping: id)
        }
        return entries[current].items
    }

    /// Entry with its body attached, for image actions that decode the original bytes.
    func entryWithBody(_ id: UUID) async -> ClipboardEntry? {
        _ = await loadBody(for: id)
        return entries.first(where: { $0.id == id })
    }

    private func evictBodiesIfNeeded(keeping keep: UUID?) {
        var total = entries.reduce(0) { $0 + ($1.items.isEmpty ? 0 : $1.byteCount) }
        guard total > Self.bodyCacheBudgetBytes else { return }
        for entry in entries.filter({ !$0.items.isEmpty && $0.id != keep }).sorted(by: { $0.capturedAt < $1.capturedAt }) {
            guard total > Self.bodyCacheBudgetBytes else { break }
            guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { continue }
            entries[index].items = []
            displays.removeValue(forKey: entry.id)
            total -= entry.byteCount
        }
    }

    @discardableResult
    func copyLoadingBody(_ id: UUID, format: ClipboardCopyFormat = .original) async -> Bool {
        if needsBodyLoad(id) { _ = await loadBody(for: id) }
        return copy(id, format: format)
    }

    /// Synchronous copy when the body is resident; nil means the saved body must load from disk first.
    func copyIfLoaded(_ id: UUID, format: ClipboardCopyFormat = .original) -> Bool? {
        needsBodyLoad(id) ? nil : copy(id, format: format)
    }

    func refresh() async {
        guard enabled else { return }
        if isHibernated {
            let now = clock()
            if shouldPrune(now: now) {
                await hydrateIfNeeded()
                guard enabled, !isHibernated else { return }
                prune(now: now)
                if historyNeedsPersistence { await persist() }
                onDidBackgroundMutation?()
            } else {
                lastPruneNow = now
            }
        } else {
            pruneIfNeeded()
            if historyNeedsPersistence { await persist() }
        }
        guard enabled else { return }
        let generation = source.generation
        guard generation != baseline else { return }
        baseline = generation
        // Exact writes returned by our writer do not consume the user's next external exclusion.
        if selfGeneration == generation { selfGeneration = nil; return }
        selfGeneration = nil
        if ignoringNextCopy {
            ignoringNextCopy = false
            message = "已忽略一次复制。"
            return // Do not materialize even a sensitive, excluded or unsupported body.
        }
        guard let snapshot = source.read(expectedGeneration: generation, excluding: settings.excludedApplications, policy: settings.capturePolicy),
              snapshot.generation == generation, source.generation == generation, !snapshot.sensitive,
              !snapshot.application.isEmpty, !settings.excludedApplications.contains(snapshot.application) else { return }
        let items = snapshot.items
        let alreadyValidated = snapshot.validated
        let totalBytes = items.reduce(0) { $0 + $1.byteCount }
        let digest: String?
        if totalBytes > 64 * 1024 {
            let token = lifecycle
            digest = await Task.detached(priority: .userInitiated) {
                guard alreadyValidated || ClipboardPolicy.valid(items) else { return nil }
                return ClipboardPolicy.digest(items)
            }.value
            guard enabled, token == lifecycle, !Task.isCancelled else { return }
        } else {
            guard alreadyValidated || ClipboardPolicy.valid(items) else { return }
            digest = ClipboardPolicy.digest(items)
        }
        guard let digest else { return }
        if isHibernated {
            await hydrateIfNeeded()
            guard enabled, !isHibernated, !Task.isCancelled else { return }
        }
        if message == "已忽略一次复制。" { message = nil }
        if let index = entries.firstIndex(where: { $0.digest == digest }) {
            var entry = entries.remove(at: index); entry.capturedAt = clock(); entry.application = snapshot.application; entry.items = items
            entries.insert(entry, at: entry.favorite ? index : entries.prefix(while: \.favorite).count)
            if entry.favorite {
                await persistFavorites()
                onDidBackgroundMutation?()
                return
            }
        } else {
            entries.insert(ClipboardEntry(id: UUID(), digest: digest, items: items, capturedAt: clock(), favorite: false, application: snapshot.application), at: entries.prefix(while: \.favorite).count)
        }
        historyNeedsPersistence = true; needsBudgetPrune = true
        prune(); await persist()
        onDidBackgroundMutation?()
    }
    func loadPreferences() async {
        guard let archive else { return }
        do { if let value = try await archive.loadSettings(), !enabled, settingsRevision == 0 { settings = value } }
        catch { message = "剪贴板偏好无法读取，使用默认设置。" }
    }
    func updateSettings(_ value: ClipboardSettings) async {
        await hydrateIfNeeded()
        let previousPolicy = settings.capturePolicy
        settingsRevision &+= 1; let settingsToken = settingsRevision
        settings = value; settings.normalize(); needsBudgetPrune = true; prune()
        if enabled, settings.capturePolicy != previousPolicy { baseline = source.generation }
        if let archive { do { try await archive.saveSettings(settings) } catch { message = "偏好保存失败。" } }
        guard settingsToken == settingsRevision else { return }
        if historyNeedsPersistence { await persist() }
    }
    static let favoritesLimit = ClipboardArchive.favoritesLimit
    var orderedFavoriteIDs: [UUID] { entries.prefix(while: \.favorite).map(\.id) }
    /// Reorders the complete favorite set. A failed save keeps the intended order in memory.
    @discardableResult func reorderFavorites(_ ids: [UUID]) async -> Bool {
        await hydrateIfNeeded()
        let current = orderedFavoriteIDs
        guard favoritesLoaded, query.isEmpty, kindFilter == .all, ids.count == current.count, Set(ids).count == ids.count, Set(ids) == Set(current) else { return false }
        if ids == current {
            guard favoritesNeedPersistence else { return true }
            let saved = await persistFavorites()
            return saved && orderedFavoriteIDs == ids
        }
        let favoritePrefix = entries.prefix(while: \.favorite)
        let favorites = Dictionary(uniqueKeysWithValues: favoritePrefix.map { ($0.id, $0) })
        entries = ids.compactMap { favorites[$0] } + entries.dropFirst(favoritePrefix.count)
        let saved = await persistFavorites()
        return saved && orderedFavoriteIDs == ids
    }
    /// Favoriting copies the content to a local file that retention and the history limits never remove.
    func toggleFavorite(_ id: UUID) async {
        await hydrateIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if !entries[index].favorite {
            let saved = entries.prefix(while: \.favorite)
            guard saved.count < Self.favoritesLimit, saved.reduce(0, { $0 + $1.byteCount }) + entries[index].byteCount <= ClipboardPolicy.totalBytes else {
                message = "收藏已达上限（200 条或 32 MiB），请先取消部分收藏。"; return
            }
        }
        var entry = entries.remove(at: index)
        entry.favorite.toggle()
        if !favoritesLoaded { pendingFavoriteDigests.insert(entry.digest) }
        if entry.favorite {
            // A new pin joins the end of the manually ordered favorites.
            entries.insert(entry, at: entries.prefix(while: \.favorite).count)
        } else {
            let position = entries.firstIndex { !$0.favorite && $0.capturedAt < entry.capturedAt } ?? entries.endIndex
            entries.insert(entry, at: position)
        }
        historyNeedsPersistence = true; needsBudgetPrune = true
        reconcileVisibleSelection()
        // Write the index that gains the body reference first so body garbage collection never deletes it.
        if entry.favorite {
            await persistFavorites(); await persist()
        } else {
            await persist(); await persistFavorites()
        }
    }
    var hasFavorites: Bool { entries.first?.favorite == true }
    func requestDeletion(_ id: UUID) { pendingDeletionID = entries.contains(where: { $0.id == id }) ? id : nil }
    func cancelDeletion() { pendingDeletionID = nil }
    func confirmDeletion() async {
        guard let id = pendingDeletionID else { return }
        pendingDeletionID = nil
        await delete(id)
    }
    func delete(_ id: UUID) async {
        await hydrateIfNeeded()
        let deleted = entries.first(where: { $0.id == id })
        let wasFavorite = deleted?.favorite == true
        let pendingFavoriteChange = !favoritesLoaded && deleted != nil
        if pendingFavoriteChange, let deleted { pendingFavoriteDigests.insert(deleted.digest) }
        entries.removeAll { $0.id == id }; if selectedID == id { selectedID = nil }
        reconcileVisibleSelection()
        if deleted != nil && !wasFavorite { historyNeedsPersistence = true; needsBudgetPrune = true }
        if wasFavorite || pendingFavoriteChange { await persistFavorites() }
        if historyNeedsPersistence { await persist() }
    }
    /// Explicit, separately confirmed removal of every saved favorite, including the local file.
    func deleteAllFavorites() async {
        await hydrateIfNeeded()
        canRetryFavoritesLoading = false
        entries.removeAll(where: \.favorite)
        reconcileVisibleSelection()
        favoritesRevision &+= 1
        let version = favoritesRevision
        favoritesLoaded = true
        pendingFavoriteDigests.removeAll()
        if let archive {
            favoritesNeedPersistence = true
            do {
                try await archive.clearFavorites(revision: version)
                if version == favoritesRevision { favoritesNeedPersistence = false }
            } catch { message = "收藏删除失败，请检查文件权限。" }
        }
        if historyNeedsPersistence { await persist() }
    }
    func clear() async {
        await hydrateIfNeeded()
        persistenceRevision &+= 1; entries = entries.filter(\.favorite); selectedID = nil; selfGeneration = nil
        bodyReady = true
        historyNeedsPersistence = false; needsBudgetPrune = true
        nextExpirationCheck = nil; newestNonFavoriteCapture = nil
        pendingDeletionID = nil
        if enabled { baseline = source.generation }
        await removeArchive()
    }
    @discardableResult func copy(_ id: UUID, format: ClipboardCopyFormat = .original) -> Bool {
        prune()
        guard let entry = filteredEntries.first(where: { $0.id == id }), ClipboardPolicy.valid(entry.items) else { return false }
        let output: [ClipboardContent]
        switch format {
        case .original: output = entry.items
        case .plainText:
            guard let text = entry.plainText else { message = "此条目没有可复制的文本。"; return false }
            output = [.text(text)]
            // Joining several items adds separators; recheck the outgoing budget before clearing anything.
            guard ClipboardPolicy.valid(output) else { message = "纯文本超过复制上限。"; return false }
        }
        switch writer.write(output, marker: marker) {
        case .copied(let generation):
            selfGeneration = generation
            if let message, Self.copyErrorMessages.contains(message) {
                self.message = nil
            }
            return true
        case .changed: message = "剪贴板已被其他应用修改，请重试。"
        case .failed: message = "复制失败，当前剪贴板可能已清空。"
        }
        return false
    }
    private static let copyErrorMessages: Set<String> = [
        "此条目没有可复制的文本。",
        "纯文本超过复制上限。",
        "剪贴板已被其他应用修改，请重试。",
        "复制失败，当前剪贴板可能已清空。"
    ]
    func stop() {
        timer?.cancel(); timer = nil; enabled = false; ignoringNextCopy = false; canRetryFavoritesLoading = false; lifecycle &+= 1; runRevision &+= 1
        hydrationTask?.cancel(); hydrationTask = nil
        bodyGeneration &+= 1; bodyTasks.removeAll()
    }
    func shutdown() async {
        let wasHibernated = isHibernated
        if wasHibernated && (historyNeedsPersistence || favoritesNeedPersistence) {
            await hydrateIfNeeded()
        }
        stop(); let token = lifecycle
        if !isHibernated {
            pruneIfNeeded()
            if favoritesNeedPersistence && favoritesLoaded { await persistFavorites() }
            if historyNeedsPersistence { await persist() }
        }
        guard token == lifecycle else { return }
        isHibernated = false
        entries = []; displays.removeAll(keepingCapacity: false); visibleEntriesCache = nil
        selectedID = nil; pendingDeletionID = nil; bodyReady = false
        favoritesLoaded = archive == nil
        favoritesNeedPersistence = false
        historyNeedsPersistence = false
        needsBudgetPrune = true
        nextExpirationCheck = nil; newestNonFavoriteCapture = nil; lastPruneNow = nil
        pendingFavoriteDigests.removeAll()
    }
    private func shouldPrune(now: Date) -> Bool {
        let clockWentBackward = lastPruneNow.map { now < $0 } ?? true
        let reachedExpiry = nextExpirationCheck.map { now >= $0 } ?? false
        let futureExceeded = newestNonFavoriteCapture.map { $0 > now.addingTimeInterval(60) } ?? false
        return needsBudgetPrune || clockWentBackward || reachedExpiry || futureExceeded
    }
    /// O(1) fast path for idle 700ms polls: only scans entries when the budget changed, an item reached expiry, or the clock jumped.
    private func pruneIfNeeded() {
        let now = clock()
        if shouldPrune(now: now) {
            prune(now: now)
        } else {
            lastPruneNow = now
        }
    }
    /// Runs on every mutation or expiry, so it only publishes when something is actually removed; otherwise open views would redraw every tick.
    private func prune(now: Date? = nil) {
        let now = now ?? clock()
        let retention = Double(settings.retentionDays) * 86400
        let cutoff = now.addingTimeInterval(-retention), future = now.addingTimeInterval(60)
        // Bodies are immutable and validated when captured or loaded. Polling only needs metadata.
        // Favorites are saved on purpose and exempt from retention, the count limit and the history size budget.
        var kept = 0, size = 0
        var earliestNonFavorite: Date?
        var latestNonFavorite: Date?
        let remaining = entries.filter { entry in
            if entry.favorite { return true }
            guard entry.capturedAt > cutoff, entry.capturedAt <= future else { return false }
            kept += 1; size += entry.byteCount
            guard kept <= settings.maximumCount && size <= ClipboardPolicy.totalBytes else { return false }
            if earliestNonFavorite == nil || entry.capturedAt < earliestNonFavorite! { earliestNonFavorite = entry.capturedAt }
            if latestNonFavorite == nil || entry.capturedAt > latestNonFavorite! { latestNonFavorite = entry.capturedAt }
            return true
        }
        lastPruneNow = now
        needsBudgetPrune = false
        nextExpirationCheck = earliestNonFavorite?.addingTimeInterval(retention)
        newestNonFavoriteCapture = latestNonFavorite
        if remaining.count != entries.count {
            entries = remaining; historyNeedsPersistence = true
            reconcileVisibleSelection()
        }
    }
    private func persist() async {
        guard bodyReady, let archive else { return }
        revision &+= 1; let version = revision
        // Persist ordinary history separately from favorites.json so favorites' own 200-item/32 MiB budget never collides with archive.json.
        let snapshot = entries.filter { !$0.favorite }
        do {
            try await archive.replace(snapshot, revision: version)
            if revision == version { historyNeedsPersistence = false }
        }
        catch { message = "本机保存失败；内存历史仍可使用。" }
    }
    @discardableResult private func persistFavorites() async -> Bool {
        guard let archive else { return true }
        // Until loading finishes this is only a partial set; never overwrite unknown saved favorites.
        guard favoritesLoaded else { favoritesNeedPersistence = true; return false }
        favoritesRevision &+= 1; let version = favoritesRevision
        let snapshot = entries.filter(\.favorite)
        favoritesNeedPersistence = true
        do {
            try await archive.replaceFavorites(snapshot, revision: version)
            if version == favoritesRevision { favoritesNeedPersistence = false; return true }
            return false
        }
        catch { message = "收藏保存失败；内存中仍保留。"; return false }
    }
    private func removeArchive() async {
        guard let archive else { return }; revision &+= 1
        do { try await archive.clear(revision: revision) } catch { message = "本机历史删除失败，请检查文件权限。" }
    }
}
