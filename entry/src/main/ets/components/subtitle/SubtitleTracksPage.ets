import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { ExternalSubtitleTrack, PlayerTrackItem, SubtitleEncoding, SubtitleTrackOption } from '../../common/Types';
import { SubtitleSession } from '../../services/SubtitleSession';
import {
  SubtitleChip,
  SubtitlePageHeader,
  SubtitleSectionHeader,
  SubtitleToast,
  SubtitleToggleRow
} from './SubtitleUi';

/**
 * One responsibility: decide which subtitle tracks are active.
 * Embedded tracks, sidecar tracks, local imports and bilingual line filtering live together
 * because they all answer the same question: "what text is on screen?".
 */
@ComponentV2
export struct SubtitleTracksPage {
  @Local session: SubtitleSession = SubtitleSession.getInstance();
  @Param onSearch: () => void = () => {};
  @Param onBack: () => void = () => {};
  @Param onClose: () => void = () => {};

  private selectEmbedded(index: number): void {
    if (!this.session.selectEmbeddedTrack(index)) {
      SubtitleToast.show(this.getUIContext(), '播放器未能打开这条字幕，请重试或选择其他字幕');
    }
  }

  private clearEmbedded(): void {
    this.session.clearEmbeddedTrack();
    SubtitleToast.show(this.getUIContext(), '已关闭内嵌字幕');
  }

  private toggleExternal(track: ExternalSubtitleTrack): void {
    this.session.toggleTrackEnabled(track.id);
  }

  private removeExternal(track: ExternalSubtitleTrack): void {
    this.session.removeExternalTrack(track.id);
    SubtitleToast.show(this.getUIContext(), `已移除 ${track.label}`);
  }

  private setEncoding(track: ExternalSubtitleTrack, enc: SubtitleEncoding): void {
    const ok = this.session.setTrackEncoding(track.id, enc);
    SubtitleToast.show(this.getUIContext(), ok ? `已切换编码为 ${enc.toUpperCase()}` : `编码标记为 ${enc.toUpperCase()}`);
  }

  private async importLocal(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 8;
      const uris = await docPicker.select(opts);
      if (!uris || uris.length === 0) return;

      const loaded = await this.session.importLocalSubtitles(uris);
      if (loaded > 0) {
        const decoded = decodeURIComponent(uris[0]);
        const name = decoded.substring(decoded.lastIndexOf('/') + 1);
        SubtitleToast.show(this.getUIContext(), loaded > 1 ? `已加载 ${loaded} 条字幕轨道` : `已加载字幕：${name}`);
      } else {
        SubtitleToast.show(this.getUIContext(), this.session.subtitleError || '加载字幕文件失败');
      }
    } catch (_e) {
      SubtitleToast.show(this.getUIContext(), this.session.subtitleError || '加载字幕文件失败');
    }
  }

  @Builder
  embeddedRow(track: PlayerTrackItem) {
    Row({ space: 10 }) {
      SymbolGlyph(this.session.selectedEmbeddedTrack === track.index
        ? $r('sys.symbol.checkmark_circle_fill')
        : $r('sys.symbol.circle'))
        .fontSize(17)
        .fontColor([this.session.selectedEmbeddedTrack === track.index ? '#3B82F6' : '#ADB9C9'])
      Column({ space: 2 }) {
        Text(track.label)
          .fontSize(13)
          .fontColor(Color.White)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (track.codec) {
          Text(`流 #${track.index % 1000000} · ${track.codec}${track.details ? ' · ' + track.details : ''}`).fontSize(10).fontColor('#ADB9C9')
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 10, bottom: 10 })
    .borderRadius(10)
    .backgroundColor('#101218')
    .onClick(() => this.selectEmbedded(track.index))
  }

  @Builder
  externalRow(track: ExternalSubtitleTrack) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Row({ space: 8 }) {
          SymbolGlyph(this.session.isTrackEnabled(track.id)
            ? $r('sys.symbol.checkmark_circle_fill')
            : $r('sys.symbol.circle'))
            .fontSize(17)
            .fontColor([this.session.isTrackEnabled(track.id) ? '#3B82F6' : '#ADB9C9'])
          Column({ space: 2 }) {
            Text(track.label)
              .fontSize(13)
              .fontColor(Color.White)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(track.format === 'sup' ? (this.session.loadingSupId === track.id ? '正在读取图形字幕…' :
              (track.pairedUrl || track.bitmapPath?.endsWith('.idx') ? 'VobSub · DVD 图形字幕' : 'SUP · 蓝光图形字幕')) :
              `${track.format.toUpperCase()} · ${track.cues.length} 条 · ${(track.encoding || 'auto').toUpperCase()}`)
              .fontSize(10)
              .fontColor('#ADB9C9')
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text(this.session.langBadge(track.langTag))
            .fontSize(10)
            .fontColor('#94A3B8')
            .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            .borderRadius(4)
            .backgroundColor('#1A38BDF8')
        }
        .alignItems(VerticalAlign.Center)
        .layoutWeight(1)
        .onClick(() => this.toggleExternal(track))

        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(13)
          .fontColor(['#ADB9C9'])
          .padding(8)
          .onClick(() => this.removeExternal(track))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (track.format !== 'sup') {
        // 双字幕角色（主/副）与手动编码切换
        Row({ space: 6 }) {
          SubtitleChip({
            label: '主字幕',
            active: this.session.primaryTrackId === track.id,
            onTap: () => {
              this.session.setPrimaryTrack(track.id);
              SubtitleToast.show(this.getUIContext(), `主字幕：${track.label}`);
            }
          })
          SubtitleChip({
            label: '副字幕',
            active: this.session.secondaryTrackId === track.id,
            onTap: () => {
              if (this.session.secondaryTrackId === track.id) {
                this.session.setSecondaryTrack('');
                SubtitleToast.show(this.getUIContext(), '已取消副字幕');
              } else {
                this.session.setSecondaryTrack(track.id);
                SubtitleToast.show(this.getUIContext(), `副字幕：${track.label}`);
              }
            }
          })
        }
        .width('100%')

        Row({ space: 4 }) {
          ForEach(['auto', 'utf-8', 'gbk', 'gb18030', 'big5', 'shift-jis'] as SubtitleEncoding[], (enc: SubtitleEncoding) => {
            Text(enc === 'auto' ? '自动' : enc.toUpperCase())
              .fontSize(10)
              .fontColor((track.encoding || 'auto') === enc ? Color.White : '#9CA3AF')
              .padding({ left: 6, right: 6, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor((track.encoding || 'auto') === enc ? '#3B82F6' : '#1B1E27')
              .onClick(() => this.setEncoding(track, enc))
          }, (enc: SubtitleEncoding) => `${track.id}_${enc}_${track.encoding || 'auto'}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 10, right: 8, top: 8, bottom: 8 })
    .borderRadius(10)
    .backgroundColor('#101218')
  }

  build() {
    Column() {
      SubtitlePageHeader({
        title: '字幕轨道',
        caption: '只影响当前视频',
        onBack: () => this.onBack(),
        onClose: () => this.onClose()
      })

      Scroll() {
        Column({ space: 16 }) {
          Column({ space: 10 }) {
            SubtitleToggleRow({
              title: '显示字幕',
              desc: '同时关闭内嵌与外挂',
              value: this.session.enabled,
              onChange: (v: boolean) => this.session.setEnabled(v)
            })
          }
          .width('100%')
          .padding(16)
          .borderRadius(14)
          .backgroundColor('#14161D')
          .border({ width: 0.7, color: '#1FFFFFFF' })

          Column({ space: 10 }) {
            SubtitleSectionHeader({
              title: this.session.embeddedSupported ? `内嵌字幕轨（${this.session.embeddedTracks.length}）` : '内嵌字幕暂不可用',
              note: this.session.embeddedSupported ? '流编号用于区分同语言或同名的字幕' : '可导入本地字幕或在线搜索'
            })
            if (this.session.embeddedSupported) {
              if (this.session.embeddedTracks.length === 0) {
                Text('暂未读取到内嵌字幕').fontSize(12).fontColor('#ADB9C9')
              } else {
                Row({ space: 8 }) {
                  SubtitleChip({
                    label: '关闭内嵌字幕',
                    active: this.session.selectedEmbeddedTrack < 0,
                    onTap: () => this.clearEmbedded()
                  })
                }
                .width('100%')
                ForEach(this.session.embeddedTracks, (track: PlayerTrackItem) => {
                  this.embeddedRow(track)
                }, (track: PlayerTrackItem) => `emb_${track.index}_${this.session.selectedEmbeddedTrack === track.index}`)
              }
            }
            if (!this.session.embeddedSupported || this.session.embeddedTracks.length === 0) {
              Button('在线搜索字幕')
                .width('100%').height(40).fontSize(14)
                .fontColor(Color.White).backgroundColor('#235BC4').borderRadius(10)
                .onClick(() => this.onSearch())
            }
          }
          .width('100%')
          .padding(16)
          .borderRadius(14)
          .backgroundColor('#14161D')
          .border({ width: 0.7, color: '#1FFFFFFF' })
          .alignItems(HorizontalAlign.Start)

          Column({ space: 10 }) {
            SubtitleSectionHeader({
              title: `外挂字幕轨（${this.session.externalTracks.length}）`,
              note: '文字字幕可多选，图形字幕每次选择一条'
            })
            if (this.session.externalTracks.length === 0) {
              Text('尚未挂载外挂字幕').fontSize(12).fontColor('#ADB9C9')
            } else {
              ForEach(this.session.externalTracks, (track: ExternalSubtitleTrack) => {
                this.externalRow(track)
              }, (track: ExternalSubtitleTrack) => `ext_${track.id}_${this.session.isTrackEnabled(track.id)}`)
              Text(this.session.enabledTrackIds.length > 0
                ? `已启用 ${this.session.enabledTrackIds.length} 条轨道`
                : '全部轨道已停用，勾选行以启用')
                .fontSize(10)
                .fontColor(this.session.enabledTrackIds.length > 0 ? '#10B981' : '#ADB9C9')
            }

            if (this.session.moreSidecars.length > 0) {
              Text('其他匹配字幕 · 点选加载').fontSize(12).fontColor('#ADB9C9')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(this.session.moreSidecars, (option: SubtitleTrackOption) => {
                  Button(option.label).fontSize(12).height(36).fontColor('#DCE9FF')
                    .backgroundColor('#26374F').margin({ right: 6, bottom: 6 })
                    .onClick(() => { this.session.selectFolderSubtitle(option); })
                }, (option: SubtitleTrackOption) => option.url)
              }.width('100%')
            }
            if (this.session.subtitleError.length > 0) {
              Text(this.session.subtitleError).fontSize(12).fontColor('#FFB89D')
            }
            if (this.session.canBrowseFolder()) {
              Button(this.session.loadingFolder ? '正在查找…' :
                (this.session.folderChoices.length > 0 ? '收起同目录字幕' : '从影片同目录选择字幕'))
                .width('100%').height(40).fontSize(13)
                .fontColor(Color.White).backgroundColor('#26374F').borderRadius(10)
                .enabled(!this.session.loadingFolder)
                .onClick(() => {
                  if (this.session.folderChoices.length > 0) this.session.folderChoices = [];
                  else this.session.listFolderSubtitles();
                })
              ForEach(this.session.folderChoices, (option: SubtitleTrackOption) => {
                Text(option.label).fontSize(13).fontColor('#DCE9FF').width('100%')
                  .padding(10).backgroundColor('#101218').borderRadius(8)
                  .onClick(() => { this.session.selectFolderSubtitle(option); })
              }, (option: SubtitleTrackOption) => option.url)
            }
            Button('导入本地字幕 · SUP / SRT / ASS / VTT')
              .width('100%')
              .height(40)
              .fontSize(13)
              .fontColor(Color.White)
              .backgroundColor('#235BC4')
              .borderRadius(10)
              .onClick(() => this.importLocal())
          }
          .width('100%')
          .padding(16)
          .borderRadius(14)
          .backgroundColor('#14161D')
          .border({ width: 0.7, color: '#1FFFFFFF' })
          .alignItems(HorizontalAlign.Start)

          Text(this.session.embeddedSupported ? '内嵌和外挂字幕重叠时，可关闭其中一条。' : '可将两条外挂字幕分别设为主字幕和副字幕。')
            .fontSize(10)
            .lineHeight(16)
            .fontColor('#ADB9C9')
            .padding({ left: 4, right: 4 })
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
