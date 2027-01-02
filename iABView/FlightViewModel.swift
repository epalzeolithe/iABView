#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AVFoundation
import CoreLocation
import Foundation
import Observation

enum GPSSourceChoice: Sendable {
    case primary
    case secondary
    /// GPS3 (colonnes `gps3_*`, p. ex. le .fgpx de RaceBoxStudio).
    case tertiary
}

/// Origine de l'attitude de l'avion (quaternion) et des accélérations (facteur de charge).
enum AttitudeSourceChoice: Sendable {
    case gyroflow
    /// .fgpx de RaceBoxStudio (colonnes `fgpx_*`).
    case racebox
}

struct RecentBundle: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let name: String
    let url: URL
}

private struct RecentBundleRecord: Codable {
    let path: String
    let name: String
    let bookmarkData: Data?
}

@MainActor
@Observable
final class FlightViewModel {
    private static let bundleBookmarkKey = "ABView.lastBundleBookmark"
    private static let recentBundlesKey = "ABView.recentBundles"

    private(set) var bundleURL: URL?
    private(set) var recentBundles: [RecentBundle] = []
    /// Échantillons tels que lus dans merged_data.csv ; `samples` en dérive en appliquant `gpsOffset`.
    private var rawSamples: [FlightSample] = []
    private(set) var samples: [FlightSample] = []
    /// Incrémenté à chaque remplacement de `samples`, pour invalider les caches des vues 3D.
    private(set) var samplesRevision = 0
    /// Avance du GPS en secondes (mémorisée par ABV dans gps_offset.txt) : positive, le GPS est
    /// affiché plus tôt ; à utiliser quand la trajectoire GPS est en retard sur la vidéo.
    private(set) var gpsOffset = 0.0
    private(set) var isSearchingGPSOffset = false
    /// Résultat de la dernière recherche automatique du décalage GPS.
    private(set) var gpsOffsetSearchMessage: String?
    private(set) var chartSamples: [FlightSample] = []
    private(set) var routeCoordinates: [CLLocationCoordinate2D] = []
    private(set) var bookmarks: [FlightBookmark] = [] {
        didSet { refreshCurrentBookmark() }
    }
    private(set) var metar: [METARReading] = []
    private(set) var currentIndex = 0 {
        didSet {
            syncSlowIndex()
            refreshCurrentBookmark()
        }
    }
    /// Copie de `currentIndex` rafraîchie à 4 Hz au plus pendant la lecture, pour les vues qui n'ont
    /// pas besoin de suivre chaque tick à 15 Hz (carte, METAR, curseur, bandes de télémétrie).
    private(set) var slowIndex = 0
    private let slowIndexInterval: TimeInterval = 0.25
    private(set) var isLoading = false
    private(set) var loadingProgress: Double = 0
    /// Message d'étape pendant l'ouverture (ex. téléchargement iCloud) ; nil = « Chargement du vol… ».
    private(set) var loadingMessage: String?
    private(set) var isUpdatingMETAR = false
    private(set) var hasBundleWriteAuthorization = false
    private(set) var metarUpdateMessage: String?
    private(set) var errorMessage: String?
    private(set) var isPlaying = false
    /// Modèle texturé s'il est dans le bundle, sinon le STL gris d'origine.
    private(set) var aircraftModelURL = Bundle.main.url(forResource: "CAP10", withExtension: "usdz")
        ?? Bundle.main.url(forResource: "CAP10", withExtension: "stl")
    private(set) var mountingPitch = 15.0
    /// Origine de l'attitude 3D et des accélérations ; le calage de montage est propre à chaque source
    /// (celui du RaceBox est déjà déduit de l'attitude : 0° par défaut).
    private(set) var activeAttitudeSource: AttitudeSourceChoice = .gyroflow
    private(set) var hasFGPXAttitude = false
    private var gyroflowMountingPitch = 15.0
    private var raceboxMountingPitch = 0.0
    private(set) var isCameraInverted = false
    private(set) var isTimelineZoomed = false
    private(set) var frontVideoOffset: TimeInterval = 0
    private(set) var backVideoOffset: TimeInterval = 0
    private(set) var frontVideoFrameRate = 30.0
    private(set) var minimumLoadFactor = 0.0
    private(set) var maximumLoadFactor = 0.0
    private(set) var maximumAltitude = 0.0
    private(set) var maximumSpeed = 0.0
    private(set) var shows3DAxes = true
    private(set) var showsTrajectoryTrail = true
    /// Vrai tant que la fenêtre Cam 3D est ouverte : l'incrustation est alors retirée pour économiser du CPU.
    private(set) var isChaseCam3DWindowOpen = false
    /// Option expérimentale : l'avion 3D pivote autour de la verticale pour afficher son cap absolu.
    private(set) var usesAbsoluteHeading = true
    /// Jeu GPS affiché (le GPS2 n'existe que si l'ABV contient des colonnes `gps2_*`).
    private(set) var activeGPSSource: GPSSourceChoice = .primary
    /// Affiche aussi l'autre jeu GPS dans la vue trajectoire 3D.
    private(set) var showsBothGPSTrajectories = false
    /// Vue trajectoire 3D : ne trace que le GPS2 (GPX), sans le GPS principal.
    private(set) var showsOnlySecondaryGPSTrajectory = false
    private(set) var secondaryMaximumAltitude = 0.0
    private(set) var secondaryMaximumSpeed = 0.0
    private(set) var isAudioMuted = false
    /// Régime moteur déduit du son de `front.mp4` (nil tant que l'analyse n'est pas terminée).
    private(set) var engineRPMTrack: EngineRPMTrack?
    private(set) var playbackCorrectionCount = 0
    /// Vrai si le bundle contient un `video360.mp4` lisible et équirectangulaire (rapport 2:1).
    private(set) var hasVideo360 = false
    /// La vidéo 360° remplace les deux caméras (avant et arrière) par deux vues orientables.
    private(set) var isVideo360Enabled = false
    /// Suivi 360° dynamique : les accélérations décalent légèrement le tangage et l'inclinaison
    /// du regard, comme une tête soumise au facteur de charge (chase cam vue de l'intérieur).
    private(set) var isVideo360DynamicEnabled = false
    /// Faux dans les layouts qui imposent une vue 360° fixe (layout 3).
    private(set) var isVideo360DynamicAllowed = true

    let frontPlayer = AVPlayer()
    let backPlayer = AVPlayer()
    /// Lecteur de `video360.mp4`, sur la même timeline que `front.mp4` (même passe ffmpeg).
    /// Il n'est lu que lorsque la vue 360° est active, pour ne pas décoder la 4K inutilement.
    let player360 = AVPlayer()
    private var timeObserver: Any?
    private var securityScopedURL: URL?
    private var isCorrectingVideoDrift = false
    private var isCorrecting360Drift = false
    private var last360DriftSeekTime: TimeInterval = 0
    /// Seeks en cours sur le lecteur avant : tant qu'il y en a, l'observateur de lecture voit encore
    /// l'ancien temps et ne doit pas ramener `currentIndex` en arrière.
    private var pendingSeekCount = 0
    /// Dernière position demandée par `seek(to:)`, valable tant que `pendingSeekCount > 0`.
    private var lastSeekTarget: TimeInterval?
    private var loadTask: Task<FlightBundle, Error>?
    private var loadGeneration = 0
    private var lastDriftSeekTime: TimeInterval = 0
    private let videoDriftSeekThreshold: TimeInterval = 0.15
    private let videoDriftSeekCooldown: TimeInterval = 1.0
    private let video360DriftSeekThreshold: TimeInterval = 0.3
    private let video360DriftSeekCooldown: TimeInterval = 3.0

    init() {
        self.recentBundles = loadRecentBundles()
    }

    var currentSample: FlightSample? {
        guard samples.indices.contains(currentIndex) else { return nil }
        return samples[currentIndex]
    }

    /// À l'arrêt ou après un saut (seek), `slowIndex` suit `currentIndex` immédiatement ; pendant la
    /// lecture il n'avance que tous les `slowIndexInterval` secondes de vol.
    private func syncSlowIndex() {
        guard isPlaying,
              samples.indices.contains(currentIndex),
              samples.indices.contains(slowIndex),
              abs(samples[currentIndex].elapsed - samples[slowIndex].elapsed) < slowIndexInterval
        else {
            slowIndex = currentIndex
            return
        }
    }

    var slowSample: FlightSample? {
        guard samples.indices.contains(slowIndex) else { return nil }
        return samples[slowIndex]
    }

    var slowTime: TimeInterval {
        slowSample?.elapsed ?? 0
    }

    var slowRouteProgress: Double {
        guard samples.count > 1 else { return 0 }
        return Double(slowIndex) / Double(samples.count - 1)
    }

    var slowMETAR: String {
        guard let timestamp = slowSample?.timestamp else { return "" }
        return metar.min(by: {
            abs($0.date.timeIntervalSince(timestamp)) < abs($1.date.timeIntervalSince(timestamp))
        })?.report ?? ""
    }

    var renderingSample: FlightSample? {
        guard !samples.isEmpty else { return nil }
        return samples[sampleIndex(at: min(duration, currentVideoTime))]
    }

    /// Position de la caméra 360° du layout 5, verrouillée et enregistrée dans l'ABV (video360_view.json) ;
    /// nil tant que la vue n'est pas verrouillée.
    private(set) var hudCameraLock: Video360CameraState?
    /// Incrémenté à l'ouverture d'un ABV et au recentrage : la vue 360° du HUD reprend alors la position
    /// verrouillée (ou la vue de face).
    private(set) var hudCameraRevision = 0

    private static let hudCameraFileName = "video360_view.json"

    private func loadHUDCameraLock() {
        hudCameraLock = nil
        if let bundleURL,
           let data = try? Data(contentsOf: bundleURL.appendingPathComponent(Self.hudCameraFileName)),
           let state = try? JSONDecoder().decode(Video360CameraState.self, from: data) {
            hudCameraLock = state
        }
        hudCameraRevision += 1
    }

    /// Verrouille la vue 360° du HUD sur `state` et l'enregistre dans l'ABV.
    func lockHUDCamera(_ state: Video360CameraState) {
        hudCameraLock = state
        guard let bundleURL else { return }
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: bundleURL.appendingPathComponent(Self.hudCameraFileName), options: .atomic)
        } catch {
            errorMessage = "Impossible d’enregistrer la vue 360° : \(error.localizedDescription)"
        }
    }

    func unlockHUDCamera() {
        hudCameraLock = nil
        guard let bundleURL else { return }
        try? FileManager.default.removeItem(at: bundleURL.appendingPathComponent(Self.hudCameraFileName))
    }

    /// Décalage angulaire du centre du HUD par rapport à la vidéo (hud_offset.json dans l'ABV).
    private(set) var hudOffset = HUDOffset()

    private static let hudOffsetFileName = "hud_offset.json"

    private func loadHUDOffset() {
        hudOffset = HUDOffset()
        guard let bundleURL,
              let data = try? Data(contentsOf: bundleURL.appendingPathComponent(Self.hudOffsetFileName)),
              let offset = try? JSONDecoder().decode(HUDOffset.self, from: data) else { return }
        hudOffset = offset
    }

    /// Décale le centre du HUD de `right` degrés vers la droite et `up` degrés vers le haut (0 : recentre).
    func nudgeHUDOffset(right: Double, up: Double) {
        hudOffset = (right == 0 && up == 0)
            ? HUDOffset(drift: hudOffset.drift)
            : HUDOffset(right: hudOffset.right + right, up: hudOffset.up + up, drift: hudOffset.drift)
        saveHUDOffset()
    }

    /// Gain de dérive du FPV (0,5 à 4, pas de 0,05) ; nil remet ×2 (défaut).
    func setHUDDriftGain(_ gain: Double?) {
        hudOffset.drift = gain.map { (max(0.5, min(4, $0)) * 20).rounded() / 20 } ?? HUDOffset.defaultDrift
        saveHUDOffset()
    }

    private func saveHUDOffset() {
        guard let bundleURL else { return }
        let url = bundleURL.appendingPathComponent(Self.hudOffsetFileName)
        if hudOffset == HUDOffset() {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            try JSONEncoder().encode(hudOffset).write(to: url, options: .atomic)
        } catch {
            errorMessage = "Impossible d’enregistrer le décalage du HUD : \(error.localizedDescription)"
        }
    }

    /// Remet la vue 360° du HUD de face.
    func recenterHUDCamera() {
        hudCameraRevision += 1
    }

    @ObservationIgnored
    private var hudYawCache: (revision: Int, mountingPitch: Double, isInverted: Bool, value: Double)?

    /// Décalage entre le cap des gyros et le cap vrai (radians), pour le HUD ; recalculé quand le vol ou le
    /// calage change.
    var hudYawOffset: Double {
        if let cache = hudYawCache, cache.revision == samplesRevision,
           cache.mountingPitch == mountingPitch, cache.isInverted == isCameraInverted {
            return cache.value
        }
        let value = FlightSample.hudYawOffset(
            samples: samples, mountingPitch: mountingPitch, isInverted: isCameraInverted
        )
        hudYawCache = (samplesRevision, mountingPitch, isCameraInverted, value)
        return value
    }

    @ObservationIgnored
    private var hudYawSeriesCache: (revision: Int, mountingPitch: Double, isInverted: Bool, offsets: [Double])?

    /// Décalage cap gyro/vrai à chaque échantillon (dérive des gyros comprise), voir `FlightSample.hudYawOffsets`.
    private var hudYawOffsets: [Double] {
        if let cache = hudYawSeriesCache, cache.revision == samplesRevision,
           cache.mountingPitch == mountingPitch, cache.isInverted == isCameraInverted {
            return cache.offsets
        }
        let offsets = FlightSample.hudYawOffsets(
            samples: samples, mountingPitch: mountingPitch, isInverted: isCameraInverted
        )
        hudYawSeriesCache = (samplesRevision, mountingPitch, isCameraInverted, offsets)
        return offsets
    }

    /// Décalage cap gyro/vrai (radians) à l'instant affiché, pour le HUD.
    var currentHUDYawOffset: Double {
        let offsets = hudYawOffsets
        return offsets.indices.contains(currentIndex) ? offsets[currentIndex] : hudYawOffset
    }

    @ObservationIgnored
    private var fusedVelocityCache: (revision: Int, mountingPitch: Double, isInverted: Bool, velocities: [SIMD3<Double>])?

    /// Vitesse 3D fusionnée GPS + accéléromètre de tout le vol ; recalculée quand le vol ou le calage en cap change.
    private var fusedVelocities: [SIMD3<Double>] {
        if let cache = fusedVelocityCache, cache.revision == samplesRevision,
           cache.mountingPitch == mountingPitch, cache.isInverted == isCameraInverted {
            return cache.velocities
        }
        let velocities = FlightSample.fusedVelocities(samples: samples, yawOffsets: hudYawOffsets)
        fusedVelocityCache = (samplesRevision, mountingPitch, isCameraInverted, velocities)
        return velocities
    }

    /// Vitesse 3D fusionnée (m/s, repère des gyros) à l'instant affiché, pour le FPV 3D du HUD.
    var currentFusedVelocity: SIMD3<Double>? {
        let velocities = fusedVelocities
        return velocities.indices.contains(currentIndex) ? velocities[currentIndex] : nil
    }

    @ObservationIgnored
    private var slipCache: (revision: Int, mountingPitch: Double, isInverted: Bool, series: SlipIndicator.Series)?

    /// Bille de dérapage pour tout le vol ; recalculée quand le vol, la source d'attitude ou le calage change.
    var slipSeries: SlipIndicator.Series {
        if let cache = slipCache, cache.revision == samplesRevision,
           cache.mountingPitch == mountingPitch, cache.isInverted == isCameraInverted {
            return cache.series
        }
        let series = SlipIndicator.series(samples: samples, mountingPitch: mountingPitch, isInverted: isCameraInverted)
        slipCache = (samplesRevision, mountingPitch, isCameraInverted, series)
        return series
    }

    /// Position de la bille à l'instant affiché.
    var currentSlip: SlipIndicator.Reading? {
        let readings = slipSeries.readings
        return readings.indices.contains(currentIndex) ? readings[currentIndex] : nil
    }

    var currentSignedLoadFactor: Double {
        currentSample?.signedLoadFactor(mountingPitch: mountingPitch) ?? 0
    }

    var routeProgress: Double {
        guard samples.count > 1 else { return 0 }
        return Double(currentIndex) / Double(samples.count - 1)
    }

    var displayedFrontPlayer: AVPlayer {
        isCameraInverted ? backPlayer : frontPlayer
    }

    var displayedBackPlayer: AVPlayer {
        isCameraInverted ? frontPlayer : backPlayer
    }

    var currentVideoFrame: Int {
        max(0, Int(currentVideoTime * frontVideoFrameRate))
    }

    private var currentVideoTime: TimeInterval {
        // Tant qu'un seek est en cours, le lecteur renvoie encore l'ancienne position : on se fie à la cible.
        if pendingSeekCount > 0, let lastSeekTarget { return lastSeekTarget }
        let time = frontPlayer.currentTime().seconds
        return time.isFinite ? max(0, time) : 0
    }

    var videoSynchronizationError: TimeInterval {
        guard !isVideo360Enabled else { return 0 }
        let frontTime = frontPlayer.currentTime().seconds
        let backTime = backPlayer.currentTime().seconds
        guard frontTime.isFinite, backTime.isFinite else { return 0 }
        return backTime - max(0, frontTime + backVideoOffset)
    }

    var duration: TimeInterval {
        samples.last?.elapsed ?? 0
    }

    var currentTime: TimeInterval {
        currentSample?.elapsed ?? 0
    }

    /// Régime moteur (tr/min) à l'instant courant, nil si le moteur n'est pas détecté dans le son.
    var currentEngineRPM: Double? {
        engineRPMTrack?.rpm(at: currentTime)
    }

    /// Analyse le son de `front.mp4` en arrière-plan ; plus rapide que le temps réel.
    private func loadEngineRPM() {
        engineRPMTrack = nil
        guard let bundleURL else { return }
        let url = bundleURL.appendingPathComponent("front.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let generation = loadGeneration
        Task { [weak self] in
            let track = try? await Task.detached(priority: .utility) {
                try await EngineRPMAnalyzer.analyze(url: url)
            }.value
            guard let self, generation == self.loadGeneration else { return }
            self.engineRPMTrack = track
        }
    }

    var currentMETAR: String {
        guard let timestamp = currentSample?.timestamp else { return "" }
        return metar.min(by: {
            abs($0.date.timeIntervalSince(timestamp)) < abs($1.date.timeIntervalSince(timestamp))
        })?.report ?? ""
    }

    var previousBookmarkName: String? {
        bookmarks.last(where: {
            Double($0.frame) / frontVideoFrameRate <= currentVideoTime
        })?.name
    }

    /// Une ligne du rapport des figures : favori, figure reconnue, fenêtre de temps et charges extrêmes.
    struct FigureReportRow: Identifiable {
        let id: UUID
        let name: String
        let displayTime: String
        let figure: AerobaticFigure?
        let window: TimeInterval
        let minimumLoadFactor: Double
        let maximumLoadFactor: Double
    }

    /// Rapport des favoris : chaque figure couvre la fenêtre jusqu'au favori suivant (20 s au plus).
    func figureReport() -> [FigureReportRow] {
        bookmarks.enumerated().map { index, bookmark in
            let start = Double(bookmark.frame) / frontVideoFrameRate
            let nextStart = bookmarks.indices.contains(index + 1)
                ? Double(bookmarks[index + 1].frame) / frontVideoFrameRate : duration
            let end = min(nextStart, start + 20)
            let loads = samples.filter { $0.elapsed >= start && $0.elapsed < end }
                .map { $0.signedLoadFactor(mountingPitch: mountingPitch) }
            return FigureReportRow(
                id: bookmark.id, name: bookmark.name, displayTime: bookmark.displayTime,
                figure: AerobaticFigure(bookmarkName: bookmark.name),
                window: max(0, end - start),
                minimumLoadFactor: loads.min() ?? 0, maximumLoadFactor: loads.max() ?? 0
            )
        }
    }

    /// Favori passé depuis 8 s au plus : durée d'affichage du schéma Aresti en surimpression.
    var recentBookmarkName: String? {
        bookmarks.last(where: {
            let elapsed = currentVideoTime - Double($0.frame) / frontVideoFrameRate
            return elapsed >= 0
        }).flatMap { bookmark in
            currentVideoTime - Double(bookmark.frame) / frontVideoFrameRate <= 8 ? bookmark.name : nil
        }
    }

    /// Favori en cours de lecture (le dernier passé), surligné dans le panneau de gauche.
    /// Propriété stockée, n'écrite qu'au changement : une propriété calculée sur `currentIndex`
    /// ferait réévaluer toute la vue racine (barre d'outils comprise) à chaque tick à 15 Hz.
    private(set) var currentBookmarkID: UUID?

    private func refreshCurrentBookmark() {
        let time = samples.indices.contains(currentIndex) ? samples[currentIndex].elapsed : 0
        // Tolérance : après un clic sur un favori, l'échantillon le plus proche peut précéder de quelques
        // dizaines de ms l'instant exact du favori, qui resterait sinon sur le favori précédent à l'arrêt.
        let id = bookmarks.last(where: { Double($0.frame) / frontVideoFrameRate <= time + 0.1 })?.id
        if id != currentBookmarkID { currentBookmarkID = id }
    }

    /// Favori annoncé à l'écran : de 1,5 s avant son passage jusqu'à 3 s après.
    var upcomingBookmarkName: String? {
        bookmarks.first(where: {
            let bookmarkTime = Double($0.frame) / frontVideoFrameRate
            let delay = bookmarkTime - currentVideoTime
            return delay >= -3 && delay <= 1.5
        })?.name
    }

    var lastBundleName: String? {
        recentBundles.first?.name ?? resolvedLastBundleURL()?.lastPathComponent
    }

    func openLastBundle() {
        if let firstRecent = recentBundles.first {
            openBundle(firstRecent.url, grantsWriteAccess: false)
        } else if let url = resolvedLastBundleURL() {
            openBundle(url, grantsWriteAccess: false)
        }
    }

    func openBundle(_ url: URL, grantsWriteAccess: Bool = true) {
        // `loadTask` is the detached task doing the actual work, not a thin
        // wrapper, so cancelling it is what makes the `Task.checkCancellation()`
        // calls inside `FlightBundleLoader` observe cancellation — a wrapper
        // `Task { try await Task.detached { … }.value }` would only mark itself
        // cancelled while the unrelated detached task kept running to completion.
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        loadingProgress = 0
        loadingMessage = "Vérification des fichiers iCloud…"
        errorMessage = nil
        let accessGranted = url.startAccessingSecurityScopedResource()
        let model = WeakFlightViewModel(self)

        let task = Task.detached(priority: .userInitiated) {
            // Éléments évincés vers iCloud : on lance leur téléchargement et on attend leur arrivée.
            try await ICloudDownloader.ensureLocal(url) { progress in
                Task { @MainActor in
                    guard let model = model.value, model.loadGeneration == generation else { return }
                    if progress.downloadedFiles < progress.totalFiles {
                        model.loadingMessage = "Téléchargement depuis iCloud… (\(progress.downloadedFiles) / \(progress.totalFiles) fichiers)"
                        model.loadingProgress = progress.fraction
                    }
                }
            }
            await MainActor.run {
                guard model.value?.loadGeneration == generation else { return }
                model.value?.loadingMessage = nil
                model.value?.loadingProgress = 0
            }
            return try FlightBundleLoader.load(from: url) { fraction in
                Task { @MainActor in
                    guard model.value?.loadGeneration == generation else { return }
                    model.value?.loadingProgress = fraction
                }
            }
        }
        loadTask = task

        Task {
            do {
                let loaded = try await task.value
                guard generation == loadGeneration else { return }
                if let previousURL = securityScopedURL {
                    previousURL.stopAccessingSecurityScopedResource()
                }
                securityScopedURL = accessGranted ? url : nil
                hasBundleWriteAuthorization = grantsWriteAccess
                apply(loaded)
                saveRecentBundle(url)
            } catch is CancellationError {
                if accessGranted { url.stopAccessingSecurityScopedResource() }
            } catch {
                if accessGranted { url.stopAccessingSecurityScopedResource() }
                guard generation == loadGeneration else { return }
                errorMessage = error.localizedDescription
            }
            guard generation == loadGeneration else { return }
            isLoading = false
            loadingMessage = nil
        }
    }

    func cancelLoading() {
        loadTask?.cancel()
    }

    func reportError(_ message: String) {
        errorMessage = message
    }

    func dismissError() {
        errorMessage = nil
    }

    func authorizeBundleForWritingAndUpdateMETAR(_ authorizedURL: URL) {
        guard let bundleURL,
              authorizedURL.standardizedFileURL == bundleURL.standardizedFileURL else {
            metarUpdateMessage = "Sélectionnez le fichier .abv actuellement ouvert."
            return
        }

        let accessGranted = authorizedURL.startAccessingSecurityScopedResource()
        guard accessGranted else {
            metarUpdateMessage = "L’autorisation d’écriture sur ce fichier .abv n’a pas été accordée."
            return
        }

        if let previousURL = securityScopedURL {
            previousURL.stopAccessingSecurityScopedResource()
        }
        securityScopedURL = authorizedURL
        self.bundleURL = authorizedURL
        hasBundleWriteAuthorization = true
        saveRecentBundle(authorizedURL)
        updateHistoricalMETAR()
    }

    func updateHistoricalMETAR() {
        guard let bundleURL, let flightDate = samples.first?.timestamp else { return }

        isUpdatingMETAR = true
        metarUpdateMessage = nil
        Task {
            do {
                let playbackPosition = currentVideoTime
                let updatedReadings = try await METARHistoryService.update(
                    bundleURL: bundleURL,
                    flightDate: flightDate
                )
                let refreshedBundle = try await Task.detached(priority: .userInitiated) {
                    try FlightBundleLoader.load(from: bundleURL)
                }.value

                rawSamples = refreshedBundle.samples
                hasFGPXAttitude = rawSamples.contains { $0.fgpxAttitude != nil }
                metar = updatedReadings
                refreshSamples()
                updateLoadFactorExtrema()
                currentIndex = sampleIndex(at: playbackPosition)
                metarUpdateMessage = "\(updatedReadings.count) relevés METAR enregistrés et gps_ias recalculé dans merged_data.csv."
            } catch {
                metarUpdateMessage = "Échec de la mise à jour METAR : \(error.localizedDescription)"
            }
            isUpdatingMETAR = false
        }
    }

    func dismissMETARUpdateMessage() {
        metarUpdateMessage = nil
    }

    private func saveRecentBundle(_ url: URL) {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        let bookmarkData = try? url.bookmarkData(
            options: options,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        saveLastBundleBookmark(url)

        var records: [RecentBundleRecord] = []
        if let data = UserDefaults.standard.data(forKey: Self.recentBundlesKey),
           let existingRecords = try? JSONDecoder().decode([RecentBundleRecord].self, from: data) {
            records = existingRecords
        }

        let canonicalPath = url.standardizedFileURL.path
        records.removeAll { record in
            URL(fileURLWithPath: record.path).standardizedFileURL.path == canonicalPath
        }

        let newRecord = RecentBundleRecord(
            path: url.path,
            name: url.lastPathComponent,
            bookmarkData: bookmarkData
        )
        records.insert(newRecord, at: 0)

        if records.count > 5 {
            records = Array(records.prefix(5))
        }

        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.recentBundlesKey)
        }

        recentBundles = loadRecentBundles()
    }

    private func loadRecentBundles() -> [RecentBundle] {
        #if os(macOS)
        let resOptions: URL.BookmarkResolutionOptions = .withSecurityScope
        #else
        let resOptions: URL.BookmarkResolutionOptions = []
        #endif

        if let data = UserDefaults.standard.data(forKey: Self.recentBundlesKey),
           let records = try? JSONDecoder().decode([RecentBundleRecord].self, from: data) {
            var items: [RecentBundle] = []
            for record in records {
                var resolvedURL: URL? = nil
                if let bookmarkData = record.bookmarkData {
                    var isStale = false
                    if let url = try? URL(
                        resolvingBookmarkData: bookmarkData,
                        options: resOptions,
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    ) {
                        resolvedURL = url
                    }
                }
                if resolvedURL == nil {
                    let fileURL = URL(fileURLWithPath: record.path)
                    if FileManager.default.fileExists(atPath: fileURL.path) {
                        resolvedURL = fileURL
                    }
                }
                if let url = resolvedURL, FileManager.default.fileExists(atPath: url.path) {
                    if !items.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
                        items.append(RecentBundle(name: record.name, url: url))
                    }
                }
            }
            if !items.isEmpty {
                return Array(items.prefix(5))
            }
        }

        if let legacyURL = resolvedLastBundleURL() {
            return [RecentBundle(name: legacyURL.lastPathComponent, url: legacyURL)]
        }

        return []
    }

    private func saveLastBundleBookmark(_ url: URL) {
        do {
            #if os(macOS)
            let options: URL.BookmarkCreationOptions = .withSecurityScope
            #else
            let options: URL.BookmarkCreationOptions = []
            #endif
            let bookmark = try url.bookmarkData(
                options: options,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: Self.bundleBookmarkKey)
        } catch {
            // Le vol reste utilisable même si sa mémorisation échoue.
        }
    }

    private func resolvedLastBundleURL() -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bundleBookmarkKey) else {
            return nil
        }
        do {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = .withSecurityScope
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            guard FileManager.default.fileExists(atPath: url.path) else {
                UserDefaults.standard.removeObject(forKey: Self.bundleBookmarkKey)
                return nil
            }
            if isStale {
                saveLastBundleBookmark(url)
            }
            return url
        } catch {
            UserDefaults.standard.removeObject(forKey: Self.bundleBookmarkKey)
            return nil
        }
    }

    func adjustMountingPitch(by delta: Double) {
        mountingPitch = max(-90, min(90, mountingPitch + delta))
        updateLoadFactorExtrema()
        saveCalibration()
    }

    func setAttitudeSource(_ source: AttitudeSourceChoice) {
        let target: AttitudeSourceChoice = source == .racebox && hasFGPXAttitude ? .racebox : .gyroflow
        guard target != activeAttitudeSource else { return }
        // Chaque source garde son propre calage de montage.
        switch activeAttitudeSource {
        case .gyroflow: gyroflowMountingPitch = mountingPitch
        case .racebox: raceboxMountingPitch = mountingPitch
        }
        activeAttitudeSource = target
        mountingPitch = target == .racebox ? raceboxMountingPitch : gyroflowMountingPitch
        refreshSamples()
        updateLoadFactorExtrema()
    }

    func toggleCameraInversion() {
        isCameraInverted.toggle()
        saveCalibration()
    }

    /// Avance (delta > 0) ou retarde (delta < 0) la trajectoire GPS par rapport à la vidéo et à
    /// l'orientation. Le réglage est enregistré dans l'ABV (gps_offset.txt).
    func adjustGPSOffset(by delta: Double) {
        setGPSOffset(gpsOffset + delta)
    }

    func resetGPSOffset() {
        setGPSOffset(0)
    }

    /// Recherche automatique du décalage GPS : corrèle le tangage issu de l'IMU avec la pente de
    /// trajectoire du GPS (arcsin de la vitesse verticale sur la vitesse sol) pour chaque décalage
    /// candidat, et retient le meilleur. Rien n'est appliqué si la corrélation reste faible.
    /// Si l'ABV contient aussi l'attitude RaceBox (`fgpx_*`), on compare plutôt directement les deux IMU
    /// (Gyroflow / caméra et RaceBox) : bien plus précis que la pente GPS.
    func autoDetectGPSOffset() async {
        guard !isSearchingGPSOffset, rawSamples.count > 20 else { return }
        isSearchingGPSOffset = true
        gpsOffsetSearchMessage = nil
        let source = Self.selectingAttitude(activeAttitudeSource, in: Self.selectingGPS(activeGPSSource, in: rawSamples))
        let pitch = mountingPitch
        let inverted = isCameraInverted
        let compareIMUs = hasFGPXAttitude
        let raw = rawSamples
        let result = await Task.detached(priority: .userInitiated) {
            compareIMUs
                ? Self.estimateGPSOffsetFromRaceBox(in: raw)
                : Self.estimateGPSOffset(in: source, mountingPitch: pitch, isInverted: inverted)
        }.value
        isSearchingGPSOffset = false
        guard let result else {
            gpsOffsetSearchMessage = "Décalage GPS introuvable : signal IMU ou GPS plat, ou vol trop court."
            return
        }
        guard result.correlation >= 0.4 else {
            let offsetText = result.offset.formatted(.number.precision(.fractionLength(2)))
            let correlationText = result.correlation.formatted(.number.precision(.fractionLength(2)))
            gpsOffsetSearchMessage = "Corrélation trop faible (\(correlationText) à \(offsetText) s) : décalage non appliqué."
            return
        }
        setGPSOffset(result.offset)
        let offsetText = result.offset.formatted(.number.precision(.fractionLength(2)))
        let correlationText = result.correlation.formatted(.number.precision(.fractionLength(2)))
        gpsOffsetSearchMessage = "Décalage trouvé : \(offsetText) s (corrélation \(correlationText))"
    }

    /// Meilleur décalage dans ±60 s (limite du réglage) (pas de 0,1 s) et sa corrélation de Pearson, ou nil si le signal est plat.
    nonisolated private static func estimateGPSOffset(
        in samples: [FlightSample], mountingPitch: Double, isInverted: Bool
    ) -> (offset: Double, correlation: Double)? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let step = 0.1
        let count = Int((last.elapsed - first.elapsed) / step) + 1
        guard count > 300 else { return nil }
        // Rééchantillonnage à 10 Hz : tangage IMU et pente de trajectoire GPS (degrés).
        var imu = [Double](repeating: 0, count: count)
        var gps = [Double](repeating: 0, count: count)
        var index = 0
        for k in 0..<count {
            let time = first.elapsed + Double(k) * step
            while index < samples.count - 1, samples[index + 1].elapsed <= time { index += 1 }
            let sample = samples[index]
            imu[k] = sample.attitude(mountingPitch: mountingPitch, isInverted: isInverted).pitch
            let groundSpeed = sample.speed / 3.6                 // km/h → m/s
            let climb = sample.verticalSpeed * 0.3048 / 60       // ft/min → m/s
            gps[k] = groundSpeed > 5 ? atan2(climb, groundSpeed) * 180 / .pi : 0
        }
        let maxLag = Int(60 / step)
        var best: (offset: Double, correlation: Double)?
        for lag in -maxLag...maxLag {
            // Le GPS à l'instant t + offset doit ressembler à l'IMU à l'instant t.
            let range = max(0, -lag)..<min(count, count - lag)
            guard range.count > 200 else { continue }
            var sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0
            for k in range {
                let a = imu[k], b = gps[k + lag]
                sumA += a; sumB += b; sumAA += a * a; sumBB += b * b; sumAB += a * b
            }
            let n = Double(range.count)
            let varianceA = sumAA - sumA * sumA / n
            let varianceB = sumBB - sumB * sumB / n
            guard varianceA > 1e-6, varianceB > 1e-6 else { continue }
            let correlation = (sumAB - sumA * sumB / n) / (varianceA * varianceB).squareRoot()
            if best == nil || correlation > best!.correlation {
                best = (Double(lag) * step, correlation)
            }
        }
        return best
    }

    /// Décalage GPS par comparaison des deux IMU (caméra `x4_*` et RaceBox `fgpx_*`) : voir `IMUOffsetEstimator`.
    /// Recherche limitée aux 30 premières minutes (le premier fichier caméra) : les fichiers suivants ont leur
    /// propre décalage, déjà corrigé ailleurs, et fausseraient la corrélation.
    nonisolated private static func estimateGPSOffsetFromRaceBox(
        in allSamples: [FlightSample]
    ) -> (offset: Double, correlation: Double)? {
        guard let start = allSamples.first?.elapsed else { return nil }
        let samples = Array(allSamples.prefix { $0.elapsed - start <= 30 * 60 })
        func unit(_ w: Double, _ x: Double, _ y: Double, _ z: Double) -> simd_quatd? {
            let q = simd_quatd(ix: x, iy: y, iz: z, r: w)
            let length = simd_length(q.vector) + abs(q.real)
            return length.isFinite && length > 1e-6 ? q.normalized : nil
        }
        return IMUOffsetEstimator.estimate(
            times: samples.map(\.elapsed),
            camera: samples.map { unit($0.quaternionW, $0.quaternionX, $0.quaternionY, $0.quaternionZ) },
            raceBox: samples.map { sample in
                sample.fgpxAttitude.flatMap {
                    unit($0.quaternionW, $0.quaternionX, $0.quaternionY, $0.quaternionZ)
                }
            }
        )
    }

    private func setGPSOffset(_ value: Double) {
        let rounded = (max(-60, min(60, value)) * 100).rounded() / 100
        guard rounded != gpsOffset else { return }
        gpsOffset = rounded
        refreshSamples()
        saveGPSOffset()
    }

    /// Recalcule `samples` (GPS décalé) et tout ce qui en dérive. L'indice courant reste valable :
    /// le nombre d'échantillons et leurs temps ne changent pas.
    private func refreshSamples() {
        samples = Self.applyingGPSOffset(
            gpsOffset,
            to: Self.selectingAttitude(activeAttitudeSource, in: Self.selectingGPS(activeGPSSource, in: rawSamples)),
            shiftsAttitude: activeAttitudeSource == .racebox
        )
        samplesRevision += 1
        let strideValue = max(1, samples.count / 2_500)
        chartSamples = samples.enumerated().compactMap { index, sample in
            index.isMultiple(of: strideValue) ? sample : nil
        }
        let routeStride = max(1, samples.count / 3_000)
        routeCoordinates = samples.enumerated().compactMap { index, sample in
            index.isMultiple(of: routeStride) ? sample.coordinate : nil
        }
        maximumAltitude = samples.map(\.altitude).max() ?? 0
        maximumSpeed = samples.map(\.speed).max() ?? 0
        secondaryMaximumAltitude = samples.compactMap { $0.gps2?.altitude }.max() ?? 0
        secondaryMaximumSpeed = samples.compactMap { $0.gps2?.speed }.max() ?? 0
        slowIndex = currentIndex
    }

    /// Avec le GPS2 actif, ses valeurs prennent la place des champs GPS principaux (le vent reste celui
    /// de l'ABV) et le GPS principal passe dans `gps2`, pour pouvoir afficher les deux trajectoires.
    /// Idem avec le GPS3 (le GPS2 d'origine n'est alors plus accessible).
    nonisolated private static func selectingGPS(_ source: GPSSourceChoice, in raw: [FlightSample]) -> [FlightSample] {
        guard source != .primary else { return raw }
        return raw.map { sample in
            guard let other = source == .secondary ? sample.gps2 : sample.gps3 else { return sample }
            return FlightSample(
                id: sample.id, timestamp: sample.timestamp, elapsed: sample.elapsed,
                latitude: other.latitude, longitude: other.longitude, altitude: other.altitude,
                speed: other.speed, heading: other.heading, verticalSpeed: other.verticalSpeed,
                indicatedAirspeed: other.indicatedAirspeed,
                windSpeed: sample.windSpeed, windDirection: sample.windDirection,
                accelerationX: sample.accelerationX, accelerationY: sample.accelerationY,
                accelerationZ: sample.accelerationZ,
                quaternionW: sample.quaternionW, quaternionX: sample.quaternionX,
                quaternionY: sample.quaternionY, quaternionZ: sample.quaternionZ,
                gps2: SecondaryGPS(
                    latitude: sample.latitude, longitude: sample.longitude, altitude: sample.altitude,
                    speed: sample.speed, heading: sample.heading, verticalSpeed: sample.verticalSpeed,
                    indicatedAirspeed: sample.indicatedAirspeed
                ),
                gps3: source == .secondary ? sample.gps3 : nil,
                fgpxAttitude: sample.fgpxAttitude,
                satellites: nil, // le compte de satellites décrit le GPS principal
                hdop: nil
            )
        }
    }

    /// Avec la source RaceBox, le quaternion et les accélérations du .fgpx prennent la place de ceux de Gyroflow
    /// (là où le .fgpx n'a pas de valeur, Gyroflow est conservé).
    nonisolated private static func selectingAttitude(_ source: AttitudeSourceChoice, in raw: [FlightSample]) -> [FlightSample] {
        guard source == .racebox else { return raw }
        return raw.map { sample in
            guard let rb = sample.fgpxAttitude else { return sample }
            return FlightSample(
                id: sample.id, timestamp: sample.timestamp, elapsed: sample.elapsed,
                latitude: sample.latitude, longitude: sample.longitude, altitude: sample.altitude,
                speed: sample.speed, heading: sample.heading, verticalSpeed: sample.verticalSpeed,
                indicatedAirspeed: sample.indicatedAirspeed,
                windSpeed: sample.windSpeed, windDirection: sample.windDirection,
                accelerationX: rb.accelerationX, accelerationY: rb.accelerationY, accelerationZ: rb.accelerationZ,
                quaternionW: rb.quaternionW, quaternionX: rb.quaternionX,
                quaternionY: rb.quaternionY, quaternionZ: rb.quaternionZ,
                gps2: sample.gps2, gps3: sample.gps3, fgpxAttitude: rb,
                satellites: sample.satellites, hdop: sample.hdop
            )
        }
    }

    /// Reprend, pour chaque instant, les champs dérivés du GPS (position, altitude, vitesses, cap,
    /// vent) à l'instant `elapsed + offset` ; orientation et accélération restent à leur instant, sauf avec
    /// `shiftsAttitude` (attitude RaceBox, sur la même horloge que son GPS : elle subit le même décalage).
    nonisolated private static func applyingGPSOffset(
        _ offset: Double, to raw: [FlightSample], shiftsAttitude: Bool = false
    ) -> [FlightSample] {
        guard offset != 0, raw.count > 1 else { return raw }
        var result = raw
        var source = 0
        for index in raw.indices {
            let target = raw[index].elapsed + offset
            // Le pointeur source avance presque toujours dans le même sens : parcours en O(n).
            while source < raw.count - 1,
                  abs(raw[source + 1].elapsed - target) <= abs(raw[source].elapsed - target) { source += 1 }
            while source > 0,
                  abs(raw[source - 1].elapsed - target) < abs(raw[source].elapsed - target) { source -= 1 }
            let own = raw[index]
            let gps = raw[source]
            let attitudeOwner = shiftsAttitude ? gps : own
            result[index] = FlightSample(
                id: own.id, timestamp: own.timestamp, elapsed: own.elapsed,
                latitude: gps.latitude, longitude: gps.longitude, altitude: gps.altitude,
                speed: gps.speed, heading: gps.heading, verticalSpeed: gps.verticalSpeed,
                indicatedAirspeed: gps.indicatedAirspeed, windSpeed: gps.windSpeed, windDirection: gps.windDirection,
                accelerationX: attitudeOwner.accelerationX, accelerationY: attitudeOwner.accelerationY,
                accelerationZ: attitudeOwner.accelerationZ,
                quaternionW: attitudeOwner.quaternionW, quaternionX: attitudeOwner.quaternionX,
                quaternionY: attitudeOwner.quaternionY, quaternionZ: attitudeOwner.quaternionZ,
                gps2: gps.gps2,
                gps3: gps.gps3,
                fgpxAttitude: attitudeOwner.fgpxAttitude,
                satellites: gps.satellites,
                hdop: gps.hdop
            )
        }
        return result
    }

    func toggleAudioMuted() {
        isAudioMuted.toggle()
        frontPlayer.isMuted = isAudioMuted
        backPlayer.isMuted = true
    }

    func setVideo360Enabled(_ isEnabled: Bool) {
        let target = isEnabled && hasVideo360
        guard target != isVideo360Enabled else { return }
        isVideo360Enabled = target
        // Le suivi dynamique s'active avec la vue 360° ; on peut ensuite le couper seul.
        isVideo360DynamicEnabled = target && isVideo360DynamicAllowed
        if target {
            sync360Player(playing: isPlaying)
        } else {
            player360.pause()
        }
        updateVideoDecoding()
    }

    /// Avec la vue 360° les caméras avant et arrière ne sont plus affichées : on arrête de décoder leur image.
    /// La vidéo avant garde sa piste audio, qui reste l'horloge de lecture ; l'arrière est mise en pause.
    /// En quittant la 360°, l'arrière est recalée sur l'avant puis relancée si besoin.
    private func updateVideoDecoding() {
        let isOnly360 = isVideo360Enabled
        setVideoTracksEnabled(!isOnly360, in: frontPlayer)
        setVideoTracksEnabled(!isOnly360, in: backPlayer)
        guard backPlayer.currentItem != nil else { return }
        if isOnly360 {
            backPlayer.pause()
        } else {
            let target = CMTime(seconds: max(0, currentVideoTime + backVideoOffset), preferredTimescale: 600)
            backPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            if isPlaying {
                backPlayer.playImmediately(atRate: 1)
            }
        }
    }

    private func setVideoTracksEnabled(_ isEnabled: Bool, in player: AVPlayer) {
        for track in player.currentItem?.tracks ?? [] where track.assetTrack?.mediaType == .video {
            track.isEnabled = isEnabled
        }
    }

    func setVideo360DynamicEnabled(_ isEnabled: Bool) {
        isVideo360DynamicEnabled = isEnabled && isVideo360DynamicAllowed
    }

    /// Layout 3 : la vue 360° est activée d'office dès qu'elle est disponible (y compris quand la
    /// validation de `video360.mp4` se termine après l'ouverture du vol). Quitter le layout ne la coupe pas.
    func setVideo360EnabledByDefault(_ isDefault: Bool) {
        isVideo360EnabledByDefault = isDefault
        if isDefault && hasVideo360 { setVideo360Enabled(true) }
    }

    private var isVideo360EnabledByDefault = false

    func setVideo360DynamicAllowed(_ isAllowed: Bool) {
        isVideo360DynamicAllowed = isAllowed
        if isAllowed {
            // Retour à un layout qui le permet : le suivi accompagne de nouveau la vue 360°.
            isVideo360DynamicEnabled = isVideo360Enabled
        } else {
            isVideo360DynamicEnabled = false
        }
    }

    /// Presets ponctuels de la croix de boutons, un par vidéo 360° : `revision` change à chaque appui.
    private(set) var video360FrontPreset = Video360YawPreset(yaw: 0, revision: 0)
    private(set) var video360BackPreset = Video360YawPreset(yaw: 180, revision: 0)

    func applyVideo360Preset(_ direction: Video360Direction, onBackPane: Bool) {
        if onBackPane {
            video360BackPreset = Video360YawPreset(
                yaw: direction.yaw, revision: video360BackPreset.revision + 1, recenters: direction == .center
            )
        } else {
            video360FrontPreset = Video360YawPreset(
                yaw: direction.yaw, revision: video360FrontPreset.revision + 1, recenters: direction == .center
            )
        }
    }

    /// Décalage du regard 360° en mode suivi dynamique, dérivé des accélérations de l'échantillon courant.
    /// Repère capteur identique à `signedLoadFactor` : après correction du calage caméra, la composante
    /// verticale donne le facteur de charge et `accelerationX` l'accélération latérale.
    var video360DynamicOffset: Video360Offset {
        guard isVideo360DynamicEnabled, let sample = currentSample else { return .zero }
        let gravity = 9.80665
        let angle = mountingPitch * .pi / 180
        let vertical = sin(angle) * sample.accelerationZ + cos(angle) * -sample.accelerationY
        // Négatif en vol normal (cf. `signedLoadFactor`) : +1 en palier, +4 en ressource à 4 G.
        let loadFactor = -vertical / gravity
        let lateral = sample.accelerationX / gravity
        // Sous facteur de charge positif la tête « s'enfonce » : le regard plonge (~6°/G),
        // l'accélération latérale (glissade, dérapage) penche le regard (~30°/G).
        let pitch = min(20, max(-20, -(loadFactor - 1) * 6))
        let roll = min(15, max(-15, lateral * 30))
        return Video360Offset(pitch: pitch, roll: roll)
    }

    /// Recale le lecteur 360° sur le lecteur avant, puis le lance ou l'arrête comme lui.
    private func sync360Player(playing: Bool) {
        guard player360.currentItem != nil else { return }
        let target = CMTime(seconds: currentVideoTime, preferredTimescale: 600)
        player360.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if playing {
            player360.playImmediately(atRate: 1)
        } else {
            player360.pause()
        }
    }

    func toggleTimelineZoom() {
        isTimelineZoomed.toggle()
    }

    func toggle3DAxes() {
        shows3DAxes.toggle()
    }

    var hasSecondaryGPS: Bool {
        rawSamples.first?.gps2 != nil
    }

    var hasTertiaryGPS: Bool {
        rawSamples.first?.gps3 != nil
    }

    func setGPSSource(_ source: GPSSourceChoice) {
        let target: GPSSourceChoice = switch source {
        case .primary: .primary
        case .secondary: hasSecondaryGPS ? .secondary : .primary
        case .tertiary: hasTertiaryGPS ? .tertiary : .primary
        }
        guard target != activeGPSSource else { return }
        activeGPSSource = target
        refreshSamples()
    }

    func toggleGPSSource() {
        // Principal → GPS2 → GPS3 (selon les jeux présents) → principal.
        switch activeGPSSource {
        case .primary: setGPSSource(hasSecondaryGPS ? .secondary : .tertiary)
        case .secondary: setGPSSource(hasTertiaryGPS ? .tertiary : .primary)
        case .tertiary: setGPSSource(.primary)
        }
    }

    func toggleBothGPSTrajectories() {
        showsBothGPSTrajectories.toggle()
        if showsBothGPSTrajectories { showsOnlySecondaryGPSTrajectory = false }
        samplesRevision += 1
    }

    func toggleOnlySecondaryGPSTrajectory() {
        showsOnlySecondaryGPSTrajectory.toggle()
        if showsOnlySecondaryGPSTrajectory { showsBothGPSTrajectories = false }
        samplesRevision += 1
    }

    func toggleTrajectoryTrail() {
        showsTrajectoryTrail.toggle()
    }

    func setChaseCam3DWindowOpen(_ isOpen: Bool) {
        isChaseCam3DWindowOpen = isOpen
    }

    func toggleAbsoluteHeading() {
        usesAbsoluteHeading.toggle()
    }

    func reloadBookmarks() {
        guard let bundleURL else { return }
        bookmarks = FlightBundleLoader.loadBookmarks(
            from: bundleURL.appendingPathComponent("bookmark.csv")
        )
        adoptFigureCodes(from: bookmarks)
    }

    /// Les codes enregistrés dans bookmark.csv alimentent les associations locales (sans écraser celles de l'appareil),
    /// pour que les figures s'affichent sur un appareil qui n'a pas encore appris ces textes.
    private func adoptFigureCodes(from bookmarks: [FlightBookmark]) {
        for bookmark in bookmarks {
            guard let code = bookmark.figureCode, AerobaticFigureLibrary.code(for: bookmark.name) == nil else { continue }
            AerobaticFigureLibrary.learn(name: bookmark.name, code: code)
        }
    }

    /// Réécrit bookmark.csv avec les codes de figure courants (après un changement d'association).
    func saveBookmarksFigures() {
        saveBookmarks(silent: true)
    }

    func openBookmarksFile() {
        guard let bundleURL else { return }
        let url = bundleURL.appendingPathComponent("bookmark.csv")
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "Le fichier bookmark.csv est introuvable."
            return
        }
        #if os(macOS)
        // Ouvre dans TextEdit plutôt que dans l'application associée aux .csv (Numbers, Excel…)
        if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func seekNextLevelFlight() {
        let window = 200
        let start = min(samples.count, currentIndex + 1_000)
        guard start < samples.count - window else { return }

        for index in start..<(samples.count - window) {
            let range = samples[index..<(index + window)]
            if range.allSatisfy({
                abs($0.verticalSpeed) < 150 && $0.speed > 150
            }) {
                seek(to: samples[index].elapsed)
                return
            }
        }
        errorMessage = "Aucun palier détecté après la position actuelle."
    }

    func calibrateAtCurrentFrame() {
        guard !samples.isEmpty else { return }
        let lowerBound = max(0, currentIndex - 50)
        let upperBound = min(samples.count, currentIndex + 50)
        guard lowerBound < upperBound else { return }

        let range = samples[lowerBound..<upperBound]
        let averageY = range.reduce(0.0) { $0 + $1.accelerationY } / Double(range.count)
        let magnitude = range.reduce(0.0) {
            $0 + sqrt(
                $1.accelerationX * $1.accelerationX
                    + $1.accelerationY * $1.accelerationY
                    + $1.accelerationZ * $1.accelerationZ
            )
        } / Double(range.count)
        guard magnitude > 0.000_001 else { return }
        mountingPitch = acos(max(-1, min(1, averageY / magnitude))) * 180 / .pi - 2
        updateLoadFactorExtrema()
        saveCalibration()
    }

    /// Arrête la lecture (vidéo et son) sans la relancer : utilisé quand la fenêtre se ferme.
    func pausePlayback() {
        frontPlayer.pause()
        backPlayer.pause()
        player360.pause()
        guard isPlaying else { return }
        isPlaying = false
        slowIndex = currentIndex
    }

    func togglePlayback() {
        guard !samples.isEmpty else { return }
        if isPlaying {
            frontPlayer.pause()
            backPlayer.pause()
            player360.pause()
            isPlaying = false
            slowIndex = currentIndex
        } else {
            guard frontPlayer.currentItem != nil else {
                errorMessage = "La vidéo front.mp4 n’est pas disponible."
                return
            }
            activateAudioSession()
            if currentVideoTime >= duration - 0.1 {
                seek(to: 0)
            }
            frontPlayer.playImmediately(atRate: 1)
            if backPlayer.currentItem != nil, !isVideo360Enabled {
                backPlayer.playImmediately(atRate: 1)
            }
            if isVideo360Enabled, player360.currentItem != nil {
                player360.playImmediately(atRate: 1)
            }
            isPlaying = true
        }
    }

    func seek(to time: TimeInterval) {
        guard !samples.isEmpty else { return }
        let clamped = max(0, min(duration, time))
        let frontTime = clamped
        let frontTarget = CMTime(seconds: frontTime, preferredTimescale: 600)
        let backTime = max(0, frontTime + backVideoOffset)
        let backTarget = CMTime(seconds: backTime, preferredTimescale: 600)
        pendingSeekCount += 1
        lastSeekTarget = clamped
        let model = WeakFlightViewModel(self)
        // Un seek remplacé par un plus récent est aussi terminé (finished == false) : le compte reste juste.
        frontPlayer.seek(to: frontTarget, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            Task { @MainActor in
                if let value = model.value { value.pendingSeekCount = max(0, value.pendingSeekCount - 1) }
            }
        }
        if !isVideo360Enabled {
            backPlayer.seek(to: backTarget, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if isVideo360Enabled {
            player360.seek(to: frontTarget, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        currentIndex = sampleIndex(at: clamped)
    }

    func jump(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func goToTakeoff() {
        guard let index = samples.firstIndex(where: { $0.speed > 80 }) else { return }
        seek(to: samples[index].elapsed)
    }

    func goToBookmark(_ bookmark: FlightBookmark) {
        seek(to: Double(bookmark.frame) / frontVideoFrameRate)
    }

    func previousBookmark() {
        guard let bookmark = bookmarks.last(where: {
            Double($0.frame) / frontVideoFrameRate < currentVideoTime - 0.25
        }) else { return }
        goToBookmark(bookmark)
    }

    func nextBookmark() {
        guard let bookmark = bookmarks.first(where: {
            Double($0.frame) / frontVideoFrameRate > currentVideoTime + 0.25
        }) else { return }
        goToBookmark(bookmark)
    }

    func addBookmark(named name: String) {
        let frame = Int(currentVideoTime * frontVideoFrameRate)
        bookmarks.append(
            FlightBookmark(name: name, frame: frame, displayTime: currentVideoTime.clockString)
        )
        bookmarks.sort { $0.frame < $1.frame }
        saveBookmarks()
    }

    func removeBookmark(_ bookmark: FlightBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        refreshCurrentBookmark()
        saveBookmarks()
    }

    private func apply(_ bundle: FlightBundle) {
        bundleURL = bundle.url
        rawSamples = bundle.samples
        hasFGPXAttitude = rawSamples.contains { $0.fgpxAttitude != nil }
        // Données du .fgpx disponibles : attitude RaceBox par défaut (le calage est repris plus bas).
        activeAttitudeSource = hasFGPXAttitude ? .racebox : .gyroflow
        raceboxMountingPitch = 0
        bookmarks = bundle.bookmarks
        adoptFigureCodes(from: bundle.bookmarks)
        // Fichier existant sans codes alors que l'appareil connaît des associations : on les y inscrit une fois.
        if bundle.bookmarks.contains(where: { $0.figureCode == nil && AerobaticFigureLibrary.code(for: $0.name) != nil }) {
            saveBookmarks(silent: true)
        }
        metar = bundle.metar
        currentIndex = 0
        playbackCorrectionCount = 0

        loadGPSOffset()
        loadHUDCameraLock()
        loadHUDOffset()
        // GPS du .fgpx par défaut : le GPS principal s'il l'est déjà, sinon le GPS3.
        let fgpxRole = (try? String(contentsOf: bundle.url.appendingPathComponent("fgpx_gps_role.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        activeGPSSource = hasTertiaryGPS && fgpxRole != "fgpx" ? .tertiary : .primary
        refreshSamples()

        configure(player: frontPlayer, file: "front.mp4")
        configure(player: backPlayer, file: "back.mp4")
        player360.pause()
        isVideo360Enabled = false
        isVideo360DynamicEnabled = false
        hasVideo360 = false
        // Sans .insv embarqués, le lecteur 360° charge video360.mp4 ; sinon validateVideo360 prépare les .insv.
        if InsvVideo360.files(in: bundle.url).isEmpty {
            configure(player: player360, file: "video360.mp4")
        } else {
            player360.replaceCurrentItem(with: nil)
        }
        frontPlayer.isMuted = isAudioMuted
        backPlayer.isMuted = true
        player360.isMuted = true
        loadVideoSynchronization()
        loadEngineRPM()
        validateVideo360()
        loadCalibration()
        // Le calage lu dans l'ABV est celui de Gyroflow ; avec l'attitude RaceBox par défaut, on prend le sien.
        gyroflowMountingPitch = mountingPitch
        if activeAttitudeSource == .racebox { mountingPitch = raceboxMountingPitch }
        updateLoadFactorExtrema()
        installTimeObserver()
        goToTakeoff()
        if frontPlayer.currentItem != nil {
            activateAudioSession()
            frontPlayer.playImmediately(atRate: 1)
            if backPlayer.currentItem != nil {
                backPlayer.playImmediately(atRate: 1)
            }
            isPlaying = true
        }
    }

    private func activateAudioSession() {
        #if os(iOS)
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .moviePlayback)
            try audioSession.setActive(true)
        } catch {
            errorMessage = "Impossible d’activer le son : \(error.localizedDescription)"
        }
        #endif
    }

    private func configure(player: AVPlayer, file: String) {
        guard let bundleURL else { return }
        let url = bundleURL.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            player.replaceCurrentItem(with: nil)
            return
        }
        let item = AVPlayerItem(url: url)
        // Pas d'audio spatial ni de suivi de la tête (AirPods) : le son reste en stéréo classique.
        item.allowedAudioSpatializationFormats = []
        player.replaceCurrentItem(with: item)
    }

    private func loadVideoSynchronization() {
        guard let bundleURL else { return }
        let frontAsset = AVURLAsset(url: bundleURL.appendingPathComponent("front.mp4"))
        let backAsset = AVURLAsset(url: bundleURL.appendingPathComponent("back.mp4"))

        Task {
            do {
                async let frontDate = creationDate(for: frontAsset)
                async let backDate = creationDate(for: backAsset)
                async let detectedFrameRate = videoFrameRate(for: frontAsset)
                let front = try await frontDate
                let back = try await backDate
                frontVideoFrameRate = try await detectedFrameRate
                if let front {
                    frontVideoOffset = samples.first?.timestamp.timeIntervalSince(front) ?? 0
                } else {
                    frontVideoOffset = 0
                }
                if let front, let back {
                    backVideoOffset = front.timeIntervalSince(back)
                } else {
                    backVideoOffset = 0
                }
                seek(to: currentTime)
            } catch {
                frontVideoOffset = 0
                backVideoOffset = 0
                frontVideoFrameRate = 30
            }
        }
    }

    /// Vérifie que `video360.mp4` existe et contient bien une piste vidéo équirectangulaire (2:1).
    /// Tant que ce n'est pas confirmé, le switch « Vidéo 360° » reste inactif.
    private func validateVideo360() {
        guard let bundleURL else { return }
        let generation = loadGeneration
        // Les .insv d'origine, quand l'ABV les contient, priment sur video360.mp4.
        let insvFiles = InsvVideo360.files(in: bundleURL)
        if !insvFiles.isEmpty {
            player360.replaceCurrentItem(with: nil)
            Task {
                let item = await InsvVideo360.makePlayerItem(from: insvFiles)
                guard generation == loadGeneration else { return }
                if let item {
                    player360.replaceCurrentItem(with: item)
                    hasVideo360 = true
                    if isVideo360EnabledByDefault { setVideo360Enabled(true) }
                } else {
                    // .insv inexploitables : on retombe sur video360.mp4.
                    validateVideo360File(generation: generation)
                }
            }
            return
        }
        validateVideo360File(generation: generation)
    }

    private func validateVideo360File(generation: Int) {
        guard let bundleURL else { return }
        let url = bundleURL.appendingPathComponent("video360.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else {
            player360.replaceCurrentItem(with: nil)
            return
        }
        let asset = AVURLAsset(url: url)
        Task {
            var isValid = false
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let oriented = size.applying(transform)
                let width = abs(oriented.width)
                let height = abs(oriented.height)
                isValid = height > 0 && abs(width / height - 2) < 0.05
            }
            guard generation == loadGeneration else { return }
            hasVideo360 = isValid
            if !isValid {
                player360.replaceCurrentItem(with: nil)
            } else if isVideo360EnabledByDefault {
                setVideo360Enabled(true)
            }
        }
    }

    private func creationDate(for asset: AVAsset) async throws -> Date? {
        guard let metadata = try await asset.load(.creationDate) else { return nil }
        return try await metadata.load(.dateValue)
    }

    private func videoFrameRate(for asset: AVAsset) async throws -> Double {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            return 30
        }
        let frameRate = Double(try await track.load(.nominalFrameRate))
        return frameRate.isFinite && frameRate > 0 ? frameRate : 30
    }

    private func loadCalibration() {
        guard let bundleURL else { return }
        let inversionURL = bundleURL.appendingPathComponent("inverted.txt")
        if let value = try? String(contentsOf: inversionURL, encoding: .utf8) {
            isCameraInverted = value.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }
        let pitchURL = bundleURL.appendingPathComponent("mounting_pitch.txt")
        if let value = try? String(contentsOf: pitchURL, encoding: .utf8),
           let pitch = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            mountingPitch = pitch
            gyroflowMountingPitch = pitch
        }
        if let value = try? String(contentsOf: bundleURL.appendingPathComponent("mounting_pitch_racebox.txt"), encoding: .utf8),
           let pitch = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            raceboxMountingPitch = pitch
        }
    }

    private func loadGPSOffset() {
        gpsOffset = 0
        guard let bundleURL,
              let value = try? String(contentsOf: bundleURL.appendingPathComponent("gps_offset.txt"), encoding: .utf8),
              let offset = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              offset.isFinite else { return }
        gpsOffset = max(-60, min(60, offset))
    }

    private func saveGPSOffset() {
        guard let bundleURL else { return }
        do {
            try String(gpsOffset).write(
                to: bundleURL.appendingPathComponent("gps_offset.txt"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            errorMessage = "Impossible d’enregistrer le décalage GPS : \(error.localizedDescription)"
        }
    }

    private func updateLoadFactorExtrema() {
        let values = samples.map {
            $0.signedLoadFactor(mountingPitch: mountingPitch)
        }
        minimumLoadFactor = values.min() ?? 0
        maximumLoadFactor = values.max() ?? 0
    }

    private func saveCalibration() {
        guard let bundleURL else { return }
        do {
            try (isCameraInverted ? "1" : "0").write(
                to: bundleURL.appendingPathComponent("inverted.txt"),
                atomically: true,
                encoding: .utf8
            )
            let fileName = activeAttitudeSource == .racebox ? "mounting_pitch_racebox.txt" : "mounting_pitch.txt"
            try String(mountingPitch).write(
                to: bundleURL.appendingPathComponent(fileName),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            errorMessage = "Impossible d’enregistrer la calibration : \(error.localizedDescription)"
        }
    }

    private func sampleIndex(at time: TimeInterval) -> Int {
        guard !samples.isEmpty else { return 0 }
        var lower = 0
        var upper = samples.count

        while lower < upper {
            let middle = (lower + upper) / 2
            if samples[middle].elapsed < time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }

        guard lower > 0 else { return 0 }
        guard lower < samples.count else { return samples.count - 1 }
        let before = samples[lower - 1]
        let after = samples[lower]
        return time - before.elapsed <= after.elapsed - time ? lower - 1 : lower
    }

    private func installTimeObserver() {
        if let timeObserver {
            frontPlayer.removeTimeObserver(timeObserver)
        }
        // This drives `currentIndex`, which every readout, gauge, map annotation
        // and overlay in the UI observes — at 30 Hz that's the whole surrounding
        // interface (not the video itself, which AVPlayer renders independently)
        // re-diffing and redrawing 30 times a second, continuously, for as long
        // as a flight plays. None of these are frame-accurate instruments; 15 Hz
        // is still visually smooth for numeric readouts and gauges and halves
        // that cost.
        let model = WeakFlightViewModel(self)
        timeObserver = frontPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1.0 / 15.0, preferredTimescale: 600),
            queue: .main
        ) { time in
            let seconds = time.seconds
            MainActor.assumeIsolated {
                guard let value = model.value, !value.samples.isEmpty, value.pendingSeekCount == 0 else { return }
                value.currentIndex = value.sampleIndex(at: seconds)
                value.correctVideoDrift(frontTime: seconds)
                value.correct360Drift(frontTime: seconds)
            }
        }
    }

    // Seek-only correction, deliberately never touching `backPlayer.rate`.
    // An earlier version nudged the rate a few percent for small drift to
    // avoid visible seek hitches, but that meant the back player spent most
    // of playback sitting at a non-1.0 rate — which keeps AVFoundation's
    // audio time-pitch processing continuously engaged even on a muted
    // player, and was heavy enough to make the whole app feel laggy. A seek
    // only costs something at the moment it happens, so it's throttled
    // (`videoDriftSeekCooldown`) and given a loose tolerance so it resolves
    // in one step instead of requiring several frames to be decoded — the
    // combination that used to make corrections "pump" back-to-back.
    private func correctVideoDrift(frontTime: TimeInterval) {
        guard isPlaying, !isVideo360Enabled, backPlayer.currentItem != nil, !isCorrectingVideoDrift else { return }
        let expectedBackTime = max(0, frontTime + backVideoOffset)
        let actualBackTime = backPlayer.currentTime().seconds
        guard actualBackTime.isFinite, abs(actualBackTime - expectedBackTime) > videoDriftSeekThreshold else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDriftSeekTime > videoDriftSeekCooldown else { return }
        lastDriftSeekTime = now

        let target = CMTime(seconds: expectedBackTime, preferredTimescale: 600)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        playbackCorrectionCount += 1
        isCorrectingVideoDrift = true
        let model = WeakFlightViewModel(self)
        backPlayer.seek(
            to: target,
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { _ in
            Task { @MainActor in
                model.value?.isCorrectingVideoDrift = false
            }
        }
    }

    /// Même correction par seek que pour la caméra arrière, appliquée au lecteur 360° quand il est affiché.
    private func correct360Drift(frontTime: TimeInterval) {
        guard isPlaying, isVideo360Enabled, player360.currentItem != nil, !isCorrecting360Drift else { return }
        let actualTime = player360.currentTime().seconds
        // Un seek dans un flux 360° (GOP long) fige l'image : seuil et délai plus larges que pour la caméra arrière.
        guard actualTime.isFinite, abs(actualTime - frontTime) > video360DriftSeekThreshold else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - last360DriftSeekTime > video360DriftSeekCooldown else { return }
        last360DriftSeekTime = now

        let target = CMTime(seconds: frontTime, preferredTimescale: 600)
        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        isCorrecting360Drift = true
        let model = WeakFlightViewModel(self)
        player360.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            Task { @MainActor in
                model.value?.isCorrecting360Drift = false
            }
        }
    }

    private func saveBookmarks(silent: Bool = false) {
        guard let bundleURL else { return }
        let header = "time,name,frame,figure\n"
        let body = bookmarks.map {
            // L'association locale prime ; à défaut on conserve le code déjà présent dans le fichier.
            let code = AerobaticFigureLibrary.code(for: $0.name) ?? $0.figureCode ?? ""
            return "\($0.displayTime),\(CSVParser.escape($0.name)),\($0.frame),\(code)"
        }.joined(separator: "\n")
        do {
            try (header + body + "\n").write(
                to: bundleURL.appendingPathComponent("bookmark.csv"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            guard !silent else { return }
            errorMessage = "Impossible d’enregistrer les favoris : \(error.localizedDescription)"
        }
    }
}

private final class WeakFlightViewModel: @unchecked Sendable {
    weak var value: FlightViewModel?

    init(_ value: FlightViewModel) {
        self.value = value
    }
}

private extension CSVParser {
    static func escape(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension TimeInterval {
    var clockString: String {
        guard isFinite else { return "00:00" }
        let total = max(0, Int(self))
        // Formatage manuel : `String(format:)` est coûteux et appelé à chaque rafraîchissement.
        let minutes = total / 60
        let seconds = total % 60
        return (minutes < 10 ? "0" : "") + "\(minutes):" + (seconds < 10 ? "0" : "") + "\(seconds)"
    }
}
