import AVFoundation
import CoreVideo
import Metal
import SceneKit
import SwiftUI
#if os(macOS)
import AppKit
private typealias PlatformViewRepresentable = NSViewRepresentable
#else
import UIKit
private typealias PlatformViewRepresentable = UIViewRepresentable
#endif

/// Mode de projection de la vidéo 360°. Les modes « fisheye » et « petite planète » éloignent la
/// caméra du centre de la sphère (projection stéréographique quand elle touche la paroi) ; le mode
/// à plat affiche l'image équirectangulaire brute.
enum Video360Projection: String, CaseIterable, Identifiable {
    case standard
    case fisheye
    case littlePlanet
    case flat

    static let storageKey = "video360Projection"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "Standard (rectiligne)"
        case .fisheye: "Fisheye"
        case .littlePlanet: "Petite planète"
        case .flat: "Équirectangulaire à plat"
        }
    }

    /// Recul de la caméra par rapport au centre de la sphère (rayon 10).
    var cameraOffset: CGFloat {
        switch self {
        case .standard, .flat: 0
        case .fisheye: 5
        case .littlePlanet: 9.3
        }
    }

    var defaultFieldOfView: CGFloat {
        switch self {
        case .standard, .flat: 100
        case .fisheye: 110
        case .littlePlanet: 120
        }
    }
}

/// Orientation et champ de vision de la caméra 360° (degrés) ; enregistrés dans l'ABV quand la vue est verrouillée.
struct Video360CameraState: Equatable, Codable, Sendable {
    var yaw = 0.0
    var pitch = 0.0
    var fieldOfView = Double(Video360Projection.standard.defaultFieldOfView)
}

/// Position de caméra à appliquer : rejouée chaque fois que `revision` change.
struct Video360CameraRestore: Equatable {
    var state: Video360CameraState
    var revision: Int
}

/// Lecture de `video360.mp4` (équirectangulaire) projetée sur l'intérieur d'une sphère SceneKit.
/// Glisser oriente la caméra ; molette, pincement ou trackpad règlent le champ de vision ;
/// double-clic (double-tap) revient à la vue initiale.
struct Video360View: PlatformViewRepresentable {
    let player: AVPlayer
    /// Lacet de départ en degrés (180 pour regarder vers l'avant de l'avion).
    var initialYaw: CGFloat = 0
    /// Décalage ajouté à l'orientation choisie à la souris (suivi dynamique).
    var dynamicOffset: Video360Offset = .zero
    /// Orientation imposée par un preset : appliquée chaque fois que `revision` change.
    var yawPreset: Video360YawPreset?
    var projection: Video360Projection = .fisheye
    /// Appelé quand le champ de vision change (molette, pincement, réinitialisation).
    var onFieldOfViewChange: (CGFloat) -> Void = { _ in }
    /// Position de caméra imposée : appliquée chaque fois que `revision` change (et à la création de la vue).
    var cameraRestore: Video360CameraRestore?
    /// Appelé à chaque changement de lacet, tangage ou champ de vision (HUD conforme à l'image).
    var onCameraChange: (Video360CameraState) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(initialYaw: initialYaw, presetRevision: yawPreset?.revision ?? 0)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> SCNView {
        let view = Video360SCNView()
        view.coordinator = context.coordinator
        configure(view, context: context)
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        context.coordinator.onFieldOfViewChange = onFieldOfViewChange
        context.coordinator.onCameraChange = onCameraChange
        context.coordinator.apply(yawPreset)
        context.coordinator.setProjection(projection)
        context.coordinator.apply(cameraRestore)
        context.coordinator.setPlayer(player)
        context.coordinator.setDynamicOffset(dynamicOffset)
    }
    #else
    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        configure(view, context: context)
        context.coordinator.installGestures(on: view)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.onFieldOfViewChange = onFieldOfViewChange
        context.coordinator.onCameraChange = onCameraChange
        context.coordinator.apply(yawPreset)
        context.coordinator.setProjection(projection)
        context.coordinator.apply(cameraRestore)
        context.coordinator.setPlayer(player)
        context.coordinator.setDynamicOffset(dynamicOffset)
    }
    #endif

    private func configure(_ view: SCNView, context: Context) {
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.cameraNode
        view.backgroundColor = .black
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .none
        view.preferredFramesPerSecond = 30
        context.coordinator.view = view
        // La texture vidéo n'est rafraîchie que lorsque SceneKit redessine.
        view.rendersContinuously = true
        view.isPlaying = true
        context.coordinator.onFieldOfViewChange = onFieldOfViewChange
        context.coordinator.onCameraChange = onCameraChange
        context.coordinator.setProjection(projection)
        context.coordinator.apply(cameraRestore)
        context.coordinator.setPlayer(player)
        context.coordinator.setDynamicOffset(dynamicOffset)
    }

    @MainActor
    final class Coordinator: NSObject {
        static let defaultFieldOfView: CGFloat = Video360Projection.standard.defaultFieldOfView
        private static let fieldOfViewRange: ClosedRange<CGFloat> = 25...120

        let scene = SCNScene()
        let cameraNode = SCNNode()
        private let yawNode = SCNNode()
        /// Porte le décalage dynamique, séparé de l'orientation manuelle pour pouvoir l'animer seul.
        private let dynamicNode = SCNNode()
        private let sphereMaterial = SCNMaterial()
        private let flatMaterial = SCNMaterial()
        private let sphereNode = SCNNode()
        private let flatNode = SCNNode()
        private var projection = Video360Projection.standard
        private weak var player: AVPlayer?
        weak var view: SCNView?
        private var textureFeeder: Video360TextureFeeder?

        /// Angles en degrés : lacet autour de la verticale, tangage borné à ±89°.
        private let initialYaw: CGFloat
        private var yaw: CGFloat
        private var dynamicOffset = Video360Offset.zero
        private var pitch: CGFloat = 0
        private(set) var fieldOfView = Coordinator.defaultFieldOfView
        var onFieldOfViewChange: (CGFloat) -> Void = { _ in }
        var onCameraChange: (Video360CameraState) -> Void = { _ in }
        /// Dernière position imposée appliquée (-1 : aucune).
        private var restoreRevision = -1
        #if os(iOS)
        private var pinchStartFieldOfView = Coordinator.defaultFieldOfView
        #endif

        /// Dernier preset appliqué : un preset demandé avant la création de la vue n'est pas rejoué.
        private var presetRevision: Int

        init(initialYaw: CGFloat, presetRevision: Int) {
            self.initialYaw = initialYaw
            self.yaw = initialYaw
            self.presetRevision = presetRevision
            super.init()
            let sphere = SCNSphere(radius: 10)
            sphere.segmentCount = 56
            // Vue depuis l'intérieur : on dessine les faces arrière, et on retourne la texture
            // horizontalement pour qu'elle ne soit pas vue en miroir.
            sphereMaterial.cullMode = .front
            sphereMaterial.lightingModel = .constant
            sphereMaterial.diffuse.wrapS = .repeat
            sphereMaterial.diffuse.contentsTransform = SCNMatrix4MakeScale(-1, 1, 1)
            sphere.firstMaterial = sphereMaterial
            sphereNode.geometry = sphere
            scene.rootNode.addChildNode(sphereNode)

            // Mode à plat : plan 2:1 vu de face par une caméra orthographique (non retourné).
            flatMaterial.lightingModel = .constant
            flatMaterial.isDoubleSided = true
            let plane = SCNPlane(width: 20, height: 10)
            plane.firstMaterial = flatMaterial
            flatNode.geometry = plane
            flatNode.position = SCNVector3(0, 0, -20)
            flatNode.isHidden = true
            cameraNode.addChildNode(flatNode)

            let camera = SCNCamera()
            camera.zNear = 0.1
            camera.zFar = 50
            camera.fieldOfView = fieldOfView
            // Le champ de vision est toujours horizontal (par défaut SceneKit le mesure à la verticale, ce qui
            // donnait une vue plus étroite en mode « standard » qu'après un changement de projection).
            camera.projectionDirection = .horizontal
            cameraNode.camera = camera
            // Nœuds imbriqués pour que lacet, tangage et décalage dynamique ne se mélangent pas.
            dynamicNode.addChildNode(cameraNode)
            yawNode.addChildNode(dynamicNode)
            scene.rootNode.addChildNode(yawNode)
            applyOrientation()
            textureFeeder = Video360TextureFeeder(materials: [sphereMaterial, flatMaterial], dynamicNode: dynamicNode)
        }

        func setPlayer(_ player: AVPlayer) {
            guard self.player !== player else { return }
            self.player = player
            // Les images arrivent par `AVPlayerItemVideoOutput` en texture Metal, sans recopie par SceneKit.
            textureFeeder?.setPlayer(player)
            view?.delegate = textureFeeder
            matchRenderRate(to: player)
        }

        /// Cadence de rendu calée sur celle de la vidéo : 30 i/s sur une vidéo 60 i/s sauterait une image sur deux.
        private func matchRenderRate(to player: AVPlayer) {
            guard let track = player.currentItem?.asset.tracks(withMediaType: .video).first else { return }
            let rate = Int(track.nominalFrameRate.rounded())
            guard rate > 0 else { return }
            view?.preferredFramesPerSecond = min(60, max(24, rate))
        }

        /// Déplacement du pointeur en points ; le nombre de degrés par point suit le champ de vision
        /// pour que l'image reste « sous le doigt » quel que soit le zoom.
        func rotate(byX deltaX: CGFloat, y deltaY: CGFloat, viewHeight: CGFloat) {
            guard projection != .flat else { return }
            let degreesPerPoint = fieldOfView / max(viewHeight, 1)
            yaw += deltaX * degreesPerPoint
            pitch = min(89, max(-89, pitch + deltaY * degreesPerPoint))
            applyOrientation()
        }

        /// Les échantillons arrivent à ~15 Hz : le lissage vers cette cible se fait à chaque image de rendu
        /// (voir `Video360TextureFeeder`), sans relancer d'animation SceneKit à chaque échantillon.
        func setDynamicOffset(_ offset: Video360Offset) {
            guard offset != dynamicOffset else { return }
            dynamicOffset = offset
            textureFeeder?.setTarget(offset)
        }

        func setProjection(_ newProjection: Video360Projection) {
            guard newProjection != projection else { return }
            projection = newProjection
            let isFlat = newProjection == .flat
            sphereNode.isHidden = isFlat
            flatNode.isHidden = !isFlat
            guard let camera = cameraNode.camera else { return }
            camera.usesOrthographicProjection = isFlat
            camera.projectionDirection = .horizontal
            // Largeur visible de 20 unités (demi-largeur 10) : l'image 2:1 tient toujours en largeur.
            camera.orthographicScale = 10
            // Le pivot recule la caméra le long de sa propre direction de visée, tangage compris.
            cameraNode.pivot = SCNMatrix4MakeTranslation(0, 0, .init(-newProjection.cameraOffset))
            if isFlat {
                yaw = initialYaw
                pitch = 0
                applyOrientation()
            } else {
                setFieldOfView(newProjection.defaultFieldOfView)
            }
        }

        func setFieldOfView(_ value: CGFloat) {
            // Le mode à plat n'a pas de champ de vision : molette et pincement sont sans effet.
            guard projection != .flat else { return }
            fieldOfView = min(Self.fieldOfViewRange.upperBound, max(Self.fieldOfViewRange.lowerBound, value))
            cameraNode.camera?.fieldOfView = fieldOfView
            onFieldOfViewChange(fieldOfView)
            notifyCameraChange()
        }

        /// Impose lacet, tangage et champ de vision (position enregistrée dans l'ABV).
        func apply(_ restore: Video360CameraRestore?) {
            guard let restore, restore.revision != restoreRevision else { return }
            restoreRevision = restore.revision
            yaw = CGFloat(restore.state.yaw)
            pitch = min(89, max(-89, CGFloat(restore.state.pitch)))
            setFieldOfView(CGFloat(restore.state.fieldOfView))
            applyOrientation()
        }

        /// Prévient le HUD, hors de la passe SwiftUI en cours (la vue peut être mise à jour pendant un rendu).
        private func notifyCameraChange() {
            let state = Video360CameraState(yaw: Double(yaw), pitch: Double(pitch), fieldOfView: Double(fieldOfView))
            DispatchQueue.main.async { [weak self] in self?.onCameraChange(state) }
        }

        func apply(_ preset: Video360YawPreset?) {
            guard let preset, preset.revision != presetRevision else { return }
            presetRevision = preset.revision
            if preset.recenters {
                // Retour à l'orientation par défaut de la caméra 360° (angle équivalent le plus proche).
                yaw = initialYaw + 360 * ((yaw - initialYaw) / 360).rounded()
                pitch = 0
                setFieldOfView(projection.defaultFieldOfView)
                SCNTransaction.begin()
                SCNTransaction.animationDuration = 0.4
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                applyOrientation()
                SCNTransaction.commit()
                return
            }
            // Angle équivalent le plus proche : l'animation prend le chemin court même après plusieurs tours.
            yaw = preset.yaw + 360 * ((yaw - preset.yaw) / 360).rounded()
            pitch = 0
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.4
            SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            applyOrientation()
            SCNTransaction.commit()
        }

        func reset() {
            yaw = initialYaw
            pitch = 0
            setFieldOfView(projection.defaultFieldOfView)
            applyOrientation()
        }

        private func applyOrientation() {
            yawNode.eulerAngles = SCNVector3(0, yaw * .pi / 180, 0)
            cameraNode.eulerAngles = SCNVector3(pitch * .pi / 180, 0, 0)
            notifyCameraChange()
        }

        #if os(iOS)
        func installGestures(on view: SCNView) {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            view.addGestureRecognizer(doubleTap)
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let translation = gesture.translation(in: view)
            rotate(byX: translation.x, y: translation.y, viewHeight: view.bounds.height)
            gesture.setTranslation(.zero, in: view)
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began {
                pinchStartFieldOfView = fieldOfView
            }
            setFieldOfView(pinchStartFieldOfView / max(gesture.scale, 0.01))
        }

        @objc private func handleDoubleTap() {
            reset()
        }
        #endif
    }
}

/// Source d'images partagée par toutes les vues 360° d'un même lecteur : un seul
/// `AVPlayerItemVideoOutput`, donc une seule copie de buffer par image même quand deux vues
/// (avant / arrière) affichent la même vidéo.
private final class Video360FrameSource: @unchecked Sendable {
    private static let sources = NSMapTable<AVPlayer, Video360FrameSource>.weakToWeakObjects()
    private static let registryLock = NSLock()

    static func shared(for player: AVPlayer) -> Video360FrameSource {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let source = sources.object(forKey: player) { return source }
        let source = Video360FrameSource(player: player)
        sources.setObject(source, forKey: player)
        return source
    }

    private let lock = NSLock()
    private var output: AVPlayerItemVideoOutput?
    private var attachedItem: AVPlayerItem?
    private var itemObservation: NSKeyValueObservation?
    private var latestBuffer: CVPixelBuffer?
    private var dualFisheye = false

    /// Vrai quand les images sont deux fisheyes côte à côte (lecture directe des .insv).
    var isDualFisheye: Bool {
        lock.lock()
        defer { lock.unlock() }
        return dualFisheye
    }

    private init(player: AVPlayer) {
        // Le lecteur 360° change d'élément à chaque ouverture de vol.
        itemObservation = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            self?.attach(to: player.currentItem)
        }
    }

    deinit {
        attach(to: nil)
    }

    private func attach(to item: AVPlayerItem?) {
        lock.lock()
        defer { lock.unlock() }
        guard item !== attachedItem else { return }
        if let attachedItem, let output {
            attachedItem.remove(output)
        }
        attachedItem = item
        dualFisheye = item is Video360DualFisheyeItem
        output = nil
        latestBuffer = nil
        guard let item else { return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        item.add(output)
        self.output = output
    }

    /// Dernière image décodée : la première vue qui l'interroge la copie, les suivantes la réutilisent.
    func currentBuffer() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let output else { return nil }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: itemTime),
           let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            latestBuffer = buffer
        }
        return latestBuffer
    }
}

/// Alimente la sphère en images : chaque rendu SceneKit récupère la dernière image décodée
/// (BGRA compatible Metal) et l'expose comme texture Metal sans copie.
private final class Video360TextureFeeder: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let materials: [SCNMaterial]
    private let dynamicNode: SCNNode
    private let lock = NSLock()
    /// Décalage visé (écrit par le fil principal) et décalage affiché, lissé image par image.
    private var targetOffset = Video360Offset.zero
    private var shownOffset = Video360Offset.zero
    private var lastUpdateTime: TimeInterval?
    /// Constante de temps du lissage : absorbe les à-coups à 15 Hz sans donner une impression de retard.
    private let smoothingTime = 0.18
    private var source: Video360FrameSource?
    private var textureCache: CVMetalTextureCache?
    /// Image déjà transformée en texture : évite de la recréer quand la vidéo n'a pas avancé.
    private var lastTexturedBuffer: CVPixelBuffer?
    /// Les dernières textures restent référencées : le GPU peut encore lire l'image précédente.
    private var recentTextures: [CVMetalTexture] = []
    private var fisheyeConverter: DualFisheyeConverter?

    init(materials: [SCNMaterial], dynamicNode: SCNNode) {
        self.materials = materials
        self.dynamicNode = dynamicNode
        super.init()
    }

    func setPlayer(_ player: AVPlayer) {
        lock.lock()
        source = Video360FrameSource.shared(for: player)
        lastTexturedBuffer = nil
        lock.unlock()
    }

    func setTarget(_ offset: Video360Offset) {
        lock.lock()
        targetOffset = offset
        lock.unlock()
    }

    private func smoothDynamicOffset(at time: TimeInterval) {
        lock.lock()
        let target = targetOffset
        lock.unlock()
        let delta = lastUpdateTime.map { min(0.1, max(0, time - $0)) } ?? 0
        lastUpdateTime = time
        guard target != shownOffset else { return }
        let factor = delta == 0 ? 1 : 1 - exp(-delta / smoothingTime)
        shownOffset.pitch += (target.pitch - shownOffset.pitch) * factor
        shownOffset.roll += (target.roll - shownOffset.roll) * factor
        if abs(target.pitch - shownOffset.pitch) < 0.01, abs(target.roll - shownOffset.roll) < 0.01 {
            shownOffset = target
        }
        dynamicNode.eulerAngles = SCNVector3(
            CGFloat(shownOffset.pitch * .pi / 180),
            0,
            CGFloat(-shownOffset.roll * .pi / 180)
        )
    }

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        smoothDynamicOffset(at: time)
        lock.lock()
        let source = source
        lock.unlock()
        guard let buffer = source?.currentBuffer(), buffer != lastTexturedBuffer,
              let device = renderer.device else { return }

        if textureCache == nil {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        }
        guard let textureCache else { return }
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil, .bgra8Unorm_srgb,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return }
        lastTexturedBuffer = buffer
        recentTextures.append(cvTexture)
        if recentTextures.count > 6 { recentTextures.removeFirst() }
        var shown = texture
        if source?.isDualFisheye == true {
            // .insv : double fisheye converti en équirectangulaire sur le GPU (lecture brute, sans décodage sRGB).
            if fisheyeConverter == nil { fisheyeConverter = DualFisheyeConverter(device: device) }
            guard let fisheyeConverter, let queue = renderer.commandQueue else { return }
            var rawTexture: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, buffer, nil, .bgra8Unorm,
                CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &rawTexture
            ) == kCVReturnSuccess, let rawTexture, let raw = CVMetalTextureGetTexture(rawTexture) else { return }
            recentTextures.append(rawTexture)
            fisheyeConverter.encode(source: raw, on: queue)
            shown = fisheyeConverter.output
        }
        for material in materials { material.diffuse.contents = shown }
    }
}

/// Lacet (degrés) imposé par un bouton de preset ; `revision` change à chaque appui.
/// `recenters` ignore `yaw` et revient à l'orientation par défaut de la vue.
struct Video360YawPreset: Equatable {
    var yaw: CGFloat
    var revision: Int
    var recenters = false
}

/// Directions proposées par la croix de boutons, en lacet absolu (0° = avant de l'avion, 90° = gauche).
enum Video360Direction: CaseIterable {
    case front, back, left, right, center

    var yaw: CGFloat {
        switch self {
        case .front, .center: 0
        case .left: 90
        case .back: 180
        case .right: 270
        }
    }
}

/// Croix Avant / Arrière / Gauche / Droite avec, au centre, le recentrage sur l'orientation par défaut.
struct Video360DirectionPad: View {
    /// Faux : seul le bouton « recentrer » est affiché (layout 2).
    var showsDirections = true
    let onSelect: (Video360Direction) -> Void

    /// Côté des boutons : 44 pt sur iPad (cible tactile minimale), compact à la souris.
    private var buttonSide: CGFloat {
        #if os(iOS)
        44
        #else
        16
        #endif
    }

    /// Pas de croix sur iPhone : elle masque trop l'image (la vue 360° se manipule au doigt).
    private var isHidden: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    @ViewBuilder
    var body: some View {
        if isHidden {
            EmptyView()
        } else if showsDirections {
            fullPad
        } else {
            centerButton
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.35), lineWidth: 1))
        }
    }

    private var centerButton: some View {
        Button {
            onSelect(.center)
        } label: {
            Image(systemName: "scope")
                .frame(width: max(22, buttonSide), height: max(22, buttonSide))
                .contentShape(Rectangle())
        }
        .help("Recentrer sur l'orientation par défaut de la caméra 360°")
    }

    private var fullPad: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                button("Avant", symbol: "arrow.up", .front, help: "Regarder vers l'avant de l'avion")
            }
            GridRow {
                button("Gauche", symbol: "arrow.left", .left, help: "Regarder vers la gauche de l'avion")
                centerButton
                button("Droite", symbol: "arrow.right", .right, help: "Regarder vers la droite de l'avion")
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                button("Arrière", symbol: "arrow.down", .back, help: "Regarder vers l'arrière de l'avion")
            }
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .font(.title3.weight(.semibold))
        #else
        .font(.caption.weight(.semibold))
        #endif
        .foregroundStyle(.white)
        .padding(6)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.35), lineWidth: 1))
    }

    private func button(_ title: LocalizedStringKey, symbol: String, _ direction: Video360Direction, help: LocalizedStringKey) -> some View {
        Button { onSelect(direction) } label: {
            Image(systemName: symbol)
                .frame(width: buttonSide, height: buttonSide)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(help)
    }
}

/// Décalage du regard en degrés : tangage positif vers le haut, inclinaison positive vers la droite.
struct Video360Offset: Equatable, Sendable {
    var pitch: Double
    var roll: Double

    static let zero = Video360Offset(pitch: 0, roll: 0)
}

#if os(macOS)
/// SCNView qui transforme souris, molette et trackpad en orientation et champ de vision.
private final class Video360SCNView: SCNView {
    weak var coordinator: Video360View.Coordinator?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            coordinator?.reset()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // NSEvent.deltaY est positif vers le bas : tirer l'image vers le bas fait regarder vers le haut.
        coordinator?.rotate(byX: event.deltaX, y: event.deltaY, viewHeight: bounds.height)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let coordinator else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.15 : 2
        coordinator.setFieldOfView(coordinator.fieldOfView - event.scrollingDeltaY * scale)
    }

    override func magnify(with event: NSEvent) {
        guard let coordinator else { return }
        coordinator.setFieldOfView(coordinator.fieldOfView / max(0.01, 1 + event.magnification))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}
#endif
