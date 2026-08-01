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
