import { AppConstants } from '../common/Constants';
import { PageShell } from '../components/PageShell';
import { AppSettings } from '../common/Types';
import { NavHeaderBar } from '../components/NavHeaderBar';
import { AppStore } from '../services/AppStore';

@Entry
@ComponentV2
struct TmdbConfigPage {
  @Local store: AppStore = AppStore.getInstance();
  @Local tmdbKey: string = '';
  @Local tmdbHost: string = AppConstants.DEFAULT_TMDB_HOST;
  @Local statusText: string = '';

  aboutToAppear(): void {
    this.tmdbKey = this.store.settings.tmdbApiKey;
    this.tmdbHost = this.store.settings.tmdbApiHost || AppConstants.DEFAULT_TMDB_HOST;
  }

  onBackPress(): boolean {
    this.getUIContext().getRouter().back();
    return true;
  }

  private async saveConfig(): Promise<void> {
    const s = this.store.settings;
    const next: AppSettings = {
      themeMode: s.themeMode,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: this.tmdbKey.trim(),
      tmdbApiHost: this.tmdbHost.trim() || AppConstants.DEFAULT_TMDB_HOST,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: s.autoSkipIntroSec,
      autoSkipOutroSec: s.autoSkipOutroSec,
      subtitleFontSizeFp: s.subtitleFontSizeFp,
      subtitleLanguageMode: s.subtitleLanguageMode,
      subtitleBgEnabled: s.subtitleBgEnabled,
      subtitleBgOpacityPercent: s.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: s.subtitleVerticalOffsetVp,
      burnSubMaskDefault: s.burnSubMaskDefault,
      subdlApiKey: s.subdlApiKey,
      proTier: s.proTier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher || ''
    };
    await this.store.updateSettings(next);
    this.statusText = '海报设置已保存';
    this.store.repairPosters('', '', true).catch(() => {});
  }

  build() {
    Column() {
      NavHeaderBar({
        title: '海报与影片信息',
        subtitle: '优先使用同目录海报和 NFO 信息',
        onBack: () => this.getUIContext().getRouter().back()
      })

      Stack() {
        PageShell({ maxWidth: 760 }) {
          Column() {

            Scroll() {
              Column({ space: 18 }) {
                Column({ space: 12 }) {
                  Text('TMDB API Key（选填）')
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_secondary'))

                  TextInput({ text: this.tmdbKey, placeholder: '填写后优先使用 TMDB' })
                  .height(44)
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                  .backgroundColor($r('app.color.bg_secondary'))
                  .borderRadius(10)
                  .type(InputType.Password)
                  .onChange((v: string) => { this.tmdbKey = v; })

                  Text('API 接口地址 / 自建反代镜像')
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_secondary'))

                  TextInput({ text: this.tmdbHost, placeholder: AppConstants.DEFAULT_TMDB_HOST })
                  .height(44)
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                  .backgroundColor($r('app.color.bg_secondary'))
                  .borderRadius(10)
                  .onChange((v: string) => { this.tmdbHost = v; })

                  Row({ space: 8 }) {
                    Button('恢复官方域名')
                    .height(34)
                    .fontSize(12)
                    .fontColor($r('app.color.text_secondary'))
                    .backgroundColor($r('app.color.bg_secondary'))
                    .borderRadius(8)
                    .onClick(() => { this.tmdbHost = AppConstants.DEFAULT_TMDB_HOST; })

                    Blank()

                    Button('保存配置')
                    .height(36)
                    .fontSize(13)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Color.White)
                    .backgroundColor($r('app.color.accent_blue'))
                    .borderRadius(8)
                    .onClick(() => { this.saveConfig(); })
                  }.width('100%')

                  if (this.statusText) {
                    Text(this.statusText)
                    .fontSize(12)
                    .fontColor($r('app.color.success'))
                    .width('100%')
                  }
                }
                .width('100%')
                .padding(16)
                .borderRadius(14)
                .backgroundColor($r('app.color.bg_elevated'))
                .border({ width: 0.8, color: $r('app.color.border_subtle') })
                .alignItems(HorizontalAlign.Start)

                Row({ space: 8 }) {
                  Text(this.store.posterStatus || '只补缺失海报，保留手动匹配结果')
                    .fontSize(12).lineHeight(18).fontColor($r('app.color.text_secondary')).layoutWeight(1)
                  Button(this.store.repairingPosters ? '匹配中' : '补全海报')
                    .fontSize(13).height(38).borderRadius(10)
                    .enabled(!this.store.repairingPosters && !this.store.isScanning)
                    .onClick(() => { this.store.repairPosters('', '', true); })
                }.width('100%')
              }
              .padding({ left: 18, right: 18, top: 14, bottom: 32 })
              .width('100%')
            }.edgeEffect(EdgeEffect.Spring)
            .layoutWeight(1)
            .width('100%')
            .align(Alignment.TopStart)
            .scrollBar(BarState.Off)
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.bg_primary'))
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_primary'))
  }
}
