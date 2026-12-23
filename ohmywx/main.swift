// OhMyWx — OhMyWx菜单栏应用（单二进制版）
// 托管 wx-cli server / wx-assistant bridge；工作台为原生 AppKit 玻璃窗口（设置表单 + 聊天助手侧栏），
// 消息中心仍为 WKWebView 窗口；原悬浮窗 NSPanel 与聊天助手 web 窗口已下线。
import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CryptoKit
import Foundation
import Network
import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
import Vision
import WebKit

let CLI_PORT = 9200
let ASST_PORT = 9300
let CLI_BASE = "http://127.0.0.1:\(CLI_PORT)"
let ASST_BASE = "http://127.0.0.1:\(ASST_PORT)"

let RES = Bundle.main.resourceURL!
// wx-cli 是独立安装的 LaunchAgent 常驻服务（install_wxcli.sh），不内嵌、不由 App 拉起：
// App spawn 它会把「访问微信数据」的 TCC 权限账记到 App 头上，App 重构建就授权失效。
let CLI_BIN = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/wx-cli/wx-cli")
let CLI_LABEL = "com.james.wx-cli"
let ASST_PY = RES.appendingPathComponent("wx-assistant.py")
let CHECK_PY = RES.appendingPathComponent("check_keys.py")
let RECAPTURE_SH = RES.appendingPathComponent("recapture_keys.sh")
let MSG_UI = RES.appendingPathComponent("wx-gui.html")
let DASHBOARD_UI = RES.appendingPathComponent("微信消息智能助手_Dashboard页面.html")
let MAX_ROWS = 50

// ---------- 通用工具 ----------
let dbgLock = NSLock()
var dbgWriteCount = 0
let DEBUG_LOG_URL = URL(fileURLWithPath: "/tmp/ohmywx-debug.log")
let DEBUG_LOG_TTL: TimeInterval = 24 * 3600        // 日志只保留最近 1 天
let DEBUG_LOG_PRUNE_INTERVAL: TimeInterval = 3600  // 最多每小时清理一次
let DEBUG_LOG_MAX_BYTES = 32 * 1024 * 1024         // 兜底上限：异常刷屏时不等满 1 天也清理

/// 发送链路诊断截图目录：OCR 用的原图落盘在这里，供人工核对「日志里的 OCR 结果 ↔ 界面真实内容」
let SHOTS_DIR = "/tmp/ohmywx-shots"
let SHOTS_TTL: TimeInterval = 24 * 3600            // 截图同样只保留最近 1 天

/// 上次清理日志的时间；nil 表示本进程还没清理过（首次写日志即清理）
var lastLogPrune: Date?

/// 过期文件移入回收站（不物理删除，可恢复）
func moveToTrash(_ url: URL) {
    let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
    let ts = Int(Date().timeIntervalSince1970 * 1000)
    let dst = trash.appendingPathComponent("ohmywx-\(url.lastPathComponent).\(ts)")
    try? FileManager.default.moveItem(at: url, to: dst)
}

/// 聊天文件副本目录限额：超过 200MB 时把最久未修改的文件移入回收站，降到 150MB
func enforceFilesCacheLimit(_ folder: URL) {
    let fm = FileManager.default
    guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
    var items: [(url: URL, size: UInt64, mtime: Date)] = []
    var total: UInt64 = 0
    for u in urls {
        guard let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = vals.fileSize, let mtime = vals.contentModificationDate else { continue }
        items.append((u, UInt64(size), mtime))
        total += UInt64(size)
    }
    let maxBytes: UInt64 = 200 * 1024 * 1024
    guard total > maxBytes else { return }
    items.sort { $0.mtime < $1.mtime }
    let target: UInt64 = 150 * 1024 * 1024
    for it in items where total > target {
        moveToTrash(it.url)
        total = total > it.size ? total - it.size : 0
    }
}

/// 去重归一化键：去首尾/连续空白、去常见中英文标点、小写。
/// 同一件事换标点/空格复述（「明天开会。」vs「明天开会」）视为同一条。
func dedupeKey(_ s: String) -> String {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    t = t.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
    let punct = CharacterSet(charactersIn: "。，、！？；：·.!,?;:\"'“”‘’()（）[]【】「」《》")
    t = t.components(separatedBy: punct).joined()
    return t.lowercased()
}

func dbg(_ s: String) {
    let line = "\(Date()) \(s)\n"
    NSLog("ohmywx %@", s)   // 统一日志原子写；文件写并发会丢行，诊断不可信
    dbgLock.lock()
    defer { dbgLock.unlock() }
    dbgWriteCount += 1
    if lastLogPrune == nil || Date().timeIntervalSince(lastLogPrune!) > DEBUG_LOG_PRUNE_INTERVAL {
        pruneDebugLogLocked()   // 进程首次写日志 / 每小时：按 1 天裁剪
    } else if dbgWriteCount % 100 == 0,
              let size = try? DEBUG_LOG_URL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > DEBUG_LOG_MAX_BYTES {
        pruneDebugLogLocked()   // 兜底：异常刷屏时不等满 1 天
    }
    if let h = try? FileHandle(forWritingTo: DEBUG_LOG_URL) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: DEBUG_LOG_URL)
    }
}

/// 日志按时间裁剪：只保留最近 1 天的行。
/// 做法是把整份旧日志移入回收站（可恢复，不做物理删除），再写回保留下来的部分。
/// 行首是 `dbg` 写入的 `Date().description`（固定 25 字符，UTC），解析不出时间的行一并丢弃。
/// 调用方必须已持有 dbgLock。
func pruneDebugLogLocked() {
    lastLogPrune = Date()
    dbgWriteCount = 0
    guard let text = try? String(contentsOf: DEBUG_LOG_URL, encoding: .utf8) else { return }
    let all = Array(text.split(separator: "\n", omittingEmptySubsequences: false))
    let cutoff = Date().addingTimeInterval(-DEBUG_LOG_TTL)
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    let kept = all.filter { line in
        guard line.count >= 25, let d = fmt.date(from: String(line.prefix(25))) else { return false }
        return d >= cutoff
    }
    guard kept.count < all.count else { return }   // 没有过期行，不动文件
    moveToTrash(DEBUG_LOG_URL)
    let body = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
    try? Data(body.utf8).write(to: DEBUG_LOG_URL)
    NSLog("ohmywx log pruned: kept %d/%d lines", kept.count, all.count)
}

/// 供 App 启动等场景显式调用（dbg 内部走的是无锁版本）
func pruneDebugLog() {
    dbgLock.lock()
    defer { dbgLock.unlock() }
    pruneDebugLogLocked()
}

/// 目录按时间清理：修改时间超过 ttl 的文件移入回收站（不物理删除，可恢复）
func enforceDirTTLLimit(_ folder: URL, ttl: TimeInterval) {
    let fm = FileManager.default
    guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
    let cutoff = Date().addingTimeInterval(-ttl)
    for u in urls {
        if let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, mtime < cutoff {
            moveToTrash(u)
        }
    }
}

func healthOK(_ url: String) async -> Bool {
    guard let u = URL(string: url) else { return false }
    do {
        var req = URLRequest(url: u)
        req.timeoutInterval = 2
        let (_, r) = try await URLSession.shared.data(for: req)
        return (r as? HTTPURLResponse)?.statusCode == 200
    } catch { return false }
}

func runCapture(_ path: String, _ args: [String]) async -> (Int32, String) {
    await withCheckedContinuation { cont in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var out = Data()
        pipe.fileHandleForReading.readabilityHandler = { h in out.append(h.availableData) }
        p.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            cont.resume(returning: (p.terminationStatus, String(data: out, encoding: .utf8) ?? ""))
        }
        try? p.run()
    }
}

// ---------- 服务管理（wx-cli server / 助手 bridge） ----------
class Services {
    static let shared = Services()
    var asstProc: Process?
    var cliHealthy = false   // refreshKeyStatus 每 15s 刷新，菜单状态用
    /// 本 App 配套编译通过的 wx-cli 版本。改这里要同步改 install_wxcli.sh 的 EXPECT_WXCLI_VERSION。
    ///
    /// 只比对是否相同、不比较大小：wx-cli 与 App 一起打包分发，版本对不上就说明服务
    /// 没跟着更新（真实踩过：二进制换了、launchd 里的进程还是老的，接口按旧代码跑，
    /// 排查时版本串看着却一样）。
    static let expectedWxCliVersion = "0.7.5"
    /// 菜单与设置页用；nil 表示版本正常。
    var cliVersionWarning: String?

    /// 拉 health 校验 wx-cli 版本，同时返回服务是否就绪。
    func checkCLIVersion() async -> (ok: Bool, warning: String?) {
        guard let u = URL(string: CLI_BASE + "/api/v1/health") else { return (false, nil) }
        do {
            var req = URLRequest(url: u)
            req.timeoutInterval = 2
            let (data, r) = try await URLSession.shared.data(for: req)
            guard (r as? HTTPURLResponse)?.statusCode == 200,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (false, nil)
            }
            // cli_version 形如 "0.7.5 (74bbe13 2026-12-21)"，取第一个空格前的版本段
            let full = (j["cli_version"] as? String) ?? ""
            let running = full.split(separator: " ").first.map(String.init) ?? ""
            let warning: String?
            if running.isEmpty {
                warning = "wx-cli 版本未知，请重跑安装脚本"
            } else if running != Self.expectedWxCliVersion {
                warning = "wx-cli 版本不匹配：服务 \(running)，本 App 配套 \(Self.expectedWxCliVersion)"
            } else {
                warning = nil
            }
            return (true, warning)
        } catch {
            return (false, nil)
        }
    }

    @MainActor func ensureCLI() async -> Bool {
        if await healthOK(CLI_BASE + "/api/v1/health") { return true }
        // 用 launchctl kickstart 让 launchd 拉起服务，而不是自己 spawn ——
        // spawn 的子进程访问微信容器会把 TCC 权限账记到 App 头上（弹窗 + 重构建失效）。
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "gui/\(getuid())/\(CLI_LABEL)"]
        try? p.run()
        // 冷启动要解密全部消息数据库，留足 20s
        for _ in 0..<40 where !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await healthOK(CLI_BASE + "/api/v1/health") { return true }
        }
        return await healthOK(CLI_BASE + "/api/v1/health")
    }

    @MainActor func ensureAssistant() async -> Bool {
        if await healthOK(ASST_BASE + "/api/config") { return true }
        if asstProc != nil { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", ASST_PY.path]
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("ohmywx-asst.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        p.standardOutput = try? FileHandle(forWritingTo: logURL)
        p.standardError = p.standardOutput
        do { try p.run() } catch {
            dbg("ensureAssistant: spawn failed \(error.localizedDescription)")
            return false
        }
        asstProc = p
        for _ in 0..<15 where !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await healthOK(ASST_BASE + "/api/config") { return true }
        }
        return await healthOK(ASST_BASE + "/api/config")
    }

    /// 重抓密钥后重启 wx-cli（server stop 只走 HTTP + 状态文件，不碰微信容器，无 TCC 问题；
    /// 拉起走 ensureCLI 的 launchctl kickstart）
    @MainActor func restartCLI() async {
        _ = await runCapture(CLI_BIN.path, ["server", "stop", "--server-url", CLI_BASE])
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        _ = await ensureCLI()
    }

    func stopAll() {
        asstProc?.terminate()   // wx-cli 是独立服务，App 退出不动它
    }
}

// ---------- 内嵌 Web 窗口 ----------
class WebWindow: NSObject {
    let window: NSWindow
    let webView: WKWebView
    let loadURL: URL
    var onWindowClose: (() -> Void)?

    /// nativeLook=true：毛玻璃底 + 系统工具栏（消息中心用）
    init(title: String, size: NSSize, url: URL, nativeLook: Bool = false) {
        loadURL = url
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        webView = WKWebView(frame: window.contentView!.bounds)
        super.init()
        // 崩溃隔离测试：暂摘 navigationDelegate（今天 16:1x 加入的唯一 WebKit 侧改动，测试后恢复）
        window.title = title
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        if nativeLook {
            window.appearance = NSAppearance(named: .vibrantLight)   // 强制浅色，毛玻璃不随壁纸变深
            let effect = NSVisualEffectView(frame: window.contentView!.bounds)
            effect.material = .sidebar
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.autoresizingMask = [.width, .height]
            window.contentView = effect
            webView.setValue(false, forKey: "drawsBackground")
            effect.addSubview(webView)
            webView.autoresizingMask = [.width, .height]

            let toolbar = NSToolbar(identifier: "ohmywx.toolbar")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        } else {
            window.contentView = webView
            webView.autoresizingMask = [.width, .height]
        }
    }

    @MainActor func show(activate: Bool = true) {
        if !window.isVisible {
            // .reloadIgnoringLocalCacheData：WKWebView 会把页面缓存到 ~/Library/Caches/<bundle-id>/，
            // 改 UI 后磁盘 HTML 已更新但 WebView 仍加载旧缓存（本地调试必踩）。防缓存根治。
            var req = URLRequest(url: loadURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("no-cache, no-store, must-revalidate", forHTTPHeaderField: "Cache-Control")
            webView.load(req)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        if activate { NSApp.activate(ignoringOtherApps: true) }
    }

    @objc func toolbarSettings() {
        webView.evaluateJavaScript("openSettings()")
    }
}

extension WebWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        onWindowClose?()
    }
}

extension WebWindow: NSToolbarDelegate {
    static let gearID = NSToolbarItem.Identifier("ohmywx.gear")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, WebWindow.gearID]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == WebWindow.gearID else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.image = NSImage(systemSymbolName: "gear", accessibilityDescription: "设置")
        item.label = "设置"
        item.toolTip = "设置"
        item.target = self
        item.action = #selector(toolbarSettings)
        return item
    }
}

// ---------- 聊天助手（工作台侧栏，原悬浮窗视图树） ----------
struct QuoteMessage {
    let replyText: String
    let referSender: String
    let referContent: String
    let referType: Int
}

/// 微信个人名片（type 42 / 引用 refer_type 42）：XML <msg .../> 提取昵称、微信号、地区与头像
struct ContactCard {
    let nickname: String
    let username: String
    let alias: String
    let region: String
    let avatarURL: String?

    init?(xml: String) {
        guard xml.contains("<msg"),
              let re = try? NSRegularExpression(pattern: #"(\w+)="([^"]*)""#) else { return nil }
        let ns = xml as NSString
        var attrs: [String: String] = [:]
        for m in re.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1))
            let raw = ns.substring(with: m.range(at: 2))
            attrs[key] = raw
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
        }
        let uname = attrs["username"] ?? ""
        let nick = attrs["nickname"] ?? ""
        guard !uname.isEmpty || !nick.isEmpty else { return nil }
        self.username = uname
        self.nickname = nick.isEmpty ? uname : nick
        self.alias = attrs["alias"] ?? ""
        self.region = [attrs["province"] ?? "", attrs["city"] ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        let url = attrs["smallheadimgurl"] ?? attrs["bigheadimgurl"] ?? ""
        self.avatarURL = url.isEmpty ? nil : url
    }

    var summary: String {
        var parts = ["[名片] \(nickname)"]
        if !alias.isEmpty { parts.append("微信号：\(alias)") }
        if !region.isEmpty { parts.append(region) }
        return parts.joined(separator: " · ")
    }
}

/// 解析微信系统消息 XML（sysmsgtemplate）：入群邀请、群公告变更等。
/// 提取 <template> CDATA 中的文本，替换 $变量$ 为 link_list 中的实际值。
struct SysmsgTemplate {
    static func parse(_ xml: String) -> String? {
        guard xml.contains("<sysmsg") else { return nil }

        // 提取 <template><![CDATA[...]]></template>
        guard let tmplRange = xml.range(of: #"<template><!\[CDATA\["#, options: .regularExpression),
              let tmplEnd = xml.range(of: "]]></template>", range: tmplRange.upperBound..<xml.endIndex)
        else { return nil }

        var text = String(xml[tmplRange.upperBound..<tmplEnd.lowerBound])

        // 从 link_list 提取变量值
        var vars: [String: String] = [:]
        let linkPattern = #"<link name="([^"]+)"[^>]*>.*?</link>"#
        if let re = try? NSRegularExpression(pattern: linkPattern, options: .dotMatchesLineSeparators) {
            let ns = xml as NSString
            for match in re.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: match.range(at: 1))
                let block = ns.substring(with: match.range(at: 0))
                // 提取 member 中的 username 或其他子标签文本
                if let memberRe = try? NSRegularExpression(pattern: #"<(\w+)><!\[CDATA\[(.*?)\]\]></\1>"#, options: .dotMatchesLineSeparators) {
                    let memberNs = block as NSString
                    for mm in memberRe.matches(in: block, range: NSRange(location: 0, length: memberNs.length)) {
                        let val = memberNs.substring(with: mm.range(at: 2))
                        if !val.isEmpty {
                            vars[name] = val
                            break
                        }
                    }
                }
            }
        }

        // 替换 $name$ 变量
        for (name, val) in vars {
            text = text.replacingOccurrences(of: "$\(name)$", with: val)
        }

        // 清理未替换的变量和多余空白
        text = text.replacingOccurrences(of: #"\$\w+\$"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return text.isEmpty ? nil : text
    }
}

struct FileMessage {
    let title: String
    let fileExt: String
    let fileSize: Int64
}

/// 49 类分享卡片：公众号文章链接、视频号、小程序、合并转发聊天记录。
/// wx-cli 已在 content.Link / content.ChannelVideo 中解析出结构化字段，
/// 不能再被 TYPE_LABEL[49] 的「[小程序/链接]」覆盖。
struct ShareCard {
    enum Kind { case link, channel, miniProgram, merged }
    let kind: Kind
    let title: String
    let detail: String       // 链接摘要 / 视频号完整文案
    let author: String       // 视频号作者昵称
    let durationText: String // 视频号时长，如 12:11
    let url: URL?            // 网页链接
    let coverUrl: URL?       // 视频号封面

    var kindLabel: String {
        switch kind {
        case .link: return "链接"
        case .channel: return "视频号"
        case .miniProgram: return "小程序"
        case .merged: return "聊天记录"
        }
    }

    var badgeText: String {
        switch kind {
        case .link: return "🔗 网页链接"
        case .channel: return "▶ 视频号"
        case .miniProgram: return "▣ 小程序"
        case .merged: return "📋 聊天记录"
        }
    }

    var previewText: String { "[\(kindLabel)] \(title)" }

    /// 传给 Python 后端的单条消息文本（含视频号完整文案，供建议/日程/待办/总结分析）
    var analysisText: String {
        var parts = ["[\(kindLabel)] \(title)"]
        if !author.isEmpty { parts.append("作者：\(author)") }
        if !durationText.isEmpty { parts.append("时长：\(durationText)") }
        if !detail.isEmpty { parts.append(detail) }
        if let url { parts.append(url.absoluteString) }
        return parts.joined(separator: "\n")
    }
}

private func xmlTagValue(_ name: String, in xml: String) -> String {
    guard let regex = try? NSRegularExpression(pattern: "<\(name)(?:\\s[^>]*)?>([\\s\\S]*?)</\(name)>"),
          let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
          let r = Range(match.range(at: 1), in: xml) else { return "" }
    var s = String(xml[r])
    if s.hasPrefix("<![CDATA[") && s.hasSuffix("]]>") {
        s = String(s.dropFirst(9).dropLast(3))
    }
    return decodeXmlEntities(s).trimmingCharacters(in: .whitespacesAndNewlines)
}

func decodeXmlEntities(_ s: String) -> String {
    var out = s
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&apos;", with: "'")
    // 数字实体（如 &#xA; / &#10;）
    if let regex = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);") {
        let matches = regex.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed()
        for m in matches {
            guard let full = Range(m.range, in: out), let codeR = Range(m.range(at: 1), in: out) else { continue }
            let token = String(out[codeR])
            let hex = token.hasPrefix("x")
            let valStr = hex ? String(token.dropFirst()) : token
            if let code = UInt32(valStr, radix: hex ? 16 : 10), let scalar = Unicode.Scalar(code) {
                out.replaceSubrange(full, with: String(Character(scalar)))
            }
        }
    }
    return out.replacingOccurrences(of: "&amp;", with: "&")
}

func parseShareCard(from m: [String: Any]) -> ShareCard? {
    guard (m["msg_type"] as? Int) == 49 else { return nil }
    let content = m["content"] as? [String: Any] ?? [:]
    if let link = content["Link"] as? [String: Any],
       let urlStr = link["url"] as? String, !urlStr.isEmpty {
        let title = (link["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ShareCard(
            kind: .link,
            title: title.isEmpty ? "网页链接" : title,
            detail: link["des"] as? String ?? "",
            author: "", durationText: "",
            url: URL(string: urlStr), coverUrl: nil)
    }
    if let ch = content["ChannelVideo"] as? [String: Any] {
        let raw = ch["raw_xml"] as? String ?? ""
        var author = "", desc = "", dur = ""
        var cover: URL? = nil
        if let start = raw.range(of: "<finderFeed"),
           let end = raw.range(of: "</finderFeed>", range: start.upperBound..<raw.endIndex) {
            let feed = String(raw[start.lowerBound..<end.upperBound])
            author = xmlTagValue("nickname", in: feed)
            desc = xmlTagValue("desc", in: feed)
            let coverStr = xmlTagValue("coverUrl", in: feed)
            if !coverStr.isEmpty { cover = URL(string: coverStr) }
            let secs = Int(Double(xmlTagValue("videoPlayDuration", in: feed)) ?? 0)
            if secs > 0 {
                dur = String(format: "%d:%02d", secs / 60, secs % 60)
            }
        }
        var title = (ch["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasPrefix("当前版本不支持") || title.isEmpty {
            title = desc.split(separator: "\n").first.map(String.init) ?? (author.isEmpty ? "视频号" : "\(author)的视频号")
        }
        return ShareCard(
            kind: .channel, title: title, detail: desc,
            author: author, durationText: dur, url: nil, coverUrl: cover)
    }
    if let mp = content["MiniProgram"] as? [String: Any] {
        let title = (mp["title"] as? String ?? "小程序").trimmingCharacters(in: .whitespacesAndNewlines)
        let page = (mp["url"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return ShareCard(kind: .miniProgram, title: title, detail: "", author: "",
                         durationText: "", url: page, coverUrl: nil)
    }
    if let merged = content["MergedMessages"] as? [String: Any] {
        let title = (merged["title"] as? String ?? "聊天记录").trimmingCharacters(in: .whitespacesAndNewlines)
        return ShareCard(kind: .merged, title: title, detail: "", author: "",
                         durationText: "", url: nil, coverUrl: nil)
    }
    return nil
}

struct LiveMessage {
    let talker: String
    let talkerName: String
    let sender: String
    let text: String
    let type: Int
    let outgoing: Bool
    let time: Date
    let serverId: Int64?
    let quote: QuoteMessage?
    let file: FileMessage?
    let share: ShareCard?
}

let TYPE_LABEL: [Int: String] = [
    3: "[图片]", 6: "[文件]", 34: "[语音]", 42: "[名片]", 43: "[视频]", 47: "[表情]",
    49: "[小程序/链接]", 50: "[语音/视频通话]", 10000: "[系统消息]",
]

func cleanName(_ s: String) -> String {
    s.components(separatedBy: "（").first?.trimmingCharacters(in: .whitespaces) ?? s
}

/// 待确认列表与 Dashboard 的「原消息」简短摘要：
/// 图片/表情/视频等只显示类型标签，不暴露 md5 哈希或原始 XML；长文案与多行文本折叠截断。
func briefSourcePreview(_ text: String) -> String {
    let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return "" }
    let lower = s.lowercased()
    for (prefix, label) in [("[image", "[图片]"), ("[emoji", "[表情]"), ("[video", "[视频]"),
                            ("[voice", "[语音]"), ("[location", "[位置]")] {
        if lower.hasPrefix(prefix) { return label }
    }
    var out = s
    if out.contains("<msg") || out.contains("<emoji") || out.contains("<?xml") {
        out = out.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }
    out = out.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if out.count > 120 { out = String(out.prefix(120)) + "…" }
    return out
}

/// 明确的服务/系统账号。wx-cli 的 private 只表示“非群聊”，不能区分好友与服务号；
/// 自定义微信号的真好友仍需保留，不能简单按 wxid_ 前缀白名单过滤。
let SERVICE_ACCOUNT_IDS: Set<String> = [
    "weixin",                       // 微信团队
    "notifymessage",                // 服务通知
    "qqsafe",                       // QQ 安全中心
    "mphelper",                     // 公众平台安全助手
    "weixinguanhaozhushou",         // 微信公众平台
    "wa_app_kefu_message",          // 应用客服消息
    "brandsessionholder",
    "brandservicesessionholder",
]

/// 左栏只显示个人好友、群和文件传输助手（filehelper 属用户自有跨设备会话，保留以便传文件/测试），其余服务号/系统号不展示。
func isFriendOrGroup(_ u: String) -> Bool {
    if u.isEmpty || SERVICE_ACCOUNT_IDS.contains(u) { return false }
    if u.contains("@placeholder") || u.hasSuffix("@qy_u") { return false }
    if u.hasPrefix("gh_") { return false }
    return true
}

func avatarColor(_ name: String) -> NSColor {
    var h: UInt64 = 5381
    for c in name.utf8 { h = (h &<< 5) &+ h &+ UInt64(c) }
    return NSColor(hue: CGFloat(h % 360) / 360.0, saturation: 0.45, brightness: 0.85, alpha: 1)
}

/// 与「微信消息智能助手」高保真原型一致的设计令牌（doc/微信消息智能助手_高保真HTML原型.html）
enum UI {
    // 基础色（对齐 Dashboard HTML 风格：#318ce7 商务蓝 + #203047 墨蓝文字）
    static let text = NSColor(calibratedRed: 0x20/255, green: 0x30/255, blue: 0x47/255, alpha: 1)    // #203047 墨蓝主文字
    static let dim = NSColor(calibratedRed: 0x78/255, green: 0x86/255, blue: 0x9a/255, alpha: 1)    // #78869a 灰蓝次要
    static let bg = NSColor(calibratedRed: 0xf5/255, green: 0xf7/255, blue: 0xfa/255, alpha: 1)    // #f5f7fa 浅灰蓝底
    static let card = NSColor.white
    static let input = NSColor(calibratedRed: 0xfb/255, green: 0xfc/255, blue: 0xfe/255, alpha: 1) // #fbfcfe 输入区底
    static let blue = NSColor(calibratedRed: 0x31/255, green: 0x8c/255, blue: 0xe7/255, alpha: 1)   // #318ce7 Dashboard 主蓝
    static let blueStrong = NSColor(calibratedRed: 0x23/255, green: 0x78/255, blue: 0xcc/255, alpha: 1) // #2378cc 深蓝 hover/选中
    static let green = NSColor(calibratedRed: 0x22/255, green: 0xa8/255, blue: 0x66/255, alpha: 1)   // #22a866 Dashboard 绿
    static let red = NSColor(calibratedRed: 0xd9/255, green: 0x4a/255, blue: 0x4a/255, alpha: 1)    // #d94a4a Dashboard 红
    static let warn = NSColor(calibratedRed: 0xc9/255, green: 0x89/255, blue: 0x25/255, alpha: 1)   // #c98925 Dashboard 琥珀

    // 原型专属色（对齐 Dashboard 蓝灰体系）
    static let pale = NSColor(calibratedRed: 0xea/255, green: 0xf4/255, blue: 0xff/255, alpha: 1)          // #eaf4ff 浅蓝（选中/quick/cardicon）
    static let line = NSColor(calibratedRed: 0xe5/255, green: 0xeb/255, blue: 0xf2/255, alpha: 1)          // #e5ebf2 Dashboard 分隔线
    static let panelBorder = NSColor(calibratedRed: 0xe5/255, green: 0xeb/255, blue: 0xf2/255, alpha: 1)   // #e5ebf2 Dashboard 边框
    static let bubbleIn = NSColor(calibratedRed: 0xf7/255, green: 0xfa/255, blue: 0xfd/255, alpha: 1)      // #f7fafd 对方气泡（Dashboard 浅蓝白）
    static let bubbleOut = NSColor(calibratedRed: 0x31/255, green: 0x8c/255, blue: 0xe7/255, alpha: 1)     // #318ce7 我方气泡（Dashboard 蓝底白字）
    static let bubbleOutText = NSColor.white                                                                // 我方气泡文字色
    static let preview = NSColor(calibratedRed: 0x7b/255, green: 0x84/255, blue: 0x92/255, alpha: 1)       // #7b8492 预览文字
    static let timeText = NSColor(calibratedRed: 0x9a/255, green: 0xa3/255, blue: 0xb2/255, alpha: 1)      // #9aa3b2 时间文字
    static let footText = NSColor(calibratedRed: 0x50/255, green: 0x60/255, blue: 0x75/255, alpha: 1)      // #506075 Dashboard 底部文字
    static let alarmRed = NSColor(calibratedRed: 0xd6/255, green: 0x5b/255, blue: 0x5b/255, alpha: 1)      // #d65b5b 闹钟
    static let online = NSColor(calibratedRed: 0x28/255, green: 0xb8/255, blue: 0x75/255, alpha: 1)        // #28b875 Dashboard 在线绿
    static let quickBlue = NSColor(calibratedRed: 0x23/255, green: 0x78/255, blue: 0xcc/255, alpha: 1)     // #2378cc 一键发送字色
    static let tagBg = NSColor(calibratedRed: 0xea/255, green: 0xf4/255, blue: 0xff/255, alpha: 1)         // #eaf4ff tag 底
    static let tagText = NSColor(calibratedRed: 0x23/255, green: 0x78/255, blue: 0xcc/255, alpha: 1)       // #2378cc tag 字
    static let eventBg = NSColor(calibratedRed: 0xf1/255, green: 0xf6/255, blue: 0xfd/255, alpha: 1)       // #f1f6fd Dashboard event 卡底
    static let eventBorder = NSColor(calibratedRed: 0xd8/255, green: 0xe5/255, blue: 0xf2/255, alpha: 1)   // #d8e5f2 Dashboard event 卡边
    static let suggestBg = NSColor(calibratedRed: 0xf8/255, green: 0xf9/255, blue: 0xfb/255, alpha: 1)     // #f8f9fb suggestion 底
    static let aiheadBg = NSColor(calibratedRed: 0xfb/255, green: 0xfc/255, blue: 0xfe/255, alpha: 1)      // #fbfcfe AI 头底
    static let aiheadBorder = NSColor(calibratedRed: 0xef/255, green: 0xf1/255, blue: 0xf4/255, alpha: 1)  // #eff1f4 AI 头边
    static let aicardBorder = NSColor(calibratedRed: 0xef/255, green: 0xf0/255, blue: 0xf2/255, alpha: 1)  // #eff0f2 AI 卡边
    static let secondaryText = NSColor(calibratedRed: 0x4b/255, green: 0x55/255, blue: 0x63/255, alpha: 1) // #4b5563 secondary 字
    static let secondaryBorder = NSColor(calibratedRed: 0xe1/255, green: 0xe6/255, blue: 0xed/255, alpha: 1)// #e1e6ed secondary 边
    static let hoverBg = NSColor(calibratedRed: 0xf3/255, green: 0xf8/255, blue: 0xfd/255, alpha: 1)       // #f3f8fd Dashboard hover
    static let navText = NSColor(calibratedRed: 0x68/255, green: 0x77/255, blue: 0x8b/255, alpha: 1)       // #68778b Dashboard 侧栏菜单字
    static let faint = NSColor(calibratedRed: 0xa0/255, green: 0xaa/255, blue: 0xbb/255, alpha: 1)         // #a0aabb Dashboard 分组标签
    static let toastBg = NSColor(calibratedRed: 0x27/255, green: 0x38/255, blue: 0x4d/255, alpha: 1)       // #27384d Dashboard toast 底

    // 头像渐变（对齐 Dashboard 蓝系）
    static let avatarFrom = NSColor(calibratedRed: 0x70/255, green: 0xba/255, blue: 0xff/255, alpha: 1)    // #70baff
    static let avatarTo = NSColor(calibratedRed: 0x31/255, green: 0x8c/255, blue: 0xe7/255, alpha: 1)      // #318ce7 Dashboard 主蓝
    static let avatarGreenFrom = NSColor(calibratedRed: 0x8b/255, green: 0xe3/255, blue: 0xad/255, alpha: 1)// #8be3ad
    static let avatarGreenTo = NSColor(calibratedRed: 0x42/255, green: 0xc7/255, blue: 0x7e/255, alpha: 1) // #42c77e
    static let avatarGray = NSColor(calibratedRed: 0xe9/255, green: 0xed/255, blue: 0xf3/255, alpha: 1)    // #e9edf3
    static let avatarGrayText = NSColor(calibratedRed: 0x64/255, green: 0x74/255, blue: 0x8b/255, alpha: 1)// #64748b
    static let miniFrom = NSColor(calibratedRed: 0x75/255, green: 0xb8/255, blue: 0xf6/255, alpha: 1)      // #75b8f6 对方小头像
    static let miniTo = NSColor(calibratedRed: 0xa8/255, green: 0xb8/255, blue: 0xc9/255, alpha: 1)        // #a8b8c9 我方小头像

    // 兼容旧引用
    static let border = panelBorder
    static let sel = pale
    static let ghost = hoverBg
    static let me = bubbleOut
}

class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

let IMAGE_CACHE = NSCache<NSString, NSImage>()

/// 会话/消息头像：有 avatar_url 时显示真实头像，否则保留文字占位。
final class AvatarView: NSView {
    let imageView = NSImageView()
    let textLabel = NSTextField(labelWithString: "?")
    private var loadToken = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.masksToBounds = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        textLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        textLabel.textColor = .white
        textLabel.alignment = .center
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        addSubview(textLabel)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            textLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, color: NSColor, imageURL: String? = nil) {
        loadToken += 1
        let token = loadToken
        imageView.image = nil
        textLabel.stringValue = text.isEmpty ? "?" : String(text.prefix(1))
        textLabel.isHidden = false
        layer?.backgroundColor = color.cgColor
        guard let imageURL, let url = URL(string: imageURL),
              ["http", "https"].contains(url.scheme ?? "") else { return }
        if let cached = IMAGE_CACHE.object(forKey: url.absoluteString as NSString) {
            imageView.image = cached
            textLabel.isHidden = true
            return
        }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = NSImage(data: data) else { return }
            IMAGE_CACHE.setObject(image, forKey: url.absoluteString as NSString)
            wxOnMain { [weak self] in
                guard let self, self.loadToken == token else { return }
                self.imageView.image = image
                self.textLabel.isHidden = true
            }
        }
    }
}

func mediaURL(serverId: Int64, talker: String) -> URL? {
    guard var components = URLComponents(string: CLI_BASE + "/api/v1/media") else { return nil }
    components.queryItems = [
        URLQueryItem(name: "server_id", value: String(serverId)),
        URLQueryItem(name: "talker", value: talker),
    ]
    return components.url
}

/// 图片原图预览窗口。复用同一个窗口，避免连续查看图片时堆积窗口。
final class ImagePreviewWindowController {
    static let shared = ImagePreviewWindowController()
    private var window: NSWindow?
    private var imageView: NSImageView?

    func show(_ image: NSImage) {
        if window == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false)
            win.title = "图片预览"
            win.isReleasedWhenClosed = false
            win.backgroundColor = NSColor(white: 0.12, alpha: 1)
            let view = NSImageView(frame: .zero)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.autoresizingMask = [.width, .height]
            win.contentView = view
            imageView = view
            window = win
        }
        let visible = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        let source = image.size
        let scale = min(1, visible.width * 0.82 / source.width, visible.height * 0.78 / source.height)
        let size = CGSize(width: max(320, source.width * scale), height: max(240, source.height * scale))
        imageView?.image = image
        window?.contentAspectRatio = size
        window?.setContentSize(size)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// 图片/文件 vLLM 分析结果悬浮窗：独立窗口完整展示，支持滚动与选中复制。
final class MediaSummaryWindowController: NSObject, NSWindowDelegate {
    static let shared = MediaSummaryWindowController()
    private var window: NSWindow?
    private var titleLabel: NSTextField!
    private var textView: NSTextView!
    private var pollToken = 0

    func show(serverId: Int64, talker: String, fileTitle: String?, isImage: Bool) {
        if window == nil { buildWindow() }
        pollToken += 1
        let token = pollToken
        window?.title = isImage ? "图片内容分析" : "文件内容分析"
        titleLabel.stringValue = fileTitle ?? (isImage ? "图片" : "未命名文件")
        textView.string = "正在读取分析结果…"
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { await poll(serverId: serverId, talker: talker, token: token, attempt: 0) }
    }

    private func buildWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.appearance = NSAppearance(named: .aqua)   // 固定浅色，避免深色模式下文本区变黑底黑字
        win.backgroundColor = .white
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.white.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = UI.text
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = true
        tv.backgroundColor = .white
        tv.insertionPointColor = UI.text
        tv.font = .systemFont(ofSize: 13)
        tv.textColor = UI.text
        tv.textContainerInset = NSSize(width: 10, height: 10)
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        content.addSubview(title)
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        win.contentView = content
        titleLabel = title
        textView = tv
        window = win
    }

    func windowWillClose(_ notification: Notification) {
        pollToken += 1   // 关闭窗口即停止轮询
    }

    @MainActor private func poll(serverId: Int64, talker: String, token: Int, attempt: Int) async {
        guard token == pollToken, window?.isVisible == true else { return }
        var comps = URLComponents(string: ASST_BASE + "/api/media_summary")!
        comps.queryItems = [
            URLQueryItem(name: "server_id", value: String(serverId)),
            URLQueryItem(name: "contact", value: talker),
        ]
        let res = await Bridge.get(comps.url!.path + "?" + (comps.percentEncodedQuery ?? ""), timeout: 15)
        guard token == pollToken, window?.isVisible == true else { return }
        if res?["status"] as? String == "ok", let s = res?["summary"] as? String, !s.isEmpty {
            textView.string = s
            return
        }
        if let err = res?["error"] as? String, res?["status"] as? String == "failed" {
            textView.string = "解析失败：\(err)"
            return
        }
        if res?["status"] as? String == "missing" {
            textView.string = "未找到该媒体原件（可能已过期或不在本地）。"
            return
        }
        textView.string = "正在用 vLLM 解析内容…（已等待 \((attempt + 1) * 3 / 2) 秒，大图或长文档可能需要 1~2 分钟）"
        if attempt < 80 {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await poll(serverId: serverId, talker: talker, token: token, attempt: attempt + 1)
        } else {
            textView.string = "解析时间较长，仍在后台处理。可稍后重新打开查看，或点击「回复 / 总结」触发完整分析。"
        }
    }
}

extension Notification.Name {
    static let wxMessageImageDidResize = Notification.Name("wxMessageImageDidResize")
    static let wxSenderActivity = Notification.Name("wxSenderActivity")
}

/// 消息图片：先占位，媒体接口返回后按原图比例显示，内存缓存避免重复下载；点击查看原图。
final class MessageImageView: NSView {
    let imageView = NSImageView()
    let placeholder = NSTextField(labelWithString: "图片加载中…")
    private var widthC: NSLayoutConstraint!
    private var heightC: NSLayoutConstraint!
    private var loadToken = 0
    private var loadedImage: NSImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.backgroundColor = UI.bubbleIn.cgColor
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        placeholder.font = .systemFont(ofSize: 12)
        placeholder.textColor = UI.dim
        placeholder.alignment = .center
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        addSubview(placeholder)
        toolTip = "对方图片可在消息 ••• 菜单中查看原图"
        widthC = widthAnchor.constraint(equalToConstant: 220)
        heightC = heightAnchor.constraint(equalToConstant: 120)
        NSLayoutConstraint.activate([
            widthC, heightC,
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func load(serverId: Int64, talker: String) {
        loadToken += 1
        let token = loadToken
        guard let url = mediaURL(serverId: serverId, talker: talker) else { return }
        if let cached = IMAGE_CACHE.object(forKey: url.absoluteString as NSString) {
            apply(cached)
            return
        }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = NSImage(data: data) else {
                wxOnMain { [weak self] in
                    guard let self, self.loadToken == token else { return }
                    self.placeholder.stringValue = "图片暂不可用"
                }
                return
            }
            IMAGE_CACHE.setObject(image, forKey: url.absoluteString as NSString)
            wxOnMain { [weak self] in
                guard let self, self.loadToken == token else { return }
                self.apply(image)
            }
        }
    }

    private func apply(_ image: NSImage) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = min(1, 240 / size.width, 240 / size.height)
        widthC.constant = max(80, size.width * scale)
        heightC.constant = max(60, size.height * scale)
        loadedImage = image
        imageView.image = image
        placeholder.isHidden = true
        NotificationCenter.default.post(name: .wxMessageImageDidResize, object: nil)
    }
}

/// 文件消息卡片：wx-cli 将文件保存在 content.File，不能按普通 appmsg 显示成“[小程序/链接]”。
/// 对方发来的文件通过消息 ••• → 打开，读取本机附件原件后交给系统默认程序。
final class MessageFileView: NSView {
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "doc.fill", accessibilityDescription: "文件")
        icon.symbolConfiguration = .init(pointSize: 24, weight: .regular)
        icon.contentTintColor = UI.blue
        icon.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = UI.text
        titleLabel.maximumNumberOfLines = 2
        titleLabel.preferredMaxLayoutWidth = 200
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = UI.dim

        let textStack = NSStackView(views: [titleLabel, metaLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let stack = NSStackView(views: [icon, textStack])
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        toolTip = "对方文件可在消息 ••• 菜单中打开"
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 260),
            icon.widthAnchor.constraint(equalToConstant: 28),
            icon.heightAnchor.constraint(equalToConstant: 30),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ file: FileMessage, serverId: Int64?, talker: String) {
        titleLabel.stringValue = file.title.isEmpty ? "未命名文件" : file.title
        var parts: [String] = []
        if !file.fileExt.isEmpty { parts.append(file.fileExt.uppercased()) }
        if file.fileSize > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file))
        }
        metaLabel.stringValue = parts.isEmpty ? "文件" : parts.joined(separator: " · ")
    }
}

/// 链接 / 视频号 / 小程序 / 合并转发卡片。
/// 文章卡片点击在系统浏览器打开原文；视频号无公开网页链接，点击弹出完整文案（可复制）。
final class MessageShareView: HoverBox {
    private let share: ShareCard
    private let coverView = NSImageView()

    init(share: ShareCard) {
        self.share = share
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.62).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(srgbRed: 0xd8/255, green: 0xe2/255, blue: 0xee/255, alpha: 1).cgColor

        let badge = NSTextField(labelWithString: share.badgeText)
        badge.font = .systemFont(ofSize: 10, weight: .medium)
        badge.textColor = UI.blue

        let title = NSTextField(wrappingLabelWithString: share.title)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = UI.text
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byTruncatingTail

        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 5
        col.addArrangedSubview(badge)
        col.addArrangedSubview(title)

        // 链接的通用摘要（如「点击查看详情！」）信息量低，只在有实质描述时展示
        let hasRealDetail = !share.detail.isEmpty && share.detail != "点击查看详情！"
        if hasRealDetail {
            let detail = NSTextField(wrappingLabelWithString: share.detail)
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = UI.footText
            detail.maximumNumberOfLines = share.kind == .channel ? 3 : 2
            detail.lineBreakMode = .byTruncatingTail
            col.addArrangedSubview(detail)
        }

        var metaParts: [String] = []
        if !share.author.isEmpty { metaParts.append(share.author) }
        if !share.durationText.isEmpty { metaParts.append(share.durationText) }
        if let url = share.url, !url.absoluteString.isEmpty {
            metaParts.append("点击打开原文 →")
        } else if share.kind == .channel {
            metaParts.append("点击查看完整文案 →")
        }
        if !metaParts.isEmpty {
            let meta = NSTextField(labelWithString: metaParts.joined(separator: " · "))
            meta.font = .systemFont(ofSize: 10)
            meta.textColor = UI.dim
            meta.lineBreakMode = .byTruncatingTail
            col.addArrangedSubview(meta)
        }

        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 300),
            col.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
        ])
        let hasCover = share.kind == .channel && share.coverUrl.flatMap {
            $0.scheme == "https" || $0.scheme == "http" ? $0 : nil
        } != nil
        if !hasCover {
            col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11).isActive = true
        }

        if hasCover, let coverUrl = share.coverUrl {
            coverView.imageScaling = .scaleProportionallyUpOrDown
            coverView.wantsLayer = true
            coverView.layer?.cornerRadius = 6
            coverView.layer?.masksToBounds = true
            coverView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(coverView)
            NSLayoutConstraint.activate([
                coverView.widthAnchor.constraint(equalToConstant: 72),
                coverView.heightAnchor.constraint(equalToConstant: 48),
                coverView.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                coverView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                col.trailingAnchor.constraint(equalTo: coverView.leadingAnchor, constant: -8),
            ])
            // 有封面时：封面靠右，标题/文案列限制最大宽度，避免被封面挤出气泡
            col.widthAnchor.constraint(lessThanOrEqualToConstant: 300 - 11 - 11 - 72 - 8).isActive = true
            Task { [weak self] in
                guard let (data, _) = try? await URLSession.shared.data(from: coverUrl),
                      let img = NSImage(data: data) else { return }
                await wxMainAwait { [weak self] in
                    self?.coverView.image = img
                    NotificationCenter.default.post(name: .wxMessageImageDidResize, object: nil)
                }
            }
        }

        let actionTitle = share.url != nil ? "点击在浏览器中打开原文" : "点击查看视频号完整文案"
        toolTip = actionTitle
        onEnter = { [weak self] in
            NSCursor.pointingHand.push()
            self?.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        }
        onExit = { [weak self] in
            NSCursor.pop()
            self?.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.62).cgColor
        }
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tapped)))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() {
        if let url = share.url {
            NSWorkspace.shared.open(url)
            return
        }
        guard share.kind == .channel else { return }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentSize = NSSize(width: 360, height: 260)
        let vc = NSViewController()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 260))
        vc.view = view
        let titleLab = NSTextField(wrappingLabelWithString: share.title)
        titleLab.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLab.textColor = UI.text
        titleLab.maximumNumberOfLines = 2
        let body = NSTextView()
        body.isEditable = false
        body.font = .systemFont(ofSize: 12)
        body.string = [share.author.isEmpty ? "" : "作者：\(share.author)",
                       share.durationText.isEmpty ? "" : "时长：\(share.durationText)",
                       share.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = body
        scroll.borderType = .noBorder
        body.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        let copyBtn = NSButton(title: "复制文案", target: self, action: #selector(copyDetail))
        copyBtn.bezelStyle = .rounded
        for v in [titleLab, scroll, copyBtn] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        NSLayoutConstraint.activate([
            titleLab.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            titleLab.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            titleLab.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: titleLab.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: copyBtn.topAnchor, constant: -8),
            copyBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            copyBtn.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        pop.contentViewController = vc
        pop.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
    }

    @objc private func copyDetail() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(share.analysisText, forType: .string)
    }
}

/// 生成圆角渐变头像背景图（替代 CAGradientLayer，避免 frame 同步问题）
func gradientAvatarImage(size: CGFloat, radius: CGFloat, from: NSColor, to: NSColor) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    path.addClip()
    let gradient = NSGradient(colors: [from, to])!
    // 145deg ≈ 从左上到右下
    gradient.draw(in: rect, angle: -45)
    img.unlockFocus()
    return img
}

// ---------- 聊天助手：三栏（左会话列表 / 中消息记录 / 右建议+提醒） ----------
/// 右栏「待确认」条目：建议按会话聚合、提醒逐条累积、待办按 (talker, title) 去重
struct PendingItem: Codable, Identifiable {
    var id: String
    var kind: String          // suggestion | reminder | todo
    var talker: String
    var talkerName: String
    var title: String
    var subtitle: String      // 触发原消息 / 提醒备注 / 待办来源
    var replies: [String]     // suggestion 候选回复（最多保留 3 条）
    var dt: String            // reminder 时间
    var notes: String         // reminder 备注
    var owner: String         // todo 负责人
    var due: String           // todo 截止时间
    var createdAt: Date
    var sendStatus: String = "none"   // none | sending | waiting | sent | failed
    var sendNote: String = ""         // 失败原因 / 状态说明
    var runId: String? = nil          // 关联 agent_runs.jsonl 的自动化执行记录

    static func suggestion(talker: String, name: String, replies: [String], sourceText: String, runId: String? = nil) -> PendingItem {
        PendingItem(id: "sug:\(talker)", kind: "suggestion", talker: talker, talkerName: name,
                    title: "回复建议（\(replies.count) 条）",
                    subtitle: sourceText.isEmpty ? "无原文" : sourceText,
                    replies: replies, dt: "", notes: "", owner: "", due: "", createdAt: Date(), runId: runId)
    }

    static func reminder(id: String, talker: String, name: String, title: String,
                         dt: String, notes: String, source: String, runId: String? = nil) -> PendingItem {
        PendingItem(id: "rem:\(id)", kind: "reminder", talker: talker, talkerName: name,
                    title: title, subtitle: source, replies: [], dt: dt, notes: notes,
                    owner: "", due: "", createdAt: Date(), runId: runId)
    }

    static func todo(talker: String, name: String, title: String,
                     owner: String, due: String, source: String, runId: String? = nil) -> PendingItem {
        PendingItem(id: "todo:\(talker):\(title)", kind: "todo", talker: talker, talkerName: name,
                    title: title, subtitle: source, replies: [], dt: "",
                    notes: "", owner: owner, due: due, createdAt: Date(), runId: runId)
    }
}

extension PendingItem {
    // 自定义解码兼容旧版 pending-items.json（无 sendStatus / sendNote 字段时默认 none）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        talker = try c.decode(String.self, forKey: .talker)
        talkerName = try c.decode(String.self, forKey: .talkerName)
        title = try c.decode(String.self, forKey: .title)
        subtitle = try c.decode(String.self, forKey: .subtitle)
        replies = try c.decode([String].self, forKey: .replies)
        dt = try c.decode(String.self, forKey: .dt)
        notes = try c.decode(String.self, forKey: .notes)
        owner = try c.decode(String.self, forKey: .owner)
        due = try c.decode(String.self, forKey: .due)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        sendStatus = try c.decodeIfPresent(String.self, forKey: .sendStatus) ?? "none"
        sendNote = try c.decodeIfPresent(String.self, forKey: .sendNote) ?? ""
        runId = try c.decodeIfPresent(String.self, forKey: .runId)
    }
}

/// 回复建议的发送模式：手动复制 / 预演（填入微信不发送）/ 全自动发送
enum SendMode: String, CaseIterable {
    case manual = "manual"
    case dryRun = "dry_run"
    case auto = "auto"

    var optionTitle: String {
        switch self {
        case .manual: return "手动模式：只生成建议，复制后去微信发送"
        case .dryRun: return "预演模式（Dry-run）：自动填入微信输入框，不点发送，等待确认"
        case .auto:   return "全自动模式：自动定位好友会话、填入内容并点击发送"
        }
    }
    var shortTitle: String {
        switch self {
        case .manual: return "手动"
        case .dryRun: return "预演"
        case .auto:   return "全自动"
        }
    }
    var modeHint: String {
        switch self {
        case .manual: return "生成建议后由你点击「复制」，自行到微信粘贴发送，最安全。"
        case .dryRun: return "生成建议后自动定位会话并填入第一条回复，停在发送前，弹通知提醒你确认。"
        case .auto:   return "生成建议后自动定位会话、核对标题、填入并点击「发送」，卡片显示发送完成。"
        }
    }
}

struct SuggestionSource {
    let text: String
    let sender: String
    let outgoing: Bool
    let time: Date?
    var serverId: Int64? = nil
    var timestamp: Int64? = nil
    var checkNewIncoming: Bool = true
}

func suggestionSourceFromJSON(_ raw: [String: Any]?) -> SuggestionSource? {
    guard let raw, let text = raw["text"] as? String, !text.isEmpty else { return nil }
    let ts: Int64?
    if let n = raw["create_time"] as? Int64 { ts = n }
    else if let n = raw["create_time"] as? Int { ts = Int64(n) }
    else if let n = raw["create_time"] as? Double { ts = Int64(n) }
    else { ts = nil }
    let sid: Int64?
    if let n = raw["server_id"] as? Int64 { sid = n }
    else if let n = raw["server_id"] as? Int { sid = Int64(n) }
    else if let n = raw["server_id"] as? Double { sid = Int64(n) }
    else { sid = nil }
    return SuggestionSource(
        text: text,
        sender: raw["sender"] as? String ?? "",
        outgoing: raw["outgoing"] as? Bool ?? false,
        time: ts.map { Date(timeIntervalSince1970: TimeInterval($0)) },
        serverId: sid,
        timestamp: ts,
        checkNewIncoming: raw["stop_on_new_msg"] as? Bool ?? true)
}

/// 发送前二次校验：向本机 wx-cli(9200) 查询源消息之后是否有新的对方消息（含同秒晚到的第二条）。
func hasNewerIncomingMessage(talker: String, source: SuggestionSource?) async -> Bool {
    guard let src = source, !src.outgoing, src.checkNewIncoming, let ts = src.timestamp else { return false }
    var comp = URLComponents(string: CLI_BASE + "/api/v1/messages")
    comp?.queryItems = [
        URLQueryItem(name: "contact", value: talker),
        URLQueryItem(name: "since", value: String(ts)),
        URLQueryItem(name: "limit", value: "20"),
        URLQueryItem(name: "order", value: "asc"),
    ]
    guard let url = comp?.url,
          let (data, _) = try? await URLSession.shared.data(from: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let items = json["items"] as? [[String: Any]] else { return false }
    for m in items {
        guard (m["direction"] as? String) == "incoming" else { continue }
        if let sid = src.serverId, sid > 0 {
            if let msid = m["server_id"] as? Int64, msid == sid { continue }
            if let msid = m["server_id"] as? Int, Int64(msid) == sid { continue }
            return true
        }
        let mts = (m["create_time"] as? Int64) ?? Int64(m["create_time"] as? Int ?? 0)
        if mts == ts && (m["snippet"] as? String ?? "") == src.text { continue }
        return true
    }
    return false
}

struct TodoItem: Codable {
    let title: String
    let owner: String
    let due: String
    let priority: String   // 高 / 中 / 低
    let source: String
    var done: Bool
}

struct ImportantSummary: Codable {
    let highlights: [String]
    let attention: [String]
    let deadline: String
    let messageCount: Int
    let updatedAt: Date
}

/// 「当前会话」右栏四卡片的持久化快照：重启 / 重新拉会话后按 talker 恢复，
/// 避免只读内存 ConvState 导致之前算出的建议、待办、总结凭空消失。
struct SessionAnalysisSnapshot: Codable {
    var replies: [String] = []
    var reasons: [String] = []
    var sourceText: String = ""
    var sourceSender: String = ""
    var sourceTime: Date? = nil
    var sendStatus: String = "none"
    var sendNote: String = ""
    var todos: [TodoItem] = []
    var todoLoaded: Bool = false
    var calLoaded: Bool = false
    var summary: ImportantSummary? = nil
}

class ConvState {
    let talker: String
    var name: String
    var lastTime: Date
    var avatarURL: String?
    var unread = 0
    /// 好友标签：nil = 尚未加载，空数组 = 已加载但无标签（群聊始终不读取）
    var labels: [String]?
    var msgs: [LiveMessage] = []
    var lastKey = ""
    var suggestions: [[String: String]] = []
    var suggestionSource: SuggestionSource?
    var suggestionRunId: String?
    var sendStatus: String = "none"   // none | sending | waiting | sent | failed
    var sendNote: String = ""
    var todos: [TodoItem] = []
    var todoLoaded = false
    var todoLoading = false
    var calLoaded = false
    var summary: ImportantSummary?
    var summaryLoading = false
    /// 是否已从 session-analysis.json / pending-items.json 恢复过历史分析结果
    var analysisHydrated = false
    /// 会话种子预览：左栏由 /api/v1/sessions 排序 seeded 时还没有消息体，
    /// 用会话列表自带的 summary / 消息类型占位，避免预览行空白
    var seedPreview = ""
    /// 正在按需拉历史消息（选中种子会话时触发，防重复请求）
    var historyLoading = false
    /// 已拉过历史（首次选中触发一次；之后不再重复拉，SSE 新消息走 append）
    var historyLoaded = false
    /// 已从中栏 API 加载的消息条数（向上翻页加载更早消息时的 offset）
    var historyOffset = 0
    /// 是否还有更早的历史消息（/messages 返回的 paging.has_more）
    var historyHasMore = false
    /// 正在向上加载更早消息（防重复请求）
    var loadingOlder = false
    init(talker: String, name: String, lastTime: Date) {
        self.talker = talker
        self.name = name
        self.lastTime = lastTime
    }
    var preview: String {
        guard let m = msgs.last else { return seedPreview }
        if let share = m.share { return share.previewText }
        // 系统消息（10000）显示原文（撤回提示等），与中栏气泡一致；原文为空才回落到标签
        let label = m.type == 10000 ? "" : (TYPE_LABEL[m.type] ?? "")
        if !label.isEmpty { return label }
        if m.text.isEmpty { return "[系统消息]" }
        if m.text.contains("<sysmsg") || m.text.contains("<?xml") || m.text.contains("<msg") {
            return "[暂不支持的消息]"
        }
        return m.text
    }
}

/// Hover 追踪基类：把 mouseEntered/Exited 报给闭包（原型 msg-actions hover 显隐、菜单项 hover 高亮）
/// 临时诊断日志（菜单渲染验证完删）：落盘 /tmp/wx-menu.log
let WX_NO_OVERLAY = ProcessInfo.processInfo.environment["WX_NO_OVERLAY"] == "true"
let WX_NO_APPEND = ProcessInfo.processInfo.environment["WX_NO_APPEND"] == "true"
let gLaunch = Date()

// ---------- drain 心跳见证（根因定位前长期保留）----------
// 死态下 main queue / main-actor 全死，只有 CFRunLoop timer 活 → timer 当见证方：
// 心跳 block 在主队列续 gLastDrain；timer 每 2s 检查，超 6s 未续 → 死亡边缘落盘现场，
// 恢复边缘再落一条。活体心跳每 15 tick 一条，量小可长期开。
nonisolated(unsafe) var gLastDrain = Date()
nonisolated(unsafe) var gDeadLogged = false
nonisolated(unsafe) var gSeq = 0
func wxDrainHeartbeat() {
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        gSeq += 1
        DispatchQueue.main.async {
            gLastDrain = Date()
            if gSeq % 15 == 0 {
                dbg("alive seq=\(gSeq) +\(Int(Date().timeIntervalSince(gLaunch)))s mode=\(RunLoop.main.currentMode?.rawValue ?? "-") pumpTicks=\(gPumpTicks)")
            }
        }
        if Date().timeIntervalSince(gLastPumpTick) > 4 {
            dbg("PUMP-STALLED ticks=\(gPumpTicks) idle=\(Int(Date().timeIntervalSince(gLastPumpTick)))s")
            wxMakePumpTimer()
        }
        let idle = Date().timeIntervalSince(gLastDrain)
        if idle > 6, !gDeadLogged {
            gDeadLogged = true
            dbg("DRAIN-DEAD idle=\(Int(idle))s lastDrain=+\(Int(gLastDrain.timeIntervalSince(gLaunch)))s seq=\(gSeq) mode=\(RunLoop.main.currentMode?.rawValue ?? "-")")
        } else if idle <= 6, gDeadLogged {
            gDeadLogged = false
            dbg("DRAIN-RECOVERED seq=\(gSeq)")
        }
    }
}
func wxLog(_ s: String) { dbg(s) }   // 并入 dbg：NSLog + 锁保护落盘 /tmp/ohmywx-debug.log

// ---------- Timer 泵：main-queue 绕过（根因定位前长期保留）----------
// 死态实测（/tmp/ohmywx-debug.log DRAIN-DEAD）：DispatchQueue.main / Task@MainActor /
// await MainActor.run 全停摆，而 CFRunLoop timer 活 → 用 timer 按 FIFO 泵 UI 派发。
// 闭包声明为 @MainActor 类型：调用点直接调 @MainActor 方法（不再包 assumeIsolated，
// 该检查在手势/部分上下文会 fault 在 libswift_Concurrency）；泵在主线程裸调闭包，
// 不做运行时隔离检查。unsafeBitCast 只为绕过编译期隔离签名，表示形式不变。
nonisolated(unsafe) var wxPumpFifo: [() -> Void] = []
nonisolated(unsafe) var wxPumpDelayed: [(Date, Int, () -> Void)] = []
nonisolated(unsafe) var wxPumpSeq = 0
let wxPumpLock = NSLock()

func wxOnMain(_ block: @escaping @MainActor () -> Void) {
    wxPumpLock.lock()
    wxPumpFifo.append(unsafeBitCast(block, to: (() -> Void).self))
    let n = wxPumpFifo.count
    wxPumpLock.unlock()
    dbg("pump-enq n=\(n)")
}
func wxOnMainAfter(_ secs: Double, _ block: @escaping @MainActor () -> Void) -> Int {
    wxPumpLock.lock(); wxPumpSeq += 1; let id = wxPumpSeq
    wxPumpDelayed.append((Date().addingTimeInterval(secs), id, unsafeBitCast(block, to: (() -> Void).self)))
    wxPumpLock.unlock()
    return id
}
func wxCancel(_ id: Int?) {
    guard let id else { return }
    wxPumpLock.lock(); wxPumpDelayed.removeAll { $0.1 == id }; wxPumpLock.unlock()
}
func wxPumpTick() {
    wxPumpLock.lock()
    let fifo = wxPumpFifo; wxPumpFifo = []
    let now = Date()
    var due: [() -> Void] = []; var rest: [(Date, Int, () -> Void)] = []
    for d in wxPumpDelayed { if d.0 <= now { due.append(d.2) } else { rest.append(d) } }
    wxPumpDelayed = rest
    wxPumpLock.unlock()
    if !fifo.isEmpty || !due.isEmpty { dbg("pump-run fifo=\(fifo.count) due=\(due.count)") }
    for b in fifo { b() }
    for b in due { b() }
}
func wxStartPump() {
    wxMakePumpTimer()
}
// 泵 timer 存活见证 + 自愈：最小 repro（/tmp/pumpprobe）证明 5ms+.common 在裸 runloop 下
// 正常，但应用内实测启动 ~1s 后停摆（根因未明）→ 心跳 timer（实测存活）每 tick 检查，
// 泵 4s 无 tick 就重建 timer 并落盘。停摆期间 FIFO 积压不丢，重建后一次排空。
nonisolated(unsafe) var gPumpTicks = 0
nonisolated(unsafe) var gPumpTimer: Timer?
nonisolated(unsafe) var gLastPumpTick = Date()
func wxMakePumpTimer() {
    gPumpTimer?.invalidate()
    let t = Timer.scheduledTimer(withTimeInterval: 0.005, repeats: true) { _ in
        gPumpTicks += 1
        gLastPumpTick = Date()
        wxPumpTick()
    }
    RunLoop.main.add(t, forMode: .common)
    gPumpTimer = t
    dbg("pump-timer made ticks=\(gPumpTicks)")
}
/// async 版主线程 hop，替代 await MainActor.run（死态下泵仍能排空）
func wxMainAwait(_ body: @escaping @MainActor () -> Void) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        wxOnMain { body(); cont.resume() }
    }
}
func wxMainAwaitValue<T>(_ body: @escaping @MainActor () -> T) async -> T {
    await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        wxOnMain { cont.resume(returning: body()) }
    }
}

class HoverBox: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var ta: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta { removeTrackingArea(ta) }
        // 必须带 active 系选项（ConvRow 同款 .activeAlways）：缺了 NSTrackingArea init 直接抛
        // NSInvalidArgumentException「options do not specify when the tracking area is active」
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        ta = t
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// NSStackView 版（中栏消息行 hover）
class HoverStack: NSStackView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var ta: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta { removeTrackingArea(ta) }
        // 必须带 active 系选项（ConvRow 同款 .activeAlways）：缺了 NSTrackingArea init 直接抛
        // NSInvalidArgumentException「options do not specify when the tracking area is active」
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        ta = t
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// NSButton 版（消息 ••• 触发钮 hover 高亮）
class HoverButton: NSButton {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var ta: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta { removeTrackingArea(ta) }
        // 必须带 active 系选项（ConvRow 同款 .activeAlways）：缺了 NSTrackingArea init 直接抛
        // NSInvalidArgumentException「options do not specify when the tracking area is active」
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        ta = t
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// 左栏会话行（对齐消息中心 .item）：头像 + 名称/预览 + 时间/未读红点
class ConvRow: NSView {
    let conv: ConvState
    var onSelect: ((String) -> Void)?
    var selected = false
    let avt = AvatarView()
    let nameLabel = NSTextField(labelWithString: "")
    let tagStack = NSStackView()
    let previewLabel = NSTextField(labelWithString: "")
    private var renderedLabels = ""
    private var renderedAvatarKey = ""
    let timeLabel = NSTextField(labelWithString: "")
    let badge = NSTextField(labelWithString: "")
    private var trackingAreaRef: NSTrackingArea?
    private var hovering = false

    init(conv: ConvState) {
        self.conv = conv
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 13   // 原型 contact 圆角 13px

        let name = cleanName(conv.name)
        let isGroup = conv.talker.contains("@chatroom") || name.contains("群")
        // 复用中栏 AvatarView：优先显示真实头像（带内存缓存），无头像时回退到渐变首字占位
        let initial = name.isEmpty ? "?" : (isGroup ? "群" : name.prefix(1).description)
        avt.layer?.cornerRadius = 10
        avt.textLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        let placeholderColor: NSColor = conv.talker == "filehelper" ? UI.green : (isGroup ? UI.avatarGreenFrom : UI.avatarFrom)
        avt.configure(text: initial, color: placeholderColor, imageURL: conv.avatarURL)
        avt.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.stringValue = name
        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)   // 原型 name 14px/650
        nameLabel.textColor = UI.text
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        nameLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        previewLabel.font = .systemFont(ofSize: 13)   // 原型 preview 13px
        previewLabel.textColor = UI.preview
        previewLabel.lineBreakMode = .byTruncatingTail
        // 原型 preview 单行省略号。不限行数时长预览换行撑高行、还把右侧时间挤没，
        // 行高参差 + 时间缺失看起来就是左栏「没对齐」。
        previewLabel.maximumNumberOfLines = 1
        previewLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)

        timeLabel.font = .systemFont(ofSize: 12)   // 原型 time 12px
        timeLabel.textColor = UI.timeText
        // 时间列优先保宽，长名字让 name/preview 先截断（否则时间被挤成 "14:" 或整列消失）
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        badge.font = .systemFont(ofSize: 11)   // 原型 unread 11px
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 20   // 原型 unread 胶囊 20px
        badge.layer?.backgroundColor = UI.red.cgColor
        badge.isHidden = true

        // 先建 nameRow 再建 textCol：NSStackView(views:) 会把 nameLabel 从旧栈自动移走，
        // 若先放进 textCol 再 removeArrangedSubview(nameLabel) 会抛 NSException（被 Timer 静默吞掉）。
        let nameRow = NSStackView(views: [nameLabel, tagStack])
        nameRow.orientation = .horizontal
        nameRow.alignment = .centerY
        nameRow.spacing = 5
        tagStack.orientation = .horizontal
        tagStack.alignment = .centerY
        tagStack.spacing = 4
        tagStack.isHidden = true

        let textCol = NSStackView(views: [nameRow, previewLabel])
        textCol.orientation = .vertical
        textCol.spacing = 2
        textCol.alignment = .leading

        let sideCol = NSStackView(views: [timeLabel, badge])
        sideCol.orientation = .vertical
        sideCol.spacing = 4
        sideCol.alignment = .trailing

        let row = NSStackView(views: [avt, textCol, sideCol])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 11   // 原型 contact gap 11px
        row.edgeInsets = NSEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)   // 原型 contact padding 12/10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            avt.widthAnchor.constraint(equalToConstant: 46),   // 原型 avatar 46px
            avt.heightAnchor.constraint(equalToConstant: 46),
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 15),
            badge.heightAnchor.constraint(equalToConstant: 15),
        ])
        refresh()
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingAreaRef { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(t)
        trackingAreaRef = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovering = false; refresh() }

    @objc func tapped() {
        wxLog("convrow tapped \(conv.talker)")
        onSelect?(conv.talker)
    }

    func refresh() {
        let name = cleanName(conv.name)
        let isGroup = conv.talker.contains("@chatroom") || name.contains("群")
        let initial = name.isEmpty ? "?" : (isGroup ? "群" : name.prefix(1).description)
        let placeholderColor: NSColor = conv.talker == "filehelper" ? UI.green : (isGroup ? UI.avatarGreenFrom : UI.avatarFrom)
        let avatarKey = "\(initial)|\(placeholderColor)|\(conv.avatarURL ?? "")"
        if avatarKey != renderedAvatarKey {
            renderedAvatarKey = avatarKey
            avt.configure(text: initial, color: placeholderColor, imageURL: conv.avatarURL)
        }
        if nameLabel.stringValue != name { nameLabel.stringValue = name }
        let df = DateFormatter()
        df.dateFormat = Calendar.current.isDateInToday(conv.lastTime) ? "HH:mm" : "MM-dd"
        timeLabel.stringValue = df.string(from: conv.lastTime)
        previewLabel.stringValue = conv.preview
        badge.isHidden = conv.unread == 0
        badge.stringValue = conv.unread > 99 ? "99+" : "\(conv.unread)"
        layer?.backgroundColor = (selected ? UI.sel : (hovering ? UI.ghost : .clear)).cgColor
        refreshTags()
    }

    private func refreshTags() {
        let labels = conv.labels ?? []
        let signature = labels.joined(separator: "\u{1f}")
        guard signature != renderedLabels else { return }
        renderedLabels = signature
        for view in tagStack.arrangedSubviews {
            tagStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        tagStack.toolTip = labels.isEmpty ? nil : labels.joined(separator: "、")
        guard !labels.isEmpty else {
            tagStack.isHidden = true
            return
        }
        for label in labels.prefix(2) { tagStack.addArrangedSubview(makeTag(label)) }
        if labels.count > 2 {
            tagStack.addArrangedSubview(makeTag("+\(labels.count - 2)"))
        }
        tagStack.isHidden = false
    }

    private func makeTag(_ text: String) -> NSView {
        let fullText = text
        let display = text.count > 10 ? String(text.prefix(9)) + "…" : text
        let label = NSTextField(labelWithString: display)
        label.font = .systemFont(ofSize: 9, weight: .medium)
        label.textColor = UI.blue
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let box = NSView()
        box.toolTip = fullText
        box.wantsLayer = true
        box.layer?.cornerRadius = 4
        box.layer?.backgroundColor = NSColor(calibratedRed: 0xe7/255, green: 0xf2/255, blue: 0xff/255, alpha: 1).cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -4),
        ])
        return box
    }
}

/// 列分隔条：占满两栏之间 14px 间隙，拖拽调整相邻栏宽（hover 显示 grips 提示可拖）
class ColumnDivider: NSView {
    var onDrag: ((CGFloat) -> Void)?
    private var lastMouseX: CGFloat = 0
    private let grip = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        grip.wantsLayer = true
        grip.layer?.cornerRadius = 1.5
        grip.layer?.backgroundColor = NSColor(calibratedRed: 0xb0/255, green: 0xb9/255, blue: 0xc6/255, alpha: 1).cgColor
        grip.alphaValue = 0
        grip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grip)
        NSLayoutConstraint.activate([
            grip.centerXAnchor.constraint(equalTo: centerXAnchor),
            grip.centerYAnchor.constraint(equalTo: centerYAnchor),
            grip.widthAnchor.constraint(equalToConstant: 3),
            grip.heightAnchor.constraint(equalToConstant: 28),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseEntered(with event: NSEvent) { grip.alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { if !isDragging { grip.alphaValue = 0 } }
    private var isDragging = false

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        lastMouseX = NSEvent.mouseLocation.x
    }
    override func mouseDragged(with event: NSEvent) {
        let x = NSEvent.mouseLocation.x
        let dx = x - lastMouseX
        lastMouseX = x
        onDrag?(dx)
    }
    override func mouseUp(with event: NSEvent) {
        isDragging = false
        grip.alphaValue = 0
    }
}

// ---------- 微信发送执行器（Vision OCR 定位 + 标题校验 + HID 点击 + Unicode 注入） ----------
/// 串行闸门：多会话同时触发自动/预演发送时排队执行，避免互相抢鼠标键盘串会话
private actor SendGate {
    static let shared = SendGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if !waiters.isEmpty { waiters.removeFirst().resume() } else { busy = false }
    }
}

/// 发送风控（参考 weix anti_detect.py，但按真实发送接线）：
/// - 仅 auto（真实点击发送）受限流与拟人间隔约束：令牌桶 20 条/分钟、单会话冷却 30s、距上次发送随机间隔 8~20s
/// - dry_run 只填草稿不发出，不受频率限制，避免打断人工确认节奏
/// - 熔断器对两种模式均生效：连续失败 3 次暂停 5 分钟，成功一次自动复位
private actor SendRiskGuard {
    static let shared = SendRiskGuard()
    private let maxPerMinute: Double = 20
    private let sessionCooldown: TimeInterval = 30
    private let minIntervalRange: ClosedRange<TimeInterval> = 8...20
    private let failureThreshold = 3
    private let circuitCooldown: TimeInterval = 300
    private let lastSendKey = "ohmywx.lastAutoSendAt"

    private var tokens: Double = 20
    private var lastRefill = Date()
    private var lastAutoSendAt: Date?
    private var sessionLastSend: [String: Date] = [:]
    private var consecutiveFailures = 0
    private var circuitOpenedAt: Date?

    private init() {
        let ts = UserDefaults.standard.double(forKey: lastSendKey)
        if ts > 0 { lastAutoSendAt = Date(timeIntervalSince1970: ts) }
    }

    /// 返回 (需等待秒数, 拦截原因)；blocked 非空时不允许发送
    func beforeSend(target: String, mode: SendMode) -> (delay: TimeInterval, blocked: String?) {
        let now = Date()
        if let opened = circuitOpenedAt {
            let remain = circuitCooldown - now.timeIntervalSince(opened)
            if remain > 0 {
                return (0, "连续失败已触发熔断保护，请 \(Int(ceil(remain))) 秒后再试")
            }
            circuitOpenedAt = nil
            consecutiveFailures = 0
        }
        guard mode == .auto else { return (0, nil) }

        if let last = sessionLastSend[target], now.timeIntervalSince(last) < sessionCooldown {
            let remain = Int(ceil(sessionCooldown - now.timeIntervalSince(last)))
            return (0, "单会话冷却中（同一好友 30 秒内不重复自动发送），请 \(remain) 秒后再试")
        }

        let elapsed = now.timeIntervalSince(lastRefill)
        tokens = min(maxPerMinute, tokens + elapsed * (maxPerMinute / 60.0))
        lastRefill = now
        guard tokens >= 1 else {
            return (0, "已达全局频率上限（每分钟最多 \(Int(maxPerMinute)) 条自动发送）")
        }

        var delay: TimeInterval = 0
        if let last = lastAutoSendAt {
            let targetInterval = Double.random(in: minIntervalRange)
            let since = now.timeIntervalSince(last)
            if since < targetInterval {
                delay = targetInterval - since
            }
        }
        return (delay, nil)
    }

    func recordSuccess(target: String, mode: SendMode) {
        consecutiveFailures = 0
        circuitOpenedAt = nil
        guard mode == .auto else { return }
        let now = Date()
        tokens = max(0, tokens - 1)
        lastRefill = now
        lastAutoSendAt = now
        sessionLastSend[target] = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lastSendKey)
    }

    func recordFailure() {
        consecutiveFailures += 1
        if consecutiveFailures >= failureThreshold {
            circuitOpenedAt = Date()
            dbg("SendRiskGuard circuit opened after \(consecutiveFailures) consecutive failures")
        }
    }
}

enum DeskNotifier {
    static func requestPermission() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
    static func notify(title: String, body: String) {
        wxOnMain { NSApp.requestUserAttention(.informationalRequest) }
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

// MARK: - 素材库（安全文件白名单：Agent 只能按名称/ID 引用已入库文件，禁止任意路径发送）
struct MaterialFolder: Codable {
    var id: String
    var name: String
    var createdAt: Date
}

struct MaterialItem: Codable {
    var id: String
    var name: String          // 用户命名，唯一
    var originalName: String
    var storedFile: String    // 仅文件名（UUID.ext），路径由 MaterialStore 拼接
    var kind: String          // "image" | "file"
    var size: Int64
    var sha256: String
    var createdAt: Date
    var folderId: String?     // 逻辑分类 ID；nil 表示未分类

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

private struct MaterialIndexSnapshot: Codable {
    var folders: [MaterialFolder]
    var items: [MaterialItem]
}

final class MaterialStore {
    static let shared = MaterialStore()
    let rootDir: URL
    private let filesDir: URL
    private let indexURL: URL
    private let lock = NSLock()
    private var items: [MaterialItem] = []
    private var folders: [MaterialFolder] = []

    static let maxFileSize: Int64 = 10 * 1024 * 1024   // 单个素材上限 10MB

    enum StoreError: LocalizedError {
        case emptyName, duplicateName(String), duplicateFolder(String), missingFile, tooLarge, unreadable
        var errorDescription: String? {
            switch self {
            case .emptyName: return "素材名称不能为空"
            case .duplicateName(let n): return "素材名称「\(n)」已存在，请换一个名字"
            case .duplicateFolder(let n): return "文件夹「\(n)」已存在"
            case .missingFile: return "文件不存在或无法读取"
            case .tooLarge: return "文件超过 10MB 上限，无法导入素材库"
            case .unreadable: return "素材文件已丢失或校验不一致，请重新导入"
            }
        }
    }

    private init() {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OhMyWx/materials", isDirectory: true)
        rootDir = base
        filesDir = base.appendingPathComponent("files", isDirectory: true)
        indexURL = base.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: indexURL) else { return }
        if let snap = try? JSONDecoder().decode(MaterialIndexSnapshot.self, from: data) {
            items = snap.items; folders = snap.folders
        } else if let legacy = try? JSONDecoder().decode([MaterialItem].self, from: data) {
            items = legacy   // 兼容旧版纯数组索引
        }
    }

    private func persistLocked() {
        let snap = MaterialIndexSnapshot(folders: folders, items: items)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: indexURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    }

    func list() -> [MaterialItem] {
        lock.withLock { items.sorted { $0.createdAt > $1.createdAt } }
    }

    func list(folderId: String?, uncategorizedOnly: Bool) -> [MaterialItem] {
        lock.withLock {
            let filtered = items.filter { m in
                if uncategorizedOnly { return m.folderId == nil }
                if let fid = folderId { return m.folderId == fid }
                return true
            }
            return filtered.sorted { $0.createdAt > $1.createdAt }
        }
    }

    func totalSize() -> Int64 {
        lock.withLock { items.reduce(0) { $0 + $1.size } }
    }

    func listFolders() -> [(folder: MaterialFolder, count: Int, size: Int64)] {
        lock.withLock {
            folders.sorted { $0.createdAt < $1.createdAt }.map { f in
                let sub = items.filter { $0.folderId == f.id }
                return (f, sub.count, sub.reduce(0) { $0 + $1.size })
            }
        }
    }

    func uncategorizedCount() -> (count: Int, size: Int64) {
        lock.withLock {
            let sub = items.filter { $0.folderId == nil }
            return (sub.count, sub.reduce(0) { $0 + $1.size })
        }
    }

    func folder(id: String) -> MaterialFolder? {
        lock.withLock { folders.first(where: { $0.id == id }) }
    }

    @discardableResult
    func createFolder(_ name: String) throws -> MaterialFolder {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StoreError.emptyName }
        return try lock.withLock {
            if folders.contains(where: { $0.name == clean }) { throw StoreError.duplicateFolder(clean) }
            let f = MaterialFolder(id: UUID().uuidString, name: clean, createdAt: Date())
            folders.append(f); persistLocked()
            return f
        }
    }

    func renameFolder(id: String, to newName: String) throws {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StoreError.emptyName }
        try lock.withLock {
            if folders.contains(where: { $0.id != id && $0.name == clean }) { throw StoreError.duplicateFolder(clean) }
            guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
            folders[idx].name = clean; persistLocked()
        }
    }

    /// 仅删除逻辑分类，文件夹内素材保留并移回「未分类」，不触碰任何文件
    func removeFolder(id: String) {
        lock.withLock {
            guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
            folders.remove(at: idx)
            for i in items.indices where items[i].folderId == id { items[i].folderId = nil }
            persistLocked()
        }
    }

    func move(itemId: String, toFolder folderId: String?) {
        lock.withLock {
            guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
            items[idx].folderId = folderId; persistLocked()
        }
    }

    static func sha256Of(_ url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = fh.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func detectKind(_ url: URL) -> String {
        let imgExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff"]
        return imgExts.contains(url.pathExtension.lowercased()) && NSImage(contentsOf: url) != nil ? "image" : "file"
    }

    @discardableResult
    func importFile(_ src: URL, name: String) throws -> MaterialItem {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw StoreError.emptyName }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else {
            throw StoreError.missingFile
        }
        let vals = try? src.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(vals?.fileSize ?? 0)
        guard size > 0 else { throw StoreError.missingFile }
        guard size <= Self.maxFileSize else { throw StoreError.tooLarge }
        guard let hash = Self.sha256Of(src) else { throw StoreError.missingFile }

        return try lock.withLock {
            if items.contains(where: { $0.name == cleanName }) { throw StoreError.duplicateName(cleanName) }
            let id = UUID().uuidString
            let ext = src.pathExtension.isEmpty ? "dat" : src.pathExtension.lowercased()
            let stored = "\(id).\(ext)"
            let dst = filesDir.appendingPathComponent(stored)
            try FileManager.default.copyItem(at: src, to: dst)
            let item = MaterialItem(id: id, name: cleanName, originalName: src.lastPathComponent,
                                    storedFile: stored, kind: Self.detectKind(dst),
                                    size: size, sha256: hash, createdAt: Date())
            items.append(item)
            persistLocked()
            dbg("MaterialStore imported id=\(id) name=\(cleanName) kind=\(item.kind) size=\(size)")
            return item
        }
    }

    func rename(id: String, to newName: String) throws {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StoreError.emptyName }
        try lock.withLock {
            if items.contains(where: { $0.id != id && $0.name == clean }) { throw StoreError.duplicateName(clean) }
            guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
            items[idx].name = clean
            persistLocked()
        }
    }

    func remove(id: String) {
        lock.withLock {
            guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
            let item = items.remove(at: idx)
            persistLocked()
            moveToTrash(filesDir.appendingPathComponent(item.storedFile))
            dbg("MaterialStore removed id=\(id) (moved to Trash)")
        }
    }

    func item(id: String) -> MaterialItem? {
        lock.withLock { items.first(where: { $0.id == id }) }
    }

    func fileURL(for item: MaterialItem) -> URL {
        filesDir.appendingPathComponent(item.storedFile)
    }

    /// 按名称精确匹配 → 唯一前缀/包含匹配；多候选返回列表供消歧
    func resolve(query: String) -> (matched: MaterialItem?, candidates: [MaterialItem]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = list()
        if let exactID = all.first(where: { $0.id == q }) { return (exactID, []) }
        if let exact = all.first(where: { $0.name == q }) { return (exact, []) }
        let fuzzy = all.filter { $0.name.contains(q) || $0.originalName.contains(q) }
        if fuzzy.count == 1 { return (fuzzy[0], []) }
        return (nil, fuzzy)
    }

    /// 发送前强校验：拒绝路径穿越与符号链接逃逸，核对大小与 SHA256 未被篡改
    func validatedFileURL(for item: MaterialItem) throws -> URL {
        guard !item.storedFile.contains("/"), !item.storedFile.contains("..") else { throw StoreError.unreadable }
        let url = filesDir.appendingPathComponent(item.storedFile).resolvingSymlinksInPath()
        guard url.deletingLastPathComponent().path == filesDir.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: url.path),
              let vals = try? url.resourceValues(forKeys: [.fileSizeKey]), Int64(vals.fileSize ?? -1) == item.size,
              let hash = Self.sha256Of(url), hash == item.sha256 else {
            throw StoreError.unreadable
        }
        return url
    }
}

final class WeChatSender {
    static let shared = WeChatSender()
    private let shotPath = NSTemporaryDirectory() + "ohmywx_wechat_sender.png"
    private var lastCursorPos: CGPoint?   // 上次程序点击后归位的光标坐标，用于检测两次点击之间是否被用户移动过

    private struct WinInfo {
        let id: CGWindowID
        let rect: CGRect   // 全局屏幕坐标（左上原点）
        let title: String  // 窗口标题：微信可能同时开着文档/图片预览窗，靠它判断有没有选错窗口
    }
    private struct OCRLine {
        let text: String
        let rect: CGRect   // 已换算为全局屏幕坐标
    }

    enum SenderError: LocalizedError {
        case noAccessibility
        case noScreenRecording
        case wechatNotRunning
        case windowNotReady
        case captureFailed
        case contactNotFound(String)
        case titleMismatch(String)
        case draftExists
        case verifyFailed(String)
        case sendUnconfirmed(String)   // 已点击发送按钮，但未能在聊天记录中核对落库：结果未知，禁止自动重发
        case interruptedByUser   // 内部信号：用户动了物理鼠标，待其停手后从当前阶段重新定位，不消耗失败重试次数
        case userBusy            // 用户持续操作超时，取消本次任务（不计入熔断）
        case cancelledByUser     // Dashboard 手动停止：仅在点击发送前生效
        var errorDescription: String? {
            switch self {
            case .noAccessibility: return "未授予辅助功能权限，请在设置页开启"
            case .noScreenRecording: return "未授予屏幕录制权限（需核对会话标题防误发）"
            case .wechatNotRunning: return "微信未运行，请先打开并登录微信"
            case .windowNotReady: return "微信主窗口未就绪（请确认已登录且不在登录页）"
            case .captureFailed: return "微信窗口截图失败，请检查屏幕录制权限"
            case .contactNotFound(let n): return "未找到完全匹配的会话「\(n)」"
            case .titleMismatch(let t): return "会话标题校验失败（当前为「\(t)」），已中止"
            case .draftExists: return "目标会话输入框已有未发送草稿，已中止以防串发"
            case .verifyFailed(let s): return "发送校验未通过：\(s)"
            case .sendUnconfirmed(let s): return s
            case .interruptedByUser: return "检测到鼠标操作，已暂停并让出控制权"
            case .userBusy: return "检测到你正在操作电脑，已取消本次发送，可点击重试"
            case .cancelledByUser: return "已手动停止操作，消息未发送"
            }
        }
    }

    private let cancelLock = NSLock()
    private var _cancelRequested = false

    /// 请求停止当前微信自动化：在鼠标等待、重试与点击发送前安全中止
    func requestCancel() {
        cancelLock.lock()
        _cancelRequested = true
        cancelLock.unlock()
        reportActivity("正在停止微信操作…", paused: true)
    }

    private func resetCancel() {
        cancelLock.lock()
        _cancelRequested = false
        cancelLock.unlock()
    }

    private func checkCancelled() throws {
        cancelLock.lock()
        let cancelled = _cancelRequested
        cancelLock.unlock()
        if cancelled || Task.isCancelled { throw SenderError.cancelledByUser }
    }

    /// 检查权限；prompt=true 时触发系统授权弹窗（由设置页按钮主动调用）
    static func ensurePermissions(prompt: Bool) -> (ax: Bool, screen: Bool) {
        let axOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let ax = AXIsProcessTrustedWithOptions(axOpts)
        let pre = CGPreflightScreenCaptureAccess()
        if prompt && !pre {
            _ = CGRequestScreenCaptureAccess()
            // macOS 15+ 旧 CGRequestScreenCaptureAccess 可能静默不弹窗，走 ScreenCaptureKit 触发系统注册/弹窗
            Task.detached {
                _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
        }
        return (ax, pre)
    }

    /// 向主界面左下角动作栏广播实时进度
    private func reportActivity(_ text: String, paused: Bool = false) {
        NotificationCenter.default.post(name: .wxSenderActivity, object: nil,
                                        userInfo: ["text": text, "paused": paused])
    }

    /// 执行填入/发送。返回 (status, note)：dry_run 成功为 ("waiting", ...)，auto 成功为 ("sent", ...)，
    /// 点击发送后未核对到落库为 ("uncertain", ...)（结果未知，绝不自动重发）。
    func send(text: String, to targetName: String, talker: String? = nil, mode: SendMode, isGroup: Bool = false,
              beforeAutoSend: (() async -> Bool)? = nil) async -> (String, String) {
        await SendGate.shared.acquire()
        resetCancel()
        defer { Task { await SendGate.shared.release() } }
        let cleanName = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !text.isEmpty else { return ("failed", "会话名或内容为空") }

        let perms = Self.ensurePermissions(prompt: false)
        guard perms.ax else { return ("failed", SenderError.noAccessibility.localizedDescription) }
        guard perms.screen else { return ("failed", SenderError.noScreenRecording.localizedDescription) }

        let risk = await SendRiskGuard.shared.beforeSend(target: cleanName, mode: mode)
        if let blocked = risk.blocked {
            dbg("WeChatSender blocked by risk guard for \(cleanName): \(blocked)")
            return ("failed", "风控保护：\(blocked)")
        }
        if risk.delay > 0 {
            dbg(String(format: "WeChatSender anti-detect delay %.1fs for %@", risk.delay, cleanName))
            try? await Task.sleep(nanoseconds: UInt64(risk.delay * 1_000_000_000))
        }

        // 记录进入前的前台 App：若我们把微信切到了前台，结束后且用户没有自己切走，则把焦点还给原 App
        let previousApp = NSWorkspace.shared.frontmostApplication
        let wechatPid = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.tencent.xinWeChat"
        })?.processIdentifier
        func finish(_ status: String, _ note: String) -> (String, String) {
            // 无论成功/失败/取消，收尾时收起可能误触发的搜索浮层与「搜索聊天记录」窗口（不触碰输入框草稿）
            if let wechatPid { dismissSearchOverlays(pid: wechatPid) }
            if let app = previousApp, app.bundleIdentifier != "com.tencent.xinWeChat",
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.tencent.xinWeChat" {
                app.activate(options: [.activateIgnoringOtherApps])
            }
            return (status, note)
        }

        // 最多 3 次真实失败重试（前 2 次键盘优先，第 3 次鼠标兜底）；
        // 用户动鼠标导致的中断单独计数：等其停手后从头重跑当前阶段，重新截图对齐坐标，不消耗失败重试次数。
        var lastError: Error?
        var failures = 0
        var interruptions = 0
        while failures < 3 {
            let mouseFallback = failures >= 2
            if failures > 0 {
                dbg("WeChatSender retry \(failures)/2 for \(cleanName) (mouseFallback=\(mouseFallback)): \(lastError?.localizedDescription ?? "")")
                try? await sleepRand(850...1400)
            }
            do {
                try checkCancelled()
                // 用户动鼠标时只暂停等待停手（最多 45s），随后重新截图核对当前状态继续，不再推倒重搜好友
                try await waitForUserIdle()
                let pid = try await activateWeChat()
                ensureMainWindowOnScreen(pid: pid)
                try await sleepRand(250...420)
                try await waitForUserIdle()
                try await openConversation(named: cleanName, pid: pid, mouseFallback: mouseFallback, isGroup: isGroup)
                try await waitForUserIdle()
                try await fillInput(text, targetName: cleanName, pid: pid, mouseFallback: mouseFallback)
                if mode == .dryRun {
                    await SendRiskGuard.shared.recordSuccess(target: cleanName, mode: mode)
                    reportActivity("已为「\(cleanName)」填入草稿，等待确认发送")
                    DeskNotifier.notify(title: "OhMyWx · 等待发送确认",
                                        body: "已为「\(cleanName)」填入回复草稿，请前往微信核对并发送。")
                    return finish("waiting", "已填入微信输入框，等待确认发送")
                } else {
                    // 自动模式点击发送前二次校验：等待鼠标空闲/风控延时期间若来了新消息，中止旧建议
                    if let beforeAutoSend, !(await beforeAutoSend()) {
                        reportActivity("已中止发送：对方有新消息，请重新生成建议", paused: true)
                        return finish("stale", "收到新的对方消息，旧建议已中止发送")
                    }
                    // 点击发送前若刚好被物理鼠标抢占，等停手后重新截图核对标题栏再点（不重新搜索会话）。
                    // 注意幂等边界：只有 hidClick 按下前的失败才允许重试；一旦按钮按下，后续一律走 sendUnconfirmed，绝不重发。
                    let sentAt = Date().timeIntervalSince1970
                    var clicked = false
                    for clickAttempt in 0..<3 {
                        try await waitForUserIdle()
                        try checkCancelled()
                        do {
                            try await clickSendButton(pid: pid, targetName: cleanName)
                            clicked = true
                            break
                        } catch SenderError.interruptedByUser where clickAttempt < 2 {
                            continue
                        }
                    }
                    guard clicked else { throw SenderError.interruptedByUser }
                    if let failure = await verifyPersistedInDB(text: text, targetName: cleanName, talker: talker, since: sentAt) {
                        throw SenderError.sendUnconfirmed(failure)
                    }
                    let note = (talker?.isEmpty == false)
                        ? "已自动发送至「\(cleanName)」（已核对聊天记录落库）"
                        : "已自动发送至「\(cleanName)」"
                    await SendRiskGuard.shared.recordSuccess(target: cleanName, mode: mode)
                    reportActivity("已自动发送至「\(cleanName)」")
                    DeskNotifier.notify(title: "OhMyWx · 已自动发送",
                                        body: "已向「\(cleanName)」发送回复。")
                    return finish("sent", note)
                }
            } catch SenderError.sendUnconfirmed(let reason) {
                // 点击发送后结果未知（可能已发出但库未刷新/网络延迟/输入框未清空）：禁止自动重发，交回用户确认
                dbg("WeChatSender sendUnconfirmed for \(cleanName): \(reason)")
                reportActivity("发送结果待确认：请前往微信核对「\(cleanName)」", paused: true)
                DeskNotifier.notify(title: "OhMyWx · 发送结果待确认",
                                    body: "\(cleanName)：点击发送后未核对到落库，已停止自动重试，请到微信确认。")
                return finish("uncertain", reason)
            } catch SenderError.draftExists {
                // 用户已有未发送草稿属于保护性中止，重试无意义，也不计入熔断失败
                return finish("failed", SenderError.draftExists.localizedDescription)
            } catch SenderError.userBusy {
                dbg("WeChatSender cancelled: user kept operating mouse")
                return finish("failed", SenderError.userBusy.localizedDescription)
            } catch SenderError.cancelledByUser {
                reportActivity("已手动停止，消息未发送", paused: true)
                return finish("cancelled", SenderError.cancelledByUser.localizedDescription)
            } catch SenderError.interruptedByUser {
                interruptions += 1
                if interruptions > 3 {
                    return finish("failed", SenderError.userBusy.localizedDescription)
                }
            } catch {
                lastError = error
                failures += 1
            }
        }
        await SendRiskGuard.shared.recordFailure()
        let msg = lastError?.localizedDescription ?? "未知错误"
        dbg("WeChatSender failed for \(cleanName) after retries: \(msg)")
        return finish("failed", msg)
    }

    /// 发送素材库文件/图片：仅接受 MaterialStore 中的条目，发送前校验路径与 SHA256，发送后回读数据库核对落库
    func sendMaterial(item: MaterialItem, to targetName: String, talker: String? = nil, mode: SendMode, isGroup: Bool = false) async -> (String, String) {
        await SendGate.shared.acquire()
        resetCancel()
        defer { Task { await SendGate.shared.release() } }
        let cleanName = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return ("failed", "会话名为空") }
        let fileURL: URL
        guard item.size <= MaterialStore.maxFileSize else {
            return ("failed", "素材「\(item.name)」大小为 \(item.sizeText)，超过 10MB 上限，无法发送")
        }
        do {
            fileURL = try MaterialStore.shared.validatedFileURL(for: item)
        } catch {
            return ("failed", "素材校验未通过：\(error.localizedDescription)")
        }
        let perms = Self.ensurePermissions(prompt: false)
        guard perms.ax else { return ("failed", SenderError.noAccessibility.localizedDescription) }
        guard perms.screen else { return ("failed", SenderError.noScreenRecording.localizedDescription) }

        let risk = await SendRiskGuard.shared.beforeSend(target: cleanName, mode: mode)
        if let blocked = risk.blocked { return ("failed", "风控保护：\(blocked)") }
        if risk.delay > 0 { try? await Task.sleep(nanoseconds: UInt64(risk.delay * 1_000_000_000)) }

        let previousApp = NSWorkspace.shared.frontmostApplication
        let wechatPid = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.tencent.xinWeChat"
        })?.processIdentifier
        var outgoingDir: URL?
        func finish(_ status: String, _ note: String) -> (String, String) {
            if let outgoingDir { moveToTrash(outgoingDir) }
            if let wechatPid { dismissSearchOverlays(pid: wechatPid) }
            if let app = previousApp, app.bundleIdentifier != "com.tencent.xinWeChat",
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.tencent.xinWeChat" {
                app.activate(options: [])
            }
            return (status, note)
        }

        // 素材库物理文件以 <UUID>.<ext> 存储，直接发给微信会把 UUID 当文件名；
        // 发送前复制一份以素材显示名命名的临时副本，确保对方收到的文件名正确。
        let outgoingURL: URL
        do {
            outgoingURL = try makeOutgoingCopy(for: item, from: fileURL)
        } catch {
            return finish("failed", "准备发送文件失败：\(error.localizedDescription)")
        }
        outgoingDir = outgoingURL.deletingLastPathComponent()

        var lastError: Error?
        var failures = 0
        var interruptions = 0
        while failures < 3 {
            let mouseFallback = failures >= 2
            do {
                try checkCancelled()
                try await waitForUserIdle()
                let pid = try await activateWeChat()
                ensureMainWindowOnScreen(pid: pid)
                try await sleepRand(250...420)
                try await waitForUserIdle()
                try await openConversation(named: cleanName, pid: pid, mouseFallback: mouseFallback, isGroup: isGroup)
                try await waitForUserIdle()
                try checkCancelled()
                guard let win = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
                let inputRect = CGRect(x: win.rect.minX + 310, y: win.rect.maxY - 165,
                                       width: win.rect.width - 375, height: 107)
                let (_, inputLines) = try await capture(pid: pid, roi: inputRect)
                let existing = Self.alnumOnly(inputLines.map { $0.text }.joined())
                guard existing.isEmpty else { throw SenderError.draftExists }

                reportActivity("正在把素材「\(item.name)」粘贴到微信…")
                try hidClick(CGPoint(x: inputRect.midX, y: inputRect.midY), jitter: CGSize(width: 50, height: 18))
                try await sleepRand(160...290)
                let pb = NSPasteboard.general
                // NSPasteboardItem 未实现 NSCopying，直接调 .copy() 会触发 doesNotRecognizeSelector 崩溃；
                // 与 pasteText 一致，按 PasteboardType -> Data 快照备份并在粘贴后恢复。
                let saved: [[NSPasteboard.PasteboardType: Data]]? = pb.pasteboardItems?.map { item in
                    var dict: [NSPasteboard.PasteboardType: Data] = [:]
                    for type in item.types {
                        if let data = item.data(forType: type) { dict[type] = data }
                    }
                    return dict
                }
                pb.clearContents()
                pb.writeObjects([outgoingURL as NSURL])
                sendKey(9, flags: .maskCommand, to: pid)   // Cmd+V 粘贴文件/图片
                try await sleepRand(700...1100)
                // 恢复原剪贴板（文件已交给微信确认框/输入框）
                pb.clearContents()
                if let saved, !saved.isEmpty {
                    let items = saved.map { dict -> NSPasteboardItem in
                        let item = NSPasteboardItem()
                        for (type, data) in dict { item.setData(data, forType: type) }
                        return item
                    }
                    pb.writeObjects(items)
                }

                if mode == .dryRun {
                    await SendRiskGuard.shared.recordSuccess(target: cleanName, mode: mode)
                    reportActivity("已将素材「\(item.name)」填入微信，等待确认发送")
                    DeskNotifier.notify(title: "OhMyWx · 等待发送确认",
                                        body: "已将素材「\(item.name)」填入「\(cleanName)」，请前往微信核对并发送。")
                    return finish("waiting", "已将素材「\(item.name)」填入微信，等待确认发送")
                } else {
                    try checkCancelled()
                    let sentAt = Date().timeIntervalSince1970
                    try await clickMaterialConfirm(pid: pid, targetName: cleanName, item: item)
                    if let failure = await verifyMaterialPersistedInDB(item: item, targetName: cleanName, talker: talker, since: sentAt) {
                        throw SenderError.sendUnconfirmed(failure)
                    }
                    await SendRiskGuard.shared.recordSuccess(target: cleanName, mode: mode)
                    let note = "已自动发送素材「\(item.name)」至「\(cleanName)」（已核对聊天记录落库）"
                    reportActivity(note)
                    DeskNotifier.notify(title: "OhMyWx · 素材已发送", body: "已向「\(cleanName)」发送「\(item.name)」。")
                    return finish("sent", note)
                }
            } catch SenderError.sendUnconfirmed(let reason) {
                dbg("WeChatSender sendMaterial unconfirmed for \(cleanName): \(reason)")
                reportActivity("发送结果待确认：请前往微信核对「\(cleanName)」", paused: true)
                DeskNotifier.notify(title: "OhMyWx · 发送结果待确认",
                                    body: "\(cleanName)：素材发送后未核对到落库，已停止自动重试，请到微信确认。")
                return finish("uncertain", reason)
            } catch SenderError.draftExists {
                return finish("failed", SenderError.draftExists.localizedDescription)
            } catch SenderError.userBusy {
                return finish("failed", SenderError.userBusy.localizedDescription)
            } catch SenderError.cancelledByUser {
                reportActivity("已手动停止，素材未发送", paused: true)
                return finish("cancelled", "已手动停止操作，素材未发送")
            } catch SenderError.interruptedByUser {
                interruptions += 1
                if interruptions > 3 { return finish("failed", SenderError.userBusy.localizedDescription) }
            } catch {
                lastError = error
                failures += 1
            }
        }
        await SendRiskGuard.shared.recordFailure()
        return finish("failed", lastError?.localizedDescription ?? "未知错误")
    }

    /// 为素材发送生成以显示名命名的临时副本（自动补齐原扩展名），返回副本 URL；目录由调用方在 finish 时移入废纸篓
    private func makeOutgoingCopy(for item: MaterialItem, from src: URL) throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OhMyWx/material-outbox/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeBase = item.name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (item.storedFile as NSString).pathExtension
        var sendName = safeBase.isEmpty ? item.originalName : safeBase
        if !ext.isEmpty, (sendName as NSString).pathExtension.lowercased() != ext.lowercased() {
            sendName += "." + ext
        }
        let dst = dir.appendingPathComponent(sendName)
        try FileManager.default.copyItem(at: src, to: dst)
        return dst
    }

    /// 粘贴文件后：若微信弹出「发送给 XXX」确认框则核对并点击弹窗「发送」；否则（图片直接进输入框）走输入区发送按钮。
    /// 注意：一旦点击确认按钮，后续异常一律抛 sendUnconfirmed，禁止自动重发。
    private func clickMaterialConfirm(pid: pid_t, targetName: String, item: MaterialItem) async throws {
        try await waitForUserIdle()
        try checkCancelled()
        guard let win = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
        let (_, lines) = try await capture(pid: pid)
        let cancelBtn = lines.first { Self.norm($0.text) == "取消" && $0.rect.midX - win.rect.minX > 300 }
        let sendBtn = lines.first {
            Self.norm($0.text) == "发送" && $0.rect.midX - win.rect.minX > 300 && $0.rect.midY - win.rect.minY > 150
        }
        let alnumTarget = Self.alnumOnly(targetName)
        let titleMatched = lines.contains { line in
            let dx = line.rect.midX - win.rect.minX, dy = line.rect.midY - win.rect.minY
            guard dx > 310, dy > 8, dy < 48 else { return false }
            return Self.titleMatches(line.text, target: alnumTarget)
        }
        if let sendBtn, cancelBtn != nil {
            // 弹窗确认框：核对弹窗或标题栏未偏离目标会话后点击「发送」
            let dialogText = Self.alnumOnly(lines.map { $0.text }.joined())
            guard titleMatched || (!alnumTarget.isEmpty && dialogText.contains(alnumTarget)) else {
                throw SenderError.titleMismatch("素材确认框未匹配目标「\(targetName)」")
            }
            reportActivity("正在确认发送素材「\(item.name)」…")
            try hidClick(sendBtn.rect.center, jitter: CGSize(width: 10, height: 4))
            try await sleepRand(600...900)
            return
        }
        // 无确认弹窗（如图片直接粘贴进输入框）：检查会话标题后点击右下角发送按钮
        let nameProbe = String(Self.alnumOnly(item.name).prefix(8))
        if !nameProbe.isEmpty, dialogContains(lines: lines, probe: nameProbe) {
            reportActivity("已粘贴素材「\(item.name)」，正在点击发送…")
        }
        try await clickSendButton(pid: pid, targetName: targetName)
    }

    private func dialogContains(lines: [OCRLine], probe: String) -> Bool {
        Self.alnumOnly(lines.map { $0.text }.joined()).contains(probe)
    }

    /// 回读 9200 核对素材消息落库：文件比对 msg_type=49 的文件名/大小，图片比对新增的 msg_type=3 outgoing
    private func verifyMaterialPersistedInDB(item: MaterialItem, targetName: String, talker: String?, since: TimeInterval) async -> String? {
        guard let talker, !talker.isEmpty else { return nil }
        let minTs = since - 8
        let enc = talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? talker
        guard let targetURL = URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=6&order=desc") else { return nil }

        func msgMatches(_ m: [String: Any]) -> Bool {
            let ts = (m["create_time"] as? Double) ?? Double(m["create_time"] as? Int ?? 0)
            let outgoing = (m["direction"] as? String) == "outgoing" || (m["is_send"] as? Int) == 1
            guard ts >= minTs, outgoing else { return false }
            let type = m["msg_type"] as? Int ?? 0
            if item.kind == "image" {
                if type == 3 { return true }
                // 部分格式（如 webp/heic）可能被微信作为文件发送，兼容按文件名核对
                if type == 49, let content = m["content"] as? [String: Any],
                   let file = content["File"] as? [String: Any],
                   let title = file["title"] as? String,
                   title == item.name || title == item.originalName { return true }
                return false
            }
            if type == 49, let f = ((m["content"] as? [String: Any])?["File"] as? [String: Any]) {
                let fname = (f["title"] as? String) ?? ""
                let fsize = (f["file_size"] as? NSNumber)?.int64Value ?? 0
                return fname == item.name || fname == item.originalName || (fsize > 0 && fsize == item.size)
            }
            return false
        }

        var serviceReachable = false
        for attempt in 0..<8 {
            if attempt > 0 { try? await sleepRand(650...950) }
            if let (data, resp) = try? await URLSession.shared.data(from: targetURL),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                serviceReachable = true
                let items = json["items"] as? [[String: Any]] ?? []
                if items.contains(where: msgMatches) {
                    if let leak = await detectMaterialLeak(item: item, talker: talker, since: minTs) { return leak }
                    dbg("WeChatSender DB verified material \(item.id) in \(talker)")
                    return nil
                }
            }
        }
        if let leak = await detectMaterialLeak(item: item, talker: talker, since: minTs) { return leak }
        if !serviceReachable {
            return "点击发送后本地数据服务（9200）未响应，未能核对素材是否落库。为防止重复发送已停止自动重试，请先到微信「\(targetName)」确认。"
        }
        return "点击发送后暂未在「\(targetName)」的聊天记录中核对到素材「\(item.name)」（大文件上传或网络延迟可能需要更久）。为防止重复发送已停止自动重试，请到微信确认；若确认未收到再重发。"
    }

    private func detectMaterialLeak(item: MaterialItem, talker: String, since: TimeInterval) async -> String? {
        guard let url = URL(string: CLI_BASE + "/api/v1/sessions?limit=8&order=desc"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = json["items"] as? [[String: Any]] else { return nil }
        for s in sessions {
            guard let other = s["username"] as? String, other != talker, !other.hasPrefix("gh_"),
                  let enc = other.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let murl = URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=1&order=desc"),
                  let (mdata, mresp) = try? await URLSession.shared.data(from: murl),
                  (mresp as? HTTPURLResponse)?.statusCode == 200,
                  let mj = try? JSONSerialization.jsonObject(with: mdata) as? [String: Any],
                  let last = (mj["items"] as? [[String: Any]])?.first else { continue }
            let ts = (last["create_time"] as? Double) ?? Double(last["create_time"] as? Int ?? 0)
            let outgoing = (last["direction"] as? String) == "outgoing" || (last["is_send"] as? Int) == 1
            guard ts >= since, outgoing else { continue }
            let type = last["msg_type"] as? Int ?? 0
            let hit = (item.kind == "image" && type == 3) || (item.kind == "file" && type == 49)
            if hit {
                let name = (s["display_name"] as? String) ?? other
                dbg("WeChatSender LEAK material detected in \(other): expected \(talker)")
                return "警告：检测到刚发送的素材出现在了会话「\(name)」而非目标「\(talker)」，已立即停止。请马上打开微信检查！"
            }
        }
        return nil
    }

    private func activateWeChat() async throws -> pid_t {
        reportActivity("正在切换到微信…")
        try await waitForUserIdle()
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.tencent.xinWeChat"
        }) else { throw SenderError.wechatNotRunning }
        _ = await runCapture("/usr/bin/open", ["-a", "WeChat"])
        for _ in 0..<16 {
            if app.isActive, mainWindow(pid: app.processIdentifier) != nil {
                return app.processIdentifier
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw SenderError.windowNotReady
    }

    /// 微信聊天主窗口的固定标题（中文版 / 英文版）
    private static let chatWindowTitles: Set<String> = ["微信", "WeChat"]
    /// 微信内点开文件会开独立预览窗（与聊天窗同 pid、同 layer=0），标题即文件名。
    /// 预览窗面积可能比聊天窗还大，按「面积最大」选窗会选错——后续所有坐标都会算在预览窗上。
    private static let docPreviewSuffixes: [String] = [".ppt", ".pptx", ".pdf", ".doc", ".docx", ".xls", ".xlsx",
                                                        ".png", ".jpg", ".jpeg", ".gif", ".webp", ".mp4", ".mov", ".zip"]

    private func mainWindow(pid: pid_t) -> WinInfo? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var named: WinInfo?          // 标题精确命中的聊天主窗口
        var best: WinInfo?           // 排除文档预览窗后面积最大的兜底
        var bestArea: CGFloat = 0
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid || (w[kCGWindowOwnerPID as String] as? Int) == Int(pid),
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let num = w[kCGWindowNumber as String] as? Int,
                  let bounds = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0,
                           width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            guard r.width >= 800, r.height >= 500 else { continue }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            let info = WinInfo(id: CGWindowID(num), rect: r, title: title)
            // 第一层：标题精确匹配「微信」，命中即返回（最稳，不依赖任何启发式）
            if Self.chatWindowTitles.contains(title) { named = info; continue }
            // 第二层候选：排除文档预览窗，取面积最大者兜底
            let t = title.lowercased()
            let isDocPreview = Self.docPreviewSuffixes.contains { t.hasSuffix($0) }
            if !isDocPreview, r.width * r.height > bestArea {
                bestArea = r.width * r.height
                best = info
            }
        }
        // 全命中不到聊天窗（比如全是预览窗）时返回 nil，调用方按「窗口未就绪」处理，绝不猜错窗
        return named ?? best
    }

    private func capture(pid: pid_t, roi: CGRect? = nil) async throws -> (WinInfo, [OCRLine]) {
        guard let win = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
        return (win, try await captureWindow(win, roi: roi))
    }

    /// 窗口几何描述，写进日志用于核对「点的是哪个窗口、左上角在哪」
    private func describe(_ w: WinInfo) -> String {
        "id=\(w.id) 左上=(\(Int(w.rect.minX)),\(Int(w.rect.minY))) \(Int(w.rect.width))x\(Int(w.rect.height)) 标题='\(w.title)'"
    }

    /// 把这次 OCR 实际用的原图落盘，供人工核对「日志里的 OCR 结果 ↔ 界面真实内容」。
    /// 只在关键节点调用（每次发送最多 3~6 张）；目录按最近 1 天清理，过期文件移入回收站。
    private func dumpShot(_ tag: String, _ cg: CGImage) {
        let dir = URL(fileURLWithPath: SHOTS_DIR, isDirectory: true)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "MMdd-HHmmss-SSS"
        let safeTag = tag.replacingOccurrences(of: " ", with: "_")
        let url = dir.appendingPathComponent("\(fmt.string(from: Date()))-\(safeTag).png")
        guard let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: url)
            dbg("WeChatSender shot \(url.path) (\(cg.width)x\(cg.height)px)")
        } catch {
            dbg("WeChatSender shot dump failed (\(tag)): \(error.localizedDescription)")
        }
        enforceDirTTLLimit(dir, ttl: SHOTS_TTL)
    }

    /// 窗口所在屏的 backingScaleFactor。用 CGDisplayID 与 NSScreen 精确对应，不靠坐标猜。
    private func displayScale(of frame: CGRect, in content: SCShareableContent) -> CGFloat {
        guard let disp = content.displays.first(where: { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { return 1 }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in NSScreen.screens {
            if let n = screen.deviceDescription[key] as? NSNumber, n.uint32Value == disp.displayID {
                return screen.backingScaleFactor
            }
        }
        return 1
    }

    @available(macOS 14.4, *)
    private func captureCGImage(windowID: CGWindowID) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scWin = content.windows.first(where: { $0.windowID == windowID }) else {
            throw SenderError.captureFailed
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let cfg = SCStreamConfiguration()
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true   // 去阴影，与 screencapture -o 一致
        // 实测：SCScreenshotManager 返回的画布尺寸与窗口所在屏无关（两块屏都返回 1920×1080），
        // 旧逻辑用「画布宽/屏点数宽」反推缩放，窗口在内置 Retina 屏时会算出 1.27（应为 2），
        // 裁剪越界后原样返回整块画布，OCR 坐标整体偏移 ~27%，点击落点全错。
        // 正确做法：显式指定输出像素 = 窗口点数 × 所在屏 backingScaleFactor，一次截准，无需裁剪。
        let scale = displayScale(of: scWin.frame, in: content)
        cfg.width = Int((scWin.frame.width * scale).rounded())
        cfg.height = Int((scWin.frame.height * scale).rounded())
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    private func captureWindow(_ win: WinInfo, roi: CGRect? = nil, dumpTag: String? = nil) async throws -> [OCRLine] {
        let cg: CGImage
        if #available(macOS 14.4, *) {
            // 原生内存截图，避免每次起 screencapture 子进程写临时 PNG
            cg = try await captureCGImage(windowID: win.id)
        } else {
            _ = await runCapture("/usr/sbin/screencapture", ["-o", "-l", String(win.id), "-x", shotPath])
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: shotPath) as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw SenderError.captureFailed }
            cg = img
        }
        // 落盘的是「这一张」OCR 原图，不是事后补拍的，保证图与日志里的识别结果严格对应
        if let tag = dumpTag { dumpShot(tag, cg) }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = false
        var mapOrigin = win.rect.origin
        var mapSize = win.rect.size
        if let roi {
            // 聚焦局部区域（如输入框），提升小字号单行文本识别率；结果 boundingBox 相对 ROI
            req.regionOfInterest = CGRect(x: (roi.minX - win.rect.minX) / win.rect.width,
                                          y: 1 - (roi.maxY - win.rect.minY) / win.rect.height,
                                          width: roi.width / win.rect.width,
                                          height: roi.height / win.rect.height)
            mapOrigin = roi.origin
            mapSize = roi.size
        }
        try VNImageRequestHandler(cgImage: cg).perform([req])
        return (req.results ?? []).compactMap { obs in
            guard let s = obs.topCandidates(1).first?.string else { return nil }
            let b = obs.boundingBox
            let r = CGRect(x: mapOrigin.x + b.minX * mapSize.width,
                           y: mapOrigin.y + (1 - b.maxY) * mapSize.height,
                           width: b.width * mapSize.width,
                           height: b.height * mapSize.height)
            return OCRLine(text: s, rect: r)
        }
    }

    /// 微信 4.x 联系人搜索下拉框是独立的 layer=3 子窗口（约 368×450，位于主窗口左上角右侧）
    private func searchDropdownWindow(pid: pid_t, mainRect: CGRect) -> WinInfo? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int) == Int(pid),
                  let layer = w[kCGWindowLayer as String] as? Int, layer > 0,
                  let num = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.width >= 250 && r.width <= 500 && r.height >= 120,
               r.minX >= mainRect.minX + 40 && r.minX <= mainRect.minX + 260,
               r.minY >= mainRect.minY && r.minY <= mainRect.minY + 100 {
                return WinInfo(id: CGWindowID(num), rect: r, title: (w[kCGWindowName as String] as? String) ?? "")
            }
        }
        return nil
    }

    private static func norm(_ s: String) -> String {
        let half: [Character: Character] = [
            "［": "[", "］": "]", "（": "(", "）": ")", "，": ",", "。": ".",
            "：": ":", "；": ";", "！": "!", "？": "?", "【": "[", "】": "]"
        ]
        return String(s.compactMap { half[$0] ?? $0 }).components(separatedBy: .whitespacesAndNewlines).joined()
    }

    /// 仅保留字母、数字、汉字并转小写（消除 OCR 全半角标点与大小写差异，用于草稿回读校验）
    private static func alnumOnly(_ s: String) -> String {
        String(norm(s).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }

    /// 标题栏归属校验（alnumOnly 语义）：精确匹配优先 + 尾部小容错（ⓘ 图标 / OCR 多识 1~2 字符）。
    /// 刻意不用 contains：目标是 "vida" 却误开 "vida-uni" 会话时，contains 会误判成功，
    /// 草稿/消息就会填进错误会话（fail-dangerous）；宁可 OCR 缺字时 titleMismatch 中止（fail-safe）。
    /// 尾部容差只放行 ASCII 噪声；含汉字的尾缀是真实名字的一部分（"vida的群"），必须拒绝。
    private static func titleMatches(_ shown: String, target: String) -> Bool {
        let t = alnumOnly(shown)
        let tgt = alnumOnly(target)
        guard !t.isEmpty, !tgt.isEmpty else { return false }
        if t == tgt { return true }
        guard t.count > tgt.count, t.count <= tgt.count + 2, t.hasPrefix(tgt) else { return false }
        let tail = t.dropFirst(tgt.count)
        return tail.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.letters.contains($0)) || ($0.isASCII && CharacterSet.decimalDigits.contains($0))
        }
    }

    /// OCR 完全匹配容错：搜索结果行右侧的 ⓘ 图标可能被误识为尾部 l/I/i/1
    private static func ocrMatches(_ raw: String, target: String) -> Bool {
        let t = norm(raw)
        if t == target { return true }
        return t.count > target.count && t.count <= target.count + 2 && t.hasPrefix(target)
    }

    /// OCR 行 → 日志片段。坐标写成「相对窗口左上角」，才能和落盘的截图直接对上。
    private func ocrLog(_ lines: [OCRLine], origin: CGPoint) -> String {
        guard !lines.isEmpty else { return "（无识别结果）" }
        return lines.map { "'\($0.text)'@(rel \(Int($0.rect.midX - origin.x)),\(Int($0.rect.midY - origin.y)))" }
            .joined(separator: " ")
    }

    private func openConversation(named name: String, pid: pid_t, mouseFallback: Bool, isGroup: Bool = false) async throws {
        let kind = isGroup ? "群" : "好友"
        reportActivity("正在选择\(kind)「\(name)」…")
        // 微信 4.x 的 Cmd+F 会弹出独立「搜索聊天记录」窗口，这里先关掉残留搜索窗并置前主窗口
        dismissSearchOverlays(pid: pid)
        try await sleepRand(240...420)
        sendKey(53, to: pid)   // Esc 收起可能残留的浮层
        try await sleepRand(120...220)

        guard let beforeWin = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
        // 选窗诊断：微信可能同时开着文档/图片预览窗（layer=0 且面积更大），选错窗口会让
        // 搜索框坐标、标题栏校验全部落在错误的窗口上。标题和左上角坐标必须进日志。
        dbg("WeChatSender openConversation '\(name)' 主窗口=\(describe(beforeWin)) "
            + "搜索框点击=(\(Int(beforeWin.rect.minX + 150)),\(Int(beforeWin.rect.minY + 28))) "
            + "标题栏区域=(dx>310, dy 8..<48 相对窗口左上)")
        let target = Self.norm(name)
        let groupHeaders = ["最常使用", "联系人", "功能", "群聊", "企业微信联系人", "公众号"]
        let alnumTarget = Self.alnumOnly(name)
        var lastShownTitle = "未知"
        _ = mouseFallback   // 统一优先直接点击下拉精确匹配项，不再依赖易被焦点变化打断的 Tab+回车

        // 最多 2 轮「激活搜索框 → 粘贴关键词 → 点击下拉精确匹配项 → 校验标题栏」；
        // 若首轮下拉未弹出或点击后会话未切换，先 Esc 收起浮层、重新激活搜索框再试一轮。
        for round in 0..<2 {
            if round > 0 {
                dbg("WeChatSender openConversation round \(round + 1) for \(name): last title=\(lastShownTitle), retrying dropdown click")
                dismissSearchOverlays(pid: pid)
                try await sleepRand(180...300)
                sendKey(53, to: pid)
                try await sleepRand(120...200)
            }
            try await waitForUserIdle()
            guard let activeWin = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
            let searchPt = CGPoint(x: activeWin.rect.minX + 150, y: activeWin.rect.minY + 28)
            dbg("WeChatSender r\(round + 1) 本轮窗口=\(describe(activeWin)) 搜索框点击=(\(Int(searchPt.x)),\(Int(searchPt.y)))")
            try hidClick(searchPt, jitter: CGSize(width: 35, height: 6))
            try await sleepRand(220...380)
            sendKey(0, flags: .maskCommand, to: pid)   // Cmd+A
            try await sleepRand(80...150)
            sendKey(51, to: pid)                       // Delete
            try await sleepRand(100...190)
            pasteText(name, to: pid)
            try await sleepRand(320...500)
            // 微信 4.x 仅 Cmd+V 不会唤起搜索下拉，需补一次真实 HID 按键（空格+退格）触发搜索
            sendHIDKey(49)
            try await sleepRand(240...380)
            sendHIDKey(51)
            try await sleepRand(200...340)

            // 诊断：输入关键词后立刻抓主窗口，落盘原图并记录搜索框 / 标题栏的 OCR。
            // 整窗识别后自己按相对坐标过滤，不用 roi：roi 模式下 Vision 的 boundingBox 归属有歧义，
            // 日志里的坐标会和截图对不上。只取 y<50 的两块——搜索框（左）与标题栏（右），
            // 再往下就是会话列表的消息预览，会把聊天正文带进日志。
            let typedWin = mainWindow(pid: pid) ?? activeWin
            let allTyped = (try? await captureWindow(typedWin, dumpTag: "r\(round + 1)-typed")) ?? []
            let searchLines = allTyped.filter { $0.rect.midY - typedWin.rect.minY < 50 }
            let searchBox = searchLines.filter { $0.rect.midX - typedWin.rect.minX < 300 }
            let titleBar = searchLines.filter { $0.rect.midX - typedWin.rect.minX >= 300 }
            dbg("WeChatSender r\(round + 1) 搜索框 OCR：\(ocrLog(searchBox, origin: typedWin.rect.origin))"
                + " ｜ 标题栏 OCR：\(ocrLog(titleBar, origin: typedWin.rect.origin))")

            var pick: OCRLine?
            var firstItemText = "无"
            var sawDropdown = false
            for poll in 0..<8 {
                if let dropWin = searchDropdownWindow(pid: pid, mainRect: activeWin.rect) {
                    sawDropdown = true
                    let dropLines = try await captureWindow(dropWin).filter { $0.rect.minY > dropWin.rect.minY + 20 }
                    let exact = dropLines.filter { Self.ocrMatches($0.text, target: target) }.sorted { $0.rect.minY < $1.rect.minY }
                    let headers = dropLines.filter { groupHeaders.contains(Self.norm($0.text)) }.sorted { $0.rect.minY < $1.rect.minY }
                    for h in headers {
                        if let hit = exact.filter({ $0.rect.minY > h.rect.maxY + 2 }).first {
                            pick = hit
                            break
                        }
                    }
                    // 无分组头时只取最靠上的匹配，避开底部网络搜索项
                    pick = pick ?? exact.first
                    if firstItemText == "无" {
                        firstItemText = dropLines
                            .filter { line in
                                let t = Self.norm(line.text)
                                return !groupHeaders.contains(t) && !t.contains("网络查找") && !t.contains("搜索网络结果")
                                    && !t.contains("搜索聊天记录")
                            }
                            .sorted { $0.rect.minY < $1.rect.minY }
                            .first.map { "\($0.text)@(\(Int($0.rect.midX)),\(Int($0.rect.midY)))" } ?? "空"
                    }
                    if pick != nil { break }
                }
                if poll < 7 { try await sleepRand(120...200) }
            }

            // 诊断：把下拉的最终状态单独落盘一张图并记录全部识别行，
            // 这样能直接看出「vida / vida-uni 到底长得一不一样、OCR 有没有认对」。
            if let dropFinal = searchDropdownWindow(pid: pid, mainRect: activeWin.rect) {
                let dropAll = (try? await captureWindow(dropFinal, dumpTag: "r\(round + 1)-drop")) ?? []
                dbg("WeChatSender r\(round + 1) 下拉窗口=\(describe(dropFinal)) OCR：\(ocrLog(dropAll, origin: dropFinal.rect.origin))")
            } else {
                dbg("WeChatSender r\(round + 1) 未找到搜索下拉窗口（sawDropdown=\(sawDropdown)）")
            }

            if let chosen = pick {
                reportActivity("正在打开\(kind)「\(name)」的会话…")
                try await waitForUserIdle()
                // 点击前复核下拉浮层仍在且目标行仍在原位置附近，防止等待鼠标空闲期间下拉收起或内容滚动
                if let dropNow = searchDropdownWindow(pid: pid, mainRect: activeWin.rect) {
                    let freshLines = try await captureWindow(dropNow).filter { $0.rect.minY > dropNow.rect.minY + 20 }
                    if let freshHit = freshLines.first(where: { Self.ocrMatches($0.text, target: target) && abs($0.rect.midY - chosen.rect.midY) < 12 }) {
                        dbg("WeChatSender dropdown hit '\(freshHit.text)' at (\(Int(freshHit.rect.midX)),\(Int(freshHit.rect.midY))) [first=\(firstItemText)]")
                        try hidClick(CGPoint(x: freshHit.rect.midX, y: freshHit.rect.midY), jitter: CGSize(width: 22, height: 8))
                    } else {
                        dbg("WeChatSender dropdown item moved/missing before click [first=\(firstItemText)]")
                    }
                } else {
                    dbg("WeChatSender dropdown disappeared before click")
                }
            } else {
                dbg("WeChatSender no dropdown match for \(name) (sawDropdown=\(sawDropdown), first=\(firstItemText)); checking sidebar")
                // 下拉未弹出或未识别到目标时，回退到主窗口左侧可见会话列表（完全同名才点，由标题栏二次校验兜底）
                let (win, lines) = try await capture(pid: pid)
                let sidebar = lines.filter {
                    let dx = $0.rect.midX - win.rect.minX
                    let dy = $0.rect.midY - win.rect.minY
                    return dx > 25 && dx < 310 && dy > 50
                }
                if let sideHit = sidebar.filter({ Self.norm($0.text) == target }).sorted(by: { $0.rect.minY < $1.rect.minY }).first {
                    try await waitForUserIdle()
                    try hidClick(CGPoint(x: sideHit.rect.midX, y: sideHit.rect.midY), jitter: CGSize(width: 22, height: 8))
                }
            }

            // 轮询等待右侧标题栏切换到目标会话（标题中心约 y=24pt，收紧到 dy<48 避开首条消息）
            try await sleepRand(220...340)
            for poll in 0..<8 {
                let (_, afterLines) = try await capture(pid: pid)
                let titleLines = afterLines.filter {
                    let dx = $0.rect.midX - beforeWin.rect.minX
                    let dy = $0.rect.midY - beforeWin.rect.minY
                    return dx > 310 && dy > 8 && dy < 48
                }
                let matched = titleLines.contains { Self.titleMatches($0.text, target: alnumTarget) }
                if matched {
                    dbg("WeChatSender openConversation matched '\(name)' on round \(round + 1)")
                    // 成功路径也落盘：标题栏校验一旦误判（如 contains 匹配到同名前缀的会话），
                    // 这里留下的图是最后的证据，否则成功后无从核对打开的到底是谁。
                    if let okWin = mainWindow(pid: pid) {
                        let okLines = (try? await captureWindow(okWin, dumpTag: "r\(round + 1)-matched")) ?? []
                        let okTitle = okLines.filter {
                            let dx = $0.rect.midX - okWin.rect.minX
                            let dy = $0.rect.midY - okWin.rect.minY
                            return dx > 310 && dy > 8 && dy < 48
                        }
                        dbg("WeChatSender r\(round + 1) matched 标题栏 OCR：\(ocrLog(okTitle, origin: okWin.rect.origin))")
                    }
                    return
                }
                let joined = titleLines.map { Self.norm($0.text) }.joined(separator: " ")
                if !joined.isEmpty { lastShownTitle = String(joined.prefix(24)) }
                if poll < 7 { try await sleepRand(120...200) }
            }

            // 诊断：标题校验没过就把当次窗口原图落盘，直接看右侧标题栏到底是什么
            if let failWin = mainWindow(pid: pid) {
                _ = try? await captureWindow(failWin, dumpTag: "r\(round + 1)-titlefail")
                dbg("WeChatSender r\(round + 1) 标题栏校验未通过 last='\(lastShownTitle)' 窗口=\(describe(failWin))，已落盘截图")
            }
        }
        throw SenderError.titleMismatch(lastShownTitle)
    }

    private func fillInput(_ text: String, targetName: String, pid: pid_t, mouseFallback: Bool) async throws {
        guard let win = mainWindow(pid: pid) else { throw SenderError.windowNotReady }
        let inputRect = CGRect(x: win.rect.minX + 310, y: win.rect.maxY - 165,
                               width: win.rect.width - 375, height: 107)
        let (_, inputLines) = try await capture(pid: pid, roi: inputRect)
        let existing = Self.alnumOnly(inputLines.map { $0.text }.joined())
        let wanted = Self.alnumOnly(text)
        // 若上次逐字输入被鼠标中断只留下前半截（不足一半且仅为前缀），不视为已完成草稿，全选后重新逐字输入
        let isPartialSelfDraft = wanted.hasPrefix(existing) && existing.count < max(8, wanted.count / 2)
        let sameDraft = !existing.isEmpty && !isPartialSelfDraft && (wanted == existing || wanted.hasPrefix(existing)
            || existing.hasPrefix(wanted) || Self.editSimilarity(wanted, existing) >= 0.82)
        if !existing.isEmpty && !sameDraft && !isPartialSelfDraft {
            throw SenderError.draftExists
        }

        if !sameDraft {
            reportActivity("正在选择「\(targetName)」的文本输入框…")
            try await waitForUserIdle()
            if mouseFallback {
                // 兜底方案：显式 HID 点击输入框确保聚焦（宽输入框内 ±50×18pt 随机偏移）
                try hidClick(CGPoint(x: inputRect.midX, y: inputRect.midY),
                             jitter: CGSize(width: 50, height: 18))
                try await sleepRand(160...290)
            }
            // 微信 4.x 打开会话后消息输入框自动聚焦；Cmd+A 全选替换避免草稿重复拼接
            sendKey(0, flags: .maskCommand, to: pid)
            try await sleepRand(80...150)
            reportActivity("正在为「\(targetName)」逐字填入回复内容…")
            try pasteTextGradually(text, to: pid)
        }

        // 逐字输入完成后短暂停顿核对，避免刚输完就立即点击发送
        let readingMs = min(600, UInt64(text.count) * 12)
        if sameDraft {
            try await sleepRand(80...140)
        } else {
            try await sleepRand((200 + readingMs)...(380 + readingMs))
        }
        // 轮询回读输入框（同时核对开头与结尾，防止长文只输入了一部分就误判完成，最多约 0.9s）
        let probe = String(wanted.prefix(8))
        let tail = String(wanted.suffix(8))
        for poll in 0..<6 {
            let (_, verifyLines) = try await capture(pid: pid, roi: inputRect)
            let typed = Self.alnumOnly(verifyLines.map { $0.text }.joined())
            if !probe.isEmpty, typed.contains(probe), (wanted.count <= 16 || typed.contains(tail)) { return }
            if poll < 5 { try await sleepRand(100...160) }
        }
        throw SenderError.verifyFailed("输入框未检测到完整填入的内容")
    }

    /// 归一化编辑相似度（0~1）：容忍 OCR 对长句中间个别字的误识，避免同一草稿重复填入被误判为串发
    private static func editSimilarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return 0 }
        let maxLen = max(x.count, y.count)
        if Double(abs(x.count - y.count)) / Double(maxLen) > 0.18 { return 0 }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(maxLen)
    }

    private func clickSendButton(pid: pid_t, targetName: String) async throws {
        // 发送前留出拟人核对停顿（模拟人工检查输入框内容）
        try await sleepRand(450...900)
        ensureMainWindowOnScreen(pid: pid)
        try await waitForUserIdle()
        let (win, lines) = try await capture(pid: pid)
        // 点击前复核右侧标题栏仍是目标会话，防止暂停期间用户切换了聊天对象导致误发
        let alnumTarget = Self.alnumOnly(targetName)
        let titleMatched = lines.contains { line in
            let dx = line.rect.midX - win.rect.minX
            let dy = line.rect.midY - win.rect.minY
            guard dx > 310, dy > 8, dy < 48 else { return false }
            return Self.titleMatches(line.text, target: alnumTarget)
        }
        guard titleMatched else {
            let shown = lines.filter { $0.rect.midX - win.rect.minX > 310 && $0.rect.midY - win.rect.minY < 48 }
                .map { $0.text }.joined(separator: " ")
            throw SenderError.titleMismatch(String(shown.prefix(24)))
        }
        let btnArea = CGRect(x: win.rect.maxX - 140, y: win.rect.maxY - 60, width: 130, height: 55)
        let vis = visibleScreenRect(containingQuartz: win.rect.center) ?? NSScreen.main.map {
            let vf = $0.visibleFrame
            return CGRect(x: vf.minX, y: $0.frame.maxY - vf.maxY, width: vf.width, height: vf.height)
        }
        let clampPoint: (CGPoint) -> CGPoint = { p in
            guard let vis else { return p }
            return CGPoint(x: min(max(p.x, vis.minX + 10), vis.maxX - 10),
                           y: min(max(p.y, vis.minY + 10), vis.maxY - 10))
        }
        reportActivity("正在点击「\(targetName)」的发送按钮…")
        if let btn = lines.first(where: { Self.norm($0.text) == "发送" && btnArea.contains($0.rect.center) }) {
            // 绿色发送按钮约 70×28pt，文字中心 ±10×4pt 随机偏移（钳制在屏幕可见区域内）
            try hidClick(clampPoint(btn.rect.center), jitter: CGSize(width: 10, height: 4))
        } else {
            // 兜底：微信输入区右下角的绿色「发送」按钮固定位置
            try hidClick(clampPoint(CGPoint(x: win.rect.maxX - 38, y: win.rect.maxY - 28)),
                         jitter: CGSize(width: 8, height: 4))
        }
        // 越过此点即视为「已点击发送」（非幂等）：后续任何截图或校验失败都不得再走自动重试
        do {
            try await sleepRand(450...750)
            let (_, after) = try await capture(pid: pid)
            let inputArea = CGRect(x: win.rect.minX + 310, y: win.rect.maxY - 165,
                                   width: win.rect.width - 375, height: 102)
            let remain = after.filter { inputArea.contains($0.rect.center) }.map { $0.text }.joined()
            guard remain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SenderError.sendUnconfirmed("点击发送后输入框仍有文字，未能确认消息已发出。为防止重复发送已停止自动重试，请先到微信「\(targetName)」确认。")
            }
        } catch let e as SenderError {
            if case .sendUnconfirmed = e { throw e }
            throw SenderError.sendUnconfirmed("点击发送后截图校验异常（\(e.localizedDescription)）。为防止重复发送已停止自动重试，请先到微信「\(targetName)」确认。")
        } catch {
            throw SenderError.sendUnconfirmed("点击发送后校验异常（\(error.localizedDescription)）。为防止重复发送已停止自动重试，请先到微信「\(targetName)」确认。")
        }
    }

    /// 发送后回读本地只读库（9200）确认消息已落到目标会话，并抽查最近活跃会话是否发生串台。
    /// 返回非空字符串表示确认失败的原因（结果未知，禁止自动重发）；返回 nil 表示已核对落库。
    private func verifyPersistedInDB(text: String, targetName: String, talker: String?, since: TimeInterval) async -> String? {
        guard let talker, !talker.isEmpty else { return nil }   // 未提供 talker 时退化为仅校验输入框清空
        let wanted = Self.alnumOnly(text)
        guard !wanted.isEmpty else { return nil }
        let probe = String(wanted.prefix(10))
        let tail = String(wanted.suffix(8))
        let minTs = since - 8
        let enc = talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? talker
        guard let targetURL = URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=5&order=desc") else { return nil }

        func msgMatches(_ m: [String: Any]) -> Bool {
            let ts = (m["create_time"] as? Double) ?? Double(m["create_time"] as? Int ?? 0)
            guard ts >= minTs else { return false }
            let outgoing = (m["direction"] as? String) == "outgoing" || (m["is_send"] as? Int) == 1
            guard outgoing, (m["msg_type"] as? Int ?? 1) == 1 else { return false }
            let body = Self.alnumOnly((m["snippet"] as? String) ?? "")
            guard !body.isEmpty else { return false }
            return body.contains(probe) && (wanted.count <= 18 || body.contains(tail) || Self.editSimilarity(wanted, body) >= 0.85)
        }

        // 1. 轮询目标会话（微信写 SQLite 可能有短暂延迟），最多约 6 秒
        var serviceReachable = false
        for attempt in 0..<7 {
            if attempt > 0 { try? await sleepRand(650...950) }
            if let (data, resp) = try? await URLSession.shared.data(from: targetURL),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                serviceReachable = true
                let items = json["items"] as? [[String: Any]] ?? []
                if items.contains(where: msgMatches) {
                    if let leak = await detectCrossSessionLeak(text: wanted, talker: talker, since: minTs) {
                        return leak
                    }
                    dbg("WeChatSender DB verified outgoing message in \(talker) (len=\(text.count))")
                    return nil
                }
            }
        }

        // 2. 目标会话未查到：再排查是否误发到了其他最近活跃会话
        if let leak = await detectCrossSessionLeak(text: wanted, talker: talker, since: minTs) {
            return leak
        }
        if !serviceReachable {
            return "点击发送后输入框已清空，但本地数据服务（9200）未响应，未能核对聊天记录。为防止重复发送已停止自动重试，请先到微信「\(targetName)」确认是否已发出。"
        }
        return "点击发送后输入框已清空，但暂未在「\(targetName)」的聊天记录中核对到该消息（可能正在发送或网络延迟）。为防止重复发送已停止自动重试，请到微信确认；若确认未收到再重发。"
    }

    /// 检查最近活跃的其他会话最新一条 outgoing 消息是否命中刚发送的内容（防串台熔断）
    private func detectCrossSessionLeak(text: String, talker: String, since: TimeInterval) async -> String? {
        guard let url = URL(string: CLI_BASE + "/api/v1/sessions?limit=8&order=desc"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = json["items"] as? [[String: Any]] else { return nil }
        let wanted = Self.alnumOnly(text)
        let probe = String(wanted.prefix(10))
        let tail = String(wanted.suffix(8))
        for s in sessions {
            guard let other = s["username"] as? String, other != talker, !other.hasPrefix("gh_"),
                  let enc = other.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let murl = URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=1&order=desc"),
                  let (mdata, mresp) = try? await URLSession.shared.data(from: murl),
                  (mresp as? HTTPURLResponse)?.statusCode == 200,
                  let mj = try? JSONSerialization.jsonObject(with: mdata) as? [String: Any],
                  let last = (mj["items"] as? [[String: Any]])?.first else { continue }
            let ts = (last["create_time"] as? Double) ?? Double(last["create_time"] as? Int ?? 0)
            let outgoing = (last["direction"] as? String) == "outgoing" || (last["is_send"] as? Int) == 1
            let body = Self.alnumOnly((last["snippet"] as? String) ?? "")
            if ts >= since, outgoing, !probe.isEmpty, body.contains(probe),
               (wanted.count <= 18 || body.contains(tail) || Self.editSimilarity(wanted, body) >= 0.85) {
                let name = (s["display_name"] as? String) ?? other
                dbg("WeChatSender LEAK detected in \(other): text appeared outside target \(talker)")
                return "警告：检测到刚发送的内容出现在了会话「\(name)」而非目标「\(talker)」，已立即停止。请马上打开微信检查，避免进一步误发！"
            }
        }
        return nil
    }

    private func hidClick(_ pt: CGPoint, jitter: CGSize = CGSize(width: 6, height: 4)) throws {
        // 拟人点击：在目标控件安全范围内加随机偏移，避免每次命中同一像素坐标
        let target = CGPoint(x: pt.x + CGFloat.random(in: -jitter.width...jitter.width),
                             y: pt.y + CGFloat.random(in: -jitter.height...jitter.height))
        // 记录当前光标位置，点击后归位，避免打断用户后续操作
        let originalPos = CGEvent(source: nil)?.location ?? target
        // 点击前校验：若当前光标与上次程序归位位置偏差较大，说明期间用户动过鼠标；若刚动过（<2s），先让出控制权等停手
        if let last = lastCursorPos, hypot(originalPos.x - last.x, originalPos.y - last.y) > 30,
           physicalMouseIdle() < 2.0 {
            dbg("WeChatSender hidClick: cursor moved by user since last action (\(last) -> \(originalPos)), yielding")
            throw SenderError.interruptedByUser
        }
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleepRand(80_000...170_000)
        // 落点校验：移动后回读真实光标位置，若未到达目标附近（被屏幕边缘限制或被用户抢占），取消本次点击
        let landed = CGEvent(source: nil)?.location ?? target
        guard hypot(landed.x - target.x, landed.y - target.y) <= 6 else {
            dbg("WeChatSender hidClick: cursor landing mismatch (\(target) -> \(landed))")
            if hypot(originalPos.x - target.x, originalPos.y - target.y) > 2 {
                CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
            }
            lastCursorPos = originalPos
            throw SenderError.interruptedByUser
        }
        // 按下前的最后一道闸：若这 100ms 内你刚好伸手移动了物理鼠标或光标偏离落点，立即取消按下并归位，防止点错位置
        let beforeDown = CGEvent(source: nil)?.location ?? target
        if physicalMouseIdle() < 0.35 || hypot(beforeDown.x - target.x, beforeDown.y - target.y) > 6 {
            if hypot(originalPos.x - target.x, originalPos.y - target.y) > 2 {
                CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
            }
            lastCursorPos = originalPos
            throw SenderError.interruptedByUser
        }
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleepRand(45_000...95_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleepRand(40_000...90_000)
        if hypot(originalPos.x - target.x, originalPos.y - target.y) > 2 {
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        lastCursorPos = originalPos
    }

    private func sleepRand(_ range: ClosedRange<UInt64>) async throws {
        try await Task.sleep(nanoseconds: UInt64.random(in: range) * 1_000_000)
    }

    private func usleepRand(_ range: ClosedRange<UInt32>) {
        usleep(UInt32.random(in: range))
    }

    private func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.postToPid(pid)
        usleepRand(22_000...48_000)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.postToPid(pid)
    }

    private func sendHIDKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleepRand(32_000...75_000)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
        usleepRand(45_000...95_000)
    }

    /// 通过 NSPasteboard + Cmd+V 粘贴（自绘搜索框对 Unicode 键盘事件响应不稳定，剪贴板粘贴走标准编辑命令），完成后恢复原剪贴板
    private func pasteText(_ text: String, to pid: pid_t) {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]]? = pb.pasteboardItems?.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { dict[type] = data }
            }
            return dict
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        usleepRand(60_000...130_000)
        sendKey(9, flags: .maskCommand, to: pid)   // Cmd+V
        usleepRand(170_000...290_000)
        pb.clearContents()
        if let saved, !saved.isEmpty {
            let items = saved.map { dict -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in dict { item.setData(data, forType: type) }
                return item
            }
            pb.writeObjects(items)
        }
    }

    /// 逐字剪贴板粘贴正文（打字机效果）：兼容中文、emoji 与换行，不受中文输入法候选状态影响。
    /// 每字间隔随机 55~115ms，换行稍停 140~240ms；定期检测物理鼠标，若用户接管操作则抛 interruptedByUser 暂停。
    private func pasteTextGradually(_ text: String, to pid: pid_t) throws {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]]? = pb.pasteboardItems?.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { dict[type] = data }
            }
            return dict
        }
        defer {
            pb.clearContents()
            if let saved, !saved.isEmpty {
                let items = saved.map { dict -> NSPasteboardItem in
                    let item = NSPasteboardItem()
                    for (type, data) in dict { item.setData(data, forType: type) }
                    return item
                }
                pb.writeObjects(items)
            }
        }

        let chars = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        let punctuation: Set<Character> = ["，", "。", "！", "？", "、", "；", "：", "…", ".", ",", "!", "?", ";", ":"]
        var nextPhrasePause = Int.random(in: 3...7)
        for (idx, ch) in chars.enumerated() {
            if idx % 3 == 0 && physicalMouseIdle() < 1.0 {
                dbg("WeChatSender gradual paste interrupted at \(idx)/\(chars.count) by user mouse")
                throw SenderError.interruptedByUser
            }
            pb.clearContents()
            pb.setString(String(ch), forType: .string)
            usleepRand(12_000...24_000)
            sendKey(9, flags: .maskCommand, to: pid)   // Cmd+V 粘贴当前单字

            // 拟人打字节奏：基础随机键间隔 + 标点/换行停顿 + 短语间停顿 + 偶发思考停顿
            if ch == "\n" {
                usleepRand(250_000...450_000)
                nextPhrasePause = idx + Int.random(in: 3...7)
            } else if punctuation.contains(ch) {
                usleepRand(180_000...320_000)
            } else {
                usleepRand(65_000...135_000)
                if idx >= nextPhrasePause {
                    usleepRand(120_000...260_000)
                    nextPhrasePause = idx + Int.random(in: 3...7)
                } else if Int.random(in: 0..<100) < 6 {
                    usleepRand(280_000...520_000)
                }
            }
        }
    }

    /// 关闭微信 4.x 残留的「搜索聊天记录」等独立搜索窗口，收起主窗口顶部搜索下拉浮层，并 AXRaise 主窗口。
    /// 仅发送 Esc 与关闭搜索子窗口，绝不向输入框发送全选/删除，避免误伤草稿。
    private func dismissSearchOverlays(pid: pid_t) {
        let axApp = AXUIElementCreateApplication(pid)
        var winsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return }
        var mainWin: AXUIElement?
        var bestArea: CGFloat = 0
        var closedSearchWin = false
        for w in wins {
            var titleRef: AnyObject?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)
            let title = (titleRef as? String) ?? ""
            var sizeRef: AnyObject?
            AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
            var sz = CGSize.zero
            if let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID(),
               AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) {
                if title.contains("搜索") && !(sz.width >= 800 && sz.height >= 500) {
                    var closeRef: AnyObject?
                    if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &closeRef) == .success,
                       let closeBtn = closeRef {
                        AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
                        closedSearchWin = true
                    }
                    continue
                }
                if sz.width >= 800, sz.height >= 500, sz.width * sz.height > bestArea {
                    bestArea = sz.width * sz.height
                    mainWin = w
                } else if mainWin == nil {
                    mainWin = w
                }
            }
        }
        if let mainWin {
            AXUIElementPerformAction(mainWin, "AXRaise" as CFString)
            if let pos = axPosition(mainWin), let size = axSize(mainWin) {
                let mainRect = CGRect(origin: pos, size: size)
                // 若顶部搜索下拉浮层仍在，发送 Esc 并点击右侧消息区安全空白处（避开标题栏 dy<48 与底部输入框 maxY-165）收起焦点
                if searchDropdownWindow(pid: pid, mainRect: mainRect) != nil {
                    sendKey(53, to: pid)
                    usleep(60_000)
                    if let drop = searchDropdownWindow(pid: pid, mainRect: mainRect) {
                        let safeSpot = CGPoint(x: mainRect.minX + mainRect.width * 0.65,
                                               y: mainRect.minY + 130)
                        let original = CGEvent(source: nil)?.location ?? safeSpot
                        let src = CGEventSource(stateID: .hidSystemState)
                        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: drop.rect.center, mouseButton: .left)?
                            .post(tap: .cghidEventTap)
                        usleep(30_000)
                        // 直接点击下拉浮层外侧的主窗口消息区，让搜索框失焦并收起浮层
                        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: safeSpot, mouseButton: .left)?
                            .post(tap: .cghidEventTap)
                        usleep(50_000)
                        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: safeSpot, mouseButton: .left)?
                            .post(tap: .cghidEventTap)
                        if hypot(original.x - safeSpot.x, original.y - safeSpot.y) > 2 {
                            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: original, mouseButton: .left)?
                                .post(tap: .cghidEventTap)
                        }
                        lastCursorPos = original
                        _ = drop
                    }
                }
            }
        } else if closedSearchWin {
            dbg("WeChatSender closed residual search window(s)")
        }
    }

    private func axPosition(_ element: AXUIElement) -> CGPoint? {
        var ref: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(ref as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    private func axSize(_ element: AXUIElement) -> CGSize? {
        var ref: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(ref as! AXValue, .cgSize, &sz) ? sz : nil
    }

    /// 物理鼠标（移动/左右键/滚轮）的静默秒数。
    /// 实测程序通过 CGEvent.post(.cghidEventTap) 发出的模拟事件不会刷新该 HID 计时，因此可准确区分人手动与程序移动。
    private func physicalMouseIdle() -> TimeInterval {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
    }

    /// 等待物理鼠标停手 2 秒（连续操作超过 45 秒则抛 userBusy 取消本次任务，避免一直占用发送队列或突然抢回鼠标）
    private func waitForUserIdle(maxWait: TimeInterval = 45) async throws {
        try checkCancelled()
        if physicalMouseIdle() >= 2.0 { return }
        dbg("WeChatSender pause: physical mouse activity detected, waiting for user idle…")
        reportActivity("检测到用户在使用鼠标，已暂停操作…", paused: true)
        let start = Date()
        while physicalMouseIdle() < 2.0 {
            try checkCancelled()
            if Date().timeIntervalSince(start) > maxWait { throw SenderError.userBusy }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try checkCancelled()
        reportActivity("用户已停手，继续执行…")
        try await sleepRand(120...220)
    }

    /// 查找微信主窗口对应的 AX 元素（尺寸 >= 800×500 的最大窗口）
    private func mainAXWindow(pid: pid_t) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(pid)
        var winsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return nil }
        var best: AXUIElement?
        var bestArea: CGFloat = 0
        for w in wins {
            var sizeRef: AnyObject?
            AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
            var sz = CGSize.zero
            if let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID(),
               AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz),
               sz.width >= 800, sz.height >= 500, sz.width * sz.height > bestArea {
                bestArea = sz.width * sz.height
                best = w
            }
        }
        return best
    }

    /// 把部分移出屏幕（如只有一半在屏幕内、右下角发送按钮看不到）的微信主窗口移回可见区域。
    /// 统一在 Quartz 全局坐标系（左上角原点）下计算，屏幕可见区域由 AppKit 左下角原点换算：qy = primaryHeight - vf.maxY。
    private func ensureMainWindowOnScreen(pid: pid_t) {
        guard let win = mainAXWindow(pid: pid) else { return }
        var posRef: AnyObject?
        var sizeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return }
        let frame = CGRect(origin: pos, size: size)
        guard let vis = visibleScreenRect(containingQuartz: frame.center) else { return }

        // 窗口右下角（发送按钮所在区域）超出可见区域，或窗口本身大半在屏幕外时才调整
        let btnZoneVisible = vis.insetBy(dx: 8, dy: 8).contains(CGPoint(x: frame.maxX - 38, y: frame.maxY - 28))
        let intersection = frame.intersection(vis)
        let visibleRatio = intersection.isNull ? 0 : (intersection.width * intersection.height) / (frame.width * frame.height)
        guard !btnZoneVisible || visibleRatio < 0.85 else { return }

        let pad: CGFloat = 16
        let minX = vis.minX + pad
        let minY = vis.minY + pad
        let maxX = max(minX, vis.maxX - size.width - pad)
        let maxY = max(minY, vis.maxY - size.height - pad)
        var newPos = CGPoint(x: min(max(pos.x, minX), maxX), y: min(max(pos.y, minY), maxY))
        guard hypot(newPos.x - pos.x, newPos.y - pos.y) > 2,
              let axVal = AXValueCreate(.cgPoint, &newPos) else { return }
        let err = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axVal)
        dbg(String(format: "WeChatSender moved main window from (%.1f, %.1f) to (%.1f, %.1f), AX err=%d",
                   pos.x, pos.y, newPos.x, newPos.y, err.rawValue))
        usleep(180_000)
    }

    /// 找到包含指定 Quartz 点（或距离最近）的 NSScreen.visibleFrame，并转换为 Quartz 左上角坐标
    private func visibleScreenRect(containingQuartz pt: CGPoint) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        let primaryH = primary.frame.height
        var best: (rect: CGRect, dist: CGFloat)?
        for s in NSScreen.screens {
            let vf = s.visibleFrame
            let qRect = CGRect(x: vf.minX, y: primaryH - vf.maxY, width: vf.width, height: vf.height)
            if qRect.contains(pt) { return qRect }
            let cx = min(max(pt.x, qRect.minX), qRect.maxX)
            let cy = min(max(pt.y, qRect.minY), qRect.maxY)
            let d = hypot(cx - pt.x, cy - pt.y)
            if best == nil || d < best!.dist { best = (qRect, d) }
        }
        return best?.rect
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

class FloatPanel: NSObject {
    /// 助手视图树根（挂进工作台侧栏 host；原悬浮窗 NSPanel 壳已移除）
    var rootView: NSView!
    var statusField: NSTextField!      // 左下角：当前动作状态
    var footDot: NSView!
    var connDot: NSView!               // 左上角 OhMyWx 旁：服务连接状态点
    var connLabel: NSTextField!
    var searchField: NSTextField!
    var composerInput: NSTextField!
    var chatAvatar: AvatarView!
    var chatAvatarText: NSTextField!
    var statusSpinner: NSProgressIndicator!
    private var isServiceConnected = false
    private var activityDepth = 0
    private var idleResetTimer: Timer?
    // 三栏：左会话列表 / 中消息记录 / 右建议+提醒（三张独立卡片，原型 .panel）
    var listScroll: NSScrollView!
    var listStack: NSStackView!
    var chatTitle: NSTextField!
    var msgScroll: NSScrollView!
    var msgStack: NSStackView!
    var rightScroll: NSScrollView!
    var rightStack: NSStackView!
    // 右侧操作中心顶部的风控/限流/熔断提示横幅（独立刷新倒计时，不整页重绘以免打断编辑）
    var riskBanner: NSStackView?
    weak var riskCountdownLabel: NSTextField?
    var riskTimer: Timer?
    var riskRemainSec = 0
    var riskIsCircuit = false
    var riskReason = ""
    var aiCards: [String: NSStackView] = [:]   // 右栏卡片引用：ai-actions 快捷入口定位/闪高亮用
    var msgActionLoading: (serverId: Int64, kind: String)?   // 中栏单条消息 AI 操作 loading
    var calReminderLoading = false                            // 右栏日程卡片解析中状态
    var openMenu: NSStackView?    // 当前展开的消息操作菜单（滚动或操作后收起）
    var openTrigger: NSButton?
    var listCard: NSView!
    var chatCard: NSView!
    var aiCard: NSView!
    var loadingTimer: Timer?
    var configTimer: Timer?
    var task: Task<Void, Never>?
    var bridgeTask: Task<Void, Never>?
    var onOpenSettings: (() -> Void)?
    var onBackToDashboard: (() -> Void)?
    var onOpenMaterials: (() -> Void)?
    var sendModeBtn: NSButton?
    // 会话状态
    var convs: [String: ConvState] = [:]
    var rows: [String: ConvRow] = [:]
    /// 好友标签缓存：只存非空标签，避免全量 1.8 万联系人常驻内存
    var contactLabels: [String: [String]]?
    var loadingContactLabels = false
    var selectedTalker: String?
    var prefilling = false                 // 历史预填不算未读
    var suggestLoadingFor: String?         // 正在为哪个会话生成建议
    var pendingReminder: (id: String, title: String, dt: String, notes: String, talker: String)?
    // 右栏「待确认 | 当前会话」切换与待确认列表（落盘 Application Support/OhMyWx/pending-items.json）
    enum RightTab { case pending, session }
    var rightTab: RightTab = .pending
    var pendingItems: [PendingItem] = []
    var sessionAnalyses: [String: SessionAnalysisSnapshot] = [:]
    /// 待确认 / 分析快照变更回调（Workbench 用来刷新 Dashboard 实际数据）
    var onDataChanged: (() -> Void)?
    /// 日历写入结果回调（Dashboard 直接添加日历时同步提示成功/失败）
    var onCalendarResult: ((Bool, String) -> Void)?
    var rightTabBar: NSStackView!
    var pendingTabBtn: NSButton!
    var sessionTabBtn: NSButton!
    var pendingTabIndicator: NSView!
    var sessionTabIndicator: NSView!
    var maxGroups = 20
    var autoMode = false
    var autoFriends = true
    var autoSuggestGroups = false
    var autoSuggestReplies = true
    var suggestGroupKeywords: [String] = []   // 群名关键字粗筛：未命中时不提前弹「正在生成」加载态（后端仍做精确裁决）
    var suggestGroupAtOnly = false
    var suggestFriendLabelSets: [[String]] = []   // 各好友建议 Agent 要求的标签集合；空数组代表该 Agent 不限标签
    var selfNickName = ""
    var selfWxid = ""
    var autoReminders = false
    var autoTodoSummary = false
    var sendMode: SendMode = .manual       // 发送模式：手动复制 / 预演填入待确认 / 全自动发送
    var vlmEnabled = false               // 多模态（vLLM）开关：决定媒体消息 ••• 是否提供 AI 分析项
    // 左栏会话分页：sessionPool 存「已抓取但还没显示成会话行」的好友/群（按 API 倒序），
    // 向下滚动时先消化 pool，pool 空了再按 poolRawOffset 抓下一页。
    var sessionPool: [[String: Any]] = []
    var poolRawOffset = 0
    var sessionsHasMore = false
    var loadingSessions = false
    // 滚动通知观察者 token（NSScrollView 无 delegate，用 didLiveScroll 通知驱动分页）
    var scrollTokens: [NSObjectProtocol] = []
    // 左/中栏宽度约束（分隔条拖拽时改 constant，右栏吃剩余宽度）
    var listWidthC: NSLayoutConstraint!
    var chatWidthC: NSLayoutConstraint!

    override init() { super.init(); buildAll() }

    private func buildAll() {
        // 嵌入工作台侧栏：root 透明玻璃化（背景 vibrancy 由侧栏 host 提供），尺寸由 host 约束决定
        let root = NSView(frame: .zero)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        rootView = root

        // 标题栏：brand 色块 + 标题 + 副标题（对齐原型 titlebar 58px）
        let brand = NSView()
        brand.wantsLayer = true
        brand.layer?.cornerRadius = 7
        brand.layer?.backgroundColor = NSColor(calibratedRed: 0x20/255, green: 0xbd/255, blue: 0x73/255, alpha: 1).cgColor  // #20bd73
        brand.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(brand)

        let brandLabel = NSTextField(labelWithString: "TB")
        brandLabel.font = .systemFont(ofSize: 11, weight: .bold)
        brandLabel.textColor = .white
        brandLabel.alignment = .center
        brandLabel.translatesAutoresizingMaskIntoConstraints = false
        brand.addSubview(brandLabel)

        let title = NSTextField(labelWithString: "OhMyWx")
        title.font = .systemFont(ofSize: 16, weight: .semibold)   // 原型 titlebar strong 16px
        title.textColor = UI.text
        title.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(title)

        // 左上角连接状态徽标（原中栏左下角的「已连接」上移到这里）
        connDot = NSView()
        connDot.wantsLayer = true
        connDot.layer?.cornerRadius = 4
        connDot.layer?.backgroundColor = UI.warn.cgColor
        connDot.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(connDot)

        connLabel = NSTextField(labelWithString: "连接中…")
        connLabel.font = .systemFont(ofSize: 12, weight: .medium)
        connLabel.textColor = UI.footText
        connLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(connLabel)

        let dashboardBtn = NSButton(title: "Dashboard", target: self, action: #selector(dashboardTapped))
        dashboardBtn.bezelStyle = .rounded
        dashboardBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        dashboardBtn.image = NSImage(systemSymbolName: "house", accessibilityDescription: "返回 Dashboard")
        dashboardBtn.image?.size = NSSize(width: 12, height: 12)
        dashboardBtn.imagePosition = .imageLeft
        dashboardBtn.contentTintColor = UI.text
        dashboardBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dashboardBtn)

        // 右上角「素材库」：整页切到素材库管理页
        let materialsBtn = NSButton(title: "素材库", target: self, action: #selector(materialsTapped))
        materialsBtn.bezelStyle = .rounded
        materialsBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        materialsBtn.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "素材库")
        materialsBtn.image?.size = NSSize(width: 12, height: 12)
        materialsBtn.imagePosition = .imageLeft
        materialsBtn.contentTintColor = UI.text
        materialsBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(materialsBtn)

        // 右上角「配置」：整页切到设置表单（返回由设置页左上「‹ 返回」负责）
        let configBtn = NSButton(title: "配置", target: self, action: #selector(settingsTapped))
        configBtn.bezelStyle = .rounded
        configBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        configBtn.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "配置")
        configBtn.image?.size = NSSize(width: 12, height: 12)
        configBtn.imagePosition = .imageLeft
        configBtn.contentTintColor = UI.text
        configBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(configBtn)

        func hairline(_ horizontal: Bool) -> NSView {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = UI.line.cgColor   // 原型 line #e8e8ec
            v.translatesAutoresizingMaskIntoConstraints = false
            return v
        }

        // 一栏 = 滚动视图 + 竖向 stack（documentView 宽随可视区）
        func column() -> (NSScrollView, NSStackView) {
            let sc = NSScrollView(frame: .zero)
            sc.hasVerticalScroller = true
            sc.scrollerStyle = .overlay
            sc.autohidesScrollers = true
            sc.drawsBackground = false
            sc.translatesAutoresizingMaskIntoConstraints = false
            // 关键：禁止 scrollView 按内容自适应宽度，否则长文本（如小程序 XML）会把面板撑到几千像素宽
            sc.setContentHuggingPriority(.init(50), for: .horizontal)
            sc.setContentCompressionResistancePriority(.init(50), for: .horizontal)
            let st = NSStackView()
            st.orientation = .vertical
            st.alignment = .leading
            st.spacing = 4
            st.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 6, right: 6)
            st.translatesAutoresizingMaskIntoConstraints = false
            sc.contentView = FlippedClipView()   // 先换 clipView 再绑宽度约束
            sc.documentView = st
            st.widthAnchor.constraint(equalTo: sc.contentView.widthAnchor).isActive = true
            return (sc, st)
        }
        (listScroll, listStack) = column()
        (msgScroll, msgStack) = column()
        (rightScroll, rightStack) = column()
        // 右栏内容区（原型 aicontent：padding 14、卡间距 13；column() 默认的 6/4 是给会话列表的）
        rightStack.spacing = 12   // 原型 aicontent gap 12px
        rightStack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        msgStack.spacing = 8
        // 原型 .messages padding 17px 46px 17px 20px：右留 46 给消息 hover 的 ••• 浮层（right:-13 不裁切）
        msgStack.edgeInsets = NSEdgeInsets(top: 17, left: 20, bottom: 17, right: 46)
        // 滚动监听：NSScrollView 没有 delegate（那是 iOS UIScrollView 的概念），macOS 用
        // didLiveScroll 通知——用户滚动（触控板/鼠标/拖滚动条）时在主线程触发。
        // 左栏到底加载更早会话、中栏到顶加载更早消息。程序化滚动不触发，不会自激。
        scrollTokens.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: listScroll, queue: nil) { [weak self] _ in
            // queue:nil = 投递线程（主线程）同步回调；queue:.main 死态不排空 → 改泵
            wxOnMain { self?.handleListScroll() }
        })
        scrollTokens.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: msgScroll, queue: nil) { [weak self] _ in
            wxOnMain { self?.closeOpenMsgMenu(); self?.handleMsgScroll() }
        })
        // 图片异步加载完成后高度会变大：若视口原本贴近底部，保持贴底，避免被顶到中间
        scrollTokens.append(NotificationCenter.default.addObserver(
            forName: .wxSenderActivity, object: nil, queue: nil) { [weak self] note in
            let text = note.userInfo?["text"] as? String ?? ""
            let paused = note.userInfo?["paused"] as? Bool ?? false
            wxOnMain { self?.updateActivity(text, paused: paused) }
        })
        scrollTokens.append(NotificationCenter.default.addObserver(
            forName: .wxMessageImageDidResize, object: nil, queue: nil) { [weak self] _ in
            wxOnMain {
                guard let self, self.selectedTalker != nil else { return }
                let clipH = self.msgScroll.contentView.bounds.height
                let docH = self.msgStack.bounds.height
                let y = self.msgScroll.contentView.bounds.origin.y
                if docH - (y + clipH) < 160 { self.scrollMsgToBottom() }
            }
        })

        chatTitle = NSTextField(labelWithString: "选择会话")
        chatTitle.font = .systemFont(ofSize: 15, weight: .semibold)   // 原型 chatname 15px/650
        chatTitle.textColor = UI.text
        chatTitle.lineBreakMode = .byTruncatingTail
        chatTitle.translatesAutoresizingMaskIntoConstraints = false

        // 中栏头部（头像 40px + 名称 + 建议回复发送模式标签）
        chatAvatar = AvatarView()
        chatAvatar.translatesAutoresizingMaskIntoConstraints = false
        chatAvatarText = chatAvatar.textLabel

        let modeBtn = NSButton(title: "", target: self, action: #selector(settingsTapped))
        modeBtn.isBordered = false
        modeBtn.font = .systemFont(ofSize: 10.5, weight: .medium)
        modeBtn.translatesAutoresizingMaskIntoConstraints = false
        modeBtn.toolTip = "全局建议回复发送方式，点击前往配置页修改"
        modeBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
        sendModeBtn = modeBtn

        let chatHeadSep = hairline(true)
        chatHeadSep.layer?.backgroundColor = NSColor(calibratedRed: 0xee/255, green: 0xee/255, blue: 0xf1/255, alpha: 1).cgColor // #eeeef1

        // 右栏固定头（原型 aihead：钉在面板顶、仅 border-bottom；robot 42 + 标题/副标题 + ⚙）
        let aiheadSep = hairline(true)
        aiheadSep.layer?.backgroundColor = UI.aiheadBorder.cgColor   // #eff1f4

        let aihead = NSStackView()
        aihead.orientation = .horizontal
        aihead.spacing = 12
        aihead.alignment = .centerY
        aihead.wantsLayer = true
        aihead.layer?.backgroundColor = UI.aiheadBg.cgColor
        aihead.edgeInsets = NSEdgeInsets(top: 17, left: 18, bottom: 17, right: 18)   // 原型 aihead padding 17 18
        aihead.translatesAutoresizingMaskIntoConstraints = false
        let robot = NSView()
        robot.wantsLayer = true
        robot.layer?.cornerRadius = 13
        robot.layer?.backgroundColor = UI.pale.cgColor
        robot.translatesAutoresizingMaskIntoConstraints = false
        let robotIcon = NSTextField(labelWithString: "✦")
        robotIcon.font = .systemFont(ofSize: 22)
        robotIcon.textColor = UI.blue
        robotIcon.alignment = .center
        robotIcon.translatesAutoresizingMaskIntoConstraints = false
        robot.addSubview(robotIcon)
        NSLayoutConstraint.activate([
            robot.widthAnchor.constraint(equalToConstant: 42),
            robot.heightAnchor.constraint(equalToConstant: 42),
            robotIcon.centerXAnchor.constraint(equalTo: robot.centerXAnchor),
            robotIcon.centerYAnchor.constraint(equalTo: robot.centerYAnchor),
        ])
        aihead.addArrangedSubview(robot)
        let headCol = NSStackView()
        headCol.orientation = .vertical
        headCol.alignment = .leading
        headCol.spacing = 4
        let headTitle = NSTextField(labelWithString: "AI 操作中心")
        headTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        headTitle.textColor = NSColor(calibratedRed: 0x1e/255, green: 0x29/255, blue: 0x3b/255, alpha: 1) // #1e293b
        let headSub = NSTextField(labelWithString: "回复建议 · 日程识别 · 待办提取 · 重要消息")
        headSub.font = .systemFont(ofSize: 12)
        headSub.textColor = NSColor(calibratedRed: 0x87/255, green: 0x90/255, blue: 0x9d/255, alpha: 1) // #87909d
        // 窄窗口下允许标题/副标题尾部截断，避免单行 intrinsic 宽度与左中栏比例列宽同优先级冲突、锁死主窗口最大宽度
        headTitle.lineBreakMode = .byTruncatingTail
        headSub.lineBreakMode = .byTruncatingTail
        headTitle.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        headSub.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        headCol.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let headColCap = headCol.widthAnchor.constraint(lessThanOrEqualToConstant: 200)
        headColCap.isActive = true   // required 上限 200，确保 aihead.fittingSize 稳定在 348，消除窗口拉宽时的临界冲突
        headCol.addArrangedSubview(headTitle)
        headCol.addArrangedSubview(headSub)
        aihead.addArrangedSubview(headCol)
        let headSpacer = NSView()
        headSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        aihead.addArrangedSubview(headSpacer)
        let gearBtn = NSButton(title: "⚙", target: self, action: #selector(settingsTapped))
        gearBtn.isBordered = false
        gearBtn.font = .systemFont(ofSize: 15)
        gearBtn.contentTintColor = NSColor(calibratedRed: 0x60/255, green: 0x6b/255, blue: 0x7c/255, alpha: 1)
        gearBtn.translatesAutoresizingMaskIntoConstraints = false
        gearBtn.widthAnchor.constraint(equalToConstant: 34).isActive = true
        gearBtn.heightAnchor.constraint(equalToConstant: 34).isActive = true
        aihead.addArrangedSubview(gearBtn)

        // 三栏卡片（原型 .panel：白底、border #ececf0、圆角 17、阴影 0 3px 14px #14233c0d）
        func panelCard() -> NSView {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = UI.card.cgColor
            v.layer?.cornerRadius = 17
            v.layer?.borderWidth = 1
            v.layer?.borderColor = UI.panelBorder.cgColor
            v.layer?.shadowColor = NSColor(calibratedRed: 0x14/255, green: 0x23/255, blue: 0x3c/255, alpha: 1).cgColor
            v.layer?.shadowOpacity = 0.051
            v.layer?.shadowOffset = NSSize(width: 0, height: -3)
            v.layer?.shadowRadius = 7
            v.translatesAutoresizingMaskIntoConstraints = false
            return v
        }
        listCard = panelCard()
        chatCard = panelCard()
        aiCard = panelCard()
        root.addSubview(listCard)
        root.addSubview(chatCard)
        root.addSubview(aiCard)
        // 固定头要贴面板顶边，圆角处需裁剪（阴影在 layer 自身，不受 masksToBounds 影响）
        aiCard.layer?.masksToBounds = true
        aiCard.addSubview(aihead)
        aiCard.addSubview(aiheadSep)

        // 右栏二级切换：「待确认 (N) | 当前会话」
        let tabBar = NSStackView()
        tabBar.orientation = .horizontal
        tabBar.distribution = .fillEqually
        tabBar.alignment = .centerY
        tabBar.wantsLayer = true
        tabBar.layer?.backgroundColor = UI.card.cgColor
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        pendingTabBtn = makeRightTabButton("待确认", action: #selector(switchToPendingTab))
        sessionTabBtn = makeRightTabButton("当前会话", action: #selector(switchToSessionTab))
        tabBar.addArrangedSubview(pendingTabBtn)
        tabBar.addArrangedSubview(sessionTabBtn)
        let pInd = NSView()
        pInd.wantsLayer = true
        pInd.layer?.backgroundColor = UI.blue.cgColor
        pInd.translatesAutoresizingMaskIntoConstraints = false
        let sInd = NSView()
        sInd.wantsLayer = true
        sInd.layer?.backgroundColor = UI.blue.cgColor
        sInd.translatesAutoresizingMaskIntoConstraints = false
        pendingTabIndicator = pInd
        sessionTabIndicator = sInd
        tabBar.addSubview(pInd)
        tabBar.addSubview(sInd)
        NSLayoutConstraint.activate([
            pInd.leadingAnchor.constraint(equalTo: pendingTabBtn.leadingAnchor, constant: 28),
            pInd.trailingAnchor.constraint(equalTo: pendingTabBtn.trailingAnchor, constant: -28),
            pInd.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            pInd.heightAnchor.constraint(equalToConstant: 2),
            sInd.leadingAnchor.constraint(equalTo: sessionTabBtn.leadingAnchor, constant: 28),
            sInd.trailingAnchor.constraint(equalTo: sessionTabBtn.trailingAnchor, constant: -28),
            sInd.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            sInd.heightAnchor.constraint(equalToConstant: 2),
        ])
        rightTabBar = tabBar
        aiCard.addSubview(rightTabBar)
        // 初始列宽按原型比例 24%/44% 分配（1120 = 窗口基准宽；attachAssistant 后 setEmbeddedWidth 会按实际宽重设）；
        // AI 列吃剩余 ≈ 1120 − 269 − 493 − 58 = 300px（对齐旧 1160 悬浮面板的三栏余量）
        listWidthC = listCard.widthAnchor.constraint(equalToConstant: (1120 * 0.24).rounded())
        chatWidthC = chatCard.widthAnchor.constraint(equalToConstant: (1120 * 0.44).rounded())
        // 比例列宽优先级 300：高于单行文本抗拉伸 251（防止 ConvRow 长摘要撑大 fittingSize 锁死窗口最大宽度），
        // 低于抗压缩 750（窗口缩放至临界宽度时优先微调列宽，避免约束无解导致窗口尺寸回滚）
        listWidthC.priority = .init(300)
        chatWidthC.priority = .init(300)
        aiCard.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

        // 左栏搜索栏（原型 searchbar：search 42px 圆角 12 #f0f0f0 + filter 42px 圆角 11）
        let searchWrap = NSView()
        searchWrap.wantsLayer = true
        searchWrap.layer?.backgroundColor = UI.input.cgColor
        searchWrap.layer?.cornerRadius = 12
        searchWrap.translatesAutoresizingMaskIntoConstraints = false
        searchWrap.isHidden = false
        let searchIcon = NSTextField(labelWithString: "⌕")
        searchIcon.font = .systemFont(ofSize: 15)
        searchIcon.textColor = NSColor(calibratedRed: 0x78/255, green: 0x82/255, blue: 0x92/255, alpha: 1) // #788292
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchWrap.addSubview(searchIcon)
        searchField = NSTextField()
        searchField.placeholderString = "搜索好友或聊天内容..."
        searchField.font = .systemFont(ofSize: 14)
        searchField.textColor = UI.text
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchWrap.addSubview(searchField)
        listCard.addSubview(searchWrap)

        let filterBtn = NSButton(title: "☷", target: nil, action: nil)
        filterBtn.isBordered = false
        filterBtn.wantsLayer = true
        filterBtn.layer?.backgroundColor = UI.input.cgColor
        filterBtn.layer?.cornerRadius = 11
        filterBtn.contentTintColor = UI.footText
        filterBtn.font = .systemFont(ofSize: 17)
        filterBtn.translatesAutoresizingMaskIntoConstraints = false
        filterBtn.isHidden = false
        listCard.addSubview(filterBtn)

        let searchCaption = NSTextField(labelWithString: "消息会话")
        searchCaption.font = .systemFont(ofSize: 12)
        searchCaption.textColor = NSColor(calibratedRed: 0x9a/255, green: 0xa0/255, blue: 0xa9/255, alpha: 1) // #9aa0a9
        searchCaption.translatesAutoresizingMaskIntoConstraints = false
        searchCaption.isHidden = false
        listCard.addSubview(searchCaption)

        let footSep = hairline(true)

        // 底部动作状态栏：状态点 + 当前动作文字（原型 foot 47px，#536174 文字）
        footDot = NSView()
        footDot.wantsLayer = true
        footDot.layer?.cornerRadius = 4
        footDot.layer?.backgroundColor = UI.green.cgColor   // #22c55e
        footDot.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footDot)

        statusField = NSTextField(labelWithString: "空闲中")
        statusField.font = .systemFont(ofSize: 13)
        statusField.textColor = UI.footText   // #536174
        statusField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusField)

        statusSpinner = NSProgressIndicator()
        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isHidden = true
        statusSpinner.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusSpinner)

        // 三栏内容放进各自卡片
        listCard.addSubview(listScroll)
        chatCard.addSubview(chatAvatar)
        chatCard.addSubview(chatTitle)
        chatCard.addSubview(modeBtn)
        chatCard.addSubview(chatHeadSep)
        chatCard.addSubview(msgScroll)
        aiCard.addSubview(rightScroll)

        // 中栏输入区（原型 composer：composerInput 42px 圆角 13 边 #e5e8ed + send 42px 蓝底圆角 12）
        let composerBar = NSView()
        composerBar.translatesAutoresizingMaskIntoConstraints = false
        composerBar.isHidden = false
        chatCard.addSubview(composerBar)

        // composer 顶部边线（原型 border-top #eeeef1）
        let composerTopLine = hairline(true)
        composerTopLine.layer?.backgroundColor = NSColor(calibratedRed: 0xee/255, green: 0xee/255, blue: 0xf1/255, alpha: 1).cgColor
        chatCard.addSubview(composerTopLine)

        composerInput = NSTextField()
        composerInput.placeholderString = "可不填直接生成，或输入补充要求：语气客气点 / 改成明天下午…"
        composerInput.font = .systemFont(ofSize: 14)
        composerInput.textColor = UI.text
        composerInput.isBordered = false
        composerInput.drawsBackground = false
        composerInput.focusRingType = .none
        composerInput.translatesAutoresizingMaskIntoConstraints = false
        composerInput.target = self
        composerInput.action = #selector(composerSend)
        let composerWrap = NSView()
        composerWrap.wantsLayer = true
        composerWrap.layer?.backgroundColor = NSColor.white.cgColor
        composerWrap.layer?.cornerRadius = 13
        composerWrap.layer?.borderWidth = 1
        composerWrap.layer?.borderColor = NSColor(calibratedRed: 0xe5/255, green: 0xe8/255, blue: 0xed/255, alpha: 1).cgColor // #e5e8ed
        composerWrap.translatesAutoresizingMaskIntoConstraints = false
        composerWrap.addSubview(composerInput)
        composerBar.addSubview(composerWrap)

        let sendBtn = NSButton(title: "建议回复", target: self, action: #selector(composerSend))
        sendBtn.isBordered = false
        sendBtn.wantsLayer = true
        sendBtn.layer?.backgroundColor = UI.blue.cgColor
        sendBtn.layer?.cornerRadius = 12
        sendBtn.contentTintColor = .white
        sendBtn.font = .systemFont(ofSize: 13, weight: .semibold)
        sendBtn.translatesAutoresizingMaskIntoConstraints = false
        composerBar.addSubview(sendBtn)
        root.addSubview(footSep)

        // 搜索栏约束（searchWrap 42px + filterBtn 42px，gap 8，padding 16 14 10）
        NSLayoutConstraint.activate([
            searchWrap.topAnchor.constraint(equalTo: listCard.topAnchor, constant: 16),
            searchWrap.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: 14),
            searchWrap.heightAnchor.constraint(equalToConstant: 42),
            searchIcon.leadingAnchor.constraint(equalTo: searchWrap.leadingAnchor, constant: 12),
            searchIcon.centerYAnchor.constraint(equalTo: searchWrap.centerYAnchor),
            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: searchWrap.trailingAnchor, constant: -12),
            searchField.centerYAnchor.constraint(equalTo: searchWrap.centerYAnchor),

            filterBtn.topAnchor.constraint(equalTo: searchWrap.topAnchor),
            filterBtn.trailingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: -14),
            filterBtn.widthAnchor.constraint(equalToConstant: 42),
            filterBtn.heightAnchor.constraint(equalToConstant: 42),
            // searchWrap 需要显式宽度链（placeholder 不计入 NSTextField 固有宽度，否则塌缩成小方块）
            searchWrap.trailingAnchor.constraint(equalTo: filterBtn.leadingAnchor, constant: -8),

            searchCaption.topAnchor.constraint(equalTo: searchWrap.bottomAnchor, constant: 8),
            searchCaption.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: 17),
        ])

        NSLayoutConstraint.activate([
            // 标题栏：brand 24px + 标题 16px（原型 titlebar 58px 高）
            brand.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            brand.topAnchor.constraint(equalTo: root.topAnchor, constant: 17),
            brand.widthAnchor.constraint(equalToConstant: 24),
            brand.heightAnchor.constraint(equalToConstant: 24),
            brandLabel.centerXAnchor.constraint(equalTo: brand.centerXAnchor),
            brandLabel.centerYAnchor.constraint(equalTo: brand.centerYAnchor),

            title.leadingAnchor.constraint(equalTo: brand.trailingAnchor, constant: 13),
            title.centerYAnchor.constraint(equalTo: brand.centerYAnchor),

            connDot.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 14),
            connDot.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            connDot.widthAnchor.constraint(equalToConstant: 8),
            connDot.heightAnchor.constraint(equalToConstant: 8),
            connLabel.leadingAnchor.constraint(equalTo: connDot.trailingAnchor, constant: 6),
            connLabel.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            // 右上角「Dashboard / 素材库 / 配置」导航按钮（对齐三栏卡片 15px 右边距）
            configBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -15),
            configBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            materialsBtn.trailingAnchor.constraint(equalTo: configBtn.leadingAnchor, constant: -8),
            materialsBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            dashboardBtn.trailingAnchor.constraint(equalTo: materialsBtn.leadingAnchor, constant: -8),
            dashboardBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            // 三栏卡片（原型 workspace padding 15 / gap 14）：左/中栏宽度为可拖拽常量约束，右栏吃剩余宽度
            // （旧版三列 multiplier 合计 100% 再加 58px 边距间距是超约束的，靠系统静默 break 兜底）
            listCard.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 15),
            listCard.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 15),
            listWidthC,

            chatCard.topAnchor.constraint(equalTo: listCard.topAnchor),
            chatCard.leadingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: 14),
            chatWidthC,

            aiCard.topAnchor.constraint(equalTo: listCard.topAnchor),
            aiCard.leadingAnchor.constraint(equalTo: chatCard.trailingAnchor, constant: 14),
            aiCard.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -15),

            // 三张卡片底边对齐底部状态栏上沿（footSep 顶）
            listCard.bottomAnchor.constraint(equalTo: footSep.topAnchor),
            chatCard.bottomAnchor.constraint(equalTo: footSep.topAnchor),
            aiCard.bottomAnchor.constraint(equalTo: footSep.topAnchor),

            // 左栏内容：铺满卡片（列表自带 6px 内衬），顶部从 caption 下方开始
            listScroll.topAnchor.constraint(equalTo: searchCaption.bottomAnchor, constant: 8),
            listScroll.leadingAnchor.constraint(equalTo: listCard.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: listCard.trailingAnchor),
            listScroll.bottomAnchor.constraint(equalTo: listCard.bottomAnchor, constant: -6),

            // 中栏头部（头像 40 + 名称 + 建议回复发送模式标签）
            chatAvatar.topAnchor.constraint(equalTo: chatCard.topAnchor, constant: 15),
            chatAvatar.leadingAnchor.constraint(equalTo: chatCard.leadingAnchor, constant: 18),
            chatAvatar.widthAnchor.constraint(equalToConstant: 40),
            chatAvatar.heightAnchor.constraint(equalToConstant: 40),
            chatAvatarText.centerXAnchor.constraint(equalTo: chatAvatar.centerXAnchor),
            chatAvatarText.centerYAnchor.constraint(equalTo: chatAvatar.centerYAnchor),

            chatTitle.topAnchor.constraint(equalTo: chatAvatar.topAnchor, constant: 1),
            chatTitle.leadingAnchor.constraint(equalTo: chatAvatar.trailingAnchor, constant: 12),
            chatTitle.trailingAnchor.constraint(equalTo: chatCard.trailingAnchor, constant: -16),

            modeBtn.topAnchor.constraint(equalTo: chatTitle.bottomAnchor, constant: 2),
            modeBtn.leadingAnchor.constraint(equalTo: chatAvatar.trailingAnchor, constant: 12),
            modeBtn.heightAnchor.constraint(equalToConstant: 20),

            chatHeadSep.leadingAnchor.constraint(equalTo: chatCard.leadingAnchor),
            chatHeadSep.trailingAnchor.constraint(equalTo: chatCard.trailingAnchor),
            chatHeadSep.topAnchor.constraint(equalTo: chatAvatar.bottomAnchor, constant: 15),
            chatHeadSep.heightAnchor.constraint(equalToConstant: 1),

            // 中栏：标题 + 消息记录
            msgScroll.topAnchor.constraint(equalTo: chatHeadSep.bottomAnchor, constant: 6),
            msgScroll.leadingAnchor.constraint(equalTo: chatCard.leadingAnchor),
            msgScroll.trailingAnchor.constraint(equalTo: chatCard.trailingAnchor),
            msgScroll.bottomAnchor.constraint(equalTo: composerBar.topAnchor),

            // 中栏 AI 改写指令区（60px：输入框 42px + 上下各 9px）
            composerBar.topAnchor.constraint(equalTo: chatCard.bottomAnchor, constant: -60),
            composerBar.leadingAnchor.constraint(equalTo: chatCard.leadingAnchor),
            composerBar.trailingAnchor.constraint(equalTo: chatCard.trailingAnchor),
            composerBar.heightAnchor.constraint(equalToConstant: 60),
            composerTopLine.leadingAnchor.constraint(equalTo: chatCard.leadingAnchor),
            composerTopLine.trailingAnchor.constraint(equalTo: chatCard.trailingAnchor),
            composerTopLine.bottomAnchor.constraint(equalTo: composerBar.topAnchor),
            composerTopLine.heightAnchor.constraint(equalToConstant: 1),
            composerWrap.leadingAnchor.constraint(equalTo: composerBar.leadingAnchor, constant: 15),
            composerWrap.centerYAnchor.constraint(equalTo: composerBar.centerYAnchor),
            composerWrap.heightAnchor.constraint(equalToConstant: 42),
            composerInput.leadingAnchor.constraint(equalTo: composerWrap.leadingAnchor, constant: 14),
            composerInput.trailingAnchor.constraint(equalTo: composerWrap.trailingAnchor, constant: -14),
            composerInput.centerYAnchor.constraint(equalTo: composerWrap.centerYAnchor),
            sendBtn.leadingAnchor.constraint(equalTo: composerWrap.trailingAnchor, constant: 8),
            sendBtn.trailingAnchor.constraint(equalTo: composerBar.trailingAnchor, constant: -15),
            sendBtn.centerYAnchor.constraint(equalTo: composerBar.centerYAnchor),
            sendBtn.heightAnchor.constraint(equalToConstant: 42),

            // 右栏：固定头 76px（padding 17×2 + robot 42）+ 底边线，滚动区从头下方开始
            aihead.topAnchor.constraint(equalTo: aiCard.topAnchor),
            aihead.leadingAnchor.constraint(equalTo: aiCard.leadingAnchor),
            aihead.trailingAnchor.constraint(equalTo: aiCard.trailingAnchor),
            aihead.heightAnchor.constraint(equalToConstant: 76),
            aiheadSep.topAnchor.constraint(equalTo: aihead.bottomAnchor),
            aiheadSep.leadingAnchor.constraint(equalTo: aiCard.leadingAnchor),
            aiheadSep.trailingAnchor.constraint(equalTo: aiCard.trailingAnchor),
            aiheadSep.heightAnchor.constraint(equalToConstant: 1),

            // 右栏：二级 Tab 36px + 建议回复 / 日历提醒滚动区
            rightTabBar.topAnchor.constraint(equalTo: aiheadSep.bottomAnchor),
            rightTabBar.leadingAnchor.constraint(equalTo: aiCard.leadingAnchor),
            rightTabBar.trailingAnchor.constraint(equalTo: aiCard.trailingAnchor),
            rightTabBar.heightAnchor.constraint(equalToConstant: 36),

            rightScroll.topAnchor.constraint(equalTo: rightTabBar.bottomAnchor),
            rightScroll.leadingAnchor.constraint(equalTo: aiCard.leadingAnchor),
            rightScroll.trailingAnchor.constraint(equalTo: aiCard.trailingAnchor),
            rightScroll.bottomAnchor.constraint(equalTo: aiCard.bottomAnchor, constant: -6),

            footSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footSep.heightAnchor.constraint(equalToConstant: 1),
            footSep.bottomAnchor.constraint(equalTo: statusField.topAnchor, constant: -6),

            // 底部：绿点 8px + 文字（原型 foot 47px 高，padding 0 18）
            footDot.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            footDot.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            footDot.widthAnchor.constraint(equalToConstant: 8),
            footDot.heightAnchor.constraint(equalToConstant: 8),

            statusField.leadingAnchor.constraint(equalTo: footDot.trailingAnchor, constant: 8),
            statusField.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            statusSpinner.leadingAnchor.constraint(equalTo: statusField.trailingAnchor, constant: 6),
            statusSpinner.centerYAnchor.constraint(equalTo: statusField.centerYAnchor),
            statusSpinner.widthAnchor.constraint(equalToConstant: 12),
            statusSpinner.heightAnchor.constraint(equalToConstant: 12),
        ])

        // 列分隔条：div1 拖左↔中，div2 拖中↔右（右栏吃剩余）。最宽/最窄：200/380/240
        let div1 = ColumnDivider(), div2 = ColumnDivider()
        for d in [div1, div2] {
            d.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(d)
        }
        NSLayoutConstraint.activate([
            div1.leadingAnchor.constraint(equalTo: listCard.trailingAnchor),
            div1.trailingAnchor.constraint(equalTo: chatCard.leadingAnchor),
            div1.topAnchor.constraint(equalTo: listCard.topAnchor),
            div1.bottomAnchor.constraint(equalTo: listCard.bottomAnchor),
            div2.leadingAnchor.constraint(equalTo: chatCard.trailingAnchor),
            div2.trailingAnchor.constraint(equalTo: aiCard.leadingAnchor),
            div2.topAnchor.constraint(equalTo: listCard.topAnchor),
            div2.bottomAnchor.constraint(equalTo: listCard.bottomAnchor),
        ])
        // 列最小宽按助手区 960 基准校准（初始 211/442/249 均在 min 之上，拖拽不会钳制跳变）
        let listMin: CGFloat = 180, chatMin: CGFloat = 360, aiMin: CGFloat = 220
        let edgeGap: CGFloat = 58   // 15 + 14 + 14 + 15（左右边距 + 两个间隙）
        div1.onDrag = { [weak self] dx in
            guard let self = self else { return }
            var d = dx
            d = max(d, listMin - self.listWidthC.constant)
            d = min(d, self.chatWidthC.constant - chatMin)
            self.listWidthC.constant += d
            self.chatWidthC.constant -= d
        }
        div2.onDrag = { [weak self] dx in
            guard let self = self else { return }
            var d = dx
            // 总宽取侧栏实时宽（嵌入后随窗口滑动画链变化，不能用构建期常量）
            let panelW = self.rootView.bounds.width
            d = max(d, chatMin - self.chatWidthC.constant)
            d = min(d, panelW - self.listWidthC.constant - self.chatWidthC.constant - edgeGap - aiMin)
            self.chatWidthC.constant += d
        }
        migrateLegacyDataDirectory()
        loadPendingItems()
        loadSessionAnalyses()
    }

    /// 产品更名 WeChatDesk → OhMyWx：首次启动把旧应用数据目录整体迁移到新目录（仅移动不删除）
    private func migrateLegacyDataDirectory() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldDir = base.appendingPathComponent("WeChatDesk")
        let newDir = base.appendingPathComponent("OhMyWx")
        guard !FileManager.default.fileExists(atPath: newDir.path),
              FileManager.default.fileExists(atPath: oldDir.path) else { return }
        do {
            try FileManager.default.moveItem(at: oldDir, to: newDir)
            wxLog("migrated data dir WeChatDesk -> OhMyWx")
        } catch {
            wxLog("data dir migration failed: \(error.localizedDescription)")
        }
    }

    @objc func settingsTapped() { onOpenSettings?() }
    @objc func dashboardTapped() { onBackToDashboard?() }
    @objc func materialsTapped() { onOpenMaterials?() }

    @MainActor func updateSendModeBadge() {
        guard let btn = sendModeBtn else { return }
        let fg: NSColor, bg: NSColor
        switch sendMode {
        case .manual:
            fg = UI.footText
            bg = NSColor(calibratedRed: 0xf2/255, green: 0xf3/255, blue: 0xf5/255, alpha: 1)
        case .dryRun:
            fg = UI.tagText
            bg = UI.tagBg
        case .auto:
            fg = NSColor(calibratedRed: 0xc2/255, green: 0x41/255, blue: 0x0c/255, alpha: 1)
            bg = NSColor(calibratedRed: 0xff/255, green: 0xf7/255, blue: 0xed/255, alpha: 1)
        }
        btn.attributedTitle = NSAttributedString(string: "发送：\(sendMode.shortTitle) ⚙", attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: fg,
        ])
        btn.wantsLayer = true
        btn.layer?.backgroundColor = bg.cgColor
        btn.layer?.cornerRadius = 6
    }

    @objc func searchChanged() {
        guard let field = searchField else { return }
        let q = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for (_, r) in rows { r.isHidden = !q.isEmpty && !r.conv.name.lowercased().contains(q) }
    }

    /// composer 发送键：wx-cli 只有读取端点，无法真实发消息——复制内容并提示
    @MainActor @objc func composerSend() {
        let text = composerInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard suggestLoadingFor == nil else { return }
        guard let talker = selectedTalker, let c = convs[talker] else {
            setStatus("请先选择一个会话", ok: false)
            return
        }
        // 留空 = 直接生成新建议；填写要求 = 基于上一版候选按补充要求改写
        let prev = text.isEmpty ? [] : c.suggestions.compactMap { $0["reply"] }.filter { !$0.isEmpty }
        composerInput.stringValue = ""
        regenerateSuggestions(sourceText: nil, instruction: text.isEmpty ? nil : text, prevReplies: prev)
    }

    /// 嵌入模式：侧栏定宽后按原型比例（24%/44%）重设三栏初始宽（分隔条拖拽仍改这两个常量）
    @MainActor func setEmbeddedWidth(_ w: CGFloat) {
        listWidthC.constant = (w * 0.24).rounded()
        chatWidthC.constant = (w * 0.44).rounded()
    }

    /// 助手视图树（挂进工作台侧栏）
    var assistantView: NSView { rootView }

    @MainActor func start() {
        if task == nil {
            // 先载配置（maxGroups 决定左栏容量）→ 会话列表种子 → 消息预填 → SSE 实时
            task = Task {
                await loadPanelConfig(self)
                await seedSessions(self)
                await prefill(self)
                await refreshAllContactProfiles(self)
                await sseLoop(self)
            }
            bridgeTask = Task { await bridgeLoop(self) }
            configTimer?.invalidate()
            configTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                guard let self else { return }
                Task {
                    await loadPanelConfig(self)
                    await refreshSessionProfiles(self)
                }
            }
        }
    }

    @MainActor func stop() {
        task?.cancel()
        task = nil
        bridgeTask?.cancel()
        bridgeTask = nil
        configTimer?.invalidate()
        configTimer = nil
        stopSuggestLoading()
    }

    @MainActor func setConnectionState(_ s: String, ok: Bool) {
        isServiceConnected = ok
        connLabel?.stringValue = s
        connLabel?.textColor = ok ? UI.footText : UI.warn
        connDot?.layer?.backgroundColor = (ok ? UI.green : UI.warn).cgColor
        if ok && activityDepth == 0 { resetToIdle() }
        if !ok && activityDepth == 0 {
            statusField?.stringValue = "等待微信服务连接…"
            footDot?.layer?.backgroundColor = UI.warn.cgColor
        }
    }

    private func showActivity(_ text: String, dot: NSColor, working: Bool, paused: Bool = false) {
        idleResetTimer?.invalidate()
        statusField?.stringValue = text
        statusField?.textColor = paused ? UI.warn : UI.footText
        footDot?.layer?.backgroundColor = dot.cgColor
        if working {
            statusSpinner.isHidden = false
            statusSpinner.startAnimation(nil)
        } else {
            statusSpinner.stopAnimation(nil)
            statusSpinner.isHidden = true
        }
    }

    private func scheduleIdleReset(after sec: TimeInterval = 4) {
        idleResetTimer?.invalidate()
        idleResetTimer = Timer.scheduledTimer(withTimeInterval: sec, repeats: false) { [weak self] _ in
            wxOnMain {
                guard let self, self.activityDepth == 0 else { return }
                self.resetToIdle()
            }
        }
    }

    private func resetToIdle() {
        showActivity(isServiceConnected ? "空闲中" : "等待微信服务连接…",
                     dot: isServiceConnected ? UI.green : UI.warn, working: false)
    }

    /// 开始一个耗时动作（支持并发计数，全部结束后回到空闲）
    @MainActor func beginActivity(_ s: String) {
        activityDepth += 1
        showActivity(s, dot: UI.blue, working: true)
    }

    /// 更新进行中的动作文案（paused=true 表示检测到你动鼠标、已暂停等待）
    @MainActor func updateActivity(_ s: String, paused: Bool = false) {
        showActivity(s, dot: paused ? UI.warn : UI.blue, working: !paused, paused: paused)
    }

    /// 结束一个动作；若已无其他进行中的动作，展示结果 4 秒后回到「空闲中」
    @MainActor func endActivity(_ result: String? = nil, ok: Bool = true) {
        activityDepth = max(0, activityDepth - 1)
        guard activityDepth == 0 else { return }
        if let result, !result.isEmpty {
            showActivity(result, dot: ok ? UI.green : UI.warn, working: false, paused: !ok)
            scheduleIdleReset()
        } else {
            resetToIdle()
        }
    }

    /// 一次性提示（如「已复制建议」）：无进行中动作时 4 秒后回到「空闲中」
    @MainActor func setStatus(_ s: String, ok: Bool) {
        wxLog("setStatus \(s)")
        guard activityDepth == 0 else { return }
        showActivity(s, dot: ok ? UI.green : UI.warn, working: false, paused: !ok)
        scheduleIdleReset()
    }

    func makeRow(_ m: LiveMessage, showSource: Bool, avatarURL: String? = nil, convName: String = "") -> NSView {
        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4

        let isGroupChat = m.talker.contains("@chatroom")
        // 会话名（私聊备注/群名）始终用最新资料；群成员历史发言的 sender 保持原样不改
        let talker = cleanName(convName.isEmpty ? m.talkerName : convName)
        let sender = cleanName(m.sender)
        let isGroup = isGroupChat || talker.contains("群")
        let who = m.outgoing ? "我" : (isGroup ? sender : (talker.isEmpty ? sender : talker))

        if showSource {
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            let srcText = isGroup && !m.outgoing ? "\(talker) · \(who)  \(df.string(from: m.time))"
                                                 : "\(who)  \(df.string(from: m.time))"
            let src = NSTextField(labelWithString: srcText)
            src.font = .systemFont(ofSize: 10)
            src.textColor = UI.dim
            src.alignment = m.outgoing ? .right : .left   // 来源标签跟消息同侧（我发在右，对方在左）
            src.lineBreakMode = .byTruncatingTail
            src.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            col.addArrangedSubview(src)
            src.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }

        let row = HoverStack()
        row.orientation = .horizontal
        row.spacing = 7
        row.alignment = .top

        let avt = AvatarView()
        avt.configure(
            text: who,
            color: m.outgoing ? UI.miniTo : UI.miniFrom,
            imageURL: (!m.outgoing && !isGroup) ? avatarURL : nil)
        avt.translatesAutoresizingMaskIntoConstraints = false
        avt.widthAnchor.constraint(equalToConstant: 31).isActive = true
        avt.heightAnchor.constraint(equalToConstant: 31).isActive = true

        // 引用消息显示回复正文 + 引用原文；图片、文件、链接/视频号使用各自卡片；其余按原逻辑显示
        let body: String
        if let q = m.quote {
            body = q.replyText.isEmpty ? m.text : q.replyText
        } else if let f = m.file {
            body = "[文件] \(f.title)"
        } else if let share = m.share {
            body = share.analysisText
        } else {
            let label = m.type == 10000 ? "" : (TYPE_LABEL[m.type] ?? "")
            if !label.isEmpty {
                body = label
            } else if m.text.isEmpty {
                body = "[暂不支持的消息]"
            } else if m.text.contains("<sysmsg") || m.text.contains("<?xml") || m.text.contains("<msg") {
                body = "[暂不支持的消息]"
            } else {
                body = m.text
            }
        }
        let content: NSView
        if let q = m.quote {
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.spacing = 6
            let reply = NSTextField(wrappingLabelWithString: body)
            reply.font = .systemFont(ofSize: 14)
            reply.textColor = UI.text
            reply.maximumNumberOfLines = 0
            reply.preferredMaxLayoutWidth = 460
            let quoteBox = NSView()
            quoteBox.wantsLayer = true
            quoteBox.layer?.cornerRadius = 6
            quoteBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.48).cgColor
            if q.referType == 42, let card = ContactCard(xml: q.referContent) {
                // 引用的是个人名片：头像 + 昵称 + 微信号/地区，避免直接展示原始 XML
                let row = NSStackView()
                row.orientation = .horizontal
                row.spacing = 8
                row.alignment = .centerY
                let av = AvatarView()
                av.layer?.cornerRadius = 6
                av.configure(text: card.nickname, color: UI.avatarFrom, imageURL: card.avatarURL)
                av.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    av.widthAnchor.constraint(equalToConstant: 26),
                    av.heightAnchor.constraint(equalToConstant: 26),
                ])
                let col = NSStackView()
                col.orientation = .vertical
                col.spacing = 2
                col.alignment = .leading
                let whoText = (q.referSender.isEmpty ? "" : "@\(q.referSender)：") + card.nickname
                let whoLab = NSTextField(labelWithString: whoText)
                whoLab.font = .systemFont(ofSize: 12, weight: .semibold)
                whoLab.textColor = UI.footText
                whoLab.lineBreakMode = .byTruncatingTail
                let subLab = NSTextField(labelWithString: card.summary)
                subLab.font = .systemFont(ofSize: 10)
                subLab.textColor = UI.dim
                subLab.lineBreakMode = .byTruncatingTail
                col.addArrangedSubview(whoLab)
                col.addArrangedSubview(subLab)
                row.addArrangedSubview(av)
                row.addArrangedSubview(col)
                row.translatesAutoresizingMaskIntoConstraints = false
                quoteBox.addSubview(row)
                NSLayoutConstraint.activate([
                    row.topAnchor.constraint(equalTo: quoteBox.topAnchor, constant: 6),
                    row.bottomAnchor.constraint(equalTo: quoteBox.bottomAnchor, constant: -6),
                    row.leadingAnchor.constraint(equalTo: quoteBox.leadingAnchor, constant: 8),
                    row.trailingAnchor.constraint(equalTo: quoteBox.trailingAnchor, constant: -8),
                ])
            } else {
                let referLabel = q.referContent.isEmpty
                    ? (TYPE_LABEL[q.referType] ?? "[引用内容]")
                    : q.referContent
                let quote = NSTextField(wrappingLabelWithString:
                    (q.referSender.isEmpty ? "" : "@\(q.referSender)：") + referLabel)
                quote.font = .systemFont(ofSize: 12)
                quote.textColor = UI.footText
                quote.maximumNumberOfLines = 4
                quote.lineBreakMode = .byTruncatingTail
                quote.preferredMaxLayoutWidth = 440
                quote.translatesAutoresizingMaskIntoConstraints = false
                quoteBox.addSubview(quote)
                NSLayoutConstraint.activate([
                    quote.topAnchor.constraint(equalTo: quoteBox.topAnchor, constant: 6),
                    quote.bottomAnchor.constraint(equalTo: quoteBox.bottomAnchor, constant: -6),
                    quote.leadingAnchor.constraint(equalTo: quoteBox.leadingAnchor, constant: 8),
                    quote.trailingAnchor.constraint(equalTo: quoteBox.trailingAnchor, constant: -8),
                ])
            }
            stack.addArrangedSubview(reply)
            stack.addArrangedSubview(quoteBox)
            content = stack
        } else if m.type == 3, let serverId = m.serverId {
            let image = MessageImageView()
            image.load(serverId: serverId, talker: m.talker)
            content = image
        } else if let file = m.file {
            let fileView = MessageFileView()
            fileView.configure(file, serverId: m.serverId, talker: m.talker)
            content = fileView
        } else if let share = m.share {
            content = MessageShareView(share: share)
        } else {
            let bub = NSTextField(wrappingLabelWithString: body)
            bub.font = .systemFont(ofSize: 14)
            bub.textColor = m.outgoing ? UI.bubbleOutText : UI.text
            bub.maximumNumberOfLines = 0
            bub.lineBreakMode = .byWordWrapping
            bub.preferredMaxLayoutWidth = 520
            bub.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            content = bub
        }

        // 气泡容器：对方 #f2f3f5 灰无边框 / 我方 #e8f3ff 浅蓝深字
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 14
        box.layer?.maskedCorners = m.outgoing
            ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner, .layerMinXMinYCorner]
            : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner, .layerMaxXMinYCorner]
        box.layer?.backgroundColor = (m.outgoing ? UI.bubbleOut : UI.bubbleIn).cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 13),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -13),
        ])

        // 弹性占位：对方靠左、我方靠右（与消息中心一致）
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if m.outgoing {
            row.addArrangedSubview(spacer)
            row.addArrangedSubview(box)
            row.addArrangedSubview(avt)
        } else {
            row.addArrangedSubview(avt)
            row.addArrangedSubview(box)
            row.addArrangedSubview(spacer)
        }

        // 原型 .msg-actions：hover 出 ••• 触发钮（右上浮层 28×27）+ 操作菜单
        // 文本消息：✎回复 / ▦日程 / ☑待办 / ✦总结；对方图片/文件：⤢原图 / ⬇打开；链接/视频号：打开原文 + AI 分析
        let canOpenMedia = !m.outgoing && m.serverId != nil && (m.type == 3 || m.file != nil)
        if !WX_NO_OVERLAY, (m.type == 1 && !body.isEmpty) || m.share != nil || canOpenMedia {
            let trigger = HoverButton(frame: .zero)
            trigger.title = "•••"
            trigger.isBordered = false
            trigger.font = .systemFont(ofSize: 16)
            let tintBase = NSColor(srgbRed: 0x53/255, green: 0x65/255, blue: 0x79/255, alpha: 1)
            let bdBase = NSColor(srgbRed: 0xdf/255, green: 0xe7/255, blue: 0xef/255, alpha: 1)
            trigger.contentTintColor = tintBase
            trigger.wantsLayer = true
            trigger.layer?.cornerRadius = 8
            trigger.layer?.backgroundColor = NSColor.white.cgColor
            trigger.layer?.borderWidth = 1
            trigger.layer?.borderColor = bdBase.cgColor
            trigger.layer?.shadowColor = NSColor(srgbRed: 0x17/255, green: 0x2b/255, blue: 0x46/255, alpha: 1).cgColor
            trigger.layer?.shadowOpacity = 0.09
            trigger.layer?.shadowRadius = 5
            trigger.layer?.shadowOffset = CGSize(width: 0, height: -3)
            trigger.target = self
            trigger.action = #selector(msgTriggerTapped(_:))
            trigger.translatesAutoresizingMaskIntoConstraints = false
            trigger.isHidden = true
            row.addSubview(trigger)

            // 菜单容器：外层垂直 stack（操作按钮行 + 可选的 vLLM 内容分析区），白底 #e5ebf2 边、radius 11
            let menu = NSStackView()
            menu.orientation = .vertical
            menu.spacing = 0
            menu.alignment = .leading
            menu.wantsLayer = true
            menu.layer?.cornerRadius = 11
            menu.layer?.backgroundColor = NSColor.white.cgColor
            menu.layer?.borderWidth = 1
            menu.layer?.borderColor = NSColor(srgbRed: 0xe5/255, green: 0xeb/255, blue: 0xf2/255, alpha: 1).cgColor
            menu.layer?.shadowColor = NSColor(srgbRed: 0x16/255, green: 0x28/255, blue: 0x3d/255, alpha: 1).cgColor
            menu.layer?.shadowOpacity = 0.12
            menu.layer?.shadowRadius = 12
            menu.layer?.shadowOffset = CGSize(width: 0, height: -8)
            menu.translatesAutoresizingMaskIntoConstraints = false
            menu.isHidden = true

            let buttonsRow = NSStackView()
            buttonsRow.orientation = .horizontal
            buttonsRow.spacing = 3
            buttonsRow.alignment = .centerY
            buttonsRow.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
            buttonsRow.translatesAutoresizingMaskIntoConstraints = false
            let aiItems: [(String, String, String)] = [
                ("✎", "回复", "reply"), ("▦", "日程", "schedule"),
                ("☑", "待办", "todo"), ("✦", "总结", "imp"),
            ]
            let openItem: (String, String, String) = m.type == 3
                ? ("⤢", "打开", "open_media") : ("⬇", "打开", "open_media")
            let summaryItem: (String, String, String) = ("◈", "解析", "media_summary")
            let shareOpenItem: (String, String, String) = m.share?.url != nil
                ? ("⧉", "打开", "open_link") : ("⧉", "复制", "copy_share")
            let actions: [(String, String, String)]
            if canOpenMedia {
                actions = vlmEnabled ? aiItems + [summaryItem, openItem] : [openItem]
            } else if m.share != nil {
                actions = aiItems + [shareOpenItem]
            } else {
                actions = aiItems
            }
            for (icon, name, kind) in actions {
                let item = HoverBox(frame: .zero)
                item.wantsLayer = true
                item.layer?.cornerRadius = 8
                let inner = NSStackView()
                inner.orientation = .vertical
                inner.spacing = 3
                inner.alignment = .centerX
                inner.translatesAutoresizingMaskIntoConstraints = false
                let ic = NSTextField(labelWithString: icon)
                ic.font = .systemFont(ofSize: 17)
                let icBase = NSColor(srgbRed: 0x63/255, green: 0x72/255, blue: 0x87/255, alpha: 1)
                let labBase = NSColor(srgbRed: 0x82/255, green: 0x90/255, blue: 0xa1/255, alpha: 1)
                ic.textColor = icBase
                let lab = NSTextField(labelWithString: name)
                lab.font = .systemFont(ofSize: 10)
                lab.textColor = labBase
                inner.addArrangedSubview(ic)
                inner.addArrangedSubview(lab)
                item.addSubview(inner)
                NSLayoutConstraint.activate([
                    inner.centerXAnchor.constraint(equalTo: item.centerXAnchor),
                    inner.centerYAnchor.constraint(equalTo: item.centerYAnchor),
                ])
                item.onEnter = {
                    item.layer?.backgroundColor = NSColor(srgbRed: 0xed/255, green: 0xf6/255, blue: 0xff/255, alpha: 1).cgColor
                    ic.textColor = UI.blue
                    lab.textColor = UI.blue
                }
                item.onExit = {
                    item.layer?.backgroundColor = .clear
                    ic.textColor = icBase
                    lab.textColor = labBase
                }
                item.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(msgActionTapped(_:))))
                objc_setAssociatedObject(item, "kind", kind, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                objc_setAssociatedObject(item, "body", body, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                objc_setAssociatedObject(item, "menu", menu, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                objc_setAssociatedObject(item, "trigger", trigger, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                if let sid = m.serverId {
                    objc_setAssociatedObject(item, "serverId", NSNumber(value: sid), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                }
                objc_setAssociatedObject(item, "talker", m.talker, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                objc_setAssociatedObject(item, "isImage", NSNumber(value: m.type == 3), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                if let file = m.file {
                    objc_setAssociatedObject(item, "fileTitle", file.title, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                }
                if let urlStr = m.share?.url?.absoluteString {
                    objc_setAssociatedObject(item, "shareUrl", urlStr, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                }
                buttonsRow.addArrangedSubview(item)
                item.widthAnchor.constraint(equalToConstant: 48).isActive = true
                item.heightAnchor.constraint(equalToConstant: 43).isActive = true
            }
            menu.addArrangedSubview(buttonsRow)
            buttonsRow.widthAnchor.constraint(equalTo: menu.widthAnchor).isActive = true
            // 菜单不在 makeRow 时挂载：点击 ••• 时挂到中栏公共容器 chatCard，避免溢出 col.bounds 导致点击穿透
            let edge = m.outgoing ? avt.trailingAnchor : box.trailingAnchor
            NSLayoutConstraint.activate([
                trigger.topAnchor.constraint(equalTo: row.topAnchor, constant: -11),
                trigger.trailingAnchor.constraint(equalTo: edge, constant: 13),
                trigger.widthAnchor.constraint(equalToConstant: 28),
                trigger.heightAnchor.constraint(equalToConstant: 27),
            ])
            objc_setAssociatedObject(trigger, "menu", menu, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

            // hover 显隐：0.3s 宽限期——移出后延迟隐藏，期间进入触发钮/菜单则取消，
            // 避免「移出即隐藏」导致 ••• 点不到（触发钮上缘超出 row 11px，事件序列不可靠）
            var hideTask: Int?
            trigger.onEnter = { [weak trigger] in
                wxCancel(hideTask)
                trigger?.isHidden = false
                trigger?.layer?.borderColor = NSColor(srgbRed: 0x9b/255, green: 0xca/255, blue: 0xff/255, alpha: 1).cgColor
                trigger?.layer?.backgroundColor = NSColor(srgbRed: 0xf1/255, green: 0xf8/255, blue: 0xff/255, alpha: 1).cgColor
                trigger?.contentTintColor = UI.blue
            }
            trigger.onExit = { [weak trigger, weak menu] in
                guard let trigger, let menu else { return }
                wxCancel(hideTask)
                hideTask = wxOnMainAfter(0.3) {
                    guard menu.isHidden else { return }   // 菜单展开中保持显示与高亮
                    trigger.layer?.borderColor = NSColor(srgbRed: 0xdf/255, green: 0xe7/255, blue: 0xef/255, alpha: 1).cgColor
                    trigger.layer?.backgroundColor = NSColor.white.cgColor
                    trigger.contentTintColor = NSColor(srgbRed: 0x53/255, green: 0x65/255, blue: 0x79/255, alpha: 1)
                    trigger.isHidden = true
                }
            }
            row.onEnter = { [weak trigger] in
                wxCancel(hideTask)
                trigger?.isHidden = false
            }
            row.onExit = { [weak trigger, weak menu] in
                guard let trigger, let menu else { return }
                wxCancel(hideTask)
                hideTask = wxOnMainAfter(0.3) {
                    guard menu.isHidden else { return }
                    trigger.isHidden = true
                }
            }
        }

        col.addArrangedSubview(row)
        // 原型 .messages 右 padding 46px：行宽留 -30，•••（右溢 13 + 阴影）不被 scroll clip view 裁切
        row.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -30).isActive = true

        if let sid = m.serverId, let act = msgActionLoading, act.serverId == sid {
            let labelText: String
            switch act.kind {
            case "reply":    labelText = "正在生成建议回复…"
            case "schedule": labelText = "正在解析日程提醒…"
            case "todo":     labelText = "正在提取待办事项…"
            default:         labelText = "正在总结重要内容…"
            }
            let bar = NSStackView()
            bar.orientation = .horizontal
            bar.spacing = 7
            bar.alignment = .centerY
            bar.wantsLayer = true
            bar.layer?.backgroundColor = UI.pale.cgColor
            bar.layer?.cornerRadius = 8
            bar.edgeInsets = NSEdgeInsets(top: 5, left: 9, bottom: 5, right: 11)
            let sp = NSProgressIndicator()
            sp.style = .spinning
            sp.controlSize = .small
            sp.startAnimation(nil)
            let lb = NSTextField(labelWithString: labelText)
            lb.font = .systemFont(ofSize: 11)
            lb.textColor = UI.blue
            bar.addArrangedSubview(sp)
            bar.addArrangedSubview(lb)
            col.addArrangedSubview(bar)
            bar.leadingAnchor.constraint(equalTo: box.leadingAnchor).isActive = true
        }
        return col
    }

    @MainActor func append(_ m: LiveMessage) {
        // 左栏只显示好友和群：公众号/文件传输助手/占位项的消息不进列表（也不建会话行）
        guard isFriendOrGroup(m.talker) else { return }
        let c = convFor(m)
        c.msgs.append(m)
        if c.msgs.count > 50 { c.msgs.removeFirst(c.msgs.count - 50) }
        c.lastTime = m.time
        // 未读：非自己发的、非历史预填、且不是当前选中的会话
        if !m.outgoing && !prefilling && m.talker != selectedTalker { c.unread += 1 }
        if rows[m.talker] == nil { attachRow(c) }
        rows[m.talker]?.refresh()
        resort()
        if m.talker == selectedTalker {
            if c.msgs.count == 1 {
                renderMiddle(c)   // 首条消息到达：整体重渲染，清掉种子会话的空态提示
            } else {
                let key = "\(cleanName(m.sender))|\(m.outgoing)"
                let showSource = key != c.lastKey
                c.lastKey = key
                appendBubble(makeRow(m, showSource: showSource, avatarURL: c.avatarURL, convName: c.name))
            }
        } else if !prefilling && selectedTalker == nil {
            select(m.talker)   // 还没有选中会话时，自动选中最新来的
        }
    }

    @MainActor func convFor(_ m: LiveMessage) -> ConvState {
        if let c = convs[m.talker] {
            updateConversationMeta(c, name: m.talkerName)
            return c
        }
        let c = ConvState(talker: m.talker,
                          name: m.talkerName.isEmpty ? m.talker : m.talkerName,
                          lastTime: m.time)
        convs[m.talker] = c
        return c
    }

    @MainActor func attachRow(_ c: ConvState) {
        let r = ConvRow(conv: c)
        r.onSelect = { [weak self] t in
            // 泵派发：死态下 dispatch main / Task@MainActor 不排空、CFRunLoop timer 排空；
            // 闭包 @MainActor 类型直接调 select，不再包 assumeIsolated
            wxOnMain { self?.select(t) }
        }
        rows[c.talker] = r
        listStack.addArrangedSubview(r)
        r.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -12).isActive = true
        if let contactLabels {
            c.labels = contactLabels[c.talker] ?? []
            r.refresh()
        } else if !c.talker.contains("@chatroom") {
            loadContactLabels()
        }
    }

    private func loadContactLabels() {
        guard !loadingContactLabels else { return }
        loadingContactLabels = true
        Task { [weak self] in
            let map = await fetchContactLabelsMap()
            wxOnMain {
                guard let self, let map else { return }
                self.contactLabels = map
                self.loadingContactLabels = false
                for (talker, c) in self.convs where !talker.contains("@chatroom") {
                    c.labels = map[talker] ?? []
                    self.rows[talker]?.refresh()
                }
            }
        }
    }

    /// 左栏按最新消息时间倒序重排（新消息 → 置顶）。
    /// 分页加载后不再丢弃会话（保留全部已加载的）。scrollToTop：新消息到达传 true
    /// （把置顶的新会话露出来），分页加载传 false（保持用户当前浏览位置不被打断）。
    @MainActor func resort(scrollToTop: Bool = true) {
        wxLog("ms@resort")
        DispatchQueue.main.async { wxLog("dmq@resort") }
        let sorted = convs.values.sorted { $0.lastTime > $1.lastTime }
        let current = listStack.arrangedSubviews.compactMap { ($0 as? ConvRow)?.conv.talker }
        if current != sorted.map({ $0.talker }) {
            // 顺序变化：全部摘下重排（摘除时旧宽度约束随视图离树自动失效，重挂时补新的）
            for v in listStack.arrangedSubviews {
                listStack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            for c in sorted {
                guard let r = rows[c.talker] else { continue }
                listStack.addArrangedSubview(r)
                r.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -12).isActive = true
            }
        }
        listStack.layoutSubtreeIfNeeded()
        if scrollToTop { listScroll.contentView.scroll(to: .zero) }   // 最新在最上
        // 预填期间不自动选中：种子会话的 lastTime 比第一条预填消息新，
        // 此时选中会停在一个还没加载消息的会话上（中栏空白）。交给 prefill 收尾时选。
        if !prefilling, selectedTalker == nil, let top = sorted.first { select(top.talker) }
    }

    // ---------- 选中会话：中栏渲染消息、右栏渲染建议/提醒 ----------
    @MainActor func select(_ talker: String) {
        guard let c = convs[talker] else { wxLog("select guard-miss \(talker)"); return }
        wxLog("select \(talker)")
        selectedTalker = talker
        hydrateSessionIfNeeded(c)
        updateSendModeBadge()
        c.unread = 0
        for (t, r) in rows { r.selected = (t == talker); r.refresh() }
        updateChatHeader(c)
        renderMiddle(c)
        renderRight(c)
        // 首次选中按需拉历史（含应用关闭期间的消息；wx-cli /messages 直读微信本地库）。
        // historyLoaded 防重复：拉过一次后，SSE 新消息走 append，不再重拉。
        if !c.historyLoaded && !c.historyLoading {
            c.historyLoading = true
            Task { await loadHistory(c) }
        }
    }

    /// 按需加载会话历史：取最近 50 条（desc 最新在前 → 反转为时间正序，
    /// 与中栏自上而下的阅读顺序一致）。加载期间 SSE 新到的消息按
    /// (时间,发送人,内容) 去重合并，不会丢也不会重。
    func loadHistory(_ c: ConvState) async {
        do {
            let enc = c.talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? c.talker
            let (data, resp) = try await URLSession.shared.data(
                from: URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=50&order=desc")!)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]] else {
                throw NSError(domain: "wxfloat", code: 2)
            }
            // 记录分页游标：historyOffset = 本次拉到的条数（向上翻页的 offset），
            // historyHasMore = 是否还有更早消息（滚到顶时触发 loadOlderMessages）
            let fetched = items.count
            let hasMore = ((json["paging"] as? [String: Any])?["has_more"] as? Bool) ?? false
            var batch: [LiveMessage] = []
            for m in items.reversed() {
                if let lm = liveMessageFrom(m, talker: (m["talker"] as? String) ?? c.talker,
                                            tname: c.name) { batch.append(lm) }
            }
            await wxMainAwait {
                c.historyLoading = false
                c.historyLoaded = true   // 成功即标记（含空会话），避免下次选中重复拉；失败不标记，下次选中可重试
                c.historyOffset = fetched
                c.historyHasMore = hasMore
                if c.msgs.isEmpty {
                    c.msgs = batch
                } else {
                    // 加载期间 SSE 已到新消息：同 key 用 /messages 的完整记录替换 /timeline 的摘要记录，
                    // 否则引用等结构化 content 会被预填的泛标签版本永久挡住。
                    for lm in batch {
                        if let idx = c.msgs.firstIndex(where: { msgKey($0) == msgKey(lm) }) {
                            c.msgs[idx] = lm
                        } else {
                            c.msgs.append(lm)
                        }
                    }
                    c.msgs.sort { $0.time < $1.time }
                }
                self.rows[c.talker]?.refresh()   // 预览从 seedPreview 切到真实最后一条
                if self.selectedTalker == c.talker { self.renderMiddle(c) }
            }
        } catch {
            await wxMainAwait {
                c.historyLoading = false
                if self.selectedTalker == c.talker { self.renderMiddle(c) }   // 回到空态提示
            }
        }
    }

    @MainActor func renderMiddle(_ c: ConvState, scrollToBottom: Bool = true) {
        closeOpenMsgMenu()
        msgStack.arrangedSubviews.forEach {
            msgStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        // 种子会话（来自 /api/v1/sessions，应用关闭期间没有消息体）：
        // 选中时按需拉历史（loadHistory），拉取中显示加载态；拉完仍为空（无消息/失败）才显示空态
        if c.msgs.isEmpty {
            let text = c.historyLoading ? "加载历史消息…" : "暂无消息记录"
            let hint = NSTextField(wrappingLabelWithString: text)
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = NSColor(calibratedRed: 0x9a/255, green: 0xa0/255, blue: 0xa9/255, alpha: 1)
            hint.alignment = .center
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(hint)
            NSLayoutConstraint.activate([
                hint.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                hint.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 40),
                hint.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                hint.leadingAnchor.constraint(greaterThanOrEqualTo: wrap.leadingAnchor, constant: 20),
                hint.trailingAnchor.constraint(lessThanOrEqualTo: wrap.trailingAnchor, constant: -20),
            ])
            msgStack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true
            return
        }
        var lastKey = ""
        var lastDay = ""
        let df = DateFormatter()
        df.dateFormat = "M月d日"
        let cal = Calendar.current
        for m in c.msgs {
            // 原型 date 分隔：跨天时插入居中胶囊（今天/昨天/M月d日）
            let dayKey = cal.startOfDay(for: m.time)
            let dayLabel: String
            if cal.isDateInToday(m.time) { dayLabel = "今天" }
            else if cal.isDateInYesterday(m.time) { dayLabel = "昨天" }
            else { dayLabel = df.string(from: m.time) }
            if dayLabel != lastDay {
                lastDay = dayLabel
                let cap = NSStackView()
                cap.orientation = .horizontal
                cap.translatesAutoresizingMaskIntoConstraints = false
                cap.wantsLayer = true
                cap.layer?.backgroundColor = NSColor(calibratedRed: 0xf5/255, green: 0xf7/255, blue: 0xfa/255, alpha: 1).cgColor // #f5f7fa
                cap.layer?.cornerRadius = 10
                cap.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
                let t = NSTextField(labelWithString: dayLabel)
                t.font = .systemFont(ofSize: 11)
                t.textColor = NSColor(calibratedRed: 0xa0/255, green: 0xa6/255, blue: 0xaf/255, alpha: 1) // #a0a6af
                cap.addArrangedSubview(t)
                let wrap = NSView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(cap)
                NSLayoutConstraint.activate([
                    cap.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                    cap.topAnchor.constraint(equalTo: wrap.topAnchor),
                    cap.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                ])
                msgStack.addArrangedSubview(wrap)
                wrap.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true
            }
            let key = "\(cleanName(m.sender))|\(m.outgoing)"
            let showSource = key != lastKey
            lastKey = key
            let v = makeRow(m, showSource: showSource, avatarURL: c.avatarURL, convName: c.name)
            msgStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: msgStack.widthAnchor, constant: -16).isActive = true
        }
        c.lastKey = lastKey   // 后续实时追加沿用来源标签去重
        if scrollToBottom {
            scrollMsgToBottom()
            // 等当轮 AutoLayout / ClipView 布局周期结束后再贴底一次，避免首次渲染停在中间
            DispatchQueue.main.async { [weak self] in self?.scrollMsgToBottom() }
        }
    }

    @MainActor func appendBubble(_ v: NSView) {
        msgStack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: msgStack.widthAnchor, constant: -16).isActive = true  // 行撑满，左右分边才有参照
        scrollMsgToBottom()
    }

    @MainActor func scrollMsgToBottom() {
        chatCard.layoutSubtreeIfNeeded()
        msgStack.layoutSubtreeIfNeeded()
        let clipH = msgScroll.contentView.bounds.height
        let docH = msgStack.bounds.height
        let y = max(0, docH - clipH)
        msgScroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        msgScroll.reflectScrolledClipView(msgScroll.contentView)
    }

    // ---------- 滚动分页：左栏到底加载更早会话、中栏到顶加载更早消息 ----------

    /// 左栏滚动（didLiveScroll 通知，主线程）：内容超出可视区且滚到接近底部 → 加载更多会话。
    @MainActor func handleListScroll() {
        let clipH = listScroll.contentView.bounds.height
        let offsetY = listScroll.contentView.bounds.origin.y
        let docH = listStack.bounds.height
        if docH > clipH + 40, offsetY >= docH - clipH - 120 {
            loadMoreSessions()
        }
    }

    /// 中栏滚动（didLiveScroll 通知，主线程）：接近顶部 → 向上加载更早消息
    /// （仅当前选中会话、还有更早、且没在加载时）。loadingOlder 先占位防重复 Task。
    @MainActor func handleMsgScroll() {
        guard let talker = selectedTalker, let c = convs[talker],
              c.historyHasMore, !c.loadingOlder else { return }
        let offsetY = msgScroll.contentView.bounds.origin.y
        guard offsetY <= 120 else { return }
        c.loadingOlder = true
        Task { await loadOlderMessages(c) }
    }

    /// 左栏向下滚动加载更多会话：pool 有现成的就直接显示，没有再按 poolRawOffset 抓下一页。
    /// 新会话按时间倒序落在列表底部；resort(scrollToTop:false) 保持浏览位置不被打断。
    @MainActor func loadMoreSessions() {
        guard !loadingSessions else { return }
        if !sessionPool.isEmpty {
            let savedY = listScroll.contentView.bounds.origin.y
            drainSessionPool(limit: maxGroups)
            resort(scrollToTop: false)
            restoreListScroll(to: savedY)
            return
        }
        guard sessionsHasMore else { return }
        loadingSessions = true
        let offset = poolRawOffset
        Task {
            do {
                let (data, resp) = try await URLSession.shared.data(
                    from: URL(string: CLI_BASE + "/api/v1/sessions?limit=100&offset=\(offset)")!)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let items = json["items"] as? [[String: Any]] else {
                    throw NSError(domain: "wxfloat", code: 3)
                }
                let returned = items.count
                let hasMore = ((json["paging"] as? [String: Any])?["has_more"] as? Bool) ?? false
                let verified = await filterSessionsWithBody(items)
                await wxMainAwait {
                    self.poolRawOffset += returned
                    self.sessionsHasMore = hasMore
                    self.loadingSessions = false
                    let savedY = self.listScroll.contentView.bounds.origin.y
                    self.ingestSessions(verified, target: self.convs.count + self.maxGroups)
                    self.resort(scrollToTop: false)
                    self.restoreListScroll(to: savedY)
                }
            } catch {
                await wxMainAwait { self.loadingSessions = false }
            }
        }
    }

    /// 恢复左栏滚动位置（向下加载新会话后用）。新会话追加在列表底部、其上方的内容不变，
    /// 所以原 offsetY 仍指向同一条会话；即使 resort 触发重建也不会把用户的浏览位置跳走。
    /// 程序化 scroll 不触发 didLiveScroll 通知，不会自激重复加载。
    @MainActor func restoreListScroll(to y: CGFloat) {
        listScroll.layoutSubtreeIfNeeded()
        let clipH = listScroll.contentView.bounds.height
        let docH = listStack.bounds.height
        let target = max(0, min(y, docH - clipH))
        listScroll.contentView.scroll(to: NSPoint(x: 0, y: target))
    }

    /// 把一页会话 dict 落进左栏：建会话行直到 convs.count 达到 target，多出的进 sessionPool 待滚动显示。
    @MainActor func ingestSessions(_ items: [[String: Any]], target: Int) {
        for it in items {
            guard let c = convFromSession(it) else { continue }
            if let existing = convs[c.talker] {
                updateConversationMeta(existing, name: c.name, avatarURL: c.avatarURL, updateAvatar: true)
                if existing.msgs.isEmpty, !c.seedPreview.isEmpty, existing.seedPreview != c.seedPreview {
                    existing.seedPreview = c.seedPreview
                    rows[c.talker]?.refresh()
                }
                continue
            }
            // 已在待加载池里的会话也同步最新名称/头像，避免滚动加载时拿到旧资料
            if let idx = sessionPool.firstIndex(where: { ($0["username"] as? String) == c.talker }) {
                sessionPool[idx] = it
                continue
            }
            if convs.count < target {
                convs[c.talker] = c
                attachRow(c)
            } else {
                sessionPool.append(it)
            }
        }
    }

    /// 仅刷新已加载/待加载会话的昵称、备注、头像，不插入新会话（配合 60s 轮询）。
    @MainActor func refreshKnownProfiles(_ items: [[String: Any]]) {
        for it in items {
            guard let c = convFromSession(it) else { continue }
            if let existing = convs[c.talker] {
                updateConversationMeta(existing, name: c.name, avatarURL: c.avatarURL, updateAvatar: true)
            } else if let idx = sessionPool.firstIndex(where: { ($0["username"] as? String) == c.talker }) {
                sessionPool[idx] = it
            }
        }
    }

    /// 从 sessionPool 取最多 limit 个建会话行（向下滚动、pool 有现成数据时用，不发请求）。
    @MainActor func drainSessionPool(limit: Int) {
        var added = 0
        while !sessionPool.isEmpty, added < limit {
            let it = sessionPool.removeFirst()
            guard let talker = it["username"] as? String, convs[talker] == nil,
                  let c = convFromSession(it) else { continue }
            convs[talker] = c
            attachRow(c)
            added += 1
        }
    }

    /// 中栏向上滚动加载更早消息。调用方（handleMsgScroll）已置 loadingOlder=true 并判过
    /// historyHasMore；这里取数、prepend 到头部、用「内容高度增量」补偿滚动位置，完成后复位标志。
    func loadOlderMessages(_ c: ConvState) async {
        do {
            let enc = c.talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? c.talker
            let (data, resp) = try await URLSession.shared.data(
                from: URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=50&offset=\(c.historyOffset)&order=desc")!)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]] else {
                throw NSError(domain: "wxfloat", code: 4)
            }
            let fetched = items.count
            let hasMore = ((json["paging"] as? [String: Any])?["has_more"] as? Bool) ?? false
            // desc（本批最新在前）→ 反转为时间正序（本批最旧在前），整体排在已有消息之前
            var older: [LiveMessage] = []
            for m in items.reversed() {
                if let lm = liveMessageFrom(m, talker: (m["talker"] as? String) ?? c.talker,
                                            tname: c.name) { older.append(lm) }
            }
            await wxMainAwait {
                c.loadingOlder = false
                c.historyOffset += fetched
                c.historyHasMore = hasMore
                // 数据始终 prepend（即使当前没选中），切回来时不丢；只在选中时重渲染+保位
                var seen = Set(c.msgs.map { msgKey($0) })
                var prepend: [LiveMessage] = []
                for lm in older where !seen.contains(msgKey(lm)) {
                    prepend.append(lm); seen.insert(msgKey(lm))
                }
                if !prepend.isEmpty { c.msgs = prepend + c.msgs }
                guard self.selectedTalker == c.talker else { return }
                let oldDocH = self.msgStack.bounds.height
                let oldOffsetY = self.msgScroll.contentView.bounds.origin.y
                self.renderMiddle(c, scrollToBottom: false)
                self.msgStack.layoutSubtreeIfNeeded()
                let deltaH = self.msgStack.bounds.height - oldDocH
                let clipH = self.msgScroll.contentView.bounds.height
                let newDocH = self.msgStack.bounds.height
                let target = max(0, min(oldOffsetY + deltaH, newDocH - clipH))
                self.msgScroll.contentView.scroll(to: NSPoint(x: 0, y: target))
            }
        } catch {
            await wxMainAwait { c.loadingOlder = false }
        }
    }

    @MainActor func updateChatHeader(_ c: ConvState) {
        chatTitle.stringValue = cleanName(c.name)
        let isGroup = c.talker.contains("@chatroom") || cleanName(c.name).contains("群")
        let initial = cleanName(c.name).prefix(1).description
        chatAvatar.configure(text: initial.isEmpty ? "?" : initial,
                             color: isGroup ? UI.avatarGreenFrom : UI.avatarFrom,
                             imageURL: isGroup ? nil : c.avatarURL)
    }

    /// 用 /api/v1/sessions 或 SSE 的最新资料更新已存在的会话（昵称、备注、头像变更后无需重启 App）。
    @MainActor func updateConversationMeta(_ c: ConvState, name: String?, avatarURL: String? = nil, updateAvatar: Bool = false) {
        var changed = false
        if let name, !name.isEmpty, name != c.talker, cleanName(name) != cleanName(c.name) {
            c.name = name
            changed = true
        }
        if updateAvatar {
            let next = (avatarURL?.isEmpty == true) ? nil : avatarURL
            if next != c.avatarURL {
                c.avatarURL = next
                changed = true
            }
        }
        guard changed else { return }
        rows[c.talker]?.refresh()
        if selectedTalker == c.talker {
            updateChatHeader(c)
            // 不改动历史消息数据，仅按最新会话名重绘当前聊天页（群成员历史发言保持原样）
            renderMiddle(c, scrollToBottom: false)
        }
        var pendingChanged = false
        for idx in pendingItems.indices where pendingItems[idx].talker == c.talker {
            let newName = cleanName(c.name)
            if pendingItems[idx].talkerName != newName {
                pendingItems[idx].talkerName = newName
                pendingChanged = true
            }
        }
        if pendingChanged {
            savePendingItems()
            if rightTab == .pending { renderPendingRight() }
        }
    }

    // ---------- 右栏：建议回复 + 日历提醒 ----------
    @MainActor func renderRight(_ c: ConvState) {
        rightStack.arrangedSubviews.forEach {
            rightStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        riskBanner = nil
        riskCountdownLabel = nil
        installRiskBanner()
        updateRightTabUI()
        if rightTab == .pending {
            aiCards.removeAll()
            renderPendingRight()
            return
        }
        hydrateSessionIfNeeded(c)
        func addFull(_ v: NSView) {
            rightStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: rightStack.widthAnchor, constant: -28).isActive = true   // edgeInsets 14×2
        }
        func dim(_ s: String) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = .systemFont(ofSize: 12)
            l.textColor = UI.dim
            l.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            return l
        }
        func styleCard(_ card: NSStackView) {
            card.wantsLayer = true
            card.layer?.backgroundColor = UI.card.cgColor
            card.layer?.cornerRadius = 15   // 原型 aicard 圆角 15px
            card.layer?.borderWidth = 1
            card.layer?.borderColor = UI.aicardBorder.cgColor
            // 原型 .aicard 无阴影（阴影只属于外层 .panel），嵌套白卡再投影会显脏
            card.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)   // 原型 aicard padding 14px
        }
        // 原型 cardtitle：cardicon 26px 圆角 8 pale 底 + 15px bold 文字
        func cardIcon(_ sym: String, bg: NSColor = UI.pale, fg: NSColor = UI.blue) -> NSView {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.cornerRadius = 8
            v.layer?.backgroundColor = bg.cgColor
            v.translatesAutoresizingMaskIntoConstraints = false
            let t = NSTextField(labelWithString: sym)
            t.font = .systemFont(ofSize: 14, weight: .semibold)
            t.textColor = fg
            t.alignment = .center
            t.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(t)
            NSLayoutConstraint.activate([
                v.widthAnchor.constraint(equalToConstant: 26),
                v.heightAnchor.constraint(equalToConstant: 26),
                t.centerXAnchor.constraint(equalTo: v.centerXAnchor),
                t.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ])
            return v
        }
        // 原型 cardtitle 行：icon + 标题（+ 可选右侧元素）
        func cardTitleRow(_ icon: String, _ title: String, bg: NSColor = UI.pale, fg: NSColor = UI.blue) -> NSStackView {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 9
            row.alignment = .centerY
            row.addArrangedSubview(cardIcon(icon, bg: bg, fg: fg))
            let t = NSTextField(labelWithString: title)
            t.font = .systemFont(ofSize: 15, weight: .bold)   // 原型 cardtitle 15px/700
            t.textColor = UI.text
            row.addArrangedSubview(t)
            return row
        }

        // ① AI 智能助手头已移到 init 做右栏固定头（aihead），此处不再重建

        // 原型 linkbtn：右侧 12px 蓝字小按钮
        func linkBtn(_ title: String, _ act: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: act)
            b.isBordered = false
            b.contentTintColor = UI.blue
            b.font = .systemFont(ofSize: 12)
            return b
        }
        func pushRight(_ row: NSStackView, _ b: NSButton) {
            let sp = NSView()
            sp.setContentHuggingPriority(.init(1), for: .horizontal)
            row.addArrangedSubview(sp)
            row.addArrangedSubview(b)
        }
        // 原型 ai-action 快捷入口格：symbol 31px 圆角 10 + 标题 12px + 副标题 10px，min-height 65
        func aiAction(_ sym: String, symBg: NSColor, symFg: NSColor,
                      _ title: String, _ sub: String, _ act: Selector) -> NSView {
            let cell = NSStackView()
            cell.orientation = .horizontal
            cell.spacing = 10
            cell.alignment = .centerY
            cell.wantsLayer = true
            cell.layer?.backgroundColor = NSColor(calibratedRed: 0xf8/255, green: 0xfb/255, blue: 0xff/255, alpha: 1).cgColor  // #f8fbff
            cell.layer?.cornerRadius = 13
            cell.layer?.borderWidth = 1
            cell.layer?.borderColor = NSColor(calibratedRed: 0xe6/255, green: 0xee/255, blue: 0xf8/255, alpha: 1).cgColor  // #e6eef8
            cell.edgeInsets = NSEdgeInsets(top: 11, left: 10, bottom: 11, right: 10)
            cell.heightAnchor.constraint(greaterThanOrEqualToConstant: 65).isActive = true   // 原型 ai-action min-height 65px
            let symView = NSView()
            symView.wantsLayer = true
            symView.layer?.cornerRadius = 10
            symView.layer?.backgroundColor = symBg.cgColor
            symView.translatesAutoresizingMaskIntoConstraints = false
            let symT = NSTextField(labelWithString: sym)
            symT.font = .systemFont(ofSize: 19)
            symT.textColor = symFg
            symT.alignment = .center
            symT.translatesAutoresizingMaskIntoConstraints = false
            symView.addSubview(symT)
            NSLayoutConstraint.activate([
                symView.widthAnchor.constraint(equalToConstant: 31),
                symView.heightAnchor.constraint(equalToConstant: 31),
                symT.centerXAnchor.constraint(equalTo: symView.centerXAnchor),
                symT.centerYAnchor.constraint(equalTo: symView.centerYAnchor),
            ])
            cell.addArrangedSubview(symView)
            let txt = NSStackView()
            txt.orientation = .vertical
            txt.alignment = .leading
            txt.spacing = 4
            let b = NSTextField(labelWithString: title)
            b.font = .systemFont(ofSize: 12, weight: .semibold)
            b.textColor = NSColor(calibratedRed: 0x27/255, green: 0x36/255, blue: 0x4a/255, alpha: 1)  // #27364a
            let s = NSTextField(labelWithString: sub)
            s.font = .systemFont(ofSize: 10)
            s.textColor = NSColor(calibratedRed: 0x8b/255, green: 0x96/255, blue: 0xa5/255, alpha: 1)  // #8b96a5
            s.lineBreakMode = .byTruncatingTail
            s.maximumNumberOfLines = 1
            txt.addArrangedSubview(b)
            txt.addArrangedSubview(s)
            cell.addArrangedSubview(txt)
            cell.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: act))
            return cell
        }
        let symReplyBg = NSColor(calibratedRed: 0xe5/255, green: 0xf2/255, blue: 0xff/255, alpha: 1)  // #e5f2ff
        let symCalBg = NSColor(calibratedRed: 0xed/255, green: 0xf4/255, blue: 0xff/255, alpha: 1)   // #edf4ff
        let symTodoBg = NSColor(calibratedRed: 0xea/255, green: 0xf8/255, blue: 0xf0/255, alpha: 1)  // #eaf8f0
        let symTodoFg = NSColor(calibratedRed: 0x1c/255, green: 0x9b/255, blue: 0x59/255, alpha: 1)  // #1c9b59
        let symImpBg = NSColor(calibratedRed: 0xff/255, green: 0xf5/255, blue: 0xdf/255, alpha: 1)   // #fff5df
        let symImpFg = NSColor(calibratedRed: 0xb8/255, green: 0x79/255, blue: 0x08/255, alpha: 1)   // #b87908
        let symFgBlue = NSColor(calibratedRed: 0x08/255, green: 0x7f/255, blue: 0xf0/255, alpha: 1)  // #087ff0
        // 原型 ai-actions：2×2 网格，夹在固定头和内容区之间
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.spacing = 10
        let gRow1 = NSStackView()
        gRow1.orientation = .horizontal
        gRow1.spacing = 10
        gRow1.alignment = .centerY   // NSAlignment 无 .fill；两格同 min-height 65 自然等高
        let a1 = aiAction("↻", symBg: symReplyBg, symFg: symFgBlue, "回复生成", "换一批智能回复", #selector(regenSuggestions))
        let a2 = aiAction("▦", symBg: symCalBg, symFg: symFgBlue, "日程识别", "提取时间并创建提醒", #selector(scheduleTapped))
        gRow1.addArrangedSubview(a1)
        gRow1.addArrangedSubview(a2)
        let gRow2 = NSStackView()
        gRow2.orientation = .horizontal
        gRow2.spacing = 10
        gRow2.alignment = .centerY
        let a3 = aiAction("☑", symBg: symTodoBg, symFg: symTodoFg, "待办提取", "识别任务与行动项", #selector(extractTodosTapped))
        let a4 = aiAction("✦", symBg: symImpBg, symFg: symImpFg, "重要消息", "摘要重点与风险信息", #selector(summarizeTapped))
        gRow2.addArrangedSubview(a3)
        gRow2.addArrangedSubview(a4)
        grid.addArrangedSubview(gRow1)
        grid.addArrangedSubview(gRow2)
        // 宽度约束延迟到层级连通后激活（无共同祖先会抛 NSException 被吞，踩过）
        var gridCons: [NSLayoutConstraint] = [
            gRow1.widthAnchor.constraint(equalTo: grid.widthAnchor),
            gRow2.widthAnchor.constraint(equalTo: grid.widthAnchor),
            a1.widthAnchor.constraint(equalTo: gRow1.widthAnchor, multiplier: 0.5, constant: -5),
            a2.widthAnchor.constraint(equalTo: gRow1.widthAnchor, multiplier: 0.5, constant: -5),
            a3.widthAnchor.constraint(equalTo: gRow2.widthAnchor, multiplier: 0.5, constant: -5),
            a4.widthAnchor.constraint(equalTo: gRow2.widthAnchor, multiplier: 0.5, constant: -5),
        ]
        addFull(grid)
        gridCons.forEach { $0.isActive = true }

        // ② 建议回复卡
        let sugCard = NSStackView()
        sugCard.orientation = .vertical
        sugCard.spacing = 13
        styleCard(sugCard)
        let sugTitleRow = cardTitleRow("▣", "建议回复")
        // 原型 linkbtn：换一批 ↻（右侧，12px 蓝字）
        let regenBtn = NSButton(title: "换一批 ↻", target: self, action: #selector(regenSuggestions))
        regenBtn.isBordered = false
        regenBtn.contentTintColor = UI.blue
        regenBtn.font = .systemFont(ofSize: 12)
        let regenSpacer = NSView()
        regenSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        sugTitleRow.addArrangedSubview(regenSpacer)
        sugTitleRow.addArrangedSubview(regenBtn)
        sugCard.addArrangedSubview(sugTitleRow)
        // 约束必须在 addArrangedSubview 之后激活：激活时两视图无共同祖先会抛 NSException，
        // 且异常会被 Task 边界静默吞掉（无崩溃、无日志、主线程看似正常）——踩过
        sugTitleRow.widthAnchor.constraint(equalTo: sugCard.widthAnchor, constant: -28).isActive = true
        if suggestLoadingFor == c.talker && !c.suggestions.isEmpty {
            regenBtn.title = "更新中…"
            regenBtn.isEnabled = false
        }
        if suggestLoadingFor == c.talker && c.suggestions.isEmpty {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            let sp = NSProgressIndicator()
            sp.style = .spinning
            sp.controlSize = .small
            sp.startAnimation(nil)
            let t = NSTextField(labelWithString: "正在生成建议回复…")
            t.font = .systemFont(ofSize: 11)
            t.textColor = UI.dim
            row.addArrangedSubview(sp)
            row.addArrangedSubview(t)
            sugCard.addArrangedSubview(row)
        } else if c.suggestions.isEmpty {
            sugCard.addArrangedSubview(dim("暂无建议。收到新消息自动生成（auto 模式），或在聊天助手里手动生成。"))
        } else {
            let sugList = NSStackView()
            sugList.orientation = .vertical
            sugList.spacing = 8
            // sug→sugCard 宽约束须在 sugCard.addArrangedSubview(sugList) 之后批量激活：
            // 提前激活时两视图无共同祖先会抛 NSException（被 Task 边界吞掉，见上方 1522 注释）
            var sugWidthCons: [NSLayoutConstraint] = []
            if let src = c.suggestionSource {
                let sourceBox = NSStackView()
                sourceBox.orientation = .vertical
                sourceBox.spacing = 5
                sourceBox.wantsLayer = true
                sourceBox.layer?.backgroundColor = UI.suggestBg.cgColor
                sourceBox.layer?.cornerRadius = 9
                sourceBox.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)

                var sourceMeta = "触发建议的原始消息"
                if !src.sender.isEmpty {
                    sourceMeta += " · " + (src.outgoing ? "我" : cleanName(src.sender))
                } else if src.outgoing {
                    sourceMeta += " · 我"
                }
                if let time = src.time {
                    let df = DateFormatter()
                    df.dateFormat = "M月d日 HH:mm"
                    sourceMeta += " · " + df.string(from: time)
                }
                let sourceTitle = NSTextField(labelWithString: sourceMeta)
                sourceTitle.font = .systemFont(ofSize: 10, weight: .medium)
                sourceTitle.textColor = UI.dim
                let sourceText = NSTextField(wrappingLabelWithString: src.text)
                sourceText.font = .systemFont(ofSize: 12)
                sourceText.textColor = UI.text
                sourceText.maximumNumberOfLines = 0
                sourceText.isSelectable = true
                sourceBox.addArrangedSubview(sourceTitle)
                sourceBox.addArrangedSubview(sourceText)
                sugCard.addArrangedSubview(sourceBox)
                sourceBox.widthAnchor.constraint(equalTo: sugCard.widthAnchor, constant: -28).isActive = true
            }
            if sendMode != .manual && c.sendStatus != "none" {
                let bar = NSStackView()
                bar.orientation = .horizontal
                bar.spacing = 8
                bar.alignment = .centerY
                bar.wantsLayer = true
                bar.layer?.cornerRadius = 8
                bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
                let stText: String, stColor: NSColor, stBg: NSColor
                switch c.sendStatus {
                case "sending":
                    stText = "● \(c.sendNote)"; stColor = UI.blue; stBg = UI.pale
                case "stale":
                    stText = "↻ \(c.sendNote)"; stColor = UI.warn; stBg = NSColor(calibratedRed: 1, green: 0.97, blue: 0.88, alpha: 1)
                case "waiting":
                    stText = "● 已填入微信，等待确认发送"; stColor = UI.warn; stBg = NSColor(calibratedRed: 1, green: 0.97, blue: 0.88, alpha: 1)
                case "sent":
                    stText = "✓ 发送完成"; stColor = UI.green; stBg = NSColor(calibratedRed: 0.90, green: 0.97, blue: 0.93, alpha: 1)
                case "uncertain":
                    stText = "⚠ 发送结果待确认（未自动重发，请到微信核对）：\(c.sendNote)"
                    stColor = UI.warn; stBg = NSColor(calibratedRed: 1, green: 0.97, blue: 0.88, alpha: 1)
                default:
                    stText = "✕ \(c.sendNote)"; stColor = UI.red; stBg = NSColor(calibratedRed: 1, green: 0.93, blue: 0.93, alpha: 1)
                }
                bar.layer?.backgroundColor = stBg.cgColor
                let stLab = NSTextField(wrappingLabelWithString: stText)
                stLab.font = .systemFont(ofSize: 11.5, weight: .medium)
                stLab.textColor = stColor
                bar.addArrangedSubview(stLab)
                let sp = NSView(); sp.setContentHuggingPriority(.init(1), for: .horizontal)
                bar.addArrangedSubview(sp)
                if c.sendStatus == "waiting" {
                    let goWx = NSButton(title: "去微信确认", target: self, action: #selector(openWeChatConfirm))
                    goWx.bezelStyle = .rounded; goWx.font = .systemFont(ofSize: 11)
                    bar.addArrangedSubview(goWx)
                } else if c.sendStatus == "failed", let first = c.suggestions.first?["reply"], !first.isEmpty {
                    let retry = NSButton(title: "重试", target: self, action: #selector(sendSuggestionButton(_:)))
                    retry.bezelStyle = .rounded; retry.font = .systemFont(ofSize: 11)
                    objc_setAssociatedObject(retry, "talker", c.talker, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    objc_setAssociatedObject(retry, "reply", first, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    bar.addArrangedSubview(retry)
                }
                sugCard.addArrangedSubview(bar)
                bar.widthAnchor.constraint(equalTo: sugCard.widthAnchor, constant: -28).isActive = true
            }
            for (index, it) in c.suggestions.prefix(3).enumerated() {
                let reply = it["reply"] ?? "", reason = it["reason"] ?? ""
                // 建议卡：正文 + 编辑/复制操作
                let sug = NSStackView()
                sug.orientation = .horizontal
                sug.spacing = 8
                sug.alignment = .centerY
                sug.wantsLayer = true
                sug.layer?.backgroundColor = UI.suggestBg.cgColor
                sug.layer?.cornerRadius = 11
                sug.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
                // 原型 .suggestion min-height 48px：短文案也撑满一行高度
                sug.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
                // 原型 suggestion 是块级元素：撑满卡片内容宽（激活推迟到层级建好后，避免无共同祖先抛异常）
                sugWidthCons.append(sug.widthAnchor.constraint(equalTo: sugCard.widthAnchor, constant: -28))

                let rl = NSTextField(wrappingLabelWithString: reply)
                rl.font = .systemFont(ofSize: 13)   // 原型 suggestion span 13px
                rl.textColor = UI.text
                rl.setContentCompressionResistancePriority(.init(100), for: .horizontal)
                rl.setContentHuggingPriority(.init(250), for: .horizontal)

                let editBtn = NSButton(title: "编辑", target: self, action: #selector(editSuggestion(_:)))
                editBtn.isBordered = false
                editBtn.font = .systemFont(ofSize: 12)
                editBtn.contentTintColor = UI.footText
                editBtn.translatesAutoresizingMaskIntoConstraints = false
                editBtn.widthAnchor.constraint(equalToConstant: 54).isActive = true
                editBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true
                objc_setAssociatedObject(editBtn, "talker", c.talker, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                objc_setAssociatedObject(editBtn, "index", NSNumber(value: index), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

                let copyBtn = NSButton(title: "复制", target: self, action: #selector(copySuggestionButton(_:)))
                copyBtn.isBordered = false
                copyBtn.wantsLayer = true
                copyBtn.layer?.backgroundColor = UI.pale.cgColor
                copyBtn.layer?.cornerRadius = 13
                copyBtn.contentTintColor = UI.quickBlue
                copyBtn.font = .systemFont(ofSize: 12)
                copyBtn.translatesAutoresizingMaskIntoConstraints = false
                copyBtn.widthAnchor.constraint(equalToConstant: 54).isActive = true
                copyBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true
                objc_setAssociatedObject(copyBtn, "reply", reply, .OBJC_ASSOCIATION_COPY_NONATOMIC)

                let buttons = NSStackView()
                buttons.orientation = .vertical
                buttons.spacing = 6
                buttons.alignment = .centerX
                buttons.addArrangedSubview(editBtn)
                buttons.addArrangedSubview(copyBtn)
                if sendMode != .manual {
                    let actTitle: String
                    let actSel: Selector
                    switch c.sendStatus {
                    case "sending": actTitle = "处理中…"; actSel = #selector(openWeChatConfirm)
                    case "waiting": actTitle = "去确认"; actSel = #selector(openWeChatConfirm)
                    case "sent":    actTitle = "已发送 ✓"; actSel = #selector(openWeChatConfirm)
                    default:        actTitle = sendMode == .auto ? "自动发送" : "填入微信"; actSel = #selector(sendSuggestionButton(_:))
                    }
                    let actBtn = NSButton(title: actTitle, target: self, action: actSel)
                    actBtn.isBordered = false
                    actBtn.wantsLayer = true
                    actBtn.layer?.backgroundColor = (c.sendStatus == "sent" ? UI.green : UI.blue).cgColor
                    actBtn.layer?.cornerRadius = 13
                    actBtn.contentTintColor = .white
                    actBtn.font = .systemFont(ofSize: 11)
                    actBtn.translatesAutoresizingMaskIntoConstraints = false
                    actBtn.widthAnchor.constraint(equalToConstant: 60).isActive = true
                    actBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true
                    objc_setAssociatedObject(actBtn, "talker", c.talker, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    objc_setAssociatedObject(actBtn, "reply", reply, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    buttons.addArrangedSubview(actBtn)
                }
                sug.addArrangedSubview(rl)
                sug.addArrangedSubview(buttons)

                let item = NSStackView()
                item.orientation = .vertical
                item.spacing = 4
                item.addArrangedSubview(sug)
                if !reason.isEmpty {
                    let rs = NSTextField(wrappingLabelWithString: reason)
                    rs.font = .systemFont(ofSize: 11)
                    rs.textColor = UI.dim
                    rs.setContentCompressionResistancePriority(.init(100), for: .horizontal)
                    item.addArrangedSubview(rs)
                }
                sugList.addArrangedSubview(item)
            }
            sugCard.addArrangedSubview(sugList)
            sugWidthCons.forEach { $0.isActive = true }   // 此时 sug→item→sugList→sugCard 已连通，激活安全
        }
        addFull(sugCard)
        aiCards["reply"] = sugCard

        // ③ 日历提醒卡（原型 aicard：cardicon ▦ + 标题 + event 卡）
        let calCard = NSStackView()
        calCard.orientation = .vertical
        calCard.spacing = 13
        styleCard(calCard)
        let calTitleRow = cardTitleRow("▦", "AI 日历提醒")
        let sessionReminders = pendingItems.filter { $0.kind == "reminder" && $0.talker == c.talker }
        let writtenReminder = sessionReminders.isEmpty ? latestWrittenReminder(talker: c.talker) : nil
        // 原型 eventstatus：● 已识别日程（右侧，11px #22a65a）
        if !calReminderLoading, !sessionReminders.isEmpty || writtenReminder != nil {
            let statusText = !sessionReminders.isEmpty
                ? (sessionReminders.count > 1 ? "● \(sessionReminders.count) 条待确认" : "● 已识别日程")
                : "● 已写入日历"
            let status = NSTextField(labelWithString: statusText)
            status.font = .systemFont(ofSize: 11)
            status.textColor = NSColor(calibratedRed: 0x22/255, green: 0xa6/255, blue: 0x5a/255, alpha: 1) // #22a65a
            status.alignment = .right
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            calTitleRow.addArrangedSubview(spacer)
            calTitleRow.addArrangedSubview(status)
        }
        let calBtn = linkBtn(calReminderLoading ? "解析中…" : (c.calLoaded ? "重新解析 ↻" : "开始提取 ↻"),
                             #selector(extractSessionReminderTapped))
        calBtn.isEnabled = !calReminderLoading
        pushRight(calTitleRow, calBtn)
        calCard.addArrangedSubview(calTitleRow)
        // 竖 stack 不横向拉伸子视图：标题行/事件卡/按钮组都要显式给宽，否则塌成固有宽
        calTitleRow.widthAnchor.constraint(equalTo: calCard.widthAnchor, constant: -28).isActive = true
        if calReminderLoading {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            let sp = NSProgressIndicator()
            sp.style = .spinning
            sp.controlSize = .small
            sp.startAnimation(nil)
            let t = NSTextField(labelWithString: "正在解析日程提醒…")
            t.font = .systemFont(ofSize: 11)
            t.textColor = UI.dim
            row.addArrangedSubview(sp)
            row.addArrangedSubview(t)
            calCard.addArrangedSubview(row)
        } else if let pr = sessionReminders.last ?? writtenReminder.map({
            PendingItem.reminder(id: "written", talker: c.talker, name: c.name, title: $0.title, dt: $0.dt, notes: "", source: "")
        }) {
            let isWritten = pr.id == "rem:written"
            // 涉及 card/nameRow/dl/btns 的宽度约束先收集，等各自入层级后统一激活——
            // 激活时两视图无共同祖先会抛 NSException（DEVLOG 2026-12-13 同款炸弹）
            var eventCons: [NSLayoutConstraint] = []
            // 原型 event 卡：#f3f8ff 底、#e7f1ff 边、圆角 12px
            let card = NSStackView()
            card.orientation = .vertical
            card.spacing = 11   // 原型 eventline margin-top 11px
            card.wantsLayer = true
            card.layer?.backgroundColor = UI.eventBg.cgColor
            card.layer?.cornerRadius = 12
            card.layer?.borderWidth = 1
            card.layer?.borderColor = UI.eventBorder.cgColor
            card.edgeInsets = NSEdgeInsets(top: 13, left: 13, bottom: 13, right: 13)   // 原型 event padding 13px
            eventCons.append(card.widthAnchor.constraint(equalTo: calCard.widthAnchor, constant: -28))

            let nameRow = NSStackView()
            nameRow.orientation = .horizontal
            nameRow.spacing = 8
            nameRow.alignment = .centerY
            let nameIcon = NSTextField(labelWithString: "▣")
            nameIcon.font = .systemFont(ofSize: 13)
            nameIcon.textColor = UI.blue
            let tl = NSTextField(wrappingLabelWithString: pr.title)
            tl.font = .systemFont(ofSize: 14, weight: .semibold)   // 原型 eventname 14px/650
            tl.textColor = UI.text
            tl.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            tl.setContentHuggingPriority(.init(250), for: .horizontal)
            nameRow.addArrangedSubview(nameIcon)
            nameRow.addArrangedSubview(tl)
            eventCons.append(nameRow.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -26))
            card.addArrangedSubview(nameRow)

            let dl = NSTextField(labelWithString: "◷  " + pr.dt)
            dl.font = .systemFont(ofSize: 12)   // 原型 eventline 12px
            dl.textColor = NSColor(calibratedRed: 0x5f/255, green: 0x70/255, blue: 0x88/255, alpha: 1)  // #5f7088
            eventCons.append(dl.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -26))
            card.addArrangedSubview(dl)

            // 按钮：原型 primary 蓝底白字 38px/11px、secondary 白底 #4b5563 字 38px/11px
            let btns = NSStackView()
            btns.orientation = .horizontal
            btns.spacing = 9   // 原型 eventbuttons gap 9px
            btns.alignment = .centerY

            if isWritten {
                let doneLab = NSTextField(labelWithString: "✓ 已写入 macOS 日历")
                doneLab.font = .systemFont(ofSize: 12, weight: .medium)
                doneLab.textColor = UI.green
                eventCons.append(doneLab.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -26))
                card.addArrangedSubview(doneLab)
            } else {
                let okBtn = NSButton(title: "添加到日历", target: self, action: #selector(confirmReminder(_:)))
                objc_setAssociatedObject(okBtn, "pendingId", pr.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                okBtn.isBordered = false
                okBtn.wantsLayer = true
                okBtn.layer?.backgroundColor = UI.blue.cgColor
                okBtn.layer?.cornerRadius = 11
                okBtn.contentTintColor = .white
                okBtn.font = .systemFont(ofSize: 13, weight: .semibold)
                okBtn.translatesAutoresizingMaskIntoConstraints = false
                okBtn.heightAnchor.constraint(equalToConstant: 38).isActive = true

                let noBtn = NSButton(title: "暂不需要", target: self, action: #selector(cancelReminder(_:)))
                objc_setAssociatedObject(noBtn, "pendingId", pr.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                noBtn.isBordered = false
                noBtn.wantsLayer = true
                noBtn.layer?.backgroundColor = NSColor.white.cgColor
                noBtn.layer?.cornerRadius = 11
                noBtn.layer?.borderWidth = 1
                noBtn.layer?.borderColor = UI.secondaryBorder.cgColor
                noBtn.contentTintColor = UI.secondaryText
                noBtn.font = .systemFont(ofSize: 13, weight: .semibold)
                noBtn.translatesAutoresizingMaskIntoConstraints = false
                noBtn.heightAnchor.constraint(equalToConstant: 38).isActive = true

                btns.addArrangedSubview(okBtn)
                btns.addArrangedSubview(noBtn)
                // 原型 primary/secondary flex:1：按钮组撑满 event 卡内容宽，两键各占一半（gap 9 → 各 -4.5）
                eventCons.append(btns.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -26))
                okBtn.widthAnchor.constraint(equalTo: btns.widthAnchor, multiplier: 0.5, constant: -4.5).isActive = true
                noBtn.widthAnchor.constraint(equalTo: btns.widthAnchor, multiplier: 0.5, constant: -4.5).isActive = true
                card.addArrangedSubview(btns)
            }
            calCard.addArrangedSubview(card)
            eventCons.forEach { $0.isActive = true }   // 层级已连通：card∈calCard、nameRow/dl/btns∈card
        } else {
            calCard.addArrangedSubview(dim(c.calLoaded
                ? "本次未从当前会话识别到明确的时间提醒。"
                : "点上方「开始提取」从当前聊天识别日程，也可点消息 ••• → 日程提取单条。"))
        }
        aiCards["cal"] = calCard
        addFull(calCard)

        // ④ 待办事项提取卡（原型 todos：cardicon ☑ + 标题 + 重新分析 + taskrow 列表）
        let todoCard = NSStackView()
        todoCard.orientation = .vertical
        todoCard.spacing = 11
        styleCard(todoCard)
        let todoTitle = cardTitleRow("☑", "待办事项提取", bg: symTodoBg, fg: symTodoFg)
        let todoBtn = linkBtn(c.todoLoading ? "提取中…" : (c.todoLoaded ? "重新分析 ↻" : "开始提取 ↻"),
                              #selector(extractTodosTapped))
        todoBtn.isEnabled = !c.todoLoading
        pushRight(todoTitle, todoBtn)
        todoCard.addArrangedSubview(todoTitle)
        todoTitle.widthAnchor.constraint(equalTo: todoCard.widthAnchor, constant: -28).isActive = true
        if c.todoLoading {
            let row = loadingRow("正在从最近聊天记录中提取行动项…")
            todoCard.addArrangedSubview(row)
        } else if c.todos.isEmpty {
            todoCard.addArrangedSubview(dim(c.todoLoaded
                ? "本次分析未识别到明确的待办事项。"
                : "暂无提取到的待办。点上方「待办提取」从当前聊天识别行动项。"))
        } else {
            var todoCons: [NSLayoutConstraint] = []
            for (idx, item) in c.todos.enumerated() {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .top
                row.spacing = 8
                row.wantsLayer = true
                row.layer?.cornerRadius = 10
                row.layer?.backgroundColor = NSColor(calibratedRed: 0xf8/255, green: 0xfa/255, blue: 0xfc/255, alpha: 1).cgColor
                row.layer?.borderWidth = 1
                row.layer?.borderColor = NSColor(calibratedRed: 0xed/255, green: 0xf1/255, blue: 0xf6/255, alpha: 1).cgColor
                row.edgeInsets = NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10)

                let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleTodo(_:)))
                check.state = item.done ? .on : .off
                check.translatesAutoresizingMaskIntoConstraints = false
                check.setContentHuggingPriority(.required, for: .horizontal)
                objc_setAssociatedObject(check, "talker", c.talker, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                objc_setAssociatedObject(check, "index", idx, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

                let detail = NSStackView()
                detail.orientation = .vertical
                detail.alignment = .leading
                detail.spacing = 4

                let titleLab = NSTextField(wrappingLabelWithString: item.title)
                titleLab.font = .systemFont(ofSize: 12.5, weight: item.done ? .regular : .semibold)
                titleLab.textColor = item.done ? UI.dim : UI.text
                if item.done {
                    titleLab.attributedStringValue = NSAttributedString(string: item.title, attributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: UI.dim,
                        .font: NSFont.systemFont(ofSize: 12.5),
                    ])
                }
                detail.addArrangedSubview(titleLab)

                let meta = NSStackView()
                meta.orientation = .horizontal
                meta.alignment = .centerY
                meta.spacing = 6
                let (pBg, pFg): (NSColor, NSColor) = {
                    switch item.priority {
                    case "高": return (NSColor(calibratedRed: 0xfe/255, green: 0xf2/255, blue: 0xf2/255, alpha: 1),
                                       NSColor(calibratedRed: 0xdc/255, green: 0x26/255, blue: 0x26/255, alpha: 1))
                    case "低": return (NSColor(calibratedRed: 0xf1/255, green: 0xf5/255, blue: 0xf9/255, alpha: 1),
                                       NSColor(calibratedRed: 0x64/255, green: 0x74/255, blue: 0x8b/255, alpha: 1))
                    default:   return (NSColor(calibratedRed: 0xff/255, green: 0xf7/255, blue: 0xed/255, alpha: 1),
                                       NSColor(calibratedRed: 0xc2/255, green: 0x41/255, blue: 0x0c/255, alpha: 1))
                    }
                }()
                let prio = NSTextField(labelWithString: item.priority + "优先")
                prio.font = .systemFont(ofSize: 9.5, weight: .semibold)
                prio.textColor = pFg
                prio.wantsLayer = true
                prio.layer?.backgroundColor = pBg.cgColor
                prio.layer?.cornerRadius = 4
                prio.translatesAutoresizingMaskIntoConstraints = false
                prio.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
                prio.heightAnchor.constraint(equalToConstant: 16).isActive = true
                prio.alignment = .center
                meta.addArrangedSubview(prio)

                let ownerLab = NSTextField(labelWithString: "负责人：" + item.owner)
                ownerLab.font = .systemFont(ofSize: 10.5)
                ownerLab.textColor = UI.dim
                meta.addArrangedSubview(ownerLab)
                if item.due != "未明确", !item.due.isEmpty {
                    let dueLab = NSTextField(labelWithString: "◷ " + item.due)
                    dueLab.font = .systemFont(ofSize: 10.5, weight: .medium)
                    dueLab.textColor = NSColor(calibratedRed: 0xc2/255, green: 0x41/255, blue: 0x0c/255, alpha: 1)
                    meta.addArrangedSubview(dueLab)
                }
                detail.addArrangedSubview(meta)

                if !item.source.isEmpty {
                    let src = NSTextField(labelWithString: "“" + item.source + "”")
                    src.font = .systemFont(ofSize: 10.5)
                    src.textColor = NSColor(calibratedRed: 0x8b/255, green: 0x96/255, blue: 0xa5/255, alpha: 1)
                    src.lineBreakMode = .byTruncatingTail
                    src.maximumNumberOfLines = 1
                    detail.addArrangedSubview(src)
                }
                row.addArrangedSubview(check)
                row.addArrangedSubview(detail)
                todoCons.append(check.widthAnchor.constraint(equalToConstant: 16))
                todoCons.append(detail.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -44))
                todoCons.append(titleLab.widthAnchor.constraint(equalTo: detail.widthAnchor))
                todoCons.append(meta.widthAnchor.constraint(lessThanOrEqualTo: detail.widthAnchor))
                todoCard.addArrangedSubview(row)
                todoCons.append(row.widthAnchor.constraint(equalTo: todoCard.widthAnchor, constant: -28))
            }
            todoCons.forEach { $0.isActive = true }
        }
        addFull(todoCard)
        aiCards["todo"] = todoCard

        // ⑤ 重要消息总结卡（原型 important：cardicon ✦ + 标题 + 更新摘要 + summarybox）
        let impCard = NSStackView()
        impCard.orientation = .vertical
        impCard.spacing = 13
        styleCard(impCard)
        let impTitle = cardTitleRow("✦", "重要消息总结", bg: symImpBg, fg: symImpFg)
        let impBtn = linkBtn(c.summaryLoading ? "总结中…" : (c.summary == nil ? "生成摘要 ↻" : "更新摘要 ↻"),
                             #selector(summarizeTapped))
        impBtn.isEnabled = !c.summaryLoading
        pushRight(impTitle, impBtn)
        impCard.addArrangedSubview(impTitle)
        impTitle.widthAnchor.constraint(equalTo: impCard.widthAnchor, constant: -28).isActive = true
        // 原型 summarybox：#fafbfd 底、#f0f2f5 边、圆角 12、padding 12
        let box = NSStackView()
        box.orientation = .vertical
        box.spacing = 8
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(calibratedRed: 0xfa/255, green: 0xfb/255, blue: 0xfd/255, alpha: 1).cgColor  // #fafbfd
        box.layer?.cornerRadius = 12
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor(calibratedRed: 0xf0/255, green: 0xf2/255, blue: 0xf5/255, alpha: 1).cgColor  // #f0f2f5
        box.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        func boxLab(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 11, weight: .bold)   // 原型 summarylabel 11px/700
            l.textColor = NSColor(calibratedRed: 0x66/255, green: 0x75/255, blue: 0x8a/255, alpha: 1)  // #66758a
            return l
        }
        func bullet(_ s: String, color: NSColor = UI.text) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: "•  " + s)
            l.font = .systemFont(ofSize: 12)
            l.textColor = color
            l.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            return l
        }
        box.addArrangedSubview(boxLab("本会话重点"))
        if c.summaryLoading {
            box.addArrangedSubview(loadingRow("正在提炼重点、风险与截止时间…"))
        } else if let sum = c.summary {
            if sum.highlights.isEmpty {
                box.addArrangedSubview(dim("近期对话暂无关键进展。"))
            } else {
                for h in sum.highlights { box.addArrangedSubview(bullet(h)) }
            }
            box.addArrangedSubview(boxLab("关注提示"))
            if sum.attention.isEmpty {
                box.addArrangedSubview(dim("暂未发现需要特别关注的风险。"))
            } else {
                for a in sum.attention { box.addArrangedSubview(bullet(a, color: NSColor(calibratedRed: 0xb4/255, green: 0x53/255, blue: 0x09/255, alpha: 1))) }
            }
            if !sum.deadline.isEmpty {
                let dl = NSTextField(wrappingLabelWithString: "◷ 硬性截止：" + sum.deadline)
                dl.font = .systemFont(ofSize: 11.5, weight: .semibold)
                dl.textColor = NSColor(calibratedRed: 0xc2/255, green: 0x41/255, blue: 0x0c/255, alpha: 1)
                dl.wantsLayer = true
                dl.layer?.backgroundColor = NSColor(calibratedRed: 0xff/255, green: 0xf7/255, blue: 0xed/255, alpha: 1).cgColor
                dl.layer?.cornerRadius = 7
                box.addArrangedSubview(dl)
            }
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            let foot = NSTextField(labelWithString: "已分析最近 \(sum.messageCount) 条消息 · 更新于 \(df.string(from: sum.updatedAt))")
            foot.font = .systemFont(ofSize: 10)
            foot.textColor = NSColor(calibratedRed: 0x94/255, green: 0xa3/255, blue: 0xb8/255, alpha: 1)
            box.addArrangedSubview(foot)
        } else {
            box.addArrangedSubview(dim("暂无摘要。点上方「重要消息」生成。"))
            box.addArrangedSubview(boxLab("关注提示"))
            box.addArrangedSubview(dim("暂未发现明确的硬性截止时间。"))
        }
        impCard.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: impCard.widthAnchor, constant: -28).isActive = true
        addFull(impCard)
        aiCards["imp"] = impCard

        func loadingRow(_ text: String) -> NSStackView {
            let st = NSStackView()
            st.orientation = .horizontal
            st.spacing = 7
            st.alignment = .centerY
            let spin = NSProgressIndicator()
            spin.style = .spinning
            spin.controlSize = .small
            spin.isIndeterminate = true
            spin.translatesAutoresizingMaskIntoConstraints = false
            spin.widthAnchor.constraint(equalToConstant: 14).isActive = true
            spin.heightAnchor.constraint(equalToConstant: 14).isActive = true
            spin.startAnimation(nil)
            st.addArrangedSubview(spin)
            st.addArrangedSubview(dim(text))
            return st
        }
    }

    // ---------- 右栏「待确认」：跨会话汇总 + 本地持久化 ----------
    private var pendingItemsURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OhMyWx/pending-items.json")
    }

    private func loadPendingItems() {
        guard let data = try? Data(contentsOf: pendingItemsURL),
              let list = try? JSONDecoder().decode([PendingItem].self, from: data) else {
            updateRightTabUI()
            return
        }
        var migrated = false
        pendingItems = list.map { item in
            var copy = item
            let brief = briefSourcePreview(item.subtitle)
            if brief != item.subtitle {
                copy.subtitle = brief
                migrated = true
            }
            return copy
        }.sorted { $0.createdAt < $1.createdAt }
        if migrated { savePendingItems() }
        updateRightTabUI()
    }

    func savePendingItems() {
        do {
            try FileManager.default.createDirectory(at: pendingItemsURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(pendingItems)
            try data.write(to: pendingItemsURL, options: .atomic)
            onDataChanged?()
        } catch {
            wxLog("pending-items save failed: \(error.localizedDescription)")
        }
    }

    // ---------- 右栏「当前会话」：按会话持久化与启动恢复 ----------
    private var sessionAnalysisURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OhMyWx/session-analysis.json")
    }

    private func loadSessionAnalyses() {
        guard let data = try? Data(contentsOf: sessionAnalysisURL),
              let map = try? JSONDecoder().decode([String: SessionAnalysisSnapshot].self, from: data) else { return }
        sessionAnalyses = map.mapValues { snap in
            var copy = snap
            if !snap.sourceText.isEmpty { copy.sourceText = briefSourcePreview(snap.sourceText) }
            return copy
        }
    }

    @MainActor func saveSessionAnalysis(_ talker: String) {
        guard !talker.isEmpty, let c = convs[talker] else { return }
        var snap = sessionAnalyses[talker] ?? SessionAnalysisSnapshot()
        snap.replies = c.suggestions.compactMap { $0["reply"] }.filter { !$0.isEmpty }
        snap.reasons = c.suggestions.map { $0["reason"] ?? "" }
        if let src = c.suggestionSource?.text { snap.sourceText = briefSourcePreview(src) }
        snap.sourceSender = c.suggestionSource?.sender ?? ""
        snap.sourceTime = c.suggestionSource?.time
        snap.sendStatus = c.sendStatus
        snap.sendNote = c.sendNote
        snap.todos = c.todos
        snap.todoLoaded = c.todoLoaded
        snap.calLoaded = c.calLoaded
        snap.summary = c.summary
        sessionAnalyses[talker] = snap
        do {
            try FileManager.default.createDirectory(at: sessionAnalysisURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(sessionAnalyses)
            try data.write(to: sessionAnalysisURL, options: .atomic)
        } catch {
            wxLog("session-analysis save failed: \(error.localizedDescription)")
        }
    }

    /// 首次选中 / 切到当前会话时恢复历史结果；旧版本没有 session-analysis.json 时，
    /// 从 pending-items.json 回填建议与待办，保证升级前算出的结果也能直接显示。
    @MainActor func hydrateSessionIfNeeded(_ c: ConvState) {
        guard !c.analysisHydrated, !c.talker.isEmpty else { return }
        c.analysisHydrated = true
        let snap = sessionAnalyses[c.talker]
        if c.suggestions.isEmpty, let snap, !snap.replies.isEmpty {
            c.suggestions = zip(snap.replies, snap.reasons + Array(repeating: "", count: max(0, snap.replies.count - snap.reasons.count)))
                .map { ["reply": $0.0, "reason": $0.1] }
            if !snap.sourceText.isEmpty {
                var src = SuggestionSource(text: snap.sourceText, sender: snap.sourceSender,
                                           outgoing: false, time: snap.sourceTime)
                if let t = snap.sourceTime { src.timestamp = Int64(t.timeIntervalSince1970) }
                c.suggestionSource = src
            }
            c.sendStatus = snap.sendStatus
            c.sendNote = snap.sendNote
        }
        if c.todos.isEmpty, let snap, !snap.todos.isEmpty {
            c.todos = snap.todos
            c.todoLoaded = snap.todoLoaded
        }
        if !c.calLoaded { c.calLoaded = snap?.calLoaded ?? false }
        if c.summary == nil { c.summary = snap?.summary }

        if c.suggestions.isEmpty,
           let item = pendingItems.first(where: { $0.id == "sug:\(c.talker)" && !$0.replies.isEmpty }) {
            c.suggestions = item.replies.map { ["reply": $0, "reason": ""] }
            c.sendStatus = item.sendStatus
            c.sendNote = item.sendNote
            if !item.subtitle.isEmpty, item.subtitle != "无原文" {
                c.suggestionSource = SuggestionSource(text: item.subtitle, sender: "", outgoing: false, time: item.createdAt)
            }
        }
        if c.todos.isEmpty {
            let todos = pendingItems.filter { $0.kind == "todo" && $0.talker == c.talker }
                .map { TodoItem(title: $0.title, owner: $0.owner, due: $0.due, priority: "中", source: $0.subtitle, done: false) }
            if !todos.isEmpty {
                c.todos = todos
                c.todoLoaded = true
            }
        }
    }

    /// 已确认写入日历的最近一条提醒（确认后 pendingItems 会移除，这里从 reminders.json 找回展示）
    func latestWrittenReminder(talker: String) -> (title: String, dt: String)? {
        guard !talker.isEmpty,
              let data = try? Data(contentsOf: REMINDER_LOG),
              let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for rec in records.reversed() {
            if rec["talker"] as? String == talker,
               rec["outcome"] as? String == "written",
               let title = rec["title"] as? String, !title.isEmpty {
                return (title: title, dt: rec["datetime"] as? String ?? "")
            }
        }
        return nil
    }

    private func makeRightTabButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.font = .systemFont(ofSize: 12, weight: .semibold)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 34).isActive = true
        return b
    }

    @MainActor @objc func switchToPendingTab() {
        guard rightTab != .pending else { return }
        rightTab = .pending
        renderRightCurrent()
    }

    @MainActor @objc func switchToSessionTab() {
        guard rightTab != .session else { return }
        rightTab = .session
        renderRightCurrent()
    }

    func updateRightTabUI() {
        let n = pendingItems.count
        pendingTabBtn.title = n > 0 ? "待确认 (\(n))" : "待确认"
        pendingTabBtn.contentTintColor = rightTab == .pending ? UI.blue : UI.dim
        sessionTabBtn.contentTintColor = rightTab == .session ? UI.blue : UI.dim
        pendingTabIndicator.isHidden = rightTab != .pending
        sessionTabIndicator.isHidden = rightTab != .session
    }

    @MainActor func renderRightCurrent() {
        if let t = selectedTalker, let c = convs[t] {
            renderRight(c)
        } else if rightTab == .pending {
            renderRight(ConvState(talker: "", name: "", lastTime: Date()))
        }
    }

    private func talkerDisplayName(_ talker: String) -> String {
        let raw = convs[talker]?.name ?? ""
        let cleaned = cleanName(raw)
        return cleaned.isEmpty ? talker : cleaned
    }

    @MainActor func upsertPendingSuggestion(talker: String, replies: [String], sourceText: String, runId: String? = nil) {
        let clean = Array(replies.prefix(3))
        guard !clean.isEmpty else { return }
        var item = PendingItem.suggestion(talker: talker, name: talkerDisplayName(talker),
                                          replies: clean, sourceText: briefSourcePreview(sourceText), runId: runId)
        if let idx = pendingItems.firstIndex(where: { $0.id == item.id }) {
            let old = pendingItems[idx]
            if old.replies == item.replies {
                item.sendStatus = old.sendStatus
                item.sendNote = old.sendNote
                if item.runId == nil { item.runId = old.runId }
            }
            pendingItems.remove(at: idx)
        }
        pendingItems.append(item)
        savePendingItems()
        updateRightTabUI()
        if rightTab == .pending { renderRightCurrent() }
    }

    /// 把自动化产物的最终处理结果回写到本机 9300 执行记录（agent_runs.jsonl）
    func reportAgentOutcome(runId: String?, outcome: String, note: String) {
        guard let runId, !runId.isEmpty else { return }
        Task {
            var req = URLRequest(url: URL(string: ASST_BASE + "/api/agent-runs/outcome")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": runId, "outcome": outcome, "outcome_note": note])
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    /// 触发风控/限流/熔断提示：在右侧操作中心顶部显示横幅并倒计时
    @MainActor func showRiskNotice(_ note: String) {
        let reason = note.replacingOccurrences(of: "风控保护：", with: "")
        var sec = 60
        if let m = reason.range(of: #"请 (\d+) 秒后再试"#, options: .regularExpression) {
            let digits = reason[m].filter { $0.isNumber }
            if let n = Int(digits), n > 0 { sec = n }
        }
        riskReason = reason
        riskIsCircuit = reason.contains("熔断")
        riskRemainSec = sec
        riskTimer?.invalidate()
        riskTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            wxOnMain {
                guard let self, !self.riskReason.isEmpty else { return }
                self.riskRemainSec -= 1
                if self.riskRemainSec <= 0 {
                    self.dismissRiskBanner()
                } else {
                    self.riskCountdownLabel?.stringValue = self.riskCountdownText()
                }
            }
        }
        installRiskBanner()
    }

    private func riskCountdownText() -> String {
        let m = riskRemainSec / 60, s = riskRemainSec % 60
        let ts = m > 0 ? "\(m) 分 \(s) 秒" : "\(s) 秒"
        return riskIsCircuit ? "熔断保护中，约 \(ts)后自动恢复；可切换为手动复制发送" : "约 \(ts)后可重试；也可切换为手动复制发送"
    }

    @MainActor private func installRiskBanner() {
        guard !riskReason.isEmpty, let stack = rightStack else { return }
        if let banner = riskBanner, banner.superview === stack {
            riskCountdownLabel?.stringValue = riskCountdownText()
            return
        }
        let accent = riskIsCircuit ? UI.red : UI.warn
        let banner = NSStackView()
        banner.orientation = .vertical
        banner.spacing = 6
        banner.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        banner.wantsLayer = true
        banner.layer?.cornerRadius = 12
        banner.layer?.backgroundColor = (riskIsCircuit
            ? NSColor(calibratedRed: 1, green: 0.93, blue: 0.93, alpha: 1)
            : NSColor(calibratedRed: 1, green: 0.96, blue: 0.90, alpha: 1)).cgColor
        banner.layer?.borderWidth = 1
        banner.layer?.borderColor = accent.withAlphaComponent(0.55).cgColor

        let head = NSStackView()
        head.orientation = .horizontal
        head.spacing = 6
        let title = NSTextField(labelWithString: riskIsCircuit ? "⛔ 发送熔断保护" : "⚠️ 发送风控 / 限流提示")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = accent
        head.addArrangedSubview(title)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        head.addArrangedSubview(spacer)
        let closeBtn = NSButton(title: "关闭", target: self, action: #selector(dismissRiskBanner))
        closeBtn.bezelStyle = .inline
        closeBtn.font = .systemFont(ofSize: 11)
        head.addArrangedSubview(closeBtn)

        let body = NSTextField(wrappingLabelWithString: riskReason)
        body.font = .systemFont(ofSize: 12)
        body.textColor = UI.text
        body.setContentCompressionResistancePriority(.init(100), for: .horizontal)

        let cd = NSTextField(wrappingLabelWithString: riskCountdownText())
        cd.font = .systemFont(ofSize: 11)
        cd.textColor = UI.dim
        cd.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        riskCountdownLabel = cd

        banner.addArrangedSubview(head)
        banner.addArrangedSubview(body)
        banner.addArrangedSubview(cd)
        head.widthAnchor.constraint(equalTo: banner.widthAnchor, constant: -24).isActive = true
        body.widthAnchor.constraint(equalTo: banner.widthAnchor, constant: -24).isActive = true
        cd.widthAnchor.constraint(equalTo: banner.widthAnchor, constant: -24).isActive = true

        stack.insertArrangedSubview(banner, at: 0)
        banner.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        riskBanner = banner
    }

    @MainActor @objc func dismissRiskBanner() {
        riskTimer?.invalidate()
        riskTimer = nil
        riskReason = ""
        riskCountdownLabel = nil
        if let banner = riskBanner {
            rightStack?.removeArrangedSubview(banner)
            banner.removeFromSuperview()
        }
        riskBanner = nil
    }

    @MainActor func updateSuggestionSendState(talker: String, status: String, note: String) {
        if let c = convs[talker] {
            c.sendStatus = status
            c.sendNote = note
        }
        if let idx = pendingItems.firstIndex(where: { $0.id == "sug:\(talker)" }) {
            pendingItems[idx].sendStatus = status
            pendingItems[idx].sendNote = note
            savePendingItems()
            updateRightTabUI()
        }
        saveSessionAnalysis(talker)
        if selectedTalker == talker {
            renderRightCurrent()
        } else if rightTab == .pending {
            renderRightCurrent()
        }
    }

    /// 预演 / 全自动模式：调用 WeChatSender 定位会话、填入并（auto）发送，回写建议卡与待确认状态
    @MainActor func performSend(talker: String, reply: String, mode: SendMode) {
        guard let c = convs[talker], c.sendStatus != "sending" else { return }
        let target = talkerDisplayName(talker)
        let isGroup = talker.hasSuffix("@chatroom")
        let source = c.suggestionSource
        let runId = c.suggestionRunId
        let senderTaskTitle = "正在操作微信 · 回复「\(target)」"
        ActivityCenter.shared.upsert(id: "sender", kind: "wechat", title: senderTaskTitle, talker: talker)
        beginActivity("正在准备回复「\(target)」…")
        updateSuggestionSendState(talker: talker, status: "sending",
                                  note: mode == .auto ? "正在定位会话并准备自动发送…" : "正在定位会话并填入草稿…")
        reportAgentOutcome(runId: runId, outcome: "sending",
                           note: mode == .auto ? "正在定位会话并准备自动发送…" : "正在定位会话并填入草稿…")
        Task {
            // 发送前二次校验：若源消息之后已有新的对方消息，中止旧建议并提示重新生成（不自动循环重算）
            if await hasNewerIncomingMessage(talker: talker, source: source) {
                await wxMainAwait { [weak self] in
                    guard let self else { return }
                    ActivityCenter.shared.finish(id: "sender")
                    let note = "收到新的对方消息，旧建议已中止发送"
                    self.endActivity(note, ok: false)
                    self.updateSuggestionSendState(talker: talker, status: "stale", note: note)
                    self.setStatus("收到新消息，请重新生成建议后再发送", ok: false)
                    self.reportAgentOutcome(runId: runId, outcome: "stale", note: note)
                    if mode == .auto {
                        DeskNotifier.notify(title: "OhMyWx · 已中止过时回复", body: "\(target)：收到新消息，旧建议未发送。")
                    }
                }
                return
            }
            let (status, note) = await WeChatSender.shared.send(
                text: reply, to: target, talker: talker, mode: mode, isGroup: isGroup,
                beforeAutoSend: source?.checkNewIncoming == true && !(source?.outgoing ?? true)
                    ? { await hasNewerIncomingMessage(talker: talker, source: source) } : nil)
            await wxMainAwait { [weak self] in
                guard let self else { return }
                ActivityCenter.shared.finish(id: "sender")
                if status == "stale" {
                    self.setStatus("收到新消息，请重新生成建议后再发送", ok: false)
                    DeskNotifier.notify(title: "OhMyWx · 已中止过时回复", body: "\(target)：收到新消息，旧建议未发送。")
                }
                self.endActivity(note, ok: status == "sent" || status == "waiting")
                let uiStatus = status == "cancelled" ? "failed" : status
                self.updateSuggestionSendState(talker: talker, status: uiStatus, note: note)
                let outcomeLabel: String
                switch status {
                case "sent": outcomeLabel = "已发送（已核对落库）"
                case "waiting": outcomeLabel = "已填入微信草稿，待确认"
                case "stale": outcomeLabel = "收到新消息，已中止发送"
                case "uncertain": outcomeLabel = "已点击发送，待微信核对"
                case "cancelled": outcomeLabel = "已手动停止发送"
                default: outcomeLabel = "发送未完成"
                }
                self.reportAgentOutcome(runId: runId, outcome: status, note: "\(outcomeLabel)：\(note)")
                if status == "cancelled" {
                    self.setStatus("已手动停止发送", ok: false)
                    DeskNotifier.notify(title: "OhMyWx · 已停止回复", body: "\(target)：已手动停止，未发送。")
                } else if status == "failed" {
                    if note.hasPrefix("风控保护") { self.showRiskNotice(note) }
                    DeskNotifier.notify(title: "OhMyWx · 发送未完成", body: "\(target)：\(note)")
                } else if status == "uncertain" {
                    DeskNotifier.notify(title: "OhMyWx · 发送结果待确认", body: "\(target)：未核对到落库，已停止自动重试，请到微信确认。")
                }
            }
        }
    }

    @MainActor @discardableResult func addPendingReminder(id: String, title: String, dt: String,
                                       notes: String, talker: String, source: String, runId: String? = nil) -> Bool {
        let rid = "rem:\(id)"
        guard !pendingItems.contains(where: { $0.id == rid }) else { return false }
        // 同一会话里同标题+同时间的候选视为重复（同一件事被重复提起），跳过不累积
        let key = dedupeKey(title), dtKey = dedupeKey(dt)
        if pendingItems.contains(where: {
            $0.kind == "reminder" && $0.talker == talker
                && dedupeKey($0.title) == key && dedupeKey($0.dt) == dtKey
        }) {
            return false
        }
        pendingItems.append(PendingItem.reminder(id: id, talker: talker,
                                                 name: talkerDisplayName(talker),
                                                 title: title, dt: dt, notes: notes, source: source, runId: runId))
        pendingReminder = (id: id, title: title, dt: dt, notes: notes, talker: talker)
        savePendingItems()
        updateRightTabUI()
        if rightTab == .pending { renderRightCurrent() }
        pushExistingItems(talker: talker)
        return true
    }

    /// 把该会话的已有日程/待办快照推给 bridge(9300)，供提取提示词做 insert/update/skip 判别
    @MainActor func pushExistingItems(talker: String) {
        guard !talker.isEmpty else { return }
        let rems = pendingItems.filter { $0.kind == "reminder" && $0.talker == talker }
            .map { ["title": $0.title, "dt": $0.dt] as [String: Any] }
        let todos = (convs[talker]?.todos ?? [])
            .map { ["title": $0.title, "due": $0.due, "owner": $0.owner, "priority": $0.priority] as [String: Any] }
        let body: [String: Any] = ["talker": talker, "reminders": rems, "todos": todos]
        Task { await Bridge.post("/api/existing_items", body) }
    }

    @MainActor func syncPendingTodos(_ todos: [TodoItem], talker: String, runId: String? = nil) {
        // 归一化去重：同一批结果内部 + 与已有待确认的 todo 之间，同标题视为同一条
        var existing = Set(pendingItems.filter { $0.kind == "todo" && $0.talker == talker }.map { dedupeKey($0.title) })
        var changed = false
        for td in todos where !td.done {
            let key = dedupeKey(td.title)
            if existing.contains(key) { continue }
            existing.insert(key)
            pendingItems.append(PendingItem.todo(talker: talker, name: talkerDisplayName(talker),
                                                 title: td.title, owner: td.owner, due: td.due, source: td.source, runId: runId))
            changed = true
        }
        if changed {
            savePendingItems()
            updateRightTabUI()
            if rightTab == .pending { renderRightCurrent() }
        }
    }

    @MainActor private func removePending(id: String) {
        let talker = pendingItems.first(where: { $0.id == id })?.talker ?? ""
        pendingItems.removeAll { $0.id == id }
        if pendingReminder?.id == String(id.dropFirst(4)) {
            pendingReminder = nil
        }
        savePendingItems()
        updateRightTabUI()
        pushExistingItems(talker: talker)
    }

    // MARK: - 待确认卡片动作
    private func pendingPrimaryButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.backgroundColor = UI.blue.cgColor
        b.layer?.cornerRadius = 7
        b.contentTintColor = .white
        b.font = .systemFont(ofSize: 11, weight: .semibold)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        return b
    }

    private func pendingSecondaryButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor.white.cgColor
        b.layer?.cornerRadius = 7
        b.layer?.borderWidth = 1
        b.layer?.borderColor = UI.secondaryBorder.cgColor
        b.contentTintColor = UI.secondaryText
        b.font = .systemFont(ofSize: 11)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    private func pendingGhostButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.contentTintColor = UI.dim
        b.font = .systemFont(ofSize: 11)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    @MainActor @objc func copyPendingReply(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "pendingId") as? String,
              let item = pendingItems.first(where: { $0.id == id }),
              let reply = item.replies.first, !reply.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        setStatus("已复制建议，可粘贴到微信发送 ✓", ok: true)
    }

    @MainActor @objc func gotoPendingTalker(_ sender: NSButton) {
        guard let talker = objc_getAssociatedObject(sender, "talker") as? String,
              let kind = objc_getAssociatedObject(sender, "kind") as? String else { return }
        guard convs[talker] != nil else {
            setStatus("会话尚未加载完成，请稍后再试", ok: false)
            return
        }
        rightTab = .session
        select(talker)
        let cardKey = kind == "reminder" ? "cal" : (kind == "todo" ? "todo" : "reply")
        DispatchQueue.main.async { [weak self] in self?.scrollRightToCard(cardKey) }
    }

    @MainActor @objc func addPendingToCalendar(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "pendingId") as? String,
              let item = pendingItems.first(where: { $0.id == id }) else { return }
        statusSpinner.isHidden = false
        statusSpinner.startAnimation(nil)
        Task { await self.createReminder((id: String(id.dropFirst(4)), title: item.title,
                                          dt: item.dt, notes: item.notes, talker: item.talker)) }
    }

    @MainActor @objc func completePendingTodo(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "pendingId") as? String else { return }
        completeTodo(id: id)
    }

    @MainActor func completeTodo(id: String) {
        guard let item = pendingItems.first(where: { $0.id == id }) else { return }
        removePending(id: id)
        reportAgentOutcome(runId: item.runId, outcome: "todo_completed", note: "已完成待办：\(item.title)")
        if let c = convs[item.talker] {
            for i in c.todos.indices where c.todos[i].title == item.title { c.todos[i].done = true }
            saveSessionAnalysis(item.talker)
            if selectedTalker == item.talker, rightTab == .session { renderRight(c) }
        }
        renderRightCurrent()
        setStatus("已完成待办：\(item.title)", ok: true)
    }

    @MainActor func dismissPendingFromDashboard(id: String) {
        if let item = pendingItems.first(where: { $0.id == id }) {
            reportAgentOutcome(runId: item.runId, outcome: "dismissed", note: "已从待确认移除：\(item.title)")
        }
        removePending(id: id)
        renderRightCurrent()
    }

    @MainActor func deletePendingReminder(id: String, title: String, dt: String) {
        if let found = pendingItems.first(where: { $0.id == id || (id.isEmpty && $0.kind == "reminder" && $0.title == title && $0.dt == dt) }) {
            reportAgentOutcome(runId: found.runId, outcome: "dismissed", note: "已删除日历提醒：\(found.title)")
            removePending(id: found.id)
        }
        renderRightCurrent()
    }

    @MainActor @objc func dismissPendingItem(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "pendingId") as? String,
              let item = pendingItems.first(where: { $0.id == id }) else { return }
        reportAgentOutcome(runId: item.runId, outcome: "dismissed", note: "已忽略：\(item.title)")
        if item.kind == "reminder" {
            let rid = String(id.dropFirst(4))
            logReminder(["id": rid, "event": "dismissed", "outcome": "dismissed",
                         "title": item.title, "datetime": item.dt, "talker": item.talker])
        }
        removePending(id: id)
        renderRightCurrent()
    }

    @MainActor private func renderPendingRight() {
        func fullWidth(_ v: NSView) {
            rightStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: rightStack.widthAnchor, constant: -28).isActive = true
        }
        guard !pendingItems.isEmpty else {
            let empty = NSStackView()
            empty.orientation = .vertical
            empty.spacing = 8
            empty.edgeInsets = NSEdgeInsets(top: 28, left: 16, bottom: 20, right: 16)
            let icon = NSTextField(labelWithString: "✓")
            icon.font = .systemFont(ofSize: 26, weight: .medium)
            icon.textColor = NSColor(calibratedRed: 0x22/255, green: 0xa6/255, blue: 0x5a/255, alpha: 1)
            icon.alignment = .center
            let t1 = NSTextField(labelWithString: "暂无待确认事项")
            t1.font = .systemFont(ofSize: 14, weight: .semibold)
            t1.textColor = UI.text
            t1.alignment = .center
            let t2 = NSTextField(wrappingLabelWithString: "新消息自动分析出的回复建议、日程提醒和待办，都会汇总在这里等你确认。")
            t2.font = .systemFont(ofSize: 12)
            t2.textColor = UI.dim
            t2.alignment = .center
            empty.addArrangedSubview(icon)
            empty.addArrangedSubview(t1)
            empty.addArrangedSubview(t2)
            fullWidth(empty)
            for v in [icon, t1, t2] { v.widthAnchor.constraint(equalTo: empty.widthAnchor, constant: -32).isActive = true }
            return
        }

        let tip = NSTextField(labelWithString: "共 \(pendingItems.count) 项待处理，按时间从近到远排列")
        tip.font = .systemFont(ofSize: 11)
        tip.textColor = UI.dim
        fullWidth(tip)

        let sorted = pendingItems.sorted { $0.createdAt > $1.createdAt }
        for item in sorted {
            let card = NSStackView()
            var cardCons: [NSLayoutConstraint] = []
            func cardFull(_ v: NSView) {
                card.addArrangedSubview(v)
                cardCons.append(v.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -24))
            }
            card.orientation = .vertical
            card.spacing = 8
            card.wantsLayer = true
            card.layer?.backgroundColor = UI.card.cgColor
            card.layer?.cornerRadius = 12
            card.layer?.borderWidth = 1
            card.layer?.borderColor = UI.aicardBorder.cgColor
            card.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)

            // 顶行：类型徽标 + 会话名 + 时间
            let head = NSStackView()
            head.orientation = .horizontal
            head.spacing = 6
            head.alignment = .centerY
            let badgeBg: NSColor, badgeFg: NSColor, badgeText: String
            switch item.kind {
            case "reminder":
                badgeBg = NSColor(calibratedRed: 0xe9/255, green: 0xf9/255, blue: 0xf0/255, alpha: 1)
                badgeFg = NSColor(calibratedRed: 0x1e/255, green: 0x9e/255, blue: 0x55/255, alpha: 1)
                badgeText = "▦ 日程"
            case "todo":
                badgeBg = NSColor(calibratedRed: 0xff/255, green: 0xf5/255, blue: 0xe8/255, alpha: 1)
                badgeFg = NSColor(calibratedRed: 0xd4/255, green: 0x7a/255, blue: 0x0a/255, alpha: 1)
                badgeText = "☑ 待办"
            default:
                badgeBg = UI.pale
                badgeFg = UI.blue
                badgeText = "💬 回复"
            }
            let badge = NSTextField(labelWithString: " \(badgeText) ")
            badge.font = .systemFont(ofSize: 10, weight: .semibold)
            badge.textColor = badgeFg
            badge.wantsLayer = true
            badge.layer?.backgroundColor = badgeBg.cgColor
            badge.layer?.cornerRadius = 5
            let nameLab = NSTextField(labelWithString: item.talkerName)
            nameLab.font = .systemFont(ofSize: 12, weight: .semibold)
            nameLab.textColor = UI.text
            nameLab.lineBreakMode = .byTruncatingTail
            nameLab.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            let timeLab = NSTextField(labelWithString: fmt.string(from: item.createdAt))
            timeLab.font = .systemFont(ofSize: 10)
            timeLab.textColor = UI.dim
            timeLab.setContentHuggingPriority(.required, for: .horizontal)
            let sp = NSView()
            sp.setContentHuggingPriority(.init(1), for: .horizontal)
            head.addArrangedSubview(badge)
            head.addArrangedSubview(nameLab)
            head.addArrangedSubview(sp)
            head.addArrangedSubview(timeLab)
            cardFull(head)

            // 主文案（建议显示第一条，提醒/待办显示标题）
            let mainText = item.kind == "suggestion" ? (item.replies.first ?? item.title) : item.title
            let mainLab = NSTextField(wrappingLabelWithString: mainText)
            mainLab.font = .systemFont(ofSize: 13, weight: .semibold)
            mainLab.textColor = UI.text
            mainLab.maximumNumberOfLines = 3
            mainLab.lineBreakMode = .byTruncatingTail
            cardFull(mainLab)

            // 副文案：原消息 / 时间 / 负责人
            let subText: String
            if item.kind == "reminder" {
                subText = item.subtitle.isEmpty ? "◷ \(item.dt)" : "◷ \(item.dt)\n原消息：\(item.subtitle)"
            } else if item.kind == "todo" {
                subText = "负责人：\(item.owner) · 截止：\(item.due)"
            } else {
                subText = "原消息：\(item.subtitle)" + (item.replies.count > 1 ? "（另有 \(item.replies.count - 1) 条候选，可去会话查看）" : "")
            }
            let subLab = NSTextField(wrappingLabelWithString: subText)
            subLab.font = .systemFont(ofSize: 11)
            subLab.textColor = UI.dim
            subLab.maximumNumberOfLines = 2
            subLab.lineBreakMode = .byTruncatingTail
            cardFull(subLab)

            if item.kind == "suggestion" && item.sendStatus != "none" {
                let stText: String, stColor: NSColor
                switch item.sendStatus {
                case "sending": stText = "● 正在操作微信…"; stColor = UI.blue
                case "waiting": stText = "● 已填入微信，等待确认发送"; stColor = UI.warn
                case "sent":    stText = "✓ 发送完成"; stColor = UI.green
                default:        stText = "✕ \(item.sendNote)"; stColor = UI.red
                }
                let stLab = NSTextField(wrappingLabelWithString: stText)
                stLab.font = .systemFont(ofSize: 11, weight: .semibold)
                stLab.textColor = stColor
                cardFull(stLab)
            }

            // 底部操作行
            let btns = NSStackView()
            btns.orientation = .horizontal
            btns.spacing = 6
            btns.alignment = .centerY
            let okBtn: NSButton
            let goBtn = pendingSecondaryButton("去会话", action: #selector(gotoPendingTalker))
            let noBtn = pendingGhostButton("忽略", action: #selector(dismissPendingItem))
            switch item.kind {
            case "reminder":
                okBtn = pendingPrimaryButton("加入日历", action: #selector(addPendingToCalendar))
            case "todo":
                okBtn = pendingPrimaryButton("完成", action: #selector(completePendingTodo))
            default:
                if sendMode == .manual {
                    okBtn = pendingPrimaryButton("复制", action: #selector(copyPendingReply))
                } else {
                    switch item.sendStatus {
                    case "waiting":
                        okBtn = pendingPrimaryButton("去微信确认", action: #selector(openWeChatConfirm))
                    case "sent":
                        okBtn = pendingPrimaryButton("发送完成 ✓", action: #selector(openWeChatConfirm))
                        okBtn.layer?.backgroundColor = UI.green.cgColor
                        okBtn.isEnabled = false
                    case "sending":
                        okBtn = pendingPrimaryButton("处理中…", action: #selector(openWeChatConfirm))
                        okBtn.isEnabled = false
                    default:
                        okBtn = pendingPrimaryButton(sendMode == .auto ? "立即发送" : "填入微信", action: #selector(sendPendingReply))
                    }
                    let copyBtn = pendingSecondaryButton("复制", action: #selector(copyPendingReply))
                    objc_setAssociatedObject(copyBtn, "pendingId", item.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    btns.addArrangedSubview(copyBtn)
                }
            }
            for b in [okBtn, goBtn, noBtn] {
                objc_setAssociatedObject(b, "pendingId", item.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            }
            objc_setAssociatedObject(goBtn, "talker", item.talker, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            objc_setAssociatedObject(goBtn, "kind", item.kind, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            btns.addArrangedSubview(okBtn)
            btns.addArrangedSubview(goBtn)
            btns.addArrangedSubview(noBtn)
            cardFull(btns)
            fullWidth(card)
            cardCons.forEach { $0.isActive = true }
        }
    }

    // ---------- 右栏 ai-actions 快捷入口 ----------
    /// 原型 scrollIntoView + 边框闪高亮：把对应卡片边框染成提示色再还原
    @MainActor func flashCard(_ key: String) {
        guard let v = aiCards[key] else { return }
        let hl: NSColor
        switch key {
        case "cal", "reply":
            hl = NSColor(calibratedRed: 0x9b/255, green: 0xcf/255, blue: 0xff/255, alpha: 1)  // #9bcfff
        case "todo": hl = NSColor(calibratedRed: 0x9b/255, green: 0xd8/255, blue: 0xb2/255, alpha: 1)  // #9bd8b2
        default:     hl = NSColor(calibratedRed: 0xf2/255, green: 0xd2/255, blue: 0x8b/255, alpha: 1)  // #f2d28b
        }
        v.layer?.borderColor = hl.cgColor
        scrollRightToCard(key)
        wxOnMainAfter(1.6) { [weak self] in
            self?.aiCards[key]?.layer?.borderColor = UI.aicardBorder.cgColor
        }
    }
    @MainActor @objc func scheduleTapped() {
        flashCard("cal")
        extractSessionReminderTapped()
    }
    @MainActor @objc func extractSessionReminderTapped() {
        guard let talker = selectedTalker, let c = convs[talker] else { return }
        c.calLoaded = true
        flashCard("cal")
        Task { await self.extractReminder("", serverId: nil) }
    }
    @MainActor @objc func extractTodosTapped() {
        flashCard("todo")
        runTodoExtraction(text: nil)
    }
    @MainActor @objc func summarizeTapped() {
        flashCard("imp")
        runSummary(text: nil)
    }

    // ---------- 待办事项提取 / 重要消息总结 ----------
    @MainActor func runTodoExtraction(text: String?, serverId: Int64? = nil) {
        guard let talker = selectedTalker, let c = convs[talker], !c.todoLoading else {
            clearMsgActionLoading(serverId)
            return
        }
        c.todoLoading = true
        renderRight(c)
        scrollRightToCard("todo")
        beginActivity("正在生成「\(talkerDisplayName(talker))」的待办…")
        var body: [String: Any] = ["contact": talker]
        if let text, !text.isEmpty { body["text"] = text }
        if let serverId { body["server_id"] = serverId }
        Task {
            let j = await Bridge.post("/api/extract_todos", body, timeout: 105)
            await wxMainAwait {
                c.todoLoading = false
                self.clearMsgActionLoading(serverId)
                guard let j, let rawItems = j["items"] as? [[String: Any]] else {
                    self.endActivity("待办提取失败：" + (j?["error"] as? String ?? "网络或解析错误"), ok: false)
                    if self.selectedTalker == talker { self.renderRight(c) }
                    return
                }
                self.applyTodos(rawItems, talker: talker, scroll: true)
            }
        }
    }

    @MainActor func applyTodos(_ rawItems: [[String: Any]], talker: String, scroll: Bool, runId: String? = nil) {
        guard let c = convs[talker] else { return }
        c.todoLoading = false
        // 完成状态按归一化标题从旧卡继承（update 场景按 target 继承）
        var doneByKey: [String: Bool] = [:]
        for old in c.todos { doneByKey[dedupeKey(old.title)] = old.done }
        var seenKeys = Set<String>()
        var built: [(item: TodoItem, op: String, target: String)] = []
        for it in rawItems {
            let title = it["title"] as? String ?? ""
            guard !title.isEmpty else { continue }
            let key = dedupeKey(title)
            guard !seenKeys.contains(key) else { continue }   // 同一批结果内同标题去重
            seenKeys.insert(key)
            var op = (it["op"] as? String ?? "insert").lowercased()
            if !["insert", "update", "skip"].contains(op) { op = "insert" }
            let target = (it["target"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            var done = doneByKey[key] ?? false
            if op == "update" && !target.isEmpty {
                done = doneByKey[dedupeKey(target)] ?? done
            }
            built.append((TodoItem(title: title,
                                   owner: it["owner"] as? String ?? "我",
                                   due: it["due"] as? String ?? "未明确",
                                   priority: it["priority"] as? String ?? "中",
                                   source: it["source"] as? String ?? "",
                                   done: done), op, target))
        }
        c.todos = built.map { $0.item }
        c.todoLoaded = true
        // 待确认页按 op 应用：skip 不再进入；update 移除被替代的旧项后加新项
        var existingKeys = Set(pendingItems.filter { $0.kind == "todo" && $0.talker == talker }.map { dedupeKey($0.title) })
        var pendingChanged = false
        for (item, op, target) in built where !item.done {
            if op == "skip" { continue }
            if op == "update" && !target.isEmpty {
                let tKey = dedupeKey(target)
                let before = pendingItems.count
                pendingItems.removeAll { $0.kind == "todo" && $0.talker == talker && dedupeKey($0.title) == tKey }
                if pendingItems.count != before {
                    pendingChanged = true
                    existingKeys.remove(tKey)
                }
            }
            if !existingKeys.contains(dedupeKey(item.title)) {
                pendingItems.append(PendingItem.todo(talker: talker, name: talkerDisplayName(talker),
                                                     title: item.title, owner: item.owner, due: item.due,
                                                     source: item.source, runId: runId))
                existingKeys.insert(dedupeKey(item.title))
                pendingChanged = true
            }
        }
        if pendingChanged {
            savePendingItems()
            updateRightTabUI()
            if rightTab == .pending { renderRightCurrent() }
        }
        saveSessionAnalysis(talker)
        pushExistingItems(talker: talker)
        endActivity("「\(talkerDisplayName(talker))」的待办已更新（共 \(c.todos.count) 项）", ok: true)
        if selectedTalker == talker {
            renderRight(c)
            if scroll { scrollRightToCard("todo") }
        }
    }

    @MainActor func runSummary(text: String?, serverId: Int64? = nil) {
        guard let talker = selectedTalker, let c = convs[talker], !c.summaryLoading else {
            clearMsgActionLoading(serverId)
            return
        }
        c.summaryLoading = true
        renderRight(c)
        scrollRightToCard("imp")
        beginActivity("正在总结「\(talkerDisplayName(talker))」的重要消息…")
        var body: [String: Any] = ["contact": talker]
        if let text, !text.isEmpty { body["text"] = text }
        if let serverId { body["server_id"] = serverId }
        Task {
            let j = await Bridge.post("/api/summarize_important", body, timeout: 105)
            await wxMainAwait {
                c.summaryLoading = false
                self.clearMsgActionLoading(serverId)
                guard let j, j["highlights"] is [String] else {
                    self.endActivity("重要消息总结失败：" + (j?["error"] as? String ?? "网络或解析错误"), ok: false)
                    if self.selectedTalker == talker { self.renderRight(c) }
                    return
                }
                self.applySummary(j, talker: talker, scroll: true)
            }
        }
    }

    @MainActor func applySummary(_ j: [String: Any], talker: String, scroll: Bool) {
        guard let c = convs[talker], let highlights = j["highlights"] as? [String] else { return }
        c.summaryLoading = false
        c.summary = ImportantSummary(
            highlights: highlights,
            attention: j["attention"] as? [String] ?? [],
            deadline: j["deadline"] as? String ?? "",
            messageCount: j["message_count"] as? Int ?? 0,
            updatedAt: Date())
        endActivity("「\(talkerDisplayName(talker))」的重要消息总结已更新", ok: true)
        if selectedTalker == talker {
            renderRight(c)
            if scroll { scrollRightToCard("imp") }
        }
        saveSessionAnalysis(talker)
    }

    @MainActor func scrollRightToCard(_ key: String) {
        guard let card = aiCards[key] else { return }
        rightStack.layoutSubtreeIfNeeded()
        rightScroll.layoutSubtreeIfNeeded()
        let clipH = rightScroll.contentView.bounds.height
        let maxY = max(0, rightStack.bounds.height - clipH)
        let y = card.convert(NSPoint.zero, to: rightStack).y
        let targetY = min(maxY, max(0, y - 8))
        rightScroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        rightScroll.reflectScrolledClipView(rightScroll.contentView)
        // 等 renderRight 后的布局周期稳定再校准一次（同样钳制在内容范围内，防止弹性越界留白）
        DispatchQueue.main.async { [weak self] in
            guard let self, let card = self.aiCards[key] else { return }
            self.rightStack.layoutSubtreeIfNeeded()
            let clipH2 = self.rightScroll.contentView.bounds.height
            let maxY2 = max(0, self.rightStack.bounds.height - clipH2)
            let y2 = card.convert(NSPoint.zero, to: self.rightStack).y
            self.rightScroll.contentView.scroll(to: NSPoint(x: 0, y: min(maxY2, max(0, y2 - 8))))
            self.rightScroll.reflectScrolledClipView(self.rightScroll.contentView)
        }
    }

    // ---------- 中栏单条消息 loading（保持当前滚动位置） ----------
    @MainActor func refreshMiddleKeepingScroll(_ c: ConvState) {
        let y = msgScroll.contentView.bounds.origin.y
        renderMiddle(c, scrollToBottom: false)
        msgScroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        msgScroll.reflectScrolledClipView(msgScroll.contentView)
    }

    @MainActor func setMsgActionLoading(_ sid: Int64?, kind: String) {
        guard let sid else { return }
        msgActionLoading = (sid, kind)
        if let t = selectedTalker, let c = convs[t] { refreshMiddleKeepingScroll(c) }
        _ = wxOnMainAfter(90) { [weak self] in self?.clearMsgActionLoading(sid) }
    }

    @MainActor func clearMsgActionLoading(_ sid: Int64?) {
        guard let sid, msgActionLoading?.serverId == sid else { return }
        msgActionLoading = nil
        if let t = selectedTalker, let c = convs[t] { refreshMiddleKeepingScroll(c) }
    }

    @MainActor @objc func toggleTodo(_ sender: NSButton) {
        guard let talker = objc_getAssociatedObject(sender, "talker") as? String,
              let idx = objc_getAssociatedObject(sender, "index") as? Int,
              let c = convs[talker], c.todos.indices.contains(idx) else { return }
        c.todos[idx].done.toggle()
        if c.todos[idx].done {
            pendingItems.removeAll { $0.id == "todo:\(talker):\(c.todos[idx].title)" }
            savePendingItems()
            updateRightTabUI()
        }
        saveSessionAnalysis(talker)
        pushExistingItems(talker: talker)
        if selectedTalker == talker { renderRight(c) }
    }

    // ---------- 消息 ••• 操作菜单（原型 .msg-actions） ----------
    @MainActor @objc func msgTriggerTapped(_ sender: NSButton) {
        guard let menu = objc_getAssociatedObject(sender, "menu") as? NSStackView else { return }
        let opening = menu.superview == nil
        closeOpenMsgMenu()
        guard opening else { return }
        // 挂到中栏公共容器 chatCard：zPosition 只影响绘制不影响 hitTest，
        // 溢出单条消息 col.bounds 的菜单在 AppKit 下会点击穿透，挂公共祖先才能正常接收点击。
        // 定位不能用跨 NSScrollView/NSClipView 的 AutoLayout 约束——AutoLayout 不含
        // NSClipView.bounds.origin 滚动偏移，滚动后菜单会被算到可视区外；改用 convert 取真实可见坐标。
        menu.isHidden = false
        chatCard.addSubview(menu)
        positionMenu(menu, relativeTo: sender)
        sender.layer?.borderColor = NSColor(srgbRed: 0x9b/255, green: 0xca/255, blue: 0xff/255, alpha: 1).cgColor
        sender.layer?.backgroundColor = NSColor(srgbRed: 0xf1/255, green: 0xf8/255, blue: 0xff/255, alpha: 1).cgColor
        sender.contentTintColor = UI.blue
        openMenu = menu
        openTrigger = sender
    }

    /// 按触发钮真实可见坐标摆放菜单，宽度超界时向左收敛，下方空间不足时向上弹出。
    @MainActor private func positionMenu(_ menu: NSStackView, relativeTo sender: NSButton) {
        chatCard.layoutSubtreeIfNeeded()
        var size = menu.fittingSize
        let isVertical = menu.orientation == .vertical
        if size.width <= 0 || size.height <= 0 {
            let row = menu.arrangedSubviews.first as? NSStackView
            let n = CGFloat(row?.arrangedSubviews.count ?? 1)
            let rowWidth = n * 48 + max(0, n - 1) * 3 + 8
            size = NSSize(width: max(rowWidth, isVertical ? 286 : 0), height: 51)
        }
        let anchor = sender.convert(sender.bounds, to: chatCard)
        let margin: CGFloat = 12
        let maxX = max(margin, chatCard.bounds.width - size.width - margin)
        let x = max(margin, min(anchor.maxX - size.width, maxX))
        var y = anchor.minY - size.height - 6
        if y < margin {   // 下方空间不足时向上弹出
            y = min(anchor.maxY + 6, max(margin, chatCard.bounds.height - size.height - margin))
        }
        menu.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 收起当前展开的消息操作菜单（滚动、点菜单项、切会话时调用）
    @MainActor func closeOpenMsgMenu() {
        guard let menu = openMenu, let trigger = openTrigger else { return }
        menu.removeFromSuperview()
        menu.isHidden = true
        trigger.isHidden = true
        trigger.layer?.borderColor = NSColor(srgbRed: 0xdf/255, green: 0xe7/255, blue: 0xef/255, alpha: 1).cgColor
        trigger.layer?.backgroundColor = NSColor.white.cgColor
        trigger.contentTintColor = NSColor(srgbRed: 0x53/255, green: 0x65/255, blue: 0x79/255, alpha: 1)
        openMenu = nil
        openTrigger = nil
    }

    @MainActor @objc func msgActionTapped(_ g: NSClickGestureRecognizer) {
        guard let item = g.view,
              let kind = objc_getAssociatedObject(item, "kind") as? String else { return }
        let body = (objc_getAssociatedObject(item, "body") as? String) ?? ""
        let sid = (objc_getAssociatedObject(item, "serverId") as? NSNumber)?.int64Value
        closeOpenMsgMenu()
        if ["reply", "imp"].contains(kind) {
            setMsgActionLoading(sid, kind: kind)
        }
        switch kind {
        case "reply": regenerateSuggestions(sourceText: body)
        case "schedule": Task { await self.extractReminder(body, serverId: sid) }
        case "todo":
            flashCard("todo")
            runTodoExtraction(text: body, serverId: sid)
        case "open_media":
            guard let sid, let talker = objc_getAssociatedObject(item, "talker") as? String else { return }
            let fileTitle = objc_getAssociatedObject(item, "fileTitle") as? String
            openMedia(serverId: sid, talker: talker, fileTitle: fileTitle)
        case "open_link":
            if let urlStr = objc_getAssociatedObject(item, "shareUrl") as? String,
               let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }
        case "copy_share":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(body, forType: .string)
            setStatus("已复制卡片文案", ok: true)
        case "media_summary":
            guard let sid, let talker = objc_getAssociatedObject(item, "talker") as? String else { return }
            let fileTitle = objc_getAssociatedObject(item, "fileTitle") as? String
            let isImage = (objc_getAssociatedObject(item, "isImage") as? NSNumber)?.boolValue ?? false
            MediaSummaryWindowController.shared.show(serverId: sid, talker: talker, fileTitle: fileTitle, isImage: isImage)
        default:
            flashCard("imp")
            runSummary(text: body, serverId: sid)
        }
    }

    /// 从 ••• 菜单打开对方发来的图片原图或文件原件（自己发出的无本地原件，不提供入口）
    @MainActor func openMedia(serverId: Int64, talker: String, fileTitle: String?) {
        guard let url = mediaURL(serverId: serverId, talker: talker) else {
            setStatus("媒体地址无效", ok: false)
            return
        }
        if let fileTitle {
            let rawTitle = fileTitle.isEmpty ? "未命名文件" : fileTitle
            let safeTitle = rawTitle.replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("OhMyWx/Files", isDirectory: true)
            let destination = folder.appendingPathComponent("\(serverId)-\(safeTitle)")
            if FileManager.default.fileExists(atPath: destination.path) {
                if !NSWorkspace.shared.open(destination) { setStatus("无法打开文件", ok: false) }
                return
            }
            setStatus("正在读取文件…", ok: false)
            Task {
                do {
                    let (data, response) = try await URLSession.shared.data(from: url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
                        throw NSError(domain: "OhMyWxMedia", code: 1)
                    }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    enforceFilesCacheLimit(folder)
                    try data.write(to: destination, options: .atomic)
                    await wxMainAwait {
                        self.setStatus("已读取文件，正在打开…", ok: true)
                        if !NSWorkspace.shared.open(destination) { self.setStatus("无法打开文件", ok: false) }
                    }
                } catch {
                    await wxMainAwait { self.setStatus("文件打开失败（原件可能已过期）", ok: false) }
                }
            }
        } else {
            if let cached = IMAGE_CACHE.object(forKey: url.absoluteString as NSString) {
                ImagePreviewWindowController.shared.show(cached)
                return
            }
            setStatus("正在读取原图…", ok: false)
            Task {
                guard let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let image = NSImage(data: data) else {
                    await wxMainAwait { self.setStatus("原图暂不可用", ok: false) }
                    return
                }
                IMAGE_CACHE.setObject(image, forKey: url.absoluteString as NSString)
                await wxMainAwait {
                    self.setStatus("已打开原图", ok: true)
                    ImagePreviewWindowController.shared.show(image)
                }
            }
        }
    }

    @MainActor func shouldShowSuggestLoading(talker: String, talkerName: String, msgs: [LiveMessage]) -> Bool {
        guard autoMode, autoSuggestReplies, isFriendOrGroup(talker), talker != "filehelper" else { return false }
        guard msgs.contains(where: { !$0.outgoing }) else { return false }
        if talker.hasSuffix("@chatroom") {
            guard autoSuggestGroups else { return false }
            if !suggestGroupKeywords.isEmpty {
                let hit = suggestGroupKeywords.contains { talkerName.localizedCaseInsensitiveContains($0) }
                if !hit { return false }
            }
            if suggestGroupAtOnly {
                let atMe = msgs.contains { m in
                    guard !m.outgoing else { return false }
                    if !selfWxid.isEmpty, m.text.contains(selfWxid) { return true }
                    if !selfNickName.isEmpty, m.text.contains("@" + selfNickName) { return true }
                    return false
                }
                if !atMe { return false }
            }
            return true
        }
        guard autoFriends else { return false }
        if let allowed = friendLabelScopeDecision(talker: talker) { return allowed }
        // 标签尚未加载完成：先弹加载态并触发拉取，未命中时后端会立即广播 auto_skipped 收起
        return true
    }

    /// 本地预判好友标签范围：true=命中或不限标签；false=标签已加载且无任何 Agent 命中；nil=标签未加载
    @MainActor func friendLabelScopeDecision(talker: String) -> Bool? {
        guard suggestFriendLabelSets.contains(where: { !$0.isEmpty }) else { return true }
        if convs[talker] == nil { loadContactLabels() }
        guard let labels = convs[talker]?.labels else {
            loadContactLabels()
            return nil
        }
        return suggestFriendLabelSets.contains { req in
            req.isEmpty || !Set(req).isDisjoint(with: Set(labels))
        }
    }

    /// 配置变更后清理已超出群关键字或好友标签范围且未在发送中的旧建议，避免残留误导
    @MainActor func pruneOutOfScopeSuggestions() {
        var changed = false
        for (talker, c) in convs {
            let outOfScope: Bool
            if talker.hasSuffix("@chatroom") {
                outOfScope = !(autoSuggestGroups && (suggestGroupKeywords.isEmpty
                    || suggestGroupKeywords.contains { c.name.localizedCaseInsensitiveContains($0) }))
            } else {
                outOfScope = friendLabelScopeDecision(talker: talker) == false
            }
            guard outOfScope, !c.suggestions.isEmpty,
                  c.sendStatus != "sending", c.sendStatus != "waiting" else { continue }
            c.suggestions = []
            c.suggestionSource = nil
            if suggestLoadingFor == talker { stopSuggestLoading(for: talker) }
            pendingItems.removeAll { $0.id == "sug:\(talker)" }
            changed = true
            if selectedTalker == talker { renderRightCurrent() }
        }
        if changed {
            savePendingItems()
            updateRightTabUI()
        }
    }

    // ---------- 建议生成中的加载动效（右栏内） ----------
    @MainActor func showSuggestLoading(for talker: String) {
        if suggestLoadingFor != talker {
            beginActivity("正在生成「\(talkerDisplayName(talker))」的自动回复…")
        }
        ActivityCenter.shared.upsert(id: "suggest:\(talker)", kind: "suggest",
                                     title: "正在生成「\(talkerDisplayName(talker))」的回复", talker: talker)
        suggestLoadingFor = talker
        loadingTimer?.invalidate()
        loadingTimer = Timer.scheduledTimer(withTimeInterval: 75, repeats: false) { [weak self] _ in
            wxOnMain {
                guard let self, self.suggestLoadingFor == talker else { return }
                self.suggestLoadingFor = nil
                self.endActivity("「\(self.talkerDisplayName(talker))」的回复生成超时", ok: false)
                if self.selectedTalker == talker, let c = self.convs[talker] { self.renderRight(c) }
            }
        }
        if selectedTalker == talker, let c = convs[talker] {
            renderRight(c)
            scrollRightToCard("reply")
        }
    }

    @MainActor private func sidFromLoading() -> Int64? { msgActionLoading?.serverId }

    @MainActor func stopSuggestLoading() {
        if let t = suggestLoadingFor { ActivityCenter.shared.finish(id: "suggest:\(t)") }
        if suggestLoadingFor != nil { endActivity() }
        loadingTimer?.invalidate()
        loadingTimer = nil
        suggestLoadingFor = nil
    }

    @MainActor func stopSuggestLoading(for talker: String) {
        ActivityCenter.shared.finish(id: "suggest:\(talker)")
        if suggestLoadingFor == talker {
            endActivity("已停止「\(talkerDisplayName(talker))」的回复生成", ok: false)
            loadingTimer?.invalidate()
            loadingTimer = nil
            suggestLoadingFor = nil
            if selectedTalker == talker, let c = convs[talker] { renderRight(c) }
        }
    }

    // ---------- 建议回复到达 ----------
    @MainActor func showSuggestions(_ items: [[String: String]], talker: String, source: SuggestionSource? = nil, runId: String? = nil) {
        ActivityCenter.shared.finish(id: "suggest:\(talker)")
        if suggestLoadingFor == talker {
            suggestLoadingFor = nil
            loadingTimer?.invalidate()
            loadingTimer = nil
            endActivity("已生成「\(talkerDisplayName(talker))」的回复建议", ok: true)
        }
        guard let c = convs[talker] else { return }
        c.suggestions = items
        if let source { c.suggestionSource = source }
        if let runId { c.suggestionRunId = runId }
        upsertPendingSuggestion(talker: talker,
                                replies: items.compactMap { $0["reply"] }.filter { !$0.isEmpty },
                                sourceText: source?.text ?? c.suggestionSource?.text ?? "",
                                runId: runId)
        saveSessionAnalysis(talker)
        if selectedTalker == talker {
            renderRight(c)
            scrollRightToCard("reply")
        }
        if sendMode != .manual, let first = items.first?["reply"], !first.isEmpty {
            performSend(talker: talker, reply: first, mode: sendMode)
        }
    }

    @MainActor @objc func editSuggestion(_ sender: NSButton) {
        guard let talker = objc_getAssociatedObject(sender, "talker") as? String,
              let number = objc_getAssociatedObject(sender, "index") as? NSNumber,
              let c = convs[talker], c.suggestions.indices.contains(number.intValue) else { return }
        let index = number.intValue
        let original = c.suggestions[index]["reply"] ?? ""

        let alert = NSAlert()
        alert.messageText = "编辑建议回复"
        alert.informativeText = "修改保存后可复制，再粘贴到微信发送。"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let editor = NSTextView(frame: scroll.bounds)
        editor.isRichText = false
        editor.font = .systemFont(ofSize: 13)
        editor.autoresizingMask = [.width, .height]
        editor.string = original
        scroll.documentView = editor
        alert.accessoryView = scroll
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let edited = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty else {
            setStatus("建议内容不能为空", ok: false)
            return
        }
        // 弹窗期间若收到新一批建议，不覆盖新数据
        guard c.suggestions.indices.contains(index), c.suggestions[index]["reply"] == original else {
            setStatus("建议已更新，请重新编辑最新内容", ok: false)
            return
        }
        c.suggestions[index]["reply"] = edited
        if index == 0, let pi = pendingItems.firstIndex(where: { $0.id == "sug:\(talker)" }),
           !pendingItems[pi].replies.isEmpty {
            pendingItems[pi].replies[0] = edited
            pendingItems[pi].sendStatus = "none"
            pendingItems[pi].sendNote = ""
            c.sendStatus = "none"
            c.sendNote = ""
            savePendingItems()
        }
        saveSessionAnalysis(talker)
        if selectedTalker == talker { renderRight(c) }
        setStatus("建议已编辑，可复制或填入微信发送 ✓", ok: true)
    }

    @MainActor @objc func copySuggestionButton(_ sender: NSButton) {
        copySuggestionReply(from: sender)
    }

    /// 预演/自动模式：手动对某条候选执行「填入微信」或「重试发送」
    @MainActor @objc func sendSuggestionButton(_ sender: NSButton) {
        guard let talker = objc_getAssociatedObject(sender, "talker") as? String,
              let reply = objc_getAssociatedObject(sender, "reply") as? String, !reply.isEmpty else { return }
        performSend(talker: talker, reply: reply, mode: sendMode)
    }

    @MainActor @objc func openWeChatConfirm() {
        _ = Task { _ = await runCapture("/usr/bin/open", ["-a", "WeChat"]) }
        setStatus("已切换到微信，请核对草稿后点击发送", ok: true)
    }

    /// 待确认页：对指定会话的建议执行填入/发送
    @MainActor @objc func sendPendingReply(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "pendingId") as? String,
              let item = pendingItems.first(where: { $0.id == id }),
              let reply = item.replies.first, !reply.isEmpty else { return }
        performSend(talker: item.talker, reply: reply, mode: sendMode)
    }

    /// NSButton 直接绑定复制动作，reply 随建议卡一起重建。
    @MainActor private func copySuggestionReply(from view: NSView) {
        guard let reply = objc_getAssociatedObject(view, "reply") as? String, !reply.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        setStatus("已复制建议，可粘贴到微信发送 ✓", ok: true)
    }

    /// 「换一批」：手动重新生成建议（bridge /api/suggest）
    @MainActor @objc func regenSuggestions() { regenerateSuggestions(sourceText: nil) }

    @MainActor func regenerateSuggestions(sourceText: String?, instruction: String? = nil, prevReplies: [String] = []) {
        guard let talker = selectedTalker, convs[talker] != nil else {
            clearMsgActionLoading(sidFromLoading())
            return
        }
        flashCard("reply")
        showSuggestLoading(for: talker)
        setStatus(instruction == nil ? "正在生成建议回复…" : "正在按补充要求改写建议…", ok: false)
        let sid = sidFromLoading()
        Task {
            var components = URLComponents(string: ASST_BASE + "/api/suggest")
            var query = [URLQueryItem(name: "contact", value: talker)]
            if let sourceText, !sourceText.isEmpty {
                query.append(URLQueryItem(name: "source_text", value: sourceText))
            }
            if let instruction, !instruction.isEmpty {
                query.append(URLQueryItem(name: "instruction", value: instruction))
                if !prevReplies.isEmpty {
                    query.append(URLQueryItem(name: "prev_replies", value: prevReplies.joined(separator: "\n")))
                }
            }
            components?.queryItems = query
            guard let url = components?.url else { return }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    await wxMainAwait {
                        self.stopSuggestLoading()
                        self.clearMsgActionLoading(sid)
                        self.setStatus("生成失败：服务返回了无法识别的数据", ok: false)
                    }
                    return
                }
                if let err = j["error"] as? String, !err.isEmpty {
                    await wxMainAwait {
                        self.stopSuggestLoading()
                        self.clearMsgActionLoading(sid)
                        self.setStatus(err, ok: false)
                    }
                    return
                }
                guard let items = j["items"] as? [[String: Any]] else {
                    await wxMainAwait {
                        self.stopSuggestLoading()
                        self.clearMsgActionLoading(sid)
                        self.setStatus("生成失败：响应中没有建议内容", ok: false)
                    }
                    return
                }
                let mapped = items.map {
                    ["reply": $0["reply"] as? String ?? "", "reason": $0["reason"] as? String ?? ""]
                }
                let source = suggestionSourceFromJSON(j["source_message"] as? [String: Any])
                let filtered = (j["filtered"] as? Bool) ?? false
                let filterReason = j["filter_reason"] as? String ?? ""
                await wxMainAwait {
                    self.clearMsgActionLoading(sid)
                    if filtered {
                        self.showSuggestions([], talker: talker, source: source)
                        self.setStatus(filterReason.isEmpty ? "建议已按词表拦截" : filterReason, ok: false)
                    } else {
                        self.showSuggestions(mapped, talker: talker, source: source)
                        if instruction != nil {
                            self.setStatus("已按补充要求重新生成 \(mapped.count) 条建议", ok: true)
                        }
                    }
                }
            } catch {
                await wxMainAwait {
                    self.stopSuggestLoading()
                    self.clearMsgActionLoading(sid)
                    self.setStatus("生成失败：" + error.localizedDescription, ok: false)
                }
            }
        }
    }

    // ---------- 提取时间提醒 → Apple 日历 ----------
    @MainActor func remindDone(_ s: String, ok: Bool) {
        calReminderLoading = false
        clearMsgActionLoading(sidFromLoading())
        if let t = selectedTalker, let c = convs[t] { renderRight(c) }
        endActivity(s, ok: ok)
    }

    @MainActor func extractReminder(_ text: String, serverId: Int64? = nil) async {
        calReminderLoading = true
        if let t = selectedTalker, let c = convs[t] {
            if text.isEmpty {
                c.calLoaded = true
                saveSessionAnalysis(c.talker)
            }
            renderRight(c)
        }
        flashCard("cal")
        if let t = selectedTalker {
            beginActivity("正在生成「\(talkerDisplayName(t))」的日历提醒…")
        } else {
            beginActivity("正在解析提醒…")
        }
        var components = URLComponents(string: ASST_BASE + "/api/extract_reminder")
        var query: [URLQueryItem] = []
        if !text.isEmpty { query.append(URLQueryItem(name: "text", value: text)) }
        if let talker = selectedTalker { query.append(URLQueryItem(name: "contact", value: talker)) }
        if let serverId { query.append(URLQueryItem(name: "server_id", value: String(serverId))) }
        components?.queryItems = query
        guard let url = components?.url else {
            remindDone("参数错误", ok: false)
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                remindDone("响应解析失败", ok: false)
                return
            }
            if j["found"] as? Bool != true {
                remindDone("未识别到时间提醒", ok: false)
                return
            }
            let title = j["title"] as? String ?? ""
            let dt = j["datetime"] as? String ?? ""
            let notes = j["notes"] as? String ?? ""
            let id = UUID().uuidString.prefix(8).description
            let sourceText = text.isEmpty ? notes : text
            addPendingReminder(id: id, title: title, dt: dt, notes: notes,
                               talker: selectedTalker ?? "", source: sourceText)
            // 落盘：首行带消息原文，后续 written/dismissed 行靠 id 关联
            logReminder(["id": id, "event": "extracted", "outcome": "pending",
                         "title": title, "datetime": dt, "notes": notes,
                         "talker": selectedTalker ?? "", "source": sourceText])
            remindDone("已解析提醒，请在右栏确认", ok: true)
            if let t = selectedTalker, let c = convs[t] { renderRight(c) }
        } catch {
            remindDone("解析失败: \(error.localizedDescription)", ok: false)
        }
    }

    @MainActor @objc func confirmReminder(_ sender: NSButton) {
        let pr: (id: String, title: String, dt: String, notes: String, talker: String)?
        if let pid = objc_getAssociatedObject(sender, "pendingId") as? String,
           let item = pendingItems.first(where: { $0.id == pid }) {
            pr = (id: String(pid.dropFirst(4)), title: item.title, dt: item.dt, notes: item.notes, talker: item.talker)
        } else {
            pr = pendingReminder
        }
        guard let pr else { return }
        beginActivity("正在写入日历提醒「\(pr.title)」…")
        Task { await self.createReminder(pr) }
    }

    @MainActor @objc func cancelReminder(_ sender: NSButton) {
        let pr: (id: String, title: String, dt: String, notes: String, talker: String)?
        if let pid = objc_getAssociatedObject(sender, "pendingId") as? String,
           let item = pendingItems.first(where: { $0.id == pid }) {
            pr = (id: String(pid.dropFirst(4)), title: item.title, dt: item.dt, notes: item.notes, talker: item.talker)
        } else {
            pr = pendingReminder
        }
        guard let pr else { return }
        logReminder(["id": pr.id, "event": "dismissed", "outcome": "dismissed",
                     "title": pr.title, "datetime": pr.dt, "talker": pr.talker])
        if let pid = objc_getAssociatedObject(sender, "pendingId") as? String,
           let item = pendingItems.first(where: { $0.id == pid }) {
            reportAgentOutcome(runId: item.runId, outcome: "calendar_dismissed", note: "已取消提醒：\(pr.title)")
        }
        removePending(id: "rem:\(pr.id)")
        if let t = selectedTalker, let c = convs[t] { renderRight(c) }
        setStatus("已取消提醒", ok: false)
    }

    @MainActor func createReminder(_ pr: (id: String, title: String, dt: String, notes: String, talker: String)) async {
        do {
            var req = URLRequest(url: URL(string: ASST_BASE + "/api/calendar")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "title": pr.title, "datetime": pr.dt, "notes": pr.notes])
            let (d2, _) = try await URLSession.shared.data(for: req)
            if let j2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any],
               j2["ok"] as? Bool == true {
                logReminder(["id": pr.id, "event": "written", "outcome": "written",
                             "title": pr.title, "datetime": pr.dt, "talker": pr.talker,
                             "calendar": j2["calendar"] as? String ?? ""])
                if pendingReminder?.id == pr.id {
                    pendingReminder = nil
                }
                let remRunId = pendingItems.first(where: { $0.id == "rem:\(pr.id)" })?.runId
                reportAgentOutcome(runId: remRunId, outcome: "calendar_added",
                                   note: "已写入日历「\(j2["calendar"] as? String ?? "")」：\(pr.title)")
                removePending(id: "rem:\(pr.id)")
                remindDone("已写入日历 ✓", ok: true)
                if !pr.talker.isEmpty, let c = convs[pr.talker], selectedTalker == pr.talker {
                    renderRight(c)
                } else {
                    renderRightCurrent()
                }
                onCalendarResult?(true, "已写入日历 ✓")
            } else {
                // 写入失败不记 outcome：记录保持 pending（既没写进日历也没被放弃），用户可重试
                remindDone("日历写入失败", ok: false)
                onCalendarResult?(false, "日历写入失败，请检查日历权限")
            }
        } catch {
            remindDone("日历写入失败: \(error.localizedDescription)", ok: false)
            onCalendarResult?(false, "日历写入失败: \(error.localizedDescription)")
        }
    }
}

/// 提醒结果落盘：每条提醒一个记录，outcome 随决策更新（pending → written / dismissed）。
/// 用 JSON 数组而非 JSONL：用户要直接翻看「这条是写进日历了还是放弃了」，
/// 记录级 outcome 字段比按 id 折叠多行事件直观。单实例写入，tmp+rename 原子替换。
let REMINDER_LOG = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("OhMyWx/reminders.json")

func logReminder(_ rec: [String: Any]) {
    let url = REMINDER_LOG
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var records: [[String: Any]] = []
    if let data = try? Data(contentsOf: url),
       let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
        records = existing
    }
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let now = df.string(from: Date())
    var r = rec
    r["ts"] = now
    if let idx = records.firstIndex(where: { ($0["id"] as? String) == (rec["id"] as? String) }) {
        // 已存在：更新 outcome 与决策时间，保留首次提取信息
        var merged = records[idx]
        for (k, v) in r where k != "ts" { merged[k] = v }
        merged["decided_ts"] = now
        records[idx] = merged
    } else {
        r["outcome"] = r["outcome"] as? String ?? "pending"
        records.append(r)
    }
    if records.count > 200 { records = Array(records.suffix(200)) }   // 只保留最近 200 条
    guard let data = try? JSONSerialization.data(withJSONObject: records,
                                                 options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
    try? data.write(to: url, options: .atomic)   // 原子写：不会留下半截文件
}

/// 业务删除：从 reminders.json 中移除已确认删除的提醒记录（原子重写 JSON，不调用系统删除命令）。
func deleteReminderLog(id: String? = nil, title: String? = nil, dt: String? = nil) {
    let url = REMINDER_LOG
    guard let data = try? Data(contentsOf: url),
          let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
    let kept = existing.filter { rec in
        if let id, !id.isEmpty, (rec["id"] as? String) == id { return false }
        if let title, let dt,
           (rec["title"] as? String) == title, (rec["datetime"] as? String) == dt { return false }
        return true
    }
    guard kept.count != existing.count,
          let out = try? JSONSerialization.data(withJSONObject: kept,
                                                options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
    try? out.write(to: url, options: .atomic)
}

func liveMessageFrom(_ m: [String: Any], talker: String, tname: String) -> LiveMessage? {
    let ts: TimeInterval
    if let n = m["create_time"] as? Double { ts = n }
    else if let n = m["create_time"] as? Int { ts = TimeInterval(n) }
    else { return nil }
    let type = m["msg_type"] as? Int ?? 1
    // 系统消息（10000）：snippet 带 "[system] " 前缀、真实内容在 content.System（撤回提示等）。
    // 取原文而不是 snippet，否则气泡和左栏预览只能显示泛标签「[系统消息]」。
    let text: String
    if type == 10000 {
        let sys = ((m["content"] as? [String: Any])?["System"] as? String) ?? ""
        let snip = (m["snippet"] as? String) ?? ""
        let raw = sys.isEmpty ? snip.replacingOccurrences(of: "[system] ", with: "") : sys
        text = SysmsgTemplate.parse(raw) ?? (raw.isEmpty ? "[系统消息]" : raw)
    } else if type == 42 {
        let rawXml = ((m["content"] as? [String: Any])?.values.compactMap { $0 as? String }.first { $0.contains("<msg") })
            ?? ((m["snippet"] as? String) ?? "")
        text = ContactCard(xml: rawXml)?.summary ?? (TYPE_LABEL[42] ?? "[名片]")
    } else if let share = parseShareCard(from: m) {
        text = share.previewText
    } else {
        let snip = (m["snippet"] as? String) ?? ""
        if snip.contains("<sysmsg") || snip.contains("<?xml") || snip.contains("<msg") {
            text = "[暂不支持的消息]"
        } else {
            text = snip
        }
    }
    let serverId: Int64?
    if let n = m["server_id"] as? Int64 { serverId = n }
    else if let n = m["server_id"] as? Int { serverId = Int64(n) }
    else { serverId = nil }
    var quote: QuoteMessage?
    if let q = ((m["content"] as? [String: Any])?["Quote"] as? [String: Any]) {
        quote = QuoteMessage(
            replyText: q["reply_text"] as? String ?? "",
            referSender: q["refer_sender"] as? String ?? "",
            referContent: q["refer_content"] as? String ?? "",
            referType: q["refer_type"] as? Int ?? 1)
    }
    var file: FileMessage?
    if let f = ((m["content"] as? [String: Any])?["File"] as? [String: Any]) {
        let title = (f["title"] as? String) ?? ""
        let fallback = ((m["snippet"] as? String) ?? "")
            .replacingOccurrences(of: "[文件] ", with: "")
        file = FileMessage(
            title: title.isEmpty ? fallback : title,
            fileExt: f["file_ext"] as? String ?? "",
            fileSize: (f["file_size"] as? NSNumber)?.int64Value ?? 0)
    }
    return LiveMessage(
        talker: talker,
        talkerName: tname,
        sender: ((m["sender_display_name"] as? String) ?? "")
            .components(separatedBy: "（").first ?? "",
        text: text,
        type: type,
        outgoing: m["direction"] as? String == "outgoing",
        time: Date(timeIntervalSince1970: ts),
        serverId: serverId,
        quote: quote,
        file: file,
        share: parseShareCard(from: m))
}

/// 消息去重键：历史加载与 SSE 实时消息合并时判重用
/// （LiveMessage 无唯一 id，用 时间+发送人+内容+类型+方向 组合）
func msgKey(_ m: LiveMessage) -> String {
    "\(Int(m.time.timeIntervalSince1970))|\(m.sender)|\(m.text)|\(m.type)|\(m.outgoing)"
}

/// 把 /api/v1/sessions 的一条会话 dict 转成种子 ConvState（无消息体，用 summary/类型标签占位预览）。
/// 非好友/群（公众号、系统服务号、占位项）返回 nil。seedSessions 与 loadMoreSessions 共用。
func convFromSession(_ it: [String: Any]) -> ConvState? {
    guard let talker = it["username"] as? String, !talker.isEmpty,
          isFriendOrGroup(talker) else { return nil }
    let ts = (it["sort_timestamp"] as? Double) ?? Double(it["sort_timestamp"] as? Int ?? 0)
    guard ts > 0 else { return nil }
    let c = ConvState(talker: talker,
                      name: (it["display_name"] as? String) ?? talker,
                      lastTime: Date(timeIntervalSince1970: ts))
    c.avatarURL = it["avatar_url"] as? String
    let summary = (it["summary"] as? String) ?? ""
    if !summary.isEmpty {
        // 视频号会话列表摘要可能带有「当前版本不支持展示该内容」的占位提示，避免展示给用户
        c.seedPreview = summary.contains("当前版本不支持展示该内容") ? "[视频号]" : summary
    } else if let t = it["last_msg_type"] as? Int, let label = TYPE_LABEL[t] {
        c.seedPreview = label
    }
    return c
}

/// 后台分页读取好友标签。只缓存非空标签；设置页的标签选择也复用同一份数据。
func fetchContactLabelsMap() async -> [String: [String]]? {
    var result: [String: [String]] = [:]
    for offset in stride(from: 0, to: 100_000, by: 500) {
        guard let url = URL(string: CLI_BASE + "/api/v1/contacts?limit=500&offset=\(offset)") else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let items = (json["items"] as? [[String: Any]]) ?? (json["contacts"] as? [[String: Any]]) ?? []
            if items.isEmpty {
                if offset == 0 { return nil }
                break
            }
            for item in items {
                let userName = item["user_name"] as? String ?? ""
                let labels = item["labels"] as? [String] ?? []
                if !userName.isEmpty && !labels.isEmpty { result[userName] = labels }
            }
            if items.count < 500 { break }
        } catch { return nil }
    }
    return result
}

/// 查单个会话有没有「可取的消息正文」：/messages 返回非空即有。
/// 品牌号/公众号（mcdonalds888 麦当劳、cmb4008205555 招行信用卡）会话元数据在、正文取不到（200+空），
/// 和「没有历史消息的真好友」一样返回空——按规则都隐藏。出错 fail-open（保留），只滤明确「200+空」。
func hasMessageBody(_ talker: String) async -> Bool {
    let enc = talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? talker
    do {
        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: CLI_BASE + "/api/v1/messages?contact=\(enc)&limit=1&order=desc")!)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        let items = json["items"] as? [[String: Any]] ?? []
        return !items.isEmpty
    } catch {
        return true
    }
}

/// 过滤一页会话：只保留「有可取正文」的好友/群（含文件传输助手），丢掉公众号/服务号/无正文的品牌号。
/// 群（@chatroom）跳过检查直接保留——群是目标会话、几乎必有消息，且群查询慢（实测 30-60ms），省掉。
/// 顺序查不并发：实测并发反而拖慢 wx-cli（疑似数据库串行），单页 ~300-400ms 由 sessionPool 缓冲吸收。
/// 保持入参顺序（sort_timestamp 倒序），seedSessions 靠挂载顺序即正确顺序。
func filterSessionsWithBody(_ items: [[String: Any]]) async -> [[String: Any]] {
    var out: [[String: Any]] = []
    for it in items {
        guard let u = it["username"] as? String else { continue }
        if !isFriendOrGroup(u) { continue }
        if u.hasSuffix("@chatroom") { out.append(it); continue }
        if await hasMessageBody(u) { out.append(it) }
    }
    return out
}

func loadPanelConfig(_ fp: FloatPanel) async {
        wxLog("ms@config")
        DispatchQueue.main.async { wxLog("dmq@config") }
    guard let (data, _) = try? await URLSession.shared.data(from: URL(string: ASST_BASE + "/api/config")!),
          let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    var selfAcct: [String: Any] = [:]
    if let (hd, _) = try? await URLSession.shared.data(from: URL(string: CLI_BASE + "/api/v1/health")!),
       let hj = try? JSONSerialization.jsonObject(with: hd) as? [String: Any],
       let acct = hj["current_account"] as? [String: Any] {
        selfAcct = acct
    }
    await wxMainAwait {
        if let n = j["max_groups"] as? Int { fp.maxGroups = n }
        fp.autoMode = (j["trigger_mode"] as? String) == "auto"
        if let agents = j["agents"] as? [[String: Any]] {
            let enabled = agents.filter { ($0["enabled"] as? Bool) ?? true }
            let groupAgents = enabled.filter {
                (($0["auto_suggest"] as? Bool) ?? false) && (($0["auto_suggest_groups"] as? Bool) ?? false)
            }
            let friendAgents = enabled.filter {
                (($0["auto_suggest"] as? Bool) ?? true) && (($0["auto_suggest_friends"] as? Bool) ?? true)
            }
            fp.autoFriends = !friendAgents.isEmpty
            fp.suggestFriendLabelSets = friendAgents.map { ($0["auto_suggest_friend_labels"] as? [String]) ?? [] }
            fp.autoSuggestGroups = !groupAgents.isEmpty
            fp.suggestGroupKeywords = Array(Set(groupAgents.flatMap { ($0["auto_suggest_group_keywords"] as? [String]) ?? [] })).sorted()
            fp.suggestGroupAtOnly = !groupAgents.isEmpty && groupAgents.allSatisfy { ($0["auto_suggest_group_at_only"] as? Bool) ?? false }
            fp.autoSuggestReplies = enabled.contains { ($0["auto_suggest"] as? Bool) ?? true }
            fp.autoReminders = enabled.contains { ($0["auto_reminder"] as? Bool) ?? false }
            fp.autoTodoSummary = enabled.contains {
                (($0["auto_todos"] as? Bool) ?? false) || (($0["auto_summary"] as? Bool) ?? false)
            }
        } else {
            fp.autoFriends = (j["auto_suggest_friends"] as? Bool) ?? true
            fp.suggestFriendLabelSets = fp.autoFriends ? [(j["auto_suggest_friend_labels"] as? [String]) ?? []] : []
            fp.autoSuggestGroups = (j["auto_suggest_groups"] as? Bool) ?? false
            fp.suggestGroupKeywords = (j["auto_suggest_group_keywords"] as? [String]) ?? []
            fp.suggestGroupAtOnly = (j["auto_suggest_group_at_only"] as? Bool) ?? false
            fp.autoSuggestReplies = (j["auto_suggest"] as? Bool) ?? true
            fp.autoReminders = (j["auto_reminder"] as? Bool) ?? false
            let legacyTodoSummary = (j["auto_todo_summary"] as? Bool) ?? false
            fp.autoTodoSummary = ((j["auto_todos"] as? Bool) ?? legacyTodoSummary)
                || ((j["auto_summary"] as? Bool) ?? legacyTodoSummary)
        }
        fp.selfWxid = selfAcct["wxid"] as? String ?? ""
        fp.selfNickName = selfAcct["name"] as? String ?? ""
        fp.pruneOutOfScopeSuggestions()
        fp.sendMode = SendMode(rawValue: j["send_mode"] as? String ?? "manual") ?? .manual
        fp.updateSendModeBadge()
        fp.vlmEnabled = (j["vlm_enabled"] as? Bool) ?? false
        if let cc = (NSApp.delegate as? AppDelegate)?.workbench?.commandCenter {
            cc.voice.autoExecute = (j["voice_auto_execute"] as? Bool) ?? false
            if let m = j["voice_model"] as? String, !m.isEmpty { cc.voice.modelName = m }
            if let hk = j["voice_hotkey"] as? String, !hk.isEmpty { GlobalHotKey.shared.update(shortcut: hk) }
        }
    }
}

/// 左栏种子：wx-cli 的 /api/v1/sessions 按 sort_timestamp 倒序返回全部会话。
/// 循环抓页（每页 100）直到凑满 maxGroups 个好友/群会话，或抓完。
/// 公众号/文件传输助手/占位项被 convFromSession 过滤掉，所以可能要抓多页才凑够。
/// 凑满后溢出的好友/群进 sessionPool，左栏向下滚动时由 loadMoreSessions 消化。
/// 不调 resort()：会话按 API 倒序挂载即正确顺序，选中动作留给 prefill。
func seedSessions(_ fp: FloatPanel) async {
        wxLog("ms@seed")
        DispatchQueue.main.async { wxLog("dmq@seed") }
    var hasMore = true
    while fp.convs.count < fp.maxGroups && hasMore {
        do {
            let offset = await wxMainAwaitValue { fp.poolRawOffset }
            let (data, resp) = try await URLSession.shared.data(
                from: URL(string: CLI_BASE + "/api/v1/sessions?limit=100&offset=\(offset)")!)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]] else { break }
            let returned = items.count
            hasMore = ((json["paging"] as? [String: Any])?["has_more"] as? Bool) ?? false
            if returned == 0 { break }
            let verified = await filterSessionsWithBody(items)
            await wxMainAwait {
                fp.poolRawOffset += returned
                fp.sessionsHasMore = hasMore
                fp.ingestSessions(verified, target: fp.maxGroups)
            }
        } catch { break }
    }
}

/// App 每次启动时全量拉取一次联系人（含群聊），刷新所有已加载/待加载会话的昵称、备注、头像与标签。
func refreshAllContactProfiles(_ fp: FloatPanel) async {
    var names: [String: (name: String, avatar: String?)] = [:]
    var labels: [String: [String]] = [:]
    for offset in stride(from: 0, to: 100_000, by: 500) {
        guard let url = URL(string: CLI_BASE + "/api/v1/contacts?limit=500&offset=\(offset)") else { break }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            let items = (json["items"] as? [[String: Any]]) ?? (json["contacts"] as? [[String: Any]]) ?? []
            for item in items {
                guard let wxid = item["user_name"] as? String, !wxid.isEmpty else { continue }
                let remark = (item["remark"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                let nick = (item["nick_name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                let alias = (item["alias"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                let display = remark.isEmpty ? (nick.isEmpty ? alias : nick) : remark
                if !display.isEmpty { names[wxid] = (display, item["avatar_url"] as? String) }
                let ls = (item["labels"] as? [String] ?? []).filter { !$0.isEmpty }
                if !ls.isEmpty { labels[wxid] = ls }
            }
            if items.count < 500 { break }
        } catch { break }
    }
    await wxMainAwait {
        if !names.isEmpty {
            // 通讯录条目没有 sort_timestamp，不能走 convFromSession（会被丢弃），直接更新已加载会话与待加载池
            for (talker, info) in names {
                if let c = fp.convs[talker] {
                    fp.updateConversationMeta(c, name: info.name, avatarURL: info.avatar, updateAvatar: true)
                }
                if let idx = fp.sessionPool.firstIndex(where: { ($0["username"] as? String) == talker }) {
                    fp.sessionPool[idx]["display_name"] = info.name
                    fp.sessionPool[idx]["avatar_url"] = info.avatar ?? ""
                }
            }
        }
        if !labels.isEmpty {
            fp.contactLabels = labels
            for (talker, c) in fp.convs where !talker.contains("@chatroom") {
                c.labels = labels[talker] ?? []
                fp.rows[talker]?.refresh()
            }
        }
    }
}

/// 每 60s 按已加载会话数分页拉取资料（上限 500 条），静默更新老会话的昵称/备注/头像。
func refreshSessionProfiles(_ fp: FloatPanel) async {
    let target = await wxMainAwaitValue { max(100, min(fp.convs.count, 500)) }
    var offset = 0
    var batch: [[String: Any]] = []
    while offset < target {
        do {
            let (data, resp) = try await URLSession.shared.data(
                from: URL(string: CLI_BASE + "/api/v1/sessions?limit=100&offset=\(offset)")!)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]], !items.isEmpty else { break }
            batch.append(contentsOf: items)
            let hasMore = ((json["paging"] as? [String: Any])?["has_more"] as? Bool) ?? false
            offset += items.count
            if items.count < 100 || !hasMore { break }
        } catch { break }
    }
    if !batch.isEmpty {
        await wxMainAwait { fp.refreshKnownProfiles(batch) }
    }
    // 兜底：部分好友（如新加好友或未进 sessions 页的会话）在 /sessions 中查不到，单独回查通讯录补齐昵称与头像
    let missing = await wxMainAwaitValue {
        Array(fp.convs.values.filter {
            isFriendOrGroup($0.talker) && !$0.talker.contains("@chatroom")
                && ($0.name == $0.talker || ($0.avatarURL ?? "").isEmpty)
        }.prefix(8).map { $0.talker })
    }
    for talker in missing {
        let enc = talker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? talker
        guard let url = URL(string: CLI_BASE + "/api/v1/contacts?search=\(enc)&limit=5") else { continue }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["items"] as? [[String: Any]],
                  let exact = items.first(where: { ($0["user_name"] as? String) == talker }) else { continue }
            let remark = (exact["remark"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let nick = (exact["nick_name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let alias = (exact["alias"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let display = remark.isEmpty ? (nick.isEmpty ? alias : nick) : remark
            let avatar = exact["avatar_url"] as? String
            await wxMainAwait {
                if let c = fp.convs[talker] {
                    fp.updateConversationMeta(c, name: display.isEmpty ? nil : display, avatarURL: avatar, updateAvatar: true)
                }
            }
        } catch { continue }
    }
}

func prefill(_ fp: FloatPanel) async {
        wxLog("ms@prefill")
        DispatchQueue.main.async { wxLog("dmq@prefill") }
    await wxMainAwait { fp.prefilling = true }
    // 收尾：无论成功失败，只要还没选中会话就选最上面那个（种子会话会显示空态提示）
    defer {
        Task { await wxMainAwait {
            fp.prefilling = false
            if fp.selectedTalker == nil,
               let top = fp.listStack.arrangedSubviews.compactMap({ ($0 as? ConvRow)?.conv.talker }).first {
                fp.select(top)
            }
        } }
    }
    do {
        let (data, resp) = try await URLSession.shared.data(from: URL(string: CLI_BASE + "/api/v1/timeline?limit=20")!)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["items"] as? [[String: Any]] else { return }
        // 批量构建后单跳上主线程，避免逐条 hop 的调度开销
        var batch: [LiveMessage] = []
        for m in items.reversed() {
            if Task.isCancelled { return }
            guard let lm = liveMessageFrom(m, talker: (m["talker"] as? String) ?? "",
                                           tname: (m["talker_display_name"] as? String) ?? "") else { continue }
            batch.append(lm)
        }
        await wxMainAwait {
            if !WX_NO_APPEND { for lm in batch { fp.append(lm) } }
        }
    } catch { }
}

func sseLoop(_ fp: FloatPanel) async {
        wxLog("ms@sse")
        DispatchQueue.main.async { wxLog("dmq@sse") }
    while !Task.isCancelled {
        await wxMainAwait { fp.setConnectionState("连接中…", ok: false) }
        do {
            var req = URLRequest(url: URL(string: CLI_BASE + "/api/v1/events")!)
            req.timeoutInterval = 3600
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw NSError(domain: "wxfloat", code: 1)
            }
            await wxMainAwait { fp.setConnectionState("已连接", ok: true) }
            var eventType = "message", dataLines = ""
            // bytes.lines 会吞掉空行，SSE 帧分隔("\n\n")不可见，
            // 改为「遇到新 event: 行时先结算上一帧」。
            func handleFrame(_ etype: String, _ raw: String) {
                guard etype == "message", !raw.isEmpty,
                      let d = raw.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let talker = json["talker"] as? String,
                      let tname = json["talker_display_name"] as? String,
                      let msgs = json["messages"] as? [[String: Any]] else { return }
                let lms = msgs.compactMap { liveMessageFrom($0, talker: talker, tname: tname) }
                guard !lms.isEmpty else { return }
                Task { await wxMainAwait {
                    for lm in lms { fp.append(lm) }
                    // auto 模式下新到消息 → 本地预判群关键字 / @ 我，未命中不弹「正在生成」加载态
                    if fp.shouldShowSuggestLoading(talker: talker, talkerName: tname, msgs: lms) {
                        fp.showSuggestLoading(for: talker)
                    }
                } }
            }
            for try await line in bytes.lines {
                if Task.isCancelled { return }
                if line.hasPrefix("event:") {
                    handleFrame(eventType, dataLines)
                    eventType = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    dataLines = ""
                } else if line.hasPrefix("data:") {
                    dataLines += String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                }
            }
            handleFrame(eventType, dataLines)
        } catch {
            if Task.isCancelled { return }
            await wxMainAwait { fp.setConnectionState("断开，3s 后重连", ok: false) }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }
}

// ---------- bridge SSE：自动分析结果推送 ----------
func handleBridgeFrame(_ fp: FloatPanel, _ etype: String, _ raw: String) {
    guard !raw.isEmpty, let d = raw.data(using: .utf8),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
    Task { await wxMainAwait {
        let talker = j["talker"] as? String ?? ""
        switch etype {
        case "auto_skipped", "suggestion_discarded":
            // 范围/标签/词表未命中或生成期间收到新消息：收起「正在生成建议」加载态，避免空转 75 秒
            if !talker.isEmpty, fp.suggestLoadingFor == talker {
                fp.stopSuggestLoading()
                if fp.selectedTalker == talker, let c = fp.convs[talker] { fp.renderRight(c) }
            }
        case "suggestion_error":
            if !talker.isEmpty {
                fp.stopSuggestLoading()
                if let c = fp.convs[talker] {
                    c.suggestions = []
                    if fp.selectedTalker == talker { fp.renderRight(c) }
                }
            }
            fp.setStatus("建议生成失败: " + ((j["error"] as? String) ?? ""), ok: false)
        case "suggestion":
            guard !talker.isEmpty, let items = j["items"] as? [[String: Any]] else { return }
            let mapped = items.map {
                ["reply": $0["reply"] as? String ?? "", "reason": $0["reason"] as? String ?? ""]
            }
            fp.showSuggestions(mapped, talker: talker,
                               source: suggestionSourceFromJSON(j["source_message"] as? [String: Any]),
                               runId: j["run_id"] as? String)
        case "reminder_candidate":
            // 逐条累积到待确认列表（不再单槽位覆盖），绝不自动写日历
            guard let title = j["title"] as? String, !title.isEmpty,
                  let dt = j["datetime"] as? String, !dt.isEmpty else { return }
            var op = (j["op"] as? String ?? "insert").lowercased()
            if !["insert", "update", "skip"].contains(op) { op = "insert" }
            let target = (j["target"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let id = UUID().uuidString.prefix(8).description
            let source = j["source"] as? String ?? ""
            let notes = j["notes"] as? String ?? ""
            // op=skip：LLM 判定与已有日程重复，不入列只记录
            guard op != "skip" else {
                logReminder(["id": id, "event": "extracted",
                             "outcome": "skipped_dup",
                             "title": title, "datetime": dt, "notes": notes,
                             "talker": talker, "source": source])
                break
            }
            // op=update：先移除被替代的旧 pending reminder 再追加新项
            if op == "update" && !target.isEmpty {
                let tKey = dedupeKey(target)
                let before = fp.pendingItems.count
                fp.pendingItems.removeAll { $0.kind == "reminder" && $0.talker == talker
                    && dedupeKey($0.title) == tKey }
                if fp.pendingItems.count != before {
                    fp.savePendingItems()
                    fp.updateRightTabUI()
                    if fp.rightTab == .pending { fp.renderRightCurrent() }
                }
            }
            let added = fp.addPendingReminder(id: id, title: title, dt: dt, notes: notes, talker: talker, source: source,
                                              runId: j["run_id"] as? String)
            logReminder(["id": id, "event": "extracted",
                         "outcome": added ? (op == "update" ? "pending_update" : "pending") : "duplicate_skipped",
                         "title": title, "datetime": dt, "notes": notes,
                         "talker": talker, "source": source])
            guard added else { break }   // 重复候选：不刷新 UI/状态栏
            if let c = fp.convs[talker] {
                c.calLoaded = true
                fp.saveSessionAnalysis(talker)
            }
            if fp.selectedTalker == talker, fp.rightTab == .session {
                if let c = fp.convs[talker] { fp.renderRight(c) }
                fp.flashCard("cal")
            }
            fp.setStatus("识别到时间提醒，请在右栏确认", ok: true)
        case "todos_updated":
            guard !talker.isEmpty, let items = j["items"] as? [[String: Any]] else { return }
            fp.applyTodos(items, talker: talker, scroll: false, runId: j["run_id"] as? String)
            if fp.selectedTalker == talker { fp.setStatus("待办已自动更新（\(items.count) 项）", ok: true) }
        case "summary_updated":
            guard !talker.isEmpty, j["highlights"] is [String] else { return }
            fp.applySummary(j, talker: talker, scroll: false)
            if fp.selectedTalker == talker { fp.setStatus("重要消息总结已自动更新", ok: true) }
        default:
            return
        }
    } }
}

func bridgeLoop(_ fp: FloatPanel) async {
        wxLog("ms@bridge")
        DispatchQueue.main.async { wxLog("dmq@bridge") }
    while !Task.isCancelled {
        do {
            var req = URLRequest(url: URL(string: ASST_BASE + "/api/events")!)
            req.timeoutInterval = 3600
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw NSError(domain: "wxbridge", code: 1)
            }
            // 连接建立（含断线重连）：全量推送各 talker 的已有日程/待办快照，
            // 让 Python 侧 _existing_items 与本地状态对齐（bridge 重启后内存会清空）
            await MainActor.run {
                let talkers = Set(fp.pendingItems.map { $0.talker }).union(fp.convs.keys)
                for t in talkers where !t.isEmpty { fp.pushExistingItems(talker: t) }
            }
            var eventType = "message", dataLines = ""
            for try await line in bytes.lines {
                if Task.isCancelled { return }
                if line.hasPrefix("event:") {
                    handleBridgeFrame(fp, eventType, dataLines)
                    eventType = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    dataLines = ""
                } else if line.hasPrefix("data:") {
                    dataLines += String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                }
            }
            handleBridgeFrame(fp, eventType, dataLines)
        } catch {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }
}

// ---------- 重抓密钥日志窗口 ----------
class RecaptureWindow: NSObject {
    let panel: NSPanel
    let text: NSTextView

    override init() {
        let size = NSSize(width: 640, height: 420)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.autoresizingMask = [.width, .height]
        text.string = "准备重抓密钥…\n（影子微信将弹出登录，请在手机上确认；官方微信会被顶下线，重开即可）\n\n"
        scroll.documentView = text
        super.init()
        panel.title = "重新抓取微信密钥"
        panel.contentView = scroll
        panel.center()
        panel.isReleasedWhenClosed = false
    }

    @MainActor func show() { panel.makeKeyAndOrderFront(nil) }

    @MainActor func appendLog(_ s: String) {
        text.string += s
        text.scrollRangeToVisible(NSRange(location: text.string.count, length: 0))
    }

    func run() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [RECAPTURE_SH.path]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["SKIP_SERVER_RESTART"] = "1"   // server 由 LaunchAgent 托管，脚本不重启
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(data: h.availableData, encoding: .utf8) ?? ""
            if !s.isEmpty { Task { await wxMainAwait { self?.appendLog(s) } } }
        }
        p.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            Task { await wxMainAwait {
                let ok = p.terminationStatus == 0
                self.appendLog(ok ? "\n✅ 抓取完成，正在重启 wx-cli server…\n"
                                  : "\n⚠️ 抓取未完成（退出码 \(p.terminationStatus)），可重试\n")
                if ok { Task { await Services.shared.restartCLI() } }
            } }
        }
        try? p.run()
    }
}

// ---------- 工作台（纯原生 AppKit + 半透明玻璃质感） ----------
/// 玻璃卡片：半透明白底 + 圆角 + 细边，垫在 NSVisualEffectView 上（用户指定质感，2026-12-14）
/// 调试窗口专用的 block 回调按钮，避免 @MainActor + #selector 连接问题
final class DebugBlockButton: NSButton {
    var onTap: (() -> Void)?
    init(title: String, onTap: (() -> Void)?) {
        self.onTap = onTap
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(clicked)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func clicked() { onTap?() }
}

final class GlassCard: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.96).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = UI.line.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.03
        layer?.shadowRadius = 6
        layer?.shadowOffset = NSSize(width: 0, height: 2)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Bot 摘要卡片：整卡点击进入编辑页；点击卡片内的按钮/开关时不触发整卡跳转
final class BotSummaryCard: NSView, NSGestureRecognizerDelegate {
    var onTap: (() -> Void)?
    init(solidBackground: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 12
        layer?.backgroundColor = solidBackground
            ? NSColor.white.withAlphaComponent(0.96).cgColor
            : NSColor.white.withAlphaComponent(0.55).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.black.withAlphaComponent(solidBackground ? 0.10 : 0.08).cgColor
        let click = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        click.delegate = self
        addGestureRecognizer(click)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func tapped() { onTap?() }
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldReceive event: NSEvent) -> Bool {
        guard let sv = superview else { return true }
        let hit = hitTest(sv.convert(event.locationInWindow, from: nil))
        var v: NSView? = hit
        while let cur = v, cur !== self {
            if cur is NSControl { return false }
            v = cur.superview
        }
        return true
    }
}

/// wx-assistant bridge（:9300）JSON 接口——设置表单读写、密钥巡检/重抓都走这里（全部本机回环）
enum Bridge {
    static func get(_ path: String, timeout: TimeInterval = 15) async -> [String: Any]? {
        let full = path.hasPrefix("http://") || path.hasPrefix("https://") ? path : ASST_BASE + path
        guard let u = URL(string: full) else { return nil }
        var r = URLRequest(url: u)
        r.timeoutInterval = timeout
        do {
            let (d, _) = try await URLSession.shared.data(for: r)
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        } catch { return nil }
    }
    static func post(_ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval = 30) async -> [String: Any]? {
        guard let u = URL(string: ASST_BASE + path) else { return nil }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.timeoutInterval = timeout
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = (try? JSONSerialization.data(withJSONObject: body ?? [:])) ?? Data("{}".utf8)
        do {
            let (d, _) = try await URLSession.shared.data(for: r)
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        } catch { return nil }
    }
}

/// OhMyWx主窗口：原生玻璃窗口 = 左侧设置表单（固定 720）+ 右侧助手侧栏（1b 接入，滑出时窗口加宽）
/// 单个功能的自动分析适用范围：好友开关 + 标签复选框 + 群聊开关 + 群名关键字
final class AutoScopeEditor: NSStackView {
    let prefix: String
    let friendCheck = NSButton(checkboxWithTitle: "好友消息", target: nil, action: nil)
    let groupCheck = NSButton(checkboxWithTitle: "群聊消息", target: nil, action: nil)
    let atOnlyCheck = NSButton(checkboxWithTitle: "仅处理 @ 我的群消息（与群名关键字同时满足）", target: nil, action: nil)
    let keywordField = NSTextField()
    let labelStack = NSStackView()
    private(set) var labelChecks: [(name: String, button: NSButton)] = []
    private var configuredLabels: [String] = []

    init(prefix: String, titleText: String = "适用范围（仅对本功能生效）", actionTarget: AnyObject?, action: Selector) {
        self.prefix = prefix
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        edgeInsets = NSEdgeInsets(top: 2, left: 22, bottom: 0, right: 0)
        translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: titleText)
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = UI.dim
        addArrangedSubview(title)

        friendCheck.target = actionTarget
        friendCheck.action = action
        friendCheck.font = .systemFont(ofSize: 12)
        addArrangedSubview(friendCheck)

        let friendSub = NSStackView()
        friendSub.orientation = .vertical
        friendSub.alignment = .leading
        friendSub.spacing = 4
        friendSub.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        friendSub.translatesAutoresizingMaskIntoConstraints = false
        friendSub.addArrangedSubview(dimLabel("好友标签过滤（不选 = 全部好友；命中任一标签才分析）"))
        labelStack.orientation = .vertical
        labelStack.alignment = .leading
        labelStack.spacing = 4
        labelStack.translatesAutoresizingMaskIntoConstraints = false
        labelStack.addArrangedSubview(dimLabel("正在读取好友标签…"))
        friendSub.addArrangedSubview(labelStack)
        addArrangedSubview(friendSub)

        groupCheck.target = actionTarget
        groupCheck.action = action
        groupCheck.font = .systemFont(ofSize: 12)
        addArrangedSubview(groupCheck)

        let groupSub = NSStackView()
        groupSub.orientation = .vertical
        groupSub.alignment = .leading
        groupSub.spacing = 4
        groupSub.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        groupSub.translatesAutoresizingMaskIntoConstraints = false
        groupSub.addArrangedSubview(dimLabel("群名包含关键字（留空 = 全部群；多个关键字用逗号分隔，命中任一即可）"))
        keywordField.placeholderString = "例如：测试, 团购（群名或群备注包含任一关键字才分析）"
        keywordField.font = .systemFont(ofSize: 12)
        keywordField.translatesAutoresizingMaskIntoConstraints = false
        keywordField.heightAnchor.constraint(equalToConstant: 26).isActive = true
        groupSub.addArrangedSubview(keywordField)
        addArrangedSubview(groupSub)

        friendSub.widthAnchor.constraint(equalTo: widthAnchor, constant: -22).isActive = true
        groupSub.widthAnchor.constraint(equalTo: widthAnchor, constant: -22).isActive = true
        keywordField.widthAnchor.constraint(equalTo: groupSub.widthAnchor).isActive = true
        atOnlyCheck.font = .systemFont(ofSize: 12)
        groupSub.addArrangedSubview(atOnlyCheck)
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func dimLabel(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = UI.dim
        return l
    }

    func load(from c: [String: Any], fallbackLabels: [String] = []) {
        friendCheck.state = ((c["\(prefix)_friends"] as? Bool) ?? true) ? .on : .off
        groupCheck.state = ((c["\(prefix)_groups"] as? Bool) ?? false) ? .on : .off
        configuredLabels = (c["\(prefix)_friend_labels"] as? [String]) ?? fallbackLabels
        keywordField.stringValue = ((c["\(prefix)_group_keywords"] as? [String]) ?? []).joined(separator: ", ")
        atOnlyCheck.state = ((c["\(prefix)_group_at_only"] as? Bool) ?? false) ? .on : .off
    }

    func setAvailableLabels(_ all: [String]) {
        for v in labelStack.arrangedSubviews { labelStack.removeArrangedSubview(v); v.removeFromSuperview() }
        labelChecks.removeAll()
        if all.isEmpty {
            labelStack.addArrangedSubview(dimLabel("暂无可选标签，将按全部好友处理"))
            return
        }
        for name in all {
            let b = NSButton(checkboxWithTitle: name, target: friendCheck.target, action: friendCheck.action)
            b.state = configuredLabels.contains(name) ? .on : .off
            b.font = .systemFont(ofSize: 11)
            b.translatesAutoresizingMaskIntoConstraints = false
            labelChecks.append((name, b))
            labelStack.addArrangedSubview(b)
        }
    }

    func selectedLabels() -> [String] { labelChecks.filter { $0.button.state == .on }.map { $0.name } }
    func savedConfiguredLabels() -> [String] { configuredLabels }

    func atOnly() -> Bool { atOnlyCheck.state == .on }

    func keywords() -> [String] {
        keywordField.stringValue
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// Dashboard 侧栏菜单项（对齐 HTML .nav-item）：高 40、圆角 10、左内边距 11、图标 16 + 文字 13；
/// 常态字 #68778b，悬停底 #f3f8fd/字 #2378cc，选中底 #eaf4ff、字 #2378cc 加粗。
final class SidebarNavItem: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var hovered = false
    var navActive = false { didSet { refreshLook() } }
    weak var clickTarget: AnyObject?
    var clickAction: Selector?

    init(icon: String, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = title
        titleLabel.isBezeled = false
        titleLabel.isEditable = false
        titleLabel.drawsBackground = false
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
        refreshLook()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refreshLook() {
        layer?.backgroundColor = navActive ? UI.pale.cgColor
            : (hovered ? UI.hoverBg.cgColor : NSColor.clear.cgColor)
        let accent = navActive || hovered
        titleLabel.textColor = accent ? UI.blueStrong : UI.navText
        titleLabel.font = .systemFont(ofSize: 13, weight: navActive ? .semibold : .regular)
        iconView.contentTintColor = accent ? UI.blueStrong : UI.navText
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: navActive ? .semibold : .regular)
    }

    override func mouseDown(with event: NSEvent) {
        if let a = clickAction { clickTarget?.perform(a, with: self) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshLook()
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshLook()
        NSCursor.arrow.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
}

@MainActor
final class Workbench: NSObject {
    static let settingsFormW: CGFloat = 720   // 设置表单最大内容宽（对齐 wx-settings.html .wrap 居中限宽，1120 窗口下不拉满）

    let window: NSWindow
    var rootContainer: NSView!
    var effect: NSVisualEffectView!
    var scroll: NSScrollView!
    var stack: NSStackView!          // 设置表单主 stack（documentView）

    // 模型配置
    let providerPop = NSPopUpButton()
    let modelField = NSTextField()
    let baseField = NSTextField()
    let keyField = NSTextField()
    // vLLM 多模态配置（图片与文件理解）
    let vllmEnableCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let vllmSubStack = NSStackView()
    let vllmSameCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let vllmCustomStack = NSStackView()
    let vllmProviderPop = NSPopUpButton()
    let vllmModelField = NSTextField()
    let vllmBaseField = NSTextField()
    let vllmKeyField = NSTextField()
    var vllmPromptView: NSTextView!
    // 指挥助手：指令识别模型（默认跟随主模型，可单独指定渠道）+ 指令发送方式
    let cmdProviderPop = NSPopUpButton()
    let cmdBaseField = NSTextField()
    let cmdModelField = NSTextField()
    let cmdKeyField = NSTextField()
    var cmdHasSavedKey = false
    let cmdModePop = NSPopUpButton()
    // 语音意图过滤：内置 jev 判别（默认，与主模型解耦）/ 用户 LLM 判别；相关后纠错开关（默认关闭，纠错走「指令识别渠道」模型，其默认跟随主模型）
    let cmdIntentJudgePop = NSPopUpButton()
    let cmdIntentCorrectCheck = NSButton(checkboxWithTitle: "相关后调用指令模型纠错（默认关闭）", target: nil, action: nil)
    let menuBarCheck = NSButton(checkboxWithTitle: "在菜单栏显示 OhMyWx 图标", target: nil, action: nil)
    let cmdMicPermLabel = NSTextField(wrappingLabelWithString: "")
    var micPermAlertShowing = false
    let cmdWhisperStatusLabel = NSTextField(wrappingLabelWithString: "")
    let cmdVoiceModelPop = NSPopUpButton()
    let cmdHotKeyLabel = NSTextField(labelWithString: "")
    let cmdHotKeyRecordBtn = NSButton()
    private var hotKeyRecordMonitor: Any?
    private var hotKeyRecordedKeys = Set<UInt16>()
    private var hotKeyPeakKeys = Set<UInt16>()
    private var hotKeyRecordMaxExceeded = false
    // 各功能自动化开关 + 独立适用范围（回复建议 / 日历提醒 / 待办与总结）
    let suggestAutoCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let reminderAutoCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let todoAutoCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let summaryAutoCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let stopOnNewMsgCheck = NSButton(checkboxWithTitle: "生成与发送前检查新消息，来了新消息则中止旧建议", target: nil, action: nil)
    let stopwordsField = NSTextField()
    let sensitiveWordsField = NSTextField()
    // 多 Agent 配置：agents[0] 优先级最高；isApplyingAgent 防止代码刷新控件时误触发自动保存
    var agents: [[String: Any]] = []
    var selectedAgentIndex = 0
    var editingBotIndex: Int? = nil   // nil = Bots 卡片列表页；非空 = 正在编辑对应下标的 Bot
    var botListCard: GlassCard?
    var isApplyingAgent = false
    let agentEnabledCheck = NSButton(checkboxWithTitle: "启用此 AI数字员工", target: nil, action: nil)
    let agentNameField = NSTextField()
    let agentScopeHint = NSTextField(wrappingLabelWithString: "")
    var agentUpBtn: NSButton!
    var agentDownBtn: NSButton!
    var agentDeleteBtn: NSButton!
    let agentOrderLabel = NSTextField(labelWithString: "")
    let intervalField = NSTextField()
    var botScope: AutoScopeEditor!
    var allScopeEditors: [AutoScopeEditor] { [botScope].compactMap { $0 } }
    var availableFriendLabels: [String] = []
    var friendLabelsLoaded = false
    // 发送模式
    let sendModePop = NSPopUpButton()
    let sendModeHint = NSTextField(wrappingLabelWithString: "")
    let sendPermLabel = NSTextField(wrappingLabelWithString: "")
    var permAlertShowing = false
    var sysView: NSTextView!
    private var botKbCheckButtons: [NSButton] = []
    private var botKbChecksStack: NSStackView?
    private var botKbManageHintLabel: NSTextField?
    // 会话容量 / 日历
    let groupsField = NSTextField()
    let calField = NSTextField()
    // 微信密钥
    let keyBadge = NSTextField(labelWithString: "未检查")
    let keyLines = NSTextField(wrappingLabelWithString: "密钥状态不自动检查（直接读微信数据库会触发系统授权弹窗）。能正常收到消息即说明密钥健康；需要确认时手动点「重新检查」。")
    let capWrap = NSStackView()
    var capLogView: NSTextView!
    let capHint = NSTextField(wrappingLabelWithString: "抓取中：影子微信会弹出登录，请在手机上确认；官方微信会被顶下线。")
    // toast
    let toastWrap = NSView()
    let toastLabel = NSTextField(labelWithString: "")

    var cfgLoaded = false
    var toastHide: Int?
    var recapturing = false
    // 整页切换：Dashboard（启动首页）↔ 三栏助手 ↔ 素材库 ↔ 设置表单，窗口尺寸恒定
    enum Page { case dashboard, assistant, materials, settings }
    var currentPage: Page = .dashboard
    var contentW: CGFloat = 1120
    var dashboardView: NSView!
    var dashboardWebView: WKWebView!
    var settingsView: NSView!
    var materialsView: NSView!
    var materialsStack: NSStackView!
    weak var assistantRoot: NSView?
    var assistantFP: FloatPanel?
    lazy var commandCenter = CommandCenter(workbench: self)
    // 设置页 4 个 tab：0 AI数字员工 · 1 知识库 · 2 通用 · 3 API 接入（左侧 Dashboard 风格菜单）
    var settingsTabButtons: [SidebarNavItem] = []
    var settingsSidebar: NSView!
    let settingsTabHint = NSTextField(wrappingLabelWithString: "")
    var settingsTabCards: [[GlassCard]] = [[], [], [], []]
    var cardWidthConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]
    let settingsSaveRow = NSStackView()
    let floatingSaveBar = NSView()
    var currentSettingsTab = 0
    /// wx-cli 版本不匹配提示；API 接入 Tab 构建时创建，其余 Tab 为 nil。
    var cliVersionLabel: NSTextField?
    /// API 接入 Tab 服务状态灯：[0]=9200 数据服务 [1]=9300 智能编排，进入该 Tab 时异步刷新
    var apiStatusLabels: [NSTextField] = []

    override init() {
        // 窗口整体加宽到 1280（默认双栏 Dashboard 更舒适），≤ 主屏可视宽 − 80，支持拖拽缩放
        let mainID = CGMainDisplayID()
        let mainScr = NSScreen.screens.first(where: { s -> Bool in
            guard let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDirectDisplayID(num.uint32Value) == mainID
        }) ?? NSScreen.screens.first
        contentW = min(1280, (mainScr?.visibleFrame.width ?? 1440) - 80)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: contentW, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.minSize = NSSize(width: 900, height: 600)
        super.init()
        window.title = "OhMyWx"
        window.appearance = NSAppearance(named: .vibrantLight)   // 强制浅色，玻璃不随壁纸变深（同 WebWindow nativeLook）
        window.isReleasedWhenClosed = false
        restoreWindowFrame()
        // 用普通 NSView 作 contentView 根容器，NSVisualEffectView 通过 autoresizingMask 跟随窗口缩放
        let container = NSView(frame: NSRect(x: 0, y: 0, width: contentW, height: 680))
        container.autoresizingMask = [.width, .height]
        effect = NSVisualEffectView(frame: container.bounds)
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        container.addSubview(effect)
        rootContainer = container
        window.contentView = container

        // 设置整页：左侧 Dashboard 风格菜单 + 右侧内容滚动区
        settingsView = NSView(frame: .zero)
        settingsView.wantsLayer = true
        settingsView.translatesAutoresizingMaskIntoConstraints = false

        settingsSidebar = NSView()
        settingsSidebar.wantsLayer = true
        settingsSidebar.layer?.backgroundColor = NSColor.white.cgColor
        settingsSidebar.translatesAutoresizingMaskIntoConstraints = false
        // 右边线（对齐 Dashboard .sidebar border-right）
        let sidebarSep = NSView()
        sidebarSep.wantsLayer = true
        sidebarSep.layer?.backgroundColor = UI.line.cgColor
        sidebarSep.translatesAutoresizingMaskIntoConstraints = false
        settingsSidebar.addSubview(sidebarSep)

        // 品牌行：蓝底圆角标 +「设置」标题（对齐 Dashboard .brand）
        let brandMark = NSView()
        brandMark.wantsLayer = true
        brandMark.layer?.cornerRadius = 9
        brandMark.layer?.backgroundColor = UI.blue.cgColor
        brandMark.translatesAutoresizingMaskIntoConstraints = false
        let brandIcon = NSImageView()
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandIcon.image = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "设置")
        brandIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        brandIcon.contentTintColor = .white
        brandMark.addSubview(brandIcon)
        let brandTitle = NSTextField(labelWithString: "设置")
        brandTitle.font = .systemFont(ofSize: 15, weight: .bold)
        brandTitle.textColor = UI.text
        brandTitle.translatesAutoresizingMaskIntoConstraints = false
        let brandRow = NSStackView(views: [brandMark, brandTitle])
        brandRow.orientation = .horizontal
        brandRow.alignment = .centerY
        brandRow.spacing = 10
        brandRow.translatesAutoresizingMaskIntoConstraints = false

        let navLabel = NSTextField(labelWithString: "功能配置")
        navLabel.font = .systemFont(ofSize: 10, weight: .medium)
        navLabel.textColor = UI.faint
        navLabel.translatesAutoresizingMaskIntoConstraints = false

        let navSpecs = [("person.2.fill", "AI数字员工"), ("book.fill", "知识库"),
                        ("gearshape.fill", "通用"), ("doc.text.fill", "API 接入")]
        settingsTabButtons = navSpecs.map { spec in
            let item = SidebarNavItem(icon: spec.0, title: spec.1)
            item.clickTarget = self
            item.clickAction = #selector(settingsNavTapped(_:))
            return item
        }
        let topStack = NSStackView()
        topStack.orientation = .vertical
        topStack.alignment = .leading
        topStack.spacing = 5
        topStack.translatesAutoresizingMaskIntoConstraints = false
        topStack.addArrangedSubview(brandRow)
        topStack.setCustomSpacing(20, after: brandRow)
        topStack.addArrangedSubview(navLabel)
        topStack.setCustomSpacing(8, after: navLabel)
        for b in settingsTabButtons { topStack.addArrangedSubview(b) }
        settingsSidebar.addSubview(topStack)

        // 底部导航：返回聊天 / Dashboard / 素材库（对齐 Dashboard .sidebar-bottom）
        let bottomStack = NSStackView()
        bottomStack.orientation = .vertical
        bottomStack.alignment = .leading
        bottomStack.spacing = 5
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        let sideDivider = NSView()
        sideDivider.wantsLayer = true
        sideDivider.layer?.backgroundColor = UI.line.cgColor
        sideDivider.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.addArrangedSubview(sideDivider)
        bottomStack.setCustomSpacing(10, after: sideDivider)
        let backSpecs: [(String, String, Selector)] = [
            ("bubble.left.and.bubble.right.fill", "返回聊天", #selector(backToAssistant)),
            ("house.fill", "Dashboard", #selector(backToDashboard)),
            ("folder.fill", "素材库", #selector(backToMaterials)),
        ]
        for spec in backSpecs {
            let item = SidebarNavItem(icon: spec.0, title: spec.1)
            item.clickTarget = self
            item.clickAction = spec.2
            bottomStack.addArrangedSubview(item)
        }
        settingsSidebar.addSubview(bottomStack)
        settingsView.addSubview(settingsSidebar)

        scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 40, bottom: 90, right: 40)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // documentView 用满宽 docWrap：NSClipView 会把窄于视口的 documentView 强钉左上（x=0）顶掉 centerX，
        // docWrap 恒等于视口宽，表单 stack 在 docWrap 内居中即可稳定生效
        let docWrap = NSView()
        docWrap.translatesAutoresizingMaskIntoConstraints = false
        let clipView = FlippedClipView()
        clipView.drawsBackground = false   // 透出底层玻璃材质，避免与顶栏/助手页出现白灰断层
        scroll.contentView = clipView
        scroll.documentView = docWrap
        docWrap.addSubview(stack)
        // 表单限宽 720 居中（窗口 >=880 时取 720；窄屏收敛为视口宽 − 80，避免 <=cap 与 ==viewport-80 对抗锁死窗口最大宽度）
        let formMax = stack.widthAnchor.constraint(lessThanOrEqualTo: docWrap.widthAnchor, constant: -80)
        let formIdeal = stack.widthAnchor.constraint(equalToConstant: Workbench.settingsFormW)
        // formIdeal 优先级 <750：避免理想宽度被 NSScrollView.fittingSize 采纳而抬高窗口最小宽度
        formIdeal.priority = .init(250)
        formMax.isActive = true
        formIdeal.isActive = true
        NSLayoutConstraint.activate([
            docWrap.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            docWrap.heightAnchor.constraint(equalTo: stack.heightAnchor),
            stack.topAnchor.constraint(equalTo: docWrap.topAnchor),
            stack.bottomAnchor.constraint(equalTo: docWrap.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: docWrap.centerXAnchor),
        ])
        settingsView.addSubview(scroll)
        settingsView.isHidden = true
        effect.addSubview(settingsView)   // 先入层级再激活跨层约束
        buildMaterialsView()              // 素材库管理页（位于设置页之上）
        NSLayoutConstraint.activate([
            settingsView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            settingsView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            settingsView.topAnchor.constraint(equalTo: effect.topAnchor),
            settingsView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),

            settingsSidebar.leadingAnchor.constraint(equalTo: settingsView.leadingAnchor),
            settingsSidebar.topAnchor.constraint(equalTo: settingsView.topAnchor),
            settingsSidebar.bottomAnchor.constraint(equalTo: settingsView.bottomAnchor),
            settingsSidebar.widthAnchor.constraint(equalToConstant: 200),
            sidebarSep.trailingAnchor.constraint(equalTo: settingsSidebar.trailingAnchor),
            sidebarSep.topAnchor.constraint(equalTo: settingsSidebar.topAnchor),
            sidebarSep.bottomAnchor.constraint(equalTo: settingsSidebar.bottomAnchor),
            sidebarSep.widthAnchor.constraint(equalToConstant: 1),
            brandMark.widthAnchor.constraint(equalToConstant: 32),
            brandMark.heightAnchor.constraint(equalToConstant: 32),
            brandIcon.centerXAnchor.constraint(equalTo: brandMark.centerXAnchor),
            brandIcon.centerYAnchor.constraint(equalTo: brandMark.centerYAnchor),
            navLabel.leadingAnchor.constraint(equalTo: topStack.leadingAnchor, constant: 11),
            sideDivider.heightAnchor.constraint(equalToConstant: 1),
            topStack.leadingAnchor.constraint(equalTo: settingsSidebar.leadingAnchor, constant: 16),
            topStack.trailingAnchor.constraint(equalTo: settingsSidebar.trailingAnchor, constant: -16),
            topStack.topAnchor.constraint(equalTo: settingsSidebar.topAnchor, constant: 22),
            bottomStack.leadingAnchor.constraint(equalTo: settingsSidebar.leadingAnchor, constant: 16),
            bottomStack.trailingAnchor.constraint(equalTo: settingsSidebar.trailingAnchor, constant: -16),
            bottomStack.bottomAnchor.constraint(equalTo: settingsSidebar.bottomAnchor, constant: -18),

            scroll.leadingAnchor.constraint(equalTo: settingsSidebar.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: settingsView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: settingsView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: settingsView.bottomAnchor),
        ])
        // 菜单项与分隔线拉满侧栏内容宽（NSStackView 不自动拉伸 arrangedSubviews）
        for b in settingsTabButtons {
            b.widthAnchor.constraint(equalTo: topStack.widthAnchor).isActive = true
        }
        for v in bottomStack.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: bottomStack.widthAnchor).isActive = true
        }
        // Dashboard 首页：随应用资源打包，启动即加载；资源内嵌，不访问外部服务
        dashboardView = NSView(frame: .zero)
        dashboardView.translatesAutoresizingMaskIntoConstraints = false
        dashboardWebView = WKWebView(frame: .zero)
        dashboardWebView.translatesAutoresizingMaskIntoConstraints = false
        dashboardWebView.allowsBackForwardNavigationGestures = false
        dashboardWebView.navigationDelegate = self
        dashboardWebView.configuration.userContentController.add(self, name: "ohMyWx")
        ActivityCenter.shared.workbench = self
        dashboardView.addSubview(dashboardWebView)
        effect.addSubview(dashboardView, positioned: .below, relativeTo: settingsView)
        NSLayoutConstraint.activate([
            dashboardView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            dashboardView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            dashboardView.topAnchor.constraint(equalTo: effect.topAnchor),
            dashboardView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            dashboardWebView.leadingAnchor.constraint(equalTo: dashboardView.leadingAnchor),
            dashboardWebView.trailingAnchor.constraint(equalTo: dashboardView.trailingAnchor),
            dashboardWebView.topAnchor.constraint(equalTo: dashboardView.topAnchor),
            dashboardWebView.bottomAnchor.constraint(equalTo: dashboardView.bottomAnchor),
        ])
        dashboardWebView.loadFileURL(DASHBOARD_UI, allowingReadAccessTo: RES)

        buildForm()
        // toast（底部居中，frame 定位）
        toastWrap.wantsLayer = true
        toastWrap.layer?.cornerRadius = 16
        toastWrap.layer?.backgroundColor = UI.toastBg.withAlphaComponent(0.9).cgColor
        toastWrap.isHidden = true
        toastWrap.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        toastLabel.font = .systemFont(ofSize: 13)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastWrap.addSubview(toastLabel)
        effect.addSubview(toastWrap)
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(workbenchDidResize),
                                               name: NSWindow.didResizeNotification, object: window)
        dbg("workbench init ok")
    }

    @objc private func workbenchDidResize() {
        let w = effect.bounds.width
        if w > 0 { assistantFP?.setEmbeddedWidth(w) }
    }

    @objc private func appDidBecomeActive() {
        if currentPage == .settings {
            refreshSendModeUI()
            refreshMicPermissionUI()
            refreshWhisperStatusUI()
        }
    }

    // ── 窗口位置记忆（坐标 + 尺寸 + 屏幕 UUID） ──
    private var windowStateURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OhMyWx/window-state.json")
    }

    private func screenUUID(_ screen: NSScreen) -> String? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(num.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    func saveWindowState() {
        guard window.isVisible, !window.isMiniaturized else { return }
        let f = window.frame
        let state: [String: Any] = [
            "x": f.origin.x, "y": f.origin.y,
            "width": f.size.width, "height": f.size.height,
            "screenUUID": window.screen.flatMap { screenUUID($0) } ?? "",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? FileManager.default.createDirectory(at: windowStateURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: windowStateURL, options: .atomic)
        }
    }

    private func restoreWindowFrame() {
        guard let data = try? Data(contentsOf: windowStateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = obj["x"] as? CGFloat, let y = obj["y"] as? CGFloat,
              let w = obj["width"] as? CGFloat, let h = obj["height"] as? CGFloat,
              let uuid = obj["screenUUID"] as? String,
              let scr = NSScreen.screens.first(where: { screenUUID($0) == uuid }) else {
            window.center()
            return
        }
        let vf = scr.visibleFrame
        let size = NSSize(width: min(max(800, w), vf.width - 20),
                          height: min(max(500, h), vf.height - 20))
        let origin = NSPoint(
            x: min(max(vf.minX + 10, x), vf.maxX - size.width - 10),
            y: min(max(vf.minY + 10, y), vf.maxY - size.height - 10)
        )
        window.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    @MainActor func show(activate: Bool = true) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        if activate { NSApp.activate(ignoringOtherApps: true) }
        if !cfgLoaded { loadCfg() }
    }

    /// 挂入助手视图树（默认整页，宽 = contentW）
    @MainActor func attachAssistant(_ fp: FloatPanel) {
        assistantFP = fp
        fp.onDataChanged = { [weak self] in
            wxOnMain { self?.refreshDashboardData() }
        }
        fp.onCalendarResult = { [weak self] _, msg in
            wxOnMain { self?.showDashboardToast(msg) }
        }
        let v = fp.assistantView
        assistantRoot = v
        effect.addSubview(v, positioned: .below, relativeTo: settingsView)
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            v.topAnchor.constraint(equalTo: effect.topAnchor),
            v.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        fp.setEmbeddedWidth(effect.bounds.width > 0 ? effect.bounds.width : contentW)
        v.isHidden = currentPage != .assistant
    }

    @MainActor func showDashboardView() {
        refreshDashboardData()
        transition(to: .dashboard)
    }

    /// 把 FloatPanel 维护的真实待确认数据（待办 / 日程 / 回复建议）推给 Dashboard WebView
    @MainActor func refreshDashboardData() {
        guard let fp = assistantFP else { return }
        var todos: [[String: Any]] = []
        var reminders: [[String: Any]] = []
        var suggestions: [[String: Any]] = []
        for item in fp.pendingItems {
            let base: [String: Any] = [
                "id": item.id,
                "talker": item.talker,
                "talkerName": item.talkerName.isEmpty ? item.talker : item.talkerName,
                "title": item.title,
                "source": item.subtitle,
                "createdAt": item.createdAt.timeIntervalSince1970 * 1000,
            ]
            switch item.kind {
            case "todo":
                var d = base
                d["owner"] = item.owner
                d["due"] = item.due
                d["priority"] = fp.sessionAnalyses[item.talker]?.todos
                    .first(where: { $0.title == item.title })?.priority ?? "中"
                todos.append(d)
            case "reminder":
                var d = base
                d["dt"] = item.dt
                d["notes"] = item.notes
                reminders.append(d)
            default:
                var d = base
                d["replies"] = item.replies
                d["sendStatus"] = item.sendStatus
                d["sendNote"] = item.sendNote
                suggestions.append(d)
            }
        }
        // 已写入日历的历史日程（供周历打点与选中回显）
        var written: [[String: Any]] = []
        if let data = try? Data(contentsOf: REMINDER_LOG),
           let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for rec in records where rec["outcome"] as? String == "written" {
                let t = rec["talker"] as? String ?? ""
                let cname = cleanName(fp.convs[t]?.name ?? "")
                written.append([
                    "id": rec["id"] as? String ?? UUID().uuidString,
                    "talker": t,
                    "talkerName": cname.isEmpty ? t : cname,
                    "title": rec["title"] as? String ?? "",
                    "dt": rec["datetime"] as? String ?? "",
                    "notes": rec["notes"] as? String ?? "",
                ])
            }
        }
        let convList = fp.convs.values.sorted { $0.lastTime > $1.lastTime }.prefix(6).map { c -> [String: Any] in
            let name = cleanName(c.name)
            return ["talker": c.talker, "name": name.isEmpty ? c.talker : name, "unread": c.unread]
        }
        let serviceStatus: [String: Any] = Services.shared.cliHealthy
            ? ["ok": true]
            : ["ok": false, "detail": "wx-cli 后台服务未运行。可能是重启后钥匙串锁定导致启动失败，请到 设置 → 通用 → 微信密钥 点「启动 wx-cli 服务」。"]
        let payload: [String: Any] = [
            "todos": todos,
            "reminders": reminders,
            "writtenReminders": written,
            "suggestions": suggestions,
            "conversations": convList,
            "commandSendMode": commandCenter.sendModeLabel,
            "voiceAutoExecute": commandCenter.voice.autoExecute,
            "voiceHotkeyLabel": GlobalHotKey.shared.shortcut.displayName,
            "serviceStatus": serviceStatus,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        dashboardWebView.evaluateJavaScript("window.updateDashboardData && window.updateDashboardData(\(json));",
                                            completionHandler: nil)
    }

    @MainActor func updateCommandState(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        dashboardWebView.evaluateJavaScript("window.updateCommandState && window.updateCommandState(\(json));",
                                            completionHandler: nil)
    }

    @MainActor func updateActivityCenter(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        dashboardWebView.evaluateJavaScript("window.updateActivityCenter && window.updateActivityCenter(\(json));",
                                            completionHandler: nil)
    }

    @MainActor func showDashboardToast(_ text: String) {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        dashboardWebView.evaluateJavaScript("window.showToast && window.showToast(\"\(escaped)\");",
                                            completionHandler: nil)
    }

    @MainActor func showSettingsView() {
        loadCfgIfNeeded()
        refreshSendModeUI()
        refreshMicPermissionUI()
        refreshCLIVersionWarning()
        transition(to: .settings)
    }

    /// 打开设置页时校验一次 wx-cli 版本。只提示不阻断：版本对不上通常是服务还在跑旧进程，
    /// 数据仍能用，但接口行为与本 App 预期的不一致。
    @MainActor func refreshCLIVersionWarning() {
        guard let label = cliVersionLabel else { return }
        Task { [weak self] in
            let (_, warning) = await Services.shared.checkCLIVersion()
            await wxMainAwait {
                guard let self, let label = self.cliVersionLabel else { return }
                if let warning {
                    label.stringValue = "⚠️ \(warning)。服务未随 App 更新，请重跑 dmg 里的 wx-cli服务安装/install_wxcli.sh。"
                    label.isHidden = false
                } else {
                    label.stringValue = ""
                    label.isHidden = true
                }
            }
        }
    }

    @MainActor func showAssistantView() {
        transition(to: .assistant)
    }

    @objc private func backToAssistant() {
        wxOnMain { self.showAssistantView() }
    }

    @objc private func backToDashboard() {
        wxOnMain { self.showDashboardView() }
    }

    @objc private func backToMaterials() {
        wxOnMain { self.showMaterialsView() }
    }

    @objc private func backToSettings() {
        wxOnMain { self.showSettingsView() }
    }

    // MARK: - 素材库管理页（安全文件白名单）
    func showMaterialsView() {
        reloadMaterialsUI()
        transition(to: .materials)
    }

    @MainActor private func buildMaterialsView() {
        materialsView = NSView(frame: .zero)
        materialsView.wantsLayer = true
        materialsView.translatesAutoresizingMaskIntoConstraints = false
        let header = NSView()
        header.wantsLayer = true
        header.translatesAutoresizingMaskIntoConstraints = false
        let title = lbl("素材库", 16, UI.text, .semibold)
        let sub = lbl("发送文件的安全白名单：只有导入这里的素材，指挥助手才能引用发送", 11.5, UI.dim)
        header.addSubview(title)
        header.addSubview(sub)

        let dashBtn = NSButton(title: "Dashboard", target: self, action: #selector(backToDashboard))
        dashBtn.bezelStyle = .rounded; dashBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        dashBtn.image = NSImage(systemSymbolName: "house", accessibilityDescription: "返回 Dashboard")
        dashBtn.image?.size = NSSize(width: 12, height: 12); dashBtn.imagePosition = .imageLeft
        let settingsBtn = NSButton(title: "配置", target: self, action: #selector(backToSettings))
        settingsBtn.bezelStyle = .rounded; settingsBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        settingsBtn.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "配置")
        settingsBtn.image?.size = NSSize(width: 12, height: 12); settingsBtn.imagePosition = .imageLeft
        let backBtn = NSButton(title: "‹ 返回聊天", target: self, action: #selector(backToAssistant))
        backBtn.bezelStyle = .rounded; backBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        [dashBtn, settingsBtn, backBtn].forEach {
            $0.contentTintColor = UI.text; $0.translatesAutoresizingMaskIntoConstraints = false; header.addSubview($0)
        }
        let sep = NSView(); sep.wantsLayer = true; sep.layer?.backgroundColor = UI.line.cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false; header.addSubview(sep)
        materialsView.addSubview(header)

        let mScroll = NSScrollView()
        mScroll.hasVerticalScroller = true; mScroll.scrollerStyle = .overlay
        mScroll.autohidesScrollers = true; mScroll.drawsBackground = false
        mScroll.translatesAutoresizingMaskIntoConstraints = false
        let clip = FlippedClipView(); clip.drawsBackground = false
        let docWrap = NSView(); docWrap.translatesAutoresizingMaskIntoConstraints = false
        mScroll.contentView = clip; mScroll.documentView = docWrap
        materialsStack = NSStackView()
        materialsStack.orientation = .vertical; materialsStack.alignment = .leading
        materialsStack.spacing = 10
        materialsStack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 40, right: 24)
        materialsStack.translatesAutoresizingMaskIntoConstraints = false
        docWrap.addSubview(materialsStack)
        // 注意：限宽 stack 的理想宽度约束优先级必须 < 750（如 250）：
        // ≥750 的理想宽度会被 NSScrollView.fittingSize 采纳为最小宽度并向上传导，锁死窗口缩小；
        // 而 <750 在 fittingSize 求解时可牺牲，宽屏仍撑满 820，窄窗口随视口压缩。
        let cap = materialsStack.widthAnchor.constraint(lessThanOrEqualToConstant: 820)
        let fill = materialsStack.widthAnchor.constraint(equalToConstant: 820)
        let trailCap = materialsStack.trailingAnchor.constraint(lessThanOrEqualTo: docWrap.trailingAnchor, constant: -12)
        fill.priority = .init(250); cap.isActive = true; fill.isActive = true; trailCap.isActive = true
        NSLayoutConstraint.activate([
            docWrap.widthAnchor.constraint(equalTo: mScroll.contentView.widthAnchor),
            docWrap.heightAnchor.constraint(equalTo: materialsStack.heightAnchor),
            materialsStack.topAnchor.constraint(equalTo: docWrap.topAnchor),
            materialsStack.bottomAnchor.constraint(equalTo: docWrap.bottomAnchor),
            materialsStack.leadingAnchor.constraint(equalTo: docWrap.leadingAnchor, constant: 16),
        ])

        // 左侧目录栏（全部素材 / 未分类 / 各文件夹）
        let sideCard = GlassCard()
        let sideTitle = lbl("目录", 12, UI.dim, .semibold)
        let addFolderBtn = NSButton(title: "", target: self, action: #selector(createMaterialFolderClicked))
        addFolderBtn.bezelStyle = .inline; addFolderBtn.isBordered = false
        addFolderBtn.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: "新建文件夹")
        addFolderBtn.image?.size = NSSize(width: 14, height: 14)
        addFolderBtn.contentTintColor = UI.blue; addFolderBtn.toolTip = "新建文件夹"
        addFolderBtn.translatesAutoresizingMaskIntoConstraints = false
        sideCard.addSubview(sideTitle); sideCard.addSubview(addFolderBtn)

        let sideScroll = NSScrollView()
        sideScroll.hasVerticalScroller = true; sideScroll.scrollerStyle = .overlay
        sideScroll.autohidesScrollers = true; sideScroll.drawsBackground = false
        sideScroll.translatesAutoresizingMaskIntoConstraints = false
        let sideClip = FlippedClipView(); sideClip.drawsBackground = false
        let sideDoc = NSView(); sideDoc.translatesAutoresizingMaskIntoConstraints = false
        sideScroll.contentView = sideClip; sideScroll.documentView = sideDoc
        materialsFolderStack = NSStackView()
        materialsFolderStack.orientation = .vertical; materialsFolderStack.alignment = .leading
        materialsFolderStack.spacing = 4
        materialsFolderStack.translatesAutoresizingMaskIntoConstraints = false
        sideDoc.addSubview(materialsFolderStack)
        NSLayoutConstraint.activate([
            sideDoc.widthAnchor.constraint(equalTo: sideScroll.contentView.widthAnchor),
            sideDoc.heightAnchor.constraint(equalTo: materialsFolderStack.heightAnchor),
            materialsFolderStack.topAnchor.constraint(equalTo: sideDoc.topAnchor),
            materialsFolderStack.bottomAnchor.constraint(equalTo: sideDoc.bottomAnchor),
            materialsFolderStack.leadingAnchor.constraint(equalTo: sideDoc.leadingAnchor),
            materialsFolderStack.widthAnchor.constraint(equalTo: sideDoc.widthAnchor),
        ])
        sideCard.addSubview(sideScroll)
        NSLayoutConstraint.activate([
            sideTitle.leadingAnchor.constraint(equalTo: sideCard.leadingAnchor, constant: 14),
            sideTitle.topAnchor.constraint(equalTo: sideCard.topAnchor, constant: 12),
            addFolderBtn.trailingAnchor.constraint(equalTo: sideCard.trailingAnchor, constant: -10),
            addFolderBtn.centerYAnchor.constraint(equalTo: sideTitle.centerYAnchor),
            addFolderBtn.widthAnchor.constraint(equalToConstant: 22),
            addFolderBtn.heightAnchor.constraint(equalToConstant: 22),
            sideScroll.leadingAnchor.constraint(equalTo: sideCard.leadingAnchor, constant: 8),
            sideScroll.trailingAnchor.constraint(equalTo: sideCard.trailingAnchor, constant: -8),
            sideScroll.topAnchor.constraint(equalTo: sideTitle.bottomAnchor, constant: 8),
            sideScroll.bottomAnchor.constraint(equalTo: sideCard.bottomAnchor, constant: -10),
        ])

        materialsView.addSubview(sideCard)
        materialsView.addSubview(mScroll)
        materialsView.isHidden = true
        effect.addSubview(materialsView, positioned: .above, relativeTo: settingsView)
        NSLayoutConstraint.activate([
            materialsView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            materialsView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            materialsView.topAnchor.constraint(equalTo: effect.topAnchor),
            materialsView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: materialsView.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: materialsView.trailingAnchor),
            header.topAnchor.constraint(equalTo: materialsView.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 56),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 28),
            title.topAnchor.constraint(equalTo: header.topAnchor, constant: 8),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            dashBtn.trailingAnchor.constraint(equalTo: settingsBtn.leadingAnchor, constant: -8),
            dashBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            settingsBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -15),
            settingsBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            backBtn.trailingAnchor.constraint(equalTo: dashBtn.leadingAnchor, constant: -8),
            backBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            sep.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),
            sideCard.leadingAnchor.constraint(equalTo: materialsView.leadingAnchor, constant: 20),
            sideCard.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            sideCard.bottomAnchor.constraint(equalTo: materialsView.bottomAnchor, constant: -20),
            sideCard.widthAnchor.constraint(equalToConstant: 204),
            mScroll.leadingAnchor.constraint(equalTo: sideCard.trailingAnchor, constant: 12),
            mScroll.trailingAnchor.constraint(equalTo: materialsView.trailingAnchor, constant: -16),
            mScroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            mScroll.bottomAnchor.constraint(equalTo: materialsView.bottomAnchor),
        ])
    }

    private var materialsFilter = "all"   // "all" | "uncategorized" | folderID
    private var materialsFolderStack: NSStackView!

    @MainActor private func reloadMaterialsUI() {
        guard materialsStack != nil else { return }
        for v in materialsStack.arrangedSubviews { materialsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        for v in materialsFolderStack.arrangedSubviews { materialsFolderStack.removeArrangedSubview(v); v.removeFromSuperview() }
        let allItems = MaterialStore.shared.list()
        let folderSummaries = MaterialStore.shared.listFolders()
        let uncategorized = MaterialStore.shared.uncategorizedCount()
        if materialsFilter != "all", materialsFilter != "uncategorized",
           !folderSummaries.contains(where: { $0.folder.id == materialsFilter }) {
            materialsFilter = "all"
        }
        func sizeText(_ bytes: Int64) -> String {
            bytes <= 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        let totalText = sizeText(MaterialStore.shared.totalSize())

        // 左侧目录项（普通视图 + 点击手势，选中文件夹时行内右侧显示重命名/删除图标，避免子按钮被父按钮吞掉点击）
        func addFolderRow(id: String, title: String, icon: String, count: Int, size: Int64, isFolder: Bool = false) {
            let selected = (materialsFilter == id)
            let rowView = NSView()
            rowView.wantsLayer = true; rowView.layer?.cornerRadius = 7
            rowView.layer?.backgroundColor = selected ? NSColor(calibratedRed: 0.86, green: 0.92, blue: 1.0, alpha: 1).cgColor : NSColor.clear.cgColor
            rowView.translatesAutoresizingMaskIntoConstraints = false
            rowView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(materialsFolderRowClicked(_:))))
            objc_setAssociatedObject(rowView, "folderKey", id, .OBJC_ASSOCIATION_COPY_NONATOMIC)

            let ic = NSImageView()
            ic.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
            ic.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            ic.contentTintColor = selected ? UI.blue : UI.dim
            ic.translatesAutoresizingMaskIntoConstraints = false
            let nameL = lbl(title, 12.5, selected ? UI.blue : UI.text, selected ? .semibold : .regular)
            nameL.lineBreakMode = .byTruncatingTail
            rowView.addSubview(ic); rowView.addSubview(nameL)
            materialsFolderStack.addArrangedSubview(rowView)
            NSLayoutConstraint.activate([
                rowView.widthAnchor.constraint(equalTo: materialsFolderStack.widthAnchor),
                rowView.heightAnchor.constraint(equalToConstant: 30),
                ic.leadingAnchor.constraint(equalTo: rowView.leadingAnchor, constant: 8),
                ic.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                ic.widthAnchor.constraint(equalToConstant: 14),
                nameL.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 6),
                nameL.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
            ])
            if isFolder && selected {
                let delBtn = NSButton(title: "", target: self, action: #selector(removeFolderFromSidebar(_:)))
                let renBtn = NSButton(title: "", target: self, action: #selector(renameFolderFromSidebar(_:)))
                for (b, sym, tip) in [(delBtn, "trash", "删除文件夹"), (renBtn, "pencil", "重命名文件夹")] {
                    b.bezelStyle = .inline; b.isBordered = false
                    b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
                    b.image?.size = NSSize(width: 11, height: 11)
                    b.contentTintColor = sym == "trash" ? UI.red : UI.blue
                    b.toolTip = tip; b.translatesAutoresizingMaskIntoConstraints = false
                    b.wantsLayer = true; b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
                    b.layer?.cornerRadius = 4
                    objc_setAssociatedObject(b, "folderKey", id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    rowView.addSubview(b)
                }
                NSLayoutConstraint.activate([
                    delBtn.trailingAnchor.constraint(equalTo: rowView.trailingAnchor, constant: -6),
                    delBtn.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                    delBtn.widthAnchor.constraint(equalToConstant: 20), delBtn.heightAnchor.constraint(equalToConstant: 20),
                    renBtn.trailingAnchor.constraint(equalTo: delBtn.leadingAnchor, constant: -2),
                    renBtn.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                    renBtn.widthAnchor.constraint(equalToConstant: 20), renBtn.heightAnchor.constraint(equalToConstant: 20),
                    nameL.trailingAnchor.constraint(lessThanOrEqualTo: renBtn.leadingAnchor, constant: -6),
                ])
            } else {
                let cntL = lbl("\(count) · \(sizeText(size))", 10.5, selected ? UI.blue : UI.dim)
                rowView.addSubview(cntL)
                NSLayoutConstraint.activate([
                    cntL.trailingAnchor.constraint(equalTo: rowView.trailingAnchor, constant: -8),
                    cntL.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                    nameL.trailingAnchor.constraint(lessThanOrEqualTo: cntL.leadingAnchor, constant: -6),
                ])
            }
        }
        addFolderRow(id: "all", title: "全部素材", icon: "tray.full", count: allItems.count, size: MaterialStore.shared.totalSize())
        addFolderRow(id: "uncategorized", title: "未分类", icon: "doc", count: uncategorized.count, size: uncategorized.size)
        if !folderSummaries.isEmpty {
            let sep = NSView(); sep.wantsLayer = true; sep.layer?.backgroundColor = UI.line.cgColor
            sep.translatesAutoresizingMaskIntoConstraints = false
            materialsFolderStack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: materialsFolderStack.widthAnchor, constant: -8).isActive = true
            sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        for fs in folderSummaries {
            addFolderRow(id: fs.folder.id, title: fs.folder.name, icon: "folder.fill", count: fs.count, size: fs.size, isFolder: true)
        }

        // 右侧工具条：当前目录统计 + 导入文件
        let filtered: [MaterialItem]
        let currentTitle: String
        if materialsFilter == "uncategorized" {
            filtered = MaterialStore.shared.list(folderId: nil, uncategorizedOnly: true)
            currentTitle = "未分类"
        } else if materialsFilter != "all", let f = MaterialStore.shared.folder(id: materialsFilter) {
            filtered = MaterialStore.shared.list(folderId: materialsFilter, uncategorizedOnly: false)
            currentTitle = f.name
        } else {
            filtered = allItems
            currentTitle = "全部素材"
        }
        let toolbar = NSStackView()
        toolbar.orientation = .horizontal; toolbar.spacing = 8; toolbar.alignment = .centerY
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        let fSize = sizeText(filtered.reduce(0) { $0 + $1.size })
        let summary = lbl("\(currentTitle) · \(filtered.count) 个素材 · 占用 \(fSize)（全库总占用 \(totalText)）", 12, UI.dim)
        let importBtn = NSButton(title: "＋ 导入文件", target: self, action: #selector(importMaterialsClicked))
        importBtn.bezelStyle = .rounded; importBtn.font = .systemFont(ofSize: 12.5, weight: .semibold)
        importBtn.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "导入文件")
        importBtn.image?.size = NSSize(width: 13, height: 13); importBtn.imagePosition = .imageLeft
        importBtn.contentTintColor = UI.green; importBtn.translatesAutoresizingMaskIntoConstraints = false
        summary.setContentHuggingPriority(.defaultLow, for: .horizontal)
        importBtn.setContentHuggingPriority(.required, for: .horizontal)
        toolbar.addArrangedSubview(summary)
        toolbar.addArrangedSubview(importBtn)
        materialsStack.addArrangedSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.widthAnchor.constraint(equalTo: materialsStack.widthAnchor, constant: -28),   // 扣除 edgeInsets 左4右24，避免 W == W + 28 required 死结
            summary.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            importBtn.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            importBtn.widthAnchor.constraint(equalToConstant: 108),
        ])

        if materialsFilter != "all", materialsFilter != "uncategorized" {
            let fTip = hint("提示：当前处于文件夹视图，新导入素材会自动归入该文件夹；选中左侧文件夹后可在目录行右侧重命名或删除。", size: 11.5)
            materialsStack.addArrangedSubview(fTip)
        }

        if filtered.isEmpty {
            let card = GlassCard()
            let msg = allItems.isEmpty
                ? "还没有素材。\n\n点击上方「＋ 导入文件」，选择常用的图片或文件并取一个名字（例如「产品介绍PPT」「报价单模板」）。\n也可以先点「＋ 文件夹」按用途分类（如「产品资料」「报价模板」）。"
                : "这个分类下还没有素材。\n\n点击上方「＋ 导入文件」直接导入到此分类，或点素材行的「归类」把已有素材移动过来。"
            let tip = hint(msg, size: 12.5)
            card.addSubview(tip)
            materialsStack.addArrangedSubview(card)
            NSLayoutConstraint.activate([
                tip.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
                tip.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
                tip.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
                tip.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
                card.widthAnchor.constraint(equalTo: materialsStack.widthAnchor, constant: -28),
            ])
            return
        }
        let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"
        for item in filtered {
            let row = GlassCard()
            row.wantsLayer = true
            let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 42, height: 42))
            icon.wantsLayer = true; icon.layer?.cornerRadius = 8; icon.layer?.masksToBounds = true
            let fileURL = MaterialStore.shared.fileURL(for: item)
            if item.kind == "image", let img = NSImage(contentsOf: fileURL) {
                icon.image = img; icon.imageScaling = .scaleProportionallyUpOrDown
            } else {
                icon.image = NSWorkspace.shared.icon(forFile: fileURL.path)
                icon.imageScaling = .scaleProportionallyDown
            }
            icon.translatesAutoresizingMaskIntoConstraints = false
            let nameLab = lbl(item.name, 13.5, UI.text, .semibold)
            let copyBtn = NSButton(title: "", target: self, action: #selector(copyMaterialNameClicked(_:)))
            copyBtn.bezelStyle = .inline; copyBtn.isBordered = false
            copyBtn.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制素材名")
            copyBtn.image?.size = NSSize(width: 12, height: 12)
            copyBtn.contentTintColor = UI.dim
            copyBtn.toolTip = "复制素材名「\(item.name)」"
            objc_setAssociatedObject(copyBtn, "materialName", item.name, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            copyBtn.translatesAutoresizingMaskIntoConstraints = false
            let meta = lbl("\(item.originalName) · \(item.sizeText) · 入库于 \(df.string(from: item.createdAt))", 11.5, UI.dim)
            let kindTag = lbl(item.kind == "image" ? "图片" : "文件", 10.5, item.kind == "image" ? UI.green : UI.blue, .medium)
            let renameBtn = NSButton(title: "重命名", target: self, action: #selector(renameMaterialClicked(_:)))
            let moveBtn = NSButton(title: "归类", target: self, action: #selector(moveMaterialClicked(_:)))
            let revealBtn = NSButton(title: "Finder 显示", target: self, action: #selector(revealMaterialClicked(_:)))
            let removeBtn = NSButton(title: "移除", target: self, action: #selector(removeMaterialClicked(_:)))
            [renameBtn, moveBtn, revealBtn, removeBtn].forEach { b in
                b.bezelStyle = .rounded; b.font = .systemFont(ofSize: 11.5)
                objc_setAssociatedObject(b, "materialID", item.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                b.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(b)
            }
            removeBtn.contentTintColor = UI.red
            row.addSubview(icon); row.addSubview(nameLab); row.addSubview(copyBtn)
            row.addSubview(kindTag); row.addSubview(meta)
            materialsStack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: materialsStack.widthAnchor, constant: -28),
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 68),
                icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 42),
                icon.heightAnchor.constraint(equalToConstant: 42),
                nameLab.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
                nameLab.topAnchor.constraint(equalTo: row.topAnchor, constant: 13),
                copyBtn.leadingAnchor.constraint(equalTo: nameLab.trailingAnchor, constant: 6),
                copyBtn.centerYAnchor.constraint(equalTo: nameLab.centerYAnchor),
                copyBtn.widthAnchor.constraint(equalToConstant: 18),
                copyBtn.heightAnchor.constraint(equalToConstant: 18),
                kindTag.leadingAnchor.constraint(equalTo: copyBtn.trailingAnchor, constant: 6),
                kindTag.centerYAnchor.constraint(equalTo: nameLab.centerYAnchor),
                meta.leadingAnchor.constraint(equalTo: nameLab.leadingAnchor),
                meta.topAnchor.constraint(equalTo: nameLab.bottomAnchor, constant: 4),
                meta.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -10),
                removeBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                removeBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                revealBtn.trailingAnchor.constraint(equalTo: removeBtn.leadingAnchor, constant: -8),
                revealBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                moveBtn.trailingAnchor.constraint(equalTo: revealBtn.leadingAnchor, constant: -8),
                moveBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                renameBtn.trailingAnchor.constraint(equalTo: moveBtn.leadingAnchor, constant: -8),
                renameBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                meta.trailingAnchor.constraint(lessThanOrEqualTo: renameBtn.leadingAnchor, constant: -12),
            ])
        }
    }

    @MainActor @objc private func materialsFolderRowClicked(_ sender: NSClickGestureRecognizer) {
        guard let rowView = sender.view,
              let key = objc_getAssociatedObject(rowView, "folderKey") as? String else { return }
        materialsFilter = key
        reloadMaterialsUI()
    }

    /// 素材/文件夹命名输入框：加宽并支持多行换行，长文件名可完整显示，默认全选便于直接覆盖
    @MainActor private func makeMaterialNameField(_ text: String) -> NSTextField {
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 40))
        input.stringValue = text
        input.font = .systemFont(ofSize: 13)
        input.maximumNumberOfLines = 3
        input.cell?.wraps = true
        input.cell?.isScrollable = false
        input.lineBreakMode = .byWordWrapping
        input.selectText(nil)
        return input
    }

    @MainActor @objc private func renameFolderFromSidebar(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "folderKey") as? String,
              let folder = MaterialStore.shared.folder(id: id) else { return }
        let alert = NSAlert(); alert.messageText = "重命名文件夹"
        let input = makeMaterialNameField(folder.name)
        alert.accessoryView = input
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try MaterialStore.shared.renameFolder(id: folder.id, to: input.stringValue); reloadMaterialsUI() }
        catch { showDashboardToast(error.localizedDescription) }
    }

    @MainActor @objc private func removeFolderFromSidebar(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "folderKey") as? String,
              let folder = MaterialStore.shared.folder(id: id) else { return }
        let count = MaterialStore.shared.list(folderId: folder.id, uncategorizedOnly: false).count
        let alert = NSAlert()
        alert.messageText = "删除文件夹「\(folder.name)」？"
        alert.informativeText = "仅删除这个分类，里面的 \(count) 个素材会保留并移回「未分类」，不会删除任何文件。"
        alert.addButton(withTitle: "删除文件夹"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            MaterialStore.shared.removeFolder(id: folder.id)
            if materialsFilter == id { materialsFilter = "all" }
            reloadMaterialsUI()
        }
    }

    @MainActor @objc private func createMaterialFolderClicked() {
        let alert = NSAlert(); alert.messageText = "新建素材文件夹"
        alert.informativeText = "用于按用途分类（如「产品资料」「报价模板」），仅做逻辑归类，不会移动磁盘文件。"
        let input = makeMaterialNameField("")
        alert.accessoryView = input
        alert.addButton(withTitle: "创建"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let f = try MaterialStore.shared.createFolder(input.stringValue)
            materialsFilter = f.id
            reloadMaterialsUI()
        } catch { showDashboardToast(error.localizedDescription) }
    }

    @MainActor @objc private func moveMaterialClicked(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "materialID") as? String else { return }
        let menu = NSMenu(title: "归类到")
        let unc = NSMenuItem(title: "未分类", action: #selector(moveMaterialMenuPicked(_:)), keyEquivalent: "")
        unc.target = self; unc.representedObject = ["item": id, "folder": NSNull()]
        menu.addItem(unc)
        let folders = MaterialStore.shared.listFolders()
        if !folders.isEmpty { menu.addItem(.separator()) }
        for fs in folders {
            let mi = NSMenuItem(title: fs.folder.name, action: #selector(moveMaterialMenuPicked(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = ["item": id, "folder": fs.folder.id]
            menu.addItem(mi)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.width / 2, y: sender.bounds.maxY + 4), in: sender)
    }

    @MainActor @objc private func moveMaterialMenuPicked(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let itemId = info["item"] as? String else { return }
        let folderId = info["folder"] as? String
        MaterialStore.shared.move(itemId: itemId, toFolder: folderId)
        reloadMaterialsUI()
    }

    @MainActor @objc private func importMaterialsClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择要加入素材库的文件"
        panel.message = "文件会复制到本地素材库（支持图片和文件，单个不超过 10MB）"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let limit = MaterialStore.maxFileSize
        let sizeFmt = ByteCountFormatter()
        sizeFmt.countStyle = .file
        var urls: [URL] = []
        var oversized: [String] = []
        for url in panel.urls {
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if size > limit {
                let mb = String(format: "%.1f MB", Double(size) / 1024.0 / 1024.0)
                oversized.append("· \(url.lastPathComponent)（\(mb)）")
            } else {
                urls.append(url)
            }
        }
        if !oversized.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "以下文件超过 10MB 上限，无法导入"
            alert.informativeText = oversized.prefix(8).joined(separator: "\n") + (oversized.count > 8 ? "\n等共 \(oversized.count) 个文件" : "")
            alert.addButton(withTitle: urls.isEmpty ? "知道了" : "继续导入其余文件")
            _ = alert.runModal()
        }
        if urls.count > 10 {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "单次最多导入 10 个素材"
            alert.informativeText = "已忽略超出数量的 \(urls.count - 10) 个文件，本次仅处理前 10 个。"
            alert.addButton(withTitle: "继续")
            _ = alert.runModal()
        }
        let urlsToImport = Array(urls.prefix(10))
        guard !urlsToImport.isEmpty else { return }
        var imported = 0
        for (idx, url) in urlsToImport.enumerated() {
            let defaultName = url.deletingPathExtension().lastPathComponent
            let alert = NSAlert()
            alert.messageText = urlsToImport.count > 1 ? "为第 \(idx + 1)/\(urlsToImport.count) 个文件命名" : "为素材命名"
            alert.informativeText = "原始文件：\(url.lastPathComponent)\n指挥助手将按这个名字引用它，例如「把素材库里的 XX 发给 张三」。"
            let input = makeMaterialNameField(defaultName)
            alert.accessoryView = input
            alert.addButton(withTitle: idx == 0 ? "导入" : "导入并继续")
            alert.addButton(withTitle: "跳过")
            if alert.runModal() == .alertFirstButtonReturn {
                do {
                    let item = try MaterialStore.shared.importFile(url, name: input.stringValue)
                    if materialsFilter != "all", materialsFilter != "uncategorized" {
                        MaterialStore.shared.move(itemId: item.id, toFolder: materialsFilter)
                    }
                    imported += 1
                    showDashboardToast("已导入素材「\(item.name)」")
                } catch {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = "素材导入失败"
                    errAlert.informativeText = error.localizedDescription
                    errAlert.addButton(withTitle: "知道了")
                    _ = errAlert.runModal()
                }
            }
        }
        reloadMaterialsUI()
        if imported > 0 { DeskNotifier.notify(title: "OhMyWx · 素材库", body: "已成功导入 \(imported) 个素材。") }
    }

    @MainActor @objc private func copyMaterialNameClicked(_ sender: NSButton) {
        guard let name = objc_getAssociatedObject(sender, "materialName") as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(name, forType: .string)
        showDashboardToast("已复制素材名「\(name)」，可直接粘贴到指挥助手")
    }

    @MainActor @objc private func renameMaterialClicked(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "materialID") as? String,
              let item = MaterialStore.shared.item(id: id) else { return }
        let alert = NSAlert(); alert.messageText = "重命名素材"
        let input = makeMaterialNameField(item.name)
        alert.accessoryView = input
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            do { try MaterialStore.shared.rename(id: id, to: input.stringValue); reloadMaterialsUI() }
            catch { showDashboardToast(error.localizedDescription) }
        }
    }

    @MainActor @objc private func revealMaterialClicked(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "materialID") as? String,
              let item = MaterialStore.shared.item(id: id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([MaterialStore.shared.fileURL(for: item)])
    }

    @MainActor @objc private func removeMaterialClicked(_ sender: NSButton) {
        guard let id = objc_getAssociatedObject(sender, "materialID") as? String,
              let item = MaterialStore.shared.item(id: id) else { return }
        let alert = NSAlert()
        alert.messageText = "移除素材「\(item.name)」？"
        alert.informativeText = "素材文件会移入系统回收站（可恢复），之后指挥助手将无法再发送该素材。"
        alert.addButton(withTitle: "移入回收站"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            MaterialStore.shared.remove(id: id)
            reloadMaterialsUI()
            showDashboardToast("已移除素材「\(item.name)」")
        }
    }

    private func loadCfgIfNeeded() {
        if !cfgLoaded { loadCfg() }
    }

    private func view(for page: Page) -> NSView? {
        switch page {
        case .dashboard: return dashboardView
        case .assistant: return assistantRoot
        case .materials: return materialsView
        case .settings: return settingsView
        }
    }

    private func transition(to page: Page) {
        guard page != currentPage else {
            view(for: page)?.isHidden = false
            return
        }
        let incoming = view(for: page)
        let outgoing = view(for: currentPage)
        currentPage = page
        incoming?.isHidden = false
        incoming?.alphaValue = 0
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            incoming?.animator().alphaValue = 1
            outgoing?.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak outgoing] in
            outgoing?.isHidden = true
            outgoing?.alphaValue = 1
            if let self { self.effect.addSubview(self.toastWrap, positioned: .above, relativeTo: nil) }
        })
    }

    // ── 构建小工具 ──
    private func lbl(_ s: String, _ size: CGFloat = 12, _ color: NSColor = UI.dim, _ weight: NSFont.Weight = .regular) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }
    private func hint(_ s: String, size: CGFloat = 11) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: size)
        l.textColor = UI.dim
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }
    private func field(_ placeholder: String) -> NSTextField {
        let f = NSTextField()
        f.placeholderString = placeholder
        f.font = .systemFont(ofSize: 13)
        f.translatesAutoresizingMaskIntoConstraints = false
        return f
    }
    private func spacer() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.init(250), for: .horizontal)
        return v
    }
    /// 分隔线：必须先 addArrangedSubview 建立共同祖先，再激活宽度约束，否则抛 NSException 中断启动
    private func addDivider(to parent: NSStackView) {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = UI.border.cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        parent.addArrangedSubview(v)
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        v.widthAnchor.constraint(equalTo: parent.widthAnchor).isActive = true
    }
    private func textArea(_ h: CGFloat) -> (NSScrollView, NSTextView) {
        let sv = NSScrollView()
        sv.borderType = .bezelBorder
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        let tv = NSTextView()
        tv.minSize = NSSize(width: 0, height: h)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.font = .systemFont(ofSize: 13)
        tv.isEditable = true
        tv.isRichText = false
        sv.documentView = tv
        sv.heightAnchor.constraint(equalToConstant: h).isActive = true
        return (sv, tv)
    }
    /// 玻璃卡片 + 标题行（标题 + 弹性spacer + tag/badge）；按 tab 归档，切换时再挂载到主 stack
    private func card(_ title: String, tab: Int = 0, tagView: NSTextField? = nil, tag: String? = nil, tagColor: NSColor? = nil) -> (GlassCard, NSStackView) {
        let c = GlassCard()
        let st = NSStackView()
        st.orientation = .vertical
        st.alignment = .leading
        st.spacing = 8
        st.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: c.topAnchor, constant: 18),
            st.bottomAnchor.constraint(equalTo: c.bottomAnchor, constant: -18),
            st.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 20),
            st.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -20),
        ])
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(lbl(title, 13, UI.text, .semibold))
        row.addArrangedSubview(spacer())
        if let tagView { row.addArrangedSubview(tagView) }
        else if let tag { row.addArrangedSubview(lbl(tag, 11, tagColor ?? UI.dim)) }
        st.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        settingsTabCards[tab].append(c)
        return (c, st)
    }

    // MARK: - 多 Bot 管理（优先级 = 数组顺序，agents[0] 最高，无全局兜底）
    private func buildAgentManagerCard() {
        let (_, aSt) = card("AI数字员工信息", tab: 0, tag: "按顺序优先匹配 · 未命中不触发自动化")
        aSt.addArrangedSubview(hint("当前 AI数字员工独立配置下方模型、知识库、建议回复 / 日历提醒 / 待办与总结。同一功能多个 AI数字员工命中时按列表顺序取第一个；不会回退到全局默认配置。"))

        let nameRow = NSStackView()
        nameRow.orientation = .horizontal; nameRow.spacing = 8; nameRow.alignment = .centerY
        nameRow.translatesAutoresizingMaskIntoConstraints = false
        nameRow.addArrangedSubview(lbl("名称", 12))
        agentNameField.placeholderString = "例如：VIP 客户助手 / 工作群客服"
        agentNameField.font = .systemFont(ofSize: 12.5)
        agentNameField.translatesAutoresizingMaskIntoConstraints = false
        agentNameField.target = self
        agentNameField.action = #selector(agentNameEdited)
        nameRow.addArrangedSubview(agentNameField)
        agentNameField.widthAnchor.constraint(equalTo: nameRow.widthAnchor, constant: -44).isActive = true
        aSt.addArrangedSubview(nameRow)
        nameRow.widthAnchor.constraint(equalTo: aSt.widthAnchor).isActive = true

        let switchRow = NSStackView()
        switchRow.orientation = .horizontal; switchRow.spacing = 8; switchRow.alignment = .centerY
        switchRow.translatesAutoresizingMaskIntoConstraints = false
        agentEnabledCheck.title = "启用该 AI数字员工（保存后参与自动匹配）"
        switchRow.addArrangedSubview(agentEnabledCheck)
        switchRow.addArrangedSubview(spacer())
        aSt.addArrangedSubview(switchRow)
        switchRow.widthAnchor.constraint(equalTo: aSt.widthAnchor).isActive = true
        agentEnabledCheck.target = self
        agentEnabledCheck.action = #selector(switchToggled)
        agentEnabledCheck.font = .systemFont(ofSize: 12)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal; btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        func mgrBtn(_ title: String, _ sel: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: sel)
            b.bezelStyle = .rounded; b.font = .systemFont(ofSize: 11.5)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }
        btnRow.addArrangedSubview(mgrBtn("新建", #selector(addAgentTapped)))
        btnRow.addArrangedSubview(mgrBtn("复制", #selector(duplicateAgentTapped)))
        agentDeleteBtn = mgrBtn("删除", #selector(deleteAgentTapped))
        btnRow.addArrangedSubview(agentDeleteBtn)
        btnRow.addArrangedSubview(spacer())
        agentUpBtn = mgrBtn("↑ 上移", #selector(moveAgentUpTapped))
        agentDownBtn = mgrBtn("↓ 下移", #selector(moveAgentDownTapped))
        agentUpBtn.toolTip = "提高执行优先级：同一功能命中多个 AI数字员工时，只执行顺位最靠前的一个"
        agentDownBtn.toolTip = "降低执行优先级（移至末尾）"
        agentOrderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        agentOrderLabel.textColor = UI.blue
        btnRow.addArrangedSubview(agentOrderLabel)
        btnRow.addArrangedSubview(hint("顺位（数字越小越优先）", size: 11))
        btnRow.addArrangedSubview(agentUpBtn)
        btnRow.addArrangedSubview(agentDownBtn)
        aSt.addArrangedSubview(btnRow)
        btnRow.widthAnchor.constraint(equalTo: aSt.widthAnchor).isActive = true

        agentScopeHint.font = .systemFont(ofSize: 11)
        agentScopeHint.textColor = UI.warn
        agentScopeHint.translatesAutoresizingMaskIntoConstraints = false
        aSt.addArrangedSubview(agentScopeHint)
        agentScopeHint.widthAnchor.constraint(equalTo: aSt.widthAnchor).isActive = true
    }

    /// Bot 级统一适用范围：建议回复 / 日历提醒 / 待办与重要总结共用同一套好友与群聊过滤条件
    private func buildBotScopeCard() {
        let (_, sSt) = card("适用范围", tab: 0, tag: "建议回复 / 日历提醒 / 待办与总结共用")
        botScope = AutoScopeEditor(prefix: "scope", titleText: "好友消息与群聊消息过滤（当前 AI数字员工的全部自动化统一遵从）",
                                   actionTarget: self, action: #selector(switchToggled))
        sSt.addArrangedSubview(botScope)
        botScope.widthAnchor.constraint(equalTo: sSt.widthAnchor).isActive = true
        sSt.addArrangedSubview(hint("好友标签或群名关键字留空即为全量匹配；建议回复、日历提醒、待办与重要总结均只在命中的会话中触发。\n好友标签有 30 秒本地缓存，刚修改的标签最多 30 秒后生效；若在手机上改标签，需等 Mac 微信同步到本地后才可读取。"))
    }

    // MARK: - Bot 摘要卡片列表（默认页 → 点击卡片进入编辑页）
    private var botListItemsStack: NSStackView?
    private var botListTitleLabel: NSTextField?
    private var botEditorTitleLabel: NSTextField?

    // MARK: - Agent 调试弹窗
    private var debugWindow: NSWindow?
    private var debugMessages: [[String: Any]] = []
    private var debugMessageListStack: NSStackView?
    private var debugInputField: NSTextField?
    private var debugIncomingRadio: NSButton?
    private var debugOutgoingRadio: NSButton?
    private var debugResultTextView: NSTextView?
    private var debugStatusLabel: NSTextField?
    private var debugLastGeneratedReply: String = ""
    private var debugMessageRowViews: [NSView] = []  // 跟踪已添加的行视图，支持增量追加
    private var debugAttachBtn: NSButton?

    /// 只创建一次卡片外壳并缓存约束；不注册进 settingsTabCards，避免打乱 [0]=信息 [1]=执行记录 [2...]=表单 的索引
    private func buildBotListCard() {
        let c = GlassCard()
        let st = NSStackView()
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 10
        st.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: c.topAnchor, constant: 18),
            st.bottomAnchor.constraint(equalTo: c.bottomAnchor, constant: -18),
            st.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 20),
            st.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -20),
        ])

        let header = NSStackView()
        header.orientation = .horizontal; header.spacing = 8; header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        let titleLbl = lbl("AI数字员工列表", 13, UI.text, .semibold)
        botListTitleLabel = titleLbl
        header.addArrangedSubview(titleLbl)
        header.addArrangedSubview(spacer())
        let addBtn = NSButton(title: "＋ 新建 AI数字员工", target: self, action: #selector(addAgentTapped))
        addBtn.bezelStyle = .rounded
        addBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        addBtn.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(addBtn)
        st.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let tip = hint("按优先级从高到低排列，同一功能命中多个 AI数字员工时取第一个；未命中不触发自动化。点击卡片进入编辑。")
        st.addArrangedSubview(tip)
        tip.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let items = NSStackView()
        items.orientation = .vertical; items.alignment = .leading; items.spacing = 10
        items.translatesAutoresizingMaskIntoConstraints = false
        st.addArrangedSubview(items)
        items.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        botListItemsStack = items
        botListCard = c
        rebuildBotListItems()
    }

    private func rebuildBotListItems() {
        guard let items = botListItemsStack else { return }
        for v in items.arrangedSubviews {
            items.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        botListTitleLabel?.stringValue = agents.isEmpty ? "AI数字员工列表" : "AI数字员工列表（\(agents.count)）"

        if agents.isEmpty {
            let empty = GlassCard()
            empty.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.025).cgColor
            empty.layer?.borderColor = UI.line.cgColor
            let el = hint("还没有任何 AI数字员工。点击右上角「＋ 新建 AI数字员工」创建第一个自动化助手，配置模型、适用范围与建议回复 / 提醒 / 待办后保存生效。", size: 12)
            el.alignment = .center
            empty.addSubview(el)
            NSLayoutConstraint.activate([
                el.topAnchor.constraint(equalTo: empty.topAnchor, constant: 22),
                el.bottomAnchor.constraint(equalTo: empty.bottomAnchor, constant: -22),
                el.leadingAnchor.constraint(equalTo: empty.leadingAnchor, constant: 20),
                el.trailingAnchor.constraint(equalTo: empty.trailingAnchor, constant: -20),
            ])
            items.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
            return
        }

        for (i, ag) in agents.enumerated() {
            let card = makeBotSummaryCard(ag, index: i)
            items.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
        }
    }

    private func makeBotSummaryCard(_ ag: [String: Any], index i: Int) -> BotSummaryCard {
        let card = BotSummaryCard()
        card.onTap = { [weak self] in self?.openBotEditor(i) }
        let st = NSStackView()
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 6
        st.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            st.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            st.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            st.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
        ])

        func miniBtn(_ title: String, _ sel: Selector, _ enabled: Bool = true, tip: String = "") -> NSButton {
            let b = NSButton(title: title, target: self, action: sel)
            b.tag = i
            b.bezelStyle = .rounded
            b.font = .systemFont(ofSize: 11)
            b.isEnabled = enabled
            b.toolTip = tip
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }

        let top = NSStackView()
        top.orientation = .horizontal; top.spacing = 8; top.alignment = .centerY
        top.translatesAutoresizingMaskIntoConstraints = false
        let enabled = (ag["enabled"] as? Bool) ?? true
        let name = (ag["name"] as? String ?? "").isEmpty ? "未命名 AI数字员工" : (ag["name"] as? String ?? "未命名 AI数字员工")
        top.addArrangedSubview(lbl("#\(i + 1)", 12, UI.dim, .medium))
        top.addArrangedSubview(lbl(name, 13, enabled ? UI.text : UI.dim, .semibold))
        let stateBadge = lbl(enabled ? "已启用" : "已停用", 10.5, enabled ? UI.green : UI.dim, .medium)
        top.addArrangedSubview(stateBadge)
        let sw = NSButton(checkboxWithTitle: "启用", target: self, action: #selector(botListEnabledToggled))
        sw.tag = i
        sw.state = enabled ? .on : .off
        sw.font = .systemFont(ofSize: 11)
        sw.translatesAutoresizingMaskIntoConstraints = false
        top.addArrangedSubview(sw)
        top.addArrangedSubview(spacer())
        top.addArrangedSubview(miniBtn("↑", #selector(botListMoveUpTapped), i > 0, tip: "上移提高优先级"))
        top.addArrangedSubview(miniBtn("↓", #selector(botListMoveDownTapped), i < agents.count - 1, tip: "下移降低优先级"))
        top.addArrangedSubview(miniBtn("复制", #selector(botListDuplicateTapped), true, tip: "复制该 AI数字员工配置"))
        top.addArrangedSubview(miniBtn("删除", #selector(botListDeleteTapped), true, tip: "删除该 AI数字员工（保存后生效）"))
        let editBtn = NSButton(title: "编辑 ›", target: self, action: #selector(botListEditTapped))
        editBtn.tag = i
        editBtn.bezelStyle = .rounded
        editBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        editBtn.contentTintColor = UI.blue
        editBtn.translatesAutoresizingMaskIntoConstraints = false
        top.addArrangedSubview(editBtn)
        st.addArrangedSubview(top)
        top.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let prov = ag["provider"] as? String ?? "deepseek"
        let model = (ag["model"] as? String ?? "").isEmpty ? "未设置模型" : (ag["model"] as? String ?? "")
        var feats: [String] = []
        if (ag["auto_suggest"] as? Bool) ?? false { feats.append("建议回复") }
        if (ag["auto_reminder"] as? Bool) ?? false { feats.append("日历提醒") }
        if ((ag["auto_todos"] as? Bool) ?? false) || ((ag["auto_summary"] as? Bool) ?? false) { feats.append("待办/总结") }
        let metaRow = NSStackView()
        metaRow.orientation = .horizontal; metaRow.spacing = 12; metaRow.alignment = .centerY
        metaRow.translatesAutoresizingMaskIntoConstraints = false
        metaRow.addArrangedSubview(lbl("模型：\(prov) / \(model)", 11.5, UI.dim))
        metaRow.addArrangedSubview(lbl("功能：\(feats.isEmpty ? "未开启任何自动化" : feats.joined(separator: " · "))", 11.5, feats.isEmpty ? UI.warn : UI.footText))
        metaRow.addArrangedSubview(spacer())
        st.addArrangedSubview(metaRow)
        metaRow.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        if feats.isEmpty {
            st.addArrangedSubview(hint("该 AI数字员工未开启任何功能，即使范围匹配也不会执行自动化。"))
        } else {
            var scopeLines: [String] = []
            for (title, featPrefix, featOn) in [
                ("建议回复", "auto_suggest", (ag["auto_suggest"] as? Bool) ?? false),
                ("日历提醒", "auto_reminder", (ag["auto_reminder"] as? Bool) ?? false),
                ("待办/总结", "auto_insights", ((ag["auto_todos"] as? Bool) ?? false) || ((ag["auto_summary"] as? Bool) ?? false)),
            ] where featOn {
                scopeLines.append("\(title)：\(botScopeSummary(ag, prefix: featPrefix))")
            }
            for line in scopeLines {
                let l = hint(line, size: 11.5)
                l.textColor = UI.footText
                st.addArrangedSubview(l)
                l.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            }
            let warnText = agentScopeWarning(ag, index: i)
            if warnText.hasPrefix("当前 AI数字员工为全量范围") {
                let wl = hint("⚠︎ " + warnText, size: 11)
                wl.textColor = UI.warn
                st.addArrangedSubview(wl)
                wl.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            }
        }
        return card
    }

    private func botScopeSummary(_ ag: [String: Any], prefix: String) -> String {
        var parts: [String] = []
        if (ag["\(prefix)_friends"] as? Bool) ?? false {
            let labels = (ag["\(prefix)_friend_labels"] as? [String]) ?? []
            parts.append(labels.isEmpty ? "好友(全部)" : "好友(标签:\(labels.prefix(2).joined(separator: "/"))\(labels.count > 2 ? " 等\(labels.count)项" : ""))")
        }
        if (ag["\(prefix)_groups"] as? Bool) ?? false {
            let kws = (ag["\(prefix)_group_keywords"] as? [String]) ?? []
            let atOnly = (ag["\(prefix)_group_at_only"] as? Bool) ?? false
            var g = kws.isEmpty ? "群(全部" : "群(关键字:\(kws.prefix(2).joined(separator: "/"))\(kws.count > 2 ? " 等" : "")"
            if atOnly { g += " · 仅@我" }
            parts.append(g + ")")
        }
        return parts.isEmpty ? "未选择适用范围" : parts.joined(separator: " · ")
    }

    @MainActor @objc private func botListEditTapped(_ sender: NSButton) {
        openBotEditor(sender.tag)
    }

    @MainActor @objc private func botListEnabledToggled(_ sender: NSButton) {
        let idx = sender.tag
        guard agents.indices.contains(idx) else { return }
        collectAgentFromControls()
        agents[idx]["enabled"] = sender.state == .on
        selectedAgentIndex = idx
        applyAgentToControls(agents[idx])
        saveConfig(showToast: false)
        rebuildBotListItems()
    }

    @MainActor @objc private func botListMoveUpTapped(_ sender: NSButton) { moveBotAtIndex(sender.tag, by: -1) }
    @MainActor @objc private func botListMoveDownTapped(_ sender: NSButton) { moveBotAtIndex(sender.tag, by: 1) }

    private func moveBotAtIndex(_ idx: Int, by delta: Int) {
        guard agents.indices.contains(idx), agents.indices.contains(idx + delta) else { return }
        collectAgentFromControls()
        agents.swapAt(idx, idx + delta)
        selectedAgentIndex = idx + delta
        refreshAgentManagerUI()
        rebuildBotListItems()
        toast(idx + delta == 0 ? "已置顶：该 AI数字员工将最先匹配所有对应会话" : "已调整优先级，点击底部保存生效")
    }

    @MainActor @objc private func botListDuplicateTapped(_ sender: NSButton) {
        guard agents.indices.contains(sender.tag) else { return }
        selectedAgentIndex = sender.tag
        duplicateAgentTapped()
    }

    @MainActor @objc private func botListDeleteTapped(_ sender: NSButton) {
        guard agents.indices.contains(sender.tag) else { return }
        selectedAgentIndex = sender.tag
        deleteAgentTapped()
    }

    @MainActor private func openBotEditor(_ index: Int) {
        guard agents.indices.contains(index) else { return }
        collectAgentFromControls()
        selectedAgentIndex = index
        editingBotIndex = index
        applyAgentToControls(agents[index])
        refreshAgentManagerUI()
        renderSettingsTab(0)
    }

    @MainActor @objc private func backToBotListTapped() {
        collectAgentFromControls()
        editingBotIndex = nil
        refreshAgentManagerUI()
        renderSettingsTab(0)
    }

    private func buildBotEditorTopBar() -> NSStackView {
        let bar = NSStackView()
        bar.orientation = .horizontal; bar.spacing = 10; bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        let backBtn = NSButton(title: "‹ 返回 AI数字员工列表", target: self, action: #selector(backToBotListTapped))
        backBtn.bezelStyle = .rounded
        backBtn.font = .systemFont(ofSize: 12, weight: .medium)
        backBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(backBtn)
        let titleLbl = lbl("", 12, UI.dim)
        botEditorTitleLabel = titleLbl
        bar.addArrangedSubview(titleLbl)
        bar.addArrangedSubview(spacer())
        bar.addArrangedSubview(hint("修改后点右下角「保存设置」生效", size: 11))
        let debugBtn = NSButton(title: "调试", target: self, action: #selector(debugAgentTapped))
        debugBtn.bezelStyle = .rounded
        debugBtn.font = .systemFont(ofSize: 12, weight: .medium)
        debugBtn.contentTintColor = UI.blue
        debugBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(debugBtn)
        let topSaveBtn = NSButton(title: "保存", target: self, action: #selector(saveTapped))
        topSaveBtn.bezelStyle = .rounded
        topSaveBtn.font = .systemFont(ofSize: 12, weight: .medium)
        topSaveBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(topSaveBtn)
        return bar
    }

    private func refreshBotEditorTitle() {
        guard let lbl = botEditorTitleLabel else { return }
        if let idx = editingBotIndex, agents.indices.contains(idx) {
            lbl.stringValue = "正在编辑：#\(idx + 1) \(agents[idx]["name"] as? String ?? "未命名 AI数字员工")"
        } else {
            lbl.stringValue = ""
        }
    }

    // MARK: - Agent 调试弹窗
    @MainActor @objc private func debugAgentTapped() {
        guard let idx = editingBotIndex, agents.indices.contains(idx) else {
            toast("请先选择要调试的 AI数字员工")
            return
        }
        collectAgentFromControls()
        showDebugWindow(agentIndex: idx)
    }

    @MainActor private func showDebugWindow(agentIndex: Int) {
        // 如果窗口已存在，先关闭
        debugWindow?.close()

        let agent = agents[agentIndex]
        let agentName = agent["name"] as? String ?? "未命名 AI数字员工"
        let agentId = agent["id"] as? String ?? ""

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 680),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "调试：\(agentName)"
        window.center()
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .vibrantLight)

        // 根容器 + 毛玻璃背景（同配置页）
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 680))
        container.autoresizingMask = [.width, .height]
        let effect = NSVisualEffectView(frame: container.bounds)
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        container.addSubview(effect)

        // 滚动视图
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 680))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false

        // documentView：frame 初始化 + autoresizingMask 宽度跟随
        // 不用 edgeInsets（documentView 上不可靠），改用卡片宽度约束 + centerX 居中
        let mainStack = NSStackView(frame: NSRect(x: 0, y: 0, width: 560, height: 680))
        mainStack.orientation = .vertical
        mainStack.alignment = .centerX
        mainStack.spacing = 16
        mainStack.autoresizingMask = [.width]

        scrollView.documentView = mainStack
        container.addSubview(scrollView)
        window.contentView = container

        // 约束：mainStack 高度 ≥ contentView 高度（防止 documentView 底部停靠）
        NSLayoutConstraint.activate([
            mainStack.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.heightAnchor),
        ])

        // ── 标题卡片 ──
        let titleCard = GlassCard()
        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 8
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleCard.addSubview(titleStack)
        NSLayoutConstraint.activate([
            titleStack.topAnchor.constraint(equalTo: titleCard.topAnchor, constant: 16),
            titleStack.bottomAnchor.constraint(equalTo: titleCard.bottomAnchor, constant: -16),
            titleStack.leadingAnchor.constraint(equalTo: titleCard.leadingAnchor, constant: 18),
            titleStack.trailingAnchor.constraint(equalTo: titleCard.trailingAnchor, constant: -18),
        ])

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.spacing = 10
        titleRow.alignment = .centerY
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        let iconLabel = NSTextField(labelWithString: "🧪")
        iconLabel.font = .systemFont(ofSize: 20)
        let titleLabel = NSTextField(labelWithString: "调试 · \(agentName)")
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = UI.text
        titleRow.addArrangedSubview(iconLabel)
        titleRow.addArrangedSubview(titleLabel)
        titleStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: titleStack.widthAnchor).isActive = true

        let hintLabel = NSTextField(wrappingLabelWithString: "添加「对方说」和「我说」消息作为历史上下文，点击「生成回复」调用当前 AI数字员工 配置。")
        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = UI.dim
        titleStack.addArrangedSubview(hintLabel)
        hintLabel.widthAnchor.constraint(equalTo: titleStack.widthAnchor).isActive = true

        mainStack.addArrangedSubview(titleCard)
        titleCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -40).isActive = true

        // ── 历史消息卡片 ──
        let msgCard = GlassCard()
        let msgStack = NSStackView()
        msgStack.orientation = .vertical
        msgStack.alignment = .leading
        msgStack.spacing = 10
        msgStack.translatesAutoresizingMaskIntoConstraints = false
        msgCard.addSubview(msgStack)
        NSLayoutConstraint.activate([
            msgStack.topAnchor.constraint(equalTo: msgCard.topAnchor, constant: 16),
            msgStack.bottomAnchor.constraint(equalTo: msgCard.bottomAnchor, constant: -16),
            msgStack.leadingAnchor.constraint(equalTo: msgCard.leadingAnchor, constant: 18),
            msgStack.trailingAnchor.constraint(equalTo: msgCard.trailingAnchor, constant: -18),
        ])

        let msgHeaderRow = NSStackView()
        msgHeaderRow.orientation = .horizontal
        msgHeaderRow.spacing = 8
        msgHeaderRow.alignment = .centerY
        msgHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        let msgTitleLabel = NSTextField(labelWithString: "历史消息")
        msgTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        msgTitleLabel.textColor = UI.text
        msgHeaderRow.addArrangedSubview(msgTitleLabel)
        msgHeaderRow.addArrangedSubview(spacer())
        let clearBtn = NSButton(title: "清空", target: self, action: #selector(debugClearTapped))
        clearBtn.bezelStyle = .rounded
        clearBtn.font = .systemFont(ofSize: 11)
        clearBtn.contentTintColor = UI.warn
        msgHeaderRow.addArrangedSubview(clearBtn)
        msgStack.addArrangedSubview(msgHeaderRow)
        msgHeaderRow.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true

        // 消息列表（玻璃内嵌套）
        let msgListScroll = NSScrollView()
        msgListScroll.hasVerticalScroller = true
        msgListScroll.translatesAutoresizingMaskIntoConstraints = false
        msgListScroll.heightAnchor.constraint(equalToConstant: 160).isActive = true
        msgListScroll.drawsBackground = false
        let msgListStack = NSStackView()
        msgListStack.orientation = .vertical
        msgListStack.alignment = .leading
        msgListStack.spacing = 6
        msgListStack.translatesAutoresizingMaskIntoConstraints = false
        msgListScroll.documentView = msgListStack
        msgStack.addArrangedSubview(msgListScroll)
        msgListScroll.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true
        debugMessageListStack = msgListStack
        // 关键：约束 documentView 宽度等于 scrollView contentView 宽度
        NSLayoutConstraint.activate([
            msgListStack.widthAnchor.constraint(equalTo: msgListScroll.contentView.widthAnchor),
            msgListStack.topAnchor.constraint(equalTo: msgListScroll.contentView.topAnchor),
            msgListStack.leadingAnchor.constraint(equalTo: msgListScroll.contentView.leadingAnchor),
            msgListStack.heightAnchor.constraint(greaterThanOrEqualTo: msgListScroll.contentView.heightAnchor),
        ])

        // 添加消息区域
        let addSection = NSStackView()
        addSection.orientation = .vertical
        addSection.alignment = .leading
        addSection.spacing = 8
        addSection.translatesAutoresizingMaskIntoConstraints = false

        let radioRow = NSStackView()
        radioRow.orientation = .horizontal
        radioRow.spacing = 12
        radioRow.translatesAutoresizingMaskIntoConstraints = false
        let incomingRadio = NSButton(radioButtonWithTitle: "对方说", target: self, action: #selector(debugMediaRadioChanged))
        incomingRadio.font = .systemFont(ofSize: 12)
        incomingRadio.state = .on
        let outgoingRadio = NSButton(radioButtonWithTitle: "我说", target: self, action: #selector(debugMediaRadioChanged))
        outgoingRadio.font = .systemFont(ofSize: 12)
        radioRow.addArrangedSubview(incomingRadio)
        radioRow.addArrangedSubview(outgoingRadio)
        addSection.addArrangedSubview(radioRow)
        debugIncomingRadio = incomingRadio
        debugOutgoingRadio = outgoingRadio

        let inputRow = NSStackView()
        inputRow.orientation = .horizontal
        inputRow.spacing = 8
        inputRow.translatesAutoresizingMaskIntoConstraints = false
        let inputField = NSTextField()
        inputField.placeholderString = "输入消息内容…"
        inputField.font = .systemFont(ofSize: 12)
        inputField.translatesAutoresizingMaskIntoConstraints = false
        let addBtn = NSButton(title: "添加", target: self, action: #selector(debugAddMessageTapped))
        addBtn.bezelStyle = .rounded
        addBtn.font = .systemFont(ofSize: 11.5)
        addBtn.contentTintColor = UI.blue
        let attachBtn = NSButton(title: "📎 图片/文件", target: self, action: #selector(debugAttachMediaTapped))
        attachBtn.bezelStyle = .rounded
        attachBtn.font = .systemFont(ofSize: 11.5)
        inputRow.addArrangedSubview(inputField)
        inputRow.addArrangedSubview(attachBtn)
        inputRow.addArrangedSubview(addBtn)
        addSection.addArrangedSubview(inputRow)
        inputRow.widthAnchor.constraint(equalTo: addSection.widthAnchor).isActive = true
        debugInputField = inputField
        debugAttachBtn = attachBtn

        msgStack.addArrangedSubview(addSection)
        addSection.widthAnchor.constraint(equalTo: msgStack.widthAnchor).isActive = true

        mainStack.addArrangedSubview(msgCard)
        msgCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -40).isActive = true

        // ── 生成按钮 ──
        let btnCard = GlassCard()
        let btnStack = NSStackView()
        btnStack.orientation = .horizontal
        btnStack.spacing = 10
        btnStack.alignment = .centerY
        btnStack.translatesAutoresizingMaskIntoConstraints = false
        btnCard.addSubview(btnStack)
        NSLayoutConstraint.activate([
            btnStack.topAnchor.constraint(equalTo: btnCard.topAnchor, constant: 14),
            btnStack.bottomAnchor.constraint(equalTo: btnCard.bottomAnchor, constant: -14),
            btnStack.leadingAnchor.constraint(equalTo: btnCard.leadingAnchor, constant: 18),
            btnStack.trailingAnchor.constraint(equalTo: btnCard.trailingAnchor, constant: -18),
        ])

        let generateBtn = NSButton(title: "✨ 生成回复", target: self, action: #selector(debugGenerateTapped))
        generateBtn.bezelStyle = .rounded
        generateBtn.font = .systemFont(ofSize: 13, weight: .medium)
        generateBtn.contentTintColor = UI.blue
        btnStack.addArrangedSubview(generateBtn)
        let addToHistBtn = NSButton(title: "＋ 添加到历史", target: self, action: #selector(debugAddResultToHistoryClicked))
        addToHistBtn.bezelStyle = .rounded
        addToHistBtn.font = .systemFont(ofSize: 11.5)
        addToHistBtn.contentTintColor = UI.blue
        btnStack.addArrangedSubview(addToHistBtn)
        btnStack.addArrangedSubview(spacer())
        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = UI.dim
        btnStack.addArrangedSubview(statusLabel)
        debugStatusLabel = statusLabel

        mainStack.addArrangedSubview(btnCard)
        btnCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -40).isActive = true

        // ── 结果卡片 ──
        let resultCard = GlassCard()
        let resultStack = NSStackView()
        resultStack.orientation = .vertical
        resultStack.alignment = .leading
        resultStack.spacing = 10
        resultStack.translatesAutoresizingMaskIntoConstraints = false
        resultCard.addSubview(resultStack)
        NSLayoutConstraint.activate([
            resultStack.topAnchor.constraint(equalTo: resultCard.topAnchor, constant: 16),
            resultStack.bottomAnchor.constraint(equalTo: resultCard.bottomAnchor, constant: -16),
            resultStack.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 18),
            resultStack.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -18),
        ])

        let resultTitleLabel = NSTextField(labelWithString: "生成结果")
        resultTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        resultTitleLabel.textColor = UI.text
        resultStack.addArrangedSubview(resultTitleLabel)

        let resultScroll = NSScrollView()
        resultScroll.hasVerticalScroller = true
        resultScroll.translatesAutoresizingMaskIntoConstraints = false
        resultScroll.heightAnchor.constraint(equalToConstant: 200).isActive = true
        resultScroll.drawsBackground = false
        let resultTextView = NSTextView()
        resultTextView.font = .systemFont(ofSize: 12)
        resultTextView.isEditable = false
        resultTextView.backgroundColor = NSColor.white.withAlphaComponent(0.5)
        resultTextView.drawsBackground = true
        resultTextView.textColor = UI.text
        resultTextView.isVerticallyResizable = true
        resultTextView.isHorizontallyResizable = false
        resultTextView.textContainer?.widthTracksTextView = true
        resultTextView.textContainerInset = NSSize(width: 4, height: 8)
        resultTextView.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        resultScroll.documentView = resultTextView
        resultStack.addArrangedSubview(resultScroll)
        resultScroll.widthAnchor.constraint(equalTo: resultStack.widthAnchor).isActive = true
        debugResultTextView = resultTextView

        mainStack.addArrangedSubview(resultCard)
        resultCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -40).isActive = true

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        debugWindow = window
        resetDebugMessageList()
    }

    /// 清空历史消息列表（仅打开窗口或点清空时调用）
    @MainActor private func resetDebugMessageList() {
        debugMessages = []
        debugMessageRowViews = []
        guard let stack = debugMessageListStack else { return }
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let empty = NSTextField(labelWithString: "暂无消息，请先添加历史消息")
        empty.font = .systemFont(ofSize: 11)
        empty.textColor = UI.dim
        stack.addArrangedSubview(empty)
    }

    /// 构建单行消息视图
    @MainActor private func makeDebugMessageRow(_ msg: [String: Any], index: Int) -> NSView {
        let isIncoming = msg["direction"] as? String == "incoming"
        var text = msg["text"] as? String ?? ""
        if let kind = msg["debug_media_kind"] as? String {
            text = (kind == "image" ? "🖼 " : "📎 ") + text
        }
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        let badge = NSTextField(labelWithString: isIncoming ? "对方" : "我")
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        badge.textColor = isIncoming ? UI.blue : UI.dim
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = (isIncoming ? UI.blue : NSColor.gray).withAlphaComponent(0.15).cgColor
        badge.layer?.cornerRadius = 4
        badge.widthAnchor.constraint(equalToConstant: 32).isActive = true
        let textLabel = NSTextField(wrappingLabelWithString: text)
        textLabel.font = .systemFont(ofSize: 11.5)
        textLabel.textColor = UI.text
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textLabel.maximumNumberOfLines = 0
        let deleteBtn = NSButton(title: "×", target: self, action: #selector(debugDeleteMessageTapped))
        deleteBtn.bezelStyle = .inline
        deleteBtn.font = .systemFont(ofSize: 11)
        deleteBtn.contentTintColor = UI.warn
        deleteBtn.tag = index
        if isIncoming {
            row.addArrangedSubview(badge)
            row.addArrangedSubview(textLabel)
            row.addArrangedSubview(deleteBtn)
            row.addArrangedSubview(spacer())
        } else {
            row.addArrangedSubview(spacer())
            row.addArrangedSubview(deleteBtn)
            row.addArrangedSubview(textLabel)
            row.addArrangedSubview(badge)
        }
        return row
    }

    /// 增量追加一条消息到列表（不清空已有行）
    @MainActor private func appendDebugMessageToList(_ msg: [String: Any]) {
        guard let stack = debugMessageListStack else { return }
        // 移除"暂无消息"占位（无论第几条都尝试移除）
        for v in stack.arrangedSubviews {
            if let tf = v as? NSTextField, tf.stringValue == "暂无消息，请先添加历史消息" {
                stack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
        }
        let row = makeDebugMessageRow(msg, index: debugMessages.count - 1)
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        debugMessageRowViews.append(row)
        // 滚动到底部
        if let docView = stack.superview as? NSClipView, let scroll = docView.superview as? NSScrollView {
            scroll.contentView.scroll(NSPoint(x: 0, y: docView.documentRect.height))
        }
    }

    /// 兼容旧调用：重建整个列表（仅在需要时调用，如删除消息后）
    @MainActor private func rebuildDebugMessageList() {
        guard let stack = debugMessageListStack else { return }
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        debugMessageRowViews = []
        if debugMessages.isEmpty {
            let empty = NSTextField(labelWithString: "暂无消息，请先添加历史消息")
            empty.font = .systemFont(ofSize: 11)
            empty.textColor = UI.dim
            stack.addArrangedSubview(empty)
            return
        }
        for (i, msg) in debugMessages.enumerated() {
            let row = makeDebugMessageRow(msg, index: i)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            debugMessageRowViews.append(row)
        }
        if let docView = stack.superview as? NSClipView, let scroll = docView.superview as? NSScrollView {
            scroll.contentView.scroll(NSPoint(x: 0, y: docView.documentRect.height))
        }
    }

    /// 切换 对方说/我说 时联动附件按钮可用态（媒体只挂在 incoming 消息上分析）
    @MainActor @objc private func debugMediaRadioChanged(_ sender: NSButton) {
        debugAttachBtn?.isEnabled = debugIncomingRadio?.state == .on
    }

    /// 选择图片/文件并作为一条媒体消息加入调试列表
    @MainActor @objc private func debugAttachMediaTapped() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        // 图片走 VLM 视觉分析；文档走文本抽取/PDF 首页转图（与真实消息一致）
        var types: [UTType] = [.png, .jpeg, .gif, .tiff, .bmp, .pdf, .plainText]
        if let webp = UTType(filenameExtension: "webp") { types.append(webp) }
        if let docx = UTType(filenameExtension: "docx") { types.append(docx) }
        if let doc = UTType(filenameExtension: "doc") { types.append(doc) }
        if let xlsx = UTType(filenameExtension: "xlsx") { types.append(xlsx) }
        if let xls = UTType(filenameExtension: "xls") { types.append(xls) }
        if let pptx = UTType(filenameExtension: "pptx") { types.append(pptx) }
        if let md = UTType(filenameExtension: "md") { types.append(md) }
        if let csv = UTType(filenameExtension: "csv") { types.append(csv) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url) else {
            debugStatusLabel?.stringValue = "读取文件失败：\(url.lastPathComponent)"
            return
        }
        let maxBytes = 8 * 1024 * 1024  // 与 Python 端 vlm_max_bytes 默认 10MB 留 base64 膨胀余量
        guard data.count <= maxBytes else {
            debugStatusLabel?.stringValue = "文件超过 8MB 上限，请压缩后再试"
            return
        }
        let filename = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff"]
        let kind = imageExts.contains(ext) ? "image" : "file"
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? (kind == "image" ? "image/png" : "application/octet-stream")
        let b64 = data.base64EncodedString()
        let placeholder = kind == "image" ? "[图片]" : "[文件：《\(filename)》]"
        let msg: [String: Any] = [
            "direction": "incoming",
            "text": placeholder,
            "snippet": placeholder,
            "debug_media_base64": b64,
            "debug_media_kind": kind,
            "debug_media_title": filename,
            "debug_media_mime": mime,
        ]
        debugMessages.append(msg)
        debugInputField?.stringValue = ""
        appendDebugMessageToList(msg)
    }

    @MainActor @objc private func debugAddMessageTapped() {
        guard let input = debugInputField, !input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isIncoming = debugIncomingRadio?.state == .on
        let msg: [String: Any] = [
            "direction": isIncoming ? "incoming" : "outgoing",
            "text": text,
            "snippet": text
        ]
        debugMessages.append(msg)
        input.stringValue = ""
        appendDebugMessageToList(msg)
    }

    @MainActor @objc private func debugDeleteMessageTapped(_ sender: NSButton) {
        guard debugMessages.indices.contains(sender.tag) else { return }
        debugMessages.remove(at: sender.tag)
        rebuildDebugMessageList()
    }

    @MainActor @objc private func debugClearTapped() {
        resetDebugMessageList()
        debugResultTextView?.string = ""
        debugStatusLabel?.stringValue = ""
    }

    @MainActor @objc private func debugGenerateTapped() {
        NSLog("[DBG] generate tapped, messages.count=%d", debugMessages.count)
        guard let idx = editingBotIndex, agents.indices.contains(idx) else {
            debugStatusLabel?.stringValue = "错误：未找到当前编辑的 AI数字员工"
            return
        }
        guard !debugMessages.isEmpty else {
            debugStatusLabel?.stringValue = "请先添加历史消息"
            return
        }
        collectAgentFromControls()
        let agent = agents[idx]
        let agentId = agent["id"] as? String ?? ""
        debugStatusLabel?.stringValue = "正在生成…"
        debugResultTextView?.string = ""
        debugLastGeneratedReply = ""

        Task {
            let body: [String: Any] = [
                "agent_id": agentId,
                "messages": debugMessages,
                "contact": "debug-session-\(agentId)"
            ]
            guard let res = await Bridge.post("/api/agent_debug", body, timeout: 60) else {
                await MainActor.run {
                    debugStatusLabel?.stringValue = "错误：网络请求失败"
                }
                return
            }
            await MainActor.run {
                if let error = res["error"] as? String {
                    debugStatusLabel?.stringValue = "错误：\(error)"
                    return
                }
                guard let ok = res["ok"] as? Bool, ok else {
                    debugStatusLabel?.stringValue = "生成失败"
                    return
                }
                guard let result = res["result"] as? [String: Any] else {
                    debugStatusLabel?.stringValue = "返回格式错误"
                    return
                }
                if let filtered = result["filtered"] as? Bool, filtered {
                    let reason = result["filter_reason"] as? String ?? "未知原因"
                    debugStatusLabel?.stringValue = "已过滤：\(reason)"
                    return
                }
                let items = result["items"] as? [[String: Any]] ?? []
                if items.isEmpty {
                    debugStatusLabel?.stringValue = "未生成候选回复"
                    return
                }
                // 取第一条候选作为当前回复，支持一键追加到历史消息
                let firstReply = items.first?["reply"] as? String ?? ""
                debugLastGeneratedReply = firstReply
                var output = ""
                for item in items {
                    let reply = item["reply"] as? String ?? ""
                    let reason = item["reason"] as? String ?? ""
                    output += "\(reply)\n"
                    if !reason.isEmpty {
                        output += "理由：\(reason)\n"
                    }
                    output += "\n"
                }
                if let kbHits = result["knowledge_hits"] as? [[String: Any]], !kbHits.isEmpty {
                    output += "--- 知识库命中 ---\n"
                    for hit in kbHits {
                        let name = hit["kb_name"] as? String ?? "未知"
                        let snippet = hit["snippet"] as? String ?? ""
                        output += "• \(name)：\(snippet.prefix(80))…\n"
                    }
                }
                debugResultTextView?.string = output
                debugStatusLabel?.stringValue = "生成成功（\(items.count) 条候选）"
                NSLog("[DBG] generate done, messages.count=%d", debugMessages.count)
            }
        }
    }

    /// 把当前生成的回复作为「我说」追加到历史消息列表
    @MainActor private func debugAddResultToHistory() {
        NSLog("[DBG] addToHistory CALLED")
        guard !debugLastGeneratedReply.isEmpty else {
            debugStatusLabel?.stringValue = "请先生成回复"
            return
        }
        let msg: [String: Any] = ["direction": "outgoing", "text": debugLastGeneratedReply]
        debugMessages.append(msg)
        NSLog("[DBG] messages after=%d", debugMessages.count)
        appendDebugMessageToList(msg)
        debugStatusLabel?.stringValue = "已添加到历史消息（我说）"
    }

    @objc private func debugAddResultToHistoryClicked() {
        NSLog("[DBG] button clicked!")
        // 确保在主线程执行 UI 更新
        DispatchQueue.main.async { [weak self] in
            self?.debugAddResultToHistory()
        }
    }

    // MARK: - 知识库管理（SQLite FTS5 + 中文 bigram 全文检索）与 Bot 多选
    private var knowledgeList: [[String: Any]] = []
    private var editingKbId: String?
    private var kbDocuments: [[String: Any]] = []
    private var knowledgeListCard: GlassCard?
    private var kbListItemsStack: NSStackView?
    private var kbListTitleLabel: NSTextField?
    private var kbDocsCard: GlassCard?
    private var kbDocsContentStack: NSStackView?
    private var kbSelectedDocId: String?
    private var kbDocTitleField = NSTextField()
    private var kbDocContentView: NSTextView?
    private var kbDocFileLabel: NSTextField?
    private var kbPendingSourceName = ""
    private var kbTestQueryField = NSTextField()
    private var kbTestResultsStack: NSStackView?
    private var kbTestCountLabel: NSTextField?
    private var kbLoading = false

    private func rebuildBotKbCheckboxes(selected: [String]? = nil) {
        guard let container = botKbChecksStack else { return }
        let current = Set(selected ?? botKbCheckButtons.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue })
        for v in container.arrangedSubviews {
            container.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        botKbCheckButtons.removeAll()
        for kb in knowledgeList {
            guard let kid = kb["id"] as? String else { continue }
            let name = kb["name"] as? String ?? "未命名"
            let docs = kb["doc_count"] as? Int ?? 0
            let btn = NSButton(checkboxWithTitle: "\(name)（\(docs) 篇文档）", target: nil, action: nil)
            btn.identifier = NSUserInterfaceItemIdentifier(kid)
            btn.font = .systemFont(ofSize: 12)
            btn.state = current.contains(kid) ? .on : .off
            btn.translatesAutoresizingMaskIntoConstraints = false
            container.addArrangedSubview(btn)
            botKbCheckButtons.append(btn)
        }
        // 已绑定但已被删除的知识库仍展示为勾选项，避免保存 Bot 时静默丢配置
        let knownIds = Set(knowledgeList.compactMap { $0["id"] as? String })
        for missing in current.subtracting(knownIds).sorted() {
            let btn = NSButton(checkboxWithTitle: "已删除的知识库（\(missing)）", target: nil, action: nil)
            btn.identifier = NSUserInterfaceItemIdentifier(missing)
            btn.font = .systemFont(ofSize: 12)
            btn.contentTintColor = UI.warn
            btn.state = .on
            btn.translatesAutoresizingMaskIntoConstraints = false
            container.addArrangedSubview(btn)
            botKbCheckButtons.append(btn)
        }
        if knowledgeList.isEmpty {
            let empty = hint("暂无知识库，点击上方「管理知识库 ›」创建并导入文档。")
            container.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        }
    }

    private func setBotKbSelection(_ ids: [String]) {
        let set = Set(ids)
        for btn in botKbCheckButtons {
            btn.state = (btn.identifier.map { set.contains($0.rawValue) } ?? false) ? .on : .off
        }
    }

    func openKnowledgeBaseSettings() {
        showSettingsView()
        renderSettingsTab(1)
    }

    @MainActor @objc private func openKnowledgeTabTapped() {
        collectAgentFromControls()
        editingBotIndex = nil
        openKnowledgeBaseSettings()
    }

    private func buildKnowledgeBaseTab() {
        // 知识库列表卡
        let listCard = GlassCard()
        listCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        let st = NSStackView()
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 10
        st.translatesAutoresizingMaskIntoConstraints = false
        listCard.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: listCard.topAnchor, constant: 18),
            st.bottomAnchor.constraint(equalTo: listCard.bottomAnchor, constant: -18),
            st.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: 20),
            st.trailingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: -20),
        ])
        let header = NSStackView()
        header.orientation = .horizontal; header.spacing = 8; header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        let titleLbl = lbl("知识库", 13, UI.text, .semibold)
        kbListTitleLabel = titleLbl
        header.addArrangedSubview(titleLbl)
        header.addArrangedSubview(spacer())
        let refreshBtn = NSButton(title: "刷新", target: self, action: #selector(refreshKnowledgeTapped))
        refreshBtn.bezelStyle = .rounded; refreshBtn.font = .systemFont(ofSize: 11.5)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(refreshBtn)
        let addBtn = NSButton(title: "＋ 新建知识库", target: self, action: #selector(createKnowledgeTapped))
        addBtn.bezelStyle = .rounded; addBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        addBtn.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(addBtn)
        st.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let tip = hint("数据仅保存在本机（~/.config/wx-assistant/knowledge_bases.sqlite3）。文档按约 500 字分块，AI数字员工勾选后按对话内容检索 Top-5 片段作为参考资料注入当前提问，不写入系统提示词。")
        st.addArrangedSubview(tip)
        tip.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let items = NSStackView()
        items.orientation = .vertical; items.alignment = .leading; items.spacing = 10
        items.translatesAutoresizingMaskIntoConstraints = false
        st.addArrangedSubview(items)
        items.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        kbListItemsStack = items
        knowledgeListCard = listCard

        // 文档管理卡（选中某个知识库时展示）
        let docsCard = GlassCard()
        docsCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        let dSt = NSStackView()
        dSt.orientation = .vertical; dSt.alignment = .leading; dSt.spacing = 10
        dSt.translatesAutoresizingMaskIntoConstraints = false
        docsCard.addSubview(dSt)
        NSLayoutConstraint.activate([
            dSt.topAnchor.constraint(equalTo: docsCard.topAnchor, constant: 18),
            dSt.bottomAnchor.constraint(equalTo: docsCard.bottomAnchor, constant: -18),
            dSt.leadingAnchor.constraint(equalTo: docsCard.leadingAnchor, constant: 20),
            dSt.trailingAnchor.constraint(equalTo: docsCard.trailingAnchor, constant: -20),
        ])
        let content = NSStackView()
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        dSt.addArrangedSubview(content)
        content.widthAnchor.constraint(equalTo: dSt.widthAnchor).isActive = true
        kbDocsContentStack = content
        kbDocsCard = docsCard
        rebuildKbDocsItems()
    }

    private func loadKnowledgeBases(keepSelection: Bool = true) {
        guard !kbLoading else { return }
        kbLoading = true
        let boundIds = botKbCheckButtons.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }
        Task {
            let res = await Bridge.get("/api/knowledge-bases")
            await wxMainAwait { [weak self] in
                guard let self else { return }
                self.kbLoading = false
                if let list = res?["items"] as? [[String: Any]] {
                    self.knowledgeList = list
                    self.rebuildBotKbCheckboxes(selected: keepSelection ? boundIds : nil)
                    self.rebuildKnowledgeListItems()
                    if let kid = self.editingKbId {
                        if list.contains(where: { ($0["id"] as? String) == kid }) {
                            self.loadKnowledgeDocuments(kid)
                        } else {
                            self.editingKbId = nil
                            self.rebuildKbDocsItems()
                        }
                    }
                }
            }
        }
    }

    @MainActor @objc private func refreshKnowledgeTapped() {
        loadKnowledgeBases()
    }

    private func rebuildKnowledgeListItems() {
        guard let items = kbListItemsStack else { return }
        for v in items.arrangedSubviews {
            items.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        kbListTitleLabel?.stringValue = knowledgeList.isEmpty ? "知识库" : "知识库（\(knowledgeList.count)）"
        if knowledgeList.isEmpty {
            let empty = hint("还没有知识库。点击右上角「＋ 新建知识库」，再添加产品 FAQ、报价规则或个人背景资料。", size: 12)
            items.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
            return
        }
        for kb in knowledgeList {
            guard let kid = kb["id"] as? String else { continue }
            let card = BotSummaryCard(solidBackground: true)
            card.onTap = { [weak self] in self?.selectKnowledgeBase(kid) }
            let st = NSStackView()
            st.orientation = .vertical; st.alignment = .leading; st.spacing = 6
            st.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(st)
            NSLayoutConstraint.activate([
                st.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                st.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
                st.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                st.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            ])
            let top = NSStackView()
            top.orientation = .horizontal; top.spacing = 8; top.alignment = .centerY
            top.translatesAutoresizingMaskIntoConstraints = false
            let name = kb["name"] as? String ?? "未命名"
            top.addArrangedSubview(lbl(name, 13, editingKbId == kid ? UI.blue : UI.text, .semibold))
            let docs = kb["doc_count"] as? Int ?? 0
            let chunks = kb["chunk_count"] as? Int ?? 0
            top.addArrangedSubview(lbl("\(docs) 篇文档 · \(chunks) 分块", 11, UI.dim))
            top.addArrangedSubview(spacer())
            func miniBtn(_ title: String, _ sel: Selector, tip: String) -> NSButton {
                let b = NSButton(title: title, target: self, action: sel)
                b.tag = 0
                b.identifier = NSUserInterfaceItemIdentifier(kid)
                b.bezelStyle = .rounded; b.font = .systemFont(ofSize: 11)
                b.toolTip = tip
                b.translatesAutoresizingMaskIntoConstraints = false
                return b
            }
            top.addArrangedSubview(miniBtn("编辑信息", #selector(renameKnowledgeTapped), tip: "编辑知识库名称与描述"))
            top.addArrangedSubview(miniBtn("删除", #selector(deleteKnowledgeTapped), tip: "删除该知识库及其检索索引"))
            let manageBtn = NSButton(title: "管理文档 ›", target: self, action: #selector(manageKnowledgeTapped))
            manageBtn.identifier = NSUserInterfaceItemIdentifier(kid)
            manageBtn.bezelStyle = .rounded; manageBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
            manageBtn.contentTintColor = UI.blue
            manageBtn.translatesAutoresizingMaskIntoConstraints = false
            top.addArrangedSubview(manageBtn)
            st.addArrangedSubview(top)
            top.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            let desc = (kb["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !desc.isEmpty {
                let descLbl = lbl(desc, 11.5, NSColor(calibratedWhite: 0.30, alpha: 1))
                st.addArrangedSubview(descLbl)
                descLbl.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            }
            items.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
        }
    }

    private func resetKnowledgeTestState() {
        kbTestQueryField.stringValue = ""
        guard let st = kbTestResultsStack else { return }
        for v in st.arrangedSubviews {
            st.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }

    private func selectKnowledgeBase(_ kid: String) {
        editingKbId = kid
        kbSelectedDocId = nil
        kbPendingSourceName = ""
        kbDocTitleField.stringValue = ""
        kbDocContentView?.string = ""
        resetKnowledgeTestState()
        rebuildKbDocsItems()
        loadKnowledgeDocuments(kid)
        renderSettingsTab(1)
    }

    @MainActor @objc private func manageKnowledgeTapped(_ sender: NSButton) {
        guard let kid = sender.identifier?.rawValue else { return }
        selectKnowledgeBase(kid)
    }

    @MainActor @objc private func backToKnowledgeListTapped() {
        editingKbId = nil
        kbSelectedDocId = nil
        kbPendingSourceName = ""
        kbDocTitleField.stringValue = ""
        kbDocContentView?.string = ""
        resetKnowledgeTestState()
        rebuildKbDocsItems()
        rebuildKnowledgeListItems()
        renderSettingsTab(1)
    }

    private func loadKnowledgeDocuments(_ kid: String) {
        Task {
            let res = await Bridge.get("/api/knowledge-documents?kb_id=\(urllibQuote(kid))")
            await wxMainAwait { [weak self] in
                guard let self else { return }
                if let list = res?["items"] as? [[String: Any]] {
                    self.kbDocuments = list
                    self.rebuildKbDocsItems()
                }
            }
        }
    }

    private func rebuildKbDocsItems() {
        guard let st = kbDocsContentStack else { return }
        for v in st.arrangedSubviews {
            st.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let kid = editingKbId,
              let kb = knowledgeList.first(where: { ($0["id"] as? String) == kid }) else { return }
        let kbName = kb["name"] as? String ?? "知识库"

        let bar = NSStackView()
        bar.orientation = .horizontal; bar.spacing = 8; bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        let backBtn = NSButton(title: "‹ 返回知识库列表", target: self, action: #selector(backToKnowledgeListTapped))
        backBtn.bezelStyle = .rounded; backBtn.font = .systemFont(ofSize: 12, weight: .medium)
        backBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(backBtn)
        let docsCount = kb["doc_count"] as? Int ?? kbDocuments.count
        bar.addArrangedSubview(lbl("\(kbName)（\(docsCount) 篇文档）", 12.5, UI.text, .semibold))
        bar.addArrangedSubview(spacer())
        let editKbBtn = NSButton(title: "编辑知识库信息", target: self, action: #selector(editCurrentKnowledgeInfoTapped))
        editKbBtn.bezelStyle = .rounded; editKbBtn.font = .systemFont(ofSize: 11.5)
        editKbBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(editKbBtn)
        let newDocBtn = NSButton(title: "＋ 新建文档", target: self, action: #selector(newKnowledgeDocTapped))
        newDocBtn.bezelStyle = .rounded; newDocBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        newDocBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(newDocBtn)
        st.addArrangedSubview(bar)
        bar.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        if let desc = kb["description"] as? String, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let descLbl = lbl(desc, 11.5, NSColor(calibratedWhite: 0.32, alpha: 1))
            st.addArrangedSubview(descLbl)
            descLbl.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        }

        // 检索测试
        let testRow = NSStackView()
        testRow.orientation = .horizontal; testRow.spacing = 8; testRow.alignment = .centerY
        testRow.translatesAutoresizingMaskIntoConstraints = false
        kbTestQueryField.placeholderString = "输入问题测试检索命中效果（例如：超过 7 天怎么退款）"
        kbTestQueryField.font = .systemFont(ofSize: 12)
        kbTestQueryField.translatesAutoresizingMaskIntoConstraints = false
        testRow.addArrangedSubview(kbTestQueryField)
        let testBtn = NSButton(title: "检索测试", target: self, action: #selector(testKnowledgeSearchTapped))
        testBtn.bezelStyle = .rounded; testBtn.font = .systemFont(ofSize: 11.5)
        testBtn.translatesAutoresizingMaskIntoConstraints = false
        testRow.addArrangedSubview(testBtn)
        st.addArrangedSubview(testRow)
        testRow.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        let results = NSStackView()
        results.orientation = .vertical; results.alignment = .leading; results.spacing = 6
        results.translatesAutoresizingMaskIntoConstraints = false
        kbTestResultsStack = results
        st.addArrangedSubview(results)
        results.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        addDivider(to: st)

        // 文档编辑器
        let editingTitle: String
        if let did = kbSelectedDocId,
           let doc = kbDocuments.first(where: { ($0["id"] as? String) == did }) {
            editingTitle = "正在编辑文档：\(doc["title"] as? String ?? "未命名")"
        } else {
            editingTitle = "新建文档（粘贴文本或导入 .txt / .md）"
        }
        st.addArrangedSubview(lbl(editingTitle, 12.5, UI.text, .semibold))
        kbDocTitleField.placeholderString = "文档标题（例如：退款政策 FAQ）"
        kbDocTitleField.font = .systemFont(ofSize: 12)
        kbDocTitleField.translatesAutoresizingMaskIntoConstraints = false
        st.addArrangedSubview(kbDocTitleField)
        kbDocTitleField.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let (tvSV, tv) = textArea(140)
        kbDocContentView = tv
        st.addArrangedSubview(tvSV)
        tvSV.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        let fileRow = NSStackView()
        fileRow.orientation = .horizontal; fileRow.spacing = 8; fileRow.alignment = .centerY
        fileRow.translatesAutoresizingMaskIntoConstraints = false
        let importBtn = NSButton(title: "选择 .txt / .md 文件…", target: self, action: #selector(importKnowledgeFileTapped))
        importBtn.bezelStyle = .rounded; importBtn.font = .systemFont(ofSize: 11.5)
        importBtn.translatesAutoresizingMaskIntoConstraints = false
        fileRow.addArrangedSubview(importBtn)
        let fileLbl = lbl(kbPendingSourceName.isEmpty ? "支持 UTF-8 纯文本 / Markdown" : "已读取：\(kbPendingSourceName)", 11, UI.dim)
        kbDocFileLabel = fileLbl
        fileRow.addArrangedSubview(fileLbl)
        fileRow.addArrangedSubview(spacer())
        let saveDocBtn = NSButton(title: kbSelectedDocId == nil ? "保存文档" : "更新文档", target: self, action: #selector(saveKnowledgeDocTapped))
        saveDocBtn.bezelStyle = .rounded; saveDocBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        saveDocBtn.translatesAutoresizingMaskIntoConstraints = false
        fileRow.addArrangedSubview(saveDocBtn)
        if kbSelectedDocId != nil {
            let cancelBtn = NSButton(title: "取消编辑", target: self, action: #selector(newKnowledgeDocTapped))
            cancelBtn.bezelStyle = .rounded; cancelBtn.font = .systemFont(ofSize: 11.5)
            cancelBtn.translatesAutoresizingMaskIntoConstraints = false
            fileRow.addArrangedSubview(cancelBtn)
        }
        st.addArrangedSubview(fileRow)
        fileRow.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true

        addDivider(to: st)
        st.addArrangedSubview(lbl("文档列表（\(kbDocuments.count)）", 12, UI.text, .semibold))
        if kbDocuments.isEmpty {
            st.addArrangedSubview(hint("暂无文档，可在上方粘贴文本或选择本地文件入库。", size: 11.5))
        }
        for doc in kbDocuments {
            guard let did = doc["id"] as? String else { continue }
            let row = NSStackView()
            row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            let title = doc["title"] as? String ?? "未命名文档"
            row.addArrangedSubview(lbl(title, 12, UI.text, .medium))
            let chunks = doc["chunk_count"] as? Int ?? 0
            row.addArrangedSubview(lbl("\(chunks) 块", 11, UI.dim))
            if let src = doc["source_name"] as? String, !src.isEmpty {
                row.addArrangedSubview(lbl(src, 11, UI.dim))
            }
            row.addArrangedSubview(spacer())
            let editBtn = NSButton(title: "编辑", target: self, action: #selector(editKnowledgeDocTapped))
            editBtn.identifier = NSUserInterfaceItemIdentifier(did)
            editBtn.bezelStyle = .rounded; editBtn.font = .systemFont(ofSize: 11)
            editBtn.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(editBtn)
            let delBtn = NSButton(title: "移除", target: self, action: #selector(deleteKnowledgeDocTapped))
            delBtn.identifier = NSUserInterfaceItemIdentifier(did)
            delBtn.bezelStyle = .rounded; delBtn.font = .systemFont(ofSize: 11)
            delBtn.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(delBtn)
            st.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
        }
    }

    private func kbFormAlert(title: String, confirm: String, name: String, desc: String) -> (NSAlert, NSTextField, NSTextField) {
        let alert = NSAlert()
        alert.messageText = title
        let box = NSStackView()
        box.orientation = .vertical; box.spacing = 8; box.alignment = .leading
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        nameField.placeholderString = "知识库名称（必填）"
        nameField.stringValue = name
        let descField = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        descField.placeholderString = "描述（可选，例如：电商客服退款与售后规则）"
        descField.stringValue = desc
        box.addArrangedSubview(nameField)
        box.addArrangedSubview(descField)
        nameField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        descField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        box.frame = NSRect(x: 0, y: 0, width: 360, height: 58)
        alert.accessoryView = box
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "取消")
        return (alert, nameField, descField)
    }

    @MainActor @objc private func createKnowledgeTapped() {
        let (alert, nameField, descField) = kbFormAlert(title: "新建知识库", confirm: "创建", name: "", desc: "")
        alert.window.initialFirstResponder = nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { toast("知识库名称不能为空"); return }
        let desc = descField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let res = await Bridge.post("/api/knowledge-bases", ["action": "create", "name": name, "description": desc])
            await wxMainAwait { [weak self] in
                if res?["ok"] as? Bool == true {
                    self?.toast("已创建知识库 ✓")
                    self?.loadKnowledgeBases()
                } else {
                    self?.toast(res?["error"] as? String ?? "创建失败")
                }
            }
        }
    }

    @MainActor @objc private func renameKnowledgeTapped(_ sender: NSButton) {
        guard let kid = sender.identifier?.rawValue else { return }
        showEditKnowledgeInfoAlert(kid)
    }

    @MainActor @objc private func editCurrentKnowledgeInfoTapped() {
        guard let kid = editingKbId else { return }
        showEditKnowledgeInfoAlert(kid)
    }

    private func showEditKnowledgeInfoAlert(_ kid: String) {
        guard let kb = knowledgeList.first(where: { ($0["id"] as? String) == kid }) else { return }
        let (alert, nameField, descField) = kbFormAlert(title: "编辑知识库信息", confirm: "保存",
                                                        name: kb["name"] as? String ?? "",
                                                        desc: kb["description"] as? String ?? "")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { toast("知识库名称不能为空"); return }
        let desc = descField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let res = await Bridge.post("/api/knowledge-bases", ["action": "update", "id": kid, "name": name, "description": desc])
            await wxMainAwait { [weak self] in
                if res?["ok"] as? Bool == true {
                    self?.toast("已保存 ✓")
                    self?.loadKnowledgeBases()
                } else {
                    self?.toast(res?["error"] as? String ?? "保存失败")
                }
            }
        }
    }

    @MainActor @objc private func deleteKnowledgeTapped(_ sender: NSButton) {
        guard let kid = sender.identifier?.rawValue,
              let kb = knowledgeList.first(where: { ($0["id"] as? String) == kid }) else { return }
        let name = kb["name"] as? String ?? "该知识库"
        let usedBy = agents.filter { (($0["knowledge_base_ids"] as? [String]) ?? []).contains(kid) }
            .compactMap { $0["name"] as? String }
        let alert = NSAlert()
        alert.messageText = "删除知识库「\(name)」？"
        alert.informativeText = usedBy.isEmpty
            ? "删除后其文档将不再参与检索（仅做标记删除，不物理清空底层数据）。"
            : "当前有 AI数字员工正在引用它：\(usedBy.joined(separator: "、"))。删除后这些 AI数字员工将检索不到该库内容。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            let res = await Bridge.post("/api/knowledge-bases", ["action": "delete", "id": kid])
            await wxMainAwait { [weak self] in
                if res?["ok"] as? Bool == true {
                    if self?.editingKbId == kid {
                        self?.editingKbId = nil
                        self?.rebuildKbDocsItems()
                    }
                    self?.toast("已删除")
                    self?.loadKnowledgeBases()
                } else {
                    self?.toast(res?["error"] as? String ?? "删除失败")
                }
            }
        }
    }

    @MainActor @objc private func newKnowledgeDocTapped() {
        kbSelectedDocId = nil
        kbPendingSourceName = ""
        rebuildKbDocsItems()
    }

    @MainActor @objc private func importKnowledgeFileTapped() {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["txt", "md", "markdown"]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), data.count <= 4 * 1024 * 1024 else {
            toast("文件读取失败或超过 4MB")
            return
        }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))
            ?? String(data: data, encoding: .utf16)
        guard let content = text else { toast("无法识别文件编码，请使用 UTF-8 文本"); return }
        kbPendingSourceName = url.lastPathComponent
        if kbDocTitleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            kbDocTitleField.stringValue = url.deletingPathExtension().lastPathComponent
        }
        kbDocContentView?.string = content
        kbDocFileLabel?.stringValue = "已读取：\(url.lastPathComponent)（\(content.count) 字）"
    }

    @MainActor @objc private func saveKnowledgeDocTapped() {
        guard let kid = editingKbId else { return }
        let title = kbDocTitleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = kbDocContentView?.string ?? ""
        guard !title.isEmpty else { toast("请填写文档标题"); return }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { toast("文档内容不能为空"); return }
        var body: [String: Any] = ["action": kbSelectedDocId == nil ? "create" : "update",
                                   "kb_id": kid, "title": title, "content": content,
                                   "source_name": kbPendingSourceName]
        if let did = kbSelectedDocId { body["id"] = did }
        Task {
            let res = await Bridge.post("/api/knowledge-documents", body, timeout: 60)
            await wxMainAwait { [weak self] in
                if res?["ok"] as? Bool == true {
                    let cnt = res?["chunk_count"] as? Int ?? 0
                    self?.kbSelectedDocId = nil
                    self?.kbPendingSourceName = ""
                    self?.kbDocTitleField.stringValue = ""
                    self?.kbDocContentView?.string = ""
                    self?.toast("已保存并建立 \(cnt) 个分块 ✓")
                    self?.loadKnowledgeBases()
                } else {
                    self?.toast(res?["error"] as? String ?? "保存文档失败")
                }
            }
        }
    }

    @MainActor @objc private func editKnowledgeDocTapped(_ sender: NSButton) {
        guard let did = sender.identifier?.rawValue,
              let doc = kbDocuments.first(where: { ($0["id"] as? String) == did }) else { return }
        kbSelectedDocId = did
        kbPendingSourceName = doc["source_name"] as? String ?? ""
        kbDocTitleField.stringValue = doc["title"] as? String ?? ""
        kbDocContentView?.string = doc["content"] as? String ?? ""
        kbDocFileLabel?.stringValue = kbPendingSourceName.isEmpty ? "支持 UTF-8 纯文本 / Markdown" : "来源：\(kbPendingSourceName)"
        rebuildKbDocsItems()
        kbDocTitleField.stringValue = doc["title"] as? String ?? ""
        kbDocContentView?.string = doc["content"] as? String ?? ""
    }

    @MainActor @objc private func deleteKnowledgeDocTapped(_ sender: NSButton) {
        guard let did = sender.identifier?.rawValue else { return }
        let alert = NSAlert()
        alert.messageText = "移除该文档？"
        alert.informativeText = "移除后不再参与知识库检索。"
        alert.addButton(withTitle: "移除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            let res = await Bridge.post("/api/knowledge-documents", ["action": "delete", "id": did])
            await wxMainAwait { [weak self] in
                if res?["ok"] as? Bool == true {
                    if self?.kbSelectedDocId == did {
                        self?.kbSelectedDocId = nil
                        self?.kbPendingSourceName = ""
                        self?.kbDocTitleField.stringValue = ""
                        self?.kbDocContentView?.string = ""
                    }
                    self?.toast("已移除")
                    self?.loadKnowledgeBases()
                } else {
                    self?.toast(res?["error"] as? String ?? "移除失败")
                }
            }
        }
    }

    @MainActor @objc private func testKnowledgeSearchTapped() {
        guard let kid = editingKbId else { return }
        let query = kbTestQueryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { toast("请输入测试问题"); return }
        Task {
            let res = await Bridge.post("/api/knowledge-search-test", ["kb_ids": [kid], "query": query])
            await wxMainAwait { [weak self] in
                guard let self, let st = self.kbTestResultsStack else { return }
                for v in st.arrangedSubviews {
                    st.removeArrangedSubview(v)
                    v.removeFromSuperview()
                }
                let items = res?["items"] as? [[String: Any]] ?? []
                if items.isEmpty {
                    let empty = hint("未命中相关分块（当前仅做全文检索，无向量语义扩展）。", size: 11.5)
                    st.addArrangedSubview(empty)
                    empty.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
                    return
                }
                for (i, hit) in items.enumerated() {
                    let title = hit["title"] as? String ?? "文档"
                    let score = hit["score"] as? Double ?? 0
                    let text = hit["text"] as? String ?? ""
                    st.addArrangedSubview(lbl("#\(i + 1) \(title) · 相关度 \(String(format: "%.3f", score))", 11.5, UI.blue, .medium))
                    st.addArrangedSubview(hint(text, size: 11.5))
                }
            }
        }
    }

    private func urllibQuote(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    // MARK: - Bot 自动化执行记录（列表展示，最近 200 条，仅本机保存）
    private let agentRunListStack = NSStackView()
    private let agentRunBotFilter = NSPopUpButton()
    private let agentRunStatusFilter = NSPopUpButton()
    private let agentRunOutcomeFilter = NSPopUpButton()
    private var agentRunScrollView: NSScrollView?
    private var agentRunCountLabel: NSTextField?
    private var agentRuns: [[String: Any]] = []
    private var expandedAgentRunKey: String?
    private var agentRunLogLoading = false

    private func buildAgentRunLogCard() {
        let (_, rSt) = card("执行记录", tab: 0, tag: "最近 200 条 · 仅本机保存")

        let bar = NSStackView()
        bar.orientation = .horizontal; bar.spacing = 8; bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false

        agentRunBotFilter.font = .systemFont(ofSize: 11.5)
        agentRunBotFilter.target = self
        agentRunBotFilter.action = #selector(agentRunFilterChanged)
        agentRunBotFilter.translatesAutoresizingMaskIntoConstraints = false
        agentRunBotFilter.widthAnchor.constraint(equalToConstant: 150).isActive = true
        bar.addArrangedSubview(agentRunBotFilter)

        agentRunStatusFilter.font = .systemFont(ofSize: 11.5)
        agentRunStatusFilter.target = self
        agentRunStatusFilter.action = #selector(agentRunFilterChanged)
        agentRunStatusFilter.translatesAutoresizingMaskIntoConstraints = false
        for (title, key) in [
            ("规则：命中", "hit"), ("规则：全部", ""), ("未命中", "skipped"),
            ("其他员工已执行", "superseded"), ("已过滤", "filtered"), ("已丢弃", "discarded"), ("出错", "error"),
        ] {
            agentRunStatusFilter.addItem(withTitle: title)
            agentRunStatusFilter.item(at: agentRunStatusFilter.numberOfItems - 1)?.representedObject = key
        }
        agentRunStatusFilter.selectItem(at: 0)
        agentRunStatusFilter.widthAnchor.constraint(equalToConstant: 142).isActive = true
        bar.addArrangedSubview(agentRunStatusFilter)

        agentRunOutcomeFilter.font = .systemFont(ofSize: 11.5)
        agentRunOutcomeFilter.target = self
        agentRunOutcomeFilter.action = #selector(agentRunFilterChanged)
        agentRunOutcomeFilter.translatesAutoresizingMaskIntoConstraints = false
        for (title, key) in [
            ("结果：全部", ""), ("已发送", "sent"), ("已填草稿", "waiting"), ("发送中", "sending"), ("待处理", "pending"),
            ("发送失败", "failed"), ("待核对", "uncertain"), ("新消息中止", "stale"), ("已停止", "cancelled"),
            ("已写日历", "calendar_added"), ("待办已完成", "todo_completed"), ("无结果", "none"),
        ] {
            agentRunOutcomeFilter.addItem(withTitle: title)
            agentRunOutcomeFilter.item(at: agentRunOutcomeFilter.numberOfItems - 1)?.representedObject = key
        }
        agentRunOutcomeFilter.selectItem(at: 0)
        agentRunOutcomeFilter.widthAnchor.constraint(equalToConstant: 126).isActive = true
        bar.addArrangedSubview(agentRunOutcomeFilter)
        reloadAgentRunBotOptions()

        bar.addArrangedSubview(spacer())
        let cntLbl = lbl("加载中…", 11.5, UI.dim)
        agentRunCountLabel = cntLbl
        bar.addArrangedSubview(cntLbl)
        let refreshBtn = NSButton(title: "刷新记录", target: self, action: #selector(refreshAgentRunsTapped))
        refreshBtn.bezelStyle = .rounded
        refreshBtn.font = .systemFont(ofSize: 11.5)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false
        bar.addArrangedSubview(refreshBtn)
        rSt.addArrangedSubview(bar)
        bar.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true

        // 列表表头：与数据行固定列宽一一对应
        let header = NSStackView()
        header.orientation = .horizontal; header.spacing = 10; header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        header.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        header.addArrangedSubview(runColLabel("时间", 118))
        header.addArrangedSubview(runColLabel("功能", 68))
        header.addArrangedSubview(runFlexLabel("AI数字员工 · 会话"))
        header.addArrangedSubview(runColLabel("状态", 118))
        header.addArrangedSubview(runColLabel("执行结果", 108))
        header.addArrangedSubview(runColLabel("", 14))
        rSt.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        addDivider(to: rSt)

        let sv = NSScrollView()
        sv.borderType = .noBorder
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        let doc = NSView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        agentRunListStack.orientation = .vertical
        agentRunListStack.alignment = .leading
        agentRunListStack.spacing = 0
        agentRunListStack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(agentRunListStack)
        NSLayoutConstraint.activate([
            agentRunListStack.topAnchor.constraint(equalTo: doc.topAnchor),
            agentRunListStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            agentRunListStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            agentRunListStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        sv.documentView = doc
        rSt.addArrangedSubview(sv)
        NSLayoutConstraint.activate([
            sv.widthAnchor.constraint(equalTo: rSt.widthAnchor),
            sv.heightAnchor.constraint(equalToConstant: 320),
            doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor),
            // 数据少时 documentView 高度小于可视区会被垂直停靠到底部，
            // 导致表头与数据行之间出现大片空白；强制 doc 至少撑满可视区高度
            doc.heightAnchor.constraint(greaterThanOrEqualTo: sv.contentView.heightAnchor),
        ])
        agentRunScrollView = sv
        renderAgentRunList(message: "正在加载执行记录…")
    }

    private func runColLabel(_ text: String, _ width: CGFloat) -> NSTextField {
        let l = lbl(text, 11, UI.dim, .medium)
        l.alignment = .left
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        return l
    }

    private func runFlexLabel(_ text: String) -> NSTextField {
        let l = lbl(text, 11, UI.dim, .medium)
        l.lineBreakMode = .byTruncatingTail
        l.setContentHuggingPriority(.init(1), for: .horizontal)
        return l
    }

    @MainActor @objc private func refreshAgentRunsTapped() {
        loadAgentRuns()
    }

    @MainActor func loadAgentRuns() {
        guard !agentRunLogLoading else { return }
        agentRunLogLoading = true
        if agentRuns.isEmpty { agentRunCountLabel?.stringValue = "加载中…" }
        Task {
            defer { wxOnMain { [weak self] in self?.agentRunLogLoading = false } }
            do {
                let (d, resp) = try await URLSession.shared.data(from: URL(string: ASST_BASE + "/api/agent-runs?limit=200")!)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let items = j["items"] as? [[String: Any]] else { throw URLError(.badServerResponse) }
                await wxMainAwait { [weak self] in
                    self?.agentRuns = items
                    self?.rebuildAgentRunRows()
                }
            } catch {
                await wxMainAwait { [weak self] in
                    guard let self else { return }
                    self.agentRuns = []
                    self.agentRunCountLabel?.stringValue = "加载失败"
                    self.renderAgentRunList(message: "执行记录加载失败，请确认助手服务（9300）已启动后点「刷新记录」。")
                }
            }
        }
    }

    private static let runFeatureNames = ["suggest": "建议回复", "reminder": "日历提醒", "insights": "待办/总结"]
    private static let runStatusNames = [
        "generated": "已生成", "filtered": "已过滤", "discarded": "已丢弃",
        "skipped": "未命中", "superseded": "其他AI数字员工已执行", "error": "出错",
    ]
    private static let runOutcomeNames = [
        "pending": "待处理", "sending": "发送中", "sent": "已发送", "waiting": "已填草稿", "stale": "新消息中止",
        "failed": "发送失败", "uncertain": "待核对", "cancelled": "已停止",
        "calendar_added": "已写日历", "calendar_dismissed": "已取消提醒",
        "todo_completed": "待办已完成", "dismissed": "已忽略", "none": "—",
    ]

    private func reloadAgentRunBotOptions() {
        let prev = agentRunBotFilter.selectedItem?.representedObject as? String
        agentRunBotFilter.removeAllItems()
        agentRunBotFilter.addItem(withTitle: "全部 AI数字员工")
        agentRunBotFilter.item(at: 0)?.representedObject = ""

        var bots: [(id: String, name: String)] = []
        for ag in agents {
            let aid = ag["id"] as? String ?? ""
            let name = (ag["name"] as? String ?? "").isEmpty ? "未命名 AI数字员工" : (ag["name"] as? String ?? "未命名 AI数字员工")
            if !aid.isEmpty && !bots.contains(where: { $0.id == aid }) { bots.append((aid, name)) }
        }
        for it in agentRuns {
            let aid = it["agent_id"] as? String ?? ""
            let name = it["agent_name"] as? String ?? ""
            guard !name.isEmpty else { continue }
            let key = aid.isEmpty ? name : aid
            if !bots.contains(where: { $0.id == key }) { bots.append((key, name)) }
        }
        for b in bots {
            agentRunBotFilter.addItem(withTitle: b.name)
            agentRunBotFilter.item(at: agentRunBotFilter.numberOfItems - 1)?.representedObject = b.id
        }
        if agentRuns.contains(where: { ($0["agent_name"] as? String ?? "").isEmpty }) {
            agentRunBotFilter.addItem(withTitle: "未命中 AI数字员工")
            agentRunBotFilter.item(at: agentRunBotFilter.numberOfItems - 1)?.representedObject = "__unmatched__"
        }
        if let prev, let idx = agentRunBotFilter.itemArray.firstIndex(where: { ($0.representedObject as? String) == prev }) {
            agentRunBotFilter.selectItem(at: idx)
        } else {
            agentRunBotFilter.selectItem(at: 0)
        }
    }

    @objc private func agentRunFilterChanged() {
        expandedAgentRunKey = nil
        rebuildAgentRunRows()
    }

    private func filteredAgentRuns() -> [[String: Any]] {
        let botKey = agentRunBotFilter.selectedItem?.representedObject as? String ?? ""
        let stKey = agentRunStatusFilter.selectedItem?.representedObject as? String ?? "hit"
        let ocKey = agentRunOutcomeFilter.selectedItem?.representedObject as? String ?? ""
        return agentRuns.filter { it in
            let agId = it["agent_id"] as? String ?? ""
            let agName = it["agent_name"] as? String ?? ""
            if !botKey.isEmpty {
                if botKey == "__unmatched__" {
                    if !agId.isEmpty || !agName.isEmpty { return false }
                } else if agId != botKey && agName != botKey {
                    return false
                }
            }
            let st = it["status"] as? String ?? ""
            let oc = it["outcome"] as? String ?? ""
            if !ocKey.isEmpty && !(st == "generated" && oc == ocKey) { return false }
            switch stKey {
            case "hit": return st != "skipped"
            case "": return true
            default: return st == stKey
            }
        }
    }

    private func rebuildAgentRunRows() {
        reloadAgentRunBotOptions()
        let shown = filteredAgentRuns()
        let suffix = shown.count == agentRuns.count ? "共 \(agentRuns.count) 条" : "筛选 \(shown.count) / \(agentRuns.count) 条"
        agentRunCountLabel?.stringValue = "\(suffix) · 点击行展开"
        if shown.isEmpty {
            expandedAgentRunKey = nil
            renderAgentRunList(message: agentRuns.isEmpty
                ? "暂无执行记录。收到好友/群新消息并触发自动化后会显示在这里。"
                : "当前筛选条件下没有记录（默认仅显示「命中」，可切换状态为「全部」查看未命中记录）。")
            return
        }
        let keys = Set(shown.map { agentRunKey($0) })
        if let k = expandedAgentRunKey, !keys.contains(k) { expandedAgentRunKey = nil }

        renderAgentRunList(message: nil)
        for (idx, it) in shown.enumerated() {
            let key = agentRunKey(it)
            let row = makeAgentRunRow(it, index: idx, expanded: key == expandedAgentRunKey)
            agentRunListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: agentRunListStack.widthAnchor).isActive = true
            if key == expandedAgentRunKey {
                let detail = makeAgentRunDetail(it)
                agentRunListStack.addArrangedSubview(detail)
                detail.widthAnchor.constraint(equalTo: agentRunListStack.widthAnchor).isActive = true
            }
        }
    }

    private func renderAgentRunList(message: String?) {
        for v in agentRunListStack.arrangedSubviews {
            agentRunListStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        if let msg = message {
            let l = hint(msg, size: 12)
            l.alignment = .center
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(l)
            NSLayoutConstraint.activate([
                l.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                l.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 40),
                l.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -20),
                l.leadingAnchor.constraint(greaterThanOrEqualTo: wrap.leadingAnchor, constant: 20),
                l.trailingAnchor.constraint(lessThanOrEqualTo: wrap.trailingAnchor, constant: -20),
            ])
            agentRunListStack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: agentRunListStack.widthAnchor).isActive = true
        }
    }

    private func agentRunKey(_ it: [String: Any]) -> String {
        "\(it["run_id"] as? String ?? "")#\(it["ts"] as? String ?? "")#\(it["feature"] as? String ?? "")"
    }

    private func makeAgentRunRow(_ it: [String: Any], index: Int, expanded: Bool) -> NSView {
        let key = agentRunKey(it)
        let wrap = NSView()
        wrap.wantsLayer = true
        wrap.translatesAutoresizingMaskIntoConstraints = false
        if expanded {
            wrap.layer?.backgroundColor = UI.pale.withAlphaComponent(0.75).cgColor
        } else if index % 2 == 1 {
            wrap.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.018).cgColor
        }

        let row = NSStackView()
        row.orientation = .horizontal; row.spacing = 10; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        row.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)

        let rawTs = it["ts"] as? String ?? ""
        let ts = rawTs.count >= 16 ? String(rawTs.dropFirst(5)) : rawTs
        row.addArrangedSubview(runCell(ts, width: 118, color: UI.dim))

        let featKey = it["feature"] as? String ?? ""
        let feat = Self.runFeatureNames[featKey] ?? "自动化"
        let featBadge = runCell(feat, width: 68, color: UI.footText, weight: .medium)
        row.addArrangedSubview(featBadge)

        let ag = (it["agent_name"] as? String ?? "").isEmpty ? "未命中 AI数字员工" : (it["agent_name"] as? String ?? "")
        let who = (it["talker_name"] as? String ?? "").isEmpty ? (it["talker"] as? String ?? "") : (it["talker_name"] as? String ?? "")
        let title = "\(ag) · \(who)"
        let titleLbl = runFlexLabel(title)
        titleLbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLbl.textColor = it["agent_name"] as? String ?? "" == "" ? UI.dim : UI.text
        titleLbl.toolTip = title
        row.addArrangedSubview(titleLbl)

        let stKey = it["status"] as? String ?? ""
        let stLabel = Self.runStatusNames[stKey] ?? stKey
        let stColor: NSColor = {
            switch stKey {
            case "generated": return UI.blue
            case "filtered", "skipped": return UI.dim
            case "discarded", "superseded": return UI.warn
            case "error": return UI.red
            default: return UI.footText
            }
        }()
        let stCell = runCell(stLabel, width: 118, color: stColor, weight: .medium)
        stCell.toolTip = stLabel
        row.addArrangedSubview(stCell)

        let ocKey = it["outcome"] as? String ?? "none"
        let ocLabel = stKey == "generated" ? (Self.runOutcomeNames[ocKey] ?? ocKey) : "—"
        let ocColor: NSColor = {
            switch ocKey {
            case "sent", "calendar_added", "todo_completed": return UI.green
            case "pending", "waiting", "sending", "uncertain": return UI.blue
            case "stale", "cancelled": return UI.warn
            case "failed": return UI.red
            default: return UI.dim
            }
        }()
        let ocCell = runCell(ocLabel, width: 108, color: ocColor, weight: ocKey == "none" ? .regular : .medium)
        let note = it["outcome_note"] as? String ?? ""
        ocCell.toolTip = note.isEmpty ? ocLabel : "\(ocLabel)：\(note)"
        row.addArrangedSubview(ocCell)

        let arrow = lbl(expanded ? "⌄" : "›", 12, UI.dim, .medium)
        arrow.alignment = .center
        arrow.widthAnchor.constraint(equalToConstant: 14).isActive = true
        row.addArrangedSubview(arrow)

        wrap.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: wrap.topAnchor),
            row.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            wrap.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(agentRunRowTapped(_:)))
        wrap.identifier = NSUserInterfaceItemIdentifier(key)
        wrap.addGestureRecognizer(click)
        return wrap
    }

    @objc private func agentRunRowTapped(_ sender: NSClickGestureRecognizer) {
        guard let key = sender.view?.identifier?.rawValue else { return }
        expandedAgentRunKey = expandedAgentRunKey == key ? nil : key
        let offset = agentRunScrollView?.contentView.bounds.origin
        rebuildAgentRunRows()
        if let sv = agentRunScrollView, let pt = offset {
            sv.contentView.scroll(pt)
            sv.reflectScrolledClipView(sv.contentView)
        }
    }

    private func makeAgentRunDetail(_ it: [String: Any]) -> NSView {
        let wrap = NSView()
        wrap.wantsLayer = true
        wrap.layer?.backgroundColor = UI.pale.withAlphaComponent(0.4).cgColor
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let st = NSStackView()
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 5
        st.translatesAutoresizingMaskIntoConstraints = false
        st.edgeInsets = NSEdgeInsets(top: 8, left: 164, bottom: 10, right: 16)

        let input = (it["input"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let output = (it["output"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stNote = (it["status_note"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ocNote = (it["outcome_note"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stKey = it["status"] as? String ?? ""
        let ocKey = it["outcome"] as? String ?? "none"

        st.addArrangedSubview(runDetailLine("输入", input.isEmpty ? "（空）" : input))
        if !output.isEmpty { st.addArrangedSubview(runDetailLine("输出", output)) }
        if !stNote.isEmpty, stNote != "已生成候选回复" {
            st.addArrangedSubview(runDetailLine("状态说明", stNote))
        }
        if stKey == "generated", !ocNote.isEmpty, ocKey != "none", ocNote != Self.runOutcomeNames[ocKey] {
            st.addArrangedSubview(runDetailLine("结果说明", ocNote))
        }
        if let hist = it["outcome_history"] as? [[String: Any]], !hist.isEmpty {
            let flow = hist.compactMap { h -> String? in
                guard let k = h["outcome"] as? String else { return nil }
                let ts = String((h["ts"] as? String ?? "").dropFirst(11))
                return "\(ts) \(Self.runOutcomeNames[k] ?? k)"
            }.joined(separator: " → ")
            st.addArrangedSubview(runDetailLine("状态流转", flow))
        }

        wrap.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: wrap.topAnchor),
            st.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            st.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            st.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
        ])
        return wrap
    }

    private func runDetailLine(_ label: String, _ content: String) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal; row.spacing = 8; row.alignment = .top
        row.translatesAutoresizingMaskIntoConstraints = false
        let k = lbl(label, 11, UI.dim, .medium)
        k.widthAnchor.constraint(equalToConstant: 48).isActive = true
        row.addArrangedSubview(k)
        let v = hint(content, size: 11.5)
        v.textColor = UI.text
        v.isSelectable = true
        row.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -56).isActive = true
        return row
    }

    private func runCell(_ text: String, width: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) -> NSTextField {
        let l = lbl(text, 11.5, color, weight)
        l.alignment = .left
        l.lineBreakMode = .byTruncatingTail
        l.toolTip = text
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        return l
    }

    private func parseCommaWords(_ s: String) -> [String] {
        s.replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func defaultAgentDict(name: String, inheriting first: [String: Any]? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "id": UUID().uuidString.lowercased(),
            "name": name,
            "enabled": false,
            "provider": "deepseek", "base_url": "https://api.deepseek.com/v1", "api_key": "", "model": "deepseek-chat",
            "history_turns": 20,
            "system_prompt": "你是一名微信聊天助手。根据对话历史，帮我起草候选回复。",
            "knowledge": "",
            "knowledge_base_ids": [],
            "scope_friends": true, "scope_friend_labels": [],
            "scope_groups": false, "scope_group_keywords": [], "scope_group_at_only": false,
            "auto_suggest": true, "auto_suggest_friends": true, "auto_suggest_friend_labels": [],
            "auto_suggest_groups": false, "auto_suggest_group_keywords": [], "auto_suggest_group_at_only": false,
            "stop_on_new_msg": true, "stopwords": [], "sensitive_words": [],
            "auto_reminder": false, "auto_reminder_friends": true, "auto_reminder_friend_labels": [],
            "auto_reminder_groups": false, "auto_reminder_group_keywords": [], "auto_reminder_group_at_only": false,
            "auto_todos": false, "auto_summary": false,
            "auto_insights_friends": true, "auto_insights_friend_labels": [],
            "auto_insights_groups": false, "auto_insights_group_keywords": [], "auto_insights_group_at_only": false,
            "auto_todo_summary_interval": 20,
        ]
        if let first {
            for k in ["provider", "base_url", "model", "history_turns"] {
                if let v = first[k] { d[k] = v }
            }
        }
        return d
    }

    @objc private func agentNameEdited() {
        guard !isApplyingAgent, agents.indices.contains(selectedAgentIndex) else { return }
        let name = agentNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        agents[selectedAgentIndex]["name"] = name.isEmpty ? "未命名 AI数字员工" : String(name.prefix(40))
        refreshBotEditorTitle()
    }

    @MainActor @objc private func addAgentTapped() {
        collectAgentFromControls()
        let d = defaultAgentDict(name: "新 AI数字员工 \(agents.count + 1)", inheriting: agents.first)
        agents.append(d)
        openBotEditor(agents.count - 1)
        toast("已新建 AI数字员工，配置后请点击底部保存")
    }

    @MainActor @objc private func duplicateAgentTapped() {
        collectAgentFromControls()
        guard agents.indices.contains(selectedAgentIndex) else { return }
        let inEditor = editingBotIndex != nil
        let src = agents[selectedAgentIndex]
        var copy = src
        let newId = UUID().uuidString.lowercased()
        copy["id"] = newId
        copy["name"] = (src["name"] as? String ?? "AI数字员工") + " 副本"
        copy["clone_from"] = src["id"] as? String ?? ""
        agents.insert(copy, at: selectedAgentIndex + 1)
        selectedAgentIndex += 1
        if inEditor {
            openBotEditor(selectedAgentIndex)
        } else {
            refreshAgentManagerUI()
            rebuildBotListItems()
        }
        toast("已复制 AI数字员工（沿用原模型 Key，保存后生效）")
    }

    @MainActor @objc private func deleteAgentTapped() {
        guard agents.indices.contains(selectedAgentIndex) else { return }
        let name = agents[selectedAgentIndex]["name"] as? String ?? "当前 AI数字员工"
        let a = NSAlert()
        a.messageText = "删除 AI数字员工「\(name)」？"
        a.informativeText = agents.count == 1
            ? "这是最后一个 AI数字员工，删除保存后将不再有任何自动回复/提醒，且不会回退全局配置。"
            : "删除后该 AI数字员工的独立配置将移除，保存后生效。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        agents.remove(at: selectedAgentIndex)
        if agents.isEmpty {
            selectedAgentIndex = 0
            clearAgentControls()
        } else {
            selectedAgentIndex = min(selectedAgentIndex, agents.count - 1)
            applyAgentToControls(agents[selectedAgentIndex])
        }
        if currentSettingsTab == 0 {
            backToBotListTapped()
        } else {
            refreshAgentManagerUI()
        }
        toast("已移除，请点击底部保存配置")
    }

    @objc private func moveAgentUpTapped() { moveSelectedAgent(by: -1) }
    @objc private func moveAgentDownTapped() { moveSelectedAgent(by: 1) }

    private func moveSelectedAgent(by delta: Int) {
        guard editingBotIndex != nil else {
            moveBotAtIndex(selectedAgentIndex, by: delta)
            return
        }
        collectAgentFromControls()
        let from = selectedAgentIndex
        let to = from + delta
        guard agents.indices.contains(from), agents.indices.contains(to) else { return }
        agents.swapAt(from, to)
        selectedAgentIndex = to
        editingBotIndex = to
        refreshAgentManagerUI()
        toast(to == 0 ? "已置顶：该 AI数字员工将最先匹配所有对应会话" : "已调整优先级")
    }

    private func refreshAgentManagerUI() {
        isApplyingAgent = true
        defer { isApplyingAgent = false }
        if agents.indices.contains(selectedAgentIndex) {
            let ag = agents[selectedAgentIndex]
            let enabled = (ag["enabled"] as? Bool) ?? false
            agentEnabledCheck.state = enabled ? .on : .off
            if agentNameField.currentEditor() == nil {
                agentNameField.stringValue = ag["name"] as? String ?? "未命名 AI数字员工"
            }
            agentScopeHint.stringValue = agentScopeWarning(ag, index: selectedAgentIndex)
            agentUpBtn.isEnabled = selectedAgentIndex > 0
            agentDownBtn.isEnabled = selectedAgentIndex < agents.count - 1
            agentOrderLabel.stringValue = "第 \(selectedAgentIndex + 1) / \(agents.count)"
            agentDeleteBtn.isEnabled = true
        } else {
            agentEnabledCheck.state = .off
            agentScopeHint.stringValue = agents.isEmpty ? "当前没有 AI数字员工：请点击上方「新建」添加并保存；保存前不会触发任何自动回复、提醒或待办。" : ""
            agentUpBtn.isEnabled = false
            agentDownBtn.isEnabled = false
            agentOrderLabel.stringValue = ""
            agentDeleteBtn.isEnabled = false
        }
        refreshBotEditorTitle()
    }

    private func agentScopeWarning(_ ag: [String: Any], index: Int) -> String {
        let friendsOn = (ag["scope_friends"] as? Bool) ?? true
        let groupsOn = (ag["scope_groups"] as? Bool) ?? false
        let labels = (ag["scope_friend_labels"] as? [String]) ?? []
        let keywords = (ag["scope_group_keywords"] as? [String]) ?? []
        var full: [String] = []
        if friendsOn && labels.isEmpty { full.append("全部好友") }
        if groupsOn && keywords.isEmpty { full.append("全部群聊") }
        if full.isEmpty { return "好友标签/群关键字留空即为全量匹配；需要细分 AI数字员工生效时，请将细分 AI数字员工排在全量 AI数字员工前面。" }
        return "当前 AI数字员工为全量范围（\(full.joined(separator: "、"))），会匹配全部对应会话；若排在前面，排在后面的细分 AI数字员工将无法命中。"
    }

    private func collectAgentFromControls() {
        guard agents.indices.contains(selectedAgentIndex) else { return }
        updateCurrentAgentFromControls()
    }

    private func updateCurrentAgentFromControls() {
        let idx = selectedAgentIndex
        guard agents.indices.contains(idx) else { return }
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        var ag = agents[idx]
        let editedName = agentNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        ag["name"] = editedName.isEmpty ? "未命名 AI数字员工" : String(editedName.prefix(40))
        ag["provider"] = providerPop.selectedItem?.representedObject as? String ?? "deepseek"
        ag["base_url"] = trim(baseField.stringValue)
        ag["model"] = trim(modelField.stringValue)
        let newKey = trim(keyField.stringValue)
        if !newKey.isEmpty && !newKey.contains("*") { ag["api_key"] = newKey }
        ag["system_prompt"] = sysView.string
        ag["knowledge_base_ids"] = botKbCheckButtons.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }
        ag["enabled"] = agentEnabledCheck.state == .on
        ag["auto_suggest"] = suggestAutoCheck.state == .on
        // Bot 级统一适用范围：写入 scope_* 并同步镜像到三组旧键，兼容悬浮窗提示与旧版回滚
        let friendsOn = botScope.friendCheck.state == .on
        let groupsOn = botScope.groupCheck.state == .on
        let friendLabels = botScope.selectedLabels()
        let groupKeywords = botScope.keywords()
        let atOnly = botScope.atOnly()
        ag["scope_friends"] = friendsOn
        ag["scope_friend_labels"] = friendLabels
        ag["scope_groups"] = groupsOn
        ag["scope_group_keywords"] = groupKeywords
        ag["scope_group_at_only"] = atOnly
        for prefix in ["auto_suggest", "auto_reminder", "auto_insights"] {
            ag["\(prefix)_friends"] = friendsOn
            ag["\(prefix)_friend_labels"] = friendLabels
            ag["\(prefix)_groups"] = groupsOn
            ag["\(prefix)_group_keywords"] = groupKeywords
            ag["\(prefix)_group_at_only"] = atOnly
        }
        ag["stop_on_new_msg"] = stopOnNewMsgCheck.state == .on
        ag["stopwords"] = parseCommaWords(stopwordsField.stringValue)
        ag["sensitive_words"] = parseCommaWords(sensitiveWordsField.stringValue)
        ag["auto_reminder"] = reminderAutoCheck.state == .on
        ag["auto_todos"] = todoAutoCheck.state == .on
        ag["auto_summary"] = summaryAutoCheck.state == .on
        ag["auto_todo_summary_interval"] = min(200, max(5, Int(trim(intervalField.stringValue)) ?? 20))
        agents[idx] = ag
        agentScopeHint.stringValue = agentScopeWarning(ag, index: idx)
        refreshBotEditorTitle()
    }

    private func clearAgentControls() {
        isApplyingAgent = true
        defer {
            isApplyingAgent = false
            refreshAgentManagerUI()
        }
        keyField.stringValue = ""
        keyField.placeholderString = "请先新建或选择 AI数字员工"
        agentEnabledCheck.state = .off
        setBotKbSelection([])
        stopOnNewMsgCheck.state = .on
        stopwordsField.stringValue = ""
        sensitiveWordsField.stringValue = ""
        suggestAutoCheck.state = .on
        reminderAutoCheck.state = .off
        todoAutoCheck.state = .off
        summaryAutoCheck.state = .off
        for ed in allScopeEditors { ed.load(from: ["scope_friends": true, "scope_groups": false]) }
    }

    private func applyAgentToControls(_ ag: [String: Any]) {
        isApplyingAgent = true
        let prov = ag["provider"] as? String ?? "deepseek"
        if let idx = providerPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == prov }) {
            providerPop.selectItem(at: idx)
        }
        modelField.stringValue = ag["model"] as? String ?? ""
        baseField.stringValue = ag["base_url"] as? String ?? ""
        keyField.stringValue = ""
        keyField.placeholderString = (ag["api_key"] as? String ?? "").isEmpty ? "sk-...（本地模型可留空）" : "已保存（留空则不修改）"
        sysView.string = ag["system_prompt"] as? String ?? ""
        rebuildBotKbCheckboxes(selected: (ag["knowledge_base_ids"] as? [String]) ?? [])
        suggestAutoCheck.state = ((ag["auto_suggest"] as? Bool) ?? true) ? .on : .off
        var scopeDict = ag
        if ag["scope_groups"] == nil && ag["scope_friend_labels"] == nil {
            let fallback = ag["auto_suggest_groups"] != nil ? "auto_suggest" : "auto_reminder"
            scopeDict["scope_friends"] = ag["\(fallback)_friends"]
            scopeDict["scope_friend_labels"] = ag["\(fallback)_friend_labels"]
            scopeDict["scope_groups"] = ag["\(fallback)_groups"]
            scopeDict["scope_group_keywords"] = ag["\(fallback)_group_keywords"]
            scopeDict["scope_group_at_only"] = ag["\(fallback)_group_at_only"]
        }
        botScope.load(from: scopeDict)
        stopOnNewMsgCheck.state = ((ag["stop_on_new_msg"] as? Bool) ?? true) ? .on : .off
        stopwordsField.stringValue = ((ag["stopwords"] as? [String]) ?? []).joined(separator: ", ")
        sensitiveWordsField.stringValue = ((ag["sensitive_words"] as? [String]) ?? []).joined(separator: ", ")
        reminderAutoCheck.state = ((ag["auto_reminder"] as? Bool) ?? false) ? .on : .off
        let legacyTodoSummary = (ag["auto_todo_summary"] as? Bool) ?? false
        todoAutoCheck.state = ((ag["auto_todos"] as? Bool) ?? legacyTodoSummary) ? .on : .off
        summaryAutoCheck.state = ((ag["auto_summary"] as? Bool) ?? legacyTodoSummary) ? .on : .off
        intervalField.stringValue = String((ag["auto_todo_summary_interval"] as? Int) ?? 20)
        rebuildFriendLabelOptions()
        isApplyingAgent = false
        refreshAgentManagerUI()
    }

    private func buildForm() {
        buildBotListCard()
        buildAgentManagerCard()
        buildAgentRunLogCard()
        buildBotScopeCard()
        buildKnowledgeBaseTab()

        // ── LLM 模型 ──
        // ── LLM 模型 ──
        let (_, mSt) = card("LLM 模型", tab: 0, tag: "文本分析：建议回复 · 日程提醒 · 待办 · 总结")
        let grid = NSStackView()
        grid.orientation = .horizontal
        grid.spacing = 12
        grid.distribution = .fillEqually
        grid.translatesAutoresizingMaskIntoConstraints = false
        let colProv = NSStackView()
        colProv.orientation = .vertical; colProv.spacing = 6; colProv.alignment = .leading
        colProv.translatesAutoresizingMaskIntoConstraints = false
        colProv.addArrangedSubview(lbl("渠道"))
        providerPop.addItems(withTitles: ["DeepSeek", "Kimi（月之暗面）", "本地 oMLX", "自定义（OpenAI 兼容）"])
        providerPop.item(at:0)?.representedObject = "deepseek"
        providerPop.item(at:1)?.representedObject = "kimi"
        providerPop.item(at:2)?.representedObject = "omlx"
        providerPop.item(at:3)?.representedObject = "custom"
        providerPop.target = self
        providerPop.action = #selector(providerChanged)
        providerPop.translatesAutoresizingMaskIntoConstraints = false
        colProv.addArrangedSubview(providerPop)
        providerPop.widthAnchor.constraint(equalTo: colProv.widthAnchor).isActive = true
        let colModel = NSStackView()
        colModel.orientation = .vertical; colModel.spacing = 6; colModel.alignment = .leading
        colModel.translatesAutoresizingMaskIntoConstraints = false
        colModel.addArrangedSubview(lbl("模型名"))
        modelField.placeholderString = "deepseek-chat"
        modelField.font = .systemFont(ofSize: 13)
        modelField.translatesAutoresizingMaskIntoConstraints = false
        colModel.addArrangedSubview(modelField)
        modelField.widthAnchor.constraint(equalTo: colModel.widthAnchor).isActive = true
        grid.addArrangedSubview(colProv)
        grid.addArrangedSubview(colModel)
        mSt.addArrangedSubview(grid)
        grid.widthAnchor.constraint(equalTo: mSt.widthAnchor).isActive = true
        mSt.addArrangedSubview(lbl("接口地址（OpenAI 兼容 /chat/completions）"))
        baseField.placeholderString = "https://api.deepseek.com/v1"
        baseField.font = .systemFont(ofSize: 13)
        baseField.translatesAutoresizingMaskIntoConstraints = false
        mSt.addArrangedSubview(baseField)
        baseField.widthAnchor.constraint(equalTo: mSt.widthAnchor).isActive = true
        mSt.addArrangedSubview(lbl("API Key"))
        keyField.placeholderString = "已保存（留空则不修改）"
        keyField.font = .systemFont(ofSize: 13)
        keyField.translatesAutoresizingMaskIntoConstraints = false
        mSt.addArrangedSubview(keyField)
        keyField.widthAnchor.constraint(equalTo: mSt.widthAnchor).isActive = true
        mSt.addArrangedSubview(hint("Key 只保存在本机 config.json（权限 600）。"))

        // ── 指挥助手（文字 / 语音指令）──
        let (_, cmdSt) = card("指挥助手", tab: 2, tag: "文字 / 语音指令 · 默认跟随主模型")
        cmdSt.addArrangedSubview(hint("常用句式（发消息、提醒、查聊天记录、查日程、查待办）优先走本地规则；未命中时才调用模型做意图识别。默认复用上方主模型，也可单独指定本地小模型。"))

        let cmdGrid = NSStackView()
        cmdGrid.orientation = .horizontal; cmdGrid.spacing = 12; cmdGrid.distribution = .fillEqually
        cmdGrid.translatesAutoresizingMaskIntoConstraints = false
        let cmdColProv = NSStackView()
        cmdColProv.orientation = .vertical; cmdColProv.spacing = 6; cmdColProv.alignment = .leading
        cmdColProv.translatesAutoresizingMaskIntoConstraints = false
        cmdColProv.addArrangedSubview(lbl("指令识别渠道"))
        cmdProviderPop.addItems(withTitles: ["跟随主模型（推荐）", "DeepSeek", "Kimi（月之暗面）", "本地 oMLX", "自定义（OpenAI 兼容）"])
        cmdProviderPop.item(at: 0)?.representedObject = "inherit"
        cmdProviderPop.item(at: 1)?.representedObject = "deepseek"
        cmdProviderPop.item(at: 2)?.representedObject = "kimi"
        cmdProviderPop.item(at: 3)?.representedObject = "omlx"
        cmdProviderPop.item(at: 4)?.representedObject = "custom"
        cmdProviderPop.target = self
        cmdProviderPop.action = #selector(cmdProviderChanged)
        cmdProviderPop.translatesAutoresizingMaskIntoConstraints = false
        cmdColProv.addArrangedSubview(cmdProviderPop)
        cmdProviderPop.widthAnchor.constraint(equalTo: cmdColProv.widthAnchor).isActive = true
        let cmdColMode = NSStackView()
        cmdColMode.orientation = .vertical; cmdColMode.spacing = 6; cmdColMode.alignment = .leading
        cmdColMode.translatesAutoresizingMaskIntoConstraints = false
        cmdColMode.addArrangedSubview(lbl("指令发消息方式"))
        cmdModePop.addItems(withTitles: ["草稿确认（点击后填入微信）", "全自动（解析后直接发送）"])
        cmdModePop.item(at: 0)?.representedObject = "draft"
        cmdModePop.item(at: 1)?.representedObject = "auto"
        cmdModePop.target = self
        cmdModePop.action = #selector(switchToggled)
        cmdModePop.translatesAutoresizingMaskIntoConstraints = false
        cmdColMode.addArrangedSubview(cmdModePop)
        cmdModePop.widthAnchor.constraint(equalTo: cmdColMode.widthAnchor).isActive = true
        cmdGrid.addArrangedSubview(cmdColProv)
        cmdGrid.addArrangedSubview(cmdColMode)
        cmdSt.addArrangedSubview(cmdGrid)
        cmdGrid.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true

        let cmdIntentGrid = NSStackView()
        cmdIntentGrid.orientation = .horizontal; cmdIntentGrid.spacing = 12; cmdIntentGrid.distribution = .fillEqually
        cmdIntentGrid.translatesAutoresizingMaskIntoConstraints = false
        let cmdColJudge = NSStackView()
        cmdColJudge.orientation = .vertical; cmdColJudge.spacing = 6; cmdColJudge.alignment = .leading
        cmdColJudge.translatesAutoresizingMaskIntoConstraints = false
        cmdColJudge.addArrangedSubview(lbl("语音意图判别"))
        cmdIntentJudgePop.addItems(withTitles: ["内置 jev（本地 ~20ms，推荐）", "用户 LLM（判别 + 纠错）"])
        cmdIntentJudgePop.item(at: 0)?.representedObject = "jev"
        cmdIntentJudgePop.item(at: 1)?.representedObject = "llm"
        cmdIntentJudgePop.target = self
        cmdIntentJudgePop.action = #selector(switchToggled)
        cmdIntentJudgePop.translatesAutoresizingMaskIntoConstraints = false
        cmdColJudge.addArrangedSubview(cmdIntentJudgePop)
        cmdIntentJudgePop.widthAnchor.constraint(equalTo: cmdColJudge.widthAnchor).isActive = true
        let cmdColCorrect = NSStackView()
        cmdColCorrect.orientation = .vertical; cmdColCorrect.spacing = 6; cmdColCorrect.alignment = .leading
        cmdColCorrect.translatesAutoresizingMaskIntoConstraints = false
        cmdColCorrect.addArrangedSubview(lbl("相关后纠错"))
        cmdIntentCorrectCheck.font = .systemFont(ofSize: 12)
        cmdIntentCorrectCheck.target = self
        cmdIntentCorrectCheck.action = #selector(switchToggled)
        cmdIntentCorrectCheck.translatesAutoresizingMaskIntoConstraints = false
        cmdColCorrect.addArrangedSubview(cmdIntentCorrectCheck)
        cmdIntentGrid.addArrangedSubview(cmdColJudge)
        cmdIntentGrid.addArrangedSubview(cmdColCorrect)
        cmdSt.addArrangedSubview(cmdIntentGrid)
        cmdIntentGrid.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true
        cmdSt.addArrangedSubview(hint("语音意图判别默认内置 jev（bge 小模型，本地 ~20ms，不依赖主模型）；相关后可选纠错，纠错模型走上方「指令识别渠道」（默认跟随主模型）。"))

        let cmdModelGrid = NSStackView()
        cmdModelGrid.orientation = .horizontal; cmdModelGrid.spacing = 12; cmdModelGrid.distribution = .fillEqually
        cmdModelGrid.translatesAutoresizingMaskIntoConstraints = false
        let cmdColBase = NSStackView()
        cmdColBase.orientation = .vertical; cmdColBase.spacing = 6; cmdColBase.alignment = .leading
        cmdColBase.translatesAutoresizingMaskIntoConstraints = false
        cmdColBase.addArrangedSubview(lbl("接口地址（OpenAI 兼容）"))
        cmdBaseField.placeholderString = "与上方主模型一致"
        cmdBaseField.font = .systemFont(ofSize: 13)
        cmdBaseField.translatesAutoresizingMaskIntoConstraints = false
        cmdColBase.addArrangedSubview(cmdBaseField)
        cmdBaseField.widthAnchor.constraint(equalTo: cmdColBase.widthAnchor).isActive = true
        let cmdColModel = NSStackView()
        cmdColModel.orientation = .vertical; cmdColModel.spacing = 6; cmdColModel.alignment = .leading
        cmdColModel.translatesAutoresizingMaskIntoConstraints = false
        cmdColModel.addArrangedSubview(lbl("指令模型名"))
        cmdModelField.placeholderString = "与上方主模型一致"
        cmdModelField.font = .systemFont(ofSize: 13)
        cmdModelField.translatesAutoresizingMaskIntoConstraints = false
        cmdColModel.addArrangedSubview(cmdModelField)
        cmdModelField.widthAnchor.constraint(equalTo: cmdColModel.widthAnchor).isActive = true
        cmdModelGrid.addArrangedSubview(cmdColBase)
        cmdModelGrid.addArrangedSubview(cmdColModel)
        cmdSt.addArrangedSubview(cmdModelGrid)
        cmdModelGrid.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true

        cmdSt.addArrangedSubview(lbl("指令模型 API Key（留空复用主模型 Key，本地服务无鉴权可留空）"))
        cmdKeyField.placeholderString = "与上方主模型一致"
        cmdKeyField.font = .systemFont(ofSize: 13)
        cmdKeyField.translatesAutoresizingMaskIntoConstraints = false
        cmdSt.addArrangedSubview(cmdKeyField)
        cmdKeyField.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true

        let micRow = NSStackView()
        micRow.orientation = .horizontal; micRow.spacing = 8; micRow.alignment = .centerY
        micRow.translatesAutoresizingMaskIntoConstraints = false
        cmdMicPermLabel.font = .systemFont(ofSize: 11)
        cmdMicPermLabel.textColor = UI.dim
        cmdMicPermLabel.translatesAutoresizingMaskIntoConstraints = false
        micRow.addArrangedSubview(cmdMicPermLabel)
        let micBtn = NSButton(title: "检查麦克风权限…", target: self, action: #selector(checkMicPermission))
        micBtn.bezelStyle = .rounded; micBtn.font = .systemFont(ofSize: 11)
        micBtn.translatesAutoresizingMaskIntoConstraints = false
        micRow.addArrangedSubview(micBtn)
        cmdSt.addArrangedSubview(micRow)
        micRow.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true
        cmdSt.addArrangedSubview(hint("语音指令通过本地 Whisper 转写，音频不出本机；首次使用需授权麦克风权限。"))

        let whisperRow = NSStackView()
        whisperRow.orientation = .horizontal; whisperRow.spacing = 8; whisperRow.alignment = .centerY
        whisperRow.translatesAutoresizingMaskIntoConstraints = false
        cmdWhisperStatusLabel.font = .systemFont(ofSize: 11)
        cmdWhisperStatusLabel.textColor = UI.dim
        cmdWhisperStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperRow.addArrangedSubview(cmdWhisperStatusLabel)
        let whisperBtn = NSButton(title: "重新检测", target: self, action: #selector(recheckWhisperStatus))
        whisperBtn.bezelStyle = .rounded; whisperBtn.font = .systemFont(ofSize: 11)
        whisperBtn.translatesAutoresizingMaskIntoConstraints = false
        whisperRow.addArrangedSubview(whisperBtn)
        cmdSt.addArrangedSubview(whisperRow)
        whisperRow.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true
        cmdWhisperStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        whisperBtn.setContentHuggingPriority(.required, for: .horizontal)

        let modelPickRow = NSStackView()
        modelPickRow.orientation = .horizontal; modelPickRow.spacing = 8; modelPickRow.alignment = .centerY
        modelPickRow.translatesAutoresizingMaskIntoConstraints = false
        let modelPickLbl = lbl("本地语音模型")
        modelPickLbl.font = .systemFont(ofSize: 11)
        cmdVoiceModelPop.font = .systemFont(ofSize: 11)
        cmdVoiceModelPop.target = self
        cmdVoiceModelPop.action = #selector(voiceModelChanged)
        cmdVoiceModelPop.translatesAutoresizingMaskIntoConstraints = false
        modelPickRow.addArrangedSubview(modelPickLbl)
        modelPickRow.addArrangedSubview(cmdVoiceModelPop)
        modelPickRow.addArrangedSubview(NSView())
        cmdSt.addArrangedSubview(modelPickRow)
        modelPickRow.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true
        cmdVoiceModelPop.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        let hotKeyRow = NSStackView()
        hotKeyRow.orientation = .horizontal; hotKeyRow.spacing = 8; hotKeyRow.alignment = .centerY
        hotKeyRow.translatesAutoresizingMaskIntoConstraints = false
        let hotKeyLbl = lbl("录音快捷键")
        hotKeyLbl.font = .systemFont(ofSize: 11)
        cmdHotKeyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        cmdHotKeyLabel.textColor = UI.text
        cmdHotKeyLabel.translatesAutoresizingMaskIntoConstraints = false
        cmdHotKeyRecordBtn.title = "自定义…"
        cmdHotKeyRecordBtn.bezelStyle = .rounded; cmdHotKeyRecordBtn.font = .systemFont(ofSize: 11)
        cmdHotKeyRecordBtn.target = self; cmdHotKeyRecordBtn.action = #selector(toggleHotKeyRecording)
        cmdHotKeyRecordBtn.translatesAutoresizingMaskIntoConstraints = false
        let hotKeyResetBtn = NSButton(title: "恢复默认", target: self, action: #selector(resetHotKey))
        hotKeyResetBtn.bezelStyle = .rounded; hotKeyResetBtn.font = .systemFont(ofSize: 11)
        hotKeyResetBtn.translatesAutoresizingMaskIntoConstraints = false
        hotKeyRow.addArrangedSubview(hotKeyLbl)
        hotKeyRow.addArrangedSubview(cmdHotKeyLabel)
        hotKeyRow.addArrangedSubview(cmdHotKeyRecordBtn)
        hotKeyRow.addArrangedSubview(hotKeyResetBtn)
        hotKeyRow.addArrangedSubview(NSView())
        cmdSt.addArrangedSubview(hotKeyRow)
        hotKeyRow.widthAnchor.constraint(equalTo: cmdSt.widthAnchor).isActive = true
        cmdSt.addArrangedSubview(hint("支持单键（如 F6、右 Option）或最多双键组合（如 Option+Space、Cmd+Shift+V）；按一下开始录音，再按一下停止并转写。"))
        refreshWhisperStatusUI()
        refreshHotKeyUI()

        // ── vLLM 模型（图片与文件理解）──
        let (_, vSt) = card("vLLM 模型", tab: 0, tag: "图片与文件内容理解")
        vllmEnableCheck.title = "启用图片与文件内容理解"
        vllmEnableCheck.target = self
        vllmEnableCheck.action = #selector(vllmEnableToggled)
        vllmEnableCheck.translatesAutoresizingMaskIntoConstraints = false
        vSt.addArrangedSubview(vllmEnableCheck)
        vSt.addArrangedSubview(hint("开启后，后台先分析图片/文件（单个不超过 10MB）并缓存结果，再交给 LLM 处理；分析中最多等待 30 秒，超时或超限自动降级为 [图片] / [文件：《名》] 占位。"))

        vllmSubStack.orientation = .vertical
        vllmSubStack.alignment = .leading
        vllmSubStack.spacing = 10
        vllmSubStack.edgeInsets = NSEdgeInsets(top: 4, left: 22, bottom: 0, right: 0)
        vllmSubStack.translatesAutoresizingMaskIntoConstraints = false

        vllmSameCheck.title = "与 LLM 保持一致"
        vllmSameCheck.target = self
        vllmSameCheck.action = #selector(vllmSameToggled)
        vllmSameCheck.translatesAutoresizingMaskIntoConstraints = false
        vllmSubStack.addArrangedSubview(vllmSameCheck)

        vllmCustomStack.orientation = .vertical
        vllmCustomStack.alignment = .leading
        vllmCustomStack.spacing = 8
        vllmCustomStack.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        vllmCustomStack.translatesAutoresizingMaskIntoConstraints = false

        let vGrid = NSStackView()
        vGrid.orientation = .horizontal
        vGrid.spacing = 12
        vGrid.distribution = .fillEqually
        vGrid.translatesAutoresizingMaskIntoConstraints = false
        let vColProv = NSStackView()
        vColProv.orientation = .vertical; vColProv.spacing = 6; vColProv.alignment = .leading
        vColProv.translatesAutoresizingMaskIntoConstraints = false
        vColProv.addArrangedSubview(lbl("渠道"))
        vllmProviderPop.addItems(withTitles: ["Kimi（月之暗面）", "GLM（智谱）", "本地 oMLX", "自定义（OpenAI 兼容）"])
        vllmProviderPop.item(at:0)?.representedObject = "kimi"
        vllmProviderPop.item(at:1)?.representedObject = "glm"
        vllmProviderPop.item(at:2)?.representedObject = "omlx"
        vllmProviderPop.item(at:3)?.representedObject = "custom"
        vllmProviderPop.target = self
        vllmProviderPop.action = #selector(vllmProviderChanged)
        vllmProviderPop.translatesAutoresizingMaskIntoConstraints = false
        vColProv.addArrangedSubview(vllmProviderPop)
        vllmProviderPop.widthAnchor.constraint(equalTo: vColProv.widthAnchor).isActive = true
        let vColModel = NSStackView()
        vColModel.orientation = .vertical; vColModel.spacing = 6; vColModel.alignment = .leading
        vColModel.translatesAutoresizingMaskIntoConstraints = false
        vColModel.addArrangedSubview(lbl("多模态模型名"))
        vllmModelField.placeholderString = "moonshot-v1-8k-vision-preview / glm-4v-flash"
        vllmModelField.font = .systemFont(ofSize: 13)
        vllmModelField.translatesAutoresizingMaskIntoConstraints = false
        vColModel.addArrangedSubview(vllmModelField)
        vllmModelField.widthAnchor.constraint(equalTo: vColModel.widthAnchor).isActive = true
        vGrid.addArrangedSubview(vColProv)
        vGrid.addArrangedSubview(vColModel)
        vllmCustomStack.addArrangedSubview(vGrid)
        vGrid.widthAnchor.constraint(equalTo: vllmCustomStack.widthAnchor).isActive = true

        vllmCustomStack.addArrangedSubview(lbl("接口地址（OpenAI 兼容 /chat/completions）"))
        vllmBaseField.placeholderString = "https://api.moonshot.cn/v1"
        vllmBaseField.font = .systemFont(ofSize: 13)
        vllmBaseField.translatesAutoresizingMaskIntoConstraints = false
        vllmCustomStack.addArrangedSubview(vllmBaseField)
        vllmBaseField.widthAnchor.constraint(equalTo: vllmCustomStack.widthAnchor).isActive = true

        vllmCustomStack.addArrangedSubview(lbl("API Key"))
        vllmKeyField.placeholderString = "已保存（留空则不修改）"
        vllmKeyField.font = .systemFont(ofSize: 13)
        vllmKeyField.translatesAutoresizingMaskIntoConstraints = false
        vllmCustomStack.addArrangedSubview(vllmKeyField)
        vllmKeyField.widthAnchor.constraint(equalTo: vllmCustomStack.widthAnchor).isActive = true

        vllmSubStack.addArrangedSubview(vllmCustomStack)
        vllmCustomStack.widthAnchor.constraint(equalTo: vllmSubStack.widthAnchor, constant: -22).isActive = true

        let promptGroup = NSStackView()
        promptGroup.orientation = .vertical
        promptGroup.alignment = .leading
        promptGroup.spacing = 6
        promptGroup.edgeInsets = NSEdgeInsets(top: 4, left: 22, bottom: 0, right: 0)
        promptGroup.translatesAutoresizingMaskIntoConstraints = false
        promptGroup.addArrangedSubview(lbl("分析提示词（可选，留空使用默认提示词）"))
        let (vPromptSV, vPromptTV) = textArea(68)
        vllmPromptView = vPromptTV
        promptGroup.addArrangedSubview(vPromptSV)
        vPromptSV.widthAnchor.constraint(equalTo: promptGroup.widthAnchor).isActive = true
        promptGroup.addArrangedSubview(hint("用于让 vLLM 分析图片与文件内容。默认：图片提取画面/截图文字，文件总结关键结论、数字、时间与待办（200字内）。"))
        vllmSubStack.addArrangedSubview(promptGroup)
        promptGroup.widthAnchor.constraint(equalTo: vllmSubStack.widthAnchor).isActive = true

        vSt.addArrangedSubview(vllmSubStack)
        vllmSubStack.widthAnchor.constraint(equalTo: vSt.widthAnchor).isActive = true
        vSt.addArrangedSubview(hint("提示：若勾选「与 LLM 保持一致」，请确保 LLM 模型本身支持视觉输入（如 Qwen-VL / GPT-4o），纯文本模型无法识别图片。"))

        // ── 建议回复（自动开关 + 适用范围 + 发送模式 + 人设知识库）──
        let (_, rSt) = card("建议回复", tab: 0, tag: "自动生成 · 发送方式 · 人设知识库 · 打断与过滤")
        suggestAutoCheck.title = "收到新消息时自动生成回复建议"
        suggestAutoCheck.target = self
        suggestAutoCheck.action = #selector(switchToggled)
        suggestAutoCheck.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(suggestAutoCheck)

        addDivider(to: rSt)
        rSt.addArrangedSubview(lbl("新消息打断与词表过滤（仅对当前 AI数字员工的建议回复生效）", 12, UI.text, .medium))
        stopOnNewMsgCheck.target = self
        stopOnNewMsgCheck.action = #selector(switchToggled)
        stopOnNewMsgCheck.font = .systemFont(ofSize: 12)
        stopOnNewMsgCheck.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(stopOnNewMsgCheck)
        rSt.addArrangedSubview(hint("用户输入命中停止词时不调用模型；AI 输出命中停止词或敏感词时剔除该条候选，全部命中则不推送、不发送。"))
        stopwordsField.placeholderString = "用户/AI 停止词，多个用逗号分隔（例如：别回, 转人工）"
        stopwordsField.font = .systemFont(ofSize: 12)
        stopwordsField.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(stopwordsField)
        stopwordsField.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        sensitiveWordsField.placeholderString = "AI 输出敏感词，多个用逗号分隔（例如：内部机密, 联系方式）"
        sensitiveWordsField.font = .systemFont(ofSize: 12)
        sensitiveWordsField.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(sensitiveWordsField)
        sensitiveWordsField.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true

        addDivider(to: rSt)
        rSt.addArrangedSubview(lbl("发送模式", 12, UI.text, .medium))
        sendModePop.addItems(withTitles: SendMode.allCases.map { $0.optionTitle })
        for (i, m) in SendMode.allCases.enumerated() {
            sendModePop.item(at: i)?.representedObject = m.rawValue
        }
        sendModePop.target = self
        sendModePop.action = #selector(sendModeChanged)
        sendModePop.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(sendModePop)
        sendModePop.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true

        sendModeHint.font = .systemFont(ofSize: 11)
        sendModeHint.textColor = UI.dim
        sendModeHint.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(sendModeHint)
        sendModeHint.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true

        let permRow = NSStackView()
        permRow.orientation = .horizontal; permRow.spacing = 8; permRow.alignment = .centerY
        permRow.translatesAutoresizingMaskIntoConstraints = false
        sendPermLabel.font = .systemFont(ofSize: 11)
        sendPermLabel.textColor = UI.dim
        sendPermLabel.translatesAutoresizingMaskIntoConstraints = false
        permRow.addArrangedSubview(sendPermLabel)
        let permBtn = NSButton(title: "检查发送权限…", target: self, action: #selector(checkSendPermissions))
        permBtn.bezelStyle = .rounded; permBtn.font = .systemFont(ofSize: 11)
        permBtn.translatesAutoresizingMaskIntoConstraints = false
        permRow.addArrangedSubview(permBtn)
        rSt.addArrangedSubview(permRow)
        permRow.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        rSt.addArrangedSubview(hint("自动操作通过「激活微信 → 搜索定位 → 截图核对标题 → 填入输入框」完成，全程本地处理；若输入框已有草稿或标题不匹配会自动中止，绝不盲点发送。"))

        addDivider(to: rSt)
        rSt.addArrangedSubview(lbl("人设提示词（你是谁、说话风格、底线）"))
        let (sysSV, sysTV) = textArea(88)
        sysView = sysTV
        rSt.addArrangedSubview(sysSV)
        sysSV.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        rSt.addArrangedSubview(lbl("引用知识库（可多选；建议回复 / 日程 / 待办 / 总结时检索相关片段注入当前提问）"))
        let kbPickRow = NSStackView()
        kbPickRow.orientation = .horizontal; kbPickRow.spacing = 8; kbPickRow.alignment = .centerY
        kbPickRow.translatesAutoresizingMaskIntoConstraints = false
        let manageKbBtn = NSButton(title: "管理知识库 ›", target: self, action: #selector(openKnowledgeTabTapped))
        manageKbBtn.bezelStyle = .rounded
        manageKbBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        manageKbBtn.contentTintColor = UI.blue
        manageKbBtn.translatesAutoresizingMaskIntoConstraints = false
        kbPickRow.addArrangedSubview(manageKbBtn)
        let kbBotHint = lbl("保存设置后生效", 11, UI.dim)
        botKbManageHintLabel = kbBotHint
        kbPickRow.addArrangedSubview(kbBotHint)
        kbPickRow.addArrangedSubview(spacer())
        rSt.addArrangedSubview(kbPickRow)
        kbPickRow.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        let kbChecks = NSStackView()
        kbChecks.orientation = .vertical; kbChecks.alignment = .leading; kbChecks.spacing = 4
        kbChecks.translatesAutoresizingMaskIntoConstraints = false
        rSt.addArrangedSubview(kbChecks)
        kbChecks.widthAnchor.constraint(equalTo: rSt.widthAnchor).isActive = true
        botKbChecksStack = kbChecks
        rebuildBotKbCheckboxes()

        // ── 日历提醒（自动识别开关 + 适用范围 + 日历名称）──
        let (_, cSt) = card("日历提醒", tab: 0, tag: "自动识别 · 确认后写入 macOS 日历")
        reminderAutoCheck.title = "收到新消息时自动识别时间提醒（仅解析并提示确认，不自动写入日历）"
        reminderAutoCheck.target = self
        reminderAutoCheck.action = #selector(switchToggled)
        reminderAutoCheck.translatesAutoresizingMaskIntoConstraints = false
        cSt.addArrangedSubview(reminderAutoCheck)
        addDivider(to: cSt)
        cSt.addArrangedSubview(lbl("写入的日历名称（不存在会自动创建）"))
        calField.placeholderString = "微信提醒"
        calField.font = .systemFont(ofSize: 13)
        calField.translatesAutoresizingMaskIntoConstraints = false
        cSt.addArrangedSubview(calField)
        calField.widthAnchor.constraint(equalTo: cSt.widthAnchor).isActive = true
        cSt.addArrangedSubview(hint("也可在聊天助手消息旁点 ••• → 日程手动提取，确认后写入 Apple 日历。首次使用系统会弹自动化授权，请允许。"))

        // ── 待办与重要总结（自动开关 + 更新间隔 + 适用范围）──
        let (_, tSt) = card("待办与重要总结", tab: 0, tag: "按新消息积累自动更新")
        todoAutoCheck.title = "自动提取待办事项"
        todoAutoCheck.target = self
        todoAutoCheck.action = #selector(switchToggled)
        todoAutoCheck.translatesAutoresizingMaskIntoConstraints = false
        tSt.addArrangedSubview(todoAutoCheck)
        summaryAutoCheck.title = "自动总结重要消息"
        summaryAutoCheck.target = self
        summaryAutoCheck.action = #selector(switchToggled)
        summaryAutoCheck.translatesAutoresizingMaskIntoConstraints = false
        tSt.addArrangedSubview(summaryAutoCheck)
        let intervalRow = NSStackView()
        intervalRow.orientation = .horizontal
        intervalRow.alignment = .centerY
        intervalRow.spacing = 8
        intervalRow.translatesAutoresizingMaskIntoConstraints = false
        intervalRow.addArrangedSubview(lbl("每积累", 11))
        intervalField.placeholderString = "20"
        intervalField.font = .systemFont(ofSize: 12)
        intervalField.alignment = .center
        intervalField.translatesAutoresizingMaskIntoConstraints = false
        intervalField.widthAnchor.constraint(equalToConstant: 56).isActive = true
        intervalField.heightAnchor.constraint(equalToConstant: 24).isActive = true
        intervalRow.addArrangedSubview(intervalField)
        intervalRow.addArrangedSubview(lbl("条新消息更新一次（5~200，默认 20）", 11))
        tSt.addArrangedSubview(intervalRow)

        // ── 会话容量（原「悬浮窗」卡：max_groups 改驱动助手侧栏会话列表）──
        let (_, mbSt) = card("菜单栏", tab: 2, tag: "macOS 状态栏图标")
        menuBarCheck.font = .systemFont(ofSize: 13)
        menuBarCheck.target = self
        menuBarCheck.action = #selector(switchToggled)
        menuBarCheck.translatesAutoresizingMaskIntoConstraints = false
        mbSt.addArrangedSubview(menuBarCheck)
        menuBarCheck.widthAnchor.constraint(equalTo: mbSt.widthAnchor).isActive = true
        mbSt.addArrangedSubview(hint("关闭后菜单栏不再显示 OhMyWx 图标（Dock 与工作台不受影响）；随时可在这里重新打开。"))

        let (_, gSt) = card("会话容量", tab: 2, tag: "按会话分组，最新的在最上面")
        gSt.addArrangedSubview(lbl("最多显示的会话数（超出后最旧的会话组自动移除）"))
        groupsField.placeholderString = "5"
        groupsField.font = .systemFont(ofSize: 13)
        groupsField.translatesAutoresizingMaskIntoConstraints = false
        gSt.addArrangedSubview(groupsField)
        groupsField.widthAnchor.constraint(equalTo: gSt.widthAnchor).isActive = true

        // ── 微信密钥 ──
        keyBadge.font = .systemFont(ofSize: 11)
        keyBadge.textColor = UI.dim
        keyBadge.translatesAutoresizingMaskIntoConstraints = false
        let (_, kSt) = card("微信密钥", tab: 2, tagView: keyBadge)
        keyLines.font = .systemFont(ofSize: 11)
        keyLines.textColor = UI.dim
        keyLines.translatesAutoresizingMaskIntoConstraints = false
        kSt.addArrangedSubview(keyLines)
        keyLines.widthAnchor.constraint(equalTo: kSt.widthAnchor).isActive = true
        let btnRow = NSStackView()
        btnRow.orientation = .horizontal; btnRow.spacing = 10
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        let recheckBtn = NSButton(title: "重新检查", target: self, action: #selector(recheckTapped))
        recheckBtn.bezelStyle = .rounded
        recheckBtn.translatesAutoresizingMaskIntoConstraints = false
        let restartCliBtn = NSButton(title: "启动 wx-cli 服务", target: self, action: #selector(restartCLITapped))
        restartCliBtn.bezelStyle = .rounded
        restartCliBtn.translatesAutoresizingMaskIntoConstraints = false
        restartCliBtn.contentTintColor = UI.blue
        let recapBtn = NSButton(title: "重新抓取密钥…", target: self, action: #selector(recapTapped))
        recapBtn.bezelStyle = .rounded
        recapBtn.translatesAutoresizingMaskIntoConstraints = false
        btnRow.addArrangedSubview(recheckBtn)
        btnRow.addArrangedSubview(restartCliBtn)
        btnRow.addArrangedSubview(recapBtn)
        kSt.addArrangedSubview(btnRow)

        let fdaHint = hint("读取微信数据库的是后台服务 wx-cli（不是 OhMyWx 本体），需授予完全磁盘访问权限。点下方按钮会自动在 Finder 中选中 wx-cli 并打开系统授权页，直接把 wx-cli 拖进列表并打开开关即可：")
        kSt.addArrangedSubview(fdaHint)
        fdaHint.widthAnchor.constraint(equalTo: kSt.widthAnchor).isActive = true
        let appPathRow = NSStackView()
        appPathRow.orientation = .horizontal; appPathRow.spacing = 8; appPathRow.alignment = .centerY
        appPathRow.translatesAutoresizingMaskIntoConstraints = false
        let appPathLabel = NSTextField(wrappingLabelWithString: CLI_BIN.path)
        appPathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        appPathLabel.textColor = UI.text
        appPathLabel.isSelectable = true
        appPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        appPathLabel.translatesAutoresizingMaskIntoConstraints = false
        appPathRow.addArrangedSubview(appPathLabel)
        let revealAppBtn = NSButton(title: "选中 wx-cli 并打开授权页", target: self, action: #selector(revealCLIAndOpenFDATapped))
        revealAppBtn.bezelStyle = .rounded; revealAppBtn.font = .systemFont(ofSize: 11)
        revealAppBtn.translatesAutoresizingMaskIntoConstraints = false
        revealAppBtn.setContentHuggingPriority(.required, for: .horizontal)
        appPathRow.addArrangedSubview(revealAppBtn)
        kSt.addArrangedSubview(appPathRow)
        appPathRow.widthAnchor.constraint(equalTo: kSt.widthAnchor).isActive = true
        // 重抓日志区（默认隐藏；show/hide 由 Auto Layout 自动收放高度）
        capWrap.orientation = .vertical; capWrap.spacing = 8; capWrap.alignment = .leading
        capWrap.translatesAutoresizingMaskIntoConstraints = false
        capWrap.isHidden = true
        let logSV = NSScrollView()
        logSV.borderType = .bezelBorder
        logSV.hasVerticalScroller = true
        logSV.autohidesScrollers = true
        logSV.drawsBackground = true
        logSV.backgroundColor = NSColor(calibratedRed: 0x1c/255, green: 0x1c/255, blue: 0x1e/255, alpha: 1)
        logSV.translatesAutoresizingMaskIntoConstraints = false
        logSV.heightAnchor.constraint(equalToConstant: 180).isActive = true
        capLogView = NSTextView()
        capLogView.minSize = NSSize(width: 0, height: 180)
        capLogView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        capLogView.isVerticallyResizable = true
        capLogView.isHorizontallyResizable = false
        capLogView.autoresizingMask = [.width]
        capLogView.textContainer?.widthTracksTextView = true
        capLogView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        capLogView.textColor = NSColor(calibratedRed: 0xd1/255, green: 0xd1/255, blue: 0xd6/255, alpha: 1)
        capLogView.backgroundColor = logSV.backgroundColor
        capLogView.isEditable = false
        logSV.documentView = capLogView
        capWrap.addArrangedSubview(logSV)
        logSV.widthAnchor.constraint(equalTo: capWrap.widthAnchor).isActive = true
        capHint.font = .systemFont(ofSize: 11)
        capHint.textColor = UI.dim
        capHint.translatesAutoresizingMaskIntoConstraints = false
        capWrap.addArrangedSubview(capHint)
        capHint.widthAnchor.constraint(equalTo: capWrap.widthAnchor).isActive = true
        kSt.addArrangedSubview(capWrap)
        capWrap.widthAnchor.constraint(equalTo: kSt.widthAnchor).isActive = true
        kSt.addArrangedSubview(hint("巡检只比对盐值，不上传任何数据；重抓是本地 LLDB 钩子，全程本机完成。"))

        // ── 日志文件 ──
        let (_, lSt) = card("日志文件", tab: 2, tag: "全部本地生成 · /tmp 重启后自动清理")
        let logDirRow = NSStackView()
        logDirRow.orientation = .horizontal; logDirRow.spacing = 8; logDirRow.alignment = .centerY
        logDirRow.translatesAutoresizingMaskIntoConstraints = false
        logDirRow.addArrangedSubview(lbl("日志目录：", 11))
        let logDirLabel = NSTextField(labelWithString: "/tmp")
        logDirLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logDirLabel.textColor = UI.text
        logDirLabel.isSelectable = true
        logDirLabel.translatesAutoresizingMaskIntoConstraints = false
        logDirRow.addArrangedSubview(logDirLabel)
        logDirRow.addArrangedSubview(spacer())
        let openDirBtn = NSButton(title: "在 Finder 中打开目录", target: self, action: #selector(openLogDirTapped))
        openDirBtn.bezelStyle = .rounded; openDirBtn.font = .systemFont(ofSize: 11)
        openDirBtn.translatesAutoresizingMaskIntoConstraints = false
        logDirRow.addArrangedSubview(openDirBtn)
        lSt.addArrangedSubview(logDirRow)
        logDirRow.widthAnchor.constraint(equalTo: lSt.widthAnchor).isActive = true

        let logFiles: [(name: String, desc: String)] = [
            ("ohmywx-debug.log", "工作台运行 / 实时消息 / 发送定位与风控"),
            ("ohmywx-recapture.log", "密钥重抓（LLDB 钩子）输出"),
            ("wx-cli-server.log", "本地数据服务（:9200）运行日志"),
        ]
        for item in logFiles {
            let path = "/tmp/" + item.name
            let row = NSStackView()
            row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            let nameLbl = NSTextField(labelWithString: item.name)
            nameLbl.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            nameLbl.textColor = UI.text
            nameLbl.isSelectable = true
            nameLbl.translatesAutoresizingMaskIntoConstraints = false
            nameLbl.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(nameLbl)
            let descLbl = lbl("\(item.desc) · \(logFileSizeText(path))", 11)
            descLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(descLbl)
            row.addArrangedSubview(spacer())
            let revealBtn = NSButton(title: "在 Finder 中显示", target: self, action: #selector(revealLogFileTapped(_:)))
            revealBtn.bezelStyle = .rounded; revealBtn.font = .systemFont(ofSize: 11)
            revealBtn.identifier = NSUserInterfaceItemIdentifier(path)
            revealBtn.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(revealBtn)
            lSt.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: lSt.widthAnchor).isActive = true
        }
        lSt.addArrangedSubview(hint("建议回复历史记录：~/.config/wx-assistant/suggestions.jsonl；重抓日志也可在上方「微信密钥 → 重新抓取密钥」中实时查看。"))

        buildApiDocsTab()

        // ── 悬浮保存条（固定右下角，不随表单滚动）──
        settingsSaveRow.orientation = .horizontal; settingsSaveRow.spacing = 10
        settingsSaveRow.translatesAutoresizingMaskIntoConstraints = false
        floatingSaveBar.wantsLayer = true
        floatingSaveBar.layer?.cornerRadius = 14
        floatingSaveBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.96).cgColor
        floatingSaveBar.layer?.borderWidth = 1
        floatingSaveBar.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        floatingSaveBar.layer?.shadowColor = NSColor.black.cgColor
        floatingSaveBar.layer?.shadowOpacity = 0.14
        floatingSaveBar.layer?.shadowRadius = 10
        floatingSaveBar.layer?.shadowOffset = NSSize(width: 0, height: -3)
        floatingSaveBar.translatesAutoresizingMaskIntoConstraints = false
        floatingSaveBar.isHidden = true
        let saveBtn = NSButton(title: "保存设置", target: self, action: #selector(saveTapped))
        saveBtn.bezelStyle = .rounded
        saveBtn.font = .systemFont(ofSize: 12, weight: .medium)
        saveBtn.keyEquivalent = "\r"
        saveBtn.translatesAutoresizingMaskIntoConstraints = false
        floatingSaveBar.addSubview(saveBtn)
        settingsView.addSubview(floatingSaveBar)
        NSLayoutConstraint.activate([
            saveBtn.topAnchor.constraint(equalTo: floatingSaveBar.topAnchor, constant: 6),
            saveBtn.bottomAnchor.constraint(equalTo: floatingSaveBar.bottomAnchor, constant: -6),
            saveBtn.leadingAnchor.constraint(equalTo: floatingSaveBar.leadingAnchor, constant: 12),
            saveBtn.trailingAnchor.constraint(equalTo: floatingSaveBar.trailingAnchor, constant: -12),
            floatingSaveBar.trailingAnchor.constraint(equalTo: settingsView.trailingAnchor, constant: -28),
            floatingSaveBar.bottomAnchor.constraint(equalTo: settingsView.bottomAnchor, constant: -24),
        ])
        renderSettingsTab(0)
    }

    private static let settingsTabHints: [String] = [
        "按优先级管理多个 AI数字员工 · 各自独立的模型/Prompt/知识库 · 建议回复 / 日历提醒 / 待办与总结 · 新消息打断与词表过滤",
        "本机 SQLite 全文检索知识库（FTS5 中文分词）· 支持粘贴文本或导入 .txt / .md · 在 AI数字员工编辑页勾选后自动检索注入",
        "指挥助手（文字/语音指令）· 会话容量 · 微信密钥 · 本地日志文件",
        "本地回环 HTTP 接口 · 服务状态实时检测 · 接入方式 · 完整端点与参数 · 一键复制测试命令与 AI Skills 文档",
    ]

    // ── API 接入说明 Tab ──
    private func buildApiDocsTab() {
        // 服务状态与快速验证：进入本 Tab 时 refreshApiServiceStatus() 异步点亮状态灯
        let (_, stSt) = card("服务状态与快速验证", tab: 3, tag: "127.0.0.1")
        apiStatusLabels = []
        let svcRows: [(String, String, String)] = [
            ("wx-cli 数据服务", "9200", "只读：会话 / 联系人 / 消息 / 搜索 / SSE 事件流"),
            ("wx-assistant 智能编排", "9300", "写入：Agent 对话 / 发消息 / 日历 / 待办与提醒"),
        ]
        for (name, port, desc) in svcRows {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            let status = NSTextField(labelWithString: "● 检测中…")
            status.font = .systemFont(ofSize: 12, weight: .medium)
            status.textColor = UI.dim
            status.setContentHuggingPriority(.required, for: .horizontal)
            status.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(status)
            apiStatusLabels.append(status)
            let nameLbl = lbl(name, 12, UI.text, .medium)
            nameLbl.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(nameLbl)
            let portLbl = lbl("· \(port)", 12, UI.blueStrong, .medium)
            portLbl.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(portLbl)
            let descLbl = lbl(desc, 11, UI.dim)
            descLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(descLbl)
            stSt.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stSt.widthAnchor).isActive = true
        }
        stSt.addArrangedSubview(hint("状态灯在进入本页时自动检测；未运行时先到「通用」Tab 启动 wx-cli 服务，9300 随本 App 自动拉起。", size: 11))
        let verifyRow = NSStackView()
        verifyRow.orientation = .horizontal
        verifyRow.spacing = 10
        verifyRow.translatesAutoresizingMaskIntoConstraints = false
        let copyVerifyBtn = NSButton(title: "复制连通性测试命令", target: self, action: #selector(copyApiVerifyTapped))
        copyVerifyBtn.bezelStyle = .rounded
        copyVerifyBtn.font = .systemFont(ofSize: 12)
        copyVerifyBtn.translatesAutoresizingMaskIntoConstraints = false
        verifyRow.addArrangedSubview(copyVerifyBtn)
        verifyRow.addArrangedSubview(hint("粘贴到终端即可验证两个服务是否就绪", size: 11))
        stSt.addArrangedSubview(verifyRow)

        let (_, sSt) = card("接入方式（仅本机回环，数据不出本机）", tab: 3, tag: "127.0.0.1")
        sSt.addArrangedSubview(hint("• 9200 · wx-cli 只读数据服务（独立常驻）：查询会话、好友/群、聊天记录、全局搜索与 SSE 新消息事件。\n"
            + "• 9300 · wx-assistant 智能编排与写入（随 App 启动）：统一 Agent 对话、重名消歧、微信发消息、写入苹果日历、抽取待办/提醒。\n"
            + "• 9301 · 原生自动化回环（内部专用）：供 9300 回调 Swift 执行微信 UI 自动化，带随机 Token，外部请勿直接调用。"))
        // wx-cli 与本 App 版本对不上时冒出来：服务还在跑旧进程，接口按旧代码走
        let verLabel = hint("", size: 12)
        verLabel.textColor = UI.warn
        verLabel.isHidden = true
        cliVersionLabel = verLabel
        sSt.addArrangedSubview(verLabel)
        let btnRow = NSStackView()
        btnRow.orientation = .horizontal; btnRow.spacing = 10
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        let copyBtn = NSButton(title: "复制给 AI 的 Skills 文档", target: self, action: #selector(copyApiSkillTapped))
        copyBtn.bezelStyle = .rounded
        copyBtn.font = .systemFont(ofSize: 12)
        copyBtn.translatesAutoresizingMaskIntoConstraints = false
        let openBtn = NSButton(title: "打开完整 Markdown 文档", target: self, action: #selector(openApiDocTapped))
        openBtn.bezelStyle = .rounded; openBtn.font = .systemFont(ofSize: 12)
        openBtn.translatesAutoresizingMaskIntoConstraints = false
        btnRow.addArrangedSubview(copyBtn)
        btnRow.addArrangedSubview(openBtn)
        sSt.addArrangedSubview(btnRow)
        sSt.addArrangedSubview(hint("Skills 文档可直接粘贴给 Claude / Cursor 等 AI 助手，包含触发说明、接口清单、参数表与 curl 示例。"))

        let (_, aSt) = card("核心接口与参数说明", tab: 3, tag: "GET / POST · JSON")
        aSt.addArrangedSubview(hint(
            "【9300 统一 Agent 对话】自动处理意图、上下文指代、重名消歧与模型总结\n"
            + "POST http://127.0.0.1:9300/api/v1/command/chat\n"
            + "  参数：text(必填, 自然语言)、session_id(多轮会话ID, 保留2小时)、source(text|voice|background)\n"
            + "  返回：status(chat/clarify/execute/confirm/error)、reply、results[]、session_id\n"
            + "  status=confirm 时 results[] 含 pending_confirm 写操作（发消息/建日程/建待办），\n"
            + "  用户同意后调 POST /api/v1/command/confirm 确认执行；\n"
            + "  返回 need_disambiguation 时 data.candidates 为重名候选，用 talker 重试。\n\n"
            + "【9200 只读数据接口】返回 {ok, items[], paging{has_more}}\n"
            + "GET /api/v1/health                                健康检查（含 cli_version）\n"
            + "GET /api/v1/sessions?limit=20&order=desc          最近会话（username/summary/sort_timestamp/direction）\n"
            + "GET /api/v1/contacts?search=张三&limit=10          查好友/群（@chatroom 结尾为群，gh_ 开头为公众号）\n"
            + "GET /api/v1/messages?contact=wxid_xxx&limit=15    指定会话消息（支持 since/until Unix秒、order）\n"
            + "GET /api/v1/search?q=关键词&limit=20               全局消息搜索\n"
            + "GET /api/v1/timeline?contact=xxx&since=&until=    跨会话时间线\n"
            + "GET /api/v1/media?talker=&server_id=&type=        解析图片/文件等本地媒体路径\n"
            + "GET /api/v1/events                                SSE 实时新消息事件流\n\n"
            + "【9300 精细控制与写入接口】\n"
            + "GET  /api/v1/command/contacts?q=&type=friend|group|all&label=   按备注/昵称/标签查人\n"
            + "POST /api/v1/command/send        {request_id, talker, target_name, text, is_group, mode:draft|auto}\n"
            + "POST /api/calendar               {title, datetime:\"YYYY-MM-DD HH:mm\", notes, calendar}  写入苹果日历\n"
            + "POST /api/v1/command/messages    {talker 或 target_name, keyword, date_start, date_end, limit}\n"
            + "POST /api/v1/command/remind      {text}  抽取日程提醒（不直接写日历）\n"
            + "POST /api/v1/command/todo        {text, now}  抽取待办事项\n"
            + "GET  /api/v1/command/materials   素材库索引（Agent 按素材名/ID 引用，禁止传本地路径）\n"
            + "GET  /api/suggest?contact=&server_id=   生成候选回复建议\n"
            + "GET  /api/knowledge-bases · /api/knowledge-documents?kb_id=   查询知识库及库内文档\n"
            + "POST /api/knowledge-bases · /api/knowledge-documents   action=create|update|delete\n"
            + "POST /api/knowledge-search-test  {kb_ids, query}  测试 BM25 检索"
        ))

        let (_, nSt) = card("安全与使用约束", tab: 3, tag: "本机专用")
        nSt.addArrangedSubview(hint("1. 所有接口仅监听 127.0.0.1，请勿将聊天数据转发至外部服务器或第三方 API。\n"
            + "2. 发消息与创建日程默认需用户确认；draft 模式仅填入微信输入框，等待鼠标空闲，不会自动误发。\n"
            + "3. send 返回 waiting=草稿待确认；failed=发送前失败可重试；uncertain=点击后未核对到落库，禁止自动重发。\n"
            + "4. 会话列表的 total 为活跃会话数（每会话仅最后一条摘要），并非消息总条数。\n"
            + "5. 服务未启动时：9200 可在「通用 → 微信密钥」手动启动；9300 随本 App 自动拉起（日志 /tmp/ohmywx-asst.log）。"))
        pinFormLabelWidths(in: settingsView)
    }

    /// 进入 API 接入 Tab 时检测 9200/9300 状态灯
    @MainActor private func refreshApiServiceStatus() {
        let targets: [(Int, String)] = [
            (0, CLI_BASE + "/api/v1/health"),
            (1, ASST_BASE + "/api/config"),
        ]
        for (i, url) in targets {
            Task {
                let ok = await healthOK(url)
                guard apiStatusLabels.indices.contains(i) else { return }
                let l = apiStatusLabels[i]
                l.stringValue = ok ? "● 运行中" : "● 未运行"
                l.textColor = ok ? UI.green : UI.red
            }
        }
    }

    @MainActor @objc private func copyApiVerifyTapped() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            "curl -s http://127.0.0.1:9200/api/v1/health\n"
            + "curl -s 'http://127.0.0.1:9200/api/v1/sessions?limit=3&order=desc'\n"
            + "curl -s -X POST http://127.0.0.1:9300/api/v1/command/chat -H 'Content-Type: application/json' "
            + "-d '{\"text\":\"现在几点提醒我喝水\",\"source\":\"text\"}'",
            forType: .string)
        toast("已复制连通性测试命令，可粘贴到终端执行")
    }

    /// 表单内垂直 StackView 的说明标签统一钉到容器可用宽度（扣除 edgeInsets），避免长文本按单行 intrinsic 宽度撑大隐藏表单、锁死主窗口最大宽度
    private func pinFormLabelWidths(in view: NSView) {
        if let stack = view as? NSStackView, stack.orientation == .vertical {
            let insetX = stack.edgeInsets.left + stack.edgeInsets.right
            for sub in stack.arrangedSubviews {
                if let field = sub as? NSTextField, field.maximumNumberOfLines == 0 {
                    let hasWidth = field.constraints.contains { $0.firstAttribute == .width && $0.isActive }
                    if !hasWidth {
                        field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -insetX).isActive = true
                    }
                }
            }
        }
        for sub in view.subviews { pinFormLabelWidths(in: sub) }
    }

    private func resolveApiSkillURL() -> URL? {
        let fm = FileManager.default
        if let res = Bundle.main.resourcePath {
            let bundled = (res as NSString).appendingPathComponent("ohmywx-api-skill.md")
            if fm.fileExists(atPath: bundled) { return URL(fileURLWithPath: bundled) }
        }
        // 开发态回退：以可执行文件位置推导仓库根（ohmywx/build/OhMyWx → 上两级）
        if let exe = Bundle.main.executableURL {
            let repoDoc = exe.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("doc/ohmywx-api-skill.md").path
            if fm.fileExists(atPath: repoDoc) { return URL(fileURLWithPath: repoDoc) }
        }
        return nil
    }

    @MainActor @objc private func copyApiSkillTapped() {
        var text: String?
        if let url = resolveApiSkillURL() {
            text = try? String(contentsOf: url, encoding: .utf8)
        }
        if text == nil {
            text = """
            # OhMyWx 本地 API（127.0.0.1）
            - 9200 只读：GET /api/v1/sessions、/contacts?search=、/messages?contact=&limit=、/search?q=、/events(SSE)
            - 9300 智能编排：POST /api/v1/command/chat {"text":"...","session_id":"..."} → status/reply/results
            - 9300 写入：POST /api/v1/command/send {talker,target_name,text,mode:draft|auto}；POST /api/calendar {title,datetime,notes}
            完整文档见仓库 doc/ohmywx-api-skill.md
            """
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text ?? "", forType: .string)
        toast("已复制 AI Skills 文档，可直接粘贴给 AI 助手")
    }

    @MainActor @objc private func openApiDocTapped() {
        if let url = resolveApiSkillURL() {
            NSWorkspace.shared.open(url)
        } else {
            toast("未找到 doc/ohmywx-api-skill.md")
        }
    }

    @MainActor @objc private func settingsNavTapped(_ sender: SidebarNavItem) {
        guard let i = settingsTabButtons.firstIndex(where: { $0 === sender }) else { return }
        renderSettingsTab(i)
    }

    private func pinFormWidthOnce(_ v: NSView) {
        let key = ObjectIdentifier(v)
        guard cardWidthConstraints[key] == nil else { return }
        // stack 自身已被 formMax/formIdeal 限宽到 settingsFormW（720）并居中，
        // 卡片与提示直接跟随 stack 宽度即可；再减一次 720 会把所有卡片压成 0 宽白屏
        let con = v.widthAnchor.constraint(equalTo: stack.widthAnchor)
        cardWidthConstraints[key] = con
        con.isActive = true
    }

    private func renderSettingsTab(_ index: Int) {
        currentSettingsTab = index
        for (i, b) in settingsTabButtons.enumerated() { b.navActive = (i == index) }
        if index == 0, let idx = editingBotIndex, !agents.indices.contains(idx) {
            editingBotIndex = nil
        }
        if index == 0 {
            if editingBotIndex == nil { rebuildBotListItems() }
            loadAgentRuns()
        }
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        settingsTabHint.stringValue = Self.settingsTabHints[index]
        settingsTabHint.font = .systemFont(ofSize: 12)
        settingsTabHint.textColor = UI.dim
        settingsTabHint.maximumNumberOfLines = 0
        settingsTabHint.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(settingsTabHint)
        pinFormWidthOnce(settingsTabHint)

        if index == 0 {
            let cards = settingsTabCards[0]
            if editingBotIndex == nil {
                // 列表态：Bot 摘要卡片列表 + 执行记录，不显示悬浮保存条
                floatingSaveBar.isHidden = true
                if let listCard = botListCard {
                    stack.addArrangedSubview(listCard)
                    pinFormWidthOnce(listCard)
                }
                if cards.indices.contains(1) {
                    stack.addArrangedSubview(cards[1])
                    pinFormWidthOnce(cards[1])
                }
            } else {
                // 编辑态：返回栏 + Bot 信息 + 模型与各自动化表单 + 悬浮保存条
                floatingSaveBar.isHidden = false
                let topBar = buildBotEditorTopBar()
                stack.addArrangedSubview(topBar)
                pinFormWidthOnce(topBar)
                refreshBotEditorTitle()
                // 编辑态也加载知识库，避免勾选状态显示为「已删除的知识库」
                loadKnowledgeBases()
                for c in [cards[0]] + Array(cards.dropFirst(2)) {
                    stack.addArrangedSubview(c)
                    pinFormWidthOnce(c)
                }
            }
        } else if index == 1 {
            floatingSaveBar.isHidden = true
            loadKnowledgeBases()
            if editingKbId == nil {
                if let listCard = knowledgeListCard {
                    stack.addArrangedSubview(listCard)
                    pinFormWidthOnce(listCard)
                }
            } else if let docsCard = kbDocsCard {
                stack.addArrangedSubview(docsCard)
                pinFormWidthOnce(docsCard)
            }
        } else {
            floatingSaveBar.isHidden = (index != 2)
            for c in settingsTabCards[index] {
                stack.addArrangedSubview(c)
                pinFormWidthOnce(c)
            }
            if index == 3 { refreshApiServiceStatus() }
        }
        // 切换 tab 回到顶部
        if let sv = scroll {
            sv.contentView.scroll(NSPoint(x: 0, y: 0))
            sv.reflectScrolledClipView(sv.contentView)
        }
    }

    // ── 交互 ──
    private func logFileSizeText(_ path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let bytes = attrs[.size] as? NSNumber else { return "未生成" }
        return ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .file)
    }

    @MainActor @objc private func openLogDirTapped() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/tmp"))
    }

    @MainActor @objc private func revealLogFileTapped(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            openLogDirTapped()
            toast("日志文件尚未生成：\((path as NSString).lastPathComponent)")
        }
    }

    /// 开关类控件即点即存，无需滚到底部点「保存设置」；文本输入仍由底部按钮统一提交。
    @objc private func switchToggled() {
        guard !isApplyingAgent else { return }
        saveConfig(showToast: false)
    }

    private func setControlsEnabled(_ view: NSView, _ enabled: Bool) {
        if let c = view as? NSControl { c.isEnabled = enabled }
        for sub in view.subviews { setControlsEnabled(sub, enabled) }
    }
    @objc private func providerChanged() {
        switch providerPop.selectedItem?.representedObject as? String ?? "" {
        case "deepseek":
            baseField.stringValue = "https://api.deepseek.com/v1"; modelField.stringValue = "deepseek-chat"
        case "kimi":
            baseField.stringValue = "https://api.moonshot.cn/v1"; modelField.stringValue = "moonshot-v1-8k"
        case "omlx":
            baseField.stringValue = "http://127.0.0.1:8123/v1"; modelField.stringValue = ""
        default: break   // 自定义：不预填
        }
    }

    @objc private func cmdProviderChanged() {
        let prov = cmdProviderPop.selectedItem?.representedObject as? String ?? "inherit"
        let defaults: [String: (String, String)] = [
            "deepseek": ("https://api.deepseek.com/v1", "deepseek-chat"),
            "kimi": ("https://api.moonshot.cn/v1", "moonshot-v1-8k"),
            "omlx": ("http://127.0.0.1:8123/v1", ""),
        ]
        let knownModels = defaults.values.map { $0.1 }.filter { !$0.isEmpty }
        if let (url, model) = defaults[prov] {
            cmdBaseField.stringValue = url
            if cmdModelField.stringValue.isEmpty || knownModels.contains(cmdModelField.stringValue) {
                cmdModelField.stringValue = model
            }
        }
        refreshCmdProviderUI()
        saveConfig(showToast: false)
    }

    private func refreshCmdProviderUI() {
        let prov = cmdProviderPop.selectedItem?.representedObject as? String ?? "inherit"
        let inherit = (prov == "inherit")
        cmdBaseField.isEnabled = !inherit
        cmdModelField.isEnabled = !inherit
        cmdKeyField.isEnabled = !inherit
        cmdBaseField.placeholderString = inherit ? "与上方主模型一致" : "https://api.example.com/v1"
        cmdModelField.placeholderString = inherit ? "与上方主模型一致" : "输入模型名称"
        cmdKeyField.placeholderString = inherit ? "与上方主模型一致"
            : (cmdHasSavedKey ? "已保存（留空则不修改）" : "本地服务无鉴权可留空")
    }

    @objc private func vllmEnableToggled() {
        guard !isApplyingAgent else { return }
        refreshVlmEnabled()
        saveConfig(showToast: false)
    }
    @objc private func vllmSameToggled() {
        guard !isApplyingAgent else { return }
        refreshVlmEnabled()
        saveConfig(showToast: false)
    }

    private func refreshVlmEnabled() {
        let on = vllmEnableCheck.state == .on
        setControlsEnabled(vllmSubStack, on)
        setControlsEnabled(vllmCustomStack, on && vllmSameCheck.state != .on)
    }

    @objc private func vllmProviderChanged() {
        switch vllmProviderPop.selectedItem?.representedObject as? String ?? "" {
        case "kimi":
            vllmBaseField.stringValue = "https://api.moonshot.cn/v1"; vllmModelField.stringValue = "moonshot-v1-8k-vision-preview"
        case "glm":
            vllmBaseField.stringValue = "https://open.bigmodel.cn/api/paas/v4"; vllmModelField.stringValue = "glm-4v-flash"
        case "omlx":
            vllmBaseField.stringValue = "http://127.0.0.1:8123/v1"; vllmModelField.stringValue = ""
        default: break
        }
    }

    @objc private func saveTapped() { saveConfig(showToast: true) }

    private var selectedSendMode: SendMode {
        SendMode(rawValue: sendModePop.selectedItem?.representedObject as? String ?? "manual") ?? .manual
    }

    private func refreshSendModeUI() {
        sendModeHint.stringValue = selectedSendMode.modeHint
        let p = WeChatSender.ensurePermissions(prompt: false)
        let axTxt = p.ax ? "✓ 辅助功能" : "✕ 辅助功能（未开启）"
        let scTxt = p.screen ? "✓ 屏幕录制" : "✕ 屏幕录制（未开启，无法核对标题）"
        sendPermLabel.stringValue = "权限状态：\(axTxt) · \(scTxt)"
        sendPermLabel.textColor = (p.ax && p.screen) ? UI.green : UI.warn
    }

    @objc private func sendModeChanged() {
        guard !isApplyingAgent else { return }
        refreshSendModeUI()
        if selectedSendMode != .manual { DeskNotifier.requestPermission() }
        saveConfig(showToast: false)
    }

    private func refreshMicPermissionUI() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            cmdMicPermLabel.stringValue = "权限状态：✓ 麦克风已授权"
            cmdMicPermLabel.textColor = UI.green
        case .notDetermined:
            cmdMicPermLabel.stringValue = "权限状态：○ 麦克风未申请（点击右侧按钮申请）"
            cmdMicPermLabel.textColor = UI.dim
        default:
            cmdMicPermLabel.stringValue = "权限状态：✕ 麦克风未授权（需在系统设置中允许 OhMyWx）"
            cmdMicPermLabel.textColor = UI.warn
        }
    }

    @objc private func checkMicPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized {
            refreshMicPermissionUI()
            toast("麦克风权限已开启 ✓")
            return
        }
        if status == .notDetermined {
            Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                await wxMainAwait { [weak self] in
                    guard let self else { return }
                    self.refreshMicPermissionUI()
                    if granted { self.toast("麦克风权限已开启 ✓") } else { self.showMicSettingsGuide() }
                }
            }
        } else {
            showMicSettingsGuide()
        }
    }

    private func showMicSettingsGuide() {
        guard !micPermAlertShowing else { return }
        micPermAlertShowing = true
        // macOS 对曾拒绝的麦克风权限不会再次弹系统授权框，只能引导去系统设置手动开启
        let a = NSAlert()
        a.messageText = "请手动开启「麦克风」权限"
        a.informativeText = "语音指令需要使用麦克风（本地 Whisper 转写，音频不上传）。请在「系统设置 → 隐私与安全性 → 麦克风」中打开 OhMyWx 开关；列表中没有则点「+」添加 OhMyWx.app。开启后回到本窗口会自动刷新状态。"
        a.addButton(withTitle: "打开系统设置")
        a.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        let choice = a.runModal()
        micPermAlertShowing = false
        if choice == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func refreshWhisperStatusUI() {
        let cli = VoiceInputManager.findWhisperCLI()
        let models = VoiceInputManager.installedModels()
        let current = commandCenter.voice.modelName
        cmdVoiceModelPop.removeAllItems()
        for m in models {
            cmdVoiceModelPop.addItem(withTitle: "\(m.name)（\(m.sizeMB) MB）")
            cmdVoiceModelPop.lastItem?.representedObject = m.name
        }
        if !models.contains(where: { $0.name == current }) {
            cmdVoiceModelPop.addItem(withTitle: "\(current)（未找到文件）")
            cmdVoiceModelPop.lastItem?.representedObject = current
        }
        if let idx = models.firstIndex(where: { $0.name == current }) {
            cmdVoiceModelPop.selectItem(at: idx)
        }

        guard let cli else {
            cmdWhisperStatusLabel.stringValue = "Whisper：✕ 未找到 whisper-cli（可执行 brew install whisper.cpp，或放入 ~/Library/Application Support/OhMyWx/bin/）"
            cmdWhisperStatusLabel.textColor = UI.warn
            return
        }
        if let hit = models.first(where: { $0.name == current }) {
            cmdWhisperStatusLabel.stringValue = "Whisper：✓ whisper-cli 与模型已就绪（\(hit.name)，\(hit.sizeMB) MB）· 快捷键 \(GlobalHotKey.shared.shortcut.displayName)"
            cmdWhisperStatusLabel.textColor = UI.green
            cmdWhisperStatusLabel.toolTip = "whisper-cli: \(cli.path)\nmodel: \(hit.path)"
        } else {
            cmdWhisperStatusLabel.stringValue = "Whisper：✓ whisper-cli 已就绪 · ✕ 未找到模型 \(current)（请将 ggml-small.bin 放入 ~/.cache/whisper/）"
            cmdWhisperStatusLabel.textColor = UI.warn
            cmdWhisperStatusLabel.toolTip = "whisper-cli: \(cli.path)"
        }
    }

    @objc private func voiceModelChanged() {
        guard let name = cmdVoiceModelPop.selectedItem?.representedObject as? String else { return }
        commandCenter.voice.modelName = name
        saveConfig(showToast: false)
        refreshWhisperStatusUI()
        toast("已切换语音模型：\(name)")
    }

    @objc private func recheckWhisperStatus() {
        refreshWhisperStatusUI()
        let ready = VoiceInputManager.findWhisperCLI() != nil && VoiceInputManager.findModel(named: commandCenter.voice.modelName) != nil
        toast(ready ? "Whisper 引擎与模型检测通过 ✓" : "Whisper 环境未就绪，请检查状态提示")
    }

    private func refreshHotKeyUI() {
        cmdHotKeyLabel.stringValue = GlobalHotKey.shared.shortcut.displayName
        if hotKeyRecordMonitor == nil {
            cmdHotKeyRecordBtn.title = "自定义…"
        }
    }

    @objc private func toggleHotKeyRecording() {
        if hotKeyRecordMonitor != nil {
            stopHotKeyRecording(cancelled: true)
            return
        }
        hotKeyRecordedKeys.removeAll()
        hotKeyPeakKeys.removeAll()
        hotKeyRecordMaxExceeded = false
        cmdHotKeyLabel.stringValue = "请按下 1~2 个按键…"
        cmdHotKeyRecordBtn.title = "取消录制"
        toast("请按下想设置的按键（最多 2 个），松开后自动保存")
        hotKeyRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            let kc = event.keyCode
            switch event.type {
            case .keyDown:
                self.hotKeyRecordedKeys.insert(kc)
                if self.hotKeyRecordedKeys.count > 2 { self.hotKeyRecordMaxExceeded = true } else { self.hotKeyPeakKeys = self.hotKeyRecordedKeys }
                self.cmdHotKeyLabel.stringValue = HotKeyShortcut.from(pressed: self.hotKeyRecordedKeys)?.displayName
                    ?? "最多支持 2 个按键…"
                return nil   // 录制期间吞掉本地按键，避免触发输入框/按钮
            case .keyUp:
                self.hotKeyRecordedKeys.remove(kc)
            case .flagsChanged:
                if self.hotKeyRecordedKeys.contains(kc) {
                    self.hotKeyRecordedKeys.remove(kc)
                } else {
                    self.hotKeyRecordedKeys.insert(kc)
                    if self.hotKeyRecordedKeys.count > 2 { self.hotKeyRecordMaxExceeded = true } else { self.hotKeyPeakKeys = self.hotKeyRecordedKeys }
                }
                if !self.hotKeyRecordedKeys.isEmpty {
                    self.cmdHotKeyLabel.stringValue = HotKeyShortcut.from(pressed: self.hotKeyRecordedKeys)?.displayName
                        ?? "最多支持 2 个按键…"
                }
            default: break
            }
            if self.hotKeyRecordedKeys.isEmpty {
                let finalKeys = self.hotKeyPeakKeys
                self.hotKeyPeakKeys.removeAll()
                if self.hotKeyRecordMaxExceeded {
                    self.stopHotKeyRecording(cancelled: true)
                    self.toast("最多支持 2 个按键组合，请重新设置")
                } else if let shortcut = HotKeyShortcut.from(pressed: finalKeys) {
                    GlobalHotKey.shared.update(shortcut: shortcut.rawValue)
                    self.saveConfig(showToast: false)
                    self.stopHotKeyRecording(cancelled: false)
                    self.toast("录音快捷键已设为 \(shortcut.displayName) ✓")
                } else {
                    self.cmdHotKeyLabel.stringValue = "单按字母/数字会占用打字，请搭配修饰键"
                }
            }
            return nil
        }
    }

    private func stopHotKeyRecording(cancelled: Bool) {
        if let m = hotKeyRecordMonitor {
            NSEvent.removeMonitor(m)
            hotKeyRecordMonitor = nil
        }
        hotKeyRecordedKeys.removeAll()
        hotKeyPeakKeys.removeAll()
        refreshHotKeyUI()
        if cancelled { toast("已取消快捷键设置") }
    }

    @objc private func resetHotKey() {
        stopHotKeyRecording(cancelled: true)
        GlobalHotKey.shared.update(shortcut: "option+space")
        saveConfig(showToast: false)
        refreshHotKeyUI()
        toast("已恢复默认快捷键 Option + Space")
    }

    @objc private func checkSendPermissions() {
        let p = WeChatSender.ensurePermissions(prompt: true)
        refreshSendModeUI()
        if selectedSendMode != .manual { DeskNotifier.requestPermission() }
        guard !p.screen, !permAlertShowing else { return }
        permAlertShowing = true
        // 等 ScreenCaptureKit 请求返回：首次申请时挂起至用户点选系统授权框；曾被拒绝则立即返回
        Task.detached { [weak self] in
            _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            wxOnMain { [weak self] in
                guard let self else { return }
                self.permAlertShowing = false
                self.refreshSendModeUI()
                guard !CGPreflightScreenCaptureAccess() else { return }
                // macOS TCC 一旦被拒不会再次弹系统框，只能引导去系统设置手动开启
                let a = NSAlert()
                a.messageText = "请手动开启「屏幕录制」权限"
                a.informativeText = "系统授权框不会重复弹出（之前已拒绝或未注册）。请在「系统设置 → 隐私与安全性 → 屏幕录制与系统音频」中打开 OhMyWx 开关；列表中没有则点「+」添加 OhMyWx.app。开启后回到本窗口会自动刷新状态。"
                a.addButton(withTitle: "打开系统设置")
                a.addButton(withTitle: "稍后")
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    private func saveConfig(showToast: Bool) {
        collectAgentFromControls()
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let cal = trim(calField.stringValue)
        var body: [String: Any] = [
            "agents": agents,
            "calendar_name": cal.isEmpty ? "微信提醒" : cal,
            "trigger_mode": "auto",
            "max_groups": min(20, max(1, Int(trim(groupsField.stringValue)) ?? 5)),
            "send_mode": selectedSendMode.rawValue,
            "vlm_enabled": vllmEnableCheck.state == .on,
            "vlm_same_as_llm": vllmSameCheck.state == .on,
            "vlm_provider": vllmProviderPop.selectedItem?.representedObject as? String ?? "kimi",
            "vlm_base_url": trim(vllmBaseField.stringValue),
            "vlm_model": trim(vllmModelField.stringValue),
            "vlm_prompt": vllmPromptView.string,
            "command_llm_provider": cmdProviderPop.selectedItem?.representedObject as? String ?? "inherit",
            "command_llm_base_url": trim(cmdBaseField.stringValue),
            "command_llm_model": trim(cmdModelField.stringValue),
            "command_send_mode": cmdModePop.selectedItem?.representedObject as? String ?? "draft",
            "voice_intent_judge": cmdIntentJudgePop.selectedItem?.representedObject as? String ?? "jev",
            "voice_intent_correct": cmdIntentCorrectCheck.state == .on,
            "show_menu_bar": menuBarCheck.state == .on,
            "voice_model": cmdVoiceModelPop.selectedItem?.representedObject as? String ?? commandCenter.voice.modelName,
            "voice_hotkey": GlobalHotKey.shared.shortcut.rawValue,
        ]
        let ck = trim(cmdKeyField.stringValue)
        if !ck.isEmpty && !ck.contains("*") { body["command_llm_api_key"] = ck }
        let vk = trim(vllmKeyField.stringValue)
        if !vk.isEmpty && !vk.contains("*") { body["vlm_api_key"] = vk }
        dbg("config save agents=\(agents.count) vlm_enabled=\(vllmEnableCheck.state == .on) same_as_llm=\(vllmSameCheck.state == .on)")
        Task {
            let d = await Bridge.post("/api/config", body)
            await wxMainAwait { [weak self] in
                guard let self else { return }
                if d?["ok"] as? Bool == true {
                    if showToast { self.toast("已保存 ✓") }
                    if let m = body["command_send_mode"] as? String { self.commandCenter.updateSendMode(m) }
                    if let vm = body["voice_model"] as? String, !vm.isEmpty {
                        self.commandCenter.voice.modelName = vm
                    }
                    self.refreshDashboardData()
                    self.loadCfg()
                    (NSApp.delegate as? AppDelegate)?.applyMenuBar(show: self.menuBarCheck.state == .on)
                    if let fp = self.assistantFP {
                        Task {
                            await loadPanelConfig(fp)
                            await wxMainAwait {
                                fp.renderRightCurrent()
                                if let t = fp.selectedTalker, let c = fp.convs[t] {
                                    fp.renderMiddle(c, scrollToBottom: false)
                                }
                            }
                        }
                    }
                } else if showToast { self.toast("保存失败") }
            }
        }
    }

    @objc private func recheckTapped() { Task { await self.checkKeys() } }

    /// 手动启动 wx-cli 后台服务（重启机器后 keychain 可能锁定导致服务起不来）
    @objc private func restartCLITapped() { Task { await self.restartCLIAndCheck() } }

    @MainActor private func restartCLIAndCheck() async {
        keyLines.stringValue = "正在启动 wx-cli 服务…"
        keyBadge.stringValue = "启动中…"
        keyBadge.textColor = UI.dim

        // 先停掉 launchd 管理的实例（如果有）
        _ = await runCapture("/bin/launchctl", ["bootout", "gui/\(getuid())/\(CLI_LABEL)"])

        // 直接 spawn wx-cli 而非 launchctl kickstart ——
        // launchd 启动的进程没有 keychain 权限（重启后 keychain 锁定导致启动失败），
        // 而 App 直接 spawn 的进程继承用户 session，可以正常访问 keychain。
        let p = Process()
        p.executableURL = CLI_BIN
        p.arguments = ["server", "run", "--port", "9200"]
        // 日志重定向到 wx-cli 自己的日志目录
        let logDir = NSHomeDirectory() + "/Library/Logs/wx-cli/server"
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        if let out = try? FileHandle(forWritingTo: URL(fileURLWithPath: logDir + "/stdout.log")) {
            p.standardOutput = out
        }
        if let err = try? FileHandle(forWritingTo: URL(fileURLWithPath: logDir + "/stderr.log")) {
            p.standardError = err
        }
        try? p.run()

        // 冷启动要解密全部消息数据库，等最多 20s
        var ok = false
        for _ in 0..<40 where !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await healthOK(CLI_BASE + "/api/v1/health") { ok = true; break }
        }

        if ok {
            keyLines.stringValue = "wx-cli 服务已启动 ✓"
            keyBadge.stringValue = "运行中"
            keyBadge.textColor = UI.green
        } else {
            keyLines.stringValue = "wx-cli 启动失败。可能原因：\n1. 完全磁盘访问权限失效 → 点下方「选中 wx-cli 并打开授权页」\n2. 密钥文件异常 → 点「重新抓取密钥…」"
            keyBadge.stringValue = "启动失败"
            keyBadge.textColor = UI.red
        }
    }

    @MainActor @objc private func recapTapped() {
        if recapturing { toast("正在抓取中，请看下方日志"); return }
        let a = NSAlert()
        a.messageText = "开始重抓密钥？"
        a.informativeText = "影子微信会弹出登录，请在手机上确认；官方微信会被顶下线，重开后即可。"
        a.addButton(withTitle: "开始")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        recapturing = true
        capWrap.isHidden = false
        Task { await self.startRecapture() }
    }

    private func loadFriendLabelOptions() {
        guard !friendLabelsLoaded else {
            rebuildFriendLabelOptions()
            return
        }
        Task { [weak self] in
            guard let map = await fetchContactLabelsMap() else { return }
            await wxMainAwait {
                guard let self else { return }
                self.friendLabelsLoaded = true
                let savedLabels = self.allScopeEditors.flatMap { $0.savedConfiguredLabels() }
                self.availableFriendLabels = Array(Set(map.values.flatMap { $0 } + savedLabels)).sorted()
                self.rebuildFriendLabelOptions()
            }
        }
    }

    private func rebuildFriendLabelOptions() {
        for editor in allScopeEditors {
            editor.setAvailableLabels(availableFriendLabels)
        }
    }

    func loadCfg() {
        Task {
            guard let c = await Bridge.get("/api/config") else {
                dbg("workbench: loadCfg 失败（bridge 未就绪？）")
                return
            }
            await wxMainAwait {
                self.cfgLoaded = true
                if var list = c["agents"] as? [[String: Any]] {
                    if list.isEmpty {
                        self.agents = []
                        self.selectedAgentIndex = 0
                        self.clearAgentControls()
                    } else {
                        if self.selectedAgentIndex >= list.count { self.selectedAgentIndex = 0 }
                        self.agents = list
                        self.applyAgentToControls(list[self.selectedAgentIndex])
                    }
                } else {
                    // 无 agents 时不合成默认 Bot，保持空列表等待用户手动新建
                    self.agents = []
                    self.selectedAgentIndex = 0
                    self.clearAgentControls()
                }
                let savedCmdUrl = c["command_llm_base_url"] as? String ?? ""
                let savedCmdModel = c["command_llm_model"] as? String ?? ""
                var cmdProv = c["command_llm_provider"] as? String ?? ""
                if cmdProv.isEmpty {
                    if savedCmdUrl.contains("deepseek") { cmdProv = "deepseek" }
                    else if savedCmdUrl.contains("moonshot") { cmdProv = "kimi" }
                    else if savedCmdUrl.contains("127.0.0.1:8123") || savedCmdUrl.contains("localhost:8123") { cmdProv = "omlx" }
                    else if !savedCmdUrl.isEmpty || !savedCmdModel.isEmpty { cmdProv = "custom" }
                    else { cmdProv = "inherit" }
                }
                if let idx = self.cmdProviderPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == cmdProv }) {
                    self.cmdProviderPop.selectItem(at: idx)
                }
                self.cmdBaseField.stringValue = savedCmdUrl
                self.cmdModelField.stringValue = savedCmdModel
                let cmdSaved = c["command_llm_api_key"] as? String ?? ""
                self.cmdHasSavedKey = !cmdSaved.isEmpty
                self.cmdKeyField.stringValue = ""
                self.refreshCmdProviderUI()
                self.refreshWhisperStatusUI()
                let cmdMode = c["command_send_mode"] as? String ?? "draft"
                if let idx = self.cmdModePop.itemArray.firstIndex(where: { ($0.representedObject as? String) == cmdMode }) {
                    self.cmdModePop.selectItem(at: idx)
                }
                let vi = c["voice_intent"] as? [String: Any] ?? [:]
                let viJudge = vi["judge"] as? String ?? "jev"
                if let idx = self.cmdIntentJudgePop.itemArray.firstIndex(where: { ($0.representedObject as? String) == viJudge }) {
                    self.cmdIntentJudgePop.selectItem(at: idx)
                }
                self.cmdIntentCorrectCheck.state = ((vi["correct"] as? Bool) ?? false) ? .on : .off
                self.menuBarCheck.state = ((c["show_menu_bar"] as? Bool) ?? true) ? .on : .off
                self.vllmEnableCheck.state = ((c["vlm_enabled"] as? Bool) ?? false) ? .on : .off
                self.vllmSameCheck.state = ((c["vlm_same_as_llm"] as? Bool) ?? true) ? .on : .off
                let vprov = c["vlm_provider"] as? String ?? "kimi"
                if let idx = self.vllmProviderPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == vprov }) {
                    self.vllmProviderPop.selectItem(at: idx)
                }
                self.vllmModelField.stringValue = c["vlm_model"] as? String ?? ""
                self.vllmBaseField.stringValue = c["vlm_base_url"] as? String ?? ""
                self.vllmKeyField.placeholderString = (c["vlm_api_key"] as? String ?? "").isEmpty ? "sk-..." : "已保存（留空则不修改）"
                self.vllmPromptView.string = c["vlm_prompt"] as? String ?? ""
                self.refreshVlmEnabled()
                self.calField.stringValue = (c["calendar_name"] as? String) ?? "微信提醒"
                let sm = c["send_mode"] as? String ?? "manual"
                if let idx = self.sendModePop.itemArray.firstIndex(where: { ($0.representedObject as? String) == sm }) {
                    self.sendModePop.selectItem(at: idx)
                }
                self.refreshSendModeUI()
                self.loadFriendLabelOptions()
                self.groupsField.stringValue = String((c["max_groups"] as? Int) ?? 5)
                if self.agents.isEmpty {
                    self.editingBotIndex = nil
                    self.refreshAgentManagerUI()
                }
                if self.currentSettingsTab == 0, self.editingBotIndex == nil {
                    self.rebuildBotListItems()
                    if !self.agentRuns.isEmpty { self.rebuildAgentRunRows() }
                }
                dbg("workbench: config loaded provider=\(self.providerPop.selectedItem?.representedObject as? String ?? "?")")
            }
        }
    }

    func checkKeys() async {
        await wxMainAwait {
            self.keyLines.stringValue = "检查中…（若系统弹出授权请求，点允许）"
            self.keyBadge.stringValue = "检查中…"
            self.keyBadge.textColor = UI.dim
        }
        guard let d = await Bridge.get("/api/keystatus", timeout: 90) else {
            await wxMainAwait {
                self.keyBadge.stringValue = "异常"
                self.keyBadge.textColor = UI.red
                self.keyLines.stringValue = "巡检请求失败（助手 bridge 未就绪？）"
            }
            return
        }
        await wxMainAwait {
            if let e = d["error"] as? String {
                self.keyLines.stringValue = e
                self.keyBadge.stringValue = "异常"
                self.keyBadge.textColor = UI.red
                return
            }
            self.keyLines.stringValue = ((d["lines"] as? [String]) ?? [])
                .map { $0.replacingOccurrences(of: "[check] ", with: "") }
                .joined(separator: "\n")
            switch d["code"] as? Int ?? -1 {
            case 0: self.keyBadge.stringValue = "健康"; self.keyBadge.textColor = UI.green
            case 1: self.keyBadge.stringValue = "有缺失"; self.keyBadge.textColor = UI.warn
            case 3:
                self.keyBadge.stringValue = "权限失效"; self.keyBadge.textColor = UI.red
                if d["perm_denied"] as? Bool == true { self.promptFullDiskAccess() }
            default: self.keyBadge.stringValue = "异常"; self.keyBadge.textColor = UI.red
            }
        }
    }

    /// 在 Finder 中选中后台服务 wx-cli，并打开「完全磁盘访问权限」设置页，方便直接拖入授权
    @MainActor @objc private func revealCLIAndOpenFDATapped() {
        NSWorkspace.shared.activateFileViewerSelecting([CLI_BIN])
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor private func promptFullDiskAccess() {
        let cliPath = CLI_BIN.path
        let a = NSAlert()
        a.messageText = "完全磁盘访问权限未生效"
        a.informativeText = "读取微信数据库的是后台服务 wx-cli（不是 OhMyWx 本体）。\n\n点「选中 wx-cli 并打开授权页」，在 Finder 中把选中的 wx-cli 直接拖进「完全磁盘访问权限」列表并打开开关；若之前添加过且失效，先点「−」移除再拖入。\n\n路径：\n\(cliPath)"
        a.addButton(withTitle: "选中 wx-cli 并打开授权页")
        a.addButton(withTitle: "仅打开系统设置")
        a.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        let resp = a.runModal()
        if resp == .alertFirstButtonReturn {
            revealCLIAndOpenFDATapped()
        } else if resp == .alertSecondButtonReturn,
                  let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func startRecapture() async {
        let d = await Bridge.post("/api/recapture")
        guard d != nil, d?["error"] == nil else {
            let e = d?["error"] as? String
            await wxMainAwait {
                self.recapturing = false
                self.capWrap.isHidden = true
                if let e { self.toast(e) }
            }
            return
        }
        await self.pollCapture()
    }

    func pollCapture() async {
        while true {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let d = await Bridge.get("/api/recapture_status")
            let running = d?["running"] as? Bool ?? false
            let tail = d?["tail"] as? String ?? ""
            await wxMainAwait {
                self.capLogView.string = tail.isEmpty ? "（等待输出…）" : tail
                self.capLogView.scrollToEndOfDocument(nil)
            }
            if !running { break }
        }
        await wxMainAwait { self.capHint.stringValue = "抓取结束。重启 wx-cli server 使新密钥生效…" }
        _ = await Bridge.post("/api/recapture_restart")
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        await self.checkKeys()
        await wxMainAwait { self.capHint.stringValue = "完成，密钥状态已更新。" }
        await wxMainAwait { self.recapturing = false }
    }

    @MainActor func toast(_ s: String) {
        toastLabel.stringValue = s
        toastLabel.sizeToFit()
        let lw = toastLabel.frame.width, lh = toastLabel.frame.height
        let w = lw + 40, h = lh + 18
        effect.addSubview(toastWrap, positioned: .above, relativeTo: nil)
        toastWrap.frame = NSRect(x: ((window.contentView?.bounds.width ?? contentW) - w) / 2,
                                 y: 28, width: w, height: h)
        toastLabel.frame = NSRect(x: 20, y: (h - lh) / 2, width: lw, height: lh)
        toastWrap.isHidden = false
        toastWrap.alphaValue = 1
        wxCancel(toastHide)
        toastHide = wxOnMainAfter(1.8) { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self.toastWrap.animator().alphaValue = 0
            } completionHandler: {
                self.toastWrap.isHidden = true
            }
        }
    }
}

extension Workbench: NSWindowDelegate {
    func windowDidMove(_ notification: Notification) { saveWindowState() }
    func windowDidResize(_ notification: Notification) { saveWindowState() }
}

extension Workbench: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === dashboardWebView {
            refreshDashboardData()
            commandCenter.restoreHistory()
            ActivityCenter.shared.sync()
        }
    }
}

extension Workbench: WKScriptMessageHandler {
    /// Dashboard 只发页面/待办动作，数据与配置仍由原生工作台管理。
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let action = message.body as? String {
            wxOnMain { [weak self] in
                switch action {
                case "assistant": self?.showAssistantView()
                case "settings": self?.showSettingsView()
                case "bots":
                    self?.editingBotIndex = nil
                    self?.showSettingsView()
                    self?.renderSettingsTab(0)
                case "knowledge":
                    self?.openKnowledgeBaseSettings()
                case "dashboard": self?.showDashboardView()
                case "materials": self?.showMaterialsView()
                default: break
                }
            }
            return
        }
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let talker = body["talker"] as? String ?? ""
        let itemId = body["id"] as? String ?? ""
        wxOnMain { [weak self] in
            guard let self else { return }
            switch action {
            case "openAssistant":
                self.showAssistantView()
                self.assistantFP?.switchToPendingTab()
            case "openTalker":
                self.showAssistantView()
                if !talker.isEmpty, self.assistantFP?.convs[talker] != nil {
                    self.assistantFP?.select(talker)
                } else {
                    self.assistantFP?.switchToPendingTab()
                }
            case "completeTodo":
                self.assistantFP?.completeTodo(id: itemId)
                self.showDashboardToast("已标记为完成")
            case "confirmReminder":
                if let item = self.assistantFP?.pendingItems.first(where: { $0.id == itemId }) {
                    Task {
                        await self.assistantFP?.createReminder((id: String(itemId.dropFirst(4)), title: item.title,
                                                                 dt: item.dt, notes: item.notes, talker: item.talker))
                    }
                }
            case "dismissReminder":
                if let item = self.assistantFP?.pendingItems.first(where: { $0.id == itemId }) {
                    let rid = String(itemId.dropFirst(4))
                    logReminder(["id": rid, "event": "dismissed", "outcome": "dismissed",
                                 "title": item.title, "datetime": item.dt, "talker": item.talker])
                    self.assistantFP?.dismissPendingFromDashboard(id: itemId)
                    self.showDashboardToast("已忽略该日程")
                }
            case "voiceToggle":
                switch body["phase"] as? String {
                case "start": commandCenter.voice.beginRecording()
                case "stop": commandCenter.voice.finishRecording()
                case "cancel": commandCenter.voice.cancel()
                default: commandCenter.voice.toggle()
                }
            case "commandSubmit":
                let reqId = body["requestId"] as? String ?? UUID().uuidString
                let text = body["text"] as? String ?? ""
                let source = body["source"] as? String ?? "text"
                commandCenter.submit(requestId: reqId, text: text, source: source)
            case "commandReset":
                commandCenter.resetSession()
            case "commandConfirmAction":
                let reqId = body["requestId"] as? String ?? ""
                commandCenter.confirmAction(requestId: reqId)
            case "commandConfirmDeleteSelection":
                let reqId = body["requestId"] as? String ?? ""
                let ids = (body["ids"] as? [Any] ?? []).compactMap { $0 as? String }
                commandCenter.confirmDeleteSelection(requestId: reqId, ids: ids)
            case "commandResolveContact":
                let reqId = body["requestId"] as? String ?? ""
                commandCenter.resolveContact(requestId: reqId, talker: talker,
                                             targetName: body["targetName"] as? String ?? "",
                                             isGroup: body["isGroup"] as? Bool ?? false)
            case "commandConfirmSend":
                let reqId = body["requestId"] as? String ?? ""
                commandCenter.confirmSend(requestId: reqId,
                                          talker: talker,
                                          targetName: body["targetName"] as? String ?? "",
                                          isGroup: body["isGroup"] as? Bool ?? false,
                                          text: body["text"] as? String ?? "")
            case "commandResolveMaterial":
                commandCenter.resolveMaterial(requestId: body["requestId"] as? String ?? "",
                                              materialId: body["materialId"] as? String ?? "")
            case "commandConfirmSendMaterial":
                let reqId = body["requestId"] as? String ?? ""
                commandCenter.confirmSendMaterial(requestId: reqId,
                                                  talker: talker,
                                                  targetName: body["targetName"] as? String ?? "",
                                                  isGroup: body["isGroup"] as? Bool ?? false)
            case "commandCancel":
                commandCenter.cancel(requestId: body["requestId"] as? String ?? "")
            case "stopTask":
                ActivityCenter.shared.stop(
                    taskId: body["taskId"] as? String ?? "",
                    kind: body["kind"] as? String ?? "",
                    talker: body["talker"] as? String ?? "",
                    requestId: body["requestId"] as? String ?? "")
            case "commandDeleteScheduleItem":
                let reqId = body["requestId"] as? String ?? ""
                commandCenter.requestDeleteSingle(requestId: reqId,
                                                  id: body["id"] as? String ?? "",
                                                  source: body["source"] as? String ?? "",
                                                  title: body["title"] as? String ?? "",
                                                  dt: body["dt"] as? String ?? "",
                                                  notes: body["notes"] as? String ?? "")
            case "confirmDeleteReminderDirect":
                // Dashboard 日程卡片已完成行内二次确认，直接执行该单条删除
                let reqId = body["requestId"] as? String ?? UUID().uuidString
                let item: [String: Any] = ["id": body["id"] as? String ?? "",
                                           "source": body["source"] as? String ?? "",
                                           "title": body["title"] as? String ?? "",
                                           "dt": body["dt"] as? String ?? ""]
                Task { await self.commandCenter.performDeleteReminders(requestId: reqId, items: [item]) }
            case "commandCopy":
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(body["text"] as? String ?? "", forType: .string)
                showDashboardToast("已复制到剪贴板")
            case "refresh":
                self.refreshDashboardData()
            default:
                break
            }
        }
    }
}

// ---------- Dashboard 当前执行任务中心（状态汇聚 + 快速停止） ----------
@MainActor
final class ActivityCenter {
    static let shared = ActivityCenter()
    weak var workbench: Workbench?
    private var tasks: [String: [String: Any]] = [:]
    private var order: [String] = []
    private var stoppingIds: Set<String> = []
    private var senderTimer: Timer?

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(onSenderActivity(_:)),
                                               name: .wxSenderActivity, object: nil)
    }

    @objc private func onSenderActivity(_ note: Notification) {
        let text = note.userInfo?["text"] as? String ?? ""
        let paused = note.userInfo?["paused"] as? Bool ?? false
        wxOnMain { self.updateSender(text: text, paused: paused) }
    }

    func upsert(id: String, kind: String, title: String, talker: String = "", requestId: String = "") {
        senderTimer?.invalidate()
        senderTimer = nil
        var entry = tasks[id] ?? ["id": id, "kind": kind, "canStop": true]
        entry["kind"] = kind
        entry["title"] = title
        entry["talker"] = talker
        entry["requestId"] = requestId
        entry["paused"] = false
        if !stoppingIds.contains(id) { entry["stopping"] = false }
        if tasks[id] == nil { order.append(id) }
        tasks[id] = entry
        pushState()
    }

    func finish(id: String) {
        guard tasks[id] != nil else { return }
        tasks.removeValue(forKey: id)
        order.removeAll { $0 == id }
        stoppingIds.remove(id)
        pushState()
    }

    private func updateSender(text: String, paused: Bool) {
        guard !text.isEmpty else { return }
        // 若任务尚未注册（例如 9301 外部桥接刚进入队列），自动补一条；若已由具体任务注册，则只刷新实时说明
        if tasks["sender"] == nil {
            if isTerminalSenderText(text) { return }
            tasks["sender"] = ["id": "sender", "kind": "wechat", "title": text, "talker": "", "requestId": "", "canStop": true]
            order.append("sender")
        }
        let isTerminal = isTerminalSenderText(text)
        if !isTerminal {
            tasks["sender"]?["title"] = text
            tasks["sender"]?["paused"] = paused
            if !stoppingIds.contains("sender") { tasks["sender"]?["stopping"] = false }
        }
        pushState()
        if isTerminal {
            senderTimer?.invalidate()
            senderTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
                wxOnMain { self?.finish(id: "sender") }
            }
        }
    }

    private func isTerminalSenderText(_ text: String) -> Bool {
        let markers = ["已中止发送", "已自动发送", "发送结果待确认", "等待确认发送", "已手动停止", "正在停止"]
        return markers.contains { text.contains($0) }
    }

    private func pushState() {
        let list = order.compactMap { tasks[$0] }
        workbench?.updateActivityCenter(["tasks": list])
    }

    func sync() { pushState() }

    func stop(taskId: String, kind: String, talker: String, requestId: String) {
        guard tasks[taskId] != nil, !stoppingIds.contains(taskId) else { return }
        stoppingIds.insert(taskId)
        tasks[taskId]?["stopping"] = true
        tasks[taskId]?["title"] = "正在停止…"
        pushState()
        switch kind {
        case "wechat":
            WeChatSender.shared.requestCancel()
            DeskNotifier.notify(title: "OhMyWx · 正在停止微信操作", body: "将在点击发送前安全中止。")
        case "suggest":
            guard !talker.isEmpty else { return }
            Task { [weak self] in
                _ = await Bridge.post("/api/suggest/cancel", ["talker": talker], timeout: 5)
                await wxMainAwait { self?.workbench?.assistantFP?.stopSuggestLoading(for: talker) }
            }
        case "command":
            workbench?.commandCenter.cancel(requestId: requestId)
        default:
            break
        }
    }
}

// ---------- Dashboard 文字 / 语音指令编排 ----------
@MainActor
final class CommandCenter {
    weak var workbench: Workbench?
    private var activeRequestId = ""
    private var pendingMsgQuery: [String: Any]?
    private var pendingSend: (resolved: [String: Any], text: String)?
    private var pendingMaterial: (resolved: [String: Any], item: [String: Any])?
    private var pendingMaterialName = ""
    private var pendingReminder: [String: Any]?
    private var pendingTodoItems: [[String: Any]]?
    private var pendingDeleteItems: [[String: Any]]?
    private var lastScheduleItems: [[String: Any]] = []
    private var deleteMatchError: String?
    private var pendingSourceText = ""
    private var sessionId = UUID().uuidString
    private var historyTurns: [[String: Any]] = []
    private var sessionLoaded = false
    private let sessionMaxTurns = 40
    private let sessionDisplayStages: Set<String> = [
        "reply", "success", "error", "sendFailed", "disambiguate", "contacts", "messages",
        "schedule", "todos", "draft", "confirmReminder", "confirmTodo", "confirmDeleteReminder",
        "materialDraft", "materialPick",
    ]
    private var sessionStoreURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OhMyWx/command-session.json")
    }
    private var sendMode = "draft"
    var sendModeLabel: String { sendMode == "auto" ? "全自动" : "草稿确认" }
    func updateSendMode(_ mode: String) { sendMode = (mode == "auto") ? "auto" : "draft" }
    let voice = VoiceInputManager()

    init(workbench: Workbench) {
        self.workbench = workbench
        // 把微信 UI 自动化（SendGate / 等待鼠标空闲 / 重试）的实时状态同步到指挥助手对话框
        NotificationCenter.default.addObserver(
            forName: .wxSenderActivity, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, !self.activeRequestId.isEmpty else { return }
            let text = note.userInfo?["text"] as? String ?? ""
            guard !text.isEmpty else { return }
            self.push(["requestId": self.activeRequestId, "stage": "progress", "message": text])
        }
        voice.onState = { [weak workbench] pair in
            let (state, extra) = pair
            let name: String
            switch state {
            case .idle: name = "idle"
            case .recording: name = "recording"
            case .transcribing: name = "transcribing"
            }
            var payload: [String: Any] = ["stage": "voiceState", "voiceState": name]
            if let extra { payload.merge(extra) { _, new in new } }
            workbench?.updateCommandState(payload)
        }
    }

    func submit(requestId: String, text: String, source: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        loadSessionIfNeeded()
        activeRequestId = requestId
        pendingSourceText = clean
        pendingSend = nil
        pendingMaterial = nil
        pendingMaterialName = ""
        pendingReminder = nil
        pendingTodoItems = nil
        pendingDeleteItems = nil
        historyTurns.append(["role": "user", "text": clean])
        if historyTurns.count > sessionMaxTurns { historyTurns.removeFirst(historyTurns.count - sessionMaxTurns) }
        saveSession()
        ActivityCenter.shared.upsert(id: "command", kind: "command",
                                     title: "正在理解指令：\(String(clean.prefix(24)))", requestId: requestId)
        push(["requestId": requestId, "stage": "parsing", "text": clean])
        Task {
            let cfg = await Bridge.get("/api/config")
            let mode = cfg?["command_send_mode"] as? String ?? "draft"
            let res = await Bridge.post("/api/v1/command/chat",
                                        ["text": clean, "source": source, "session_id": sessionId], timeout: 90)
            await wxMainAwait { [weak self] in
                guard let self, self.activeRequestId == requestId else { return }
                self.sendMode = mode
                if let sid = res?["session_id"] as? String { self.sessionId = sid }
                self.handleAgentResult(requestId: requestId, text: clean, res: res)
            }
        }
    }

    func resetSession() {
        let oldSid = sessionId
        sessionId = UUID().uuidString
        activeRequestId = UUID().uuidString
        pendingMsgQuery = nil
        pendingSend = nil
        pendingMaterial = nil
        pendingMaterialName = ""
        pendingReminder = nil
        pendingTodoItems = nil
        pendingDeleteItems = nil
        lastScheduleItems = []
        historyTurns = []
        sessionLoaded = true
        saveSession()
        Task { _ = await Bridge.post("/api/v1/command/reset", ["session_id": oldSid], timeout: 5) }
        push(["requestId": activeRequestId, "stage": "reset"])
    }

    /// Dashboard 加载完成后恢复上次会话（点「新会话」前的记录均保留，含模型多轮上下文与日程序号映射）。
    func restoreHistory() {
        loadSessionIfNeeded()
        guard !historyTurns.isEmpty else { return }
        workbench?.updateCommandState(["requestId": "", "stage": "restore", "turns": historyTurns])
    }

    private func loadSessionIfNeeded() {
        guard !sessionLoaded else { return }
        sessionLoaded = true
        guard let data = try? Data(contentsOf: sessionStoreURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let sid = obj["session_id"] as? String, !sid.isEmpty { sessionId = sid }
        historyTurns = Array((obj["turns"] as? [[String: Any]] ?? []).suffix(sessionMaxTurns))
        lastScheduleItems = obj["last_schedule_items"] as? [[String: Any]] ?? []
    }

    private func saveSession() {
        let obj: [String: Any] = [
            "session_id": sessionId,
            "turns": historyTurns,
            "last_schedule_items": lastScheduleItems,
            "updated_at": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? FileManager.default.createDirectory(at: sessionStoreURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: sessionStoreURL, options: .atomic)
    }

    private func handleAgentResult(requestId: String, text: String, res: [String: Any]?) {
        guard let res, let status = res["status"] as? String else {
            push(["requestId": requestId, "stage": "error", "message": "指令解析服务未响应，请检查本地 9300 服务"])
            return
        }
        if status == "error" {
            push(["requestId": requestId, "stage": "error",
                  "message": res["reply"] as? String ?? "模型解析失败"])
            return
        }
        let reply = res["reply"] as? String ?? ""
        let results = res["results"] as? [[String: Any]] ?? []
        switch status {
        case "chat", "clarify", "unsupported":
            push(["requestId": requestId, "stage": "reply", "status": status, "reply": reply])
        case "execute", "confirm":
            if results.isEmpty {
                push(["requestId": requestId, "stage": "reply", "status": status,
                      "reply": reply.isEmpty ? "我在听，请告诉我你想做什么。" : reply])
                return
            }
            executeAgentResults(requestId: requestId, text: text, status: status, reply: reply, results: results)
        default:
            push(["requestId": requestId, "stage": "error", "message": "未知的模型状态：\(status)"])
        }
    }

    private func executeAgentResults(requestId: String, text: String, status: String,
                                     reply: String, results: [[String: Any]]) {
        var pendingReadResults: [[String: Any]] = []
        var nativeQueryDone = false
        for item in results {
            let tool = item["tool"] as? String ?? ""
            let st = item["status"] as? String ?? ""
            let data = item["data"] as? [String: Any] ?? [:]
            switch tool {
            case "query_messages", "query_recent_conversations":
                if st == "need_disambiguation" {
                    pendingSend = nil
                    pendingMsgQuery = [
                        "keyword": data["keyword"] as? String ?? "",
                        "limit": data["limit"] as? Int ?? 15,
                        "contact_query": data["contact_query"] as? String ?? "",
                    ]
                    push(["requestId": requestId, "stage": "disambiguate",
                          "reply": reply,
                          "message": data["message"] as? String ?? "请选择要查看的会话",
                          "candidates": data["candidates"] as? [[String: Any]] ?? []])
                    return
                } else {
                    pendingMsgQuery = nil
                    presentMessages(requestId: requestId, res: data, reply: reply)
                }
            case "query_contacts":
                push(["requestId": requestId, "stage": "contacts", "reply": reply,
                      "items": data["items"] as? [[String: Any]] ?? []])
            case "query_schedule", "query_todos":
                if !nativeQueryDone {
                    nativeQueryDone = true
                    pendingReadResults.append(item)
                    Task { [weak self] in
                        guard let self else { return }
                        let enriched = await self.runNativeReadQueries(requestId: requestId, text: text,
                                                                       results: results, reply: reply)
                        await wxMainAwait {
                            guard self.activeRequestId == requestId else { return }
                            if let enriched {
                                self.pushNativeReadResults(requestId: requestId, results: enriched)
                            }
                        }
                    }
                }
            case "send_message":
                if st == "pending_confirm", let resolved = data["resolved"] as? [String: Any] {
                    let msgText = data["text"] as? String ?? ""
                    if sendMode == "auto" {
                        performSend(requestId: requestId, resolved: resolved, text: msgText, auto: true)
                    } else {
                        pendingSend = (resolved: resolved, text: msgText)
                        pendingMsgQuery = nil
                        push(["requestId": requestId, "stage": "draft",
                              "reply": reply,
                              "talker": resolved["talker"] as? String ?? "",
                              "targetName": resolved["target_name"] as? String ?? "",
                              "isGroup": resolved["is_group"] as? Bool ?? false,
                              "text": msgText, "sendMode": sendMode])
                    }
                } else if st == "need_disambiguation" {
                    pendingMsgQuery = nil
                    pendingSend = (resolved: [:], text: data["text"] as? String ?? "")
                    push(["requestId": requestId, "stage": "disambiguate",
                          "reply": reply,
                          "message": data["message"] as? String ?? "请选择联系人",
                          "text": pendingSend?.text ?? "", "sendMode": sendMode,
                          "candidates": data["candidates"] as? [[String: Any]] ?? []])
                } else {
                    push(["requestId": requestId, "stage": "error",
                          "message": data["message"] as? String ?? "发消息参数不完整"])
                }
            case "send_material":
                let matDict = data["material"] as? [String: Any] ?? [:]
                if st == "pending_confirm", let resolved = data["resolved"] as? [String: Any], !matDict.isEmpty {
                    if sendMode == "auto" {
                        performMaterialSend(requestId: requestId, resolved: resolved, item: matDict, auto: true)
                    } else {
                        pendingMaterial = (resolved: resolved, item: matDict)
                        pendingSend = nil; pendingMsgQuery = nil; pendingMaterialName = ""
                        push(["requestId": requestId, "stage": "materialDraft",
                              "reply": reply,
                              "talker": resolved["talker"] as? String ?? "",
                              "targetName": resolved["target_name"] as? String ?? "",
                              "isGroup": resolved["is_group"] as? Bool ?? false,
                              "material": matDict, "sendMode": sendMode])
                    }
                } else if st == "material_ambiguous" {
                    pendingMaterial = (resolved: [:], item: [:])
                    pendingMaterialName = data["material_name"] as? String ?? ""
                    push(["requestId": requestId, "stage": "materialPick",
                          "reply": reply,
                          "message": data["message"] as? String ?? "素材名称不唯一，请选择要发送的素材",
                          "candidates": data["candidates"] as? [[String: Any]] ?? []])
                } else if st == "need_disambiguation" {
                    pendingMaterial = (resolved: [:], item: [:])
                    pendingMaterialName = data["material_name"] as? String ?? ""
                    pendingSend = nil
                    push(["requestId": requestId, "stage": "disambiguate",
                          "reply": reply,
                          "message": data["message"] as? String ?? "请选择联系人",
                          "materialQuery": pendingMaterialName, "sendMode": sendMode,
                          "candidates": data["candidates"] as? [[String: Any]] ?? []])
                } else {
                    push(["requestId": requestId, "stage": "error",
                          "message": data["message"] as? String ?? "素材发送参数不完整"])
                }
            case "create_reminder":
                if st == "pending_confirm" {
                    if status == "execute" {
                        addReminderFromAgent(requestId: requestId, data: data, sourceText: text)
                    } else {
                        pendingReminder = data
                        push(["requestId": requestId, "stage": "confirmReminder", "reply": reply,
                              "title": data["title"] as? String ?? "日程提醒",
                              "datetime": data["datetime"] as? String ?? "",
                              "notes": data["notes"] as? String ?? "",
                              "pendingOnly": data["pending_only"] as? Bool ?? false])
                    }
                } else {
                    push(["requestId": requestId, "stage": "error",
                          "message": data["message"] as? String ?? "创建提醒失败"])
                }
            case "create_todo":
                if st == "pending_confirm", let items = data["items"] as? [[String: Any]] {
                    if status == "execute" {
                        addTodosFromAgent(requestId: requestId, items: items, sourceText: text)
                    } else {
                        pendingTodoItems = items
                        push(["requestId": requestId, "stage": "confirmTodo", "reply": reply, "items": items])
                    }
                } else {
                    push(["requestId": requestId, "stage": "error",
                          "message": data["message"] as? String ?? "创建待办失败"])
                }
            case "delete_reminder":
                if st == "needs_native_delete" {
                    let params = item["params"] as? [String: Any] ?? [:]
                    Task { [weak self] in
                        guard let self else { return }
                        let matches = await self.findReminderMatches(params: params)
                        await wxMainAwait {
                            guard self.activeRequestId == requestId else { return }
                            if matches.isEmpty {
                                self.push(["requestId": requestId, "stage": "reply",
                                           "reply": self.deleteMatchError ?? "没有找到匹配的待确认日程或日历事件，请补充标题或时间。"])
                            } else {
                                self.presentDeleteConfirmation(requestId: requestId, items: matches, reply: reply)
                            }
                        }
                    }
                } else {
                    push(["requestId": requestId, "stage": "error",
                          "message": data["message"] as? String ?? "查找待删除日程失败"])
                }
            default:
                break
            }
        }
        _ = pendingReadResults
    }

    private func runNativeReadQueries(requestId: String, text: String,
                                      results: [[String: Any]], reply: String) async -> [[String: Any]]? {
        var updated: [[String: Any]] = []
        for item in results {
            let tool = item["tool"] as? String ?? ""
            let st = item["status"] as? String ?? ""
            if st == "needs_native" {
                if tool == "query_schedule" {
                    let params = item["params"] as? [String: Any] ?? [:]
                    let start = params["date_start"] as? String ?? ""
                    let end = params["date_end"] as? String ?? ""
                    let (items, label) = await queryScheduleItems(dateStart: start, dateEnd: end)
                    lastScheduleItems = items
                    saveSession()
                    updated.append(["tool": tool, "status": "done",
                                    "data": ["items": items, "scope_label": label]])
                } else if tool == "query_todos" {
                    updated.append(["tool": tool, "status": "done", "data": queryTodosData()])
                }
            } else {
                updated.append(item)
            }
        }
        // 将本地查询结果回传 Python，由模型生成一句话总结
        if let sum = await Bridge.post("/api/v1/command/summarize",
                                       ["session_id": sessionId, "text": text, "results": updated], timeout: 45) {
            let summary = sum["reply"] as? String ?? ""
            if !summary.isEmpty {
                return updated.map { var copy = $0; copy["summary"] = summary; return copy }
            }
        }
        if !reply.isEmpty {
            return updated.map { var copy = $0; copy["summary"] = reply; return copy }
        }
        return updated
    }

    private func pushNativeReadResults(requestId: String, results: [[String: Any]]) {
        var lastSummary = ""
        for item in results {
            if let s = item["summary"] as? String, !s.isEmpty { lastSummary = s }
            let tool = item["tool"] as? String ?? ""
            let data = item["data"] as? [String: Any] ?? [:]
            if tool == "query_schedule" {
                push(["requestId": requestId, "stage": "schedule",
                      "reply": lastSummary,
                      "scope": data["scope_label"] as? String ?? "全部",
                      "items": data["items"] as? [[String: Any]] ?? []])
            } else if tool == "query_todos" {
                push(["requestId": requestId, "stage": "todos",
                      "reply": lastSummary,
                      "todos": data["todos"] as? [[String: Any]] ?? [],
                      "reminders": data["reminders"] as? [[String: Any]] ?? []])
            }
        }
    }

    private func addReminderFromAgent(requestId: String, data: [String: Any], sourceText: String) {
        let dt = data["datetime"] as? String ?? ""
        let title = data["title"] as? String ?? "日程提醒"
        let notes = data["notes"] as? String ?? sourceText
        let pendingOnly = data["pending_only"] as? Bool ?? false
        if pendingOnly {
            saveReminderToPendingOnly(requestId: requestId, title: title, dt: dt, notes: notes, sourceText: sourceText)
            return
        }
        push(["requestId": requestId, "stage": "progress", "message": "正在写入苹果日历「\(title)」…"])
        Task { [weak self] in
            guard let self else { return }
            do {
                var req = URLRequest(url: URL(string: ASST_BASE + "/api/calendar")!)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: [
                    "title": title, "datetime": dt, "notes": notes])
                let (d, _) = try await URLSession.shared.data(for: req)
                if let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   j["ok"] as? Bool == true {
                    let rid = String(UUID().uuidString.prefix(8).lowercased())
                    logReminder(["id": rid, "event": "written", "outcome": "written",
                                 "title": title, "datetime": dt, "talker": "command",
                                 "calendar": j["calendar"] as? String ?? ""])
                    await wxMainAwait {
                        self.workbench?.refreshDashboardData()
                        self.recordConfirmation(tool: "create_reminder", note: "已写入苹果日历「\(title)」(\(dt))")
                        self.push(["requestId": requestId, "stage": "success",
                                   "reply": "已写入苹果日历 ✓「\(title)」（\(dt)）"])
                    }
                    return
                }
                await wxMainAwait {
                    // 写入失败（如未授权日历）回退到待确认，保留重试入口
                    self.saveReminderToPendingOnly(requestId: requestId, title: title, dt: dt, notes: notes,
                                                   sourceText: sourceText,
                                                   prefix: "未能直接写入苹果日历（请检查日历权限），已暂存到待确认日程：")
                }
            } catch {
                await wxMainAwait {
                    self.saveReminderToPendingOnly(requestId: requestId, title: title, dt: dt, notes: notes,
                                                   sourceText: sourceText,
                                                   prefix: "日历写入异常（\(error.localizedDescription)），已暂存到待确认日程：")
                }
            }
        }
    }

    private func saveReminderToPendingOnly(requestId: String, title: String, dt: String,
                                           notes: String, sourceText: String, prefix: String = "已加入待确认日程：") {
        workbench?.assistantFP?.addPendingReminder(
            id: String(UUID().uuidString.prefix(8).lowercased()),
            title: title, dt: dt, notes: notes,
            talker: "command", source: sourceText)
        workbench?.refreshDashboardData()
        recordConfirmation(tool: "create_reminder", note: "已添加待确认提醒「\(title)」(\(dt))")
        push(["requestId": requestId, "stage": "success",
              "reply": "\(prefix)「\(title)」（\(dt)），可在待确认列表中重试写入日历"])
    }

    private func addTodosFromAgent(requestId: String, items: [[String: Any]], sourceText: String) {
        let todos: [TodoItem] = items.map { x in
            TodoItem(title: x["title"] as? String ?? "待办",
                     owner: x["owner"] as? String ?? "我",
                     due: x["due"] as? String ?? "未明确",
                     priority: x["priority"] as? String ?? "中",
                     source: sourceText, done: false)
        }
        guard !todos.isEmpty else { return }
        workbench?.assistantFP?.syncPendingTodos(todos, talker: "command")
        workbench?.refreshDashboardData()
        recordConfirmation(tool: "create_todo", note: "已添加 \(todos.count) 条待办")
        push(["requestId": requestId, "stage": "success",
              "reply": "已添加 \(todos.count) 条待办事项"])
    }

    func confirmAction(requestId: String) {
        guard requestId == activeRequestId else { return }
        if let items = pendingDeleteItems {
            pendingDeleteItems = nil
            Task { await performDeleteReminders(requestId: requestId, items: items) }
        } else if let data = pendingReminder {
            pendingReminder = nil
            addReminderFromAgent(requestId: requestId, data: data, sourceText: pendingSourceText)
        } else if let items = pendingTodoItems {
            pendingTodoItems = nil
            addTodosFromAgent(requestId: requestId, items: items, sourceText: pendingSourceText)
        } else if let send = pendingSend, !send.resolved.isEmpty {
            confirmSend(requestId: requestId,
                        talker: send.resolved["talker"] as? String ?? "",
                        targetName: send.resolved["target_name"] as? String ?? "",
                        isGroup: send.resolved["is_group"] as? Bool ?? false,
                        text: send.text)
        } else if let mat = pendingMaterial, !mat.resolved.isEmpty, !mat.item.isEmpty {
            confirmSendMaterial(requestId: requestId,
                                talker: mat.resolved["talker"] as? String ?? "",
                                targetName: mat.resolved["target_name"] as? String ?? "",
                                isGroup: mat.resolved["is_group"] as? Bool ?? false)
        }
    }

    func confirmDeleteSelection(requestId: String, ids: [String]) {
        guard requestId == activeRequestId, let items = pendingDeleteItems else { return }
        let wanted = Set(ids)
        let selected = items.filter { wanted.contains($0["id"] as? String ?? "") }
        guard !selected.isEmpty else { return }
        pendingDeleteItems = nil
        Task { await performDeleteReminders(requestId: requestId, items: selected) }
    }

    private func recordConfirmation(tool: String, note: String) {
        Task {
            _ = await Bridge.post("/api/v1/command/confirm",
                                  ["session_id": sessionId, "tool": tool, "data": ["note": note]], timeout: 10)
        }
    }

    // MARK: - 日程 / 日历删除（必须先展示确认卡片，由用户点击确认后才执行）
    private func presentDeleteConfirmation(requestId: String, items: [[String: Any]], reply: String = "") {
        let rid = requestId.isEmpty ? UUID().uuidString : requestId
        activeRequestId = rid
        pendingReminder = nil
        pendingTodoItems = nil
        pendingSend = nil
        pendingMaterial = nil
        pendingMaterialName = ""
        pendingDeleteItems = items
        let msg = "找到 \(items.count) 项匹配日程，请勾选要删除的项（删除后不可恢复）："
        // 删除必须经用户二次确认：不使用模型在确认前生成的「正在删除」等误导性表述
        let safeReply = items.count > 1
            ? "找到 \(items.count) 项匹配日程，AI 无法替你决定删哪一条，也不会擅自全删。请核对下方 ID，勾选后亲自点击「确认删除」。"
            : "找到 1 项匹配日程。删除不可恢复，AI 不能代为执行，请核对后在下方亲自点击「确认删除」。"
        push(["requestId": rid, "stage": "confirmDeleteReminder",
              "reply": safeReply, "message": msg, "items": items])
    }

    /// 供 Dashboard 日程卡片或指挥助手日程列表点击「删除」时调用：仅定位并弹出确认卡片，不直接删除。
    func requestDeleteSingle(requestId: String, id: String, source: String, title: String, dt: String, notes: String) {
        presentDeleteConfirmation(requestId: requestId,
                                  items: [["id": id, "source": source, "title": title, "dt": dt, "notes": notes]])
    }

    private func findReminderMatches(params: [String: Any]) async -> [[String: Any]] {
        deleteMatchError = nil
        let requestedIds = params["item_ids"] as? [String] ?? []
        if !requestedIds.isEmpty {
            var selected: [[String: Any]] = []
            var seenIds = Set<String>()
            for id in requestedIds {
                guard let item = lastScheduleItems.first(where: { ($0["id"] as? String ?? "") == id }) else {
                    deleteMatchError = "没有找到 ID 为 \(id) 的日程，请重新查询后再指定。"
                    return []
                }
                if seenIds.insert(id).inserted { selected.append(item) }
            }
            return selected
        }
        let rawIndexes = params["item_indexes"] as? [Any] ?? []
        let indexes = rawIndexes.compactMap { ($0 as? Int) ?? ($0 as? NSNumber)?.intValue }
        if !rawIndexes.isEmpty {
            guard !lastScheduleItems.isEmpty else {
                deleteMatchError = "当前会话还没有可引用的日程列表，请先查询日程，再按序号指定要删除的项。"
                return []
            }
            var selected: [[String: Any]] = []
            var seenIndexes = Set<Int>()
            for index in indexes {
                guard index >= 1, index <= lastScheduleItems.count else {
                    deleteMatchError = "最近一次日程列表里没有第 \(index) 项，请重新查询后再指定。"
                    return []
                }
                if seenIndexes.insert(index).inserted {
                    selected.append(lastScheduleItems[index - 1])
                }
            }
            if selected.isEmpty {
                deleteMatchError = "请明确要删除的日程序号。"
            }
            return selected
        }

        let q = (params["target_query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let exactDt = (params["datetime"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        let rangeStart = df.date(from: params["date_start"] as? String ?? "")
            ?? cal.date(byAdding: .day, value: -30, to: today)!
        let rangeEnd = df.date(from: params["date_end"] as? String ?? "")
            ?? cal.date(byAdding: .day, value: 30, to: today)!

        func match(_ title: String, _ dt: String) -> Bool {
            if !q.isEmpty, !title.localizedCaseInsensitiveContains(q) { return false }
            if !exactDt.isEmpty, !dt.hasPrefix(exactDt) { return false }
            let d = df.date(from: String(dt.prefix(10)))
            if let d, (d < rangeStart || d >= rangeEnd) { return false }
            return true
        }

        var out: [[String: Any]] = []
        var seenCalendar = Set<String>()
        if let fp = workbench?.assistantFP {
            for it in fp.pendingItems where it.kind == "reminder" && match(it.title, it.dt) {
                var row: [String: Any] = ["id": it.id, "source": "pending", "title": it.title,
                                          "dt": it.dt, "notes": it.notes]
                if !it.talkerName.isEmpty { row["origin"] = it.talkerName }
                out.append(row)
            }
        }
        if let data = try? Data(contentsOf: REMINDER_LOG),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for r in list where (r["outcome"] as? String) == "written" {
                let title = r["title"] as? String ?? ""
                let dt = r["datetime"] as? String ?? ""
                let key = "\(dt)|\(title)"
                if match(title, dt), seenCalendar.insert(key).inserted {
                    let calendar = r["calendar"] as? String ?? ""
                    out.append(["id": r["id"] as? String ?? "", "source": "written",
                                "title": title, "dt": dt,
                                "notes": calendar.isEmpty ? "苹果日历" : calendar])
                }
            }
        }
        let sysEvents = await Self.fetchSystemCalendarEvents(start: rangeStart, end: rangeEnd)
        for ev in sysEvents {
            let title = ev["title"] as? String ?? ""
            let dt = ev["dt"] as? String ?? ""
            if match(title, dt), seenCalendar.insert("\(dt)|\(title)").inserted {
                var row: [String: Any] = ["id": ev["id"] as? String ?? "", "source": "system", "title": title, "dt": dt,
                                          "notes": ev["notes"] as? String ?? "苹果日历"]
                if let uid = ev["event_uid"] as? String { row["event_uid"] = uid }
                out.append(row)
            }
        }
        out.sort { ($0["dt"] as? String ?? "") < ($1["dt"] as? String ?? "") }
        return Array(out.prefix(10))
    }

    func performDeleteReminders(requestId: String, items: [[String: Any]]) async {
        var deleted: [String] = []
        var failed: [String] = []
        for it in items {
            let title = it["title"] as? String ?? ""
            let dt = it["dt"] as? String ?? ""
            let source = it["source"] as? String ?? ""
            let id = it["id"] as? String ?? ""
            if source == "pending" {
                workbench?.assistantFP?.deletePendingReminder(id: id, title: title, dt: dt)
                if !id.isEmpty { deleteReminderLog(id: String(id.dropFirst(4))) }
                deleted.append("待确认日程「\(title)」")
            } else {
                var eventUID = it["event_uid"] as? String ?? ""
                if eventUID.isEmpty, source == "system", id.hasPrefix("system:") {
                    eventUID = String(id.dropFirst(7))
                }
                let calResult = await Self.deleteSystemCalendarEvent(title: title, dt: dt, eventUID: eventUID)
                if calResult.deleted || calResult.notFound {
                    if source == "written", !id.isEmpty { deleteReminderLog(id: id) }
                    deleted.append("日历日程「\(title)」（\(dt)）")
                } else {
                    failed.append("「\(title)」：\(calResult.error)")
                }
            }
        }
        workbench?.refreshDashboardData()
        if !deleted.isEmpty {
            recordConfirmation(tool: "delete_reminder", note: "已删除 \(deleted.count) 项日程")
        }
        let msg: String
        if failed.isEmpty {
            msg = "已删除 \(deleted.count) 项日程：\(deleted.joined(separator: "、"))"
        } else {
            msg = "已删除 \(deleted.count) 项；\(failed.count) 项删除失败（\(failed.joined(separator: "；"))），请检查日历自动化权限"
        }
        push(["requestId": requestId, "stage": failed.isEmpty ? "success" : "error", "reply": msg])
    }

    private static func deleteSystemCalendarEvent(title: String, dt: String, eventUID: String = "") async -> (deleted: Bool, notFound: Bool, error: String) {
        let filter: String
        let timeCheck: String
        if !eventUID.isEmpty {
            let escUID = eventUID.replacingOccurrences(of: "\\", with: "\\\\")
                                 .replacingOccurrences(of: "\"", with: "\\\"")
            filter = "uid is \"\(escUID)\""
            timeCheck = "true"
        } else {
            guard dt.count >= 16 else { return (false, false, "时间格式不完整") }
            let hh = String(dt.dropFirst(11).prefix(2))
            let mm = String(dt.suffix(2))
            let escTitle = title.replacingOccurrences(of: "\\", with: "\\\\")
                                .replacingOccurrences(of: "\"", with: "\\\"")
            filter = "summary is \"\(escTitle)\" and start date >= sDate and start date < eDate"
            timeCheck = "hours of (start date of ev) is \(Int(hh) ?? 0) and minutes of (start date of ev) is \(Int(mm) ?? 0)"
        }
        let script = """
        set sDate to date "\(String(dt.prefix(10))) 00:00:00"
        set eDate to sDate + 86400
        set hitCount to 0
        tell application "Calendar"
          repeat with c in calendars
            try
              set evs to (every event of c whose \(filter))
              repeat with ev in evs
                if \(timeCheck) then
                  delete ev
                  set hitCount to hitCount + 1
                end if
              end repeat
            end try
          end repeat
        end tell
        return hitCount
        """
        return await Task.detached {
            let p = Process()
            let pipe = Pipe()
            let errPipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardOutput = pipe
            p.standardError = errPipe
            do { try p.run() } catch { return (false, false, error.localizedDescription) }
            let deadline = Date().addingTimeInterval(8)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            if p.isRunning { p.terminate(); return (false, false, "操作超时") }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
            if p.terminationStatus != 0 {
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "日历访问失败"
                return (false, false, err.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let n = Int(out) ?? 0
            return (n > 0, n == 0, n == 0 ? "日历中未找到该事件" : "")
        }.value
    }

    private func presentMessages(requestId: String, res: [String: Any], reply: String = "") {
        guard res["ok"] as? Bool == true else {
            push(["requestId": requestId, "stage": "error",
                  "message": res["message"] as? String ?? "读取聊天记录失败"])
            return
        }
        let msgs = res["messages"] as? [[String: Any]] ?? []
        push(["requestId": requestId, "stage": "messages",
              "reply": reply,
              "targetName": res["target_name"] as? String ?? "",
              "keyword": res["keyword"] as? String ?? "",
              "total": msgs.count,
              "messages": msgs])
    }

    private func fetchMessages(requestId: String, contact: [String: Any], extra: [String: Any]) {
        var body = extra
        body["talker"] = contact["talker"] as? String ?? ""
        body["target_name"] = contact["target_name"] as? String ?? ""
        body["is_group"] = contact["is_group"] as? Bool ?? false
        push(["requestId": requestId, "stage": "parsing"])
        Task { [weak self] in
            let res = await Bridge.post("/api/v1/command/messages", body, timeout: 30)
            await wxMainAwait {
                guard let self, self.activeRequestId == requestId else { return }
                self.presentMessages(requestId: requestId, res: res ?? [:])
            }
        }
    }

    /// 按模型给出的 YYYY-MM-DD 范围聚合「待确认日程 + 已写入日历记录 + macOS 系统日历事件」
    private func queryScheduleItems(dateStart: String, dateEnd: String) async -> ([[String: Any]], String) {
        var out: [[String: Any]] = []
        var calendarSeen = Set<String>()
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        let rangeStart = df.date(from: dateStart) ?? todayStart
        let rangeEnd = df.date(from: dateEnd) ?? (cal.date(byAdding: .day, value: 30, to: rangeStart) ?? .distantFuture)
        let label = dateStart.isEmpty ? "近期" : "\(dateStart) 至 \(dateEnd.isEmpty ? "近期" : dateEnd)"

        df.dateFormat = "yyyy-MM-dd HH:mm"
        if let fp = workbench?.assistantFP {
            for it in fp.pendingItems where it.kind == "reminder" {
                let d = df.date(from: it.dt)
                if let d, (d < rangeStart || d >= rangeEnd) { continue }
                var row: [String: Any] = ["id": it.id, "source": "pending", "title": it.title,
                                          "dt": it.dt, "status": "待确认", "notes": it.notes,
                                          "sortKey": it.dt]
                if !it.talkerName.isEmpty { row["origin"] = it.talkerName }
                out.append(row)
            }
        }
        if let data = try? Data(contentsOf: REMINDER_LOG),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for r in list where (r["outcome"] as? String) == "written" {
                let title = r["title"] as? String ?? "日程提醒"
                let dt = r["datetime"] as? String ?? ""
                let d = df.date(from: dt)
                if let d, (d < rangeStart || d >= rangeEnd) { continue }
                guard calendarSeen.insert("\(dt)|\(title)").inserted else { continue }
                let calendar = r["calendar"] as? String ?? ""
                out.append(["id": r["id"] as? String ?? "", "source": "written", "title": title, "dt": dt,
                            "status": "已写入日历", "notes": calendar, "sortKey": dt])
            }
        }
        let sysEvents = await Self.fetchSystemCalendarEvents(start: rangeStart, end: rangeEnd)
        // 同一日历事件同时有系统事件和 written 记录时合并；待确认项与系统日历项来源不同，分别展示。
        for var ev in sysEvents {
            let key = "\(ev["dt"] ?? "")|\(ev["title"] ?? "")"
            if calendarSeen.insert(key).inserted {
                ev["source"] = "system"
                out.append(ev)
            }
        }
        out.sort { ($0["sortKey"] as? String ?? "") < ($1["sortKey"] as? String ?? "") }
        var limited = Array(out.prefix(30))
        for index in limited.indices {
            limited[index]["index"] = index + 1
        }
        return (limited, label)
    }

    private static func fetchSystemCalendarEvents(start: Date, end: Date) async -> [[String: Any]] {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        let script = """
        set sDate to date "\(f.string(from: start)) 00:00:00"
        set eDate to date "\(f.string(from: end)) 00:00:00"
        set output to ""
        tell application "Calendar"
          repeat with c in calendars
            try
              set evs to (every event of c whose start date >= sDate and start date < eDate)
              repeat with ev in evs
                set output to output & (summary of ev) & "\\t" & (start date of ev as string) & "\\t" & (name of c) & "\\t" & (uid of ev) & "\\n"
              end repeat
            end try
          end repeat
        end tell
        return output
        """
        return await Task.detached {
            let p = Process()
            let pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return [] }
            let deadline = Date().addingTimeInterval(5)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            if p.isRunning { p.terminate(); return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let raw = String(data: data, encoding: .utf8) ?? ""
            var res: [[String: Any]] = []
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd HH:mm"
            let zhFmt = DateFormatter()
            zhFmt.locale = Locale(identifier: "zh_CN")
            zhFmt.dateFormat = "yyyy年M月d日 星期E HH:mm:ss"
            let enFmt = DateFormatter()
            enFmt.locale = Locale(identifier: "en_US_POSIX")
            enFmt.dateFormat = "MMMM d, yyyy 'at' h:mm:ss a"
            for line in raw.split(separator: "\n") {
                let parts = line.split(separator: "\t").map(String.init)
                guard parts.count >= 2 else { continue }
                let dateStr = parts[1].trimmingCharacters(in: .whitespaces)
                let parsed = df.date(from: String(dateStr.prefix(16)))
                    ?? zhFmt.date(from: dateStr)
                    ?? enFmt.date(from: dateStr)
                guard let d = parsed else { continue }
                let uid = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let dt = df.string(from: d)
                res.append(["id": uid.isEmpty ? "system:\(dt)|\(parts[0])" : "system:\(uid)",
                            "event_uid": uid, "title": parts[0], "dt": dt,
                            "status": "系统日历", "notes": parts.count > 2 ? parts[2] : "",
                            "sortKey": dt])
            }
            return res
        }.value
    }

    private func queryTodosData() -> [String: Any] {
        var todos: [[String: Any]] = []
        var reminders: [[String: Any]] = []
        if let fp = workbench?.assistantFP {
            for it in fp.pendingItems.sorted(by: { $0.createdAt > $1.createdAt }) {
                if it.kind == "todo" {
                    todos.append(["title": it.title, "due": it.due.isEmpty ? "未明确" : it.due,
                                  "owner": it.owner.isEmpty ? "我" : it.owner,
                                  "source": it.talkerName])
                } else if it.kind == "reminder" {
                    reminders.append(["title": it.title, "dt": it.dt, "notes": it.notes])
                }
            }
        }
        return ["todos": todos, "reminders": reminders]
    }

    func resolveContact(requestId: String, talker: String, targetName: String, isGroup: Bool) {
        guard requestId == activeRequestId else { return }
        let resolved: [String: Any] = ["talker": talker, "target_name": targetName, "is_group": isGroup]
        if let extra = pendingMsgQuery {
            pendingMsgQuery = nil
            fetchMessages(requestId: requestId, contact: resolved, extra: extra)
            return
        }
        let text = pendingSend?.text ?? ""
        pendingSend = nil
        if !pendingMaterialName.isEmpty {
            let (matched, candidates) = MaterialStore.shared.resolve(query: pendingMaterialName)
            pendingMaterialName = ""
            if let matched {
                presentMaterialDraftOrSend(requestId: requestId, resolved: resolved, item: matched)
            } else if !candidates.isEmpty {
                push(["requestId": requestId, "stage": "materialPick",
                      "message": "素材名称不唯一，请选择要发送的素材",
                      "candidates": candidates.map { [
                          "id": $0.id, "name": $0.name, "original_name": $0.originalName,
                          "kind": $0.kind, "size": $0.size, "size_text": $0.sizeText,
                      ] }])
            } else {
                push(["requestId": requestId, "stage": "error", "message": "素材库中找不到匹配的素材"])
            }
            return
        }
        presentDraftOrSend(requestId: requestId, resolved: resolved, text: text)
    }

    func resolveMaterial(requestId: String, materialId: String) {
        guard requestId == activeRequestId, let item = MaterialStore.shared.item(id: materialId) else { return }
        if let mat = pendingMaterial, !mat.resolved.isEmpty {
            pendingMaterial = nil
            presentMaterialDraftOrSend(requestId: requestId, resolved: mat.resolved, item: item)
        } else if let send = pendingSend, !send.resolved.isEmpty {
            let r = send.resolved; pendingSend = nil
            presentMaterialDraftOrSend(requestId: requestId, resolved: r, item: item)
        }
    }

    private func presentMaterialDraftOrSend(requestId: String, resolved: [String: Any], item: MaterialItem) {
        let dict: [String: Any] = [
            "id": item.id, "name": item.name, "original_name": item.originalName,
            "kind": item.kind, "size": item.size, "size_text": item.sizeText,
        ]
        if sendMode == "auto" {
            performMaterialSend(requestId: requestId, resolved: resolved, item: dict, auto: true)
        } else {
            pendingMaterial = (resolved: resolved, item: dict)
            push(["requestId": requestId, "stage": "materialDraft",
                  "talker": resolved["talker"] as? String ?? "",
                  "targetName": resolved["target_name"] as? String ?? "",
                  "isGroup": resolved["is_group"] as? Bool ?? false,
                  "material": dict, "sendMode": sendMode])
        }
    }

    func confirmSendMaterial(requestId: String, talker: String, targetName: String, isGroup: Bool) {
        guard requestId == activeRequestId else { return }
        if let mat = pendingMaterial, !mat.resolved.isEmpty {
            performMaterialSend(requestId: requestId, resolved: mat.resolved, item: mat.item, auto: sendMode == "auto")
        } else {
            performMaterialSend(requestId: requestId,
                                resolved: ["talker": talker, "target_name": targetName, "is_group": isGroup],
                                item: [:], auto: sendMode == "auto")
        }
    }

    private func performMaterialSend(requestId: String, resolved: [String: Any], item: [String: Any], auto: Bool) {
        let talker = resolved["talker"] as? String ?? ""
        let targetName = resolved["target_name"] as? String ?? ""
        let isGroup = resolved["is_group"] as? Bool ?? false
        let matId = item["id"] as? String ?? pendingMaterial?.item["id"] as? String ?? ""
        guard let material = MaterialStore.shared.item(id: matId) else {
            push(["requestId": requestId, "stage": "error", "message": "素材不存在或已被移除，请重新导入"])
            return
        }
        let displayItem = item.isEmpty ? [
            "id": material.id, "name": material.name, "original_name": material.originalName,
            "kind": material.kind, "size": material.size, "size_text": material.sizeText,
        ] : item
        push(["requestId": requestId, "stage": "sending",
              "targetName": targetName, "material": displayItem])
        Task {
            ActivityCenter.shared.upsert(id: "sender", kind: "wechat",
                                         title: "正在操作微信 · 发送素材「\(material.name)」至「\(targetName)」", talker: talker)
            _ = WeChatSender.ensurePermissions(prompt: true)
            let mode: SendMode = auto ? .auto : .dryRun
            let (status, note) = await WeChatSender.shared.sendMaterial(item: material, to: targetName, talker: talker, mode: mode, isGroup: isGroup)
            await wxMainAwait { [weak self] in
                guard let self, self.activeRequestId == requestId else { return }
                ActivityCenter.shared.finish(id: "sender")
                if status == "cancelled" {
                    self.push(["requestId": requestId, "stage": "reply", "reply": "已手动停止操作，素材未发送"])
                    self.workbench?.showDashboardToast("已手动停止，素材未发送")
                } else if status == "failed" || status == "uncertain" {
                    self.push(["requestId": requestId, "stage": "sendFailed",
                               "talker": talker, "targetName": targetName, "isGroup": isGroup,
                               "material": displayItem, "sendMode": self.sendMode, "uncertain": status == "uncertain",
                               "reply": note, "message": note])
                    self.workbench?.showDashboardToast(status == "uncertain" ? "发送结果待确认：请先到微信核对，避免重复发送" : "发送未完成：\(note)")
                } else {
                    self.pendingMaterial = nil
                    self.push(["requestId": requestId, "stage": "success",
                               "targetName": targetName, "reply": note, "message": note])
                    self.workbench?.showDashboardToast(note)
                    self.recordConfirmation(tool: "send_material", note: "给 \(targetName) 发送素材 \(material.name)：\(note)")
                }
            }
        }
    }

    private func presentDraftOrSend(requestId: String, resolved: [String: Any], text: String) {
        if sendMode == "auto" {
            performSend(requestId: requestId, resolved: resolved, text: text, auto: true)
        } else {
            push(["requestId": requestId, "stage": "draft",
                  "talker": resolved["talker"] as? String ?? "",
                  "targetName": resolved["target_name"] as? String ?? "",
                  "isGroup": resolved["is_group"] as? Bool ?? false,
                  "text": text, "sendMode": sendMode])
        }
    }

    func confirmSend(requestId: String, talker: String, targetName: String, isGroup: Bool, text: String) {
        guard requestId == activeRequestId else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            push(["requestId": requestId, "stage": "error", "message": "发送内容不能为空"])
            return
        }
        performSend(requestId: requestId,
                    resolved: ["talker": talker, "target_name": targetName, "is_group": isGroup],
                    text: clean, auto: sendMode == "auto")
    }

    private func performSend(requestId: String, resolved: [String: Any], text: String, auto: Bool) {
        let talker = resolved["talker"] as? String ?? ""
        let targetName = resolved["target_name"] as? String ?? ""
        let isGroup = resolved["is_group"] as? Bool ?? false
        push(["requestId": requestId, "stage": "sending",
              "targetName": targetName, "text": text])
        Task {
            ActivityCenter.shared.upsert(id: "sender", kind: "wechat",
                                         title: "正在操作微信 · 回复「\(targetName)」", talker: talker)
            _ = WeChatSender.ensurePermissions(prompt: true)
            let mode: SendMode = auto ? .auto : .dryRun
            let (status, note) = await WeChatSender.shared.send(text: text, to: targetName, talker: talker, mode: mode, isGroup: isGroup)
            await wxMainAwait { [weak self] in
                guard let self, self.activeRequestId == requestId else { return }
                ActivityCenter.shared.finish(id: "sender")
                if status == "cancelled" {
                    self.push(["requestId": requestId, "stage": "reply", "reply": "已手动停止操作，消息未发送"])
                    self.workbench?.showDashboardToast("已手动停止，消息未发送")
                } else if status == "failed" || status == "uncertain" {
                    // 失败或结果未知时保留发送上下文；uncertain 禁止直接重发，需用户到微信核对后二次确认
                    self.push(["requestId": requestId, "stage": "sendFailed",
                               "talker": talker, "targetName": targetName, "isGroup": isGroup,
                               "text": text, "sendMode": self.sendMode, "uncertain": status == "uncertain",
                               "reply": note, "message": note])
                    self.workbench?.showDashboardToast(status == "uncertain" ? "发送结果待确认：请先到微信核对，避免重复发送" : "发送未完成：\(note)")
                } else {
                    self.pendingSend = nil
                    self.push(["requestId": requestId, "stage": "success",
                               "targetName": targetName, "reply": note, "message": note])
                    self.workbench?.showDashboardToast(note)
                    self.recordConfirmation(tool: "send_message", note: "给 \(targetName) 发消息：\(note)")
                }
            }
        }
    }

    func cancel(requestId: String) {
        pendingDeleteItems = nil
        pendingReminder = nil
        pendingTodoItems = nil
        pendingSend = nil
        pendingMaterial = nil
        pendingMaterialName = ""
        if requestId == activeRequestId { activeRequestId = UUID().uuidString }
        push(["requestId": requestId, "stage": "idle"])
    }

    private func push(_ payload: [String: Any]) {
        if let stage = payload["stage"] as? String {
            if stage != "parsing" && stage != "progress" {
                ActivityCenter.shared.finish(id: "command")
            }
        }
        if let stage = payload["stage"] as? String, sessionDisplayStages.contains(stage) {
            loadSessionIfNeeded()
            historyTurns.append(["role": "assistant", "stage": stage, "payload": payload])
            if historyTurns.count > sessionMaxTurns { historyTurns.removeFirst(historyTurns.count - sessionMaxTurns) }
            saveSession()
        }
        workbench?.updateCommandState(payload)
    }
}

// ---------- 本地 Whisper 语音输入 + 全局快捷键 ----------
@MainActor
final class VoiceInputManager {
    enum State { case idle, recording, transcribing }

    private(set) var state: State = .idle
    var onState: ((state: State, extra: [String: Any]?)) -> Void = { _ in }
    var autoExecute = false
    var modelName = "ggml-small.bin"

    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private let sampleLock = NSLock()
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    func toggle() {
        switch state {
        case .idle: start()
        case .recording: stopAndTranscribe()
        case .transcribing: break
        }
    }

    func beginRecording() { if state == .idle { start() } }
    func finishRecording() { if state == .recording { stopAndTranscribe() } }

    func cancel() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        sampleLock.withLock { samples.removeAll() }
        setState(.idle)
    }

    private func setState(_ s: State, _ extra: [String: Any]? = nil) {
        state = s
        onState((s, extra))
    }

    /// OhMyVoice 心跳状态查询（localhost，~ms 级；查不到/超时视为离线，放行旧行为）
    private static func omvListening() -> Bool {
        guard let url = URL(string: ASST_BASE + "/api/voice/presence") else { return false }
        let sem = DispatchSemaphore(value: 0)
        var on = false
        var answered = false
        URLSession.shared.dataTask(with: url) { data, _, _ in
            if let data,
               let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                on = j["on"] as? Bool ?? false
            }
            answered = true
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 0.5)
        return answered && on
    }

    private func start() {
        Task {
            // OhMyVoice 常听在线时停用听筒（双路同听会把同一句话送两次指令通道）。
            // 查询走本地服务心跳状态，失败（服务未起）放行旧行为
            if Self.omvListening() {
                setState(.idle, ["error": "OhMyVoice 常听中，直接说话即可，无需按听筒"])
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else {
                setState(.idle, ["error": "未获得麦克风权限，请在 系统设置 → 隐私与安全性 → 麦克风 中允许 OhMyWx"])
                return
            }
            guard findWhisperCLI() != nil, findModel() != nil else {
                setState(.idle, ["error": "未找到本地 whisper-cli 或模型（支持 /opt/homebrew/bin/whisper-cli 与 ~/.cache/whisper/ggml-small.bin）"])
                return
            }
            let eng = AVAudioEngine()
            let input = eng.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0, let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
                setState(.idle, ["error": "无法初始化麦克风音频格式"])
                return
            }
            sampleLock.withLock { samples.removeAll() }
            let ratio = 16000.0 / hwFormat.sampleRate
            input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buf, _ in
                guard let self else { return }
                let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 64)
                guard let out = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: cap) else { return }
                var err: NSError?
                var consumed = false
                converter.convert(to: out, error: &err) { _, status in
                    if consumed { status.pointee = .noDataNow; return nil }
                    consumed = true
                    status.pointee = .haveData
                    return buf
                }
                guard err == nil, out.frameLength > 0, let ch = out.floatChannelData?[0] else { return }
                let slice = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
                self.sampleLock.withLock { self.samples.append(contentsOf: slice) }
            }
            do {
                try eng.start()
                engine = eng
                setState(.recording)
                dbg("VoiceInputManager recording started (hw=\(hwFormat.sampleRate)Hz)")
            } catch {
                input.removeTap(onBus: 0)
                setState(.idle, ["error": "麦克风启动失败：\(error.localizedDescription)"])
            }
        }
    }

    private func stopAndTranscribe() {
        let eng = engine
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
        engine = nil
        let pcm: [Float] = sampleLock.withLock { let s = samples; samples.removeAll(); return s }
        let seconds = Double(pcm.count) / 16000.0
        guard seconds >= 0.4 else {
            setState(.idle, ["error": "说话时间太短，请按住说话或点击开始后再说"])
            return
        }
        setState(.transcribing)
        let wav = makeWAV(pcm)
        let model = modelName
        let peak = pcm.map { abs($0) }.max() ?? 0
        let rms = sqrt(pcm.reduce(0) { $0 + $1 * $1 } / Float(max(1, pcm.count)))
        dbg(String(format: "VoiceInputManager recorded %.2fs, peak=%.4f rms=%.4f", seconds, peak, rms))
        Task.detached {
            let text = await Self.runWhisper(wav: wav, modelName: model)
            await wxMainAwait { [weak self] in
                guard let self, self.state == .transcribing else { return }
                self.setState(.idle)
                if let text, !text.isEmpty {
                    let auto = self.autoExecute
                    self.onState((.idle, ["recognized": text, "autoExecute": auto]))
                } else {
                    self.onState((.idle, ["error": "没听清内容，请靠近麦克风再说一次"]))
                }
            }
        }
    }

    private static func runWhisper(wav: Data, modelName: String) async -> String? {
        guard let cli = findWhisperCLI(), let model = findModel(named: modelName) else {
            dbg("VoiceInputManager missing whisper-cli or model \(modelName)")
            return nil
        }
        // whisper.cpp 1.9.5 的 `-f -`（stdin 模式）会被误判为 --output-file 而不执行推理，改为写临时 WAV 文件识别
        let tmpWav = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ohmywx-voice-\(UUID().uuidString).wav")
        do {
            try wav.write(to: tmpWav, options: .atomic)
        } catch {
            dbg("VoiceInputManager failed to write temp wav: \(error.localizedDescription)")
            return nil
        }
        return await withCheckedContinuation { cont in
            let p = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            p.executableURL = cli
            p.arguments = ["-m", model.path, "-f", tmpWav.path, "-l", "zh", "-nt", "-np",
                           "--prompt", "以下是简体中文普通话的微信助手指令，一律使用简体汉字，包含人名、群名、日程提醒和待办。"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = stdoutPipe
            p.standardError = stderrPipe
            do {
                try p.run()
            } catch {
                dbg("VoiceInputManager failed to launch whisper-cli: \(error.localizedDescription)")
                moveToTrash(tmpWav)
                cont.resume(returning: nil)
                return
            }
            DispatchQueue.global().async {
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                moveToTrash(tmpWav)
                let raw = String(data: outData, encoding: .utf8) ?? ""
                let errText = String(data: errData, encoding: .utf8) ?? ""
                let lines = raw.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let joined = lines.joined(separator: " ")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \n\r。，,.!！?？~～"))
                dbg("VoiceInputManager whisper exit=\(p.terminationStatus) text=\(joined) err=\(errText.suffix(200))")
                // 过滤 Whisper 对静音/噪声的常见幻觉
                let hallucinations = ["字幕", "谢谢观看", "订阅", "请不吝点赞", "MBC", "大家好我是"]
                if p.terminationStatus != 0 || joined.isEmpty || hallucinations.contains(where: { joined.contains($0) && joined.count < 20 }) {
                    cont.resume(returning: nil)
                } else {
                    // Whisper 中文模型偶发输出繁体字（如「日曆」），用系统 ICU 统一转为简体
                    let simplified = NSMutableString(string: joined)
                    CFStringTransform(simplified, nil, "Traditional-Simplified" as CFString, false)
                    cont.resume(returning: simplified as String)
                }
            }
        }
    }

    private func makeWAV(_ samples: [Float]) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + dataSize); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(16000); u32(32000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(dataSize)
        for s in samples {
            let v = Int16(max(-1.0, min(1.0, s)) * 32767.0)
            u16(UInt16(bitPattern: v))
        }
        return d
    }

    private func findWhisperCLI() -> URL? { Self.findWhisperCLI() }
    static func findWhisperCLI() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Application Support/OhMyWx/bin/whisper-cli"),
            URL(fileURLWithPath: "/opt/homebrew/bin/whisper-cli"),
            URL(fileURLWithPath: "/usr/local/bin/whisper-cli"),
            Bundle.main.resourceURL?.appendingPathComponent("bin/whisper-cli"),
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private func findModel(named name: String? = nil) -> URL? { Self.findModel(named: name ?? modelName) }
    static func findModel(named name: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Application Support/OhMyWx/models/whisper/\(name)"),
            home.appendingPathComponent(".cache/whisper/\(name)"),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// 扫描本地已安装的 ggml-*.bin 模型（供设置页状态检测与切换）
    static func installedModels() -> [(name: String, sizeMB: Int, path: String)] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dirs = [
            home.appendingPathComponent("Library/Application Support/OhMyWx/models/whisper", isDirectory: true),
            home.appendingPathComponent(".cache/whisper", isDirectory: true),
        ]
        var seen = Set<String>()
        var out: [(name: String, sizeMB: Int, path: String)] = []
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for f in files where f.lastPathComponent.hasPrefix("ggml-") && f.pathExtension == "bin" {
                let name = f.lastPathComponent
                guard !seen.contains(name) else { continue }
                seen.insert(name)
                let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                out.append((name: name, sizeMB: size / 1_048_576, path: f.path))
            }
        }
        return out.sorted { $0.name < $1.name }
    }
}

/// 可序列化的 1~2 键全局快捷键（支持普通键、通用/左右修饰键、双键组合）
struct HotKeyShortcut {
    let rawValue: String
    private let tokenKeyCodes: [Set<UInt16>]

    init(rawValue: String) {
        let cleaned = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = cleaned.split(separator: "+").map(String.init).filter { !$0.isEmpty }
        let valid = parts.filter { Self.codes(for: $0) != nil }.prefix(2)
        self.rawValue = valid.isEmpty ? "option+space" : valid.joined(separator: "+")
        self.tokenKeyCodes = (valid.isEmpty ? ["option", "space"] : valid).compactMap { Self.codes(for: $0) }
    }

    func matches(_ pressed: Set<UInt16>) -> Bool {
        guard !tokenKeyCodes.isEmpty, pressed.count == tokenKeyCodes.count else { return false }
        return tokenKeyCodes.allSatisfy { !pressed.intersection($0).isEmpty }
    }

    var displayName: String {
        tokenKeyCodes.isEmpty ? "Option + Space" : tokenKeyCodes.map { Self.name(forCodes: $0) }.joined(separator: " + ")
    }

    /// 从一次完整的按键按下/松开集合生成配置字符串；非法（>2 键或裸普通键）返回 nil
    static func from(pressed: Set<UInt16>) -> HotKeyShortcut? {
        guard !pressed.isEmpty, pressed.count <= 2 else { return nil }
        let sorted = pressed.sorted()
        let modifierSet: Set<UInt16> = [55, 54, 58, 61, 59, 62, 56, 60, 63]
        if sorted.count == 1 {
            let kc = sorted[0]
            if !modifierSet.contains(kc), !functionKeyNames.keys.contains(kc) { return nil }
        }
        // 若用户只按了某一侧修饰键，组合键中归一化为通用修饰键（左右都能触发）；单按修饰键则保留左右精确匹配
        let tokens = sorted.map { kc -> String in
            if sorted.count > 1 {
                switch kc {
                case 55, 54: return "cmd"
                case 58, 61: return "option"
                case 59, 62: return "ctrl"
                case 56, 60: return "shift"
                default: break
                }
            }
            return keyNames[kc] ?? "k\(kc)"
        }
        return HotKeyShortcut(rawValue: tokens.joined(separator: "+"))
    }

    private static func codes(for token: String) -> Set<UInt16>? {
        switch token {
        case "cmd", "command": return [55, 54]
        case "option", "opt", "alt": return [58, 61]
        case "ctrl", "control": return [59, 62]
        case "shift": return [56, 60]
        case "left_cmd", "left_command": return [55]
        case "right_cmd", "right_command": return [54]
        case "left_option", "left_opt", "left_alt": return [58]
        case "right_option", "right_opt", "right_alt": return [61]
        case "left_ctrl", "left_control": return [59]
        case "right_ctrl", "right_control": return [62]
        case "left_shift": return [56]
        case "right_shift": return [60]
        case "fn", "function": return [63]
        default:
            if let kc = nameToKey[token] { return [kc] }
            if token.hasPrefix("k"), let kc = UInt16(token.dropFirst()) { return [kc] }
            return nil
        }
    }

    private static func name(forCodes codes: Set<UInt16>) -> String {
        let first = codes.min() ?? 0
        if codes.count == 1, let exact = modifierDisplayNames[first] { return exact }
        switch first {
        case 55, 54: return "⌘ Command"
        case 58, 61: return "⌥ Option"
        case 59, 62: return "⌃ Control"
        case 56, 60: return "⇧ Shift"
        case 63: return "Fn"
        default: return keyNames[first] ?? "键 \(first)"
        }
    }

    private static let modifierDisplayNames: [UInt16: String] = [
        55: "左 ⌘", 54: "右 ⌘", 58: "左 ⌥ Option", 61: "右 ⌥ Option",
        59: "左 ⌃ Control", 62: "右 ⌃ Control", 56: "左 ⇧ Shift", 60: "右 ⇧ Shift", 63: "Fn",
    ]

    private static let functionKeyNames: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        53: "Esc", 48: "Tab", 36: "Return", 51: "Delete", 117: "Forward Delete",
        123: "←", 124: "→", 125: "↓", 126: "↑",
    ]

    private static let keyNames: [UInt16: String] = {
        var m = functionKeyNames
        m.merge(modifierDisplayNames) { $1 }
        let letters = "abcdefghijklmnopqrstuvwxyz"
        let letterCodes: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        for (i, ch) in letters.enumerated() { m[letterCodes[i]] = String(ch).uppercased() }
        let digits = "0123456789"
        let digitCodes: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (i, ch) in digits.enumerated() { m[digitCodes[i]] = String(ch) }
        m[49] = "Space"
        m[27] = "-"; m[24] = "="; m[33] = "["; m[30] = "]"; m[42] = "\\"
        m[41] = ";"; m[39] = "'"; m[43] = ","; m[47] = "."; m[44] = "/"; m[50] = "`"
        m[67] = "小键盘 +"; m[69] = "小键盘 +"; m[75] = "小键盘 /"; m[78] = "小键盘 -"
        return m
    }()

    private static let nameToKey: [String: UInt16] = {
        var rev: [String: UInt16] = [:]
        for (kc, name) in keyNames {
            let lower = name.lowercased()
            if rev[lower] == nil { rev[lower] = kc }
            if lower.hasPrefix("左 ") || lower.hasPrefix("右 ") {
                rev[lower.replacingOccurrences(of: " ", with: "_")] = kc
            }
        }
        rev["space"] = 49; rev["return"] = 36; rev["enter"] = 36; rev["esc"] = 53; rev["tab"] = 48
        rev["option"] = 58; rev["cmd"] = 55; rev["command"] = 55; rev["ctrl"] = 59; rev["shift"] = 56
        rev["right_option"] = 61; rev["right_opt"] = 61; rev["left_option"] = 58; rev["left_opt"] = 58
        return rev
    }()
}

/// 基于 CGEventTap 的全局语音热键：支持单键（功能键/修饰键）与最多双键组合，并拦截系统默认行为（如 Option+Space 字符检视器）。
final class GlobalHotKey {
    static let shared = GlobalHotKey()
    private var eventTap: CFMachPort?
    private let lock = NSLock()
    private var pressedKeys = Set<UInt16>()
    private var hasTriggered = false
    private(set) var shortcut = HotKeyShortcut(rawValue: "option+space")
    var onTrigger: (() -> Void)?

    func register() {
        guard eventTap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userInfo).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }, userInfo: selfPtr) else {
            dbg("GlobalHotKey CGEvent.tapCreate failed (需要辅助功能权限)")
            return
        }
        eventTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func update(shortcut raw: String) {
        let parsed = HotKeyShortcut(rawValue: raw)
        lock.withLock {
            shortcut = parsed
            pressedKeys.removeAll()
            hasTriggered = false
        }
        dbg("GlobalHotKey updated: \(parsed.rawValue) (\(parsed.displayName))")
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        var shouldFire = false
        lock.withLock {
            switch type {
            case .keyDown:
                pressedKeys.insert(kc)
                if !hasTriggered && shortcut.matches(pressedKeys) {
                    hasTriggered = true
                    shouldFire = true
                }
            case .keyUp:
                pressedKeys.remove(kc)
                if pressedKeys.isEmpty { hasTriggered = false }
            case .flagsChanged:
                if pressedKeys.contains(kc) { pressedKeys.remove(kc) } else { pressedKeys.insert(kc) }
                if !hasTriggered && shortcut.matches(pressedKeys) {
                    hasTriggered = true
                    shouldFire = true
                }
            default: break
            }
        }
        if shouldFire {
            DispatchQueue.main.async { [weak self] in self?.onTrigger?() }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}

// ---------- 内部指令执行桥（127.0.0.1:9301，供 9300 Python bridge 回调发消息） ----------
final class NativeCommandServer {
    static let shared = NativeCommandServer()
    private var listener: NWListener?
    private var token = ""
    private var recentResults: [String: (ts: Date, body: [String: Any])] = [:]
    private let lock = NSLock()

    func start() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OhMyWx", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tokenURL = dir.appendingPathComponent("internal-token")
        let newToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        if (try? newToken.write(to: tokenURL, atomically: true, encoding: .utf8)) != nil {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
            token = newToken
        } else {
            dbg("NativeCommandServer failed to write internal token")
            return
        }

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: params, on: 9301) else {
            dbg("NativeCommandServer failed to bind 127.0.0.1:9301")
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: DispatchQueue(label: "com.james.ohmywx.cmdserver"))
        dbg("NativeCommandServer listening on 127.0.0.1:9301")
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: DispatchQueue(label: "com.james.ohmywx.cmdconn"))
        var buffer = Data()
        func receiveMore() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                if let data, !data.isEmpty { buffer.append(data) }
                if error != nil { conn.cancel(); return }
                if let self, let (headerEnd, contentLength) = self.parseHeaderLength(buffer) {
                    guard contentLength >= 0 else {
                        self.sendResponse(conn, status: 400, obj: ["ok": false, "code": "bad_request", "message": "仅支持合法的 /internal/send 请求"])
                        return
                    }
                    let total = headerEnd + 4 + contentLength
                    if buffer.count >= total {
                        let headerData = buffer.subdata(in: 0..<headerEnd)
                        let bodyData = buffer.subdata(in: (headerEnd + 4)..<total)
                        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
                        self.dispatch(conn, header: headerStr, body: bodyData)
                        return
                    }
                }
                if isComplete { conn.cancel() } else { receiveMore() }
            }
        }
        receiveMore()
    }

    private func parseHeaderLength(_ data: Data) -> (Int, Int)? {
        let crlf = Data([13, 10, 13, 10])
        guard let range = data.range(of: crlf) else { return nil }
        let headerStr = String(data: data.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
        let isSend = headerStr.hasPrefix("POST /internal/send")
        let isMaterials = headerStr.hasPrefix("GET /internal/materials")
        guard isSend || isMaterials else { return (range.lowerBound, -1) }
        var len = 0
        for line in headerStr.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                len = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        guard len >= 0, len <= 64 * 1024 else { return (range.lowerBound, -1) }
        return (range.lowerBound, len)
    }

    private func materialDict(_ m: MaterialItem) -> [String: Any] {
        [
            "id": m.id,
            "name": m.name,
            "original_name": m.originalName,
            "kind": m.kind,
            "size": m.size,
            "size_text": m.sizeText,
            "created_at": ISO8601DateFormatter().string(from: m.createdAt),
        ]
    }

    private func dispatch(_ conn: NWConnection, header: String, body: Data) {
        var tokenOK = false
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "x-ohmywx-token" {
                tokenOK = parts[1].trimmingCharacters(in: .whitespaces) == token
            }
        }
        guard tokenOK else {
            sendResponse(conn, status: 401, obj: ["ok": false, "code": "unauthorized", "message": "鉴权失败"])
            return
        }
        if header.hasPrefix("GET /internal/materials") {
            let q = URLComponents(string: header.components(separatedBy: " ")[1])?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            let all = MaterialStore.shared.list()
            let matched = q.isEmpty ? all : all.filter { $0.name.contains(q) || $0.originalName.contains(q) || $0.id == q }
            sendResponse(conn, status: 200, obj: ["ok": true, "items": matched.map(materialDict), "total": all.count])
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let targetName = obj["target_name"] as? String, !targetName.isEmpty else {
            sendResponse(conn, status: 400, obj: ["ok": false, "code": "bad_request", "message": "请求参数无效"])
            return
        }
        let materialID = obj["material_id"] as? String ?? ""
        let materialName = obj["material_name"] as? String ?? ""
        let text = obj["text"] as? String ?? ""
        if materialID.isEmpty && materialName.isEmpty && text.isEmpty {
            sendResponse(conn, status: 400, obj: ["ok": false, "code": "bad_request", "message": "缺少发送内容"])
            return
        }
        var resolvedMaterial: MaterialItem?
        if !materialID.isEmpty || !materialName.isEmpty {
            if !materialID.isEmpty, let hit = MaterialStore.shared.item(id: materialID) {
                resolvedMaterial = hit
            } else {
                let (matched, candidates) = MaterialStore.shared.resolve(query: materialName)
                if let matched {
                    resolvedMaterial = matched
                } else if !candidates.isEmpty {
                    sendResponse(conn, status: 200, obj: [
                        "ok": false, "code": "material_ambiguous", "message": "素材名称不唯一，请指定素材 ID",
                        "candidates": candidates.map(materialDict),
                    ])
                    return
                } else {
                    sendResponse(conn, status: 404, obj: ["ok": false, "code": "material_not_found", "message": "素材库中不存在该素材"])
                    return
                }
            }
        }
        let requestId = (obj["request_id"] as? String) ?? UUID().uuidString
        let talker = obj["talker"] as? String
        let isGroup = (obj["is_group"] as? Bool) ?? targetName.contains("@chatroom")
        let mode: SendMode = (obj["mode"] as? String) == "auto" ? .auto : .dryRun

        let cachedHit = lock.withLock { () -> [String: Any]? in
            let cutoff = Date().addingTimeInterval(-300)
            recentResults = recentResults.filter { $0.value.ts > cutoff }
            return recentResults[requestId]?.body
        }
        if let cached = cachedHit {
            sendResponse(conn, status: 200, obj: cached)
            return
        }

        Task {
            await wxMainAwait {
                ActivityCenter.shared.upsert(id: "sender", kind: "wechat",
                                             title: "正在操作微信 · \(resolvedMaterial != nil ? "发送素材" : "回复")「\(targetName)」", talker: talker ?? "")
            }
            let status: String
            let note: String
            if let item = resolvedMaterial {
                (status, note) = await WeChatSender.shared.sendMaterial(item: item, to: targetName, talker: talker, mode: mode, isGroup: isGroup)
            } else {
                (status, note) = await WeChatSender.shared.send(text: text, to: targetName, talker: talker, mode: mode, isGroup: isGroup)
            }
            await wxMainAwait { ActivityCenter.shared.finish(id: "sender") }
            var result: [String: Any] = [
                "ok": status == "sent" || status == "waiting",
                "status": status,
                "note": note,
                "request_id": requestId,
                "target_name": targetName,
                "talker": talker ?? "",
            ]
            if let item = resolvedMaterial { result["material"] = materialDict(item) }
            lock.withLock { recentResults[requestId] = (Date(), result) }
            sendResponse(conn, status: 200, obj: result)
        }
    }

    private func sendResponse(_ conn: NWConnection, status: Int, obj: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }
}

// ---------- 菜单栏 ----------
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // var 而非 let：show_menu_bar 开关可隐藏/恢复菜单栏图标（隐藏 = removeStatusItem，恢复 = 重建）
    var statusItem: NSStatusItem? = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var msgWindow: WebWindow!
    var workbench: Workbench!
    var floatPanel: FloatPanel!
    var recapture: RecaptureWindow?
    var keyStatus = "密钥: 检查中…"
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installEditMenu()   // 没有主菜单，Cmd+C/V/X/A 在 WKWebView 输入框里不会生效
        setupStatusItem()
        Task { [weak self] in
            // show_menu_bar 配置在 wx-assistant 侧，启动后异步拉取应用（服务就绪前可能失败，保持默认显示）
            for _ in 0..<10 {
                if let c = await Bridge.get("/api/config") {
                    let show = (c["show_menu_bar"] as? Bool) ?? true
                    await wxMainAwait { self?.applyMenuBar(show: show) }
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        msgWindow = WebWindow(title: "消息中心", size: NSSize(width: 1080, height: 720),
                              url: MSG_UI, nativeLook: true)
        workbench = Workbench()
        NativeCommandServer.shared.start()
        GlobalHotKey.shared.onTrigger = { [weak self] in
            self?.workbench?.commandCenter.voice.toggle()
            self?.workbench?.show(activate: false)
            self?.workbench?.showDashboardView()
        }
        GlobalHotKey.shared.register()
        // 助手嵌入工作台侧栏（1b）：视图树随迁，数据管线（SSE/建议/提醒）不变
        floatPanel = FloatPanel()
        workbench.attachAssistant(floatPanel)
        // 右上角「配置」/ 右栏 ⚙：整页切到设置表单
        floatPanel.onOpenSettings = { [weak self] in
            self?.workbench.show(activate: false)
            self?.workbench.showSettingsView()
        }
        floatPanel.onOpenMaterials = { [weak self] in
            self?.workbench.show(activate: false)
            self?.workbench.showMaterialsView()
        }
        floatPanel.onBackToDashboard = { [weak self] in
            self?.workbench.show(activate: false)
            self?.workbench.showDashboardView()
        }

        Task { @MainActor in
            _ = await Services.shared.ensureCLI()
            _ = await Services.shared.ensureAssistant()
            self.floatPanel.start()
            self.workbench.show()   // 启动默认三栏助手画面
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task {
                await self?.refreshKeyStatus()
                // bridge 若启动时拉起失败或中途退出，15s 巡检时自动补拉（ensureAssistant 内部先探活，健康则直接返回）
                if !(Services.shared.asstProc?.isRunning ?? false) {
                    _ = await Services.shared.ensureAssistant()
                }
            }
        }
        Task { await refreshKeyStatus() }
        wxDrainHeartbeat()
        wxStartPump()
    }

    /// 组装菜单栏图标（首次启动与隐藏后恢复共用）
    private func setupStatusItem() {
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        }
        if let btn = statusItem?.button {
            btn.image = NSImage(systemSymbolName: "ellipsis.message.fill",
                                accessibilityDescription: "OhMyWx")
            btn.image?.size = NSSize(width: 18, height: 18)
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
    }

    /// show_menu_bar 开关：隐藏 = 从系统状态栏移除（可逆），恢复 = 重建图标
    func applyMenuBar(show: Bool) {
        if show {
            if statusItem == nil { setupStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    /// 标准编辑菜单：让 Cmd+C/V/X/A/Z 的 key equivalent 路由到 WKWebView 的 first responder
    func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        editItem.submenu = edit
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
    }

    func refreshKeyStatus() async {
        // 用 wx-cli 健康状态间接判断密钥：worker ready 的前提就是数据库解密成功。
        // 不再直接跑 check_keys.py —— 它读微信数据库会触发 macOS「访问其他App数据」弹窗，
        // 且启动时+每 15s 一次会被反复弹。完整巡检走设置页手动「重新检查」。
        let (ok, warn) = await Services.shared.checkCLIVersion()
        await wxMainAwait {
            self.keyStatus = ok ? "密钥: 正常 ✓" : "密钥: 未就绪 ⚠️"
            Services.shared.cliHealthy = ok
            Services.shared.cliVersionWarning = warn
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        workbench?.saveWindowState()
        Services.shared.stopAll()
    }

    /// 点 Dock 图标 → 显示工作台
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dbg("reopen: dock click, flag=\(flag)")
        wxOnMain {
            self.workbench.show()
            self.workbench.showDashboardView()
        }
        return false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // 精简菜单：只留 打开 / 停止 OhMyWx / 退出托盘（其余入口走 Dock/工作台）
        menu.addItem(mi("打开", 1, key: "0"))
        menu.addItem(mi("停止 OhMyWx", 8))
        menu.addItem(.separator())
        menu.addItem(mi("退出托盘（隐藏图标，App 继续运行）", 9))
    }

    func mi(_ title: String, _ tag: Int, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: key)
        item.target = self
        item.tag = tag
        return item
    }

    @MainActor @objc func menuAction(_ sender: NSMenuItem) {
        dbg("menuAction tag=\(sender.tag)")
        switch sender.tag {
        case 1:
            Task { _ = await Services.shared.ensureCLI()
                   self.workbench.show()
                   self.workbench.showDashboardView() }
        case 8: NSApp.terminate(nil)
        case 9: applyMenuBar(show: false)   // 退出托盘：隐藏图标，App 与后台服务继续运行
        default: break
        }
    }

    func disabled(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    @objc func recheckKeys() {
        keyStatus = "密钥: 检查中…"
        Task { await refreshKeyStatus() }
    }

    @objc func toggleLoginItem() {
        let svc = SMAppService.mainApp
        if svc.status == .enabled {
            try? svc.unregister()
        } else {
            try? svc.register()
        }
    }

    func loginItemOn() -> Bool { SMAppService.mainApp.status == .enabled }

    @MainActor func startRecapture() {
        if recapture == nil { recapture = RecaptureWindow() }
        recapture?.show()
        recapture?.run()
    }
}

// 设置页 → 原生：窗口开关控制
extension AppDelegate {
    /// 显示工作台（原生玻璃窗口）
    @MainActor func showSettingsPage() { workbench.show(); workbench.showSettingsView() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
