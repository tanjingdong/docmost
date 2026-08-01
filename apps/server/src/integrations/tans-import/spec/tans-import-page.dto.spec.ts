import { plainToInstance } from 'class-transformer';
import { validate } from 'class-validator';
import { TansImportPageDto } from '../dto/tans-import-page.dto';

describe('TansImportPageDto', () => {
  const validBody = {
    spaceId: '11111111-1111-4111-8111-111111111111',
    title: '测试文档',
    icon: '📄',
    parentPageId: '22222222-2222-4222-8222-222222222222',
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
