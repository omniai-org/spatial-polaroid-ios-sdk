import CoreML
import CryptoKit
import Foundation
import QuartzCore

public enum SharpStage: String, Sendable {
    case cached = "打开本地空间照片"
    case loading = "载入模型"
    case inference = "生成空间结构"
    case baking = "烘焙 16 个空间层"
}

public struct SharpTiming: Sendable {
    public let load: Double?
    public let inference: Double?
    public let bake: Double?
    public let cached: Bool
    public let started: Double
    public let ready: Double
}

public struct SharpResult: Sendable {
    public let scene: SharpScene
    public let timing: SharpTiming
}

public actor SharpPipeline {
    private let release: SharpRelease
    private let modelURL: URL
    private let cache: SceneCache?
    private var model: MLModel?
    private lazy var metal = Result { try SharpMetal() }

    /// The compiled model can be obtained through SharpModelStore or supplied by a host app.
    public init(release: SharpRelease, modelURL: URL, cacheDirectory: URL? = nil) {
        self.release = release
        self.modelURL = modelURL
        cache = cacheDirectory.map(SceneCache.init(directory:))
    }

    /// Call with an already decoded photo. All generation work runs on this actor.
    public func generate(_ photo: SharpPhoto, cacheKey: String? = nil, bypassCache: Bool = false,
                         progress: @escaping @Sendable (SharpStage) -> Void = { _ in }) throws -> SharpResult {
        let started = CACurrentMediaTime()
        let renderer = try metal.get()
        let key = cacheKey.map {
            SHA256.hash(data: Data("v4/\(release.sha256)/\(release.functionName ?? "-")/\(release.gaussianCount)/\($0)".utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        if let key, !bypassCache, let cache {
            progress(.cached)
            if let scene = try? cache.read(key, photo: photo, metal: renderer) {
                return SharpResult(scene: scene, timing: SharpTiming(load: nil, inference: nil, bake: nil, cached: true, started: started,
                                                                   ready: CACurrentMediaTime()))
            }
        }

        var load: Double?
        if model == nil {
            progress(.loading)
            let start = CACurrentMediaTime()
            let configuration = MLModelConfiguration()
            #if targetEnvironment(simulator)
            configuration.computeUnits = .cpuOnly
            #else
            configuration.computeUnits = .cpuAndGPU
            #endif
            configuration.functionName = release.functionName
            model = try MLModel(contentsOf: modelURL, configuration: configuration)
            load = CACurrentMediaTime() - start
        }
        guard let model else { throw SharpError.output }

        progress(.inference)
        let inferenceStart = CACurrentMediaTime()
        let output = try autoreleasepool {
            try model.prediction(from: Self.input(photo))
        }
        let inference = CACurrentMediaTime() - inferenceStart
        progress(.baking)
        let bakeStart = CACurrentMediaTime()
        let gaussians = try autoreleasepool { try Self.flatten(output, count: release.gaussianCount) }
        let scene = try renderer.bake(gaussians, count: release.gaussianCount, photo: photo)
        let bake = CACurrentMediaTime() - bakeStart
        if let key, let cache {
            // Cache writes run after the result can reach the display.
            Task.detached(priority: .utility) { try? cache.write(scene, key: key) }
        }
        return SharpResult(scene: scene, timing: SharpTiming(load: load, inference: inference, bake: bake,
                                                           cached: false, started: started,
                                                           ready: bakeStart+bake))
    }

    // Matches the iPhone benchmark's bilinear align-corners preprocessing.
    private static func input(_ photo: SharpPhoto) throws -> MLDictionaryFeatureProvider {
        let side = 768
        let width = photo.image.width
        let height = photo.image.height
        let array = try MLMultiArray(shape: [1, 3, 768, 768], dataType: .float32)
        let target = array.dataPointer.assumingMemoryBound(to: Float.self)
        photo.pixels.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let columns = (0..<side).map { x -> (Int, Int, Float) in
                let position = Float(x)*Float(width-1)/Float(side-1)
                let left = Int(position)
                return (left*4, min(left+1, width-1)*4, position-Float(left))
            }
            for y in 0..<side {
                let position = Float(y)*Float(height-1)/Float(side-1)
                let top = Int(position)
                let bottom = min(top+1, height-1)
                let weight = position-Float(top)
                for (x, (left, right, fraction)) in columns.enumerated() {
                    for channel in 0..<3 {
                        let a = Float(bytes[top*width*4 + left + channel])*(1-fraction)
                              + Float(bytes[top*width*4 + right + channel])*fraction
                        let b = Float(bytes[bottom*width*4 + left + channel])*(1-fraction)
                              + Float(bytes[bottom*width*4 + right + channel])*fraction
                        target[(channel*side+y)*side+x] = (a*(1-weight)+b*weight)/255
                    }
                }
            }
        }
        let factor = try MLMultiArray(shape: [1], dataType: .float32)
        factor[0] = NSNumber(value: photo.disparityFactor)
        return try MLDictionaryFeatureProvider(dictionary: ["rgb": array, "disparity_factor": factor])
    }

    private static func flatten(_ result: MLFeatureProvider, count: Int) throws -> [Float] {
        let fields = [("mean_vectors", 3), ("singular_values", 3), ("quaternions", 4), ("colors", 3), ("opacities", 1)]
        var output = [Float](repeating: 0, count: count*14)
        var component = 0
        for (name, channels) in fields {
            guard let array = result.featureValue(for: name)?.multiArrayValue,
                  array.dataType == .float32, array.count == count*channels else { throw SharpError.output }
            let shape = array.shape.map(\.intValue)
            let strides = array.strides.map(\.intValue)
            if channels > 1, shape.last != channels { throw SharpError.output }
            let values = array.dataPointer.assumingMemoryBound(to: Float.self)
            let contiguous = zip(shape, strides).reversed().reduce((1, true)) { state, axis in
                (state.0 * axis.0, state.1 && (axis.0 == 1 || axis.1 == state.0))
            }.1
            for i in 0..<array.count {
                var offset = i
                if !contiguous {
                    var remaining = i
                    offset = 0
                    for axis in shape.indices.reversed() {
                        offset += (remaining % shape[axis])*strides[axis]
                        remaining /= shape[axis]
                    }
                }
                let value = values[offset]
                guard value.isFinite else { throw SharpError.output }
                output[(i/channels)*14+component+i%channels] = value
            }
            component += channels
        }
        return output
    }
}
