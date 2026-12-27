import { image } from '@kit.ImageKit';
import { BitmapSubtitleFrame } from 'libprismplayer.so';
import { SubtitleCue } from '../common/Types';
import { DEFAULT_PICTURE_RECT, PictureRect } from '../common/VideoLayout';
import { SubtitleEngine } from '../services/SubtitleEngine';
import { SubtitleSession } from '../services/SubtitleSession';

@ComponentV2
export struct SubtitleOverlay {
  @Param cues: SubtitleCue[] = [];
  @Param bitmapPixelMap: image.PixelMap | null = null;
  @Param bitmapFrame: BitmapSubtitleFrame | null = null;
  @Param bottomInsetVp: number = 16;
  @Param sideInsetVp: number = 0;
  @Param picture: PictureRect = DEFAULT_PICTURE_RECT;
  // Observe the session directly so appearance changes are reflected even when the parent
  // player is busy with decoding/gesture state.
  private session: SubtitleSession = SubtitleSession.getInstance();

  private placeBitmap(origin: number, size: number, canvas: number, extent: number, inset: number): number {
    const authored = origin / canvas * extent;
    if (inset <= 0) return authored;
    return Math.max(0, Math.min(authored, extent - inset - size / canvas * extent));
  }

  private getFilteredText(cue: SubtitleCue): string {
    // 语言模式只用来在双语字幕里挑行；本轨没有该语言时必须回退原文，否则整条字幕静默消失。
    const filtered = SubtitleEngine.filterCueLines(cue.text, this.session.languageMode);
    return filtered.length > 0 ? filtered : cue.text;
  }

  private hasVisibleText(cue: SubtitleCue): boolean {
    return this.getFilteredText(cue).length > 0;
  }

  private getTopCues(): SubtitleCue[] {
    return this.cues.filter(c => c.alignment >= 7 && c.alignment <= 9 && this.hasVisibleText(c));
  }

  private getMiddleCues(): SubtitleCue[] {
    return this.cues.filter(c => c.alignment >= 4 && c.alignment <= 6 && this.hasVisibleText(c));
  }

  private getBottomPrimaryCues(): SubtitleCue[] {
    return this.cues.filter(c => c.alignment <= 3 && c.layer !== 100 && this.hasVisibleText(c));
  }

  private getBottomSecondaryCues(): SubtitleCue[] {
    return this.cues.filter(c => c.alignment <= 3 && c.layer === 100 && this.hasVisibleText(c));
  }

  private bubbleBackgroundColor(): string | Color {
    if (!this.session.bgEnabled) return Color.Transparent;
    const clamped = Math.min(100, Math.max(0, Math.round(this.session.bgOpacityPercent)));
    const alpha = Math.round(clamped * 255 / 100).toString(16).padStart(2, '0');
    return `#${alpha}000000`;
  }

  @Builder
  renderCueBubble(cue: SubtitleCue, isSecondary: boolean) {
    Text(this.getFilteredText(cue))
      .fontSize(isSecondary ? this.session.secondaryFontFp : this.session.fontFp)
      .fontWeight(cue.isBold ? FontWeight.Bold : FontWeight.Medium)
      .fontStyle(cue.isItalic ? FontStyle.Italic : FontStyle.Normal)
      .fontColor(isSecondary ? (this.session.secondaryColorHex || '#FFD700') : (cue.colorHex || this.session.primaryColorHex || '#FFFFFF'))
      .textAlign(TextAlign.Center)
      .textShadow({
        radius: 4,
        color: '#E6000000',
        offsetX: 1,
        offsetY: 1
      })
      .padding({ left: 10, right: 10, top: 3, bottom: 3 })
      .borderRadius(6)
      .backgroundColor(this.bubbleBackgroundColor())
  }

  build() {
    if (this.cues.length > 0 || (this.bitmapPixelMap !== null && this.bitmapFrame !== null)) {
      Stack() {
        // Bitmap subtitle layer (PGS / VobSub RGBA PixelMap)
        if (this.bitmapPixelMap !== null && this.bitmapFrame !== null &&
            this.bitmapFrame.canvasWidth > 0 && this.bitmapFrame.canvasHeight > 0) {
          Image(this.bitmapPixelMap)
            .width((this.bitmapFrame.width / this.bitmapFrame.canvasWidth) * this.picture.widthVp)
            .height((this.bitmapFrame.height / this.bitmapFrame.canvasHeight) * this.picture.heightVp)
            .position({
              x: this.placeBitmap(this.bitmapFrame.x, this.bitmapFrame.width,
                this.bitmapFrame.canvasWidth, this.picture.widthVp, this.sideInsetVp),
              y: this.placeBitmap(this.bitmapFrame.y, this.bitmapFrame.height,
                this.bitmapFrame.canvasHeight, this.picture.heightVp, this.bottomInsetVp > 16 ? this.bottomInsetVp : 0)
            })
            .objectFit(ImageFit.Fill)
        }

        // Text subtitle layer (Primary + Secondary stacked)
        if (this.cues.length > 0) {
          Column() {
            // Top cues (ASS \an7, \an8, \an9)
            Column({ space: 4 }) {
              ForEach(this.getTopCues(), (cue: SubtitleCue) => {
                this.renderCueBubble(cue, cue.layer === 100);
              }, (cue: SubtitleCue) => `top_${cue.layer}_${cue.index}_${cue.startMs}`)
            }
            .width('100%')
            .padding({ top: 24, left: 24, right: 24 })
            .alignItems(HorizontalAlign.Center)

            Blank()

            // Middle cues (ASS \an4, \an5, \an6)
            Column({ space: 4 }) {
              ForEach(this.getMiddleCues(), (cue: SubtitleCue) => {
                this.renderCueBubble(cue, cue.layer === 100);
              }, (cue: SubtitleCue) => `mid_${cue.layer}_${cue.index}_${cue.startMs}`)
            }
            .width('100%')
            .padding({ left: 24, right: 24 })
            .alignItems(HorizontalAlign.Center)

            Blank()

            // Bottom cues: primary above secondary for clean bilingual stacking
            Column({ space: 4 }) {
              ForEach(this.getBottomPrimaryCues(), (cue: SubtitleCue) => {
                this.renderCueBubble(cue, false);
              }, (cue: SubtitleCue) => `pri_${cue.index}_${cue.startMs}`)
              ForEach(this.getBottomSecondaryCues(), (cue: SubtitleCue) => {
                this.renderCueBubble(cue, true);
              }, (cue: SubtitleCue) => `sec_${cue.index}_${cue.startMs}`)
            }
            .width('100%')
            .padding({ bottom: this.bottomInsetVp + this.session.verticalOffsetVp, left: 24, right: 24 })
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .height('100%')
          .padding({ right: this.sideInsetVp })
        }
      }
      .width(this.picture.widthVp)
      .height(this.picture.heightVp)
      .position({ x: this.picture.leftVp, y: this.picture.topVp })
      .hitTestBehavior(HitTestMode.None)
    }
  }
}
