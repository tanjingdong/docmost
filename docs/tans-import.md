# tans-import 接口设计文档

> 设计日期：2026-08-01
> 分支：My-dev-base-on-0.95.0

## 1. 背景与目标

Docmost 已提供 `POST /api/pages/create` 接口，支持创建页面并接受 `json` / `markdown` / `html` 三种内容格式，但存在以下缺口：

| 需求 | 官方现状 |
|---|---|
| 标准 JSON 输入 | ✅ `create` 接口支持 `format: 'json'` |
| 指定文档创建时间（createdAt） | ❌ 无任何接口支持 |
| 指定最后修改时间（updatedAt） | ❌ 无任何接口支持 |
| 创建时指定标签（labels） | ❌ 只有创建后调 `labels/add` |
| 创建时指定任意元数据（metadata） | ❌ 只有创建后调 `update` 支持 |

**目标**：新增一个服务端接口，接受"外壳 JSON"（包含应用原生文档 JSON 及其他附加属性），一次调用创建一个完整的文档（内容 + 创建/修改时间 + 标签 + 元数据），为形形色色的批量导入场景提供统一入口。

## 2. 核心约束

**官方文件零修改**。这是本设计最重要的约束：

- 不修改任何官方源码文件（`apps/server/src/` 下官方提交的文件一律不动）
- 官方能力一律**复用（只调用不修改）**：`pageService.create`、`pageAccessService.validateCanEdit`、`spaceAbility`、`validateMetadata`、`labelRepo.findOrCreate`、`labelRepo.addLabelToPage` 等
- 需要复制改造的逻辑（如标签循环、权限校验判断）复制到自研文件中，并注明来源
- 唯一官方文件接触点：`app.module.ts` 的 `imports` 数组**新增一行**模块注册（纯增量，不改动任何现有行，merge 冲突概率极低）

这样保证将来 merge 官方新版本时无冲突，且二开质量不影响官方功能。

## 3. 总体设计：外壳 JSON + 分步处理

请求体采用"外壳 JSON"结构：`content` 字段承载**应用原生文档 JSON**（ProseMirror JSON，与编辑器、数据库 `pages.content` 列完全一致），外壳上附带原生 JSON 无法表达的其他属性（`createdAt`、`updatedAt`、`labels`、`metadata`）。

处理采用**分步写入**：

1. 第一步：写原生 JSON → 复用官方 `pageService.create`（内容校验、position 计算、watcher 等全复用）
2. 第二步：写其他数据 → `createdAt`、`updatedAt`、`metadata` 用 kysely 直接更新（自研，不触发事件、不刷新 updatedAt）；`labels` 复制官方循环逻辑

两步整体包裹在**一个数据库事务**中，任一步失败则全部回滚。

## 4. 接口定义

```
POST /api/pages/tansimport
Authorization: Bearer <登录JWT>
```

（`tans` 为开发者标记。）

### 4.1 请求体

```json
{
  "spaceId": "uuid",
  "title": "标题",
  "icon": "📄",
  "parentPageId": "uuid",
  "content": {
    "type": "doc",
    "content": [ ... ]
  },
  "createdAt": "2024-05-01T10:00:00Z",
  "updatedAt": "2024-06-15T08:30:00Z",
  "labels": ["标签1", "标签2"],
  "metadata": {
    "作者": { "value": "张三", "type": "text" }
  }
}
```

### 4.2 字段说明

| 字段 | 必填 | 校验 | 说明 |
|---|---|---|---|
| `spaceId` | ✅ | UUID | 目标空间 |
| `title` | — | 字符串 | 文档标题，缺省时显示为 "untitled"（与官方 `getPageTitle` 行为一致） |
| `icon` | — | 字符串 | 页面图标 emoji |
| `parentPageId` | — | UUID | 父页面，支持层级结构；必须与 `spaceId` 同空间 |
| `content` | — | 应用原生文档 JSON（`jsonToNode` 校验） | 缺省 = 空文档 |
| `createdAt` | — | 合法 ISO 8601 时间 | 🆕 指定文档创建时间；未提供 `updatedAt` 时，`updatedAt` 跟随 `createdAt` |
| `updatedAt` | — | 合法 ISO 8601 时间 | 🆕 指定最后修改时间；与 `createdAt` 同时提供时校验 `updatedAt >= createdAt`；未提供 `createdAt` 时 `createdAt` 保持导入时刻 |
| `labels` | — | 字符串数组，≤25 个，unicode 校验与官方 `AddLabelsDto` 一致 | 🆕 创建时直接打标签，按名自动创建或复用 |
| `metadata` | — | ≤50 项，校验复用官方 `validateMetadata` | 🆕 任意元数据，`type` 支持 `text` / `number` / `boolean` / `date` |

### 4.3 响应

与官方 `create` 接口响应一致：创建的页面对象（含 `id`、`slugId`、`title`、`spaceId`、`parentPageId`、`content`、`permissions` 等）。

## 5. 分步处理流程（事务原子）

整体使用官方 `executeTx` 包裹，任一环节抛错则全部回滚：

| 步骤 | 写入内容 | 实现方式 |
|---|---|---|
| ① 权限校验 | — | 有 `parentPageId`：复用官方 `pageAccessService.validateCanEdit`（404/403 与官方一致）；无：复用官方 `spaceAbility.createForUser` 校验 `SpaceCaslAction.Create` |
| ② 创建页面（写原生 JSON） | content / title / icon / parentPageId / position / watcher | 复用官方 `pageService.create(userId, workspaceId, dto, trx)` |
| ③ 写时间 | `createdAt` / `updatedAt` | 自研：`dbOrTx(db, trx).updateTable('pages').set({ createdAt, updatedAt })` —— 绕过官方 `updatePage`（它会强制刷新 updatedAt 并触发事件）；按第 4.2 节联动规则取值 |
| ④ 写元数据 | `metadata` | 复用官方 `validateMetadata` 校验 + 自研 kysely 更新（同上，带 trx） |
| ⑤ 写标签 | `labels` | 复制官方 `addLabelsToPage` 循环（官方方法内部自开事务、不接受外部 trx）：`labelRepo.findOrCreate(name, workspaceId, LabelType.PAGE, trx)` + `labelRepo.addLabelToPage(pageId, label.id, trx)` |

### 5.1 标签写入（复制来源说明）

官方 `labelService.addLabelsToPage`（`apps/server/src/core/label/label.service.ts`）内部自行开启事务，无法放入外部事务。因此在自研 service 中复制其循环逻辑，改用支持 `trx` 参数的官方 repo 方法：

```ts
for (const name of dto.labels) {
  const label = await this.labelRepo.findOrCreate(name.trim(), workspaceId, LabelType.PAGE, trx);
  await this.labelRepo.addLabelToPage(page.id, label.id, trx);
}
```

## 6. 应用原生文档 JSON 结构参考（常用节点）

`content` 字段直接使用应用内部结构（TipTap / ProseMirror JSON），以下为常用节点写法：

### 6.1 根节点

```json
{ "type": "doc", "content": [ ... ] }
```

### 6.2 段落与文本

```json
{ "type": "paragraph", "content": [ { "type": "text", "text": "普通文本" } ] }
```

### 6.3 标题

```json
{ "type": "heading", "attrs": { "level": 2 }, "content": [ { "type": "text", "text": "二级标题" } ] }
```

### 6.4 加粗 / 斜体（marks）

```json
{
  "type": "paragraph",
  "content": [
    { "type": "text", "text": "加粗", "marks": [ { "type": "bold" } ] },
    { "type": "text", "text": " 和 ", "marks": [] },
    { "type": "text", "text": "斜体", "marks": [ { "type": "italic" } ] }
  ]
}
```

### 6.5 链接

```json
{
  "type": "paragraph",
  "content": [
    { "type": "text", "text": "链接文字", "marks": [ { "type": "link", "attrs": { "href": "https://example.com" } } ] }
  ]
}
```

### 6.6 无序 / 有序列表

```json
{
  "type": "bulletList",
  "content": [
    { "type": "listItem", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "第一项" } ] } ] }
  ]
}
```

```json
{
  "type": "orderedList",
  "attrs": { "start": 1 },
  "content": [ ... ]
}
```

### 6.7 代码块

```json
{ "type": "codeBlock", "attrs": { "language": "typescript" }, "content": [ { "type": "text", "text": "const a = 1;" } ] }
```

### 6.8 引用

```json
{ "type": "blockquote", "content": [ { "type": "paragraph", "content": [ { "type": "text", "text": "引用内容" } ] } ] }
```

### 6.9 分隔线

```json
{ "type": "horizontalRule" }
```

### 6.10 表格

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

### 6.11 图片

```json
{
  "type": "image",
  "attrs": { "src": "https://example.com/img.png", "alt": "说明", "title": "" }
}
```

> 完整的节点/属性定义以编辑器扩展（`packages/editor-ext`）为准。调用方可参照官方导入模块（`apps/server/src/integrations/import/`）中 markdown/html → JSON 的转换实现。

## 7. 错误处理

| 状态码 | 场景 | 消息来源 |
|---|---|---|
| `400` | `content` 非法（`jsonToNode` 校验失败） | 官方 |
| `400` | `metadata` 非法 | 官方 `validateMetadata` 消息 |
| `400` | `labels` 非法（格式/数量超限） | 官方 `AddLabelsDto` 校验规则（复制到自研 DTO） |
| `400` | `createdAt` / `updatedAt` 非合法 ISO 时间 | 自研 DTO 校验 |
| `400` | `updatedAt` 早于 `createdAt`（两者同时提供时） | 自研 DTO 校验 |
| `403` | 无空间/父页面权限 | 官方 |
| `404` | 父页面不存在或不在同空间 | 官方 |

## 8. 文件清单（全部自研，官方文件零修改）

```
apps/server/src/integrations/tans-import/
├── tans-import.module.ts      # imports: PageModule, LabelModule, PageAccessModule 等
├── tans-import.controller.ts  # @Controller('pages') + @Post('tansimport')
├── tans-import.service.ts     # 事务编排（第 5 节流程）
└── dto/
    └── tans-import-page.dto.ts # 复制 CreatePageDto + createdAt/labels/metadata
```

注册：`app.module.ts` `imports` 数组新增 `TansImportModule` 一行（纯增量）。

## 9. 测试计划

参照 `apps/server/test/` 现有测试写法（如 `transclusion.controller.spec.ts`）新增接口测试：

1. **正常创建**：仅 `spaceId` + `title`，content 缺省（空文档）创建成功
2. **全字段创建**：带 `content`（原生 JSON）+ `createdAt` + `updatedAt` + `labels` + `metadata`，创建后回读数据库验证均已落库
3. **时间联动**：只给 `createdAt` → `updatedAt` 跟随；`updatedAt` 早于 `createdAt` → `400`
4. **权限拒绝**：无权限用户 → `403`
5. **父页面校验**：父页面不存在 → `404`
6. **非法输入**：非法 metadata / 非法时间 / 非法 content → `400`
7. **事务回滚验证**：构造标签写入失败场景，断言页面也未创建成功

## 10. 不做的事（YAGNI）

- 不做批量/树形导入（一次调多篇）——未来有真实需求时再扩展
- 不做简化 JSON 结构转换层——调用方（转换器）负责产出应用原生 JSON
- 不做前端界面——接口面向脚本/转换器调用
- 不做 API Key 鉴权——沿用官方登录 JWT 鉴权（API Key 属于官方企业版功能）
