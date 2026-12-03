import SwiftUI
import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

// MARK: - TinyPNG 插件
//
// 迁移自 uTools 插件「tinypng压缩图片」（https://github.com/csj8520/utools-plugin-tinypng，MIT）。
// 交互与原插件一致：添加图片或文件夹 → 逐张压缩 → 复制结果或覆盖原图；实现为原生重写。
// 与原插件不同的是压缩通道：这里只走 Tinify 官方 API（需要 API Key），
// 不使用原插件的非官方网页接口，也不伪造来源 IP 绕过限流。
//
// 隐私与安全边界：
//   · API Key 只保存在本机钥匙串，或由用户自行管理的环境变量提供；不写入文件、日志或诊断包；
//   · 只向 api.tinify.com 发请求并拒绝一切重定向，Authorization 不会被带到其他主机；
//   · 图片只在用户主动添加后上传；压缩结果暂存于临时目录，覆盖原图必须二次确认；
//   · 用户进入插件前不读取钥匙串、不联网、不访问文件。

// MARK: 格式化

enum TinyFormat {
    /// 与原插件一致：1024 进制、两位小数；0 显示为 0B。
    static func bytes(_ value: Int) -> String {
        guard value > 0 else { return "0B" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(value)
        var index = 0
        while size >= 1024, index < units.count - 1 {
            size /= 1024
            index += 1
        }
        return String(format: "%.2f", size) + " " + units[index]
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.2f", ratio * 100) + "%"
    }

    static func age(since date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if seconds < 86400 { return "\(seconds / 3600) 小时前" }
        return "\(seconds / 86400) 天前"
    }
}

// MARK: 文件收集

struct TinyCandidate: Equatable {
    /// 相对所选项目上级目录的名称，例如 slots/slot-1.png。
    let name: String
    let url: URL
    let size: Int
}

struct TinyScan: Equatable {
    var images: [TinyCandidate] = []
    /// 因同名而跳过的文件。
    var duplicates: [String] = []
    /// 超过单批上限，其余已忽略。
    var truncated = false
}

enum TinyScanner {
    static let extensions: Set<String> = ["png", "jpg", "jpeg", "webp"]
    static let maxImages = 500

    static func isImage(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// 扫描文件夹时跳过隐藏项与 node_modules。
    static func isExcluded(_ name: String) -> Bool {
        name.hasPrefix(".") || name == "node_modules"
    }

    /// 形如 /a/b 或 ~/a/b 的输入视为路径。只做字面判断，不访问文件系统。
    static func path(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else { return nil }
        return URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath).standardizedFileURL
    }

    static func collect(_ inputs: [URL]) -> TinyScan {
        var scan = TinyScan()
        var names = Set<String>()
        for input in inputs {
            let root = input.resolvingSymlinksInPath().standardizedFileURL
            for (name, file) in files(under: root, named: root.lastPathComponent) {
                if scan.images.count >= maxImages {
                    scan.truncated = true
                    return scan
                }
                guard names.insert(name).inserted else {
                    scan.duplicates.append(name)
                    continue
                }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                scan.images.append(TinyCandidate(name: name, url: file, size: size))
            }
        }
        return scan
    }

    /// 递归列出图片，按名称排序；不跟随文件夹内的符号链接。
    /// 名称在递归中逐级拼接，不依赖路径前缀比较（同一目录可能有 /var 与 /private/var 两种写法）。
    private static func files(under url: URL, named name: String) -> [(String, URL)] {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) else { return [] }
        if values.isRegularFile == true { return isImage(url) ? [(name, url)] : [] }
        guard values.isDirectory == true,
              let children = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) else { return [] }
        var found: [(String, URL)] = []
        let ordered = children.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        for child in ordered {
            if isExcluded(child.lastPathComponent) { continue }
            if (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
            found += files(under: child, named: name + "/" + child.lastPathComponent)
            if found.count > maxImages { break }
        }
        return found
    }
}

// MARK: 模型

struct TinyImage: Identifiable, Equatable {
    enum Stage: Equatable {
        case waiting
        case uploading
        case downloading
        case done
        case failed(String)
        case canceled
    }

    let id: Int
    let name: String
    let source: URL
    /// 压缩结果在临时目录中的位置。
    let output: URL
    let size: Int
    var compressedSize: Int?
    var stage: Stage = .waiting
    var replaced = false

    var isActive: Bool { stage == .waiting || stage == .uploading || stage == .downloading }
    var isDone: Bool { stage == .done }

    /// 与原插件一致的三段进度：上传、压缩、下载。
    var progress: Double {
        switch stage {
        case .uploading: return 0.33
        case .downloading: return 0.67
        case .done: return 1
        case .waiting, .failed, .canceled: return 0
        }
    }

    var saved: Double? {
        guard let compressed = compressedSize, size > 0 else { return nil }
        return Double(size - compressed) / Double(size)
    }
}

struct TinyTotals: Equatable {
    let count: Int
    let progress: Double
    let success: Int
    let failed: Int
    let canceled: Int
    let reduced: Int
    let ratio: Double

    /// 全部结束且至少成功一张，才允许批量复制与覆盖。
    var complete: Bool { success > 0 && success + failed + canceled == count }
}

struct TinyBatch: Identifiable, Equatable {
    let id: Int
    let date: Date
    let directory: URL
    var images: [TinyImage]

    var totals: TinyTotals {
        let total = images.reduce(0) { $0 + $1.size }
        let remaining = images.reduce(0) { $0 + ($1.compressedSize ?? $1.size) }
        let reduced = total - remaining
        return TinyTotals(
            count: images.count,
            progress: images.isEmpty ? 0 : images.reduce(0) { $0 + $1.progress } / Double(images.count),
            success: images.filter { $0.isDone }.count,
            failed: images.filter { if case .failed = $0.stage { return true } else { return false } }.count,
            canceled: images.filter { $0.stage == .canceled }.count,
            reduced: reduced,
            ratio: total > 0 ? Double(reduced) / Double(total) : 0)
    }
}

struct TinyRef: Hashable {
    let batch: Int
    let image: Int
}

enum TinyFailure: Error, Equatable {
    case unauthorized
    case limited
    case unsupported
    case rejected(String)
    case server(Int)
    case transport(String)
    case malformed

    var message: String {
        switch self {
        case .unauthorized: return "API Key 无效或已失效"
        case .limited: return "本月压缩额度已用完，或请求过于频繁"
        case .unsupported: return "不支持的图片格式"
        case .rejected(let detail): return detail.isEmpty ? "TinyPNG 拒绝了本次请求" : "TinyPNG 拒绝了本次请求：\(detail)"
        case .server(let code): return "TinyPNG 服务暂时不可用（HTTP \(code)）"
        case .transport(let detail): return "无法连接 TinyPNG：\(detail)"
        case .malformed: return "TinyPNG 返回了无法识别的数据"
        }
    }
}

// MARK: 凭据与剪贴板

enum TinyEnvironment {
    static let names = ["TINIFY_API_KEY", "TINYPNG_API_KEY"]

    static func key(_ environment: [String: String]) -> String? {
        for name in names {
            if let text = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }
}

protocol TinyPasteboard {
    /// 剪贴板中的文件（在访达里复制的图片或文件夹）。
    func fileURLs() -> [URL]
    func write(_ urls: [URL]) -> Bool
}

struct SystemTinyPasteboard: TinyPasteboard {
    func fileURLs() -> [URL] {
        let objects = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    func write(_ urls: [URL]) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        return board.writeObjects(urls.map { $0 as NSURL })
    }
}

// MARK: 网络

struct TinyResponse {
    let status: Int
    /// 响应头，键为小写。
    let headers: [String: String]
    let body: Data
}

typealias TinyCancel = () -> Void

protocol TinyTransport: AnyObject {
    /// upload 非空时把该文件作为请求体。completion 必须在主线程回调，且不得早于 send 返回。
    /// 返回值用于取消请求。
    func send(_ request: URLRequest, upload: URL?,
              completion: @escaping (Result<TinyResponse, TinyFailure>) -> Void) -> TinyCancel
}

/// 临时会话：不保存 Cookie 与缓存；拒绝一切重定向。
final class URLSessionTinyTransport: NSObject, TinyTransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: URLRequest, upload: URL?,
              completion: @escaping (Result<TinyResponse, TinyFailure>) -> Void) -> TinyCancel {
        let task: URLSessionTask
        if let upload = upload {
            task = session.uploadTask(with: request, fromFile: upload) { data, response, error in
                let result = URLSessionTinyTransport.result(data, response, error)
                DispatchQueue.main.async { completion(result) }
            }
        } else {
            task = session.dataTask(with: request) { data, response, error in
                let result = URLSessionTinyTransport.result(data, response, error)
                DispatchQueue.main.async { completion(result) }
            }
        }
        task.resume()
        return { task.cancel() }
    }

    private static func result(_ data: Data?, _ response: URLResponse?, _ error: Error?) -> Result<TinyResponse, TinyFailure> {
        guard let http = response as? HTTPURLResponse else {
            return .failure(.transport(error?.localizedDescription ?? "未知网络错误"))
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        return .success(TinyResponse(status: http.statusCode, headers: headers, body: data ?? Data()))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct TinyShrunk: Equatable {
    let output: URL
    let size: Int
    /// 本月已用压缩次数（响应头 Compression-Count）。
    let used: Int?
}

struct TinyDownload: Equatable {
    let data: Data
    let used: Int?
}

private struct TinyOutputDTO: Decodable {
    let url: String?
    let size: Int?
}

private struct TinyShrinkDTO: Decodable {
    let output: TinyOutputDTO?
}

/// Tinify 官方 API：https://tinypng.com/developers/reference
struct TinyClient {
    static let host = "api.tinify.com"

    let key: String
    let transport: TinyTransport

    var authorization: String {
        "Basic " + Data("api:\(key)".utf8).base64EncodedString()
    }

    /// 校验 Key：不带图片请求 /shrink（官方客户端的做法，不消耗额度）。
    /// 401 为无效；400、415、429 说明 Key 本身有效。成功时返回本月已用次数（如有）。
    @discardableResult
    func validate(done: @escaping (Result<Int?, TinyFailure>) -> Void) -> TinyCancel {
        guard let request = request("POST", "https://\(Self.host)/shrink") else {
            done(.failure(.malformed))
            return {}
        }
        return transport.send(request, upload: nil) { result in
            switch result {
            case .failure(let failure):
                done(.failure(failure))
            case .success(let response):
                switch response.status {
                case 200..<300, 400, 415, 429: done(.success(Self.used(response)))
                default: done(.failure(Self.failure(for: response) ?? .malformed))
                }
            }
        }
    }

    func shrink(_ file: URL, done: @escaping (Result<TinyShrunk, TinyFailure>) -> Void) -> TinyCancel {
        guard var request = request("POST", "https://\(Self.host)/shrink") else {
            done(.failure(.malformed))
            return {}
        }
        request.setValue(Self.contentType(file), forHTTPHeaderField: "Content-Type")
        return transport.send(request, upload: file) { result in
            switch result {
            case .failure(let failure):
                done(.failure(failure))
            case .success(let response):
                if let failure = Self.failure(for: response) {
                    done(.failure(failure))
                } else if let shrunk = Self.shrunk(response) {
                    done(.success(shrunk))
                } else {
                    done(.failure(.malformed))
                }
            }
        }
    }

    func download(_ output: URL, done: @escaping (Result<TinyDownload, TinyFailure>) -> Void) -> TinyCancel {
        guard Self.outputURL(output.absoluteString) != nil, let request = request("GET", output.absoluteString) else {
            done(.failure(.malformed))
            return {}
        }
        return transport.send(request, upload: nil) { result in
            switch result {
            case .failure(let failure):
                done(.failure(failure))
            case .success(let response):
                if let failure = Self.failure(for: response) {
                    done(.failure(failure))
                } else if response.body.isEmpty {
                    done(.failure(.malformed))
                } else {
                    done(.success(TinyDownload(data: response.body, used: Self.used(response))))
                }
            }
        }
    }

    private func request(_ method: String, _ address: String) -> URLRequest? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    static func contentType(_ file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "png": return "image/png"
        case "webp": return "image/webp"
        default: return "image/jpeg"
        }
    }

    /// 压缩结果必须仍在 api.tinify.com 上，避免把 Authorization 发往其他主机。
    static func outputURL(_ text: String) -> URL? {
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.host?.lowercased() == host, parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443, parts.path.hasPrefix("/output/") else { return nil }
        return parts.url
    }

    static func shrunk(_ response: TinyResponse) -> TinyShrunk? {
        let dto = try? JSONDecoder().decode(TinyShrinkDTO.self, from: response.body)
        guard let address = dto?.output?.url ?? response.headers["location"],
              let output = outputURL(address) else { return nil }
        return TinyShrunk(output: output, size: dto?.output?.size ?? 0, used: used(response))
    }

    static func used(_ response: TinyResponse) -> Int? {
        response.headers["compression-count"].flatMap { Int($0) }
    }

    static func failure(for response: TinyResponse) -> TinyFailure? {
        switch response.status {
        case 200..<300: return nil
        case 300..<400: return .rejected("请求被重定向，已拒绝跟随")
        case 401: return .unauthorized
        case 415: return .unsupported
        case 429: return .limited
        case 500...: return .server(response.status)
        default: return .rejected(detail(response.body))
        }
    }

    /// 提取接口的错误说明；限制长度，避免把整段响应放进界面。
    static func detail(_ body: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "" }
        return String((object["message"] as? String ?? "").prefix(200))
    }
}

// MARK: 插件

final class TinyPNGPlugin: ObservableObject, SwitcherPlugin {
    enum Access: Equatable {
        /// 尚未进入过插件：没有读取任何凭据。
        case idle
        case needsKey
        case verifying
        case ready
    }

    enum Source: String {
        case keychain
        case environment
    }

    enum ReplaceTarget: Equatable {
        case image(TinyRef)
        case batch(Int)
    }

    static let sourceKey = "plugin.tinypng.source"
    static let concurrency = 3
    /// 超过这个数量的批次需要确认后才开始，避免误拖入大文件夹耗尽额度。
    static let confirmAbove = 20
    static let maxFileSize = 64 * 1024 * 1024

    let id = "tinypng"
    let title = "TinyPNG"
    let summary = "压缩 PNG、JPG 与 WebP 图片，可复制结果或覆盖原图"
    let icon = "photo.on.rectangle.angled"
    let keywords = "tinypng tinify 压缩图片 图片压缩 png jpg jpeg webp compress image"
    let searchPlaceholder = "筛选文件名，或粘贴路径后回车添加…"
    /// 打开期间面板保持显示，才能从访达把文件拖进来。
    let keepsPanelOpen = true
    var onChange: (() -> Void)?

    @Published private(set) var access: Access = .idle
    @Published private(set) var source: Source = .keychain
    @Published private(set) var batches: [TinyBatch] = []
    @Published var selected: Int?
    /// 数量较多、等待确认的一批。
    @Published private(set) var pending: TinyScan?
    @Published private(set) var scanning = false
    /// 等待确认的覆盖操作。
    @Published private(set) var confirming: ReplaceTarget?
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    /// 本月已用压缩次数，来自最近一次响应。
    @Published private(set) var used: Int?
    @Published var keyInput = ""

    private let store: PluginSecretStore
    private let transport: TinyTransport
    private let environment: [String: String]
    private let preferences: UserDefaults?
    private let tempRoot: URL
    private let pasteboard: TinyPasteboard
    private let picker: (@escaping ([URL]) -> Void) -> Void
    private let background: (@escaping () -> Void) -> Void
    private let now: () -> Date
    private var client: TinyClient?
    private var keySerial = 0
    private var batchSerial = 0
    /// 每张图片的尝试次数：取消或重试后，旧请求的回调一律丢弃。
    private var attempts: [TinyRef: Int] = [:]
    private var running: [TinyRef: TinyCancel] = [:]
    /// Key 就绪前收到的路径，就绪后再添加。
    private var queued: [URL] = []
    private var subscription: AnyCancellable?

    init(store: PluginSecretStore, transport: TinyTransport, environment: [String: String],
         preferences: UserDefaults?, tempRoot: URL, pasteboard: TinyPasteboard,
         picker: @escaping (@escaping ([URL]) -> Void) -> Void,
         background: @escaping (@escaping () -> Void) -> Void,
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.transport = transport
        self.environment = environment
        self.preferences = preferences
        self.tempRoot = tempRoot
        self.pasteboard = pasteboard
        self.picker = picker
        self.background = background
        self.now = now
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> TinyPNGPlugin {
        TinyPNGPlugin(
            store: KeychainSecretStore(service: "local.claude-switcher.plugin.tinypng", account: "api-key",
                                       label: "Claude 切换器 · TinyPNG 插件"),
            transport: URLSessionTinyTransport(),
            environment: ProcessInfo.processInfo.environment,
            preferences: .standard,
            tempRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("claude-switcher.tinypng", isDirectory: true),
            pasteboard: SystemTinyPasteboard(),
            picker: TinyPNGPlugin.openPanel,
            background: { work in DispatchQueue.global(qos: .userInitiated).async { work() } })
    }

    /// 系统的文件选择面板：只返回用户亲手选中的图片或文件夹。
    static func openPanel(_ done: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "选择要压缩的图片或文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .webP, .folder]
        if panel.runModal() == .OK { done(panel.urls) }
    }

    // MARK: SwitcherPlugin

    /// 首页徽标：尚未结束的图片数。
    var badge: String? {
        let active = batches.reduce(0) { $0 + $1.images.filter { $0.isActive }.count }
        return active > 0 ? String(min(active, 99)) : nil
    }

    /// 首页粘贴一张图片的路径可直达插件；只看字面，不访问文件。
    func claims(query: String) -> Bool {
        TinyScanner.path(from: query).map { TinyScanner.isImage($0) } ?? false
    }

    func activate(query: String) {
        if access == .idle { restore() }
        guard let url = TinyScanner.path(from: query) else { return }
        if access == .ready { add([url]) } else { queued = [url] }
    }

    func submit(query: String) {
        guard let url = TinyScanner.path(from: query) else { return }
        add([url])
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(TinyPNGPluginView(plugin: self, query: query))
    }

    // MARK: API Key

    var environmentAvailable: Bool { TinyEnvironment.key(environment) != nil }
    var hasKey: Bool { client != nil }

    /// 首次进入插件时才读取保存的 Key，并清理上次运行遗留的压缩结果。不联网。
    private func restore() {
        try? FileManager.default.removeItem(at: tempRoot)
        let saved = Source(rawValue: preferences?.string(forKey: Self.sourceKey) ?? "") ?? .keychain
        let key = saved == .environment
            ? TinyEnvironment.key(environment)
            : store.load().flatMap { String(data: $0, encoding: .utf8) }
        guard let key = key, !key.isEmpty else {
            access = .needsKey
            if saved == .environment { setMessage("未读取到 TINIFY_API_KEY 环境变量，请重新填写", error: true) }
            return
        }
        client = TinyClient(key: key, transport: transport)
        source = saved
        access = .ready
    }

    func saveKey() {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            setMessage("请填写 TinyPNG API Key", error: true)
            return
        }
        verify(key, source: .keychain)
    }

    func useEnvironment() {
        guard let key = TinyEnvironment.key(environment) else { return }
        verify(key, source: .environment)
    }

    /// 已有 Key 时进入更换表单；进行中的压缩不受影响。
    func changeKey() {
        guard access == .ready else { return }
        access = .needsKey
        setMessage("")
    }

    func cancelKeyChange() {
        guard access == .needsKey, client != nil else { return }
        keyInput = ""
        access = .ready
        setMessage("")
    }

    /// 删除本机保存的 Key，并取消尚未结束的压缩。
    func removeKey() {
        keySerial += 1
        cancelActive()
        store.clear()
        preferences?.removeObject(forKey: Self.sourceKey)
        let usedEnvironment = source == .environment
        client = nil
        source = .keychain
        keyInput = ""
        used = nil
        queued = []
        access = .needsKey
        setMessage(usedEnvironment ? "已移除；环境变量仍由你自行管理" : "已删除本机保存的 API Key")
    }

    private func verify(_ key: String, source: Source) {
        guard access != .verifying else { return }
        keySerial += 1
        let serial = keySerial
        let candidate = TinyClient(key: key, transport: transport)
        access = .verifying
        setMessage("")
        candidate.validate { [weak self] result in
            guard let self = self, self.keySerial == serial else { return }
            switch result {
            case .failure(let failure):
                self.access = .needsKey
                self.setMessage(failure.message, error: true)
            case .success(let used):
                if source == .keychain, !self.store.save(Data(key.utf8)) {
                    self.access = .needsKey
                    self.setMessage("无法写入钥匙串，API Key 未保存", error: true)
                    return
                }
                self.preferences?.set(source.rawValue, forKey: Self.sourceKey)
                self.client = candidate
                self.source = source
                self.keyInput = ""
                if let used = used { self.used = used }
                self.access = .ready
                let waiting = self.queued
                self.queued = []
                if !waiting.isEmpty { self.add(waiting) }
                self.pump()
            }
        }
    }

    // MARK: 添加图片

    func add(_ urls: [URL]) {
        guard access == .ready, !urls.isEmpty, !scanning else { return }
        scanning = true
        setMessage("")
        background { [weak self] in
            let scan = TinyScanner.collect(urls)
            DispatchQueue.main.async { self?.finishScan(scan) }
        }
    }

    /// 添加在访达中复制的图片或文件夹。
    func paste() {
        let urls = pasteboard.fileURLs()
        guard !urls.isEmpty else {
            setMessage("剪贴板里没有文件，请先在访达中复制图片或文件夹", error: true)
            return
        }
        add(urls)
    }

    func choose() {
        picker { [weak self] urls in self?.add(urls) }
    }

    func confirmPending() {
        guard let scan = pending else { return }
        pending = nil
        commit(scan)
    }

    func discardPending() {
        pending = nil
    }

    private func finishScan(_ scan: TinyScan) {
        scanning = false
        guard access == .ready else { return }
        guard !scan.images.isEmpty else {
            setMessage("没有找到可压缩的图片（支持 png、jpg、jpeg、webp）", error: true)
            return
        }
        if scan.images.count > Self.confirmAbove { pending = scan } else { commit(scan) }
    }

    private func commit(_ scan: TinyScan) {
        batchSerial += 1
        let stamp = now()
        let directory = tempRoot.appendingPathComponent(
            "\(Int(stamp.timeIntervalSince1970))-\(batchSerial)", isDirectory: true)
        let images = scan.images.enumerated().map { index, candidate in
            TinyImage(id: index, name: candidate.name, source: candidate.url,
                      output: directory.appendingPathComponent(candidate.name), size: candidate.size)
        }
        batches.append(TinyBatch(id: batchSerial, date: stamp, directory: directory, images: images))
        selected = batchSerial
        var notes: [String] = []
        if !scan.duplicates.isEmpty { notes.append("已跳过 \(scan.duplicates.count) 个重名文件") }
        if scan.truncated { notes.append("单批最多 \(TinyScanner.maxImages) 张，其余已忽略") }
        setMessage(notes.joined(separator: "；"))
        pump()
    }

    // MARK: 压缩队列

    var current: TinyBatch? {
        batches.first { $0.id == selected } ?? batches.last
    }

    func label(for batch: TinyBatch) -> String {
        "\(TinyFormat.age(since: batch.date, now: now())) · \(batch.images.count) 张"
    }

    /// 搜索词按文件名筛选；搜索框里是路径时不筛选。
    func visible(in batch: TinyBatch, query: String) -> [TinyImage] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, TinyScanner.path(from: term) == nil else { return batch.images }
        return batch.images.filter { $0.name.localizedCaseInsensitiveContains(term) }
    }

    func image(_ ref: TinyRef) -> TinyImage? {
        batches.first { $0.id == ref.batch }?.images.first { $0.id == ref.image }
    }

    private func update(_ ref: TinyRef, _ change: (inout TinyImage) -> Void) {
        guard let batch = batches.firstIndex(where: { $0.id == ref.batch }),
              let image = batches[batch].images.firstIndex(where: { $0.id == ref.image }) else { return }
        change(&batches[batch].images[image])
    }

    private func nextWaiting() -> TinyRef? {
        for batch in batches {
            if let image = batch.images.first(where: { $0.stage == .waiting }) {
                return TinyRef(batch: batch.id, image: image.id)
            }
        }
        return nil
    }

    private func pump() {
        guard let client = client else { return }
        while running.count < Self.concurrency, let ref = nextWaiting() {
            start(ref, client: client)
        }
    }

    private func start(_ ref: TinyRef, client: TinyClient) {
        guard let image = image(ref) else { return }
        guard image.size <= Self.maxFileSize else {
            update(ref) { $0.stage = .failed("文件超过 64 MB，未上传") }
            return
        }
        let attempt = (attempts[ref] ?? 0) + 1
        attempts[ref] = attempt
        update(ref) {
            $0.stage = .uploading
            $0.compressedSize = nil
        }
        running[ref] = client.shrink(image.source) { [weak self] result in
            guard let self = self, self.attempts[ref] == attempt else { return }
            switch result {
            case .failure(let failure):
                self.fail(ref, failure)
            case .success(let shrunk):
                if let used = shrunk.used { self.used = used }
                self.update(ref) {
                    $0.stage = .downloading
                    $0.compressedSize = shrunk.size > 0 ? shrunk.size : nil
                }
                self.running[ref] = client.download(shrunk.output) { [weak self] result in
                    guard let self = self, self.attempts[ref] == attempt else { return }
                    switch result {
                    case .failure(let failure):
                        self.fail(ref, failure)
                    case .success(let download):
                        if let used = download.used { self.used = used }
                        self.keep(download.data, for: ref)
                    }
                }
            }
        }
    }

    private func keep(_ data: Data, for ref: TinyRef) {
        guard let image = image(ref) else { return }
        do {
            try FileManager.default.createDirectory(at: image.output.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: image.output, options: .atomic)
            update(ref) {
                $0.stage = .done
                $0.compressedSize = data.count
            }
        } catch {
            update(ref) { $0.stage = .failed("无法保存压缩结果：\(error.localizedDescription)") }
        }
        running[ref] = nil
        pump()
    }

    private func fail(_ ref: TinyRef, _ failure: TinyFailure) {
        update(ref) {
            $0.stage = .failed(failure.message)
            $0.compressedSize = nil
        }
        running[ref] = nil
        switch failure {
        case .unauthorized:
            // Key 不可用时，排队中的图片不必再逐张失败一次。
            haltWaiting(failure.message)
            if access == .ready { access = .needsKey }
            setMessage("API Key 无效或已失效，请重新填写后重试失败项", error: true)
        case .limited:
            haltWaiting(failure.message)
            setMessage(failure.message, error: true)
        default:
            break
        }
        pump()
    }

    private func haltWaiting(_ reason: String) {
        for batch in batches.indices {
            for image in batches[batch].images.indices where batches[batch].images[image].stage == .waiting {
                batches[batch].images[image].stage = .failed(reason)
            }
        }
    }

    private func cancelActive() {
        for cancel in running.values { cancel() }
        running = [:]
        for batch in batches.indices {
            for image in batches[batch].images.indices where batches[batch].images[image].isActive {
                let ref = TinyRef(batch: batches[batch].id, image: batches[batch].images[image].id)
                attempts[ref] = (attempts[ref] ?? 0) + 1
                batches[batch].images[image].stage = .canceled
                batches[batch].images[image].compressedSize = nil
            }
        }
    }

    func cancel(_ ref: TinyRef) {
        guard let image = image(ref), image.isActive else { return }
        attempts[ref] = (attempts[ref] ?? 0) + 1
        running.removeValue(forKey: ref)?()
        update(ref) {
            $0.stage = .canceled
            $0.compressedSize = nil
        }
        pump()
    }

    func retry(_ ref: TinyRef) {
        guard let image = image(ref) else { return }
        switch image.stage {
        case .failed, .canceled: break
        default: return
        }
        update(ref) {
            $0.stage = .waiting
            $0.compressedSize = nil
        }
        pump()
    }

    func retryFailed(in batch: Int) {
        guard let index = batches.firstIndex(where: { $0.id == batch }) else { return }
        for image in batches[index].images.indices {
            if case .failed = batches[index].images[image].stage {
                batches[index].images[image].stage = .waiting
                batches[index].images[image].compressedSize = nil
            }
        }
        pump()
    }

    /// 清空记录：取消进行中的压缩并删除临时目录里的压缩结果。原图不受影响。
    func clear() {
        for cancel in running.values { cancel() }
        running = [:]
        attempts = [:]
        batches = []
        selected = nil
        pending = nil
        confirming = nil
        try? FileManager.default.removeItem(at: tempRoot)
        setMessage("")
    }

    // MARK: 复制与覆盖

    func copy(_ ref: TinyRef) {
        guard let image = image(ref), image.isDone else { return }
        if pasteboard.write([image.output]) {
            setMessage("已复制 \(image.name)")
        } else {
            setMessage("复制失败", error: true)
        }
    }

    func copyAll(in batch: Int) {
        let outputs = (batches.first { $0.id == batch }?.images ?? []).filter { $0.isDone }.map { $0.output }
        guard !outputs.isEmpty else { return }
        if pasteboard.write(outputs) {
            setMessage("已复制 \(outputs.count) 张压缩后的图片")
        } else {
            setMessage("复制失败", error: true)
        }
    }

    /// 覆盖原图不可还原，必须先请求、再确认。
    func requestReplace(_ target: ReplaceTarget) {
        guard !replaceable(target).isEmpty else { return }
        confirming = target
    }

    func cancelReplace() {
        confirming = nil
    }

    /// 当前待确认的覆盖涉及多少张图片。
    var confirmCount: Int {
        confirming.map { replaceable($0).count } ?? 0
    }

    func confirmReplace() {
        guard let target = confirming else { return }
        confirming = nil
        var replaced = 0
        var firstError = ""
        for ref in replaceable(target) {
            guard let image = image(ref) else { continue }
            do {
                let data = try Data(contentsOf: image.output)
                guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try data.write(to: image.source, options: .atomic)
                update(ref) { $0.replaced = true }
                replaced += 1
            } catch {
                if firstError.isEmpty { firstError = "\(image.name)：\(error.localizedDescription)" }
            }
        }
        if firstError.isEmpty {
            setMessage("已覆盖 \(replaced) 张原图")
        } else {
            setMessage("已覆盖 \(replaced) 张，其余失败：\(firstError)", error: true)
        }
    }

    private func replaceable(_ target: ReplaceTarget) -> [TinyRef] {
        switch target {
        case .image(let ref):
            return image(ref)?.isDone == true ? [ref] : []
        case .batch(let id):
            return (batches.first { $0.id == id }?.images ?? [])
                .filter { $0.isDone && !$0.replaced }
                .map { TinyRef(batch: id, image: $0.id) }
        }
    }

    private func setMessage(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error && !text.isEmpty
    }
}

// MARK: 界面

struct TinyPNGPluginView: View {
    @ObservedObject var plugin: TinyPNGPlugin
    @Binding var query: String
    @State private var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch plugin.access {
            case .idle:
                HStack(spacing: 10) {
                    ProgressView().scaleEffect(0.7).frame(width: 18, height: 18)
                    Text("正在准备…").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 40)
            case .needsKey, .verifying:
                keyForm
            case .ready:
                board
            }
        }
        .foregroundColor(ClaudeTheme.ink)
    }

    // MARK: API Key 表单

    private var keyForm: some View {
        let verifying = plugin.access == .verifying
        return VStack(alignment: .leading, spacing: 16) {
            PluginIntro(title: "连接 TinyPNG",
                        subtitle: "通过 Tinify 官方 API 压缩图片，需要 API Key（免费额度每月 500 张）。Key 只保存在本机钥匙串，不写入文件或日志。")
            HStack(spacing: 12) {
                Text("API Key").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                    .frame(width: 70, alignment: .leading)
                SecureField("粘贴 API Key", text: $plugin.keyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit { plugin.saveKey() }
            }
            .disabled(verifying)
            .padding(16).background(ClaudeTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
            HStack(spacing: 12) {
                if let link = URL(string: "https://tinypng.com/developers") {
                    Link("获取 API Key ↗", destination: link)
                        .font(.system(size: 12)).foregroundColor(ClaudeTheme.accentDeep)
                }
                Spacer()
                if verifying { ProgressView().scaleEffect(0.65).frame(width: 18, height: 18) }
                if plugin.hasKey {
                    Button("取消") { plugin.cancelKeyChange() }.disabled(verifying)
                }
                if plugin.environmentAvailable {
                    Button("使用环境变量") { plugin.useEnvironment() }
                        .disabled(verifying)
                        .help("读取 TINIFY_API_KEY 环境变量，不写入钥匙串")
                }
                Button("保存") { plugin.saveKey() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                    .disabled(verifying)
            }
        }
    }

    // MARK: 压缩列表

    private var board: some View {
        VStack(alignment: .leading, spacing: 14) {
            toolbar
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
            if let scan = plugin.pending {
                prompt("本批共 \(scan.images.count) 张图片，将消耗 \(scan.images.count) 次压缩额度，是否继续？",
                       cancel: "放弃", confirm: "继续", destructive: false,
                       onCancel: { plugin.discardPending() }, onConfirm: { plugin.confirmPending() })
            }
            if let batch = plugin.current {
                if plugin.batches.count > 1 { tabs }
                summary(batch)
                if plugin.confirming != nil {
                    prompt("确定用压缩结果覆盖 \(plugin.confirmCount) 张原图？此操作不可还原。",
                           cancel: "取消", confirm: "确认覆盖", destructive: true,
                           onCancel: { plugin.cancelReplace() }, onConfirm: { plugin.confirmReplace() })
                }
                list(batch)
            } else {
                dropZone
            }
            footer
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(ClaudeTheme.accent, style: StrokeStyle(lineWidth: 2, dash: [7]))
                .padding(-10)
                .opacity(dropTargeted && plugin.current != nil ? 1 : 0)
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in drop(providers) }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button("选择图片或文件夹…") { plugin.choose() }
            Button("粘贴") { plugin.paste() }
                .help("添加在访达中复制的图片或文件夹")
            if plugin.scanning { ProgressView().scaleEffect(0.55).frame(width: 14, height: 14) }
            Spacer()
            if let used = plugin.used {
                Text("本月已压缩 \(used) 次").font(.system(size: 10)).monospacedDigit().foregroundColor(ClaudeTheme.muted)
            }
            if !plugin.batches.isEmpty {
                Button("清空记录") { plugin.clear() }
                    .help("取消进行中的压缩并删除临时目录里的压缩结果，原图不受影响")
            }
        }
        .controlSize(.small)
        .disabled(plugin.scanning)
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(plugin.batches) { batch in
                    let isSelected = plugin.current?.id == batch.id
                    Button { plugin.selected = batch.id } label: {
                        Text(plugin.label(for: batch))
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? ClaudeTheme.accentDeep : ClaudeTheme.ink)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(isSelected ? ClaudeTheme.accentTint : ClaudeTheme.iconWell)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func summary(_ batch: TinyBatch) -> some View {
        let totals = batch.totals
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                stat("完成", TinyFormat.percent(totals.progress))
                stat("成功", "\(totals.success)")
                stat("失败", "\(totals.failed)", color: totals.failed > 0 ? ClaudeTheme.error : ClaudeTheme.ink)
                Spacer(minLength: 6)
                stat("共减少", TinyFormat.bytes(totals.reduced))
                Text(TinyFormat.percent(totals.ratio))
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundColor(ClaudeTheme.success).fixedSize()
                if totals.failed > 0 {
                    Button("重试失败项") { plugin.retryFailed(in: batch.id) }
                }
                Button("覆盖原图") { plugin.requestReplace(.batch(batch.id)) }
                    .disabled(!totals.complete)
                Button("复制所有") { plugin.copyAll(in: batch.id) }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                    .disabled(!totals.complete)
            }
            .controlSize(.small)
            .padding(.horizontal, 14).padding(.vertical, 11)
            bar(totals.progress, height: 3)
        }
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
    }

    private func stat(_ label: String, _ value: String, color: Color = ClaudeTheme.ink) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundColor(ClaudeTheme.muted)
            Text(value).fontWeight(.medium).monospacedDigit().foregroundColor(color)
        }
        .font(.system(size: 12)).lineLimit(1).fixedSize()
    }

    private func bar(_ fraction: Double, height: CGFloat) -> some View {
        GeometryReader { proxy in
            Rectangle().fill(ClaudeTheme.accent)
                .frame(width: proxy.size.width * CGFloat(min(max(fraction, 0), 1)))
        }
        .frame(height: height)
        .background(ClaudeTheme.divider)
        .animation(.easeOut(duration: 0.3), value: fraction)
        .accessibilityHidden(true)
    }

    private func prompt(_ text: String, cancel: String, confirm: String, destructive: Bool,
                        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: destructive ? "exclamationmark.triangle" : "questionmark.circle")
                .foregroundColor(destructive ? ClaudeTheme.error : ClaudeTheme.muted)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(cancel, action: onCancel)
            Button(confirm, action: onConfirm)
                .buttonStyle(.borderedProminent).tint(destructive ? ClaudeTheme.error : ClaudeTheme.accent)
        }
        .controlSize(.small)
        .padding(12).background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(destructive ? ClaudeTheme.error.opacity(0.5) : ClaudeTheme.cardBorder))
    }

    private func list(_ batch: TinyBatch) -> some View {
        let rows = plugin.visible(in: batch, query: query)
        return Group {
            if rows.isEmpty {
                Text("没有匹配的文件").font(.callout).foregroundColor(ClaudeTheme.muted)
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { image in
                        row(image, ref: TinyRef(batch: batch.id, image: image.id))
                        if image.id != rows.last?.id { Divider().overlay(ClaudeTheme.divider) }
                    }
                }
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
            }
        }
    }

    private func row(_ image: TinyImage, ref: TinyRef) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TinyThumbnail(url: image.source)
                Text(image.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .help(image.source.path)
                Spacer(minLength: 8)
                outcome(image, ref: ref)
                iconButton("xmark.circle", "取消", enabled: image.isActive) { plugin.cancel(ref) }
                iconButton("doc.on.doc", "复制压缩后的图片", enabled: image.isDone) { plugin.copy(ref) }
                iconButton(image.replaced ? "checkmark.circle" : "arrow.triangle.2.circlepath",
                           image.replaced ? "已覆盖原图，可再次覆盖" : "覆盖原图", enabled: image.isDone) {
                    plugin.requestReplace(.image(ref))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            if image.isActive { bar(image.progress, height: 2) }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func outcome(_ image: TinyImage, ref: TinyRef) -> some View {
        switch image.stage {
        case .failed(let reason):
            Text(reason).font(.system(size: 11)).foregroundColor(ClaudeTheme.error).lineLimit(1).help(reason)
            iconButton("arrow.clockwise", "重试", enabled: true) { plugin.retry(ref) }
        case .canceled:
            Text("已取消").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            iconButton("arrow.clockwise", "重试", enabled: true) { plugin.retry(ref) }
        default:
            Group {
                Text(TinyFormat.bytes(image.size)).frame(width: 78, alignment: .trailing)
                Text(image.compressedSize.map { TinyFormat.bytes($0) } ?? stageLabel(image.stage))
                    .frame(width: 78, alignment: .trailing)
                Text(image.saved.map { "-" + TinyFormat.percent($0) } ?? "-")
                    .foregroundColor(image.saved == nil ? ClaudeTheme.muted : ClaudeTheme.success)
                    .frame(width: 64, alignment: .trailing)
            }
            .font(.system(size: 11)).monospacedDigit().lineLimit(1)
        }
    }

    private func stageLabel(_ stage: TinyImage.Stage) -> String {
        switch stage {
        case .waiting: return "等待中"
        case .uploading: return "上传中"
        default: return "-"
        }
    }

    private func iconButton(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundColor(ClaudeTheme.ink)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled).opacity(enabled ? 1 : 0.28)
        .help(label).accessibilityLabel(label)
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.and.arrow.down").font(.system(size: 34, weight: .light))
            Text(dropTargeted ? "松手开始压缩" : "将图片或文件夹拖放到此处").font(.system(size: 14))
            Text("支持 png、jpg、jpeg、webp；也可以在搜索框粘贴路径后回车").font(.system(size: 11))
        }
        .foregroundColor(dropTargeted ? ClaudeTheme.accentDeep : ClaudeTheme.muted)
        .frame(maxWidth: .infinity).frame(height: 236)
        .background(dropTargeted ? ClaudeTheme.accentTint : ClaudeTheme.card.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(dropTargeted ? ClaudeTheme.accent : ClaudeTheme.cardBorder,
                        style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: [6]))
        )
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "link").font(.system(size: 10))
            Text(TinyClient.host + (plugin.source == .environment ? " · 环境变量" : " · 钥匙串"))
                .font(.system(size: 10)).lineLimit(1)
            Spacer()
            Button("更换 Key") { plugin.changeKey() }
                .buttonStyle(.plain).font(.system(size: 10))
            Button("删除 Key") { plugin.removeKey() }
                .buttonStyle(.plain).font(.system(size: 10))
                .help("删除本机保存的 API Key，并取消尚未结束的压缩")
        }
        .foregroundColor(ClaudeTheme.muted)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let accepted = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !accepted.isEmpty else { return false }
        let collector = TinyDropCollector()
        let group = DispatchGroup()
        for provider in accepted {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url = url { collector.append(url) }
                group.leave()
            }
        }
        let plugin = self.plugin
        group.notify(queue: .main) { plugin.add(collector.urls) }
        return true
    }
}

/// 拖入的文件由系统在后台线程逐个交付，这里加锁汇总。
private final class TinyDropCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        collected.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}

/// 原图缩略图：后台用 ImageIO 生成小图，不把整张图片读进界面。
private struct TinyThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image = image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "photo").font(.system(size: 15)).foregroundColor(ClaudeTheme.muted)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
        .onAppear { load() }
    }

    private func load() {
        guard image == nil else { return }
        let url = self.url
        DispatchQueue.global(qos: .utility).async {
            let thumbnail = TinyThumbnail.make(url)
            DispatchQueue.main.async { image = thumbnail }
        }
    }

    private static func make(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
    }
}
