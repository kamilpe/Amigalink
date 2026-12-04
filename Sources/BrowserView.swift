import SwiftUI
import UniformTypeIdentifiers

private enum Side { case mac, amiga }

struct BrowserView: View {
    @EnvironmentObject var model: LinkModel
    @State private var folderSide: Side?
    @State private var folderName = ""
    @State private var deleteSide: Side?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                macPane
                VStack(spacing: 12) {
                    Button { model.uploadSelected() } label: { Label("Copy to Amiga", systemImage: "arrow.right") }
                        .disabled(model.localSelection.isEmpty || model.busy)
                    Button { model.downloadSelected() } label: { Label("Copy to Mac", systemImage: "arrow.left") }
                        .disabled(model.remoteSelection.isEmpty || model.busy)
                }
                .labelStyle(.titleAndIcon)
                .padding(10)
                amigaPane
            }
            Divider()
            HStack(spacing: 10) {
                if let p = model.progress {
                    Text(verbatim: "(\(p.fileIndex)/\(p.fileCount)) \(p.name)   \(formatSize(p.fileDone)) / \(formatSize(p.fileSize))")
                        .lineLimit(1).truncationMode(.middle)
                        .font(.callout.monospacedDigit())
                    Spacer(minLength: 8)
                    ProgressView(value: p.fraction).frame(width: 170)
                    Text(verbatim: "\(Int(p.fraction * 100)) %")
                        .font(.callout.monospacedDigit())
                        .frame(width: 44, alignment: .trailing)
                    Text(verbatim: "ETA " + (p.remainingTime().map(formatDuration) ?? "…"))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 92, alignment: .trailing)
                } else {
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(verbatim: model.status).lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                }
                if model.busy { Button("Cancel") { model.cancel() } }
                Button("Disconnect") { model.disconnect() }.disabled(model.busy)
            }
            .padding(8)
        }
        .frame(minWidth: 980, minHeight: 520)
        .alert("New Folder", isPresented: Binding(get: { folderSide != nil }, set: { if !$0 { folderSide = nil } })) {
            TextField("Name", text: $folderName)
            Button("Create") {
                let n = folderName.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { folderSide == .mac ? model.newLocalFolder(n) : model.newRemoteFolder(n) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleteSide == .mac ? "Move selected items to the Trash?" : "Delete selected items from the Amiga?",
                            isPresented: Binding(get: { deleteSide != nil }, set: { if !$0 { deleteSide = nil } }),
                            titleVisibility: .visible) {
            Button(deleteSide == .mac ? "Move to Trash" : "Delete", role: .destructive) {
                deleteSide == .mac ? model.deleteLocalSelected() : model.deleteRemoteSelected()
            }
        }
    }

    private var macPane: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Mac", path: model.localURL.path, canGoUp: true,
                       onUp: model.localUp, onRefresh: model.refreshLocal,
                       onNewFolder: { folderName = ""; folderSide = .mac },
                       onDelete: { deleteSide = .mac },
                       deleteDisabled: model.localSelection.isEmpty,
                       onChoose: model.chooseLocalFolder)
            List(selection: $model.localSelection) {
                ForEach(model.localItems) { item in
                    FileRow(name: item.name, isDir: item.isDir, size: item.size, date: item.date)
                        .tag(item.id)
                        .draggable(item.url)
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first, let it = model.localItems.first(where: { $0.id == id }) { model.openLocal(it) }
            }
            .onDrop(of: [.fileURL, LinkModel.remoteType], isTargeted: nil) { providers in
                model.handleLocalDrop(providers); return true
            }
        }
    }

    private var amigaPane: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Amiga", path: model.rootName + (model.remotePath.isEmpty ? "" : "/" + model.remotePath),
                       canGoUp: !model.remotePath.isEmpty,
                       onUp: model.remoteUp, onRefresh: model.refreshRemote,
                       onNewFolder: { folderName = ""; folderSide = .amiga },
                       onDelete: { deleteSide = .amiga },
                       deleteDisabled: model.remoteSelection.isEmpty || model.busy,
                       onChoose: nil)
            List(selection: $model.remoteSelection) {
                ForEach(model.remoteItems) { item in
                    FileRow(name: item.name, isDir: item.isDir, size: Int64(item.size), date: item.date)
                        .tag(item.id)
                        .onDrag { model.dragProvider(for: item) }
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first, let it = model.remoteItems.first(where: { $0.id == id }) { model.openRemote(it) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !model.busy else { return false }
                model.upload(urls: urls); return true
            }
        }
    }
}

private struct PaneHeader: View {
    let title: String
    let path: String
    let canGoUp: Bool
    let onUp: () -> Void
    let onRefresh: () -> Void
    let onNewFolder: () -> Void
    let onDelete: () -> Void
    let deleteDisabled: Bool
    let onChoose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let onChoose { Button("Choose…", action: onChoose) }
                Button(action: onUp) { Image(systemName: "arrow.up") }.disabled(!canGoUp).help("Parent folder")
                Button(action: onRefresh) { Image(systemName: "arrow.clockwise") }.help("Refresh")
                Button(action: onNewFolder) { Image(systemName: "folder.badge.plus") }.help("New folder")
                Button(action: onDelete) { Image(systemName: "trash") }.disabled(deleteDisabled).help("Delete")
            }
            Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
        .padding(8)
    }
}

private struct FileRow: View {
    let name: String
    let isDir: Bool
    let size: Int64
    let date: Date

    var body: some View {
        HStack {
            Image(systemName: isDir ? "folder.fill" : "doc")
                .foregroundStyle(isDir ? Color.blue : Color.secondary).frame(width: 18)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if !isDir {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if date != .distantPast {
                Text(date.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
            }
        }
    }
}
