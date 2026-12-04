import SharpSpatialSDK
import SwiftUI
import UniformTypeIdentifiers

public struct DemoOverlays: ViewModifier {
    @ObservedObject var session: DemoSession
    let inlineErrors: Bool

    public func body(content: Content) -> some View {
        content
            .background(ThreeFingerMetricsGesture { session.showMetrics.toggle() })
            .overlay(alignment: .top) {
                if session.showMetrics {
                    MetricsPanel(session: session)
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                }
            }
            .sheet(isPresented: $session.showSetup) { ModelSetup(session: session) }
            .alert("操作未完成", isPresented: Binding(
                get: { !inlineErrors && session.message != nil && !session.showSetup },
                set: { if !$0 { session.message = nil } }
            )) {
                Button("好", role: .cancel) { session.message = nil }
            } message: {
                Text(session.message ?? "")
            }
            .task { await session.restoreInstalledModel() }
    }
}

public extension View {
    func sharpDemoOverlays(_ session: DemoSession, inlineErrors: Bool = false) -> some View {
        modifier(DemoOverlays(session: session, inlineErrors: inlineErrors))
    }
}

struct ModelSetup: View {
    @ObservedObject var session: DemoSession
    @State private var tokens: [String: String] = [:]
    @State private var showBundledLicense = false
    @State private var agreed = false
    private let license = URL(string: "https://github.com/apple-aiml-research/ml-sharp/blob/main/LICENSE_MODEL")!

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    modelStatus
                    modelCard("模型许可") {
                        Text("本权重是 SHARP 的修改版，仅限非商业研究。")
                        if session.bundledLicense != nil {
                            Button("查看完整许可") { showBundledLicense = true }
                        } else {
                            Link("查看完整许可", destination: license)
                        }
                        Text("Apple Machine Learning Research Model is licensed under the Apple Machine Learning Research Model License Agreement.")
                            .font(.footnote)
                            .foregroundStyle(PolaroidStyle.muted)
                        if let modifications = session.release?.modifications, !modifications.isEmpty {
                            Text(modifications).font(.footnote).foregroundStyle(PolaroidStyle.muted)
                        }
                        Text("照片仅在本机处理。").font(.footnote)
                        if !session.pipelineReady, session.release != nil {
                            Toggle("我已阅读并同意模型许可", isOn: $agreed)
                                .tint(PolaroidStyle.success)
                                .disabled(session.installing)
                        }
                    }
                    if let release = session.release, !session.pipelineReady {
                        if session.bundledLicense != nil {
                            modelCard("内置模型") {
                                Text("同意后在本机校验并安装权重。").font(.subheadline)
                                downloadButton("安装内置模型")
                            }
                        } else {
                            if release.mirrors.count > 1 {
                                modelCard("自动选择") {
                                    Text("按列表顺序尝试，失败时切换到下一站。").font(.subheadline)
                                    downloadButton("自动选择下载来源")
                                }
                            }
                            ForEach(release.mirrors) { mirror in
                                modelCard(mirror.id) {
                                    Link("打开模型仓库", destination: mirror.accessPage)
                                    if mirror.authorization != .none {
                                        Text("在仓库接受许可后，填写该仓库的读取令牌。").font(.footnote)
                                        SecureField("访问令牌", text: Binding(
                                            get: { tokens[mirror.id] ?? "" },
                                            set: { tokens[mirror.id] = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        ))
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .textFieldStyle(.roundedBorder)
                                        .disabled(session.installing)
                                    } else {
                                        Text("无需平台令牌。").font(.footnote)
                                    }
                                    downloadButton("从 \(mirror.id) 下载", onlyMirrorID: mirror.id)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 580)
                .frame(maxWidth: .infinity)
            }
            .background(PolaroidStyle.shell)
            .foregroundStyle(PolaroidStyle.ink)
            .tint(PolaroidStyle.shutter)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("空间模型").font(.system(.title3, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { session.showSetup = false }.disabled(session.installing)
                }
            }
            .toolbarBackground(PolaroidStyle.shell, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .onAppear { agreed = session.accepted }
        }
        .sheet(isPresented: $showBundledLicense) {
            if let url = session.bundledLicense {
                NavigationStack {
                    ScrollView {
                        Text((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                            .textSelection(.enabled)
                            .padding()
                    }
                    .navigationTitle("模型许可全文")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showBundledLicense = false }
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(session.installing)
    }

    private var modelStatus: some View {
        modelCard("模型状态") {
            if let release = session.release {
                Text("Group 4 · 768 · \(release.bytes / 1_000_000) MB")
                    .font(.footnote).foregroundStyle(PolaroidStyle.muted)
                if session.pipelineReady {
                    Label("模型已安装", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(PolaroidStyle.success)
                } else if let progress = session.installProgress {
                    switch progress {
                    case let .download(mirror, value):
                        ProgressView("正在从 \(mirror) 下载 · \(Int(value * 100))%", value: value)
                        Text("\(Int(Double(release.bytes) * value / 1_000_000)) / \(release.bytes / 1_000_000) MB")
                            .font(.footnote.monospacedDigit())
                    case let .verify(mirror): ProgressView("正在校验 SHA-256 · \(mirror)")
                    case let .install(mirror): ProgressView("正在安装 · \(mirror)")
                    }
                } else if session.installing {
                    ProgressView("正在准备空间模型")
                } else if let message = session.message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(PolaroidStyle.error)
                } else {
                    Text("模型未安装")
                }
            } else {
                Text("此版本尚未配置模型。")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func modelCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(.headline, design: .serif))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15)
        .background(PolaroidStyle.paper, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(PolaroidStyle.hairline) }
    }

    private func downloadButton(_ label: String, onlyMirrorID: String? = nil) -> some View {
        Button {
            session.accepted = true
            let credentials = tokens
            Task { await session.install(onlyMirrorID: onlyMirrorID, tokens: credentials) }
        } label: {
            Text(label).frame(maxWidth: .infinity)
        }
        .buttonStyle(PolaroidButtonStyle(primary: true))
        .disabled(!agreed || session.installing)
    }

}

private struct MetricsPanel: View {
    @ObservedObject var session: DemoSession
    @State private var exporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("计时").font(.headline)
                Spacer()
                Button { session.showMetrics = false } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                }.accessibilityLabel("关闭计时")
            }
            if let last = session.metrics.last {
                Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 5) {
                    row("载入", last.timing.load)
                    row("推理（含缩放）", last.timing.inference)
                    row("烘焙", last.timing.bake)
                    row("烘焙后至首帧", last.first.map { max(0, $0-last.timing.ready) })
                    row("解码后至首帧", last.first.map { max(0, $0-last.timing.started) })
                    row("播放平均帧率", last.averageFPS, unit: "fps", scale: 1)
                }.font(.callout.monospacedDigit())
                if last.timing.cached { Text("本地缓存命中").font(.caption).foregroundStyle(.secondary) }
            } else {
                Text("完成生成并播放后记录").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("导出 CSV · \(session.metrics.count)") { exporting = true }.disabled(session.metrics.isEmpty)
                Spacer()
                Button("清空记录") { session.clearMetrics() }.disabled(session.metrics.isEmpty)
            }.font(.callout)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .fileExporter(isPresented: $exporting, document: CSVDocument(text: session.csv()),
                      contentType: .commaSeparatedText, defaultFilename: "sharp-timing.csv") { result in
            if case .failure(let error) = result { session.message = error.localizedDescription }
        }
    }

    private func row(_ label: String, _ value: Double?, unit: String = "ms", scale: Double = 1000) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value.map { DemoSession.number($0, scale: scale)+" "+unit } ?? "—")
        }
    }
}

private struct CSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
