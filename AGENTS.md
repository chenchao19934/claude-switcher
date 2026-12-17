# AGENTS.md —— Agent 交接提示词

> 这份文件写给 AI Agent。用户把本项目交给你时，请按本文档执行安装与配置。
> 用户也可以直接把本文件内容粘贴给任意本地模型（Kimi Code / Cursor / Claude Code 等）作为指令。

---

## 你的任务

帮助用户在 macOS 上安装并配置「Claude 切换器」：一个带环境安检的 Claude 账号启动/切换工具。目标状态是：**用户双击桌面图标，14 项检查均已完成，硬性安全项全部通过；仅用户显式配置的非关键项可显示跳过或警告，且可以正常启动 Claude**。

## 开始之前：必须先确认的前置条件

逐项检查，缺哪项就先补哪项：

1. **macOS**（Apple Silicon 或 Intel 均可）
2. **代理客户端**已安装且代理可用，支持 Clash Verge / Shadowrocket / sing-box / ClashX / Surge 任一（TUN 可用）。Clash Verge 的配置目录应存在于 `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/`；Shadowrocket 以 VPN 配置形式存在（`scutil --nc list` 可见）
3. **Claude 桌面版** 在 `/Applications/Claude.app`
4. **python3** 可用（`python3 --version` 能输出版本号；没有则引导用户运行 `xcode-select --install`）
5. **当前出口 IP 所在国家不能是 CN**——先跑 `curl -s https://www.cloudflare.com/cdn-cgi/trace | grep loc=`，返回的 `loc` 不是 `CN` 才能继续。是 CN 就停下，让用户先把代理调好（安装程序会按出口 IP 自动锁定地区目标：国家/时区/地区格式三件套，裸连时装机会把它们锁错）

## 安装步骤

首选引导用户运行安装器（双击 `installer/安装.command`，或终端执行它）。如果安装器环境受限，按下面的手动等效步骤执行：

1. 把 `core/claude-switch.sh` 复制为 `~/.local/bin/claude-switch.sh`（可执行），把 `core/stun-probe.py` 与 `core/desktop-update.py` 放到 `~/.claude-switcher/`
2. 探测代理客户端并写进脚本顶部 `PROXY_MODE="..."`：存在 Clash Verge 配置目录 → `clash-verge`；否则 `scutil --nc list` 有 Shadowrocket VPN 配置 → `shadowrocket`；都没有则让用户在 clash-verge/shadowrocket/sing-box/clashx/surge/auto 中选择
3. Clash Verge 模式下，从 `clash-verge.yaml` 的 `proxy-groups:` 找第一个 `type: select` 的组名写进 `PROXY_GROUP="..."`（其他客户端跳过）
4. 按出口 IP 自动锁定地区目标：多源依次尝试 ipinfo.io（country/timezone）→ ipapi.co（country_code/timezone）→ ifconfig.co（country_iso/timezone）→ Cloudflare trace（loc，时区用国家默认映射），全失败时让用户在 US/JP/TW/HK/SG/GB/DE/FR/KR/AU/CA 中手动选，`FORCE=1` 按 US + America/New_York；country → `COUNTRY_TARGET`，timezone → `TZ_TARGET`，country 经映射表（US→en_US、JP→ja_JP、TW→zh_TW、HK→zh_HK、SG→en_SG、GB→en_GB、DE→de_DE、FR→fr_FR、KR→ko_KR、AU→en_AU、CA→en_CA，其余→en_US）→ `LOCALE_TARGET`，三项都写进脚本头部
5. 参照 `daemons/` 目录的模板，物化保镖与时区看门狗脚本（把 `__HOME__` / `__TZ_TARGET__` / `__PROXY_MODE__` 替换为实际值），并复制 `daemons/bodyguard-settings.py`，用 sudo 装入 **root 所有的** `/Library/Application Support/claude-switcher/`（目录和三个文件均 chown root:wheel、chmod 755，用户态不可写防提权）；`local.claude-bodyguard` / `local.tz-watchdog` 两个 LaunchDaemon 安装到 `/Library/LaunchDaemons/`（plist 的 ProgramArguments 已写死指向系统目录，直接 cp 即可）。保镖默认 `StartInterval=ThrottleInterval=10`；面板仅允许管理员授权收紧到 2–10 秒，不提供关闭或延长，不改变检测与终止条件。调用配置组件固定使用 `/usr/bin/python3 -I -B`，不得提权执行用户目录／仓库副本；旧安装缺组件需重跑安装器，普通 update 不会部署它。自动更新 `local.claude-update` 是**用户态 LaunchAgent**：plist 放 `~/Library/LaunchAgents/`，用 `launchctl bootstrap gui/$(id -u)` 注册，不走 root（模板 `daemons/local.claude-update.plist`，每 12 小时跑一次 `update --auto`）
6. 首次安装／源码安装时现场编译界面 App（需要 Xcode 命令行工具，必须带 `-target` 否则新 SDK 产物在老系统拒启动；日常正式 Release 更新使用 CI 预编译包，不需要这些编译工具）：
   ```bash
   swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" app/main.swift -o Claude切换器.app/Contents/MacOS/ClaudeSwitcher -framework SwiftUI -framework AppKit
   ```
   将 `core/desktop-update.py` 复制到 App 的 `Contents/Resources/desktop-update.py`。图标用 `assets/icon-2048.png` 经 sips 生成 iconset 再 `iconutil -c icns` 打进 `Contents/Resources/AppIcon.icns`，`Info.plist` 声明 `CFBundleIconFile`，最后 `codesign --force --deep -s -`
7. Clash Verge 模式下通过核心脚本的 `write-merge-rules` 隐藏入口生成「全局扩展脚本」(profiles/Script.js)，直接前置 `config.rules`，保留已有 main，备份并迁移 Merge.yaml 中本项目旧标记块；重启 Clash Verge 后必须验证内核 `/rules`。其他客户端提示用户自行添加 DOMAIN-SUFFIX 置顶规则
8. 时区与 IPv6（已是目标值则跳过对应命令）：`systemsetup -settimezone <TZ_TARGET>`、`networksetup -setv6off Wi-Fi`（需管理员）
9. 收尾自检：运行 `~/.local/bin/claude-switch.sh checkdetail` 确认各项状态

日常维护命令：`check`（静默总检）/ `checkdetail`（14 项逐项）/ `fix`（一键修复）/ `switch A|B|C|D`（切换账号）/ `set-region`（换国家节点后重锁地区目标）/ `set-client <mode>`（安装后更换代理客户端：clash-verge|flclash|shadowrocket|sing-box|clashx|surge|auto）/ `fingerprint`（设备指纹体检：字体地区特征/GPU/虚拟机；Canvas/WebGL 用 Web 检测页）/ `cli-info`（Claude Code CLI 只读体检：版本/安装方式/多份安装冲突，不执行卸载升级）/ `cli [args...]`（以当前桌面账号启动 Claude Code，参数原样透传；启动前审计并拒绝认证环境变量覆盖，B–D 首次使用各自登录一次，各账号历史独立）/ `cli-current`（只读输出当前槽位与映射的 CLAUDE_CONFIG_DIR 目录）/ `open-safe <url>`（一次性隔离浏览器打开 http/https 链接；代理未就绪会拒绝，窗口关闭后销毁临时 profile）/ `snapshot-export <A|B|C|D> <file>` / `snapshot-import <file> <A|B|C|D>`（macOS 加密快照导出/导入，AES-256 DMG，密码经 stdin，目标槽位非空会拒绝）/ `update [--check|--auto]` / `update-check`（自动更新：`update-check` 为只读检查入口，只下载并校验、比对配置行后报告是否为新版本，不备份不写入；旧版核心不识别该入口时会安全退出，不会误触发真实更新；`update --check` 在新版中等价；`--auto` 由用户态 LaunchAgent 每 12 小时调用、输出落 `~/.claude-switcher/update.log`；手动跑则直接打印。完整流程：读取本维护仓库正式 `releases/latest` → 下载同版本、同架构 `update.zip` 和 `SHA256SUMS-release.txt` → 校验外层 ZIP SHA256、VERSION 与内部核心三工件／守护三模板清单 → 剔除 5 个配置行比对核心与配套脚本 → 备份各工件 `.bak` → 按字面赋值行保留配置并替换核心／STUN／用户态更新组件 → 复核落盘工件的字节、常规文件类型、当前用户所有权和权限；写入或文件验证失败均回滚全部工件。终端升级不执行 `checkdetail`，不以 14 项环境状态作为准入或回滚条件，也不启动 Claude。只读检查不创建账号目录、日志或更新锁；没有正式发布时只提示，不回退 main。终端更新不改变 GUI 版本或部署 root 守护）


macOS 界面更新：新版「版本更新」页使用 App 内置的 `core/desktop-update.py`（安装／打包时复制到 `Contents/Resources/desktop-update.py`），先只读检查，再由用户确认准备、校验安装包及配置、备份替换 App／核心／STUN，替换后验证落盘工件并完成重启握手；文件验证、替换或重启确认失败回滚全部。客户端只读取当前维护仓库 `chenchao19934/claude-switcher` 的正式 `releases/latest`（非草稿、非预发布，标签 `v主版本.次版本.修订版本`），按本机 arm64／x86_64 下载同版本预编译 ZIP 与外部 SHA256 清单，验证包、版本、架构、App 签名及内部核心／守护工件。用户更新无需本机编译或 Xcode 命令行工具，Python 3 仍需可用；不得回退到 main；仅界面变化也须递增正式语义版本。两条更新路径共用 `~/.claude-switcher/.update.lock`，不清未知锁；拒绝 root 实际更新，守护模板只比对并提示。旧 GUI 需先替换一次新版引导 App，之后可在页面更新；正式签名／Widget 版本需用相同签名的专用渠道。账号、设置、代理和 root 服务不参与替换。暂存／worker／握手与回滚边界见 `docs/MACOS-UPDATES.md`。

升级与 Claude 运行安检分开：软件升级不执行 14 项环境检查，不因 TUN、出口国家或其他环境红项阻断安装或回滚；更新流程不会启动 Claude。更新成功不表示环境检查通过。切换器正常展示检查结果，通过界面启动 Claude／切换账号仍须重新完成原有严格安检，出口一致性、保镖和其他硬项边界不变。本次不改变既有 Claude 启动和账号切换路径。此规则只适用于软件升级，不替代首次安装后的环境配置与验收。

macOS 正式发布流程：维护者确定新的三段语义版本后，经当次明确授权才创建并推送 `v1.2.3` 这类标签；GitHub Actions 复用检查门，在同一标签上运行适用测试，再完成 arm64／x86_64 双架构编译打包、统一 `SHA256SUMS-release.txt`，最后一次性创建 Release。不得覆盖已有 Release；仅 GUI 变化也应递增版本。Fork 的 Actions 可能需要维护者在 GitHub 页面启用。未实际运行成功前，不得声称首个正式 Release 已发布或真实安装态更新已验收。普通修复的提交推送授权不包含打标签或发布；本机安装／更新仍遵守文末当次授权纪律。

检查设置：`get-check-config` / `set-check-config <json>` 读写 `~/.claude-switcher/checks.json`，App 齿轮与菜单栏也提供设置入口。只允许关闭 `IP一致`、`DNS`、`WebRTC`、`客户端语言`、`ASN属性`、`生态可达性`；禁用项必须真正跳过探测并显示灰色 `skip`，不能当作通过。`allowOptionalFailures` 只把这 6 项的失败降为警告。出口国家一致性、代理/TUN、Kill-Switch、保镖、账号归档安全、root 权限边界与更新 SHA256 等硬性安全项不可关闭或降级。

客户端日志与诊断：默认在 `~/Library/Logs/claude-switcher/client.log` 记录脱敏命令元数据，512 KiB 后轮转为 `client.log.1`，可用配置中的 `logging` 关闭。`export-diagnostics <file>` 与 App「导出诊断日志」生成 zip，只含客户端日志、检查设置和脱敏环境/状态摘要。不得把公网/住宅/代理 IP、Bearer/token/session/cookie、账号内容、Clash 配置、`lastip`、`iphistory` 或原始 `last-check.txt` 写入日志或诊断包。

跨身份保留（可选，默认关闭）：`~/.claude-switcher/keep-in-workspace.txt` 每行一个相对 Claude 数据目录的路径（如 `settings.json`、`skills/`），`#` 注释、空行忽略。切换时先收进 `~/.claude-switcher/keep-stage/`，还原目标账号后合并回去；绝对路径、含 `..` 和符号链接会跳过并记 WARN。文件不存在或为空时行为与未启用完全一致。只放通用配置，不要放登录态/缓存等账号专属文件。

## 插件（macOS，可选）

快捷面板内置插件框架，形态参考 uTools，详见 `docs/PLUGINS.md`。插件默认全部停用，点首页的「管理插件」图标启用（其他页面在面板底部；「检查设置」里不放插件入口）。首页始终是功能入口，首次安装、没有启用任何插件时也是：「管理插件」「检查更新」两个图标常驻，启用的插件并列其间（`PluginHost.launcher`，只有不带插件框架的隔离测试宿主才是原来的切换器首页）；停用的插件不得因此出现在首页或搜索结果里，也不得有任何读写与联网。内置的「Claude 切换器」由宿主呈现，共用启用清单，默认关闭。关闭时隐藏账号与检查搜索结果及对应菜单，不停止监测或守护。启动与呼出面板仅在启用切换器时读取本机账号状态（用户打开了默认关闭的「最近使用的应用」时，另从系统聚焦索引只读应用清单；启用了能接收图片的插件且用户没有关闭默认打开的「首页显示剪贴板里的图片」时，呼出面板另看一眼剪贴板里有没有新复制的图片，见下文），不做 14 项检查，进入「Claude 切换器」或检查详情时才检查（60 秒内不重复）；后台 10 秒轮询监测不得因此改变，启动 Claude／切换账号仍各自重新完成严格安检，不得依赖首页是否检查过。「管理插件」「AI 模型」「检查更新」是面板的全局入口，是首页上的图标：「检查更新」不列在「Claude 切换器」的常用操作里，点了才做只读的版本检查，不触发 14 项检查。呼出快捷键（「快捷呼出」）同属面板的全局设置，放在「检查更新」页，不放在「检查设置」里。现有七个工具插件，包括图片格式转换（ImageIO 与内置 WebP 编码，本机批量另存，同名自动编号，离开清空队列）、Jira 任务（Jira Cloud REST API v3，邮箱 + API Token；「最近查看」切到该筛选才读取，每页 20 条，滚动到末尾再读下一页，只放内存）、TinyPNG（Tinify 官方 API `api.tinify.com`，API Key；迁移自同名 uTools 插件，打开期间面板不因失焦收起以便拖入文件）、OCR 文字识别（系统 Vision 框架本机识别，不联网、无凭据；插件自身进入后才读取剪贴板，有图片则自动识别；启用了 AI 翻译时结果旁有「翻译」入口，点了才把识别出的文字交出，图片不离开本机）、JSON 编辑器（本机格式化／校验／路径过滤，不联网、不执行脚本；侧边栏历史在离开插件、面板收起或退出 App 时记录）、待办（按分组记录纯文字与可选富文本样式区间并保存到专属文件；「AI 生成待办」「AI 总结」经全局 AI 模型调用，只在用户点了生成之后联网）与 AI 翻译（进入或重新呼出时默认填入剪贴板新文字，可关闭，不自动发送，不覆盖编辑中的草稿。把文字翻译成所选语言，经全局 AI 模型调用，只在用户发起翻译时联网；原文与译文只放内存；首页输入「翻译 文字」「fy 文字」回车直达；形态参考 uTools 的「AI 翻译输入法」，但不把译文输入到其他应用，不申请辅助功能权限、不模拟按键）。首页图标可用方向键选择、回车打开（`PanelGrid`、`PluginHost.handleHomeKey`）：只在首页（功能入口）生效，带修饰键的按键与输入法组字期间的按键必须放行，进入插件后按键留给插件。首页的剪贴板图片提示（`PanelClipboard`、`PluginHost.panelWillShow`）由宿主完成而不是插件：只在首页是功能入口、启用了声明 `acceptsImages` 的插件、且用户没有关闭「首页显示剪贴板里的图片」时进行，先比变更计数、同一份内容只提示一次，位图只生成缩略图并只放内存，复制的图片文件只取文件名不读文件，面板收起即丢弃，不落盘、不联网；真正的识别仍在进入插件之后由插件自己完成。插件之间不直接引用，交接文字只能经宿主的 `outlet`（`PluginHost.handOff`），并且只在用户于来源插件里点了入口之后进行。全局 AI 模型（`app/plugins/AIService.swift`，面板里的「AI 模型」页）是插件共用的唯一模型通道：服务商、模型名与各插件的规则（系统提示词、输出模板，用户可改可恢复默认）存偏好，API Key 只进钥匙串（服务名 `local.claude-switcher.ai`，按服务商分条）；启动与首页不读钥匙串、不联网，只在用户点了生成、「测试连接」或「获取模型列表」时发请求；只发往内置服务商的官方地址或用户亲手填写的地址，除本机回环地址（本机模型）外一律 https，拒绝重定向；不得接入不需要 Key 的逆向接口或公共中转。首页的「最近使用的应用」（`app/plugins/RecentApps.swift`）默认关闭，只在用户打开后才查询；只读系统聚焦索引里的应用名称、路径、标识与上次使用时间，不写文件、不联网，打开应用交给系统；Claude 桌面版（文件名为 Claude 或标识以 `com.anthropic.` 开头）不得出现在清单与搜索结果里，它只能经切换器的安检启动。边界不得放宽：插件不得依赖 `VM`、核心脚本、账号目录或守护进程，不得启动子进程；进入插件前不得读取凭据、访问钥匙串、访问文件或联网（插件自身也不得在进入前读取剪贴板；首页的剪贴板图片提示只能由宿主按上述条件完成，不得扩大为读取文件、落盘或联网）；不得写客户端日志与诊断包；凭据只进钥匙串或由用户以环境变量自管；业务数据默认只放内存，确需跨次保留时只能写该插件在 `~/Library/Application Support/claude-switcher/plugins/<插件 id>/` 下的专属文件（目录 700、文件 600、原子写入、有条数与体积上限、界面内可逐条删除与清空，不得写进 `~/.claude-switcher/`，不得存凭据），目前有 JSON 编辑器的 `plugins/json/history.json` 与待办的 `plugins/todo/todos.json`；只向用户填写的 https 站点或该插件写死的官方主机发请求并拒绝重定向，需要调用 AI 模型的插件一律经全局 AI 模型发请求（`usesAI`、登记规则、`ai.complete`），不自带服务商、密钥与模型请求代码，不得使用未公开接口或伪造来源 IP／请求头绕过限流；能用系统框架在本机完成的功能不接三方云接口；只处理用户亲手交给插件的文件，覆盖或删除前须在界面内二次确认；不加载运行时外部代码。不能直接安装 uTools／Raycast 等第三方插件（依赖 Electron／Node，且等于运行外部代码），需要其功能时按 `.claude/skills/switcher-plugin/SKILL.md` 的流程原生迁移；迁移或新增插件、改动 `app/plugins/` 前先读该 skill。新增插件须在 `PluginHost.live()` 登记，并把源文件加入 `scripts/gen-sums.sh`、`scripts/package-macos.sh` 与 `tests/test_installer_version.py` 的清单后重新生成 `SHA256SUMS`。隔离回归：`python3 -B -m unittest tests.test_plugin_model -v`；假数据预览：`bash scripts/dev-macos.sh run --plugins`。真实 Jira 连接、真实 Tinify 压缩、钥匙串读写、访达拖放与文件选择面板，OCR 不经首页提示直接点开时的剪贴板流程与面板焦点行为，JSON 编辑器在真实面板里的输入／粘贴／撤销与收起、退出时的历史记录，待办在真实面板里的操作与真实文件读写，AI 翻译已验收的那一家之外的真实 AI 服务商调用（含各家 Key、模型列表与本机 Ollama）及待办两条规则在真实模型上的输出，真实聚焦索引查询与真实启动应用，首页方向键在搜索框有文字时与光标的配合及选中项的滚动跟随，首页对访达复制的图片文件的提示，AI 翻译在其他服务商上的结果、`⌘↩` 与真实剪贴板写入，以及已安装 App 中首页入口与延后检查的表现，均尚未做真机验收，不得宣称已验收。已做真机验收的只有维护者 2026-12-11 在本机已安装的 App 上手动确认的三项：首页方向键与回车（含中文输入法组字期间放行）、截图进剪贴板后首页提示并回车直达 OCR 识别、从 OCR 点「翻译」得到译文与首页 `fy 文字` 直达（用的是当时配置的那一家服务商）；范围以 `docs/PLUGINS.md`「验收状态」为准，不得外推到其他项。

## 独立代理诊断

`bash core/claude-switch.sh diagnose-proxy --config /path/to/private-proxy.json` 只验证明确指定代理到 Claude 网页/API 的无认证传输，详见 README。它可直接从仓库运行，不适用上述安装/启动前置条件，不启动或关闭应用，不创建账号状态、不修改系统设置。输出 JSON；401/403 分别标注认证或访问状态，传输到达不等于账号可用、启动许可或防泄漏通过。不要为运行诊断先安装后台或改 TUN/时区。

隔离回归：`python3 -m unittest discover -s tests -v`。测试使用本机假 curl 和隔离 HOME，不使用真实登录资料或代理。

## 验收标准（全部满足才算装完）

- 终端执行 `~/.local/bin/claude-switch.sh checkdetail` 输出完整 14 行；硬性安全项全部 `=ok`，非关键项只能是 `=ok`、既有警告，或用户显式配置的 `=skip`/降级警告
- 双击桌面 App，从「管理插件」启用并打开「Claude 切换器」，无红色硬性安全项，能正常启动 Claude；灰色 `skip` 不得当成绿色通过
- `launchctl print system/local.claude-bodyguard`、`system/local.tz-watchdog` 与 `gui/$(id -u)/local.claude-update` 均能查到（服务已注册）
- `/Library/Application Support/claude-switcher/` 下两个守护脚本属 root:wheel、权限 755，当前用户不可写
- 切换一次账号 B 再切回 A，A 的登录态完好

## 排障手册（以下全是实战中踩过的坑，按症状直接查）

| 症状 | 根因 | 处理 |
|---|---|---|
| TUN 网卡消失、出口变回国内 | **Clash Verge 更新/异常重启会把 `enable_tun_mode` 重置为 false**（生产环境已发生 4 次） | 退出 App → 改 `verge.yaml` 为 true → 重启 App。切换器的一键修复已内置此逻辑 |
| 时区总是自己变回去 | macOS 自动时区或未知程序改动（生产环境已抓 8 次） | 看门狗会自动回滚；查 `~/Library/Logs/tz-watchdog.log` 留痕 |
| 检查结果显示 0/11、数据为空 | 中文日志被 `cut -c` 按字节截断产生非法 UTF-8，Swift 严格解码整体失败 | 脚本必须 `export LC_ALL=en_US.UTF-8`；界面端用容错解码 `String(decoding:as:)` |
| 修改 App 后界面没变化 | 菜单栏版本关闭窗口仅隐藏；`pkill` 匹配中文路径还可能因 Unicode NFD 编码失配而静默失败 | 先从盾牌菜单选「退出 Claude 切换器」，再替换 App；开发排障也可按进程名退出测试实例。不要把关窗改回退出，以免破坏菜单栏驻留 |
| headless Chrome 做 WebRTC 检测无结果 | headless 模式 ICE 子系统不产出候选 | 不要走浏览器路线，用本项目的纯 Python STUN 探针 |
| 代理节点报错但流量没泄漏 | 节点被重置时隧道内请求失败≠泄漏；Fail-Closed 下流量只断不绕 | 换线路即可 |
| 切换账号报「存在待恢复快照，拒绝覆盖」 | 上次归档被中断，`~/.claude-switcher/accounts/<账号>.new` 或 `.previous` 残留（可能是唯一副本） | 先确认 `<账号>/` 是否完整；若有 `.previous` 且正式目录缺失，用它恢复；确认无价值后再删除 `.new`/`.previous` 重试 |
| 规则置顶显示「未生效」/检查提示运行规则未验证 | Clash 处于 global 模式时规则本不生效(正常);rule 模式下多为 Script.js 未启用、代理组不存在或控制 socket 失效 | 全局模式无需处理;rule 模式先确认全局扩展脚本启用与代理组名,再跑 `fix`;控制接口失联时会自动回退服务 socket |
| WebRTC 检测失败但 TUN 正常 | STUN 被国内直连规则匹配、全局脚本未启用、代理组或节点 UDP 能力不符 | Clash Verge 运行 `fix` 写入全局 Script.js；FlClash 运行 `fix` 备份并在当前 Profile 事务写入域名与 UDP 3478/5349/19302 规则，重启验证，失败回滚。默认 proxy；`WEBRTC_POLICY=reject claude-switch.sh fix` 可切换并持久化拒绝策略（影响部分通话）。不要再向全局 Merge.yaml 手写 prepend-rules，不要把无 STUN 响应视为零暴露 |
| 安装器未能识别出口国家 | 只探测 ipinfo.io，代理规则判直连/被墙/限流时国家为空直接退出 | 已改为 ipinfo → ipapi → ifconfig → Cloudflare trace 多源自动兜底；仍失败时检查代理规则是否把这些域名判直连，或 `FORCE=1` + 手动选地区 |
| Windows 地区检查误红（非美国用户） | `$LOCALE_TARGET` 与系统「区域格式」不一致；旧版曾写死 `en-US` | 运行 `claude-switch.ps1 set-region`；或在「设置 → 时间和语言 → 语言和区域 → 区域格式」中改成目标 locale，并确认 `$LOCALE_TARGET` |
| 切换账号后对方看到"新设备" | 正常：快照隔离意味着每个账号有独立设备指纹，这正是设计目标 | 无需处理 |
| 切换后某些文件没过去／不该过去 | 跨身份保留默认关闭，只复制 `~/.claude-switcher/keep-in-workspace.txt` 中列出的相对路径；绝对路径、含 `..`、符号链接会被跳过 | 对照该文件与 `~/Library/Logs/claude-switch.log` 的 WARN；只保留通用配置，不要把登录态/缓存列进去 |
| `cli` 启动报「检测到认证环境变量…已拒绝启动」 | shell 配置了 `ANTHROPIC_API_KEY`/`ANTHROPIC_AUTH_TOKEN` 等覆盖，切换器无法保证账号隔离 | 取消对应变量后再用 `claude-switch.sh cli` 启动；不要为绕过而改代码放宽，认证覆盖本来就不属于按目录隔离模型 |
| 切到 B/C/D 后第一次用 `cli` 要求登录 | 预期行为：B–D 各自使用 `~/.claude-switcher/cli-accounts/<槽位>/` 独立目录，首次各登录一次 | 在弹出的 CLI 里完成登录即可；可用官方 `claude auth status` 自查，切换器不读取凭据自动断言；登录过期后仍可能需重新认证 |

## 安全红线（Agent 必须遵守）

1. **绝不在出口国家与目标不一致时启动 Claude**——任何时候先验 cloudflare trace 的 `loc` 与脚本头部 `COUNTRY_TARGET` 一致；换了国家节点先跑 `claude-switch.sh set-region` 再启动
2. 切换账号前必须先完全退出 Claude 进程，并等待安装用户的全部 Claude Code CLI 进程退出（TERM 后最多 10 秒）；CLI 未退出时切换必须中止，桌面数据与当前指针保持不变
3. 不要在日志、文档、Issue 里暴露用户的住宅/代理 IP 与任何凭据
4. 不要改动 `~/.claude-switcher/accounts/` 下的存档结构
5. **维护纪律**：`core/`、`daemons/`、`installer/` 下任何文件改动后，提交前必须运行 `scripts/gen-sums.sh` 重新生成根目录 `SHA256SUMS` 并同提交——CI 打包前校验该清单；正式更新包另带核心／守护工件内部清单，Release 统一清单校验整个 ZIP，任一不一致均应中止
6. **守护进程脚本只在 root 目录**：`/Library/Application Support/claude-switcher/` 下的保镖/看门狗属 root:wheel，任何功能都不要改回写 `~/.local/bin/` 下的同名脚本（用户可写=提权面）；需要变更时引导用户重跑安装器

## 问题修复决策规则（Agent 必须遵守）

接到反馈时，**先判断这是「用户个例」还是「所有用户都会遇到的普遍问题」，再决定改不改产品**：

1. **用户个例**：只与对方的节点、分流规则、系统设置、操作顺序、第三方软件冲突有关，默认配置下无法复现 → 只给排查步骤与用户侧修复方案（改配置、换节点、重装、更新），不轻易改产品代码。
2. **普遍问题**：默认安装/升级路径、平台兼容性、安装器健壮性、数据安全、竞态、官方客户端行为变化等，任何用户都可能遇到 → 应当修复；修复要向后兼容，附回归测试，并说明影响面与回滚方式。
3. **先复现再定性**：能在隔离环境复现或找到证据（日志、API 返回、上游 issue）才算普遍问题；无法复现先按个例处理并记录，除非有明确证据表明影响所有用户。
4. **修复前先说清根因与范围**：向维护者说明「问题是什么、影响谁、为什么这样修、怎么验证」；破坏性/高风险改动仍需维护者确认后再执行。
5. **不为修个例牺牲安全不变量**：不能为了让某个环境通过而放宽出口一致性、Kill-Switch、root 权限边界或供应链校验。
6. **发布前检查**：测试全过、文档与 SHA256SUMS 同步、回滚路径明确；无法真机验证的平台必须如实标注。

## Windows 版（windows/ 目录, Beta）

Windows 用户请使用 `windows/` 下的 PowerShell 版本。关键差异与注意事项：

- **文件编码**：所有 `.ps1` 文件必须保持 **UTF-8 with BOM**（Windows PowerShell 5.1 无 BOM 会把中文读成乱码）。编辑后若中文变乱码，重新加 BOM。
- **时区 ID 体系不同**：Windows 用 `Eastern Standard Time` 这类 ID，核心脚本的 `ConvertTo-WindowsTimeZone` 负责把 IANA 时区（America/New_York）映射过去，`install.ps1` 保留同映射的副本。
- **地区自适应**：安装器按国家写入 `$COUNTRY_TARGET` / `$TZ_TARGET` / `$LOCALE_TARGET`；换节点后运行 `set-region` 重新探测出口（ipinfo → ipapi → ifconfig → Cloudflare trace），更新三个目标、通过一次 UAC 设置时区、用用户级 `Set-Culture` 设置地区格式；出口 CN 拒绝。`地区` 检查比较 `CurrentCulture.Name` 与 `$LOCALE_TARGET`，不再写死 `en-US`。
- **权限模型**：`install.ps1` 需要管理员运行（注册计划任务/锁时区/关 IPv6）；日常使用中「一键修复」通过 `Start-Process -Verb RunAs` 触发 UAC 弹窗。
- **保镖实现**：用计划任务（AtLogOn 触发）启动隐藏 PowerShell 常驻进程，10 秒巡检，与 Mac 版行为一致。
- **robocopy 退出码**：0-7 都是成功，8+ 才是失败——判断切换成败时不要按常规退出码判断。
- **切换写入顺序**：先复制到 `accounts\<槽位>.new`，复制成功后才改名提交，旧快照暂存为 `.previous`。同盘时，载入暂存与换位备份放在 `%USERPROFILE%\.claude-switcher\staging\Claude.new` / `Claude.old`，避免 `%APPDATA%` 同时出现多个 Claude 数据目录；重定向到不同盘时回退 `%APPDATA%\Claude.new` / `Claude.old` 以避免跨卷改名。数据与 `current.txt` 先一起提交，再清理旧目录。预先存在的不明残留一律拒绝覆盖、绝不自动删除；仅 `staging\cleanup.json` 能证明路径与当前账号归属的 `Claude.old` 可在下次切换前重试清理。隔离回归：`powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows-switch-integration.ps1`（临时目录 + 打桩进程，不需要真机账号）。
- **账号数据目录**：传统 EXE 版为 `%APPDATA%\Claude`；旧目录不存在时自动发现 MSIX/Appx 的 `%LOCALAPPDATA%\Claude-Data\<PackageFamilyName>`（不是 macOS 的 `~/Library/Application Support/Claude`）。WPF 与 `status` 均支持 A–D、快照大小和日期；切换前必须重新完成审计。`keep-in-workspace.txt` 的语义与 macOS 相同，但 Windows 还需拒绝重解析点。
- **代理客户端**：支持 `clash-verge` / `flclash` / `sing-box` / `clashx` / `surge` / `wireguard` / `other` / `auto`。`set-client` 同时更新核心脚本与 `proxy-mode.txt`，保镖每轮重新读取该文件；不要套用 macOS 的 root 守护同步方式。
- **工具与快照**：`fingerprint`、`cli-info`、`open-safe`、`diagnose-proxy` 均已提供 Windows 实现。`snapshot-export` / `snapshot-import` 使用流式 `.csnap`（PBKDF2-HMAC-SHA256 200,000 轮、AES-256-CBC、HMAC-SHA256），不与 macOS DMG 兼容；密码仅经 stdin，先认证再解压，目标槽位非空或包路径越界必须拒绝。隔离回归另有 `tests\windows-snapshot-integration.ps1`。
- **检查设置与日志**：与 macOS 使用相同的 6 项非关键检查白名单和 `allowOptionalFailures` 边界；配置在 `%USERPROFILE%\.claude-switcher\checks.json`，脱敏日志在 `%USERPROFILE%\.claude-switcher\logs\client.log`，512 KiB 轮转。WPF 设置窗口和 `export-diagnostics` 可导出脱敏诊断 zip，不得包含账号、IP、凭据、Clash 配置或原始检查详情。独立代理诊断不得创建账号状态或写客户端日志。
- **已知限制**：新 WPF、FlClash、隔离浏览器、代理诊断、加密快照、安装与更新流程尚未做 Windows 真机验收，静态/XAML 测试不能冒充真机测试；Clash Verge 的 TUN 开关被更新重置后在 Windows 端需手动重开。
- **自动更新**：启动时静默检查 GitHub 最新 Release，有新版显示提示条；一键更新会下载 zip、校验 SHA256、备份并替换用户目录脚本、重启保镖任务和界面，失败自动回滚，不需要管理员。发布 zip 根必须带 `VERSION`（`release.yml` 已写入），安装后落到 `%USERPROFILE%\.claude-switcher\version.txt`。
- **Clash 规则**：一键修复先识别 Clash 模式（Mihomo API `/configs`，失败回退 `clash-verge.yaml`/`config.yaml`/`verge.yaml` 的 `mode:`）。全局/直连模式不写规则，仅清理旧 Merge；规则模式只写 `profiles\Script.js` 托管块，重启后用内核 `/rules` 验证前 16 条，失败回滚。安装器不再写 `Merge.yaml`，旧 `prepend-rules`/`---` 会被清理并备份。控制接口地址从 `clash-verge.yaml` → `config.yaml` → `verge.yaml` 依次查找（不支持 unix socket）；「规则置顶」告警括号里会带原因（未配置/拒绝连接/鉴权失败/超时），只读排查用 `rules-status`。
- SmartScreen 首次运行拦截属正常现象（未签名脚本），引导用户「更多信息 → 仍要运行」。

## Linux 版（linux/ 目录, Beta）

Linux 用户使用 `linux/` 下的 bash 版本。**开始之前必须先理解最大的前提差异**：

- **Claude 官方没有 Linux 桌面版**——使用形态是「网页版(浏览器) + Claude Code CLI」。因此：
  - 账号切换切换的是**浏览器配置目录**（`~/.config/google-chrome` 或 `~/.config/chromium`），即切换 Web 登录态；切换前必须完全退出浏览器
  - 保镖只终止 `claude` CLI 进程，**不要让它去杀浏览器**（网页端保护交给 TUN + 置顶规则）
- **多客户端**：`PROXY_MODE` 支持 clash-verge / mihomo / sing-box / v2raya / nekobox / hiddify / wireguard / other / auto；非 Clash 客户端不做配置改写，只做 fake-ip 行为检测并提示用户自行加 DOMAIN-SUFFIX 规则；`wireguard` / `other` 为通用虚拟网卡启发式判定
- **地区自适应**：`COUNTRY_TARGET` / `TZ_TARGET` / `LOCALE_TARGET` 由安装器按出口自动写入；`CN` 出口拒绝安装；换国家节点后手动改这三个值（Linux 版暂无 `set-region` 命令）
- **常驻服务**：systemd 用户单元（`~/.config/systemd/user/`，免 sudo、登录自启）
- **系统设置**：时区用 `timedatectl set-timezone`（sudo）；IPv6 用 `sysctl -w net.ipv6.conf.all.disable_ipv6=1` + `/etc/sysctl.d/` 持久化
- **DNS 查询工具**：`dig` → `nslookup` → `getent` 逐级回退（部分发行版默认无 dig，脚本已内置回退，勿改成 dig 硬依赖）
- **界面**：无 GUI，终端菜单（`claude-switch menu`）+ CLI 参数
- **发行版差异**：安装器不区分发行版，但依赖 systemd；非 systemd 发行版（如 Alpine/void 部分配置）需要手工替代保镖常驻方式
- 配置目录路径：Clash Verge Linux 版配置在 `~/.config/io.github.clash-verge-rev.clash-verge-rev/`（脚本已兼容两种常见路径）

## 文件索引

- 核心逻辑：`core/claude-switch.sh`（安检/切换/修复全在这一个文件）
- 泄漏探针：`core/stun-probe.py`
- 界面：`app/main.swift`（SwiftUI 快捷面板、菜单栏与模型；配色集中在 `ClaudeTheme`，对齐 uTools：中性灰底、扁平、单一强调色，强调色只用于当前选中与主要按钮）
- 插件：`app/plugins/`（`PluginHost.swift` 插件框架 / `JiraPlugin.swift` Jira 任务 / `TinyPNGPlugin.swift` TinyPNG / `ImageConvertPlugin.swift` 图片格式转换 / `OCRPlugin.swift` OCR 文字识别 / `JSONEditorPlugin.swift` JSON 编辑器 / `TodoPlugin.swift` 待办 / `TranslatePlugin.swift` AI 翻译 / `AIService.swift` 插件共用的全局 AI 模型 / `RecentApps.swift` 首页最近使用的应用；各处编译命令按 `app/plugins/*.swift` 通配）
- 插件迁移与开发流程：`.claude/skills/switcher-plugin/`（`SKILL.md` 主流程 / `references/utools-mapping.md` uTools 对照 / `references/plugin-template.md` 代码模板）
- 守护进程模板：`daemons/`
- 安装器：`installer/`
- Windows 版：`windows/`（核心 `claude-switch.ps1` / 界面 `SwitcherUI.ps1` / 安装器 `install.ps1` / 保镖 `claude-bodyguard.ps1`）
- Linux 版：`linux/`（核心 `claude-switch.sh` / 保镖 `claude-bodyguard.sh` / 安装器 `install.sh`）
- Web 版：`docs/` 下的 index.html/app.js/style.css（纯静态环境检测页，GitHub Pages 从 docs/ 发布）

## 维护者本机纪律（Agent 必须遵守）

**除非维护者在当次对话中明确要求，否则不得更新/部署维护者本机的已安装版本。** 具体包括：

- 不得覆盖 `~/.local/bin/claude-switch.sh`、`~/.local/bin/local.claude-*.plist`
- 不得重新编译或替换桌面 App（`~/Desktop/Claude切换器.app`）
- 不得改动 `/Library/Application Support/claude-switcher/`、`/Library/LaunchDaemons/local.claude-*`、`~/Library/LaunchAgents/local.claude-*`
- 不得触发本机 `update`、不得执行安装器/卸载器

日常开发默认流程：**只修改仓库文件 → 验证（本地只跑不影响安装态的测试/静态检查）→ 提交推送**。维护者已持续授权：每次修复完成并通过适用验证后，可直接提交并推送 `main`，无需逐次确认；推送前仍需 `git fetch origin main` 核对远端，不得覆盖他人工作，也不得提交故意保留的未跟踪交接文档。Issue 回复后可直接关闭，无需逐次确认；已修复的标记为完成，信息不足或不打算继续处理的应选择相应关闭原因，不得伪装成已修复。需要真机验证时，先询问维护者是否允许在本机部署。打 tag、发布 Release、执行安装器/更新器或修改真实账号与代理配置，仍须逐次明确授权。
