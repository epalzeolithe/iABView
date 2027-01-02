import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private var isRunningOnIPhone: Bool {
    #if os(iOS)
    UIDevice.current.userInterfaceIdiom == .phone
    #else
    false
    #endif
}

#if os(macOS)
// `.navigationTitle` on a NavigationSplitView column doesn't reliably drive
// the actual NSWindow title bar text, so the CPU readout never showed up
// there. Reaching the window directly through its hosting NSView is the
// dependable way to set it from SwiftUI.
private struct WindowTitleSetter: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { configure(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configure(nsView.window)
    }

    private func configure(_ window: NSWindow?) {
        window?.title = title
    }
}

/// Numéro et date de build, en petite police. Le numéro (CFBundleVersion) est incrémenté par
/// Scripts/build-number.sh ; la date est celle de modification de l'exécutable (édition de liens).
private struct BuildNumberLabel: View {
    private static let text: String = {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        guard let url = Bundle.main.executableURL,
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return "build \(build)" }
        return "build \(build) · " + date.formatted(date: .numeric, time: .shortened)
    }()

    var body: some View {
        Text(Self.text)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}
#endif

struct ContentView: View {
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @State private var cpuMonitor = CPUMonitor()
    #endif
    var initialBundleURL: URL? = nil
    @State private var model = FlightViewModel()
    @State private var recorder = ScreenRecorder()
    @State private var detachedWindows = DetachedWindowManager()
    @State private var isChaseCam3DPresented = false
    @AppStorage("workspaceLayout") private var layout = WorkspaceLayout.standard
    @AppStorage("frontVideoShowsHUD") private var frontVideoShowsHUD = true
    @State private var isKeyboardHelpPresented = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var isBookmarkDialogPresented = false
    @State private var bookmarkTimeText = ""
    /// Ouverture automatique du dernier vol en attente : l'écran d'accueil montre les derniers vols pendant
    /// `lastBundleAutoOpenDelay`, puis le premier s'ouvre si l'utilisateur n'a rien choisi entre-temps.
    @State private var isAutoOpeningLastBundle = false
    private let lastBundleAutoOpenDelay: Duration = .seconds(2)
    @State private var didAskToRestoreLastBundle = false
    @State private var isBundleImporterPresented = false

    private var cpuUsageText: String {
        #if os(macOS)
        cpuMonitor.usageText
        #else
        ""
        #endif
    }

    #if os(macOS)
    /// « ABView — <vol>.abv — CPU xx % » : le nom du bundle ouvert et la charge CPU, quand ils sont connus.
    private var windowTitle: String {
        ["ABView", model.bundleURL?.lastPathComponent, cpuUsageText.isEmpty ? nil : cpuUsageText]
            .compactMap { $0 }
            .joined(separator: " — ")
    }
    #endif

    var body: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            FlightSidebar(
                bundleName: model.bundleURL?.lastPathComponent,
                recentBundles: model.recentBundles,
                bookmarks: model.bookmarks,
                currentBookmarkID: { model.currentBookmarkID },
                onOpen: openBundlePanel,
                onSelectRecent: { recent in
                    isAutoOpeningLastBundle = false
                    model.openBundle(recent.url)
                    preferredCompactColumn = .detail
                },
                onShowFlight: { preferredCompactColumn = .detail },
                onOpenBookmarksFile: model.openBookmarksFile,
                onReloadBookmarks: model.reloadBookmarks,
                onRemoveBookmark: model.removeBookmark,
                figureReport: model.figureReport,
                onAssociationsChanged: model.saveBookmarksFigures,
                onSelectBookmark: { bookmark in
                    model.goToBookmark(bookmark)
                    preferredCompactColumn = .detail
                }
            )
            .navigationSplitViewColumnWidth(min: 190, ideal: 240)
        } detail: {
            FlightWorkspace(
                model: model,
                isRecording: recorder.isRecording,
                onOpen: openBundlePanel,
                onSelectRecent: { recent in
                    isAutoOpeningLastBundle = false
                    model.openBundle(recent.url)
                    preferredCompactColumn = .detail
                },
                autoOpenBundleName: isAutoOpeningLastBundle ? model.lastBundleName : nil,
                onCancelAutoOpen: { isAutoOpeningLastBundle = false },
                onToggleRecording: {
                    recorder.toggleRecording()
                },
                onAddBookmark: { isBookmarkDialogPresented = true },
                onDetachFront: { detachedWindows.showFrontVideo(model: model) },
                onDetachBack: { detachedWindows.showBackVideo(model: model) },
                onDetachAircraft: { detachedWindows.showAircraft(model: model) },
                onDetachFlightPath: { detachedWindows.showGPS(model: model) },
                onOpenChaseCam3D: {
                    #if os(macOS)
                    detachedWindows.showChaseCam3D(model: model)
                    #else
                    isChaseCam3DPresented = true
                    #endif
                },
                layout: layout
            )
            // Layout 3 : pas de suivi dynamique de la vue 360°.
            .onChange(of: layout, initial: true) { _, newLayout in
                // Layouts 3 et 5 : vue 360° fixe (le HUD doit rester conforme à l'image).
                model.setVideo360DynamicAllowed(newLayout != .videoMain && newLayout != .hud)
                // Layouts 3 et 5 : vue 360° activée par défaut si elle est disponible.
                model.setVideo360EnabledByDefault(newLayout == .videoMain || newLayout == .hud)
                // Layout 5 : le HUD est réactivé à l'arrivée sur le layout.
                if newLayout == .hud { frontVideoShowsHUD = true }
            }
            #if os(iOS)
            .toolbar { mainToolbar }
            #endif
        }
        #if os(iOS)
        // Le volet se superpose au détail au lieu de le redimensionner : sinon chaque image de
        // l'animation relance la mise en page des vidéos, de la 3D et des graphiques.
        .navigationSplitViewStyle(.prominentDetail)
        #endif
        #if os(macOS)
        .frame(minWidth: 1_100, minHeight: 720)
        .background(
            WindowTitleSetter(title: windowTitle)
        )
        .task {
            cpuMonitor.start()
        }
        #endif
        // Le raccourci Z vit hors du Menu de la toolbar : les raccourcis d'un Menu ne sont pas
        // fiables tant que le menu n'a pas été ouvert.
        .background(
            Button("Zoom timeline") { model.toggleTimelineZoom() }
                .keyboardShortcut("z", modifiers: [])
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
        // Idem pour I (inversion du montage) et ⌃R (recharger bookmark.csv).
        .background(
            Group {
                Button("Inverser le montage caméra") {
                    if !model.samples.isEmpty { model.toggleCameraInversion() }
                }
                .keyboardShortcut("i", modifiers: [])
                Button("Recharger bookmark.csv") {
                    if !model.samples.isEmpty { model.reloadBookmarks() }
                }
                .keyboardShortcut("r", modifiers: .control)
                // Le bouton de la barre d'outils a disparu : M (couper le son) reste actif ici.
                Button("Couper le son") {
                    if !model.samples.isEmpty { model.toggleAudioMuted() }
                }
                .keyboardShortcut("m", modifiers: [])
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .onAppear {
            guard !didAskToRestoreLastBundle else { return }
            didAskToRestoreLastBundle = true
            if let initialBundleURL {
                model.openBundle(initialBundleURL)
                preferredCompactColumn = .detail
            } else {
                isAutoOpeningLastBundle = model.lastBundleName != nil
            }
        }
        #if os(macOS)
        // Fermer la fenêtre ne quitte pas l'app : sans cela la vidéo (et son son) continuerait, y compris
        // dans les fenêtres détachées qui partagent les mêmes lecteurs.
        .onDisappear {
            model.pausePlayback()
            detachedWindows.closeAll()
        }
        #endif
        .onOpenURL(perform: handleOpenURL)
        #if os(macOS)
        // Un lien iabview:// est traité par la fenêtre existante au lieu d'en ouvrir une nouvelle.
        .handlesExternalEvents(preferring: ["\(DeepLink.scheme):"], allowing: ["*"])
        #endif
        .task(id: isAutoOpeningLastBundle) {
            guard isAutoOpeningLastBundle else { return }
            do {
                try await Task.sleep(for: lastBundleAutoOpenDelay)
            } catch {
                return
            }
            // Un vol choisi entre-temps (liste, panneau, lien) a priorité sur l'ouverture automatique.
            guard isAutoOpeningLastBundle, model.bundleURL == nil, !model.isLoading else { return }
            isAutoOpeningLastBundle = false
            model.openLastBundle()
        }
        .sheet(isPresented: $isBookmarkDialogPresented) {
            BookmarkCreationSheet(
                timeText: bookmarkTimeText,
                onAdd: { name, code in
                    // Le code choisi est mémorisé : les prochains favoris de même texte afficheront la figure.
                    if let code { AerobaticFigureLibrary.learn(name: name, code: code) }
                    model.addBookmark(named: name)
                    isBookmarkDialogPresented = false
                },
                onCancel: { isBookmarkDialogPresented = false }
            )
        }
        // Heure figée à l'ouverture du dialogue : lire `currentTime` dans le message ferait
        // réévaluer tout `ContentView` (et donc l'espace de travail) à chaque tick de lecture.
        .onChange(of: isBookmarkDialogPresented) { _, isPresented in
            if isPresented { bookmarkTimeText = model.currentTime.clockString }
        }
        #if !os(macOS)
        .sheet(isPresented: $isChaseCam3DPresented) {
            ChaseCam3DView(model: model)
        }
        .onChange(of: isChaseCam3DPresented) { _, isPresented in
            model.setChaseCam3DWindowOpen(isPresented)
        }
        #endif
        .sheet(isPresented: $isKeyboardHelpPresented) {
            KeyboardShortcutsView()
        }
        .fileImporter(
            isPresented: $isBundleImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            _ = url.startAccessingSecurityScopedResource()
            model.openBundle(url)
            preferredCompactColumn = .detail
        }
        .modifier(FlightErrorAlerts(model: model, recorder: recorder))
        #if os(macOS)
        .toolbar { mainToolbar }
        #endif
    }

    /// Barre d'outils principale. Sur iPad elle doit être attachée à la colonne de détail : posée sur
    /// le `NavigationSplitView`, elle n'affiche que le bouton du volet latéral.
    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
            #if os(macOS)
            ToolbarItem {
                BuildNumberLabel()
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarSpacer(.fixed)
            #endif

            // Groupe isolé des autres icônes : vue 360° et suivi dynamique.
            ToolbarItem {
                Video360Toggles(model: model)
            }

            do {
                // Élément à part : dans le groupe principal, l'iPad le repliait dans le menu « … ».
                ToolbarItem {
                    Menu {
                        Picker("Layout", selection: $layout) {
                            ForEach(WorkspaceLayout.allCases) { Text($0.title).tag($0) }
                        }
                        // Inline : les layouts sont directement dans le menu, sans sous-menu « Layout ».
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Label(layout.title, systemImage: "rectangle.3.group")
                    }
                    .help("Disposition de l'espace de travail")
                }
            }

            ToolbarSpacer(.fixed)

            ToolbarItemGroup {
                if !isRunningOnIPhone {
                    Button {
                        #if os(macOS)
                        detachedWindows.showChaseCam3D(model: model)
                        #else
                        isChaseCam3DPresented = true
                        #endif
                    } label: {
                        Label("Cam 3D", systemImage: "airplane.path.dotted")
                    }
                    .disabled(model.samples.isEmpty)

                #if os(macOS)
                Button {
                    openWindow(id: "abv-creator")
                } label: {
                    Label("Créer un fichier ABV…", systemImage: "shippingbox.and.arrow.backward")
                }
                .help("Assembler les sources d’un vol (caméra, GPS, iPhone) en un fichier ABV")

                Button {
                    openWindow(id: "abv-editor")
                } label: {
                    Label("Éditer un fichier ABV…", systemImage: "scissors")
                }
                .help("Couper le début et la fin d’un fichier ABV sans écraser l’original")

                Button(action: updateHistoricalMETAR) {
                    if model.isUpdatingMETAR {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Mise à jour METAR en cours")
                    } else {
                        Label("Mettre à jour les METAR", systemImage: "cloud.sun.rain")
                    }
                }
                .disabled(model.samples.isEmpty || model.isUpdatingMETAR)
                .help("Télécharger les METAR historiques LFMT et mettre à jour metar.csv")

                Menu {
                    Button("Caméra avant") {
                        detachedWindows.showFrontVideo(model: model)
                    }
                    Button("Caméra arrière") {
                        detachedWindows.showBackVideo(model: model)
                    }
                    Button("Vue 3D") {
                        detachedWindows.showAircraft(model: model)
                    }
                    Button("Trajectoire GPS") {
                        detachedWindows.showGPS(model: model)
                    }
                    Button("Chase cam 3D") {
                        detachedWindows.showChaseCam3D(model: model)
                    }
                } label: {
                    Label("Détacher une vue", systemImage: "macwindow.on.rectangle")
                }
                .disabled(model.samples.isEmpty)
                #endif

                Menu {
                    Text("Pitch de montage : \(model.mountingPitch, format: .number.precision(.fractionLength(0...1)))°")
                    Button("Pitch caméra +1°") {
                        model.adjustMountingPitch(by: 1)
                    }
                    Button("Pitch caméra −1°") {
                        model.adjustMountingPitch(by: -1)
                    }
                    Button("Calibrer sur l’image courante") {
                        model.calibrateAtCurrentFrame()
                    }
                    Divider()
                    Text("Décalage GPS : \(model.gpsOffset, format: .number.precision(.fractionLength(0...2))) s")
                    Button("Avancer le GPS de 1 s (GPS en retard)") {
                        model.adjustGPSOffset(by: 1)
                    }
                    Button("Avancer le GPS de 0,1 s") {
                        model.adjustGPSOffset(by: 0.1)
                    }
                    Button("Retarder le GPS de 0,1 s") {
                        model.adjustGPSOffset(by: -0.1)
                    }
                    Button("Retarder le GPS de 1 s (GPS en avance)") {
                        model.adjustGPSOffset(by: -1)
                    }
                    Button(model.isSearchingGPSOffset ? "Recherche du décalage GPS…" : "Chercher le décalage GPS automatiquement") {
                        Task { await model.autoDetectGPSOffset() }
                    }
                    .disabled(model.isSearchingGPSOffset || model.samples.isEmpty)
                    if let message = model.gpsOffsetSearchMessage {
                        Text(message)
                    }
                    Button("Réinitialiser le décalage GPS") {
                        model.resetGPSOffset()
                    }
                    .disabled(model.gpsOffset == 0)
                    Divider()
                    Button(model.isTimelineZoomed ? "Désactiver le zoom timeline" : "Zoomer la timeline") {
                        model.toggleTimelineZoom()
                    }

                    Toggle(
                        "Afficher les axes 3D",
                        isOn: Binding(
                            get: { model.shows3DAxes },
                            set: { _ in model.toggle3DAxes() }
                        )
                    )
                    Toggle(
                        "Afficher la traînée 3D",
                        isOn: Binding(
                            get: { model.showsTrajectoryTrail },
                            set: { _ in model.toggleTrajectoryTrail() }
                        )
                    )
                    Toggle(
                        "Orienter l'avion sur le cap absolu",
                        isOn: Binding(
                            get: { model.usesAbsoluteHeading },
                            set: { _ in model.toggleAbsoluteHeading() }
                        )
                    )
                    if model.hasFGPXAttitude {
                        Divider()
                        Toggle(
                            "Attitude et accélérations : Gyroflow",
                            isOn: Binding(
                                get: { model.activeAttitudeSource == .gyroflow },
                                set: { _ in model.setAttitudeSource(.gyroflow) }
                            )
                        )
                        Toggle(
                            "Attitude et accélérations : RaceBox Mini S",
                            isOn: Binding(
                                get: { model.activeAttitudeSource == .racebox },
                                set: { _ in model.setAttitudeSource(.racebox) }
                            )
                        )
                    }
                    if model.hasSecondaryGPS || model.hasTertiaryGPS {
                        Divider()
                        Toggle(
                            "Source GPS : principal",
                            isOn: Binding(
                                get: { model.activeGPSSource == .primary },
                                set: { _ in model.setGPSSource(.primary) }
                            )
                        )
                        if model.hasSecondaryGPS {
                            Toggle(
                                "Source GPS : GPS2 GPX",
                                isOn: Binding(
                                    get: { model.activeGPSSource == .secondary },
                                    set: { _ in model.setGPSSource(.secondary) }
                                )
                            )
                        }
                        if model.hasTertiaryGPS {
                            Toggle(
                                "Source GPS : GPS3 FGPX",
                                isOn: Binding(
                                    get: { model.activeGPSSource == .tertiary },
                                    set: { _ in model.setGPSSource(.tertiary) }
                                )
                            )
                        }
                        Toggle(
                            "Afficher les 2 GPS en 3D",
                            isOn: Binding(
                                get: { model.showsBothGPSTrajectories },
                                set: { _ in model.toggleBothGPSTrajectories() }
                            )
                        )
                        Toggle(
                            "Afficher uniquement le GPS2 en 3D",
                            isOn: Binding(
                                get: { model.showsOnlySecondaryGPSTrajectory },
                                set: { _ in model.toggleOnlySecondaryGPSTrajectory() }
                            )
                        )
                        Divider()
                    }

                    Toggle(
                        "Montage caméra inversé",
                        isOn: Binding(
                            get: { model.isCameraInverted },
                            set: { _ in model.toggleCameraInversion() }
                        )
                    )
                } label: {
                    Label(
                        "Calibration \(model.mountingPitch, format: .number.precision(.fractionLength(1)))°",
                        systemImage: "airplane.circle"
                    )
                }
                .disabled(model.samples.isEmpty)

                }
            }
    }

    #if os(macOS)
    private func updateHistoricalMETAR() {
        guard !model.hasBundleWriteAuthorization else {
            model.updateHistoricalMETAR()
            return
        }
        guard let bundleURL = model.bundleURL else { return }

        let panel = NSOpenPanel()
        panel.title = "Autoriser la mise à jour du vol"
        panel.message = "Sélectionnez à nouveau \(bundleURL.lastPathComponent) pour autoriser l’écriture de metar.csv."
        panel.prompt = "Autoriser"
        panel.directoryURL = bundleURL.deletingLastPathComponent()
        panel.nameFieldStringValue = bundleURL.lastPathComponent
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let authorizedURL = panel.url else { return }
        model.authorizeBundleForWritingAndUpdateMETAR(authorizedURL)
    }
    #endif

    /// Fichier ouvert par le système ou lien `iabview://` (voir `DeepLink`).
    private func handleOpenURL(_ url: URL) {
        let bundleURL: URL
        // Un lien peut venir d'une page web : il n'accorde pas l'écriture dans le vol.
        var grantsWriteAccess = false

        switch DeepLink(url: url) {
        case nil:
            bundleURL = url
            grantsWriteAccess = true
        case .launch:
            return
        case .openPath(let path):
            bundleURL = URL(fileURLWithPath: path)
        case .openRecent(let name):
            guard let recent = model.recentBundles.first(where: {
                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) else {
                isAutoOpeningLastBundle = false
                model.reportError("« \(name) » ne figure pas dans les derniers vols.")
                return
            }
            bundleURL = recent.url
        case .invalid:
            isAutoOpeningLastBundle = false
            model.reportError("Lien non reconnu : \(url.absoluteString)")
            return
        }

        isAutoOpeningLastBundle = false
        model.openBundle(bundleURL, grantsWriteAccess: grantsWriteAccess)
        preferredCompactColumn = .detail
    }

    private func openBundlePanel() {
        isAutoOpeningLastBundle = false
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Ouvrir un bundle ABView"
        panel.message = "Sélectionnez un dossier ou un paquet .abv contenant merged_data.csv."
        panel.prompt = "Ouvrir"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = []

        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.openBundle(url)
        preferredCompactColumn = .detail
        #else
        isBundleImporterPresented = true
        #endif
    }
}

/// Alertes d'erreur du vol, de l'enregistrement et de la mise à jour METAR. Extraites du `body` de
/// `ContentView`, dont la chaîne de modificateurs devenait trop longue pour le compilateur.
private struct FlightErrorAlerts: ViewModifier {
    let model: FlightViewModel
    let recorder: ScreenRecorder

    func body(content: Content) -> some View {
        content
            .alert(
                "Erreur d’enregistrement",
                isPresented: Binding(
                    get: { recorder.errorMessage != nil },
                    set: { if !$0 { recorder.dismissError() } }
                )
            ) {
                Button("OK") { recorder.dismissError() }
            } message: {
                Text(recorder.errorMessage ?? "")
            }
            .alert(
                "Impossible d’ouvrir le vol",
                isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { if !$0 { model.dismissError() } }
                )
            ) {
                Button("OK") { model.dismissError() }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .alert(
                "Mise à jour METAR",
                isPresented: Binding(
                    get: { model.metarUpdateMessage != nil },
                    set: { if !$0 { model.dismissMETARUpdateMessage() } }
                )
            ) {
                Button("OK") { model.dismissMETARUpdateMessage() }
            } message: {
                Text(model.metarUpdateMessage ?? "")
            }
    }
}

struct FlightSidebar: View {
    let bundleName: String?
    let recentBundles: [RecentBundle]
    let bookmarks: [FlightBookmark]
    /// Fermeture (et non valeur) : `currentBookmarkID` change pendant la lecture, et le lire dans le
    /// `body` de `ContentView` réévaluait toute la vue ; ici seule `BookmarkRowHighlight` l'observe.
    let currentBookmarkID: () -> UUID?
    let onOpen: () -> Void
    let onSelectRecent: (RecentBundle) -> Void
    let onShowFlight: () -> Void
    let onOpenBookmarksFile: () -> Void
    let onReloadBookmarks: () -> Void
    let onRemoveBookmark: (FlightBookmark) -> Void
    let figureReport: () -> [FlightViewModel.FigureReportRow]
    /// Appelé après un changement d'association : les codes sont réécrits dans bookmark.csv.
    let onAssociationsChanged: () -> Void
    let onSelectBookmark: (FlightBookmark) -> Void
    @State private var isReportPresented = false
    @State private var figureTarget: FlightBookmark?
    @State private var isAssociationsManagerPresented = false
    /// Incrémenté après chaque changement d'association pour réévaluer les symboles de la liste.
    @State private var associationsRevision = 0

    #if os(iOS)
    /// Numéro de build (Info.plist) et date de compilation (date de modification de l'exécutable).
    private var buildNumberText: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var text = "Build \(build)"
        if let url = Bundle.main.executableURL,
           let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            text += " — " + date.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }
    #endif

    var body: some View {
        List {
            Section("Vol") {
                if let bundleName {
                    Label(bundleName, systemImage: "airplane")
                }
                Button(action: onOpen) {
                    Label(
                        bundleName == nil ? "Ouvrir un bundle .abv" : "Ouvrir un autre fichier…",
                        systemImage: "folder.badge.plus"
                    )
                }
            }

            if !recentBundles.isEmpty {
                Section("Derniers vols") {
                    ForEach(recentBundles) { recent in
                        Button {
                            onSelectRecent(recent)
                        } label: {
                            HStack {
                                Label(recent.name, systemImage: "clock.arrow.circlepath")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if recent.name == bundleName {
                                    Image(systemName: "checkmark")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Favoris") {
                HStack(spacing: 16) {
                    Button(action: onOpenBookmarksFile) {
                        Label("Éditer bookmark.csv", systemImage: "square.and.pencil")
                    }
                    .disabled(bundleName == nil)
                    Button(action: onReloadBookmarks) {
                        Label("Recharger bookmark.csv", systemImage: "arrow.clockwise")
                    }
                    .disabled(bundleName == nil)
                    Button {
                        isReportPresented = true
                    } label: {
                        Label("Rapport des figures…", systemImage: "list.number")
                    }
                    .disabled(bookmarks.isEmpty)
                }
                .labelStyle(.iconOnly)
                // Plusieurs boutons dans une même ligne de liste : le style plat évite que toute la ligne soit cliquable.
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity)
                if bookmarks.isEmpty {
                    Text("Aucun favori")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(bookmarks) { bookmark in
                        Button {
                            onSelectBookmark(bookmark)
                        } label: {
                            // `.equatable()` : tant que le favori et les associations ne changent pas, la ligne
                            // n'est pas réévaluée (analyse du nom, recherche Aresti, symbole) quand le volet se
                            // réaffiche pendant la lecture ou le défilement.
                            BookmarkRow(bookmark: bookmark, associationsRevision: associationsRevision)
                                .equatable()
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Associer une figure Aresti…", systemImage: "scribble.variable") {
                                figureTarget = bookmark
                            }
                            Button("Gérer les associations…", systemImage: "list.bullet") {
                                isAssociationsManagerPresented = true
                            }
                            Divider()
                            Button("Supprimer le favori", systemImage: "trash", role: .destructive) {
                                onRemoveBookmark(bookmark)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Supprimer", systemImage: "trash", role: .destructive) {
                                onRemoveBookmark(bookmark)
                            }
                        }
                        .listRowBackground(
                            BookmarkRowHighlight(bookmarkID: bookmark.id, currentBookmarkID: currentBookmarkID)
                        )
                    }
                }
            }
        }
        .sheet(isPresented: $isReportPresented) {
            AerobaticFlightReportView(rows: figureReport()) { isReportPresented = false }
        }
        .sheet(item: $figureTarget) { bookmark in
            AerobaticAssociationSheet(name: bookmark.name) {
                figureTarget = nil
                associationsRevision += 1
                onAssociationsChanged()
            }
        }
        .sheet(isPresented: $isAssociationsManagerPresented, onDismiss: {
            associationsRevision += 1
            onAssociationsChanged()
        }) {
            AerobaticAssociationsManager { isAssociationsManagerPresented = false }
        }
        .navigationTitle("ABView")
        #if os(iOS)
        .safeAreaInset(edge: .bottom) {
            Text(buildNumberText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .toolbar {
            if isRunningOnIPhone, bundleName != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onShowFlight) {
                        Label("Retour au vol", systemImage: "airplane")
                    }
                }
            }
        }
        #endif
    }
}

/// Contenu d'une ligne de favori. Le libellé occupe toute la largeur du volet ; l'heure, le code Aresti
/// et le symbole sont sur la ligne du dessous.
private struct BookmarkRow: View, Equatable {
    let bookmark: FlightBookmark
    /// Incrémenté après chaque changement d'association pour réévaluer le symbole.
    let associationsRevision: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bookmark.id == rhs.bookmark.id
            && lhs.bookmark.name == rhs.bookmark.name
            && lhs.bookmark.displayTime == rhs.bookmark.displayTime
            && lhs.associationsRevision == rhs.associationsRevision
    }

    /// Figure déduite du nom, mémorisée : l'analyse (associations, expression régulière, alias) n'est refaite
    /// ni quand une ligne réapparaît au défilement ni à chaque réévaluation, seulement si les associations changent.
    private static var figureCache: [String: AerobaticFigure?] = [:]
    private static var figureCacheVersion = -1

    private static func figure(for name: String) -> AerobaticFigure? {
        if figureCacheVersion != AerobaticFigureLibrary.version {
            figureCache.removeAll()
            figureCacheVersion = AerobaticFigureLibrary.version
        }
        if let cached = figureCache[name] { return cached }
        let figure = AerobaticFigure(bookmarkName: name)
        figureCache[name] = .some(figure)
        return figure
    }

    var body: some View {
        let figure = Self.figure(for: bookmark.name)
        VStack(alignment: .leading, spacing: 2) {
            // Libellé long : passe à la ligne plutôt que d'être tronqué.
            Text(bookmark.name)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .bottom, spacing: 6) {
                Text(bookmark.displayTime)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if let code = figure?.catalogCode {
                    Text(code)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let figure {
                    AerobaticFigureSymbol(figure: figure, color: .primary)
                        .frame(width: 30, height: 30)
                        // Rasterisé une fois : le défilement ne redessine pas le tracé à chaque image.
                        .drawingGroup()
                }
            }
        }
    }
}

/// Fond d'une ligne de favori : seule vue à observer le favori courant, pour que la liste
/// (symboles Aresti compris) ne soit pas reconstruite à chaque changement de favori.
private struct BookmarkRowHighlight: View {
    let bookmarkID: UUID
    let currentBookmarkID: () -> UUID?

    var body: some View {
        if bookmarkID == currentBookmarkID() {
            Color.accentColor.opacity(0.3)
        } else {
            Color.clear
        }
    }
}

/// Dispositions de l'espace de travail : 1 = standard, 2 = chase cam plein cadre avec incrustations,
/// 3 = vidéo de droite (360° ou non) plein cadre, chase cam en incrustation à sa place,
/// 4 = comme le 2 avec la chase cam du visualiseur .fgpx de RaceBoxStudio.
enum WorkspaceLayout: String, CaseIterable, Identifiable {
    case standard
    case chaseCam
    case videoMain
    case raceBoxChase
    case hud

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Layout 1 — Standard"
        case .chaseCam: "Layout 2 — Chase cam"
        case .videoMain: "Layout 3 — Vidéo plein cadre"
        case .raceBoxChase: "Layout 4 — Vue cinéma"
        case .hud: "Layout 5 — HUD"
        }
    }
}

/// Derniers vols proposés sur l'écran d'accueil (« Aucun vol ouvert »).
private struct RecentBundlesList: View {
    let bundles: [RecentBundle]
    let onSelect: (RecentBundle) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Derniers vols")
                .font(.headline)
                .foregroundStyle(.secondary)
            ForEach(bundles) { recent in
                Button {
                    onSelect(recent)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(recent.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(recent.url.deletingLastPathComponent().path(percentEncoded: false))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .help(recent.url.path(percentEncoded: false))
            }
        }
        .frame(maxWidth: 420)
    }
}

struct FlightWorkspace: View {
    let model: FlightViewModel
    let isRecording: Bool
    let onOpen: () -> Void
    let onSelectRecent: (RecentBundle) -> Void
    /// Nom du vol qui va s'ouvrir automatiquement à l'issue de la tempo, nil sinon.
    let autoOpenBundleName: String?
    let onCancelAutoOpen: () -> Void
    let onToggleRecording: () -> Void
    let onAddBookmark: () -> Void
    let onDetachFront: () -> Void
    let onDetachBack: () -> Void
    let onDetachAircraft: () -> Void
    let onDetachFlightPath: () -> Void
    let onOpenChaseCam3D: () -> Void
    var layout: WorkspaceLayout = .standard
    @AppStorage(AerobaticOverlay.cornerKey) private var arestiCorner = AerobaticOverlay.Corner.topTrailing
    @AppStorage(AerobaticOverlay.sizeKey) private var arestiSize = AerobaticOverlay.Size.medium
    @State private var fullScreenVideo: FlightVideoSelection?
    @State private var fullScreenInstrument: FlightInstrumentSelection?
    // Layout 4 : facteur de taille de chacune des 4 incrustations, réglé par leurs poignées et conservé.
    @AppStorage("cinemaInsetScaleFront") private var cinemaFrontScale = 1.0
    @AppStorage("cinemaInsetScaleBack") private var cinemaBackScale = 1.0
    @AppStorage("cinemaInsetScalePath") private var cinemaPathScale = 1.0
    @AppStorage("cinemaInsetScaleMap") private var cinemaMapScale = 1.0
    // Layout 2 (4 incrustations) et layout 3 (vidéo avant et chase cam) : même principe, réglages séparés.
    /// Orientation et champ de vision de la vue 360° du layout 5 (le HUD s'y conforme).
    @State private var hudCamera = Video360CameraState()
    /// Vidéo avant des layouts 1 à 4 : HUD superposé (comme au layout 5) au lieu des instruments incrustés.
    @AppStorage("frontVideoShowsHUD") private var frontVideoShowsHUD = true
    /// Projection de la vue 360° : réglage général de la barre d'outils (icône globe), auquel le HUD se conforme.
    @AppStorage(Video360Projection.storageKey) private var hudProjection = Video360Projection.fisheye
    /// Horizons artificiels réduits (seule la poignée reste visible).
    @AppStorage("horizonsCollapsed") private var horizonsCollapsed = false
    @AppStorage("chaseInsetScaleFront") private var chaseFrontScale = 1.0
    @AppStorage("chaseInsetScaleBack") private var chaseBackScale = 1.0
    @AppStorage("chaseInsetScalePath") private var chasePathScale = 1.0
    @AppStorage("chaseInsetScaleMap") private var chaseMapScale = 1.0
    @AppStorage("videoMainInsetScaleFront") private var videoMainFrontScale = 1.0
    @AppStorage("videoMainInsetScaleChase") private var videoMainChaseScale = 1.0

    var body: some View {
        if model.isLoading {
            VStack(spacing: 14) {
                ProgressView(value: model.loadingProgress) {
                    Text(model.loadingMessage ?? String(localized: "Chargement du vol…"))
                } currentValueLabel: {
                    Text(model.loadingProgress, format: .percent.precision(.fractionLength(0)))
                }
                .progressViewStyle(.linear)
                .frame(maxWidth: 320)

                Button("Annuler", role: .cancel) {
                    model.cancelLoading()
                }
                .buttonStyle(.bordered)
            }
            .padding()
        } else if model.samples.isEmpty {
            ContentUnavailableView {
                Label("Aucun vol ouvert", systemImage: "airplane.circle")
            } description: {
                Text("Sélectionnez un dossier .abv contenant merged_data.csv et les vidéos.")
            } actions: {
                Button("Ouvrir un vol", action: onOpen)
                    .buttonStyle(.borderedProminent)
                if !model.recentBundles.isEmpty {
                    RecentBundlesList(bundles: model.recentBundles, onSelect: onSelectRecent)
                        .padding(.top, 12)
                }
                if let autoOpenBundleName {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Ouverture de « \(autoOpenBundleName) »…")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Annuler", action: onCancelAutoOpen)
                            .buttonStyle(.borderless)
                    }
                    .font(.callout)
                    .frame(maxWidth: 420)
                    .padding(.top, 4)
                }
            }
        } else {
            GeometryReader { proxy in
                #if os(iOS)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    if layout != .standard {
                        phoneLayoutWorkspace(in: proxy.size)
                    } else if proxy.size.height > proxy.size.width {
                        IPhonePortraitFlightView(
                            model: model,
                            onAddBookmark: onAddBookmark,
                            onOpenFullScreen: { fullScreenVideo = $0 }
                        )
                    } else {
                        IPhoneLandscapeFlightView(
                            model: model,
                            onAddBookmark: onAddBookmark,
                            onOpenFullScreen: { fullScreenVideo = $0 }
                        )
                    }
                } else {
                    regularWorkspace(in: proxy.size)
                }
                #else
                regularWorkspace(in: proxy.size)
                #endif
            }
            #if os(iOS)
            .toolbar {
                if !isRunningOnIPhone {
                    ToolbarItem(placement: .navigation) {
                        playbackControls
                    }
                }
            }
            .fullScreenCover(item: $fullScreenVideo) { selection in
                FullScreenFlightVideo(
                    model: model,
                    selection: selection,
                    onDismiss: { fullScreenVideo = nil }
                )
            }
            .fullScreenCover(item: $fullScreenInstrument) { selection in
                FullScreenFlightInstrument(model: model, onDismiss: { fullScreenInstrument = nil }) {
                    instrumentContent(for: selection)
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private func instrumentContent(for selection: FlightInstrumentSelection) -> some View {
        switch selection {
        case .aircraft:
            aircraftView(sample: model.renderingSample)
        case .flightPath:
            FlightPath3DView(model: model)
        case .map:
            FlightMapView(
                coordinates: model.routeCoordinates,
                sample: model.currentSample,
                metar: model.currentMETAR,
                routeProgress: model.routeProgress
            )
        }
    }

    /// Contenu principal de l'espace de travail selon le layout (hors bille de dérapage et bandeaux du bas).
    @ViewBuilder
    private func layoutContent(in size: CGSize) -> some View {
    switch layout {
    case .standard:
        ObservationScope { videoRow }
            .frame(height: max(320, size.height * 0.48))

        instrumentRow
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
    case .chaseCam:
        chaseCamLayout(videoIsMain: false)
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
    case .raceBoxChase:
        chaseCamLayout(videoIsMain: false, usesRaceBoxChase: true)
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
    case .videoMain:
        chaseCamLayout(videoIsMain: true)
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
    case .hud:
        hudLayout
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
    }
    }

    #if os(iOS)
    /// iPhone, layouts 2 à 5 : le layout occupe l'écran (portrait ou paysage), sous une barre de transport compacte.
    private func phoneLayoutWorkspace(in size: CGSize) -> some View {
        VStack(spacing: 4) {
            layoutContent(in: size)
                .frame(maxHeight: .infinity)
                .layoutPriority(1)
                .clipped()
                .overlay(alignment: .bottom) {
                    if layout == .hud {
                        ObservationScope { SlipBallView(reading: model.currentSlip, overVideo: true) }
                            .scaleEffect(0.5, anchor: .bottom)
                            .padding(.bottom, 4)
                            .allowsHitTesting(false)
                    }
                }
            ObservationScope { IPhoneTransportBar(model: model, onAddBookmark: onAddBookmark) }
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
        }
    }

    #endif

    private func regularWorkspace(in size: CGSize) -> some View {
        // Ce corps ne lit aucune valeur du modèle qui change pendant la lecture : chaque bloc
        // est enveloppé dans un `ObservationScope` pour que seul le bloc concerné soit
        // réévalué à chaque tick de `currentIndex`, et non tout l'espace de travail.
        VStack(spacing: 6) {
            VStack(spacing: 6) {
            layoutContent(in: size)
            }
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
            // Bille de dérapage, en bas au centre de la zone principale (le layout 1 la place sous la vue STL, les 2, 3 et 4 n'en ont pas, le 5 la réduit).
            .overlay(alignment: .bottom) {
                if layout == .hud {
                    ObservationScope { SlipBallView(reading: model.currentSlip, overVideo: true) }
                        .scaleEffect(0.65, anchor: .bottom)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                }
            }

            ObservationScope {
                CompactTelemetryStrips(
                    samples: model.chartSamples,
                    currentTime: model.slowTime,
                    duration: model.duration,
                    isZoomed: model.isTimelineZoomed,
                    mountingPitch: model.mountingPitch,
                    maximumAltitude: model.maximumAltitude,
                    bookmarks: model.bookmarks,
                    videoFrameRate: model.frontVideoFrameRate
                )
            }
            .frame(height: 54)

            ObservationScope {
                ZStack(alignment: .leading) {
                    BookmarkTimelineSlider(
                        value: Binding(
                            get: { model.slowTime },
                            set: model.seek
                        ),
                        duration: model.duration,
                        bookmarks: model.bookmarks,
                        videoFrameRate: model.frontVideoFrameRate
                    )

                    Text(model.slowTime.clockString)
                        .font(.caption.monospacedDigit())
                        .frame(width: 48, alignment: .trailing)
                }
            }

            #if os(macOS)
            ObservationScope { playbackControls }
            #endif
        }
        .padding(6)
    }

    /// Layout 2 : chase cam plein cadre, vidéos en haut, trajectoire et carte en bas, un horizon sur chaque côté.
    /// Layout 3 (`videoIsMain`) : la vidéo de droite prend le plein cadre et la chase cam l'incrustation du haut à droite.
    private func chaseCamLayout(videoIsMain: Bool, usesRaceBoxChase: Bool = false) -> some View {
        GeometryReader { proxy in
            let insetWidth = max(160, proxy.size.width * 0.26)
            let insetHeight = max(120, proxy.size.height * 0.30)
            // Les vidéos sont plus grandes que la trajectoire et la carte.
            // Layout 3 : les incrustations du haut ont la même taille que celles du bas.
            let videoWidth = videoIsMain ? insetWidth : max(200, proxy.size.width * 0.33)
            let videoHeight = videoIsMain ? insetHeight : max(150, proxy.size.height * 0.38)
            let horizonSize = max(60, min(proxy.size.height * 0.22, 170))
            let cinema = usesRaceBoxChase
            // Facteur de taille de chaque incrustation, propre à son layout.
            let frontScale = videoIsMain ? $videoMainFrontScale : cinema ? $cinemaFrontScale : $chaseFrontScale
            let backScale = cinema ? $cinemaBackScale : $chaseBackScale
            let pathScale = videoIsMain ? $videoMainChaseScale : cinema ? $cinemaPathScale : $chasePathScale
            let mapScale = cinema ? $cinemaMapScale : $chaseMapScale
            let frontWidth = videoWidth * frontScale.wrappedValue
            let frontHeight = videoHeight * frontScale.wrappedValue
            let backWidth = videoWidth * backScale.wrappedValue
            let backHeight = videoHeight * backScale.wrappedValue
            // Layout 4 : trajectoire réduite pour laisser respirer la chase cam.
            let pathWidth = insetWidth * (cinema ? 0.65 : 1) * pathScale.wrappedValue
            let pathHeight = insetHeight * (cinema ? 0.65 : 1) * pathScale.wrappedValue
            let mapWidth = insetWidth * mapScale.wrappedValue
            let mapHeight = insetHeight * mapScale.wrappedValue
            ZStack {
                if videoIsMain {
                    ObservationScope { backVideoPane(isCompact: false, directionPadInset: 50) }
                        .clipped()
                } else if usesRaceBoxChase {
                    RaceBoxChaseCam3DView(model: model, menuTrailingInset: backWidth + 6)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay { ObservationScope { loadFactorFrame(cornerRadius: 0) } }
                } else {
                    ChaseCamPane(model: model, onOpen: onOpenChaseCam3D, menuTrailingInset: backWidth + 6)
                        .overlay { ObservationScope { loadFactorFrame(cornerRadius: 0) } }
                }

                ObservationScope { frontVideoPane(isCompact: true) }
                    .frame(width: frontWidth, height: frontHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .modifier(InsetResizeHandle(
                        isEnabled: true, scale: frontScale, width: frontWidth, height: frontHeight,
                        corner: .bottomTrailing, available: proxy.size))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(6)

                if videoIsMain {
                    // Layout 3 : ni trajectoire ni carte, la chase cam occupe le coin bas gauche.
                    ChaseCamPane(model: model, onOpen: onOpenChaseCam3D)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .frame(width: pathWidth, height: pathHeight)
                        .modifier(InsetResizeHandle(
                            isEnabled: true, scale: pathScale, width: pathWidth, height: pathHeight,
                            corner: .topTrailing, available: proxy.size))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(6)
                } else {
                    ObservationScope { backVideoPane(isCompact: true) }
                        .frame(width: backWidth, height: backHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .modifier(InsetResizeHandle(
                            isEnabled: true, scale: backScale, width: backWidth, height: backHeight,
                            corner: .bottomLeading, available: proxy.size))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(6)

                    // Allégé sur iPad uniquement (l'encart y est trop chargé par les jauges).
                    #if os(macOS)
                    let compactFlightPath = false
                    #else
                    let compactFlightPath = true
                    #endif
                    flightPathPane(isCompact: compactFlightPath, initialZoom: 1.3, showsOnlyLoadFactor: usesRaceBoxChase)
                        .frame(width: pathWidth, height: pathHeight)
                        .modifier(InsetResizeHandle(
                            isEnabled: true, scale: pathScale, width: pathWidth, height: pathHeight,
                            corner: .topTrailing, available: proxy.size))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(6)

                    ObservationScope {
                        FlightMapView(
                            coordinates: model.routeCoordinates,
                            sample: model.slowSample,
                            metar: model.slowMETAR,
                            routeProgress: model.slowRouteProgress,
                            showsMETAR: false
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .frame(width: mapWidth, height: mapHeight)
                    .modifier(InsetResizeHandle(
                        isEnabled: true, scale: mapScale, width: mapWidth, height: mapHeight,
                        corner: .topLeading, available: proxy.size))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(6)
                }

                // Favoris / titres en haut au centre, schéma Aresti en bas au centre.
                // Layout 3 : la vidéo plein cadre affiche déjà ses propres favoris.
                if !videoIsMain {
                    ObservationScope {
                        BookmarkBanner(
                            previousBookmark: model.previousBookmarkName,
                            upcomingBookmark: model.upcomingBookmarkName
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(6)
                    .allowsHitTesting(false)
                }

                ObservationScope { arestiBadge(alignment: .bottom, bottomInset: 56) }

                // Pastilles GS (km/h), altitude (ft) et, aux layouts 2 et 3 (pas la vue cinéma), cap (°), sans libellé, en bas au centre.
                ObservationScope { speedAltitudePills(showsHeading: !usesRaceBoxChase) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.horizontal, 6)
                    // Au-dessus du cadre de charge (7 pt) pour ne pas le toucher.
                    .padding(.bottom, 16)
                    .allowsHitTesting(false)

                // Layouts 3 et 4 : pas d'horizons artificiels.
                if !videoIsMain && !usesRaceBoxChase {
                    HStack(spacing: 4) {
                        if !horizonsCollapsed {
                            ObservationScope { horizon(.wings, size: horizonSize) }
                                .allowsHitTesting(false)
                        }
                        horizonsHandle(systemImage: horizonsCollapsed ? "chevron.right" : "chevron.left")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(6)

                    HStack(spacing: 4) {
                        horizonsHandle(systemImage: horizonsCollapsed ? "chevron.left" : "chevron.right")
                        if !horizonsCollapsed {
                            ObservationScope { horizon(.triangle, size: horizonSize) }
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(6)
                }
            }
        }
    }

    /// Poignée qui cache ou rétablit d'un coup les horizons artificiels (pas de taille intermédiaire).
    private func horizonsHandle(systemImage: String) -> some View {
        Button {
            horizonsCollapsed.toggle()
        } label: {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 56)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(horizonsCollapsed ? "Afficher les horizons artificiels" : "Masquer les horizons artificiels")
        .accessibilityLabel(horizonsCollapsed ? "Afficher les horizons artificiels" : "Masquer les horizons artificiels")
    }

    private func horizon(_ marker: ArtificialHorizonMarker, size: CGFloat) -> some View {
        let sample = model.currentSample
        let attitude = marker == .wings
            ? sample?.attitude(mountingPitch: model.mountingPitch, isInverted: model.isCameraInverted)
            : sample?.wingtipAttitude(mountingPitch: model.mountingPitch, isInverted: model.isCameraInverted)
        return ArtificialHorizonView(
            pitch: attitude?.pitch ?? 0,
            roll: attitude?.roll ?? 0,
            marker: marker,
            displaySize: size
        )
        .aspectRatio(1, contentMode: .fit)
        .frame(width: size, height: size)
    }

    private var videoRow: some View {
        HStack(spacing: 6) {
            frontVideoPane
            backVideoPane
        }
    }

    private var frontVideoPane: some View { frontVideoPane(isCompact: false) }

    /// `isCompact` : incrustation du layout 2, sans favoris ni schéma Aresti (affichés par le layout lui-même).
    private func frontVideoPane(isCompact: Bool) -> some View {
            ZStack(alignment: .topTrailing) {
                VideoPane(
                    title: model.isVideo360Enabled ? "Vidéo 360° avant" : "Caméra avant",
                    player: model.isVideo360Enabled ? model.player360 : model.displayedFrontPlayer,
                    timestamp: nil,
                    elapsedTime: model.currentTime,
                    previousBookmark: isCompact ? nil : model.previousBookmarkName,
                    upcomingBookmark: isCompact ? nil : model.upcomingBookmarkName,
                    flightSample: model.currentSample,
                    showsFlightData: !frontVideoShowsHUD,
                    timestampAlignment: .topTrailing,
                    mountingPitch: model.mountingPitch,
                    isCameraInverted: model.isCameraInverted,
                    overlayStyle: isRunningOnIPhone ? .headingOnly : .standard,
                    isVideo360: model.isVideo360Enabled,
                    video360Offset: model.video360DynamicOffset,
                    video360YawPreset: model.video360FrontPreset,
                    isCompact: isCompact,
                    showsEngineRPM: !frontVideoShowsHUD && !isCompact && layout == .standard,
                    engineRPM: model.currentEngineRPM,
                    onVideo360CameraChange: { hudCamera = $0 }
                )
                .id(model.isVideo360Enabled)
                if frontVideoShowsHUD {
                    // Même HUD qu'au layout 5, conforme à la vue 360° affichée.
                    FlightHUDView(
                        sample: model.currentSample,
                        mountingPitch: model.mountingPitch,
                        isCameraInverted: model.isCameraInverted,
                        yawOffset: model.currentHUDYawOffset,
                        signedLoadFactor: model.currentSignedLoadFactor,
                        camera: model.isVideo360Enabled ? hudCamera : Video360CameraState(),
                        projection: model.isVideo360Enabled ? hudProjection : .standard,
                        offset: model.hudOffset,
                        engineRPM: model.currentEngineRPM,
                        fusedVelocity: model.currentFusedVelocity
                    )
                    .allowsHitTesting(false)
                }
                if !isCompact {
                    arestiBadge(alignment: arestiCorner.alignment)
                }
                if model.isVideo360Enabled {
                    // Remonté au-dessus des instruments incrustés (cadran 86 pt de haut).
                    if isCompact {
                        // Layout 2 : juste au-dessus du cadran, dont la taille suit la largeur de la vidéo.
                        GeometryReader { proxy in
                            let scale = FlightVideoDataOverlay.fitScale(forWidth: proxy.size.width)
                            Video360DirectionPad(showsDirections: false) { model.applyVideo360Preset($0, onBackPane: false) }
                                .padding(.bottom, 94 * scale + 6)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        }
                    } else {
                        Video360DirectionPad { model.applyVideo360Preset($0, onBackPane: false) }
                            .padding(.bottom, 110)
                            .padding(.trailing, 10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                }
            }
            #if !os(macOS)
            .contentShape(Rectangle())
            .onTapGesture {
                fullScreenVideo = .front
            }
            #endif
    }

    /// Layout 5 : vidéo avant plein cadre (360° rectiligne verrouillée si disponible) et HUD conforme par-dessus.
    private var hudLayout: some View {
        ZStack {
            ObservationScope {
                VideoPane(
                    title: model.isVideo360Enabled ? "Vidéo 360° avant" : "Caméra avant",
                    player: model.isVideo360Enabled ? model.player360 : model.displayedFrontPlayer,
                    timestamp: model.currentSample?.timestamp,
                    elapsedTime: model.currentTime,
                    previousBookmark: model.previousBookmarkName,
                    upcomingBookmark: model.upcomingBookmarkName,
                    flightSample: model.currentSample,
                    showsFlightData: false,
                    timestampAlignment: .bottomTrailing,
                    mountingPitch: model.mountingPitch,
                    isCameraInverted: model.isCameraInverted,
                    isVideo360: model.isVideo360Enabled,
                    video360YawPreset: nil,
                    isVideo360Locked: model.hudCameraLock != nil,
                    fieldOfViewAlignment: .topLeading,
                    // Vue verrouillée dans l'ABV, sinon de face ; reprise à l'ouverture d'un ABV et au recentrage.
                    video360CameraRestore: Video360CameraRestore(
                        state: model.hudCameraLock ?? Video360CameraState(), revision: model.hudCameraRevision
                    ),
                    onVideo360CameraChange: { hudCamera = $0 }
                )
                .id(model.isVideo360Enabled)
            }

            if frontVideoShowsHUD {
                ObservationScope {
                    FlightHUDView(
                        sample: model.currentSample,
                        mountingPitch: model.mountingPitch,
                        isCameraInverted: model.isCameraInverted,
                        yawOffset: model.currentHUDYawOffset,
                        signedLoadFactor: model.currentSignedLoadFactor,
                        camera: model.isVideo360Enabled ? hudCamera : Video360CameraState(),
                        projection: model.isVideo360Enabled ? hudProjection : .standard,
                        offset: model.hudOffset,
                        engineRPM: model.currentEngineRPM,
                        fusedVelocity: model.currentFusedVelocity
                    )
                }
            }

            ObservationScope { arestiBadge(alignment: arestiCorner.alignment) }
        }
        .overlay { ObservationScope { loadFactorFrame(cornerRadius: 0) } }
        .overlay(alignment: .topTrailing) { ObservationScope { hudCameraMenu } }
        .overlay(alignment: .bottomLeading) {
            if frontVideoShowsHUD {
                ObservationScope {
                    HUDOffsetPad(offset: model.hudOffset, onNudge: { right, up in model.nudgeHUDOffset(right: right, up: up) }, onDrift: { model.setHUDDriftGain($0) })
                        .padding(10)
                }
            }
        }
        .padding(6)
    }

    /// Options de la vue 360° du layout 5 : verrouillage de la position (enregistrée dans l'ABV) et recentrage.
    @ViewBuilder
    private var hudCameraMenu: some View {
        if model.isVideo360Enabled {
            Menu {
                Toggle(
                    "Verrouiller la vue",
                    isOn: Binding(
                        get: { model.hudCameraLock != nil },
                        set: { isLocked in
                            if isLocked { model.lockHUDCamera(hudCamera) } else { model.unlockHUDCamera() }
                        }
                    )
                )
                Button("Recentrer la vue") { model.recenterHUDCamera() }
                    .disabled(model.hudCameraLock != nil)
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.white, .black.opacity(0.55))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(6)
            .accessibilityLabel("Options de la vue 360°")
        }
    }

    /// Cadre coloré selon le facteur de charge, même code couleur que la jauge de la trajectoire 3D.
    @ViewBuilder
    private func loadFactorFrame(cornerRadius: CGFloat) -> some View {
        // Pas de cadre en vol « normal » (entre 0,8 et 1,2 G).
        if !(0.8...1.2).contains(model.currentSignedLoadFactor) {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(
                    LoadFactorColorScale.color(for: model.currentSignedLoadFactor),
                    lineWidth: 7
                )
                .allowsHitTesting(false)
        }
    }

    private func speedAltitudePills(showsHeading: Bool = false) -> some View {
        let sample = model.currentSample
        return HStack(spacing: 10) {
            pill(String(format: "%.0f km/h", sample?.speed ?? 0), color: .green)
            pill(String(format: "%.0f ft", sample?.altitude ?? 0), color: .blue)
            if showsHeading {
                let heading = ((sample?.heading ?? 0).truncatingRemainder(dividingBy: 360) + 360)
                    .truncatingRemainder(dividingBy: 360)
                pill(String(format: "%03.0f°", heading), color: .gray)
            }
            // Même code couleur que le cadre de la vidéo et la jauge de la trajectoire 3D.
            pill(
                String(format: "%.1f G", model.currentSignedLoadFactor),
                color: LoadFactorColorScale.color(for: model.currentSignedLoadFactor)
            )
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.title2.monospacedDigit().bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(color.opacity(0.75), in: Capsule())
    }

    /// `bottomInset` : espace réservé en bas (p. ex. pour les pastilles vitesse / altitude).
    @ViewBuilder
    private func arestiBadge(alignment: Alignment, bottomInset: CGFloat = 0) -> some View {
        if let name = model.recentBookmarkName,
           let figure = AerobaticFigure(bookmarkName: name) {
            AerobaticFigureSymbol(figure: figure)
                .padding(8)
                .overlay(alignment: .bottomTrailing) {
                    if let k = figure.k {
                        Text("K \(k)")
                            .font(.caption2.monospacedDigit().bold())
                            .foregroundStyle(.white)
                            .padding(4)
                    }
                }
                .frame(width: arestiSize.side, height: arestiSize.side)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .padding(8)
                .padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .allowsHitTesting(false)
        }
    }

    private var backVideoPane: some View { backVideoPane(isCompact: false) }

    /// `directionPadInset` : remonte la croix des flèches 360° (layout 3 : évite les pastilles vitesse / altitude).
    private func backVideoPane(isCompact: Bool, directionPadInset: CGFloat = 0) -> some View {
            ZStack(alignment: .topTrailing) {
                VideoPane(
                    title: model.isVideo360Enabled ? "Vidéo 360°" : "Caméra arrière",
                    player: model.isVideo360Enabled ? model.player360 : model.displayedBackPlayer,
                    timestamp: model.currentSample?.timestamp,
                    elapsedTime: model.currentTime,
                    previousBookmark: model.previousBookmarkName,
                    upcomingBookmark: model.upcomingBookmarkName,
                    flightSample: model.currentSample,
                    timestampAlignment: .bottomTrailing,
                    overlayStyle: isRunningOnIPhone ? .headingOnly : .standard,
                    isVideo360: model.isVideo360Enabled,
                    video360InitialYaw: 180,
                    video360Offset: model.video360DynamicOffset,
                    video360YawPreset: model.video360BackPreset
                )
                // Une vue SceneKit par mode : on repart de zéro en basculant.
                .id(model.isVideo360Enabled)
                // Cadre coloré selon le facteur de charge, même code couleur que la jauge de la trajectoire 3D.
                .overlay {
                    // Layout 2 (`isCompact`) : le cadre est sur la chase cam, pas sur cette incrustation.
                    if !isCompact { loadFactorFrame(cornerRadius: 3) }
                }
                // Presets ponctuels, pas des états : la vue pivote vers la direction choisie.
                // Visibles uniquement en mode 360.
                if model.isVideo360Enabled {
                    Video360DirectionPad(showsDirections: !isCompact) { model.applyVideo360Preset($0, onBackPane: true) }
                        .padding(.bottom, 10 + directionPadInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            #if !os(macOS)
            .contentShape(Rectangle())
            .onTapGesture {
                fullScreenVideo = .back
            }
            #endif
    }

    private var instrumentRow: some View {
        GeometryReader { proxy in
            instrumentRowContent(in: proxy.size)
        }
    }

    private func instrumentRowContent(in workspaceSize: CGSize) -> some View {
        HStack(spacing: 6) {
            // Chase cam et vue STL occupent exactement la largeur de la vidéo de gauche (rangée du
            // dessus, deux vidéos égales séparées de 6 pt) : les horizons artificiels qui suivent
            // démarrent ainsi pile au bord gauche de la vidéo de droite. Les deux vues gardent la
            // même largeur l'une que l'autre.
            let leftColumnWidth = max(0, (workspaceSize.width - 6) / 2)
            let paneWidth = max(0, (leftColumnWidth - 6) / 2)
            HStack(spacing: 6) {
                ChaseCamPane(model: model, onOpen: onOpenChaseCam3D)
                    .frame(width: paneWidth)
                    .frame(maxHeight: .infinity)

                aircraftPane
                    .frame(width: paneWidth)
                    .frame(maxHeight: .infinity)
                    // Layout 1 : la bille, réduite, est posée en bas de la vue STL.
                    .overlay(alignment: .bottom) {
                        ObservationScope { SlipBallView(reading: model.currentSlip) }
                            .scaleEffect(0.65, anchor: .bottom)
                            .padding(.bottom, 4)
                            .allowsHitTesting(false)
                    }
                    .clipped()
            }
            .frame(width: leftColumnWidth)

            // The two horizon gauges stack vertically with 8pt between them;
            // sizing from that so their combined height matches the STL pane
            // next to them, instead of a width-driven proportion that could
            // run taller than the row and get clipped.
            let horizonSize = max(60, (workspaceSize.height - 8) / 2)

            HStack(spacing: 4) {
                if !horizonsCollapsed {
                    ObservationScope {
                        TelemetryPanel(
                            sample: model.currentSample,
                            signedLoadFactor: model.currentSignedLoadFactor,
                            mountingPitch: model.mountingPitch,
                            isCameraInverted: model.isCameraInverted,
                            horizonSize: horizonSize
                        )
                    }
                    .frame(width: horizonSize, height: horizonSize * 2 + 8)
                }
                horizonsHandle(systemImage: horizonsCollapsed ? "chevron.right" : "chevron.left")
            }
            .frame(maxHeight: .infinity)

            flightPathPane()
                .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .layoutPriority(1)

            ObservationScope {
                FlightMapView(
                    coordinates: model.routeCoordinates,
                    sample: model.slowSample,
                    metar: model.slowMETAR,
                    routeProgress: model.slowRouteProgress,
                    bottomTrailingAccessory: AnyView(
                        // Lu dans sa propre portée d'observation : le compteur de frames change à chaque tick.
                        ObservationScope {
                            PlaybackDiagnosticsOverlay(
                                currentFrame: model.currentVideoFrame,
                                playbackCorrectionCount: model.playbackCorrectionCount,
                                videoFrameRate: model.frontVideoFrameRate,
                                synchronizationError: model.videoSynchronizationError,
                                satellites: model.currentSample?.satellites,
                                hdop: model.currentSample?.hdop
                            )
                        }
                    )
                )
            }
            .frame(minWidth: 260)
            #if !os(macOS)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                fullScreenInstrument = .map
            }
            #endif
        }
    }

    private var aircraftPane: some View {
        ZStack(alignment: .topTrailing) {
            ObservationScope { aircraftView(sample: model.renderingSample) }
            ObservationScope {
                AircraftReadoutOverlay(
                    sample: model.currentSample,
                    loadFactor: model.currentSignedLoadFactor,
                    minimumLoadFactor: model.minimumLoadFactor,
                    maximumLoadFactor: model.maximumLoadFactor,
                    mountingPitch: model.mountingPitch,
                    isCameraInverted: model.isCameraInverted
                )
            }
            .padding(8)
            // Purement informatif : ne doit pas capter la souris destinée à l'orbite de la SCNView.
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        #if !os(macOS)
        .contentShape(Rectangle())
        .onTapGesture {
            fullScreenInstrument = .aircraft
        }
        #endif
    }

    private func flightPathPane(isCompact: Bool = false, initialZoom: CGFloat = 1, showsOnlyLoadFactor: Bool = false) -> some View {
        ZStack(alignment: .bottom) {
            FlightPath3DView(model: model, isCompact: isCompact, initialZoom: initialZoom, showsOnlyLoadFactor: showsOnlyLoadFactor)
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        #if !os(macOS)
        .contentShape(Rectangle())
        .onTapGesture {
            fullScreenInstrument = .flightPath
        }
        #endif
    }

    private func aircraftView(sample: FlightSample?) -> some View {
        Aircraft3DView(
            quaternionW: sample?.quaternionW ?? 1,
            quaternionX: sample?.quaternionX ?? 0,
            quaternionY: sample?.quaternionY ?? 0,
            quaternionZ: sample?.quaternionZ ?? 0,
            modelURL: model.aircraftModelURL,
            mountingPitch: model.mountingPitch,
            isInverted: model.isCameraInverted,
            showsAxes: model.shows3DAxes,
            showsTrajectoryTrail: model.showsTrajectoryTrail,
            usesAbsoluteHeading: model.usesAbsoluteHeading,
            accelerationX: sample?.accelerationX ?? 0,
            accelerationY: sample?.accelerationY ?? 0,
            accelerationZ: sample?.accelerationZ ?? 0,
            speed: sample?.speed ?? 0,
            samples: model.samples,
            samplesRevision: model.samplesRevision,
            player: model.frontPlayer
        )
    }

    private var playbackControls: some View {
        PlaybackControls(
            isPlaying: model.isPlaying,
            duration: model.duration,
            isRecording: isRecording,
            onPlayPause: model.togglePlayback,
            onJumpBackward: { model.jump(by: -10) },
            onJumpForward: { model.jump(by: 10) },
            onFineJumpBackward: { model.jump(by: -2) },
            onFineJumpForward: { model.jump(by: 2) },
            onToggleRecording: onToggleRecording,
            onAddBookmark: onAddBookmark,
            onPreviousBookmark: model.previousBookmark,
            onNextBookmark: model.nextBookmark,
            onTakeoff: model.goToTakeoff,
            onLevelFlight: model.seekNextLevelFlight
        )
    }
}

/// Évalue son contenu dans son propre corps : les valeurs observées lues par `content`
/// n'invalident que cette vue, et non la vue parente qui la construit.
/// Chase cam 3D intégrée à la seconde ligne de l'espace de travail, avec ses options dans un menu en coin.
/// Switchs « 360 » et « Suivi » de la barre d'outils.
private struct Video360Toggles: View {
    let model: FlightViewModel
    @AppStorage(Video360Projection.storageKey) private var projection = Video360Projection.fisheye
    @AppStorage("frontVideoShowsHUD") private var frontVideoShowsHUD = true

    var body: some View {
        HStack(spacing: 10) {
            labeledSwitch("HUD", isOn: $frontVideoShowsHUD)
                .help("Vidéo avant des layouts 1 à 4 : HUD superposé au lieu des instruments incrustés")

            labeledSwitch(
                "360",
                isOn: Binding(
                    get: { model.isVideo360Enabled },
                    set: { model.setVideo360Enabled($0) }
                )
            )
            .disabled(!model.hasVideo360)
            .help(
                model.hasVideo360
                    ? "Remplacer les caméras par la vidéo 360° (glisser pour orienter, molette pour le champ de vision, double-clic pour réinitialiser)"
                    : "Ce fichier ABV ne contient pas de vidéo 360° (video360.mp4)"
            )

            labeledSwitch(
                "Suivi",
                isOn: Binding(
                    get: { model.isVideo360DynamicEnabled },
                    set: { model.setVideo360DynamicEnabled($0) }
                )
            )
            .disabled(!model.isVideo360Enabled || !model.isVideo360DynamicAllowed)
            .help("Suivi 360° dynamique : les accélérations font varier le tangage et l’inclinaison du regard")

            Menu {
                Picker("Projection 360°", selection: $projection) {
                    ForEach(Video360Projection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Projection 360°", systemImage: "globe")
            }
            .disabled(!model.isVideo360Enabled)
            .help("Mode de projection de la vidéo 360°")
        }
        .padding(.horizontal, 6)
    }

    /// Switch précédé de son libellé : dans une barre d'outils, le style `.switch` masque le titre.
    private func labeledSwitch(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.callout.weight(.semibold))
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
        }
    }
}

/// Poignée de redimensionnement d'une incrustation (layout 4) : placée au coin tourné vers l'intérieur de l'écran,
/// elle agrandit ou réduit l'incrustation en gardant son coin extérieur fixe. Le facteur est borné par la taille disponible.
private struct InsetResizeHandle: ViewModifier {
    let isEnabled: Bool
    @Binding var scale: Double
    let width: CGFloat
    let height: CGFloat
    let corner: Alignment
    let available: CGSize
    @State private var startScale: Double?

    private var signs: (x: CGFloat, y: CGFloat) {
        (corner.horizontal == .trailing ? 1 : -1, corner.vertical == .bottom ? 1 : -1)
    }

    func body(content: Content) -> some View {
        content.overlay(alignment: corner) {
            if isEnabled {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(.black.opacity(0.5), in: Circle())
                    .rotationEffect(.degrees(signs.x * signs.y > 0 ? 0 : 90))
                    .contentShape(Circle())
                    .padding(3)
                    .gesture(
                        // Coordonnées globales : la poignée bouge avec l'incrustation, pas le geste.
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startScale ?? scale
                                startScale = start
                                let growth = signs.x * value.translation.width + signs.y * value.translation.height
                                let baseSize = (width + height) / CGFloat(max(scale, 0.01))
                                let limit = min(2.5, Double(min(available.width * 0.6 / (width / CGFloat(scale)),
                                                                available.height * 0.6 / (height / CGFloat(scale)))))
                                scale = min(max(start + Double(growth / baseSize), 0.4), max(0.4, limit))
                            }
                            .onEnded { _ in startScale = nil }
                    )
                    .accessibilityLabel("Redimensionner l'incrustation")
            }
        }
    }
}

private struct ChaseCamPane: View {
    let model: FlightViewModel
    let onOpen: () -> Void
    /// Décalage du menu depuis le bord droit (layout 2 : évite l'incrustation vidéo de droite).
    var menuTrailingInset: CGFloat = 0
    /// Cadrage et options conservés d'un lancement à l'autre.
    @AppStorage("chaseCamInsetOptions") private var options = ChaseCam3DOptions()

    var body: some View {
        ChaseCam3DView(
            model: model, isInset: true, insetOptions: options,
            loadsDetailTiles: true, isInteractive: true
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
        // Données issues d'un .fgpx : GPS Smoothing désactivé par défaut (modifiable ensuite).
        .onChange(of: model.hasFGPXAttitude) { _, hasFGPX in
            options.smoothsGPS = !hasFGPX
        }
        // Pas de calque par-dessus la vue SceneKit : elle doit recevoir la souris (orbite, zoom).
        // Les options et l'ouverture de la fenêtre passent par un petit menu en coin.
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
            // Cadenas : conserve l'angle de caméra choisi au glisser après le relâchement de la souris.
            Button {
                options.locksOrbit.toggle()
            } label: {
                Image(systemName: options.locksOrbit ? "lock.circle.fill" : "lock.open.fill")
                    .font(.title3)
                    .foregroundStyle(.white, .black.opacity(0.55))
            }
            .buttonStyle(.plain)
            .help("Verrouiller l'angle de la caméra après un glisser à la souris")
            .accessibilityLabel("Verrouiller l'angle de la chase cam")
            Menu {
                ForEach(ChaseCam3DPreset.allCases) { preset in
                    Button {
                        options.preset = preset
                    } label: {
                        if options.preset == preset {
                            Label(preset.rawValue, systemImage: "checkmark")
                        } else {
                            Text(preset.rawValue)
                        }
                    }
                }
                Divider()
                Toggle("Trajectoire complète", isOn: $options.showsFullPath)
                Toggle("Vue satellite", isOn: $options.showsSatellite)
                Toggle("Ligne de projection", isOn: $options.showsDropLine)
                Toggle("GPS Smoothing", isOn: $options.smoothsGPS)
                Divider()
                Button("Ouvrir la fenêtre Cam 3D", action: onOpen)
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.white, .black.opacity(0.55))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Options de la chase cam")
            }
            .padding(6)
            .padding(.trailing, menuTrailingInset)
        }
        .accessibilityLabel("Chase cam 3D")
    }
}

private struct ObservationScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

private struct PlaybackDiagnosticsOverlay: View {
    let currentFrame: Int
    let playbackCorrectionCount: Int
    let videoFrameRate: Double
    let synchronizationError: TimeInterval
    var satellites: Int? = nil
    var hdop: Double? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text("Frame : \(currentFrame)")
            if let satellites {
                Text("Satellites : \(satellites)")
            }
            if let hdop {
                Text("HDOP : \(hdop, format: .number.precision(.fractionLength(1)))")
            }
            Text("Corrections : \(playbackCorrectionCount)")
            Text("FPS : \(videoFrameRate, format: .number.precision(.fractionLength(2)))")
            Text("Dérive : \(synchronizationError * 1_000, format: .number.precision(.fractionLength(0))) ms")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.black.opacity(0.7))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.white.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
        .allowsHitTesting(false)
    }
}

enum FlightVideoSelection: String, Identifiable {
    case front
    case back

    var id: String { rawValue }
}

private struct FullScreenFlightVideo: View {
    let model: FlightViewModel
    let selection: FlightVideoSelection
    let onDismiss: () -> Void

    private var isFrontVideo: Bool {
        selection == .front
    }

    private var shows360: Bool {
        model.isVideo360Enabled
    }

    private var title: LocalizedStringKey {
        switch (isFrontVideo, shows360) {
        case (true, true): "Vidéo 360° avant"
        case (true, false): "Caméra avant"
        case (false, true): "Vidéo 360°"
        case (false, false): "Caméra arrière"
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .ignoresSafeArea()

            VideoPane(
                title: title,
                player: shows360 ? model.player360 : (isFrontVideo ? model.displayedFrontPlayer : model.displayedBackPlayer),
                timestamp: isFrontVideo ? nil : model.currentSample?.timestamp,
                elapsedTime: model.currentTime,
                previousBookmark: model.previousBookmarkName,
                upcomingBookmark: model.upcomingBookmarkName,
                flightSample: model.currentSample,
                showsFlightData: isFrontVideo,
                timestampAlignment: isFrontVideo ? .topTrailing : .topLeading,
                mountingPitch: model.mountingPitch,
                isCameraInverted: model.isCameraInverted,
                overlayStyle: isRunningOnIPhone ? .headingOnly : .standard,
                isVideo360: shows360,
                video360InitialYaw: isFrontVideo ? 0 : 180,
                video360Offset: model.video360DynamicOffset
            )
            .ignoresSafeArea()

            Button(action: onDismiss) {
                Label("Fermer le plein écran", systemImage: "xmark.circle.fill")
                    .font(.title)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .padding(20)

            FullScreenPlaybackScrubber(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onDismiss)
        #if os(iOS)
        .task {
            guard isRunningOnIPhone else { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(100))
            AppOrientationController.request(.landscape)
        }
        .onDisappear {
            guard isRunningOnIPhone else { return }
            AppOrientationController.request(.portrait)
        }
        #endif
    }
}

enum FlightInstrumentSelection: String, Identifiable {
    case aircraft
    case flightPath
    case map

    var id: String { rawValue }
}

private struct FullScreenFlightInstrument<Content: View>: View {
    let model: FlightViewModel
    let onDismiss: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .ignoresSafeArea()

            content
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onDismiss)

            Button(action: onDismiss) {
                Label("Fermer le plein écran", systemImage: "xmark.circle.fill")
                    .font(.title)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .padding(20)

            FullScreenPlaybackScrubber(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        #if os(iOS)
        .task {
            guard isRunningOnIPhone else { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(100))
            AppOrientationController.request(.landscape)
        }
        .onDisappear {
            guard isRunningOnIPhone else { return }
            AppOrientationController.request(.portrait)
        }
        #endif
    }
}

private struct FullScreenPlaybackScrubber: View {
    let model: FlightViewModel

    var body: some View {
        ZStack(alignment: .leading) {
            BookmarkTimelineSlider(
                value: Binding(
                    get: { model.currentTime },
                    set: model.seek
                ),
                duration: model.duration,
                bookmarks: model.bookmarks,
                videoFrameRate: model.frontVideoFrameRate
            )

            Text(model.currentTime.clockString)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 20)
    }
}

private struct AircraftReadoutOverlay: View {
    let sample: FlightSample?
    let loadFactor: Double
    let minimumLoadFactor: Double
    let maximumLoadFactor: Double
    let mountingPitch: Double
    let isCameraInverted: Bool

    private var attitude: Attitude {
        sample?.attitude(mountingPitch: mountingPitch, isInverted: isCameraInverted)
            ?? Attitude(roll: 0, pitch: 0)
    }

    var body: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    readout("GS", value: sample?.speed ?? 0, unit: "km/h", color: .green, prominent: true)
                    readout("Alt", value: sample?.altitude ?? 0, unit: "ft", color: .blue, prominent: true)
                    Text("\(sample?.verticalSpeed ?? 0, format: .number.precision(.fractionLength(0))) ft/min")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text("G: \(loadFactor, format: .number.precision(.fractionLength(1)))")
                        .font(.title2.monospacedDigit().bold())
                        .foregroundStyle(loadFactorColor)
                    Text("Gmin \(minimumLoadFactor, format: .number.precision(.fractionLength(1)))")
                    Text("Gmax \(maximumLoadFactor, format: .number.precision(.fractionLength(1)))")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(8)
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 4) {
                readout("Pitch", value: attitude.pitch, unit: "°", color: .green)
                readout("Bank", value: attitude.roll, unit: "°", color: .blue)
            }
            .padding(.trailing, 8)
            .padding(.bottom, 8)
        }
        .allowsHitTesting(false)
    }

    private func readout(
        _ label: LocalizedStringKey,
        value: Double,
        unit: LocalizedStringKey,
        color: Color,
        prominent: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label)
            Text(value, format: .number.precision(.fractionLength(0)))
            Text(unit)
        }
        .font(prominent ? .title2.monospacedDigit() : .body.monospacedDigit())
        .fontWeight(.bold)
        .foregroundStyle(color)
    }

    private var loadFactorColor: Color {
        if loadFactor < 0.8 { return .blue }
        if loadFactor > 2 { return .red }
        return .green
    }
}

#Preview {
    ContentView()
}
