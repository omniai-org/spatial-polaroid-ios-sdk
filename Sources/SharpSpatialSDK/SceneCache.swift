import Foundation
import Metal

final class SceneCache: @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()

    init(directory: URL) { self.directory = directory }

    func read(_ key: String, photo: SharpPhoto, metal: SharpMetal) throws -> SharpScene {
        let file = directory.appendingPathComponent(key)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let (photoWidth, photoHeight) = SharpMetal.size(for: photo)
        let pad = SharpMetal.padding(width: photoWidth, height: photoHeight)
        let width = photoWidth + 2 * pad, height = photoHeight + 2 * pad
        let bytesPerSlice = width*height*8
        guard data.count == 4+bytesPerSlice*(SharpMetal.layerCount*2+1) else { throw SharpError.archive }
        let reference = data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        guard reference.isFinite, reference > 0 else { throw SharpError.archive }
        let color = try metal.layers(width: width, height: height, usage: .shaderRead, storage: .shared)
        let moment = try metal.layers(width: width, height: height, usage: .shaderRead, storage: .shared)
        let backdrop = try metal.backdropTexture(width: width, height: height)
        data.withUnsafeBytes { raw in
            var offset = 4
            for texture in [color, moment] {
                for slice in 0..<SharpMetal.layerCount {
                    texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: slice,
                                    withBytes: raw.baseAddress!+offset, bytesPerRow: width*8, bytesPerImage: bytesPerSlice)
                    offset += bytesPerSlice
                }
            }
            backdrop.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                             withBytes: raw.baseAddress!+offset, bytesPerRow: width*8)
        }
        try metal.finishBackdrop(backdrop)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return try SharpScene(metal: metal, color: color, moment: moment, backdrop: backdrop, width: photoWidth,
                              height: photoHeight, reference: reference, focal: Float(photoWidth) * photo.disparityFactor)
    }

    func write(_ scene: SharpScene, key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(key)
        let width = scene.color.width, height = scene.color.height
        let sliceBytes = width*height*8
        var reference = scene.reference
        var data = withUnsafeBytes(of: &reference) { Data($0) }
        var buffer = Data(count: sliceBytes)
        data.reserveCapacity(4+(2*SharpMetal.layerCount+1)*sliceBytes)
        for texture in [scene.color, scene.moment] {
            for slice in 0..<SharpMetal.layerCount {
                buffer.withUnsafeMutableBytes { raw in
                    texture.getBytes(raw.baseAddress!, bytesPerRow: width*8, bytesPerImage: sliceBytes,
                                     from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: slice)
                }
                data.append(buffer)
            }
        }
        buffer.withUnsafeMutableBytes { raw in
            scene.backdrop.getBytes(raw.baseAddress!, bytesPerRow: width*8,
                                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        data.append(buffer)
        try data.write(to: file, options: .atomic)
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                              options: [.skipsHiddenFiles])
        let oldest = files.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.dropFirst(5)
        for (url, _) in oldest { try? fm.removeItem(at: url) }
    }
}
