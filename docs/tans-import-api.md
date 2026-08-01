# tans-import 接口调用文档

> 面向调用方（脚本、转换器开发者）。接口用于**一步创建完整文档**：内容 + 创建/修改时间 + 标签 + 元数据。
> 服务端源码位于 `apps/server/src/integrations/tans-import/`。

## 1. 接口概览

```
POST /api/pages/tansimport
Content-Type: application/json
Authorization: Bearer <JWT>
```

**一句话定位**：把一份"外壳 JSON"（`content` 字段承载应用原生文档结构，外加时间/标签/元数据等附加属性）原子地写入为 Docmost 中的一篇新文档。

**典型使用场景**：为各种来源（Markdown 文件、HTML 抓取、Confluence/Notion 导出、Word 文档……）编写转换器，将源格式转为本接口要求的 JSON 后调用。转换器只需关心"生成 JSON"，无需关心落库细节。

## 2. 鉴权

接口使用与 Docmost 其他接口相同的登录鉴权（`JwtAuthGuard`），**不支持匿名调用**。

**获取 token**：

```bash
curl -X POST http://<主机>:<端口>/api/auth/login \
  -H "Content-Type: application/json" \
  -d '{"email": "你的邮箱", "password": "你的密码"}'
```

响应中取 JWT（cookie `authToken` 或响应体的 token 字段），后续调用以 `Authorization: Bearer <JWT>` 传入。

**权限要求**：
- 无 `parentPageId`：目标空间内需要 **Create Page** 权限（空间成员及以上）
- 有 `parentPageId`：对父页面需要 **编辑权限**

## 3. 请求体（外壳 JSON）

```json
{
  "spaceId": "3c1c4b7e-1a2b-4c3d-8e4f-5a6b7c8d9e0f",
  "title": "我的文档",
  "icon": "📄",
  "parentPageId": "9f2a1b3c-4d5e-4f6a-8b7c-1d2e3f4a5b6c",
  "content": {
    "type": "doc",
    "content": [
      {
        "type": "heading",
        "attrs": { "level": 1 },
        "content": [ { "type": "text", "text": "一级标题" } ]
      },
      {
        "type": "paragraph",
        "content": [ { "type": "text", "text": "正文内容" } ]
      }
    ]
  },
  "createdAt": "2024-05-01T10:00:00.000Z",
  "updatedAt": "2024-06-15T08:30:00.000Z",
  "labels": ["知识库", "产品文档"],
  "metadata": {
    "作者": { "value": "张三", "type": "text" },
    "优先级": { "value": "1", "type": "number" },
    "发布": { "value": "true", "type": "boolean" },
    "截止日期": { "value": "2024-12-31", "type": "date" }
  }
}
```

## 4. 字段说明

| 字段 | 必填 | 类型/格式 | 说明 |
|---|---|---|---|
| `spaceId` | ✅ | UUID | 目标空间 ID（转换器需事先获取，见 §8） |
| `title` | — | 字符串 | 文档标题；缺省显示为 "untitled" |
| `icon` | — | 字符串 | 页面图标（emoji） |
| `parentPageId` | — | UUID | 父页面 ID，创建子文档；必须与 `spaceId` 同空间 |
| `content` | — | 对象 | **应用原生文档结构**（ProseMirror JSON，见 §5）；缺省 = 空文档 |
| `createdAt` | — | ISO 8601 | 指定文档创建时间（保留原时间线） |
| `updatedAt` | — | ISO 8601 | 指定最后修改时间；详见 §6 联动规则 |
| `labels` | — | 字符串数组（≤25） | 标签；按名自动创建或复用；名称仅允许字母、数字、连字符 `-`、下划线 `_`、波浪号 `~`（**不能以 `~` 开头**），支持中文等 unicode 字符，单个 ≤100 字符 |
| `metadata` | — | 对象（≤50 项） | 任意元数据，见下 |

**metadata 结构**：`{ "<键>": { "value": "<字符串>", "type": "<类型>" } }`

- `type` 支持：`text`（≤1000 字符）、`number`（数字字符串，可空串）、`boolean`（`"true"`/`"false"`，可空串）、`date`（`YYYY-MM-DD`，可空串）
- 键名 ≤100 字符，不可为空

## 5. content 结构参考（应用原生文档 JSON）

`content` 使用 Docmost 编辑器（TipTap/ProseMirror）的原生结构，与编辑器内保存的文档完全一致。根节点固定为 `{"type": "doc", "content": [...]}`。

### 5.1 段落与文本

```json
{ "type": "paragraph", "content": [ { "type": "text", "text": "普通文本" } ] }
```

### 5.2 标题

```json
{ "type": "heading", "attrs": { "level": 2 }, "content": [ { "type": "text", "text": "二级标题" } ] }
```

### 5.3 加粗 / 斜体（marks）

```json
{
  "type": "paragraph",
  "content": [
    { "type": "text", "text": "加粗", "marks": [ { "type": "bold" } ] },
    { "type": "text", "text": " 和 " },
    { "type": "text", "text": "斜体", "marks": [ { "type": "italic" } ] }
  ]
}
```

### 5.4 链接

```json
{
  "type": "paragraph",
  "content": [
    { "type": "text", "text": "链接文字", "marks": [ { "type": "link", "attrs": { "href": "https://example.com" } } ] }
  ]
}
```

### 5.5 无序 / 有序列表

```json
{
  "type": "bulletList",
  "content": [
    { "type": "listItem", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "第一项" } ] } ] }
  ]
}
```

```json
{ "type": "orderedList", "attrs": { "start": 1 }, "content": [ /* 同 listItem */ ] }
```

### 5.6 代码块

```json
{ "type": "codeBlock", "attrs": { "language": "typescript" }, "content": [ { "type": "text", "text": "const a = 1;" } ] }
```

### 5.7 引用

```json
{ "type": "blockquote", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "引用内容" } ] } ] }
```

### 5.8 分隔线

```json
{ "type": "horizontalRule" }
```

### 5.9 表格

```json
{
  "type": "table",
  "content": [
    {
      "type": "tableRow",
      "content": [
        { "type": "tableHeader", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "表头" } ] } ] },
        { "type": "tableCell", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "单元格" } ] } ] }
      ]
    }
  ]
}
```

### 5.10 图片

```json
{
  "type": "image",
  "attrs": { "src": "https://example.com/img.png", "alt": "说明", "title": "" }
}
```

> 完整的节点/属性定义以编辑器扩展为准（`packages/editor-ext`）。也可先在 Docmost 中手工编辑一篇文档，通过 `/api/pages/info`（format 传 `json`）拿到其原生 JSON 作为参照。

## 6. 时间联动规则

| 传入情况 | 结果 |
|---|---|
| 只给 `createdAt` | `updatedAt` 自动跟随 `createdAt`（保留原时间线） |
| 只给 `updatedAt` | `createdAt` 为导入时刻 |
| 两者都给 | 分别写入；校验 `updatedAt >= createdAt`，否则 400 |
| 都不给 | 均为导入时刻（默认行为） |

## 7. 响应

成功（HTTP 200）返回**创建后的完整页面对象**（含 `id`、`slugId`、`title`、`content`、`createdAt`、`updatedAt`、`metadata` 等——时间与元数据为**实际写入值**）。

```json
{
  "id": "019fbc5b-d58f-7098-8d14-6b2177f7e330",
  "slugId": "4PNQivej9p",
  "title": "我的文档",
  "spaceId": "3c1c4b7e-...",
  "content": { "type": "doc", "content": [ ... ] },
  "createdAt": "2024-05-01T10:00:00.000Z",
  "updatedAt": "2024-06-15T08:30:00.000Z",
  "metadata": { ... }
}
```

页面 URL 规则：`/s/<空间slug>/p/<标题-slug>-<slugId>`（可在空间页中查看）。

## 8. 错误码

| 状态码 | 场景 | 说明 |
|---|---|---|
| `400` | 请求体非法 | 字段校验失败（`spaceId` 非 UUID、`createdAt` 非 ISO 时间、`labels` 超 25 个或含非法字符、`metadata` 结构非法、`content` 不是合法文档结构等），响应体含具体错误信息 |
| `400` | `updatedAt` 早于 `createdAt` | 时间顺序矛盾 |
| `403` | 无权限 | 目标空间无 Create Page 权限，或父页面无编辑权限 |
| `404` | 父页面不存在 | `parentPageId` 无效、已删除，或与 `spaceId` 不在同一空间 |
| `404` | 空间不存在/不可访问 | `spaceId` 无效或无该空间任何角色 |

**事务原子性**：请求要么整体成功（页面 + 时间 + 标签 + 元数据全部写入），要么整体失败（无任何残留）。调用方可放心重试。

## 9. 调用示例

### 9.1 一次性调用

```bash
curl -X POST http://127.0.0.1:3000/api/pages/tansimport \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <JWT>" \
  -d '{
    "spaceId": "<空间ID>",
    "title": "导入示例",
    "content": {
      "type": "doc",
      "content": [
        { "type": "paragraph", "content": [ { "type": "text", "text": "导入的内容" } ] }
      ]
    },
    "createdAt": "2023-12-01T09:00:00.000Z",
    "labels": ["导入"],
    "metadata": { "来源": { "value": "脚本", "type": "text" } }
  }'
```

### 9.2 批量导入（转换器模式）

一次调用只创建一篇文档。批量导入 = 循环调用（每篇一个请求）。层级结构通过 `parentPageId` 表达（先创建父文档，用返回的 `id` 作为子文档的 `parentPageId`）。

```python
# 伪代码示例
import requests

BASE = "http://127.0.0.1:3000"
token = login(BASE, email, password)
headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}

def import_markdown(space_id, title, md_text, created_at=None, parent_id=None):
    doc_json = markdown_to_prosemirror(md_text)   # 你的转换器：md → 原生 JSON
    payload = {
        "spaceId": space_id,
        "title": title,
        "content": doc_json,
        "parentPageId": parent_id,
        "createdAt": created_at,
    }
    resp = requests.post(f"{BASE}/api/pages/tansimport", json=payload, headers=headers)
    resp.raise_for_status()
    return resp.json()["id"]  # 供子文档作为 parentPageId
```

## 10. 转换器编写指南

转换器的职责边界：**把"源格式"翻译为"本接口的 JSON"**，翻译之外的一切（存储、索引、权限、时间线）由接口完成。

1. **确定目标空间**：调用方需要事先知道 `spaceId`（可通过 Docmost 界面 URL `/s/<slug>` 或 API 获取）。可建议调用方将 `spaceId` 作为配置项。
2. **内容转换**：将源格式解析为 §5 的节点结构。
   - Markdown → JSON：可使用 TipTap 生态的 markdown 解析器（本项目服务端 `apps/server/src/integrations/import/` 中已有 markdown/html → JSON 的官方转换逻辑可参考）
   - HTML → JSON：先用 HTML 解析器清理（sanitize）再映射节点
   - 表格/图片/链接等特殊节点：按 §5.9/§5.10/§5.4 结构生成，注意 attrs 字段与官方一致
3. **属性填充**：
   - 保留原时间线 → 传 `createdAt`（`updatedAt` 自动跟随）
   - 分类 → 传 `labels`（可复用已有标签名，同名自动复用不重复创建）
   - 来源信息/业务字段 → 传 `metadata`
4. **批量与层级**：先导入父文档取 `id`，再导入子文档传 `parentPageId`；并发导入需注意同一父文档下的顺序（接口按请求完成顺序自动排序）。
5. **错误处理**：4xx 响应体含具体校验错误，逐条修复后重试整个请求（原子性保证无残留）。

## 11. 限制

- 单请求单文档（批量 = 循环调用）
- `content` 只接受应用原生 JSON，**不支持** Markdown/HTML 字符串（格式转换由转换器负责）
- 标签 ≤25 个/文档、元数据 ≤50 项/文档
- 鉴权沿用登录 JWT（无独立 API Key；如需长期自动运行，用服务账号并妥善保管 token）
