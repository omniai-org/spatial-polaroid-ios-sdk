import CryptoKit
import Foundation

public enum SharpError: LocalizedError {
    case release, licenseRequired, archive, image, output, metal, video
    case mirrors([String])
    case http(Int)
    case size
    case hash

    public var errorDescription: String? {
        switch self {
        case .release: return "尚未配置有效的权重发布信息。"
        case .licenseRequired: return "请先阅读并同意模型许可。"
        case .archive: return "权重归档格式不正确。"
        case .image: return "无法读取这张照片。"
        case .output: return "模型输出与发布配置不匹配，或没有可渲染的高斯。"
        case .metal: return "无法完成 Metal 渲染。"
        case .video: return "无法导出视频。"
        case .mirrors(let failures): return failures.joined(separator: "\n")
        case .http(let status): return "下载失败（HTTP \(status)）。"
        case .size: return "下载文件大小与发布配置不符。"
        case .hash: return "下载文件的 SHA-256 校验失败。"
        }
    }
}

public struct SharpRelease: Decodable, Sendable {
    public static let maxBytes: Int64 = 300_000_000

    public struct Mirror: Decodable, Sendable, Identifiable {
        public let id: String
        public let url: URL
        public let accessPage: URL
        public let authorization: Authorization
        public enum Authorization: String, Decodable, Sendable { case bearer, modelscopeToken, none }
    }

    public let bytes: Int64
    public let sha256: String
    public let gaussianCount: Int
    public let functionName: String?
    public let modifications: String?
    public let mirrors: [Mirror]

    public static func load(from url: URL) throws -> Self {
        let release = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        let hashBytes = Array(release.sha256.utf8)
        let validHash = hashBytes.count == 64 && hashBytes.allSatisfy {
            let byte = Int($0)
            return (48...57).contains(byte) || (97...102).contains(byte)
        }
        let validMirrors = release.mirrors.allSatisfy { mirror in
            isHTTPS(mirror.url) && isHTTPS(mirror.accessPage)
        }
        guard (1...maxBytes).contains(release.bytes), validHash,
              (1...1_179_648).contains(release.gaussianCount),
              Set(release.mirrors.map(\.id)).count == release.mirrors.count, validMirrors
        else { throw SharpError.release }
        return release
    }

    private static func isHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
    }
}

public enum ModelInstallProgress: Sendable {
    case download(String, Double)
    case verify(String)
    case install(String)
}

public actor SharpModelStore {
    public nonisolated let release: SharpRelease
    public enum Source: Sendable {
        case mirrors
        case bundledArchive(URL)
    }

    private let root: URL
    private let source: Source
    private var installation: Task<URL, Error>?

    public init(release: SharpRelease, source: Source = .mirrors, directory: URL? = nil) throws {
        if case .mirrors = source, release.mirrors.isEmpty { throw SharpError.release }
        self.release = release
        self.source = source
        if let directory {
            root = directory
        } else {
            root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent("SHARPModels", isDirectory: true)
        }
    }

    private var installedURL: URL {
        root.appendingPathComponent(release.sha256, isDirectory: true)
            .appendingPathComponent("sharp.mlmodelc", isDirectory: true)
    }

    public func installedModel(acceptedLicense: Bool) -> URL? {
        guard acceptedLicense, FileManager.default.fileExists(atPath: installedURL.path) else { return nil }
        return installedURL
    }

    /// Omit the mirror ID to try the configured mirrors in order.
    public func install(acceptedLicense: Bool, onlyMirrorID: String? = nil, tokens: [String: String] = [:],
                        progress: @escaping @Sendable (ModelInstallProgress) -> Void = { _ in }) async throws -> URL {
        guard acceptedLicense else { throw SharpError.licenseRequired }
        let mirrors: [SharpRelease.Mirror]
        if let onlyMirrorID {
            guard case .mirrors = source, let mirror = release.mirrors.first(where: { $0.id == onlyMirrorID }) else {
                throw SharpError.release
            }
            mirrors = [mirror]
        } else {
            mirrors = release.mirrors
        }
        if let installed = installedModel(acceptedLicense: acceptedLicense) { return installed }
        var modelRoot = root
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try modelRoot.setResourceValues(values)
        let installed = installedURL
        if let installation { return try await installation.value }

        let task = Task.detached(priority: .userInitiated) { [release, source] in
            if case .bundledArchive(let archive) = source {
                return try Self.installArchive(archive, release: release, label: "内置权重",
                                               installed: installed, progress: progress)
            }
            var failures: [String] = []
            for mirror in mirrors {
                do {
                    return try await Self.fetch(release, mirror: mirror, token: tokens[mirror.id],
                                                installed: installed, progress: progress)
                } catch {
                    let detail = (error as? SharpError)?.localizedDescription ?? "连接或安装失败（\((error as NSError).code)）。"
                    failures.append("\(mirror.id) · \(detail)")
                }
            }
            throw SharpError.mirrors(failures)
        }
        installation = task
        defer { installation = nil }
        return try await task.value
    }

    private static func fetch(_ release: SharpRelease, mirror: SharpRelease.Mirror, token: String?,
                              installed: URL, progress: @escaping @Sendable (ModelInstallProgress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let parent = installed.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        var request = URLRequest(url: mirror.url, timeoutInterval: 20)
        if let token, !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) && $0 != 59 && $0 != 44 }) {
            switch mirror.authorization {
            case .bearer: request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            case .modelscopeToken:
                let cookie = try await modelscopeCookie(token: token, fileURL: mirror.url)
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            case .none: break
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 600

        progress(.download(mirror.id, 0))
        let archive = staging.appendingPathComponent("model.tar")
        let delegate = DownloadObserver(expected: release.bytes, destination: archive) { fraction in
            progress(.download(mirror.id, fraction))
        }
        let response = try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            let download = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            download.downloadTask(with: request).resume()
        }
        guard response == 200 else { throw SharpError.http(response) }
        return try installArchive(archive, release: release, label: mirror.id, installed: installed, progress: progress)
    }

    private static func installArchive(_ archive: URL, release: SharpRelease, label: String, installed: URL,
                                       progress: @escaping @Sendable (ModelInstallProgress) -> Void) throws -> URL {
        let fileSize = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard fileSize.map(Int64.init) == release.bytes else { throw SharpError.size }
        progress(.verify(label))
        let reader = try FileHandle(forReadingFrom: archive)
        defer { try? reader.close() }
        var hash = SHA256()
        while let bytes = try reader.read(upToCount: 1 << 20), !bytes.isEmpty { hash.update(data: bytes) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == release.sha256 else { throw SharpError.hash }

        progress(.install(label))
        let fm = FileManager.default
        let model = installed.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: model, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: model) }
        try reader.seek(toOffset: 0)
        try ModelArchive.unpack(reader, into: model, bytes: UInt64(release.bytes))
        do {
            try fm.moveItem(at: model, to: installed)
        } catch {
            guard fm.fileExists(atPath: installed.path) else { throw error }
        }
        return installed
    }

    private static func modelscopeCookie(token: String, fileURL: URL) async throws -> String {
        guard let host = fileURL.host,
              ["modelscope.cn", "www.modelscope.cn", "modelscope.ai", "www.modelscope.ai"].contains(host),
              let login = URL(string: "https://\(host)/api/v1/login")
        else { throw SharpError.release }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: login, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["AccessToken": token])
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw SharpError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let cookies = session.configuration.httpCookieStorage?.cookies(for: fileURL) ?? []
        guard let header = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], !header.isEmpty else {
            throw SharpError.http(401)
        }
        return header
    }

}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class DownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let expected: Int64
    let destination: URL
    let progress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<Int, Error>?
    private var result: Result<Int, Error>?
    private var lastPercent = -1

    init(expected: Int64, destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.expected = expected
        self.destination = destination
        self.progress = progress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, status != 200 {
            result = .success(status)
            downloadTask.cancel()
            return
        }
        guard totalBytesWritten <= expected else {
            result = .failure(SharpError.size)
            downloadTask.cancel()
            return
        }
        let fraction = Double(totalBytesWritten) / Double(expected)
        let percent = Int(fraction * 100)
        if percent != lastPercent {
            lastPercent = percent
            progress(fraction)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme == "https" else { completionHandler(nil); return }
        var redirected = request
        if response.url?.host != request.url?.host || response.url?.port != request.url?.port {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
        do {
            if status == 200 { try FileManager.default.moveItem(at: location, to: destination) }
            result = .success(status)
        } catch {
            result = .failure(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation?.resume(with: result ?? .failure(error ?? SharpError.archive))
        continuation = nil
        session.finishTasksAndInvalidate()
    }
}

enum ModelArchive {
    // Release archives are USTAR with regular files and relative paths only.
    static func unpack(_ file: FileHandle, into root: URL, bytes: UInt64) throws {
        let fm = FileManager.default
        var written = Set<String>()
        while let header = try file.read(upToCount: 512), header.count == 512 {
            if header.allSatisfy({ $0 == 0 }) {
                guard written.contains("coremldata.bin"), written.contains("model.mil"),
                      let end = try file.read(upToCount: 512), end.count == 512,
                      end.allSatisfy({ $0 == 0 }) else { throw SharpError.archive }
                return
            }
            func field(_ range: Range<Int>) -> String? {
                String(bytes: header[range].prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            guard field(257..<263) == "ustar", header[156] == 48,
                  let name = field(0..<100), let prefix = field(345..<500),
                  let sizeString = field(124..<136), let size = UInt64(sizeString.trimmingCharacters(in: .whitespaces), radix: 8),
                  size <= bytes
            else { throw SharpError.archive }
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  written.insert(relative).inserted else { throw SharpError.archive }
            let start = try file.offset()
            let end = start + ((size + 511) / 512) * 512
            guard end <= bytes else { throw SharpError.archive }
            let target = components.reduce(root) { $0.appendingPathComponent(String($1)) }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: target.path, contents: nil) else { throw SharpError.archive }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var remaining = size
            while remaining > 0 {
                guard let chunk = try file.read(upToCount: Int(min(remaining, 1 << 20))),
                      !chunk.isEmpty else { throw SharpError.archive }
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            try file.seek(toOffset: end)
        }
        throw SharpError.archive
    }
}
