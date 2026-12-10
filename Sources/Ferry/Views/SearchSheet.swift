import SwiftUI
import FerryCore

struct SearchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var session: SearchSession
    @State private var selection = Set<String>()
    @FocusState private var queryFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: session.location.iconName)
                    .foregroundStyle(session.location.isLocal ? Color.secondary : Color.green)
                Text("Find in \(session.location.title)").font(.title3.weight(.semibold))
                Text(session.root).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .help(session.root)
            }

            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(session.mode == .names ? "Name, or a pattern like *.php" : "Text to find inside files",
                              text: $session.query)
                        .textFieldStyle(.plain)
                        .focused($queryFocused)
                        .onSubmit { session.start(pool: model.pool) }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

                Picker("", selection: $session.mode) {
                    ForEach(SearchSession.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                if session.running {
                    Button("Stop") { session.stop() }
                } else {
                    Button("Search") { session.start(pool: model.pool) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(session.query.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            HStack(spacing: 6) {
                Text("Skip").foregroundStyle(.secondary)
                TextField(".git, node_modules", text: $session.excludes).frame(width: 220)
                Spacer()
                status
            }
            .font(.callout)

            if let e = session.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            resultsTable

            HStack {
                Text(session.mode == .contents && session.location.server?.isS3 == true
                     ? "Searching inside files isn't available on S3."
                     : session.mode == .contents && !session.location.isLocal
                     ? "Searching inside files runs grep on the server over ssh."
                     : "Double-click a result to show it in the pane.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    session.stop()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 820, height: 560)
        .onAppear { queryFocused = true }
    }

    @ViewBuilder private var status: some View {
        if session.running {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(session.mode == .names
                     ? "\(session.results.count) found · \(session.foldersScanned) folders searched"
                     : "Searching file contents…")
                    .monospacedDigit()
            }
            .foregroundStyle(.secondary)
        } else if !session.searchedQuery.isEmpty && session.error == nil {
            Text(session.results.isEmpty ? "No matches for “\(session.searchedQuery)”"
                 : "\(session.results.count)\(session.limitReached ? "+" : "") result\(session.results.count == 1 ? "" : "s")"
                   + (session.mode == .names ? " in \(session.foldersScanned) folders" : ""))
                .foregroundStyle(.secondary)
        }
    }

    private var resultsTable: some View {
        Table(session.results, selection: $selection) {
            TableColumn("Name") { hit in
                HStack(spacing: 6) {
                    Image(nsImage: hit.isDirectory ? FileIcons.folder : FileIcons.icon(forExtension: (hit.name as NSString).pathExtension))
                        .resizable().frame(width: 16, height: 16)
                    Text(hit.name).lineLimit(1)
                }
            }
            .width(min: 160, ideal: 240)
            TableColumn("Folder") { hit in
                Text(session.relativeFolder(hit)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .help(SFTPConnection.parent(of: hit.path))
            }
            .width(min: 160, ideal: 320)
            TableColumn("Size") { hit in
                Text(hit.size.map(Fmt.bytes) ?? "").foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 50, ideal: 70, max: 90)
            TableColumn("Modified") { hit in
                Text(Fmt.date(hit.mtime)).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 90, ideal: 140)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let hits = session.results.filter { ids.contains($0.id) }
            if hits.count == 1 {
                Button("Show in Pane") { show(hits[0]) }
                if !hits[0].isDirectory {
                    Button("Open in Editor") { open(hits[0]) }
                }
            }
            let other = model.other(session.side)
            Button(session.location.isLocal ? "Upload to \(other.location.title)" : "Download to \(other.location.title)") {
                model.transfer(hits.map(model.item(for:)), from: session.location, to: other)
            }
            Button("Copy Path\(hits.count == 1 ? "" : "s")") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hits.map(\.path).joined(separator: "\n"), forType: .string)
            }
        } primaryAction: { ids in
            if let hit = session.results.first(where: { ids.contains($0.id) }) { show(hit) }
        }
        .overlay {
            if session.results.isEmpty && !session.running && session.searchedQuery.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(.tertiary)
                    Text("Searches this folder and everything inside it.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func show(_ hit: SearchHit) {
        session.stop()
        model.reveal(hit, from: session)
        dismiss()
    }

    private func open(_ hit: SearchHit) {
        let item = model.item(for: hit)
        switch session.location {
        case .local: model.openInEditor(URL(fileURLWithPath: hit.path))
        case let .remote(server): model.edits.open(server: server, item: item)
        }
    }
}
