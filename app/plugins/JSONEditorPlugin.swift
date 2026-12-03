import SwiftUI
import AppKit
import Combine

// MARK: - JSON 编辑器插件
//
// 编辑、校验、格式化与压缩 JSON，按路径过滤，并把用过的内容留在侧边栏的历史里。
// 全部在本机完成：不联网，不执行任何脚本。交互参考 uTools 的「JSON 编辑器」，未使用其代码。
//
// 历史：离开插件、收起面板或退出 App 时，把当前内容记入历史。文件保存在
// ~/Library/Application Support/claude-switcher/plugins/json/history.json（目录与文件仅本人可读写）。
// 进入插件之前不读取这个文件；历史不写入客户端日志与诊断包。
//
// 未提供：JS 表达式过滤（只支持路径）、XML／YAML 转换、语法高亮、折叠、树形视图、读写文件。

// MARK: 语法

struct JSONMember: Equatable {
    /// 键的原始字面量，含双引号与转义。
    let key: String
    let value: JSONValue
}

/// 保留原始写法的 JSON 值：键的顺序、数字与字符串的字面量都不改变，格式化只调整空白。
enum JSONValue: Equatable {
    case object([JSONMember])
    case array([JSONValue])
    /// 原始字面量，含双引号与转义。
    case string(String)
    /// 原始字面量。
    case number(String)
    /// true、false 或 null。
    case literal(String)
}

struct JSONSyntaxError: Error, Equatable {
    /// 出错位置的 UTF-8 字节偏移。
    let offset: Int
    let reason: String

    /// 出错位置的行号与列号（从 1 起，列按字符计），以及对应的 UTF-16 偏移。
    func position(in text: String) -> (line: Int, column: Int, utf16: Int) {
        let bytes = Array(text.utf8)
        let end = min(max(offset, 0), bytes.count)
        var line = 1
        var lineStart = 0
        for index in 0..<end where bytes[index] == 0x0A {
            line += 1
            lineStart = index + 1
        }
        let column = String(decoding: bytes[lineStart..<end], as: UTF8.self).count + 1
        return (line, column, String(decoding: bytes[..<end], as: UTF8.self).utf16.count)
    }
}

/// 严格按 RFC 8259 解析：不接受注释、单引号与结尾逗号，并指出第一处错误的位置。
struct JSONParser {
    static let maxDepth = 512

    private let bytes: [UInt8]
    private var index = 0

    private init(_ text: String) {
        bytes = Array(text.utf8)
        // 跳过文件开头的 BOM。
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
    }

    static func parse(_ text: String) -> Result<JSONValue, JSONSyntaxError> {
        var parser = JSONParser(text)
        do {
            parser.skipWhitespace()
            guard parser.index < parser.bytes.count else { throw parser.fail("内容为空") }
            let value = try parser.value(depth: 0)
            parser.skipWhitespace()
            guard parser.index == parser.bytes.count else { throw parser.fail("JSON 已经结束，后面还有多余内容") }
            return .success(value)
        } catch let error as JSONSyntaxError {
            return .failure(error)
        } catch {
            return .failure(JSONSyntaxError(offset: 0, reason: "无法解析"))
        }
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    private func fail(_ reason: String) -> JSONSyntaxError {
        JSONSyntaxError(offset: index, reason: reason)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private mutating func value(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxDepth else { throw fail("嵌套超过 \(Self.maxDepth) 层") }
        guard let byte = current else { throw fail("内容不完整：这里缺少一个值") }
        switch byte {
        case UInt8(ascii: "{"): return try object(depth: depth)
        case UInt8(ascii: "["): return try array(depth: depth)
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number(try number())
        case UInt8(ascii: "t"): return try literal("true")
        case UInt8(ascii: "f"): return try literal("false")
        case UInt8(ascii: "n"): return try literal("null")
        case UInt8(ascii: "'"): throw fail("字符串必须用双引号，不能用单引号")
        case UInt8(ascii: "/"): throw fail("JSON 不支持注释")
        case UInt8(ascii: "}"), UInt8(ascii: "]"), UInt8(ascii: ","), UInt8(ascii: ":"): throw fail("这里缺少一个值")
        default: throw fail("这里应该是一个值：对象、数组、字符串、数字、true、false 或 null")
        }
    }

    private mutating func object(depth: Int) throws -> JSONValue {
        index += 1
        var members: [JSONMember] = []
        skipWhitespace()
        if current == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard let byte = current else { throw fail("内容不完整：对象缺少结尾的 }") }
            guard byte == UInt8(ascii: "\"") else {
                if byte == UInt8(ascii: "}") { throw fail("多了一个逗号：JSON 不允许结尾逗号") }
                if byte == UInt8(ascii: "'") { throw fail("键名必须用双引号，不能用单引号") }
                if byte == UInt8(ascii: "/") { throw fail("JSON 不支持注释") }
                throw fail("这里应该是用双引号包裹的键名")
            }
            let key = try string()
            skipWhitespace()
            guard let colon = current else { throw fail("内容不完整：键名后面缺少冒号") }
            guard colon == UInt8(ascii: ":") else { throw fail("键名后面应该是冒号") }
            index += 1
            skipWhitespace()
            members.append(JSONMember(key: key, value: try value(depth: depth + 1)))
            skipWhitespace()
            guard let next = current else { throw fail("内容不完整：对象缺少结尾的 }") }
            switch next {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "}"):
                index += 1
                return .object(members)
            case UInt8(ascii: "/"): throw fail("JSON 不支持注释")
            default: throw fail("这里应该是逗号或 }")
            }
        }
    }

    private mutating func array(depth: Int) throws -> JSONValue {
        index += 1
        var items: [JSONValue] = []
        skipWhitespace()
        if current == UInt8(ascii: "]") {
            index += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            guard let byte = current else { throw fail("内容不完整：数组缺少结尾的 ]") }
            if byte == UInt8(ascii: "]") { throw fail("多了一个逗号：JSON 不允许结尾逗号") }
            items.append(try value(depth: depth + 1))
            skipWhitespace()
            guard let next = current else { throw fail("内容不完整：数组缺少结尾的 ]") }
            switch next {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "]"):
                index += 1
                return .array(items)
            case UInt8(ascii: "/"): throw fail("JSON 不支持注释")
            default: throw fail("这里应该是逗号或 ]")
            }
        }
    }

    /// 返回字符串的原始字面量（含双引号），不展开转义。
    private mutating func string() throws -> String {
        let start = index
        index += 1
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index += 1
                return String(decoding: bytes[start..<index], as: UTF8.self)
            }
            if byte == UInt8(ascii: "\\") {
                guard index + 1 < bytes.count else { break }
                switch bytes[index + 1] {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"),
                     UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 2
                case UInt8(ascii: "u"):
                    let end = index + 6
                    guard end <= bytes.count, bytes[(index + 2)..<end].allSatisfy(Self.isHex) else {
                        throw fail("\\u 后面应该是 4 位十六进制数")
                    }
                    index = end
                default:
                    throw fail("无效的转义：反斜杠后面只能是 \" \\ / b f n r t 或 u")
                }
                continue
            }
            if byte < 0x20 {
                throw fail(byte == 0x0A || byte == 0x0D
                    ? "字符串没有结束：字符串里不能直接换行，请写成 \\n"
                    : "字符串里有未转义的控制字符")
            }
            index += 1
        }
        index = start
        throw fail("字符串没有结束：缺少结尾的双引号")
    }

    /// 返回数字的原始字面量。
    private mutating func number() throws -> String {
        let start = index
        if current == UInt8(ascii: "-") { index += 1 }
        guard let first = current, Self.isDigit(first) else { throw fail("负号后面应该是数字") }
        if first == UInt8(ascii: "0") {
            index += 1
            if let next = current, Self.isDigit(next) { throw fail("数字不能以多余的 0 开头") }
        } else {
            skipDigits()
        }
        if current == UInt8(ascii: ".") {
            index += 1
            guard let next = current, Self.isDigit(next) else { throw fail("小数点后面应该是数字") }
            skipDigits()
        }
        if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
            index += 1
            if current == UInt8(ascii: "+") || current == UInt8(ascii: "-") { index += 1 }
            guard let next = current, Self.isDigit(next) else { throw fail("指数部分应该是数字") }
            skipDigits()
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipDigits() {
        while let byte = current, Self.isDigit(byte) { index += 1 }
    }

    private mutating func literal(_ word: String) throws -> JSONValue {
        let expected = Array(word.utf8)
        guard index + expected.count <= bytes.count,
              bytes[index..<(index + expected.count)].elementsEqual(expected) else {
            throw fail("这里应该是 \(word)")
        }
        index += expected.count
        return .literal(word)
    }
}

enum JSONWriter {
    /// 去掉全部多余空白。
    static func compact(_ value: JSONValue) -> String {
        var output = ""
        write(value, into: &output, indent: nil, level: 0)
        return output
    }

    /// 每层缩进两个空格。
    static func pretty(_ value: JSONValue) -> String {
        var output = ""
        write(value, into: &output, indent: "  ", level: 0)
        return output
    }

    private static func write(_ value: JSONValue, into output: inout String, indent: String?, level: Int) {
        switch value {
        case .string(let raw), .number(let raw), .literal(let raw):
            output += raw
        case .array(let items):
            guard !items.isEmpty else {
                output += "[]"
                return
            }
            output += "["
            for (position, item) in items.enumerated() {
                if position > 0 { output += "," }
                newline(&output, indent, level + 1)
                write(item, into: &output, indent: indent, level: level + 1)
            }
            newline(&output, indent, level)
            output += "]"
        case .object(let members):
            guard !members.isEmpty else {
                output += "{}"
                return
            }
            output += "{"
            for (position, member) in members.enumerated() {
                if position > 0 { output += "," }
                newline(&output, indent, level + 1)
                output += member.key
                output += indent == nil ? ":" : ": "
                write(member.value, into: &output, indent: indent, level: level + 1)
            }
            newline(&output, indent, level)
            output += "}"
        }
    }

    private static func newline(_ output: inout String, _ indent: String?, _ level: Int) {
        guard let indent = indent else { return }
        output += "\n"
        for _ in 0..<level { output += indent }
    }
}

enum JSONText {
    /// 把任意文字写成 JSON 字符串字面量。
    static func encode(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{08}": output += "\\b"
            case "\u{0C}": output += "\\f"
            default:
                if scalar.value < 0x20 {
                    output += String(format: "\\u%04x", scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        return output + "\""
    }

    /// 把字符串字面量还原成文字；字面量无效时返回 nil。
    static func decode(_ literal: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: [.fragmentsAllowed])) as? String
    }

    /// 键的字面量是否表示 name。没有转义时直接比较，避免逐个解码。
    static func key(_ literal: String, matches name: String) -> Bool {
        if literal.utf8.contains(UInt8(ascii: "\\")) { return decode(literal) == name }
        return literal.utf8.count == name.utf8.count + 2 && literal.dropFirst().dropLast() == name
    }
}

enum JSONSummary {
    /// 状态栏里对内容的一句话描述。
    static func describe(_ value: JSONValue) -> String {
        switch value {
        case .object(let members): return "对象 · \(members.count) 个键"
        case .array(let items): return "数组 · \(items.count) 项"
        case .string: return "字符串"
        case .number: return "数字"
        case .literal(let word): return word == "null" ? "null" : "布尔值"
        }
    }

    /// 历史列表里的摘要：有效 JSON 取压缩后的开头，其余取去掉多余空白的开头。
    static func title(_ text: String) -> String {
        if case .success(let value) = JSONParser.parse(text) {
            return String(JSONWriter.compact(value).prefix(80))
        }
        let words = text.prefix(400).split(whereSeparator: { $0.isWhitespace })
        return String(words.joined(separator: " ").prefix(80))
    }

    static func size(_ text: String) -> String {
        let bytes = text.utf8.count
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }
}

// MARK: 路径过滤

enum JSONPath {
    enum Step: Equatable {
        case key(String)
        case index(Int)
        /// 数组的每一项，或对象的每一个值。
        case wildcard
    }

    /// 解析路径：.key、["key"]、[0]、[-1]、[*]，开头的 this 或 $ 可省略。写法无效时返回 nil。
    static func parse(_ text: String) -> [Step]? {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        for prefix in ["this", "$"] where rest.hasPrefix(prefix) {
            let after = rest.dropFirst(prefix.count)
            if after.isEmpty || after.first == "." || after.first == "[" {
                rest = after
                break
            }
        }
        var steps: [Step] = []
        var first = true
        while let head = rest.first {
            if head == "." {
                rest = rest.dropFirst()
                guard let name = takeName(&rest) else { return nil }
                steps.append(name == "*" ? .wildcard : .key(name))
            } else if head == "[" {
                rest = rest.dropFirst()
                if let quote = rest.first, quote == "\"" || quote == "'" {
                    rest = rest.dropFirst()
                    guard let end = rest.firstIndex(of: quote) else { return nil }
                    let name = String(rest[..<end])
                    rest = rest[rest.index(after: end)...]
                    guard rest.first == "]" else { return nil }
                    rest = rest.dropFirst()
                    steps.append(.key(name))
                } else {
                    guard let end = rest.firstIndex(of: "]") else { return nil }
                    let inner = rest[..<end].trimmingCharacters(in: .whitespaces)
                    rest = rest[rest.index(after: end)...]
                    if inner == "*" {
                        steps.append(.wildcard)
                    } else if let number = Int(inner) {
                        steps.append(.index(number))
                    } else {
                        return nil
                    }
                }
            } else if first {
                guard let name = takeName(&rest) else { return nil }
                steps.append(name == "*" ? .wildcard : .key(name))
            } else {
                return nil
            }
            first = false
        }
        return steps
    }

    private static func takeName(_ rest: inout Substring) -> String? {
        let end = rest.firstIndex { $0 == "." || $0 == "[" } ?? rest.endIndex
        let name = String(rest[..<end])
        rest = rest[end...]
        return name.isEmpty || name.contains(where: { $0.isWhitespace }) ? nil : name
    }

    /// 沿路径取值；没有匹配时返回 nil。通配之后缺少对应内容的项会被略过。
    static func apply(_ steps: ArraySlice<Step>, to value: JSONValue) -> JSONValue? {
        guard let step = steps.first else { return value }
        let rest = steps.dropFirst()
        switch (step, value) {
        case (.key(let name), .object(let members)):
            // 键重复时与多数解析器一致，取最后一个。
            guard let member = members.last(where: { JSONText.key($0.key, matches: name) }) else { return nil }
            return apply(rest, to: member.value)
        case (.index(let number), .array(let items)):
            let position = number < 0 ? items.count + number : number
            guard items.indices.contains(position) else { return nil }
            return apply(rest, to: items[position])
        case (.wildcard, .array(let items)):
            return .array(items.compactMap { apply(rest, to: $0) })
        case (.wildcard, .object(let members)):
            return .array(members.compactMap { apply(rest, to: $0.value) })
        default:
            return nil
        }
    }
}

// MARK: 转换

enum JSONConvert {
    /// 递归地按键名排序；键名相同的保持原有先后。
    static func sorted(_ value: JSONValue) -> JSONValue {
        switch value {
        case .array(let items):
            return .array(items.map(sorted))
        case .object(let members):
            let keyed = members.enumerated().map { (offset: $0.offset, name: JSONText.decode($0.element.key) ?? $0.element.key,
                                                    member: JSONMember(key: $0.element.key, value: sorted($0.element.value))) }
            return .object(keyed.sorted { $0.name == $1.name ? $0.offset < $1.offset : $0.name < $1.name }.map { $0.member })
        default:
            return value
        }
    }

    /// 把 URL 查询串（a=1&b=2），或带查询串的链接，转成 JSON 对象；不是这种形式时返回 nil。
    /// 值一律保留为字符串；同名参数合并为数组。只看字面，不访问网络。
    static func fromQuery(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = trimmed.first, !"{[\"".contains(head), trimmed.utf8.count <= 64 * 1024,
              !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        var query = Substring(trimmed)
        if let mark = query.firstIndex(of: "?") {
            query = query[query.index(after: mark)...]
        } else if query.contains("://") {
            return nil
        }
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        guard query.contains("=") else { return nil }
        var order: [String] = []
        var values: [String: [String]] = [:]
        for part in query.split(separator: "&") {
            let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = unescape(pieces[0]), !key.isEmpty else { return nil }
            let value = pieces.count > 1 ? (unescape(pieces[1]) ?? String(pieces[1])) : ""
            if values[key] == nil { order.append(key) }
            values[key, default: []].append(value)
        }
        guard !order.isEmpty else { return nil }
        return JSONWriter.pretty(.object(order.map { key in
            let list = (values[key] ?? []).map { JSONValue.string(JSONText.encode($0)) }
            return JSONMember(key: JSONText.encode(key), value: list.count == 1 ? list[0] : .array(list))
        }))
    }

    private static func unescape(_ piece: Substring) -> String? {
        piece.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

// MARK: 历史

struct JSONRecord: Codable, Equatable, Identifiable {
    let id: String
    /// 侧边栏里显示的摘要。
    var title: String
    var text: String
    /// 最后一次记录的时间（1970 年起的秒数）。
    var updated: Double
}

protocol JSONHistoryStore {
    func load() -> [JSONRecord]
    /// 整体保存；返回是否写入成功。
    func save(_ records: [JSONRecord]) -> Bool
}

/// 保存在本机的一个文件，目录与文件仅本人可读写。
struct FileJSONHistoryStore: JSONHistoryStore {
    private struct File: Codable {
        let version: Int
        let records: [JSONRecord]
    }

    /// 超过该大小的文件视为异常，不读取。
    static let maxFileBytes = 32 * 1024 * 1024

    let url: URL

    static func standard() -> FileJSONHistoryStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return FileJSONHistoryStore(url: base.appendingPathComponent("claude-switcher/plugins/json/history.json"))
    }

    func load() -> [JSONRecord] {
        // attributesOfItem 不跟随末端的符号链接：历史文件被换成链接时不读取。
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? 0) <= Self.maxFileBytes,
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 else { return [] }
        return file.records
    }

    func save(_ records: [JSONRecord]) -> Bool {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard (try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])) != nil,
              let data = try? JSONEncoder().encode(File(version: 1, records: records)) else { return false }
        // 历史里可能有敏感内容：先以仅本人可读写的权限写临时文件，再原子替换。
        let temp = directory.appendingPathComponent(".history-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        guard rename(temp.path, url.path) == 0 else {
            try? manager.removeItem(at: temp)
            return false
        }
        return true
    }
}

// MARK: 模型

enum JSONStatus: Equatable {
    case empty
    /// 有效，附一句话描述。
    case valid(String)
    case invalid(line: Int, column: Int, reason: String)
    /// 内容过大，未边输入边校验。
    case unchecked
}

enum JSONFilter: Equatable {
    case off
    case result(String)
    case invalidJSON
    case invalidPath
    case noMatch
}

/// 请求界面把光标移到某处；serial 变化即生效。
struct JSONFocus: Equatable {
    let serial: Int
    /// UTF-16 偏移。
    let offset: Int
}

final class JSONEditorPlugin: ObservableObject, SwitcherPlugin {
    static let maxRecords = 50
    static let maxRecordBytes = 1024 * 1024
    static let maxTotalBytes = 8 * 1024 * 1024
    /// 超过该大小不再边输入边校验；点「格式化」等按钮时仍会完整解析。
    static let liveCheckBytes = 2 * 1024 * 1024

    let id = "json"
    let title = "JSON 编辑器"
    let summary = "格式化、校验、压缩与路径过滤，历史保存在本机"
    let icon = "curlybraces"
    let keywords = "json 格式化 校验 压缩 转义 编辑器 formatter format"
    let searchPlaceholder = "按路径过滤，例如 .data.items[0].name"
    var onChange: (() -> Void)?

    @Published private(set) var text = ""
    /// 每次换文档（新建、打开历史）时自增，界面据此整体替换内容并清空撤销记录。
    @Published private(set) var document = 0
    @Published private(set) var status: JSONStatus = .empty
    /// 最近记录的在前。
    @Published private(set) var history: [JSONRecord] = []
    /// 当前内容对应的历史记录；尚未记录时为 nil。
    @Published private(set) var currentID: String?
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published private(set) var confirmingClear = false
    @Published private(set) var focus: JSONFocus?

    private let store: JSONHistoryStore
    private let copier: (String) -> Bool
    private let now: () -> Date
    private let makeID: () -> String
    private var subscription: AnyCancellable?
    private var active = false
    private var loaded = false
    /// 已经在历史里、或已被用户从历史删除的内容；与它相同时不再记录。
    private var recorded = ""
    /// 内容每变一次自增，用于缓存解析与过滤结果。
    private var revision = 0
    private var parsedCache: Result<JSONValue, JSONSyntaxError>?
    private var filterCache: (revision: Int, query: String, result: JSONFilter)?

    init(store: JSONHistoryStore, copier: @escaping (String) -> Bool,
         now: @escaping () -> Date, makeID: @escaping () -> String) {
        self.store = store
        self.copier = copier
        self.now = now
        self.makeID = makeID
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> JSONEditorPlugin {
        JSONEditorPlugin(store: FileJSONHistoryStore.standard(), copier: { text in
            let board = NSPasteboard.general
            board.clearContents()
            return board.setString(text, forType: .string)
        }, now: Date.init, makeID: { UUID().uuidString })
    }

    // MARK: SwitcherPlugin

    func activate(query: String) {
        if !loaded {
            loaded = true
            history = Self.limited(store.load())
        }
        active = true
    }

    /// 回车：复制当前的过滤结果。
    func submit(query: String) {
        if case .result(let output) = filter(query) { copy(output, filtered: true) }
    }

    func deactivate() {
        record()
        active = false
        confirmingClear = false
    }

    /// 面板收起或 App 退出时把当前内容记入历史。
    func flush() {
        if active { record() }
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(JSONEditorPluginView(plugin: self, query: query))
    }

    // MARK: 编辑

    private var isBlank: Bool { !text.contains { !$0.isWhitespace } }

    /// 用户在编辑器里的输入。
    func edit(_ newText: String) {
        guard active, newText != text else { return }
        replace(newText)
        if !message.isEmpty { setMessage("") }
    }

    /// 往空编辑器里粘贴时调用：粘贴的是 URL 参数时转成 JSON 并返回 true；其余返回 false，按原样粘贴。
    func paste(_ pasted: String) -> Bool {
        guard active, isBlank, let converted = JSONConvert.fromQuery(pasted) else { return false }
        replace(converted)
        setMessage("已把 URL 参数转换为 JSON")
        return true
    }

    func format() {
        rewrite("已格式化") { JSONWriter.pretty($0) }
    }

    func minify() {
        rewrite("已压缩为一行") { JSONWriter.compact($0) }
    }

    func sortKeys() {
        rewrite("已按键名排序") { JSONWriter.pretty(JSONConvert.sorted($0)) }
    }

    /// 把全部内容写成一个 JSON 字符串字面量。
    func escape() {
        guard active, !isBlank else { return }
        replace(JSONText.encode(text))
        setMessage("已转义为 JSON 字符串")
    }

    /// 把一个 JSON 字符串字面量还原成原文；内容没有外层引号时按已转义的片段处理。
    func unescape() {
        guard active, !isBlank else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = trimmed.hasPrefix("\"") ? trimmed : "\"\(trimmed)\""
        guard case .success(.string(let raw)) = JSONParser.parse(literal), let plain = JSONText.decode(raw) else {
            setMessage("无法去转义：内容应是一个 JSON 字符串，内部的双引号写成 \\\"", error: true)
            return
        }
        replace(plain)
        setMessage("已去转义")
    }

    /// 复制编辑器内容；content 不为空时复制它（过滤结果）。
    func copy(_ content: String? = nil, filtered: Bool = false) {
        guard active else { return }
        let output = content ?? text
        guard output.contains(where: { !$0.isWhitespace }) else { return }
        if copier(output) { setMessage(filtered ? "已复制过滤结果" : "已复制到剪贴板") }
        else { setMessage("无法写入剪贴板", error: true) }
    }

    /// 把光标移到第一处错误。
    func locateError() {
        guard active, case .failure(let error) = parsed() else { return }
        point(at: error.position(in: text).utf16)
    }

    /// 按路径过滤当前内容；query 为空时不过滤。
    func filter(_ query: String) -> JSONFilter {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard active, !trimmed.isEmpty else { return .off }
        if let cache = filterCache, cache.revision == revision, cache.query == trimmed { return cache.result }
        let result: JSONFilter
        if let steps = JSONPath.parse(trimmed) {
            switch parsed() {
            case .failure: result = .invalidJSON
            case .success(let value):
                result = JSONPath.apply(steps[...], to: value).map { .result(JSONWriter.pretty($0)) } ?? .noMatch
            }
        } else {
            result = .invalidPath
        }
        filterCache = (revision, trimmed, result)
        return result
    }

    private func rewrite(_ done: String, _ produce: (JSONValue) -> String) {
        guard active else { return }
        guard !isBlank else {
            setMessage("请先输入或粘贴 JSON", error: true)
            return
        }
        switch parsed() {
        case .failure(let error):
            let position = error.position(in: text)
            setMessage("第 \(position.line) 行第 \(position.column) 列：\(error.reason)", error: true)
            point(at: position.utf16)
        case .success(let value):
            replace(produce(value))
            setMessage(done)
        }
    }

    private func replace(_ newText: String) {
        var native = newText
        // 来自文本视图的字符串是桥接的 UTF-16；转成原生存储后解析才快。
        native.makeContiguousUTF8()
        text = native
        revision += 1
        parsedCache = nil
        filterCache = nil
        refreshStatus()
    }

    private func refreshStatus() {
        if isBlank {
            status = .empty
        } else if text.utf8.count > Self.liveCheckBytes {
            status = .unchecked
        } else {
            switch parsed() {
            case .success(let value):
                status = .valid(JSONSummary.describe(value))
            case .failure(let error):
                let position = error.position(in: text)
                status = .invalid(line: position.line, column: position.column, reason: error.reason)
            }
        }
    }

    private func parsed() -> Result<JSONValue, JSONSyntaxError> {
        if let cached = parsedCache { return cached }
        let result = JSONParser.parse(text)
        parsedCache = result
        return result
    }

    private func point(at offset: Int) {
        focus = JSONFocus(serial: (focus?.serial ?? 0) + 1, offset: offset)
    }

    private func setMessage(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error
    }

    // MARK: 历史

    /// 新建：当前内容先记入历史，再清空编辑器。
    func newDocument() {
        guard active else { return }
        record()
        show("", id: nil)
    }

    /// 打开一条历史。当前内容先记入历史；点的是正在编辑的这一条时只保存。
    func open(_ id: String) {
        guard active, let target = history.first(where: { $0.id == id }) else { return }
        if id == currentID {
            record()
            return
        }
        record()
        show(target.text, id: id)
    }

    /// 删除一条历史。删的是当前内容对应的那条时，编辑器保持不动，但这份内容不改动就不会再被记录。
    func remove(_ id: String) {
        guard active, history.contains(where: { $0.id == id }) else { return }
        let next = history.filter { $0.id != id }
        guard store.save(next) else {
            setMessage("删除失败：无法写入历史文件", error: true)
            return
        }
        history = next
        if id == currentID { forget() }
    }

    func requestClear() {
        guard active, !history.isEmpty else { return }
        confirmingClear = true
    }

    func cancelClear() {
        confirmingClear = false
    }

    /// 清空全部历史。编辑器保持不动，但这份内容不改动就不会再被记录。
    func confirmClear() {
        guard active, confirmingClear else { return }
        confirmingClear = false
        guard store.save([]) else {
            setMessage("清空失败：无法写入历史文件", error: true)
            return
        }
        history = []
        forget()
        setMessage("已清空历史")
    }

    private func forget() {
        currentID = nil
        recorded = text
    }

    private func show(_ newText: String, id: String?) {
        replace(newText)
        document += 1
        currentID = id
        recorded = text
        focus = nil
        setMessage("")
    }

    /// 把当前内容记入历史：同一份文档更新原记录，新内容新增一条，与某条完全相同时只把它提到最前。
    /// 空内容、没有改动的内容与超过大小上限的内容不记。
    private func record() {
        guard loaded, !isBlank, text != recorded else { return }
        guard text.utf8.count <= Self.maxRecordBytes else {
            setMessage("内容超过 1 MB，没有记入历史", error: true)
            return
        }
        let identifier: String
        if let id = currentID, history.contains(where: { $0.id == id }) {
            identifier = id
        } else if let same = history.first(where: { $0.text == text }) {
            identifier = same.id
        } else {
            identifier = makeID()
        }
        var next = history.filter { $0.id != identifier && $0.text != text }
        next.insert(JSONRecord(id: identifier, title: JSONSummary.title(text), text: text,
                               updated: now().timeIntervalSince1970), at: 0)
        next = Self.limited(next)
        guard store.save(next) else {
            setMessage("历史保存失败，这次的内容没有记入", error: true)
            return
        }
        history = next
        currentID = identifier
        recorded = text
    }

    /// 限制条数与总大小：从最旧的开始丢弃；单条超限或空白的记录直接丢弃。
    static func limited(_ records: [JSONRecord]) -> [JSONRecord] {
        var kept: [JSONRecord] = []
        var total = 0
        for record in records {
            let bytes = record.text.utf8.count
            guard bytes > 0, bytes <= maxRecordBytes, !kept.contains(where: { $0.id == record.id }) else { continue }
            guard kept.count < maxRecords, total + bytes <= maxTotalBytes else { break }
            kept.append(record)
            total += bytes
        }
        return kept
    }
}

// MARK: - 界面

struct JSONEditorPluginView: View {
    @ObservedObject var plugin: JSONEditorPlugin
    @Binding var query: String
    @State private var hovered: String?

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var filter: JSONFilter { plugin.filter(query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                sidebar
                VStack(alignment: .leading, spacing: 8) {
                    toolbar
                    editor
                    statusLine
                }
            }
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
            footer
        }
    }

    // MARK: 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("历史").font(.system(size: 11, weight: .semibold)).foregroundColor(ClaudeTheme.ink)
                if !plugin.history.isEmpty {
                    Text("\(plugin.history.count)").font(.system(size: 10)).foregroundColor(ClaudeTheme.muted)
                }
                Spacer()
                Button { plugin.newDocument() } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundColor(ClaudeTheme.muted)
                .help("新建：当前内容先记入历史，再清空编辑器")
                .accessibilityLabel("新建")
            }
            .padding(.leading, 12).padding(.trailing, 8).frame(height: 34)
            Divider().overlay(ClaudeTheme.divider)
            if plugin.history.isEmpty {
                Text("还没有历史。\n离开插件或收起面板时，当前内容会自动记到这里。")
                    .font(.system(size: 10.5)).foregroundColor(ClaudeTheme.muted)
                    .multilineTextAlignment(.leading).lineSpacing(3)
                    .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(plugin.history) { record in row(record) }
                    }
                    .padding(6)
                }
            }
            Divider().overlay(ClaudeTheme.divider)
            clearBar
        }
        .frame(width: 176, height: 364)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
    }

    private func row(_ record: JSONRecord) -> some View {
        let selected = record.id == plugin.currentID
        let stamp = Self.stampFormatter.string(from: Date(timeIntervalSince1970: record.updated))
        return Button { plugin.open(record.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.title).font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(ClaudeTheme.ink).lineLimit(2).multilineTextAlignment(.leading)
                Text("\(stamp) · \(JSONSummary.size(record.text))")
                    .font(.system(size: 9.5)).foregroundColor(ClaudeTheme.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(selected ? ClaudeTheme.accentTint : (hovered == record.id ? ClaudeTheme.iconWell : Color.clear))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if hovered == record.id {
                Button { plugin.remove(record.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain).foregroundColor(ClaudeTheme.muted).padding(4)
                .help("删除这条记录").accessibilityLabel("删除这条记录")
            }
        }
        .onHover { inside in
            if inside { hovered = record.id } else if hovered == record.id { hovered = nil }
        }
        .contextMenu {
            Button("删除这条记录") { plugin.remove(record.id) }
        }
        .accessibilityLabel("\(selected ? "当前，" : "")\(stamp)，\(record.title)")
    }

    private var clearBar: some View {
        HStack(spacing: 8) {
            if plugin.confirmingClear {
                Text("清空全部？").font(.system(size: 10.5)).foregroundColor(ClaudeTheme.ink)
                Spacer()
                Button("取消") { plugin.cancelClear() }.buttonStyle(.plain).foregroundColor(ClaudeTheme.muted)
                Button("清空") { plugin.confirmClear() }.buttonStyle(.plain).foregroundColor(ClaudeTheme.error)
            } else {
                Button("清空历史") { plugin.requestClear() }
                    .buttonStyle(.plain).foregroundColor(ClaudeTheme.muted)
                    .disabled(plugin.history.isEmpty)
                Spacer()
            }
        }
        .font(.system(size: 10.5))
        .padding(.horizontal, 12).frame(height: 30)
    }

    // MARK: 编辑区

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button("格式化") { plugin.format() }
            Button("压缩") { plugin.minify() }
            Button("键排序") { plugin.sortKeys() }.help("递归地按键名排序")
            Button("转义") { plugin.escape() }.help("把全部内容写成一个 JSON 字符串")
            Button("去转义") { plugin.unescape() }.help("把一个 JSON 字符串还原成原文")
            Spacer()
            Button(filter == .off ? "复制" : "复制结果") {
                if case .result(let output) = filter { plugin.copy(output, filtered: true) } else { plugin.copy() }
            }
            .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
            .disabled(plugin.text.isEmpty)
        }
        .controlSize(.small)
        .frame(height: 24)
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            JSONTextArea(text: plugin.text, document: plugin.document, focus: plugin.focus,
                         onEdit: { plugin.edit($0) }, onPaste: { plugin.paste($0) })
            if plugin.text.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("粘贴或输入 JSON")
                    Text("粘贴 URL 参数（a=1&b=2）会自动转成 JSON").font(.system(size: 10.5))
                }
                .font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                .padding(.leading, JSONLineRuler.thickness + 11).padding(.top, 8)
                .allowsHitTesting(false)
            }
            if filter != .off { filterPane }
        }
        .frame(maxWidth: .infinity).frame(height: 300)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
    }

    private var filterPane: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                switch filter {
                case .result(let output):
                    JSONTextArea(text: output, document: 0, focus: nil, editable: false)
                case .invalidJSON:
                    hint("内容不是有效的 JSON，无法过滤")
                case .invalidPath:
                    hint("路径还不完整。写法：.data.items[0].name、[*].id、[\"带空格的键\"]")
                case .noMatch:
                    hint("没有匹配的内容")
                case .off:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("过滤结果 · 只读").font(.system(size: 9.5)).foregroundColor(ClaudeTheme.muted)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(ClaudeTheme.iconWell).clipShape(Capsule())
                .padding(8)
        }
        .background(ClaudeTheme.card)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
            .multilineTextAlignment(.center).padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            switch plugin.status {
            case .empty:
                Text("等待输入").foregroundColor(ClaudeTheme.muted)
            case .valid(let description):
                Circle().fill(ClaudeTheme.success).frame(width: 7, height: 7)
                Text("有效 · \(description)").foregroundColor(ClaudeTheme.ink)
            case .invalid(let line, let column, let reason):
                Circle().fill(ClaudeTheme.error).frame(width: 7, height: 7)
                Text("第 \(line) 行第 \(column) 列：\(reason)").foregroundColor(ClaudeTheme.error)
                    .lineLimit(1).truncationMode(.tail)
                Button("定位") { plugin.locateError() }.buttonStyle(.plain).foregroundColor(ClaudeTheme.accent)
            case .unchecked:
                Text("内容较大，未边输入边校验；点「格式化」检查").foregroundColor(ClaudeTheme.muted)
            }
            Spacer()
            if !plugin.text.isEmpty {
                Text(JSONSummary.size(plugin.text)).foregroundColor(ClaudeTheme.muted)
            }
        }
        .font(.system(size: 11))
        .frame(height: 16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock").font(.system(size: 10))
            Text("在本机处理，不联网。历史保存在本机，可在左侧删除或清空").font(.system(size: 10)).lineLimit(1)
            Spacer()
        }
        .foregroundColor(ClaudeTheme.muted)
    }
}

// MARK: 文本视图

/// 等宽、带行号的纯文本区域。关闭了全部自动替换：弯引号、破折号替换会破坏 JSON。
struct JSONTextArea: NSViewRepresentable {
    let text: String
    /// 文档代次：变化时整体替换内容并清空撤销记录。
    let document: Int
    let focus: JSONFocus?
    var editable = true
    var onEdit: (String) -> Void = { _ in }
    /// 往空编辑器粘贴前调用；返回 true 表示已处理，不再按原样粘贴。
    var onPaste: (String) -> Bool = { _ in false }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onEdit: (String) -> Void = { _ in }
        var document = 0
        var focusSerial: Int?
        /// 程序正在改写内容：此时的变更不回报给模型。
        var applying = false

        func textDidChange(_ notification: Notification) {
            guard !applying, let view = notification.object as? NSTextView else { return }
            onEdit(view.string)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let view = JSONNativeTextView(frame: .zero)
        // 行号栏需要经典的排版对象；在放入内容前先取一次，让文本视图一开始就使用它。
        _ = view.layoutManager
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = NSColor(ClaudeTheme.ink)
        view.insertionPointColor = NSColor(ClaudeTheme.accent)
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = NSSize(width: 0, height: 0)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.isEditable = editable
        view.isSelectable = true
        view.delegate = context.coordinator
        view.string = text
        view.setAccessibilityLabel(editable ? "JSON 内容" : "过滤结果")
        scroll.documentView = view

        let ruler = JSONLineRuler(textView: view, scrollView: scroll)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        context.coordinator.onEdit = onEdit
        context.coordinator.document = document
        context.coordinator.focusSerial = focus?.serial
        view.pasteHook = onPaste
        if editable {
            // 进入插件后直接可以粘贴。
            DispatchQueue.main.async { [weak view] in
                guard let view = view else { return }
                view.window?.makeFirstResponder(view)
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? JSONNativeTextView else { return }
        let coordinator = context.coordinator
        coordinator.onEdit = onEdit
        view.pasteHook = onPaste
        if coordinator.document != document || !editable {
            let switched = coordinator.document != document
            coordinator.document = document
            if view.string != text {
                coordinator.applying = true
                view.string = text
                coordinator.applying = false
            }
            if switched {
                view.undoManager?.removeAllActions()
                view.scrollToBeginningOfDocument(nil)
            }
        } else if view.string != text {
            // 格式化等程序改动走可撤销的替换，⌘Z 可以还原。
            coordinator.applying = true
            let whole = NSRange(location: 0, length: (view.string as NSString).length)
            if view.shouldChangeText(in: whole, replacementString: text) {
                view.textStorage?.replaceCharacters(in: whole, with: text)
                view.didChangeText()
            }
            coordinator.applying = false
        }
        if let focus = focus, focus.serial != coordinator.focusSerial {
            let location = min(max(focus.offset, 0), (view.string as NSString).length)
            view.setSelectedRange(NSRange(location: location, length: 0))
            view.scrollRangeToVisible(NSRange(location: location, length: 0))
            view.window?.makeFirstResponder(view)
        }
        coordinator.focusSerial = focus?.serial
        scroll.verticalRulerView?.needsDisplay = true
    }
}

final class JSONNativeTextView: NSTextView {
    var pasteHook: ((String) -> Bool)?

    override func paste(_ sender: Any?) {
        // 只在编辑器为空时看一眼要粘贴的文字（判断是否为 URL 参数）；这是用户按下粘贴触发的读取。
        if string.isEmpty, let hook = pasteHook,
           let pasted = NSPasteboard.general.string(forType: .string), hook(pasted) {
            return
        }
        super.paste(sender)
    }
}

/// 行号栏。行号按换行符计，自动折行的续行不编号。
final class JSONLineRuler: NSRulerView {
    static let thickness: CGFloat = 38

    private weak var textView: NSTextView?
    private var observers: [NSObjectProtocol] = []

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = Self.thickness
        clipsToBounds = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSText.didChangeNotification, object: textView, queue: .main) { [weak self] _ in
            self?.needsDisplay = true
        })
        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
            self?.needsDisplay = true
        })
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("JSONLineRuler 只在代码中创建")
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = textView, let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        let content = textView.string as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor(ClaudeTheme.muted).withAlphaComponent(0.75),
        ]
        // 文本视图坐标到行号栏坐标的纵向偏移。
        let shift = convert(NSPoint.zero, from: textView).y + textView.textContainerInset.height
        let visible = textView.visibleRect

        func draw(_ number: Int, at lineRect: NSRect) {
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 6,
                                   y: shift + lineRect.minY + (lineRect.height - size.height) / 2),
                       withAttributes: attributes)
        }

        guard content.length > 0 else {
            draw(1, at: layout.extraLineFragmentRect)
            return
        }
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let firstCharacter = layout.characterIndexForGlyph(at: glyphs.location)
        var index = content.lineRange(for: NSRange(location: firstCharacter, length: 0)).location
        var number = content.substring(to: index).utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        while index < content.length {
            let range = content.lineRange(for: NSRange(location: index, length: 0))
            let lineRect = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: range.location),
                                                   effectiveRange: nil)
            if lineRect.minY > visible.maxY { return }
            draw(number, at: lineRect)
            number += 1
            index = NSMaxRange(range)
        }
        // 内容以换行结尾时，最后还有一个空行。
        if layout.extraLineFragmentTextContainer != nil {
            draw(number, at: layout.extraLineFragmentRect)
        }
    }
}
