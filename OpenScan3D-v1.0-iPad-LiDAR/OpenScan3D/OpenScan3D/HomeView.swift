import SwiftUI

struct HomeView: View {
    @EnvironmentObject var store: ProjectStore
    @State private var showScan = false

    var body: some View {
        NavigationStack {
            Group {
                if store.projects.isEmpty {
                    emptyState
                } else {
                    projectList
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("OpenScan 3D")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showScan = true
                    } label: {
                        Label("Nuova scansione", systemImage: "viewfinder")
                            .fontWeight(.semibold)
                    }
                }
            }
            .navigationDestination(for: ProjectMeta.self) { meta in
                ProjectLoaderView(meta: meta)
            }
        }
        .fullScreenCover(isPresented: $showScan) {
            ScanView().environmentObject(store)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 56, weight: .ultraLight))
                .foregroundStyle(Theme.textSecondary)

            VStack(spacing: 8) {
                Text("Archivio vuoto")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Acquisisci oggetti o ambienti con fusione LiDAR multi-frame TSDF, calibra le quote al millimetro ed esporta in STL, 3MF, OBJ, PLY o USDZ.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: 440)
            }

            Button {
                showScan = true
            } label: {
                Label("Avvia scansione", systemImage: "viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
    }

    private var projectList: some View {
        List {
            ForEach(store.projects) { meta in
                NavigationLink(value: meta) {
                    ProjectRow(meta: meta)
                }
                .listRowBackground(Theme.surface)
                .listRowSeparatorTint(Theme.hairline)
            }
            .onDelete { offsets in
                let items = offsets.map { store.projects[$0] }
                items.forEach { store.delete($0) }
            }
        }
        .scrollContentBackground(.hidden)
    }
}

struct ProjectRow: View {
    let meta: ProjectMeta

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                HStack(spacing: 6) {
                    Text(meta.date.formatted(date: .abbreviated, time: .shortened))
                    if let p = meta.profile {
                        Text("·")
                        Text(p.label)
                    }
                    if let w = meta.isWatertight {
                        Text("·")
                        Text(w ? "Solido" : "Aperto")
                            .foregroundStyle(w ? Theme.success : Theme.warning)
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(dims)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Text("\(meta.triangleCount.formatted()) tri")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.vertical, 6)
    }

    private var dims: String {
        func mm(_ v: Float) -> String { String(format: "%.0f", v * 1000) }
        return "\(mm(meta.sizeX)) × \(mm(meta.sizeZ)) × \(mm(meta.sizeY)) mm"
    }
}
