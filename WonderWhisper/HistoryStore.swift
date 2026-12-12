import Foundation
import AppKit
import OSLog

@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = [] {
        didSet { cachedDisplayEntries = nil }
    }
    /// Other Macs' entries from iCloud sync, kept apart: never saved here and never counted by
    /// retention. The history limit is this Mac's own; every imported entry is shown.
    @Published private(set) var importedEntries: [HistoryEntry] = [] {
        didSet { cachedDisplayEntries = nil }
    }
    /// `displayEntries`, built once per change of `entries` or `importedEntries` rather than on
    /// every read (the sidebar counts and the Timeline both read it on each render).
    private var cachedDisplayEntries: [HistoryEntry]?
    /// How many times `displayEntries` was rebuilt; lets tests see the cache hold.
    private(set) var displayEntriesBuildCount = 0
    private(set) var importedOrigins: [UUID: String] = [:]
    /// Called before a user's delete removes anything; false means it couldn't be recorded
    /// for sync and must not happen yet.
    var onUserDelete: ((UUID) -> RecordDeletePolicy)?
    @Published private(set) var hasMoreEntries: Bool = false
    @Published var isLoadingMore: Bool = false
    @Published var maxEntries: Int {
        didSet {
            if maxEntries < 1 { maxEntries = 1 }
            defaults.set(maxEntries, forKey: Self.defaultsMaxKey)
            enforceMaxEntries()
        }
    }

    private let defaults: UserDefaults
    /// Bumped by every `refresh()`. A load or page decoded before the bump finishes for nothing:
    /// it must not put back entries the refresh dropped (records sync just moved to the bin).
    private(set) var loadGeneration = 0
    private let baseDir: URL
    private let entriesDir: URL
    private let audioDir: URL
    private let imageDir: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return e
    }()
    
    // Pagination support
    private let pageSize = 20 // Number of entries to load at once
    private var allEntryFiles: [URL] = []
    private var currentIndex = 0
    private var isInitialized = false  // Guard against duplicate initialization
    private var isLoadingInitial = false  // Track if initial load is in progress
    /// Write-side retention that ran while the first listing was still loading could not see the
    /// unloaded files; it runs again once the listing is in. A plain load never sets this.
    private var pendingRetentionPrune = false
    private var initialLoadWorkItem: DispatchWorkItem?  // Track background work for cancellation
    private let backgroundQueue = DispatchQueue(label: "com.wonderwhisper.history", qos: .utility)

    init(directory: URL? = nil, defaults: UserDefaults = AppConfig.defaults) {
       self.defaults = defaults
       let fm = FileManager.default
       let base = directory ?? AppStoragePaths.appSupportRoot(fileManager: fm)
           .appendingPathComponent("History", isDirectory: true)
       self.baseDir = base
       self.entriesDir = base.appendingPathComponent("entries", isDirectory: true)
       self.audioDir = base.appendingPathComponent("audio", isDirectory: true)
       self.imageDir = base.appendingPathComponent("images", isDirectory: true)
       try? fm.createDirectory(at: self.entriesDir, withIntermediateDirectories: true)
       try? fm.createDirectory(at: self.audioDir, withIntermediateDirectories: true)
       try? fm.createDirectory(at: self.imageDir, withIntermediateDirectories: true)
       // `didSet` does not run here, so a bad stored limit (zero, negative) is clamped by hand:
       // the loads below slice and prefix by it.
       let persisted = defaults.object(forKey: Self.defaultsMaxKey) as? Int
       self.maxEntries = Self.clampedLimit(persisted)
       
       // Load initial page of entries
       loadInitialEntries()
    }

    func loadInitialEntries() {
        guard !isInitialized && !isLoadingInitial else { return }
        isInitialized = true
        isLoadingInitial = true
        
        // Cancel any pending initial load work
        initialLoadWorkItem?.cancel()
        
        // List the files and decode the kept entries in one background pass, then publish them
        // in a single update. Loading them 20 at a time published once per page, and every
        // update re-rendered the views observing the store.
        let limit = max(0, maxEntries)
        let generation = loadGeneration
        // `allEntryFiles` and `currentIndex` belong to the main actor: the scan returns its
        // listing, and only the main actor stores it.
        let entriesDir = entriesDir
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let listing = Self.listEntryFiles(in: entriesDir)
            let endIndex = min(limit, listing.count)
            let files = Array(listing[0..<endIndex])
            let loaded = self.decodeEntries(files)

            DispatchQueue.main.async { [weak self] in
                guard let self = self, generation == self.loadGeneration else { return }
                self.isLoadingInitial = false
                self.allEntryFiles = listing
                self.currentIndex = 0
                self.finishPage(
                    loaded, endIndex: endIndex, readAny: !files.isEmpty, generation: generation
                )
                if self.pendingRetentionPrune {
                    self.pendingRetentionPrune = false
                    self.enforceMaxEntries()
                }
            }
        }
        
        initialLoadWorkItem = workItem
        backgroundQueue.async(execute: workItem)
    }
    
    /// The entry files, newest first. Runs on `backgroundQueue` and touches no store state.
    nonisolated private static func listEntryFiles(in entriesDir: URL) -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]
        let keySet = Set(keys)
        
        // Use shallow enumeration without prefetching all metadata upfront
        // This avoids the expensive I/O of reading all file metadata at once
        var filesByDate: [(url: URL, date: Date)] = []
        
        guard let enumerator = fm.enumerator(
            at: entriesDir, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return [] }
        
        for case let fileURL as URL in enumerator {
            // Only process JSON files
            guard fileURL.pathExtension.lowercased() == "json" else { continue }
            
            // One metadata read per file serves both dates (prefetched by the enumerator).
            let values = try? fileURL.resourceValues(forKeys: keySet)
            let date = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            
            filesByDate.append((url: fileURL, date: date))
        }
        
        // Sort only once at the end, using pre-fetched dates
        return filesByDate.sorted { $0.date > $1.date }.map { $0.url }
    }
    
    func loadNextPage() {
        guard !isLoadingMore else { return }
        
        isLoadingMore = true
        // Never past the limit, so loading a page can't trim (and delete) an entry.
        let pageSize = min(self.pageSize, max(0, maxEntries - entries.count))
        let generation = loadGeneration
        // The page's files are picked on the main actor; the queue only decodes them.
        let start = min(currentIndex, allEntryFiles.count)
        let endIndex = min(start + pageSize, allEntryFiles.count)
        let filesToLoad = Array(allEntryFiles[start..<endIndex])

        backgroundQueue.async { [weak self] in
            guard let self = self else { return }
            let newEntries = self.decodeEntries(filesToLoad)

            DispatchQueue.main.async {
                self.finishPage(
                    newEntries, endIndex: endIndex, readAny: !filesToLoad.isEmpty,
                    generation: generation
                )
            }
        }
    }

    /// Publishes a loaded page. Loading never deletes: an append that landed while the page was
    /// read can leave less room than the read was given, so only what fits is shown and the
    /// rest stays on disk. Retention on disk runs only on the write path. A page read under an
    /// older `generation` (a `refresh()` came in between) is dropped; nil means the current one.
    func finishPage(
        _ newEntries: [HistoryEntry], endIndex: Int, readAny: Bool, generation: Int? = nil
    ) {
        guard (generation ?? loadGeneration) == loadGeneration else { return }
        let fitting = newEntries.prefix(max(0, maxEntries - entries.count))
        if !fitting.isEmpty { entries.append(contentsOf: fitting) }
        currentIndex = endIndex
        // Assign published flags only on change: each assignment notifies every observer.
        let hasMore = endIndex < allEntryFiles.count
        if hasMoreEntries != hasMore { hasMoreEntries = hasMore }
        if isLoadingMore { isLoadingMore = false }
        // The list merges in other Macs' entries by date, so it needs all of this
        // Mac's kept entries, not just the first page.
        if hasMoreEntries, readAny, entries.count < maxEntries {
            loadNextPage()
        }
    }
    
    func refresh() {
        // Cancel any pending initial load work
        initialLoadWorkItem?.cancel()
        initialLoadWorkItem = nil
        // Orphans every load and page still in flight; their results are discarded.
        loadGeneration += 1
        if isLoadingMore { isLoadingMore = false }

        entries.removeAll()
        currentIndex = 0
        hasMoreEntries = false
        isInitialized = false
        isLoadingInitial = false
        loadInitialEntries()
    }

    func append(fileURL: URL?,
                appName: String?,
                bundleID: String?,
                transcript: String,
                output: String,
                screenContext: String?,
                screenContextMethod: String?,
                screenImage: ScreenCaptureSnapshot?,
                selectedText: String?,
                activeTextField: String?,
                llmSystemMessage: String? = nil,
                llmUserMessage: String? = nil,
                transcriptionModel: String?,
                llmModel: String?,
                transcriptionSeconds: Double?,
                llmSeconds: Double?,
                totalSeconds: Double?,
                promptID: UUID? = nil,
                copyFileOnly: Bool = false) async {
        let id = UUID()
        let date = Date()
        backgroundQueue.async { [weak self] in
            guard let self else { return }
            var audioFilename: String? = nil

            // Move/copy audio into persistent store
            if let src = fileURL {
                let dest = self.audioDir.appendingPathComponent(
                    "\(id).\(src.pathExtension.isEmpty ? "m4a" : src.pathExtension)"
                )
                do {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    
                    if copyFileOnly {
                        // For file transcription benchmarking, copy instead of move
                        try FileManager.default.copyItem(at: src, to: dest)
                        audioFilename = dest.lastPathComponent
                    } else {
                        // For dictation recordings, try move first (faster), fall back to copy
                        try FileManager.default.moveItem(at: src, to: dest)
                        audioFilename = dest.lastPathComponent
                    }
                } catch {
                    // If move fails (e.g., permission), try copy
                    if !copyFileOnly {
                        do {
                            try FileManager.default.copyItem(at: src, to: dest)
                            audioFilename = dest.lastPathComponent
                        } catch {
                            audioFilename = nil
                        }
                    } else {
                        audioFilename = nil
                    }
                }
            }

            var screenImageFilename: String? = nil
            var screenImageMimeType: String? = nil
            var screenImageWidth: Int? = nil
            var screenImageHeight: Int? = nil

            if let snapshot = screenImage {
                let ext = Self.fileExtension(forMimeType: snapshot.mimeType)
                let dest = self.imageDir.appendingPathComponent("\(id).\(ext)")
                do {
                    try snapshot.data.write(to: dest, options: .atomic)
                    screenImageFilename = dest.lastPathComponent
                    screenImageMimeType = snapshot.mimeType
                    screenImageWidth = snapshot.width
                    screenImageHeight = snapshot.height
                } catch {
                    AppLog.dictation.error("Failed to persist screen image: \(error.localizedDescription)")
                }
            }

            let entry = HistoryEntry(
                id: id,
                date: date,
                appName: appName,
                bundleID: bundleID,
                transcript: transcript,
                output: output,
                audioFilename: audioFilename,
                screenContext: screenContext,
                screenContextMethod: screenContextMethod,
                screenImageFilename: screenImageFilename,
                screenImageMimeType: screenImageMimeType,
                screenImageWidth: screenImageWidth,
                screenImageHeight: screenImageHeight,
                selectedText: selectedText,
                activeTextField: activeTextField,
                llmSystemMessage: llmSystemMessage,
                llmUserMessage: llmUserMessage,
                transcriptionModel: transcriptionModel,
                llmModel: llmModel,
                transcriptionSeconds: transcriptionSeconds,
                llmSeconds: llmSeconds,
                totalSeconds: totalSeconds,
                promptID: promptID
            )
            
            // Save to disk in background
            let path = self.entriesDir.appendingPathComponent("\(id).json")
            do {
                let data = try self.encoder.encode(entry)
                try data.write(to: path, options: .atomic)
                
                // Update in-memory state on main thread
                DispatchQueue.main.async {
                    self.entries.insert(entry, at: 0)
                    self.allEntryFiles.insert(path, at: 0)
                    self.currentIndex += 1
                    self.enforceMaxEntries()
                }
            } catch {
                AppLog.dictation.error("Failed to save history entry: \(error.localizedDescription)")
            }
        }
    }

    func replace(id: UUID, with updated: HistoryEntry) async {
        // Persist to disk, unless the entry was deleted meanwhile (here or from another Mac).
        let path = entriesDir.appendingPathComponent("\(id).json")
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        do {
            let data = try encoder.encode(updated)
            try data.write(to: path, options: .atomic)
        } catch {
            // ignore
        }
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx] = updated
            // Move to top
            entries.remove(at: idx)
            entries.insert(updated, at: 0)
        }
    }

    func audioURL(for entry: HistoryEntry) -> URL? {
        guard let name = entry.audioFilename else { return nil }
        return audioDir.appendingPathComponent(name)
    }

    func imageURL(for entry: HistoryEntry) -> URL? {
        guard let name = entry.screenImageFilename else { return nil }
        return imageDir.appendingPathComponent(name)
    }

    func revealInFinder(entry: HistoryEntry) {
        if let url = audioURL(for: entry) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if let image = imageURL(for: entry) {
            NSWorkspace.shared.activateFileViewerSelecting([image])
        } else {
            NSWorkspace.shared.open(entriesDir)
        }
    }

    /// This Mac's entries and other Macs' entries, newest first.
    var displayEntries: [HistoryEntry] {
        if let cachedDisplayEntries { return cachedDisplayEntries }
        let own = Set(entries.map(\.id))
        let merged = (entries + importedEntries.filter { !own.contains($0.id) })
            .sorted { $0.date > $1.date }
        cachedDisplayEntries = merged
        displayEntriesBuildCount += 1
        return merged
    }

    var historyDirectory: URL { baseDir }

    func isImported(_ entry: HistoryEntry) -> Bool {
        importedOrigins[entry.id] != nil
    }

    func setImported(_ imported: [(record: HistoryEntry, owner: String)]) {
        let newest = imported.sorted { $0.record.date > $1.record.date }
        importedOrigins = Dictionary(newest.map { ($0.record.id, $0.owner) }) { first, _ in first }
        importedEntries = newest.map(\.record)
    }

    func delete(entry: HistoryEntry) {
        let policy = onUserDelete?(entry.id) ?? .remove
        guard policy != .refuse else { return }
        if isImported(entry) {
            importedEntries.removeAll { $0.id == entry.id }
            importedOrigins.removeValue(forKey: entry.id)
            return
        }
        if policy == .moveToBin {
            if HistorySyncLocal.moveToBin(entry.id, in: baseDir) {
                entries.removeAll { $0.id == entry.id }
            }
            return
        }
        let fm = FileManager.default
        // Remove JSON
        let jsonURL = entriesDir.appendingPathComponent("\(entry.id).json")
        // removeItem fails harmlessly on a missing file, so no fileExists check first.
        try? fm.removeItem(at: jsonURL)
        // Remove audio
        if let name = entry.audioFilename {
            try? fm.removeItem(at: audioDir.appendingPathComponent(name))
        }
        if let imageName = entry.screenImageFilename {
            try? fm.removeItem(at: imageDir.appendingPathComponent(imageName))
        }
        // Update in-memory list
        entries.removeAll { $0.id == entry.id }
    }
}

// MARK: - Private helpers
private extension HistoryStore {
    static let defaultsMaxKey = "history.maxEntries"

    /// The stored history limit, or 50 when none is stored; never below 1.
    static func clampedLimit(_ persisted: Int?) -> Int {
        max(1, persisted ?? 50)
    }

    /// Decodes entry files, skipping any that are unreadable. Runs on `backgroundQueue`.
    nonisolated func decodeEntries(_ files: [URL]) -> [HistoryEntry] {
        let decoder = JSONDecoder()
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            return try? decoder.decode(HistoryEntry.self, from: data)
        }
    }

    /// Retention on the write path (a save, or a lower limit): entries past `maxEntries` leave
    /// memory and disk, with their audio and screenshots. That includes entry files past the
    /// limit that were never loaded, so a lower limit frees their space too. Loading never calls
    /// this, so a load or page never deletes anything.
    func enforceMaxEntries() {
        let retained = Array(entries.prefix(maxEntries))
        let excess = Array(entries.dropFirst(maxEntries))
        if !excess.isEmpty { entries = retained }
        let keptIDs = Set(retained.map(\.id))
        let excessIDs = Set(excess.map(\.id))
        // The listing is newest first, so files past the limit are older than every kept entry.
        // It is only complete once the first load listed the folder. Until then no file is
        // removed (a kept entry not yet listed could share media); the prune runs when the load
        // lands, and the trimmed entries' files are past the limit in that listing.
        if isLoadingInitial {
            pendingRetentionPrune = true
            return
        }
        let id = { (url: URL) in UUID(uuidString: url.deletingPathExtension().lastPathComponent) }
        let unloaded = allEntryFiles.dropFirst(maxEntries).filter { url in
            guard let id = id(url) else { return false }
            return !keptIDs.contains(id) && !excessIDs.contains(id)
        }
        guard !excess.isEmpty || !unloaded.isEmpty else { return }
        // Media a kept entry still points at is never removed, whatever the name's case. Kept
        // entries within the limit that are not loaded yet are read from disk for this.
        let keptAudio = retained.compactMap(\.audioFilename)
        let keptImages = retained.compactMap(\.screenImageFilename)
        let keptUnloaded = allEntryFiles.prefix(maxEntries).filter { url in
            guard let id = id(url) else { return true }
            return !keptIDs.contains(id) && !excessIDs.contains(id)
        }
        let entriesDir = entriesDir, audioDir = audioDir, imageDir = imageDir, baseDir = baseDir

        // Remove the files in the background, then drop them from the listing on the main actor.
        backgroundQueue.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let decoder = JSONDecoder()
            // Each pruned entry with its own file: the loaded excess by id, the unloaded files
            // as listed (one that no longer decodes is past the limit all the same).
            let pruned: [(file: URL, entry: HistoryEntry?)] =
                excess.map { (entriesDir.appendingPathComponent("\($0.id).json"), $0) }
                + unloaded.map { url in
                    (url, (try? Data(contentsOf: url)).flatMap {
                        try? decoder.decode(HistoryEntry.self, from: $0)
                    })
                }
            var removedPaths: Set<String> = []
            let keptOnDisk = keptUnloaded.map { url in
                (try? Data(contentsOf: url)).flatMap {
                    try? decoder.decode(HistoryEntry.self, from: $0)
                }
            }
            // A kept entry that can't be read might share media: this pass removes no media.
            let mayRemoveMedia = !keptOnDisk.contains { $0 == nil }
            let keptAudioFiles = RetainedMedia(
                names: keptAudio + keptOnDisk.compactMap { $0?.audioFilename }, in: audioDir,
                under: baseDir
            )
            let keptImageFiles = RetainedMedia(
                names: keptImages + keptOnDisk.compactMap { $0?.screenImageFilename }, in: imageDir,
                under: baseDir
            )

            for (file, entry) in pruned {
                // removeItem fails harmlessly on a missing file, so no fileExists check first.
                if (try? fm.removeItem(at: file)) != nil { removedPaths.insert(file.path) }
                // Only a plain file name directly inside its own folder is ever removed.
                guard mayRemoveMedia else { continue }
                if let url = entry?.audioFilename
                    .flatMap({ Self.mediaURL($0, in: audioDir, under: baseDir) }),
                   !keptAudioFiles.contains(url) {
                    try? fm.removeItem(at: url)
                }
                if let url = entry?.screenImageFilename
                    .flatMap({ Self.mediaURL($0, in: imageDir, under: baseDir) }),
                   !keptImageFiles.contains(url) {
                    try? fm.removeItem(at: url)
                }
            }

            let removed = removedPaths
            // Update allEntryFiles array on main thread to avoid race conditions
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                // Count how many removed files sat below currentIndex, then drop them all.
                let isRemoved = { (url: URL) in removed.contains(url.path) }
                let filesBelowCurrent = self.allEntryFiles.prefix(self.currentIndex)
                    .filter(isRemoved).count
                self.allEntryFiles.removeAll(where: isRemoved)

                // Apply index adjustment based on files removed before currentIndex
                self.currentIndex = max(0, self.currentIndex - filesBelowCurrent)

                // Update hasMoreEntries flag
                let hasMore = self.currentIndex < self.allEntryFiles.count
                if self.hasMoreEntries != hasMore { self.hasMoreEntries = hasMore }
            }
        }
    }
}

extension HistoryStore {
    /// The file a stored media name points at, or nil unless the name is a plain file name and
    /// the file (symlinks resolved) sits directly in `directory`, itself inside History. A
    /// crafted name such as `../../x` can never reach outside History.
    nonisolated static func mediaURL(_ name: String, in directory: URL, under root: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.contains("\0") else { return nil }
        let folder = directory.standardizedFileURL.resolvingSymlinksInPath()
        let history = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard folder.path.hasPrefix(history.hasSuffix("/") ? history : history + "/") else {
            return nil
        }
        let url = folder.appendingPathComponent(name, isDirectory: false)
        guard url.standardizedFileURL.deletingLastPathComponent().path == folder.path,
              url.resolvingSymlinksInPath().deletingLastPathComponent().path == folder.path
        else { return nil }
        return url
    }

    /// Media files kept entries point at, matched by name case-insensitively (APFS is usually
    /// case-insensitive) and by file identity, so another spelling of a kept file is kept too.
    struct RetainedMedia {
        private let lowercasedNames: Set<String>
        private let identities: [any NSObjectProtocol]

        nonisolated init(names: [String], in directory: URL, under root: URL) {
            let urls = names.compactMap { HistoryStore.mediaURL($0, in: directory, under: root) }
            lowercasedNames = Set(urls.map { $0.lastPathComponent.lowercased() })
            identities = urls.compactMap {
                try? $0.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            }
        }

        nonisolated func contains(_ url: URL) -> Bool {
            if lowercasedNames.contains(url.lastPathComponent.lowercased()) { return true }
            guard let identity = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey])
                .fileResourceIdentifier else { return false }
            return identities.contains { $0.isEqual(identity) }
        }
    }
}

extension HistoryStore {
    nonisolated static func fileExtension(forMimeType mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        default: return "bin"
        }
    }

    nonisolated static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        default: return "application/octet-stream"
        }
    }
}
