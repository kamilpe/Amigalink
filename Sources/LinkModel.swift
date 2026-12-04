import SwiftUI
import UniformTypeIdentifiers
import AppKit
public import Combine

struct LocalItem: Identifiable, Hashable {
    let url: URL
    let isDir: Bool
    let size: Int64
    let date: Date
    var id: String { url.lastPathComponent }
    var name: String { url.lastPathComponent }
}

struct DragItem: Codable { let dir: String; let name: String; let isDir: Bool }

@MainActor
final class LinkModel: ObservableObject {
    static let remoteTypeID = "com.amigalink.remote-item"
    static let remoteType = UTType(importedAs: remoteTypeID)

    @Published var connected = false
    @Published var connecting = false
    @Published var busy = false
    @Published var progress: TransferProgress?
    @Published var status = "Not connected"
    @Published var errorMessage: String?
    @Published var rootName = ""

    @Published var remotePath = ""
    @Published var remoteItems: [RemoteItem] = []
    @Published var remoteSelection = Set<String>()

    @Published var localURL: URL {
        didSet { UserDefaults.standard.set(localURL.path, forKey: "local.path") }
    }
    @Published var localItems: [LocalItem] = []
    @Published var localSelection = Set<String>()

    private var client: AmigaClient?

    init() {
        if let p = UserDefaults.standard.string(forKey: "local.path"),
           FileManager.default.fileExists(atPath: p) {
            localURL = URL(fileURLWithPath: p)
        } else {
            localURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
        }
    }

    // MARK: Connection

    func connect(_ s: SerialSettings) {
        guard !connecting else { return }
        connecting = true
        status = "Connecting…"
        Task.detached { [weak self] in
            let r = Result<AmigaClient, Error>(catching: {
                let c = try AmigaClient(settings: s)
                try c.hello()
                return c
            })
            await MainActor.run {
                guard let self else { return }
                self.connecting = false
                switch r {
                case .success(let c):
                    c.onProgress = { [weak self] p in Task { @MainActor in self?.applyProgress(p) } }
                    self.client = c
                    self.rootName = c.rootName
                    self.remotePath = ""
                    self.connected = true
                    self.status = "Connected to \(c.rootName)"
                    self.refreshRemote()
                    self.refreshLocal()
                case .failure(let e):
                    self.status = "Not connected"
                    self.errorMessage = e.localizedDescription
                }
            }
        }
    }

    func disconnect() {
        if let c = client { Task.detached { c.shutdown() } }
        client = nil
        connected = false
        busy = false
        progress = nil
        remoteItems = []
        status = "Not connected"
    }

    /// Called when the app quits: stop transfers, close the remote file and the serial port.
    func shutdown() {
        guard let c = client else { return }
        client = nil
        connected = false
        c.shutdown()
    }

    private func applyProgress(_ p: TransferProgress?) {
        if p == nil || busy { progress = p }
    }

    func cancel() { client?.cancel() }

    // MARK: Listing

    func refreshRemote() {
        guard let client else { return }
        let path = remotePath
        Task.detached { [weak self] in
            let r = Result(catching: { try client.list(path) })
            await MainActor.run {
                guard let self, self.remotePath == path else { return }
                switch r {
                case .success(let items):
                    self.remoteItems = items.sorted {
                        $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    }
                    self.remoteSelection = []
                case .failure(let e): self.report(e)
                }
            }
        }
    }

    func refreshLocal() {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: localURL, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        localItems = urls.map { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return LocalItem(url: u, isDir: v?.isDirectory ?? false, size: Int64(v?.fileSize ?? 0),
                             date: v?.contentModificationDate ?? .distantPast)
        }.sorted {
            $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        localSelection = []
    }

    // MARK: Navigation

    func openRemote(_ item: RemoteItem) {
        guard item.isDir else { return }
        remotePath = AmigaClient.join(remotePath, item.name)
        refreshRemote()
    }
    func remoteUp() {
        guard !remotePath.isEmpty else { return }
        var parts = remotePath.split(separator: "/").map(String.init)
        parts.removeLast()
        remotePath = parts.joined(separator: "/")
        refreshRemote()
    }
    func openLocal(_ item: LocalItem) { if item.isDir { localURL = item.url; refreshLocal() } }
    func localUp() { localURL = localURL.deletingLastPathComponent(); refreshLocal() }

    func chooseLocalFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.directoryURL = localURL
        if p.runModal() == .OK, let u = p.url { localURL = u; refreshLocal() }
    }

    // MARK: Background work

    private func report(_ e: Error) {
        if e.localizedDescription != "Cancelled" { errorMessage = e.localizedDescription }
    }

    private func perform(_ title: String, refreshRemoteAfter: Bool = false, refreshLocalAfter: Bool = false,
                         work: @escaping @Sendable (AmigaClient) throws -> Void) {
        guard let client, !busy else { return }
        busy = true
        status = title
        client.resetCancel()
        Task.detached { [weak self] in
            let r = Result(catching: { try work(client) })
            client.resetCancel()
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.progress = nil
                switch r {
                case .success: self.status = "Done"
                case .failure(let e): self.status = "Failed"; self.report(e)
                }
                if refreshRemoteAfter { self.refreshRemote() }
                if refreshLocalAfter { self.refreshLocal() }
            }
        }
    }

    // MARK: Actions

    func upload(urls: [URL]) {
        let dir = remotePath
        perform("Preparing upload…", refreshRemoteAfter: true) { c in
            try c.uploadAll(urls: urls, toRemoteDir: dir)
        }
    }

    func uploadSelected() { upload(urls: localItems.filter { localSelection.contains($0.id) }.map(\.url)) }

    func downloadSelected() {
        let items = remoteItems.filter { remoteSelection.contains($0.id) }
        let dir = remotePath, dest = localURL
        perform("Preparing download…", refreshLocalAfter: true) { c in
            try c.downloadAll(remoteDir: dir, items: items, to: dest)
        }
    }

    func deleteRemoteSelected() {
        let items = remoteItems.filter { remoteSelection.contains($0.id) }
        let dir = remotePath
        perform("Deleting…", refreshRemoteAfter: true) { c in
            for i in items { try c.deleteItem(dir: dir, item: i) }
        }
    }

    func deleteLocalSelected() {
        for i in localItems where localSelection.contains(i.id) {
            do { try FileManager.default.trashItem(at: i.url, resultingItemURL: nil) }
            catch { report(error) }
        }
        refreshLocal()
    }

    func newRemoteFolder(_ name: String) {
        let path = AmigaClient.join(remotePath, name)
        perform("Creating folder…", refreshRemoteAfter: true) { c in try c.mkdir(path) }
    }

    func newLocalFolder(_ name: String) {
        do { try FileManager.default.createDirectory(at: localURL.appendingPathComponent(name),
                                                     withIntermediateDirectories: false) }
        catch { report(error) }
        refreshLocal()
    }

    // MARK: Drag & drop

    func dragProvider(for item: RemoteItem) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let client else { return provider }
        let dir = remotePath
        provider.suggestedName = item.name
        // Internal drop onto the Mac pane
        if let data = try? JSONEncoder().encode(DragItem(dir: dir, name: item.name, isDir: item.isDir)) {
            provider.registerDataRepresentation(forTypeIdentifier: Self.remoteTypeID, visibility: .ownProcess) { done in
                done(data, nil); return nil
            }
        }
        // Drop into Finder: download lazily into a temp folder
        let type: UTType = item.isDir ? .folder : .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                try client.downloadAll(remoteDir: dir, items: [item], to: tmp)
                done(tmp.appendingPathComponent(item.name), false, nil)
            } catch { done(nil, false, error) }
            return nil
        }
        return provider
    }

    func handleLocalDrop(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(Self.remoteTypeID) {
                p.loadDataRepresentation(forTypeIdentifier: Self.remoteTypeID) { data, _ in
                    guard let data, let d = try? JSONDecoder().decode(DragItem.self, from: data) else { return }
                    Task { @MainActor in
                        let item = RemoteItem(name: d.name, isDir: d.isDir, size: 0, date: Date())
                        let dest = self.localURL
                        self.perform("Preparing download…", refreshLocalAfter: true) { c in
                            try c.downloadAll(remoteDir: d.dir, items: [item], to: dest)
                        }
                    }
                }
            } else if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in self.copyIntoLocal(url) }
                }
            }
        }
    }

    private func copyIntoLocal(_ url: URL) {
        guard url.deletingLastPathComponent().standardizedFileURL != localURL.standardizedFileURL else { return }
        let dest = localURL.appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: url, to: dest)
        } catch { report(error) }
        refreshLocal()
    }
}
