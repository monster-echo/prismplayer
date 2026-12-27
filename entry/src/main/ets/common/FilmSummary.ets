import { TmdbCandidate } from './Types';

interface WikiThumbnail {
  source?: string;
}

export interface WikiSummary {
  title?: string;
  type?: string;
  description?: string;
  extract?: string;
  thumbnail?: WikiThumbnail;
}

export class FilmSummary {
  // 只使用影片标题、年份和远端缩略图。不能将小说、人物、消歧义页或剧照误作电影。
  static candidate(summary: WikiSummary, query: string): TmdbCandidate | null {
    const poster = summary.thumbnail?.source || '';
    if (summary.type !== 'standard' || !summary.title ||
      !/^https:\/\/upload\.wikimedia\.org\/wikipedia\/(?:zh|en)\/.+\.(?:jpg|jpeg|png|webp)(?:\?|$)/i.test(poster)) return null;
    const description = summary.description || '';
    const lead = (summary.extract || '').slice(0, 115);
    if (!/(?:\bfilm\b|\bmovie\b|电影|電影)/i.test(description) ||
      /series|novel|character|director|电视剧|電視劇|小说|小說|人物|导演|導演/i.test(description)) return null;
    const year = description.match(/\b(?:19|20)\d{2}\b/) || lead.match(/\b(?:19|20)\d{2}\b/);
    if (!year) return null;
    const title = summary.title.replace(/\s*[(（](?:(?:19|20)\d{2}\s*)?(?:film|电影|電影)[)）]$/i, '');
    const alias = lead.match(/^《([^》]+)》/);
    const localTitle = alias && alias[1] === query ? alias[1] : title;
    return {
      kind: 'movie', tmdbId: 0, title: localTitle, originalTitle: title,
      year: parseInt(year[0], 10), rating: 0, overview: '', posterUrl: poster, backdropUrl: ''
    };
  }
}
