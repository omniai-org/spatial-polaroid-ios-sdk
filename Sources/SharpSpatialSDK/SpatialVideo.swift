import AVFoundation
import CoreVideo
import Metal

public enum SpatialVideo {
    /// Renders a four-second loop through the same Metal pipeline used for interactive playback.
    public static func export(_ scene: SharpScene, to url: URL) async throws {
        try await export(scene, to: url, photo: nil)
    }

    /// Supplies source detail at export resolution without changing the preview mesh.
    public static func export(_ scene: SharpScene, to url: URL, photo: SharpPhoto?) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await render(scene, to: url, photo: photo)
        }.value
    }

    private static func render(_ scene: SharpScene, to url: URL, photo: SharpPhoto?) async throws {
        let available = photo != nil && scene.detailMask != nil
        let landscape = scene.width >= scene.height
        let capWidth = landscape ? 1920.0 : 1080.0
        let capHeight = landscape ? 1080.0 : 1920.0
        let scale = available ? min(capWidth / Double(scene.width), capHeight / Double(scene.height)) : 1
        let width = max(2, Int(Double(scene.width) * scale / 2) * 2)
        let height = max(2, Int(Double(scene.height) * scale / 2) * 2)
        let detail = try photo.flatMap { try scene.metal.exportTextures(scene, photo: $0, width: width, height: height) }
        let frames: Int32 = 120
        let fps: Int32 = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: available ? 16_000_000 : 7_000_000],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw SharpError.video }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SharpError.video }
        writer.startSession(atSourceTime: .zero)
        var success = false
        defer {
            if !success {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = scene.metal.device.makeTexture(descriptor: descriptor),
              let pool = adaptor.pixelBufferPool else { throw SharpError.video }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        for frame in 0..<frames {
            let waitStart = ProcessInfo.processInfo.systemUptime
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime-waitStart < 10 else {
                    throw writer.error ?? SharpError.video
                }
                try await Task.sleep(for: .milliseconds(8))
            }
            try autoreleasepool {
                let angle = Float(frame)/Float(frames)*2*Float.pi
                let move = SIMD2<Float>(0.055*sin(angle), 0.018*(1-cos(angle)))
                guard let command = scene.metal.queue.makeCommandBuffer() else { throw SharpError.metal }
                try scene.metal.encode(scene, in: command, pass: pass, move: move, detail: detail)
                command.commit()
                command.waitUntilCompleted()
                guard command.status == .completed else { throw command.error ?? SharpError.metal }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { throw SharpError.video }
                guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw SharpError.video }
                texture.getBytes(CVPixelBufferGetBaseAddress(buffer)!, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                 from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: fps)) else {
                    throw writer.error ?? SharpError.video
                }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: fps))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SharpError.video }
        success = true
    }
}
