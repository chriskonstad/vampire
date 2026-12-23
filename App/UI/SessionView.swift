import BurstClustering
import CullIntent
import Photos
import PhotosUI
import SwiftUI

/// An open culling session: grid of its photos (newest first), indexing
/// status, undo/redo, add-photos, Apply. Presented full-screen over the
/// session list; closing it stops all indexing work.
///
/// Camera sessions use the very same screen (grid, pager, HUD, bursts,
/// undo); they swap Add Photos for the camera link, and Apply for Import —
/// keepers come into Photos, rejects simply stay on the card.
struct SessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var pagerIndex: PagerDestination?
    @State private var applyError: String?
    @State private var confirmingApply = false
    @State private var applyResult: AppModel.ApplyResult?
    @State private var addItems: [PhotosPickerItem] = []
    @State private var showsAddPicker = false

    var body: some View {
        NavigationStack {
            sessionContent
        }
        .preferredColorScheme(.dark)
        .modifier(CameraPasswordPrompt(link: model.camera.link))
        #if DEBUG
            // Screenshot/demo hook: `-demo.pagerIndex N` opens the pager on the
            // Nth photo. Fires whenever the session reports readiness: mount,
            // the card listing landing, or images landing — whether the session
            // is restored fully cached or is being fetched live.
            .onAppear { openDemoPager() }
            .onChange(of: model.items.count) { _, _ in openDemoPager() }
            .onChange(of: model.imageRevision) { _, _ in openDemoPager() }
            .onChange(of: model.camera.photos.count) { _, _ in openDemoPager() }
        #endif
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, model.isCameraSession { model.camera.resumeIfNeeded() }
        }
        .photosPicker(
            isPresented: $showsAddPicker,
            selection: $addItems,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: addItems) { _, items in
            guard !items.isEmpty else { return }
            let ids = items.compactMap(\.itemIdentifier)
            addItems = []
            model.addAssetsToCurrentSession(ids)
        }
        .alert("Apply session?", isPresented: $confirmingApply) {
            Button("Apply", role: .destructive) {
                Task { await runApply() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let counts = model.verdictCounts
            let rejects = counts[.reject, default: 0]
            let keeps = counts[.keep, default: 0]
            if rejects > 0 {
                Text(
                    "^[\(rejects) reject](inflect: true) → Recently Deleted. ^[\(keeps) keeper](inflect: true) stay untouched in your library. One confirmation will follow."
                )
            } else {
                Text(
                    "^[\(keeps) keeper](inflect: true) stay untouched in your library. Nothing is marked for deletion."
                )
            }
        }
        .alert("Apply failed", isPresented: .constant(applyError != nil)) {
            Button("OK") { applyError = nil }
        } message: {
            Text(applyError ?? "")
        }
        .sheet(item: $applyResult) { result in
            ApplySummaryView(result: result)
                .presentationDetents([.medium])
        }
    }

    #if DEBUG
        /// Open the demo pager once the session is ready to show that photo:
        /// its frames are cached (or already on disk) and there is a valid
        /// index to open. Idempotent — safe to fire on every readiness change.
        private func openDemoPager() {
            let index = UserDefaults.standard.integer(forKey: "demo.pagerIndex") - 1
            guard index >= 0, index < model.items.count, pagerIndex == nil else { return }
            guard model.camera.cachedCount >= min(24, model.items.count) else { return }
            pagerIndex = PagerDestination(id: index)
            UserDefaults.standard.removeObject(forKey: "demo.pagerIndex")
        }
    #endif

    @ViewBuilder
    private var sessionContent: some View {
        Group {
            if model.isCameraSession && model.items.isEmpty {
                CameraConnectPanel(camera: model.camera)
            } else if model.showUnratedOnly && model.orderedItems.isEmpty && !model.items.isEmpty {
                allRatedFilterPlaceholder
            } else {
                GridView(
                    pagerIndex: $pagerIndex,
                    orderRevision: model.orderRevision,
                    revision: model.verdictRevision,
                    indexRevision: model.indexRevision,
                    imageRevision: model.imageRevision
                )
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .navigationTitle(model.currentSession?.name ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .overlay(alignment: .bottom) { statusBar }
        .fullScreenCover(item: $pagerIndex) { destination in
            // Grid index → photo: both read the session's one order.
            let index = destination.id
            PagerView(
                startPhotoID: model.orderedItems.indices.contains(index) ? model.orderedItems[index].id : nil,
                order: model.order, provider: model.imageProvider)
        }
    }

    private var allRatedFilterPlaceholder: some View {
        let counts = model.verdictCounts
        return VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text("No unrated photos left")
                .font(.title3.bold())
            Text(
                "^[\(counts[.keep, default: 0]) keep](inflect: true), ^[\(counts[.reject, default: 0]) reject](inflect: true)."
            )
            .foregroundStyle(.secondary)
            Button("Show All Photos") {
                model.showUnratedOnly = false
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                dismiss()  // cover binding closes the session
            } label: {
                Label("Sessions", systemImage: "chevron.left")
                    .labelStyle(.titleAndIcon)
            }
        }

        ToolbarItemGroup(placement: .topBarLeading) {
            Button {
                model.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .disabled(!model.canUndo)

            Button {
                model.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
            }
            .disabled(!model.canRedo)
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            sortMenu
            if model.isCameraSession {
                // Import = Apply for the card: keepers' full RAWs into
                // Photos. Nothing is deleted anywhere, so no confirmation.
                let pending = model.camera.pendingImportCount
                Button(pending > 0 ? "Import \(pending)" : "Import") { model.importKeepers() }
                    .bold()
                    .disabled(pending == 0 || model.camera.importProgress != nil)
            } else {
                Button {
                    showsAddPicker = true
                } label: {
                    Label("Add Photos", systemImage: "plus")
                }

                let applicable =
                    model.verdictCounts[.keep, default: 0] + model.verdictCounts[.reject, default: 0]
                Button("Apply") { confirmingApply = true }
                    .bold()
                    .disabled(applicable == 0)
            }
        }
    }

    /// Session order, for the grid and the pager alike.
    private var sortMenu: some View {
        Menu {
            Picker(
                "Order",
                selection: Binding(
                    get: { model.orderSettings.direction },
                    set: { model.orderSettings.direction = $0 }
                )
            ) {
                Label("Newest First", systemImage: "arrow.down").tag(TimeDirection.newestFirst)
                Label("Oldest First", systemImage: "arrow.up").tag(TimeDirection.oldestFirst)
            }
            Toggle(
                isOn: Binding(
                    get: { model.orderSettings.bestFirst },
                    set: { model.orderSettings.bestFirst = $0 }
                )
            ) {
                Label("Best Frame First in Bursts", systemImage: "star")
            }
            Divider()
            Toggle(
                isOn: Binding(
                    get: { model.showUnratedOnly },
                    set: { model.showUnratedOnly = $0 }
                )
            ) {
                Label("Unrated Photos Only", systemImage: "line.3.horizontal.decrease.circle")
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
    }

    private var statusBar: some View {
        let counts = model.verdictCounts
        let progress = model.indexingProgress
        return VStack(spacing: 6) {
            if model.isCameraSession {
                CameraStatusRow(
                    camera: model.camera, offlineItems: model.items, showsConnect: !model.items.isEmpty)
            }
            // Indexing progress: visible bar while the pass runs, gone when
            // done. Informational only — browsing is never gated on it.
            if progress.total > 0 && progress.done < progress.total {
                HStack(spacing: 8) {
                    Image(systemName: "wand.and.rays")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                    Text("\(progress.done)/\(progress.total)")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .transition(.opacity)
            }
            HStack(spacing: 20) {
                Label("\(counts[.keep, default: 0])", systemImage: "heart.fill")
                    .foregroundStyle(.green)
                Label("\(counts[.reject, default: 0])", systemImage: "xmark.bin.fill")
                    .foregroundStyle(.red)
                Spacer()
                if !model.items.isEmpty {
                    unratedToggleButton
                }
            }
            .font(.title3.bold())
            .monospacedDigit()
        }
        .font(.footnote)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.thinMaterial)
        .animation(.default, value: progress.done < progress.total)
    }

    private var unratedToggleButton: some View {
        let active = model.showUnratedOnly
        return Button {
            model.showUnratedOnly.toggle()
        } label: {
            Label(
                "\(model.unratedCount) Unrated",
                systemImage: active
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle"
            )
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(active ? .black : .primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                active ? AnyShapeStyle(.yellow) : AnyShapeStyle(.white.opacity(0.14)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gridUnratedFilterButton")
        .accessibilityLabel(active ? "Showing unrated photos only" : "Show unrated photos only")
    }

    private func runApply() async {
        do {
            applyResult = try await model.apply()
        } catch {
            applyError = "\(error)"
        }
    }
}

/// Post-Apply results: what was kept, what was deleted, and how much storage
/// the cull recovered.
struct ApplySummaryView: View {
    @Environment(\.dismiss) private var dismiss
    let result: AppModel.ApplyResult

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 48))
                .foregroundStyle(.green)
            Text("\(result.sessionName) applied")
                .font(.title3.bold())

            Grid(horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Label("Kept", systemImage: "heart.fill")
                        .foregroundStyle(.green)
                        .gridColumnAlignment(.leading)
                    Text("\(result.keepCount)")
                        .bold()
                        .gridColumnAlignment(.trailing)
                    Text(result.keepBytes.map(Self.format) ?? "—")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                }
                GridRow {
                    Label("Deleted", systemImage: "xmark.bin.fill")
                        .foregroundStyle(.red)
                    Text("\(result.rejectCount)")
                        .bold()
                    Text(result.rejectBytes.map(Self.format) ?? "—")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.body)

            if let freed = result.rejectBytes, freed > 0 {
                Text("\(Self.format(freed)) frees up once Recently Deleted clears (30 days).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(24)
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The grid index the pager should open on, as a value type — `Int` is not
/// `Identifiable`, and a plain `@retroactive` conformance trips lint.
struct PagerDestination: Identifiable {
    let id: Int
}
