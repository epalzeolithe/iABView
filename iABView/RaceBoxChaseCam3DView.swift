import AVFoundation
import MapKit
import SceneKit
import simd
import SwiftUI
#if os(macOS)
import AppKit
private typealias PlatformColor = NSColor
private typealias PlatformImage = NSImage
private typealias PlatformPan = NSPanGestureRecognizer
private typealias PlatformViewRepresentable = NSViewRepresentable

/// SCNView qui laisse la molette zoomer la chase cam.
private final class RaceBoxSCNView: SCNView {
    var onScroll: ((Float) -> Bool)?

    override func scrollWheel(with event: NSEvent) {
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
        if onScroll?(Float(event.scrollingDeltaY * scale)) != true { super.scrollWheel(with: event) }
    }
}
#else
import UIKit
private typealias PlatformColor = UIColor
private typealias PlatformImage = UIImage
private typealias PlatformPan = UIPanGestureRecognizer
private typealias PlatformViewRepresentable = UIViewRepresentable
#endif

// MARK: - Vue

/// Chase cam du visualiseur .fgpx de RaceBoxStudio (layout 4) : caméra lissée sur la route sol, sans roulis,
/// avion à l'échelle réelle évoluant à sa position GPS, traînées du centre et des bouts d'aile sur 40 s,
/// imagerie satellite au sol. Glisser = orbite, molette / pincement = zoom, double-clic = recentrer.
struct RaceBoxChaseCam3DView: View {
    let model: FlightViewModel
    @AppStorage("cinemaShowsSatellite") private var showsSatellite = true
    /// Orbite dynamique : la caméra change régulièrement d'angle, comme un plan de cinéma.
    @AppStorage("cinemaDynamicOrbit") private var dynamicOrbit = true
    /// Incrémenté par « Réinitialiser la caméra » : la scène remet alors l'orbite à zéro.
    @State private var resetToken = 0

    var body: some View {
        RaceBoxChaseScene(
            samples: model.samples,
            samplesRevision: model.samplesRevision,
            player: model.frontPlayer,
            modelURL: model.aircraftModelURL,
            mountingPitch: model.mountingPitch,
            isInverted: model.isCameraInverted,
            showsSatellite: showsSatellite,
            dynamicOrbit: dynamicOrbit,
            resetToken: resetToken
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            Menu {
                Toggle("Vue satellite", isOn: $showsSatellite)
                Toggle("Orbite dynamique", isOn: $dynamicOrbit)
                Divider()
                Button("Réinitialiser la caméra") {
                    // Position (angle, zoom) et modes par défaut.
                    resetToken += 1
                    showsSatellite = true
                    dynamicOrbit = true
                }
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
            .padding(.trailing, menuTrailingInset)
            .accessibilityLabel("Options de la chase cam")
        }
        .accessibilityLabel("Chase cam 3D RaceBox")
    }

    /// Décalage du menu depuis le bord droit (évite l'incrustation vidéo de droite).
    var menuTrailingInset: CGFloat = 0
}

// MARK: - Représentable

private struct RaceBoxChaseScene: PlatformViewRepresentable {
    let samples: [FlightSample]
    let samplesRevision: Int
    let player: AVPlayer
    let modelURL: URL?
    let mountingPitch: Double
    let isInverted: Bool
    let showsSatellite: Bool
    let dynamicOrbit: Bool
    let resetToken: Int

    func makeCoordinator() -> RaceBoxChaseCoordinator { RaceBoxChaseCoordinator() }

    #if os(macOS)
    func makeNSView(context: Context) -> SCNView { makeView(context) }
    func updateNSView(_ view: SCNView, context: Context) { update(view, context) }
    #else
    func makeUIView(context: Context) -> SCNView { makeView(context) }
    func updateUIView(_ view: SCNView, context: Context) { update(view, context) }
    #endif

    private func makeView(_ context: Context) -> SCNView {
        #if os(macOS)
        let view = RaceBoxSCNView()
        view.onScroll = { [weak coordinator = context.coordinator] delta in coordinator?.handleScroll(delta) ?? false }
        #else
        let view = SCNView()
        #endif
        let pan = PlatformPan(target: context.coordinator, action: #selector(RaceBoxChaseCoordinator.handlePan(_:)))
        view.addGestureRecognizer(pan)
        #if os(macOS)
        let reset = NSClickGestureRecognizer(target: context.coordinator, action: #selector(RaceBoxChaseCoordinator.handleReset(_:)))
        reset.numberOfClicksRequired = 2
        #else
        let reset = UITapGestureRecognizer(target: context.coordinator, action: #selector(RaceBoxChaseCoordinator.handleReset(_:)))
        reset.numberOfTapsRequired = 2
        view.addGestureRecognizer(UIPinchGestureRecognizer(
            target: context.coordinator, action: #selector(RaceBoxChaseCoordinator.handlePinch(_:))))
        #endif
        view.addGestureRecognizer(reset)
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.chaseCamera
        view.antialiasingMode = .multisampling2X
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.delegate = context.coordinator
        view.isPlaying = true
        view.preferredFramesPerSecond = 30
        view.backgroundColor = RaceBoxChaseCoordinator.skyColor
        update(view, context)
        return view
    }

    private func update(_ view: SCNView, _ context: Context) {
        if !view.isPlaying { view.isPlaying = true }
        context.coordinator.configure(
            samples: samples, revision: samplesRevision, player: player, modelURL: modelURL,
            mountingPitch: mountingPitch, isInverted: isInverted, showsSatellite: showsSatellite,
            dynamicOrbit: dynamicOrbit, resetToken: resetToken)
    }
}

// MARK: - Scène

/// Scène : x = est, y = haut (altitude au-dessus du point le plus bas du vol), z = −nord.
private final class RaceBoxChaseCoordinator: NSObject, SCNSceneRendererDelegate {
    static let skyColor = PlatformColor(red: 0.35, green: 0.48, blue: 0.60, alpha: 1)

    let scene = SCNScene()
    let chaseCamera = SCNNode()
    private let aircraft = SCNNode()
    private let modelRoot = SCNNode()
    private let ground = SCNNode()
    private var grid: SCNNode?
    private let trailNode = SCNNode()
    private let headNode = SCNNode()
    private let satelliteNode = SCNNode()
    private let detailNode = SCNNode()

    private let lock = NSLock()
    private var samples: [FlightSample] = []
    private var revision = -1
    private weak var player: AVPlayer?
    private var currentModelURL: URL?
    private var mountingPitch = 15.0
    private var isInverted = false
    /// Orientation de l'avion dans la scène, une par échantillon.
    private var orientations: [simd_quatf] = []
    /// Trajectoire : un nœud par position GPS distincte, interpolée linéairement entre deux nœuds.
    private var knotTimes: [Double] = []
    private var knotPositions: [SIMD3<Float>] = []

    // Repère local : origine = premier échantillon.
    private var originLatitude = 0.0
    private var originLongitude = 0.0
    private var metersPerDegreeLat = 111_320.0
    private var metersPerDegreeLon = 111_320.0

    // Caméra.
    private var needsCameraSnap = true
    private var cameraPosition = SIMD3<Float>.zero
    private var chaseHeading: Float = 0
    private var hasChaseHeading = false
    private var lastChaseUptime: TimeInterval?
    private var lastRenderedTime = -Double.infinity
    private var lastTrailUptime: TimeInterval = 0
    private var lastDetailUptime: TimeInterval = 0
    /// Dernier point (centre, bouts d'aile) de la traînée figée : le segment « tête » le relie à l'avion.
    private var lastTrailTip: (center: SIMD3<Float>, left: SIMD3<Float>, right: SIMD3<Float>)?

    // Rotation manuelle : azimut, élévation, zoom (logarithme de la distance).
    private var orbitYaw: Float = 0
    private var orbitPitch: Float = 0
    private var orbitZoom: Float = 0
    private var isDynamicOrbit = false
    private var lastResetToken = 0
    private static let orbitKey = "cinemaOrbit"
    /// Dernier (azimut, élévation, zoom) enregistré : l'orbite est retrouvée au lancement suivant.
    private var savedOrbit = SIMD3<Float>.zero

    // Imagerie satellite : mosaïque générale + tuiles fines de 800 m autour de l'avion à basse altitude.
    private var satelliteEnabled = true
    private var satelliteCenter: CLLocationCoordinate2D?
    private var satelliteRevision = -1
    private var satelliteTask: Task<Void, Never>?
    private var hasSatelliteTiles = false
    private var detailTask: Task<Void, Never>?
    private var detailTiles: [SIMD2<Int>: SCNNode] = [:]
    private var detailFailures: [SIMD2<Int>: TimeInterval] = [:]
    private var isFetchingDetail = false
    private var detailGeneration = 0
    private var lastDetailCell = SIMD2<Int>(0, 0)

    private static let modelScale: Float = 2
    /// Demi-envergure : 2,1 unités du modèle × l'échelle réelle.
    private static let wingHalfSpan: Float = 4.2
    private static let trailDuration = 40.0
    private static let rungInterval = 0.25
    private static let chaseDistance: Float = 32
    private static let chaseElevation: Float = 14 * .pi / 180
    private static let gridSpacing: Float = 100
    private static let detailCellSide = 800.0
    private static let detailMaxAltitude: Float = 600
    private static let detailMaxTiles = 16
    private static let feetToMeters = 0.3048
    /// Mosaïque satellite : tuiles de 6 km (MapKit ne charge l'imagerie complète que sur de petites emprises).
    private static let satelliteTileSide = 6_000.0
    #if os(macOS)
    private static let satelliteGridSize = 7
    #else
    private static let satelliteGridSize = 5
    #endif

    private static let centerColor = SIMD3<Float>(0xEB, 0x68, 0x34) / 255
    private static let leftColor = SIMD3<Float>(0xE3, 0x49, 0x48) / 255
    private static let rightColor = SIMD3<Float>(0x1B, 0xAF, 0x7A) / 255
    private static let rungColor = SIMD3<Float>(1, 1, 1)

    override init() {
        super.init()
        configureScene()
        if let saved = UserDefaults.standard.array(forKey: Self.orbitKey) as? [Double], saved.count == 3 {
            orbitYaw = Float(saved[0])
            orbitPitch = Float(saved[1])
            orbitZoom = Float(saved[2])
            savedOrbit = SIMD3(orbitYaw, orbitPitch, orbitZoom)
        }
    }

    // MARK: Gestes

    private func clamp(_ value: Float, _ low: Float, _ high: Float) -> Float { min(max(value, low), high) }

    @objc func handlePan(_ recognizer: PlatformPan) {
        let translation = recognizer.translation(in: recognizer.view)
        #if os(macOS)
        let delta = SIMD2<Float>(Float(translation.x), Float(translation.y))
        #else
        let delta = SIMD2<Float>(Float(translation.x), -Float(translation.y))
        #endif
        recognizer.setTranslation(.zero, in: recognizer.view)
        lock.lock()
        defer { lock.unlock() }
        // La caméra suit la souris : vers la droite → côté droit de l'avion, vers le haut → plus haut.
        var yaw = orbitYaw - delta.x * 0.008
        if yaw > .pi { yaw -= 2 * .pi }
        if yaw < -.pi { yaw += 2 * .pi }
        orbitYaw = yaw
        orbitPitch = clamp(orbitPitch + delta.y * 0.006, -0.5, 1.2)
    }

    /// Molette : zoome. Renvoie vrai si l'événement est consommé.
    func handleScroll(_ delta: Float) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        orbitZoom = clamp(orbitZoom - delta, -1.2, 1.5)
        return true
    }

    #if !os(macOS)
    @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        lock.lock()
        orbitZoom = clamp(orbitZoom - log(Float(recognizer.scale)), -1.2, 1.5)
        lock.unlock()
        recognizer.scale = 1
    }
    #endif

    /// Double-clic : retour au cadrage de poursuite.
    @objc func handleReset(_ recognizer: AnyObject) {
        lock.lock()
        orbitYaw = 0
        orbitPitch = 0
        orbitZoom = 0
        lock.unlock()
    }

    // MARK: Configuration (fil principal)

    func configure(
        samples: [FlightSample], revision: Int, player: AVPlayer, modelURL: URL?,
        mountingPitch: Double, isInverted: Bool, showsSatellite: Bool, dynamicOrbit: Bool, resetToken: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        isDynamicOrbit = dynamicOrbit
        if resetToken != lastResetToken {
            lastResetToken = resetToken
            orbitYaw = 0
            orbitPitch = 0
            orbitZoom = 0
        }
        self.player = player
        loadModelIfNeeded(from: modelURL)
        let attitudeChanged = self.mountingPitch != mountingPitch || self.isInverted != isInverted
        self.mountingPitch = mountingPitch
        self.isInverted = isInverted
        let needsRebuild = self.revision != revision
            || self.samples.count != samples.count
            || self.samples.first?.timestamp != samples.first?.timestamp
            || self.samples.last?.timestamp != samples.last?.timestamp
        if needsRebuild {
            self.revision = revision
            self.samples = samples
            rebuildWorld()
        } else if attitudeChanged {
            rebuildOrientations()
        }
        configureSatellite(enabled: showsSatellite)
    }

    private func loadModelIfNeeded(from url: URL?) {
        guard let url, url != currentModelURL, let model = try? AircraftModelLoader.makeNode(from: url) else { return }
        modelRoot.childNodes.forEach { $0.removeFromParentNode() }
        modelRoot.addChildNode(model)
        currentModelURL = url
    }

    /// Trajectoire en mètres, orientations, et emprise de l'imagerie satellite d'un nouveau vol.
    private func rebuildWorld() {
        knotTimes = []
        knotPositions = []
        orientations = []
        trailNode.geometry = nil
        headNode.geometry = nil
        lastTrailTip = nil
        needsCameraSnap = true
        hasChaseHeading = false
        lastChaseUptime = nil
        resetSatellite()
        satelliteCenter = nil
        guard let first = samples.first else { return }

        originLatitude = first.latitude
        originLongitude = first.longitude
        let phi = first.latitude * .pi / 180
        metersPerDegreeLat = 111_132.92 - 559.82 * cos(2 * phi) + 1.175 * cos(4 * phi)
        metersPerDegreeLon = 111_412.84 * cos(phi) - 93.5 * cos(3 * phi)
        let ground = (samples.map(\.altitude).min() ?? 0) * Self.feetToMeters

        // Un nœud par position GPS distincte : l'interpolation lisse les paliers des fixes GPS.
        var previous: (Double, Double, Double)?
        for sample in samples {
            let key = (sample.latitude, sample.longitude, sample.altitude)
            if let previous, previous == key { continue }
            previous = key
            knotTimes.append(sample.elapsed)
            knotPositions.append(Self.scenePosition(sample, frame: self, ground: ground))
        }

        let lats = samples.map(\.latitude), lons = samples.map(\.longitude)
        if let minLat = lats.min(), let maxLat = lats.max(), let minLon = lons.min(), let maxLon = lons.max() {
            // Mosaïque assez large pour que ses bords restent dans le brouillard (≈ 6 km par tuile, soit ≈ 6 m/pixel) ;
            // le nombre de tuiles est borné par la mémoire (1 024 × 1 024 chacune).
            let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
            satelliteCenter = center
            let east = (center.longitude - originLongitude) * metersPerDegreeLon
            let north = (center.latitude - originLatitude) * metersPerDegreeLat
            satelliteNode.simdPosition = SIMD3(Float(east), -0.1, Float(-north))
        }
        rebuildOrientations()
    }

    private static func scenePosition(_ s: FlightSample, frame: RaceBoxChaseCoordinator, ground: Double) -> SIMD3<Float> {
        let east = (s.longitude - frame.originLongitude) * frame.metersPerDegreeLon
        let north = (s.latitude - frame.originLatitude) * frame.metersPerDegreeLat
        return SIMD3(Float(east), Float(s.altitude * feetToMeters - ground), Float(-north))
    }

    private func rebuildOrientations() {
        orientations = samples.map { Self.sceneOrientation(of: $0, mountingPitch: mountingPitch, isInverted: isInverted) }
    }

    // Même convention d'attitude que Aircraft3DView / la chase cam de iABView.
    private static let zUpToYUp = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))

    private static func sceneOrientation(of sample: FlightSample, mountingPitch: Double, isInverted: Bool) -> simd_quatf {
        let raw = simd_quatf(ix: Float(sample.quaternionX), iy: Float(sample.quaternionY),
                             iz: Float(sample.quaternionZ), r: Float(sample.quaternionW))
        let magnitude = simd_length(raw.vector)
        let sensor = magnitude.isFinite && magnitude > 0.000_001
            ? simd_quatf(vector: raw.vector / magnitude)
            : simd_quatf(angle: 0, axis: SIMD3<Float>(1, 0, 0))
        let pitchCorrection = simd_quatf(angle: Float(-mountingPitch * .pi / 180), axis: SIMD3<Float>(1, 0, 0))
        let sensorToAircraftAxes = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        let inversion = simd_quatf(angle: isInverted ? .pi : 0, axis: SIMD3<Float>(0, 1, 0))
        let body = sensor * inversion * sensorToAircraftAxes * pitchCorrection
        return zUpToYUp * body * zUpToYUp.inverse
    }

    private func worldPosition(at time: Double) -> SIMD3<Float> {
        let count = knotTimes.count
        guard count > 0 else { return .zero }
        if time <= knotTimes[0] { return knotPositions[0] }
        if time >= knotTimes[count - 1] { return knotPositions[count - 1] }
        var lower = 0, upper = count - 1
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if knotTimes[middle] <= time { lower = middle } else { upper = middle }
        }
        let fraction = Float((time - knotTimes[lower]) / (knotTimes[upper] - knotTimes[lower]))
        return knotPositions[lower] + (knotPositions[upper] - knotPositions[lower]) * fraction
    }

    // MARK: Rendu

    func renderer(_ renderer: any SCNSceneRenderer, updateAtTime systemTime: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        // Orbite (angle, zoom) enregistrée dès qu'elle change.
        let orbit = SIMD3<Float>(orbitYaw, orbitPitch, orbitZoom)
        if simd_distance(orbit, savedOrbit) > 0.0005 {
            savedOrbit = orbit
            UserDefaults.standard.set([Double(orbit.x), Double(orbit.y), Double(orbit.z)], forKey: Self.orbitKey)
        }
        guard let player, let first = samples.first, let last = samples.last, knotTimes.count > 1,
              orientations.count == samples.count else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        let t = min(max(seconds, first.elapsed), last.elapsed)

        // Échantillons encadrant l'instant : attitude interpolée.
        var low = 0, high = samples.count - 1
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].elapsed < t { low = mid + 1 } else { high = mid }
        }
        let a = max(low - 1, 0)
        let span = samples[low].elapsed - samples[a].elapsed
        let f = span > 1e-6 ? Float(min(max((t - samples[a].elapsed) / span, 0), 1)) : 0
        let orientation = simd_slerp(orientations[a], orientations[low], f)

        let position = worldPosition(at: t)
        let velocity = worldPosition(at: t + 0.5) - worldPosition(at: t - 0.5)

        // Curseur déplacé : la caméra se recale au lieu de traverser la scène.
        if abs(t - lastRenderedTime) > 0.5 { needsCameraSnap = true }
        lastRenderedTime = t

        let now = ProcessInfo.processInfo.systemUptime
        // Traînées figées recalculées à 10 Hz ; la tête suit l'avion à chaque image.
        if now - lastTrailUptime > 0.1 {
            lastTrailUptime = now
            rebuildTrails(upTo: low, time: t)
        }

        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        aircraft.simdOrientation = orientation
        updateChase(position: position, velocity: velocity, time: t)
        updateTrailHead(position: position, orientation: orientation)
        SCNTransaction.commit()

        if now - lastDetailUptime > 0.5 {
            lastDetailUptime = now
            DispatchQueue.main.async { [weak self] in self?.updateDetailTiles(around: position) }
        }
    }

    /// Place l'avion, suit sa route sol avec une caméra lissée sans roulis.
    private func updateChase(position: SIMD3<Float>, velocity: SIMD3<Float>, time: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = Float(min(0.25, max(0, now - (lastChaseUptime ?? now))))
        lastChaseUptime = now

        aircraft.simdPosition = position
        // Le sol suit l'avion par pas de 100 m : la grille paraît infinie.
        ground.simdPosition = SIMD3(
            (position.x / Self.gridSpacing).rounded() * Self.gridSpacing, -0.05,
            (position.z / Self.gridSpacing).rounded() * Self.gridSpacing)

        // Cap de poursuite : route sol lissée (la caméra reste derrière la trajectoire, pas derrière le nez).
        if simd_length(SIMD2(velocity.x, velocity.z)) > 5 {
            let target = atan2(velocity.x, -velocity.z)
            if hasChaseHeading, !needsCameraSnap {
                var delta = (target - chaseHeading).truncatingRemainder(dividingBy: 2 * .pi)
                if delta > .pi { delta -= 2 * .pi }
                if delta < -.pi { delta += 2 * .pi }
                chaseHeading += delta * (1 - exp(-dt / 1.0))
            } else {
                chaseHeading = target
            }
            hasChaseHeading = true
        }
        // Orbite dynamique : plans successifs dérivés du temps du vol (déterministes, même après un saut).
        let shot = isDynamicOrbit ? Self.dynamicShot(at: time) : (yaw: 0, pitch: 0, zoom: 0)
        let azimuth = chaseHeading + orbitYaw + shot.yaw
        let elevation = min(max(Self.chaseElevation + orbitPitch + shot.pitch, -0.2), 1.35)
        let back = SIMD3(-sin(azimuth) * cos(elevation), sin(elevation), cos(azimuth) * cos(elevation))
        var desired = position + back * Self.chaseDistance * exp(orbitZoom + shot.zoom)
        desired.y = max(desired.y, 2)   // jamais sous le sol
        if needsCameraSnap || simd_distance(desired, cameraPosition) > 120 {
            cameraPosition = desired
            needsCameraSnap = false
        } else {
            cameraPosition += (desired - cameraPosition) * (1 - exp(-dt / 0.5))
        }
        chaseCamera.simdPosition = cameraPosition
        chaseCamera.simdLook(at: position, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
    }

    // MARK: Orbite dynamique

    /// Plans de cinéma : azimut de départ (rad), vitesse de rotation (rad/s), élévation (rad), zoom (log de la distance).
    private static let shots: [(yaw: Float, rate: Float, pitch: Float, zoom: Float)] = [
        (0.0, 0.10, 0.10, 0.0), (2.4, -0.12, 0.35, -0.2), (-1.2, 0.15, -0.05, -0.35),
        (3.1, 0.08, 0.60, 0.2), (1.2, -0.10, 0.20, -0.5), (-2.2, 0.12, 0.45, 0.0),
    ]
    private static let shotDuration = 10.0
    private static let shotBlend = 2.5

    private static func shot(_ index: Int, local: Double) -> (yaw: Float, pitch: Float, zoom: Float) {
        let count = shots.count
        let s = shots[((index % count) + count) % count]
        return (s.yaw + s.rate * Float(local), s.pitch, s.zoom)
    }

    /// Plan courant, fondu avec le précédent (qui continue sa rotation) au début de chaque plan pour éviter les à-coups.
    private static func dynamicShot(at time: Double) -> (yaw: Float, pitch: Float, zoom: Float) {
        let index = Int((time / shotDuration).rounded(.down))
        let local = time - Double(index) * shotDuration
        let current = shot(index, local: local)
        guard local < shotBlend else { return current }
        let previous = shot(index - 1, local: local + shotDuration)
        let x = Float(local / shotBlend)
        let w = x * x * (3 - 2 * x)
        return (previous.yaw + (current.yaw - previous.yaw) * w,
                previous.pitch + (current.pitch - previous.pitch) * w,
                previous.zoom + (current.zoom - previous.zoom) * w)
    }

    // MARK: Traînées

    /// Segments à couleur par sommet (alpha = fondu avec l'âge) ; sans éclairage ni écriture de profondeur.
    private static func lineGeometry(_ vertices: [SCNVector3], _ colors: [Float]) -> SCNGeometry? {
        guard vertices.count > 1 else { return nil }
        let colorSource = SCNGeometrySource(
            data: colors.withUnsafeBytes { Data($0) }, semantic: .color, vectorCount: vertices.count,
            usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0, dataStride: MemoryLayout<Float>.size * 4)
        let element = SCNGeometryElement(indices: vertices.indices.map(Int32.init), primitiveType: .line)
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices), colorSource], elements: [element])
        geometry.firstMaterial?.lightingModel = .constant
        geometry.firstMaterial?.isDoubleSided = true
        geometry.firstMaterial?.writesToDepthBuffer = false
        return geometry
    }

    /// Traînée du centre (orange), des bouts d'aile gauche (rouge) et droit (vert), et un segment entre les bouts
    /// d'aile à chaque multiple de 0,25 s du temps du vol (ancrés au temps : ils ne glissent pas avec la fenêtre).
    private func rebuildTrails(upTo upper: Int, time t: Double) {
        var start = upper
        while start > 0, samples[start - 1].elapsed > t - Self.trailDuration { start -= 1 }
        guard upper - start >= 2 else {
            trailNode.geometry = nil
            lastTrailTip = nil
            return
        }
        var vertices: [SCNVector3] = []
        var colors: [Float] = []
        func segment(_ from: SIMD3<Float>, _ to: SIMD3<Float>, _ color: SIMD3<Float>, _ alpha: Float) {
            vertices += [SCNVector3(from), SCNVector3(to)]
            colors += [color.x, color.y, color.z, alpha, color.x, color.y, color.z, alpha]
        }
        // Au plus ≈ 300 points de ligne sur la fenêtre, quelle que soit la cadence du vol.
        let stride = max(1, (upper - start) / 300)
        var previous: (center: SIMD3<Float>, left: SIMD3<Float>, right: SIMD3<Float>)?
        for k in start..<upper {
            let sample = samples[k]
            let isRung = k == start
                || Int((sample.elapsed / Self.rungInterval).rounded(.down))
                    != Int((samples[k - 1].elapsed / Self.rungInterval).rounded(.down))
            let isLinePoint = (k - start) % stride == 0 || k == upper - 1
            guard isRung || isLinePoint else { continue }
            let center = worldPosition(at: sample.elapsed)
            let wing = orientations[k].act(SIMD3<Float>(1, 0, 0)) * Self.wingHalfSpan
            let tip = (center: center, left: center - wing, right: center + wing)
            let alpha = Float(max(0, 1 - (t - sample.elapsed) / Self.trailDuration))
            if isRung { segment(tip.left, tip.right, Self.rungColor, alpha * 0.7) }
            if isLinePoint {
                if let previous {
                    segment(previous.center, tip.center, Self.centerColor, alpha)
                    segment(previous.left, tip.left, Self.leftColor, alpha)
                    segment(previous.right, tip.right, Self.rightColor, alpha)
                }
                previous = tip
            }
        }
        lastTrailTip = previous
        trailNode.geometry = Self.lineGeometry(vertices, colors)
    }

    /// Relie la traînée figée à la position actuelle de l'avion (rafraîchi à chaque image).
    private func updateTrailHead(position: SIMD3<Float>, orientation: simd_quatf) {
        guard let last = lastTrailTip else {
            headNode.geometry = nil
            return
        }
        let wing = orientation.act(SIMD3<Float>(1, 0, 0)) * Self.wingHalfSpan
        var vertices: [SCNVector3] = []
        var colors: [Float] = []
        for (from, to, color) in [(last.center, position, Self.centerColor),
                                  (last.left, position - wing, Self.leftColor),
                                  (last.right, position + wing, Self.rightColor)] {
            vertices += [SCNVector3(from), SCNVector3(to)]
            colors += [color.x, color.y, color.z, 1, color.x, color.y, color.z, 1]
        }
        headNode.geometry = Self.lineGeometry(vertices, colors)
    }

    // MARK: Imagerie satellite

    private func configureSatellite(enabled: Bool) {
        satelliteEnabled = enabled
        if enabled, satelliteRevision != revision, satelliteCenter != nil { startSatellite() }
        satelliteNode.isHidden = !(enabled && hasSatelliteTiles)
        detailNode.isHidden = !enabled
        // La grille ne sert que sans imagerie.
        grid?.isHidden = enabled && hasSatelliteTiles
    }

    private func resetSatellite() {
        satelliteTask?.cancel()
        detailTask?.cancel()
        detailGeneration += 1
        satelliteRevision = -1
        hasSatelliteTiles = false
        isFetchingDetail = false
        detailTiles.removeAll()
        detailFailures.removeAll()
        satelliteNode.childNodes.forEach { $0.removeFromParentNode() }
        detailNode.childNodes.forEach { $0.removeFromParentNode() }
    }

    private static func tileMaterial(_ image: PlatformImage) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.diffuse.contents = image
        material.diffuse.mipFilter = .linear
        material.diffuse.minificationFilter = .linear
        material.diffuse.magnificationFilter = .linear
        material.diffuse.maxAnisotropy = 8
        material.diffuse.wrapS = .clamp
        material.diffuse.wrapT = .clamp
        return material
    }

    /// Mosaïque de petits instantanés (MapKit ne charge l'imagerie complète que sur de petites emprises),
    /// du centre vers l'extérieur, pour que le sol soit texturé jusqu'à l'horizon.
    private func startSatellite() {
        guard let center = satelliteCenter else { return }
        satelliteRevision = revision
        let requestedRevision = revision
        let latitudeScale = metersPerDegreeLat, longitudeScale = metersPerDegreeLon
        let gridSize = Self.satelliteGridSize
        let tileSide = Self.satelliteTileSide
        // Tuiles de la grille géographique fixe (réutilisables d'un vol à l'autre, cache disque),
        // avec leur décalage est/nord en mètres par rapport au centre, du plus proche au plus lointain.
        var offsets = SatelliteTileCache.mosaicTiles(around: center, side: tileSide, gridSize: gridSize).map { tile in
            (
                coordinate: tile,
                east: (tile.longitude - center.longitude) * longitudeScale,
                north: (tile.latitude - center.latitude) * latitudeScale
            )
        }
        offsets.sort { hypot($0.east, $0.north) < hypot($1.east, $1.north) }

        satelliteTask = Task { @MainActor [weak self] in
            for offset in offsets {
                if Task.isCancelled { return }
                // Une tuile qui échoue laisse un trou sans bloquer les suivantes.
                guard let image = await SatelliteTileCache.image(center: offset.coordinate, side: tileSide, pixels: 1_024),
                      !Task.isCancelled, let self, self.revision == requestedRevision else { continue }
                let plane = SCNPlane(width: tileSide, height: tileSide)
                plane.materials = [Self.tileMaterial(image)]
                let tile = SCNNode(geometry: plane)
                tile.renderingOrder = -2
                tile.simdPosition = SIMD3(Float(offset.east), Float(offset.north), 0)
                self.satelliteNode.addChildNode(tile)
                self.hasSatelliteTiles = true
                self.satelliteNode.isHidden = !self.satelliteEnabled
                self.grid?.isHidden = self.satelliteEnabled
            }
        }
    }

    /// À basse altitude : tuiles 3 × 3 de 800 m autour de l'avion (≈ 0,8 m/pixel) par-dessus la mosaïque générale.
    private func updateDetailTiles(around position: SIMD3<Float>) {
        guard satelliteEnabled, satelliteCenter != nil, !isFetchingDetail,
              position.y < Self.detailMaxAltitude else { return }
        let side = Self.detailCellSide
        let originLatitude = originLatitude, originLongitude = originLongitude
        let latitudeScale = metersPerDegreeLat, longitudeScale = metersPerDegreeLon
        // Tuiles de la grille géographique fixe (réutilisables d'un vol à l'autre, cache disque).
        let aircraft = CLLocationCoordinate2D(
            latitude: originLatitude + Double(-position.z) / latitudeScale,
            longitude: originLongitude + Double(position.x) / longitudeScale
        )
        let center = SatelliteTileCache.cell(around: aircraft, columnOffset: 0, rowOffset: 0, side: side).key
        lastDetailCell = center
        let now = ProcessInfo.processInfo.systemUptime
        var cells: [(key: SIMD2<Int>, coordinate: CLLocationCoordinate2D, east: Double, north: Double)] = []
        for dx in -1...1 {
            for dy in -1...1 {
                let cell = SatelliteTileCache.cell(around: aircraft, columnOffset: dx, rowOffset: dy, side: side)
                if detailTiles[cell.key] != nil { continue }
                if let failed = detailFailures[cell.key], now - failed < 30 { continue }
                cells.append((
                    cell.key, cell.center,
                    (cell.center.longitude - originLongitude) * longitudeScale,
                    (cell.center.latitude - originLatitude) * latitudeScale
                ))
            }
        }
        guard !cells.isEmpty else { return }
        cells.sort { abs($0.key.x - center.x) + abs($0.key.y - center.y) < abs($1.key.x - center.x) + abs($1.key.y - center.y) }
        isFetchingDetail = true
        let generation = detailGeneration
        detailNode.simdPosition = SIMD3(0, -0.05, 0)
        detailTask = Task { @MainActor [weak self] in
            for cell in cells {
                if Task.isCancelled { return }
                let image = await SatelliteTileCache.image(center: cell.coordinate, side: side, pixels: 1_024)
                guard !Task.isCancelled, let self, self.detailGeneration == generation else { return }
                guard let image else {
                    self.detailFailures[cell.key] = ProcessInfo.processInfo.systemUptime
                    continue
                }
                let plane = SCNPlane(width: side, height: side)
                let material = Self.tileMaterial(image)
                // Par-dessus la mosaïque, sans test de profondeur : pas de scintillement au loin.
                material.readsFromDepthBuffer = false
                material.writesToDepthBuffer = false
                plane.materials = [material]
                let tile = SCNNode(geometry: plane)
                tile.renderingOrder = -1
                tile.simdPosition = SIMD3(Float(cell.east), Float(cell.north), 0)
                self.detailNode.addChildNode(tile)
                self.detailTiles[cell.key] = tile
                self.detailFailures[cell.key] = nil
                // Garde les tuiles les plus proches de l'avion pour borner la mémoire.
                while self.detailTiles.count > Self.detailMaxTiles {
                    guard let farthest = self.detailTiles.keys.max(by: {
                        abs($0.x - self.lastDetailCell.x) + abs($0.y - self.lastDetailCell.y)
                            < abs($1.x - self.lastDetailCell.x) + abs($1.y - self.lastDetailCell.y)
                    }) else { break }
                    self.detailTiles[farthest]?.removeFromParentNode()
                    self.detailTiles[farthest] = nil
                }
            }
            self?.isFetchingDetail = false
        }
    }

    // MARK: Scène

    private func configureScene() {
        // Même ciel dégradé que la chase cam (layout 2), plus clair vers l'horizon.
        scene.background.contents = ChaseCamSky.image ?? Self.skyColor
        // Le sol se fond dans la teinte de l'horizon au loin : un horizon net, à la bonne hauteur.
        scene.fogColor = ChaseCamSky.horizonColor
        scene.fogStartDistance = 9_000
        scene.fogEndDistance = 50_000

        // Le modèle (après AircraftModelLoader) a le nez vers +Y et le dessus vers +Z : −90° autour de X
        // l'amène nez vers −Z, dessus vers +Y.
        modelRoot.simdOrientation = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        aircraft.simdScale = SIMD3<Float>(repeating: Self.modelScale)
        aircraft.addChildNode(modelRoot)
        scene.rootNode.addChildNode(aircraft)

        configureGround()
        for node in [satelliteNode, detailNode] {
            node.eulerAngles.x = -.pi / 2   // à plat : x local = est, y local = nord
            node.isHidden = true
            scene.rootNode.addChildNode(node)
        }
        scene.rootNode.addChildNode(trailNode)
        scene.rootNode.addChildNode(headNode)

        let camera = SCNCamera()
        camera.fieldOfView = 55
        camera.zNear = 1
        camera.zFar = 80_000
        chaseCamera.camera = camera
        scene.rootNode.addChildNode(chaseCamera)
        scene.rootNode.addChildNode(makeLights())
    }

    /// Sol : plan sombre et grille de 100 m, recentrés sur l'avion.
    private func configureGround() {
        let plane = SCNPlane(width: 160_000, height: 160_000)
        plane.firstMaterial?.diffuse.contents = PlatformColor(red: 0.294, green: 0.353, blue: 0.235, alpha: 1)
        plane.firstMaterial?.lightingModel = .constant
        plane.firstMaterial?.isDoubleSided = true
        let floor = SCNNode(geometry: plane)
        floor.eulerAngles.x = -.pi / 2
        // Sous l'imagerie satellite (à y = −0,1 m) : il ne sert que de fond au-delà de la mosaïque.
        floor.simdPosition = SIMD3(0, -1.5, 0)
        ground.addChildNode(floor)
        let half: Float = 2_500
        var vertices: [SCNVector3] = []
        var line = -half
        while line <= half {
            vertices += [SCNVector3(line, 0.02, -half), SCNVector3(line, 0.02, half),
                         SCNVector3(-half, 0.02, line), SCNVector3(half, 0.02, line)]
            line += Self.gridSpacing
        }
        let element = SCNGeometryElement(indices: vertices.indices.map(Int32.init), primitiveType: .line)
        let gridGeometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)], elements: [element])
        gridGeometry.firstMaterial?.diffuse.contents = PlatformColor(red: 0.435, green: 0.502, blue: 0.349, alpha: 1)
        gridGeometry.firstMaterial?.lightingModel = .constant
        let gridNode = SCNNode(geometry: gridGeometry)
        ground.addChildNode(gridNode)
        grid = gridNode
        scene.rootNode.addChildNode(ground)
    }

    private func makeLights() -> SCNNode {
        let root = SCNNode()
        let sun = SCNLight()
        sun.type = .directional
        sun.intensity = 1_650
        let sunNode = SCNNode()
        sunNode.light = sun
        sunNode.eulerAngles = SCNVector3(-0.75, 0.65, -0.25)
        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 520
        fill.color = PlatformColor(red: 0.72, green: 0.82, blue: 1, alpha: 1)
        let fillNode = SCNNode()
        fillNode.light = fill
        fillNode.eulerAngles = SCNVector3(0.45, -1.05, 0.35)
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 260
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        [sunNode, fillNode, ambientNode].forEach(root.addChildNode)
        return root
    }
}
