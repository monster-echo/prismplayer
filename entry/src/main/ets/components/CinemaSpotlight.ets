import { BreakpointType } from '../common/Constants';
import { Formatters } from '../common/Formatters';
import { Layout } from '../common/Layout';
import { MediaArtwork } from '../common/MediaArtwork';
import { MediaItem } from '../common/Types';

/** One title, one resume position. The parent only supplies visible video items. */
@ComponentV2
export struct CinemaSpotlight {
  @Require @Param item: MediaItem;
  @Param breakpoint: BreakpointType = 'sm';
  @Param resumeMs: number = 0;
  @Param duration: number = 0;
  @Param onPlay: (item: MediaItem, position: number) => void = () => {};
  @Param onDetails: (item: MediaItem) => void = () => {};
  @Local failedBackdrop: string = '';
  @Local failedPoster: string = '';

  private hasBackdrop(): boolean {
    return this.item.backdropUrl.length > 0 && this.failedBackdrop !== this.item.backdropUrl;
  }

  private metadata(): string {
    const parts: string[] = [];
    if (this.item.year > 0) parts.push(String(this.item.year));
    if (this.item.mediaType === 'episode' && this.item.seriesTitle && this.item.episodeNo > 0) {
      if (this.item.seasonNo > 0) parts.push(`第 ${this.item.seasonNo} 季`);
      parts.push(`第 ${this.item.episodeNo} 集`);
    }
    if (this.item.qualityTag) parts.push(this.item.qualityTag);
    parts.push(this.item.sourceType === 'local' ? '本机' : this.item.sourceType === 'webdav' ? 'WebDAV' : this.item.sourceType.toUpperCase());
    if (this.duration > 0) parts.push(Formatters.formatDuration(this.duration));
    return parts.join('  ·  ');
  }

  build() {
    Stack({ alignContent: Alignment.BottomStart }) {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({ angle: 135, colors: [
          [MediaArtwork.paletteFor(this.item.title).top, 0],
          [MediaArtwork.paletteFor(this.item.title).bottom, 1]
        ] })
      if (this.hasBackdrop()) {
        Image(MediaArtwork.resolve(this.item.backdropUrl))
          .width('100%').height('100%').objectFit(ImageFit.Cover)
          .onError(() => { this.failedBackdrop = this.item.backdropUrl; })
      } else if (this.item.posterUrl && this.failedPoster !== this.item.posterUrl) {
        Image(MediaArtwork.resolve(this.item.posterUrl))
          .width('100%').height('100%').objectFit(ImageFit.Cover)
          .onError(() => { this.failedPoster = this.item.posterUrl; })
      } else {
        Image($r('app.media.art_cinema_motif'))
          .width('100%').height('100%').objectFit(ImageFit.Contain)
      }
      Column()
        .width('100%').height('100%')
        .linearGradient({ angle: 180, colors: [
          [this.breakpoint === 'sm' ? '#AB040912' : '#17040912', 0],
          ['#08040912', 0.3], ['#26040912', 0.43], ['#BC040912', 0.72], ['#FA060B15', 1]
        ] })
      if (this.breakpoint !== 'sm') {
        Column().width('100%').height('100%')
          .linearGradient({ angle: 90, colors: [['#C0050B15', 0], ['#00050B15', 0.75]] })
      }

      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Row().width(20).height(2).backgroundColor('#81BDFF')
          Text(this.resumeMs > 0 ? '上次观看' : (this.item.sourceType === 'local' ? '本机视频' : '影库精选'))
            .fontSize(12).fontWeight(FontWeight.Medium).fontColor('#E1EFFF')
          if (this.item.rating > 0) {
            SymbolGlyph($r('sys.symbol.star_fill')).fontSize(13).fontColor(['#F9C768'])
            Text(this.item.rating.toFixed(1)).fontSize(12).fontColor('#FFDA8A')
          }
        }
        Text(this.item.mediaType === 'episode' && this.item.episodeNo > 0 && this.item.seriesTitle
          ? this.item.seriesTitle : this.item.title)
          .fontSize(this.breakpoint === 'sm' ? 30 : 38)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textShadow({ radius: 9, color: '#CC000000', offsetX: 0, offsetY: 2 })
        Text(this.metadata())
          .fontSize(13).fontColor('#E1E7F0').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.breakpoint !== 'sm' && this.item.overview) {
          Text(this.item.overview)
            .fontSize(14).lineHeight(21).fontColor('#DCE4F0')
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: 540 })
        }
        Row({ space: 10 }) {
          Button() {
            Row({ space: 7 }) {
              SymbolGlyph($r('sys.symbol.play_fill')).fontSize(16).fontColor([Color.White])
              Text(this.resumeMs > 0 ? `继续播放  ${Formatters.formatDuration(this.resumeMs)}` : '立即播放')
                .fontSize(15).fontWeight(FontWeight.Bold).fontColor(Color.White)
                .maxLines(1).maxFontScale(1.2)
            }
          }
          .height(46).padding({ left: 18, right: 18 }).backgroundColor('#2563EB').borderRadius(14)
          .onClick(() => this.onPlay(this.item, this.resumeMs))
          Button('详情')
            .height(46).padding({ left: 17, right: 17 }).fontSize(14).fontColor(Color.White)
            .backgroundColor('#442F415E').borderRadius(14).border({ width: 0.8, color: '#55FFFFFF' })
            .accessibilityText('影片详情')
            .onClick(() => this.onDetails(this.item))
        }
        .padding({ top: 7 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding(this.breakpoint === 'sm' ? 20 : 30)
    }
    .width('100%')
    .height(Layout.heroHeight(this.breakpoint))
    .borderRadius(this.breakpoint === 'sm' ? 0 : 20)
    .clip(true)
  }
}
