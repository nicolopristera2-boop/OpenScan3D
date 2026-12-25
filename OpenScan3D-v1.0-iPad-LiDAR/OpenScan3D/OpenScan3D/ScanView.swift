import SwiftUI

struct ScanView: View {
    @EnvironmentObject var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = ScanSession()

    @State private var showCropPanel = false
    @State private var processing = false
    @State private var rawCapture: RawMesh?
    @State private var resultMesh: ScanMesh?
    @State private var showResult = false
    @State private var showEmptyAlert = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if session.supportsLiDAR {
                ARViewContainer(session: session).ignoresSafeArea()
                overlay
            } else {
                unsupported
            }

            if processing {
                Color.black.opacity(0.65).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text(session.profile.usesTSDF ? "Fusione volume TSDF e pulizia…" : "Elaborazione mesh…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                }
                .studioPanel()
            }
        }
        .onAppear {
            if session.state == .idle { session.start() }
        }
        .onDisappear {
            if !showResult { session.shutdown() }
        }
        .fullScreenCover(isPresented: $showResult) {
            if let mesh = resultMesh {
                ResultView(
                    mesh: mesh,
                    rawMesh: rawCapture,
                    initialCrop: session.cropSettings(),
                    profile: session.profile,
                    meta: nil,
                    onClose: { showResult = false },
                    onSaved: {
                        showResult = false
                        session.shutdown()
                        dismiss()
                    }
                )
                .environmentObject(store)
            }
        }
        .alert("Nessuna geometria", isPresented: $showEmptyAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Scansiona lentamente l'oggetto a 30–120 cm finché il contatore frame aumenta, oppure amplia il ritaglio.")
        }
    }

    // MARK: Interfaccia di acquisizione pulita

    private var overlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()

            // Mirino centrale discreto per valutare la distanza
            if session.state == .scanning && session.centerDistanceCm != nil {
                distanceReticle
                    .padding(.bottom, 12)
            }

            if showCropPanel {
                CropPanel(session: session)
                    .frame(maxWidth: 540)
                    .padding(.horizontal)
                    .padding(.bottom, 10)
            }

            profileSelector
                .padding(.bottom, 10)

            controls
                .padding(.bottom, 14)
        }
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            Button {
                session.shutdown()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Theme.surface.opacity(0.88), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                    .foregroundStyle(Theme.textPrimary)
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 12) {
                if session.profile.usesTSDF {
                    Text("\(session.integratedFrames) frame · \(Int(session.profile.voxelSize * 1000)) mm")
                } else {
                    Text("\(session.triangleCount.formatted(.number.notation(.compactName))) tri")
                }
                if let d = session.centerDistanceCm {
                    Text("·")
                        .foregroundStyle(Theme.textSecondary)
                    Text("\(d) cm")
                        .foregroundStyle(distanceColor(d))
                }
            }
            .font(.footnote.monospacedDigit().weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Theme.surface.opacity(0.88), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))

            Spacer()

            // Placeholder simmetrico
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .overlay(alignment: .bottom) {
            if !session.trackingWarning.isEmpty || session.thermalWarning {
                Text(session.thermalWarning ? "Temperatura alta · rallento acquisizione" : session.trackingWarning)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.warning)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .offset(y: 38)
            }
        }
    }

    private var distanceReticle: some View {
        let d = session.centerDistanceCm ?? 0
        let ok = d >= 25 && d <= 130
        return Text(ok ? "Distanza ottimale" : (d < 25 ? "Troppo vicino" : "Avvicinati per maggiore dettaglio"))
            .font(.caption.weight(.medium))
            .foregroundStyle(ok ? Theme.textSecondary : Theme.warning)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var profileSelector: some View {
        HStack(spacing: 4) {
            ForEach(ScanProfile.allCases) { p in
                Button {
                    session.setProfile(p)
                } label: {
                    Text(p.label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(session.profile == p ? Color.white.opacity(0.16) : Color.clear)
                        )
                        .foregroundStyle(session.profile == p ? .white : Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.surface.opacity(0.88), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var controls: some View {
        HStack(spacing: 14) {
            DockButton(title: "Azzera", icon: "arrow.counterclockwise") {
                session.reset()
            }
            DockButton(
                title: session.state == .paused ? "Riprendi" : "Pausa",
                icon: session.state == .paused ? "play.fill" : "pause.fill"
            ) {
                session.state == .paused ? session.resume() : session.pause()
            }
            DockButton(title: "Ritaglio", icon: "viewfinder.rectangular", active: showCropPanel) {
                withAnimation(.easeOut(duration: 0.18)) { showCropPanel.toggle() }
            }
            DockButton(title: session.showMeshOverlay ? "Maglia" : "Pulita", icon: "square.grid.3x3", active: session.showMeshOverlay) {
                session.showMeshOverlay.toggle()
            }
            DockButton(
                title: "Elabora",
                icon: "checkmark",
                primary: true,
                disabled: session.profile.usesTSDF ? (session.integratedFrames == 0 && session.vertexCount == 0) : session.vertexCount == 0
            ) {
                finish()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func distanceColor(_ d: Int) -> Color {
        if d >= 25 && d <= 130 { return Theme.success }
        if d <= 240 { return Theme.textPrimary }
        return Theme.warning
    }

    private var unsupported: some View {
        VStack(spacing: 14) {
            Image(systemName: "sensor.tag.radiowaves.forward")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Theme.textSecondary)
            Text("Sensore LiDAR richiesto")
                .font(.title3.weight(.semibold))
            Text("OpenScan 3D utilizza il sensore LiDAR di iPad Pro (o iPhone Pro).")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Button("Chiudi") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    private func finish() {
        if session.state == .scanning { session.pause() }
        processing = true
        let crop = session.cropSettings()

        Task {
            let raw = await session.captureRaw()
            let processed = await Task.detached(priority: .userInitiated) {
                MeshProcessor.process(raw, crop: crop, options: ProcessingOptions())
            }.value
            await MainActor.run {
                processing = false
                if processed.isEmpty {
                    showEmptyAlert = true
                } else {
                    rawCapture = raw
                    resultMesh = processed
                    showResult = true
                }
            }
        }
    }
}

struct CropPanel: View {
    @ObservedObject var session: ScanSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Volume di ritaglio")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Picker("", selection: $session.cropShape) {
                    ForEach(CropShape.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
            }

            if session.cropCenter == nil {
                Text("Tocca l'oggetto nella vista fotocamera per centrare il volume di ritaglio e risparmiare memoria durante la fusione TSDF.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                if session.cropShape == .sphere {
                    HStack {
                        Text("Raggio").font(.caption).foregroundStyle(Theme.textSecondary)
                        Slider(value: $session.cropRadius, in: 0.05...2.50)
                        Text("\(Int((session.cropRadius * 100).rounded())) cm")
                            .font(.caption.monospacedDigit())
                            .frame(width: 52, alignment: .trailing)
                    }
                } else {
                    HStack {
                        Text("Lato").font(.caption).foregroundStyle(Theme.textSecondary)
                        Slider(value: $session.cropBoxHalf, in: 0.05...2.50)
                        Text("\(Int((session.cropBoxHalf * 200).rounded())) cm")
                            .font(.caption.monospacedDigit())
                            .frame(width: 52, alignment: .trailing)
                    }
                }

                Toggle("Taglio base millimetri", isOn: $session.floorCutEnabled)
                    .font(.caption)

                if session.floorCutEnabled {
                    HStack {
                        Text("Quota").font(.caption).foregroundStyle(Theme.textSecondary)
                        Slider(value: $session.floorCutMm, in: 0...500)
                        Text("\(Int(session.floorCutMm.rounded())) mm")
                            .font(.caption.monospacedDigit())
                            .frame(width: 58, alignment: .trailing)
                    }
                }

                Button("Rimuovi volume", role: .destructive) {
                    session.clearCrop()
                }
                .font(.caption.weight(.medium))
            }

            if !session.profile.usesTSDF {
                Divider().overlay(Theme.hairline)
                HStack(spacing: 12) {
                    Toggle("Escludi pavimento", isOn: $session.excludeFloorClass)
                    Toggle("Escludi pareti", isOn: $session.excludeWallClass)
                }
                .font(.caption)
            }
        }
        .studioPanel()
    }
}
