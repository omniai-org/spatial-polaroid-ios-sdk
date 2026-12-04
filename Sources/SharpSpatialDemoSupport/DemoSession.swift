import SharpSpatialSDK
import SwiftUI

@MainActor
public final class DemoSession: ObservableObject {
    @Published public var showMetrics = false
    @Published public var showSetup = false
    @Published public var message: String?
    @Published public private(set) var pipelineReady = false
    @Published public private(set) var installing = false
    @Published public private(set) var installProgress: ModelInstallProgress?
    @Published public private(set) var stage: SharpStage?
    @Published public private(set) var generating = false
    @Published public private(set) var photo: SharpPhoto?
    @Published public private(set) var result: SharpResult?
    @Published public private(set) var metrics: [Metric] = []
    @Published public var accepted = false

    public let release: SharpRelease?
    public let bundledLicense: URL?
    private let store: SharpModelStore?
    private var pipeline: SharpPipeline?
    private var generationID = UUID()

    public init() {
        let archive = Bundle.main.url(forResource: "model", withExtension: "tar", subdirectory: "BundledModel")
        let license = Bundle.main.url(forResource: "LICENSE_MODEL", withExtension: nil, subdirectory: "BundledModel")
        let bundled = (license == nil) ? nil : archive
        bundledLicense = (bundled == nil) ? nil : license
        if let url = Bundle.main.url(forResource: "ModelRelease", withExtension: "json"),
           let model = try? SharpRelease.load(from: url),
           let installer = try? SharpModelStore(release: model, source: bundled.map {
               .bundledArchive($0)
           } ?? .mirrors) {
            release = model
            store = installer
            accepted = UserDefaults.standard.bool(forKey: "SHARPLicenseAccepted-" + model.sha256)
        } else {
            release = nil
            store = nil
        }
    }

    public func restoreInstalledModel() async {
        guard accepted, let store, let url = await store.installedModel(acceptedLicense: accepted),
              !installing, pipeline == nil else { return }
        activatePipeline(modelURL: url, release: store.release)
    }

    public func install(onlyMirrorID: String? = nil, tokens: [String: String] = [:]) async {
        guard accepted, let store, !installing, pipeline == nil else { return }
        installing = true
        message = nil
        defer { installing = false; installProgress = nil }
        if let release { UserDefaults.standard.set(true, forKey: "SHARPLicenseAccepted-" + release.sha256) }
        do {
            let url = try await store.install(acceptedLicense: accepted, onlyMirrorID: onlyMirrorID, tokens: tokens) { [weak self] event in
                Task { @MainActor in
                    guard self?.installing == true else { return }
                    self?.installProgress = event
                }
            }
            activatePipeline(modelURL: url, release: store.release)
            showSetup = false
        } catch {
            message = error.localizedDescription
            showSetup = true
        }
    }

    private func activatePipeline(modelURL: URL, release: SharpRelease) {
        pipeline = SharpPipeline(release: release, modelURL: modelURL)
        pipelineReady = true
    }

    public func generate(_ data: Data) async {
        guard let pipeline, !generating else { return }
        let run = UUID()
        generationID = run
        generating = true
        stage = nil
        result = nil
        photo = nil
        defer { generating = false; stage = nil }
        do {
            let decoded = try await Task.detached(priority: .userInitiated) {
                try SharpPhoto(data: data)
            }.value
            photo = decoded
            let result = try await pipeline.generate(decoded) { [weak self] phase in
                Task { @MainActor in
                    guard self?.generationID == run, self?.generating == true else { return }
                    self?.stage = phase
                }
            }
            metrics.append(Metric(id: run, timing: result.timing))
            self.result = result
        } catch {
            message = error.localizedDescription
        }
    }

    public func reset() {
        guard !generating else { return }
        generationID = UUID()
        result = nil
        photo = nil
    }

    public var currentRun: UUID { generationID }

    public func presented(_ timestamp: Double, fps: Double?, for run: UUID) {
        guard run == generationID, let index = metrics.indices.last, metrics[index].id == run else { return }
        if let fps {
            metrics[index].fps.append(fps)
            if metrics[index].fps.count > 120 { metrics[index].fps.removeFirst() }
        } else if metrics[index].first == nil {
            metrics[index].first = timestamp
        }
    }

    public func clearMetrics() { metrics.removeAll() }

    public func csv() -> String {
        let header = "timestamp,device,os,model_sha256,cache_hit,load_ms,inference_ms,bake_ms,ready_to_first_frame_ms,decoded_to_first_frame_ms,mean_fps,fps_samples"
        let device = Self.hardwareModel
        let os = UIDevice.current.systemVersion
        let hash = release?.sha256 ?? ""
        let date = ISO8601DateFormatter()
        let rows = metrics.map { row in
            [date.string(from: row.date), device, os, hash, row.timing.cached ? "1" : "0",
             Self.number(row.timing.load, scale: 1000), Self.number(row.timing.inference, scale: 1000),
             Self.number(row.timing.bake, scale: 1000), Self.number(row.first.map { max(0, $0-row.timing.ready) }, scale: 1000),
             Self.number(row.first.map { max(0, $0-row.timing.started) }, scale: 1000),
             Self.number(row.averageFPS), String(row.fps.count)].joined(separator: ",")
        }
        return ([header]+rows).joined(separator: "\n")+"\n"
    }

    private static var hardwareModel: String {
        #if targetEnvironment(simulator)
        return "Simulator-" + (ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "iPhone").replacingOccurrences(of: ",", with: " ")
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }.replacingOccurrences(of: ",", with: " ")
        #endif
    }

    static func number(_ value: Double?, scale: Double = 1) -> String {
        guard let value else { return "" }
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value*scale)
    }

    public struct Metric {
        let id: UUID
        let date = Date()
        let timing: SharpTiming
        var first: Double?
        var fps: [Double] = []
        var averageFPS: Double? { fps.isEmpty ? nil : fps.reduce(0, +)/Double(fps.count) }
    }
}
