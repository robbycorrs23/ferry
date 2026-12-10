import SwiftUI
import FerryCore

struct SyncSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var session: SyncSession
    @State private var filter: Filter = .all

    enum Filter: String, CaseIterable { case all = "All", toRight = "→", toLeft = "←", deletes = "Deletes", skipped = "Unticked" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sync Folders").font(.title2.weight(.semibold))

            HStack(spacing: 12) {
                endpoint(session.left, session.leftRoot, "Left")
                Picker("", selection: $session.options.direction) {
                    Image(systemName: "arrow.right").tag(SyncDirection.leftToRight).help("Make the right side match the left")
                    Image(systemName: "arrow.left.arrow.right").tag(SyncDirection.both).help("Both ways, newest file wins")
                    Image(systemName: "arrow.left").tag(SyncDirection.rightToLeft).help("Make the left side match the right")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
                endpoint(session.right, session.rightRoot, "Right")
            }
            Text(directionText).font(.callout).foregroundStyle(.secondary)

            if let reason = session.unsupportedReason {
                Label(reason, systemImage: "info.circle").foregroundStyle(.orange)
            } else {
                options
                Divider()
                preview
            }

            HStack {
                summaryText
                Spacer()
                Button("Cancel", role: .cancel) {
                    session.cancelScan()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(syncButtonTitle) {
                    if session.summary.deletes > 0 && !confirmDeletes() { return }
                    model.runSync(session)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.phase != .ready || session.chosen.isEmpty || session.needsRescan)
            }
        }
        .padding(20)
        .frame(width: 780, height: 620)
    }

    private var directionText: String {
        let l = session.left.title, r = session.right.title
        switch session.options.direction {
        case .leftToRight: return "Copies changes from \(l) to \(r)."
        case .rightToLeft: return "Copies changes from \(r) to \(l)."
        case .both: return "Copies in both directions. When a file differs, the newer one wins."
        }
    }

    private func endpoint(_ loc: PaneLocation, _ path: String, _ label: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: loc.iconName)
                .font(.title3)
                .foregroundStyle(loc.isLocal ? Color.secondary : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(label): \(loc.title)").fontWeight(.medium).lineLimit(1)
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .help(path)
    }

    private var options: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Toggle("Only replace a file when the source copy is newer", isOn: $session.options.onlyNewer)
                    .disabled(session.options.direction == .both)
                Picker("Compare by", selection: $session.options.compareDates) {
                    Text("Size and date").tag(true)
                    Text("Size only").tag(false)
                }
                .fixedSize()
            }
            GridRow {
                Toggle(isOn: $session.options.deleteExtras) {
                    Text("Delete files on the destination that aren't in the source")
                        .foregroundStyle(session.options.deleteExtras ? Color.red : Color.primary)
                }
                .disabled(session.options.direction == .both)
                HStack {
                    Text("Skip")
                    TextField(".git, node_modules, *.log", text: $session.excludes)
                        .frame(width: 210)
                        .onSubmit { session.scan(using: model.pool) }
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var preview: some View {
        switch session.phase {
        case .idle:
            Spacer()
        case let .scanning(l, r):
            VStack(spacing: 10) {
                ProgressView()
                Text("Comparing folders…").font(.headline)
                Text("\(l) items on the left · \(r) items on the right").foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(msg):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text(msg).multilineTextAlignment(.center).textSelection(.enabled)
                Button("Try Again") { session.scan(using: model.pool) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            if session.needsRescan {
                HStack {
                    Image(systemName: "arrow.clockwise.circle")
                    Text("The skip list changed.")
                    Button("Compare Again") { session.scan(using: model.pool) }
                }
                .foregroundStyle(.orange)
            }
            if session.actions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 34)).foregroundStyle(.green)
                    Text("Already in sync").font(.headline)
                    Text("Nothing needs to be copied or deleted.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Picker("", selection: $filter) {
                        ForEach(Filter.allCases, id: \.self) { f in Text(filterLabel(f)).tag(f) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    Button("Tick All") { session.enabled.formUnion(visible.map(\.id)) }
                    Button("Untick All") { session.enabled.subtract(visible.map(\.id)) }
                    Button { session.scan(using: model.pool) } label: { Image(systemName: "arrow.clockwise") }
                        .help("Compare again")
                }
                .controlSize(.small)
                actionTable
            }
        }
    }

    private func filterLabel(_ f: Filter) -> String {
        let n: Int
        switch f {
        case .all: n = session.actions.count
        case .toRight: n = session.actions.filter { $0.kind == .copyToRight }.count
        case .toLeft: n = session.actions.filter { $0.kind == .copyToLeft }.count
        case .deletes: n = session.actions.filter { !$0.isCopy }.count
        case .skipped: n = session.actions.filter { !session.enabled.contains($0.id) }.count
        }
        return "\(f.rawValue) \(n)"
    }

    private var visible: [SyncAction] {
        switch filter {
        case .all: return session.actions
        case .toRight: return session.actions.filter { $0.kind == .copyToRight }
        case .toLeft: return session.actions.filter { $0.kind == .copyToLeft }
        case .deletes: return session.actions.filter { !$0.isCopy }
        case .skipped: return session.actions.filter { !session.enabled.contains($0.id) }
        }
    }

    private var actionTable: some View {
        Table(visible) {
            TableColumn("") { a in
                Toggle("", isOn: Binding(
                    get: { session.enabled.contains(a.id) },
                    set: { on in if on { session.enabled.insert(a.id) } else { session.enabled.remove(a.id) } }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            }
            .width(24)
            TableColumn("Action") { a in
                Label(actionText(a), systemImage: actionIcon(a))
                    .foregroundStyle(actionColor(a))
                    .lineLimit(1)
            }
            .width(min: 110, ideal: 140, max: 180)
            TableColumn("Path") { a in
                HStack(spacing: 4) {
                    Image(systemName: a.isDirectory ? "folder" : "doc").foregroundStyle(.secondary)
                    Text(a.path).lineLimit(1).truncationMode(.middle)
                }
                .help(a.path)
            }
            .width(min: 200, ideal: 330)
            TableColumn("Size") { a in
                Text(a.isDirectory || !a.isCopy ? "" : Fmt.bytes(a.size)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 50, ideal: 70, max: 90)
            TableColumn("Why") { a in
                Text(a.reason).foregroundStyle(a.enabledByDefault ? Color.secondary : Color.orange).lineLimit(1)
            }
            .width(min: 100, ideal: 150)
        }
    }

    private func actionText(_ a: SyncAction) -> String {
        let l = session.left.title, r = session.right.title
        switch a.kind {
        case .copyToRight: return a.isDirectory ? "Create on \(r)" : "Copy to \(r)"
        case .copyToLeft: return a.isDirectory ? "Create on \(l)" : "Copy to \(l)"
        case .deleteLeft: return "Delete from \(l)"
        case .deleteRight: return "Delete from \(r)"
        }
    }

    private func actionIcon(_ a: SyncAction) -> String {
        switch a.kind {
        case .copyToRight: return "arrow.right.circle.fill"
        case .copyToLeft: return "arrow.left.circle.fill"
        case .deleteLeft, .deleteRight: return "trash.circle.fill"
        }
    }

    private func actionColor(_ a: SyncAction) -> Color {
        switch a.kind {
        case .copyToRight: return .blue
        case .copyToLeft: return .green
        case .deleteLeft, .deleteRight: return .red
        }
    }

    private var summaryText: some View {
        let s = session.summary
        var parts: [String] = []
        if s.toRight > 0 { parts.append("\(s.toRight) → \(session.right.title) (\(Fmt.bytes(s.bytesRight)))") }
        if s.toLeft > 0 { parts.append("\(s.toLeft) → \(session.left.title) (\(Fmt.bytes(s.bytesLeft)))") }
        if s.deletes > 0 { parts.append("\(s.deletes) to delete") }
        return Text(parts.isEmpty ? "" : parts.joined(separator: " · "))
            .font(.callout)
            .foregroundStyle(s.deletes > 0 ? Color.red : Color.secondary)
            .lineLimit(1)
    }

    private var syncButtonTitle: String {
        let n = session.chosen.filter { !$0.isDirectory || !$0.isCopy }.count
        return n > 0 ? "Sync \(n) Item\(n == 1 ? "" : "s")" : "Sync"
    }

    private func confirmDeletes() -> Bool {
        let n = session.summary.deletes
        let a = NSAlert()
        a.messageText = "Delete \(n) item\(n == 1 ? "" : "s")?"
        a.informativeText = "Sync will delete \(n) item\(n == 1 ? "" : "s") from the destination after copying, including everything inside deleted folders. Files on your Mac go to the Trash; files on a server are deleted permanently."
        a.alertStyle = .critical
        a.addButton(withTitle: "Sync and Delete")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
}
