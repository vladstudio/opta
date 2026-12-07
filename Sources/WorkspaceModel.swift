import AppKit
import Foundation

struct Settings: Codable {
    var selectedTab: MediaTab = .images
    var imageFormat: ImageOutputFormat = .png
    var imageSuffix = ""
    var imageStripMetadata = true
    var imageColorIndex = 0.0
    var imageQuality = 80.0
    var imageSVGScale = 1
    var imageDimension: DimensionPreset = .original
    var videoFormat: VideoOutputFormat = .mp4H264
    var videoSuffix = ""
    var videoStripMetadata = true
    var videoDimension: DimensionPreset = .original
    var videoCRF = 30.0
    var videoIncludeAudio = true
    var videoAudioBitrate = VideoOutputFormat.mp4H264.audioBitrateDefault
    var audioFormat: AudioOutputFormat = .mp3
    var audioSuffix = ""
    var audioStripMetadata = true
    var audioBitrate = AudioOutputFormat.mp3.bitrateDefault

    // Capture destinations; nil = Desktop.
    var screenshotFolder: String?
    var recordingFolder: String?

    // Bump the suffix on any schema-breaking change; prior values reset to defaults.
    private static let storageKey = "WorkspaceSettings.v6"

    static func load() -> Settings {
        guard
            let data = UserDefaults.standard.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode(Settings.self, from: data)
        else { return Settings() }
        return decoded
    }

    func save() {
        let data = try! JSONEncoder().encode(self)
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published var settings = Settings.load() { didSet { scheduleSave() } }
    @Published var queues = MediaQueues()
    @Published var selection: Set<FileItem.ID> = []
    @Published var showAlert = false
    @Published var alertMessage = ""
    @Published var showOverwriteAlert = false
    @Published var overwriteAlertMessage = ""
    @Published var showDependenciesSheet = false
    let dependenciesModel = DependenciesModel()

    private var saveWorkItem: DispatchWorkItem?

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let snapshot = settings
        let work = DispatchWorkItem { snapshot.save() }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }

    func files(for tab: MediaTab) -> [FileItem] {
        queues[tab]
    }

    var currentFiles: [FileItem] {
        queues[settings.selectedTab]
    }

    func ingestPendingURLs(_ urls: [URL], probeAudioTracks: (FileItem) -> Void) {
        guard !urls.isEmpty else { return }
        let wasEmpty = queues.isEmpty
        addAndSelect(urls, preferredTab: .auto, probeAudioTracks: probeAudioTracks)
        guard wasEmpty else { return }
        if !queues.images.isEmpty { settings.selectedTab = .images }
        else if !queues.video.isEmpty { settings.selectedTab = .video }
        else if !queues.audio.isEmpty { settings.selectedTab = .audio }
    }

    func handleCommand(_ command: AppCommand, isProcessing: Bool, preview: ([URL]) -> Void) {
        switch command {
        case .selectTab(let tab):
            guard !isProcessing else { return }
            settings.selectedTab = tab
        case .previewSelection:
            preview(previewURLs())
        case .trashSelection:
            guard !isProcessing, !selection.isEmpty else { return }
            trashSelected()
        case .revealOriginal:
            revealOriginal(commandTargets)
        case .revealOptimized:
            revealOptimized(commandTargets)
        case .copyOptimized:
            copyOptimized(commandTargets)
        case .trashOptimized:
            guard !isProcessing, !selection.isEmpty else { return }
            trashOptimized(selectedFiles)
        case .openDependencies:
            dependenciesModel.refresh()
            showDependenciesSheet = true
        }
    }

    private var selectedFiles: [FileItem] {
        currentFiles.filter { selection.contains($0.id) }
    }

    // Per-file actions target the selection if it contains the file, else just the file;
    // command-based actions target the selection, or all files when nothing is selected.
    func targets(for file: FileItem) -> [FileItem] {
        selection.contains(file.id) ? selectedFiles : [file]
    }

    private var commandTargets: [FileItem] {
        selection.isEmpty ? currentFiles : selectedFiles
    }

    private func existingOriginals(_ files: [FileItem]) -> [URL] {
        files.map(\.url).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func hasExistingOriginal(_ files: [FileItem]) -> Bool {
        !existingOriginals(files).isEmpty
    }

    func revealOriginal(_ files: [FileItem]) {
        let urls = existingOriginals(files)
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    private func existingOutputs(_ files: [FileItem]) -> [URL] {
        files.compactMap(\.outputURL).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func hasExistingOutput(_ files: [FileItem]) -> Bool {
        !existingOutputs(files).isEmpty
    }

    func revealOptimized(_ files: [FileItem]) {
        let urls = existingOutputs(files)
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    func copyOptimized(_ files: [FileItem]) {
        let urls = existingOutputs(files)
        guard !urls.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSPasteboardWriting])
    }

    func trashOptimized(_ files: [FileItem]) {
        for f in files {
            guard let out = f.outputURL, FileManager.default.fileExists(atPath: out.path) else { continue }
            guard (try? FileManager.default.trashItem(at: out, resultingItemURL: nil)) != nil else { continue }
            f.outputURL = nil
        }
    }

    func hasUnprocessedFiles(for tab: MediaTab) -> Bool {
        queues[tab].contains { $0.status == nil }
    }

    func tabLabel(for tab: MediaTab) -> String {
        hasUnprocessedFiles(for: tab) ? "\(tab.rawValue) \u{2022}" : tab.rawValue
    }

    func clearSelectionForTabChange() {
        selection.removeAll()
    }

    func removeFile(_ file: FileItem, from tab: MediaTab, isProcessing: Bool) {
        guard !isProcessing else { return }
        updateFiles(for: tab) { files in
            files.removeAll { $0.id == file.id }
        }
        selection.remove(file.id)
    }

    func removeSelected(from tab: MediaTab, isProcessing: Bool) {
        guard !isProcessing else { return }
        let ids = selection
        updateFiles(for: tab) { files in
            files.removeAll { ids.contains($0.id) }
        }
        selection.removeAll()
    }

    func removeAll(from tab: MediaTab, isProcessing: Bool) {
        guard !isProcessing else { return }
        updateFiles(for: tab) { files in
            files.removeAll()
        }
        selection.removeAll()
    }

    func trashFile(_ file: FileItem, from tab: MediaTab, isProcessing: Bool) {
        guard !isProcessing else { return }
        do {
            try FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
            removeFile(file, from: tab, isProcessing: false)
        } catch {
            presentError("Failed to move \(file.filename) to Trash: \(error.localizedDescription)")
        }
    }

    func trashSelected() {
        var failedFiles: [String] = []
        var trashedIDs = Set<FileItem.ID>()
        for file in selectedFiles {
            do {
                try FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
                trashedIDs.insert(file.id)
            } catch {
                failedFiles.append(file.filename)
            }
        }

        if !failedFiles.isEmpty {
            presentError("Failed to move to Trash: \(failedFiles.joined(separator: ", "))")
        }

        updateFiles(for: settings.selectedTab) { files in
            files.removeAll { trashedIDs.contains($0.id) }
        }
        selection.subtract(trashedIDs)
    }

    func previewURLs() -> [URL] {
        selectedFiles.map(\.url)
    }

    func addFile(_ url: URL, preferredTab: FileDestination, probeAudioTracks: (FileItem) -> Void) -> FileItem? {
        let normalized = url.standardizedFileURL
        guard let targetTab = destinationTab(for: normalized, destination: preferredTab) else { return nil }
        guard !queues[targetTab].contains(where: { $0.url.standardizedFileURL == normalized }) else { return nil }

        let item = FileItem(url: normalized)
        updateFiles(for: targetTab) { files in
            files.append(item)
        }
        if targetTab == .audio && item.isVideoSource {
            probeAudioTracks(item)
        }
        return item
    }

    func addAndSelect(_ urls: [URL], preferredTab: FileDestination, probeAudioTracks: (FileItem) -> Void) {
        var ids: Set<FileItem.ID> = []
        for url in urls {
            let isFolder = Self.isMediaFolder(url)
            let fileURLs = isFolder ? Self.supportedFiles(in: url) : [url]
            for fileURL in fileURLs {
                // Folder contents classify into their natural tabs; dropped files respect the current tab.
                if let item = addFile(fileURL, preferredTab: isFolder ? .auto : preferredTab, probeAudioTracks: probeAudioTracks) {
                    ids.insert(item.id)
                }
            }
        }
        // Union (not replace) so files added earlier stay selected: add X, then Y → Optimize processes both.
        if !ids.isEmpty { selection.formUnion(ids) }
    }

    private static func isMediaFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }

    // Recursively collects supported files from a folder, in Finder-like order.
    private static func supportedFiles(in folder: URL) -> [URL] {
        var files: [URL] = []
        var visited = Set<String>()

        func walk(_ directory: URL) {
            guard visited.insert(directory.resolvingSymlinksInPath().path(percentEncoded: false)).inserted else { return }
            let children = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
            for child in children.sorted(by: {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }) {
                if isMediaFolder(child) {
                    walk(child)
                } else if classifyFile(child) != nil {
                    files.append(child)
                }
            }
        }

        walk(folder)
        return files
    }

    func destinationForCurrentTab() -> FileDestination {
        settings.selectedTab == .audio ? .audioExtraction : .tab(settings.selectedTab)
    }

    func handleDroppedURLs(_ urls: [URL], destination: FileDestination, probeAudioTracks: (FileItem) -> Void) {
        let before = queues
        addAndSelect(urls, preferredTab: destination, probeAudioTracks: probeAudioTracks)
        // Focus the first tab that received new files (a folder can populate several tabs).
        if let tab = MediaTab.allCases.first(where: { queues[$0].count > before[$0].count }) {
            settings.selectedTab = tab
        }
    }

    func optimizationRequest() -> (job: ProcessingJob, files: [FileItem])? {
        func resolvedFiles(_ queue: [FileItem]) -> [FileItem] {
            let selected = queue.filter { selection.contains($0.id) }
            return selected.isEmpty ? queue : selected
        }

        switch settings.selectedTab {
        case .images:
            let files = resolvedFiles(queues.images)
            guard !files.isEmpty else { return nil }
            return (
                .images(ImageJob(
                    format: settings.imageFormat,
                    suffix: settings.imageSuffix,
                    stripMetadata: settings.imageStripMetadata,
                    colorIndex: Int(settings.imageColorIndex),
                    quality: Int(settings.imageQuality),
                    oxipngLevel: 6,
                    svgScale: settings.imageSVGScale,
                    dimension: settings.imageDimension
                )),
                files
            )
        case .video:
            let files = resolvedFiles(queues.video)
            guard !files.isEmpty else { return nil }
            return (
                .video(VideoJob(
                    format: settings.videoFormat,
                    suffix: settings.videoSuffix,
                    stripMetadata: settings.videoStripMetadata,
                    dimension: settings.videoDimension,
                    crf: Int(settings.videoCRF),
                    audioBitrate: settings.videoIncludeAudio ? settings.videoAudioBitrate : nil
                )),
                files
            )
        case .audio:
            let files = resolvedFiles(queues.audio)
            guard !files.isEmpty else { return nil }
            return (
                .audio(AudioJob(
                    format: settings.audioFormat,
                    suffix: settings.audioSuffix,
                    stripMetadata: settings.audioStripMetadata,
                    bitrate: settings.audioBitrate
                )),
                files
            )
        }
    }

    func presentError(_ message: String) {
        alertMessage = message
        showAlert = true
    }

    private func updateFiles(for tab: MediaTab, _ update: (inout [FileItem]) -> Void) {
        var files = queues[tab]
        update(&files)
        queues[tab] = files
    }

    private func destinationTab(for url: URL, destination: FileDestination) -> MediaTab? {
        guard let classifiedTab = classifyFile(url) else { return nil }
        switch destination {
        case .auto:
            return classifiedTab
        case .tab(let tab):
            return tab == classifiedTab ? classifiedTab : nil
        case .audioExtraction:
            return classifiedTab == .video ? .audio : (classifiedTab == .audio ? .audio : nil)
        }
    }
}

enum FileDestination {
    case auto
    case tab(MediaTab)
    case audioExtraction
}
