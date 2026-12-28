import SwiftUI
import FerryCore
import UniformTypeIdentifiers

struct PaneView: View {
    @Bindable var pane: PaneModel
    @Environment(AppModel.self) private var model
    @FocusState private var tableFocused: Bool
    @State private var dropTargeted = false

    // Prompts
    @State private var prompt: Prompt?
    @State private var promptText = ""

    enum Prompt: Identifiable {
        case newFolder, newFile, goTo, rename(FileItem), permissions([FileItem])
        var id: String {
            switch self {
            case .newFolder: return "nf"
            case .newFile: return "nfile"
            case .goTo: return "go"
            case let .rename(i): return "rn" + i.id
            case .permissions: return "perm"
            }
        }
    }

    private var isActive: Bool { model.activeSide == pane.side }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) {
            Rectangle().fill(isActive ? Color.accentColor : .clear).frame(height: 2)
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.06))
                    .overlay(alignment: .bottom) {
                        Label(dropLabel, systemImage: pane.location.isLocal ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                            .font(.headline)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.bottom, 40)
                    }
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.ferryRows, .fileURL], isTargeted: $dropTargeted) { providers in
            model.activeSide = pane.side
            return model.handleDrop(providers, on: pane)
        }
        .onChange(of: tableFocused) { _, f in if f { model.activeSide = pane.side } }
        .onChange(of: pane.selection) { _, s in if !s.isEmpty { model.activeSide = pane.side } }
        .onReceive(NotificationCenter.default.publisher(for: .ferryNewFolder)) { n in
            if n.object as? String == pane.side.rawValue { ask(.newFolder, "untitled folder") }
        }
        .onReceive(NotificationCenter.default.publisher(for: .ferryGoTo)) { n in
            if n.object as? String == pane.side.rawValue { ask(.goTo, pane.path) }
        }
        .alert(promptTitle, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField(promptPlaceholder, text: $promptText)
            Button(promptAction) { submitPrompt() }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { prompt = nil }
        } message: {
            if case let .permissions(items) = prompt {
                Text("Octal mode for \(items.count == 1 ? items[0].name : "\(items.count) items"), e.g. 644 for files or 755 for folders.")
            }
        }
    }

    private var dropLabel: String {
        pane.location.isLocal ? "Download to \(SFTPConnection.lastComponent(pane.path))"
                              : "Upload to \(SFTPConnection.lastComponent(pane.path))"
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            locationMenu
            Divider().frame(height: 16)
            HStack(spacing: 2) {
                iconButton("chevron.left", "Back (⌘[)", disabled: pane.back.isEmpty) { pane.goBack() }
                iconButton("chevron.right", "Forward (⌘])", disabled: pane.forward.isEmpty) { pane.goForward() }
                iconButton("arrow.up", "Enclosing folder (⌘↑)", disabled: pane.path == "/") { pane.goUp() }
            }
            breadcrumbs
            Spacer(minLength: 4)
            if pane.isLoading { ProgressView().controlSize(.small) }
            filterField
            iconButton("arrow.clockwise", "Refresh (⌘R)") { pane.reload() }
            moreMenu
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(isActive ? Color.accentColor.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.activeSide = pane.side }
    }

    private func iconButton(_ name: String, _ help: String, disabled: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).frame(width: 20, height: 20)
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .help(help)
    }

    private var locationMenu: some View {
        Menu {
            Button { pane.showLocal() } label: { Label("This Mac", systemImage: "laptopcomputer") }
            let favs = model.servers.favorites("")
            if !favs.isEmpty {
                Section("Favorites") {
                    ForEach(favs) { s in Button(s.name) { model.open(s, in: pane.side) } }
                }
            }
            if !model.servers.custom.isEmpty {
                Section("Servers") {
                    ForEach(model.servers.customServers("")) { s in Button(s.name) { model.open(s, in: pane.side) } }
                }
            }
            if !model.servers.sshConfig.isEmpty {
                Section("~/.ssh/config") {
                    ForEach(model.servers.sshServers("", includeHidden: false)) { s in
                        Button(s.name) { model.open(s, in: pane.side) }
                    }
                }
            }
            Divider()
            Button("Add Server…") { model.showingAddServer = true }
            if let s = pane.location.server {
                Button("Disconnect \(s.name)") { model.disconnect(s) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: pane.location.iconName)
                    .foregroundStyle(pane.location.isLocal ? Color.secondary : Color.green)
                Text(pane.location.title).fontWeight(.semibold).lineLimit(1)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose what this pane shows")
    }

    private var breadcrumbs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    let comps = pane.pathComponents
                    ForEach(Array(comps.enumerated()), id: \.offset) { idx, c in
                        if idx > 1 {
                            Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.caption)
                        }
                        Button(c.name) { pane.navigate(to: c.path) }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(idx == comps.count - 1 ? Color.primary.opacity(0.07) : .clear))
                            .fontWeight(idx == comps.count - 1 ? .medium : .regular)
                            .id(idx)
                    }
                }
                .font(.callout)
            }
            .onChange(of: pane.path) { _, _ in
                withAnimation { proxy.scrollTo(pane.pathComponents.count - 1, anchor: .trailing) }
            }
            .onAppear { proxy.scrollTo(pane.pathComponents.count - 1, anchor: .trailing) }
        }
        .frame(minWidth: 60)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { ask(.goTo, pane.path) }
        .help("Double-click to type a path (⇧⌘G)")
    }

    private var filterField: some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).font(.caption)
            TextField("Filter", text: $pane.filter)
                .textFieldStyle(.plain)
                .frame(width: 80)
            if !pane.filter.isEmpty {
                Button { pane.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
    }

    private var moreMenu: some View {
        Menu {
            Toggle("Show Hidden Files", isOn: $pane.showHidden)
            Divider()
            Button("New Folder…") { ask(.newFolder, "untitled folder") }
            Button("New File…") { ask(.newFile, "untitled.txt") }
            Button("Go to Folder…") { ask(.goTo, pane.path) }
            Button("Find in This Folder…") { model.beginSearch(in: pane.side) }
            Button("Home Folder") { pane.goHome() }
            Divider()
            Button("Copy Current Path") { pane.copyPaths([]) }
            if pane.location.server?.isS3 != true {
                Button("Open Terminal Here") { pane.openTerminalHere() }
            }
            if pane.location.isLocal {
                Button("Show in Finder") { pane.revealInFinder([]) }
            }
            Divider()
            pinButton(path: pane.path)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if pane.isConnecting {
            VStack(spacing: 10) {
                ProgressView()
                Text("Connecting to \(pane.location.title)…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = pane.error {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 30)).foregroundStyle(.orange)
                Text(error)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 380)
                HStack {
                    Button("Try Again") {
                        if let s = pane.location.server, pane.items.isEmpty && pane.back.isEmpty { pane.connect(s) } else { pane.reload() }
                    }
                    .keyboardShortcut(.defaultAction)
                    if pane.location.server != nil {
                        Button("Show This Mac") { pane.showLocal() }
                    } else {
                        Button("Go Home") { pane.goHome() }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            table
        }
    }

    private var table: some View {
        let statuses = model.compareStatuses(for: pane.side)
        return Table(of: FileItem.self, selection: $pane.selection, sortOrder: $pane.sortOrder) {
            TableColumn("Name", value: \.sortName) { item in
                HStack(spacing: 6) {
                    Image(nsImage: item.icon).resizable().interpolation(.high).frame(width: 16, height: 16)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(item.isHidden ? .secondary : .primary)
                    if item.isSymlink {
                        Image(systemName: "arrowshape.turn.up.right.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    if let st = statuses[item.id] { CompareTag(status: st, isDirectory: item.isDirectory) }
                    if isEditing(item) {
                        Image(systemName: "pencil.circle.fill").foregroundStyle(Color.accentColor).help("Open in your editor; saves upload automatically")
                    }
                }
            }
            .width(min: 140, ideal: 260)

            TableColumn("Size", value: \.sortSize) { item in
                Text(item.isDirectory ? "—" : Fmt.bytes(item.size))
                    .foregroundStyle(.secondary).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 75, max: 110)

            TableColumn("Modified", value: \.sortDate) { item in
                Text(Fmt.date(item.modified)).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 90, ideal: 150, max: 200)

            TableColumn("Permissions") { item in
                Text(item.permissionString)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .help(item.owner.map { "Owner: \($0)  Mode: \(item.octalPermissions)" } ?? item.octalPermissions)
            }
            .width(min: 70, ideal: 90, max: 110)
        } rows: {
            ForEach(pane.displayed) { item in
                TableRow(item).itemProvider { dragProvider(for: item) }
            }
        }
        .focused($tableFocused)
        .contextMenu(forSelectionType: String.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            let items = pane.displayed.filter { ids.contains($0.id) }
            if items.count == 1 { pane.open(items[0]) }
            else { for i in items where !i.isDirectory { pane.open(i) } }
        }
        .onKeyPress(.delete, phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            pane.delete(pane.selectedItems)
            return .handled
        }
        .onKeyPress(.space) {
            QuickLookController.shared.toggle(app: model)
            return .handled
        }
        .onKeyPress(.downArrow, phases: .down) { press in
            guard press.modifiers.contains(.command), let i = pane.selectedItems.first else { return .ignored }
            pane.open(i)
            return .handled
        }
        .overlay {
            if pane.displayed.isEmpty && !pane.isLoading {
                Text(pane.filter.isEmpty ? "Empty folder" : "No matches").foregroundStyle(.tertiary)
            }
        }
    }

    private func isEditing(_ item: FileItem) -> Bool {
        guard let s = pane.location.server else { return false }
        return model.edits.sessions["\(s.id)|\(item.path)"] != nil
    }

    private func registerRow(_ item: FileItem, server: Server?, on p: NSItemProvider) {
        let payload = RowDragPayload(server: server, items: [
            .init(path: item.path, name: item.name, isDirectory: item.isDirectory, size: item.size, modified: item.modified),
        ])
        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        p.registerDataRepresentation(forTypeIdentifier: UTType.ferryRows.identifier, visibility: .ownProcess) { done in
            done(data, nil)
            return nil
        }
    }

    private func dragProvider(for item: FileItem) -> NSItemProvider {
        flog.info("drag", "Drag started: \(item.path) from \(pane.logName)")
        switch pane.location {
        case .local:
            guard let p = NSItemProvider(contentsOf: URL(fileURLWithPath: item.path)) else {
                flog.error("drag", "Can't drag \(item.path): macOS couldn't make a drag item for it")
                return NSItemProvider()
            }
            // Table hands the pasteboard an empty file URL (seen on macOS 27), so carry the path ourselves
            // for drops on the other pane.
            registerRow(item, server: nil, on: p)
            return p
        case let .remote(server):
            let p = NSItemProvider()
            registerRow(item, server: server, on: p)
            // Lets the row be dropped on Finder or the Desktop: the file is downloaded on drop.
            let type: UTType = item.isDirectory ? .folder
                : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
            p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
                let progress = Progress(totalUnitCount: 1)
                Task { @MainActor in
                    AppModel.shared.downloadForDrag(server: server, item: item) { url, error in
                        progress.completedUnitCount = 1
                        done(url, false, error)
                    }
                }
                return progress
            }
            p.suggestedName = item.name
            return p
        }
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<String>) -> some View {
        let items = pane.displayed.filter { ids.contains($0.id) }
        let other = model.other(pane.side)
        if items.isEmpty {
            Button("New Folder…") { ask(.newFolder, "untitled folder") }
            Button("New File…") { ask(.newFile, "untitled.txt") }
            Button("Refresh") { pane.reload() }
            Divider()
            Button("Copy Current Path") { pane.copyPaths([]) }
            if pane.location.server?.isS3 != true {
                Button("Open Terminal Here") { pane.openTerminalHere() }
            }
        } else {
            if items.count == 1 {
                Button(items[0].isDirectory ? "Open" : "Open in Editor") { pane.open(items[0]) }
                if !items[0].isDirectory {
                    Button("Quick Look") {
                        pane.selection = [items[0].id]
                        model.activeSide = pane.side
                        QuickLookController.shared.toggle(app: model)
                    }
                }
                if items[0].isDirectory {
                    Button("Find in “\(items[0].name)”…") {
                        pane.navigate(to: items[0].path)
                        model.beginSearch(in: pane.side)
                    }
                }
                if pane.location.isLocal && !items[0].isDirectory {
                    Button("Open with Default App") { pane.openWithDefaultApp(items[0]) }
                }
            }
            Button(pane.location.isLocal ? "Upload to \(other.location.title)" : "Download to \(other.location.title)") {
                model.transfer(items, from: pane.location, to: other)
            }
            .disabled(other.location.sameLocation(pane.location) && !pane.location.isLocal)
            Divider()
            if items.count == 1 {
                Button("Rename…") { ask(.rename(items[0]), items[0].name) }
                if items[0].isDirectory { pinButton(path: items[0].path) }
            }
            if pane.location.server?.isS3 != true {
                Button("Permissions…") { ask(.permissions(items), items.first?.octalPermissions ?? "644") }
            }
            Button("Copy Path\(items.count > 1 ? "s" : "")") { pane.copyPaths(items) }
            if pane.location.isLocal {
                Button("Show in Finder") { pane.revealInFinder(items) }
            }
            Divider()
            Button(pane.location.isLocal ? "Move to Trash" : "Delete…", role: .destructive) { pane.delete(items) }
        }
    }

    @ViewBuilder private func pinButton(path: String) -> some View {
        let sid = pane.location.server?.id
        if pane.location.server?.source == .quick {
            EmptyView()
        } else if model.servers.isPinned(serverID: sid, path: path) {
            Button("Unpin from Sidebar") {
                if let p = model.servers.pins.first(where: { $0.serverID == sid && $0.path == path }) { model.servers.unpin(p) }
            }
        } else {
            Button("Pin to Sidebar") { model.servers.pin(serverID: sid, path: path) }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            let sel = pane.selectedItems
            if sel.isEmpty {
                Text("\(pane.displayed.count) item\(pane.displayed.count == 1 ? "" : "s")")
            } else {
                let bytes = sel.filter { !$0.isDirectory }.reduce(Int64(0)) { $0 + $1.size }
                Text("\(sel.count) of \(pane.displayed.count) selected" + (bytes > 0 ? " · \(Fmt.bytes(bytes))" : ""))
            }
            if !pane.showHidden {
                let hidden = pane.items.filter(\.isHidden).count
                if hidden > 0 {
                    Button("\(hidden) hidden") { pane.showHidden = true }.buttonStyle(.plain).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if model.compareMode {
                compareSummary
            } else if let s = pane.location.server {
                Text(s.address).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
    }

    @ViewBuilder private var compareSummary: some View {
        let st = model.compareStatuses(for: pane.side)
        let visible = pane.displayed.compactMap { st[$0.id] }
        let n = { (s: CompareStatus) in visible.filter { $0 == s }.count }
        let changes = n(.onlyHere) + n(.newer) + n(.differs)
        HStack(spacing: 8) {
            if visible.allSatisfy({ $0 == .same }) {
                Label("Matches other pane", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                if n(.onlyHere) > 0 { Text("\(n(.onlyHere)) new").foregroundStyle(.blue) }
                if n(.newer) > 0 { Text("\(n(.newer)) newer").foregroundStyle(.green) }
                if n(.older) > 0 { Text("\(n(.older)) older").foregroundStyle(.orange) }
                if n(.differs) > 0 { Text("\(n(.differs)) differ").foregroundStyle(.purple) }
                if changes > 0 {
                    Button("Select \(changes)") { model.selectChanges(in: pane.side) }
                        .buttonStyle(.link)
                        .help("Select files that are new, newer or different here, then press ⇧⌘C to copy them across")
                }
            }
        }
    }

    // MARK: Prompts

    private func ask(_ p: Prompt, _ initial: String) {
        promptText = initial
        prompt = p
    }

    private var promptTitle: String {
        switch prompt {
        case .newFolder: return "New Folder"
        case .newFile: return "New File"
        case .goTo: return "Go to Folder"
        case let .rename(i): return "Rename “\(i.name)”"
        case .permissions: return "Change Permissions"
        case nil: return ""
        }
    }

    private var promptPlaceholder: String {
        switch prompt {
        case .goTo: return "/var/www/html"
        case .permissions: return "755"
        default: return "Name"
        }
    }

    private var promptAction: String {
        switch prompt {
        case .newFolder, .newFile: return "Create"
        case .goTo: return "Go"
        case .rename: return "Rename"
        case .permissions: return "Apply"
        case nil: return "OK"
        }
    }

    private func submitPrompt() {
        let text = promptText.trimmingCharacters(in: .whitespaces)
        defer { prompt = nil }
        switch prompt {
        case .newFolder: pane.newFolder(named: text)
        case .newFile: pane.newFile(named: text)
        case .goTo: pane.goTo(typed: text)
        case let .rename(i): pane.rename(i, to: text)
        case let .permissions(items):
            guard let mode = UInt32(text, radix: 8), mode <= 0o7777 else { NSSound.beep(); return }
            pane.setPermissions(items, mode: mode)
        case nil: break
        }
    }
}

struct CompareTag: View {
    let status: CompareStatus
    let isDirectory: Bool

    var body: some View {
        if let (text, color) = info {
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .foregroundStyle(color)
                .background(Capsule().fill(color.opacity(0.15)))
        }
    }

    private var info: (String, Color)? {
        switch status {
        case .same: return nil
        case .onlyHere: return (isDirectory ? "NEW FOLDER" : "NEW", .blue)
        case .newer: return ("NEWER", .green)
        case .older: return ("OLDER", .orange)
        case .differs: return (isDirectory ? "TYPE DIFFERS" : "DIFFERS", .purple)
        }
    }
}
