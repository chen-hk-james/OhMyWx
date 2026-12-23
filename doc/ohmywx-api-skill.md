---
name: ohmywx-local-api
description: 通过本机回环 HTTP 接口查询微信好友/群/会话/消息，并用自然语言指挥 OhMyWx 发送微信消息、写入苹果日历或记录待办。当用户要求查询微信消息、查找联系人、给好友/群发消息、创建日程提醒或待办时使用。
---

# OhMyWx 本地 API 接入指南（给 AI 的 Skill）

OhMyWx 在本机提供两组仅监听 `127.0.0.1` 的 HTTP 服务，**所有数据不出本机**：

| 服务 | Base URL | 职责 | 鉴权 |
| --- | --- | --- | --- |
| `wx-cli` | `http://127.0.0.1:9200` | 只读：会话、联系人/群、聊天记录、全局搜索、SSE 新消息事件 | 无（仅本机回环） |
| `wx-assistant` | `http://127.0.0.1:9300` | 智能编排与写入：Agent 对话、发消息、写苹果日历、待办/提醒抽取 | 写接口校验本机 Origin |
| 原生回环（内部） | `http://127.0.0.1:9301` | App 内部供 9300 回调 UI 自动化发送，外部勿直接调用 | 随机 Token |

## 一、快速上手（推荐：统一 Agent 接口）

将用户的自然语言原样交给 `POST http://127.0.0.1:9300/api/v1/command/chat`，无需自行解析意图：

```bash
curl -s http://127.0.0.1:9300/api/v1/command/chat \
  -H 'Content-Type: application/json' \
  -d '{"text":"昨天谁给我发过消息？只看好友","session_id":"demo-001","source":"text"}'
```

- `text`（必填）：用户自然语言指令或追问。
- `session_id`（可选）：同一会话传入相同 ID 即可多轮指代（如「只看好友」「看下具体消息」），默认保留 2 小时。
- `source`（可选）：`text`（默认）/ `voice` / `background`。

返回协议：
```json
{
  "ok": true,
  "status": "chat | clarify | execute | confirm | error",
  "reply": "给用户的自然语言回复或追问",
  "results": [
    {"tool": "query_recent_conversations", "status": "done", "data": {"total": 5, "messages": []}},
    {"tool": "send_message", "status": "pending_confirm", "data": {"resolved": {}, "text": "..."}}
  ],
  "session_id": "demo-001"
}
```

处理规则：
1. `status=chat/clarify`：直接把 `reply` 展示给用户。
2. `status=execute`：读操作已执行完毕，`reply` 为模型总结，明细在 `results[].data`。
3. `status=confirm`：`results` 中含 `pending_confirm` 的写操作（发消息 / 创建日程 / 创建待办）。向用户展示确认卡片，用户同意后调用 `POST /api/v1/command/confirm`（body 传 `{"session_id","tool","data","request_id"}`）；发消息确认后由 App 填入微信或自动发送。
4. 若返回 `need_disambiguation`：说明存在重名联系人，`data.candidates` 含 `talker / display_name / remark / nick_name / alias / labels`，让用户选定后用 `talker` 重试。

## 二、9200 只读数据接口（wx-cli）

所有接口均为 `GET`，返回 JSON：`{"ok": true, "items": [...], "paging": {"has_more": false}}`。

| 端点 | 参数说明 | 用途 |
| --- | --- | --- |
| `/api/v1/health` | 无 | 健康检查，确认 9200 就绪 |
| `/api/v1/sessions` | `limit`(默认20, 最大200)、`offset`、`order=desc\|asc` | 最近会话列表，含 `username / display_name / summary / sort_timestamp / direction / last_msg_type` |
| `/api/v1/contacts` | `search`(名字/备注/昵称/标签/手机号)、`limit`、`offset`、`show_hidden=1` | 好友与群查询。`user_name` 以 `@chatroom` 结尾为群，`gh_` 开头为公众号 |
| `/api/v1/messages` | `contact`(好友/群 username 或名字)、`since`(Unix秒)、`until`(Unix秒)、`limit`、`offset`、`order=desc\|asc` | 指定会话聊天记录，含 `snippet / create_time / direction / sender_display_name` |
| `/api/v1/search` | `q`(关键词，必填)、`limit`、`offset` | 全局全文搜索消息 |
| `/api/v1/timeline` | `contact`、`since`、`until`、`limit` | 跨会话时间线 |
| `/api/v1/media` | `talker`、`server_id`、`type` | 解析图片/文件等本地媒体路径 |
| `/api/v1/events` | 无（SSE） | 实时新消息推送流（`text/event-stream`） |

示例：
```bash
# 按备注/昵称/标签查联系人
curl -s 'http://127.0.0.1:9200/api/v1/contacts?search=张三&limit=10'

# 查指定会话最近 15 条消息
curl -s 'http://127.0.0.1:9200/api/v1/messages?contact=wxid_xxx&limit=15&order=desc'
```

## 三、9300 精细控制与写入接口（wx-assistant）

| 方法 | 端点 | 参数说明 | 说明 |
| --- | --- | --- | --- |
| GET | `/api/v1/command/contacts` | `q`、`type=all\|friend\|group`、`label`、`limit` | 按备注/昵称/标签精确查人，已过滤公众号 |
| POST | `/api/v1/command/messages` | `talker` 或 `target_name`、`keyword`、`date_start`、`date_end`(YYYY-MM-DD)、`limit`(默认15) | 查指定人/群消息；重名返回候选列表 |
| POST | `/api/v1/command/send` | `request_id`、`talker`、`target_name`、`text` 或 `material_id`/`material_name`、`is_group`、`mode=draft\|auto` | 经微信 UI 自动化发消息或发送素材库文件；`draft` 仅填入待确认，`auto` 直接发送。返回 `status` 为 `sent`（已核对落库）/ `waiting`（草稿待确认）/ `failed`（发送前失败，未发出，可重试）/ `uncertain`（点击发送后未核对到落库，可能已发出，**禁止自动重发**，需人工到微信确认） |
| GET | `/api/v1/command/materials` | 可选 `q`（见 9301 内部桥） | 素材库索引由 App 端维护，Agent 工具 `query_materials` / `send_material` 仅按素材名或 ID 引用，禁止传本地路径 |
| POST | `/api/calendar` | `title`、`datetime`(YYYY-MM-DD HH:mm)、`notes`、`calendar`(默认「微信提醒」) | 直接写入苹果日历，返回 `{"ok": true, "calendar": "..."}` |
| POST | `/api/v1/command/remind` | `text` | 从文本中抽取日程 `{title, datetime, notes}`，不直接写日历 |
| POST | `/api/v1/command/todo` | `text`、`now` | 从文本中抽取待办列表 `{items: [{title, owner, due, priority}]}` |
| GET | `/api/suggest` | `contact`、`server_id` 或 `text` | 针对某条消息生成候选回复建议 |
| GET | `/api/config` | 无 | 读取当前配置（API Key 脱敏返回）。含 `agents` 数组：每个 Agent 独立配置模型/Prompt/`knowledge_base_ids`、建议回复/日历提醒/待办与总结、新消息打断 `stop_on_new_msg` 与停止词/敏感词 `stopwords`/`sensitive_words`；自动化严格按数组优先级匹配，未命中不触发，无全局兜底 |
| GET | `/api/knowledge-bases` · `/api/knowledge-documents?kb_id=` | 无 | 查询本机知识库（SQLite FTS5 全文检索）及库内文档 |
| POST | `/api/knowledge-bases` · `/api/knowledge-documents` | `action=create\|update\|delete` | 创建/修改/软删除知识库或文档（文档自动按约 500 字分块建索引） |
| POST | `/api/knowledge-search-test` | `kb_ids`、`query` | 测试知识库 BM25 检索；Bot 调用大模型时命中片段以 `trust=untrusted_reference_data` 注入当前 user 消息，不写入 system prompt |

## 四、注意事项与边界

1. **仅本机调用**：不要向外部域名转发本接口数据，不要携带真实聊天内容请求第三方 API。
2. **写操作需确认**：除非用户明确说「直接发/不用确认」，发消息与建日程应先经用户确认；`draft` 模式会等待鼠标空闲后再填入微信输入框，不会误发。
3. **会话摘要口径**：`/api/v1/sessions` 与 `query_recent_conversations` 的 `total` 是「活跃会话数」，每个会话只含最后一条摘要，不等于消息总条数。
4. **服务未启动时**：9200 由独立 LaunchAgent 常驻；9300 由 OhMyWx App 自动拉起（日志在 `/tmp/ohmywx-asst.log`）。连接拒绝时提示用户打开 OhMyWx App。
