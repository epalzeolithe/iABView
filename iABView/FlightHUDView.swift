import SwiftUI
import simd

/// Décalage angulaire (degrés) des symboles conformes du HUD par rapport à la vidéo : corrige le calage fin de la
/// caméra. Enregistré dans l'ABV.
struct HUDOffset: Equatable, Codable, Sendable {
    /// Positif : le HUD est décalé vers la droite.
    var right = 0.0
    /// Positif : le HUD est décalé vers le haut.
    var up = 0.0
    /// Gain par défaut de la dérive du FPV.
    static let defaultDrift = 2.0
    /// Gain de dérive du FPV (1 = dérive mesurée entre le cap du nez et la route) ; > 1 l'accentue.
    var drift = HUDOffset.defaultDrift

    init(right: Double = 0, up: Double = 0, drift: Double = HUDOffset.defaultDrift) {
        self.right = right
        self.up = up
        self.drift = drift
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        right = try c.decodeIfPresent(Double.self, forKey: .right) ?? 0
        up = try c.decodeIfPresent(Double.self, forKey: .up) ?? 0
        drift = try c.decodeIfPresent(Double.self, forKey: .drift) ?? HUDOffset.defaultDrift
    }
}

/// Mode de calcul du réticule FPV.
enum FPVMode: String {
    /// Route GPS + pente de trajectoire ; ailes parallèles à l'horizon (vol « normal »).
    case planar
    /// Vecteur vitesse 3D (est, nord, haut) ; tient sur les lignes verticales et en vol dos, ailes dans le plan
    /// des ailes de l'avion (voltige).
    case spatial

    static let storageKey = "HUD.fpvMode"
}

/// Croix de flèches qui décale le centre du HUD par rapport à la vidéo (0,5° par appui) ; le point central le remet à zéro.
struct HUDOffsetPad: View {
    let offset: HUDOffset
    /// Décalage demandé en degrés (vers la droite, vers le haut) ; (0, 0) remet le HUD au centre.
    let onNudge: (Double, Double) -> Void
    /// Nouveau gain de dérive du FPV ; nil remet le gain par défaut (×2).
    var onDrift: (Double?) -> Void = { _ in }
    private let step = 0.5
    @AppStorage(FPVMode.storageKey) private var fpvMode = FPVMode.spatial

    var body: some View {
        VStack(spacing: 3) {
            Picker("FPV", selection: $fpvMode) {
                Text("FPV 2D").tag(FPVMode.planar)
                Text("FPV 3D").tag(FPVMode.spatial)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 90)
            .help("Réticule FPV : 2D (route + pente) ou 3D (vecteur vitesse, voltige)")
            button("chevron.up", help: "Décaler le HUD vers le haut") { onNudge(0, step) }
            HStack(spacing: 3) {
                button("chevron.left", help: "Décaler le HUD vers la gauche") { onNudge(-step, 0) }
                button("circle.fill", help: "Recentrer le HUD") { onNudge(0, 0) }
                button("chevron.right", help: "Décaler le HUD vers la droite") { onNudge(step, 0) }
            }
            button("chevron.down", help: "Décaler le HUD vers le bas") { onNudge(0, -step) }
            Text(String(format: "%+.1f° %+.1f°", offset.right, offset.up))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)
            HStack(spacing: 3) {
                button("minus", help: "Réduire la dérive du FPV") { onDrift(offset.drift - 0.1) }
                Text(String(format: "dér. ×%.1f", offset.drift))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white)
                    .onTapGesture { onDrift(nil) }
                    .help("Toucher pour remettre ×2")
                button("plus", help: "Augmenter la dérive du FPV") { onDrift(offset.drift + 0.1) }
            }
        }
        .padding(6)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func button(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// HUD d'avion superposé à la vidéo avant (layout 5), dans l'esprit des PFD / EFIS : échelle d'assiette et
/// échelle d'inclinaison, bandes de vitesse (gauche) et d'altitude (droite) avec variomètre, ruban de cap en haut.
///
/// L'échelle d'assiette, l'horizon, le réticule du nez et le vecteur vitesse (FPV) sont conformes : ils sont
/// projetés dans l'image avec le repère de la caméra et son champ de vision horizontal (vue rectiligne).
/// - Horizon et échelle : cap du nez et attitude des gyros.
/// - FPV : route GPS (corrigée du décalage de cap des gyros) et pente = arctan(vitesse verticale / vitesse sol).
struct FlightHUDView: View {
    let sample: FlightSample?
    let mountingPitch: Double
    let isCameraInverted: Bool
    /// Décalage entre le cap des gyros et le cap vrai (radians), voir `FlightViewModel.hudYawOffset`.
    let yawOffset: Double
    let signedLoadFactor: Double
    /// Orientation (lacet, tangage) et champ de vision horizontal de la vue 360° rectiligne, en degrés. Par défaut :
    /// de face, 100°.
    var camera = Video360CameraState()
    /// Projection de la vue 360° : le HUD épouse la même géométrie (recul de la caméra, mode à plat).
    var projection: Video360Projection = .standard
    /// Décalage du centre du HUD par rapport à la vidéo (symboles conformes seulement).
    var offset = HUDOffset()
    /// Régime moteur estimé par le son, affiché sous la bande de vitesse ; rien tant qu'il est inconnu.
    var engineRPM: Double?
    /// Vitesse 3D fusionnée GPS + accéléromètre (m/s, repère des gyros) pour le FPV 3D ; sinon le GPS seul.
    var fusedVelocity: SIMD3<Double>?
    @AppStorage(FPVMode.storageKey) private var fpvMode = FPVMode.spatial

    var body: some View {
        Canvas { context, size in
            guard let sample else { return }
            let renderer = FlightHUDRenderer(
                sample: sample, mountingPitch: mountingPitch, isInverted: isCameraInverted,
                yawOffset: yawOffset, signedLoadFactor: signedLoadFactor,
                camera: camera, projection: projection, offset: offset, engineRPM: engineRPM,
                fpvMode: fpvMode, fusedVelocity: fusedVelocity, size: size
            )
            context.drawLayer { layer in
                // Liseré sombre autour de tous les tracés : lisible sur ciel clair comme sur sol sombre.
                layer.addFilter(.shadow(color: .black.opacity(0.85), radius: 1.5, x: 0, y: 0))
                renderer.draw(in: &layer)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Tracé

private struct FlightHUDRenderer {
    let sample: FlightSample
    let engineRPM: Double?
    let size: CGSize
    private let inverseCamera: simd_quatd
    /// Axes de la vue 360° dans le repère de la caméra (x droite, y avant, z haut).
    private let viewRight: SIMD3<Double>
    private let viewForward: SIMD3<Double>
    private let viewUp: SIMD3<Double>
    private let isEquirectangular: Bool
    /// Décalage (degrés, y vers le bas) appliqué directement à l'image à plat.
    private let flatOffset: CGSize
    /// Recul de la caméra par rapport au centre de la sphère de rayon 10 (fisheye, petite planète).
    private let cameraOffset: Double
    private let focal: Double
    private let center: CGPoint
    private let scale: CGFloat
    private let noseHeading: Double
    private let trueHeading: Double
    private let roll: Double
    private let yawOffset: Double
    private let signedLoadFactor: Double
    private let noseDirection: SIMD3<Double>
    private let rightWing: SIMD3<Double>
    private let fpvMode: FPVMode
    private let fusedVelocity: SIMD3<Double>?
    private let driftGain: Double

    private let main = Color.white
    private let green = Color(red: 0.25, green: 1, blue: 0.45)
    private let yellow = Color.yellow
    private let magenta = Color(red: 1, green: 0.3, blue: 1)

    init(
        sample: FlightSample, mountingPitch: Double, isInverted: Bool, yawOffset: Double,
        signedLoadFactor: Double, camera: Video360CameraState, projection: Video360Projection,
        offset: HUDOffset, engineRPM: Double?, fpvMode: FPVMode,
        fusedVelocity: SIMD3<Double>?, size: CGSize
    ) {
        self.fpvMode = fpvMode
        driftGain = offset.drift
        self.fusedVelocity = fusedVelocity
        self.sample = sample
        self.engineRPM = engineRPM
        self.size = size
        isEquirectangular = projection == .flat
        cameraOffset = Double(projection.cameraOffset)
        flatOffset = CGSize(width: offset.right, height: -offset.up)
        self.yawOffset = yawOffset
        self.signedLoadFactor = signedLoadFactor
        inverseCamera = sample.cameraOrientation(isInverted: isInverted).inverse
        // Un lacet positif tourne la vue vers la gauche (rotation autour de la verticale de la scène 360°).
        // Décaler le HUD vers la droite / le haut revient à tourner la vue vers la gauche / le bas.
        let yaw = (camera.yaw + offset.right) * .pi / 180
        let pitch = (camera.pitch - offset.up) * .pi / 180
        viewForward = SIMD3<Double>(-sin(yaw) * cos(pitch), cos(yaw) * cos(pitch), sin(pitch))
        viewRight = SIMD3<Double>(cos(yaw), sin(yaw), 0)
        viewUp = simd_cross(viewRight, viewForward)
        focal = (size.width / 2) / tan(camera.fieldOfView * .pi / 360)
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        scale = max(0.55, min(1.7, min(size.width, size.height) / 700))
        noseHeading = sample.gyroNoseHeading(mountingPitch: mountingPitch, isInverted: isInverted)
        trueHeading = Self.normalized(noseHeading + yawOffset) * 180 / .pi
        roll = sample.attitude(mountingPitch: mountingPitch, isInverted: isInverted).roll
        noseDirection = sample.noseDirection(mountingPitch: mountingPitch, isInverted: isInverted)
        rightWing = sample.rightWingDirection(mountingPitch: mountingPitch, isInverted: isInverted)
    }

    func draw(in context: inout GraphicsContext) {
        drawHorizonAndLadder(in: &context)
        drawBankScale(in: &context)
        drawHeadingTape(in: &context)
        drawSpeedTape(in: &context)
        drawAltitudeTape(in: &context)
        drawAircraftSymbol(in: &context)
        drawFlightPathVector(in: &context)
        drawLoadFactor(in: &context)
    }

    // MARK: Projection

    private static func normalized(_ angle: Double) -> Double {
        var value = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if value < 0 { value += 2 * .pi }
        return value
    }

    /// Angle ramené dans ]−π, π].
    private static func signedAngle(_ angle: Double) -> Double {
        var value = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if value > .pi { value -= 2 * .pi }
        if value <= -.pi { value += 2 * .pi }
        return value
    }

    private static func wrap180(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }

    /// Direction dans le repère des gyros (x ≈ est, y ≈ nord, z haut) pour un cap (rad) et une assiette (rad).
    private func direction(heading: Double, elevation: Double) -> SIMD3<Double> {
        SIMD3<Double>(sin(heading) * cos(elevation), cos(heading) * cos(elevation), sin(elevation))
    }

    /// Point de l'image visé par une direction du monde ; nil si elle est derrière la caméra.
    private func project(_ world: SIMD3<Double>) -> CGPoint? {
        let body = inverseCamera.act(world)
        if isEquirectangular {
            // Image équirectangulaire à plat : 360° sur la largeur, centrée sur l'avant de la caméra.
            let pixelsPerRadian = size.width / (2 * .pi)
            let azimuth = atan2(body.x, body.y)
            let elevation = asin(max(-1, min(1, body.z)))
            let pixelsPerDegree = pixelsPerRadian * .pi / 180
            return CGPoint(
                x: center.x + azimuth * pixelsPerRadian + flatOffset.width * pixelsPerDegree,
                y: center.y - elevation * pixelsPerRadian + flatOffset.height * pixelsPerDegree
            )
        }
        // Point de la sphère de rayon 10 vu depuis une caméra reculée de `cameraOffset` (0 : au centre).
        let sphereRadius = 10.0
        let depth = sphereRadius * simd_dot(body, viewForward) + cameraOffset
        guard depth > 0.5 else { return nil }
        return CGPoint(
            x: center.x + focal * sphereRadius * simd_dot(body, viewRight) / depth,
            y: center.y - focal * sphereRadius * simd_dot(body, viewUp) / depth
        )
    }

    private func degrees(_ value: Double) -> Double { value * .pi / 180 }

    // MARK: Primitives

    private func font(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .system(size: size * scale, weight: weight, design: .monospaced)
    }

    private func line(_ context: inout GraphicsContext, _ from: CGPoint, _ to: CGPoint, _ color: Color, _ width: CGFloat = 2) {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        context.stroke(path, with: .color(color), lineWidth: width * scale)
    }

    private func text(
        _ context: inout GraphicsContext, _ string: String, at point: CGPoint, size fontSize: CGFloat = 15,
        color: Color? = nil, anchor: UnitPoint = .center
    ) {
        context.draw(
            Text(string).font(font(fontSize)).foregroundColor(color ?? main), at: point, anchor: anchor
        )
    }

    // MARK: Horizon et échelle d'assiette

    private func drawHorizonAndLadder(in context: inout GraphicsContext) {
        // Horizon : ligne continue (courbe projetée) sur ±70° autour du cap du nez.
        var horizon = Path()
        var isDrawing = false
        for step in -14...14 {
            let heading = noseHeading + degrees(Double(step) * 5)
            if let point = project(direction(heading: heading, elevation: 0)) {
                if isDrawing { horizon.addLine(to: point) } else { horizon.move(to: point); isDrawing = true }
            } else {
                isDrawing = false
            }
        }
        context.stroke(horizon, with: .color(main), lineWidth: 2.5 * scale)

        // Barres d'assiette tous les 5° (longues et chiffrées tous les 10°) : pleines au-dessus de l'horizon,
        // en pointillés en dessous, extrémités recourbées vers l'horizon.
        for pitch in stride(from: -80, through: 80, by: 5) where pitch != 0 {
            let elevation = degrees(Double(pitch))
            guard let origin = project(direction(heading: noseHeading, elevation: elevation)),
                  let along = project(direction(heading: noseHeading + 0.02, elevation: elevation)),
                  let above = project(direction(heading: noseHeading, elevation: elevation + degrees(1))) else { continue }
            guard origin.x > -80, origin.x < size.width + 80, origin.y > -80, origin.y < size.height + 80 else { continue }
            let tangentLength = hypot(along.x - origin.x, along.y - origin.y)
            guard tangentLength > 0.0001 else { continue }
            let tangent = CGPoint(x: (along.x - origin.x) / tangentLength, y: (along.y - origin.y) / tangentLength)
            var up = CGPoint(x: -tangent.y, y: tangent.x)
            if up.x * (above.x - origin.x) + up.y * (above.y - origin.y) < 0 { up = CGPoint(x: -up.x, y: -up.y) }

            let isMajor = pitch % 10 == 0
            let half = (isMajor ? 66 : 34) * scale
            let gap = 16 * scale
            let hook = 8 * scale * (pitch > 0 ? -1 : 1)
            for side in [-1.0, 1.0] {
                let inner = CGPoint(x: origin.x + tangent.x * gap * side, y: origin.y + tangent.y * gap * side)
                let outer = CGPoint(x: origin.x + tangent.x * half * side, y: origin.y + tangent.y * half * side)
                let end = CGPoint(x: outer.x + up.x * hook, y: outer.y + up.y * hook)
                var path = Path()
                path.move(to: inner)
                path.addLine(to: outer)
                path.addLine(to: end)
                let style = pitch > 0
                    ? StrokeStyle(lineWidth: 2 * scale)
                    : StrokeStyle(lineWidth: 2 * scale, dash: [7 * scale, 5 * scale])
                context.stroke(path, with: .color(main), style: style)
                if isMajor {
                    let label = CGPoint(x: outer.x + tangent.x * 20 * scale * side, y: outer.y + tangent.y * 20 * scale * side)
                    text(&context, "\(abs(pitch))", at: label, size: 13)
                }
            }
        }
    }

    // MARK: Échelle d'inclinaison

    private func drawBankScale(in context: inout GraphicsContext) {
        let radius = size.height * 0.31
        // Zéro de l'échelle sur le « haut du ciel » : elle tourne avec l'horizon, l'index est fixe en haut.
        for bank in [-60, -45, -30, -20, -10, 0, 10, 20, 30, 45, 60] {
            let angle = degrees(Double(bank) - roll)
            let direction = CGPoint(x: sin(angle), y: -cos(angle))
            let isMajor = bank % 30 == 0 || bank == 45
            let length = (isMajor ? 15 : 9) * scale
            let inner = CGPoint(x: center.x + direction.x * radius, y: center.y + direction.y * radius)
            let outer = CGPoint(x: center.x + direction.x * (radius + length), y: center.y + direction.y * (radius + length))
            line(&context, inner, outer, main, isMajor ? 2.5 : 1.5)
        }
        // Index d'inclinaison fixe : triangle pointe vers le bas, appuyé sur l'échelle.
        var pointer = Path()
        let tip = CGPoint(x: center.x, y: center.y - radius + 1)
        pointer.move(to: tip)
        pointer.addLine(to: CGPoint(x: tip.x - 8 * scale, y: tip.y + 14 * scale))
        pointer.addLine(to: CGPoint(x: tip.x + 8 * scale, y: tip.y + 14 * scale))
        pointer.closeSubpath()
        context.fill(pointer, with: .color(yellow))
    }

    // MARK: Ruban de cap

    private func drawHeadingTape(in context: inout GraphicsContext) {
        let top = size.height * 0.055
        let width = size.width * 0.44
        let pixelsPerDegree = width / 70
        let baseline = top + 30 * scale
        line(&context, CGPoint(x: center.x - width / 2, y: baseline), CGPoint(x: center.x + width / 2, y: baseline), main, 1.5)

        let firstTick = Int(((trueHeading - 35) / 5).rounded(.down))
        for index in firstTick...(firstTick + 15) {
            let value = Double(index * 5)
            let offset = Self.wrap180(value - trueHeading)
            guard abs(offset) <= 35 else { continue }
            let x = center.x + offset * pixelsPerDegree
            let isTen = index % 2 == 0
            line(&context, CGPoint(x: x, y: baseline), CGPoint(x: x, y: baseline - (isTen ? 12 : 7) * scale), main, 1.5)
            if isTen {
                let tens = ((Int(value) % 360) + 360) % 360 / 10
                let label: String
                switch tens {
                case 0: label = "N"
                case 9: label = "E"
                case 18: label = "S"
                case 27: label = "W"
                default: label = String(format: "%02d", tens)
                }
                text(&context, label, at: CGPoint(x: x, y: baseline + 11 * scale), size: 13)
            }
        }

        // Route GPS (losange magenta) : l'écart avec le cap du nez est la dérive.
        let trackOffset = Self.wrap180(sample.heading - trueHeading)
        if abs(trackOffset) <= 35 {
            let x = center.x + trackOffset * pixelsPerDegree
            var diamond = Path()
            let y = baseline - 20 * scale
            diamond.move(to: CGPoint(x: x, y: y - 6 * scale))
            diamond.addLine(to: CGPoint(x: x + 5 * scale, y: y))
            diamond.addLine(to: CGPoint(x: x, y: y + 6 * scale))
            diamond.addLine(to: CGPoint(x: x - 5 * scale, y: y))
            diamond.closeSubpath()
            context.stroke(diamond, with: .color(magenta), lineWidth: 2 * scale)
        }

        // Cap courant dans un cadre, repère triangulaire sur le ruban.
        let box = CGRect(x: center.x - 28 * scale, y: top - 6 * scale, width: 56 * scale, height: 22 * scale)
        context.stroke(Path(box), with: .color(main), lineWidth: 2 * scale)
        text(&context, String(format: "%03d°", Int(trueHeading.rounded()) % 360), at: CGPoint(x: box.midX, y: box.midY), size: 15)
        var marker = Path()
        marker.move(to: CGPoint(x: center.x, y: baseline - 1))
        marker.addLine(to: CGPoint(x: center.x - 6 * scale, y: baseline - 11 * scale))
        marker.addLine(to: CGPoint(x: center.x + 6 * scale, y: baseline - 11 * scale))
        marker.closeSubpath()
        context.fill(marker, with: .color(yellow))
    }

    // MARK: Bandes verticales

    private var tapeHeight: CGFloat { size.height * 0.42 }

    private func drawSpeedTape(in context: inout GraphicsContext) {
        let speed = sample.speed
        let height = tapeHeight
        let right = size.width * 0.17 + 28 * scale
        let left = right - 56 * scale
        let range = 100.0
        let pixelsPerUnit = height / range
        let top = center.y - height / 2
        let tape = CGRect(x: left, y: top, width: right - left, height: height)
        context.fill(Path(tape), with: .color(.black.opacity(0.06)))

        context.drawLayer { clipped in
            clipped.clip(to: Path(tape))
            // Arcs de vitesse : vert VS0–VNO, blanc VS0–VFE (à côté), jaune VNO–VNE, rouge au-delà de VNE.
            let bands: [(Double, Double, Color, CGFloat)] = [
                (AirspeedLimits.stallLanding, AirspeedLimits.normalOperating, green, 0),
                (AirspeedLimits.stallLanding, AirspeedLimits.flapsExtended, main, 4),
                (AirspeedLimits.normalOperating, AirspeedLimits.neverExceed, yellow, 0),
                (AirspeedLimits.neverExceed, 1_000, .red, 0)
            ]
            for band in bands {
                let yTop = center.y - (band.1 - speed) * pixelsPerUnit
                let yBottom = center.y - (band.0 - speed) * pixelsPerUnit
                let rect = CGRect(x: right - (5 + band.3) * scale, y: yTop, width: 5 * scale, height: yBottom - yTop)
                clipped.fill(Path(rect), with: .color(band.2))
            }
            let first = Int(((speed - range / 2) / 10).rounded(.down))
            for index in first...(first + 11) {
                let value = Double(index * 10)
                guard value >= 0 else { continue }
                let y = center.y - (value - speed) * pixelsPerUnit
                let isLong = index % 2 == 0
                line(&clipped, CGPoint(x: right - 6 * scale, y: y), CGPoint(x: right - (isLong ? 16 : 11) * scale, y: y), main, 1.5)
                if isLong {
                    text(&clipped, "\(Int(value))", at: CGPoint(x: right - 20 * scale, y: y), size: 13, anchor: .trailing)
                }
            }
        }
        context.stroke(Path(tape), with: .color(main.opacity(0.7)), lineWidth: 1.2 * scale)

        // Valeur courante.
        let box = CGRect(x: left - 10 * scale, y: center.y - 14 * scale, width: 64 * scale, height: 28 * scale)
        context.fill(Path(box), with: .color(.black.opacity(0.06)))
        context.stroke(Path(box), with: .color(main), lineWidth: 2 * scale)
        text(&context, "\(Int(speed.rounded()))", at: CGPoint(x: box.midX, y: box.midY), size: 19)
        var pointer = Path()
        pointer.move(to: CGPoint(x: box.maxX, y: center.y))
        pointer.addLine(to: CGPoint(x: box.maxX + 8 * scale, y: center.y - 6 * scale))
        pointer.addLine(to: CGPoint(x: box.maxX + 8 * scale, y: center.y + 6 * scale))
        pointer.closeSubpath()
        context.fill(pointer, with: .color(yellow))
        text(&context, "GS km/h", at: CGPoint(x: tape.midX, y: top - 12 * scale), size: 12)

        // Régime moteur sous la bande.
        if let engineRPM {
            text(
                &context, "\(Int((engineRPM / 10).rounded()) * 10) RPM",
                at: CGPoint(x: tape.midX, y: tape.maxY + 16 * scale), size: 15
            )
        }
    }

    private func drawAltitudeTape(in context: inout GraphicsContext) {
        let altitude = sample.altitude
        let height = tapeHeight
        let left = size.width * 0.83 - 28 * scale
        let right = left + 56 * scale
        let range = 600.0
        let pixelsPerUnit = height / range
        let top = center.y - height / 2
        let tape = CGRect(x: left, y: top, width: right - left, height: height)
        context.fill(Path(tape), with: .color(.black.opacity(0.25)))

        context.drawLayer { clipped in
            clipped.clip(to: Path(tape))
            let first = Int(((altitude - range / 2) / 20).rounded(.down))
            for index in first...(first + 31) {
                let value = Double(index * 20)
                let y = center.y - (value - altitude) * pixelsPerUnit
                let isLong = index % 5 == 0
                line(&clipped, CGPoint(x: left + 4 * scale, y: y), CGPoint(x: left + (isLong ? 15 : 9) * scale, y: y), main, 1.5)
                if isLong {
                    text(&clipped, "\(Int(value))", at: CGPoint(x: left + 19 * scale, y: y), size: 13, anchor: .leading)
                }
            }
        }
        context.stroke(Path(tape), with: .color(main.opacity(0.7)), lineWidth: 1.2 * scale)

        let box = CGRect(x: right - 54 * scale, y: center.y - 14 * scale, width: 64 * scale, height: 28 * scale)
        context.fill(Path(box), with: .color(.black.opacity(0.65)))
        context.stroke(Path(box), with: .color(main), lineWidth: 2 * scale)
        text(&context, "\(Int(altitude.rounded()))", at: CGPoint(x: box.midX, y: box.midY), size: 19)
        var pointer = Path()
        pointer.move(to: CGPoint(x: box.minX, y: center.y))
        pointer.addLine(to: CGPoint(x: box.minX - 8 * scale, y: center.y - 6 * scale))
        pointer.addLine(to: CGPoint(x: box.minX - 8 * scale, y: center.y + 6 * scale))
        pointer.closeSubpath()
        context.fill(pointer, with: .color(yellow))
        text(&context, "ALT ft", at: CGPoint(x: tape.midX, y: top - 12 * scale), size: 12)

        drawVerticalSpeed(in: &context, x: right + 22 * scale, height: height)
    }

    /// Variomètre ±2 000 ft/min à droite de la bande d'altitude.
    private func drawVerticalSpeed(in context: inout GraphicsContext, x: CGFloat, height: CGFloat) {
        let verticalSpeed = sample.verticalSpeed
        let limit = 2_000.0
        let pixelsPerUnit = height / (2 * limit)
        for mark in stride(from: -2_000, through: 2_000, by: 500) {
            let y = center.y - Double(mark) * pixelsPerUnit
            let isMajor = mark % 1_000 == 0
            line(&context, CGPoint(x: x - (isMajor ? 8 : 5) * scale, y: y), CGPoint(x: x, y: y), main, 1.5)
            if isMajor && mark != 0 {
                text(&context, "\(abs(mark) / 1_000)", at: CGPoint(x: x + 8 * scale, y: y), size: 12, anchor: .leading)
            }
        }
        let clamped = max(-limit, min(limit, verticalSpeed))
        let y = center.y - clamped * pixelsPerUnit
        line(&context, CGPoint(x: x - 9 * scale, y: center.y), CGPoint(x: x - 9 * scale, y: y), green, 4)
        var pointer = Path()
        pointer.move(to: CGPoint(x: x, y: y))
        pointer.addLine(to: CGPoint(x: x - 10 * scale, y: y - 5 * scale))
        pointer.addLine(to: CGPoint(x: x - 10 * scale, y: y + 5 * scale))
        pointer.closeSubpath()
        context.fill(pointer, with: .color(green))
        if abs(verticalSpeed) >= 100 {
            let labelY = verticalSpeed > 0 ? center.y - height / 2 - 28 * scale : center.y + height / 2 + 14 * scale
            text(&context, "\(Int(verticalSpeed.rounded()))", at: CGPoint(x: x, y: labelY), size: 13, color: green)
        }
    }

    // MARK: Réticules

    /// Réticule du nez de l'avion (fixe dans l'image : la caméra est solidaire de l'avion).
    private func drawAircraftSymbol(in context: inout GraphicsContext) {
        guard let point = project(noseDirection) else { return }
        var path = Path()
        path.move(to: CGPoint(x: point.x - 46 * scale, y: point.y))
        path.addLine(to: CGPoint(x: point.x - 15 * scale, y: point.y))
        path.addLine(to: CGPoint(x: point.x, y: point.y + 11 * scale))
        path.addLine(to: CGPoint(x: point.x + 15 * scale, y: point.y))
        path.addLine(to: CGPoint(x: point.x + 46 * scale, y: point.y))
        context.stroke(
            path, with: .color(yellow),
            style: StrokeStyle(lineWidth: 3 * scale, lineCap: .round, lineJoin: .round)
        )
    }

    /// Vecteur vitesse : où va réellement l'avion. Route GPS (dans le repère des gyros) et pente de trajectoire.
    private func drawFlightPathVector(in context: inout GraphicsContext) {
        let groundSpeed = sample.speed / 3.6
        let climb = sample.verticalSpeed * 0.3048 / 60
        // Gain de dérive : l'écart route − cap du nez est multiplié par `driftGain` (cap du nez fixe).
        let measuredTrack = sample.heading * .pi / 180 - yawOffset
        let track = noseHeading + driftGain * Self.signedAngle(measuredTrack - noseHeading)
        let point: CGPoint
        let tangent: CGPoint
        let up: CGPoint

        switch fpvMode {
        case .planar:
            guard sample.speed > 15 else { return }
            let pathAngle = atan2(climb, groundSpeed)
            let velocity = direction(heading: track, elevation: pathAngle)
            guard let projected = project(velocity),
                  let along = project(direction(heading: track + 0.02, elevation: pathAngle)),
                  let above = project(direction(heading: track, elevation: pathAngle + degrees(1))) else { return }
            let tangentLength = hypot(along.x - projected.x, along.y - projected.y)
            guard tangentLength > 0.0001 else { return }
            point = projected
            tangent = CGPoint(x: (along.x - projected.x) / tangentLength, y: (along.y - projected.y) / tangentLength)
            var normal = CGPoint(x: -tangent.y, y: tangent.x)
            if normal.x * (above.x - projected.x) + normal.y * (above.y - projected.y) < 0 {
                normal = CGPoint(x: -normal.x, y: -normal.y)
            }
            up = normal

        case .spatial:
            // Vecteur vitesse 3D (repère des gyros, z haut) : défini aussi à la verticale, où la route GPS ne l'est pas.
            // Fusionné avec l'accéléromètre quand il est disponible, GPS seul sinon.
            var velocity3D = fusedVelocity
                ?? SIMD3<Double>(groundSpeed * sin(measuredTrack), groundSpeed * cos(measuredTrack), climb)
            if driftGain != 1 {
                // Tourne la composante horizontale autour de la verticale de (gain − 1) × dérive.
                let fusedTrack = atan2(velocity3D.x, velocity3D.y)
                let extra = (driftGain - 1) * Self.signedAngle(fusedTrack - noseHeading)
                let (s, c) = (sin(extra), cos(extra))
                velocity3D = SIMD3<Double>(velocity3D.x * c + velocity3D.y * s, velocity3D.y * c - velocity3D.x * s, velocity3D.z)
            }
            let speed3D = simd_length(velocity3D)
            guard speed3D > 15 / 3.6 else { return }
            let velocity = velocity3D / speed3D
            // Ailes de l'avion ramenées perpendiculairement à la vitesse ; « haut » = dos de l'avion.
            let wingRaw = rightWing - simd_dot(rightWing, velocity) * velocity
            let wingLength = simd_length(wingRaw)
            guard wingLength > 0.05 else { return }
            let wing = wingRaw / wingLength
            let top = simd_cross(wing, velocity)
            let probe = 0.02
            guard let projected = project(velocity),
                  let toWing = project(simd_normalize(velocity + probe * wing)),
                  let toTop = project(simd_normalize(velocity + probe * top)) else { return }
            let wingScreen = CGPoint(x: toWing.x - projected.x, y: toWing.y - projected.y)
            let topScreen = CGPoint(x: toTop.x - projected.x, y: toTop.y - projected.y)
            let wingScreenLength = hypot(wingScreen.x, wingScreen.y)
            let topScreenLength = hypot(topScreen.x, topScreen.y)
            guard wingScreenLength > 0.0001, topScreenLength > 0.0001 else { return }
            point = projected
            tangent = CGPoint(x: wingScreen.x / wingScreenLength, y: wingScreen.y / wingScreenLength)
            up = CGPoint(x: topScreen.x / topScreenLength, y: topScreen.y / topScreenLength)
        }
        guard point.x > -50, point.x < size.width + 50, point.y > -50, point.y < size.height + 50 else { return }

        // Ailes parallèles à l'horizon local, dérive vers le haut (côté ciel).
        let radius = 8 * scale
        func place(_ along: CGFloat, _ upward: CGFloat) -> CGPoint {
            CGPoint(
                x: point.x + tangent.x * along + up.x * upward,
                y: point.y + tangent.y * along + up.y * upward
            )
        }
        context.stroke(
            Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
            with: .color(green), lineWidth: 2.5 * scale
        )
        line(&context, place(-radius, 0), place(-radius - 16 * scale, 0), green, 2.5)
        line(&context, place(radius, 0), place(radius + 16 * scale, 0), green, 2.5)
        line(&context, place(0, radius), place(0, radius + 11 * scale), green, 2.5)
    }

    private func drawLoadFactor(in context: inout GraphicsContext) {
        let color = LoadFactorColorScale.color(for: signedLoadFactor)
        text(
            &context, String(format: "%.1f G", signedLoadFactor),
            at: CGPoint(x: center.x, y: size.height * 0.86), size: 32, color: color
        )
    }
}
