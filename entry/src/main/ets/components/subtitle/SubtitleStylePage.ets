import { SubtitleLanguageMode } from '../../common/Types';
import { SubtitleSession } from '../../services/SubtitleSession';
import { SubtitleStyleEditor } from './SubtitleStyleEditor';
import { SubtitlePageHeader } from './SubtitleUi';

/**
 * One responsibility: how subtitles look.
 * Uses the shared editor so the settings page and the in-player screen cannot diverge.
 */
@ComponentV2
export struct SubtitleStylePage {
  @Local session: SubtitleSession = SubtitleSession.getInstance();
  @Param onBack: () => void = () => {};
  @Param onClose: () => void = () => {};

  build() {
    Column() {
      SubtitlePageHeader({
        title: '字幕样式',
        caption: '实时生效，保存为默认样式',
        onBack: () => this.onBack(),
        onClose: () => this.onClose()
      })

      Scroll() {
        Column({ space: 14 }) {
          SubtitleStyleEditor({
            fontSizeFp: this.session.fontFp,
            bgEnabled: this.session.bgEnabled,
            bgOpacityPercent: this.session.bgOpacityPercent,
            verticalOffsetVp: this.session.verticalOffsetVp,
            languageMode: this.session.languageMode,
            showLanguageFilter: this.session.hasBilingualTrack(),
            onFontSizeChange: (v: number) => this.session.previewFontSize(v),
            onFontSizeCommit: () => this.session.commitStyleDefaults(),
            onBgToggle: (v: boolean) => this.session.setBgEnabled(v),
            onBgOpacityChange: (v: number) => this.session.previewBgOpacity(v),
            onBgOpacityCommit: () => this.session.commitStyleDefaults(),
            onOffsetChange: (v: number) => this.session.previewVerticalOffset(v),
            onOffsetCommit: () => this.session.commitStyleDefaults(),
            onLanguageMode: (m: SubtitleLanguageMode) => this.session.setLanguageMode(m)
          })

          // 双外挂字幕独立样式：主字幕颜色 & 副字幕字号/颜色
          Column({ space: 10 }) {
            Text('双字幕样式')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#9CA3AF')

            Row({ space: 8 }) {
              Text('主字幕颜色').fontSize(12).fontColor('#D1D5DB').layoutWeight(1)
              ForEach(['#FFFFFF', '#FFD700', '#7DD3FC', '#86EFAC'], (hex: string) => {
                Column()
                  .width(22)
                  .height(22)
                  .borderRadius(11)
                  .backgroundColor(hex)
                  .border({
                    width: this.session.primaryColorHex === hex ? 2 : 1,
                    color: this.session.primaryColorHex === hex ? '#3B82F6' : '#374151'
                  })
                  .onClick(() => { this.session.primaryColorHex = hex; })
              }, (hex: string) => `pri_col_${hex}_${this.session.primaryColorHex === hex}`)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            Row({ space: 8 }) {
              Text(`副字幕字号 ${this.session.secondaryFontFp}fp`).fontSize(12).fontColor('#D1D5DB').layoutWeight(1)
              Slider({
                value: this.session.secondaryFontFp,
                min: 12,
                max: 28,
                step: 1
              })
                .width(130)
                .selectedColor('#3B82F6')
                .onChange((v: number) => {
                  this.session.secondaryFontFp = Math.round(v);
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            Row({ space: 8 }) {
              Text('副字幕颜色').fontSize(12).fontColor('#D1D5DB').layoutWeight(1)
              ForEach(['#FFD700', '#FFFFFF', '#7DD3FC', '#F9A8D4'], (hex: string) => {
                Column()
                  .width(22)
                  .height(22)
                  .borderRadius(11)
                  .backgroundColor(hex)
                  .border({
                    width: this.session.secondaryColorHex === hex ? 2 : 1,
                    color: this.session.secondaryColorHex === hex ? '#3B82F6' : '#374151'
                  })
                  .onClick(() => { this.session.secondaryColorHex = hex; })
              }, (hex: string) => `sec_col_${hex}_${this.session.secondaryColorHex === hex}`)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .padding(14)
          .borderRadius(12)
          .backgroundColor('#14161D')
          .alignItems(HorizontalAlign.Start)

        }
        .padding({ left: 18, right: 18, top: 8, bottom: 36 })
        .width('100%')
      }.edgeEffect(EdgeEffect.Spring)
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF0B0D12')
  }
}
