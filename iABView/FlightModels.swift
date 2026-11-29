import Foundation
import CoreLocation
import simd

/// Second jeu de données GPS (colonnes `gps2_*` de merged_data.csv), p. ex. le GPX de la caméra.
struct SecondaryGPS: Sendable {
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let speed: Double
    let heading: Double
    let verticalSpeed: Double
    let indicatedAirspeed: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Attitude et accélérations issues du .fgpx de RaceBoxStudio (colonnes `fgpx_*`), dans le même repère que
/// `x4_quat_*` / `x4_acc_*` avec un calage nul.
struct FGPXAttitude: Sendable {
    let quaternionW: Double
    let quaternionX: Double
    let quaternionY: Double
    let quaternionZ: Double
    let accelerationX: Double
    let accelerationY: Double
    let accelerationZ: Double
}

struct FlightSample: Identifiable, Sendable {
    let id: Int
    let timestamp: Date
    let elapsed: TimeInterval
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let speed: Double
    let heading: Double
    let verticalSpeed: Double
    let indicatedAirspeed: Double
    let windSpeed: Double
    let windDirection: Double
    let accelerationX: Double
    let accelerationY: Double
    let accelerationZ: Double
    let quaternionW: Double
    let quaternionX: Double
    let quaternionY: Double
    let quaternionZ: Double
    /// Présent seulement si l'ABV contient des colonnes `gps2_*`.
    var gps2: SecondaryGPS? = nil
    /// Troisième jeu GPS (colonnes `gps3_*`), p. ex. le .fgpx de RaceBoxStudio.
    var gps3: SecondaryGPS? = nil
    /// Attitude et accélérations du .fgpx (colonnes `fgpx_*`), nil si l'ABV n'en contient pas à cet instant.
    var fgpxAttitude: FGPXAttitude? = nil
    /// Satellites du GPS principal (colonne `gps_sats`), si l'ABV la contient.
    var satellites: Int? = nil
    /// HDOP du GPS principal (colonne `gps_hdop`), si l'ABV la contient.
    var hdop: Double? = nil

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// Champs GPS de cet échantillon, sous la forme d'un `SecondaryGPS`.
    var gps: SecondaryGPS {
        SecondaryGPS(
            latitude: latitude, longitude: longitude, altitude: altitude, speed: speed,
            heading: heading, verticalSpeed: verticalSpeed, indicatedAirspeed: indicatedAirspeed
        )
    }

    var headwind: Double {
        let relativeAngle = (heading - windDirection) * .pi / 180
        return (windSpeed / 1.852) * cos(relativeAngle)
    }

    var crosswind: Double {
        let relativeAngle = (heading - windDirection) * .pi / 180
        return (windSpeed / 1.852) * sin(relativeAngle)
    }

    var energy: Double {
        let convertedSpeed = speed / 12.96
        return 0.5 * convertedSpeed * convertedSpeed + 9.81 * altitude * 0.3048
    }

    nonisolated var loadFactor: Double {
        let magnitude = sqrt(
            accelerationX * accelerationX
                + accelerationY * accelerationY
                + accelerationZ * accelerationZ
        )
        return magnitude / 9.80665
    }

    nonisolated func signedLoadFactor(mountingPitch: Double) -> Double {
        let angle = mountingPitch * .pi / 180
        let permutedY = accelerationZ
        let permutedZ = -accelerationY
        let transformedZ = sin(angle) * permutedY + cos(angle) * permutedZ
        return transformedZ > 0 ? -loadFactor : loadFactor
    }

    nonisolated var attitude: Attitude {
        attitude(mountingPitch: 15, isInverted: false)
    }

    nonisolated func attitude(mountingPitch: Double, isInverted: Bool) -> Attitude {
        let orientation = correctedOrientation(
            mountingPitch: mountingPitch,
            isInverted: isInverted
        )
        let forward = orientation.act(SIMD3<Double>(0, 1, 0))
        let up = orientation.act(SIMD3<Double>(0, 0, 1))
        let pitch = asin(max(-1, min(1, forward.z))) * 180 / .pi
        let worldUp = SIMD3<Double>(0, 0, 1)
        let projectedUp = simd_cross(forward, simd_cross(worldUp, forward))
        let projectedLength = simd_length(projectedUp)
        guard projectedLength > 0.000_001 else {
            return Attitude(roll: 0, pitch: pitch)
        }
        let referenceUp = projectedUp / projectedLength
        let inclination = atan2(
            simd_dot(simd_cross(up, referenceUp), forward),
            simd_dot(up, referenceUp)
        )
        return Attitude(roll: -inclination * 180 / .pi, pitch: pitch)
    }

    nonisolated func wingtipAttitude(
        mountingPitch: Double,
        isInverted: Bool
    ) -> Attitude {
        let orientation = correctedOrientation(
            mountingPitch: mountingPitch,
            isInverted: isInverted
        )

        // Equivalent to R_view_wing @ R_final in the Python implementation.
        let forward = orientation.act(SIMD3<Double>(1, 0, 0))
        let up = orientation.act(SIMD3<Double>(0, 0, 1))
        let pitch = -asin(max(-1, min(1, forward.z))) * 180 / .pi
        let right = simd_cross(forward, up)
        let roll = atan2(right.z, up.z) * 180 / .pi
        return Attitude(roll: roll, pitch: pitch)
    }

    // MARK: - HUD

    /// Orientation du repère caméra (x droite, y axe optique, z haut) dans le monde (z haut), sans correction de
    /// calage : c'est le repère dans lequel est filmée la vidéo.
    nonisolated func cameraOrientation(isInverted: Bool) -> simd_quatd {
        correctedOrientation(mountingPitch: 0, isInverted: isInverted)
    }

    /// Direction du nez de l'avion dans le monde (z haut).
    nonisolated func noseDirection(mountingPitch: Double, isInverted: Bool) -> SIMD3<Double> {
        correctedOrientation(mountingPitch: mountingPitch, isInverted: isInverted).act(SIMD3<Double>(0, 1, 0))
    }

    /// Direction de l'aile droite de l'avion dans le monde (z haut).
    nonisolated func rightWingDirection(mountingPitch: Double, isInverted: Bool) -> SIMD3<Double> {
        correctedOrientation(mountingPitch: mountingPitch, isInverted: isInverted).act(SIMD3<Double>(1, 0, 0))
    }

    /// Cap du nez dans le repère des gyros (radians, sens horaire) : il diffère du cap vrai d'un décalage
    /// quasi constant sur le vol (voir `hudYawOffset`).
    nonisolated func gyroNoseHeading(mountingPitch: Double, isInverted: Bool) -> Double {
        let nose = noseDirection(mountingPitch: mountingPitch, isInverted: isInverted)
        return atan2(nose.x, nose.y)
    }

    /// Décalage (radians) entre le cap des gyros et le cap vrai : moyenne circulaire de (route GPS − cap gyro)
    /// en vol stabilisé (vitesse élevée, faibles inclinaison et assiette), où la dérive est faible.
    nonisolated static func hudYawOffset(samples: [FlightSample], mountingPitch: Double, isInverted: Bool) -> Double {
        var sine = 0.0
        var cosine = 0.0
        for sample in samples where sample.speed > 90 {
            let attitude = sample.attitude(mountingPitch: mountingPitch, isInverted: isInverted)
            guard abs(attitude.roll) < 20, abs(attitude.pitch) < 20 else { continue }
            let difference = sample.heading * .pi / 180
                - sample.gyroNoseHeading(mountingPitch: mountingPitch, isInverted: isInverted)
            sine += sin(difference)
            cosine += cos(difference)
        }
        return atan2(sine, cosine)
    }

    /// Décalage de cap gyro/vrai (radians) à chaque échantillon : les gyros dérivent en lacet, une constante unique
    /// pour tout le vol laisse donc le FPV s'éloigner du nez (même au roulage, où il n'y a ni dérapage ni vent
    /// relatif). Moyenne circulaire de (route GPS − cap gyro) sur ±`window` secondes, aux instants où la route GPS
    /// est fiable (vitesse > 30 km/h, faibles inclinaison et assiette). Robuste : une seconde passe écarte les
    /// mesures à plus de 12° de la première moyenne (GPS dégradé, bascule de source). Calculée toutes les secondes ;
    /// sans mesure valide, on reprend la dernière valeur connue, puis le décalage global.
    nonisolated static func hudYawOffsets(
        samples: [FlightSample], mountingPitch: Double, isInverted: Bool, window: Double = 30
    ) -> [Double] {
        let fallback = hudYawOffset(samples: samples, mountingPitch: mountingPitch, isInverted: isInverted)
        guard let first = samples.first, let last = samples.last else { return [] }

        // Mesures valides : (instant, route GPS − cap gyro).
        var times: [Double] = []
        var differences: [Double] = []
        for sample in samples where sample.speed > 30 {
            let attitude = sample.attitude(mountingPitch: mountingPitch, isInverted: isInverted)
            guard abs(attitude.roll) < 20, abs(attitude.pitch) < 20 else { continue }
            times.append(sample.elapsed)
            differences.append(
                sample.heading * .pi / 180 - sample.gyroNoseHeading(mountingPitch: mountingPitch, isInverted: isInverted)
            )
        }

        func circularMean(_ range: Range<Int>, around center: Double? = nil, within tolerance: Double = .pi) -> (Double, Int)? {
            var sine = 0.0, cosine = 0.0, kept = 0
            for index in range {
                if let center {
                    let gap = atan2(sin(differences[index] - center), cos(differences[index] - center))
                    guard abs(gap) <= tolerance else { continue }
                }
                sine += sin(differences[index])
                cosine += cos(differences[index])
                kept += 1
            }
            return kept > 0 ? (atan2(sine, cosine), kept) : nil
        }

        // Une valeur par seconde ; nil là où la fenêtre n'a pas assez de mesures.
        let steps = max(1, Int((last.elapsed - first.elapsed).rounded(.up)) + 1)
        var grid = [Double?](repeating: nil, count: steps)
        var low = 0
        var high = 0
        for step in 0..<steps {
            let time = first.elapsed + Double(step)
            while low < times.count, times[low] < time - window { low += 1 }
            while high < times.count, times[high] <= time + window { high += 1 }
            guard high - low >= 5, let (mean, _) = circularMean(low..<high) else { continue }
            if let (refined, kept) = circularMean(low..<high, around: mean, within: 12 * .pi / 180), kept >= 5 {
                grid[step] = refined
            } else {
                grid[step] = mean
            }
        }

        // Trous : dernière valeur connue ; avant la première : la première connue ; aucune : le décalage global.
        var previous: Double?
        for step in 0..<steps {
            if let value = grid[step] { previous = value } else { grid[step] = previous }
        }
        if let firstKnown = grid.compactMap({ $0 }).first {
            for step in 0..<steps where grid[step] == nil { grid[step] = firstKnown }
        }
        return samples.map { sample in
            let step = min(steps - 1, max(0, Int((sample.elapsed - first.elapsed).rounded())))
            return grid[step] ?? fallback
        }
    }

    /// Vitesse GPS (m/s) dans le repère des gyros (x ≈ est, y ≈ nord, z haut) : route corrigée de `yawOffset`.
    nonisolated func gpsVelocity(yawOffset: Double) -> SIMD3<Double> {
        let groundSpeed = speed / 3.6
        let track = heading * .pi / 180 - yawOffset
        return SIMD3<Double>(groundSpeed * sin(track), groundSpeed * cos(track), verticalSpeed * 0.3048 / 60)
    }

    /// Accélération inertielle (m/s², repère des gyros, z haut) : force spécifique de l'accéléromètre ramenée dans
    /// le monde par le quaternion, plus la gravité. nil si l'accéléromètre ou le quaternion sont inexploitables.
    nonisolated var inertialAcceleration: SIMD3<Double>? {
        let sensor = simd_quatd(ix: quaternionX, iy: quaternionY, iz: quaternionZ, r: quaternionW)
        let magnitude = simd_length(sensor.vector)
        let measured = SIMD3<Double>(accelerationX, accelerationY, accelerationZ)
        guard magnitude.isFinite, magnitude > 0.000_001, simd_length(measured) > 0.1,
              simd_length(measured) < 20 * 9.80665 else { return nil }
        let normalized = simd_quatd(vector: sensor.vector / magnitude)
        return normalized.act(measured) + SIMD3<Double>(0, 0, -9.80665)
    }

    /// Vitesse 3D (m/s, repère des gyros) de chaque échantillon, par filtre complémentaire : l'accélération
    /// inertielle propage la vitesse entre deux mesures (haute fréquence, sans retard), le GPS la recale à
    /// long terme (biais de l'accéléromètre, erreur d'attitude). Sans accélération exploitable, on retombe sur le GPS.
    nonisolated static func fusedVelocities(
        samples: [FlightSample], yawOffsets: [Double], timeConstant: Double = 0.8
    ) -> [SIMD3<Double>] {
        var result: [SIMD3<Double>] = []
        result.reserveCapacity(samples.count)
        var previousAcceleration: SIMD3<Double>?
        for (index, sample) in samples.enumerated() {
            let measured = sample.gpsVelocity(yawOffset: yawOffsets[index])
            let acceleration = sample.inertialAcceleration
            defer { previousAcceleration = acceleration }
            guard index > 0 else { result.append(measured); continue }
            let dt = sample.elapsed - samples[index - 1].elapsed
            // Trou ou horodatage incohérent : on repart du GPS.
            guard dt > 0, dt < 0.5, let acceleration else { result.append(measured); continue }
            let mean = previousAcceleration.map { ($0 + acceleration) / 2 } ?? acceleration
            let predicted = result[index - 1] + mean * dt
            let gain = 1 - exp(-dt / timeConstant)
            result.append(predicted + gain * (measured - predicted))
        }
        return result
    }

    nonisolated private func correctedOrientation(
        mountingPitch: Double,
        isInverted: Bool
    ) -> simd_quatd {
        var sensor = simd_quatd(
            ix: quaternionX,
            iy: quaternionY,
            iz: quaternionZ,
            r: quaternionW
        )
        let magnitude = simd_length(sensor.vector)
        if magnitude.isFinite, magnitude > 0.000_001 {
            sensor = simd_quatd(vector: sensor.vector / magnitude)
        } else {
            sensor = simd_quatd(angle: 0, axis: SIMD3<Double>(1, 0, 0))
        }

        let inversion = simd_quatd(
            angle: isInverted ? .pi : 0,
            axis: SIMD3<Double>(0, 1, 0)
        )
        let axisCorrection = simd_quatd(angle: -.pi / 2, axis: SIMD3<Double>(1, 0, 0))
        let mountingCorrection = simd_quatd(
            angle: -mountingPitch * .pi / 180,
            axis: SIMD3<Double>(1, 0, 0)
        )
        return sensor * inversion * axisCorrection * mountingCorrection
    }
}

struct Attitude: Sendable {
    let roll: Double
    let pitch: Double

    nonisolated init(roll: Double, pitch: Double) {
        self.roll = roll
        self.pitch = pitch
    }
}

struct FlightBookmark: Identifiable, Sendable {
    let id: UUID
    let name: String
    let frame: Int
    let displayTime: String
    /// Numéro Aresti enregistré dans bookmark.csv (4e colonne) : l'association suit le fichier d'un appareil à l'autre.
    let figureCode: String?

    nonisolated init(id: UUID = UUID(), name: String, frame: Int, displayTime: String, figureCode: String? = nil) {
        self.id = id
        self.name = name
        self.frame = frame
        self.displayTime = displayTime
        self.figureCode = figureCode
    }
}

struct METARWind: Sendable {
    let direction: Double?
    let speed: Double
    let gust: Double?

    nonisolated init?(report: String) {
        let pattern = #"^(\d{3}|VRB)(\d{2,3})(?:G(\d{2,3}))?(KT|MPS)$"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }

        let tokens = report.uppercased().split(whereSeparator: { $0.isWhitespace })
        guard let token = tokens.first(where: {
            let text = String($0)
            let range = NSRange(text.startIndex..., in: text)
            return expression.firstMatch(in: text, range: range)?.range == range
        }) else {
            return nil
        }

        let text = String(token)
        let fullRange = NSRange(text.startIndex..., in: text)
        guard let match = expression.firstMatch(in: text, range: fullRange),
              let speedRange = Range(match.range(at: 2), in: text),
              let parsedSpeed = Double(text[speedRange]),
              let unitRange = Range(match.range(at: 4), in: text) else {
            return nil
        }

        let multiplier = text[unitRange] == "MPS" ? 1.943_844 : 1
        if let directionRange = Range(match.range(at: 1), in: text) {
            let directionText = text[directionRange]
            direction = directionText == "VRB" ? nil : Double(directionText)
        } else {
            direction = nil
        }
        speed = parsedSpeed * multiplier

        if let gustRange = Range(match.range(at: 3), in: text),
           let parsedGust = Double(text[gustRange]) {
            gust = parsedGust * multiplier
        } else {
            gust = nil
        }
    }

    nonisolated func headwind(for heading: Double) -> Double? {
        guard let direction else { return nil }
        let relativeAngle = (heading - direction) * .pi / 180
        return speed * cos(relativeAngle)
    }

    nonisolated func crosswind(for heading: Double) -> Double? {
        guard let direction else { return nil }
        let relativeAngle = (heading - direction) * .pi / 180
        return speed * sin(relativeAngle)
    }
}

struct METARReading: Sendable {
    let date: Date
    let report: String
}

struct FlightBundle: Sendable {
    let url: URL
    let samples: [FlightSample]
    let bookmarks: [FlightBookmark]
    let metar: [METARReading]
}

enum FlightLoadError: LocalizedError {
    case missingFile(String)
    case emptyData
    case invalidCSV

    var errorDescription: String? {
        switch self {
        case .missingFile(let name):
            return "Le fichier \(name) est absent du bundle."
        case .emptyData:
            return "Le fichier merged_data.csv ne contient aucune donnée."
        case .invalidCSV:
            return "Le format de merged_data.csv n’est pas reconnu."
        }
    }
}

enum FlightBundleLoader {
    nonisolated static func load(
        from url: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) throws -> FlightBundle {
        let csvURL = url.appendingPathComponent("merged_data.csv")
        guard FileManager.default.fileExists(atPath: csvURL.path) else {
            throw FlightLoadError.missingFile("merged_data.csv")
        }

        // Weighted so the bar doesn't look done the moment the (usually quick,
        // already-local) byte read finishes: parsing hundreds of thousands of
        // CSV rows into `FlightSample`s is the slowest step for a large flight
        // log, so it gets the largest share of the range.
        try ensureFileIsDownloaded(csvURL) { fraction in progress(fraction * 0.2) }
        try Task.checkCancellation()
        let csv = try readFileTrackingProgress(csvURL) { fraction in progress(0.2 + fraction * 0.2) }
        let timestampFormatters = [
            "yyyy-MM-dd HH:mm:ss.SSSSSS",
            "yyyy-MM-dd HH:mm:ss.SSS",
            "yyyy-MM-dd HH:mm:ss"
        ].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFormatterWithoutFractions = ISO8601DateFormatter()
        isoFormatterWithoutFractions.formatOptions = [.withInternetDateTime]
        func timestamp(from text: String) -> Date? {
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            for formatter in timestampFormatters {
                if let date = formatter.date(from: normalized) { return date }
            }
            return isoFormatter.date(from: normalized)
                ?? isoFormatterWithoutFractions.date(from: normalized)
        }

        var columns: [String: Int] = [:]
        var samples: [FlightSample] = []
        samples.reserveCapacity(max(1_000, csv.utf8.count / 240))
        var firstTimestamp: Date?
        var segmentStartMilliseconds: Double?
        var segmentStartElapsed: TimeInterval = 0
        var previousMilliseconds: Double?
        var previousElapsed = -Double.infinity
        var isChronological = true
        var hasGPS2 = false
        var hasGPS3 = false
        var hasFGPXAttitude = false
        var hasSatellites = false
        var hasHDOP = false
        var offset = 0

        var isCancelled = false
        var lineNumber = 0
        var bytesConsumed = 0
        let totalBytes = max(1, csv.utf8.count)
        csv.enumerateLines { line, stop in
            bytesConsumed += line.utf8.count + 1
            lineNumber += 1
            if lineNumber.isMultiple(of: 2_000) {
                if Task.isCancelled {
                    isCancelled = true
                    stop = true
                    return
                }
                progress(0.4 + Double(bytesConsumed) / Double(totalBytes) * 0.6)
            }
            let row = CSVParser.fields(in: line)
            guard !row.isEmpty else { return }
            if columns.isEmpty {
                let headers = row.map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
                }
                columns = Dictionary(
                    uniqueKeysWithValues: headers.enumerated().map { ($1, $0) }
                )
                hasGPS2 = columns["gps2_lat"] != nil && columns["gps2_lon"] != nil
                hasGPS3 = columns["gps3_lat"] != nil && columns["gps3_lon"] != nil
                hasFGPXAttitude = columns["fgpx_quat_w"] != nil && columns["fgpx_acc_y"] != nil
                hasSatellites = columns["gps_sats"] != nil
                hasHDOP = columns["gps_hdop"] != nil
                return
            }

            func value(_ name: String) -> String {
                guard let index = columns[name], row.indices.contains(index) else { return "" }
                return row[index]
            }
            func number(_ name: String) -> Double {
                Double(value(name)) ?? 0
            }

            if firstTimestamp == nil {
                firstTimestamp = timestamp(from: value("timestamp"))
                segmentStartMilliseconds = Double(value("timestamp_ms"))
            }
            guard let origin = firstTimestamp else { return }

            let elapsed: TimeInterval
            if let milliseconds = Double(value("timestamp_ms")),
               let startMilliseconds = segmentStartMilliseconds {
                if let previousMilliseconds, milliseconds < previousMilliseconds {
                    guard let absoluteTimestamp = timestamp(from: value("timestamp")) else { return }
                    segmentStartElapsed = max(0, absoluteTimestamp.timeIntervalSince(origin))
                    segmentStartMilliseconds = milliseconds
                    elapsed = segmentStartElapsed
                } else {
                    elapsed = max(
                        0,
                        segmentStartElapsed + (milliseconds - startMilliseconds) / 1_000
                    )
                }
                previousMilliseconds = milliseconds
            } else if let parsedTimestamp = timestamp(from: value("timestamp")) {
                elapsed = max(0, parsedTimestamp.timeIntervalSince(origin))
            } else {
                return
            }
            let sampleTimestamp = origin.addingTimeInterval(elapsed)
            if elapsed < previousElapsed { isChronological = false }
            previousElapsed = elapsed

            samples.append(FlightSample(
                id: Int(row.first ?? "") ?? offset,
                timestamp: sampleTimestamp,
                elapsed: elapsed,
                latitude: number("gps_lat"),
                longitude: number("gps_lon"),
                altitude: number("gps_alt"),
                speed: number("gps_speed"),
                heading: number("gps_heading"),
                verticalSpeed: number("gps_fpm"),
                indicatedAirspeed: number("gps_ias"),
                windSpeed: number("era5_wind_speed"),
                windDirection: number("era5_wind_direction"),
                accelerationX: number("x4_acc_x"),
                accelerationY: number("x4_acc_y"),
                accelerationZ: number("x4_acc_z"),
                quaternionW: number("x4_quat_w"),
                quaternionX: number("x4_quat_x"),
                quaternionY: number("x4_quat_y"),
                quaternionZ: number("x4_quat_z"),
                gps2: hasGPS2 ? SecondaryGPS(
                    latitude: number("gps2_lat"),
                    longitude: number("gps2_lon"),
                    altitude: number("gps2_alt"),
                    speed: number("gps2_speed"),
                    heading: number("gps2_heading"),
                    verticalSpeed: number("gps2_fpm"),
                    indicatedAirspeed: number("gps2_ias")
                ) : nil,
                gps3: hasGPS3 ? SecondaryGPS(
                    latitude: number("gps3_lat"),
                    longitude: number("gps3_lon"),
                    altitude: number("gps3_alt"),
                    speed: number("gps3_speed"),
                    heading: number("gps3_heading"),
                    verticalSpeed: number("gps3_fpm"),
                    indicatedAirspeed: number("gps3_ias")
                ) : nil,
                fgpxAttitude: hasFGPXAttitude && !value("fgpx_quat_w").isEmpty ? FGPXAttitude(
                    quaternionW: number("fgpx_quat_w"),
                    quaternionX: number("fgpx_quat_x"),
                    quaternionY: number("fgpx_quat_y"),
                    quaternionZ: number("fgpx_quat_z"),
                    accelerationX: number("fgpx_acc_x"),
                    accelerationY: number("fgpx_acc_y"),
                    accelerationZ: number("fgpx_acc_z")
                ) : nil,
                satellites: hasSatellites ? Int(value("gps_sats")) : nil,
                hdop: hasHDOP ? Double(value("gps_hdop")) : nil
            ))
            offset += 1
        }
        if isCancelled { throw CancellationError() }
        progress(1)

        guard !samples.isEmpty else { throw FlightLoadError.emptyData }
        if !isChronological {
            samples.sort { $0.timestamp < $1.timestamp }
        }
        return FlightBundle(
            url: url,
            samples: samples,
            bookmarks: loadBookmarks(from: url.appendingPathComponent("bookmark.csv")),
            metar: loadMETAR(from: url.appendingPathComponent("metar.csv"))
        )
    }

    // Forces materialization of a file that may still be a placeholder on a cloud
    // drive (iCloud Drive, Google Drive, …) before attempting to read it, so the
    // slow part of opening a bundle shows up as visible, cancellable progress
    // instead of a silent block inside the first read call.
    nonisolated private static func ensureFileIsDownloaded(
        _ url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        guard (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true else {
            progress(1)
            return
        }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        while true {
            try Task.checkCancellation()
            let status = try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]
            ).ubiquitousItemDownloadingStatus
            if status == nil || status == .current {
                progress(1)
                return
            }
            progress(0.5)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    // Reads the file in chunks instead of a single `String(contentsOf:)` call so
    // callers get a real byte-based progress fraction and a chance to notice
    // cancellation while the data is still being pulled off slow storage.
    nonisolated private static func readFileTrackingProgress(
        _ url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            throw FlightLoadError.missingFile(url.lastPathComponent)
        }
        defer { try? handle.close() }

        let totalSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        var data = Data()
        data.reserveCapacity(totalSize > 0 ? totalSize : 1_000_000)
        let chunkSize = 2 * 1_024 * 1_024

        while true {
            try Task.checkCancellation()
            let chunk = handle.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            data.append(chunk)
            if totalSize > 0 {
                progress(Double(data.count) / Double(totalSize))
            }
        }
        progress(1)

        guard let string = String(data: data, encoding: .utf8) else {
            throw FlightLoadError.invalidCSV
        }
        return string
    }

    nonisolated static func loadBookmarks(from url: URL) -> [FlightBookmark] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return CSVParser.rows(in: text).dropFirst().compactMap { row in
            guard row.count >= 3, let frame = Int(row[2]) else { return nil }
            let code = row.count >= 4 ? row[3].trimmingCharacters(in: .whitespaces) : ""
            return FlightBookmark(name: row[1], frame: frame, displayTime: row[0], figureCode: code.isEmpty ? nil : code)
        }
    }

    nonisolated private static func loadMETAR(from url: URL) -> [METARReading] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let formatters = [
            "yyyy-MM-dd HH:mm:ss.SSSSSS",
            "yyyy-MM-dd HH:mm:ss.SSS",
            "yyyy-MM-dd HH:mm:ss"
        ].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFormatterWithoutFractions = ISO8601DateFormatter()
        isoFormatterWithoutFractions.formatOptions = [.withInternetDateTime]
        func date(from text: String) -> Date? {
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            for formatter in formatters {
                if let value = formatter.date(from: normalized) { return value }
            }
            return isoFormatter.date(from: normalized)
                ?? isoFormatterWithoutFractions.date(from: normalized)
        }

        return CSVParser.rows(in: text).dropFirst().compactMap { row in
            guard row.count >= 2, let date = date(from: row[0]) else { return nil }
            return METARReading(date: date, report: row[1])
        }.sorted { $0.date < $1.date }
    }
}

enum CSVParser {
    nonisolated static func fields(in line: String) -> [String] {
        guard line.contains("\"") else {
            return line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        }

        var fields: [String] = []
        var field = ""
        var insideQuotes = false
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if character == "\"" {
                let next = line.index(after: index)
                if insideQuotes, next < line.endIndex, line[next] == "\"" {
                    field.append("\"")
                    index = next
                } else {
                    insideQuotes.toggle()
                }
            } else if character == ",", !insideQuotes {
                fields.append(field)
                field = ""
            } else if character != "\r" {
                field.append(character)
            }
            index = line.index(after: index)
        }
        fields.append(field)
        return fields
    }

    nonisolated static func rows(in text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var insideQuotes = false
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            if character == "\"" {
                let next = text.index(after: index)
                if insideQuotes, next < text.endIndex, text[next] == "\"" {
                    field.append("\"")
                    index = next
                } else {
                    insideQuotes.toggle()
                }
            } else if character == ",", !insideQuotes {
                row.append(field)
                field = ""
            } else if character == "\n", !insideQuotes {
                row.append(field.trimmingCharacters(in: .newlines))
                if !row.allSatisfy({ $0.isEmpty }) { rows.append(row) }
                row = []
                field = ""
            } else if character != "\r" {
                field.append(character)
            }
            index = text.index(after: index)
        }

        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}

/// Décalage GPS par comparaison des deux IMU : l'IMU de la caméra (`x4_*`, Gyroflow) et celle du RaceBox
/// (`fgpx_*`). On corrèle la vitesse de rotation (angle entre deux quaternions à 0,1 s d'écart), indépendante
/// du repère et du calage. Les accélérations ne sont pas utilisées : celles de la caméra ne sont pas
/// corrélées à celles du RaceBox (mesuré sur un vol réel : |r| < 0,07 à tous les décalages).
/// Recherche grossière dans ±60 s, puis affinage au pas de 0,02 s et interpolation parabolique du pic.
/// Le RaceBox à l'instant t + décalage doit ressembler à la caméra à l'instant t.
enum IMUOffsetEstimator {
    /// `times` : instants des échantillons (s, croissants) ; `camera` / `raceBox` : attitude normalisée de chaque
    /// échantillon, nil quand elle est absente. Retourne le décalage (s) et sa corrélation de Pearson.
    nonisolated static func estimate(
        times: [Double], camera: [simd_quatd?], raceBox: [simd_quatd?]
    ) -> (offset: Double, correlation: Double)? {
        guard let first = times.first, let last = times.last,
              camera.count == times.count, raceBox.count == times.count else { return nil }
        let step = 0.02
        let count = Int((last - first) / step) + 1
        guard count > 1_500 else { return nil }

        // Rééchantillonnage à 50 Hz (échantillon le plus proche) ; rien là où une des deux attitudes manque.
        var hasValue = [Bool](repeating: false, count: count)
        var camQuat = [simd_quatd](repeating: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), count: count)
        var rbQuat = camQuat
        var index = 0
        for k in 0..<count {
            let time = first + Double(k) * step
            while index < times.count - 1, abs(times[index + 1] - time) <= abs(times[index] - time) { index += 1 }
            guard let cq = camera[index], let rq = raceBox[index] else { continue }
            camQuat[k] = cq
            rbQuat[k] = rq
            hasValue[k] = true
        }
        // Vitesse de rotation sur 0,1 s (rad) : angle de la rotation relative entre k et k + 5.
        let window = 5
        func rotationRate(_ q: [simd_quatd]) -> [Double] {
            var result = [Double](repeating: .nan, count: count)
            for k in 0..<(count - window) where hasValue[k] && hasValue[k + window] {
                result[k] = 2 * acos(min(1, abs(simd_dot(q[k], q[k + window]))))
            }
            return result
        }
        let camRate = rotationRate(camQuat)
        let rbRate = rotationRate(rbQuat)

        /// Corrélation de Pearson de camRate[k] et rbRate[k + lag] ; nil si trop peu de points.
        func correlation(lag: Int, stride: Int) -> Double? {
            var n = 0.0, sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0
            var k = max(0, -lag)
            let end = min(count, count - lag)
            while k < end {
                let x = camRate[k], y = rbRate[k + lag]
                if !x.isNaN, !y.isNaN {
                    n += 1; sumA += x; sumB += y; sumAA += x * x; sumBB += y * y; sumAB += x * y
                }
                k += stride
            }
            guard n > 200 else { return nil }
            let varianceA = sumAA - sumA * sumA / n
            let varianceB = sumBB - sumB * sumB / n
            guard varianceA > 1e-9, varianceB > 1e-9 else { return nil }
            return (sumAB - sumA * sumB / n) / (varianceA * varianceB).squareRoot()
        }

        // 1. Grossier : pas de 0,08 s sur ±60 s, un point sur quatre.
        let coarseStride = 4
        let maxLag = Int(60 / step)
        var bestLag: Int?
        var bestValue = -Double.infinity
        for lag in stride(from: -maxLag, through: maxLag, by: coarseStride) {
            guard let value = correlation(lag: lag, stride: coarseStride), value > bestValue else { continue }
            bestValue = value
            bestLag = lag
        }
        guard let coarse = bestLag else { return nil }

        // 2. Fin : pas de 0,02 s autour du pic grossier, tous les points.
        var fineLag = coarse
        var fineValue = -Double.infinity
        var values: [Int: Double] = [:]
        for lag in (coarse - coarseStride - 1)...(coarse + coarseStride + 1) where abs(lag) <= maxLag {
            guard let value = correlation(lag: lag, stride: 1) else { continue }
            values[lag] = value
            if value > fineValue { fineValue = value; fineLag = lag }
        }
        guard fineValue.isFinite else { return nil }

        // 3. Interpolation parabolique du pic (précision inférieure au pas).
        var refined = Double(fineLag)
        if let before = values[fineLag - 1], let after = values[fineLag + 1] {
            let denominator = before - 2 * fineValue + after
            if denominator < -1e-12 { refined += max(-0.5, min(0.5, 0.5 * (before - after) / denominator)) }
        }
        return (refined * step, fineValue)
    }
}
