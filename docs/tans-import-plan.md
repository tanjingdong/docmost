# tans-import 接口实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 新增 `POST /api/pages/tansimport` 服务端接口：接收外壳 JSON（应用原生文档 JSON + createdAt/updatedAt/labels/metadata），事务原子地一步创建完整文档。

**Architecture:** 在 `apps/server/src/integrations/tans-import/` 下新建独立模块（DTO → Service → Controller → Module），全部自研文件。官方能力一律复用（只调用不修改）：`pageService.create` 写内容、`labelRepo.findOrCreate`/`addLabelToPage` 写标签、kysely 直更时间与元数据。整体用 `executeTx` 包裹，任一步失败全部回滚。

**Tech Stack:** NestJS 10、Kysely（事务）、class-validator（DTO 校验）、Jest（单元测试）、pnpm monorepo。

**规格文档:** `docs/tans-import.md`（设计文档，实现前先通读）

## Global Constraints

- **官方文件零修改**：除 `app.module.ts` imports 数组新增一行注册外，不触碰任何官方源码文件（`apps/server/src/` 下官方提交的文件一律不动）。官方能力只调用不修改。
- 代码、注释、提交信息全部使用中文。
- `content` 只接受应用原生 ProseMirror JSON（对象），不提供 `format` 字段。
- 时间联动规则：`createdAt`/`updatedAt` 各自可选；两者都给时校验 `updatedAt >= createdAt`；只给 `createdAt` 时 `updatedAt` 跟随 `createdAt`。
- `labels`：字符串数组 ≤25 个，unicode 校验规则与官方 `AddLabelsDto` 一致。
- `metadata`：≤50 项，校验复用官方 `validateMetadata`（服务端抛 `BadRequestException`）。
- 测试参照官方 `transclusion.controller.spec.ts` 的写法：`Test.createTestingModule` + mock + `overrideGuard(JwtAuthGuard)`。

---

### Task 1: DTO — tans-import-page.dto.ts 与校验测试

**Files:**
- Create: `apps/server/src/integrations/tans-import/dto/tans-import-page.dto.ts`
- Test: `apps/server/src/integrations/tans-import/spec/tans-import-page.dto.spec.ts`

**Interfaces:**
- Produces: `TansImportPageDto`（class，含字段 `spaceId`(必填 UUID)、`title?`、`icon?`、`parentPageId?`(UUID)、`content?`(object)、`createdAt?`(ISO8601)、`updatedAt?`(ISO8601)、`labels?`(string[])、`metadata?`(object)）

- [ ] **Step 1: 写失败测试**

创建 `apps/server/src/integrations/tans-import/spec/tans-import-page.dto.spec.ts`：

```ts
import { plainToInstance } from 'class-transformer';
import { validate } from 'class-validator';
import { TansImportPageDto } from '../dto/tans-import-page.dto';

describe('TansImportPageDto', () => {
  const validBody = {
    spaceId: '11111111-1111-1111-1111-111111111111',
    title: '测试文档',
    icon: '📄',
    parentPageId: '22222222-2222-2222-2222-222222222222',
    content: { type: 'doc', content: [] },
    createdAt: '2024-05-01T10:00:00.000Z',
    updatedAt: '2024-06-15T08:30:00.000Z',
    labels: ['标签1', 'label-2'],
    metadata: { 作者: { value: '张三', type: 'text' } },
  };

  it('接受合法的完整请求体', async () => {
    const errors = await validate(plainToInstance(TansImportPageDto, validBody));
    expect(errors).toEqual([]);
  });

  it('spaceId 必填且必须是 UUID', async () => {
    const errors = await validate(
      plainToInstance(TansImportPageDto, { ...validBody, spaceId: 'bad-id' }),
    );
    expect(errors.some((e) => e.property === 'spaceId')).toBe(true);
  });

  it('labels 数量不能超过 25 个', async () => {
    const errors = await validate(
      plainToInstance(TansImportPageDto, {
        ...validBody,
        labels: Array.from({ length: 26 }, (_, i) => `标签${i}`),
      }),
    );
    expect(errors.some((e) => e.property === 'labels')).toBe(true);
  });

  it('labels 名称不能以波浪号开头', async () => {
    const errors = await validate(
      plainToInstance(TansImportPageDto, {
        ...validBody,
        labels: ['~bad-label'],
      }),
    );
    expect(errors.some((e) => e.property === 'labels')).toBe(true);
  });

  it('createdAt / updatedAt 必须是合法 ISO 时间', async () => {
    const errors = await validate(
      plainToInstance(TansImportPageDto, { ...validBody, createdAt: '昨天' }),
    );
    expect(errors.some((e) => e.property === 'createdAt')).toBe(true);
  });
});
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import-page.dto.spec.ts`
Expected: FAIL（模块 `tans-import-page.dto` 不存在）

- [ ] **Step 3: 实现 DTO**

创建 `apps/server/src/integrations/tans-import/dto/tans-import-page.dto.ts`：

```ts
import { Transform } from 'class-transformer';
import {
  ArrayMaxSize,
  IsArray,
  IsISO8601,
  IsNotEmpty,
  IsObject,
  IsOptional,
  IsString,
  IsUUID,
  Matches,
  MaxLength,
} from 'class-validator';

export class TansImportPageDto {
  @IsUUID()
  spaceId: string;

  @IsOptional()
  @IsString()
  title?: string;

  @IsOptional()
  @IsString()
  icon?: string;

  @IsOptional()
  @IsUUID()
  parentPageId?: string;

  /** 应用原生 ProseMirror JSON（{type:'doc', content:[...]}），缺省 = 空文档 */
  @IsOptional()
  @IsObject()
  content?: object;

  /** 指定文档创建时间（ISO 8601） */
  @IsOptional()
  @IsISO8601()
  createdAt?: string;

  /** 指定最后修改时间（ISO 8601）；与 createdAt 的先后关系在 service 层校验 */
  @IsOptional()
  @IsISO8601()
  updatedAt?: string;

  /** 创建时直接打标签，最多 25 个；unicode 校验规则与官方 AddLabelsDto 一致 */
  @IsOptional()
  @IsArray()
  @ArrayMaxSize(25)
  @IsString({ each: true })
  @IsNotEmpty({ each: true })
  @Transform(({ value }) =>
    Array.isArray(value) ? value.map((n: string) => n.trim()) : value,
  )
  @MaxLength(100, { each: true })
  @Matches(/^[\p{L}\p{N}_-][\p{L}\p{N}_~-]*$/u, {
    each: true,
    message:
      '标签名称只能包含字母、数字、连字符、下划线和波浪号，且不能以波浪号开头',
  })
  labels?: string[];

  /** 任意元数据，最多 50 项；结构校验在 service 层复用官方 validateMetadata */
  @IsOptional()
  @IsObject()
  metadata?: object;
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import-page.dto.spec.ts`
Expected: PASS（5 个用例全过）

- [ ] **Step 5: 提交**

```bash
git add apps/server/src/integrations/tans-import/
git commit -m "feat: tans-import 请求 DTO 及校验测试"
```

---

### Task 2: Service — 事务分步写入

**Files:**
- Create: `apps/server/src/integrations/tans-import/tans-import.service.ts`
- Test: `apps/server/src/integrations/tans-import/spec/tans-import.service.spec.ts`

**Interfaces:**
- Consumes: `TansImportPageDto`（Task 1）；官方 `PageService.create(userId, workspaceId, createPageDto, trx?)`、`PageRepo`、`LabelRepo.findOrCreate(name, workspaceId, type, trx)`、`LabelRepo.addLabelToPage(pageId, labelId, trx)`、`validateMetadata`、`executeTx`、`dbOrTx`
- Produces: `TansImportService.importPage(userId: string, workspaceId: string, dto: TansImportPageDto): Promise<Page>`（`Page` 来自 `@docmost/db/types/entity.types`）

- [ ] **Step 1: 写失败测试**

创建 `apps/server/src/integrations/tans-import/spec/tans-import.service.spec.ts`：

```ts
import { Test } from '@nestjs/testing';
import { BadRequestException } from '@nestjs/common';
import { KYSELY_MODULE_CONNECTION_TOKEN } from 'nestjs-kysely';
import { TansImportService } from '../tans-import.service';
import { PageService } from '../../core/page/services/page.service';
import { PageRepo } from '../../database/repos/page/page.repo';
import { LabelRepo, LabelType } from '@docmost/db/repos/label/label.repo';
import { Page } from '@docmost/db/types/entity.types';

describe('TansImportService', () => {
  let service: TansImportService;
  let pageService: jest.Mocked<PageService>;
  let pageRepo: jest.Mocked<PageRepo>;
  let labelRepo: jest.Mocked<LabelRepo>;
  let trx: any;
  let db: any;

  const createdPage = {
    id: '33333333-3333-3333-3333-333333333333',
    title: '测试文档',
    spaceId: '11111111-1111-1111-1111-111111111111',
    workspaceId: '44444444-4444-4444-4444-444444444444',
    content: { type: 'doc', content: [] },
  } as Page;

  beforeEach(async () => {
    trx = {
      updateTable: jest.fn().mockReturnThis(),
      set: jest.fn().mockReturnThis(),
      where: jest.fn().mockReturnThis(),
      execute: jest.fn().mockResolvedValue(undefined),
    };
    db = { transaction: jest.fn().mockImplementation((cb) => cb(trx)) };

    pageService = {
      create: jest.fn().mockResolvedValue(createdPage),
    } as any;
    pageRepo = {} as any;
    labelRepo = {
      findOrCreate: jest
        .fn()
        .mockResolvedValue({ id: '55555555-5555-5555-5555-555555555555' }),
      addLabelToPage: jest.fn().mockResolvedValue(undefined),
    } as any;

    const module = await Test.createTestingModule({
      providers: [
        TansImportService,
        { provide: PageService, useValue: pageService },
        { provide: PageRepo, useValue: pageRepo },
        { provide: LabelRepo, useValue: labelRepo },
        { provide: KYSELY_MODULE_CONNECTION_TOKEN, useValue: db },
      ],
    }).compile();

    service = module.get(TansImportService);
  });

  const baseDto = () =>
    ({
      spaceId: createdPage.spaceId,
      title: '测试文档',
      content: { type: 'doc', content: [] },
    }) as any;

  it('创建页面并复用官方 create（format=json、带事务）', async () => {
    const result = await service.importPage('u1', 'w1', baseDto());
    expect(pageService.create).toHaveBeenCalledWith(
      'u1',
      'w1',
      expect.objectContaining({ format: 'json', spaceId: createdPage.spaceId }),
      trx,
    );
    expect(result.id).toBe(createdPage.id);
  });

  it('全字段：写入 createdAt/updatedAt/metadata，并循环写标签', async () => {
    const dto = {
      ...baseDto(),
      createdAt: '2024-05-01T10:00:00.000Z',
      updatedAt: '2024-06-15T08:30:00.000Z',
      labels: ['标签1', '标签2'],
      metadata: { 作者: { value: '张三', type: 'text' } },
    };
    await service.importPage('u1', 'w1', dto);

    expect(trx.updateTable).toHaveBeenCalledWith('pages');
    expect(trx.where).toHaveBeenCalledWith('id', '=', createdPage.id);
    const setArg = trx.set.mock.calls[0][0];
    expect(setArg.createdAt).toEqual(new Date('2024-05-01T10:00:00.000Z'));
    expect(setArg.updatedAt).toEqual(new Date('2024-06-15T08:30:00.000Z'));
    expect(setArg.metadata).toEqual(dto.metadata);

    expect(labelRepo.findOrCreate).toHaveBeenCalledTimes(2);
    expect(labelRepo.findOrCreate).toHaveBeenNthCalledWith(
      1,
      '标签1',
      'w1',
      LabelType.PAGE,
      trx,
    );
    expect(labelRepo.addLabelToPage).toHaveBeenCalledTimes(2);
  });

  it('只给 createdAt 时 updatedAt 跟随 createdAt', async () => {
    await service.importPage('u1', 'w1', {
      ...baseDto(),
      createdAt: '2024-05-01T10:00:00.000Z',
    });
    const setArg = trx.set.mock.calls[0][0];
    expect(setArg.createdAt).toEqual(new Date('2024-05-01T10:00:00.000Z'));
    expect(setArg.updatedAt).toEqual(new Date('2024-05-01T10:00:00.000Z'));
  });

  it('updatedAt 早于 createdAt 时抛 BadRequestException 且不创建页面', async () => {
    await expect(
      service.importPage('u1', 'w1', {
        ...baseDto(),
        createdAt: '2024-06-15T10:00:00.000Z',
        updatedAt: '2024-05-01T10:00:00.000Z',
      }),
    ).rejects.toBeInstanceOf(BadRequestException);
    expect(pageService.create).not.toHaveBeenCalled();
  });

  it('标签写入失败时事务回滚（错误向上传播）', async () => {
    labelRepo.findOrCreate.mockRejectedValueOnce(new Error('label failed'));
    await expect(
      service.importPage('u1', 'w1', { ...baseDto(), labels: ['标签1'] }),
    ).rejects.toThrow('label failed');
    expect(db.transaction).toHaveBeenCalled();
  });
});
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import.service.spec.ts`
Expected: FAIL（模块 `tans-import.service` 不存在）

- [ ] **Step 3: 实现 Service**

创建 `apps/server/src/integrations/tans-import/tans-import.service.ts`：

```ts
import {
  BadRequestException,
  Injectable,
} from '@nestjs/common';
import { InjectKysely } from 'nestjs-kysely';
import { KyselyDB, KyselyTransaction } from '@docmost/db/types/kysely.types';
import { Page, User, Workspace } from '@docmost/db/types/entity.types';
import { PageService } from '../../core/page/services/page.service';
import { PageRepo } from '../../database/repos/page/page.repo';
import { LabelRepo, LabelType } from '@docmost/db/repos/label/label.repo';
import {
  PageMetadata,
  validateMetadata,
} from '../../core/page/dto/page-metadata.dto';
import { dbOrTx, executeTx } from '../../database/utils';
import { TansImportPageDto } from './dto/tans-import-page.dto';

@Injectable()
export class TansImportService {
  constructor(
    private readonly pageService: PageService,
    private readonly pageRepo: PageRepo,
    private readonly labelRepo: LabelRepo,
    @InjectKysely() private readonly db: KyselyDB,
  ) {}

  /**
   * 分步写入（整体事务原子）：
   * ① 复用官方 create 写原生 JSON（内容校验、position、watcher 全复用）
   * ② 写时间（createdAt/updatedAt，按联动规则取值）
   * ③ 写元数据（复用官方 validateMetadata 校验）
   * ④ 写标签（复制官方 addLabelsToPage 循环，改用带 trx 的 repo 方法）
   */
  async importPage(
    userId: string,
    workspaceId: string,
    dto: TansImportPageDto,
  ): Promise<Page> {
    // 校验时间先后关系（仅两者都提供时）
    if (dto.createdAt && dto.updatedAt) {
      if (
        new Date(dto.updatedAt).getTime() < new Date(dto.createdAt).getTime()
      ) {
        throw new BadRequestException(
          'updatedAt must not be earlier than createdAt',
        );
      }
    }

    // 校验元数据结构（复用官方校验，非法时抛 BadRequestException）
    if (dto.metadata !== undefined) {
      validateMetadata(dto.metadata);
    }

    return executeTx(this.db, async (trx) => {
      // ① 创建页面：复用官方 create（内容解析、校验、position、watcher 全复用）
      const page = await this.pageService.create(
        userId,
        workspaceId,
        {
          title: dto.title,
          icon: dto.icon,
          parentPageId: dto.parentPageId,
          spaceId: dto.spaceId,
          content: dto.content,
          format: 'json',
        },
        trx,
      );

      // ②③ 写时间与元数据：直接 kysely 更新（绕过官方 updatePage，
      // 避免强制刷新 updatedAt 和触发 PAGE_UPDATED 事件）
      const setClause: Record<string, unknown> = {};
      if (dto.createdAt) {
        const createdAt = new Date(dto.createdAt);
        setClause.createdAt = createdAt;
        // 联动规则：只给 createdAt 时 updatedAt 跟随
        if (!dto.updatedAt) {
          setClause.updatedAt = createdAt;
        }
      }
      if (dto.updatedAt) {
        setClause.updatedAt = new Date(dto.updatedAt);
      }
      if (dto.metadata !== undefined) {
        setClause.metadata = dto.metadata as PageMetadata;
      }
      if (Object.keys(setClause).length > 0) {
        await dbOrTx(this.db, trx)
          .updateTable('pages')
          .set(setClause)
          .where('id', '=', page.id)
          .execute();
      }

      // ④ 写标签：复制官方 addLabelsToPage 的循环逻辑
      // （官方方法内部自开事务、不接受外部 trx，因此复制到此处改用带 trx 的 repo 方法）
      if (dto.labels?.length) {
        for (const name of dto.labels) {
          const label = await this.labelRepo.findOrCreate(
            name.trim(),
            workspaceId,
            LabelType.PAGE,
            trx,
          );
          await this.labelRepo.addLabelToPage(page.id, label.id, trx);
        }
      }

      return page;
    });
  }
}
```

> 注意：`@InjectKysely()` 的 provider token 是 `KYSELY_MODULE_CONNECTION_TOKEN`（nestjs-kysely 导出的常量），测试中用 `{ provide: KYSELY_MODULE_CONNECTION_TOKEN, useValue: db }` 覆盖。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import.service.spec.ts`
Expected: PASS（5 个用例全过）

- [ ] **Step 5: 提交**

```bash
git add apps/server/src/integrations/tans-import/
git commit -m "feat: tans-import 事务分步写入 service"
```

---

### Task 3: Controller — 权限校验与接口入口

**Files:**
- Create: `apps/server/src/integrations/tans-import/tans-import.controller.ts`
- Test: `apps/server/src/integrations/tans-import/spec/tans-import.controller.spec.ts`

**Interfaces:**
- Consumes: `TansImportService.importPage(userId, workspaceId, dto)`（Task 2）；官方 `PageRepo.findById(pageId)`、`SpaceAbilityFactory.createForUser(user, spaceId)`、`PageAccessService.validateCanEdit(page, user)`、`SpaceCaslAction`/`SpaceCaslSubject`
- Produces: `POST /api/pages/tansimport` 路由（`@Controller('pages')` + `@Post('tansimport')`，`@UseGuards(JwtAuthGuard)`），返回 `Page`

- [ ] **Step 1: 写失败测试**

创建 `apps/server/src/integrations/tans-import/spec/tans-import.controller.spec.ts`：

```ts
import { Test } from '@nestjs/testing';
import { ForbiddenException, NotFoundException } from '@nestjs/common';
import { TansImportController } from '../tans-import.controller';
import { TansImportService } from '../tans-import.service';
import { JwtAuthGuard } from '../../../common/guards/jwt-auth.guard';
import { PageRepo } from '../../../database/repos/page/page.repo';
import SpaceAbilityFactory from '../../../core/casl/abilities/space-ability.factory';
import { PageAccessService } from '../../../core/page/page-access/page-access.service';
import { Page } from '@docmost/db/types/entity.types';

describe('TansImportController', () => {
  let controller: TansImportController;
  let service: jest.Mocked<TansImportService>;
  let pageRepo: jest.Mocked<PageRepo>;
  let spaceAbility: { createForUser: jest.Mock };
  let pageAccessService: jest.Mocked<PageAccessService>;

  const user = { id: 'u1' } as any;
  const workspace = { id: 'w1' } as any;
  const spaceId = '11111111-1111-1111-1111-111111111111';
  const parentId = '22222222-2222-2222-2222-222222222222';
  const page = { id: '33333333-3333-3333-3333-333333333333', spaceId } as Page;

  beforeEach(async () => {
    service = { importPage: jest.fn().mockResolvedValue(page) } as any;
    pageRepo = { findById: jest.fn() } as any;
    spaceAbility = { createForUser: jest.fn() };
    pageAccessService = { validateCanEdit: jest.fn() } as any;

    const module = await Test.createTestingModule({
      controllers: [TansImportController],
      providers: [
        { provide: TansImportService, useValue: service },
        { provide: PageRepo, useValue: pageRepo },
        { provide: SpaceAbilityFactory, useValue: spaceAbility },
        { provide: PageAccessService, useValue: pageAccessService },
      ],
    })
      .overrideGuard(JwtAuthGuard)
      .useValue({ canActivate: () => true })
      .compile();

    controller = module.get(TansImportController);
  });

  const dto = (overrides = {}) => ({ spaceId, ...overrides }) as any;

  it('根级创建：校验空间 Create 权限后调用 service', async () => {
    spaceAbility.createForUser.mockResolvedValue({ cannot: () => false });
    const result = await controller.tansimport(dto(), user, workspace);
    expect(spaceAbility.createForUser).toHaveBeenCalledWith(user, spaceId);
    expect(service.importPage).toHaveBeenCalledWith('u1', 'w1', dto());
    expect(result).toEqual(page);
  });

  it('无空间权限时抛 ForbiddenException', async () => {
    spaceAbility.createForUser.mockResolvedValue({ cannot: () => true });
    await expect(controller.tansimport(dto(), user, workspace)).rejects.toBeInstanceOf(
      ForbiddenException,
    );
    expect(service.importPage).not.toHaveBeenCalled();
  });

  it('有父页面：校验父页面存在且校验编辑权限', async () => {
    spaceAbility.createForUser.mockResolvedValue({ cannot: () => false });
    pageRepo.findById.mockResolvedValue(page);
    await controller.tansimport(dto({ parentPageId: parentId }), user, workspace);
    expect(pageRepo.findById).toHaveBeenCalledWith(parentId);
    expect(pageAccessService.validateCanEdit).toHaveBeenCalledWith(page, user);
  });

  it('父页面不存在时抛 NotFoundException', async () => {
    pageRepo.findById.mockResolvedValue(null);
    await expect(
      controller.tansimport(dto({ parentPageId: parentId }), user, workspace),
    ).rejects.toBeInstanceOf(NotFoundException);
  });

  it('父页面与目标空间不一致时抛 NotFoundException', async () => {
    pageRepo.findById.mockResolvedValue({
      ...page,
      spaceId: '99999999-9999-9999-9999-999999999999',
    });
    await expect(
      controller.tansimport(dto({ parentPageId: parentId }), user, workspace),
    ).rejects.toBeInstanceOf(NotFoundException);
  });
});
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import.controller.spec.ts`
Expected: FAIL（模块 `tans-import.controller` 不存在）

- [ ] **Step 3: 实现 Controller**

创建 `apps/server/src/integrations/tans-import/tans-import.controller.ts`：

```ts
import {
  Controller,
  ForbiddenException,
  HttpCode,
  HttpStatus,
  NotFoundException,
  Post,
  Body,
  UseGuards,
} from '@nestjs/common';
import { TansImportService } from './tans-import.service';
import { TansImportPageDto } from './dto/tans-import-page.dto';
import { JwtAuthGuard } from '../../common/guards/jwt-auth.guard';
import { AuthUser } from '../../common/decorators/auth-user.decorator';
import { AuthWorkspace } from '../../common/decorators/auth-workspace.decorator';
import { Page, User, Workspace } from '@docmost/db/types/entity.types';
import { PageRepo } from '../../database/repos/page/page.repo';
import SpaceAbilityFactory from '../../core/casl/abilities/space-ability.factory';
import { PageAccessService } from '../../core/page/page-access/page-access.service';
import {
  SpaceCaslAction,
  SpaceCaslSubject,
} from '../../core/casl/interfaces/space-ability.type';

@UseGuards(JwtAuthGuard)
@Controller('pages')
export class TansImportController {
  constructor(
    private readonly tansImportService: TansImportService,
    private readonly pageRepo: PageRepo,
    private readonly spaceAbility: SpaceAbilityFactory,
    private readonly pageAccessService: PageAccessService,
  ) {}

  /**
   * 接受外壳 JSON，一步创建完整文档（内容 + 时间 + 标签 + 元数据）。
   * 权限校验逻辑与官方 POST /api/pages/create 一致（复制官方实现）。
   */
  @HttpCode(HttpStatus.OK)
  @Post('tansimport')
  async tansimport(
    @Body() dto: TansImportPageDto,
    @AuthUser() user: User,
    @AuthWorkspace() workspace: Workspace,
  ): Promise<Page> {
    if (dto.parentPageId) {
      // 创建在父页面下：校验父页面存在及编辑权限
      const parentPage = await this.pageRepo.findById(dto.parentPageId);
      if (
        !parentPage ||
        parentPage.deletedAt ||
        parentPage.spaceId !== dto.spaceId
      ) {
        throw new NotFoundException('Parent page not found');
      }
      await this.pageAccessService.validateCanEdit(parentPage, user);
    } else {
      // 根级创建：校验空间级 Create 权限
      const ability = await this.spaceAbility.createForUser(user, dto.spaceId);
      if (ability.cannot(SpaceCaslAction.Create, SpaceCaslSubject.Page)) {
        throw new ForbiddenException();
      }
    }

    return this.tansImportService.importPage(user.id, workspace.id, dto);
  }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd apps/server && npx jest src/integrations/tans-import/spec/tans-import.controller.spec.ts`
Expected: PASS（5 个用例全过）

- [ ] **Step 5: 提交**

```bash
git add apps/server/src/integrations/tans-import/
git commit -m "feat: tans-import 控制器（权限校验 + 接口入口）"
```

---

### Task 4: Module 注册与编译验证

**Files:**
- Create: `apps/server/src/integrations/tans-import/tans-import.module.ts`
- Modify: `apps/server/src/app.module.ts`（imports 数组新增一行，纯增量）

**Interfaces:**
- Consumes: `TansImportController`、`TansImportService`（Task 2/3）；官方 `PageModule`（exports `PageService`）
- Produces: 可启动的 `POST /api/pages/tansimport` 路由

- [ ] **Step 1: 创建 Module**

创建 `apps/server/src/integrations/tans-import/tans-import.module.ts`：

```ts
import { Module } from '@nestjs/common';
import { TansImportController } from './tans-import.controller';
import { TansImportService } from './tans-import.service';
import { PageModule } from '../../core/page/page.module';

@Module({
  controllers: [TansImportController],
  providers: [TansImportService],
  imports: [PageModule],
})
export class TansImportModule {}
```

> 说明：`PageRepo`、`LabelRepo`、`SpaceAbilityFactory`、`PageAccessService` 均由 `@Global()` 模块（DatabaseModule / CaslModule / PageAccessModule）提供，无需 import。

- [ ] **Step 2: 注册到 app.module.ts（唯一官方文件接触点，纯增量）**

修改 `apps/server/src/app.module.ts`：

1. 在第 19 行 `import { ImportModule } from './integrations/import/import.module';` 之后新增一行：

```ts
import { TansImportModule } from './integrations/tans-import/tans-import.module';
```

2. 在 imports 数组中 `ImportModule,` 行之后新增一行：

```ts
    ImportModule,
    TansImportModule,
```

- [ ] **Step 3: 运行全部单测确认无回归**

Run: `cd apps/server && npx jest src/integrations/tans-import/`
Expected: PASS（DTO + Service + Controller 全部用例）

- [ ] **Step 4: 编译验证**

Run: `cd apps/server && npm run build`
Expected: 构建成功、无 TypeScript 错误

- [ ] **Step 5: 提交**

```bash
git add apps/server/src/integrations/tans-import/ apps/server/src/app.module.ts
git commit -m "feat: 注册 tans-import 模块到应用"
```

---

### Task 5: 接口冒烟验证

**Files:**
- 无新增文件（手工验证）

**Interfaces:**
- Consumes: 已注册的 `POST /api/pages/tansimport`

- [ ] **Step 1: 启动服务**

Run: `cd apps/server && npm run start:dev`（或按项目现有方式启动，见 README / dev_tools）

- [ ] **Step 2: 登录获取 JWT**

用现有账号（或 `POST /api/auth/login`）登录，从响应中取得 `Authorization` token。

- [ ] **Step 3: 调用接口（全字段冒烟）**

```bash
curl -X POST http://localhost:3010/api/pages/tansimport \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <token>" \
  -d '{
    "spaceId": "<目标空间ID>",
    "title": "冒烟测试文档",
    "content": {
      "type": "doc",
      "content": [
        { "type": "heading", "attrs": { "level": 1 }, "content": [ { "type": "text", "text": "标题" } ] },
        { "type": "paragraph", "content": [ { "type": "text", "text": "正文内容" } ] }
      ]
    },
    "createdAt": "2024-05-01T10:00:00.000Z",
    "labels": ["冒烟标签"],
    "metadata": { "来源": { "value": "冒烟测试", "type": "text" } }
  }'
```

Expected: 200，返回页面对象（含 `id`、`slugId`、`content`）

- [ ] **Step 4: 在客户端界面验证**

打开 Docmost 界面，确认：
1. 新文档出现在目标空间，标题与内容正确渲染
2. 文档创建时间显示为 2024-05-01（非当前时间）
3. 标签"冒烟标签"已附加
4. 元数据"来源"在元数据面板可见

- [ ] **Step 5: 错误场景冒烟**

```bash
# 无权限空间 → 403；非法 createdAt → 400；updatedAt < createdAt → 400
curl -X POST http://localhost:3010/api/pages/tansimport \
  -H "Content-Type: application/json" -H "Authorization: Bearer <token>" \
  -d '{"spaceId": "<目标空间ID>", "createdAt": "2024-06-15T10:00:00.000Z", "updatedAt": "2024-05-01T10:00:00.000Z"}'
```

Expected: 400（updatedAt must not be earlier than createdAt）

- [ ] **Step 6: 提交（如有冒烟中发现的问题，先修复再提交；无问题则无提交）**

---

## 自审记录

**规格覆盖检查**（对照 `docs/tans-import.md`）：
- 4.1/4.2 接口定义与字段表 → Task 1（DTO）、Task 3（路由）
- 5 分步处理流程（事务原子） → Task 2（Service）
- 5.1 标签写入复制来源 → Task 2 注释说明
- 6 节点结构参考 → 设计文档已含，冒烟测试（Task 5）用其示例
- 7 错误处理 → Task 2（400 时间/元数据）、Task 3（403/404）、DTO 校验（400）
- 8 文件清单 → Task 1-4 创建
- 9 测试计划 → Task 1/2/3 单测 + Task 5 冒烟
- 10 不做的事（YAGNI） → 全部未实现 ✅
- 官方文件零修改 → 仅 app.module.ts 纯增量两处（Task 4）

**占位符检查**：无 TBD/TODO；每个步骤含完整代码与命令。

**类型一致性检查**：`importPage(userId, workspaceId, dto)` 在 Task 2 定义、Task 3 调用一致；`TansImportPageDto` 字段在 Task 1 定义、Task 2/3 使用一致；`KYSELY_MODULE_CONNECTION_TOKEN` 已核实为 nestjs-kysely 导出的真实常量名。
