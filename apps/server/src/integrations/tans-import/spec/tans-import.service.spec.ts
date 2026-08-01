import { Test } from '@nestjs/testing';
import { BadRequestException } from '@nestjs/common';
import { KYSELY_MODULE_CONNECTION_TOKEN } from 'nestjs-kysely';
import { TansImportService } from '../tans-import.service';

// 官方 PageService 依赖链会引入 ESM 包 lib0（jest 无法转换 node_modules 中的 ESM，
// 官方 page.service.spec 也因此无法运行），此处整体 mock 掉该模块；
// 测试本就以 useValue 完全替换 PageService 实例，仅需保留类作为 DI token。
jest.mock('../../../core/page/services/page.service', () => ({
  PageService: class PageService {},
}));

import { PageService } from '../../../core/page/services/page.service';
import { PageRepo } from '../../../database/repos/page/page.repo';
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
  } as unknown as Page;

  beforeEach(async () => {
    trx = {
      updateTable: jest.fn().mockReturnThis(),
      set: jest.fn().mockReturnThis(),
      where: jest.fn().mockReturnThis(),
      returningAll: jest.fn().mockReturnThis(),
      // 模拟 kysely returningAll 返回更新后的行（在 createdPage 基础上应用 set 子句
      // 写入的历史时间与元数据），而非 create 的初始快照
      executeTakeFirstOrThrow: jest.fn().mockImplementation(() => {
        const setArg = trx.set.mock.calls[0]?.[0] ?? {};
        return Promise.resolve({ ...createdPage, ...setArg });
      }),
    };
    // 官方 executeTx 采用 db.transaction().execute(cb) 链式调用，mock 需与之匹配
    db = {
      transaction: jest.fn().mockReturnValue({
        execute: jest.fn().mockImplementation((cb) => cb(trx)),
      }),
    };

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
        { provide: KYSELY_MODULE_CONNECTION_TOKEN(), useValue: db },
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
    const result = await service.importPage('u1', 'w1', dto);

    expect(trx.updateTable).toHaveBeenCalledWith('pages');
    expect(trx.returningAll).toHaveBeenCalled();
    expect(trx.where).toHaveBeenCalledWith('id', '=', createdPage.id);
    const setArg = trx.set.mock.calls[0][0];
    expect(setArg.createdAt).toEqual(new Date('2024-05-01T10:00:00.000Z'));
    expect(setArg.updatedAt).toEqual(new Date('2024-06-15T08:30:00.000Z'));
    expect(setArg.metadata).toEqual(dto.metadata);

    // 返回值应为更新后的行（含历史时间与元数据），而非 create 返回的初始快照
    expect(result.createdAt).toEqual(new Date('2024-05-01T10:00:00.000Z'));
    expect(result.updatedAt).toEqual(new Date('2024-06-15T08:30:00.000Z'));
    expect(result.metadata).toEqual(dto.metadata);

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
