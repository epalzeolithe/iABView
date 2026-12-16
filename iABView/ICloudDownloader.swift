import Foundation

/// Avancement du téléchargement iCloud d'un bundle.
struct ICloudDownloadProgress: Sendable {
    let downloadedFiles: Int
    let totalFiles: Int
    var fraction: Double { totalFiles > 0 ? Double(downloadedFiles) / Double(totalFiles) : 0 }
}

enum ICloudDownloadError: LocalizedError {
    case failed(file: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .failed(file, reason):
            return "Téléchargement iCloud impossible pour « \(file) » : \(reason)"
        }
    }
}

/// Déclenche le téléchargement des éléments d'un bundle stockés dans iCloud Drive (fichiers évincés)
/// et attend que tous soient disponibles localement.
enum ICloudDownloader {
    /// Retourne dès que tout est local. Appelle `onProgress` seulement si un téléchargement est nécessaire.
    nonisolated static func ensureLocal(
        _ root: URL,
        onProgress: @escaping @Sendable (ICloudDownloadProgress) -> Void
    ) async throws {
        var started = Set<URL>()
        var reportedDownload = false
        while true {
            try Task.checkCancellation()
            let state = try scan(root, started: &started)
            if state.pending == 0 {
                if reportedDownload { onProgress(ICloudDownloadProgress(downloadedFiles: state.total, totalFiles: state.total)) }
                return
            }
            reportedDownload = true
            onProgress(ICloudDownloadProgress(downloadedFiles: state.total - state.pending, totalFiles: state.total))
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private nonisolated static func scan(
        _ root: URL, started: inout Set<URL>
    ) throws -> (total: Int, pending: Int) {
        var total = 0
        var pending = 0
        let manager = FileManager.default

        func request(_ url: URL) throws {
            guard started.insert(url).inserted else { return }
            try manager.startDownloadingUbiquitousItem(at: url)
        }

        // Le bundle lui-même peut n'exister que sous forme de placeholder « .nom.icloud ».
        if !manager.fileExists(atPath: root.path) {
            let placeholder = root.deletingLastPathComponent()
                .appendingPathComponent("." + root.lastPathComponent + ".icloud")
            if manager.fileExists(atPath: placeholder.path) {
                try request(root)
                return (1, 1)
            }
            return (0, 0)
        }

        let keys: [URLResourceKey] = [
            .isDirectoryKey, .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey,
        ]
        guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else {
            return (0, 0)
        }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 {
                let original = url.deletingLastPathComponent()
                    .appendingPathComponent(String(name.dropFirst().dropLast(7)))
                total += 1
                pending += 1
                try request(original)
                continue
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { continue }
            total += 1
            // Statut nil : fichier local sans suivi de téléchargement (ex. dossier « détaché » d'iCloud Bureau/Documents) ;
            // startDownloadingUbiquitousItem échouerait alors avec « n'existe pas » alors que le fichier est présent.
            guard values?.isUbiquitousItem == true,
                  let status = values?.ubiquitousItemDownloadingStatus,
                  status != .current else { continue }
            if let error = values?.ubiquitousItemDownloadingError {
                throw ICloudDownloadError.failed(file: name, reason: error.localizedDescription)
            }
            pending += 1
            try request(url)
        }
        return (total, pending)
    }
}
