import { MediaItem, SeriesGroup, WatchHistoryRecord } from '../common/Types';
import { LocalVideoIndex } from './LocalVideoIndex';

export type CatalogSort = 'recent' | 'name' | 'year' | 'rating' | 'duration' | 'episodes';
export type CatalogDecade = 'all' | '2020' | '2010' | '2000' | 'older' | 'unknown';
export type CatalogResolution = 'all' | '4k' | '1080' | '720' | 'other';
export type CatalogWatchFilter = 'all' | 'unwatched' | 'in_progress' | 'watched';
export type FavoriteType = 'all' | 'movie' | 'episode';

export interface CatalogLaunchPreset {
  initialTab?: 'recommended' | 'library';
  sort?: CatalogSort;
  resolution?: CatalogResolution;
  decade?: CatalogDecade;
  watchFilter?: CatalogWatchFilter;
}

export interface DecadeCount {
  decade: CatalogDecade;
  label: string;
  count: number;
}

/**
 * 分类目录页的筛选/排序纯函数。
 *
 * 电影、剧集、收藏共用网格，但筛选维度不同：
 * - 电影：片源、画质、年代、时间/名称/年份/评分/时长
 * - 剧集：片源、年代、时间/名称/年份/评分/集数
 * - 收藏：片源、类型、时间/名称/年份/评分
 * 音乐单独走 MusicLibrary，不在这里。
 */
export class LibraryCatalog {
  static decadeOf(year: number): CatalogDecade {
    if (!year || year <= 0) return 'unknown';
    if (year >= 2020) return '2020';
    if (year >= 2010) return '2010';
    if (year >= 2000) return '2000';
    return 'older';
  }

  static matchesDecade(year: number, decade: CatalogDecade): boolean {
    return decade === 'all' || LibraryCatalog.decadeOf(year) === decade;
  }

  static matchesResolution(item: MediaItem, filter: CatalogResolution): boolean {
    if (filter === 'all') return true;
    const rank = LocalVideoIndex.resolutionRank(item);
    if (filter === '4k') return rank === 4;
    if (filter === '1080') return rank === 3;
    if (filter === '720') return rank === 2;
    return rank <= 1;
  }

  /** Keep the action label, playback target and in-progress filters in sync. */
  static resumePosition(record?: WatchHistoryRecord): number {
    if (!record || record.finished || !Number.isFinite(record.positionMs) || record.positionMs <= 5000) return 0;
    if (record.durationMs > 0 && record.positionMs >= record.durationMs) return 0;
    return record.positionMs;
  }

  static buildHistoryMap(history: WatchHistoryRecord[]): Map<string, WatchHistoryRecord> {
    const map = new Map<string, WatchHistoryRecord>();
    for (let i = 0; i < history.length; i++) {
      const rec = history[i];
      if (!map.has(rec.itemId)) {
        map.set(rec.itemId, rec);
      }
    }
    return map;
  }

  static matchesWatchFilter(itemId: string, filter: CatalogWatchFilter,
    historyMap?: Map<string, WatchHistoryRecord>): boolean {
    if (filter === 'all' || !historyMap) return true;
    const rec = historyMap.get(itemId);
    if (filter === 'unwatched') return !rec || (!rec.finished && LibraryCatalog.resumePosition(rec) === 0);
    if (filter === 'watched') return !!rec && rec.finished;
    // in_progress
    return LibraryCatalog.resumePosition(rec) > 0;
  }

  static matchesSeriesWatchFilter(grp: SeriesGroup, filter: CatalogWatchFilter,
    historyMap?: Map<string, WatchHistoryRecord>): boolean {
    if (filter === 'all' || !historyMap) return true;
    let watchedCount = 0;
    let inProgressCount = 0;
    for (let i = 0; i < grp.episodes.length; i++) {
      const rec = historyMap.get(grp.episodes[i].id);
      if (rec) {
        if (rec.finished) watchedCount++;
        else if (LibraryCatalog.resumePosition(rec) > 0) inProgressCount++;
      }
    }
    if (filter === 'watched') return grp.episodes.length > 0 && watchedCount === grp.episodes.length;
    if (filter === 'in_progress') return inProgressCount > 0 || (watchedCount > 0 && watchedCount < grp.episodes.length);
    return watchedCount === 0 && inProgressCount === 0;
  }

  static filterMovies(items: MediaItem[], sourceId: string, resolution: CatalogResolution,
    decade: CatalogDecade, watchFilter: CatalogWatchFilter = 'all',
    historyMap?: Map<string, WatchHistoryRecord>): MediaItem[] {
    return items.filter((it: MediaItem) => {
      if (sourceId && it.sourceId !== sourceId) return false;
      if (!LibraryCatalog.matchesResolution(it, resolution)) return false;
      if (!LibraryCatalog.matchesDecade(it.year, decade)) return false;
      return LibraryCatalog.matchesWatchFilter(it.id, watchFilter, historyMap);
    });
  }

  static sortItems(items: MediaItem[], sort: CatalogSort): MediaItem[] {
    const out = items.slice();
    out.sort((a: MediaItem, b: MediaItem) => {
      if (sort === 'name') return a.title.localeCompare(b.title, 'zh-CN');
      if (sort === 'year') return (b.year || 0) - (a.year || 0) || (b.addedAt || 0) - (a.addedAt || 0);
      if (sort === 'rating') return (b.rating || 0) - (a.rating || 0) || (b.addedAt || 0) - (a.addedAt || 0);
      if (sort === 'duration') return (b.durationMs || 0) - (a.durationMs || 0);
      return (b.addedAt || 0) - (a.addedAt || 0);
    });
    return out;
  }

  static seriesSourceId(grp: SeriesGroup): string {
    return grp.episodes.length > 0 ? grp.episodes[0].sourceId : '';
  }

  static seriesYear(grp: SeriesGroup): number {
    if (grp.year > 0) return grp.year;
    for (let i = 0; i < grp.episodes.length; i++) {
      if (grp.episodes[i].year > 0) return grp.episodes[i].year;
    }
    return 0;
  }

  static seriesLatestAt(grp: SeriesGroup): number {
    let latest = 0;
    for (let i = 0; i < grp.episodes.length; i++) {
      latest = Math.max(latest, grp.episodes[i].addedAt || 0);
    }
    return latest;
  }

  static filterSeries(groups: SeriesGroup[], sourceId: string, decade: CatalogDecade,
    watchFilter: CatalogWatchFilter = 'all',
    historyMap?: Map<string, WatchHistoryRecord>): SeriesGroup[] {
    return groups.filter((grp: SeriesGroup) => {
      if (sourceId && LibraryCatalog.seriesSourceId(grp) !== sourceId) return false;
      if (!LibraryCatalog.matchesDecade(LibraryCatalog.seriesYear(grp), decade)) return false;
      return LibraryCatalog.matchesSeriesWatchFilter(grp, watchFilter, historyMap);
    });
  }

  static sortSeries(groups: SeriesGroup[], sort: CatalogSort): SeriesGroup[] {
    const out = groups.slice();
    out.sort((a: SeriesGroup, b: SeriesGroup) => {
      if (sort === 'name') return a.title.localeCompare(b.title, 'zh-CN');
      if (sort === 'year') return LibraryCatalog.seriesYear(b) - LibraryCatalog.seriesYear(a);
      if (sort === 'rating') return (b.rating || 0) - (a.rating || 0);
      if (sort === 'episodes') return b.episodes.length - a.episodes.length;
      return LibraryCatalog.seriesLatestAt(b) - LibraryCatalog.seriesLatestAt(a);
    });
    return out;
  }

  static filterFavorites(items: MediaItem[], sourceId: string, type: FavoriteType): MediaItem[] {
    return items.filter((it: MediaItem) => {
      if (sourceId && it.sourceId !== sourceId) return false;
      if (type === 'all') return true;
      return it.mediaType === type;
    });
  }

  // ---------------------------------------------------------------- Plex 风格策展轨道

  /** 未观看的热门电影：排除已看完，优先高分与新片 */
  static unwatchedPopularMovies(items: MediaItem[], historyMap: Map<string, WatchHistoryRecord>,
    limit: number = 14): MediaItem[] {
    const out = items.filter((it: MediaItem) => {
      const rec = historyMap.get(it.id);
      return !rec || !rec.finished;
    });
    out.sort((a: MediaItem, b: MediaItem) => {
      const dr = (b.rating || 0) - (a.rating || 0);
      if (Math.abs(dr) > 0.05) return dr;
      return (b.year || 0) - (a.year || 0) || (b.addedAt || 0) - (a.addedAt || 0);
    });
    return out.slice(0, limit);
  }

  /** 4K 超清精选 */
  static uhdMovies(items: MediaItem[], limit: number = 14): MediaItem[] {
    return LibraryCatalog.sortItems(
      items.filter((it: MediaItem) => LibraryCatalog.matchesResolution(it, '4k')),
      'recent'
    ).slice(0, limit);
  }

  /** 高分口碑电影（评分 >= 7.0） */
  static topRatedMovies(items: MediaItem[], limit: number = 14): MediaItem[] {
    return LibraryCatalog.sortItems(
      items.filter((it: MediaItem) => (it.rating || 0) >= 7.0),
      'rating'
    ).slice(0, limit);
  }

  /** 黄金年代经典电影（2000 年前） */
  static classicMovies(items: MediaItem[], limit: number = 14): MediaItem[] {
    return LibraryCatalog.sortItems(
      items.filter((it: MediaItem) => it.year > 0 && it.year < 2000),
      'rating'
    ).slice(0, limit);
  }

  /** 最近观看的电影（已看完或观看超过 5 分钟） */
  static recentlyWatchedMovies(items: MediaItem[], history: WatchHistoryRecord[],
    limit: number = 14): MediaItem[] {
    const itemMap = new Map<string, MediaItem>();
    for (let i = 0; i < items.length; i++) {
      itemMap.set(items[i].id, items[i]);
    }
    const out: MediaItem[] = [];
    const seen = new Set<string>();
    for (let i = 0; i < history.length && out.length < limit; i++) {
      const rec = history[i];
      if (!rec.finished && rec.positionMs < 60000) continue;
      if (seen.has(rec.itemId)) continue;
      const found = itemMap.get(rec.itemId);
      if (found && found.mediaType === 'movie') {
        seen.add(rec.itemId);
        out.push(found);
      }
    }
    return out;
  }

  /** 高分口碑剧集（评分 >= 7.0） */
  static topRatedSeries(groups: SeriesGroup[], limit: number = 14): SeriesGroup[] {
    return LibraryCatalog.sortSeries(
      groups.filter((g: SeriesGroup) => (g.rating || 0) >= 7.0),
      'rating'
    ).slice(0, limit);
  }

  /** 正在追或未看完的剧集 */
  static inProgressSeries(groups: SeriesGroup[], historyMap: Map<string, WatchHistoryRecord>,
    limit: number = 14): SeriesGroup[] {
    return LibraryCatalog.sortSeries(
      groups.filter((g: SeriesGroup) => LibraryCatalog.matchesSeriesWatchFilter(g, 'in_progress', historyMap)),
      'recent'
    ).slice(0, limit);
  }

  /** 按年代统计，仅返回库里真实存在影片的年代胶囊 */
  static decadeStats(items: MediaItem[]): DecadeCount[] {
    const counts = new Map<CatalogDecade, number>();
    for (let i = 0; i < items.length; i++) {
      const d = LibraryCatalog.decadeOf(items[i].year);
      if (d === 'unknown') continue;
      counts.set(d, (counts.get(d) || 0) + 1);
    }
    const order: Array<[CatalogDecade, string]> = [
      ['2020', '2020s'],
      ['2010', '2010s'],
      ['2000', '2000s'],
      ['older', '经典老片']
    ];
    const out: DecadeCount[] = [];
    for (let i = 0; i < order.length; i++) {
      const c = counts.get(order[i][0]) || 0;
      if (c > 0) {
        out.push({ decade: order[i][0], label: order[i][1], count: c });
      }
    }
    return out;
  }
}
