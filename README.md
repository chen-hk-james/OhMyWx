# OhMyWx · 微信消息智能助手

macOS 原生微信 AI 工作台：读取微信 Mac 本地消息数据库，用多个「AI 数字员工」自动完成建议回复、日历提醒、待办总结，并支持文字 / 语音自然语言指挥（查消息、发微信、写日历、记待办）。

全部服务只在本机运行，数据去向见下文「隐私与数据边界」。

> [!IMPORTANT]
> **本项目仅供个人学习与技术研究使用。** 微信及其相关商标归腾讯公司所有，本项目与微信官方无关，未获官方授权。请遵守当地法律法规与微信软件许可协议，勿将本项目用于任何违法违规用途（包括但不限于骚扰、欺诈、侵犯他人隐私、批量营销等）。因使用本项目产生的一切后果由使用者自行承担。

---

## 功能一览

| 模块 | 说明 |
| --- | --- |
| **AI 数字员工** | 多 Agent 层级，各自独立的模型 / Prompt / 知识库 / 适用范围（好友标签、群关键字、@我），支持新建 / 复制 / 排序 / 启停；未命中任何 Agent 的消息不触发自动化 |
| **建议回复** | 自动分析会话生成候选回复；生成期间对方来了新消息自动丢弃旧建议；发送前二次校验；支持停止词 / 敏感词双向过滤 |
| **日历提醒** | 从对话中抽取日程，LLM 判别去重（skip / update / insert），写入苹果日历 |
| **待办与重要总结** | 抽取待办事项、周期性生成会话重要总结 |
| **指挥助手** | 文字或语音直接指挥：「昨天谁给我发过消息」「提醒张三周五交报告」——自动意图识别、重名消歧、多轮上下文指代 |
| **语音听写** | 对接独立开源项目 [OhMyVoice](https://github.com/chen-hk-james/OhMyVoice)：macOS 本地听写管道（收音→VAD→转写），识别结果可写文件或经本机接口推给 OhMyWx 走指挥助手；jev 内置意图判别（bge ONNX 本机推理，与主模型解耦）过滤无关语音 |
| **知识库** | 本机 SQLite FTS5 全文检索（中文分词），粘贴文本或导入 .txt / .md，AI 数字员工勾选后自动检索注入 |
| **素材库** | 文件素材索引，Agent 按素材名 / ID 引用发送 |
| **Dashboard 工作台** | 会话概览、消息回复入口、服务状态实时检测 |
| **调试窗口** | 合成消息测试全链路，支持附加图片 / 文件走 VLM 多模态分析 |

## 隐私与数据边界

这款工具处理的是你的微信聊天记录，数据去向你应该能一条条数出来：

- **无遥测**：代码里没有埋点、使用统计、崩溃上报，也没有任何隐藏的对外请求。仓库里的源码就是你本地运行的代码。
- **唯一的网络出口由你配置**：设置页里填写的模型服务地址（可以填本机 omlx / LM Studio，也可以填云端 API，由你选择）。除此之外，程序不会主动连任何其他服务器。
- **对接 OhMyVoice 只走本机回环**：OhMyVoice 的识别结果推送到 `127.0.0.1:9300`，不经任何外网；它的输出也可以只写本地文件、完全不联网（见 [OhMyVoice 仓库](https://github.com/chen-hk-james/OhMyVoice)）。
- **只监听本机回环**：9200 / 9300 / 9301 / 9400 四个服务全部绑定 `127.0.0.1`，局域网内的其他设备访问不到。
- **数据库与密钥留在本机**：微信数据库以只读方式解密查询，数据库密钥只存在本机的 `keys.toml`（已被 .gitignore 忽略，不会进仓库），微信账号凭据项目无法接触。
- **语音在本地完成**：听写、意图判别（bge ONNX）都在本机推理，麦克风只在聆听时打开，暂停即释放。

## 架构

```mermaid
flowchart LR
    WC[微信 Mac 4.x<br/>本地数据库] -->|cryptor_hook.py 抓密钥<br/>keys.toml| CLI
    subgraph 本机回环 127.0.0.1
        CLI[wx-cli :9200<br/>Rust · 只读数据服务<br/>会话/联系人/消息/搜索/SSE]
        ASST[wx-assistant.py :9300<br/>Python 标准库 · 智能编排<br/>多Agent/建议回复/日历/待办]
        APP[OhMyWx.app<br/>Swift/AppKit 原生工作台<br/>:9301 内部 UI 自动化回环]
        OMV[OhMyVoice :9400<br/>独立语音对话管道]
    end
    CLI --> ASST
    ASST --> APP
    OMV -->|语音转写推送| ASST
    APP -->|发消息/填输入框| WC
```

- **wx-cli（9200）**：Rust workspace（wx-decrypt / wx-db / wx-media 等 8 个 crate），SQLCipher 解密只读查询，SSE 实时新消息事件流。见依赖中的 [wx-cli fork](https://github.com/chen-hk-james/wx-cli)
- **wx-assistant（9300）**：仅依赖 Python 3.9 标准库，随 App 拉起；统一 Agent 对话、写接口校验本机 Origin
- **OhMyWx App**：原生玻璃窗口（Swift + WKWebView Dashboard），`9301` 为带随机 Token 的内部回环，供 9300 回调执行微信 UI 自动化
- **OhMyVoice**：独立开源的语音听写项目，常驻菜单栏，对麦克风说话即可转文字；识别结果默认写本地文件，配置 HTTP 输出后才推给 9300 走指挥助手

## 环境要求

- **Apple Silicon** Mac（M1/M2/M3/M4），macOS 13+
- 微信 Mac 版 **4.x**（消息数据源）
- Xcode 命令行工具（`/usr/bin/python3` + `lldb`，约几百 MB，无需完整 Xcode）

## 安装

空 Mac 一键安装（免 Homebrew、免第三方 pip）：

```bash
bash ohmywx/setup_ohmywx.sh
```

安装脚本会自动：检查环境 → 安装 wx-cli 服务（引导完全磁盘访问授权）→ 生成影子微信并抓取数据库密钥 → 安装 OhMyWx.app 并去隔离。详细图文步骤见 [ohmywx/INSTALL.md](ohmywx/INSTALL.md)。

## 本地 API 接入

两组 HTTP 服务供本机其他工具（Claude / Cursor 等 AI 助手）调用：

- `9200` 只读：会话、联系人、消息、全局搜索、SSE 事件流
- `9300` 写入：统一 Agent 对话（`POST /api/v1/command/chat`）、发消息、苹果日历、待办/提醒抽取、知识库管理

完整接口清单、参数表与 curl 示例见 [doc/ohmywx-api-skill.md](doc/ohmywx-api-skill.md)，也可在 App「设置 → API 接入」一键复制 Skills 文档。

## 构建

```bash
# 0. wx-cli 数据服务（Rust，需本机先装好 cargo）
git clone https://github.com/chen-hk-james/wx-cli.git
cd wx-cli && cargo build --release && cd ..

# 1. Swift 主程序（单文件编译）
swiftc -O ohmywx/main.swift -o ohmywx/build/OhMyWx -framework WebKit

# 2. 语音意图判别资源（bge ONNX + 纯 Python 依赖，约 113MB 下载产物）
bash ohmywx/fetch_jev_deps.sh

# 3. 打包 App + DMG（含 wx-cli 二进制、资源、脚本）
bash ohmywx/build_app.sh

# 4. 公证 + 装订（可选，需 Apple Developer Program 会员）
bash ohmywx/notarize.sh
```

> `wx-cli/`、`jev/` 与 `vendor/` 均为外部获取的产物，已被 .gitignore 忽略。

## 测试

```bash
/usr/bin/python3 -m unittest discover -s tests -t .
```

全部用例基于合成数据，不触碰真实微信数据库与密钥。

## 目录结构

```
├── ohmywx/                  # macOS 原生 App（main.swift 单文件 + 构建/安装脚本）
│   ├── main.swift           #   工作台：设置页 / 聊天侧栏 / Dashboard / UI 自动化
│   ├── build_app.sh         #   打包 App + DMG
│   ├── setup_ohmywx.sh      #   空 Mac 一键安装
│   ├── fetch_jev_deps.sh    #   jev 语音意图判别资源拉取
│   └── INSTALL.md           #   安装指南
├── wx-assistant.py          # 9300 智能编排服务（Python 3.9 标准库）
├── cryptor_hook.py          # CCCryptor hook 抓微信数据库密钥
├── tests/                   # 合成数据单元测试
├── doc/                     # Dashboard 页面 / API 文档 / 原型
└── DEVLOG.md                # 开发日志（根因与决策记录）
```

## 安全与边界

1. 请勿自行将聊天数据转发至外部服务器或第三方 API
2. 发消息与创建日程默认需用户确认；`draft` 模式仅填入微信输入框等待人工发送，不会自动误发
3. `send` 返回 `uncertain`（点击后未核对到落库）时**禁止自动重发**，需人工到微信确认
4. 语音听写暂停时释放麦克风（指示灯熄灭），恢复时重新拉起采集

## 开发计划

1. **定时 / 自动化**：给数字员工加定时与条件触发能力——不依赖对方发消息，到点或满足条件就自动执行，例如每天早上汇总未读会话、定时生成周报。
2. **插件系统**：围绕「新消息」事件开放插件接口，用户可以自己编写插件做自定义动作（消息转发、关键词过滤、联动其他本机应用），插件在本机运行，与主程序解耦。

## 许可

MIT License，见 [LICENSE](LICENSE)。**本项目仅供学习研究使用**，详见文首声明。
