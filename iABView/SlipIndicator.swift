import Foundation
import simd
import SwiftUI

// MARK: - Calcul

/// Bille de dérapage (inclinomètre) calculée depuis l'accéléromètre.
///
/// La bille s'aligne sur la pesanteur apparente, c'est-à-dire à l'opposé de la force spécifique mesurée.
/// Dans les axes de l'avion (x droite, y avant, z haut), son écart angulaire vaut atan2(−fx, fz) :
/// nul en vol symétrique quelle que soit l'inclinaison, à gauche quand l'avion glisse ou dérape vers la droite.
nonisolated enum SlipIndicator {
    /// Écart affiché en butée (degrés), soit environ 0,27 g latéral.
    static let fullScale = 15.0
    /// Fenêtre de lissage (secondes) : une vraie bille est amortie par son liquide.
    static let smoothingWindow = 0.8
    /// Sous ce facteur de charge (g), la bille n'est plus « posée » au fond du tube : l'indication n'a plus de sens.
    static let minimumLoad = 0.3

    struct Reading: Sendable {
        /// Écart de la bille en degrés, calage latéral retiré ; positif vers la droite.
        var angle: Double
        /// Vrai quand le facteur de charge est trop faible (ou négatif) pour que la bille indique quelque chose.
        var isUnloaded: Bool
    }

    struct Series: Sendable {
        var readings: [Reading]
        /// Calage latéral de la caméra (degrés) déduit du vol et retiré des lectures.
        var lateralOffset: Double
    }

    /// Calcule la bille pour tout le vol : force spécifique dans les axes avion, lissée sur `smoothingWindow`,
    /// puis retrait du calage latéral (médiane de l'écart en vol rectiligne : la caméra est rarement montée
    /// parfaitement d'aplomb, et l'écart moyen en ligne droite vient surtout de ce montage).
    nonisolated static func series(samples: [FlightSample], mountingPitch: Double, isInverted: Bool) -> Series {
        guard !samples.isEmpty else { return Series(readings: [], lateralOffset: 0) }
        let forces = samples.map { $0.bodySpecificForce(mountingPitch: mountingPitch, isInverted: isInverted) }

        // Moyenne glissante centrée par sommes cumulées (fréquence d'échantillonnage quelconque).
        var prefix = [SIMD3<Double>](repeating: .zero, count: forces.count + 1)
        for (index, force) in forces.enumerated() {
            prefix[index + 1] = prefix[index] + (force.x.isFinite && force.z.isFinite ? force : .zero)
        }
        let half = smoothingWindow / 2
        var lower = 0
        var upper = 0
        var raw = [Reading](repeating: Reading(angle: 0, isUnloaded: true), count: samples.count)
        for index in samples.indices {
            let time = samples[index].elapsed
            while lower < index, samples[lower].elapsed < time - half { lower += 1 }
            while upper < samples.count - 1, samples[upper + 1].elapsed <= time + half { upper += 1 }
            if upper < index { upper = index }
            let mean = (prefix[upper + 1] - prefix[lower]) / Double(upper - lower + 1)
            let load = mean.z / 9.80665
            raw[index] = Reading(angle: atan2(-mean.x, mean.z) * 180 / .pi, isUnloaded: load < minimumLoad)
        }

        var straight: [Double] = []
        for index in samples.indices where !raw[index].isUnloaded && samples[index].speed > 90 {
            let force = forces[index]
            let load = force.z / 9.80665
            guard load > 0.85, load < 1.15 else { continue }
            let attitude = samples[index].attitude(mountingPitch: mountingPitch, isInverted: isInverted)
            guard abs(attitude.roll) < 15, abs(attitude.pitch) < 15 else { continue }
            straight.append(raw[index].angle)
        }
        straight.sort()
        let offset = straight.count >= 100 ? straight[straight.count / 2] : 0
        let readings = raw.map { Reading(angle: $0.angle - offset, isUnloaded: $0.isUnloaded) }
        return Series(readings: readings, lateralOffset: offset)
    }
}

extension FlightSample {
    /// Force spécifique mesurée par l'accéléromètre (m/s², pesanteur comprise) dans les axes de l'avion :
    /// x vers la droite, y vers l'avant, z vers le haut. Même passage capteur → avion que l'attitude
    /// (`correctedOrientation`) : calage en tangage et caméra retournée compris.
    nonisolated func bodySpecificForce(mountingPitch: Double, isInverted: Bool) -> SIMD3<Double> {
        let inversion = simd_quatd(angle: isInverted ? .pi : 0, axis: SIMD3<Double>(0, 1, 0))
        let axisCorrection = simd_quatd(angle: -.pi / 2, axis: SIMD3<Double>(1, 0, 0))
        let mountingCorrection = simd_quatd(angle: -mountingPitch * .pi / 180, axis: SIMD3<Double>(1, 0, 0))
        let sensorFromBody = inversion * axisCorrection * mountingCorrection
        return sensorFromBody.inverse.act(SIMD3<Double>(accelerationX, accelerationY, accelerationZ))
    }
}

// MARK: - Widget

/// Petit inclinomètre : tube courbe, repères centraux et bille.
struct SlipBallView: View {
    let reading: SlipIndicator.Reading?
    /// Posée directement sur la vidéo (layout 5) : pas de fond, et verre du tube semi-transparent.
    var overVideo = false

    var body: some View {
        VStack(spacing: 2) {
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .frame(width: 148, height: 34)
            Text(caption)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(overVideo ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .shadow(color: .black.opacity(overVideo ? 0.8 : 0), radius: 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            if !overVideo {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.ultraThinMaterial)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Bille de dérapage")
        .accessibilityValue(caption)
    }

    private var caption: String {
        guard let reading else { return "Bille —" }
        if reading.isUnloaded { return "Bille — (sous 0,3 g)" }
        let degrees = Int(abs(reading.angle).rounded())
        guard degrees > 0 else { return "Bille centrée" }
        return "Bille \(degrees)° \(reading.angle < 0 ? "à gauche" : "à droite")"
    }

    /// Le tube est un arc de grand cercle, creux vers le haut ; la bille s'y place selon l'écart angulaire.
    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let ballRadius = size.height * 0.3
        let tubeWidth = ballRadius * 2 + 3
        let span = size.width - tubeWidth
        // Rayon tel que l'arc couvre ±fullScale sur la largeur disponible.
        let maxAngle = SlipIndicator.fullScale * .pi / 180 * 1.15
        let radius = span / 2 / sin(maxAngle)
        let center = CGPoint(x: size.width / 2, y: size.height - tubeWidth / 2 - radius)
        func point(at angle: Double) -> CGPoint {
            CGPoint(x: center.x + radius * sin(angle), y: center.y + radius * cos(angle))
        }

        var tube = Path()
        let steps = 40
        for step in 0...steps {
            let angle = -maxAngle + 2 * maxAngle * Double(step) / Double(steps)
            step == 0 ? tube.move(to: point(at: angle)) : tube.addLine(to: point(at: angle))
        }
        // Contour sombre, puis verre clair du tube par-dessus.
        context.stroke(tube, with: .color(.black.opacity(0.35)),
                       style: StrokeStyle(lineWidth: tubeWidth + 1.5, lineCap: .round))
        context.stroke(tube, with: .color(Color(white: 0.92).opacity(overVideo ? 0.4 : 1)),
                       style: StrokeStyle(lineWidth: tubeWidth, lineCap: .round))

        // Repères : la bille est centrée quand elle est entre les deux traits.
        let markerAngle = Double(ballRadius + 1) / radius
        for side in [-1.0, 1.0] {
            let angle = side * markerAngle
            let inner = CGPoint(x: center.x + (radius - tubeWidth / 2 - 1) * sin(angle),
                                y: center.y + (radius - tubeWidth / 2 - 1) * cos(angle))
            let outer = CGPoint(x: center.x + (radius + tubeWidth / 2 + 1) * sin(angle),
                                y: center.y + (radius + tubeWidth / 2 + 1) * cos(angle))
            var line = Path()
            line.move(to: inner)
            line.addLine(to: outer)
            context.stroke(line, with: .color(.black.opacity(0.7)), lineWidth: 1.5)
        }

        guard let reading else { return }
        let limited = max(-SlipIndicator.fullScale, min(SlipIndicator.fullScale, reading.angle)) * .pi / 180
        let ball = point(at: limited)
        let rect = CGRect(x: ball.x - ballRadius, y: ball.y - ballRadius, width: ballRadius * 2, height: ballRadius * 2)
        let color: Color = reading.isUnloaded ? .gray.opacity(0.45) : .black
        context.fill(Path(ellipseIn: rect), with: .color(color))
        context.fill(Path(ellipseIn: rect.insetBy(dx: ballRadius * 0.55, dy: ballRadius * 0.55)
                            .offsetBy(dx: -ballRadius * 0.25, dy: -ballRadius * 0.25)),
                     with: .color(.white.opacity(reading.isUnloaded ? 0.2 : 0.35)))
    }
}
