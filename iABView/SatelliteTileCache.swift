import CoreLocation
import Foundation
import MapKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Tuiles satellite des chase cams : grille géographique fixe (deux vols sur le même terrain demandent
/// les mêmes tuiles) et cache disque dans `Caches/` (JPEG), purgé à plus de 30 jours ou 500 Mo.
enum SatelliteTileCache {
    static let metersPerDegree = 111_320.0
    private static let maximumAge: TimeInterval = 30 * 24 * 3_600
    private static let maximumBytes = 500 * 1_024 * 1_024

    // MARK: Grille

    /// Pas en longitude (degrés) d'une tuile de `side` mètres à la latitude `latitude`.
    private static func longitudeStep(side: Double, latitude: Double) -> Double {
        side / (metersPerDegree * max(0.05, cos(latitude * .pi / 180)))
    }

    /// Centres des `gridSize`×`gridSize` tuiles de `side` mètres autour de `coordinate`, sur la grille fixe
    /// (lignes à pas constant en latitude, colonnes à pas constant en mètres au sein de chaque ligne).
    static func mosaicTiles(around coordinate: CLLocationCoordinate2D, side: Double, gridSize: Int) -> [CLLocationCoordinate2D] {
        let half = gridSize / 2
        let latitudeStep = side / metersPerDegree
        let centerRow = Int((coordinate.latitude / latitudeStep).rounded())
        var centers: [CLLocationCoordinate2D] = []
        for rowOffset in -half...half {
            let latitude = Double(centerRow + rowOffset) * latitudeStep
            let step = longitudeStep(side: side, latitude: latitude)
            let centerColumn = Int((coordinate.longitude / step).rounded())
            for columnOffset in -half...half {
                centers.append(CLLocationCoordinate2D(
                    latitude: latitude, longitude: Double(centerColumn + columnOffset) * step
                ))
            }
        }
        return centers
    }

    /// Tuile de la grille fixe voisine (`columnOffset`, `rowOffset`) de celle qui contient `coordinate` :
    /// sa clé (colonne, ligne) et son centre.
    static func cell(
        around coordinate: CLLocationCoordinate2D, columnOffset: Int, rowOffset: Int, side: Double
    ) -> (key: SIMD2<Int>, center: CLLocationCoordinate2D) {
        let row = Int((coordinate.latitude / (side / metersPerDegree)).rounded()) + rowOffset
        let latitude = Double(row) * side / metersPerDegree
        let step = longitudeStep(side: side, latitude: latitude)
        let column = Int((coordinate.longitude / step).rounded()) + columnOffset
        return (SIMD2(column, row), CLLocationCoordinate2D(latitude: latitude, longitude: Double(column) * step))
    }

    // MARK: Cache disque

    private static let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = base.appendingPathComponent("SatelliteTiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Une seule purge par lancement, en arrière-plan.
        Task.detached(priority: .background) { purge(in: url) }
        return url
    }()

    private static func fileURL(center: CLLocationCoordinate2D, side: Double, pixels: Int) -> URL {
        let name = String(format: "%.6f_%.6f_%d_%d.jpg", center.latitude, center.longitude, Int(side), pixels)
        return directory.appendingPathComponent(name)
    }

    /// Image satellite carrée de `side` mètres centrée sur `center` : lue sur disque si elle y est,
    /// sinon demandée à MapKit puis enregistrée.
    static func image(center: CLLocationCoordinate2D, side: Double, pixels: Int) async -> PlatformImage? {
        let url = fileURL(center: center, side: side, pixels: pixels)
        let cached = await Task.detached(priority: .utility) { () -> Data? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            // Date de dernier usage : sert à la purge.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return data
        }.value
        if let cached, let image = PlatformImage(data: cached) { return image }

        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: center, latitudinalMeters: side, longitudinalMeters: side)
        options.mapType = .satellite
        options.size = CGSize(width: pixels, height: pixels)
        guard let image = try? await MKMapSnapshotter(options: options).start().image else { return nil }
        if let data = jpegData(from: image) {
            Task.detached(priority: .utility) { try? data.write(to: url, options: .atomic) }
        }
        return image
    }

    private static func jpegData(from image: PlatformImage) -> Data? {
        #if os(macOS)
        guard let tiff = image.tiffRepresentation, let representation = NSBitmapImageRep(data: tiff) else { return nil }
        return representation.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        #else
        return image.jpegData(compressionQuality: 0.85)
        #endif
    }

    /// Supprime les tuiles de plus de 30 jours, puis les plus anciennes au-delà de 500 Mo.
    private static func purge(in directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys
        ) else { return }
        var entries: [(url: URL, date: Date, size: Int)] = []
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(date) > maximumAge {
                try? FileManager.default.removeItem(at: file)
            } else {
                entries.append((file, date, values?.fileSize ?? 0))
            }
        }
        var total = entries.reduce(0) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.date < $1.date }) where total > maximumBytes {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    #if os(macOS)
    typealias PlatformImage = NSImage
    #else
    typealias PlatformImage = UIImage
    #endif
}
