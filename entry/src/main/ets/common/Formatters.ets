import { AppConstants } from './Constants';
import { DecodeRoutingDecision, MediaItem, ParsedFilenameInfo, ParsedTrackInfo, RemoteFileEntry, SubtitleTrackOption } from './Types';

export class Formatters {
  static formatDuration(ms: number): string {
    if (!ms || ms < 0 || !isFinite(ms)) {
      return '00:00';
    }
    const totalSec = Math.floor(ms / 1000);
    const hours = Math.floor(totalSec / 3600);
    const mins = Math.floor((totalSec % 3600) / 60);
    const secs = totalSec % 60;
    const mm = mins < 10 ? `0${mins}` : `${mins}`;
    const ss = secs < 10 ? `0${secs}` : `${secs}`;
    if (hours > 0) {
      const hh = hours < 10 ? `0${hours}` : `${hours}`;
      return `${hh}:${mm}:${ss}`;
    }
    return `${mm}:${ss}`;
  }

  static formatBytes(bytes: number): string {
    if (!bytes || bytes <= 0) {
      return '0 B';
    }
    const units: string[] = ['B', 'KB', 'MB', 'GB', 'TB'];
    let value = bytes;
    let idx = 0;
    while (value >= 1024 && idx < units.length - 1) {
      value /= 1024;
      idx++;
    }
    return idx === 0 ? `${Math.round(value)} B` : `${value.toFixed(idx >= 3 ? 2 : 1)} ${units[idx]}`;
  }

  static formatRelativeTime(timestampMs: number): string {
    if (!timestampMs) return '';
    const diff = Date.now() - timestampMs;
    if (diff < 60000) return '刚刚';
    if (diff < 3600000) return `${Math.floor(diff / 60000)} 分钟前`;
    if (diff < 86400000) return `${Math.floor(diff / 3600000)} 小时前`;
    const days = Math.floor(diff / 86400000);
    if (days < 30) return `${days} 天前`;
    const d = new Date(timestampMs);
    return `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`;
  }

  static hasExtension(fileName: string, exts: string[]): boolean {
    const lower = fileName.toLowerCase();
    for (let i = 0; i < exts.length; i++) {
      if (lower.endsWith(exts[i])) {
        return true;
      }
    }
    return false;
  }

  static isVideoFile(fileName: string): boolean {
    return Formatters.hasExtension(fileName, AppConstants.VIDEO_EXTENSIONS);
  }

  static isAudioFile(fileName: string): boolean {
    return Formatters.hasExtension(fileName, AppConstants.AUDIO_EXTENSIONS);
  }

  static isImageFile(fileName: string): boolean {
    return Formatters.hasExtension(fileName, AppConstants.IMAGE_EXTENSIONS);
  }

  /** 目录名里这些片段只说明「这是本机/网盘根路径」，不能当歌手或专辑名。 */
  private static readonly GENERIC_DIR_SEGMENTS: string[] = [
    'music', '音乐', 'audio', '音频', 'download', 'downloads', '下载', '本地', 'local',
    'storage', 'emulated', 'sdcard', 'docs', 'data', 'mnt', 'users', 'currentuser',
    'volume', 'volumes', 'shared', 'public', 'media', '0', '1'
  ];

  private static dirSegments(pathOrDir: string): string[] {
    let p = (pathOrDir || '').split('?')[0].split('#')[0];
    const schemeIdx = p.indexOf('://');
    if (schemeIdx >= 0) p = p.substring(schemeIdx + 3);
    const raw = p.split('/');
    const out: string[] = [];
    for (let i = 0; i < raw.length; i++) {
      const seg = raw[i].trim();
      if (seg.length === 0 || seg === '.' || seg === '..') continue;
      out.push(seg);
    }
    return out;
  }

  /**
   * 音频文件名 / 目录 → 曲名、歌手、专辑、曲序。
   *
   * 媒体内嵌标签优先（调用方覆盖），这里只做兜底推断：
   *   `Music/周杰伦/范特西/01 以父之名.flac` → 周杰伦 / 范特西 / 01
   *   `Artist - Title.mp3`                   → Artist / Title
   */
  static parseTrackInfo(fileName: string, pathOrDir: string = ''): ParsedTrackInfo {
    const base = Formatters.stripExtension(fileName || '').trim();
    let rest = base;
    let trackNo = 0;
    const numMatch = base.match(/^(\d{1,3})[\s._\-]+(.+)$/);
    if (numMatch) {
      trackNo = parseInt(numMatch[1], 10);
      rest = numMatch[2].trim();
    }

    let artist = '';
    let title = rest;
    const dashParts = rest.split(/\s+[-–—]\s+/);
    if (dashParts.length >= 2 && dashParts[0].trim().length > 0 && dashParts[0].trim().length <= 40) {
      artist = dashParts[0].trim();
      title = dashParts.slice(1).join(' - ').trim();
    }

    const dirs = Formatters.dirSegments(pathOrDir);
    const meaningful: string[] = [];
    for (let i = dirs.length - 1; i >= 0 && meaningful.length < 2; i--) {
      const seg = dirs[i];
      if (Formatters.GENERIC_DIR_SEGMENTS.indexOf(seg.toLowerCase()) >= 0) continue;
      if (/^\d+$/.test(seg)) continue;
      meaningful.push(seg);
    }
    const album = meaningful.length > 0 ? meaningful[0] : '';
    const folderArtist = meaningful.length > 1 ? meaningful[1] : '';

    if (!artist) artist = folderArtist;
    if (!title) title = base;
    return { title, artist, album, trackNo };
  }


  /**
   * 同目录 sidecar 字幕匹配。
   *
   * 旧规则只认「字幕名以完整视频名开头」，真实的字幕文件常常叫
   * `Friends.S01E01.chs.srt` 或 `老友记.S01E01.ass`，跟 x265/PSA 这类长片名对不上，
   * 结果本地字幕永远挂不上去，只能去在线搜一个版本不对的。这里补上 SxxEyy / 第N集
   * 的集号匹配；同集命中时优先中文字幕，再按完整片名命中排前。
   */
  private static episodeKey(name: string): string {
    const lower = (name || '').toLowerCase();
    let m = lower.match(/s(\d{1,2})[\s._-]*e(\d{1,3})/);
    if (m) return `s${parseInt(m[1], 10)}e${parseInt(m[2], 10)}`;
    m = lower.match(/(?:^|[^0-9])(\d{1,2})x(\d{1,3})(?![0-9])/);
    if (m) return `s${parseInt(m[1], 10)}e${parseInt(m[2], 10)}`;
    m = lower.match(/(?:第\s*)?(\d{1,3})\s*集/);
    if (m) return `e${parseInt(m[1], 10)}`;
    m = lower.match(/\bep?(\d{1,3})\b/);
    if (m) return `e${parseInt(m[1], 10)}`;
    return '';
  }

  static subtitleFolder(name: string): boolean {
    return /^(subs?|subtitles?|字幕|中文字幕|字幕文件)$/i.test(name.trim());
  }

  // Pair only adjacent IDX/SUB files from the same directory listing. Preserve original URLs and case.
  static pairVobSub(entries: RemoteFileEntry[]): void {
    const binary = new Map<string, string>();
    for (const entry of entries) {
      if (!entry.isDirectory && /\.sub$/i.test(entry.name) && entry.size > 0) {
        binary.set(entry.name.slice(0, -4).toLowerCase(), entry.fullUrl);
      }
    }
    for (const entry of entries) {
      if (entry.isDirectory || !/\.idx$/i.test(entry.name) || entry.size <= 0) continue;
      const url = binary.get(entry.name.slice(0, -4).toLowerCase());
      if (url) {
        entry.isSubtitle = true;
        entry.pairedUrl = url;
      }
    }
  }

  private static isLanguageName(stem: string): boolean {
    const language = stem.replace(/[\s._-]*(?:\(sdh\)|\[sdh\])/gi, '')
      .replace(/(?:[ ._-]+(?:simplified|traditional|sdh|forced|cc|[a-z]{2,3})){1,3}$/i, '');
    const codes = ['en', 'eng', 'zh', 'chi', 'zho', 'chs', 'cht', 'zh-cn', 'zh-tw', 'zh-hans', 'zh-hant',
      'fr', 'fra', 'fre', 'de', 'deu', 'ger', 'es', 'spa', 'ja', 'jpn', 'ko', 'kor', 'ita', 'dut', 'nld',
      'gre', 'por', 'rus', 'ru', 'swe', 'ara', '中文', '简中', '繁中', '中英双语', '简体中文', '繁体中文', '英文'];
    const names = ['english', 'chinese', 'french', 'german', 'spanish', 'japanese', 'korean', 'italian',
      'dutch', 'arabic', 'portuguese', 'brazilian portuguese', 'european spanish', 'croatian', 'czech',
      'danish', 'finnish', 'greek', 'hebrew', 'hungarian', 'indonesian', 'malay', 'norwegian bokmal',
      'polish', 'romanian', 'russian', 'swedish', 'thai', 'turkish', 'ukrainian', 'vietnamese'];
    return codes.includes(language) || names.includes(language);
  }

  private static feature(name: string): boolean {
    return !/(^|[ ._-])(sample|trailer|bonus|preview|featurette|预告片?|花絮)([ ._-]|$)/i.test(name);
  }

  static matchSidecarSubtitles(entries: RemoteFileEntry[], videoName: string): SubtitleTrackOption[] {
    const baseLower = Formatters.stripExtension(videoName).toLowerCase().replace(/[._ ]+$/, '');
    if (!baseLower) return [];
    const normBase = baseLower.replace(/\s+/g, '');
    const videoEpisode = Formatters.episodeKey(videoName);
    // A bare language name is safe only with one unambiguous feature, never for a sample.
    const videos = entries.filter(e => e.isVideo && !e.isDirectory && Formatters.feature(e.name));
    const single = videos.length === 1 && videos[0].name.toLowerCase() === videoName.toLowerCase();
    const matched: SubtitleTrackOption[] = [];
    const score: number[] = [];
    for (let sIdx = 0; sIdx < entries.length; sIdx++) {
      const se = entries[sIdx];
      if (!se.isSubtitle) continue;
      const subBase = Formatters.stripExtension(se.name).toLowerCase();
      const subNorm = subBase.replace(/\s+/g, '');
      const exact = subBase === baseLower
        || subBase.startsWith(baseLower + '.') || subBase.startsWith(baseLower + '_') || subBase.startsWith(baseLower + ' ')
        || (normBase.length > 0 && (subNorm === normBase || subNorm.startsWith(normBase + '.')));
      const sameEpisode = !!videoEpisode && Formatters.episodeKey(se.name) === videoEpisode;
      const languageOnly = single && Formatters.isLanguageName(subBase);
      if (!exact && !sameEpisode && !languageOnly) continue;
      if (!exact && sameEpisode) {
        // Do not cross-attach unrelated shows sharing the same episode number.
        const prefix = (title: string): string => title.toLowerCase()
          .split(/s\d{1,2}[\s._-]*e\d{1,3}|\d{1,2}x\d{1,3}|第\s*\d+\s*集|\bep?\d+\b/)[0].replace(/[\s._-]/g, '');
        const left = prefix(baseLower);
        const right = prefix(subBase);
        if (left && right && left !== right) continue;
      }
      const assist = /(?:^|[\s._(\[-])(sdh|cc|forced)(?=$|[\s._)\]-])/i.test(subBase);
      const detected = Formatters.detectSubtitleLanguage(se.name, matched.length);
      matched.push({
        lang: detected.lang,
        label: (detected.lang.startsWith('track_') ? se.name : detected.label) +
          (assist ? (/forced/i.test(subBase) ? ' · 强制' : ' · SDH') : ''),
        url: se.fullUrl,
        pairedUrl: se.pairedUrl,
        format: se.name.substring(se.name.lastIndexOf('.') + 1).toLowerCase()
      });
      const langRank = detected.lang === 'zh-en' ? 0 : (detected.lang === 'zh' ? 1 : (detected.lang === 'en' ? 2 : 3));
      // 语言优先于片名精确度：中文「集号命中」也要排到英文「完整片名命中」前面
      score.push(langRank * 10 + (exact ? 0 : (sameEpisode ? 1 : 2)) +
        (assist ? 5 : 0) + (detected.label === '繁体中文' ? 1 : 0));
    }
    // 先按「中文 > 英文 > 未知」重排；同语言内，完整片名命中排在集号命中前。
    const order: number[] = [];
    for (let i = 0; i < matched.length; i++) order.push(i);
    order.sort((a: number, b: number) => score[a] - score[b]);
    const sorted: SubtitleTrackOption[] = [];
    for (let i = 0; i < order.length; i++) sorted.push(matched[order[i]]);
    return sorted;
  }

  static isSubtitleFile(fileName: string): boolean {
    return Formatters.hasExtension(fileName, AppConstants.SUBTITLE_EXTENSIONS);
  }

  static stripExtension(fileName: string): string {
    const dot = fileName.lastIndexOf('.');
    return dot > 0 ? fileName.substring(0, dot) : fileName;
  }

  static encodeBase64Utf8(input: string): string {
    const bytes: number[] = [];
    for (let i = 0; i < input.length; i++) {
      const code = input.charCodeAt(i);
      if (code < 0x80) {
        bytes.push(code);
      } else if (code < 0x800) {
        bytes.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
      } else if (code < 0xd800 || code >= 0xe000) {
        bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
      } else {
        i++;
        const cp = 0x10000 + (((code & 0x3ff) << 10) | (input.charCodeAt(i) & 0x3ff));
        bytes.push(
          0xf0 | (cp >> 18),
          0x80 | ((cp >> 12) & 0x3f),
          0x80 | ((cp >> 6) & 0x3f),
          0x80 | (cp & 0x3f)
        );
      }
    }
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    let out = '';
    for (let i = 0; i < bytes.length; i += 3) {
      const b0 = bytes[i];
      const hasB1 = i + 1 < bytes.length;
      const hasB2 = i + 2 < bytes.length;
      const b1 = hasB1 ? bytes[i + 1] : 0;
      const b2 = hasB2 ? bytes[i + 2] : 0;
      const triple = (b0 << 16) | (b1 << 8) | b2;
      out += chars.charAt((triple >> 18) & 0x3f);
      out += chars.charAt((triple >> 12) & 0x3f);
      out += hasB1 ? chars.charAt((triple >> 6) & 0x3f) : '=';
      out += hasB2 ? chars.charAt(triple & 0x3f) : '=';
    }
    return out;
  }

  static buildBasicAuthHeader(username: string, password: string): string {
    if (!username && !password) {
      return '';
    }
    return `Basic ${Formatters.encodeBase64Utf8(`${username}:${password}`)}`;
  }

  static parseMediaFilename(fileName: string): ParsedFilenameInfo {
    const base = Formatters.stripExtension(fileName);
    const upper = base.toUpperCase();

    // Detect quality tags
    const tags: string[] = [];
    if (upper.includes('2160P') || upper.includes('4K') || upper.includes('UHD')) {
      tags.push('4K');
    } else if (upper.includes('1080P')) {
      tags.push('1080P');
    } else if (upper.includes('720P')) {
      tags.push('720P');
    }
    if (upper.includes('DV') || upper.includes('DOLBY') || upper.includes('DOVI')) {
      tags.push('Dolby');
    } else if (upper.includes('HDR')) {
      tags.push('HDR');
    }
    if (upper.includes('X265') || upper.includes('H265') || upper.includes('HEVC')) {
      tags.push('HEVC');
    } else if (upper.includes('AV1')) {
      tags.push('AV1');
    }
    const qualityTag = tags.length > 0 ? tags.join(' · ') : 'HD';

    // Detect S01E02 / 1x02 / EP02 / 第02集
    let mediaType: 'movie' | 'episode' = 'movie';
    let seasonNo = 1;
    let episodeNo = 0;
    let cutIndex = base.length;

    const seMatch = base.match(/[._\s\-\[]S(\d{1,2})[._\s]?E(\d{1,3})/i);
    if (seMatch && seMatch.index !== undefined) {
      mediaType = 'episode';
      seasonNo = parseInt(seMatch[1], 10);
      episodeNo = parseInt(seMatch[2], 10);
      cutIndex = Math.min(cutIndex, seMatch.index);
    } else {
      const epMatch = base.match(/[._\s\-\[](?:EP|E)(\d{1,3})(?:[._\s\-\]]|$)/i);
      const cnEpMatch = base.match(/第(\d{1,3})[集话]/);
      if (epMatch && epMatch.index !== undefined) {
        mediaType = 'episode';
        episodeNo = parseInt(epMatch[1], 10);
        cutIndex = Math.min(cutIndex, epMatch.index);
      } else if (cnEpMatch && cnEpMatch.index !== undefined) {
        mediaType = 'episode';
        episodeNo = parseInt(cnEpMatch[1], 10);
        cutIndex = Math.min(cutIndex, cnEpMatch.index);
      }
    }

    // Detect release year (1920..2035)
    let year = 0;
    const yearMatch = base.match(/[\.\s\(\[_]((?:19|20)\d{2})(?:[\.\s\)\]_]|$)/);
    if (yearMatch && yearMatch.index !== undefined) {
      const parsedYear = parseInt(yearMatch[1], 10);
      if (parsedYear >= 1920 && parsedYear <= 2035) {
        year = parsedYear;
        cutIndex = Math.min(cutIndex, yearMatch.index);
      }
    }

    // Also cut at resolution tokens if year was missing
    const resMatch = base.match(/[\.\s\[_](2160p|1080p|720p|4K|BluRay|WEB-DL|WEBRip|REMUX|x264|x265|HEVC)/i);
    if (resMatch && resMatch.index !== undefined) {
      cutIndex = Math.min(cutIndex, resMatch.index);
    }

    let rawTitle = base.substring(0, cutIndex);
    rawTitle = rawTitle.replace(/[\._]+/g, ' ').replace(/\[[^\]]*\]/g, ' ').trim();
    if (!rawTitle) {
      rawTitle = base.replace(/[\._]+/g, ' ').trim();
    }

    return {
      cleanTitle: rawTitle,
      year,
      mediaType,
      seasonNo,
      episodeNo,
      qualityTag
    };
  }

  /** Converts raw network, WebDAV, or decoder error details into warm, actionable user-facing copy. */
  static toFriendlyError(raw: string, isRemotePlayback: boolean = false): string {
    const lower = (raw || '').toLowerCase();
    if (lower.includes('授权已失效')) {
      return '本机文件夹授权已失效，请在片源管理里重新选择。';
    }
    if (lower.includes('401') || lower.includes('403') || lower.includes('unauth') ||
        lower.includes('signaturedoesnotmatch') || lower.includes('invalidaccesskeyid') || lower.includes('accessdenied') ||
        lower.includes('logon_failure') || lower.includes('无权访问') || lower.includes('token 无效')) {
      return '鉴权未通过验证（账号、Token 或 S3 Key 无效），请前往「片源管理」核对凭据后重试。';
    }
    if (lower.includes('youtube') || lower.includes('signaturecipher') || lower.includes('sign in to confirm') || lower.includes('piped') || lower.includes('invidious')) {
      return raw.length < 120 ? raw : 'YouTube 视频流解析受限，请在片源设置填写 Invidious / Piped 镜像服务地址后重试。';
    }
    if (lower.includes('404') || lower.includes('not found') || lower.includes('no such') || lower.includes('不存在')) {
      return '未在服务器找到该视频或文件夹，可能已被移动或重命名，请刷新列表后再试。';
    }
    if (lower.includes('ssl') || lower.includes('tls') || lower.includes('cert')) {
      return '安全证书校验未通过，建议在片源编辑页开启“信任局域网自签名 HTTPS 证书”。';
    }
    if (lower.includes('timeout') || lower.includes('timed out') || lower.includes('超时')) {
      return '服务器响应时间较长，请检查当前网络状态或稍后重试。';
    }
    if (
      lower.includes('connect') ||
      lower.includes('refused') ||
      lower.includes('unreachable') ||
      lower.includes('network') ||
      lower.includes('无法连接') ||
      (isRemotePlayback && lower.includes('-10000'))
    ) {
      return '暂时未能连上片源服务器，请确认 NAS 或网盘服务已开启，且与当前设备网络互通。';
    }
    if (lower.includes('-10000') || lower.includes('unsupport') || lower.includes('codec') || lower.includes('decode')) {
      return '当前解码方式暂不兼容此视频格式，建议切换解码引擎或检查影片文件是否完整。';
    }
    return '加载内容时遇到一点小问题，请检查网络连接或稍后重试。';
  }

  /**
   * 解码引擎预路由：'native_hw'（OH_AVPlayer，走系统硬解）或 'ffmpeg_sw'（@ohos.ijkplayer，软解）。
   *
   * 判定按三条件递进，任一不满足就直连软解，避免打开后再闪一下切引擎：
   *   1. 封装是否在 hardwareSupportedFormats 白名单（mp4/mkv/ts/mov/m3u8/webm…）
   *   2. 是否命中系统不支持的内嵌音轨（DTS/TrueHD/AC3）或编码（XviD/DivX）
   *   3. 设备是否真的具备该编码的硬解器（deviceHw 由 CodecCapability 提供）
   */
  static selectDecodeEngine(
    item: MediaItem,
    preferHardwareDecode: boolean,
    hardwareSupportedFormats?: string[],
    codecMime?: string,
    deviceHw?: (mime: string) => boolean
  ): DecodeRoutingDecision {
    if (!preferHardwareDecode) {
      return {
        engine: 'ffmpeg_sw',
        matchedFormat: 'manual_sw',
        reason: '已设置为全局优先 FFmpeg 软解'
      };
    }

    const supported = (hardwareSupportedFormats && hardwareSupportedFormats.length > 0)
      ? hardwareSupportedFormats.map(f => f.toLowerCase())
      : AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS;

    const hasFmt = (fmt: string): boolean => {
      const target = fmt.toLowerCase();
      for (let i = 0; i < supported.length; i++) {
        if (supported[i] === target) return true;
      }
      return false;
    };

    const rawName = (item.fileName || item.remotePath || item.streamUrl || '').toLowerCase();
    const rawTitle = `${item.title || ''} ${item.qualityTag || ''} ${rawName}`.toLowerCase();

    // 1. Check explicit software-only audio/video codec tokens in release filename
    if (!hasFmt('dts') && (
      rawTitle.includes('dts') ||
      rawTitle.includes('truehd') ||
      rawTitle.includes('atmos') ||
      rawTitle.includes('eac3') ||
      rawTitle.includes('ddp5') ||
      rawTitle.includes('ac3')
    )) {
      return {
        engine: 'ffmpeg_sw',
        matchedFormat: 'dts',
        reason: '检测到多声道音轨 (DTS/AC3/TrueHD)，直连 FFmpeg 软解'
      };
    }

    if (!hasFmt('avi') && (rawTitle.includes('xvid') || rawTitle.includes('divx') || rawName.endsWith('.avi'))) {
      return {
        engine: 'ffmpeg_sw',
        matchedFormat: 'avi',
        reason: 'AVI / XviD 编码不在硬解列表，直连 FFmpeg 软解'
      };
    }

    if (!hasFmt('av1') && (rawTitle.includes('av1') || rawTitle.includes('vp9')) &&
      !(deviceHw && codecMime && deviceHw(codecMime))) {
      return {
        engine: 'ffmpeg_sw',
        matchedFormat: 'av1',
        reason: 'AV1 / VP9 编码不在硬解列表，直连 FFmpeg 软解'
      };
    }

    // 2. Extract container extension from fileName / remotePath / streamUrl
    const cleanPath = rawName.split('?')[0].split('#')[0];
    const dot = cleanPath.lastIndexOf('.');
    let ext = dot >= 0 ? cleanPath.substring(dot + 1) : '';
    if (ext === 'm4v') ext = 'mp4';
    if (ext === 'ts' || ext === 'm2ts') ext = 'm3u8';
    if (ext === 'flv' || ext === 'mpg' || ext === 'mpeg') ext = 'rmvb';

    // Network streams without file extensions (Douyin / YouTube / Plex part stream) default to MP4/HLS
    if (!ext || ext.length > 5 || cleanPath.includes('/play/') || cleanPath.includes('part.mp4')) {
      ext = 'mp4';
    }

    if (hasFmt(ext)) {
      // 条件 3：设备确实具备该编码的硬解器；没有就直连软解，别等 AVPlayer 打开后再报错切引擎
      if (codecMime && deviceHw && !deviceHw(codecMime)) {
        return {
          engine: 'ffmpeg_sw',
          matchedFormat: ext,
          reason: `本机无 ${codecMime} 硬解器，直连 FFmpeg 软解`
        };
      }
      const codecNote = codecMime ? ` / ${codecMime} 已确认硬解` : '';
      return {
        engine: 'native_hw',
        matchedFormat: ext,
        reason: `格式 (${ext.toUpperCase()}) 命中硬解白名单${codecNote}`
      };
    }

    return {
      engine: 'ffmpeg_sw',
      matchedFormat: ext,
      reason: `封装 (${ext.toUpperCase()}) 未列入硬解白名单，直连 FFmpeg 软解`
    };
  }

  /** Maps a subtitle filename or ISO language tag into a normalized { lang, label } pair. */
  static detectSubtitleLanguage(nameOrLang: string, fallbackIdx: number = 0): SubtitleTrackOption {
    const lower = (nameOrLang || '').toLowerCase();
    const dotParts = lower.replace(/\.[^.]+$/, '').split(/[._\-\s]+/);
    const lastToken = dotParts.length > 0 ? dotParts[dotParts.length - 1] : lower;
    const matchToken = (tokens: string[]): boolean => {
      for (let i = 0; i < tokens.length; i++) {
        if (lastToken === tokens[i] || lower.includes(`.${tokens[i]}.`) || lower === tokens[i]) return true;
      }
      return false;
    };

    // SubDL 的语言字段是英文名（chinese bg code / big_5_code / korean ...），先按名字识别，
    // 否则标签会直接显示原始字符串。
    const hasWord = (w: string): boolean => lower.indexOf(w) >= 0;
    if (hasWord('chinese') || hasWord('big5') || hasWord('big_5') || hasWord('big-5')) {
      const traditional = hasWord('traditional') || hasWord('big5') || hasWord('big_5') || hasWord('big-5') || hasWord('cht');
      return { lang: 'zh', label: traditional ? '繁体中文' : '中文', url: '' };
    }
    if (/中英双语|中英双字|(?:chs|cht|zh)[._-](?:en|eng)\b/i.test(lower)) {
      return { lang: 'zh-en', label: '中英双语', url: '' };
    }
    if (/简体中文|繁体中文|(?:^|[._-])zh[._-](?:hans|hant|tw|cn)\b/.test(lower)) {
      return { lang: 'zh', label: /繁体|hant|[._-]tw\b/.test(lower) ? '繁体中文' : '中文', url: '' };
    }
    if (matchToken(['zh', 'zho', 'chi', 'chs', 'cht', 'cn', 'sc', 'tc', '中文', '简中', '繁中', '简体', '繁体'])) {
      return { lang: 'zh', label: lower.includes('cht') || lower.includes('tc') || lower.includes('繁') ? '繁体中文' : '中文', url: '' };
    }
    if (matchToken(['en', 'eng', 'english', '英文', '英语'])) {
      return { lang: 'en', label: '英文', url: '' };
    }
    if (matchToken(['fr', 'fra', 'fre', 'french', '法文', '法语'])) {
      return { lang: 'fr', label: '法文', url: '' };
    }
    if (matchToken(['ja', 'jpn', 'jp', 'japanese', '日文', '日语'])) {
      return { lang: 'ja', label: '日文', url: '' };
    }
    if (matchToken(['ko', 'kor', 'kr', 'korean', '韩文', '韩语'])) {
      return { lang: 'ko', label: '韩文', url: '' };
    }
    if (matchToken(['es', 'spa', 'spanish', '西班牙语'])) {
      return { lang: 'es', label: '西班牙语', url: '' };
    }
    if (matchToken(['de', 'deu', 'ger', 'german', '德文', '德语'])) {
      return { lang: 'de', label: '德语', url: '' };
    }
    if (matchToken(['ru', 'rus', 'russian', '俄语'])) {
      return { lang: 'ru', label: '俄语', url: '' };
    }
    return {
      lang: `track_${fallbackIdx + 1}`,
      label: nameOrLang && nameOrLang.length <= 16 ? nameOrLang : `外挂字幕 ${fallbackIdx + 1}`,
      url: ''
    };
  }
}
