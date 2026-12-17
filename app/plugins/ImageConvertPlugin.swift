import AppKit
import SwiftUI
import Combine
import ImageIO
import UniformTypeIdentifiers

// 图片格式转换。操作参考 https://picflow.com/tools/convert/png-to-webp，独立实现，未使用其代码或资源。
// 只在本机处理用户交给插件的图片。文件写到用户选中的目录，重名自动编号，不替换原件。

enum ConversionFailure: String, Error {
    case unreadable = "无法读取，请选择普通图片文件"
    case tooLarge = "超过限制（50 MB、3200 万像素或单边 16384 像素）"
    case webpSize = "WebP 单边不能超过 16383 像素，请缩小图片或选择其他格式"
    case unsupported = "无法解码此图片或格式不受支持"
    case mismatch = "与所选源格式不符，请改用自动识别"
    case encode = "无法编码，请换一种目标格式"
    case write = "无法另存，请检查文件名和目录写入权限"
}

// MARK: - WebP

/// ImageIO 并非在所有目标系统上都提供 WebP 编码。这里用 VP8L 写单帧 8 位 RGBA，
/// 使用固定前缀表和水平、垂直两种重复像素引用。格式见 Google WebP Lossless Bitstream Specification。
private struct WebPLossless {
    private var bytes = Data()
    private var pending = 0
    private var bits = 0

    private mutating func put(_ value: Int, _ length: Int) {
        pending |= value << bits
        bits += length
        while bits >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: pending))
            pending >>= 8
            bits -= 8
        }
    }

    // 数据位低位在前，前缀码高位在前。
    private static let reversed: [Int] = (0..<256).map { byte in
        (0..<8).reduce(0) { ($0 << 1) | ((byte >> $1) & 1) }
    }

    private mutating func tree(green: Bool) {
        // 码长表只使用 8 和 9。绿色通道还需要 24 个长度符号，
        // 232 个 8 位码 + 48 个 9 位码恰好组成完整的二叉树。
        put(0, 1)
        put(13 - 4, 4)
        for i in 0..<13 { put(i >= 11 ? 1 : 0, 3) }
        put(0, 1)
        for index in 0..<(green ? 280 : 256) { put(green && index >= 232 ? 1 : 0, 1) }
    }

    private mutating func greenCode(_ symbol: Int) {
        if symbol < 232 {
            put(Self.reversed[symbol], 8)
        } else {
            let code = 464 + symbol - 232
            put((Self.reversed[code & 255] << 1) | 1, 9)
        }
    }

    private mutating func copyPixels(_ count: Int, above: Bool) {
        let value = count - 1
        if value < 4 {
            greenCode(256 + value)
        } else {
            let extra = Int.bitWidth - value.leadingZeroBitCount - 2
            greenCode(256 + 2 * extra + (value >> extra))
            put(value & ((1 << extra) - 1), extra)
        }
        put(above ? 0 : 1, 1)
    }

    private func component(_ pixel: UInt32, shift: Int, alpha: Int) -> Int {
        let value = Int(pixel >> shift) & 255
        if alpha == 255 || alpha == 0 { return value }
        return min(255, (value * 255 + alpha / 2) / alpha)
    }

    mutating func encode(_ image: CGImage) throws -> Data {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let storage = context.data else { throw ConversionFailure.encode }
        defer { withExtendedLifetime(context) {} }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // 支持的 macOS 架构均为小端序，内存 RGBA 对应 UInt32 的 ABGR。
        let pixels = UnsafeBufferPointer(start: storage.assumingMemoryBound(to: UInt32.self), count: width * height)
        let alpha = pixels.contains { $0 >> 24 != 255 }
        put(0x2f, 8)
        put(width - 1, 14)
        put(height - 1, 14)
        put(alpha ? 1 : 0, 1)
        put(0, 6) // 版本 0、无变换、无颜色缓存、单组前缀表
        tree(green: true)
        tree(green: false)
        tree(green: false)
        if alpha { tree(green: false) }
        else { put(5, 3); put(255, 8) } // 单符号 255
        put(3, 3); put(0, 1); put(1, 8) // 距离前缀 0、1 分别代表上方和左侧

        var i = 0
        var nextCheck = 0
        while i < pixels.count {
            if i >= nextCheck {
                try Task.checkCancellation()
                nextCheck = i + 65536
            }
            let pixel = pixels[i]
            let above = i >= width && pixel == pixels[i - width]
            let distance = above ? width : 1
            if i > 0 && pixel == pixels[i - distance] {
                var length = 1
                let limit = min(4096, pixels.count - i)
                while length < limit && pixels[i + length] == pixels[i + length - distance] { length += 1 }
                copyPixels(length, above: above)
                i += length
            } else {
                let a = Int(pixel >> 24)
                greenCode(component(pixel, shift: 8, alpha: a))
                put(Self.reversed[component(pixel, shift: 0, alpha: a)], 8)
                put(Self.reversed[component(pixel, shift: 16, alpha: a)], 8)
                if alpha { put(Self.reversed[a], 8) }
                i += 1
            }
        }
        if bits > 0 { put(0, 8 - bits) }
        let size = bytes.count
        if size % 2 != 0 { bytes.append(0) }
        var result = Data("RIFF".utf8)
        withUnsafeBytes(of: UInt32(12 + bytes.count).littleEndian) { result.append(contentsOf: $0) }
        result.append(contentsOf: "WEBPVP8L".utf8)
        withUnsafeBytes(of: UInt32(size).littleEndian) { result.append(contentsOf: $0) }
        result.append(bytes)
        return result
    }
}

// MARK: - 静态图片转码

enum ConversionFormat: String, CaseIterable, Identifiable {
    case auto = "自动识别", png = "PNG", jpg = "JPG", webp = "WEBP", heic = "HEIC", tiff = "TIFF"
    case gif = "GIF", bmp = "BMP", ico = "ICO", psd = "PSD", avif = "AVIF", raw = "RAW", jp2 = "JP2"

    var id: String { rawValue }
    // ImageIO 返回的标识不依赖访达的文件扩展名关联。
    var identifier: String {
        switch self {
        case .auto: return "public.image"
        case .raw: return "public.camera-raw-image"
        case .png: return "public.png"
        case .jpg: return "public.jpeg"
        case .webp: return "org.webmproject.webp"
        case .heic: return "public.heic"
        case .tiff: return "public.tiff"
        case .gif: return "com.compuserve.gif"
        case .bmp: return "com.microsoft.bmp"
        case .ico: return "com.microsoft.ico"
        case .psd: return "com.adobe.photoshop-image"
        case .avif: return "public.avif"
        case .jp2: return "public.jpeg-2000"
        }
    }

    static func detect(_ identifier: String) -> Self? {
        if identifier.hasSuffix("raw-image") || UTType(identifier)?.conforms(to: .rawImage) == true { return .raw }
        if identifier == "public.heif" { return .heic }
        return allCases.first { $0 != .auto && $0.identifier == identifier }
    }
    var suffix: String { rawValue.lowercased() }

    static var outputs: [Self] {
        let supported = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return allCases.filter { $0 == .webp || ($0 != .auto && $0 != .raw && supported.contains($0.identifier)) }
    }
}

enum ConversionInput {
    case file(URL)
    case clipboard(Data)

    var fileURL: URL? {
        if case .file(let url) = self { return url }
        return nil
    }

    var name: String {
        switch self {
        case .file(let url): return url.lastPathComponent
        case .clipboard: return "剪贴板图片"
        }
    }
}

enum ImageConversion {
    static let maxBytes = 50 * 1024 * 1024

    static func read(_ input: ConversionInput) throws -> Data {
        switch input {
        case .clipboard(let data): return data
        case .file(let url):
            guard url.isFileURL else { throw ConversionFailure.unreadable }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw ConversionFailure.unreadable }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ConversionFailure.unreadable }
            guard info.st_size <= maxBytes else { throw ConversionFailure.tooLarge }
            guard let data = try? file.read(upToCount: maxBytes + 1) else { throw ConversionFailure.unreadable }
            return data
        }
    }

    static func encode(_ data: Data, from: ConversionFormat, to: ConversionFormat) throws -> Data {
        guard data.count <= maxBytes else { throw ConversionFailure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source), let type = ConversionFormat.detect(identifier as String),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw ConversionFailure.unsupported }
        guard from == .auto || type == from else { throw ConversionFailure.mismatch }
        guard width <= 16384, height <= 16384, width * height <= 32_000_000 else { throw ConversionFailure.tooLarge }
        // 部分 WebP 解码器无法读取 VP8L 字段所能表示的最大尺寸 16384。
        if to == .webp && max(width, height) > 16383 { throw ConversionFailure.webpSize }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: to == .ico ? min(max(width, height), 256) : max(width, height)
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ConversionFailure.unsupported
        }
        guard image.width <= 16384, image.height <= 16384, image.width * image.height <= 32_000_000 else { throw ConversionFailure.tooLarge }
        if to == .ico { image = try icon(image) }
        if to == .webp {
            var encoder = WebPLossless()
            return try encoder.encode(image)
        }
        let output = NSMutableData()
        guard ConversionFormat.outputs.contains(to),
              let writer = CGImageDestinationCreateWithData(output, to.identifier as CFString, 1, nil)
        else { throw ConversionFailure.encode }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92,
                                           kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)]
        CGImageDestinationAddImage(writer, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw ConversionFailure.encode }
        return output as Data
    }

    // ICO 编码器只接受标准尺寸的方形画布。将原图等比居中，空白区域保留透明。
    private static func icon(_ image: CGImage) throws -> CGImage {
        let longest = max(image.width, image.height)
        let side = [16, 32, 48, 64, 128, 256].first { $0 >= longest } ?? 256
        if image.width == side && image.height == side { return image }
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ConversionFailure.encode }
        let width = max(1, image.width * side / longest)
        let height = max(1, image.height * side / longest)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        guard let icon = context.makeImage() else { throw ConversionFailure.encode }
        return icon
    }

    static func export(_ data: Data, name: String, to format: ConversionFormat, in folder: URL) throws -> URL {
        guard folder.isFileURL else { throw ConversionFailure.write }
        let stem = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        for number in 0...999 {
            let suffix = number == 0 ? "" : " (\(number))"
            let url = folder.appendingPathComponent(stem + suffix + "." + format.suffix, isDirectory: false)
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists { continue }
            catch { throw ConversionFailure.write }
        }
        throw ConversionFailure.write
    }
}

// MARK: - 文件选择与批量队列

struct ConversionIO {
    var choose: () -> [URL]
    var paste: () -> [ConversionInput]
    var folder: () -> URL?
    var convert: (ConversionInput, ConversionFormat, ConversionFormat, URL) async throws -> URL
    var reveal: (URL) -> Void

    static let live = ConversionIO(choose: {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : []
    }, paste: {
        let board = NSPasteboard.general
        if board.types?.contains(.fileURL) == true {
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            return (urls ?? []).map(ConversionInput.file)
        }
        guard let type = board.availableType(from: [.png, .tiff]), let data = board.data(forType: type) else { return [] }
        return [.clipboard(data)]
    }, folder: {
        let panel = NSOpenPanel()
        panel.prompt = "转换并保存"
        panel.message = "选择输出文件夹，重名会自动编号"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }, convert: { input, from, to, directory in
        try autoreleasepool {
            try Task.checkCancellation()
            let bytes = try ImageConversion.encode(ImageConversion.read(input), from: from, to: to)
            try Task.checkCancellation()
            return try ImageConversion.export(bytes, name: input.name, to: to, in: directory)
        }
    }, reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) })
}

struct ConversionJob: Identifiable {
    let id = UUID()
    let input: ConversionInput
    var output: URL?
    var error: String?
}

final class ImageConvertPlugin: ObservableObject, SwitcherPlugin {
    let id = "image-convert"
    let title = "图片格式转换"
    let summary = "本机批量转换 PNG、JPG、WebP 等图片，保留原图"
    let icon = "photo.on.rectangle.angled"
    let keywords = "图片 格式 转换 转化 转图 image convert png jpeg jpg webp heic tiff gif bmp ico psd avif raw jp2"
    let searchPlaceholder = "粘贴图片文件路径后回车…"
    let keepsPanelOpen = true
    let acceptsImages = true
    var onChange: (() -> Void)?

    @Published private(set) var jobs: [ConversionJob] = []
    @Published private(set) var current: UUID?
    @Published private(set) var message = ""
    @Published private(set) var from: ConversionFormat = .auto
    @Published private(set) var to: ConversionFormat = .webp
    private let io: ConversionIO
    private var active = false
    private var batch: Task<Void, Never>?
    private var subscription: AnyCancellable?
    private var generation = 0
    static let limit = 50

    init(io: ConversionIO) {
        self.io = io
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> ImageConvertPlugin { ImageConvertPlugin(io: .live) }

    var busy: Bool { current != nil }
    var finished: Int { jobs.filter { $0.output != nil }.count }
    func activate(query: String) { active = true }
    func acceptClipboardImage() { paste() }

    func deactivate() {
        active = false
        clear()
    }

    func submit(query: String) {
        guard active, !busy else { return }
        let path = (query as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { message = "请输入以 / 或 ~/ 开头的图片路径"; return }
        add([.file(URL(fileURLWithPath: path, isDirectory: false))])
    }

    func choose() {
        guard active, !busy else { return }
        let urls = io.choose()
        if !urls.isEmpty { add(urls.map(ConversionInput.file)) }
    }

    func paste() {
        guard active, !busy else { return }
        let inputs = io.paste()
        guard !inputs.isEmpty else { message = "剪贴板里没有图片或图片文件"; return }
        add(inputs)
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard active, !busy else { return false }
        let token = generation
        let limited = providers.count > Self.limit
        for provider in providers.prefix(Self.limit) {
            _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                DispatchQueue.main.async {
                    guard let self = self, token == self.generation, !self.busy else { return }
                    guard let url = url else { self.message = ConversionFailure.unreadable.rawValue; return }
                    self.add([.file(url)])
                    if limited { self.message = "每批最多 50 张，超出的图片未添加" }
                }
            }
        }
        return true
    }

    func add(_ inputs: [ConversionInput]) {
        guard active, !busy else { return }
        message = ""
        for input in inputs {
            guard jobs.count < Self.limit else { message = "每批最多 50 张，超出的图片未添加"; return }
            switch input {
            case .file(let url):
                guard url.isFileURL else { message = "仅支持本机图片文件"; continue }
                if jobs.contains(where: { $0.input.fileURL == url }) { continue }
            case .clipboard(let data):
                let total = jobs.reduce(data.count) { n, job in
                    if case .clipboard(let old) = job.input { return n + old.count }
                    return n
                }
                guard total <= ImageConversion.maxBytes else { message = "剪贴板图片合计不能超过 50 MB"; continue }
            }
            jobs.append(ConversionJob(input: input))
        }
    }

    func select(source: ConversionFormat, output: ConversionFormat) {
        guard active, !busy, ConversionFormat.outputs.contains(output), source != from || output != to else { return }
        from = source
        to = output
        jobs = jobs.map { ConversionJob(input: $0.input) }
        message = ""
    }

    func start() {
        guard active, !busy, let first = jobs.first(where: { $0.output == nil }),
              let folder = io.folder(), active else { return }
        message = ""
        current = first.id
        let token = generation
        batch = Task { @MainActor [weak self] in
            guard let self = self, token == self.generation else { return }
            for index in self.jobs.indices where self.jobs[index].output == nil {
                let job = self.jobs[index]
                self.current = job.id
                self.jobs[index].error = nil
                do {
                    let url = try await self.io.convert(job.input, self.from, self.to, folder)
                    guard token == self.generation else { return }
                    self.jobs[index].output = url
                } catch {
                    guard token == self.generation else { return }
                    self.jobs[index].error = (error as? ConversionFailure)?.rawValue ?? "转换失败，请重试"
                }
            }
            self.current = nil
            self.batch = nil
        }
    }

    func cancel() {
        generation &+= 1
        batch?.cancel()
        batch = nil
        current = nil
    }

    func clear() {
        cancel()
        jobs = []
        message = ""
    }

    func remove(_ id: UUID) {
        guard !busy else { return }
        jobs.removeAll { $0.id == id }
    }

    func reveal(_ url: URL) {
        guard active, jobs.contains(where: { $0.output == url }) else { return }
        io.reveal(url)
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(ImageConvertView(plugin: self))
    }
}

// MARK: - 界面

private struct ImageConvertView: View {
    @ObservedObject var plugin: ImageConvertPlugin
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                FormatMenu(label: "源格式", options: ConversionFormat.allCases, value: plugin.from) {
                    plugin.select(source: $0, output: plugin.to)
                }
                Image(systemName: "arrow.right").foregroundColor(ClaudeTheme.muted)
                FormatMenu(label: "目标格式", options: ConversionFormat.outputs, value: plugin.to) {
                    plugin.select(source: plugin.from, output: $0)
                }
                Spacer()
                Label("仅在本机处理", systemImage: "lock").font(.caption).foregroundColor(ClaudeTheme.muted)
            }.disabled(plugin.busy)
            VStack(spacing: 10) {
                if plugin.jobs.isEmpty {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 28))
                    Text("拖入图片，或从访达选择文件").font(.system(size: 14, weight: .medium))
                }
                HStack {
                    Button("选择图片…") { plugin.choose() }
                    Button("粘贴图片") { plugin.paste() }
                    if !plugin.jobs.isEmpty {
                        Spacer()
                        Button("清空列表") { plugin.clear() }
                    }
                }
                .controlSize(.small)
            }
            .padding(plugin.jobs.isEmpty ? 28 : 12).frame(maxWidth: .infinity)
            .background(targeted ? ClaudeTheme.accentTint : ClaudeTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(targeted ? ClaudeTheme.accent : ClaudeTheme.cardBorder,
                                                             style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
            .disabled(plugin.busy)
            .onDrop(of: [UTType.fileURL], isTargeted: $targeted, perform: plugin.drop)
            PluginMessageBar(text: plugin.message, isError: true)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("每批最多 50 张 · 单张不超过 50 MB、3200 万像素 · 重名自动编号")
                    Text("仅导出首帧或合并图层后的画面，不保留原始元数据" + (plugin.to == .ico ? " · ICO 等比居中，最大 256 × 256" : ""))
                }.font(.caption).foregroundColor(ClaudeTheme.muted)
                Spacer()
                if !plugin.jobs.isEmpty {
                    Text("已保存 \(plugin.finished) / \(plugin.jobs.count)").font(.caption).monospacedDigit()
                }
                if plugin.busy {
                    Button("取消") { plugin.cancel() }
                } else {
                    Button(plugin.jobs.contains { $0.error != nil } ? "重试未完成项…" : "转换并另存…") { plugin.start() }
                        .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                        .disabled(plugin.finished == plugin.jobs.count)
                }
            }
            ForEach(plugin.jobs) { job in
                HStack(spacing: 10) {
                    Image(systemName: "photo").foregroundColor(ClaudeTheme.muted)
                    Text(job.input.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let url = job.output {
                        Button { plugin.reveal(url) } label: {
                            Label(url.lastPathComponent, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        }.help("在访达中显示").buttonStyle(.plain).foregroundColor(ClaudeTheme.success)
                    } else if let error = job.error {
                        Text(error).foregroundColor(ClaudeTheme.error)
                    } else if job.id == plugin.current {
                        ProgressView().controlSize(.small)
                    }
                    Button { plugin.remove(job.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).disabled(plugin.busy).accessibilityLabel("从列表移除")
                }
                .font(.system(size: 12)).padding(11).background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }.foregroundColor(ClaudeTheme.ink)
    }
}

private struct FormatMenu: View {
    let label: String
    let options: [ConversionFormat]
    let value: ConversionFormat
    let select: (ConversionFormat) -> Void
    @State private var expanded = false
    @State private var search = ""

    var body: some View {
        Button { search = ""; expanded = true } label: {
            HStack(spacing: 9) {
                Text(value.id).font(.system(size: 13, weight: .semibold))
                Image(systemName: "chevron.down").font(.caption)
            }
            .frame(width: 112, height: 36).background(ClaudeTheme.card).clipShape(Capsule())
            .overlay(Capsule().stroke(ClaudeTheme.cardBorder))
        }
        .buttonStyle(.plain).accessibilityLabel(label + " " + value.id)
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("搜索" + label, text: $search).textFieldStyle(.roundedBorder)
                let matches = options.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }
                if matches.isEmpty { Text("没有匹配的格式").foregroundColor(ClaudeTheme.muted) }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                    ForEach(matches) { option in
                        Button { select(option); expanded = false } label: {
                            Text(option.id).font(.system(size: 12, weight: .medium))
                                .foregroundColor(option == value ? ClaudeTheme.accent : ClaudeTheme.ink)
                                .frame(maxWidth: .infinity).frame(height: 32)
                                .background(option == value ? ClaudeTheme.accentTint : ClaudeTheme.card)
                                .clipShape(Capsule()).overlay(Capsule().stroke(ClaudeTheme.cardBorder))
                        }.buttonStyle(.plain)
                    }
                }
            }.padding(14).frame(width: 300)
        }
    }
}
