import { TmdbCandidate } from '../common/Types';
import { BreakpointType } from '../common/Constants';
import { Formatters } from '../common/Formatters';
import { Layout } from '../common/Layout';
import { MediaArtwork } from '../common/MediaArtwork';
import {
  MediaDetailParams,
  MediaItem,
  MediaSource,
  PlayerLaunchParams,
  SeriesGroup,
  WatchHistoryRecord
} from '../common/Types';
import { NavHeaderBar } from '../components/NavHeaderBar';
import { LibraryCatalog } from '../services/LibraryCatalog';
import { AppStore } from '../services/AppStore';
import { CastMember, TmdbDetailCredits, TmdbScraper } from '../services/TmdbScraper';

@Entry
@ComponentV2
struct MediaDetailPage {
  @Local store: AppStore = AppStore.getInstance();
  @Local movie: MediaItem | null = null;
  @Local movieVersions: MediaItem[] = [];
  @Local series: SeriesGroup | null = null;
  @Local primaryEpisodeId: string = '';
  @Local showScrapeSheet: boolean = false;
  private scrapeInput: TextInputController = new TextInputController();
  @Local scrapeQuery: string = '';
  @Local scrapeBusy: boolean = false;
  @Local scrapeTip: string = '';
  @Local scrapeResults: TmdbCandidate[] = [];
  @Local backdropFailed: boolean = false;
  @Local posterFailed: boolean = false;
  @Local showTechInfo: boolean = false;
  @Local isFav: boolean = false;
  @Local isWatched: boolean = false;
  @Local refreshing: boolean = false;
  @Local detailCredits: TmdbDetailCredits | null = null;

  aboutToAppear(): void {
    const params = this.getUIContext().getRouter().getParams() as MediaDetailParams | undefined;
    const group = params?.movie ? this.store.visibleSeriesFor(params.movie) : params?.series;
    if (group) {
      this.series = this.store.getSeriesGroups().find(g => g.seriesKey === group.seriesKey) || group;
      this.selectPrimaryEpisode(params?.movie?.id || '');
      this.loadDetailCredits('tv', this.series.tmdbId, this.series.title, this.series.year);
    } else if (params?.movie) {
      const latest = this.store.mediaItems.find(m => m.id === params.movie!.id);
      this.movie = latest ? latest : params.movie;
      this.movieVersions = this.store.getMediaVersions(this.movie.id);
      this.isFav = this.movie.isFavorite === true;
      const hist = this.store.getHistoryForItem(this.movie.id);
      this.isWatched = !!hist && hist.finished;
      this.loadDetailCredits('movie', this.movie.tmdbId, this.movie.title, this.movie.year);
    }
  }

  private selectPrimaryEpisode(requested: string): void {
    if (!this.series || this.series.episodes.length === 0) return;
    const episodes = this.series.episodes;
    const ids = new Set<string>(episodes.map(ep => ep.id));
    const recent = this.store.getVisibleWatchHistory().find(h => ids.has(h.itemId) &&
      LibraryCatalog.resumePosition(h) > 0);
    const targetId = ids.has(requested) ? requested : (recent?.itemId || episodes[0].id);
    const primary = episodes.find(ep => ep.id === targetId) || episodes[0];
    this.primaryEpisodeId = primary.id;
    this.isFav = primary.isFavorite === true;
    this.isWatched = this.store.getHistoryForItem(primary.id)?.finished === true;
  }

  private loadDetailCredits(kind: 'movie' | 'tv', tmdbId: number, title: string, year: number): void {
    const target = this.getPrimaryItem();
    if (!target || target.sourceType === 'local' || this.store.isPathRuleHidden(target.sourceId, target.remotePath) ||
      this.store.isContentVaultHidden(target)) return;
    TmdbScraper.fetchDetailCredits(this.store.settings, kind, tmdbId, title, year)
      .then((res: TmdbDetailCredits | null) => {
        if (res) {
          this.detailCredits = res;
        }
      })
      .catch(() => {});
  }

  private async toggleWatchedState(): Promise<void> {
    const target = this.getPrimaryItem();
    if (!target) return;
    const nextWatched = !this.isWatched;
    this.isWatched = nextWatched;
    const prev = this.store.getHistoryForItem(target.id);
    if (nextWatched) {
      await this.store.saveWatchProgress({
        itemId: target.id,
        title: target.title,
        subtitleLabel: target.qualityTag || '',
        posterUrl: target.posterUrl,
        streamUrl: target.streamUrl,
        sourceId: target.sourceId,
        positionMs: target.durationMs > 0 ? target.durationMs : (prev?.positionMs || 60000),
        durationMs: target.durationMs > 0 ? target.durationMs : (prev?.durationMs || 60000),
        audioTrackIndex: prev?.audioTrackIndex ?? -1,
        subtitleTrackIndex: prev?.subtitleTrackIndex ?? -1,
        subtitleDelayMs: prev?.subtitleDelayMs ?? 0,
        playbackRate: prev?.playbackRate ?? 1.0,
        maskEnabled: prev?.maskEnabled ?? -1,
        maskYTop: prev?.maskYTop ?? -1,
        maskYBottom: prev?.maskYBottom ?? -1,
        updatedAt: Date.now(),
        finished: true
      });
    } else {
      await this.store.deleteWatchHistoryItem(target.id);
    }
  }

  private formattedRuntime(): string {
    const mins = this.detailCredits?.runtimeMin || (this.movie && this.movie.durationMs > 60000 ? Math.round(this.movie.durationMs / 60000) : 0);
    if (mins <= 0) return '';
    const h = Math.floor(mins / 60);
    const m = mins % 60;
    return h > 0 ? `${h} 小时 ${m} 分钟` : `${m} 分钟`;
  }

  onBackPress(): boolean {
    this.getUIContext().getRouter().back();
    return true;
  }

  private getPrimaryItem(): MediaItem | null {
    if (this.movie) return this.movie;
    if (this.series && this.series.episodes.length > 0) {
      return this.series.episodes.find(ep => ep.id === this.primaryEpisodeId) || this.series.episodes[0];
    }
    return null;
  }

  private getPrimaryHistory(): WatchHistoryRecord | undefined {
    const primary = this.getPrimaryItem();
    return primary ? this.store.getHistoryForItem(primary.id) : undefined;
  }

  private synopsis(): string {
    return (this.detailCredits?.overview || this.movie?.overview || this.series?.overview || '').trim();
  }

  private playLabel(): string {
    const item = this.getPrimaryItem();
    const pos = LibraryCatalog.resumePosition(this.getPrimaryHistory());
    const episode = this.series && item && item.episodeNo > 0 ? `第 ${item.episodeNo} 集` : '';
    if (pos > 0) return `继续${episode || '播放'} · ${Formatters.formatDuration(pos)}`;
    return episode ? `播放${episode}` : '立即播放';
  }

  private getTitle(): string {
    if (this.movie) return this.movie.title;
    if (this.series) return this.series.title;
    return '影片详情';
  }

  private getBackdrop(): string {
    if (this.movie) return this.movie.backdropUrl || this.movie.posterUrl;
    if (this.series) return this.series.backdropUrl || this.series.posterUrl;
    return '';
  }

  private getPoster(): string {
    if (this.movie) return this.movie.posterUrl;
    if (this.series) return this.series.posterUrl;
    return '';
  }

  private getYear(): number {
    return this.movie ? this.movie.year : (this.series ? this.series.year : 0);
  }

  private getRating(): number {
    return this.movie ? this.movie.rating : (this.series ? this.series.rating : 0);
  }

  private getSource(sourceId: string): MediaSource | undefined {
    return this.store.sources.find(s => s.id === sourceId);
  }

  private launchPlayer(item: MediaItem, startPosMs: number): void {
    if (this.series && this.primaryEpisodeId !== item.id) this.selectPrimaryEpisode(item.id);
    const params: PlayerLaunchParams = {
      item,
      source: this.getSource(item.sourceId),
      startPositionMs: startPosMs,
      playlist: this.series ? this.series.episodes : undefined
    };
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/PlayerPage',
      params
    });
  }

  @Builder
  specBadge(icon: Resource, text: string, tint: ResourceColor) {
    Row({ space: 5 }) {
      Image(icon)
        .width(14)
        .height(14)
      Text(text)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(tint)
    }
    .padding({ left: 9, right: 9, top: 5, bottom: 5 })
    .borderRadius(8)
    .backgroundColor($r('app.color.fill_subtle'))
    .border({ width: 0.6, color: $r('app.color.fill_strong') })
  }

  private bp(): BreakpointType {
    return this.store.currentBreakpoint;
  }

  /** 详情页在宽窗里收窄并居中，避免简介一行拉出 2000vp。 */
  private contentWidth(): number {
    return Layout.contentWidth(this.store.windowWidthVp, this.bp(), 0);
  }

  private heroHeight(): number {
    if (this.bp() === 'sm') return 250;
    if (this.bp() === 'md') return 300;
    return 352;
  }

  private posterWidth(): number {
    return this.bp() === 'sm' ? 96 : 148;
  }

  private posterHeight(): number {
    return this.bp() === 'sm' ? 140 : 216;
  }

  /** 下拉刷新：重读影库数据并同步当前影片/剧集的最新状态。 */
  private async refreshDetail(): Promise<void> {
    await this.store.reloadAllData();
    if (this.movie) {
      const latest = this.store.mediaItems.find(m => m.id === this.movie!.id);
      if (latest) this.movie = latest;
    } else if (this.series) {
      const grp = this.store.getSeriesGroups().find(g => g.seriesKey === this.series!.seriesKey);
      if (grp) {
        this.series = grp;
        this.selectPrimaryEpisode(this.primaryEpisodeId);
      }
    }
  }

  build() {
    Row() {
    Column() {
      NavHeaderBar({
        inset: 0,
        title: this.getTitle(),
        subtitle: this.series ? `剧集 · 共 ${this.series.episodes.length} 集` : (this.movie?.qualityTag || '高清片源'),
        rightLabel: '匹配',
        rightIcon: $r('sys.symbol.wand_and_stars_fill'),
        onBack: () => this.getUIContext().getRouter().back(),
        onRightAction: () => {
          const primary = this.getPrimaryItem();
          if (primary) {
            this.scrapeQuery = primary.mediaType === 'episode' ? primary.seriesTitle : primary.title;
          }
          this.scrapeTip = '';
          this.scrapeResults = [];
          this.showScrapeSheet = true;
        }
      })

      Refresh({ refreshing: this.refreshing!! }) {
      Scroll() {
        Column({ space: 18 }) {
          // Cinema Backdrop + Poster + Core Identity
          Stack({ alignContent: Alignment.BottomStart }) {
            if (this.getBackdrop() && !this.backdropFailed) {
              Image(MediaArtwork.resolve(this.getBackdrop()))
                .width('100%')
                .height(this.heroHeight())
                .objectFit(ImageFit.Cover)
                .onError(() => { this.backdropFailed = true; })
            } else {
              Stack({ alignContent: Alignment.TopEnd }) {
                Column()
                  .width('100%')
                  .height(this.heroHeight())
                  .linearGradient({
                    angle: 135,
                    colors: [
                      [MediaArtwork.paletteFor(this.getTitle()).top, 0],
                      [MediaArtwork.paletteFor(this.getTitle()).bottom, 1]
                    ]
                  })
                Image($r('app.media.art_cinema_motif'))
                  .width(260)
                  .height(150)
                  .objectFit(ImageFit.Contain)
                  .margin({ top: 10, right: 6 })
              }
              .width('100%')
              .height(this.heroHeight())
            }

            Column()
              .width('100%')
              .height(this.heroHeight())
              .linearGradient({
                angle: 180,
                colors: [['#1A0A0B0F', 0], ['#990A0B0F', 0.52], ['#FF0A0B0F', 1]]
              })

            Row({ space: 16 }) {
              if (this.getPoster() && !this.posterFailed) {
                Image(MediaArtwork.resolve(this.getPoster()))
                  .width(this.posterWidth())
                  .height(this.posterHeight())
                  .objectFit(ImageFit.Cover)
                  .borderRadius(12)
                  .border({ width: 1, color: '#44FFFFFF' })
                  .shadow({ radius: 14, color: '#CC000000', offsetX: 0, offsetY: 6 })
                  .onError(() => { this.posterFailed = true; })
              } else {
                Column({ space: 8 }) {
                  Image($r('app.media.ic_file_video'))
                    .width(34)
                    .height(34)
                  Text(this.getTitle().split(' (')[0])
                    .fontSize(11)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Color.White)
                    .maxLines(2)
                    .textAlign(TextAlign.Center)
                    .padding({ left: 6, right: 6 })
                }
                .width(this.posterWidth())
                .height(this.posterHeight())
                .justifyContent(FlexAlign.Center)
                .linearGradient({
                  angle: 150,
                  colors: [
                    [MediaArtwork.paletteFor(this.getTitle()).top, 0],
                    [MediaArtwork.paletteFor(this.getTitle()).bottom, 1]
                  ]
                })
                .borderRadius(12)
                .border({ width: 1, color: $r('app.color.fill_strong') })
                .shadow({ radius: 14, color: '#CC000000', offsetX: 0, offsetY: 6 })
              }

              Column({ space: 7 }) {
                Text(this.getTitle())
                  .fontSize(this.bp() === 'sm' ? 22 : (this.bp() === 'xl' ? 32 : 28))
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textShadow({ radius: 8, color: '#CC000000', offsetX: 0, offsetY: 2 })

                if (this.detailCredits && this.detailCredits.director) {
                  Text(`导演：${this.detailCredits.director}`)
                    .fontSize(12)
                    .fontColor('#E2E8F0')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                } else if (this.movie && this.movie.originalTitle && this.movie.originalTitle !== this.movie.title) {
                  Text(this.movie.originalTitle)
                    .fontSize(12)
                    .fontColor($r('app.color.text_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }

                Row({ space: 8 }) {
                  if (this.getYear() > 0) {
                    Text(`${this.getYear()}`)
                      .fontSize(11)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#F8FAFC')
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(6)
                      .backgroundColor('#990A0B0F')
                  }
                  if (this.formattedRuntime()) {
                    Text(this.formattedRuntime())
                      .fontSize(11)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#F8FAFC')
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(6)
                      .backgroundColor('#990A0B0F')
                  }
                  if (this.getRating() > 0) {
                    Row({ space: 4 }) {
                      SymbolGlyph($r('sys.symbol.star_fill'))
                        .fontSize(12)
                        .fontColor([$r('app.color.accent_gold')])
                      Text(this.getRating().toFixed(1))
                        .fontSize(11)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.accent_gold'))
                    }
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(6)
                    .backgroundColor('#26F5B841')
                  }
                }

                if (this.detailCredits && this.detailCredits.genres.length > 0) {
                  Text(this.detailCredits.genres.join(' · '))
                    .fontSize(11)
                    .fontColor('#CBD5E1')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .padding({ left: 20, right: 20, bottom: 10 })
            .alignItems(VerticalAlign.Bottom)
          }
          .width('100%')

          Column({ space: 18 }) {
            // Vector Technical Badges Strip
            if (this.getPrimaryItem()) {
              Row({ space: 8 }) {
                if (this.getPrimaryItem()!.qualityTag) {
                  this.specBadge($r('app.media.ic_codec_hw'), this.getPrimaryItem()!.qualityTag, $r('app.color.accent_cyan'))
                }
                if (this.getPrimaryItem()!.subtitleUrl) {
                  this.specBadge($r('app.media.ic_file_subtitle'), '外挂字幕', $r('app.color.success'))
                }
                if (this.getPrimaryItem()!.fileSize > 0) {
                  this.specBadge($r('app.media.ic_cache_proxy'), Formatters.formatBytes(this.getPrimaryItem()!.fileSize), $r('app.color.text_primary'))
                }
              }
              .width('100%')
            }

            // Primary Playback Buttons（主播放按钮独占第一行，收藏/已看/私密放第二行，避免窄屏挤压文字溢出）
            if (this.getPrimaryItem()) {
              Column({ space: 10 }) {
                Row({ space: 10 }) {
                  Button() {
                    Row({ space: 8 }) {
                      SymbolGlyph($r('sys.symbol.play_fill'))
                        .fontSize(16)
                        .fontColor([Color.White])
                      Text(this.playLabel())
                        .fontSize(15)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(Color.White)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .flexShrink(1)
                    }
                    .padding({ left: 14, right: 14 })
                  }
                  .layoutWeight(1)
                  .height(48)
                  .clip(true)
                  .backgroundColor($r('app.color.accent_blue'))
                  .borderRadius(12)
                  .onClick(() => {
                    const target = this.getPrimaryItem()!;
                    const h = this.getPrimaryHistory();
                    const pos = LibraryCatalog.resumePosition(h);
                    this.launchPlayer(target, pos);
                  })

                  if (LibraryCatalog.resumePosition(this.getPrimaryHistory()) > 0) {
                    Button() {
                      Row({ space: 5 }) {
                        SymbolGlyph($r('sys.symbol.arrow_counterclockwise_clock'))
                          .fontSize(14)
                          .fontColor([$r('app.color.text_primary')])
                        Text('重播')
                          .fontSize(13)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('app.color.text_primary'))
                          .maxLines(1)
                      }
                    }
                    .height(48)
                    .padding({ left: 16, right: 16 })
                    .backgroundColor($r('app.color.bg_elevated'))
                    .borderRadius(12)
                    .border({ width: 0.8, color: $r('app.color.fill_strong') })
                    .onClick(() => this.launchPlayer(this.getPrimaryItem()!, 0))
                  }
                }
                .width('100%')

                Row({ space: 10 }) {
                  Button() {
                    Row({ space: 6 }) {
                      SymbolGlyph(this.isFav ? $r('sys.symbol.heart_fill') : $r('sys.symbol.heart'))
                        .fontSize(15)
                        .fontColor([this.isFav ? '#EF4444' : $r('app.color.text_primary')])
                      Text(this.isFav ? '已收藏' : '收藏')
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.isFav ? '#EF4444' : $r('app.color.text_primary'))
                        .maxLines(1)
                    }
                  }
                  .layoutWeight(1)
                  .height(40)
                  .clip(true)
                  .backgroundColor($r('app.color.bg_elevated'))
                  .borderRadius(10)
                  .border({ width: 0.7, color: this.isFav ? '#55EF4444' : $r('app.color.border_subtle') })
                  .onClick(async () => {
                    const target = this.getPrimaryItem();
                    if (target) {
                      this.isFav = await this.store.toggleFavorite(target.id);
                    }
                  })

                  if (this.getPrimaryItem()) {
                    Button() {
                      Row({ space: 6 }) {
                        SymbolGlyph(this.isWatched ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.checkmark_circle'))
                          .fontSize(15)
                          .fontColor([this.isWatched ? $r('app.color.success') : $r('app.color.text_primary')])
                        Text(this.series ? (this.isWatched ? '本集已看' : '标记本集') : (this.isWatched ? '已看完' : '标为已看'))
                          .fontSize(12)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(this.isWatched ? $r('app.color.success') : $r('app.color.text_primary'))
                          .maxLines(1)
                      }
                    }
                    .layoutWeight(1)
                    .height(40)
                    .clip(true)
                    .backgroundColor($r('app.color.bg_elevated'))
                    .borderRadius(10)
                    .border({ width: 0.7, color: this.isWatched ? '#5510B981' : $r('app.color.border_subtle') })
                    .accessibilityText(this.isWatched ? '取消标记已看' : '标为已看')
                    .onClick(() => { this.toggleWatchedState(); })
                  }

                  Button() {
                    Row({ space: 6 }) {
                      SymbolGlyph($r('sys.symbol.lock_fill'))
                        .fontSize(14)
                        .fontColor([$r('app.color.accent_gold')])
                      Text('私密')
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.text_primary'))
                        .maxLines(1)
                    }
                  }
                  .layoutWeight(1)
                  .height(40)
                  .clip(true)
                  .backgroundColor($r('app.color.bg_elevated'))
                  .borderRadius(10)
                  .border({ width: 0.7, color: $r('app.color.border_subtle') })
                  .onClick(() => {
                    const target = this.getPrimaryItem();
                    if (target) this.requestVaultHide(target);
                  })
                }
                .width('100%')
              }
              .width('100%')
              .constraintSize({ maxWidth: 560 })
              .alignSelf(ItemAlign.Start)
            }

            if (this.synopsis()) {
              Column({ space: 8 }) {
                Text('剧情简介')
                  .fontSize(15).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
                if (this.detailCredits && this.detailCredits.tagline) {
                  Text(`“${this.detailCredits.tagline}”`)
                    .fontSize(12).fontStyle(FontStyle.Italic).fontColor($r('app.color.accent_blue'))
                }
                Text(this.synopsis())
                  .fontSize(14).lineHeight(this.bp() === 'sm' ? 22 : 24)
                  .fontColor($r('app.color.text_secondary')).width('100%')
              }
              .width('100%').constraintSize({ maxWidth: 780 }).alignItems(HorizontalAlign.Start)
            }

            // Plex 风格演员表与工作人员（圆形头像横向轨道）
            if (this.detailCredits && this.detailCredits.cast.length > 0) {
              Column({ space: 10 }) {
                Text('演员表和工作人员')
                  .fontSize(15)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))

                Scroll() {
                  Row({ space: 14 }) {
                    ForEach(this.detailCredits.cast, (person: CastMember) => {
                      Column({ space: 6 }) {
                        if (person.profileUrl) {
                          Image(MediaArtwork.resolve(person.profileUrl))
                            .width(68)
                            .height(68)
                            .borderRadius(34)
                            .objectFit(ImageFit.Cover)
                            .backgroundColor($r('app.color.bg_elevated'))
                            .border({ width: 0.8, color: $r('app.color.fill_strong') })
                        } else {
                          Column() {
                            Text(person.name.substring(0, 1).toUpperCase())
                              .fontSize(22)
                              .fontWeight(FontWeight.Bold)
                              .fontColor($r('app.color.text_secondary'))
                          }
                          .width(68)
                          .height(68)
                          .borderRadius(34)
                          .backgroundColor($r('app.color.bg_elevated'))
                          .border({ width: 0.8, color: $r('app.color.border_subtle') })
                          .justifyContent(FlexAlign.Center)
                        }

                        Text(person.name)
                          .fontSize(12)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('app.color.text_primary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .textAlign(TextAlign.Center)
                          .width(76)

                        if (person.character) {
                          Text(person.character)
                            .fontSize(10)
                            .fontColor($r('app.color.text_body_muted'))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .textAlign(TextAlign.Center)
                            .width(76)
                        }
                      }
                      .alignItems(HorizontalAlign.Center)
                    }, (person: CastMember) => `${person.name}_${person.character}`)
                  }
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .edgeEffect(EdgeEffect.Spring)
                .align(Alignment.TopStart)
                .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }

            // Series Episodes List
            if (this.series && this.series.episodes.length > 0) {
              Column({ space: 10 }) {
                Text(`剧集列表 · 共 ${this.series.episodes.length} 集`)
                  .fontSize(16)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))

                ForEach(this.series.episodes, (ep: MediaItem) => {
                  Column({ space: 8 }) {
                    Row({ space: 12 }) {
                      Text(`S${ep.seasonNo < 10 ? '0' + ep.seasonNo : ep.seasonNo}E${ep.episodeNo < 10 ? '0' + ep.episodeNo : ep.episodeNo}`)
                        .fontSize(12)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.accent_blue'))
                        .padding({ left: 9, right: 9, top: 5, bottom: 5 })
                        .borderRadius(7)
                        .backgroundColor('#225E8BFF')

                      Column({ space: 3 }) {
                        Text(ep.title || ep.fileName)
                          .fontSize(14)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('app.color.text_primary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        Row({ space: 8 }) {
                          Text(ep.qualityTag || '剧集')
                            .fontSize(11)
                            .fontColor($r('app.color.accent_cyan'))
                          if (ep.fileSize > 0) {
                            Text(Formatters.formatBytes(ep.fileSize))
                              .fontSize(11)
                              .fontColor($r('app.color.text_body_muted'))
                          }
                          if (ep.subtitleUrl) {
                            Image($r('app.media.ic_file_subtitle')).width(14).height(14)
                          }
                        }
                      }
                      .layoutWeight(1)
                      .alignItems(HorizontalAlign.Start)

                      SymbolGlyph($r('sys.symbol.play_circle_fill'))
                        .fontSize(26)
                        .fontColor([$r('app.color.accent_blue')])
                    }
                    .width('100%')

                    if (this.store.getHistoryForItem(ep.id) && this.store.getHistoryForItem(ep.id)!.durationMs > 0) {
                      Row() {
                        Row()
                          .width(`${Math.min(100, Math.round((this.store.getHistoryForItem(ep.id)!.positionMs / this.store.getHistoryForItem(ep.id)!.durationMs) * 100))}%`)
                          .height(3)
                          .backgroundColor($r('app.color.accent_blue'))
                      }
                      .width('100%')
                      .height(3)
                      .backgroundColor($r('app.color.bg_secondary'))
                      .borderRadius(2)
                    }
                  }
                  .width('100%')
                  .padding(14)
                  .borderRadius(12)
                  .backgroundColor($r('app.color.bg_elevated'))
                  .border({ width: 0.8, color: this.primaryEpisodeId === ep.id ?
                    $r('app.color.accent_blue') : $r('app.color.border_subtle') })
                  .onClick(() => {
                    const eh = this.store.getHistoryForItem(ep.id);
                    this.launchPlayer(ep, LibraryCatalog.resumePosition(eh));
                  })
                }, (ep: MediaItem) => ep.id)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
            // Collapsible File & Source Technical Specification Card
            if (this.getPrimaryItem()) {
              Column({ space: 10 }) {
                Row({ space: 8 }) {
                  Image($r('app.media.ic_file_video')).width(18).height(18)
                  Text(this.series ? '本集文件与片源' : '文件与片源详情').fontSize(14).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
                  Blank()
                  Text(this.getSource(this.getPrimaryItem()!.sourceId)?.name || '本地媒体库')
                    .fontSize(12)
                    .fontColor($r('app.color.text_body_muted'))
                  Image($r('app.media.ic_chevron_right'))
                    .width(16)
                    .height(16)
                    .fillColor($r('app.color.text_muted'))
                    .rotate({ angle: this.showTechInfo ? 90 : 0 })
                }
                .width('100%')
                .onClick(() => { this.showTechInfo = !this.showTechInfo; })

                if (this.showTechInfo) {
                  Divider().color($r('app.color.divider'))
                  this.techRow('文件名', this.getPrimaryItem()!.fileName)
                  this.techRow('片源位置', this.getSource(this.getPrimaryItem()!.sourceId)?.name || '本地媒体库')
                  if (this.getPrimaryItem()!.remotePath) {
                    if (this.isLocalItem()) {
                      this.techRow('本地路径', this.localPathLabel())
                    } else {
                      this.techRow('远程路径', this.getPrimaryItem()!.remotePath)
                    }
                  }
                  if (this.getPrimaryItem()!.fileSize > 0) {
                    this.techRow('体积大小', Formatters.formatBytes(this.getPrimaryItem()!.fileSize))
                  }
                  if (this.getPrimaryItem()!.durationMs > 0) {
                    this.techRow('总时长', Formatters.formatDuration(this.getPrimaryItem()!.durationMs))
                  }
                  this.techRow('外挂字幕', this.getPrimaryItem()!.subtitleUrl ? '已匹配同目录字幕轨' : '待播放时手动加载或无外挂字幕')
                }
              }
              .width('100%')
              .padding(16)
              .borderRadius(14)
              .backgroundColor($r('app.color.bg_elevated'))
              .border({ width: 0.8, color: $r('app.color.border_subtle') })
              .alignItems(HorizontalAlign.Start)
            }

            if (this.movie && this.movieVersions.length > 1) {
              Column({ space: 8 }) {
                Text(`版本选择 (${this.movieVersions.length})`)
                  .fontSize(14)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))
                Flex({ wrap: FlexWrap.Wrap }) {
                  ForEach(this.movieVersions, (ver: MediaItem) => {
                    Row({ space: 6 }) {
                      Text(ver.qualityTag || '标准')
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.movie?.id === ver.id ? Color.White : $r('app.color.text_primary'))
                      if (ver.fileSize > 0) {
                        Text(Formatters.formatBytes(ver.fileSize))
                          .fontSize(11)
                          .fontColor(this.movie?.id === ver.id ? '#DBEAFE' : $r('app.color.text_muted'))
                      }
                    }
                    .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                    .margin({ right: 8, bottom: 8 })
                    .borderRadius(10)
                    .backgroundColor(this.movie?.id === ver.id ? '#3B82F6' : $r('app.color.bg_elevated'))
                    .border({
                      width: 0.8,
                      color: this.movie?.id === ver.id ? '#3B82F6' : $r('app.color.border_subtle')
                    })
                    .onClick(() => {
                      this.movie = ver;
                      this.isFav = ver.isFavorite === true;
                    })
                  }, (ver: MediaItem) => `ver_${ver.id}_${this.movie?.id === ver.id}`)
                }
                .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 16 })
            }

          }
          .padding({ left: 0, right: 0, bottom: 36 })
          .width('100%')
        }
        .width('100%')
      }.edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      }
      .layoutWeight(1)
      .width('100%')
      .onRefreshing(async () => {
        this.refreshing = true;
        await this.refreshDetail();
        this.refreshing = false;
      })
    }
    .width('100%')
    .height('100%')
    .padding({
      left: Layout.gutter(this.bp()),
      right: Layout.gutter(this.bp()),
      top: 8
    })
    .constraintSize({ maxWidth: Layout.detailMax(this.bp()) + Layout.gutter(this.bp()) * 2 })
    .bindSheet(this.showScrapeSheet, this.scrapeSheetBuilder(), {
      height: this.bp() === 'sm'
        ? Math.round(this.store.windowHeightVp * 0.58)
        : 480,
      dragBar: false,
      title: { title: this.series ? '匹配整部剧集' : '匹配影片信息' },
      preferType: this.bp() === 'sm' ? SheetType.BOTTOM : SheetType.CENTER,
      width: this.bp() === 'sm' ? undefined : this.scrapeSheetWidth(),
      backgroundColor: $r('app.color.bg_elevated'),
      onDisappear: () => { this.showScrapeSheet = false; }
    })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor($r('app.color.bg_primary'))
  }

  /** 窗口变窄/变矮时不让弹窗超出可视区域（md 窗口可能只比 640 略宽） */
  private scrapeSheetWidth(): number {
    return Math.min(640, Math.max(420, this.store.windowWidthVp - 80));
  }

  @Builder
  scrapeSheetBuilder() {
    Column({ space: 12 }) {
      Text(this.store.settings.tmdbApiKey ? '搜索词将发给 TMDB，未命中时查询 Apple iTunes、维基百科或 TVmaze' :
        (this.series ? '向 TVmaze 搜索，选中后应用到整部剧集' : '向 Apple iTunes 搜索，无结果时查询维基百科'))
        .fontSize(12).fontColor($r('app.color.text_secondary')).width('100%')
      Row({ space: 8 }) {
        TextInput({ text: this.scrapeQuery, controller: this.scrapeInput, placeholder: '输入中文或英文片名' })
          .enterKeyType(EnterKeyType.Search)
          .onSubmit(() => this.runScrapeSearch())
          .layoutWeight(1)
          .height(40)
          .fontSize(13)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.bg_primary'))
          .borderRadius(10)
          .onChange((v: string) => {
            this.scrapeQuery = v;
            this.scrapeResults = [];
            this.scrapeTip = '';
          })

        Button(this.scrapeBusy ? '搜索中...' : '搜索')
          .height(40)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.accent_blue'))
          .borderRadius(10)
          .enabled(!this.scrapeBusy)
          .onClick(() => this.runScrapeSearch())
      }
      .width('100%')

      if (this.scrapeTip) {
        Text(this.scrapeTip)
          .fontSize(12)
          .fontColor($r('app.color.accent_cyan'))
          .width('100%')
      }

      if (this.scrapeResults.length > 0) {
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.scrapeResults, (cand: TmdbCandidate) => {
              Row({ space: 12 }) {
                if (cand.posterUrl) {
                  Image(cand.posterUrl)
                    .width(44)
                    .height(62)
                    .borderRadius(6)
                    .objectFit(ImageFit.Cover)
                    .backgroundColor($r('app.color.fill_subtle'))
                } else {
                  Column() {
                    SymbolGlyph($r('sys.symbol.circle'))
                      .fontSize(18)
                      .fontColor([$r('app.color.text_muted')])
                  }
                  .width(44)
                  .height(62)
                  .borderRadius(6)
                  .backgroundColor($r('app.color.fill_subtle'))
                  .justifyContent(FlexAlign.Center)
                }

                Column({ space: 3 }) {
                  Text(cand.title || cand.originalTitle || '未命名')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Row({ space: 6 }) {
                    if (cand.originalTitle && cand.originalTitle !== cand.title) {
                      Text(cand.originalTitle)
                        .fontSize(11)
                        .fontColor($r('app.color.text_body_muted'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    if (cand.year > 0) {
                      Text(`${cand.year}`)
                        .fontSize(11)
                        .fontColor($r('app.color.text_body_muted'))
                    }
                    if (cand.posterUrl.startsWith('https://upload.wikimedia.org/')) {
                      Text('维基百科').fontSize(11).fontColor($r('app.color.text_body_muted'))
                    }
                    if (cand.rating > 0) {
                      Row({ space: 3 }) {
                        SymbolGlyph($r('sys.symbol.star_fill'))
                          .fontSize(12)
                          .fontColor([$r('app.color.accent_gold')])
                        Text(cand.rating.toFixed(1))
                          .fontSize(11)
                          .fontColor($r('app.color.accent_gold'))
                      }
                    }
                  }
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Image($r('app.media.ic_chevron_right'))
                  .width(16)
                  .height(16)
                  .fillColor($r('app.color.text_muted'))
              }
              .width('100%')
              .padding(8)
              .borderRadius(12)
              .backgroundColor($r('app.color.bg_primary'))
              .border({ width: 0.8, color: $r('app.color.border_subtle') })
              .onClick(() => this.applyScrapeCandidate(cand))
            }, (cand: TmdbCandidate, index: number) => cand.kind + '_' + cand.tmdbId + '_' + index)
          }
          .width('100%')
        }.edgeEffect(EdgeEffect.Spring)
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.TopStart)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }

  private async runScrapeSearch(): Promise<void> {
    const primary = this.getPrimaryItem();
    if (!primary || !this.scrapeQuery.trim() || this.scrapeBusy) return;
    this.scrapeInput.stopEditing();
    const query = this.scrapeQuery.trim();
    this.scrapeBusy = true;
    this.scrapeTip = '';
    try {
      const results = await this.store.searchScrapeCandidates(primary, query);
      if (query !== this.scrapeQuery.trim() || !this.showScrapeSheet) return;
      this.scrapeResults = results;
      if (this.scrapeResults.length === 0) {
        this.scrapeTip = '未找到匹配结果，可尝试英文片名或调整关键词';
      }
    } catch (e) {
      this.scrapeResults = [];
      this.scrapeTip = e instanceof Error ? e.message : '刮削搜索失败';
    } finally {
      this.scrapeBusy = false;
    }
  }

  private async applyScrapeCandidate(cand: TmdbCandidate): Promise<void> {
    const primary = this.getPrimaryItem();
    if (!primary || this.scrapeBusy) return;
    this.scrapeBusy = true;
    this.scrapeTip = '正在应用刮削结果...';
    try {
      const updated = await this.store.scrapeItemWithCandidate(primary, cand);
      if (this.movie) {
        this.movie = updated;
      } else if (this.series) {
        this.series = this.store.getSeriesGroups().find(g => g.seriesKey === updated.seriesKey) || this.series;
      }
      this.posterFailed = false;
      this.backdropFailed = false;
      this.detailCredits = null;
      this.loadDetailCredits(cand.kind, cand.tmdbId, cand.title, cand.year);
      this.scrapeTip = '✓ 已应用刮削结果';
      this.showScrapeSheet = false;
    } catch (e) {
      this.scrapeTip = e instanceof Error ? e.message : '应用刮削结果失败';
    } finally {
      this.scrapeBusy = false;
    }
  }


  private async requestVaultHide(target: MediaItem): Promise<void> {
    if (!this.store.hasVaultPattern()) {
      this.getUIContext().showAlertDialog({
        title: '先设置保险箱图案',
        message: '设置解锁图案后即可隐藏内容。',
        primaryButton: { value: '取消', action: () => {} },
        secondaryButton: {
          value: '去设置',
          action: () => { this.getUIContext().getRouter().pushUrl({ url: 'pages/PrivacyVaultPage' }); }
        }
      });
      return;
    }
    const isSeries = target.mediaType === 'episode';
    this.getUIContext().showAlertDialog({
      title: isSeries ? `隐藏剧集「${target.seriesTitle || target.title}」？` : `隐藏「${target.title}」？`,
      message: isSeries
        ? '隐藏后将从影库、搜索与历史移出，原文件不变。'
        : '隐藏后将从影库、搜索与历史移出，原文件不变。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '隐藏到保险库',
        fontColor: $r('app.color.accent_gold'),
        action: () => {
          this.store.hideToVault(target).then(() => {
            this.getUIContext().getRouter().back();
          });
        }
      }
    });
  }

  private isLocalItem(): boolean {
    const it = this.getPrimaryItem();
    if (!it) return false;
    return it.sourceType === 'local' || it.streamUrl.startsWith('file://docs') ||
      it.remotePath.startsWith('file://docs') || it.streamUrl.startsWith('/');
  }

  /** 本机文件只给用户看认得的那一段，不展示编码后的 file://docs URI。 */
  private localPathLabel(): string {
    const it = this.getPrimaryItem();
    if (!it) return '';
    let path = it.remotePath || it.streamUrl;
    try {
      path = decodeURIComponent(path);
    } catch (_e) {
      // 保留原串
    }
    path = path.replace(/^file:\/\/docs\/storage\/Users\/currentUser\//, '');
    path = path.replace(/^file:\/\/docs\//, '');
    path = path.replace(/^file:\/\//, '');
    return path;
  }

  @Builder
  techRow(label: string, val: string) {
    Row({ space: 12 }) {
      Text(label)
        .fontSize(12)
        .fontColor($r('app.color.text_body_muted'))
        .width(66)
      Text(val)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .layoutWeight(1)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }
}
