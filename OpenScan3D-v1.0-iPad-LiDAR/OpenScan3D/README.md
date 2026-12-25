# OpenScan 3D v1.0 (iPad Pro LiDAR)

Upgrade completo rispetto alla v0.2: passa dalla sola mesh live ARKit (~1–2 cm) a un motore di **fusione volumetrica TSDF multi-frame** con filtro bilaterale, confidenza alta, colore RGB per vertice, estrazione **Surface Nets sub-voxel**, smoothing di **Taubin** senza perdita di volume, **calibrazione con calibro reale** ed esportazione **3MF / STL / OBJ / PLY / USDZ**.

## Cosa è cambiato rispetto alla v0.2

- **DepthFusionEngine.swift (nuovo)**: fusione TSDF sparse `8×8×8` a **3 mm (Oggetto HD)**, **5 mm (Oggetto)** e **12 mm (Ambiente)** utilizzando `smoothedSceneDepth` + `confidenceMap` + `capturedImage` (colore RGB), con filtro bilaterale edge-preserving e throttling termico automatico.
- **ScanSession.swift**: selezione automatica del formato video ad alta risoluzione 60 fps, keyframe gating basato su traslazione/rotazione, indicatore distanza ottimale (25–130 cm), ritaglio **sfera o scatola** e filtro semantico `ARMeshClassification` (pavimento/pareti/soffitto).
- **MeshProcessor.swift**: saldatura vertici con **media posizionale e colore**, **smoothing di Taubin (λ=0.50, μ=-0.53)** per eliminare le ondulazioni LiDAR senza restringere le quote, chiusura automatica dei piccoli buchi, **auto-livellamento base RANSAC**, decimazione via vertex clustering e calibrazione scala.
- **MeshExporter.swift**: aggiunto **3MF** nativo (archivio ZIP STORE + CRC32 senza dipendenze esterne), **PLY binario con RGB**, **OBJ con RGB**, **STL binario** e **USDZ**.
- **MeshViewer.swift**: illuminazione studio a 3 punti, griglia CAD sul piano base, 4 modalità (Argilla, Colore, Normali, Rete) e strumento **Misura 2 punti + Calibra scala**.
- **ProjectStore.swift**: nuovo formato binario `OSM2` con colori RGB per vertice e metadati qualità, retrocompatibile con vecchi file `OSM1`.
- **Interfaccia (`Theme`, `HomeView`, `ScanView`, `ResultView`)**: ridisegnata con stile minimale scuro da studio, zero fronzoli, controlli tattili puliti per iPad.

## Limiti fisici reali del LiDAR iPad Pro

La fusione TSDF multi-frame con confidenza alta riduce drasticamente il rumore del singolo fotogramma, portando la ripetibilità tipica a **~2–4 mm** su oggetti vicini (25–90 cm) opachi e ben illuminati. Per tolleranze meccaniche sub-millimetriche su minuterie lucide o nere servono sempre fotogrammetria dedicata o calibro fisico.

## Compilazione su GitHub Actions + Sideloadly

Sostituisci i file nel repository `OpenScan3D` mantenendo la cartella `Assets.xcassets`, poi fai push su `main`: la action **Build IPA** compila automaticamente `OpenScan3D.ipa` da installare con Sideloadly, AltStore o SideStore.
