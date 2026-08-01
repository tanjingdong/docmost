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
