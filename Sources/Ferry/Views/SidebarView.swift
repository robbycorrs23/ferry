import SwiftUI
import FerryCore
import UniformTypeIdentifiers

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var quick = ""
    @State private var quickError = false
    @AppStorage("showHiddenSSHHosts") private var showHidden = false
    @FocusState private var quickFocused: Bool

    private var store: ServerStore { model.servers }

    var body: some View {
        List {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill").foregroundStyle(.secondary)
                    TextField("Quick connect: user@host", text: $quick)
                        .textFieldStyle(.plain)
                        .focused($quickFocused)
                        .onSubmit {
                            if model.quickConnect(quick) { quick = ""; quickError = false } else { quickError = true }
                        }
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(quickError ? Color.red : .clear))
                .help("Type a server name, an ~/.ssh/config alias, user@host:port, or s3://bucket and press Return (⌘K)")
            }

            Section("This Mac") {
                localRow("Home", "house", FileManager.default.homeDirectoryForCurrentUser.path)
                localRow("Desktop", "menubar.dock.rectangle", path(.desktopDirectory))
                localRow("Downloads", "arrow.down.circle", path(.downloadsDirectory))
                localRow("Documents", "doc", path(.documentDirectory))
            }

            let pins = store.pins.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
            if !pins.isEmpty {
                Section("Pinned Folders") { ForEach(pins) { PinRow(pin: $0) } }
            }

            let favs = store.favorites(query)
            if !favs.isEmpty {
                Section("Favorites") { ForEach(favs) { ServerRow(server: $0) } }
            }

            let customs = store.customServers(query)
            Section {
                ForEach(customs) { ServerRow(server: $0) }
                if customs.isEmpty && query.isEmpty {
                    Button { model.showingAddServer = true } label: {
                        Label("Add a server…", systemImage: "plus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Servers")
                    Spacer()
                    Button { model.showingAddServer = true } label: { Image(systemName: "plus") }
                        .buttonStyle(.plain)
                        .help("Add Server (⌘N)")
                }
            }

            if !store.recents.isEmpty && query.isEmpty {
                Section {
                    ForEach(store.recents) { ServerRow(server: $0) }
                } header: {
                    HStack {
                        Text("Recent")
                        Spacer()
                        Button("Clear") { store.clearRecents() }.buttonStyle(.plain).font(.caption)
                    }
                }
            }

            let ssh = store.sshServers(query, includeHidden: showHidden)
            if !ssh.isEmpty || store.hiddenCount > 0 {
                Section {
                    ForEach(ssh) { ServerRow(server: $0) }
                    if store.hiddenCount > 0 {
                        Button(showHidden ? "Hide hidden hosts" : "Show \(store.hiddenCount) hidden") { showHidden.toggle() }
                            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("~/.ssh/config")
                        Spacer()
                        Button { store.reloadSSHConfig() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.plain)
                            .help("Reload ~/.ssh/config")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Filter servers")
        .safeAreaInset(edge: .bottom) { bottomBar }
        .onReceive(NotificationCenter.default.publisher(for: .ferryQuickConnect)) { _ in quickFocused = true }
    }

    private func path(_ d: FileManager.SearchPathDirectory) -> String {
        FileManager.default.urls(for: d, in: .userDomainMask).first?.path ?? NSHomeDirectory()
    }

    private func localRow(_ title: String, _ icon: String, _ p: String) -> some View {
        Label(title, systemImage: icon)
            .contentShape(Rectangle())
            .onTapGesture { model.activePane.showLocal(path: p) }
            .contextMenu {
                Button("Open in Left Pane") { model.left.showLocal(path: p) }
                Button("Open in Right Pane") { model.right.showLocal(path: p) }
            }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Add Server…") { model.showingAddServer = true }
                Button("Add Several Servers…") { model.showingBulkAdd = true }
                Divider()
                Button("Import Server List…") { importServers() }
                Button("Export Server List…") { exportServers() }
                Divider()
                Button("Reload ~/.ssh/config") { store.reloadSSHConfig() }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func importServers() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a Ferry server list (.json) shared by a coworker"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let n = try store.importData(Data(contentsOf: url))
            model.toast("Imported \(n) server\(n == 1 ? "" : "s")", systemImage: "square.and.arrow.down")
        } catch { model.showError("Couldn't import server list", error) }
    }

    private func exportServers() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "ferry-servers.json"
        panel.message = "Exports your saved servers (no passwords) so coworkers can import them."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportData(store.custom).write(to: url)
            model.toast("Exported \(store.custom.count) servers", systemImage: "square.and.arrow.up")
        } catch { model.showError("Couldn't export", error) }
    }
}

struct ServerRow: View {
    @Environment(AppModel.self) private var model
    let server: Server

    private var isOpen: Bool {
        model.left.location.server?.id == server.id || model.right.location.server?.id == server.id
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: server.isS3 ? "cloud" : server.source == .quick ? "bolt.horizontal" : "server.rack")
                .foregroundStyle(isOpen ? Color.green : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.name).lineLimit(1)
                let sub = server.source == .sshConfig ? (server.group ?? "") : server.subtitle
                if !sub.isEmpty {
                    Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if isOpen {
                Circle().fill(.green).frame(width: 6, height: 6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { model.open(server) }
        .help("Click to open in the active pane")
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        let store = model.servers
        Button("Open in Left Pane") { model.open(server, in: .left) }
        Button("Open in Right Pane") { model.open(server, in: .right) }
        if !server.isS3 {
            Button("Open in Terminal") { model.runInTerminal(SSHCommand.interactiveCommand(for: server.target)) }
        }
        Divider()
        if server.source == .quick {
            Button("Save to Servers…") { model.editingServer = store.promote(server) }
        } else {
            Button(store.isFavorite(server) ? "Remove from Favorites" : "Add to Favorites") {
                store.setFavorite(server, !store.isFavorite(server))
            }
        }
        if let pane = [model.activePane, model.otherPane].first(where: { $0.location.server?.id == server.id }) {
            Button("Use “\(SFTPConnection.lastComponent(pane.path))” as Start Folder") {
                store.setStartPath(server, pane.path)
                model.toast("\(server.name) will open in \(pane.path)", systemImage: "folder")
            }
        }
        if store.startPath(for: server) != nil {
            Button("Clear Start Folder") { store.setStartPath(server, nil) }
        }
        if !server.isS3 {
            Button("Copy SSH Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(SSHCommand.interactiveCommand(for: server.target), forType: .string)
            }
        }
        Divider()
        if server.source == .custom {
            Button("Edit…") { model.editingServer = server }
            Button("Duplicate") {
                var copy = server
                copy.id = UUID().uuidString
                copy.name += " copy"
                store.add(copy)
                model.editingServer = copy
            }
        }
        if model.pool.isConnected(server) || isOpen {
            Button("Disconnect") { model.disconnect(server) }
        }
        if server.source == .sshConfig {
            Button(store.prefs(for: server).hidden ? "Unhide" : "Hide") { store.setHidden(server, !store.prefs(for: server).hidden) }
        }
        if server.source == .custom {
            Divider()
            Button("Delete Server…", role: .destructive) {
                let a = NSAlert()
                a.messageText = "Delete “\(server.name)”?"
                a.informativeText = "This removes it from Ferry and deletes any saved password. Nothing on the server changes."
                a.addButton(withTitle: "Delete")
                a.addButton(withTitle: "Cancel")
                if a.runModal() == .alertFirstButtonReturn { store.delete(server) }
            }
        }
    }
}

struct PinRow: View {
    @Environment(AppModel.self) private var model
    let pin: PinnedFolder
    @State private var renaming = false
    @State private var newName = ""

    private var server: Server? { pin.serverID.flatMap { model.servers.server(id: $0) } }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: pin.serverID == nil ? "folder" : "folder.badge.gearshape")
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(pin.name).lineLimit(1)
                Text(pin.serverID == nil ? pin.path : "\(server?.name ?? "missing server"): \(pin.path)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { open(in: model.activeSide) }
        .help(pin.path)
        .contextMenu {
            Button("Open in Left Pane") { open(in: .left) }
            Button("Open in Right Pane") { open(in: .right) }
            Divider()
            Button("Rename…") { newName = pin.name; renaming = true }
            Button("Unpin") { model.servers.unpin(pin) }
        }
        .alert("Rename Pinned Folder", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { model.servers.renamePin(pin, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func open(in side: PaneSide) {
        model.activeSide = side
        let pane = model.pane(side)
        if pin.serverID == nil {
            pane.showLocal(path: pin.path)
        } else if let server {
            if pane.location.server?.id == server.id && pane.error == nil {
                pane.navigate(to: pin.path)
            } else {
                pane.connect(server, path: pin.path)
            }
        } else {
            model.toast("The server for this pinned folder was deleted.", systemImage: "exclamationmark.triangle", isError: true)
        }
    }
}
