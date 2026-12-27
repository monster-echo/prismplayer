import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import prismNative, { WifiTransferStatus } from 'libprismplayer.so';
import { Formatters } from '../common/Formatters';
import { MediaItem, MusicLaunchParams, PlayerLaunchParams } from '../common/Types';
import { NavHeaderBar } from '../components/NavHeaderBar';
import { PageShell } from '../components/PageShell';
import { AppStore } from '../services/AppStore';
import { LanDiscoveryService } from '../services/LanDiscoveryService';

interface WifiDiskFile {
  name: string;
  path: string;
  size: number;
  kind: 'video' | 'audio' | 'subtitle' | 'other';
  item?: MediaItem;
}

/**
 * Wi-Fi 局域网传片：电脑或其它设备用浏览器访问同一 Wi-Fi 下的地址，
 * 拖入视频、网课、字幕或音乐即可高速直传本机并自动入库，无需 NAS 或数据线。
 */
@Entry
@ComponentV2
struct WifiTransferPage {
  @Local store: AppStore = AppStore.getInstance();
  @Local serverRunning: boolean = false;
  @Local localIp: string = '';
  @Local boundPort: number = 0;
  @Local activeFile: string = '';
  @Local activeReceivedBytes: number = 0;
  @Local activeTotalBytes: number = 0;
  @Local uploadedCount: number = 0;
  @Local statusHint: string = '正在启动局域网接收服务...';
  @Local files: WifiDiskFile[] = [];

  private pollTimer: number = -1;
  private lastRevision: number = -1;
  private syncing: boolean = false;

  aboutToAppear(): void {
    this.setKeepScreenOn(true);
    this.startService();
  }

  aboutToDisappear(): void {
    this.stopPoll();
    prismNative.stopWifiTransferServer();
    this.serverRunning = false;
    this.setKeepScreenOn(false);
  }

  onBackPress(): boolean {
    this.getUIContext().getRouter().back();
    return true;
  }

  private setKeepScreenOn(on: boolean): void {
    try {
      const ctx = this.store.getAppContext();
      if (!ctx) return;
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.setWindowKeepScreenOn(on).catch(() => {});
      }).catch(() => {});
    } catch (_e) {
      // Ignore window availability errors
    }
  }

  private serverUrl(): string {
    if (!this.localIp || this.boundPort <= 0) return '';
    return `http://${this.localIp}:${this.boundPort}`;
  }

  private startService(): void {
    const dir = this.store.getWifiUploadsDir();
    this.localIp = LanDiscoveryService.getLocalIpAddress();
    if (!dir) {
      this.serverRunning = false;
      this.statusHint = '应用存储目录尚未就绪，请返回重试';
      return;
    }
    const port = prismNative.startWifiTransferServer(dir, 8088);
    if (port > 0) {
      this.boundPort = port;
      this.serverRunning = true;
      this.statusHint = this.localIp
        ? '保持本页亮屏，电脑打开上方网址即可高速传片'
        : '服务已启动，请确认本机已连接 Wi-Fi 局域网后点「刷新地址」';
      this.lastRevision = -1;
      this.refreshFiles(true);
      this.startPoll();
    } else {
      this.serverRunning = false;
      this.statusHint = '启动局域网接收服务失败，请检查网络或重试';
    }
  }

  private restartService(): void {
    this.stopPoll();
    prismNative.stopWifiTransferServer();
    this.startService();
    this.showToast(this.localIp ? `已刷新地址：${this.serverUrl()}` : '未检测到 Wi-Fi 局域网 IP');
  }

  private startPoll(): void {
    this.stopPoll();
    this.pollTimer = setInterval(() => {
      const st: WifiTransferStatus = prismNative.getWifiTransferStatus();
      this.serverRunning = st.running;
      this.boundPort = st.port;
      this.activeFile = st.activeFile;
      this.activeReceivedBytes = st.activeReceivedBytes;
      this.activeTotalBytes = st.activeTotalBytes;
      this.uploadedCount = st.uploadedCount;
      if (st.revision !== this.lastRevision) {
        const prev = this.lastRevision;
        this.lastRevision = st.revision;
        this.refreshFiles(true);
        if (prev >= 0 && st.lastCompletedFile) {
          this.showToast(`已接收：${st.lastCompletedFile}`);
        }
      }
    }, 600);
  }

  private stopPoll(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private async refreshFiles(syncLibrary: boolean): Promise<void> {
    if (this.syncing) return;
    this.syncing = true;
    try {
      const items: MediaItem[] = syncLibrary ? await this.store.syncWifiUploads() : [];
      const itemMap: Map<string, MediaItem> = new Map<string, MediaItem>();
      const sourceItems = items.length > 0 ? items : this.store.mediaItems;
      for (let i = 0; i < sourceItems.length; i++) {
        itemMap.set(sourceItems[i].remotePath, sourceItems[i]);
      }

      const dir = this.store.getWifiUploadsDir();
      if (!dir) {
        this.files = [];
        return;
      }
      let names: string[] = [];
      try {
        names = fs.listFileSync(dir);
      } catch (_e) {
        names = [];
      }
      const list: WifiDiskFile[] = [];
      for (let i = 0; i < names.length; i++) {
        const name = names[i];
        if (!name || name.startsWith('.') || name.endsWith('.part')) continue;
        const full = `${dir}/${name}`;
        let size = 0;
        try {
          const st = fs.statSync(full);
          if (st.isDirectory()) continue;
          size = st.size;
        } catch (_e) {
          continue;
        }
        let kind: 'video' | 'audio' | 'subtitle' | 'other' = 'other';
        if (Formatters.isVideoFile(name)) kind = 'video';
        else if (Formatters.isAudioFile(name)) kind = 'audio';
        else if (Formatters.isSubtitleFile(name)) kind = 'subtitle';
        list.push({ name, path: full, size, kind, item: itemMap.get(full) });
      }
      list.sort((a: WifiDiskFile, b: WifiDiskFile) => a.name.localeCompare(b.name, 'zh-CN'));
      this.files = list;
    } finally {
      this.syncing = false;
    }
  }

  private copyAddress(): void {
    const url = this.serverUrl();
    if (!url) {
      this.showToast('请先连接 Wi-Fi 后刷新地址');
      return;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      pasteboard.getSystemPasteboard().setDataSync(data);
      this.showToast('已复制传片网址');
    } catch (_e) {
      this.showToast('复制失败，请手动输入网址');
    }
  }

  private openFile(file: WifiDiskFile): void {
    const item = file.item;
    if (!item) {
      this.showToast(file.kind === 'subtitle' ? '同名字幕已自动匹配，播放对应视频时生效' : '正在整理索引，请稍候');
      return;
    }
    if (item.mediaType === 'track') {
      const queue = this.store.getMusicQueue(item);
      const params: MusicLaunchParams = { item, queue };
      this.getUIContext().getRouter().pushUrl({ url: 'pages/MusicPlayerPage', params });
      return;
    }
    const hist = this.store.getHistoryForItem(item.id);
    const params: PlayerLaunchParams = {
      item,
      source: this.store.getLocalSource(),
      startPositionMs: hist && !hist.finished ? hist.positionMs : 0
    };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params });
  }

  private confirmDelete(file: WifiDiskFile): void {
    this.getUIContext().showAlertDialog({
      title: `删除「${file.name}」`,
      message: '将从设备本地移除该传输文件并清理影库条目。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.danger'),
        action: () => {
          this.store.deleteWifiUploadFile(file.name).then(() => {
            this.refreshFiles(false);
            this.showToast('已删除');
          });
        }
      }
    });
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message });
    } catch (_e) {
      // Ignore
    }
  }

  private activeProgressPercent(): number {
    if (this.activeTotalBytes <= 0) return 0;
    return Math.min(100, Math.round((this.activeReceivedBytes * 100) / this.activeTotalBytes));
  }

  private kindLabel(kind: string): string {
    if (kind === 'video') return '视频';
    if (kind === 'audio') return '音乐';
    if (kind === 'subtitle') return '字幕';
    return '文件';
  }

  private kindSymbol(kind: string): Resource {
    if (kind === 'video') return $r('sys.symbol.play_circle');
    if (kind === 'audio') return $r('sys.symbol.music_note_list');
    if (kind === 'subtitle') return $r('sys.symbol.doc_text');
    return $r('sys.symbol.folder');
  }

  build() {
    Column() {
      NavHeaderBar({
        title: 'Wi-Fi 传片',
        subtitle: '免数据线 · 电脑浏览器拖入视频、网课与字幕',
        rightLabel: '刷新地址',
        onBack: () => this.getUIContext().getRouter().back(),
        onRightAction: () => this.restartService()
      })

      Stack() {
        PageShell({ maxWidth: 780 }) {
          Scroll() {
            Column({ space: 16 }) {
              // 主服务卡片：网址 + 二维码 + 一键复制
              Column({ space: 14 }) {
                Row({ space: 8 }) {
                  Row()
                    .width(8)
                    .height(8)
                    .borderRadius(4)
                    .backgroundColor(this.serverRunning && this.localIp ? $r('app.color.success') : $r('app.color.warning'))
                  Text(this.serverRunning && this.localIp ? '局域网接收服务运行中' : '等待连接 Wi-Fi')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.serverRunning && this.localIp ? $r('app.color.success') : $r('app.color.warning'))
                  Blank()
                  if (this.uploadedCount > 0) {
                    Text(`本次已收 ${this.uploadedCount} 个`)
                      .fontSize(11)
                      .fontColor($r('app.color.accent_blue'))
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(99)
                      .backgroundColor($r('app.color.fill_subtle'))
                  }
                }
                .width('100%')

                Text('在电脑或另一台设备浏览器中打开下方网址：')
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                  .width('100%')

                Row({ space: 10 }) {
                  Text(this.serverUrl() || '未获取到局域网 IP（请连接 Wi-Fi）')
                    .fontSize(this.serverUrl() ? 20 : 14)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(this.serverUrl() ? $r('app.color.accent_blue') : $r('app.color.text_secondary'))
                    .layoutWeight(1)
                    .copyOption(CopyOptions.LocalDevice)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Button('复制网址')
                    .height(36)
                    .padding({ left: 14, right: 14 })
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                    .backgroundColor($r('app.color.accent_blue'))
                    .borderRadius(10)
                    .enabled(!!this.serverUrl())
                    .onClick(() => this.copyAddress())
                }
                .width('100%')
                .padding({ left: 14, right: 10, top: 12, bottom: 12 })
                .borderRadius(12)
                .backgroundColor($r('app.color.bg_primary'))
                .border({ width: 0.8, color: $r('app.color.border_subtle') })

                if (this.serverUrl()) {
                  Row({ space: 16 }) {
                    Column() {
                      QRCode(this.serverUrl())
                        .width(116)
                        .height(116)
                        .color(Color.Black)
                        .backgroundColor(Color.White)
                    }
                    .padding(8)
                    .borderRadius(12)
                    .backgroundColor(Color.White)

                    Column({ space: 6 }) {
                      Text('支持手机扫码 / 电脑直连')
                        .fontSize(14)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.text_primary'))
                      Text('1. 确认发送端与本设备连在同一个 Wi-Fi')
                        .fontSize(12)
                        .lineHeight(18)
                        .fontColor($r('app.color.text_secondary'))
                      Text('2. 拖入 MP4 / MKV / 网课 / 音乐及同名字幕')
                        .fontSize(12)
                        .lineHeight(18)
                        .fontColor($r('app.color.text_secondary'))
                      Text('3. 传完即自动入库，离开本页自动关闭服务')
                        .fontSize(12)
                        .lineHeight(18)
                        .fontColor($r('app.color.text_secondary'))
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }

                Text(this.statusHint)
                  .fontSize(12)
                  .fontColor($r('app.color.text_body_muted'))
                  .width('100%')
              }
              .width('100%')
              .padding(18)
              .borderRadius(16)
              .backgroundColor($r('app.color.bg_elevated'))
              .border({ width: 0.8, color: $r('app.color.border_subtle') })

              // 实时传输进度条
              if (this.activeFile) {
                Column({ space: 8 }) {
                  Row({ space: 8 }) {
                    LoadingProgress().width(16).height(16).color($r('app.color.accent_blue'))
                    Text(`正在接收：${this.activeFile}`)
                      .fontSize(13)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    Text(`${this.activeProgressPercent()}%`)
                      .fontSize(12)
                      .fontWeight(FontWeight.Bold)
                      .fontColor($r('app.color.accent_blue'))
                  }
                  .width('100%')

                  Progress({ value: this.activeProgressPercent(), total: 100, type: ProgressType.Linear })
                    .width('100%')
                    .color($r('app.color.accent_blue'))

                  Text(`${Formatters.formatBytes(this.activeReceivedBytes)} / ${Formatters.formatBytes(this.activeTotalBytes)}`)
                    .fontSize(11)
                    .fontColor($r('app.color.text_secondary'))
                }
                .width('100%')
                .padding(14)
                .borderRadius(14)
                .backgroundColor($r('app.color.bg_elevated'))
                .border({ width: 1, color: $r('app.color.accent_blue') })
                .alignItems(HorizontalAlign.Start)
              }

              // 已接收文件列表
              Column({ space: 10 }) {
                Row() {
                  Text('已接收的本机文件')
                    .fontSize(15)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))
                  Blank()
                  Text(`${this.files.length} 项`)
                    .fontSize(12)
                    .fontColor($r('app.color.text_secondary'))
                }
                .width('100%')

                if (this.files.length === 0) {
                  Column({ space: 8 }) {
                    SymbolGlyph($r('sys.symbol.folder'))
                      .fontSize(30)
                      .fontColor([$r('app.color.text_muted')])
                    Text('还没有通过 Wi-Fi 传片的文件')
                      .fontSize(14)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                    Text('传完的视频与同名字幕会保存在「本机视频 → Wi-Fi 传片」，离线也能随时看')
                      .fontSize(12)
                      .fontColor($r('app.color.text_secondary'))
                      .textAlign(TextAlign.Center)
                  }
                  .width('100%')
                  .padding({ top: 26, bottom: 26, left: 12, right: 12 })
                  .borderRadius(14)
                  .backgroundColor($r('app.color.bg_elevated'))
                  .border({ width: 0.7, color: $r('app.color.border_subtle') })
                } else {
                  Column() {
                    ForEach(this.files, (file: WifiDiskFile, idx: number) => {
                      Column() {
                        if (idx > 0) {
                          Divider().color($r('app.color.divider')).margin({ left: 56 })
                        }
                        Row({ space: 12 }) {
                          Column() {
                            SymbolGlyph(this.kindSymbol(file.kind))
                              .fontSize(18)
                              .fontColor([$r('app.color.accent_blue')])
                          }
                          .width(38)
                          .height(38)
                          .borderRadius(10)
                          .backgroundColor($r('app.color.fill_subtle'))
                          .justifyContent(FlexAlign.Center)

                          Column({ space: 3 }) {
                            Text(file.name)
                              .fontSize(14)
                              .fontWeight(FontWeight.Medium)
                              .fontColor($r('app.color.text_primary'))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                            Text(`${this.kindLabel(file.kind)} · ${Formatters.formatBytes(file.size)}`)
                              .fontSize(11)
                              .fontColor($r('app.color.text_secondary'))
                          }
                          .layoutWeight(1)
                          .alignItems(HorizontalAlign.Start)

                          if (file.item) {
                            Button('播放')
                              .height(30)
                              .padding({ left: 12, right: 12 })
                              .fontSize(12)
                              .fontColor(Color.White)
                              .backgroundColor($r('app.color.accent_blue'))
                              .borderRadius(8)
                              .onClick(() => this.openFile(file))
                          }

                          Button('删除')
                            .height(30)
                            .padding({ left: 10, right: 10 })
                            .fontSize(12)
                            .fontColor($r('app.color.danger'))
                            .backgroundColor($r('app.color.fill_subtle'))
                            .borderRadius(8)
                            .onClick(() => this.confirmDelete(file))
                        }
                        .width('100%')
                        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
                        .onClick(() => this.openFile(file))
                      }
                    }, (f: WifiDiskFile) => `${f.path}_${f.size}_${f.item ? 1 : 0}`)
                  }
                  .width('100%')
                  .borderRadius(14)
                  .backgroundColor($r('app.color.bg_elevated'))
                  .border({ width: 0.7, color: $r('app.color.border_subtle') })
                }
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
            .padding({ left: 18, right: 18, top: 14, bottom: 32 })
            .width('100%')
          }
          .edgeEffect(EdgeEffect.Spring)
          .layoutWeight(1)
          .width('100%')
          .align(Alignment.TopStart)
          .scrollBar(BarState.Off)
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
