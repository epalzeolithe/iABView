import AVFoundation
import CoreVideo
import Metal

/// Élément de lecture construit depuis des .insv : ses images sont deux fisheyes côte à côte
/// (objectif de gauche | objectif de droite), à convertir en équirectangulaire pour la sphère.
final class Video360DualFisheyeItem: AVPlayerItem, @unchecked Sendable {}

/// Lecture directe des fichiers .insv d'origine embarqués dans l'ABV (sous-dossier `insv`).
enum InsvVideo360 {
    /// Sous-dossier de l'ABV qui contient les .insv.
    static let folderName = "insv"

    /// Les .insv sont des MP4 : l'extension n'est pas reconnue, on force donc le type MIME.
    private static let assetOptions: [String: Any] = [AVURLAssetOverrideMIMETypeKey: "video/mp4"]

    /// Fichiers .insv de l'ABV, dans l'ordre chronologique des noms (comme à la création).
    static func files(in bundle: URL) -> [URL] {
        let folder = bundle.appendingPathComponent(folderName, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names
            .filter { $0.lowercased().hasSuffix(".insv") && !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { folder.appendingPathComponent($0) }
    }

    /// Assemble les .insv bout à bout et juxtapose leurs deux flux vidéo (comme le `hstack` de la conversion).
    /// Renvoie nil si les fichiers n'ont pas deux flux vidéo lisibles.
    static func makePlayerItem(from files: [URL]) async -> AVPlayerItem? {
        guard !files.isEmpty else { return nil }
        let composition = AVMutableComposition()
        var trackA: AVMutableCompositionTrack?
        var trackB: AVMutableCompositionTrack?
        var tileSize = CGSize.zero
        var frameRate: Float = 0
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        var cursor = CMTime.zero

        do {
            for file in files {
                let asset = AVURLAsset(url: file, options: assetOptions)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard tracks.count >= 2 else { return nil }
                let duration = try await asset.load(.duration)
                let size = try await tracks[0].load(.naturalSize)
                if tileSize == .zero {
                    tileSize = size
                    frameRate = try await tracks[0].load(.nominalFrameRate)
                }
                let range = CMTimeRange(start: .zero, duration: duration)
                if trackA == nil {
                    trackA = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    trackB = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                }
                guard let trackA, let trackB else { return nil }
                try trackA.insertTimeRange(range, of: tracks[0], at: cursor)
                try trackB.insertTimeRange(range, of: tracks[1], at: cursor)

                let left = AVMutableVideoCompositionLayerInstruction(assetTrack: trackA)
                let right = AVMutableVideoCompositionLayerInstruction(assetTrack: trackB)
                right.setTransform(CGAffineTransform(translationX: tileSize.width, y: 0), at: .zero)
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: cursor, duration: duration)
                instruction.layerInstructions = [left, right]
                instructions.append(instruction)
                cursor = CMTimeAdd(cursor, duration)
            }
        } catch {
            return nil
        }
        guard tileSize.width > 0, tileSize.height > 0 else { return nil }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: tileSize.width * 2, height: tileSize.height)
        let rate = frameRate > 0 ? frameRate : 30
        videoComposition.frameDuration = CMTime(value: 1_000, timescale: CMTimeScale((Double(rate) * 1_000).rounded()))
        videoComposition.instructions = instructions
        let item = Video360DualFisheyeItem(asset: composition)
        item.videoComposition = videoComposition
        return item
    }
}

/// Convertit l'image double fisheye (ih_fov 193°, comme `v360` de la conversion ffmpeg) en équirectangulaire,
/// sur le GPU, avant que SceneKit la plaque sur la sphère.
final class DualFisheyeConverter {
    static let outputSize = (width: 4096, height: 2048)

    private let pipeline: MTLComputePipelineState
    /// Texture sRGB lue par SceneKit, et sa vue brute dans laquelle le noyau écrit (l'encodage reste celui de la vidéo).
    let output: MTLTexture
    private let outputRaw: MTLTexture

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void dualFisheyeToEquirect(texture2d<float, access::sample> src [[texture(0)]],
                                      texture2d<float, access::write> dst [[texture(1)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        float outW = dst.get_width(), outH = dst.get_height();
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float lon = ((gid.x + 0.5) / outW * 2.0 - 1.0) * M_PI_F;
        float lat = M_PI_F / 2.0 - (gid.y + 0.5) / outH * M_PI_F;
        float3 d = float3(cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon));
        // Objectif de droite au centre de l'équirectangulaire, objectif de gauche derrière.
        float centerX = 0.75;
        if (d.z < 0.0) {
            d = float3(-d.x, d.y, -d.z);
            centerX = 0.25;
        }
        float theta = acos(clamp(d.z, -1.0, 1.0));
        float phi = atan2(d.y, d.x);
        float radius = theta / (96.5 * M_PI_F / 180.0);
        float srcW = src.get_width(), srcH = src.get_height();
        // Chaque fisheye est inscrit dans un carré de côté srcH.
        float2 uv = float2(centerX + radius * cos(phi) * (srcH * 0.5) / srcW,
                           0.5 - radius * sin(phi) * 0.5);
        dst.write(src.sample(linearSampler, uv), gid);
    }
    """

    init?(device: MTLDevice) {
        guard let library = try? device.makeLibrary(source: Self.source, options: nil),
              let function = library.makeFunction(name: "dualFisheyeToEquirect"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: Self.outputSize.width, height: Self.outputSize.height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
        descriptor.storageMode = .private
        guard let output = device.makeTexture(descriptor: descriptor),
              let raw = output.makeTextureView(pixelFormat: .bgra8Unorm) else { return nil }
        self.pipeline = pipeline
        self.output = output
        self.outputRaw = raw
    }

    /// Encode la conversion dans la file de SceneKit : elle s'exécute avant le rendu de l'image.
    func encode(source: MTLTexture, on queue: MTLCommandQueue) {
        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(outputRaw, index: 1)
        let group = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: Self.outputSize.width, height: Self.outputSize.height, depth: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        encoder.endEncoding()
        commandBuffer.commit()
    }
}
