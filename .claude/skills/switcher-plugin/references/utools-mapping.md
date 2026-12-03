# uTools 插件 → 切换器插件：对照与取舍

迁移 uTools（或 Raycast、Alfred 等同类启动器）插件时读这一份。目标不是逐行翻译，而是把「用户能做的事」搬过来，把「它借助的宿主能力」换成本 App 已有的等价物，换不了的明确放弃。

## 如何读一个 uTools 插件

按这个顺序看，通常十几分钟就能掌握全貌：

1. `plugin.json`（常在 `public/` 下）：`features[].cmds` 是全部入口——关键词、`type: files`（拖入或选中文件，带 `match` 正则）、`type: regex` / `over`（文本匹配）、`type: img`、`type: window`。`main` 是界面入口，`preload` 是 Node 侧脚本。
2. `preload.js` / `preload.ts`：真正的特权代码。看它 `require` 了什么（`fs`、`path`、`child_process`、`electron`）、暴露了哪些函数给页面。
3. 搜 `utools.`：列出全部宿主接口调用，这是对照表的输入。
4. 搜 `fetch` / `axios` / `request` / `http`：列出全部网络目的地、请求头与认证方式。**逐个确认是不是官方公开接口。**
5. 页面组件（Vue / React）：只看状态机与文案——有哪些状态、每个状态显示什么、有哪些按钮。样式不用搬，统一用本 App 的主题。
6. `LICENSE` 与 `package.json`：许可证、作者、最后发布时间。

不要 `npm install`、不要运行它的构建或脚本；分析只靠读。

## 概念对照

| uTools | 切换器插件 | 说明 |
|---|---|---|
| `plugin.json` 的 `pluginName` / `description` / `logo` | `title` / `summary` / `icon`（SF Symbol 名） | 图标用系统符号，不搬位图 |
| `features[].cmds` 关键词 | `keywords`（空格分隔，中英文都放） | 首页搜索按 `title + keywords` 模糊匹配 |
| `cmds` 中 `type: regex` / `over` | `claims(query:)` | 只做字面判断，不得访问文件或网络 |
| `cmds` 中 `type: files`（拖入、选中文件直达） | `keepsPanelOpen = true` + 视图 `.onDrop` + 文件选择按钮 + 粘贴 + 搜索框粘贴路径回车 | 访达选中直达、超级面板没有等价物，不迁移 |
| `cmds` 中 `type: img`（剪贴板或截图直达） | `activate` 后读取注入的剪贴板协议：先看变更计数与类型，有图片才读内容；打开期间面板重新获得焦点时再看一次 | 进入之前不读剪贴板；应用内截图不迁移，用系统快捷键 `⌃⇧⌘4` |
| `utools.onPluginEnter({ code, type, payload })` | `activate(query:)` | `payload` 只有搜索词；此前零副作用 |
| `utools.onPluginOut` | `deactivate()`，另有 `flush()` | 进行中的任务是否继续由插件决定，写进文档。面板收起或 App 退出时插件并未「离开」，只会收到 `flush()`；要在关闭时保存内容的插件两个都要实现 |
| `utools.setSubInput` / 子输入框 | 宿主搜索框：`makeView(query:)` 的绑定 + `searchPlaceholder` + `submit(query:)` | 输入即过滤用绑定，回车动作用 `submit` |
| `utools.outPlugin` / `hideMainWindow` | 不需要 | `Esc` 与返回键由宿主处理 |
| `utools.db.*` / `dbStorage` | 凭据 → `KeychainSecretStore`；小偏好 → 注入的 `UserDefaults`（键名 `plugin.<id>.<名称>`）；业务数据 → 默认仅内存 | 不引入本地数据库。只有用户明确要求保留（如历史）时才落盘：经注入的存储协议写进 `~/Library/Application Support/claude-switcher/plugins/<id>/` 的专属文件，`700`／`600`、有上限、可删除，规则见 `SKILL.md` 第 2 步 |
| `utools.getPath('temp')` | 注入的 `tempRoot`（`live()` 里取 `FileManager.default.temporaryDirectory` 下的专属子目录） | 首次进入与清空时清理 |
| `utools.copyText` / `copyFile` / `copyImage` | 注入的剪贴板协议，真实实现用 `NSPasteboard` | 测试用内存实现 |
| `utools.shellOpenExternal` | 注入的 `opener: (URL) -> Void`，真实实现用 `NSWorkspace.shared.open` | 只打开 https 且主机可预期的链接 |
| `utools.showNotification` | 插件内 `message` + `PluginMessageBar` | 不发系统通知 |
| `utools.showOpenDialog` | 注入的 `picker`，真实实现用 `NSOpenPanel` | |
| `utools.readCurrentFolderPath` / `readCurrentBrowserUrl` | 无 | 需要辅助功能或自动化权限，不迁移 |
| `utools.redirect`（跳到别的插件） | 无 | 插件之间互不依赖 |
| `utools.ubrowser`（自动化浏览器） | 无 | 属于运行外部内容，不迁移 |
| `preload` 里的 `fs` 读写 | `FileManager` / `Data`，放在注入的后台队列执行 | 写用户文件前必须确认 |
| `preload` 里的 `child_process` | 无 | 插件不得起子进程 |
| 页面里的跨域 `fetch` | 注入的传输层协议 + `URLSession` 临时会话 | 固定主机、拒绝重定向 |
| 页面框架的响应式状态 | `ObservableObject` + `@Published` | |
| 并发池（如 p-limit） | 插件内自己的队列：`concurrency` 常量 + `pump()` 取下一个 | 应答带代次或标识，过期的丢弃 |

## 通常不搬的东西

- **绕限流与伪装手段**：伪造 `X-Forwarded-For`、随机 UA、轮换镜像域名、未公开的网页后端接口。换官方 API，否则放弃该功能。
- **自动更新、统计、反馈弹窗**：本 App 有自己的更新通道，不引入第三方上报。
- **主题与皮肤**：统一用 `ClaudeTheme`。
- **需要系统级权限的入口**：全局选中文本、访达右键、读取当前浏览器地址。
- **执行用户输入的代码**：如 JSON 工具里的 JavaScript 表达式过滤。这需要脚本引擎，属于运行时代码；换成自己解析的受限语法（路径表达式），并在文档里写明。
- **云端版的本机能力**：上游调用云 OCR、云翻译等，而系统框架能在本机做到的，换成本机实现。
- **插件间联动**。

每一项放弃都要在回复和 `docs/PLUGINS.md` 的对应小节里写明，用户才不会以为是漏做。

## 值得照搬的东西

- 状态与文案：上游在真实用户中打磨过，批量确认阈值、覆盖前的警告用语、进度分段这些直接沿用，用户迁移过来没有落差。
- 命名规则：例如文件相对名的算法、重复项如何去重。
- 边界值：并发数、单文件大小上限、支持的扩展名。

## 许可证与署名

MIT / Apache-2.0 / BSD 这类宽松许可可以迁移，在插件文件头与 `docs/PLUGINS.md` 写明「迁移自 <名称>（<链接>，<许可证>）」以及与上游的差异。本仓库是 AGPL-3.0-only：GPL 系许可兼容但要留意版本；没有许可证、或许可证禁止再分发的插件，先问用户再动手。只借鉴思路、未复制代码时同样建议署名。

## 评估结论怎么写

给用户的评估控制在几行内，先结论后理由：

> 直接兼容：不可行（依赖 Electron/Node/`utools` 接口，且会引入运行时外部代码）。
> 原生迁移：难度低–中。核心是「上传 → 取回结果」两步官方 API，加文件扫描与批量队列；一个 Swift 文件 + 约 15 个场景测试。
> 与上游的差异：改用官方 API，需要你申请免费 API Key（每月 500 张）；不迁移访达选中直达。

然后直接开始做，不必等用户逐项批准——除非存在许可证问题、需要放弃核心功能，或要引入新的权限。
