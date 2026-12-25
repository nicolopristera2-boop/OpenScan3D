import SwiftUI
import simd

struct ResultView: View {
    @EnvironmentObject var store: ProjectStore

    let rawMesh: RawMesh?
    let initialCrop: CropSettings
    let profile: ScanProfile?
    var onClose: (() -> Void)?
    var onSaved: (() -> Void)?

    @State private var meta: ProjectMeta?
    @State private var mesh: ScanMesh
    @State private var name: String
    @State private var renderMode: RenderMode = .clay
    @State private var activeTab: ToolTab = .export

    @State private var options = ProcessingOptions()
    @State private var format: ExportFormat = .stl
    @State private var unit: ExportUnit = .mm
    @State private var axis: UpAxis = .auto

    @State private var measurePoints: [SIMD3<Float>] = []
    @State private var knownDistanceMm = ""

    @State private var busy = false
    @State private var exportedURL: URL?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    enum ToolTab: String, CaseIterable, Identifiable {
        case clean = "Pulizia"
        case measure = "Misura"
        case export = "Esporta"
        var id: String { rawValue }
    }

    init(mesh: ScanMesh,
         rawMesh: RawMesh? = nil,
         initialCrop: CropSettings = CropSettings(),
         profile: ScanProfile? = nil,
         meta: ProjectMeta?,
         onClose: (() -> Void)? = nil,
         onSaved: (() -> Void)? = nil) {
        self.rawMesh = rawMesh
        self.initialCrop = initialCrop
        self.profile = profile
        self.onClose = onClose
        self.onSaved = onSaved
        _mesh = State(initialValue: mesh)
        _meta = State(initialValue: meta)
        _name = State(initialValue: meta?.name ?? ResultView.defaultName())
    }

    private static func defaultName() -> String {
        let f = DateFormatter()
        f.dateFormat = "dd-MM HH.mm"
        return "Scansione \(f.string(from: Date()))"
    }

    private var measuredMm: Float? {
        guard measurePoints.count == 2 else { return nil }
        return simd_length(measurePoints[1] - measurePoints[0]) * 1000
    }

    var body: some View {
        ZStack {
            MeshViewer(
                mesh: mesh,
                mode: renderMode,
                measureEnabled: activeTab == .measure,
                measurePoints: measurePoints,
                onPickPoint: { pt in
                    if measurePoints.count >= 2 {
                        measurePoints = [pt]
                    } else {
                        measurePoints.append(pt)
                    }
                }
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomDrawer
            }
        }
        .background(Theme.background)
    }

    private var topBar: some View {
        HStack {
            if let onClose {
                Button(action: onClose) {
                    Label("Indietro", systemImage: "chevron.left")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Theme.surface.opacity(0.9), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Picker("Vista", selection: $renderMode) {
                ForEach(RenderMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            .padding(4)
            .background(Theme.surface.opacity(0.9), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
    }

    private var bottomDrawer: some View {
        let topo = mesh.topologyStats()
        let s = mesh.size
        func fmt(_ v: Float) -> String { String(format: "%.1f", v * 1000) }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(fmt(s.x)) × \(fmt(s.z)) × \(fmt(s.y)) mm")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                    Text("\(mesh.vertexCount.formatted()) vertici · \(mesh.triangleCount.formatted()) tri · \(topo.isWatertight ? "Solido" : "\(topo.boundaryEdges) bordi aperti")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(topo.isWatertight ? Theme.success : Theme.textSecondary)
                }
                Spacer()
                Picker("", selection: $activeTab) {
                    ForEach(ToolTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            Divider().overlay(Theme.hairline)

            switch activeTab {
            case .clean:
                cleanTab
            case .measure:
                measureTab
            case .export:
                exportTab
            }

            if let statusMessage {
                Text(statusMessage).font(.caption).foregroundStyle(Theme.success)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: 620)
        .studioPanel()
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private var cleanTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Smoothing Taubin").font(.caption).foregroundStyle(Theme.textSecondary)
                Slider(value: Binding(
                    get: { Double(options.taubinIterations) },
                    set: { options.taubinIterations = Int($0.rounded()) }
                ), in: 0...16)
                Text("\(options.taubinIterations) cicli").font(.caption.monospacedDigit()).frame(width: 54, alignment: .trailing)
            }

            HStack {
                Text("Saldatura vertici").font(.caption).foregroundStyle(Theme.textSecondary)
                Slider(value: $options.weldToleranceMm, in: 0.2...2.0, step: 0.1)
                Text(String(format: "%.1f mm", options.weldToleranceMm)).font(.caption.monospacedDigit()).frame(width: 54, alignment: .trailing)
            }

            HStack {
                Text("Decimazione").font(.caption).foregroundStyle(Theme.textSecondary)
                Slider(value: $options.decimateRatio, in: 0.25...1.0, step: 0.05)
                Text("\(Int((options.decimateRatio * 100).rounded()))%").font(.caption.monospacedDigit()).frame(width: 54, alignment: .trailing)
            }

            HStack(spacing: 16) {
                Toggle("Chiudi buchi", isOn: $options.fillSmallHoles)
                Toggle("Livella base", isOn: $options.autoLevelFloor)
                Toggle("No isole", isOn: $options.removeIslands)
            }
            .font(.caption)

            Button {
                reprocess()
            } label: {
                Text(busy ? "Elaborazione…" : "Applica elaborazione")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy)
        }
    }

    private var measureTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tocca 2 punti sul modello 3D per misurare la distanza o calibrare la scala rispetto a un calibro reale.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Distanza misurata").font(.caption2).foregroundStyle(Theme.textSecondary)
                    Text(measuredMm.map { String(format: "%.2f mm", $0) } ?? "—")
                        .font(.title3.monospacedDigit().weight(.semibold))
                }
                Spacer()
                if !measurePoints.isEmpty {
                    Button("Azzera punti") {
                        measurePoints = []
                        knownDistanceMm = ""
                    }
                    .font(.caption.weight(.medium))
                }
            }

            if let dist = measuredMm, dist > 0.1 {
                HStack(spacing: 10) {
                    TextField("Quota reale (mm)", text: $knownDistanceMm)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                    Button("Calibra scala") {
                        let normalized = knownDistanceMm.replacingOccurrences(of: ",", with: ".")
                        guard let realMm = Float(normalized), realMm > 0.1 else {
                            errorMessage = "Inserisci una misura valida in millimetri."
                            return
                        }
                        let factor = realMm / dist
                        mesh.positions = mesh.positions.map { $0 * factor }
                        measurePoints = measurePoints.map { $0 * factor }
                        options.scaleFactor *= factor
                        errorMessage = nil
                        statusMessage = String(format: "Scala calibrata (×%.4f)", factor)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var exportTab: some View {
        VStack(spacing: 10) {
            TextField("Nome scansione", text: $name)
                .textFieldStyle(.roundedBorder)

            Picker("Formato", selection: $format) {
                ForEach(ExportFormat.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if format != .usdz {
                HStack {
                    Picker("Unità", selection: $unit) {
                        ForEach(ExportUnit.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Spacer()
                    Picker("Asse", selection: $axis) {
                        ForEach(UpAxis.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                .font(.caption)
            } else {
                Text("USDZ esporta sempre in metri con asse Y verso l'alto.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            HStack(spacing: 10) {
                if meta == nil {
                    Button {
                        saveOnly()
                    } label: {
                        Label("Salva", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }

                Button {
                    runExport()
                } label: {
                    Label(busy ? "Attendi…" : "Esporta \(format.label)", systemImage: "arrow.up.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)

                if let url = exportedURL {
                    ShareLink(item: url) {
                        Label("Condividi", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: Azioni

    private func reprocess() {
        guard !busy else { return }
        busy = true
        statusMessage = nil
        errorMessage = nil
        let sourceRaw = rawMesh ?? RawMesh(positions: mesh.positions, indices: mesh.indices, colors: mesh.colors)
        let crop = rawMesh != nil ? initialCrop : CropSettings()
        let opts = options
        Task.detached(priority: .userInitiated) {
            let updated = MeshProcessor.process(sourceRaw, crop: crop, options: opts)
            await MainActor.run {
                busy = false
                if updated.isEmpty {
                    errorMessage = "I filtri attuali hanno svuotato la mesh."
                } else {
                    mesh = updated
                    measurePoints = []
                    statusMessage = "Mesh aggiornata"
                }
            }
        }
    }

    @MainActor
    private func ensureSaved() throws -> ProjectMeta {
        let clean = name.trimmingCharacters(in: .whitespaces)
        let finalName = clean.isEmpty ? "Scansione" : clean
        if let current = meta {
            var updated = try store.update(meta: current, mesh: mesh)
            if updated.name != finalName {
                updated = try store.rename(updated, to: finalName)
            }
            meta = updated
            return updated
        }
        let saved = try store.save(mesh: mesh, name: finalName, profile: profile)
        meta = saved
        return saved
    }

    @MainActor
    private func saveOnly() {
        do {
            _ = try ensureSaved()
            onSaved?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func runExport() {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        statusMessage = nil
        exportedURL = nil
        let currentMesh = mesh
        let fmt = format
        let u = unit
        let ax = axis

        Task {
            do {
                let saved = try ensureSaved()
                let folder = store.folderURL(saved)
                let base = saved.name
                let url = try await Task.detached(priority: .userInitiated) {
                    try MeshExporter.export(mesh: currentMesh, format: fmt, unit: u, upAxis: ax, baseName: base, folder: folder)
                }.value
                exportedURL = url
                statusMessage = "Salvato come \(url.lastPathComponent)"
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }
}

struct ProjectLoaderView: View {
    @EnvironmentObject var store: ProjectStore
    let meta: ProjectMeta

    @State private var mesh: ScanMesh?
    @State private var error: String?

    var body: some View {
        Group {
            if let mesh {
                ResultView(mesh: mesh, profile: meta.profile, meta: meta)
            } else if let error {
                Text(error).foregroundStyle(Theme.danger).padding()
            } else {
                ProgressView("Caricamento…")
            }
        }
        .navigationTitle(meta.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                mesh = try store.loadMesh(meta)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
