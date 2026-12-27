import { textToSpeech } from '@kit.CoreSpeechKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppConstants } from '../common/Constants';
import { Formatters } from '../common/Formatters';
import prismNative from 'libprismplayer.so';

export interface OnlineSubtitleResult {
  id: string;
  title: string;
  language: string;
  langLabel: string;
  format: string;
  downloadUrl: string;
  sourceName: string;
  /** 精准匹配标记：'哈希精准' | '版本匹配' | 'ID 精准' */
  matchBadge?: string;
  /** 附加提示：'分盘'（2CD 版只覆盖半部）等 */
  note?: string;
}

export interface SubtitleSearchContext {
  /** 用户输入的原始搜索词或默认片名 */
  query: string;
  /** 国际源（SubDL / OpenSubtitles）优先用的 ASCII 英文片名 */
  enQuery?: string;
  /** 中文源（Assrt / Zimuku）优先用的中文片名 */
  cnQuery?: string;
  videoFileName?: string;
  year?: number;
  tmdbId?: number;
  imdbId?: string;
  seasonNo?: number;
  episodeNo?: number;
  streamUrl?: string;
  fileSize?: number;
  authHeader?: string;
}

export interface ReleaseFingerprint {
  year: number;
  source: string;     // 'bluray' | 'web' | 'hdtv' | 'dvd' | ''
  group: string;      // e.g. 'yts', 'rarbg', 'sparks', 'fgt', 'cmct', ...
  resolution: string; // '2160p' | '1080p' | '720p' | ''
}

interface ScoredSubtitle {
  result: OnlineSubtitleResult;
  score: number;
}

interface EpisodeMeta {
  season: number;
  episode: number;
}

interface SubdlSubtitleEntry {
  release_name?: string;
  name?: string;
  lang?: string;
  url?: string;
  subtitlePage?: string;
}

interface SubdlApiResp {
  status?: boolean;
  subtitles?: SubdlSubtitleEntry[];
}

interface OpenSubtitlesFile {
  file_id?: number;
  file_name?: string;
}

interface OpenSubtitlesEntryAttrs {
  subtitle_id?: string;
  release?: string;
  title?: string;
  language?: string;
  ai_translated?: boolean;
  files?: OpenSubtitlesFile[];
}

interface OpenSubtitlesSearchEntry {
  type?: string;
  id?: string;
  attributes?: OpenSubtitlesEntryAttrs;
}

interface OpenSubtitlesSearchResp {
  data?: OpenSubtitlesSearchEntry[];
}

interface OpenSubtitlesDownloadResp {
  link?: string;
  remaining?: number;
}

interface SubtitleSearchCacheEntry {
  results: OnlineSubtitleResult[];
  cachedAt: number;
}

export class SubtitleService {
  private static session: rcp.Session | null = null;
  private static translationCache: Map<string, string> = new Map<string, string>();
  private static searchCache: Map<string, SubtitleSearchCacheEntry> = new Map<string, SubtitleSearchCacheEntry>();
  private static movieHashCache: Map<string, string> = new Map<string, string>();
  private static readonly SEARCH_CACHE_TTL_MS: number = 10 * 60 * 1000;
  private static ttsEngine: textToSpeech.TextToSpeechEngine | null = null;
  private static ttsCreating: boolean = false;
  private static lastSpokenText: string = '';
  private static translationPending: Set<string> = new Set<string>();
  private static translationFailed: Set<string> = new Set<string>();

  private static getSession(): rcp.Session {
    if (!SubtitleService.session) {
      SubtitleService.session = rcp.createSession();
    }
    return SubtitleService.session;
  }

  /**
   * 去除拉丁重音符号（如 Les Misérables -> Les Miserables），避免国际字幕站因重音符返回 0 条。
   */
  static normalizeAsciiQuery(raw: string): string {
    if (!raw) return '';
    return raw
      .normalize('NFD')
      .replace(/[\u0300-\u036f]/g, '')
      .replace(/['’`]/g, '')
      .replace(/\s+/g, ' ')
      .trim();
  }

  /**
   * 计算 OpenSubtitles 64-bit MovieHash（纯函数）：
   * hash = (fileSize + sum_uint64_le(head64KB) + sum_uint64_le(tail64KB)) mod 2^64
   */
  static computeMovieHashFromChunks(head: Uint8Array, tail: Uint8Array, fileSize: number): string {
    if (fileSize < 131072 || head.byteLength < 65536 || tail.byteLength < 65536) return '';
    const MASK = BigInt('0xffffffffffffffff');
    let hash = BigInt(fileSize) & MASK;
    const addChunk = (buf: Uint8Array): void => {
      const view = new DataView(buf.buffer, buf.byteOffset, 65536);
      for (let off = 0; off < 65536; off += 8) {
        const lo = BigInt(view.getUint32(off, true));
        const hi = BigInt(view.getUint32(off + 4, true));
        const val = lo | (hi << BigInt(32));
        hash = (hash + val) & MASK;
      }
    };
    addChunk(head);
    addChunk(tail);
    return hash.toString(16).padStart(16, '0');
  }

  /** 对 HTTP/Plex/WebDAV 流发 2 次 64KB Range GET 计算 MovieHash（带缓存与 2.5s 限时，失败静默降级）。 */
  static async computeHttpMovieHash(streamUrl: string, fileSize: number, authHeader: string = ''): Promise<string> {
    if (!streamUrl || (!streamUrl.startsWith('http://') && !streamUrl.startsWith('https://'))) return '';
    if (!fileSize || fileSize < 131072) return '';
    const cacheKey = `${streamUrl}|${fileSize}`;
    const cached = SubtitleService.movieHashCache.get(cacheKey);
    if (cached !== undefined) return cached;
    const fetchRange = async (start: number, end: number): Promise<Uint8Array | null> => {
      const headers: Record<string, string> = {
        'Range': `bytes=${start}-${end}`,
        'User-Agent': 'PrismPlayer/1.0'
      };
      if (authHeader) headers['Authorization'] = authHeader;
      const req = new rcp.Request(streamUrl, 'GET', headers);
      req.configuration = {
        security: { remoteValidation: 'skip' },
        transfer: { timeout: { connectMs: 1800, transferMs: 2500 } }
      };
      const resp = await SubtitleService.getSession().fetch(req);
      if (resp.statusCode !== 206 && resp.statusCode !== 200) return null;
      const body = resp.body;
      if (!body || body.byteLength < 65536) return null;
      return new Uint8Array(body, 0, 65536);
    };
    try {
      const results = await Promise.all([
        fetchRange(0, 65535),
        fetchRange(fileSize - 65536, fileSize - 1)
      ]);
      if (!results[0] || !results[1]) return '';
      const hash = SubtitleService.computeMovieHashFromChunks(results[0], results[1], fileSize);
      if (hash) SubtitleService.movieHashCache.set(cacheKey, hash);
      return hash;
    } catch (_e) {
      return '';
    }
  }

  /** 从视频文件名或字幕发布名提取版本指纹（年份 / 介质 / 压制组 / 分辨率）。 */
  static extractReleaseFingerprint(name: string): ReleaseFingerprint {
    let raw = name || '';
    try {
      if (raw.indexOf('%') >= 0) raw = decodeURIComponent(raw);
    } catch (_e) {
      // Ignore malformed percent-encoding
    }
    const lower = raw.toLowerCase();

    // 年份：取 1900..2035（避免把 1080/2160/264 当年份）
    let year = 0;
    const yearMatches = lower.match(/(?:^|[^0-9])(19\d{2}|20[0-3]\d)(?:[^0-9]|$)/g);
    if (yearMatches && yearMatches.length > 0) {
      for (let i = yearMatches.length - 1; i >= 0; i--) {
        const dm = yearMatches[i].match(/(19\d{2}|20[0-3]\d)/);
        if (dm) {
          year = parseInt(dm[1], 10);
          break;
        }
      }
    }

    // 片源介质家族
    let source = '';
    if (/(blu[\s._-]?ray|bdrip|brrip|bdremux|remux|\bbd\b)/.test(lower)) {
      source = 'bluray';
    } else if (/(web[\s._-]?dl|web[\s._-]?rip|\bweb\b|amzn|nf\.|dsnp|atvp|hmax)/.test(lower)) {
      source = 'web';
    } else if (/(hdtv|pdtv|dsr)/.test(lower)) {
      source = 'hdtv';
    } else if (/(dvdrip|dvdscr|dvd)/.test(lower)) {
      source = 'dvd';
    }

    // 常见压制组（精确匹配时间轴的关键信号）
    const KNOWN_GROUPS: string[] = [
      'yts', 'yify', 'rarbg', 'sparks', 'fgt', 'evo', 'ntb', 'framestor', 'tigole', 'qxr',
      'cmct', 'wiki', 'chd', 'hdchina', 'frds', 'mteam', 'ctrlhd', 'don', 'amiable',
      'geckos', 'rovers', 'blows', 'megusta', 'flux', 'successfulcrab', 'ntg', 'ion10',
      'galaxyrg', 'psa', 'pahe', 'vxt', 'cinefile', 'epsilon', 'playbd', 'hdc', 'hdwing',
      'beasthd', 'oursbits', 'trollhd', 'shortbrehd', 'epsilon', 'truffler'
    ];
    let group = '';
    for (let i = 0; i < KNOWN_GROUPS.length; i++) {
      const g = KNOWN_GROUPS[i];
      const pat = new RegExp(`(?:^|[^a-z0-9])${g}(?:[^a-z0-9]|$)`);
      if (pat.test(lower)) {
        group = g === 'yify' ? 'yts' : g;
        break;
      }
    }

    // 分辨率
    let resolution = '';
    if (/(2160p|4k|uhd)/.test(lower)) resolution = '2160p';
    else if (/1080p/.test(lower)) resolution = '1080p';
    else if (/720p/.test(lower)) resolution = '720p';

    return { year, source, group, resolution };
  }

  /**
   * 四层精准字幕匹配入口（支持流式渐进返回 + 10 分钟内存缓存 + 5.5s 尾延迟上限）：
   * L1 MovieHash 帧级匹配 -> L2 IMDB/TMDB ID + 年份锁定 -> L3 中英文分源并发 -> L4 版本指纹重排。
   */
  static async searchAllSubtitlesWithContext(
    ctx: SubtitleSearchContext,
    langFilter: string = 'all',
    subdlApiKey: string = '',
    onPartial?: (ranked: OnlineSubtitleResult[]) => void
  ): Promise<OnlineSubtitleResult[]> {
    const cleanQ = (ctx.query || '').trim();
    if (!cleanQ) return [];
    const videoFileName = ctx.videoFileName || '';
    const seasonNo = ctx.seasonNo || 0;
    const episodeNo = ctx.episodeNo || 0;
    const year = ctx.year || SubtitleService.extractReleaseFingerprint(videoFileName).year;
    const tmdbId = ctx.tmdbId || 0;
    const imdbId = (ctx.imdbId || '').trim();

    // L3: 中英文分源关键词 + ASCII 去重音
    const enRaw = (ctx.enQuery && ctx.enQuery.trim()) ? ctx.enQuery.trim() : cleanQ;
    const enQuery = SubtitleService.normalizeAsciiQuery(enRaw) || enRaw;
    const cnBase = (ctx.cnQuery && ctx.cnQuery.trim()) ? ctx.cnQuery.trim() : cleanQ;
    const cnQueryWithYear = (seasonNo <= 0 && year > 0 && cnBase.indexOf(`${year}`) < 0)
      ? `${cnBase} ${year}`
      : cnBase;

    const cacheKey = `${enQuery}|${cnBase}|${year}|${tmdbId}|${imdbId}|${seasonNo}|${episodeNo}|${langFilter}|${videoFileName}`;
    const hit = SubtitleService.searchCache.get(cacheKey);
    if (hit && (Date.now() - hit.cachedAt) < SubtitleService.SEARCH_CACHE_TTL_MS) {
      if (onPartial) onPartial(hit.results);
      return hit.results;
    }

    const merged: OnlineSubtitleResult[] = [];
    const counts: number[] = [0, 0, 0, 0, 0];
    let finished = false;

    const wrapTask = (idx: number, p: Promise<OnlineSubtitleResult[]>): Promise<void> => {
      return p.then((items: OnlineSubtitleResult[]) => {
        counts[idx] = items.length;
        if (items.length > 0) {
          for (let j = 0; j < items.length; j++) merged.push(items[j]);
          if (onPartial && !finished) {
            onPartial(SubtitleService.rankSubtitleResults(merged, videoFileName, enQuery, langFilter, year));
          }
        }
      }).catch(() => {
        counts[idx] = 0;
      });
    };

    const tasks: Array<Promise<void>> = [
      // L1: MovieHash 帧级匹配
      wrapTask(0, (async (): Promise<OnlineSubtitleResult[]> => {
        if (!ctx.streamUrl || !ctx.fileSize || ctx.fileSize < 131072) return [];
        const hash = await SubtitleService.computeHttpMovieHash(ctx.streamUrl, ctx.fileSize, ctx.authHeader || '');
        if (!hash) return [];
        hilog.info(0x0001, 'PrismSub', 'moviehash=%{public}s size=%{public}d', hash, ctx.fileSize);
        return SubtitleService.searchOpenSubtitlesByHash(hash, ctx.fileSize, langFilter);
      })()),
      // L2/L3: SubDL
      wrapTask(1, SubtitleService.searchSubdl(enQuery, langFilter, subdlApiKey, seasonNo, episodeNo, year, tmdbId, imdbId)),
      // L2/L3: OpenSubtitles
      wrapTask(2, SubtitleService.searchOpenSubtitlesProvider(enQuery, langFilter, seasonNo, episodeNo, year, tmdbId, imdbId)),
      // L3: Assrt 中文源（0 命中回退无年份中文名）
      wrapTask(3, (async (): Promise<OnlineSubtitleResult[]> => {
        const primary = await SubtitleService.searchAssrt(cnQueryWithYear, langFilter, seasonNo, episodeNo);
        if (primary.length > 0 || cnQueryWithYear === cnBase) return primary;
        return SubtitleService.searchAssrt(cnBase, langFilter, seasonNo, episodeNo);
      })()),
      // L3: Zimuku 中文源
      wrapTask(4, SubtitleService.searchZimuku(cnBase))
    ];

    // 5.5 秒软上限：只要快源已返回结果，绝不被单个死源拖满 12 秒
    const softDeadline = new Promise<void>((resolve) => {
      setTimeout(() => resolve(), 5500);
    });
    await Promise.race([Promise.all(tasks).then(() => {}), softDeadline]);
    finished = true;

    const finalRanked = SubtitleService.rankSubtitleResults(merged, videoFileName, enQuery, langFilter, year);
    if (finalRanked.length > 0) {
      SubtitleService.searchCache.set(cacheKey, { results: finalRanked, cachedAt: Date.now() });
    }
    hilog.info(
      0x0001,
      'PrismSub',
      'searchCtx en=%{public}s cn=%{public}s yr=%{public}d tmdb=%{public}d imdb=%{public}s hash=%{public}d subdl=%{public}d os=%{public}d assrt=%{public}d zimuku=%{public}d',
      enQuery, cnBase, year, tmdbId, imdbId || 'none',
      counts[0], counts[1], counts[2], counts[3], counts[4]
    );
    return finalRanked;
  }

  /**
   * 强大字幕匹配入口（向后兼容旧签名，内部委托给 4 层精准引擎）。
   */
  static async searchAllSubtitles(
    query: string,
    videoFileName: string = '',
    langFilter: string = 'all',
    subdlApiKey: string = '',
    seasonNo: number = 0,
    episodeNo: number = 0
  ): Promise<OnlineSubtitleResult[]> {
    return SubtitleService.searchAllSubtitlesWithContext({
      query,
      videoFileName,
      seasonNo,
      episodeNo
    }, langFilter, subdlApiKey);
  }

  /** 兼容旧调用方：等价于 searchAllSubtitles。 */
  static async searchOnlineSubtitles(query: string, langFilter: string = 'all'): Promise<OnlineSubtitleResult[]> {
    return SubtitleService.searchAllSubtitles(query, '', langFilter);
  }

  private static subdlLangParam(langFilter: string): string {
    const f = (langFilter || 'all').toLowerCase();
    // 默认「全部语言」优先中英文，避免 20 条配额被波斯语/阿拉伯语/波兰语占满
    if (f === 'all') return '&languages=ZH_BG,ZH,EN';
    // SubDL 中文分 ZH 与 ZH_BG（简体/双语），必须同时传才不漏中文
    if (f === 'zh') return '&languages=ZH_BG,ZH';
    return `&languages=${encodeURIComponent(f.toUpperCase())}`;
  }

  private static openSubtitlesLangParam(langFilter: string): string {
    const f = (langFilter || 'all').toLowerCase();
    if (f === 'all') return '&languages=zh-cn,zh-tw,en';
    if (f === 'zh') return '&languages=zh-cn,zh-tw';
    return `&languages=${encodeURIComponent(f)}`;
  }

  private static async searchOpenSubtitlesByHash(
    movieHash: string,
    fileSize: number,
    langFilter: string
  ): Promise<OnlineSubtitleResult[]> {
    const results: OnlineSubtitleResult[] = [];
    const langParam = SubtitleService.openSubtitlesLangParam(langFilter);
    const url = `https://api.opensubtitles.com/api/v1/subtitles?moviehash=${encodeURIComponent(movieHash)}&moviebytesize=${fileSize}${langParam}&page_size=12`;
    const req = new rcp.Request(url, 'GET', {
      'Api-Key': AppConstants.OPENSUBTITLES_API_KEY,
      'Authorization': `Bearer ${AppConstants.OPENSUBTITLES_USER_TOKEN}`,
      'User-Agent': 'PrismPlayer v1.0',
      'Accept': 'application/json'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 3000, transferMs: 4500 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode < 200 || resp.statusCode >= 300) return results;
    const body = resp.toString() || '';
    if (body.includes('You cannot consume this service')) return results;
    const parsed = JSON.parse(body) as OpenSubtitlesSearchResp;
    const list = parsed.data || [];
    for (let i = 0; i < list.length && results.length < 8; i++) {
      const entry = list[i];
      const attrs = entry.attributes;
      if (!attrs || attrs.ai_translated) continue;
      const files = attrs.files || [];
      const fileId = files.length > 0 ? `${files[0].file_id}` : '';
      if (!fileId) continue;
      const releaseName = attrs.release || attrs.title || `Hash ${movieHash.substring(0, 8)}`;
      const detected = Formatters.detectSubtitleLanguage(`${releaseName} ${attrs.language || ''}`, results.length);
      const ext = (files[0].file_name || releaseName || '').toLowerCase();
      results.push({
        id: `os_hash_${attrs.subtitle_id || fileId}`,
        title: releaseName,
        language: detected.lang,
        langLabel: detected.label,
        format: ext.includes('.ass') ? 'ASS' : 'SRT',
        downloadUrl: `osdl://download?file_id=${fileId}`,
        sourceName: 'OpenSubtitles',
        matchBadge: '哈希精准'
      });
    }
    return results;
  }

  private static async searchSubdl(
    query: string,
    langFilter: string,
    apiKey: string = '',
    seasonNo: number = 0,
    episodeNo: number = 0,
    year: number = 0,
    tmdbId: number = 0,
    imdbId: string = ''
  ): Promise<OnlineSubtitleResult[]> {
    const results: OnlineSubtitleResult[] = [];
    const langParam = SubtitleService.subdlLangParam(langFilter);
    const seParam = seasonNo > 0 && episodeNo > 0 ? `&season_number=${seasonNo}&episode_number=${episodeNo}` : '';
    const typeParam = seasonNo > 0 && episodeNo > 0 ? '&type=tv' : '&type=movie';
    const effectiveKey = apiKey.trim() || AppConstants.SUBDL_API_KEY;
    const keyParam = `&api_key=${encodeURIComponent(effectiveKey)}`;
    const hasExactId = !!imdbId || tmdbId > 0;
    let idOrNameParam = '';
    if (imdbId) {
      idOrNameParam = `imdb_id=${encodeURIComponent(imdbId)}${typeParam}`;
    } else if (tmdbId > 0) {
      idOrNameParam = `tmdb_id=${tmdbId}${typeParam}`;
    } else {
      const yearParam = year > 0 ? `&year=${year}` : '';
      idOrNameParam = `film_name=${encodeURIComponent(query)}${yearParam}${typeParam}`;
    }
    const subdlUrl = `https://api.subdl.com/api/v1/subtitles?${idOrNameParam}${seParam}${langParam}${keyParam}&subs_per_page=20`;
    const req = new rcp.Request(subdlUrl, 'GET', {
      'User-Agent': 'PrismPlayer/1.0',
      'Accept': 'application/json'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 3500, transferMs: 5000 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      return results;
    }
    const parsed = JSON.parse(resp.toString() || '{}') as SubdlApiResp;
    const list = parsed.subtitles || [];
    for (let i = 0; i < list.length && results.length < 12; i++) {
      const s = list[i];
      const rawUrl = s.url || '';
      if (!rawUrl) continue;
      const dlUrl = rawUrl.startsWith('http') ? rawUrl : `https://dl.subdl.com${rawUrl.startsWith('/') ? '' : '/'}${rawUrl}`;
      const name = s.release_name || s.name || query;
      const detected = Formatters.detectSubtitleLanguage(s.lang || name, i);
      const lowerName = name.toLowerCase();
      results.push({
        id: `subdl_${i}_${dlUrl}`,
        title: name,
        language: detected.lang,
        langLabel: detected.label,
        format: SubtitleService.knownFormat(dlUrl) || (lowerName.includes('.ass') ? 'ASS' : ''),
        downloadUrl: dlUrl,
        sourceName: 'SubDL',
        matchBadge: hasExactId ? 'ID 精准' : undefined,
        note: SubtitleService.looksSplitRelease(lowerName)
          ? '分盘'
          : (SubtitleService.seasonPackNote(name, seasonNo, episodeNo) || undefined)
      });
    }
    return results;
  }

  /**
   * OpenSubtitles 官方源：优先使用 imdb_id / tmdb_id 精确锁定，其次英文片名 + 年份。
   */
  private static async searchOpenSubtitlesProvider(
    query: string,
    langFilter: string,
    seasonNo: number = 0,
    episodeNo: number = 0,
    year: number = 0,
    tmdbId: number = 0,
    imdbId: string = ''
  ): Promise<OnlineSubtitleResult[]> {
    const results: OnlineSubtitleResult[] = [];
    const langParam = SubtitleService.openSubtitlesLangParam(langFilter);
    const seParam = seasonNo > 0 && episodeNo > 0 ? `&season_number=${seasonNo}&episode_number=${episodeNo}` : '';
    const hasExactId = !!imdbId || tmdbId > 0;
    let idOrQueryParam = '';
    if (imdbId) {
      const numericImdb = imdbId.replace(/^tt/i, '');
      idOrQueryParam = `imdb_id=${encodeURIComponent(numericImdb)}`;
    } else if (tmdbId > 0) {
      idOrQueryParam = `tmdb_id=${tmdbId}`;
    } else {
      const yearParam = year > 0 ? `&year=${year}` : '';
      idOrQueryParam = `query=${encodeURIComponent(query)}${yearParam}`;
    }
    const url = `https://api.opensubtitles.com/api/v1/subtitles?${idOrQueryParam}${seParam}${langParam}&page_size=20`;
    const req = new rcp.Request(url, 'GET', {
      'Api-Key': AppConstants.OPENSUBTITLES_API_KEY,
      'Authorization': `Bearer ${AppConstants.OPENSUBTITLES_USER_TOKEN}`,
      'User-Agent': 'PrismPlayer v1.0',
      'Accept': 'application/json'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 3000, transferMs: 4500 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      return results;
    }
    const body = resp.toString() || '';
    if (body.includes('You cannot consume this service')) {
      return results;
    }
    const parsed = JSON.parse(body) as OpenSubtitlesSearchResp;
    const list = parsed.data || [];
    for (let i = 0; i < list.length && results.length < 10; i++) {
      const entry = list[i];
      const attrs = entry.attributes;
      if (!attrs || attrs.ai_translated) continue;
      const files = attrs.files || [];
      const fileId = files.length > 0 ? `${files[0].file_id}` : '';
      if (!fileId) continue;
      const releaseName = attrs.release || attrs.title || query;
      const detected = Formatters.detectSubtitleLanguage(`${releaseName} ${attrs.language || ''}`, results.length);
      const ext = (files[0].file_name || releaseName || '').toLowerCase();
      results.push({
        id: `os_${attrs.subtitle_id || fileId}`,
        title: releaseName,
        language: detected.lang,
        langLabel: detected.label,
        format: ext.includes('.ass') ? 'ASS' : 'SRT',
        downloadUrl: `osdl://download?file_id=${fileId}`,
        sourceName: 'OpenSubtitles',
        matchBadge: hasExactId ? 'ID 精准' : undefined
      });
    }
    return results;
  }

  /**
   * Assrt（射手网伪）中文源：搜索页直接给出 /download/{id}/{name}.zip 直链，
   * 支持中文/双语 ASS/SRT，不需要登录或人机验证。
   */
  private static async searchAssrt(
    query: string,
    langFilter: string,
    seasonNo: number = 0,
    episodeNo: number = 0
  ): Promise<OnlineSubtitleResult[]> {
    const results: OnlineSubtitleResult[] = [];
    const seToken = seasonNo > 0 && episodeNo > 0
      ? ` S${('0' + seasonNo).slice(-2)}E${('0' + episodeNo).slice(-2)}`
      : '';
    const url = `https://assrt.net/sub/?searchword=${encodeURIComponent(query + seToken)}`;
    const req = new rcp.Request(url, 'GET', {
      'User-Agent': 'Mozilla/5.0 (Linux; Android 12; HarmonyOS NEXT) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      'Accept': 'text/html,application/xhtml+xml',
      'Accept-Language': 'zh-CN,zh;q=0.9'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 3500, transferMs: 5000 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode < 200 || resp.statusCode >= 300) return results;
    const html = resp.toString() || '';
    const blocks = html.split('class="subitem"');
    for (let i = 1; i < blocks.length && results.length < 12; i++) {
      const block = blocks[i];
      const titleMatch = block.match(/class="introtitle"[^>]*>([\s\S]*?)<\/a>/);
      const dlMatch = block.match(/\/download\/\d+\/[^'"]+/);
      if (!titleMatch || !dlMatch) continue;
      const rawTitle = titleMatch[1].replace(/<[^>]+>/g, '').replace(/&amp;/g, '&').replace(/&quot;/g, '"').trim();
      if (!rawTitle) continue;
      const hasZh = /sublangchs|sublangcht/.test(block);
      const hasEn = /sublangeng/.test(block);
      if (langFilter === 'zh' && !hasZh) continue;
      if (langFilter === 'en' && !hasEn) continue;
      const formatMatch = block.match(/格式：\s*([^<]+)/);
      const formatText = formatMatch ? formatMatch[1].trim().toUpperCase() : rawTitle.toUpperCase();
      const downloadPath = dlMatch[0];
      const idMatch = downloadPath.match(/\/download\/(\d+)\//);
      const lang = hasZh && hasEn ? 'zh-en' : (hasZh ? 'zh' : 'en');
      results.push({
        id: `assrt_${idMatch ? idMatch[1] : results.length}`,
        title: rawTitle,
        language: lang,
        langLabel: lang === 'zh-en' ? '中英双语' : (lang === 'zh' ? '中文' : '英文'),
        format: formatText.includes('ASS') || formatText.includes('SSA') ? 'ASS' : 'SRT',
        downloadUrl: `https://assrt.net${downloadPath}`,
        sourceName: '射手网',
        note: SubtitleService.seasonPackNote(rawTitle, seasonNo, episodeNo) || undefined
      });
    }
    return results;
  }

  /**
   * 字幕库（zimuku）中文源：搜索页 HTML 解析出详情链接（直链下载需两跳，在
   * downloadSubtitleText 内完成）。站点有反爬策略，解析失败时静默降级为空。
   */
  private static async searchZimuku(query: string): Promise<OnlineSubtitleResult[]> {
    const results: OnlineSubtitleResult[] = [];
    const url = `https://so.zimuku.org/search?q=${encodeURIComponent(query)}`;
    const req = new rcp.Request(url, 'GET', {
      'User-Agent': 'Mozilla/5.0 (Linux; Android 12; HarmonyOS NEXT) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      'Accept': 'text/html,application/xhtml+xml',
      'Accept-Language': 'zh-CN,zh;q=0.9'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 2500, transferMs: 3500 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      return results;
    }
    const html = resp.toString() || '';
    const seen = new Set<string>();
    const pattern = /href="(https?:\/\/[^"]*?\/detail\/\d+\.html|\/detail\/\d+\.html)"[^>]*?(?:title="([^"]+)")?/g;
    let m = pattern.exec(html);
    while (m && results.length < 8) {
      const href = m[1];
      const full = href.startsWith('http') ? href : `https://zimuku.org${href}`;
      const title = (m[2] || '').trim();
      if (full && !seen.has(full)) {
        seen.add(full);
        const nameForLang = title || full;
        const detected = Formatters.detectSubtitleLanguage(nameForLang, results.length);
        const lowerName = nameForLang.toLowerCase();
        results.push({
          id: `zmk_${full}`,
          title: title || `字幕库字幕 #${full.substring(full.lastIndexOf('/') + 1)}`,
          language: detected.lang,
          langLabel: detected.label,
          format: lowerName.includes('.ass') ? 'ASS' : 'SRT/ZIP',
          downloadUrl: full,
          sourceName: '字幕库'
        });
      }
      m = pattern.exec(html);
    }
    return results;
  }

  /** 语言筛选：只过滤已知语言；未知语言保留，避免误删。 */
  private static matchesLanguageFilter(language: string, langFilter: string): boolean {
    if (langFilter === 'all') return true;
    const lang = (language || '').toLowerCase();
    if (!lang || lang === 'und' || lang.startsWith('track_')) return true;
    if (lang === langFilter) return true;
    // 双语字幕同时满足中文 / 英文筛选
    if (lang === 'zh-en' && (langFilter === 'zh' || langFilter === 'en')) return true;
    return false;
  }

  /** Parses SxxExx / Sxx.xx / 1x02 / EP02 / 第2集 / 01002 / Season 1 from a result title. */
  private static extractEpisodeMeta(title: string): EpisodeMeta {
    const lower = (title || '').toLowerCase();
    let m = lower.match(/s(\d{1,2})[ ._-]?e(\d{1,3})/);
    if (m) return { season: parseInt(m[1], 10), episode: parseInt(m[2], 10) };
    m = lower.match(/(\d{1,2})x(\d{1,3})/);
    if (m) return { season: parseInt(m[1], 10), episode: parseInt(m[2], 10) };
    m = lower.match(/s(\d{1,2})[ .](\d{1,3})/);
    if (m) return { season: parseInt(m[1], 10), episode: parseInt(m[2], 10) };
    m = lower.match(/第\s*(\d{1,3})\s*[集话]/);
    if (m) return { season: 0, episode: parseInt(m[1], 10) };
    if (/第\s*[一二三四五六七八九十百零\d]+\s*[集话]/.test(lower)) {
      return { season: 0, episode: 999 };
    }
    if (/第\s*[一二三四五六七八九十百零\d]+\s*季/.test(lower)) {
      return { season: 999, episode: 0 };
    }
    m = lower.match(/[._\s-]e(?:p)?(\d{1,3})(?:[._\s-]|$)/);
    if (m) return { season: 0, episode: parseInt(m[1], 10) };
    m = lower.match(/\b0(\d{1,2})(\d{3})\b/);
    if (m) return { season: parseInt(m[1], 10), episode: parseInt(m[2], 10) };
    m = lower.match(/season[ ._-]?(\d{1,2})/);
    if (m) return { season: parseInt(m[1], 10), episode: 0 };
    m = lower.match(/(?:^|[ ._-])s(\d{1,2})(?:[ ._-]|$)/);
    if (m) return { season: parseInt(m[1], 10), episode: 0 };
    return { season: 0, episode: 0 };
  }

  static isExactEpisodeResult(title: string, seasonNo: number, episodeNo: number): boolean {
    if (seasonNo <= 0 || episodeNo <= 0) return false;
    const meta = SubtitleService.extractEpisodeMeta(title);
    return meta.season === seasonNo && meta.episode === episodeNo;
  }

  /**
   * 季集 + 版本指纹感知评分：
   * 哈希精准 (+40) > 季集精确 (+14) > ID 精准 (+12) > 压制组匹配 (+10) > 介质匹配 (+6) > 年份匹配 (+6 / 冲突 -25) > 中文/双语 > ASS。
   */
  static rankSubtitleResults(
    results: OnlineSubtitleResult[],
    videoFileName: string,
    query: string,
    langFilter: string = 'all',
    targetYearOverride: number = 0
  ): OnlineSubtitleResult[] {
    const videoLower = (videoFileName || '').toLowerCase();
    const seMatch = videoLower.match(/s(\d{1,2})[ ._-]?e(\d{1,3})/);
    const targetSeason = seMatch ? parseInt(seMatch[1], 10) : 0;
    const targetEpisode = seMatch ? parseInt(seMatch[2], 10) : 0;
    const videoFp = SubtitleService.extractReleaseFingerprint(videoFileName);
    const targetYear = targetYearOverride > 0 ? targetYearOverride : videoFp.year;
    const qTokens = SubtitleService.normalizeAsciiQuery(query)
      .toLowerCase()
      .split(/[^a-z0-9\u4e00-\u9fa5]+/)
      .filter(t => t.length > 1);

    const candidates = results.filter((r: OnlineSubtitleResult) => {
      if (langFilter !== 'all' && !SubtitleService.matchesLanguageFilter(r.language, langFilter)) return false;
      if (targetSeason > 0) {
        const meta = SubtitleService.extractEpisodeMeta(r.title);
        // Never show an explicitly different season; same-season packs remain as fallback.
        if (meta.season > 0 && meta.season !== targetSeason) return false;
      }
      return true;
    });
    const scored: ScoredSubtitle[] = candidates.map((r: OnlineSubtitleResult): ScoredSubtitle => {
      const n = SubtitleService.normalizeAsciiQuery(r.title).toLowerCase();
      const candFp = SubtitleService.extractReleaseFingerprint(r.title);
      let score = 0;
      let badge = r.matchBadge;

      if (badge === '哈希精准') {
        score += 40;
      } else if (badge === 'ID 精准') {
        score += 12;
      }

      const meta = SubtitleService.extractEpisodeMeta(n);
      if (targetSeason > 0 && targetEpisode > 0) {
        if (meta.season === targetSeason && meta.episode === targetEpisode) score += 14;
        else if (meta.season === targetSeason && meta.episode === 0) score += 3;
        else if (meta.season === targetSeason) score += 1;
      } else if (targetSeason === 0 && (meta.season > 0 || meta.episode > 0)) {
        // 电影搜索遇到明确带季/集的剧集字幕（如「第一季第六集」「S01E06」），重度降权
        score -= 18;
      }

      // L4: 版本指纹比对（压制组 / 片源介质 / 年份 / 分辨率）
      let yearConflict = false;
      if (targetYear > 0 && candFp.year > 0) {
        if (Math.abs(candFp.year - targetYear) <= 1) {
          score += 8;
        } else if (badge !== '哈希精准' && badge !== 'ID 精准') {
          // 明确不同年份（例如 2019 版电影搜出 2012/1934 版）重度降权
          score -= 25;
          yearConflict = true;
        }
      }

      let versionMatched = false;
      if (!yearConflict) {
        if (videoFp.group && candFp.group && videoFp.group === candFp.group) {
          score += 10;
          versionMatched = true;
        }
        if (videoFp.source && candFp.source) {
          if (videoFp.source === candFp.source) {
            score += 6;
            if (videoFp.resolution && candFp.resolution === videoFp.resolution) {
              versionMatched = true;
            }
          } else {
            score -= 3;
          }
        }
        if (videoFp.resolution && candFp.resolution && videoFp.resolution === candFp.resolution) {
          score += 2;
        }
      }

      if (versionMatched && badge !== '哈希精准') {
        badge = '版本匹配';
      }

      if (r.language === 'zh' || r.language === 'zh-en') score += 2;
      else if (r.language === 'en') score += 1;
      if (r.format === 'ASS') score += 1;
      for (let i = 0; i < qTokens.length; i++) {
        if (n.includes(qTokens[i])) score += 0.5;
      }
      const enriched: OnlineSubtitleResult = {
        id: r.id,
        title: r.title,
        language: r.language,
        langLabel: r.langLabel,
        format: r.format,
        downloadUrl: r.downloadUrl,
        sourceName: r.sourceName,
        matchBadge: badge,
        note: r.note
      };
      const item: ScoredSubtitle = { result: enriched, score };
      return item;
    });
    scored.sort((a, b) => b.score - a.score);

    // Prefer exact episode results when they exist; season packs are only a fallback.
    let exact: ScoredSubtitle[] = [];
    if (targetSeason > 0 && targetEpisode > 0) {
      exact = scored.filter((s: ScoredSubtitle) => SubtitleService.isExactEpisodeResult(s.result.title, targetSeason, targetEpisode));
    }
    const finalScored = exact.length > 0 ? exact : scored;

    const out: OnlineSubtitleResult[] = [];
    const seenKey = new Set<string>();
    for (let i = 0; i < finalScored.length; i++) {
      const r = finalScored[i].result;
      const key = `${r.title}|${r.language}`;
      if (seenKey.has(key)) continue;
      seenKey.add(key);
      out.push(r);
    }
    return out;
  }

  /**
   * 下载并返回字幕文本。字幕库来源需要两跳：先抓详情页提取压缩包直链，
   * 下载 ZIP 后解压取第一条 .srt / .ass / .ssa。cacheDir 由调用方传入。
   */
  static async downloadSubtitleText(url: string, cacheDir: string = '', preferred: string = '',
    seasonNo: number = 0, episodeNo: number = 0): Promise<string> {
    const path = (url || '').toLowerCase().split('?')[0];
    if (path.endsWith('.rar')) {
      const bin = await SubtitleService.fetchBinary(url);
      return SubtitleService.extractSubtitleFromArchive(bin, cacheDir, preferred, seasonNo, episodeNo);
    }
    if (path.endsWith('.zip')) {
      hilog.info(0x0001, 'PrismSub', 'download zip %{public}s cache=%{public}s', path, cacheDir ? 'yes' : 'no');
      const bin = await SubtitleService.fetchBinary(url);
      // 扩展名不可信：按文件头判定是 ZIP 还是 RAR
      return SubtitleService.extractSubtitleFromArchive(bin, cacheDir, preferred, seasonNo, episodeNo);
    }
    if (url.startsWith('osdl://')) {
      const fileId = url.substring('osdl://download?file_id='.length);
      return SubtitleService.downloadOpenSubtitles(fileId, cacheDir, preferred);
    }
    if (url.includes('/detail/')) {
      return SubtitleService.downloadZimukuSubtitle(url, cacheDir, preferred);
    }
    const req = new rcp.Request(url, 'GET', {
      'User-Agent': 'PrismPlayer/1.0'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 8000, transferMs: 15000 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode >= 400) {
      throw new Error(`字幕下载失败 (HTTP ${resp.statusCode})`);
    }
    // 直链可能是 UTF-16 的 ASS（射手网常见），必须走字节解码，不能直接 toString()
    const body = resp.body;
    if (body && body.byteLength > 0) {
      return SubtitleService.decodeSubtitleBytes(body, preferred);
    }
    return resp.toString() || '';
  }

  private static async fetchBinary(url: string): Promise<ArrayBuffer> {
    const referer = url.indexOf('assrt.net') >= 0 ? 'https://assrt.net/' : 'https://zimuku.org/';
    const req = new rcp.Request(url, 'GET', {
      'User-Agent': 'Mozilla/5.0 (Linux; Android 12; HarmonyOS NEXT) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      'Referer': referer,
      'Accept': '*/*'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 8000, transferMs: 20000 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode >= 400) {
      throw new Error(`字幕下载失败 (HTTP ${resp.statusCode})`);
    }
    const body = resp.body;
    if (!body) {
      throw new Error('字幕下载内容为空');
    }
    return body;
  }

  private static async downloadOpenSubtitles(fileId: string, cacheDir: string, preferred: string = ''): Promise<string> {
    const req = new rcp.Request(`https://api.opensubtitles.com/api/v1/download?file_id=${encodeURIComponent(fileId)}`, 'GET', {
      'Api-Key': AppConstants.OPENSUBTITLES_API_KEY,
      'Authorization': `Bearer ${AppConstants.OPENSUBTITLES_USER_TOKEN}`,
      'User-Agent': 'PrismPlayer v1.0',
      'Accept': 'application/json'
    });
    req.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 8000, transferMs: 15000 } }
    };
    const resp = await SubtitleService.getSession().fetch(req);
    if (resp.statusCode >= 400) {
      throw new Error(`字幕下载请求失败 (HTTP ${resp.statusCode})`);
    }
    const parsed = JSON.parse(resp.toString() || '{}') as OpenSubtitlesDownloadResp;
    if (!parsed.link) {
      throw new Error('未获取到字幕下载地址，请稍后重试');
    }
    const bin = await SubtitleService.fetchBinary(parsed.link);
    const bytes = new Uint8Array(bin);
    if (bytes.length > 2 && bytes[0] === 0x50 && bytes[1] === 0x4B) {
      return SubtitleService.extractSubtitleFromZip(bin, cacheDir, preferred);
    }
    return SubtitleService.decodeSubtitleBytes(bin, preferred);
  }

  private static async downloadZimukuSubtitle(detailUrl: string, cacheDir: string, preferred: string = ''): Promise<string> {
    const pageReq = new rcp.Request(detailUrl, 'GET', {
      'User-Agent': 'Mozilla/5.0 (Linux; Android 12; HarmonyOS NEXT) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      'Referer': 'https://zimuku.org/',
      'Accept': 'text/html'
    });
    pageReq.configuration = {
      security: { remoteValidation: 'skip' },
      transfer: { timeout: { connectMs: 6000, transferMs: 12000 } }
    };
    const pageResp = await SubtitleService.getSession().fetch(pageReq);
    if (pageResp.statusCode < 200 || pageResp.statusCode >= 300) {
      throw new Error(`字幕详情页获取失败 (HTTP ${pageResp.statusCode})`);
    }
    const html = pageResp.toString() || '';

    // 优先寻找压缩包直链，其次直接的字幕文本链接
    let direct = '';
    const zipMatch = html.match(/href="(https?:\/\/[^"]+?\.(?:zip|rar))"/i);
    if (zipMatch) direct = zipMatch[1];
    if (!direct) {
      const subMatch = html.match(/href="(https?:\/\/[^"]+?\.(?:srt|ass|ssa))"/i);
      if (subMatch) direct = subMatch[1];
    }
    if (!direct) {
      const relMatch = html.match(/href="((?:\/|https?:\/\/)[^"]*?(?:download|dld|\/d\/)[^"]*)"/i);
      if (relMatch) direct = relMatch[1].startsWith('http') ? relMatch[1] : `https://zimuku.org${relMatch[1]}`;
    }
    if (!direct) {
      throw new Error('未在该字幕详情页找到下载直链，可尝试其他字幕');
    }

    const lower = direct.toLowerCase();
    if (lower.endsWith('.srt') || lower.endsWith('.ass') || lower.endsWith('.ssa')) {
      const bin = await SubtitleService.fetchBinary(direct);
      return SubtitleService.decodeSubtitleBytes(bin, preferred);
    }

    // 压缩包：落盘 → 解包（ZIP/RAR 由文件头判定）→ 取第一条字幕文件
    if (!cacheDir) {
      throw new Error('内部缓存目录不可用，无法解压字幕压缩包');
    }
    const bin = await SubtitleService.fetchBinary(direct);
    return SubtitleService.extractSubtitleFromArchive(bin, cacheDir, preferred);
  }

  /**
   * 压缩包落盘解包，取第一条字幕文件文本（优先 ASS 特效字幕）。
   *
   * 按**文件头**判断格式而非扩展名：字幕站常把 RAR 挂成 .zip，反之亦然。
   * RAR 走 vendored UnRAR，ZIP 走系统 zlib。
   */
  private static extractSubtitleFromArchive(bin: ArrayBuffer, cacheDir: string, preferred: string = '',
    seasonNo: number = 0, episodeNo: number = 0): Promise<string> {
    const isRar = SubtitleService.looksLikeRar(bin);
    const stamp = Date.now();
    if (!cacheDir) {
      return Promise.reject(new Error('内部缓存目录不可用，无法解压字幕压缩包'));
    }
    if (isRar) {
      return SubtitleService.extractSubtitleFromRar(bin, cacheDir, preferred, stamp, seasonNo, episodeNo);
    }
    return SubtitleService.extractSubtitleFromZip(bin, cacheDir, preferred, seasonNo, episodeNo);
  }

  /**
   * 整季包的选片打分：S01E02 精确命中 > 「第2集」 > 其他（按体积兜底）。
   * 不认集号时会挑到别的集（教父不需要，绝命律师这种只有整季包的必翻车）。
   */
  private static subtitleFileScore(lowerName: string, seasonNo: number, episodeNo: number): number {
    if (seasonNo > 0 && episodeNo > 0) {
      const se = new RegExp(`s0*${seasonNo}[ ._-]?e0*${episodeNo}([^0-9]|$)`);
      if (se.test(lowerName)) return 3;
      const cn = new RegExp(`第\\s*${episodeNo}\\s*[集话]`);
      if (cn.test(lowerName)) return 2;
    }
    return 1;
  }

  /** RAR 魔数：RAR4 "Rar!\x1a\x07\x00" / RAR5 "Rar!\x1a\x07\x01\x00" */
  private static looksLikeRar(bin: ArrayBuffer): boolean {
    if (!bin || bin.byteLength < 7) return false;
    const b = new Uint8Array(bin, 0, 7);
    return b[0] === 0x52 && b[1] === 0x61 && b[2] === 0x72 && b[3] === 0x21
      && b[4] === 0x1A && b[5] === 0x07;
  }

  private static async extractSubtitleFromRar(bin: ArrayBuffer, cacheDir: string, preferred: string, stamp: number,
    seasonNo: number = 0, episodeNo: number = 0): Promise<string> {
    const rarPath = `${cacheDir}/sub_${stamp}.rar`;
    const destDir = `${cacheDir}/sub_${stamp}_rar`;
    const fh = fs.openSync(rarPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.writeSync(fh.fd, bin);
    fs.closeSync(fh.fd);
    try {
      fs.mkdirSync(destDir, true);
      const res = await prismNative.rarExtractTo(rarPath, destDir);
      if (!res.ok) {
        hilog.error(0x0001, 'PrismSub', 'unrar failed: %{public}s', res.error);
        throw new Error(`RAR 解压失败：${res.error || '未知原因'}`);
      }
      hilog.info(0x0001, 'PrismSub', 'unrar entries=%{public}d', res.names.length);
      let picked = '';
      let pickedSize = -1;
      let pickedScore = 0;
      for (const name of res.names) {
        const n = name.toLowerCase();
        if (n.endsWith('.srt') || n.endsWith('.ass') || n.endsWith('.ssa') || n.endsWith('.smi')) {
          let size = 0;
          try {
            size = fs.statSync(`${destDir}/${name.replace(/\\/g, '/').replace(/^\/+/, '')}`).size;
          } catch (_e) {
            size = 0;
          }
          const score = SubtitleService.subtitleFileScore(n, seasonNo, episodeNo);
          if (score > pickedScore || (score === pickedScore && size > pickedSize)) {
            picked = name;
            pickedSize = size;
            pickedScore = score;
          }
        }
      }
      if (!picked) {
        throw new Error('压缩包内没有可用的字幕文件');
      }
      const rel = picked.replace(/\\/g, '/').replace(/^\/+/, '');
      const subFile = fs.openSync(`${destDir}/${rel}`, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(subFile.fd);
      const buf = new ArrayBuffer(Math.min(stat.size, 8 * 1024 * 1024));
      fs.readSync(subFile.fd, buf);
      fs.closeSync(subFile.fd);
      return SubtitleService.decodeSubtitleBytes(buf, preferred);
    } finally {
      try { fs.unlinkSync(rarPath); } catch (_e) { /* best effort */ }
      try { fs.rmdirSync(destDir); } catch (_e) { /* best effort */ }
    }
  }

  /** ZIP 压缩包落盘解压，取第一条字幕文件文本（优先 ASS 特效字幕）。 */
  private static async extractSubtitleFromZip(bin: ArrayBuffer, cacheDir: string, preferred: string = '',
    seasonNo: number = 0, episodeNo: number = 0): Promise<string> {
    if (!cacheDir) {
      throw new Error('内部缓存目录不可用，无法解压字幕压缩包');
    }
    const stamp = Date.now();
    const zipPath = `${cacheDir}/sub_${stamp}.zip`;
    const destDir = `${cacheDir}/sub_${stamp}_ext`;
    const zipFile = fs.openSync(zipPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.writeSync(zipFile.fd, bin);
    fs.closeSync(zipFile.fd);
    try {
      // zlib.decompressFile requires the destination directory to already exist.
      fs.mkdirSync(destDir, true);
      try {
        await zlib.decompressFile(zipPath, destDir);
      } catch (e) {
        hilog.error(0x0001, 'PrismSub', 'unzip failed: %{public}s', e instanceof Error ? e.message : String(e));
        throw new Error('字幕压缩包解压失败，请换一条结果');
      }
      const names = await fs.listFile(destDir, { recursion: true, listNum: 200 });
      hilog.info(0x0001, 'PrismSub', 'unzip entries=%{public}d', names.length);
      let picked = '';
      let pickedSize = -1;
      let pickedScore = 0;
      let innerRar = '';
      for (let i = 0; i < names.length; i++) {
        const n = names[i].toLowerCase();
        const isSub = n.endsWith('.srt') || n.endsWith('.ass') || n.endsWith('.ssa') || n.endsWith('.smi');
        if (isSub) {
          // 先按集号选片（整季包），同分再取体积最大的（分盘 CD1/CD2）
          let size = 0;
          try {
            const sp = names[i].startsWith('/') ? names[i].substring(1) : names[i];
            size = fs.statSync(`${destDir}/${sp}`).size;
          } catch (_e) {
            size = 0;
          }
          const score = SubtitleService.subtitleFileScore(n, seasonNo, episodeNo);
          if (score > pickedScore || (score === pickedScore && size > pickedSize)) {
            picked = names[i];
            pickedSize = size;
            pickedScore = score;
          }
        } else if (n.endsWith('.rar') && !innerRar) {
          innerRar = names[i];
        }
      }
      if (!picked && innerRar) {
        // 二层包：字幕站常把 RAR 再套一层 ZIP
        const innerPath = innerRar.startsWith('/') ? innerRar.substring(1) : innerRar;
        const innerFile = fs.openSync(`${destDir}/${innerPath}`, fs.OpenMode.READ_ONLY);
        const innerStat = fs.statSync(innerFile.fd);
        const innerBuf = new ArrayBuffer(Math.min(innerStat.size, 32 * 1024 * 1024));
        fs.readSync(innerFile.fd, innerBuf);
        fs.closeSync(innerFile.fd);
        return await SubtitleService.extractSubtitleFromRar(innerBuf, cacheDir, preferred, Date.now(), seasonNo, episodeNo);
      }
      if (!picked) {
        throw new Error('压缩包内没有可用的字幕文件');
      }
      const subPath = picked.startsWith('/') ? picked.substring(1) : picked;
      const subFile = fs.openSync(`${destDir}/${subPath}`, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(subFile.fd);
      const buf = new ArrayBuffer(Math.min(stat.size, 8 * 1024 * 1024));
      fs.readSync(subFile.fd, buf);
      fs.closeSync(subFile.fd);
      return SubtitleService.decodeSubtitleBytes(buf, preferred);
    } finally {
      try { fs.unlinkSync(zipPath); } catch (_e) { /* best effort cleanup */ }
      try { fs.rmdirSync(destDir); } catch (_e) { /* best effort cleanup */ }
    }
  }

  /** 同名整季包：标题里有 Sxx / Season N 但没有 Exx，且季对得上。 */
  private static seasonPackNote(title: string, seasonNo: number, episodeNo: number): string {
    if (seasonNo <= 0 || episodeNo <= 0) return '';
    const lower = (title || '').toLowerCase();
    if (/s\d{1,2}[ ._-]?e\d{1,3}/.test(lower)) return '';
    const m = lower.match(/s(\d{1,2})(?!\d|e)/);
    if (m && parseInt(m[1], 10) === seasonNo) return '整季';
    if (lower.indexOf(`season ${seasonNo}`) >= 0 || lower.indexOf(`第${seasonNo}季`) >= 0) return '整季';
    return '';
  }

  /** 2CD / CD1 / Part1 这类分盘发布名：字幕只覆盖半部片。 */
  private static looksSplitRelease(lowerName: string): boolean {
    return /(^|[^a-z0-9])(2cd|cd[12]|part[\s._-]?[12]|disc[\s._-]?[12])([^a-z0-9]|$)/.test(lowerName);
  }

  /**
   * 包内真实格式缓存：SubDL 只给 zip 名，列表里猜格式会骗人（.smi 被写成 SRT），
   * 而每次搜索都去探包会触发 429 限流。所以只在真正加载成功后记住这条字幕的格式。
   */
  private static formatCache: Map<string, string> = new Map<string, string>();

  static knownFormat(url: string): string {
    return SubtitleService.formatCache.get(url) || '';
  }

  static rememberFormat(url: string, format: string): void {
    const f = (format || '').toUpperCase();
    if (!url || !f || f === 'UNKNOWN') return;
    SubtitleService.formatCache.set(url, f);
  }

  /** Decodes subtitle bytes with explicit encoding or BOM/UTF-8/GBK/Windows-1252 auto-detection. */
  static decodeSubtitleBytes(bin: ArrayBufferLike, preferred: string = ''): string {
    const bytes = new Uint8Array(bin);
    if (bytes.length === 0) return '';

    // BOM 永远优先：带 BOM 的 UTF-8/UTF-16 不能被「首选编码」覆盖，
    // 否则法/德/西字幕（首选 windows-1252）会整片变成 Ã© 这种乱码。
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      const bomUtf8 = SubtitleService.tryDecode(bytes.subarray(3), 'utf-8', false);
      if (bomUtf8 !== null) return bomUtf8.replace(/^\uFEFF/, '');
    }
    if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      const bomLe = SubtitleService.tryDecode(bytes.subarray(2), 'utf-16le', false);
      if (bomLe !== null) return bomLe.replace(/^\uFEFF/, '');
    }
    if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      const bomBe = SubtitleService.tryDecode(bytes.subarray(2), 'utf-16be', false);
      if (bomBe !== null) return bomBe.replace(/^\uFEFF/, '');
    }

    const pref = (preferred || '').trim().toLowerCase();
    if (pref && pref !== 'auto') {
      if (pref === 'utf-8' || pref === 'utf8') {
        const sliced = (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF)
          ? bytes.subarray(3)
          : bytes;
        const decoded = SubtitleService.tryDecode(sliced, 'utf-8', false);
        if (decoded !== null) return decoded.replace(/^\uFEFF/, '');
      } else if (pref === 'gbk' || pref === 'gb18030' || pref === 'big5' || pref === 'shift-jis' || pref === 'shift_jis' || pref === 'sjis') {
        const enc = (pref === 'shift_jis' || pref === 'sjis') ? 'shift-jis' : pref;
        const decoded = SubtitleService.tryDecode(bytes, enc, false);
        if (decoded !== null) return decoded.replace(/^\uFEFF/, '');
        if (enc === 'gbk') {
          const fallback = SubtitleService.tryDecode(bytes, 'gb18030', false);
          if (fallback !== null) return fallback.replace(/^\uFEFF/, '');
        }
      } else if (pref === 'windows-1252' || pref === 'iso-8859-1') {
        // 首选 windows-1252 只是兜底：能按 UTF-8 严格解码时优先 UTF-8。
        const asUtf8 = SubtitleService.tryDecode(bytes, 'utf-8', true);
        if (asUtf8 !== null && asUtf8.indexOf('\uFFFD') < 0) return asUtf8.replace(/^\uFEFF/, '');
        const win = SubtitleService.decodeWindows1252(bytes);
        if (win) return win;
      } else {
        const decoded = SubtitleService.tryDecode(bytes, pref, false);
        if (decoded !== null) return decoded.replace(/^\uFEFF/, '');
      }
    }

    if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      const le = SubtitleService.tryDecode(bytes.subarray(2), 'utf-16le', false);
      if (le !== null) return le;
    }
    if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      const be = SubtitleService.tryDecode(bytes.subarray(2), 'utf-16be', false);
      if (be !== null) return be;
    }
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      const bomUtf8 = SubtitleService.tryDecode(bytes.subarray(3), 'utf-8', false);
      if (bomUtf8 !== null) return bomUtf8.replace(/^\uFEFF/, '');
    }

    const utf8 = SubtitleService.tryDecode(bytes, 'utf-8', true);
    if (utf8 !== null && utf8.indexOf('\uFFFD') < 0) {
      return utf8.replace(/^\uFEFF/, '');
    }

    const gb = SubtitleService.tryDecode(bytes, 'gb18030', true);
    const win = SubtitleService.decodeWindows1252(bytes);
    if (gb !== null) {
      const cjk = SubtitleService.countCjk(gb);
      const latinWords = SubtitleService.countLatinWords(gb);
      // Chinese subtitles are CJK-dominant; a Spanish file misread as GBK keeps many Latin words.
      if (cjk >= 20 && cjk > latinWords * 2) return gb;
    }
    if (win) return win;
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      out += String.fromCharCode(bytes[i]);
    }
    return out;
  }

  private static tryDecode(bytes: Uint8Array, encoding: string, fatal: boolean): string | null {
    if (bytes.length === 0) return '';
    try {
      const res = util.TextDecoder.create(encoding, { fatal: fatal }).decodeToString(bytes);
      if (res && res.length > 0) return res;
    } catch (_e) {
      // Fall through to pure decoders when @kit.ArkTS TextDecoder is unavailable in local host tests
    }
    const lower = encoding.toLowerCase();
    if (lower === 'utf-16le' || lower === 'utf-16be') {
      const isLe = lower === 'utf-16le';
      let out = '';
      for (let i = 0; i + 1 < bytes.length; i += 2) {
        const unit = isLe ? (bytes[i] | (bytes[i + 1] << 8)) : ((bytes[i] << 8) | bytes[i + 1]);
        out += String.fromCharCode(unit);
      }
      return out;
    }
    if (lower === 'utf-8' || lower === 'utf8') {
      return SubtitleService.decodeUtf8Pure(bytes, fatal);
    }
    return null;
  }

  private static decodeUtf8Pure(bytes: Uint8Array, fatal: boolean): string | null {
    let out = '';
    let i = 0;
    while (i < bytes.length) {
      const b0 = bytes[i];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
        i++;
      } else if ((b0 & 0xE0) === 0xC0 && i + 1 < bytes.length && (bytes[i + 1] & 0xC0) === 0x80) {
        const cp = ((b0 & 0x1F) << 6) | (bytes[i + 1] & 0x3F);
        if (cp < 0x80) {
          if (fatal) return null;
          out += '\uFFFD';
        } else {
          out += String.fromCharCode(cp);
        }
        i += 2;
      } else if ((b0 & 0xF0) === 0xE0 && i + 2 < bytes.length &&
        (bytes[i + 1] & 0xC0) === 0x80 && (bytes[i + 2] & 0xC0) === 0x80) {
        const cp = ((b0 & 0x0F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F);
        out += String.fromCharCode(cp);
        i += 3;
      } else if ((b0 & 0xF8) === 0xF0 && i + 3 < bytes.length &&
        (bytes[i + 1] & 0xC0) === 0x80 && (bytes[i + 2] & 0xC0) === 0x80 && (bytes[i + 3] & 0xC0) === 0x80) {
        let cp = ((b0 & 0x07) << 18) | ((bytes[i + 1] & 0x3F) << 12) |
          ((bytes[i + 2] & 0x3F) << 6) | (bytes[i + 3] & 0x3F);
        cp -= 0x10000;
        out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
        i += 4;
      } else {
        if (fatal) return null;
        out += '\uFFFD';
        i++;
      }
    }
    return out;
  }

  private static decodeWindows1252(bytes: Uint8Array): string {
    const decoded = SubtitleService.tryDecode(bytes, 'windows-1252', false);
    if (decoded !== null) return decoded;
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      out += String.fromCharCode(bytes[i]);
    }
    return out;
  }

  private static countCjk(text: string): number {
    const matches = text.match(/[\u4e00-\u9fff\u3400-\u4dbf]/g);
    return matches ? matches.length : 0;
  }

  private static countLatinWords(text: string): number {
    const matches = text.match(/[A-Za-z\u00C0-\u024F]{2,}/g);
    return matches ? matches.length : 0;
  }

  /**
   * Translates a foreign subtitle cue to Simplified Chinese with in-memory caching.
   * Skips text that already contains Chinese characters.
   */
  static requestTranslation(text: string): void {
    const clean = (text || '').trim();
    if (!clean || SubtitleService.translationCache.has(clean) || SubtitleService.translationPending.has(clean) || SubtitleService.translationFailed.has(clean)) return;
    SubtitleService.translationPending.add(clean);
    SubtitleService.translateToChinese(clean)
      .then((out: string) => {
        if (out === clean && !/[\u4e00-\u9fff]/.test(clean)) {
          SubtitleService.translationFailed.add(clean);
        }
      })
      .finally(() => { SubtitleService.translationPending.delete(clean); });
  }

  static async translateToChinese(text: string): Promise<string> {
    const clean = (text || '').trim();
    if (!clean) return '';
    if (/[\u4e00-\u9fff]/.test(clean)) {
      return clean;
    }
    const cached = SubtitleService.translationCache.get(clean);
    if (cached !== undefined) {
      return cached;
    }

    try {
      const apiUrl = `https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=zh-CN&dt=t&q=${encodeURIComponent(clean)}`;
      const req = new rcp.Request(apiUrl, 'GET', {
        'User-Agent': 'Mozilla/5.0'
      });
      req.configuration = {
        security: { remoteValidation: 'skip' },
        transfer: { timeout: { connectMs: 4000, transferMs: 6000 } }
      };
      const resp = await SubtitleService.getSession().fetch(req);
      if (resp.statusCode === 200) {
        const body = resp.toString() || '';
        const arr = JSON.parse(body) as Object[];
        if (Array.isArray(arr) && Array.isArray(arr[0])) {
          const segs = arr[0] as Object[];
          let out = '';
          for (let i = 0; i < segs.length; i++) {
            const seg = segs[i] as string[];
            if (Array.isArray(seg) && typeof seg[0] === 'string') {
              out += seg[0];
            }
          }
          if (out) {
            SubtitleService.translationCache.set(clean, out);
            return out;
          }
        }
      } else {
        hilog.warn(0x0001, 'PrismSub', 'translate http %{public}d', resp.statusCode);
      }
    } catch (e) {
      hilog.warn(0x0001, 'PrismSub', 'translate failed: %{public}s', e instanceof Error ? e.message : String(e));
    }
    return clean;
  }

  static getCachedTranslation(text: string): string {
    return SubtitleService.translationCache.get((text || '').trim()) || '';
  }

  /** Uses HarmonyOS @kit.CoreSpeechKit native TTS engine to read translated subtitles aloud. */
  static async speakSubtitle(text: string): Promise<void> {
    const clean = (text || '').trim();
    if (!clean || clean === SubtitleService.lastSpokenText) return;
    SubtitleService.lastSpokenText = clean;

    try {
      if (!SubtitleService.ttsEngine && !SubtitleService.ttsCreating) {
        SubtitleService.ttsCreating = true;
        const offlineParams: textToSpeech.CreateEngineParams = {
          language: 'zh-CN',
          person: 0,
          online: 0,
          extraParams: { 'style': 'interaction-broadcast', 'locate': 'CN', 'name': 'PrismTTS' }
        };
        try {
          SubtitleService.ttsEngine = await textToSpeech.createEngine(offlineParams);
        } catch (_offlineError) {
          const onlineParams: textToSpeech.CreateEngineParams = {
            language: 'zh-CN',
            person: 0,
            online: 1,
            extraParams: { 'style': 'interaction-broadcast', 'locate': 'CN', 'name': 'PrismTTS' }
          };
          SubtitleService.ttsEngine = await textToSpeech.createEngine(onlineParams);
        }
        SubtitleService.ttsCreating = false;
      }
      if (SubtitleService.ttsEngine) {
        const speakParams: textToSpeech.SpeakParams = {
          requestId: `tts_${Date.now()}`,
          extraParams: {
            'speed': 1.15,
            'volume': 1.0,
            'pitch': 1.0,
            'languageContext': 'zh-CN',
            'audioType': 'pcm'
          }
        };
        SubtitleService.ttsEngine.speak(clean, speakParams);
      }
    } catch (e) {
      SubtitleService.ttsCreating = false;
      hilog.warn(0x0001, 'PrismSub', 'tts failed: %{public}s', e instanceof Error ? e.message : String(e));
    }
  }

  static stopSpeaking(): void {
    SubtitleService.lastSpokenText = '';
    try {
      if (SubtitleService.ttsEngine) {
        SubtitleService.ttsEngine.stop();
      }
    } catch (_e) {
      // Ignore
    }
  }
}
