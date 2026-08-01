import {
  BadRequestException,
  Injectable,
} from '@nestjs/common';
import { InjectKysely } from 'nestjs-kysely';
import { KyselyDB } from '@docmost/db/types/kysely.types';
import { Page } from '@docmost/db/types/entity.types';
import { PageService } from '../../core/page/services/page.service';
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
      // 有实际写入时，用 returningAll 取更新后的行作为返回值，
      // 避免响应仍是 create 返回的初始快照（时间/元数据未生效的假象）
      let resultPage: Page = page;
      if (Object.keys(setClause).length > 0) {
        resultPage = (await dbOrTx(this.db, trx)
          .updateTable('pages')
          .set(setClause)
          .where('id', '=', page.id)
          .returningAll()
          .executeTakeFirstOrThrow()) as unknown as Page;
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

      return resultPage;
    });
  }
}
