import Foundation
import Metal
import SharpLayerGeometry
import simd

struct SharpExportTextures {
    let mask: MTLTexture
    let original: MTLTexture
    let reference: MTLTexture
}

struct SharpLayerMesh {
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let count: Int
    let slice: UInt32
}

public final class SharpScene: @unchecked Sendable {
    public let width: Int
    public let height: Int
    let metal: SharpMetal
    let color: MTLTexture
    let moment: MTLTexture
    let reference: Float
    let focal: Float
    let meshes: [SharpLayerMesh]
    let backdrop: MTLTexture
    let detailMask: MTLTexture?

    init(metal: SharpMetal, color: MTLTexture, moment: MTLTexture, backdrop: MTLTexture,
         width: Int, height: Int, reference: Float, focal: Float, detailMask: MTLTexture? = nil) throws {
        self.metal = metal
        self.color = color
        self.moment = moment
        self.backdrop = backdrop
        self.detailMask = detailMask
        self.reference = reference
        self.focal = focal
        self.width = width
        self.height = height
        meshes = try metal.makeMeshes(color: color, moment: moment, focal: focal)
    }
}

final class SharpMetal: @unchecked Sendable {
    static let layerCount = 16
    static let longEdge = 896
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let bakePipeline: MTLRenderPipelineState
    private let photoPipeline: MTLComputePipelineState
    private let visibilityPipeline: MTLComputePipelineState
    private let expansionPipeline: MTLComputePipelineState
    private let backdropSeedPipeline: MTLComputePipelineState
    private let backdropPipeline: MTLRenderPipelineState
    private let playbackPipeline: MTLRenderPipelineState
    private let exportPipeline: MTLRenderPipelineState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SharpError.metal
        }
        self.device = device
        self.queue = queue
        let library = try device.makeDefaultLibrary(bundle: .module)
        let bake = MTLRenderPipelineDescriptor()
        bake.vertexFunction = library.makeFunction(name: "vertexSplat")
        bake.fragmentFunction = library.makeFunction(name: "jointPass")
        for index in 0..<2 {
            let attachment = bake.colorAttachments[index]!
            attachment.pixelFormat = .rgba16Float
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .sourceAlpha
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        bakePipeline = try device.makeRenderPipelineState(descriptor: bake)
        func compute(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw SharpError.metal }
            return try device.makeComputePipelineState(function: function)
        }
        photoPipeline = try compute("attachPhoto")
        visibilityPipeline = try compute("visibleDisparity")
        expansionPipeline = try compute("expandOccluder")
        backdropSeedPipeline = try compute("seedBackdrop")
        let backdrop = MTLRenderPipelineDescriptor()
        backdrop.vertexFunction = library.makeFunction(name: "pictureVertex")
        backdrop.fragmentFunction = library.makeFunction(name: "backdropFragment")
        backdrop.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        backdropPipeline = try device.makeRenderPipelineState(descriptor: backdrop)

        let playback = MTLRenderPipelineDescriptor()
        playback.vertexFunction = library.makeFunction(name: "layerVertex")
        playback.fragmentFunction = library.makeFunction(name: "layerFragment")
        let attachment = playback.colorAttachments[0]!
        attachment.pixelFormat = .bgra8Unorm_srgb
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        playbackPipeline = try device.makeRenderPipelineState(descriptor: playback)
        playback.fragmentFunction = library.makeFunction(name: "exportLayerFragment")
        exportPipeline = try device.makeRenderPipelineState(descriptor: playback)
    }

    static func size(for photo: SharpPhoto) -> (Int, Int) {
        let w = photo.image.width, h = photo.image.height
        let scale = min(1, Double(longEdge)/Double(max(w, h)))
        return (max(2, Int(Double(w)*scale)), max(2, Int(Double(h)*scale)))
    }

    static func padding(width: Int, height: Int) -> Int {
        max(2, max(width, height) / 10)
    }

    func layers(width: Int, height: Int, usage: MTLTextureUsage, storage: MTLStorageMode) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = Self.layerCount
        descriptor.usage = usage
        descriptor.storageMode = storage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw SharpError.metal }
        return texture
    }

    func original(_ photo: SharpPhoto, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw SharpError.metal }
        let bytes = try SharpPhoto.rgba(photo.image, width: width, height: height)
        bytes.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: width*4)
        }
        return texture
    }

    func exportTextures(_ scene: SharpScene, photo: SharpPhoto, width: Int, height: Int) throws -> SharpExportTextures? {
        guard let mask = scene.detailMask else { return nil }
        let source = try original(photo, width: width, height: height)
        let reference = try original(photo, width: scene.width, height: scene.height)
        return SharpExportTextures(mask: mask, original: source, reference: reference)
    }

    func bake(_ gaussians: [Float], count: Int, photo: SharpPhoto) throws -> SharpScene {
        let (photoWidth, photoHeight) = Self.size(for: photo)
        let pad = Self.padding(width: photoWidth, height: photoHeight)
        let width = photoWidth + 2 * pad, height = photoHeight + 2 * pad
        let focal = Float(photoWidth) * photo.disparityFactor
        let splatBytes = count*12*MemoryLayout<Float>.stride
        guard let splats = device.makeBuffer(length: splatBytes, options: .storageModeShared),
              let command = queue.makeCommandBuffer() else { throw SharpError.metal }
        var offsets = [UInt32](repeating: 0, count: Self.layerCount+1)
        var reference: Float = 0
        let projected = sharpProject(gaussians, UInt32(count), Int32(photoWidth), Int32(photoHeight), Int32(pad),
                                     splats.contents().assumingMemoryBound(to: Float.self), &offsets, &reference)
        guard projected > 0, reference.isFinite, reference > 0 else { throw SharpError.output }

        let original = try original(photo, width: photoWidth, height: photoHeight)
        let predicted = try layers(width: width, height: height, usage: [.renderTarget, .shaderRead], storage: .private)
        let moment = try layers(width: width, height: height, usage: [.renderTarget, .shaderRead], storage: .shared)
        let color = try layers(width: width, height: height, usage: [.shaderRead, .shaderWrite], storage: .shared)
        for layer in 0..<Self.layerCount {
            let pass = MTLRenderPassDescriptor()
            for (index, texture) in [predicted, moment].enumerated() {
                let attachment = pass.colorAttachments[index]!
                attachment.texture = texture
                attachment.slice = layer
                attachment.loadAction = .clear
                attachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
                attachment.storeAction = .store
            }
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw SharpError.metal }
            let instances = Int(offsets[layer+1]-offsets[layer])
            if instances > 0 {
                var size = SIMD2<Float>(Float(width), Float(height))
                encoder.setRenderPipelineState(bakePipeline)
                encoder.setVertexBuffer(splats, offset: 0, index: 0)
                encoder.setVertexBytes(&size, length: MemoryLayout.size(ofValue: size), index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                       instanceCount: instances, baseInstance: Int(offsets[layer]))
            }
            encoder.endEncoding()
        }
        let guardSpec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: width,
                                                                 height: height, mipmapped: false)
        guardSpec.storageMode = .private
        guardSpec.usage = [.shaderRead, .shaderWrite]
        guard let visibility = device.makeTexture(descriptor: guardSpec),
              let horizontal = device.makeTexture(descriptor: guardSpec),
              let guardBand = device.makeTexture(descriptor: guardSpec)
        else { throw SharpError.metal }
        try dispatch(visibilityPipeline, command: command, output: visibility) { encoder in
            encoder.setTexture(moment, index: 0)
            encoder.setTexture(visibility, index: 1)
        }
        for (source, target, direction) in [(visibility, horizontal, SIMD2<Int32>(1, 0)),
                                             (horizontal, guardBand, SIMD2<Int32>(0, 1))] {
            try dispatch(expansionPipeline, command: command, output: target) { encoder in
                var axis = direction
                encoder.setTexture(source, index: 0)
                encoder.setTexture(target, index: 1)
                encoder.setBytes(&axis, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
            }
        }

        let maskSpec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: photoWidth,
                                                                 height: photoHeight, mipmapped: false)
        maskSpec.usage = [.shaderRead, .shaderWrite]
        maskSpec.storageMode = .private
        guard let detailMask = device.makeTexture(descriptor: maskSpec) else { throw SharpError.metal }
        try dispatch(photoPipeline, command: command, output: color) { encoder in
            var photoPadding = UInt32(pad)
            var sameSurface = reference / max(1, focal * 0.04)
            encoder.setTexture(predicted, index: 0)
            encoder.setTexture(original, index: 1)
            encoder.setTexture(color, index: 2)
            encoder.setTexture(moment, index: 3)
            encoder.setTexture(guardBand, index: 4)
            encoder.setTexture(detailMask, index: 5)
            encoder.setBytes(&photoPadding, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.setBytes(&sameSurface, length: MemoryLayout<Float>.stride, index: 1)
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? SharpError.metal }
        let backdrop = try makeBackdrop(color: predicted, moment: moment, reference: reference)
        return try SharpScene(metal: self, color: color, moment: moment, backdrop: backdrop,
                              width: photoWidth, height: photoHeight, reference: reference, focal: focal, detailMask: detailMask)
    }

    private func dispatch(_ pipeline: MTLComputePipelineState, command: MTLCommandBuffer,
                          output: MTLTexture, setup: (MTLComputeCommandEncoder) -> Void) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw SharpError.metal }
        encoder.setComputePipelineState(pipeline)
        setup(encoder)
        encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
    }

    func backdropTexture(width: Int, height: Int) throws -> MTLTexture {
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width,
                                                            height: height, mipmapped: true)
        spec.storageMode = .shared
        spec.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: spec) else { throw SharpError.metal }
        return texture
    }

    private func makeBackdrop(color: MTLTexture, moment: MTLTexture, reference: Float) throws -> MTLTexture {
        let texture = try backdropTexture(width: color.width, height: color.height)
        guard let command = queue.makeCommandBuffer() else { throw SharpError.metal }
        try dispatch(backdropSeedPipeline, command: command, output: texture) { encoder in
            var disparity = reference
            encoder.setTexture(color, index: 0)
            encoder.setTexture(moment, index: 1)
            encoder.setTexture(texture, index: 2)
            encoder.setBytes(&disparity, length: MemoryLayout<Float>.stride, index: 0)
        }
        try finishBackdrop(texture, command: command)
        return texture
    }

    func finishBackdrop(_ texture: MTLTexture, command pending: MTLCommandBuffer? = nil) throws {
        guard let command = pending ?? queue.makeCommandBuffer() else { throw SharpError.metal }
        guard let blit = command.makeBlitCommandEncoder() else { throw SharpError.metal }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? SharpError.metal }
    }

    func makeMeshes(color: MTLTexture, moment: MTLTexture, focal: Float) throws -> [SharpLayerMesh] {
        let width = color.width, height = color.height
        let step = 4
        let columns = (width + step - 1) / step
        let rows = (height + step - 1) / step
        let region = MTLRegionMake2D(0, 0, width, height)
        let rowBytes = width * 8
        let sliceBytes = rowBytes * height
        var rgba = [UInt16](repeating: 0, count: width * height * 4)
        var moments = rgba
        var vertices = [Float](repeating: 0, count: (columns + 1) * (rows + 1) * 5)
        var indices = [UInt32](repeating: 0, count: columns * rows * 6)
        var meshes: [SharpLayerMesh] = []
        for slice in 0..<Self.layerCount {
            rgba.withUnsafeMutableBytes {
                color.getBytes($0.baseAddress!, bytesPerRow: rowBytes, bytesPerImage: sliceBytes,
                               from: region, mipmapLevel: 0, slice: slice)
            }
            moments.withUnsafeMutableBytes {
                moment.getBytes($0.baseAddress!, bytesPerRow: rowBytes, bytesPerImage: sliceBytes,
                                from: region, mipmapLevel: 0, slice: slice)
            }
            let count = Int(sharpSealedMesh(rgba, moments, Int32(width), Int32(height), Int32(step),
                                            focal, &vertices, &indices))
            guard count > 0 else { continue }
            let vertexCount = Int(indices[..<count].max()!) + 1
            guard let vertexBuffer = device.makeBuffer(bytes: vertices, length: vertexCount * 5 * 4),
                  let indexBuffer = device.makeBuffer(bytes: indices, length: count * 4)
            else { throw SharpError.metal }
            meshes.append(SharpLayerMesh(vertices: vertexBuffer, indices: indexBuffer, count: count, slice: UInt32(slice)))
        }
        return meshes
    }

    func encode(_ scene: SharpScene, in command: MTLCommandBuffer, pass: MTLRenderPassDescriptor,
                move: SIMD2<Float>, sweep: SIMD2<Float> = .zero, detail: SharpExportTextures? = nil) throws {
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw SharpError.metal }
        encoder.setRenderPipelineState(backdropPipeline)
        encoder.setFragmentTexture(scene.backdrop, index: 0)
        var crop = SIMD2<Float>(Float(scene.width) / Float(scene.backdrop.width),
                                Float(scene.height) / Float(scene.backdrop.height))
        encoder.setFragmentBytes(&crop, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        let sx = 2 * scene.focal / Float(scene.width)
        let sy = 2 * scene.focal / Float(scene.height)
        let yaw = -atan(2 * move.x / sx)
        let pitch = -atan(2 * move.y / sy)
        let pivot = 1 / scene.reference
        let cameraPosition = pivot * SIMD3<Float>(sin(yaw) * cos(pitch), sin(pitch), 1 - cos(yaw) * cos(pitch))
        let forward = simd_normalize(SIMD3<Float>(0, 0, pivot) - cameraPosition)
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), forward))
        let down = simd_cross(forward, right)
        let camera = [SIMD4<Float>(right, sx), SIMD4<Float>(down, sy),
                      SIMD4<Float>(forward, 0), SIMD4<Float>(cameraPosition, 0)]
        encoder.setFragmentTexture(scene.color, index: 0)
        if let detail {
            encoder.setRenderPipelineState(exportPipeline)
            encoder.setFragmentTexture(detail.mask, index: 1)
            encoder.setFragmentTexture(detail.original, index: 2)
            encoder.setFragmentTexture(detail.reference, index: 3)
            encoder.setFragmentBytes(&crop, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
        } else {
            encoder.setRenderPipelineState(playbackPipeline)
            var scan = SIMD4<Float>(sweep.x, sweep.y, scene.reference, 0)
            encoder.setFragmentBytes(&scan, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        }
        camera.withUnsafeBytes {
            encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        for mesh in scene.meshes {
            var slice = mesh.slice
            encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            encoder.setFragmentBytes(&slice, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.count, indexType: .uint32,
                                          indexBuffer: mesh.indices, indexBufferOffset: 0)
        }
        encoder.endEncoding()
    }
}
