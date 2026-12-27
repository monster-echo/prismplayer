import { Formatters } from '../common/Formatters';
import { PageShell } from '../components/PageShell';
import { MediaArtwork } from '../common/MediaArtwork';
import {
  MediaDetailParams,
  MediaItem,
  MediaSource,
  MusicLaunchParams,
  PlayerLaunchParams,
  RemoteFileEntry,
  SourceBrowserParams
} from '../common/Types';
import { NavHeaderBar } from '../components/NavHeaderBar';
import { PatternPad } from '../components/PatternPad';
import { AppStore } from '../services/AppStore';
import { RemoteSourceClient } from '../services/RemoteSourceClient';

type BrowserFilter = 'media' | 'all' | 'video' | 'subtitle';

interface BreadcrumbSegment {
  label: string;
  path: string;
}

@Entry
@ComponentV2
struct SourceBrowserPage {
  @Local store: AppStore = AppStore.getInstance();
  @Local source: MediaSource | null = null;
  @Local currentDirPath: string = '/';
  @Local pathHistory: string[] = [];
  @Local entries: RemoteFileEntry[] = [];
  @Local loading: boolean = false;
  @Local errorText: string = '';
  @Local filterMode: BrowserFilter = 'media';
  @Local pendingHideEntry: RemoteFileEntry | null = null;
  @Local pendingPattern: string = '';
  @Local pinError: string = '';
  @Local ytSearchQuery: string = '';
  @Local refreshing: boolean = false;

  aboutToAppear(): void {
    const params = this.getUIContext().getRouter().getParams() as SourceBrowserParams | undefined;
    if (params?.source) {
      this.source = params.source;
      const startPath = params.initialPath || params.source.rootPath || '/';
      this.loadDirectory(startPath, false);
    }
  }

  onBackPress(): boolean {
    this.navigateBackOneLevel();
    return true;
  }

  private navigateBackOneLevel(): void {
    if (this.pathHistory.length > 0 && this.source) {
      const prev = this.pathHistory.pop()!;
      this.loadDirectory(prev, false);
    } else {
      this.getUIContext().getRouter().back();
    }
  }

  private async loadDirectory(dirPath: string, pushCurrent: boolean): Promise<void> {
    if (!this.source) return;
    if (pushCurrent) {
      this.pathHistory.push(this.currentDirPath);
    }
    this.currentDirPath = dirPath;
    this.loading = true;
    this.errorText = '';
    try {
      this.entries = await RemoteSourceClient.listDirectory(this.source, dirPath);
    } catch (e) {
      this.entries = [];
      this.errorText = e instanceof Error ? e.message : String(e);
    } finally {
      this.loading = false;
    }
  }

  private getBreadcrumbs(): BreadcrumbSegment[] {
    if (!this.source) return [];
    const root = (this.source.rootPath || '/').replace(/\/+$/, '') || '/';
    const crumbs: BreadcrumbSegment[] = [{ label: this.source.name, path: root }];
    const cleanCur = this.currentDirPath.replace(/\/+$/, '') || '/';
    if (cleanCur === root) return crumbs;
    let rel = cleanCur;
    if (root !== '/' && cleanCur.startsWith(root)) {
      rel = cleanCur.substring(root.length);
    }
    const parts = rel.split('/').filter(p => p.length > 0);
    let acc = root === '/' ? '' : root;
    for (let i = 0; i < parts.length; i++) {
      acc = `${acc}/${parts[i]}`;
      // 本机目录的路径段是百分号编码的，面包屑只展示解码后的名字，路径仍用原串
      const label = this.source.type === 'local' ? this.decodeSegment(parts[i]) : parts[i];
      crumbs.push({ label: label, path: acc });
    }
    return crumbs;
  }

  private decodeSegment(segment: string): string {
    try {
      return decodeURIComponent(segment);
    } catch (_e) {
      return segment;
    }
  }

  private getFilteredEntries(): RemoteFileEntry[] {
    const srcId = this.source ? this.source.id : '';
    const visible = srcId
      ? this.entries.filter(e => !this.store.shouldConcealPath(srcId, e.path))
      : this.entries;
    if (this.filterMode === 'media') {
      return visible.filter(e => e.isDirectory || e.isVideo || !!e.isAudio);
    }
    if (this.filterMode === 'video') {
      return visible.filter(e => e.isDirectory || e.isVideo);
    }
    if (this.filterMode === 'subtitle') {
      return visible.filter(e => e.isDirectory || e.isSubtitle);
    }
    return visible;
  }

  private requestHideFolder(entry: RemoteFileEntry): void {
    if (!this.source) return;
    const isAlready = this.store.isPathRuleHidden(this.source.id, entry.path);
    if (isAlready) {
      const norm = (entry.path || '/').replace(/\\/g, '/').replace(/\/+$/, '') || '/';
      const ruleId = `${this.source.id}::${norm.startsWith('/') ? norm : '/' + norm}`;
      this.store.unhideFolder(ruleId);
      return;
    }
    if (!this.store.hasVaultPattern()) {
      this.pendingHideEntry = entry;
      this.pendingPattern = '';
      this.pinError = '';
      return;
    }
    this.store.hideFolderToVault(this.source.id, entry.path, entry.name);
  }

  private async onPattern(pattern: string): Promise<void> {
    if (!this.pendingHideEntry || !this.source) return;
    if (!this.pendingPattern) {
      this.pendingPattern = pattern;
      this.pinError = '';
      return;
    }
    if (pattern !== this.pendingPattern) {
      this.pendingPattern = '';
      this.pinError = '两次图案不一致，请重画';
      return;
    }
    await this.store.setVaultPattern(pattern);
    await this.store.hideFolderToVault(this.source.id, this.pendingHideEntry.path, this.pendingHideEntry.name);
    this.pendingHideEntry = null;
    this.pendingPattern = '';
    this.pinError = '';
  }

  private findSiblingSubtitleUrl(videoEntry: RemoteFileEntry): string {
    const tracks = Formatters.matchSidecarSubtitles(this.entries, videoEntry.name);
    return tracks.length > 0 ? tracks[0].url : '';
  }

  private async openOrPlayEntry(entry: RemoteFileEntry, directPlay: boolean): Promise<void> {
    if (!this.source) return;
    if (entry.isDirectory) {
      this.loadDirectory(entry.path, true);
      return;
    }
    // 音频交给音乐播放器：先入库，再按同专辑组队列
    if (entry.isAudio) {
      const track: MediaItem = await this.store.addRemoteFileToLibrary(this.source, entry, '');
      const musicParams: MusicLaunchParams = { item: track, queue: this.store.getMusicQueue(track) };
      this.getUIContext().getRouter().pushUrl({ url: 'pages/MusicPlayerPage', params: musicParams });
      return;
    }
    if (!entry.isVideo) return;
    const subUrl = this.findSiblingSubtitleUrl(entry);
    const item: MediaItem = await this.store.addRemoteFileToLibrary(this.source, entry, subUrl);
    if (directPlay) {
      const launch: PlayerLaunchParams = {
        item,
        source: this.source,
        startPositionMs: 0
      };
      this.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params: launch });
    } else {
      const detail: MediaDetailParams = { movie: item };
      this.getUIContext().getRouter().pushUrl({ url: 'pages/MediaDetailPage', params: detail });
    }
  }

  /** 本机目录是 file://docs/... URI，标题栏只展示用户认得的那一段。 */
  private displayPath(): string {
    if (!this.source || this.source.type !== 'local') return this.currentDirPath;
    let p = this.currentDirPath;
    try {
      p = decodeURIComponent(p);
    } catch (_e) {
      // 保留原始路径，避免一个坏字符让整页无法渲染
    }
    // 用户选的目录是 file://docs/.../currentUser/...；沙箱目录只出现在开发联调时
    const markers: string[] = ['/currentUser', '/haps/entry/files'];
    for (let i = 0; i < markers.length; i++) {
      const idx = p.indexOf(markers[i]);
      if (idx >= 0) {
        p = p.substring(idx + markers[i].length);
        break;
      }
    }
    return p || '/';
  }

  @Builder
  filterPill(label: string, mode: BrowserFilter) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.filterMode === mode ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(this.filterMode === mode ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 8, right: 8, top: 8, bottom: 8 })
      .borderRadius(14)
      .backgroundColor(this.filterMode === mode ? $r('app.color.accent_blue') : $r('app.color.bg_elevated'))
      .border({ width: 0.7, color: this.filterMode === mode ? $r('app.color.accent_blue') : $r('app.color.border_subtle') })
      .onClick(() => { this.filterMode = mode; })
  }

  build() {
    Column() {
      NavHeaderBar({
        title: this.source ? this.source.name : '远程目录',
        subtitle: this.displayPath(),
        onBack: () => this.navigateBackOneLevel()
      })

      Stack() {
        PageShell({ maxWidth: 1100 }) {
          Stack({ alignContent: Alignment.Top }) {
            Column() {

              // Interactive Scrollable Breadcrumb Trail
              Scroll() {
                Row({ space: 6 }) {
                  ForEach(this.getBreadcrumbs(), (crumb: BreadcrumbSegment, idx: number) => {
                    Row({ space: 6 }) {
                      if (idx > 0) {
                        Text('/')
                          .fontSize(12)
                          .fontColor($r('app.color.text_muted'))
                      }
                      Text(crumb.label)
                      .fontSize(12)
                      .fontWeight(idx === this.getBreadcrumbs().length - 1 ? FontWeight.Bold : FontWeight.Normal)
                      .fontColor(idx === this.getBreadcrumbs().length - 1 ? $r('app.color.accent_cyan') : $r('app.color.text_secondary'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(7)
                      .backgroundColor(idx === this.getBreadcrumbs().length - 1 ? '#1F38BDF8' : $r('app.color.bg_elevated'))
                      .onClick(() => {
                        if (crumb.path !== this.currentDirPath) {
                          this.pathHistory = this.getBreadcrumbs().slice(0, idx).map(c => c.path);
                          this.loadDirectory(crumb.path, false);
                        }
                      })
                    }
                  }, (c: BreadcrumbSegment) => `${c.path}_${c.label}`)
                }
                .padding({ left: 18, right: 18, top: 10, bottom: 6 })
              }.edgeEffect(EdgeEffect.Spring)
              .scrollable(ScrollDirection.Horizontal)
              .align(Alignment.TopStart)
              .scrollBar(BarState.Off)
              .width('100%')

              if (this.source && this.source.type === 'youtube') {
                Row({ space: 8 }) {
                  TextInput({ text: this.ytSearchQuery, placeholder: '搜索 YouTube 视频或输入关键词...' })
                  .layoutWeight(1)
                  .height(38)
                  .fontSize(13)
                  .fontColor($r('app.color.text_primary'))
                  .backgroundColor($r('app.color.bg_elevated'))
                  .borderRadius(10)
                  .onChange((v: string) => { this.ytSearchQuery = v; })
                  .onSubmit(() => {
                    const q = this.ytSearchQuery.trim();
                    if (q) this.loadDirectory(`/search?q=${q}`, true);
                  })
                  Button('搜索')
                  .height(38)
                  .padding({ left: 14, right: 14 })
                  .fontSize(12)
                  .fontColor(Color.White)
                  .backgroundColor($r('app.color.accent_blue'))
                  .borderRadius(10)
                  .onClick(() => {
                    const q = this.ytSearchQuery.trim();
                    if (q) this.loadDirectory(`/search?q=${q}`, true);
                  })
                }
                .width('100%')
                .padding({ left: 18, right: 18, top: 4, bottom: 6 })
              }

              // Filter + Quick Close to Sources Row
              Row({ space: 8 }) {
                this.filterPill('影音', 'media')
                this.filterPill('视频', 'video')
                this.filterPill('字幕', 'subtitle')
                this.filterPill('全部', 'all')
                Blank()
                Text(`${this.getFilteredEntries().length} 项`)
                .fontSize(11)
                .fontColor($r('app.color.text_body_muted'))
                if (this.pathHistory.length > 0) {
                  Text('关闭')
                  .fontSize(12)
                  .fontColor($r('app.color.accent_blue'))
                  .padding({ left: 8, right: 4 })
                  .onClick(() => this.getUIContext().getRouter().back())
                }
              }
              .width('100%')
              .padding({ left: 18, right: 18, top: 4, bottom: 10 })

              if (this.loading) {
                Column({ space: 10 }) {
                  LoadingProgress().width(36).height(36).color($r('app.color.accent_blue'))
                  Text('正在读取目录与片源列表...').fontSize(13).fontColor($r('app.color.text_body_muted'))
                }
                .width('100%')
                .padding({ top: 72 })
              } else if (this.errorText) {
                Column({ space: 12 }) {
                  Column() {
                    SymbolGlyph($r('sys.symbol.exclamationmark_circle_fill'))
                    .fontSize(26)
                    .fontColor([$r('app.color.warning')])
                  }
                  .width(52)
                  .height(52)
                  .borderRadius(26)
                  .backgroundColor('#22FBBF24')
                  .justifyContent(FlexAlign.Center)

                  Text('暂时无法打开目录')
                  .fontSize(16)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))

                  Text(Formatters.toFriendlyError(this.errorText))
                  .fontSize(13)
                  .lineHeight(20)
                  .fontColor($r('app.color.text_secondary'))
                  .textAlign(TextAlign.Center)
                  .constraintSize({ maxWidth: 340 })

                  Row({ space: 10 }) {
                    Button('重新加载')
                    .height(38)
                    .padding({ left: 18, right: 18 })
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                    .backgroundColor($r('app.color.accent_blue'))
                    .borderRadius(10)
                    .onClick(() => this.loadDirectory(this.currentDirPath, false))
                    Button('返回片源')
                    .height(38)
                    .padding({ left: 16, right: 16 })
                    .fontSize(13)
                    .fontColor($r('app.color.text_primary'))
                    .backgroundColor($r('app.color.bg_elevated'))
                    .borderRadius(10)
                    .border({ width: 0.7, color: $r('app.color.fill_strong') })
                    .onClick(() => this.getUIContext().getRouter().back())
                  }
                }
                .width('100%')
                .padding({ left: 28, right: 28, top: 60 })
              } else if (this.getFilteredEntries().length === 0) {
                Column({ space: 10 }) {
                  Image($r('app.media.ic_file_folder')).width(44).height(44)
                  Text(this.filterMode === 'all' ? '当前目录为空' : '当前目录没有符合筛选条件的文件')
                    .fontSize(14).fontColor($r('app.color.text_secondary'))
                  if (this.filterMode !== 'all') {
                    Button('查看全部文件').fontSize(14).height(40)
                      .backgroundColor($r('app.color.accent_blue')).fontColor(Color.White)
                      .onClick(() => { this.filterMode = 'all'; })
                  }
                }
                .width('100%')
                .padding({ top: 64 })
              } else {
                Refresh({ refreshing: this.refreshing!! }) {
                List({ space: 8 }) {
                  ForEach(this.getFilteredEntries(), (entry: RemoteFileEntry) => {
                    ListItem() {
                      Row({ space: 12 }) {
                        Column() {
                          Image(MediaArtwork.fileEntryIcon(entry))
                          .width(24)
                          .height(24)
                        }
                        .width(40)
                        .height(40)
                        .borderRadius(10)
                        .backgroundColor($r('app.color.bg_secondary'))
                        .justifyContent(FlexAlign.Center)

                        Column({ space: 3 }) {
                          Text(entry.name)
                          .fontSize(14)
                          .fontWeight(entry.isVideo || entry.isAudio || entry.isDirectory ? FontWeight.Medium : FontWeight.Normal)
                          .fontColor(entry.isVideo || entry.isAudio || entry.isDirectory ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          Row({ space: 8 }) {
                            if (entry.isDirectory) {
                              Text(entry.lastModified || '文件夹').fontSize(11).fontColor($r('app.color.text_body_muted'))
                            } else {
                              Text(
                              entry.size > 0
                              ? Formatters.formatBytes(entry.size)
                              : (entry.lastModified || '网络流媒体')
                              ).fontSize(11).fontColor($r('app.color.text_body_muted'))
                              if (entry.isAudio) {
                                Text('音乐').fontSize(10).fontColor($r('app.color.accent_blue'))
                              } else if (entry.isSubtitle) {
                                Text('外挂字幕').fontSize(10).fontColor($r('app.color.success'))
                              } else if (entry.name.toLowerCase().endsWith('.nfo')) {
                                Text('NFO 元数据').fontSize(10).fontColor($r('app.color.accent_cyan'))
                              } else if (entry.isVideo && this.findSiblingSubtitleUrl(entry)) {
                                Text('已匹配字幕').fontSize(10).fontColor($r('app.color.success'))
                              }
                            }
                          }
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)

                        if (entry.isVideo || entry.isAudio) {
                          Row({ space: 6 }) {
                            Button() {
                              Row({ space: 4 }) {
                                SymbolGlyph($r('sys.symbol.play_fill')).fontSize(12).fontColor([Color.White])
                                Text('播放').fontSize(12).fontColor(Color.White)
                              }
                            }
                            .height(32)
                            .padding({ left: 10, right: 11 })
                            .backgroundColor($r('app.color.accent_blue'))
                            .borderRadius(8)
                            .onClick(() => this.openOrPlayEntry(entry, true))

                          }
                        } else if (entry.isDirectory) {
                          if (this.source && this.store.isPathRuleHidden(this.source.id, entry.path)) {
                            Image($r('app.media.ic_lock_vault')).width(16).height(16)
                          }
                          Button({ type: ButtonType.Circle }) {
                            SymbolGlyph($r('sys.symbol.ellipsis_circle'))
                            .fontSize(17)
                            .fontColor([$r('app.color.text_secondary')])
                          }
                          .width(30)
                          .height(30)
                          .backgroundColor($r('app.color.bg_secondary'))
                          .bindMenu([
                          {
                            value: '打开目录',
                            action: () => this.openOrPlayEntry(entry, false)
                          },
                          {
                            value: (this.source && this.store.isPathRuleHidden(this.source.id, entry.path))
                            ? '取消隐藏'
                            : '隐藏到保险库（整个目录）',
                            action: () => this.requestHideFolder(entry)
                          }
                          ])
                        }
                      }
                      .width('100%')
                      .padding(12)
                      .borderRadius(12)
                      .backgroundColor($r('app.color.bg_elevated'))
                      .border({ width: 0.8, color: $r('app.color.fill_strong') })
                      .onClick(() => this.openOrPlayEntry(entry, true))
                    }
                  }, (entry: RemoteFileEntry) => entry.path)
                }
                .width('100%')
                .height('100%')
                .padding({ left: 18, right: 18, bottom: 20 })
                }
                .layoutWeight(1)
                .width('100%')
                .onRefreshing(async () => {
                  this.refreshing = true;
                  if (!this.loading) {
                    await this.loadDirectory(this.currentDirPath, false);
                  }
                  this.refreshing = false;
                })
              }
            }
            .width('100%')
            .height('100%')

            if (this.pendingHideEntry) {
              Stack({ alignContent: Alignment.Top }) {
                Column()
                .width('100%')
                .height('100%')
                .backgroundColor($r('app.color.scrim_backdrop'))
                .onClick(() => { this.pendingHideEntry = null; })

                Column({ space: 10 }) {
                  Text('设置解锁图案')
                  .fontSize(16)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))
                  Text(`将隐藏「${this.pendingHideEntry.name}」`)
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(this.pendingPattern ? '再次绘制确认' : '绘制图案（至少 4 点）')
                  .fontSize(12)
                  .fontColor($r('app.color.text_body_muted'))
                  PatternPad({
                    padSize: 230,
                    onComplete: (pattern: string) => { this.onPattern(pattern); },
                    onInvalid: (message: string) => { this.pinError = message; }
                  })
                  if (this.pinError) {
                    Text(this.pinError)
                    .fontSize(11)
                    .fontColor($r('app.color.danger'))
                  }
                  Button('取消')
                  .width('100%')
                  .height(38)
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                  .backgroundColor($r('app.color.bg_secondary'))
                  .borderRadius(9)
                  .onClick(() => { this.pendingHideEntry = null; })
                }
                .width('90%')
                .constraintSize({ maxWidth: 380 })
                .padding(18)
                .margin({ top: 80 })
                .borderRadius(16)
                .backgroundColor($r('app.color.bg_elevated'))
                .border({ width: 1, color: '#55F5B841' })
                .shadow({ radius: 24, color: '#CC000000', offsetX: 0, offsetY: 8 })
              }
              .width('100%')
              .height('100%')
            }
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.bg_primary'))
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.bg_primary'))
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_primary'))
  }
}
