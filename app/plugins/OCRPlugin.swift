import SwiftUI
import AppKit
import Combine
import Vision
import ImageIO
import UniformTypeIdentifiers

// MARK: - OCR 文字识别插件
//
// 识别图片中的文字。全部在本机完成：使用系统自带的 Vision 框架，图片不上传，
// 不需要账号或 API Key，也没有次数限制。交互参考 uTools 的「OCR 文字识别」，未使用其代码。
//
// 剪贴板：进入插件时自动读取剪贴板里的图片并识别；插件打开期间面板重新获得焦点时，
// 剪贴板若有新图片也会自动识别。先看变更计数与类型，确有图片才读取内容。
// 进入插件之前，本插件不读取剪贴板、不访问文件。本文件不包含任何网络代码。
// （启用本插件后，首页会由面板显示剪贴板里新复制的图片并默认选中本插件，见 PluginHost；可在「管理插件」里关闭。）
//
// 识别结果可以交给其他已启用的插件（如「AI 翻译」）：入口只在有这样的插件时出现，
// 点了才把文字交出去；图片始终不离开本机。
//
// 未提供：提取表格、提取公式、应用内截图（系统框架不提供前两项，免费的三方接口都要把截图上传到外部服务；
// 截图请用系统快捷键 ⌃⇧⌘4 截到剪贴板）。

// MARK: 文字排版

/// 一段识别出的文字及其位置。坐标为归一化值，原点在左下角（与 Vision 一致）。
struct OCRFragment: Equatable {
    let text: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var midY: Double { y + height / 2 }
}

enum OCRText {
    /// 按阅读顺序排成行：自上而下，同一行内自左向右、以空格相连。
    static func rows(_ fragments: [OCRFragment]) -> [String] {
        let usable = fragments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var rows: [[OCRFragment]] = []
        for fragment in usable.sorted(by: { $0.midY > $1.midY }) {
            // 与本行首段的中线足够接近，才算同一行。
            if let anchor = rows.last?.first,
               abs(anchor.midY - fragment.midY) < min(anchor.height, fragment.height) * 0.5 {
                rows[rows.count - 1].append(fragment)
            } else {
                rows.append([fragment])
            }
        }
        return rows.map { row in
            row.sorted { $0.x < $1.x }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: " ")
        }
    }

    /// 把各行拼成最终文字。joined 为 true 时去掉换行：中日文之间直接相连，其余以空格分隔。
    static func compose(_ rows: [String], joined: Bool) -> String {
        guard joined else { return rows.joined(separator: "\n") }
        var result = ""
        for row in rows where !row.isEmpty {
            if let last = result.unicodeScalars.last, let first = row.unicodeScalars.first,
               !(isCJK(last) && isCJK(first)) {
                result += " "
            }
            result += row
        }
        return result
    }

    /// 汉字、假名与中日文标点：这些文字换行处不需要空格。
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }
}

// MARK: 图片读取

enum OCRFailure: Error, Equatable {
    case missing
    case tooLarge
    case unreadable
    case engine(String)

    var message: String {
        switch self {
        case .missing: return "找不到这个文件"
        case .tooLarge: return "图片超过 50 MB，无法识别"
        case .unreadable: return "无法读取这张图片，请确认它是 PNG、JPG、HEIC 等常见格式"
        case .engine(let detail): return "识别失败：\(detail)"
        }
    }
}

struct OCRInput {
    let image: CGImage
    /// 来源说明：文件名，或「剪贴板图片」。
    let label: String
}

enum OCRImage {
    static let maxFileSize = 50 * 1024 * 1024
    /// 长边超过该像素数时先缩小再识别，避免超大图片占用过多内存。
    static let maxPixels = 6000

    /// 把输入当作本机路径：只看字面，不访问文件。
    static func path(from text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, let first = trimmed.first, first == trimmed.last, first == "\"" || first == "'" {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed), url.isFileURL {
            return url.standardizedFileURL
        }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else { return nil }
        return URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath).standardizedFileURL
    }

    static func decode(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(image)
    }

    static func read(_ url: URL) -> Result<CGImage, OCRFailure> {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return .failure(.missing) }
        guard (values.fileSize ?? 0) <= maxFileSize else { return .failure(.tooLarge) }
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(image) else {
            return .failure(.unreadable)
        }
        return .success(image)
    }

    /// 按拍摄方向转正，并把长边限制在 maxPixels 以内（不会放大）。
    private static func image(_ source: CGImageSource) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

// MARK: 依赖

typealias OCRCancel = () -> Void

protocol OCRRecognizer {
    /// completion 在主线程调用，且不会早于 recognize 返回。
    func recognize(_ image: CGImage, multilingual: Bool,
                   completion: @escaping (Result<[OCRFragment], OCRFailure>) -> Void) -> OCRCancel
}

protocol OCRPasteboard {
    /// 变更计数：只读元数据，不读取内容。
    var changeCount: Int { get }
    /// 剪贴板里是否可能有图片：只看类型，不读取内容。
    var mayHoldImage: Bool { get }
    /// 读取剪贴板里的图片，或第一张被复制的图片文件。
    func image() -> OCRInput?
    func write(_ text: String) -> Bool
}

/// 系统自带的 Vision 文字识别：在本机运行，不联网。
struct VisionOCRRecognizer: OCRRecognizer {
    /// 默认识别简体中文、繁体中文与英文。
    static let standard = ["zh-Hans", "zh-Hant", "en-US"]
    /// 「多语言」打开后追加的语言；实际以本机系统支持的为准。
    static let extended = standard + ["ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES", "pt-BR", "it-IT", "ru-RU", "uk-UA", "th-TH", "vi-VT"]

    func recognize(_ image: CGImage, multilingual: Bool,
                   completion: @escaping (Result<[OCRFragment], OCRFailure>) -> Void) -> OCRCancel {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let supported = try? request.supportedRecognitionLanguages() {
            let languages = (multilingual ? Self.extended : Self.standard).filter { supported.contains($0) }
            if !languages.isEmpty { request.recognitionLanguages = languages }
        }
        request.automaticallyDetectsLanguage = multilingual
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<[OCRFragment], OCRFailure>
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                result = .success((request.results ?? []).compactMap { observation in
                    guard let text = observation.topCandidates(1).first?.string else { return nil }
                    let box = observation.boundingBox
                    return OCRFragment(text: text, x: Double(box.minX), y: Double(box.minY),
                                       width: Double(box.width), height: Double(box.height))
                })
            } catch {
                result = .failure(.engine(error.localizedDescription))
            }
            DispatchQueue.main.async { completion(result) }
        }
        return { request.cancel() }
    }
}

struct SystemOCRPasteboard: OCRPasteboard {
    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]

    var changeCount: Int { NSPasteboard.general.changeCount }

    var mayHoldImage: Bool {
        NSPasteboard.general.availableType(from: Self.imageTypes + [.fileURL]) != nil
    }

    func image() -> OCRInput? {
        let board = NSPasteboard.general
        // 在访达复制文件时剪贴板还带着文件图标，所以先看文件；复制的不是图片文件就不识别。
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            for url in urls {
                if case .success(let image) = OCRImage.read(url) {
                    return OCRInput(image: image, label: url.lastPathComponent)
                }
            }
            return nil
        }
        for type in Self.imageTypes {
            if let image = board.data(forType: type).flatMap(OCRImage.decode) {
                return OCRInput(image: image, label: "剪贴板图片")
            }
        }
        return nil
    }

    func write(_ text: String) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}

// MARK: 模型

final class OCRPlugin: ObservableObject, SwitcherPlugin {
    enum Stage: Equatable { case empty, recognizing, done }

    static let multilingualKey = "plugin.ocr.multilingual"
    static let joinLinesKey = "plugin.ocr.joinLines"
    static let autoCopyKey = "plugin.ocr.autoCopy"

    let id = "ocr"
    let title = "OCR 文字识别"
    let summary = "识别图片中的文字，在本机完成，图片不上传"
    let icon = "text.viewfinder"
    let keywords = "ocr 文字识别 提取文字 识别文字 图片转文字 截图识别 text recognition"
    let searchPlaceholder = "粘贴图片路径后回车，或直接回车读取剪贴板…"
    let acceptsImages = true
    var onChange: (() -> Void)?
    /// 由宿主设置：把识别结果交给其他已启用的插件。
    var outlet: PluginOutlet?

    @Published private(set) var stage: Stage = .empty
    /// 正在识别或已识别的图片。
    @Published private(set) var preview: NSImage?
    @Published private(set) var sourceLabel = ""
    /// 识别结果，可在界面里直接修改后再复制。
    @Published var text = ""
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published private(set) var multilingual = false
    @Published private(set) var joinLines = false
    @Published private(set) var autoCopy = false

    private let recognizer: OCRRecognizer
    private let pasteboard: OCRPasteboard
    private let preferences: UserDefaults?
    private let picker: (@escaping ([URL]) -> Void) -> Void
    private let background: (@escaping () -> Void) -> Void
    private var subscription: AnyCancellable?
    private var image: CGImage?
    private var rows: [String] = []
    private var cancelRunning: OCRCancel?
    /// 每次换图、重新识别或清空时自增；迟到的识别结果代次不符即丢弃。
    private var generation = 0
    /// 每次读取文件、换图或清空时自增；迟到的文件读取代次不符即丢弃，且不影响进行中的识别。
    private var loading = 0
    private var restored = false
    private var active = false
    /// 已经处理过的剪贴板变更计数，避免对同一份内容重复识别。
    private var seenClipboard: Int?

    init(recognizer: OCRRecognizer, pasteboard: OCRPasteboard, preferences: UserDefaults?,
         picker: @escaping (@escaping ([URL]) -> Void) -> Void,
         background: @escaping (@escaping () -> Void) -> Void) {
        self.recognizer = recognizer
        self.pasteboard = pasteboard
        self.preferences = preferences
        self.picker = picker
        self.background = background
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> OCRPlugin {
        OCRPlugin(recognizer: VisionOCRRecognizer(), pasteboard: SystemOCRPasteboard(), preferences: .standard,
                  picker: OCRPlugin.openPanel,
                  background: { work in DispatchQueue.global(qos: .userInitiated).async { work() } })
    }

    /// 系统的文件选择面板：只返回用户亲手选中的图片。
    static func openPanel(_ done: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "选择要识别的图片"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK { done(panel.urls) }
    }

    // MARK: SwitcherPlugin

    /// 还没有图片时保持面板显示，方便切到访达拖入或去别处截图；有结果后恢复失焦即收起。
    var keepsPanelOpen: Bool { image == nil }

    func activate(query: String) {
        if !restored {
            restored = true
            multilingual = preferences?.bool(forKey: Self.multilingualKey) ?? false
            joinLines = preferences?.bool(forKey: Self.joinLinesKey) ?? false
            autoCopy = preferences?.bool(forKey: Self.autoCopyKey) ?? false
        }
        active = true
        pollClipboard()
    }

    func deactivate() {
        active = false
    }

    func submit(query: String) {
        guard active else { return }
        if query.isEmpty { readClipboard(); return }
        guard let url = OCRImage.path(from: query) else {
            setMessage("请输入图片的完整路径（以 / 或 ~/ 开头）", error: true)
            return
        }
        open(url)
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(OCRPluginView(plugin: self, query: query))
    }

    // MARK: 输入

    /// 剪贴板出现新图片时自动识别。只在插件打开期间调用；先看变更计数与类型，确有图片才读取内容。
    func pollClipboard() {
        guard active else { return }
        let count = pasteboard.changeCount
        guard count != seenClipboard else { return }
        seenClipboard = count
        guard pasteboard.mayHoldImage, let input = pasteboard.image() else { return }
        start(input)
    }

    /// 用户主动要求读取剪贴板：即使内容没有变化也重新识别。
    func readClipboard() {
        guard active else { return }
        seenClipboard = pasteboard.changeCount
        guard let input = pasteboard.image() else {
            setMessage("剪贴板里没有图片。可按 ⌃⇧⌘4 截图到剪贴板后再试", error: true)
            return
        }
        start(input)
    }

    func choose() {
        guard active else { return }
        picker { [weak self] urls in
            if let url = urls.first { self?.open(url) }
        }
    }

    /// 识别一个图片文件。读取在后台进行。
    func open(_ url: URL) {
        guard active else { return }
        loading += 1
        let token = loading
        background { [weak self] in
            let result = OCRImage.read(url)
            DispatchQueue.main.async {
                guard let self = self, token == self.loading else { return }
                switch result {
                case .success(let image): self.start(OCRInput(image: image, label: url.lastPathComponent))
                case .failure(let failure): self.setMessage(failure.message, error: true)
                }
            }
        }
    }

    /// 识别一段图片数据（从浏览器等处直接拖入的图片）。
    func accept(_ data: Data, label: String) {
        guard active else { return }
        guard let image = OCRImage.decode(data) else {
            setMessage(OCRFailure.unreadable.message, error: true)
            return
        }
        start(OCRInput(image: image, label: label))
    }

    // MARK: 识别

    private func start(_ input: OCRInput) {
        loading += 1
        image = input.image
        preview = NSImage(cgImage: input.image, size: NSSize(width: input.image.width, height: input.image.height))
        sourceLabel = input.label
        recognize()
    }

    private func recognize() {
        guard let image = image else { return }
        cancelRunning?()
        generation += 1
        let token = generation
        rows = []
        text = ""
        setMessage("")
        stage = .recognizing
        cancelRunning = recognizer.recognize(image, multilingual: multilingual) { [weak self] result in
            guard let self = self, token == self.generation else { return }
            self.cancelRunning = nil
            self.stage = .done
            switch result {
            case .failure(let failure):
                self.setMessage(failure.message, error: true)
            case .success(let fragments):
                self.rows = OCRText.rows(fragments)
                self.text = OCRText.compose(self.rows, joined: self.joinLines)
                self.finish()
            }
        }
    }

    private func finish() {
        guard !text.isEmpty else {
            setMessage(multilingual ? "没有识别到文字" : "没有识别到文字。如果不是中文或英文，可打开「多语言」再试")
            return
        }
        guard autoCopy else {
            setMessage("已识别 \(text.count) 个字符")
            return
        }
        if write(text) { setMessage("已识别并复制 \(text.count) 个字符") }
        else { setMessage("已识别 \(text.count) 个字符，但无法写入剪贴板", error: true) }
    }

    // MARK: 结果

    func copy() {
        guard stage == .done, !text.isEmpty else { return }
        if write(text) { setMessage("已复制到剪贴板") }
        else { setMessage("无法写入剪贴板", error: true) }
    }

    /// 可以接着处理识别结果的其他插件（如「AI 翻译」）；没有启用这样的插件时为空。
    var textTargets: [PluginTextTarget] { outlet?.targets() ?? [] }

    /// 把识别结果（含用户的修改）交给另一个插件，并切换过去。
    func send(to target: String) {
        guard active, stage == .done, !text.isEmpty else { return }
        if outlet?.send(text, target) != true { setMessage("无法把识别结果交给该插件", error: true) }
    }

    /// 写入剪贴板并记下新的变更计数，避免把自己写入的内容当成新输入。
    private func write(_ text: String) -> Bool {
        let written = pasteboard.write(text)
        seenClipboard = pasteboard.changeCount
        return written
    }

    /// 清空当前图片与结果，回到等待拖入的状态。不改动剪贴板与原文件。
    func clear() {
        cancelRunning?()
        cancelRunning = nil
        generation += 1
        loading += 1
        image = nil
        preview = nil
        sourceLabel = ""
        rows = []
        text = ""
        stage = .empty
        setMessage("")
    }

    // MARK: 选项

    func setMultilingual(_ enabled: Bool) {
        guard multilingual != enabled else { return }
        multilingual = enabled
        preferences?.set(enabled, forKey: Self.multilingualKey)
        // 语言范围变了，对当前图片重新识别。
        if image != nil { recognize() }
    }

    func setJoinLines(_ enabled: Bool) {
        guard joinLines != enabled else { return }
        joinLines = enabled
        preferences?.set(enabled, forKey: Self.joinLinesKey)
        if stage == .done { text = OCRText.compose(rows, joined: enabled) }
    }

    func setAutoCopy(_ enabled: Bool) {
        guard autoCopy != enabled else { return }
        autoCopy = enabled
        preferences?.set(enabled, forKey: Self.autoCopyKey)
    }

    private func setMessage(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error
    }
}

// MARK: - 界面

struct OCRPluginView: View {
    @ObservedObject var plugin: OCRPlugin
    @Binding var query: String
    @State private var dropTargeted = false

    private var recognizing: Bool { plugin.stage == .recognizing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if plugin.preview == nil { dropZone } else { workspace }
            controls
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
            footer
        }
        .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $dropTargeted) { providers in drop(providers) }
        // 面板重新获得焦点时看一眼剪贴板：截图后回到面板即可自动识别。
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            plugin.pollClipboard()
        }
    }

    private var workspace: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 8) {
                if let image = plugin.preview {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("待识别的图片")
                }
                Text(plugin.sourceLabel).font(.system(size: 10)).foregroundColor(ClaudeTheme.muted)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            .frame(width: 268, height: 250)
            .background(dropTargeted ? ClaudeTheme.accentTint : ClaudeTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(dropTargeted ? ClaudeTheme.accent : ClaudeTheme.cardBorder))

            ZStack {
                TextEditor(text: $plugin.text)
                    .font(.system(size: 13))
                    .foregroundColor(ClaudeTheme.ink)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .disabled(recognizing)
                    .accessibilityLabel("识别结果")
                if recognizing {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在识别…").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    }
                } else if plugin.text.isEmpty {
                    Text("没有文字").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 250)
            .background(ClaudeTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
        }
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            Image(systemName: "text.viewfinder").font(.system(size: 34, weight: .light))
            Text(dropTargeted ? "松手开始识别" : "将图片拖放到此处").font(.system(size: 14))
            Text("剪贴板里有图片时会自动识别：按 ⌃⇧⌘4 截图到剪贴板，再回到这里").font(.system(size: 11))
        }
        .foregroundColor(dropTargeted ? ClaudeTheme.accentDeep : ClaudeTheme.muted)
        .frame(maxWidth: .infinity).frame(height: 250)
        .background(dropTargeted ? ClaudeTheme.accentTint : ClaudeTheme.card.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(dropTargeted ? ClaudeTheme.accent : ClaudeTheme.cardBorder,
                        style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: [6]))
        )
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button("选择图片…") { plugin.choose() }
            Button("读取剪贴板") { plugin.readClipboard() }
                .help("识别剪贴板里的图片，或在访达中复制的图片文件")
            if plugin.preview != nil {
                Button("清空") { plugin.clear() }
            }
            Spacer()
            option("多语言", isOn: plugin.multilingual,
                   help: "默认识别中文与英文；打开后自动判断语言，并支持日、韩、法、德等") { plugin.setMultilingual($0) }
            option("忽略换行", isOn: plugin.joinLines,
                   help: "把多行合并为一段") { plugin.setJoinLines($0) }
            option("自动复制", isOn: plugin.autoCopy,
                   help: "识别完成后自动把结果复制到剪贴板") { plugin.setAutoCopy($0) }
            Button("复制结果") { plugin.copy() }
                .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                .disabled(recognizing || plugin.text.isEmpty)
            // 接着处理识别结果的入口：只在启用了能接收文字的插件（如「AI 翻译」）时出现。
            ForEach(plugin.textTargets) { target in
                Button(target.action) { plugin.send(to: target.id) }
                    .disabled(recognizing || plugin.text.isEmpty)
                    .help("把识别出的文字交给「\(target.title)」；图片不会被发送")
            }
        }
        .controlSize(.small)
    }

    private func option(_ title: String, isOn: Bool, help: String, set: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: set))
            .toggleStyle(.checkbox)
            .font(.system(size: 11)).foregroundColor(ClaudeTheme.ink)
            .help(help)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock").font(.system(size: 10))
            Text("在本机识别，图片不上传").font(.system(size: 10)).lineLimit(1)
            Spacer()
        }
        .foregroundColor(ClaudeTheme.muted)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let plugin = self.plugin
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url else { return }
                DispatchQueue.main.async { plugin.open(url) }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data = data else { return }
                DispatchQueue.main.async { plugin.accept(data, label: "拖入的图片") }
            }
            return true
        }
        return false
    }
}
