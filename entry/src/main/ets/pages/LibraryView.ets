import { AddMediaButton } from '../components/AddMediaButton';
import { AppConstants, BreakpointType } from '../common/Constants';
import { Formatters } from '../common/Formatters';
import { Layout } from '../common/Layout';
import { MediaArtwork } from '../common/MediaArtwork';
import { MediaItem, MusicAlbum, SeriesGroup, WatchHistoryRecord } from '../common/Types';
import { MusicLibrary } from '../components/MusicLibrary';
import { CinemaSpotlight } from '../components/CinemaSpotlight';
import { PosterCard } from '../components/PosterCard';
import { AppStore } from '../services/AppStore';
import { CatalogLaunchPreset, DecadeCount, LibraryCatalog } from '../services/LibraryCatalog';

@ComponentV2
export struct LibraryView {
  @Param breakpoint: BreakpointType = 'sm';
  @Param contentWidth: number = 360;
  @Param onOpenMovie: (item: MediaItem) => void = () => {};
  @Param onOpenSeries: (series: SeriesGroup) => void = () => {};
  @Param onPlayDirect: (item: MediaItem, startPosMs: number) => void = () => {};
  @Param onGoSources: () => void = () => {};
  @Param onAddSource: (cloud?: boolean) => void = () => {};
  @Param onOpenOnlineMedia: () => void = () => {};
  @Param onOpenWifiTransfer: () => void = () => {};
  @Param onOpenSearch: () => void = () => {};
  @Param onOpenVault: () => void = () => {};
  @Param onPlayAlbum: (album: MusicAlbum) => void = () => {};
  @Param onPlayMovieList: (items: MediaItem[]) => void = () => {};
  @Param onOpenMusicPlayer: () => void = () => {};
  /** 打开分类独立页：movie / tv / music / local / favorite */
  @Param onOpenLibrary: (target: string, preset?: CatalogLaunchPreset) => void = () => {};

  @Local store: AppStore = AppStore.getInstance();
  @Local refreshing: boolean = false;
  private scroller: Scroller = new Scroller();
  /** 首页横向海报轨展示数量，完整列表在分类页 */
  private railLimit: number = 12;

  private cachedHistoryMapRef: WatchHistoryRecord[] | null = null;
  private cachedHistoryMap: Map<string, WatchHistoryRecord> = new Map<string, WatchHistoryRecord>();
  private cachedMoviesRef: MediaItem[] | null = null;
  private cachedMoviesList: MediaItem[] = [];
  private cachedRecentMovies: MediaItem[] = [];
  private cachedUnwatchedMovies: MediaItem[] = [];
  private cachedUhdMovies: MediaItem[] = [];
  private cachedTopRatedMovies: MediaItem[] = [];
  private cachedDecades: DecadeCount[] = [];
  private cachedWatchedMoviesRef: WatchHistoryRecord[] | null = null;
  private cachedWatchedMovies: MediaItem[] = [];

  private historyMap(): Map<string, WatchHistoryRecord> {
    if (this.cachedHistoryMapRef === this.store.watchHistory) {
      return this.cachedHistoryMap;
    }
    this.cachedHistoryMap = LibraryCatalog.buildHistoryMap(this.store.watchHistory);
    this.cachedHistoryMapRef = this.store.watchHistory;
    return this.cachedHistoryMap;
  }

  private ensureMovieRails(): void {
    const visible = this.store.getVisibleMediaItems();
    const hist = this.store.watchHistory;
    if (this.cachedMoviesRef !== visible) {
      const movies = visible.filter(it => it.mediaType === 'movie');
      this.cachedMoviesList = movies;
      this.cachedRecentMovies = LibraryCatalog.sortItems(movies, 'recent').slice(0, this.railLimit);
      this.cachedUhdMovies = LibraryCatalog.uhdMovies(movies, this.railLimit);
      this.cachedTopRatedMovies = LibraryCatalog.topRatedMovies(movies, this.railLimit);
      this.cachedDecades = LibraryCatalog.decadeStats(movies);
      this.cachedMoviesRef = visible;
      this.cachedWatchedMoviesRef = null;
    }
    if (this.cachedWatchedMoviesRef !== hist) {
      const hMap = this.historyMap();
      this.cachedUnwatchedMovies = LibraryCatalog.unwatchedPopularMovies(this.cachedMoviesList, hMap, this.railLimit);
      this.cachedWatchedMovies = LibraryCatalog.recentlyWatchedMovies(this.cachedMoviesList, hist, this.railLimit);
      this.cachedWatchedMoviesRef = hist;
    }
  }

  private isItemWatched(itemId: string): boolean {
    const h = this.historyMap().get(itemId);
    return !!h && h.finished;
  }

  private railCardWidth(): number {
    const columns = Layout.cardColumns(this.contentWidth, this.breakpoint === 'sm' ? 92 : 135, 12, 7);
    return Math.floor((this.contentWidth - (columns - 1) * 12) / columns);
  }

  private homeSeries(): SeriesGroup[] {
    return LibraryCatalog.sortSeries(this.getFilteredSeries(), 'recent').slice(0, this.railLimit);
  }

  private getLocalMovies(): MediaItem[] {
    return this.store.getVisibleMediaItems().filter(it => it.mediaType === 'movie' && it.sourceType === 'local');
  }

  /** 本机横排只在混合影库出现；整个影库都是本机时电影网格已经完整，避免重复。 */
  private hasNonLocalVideo(): boolean {
    return this.store.getVisibleMediaItems().some(it => it.mediaType !== 'track' && it.sourceType !== 'local');
  }

  private movieSubtitle(item: MediaItem): string {
    const base = item.year > 0 ? `${item.year}` : (item.qualityTag || '视频');
    return item.sourceType === 'local' ? `本机 · ${base}` : base;
  }

  private seriesSubtitle(grp: SeriesGroup): string {
    const base = grp.year > 0 ? `${grp.year}` : `${grp.episodes.length} 集`;
    return grp.seriesKey.startsWith(`${AppConstants.LOCAL_SOURCE_ID}_`)
      ? `本机 · ${grp.episodes.length} 集`
      : base;
  }

  private headerSummary(): string {
    if (this.store.isScanning) return this.store.scanStatusText;
    return `${this.getFilteredMovies().length} 部电影 · ${this.getFilteredSeries().length} 部剧集` +
      (this.musicTrackCount() > 0 ? ` · ${this.musicTrackCount()} 首音乐` : '');
  }

  private getFilteredMovies(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedMoviesList;
  }

  private getFilteredSeries(): SeriesGroup[] {
    return this.store.getSeriesGroups();
  }

  private musicAlbumCount(): number {
    return this.store.getMusicAlbums().length;
  }

  private musicTrackCount(): number {
    return this.store.getMusicTracks().length;
  }

  private cachedContinueHistRef: WatchHistoryRecord[] | null = null;
  private cachedContinueList: WatchHistoryRecord[] = [];
  private cachedHeroMediaRef: MediaItem[] | null = null;
  private cachedHeroContinueRef: WatchHistoryRecord[] | null = null;
  private cachedHeroResult: MediaItem | null = null;

  private getContinueWatching(): WatchHistoryRecord[] {
    const visibleHist = this.store.getVisibleWatchHistory();
    if (this.cachedContinueHistRef === visibleHist) {
      return this.cachedContinueList;
    }
    const list = visibleHist.filter(h => LibraryCatalog.resumePosition(h) > 0).slice(0, 11);
    this.cachedContinueHistRef = visibleHist;
    this.cachedContinueList = list;
    return list;
  }

  private getHeroItem(): MediaItem | null {
    const visibleAll = this.store.getVisibleMediaItems();
    const recent = this.getContinueWatching();
    if (this.cachedHeroMediaRef === visibleAll && this.cachedHeroContinueRef === recent) {
      return this.cachedHeroResult;
    }
    // 音乐条目不做影院焦点图，聚焦图只属于电影 / 剧集
    const visible = visibleAll.filter(it => it.mediaType !== 'track');
    let hero: MediaItem | null = null;
    if (visible.length > 0) {
      if (recent.length > 0) {
        const found = visible.find(m => m.id === recent[0].itemId);
        if (found) hero = found;
      }
      if (!hero) {
        // 默认不拿本机私人视频当「影库精选」；最近看过的本机视频仍可上焦点图
        const nonLocal = visible.filter(it => it.sourceType !== 'local');
        hero = nonLocal.length > 0 ? nonLocal[0] : visible[0];
      }
    }
    this.cachedHeroMediaRef = visibleAll;
    this.cachedHeroContinueRef = recent;
    this.cachedHeroResult = hero;
    return hero;
  }

  private getProgressRatio(itemId: string): number {
    const h = this.store.getHistoryForItem(itemId);
    if (!h || h.durationMs <= 0) return 0;
    return Math.min(1, h.positionMs / h.durationMs);
  }

  private resumeMs(itemId: string): number {
    const h = this.store.getHistoryForItem(itemId);
    return LibraryCatalog.resumePosition(h);
  }

  private progressKey(itemId: string): number {
    return Math.round(this.getProgressRatio(itemId) * 100);
  }

  private otherInProgress(): WatchHistoryRecord[] {
    const featuredId = this.getHeroItem()?.id;
    return this.getContinueWatching().filter(h => h.itemId !== featuredId).slice(0, 10);
  }

  private hasNetworkSource(): boolean {
    return this.store.sources.some(src => src.type !== 'local');
  }

  private emptyLibrary(): boolean {
    return this.store.getVisibleMediaItems().length === 0;
  }

  @Builder
  libraryHeader(overImage: boolean) {
    Row({ space: 6 }) {
      if (this.breakpoint === 'sm') {
        Image($r('app.media.ic_brand_prism')).width(32).height(32)
      }
      Column({ space: 2 }) {
        Text(this.breakpoint === 'sm' ? '棱镜播放器' : '影库')
          .fontSize(this.breakpoint === 'sm' ? 19 : 24)
          .fontWeight(FontWeight.Bold)
          .fontColor(overImage ? Color.White : $r('app.color.text_primary'))
          .maxLines(1)
        if (this.store.isScanning || (!overImage && !this.emptyLibrary())) {
          Text(this.headerSummary()).fontSize(12).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(overImage ? Color.White : $r('app.color.text_body_muted'))
        }
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)

      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(19)
          .fontColor([overImage ? Color.White : $r('app.color.text_primary')])
      }
      .width(42).height(42).accessibilityText('搜索影库')
      .backgroundColor(overImage ? '#580C1423' : $r('app.color.bg_elevated'))
      .onClick(() => this.onOpenSearch())

      AddMediaButton({
        compact: true,
        overImage: overImage,
        onConnect: (cloud: boolean) => this.onAddSource(cloud),
        onLink: () => this.onOpenOnlineMedia(),
        onManage: () => this.onGoSources(),
        onVault: () => this.onOpenVault(),
        onTransfer: () => this.onOpenWifiTransfer()
      })
    }
    .padding({ left: Layout.gutter(this.breakpoint), right: Layout.gutter(this.breakpoint),
      top: 12, bottom: 12 })
    .width('100%')
  }

  build() {
    Column() {
      if (this.breakpoint !== 'sm' || !this.getHeroItem()) {
        this.libraryHeader(false)
      }
      Refresh({ refreshing: this.refreshing!! }) {
        Scroll(this.scroller) {
          Column() {
            if (this.getHeroItem()) {
              Stack({ alignContent: Alignment.TopStart }) {
                CinemaSpotlight({
                  item: this.getHeroItem()!,
                  resumeMs: this.resumeMs(this.getHeroItem()!.id),
                  duration: this.historyMap().get(this.getHeroItem()!.id)?.durationMs || this.getHeroItem()!.durationMs,
                  breakpoint: this.breakpoint,
                  onPlay: (item: MediaItem, position: number) => this.onPlayDirect(item, position),
                  onDetails: (item: MediaItem) => this.onOpenMovie(item)
                })
                if (this.breakpoint === 'sm') {
                  this.libraryHeader(true)
                }
              }
              .width('100%')
              .padding({ left: this.breakpoint === 'sm' ? 0 : Layout.gutter(this.breakpoint),
                right: this.breakpoint === 'sm' ? 0 : Layout.gutter(this.breakpoint) })
            }
            Column({ space: 18 }) {
              if (!this.emptyLibrary()) {
                Scroll() {
                  Row({ space: 4 }) {
                    this.navChip('全部', 'all', true)
                    this.navChip('电影', 'movie', false)
                    this.navChip('剧集', 'tv', false)
                    this.navChip('音乐', 'music', false)
                    this.navChip('本地', 'local', false)
                    this.navChip('收藏', 'favorite', false)
                  }
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .width('100%')
                .align(Alignment.Start)
                .clip(true)
              }
              // Continue Watching Rail
              if (this.otherInProgress().length > 0) {
                Column({ space: 10 }) {
                  Text('继续观看')
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))

                  Scroll() {
                    Row({ space: 12 }) {
                      ForEach(this.otherInProgress(), (rec: WatchHistoryRecord) => {
                        Column({ space: 6 }) {
                          Stack({ alignContent: Alignment.Bottom }) {
                            Stack() {
                              Column() {
                                SymbolGlyph($r('sys.symbol.play_circle_fill'))
                                  .fontSize(32)
                                  .fontColor([MediaArtwork.paletteFor(rec.title).accent])
                              }
                              .width(216)
                              .height(122)
                              .justifyContent(FlexAlign.Center)
                              .linearGradient({
                                angle: 145,
                                colors: [
                                  [MediaArtwork.paletteFor(rec.title).top, 0],
                                  [MediaArtwork.paletteFor(rec.title).bottom, 1]
                                ]
                              })
                              .borderRadius(12)
                              if (rec.posterUrl) {
                                Image(MediaArtwork.resolve(rec.posterUrl))
                                  .width(216)
                                  .height(122)
                                  .objectFit(ImageFit.Cover)
                                  .borderRadius(12)
                              }
                            }.width(216).height(122).borderRadius(12).clip(true)

                            Column()
                              .width(216)
                              .height(122)
                              .linearGradient({
                                angle: 180,
                                colors: [['#00000000', 0.4], ['#CC0A0B0F', 1]]
                              })
                              .borderRadius(12)

                            Column({ space: 5 }) {
                              Text(`续播 ${Formatters.formatDuration(rec.positionMs)}`)
                                .fontSize(10)
                                .fontWeight(FontWeight.Medium)
                                .fontColor(Color.White)
                                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                                .borderRadius(5)
                                .backgroundColor('#B3000000')
                                .alignSelf(ItemAlign.Start)

                              if (rec.durationMs > 0) {
                                Row() {
                                  Row()
                                    .width(`${Math.min(100, rec.positionMs / rec.durationMs * 100)}%`)
                                    .height(3)
                                    .backgroundColor($r('app.color.accent_blue'))
                                }
                                .width('100%')
                                .height(3)
                                .backgroundColor('#66FFFFFF')
                                .borderRadius(2)
                              }
                            }
                            .width(216)
                            .padding(8)
                          }
                          .width(216)
                          .height(122)
                          .borderRadius(12)
                          .clip(true)

                          Text(rec.title)
                            .fontSize(13)
                            .fontWeight(FontWeight.Medium)
                            .fontColor($r('app.color.text_primary'))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width(216)
                        }
                        .onClick(() => {
                          const matched = this.store.getVisibleMediaItems().find(m => m.id === rec.itemId);
                          if (matched) {
                            this.onPlayDirect(matched, rec.positionMs);
                          }
                        })
                      }, (rec: WatchHistoryRecord) => `${rec.itemId}_${rec.posterUrl}_${rec.title}_${rec.positionMs}_${rec.durationMs}_${rec.updatedAt}`)
                    }
                  }.edgeEffect(EdgeEffect.Spring)
                  .scrollable(ScrollDirection.Horizontal)
                  .align(Alignment.TopStart)
                  .scrollBar(BarState.Off)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              // 最近入库的电影（横向海报轨）
              if (this.getFilteredMovies().length > 0) {
                Column({ space: 10 }) {
                  Row({ space: 8 }) {
                    Column({ space: 2 }) {
                      Text('最近入库的电影')
                        .fontSize(17)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.text_primary'))
                      Text(`${this.getFilteredMovies().length} 部电影`)
                        .fontSize(11)
                        .fontColor($r('app.color.text_body_muted'))
                    }
                    .alignItems(HorizontalAlign.Start)
                    Blank()
                    this.moreLink(() => this.onOpenLibrary('movie', { initialTab: 'library', sort: 'recent' }))
                  }
                  .width('100%')

                  Scroll() {
                    Row({ space: 12 }) {
                      ForEach(this.recentMoviesRail(), (item: MediaItem) => {
                        Column() {
                          PosterCard({
                            title: item.title,
                            subtitle: this.movieSubtitle(item),
                            posterUrl: item.posterUrl,
                            qualityTag: item.qualityTag,
                            rating: item.rating,
                            progressRatio: this.getProgressRatio(item.id),
                            watched: this.isItemWatched(item.id),
                            onSelect: () => this.onOpenMovie(item),
                            onPlay: () => this.onPlayDirect(item, this.resumeMs(item.id))
                          })
                        }
                        .width(this.railCardWidth())
                      }, (item: MediaItem) => `rec_${item.id}_${item.posterUrl}_${item.title}_${this.progressKey(item.id)}_${this.isItemWatched(item.id) ? 1 : 0}`)
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .edgeEffect(EdgeEffect.Spring)
                  .align(Alignment.TopStart)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)

              }

              // 本机视频 Rail：只在混合影库出现；全是本机时电影网格已经完整
              if (this.getLocalMovies().length > 0 && this.hasNonLocalVideo()) {
                Column({ space: 10 }) {
                  Row({ space: 8 }) {
                    Text('本机视频')
                      .fontSize(16)
                      .fontWeight(FontWeight.Bold)
                      .fontColor($r('app.color.text_primary'))
                    Text(`${this.getLocalMovies().length} 部`)
                      .fontSize(11)
                      .fontColor($r('app.color.text_body_muted'))
                    Blank()
                    Text('查看全部')
                      .fontSize(12)
                      .fontColor($r('app.color.accent_blue'))
                      .height(32)
                      .padding({ left: 10, right: 10 })
                      .borderRadius(16)
                      .onClick(() => this.onOpenLibrary('local'))
                  }
                  .width('100%')

                  Scroll() {
                    Row({ space: 12 }) {
                      ForEach(this.getLocalMovies().slice(0, 10), (item: MediaItem) => {
                        Column() {
                          PosterCard({
                            title: item.title,
                            subtitle: item.year > 0 ? `${item.year}` : (item.qualityTag || '视频'),
                            posterUrl: item.posterUrl,
                            qualityTag: item.qualityTag,
                            rating: item.rating,
                            progressRatio: this.getProgressRatio(item.id),
                            onSelect: () => this.onOpenMovie(item),
                            onPlay: () => this.onPlayDirect(item, this.resumeMs(item.id))
                          })
                        }
                        .width(this.breakpoint === 'sm' ? 132 : 148)
                      }, (item: MediaItem) => `${item.id}_${this.progressKey(item.id)}_${item.posterUrl}_${item.title}`)
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .edgeEffect(EdgeEffect.Spring)
                  .align(Alignment.TopStart)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              // 最近入库的剧集（横向海报轨）
              if (this.getFilteredSeries().length > 0) {
                Column({ space: 10 }) {
                  Row({ space: 8 }) {
                    Column({ space: 2 }) {
                      Text('最近入库的剧集')
                        .fontSize(17)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.text_primary'))
                      Text(`${this.getFilteredSeries().length} 部剧集`)
                        .fontSize(11)
                        .fontColor($r('app.color.text_body_muted'))
                    }
                    .alignItems(HorizontalAlign.Start)
                    Blank()
                    this.moreLink(() => this.onOpenLibrary('tv', { initialTab: 'recommended' }))
                  }
                  .width('100%')

                  Scroll() {
                    Row({ space: 12 }) {
                      ForEach(this.homeSeries(), (grp: SeriesGroup) => {
                        Column() {
                          PosterCard({
                            title: grp.title,
                            subtitle: this.seriesSubtitle(grp),
                            posterUrl: grp.posterUrl,
                            rating: grp.rating,
                            episodeCountLabel: `${grp.episodes.length} 集`,
                            onSelect: () => this.onOpenSeries(grp),
                            onPlay: () => {
                              const first = grp.episodes.length > 0 ? grp.episodes[0] : null;
                              if (first) this.onPlayDirect(first, this.resumeMs(first.id));
                            }
                          })
                        }
                        .width(this.railCardWidth())
                      }, (grp: SeriesGroup) => `${grp.seriesKey}_${grp.episodes.length}_${grp.posterUrl}_${grp.title}`)
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .edgeEffect(EdgeEffect.Spring)
                  .align(Alignment.TopStart)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              if (this.getFilteredMovies().length > 0) {
                // 按画质 / 状态 / 年代快速浏览（Plex 风格紧凑分类胶囊条）
                Column({ space: 8 }) {
                  Text('按分类浏览')
                    .fontSize(14)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))
                  Scroll() {
                    Row({ space: 8 }) {
                      this.browsePill('未观看', () => this.onOpenLibrary('movie', { initialTab: 'library', watchFilter: 'unwatched' }))
                      if (this.uhdMoviesRail().length > 0) {
                        this.browsePill(`4K 超清 · ${this.uhdMoviesRail().length}`, () => this.onOpenLibrary('movie', { initialTab: 'library', resolution: '4k' }))
                      }
                      if (this.topRatedMoviesRail().length > 0) {
                        this.browsePill('高分口碑', () => this.onOpenLibrary('movie', { initialTab: 'library', sort: 'rating' }))
                      }
                      ForEach(this.decadeStatsList(), (dc: DecadeCount) => {
                        this.browsePill(`${dc.label} · ${dc.count}`, () => this.onOpenLibrary('movie', { initialTab: 'library', decade: dc.decade }))
                      }, (dc: DecadeCount) => dc.decade)
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .align(Alignment.Start)
                  .width('100%')
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              // 未观看的热门电影（Plex 风格策展轨）
              if (this.getFilteredMovies().length > this.railLimit && this.unwatchedMoviesRail().length >= 3) {
                this.movieRailSection(
                  '未观看的热门电影',
                  '按评分与新旧推荐',
                  this.unwatchedMoviesRail(),
                  'unw',
                  () => this.onOpenLibrary('movie', { initialTab: 'library', watchFilter: 'unwatched', sort: 'rating' })
                )
              }

              // 4K 超清影院
              if (this.uhdMoviesRail().length >= 2) {
                this.movieRailSection(
                  '4K 超清影院',
                  '原盘与 HDR / 4K 精选',
                  this.uhdMoviesRail(),
                  'uhd',
                  () => this.onOpenLibrary('movie', { initialTab: 'library', resolution: '4k' })
                )
              }

              // 高分口碑佳作
              if (this.topRatedMoviesRail().length >= 3) {
                this.movieRailSection(
                  '高分口碑佳作',
                  '评分 7.0 以上精选',
                  this.topRatedMoviesRail(),
                  'top',
                  () => this.onOpenLibrary('movie', { initialTab: 'library', sort: 'rating' })
                )
              }

              // 最近观看的电影
              if (this.watchedMoviesRail().length > 0) {
                this.movieRailSection(
                  '最近观看的电影',
                  '回看已看影片',
                  this.watchedMoviesRail(),
                  'wat',
                  () => this.onOpenLibrary('movie', { initialTab: 'library', watchFilter: 'watched' })
                )
              }

              // 全部里的音乐：只摆前几张专辑，完整列表在「音乐」分类
              if (this.musicAlbumCount() > 0) {
                Column({ space: 10 }) {
                  Row() {
                    Text('音乐')
                      .fontSize(17)
                      .fontWeight(FontWeight.Bold)
                      .fontColor($r('app.color.text_primary'))
                    Blank()
                    Row({ space: 8 }) {
                      Text(`${this.musicAlbumCount()} 张 · ${this.musicTrackCount()} 首`)
                        .fontSize(11)
                        .fontColor($r('app.color.text_body_muted'))
                      this.moreLink(() => this.onOpenLibrary('music'))
                    }
                  }
                  .width('100%')

                  MusicLibrary({
                    breakpoint: this.breakpoint,
                    compact: true,
                    onPlayAlbum: (album: MusicAlbum) => this.onPlayAlbum(album),
                    onOpenPlayer: () => this.onOpenMusicPlayer(),
                    onImportFolder: () => { this.store.pickLocalMedia(); }
                  })
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              if (this.emptyLibrary() && this.store.initialized && this.store.isScanning) {
                LoadingProgress().width(32).height(32).color($r('app.color.accent_blue'))
              } else if (this.emptyLibrary() && this.store.initialized) {
                Column({ space: 18 }) {
                  Column({ space: 6 }) {
                    Text(this.hasNetworkSource() ? '将影片加入影库' : '视频放在哪里？')
                      .fontSize(27).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
                    Text(this.store.scanIssue !== 'none' ? this.store.scanStatusText
                      : (this.hasNetworkSource() ? '可以先浏览已连接的片源，或扫描目录整理影片。' : '选择自己的视频，开始第一次播放。'))
                      .fontSize(14).fontColor($r('app.color.text_body_muted'))
                  }
                  .width('100%').constraintSize({ maxWidth: 680 })
                  .alignItems(HorizontalAlign.Start)
                  .padding({ top: 4, bottom: 4 })

                  Grid() {
                    if (this.hasNetworkSource()) {
                      GridItem() {
                        this.emptyActionCard(
                          $r('sys.symbol.externaldrive'),
                          '浏览已连接的片源',
                          '查看文件、扫描入库或检查连接',
                          true,
                          () => this.onGoSources()
                        )
                      }
                    }
                    GridItem() {
                      this.emptyActionCard(
                        $r('sys.symbol.picture_2'),
                        '相册视频',
                        '选择手机拍摄或保存的视频',
                        !this.hasNetworkSource(),
                        () => {
                          this.store.importFromGallery().then((imported: MediaItem[]) => {
                            if (imported.length === 1 && imported[0].mediaType !== 'track') {
                              this.onPlayDirect(imported[0], 0);
                            }
                          });
                        }
                      )
                    }
                    GridItem() {
                      this.emptyActionCard(
                        $r('sys.symbol.folder'),
                        '本机文件夹',
                        '打开下载目录中的视频和音乐',
                        false,
                        () => { this.store.pickLocalMedia(); }
                      )
                    }
                    GridItem() {
                      this.emptyActionCard(
                        $r('sys.symbol.externaldrive'),
                        '连接 NAS / 网盘',
                        '飞牛、群晖、WebDAV、Plex、Emby 等',
                        false,
                        () => { this.onAddSource(); }
                      )
                    }
                    GridItem() {
                      this.emptyActionCard(
                        $r('sys.symbol.qrcode'),
                        '电脑传片',
                        '通过同一 Wi-Fi 传入视频和字幕',
                        false,
                        () => { this.onOpenWifiTransfer(); }
                      )
                    }
                    GridItem() {
                      this.emptyActionCard(
                        $r('sys.symbol.link'),
                        '视频链接',
                        '粘贴视频直链或公开分享链接',
                        false,
                        () => { this.onOpenOnlineMedia(); }
                      )
                    }
                  }
                  .columnsTemplate(this.breakpoint === 'sm' ? '1fr' : '1fr 1fr')
                  .columnsGap(12)
                  .rowsGap(9)
                  .width('100%')
                  .constraintSize({ maxWidth: 680 })

                  Text(`免费使用 ${AppConstants.FREE_MAX_SOURCES} 个网络片源，本机存储不限。`)
                    .fontSize(11)
                    .fontColor($r('app.color.text_body_muted'))
                    .textAlign(TextAlign.Center)
                    .padding({ top: 4 })
                }
                .width('100%')
                .alignItems(HorizontalAlign.Center)
                .padding({ bottom: 12 })
              }
            }
            .padding({
              left: Layout.gutter(this.breakpoint),
              right: Layout.gutter(this.breakpoint),
              top: 16,
              bottom: 32
            })
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxWidth: Layout.contentMax(this.breakpoint) + Layout.gutter(this.breakpoint) * 2 })
        }.edgeEffect(EdgeEffect.Spring)
        .width('100%')
        .height('100%')
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      }
      .layoutWeight(1)
      .width('100%')
      .backgroundColor($r('app.color.bg_primary'))
      .onRefreshing(async () => {
        this.refreshing = true;
        const started = Date.now();
        try {
          await this.store.reloadAllData();
        } finally {
          const elapsed = Date.now() - started;
          if (elapsed < 260) {
            await new Promise<void>(resolve => setTimeout(resolve, 260 - elapsed));
          }
          this.refreshing = false;
        }
      })
    }
  }

  private recentMoviesRail(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedRecentMovies;
  }

  private unwatchedMoviesRail(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedUnwatchedMovies;
  }

  private uhdMoviesRail(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedUhdMovies;
  }

  private topRatedMoviesRail(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedTopRatedMovies;
  }

  private watchedMoviesRail(): MediaItem[] {
    this.ensureMovieRails();
    return this.cachedWatchedMovies;
  }

  private decadeStatsList(): DecadeCount[] {
    this.ensureMovieRails();
    return this.cachedDecades;
  }

  @Builder
  emptyActionCard(icon: Resource, title: string, desc: string, primary: boolean, onTap: () => void) {
    Row({ space: 12 }) {
      Column() {
        SymbolGlyph(icon)
          .fontSize(20)
          .fontColor([primary ? Color.White : $r('app.color.accent_blue')])
      }
      .width(42)
      .height(42)
      .borderRadius(11)
      .backgroundColor(primary ? $r('app.color.accent_blue') : $r('app.color.fill_subtle'))
      .justifyContent(FlexAlign.Center)

      Column({ space: 3 }) {
        Text(title)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(desc)
          .fontSize(12)
          .fontColor($r('app.color.text_body_muted'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Image($r('app.media.ic_chevron_right'))
        .width(16)
        .height(16)
        .fillColor($r('app.color.text_muted'))
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 11, bottom: 11 })
    .borderRadius(14)
    .backgroundColor($r('app.color.bg_elevated'))
    .border({
      width: primary ? 1.2 : 0.8,
      color: primary ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
    })
    .alignItems(VerticalAlign.Center)
    .focusable(true)
    .onClick(onTap)
  }

  @Builder
  browsePill(label: string, onTap: () => void) {
    Text(label)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_primary'))
      .height(34)
      .padding({ left: 14, right: 14 })
      .borderRadius(8)
      .backgroundColor($r('app.color.bg_elevated'))
      .border({ width: 0.7, color: $r('app.color.border_subtle') })
      .focusable(true)
    .onClick(onTap)
  }

  @Builder
  movieRailSection(title: string, subtitle: string, items: MediaItem[], keyPrefix: string, onMore: () => void) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text(title)
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text(subtitle)
            .fontSize(11)
            .fontColor($r('app.color.text_body_muted'))
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        this.moreLink(onMore)
      }
      .width('100%')

      Scroll() {
        Row({ space: 12 }) {
          ForEach(items, (item: MediaItem) => {
            Column() {
              PosterCard({
                title: item.title,
                subtitle: this.movieSubtitle(item),
                posterUrl: item.posterUrl,
                qualityTag: item.qualityTag,
                rating: item.rating,
                progressRatio: this.getProgressRatio(item.id),
                watched: this.isItemWatched(item.id),
                onSelect: () => this.onOpenMovie(item),
                onPlay: () => this.onPlayDirect(item, this.resumeMs(item.id))
              })
            }
            .width(this.railCardWidth())
          }, (item: MediaItem) => `${keyPrefix}_${item.id}_${this.progressKey(item.id)}_${this.isItemWatched(item.id) ? 1 : 0}`)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.TopStart)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  moreLink(action: () => void) {
    Text('更多')
      .fontSize(12)
      .fontColor($r('app.color.accent_blue'))
      .height(32)
      .padding({ left: 12, right: 12 })
      .borderRadius(16)
      .backgroundColor($r('app.color.fill_subtle'))
      .onClick(action)
  }

  @Builder
  navChip(label: string, target: string, active: boolean) {
    Text(label)
      .fontSize(14)
      .fontWeight(active ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(active ? Color.White : $r('app.color.text_secondary'))
      .height(36)
      .padding({ left: 9, right: 9 })
      .borderRadius(12)
      .backgroundColor(active ? '#2563EB' : Color.Transparent)
      .focusable(true)
      .onClick(() => {
        if (target === 'all') {
          this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
          return;
        }
        this.onOpenLibrary(target);
      })
  }
}
