#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AVFoundation
import Charts
import MapKit
import SwiftUI

/// Code couleur du facteur de charge, partagé par la jauge de la trajectoire 3D et le cadre vidéo.
/// Le vert est maintenu jusqu'à +1,2 g, puis passe au jaune, au rouge et au violet.
enum LoadFactorColorScale {
    static let range: ClosedRange<Double> = -2...4

    /// Arrêts du dégradé (facteur de charge en g, couleur).
    static let stops: [(g: Double, color: Color)] = [
        (-2.0, .blue),
        (-0.2, .cyan),
        (0.5, .green),
        (1.2, .green),
        (2.4, .yellow),
        (3.3, .red),
        (4.0, .purple)
    ]

    /// Arrêts au format `Gradient` (positions normalisées de 0 à 1 sur l'échelle −2 g…+4 g).
    static var gradientStops: [Gradient.Stop] {
        stops.map {
            Gradient.Stop(
                color: $0.color,
                location: ($0.g - range.lowerBound) / (range.upperBound - range.lowerBound)
            )
        }
    }

    /// Couleur du dégradé à la position de `loadFactor` (interpolée entre les deux arrêts voisins).
    static func color(for loadFactor: Double) -> Color {
        let g = min(range.upperBound, max(range.lowerBound, loadFactor))
        let upper = stops.firstIndex { $0.g >= g } ?? stops.count - 1
        guard upper > 0 else { return stops[0].color }
        let lo = stops[upper - 1]
        let hi = stops[upper]
        return lo.color.mix(with: hi.color, by: (g - lo.g) / (hi.g - lo.g))
    }
}

enum VideoOverlayStyle {
    case standard
    case headingOnly
}

struct VideoPane: View {
    let title: LocalizedStringKey
    let player: AVPlayer
    let timestamp: Date?
    let elapsedTime: TimeInterval
    let previousBookmark: String?
    let upcomingBookmark: String?
    var flightSample: FlightSample?
    var showsFlightData = false
    var timestampAlignment: Alignment = .topTrailing
    var mountingPitch = 15.0
    var isCameraInverted = false
    var overlayStyle: VideoOverlayStyle = .standard
    /// Affiche `player` comme une vidéo équirectangulaire orientable (vue 360°).
    var isVideo360 = false
    /// Lacet initial de la vue 360° (180° : vers l'avant de l'avion).
    var video360InitialYaw: CGFloat = 0
    var video360Offset: Video360Offset = .zero
    var video360YawPreset: Video360YawPreset?
    /// Incrustation de petite taille (layout 2) : les données de vol sont réduites pour tenir dans le cadre.
    var isCompact = false
    /// Vue 360° verrouillée : ni orientation ni zoom à la souris.
    var isVideo360Locked = false
    /// Coin imposé pour l'indicateur FOV ; par défaut il évite les mesures incrustées.
    var fieldOfViewAlignment: Alignment?
    /// Affiche le régime moteur estimé (`engineRPM`) sous le FOV.
    var showsEngineRPM = false
    var engineRPM: Double?
    /// Position de caméra 360° imposée (position enregistrée dans l'ABV) et suivi de la caméra (HUD).
    var video360CameraRestore: Video360CameraRestore?
    var onVideo360CameraChange: (Video360CameraState) -> Void = { _ in }
    @State private var video360FieldOfView = Video360View.Coordinator.defaultFieldOfView
    @AppStorage(Video360Projection.storageKey) private var video360Projection = Video360Projection.fisheye

    var body: some View {
        ZStack {
            if isVideo360 {
                Video360View(
                    player: player,
                    initialYaw: video360InitialYaw,
                    dynamicOffset: video360Offset,
                    yawPreset: video360YawPreset,
                    projection: video360Projection,
                    onFieldOfViewChange: { video360FieldOfView = $0 },
                    cameraRestore: video360CameraRestore,
                    onCameraChange: onVideo360CameraChange
                )
                .background(.black)
                .allowsHitTesting(!isVideo360Locked)
            } else {
                PlayerSurface(player: player)
                    .background(.black)
            }

            if isVideo360 && !isVideo360Locked {
                readoutBadge("FOV \(Int(video360FieldOfView.rounded()))°")
                    // En bas à gauche se trouvent les mesures incrustées de la vidéo de gauche.
                    .frame(
                        maxWidth: .infinity, maxHeight: .infinity,
                        alignment: fieldOfViewAlignment ?? (showsFlightData ? .topTrailing : .bottomLeading))
                    .padding(8)
                    .allowsHitTesting(false)
            }

            if overlayStyle == .headingOnly {
                if let flightSample {
                    VideoHeadingOverlay(heading: flightSample.heading, speed: flightSample.speed)
                }
                if let timestamp {
                    Text(
                        timestamp,
                        format: .dateTime.day().month(.twoDigits).year().hour().minute().second()
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: timestampAlignment)
                    .padding(8)
                }
            } else {
                VideoInformationOverlay(
                    timestamp: timestamp,
                    elapsedTime: elapsedTime,
                    previousBookmark: previousBookmark,
                    upcomingBookmark: upcomingBookmark,
                    showsPlaybackStatus: showsFlightData,
                    timestampAlignment: timestampAlignment
                )

                if showsFlightData, let flightSample {
                    FlightVideoDataOverlay(
                        sample: flightSample,
                        mountingPitch: mountingPitch,
                        isCameraInverted: isCameraInverted,
                        scalesToFit: isCompact,
                        showsEngineRPM: showsEngineRPM,
                        engineRPM: engineRPM
                    )
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityLabel(title)
    }

    private func readoutBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct VideoHeadingOverlay: View {
    let heading: Double
    let speed: Double

    var body: some View {
        VStack {
            Spacer()
            Text("Cap \(heading, format: .number.precision(.fractionLength(0)))° · \(speed, format: .number.precision(.fractionLength(0))) km/h")
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.bottom, 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Cap et vitesse")
        .accessibilityValue("\(heading, format: .number.precision(.fractionLength(0))) degrés, \(speed, format: .number.precision(.fractionLength(0))) kilomètres heure")
    }
}

#if os(macOS)
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerLayerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}
#else
private struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
    }
}
#endif

#if os(macOS)
private final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    private func configureLayer() {
        wantsLayer = true
        layer = playerLayer
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
    }
}
#endif

struct FlightVideoDataOverlay: View {
    let sample: FlightSample
    let mountingPitch: Double
    let isCameraInverted: Bool
    /// Réduit toute l'incrustation (polices, cadrans) proportionnellement à la largeur disponible.
    var scalesToFit = false
    /// Régime moteur estimé par le son, affiché à droite de la GS.
    var showsEngineRPM = false
    var engineRPM: Double?

    /// Largeur à laquelle l'incrustation est conçue (cadran de 270 pt et mesures de chaque côté).
    private static let designWidth: CGFloat = 640

    /// Échelle appliquée à l'incrustation pour une largeur de vidéo donnée.
    static func fitScale(forWidth width: CGFloat) -> CGFloat {
        min(1, max(0.3, width / designWidth))
    }

    private var attitude: Attitude {
        sample.attitude(mountingPitch: mountingPitch, isInverted: isCameraInverted)
    }

    var body: some View {
        if scalesToFit {
            GeometryReader { proxy in
                let scale = Self.fitScale(forWidth: proxy.size.width)
                content
                    .frame(width: proxy.size.width / scale, height: proxy.size.height / scale)
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
        } else {
            content
        }
    }

    private var content: some View {
        ZStack {
            VStack(spacing: 8) {
                Spacer()

                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        metric("Cap", value: sample.heading, unit: "°")
                        metric("△", value: aerobaticAxisDeviation, unit: "°")
                            .accessibilityLabel("Écart d’axe")
                        metric("IAS", value: sample.indicatedAirspeed, unit: "km/h")
                        HStack(alignment: .bottom, spacing: 4) {
                            metric("GS", value: sample.speed, unit: "km/h")
                            if showsEngineRPM {
                                engineRPMMetric
                            }
                        }
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: 4) {
                        AnalogInstrumentsView(
                            speed: sample.indicatedAirspeed,
                            altitude: sample.altitude,
                            verticalSpeed: sample.verticalSpeed
                        )
                        .frame(width: 270, height: 86)
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 2)
                        .accessibilityLabel("Instruments de vol")
                    }

                    VStack(alignment: .trailing, spacing: 4) {
                        metric("Assiette", value: attitude.pitch, unit: "°")
                        metric("Roulis", value: attitude.roll, unit: "°")
                        unlabeledMetric("Altitude", value: sample.altitude, unit: "ft")
                        unlabeledMetric("Vario", value: sample.verticalSpeed, unit: "ft/min")
                    }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 42)
        .padding(.bottom, 8)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Données de vol incrustées")
    }

    private var aerobaticAxisDeviation: Double {
        min(angularDifference(sample.heading, 50), angularDifference(sample.heading, 230))
    }

    private func angularDifference(_ lhs: Double, _ rhs: Double) -> Double {
        let difference = abs(lhs - rhs).truncatingRemainder(dividingBy: 360)
        return min(difference, 360 - difference)
    }

    private func metric(_ label: LocalizedStringKey, value: Double, unit: String) -> some View {
        let formattedValue = value.formatted(.number.precision(.fractionLength(0)))

        return VStack(spacing: 0) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: "\(formattedValue) \(unit)")
                .font(.caption.monospacedDigit().bold())
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(.white)
    }

    private var engineRPMMetric: some View {
        let text = engineRPM.map { "\(Int(($0 / 10).rounded()) * 10) tr/min" } ?? "— tr/min"

        return VStack(spacing: 0) {
            Text("RPM")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(.caption.monospacedDigit().bold())
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(.white)
    }

    private func metric(icon: String, value: Double, unit: String) -> some View {
        let formattedValue = value.formatted(.number.precision(.fractionLength(0)))

        return VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: "\(formattedValue) \(unit)")
                .font(.caption.monospacedDigit().bold())
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(.white)
    }

    private func unlabeledMetric(
        _ accessibilityLabel: LocalizedStringKey,
        value: Double,
        unit: String
    ) -> some View {
        let formattedValue = value.formatted(.number.precision(.fractionLength(0)))

        return Text(verbatim: "\(formattedValue) \(unit)")
            .font(.caption.monospacedDigit().bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.white)
            .accessibilityLabel(Text(accessibilityLabel))
            .accessibilityValue(Text(verbatim: "\(formattedValue) \(unit)"))
    }
}

private struct VideoAttitudeReticle: View {
    let attitude: Attitude

    var body: some View {
        GeometryReader { proxy in
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            let pitchOffset = CGFloat(max(-45, min(45, attitude.pitch))) * 2

            ZStack {
                ForEach([-20, -10, 0, 10, 20], id: \.self) { pitchMark in
                    Path { path in
                        let halfWidth: CGFloat = pitchMark == 0 ? 72 : 38
                        let y = center.y + pitchOffset + CGFloat(pitchMark) * 2
                        path.move(to: CGPoint(x: center.x - halfWidth, y: y))
                        path.addLine(to: CGPoint(x: center.x + halfWidth, y: y))
                    }
                    .stroke(
                        pitchMark == 0 ? Color.cyan : Color.white,
                        style: StrokeStyle(lineWidth: pitchMark == 0 ? 2 : 1, dash: [6, 4])
                    )
                }
                .rotationEffect(.degrees(-attitude.roll))

                Path { path in
                    path.move(to: CGPoint(x: center.x - 42, y: center.y))
                    path.addLine(to: CGPoint(x: center.x - 10, y: center.y))
                    path.addLine(to: CGPoint(x: center.x, y: center.y + 8))
                    path.addLine(to: CGPoint(x: center.x + 10, y: center.y))
                    path.addLine(to: CGPoint(x: center.x + 42, y: center.y))
                }
                .stroke(.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            .opacity(0.85)
        }
        .accessibilityHidden(true)
    }
}

/// Favori passé (petit) et favori à venir (grand), avec leur figure Aresti.
struct BookmarkBanner: View {
    let previousBookmark: String?
    let upcomingBookmark: String?

    var body: some View {
        VStack(spacing: 6) {
            // Pendant l'annonce, le favori qu'on vient de passer est déjà affiché en grand.
            if let previousBookmark, previousBookmark != upcomingBookmark {
                HStack(spacing: 6) {
                    Label(previousBookmark, systemImage: "bookmark.fill")
                        .lineLimit(1)
                    if let figure = AerobaticFigure(bookmarkName: previousBookmark) {
                        AerobaticFigureSymbol(figure: figure)
                            .frame(width: 26, height: 26)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.black.opacity(0.65), in: Capsule())
                .foregroundStyle(.white)
            }

            if let upcomingBookmark {
                HStack(spacing: 14) {
                    Text(upcomingBookmark)
                        .font(.system(size: 34, weight: .heavy, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    if let figure = AerobaticFigure(bookmarkName: upcomingBookmark) {
                        AerobaticFigureSymbol(figure: figure, color: .primary)
                            .frame(width: 52, height: 52)
                    }
                }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .shadow(radius: 6)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: upcomingBookmark)
    }
}

struct VideoInformationOverlay: View {
    let timestamp: Date?
    let elapsedTime: TimeInterval
    let previousBookmark: String?
    let upcomingBookmark: String?
    let showsPlaybackStatus: Bool
    let timestampAlignment: Alignment

    var body: some View {
        ZStack {
            if showsPlaybackStatus {
                Text(elapsedTime.clockString)
                    .font(.body.monospacedDigit().bold())
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Rectangle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                BookmarkBanner(previousBookmark: previousBookmark, upcomingBookmark: upcomingBookmark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            if let timestamp {
                Text(
                    timestamp,
                    format: .dateTime
                        .day()
                        .month(.wide)
                        .year()
                        .hour()
                        .minute()
                        .second()
                )
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Rectangle())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: timestampAlignment)
            }

        }
        .padding(8)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: upcomingBookmark)
    }
}

struct FlightMapView: View {
    let coordinates: [CLLocationCoordinate2D]
    let sample: FlightSample?
    let metar: String
    let routeProgress: Double
    /// Encart optionnel affiché en bas à droite, juste au-dessus du METAR.
    var bottomTrailingAccessory: AnyView? = nil
    /// Texte du METAR en bas à gauche (masqué dans le layout 2).
    var showsMETAR = true
    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        ZStack {
            Map(position: $position) {
                if coordinates.count > 1 {
                    MapPolyline(coordinates: coordinates)
                        .stroke(.blue.opacity(0.65), lineWidth: 3)
                    if flownCoordinates.count > 1 {
                        MapPolyline(coordinates: flownCoordinates)
                            .stroke(.purple, lineWidth: 4)
                    }
                }

                if let sample {
                    Annotation("", coordinate: sample.coordinate) {
                        Image(systemName: "airplane")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(sample.heading - 90))
                            .padding(7)
                            .background(.blue, in: Circle())
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat))
            .mapControls {
                #if os(macOS)
                MapZoomStepper()
                #endif
                MapCompass()
            }

            VStack {
                HStack(alignment: .top) {
                    Button {
                        recenterOnAircraft()
                    } label: {
                        Label("Recentrer sur l’avion", systemImage: "scope")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .help("Recentrer sur l’avion")

                    Spacer()

                    if let sample {
                        WindOverlayView(
                            sample: sample,
                            metarWind: METARWind(report: metar)
                        )
                    }
                }

                Spacer()

                if let bottomTrailingAccessory {
                    bottomTrailingAccessory
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }

                if showsMETAR, !metar.isEmpty {
                    Text(metar)
                        .font(.caption2.monospaced())
                        .lineLimit(4)
                        .padding(7)
                        .background(.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.black)
                        .frame(maxWidth: 300, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onAppear { frameEntireRoute() }
        .onChange(of: coordinates.count) { _, _ in frameEntireRoute() }
    }

    // Used to scan every one of up to ~3 000 route points to find the
    // geometrically nearest one to the aircraft's current position, redone on
    // every ~15 Hz playback tick — expensive, and also semantically shaky
    // whenever the route loops back near itself (a maneuver, not a GPS glitch,
    // for the aerobatic flights this app is built around). `routeProgress`
    // already tells us exactly how far along the flight we are chronologically,
    // which is both O(1) and the actually-correct notion of "flown so far".
    private var flownCoordinates: [CLLocationCoordinate2D] {
        guard !coordinates.isEmpty else { return [] }
        let lastIndex = Int(routeProgress * Double(coordinates.count - 1))
        return Array(coordinates.prefix(through: max(0, min(coordinates.count - 1, lastIndex))))
    }

    private func frameEntireRoute() {
        guard let region = routeRegion else { return }
        position = .region(region)
    }

    private func recenterOnAircraft() {
        guard let sample else { return }
        position = .region(
            MKCoordinateRegion(
                center: sample.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
            )
        )
    }

    private var routeRegion: MKCoordinateRegion? {
        guard let first = coordinates.first else { return nil }
        var minimumLatitude = first.latitude
        var maximumLatitude = first.latitude
        var minimumLongitude = first.longitude
        var maximumLongitude = first.longitude
        for coordinate in coordinates.dropFirst() {
            minimumLatitude = min(minimumLatitude, coordinate.latitude)
            maximumLatitude = max(maximumLatitude, coordinate.latitude)
            minimumLongitude = min(minimumLongitude, coordinate.longitude)
            maximumLongitude = max(maximumLongitude, coordinate.longitude)
        }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (minimumLatitude + maximumLatitude) / 2,
                longitude: (minimumLongitude + maximumLongitude) / 2
            ),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.02, (maximumLatitude - minimumLatitude) * 1.25),
                longitudeDelta: max(0.02, (maximumLongitude - minimumLongitude) * 1.25)
            )
        )
    }

}

struct WindOverlayView: View {
    let sample: FlightSample
    let metarWind: METARWind?

    private var direction: Double? {
        if let metarWind { return metarWind.direction }
        return sample.windDirection
    }

    private var speed: Double {
        metarWind?.speed ?? sample.windSpeed / 1.852
    }

    private var headwind: Double? {
        if let metarWind { return metarWind.headwind(for: sample.heading) }
        return sample.headwind
    }

    private var crosswind: Double? {
        if let metarWind { return metarWind.crosswind(for: sample.heading) }
        return sample.crosswind
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "location.north.fill")
                    .rotationEffect(.degrees(direction ?? 0))
                    .foregroundStyle(.cyan)
                    .opacity(direction == nil ? 0.45 : 1)

                VStack(alignment: .trailing, spacing: 1) {
                    HStack(spacing: 3) {
                        Text(speed, format: .number.precision(.fractionLength(0)))
                        if let gust = metarWind?.gust {
                            Text("G\(gust, format: .number.precision(.fractionLength(0)))")
                        }
                        Text("kt")
                    }
                    Text(direction.map {
                        "\($0, format: .number.precision(.fractionLength(0)))°"
                    } ?? "VRB")
                }
                .monospacedDigit()
            }
            .font(.headline)

            if let headwind {
                Text("Face \(headwind, format: .number.precision(.fractionLength(0))) kt")
            }
            if let crosswind {
                Text("Travers \(crosswind, format: .number.precision(.fractionLength(0))) kt")
            }
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(9)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Informations de vent")
    }
}

enum ArtificialHorizonMarker {
    case wings
    case triangle
}

struct ArtificialHorizonView: View {
    let pitch: Double
    let roll: Double
    var marker: ArtificialHorizonMarker = .wings
    var displaySize: CGFloat = 140

    var body: some View {
        GeometryReader { proxy in
            let referenceSize: CGFloat = 140
            let contentScale = min(proxy.size.width, proxy.size.height) / referenceSize
            let fillSize = referenceSize * 4

            ZStack {
                ZStack {
                    VStack(spacing: 0) {
                        Rectangle().fill(.blue.gradient)
                        Rectangle().fill(.brown.gradient)
                    }

                    Rectangle()
                        .fill(.white.opacity(0.9))
                        .frame(height: 2)

                    ArtificialHorizonPitchLadder(
                        marker: marker,
                        displaySize: displaySize
                    )
                }
                .frame(width: fillSize, height: fillSize)
                // Le tangage décale la sphère dans son propre repère, avant le roulis : en vol dos,
                // nez au-dessus de l'horizon, l'horizon doit monter à l'écran (ciel en bas).
                .offset(y: pitch * 2)
                .rotationEffect(.degrees(-roll))
                .frame(width: referenceSize, height: referenceSize)
                .clipped()
                .overlay {
                    Path { path in
                        let center = CGPoint(x: referenceSize / 2, y: referenceSize / 2)
                        switch marker {
                        case .wings:
                            path.move(to: CGPoint(x: center.x - 45, y: center.y))
                            path.addLine(to: CGPoint(x: center.x - 10, y: center.y))
                            path.addLine(to: CGPoint(x: center.x, y: center.y + 8))
                            path.addLine(to: CGPoint(x: center.x + 10, y: center.y))
                            path.addLine(to: CGPoint(x: center.x + 45, y: center.y))
                        case .triangle:
                            let size: CGFloat = 27
                            path.move(to: CGPoint(x: center.x, y: center.y - size))
                            path.addLine(to: CGPoint(x: center.x - size, y: center.y))
                            path.addLine(to: CGPoint(x: center.x + size, y: center.y))
                            path.closeSubpath()
                        }
                    }
                    .stroke(
                        .yellow,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: .black.opacity(0.8), radius: 1, y: 1)
                }
                .overlay {
                    if marker == .triangle {
                        ArtificialHorizonRollScale(roll: roll)
                    }
                }
                .frame(width: referenceSize, height: referenceSize)
                .scaleEffect(contentScale)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            // This stack is redrawn on every playback tick and is heavier than
            // it looks: two gradient-filled rectangles oversized 4x to cover
            // rotation, a dozen pitch-ladder strokes, up to ~20 text labels,
            // and a drop shadow (one of the pricier SwiftUI effects). Two of
            // these render per telemetry panel. `.drawingGroup()` flattens all
            // of that into a single GPU-composited layer instead of many
            // separately-animated Core Animation layers — same pixels, far
            // less CPU-side compositing work per redraw.
            .drawingGroup()
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        // `.clipped()` / `.clipShape` ne limitent que le dessin, pas le hit-testing : la sphère
        // surdimensionnée (4× la taille) débordait sur les vues voisines et volait leurs clics
        // (orbite de la vue 3D STL, trajectoire GPS). L'horizon n'est pas interactif.
        .allowsHitTesting(false)
        .accessibilityLabel("Horizon artificiel")
        .accessibilityValue("Tangage \(pitch, format: .number.precision(.fractionLength(0))) degrés, roulis \(roll, format: .number.precision(.fractionLength(0))) degrés")
    }
}

/// Échelle d'inclinaison fixe (repères à 10°, 20°, 30°, 45°, 60°, 90°) avec index mobile suivant le roulis.
private struct ArtificialHorizonRollScale: View {
    let roll: Double
    private let referenceSize: CGFloat = 140
    private let radius: CGFloat = 64
    private let ticks: [Double] = [-90, -60, -45, -30, -20, -10, 0, 10, 20, 30, 45, 60, 90]

    var body: some View {
        let center = CGPoint(x: referenceSize / 2, y: referenceSize / 2)
        ZStack {
            Path { path in
                for tick in ticks {
                    let length: CGFloat = (tick == 0 || abs(tick) == 30 || abs(tick) == 60 || abs(tick) == 90) ? 9 : 5
                    let angle = Angle.degrees(tick - 90).radians
                    let cosine = CGFloat(Foundation.cos(angle))
                    let sine = CGFloat(Foundation.sin(angle))
                    path.move(to: CGPoint(x: center.x + cosine * radius, y: center.y + sine * radius))
                    path.addLine(to: CGPoint(
                        x: center.x + cosine * (radius - length),
                        y: center.y + sine * (radius - length)
                    ))
                }
            }
            .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            .shadow(color: .black.opacity(0.8), radius: 1)

            // Index qui suit le roulis : triangle posé sur la sphère, pointe vers l'échelle.
            Path { path in
                path.move(to: CGPoint(x: center.x, y: center.y - radius + 11))
                path.addLine(to: CGPoint(x: center.x - 5, y: center.y - radius + 20))
                path.addLine(to: CGPoint(x: center.x + 5, y: center.y - radius + 20))
                path.closeSubpath()
            }
            .fill(.yellow)
            .shadow(color: .black.opacity(0.8), radius: 1)
            .rotationEffect(.degrees(-roll), anchor: .center)
        }
        .frame(width: referenceSize, height: referenceSize)
        .accessibilityHidden(true)
    }
}

private struct ArtificialHorizonPitchLadder: View {
    let marker: ArtificialHorizonMarker
    let displaySize: CGFloat
    private let pointsPerDegree: CGFloat = 2

    private var marks: [Int] {
        if marker == .triangle || displaySize < 70 {
            return [-10, 10]
        }
        if displaySize < 100 {
            return [-20, -10, 10, 20]
        }
        return [-90, -60, -30, -20, -10, 10, 20, 30, 60, 90]
    }

    var body: some View {
        GeometryReader { proxy in
            let centerX = proxy.size.width / 2
            let centerY = proxy.size.height / 2

            ForEach(marks, id: \.self) { degree in
                let y = centerY - CGFloat(degree) * pointsPerDegree
                let halfWidth = barHalfWidth(for: abs(degree))

                Path { path in
                    path.move(to: CGPoint(x: centerX - halfWidth, y: y))
                    path.addLine(to: CGPoint(x: centerX - 8, y: y))
                    path.move(to: CGPoint(x: centerX + 8, y: y))
                    path.addLine(to: CGPoint(x: centerX + halfWidth, y: y))
                }
                .stroke(
                    .white.opacity(lineOpacity(for: degree)),
                    style: StrokeStyle(
                        lineWidth: abs(degree) == 10 ? 1.4 : 1,
                        lineCap: .round
                    )
                )

                if showsLabel(for: degree) {
                    Text(verbatim: "\(abs(degree))")
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                        .position(x: centerX - halfWidth - 17, y: y)

                    if displaySize >= 100 {
                        Text(verbatim: "\(abs(degree))")
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.82))
                            .position(x: centerX + halfWidth + 17, y: y)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func showsLabel(for degree: Int) -> Bool {
        guard marker == .wings, displaySize >= 70 else { return false }
        return displaySize >= 100 || abs(degree) == 10
    }

    private func lineOpacity(for degree: Int) -> Double {
        switch abs(degree) {
        case 10: 0.78
        case 20: 0.58
        case 90: 0.5
        default: 0.42
        }
    }

    private func barHalfWidth(for degree: Int) -> CGFloat {
        switch degree {
        case 10:
            return 42
        case 20, 30, 60, 90:
            return 34
        default:
            return 28
        }
    }
}

struct InstrumentTile: View {
    let title: LocalizedStringKey
    let value: Double
    let unit: LocalizedStringKey
    let icon: String
    let tint: Color

    var body: some View {
        VStack(spacing: 4) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value, format: .number.precision(.fractionLength(0)))
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .contentTransition(.numericText())
            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 72)
        .padding(8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct TelemetryPanel: View {
    let sample: FlightSample?
    let signedLoadFactor: Double
    let mountingPitch: Double
    let isCameraInverted: Bool
    var horizonSize: CGFloat = 140

    private var attitude: Attitude {
        sample?.attitude(mountingPitch: mountingPitch, isInverted: isCameraInverted)
            ?? Attitude(roll: 0, pitch: 0)
    }

    private var wingtipAttitude: Attitude {
        sample?.wingtipAttitude(
            mountingPitch: mountingPitch,
            isInverted: isCameraInverted
        ) ?? Attitude(roll: 0, pitch: 0)
    }

    var body: some View {
        VStack(spacing: 8) {
            attitudePanel(attitude: attitude, marker: .wings)
            attitudePanel(attitude: wingtipAttitude, marker: .triangle)
        }
    }

    private func attitudePanel(
        attitude: Attitude,
        marker: ArtificialHorizonMarker
    ) -> some View {
        ArtificialHorizonView(
            pitch: attitude.pitch,
            roll: attitude.roll,
            marker: marker,
            displaySize: horizonSize
        )
        .aspectRatio(1, contentMode: .fit)
        .frame(width: horizonSize, height: horizonSize)
    }
}

struct TelemetryTimeline: View {
    let samples: [FlightSample]
    let currentTime: TimeInterval
    let duration: TimeInterval
    let isZoomed: Bool
    let window: TimeInterval
    let mountingPitch: Double

    var body: some View {
        Chart {
            ForEach(samples) { sample in
                LineMark(
                    x: .value("Temps", sample.elapsed),
                    y: .value("Altitude", sample.altitude),
                    series: .value("Mesure", "Altitude")
                )
                .foregroundStyle(.orange)

                LineMark(
                    x: .value("Temps", sample.elapsed),
                    y: .value(
                        "Charge",
                        sample.signedLoadFactor(mountingPitch: mountingPitch) * 1_000
                    ),
                    series: .value("Mesure", "Charge")
                )
                .foregroundStyle(.blue.opacity(0.65))
            }

            RuleMark(x: .value("Position", currentTime))
                .foregroundStyle(.red)
                .lineStyle(StrokeStyle(lineWidth: 2))
        }
        .chartXScale(
            domain: isZoomed
                ? max(0, currentTime - window / 2)...min(duration, currentTime + window / 2)
                : 0...max(0.01, duration)
        )
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
        .frame(minHeight: 100, idealHeight: 120, maxHeight: 150)
        .accessibilityLabel("Chronologie de l’altitude et du facteur de charge")
    }
}

struct PlaybackControls: View {
    let isPlaying: Bool
    let duration: TimeInterval
    let isRecording: Bool
    let onPlayPause: () -> Void
    let onJumpBackward: () -> Void
    let onJumpForward: () -> Void
    let onFineJumpBackward: () -> Void
    let onFineJumpForward: () -> Void
    let onToggleRecording: () -> Void
    let onAddBookmark: () -> Void
    let onPreviousBookmark: () -> Void
    let onNextBookmark: () -> Void
    let onTakeoff: () -> Void
    let onLevelFlight: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onJumpBackward) {
                Label("−10 s", systemImage: "gobackward.10")
            }

            Button(action: onFineJumpBackward) {
                Label("−2 s", systemImage: "backward.fill")
            }

            Button(action: onFineJumpForward) {
                Label("+2 s", systemImage: "forward.fill")
            }

            Button(action: onJumpForward) {
                Label("+10 s", systemImage: "goforward.10")
            }

            Button(action: onPlayPause) {
                Label(isPlaying ? "Pause" : "Lecture", systemImage: isPlaying ? "pause.fill" : "play.fill")
            }
            .keyboardShortcut(.space, modifiers: [])

            #if os(macOS)
            Button(action: onToggleRecording) {
                Label(isRecording ? "Arrêter REC" : "REC", systemImage: isRecording ? "stop.fill" : "record.circle")
            }
            .labelStyle(.titleAndIcon)
            .tint(.red)
            #endif

            Button(action: onPreviousBookmark) {
                Label("Previous", systemImage: "backward.end.fill")
            }
            .help("Favori précédent")

            Button(action: onNextBookmark) {
                Label("Next", systemImage: "forward.end.fill")
            }
            .help("Favori suivant")

            Button(action: onAddBookmark) {
                Label("Bookmark", systemImage: "bookmark.fill")
            }
            .help("Ajouter un favori")
            .keyboardShortcut("b", modifiers: .control)

            Button(action: onTakeoff) {
                Label("En ligne", systemImage: "airplane.departure")
            }
            .help("En ligne")

            Button(action: onLevelFlight) {
                Label("Palier", systemImage: "arrow.right.to.line.compact")
            }
            .help("Palier")

            Spacer()

            Text(duration.clockString)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .background {
            PlaybackKeyboardMonitor(
                onJumpBackward: onJumpBackward,
                onJumpForward: onJumpForward,
                onFineJumpBackward: onFineJumpBackward,
                onFineJumpForward: onFineJumpForward,
                onPreviousBookmark: onPreviousBookmark,
                onNextBookmark: onNextBookmark,
                onAddBookmark: onAddBookmark
            )
            .frame(width: 0, height: 0)
        }
        .help("Commandes de lecture")
    }
}

#if os(macOS)
private struct PlaybackKeyboardMonitor: NSViewRepresentable {
    let onJumpBackward: () -> Void
    let onJumpForward: () -> Void
    let onFineJumpBackward: () -> Void
    let onFineJumpForward: () -> Void
    let onPreviousBookmark: () -> Void
    let onNextBookmark: () -> Void
    let onAddBookmark: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.installMonitor()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    final class Coordinator {
        var parent: PlaybackKeyboardMonitor
        private var monitor: Any?

        init(parent: PlaybackKeyboardMonitor) {
            self.parent = parent
        }

        func installMonitor() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      [11, 123, 124].contains(event.keyCode),
                      !(NSApp.keyWindow?.firstResponder is NSTextView) else {
                    return event
                }

                let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
                switch (event.keyCode, modifiers) {
                case (123, []):
                    parent.onJumpBackward()
                case (124, []):
                    parent.onJumpForward()
                case (123, [.shift]):
                    parent.onFineJumpBackward()
                case (124, [.shift]):
                    parent.onFineJumpForward()
                // ⌃←/⌃→ sont pris par Mission Control (changement de Space) quand ce raccourci
                // système est actif : ⌥←/⌥→ font la même chose et arrivent toujours jusqu'à l'app.
                case (123, [.control]), (123, [.option]):
                    parent.onPreviousBookmark()
                case (124, [.control]), (124, [.option]):
                    parent.onNextBookmark()
                case (11, [.control]):
                    parent.onAddBookmark()
                default:
                    return event
                }
                return nil
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            removeMonitor()
        }
    }
}
#else
private struct PlaybackKeyboardMonitor: View {
    let onJumpBackward: () -> Void
    let onJumpForward: () -> Void
    let onFineJumpBackward: () -> Void
    let onFineJumpForward: () -> Void
    let onPreviousBookmark: () -> Void
    let onNextBookmark: () -> Void
    let onAddBookmark: () -> Void

    var body: some View {
        PlaybackHardwareKeyboardShortcuts(
            onJumpBackward: onJumpBackward,
            onJumpForward: onJumpForward,
            onFineJumpBackward: onFineJumpBackward,
            onFineJumpForward: onFineJumpForward,
            onPreviousBookmark: onPreviousBookmark,
            onNextBookmark: onNextBookmark
        )
    }
}

/// Clavier matériel (iPad) : mêmes raccourcis que le moniteur d'événements macOS, via des boutons
/// invisibles dont les `keyboardShortcut` sont relayés par UIKit.
private struct PlaybackHardwareKeyboardShortcuts: View {
    let onJumpBackward: () -> Void
    let onJumpForward: () -> Void
    let onFineJumpBackward: () -> Void
    let onFineJumpForward: () -> Void
    let onPreviousBookmark: () -> Void
    let onNextBookmark: () -> Void

    var body: some View {
        Group {
            Button("−10 s", action: onJumpBackward)
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("+10 s", action: onJumpForward)
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("−2 s", action: onFineJumpBackward)
                .keyboardShortcut(.leftArrow, modifiers: .shift)
            Button("+2 s", action: onFineJumpForward)
                .keyboardShortcut(.rightArrow, modifiers: .shift)
            Button("Favori précédent", action: onPreviousBookmark)
                .keyboardShortcut(.leftArrow, modifiers: .option)
            Button("Favori suivant", action: onNextBookmark)
                .keyboardShortcut(.rightArrow, modifiers: .option)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
