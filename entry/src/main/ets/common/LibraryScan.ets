import { MediaItem, RemoteFileEntry, TmdbCandidate } from './Types';

export class LibraryScan {
  static skipDirectory(name: string): boolean {
    return /^(?:@eadir|@recycle|#recycle|\$recycle\.bin|\.@__thumb|\.trash(?:-\d+)?|\.thumbnails|__macosx|samples?|trailers?|extras|featurettes|花絮|预告片|样片)$/i.test(name);
  }

  static skipFile(entry: RemoteFileEntry): boolean {
    if (entry.sizeKnown && entry.size === 0) return true;
    if (!entry.isVideo) return false;
    return LibraryScan.extraName(entry.name);
  }

  // 旧版扫描已收录的花絮只从影库列表收起。收藏、手动匹配和主动打开的文件保留。
  static legacyExtra(item: MediaItem): boolean {
    if (item.scanStamp || item.isFavorite || item.manualMetadata || item.mediaType === 'track' ||
      !['webdav', 'smb', 'alist', 's3'].includes(item.sourceType)) return false;
    return LibraryScan.extraName(item.fileName) ||
      item.remotePath.split('/').slice(0, -1).some(part => LibraryScan.skipDirectory(part));
  }

  private static extraName(name: string): boolean {
    const stem = name.replace(/\.[^.]+$/, '');
    return /(?:^|[ ._-])(?:sample|trailer|teaser|featurette|花絮|预告片?|样片)(?:[ ._-]?\d{1,2})?$/i.test(stem) ||
      /^sample[-_].+(?:19\d\d|20\d\d|1080p|2160p|720p)/i.test(stem) ||
      /(?:^|[ ._-])(?:trailer|teaser|预告片)[ ._-]+(?:720p|1080p|2160p|4k)$/i.test(stem);
  }

  static signature(entry: RemoteFileEntry): string {
    return JSON.stringify([entry.name, entry.size.toString(), entry.lastModified || '']);
  }

  // 只保存目录侧文件的版本摘要。与顺序无关，字幕 URL 变化也会触发重新配对。
  static sidecarStamp(entries: RemoteFileEntry[]): string {
    const parts: string[] = [];
    for (const entry of entries) {
      if (entry.isDirectory) continue;
      if (entry.isSubtitle || /\.(?:jpe?g|png|webp)$/i.test(entry.name)) {
        parts.push(LibraryScan.signature(entry) + (entry.isSubtitle ? entry.fullUrl : ''));
      }
    }
    const data = parts.sort().join('|');
    let hash = 0;
    for (let i = 0; i < data.length; i++) hash = (hash * 31 + data.charCodeAt(i)) | 0;
    return data.length.toString() + ':' + hash.toString();
  }

  static retain(item: MediaItem, old: MediaItem): void {
    item.addedAt = old.addedAt;
    item.isFavorite = old.isFavorite;
    item.manualMetadata = old.manualMetadata;
    if (!item.durationMs && item.fileSize === old.fileSize) item.durationMs = old.durationMs;
    if (old.manualMetadata) {
      item.title = old.title;
      item.seriesKey = old.seriesKey;
      item.seriesTitle = old.seriesTitle;
      item.year = old.year;
      item.originalTitle = old.originalTitle;
      item.overview = old.overview;
      item.rating = old.rating;
      item.tmdbId = old.tmdbId;
      item.posterUrl = old.posterUrl;
      item.backdropUrl = old.backdropUrl;
    } else if (!old.tmdbId || !item.tmdbId || old.tmdbId === item.tmdbId) {
      item.posterUrl = item.posterUrl || old.posterUrl;
      item.backdropUrl = item.backdropUrl || old.backdropUrl;
      item.overview = item.overview || old.overview;
      item.rating = item.rating || old.rating;
      item.originalTitle = item.originalTitle || old.originalTitle;
      item.tmdbId = item.tmdbId || old.tmdbId;
    }
  }

  static query(item: MediaItem): string {
    if (LibraryScan.legacyExtra(item) || LibraryScan.extraName(item.fileName) || item.manualMetadata || item.posterUrl || item.mediaType === 'track' ||
      !['webdav', 'smb', 'alist', 's3'].includes(item.sourceType)) return '';
    const tv = item.mediaType === 'episode';
    if (tv ? !item.episodeNo : !item.year) return '';
    const title = (tv ? item.seriesTitle : item.title).trim();
    if (!title || title.length > 80 || !/[a-zA-Z\u3400-\u9fff]/.test(title) ||
      /[\/\\@?#=:]|^(?:img|vid|dsc|pxl|mvimg|mmexport|wx_camera|screenrecord|录屏|微信视频)[ _.-]*\d/i.test(title)) return '';
    return title;
  }

  private static normalized(title: string): string {
    return title.toLowerCase().replace(/[\s.,_·'’\-，。:：!！?？]/g, '');
  }

  static match(item: MediaItem, hits: TmdbCandidate[]): TmdbCandidate | null {
    const title = LibraryScan.normalized(LibraryScan.query(item));
    if (!title) return null;
    let chosen: TmdbCandidate | null = null;
    for (const hit of hits) {
      if (hit.kind !== (item.mediaType === 'episode' ? 'tv' : 'movie')) continue;
      if (item.year && hit.year !== item.year) continue;
      if (item.tmdbId && hit.tmdbId && hit.tmdbId !== item.tmdbId) continue;
      if (LibraryScan.normalized(hit.title) !== title && LibraryScan.normalized(hit.originalTitle) !== title) continue;
      if (chosen) return null;
      chosen = hit;
    }
    return chosen && chosen.posterUrl ? chosen : null;
  }
}
