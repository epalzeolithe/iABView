import Foundation

/// Liens `iabview://` reconnus par l'app :
/// - `iabview://` : lance l'app (ou la met au premier plan) ;
/// - `iabview://open?path=/chemin/vers/MonVol.abv` : ouvre le vol situé à ce chemin ;
/// - `iabview://open?name=MonVol.abv` : ouvre un des derniers vols, désigné par son nom.
enum DeepLink: Equatable {
    case launch
    case openPath(String)
    case openRecent(name: String)
    case invalid

    nonisolated static let scheme = "iabview"

    /// `nil` si l'URL n'utilise pas le schéma de l'app (fichier ouvert depuis le Finder, par exemple).
    nonisolated init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            self = .invalid
            return
        }

        let action = (components.host ?? "").lowercased()
        func value(_ name: String) -> String? {
            components.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }

        switch action {
        case "":
            self = components.path.isEmpty || components.path == "/" ? .launch : .invalid
        case "open":
            if let path = value("path") {
                let expanded = (path as NSString).expandingTildeInPath
                self = expanded.hasPrefix("/") ? .openPath(expanded) : .invalid
            } else if let name = value("name") {
                self = .openRecent(name: name)
            } else {
                self = .invalid
            }
        default:
            self = .invalid
        }
    }
}
