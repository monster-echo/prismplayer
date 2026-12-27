import { FilmSummary, WikiSummary } from '../common/FilmSummary';
import { rcp } from '@kit.RemoteCommunicationKit';
import { AppConstants } from '../common/Constants';
import { AppSettings, MediaItem, TmdbCandidate } from '../common/Types';

interface TmdbSearchEntry {
  id: number;
  title?: string;
  name?: string;
  original_title?: string;
  original_name?: string;
  overview?: string;
  poster_path?: string;
  backdrop_path?: string;
  vote_average?: number;
  release_date?: string;
  first_air_date?: string;
}

interface TmdbSearchResponse {
  results?: TmdbSearchEntry[];
}

interface ItunesMovieEntry {
  trackName?: string;
  artworkUrl100?: string;
  longDescription?: string;
  shortDescription?: string;
  releaseDate?: string;
}

interface ItunesSearchResp {
  results?: ItunesMovieEntry[];
}

interface TvMazeRating {
  average?: number;
}

interface TvMazeImage {
  medium?: string;
  original?: string;
}

interface TvMazeShowResp {
  id?: number;
  name?: string;
  summary?: string;
  premiered?: string;
  rating?: TvMazeRating;
  image?: TvMazeImage;
}

interface TvMazeSearchWrapper {
  show?: TvMazeShowResp;
}

export interface CastMember {
  name: string;
  character: string;
  profileUrl: string;
}

export interface TmdbDetailCredits {
  tmdbId: number;
  director: string;
  genres: string[];
  runtimeMin: number;
  tagline: string;
  overview: string;
  cast: CastMember[];
}

interface TmdbGenreObj {
  name?: string;
}

interface TmdbCastObj {
  name?: string;
  character?: string;
  profile_path?: string;
}

interface TmdbCrewObj {
  name?: string;
  job?: string;
}

interface TmdbCreditsObj {
  cast?: TmdbCastObj[];
  crew?: TmdbCrewObj[];
}

interface TmdbCreatorObj {
  name?: string;
}

interface TmdbDetailResp {
  id?: number;
  runtime?: number;
  episode_run_time?: number[];
  tagline?: string;
  overview?: string;
  genres?: TmdbGenreObj[];
  created_by?: TmdbCreatorObj[];
  credits?: TmdbCreditsObj;
}



export class TmdbScraper {
  private static session: rcp.Session | null = null;

  private static getSession(): rcp.Session {
    if (!TmdbScraper.session) {
      TmdbScraper.session = rcp.createSession();
    }
    return TmdbScraper.session;
  }

  /**
   * 刮削候选搜索：已配置 TMDB Key 时优先走 TMDB；未配置 Key 或 TMDB 网络不可达时，
   * 自动回落到免 Key 公开元数据（iTunes 电影 / TVMaze 剧集），开箱即用。
   */
  static async searchCandidates(settings: AppSettings, kind: 'movie' | 'tv', query: string, allowPublic: boolean = true): Promise<TmdbCandidate[]> {
    const trimmed = query.trim();
    if (!trimmed) {
      return [];
    }
    if (!settings.tmdbApiKey) {
      return allowPublic ? await TmdbScraper.searchPublicCandidates(kind, trimmed) : [];
    }
    const host = (settings.tmdbApiHost || AppConstants.DEFAULT_TMDB_HOST).replace(/\/+$/, '');
    const imgBase = (settings.tmdbImageBase || AppConstants.DEFAULT_TMDB_IMAGE_BASE).replace(/\/+$/, '');
    const url = `${host}/search/${kind}?api_key=${encodeURIComponent(settings.tmdbApiKey)}&language=zh-CN&query=${encodeURIComponent(trimmed)}`;
    try {
      const req = new rcp.Request(url, 'GET', { 'accept': 'application/json' });
      req.configuration = { transfer: { timeout: { connectMs: 6000, transferMs: 8000 } } };
      const resp = await TmdbScraper.getSession().fetch(req);
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        const parsed = JSON.parse(resp.toString() || '{}') as TmdbSearchResponse;
        const results = parsed.results || [];
        const candidates: TmdbCandidate[] = [];
        for (let i = 0; i < results.length; i++) {
          const hit = results[i];
          const dateStr = hit.release_date || hit.first_air_date || '';
          candidates.push({
            kind,
            tmdbId: hit.id,
            title: hit.title || hit.name || '',
            originalTitle: hit.original_title || hit.original_name || '',
            year: dateStr.length >= 4 ? (parseInt(dateStr.substring(0, 4), 10) || 0) : 0,
            rating: typeof hit.vote_average === 'number' ? Number(hit.vote_average.toFixed(1)) : 0,
            overview: hit.overview || '',
            posterUrl: hit.poster_path ? `${imgBase}${hit.poster_path}` : '',
            backdropUrl: hit.backdrop_path ? `${imgBase.replace('/w500', '/w780')}${hit.backdrop_path}` : ''
          });
        }
        if (candidates.length > 0) {
          return candidates;
        }
      }
    } catch (_e) {
      // TMDB 网络不可达时降级到免 Key 公开源
    }
    return allowPublic ? await TmdbScraper.searchPublicCandidates(kind, trimmed) : [];
  }

  /** 免 Key 公开候选搜索：剧集走 TVMaze，电影走 iTunes Search API（中国区优先，无结果再查全球区）。 */
  private static async searchPublicCandidates(kind: 'movie' | 'tv', query: string): Promise<TmdbCandidate[]> {
    const candidates: TmdbCandidate[] = [];
    try {
      if (kind === 'tv') {
        const url = `https://api.tvmaze.com/search/shows?q=${encodeURIComponent(query)}`;
        const req = new rcp.Request(url, 'GET', { 'accept': 'application/json' });
        req.configuration = { transfer: { timeout: { connectMs: 5000, transferMs: 7000 } } };
        const resp = await TmdbScraper.getSession().fetch(req);
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          const list = JSON.parse(resp.toString() || '[]') as TvMazeSearchWrapper[];
          for (let i = 0; i < list.length && candidates.length < 10; i++) {
            const show = list[i].show;
            if (!show || !show.name) continue;
            const poster = show.image?.original || show.image?.medium || '';
            const cleanSummary = (show.summary || '').replace(/<[^>]+>/g, '').trim();
            const year = show.premiered && show.premiered.length >= 4
              ? (parseInt(show.premiered.substring(0, 4), 10) || 0)
              : 0;
            candidates.push({
              kind: 'tv',
              tmdbId: 0,
              title: show.name,
              originalTitle: show.name,
              year,
              rating: show.rating?.average ? Number(show.rating.average.toFixed(1)) : 0,
              overview: cleanSummary,
              posterUrl: poster,
              backdropUrl: poster
            });
          }
        }
      } else {
        const urls: string[] = [
          `https://itunes.apple.com/search?term=${encodeURIComponent(query)}&media=movie&entity=movie&country=cn&limit=10`,
          `https://itunes.apple.com/search?term=${encodeURIComponent(query)}&media=movie&entity=movie&limit=10`
        ];
        for (let u = 0; u < urls.length && candidates.length === 0; u++) {
          const req = new rcp.Request(urls[u], 'GET', { 'accept': 'application/json' });
          req.configuration = { transfer: { timeout: { connectMs: 5000, transferMs: 7000 } } };
          const resp = await TmdbScraper.getSession().fetch(req);
          if (resp.statusCode < 200 || resp.statusCode >= 300) continue;
          const data = JSON.parse(resp.toString() || '{}') as ItunesSearchResp;
          const results = data.results || [];
          for (let i = 0; i < results.length && candidates.length < 10; i++) {
            const hit = results[i];
            if (!hit.trackName) continue;
            const hiRes = (hit.artworkUrl100 || '').replace('100x100bb', '600x600bb');
            const year = hit.releaseDate && hit.releaseDate.length >= 4
              ? (parseInt(hit.releaseDate.substring(0, 4), 10) || 0)
              : 0;
            candidates.push({
              kind: 'movie',
              tmdbId: 0,
              title: hit.trackName,
              originalTitle: hit.trackName,
              year,
              rating: 0,
              overview: hit.longDescription || hit.shortDescription || '',
              posterUrl: hiRes,
              backdropUrl: hiRes
            });
          }
        }
      }
    } catch (_e) {
      // Ignore network errors and return collected candidates
    }
    if (kind === 'movie' && !candidates.length) {
      const film = await TmdbScraper.lookupFilmSummary(query);
      if (film) candidates.push(film);
    }
    return candidates;
  }

  // iTunes 在部分地区返回空列表时按片名直查，最多再尝试一个带电影消歧义后缀的条目。
  private static async lookupFilmSummary(query: string): Promise<TmdbCandidate | null> {
    const zh = /[\u3400-\u9fff]/.test(query);
    const language = zh ? 'zh' : 'en';
    const title = query.replace(/\s+[(（]?(?:19|20)\d{2}[）)]?$/, '').trim();
    if (!title || title.length > 100 || /[\/\\?#:]/.test(title)) return null;
    for (const suffix of ['', zh ? ' (电影)' : ' (film)']) {
      try {
        const page = encodeURIComponent((title + suffix).replace(/\s+/g, '_'));
        const url = 'https://' + language + '.wikipedia.org/api/rest_v1/page/summary/' + page;
        const req = new rcp.Request(url, 'GET', {
          'accept': 'application/json', 'user-agent': 'PrismPlayer/1.0 (HarmonyOS film metadata lookup)'
        });
        req.configuration = { transfer: { timeout: { connectMs: 4000, transferMs: 6000 } } };
        const resp = await TmdbScraper.getSession().fetch(req);
        if (resp.statusCode === 404) continue;
        if (resp.statusCode !== 200) break;
        const candidate = FilmSummary.candidate(JSON.parse(resp.toString() || '{}') as WikiSummary, title);
        if (candidate) return candidate;
      } catch (_err) {
        break;
      }
    }
    return null;
  }

  /** 把选中的刮削候选应用到条目。 */
  static applyCandidate(item: MediaItem, settings: AppSettings, cand: TmdbCandidate): MediaItem {
    return {
      id: item.id,
      sourceId: item.sourceId,
      sourceType: item.sourceType,
      remotePath: item.remotePath,
      streamUrl: item.streamUrl,
      fileName: item.fileName,
      fileSize: item.fileSize,
      mediaType: item.mediaType,
      seriesKey: item.seriesKey,
      seriesTitle: item.mediaType === 'episode' ? cand.title : item.seriesTitle,
      seasonNo: item.seasonNo,
      episodeNo: item.episodeNo,
      title: item.mediaType === 'episode' ? item.title : cand.title,
      originalTitle: cand.originalTitle || item.originalTitle,
      year: cand.year || item.year,
      overview: cand.overview || item.overview,
      posterUrl: cand.posterUrl || item.posterUrl,
      backdropUrl: cand.backdropUrl || item.backdropUrl,
      rating: cand.rating > 0 ? cand.rating : item.rating,
      qualityTag: item.qualityTag,
      tmdbId: cand.tmdbId || item.tmdbId,
      durationMs: item.durationMs,
      subtitleUrl: item.subtitleUrl,
      subtitleTracks: item.subtitleTracks,
      isFavorite: item.isFavorite,
      scanStamp: item.scanStamp,
      manualMetadata: item.manualMetadata,
      addedAt: item.addedAt
    };
  }

  private static detailCache: Map<string, TmdbDetailCredits> = new Map<string, TmdbDetailCredits>();

  /**
   * 拉取详情页扩展元数据：导演、类型、片长、演职员圆形头像与角色名（带内存缓存）。
   */
  static async fetchDetailCredits(
    settings: AppSettings,
    kind: 'movie' | 'tv',
    tmdbId: number,
    fallbackTitle: string,
    fallbackYear: number
  ): Promise<TmdbDetailCredits | null> {
    if (!settings.tmdbApiKey) return null;
    const cacheKey = `${kind}_${tmdbId > 0 ? tmdbId : fallbackTitle}_${fallbackYear}`;
    const cached = TmdbScraper.detailCache.get(cacheKey);
    if (cached) return cached;

    try {
      let resolvedId = tmdbId;
      if (resolvedId <= 0 && fallbackTitle) {
        const cands = await TmdbScraper.searchCandidates(settings, kind, fallbackTitle, false);
        if (cands.length > 0) {
          const yearHit = fallbackYear > 0 ? cands.find(c => Math.abs(c.year - fallbackYear) <= 1) : undefined;
          resolvedId = (yearHit ? yearHit : cands[0]).tmdbId;
        }
      }
      if (resolvedId <= 0) return null;

      const host = (settings.tmdbApiHost || AppConstants.DEFAULT_TMDB_HOST).replace(/\/+$/, '');
      const imgBase = (settings.tmdbImageBase || AppConstants.DEFAULT_TMDB_IMAGE_BASE).replace(/\/+$/, '');
      const profileBase = imgBase.replace('/w500', '/w185');
      const url = `${host}/${kind}/${resolvedId}?api_key=${encodeURIComponent(settings.tmdbApiKey)}&language=zh-CN&append_to_response=credits`;
      const req = new rcp.Request(url, 'GET', { 'accept': 'application/json' });
      req.configuration = { transfer: { timeout: { connectMs: 6000, transferMs: 8000 } } };
      const resp = await TmdbScraper.getSession().fetch(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;

      const data = JSON.parse(resp.toString() || '{}') as TmdbDetailResp;
      const genres: string[] = [];
      if (data.genres) {
        for (let i = 0; i < data.genres.length && genres.length < 5; i++) {
          if (data.genres[i].name) genres.push(data.genres[i].name!);
        }
      }

      let director = '';
      if (data.credits?.crew) {
        const dirs: string[] = [];
        for (let i = 0; i < data.credits.crew.length && dirs.length < 2; i++) {
          const c = data.credits.crew[i];
          if (c.job === 'Director' && c.name) dirs.push(c.name);
        }
        director = dirs.join(' / ');
      }
      if (!director && data.created_by && data.created_by.length > 0) {
        const creators: string[] = [];
        for (let i = 0; i < data.created_by.length && creators.length < 2; i++) {
          if (data.created_by[i].name) creators.push(data.created_by[i].name!);
        }
        director = creators.join(' / ');
      }

      const cast: CastMember[] = [];
      if (data.credits?.cast) {
        for (let i = 0; i < data.credits.cast.length && cast.length < 14; i++) {
          const m = data.credits.cast[i];
          if (!m.name) continue;
          cast.push({
            name: m.name,
            character: m.character || '',
            profileUrl: m.profile_path ? `${profileBase}${m.profile_path}` : ''
          });
        }
      }

      const runtimeMin = typeof data.runtime === 'number' && data.runtime > 0
        ? data.runtime
        : (data.episode_run_time && data.episode_run_time.length > 0 ? data.episode_run_time[0] : 0);

      const result: TmdbDetailCredits = {
        tmdbId: resolvedId,
        director,
        genres,
        runtimeMin,
        tagline: data.tagline || '',
        overview: data.overview || '',
        cast
      };
      TmdbScraper.detailCache.set(cacheKey, result);
      return result;
    } catch (_e) {
      return null;
    }
  }
}
