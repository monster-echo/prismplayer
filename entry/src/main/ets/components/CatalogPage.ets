import { AppConstants } from '../common/Constants';
import { appMenuOptions } from '../common/MenuSurface';
import { Layout } from '../common/Layout';
import { MediaDetailParams, MediaItem, PlayerLaunchParams, SeriesGroup } from '../common/Types';
import { NavHeaderBar } from '../components/NavHeaderBar';
import { PageShell } from '../components/PageShell';
import { PosterCard } from '../components/PosterCard';
import { AppStore } from '../services/AppStore';
import {
  CatalogDecade,
  CatalogLaunchPreset,
  CatalogResolution,
  CatalogSort,
  CatalogWatchFilter,
  FavoriteType,
  LibraryCatalog
} from '../services/LibraryCatalog';
import { WatchHistoryRecord } from '../common/Types';

export type CatalogKind = 'movie' | 'tv' | 'favorite';

interface SourceChoice {
  id: string;
  name: string;
}

/**
 * 电影 / 剧集 / 收藏的分类目录页。
 *
 * 三个入口共用网格和交互，但筛选维度按类型分开：
 * 电影有画质/年代，剧集有集数，收藏有类型；片源筛选三者都有。
 */
@ComponentV2
export struct CatalogPage {
  @Param kind: CatalogKind = 'movie';
  @Param preset: CatalogLaunchPreset | undefined = undefined;
  @Local store: AppStore = AppStore.getInstance();
  @Local activeTab: 'recommended' | 'library' = 'recommended';
  @Local sort: CatalogSort = 'recent';
  @Local sourceId: string = '';
  @Local resolution: CatalogResolution = 'all';
  @Local decade: CatalogDecade = 'all';
  @Local watchFilter: CatalogWatchFilter = 'all';
  @Local favoriteType: FavoriteType = 'all';
  @Local compactGrid: boolean = true;
  @Local refreshing: boolean = false;
  @Local showFilterSheet: boolean = false;
  private scroller: Scroller = new Scroller();

  aboutToAppear(): void {
    if (this.kind === 'favorite') {
      this.activeTab = 'library';
    } else if (this.preset) {
      if (this.preset.initialTab) this.activeTab = this.preset.initialTab;
      if (this.preset.sort) this.sort = this.preset.sort;
      if (this.preset.resolution) this.resolution = this.preset.resolution;
      if (this.preset.decade) this.decade = this.preset.decade;
      if (this.preset.watchFilter) this.watchFilter = this.preset.watchFilter;
    } else {
      this.activeTab = 'recommended';
    }
  }

  private historyMap(): Map<string, WatchHistoryRecord> {
    return LibraryCatalog.buildHistoryMap(this.store.watchHistory);
  }

  private isWatched(itemId: string): boolean {
    const h = this.store.getHistoryForItem(itemId);
    return !!h && h.finished;
  }

  private railCardWidth(): number {
    const bp = this.store.currentBreakpoint;
    if (bp === 'sm') return 118;
    if (bp === 'md') return 138;
    return 152;
  }

  private allMovies(): MediaItem[] {
    return this.store.getVisibleMediaItems().filter(it => it.mediaType === 'movie');
  }

  private allSeries(): SeriesGroup[] {
    return this.store.getSeriesGroups();
  }

  private allFavorites(): MediaItem[] {
    return this.store.getFavoriteMediaItems().filter(it => it.mediaType !== 'track');
  }

  private movies(): MediaItem[] {
    return LibraryCatalog.sortItems(
      LibraryCatalog.filterMovies(
        this.allMovies(), this.sourceId, this.resolution, this.decade, this.watchFilter, this.historyMap()
      ),
      this.sort
    );
  }

  private series(): SeriesGroup[] {
    return LibraryCatalog.sortSeries(
      LibraryCatalog.filterSeries(
        this.allSeries(), this.sourceId, this.decade, this.watchFilter, this.historyMap()
      ),
      this.sort
    );
  }

  private favorites(): MediaItem[] {
    return LibraryCatalog.sortItems(
      LibraryCatalog.filterFavorites(this.allFavorites(), this.sourceId, this.favoriteType),
      this.sort
    );
  }

  private totalCount(): number {
    if (this.kind === 'tv') return this.allSeries().length;
    if (this.kind === 'favorite') return this.allFavorites().length;
    return this.allMovies().length;
  }

  private visibleCount(): number {
    if (this.kind === 'tv') return this.series().length;
    if (this.kind === 'favorite') return this.favorites().length;
    return this.movies().length;
  }

  private title(): string {
    if (this.kind === 'tv') return '剧集';
    if (this.kind === 'favorite') return '收藏';
    return '电影';
  }

  private subtitle(): string {
    const unit = this.kind === 'favorite' ? '项' : '部';
    const count = this.activeTab === 'recommended' ? this.totalCount() : this.visibleCount();
    return `${count} ${unit}`;
  }

  private usedSources(): SourceChoice[] {
    const ids: string[] = [];
    const push = (id: string): void => {
      if (id && ids.indexOf(id) < 0) ids.push(id);
    };
    if (this.kind === 'tv') {
      const groups = this.allSeries();
      for (let i = 0; i < groups.length; i++) push(LibraryCatalog.seriesSourceId(groups[i]));
    } else if (this.kind === 'favorite') {
      const items = this.allFavorites();
      for (let i = 0; i < items.length; i++) push(items[i].sourceId);
    } else {
      const items = this.allMovies();
      for (let i = 0; i < items.length; i++) push(items[i].sourceId);
    }
    const out: SourceChoice[] = [];
    for (let i = 0; i < ids.length; i++) {
      const src = this.store.sources.find(s => s.id === ids[i]);
      out.push({ id: ids[i], name: src ? src.name : ids[i] });
    }
    out.sort((a: SourceChoice, b: SourceChoice) => a.name.localeCompare(b.name, 'zh-CN'));
    return out;
  }

  private activeFilterCount(): number {
    let count = 0;
    if (this.sourceId) count++;
    if (this.kind === 'favorite') {
      if (this.favoriteType !== 'all') count++;
    } else {
      if (this.decade !== 'all') count++;
      if (this.watchFilter !== 'all') count++;
      if (this.kind === 'movie' && this.resolution !== 'all') count++;
    }
    return count;
  }

  private filterLabel(): string {
    const count = this.activeFilterCount();
    return count > 0 ? `筛选 · ${count}` : '筛选';
  }

  private resultLabel(): string {
    const count = this.visibleCount();
    if (count === 0) return '完成';
    return this.kind === 'favorite' ? `查看 ${count} 项` : `查看 ${count} 部`;
  }

  private sortLabel(): string {
    if (this.sort === 'name') return '名称';
    if (this.sort === 'year') return '年份';
    if (this.sort === 'rating') return '评分';
    if (this.sort === 'duration') return '时长';
    if (this.sort === 'episodes') return '集数';
    return '最近添加';
  }

  private sortMenu(): MenuElement[] {
    const out: MenuElement[] = [
      { value: '最近添加', action: () => { this.sort = 'recent'; } },
      { value: '名称', action: () => { this.sort = 'name'; } },
      { value: '年份', action: () => { this.sort = 'year'; } },
      { value: '评分', action: () => { this.sort = 'rating'; } }
    ];
    if (this.kind === 'tv') {
      out.push({ value: '集数', action: () => { this.sort = 'episodes'; } });
    } else {
      out.push({ value: '时长', action: () => { this.sort = 'duration'; } });
    }
    return out;
  }

  private resetFilters(): void {
    this.sort = 'recent';
    this.sourceId = '';
    this.resolution = 'all';
    this.decade = 'all';
    this.watchFilter = 'all';
    this.favoriteType = 'all';
  }

  private watchFilterLabel(): string {
    if (this.watchFilter === 'unwatched') return '未观看';
    if (this.watchFilter === 'in_progress') return '正在看';
    if (this.watchFilter === 'watched') return '已看完';
    return '全部';
  }

  private watchFilterMenu(): MenuElement[] {
    return [
      { value: '全部状态', action: () => { this.watchFilter = 'all'; } },
      { value: '未观看', action: () => { this.watchFilter = 'unwatched'; } },
      { value: '正在看', action: () => { this.watchFilter = 'in_progress'; } },
      { value: '已看完', action: () => { this.watchFilter = 'watched'; } }
    ];
  }

  private playFilteredList(shuffle: boolean): void {
    let list: MediaItem[] = [];
    if (this.kind === 'tv') {
      const groups = this.series();
      for (let i = 0; i < groups.length; i++) {
        if (groups[i].episodes.length > 0) list.push(groups[i].episodes[0]);
      }
    } else if (this.kind === 'favorite') {
      list = this.favorites();
    } else {
      list = this.movies();
    }
    if (list.length === 0) return;
    const queue = list.slice();
    if (shuffle && queue.length > 1) {
      for (let i = queue.length - 1; i > 0; i--) {
        const j = Math.floor(Math.random() * (i + 1));
        const tmp = queue[i];
        queue[i] = queue[j];
        queue[j] = tmp;
      }
    }
    const first = queue[0];
    const hist = this.store.getHistoryForItem(first.id);
    const params: PlayerLaunchParams = {
      item: first,
      source: this.store.sources.find(s => s.id === first.sourceId),
      startPositionMs: !shuffle && hist && !hist.finished ? hist.positionMs : 0,
      playlist: queue
    };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params });
  }

  private jumpToLibrary(opts: CatalogLaunchPreset): void {
    this.resetFilters();
    if (opts.sort) this.sort = opts.sort;
    if (opts.resolution) this.resolution = opts.resolution;
    if (opts.decade) this.decade = opts.decade;
    if (opts.watchFilter) this.watchFilter = opts.watchFilter;
    this.activeTab = 'library';
  }

  private progressRatio(itemId: string): number {
    const h = this.store.getHistoryForItem(itemId);
    if (!h || h.durationMs <= 0) return 0;
    return Math.min(1, h.positionMs / h.durationMs);
  }

  private resumeMs(itemId: string): number {
    const h = this.store.getHistoryForItem(itemId);
    return LibraryCatalog.resumePosition(h);
  }

  private openItem(item: MediaItem): void {
    const params: MediaDetailParams = { movie: item };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/MediaDetailPage', params });
  }

  private openSeries(grp: SeriesGroup): void {
    const params: MediaDetailParams = { series: grp };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/MediaDetailPage', params });
  }

  private playItem(item: MediaItem): void {
    const hist = this.store.getHistoryForItem(item.id);
    const params: PlayerLaunchParams = {
      item: item,
      source: this.store.sources.find(s => s.id === item.sourceId),
      startPositionMs: LibraryCatalog.resumePosition(hist)
    };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params });
  }

  private playSeries(grp: SeriesGroup): void {
    if (grp.episodes.length === 0) return;
    this.playItem(grp.episodes[0]);
  }

  @Builder
  watchOption(value: CatalogWatchFilter, label: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.watchFilter === value ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.watchFilter === value ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.watchFilter === value ? $r('app.color.accent_blue') : $r('app.color.bg_secondary'))
      .border({
        width: 0.7,
        color: this.watchFilter === value ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
      })
      .margin({ right: 8, bottom: 8 })
      .onClick(() => { this.watchFilter = value; })
  }

  @Builder
  quickFilterPill(label: string, active: boolean, onTap: () => void) {
    Text(label)
      .fontSize(11)
      .fontWeight(active ? FontWeight.Bold : FontWeight.Medium)
      .fontColor(active ? Color.White : $r('app.color.text_secondary'))
      .height(30)
      .padding({ left: 12, right: 12 })
      .borderRadius(8)
      .backgroundColor(active ? $r('app.color.accent_blue') : $r('app.color.bg_elevated'))
      .border({ width: 0.7, color: active ? $r('app.color.accent_blue') : $r('app.color.border_subtle') })
      .onClick(onTap)
  }

  @Builder
  recommendedMovieRail(title: string, subtitle: string, items: MediaItem[], prefix: string, onMore: () => void) {
    if (items.length > 0) {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text(title)
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Text(subtitle)
              .fontSize(11)
              .fontColor($r('app.color.text_body_muted'))
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Text('全部')
            .fontSize(12)
            .fontColor($r('app.color.accent_blue'))
            .height(30)
            .padding({ left: 10, right: 10 })
            .borderRadius(15)
            .backgroundColor($r('app.color.fill_subtle'))
            .onClick(onMore)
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
                  progressRatio: this.progressRatio(item.id),
                  watched: this.isWatched(item.id),
                  onSelect: () => this.openItem(item),
                  onPlay: () => this.playItem(item)
                })
              }
              .width(this.railCardWidth())
            }, (item: MediaItem) => `${prefix}_${item.id}_${Math.round(this.progressRatio(item.id) * 100)}_${this.isWatched(item.id) ? 1 : 0}`)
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
  }

  @Builder
  recommendedSeriesRail(title: string, subtitle: string, groups: SeriesGroup[], prefix: string, onMore: () => void) {
    if (groups.length > 0) {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text(title)
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Text(subtitle)
              .fontSize(11)
              .fontColor($r('app.color.text_body_muted'))
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Text('全部')
            .fontSize(12)
            .fontColor($r('app.color.accent_blue'))
            .height(30)
            .padding({ left: 10, right: 10 })
            .borderRadius(15)
            .backgroundColor($r('app.color.fill_subtle'))
            .onClick(onMore)
        }
        .width('100%')

        Scroll() {
          Row({ space: 12 }) {
            ForEach(groups, (grp: SeriesGroup) => {
              Column() {
                PosterCard({
                  title: grp.title,
                  subtitle: this.seriesSubtitle(grp),
                  posterUrl: grp.posterUrl,
                  rating: grp.rating,
                  episodeCountLabel: `${grp.episodes.length} 集`,
                  onSelect: () => this.openSeries(grp),
                  onPlay: () => this.playSeries(grp)
                })
              }
              .width(this.railCardWidth())
            }, (grp: SeriesGroup) => `${prefix}_${grp.seriesKey}_${grp.episodes.length}`)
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
  }

  @Builder
  sortPill() {
    Row({ space: 4 }) {
      Text(this.sortLabel())
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      Image($r('app.media.ic_chevron_right'))
        .width(12)
        .height(12)
        .fillColor($r('app.color.text_secondary'))
        .rotate({ angle: 90 })
    }
    .height(30)
    .padding({ left: 10, right: 8 })
    .borderRadius(8)
    .backgroundColor($r('app.color.bg_elevated'))
    .border({ width: 0.7, color: $r('app.color.border_subtle') })
    .bindMenu(this.sortMenu(), appMenuOptions())
  }

  @Builder
  sectionTitle(label: string) {
    Text(label)
      .fontSize(11)
      .fontColor($r('app.color.text_body_muted'))
      .width('100%')
  }

  @Builder
  sourceOption(id: string, name: string) {
    Text(name)
      .fontSize(12)
      .fontWeight(this.sourceId === id ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.sourceId === id ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.sourceId === id ? $r('app.color.accent_blue') : $r('app.color.bg_secondary'))
      .border({
        width: 0.7,
        color: this.sourceId === id ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
      })
      .margin({ right: 8, bottom: 8 })
      .onClick(() => { this.sourceId = id; })
  }

  @Builder
  typeOption(value: FavoriteType, label: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.favoriteType === value ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.favoriteType === value ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.favoriteType === value ? $r('app.color.accent_blue') : $r('app.color.bg_secondary'))
      .border({
        width: 0.7,
        color: this.favoriteType === value ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
      })
      .margin({ right: 8, bottom: 8 })
      .onClick(() => { this.favoriteType = value; })
  }

  @Builder
  decadeOption(value: CatalogDecade, label: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.decade === value ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.decade === value ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.decade === value ? $r('app.color.accent_blue') : $r('app.color.bg_secondary'))
      .border({
        width: 0.7,
        color: this.decade === value ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
      })
      .margin({ right: 8, bottom: 8 })
      .onClick(() => { this.decade = value; })
  }

  @Builder
  resolutionOption(value: CatalogResolution, label: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.resolution === value ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.resolution === value ? Color.White : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.resolution === value ? $r('app.color.accent_blue') : $r('app.color.bg_secondary'))
      .border({
        width: 0.7,
        color: this.resolution === value ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
      })
      .margin({ right: 8, bottom: 8 })
      .onClick(() => { this.resolution = value; })
  }

  @Builder
  filterSheet() {
    Column() {
      Row()
        .width(36)
        .height(4)
        .borderRadius(2)
        .backgroundColor($r('app.color.fill_strong'))
        .alignSelf(ItemAlign.Center)
        .margin({ top: 8, bottom: 4 })

      Row() {
        Text('筛选')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Blank()
        if (this.activeFilterCount() > 0) {
          Text('重置')
            .fontSize(13)
            .fontColor($r('app.color.accent_blue'))
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .onClick(() => this.resetFilters())
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 2, bottom: 10 })

      Column({ space: 18 }) {
          if (this.kind === 'favorite') {
            this.sectionTitle('类型')
            Flex({ wrap: FlexWrap.Wrap }) {
              this.typeOption('all', '全部')
              this.typeOption('movie', '电影')
              this.typeOption('episode', '剧集')
            }
          } else {
            this.sectionTitle('年份')
            Flex({ wrap: FlexWrap.Wrap }) {
              this.decadeOption('all', '全部')
              this.decadeOption('2020', '2020 以后')
              this.decadeOption('2010', '2010–2019')
              this.decadeOption('2000', '2000–2009')
              this.decadeOption('older', '更早')
              this.decadeOption('unknown', '未知')
            }
          }

          if (this.kind === 'movie') {
            this.sectionTitle('画质')
            Flex({ wrap: FlexWrap.Wrap }) {
              this.resolutionOption('all', '全部')
              this.resolutionOption('4k', '4K')
              this.resolutionOption('1080', '1080P')
              this.resolutionOption('720', '720P')
              this.resolutionOption('other', '其他')
            }
          }

          if (this.kind !== 'favorite') {
            this.sectionTitle('观看状态')
            Flex({ wrap: FlexWrap.Wrap }) {
              this.watchOption('all', '全部')
              this.watchOption('unwatched', '未观看')
              this.watchOption('in_progress', '正在看')
              this.watchOption('watched', '已看完')
            }
          }

          if (this.usedSources().length > 1) {
            this.sectionTitle('片源')
            Flex({ wrap: FlexWrap.Wrap }) {
              this.sourceOption('', '全部片源')
              ForEach(this.usedSources(), (src: SourceChoice) => {
                this.sourceOption(src.id, src.name)
              }, (src: SourceChoice) => src.id)
            }
          }
        }
        .padding({ left: 20, right: 20, bottom: 12 })
        .width('100%')

      Row() {
        Button(this.resultLabel())
          .layoutWeight(1)
          .height(44)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.accent_blue'))
          .borderRadius(12)
          .onClick(() => { this.showFilterSheet = false; })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 8, bottom: 16 })
    }
    .width('100%')
  }

  @Builder
  emptyState() {
    Column({ space: 12 }) {
      if (this.totalCount() === 0) {
        SymbolGlyph($r('sys.symbol.movie'))
          .fontSize(38)
          .fontColor([$r('app.color.text_muted')])
        Text(`还没有${this.title()}`)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Text(this.kind === 'favorite' ? '点详情页的收藏按钮，条目会出现在这里' : '回到影库添加片源或导入视频')
          .fontSize(13)
          .fontColor($r('app.color.text_body_muted'))
          .textAlign(TextAlign.Center)
      } else {
        SymbolGlyph($r('sys.symbol.movie'))
          .fontSize(38)
          .fontColor([$r('app.color.text_muted')])
        Text('没有匹配的内容')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Text('换个筛选条件试试')
          .fontSize(13)
          .fontColor($r('app.color.text_body_muted'))
        Button('重置筛选')
          .height(36)
          .fontSize(12)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.bg_elevated'))
          .borderRadius(10)
          .onClick(() => this.resetFilters())
      }
    }
    .width('100%')
    .padding({ top: 56, bottom: 56 })
  }

  build() {
    Column() {
      NavHeaderBar({
        title: this.title(),
        subtitle: this.subtitle(),
        rightLabel: this.activeTab === 'library' ? this.filterLabel() : '筛选',
        onBack: () => this.getUIContext().getRouter().back(),
        onRightAction: () => {
          this.activeTab = 'library';
          this.showFilterSheet = true;
        }
      })

      // Plex 风格顶部双模式分段栏：推荐 / 资料库（电影 & 剧集页）
      if (this.kind === 'movie' || this.kind === 'tv') {
        Row({ space: 28 }) {
          Column({ space: 6 }) {
            Text('推荐')
              .fontSize(14)
              .fontWeight(this.activeTab === 'recommended' ? FontWeight.Bold : FontWeight.Medium)
              .fontColor(this.activeTab === 'recommended' ? $r('app.color.text_primary') : $r('app.color.text_body_muted'))
            Row()
              .width(28)
              .height(2.5)
              .borderRadius(2)
              .backgroundColor(this.activeTab === 'recommended' ? $r('app.color.accent_blue') : Color.Transparent)
          }
          .padding({ top: 4, bottom: 4, left: 6, right: 6 })
          .onClick(() => { this.activeTab = 'recommended'; })

          Column({ space: 6 }) {
            Text('资料库')
              .fontSize(14)
              .fontWeight(this.activeTab === 'library' ? FontWeight.Bold : FontWeight.Medium)
              .fontColor(this.activeTab === 'library' ? $r('app.color.text_primary') : $r('app.color.text_body_muted'))
            Row()
              .width(28)
              .height(2.5)
              .borderRadius(2)
              .backgroundColor(this.activeTab === 'library' ? $r('app.color.accent_blue') : Color.Transparent)
          }
          .padding({ top: 4, bottom: 4, left: 6, right: 6 })
          .onClick(() => { this.activeTab = 'library'; })
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ bottom: 6 })
        .border({ width: { bottom: 0.6 }, color: $r('app.color.divider') })
      }

      Column() {
        PageShell({ maxWidth: 1100 }) {
          Refresh({ refreshing: this.refreshing!! }) {
            Scroll(this.scroller) {
              Column({ space: 18 }) {
                if (this.activeTab === 'recommended' && (this.kind === 'movie' || this.kind === 'tv')) {
                  if (this.totalCount() === 0) {
                    this.emptyState()
                  } else if (this.kind === 'movie') {
                    this.recommendedMovieRail(
                      '最近添加的电影',
                      '最新入库影片',
                      LibraryCatalog.sortItems(this.allMovies(), 'recent').slice(0, 14),
                      'cm_rec',
                      () => this.jumpToLibrary({ sort: 'recent' })
                    )
                    this.recommendedMovieRail(
                      '未观看的热门电影',
                      '优先推荐高分与新片',
                      LibraryCatalog.unwatchedPopularMovies(this.allMovies(), this.historyMap(), 14),
                      'cm_unw',
                      () => this.jumpToLibrary({ watchFilter: 'unwatched', sort: 'rating' })
                    )
                    this.recommendedMovieRail(
                      '4K 超清影院',
                      'HDR / 4K 精选',
                      LibraryCatalog.uhdMovies(this.allMovies(), 14),
                      'cm_4k',
                      () => this.jumpToLibrary({ resolution: '4k' })
                    )
                    this.recommendedMovieRail(
                      '高分口碑佳作',
                      '评分 7.0 以上',
                      LibraryCatalog.topRatedMovies(this.allMovies(), 14),
                      'cm_top',
                      () => this.jumpToLibrary({ sort: 'rating' })
                    )
                    this.recommendedMovieRail(
                      '黄金年代经典',
                      '2000 年前经典电影',
                      LibraryCatalog.classicMovies(this.allMovies(), 14),
                      'cm_cls',
                      () => this.jumpToLibrary({ decade: 'older', sort: 'rating' })
                    )
                    this.recommendedMovieRail(
                      '最近观看的电影',
                      '回看已看影片',
                      LibraryCatalog.recentlyWatchedMovies(this.allMovies(), this.store.watchHistory, 14),
                      'cm_wat',
                      () => this.jumpToLibrary({ watchFilter: 'watched' })
                    )
                  } else {
                    this.recommendedSeriesRail(
                      '最近添加的剧集',
                      '最新入库连载',
                      LibraryCatalog.sortSeries(this.allSeries(), 'recent').slice(0, 14),
                      'ct_rec',
                      () => this.jumpToLibrary({ sort: 'recent' })
                    )
                    this.recommendedSeriesRail(
                      '正在追的剧',
                      '继续追更未看完剧集',
                      LibraryCatalog.inProgressSeries(this.allSeries(), this.historyMap(), 14),
                      'ct_prog',
                      () => this.jumpToLibrary({ watchFilter: 'in_progress' })
                    )
                    this.recommendedSeriesRail(
                      '高分口碑剧集',
                      '评分 7.0 以上精选',
                      LibraryCatalog.topRatedSeries(this.allSeries(), 14),
                      'ct_top',
                      () => this.jumpToLibrary({ sort: 'rating' })
                    )
                    this.recommendedSeriesRail(
                      '长篇连载',
                      '按集数由多到少',
                      LibraryCatalog.sortSeries(this.allSeries(), 'episodes').slice(0, 14),
                      'ct_eps',
                      () => this.jumpToLibrary({ sort: 'episodes' })
                    )
                  }
                } else {
                  // Plex 风格资料库工具栏：排序 + 观看状态 + 数量 + 播放/随机/密度切换
                  Row({ space: 6 }) {
                    this.sortPill()
                    if (this.kind !== 'favorite') {
                      Row({ space: 4 }) {
                        Text(this.watchFilterLabel())
                          .fontSize(11)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(this.watchFilter !== 'all' ? Color.White : $r('app.color.text_primary'))
                        Image($r('app.media.ic_chevron_right'))
                          .width(12)
                          .height(12)
                          .fillColor(this.watchFilter !== 'all' ? Color.White : $r('app.color.text_secondary'))
                          .rotate({ angle: 90 })
                      }
                      .height(30)
                      .padding({ left: 10, right: 9 })
                      .borderRadius(8)
                      .backgroundColor(this.watchFilter !== 'all' ? $r('app.color.accent_blue') : $r('app.color.bg_elevated'))
                      .border({
                        width: 0.7,
                        color: this.watchFilter !== 'all' ? $r('app.color.accent_blue') : $r('app.color.border_subtle')
                      })
                      .bindMenu(this.watchFilterMenu(), appMenuOptions())
                    }
                    Text(`${this.visibleCount()}`)
                      .fontSize(11)
                      .fontWeight(FontWeight.Bold)
                      .fontColor($r('app.color.text_body_muted'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(6)
                      .backgroundColor($r('app.color.fill_subtle'))
                    Blank()
                    if (this.visibleCount() > 0) {
                      Button({ type: ButtonType.Circle }) {
                        SymbolGlyph($r('sys.symbol.play_fill'))
                          .fontSize(13)
                          .fontColor([$r('app.color.text_primary')])
                      }
                      .width(30)
                      .height(30)
                      .backgroundColor($r('app.color.bg_elevated'))
                      .border({ width: 0.7, color: $r('app.color.border_subtle') })
                      .onClick(() => this.playFilteredList(false))

                      Button({ type: ButtonType.Circle }) {
                        SymbolGlyph($r('sys.symbol.shuffle'))
                          .fontSize(13)
                          .fontColor([$r('app.color.text_primary')])
                      }
                      .width(30)
                      .height(30)
                      .backgroundColor($r('app.color.bg_elevated'))
                      .border({ width: 0.7, color: $r('app.color.border_subtle') })
                      .onClick(() => this.playFilteredList(true))
                    }
                    if (this.store.currentBreakpoint === 'sm') {
                      Button({ type: ButtonType.Circle }) {
                        SymbolGlyph($r('sys.symbol.square_grid_2x2'))
                          .fontSize(13)
                          .fontColor([this.compactGrid ? $r('app.color.accent_blue') : $r('app.color.text_primary')])
                      }
                      .width(30)
                      .height(30)
                      .backgroundColor($r('app.color.bg_elevated'))
                      .border({ width: 0.7, color: $r('app.color.border_subtle') })
                      .onClick(() => { this.compactGrid = !this.compactGrid; })
                    }
                  }
                  .width('100%')

                  // 内联快捷筛选胶囊条（一键切画质/年代，不必进抽屉）
                  if (this.kind === 'movie' || this.kind === 'tv') {
                    Scroll() {
                      Row({ space: 6 }) {
                        this.quickFilterPill('全部', this.resolution === 'all' && this.decade === 'all' && this.watchFilter === 'all', () => {
                          this.resolution = 'all';
                          this.decade = 'all';
                          this.watchFilter = 'all';
                        })
                        if (this.kind === 'movie') {
                          this.quickFilterPill('4K', this.resolution === '4k', () => {
                            this.resolution = this.resolution === '4k' ? 'all' : '4k';
                          })
                          this.quickFilterPill('1080P', this.resolution === '1080', () => {
                            this.resolution = this.resolution === '1080' ? 'all' : '1080';
                          })
                        }
                        this.quickFilterPill('2020s', this.decade === '2020', () => {
                          this.decade = this.decade === '2020' ? 'all' : '2020';
                        })
                        this.quickFilterPill('2010s', this.decade === '2010', () => {
                          this.decade = this.decade === '2010' ? 'all' : '2010';
                        })
                        this.quickFilterPill('2000s', this.decade === '2000', () => {
                          this.decade = this.decade === '2000' ? 'all' : '2000';
                        })
                        this.quickFilterPill('经典老片', this.decade === 'older', () => {
                          this.decade = this.decade === 'older' ? 'all' : 'older';
                        })
                      }
                    }
                    .scrollable(ScrollDirection.Horizontal)
                    .scrollBar(BarState.Off)
                    .align(Alignment.Start)
                    .width('100%')
                  }

                  if (this.kind === 'tv') {
                    if (this.series().length === 0) {
                      this.emptyState()
                    } else {
                      GridRow({
                        columns: 12,
                        gutter: { x: 14, y: 16 },
                        breakpoints: {
                          value: ['600vp', '840vp', '1440vp'],
                          reference: BreakpointsReference.ComponentSize
                        }
                      }) {
                        ForEach(this.series(), (grp: SeriesGroup) => {
                          GridCol({ span: { xs: this.compactGrid ? 4 : 6, sm: 3, md: 2, lg: 2 } }) {
                            PosterCard({
                              title: grp.title,
                              subtitle: this.seriesSubtitle(grp),
                              posterUrl: grp.posterUrl,
                              rating: grp.rating,
                              episodeCountLabel: `${grp.episodes.length} 集`,
                              onSelect: () => this.openSeries(grp),
                              onPlay: () => this.playSeries(grp)
                            })
                          }
                        }, (grp: SeriesGroup) => `${grp.seriesKey}_${this.compactGrid ? 3 : 2}`)
                      }
                      .width('100%')
                    }
                  } else {
                    if (this.visibleCount() === 0) {
                      this.emptyState()
                    } else {
                      GridRow({
                        columns: 12,
                        gutter: { x: 14, y: 16 },
                        breakpoints: {
                          value: ['600vp', '840vp', '1440vp'],
                          reference: BreakpointsReference.ComponentSize
                        }
                      }) {
                        ForEach(this.kind === 'favorite' ? this.favorites() : this.movies(),
                          (item: MediaItem) => {
                            GridCol({ span: { xs: this.compactGrid ? 4 : 6, sm: 3, md: 2, lg: 2 } }) {
                              PosterCard({
                                title: item.title,
                                subtitle: this.movieSubtitle(item),
                                posterUrl: item.posterUrl,
                                qualityTag: item.qualityTag,
                                rating: item.rating,
                                progressRatio: this.progressRatio(item.id),
                                watched: this.isWatched(item.id),
                                onSelect: () => this.openItem(item),
                                onPlay: () => this.playItem(item)
                              })
                            }
                          }, (item: MediaItem) => `${item.id}_${Math.round(this.progressRatio(item.id) * 100)}_${this.isWatched(item.id) ? 1 : 0}_${this.compactGrid ? 3 : 2}`)
                      }
                      .width('100%')
                    }
                  }
                }
              }
              .padding({
                left: Layout.gutter(this.store.currentBreakpoint),
                right: Layout.gutter(this.store.currentBreakpoint),
                top: 8,
                bottom: 32
              })
              .width('100%')
            }
            .width('100%')
            .height('100%')
            .align(Alignment.Top)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.None)
          }
          .width('100%')
          .height('100%')
          .onRefreshing(async () => {
            this.refreshing = true;
            const started = Date.now();
            await this.store.reloadAllData();
            const elapsed = Date.now() - started;
            if (elapsed < 260) {
              await new Promise<void>(resolve => setTimeout(resolve, 260 - elapsed));
            }
            this.refreshing = false;
          })
        }
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_primary'))
    .bindSheet(this.showFilterSheet, this.filterSheet(), {
      height: SheetSize.FIT_CONTENT,
      dragBar: false,
      showClose: false,
      preferType: this.store.currentBreakpoint === 'sm' ? SheetType.BOTTOM : SheetType.CENTER,
      width: this.store.currentBreakpoint === 'sm' ? undefined : 520,
      backgroundColor: $r('app.color.bg_elevated'),
      onDisappear: () => { this.showFilterSheet = false; }
    })
  }

  private seriesSubtitle(grp: SeriesGroup): string {
    const base = grp.year > 0 ? `${grp.year}` : `${grp.episodes.length} 集`;
    return LibraryCatalog.seriesSourceId(grp) === AppConstants.LOCAL_SOURCE_ID ? `本机 · ${grp.episodes.length} 集` : base;
  }

  private movieSubtitle(item: MediaItem): string {
    const base = item.year > 0 ? `${item.year}` : (item.qualityTag || '视频');
    return item.sourceType === 'local' ? `本机 · ${base}` : base;
  }
}
