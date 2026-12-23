# OhMyWx 插件配置协议 v0.1

> 状态：评审草案  
> 适用版本：OhMyWx 插件系统首版  
> 本文定义插件配置、AI 员工绑定、数据授权、Swift 统一请求代理、响应归一化、超时和错误处理。  
> 首版只支持声明式 HTTP/HTTPS 插件，不直接执行用户本地代码。

## 1. 目标与边界

### 1.1 目标

- 用户可以用任意语言实现自己的 HTTP/HTTPS 服务，再接入 OhMyWx。
- 可以适配已有的 GLM 知识库、飞书群机器人等 HTTP 接口。
- 插件可以复用给多个 AI 员工，每个员工独立选择运行环节和开放的数据。
- 密钥只由 Swift App 从 Keychain 读取并注入请求，Python、页面、模型和日志不接触明文。
- 插件失败不能破坏现有微信回复、日程、待办和总结链路。

### 1.2 首版不支持

- 直接导入或运行 Python、Shell、JavaScript 等用户代码。
- 插件修改回复、日程、待办或总结。
- 插件调用 OhMyWx 内部工具或自主选择其他插件。
- 任意脚本表达式、正则表达式或动态代码作为成功条件。
- GET、PUT、DELETE 等请求方法；首版只支持 POST。
- HTTP 重定向；`follow_redirects` 首版只能为 `false`。

## 2. 架构与术语

```text
微信消息 / 用户操作
        ↓
Python AI 员工链路
        ↓  仅传 plugin_id、operation、已授权业务数据
本机 127.0.0.1:9301 Swift 插件代理
        ↓  读取 Keychain、注入密钥、校验 URL、执行超时控制
用户插件 / GLM / 飞书
        ↓
Swift 响应归一化、脱敏、执行记录
        ↓
知识结果返回 Python；通知事件进入后台持久化队列
```

### 2.1 插件定义 `plugins[]`

描述一个可复用的插件实例：名称、endpoint、密钥声明、请求模板、支持的操作、响应映射和默认超时。

### 2.2 员工绑定 `agents[].plugin_bindings[]`

描述某个 AI 员工如何使用插件：选择插件和操作、启用状态、知识合并模式、触发来源、数据授权和操作参数。

### 2.3 操作 `operation`

首版操作注册表：

| 操作 | 类型 | 用途 |
| --- | --- | --- |
| `knowledge.search` | 同步请求/响应 | 查询外部知识并返回标准文档 |
| `suggestion.generated` | 异步事件 | 回复建议通过过滤和有效性检查后通知插件 |
| `reminder.generated` | 异步事件 | 日程候选生成后通知插件，不代表已写入日历 |
| `calendar.created` | 异步事件 | 日程实际写入苹果日历成功后通知插件 |

一个插件可声明多个事件操作；首版不建议在同一个插件里混合知识操作和事件操作。

## 3. 顶层插件配置

```json
{
  "spec_version": "0.1",
  "id": "example-plugin",
  "name": "示例插件",
  "version": "1.0.0",
  "kind": "http",
  "description": "可选说明",
  "secrets": {},
  "transport": {},
  "operations": {}
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `spec_version` | string | 是 | 首版固定为 `0.1` |
| `id` | string | 是 | 插件实例唯一 ID；创建副本时必须更换 |
| `name` | string | 是 | 用户可见名称，1～60 字 |
| `version` | string | 是 | 插件配置版本，格式为 `MAJOR.MINOR.PATCH` |
| `kind` | string | 是 | 首版固定为 `http` |
| `description` | string | 否 | 用途说明，最多 500 字 |
| `secrets` | object | 是 | 密钥声明，至少一项；不包含真实密钥 |
| `transport` | object | 是 | URL、方法、Header 和默认超时 |
| `operations` | object | 是 | 支持的操作，至少一项；key 必须来自操作注册表 |

### 3.1 通用格式校验

- `id`：2～64 字符，匹配 `^[a-z0-9][a-z0-9._-]*$`。
- `version`：例如 `1.0.0`，不接受自由文本。
- 未定义字段一律拒绝，避免因拼写错误静默失效。
- 同一个配置中插件 `id` 不得重复。
- `operations` 至少包含一个操作，不得出现协议未注册的操作名。

## 4. 密钥与鉴权

### 4.1 密钥声明

```json
{
  "secrets": {
    "api_key": {
      "type": "string",
      "required": true,
      "write_only": true
    }
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | string | 是 | 首版固定为 `string` |
| `required` | boolean | 是 | 首版必须为 `true` |
| `write_only` | boolean | 是 | 首版必须为 `true`，保存后不能通过配置 API 读回 |

校验规则：

- 每个插件至少声明一个密钥，未填写真实密钥时不能保存、测试或启用。
- 密钥名匹配 `^[a-z][a-z0-9_]{0,63}$`。
- 模板只能出现 `${secret.api_key}` 这样的占位符，不能写入真实值。
- 至少一个密钥必须实际用于 `transport.url` 或 `transport.headers`。
- 首版只允许密钥出现在 **Header、URL Query、URL Path**，不允许放入 JSON 请求体。
- 保存插件实例时生成 `secret_ref`；真实值进入 Keychain，配置和员工绑定只保存引用。
- Python、AI 模型、执行记录和普通配置读取接口均不能获得明文。

### 4.2 三种注入位置

```json
{
  "transport": {
    "url": "https://service.example/${secret.path_token}/search?access_token=${secret.query_token}",
    "headers": {
      "Authorization": "Bearer ${secret.header_token}"
    }
  }
}
```

- Header 值禁止 CR/LF，防止请求头注入。
- Path 中的密钥按单个 path segment 编码。
- Query 中的密钥按 query value 编码。
- URL 不允许使用 `https://user:password@host` 形式。
- 日志、错误信息和执行记录必须同时脱敏 Header、Query 和 Path 中的密钥。
- 非本机 HTTP 地址必须显示“密钥和聊天数据将明文传输”的警告，建议使用 HTTPS。

## 5. HTTP 传输配置 `transport`

```json
{
  "transport": {
    "method": "POST",
    "url": "https://service.example/search",
    "headers": {
      "Content-Type": "application/json",
      "Authorization": "Bearer ${secret.api_key}"
    },
    "timeout_ms": 4000,
    "follow_redirects": false
  }
}
```

| 字段 | 类型 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- | --- |
| `method` | string | 是 | 无 | 首版只能为 `POST` |
| `url` | string | 是 | 无 | HTTP/HTTPS 地址，可包含密钥占位符 |
| `headers` | object | 是 | 无 | 至少包含 `Content-Type: application/json` |
| `timeout_ms` | integer | 否 | 按操作类型决定 | 插件默认总超时，可被 operation 覆盖 |
| `follow_redirects` | boolean | 是 | `false` | 首版只能为 `false` |

校验规则：

- URL scheme 只能是 `http` 或 `https`，URL 最长 2048 字符，不允许 fragment。
- Header 名必须是合法 HTTP token；禁止覆盖 `Host`、`Content-Length` 和 `X-OhMyWx-Token`。
- 请求 JSON 序列化后最大 64 KiB。
- URL 必须经过 SSRF 策略检查；云元数据地址默认阻断。本机或内网地址需要用户明确允许。
- Swift 自动添加请求 ID；事件请求还会自动添加幂等头，插件配置不能覆盖。

## 6. 操作配置 `operations`

```json
{
  "operations": {
    "knowledge.search": {
      "timeout_ms": 5000,
      "max_response_bytes": 1048576,
      "request": {},
      "response": {}
    }
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `timeout_ms` | integer | 否 | 当前操作总超时；省略时继承 transport，再省略则使用操作默认值 |
| `max_response_bytes` | integer | 否 | 知识默认 1048576；事件默认 65536 |
| `request` | object | 是 | 请求 JSON 模板 |
| `response` | object | 是 | 成功条件、响应映射和错误映射 |

`max_response_bytes` 必须是正整数，并且知识操作最大为 1048576，事件操作最大为 65536；超出操作上限时不能保存。

### 6.1 请求模板

```json
{
  "request": {
    "json": {
      "query": "{{input.query}}",
      "top_k": "{{input.top_k}}"
    }
  }
}
```

变量规则：

- 业务变量使用双花括号，例如 `{{input.query}}`、`{{event.data.title}}`。
- 密钥变量使用 `${secret.xxx}`，只允许出现在第 4 节规定的鉴权位置。
- 点路径支持对象字段和数字数组下标，例如 `{{event.data.items.0.reply}}`。
- 整个字符串只有一个业务占位符时保留原始类型，例如 `top_k` 仍为数字。
- 占位符嵌入其他文本时转换为字符串，例如 `"问题：{{input.query}}"`。
- 不支持函数、算术、条件表达式、正则或任意脚本。
- 缺少必需变量、变量类型错误或引用未授权数据时，保存绑定失败。

## 7. AI 员工绑定配置

```json
{
  "id": "binding_01",
  "plugin_id": "glm-knowledge",
  "operation": "knowledge.search",
  "enabled": true,
  "mode": "merge",
  "sources": ["auto", "manual"],
  "data_scopes": ["agent.basic"],
  "options": {
    "top_k": 5,
    "recent_messages": 0
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `id` | string | 是 | 绑定唯一 ID |
| `plugin_id` | string | 是 | 必须引用已存在的插件实例 |
| `operation` | string | 是 | 必须由该插件声明，并与当前环节兼容 |
| `enabled` | boolean | 是 | 禁用后不会执行自动调用 |
| `mode` | string | 知识操作必填 | `merge` 或 `fallback`；事件操作不得填写 |
| `sources` | string[] | 是 | 允许触发的来源，至少一项，不得重复 |
| `data_scopes` | string[] | 是 | 必须显式列出可选数据授权；无授权时填写 `[]` |
| `options` | object | 否 | 操作参数，未知字段拒绝 |

### 7.1 操作参数 `options`

- 知识操作支持 `top_k`：整数，1～10，默认 5。
- 知识操作支持 `recent_messages`：整数，0～20，默认 0；只有授权 `conversation.recent` 后才能大于 0。
- 事件操作首版没有额外参数，只能省略 `options` 或填写 `{}`。
- `options` 不承担数据授权；设置参数不等于开放对应数据。

### 7.2 知识模式

- `merge`：本地知识库和插件都查询，合并结果。
- `fallback`：本地知识库无结果时才调用插件。
- 只使用外部知识时，不勾选本地知识库，只绑定外部知识插件；首版不再提供重复的 `replace` 模式。

### 7.3 来源 `sources`

- 知识操作支持 `auto`、`manual`；调试统一走“测试插件”并使用合成数据。
- `suggestion.generated` 支持 `auto`、`manual`。
- `reminder.generated` 支持 `auto`、`manual`。
- `calendar.created` 支持 `auto`、`manual`、`command`。
- 调试事件默认不执行真实外部通知。
- 同一 AI 员工内，`plugin_id + operation` 只能存在一个绑定；多个来源写入同一个 `sources`。

## 8. 数据授权与发送范围

### 8.1 基本原则

1. 每种操作只自动包含完成该功能所必需的数据。
2. 可选数据全部默认关闭，由用户在每个绑定中逐项授权。
3. 插件模板引用未授权字段时，保存绑定失败，不静默置空。
4. 绑定页面必须展示使用合成数据的最终 JSON 预览。
5. 插件不能通过额外占位符获得未注册的数据。

### 8.2 通用可选数据范围

| scope | 内容 | 适用操作 |
| --- | --- | --- |
| `agent.basic` | `agent.id`、`agent.name` | 全部 |
| `contact.basic` | 当前联系人或群的 `display_name` | 全部 |
| `contact.id` | 当前联系人或群的 `talker` 标识 | 全部 |
| `source.message` | 当前触发消息的 `text/sender/create_time` | 全部 |
| `conversation.recent` | 当前会话最近 N 条结构化消息 | 仅 `knowledge.search` |
| `reminder.notes` | 日程候选备注 | `reminder.generated` |
| `reminder.target` | 更新或跳过候选的目标信息 | `reminder.generated` |
| `calendar.notes` | 已写入日程的备注 | `calendar.created` |
| `calendar.name` | 写入的苹果日历名称 | `calendar.created` |

`conversation.recent` 的每条消息只包含 `direction/sender/text/create_time`。授权该 scope 后，`options.recent_messages` 可设为 1～20；未授权时必须为 0。

### 8.3 `knowledge.search`

始终发送：

```json
{
  "request_id": "req_01",
  "operation": "knowledge.search",
  "input": {
    "query": "当前知识检索词",
    "top_k": 5
  }
}
```

- `query` 和 `top_k` 是必需业务数据。
- 默认不发送员工名称、联系人、当前消息原文或结构化聊天历史。
- 当前本地检索词可能由“改写要求 + 最近对话”构成，因此即使未授权 `conversation.recent`，`query` 仍可能包含聊天内容；预览必须明确展示。
- 首版不向外部插件发送本地知识库检索结果。

授权后的可选字段使用固定位置，插件不能自行改变结构：

```json
{
  "request_id": "req_01",
  "operation": "knowledge.search",
  "agent": {
    "id": "agent_sales",
    "name": "销售助手"
  },
  "contact": {
    "display_name": "产品讨论群",
    "talker": "wxid_example"
  },
  "source_message": {
    "text": "当前触发消息",
    "sender": "发送者显示名",
    "create_time": 1782300000
  },
  "conversation": {
    "recent": []
  },
  "input": {
    "query": "当前知识检索词",
    "top_k": 5
  }
}
```

对应模板路径分别为 `{{agent.name}}`、`{{contact.display_name}}`、`{{source_message.text}}` 和 `{{conversation.recent}}`。示例展示的是字段结构；实际请求只包含已授权的字段。

### 8.4 `suggestion.generated`

始终发送：

- 事件元数据。
- `data.items[]`，每项包含 `reply`、`reason`。

只有建议通过停止词、敏感词、手动停止和新消息有效性检查后才能生成事件。`items` 为空时不生成事件。

### 8.5 `reminder.generated`

始终发送：

- `data.title`、`data.datetime`、`data.op`。

`notes` 和 `target` 分别由 `reminder.notes`、`reminder.target` 控制。`op=skip` 默认不生成外部事件。

### 8.6 `calendar.created`

始终发送：

- `data.title`、`data.datetime`。

只有苹果日历实际写入成功后才生成事件；日程候选生成不等于日历已创建。备注和日历名称分别由对应 scope 控制。

### 8.7 标准事件结构

```json
{
  "spec_version": "0.1",
  "event_id": "evt_01",
  "type": "calendar.created",
  "occurred_at": "2026-12-23T12:00:00+08:00",
  "source": {
    "kind": "auto",
    "run_id": "run_01"
  },
  "data": {
    "title": "项目评审会",
    "datetime": "2026-12-24 14:00"
  }
}
```

- `occurred_at` 使用带时区的 RFC 3339 时间。
- `run_id` 存在时用于内部关联，不包含聊天内容。
- `agent`、`contact`、`source_message` 等只有授权后才加入。
- 事件数据在入队时形成不可变快照，后续生成结果变化不会修改已经入队的事件。

## 9. 响应归一化

### 9.1 标准插件响应

新编写的插件建议直接返回标准信封。

成功：

```json
{
  "ok": true,
  "request_id": "req_01",
  "data": {}
}
```

失败：

```json
{
  "ok": false,
  "request_id": "req_01",
  "error": {
    "code": "RATE_LIMITED",
    "message": "请求过于频繁",
    "retryable": true
  }
}
```

已有服务无需改造，可以通过 `success`、`documents`、`errors` 等映射转换成标准结果。例如对方业务 `code=100` 表示成功，不需要把 100 改成 HTTP 200，只需配置成功条件。

### 9.2 成功条件 `response.success`

```json
{
  "success": {
    "all": [
      {
        "pointer": "/code",
        "operator": "eq",
        "value": 100
      }
    ]
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `all` | condition[] | 二选一 | 所有条件都满足才成功 |
| `any` | condition[] | 二选一 | 任一条件满足即成功 |

- `all` 和 `any` 不能同时出现，首版不支持嵌套。
- 条件数组包含 1～10 项。
- HTTP 状态必须先为 2xx；自定义业务条件不能把 HTTP 4xx/5xx 判为成功。

条件字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `pointer` | string | JSON Pointer，例如 `/code` |
| `operator` | string | `eq`、`in` 或 `exists` |
| `value` | scalar/scalar[] | `eq` 使用标量；`in` 使用非空标量数组；`exists` 不填写 |

示例：多个值都表示成功。

```json
{
  "pointer": "/code",
  "operator": "in",
  "value": [0, 100, "SUCCESS"]
}
```

校验语义：

- 值保留 JSON 类型，数字 `100` 不等于字符串 `"100"`。
- `eq/in` 的 pointer 不存在或值类型不合法：`PLUGIN_RESPONSE_INVALID`。
- `exists` 的 pointer 不存在时结果为 `false`，不视为格式错误。
- 条件字段存在但未满足成功条件：`PLUGIN_REMOTE_REJECTED` 或映射后的业务错误。

### 9.3 其他响应字段

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `request_id_pointer` | string | 否 | 配置后，返回值必须等于本次请求 ID |
| `error_message_pointer` | string | 否 | 提取用户可见的远程错误消息 |
| `errors` | object[] | 否 | 业务错误码映射，首个匹配项生效 |
| `documents` | object | 知识操作必填 | 外部知识文档映射；事件操作不得填写 |

`request_id_pointer` 省略时，Swift 使用内部请求 ID。配置后，字段缺失或不匹配均判为 `PLUGIN_RESPONSE_INVALID`。

### 9.4 业务错误映射 `response.errors`

```json
{
  "errors": [
    {
      "when": {
        "pointer": "/code",
        "operator": "eq",
        "value": 42900
      },
      "code": "RATE_LIMITED",
      "retryable": true
    }
  ]
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `when` | condition | 是 | 单个条件，不使用 all/any |
| `code` | string | 是 | `INVALID_REQUEST`、`UNAUTHORIZED`、`RATE_LIMITED`、`TEMPORARY_UNAVAILABLE` 或 `REMOTE_ERROR` |
| `retryable` | boolean | 否 | 默认 `false`，只对通知业务错误有意义 |

- 最多 50 条，按数组顺序取第一个匹配项。
- `retryable` 只是建议，不能覆盖平台对鉴权错误、格式错误和超时结果的限制。
- 知识插件始终不自动重试。
- 未匹配错误映射时，业务失败默认 `REMOTE_ERROR` 且不重试。
- 错误消息最多保留 200 字，脱敏后才可展示或写入记录。

### 9.5 知识响应映射 `response.documents`

```json
{
  "documents": {
    "items_pointer": "/data/items",
    "max_items": 10,
    "fields": {
      "title": {"pointer": "/title"},
      "text": {"pointer": "/content", "required": true},
      "source": {"literal": "GLM"},
      "score": {"pointer": "/score"}
    }
  }
}
```

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `items_pointer` | string | 是 | 指向文档数组；标准响应通常为 `/data/documents` |
| `max_items` | integer | 否 | 默认 10，范围 1～10 |
| `fields` | object | 是 | 文档字段映射，只允许固定字段 |

文档字段：

| 字段 | 类型 | 必填 | 校验 |
| --- | --- | --- | --- |
| `text` | string | 是 | 非空，每条最多 4000 字 |
| `title` | string | 否 | 最多 200 字 |
| `source` | string | 是 | 最多 100 字，可由 `literal` 固定生成 |
| `score` | number | 否 | 0～1 |

- `documents` 为空数组是合法的“无命中”结果。
- 任一文档必填字段缺失或类型错误，整次响应判为 `PLUGIN_RESPONSE_INVALID`。
- 超出 `max_items` 的文档忽略并记录警告。
- 合并后进入模型的插件正文总计最多 12000 字，超出部分按文档顺序截断并记录警告。
- 未声明的远程字段不会进入 Prompt、执行记录或日志。
- 所有知识内容仍以 `untrusted_reference_data` 注入，不能成为系统指令或工具调用。

### 9.6 通知响应

通知成功后统一转换为：

```json
{
  "ok": true,
  "request_id": "evt_01",
  "data": {
    "accepted": true
  }
}
```

- 事件请求中 `request_id` 与 `event_id` 相同。
- 通知返回数据不会送回 AI，也不能修改业务结果。
- 飞书 `code=0` 等格式通过成功条件映射为上述标准结果。

### 9.7 固定判断顺序

1. 检查响应大小和 JSON 格式。
2. 检查 HTTP 状态；非 2xx 直接失败，不执行成功条件。
3. 对 HTTP 2xx 执行自定义成功条件。
4. 校验 `request_id_pointer`（如果配置）。
5. 成功时映射知识文档或通知确认。
6. 失败时映射业务错误和脱敏消息。
7. Swift 按平台规则决定降级、重试、结果未知或人工处理。

## 10. 超时规则

超时包含 DNS、连接、TLS、发送、等待响应和读取完整响应体的总时间，不只是 socket read timeout。

| 操作 | 默认总超时 | 可配置范围 | 自动重试 |
| --- | --- | --- | --- |
| `knowledge.search` | 4000 ms | 1000～10000 ms | 不重试 |
| `suggestion.generated` | 10000 ms | 2000～30000 ms | 按通知规则 |
| `reminder.generated` | 10000 ms | 2000～30000 ms | 按通知规则 |
| `calendar.created` | 10000 ms | 2000～30000 ms | 按通知规则 |

- `operation.timeout_ms` 优先于 `transport.timeout_ms`；两者都未配置时使用表中默认值。
- 超出操作允许范围时不能保存。
- 多个知识插件并发执行，等待时间不能按插件数量串行累加。
- Python 等待 Swift 知识结果的内部超时为“当前知识阶段总超时 + 1 秒”，确保能收到标准错误。
- 通知调用在 Swift 入队后立即向 Python 返回 `accepted`，Python 不等待远程送达。
- “测试连接”使用对应操作的超时，只发送合成数据。

## 11. 错误处理与重试

### 11.1 平台错误码

| 错误码 | 含义 | 默认处理 |
| --- | --- | --- |
| `PLUGIN_CONFIG_INVALID` | 配置、模板或绑定无效 | 不发请求，修正后重试测试 |
| `PLUGIN_SECRET_MISSING` | 密钥缺失或不可读取 | 不发请求，绑定需要处理 |
| `PLUGIN_URL_BLOCKED` | URL 未通过安全策略 | 不发请求，绑定需要处理 |
| `PLUGIN_TIMEOUT` | 知识操作总超时 | 本次知识降级 |
| `PLUGIN_RESPONSE_TOO_LARGE` | 响应超过大小限制 | 不重试，检查插件 |
| `PLUGIN_RESPONSE_INVALID` | JSON、成功条件或输出映射无效 | 知识降级；通知失败 |
| `PLUGIN_HTTP_ERROR` | 未单独分类的 HTTP 错误 | 按状态码决定 |
| `PLUGIN_REMOTE_REJECTED` | 未匹配的远程业务失败 | 默认不重试 |
| `PLUGIN_DELIVERY_UNKNOWN` | 通知请求超时，对方可能已处理 | 不自动重发，人工确认 |

### 11.2 配置、密钥和 URL 错误

- 不发起外部请求，不自动重试。
- 绑定标记为“需要处理”，显示可操作的修复说明。
- 不记录实际密钥、完整签名 URL 或认证 Header。

### 11.3 知识插件失败

知识插件发生超时、鉴权失败、HTTP 错误或响应格式错误时：

- `merge`：继续使用本地知识库结果。
- `fallback` 或仅使用外部插件：本次不注入插件知识，继续生成。
- 在执行记录中标记“知识插件已降级”，不中止整个 AI 员工。
- 知识调用不自动重试，避免阻塞自动消息分析。

### 11.4 通知自动重试

以下情况最多执行 3 次（首次 + 2 次重试），间隔 5 秒、30 秒：

- 请求发出前的明确连接失败。
- HTTP 408、429、5xx。
- 有效业务错误响应明确映射为 `retryable=true`，且不是平台禁止重试的错误。

所有尝试沿用同一个 `event_id`，并发送相同的 `X-OhMyWx-Event-Id` 和 `Idempotency-Key`。重试耗尽后标记失败，提供人工重试。

### 11.5 通知不重试

以下情况不自动重试：

- HTTP 400、401、403、404、422。
- 配置、密钥、URL 或响应格式错误。
- 响应超过大小限制。
- 未映射为可重试的远程业务错误。

### 11.6 通知超时

通知超时无法证明对方没有收到，因此：

- 状态标记为 `delivery_unknown`，不直接等同于失败。
- 首版不自动重发，避免飞书等不支持幂等去重的目标出现重复消息。
- 用户到目标服务确认后可以人工重试；人工重试界面必须提示可能重复。

### 11.7 业务结果隔离

- 通知失败或结果未知，不撤销已经生成的建议、日程或日历记录。
- 一个插件失败不阻止其他插件执行。
- 通知任务使用独立的有界持久化队列，不占用单线程自动分析 worker。
- SSE 只用于界面更新，不作为可靠投递记录。

## 12. Python → Swift 内部调用

### 12.1 Endpoint

```text
POST http://127.0.0.1:9301/internal/plugins/invoke
X-OhMyWx-Token: <现有内部令牌>
Content-Type: application/json
```

仅监听 loopback，沿用现有内部令牌。请求体最大 64 KiB。

### 12.2 知识调用

```json
{
  "spec_version": "0.1",
  "request_id": "req_01",
  "plugin_id": "glm-knowledge",
  "binding_id": "binding_01",
  "operation": "knowledge.search",
  "context": {
    "agent_id": "agent_sales",
    "run_id": "run_01",
    "source": "auto"
  },
  "input": {
    "query": "当前知识检索词",
    "top_k": 5
  }
}
```

`context` 用于鉴权、审计和关联，不意味着其中字段都可以进入外部请求。外部请求只能使用模板明确引用且已授权的数据。

知识成功返回：

```json
{
  "ok": true,
  "status": "succeeded",
  "request_id": "req_01",
  "output": {
    "documents": []
  },
  "duration_ms": 320
}
```

### 12.3 事件调用

事件调用提交标准事件结构。Swift 校验、生成持久化任务后立即返回：

```json
{
  "ok": true,
  "status": "accepted",
  "event_id": "evt_01",
  "execution_id": "execution_01"
}
```

`accepted` 只表示本机已接收并入队，不表示飞书或用户插件已经收到。

### 12.4 内部失败结构

```json
{
  "ok": false,
  "status": "failed",
  "error": {
    "code": "PLUGIN_CONFIG_INVALID",
    "message": "响应成功条件无效",
    "retryable": false
  }
}
```

内部错误响应不得包含认证信息或远程原始响应体。

## 13. 完整模板一：GLM 知识库

> 这是通用 HTTP 适配示例，不代表 GLM 官方接口定义。URL、鉴权字段、成功码和响应路径必须按实际服务修改。

```json
{
  "spec_version": "0.1",
  "id": "glm-knowledge",
  "name": "GLM 知识库",
  "version": "1.0.0",
  "kind": "http",
  "description": "将 OhMyWx 知识检索请求映射到用户已有的 GLM 知识库服务。",
  "secrets": {
    "api_key": {
      "type": "string",
      "required": true,
      "write_only": true
    }
  },
  "transport": {
    "method": "POST",
    "url": "https://glm-kb.example/search",
    "headers": {
      "Content-Type": "application/json",
      "Authorization": "Bearer ${secret.api_key}"
    },
    "timeout_ms": 4000,
    "follow_redirects": false
  },
  "operations": {
    "knowledge.search": {
      "timeout_ms": 5000,
      "max_response_bytes": 1048576,
      "request": {
        "json": {
          "query": "{{input.query}}",
          "top_k": "{{input.top_k}}"
        }
      },
      "response": {
        "success": {
          "all": [
            {
              "pointer": "/code",
              "operator": "eq",
              "value": 100
            }
          ]
        },
        "error_message_pointer": "/message",
        "errors": [
          {
            "when": {
              "pointer": "/code",
              "operator": "eq",
              "value": 42900
            },
            "code": "RATE_LIMITED",
            "retryable": true
          }
        ],
        "documents": {
          "items_pointer": "/data/items",
          "max_items": 10,
          "fields": {
            "title": {
              "pointer": "/title"
            },
            "text": {
              "pointer": "/content",
              "required": true
            },
            "source": {
              "literal": "GLM"
            },
            "score": {
              "pointer": "/score"
            }
          }
        }
      }
    }
  }
}
```

员工绑定示例：

```json
{
  "id": "binding_glm_sales",
  "plugin_id": "glm-knowledge",
  "operation": "knowledge.search",
  "enabled": true,
  "mode": "merge",
  "sources": ["auto", "manual"],
  "data_scopes": [],
  "options": {
    "top_k": 5,
    "recent_messages": 0
  }
}
```

此绑定只发送检索词和 top_k。若模板增加 `{{agent.name}}` 或其他员工字段，必须同步开放 `agent.basic`，并调整预览结构；不能通过未注册路径绕过授权。

## 14. 完整模板二：飞书群机器人

> 该模板用于飞书群自定义机器人 Webhook。Webhook token 位于 URL Path，真实 token 必须保存到 Keychain。模板默认只使用各事件的必需业务字段，因此不要求额外数据授权。

```json
{
  "spec_version": "0.1",
  "id": "feishu-webhook",
  "name": "飞书群机器人",
  "version": "1.0.0",
  "kind": "http",
  "description": "把回复建议、日程候选或已创建日程推送到一个飞书群。",
  "secrets": {
    "webhook_token": {
      "type": "string",
      "required": true,
      "write_only": true
    }
  },
  "transport": {
    "method": "POST",
    "url": "https://open.feishu.cn/open-apis/bot/v2/hook/${secret.webhook_token}",
    "headers": {
      "Content-Type": "application/json"
    },
    "timeout_ms": 10000,
    "follow_redirects": false
  },
  "operations": {
    "suggestion.generated": {
      "max_response_bytes": 65536,
      "request": {
        "json": {
          "msg_type": "text",
          "content": {
            "text": "【OhMyWx 回复建议】\n回复：{{event.data.items.0.reply}}\n理由：{{event.data.items.0.reason}}"
          }
        }
      },
      "response": {
        "success": {
          "all": [
            {
              "pointer": "/code",
              "operator": "eq",
              "value": 0
            }
          ]
        },
        "error_message_pointer": "/msg"
      }
    },
    "reminder.generated": {
      "max_response_bytes": 65536,
      "request": {
        "json": {
          "msg_type": "text",
          "content": {
            "text": "【OhMyWx 日程候选】\n标题：{{event.data.title}}\n时间：{{event.data.datetime}}\n操作：{{event.data.op}}"
          }
        }
      },
      "response": {
        "success": {
          "all": [
            {
              "pointer": "/code",
              "operator": "eq",
              "value": 0
            }
          ]
        },
        "error_message_pointer": "/msg"
      }
    },
    "calendar.created": {
      "timeout_ms": 12000,
      "max_response_bytes": 65536,
      "request": {
        "json": {
          "msg_type": "text",
          "content": {
            "text": "【OhMyWx 日程已创建】\n标题：{{event.data.title}}\n时间：{{event.data.datetime}}"
          }
        }
      },
      "response": {
        "success": {
          "all": [
            {
              "pointer": "/code",
              "operator": "eq",
              "value": 0
            }
          ]
        },
        "error_message_pointer": "/msg"
      }
    }
  }
}
```

员工绑定示例：

```json
{
  "id": "binding_feishu_calendar",
  "plugin_id": "feishu-webhook",
  "operation": "calendar.created",
  "enabled": true,
  "sources": ["auto", "command"],
  "data_scopes": [],
  "options": {}
}
```

如果用户需要在消息中增加 AI 员工名称、联系人、日程备注或原消息，必须同时修改模板和 `data_scopes`。例如增加日程备注时：

```json
{
  "data_scopes": ["calendar.notes"]
}
```

并在请求文本中增加：

```text
备注：{{event.data.notes}}
```

## 15. 保存、测试与启用校验清单

### 15.1 保存插件时

- 顶层字段、ID、版本和操作名符合协议。
- 至少一个密钥声明，并且至少一个密钥用于 Header、Query 或 Path。
- 不包含真实密钥，不包含 JSON Body 密钥占位符。
- URL、Header、方法和禁止字段校验通过。
- 每个操作的超时、响应大小、成功条件和映射合法。
- 知识操作具有 `documents`；事件操作不具有 `documents`。
- 所有 JSON Pointer、业务变量和密钥引用可以解析。

### 15.2 保存员工绑定时

- 插件存在，操作已由插件声明。
- 操作、来源、知识和事件字段组合合法。
- `data_scopes` 属于该操作的可选范围，无重复项。
- 模板引用的每个可选字段均已授权。
- `recent_messages` 与 `conversation.recent` 一致。
- 同一员工内不存在相同 `plugin_id + operation` 的重复绑定。

### 15.3 测试插件时

- 使用合成数据，不使用真实聊天、联系人或日程。
- 使用真实 Keychain 密钥验证鉴权，但日志必须脱敏。
- 展示目标域名、数据预览、耗时、HTTP 状态、归一化结果和脱敏错误。
- 测试知识插件时校验文档映射；测试事件插件时校验成功条件，但不生成真实业务事件。

### 15.4 启用前

- 用户已看到“哪些字段会发送到哪个域名”的预览。
- 非本机 HTTP 的明文传输警告已展示。
- 必需密钥已写入 Keychain且测试通过。
- 员工绑定与插件版本兼容；插件配置升级后需要重新校验绑定。

## 16. 版本兼容

- `spec_version=0.1` 表示首版草案，不保证跨版本自动兼容。
- 新增可选字段时保持 minor 版本向后兼容；改变字段语义、操作数据结构或成功条件语义时必须升级协议版本。
- 插件 `version` 用于用户配置迭代，不能替代 OhMyWx 的 `spec_version`。
- 运行时拒绝高于自身支持范围的 `spec_version`，不能忽略版本后继续执行。
