# OhMyWx 开发日志

> 记录开发中遇到的问题、根因、解法与决策，供后续排查参考。倒序排列（最新在上）。

---

## 2026-12-17

### 修复：空机安装报 `cp: .../wx-cli and .../wx-cli are identical (not copied)`

- **根因**：`setup_ohmywx.sh` 把暂存文件直接拷进 `~/Library/Application Support/wx-cli/`，而 `install_wxcli.sh` 的安装目标 `BIN` 也是同目录下的 `wx-cli`，`cp` 同文件返回非零退出码，触发 `set -e` 中断。
- **修复**：`setup_ohmywx.sh` 的暂存目录改为 `~/Library/Application Support/wx-cli/installer/`，`install_wxcli.sh` 拷贝前增加 `[ ! "$SRC_BIN" -ef "$BIN" ]` 同文件判断。

### 修复：空机安装顺序错误与 `wxkey` 抓不到密钥（改用 `cryptor_hook.py` 自研管线）

- **根因 1（顺序）**：原流程第 2 步就启动 `wx-cli` 并等待健康检查，但空机第 3 步才抓密钥，`wx-cli` 启动时报 `error: no key for account ...` 直接退出（plist `KeepAlive=false` 不会自动重试），导致第 3 步永远执行不到。
- **根因 2（`wxkey` 兼容性）**：实测微信 4.2.1 / 4.1.13 下 `wxkey bootstrap` 走 `pbkdf-early` 分支，影子微信内存中命中的 PBKDF 盐值与官方库目录全部不匹配（`matching_db_salt_calls=0`），等 5 分钟后失败。根因是 `wxkey` 的影子容器未同步官方 `Documents`，且它输出的 `~/.config/wxcli/config.json` 是给 `wechat-cli` 用的格式，与 `wx-cli` 的 `keys.toml` 不通用。
- **修复**：`install_wxcli.sh` 支持 `SKIP_HEALTH_CHECK=1`（先装服务并弹出 FDA 授权页，不阻塞等待）；`setup_ohmywx.sh` 移除 `wxkey` 依赖，改为直接 `cp -R` + `codesign --sign -` 创建 `WeChat-shadow.app`（无需管理员密码），再调用 App 同款已验证的 `recapture_keys.sh` + `cryptor_hook.py`（先 rsync 克隆官方 `Documents` 到影子沙盒真实路径，再 hook `CCCryptor`/`CCHmac` 并用库首页 HMAC 校验密钥），直接生成原生 `keys.toml`；第 4 步 `launchctl kickstart -k` 重启服务并等待健康检查。DMG 同步移除 `wxkey` 二进制，日志提示路径修正为 macOS 实际的 `~/Library/Logs/wx-cli/server/stderr.log`。

- **macOS bash 3.2 中文全角括号坑**：`recapture_keys.sh` 中 `"${SHADOW_DOCS}.bak-$TS（…）"` 在系统自带 bash 3.2（非 UTF-8 locale）下会把全角括号并入变量名，报 `TS?: unbound variable`。所有 `$VAR` 后紧跟中文/全角符号的写法统一改为 `${VAR}`。

- **影子进程残留顶掉官方微信**：`cryptor_hook.py` 结束时调用的是 `process.Detach()`，影子微信仍在后台运行；而 `recapture_keys.sh` 在 `SKIP_SERVER_RESTART=1` 时提前 `exit 0` 漏掉了 `pkill`，导致官方微信登录后因同设备身份冲突报「运行错误」。已改为写完 `keys.toml` 后无条件 `pkill -f "wx-mcp/WeChat-shadow.app"`，再按参数决定是否重启 server。
- **自动安装 App 并去隔离**：`setup_ohmywx.sh` 第 4 步服务就绪后自动 `ditto` `OhMyWx.app` 到 `/Applications`（旧版移入废纸篓）并 `xattr -dr com.apple.quarantine`，避免用户手动拖入后触发 Gatekeeper「Apple无法验证 OhMyWx」拦截。

### 优化：完全磁盘访问授权改为「Finder 选中 + 拖入列表」

- **痛点**：`~/Library` 默认隐藏，在「完全磁盘访问权限」`+` 面板里粘贴 `~/...` 路径经常不展开，用户选不中 `wx-cli` 二进制。
- **修正**：`install_wxcli.sh` 安装完成后自动 `open -R "$BIN"`（Finder 选中 wx-cli）并打开完全磁盘访问设置页，直接拖入列表即可；App「通用 → 微信密钥」卡与 `promptFullDiskAccess()` 原先把授权目标错指向 `OhMyWx.app`（解耦后读取微信库的是后台 `wx-cli`），已改为指向 `CLI_BIN.path` 并提供「选中 wx-cli 并打开授权页」按钮。
- **DMG 命名**：调试期产物改为 `dist/OhMyWx-YYYYMMDD-HHMMSS.dmg` 避免新旧包混淆（挂载卷名仍为 `OhMyWx`）；`notarize.sh` 默认取 `dist/` 下最新的时间戳 DMG。

### 新增：空 Mac 一键安装脚本（免 Homebrew / 免第三方 pip）

- **目标环境**：仅 Apple Silicon + 自签名证书，目标为空 Mac（无 Homebrew、无 CLT、未装微信）。
- **依赖核对**：`wx-assistant.py` 与 `cryptor_hook.py` 均只用 Python 标准库；`wx-cli` 仅链接系统库；唯一外部依赖为微信 4.x 与 Xcode 命令行工具（`/usr/bin/python3` + `lldb`）。
- **实现**：新增 `ohmywx/setup_ohmywx.sh`（检查 arm64/微信/CLT，缺 CLT 自动弹 `xcode-select --install` → 调 `install_wxcli.sh` → 缺影子微信时自动运行 `wxkey bootstrap`）；`build_app.sh` 将 `wxkey` 二进制与 MIT LICENSE 一并打入 DMG，根目录提供可双击的「安装 OhMyWx.command」、完整 `安装指南.md` 及终端兜底命令。`notarize.sh` 同步重签 `wxkey`。已在本机实测脚本通过。
- **空机实测踩坑（`Killed: 9` /「Apple无法验证 install_wxcli.sh」）**：在无自签名证书、未公证的空 Mac 上，任何**直接从 DMG 执行文件**的行为都会被 Gatekeeper 拦截——执行二进制直接 `SIGKILL`（`Killed: 9`）；用 `bash setup_ohmywx.sh` 虽然主脚本能按文本读取运行，但内部 `"$DIR/install_wxcli.sh"` 直接 exec 子脚本同样会弹「无法验证是否包含恶意软件」或 `Killed: 9`。修复：`setup_ohmywx.sh` 启动时先把 `install_wxcli.sh`、`wx-cli`、`wxkey` 整体拷到 `~/Library/Application Support/wx-cli/`，统一去隔离并对二进制 ad-hoc 重签，之后只执行本地副本。

### 修复：安装包与换机部署脚本三处问题

- **`recapture_keys.sh` 换机必失败**：`WXCLI` 仍指向 App 包内 `Resources/wx-cli`（已改为独立服务路径 `~/Library/Application Support/wx-cli/wx-cli`）；`rsync` 引用了未定义的 `$OFFICIAL_DOCS`（在 `set -u` 下直接退出），补回 `~/Library/Containers/com.tencent.xinWeChat/Data/Documents`。
- **`install_wxcli.sh` 证书名不匹配与隔离属性**：脚本检查 `"OhMyWx Dev"` 而实际签名证书为 `"WeChatDesk Dev"`，改为按序匹配；拷贝自 DMG 的二进制自动 `xattr -d com.apple.quarantine`，避免未公证包被 Gatekeeper 拦截。
- **`notarize.sh` 公证顺序错误**：原脚本重签 App 后直接提交旧 DMG 公证；改为重签 App + wx-cli → 重打 DMG → 公证 DMG → 装订并 `spctl` 校验。
- **README 补全前置条件**：补充 Apple Silicon 架构、微信 4.x 数据目录、Xcode CLT（`/usr/bin/python3` + LLDB）、未公证应用「仍要打开」入口及 `wxkey bootstrap` 影子微信前置步骤。

### 修复：首次进入设置页白屏；Dashboard 原消息改为简短摘要

- **设置页白屏根因**：`stack` 宽度已由 `formCap`（≤720）与 `formFill`（=视口宽−80）限制为 720，但 `pinFormWidthOnce` 又给卡片加了 `v.width == stack.width - settingsFormW(720)`，导致卡片实际宽度恒为 0，文字被压成竖排溢出，滚动区只露出 `NSClipView` 默认白底。
- **修复**：卡片宽度约束改为直接等于 `stack.widthAnchor`（不再减 720）；`scroll.contentView`（`FlippedClipView`）关闭 `drawsBackground`，让滚动区透出与顶栏一致的玻璃材质。实测首次进入设置页卡片宽度恢复为 720（内容 682），布局与居中正常。
- **Dashboard 原消息摘要**：新增 `brief_message_preview`（`wx-assistant.py`）与 `briefSourcePreview`（`main.swift`）。图片、表情、视频、语音、位置统一省略为 `[图片]` / `[表情]` 等占位；XML 消息剥离标签并截断至 120 字；启动加载旧 `pending-items.json` 时自动清洗回写。聊天中栏与右栏分析仍保留完整原文。

### 优化：Dashboard 左卡改为「消息回复」并支持时间筛选；建议回复只保留 1 条

- **需求**：Dashboard 原「消息待办」卡改为「消息回复」，移除「全部 / 回复 / 日程 / 待办」类型切换，只展示待回复建议，并增加「最近3天 / 最近一个月 / 最近3个月」时间范围过滤（默认最近3天）；卡片右上角按钮精简为「去处理 →」。Dashboard 左侧导航移除与主区重复的「待确认 / 日程提醒 / 消息回复」，欢迎区右侧移除「处理待确认」，仅保留「进入消息中心」单一入口。建议回复生成条数统一改为 1 条（`generate_suggestions(n=1)`），提示词示例在 `n=1` 时也只给 1 条示例，避免模型照旧示例输出多条。
- **实现**：过滤基于 `pendingItems` 中 `suggestion` 的 `createdAt`（按自然月/天计算截止时间，按时间倒序排列）；每条展示会话名、触发原消息与生成时间，点击跳转对应会话。
- **验证**：无头 Chrome 注入跨 1 天 / 10 天 / 40 天三条建议，3 天与 3 个月切换过滤准确；`:9300/api/suggest` 实测返回 1 条候选。

### 修复：识别群聊中的公众号文章链接与视频号消息

- **根因**：
  1. Swift 气泡与左栏预览对所有 `type == 49` 的消息直接用静态 `TYPE_LABEL[49]`（`[小程序/链接]`）覆盖了 `m.text`，把 `wx-cli` 已解析出的链接标题和视频号信息全部吞掉；且 `•••` 操作菜单只对文本/图片/文件开放，链接与视频号无法触发 AI 分析。
  2. Python 侧 `format_message_text` 对链接只取标题，对视频号拿到的是「当前版本不支持展示该内容，请升级至最新版本」，未解析 `ChannelVideo.raw_xml` 中的 `<finderFeed>`，也未读取公众号文章正文。
- **修复**：
  1. Swift：新增 `ShareCard` 与 `parseShareCard(from:)`，从 `content.Link` 提取标题/摘要/URL，从 `content.ChannelVideo.raw_xml` 的 `<finderFeed>` 提取作者、完整文案、封面图与时长。新增 `MessageShareView` 卡片：链接卡片点击在浏览器打开原文；视频号卡片展示封面与文案摘要，点击弹出完整文案并支持复制。链接/视频号消息支持 `•••` 菜单的回复、日程、待办、总结与打开/复制；左栏预览显示 `[链接] 标题` / `[视频号] 标题`，会话种子摘要中的「当前版本不支持展示该内容」降级为 `[视频号]`。
  2. Python：`wx-assistant.py` 新增 `share_message_info`、`_parse_finder_feed` 与公众号正文抓取 `_WeChatArticleParser`（只读公开链接，提取 `js_content` 纯文本，按 `server_id` 缓存到 `~/.config/wx-assistant/link_cache/`，批量并发抓取且失败 30 分钟内不重试）。`format_message_text`、单条消息分析 `resolve_single_text`、建议回复来源 `_source_message_dict` 与自动日程识别均已接入，让 AI 基于文章正文和视频号真实文案做总结、提取待办与日程。
- **验证**：真实群消息中 3 篇公众号文章正文全部抓取成功并写入缓存，视频号提取出作者、12分11秒时长与完整文案；App 重新构建重启后，中栏链接/视频号卡片与封面正常渲染，左栏预览正常。

### 优化：Dashboard 接入真实待办与日程数据，精简演示卡片

- **卡片调整**：移除 Dashboard 上的「智能功能」「AI 提醒」「本周处理目标」三张静态演示卡片，保留「消息待办」与「日程提醒」双栏布局；页脚与欢迎语去掉演示数据，改为展示真实待确认统计与当前日期。
- **数据通道**：Dashboard（`WKWebView`）通过 `WKScriptMessageHandler` 与原生双向通信，不经过 HTTP。原生 `FloatPanel` 在 `savePendingItems()` / 日历写入结果时触发回调，`Workbench.refreshDashboardData()` 将内存中的 `pendingItems`、待办优先级（`session-analysis.json`）、已写入日程（`reminders.json`）和最近会话序列化后注入 `window.updateDashboardData(...)`；WebView 加载完成与切回 Dashboard 时也会主动拉取。
- **交互闭环**：
  - 「消息待办」汇总真实的回复建议、待确认日程和待办事项，支持按类型筛选、今日/稍后分组；勾选待办直接调用原生完成逻辑并同步会话勾选态；点击条目跳转对应会话。
  - 「日程提醒」展示真实本周/前后周日期，待确认与已写入日程分别用黄点/绿点标记；选中日期可查看详情，直接「添加到日历」或「忽略」，写入失败会通过 Toast 明确反馈。
- **验证**：编译签名重启通过，`:9300` 自动拉起正常；用真实 `pending-items.json` 在浏览器无头模式渲染核对，分组、徽标、周历打点与日程卡片展示正常。

### 优化：设置页改为 4 个 Tab 切换

- **分组**：顶部导航栏居中放置分段控件「模型 / 建议回复 / 提醒与待办 / 通用」。
  1. **模型**：LLM 模型、vLLM 模型（图片与文件理解）。
  2. **建议回复**：自动生成开关与适用范围、发送模式、人设提示词与知识库。
  3. **提醒与待办**：日历提醒、待办与重要总结。
  4. **通用**：会话容量、微信密钥、日志文件。
- **实现**：`card(_:tab:...)` 仅构建卡片并按 tab 归档，切换时由 `renderSettingsTab(_:)` 复用同一批视图实例挂载到底部统一「保存设置」按钮上方，切换不丢失未保存的输入；内容区顶部显示当前 tab 的说明，切换后自动滚回顶部。
- **注意（Auto Layout）**：卡片与 `stack` 的宽度约束在 `renderSettingsTab` 挂载后才激活，并用 `cardWidthConstraints` 保证每张卡片只激活一次，避免反复切换累积重复约束或提前激活导致崩溃。
- **验证**：重新编译签名并重启 App，`:9300` 自动拉起正常。

### 重构：自动分析并入各功能卡片，支持群名关键字与分功能好友标签过滤

- **决策**：自动分析不是独立功能，只是各功能的一种触发方式。取消独立的「自动智能分析」卡片，将自动生成开关、适用范围（好友标签 + 群名关键字）和功能参数分别并入「建议回复」「日历提醒」「待办与重要总结」三张卡片。
- **范围语义**：每张卡片维护自己的适用范围（`auto_suggest_*` / `auto_reminder_*` / `auto_insights_*`），好友按标签过滤（不选 = 全部好友），群聊按群名/群备注关键字过滤（留空 = 全部群，支持中英文逗号分隔，含未存通讯录的群）。分功能独立范围可支持「群里不自动回复，但自动提取日程和待办」等组合。
- **改动**：
  1. 设置页新增可复用的 `AutoScopeEditor`；「建议回复」卡整合自动生成开关、范围、发送模式与权限检查、人设提示词、知识库；「日历提醒」卡整合自动识别开关、范围与日历名称；新增「待办与重要总结」卡整合待办/总结独立开关、积累消息数间隔与范围。所有开关与标签勾选即点即存。
  2. `wx-assistant.py`：`contact_labels` 升级为带 5 分钟缓存的 `contact_info`（返回 `labels` 与群名/备注）；`auto_scope_matches(talker, cfg, feature)` 按功能独立判断范围；旧配置自动迁移（`auto_todo_summary` 拆分为 `auto_todos` / `auto_summary`，全局 `auto_group_keywords` 归入 `auto_suggest_group_keywords`）。
  3. 范围未命中时桥接服务推送 `auto_skipped` 事件，Swift 收到后立即收起右栏「正在生成建议」加载态，避免空转 75 秒。
- **踩坑（Auto Layout）**：新增 `divider(matching:)` 辅助函数时在视图 `addArrangedSubview` 之前激活了 `widthAnchor` 约束，无共同祖先抛 `NSException` 导致启动流程中断（后续 bridge 拉起代码未执行，`:9300` 不监听）。修正为 `addDivider(to:)`：先挂载到父视图，再激活宽度约束。
- **验证**：分功能范围过滤单测通过；重新编译签名并重启 App，`:9300` 自动拉起正常；旧配置迁移与三组范围独立读写验证通过。

### 优化：中栏头部精简无效按钮，头像旁直接展示发送模式入口

- **改动**：移除中栏右上角未绑定任何事件的 `⌕`、`▣`、`•••` 三个占位按钮（右栏 ⚙ 设置入口保留）；会话名下方原静态「● 在线」改为「发送：手动 / 预演 / 全自动 ⚙」彩色标签。点击标签跳转全局配置页修改（发送模式为全局配置，避免在单个会话头部直接切换被误解为仅对当前会话生效）。

## 2026-12-16

### 产品更名为 OhMyWx

- **全局更名**：产品名统一为 `OhMyWx`（原 WeChatDesk / 微信工作台）。构建产物改为 `OhMyWx.app` / `OhMyWx.dmg`，Bundle ID 改为 `com.james.ohmywx`；源码目录 `wxdesk/` → `ohmywx/`；日志改为 `/tmp/ohmywx-debug.log`、`/tmp/ohmywx-recapture.log`；WKWebView 消息桥改为 `ohMyWx` / `ohmywx`。
- **数据兼容**：首次启动自动将 `~/Library/Application Support/WeChatDesk` 整体迁移到 `OhMyWx`，已有待确认项、会话快照与日历记录不丢失。
- **注意**：签名仍使用钥匙串现有自签名证书 `"WeChatDesk Dev"`（仅证书名沿用，避免换证书导致辅助功能/录屏权限全部失效）；但 Bundle ID 变更后，系统设置里 OhMyWx 的辅助功能、屏幕录制、完全磁盘访问权限需重新勾选一次。

### 修复：右栏「当前会话」重启或切换后丢失之前算出的建议、提醒、待办和总结

- **根因**：「待确认」页读的是持久化的 `pending-items.json`，而「当前会话」页只读内存中的 `ConvState`（`c.suggestions` / `c.todos` / `c.summary`）。App 重启重建 `convs` 后内存全空，`select(_:)` 只渲染未做恢复；其中「重要消息总结」和待办勾选状态从未落盘；日历提醒确认写入后又被 `removePending` 从 `pendingItems` 移除，导致当前会话卡片变空白。
- **修复**：
  1. 新增按会话持久化的 `~/Library/Application Support/WeChatDesk/session-analysis.json`（`SessionAnalysisSnapshot`），保存候选回复及理由、原消息、发送状态、待办（含勾选态）、总结和日历提取标记；在生成建议、编辑建议、更新发送状态、提取待办、勾选待办、生成总结、提取日历时同步落盘。
  2. `select(_:)` / `renderRight` 首次进入会话时执行 `hydrateSessionIfNeeded`：优先读 `session-analysis.json`，缺失时自动从 `pending-items.json` 回填旧版已保存的建议与待办。
  3. 日历提醒确认写入后，当前会话卡片继续从 `reminders.json` 回显最近一条「✓ 已写入 macOS 日历」，不再直接消失；「暂不需要」按钮也改为按 `pendingId` 定位，重启后可正常操作。
- **验证**：编译通过并重启 App；用真实 `pending-items.json` 校验解码与回填，可正确恢复 vida 的 3 条候选回复（含失败重试状态）和 3 条待办；`SessionAnalysisSnapshot` 编解码往返测试通过。

### 风控：补齐单次发送内的随机点击偏移与全链路随机等待

- **排查结论**：原先只有「消息与消息之间」有随机间隔（`SendRiskGuard`），单次发送内部全是固定像素坐标和固定毫秒等待，节奏特征明显。
- **随机点击偏移（`hidClick`）**：按目标控件尺寸限定安全抖动范围，避免偏出按钮或点到相邻行：
  - 顶部搜索框：横向 ±35pt / 纵向 ±6pt
  - 下拉/左栏会话行：横向 ±22pt / 纵向 ±8pt
  - 消息输入框（鼠标兜底）：横向 ±50pt / 纵向 ±18pt
  - 绿色「发送」按钮（OCR 文字中心 / 右下角兜底）：±10×4pt / ±8×4pt
- **随机等待（`sleepRand` / `usleepRand`）**：
  - 鼠标：移动后 80~170ms、按下保持 45~95ms、抬起后归位前 40~90ms。
  - 键盘与粘贴：按键按下保持 22~75ms；剪贴板写入后 60~130ms、`Cmd+V` 后 170~290ms。
  - 步骤间：唤起微信后 250~420ms、点击搜索框后 220~380ms、粘贴会话名后 320~500ms、空格/退格触发下拉后 240~380ms / 200~340ms、Tab 与回车间隔 120~210ms、打开会话后 180~290ms、填入后回读前 110~190ms。
  - 点发送前新增 280~650ms 模拟人工核对停顿，点发送后等待 450~750ms 再校验输入框清空；重试退避改为 850~1400ms。
- **顺手修复**：文件传输助手实测时发现，同一长句重复预演会因 OCR 中间个别字误识导致 `sameDraft` 前缀比对失败，被草稿保护误拦。新增归一化编辑相似度（≥ 82% 且长度差 ≤ 18% 视为同一草稿），重复填入幂等通过，不同手输草稿仍会被 `draftExists` 中止。
- **验证**：编译通过；对「文件传输助手」连续两次预演同一文案均通过（约 6.4~7.2s，第二次幂等不重复粘贴）；换不同文案测试时正确触发 `draftExists` 中止保护。

### 优化：中栏底部输入框改为「AI 改写指令框」

- **背景**：原中栏「输入消息... + 发送 ➤」是早期未接 `WeChatSender` 时的占位实现，点击仅复制到剪贴板并提示手动粘贴，容易误导；左侧 ☺ ♧ ▧ ••• 四个工具图标也未绑定任何事件。
- **改动**：移除 4 个空图标，输入框改为「补充要求，如：语气客气点 / 改成明天下午…」，按钮改为「建议回复」（输入区高度 70 → 60px）。回车或点击后，将当前会话历史、上一版候选回复与补充要求一起发给 `/api/suggest`，重新生成右侧建议回复；无上一版建议时也可直接按补充要求起草。
- **后端**：`generate_suggestions` 新增可选参数 `instruction` / `prev_replies`，`/api/suggest` 透传，日志 `source` 记为 `refine`；原有自动建议与「换一批」逻辑不受影响。

### 功能：右栏「AI 日历提醒」卡片支持一键提取当前会话日程

- **改动**：日历卡片标题栏新增「开始提取 ↻ / 重新解析 ↻」按钮（样式与待办卡片一致）；中栏顶部「日程识别」快捷入口同步改为直接对当前会话执行提取，不再只是高亮卡片。
- **后端**：`/api/extract_reminder` 在未传 `text` 时，按 `contact` 拉取最近 40 条聊天记录（复用 `_chat_transcript`），优先提取最新且未过期的提醒；单条消息 `••• → 日程` 提取逻辑不变。
- **顺手修复**：右栏日历卡片的「添加到日历」原先读取全局 `pendingReminder`，App 重启后该值为 nil 会导致按钮点击无反应；改为按钮携带 `pendingId` 直接从 `pendingItems` 取当前显示的提醒。

### 修复：点 Dock 图标打不开工作台窗口（Auto Layout 约束激活顺序导致启动中断）

- **现象**：点 Dock 图标或 `open -a WeChatDesk` 只触发 `reopen: dock click`，工作台窗口 `onscreen=false`，主线程 `sample` 显示在 `NSApplication run → mach_msg2_trap` 空转，`wxStartPump()` 与 `workbench.show()` 均未执行。
- **根因**：`buildForm()` 新增「微信密钥」卡片的 `fdaHint` 时，写成了先 `fdaHint.widthAnchor.constraint(equalTo: kSt.widthAnchor).isActive = true`、后 `kSt.addArrangedSubview(fdaHint)`。在视图尚未加入同一视图层级（无共同祖先）时激活约束，AppKit 会抛出 `NSException`；该异常发生在 `applicationDidFinishLaunching → Workbench.init()` 内，被 AppKit 事件循环静默吞掉（不弹崩溃框、进程不死），导致启动函数中途退出，后续 pump 启动和窗口 `show()` 全部跳过。
- **修复**：统一改为**先 `addArrangedSubview` 挂入视图层级，再激活宽高约束**；临时逐行插桩定位后已全部清理。
- **经验**：AppKit 启动阶段「进程活着、CPU 0%、点 Dock 只入队不执行」时，优先检查 `applicationDidFinishLaunching` 是否被 `NSException` 提前打断；动态添加 `NSStackView` 子视图时，约束激活必须放在挂视图之后。

### 界面：左栏会话列表显示真实头像

- **改动**：`ConvRow` 移除原先手写的渐变 `NSView` + `avtText` 占位，直接复用中栏聊天顶部的 `AvatarView`（`conv.avatarURL` 来自 `:9200 /api/v1/sessions`）。
- **行为**：46×46、圆角 10pt；有头像时异步加载并缓存（复用 `AvatarView` 内部的 `NSCache` 与 `loadToken` 防列表复用错图），无头像或加载失败时回退为首字/「群」字色块。

### 排查：设置页「重新检查密钥」误报「有缺失」（完全磁盘访问权限静默失效）

- **现象**：终端跑 `check_keys.py` 显示 42/42 全覆盖健康，但 App 设置页点「重新检查」显示「有缺失」，`/api/keystatus` 返回 `{"code": 1, "lines": []}`。
- **根因**：
  1. `wx-assistant.py` 原先只透传 `[check]` 开头的 stdout，把 Python traceback 吞掉了；透传 stderr 后确认真实报错是 `PermissionError: [Errno 1] Operation not permitted: '.../xwechat_files'`。
  2. 对比 TCC 数据库（`/Library/Application Support/com.apple.TCC/TCC.db`）：12月9日 授权的「完全磁盘访问权限」绑定的证书 SHA-1 为 `872D126C…4978`，而当前钥匙串 `WeChatDesk Dev` 证书及今日新授权的辅助功能均为 `9E8104A4…F000`。**证书变更导致旧 FDA 授权在系统设置里虽显示开启，实际签名校验失败被静默拒绝**（收消息走独立 `wx-cli` LaunchAgent，不受影响）。
- **修复**：`/api/keystatus` 识别 `PermissionError` / `Operation not permitted` 时返回 `code=3, perm_denied=true` 及中文指引；设置页徽标显示「权限失效」并弹窗引导跳转 `Privacy_AllFiles`，由用户在系统设置中关闭再打开 WeChatDesk 开关（或移除后重新添加）即可重新绑定当前证书。

### 界面：设置页新增「日志文件」卡片

- **位置**：设置页底部（「微信密钥」与「保存设置」之间）。
- **内容**：显示日志目录 `/tmp`，列出 `wxdesk-debug.log`（工作台运行 / 发送定位）、`wxdesk-recapture.log`（密钥重抓）、`wx-cli-server.log`（数据服务 :9200）的文件大小（未生成则标注）。
- **交互**：支持一键「在 Finder 中打开目录」，或对单个日志文件「在 Finder 中显示」（`NSWorkspace.activateFileViewerSelecting` 定位并选中文件；若文件尚未生成则打开 `/tmp` 并 toast 提示）。

### 修复：微信 4.x 预演/自动发送定位与草稿校验（vida-uni / 文件传输助手实测通过）

- **背景**：三档发送模式（manual / dry_run / auto）联调时，`WeChatSender` 连续在「搜索定位会话」和「填入后 OCR 校验」两步失败，均被标题/草稿护栏安全中止，未发生串发或误发。
- **根因与解法**：
  1. **`Cmd+F` 陷阱**：微信 4.x 按 `Cmd+F` 会打开独立的「搜索聊天记录」窗口，而非聚焦主窗口顶部搜索框。改为先通过 AX 关闭标题为「搜索聊天记录」的残留窗口并 `AXRaise` 主窗口，再全局 HID 点击主窗口搜索框 `(win.minX + 150, win.minY + 28)`。
  2. **粘贴不触发下拉 + 下拉框是独立子窗口**：仅 `Cmd+V` 把会话名粘进搜索框**不会弹出搜索下拉**，需补一次真实 HID 按键（空格 + 退格，`post(tap: .cghidEventTap)`）触发搜索；且下拉框是独立的 **`layer=3` 子窗口**（约 `368×450`，位于主窗口左上偏右），`screencapture -l <主窗口ID>` 拍不到它。需按 `(ownerPID, layer > 0, bounds 在主窗口左上部)` 找到该子窗口单独截图 OCR。
  3. **下拉分组与误识容错**：分组头可能是「最常使用 / 联系人 / 功能 / 群聊」（文件传输助手在「功能」下）；结果行右侧 `ⓘ` 图标会被 OCR 读成尾部 `l/I`，需允许前缀多 1~2 字符；只取分组下最靠上的匹配，**严禁点底部「网络查找微信号 / 搜索网络结果」**。下拉未弹出时回退匹配主窗口左栏 `dy > 50` 的完全同名行，最终由右侧标题栏 OCR 二次校验兜底。
  4. **Unicode 注入改为剪贴板粘贴**：自绘搜索框对 `keyboardSetUnicodeString` 响应不稳定，改用 `NSPasteboard` + `Cmd+V`（执行前备份全部 `pasteboardItems`，粘贴后恢复）。
  5. **草稿回读 OCR 漏字与全半角/大小写差异**：整窗 Vision OCR 容易漏掉输入框单行小字，且会把 `[` 读成 `［`、`WeChatDesk` 读成 `WechatDesk`、末尾光标 `|` 读成 `1`。解法：`VNRecognizeTextRequest.regionOfInterest` 聚焦输入区识别；比对时统一半角化、只保留字母数字汉字并转小写，允许与光标误识字符做前缀匹配；若已是本次草稿则不重复粘贴。
  6. **键盘导航进一步减少抢鼠标（方案 1）**：
     - **搜索结果打开方式**：曾实测 `Tab`(48)+`回车`(36) 可打开下拉首项，但后续验证发现 **Tab 实为无作用**（下拉已由输入触发、首项默认高亮，前置 Tab 反而可能移焦），真正生效的是单次 `回车`(36)。为避免误导已**移除键盘导航路径**，统一改为 HID 点击下拉 OCR 精确匹配行 + 标题栏二次校验兜底（对「vida」vs「vida-uni」等前缀同名场景，靠 `titleMatches` 精确匹配防串发），仅在 HID 点击不可用或焦点漂移时由 `mouseFallback` 第三次重试兜底点击。
     - **输入框自动聚焦**：微信 4.x 通过搜索回车/点击打开会话后，消息输入框会自动获得焦点，无需再 HID 点击输入框。直接 `Cmd+A` 全选已有内容（防草稿重复拼接）+ `Cmd+V` 粘贴。全程仅需 1 次 HID 点击（聚焦顶部搜索框，50ms 内光标归位）。
     - **标题栏校验范围修正**：标题文字中心约在窗口顶部 `y=24pt`，原 `dy < 80` 会把首条消息气泡（`y≈74pt`）拼进标题行，且原匹配区分大小写导致 `Vida-uni` 误判；改为 `dy in 8..<48` 并用 `alnumOnly` 不区分大小写匹配。
  7. **降低抢鼠标干扰**：执行前 `waitForUserIdle()` 等待全局键鼠空闲 2 秒（最多 15 秒）；`hidClick` 记录原光标位置，点击后 50ms 内归位。另实测补齐窗口字段（91/92）的 `CGEventPostToPid` 后台点击对微信 4.x 自绘界面无效（`.hidSystemState` / `.combinedSessionState` 带坐标事件仍会移动物理光标），故保留最小化 HID 点击方案。
  8. **发送重试与鼠标兜底**：`send` 在 `SendGate` 串行闸门内最多尝试 3 次（间隔 1 秒）。前 2 次用键盘优先方案（少鼠标）；第 3 次兜底切换为鼠标方案（强制 HID 点击下拉结果行 + HID 点击输入框后再 `Cmd+A`/`Cmd+V`），应对焦点漂移或键盘导航失效。若输入框已有其他未发送草稿（`draftExists`）则立即中止不重试，防止覆盖用户手输内容。
  9. **截图内存化与智能等待（参考 Freefall 本地捕获层，单次预演 ~8s → ~5.9s）**：
     - 截图改用 `SCScreenshotManager.captureImage`（macOS 14.4+）内存直出 `CGImage`，去掉 `screencapture` 子进程与临时 PNG 读写（旧系统回退原方案）。
     - **踩坑**：多屏环境下 `SCContentFilter(desktopIndependentWindow:)` 可能返回屏幕尺寸画布（窗口从 `(0,0)` 绘制，右侧/底部透明），需按窗口所在 `SCDisplay` 缩放比裁剪回窗口像素尺寸，否则 Vision 归一化坐标按整块画布计算导致标题校验错位。
     - 搜索下拉加载、会话标题切换、草稿回读三处固定 `sleep` 改为短间隔轮询（150ms / 150ms / 120ms），满足条件立即继续，超时上限兜底。
     - 未照搬 Freefall 的常驻 `SCStream`、亮度 diff（`FrameGate`）与 JPEG 压缩降分辨率：前者不适合单次同步校验，后两者会牺牲中文小字 OCR 准确率。
  10. **发送风控（参考 weix `anti_detect.py` / `rate_limiter.py`）**：新增 `SendRiskGuard` actor。
      - `auto`（真实发送）：令牌桶全局 20 条/分钟、单会话冷却 30s、距上次发送随机拟人间隔 8~20s（上次发送时间持久化到 `UserDefaults`，重启不绕过）。
      - `dry_run`（只填草稿）：不受频率/随机延迟限制，避免打断人工确认。
      - 熔断器对两种模式均生效：连续失败 3 次暂停 300s，成功一次复位；`draftExists` 属用户本地草稿冲突，不计入失败。
      - 注：weix 的 `AntiDetect` 仅封装未接入 `auto_reply_pipeline` / `sender_macos`，本实现已接入 `WeChatSender.send`。
      - **右侧操作中心风控横幅**：`performSend` 命中风控拦截（限流 / 单会话冷却 / 熔断）时，在右栏顶部（「会话」与「待确认」Tab 均生效）展示警示卡片，含原因与恢复倒计时；倒计时仅刷新横幅自身 label，不整页重绘以免打断待确认编辑器输入，支持手动关闭或到期自动消失。
- **参考 `weix`（`backend/app/core/sender_macos.py`）**：其无视觉模式走 `Cmd+F` + `pbcopy/Cmd+V` + 盲回车选首项，无标题校验，在微信 4.x 存在选中网络搜索或串发风险；本实现保留分组匹配 + 标题栏二次校验 + 已有草稿中止三重护栏。

### 调研：macOS 微信发消息方案实测（Freefall / weix / CGEventPostToPid）

- **目标**：为 WeChatDesk「待确认页一键发送回复」选定底层执行方案，避免误发到错误会话。
- **Freefall 机制**：分 Dry-run / Background / Drive / Guide 四种运行模式。Background 模式优先走 AX 无障碍直写（`AXSelectedText` / `AXValue`）并 10ms 轮询回读校验，失败降级为 `CGEventPostToPid`；Drive 模式走全局 `CGEventPost` + Unicode 键盘事件（20 字符/块）。
- **微信 4.x AX 实测（不支持）**：
  - 主窗口 `AXChildren` 仅有 3 个系统标题栏按钮（关闭/最小化/全屏），无 `AXTextArea` / `AXTextField` 等内容节点（对比企业微信有完整 `AXSplitGroup`）。
  - 激活并开启 `AXEnhancedUserInterface` 后仍为空；对输入框区域调用 `AXUIElementCopyElementAtPosition` 返回 `-25208 (kAXErrorNotImplemented)`。
  - **根因**：微信 4.x macOS 主界面为自绘渲染引擎，未实现 NSAccessibility 接口。无法使用 AX 定位、写入或读取标题栏。
- **`CGEventPostToPid` 实测（可行，但有焦点陷阱）**：
  - 向微信 PID 发送 `CGEventCreateMouseEvent`（`postToPid`）+ `CGEventKeyboardSetUnicodeString`，**中文「文件传输助手」成功注入输入框**，不占用剪贴板、不移动真实鼠标。
  - **踩坑 1（跨空间未激活）**：微信主窗口在另一个桌面空间时，`activate` 后窗口红绿灯仍为灰色（非 key window），`System Events` 的 `Cmd+F` 等按键被丢弃。需 `open -a WeChat` 并等待空间切换完成。
  - **踩坑 2（焦点落空串台）**：点击搜索框坐标偏到框外时，搜索框未聚焦，注入的中文直接落入默认聚焦的**消息输入框**（当时因用户同时手动点击切到了其他会话，文字进入了该会话草稿，未发送）。
  - **踩坑 3（鼠标事件通道）**：微信自绘界面**忽略 `CGEventPostToPid` 的鼠标点击**，`System Events` 的 `click at` 也因 AX 命中测试未实现报 `-25208`；`Cmd+F` 搜索后回车只会收起下拉框（首项是网络搜索建议，联系人/功能项需点击）。**全局 HID 点击 `CGEventPost(tap: .cghidEventTap)` 有效**（Freefall Drive 模式同款，会短暂移动真实鼠标）。
  - **已验证可行组合（2026-12-16 文件传输助手实测通过）**：`open -a WeChat` 等待窗口获得焦点（红绿灯亮起）→ 全局 HID 点击目标会话/搜索框 → `CGEventKeyboardSetUnicodeString` 注入中文文本 → 截图核对会话标题 → HID 点击输入框 → 注入草稿（不发送）。
  - **注意**：`screencapture -R x,y,w,h` 会拍到上层遮挡窗口；用 `screencapture -l <windowID>` 可单独截取微信窗口（窗口 ID 按 `kCGWindowOwnerPID` 查 `CGWindowListCopyWindowInfo`）；副屏 1920×1080 为 1x 缩放，注意全局坐标偏移（`X = 主屏宽 + 屏内x`）。
- **weix 的操作方式**：AppleScript `activate` + `AXRaise` 置顶 → `Cmd+F` → `pbcopy` + `Cmd+V` 粘贴会话名 → `key code 36` 回车；发送前再 `pbcopy` 正文 → 按比例坐标 `click at` 聚焦输入框 → `Cmd+A` + `Cmd+V` → `key code 36` 发送。配置视觉模型时改为视觉定位搜索结果、核对窗口标题、发送后回读最后一条气泡。其 `click at` 和搜索即回车在自绘微信 4.x 上存在失效/误选网络建议的风险。

### 规范：WeChatDesk 自动/半自动发送的安全检查链（必须实现）

因微信无 AX 可读校验，发送前必须建立多重确认，严禁盲点回车：
1. **前置环境检查**：检测微信是否在前台且主窗口为 key window；若处于其他桌面空间，先 `open -a WeChat` 激活并等待就绪。
2. **会话定位与标题校验**：`Cmd+F`（或点击搜索框）→ 粘贴/注入会话名 → 选中结果后，**必须校验当前会话标题**（优先截图 OCR/视觉模型，或对比本地数据库最新消息上下文），确认与目标 `talker` 一致；不一致立即中止。
3. **草稿检查与填入**：填入前检查输入框是否已有未发送草稿（有则提示用户，不覆盖）；填入文本后截图确认文字落在正确的输入框内。
4. **最终发送前二次检查（人工确认优先）**：回车前再次核对「目标会话名 + 待发送内容」。第一阶段建议只填草稿、由用户在 WeChatDesk 或微信中确认后手动回车；自动回车必须经用户显式开启，并在回车前做最后一次标题与内容快照校验。
5. **发送后回读**：通过本地数据库游标读取最新一条 outgoing 消息，确认发送成功且未串会话。

### 实现：三档发送模式（manual / dry_run / auto）+ Vision OCR 标题校验

- **配置链路**：`wx-assistant.py` `DEFAULT_CONFIG` 新增 `send_mode`（默认 `manual`，POST 校验取值仅限 `manual | dry_run | auto`）；工作台设置页新增「发送模式」卡片（下拉三档 + 权限状态检测 + 模式说明），`loadPanelConfig` 同步到 `FloatPanel.sendMode`。
- **三档行为**：
  1. `manual`（手动）：建议卡与待确认页仅显示「复制」，用户自行去微信粘贴发送。
  2. `dry_run`（预演）：建议生成后自动定位目标会话、填入第一条候选但**不点发送**，弹系统通知（`UNUserNotificationCenter`）+ Dock 弹跳，建议卡/待确认页显示「● 等待确认」（可一键「去微信确认」）。
  3. `auto`（全自动）：建议生成后自动定位会话、核对标题、填入并点击右下角「发送」，卡片显示「✓ 发送完成」。
- **`WeChatSender`（main.swift）**：
  - `SendGate` actor 串行排队，防止多会话同时触发时抢鼠标键盘串台。
  - 流程：`open -a WeChat` 等待主窗口 onscreen → `Cmd+F` + 清空 + Unicode 注入会话名 → 截图 OCR 优先点击「联系人 / 功能 / 群聊」分组下的完全匹配项（避开首项网络搜索建议）→ 截图 OCR 校验标题栏 → 检查输入区已有草稿（有则中止，绝不覆盖）→ HID 点击输入区 + Unicode 分块注入 → 二次截图确认文字落框 → `auto` 模式点击「发送」并复查输入框清空。
  - 权限护栏：执行前检查辅助功能（`AXIsProcessTrusted`）与屏幕录制（`CGPreflightScreenCaptureAccess`），缺失即失败提示，绝不盲点。
  - **macOS 27 屏幕录制不弹框根因**：系统 TCC 数据库（`/Library/Application Support/com.apple.TCC/TCC.db`）中 `com.james.wxdesk` 的 `kTCCServiceScreenCapture` 若已是 `auth_value = 0`（曾被拒绝），`CGRequestScreenCaptureAccess()` 只会静默返回 false，**永不重复弹系统授权框**（与签名无关，自签名 `WeChatDesk Dev` 的 `csreq` 不变）。修复：`ensurePermissions(prompt: true)` 同时触发 `CGRequestScreenCaptureAccess` + `SCShareableContent.excludingDesktopWindows`；`checkSendPermissions()` 等待 ScreenCaptureKit 请求返回后复查权限，仍未授权则弹兜底指引（防重入 `permAlertShowing`），一键跳转 `x-apple.systempreferences:...?Privacy_ScreenCapture`；监听 `didBecomeActiveNotification` 从系统设置返回后自动刷新权限状态。
  - 状态持久化：`PendingItem` 新增 `sendStatus` / `sendNote`（自定义 `init(from:)` 兼容旧 `pending-items.json`），`ConvState` 同步保存，重启后状态不丢。
- **踩坑：`screencapture -l <windowID>` 默认带窗口阴影**——输出图比窗口逻辑尺寸大一圈（1340×944 → 1452×1056，四周约 56pt 阴影），直接把 Vision 归一化坐标乘窗口宽高会产生几十 pt 偏移（灰色「发送」按钮被误判成输入区草稿 `发浂`）。**必须加 `-o` 去阴影**，截图尺寸与 `kCGWindowBounds` 严格一致。
- **微信 4.x 右栏布局基准（1340×944 窗口实测）**：左侧栏宽 **300pt**；会话标题在右栏左上（`minX≈314, yTop≈20`）；输入区位于底部工具栏上方（`maxY-165 ~ maxY-58`，下界必须避开 `maxY-40` 处的「发送」按钮）。

---

## 2026-12-15

### 追加：右栏「待确认 (N) | 当前会话」汇总页 + 本地持久化

- **修复：名片引用显示原始 XML**——引用回复（sub_type 57）引用个人名片时，`refer_type = 42`、`refer_content` 为 `<msg bigheadimgurl="..." nickname="..." alias="..."/>`，原引用框直接当纯文本渲染。新增 `ContactCard(xml:)` 正则提取属性并反转义实体，引用块渲染为「26px 头像 + @发送人：昵称 + [名片] 微信号/地区」；同时 `TYPE_LABEL` 补 `42: "[名片]"`，直接收到的名片消息也解析为摘要。普通长引用限制最多 4 行截断。

- **需求**：多会话并发来消息时，回复建议、日程提醒、待办不能互相覆盖或一闪而过，统一在右栏等待用户确认。
- **实现**：
  - 右栏 `aiheadSep` 下新增 36px 分段切换栏（默认「待确认」），`renderRight` 按 `rightTab` 分流到 `renderPendingRight()` 或原会话面板。
  - `PendingItem: Codable` 落盘 `~/Library/Application Support/WeChatDesk/pending-items.json`，重启自动恢复。
  - 聚合规则：建议按会话聚合（保留最新 3 条候选 + 触发原消息）；提醒逐条追加（移除 SSE `reminder_candidate` 的 `pendingReminder == nil` 单槽位丢弃限制）；待办按 `(talker, title)` 去重合并。
  - 操作闭环：`[复制]`（建议）、`[加入日历]`（复用 `createReminder`）、`[完成]`（同步标记 `ConvState.todos.done`）、`[去会话]`（切回「当前会话」并定位对应卡片）、`[忽略]`。
- **注意**：待确认卡片内的宽度约束统一先 `card.addArrangedSubview` + 暂存约束，`fullWidth(card)` 入层级后再批量激活；切到待确认页时清空 `aiCards`，避免 `scrollRightToCard` 操作已脱离视图树的旧卡片。

### 已完成：工作台全原生化 1a/1b/1c（原生玻璃工作台 + 聊天助手侧栏，悬浮窗下线）

**终态**（2026-12-15 验证）：
- **工作台窗口**：纯 AppKit 玻璃窗口（NSVisualEffectView .sidebar），设置表单原生（模型配置/建议回复/会话容量/日历提醒/微信密钥），直连 :9300 桥接 API。settingsWindow(WebWindow)、聊天历史侧栏已删。
- **聊天助手**：FloatPanel 视图树整体搬进工作台右侧栏（侧栏滑出 0.28s，窗口加宽 720→1432），三栏（会话列表/消息流/建议+提醒）+ ••• 菜单 + SSE/建议/提醒管线原样随迁。助手 × = 收侧栏。
- **下线**：悬浮窗 NSPanel 壳、TitleDragView、floatOn/toggleFloat、「悬浮窗」菜单项、asstWindow（聊天助手 web 窗口）。「聊天助手」菜单改开工作台侧栏。消息中心（msgWindow/wx-gui.html）暂保留 WKWebView。

**本轮新坑（均已修）**：
1. **makeRow 里 `menu.leadingAnchor ≥ col.leadingAnchor` 放在立即激活块**——menu 此时还没 `addSubview` 进 col，无共同祖先抛 NSGenericException。抛点在 wxPumpTick 的 timer 回调链上，AppKit 捕获只落统一日志、进程不死，但 renderMiddle 中断（消息流半渲染）。**约束激活前必须先入层级**，跨层级的一律进 deferredCons 等层级连通后批量激活（12-13 同款，第三次踩）。
2. **侧栏 host 高度用 window.frame.height 会顶出裁剪**——frame 高含标题栏（708），contentView 只有 680，host 贴四边钉进 contentView 后顶部 28pt 藏进标题栏下（助手标题栏被裁半）。改 `window.contentRect(forFrameRect:)` 取内容区高。
3. **开侧栏右侧空间不够时只缩宽会把三栏裁切**——工作台窗口默认靠右放置，origin.x+新宽超屏幕右缘时钳制后侧栏只剩 285px。改整窗左移腾宽（origin.x 收敛到 scr.maxX−16−desiredW）。
4. **列最小宽 200/380/240 是 1160 面板时代的值**——712 侧栏初始宽 171/313 低于 min，拖拽钳制会跳变。按侧栏基准重校准 140/240/150；div2 拖拽总宽改取 rootView 实时宽（嵌入后随动画链变化，构建期常量失效）。

**验证**：窗口 1432×708、统一日志零 uncaught exception、气泡/会话/建议管线（含 auto 生成 spinner）全渲染、底部「已连接」。截图 `$CLAUDE_JOB_DIR/tmp/wb_1c.png`。

**遗留权衡**：侧栏 712px 放三栏偏挤（24/44/32% ≈ 171/313/228），长会话名/建议文案靠分隔条拖拽调宽；如嫌挤可改侧栏默认更宽或两栏布局，另议。

**追加（12-15 用户指令）**：左右互换——助手三栏改左侧固定主区（assistantW ≤ 主屏可视宽−80−720），设置改右侧滑出 pane（宽 0↔720，开合动画不变）；× 改收设置 pane 且**不再 stop() 助手管线**（SSE/建议继续跑）；菜单「聊天助手」= 显示窗口（助手左主区即见），「主界面（设置）」/ Dock 点击 = 显示 + 展开设置 pane；⚙ = 显示 + 展开。命名同步：sidebarHost→settingsPaneHost、openSidebar→openSettingsPane 等。

**再迭代（12-15 用户指令，当前终态）**：右侧滑出 pane 取消，改为**同窗口整页切换**——助手画面右上角放「⚙ 配置」，点击整页切到设置表单（0.16s 淡入淡出），设置页左上「‹ 返回」回三栏；窗口加宽到 **1120**（三栏 269/493/300，对齐旧 1160 面板余量），设置表单限宽 720 居中（不拉满 1120）。浮窗 ×/onClose 移除，助手管线常驻。
- **坑：NSClipView 会把窄于视口的 documentView 强钉左上（x=0）**，直接对 documentView 加 centerX 约束会被顶掉（表单贴左）。解法：documentView 用恒等于视口宽的容器 docWrap，表单 stack 在 docWrap 内居中。
- 本轮又踩一次「activate 在 addSubview 前」（settingsView 入 effect 写在 activate 块后），仍是同一铁律：**先 addSubview 连通层级，再激活约束**。

---

## 2026-12-14

### 坑记：AppKit 会吞掉 didFinishLaunching 里的未捕获 NSException（进程不死、启动静默中断）

**现象**（1a 原生工作台首跑）：`open` 后进程活着、主线程空闲在 runloop，但窗口只渲染出标题一行、`/tmp/wxdesk-debug.log` 零新增、NSLog 零输出——看似"卡住"，实为启动管线在中途被打断。

**根因**：`Workbench.buildForm()` 里 15 处 `X.widthAnchor.constraint(equalTo: 容器.widthAnchor).isActive = true` 写在 `容器.addArrangedSubview(X)` **之前**——约束激活时两视图还没有共同祖先 → `-[NSLayoutConstraint setActive:]` 抛 NSGenericException（与 12-13「换一批」约束时序同款炸弹）。**关键差异**：这次异常抛在 `_postDidFinishNotification` 的通知派发链上，AppKit 捕获后只写统一日志（`log show --predicate 'processID == X'` 里 `An uncaught exception was raised` + 栈），**进程不崩、didFinishLaunching 余下代码不执行**——比崩溃更隐蔽。

**诊断路径**（ reusable）：窗口在 CGWindowList（.optionAll）里能查到但 onscreen 没有 → `log show --predicate 'processID == <pid>'` 找 `uncaught exception` + 栈 → 栈顶 `setActive:` 直指 buildForm。裸跑二进制 + stdout 重定向没用（异常不走 stderr）。

**修复**：全部改为先 `addArrangedSubview` 进层级、再激活宽度约束（card()/buildForm/capWrap 共 16 处）。

**教训**：① NSStackView 约束必须祖先连通后激活，延迟激活模式（12-13）或先 add 后约束，二选一；② "进程活着但什么都不输出"先查统一日志的 uncaught exception，别只盯 debug log；③ 崩溃恢复对话框坑（见下）与"启动静默中断"是两种病，后者没有对话框。

---

### 工作台全原生化（AppKit + 半透明玻璃质感），悬浮窗/聊天历史下线（1a/1b/1c 已于 12-15 完成，终态见顶部 12-15 条）

**用户定的方向**（2026-12-14 拍板）：① 移除悬浮窗（NSPanel）逻辑；② 工作台里把「聊天历史」替换成悬浮窗的聊天助手功能（**全套搬家**：消息流+回复建议+日程识别+待办提取+重要消息总结）；③ 工作台**纯原生 AppKit**（设置页也脱离 HTML），带半透明玻璃质感（NSVisualEffectView vibrancy）。

**关键决策**：
- 助手 UI **不走 HTML**（wx-assistant.html 独立窗口方案否决）。FloatPanel 本来就是原生——「搬家」= 把 FloatPanel 视图树+数据管线移植进工作台侧栏，不是网页重写。
- 形态：**侧栏滑出**（设置区固定 720 居左，助手侧栏右侧滑出、窗口加宽），「聊天历史」→「聊天助手」。
- 范围：工作台全原生（设置表单原生重做，直连 :9300 /api/config、/api/keystatus、/api/recapture* 等）；消息中心（msgWindow/wx-gui.html）暂保留。
- asstWindow（聊天助手 web 窗口）随迁移下线（菜单「聊天助手」改开工作台侧栏）。
- 悬浮窗设置卡 →「会话容量」卡（max_groups 字段保留，改驱动侧栏会话列表容量）。

**步骤**：
- **1a（本轮）**：`Workbench`（原生玻璃窗口 720×680，NSVisualEffectView .sidebar）+ 原生设置表单（模型配置/建议回复/会话容量/日历提醒/微信密钥）替换 settingsWindow(WebWindow)；同轮移除聊天历史侧栏（toggleHistory/historyWebView/pushWinState/wxdesk 消息通道）及相关死代码。
- **1b**：FloatPanel → 助手侧栏移植进工作台（侧栏滑出+玻璃化），••• 菜单与 SSE/建议管线随迁。
- **1c**：删 FloatPanel/NSPanel、floatOn/toggleFloat、悬浮窗菜单项、asstWindow、残留 web 窗口引用。

**注意**：主队列 drain 死亡未根治——新代码 UI 派发一律走 `wxOnMain`/`wxMainAwait`（Timer 泵），不新增 DispatchQueue.main.async / MainActor.run 依赖。

---

### 进行中：主队列概率性死亡（main-queue / main-actor drain 停摆），根因未定位，已埋心跳见证

**现象**（与 ••• 浮层崩溃是两回事）：启动后数秒内概率性出现——`DispatchQueue.main` 自然排空和 Swift concurrency 的 main-actor hop 全部停摆；但 CFRunLoop timer（default+common mode）、CG 事件投递（tracking area、手势、点击）、主线程同步调用仍正常。同时窗口从 AX 树消失（主线程系统服务半边死）。

**死态证据**：tick timer 日志照常；`RunLoop.main.currentMode` 在 timer 上下文非 nil、在事件回调里 nil；死态下手动 `RunLoop.main.run(mode:before:)` 自旋也排不动 ⇒ **main queue 的 runloop source 没了/不被服务**，不是"队列忙"。

**坑：概率性**。同一构建有时死有时活（裸二进制、bundle 都中）⇒ 单次 bisect 的结论不可信，必须多跑取证。

**assumeIsolated 崩溃**（.ips：WeChatDesk-2026-12-14-172543.ips，bug_type 309、无 exception 字段）：手势 sendAction 路径里 `MainActor.assumeIsolated` 在 libswift_Concurrency 内部 fault（栈：`swift_getObjectType` ← `swift_task_isMainExecutorImpl`）——同一坏运行时家族的表现。

**排除清单**（repro/bisect 证实无罪）：系统级（/tmp/qrepro、qrepro2 最小 repro 含 WKWebView 创建，drain 正常）、bundle vs 裸二进制、`settingsWindow.show()`、sseLoop/bridgeLoop（`URLSession.shared.bytes`）、Services.ensureCLI/ensureAssistant（launchctl kickstart + python3 Process）、loadPanelConfig、seedSessions。**弱收窄**（概率性，结论弱）到 prefill()。

**取证 instrument（长期保留，勿删）**：`wxDrainHeartbeat()`——2s CFRunLoop timer 当见证方：main-queue 续 `gLastDrain`；idle > 6s 落 `DRAIN-DEAD`（带 lastDrain 时刻、seq、mode），恢复落 `DRAIN-RECOVERED`；活体每 15 tick 落一条 `alive seq=…`。加上启动管线里程碑 `ms@config/seed/prefill/resort/sse/bridge` + `dmq@…`（main.async 排空见证），全部经 `dbg()` 落 `/tmp/wxdesk-debug.log`。`wxLog` 已并入 `dbg`（NSLog + 锁保护）——修掉并发 FileHandle open/seek/write 丢行问题。

**方案（用户定，选项 3）**：Timer 泵停摆绕过（`wxMain` FIFO 由 timer 排空，替代 DispatchQueue.main.async/asyncAfter/MainActor.run/Task@MainActor 的 UI 派发；手势路径直调 select）+ 根因并行 hunt；先做其他工作，等下次死亡看日志取证。

**二分开关保留**：`WX_NO_OVERLAY` / `WX_NO_APPEND` 环境变量（浮层渲染 / prefill append 的可关开关）。

---

### 已解决：••• 浮层引入后概率性崩溃（NSTrackingArea 缺 active 系选项）

**现象**：加入中栏消息 hover ••• 触发钮 + 四项操作菜单后，应用概率性崩溃（+3s / +5s / +36s / +6min 不等，也活过 90s）。崩溃签名 `EXC_BREAKPOINT/SIGTRAP`，栈顶 `+[NSApplication _crashOnException:]` ← CATransaction display flush：主线程 display/layout 期间抛未捕获 NSException，AppKit 直接 Trap；ips 无 `lastExceptionBacktrace`，全局 uncaught handler 收不到。

**根因**：HoverBox/HoverStack/HoverButton 的 NSTrackingArea 只挂了 `.mouseEnteredAndExited` / `.mouseMoved`，缺 active 系选项（`.activeAlways` 等）——窗口不在 key/active 状态时 tracking area 更新走错路径抛异常。

**修复**：tracking area options 补全 active 系。修复后浮层浸泡不再崩（后来观察到的"崩溃重启"是上面那条 drain 死亡，独立故障）。

---

### 坑记（浮层验证期）

- **菜单 z-order / 约束时序**：`menuView` 必须在 row 插入视图树之后延迟 `col.addSubview`，否则约束没有共同祖先 → NSException（与 12-13 renderRight"换一批"点不动同款时序炸弹）。
- **行宽 = 列宽 − 30**：给行右上 ••• 触发钮（28×27，right:-13/top:-11 浮出）留位，防右缘裁切。
- **孤儿 wx-assistant.py 占 :9300**：重启若没杀旧 helper（`pkill -f wx-assistant.py` + `lsof -ti :9300 | xargs kill`），新实例 bridge 绑不上端口 → 界面永远"连接中…"。重启脚本必须带这两杀。
- **崩溃恢复对话框**：崩溃后重启弹 "unexpectedly quit while reopening windows"，挡 didFinishLaunching；对照实验必须先 osascript 点掉 "Don't Reopen"，否则结论无效。

---

### 左栏「没对齐」：预览没限单行（已修复）

**现象**（用户截图 #8/#10）：左栏行高参差、部分行右侧时间消失。长预览（老王茶社"招聘/薪资/要求/base"）换行 4 行撑高行，换行占宽把 sideCol 的时间挤没，头像/时间的 centerY 参照系随每行内容变化 → 视觉错位。

**根因**：`previewLabel` 只设了 `lineBreakMode = .byTruncatingTail`，没设 `maximumNumberOfLines`。`labelWithString` 在水平 NSStackView 里宽度不受限时会**换行**而不是截断（lineBreakMode 只管截断管不了行数）。

**修复**：`nameLabel`/`previewLabel` 加 `maximumNumberOfLines = 1`，`previewLabel` 补压缩优先级 250（`timeLabel` 保持 `.required` 保宽）。行高统一为名称+预览两行、时间恒在、centerY 参照一致。

**验证**（14:13 截图）：各行单行省略号、时间齐全、头像与时间相对两行文本垂直居中，行高统一。

---

### 撤回消息显示成泛标签「[系统消息]」（已修复渲染，待用户确认）

**现象**（用户截图 #9）：`msg_type=10000` 的撤回消息中栏气泡显示「[系统消息]」；左栏预览一处「[系统消息]」一处带引号原文，不一致。

**根因**：两层盖掉原文——① `liveMessageFrom` 只取 `snippet`（带 `[system] ` 前缀），真实内容在 `content.System`（`"吴孝忝-上海微契特-测试" 撤回了一条消息`）被丢弃；② 渲染时 `body = TYPE_LABEL[m.type]` 用泛标签盖掉正文。

**修复**：`liveMessageFrom` 对 10000 取 `content.System`（空则 snippet 去掉 `[system] ` 前缀）；`makeRow` 气泡与 `ConvState.preview` 左栏预览对 10000 不用泛标签、显示原文（原文为空才回落「[系统消息]」）。历史加载与 SSE 实时消息全走 `liveMessageFrom`，一处生效全链路。

**样式决策**：微信客户端撤回是居中灰字无头像；本次只改文字、保留气泡+头像布局（最小改动）。要居中灰字样式另说。

**待验证**：需点开吴孝忝-上海微契特-测试会话，确认气泡显示「"吴孝忝-上海微契特-测试" 撤回了一条消息」。

---

### 左栏过滤「取不到正文」的会话（品牌号 / 无历史好友）

**触发**：左栏混进品牌号「麦当劳」。查清 username=`mcdonalds888`（品牌号，同类还有 `cmb4008205555` 招行信用卡），消息 12-14 08:16。它不是 gh_ 公众号，`isFriendOrGroup` 拦不住；用户手机主聊天列表看不到（被折叠/归文件夹），wx-cli 直接读数据库把它当独立会话列出。

**用户定的规则**：取不到消息正文（`/messages` 返回空）→ 左栏不显示。没有历史消息的真好友同样取不到正文，也隐藏，**不算误伤**（用户原话）。

**为什么不能廉价过滤**（排查结论）：
- `/sessions` 字段（username/display_name/summary/sort_timestamp/last_msg_type/direction/last_msg_sender/avatar_url）**没有**区分品牌号和真好友的标记——mcdonalds888 与真好友 sarah sun（wxid_*）字段结构几乎一样，只差 last_msg_type（不可靠）。
- `/contacts`（17954 条）里品牌号 source_scene=None、labels=[]，与真好友无法用字段区分。
- 唯一可靠差异：**`/messages` 取不取得到正文**。品牌号/公众号会话元数据在、正文取不到（200+空）；真好友/群取得到（非空）。实测无历史好友 wxid_5637156371511 也返回空。

**实现**（main.swift）：
- 新增 `hasMessageBody(talker)`：查 `/messages?contact=X&limit=1`，非空即有正文。
- 新增 `filterSessionsWithBody(items)`：逐页过滤，只保留有正文的好友/群。
- `seedSessions` / `loadMoreSessions` 在 ingest 前先过过滤；sessionPool 存的是过滤后数据，滚动消化时不再重查。

**决策与权衡**：
- **群（@chatroom）跳过检查直接保留**：群是目标会话、几乎必有消息，且群查询慢（实测 30-60ms/次），省掉。
- **顺序查、不并发**：实测 16 并发把 wx-cli 拖到 1056ms（比顺序还慢），疑似数据库串行 + 连接开销。逐个顺序查（URLSession 连接复用），单页 ~300-400ms，由 sessionPool 缓冲吸收（滚动先瞬时消化 pool，pool 空了才发请求+过滤）。
- **出错 fail-open（保留）**：只滤明确「200+空」；非200/异常时保留，避免 wx-cli 瞬时抖动误藏真会话。品牌号稳定返回 200+空，不会漏。

**验证**（09:29 截图）：左栏只剩好友（sarah sun、wxid_91cu83s55id…）和群（老王茶社、ivision大学堂、阿金专属…），麦当劳/招行/公众号/文件传输助手均不再出现。

---

## 2026-12-13

### 问题 1：点"换一批"后整个界面点不动（已修复）

**现象**：点浮动面板右栏"换一批 ↻"后，界面完全点不动，两次复现（18:06、19:32）。表面看应用"健康"：主线程空闲、LLM 请求成功、NSPanel 对象都在，但用户就是点不了。重启应用可恢复。

**诊断链**（排除法）：
1. `sample <pid>` 采样主线程 → 空闲（mach_msg2_trap），不是死循环/死锁
2. `~/.omlx/logs/server.log` → "Chat completion" 请求两次都成功返回，不是 LLM 卡住
3. CGWindowList 脚本查窗口服务器状态 → **所有窗口 `onscreen=false`**：窗口服务器不绘制、不收点击，而应用层 NSWindow 对象正常 → 应用层与窗口服务器层状态脱节
4. 读 `renderRight`（main.swift:1444-1735）全貌 → 找到真根因

**根因**：`renderRight:1560` 约束激活时序 bug。完整因果链：
- 点"换一批" → `showSuggestLoading` → `renderRight` 走 loading 分支（正常）→ 请求成功 → `showSuggestions` 填新建议 → `renderRight` 走建议列表分支
- **1560 行 `sug.widthAnchor.constraint(equalTo: sugCard.widthAnchor)` 在 sug 和 sugCard 均游离（尚未入视图层级、无共同祖先）时激活** → 抛 NSException
- 该代码在 `await MainActor.run` 的 Task 边界内，**NSException 被静默吞掉**：不崩溃、无日志，但 renderRight 中断——右栏旧视图已删、新视图没建完
- 视图层级半途破损 → 窗口服务器标 `onscreen=false` 不绘制不收点击 → 用户点不动
- 重启重建窗口恢复

**修复**：约束延迟激活。循环前收集 `var sugWidthCons: [NSLayoutConstraint] = []`，循环内只 `append` 不激活，等 `sugCard.addArrangedSubview(sugList)` 建好层级后（sug→item→sugList→sugCard 已连通）再 `sugWidthCons.forEach { $0.isActive = true }` 批量激活。

**为什么修时序而不是加异常处理**：用户建议"换一批这里加异常处理"，但真根因是约束时序——修时序让异常根本不发生，比 try-catch 兜底更治本。已 catch 也救不回破损的视图层级。

**待办**：`renderRight` 的 pendingReminder（日历提醒）分支还有 **4 处同款炸弹**（约束激活在前、addArrangedSubview 在后）：1633（card↔calCard）、1649（nameRow↔card）、1655（dl↔card）、1689（btns↔card）。仅有待办提醒时触发，与"换一批"无关，待主因实战验证后一并修（同样用延迟激活模式）。

**教训**：触发条件（点"换一批"）比巧合现象（面板恰好在副屏）更可信。我两次把"点不动"误归因于面板跑到外接屏，被用户纠正："不是屏幕位置的问题，在副屏一开始也能点击的，直到点了右侧的换一批"。

---

### 问题 2：浮动面板"跑"到外接屏（已修复）

**现象**：面板启动时偶尔出现在外接 DELL 屏而非内置主屏。

**根因**：用了 `NSScreen.main` 定位。**`NSScreen.main` ≠ 主屏**——它是当前激活窗口所在的屏，会随焦点飘。debug 日志铁证：10:03 启动 screen=(0,0,1512,982) 内置屏；11:30 启动 screen=(1512,-98,1920,1080) 外接屏。

**概念辨析**（用户追问"是不是有主屏"）：
- **主屏存在**：系统级主显示器 = 带菜单栏的屏，用户可在系统设置里配置，`CGMainDisplayID()`（CoreGraphics 公开 API）可靠获取
- `NSScreen.main` 是当前激活窗口所在屏，**不是主屏**，会飘
- `NSScreen.screens` 顺序苹果不保证主屏在前，`screens.first` 分发到别人机器上不可靠

**修复**（方案 2，用户选定"默认在主屏打开"）：`CGMainDisplayID()` → 匹配 `NSScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]` → 找到主屏 NSScreen，取 `visibleFrame`。先写脚本验证 `CGMainDisplayID()=1` = Built-in `displayID=1` ✓ 再改代码。

**验证**：修复后启动日志 frame=(340,237) screen=(0,0,1512,982) 内置屏 ✓（之后面板在 x=1713 是用户自己拖的，TitleDragView 拖拽自由，方案 2 只保证默认开主屏）。

**回退记录**：先按用户"加个位置记忆"做了方案 1（UserDefaults 存位置 + didMoveNotification 观察者），用户 mid-turn 改方案 2 后一次性回退干净。

---

### 进行中：WebKit pageDidScroll 崩溃隔离测试

**现象**：两次 WebKit `pageDidScroll` 崩溃（16:20:48、17:03:43），macOS 27.2.1。

**状态**：已建 git 基线提交 `59efb73`，做隔离构建——摘除 `webView.navigationDelegate = self` + 删 `extension WebWindow: WKNavigationDelegate` + ⚙ 的 `NSApp.activate`（改 `settingsWindow.show(activate: false)`）。18:03 重启至卡死期间零崩溃；19:53 又重启（含全部修复的新构建），观察期重新计数。

**判定路径**：观察期还崩 → 坐实 macOS 27.2.1 WebKit 系统 bug，帮用户起草 Apple Feedback；不崩 → 逐个加回（先 navigationDelegate 日志，再 ⚙ 激活）定位。

**测试期间临时行为变化**：点 ⚙ 不把应用提前台；webwin didFinish 日志消失。

---

### 诊断工具沉淀

- `sample <pid>`：采样主线程，区分死锁/死循环/空闲
- CGWindowList 脚本（`$CLAUDE_JOB_DIR/tmp/winlist.swift`）：查窗口服务器层 `onscreen` 状态，区分"应用层正常但窗口服务器不绘制"
- `/tmp/wxdesk-debug.log`：UTC 时间戳（本地 +8），记录启动 frame/screen，定位面板位置问题
- `~/.omlx/logs/server.log`："Chat completion" = wx-assistant.py 的 LLM 调用；"Anthropic message" = Claude Code 会话自身
- osascript System Events 坐标是左上原点，NSWindow.frame 是左下原点（y_SE = 屏高 - y_NS - 高）
- screencapture 无屏幕录制权限会失败（"could not create image from rect"），改用 CGWindowList