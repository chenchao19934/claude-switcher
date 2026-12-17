import SwiftUI
import AppKit
import Combine

// MARK: - 待办插件
//
// 按分组记录待办事项；可以让 AI 把一段文字拆成待办，或根据待办生成日报、周报、月报。
// 功能形态参考 uTools 的「ToDo 待办」插件，代码与提示词均为原生重写，未使用其源码与资源。
//
// 隐私与安全边界：
//   · 待办保存在本机的专属文件（Application Support/claude-switcher/plugins/todo/todos.json），
//     目录与文件仅本人可读写，明文保存；不进日志与诊断包；
//   · 用户进入插件前不读取该文件；
//   · AI 功能一律经全局 AI 模型配置（AIService）调用，本插件不保存服务商与密钥；
//     只有点了「生成」才联网：拆待办时发送输入框里的文字，写总结时发送所选时间范围内的待办与补充内容；
//   · 不做云同步、全局快捷键与悬浮便签。

// MARK: 模型

struct TodoGroup: Codable, Equatable, Identifiable {
    let id: String
    var name: String
}

struct TodoItem: Codable, Equatable, Identifiable {
    let id: String
    var group: String
    var text: String
    var done: Bool
    /// 创建时间（1970 年起的秒数）。
    let created: Double
    /// 完成时间；未完成时为 nil。
    var completed: Double?
    var styles: [TodoSpan]? = nil
}

/// 仅保存允许的样式和 UTF-16 区间。原文仍是普通字符串，旧记录没有样式字段。
struct TodoSpan: Codable, Equatable {
    let start: Int
    let length: Int
    let flags: Int

    enum Style: Int, CaseIterable {
        case bold = 1, italic = 2, underline = 4, strike = 8

        var icon: String {
            switch self {
            case .bold: return "bold"
            case .italic: return "italic"
            case .underline: return "underline"
            case .strike: return "strikethrough"
            }
        }

        var title: String {
            switch self {
            case .bold: return "粗体"
            case .italic: return "斜体"
            case .underline: return "下划线"
            case .strike: return "删除线"
            }
        }
    }

    typealias Attributes = [NSAttributedString.Key: Any]

    static func flags(_ attributes: Attributes) -> Int {
        let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        var value = 0
        if traits.contains(.bold) { value |= Style.bold.rawValue }
        if traits.contains(.italic) || ((attributes[.obliqueness] as? NSNumber)?.doubleValue ?? 0) != 0 {
            value |= Style.italic.rawValue
        }
        if (attributes[.underlineStyle] as? NSNumber)?.intValue ?? 0 != 0 { value |= Style.underline.rawValue }
        if (attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0 != 0 { value |= Style.strike.rawValue }
        return value
    }

    static func attributes(_ flags: Int) -> Attributes {
        let bold = flags & Style.bold.rawValue != 0
        var result: Attributes = [.font: NSFont.systemFont(ofSize: 13, weight: bold ? .bold : .regular),
                                  .foregroundColor: NSColor(ClaudeTheme.ink)]
        if flags & Style.italic.rawValue != 0 { result[.obliqueness] = 0.2 }
        if flags & Style.underline.rawValue != 0 { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if flags & Style.strike.rawValue != 0 { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return result
    }

    static func extract(_ text: NSAttributedString) -> [TodoSpan]? {
        var spans: [TodoSpan] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            let value = flags(attributes)
            if value != 0 { spans.append(TodoSpan(start: range.location, length: range.length, flags: value)) }
        }
        return spans.isEmpty ? nil : spans
    }
}

extension TodoItem {
    private func forEachStyle(_ apply: (NSRange, Int) -> Void) {
        guard let styles = styles else { return }
        let count = text.utf16.count
        var end = 0
        for span in styles {
            guard span.start >= end, span.start < count, span.length > 0, span.length <= count - span.start else { continue }
            let range = NSRange(location: span.start, length: span.length)
            guard Range(range, in: text) != nil else { continue }
            apply(range, span.flags)
            end = NSMaxRange(range)
        }
    }

    var editableText: NSAttributedString {
        let value = NSMutableAttributedString(string: text, attributes: TodoSpan.attributes(0))
        forEachStyle { value.setAttributes(TodoSpan.attributes($1), range: $0) }
        return value
    }

    var displayText: AttributedString {
        var value = AttributedString(text)
        forEachStyle { range, flags in
            guard let slice = Range(range, in: value) else { return }
            var font = Font.system(size: 12)
            if flags & TodoSpan.Style.bold.rawValue != 0 { font = font.bold() }
            if flags & TodoSpan.Style.italic.rawValue != 0 { font = font.italic() }
            value[slice].font = font
            if flags & TodoSpan.Style.underline.rawValue != 0 { value[slice].underlineStyle = .single }
            if flags & TodoSpan.Style.strike.rawValue != 0 { value[slice].strikethroughStyle = .single }
        }
        return value
    }
}

struct TodoData: Codable, Equatable {
    var groups: [TodoGroup]
    var items: [TodoItem]
    var hideDone: Bool
    var doneLast: Bool
}

enum TodoLoad: Equatable {
    /// 还没有保存过。
    case none
    case data(TodoData)
    /// 文件存在但无法读取：不得覆盖，由用户决定是否重新开始。
    case unreadable
}

protocol TodoStore {
    func load() -> TodoLoad
    /// 整体保存；返回是否写入成功。
    func save(_ data: TodoData) -> Bool
}

/// 保存在本机的一个文件，目录与文件仅本人可读写。
struct FileTodoStore: TodoStore {
    private struct File: Codable {
        let version: Int
        let data: TodoData
    }

    /// 超过该大小的文件视为异常，不读取。
    static let maxFileBytes = 8 * 1024 * 1024

    let url: URL

    static func standard() -> FileTodoStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return FileTodoStore(url: base.appendingPathComponent("claude-switcher/plugins/todo/todos.json"))
    }

    func load() -> TodoLoad {
        // attributesOfItem 不跟随末端的符号链接：文件被换成链接时不读取。
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return .none }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? 0) <= Self.maxFileBytes,
              let bytes = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: bytes), file.version == 1 else { return .unreadable }
        return .data(file.data)
    }

    func save(_ data: TodoData) -> Bool {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard (try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])) != nil,
              let bytes = try? JSONEncoder().encode(File(version: 1, data: data)),
              bytes.count <= Self.maxFileBytes else { return false }
        // 先以仅本人可读写的权限写临时文件，再原子替换。
        let temp = directory.appendingPathComponent(".todos-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        guard rename(temp.path, url.path) == 0 else {
            try? manager.removeItem(at: temp)
            return false
        }
        return true
    }
}

// MARK: AI 规则与解析

enum TodoAI {
    static let generateRule = "todo.generate"
    static let summaryRule = "todo.summary"
    static let maxSuggestions = 30

    static let generateSystem = """
    你是待办整理助手。把用户给出的文字（需求描述、会议记录、聊天内容或零散想法）拆成可以直接执行的待办事项。

    要求：
    - 每条待办是一句以动词开头的话，说清要做什么，不超过 40 个字；
    - 一条只包含一件事，互不重复，按合理的先后顺序排列；
    - 只依据用户给出的内容，不要编造其中没有的任务、人名或日期；原文里的截止时间、负责人保留在对应的待办里；
    - 最多 20 条；内容里没有可执行的事项时返回空数组；
    - 使用与用户内容相同的语言。

    当前时间：{{currentTime}}
    当前分组：{{groupName}}

    只输出一个 JSON 数组，数组的每个元素是一条待办的文字，例如 ["确认接口字段", "补充登录页的错误提示"]。不要输出任何解释、标题或代码围栏。
    """

    static let summarySystem = """
    你是工作{{summaryType}}撰写助手。根据用户提供的待办清单，写一份内容完整、条理清楚的工作{{summaryType}}。

    背景：
    - 当前时间：{{currentTime}}
    - 统计范围：{{range}}

    用户内容是一个 JSON 对象：tasks 是待办数组，每一项含 text（内容）、group（所属分组）、created_at（创建时间）、completed_at（完成时间，未完成时为空）、done（是否完成）；extra 是用户补充的、清单里没有的事项，可能为空。

    要求：
    - 只依据清单与补充内容，不要编造没有出现的工作、数据或结论；
    - 意思相近的事项合并成一条，按分组或主题归类；每条不超过 100 个字；
    - 已完成与未完成分开写清，未完成的事项归入后续计划；
    - 清单与补充内容都为空时，直接说明该时间范围内没有记录，不要虚构内容；
    - 语言简洁、客观，使用中文。

    严格按下面的模板输出，保留它的标题层级；模板里的示例文字换成真实内容，没有内容的小节写“无”。直接输出正文，不要加代码围栏或额外说明。

    {{template}}
    """

    static let summaryTemplate = """
    ## 工作{{summaryType}}（{{range}}）

    ### 一、完成情况
    - 事项（已完成）

    ### 二、进行中与未完成
    - 事项（当前进展或未完成原因）

    ### 三、问题与风险
    - 问题

    ### 四、后续计划
    - 计划

    共 X 项，已完成 X 项，未完成 X 项。
    """

    static var rules: [AIRule] {
        [AIRule(id: generateRule, owner: "待办", title: "把文字拆成待办",
                hint: "在「AI 生成待办」里使用。可用变量：{{currentTime}} 当前时间、{{groupName}} 当前分组。模型需要返回 JSON 数组或每行一条。",
                system: generateSystem, template: ""),
         AIRule(id: summaryRule, owner: "待办", title: "日报／周报／月报",
                hint: "在「AI 总结」里使用。可用变量：{{summaryType}} 日报、周报或月报，{{currentTime}} 当前时间，{{range}} 统计范围，{{template}} 输出模板。",
                system: summarySystem, template: summaryTemplate)]
    }

    /// 把模型的回答解析成待办文字：优先 JSON 数组，其次按行拆分并去掉列表符号。
    static func parse(_ raw: String) -> [String] {
        let text = AIPrompt.clean(raw)
        var lines: [String] = []
        if let open = text.firstIndex(of: "["), let close = text.lastIndex(of: "]"), open < close,
           let array = try? JSONSerialization.jsonObject(with: Data(text[open...close].utf8)) as? [Any] {
            for element in array {
                if let line = element as? String { lines.append(line) }
                else if let object = element as? [String: Any],
                        let line = (object["text"] ?? object["title"] ?? object["content"]) as? String {
                    lines.append(line)
                }
            }
        }
        if lines.isEmpty {
            // 序号后面紧跟数字的（如 3.14）不是列表序号。
            lines = text.components(separatedBy: .newlines).map { line in
                line.replacingOccurrences(of: #"^\s*(?:[-*•·]|\d+[.、)）](?!\d))?\s*(?:\[[ xX]?\])?\s*"#, with: "",
                                          options: .regularExpression)
            }
        }
        var seen: Set<String> = []
        var result: [String] = []
        for line in lines {
            let item = TodoPlugin.normalized(line)
            guard !item.isEmpty, seen.insert(item).inserted else { continue }
            result.append(item)
            if result.count == maxSuggestions { break }
        }
        return result
    }
}

struct TodoSuggestion: Identifiable, Equatable {
    let id: Int
    let text: String
    var picked: Bool
}

// MARK: 插件

final class TodoPlugin: ObservableObject, SwitcherPlugin {
    enum Mode: String, CaseIterable, Identifiable {
        case list = "清单"
        case generate = "AI 生成待办"
        case summary = "AI 总结"

        var id: String { rawValue }
    }

    enum Period: String, CaseIterable, Identifiable {
        case day = "日报"
        case week = "周报"
        case month = "月报"

        var id: String { rawValue }
    }

    static let maxGroups = 30
    static let maxItems = 2000
    static let maxText = 500
    static let maxGroupName = 30

    let id = "todo"
    let title = "待办"
    let summary = "按分组记录多行富文本待办；可用 AI 把文字拆成待办，或生成日报、周报、月报"
    let icon = "checkmark.square"
    let keywords = "todo 待办 富文本 任务 清单 备忘 日报 周报 月报 ai"
    let searchPlaceholder = "搜索任务，回车添加为新任务…"
    let usesAI = true
    var onChange: (() -> Void)?

    let ai: AIService

    @Published private(set) var groups: [TodoGroup] = []
    @Published private(set) var items: [TodoItem] = []
    @Published private(set) var hideDone = false
    @Published private(set) var doneLast = false
    @Published private(set) var selected = ""
    @Published private(set) var loaded = false
    /// 待办文件存在但读不出来：此时不保存，避免覆盖。
    @Published private(set) var unreadable = false
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    /// 等待二次确认的操作。
    @Published private(set) var removingItem: String?
    @Published private(set) var removingGroup: String?
    @Published private(set) var clearingDone = false
    /// 每次从搜索框添加任务后加一，界面据此清空搜索框。
    @Published private(set) var added = 0
    @Published var mode: Mode = .list

    @Published var draft = ""
    @Published private(set) var generating = false
    @Published private(set) var suggestions: [TodoSuggestion] = []
    @Published var period: Period = .day
    @Published var extra = ""
    @Published private(set) var summarizing = false
    @Published private(set) var report = ""

    private let store: TodoStore
    private let copier: (String) -> Bool
    private let now: () -> Date
    private let makeID: () -> String
    private let calendar: Calendar
    private var generateTask: AITask?
    private var summaryTask: AITask?
    private var subscription: AnyCancellable?

    init(store: TodoStore, ai: AIService, copier: @escaping (String) -> Bool,
         now: @escaping () -> Date = Date.init, makeID: @escaping () -> String = { UUID().uuidString },
         calendar: Calendar = TodoPlugin.defaultCalendar()) {
        self.store = store
        self.ai = ai
        self.copier = copier
        self.now = now
        self.makeID = makeID
        self.calendar = calendar
        TodoAI.rules.forEach { ai.register($0) }
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live(ai: AIService) -> TodoPlugin {
        TodoPlugin(store: FileTodoStore.standard(), ai: ai, copier: { text in
            let board = NSPasteboard.general
            board.clearContents()
            return board.setString(text, forType: .string)
        })
    }

    /// 周一为一周的开始。
    static func defaultCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        return calendar
    }

    /// 单行、去掉首尾空白并限制长度。
    static func normalized(_ raw: String) -> String {
        let line = raw.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.count > maxText ? String(line.prefix(maxText)) : line
    }

    // MARK: SwitcherPlugin

    var badge: String? {
        guard loaded else { return nil }
        let open = items.filter { !$0.done }.count
        return open > 0 ? String(min(open, 99)) : nil
    }

    func activate(query: String) {
        guard !loaded else { return }
        loaded = true
        switch store.load() {
        case .none:
            groups = [TodoGroup(id: makeID(), name: "待办")]
        case .unreadable:
            unreadable = true
            groups = [TodoGroup(id: makeID(), name: "待办")]
            show("待办文件无法读取，当前不会保存任何改动。可以先备份该文件，再选择重新开始。", error: true)
        case .data(let data):
            groups = Array(data.groups.prefix(Self.maxGroups))
            if groups.isEmpty { groups = [TodoGroup(id: makeID(), name: "待办")] }
            let known = Set(groups.map { $0.id })
            items = Array(data.items.filter { known.contains($0.group) }.prefix(Self.maxItems))
            hideDone = data.hideDone
            doneLast = data.doneLast
        }
        selected = groups[0].id
    }

    func submit(query: String) {
        guard loaded, mode == .list, add(query) else { return }
        added += 1
    }

    func deactivate() { cancelAI() }

    // MARK: 读取

    var current: TodoGroup? { groups.first { $0.id == selected } }

    func count(in group: String) -> (open: Int, total: Int) {
        let mine = items.filter { $0.group == group }
        return (mine.filter { !$0.done }.count, mine.count)
    }

    /// 当前分组里要显示的任务：按搜索词筛选，并应用「隐藏已完成」「已完成置底」。
    func visible(_ query: String) -> [TodoItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = items.filter { $0.group == selected }
        if !term.isEmpty { list = list.filter { $0.text.localizedCaseInsensitiveContains(term) } }
        if hideDone { list = list.filter { !$0.done } }
        if doneLast { list = list.filter { !$0.done } + list.filter { $0.done } }
        return list
    }

    // MARK: 分组

    func select(_ group: String) {
        guard loaded, groups.contains(where: { $0.id == group }) else { return }
        selected = group
        removingItem = nil
        removingGroup = nil
        clearingDone = false
    }

    @discardableResult
    func addGroup(_ raw: String) -> Bool {
        let name = String(Self.normalized(raw).prefix(Self.maxGroupName))
        guard loaded, !name.isEmpty else { return false }
        guard groups.count < Self.maxGroups else { return show("分组已达上限（\(Self.maxGroups) 个）", error: true) }
        guard !groups.contains(where: { $0.name == name }) else { return show("已有同名分组", error: true) }
        let group = TodoGroup(id: makeID(), name: name)
        groups.append(group)
        selected = group.id
        persist()
        return true
    }

    @discardableResult
    func renameGroup(_ id: String, to raw: String) -> Bool {
        let name = String(Self.normalized(raw).prefix(Self.maxGroupName))
        guard loaded, !name.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return false }
        guard !groups.contains(where: { $0.name == name && $0.id != id }) else { return show("已有同名分组", error: true) }
        groups[index].name = name
        persist()
        return true
    }

    /// 第一次调用进入确认状态，再次调用才删除分组及其任务；至少保留一个分组。
    func removeGroup(_ id: String) {
        guard loaded else { return }
        guard groups.count > 1, groups.contains(where: { $0.id == id }) else {
            show("至少保留一个分组", error: true)
            return
        }
        guard removingGroup == id else {
            removingGroup = id
            return
        }
        removingGroup = nil
        groups.removeAll { $0.id == id }
        items.removeAll { $0.group == id }
        if selected == id { selected = groups[0].id }
        persist()
    }

    func cancelConfirm() {
        removingItem = nil
        removingGroup = nil
        clearingDone = false
    }

    // MARK: 任务

    @discardableResult
    func add(_ raw: String, to group: String? = nil) -> Bool {
        let text = Self.normalized(raw)
        let target = group ?? selected
        guard loaded, !text.isEmpty, groups.contains(where: { $0.id == target }) else { return false }
        guard items.count < Self.maxItems else {
            return show("任务已达上限（\(Self.maxItems) 条），请先清理已完成的任务", error: true)
        }
        items.insert(TodoItem(id: makeID(), group: target, text: text, done: false,
                              created: now().timeIntervalSince1970, completed: nil), at: 0)
        persist()
        return true
    }

    func toggle(_ id: String) {
        guard loaded, let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].done.toggle()
        items[index].completed = items[index].done ? now().timeIntervalSince1970 : nil
        persist()
    }

    @discardableResult
    func edit(_ id: String, text raw: String) -> Bool {
        let text = Self.normalized(raw)
        guard loaded, !text.isEmpty, let index = items.firstIndex(where: { $0.id == id }) else { return false }
        guard items[index].text != text else { return true }
        items[index].text = text
        items[index].styles = nil
        persist()
        return true
    }

    /// 快速添加仍为单行；富文本编辑保留换行，超长时让用户修改，避免截断样式区间。
    @discardableResult
    func saveRich(_ content: NSAttributedString, editing id: String?) -> Bool {
        guard loaded else { return false }
        let text = content.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return show("请输入任务内容", error: true) }
        guard text.count <= Self.maxText, text.utf8.count <= 16 * 1024, !content.containsAttachments else {
            return show("仅支持最多 500 字的富文本，请移除附件或缩短内容", error: true)
        }
        let styles = TodoSpan.extract(content)
        if let id = id {
            guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
            items[index].text = text
            items[index].styles = styles
        } else {
            guard items.count < Self.maxItems else { return show("任务已达上限，请先清理已完成的任务", error: true) }
            items.insert(TodoItem(id: makeID(), group: selected, text: text, done: false,
                                  created: now().timeIntervalSince1970, completed: nil, styles: styles), at: 0)
        }
        persist()
        return true
    }

    func move(_ id: String, to group: String) {
        guard loaded, let index = items.firstIndex(where: { $0.id == id }), items[index].group != group,
              groups.contains(where: { $0.id == group }) else { return }
        items[index].group = group
        persist()
    }

    /// 第一次调用进入确认状态，再次调用才删除。
    func remove(_ id: String) {
        guard loaded, items.contains(where: { $0.id == id }) else { return }
        guard removingItem == id else {
            removingItem = id
            return
        }
        removingItem = nil
        items.removeAll { $0.id == id }
        persist()
    }

    /// 清除当前分组里已完成的任务；第一次调用进入确认状态。
    func clearDone() {
        let done = items.filter { $0.group == selected && $0.done }
        guard loaded, !done.isEmpty else { return }
        guard clearingDone else {
            clearingDone = true
            return
        }
        clearingDone = false
        items.removeAll { $0.group == selected && $0.done }
        persist()
        show("已清除 \(done.count) 条已完成的任务", error: false)
    }

    func setHideDone(_ value: Bool) {
        guard loaded, value != hideDone else { return }
        hideDone = value
        persist()
    }

    func setDoneLast(_ value: Bool) {
        guard loaded, value != doneLast else { return }
        doneLast = value
        persist()
    }

    /// 待办文件无法读取时，由用户确认后用当前内容覆盖旧文件，此后恢复保存。
    func startOver() {
        guard loaded, unreadable else { return }
        unreadable = false
        show("已重新开始，之前无法读取的文件已被当前内容覆盖", error: false)
        persist()
    }

    @discardableResult
    private func persist() -> Bool {
        removingItem = nil
        clearingDone = false
        guard loaded, !unreadable else { return false }
        if store.save(TodoData(groups: groups, items: items, hideDone: hideDone, doneLast: doneLast)) {
            if messageIsError { clearMessage() }
            return true
        }
        return show("无法保存待办，改动只保留到本次关闭为止", error: true)
    }

    @discardableResult
    private func show(_ text: String, error: Bool) -> Bool {
        message = text
        messageIsError = error
        return !error
    }

    func clearMessage() {
        message = ""
        messageIsError = false
    }

    // MARK: AI

    private func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private func cancelAI() {
        generateTask?.cancel()
        summaryTask?.cancel()
        generateTask = nil
        summaryTask = nil
        generating = false
        summarizing = false
    }

    func generate() {
        guard loaded, !generating else { return }
        let input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            show("请先输入要拆成待办的文字", error: true)
            return
        }
        guard ai.ready else {
            show(AIFailure.notConfigured.message, error: true)
            return
        }
        generating = true
        suggestions = []
        clearMessage()
        generateTask = ai.complete(rule: TodoAI.generateRule,
                                   variables: ["currentTime": stamp(now()), "groupName": current?.name ?? ""],
                                   input: input) { [weak self] result in
            guard let self = self else { return }
            self.generating = false
            self.generateTask = nil
            switch result {
            case .failure(let failure): self.show(failure.message, error: true)
            case .success(let text):
                let lines = TodoAI.parse(text)
                self.suggestions = lines.enumerated().map { TodoSuggestion(id: $0.offset, text: $0.element, picked: true) }
                if lines.isEmpty { self.show("没有从这段文字里拆出待办，可以补充内容后重试", error: false) }
            }
        }
    }

    func cancelGenerate() {
        generateTask?.cancel()
        generateTask = nil
        generating = false
    }

    func pick(_ id: Int, _ picked: Bool) {
        guard let index = suggestions.firstIndex(where: { $0.id == id }) else { return }
        suggestions[index].picked = picked
    }

    /// 把勾选的建议加入当前分组，保持模型给出的顺序。
    func acceptSuggestions() {
        let picked = suggestions.filter { $0.picked }.map { $0.text }
        guard !picked.isEmpty, let group = current else { return }
        var count = 0
        for text in picked.reversed() where add(text) { count += 1 }
        guard count > 0 else { return }
        suggestions = []
        draft = ""
        mode = .list
        show("已加入 \(count) 条待办到「\(group.name)」", error: false)
    }

    func discardSuggestions() { suggestions = [] }

    /// 所选周期的起止时间：今天、本周（周一起）或本月。
    func range(_ period: Period) -> DateInterval {
        let today = now()
        let unit: Calendar.Component
        switch period {
        case .day: unit = .day
        case .week: unit = .weekOfYear
        case .month: unit = .month
        }
        return calendar.dateInterval(of: unit, for: today) ?? DateInterval(start: today, duration: 0)
    }

    func rangeText(_ period: Period) -> String {
        let interval = range(period)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let start = formatter.string(from: interval.start)
        let end = formatter.string(from: interval.end.addingTimeInterval(-1))
        return start == end ? start : "\(start) 至 \(end)"
    }

    /// 在所选周期内创建或完成的任务（所有分组）。
    func reportItems(_ period: Period) -> [TodoItem] {
        let interval = range(period)
        let within: (Double?) -> Bool = { stamp in
            guard let stamp = stamp else { return false }
            return stamp >= interval.start.timeIntervalSince1970 && stamp < interval.end.timeIntervalSince1970
        }
        return items.filter { within($0.created) || within($0.completed) }
    }

    func summarize() {
        guard loaded, !summarizing else { return }
        let tasks = reportItems(period)
        let note = extra.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tasks.isEmpty || !note.isEmpty else {
            show("这个时间范围内没有待办，可以先补充事项再生成", error: true)
            return
        }
        guard ai.ready else {
            show(AIFailure.notConfigured.message, error: true)
            return
        }
        let names = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
        let payload: [String: Any] = [
            "tasks": tasks.map { item -> [String: Any] in
                ["text": item.text, "group": names[item.group] ?? "", "done": item.done,
                 "created_at": stamp(Date(timeIntervalSince1970: item.created)),
                 "completed_at": item.completed.map { stamp(Date(timeIntervalSince1970: $0)) } ?? ""]
            },
            "extra": note,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted]),
              let input = String(data: data, encoding: .utf8) else { return }
        summarizing = true
        report = ""
        clearMessage()
        summaryTask = ai.complete(rule: TodoAI.summaryRule,
                                  variables: ["summaryType": period.rawValue, "currentTime": stamp(now()),
                                              "range": rangeText(period)],
                                  input: input) { [weak self] result in
            guard let self = self else { return }
            self.summarizing = false
            self.summaryTask = nil
            switch result {
            case .failure(let failure): self.show(failure.message, error: true)
            case .success(let text): self.report = text
            }
        }
    }

    func cancelSummary() {
        summaryTask?.cancel()
        summaryTask = nil
        summarizing = false
    }

    func copyReport() {
        guard !report.isEmpty else { return }
        if copier(report) { show("已复制总结", error: false) } else { show("无法写入剪贴板", error: true) }
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(TodoPluginView(plugin: self, ai: ai, query: query))
    }
}

// MARK: - 界面

struct TodoPluginView: View {
    @ObservedObject var plugin: TodoPlugin
    @ObservedObject var ai: AIService
    @Binding var query: String
    @State private var newTask = ""
    @State private var newGroup = ""
    @State private var addingGroup = false
    @State private var editor: TodoDraft?
    @State private var renaming: String?
    @State private var renameText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Picker("视图", selection: $plugin.mode) {
                    ForEach(TodoPlugin.Mode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 300)
                Spacer()
                if plugin.mode == .list { options }
            }
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
            if plugin.unreadable {
                Button("重新开始（覆盖无法读取的文件）") { plugin.startOver() }.controlSize(.small)
            }
            switch plugin.mode {
            case .list: listMode
            case .generate: generateMode
            case .summary: summaryMode
            }
        }
        .foregroundColor(ClaudeTheme.ink)
        .onChange(of: plugin.added) { _ in query = "" }
    }

    private var options: some View {
        Menu {
            Toggle("隐藏已完成", isOn: Binding(get: { plugin.hideDone }, set: { plugin.setHideDone($0) }))
            Toggle("已完成置底", isOn: Binding(get: { plugin.doneLast }, set: { plugin.setDoneLast($0) }))
            Divider()
            Button("清除当前分组里已完成的任务…") { plugin.clearDone() }
        } label: {
            Label("显示", systemImage: "slider.horizontal.3").font(.system(size: 11))
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    // MARK: 清单

    private var listMode: some View {
        HStack(alignment: .top, spacing: 16) {
            sidebar.frame(width: 178).disabled(editor != nil)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(plugin.current?.name ?? "").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    if plugin.clearingDone {
                        Text("确认清除已完成的任务？不可恢复").font(.system(size: 11)).foregroundColor(ClaudeTheme.error)
                        Button("清除") { plugin.clearDone() }.controlSize(.small)
                        Button("取消") { plugin.cancelConfirm() }.controlSize(.small)
                    }
                }
                if let draft = editor {
                    composer(draft)
                } else {
                    HStack(spacing: 8) {
                        TextField("添加任务，回车保存", text: $newTask)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12))
                            .onSubmit(addTask)
                        Button("富文本") { editor = TodoDraft(item: nil, text: newTask) }.controlSize(.small)
                            .help("换行、加粗、斜体、下划线和删除线")
                        Button("添加", action: addTask).controlSize(.small)
                            .disabled(newTask.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    let rows = plugin.visible(query)
                    if rows.isEmpty {
                        Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? "这个分组里还没有任务" : "没有匹配的任务，回车可把搜索词添加为新任务")
                            .font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                            .frame(maxWidth: .infinity).padding(.vertical, 26)
                    }
                    ForEach(rows) { item in taskRow(item) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func composer(_ draft: TodoDraft) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(TodoSpan.Style.allCases, id: \.rawValue) { style in
                    Button { draft.view.toggle(style) } label: { Image(systemName: style.icon).frame(width: 16) }
                        .help(style.title).accessibilityLabel(style.title)
                }
                Button("清除格式") { draft.view.toggle(nil) }
                Spacer()
                Text("最多 500 字").font(.caption).foregroundColor(ClaudeTheme.muted)
            }
            TodoTextArea(view: draft.view).frame(height: 130)
                .background(ClaudeTheme.card).clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ClaudeTheme.cardBorder))
            HStack {
                Text("回车换行 · ⌘↩ 保存").font(.caption).foregroundColor(ClaudeTheme.muted)
                Spacer()
                Button("取消") { editor = nil }
                Button("保存") {
                    guard !draft.view.hasMarkedText(), plugin.saveRich(draft.view.attributedString(), editing: draft.id) else { return }
                    if draft.id == nil { newTask = "" }
                    editor = nil
                }
                .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
            }
        }.controlSize(.small)
    }

    private func addTask() {
        if plugin.add(newTask) { newTask = "" }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(plugin.groups) { group in groupRow(group) }
            if addingGroup {
                TextField("分组名称，回车保存", text: $newGroup)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
                    .onSubmit {
                        if plugin.addGroup(newGroup) { newGroup = ""; addingGroup = false }
                    }
                    .onExitCommand { addingGroup = false; newGroup = "" }
            } else {
                Button { addingGroup = true } label: {
                    Label("添加分组", systemImage: "plus").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func groupRow(_ group: TodoGroup) -> some View {
        let active = group.id == plugin.selected
        let count = plugin.count(in: group.id)
        if renaming == group.id {
            TextField("分组名称", text: $renameText)
                .textFieldStyle(.roundedBorder).font(.system(size: 12))
                .onSubmit {
                    if plugin.renameGroup(group.id, to: renameText) { renaming = nil }
                }
                .onExitCommand { renaming = nil }
        } else if plugin.removingGroup == group.id {
            VStack(alignment: .leading, spacing: 5) {
                Text("删除「\(group.name)」及其中 \(count.total) 条任务？不可恢复")
                    .font(.system(size: 11)).foregroundColor(ClaudeTheme.error)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("删除") { plugin.removeGroup(group.id) }.controlSize(.small)
                    Button("取消") { plugin.cancelConfirm() }.controlSize(.small)
                }
            }
            .padding(8)
        } else {
            Button { plugin.select(group.id) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    Text(group.name).font(.system(size: 12, weight: active ? .semibold : .regular)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(count.open == count.total ? "\(count.total)" : "\(count.open)/\(count.total)")
                        .font(.system(size: 10)).monospacedDigit().foregroundColor(ClaudeTheme.muted)
                }
                .padding(.horizontal, 9).padding(.vertical, 8)
                .background(active ? ClaudeTheme.accentTint : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("重命名") { renameText = group.name; renaming = group.id }
                Button("删除分组…") { plugin.removeGroup(group.id) }.disabled(plugin.groups.count < 2)
            }
            .accessibilityLabel("分组\(group.name)，未完成 \(count.open) 条，共 \(count.total) 条")
        }
    }

    private func taskRow(_ item: TodoItem) -> some View {
        HStack(spacing: 10) {
            Button { plugin.toggle(item.id) } label: {
                Image(systemName: item.done ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundColor(item.done ? ClaudeTheme.muted : ClaudeTheme.ink)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.done ? "标记为未完成" : "标记为已完成")
            Text(item.displayText).font(.system(size: 12))
                .strikethrough(item.done)
                .foregroundColor(item.done ? ClaudeTheme.muted : ClaudeTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if plugin.removingItem == item.id {
                Button("确认删除") { plugin.remove(item.id) }.controlSize(.small)
                Button("取消") { plugin.cancelConfirm() }.controlSize(.small)
            } else {
                Menu {
                    Button("编辑富文本") { editor = TodoDraft(item: item) }
                    if plugin.groups.count > 1 {
                        Menu("移动到") {
                            ForEach(plugin.groups.filter { $0.id != item.group }) { group in
                                Button(group.name) { plugin.move(item.id, to: group.id) }
                            }
                        }
                    }
                    Divider()
                    Button("删除…") { plugin.remove(item.id) }
                } label: {
                    Image(systemName: "ellipsis").foregroundColor(ClaudeTheme.muted)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("更多操作")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(ClaudeTheme.cardBorder))
    }

    // MARK: AI

    /// 当前使用的模型，以及前往「AI 模型」页的入口。
    private var modelBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            Text(ai.ready ? ai.summary : "尚未配置 AI 模型").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            Spacer()
            Button(ai.ready ? "AI 模型与规则…" : "去配置 AI 模型…") { ai.openSettings() }.controlSize(.small)
        }
    }

    private var generateMode: some View {
        VStack(alignment: .leading, spacing: 12) {
            PluginIntro(title: "AI 生成待办",
                        subtitle: "粘贴需求、会议记录或一段想法，让模型拆成待办。点「生成」后，这段文字会发送给你在「AI 模型」里选择的服务商。")
            modelBar
            TextEditor(text: $plugin.draft)
                .font(.system(size: 12))
                .frame(height: 120).padding(5)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ClaudeTheme.cardBorder))
                .accessibilityLabel("要拆成待办的文字")
            HStack(spacing: 10) {
                Text("加入分组：\(plugin.current?.name ?? "")").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                Spacer()
                if plugin.generating {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                    Button("取消") { plugin.cancelGenerate() }.controlSize(.small)
                }
                Button("生成待办") { plugin.generate() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent).controlSize(.small)
                    .disabled(plugin.generating || plugin.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !plugin.suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(plugin.suggestions) { suggestion in
                        Toggle(isOn: Binding(get: { suggestion.picked }, set: { plugin.pick(suggestion.id, $0) })) {
                            Text(suggestion.text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(13).frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
                HStack {
                    Button("放弃") { plugin.discardSuggestions() }.controlSize(.small)
                    Spacer()
                    Button("加入 \(plugin.suggestions.filter { $0.picked }.count) 条到「\(plugin.current?.name ?? "")」") {
                        plugin.acceptSuggestions()
                    }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent).controlSize(.small)
                    .disabled(!plugin.suggestions.contains { $0.picked })
                }
            }
        }
    }

    private var summaryMode: some View {
        let tasks = plugin.reportItems(plugin.period)
        return VStack(alignment: .leading, spacing: 12) {
            PluginIntro(title: "AI 总结",
                        subtitle: "根据所选时间范围内创建或完成的待办生成总结。点「生成」后，这些待办与补充内容会发送给你在「AI 模型」里选择的服务商。")
            modelBar
            HStack(spacing: 10) {
                Picker("类型", selection: $plugin.period) {
                    ForEach(TodoPlugin.Period.allCases) { period in Text(period.rawValue).tag(period) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                Text("\(plugin.rangeText(plugin.period)) · \(tasks.count) 条")
                    .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                Spacer()
            }
            if !tasks.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(tasks.prefix(8)) { item in
                        HStack(spacing: 7) {
                            Image(systemName: item.done ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                            Text(item.text).font(.system(size: 11)).lineLimit(1)
                        }
                    }
                    if tasks.count > 8 {
                        Text("另有 \(tasks.count - 8) 条").font(.system(size: 10)).foregroundColor(ClaudeTheme.muted)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
            }
            HStack(spacing: 10) {
                TextField("补充清单里没有的事项（可选）", text: $plugin.extra)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
                if plugin.summarizing {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                    Button("取消") { plugin.cancelSummary() }.controlSize(.small)
                }
                Button("开始生成") { plugin.summarize() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent).controlSize(.small)
                    .disabled(plugin.summarizing)
            }
            if !plugin.report.isEmpty {
                Text(plugin.report).font(.system(size: 12))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14).background(ClaudeTheme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
                HStack {
                    Spacer()
                    Button("复制总结") { plugin.copyReport() }.controlSize(.small)
                }
            }
        }
    }
}

/// 原生多行编辑器。仅接受文字，粘贴时丢弃附件、链接、颜色等非白名单属性。
final class TodoTextView: NSTextView {
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.rtf, .string] }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let content: NSAttributedString
        if type == .rtf, let data = pasteboard.data(forType: .rtf), data.count <= 512 * 1024,
           let value = NSAttributedString(rtf: data, documentAttributes: nil) {
            content = value
        } else if let plain = pasteboard.string(forType: .string) {
            content = NSAttributedString(string: plain, attributes: typingAttributes)
        } else { return false }
        guard content.length <= 64 * 1024, !content.containsAttachments else { return false }
        let cleaned = NSMutableAttributedString(string: content.string)
        content.enumerateAttributes(in: NSRange(location: 0, length: content.length)) { attributes, range, _ in
            cleaned.setAttributes(TodoSpan.attributes(TodoSpan.flags(attributes)), range: range)
        }
        let range = selectedRange()
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: cleaned.string) else { return false }
        storage.replaceCharacters(in: range, with: cleaned)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + cleaned.length, length: 0))
        return true
    }

    func toggle(_ style: TodoSpan.Style?) {
        guard !hasMarkedText(), let storage = textStorage else { return }
        window?.makeFirstResponder(self)
        let range = selectedRange()
        let flag = style?.rawValue ?? 0
        if range.length == 0 {
            typingAttributes = TodoSpan.attributes(flag == 0 ? 0 : TodoSpan.flags(typingAttributes) ^ flag)
            return
        }
        let selected = storage.attributedSubstring(from: range)
        let changed = NSMutableAttributedString(attributedString: selected)
        let adding = TodoSpan.flags(selected.attributes(at: 0, effectiveRange: nil)) & flag == 0
        selected.enumerateAttributes(in: NSRange(location: 0, length: selected.length)) { attributes, part, _ in
            let old = TodoSpan.flags(attributes)
            let value = flag == 0 ? 0 : (adding ? old | flag : old & ~flag)
            changed.setAttributes(TodoSpan.attributes(value), range: part)
        }
        // insertText 会合并旧样式，清除格式必须替换选区内的全部属性。
        guard shouldChangeText(in: range, replacementString: nil) else { return }
        storage.replaceCharacters(in: range, with: changed)
        didChangeText()
        setSelectedRange(range)
    }
}

private struct TodoTextArea: NSViewRepresentable {
    let view: NSTextView

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

struct TodoDraft {
    let id: String?
    let view = TodoTextView(frame: .zero)

    init(item: TodoItem?, text: String = "") {
        id = item?.id
        view.isRichText = true
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 5, height: 7)
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityLabel("富文本任务内容")
        let content = item?.editableText ?? NSAttributedString(string: text, attributes: TodoSpan.attributes(0))
        view.textStorage?.setAttributedString(content)
        view.setSelectedRange(NSRange(location: content.length, length: 0))
        if content.length == 0 { view.typingAttributes = TodoSpan.attributes(0) }
    }
}
