import { Test } from '@nestjs/testing';
import { ForbiddenException, NotFoundException } from '@nestjs/common';
import { TansImportController } from '../tans-import.controller';
import { TansImportService } from '../tans-import.service';

// 官方 PageService 依赖链会引入 ESM 包 lib0（jest 无法转换 node_modules 中的 ESM，
// 官方 page.service.spec 也因此无法运行），此处整体 mock 掉该模块；
// 测试本就以 useValue 完全替换 PageService 实例，仅需保留类作为 DI token。
jest.mock('../../../core/page/services/page.service', () => ({
  PageService: class PageService {},
}));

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
