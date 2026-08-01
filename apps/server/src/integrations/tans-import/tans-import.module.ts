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
