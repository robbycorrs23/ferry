import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("transfersHeight") private var transfersHeight: Double = 220

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 380)
        } detail: {
            VStack(spacing: 0) {
                HSplitView {
                    PaneView(pane: model.left)
                        .frame(minWidth: 320)
                    PaneView(pane: model.right)
                        .frame(minWidth: 320)
                }
                if model.showTransfers {
                    ResizeHandle(height: $transfersHeight)
                    TransfersPanel()
                        .frame(height: transfersHeight)
                }
            }
            .overlay(alignment: .bottom) { ToastStack().padding(.bottom, model.showTransfers ? transfersHeight + 40 : 40) }
            .toolbar { toolbar }
        }
        .sheet(isPresented: $model.showingAddServer) { ServerEditorSheet(server: nil) }
        .sheet(item: $model.editingServer) { ServerEditorSheet(server: $0) }
        .sheet(isPresented: $model.showingBulkAdd) { BulkAddSheet() }
        .sheet(item: $model.syncSession) { SyncSheet(session: $0) }
        .sheet(item: $model.searchSession) { SearchSheet(session: $0) }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: Binding(get: { model.compareMode }, set: { model.compareMode = $0 })) {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .help("Tag files that differ between the two panes (⇧⌘K)")

            Button { model.beginSync() } label: {
                Label("Sync Folders", systemImage: "arrow.triangle.2.circlepath")
            }
            .help("Sync the two folders, with a preview first (⇧⌘S)")

            Button {
                model.copySelectionToOtherPane()
            } label: {
                Label("Copy to Other Pane", systemImage: model.activeSide == .left ? "arrow.right.doc.on.clipboard" : "arrow.left.doc.on.clipboard")
            }
            .help("Copy selected items to the other pane (⇧⌘C)")
            .disabled(model.activePane.selection.isEmpty)

            Button {
                model.transfers.setPaused(!model.transfers.isPaused)
            } label: {
                Label(model.transfers.isPaused ? "Resume Transfers" : "Pause Transfers",
                      systemImage: model.transfers.isPaused ? "play.fill" : "pause.fill")
            }
            .help(model.transfers.isPaused ? "Resume all transfers (⇧⌘P)" : "Pause all transfers (⇧⌘P)")

            Button {
                withAnimation(.easeInOut(duration: 0.15)) { model.showTransfers.toggle() }
            } label: {
                TransfersToolbarIcon()
            }
            .help("Show or hide transfers (⌘T)")
        }
    }
}

struct TransfersToolbarIcon: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let f = model.transfers.overallFraction {
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
                Circle().trim(from: 0, to: f)
                    .stroke(model.transfers.isPaused ? Color.orange : Color.accentColor,
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.up.arrow.down").font(.system(size: 8, weight: .bold))
            }
            .frame(width: 18, height: 18)
        } else {
            Image(systemName: "arrow.up.arrow.down.circle")
        }
    }
}

struct ResizeHandle: View {
    @Binding var height: Double
    @State private var start: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in
                    if start == nil { start = height }
                    height = min(600, max(110, (start ?? height) - v.translation.height))
                }
                .onEnded { _ in start = nil })
    }
}

struct ToastStack: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 6) {
            ForEach(model.toasts) { t in
                HStack(spacing: 8) {
                    Image(systemName: t.systemImage).foregroundStyle(t.isError ? .red : .green)
                    Text(t.message).lineLimit(2)
                }
                .font(.callout)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: model.toasts)
        .allowsHitTesting(false)
    }
}
