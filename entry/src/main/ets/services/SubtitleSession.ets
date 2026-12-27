import { SmbClient } from './SmbClient';
import { WebDavClient } from './WebDavClient';
import { SubtitleAnchor, SubtitleCalibration, SubtitleTransform } from '../common/SubtitleCalibration';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  BitmapSubtitleDisplay,
  ExternalSubtitleTrack,
  MediaItem,
  MediaSource,
  PlayerTrackItem,
  SubtitleChoice,
  SubtitleCue,
  SubtitleEncoding,
  SubtitleLanguageMode,
  SubtitleStyleValues,
  SubtitleTrackOption,
  SUBTITLE_SEARCH_LANGUAGES
} from '../common/Types';
import { Formatters } from '../common/Formatters';
import { AppStore } from './AppStore';
import { BurnSubDetector } from './BurnSubDetector';
import { PlexClient } from './PlexClient';
import { RemoteSourceClient } from './RemoteSourceClient';
import { SubtitleEngine } from './SubtitleEngine';
import { OnlineSubtitleResult, SubtitleSearchContext, SubtitleService } from './SubtitleService';
import { BitmapSidecar } from './BitmapSidecar';
import { SubtitleStore } from './SubtitleStore';

/**
 * Player-owned capabilities the subtitle session cannot implement itself.
 * Registered by PlayerPage on attach, cleared on detach.
 */
export class SubtitleSessionHost {
  isLocalPlayback: () => boolean = () => false;
  captureSubtitleTime: () => number = () => 0;
  getPlaybackDurationMs: () => number = () => 0;
  getCacheDir: () => string = () => '';
  /** 持久区目录（context.filesDir）：用户选定的字幕正文写这里，清缓存不会删。 */
  getFilesDir: () => string = () => '';
  applyEmbeddedTrack: (index: number) => boolean = (_index: number) => false;
  clearEmbeddedTrack: (index: number) => void = (_index: number) => {};
  openSup: (file: string, current: () => boolean) => Promise<boolean> =
    async (_file: string, _current: () => boolean): Promise<boolean> => false;
  closeSup: () => void = () => {};
  syncBitmap: () => void = () => {};
  syncWatchProgress: () => void = () => {};
}

/**
 * Single source of truth for everything subtitle-related in the current playback session.
 *
 * The player owns decoding and rendering; the subtitle screens (hub / tracks / style / sync /
 * online / assist / mask) all read and mutate this one object. This keeps each subtitle screen
 * focused on one responsibility without duplicating state or persistence logic.
 */
@ObservedV2
export class SubtitleSession {
  private static instance: SubtitleSession | null = null;

  static getInstance(): SubtitleSession {
    if (!SubtitleSession.instance) {
      SubtitleSession.instance = new SubtitleSession();
    }
    return SubtitleSession.instance;
  }

  private store: AppStore = AppStore.getInstance();
  private host: SubtitleSessionHost | null = null;
  private mediaSource: MediaSource | undefined = undefined;
  /** 上次为这个条目选定的字幕记录；有它时启动优先恢复，sidecar 只作备选。 */
  private persistedChoice: SubtitleChoice | null = null;
  private persistedTrackId: string = '';
  // Superseded bitmap files remain selectable until this playback ends.
  private sidecarText: Map<string, string> = new Map<string, string>();
  private retiredBitmaps: string[] = [];
  @Trace moreSidecars: SubtitleTrackOption[] = [];
  private selectionVersion: number = 0;
  private activeSupId: string = '';
  @Trace loadingSupId: string = '';
  @Trace subtitleError: string = '';
  @Trace folderChoices: SubtitleTrackOption[] = [];
  @Trace loadingFolder: boolean = false;

  @Trace active: boolean = false;
  @Trace mediaItem: MediaItem | null = null;
  @Trace enabled: boolean = true;
  @Trace externalTracks: ExternalSubtitleTrack[] = [];
  @Trace enabledTrackIds: string[] = [];
  @Trace primaryTrackId: string = '';
  @Trace secondaryTrackId: string = '';
  @Trace secondaryFontFp: number = 17;
  @Trace primaryColorHex: string = '#FFFFFF';
  @Trace secondaryColorHex: string = '#FFD700';
  @Trace activeBitmapCue: BitmapSubtitleDisplay | null = null;
  @Trace secondaryCues: SubtitleCue[] = [];
  @Trace embeddedTracks: PlayerTrackItem[] = [];
  @Trace embeddedSupported: boolean = true;
  @Trace selectedEmbeddedTrack: number = -1;
  @Trace delayMs: number = 0;
  @Trace fontFp: number = 20;
  @Trace languageMode: SubtitleLanguageMode = 'all';
  @Trace bgEnabled: boolean = true;
  @Trace bgOpacityPercent: number = 35;
  @Trace verticalOffsetVp: number = 0;
  @Trace translateEnabled: boolean = false;
  @Trace ttsEnabled: boolean = false;
  @Trace onlineQuery: string = '';
  @Trace languageFilter: string = 'all';
  @Trace onlineSearching: boolean = false;
  @Trace autoMatching: boolean = false;
  @Trace onlineResults: OnlineSubtitleResult[] = [];
  @Trace onlineSearched: boolean = false;
  @Trace onlineFuzzyFallback: boolean = false;
  @Trace maskEnabled: boolean = false;
  @Trace maskYTop: number = 0.78;
  @Trace maskYBottom: number = 0.96;
  @Trace maskConfigured: boolean = false;
  @Trace detectingMask: boolean = false;
  @Trace currentCueText: string = '';

  // ---------------------------------------------------------------------------
  // Session lifecycle
  // ---------------------------------------------------------------------------

  attach(
    host: SubtitleSessionHost,
    item: MediaItem,
    source: MediaSource | undefined,
    engineSupportsEmbedded: boolean,
    delayOverride?: number,
    embeddedTrackOverride?: number
  ): void {
    // Router.replaceUrl may attach a new page before the outgoing one detaches.
    // Tools follow the active page, but each player retains its own session.
    SubtitleSession.instance = this;
    this.resetRuntime();
    this.host = host;
    this.mediaItem = item;
    this.mediaSource = source;
    this.active = true;
    this.embeddedSupported = engineSupportsEmbedded;
    this.onlineQuery = this.buildMediaSearchQuery();
    // 后台静默预热 Plex 外部 ID（imdb/tmdb），打开字幕面板时 0ms 直接命中缓存
    if (item.sourceType === 'plex' && source) {
      PlexClient.fetchExternalIds(source, item).catch(() => {});
    }

    const s = this.store.settings;
    this.fontFp = s.subtitleFontSizeFp;
    this.languageMode = s.subtitleLanguageMode;
    this.bgEnabled = s.subtitleBgEnabled;
    this.bgOpacityPercent = s.subtitleBgOpacityPercent;
    this.verticalOffsetVp = s.subtitleVerticalOffsetVp;

    const hist = this.store.getHistoryForItem(item.id);
    this.delayMs = 0;
    if (delayOverride !== undefined && delayOverride !== 0) {
      this.delayMs = delayOverride;
    } else if (hist && !hist.finished && hist.subtitleDelayMs !== 0) {
      this.delayMs = hist.subtitleDelayMs;
    }
    this.selectedEmbeddedTrack = embeddedTrackOverride !== undefined
      ? embeddedTrackOverride
      : (hist && !hist.finished ? hist.subtitleTrackIndex : -1);
    if (hist && hist.maskEnabled >= 0) {
      this.maskConfigured = true;
      this.maskEnabled = hist.maskEnabled === 1;
      if (hist.maskYTop >= 0 && hist.maskYTop < 1 && hist.maskYBottom > hist.maskYTop && hist.maskYBottom <= 1) {
        this.maskYTop = hist.maskYTop;
        this.maskYBottom = hist.maskYBottom;
      }
    } else {
      this.maskEnabled = s.burnSubMaskDefault;
    }

    this.loadInitialTracks();
  }

  detach(): void {
    this.active = false;
    this.resetRuntime();
    this.host = null;
    this.mediaItem = null;
    this.mediaSource = undefined;
  }

  private resetRuntime(): void {
    const filesDir = this.host?.getFilesDir() || '';
    for (const file of this.retiredBitmaps) {
      if (file !== this.persistedChoice?.file) SubtitleStore.remove(filesDir, file);
    }
    this.retiredBitmaps = [];
    this.sidecarText.clear();
    this.clearCapture();
    this.syncHint = '';
    this.moreSidecars = [];
    this.selectionVersion++;
    this.activeSupId = '';
    this.loadingSupId = '';
    this.subtitleError = '';
    this.folderChoices = [];
    this.loadingFolder = false;
    this.enabled = true;
    this.externalTracks = [];
    this.enabledTrackIds = [];
    this.primaryTrackId = '';
    this.secondaryTrackId = '';
    this.activeBitmapCue = null;
    this.secondaryCues = [];
    this.embeddedTracks = [];
    this.selectedEmbeddedTrack = -1;
    this.delayMs = 0;
    this.translateEnabled = false;
    this.ttsEnabled = false;
    this.onlineResults = [];
    this.onlineSearched = false;
    this.onlineFuzzyFallback = false;
    this.onlineSearching = false;
    this.autoMatching = false;
    this.maskEnabled = false;
    this.maskConfigured = false;
    this.maskYTop = 0.78;
    this.maskYBottom = 0.96;
    this.detectingMask = false;
    this.currentCueText = '';
    this.persistedChoice = null;
    this.persistedTrackId = '';
    if (SubtitleSession.instance === this) SubtitleService.stopSpeaking();
  }

  // ---------------------------------------------------------------------------
  // Track loading / management
  // ---------------------------------------------------------------------------

  // Keep binary reads separate from metadata requests. The BOM may be UTF-16 on disc releases.
  private async readSubtitle(url: string): Promise<string> {
    const source = this.mediaSource;
    if (!source) return RemoteSourceClient.fetchText(url);
    let bytes: ArrayBuffer;
    const limit = 8 * 1024 * 1024;
    if (source.type === 'smb') {
      bytes = await SmbClient.fetchBytes(url, source, limit + 1);
    } else if (source.type === 'webdav' || source.type === 'alist') {
      const base = source.baseUrl.match(/^https?:\/\/[^/]+/i);
      const origin = url.match(/^https?:\/\/[^/]+/i);
      if (!base || !origin || base[0].toLowerCase() !== origin[0].toLowerCase()) throw new Error('字幕来源不一致');
      bytes = await WebDavClient.fetchBytes(url, source);
    } else if (source.type === 'local') {
      const file = await fs.open(url, fs.OpenMode.READ_ONLY);
      try {
        const length = (await fs.stat(file.fd)).size;
        if (length <= 0 || length > limit) throw new Error('字幕文件大小无效');
        bytes = new ArrayBuffer(length);
        if (await fs.read(file.fd, bytes) !== length) throw new Error('字幕读取不完整');
      } finally { await fs.close(file); }
    } else {
      return RemoteSourceClient.fetchText(url, source);
    }
    if (bytes.byteLength > limit) throw new Error('字幕文件过大');
    return SubtitleService.decodeSubtitleBytes(bytes);
  }

  private rememberPrimary(): void {
    if (this.enabledTrackIds.length !== 1) return;
    const track = this.syncTrack();
    if (!track || track.id === this.persistedTrackId) return;
    const text = this.sidecarText.get(track.id);
    if (text) this.persistTrack(track, text, 'sidecar');
  }

  private async loadInitialTracks(): Promise<void> {
    const item = this.mediaItem;
    if (!item) return;

    // 上次选定的外挂字幕优先：正文在 filesDir，重启后直接读回，不重新搜索也不重新下载。
    const initialSelection = this.selectionVersion;
    await this.restorePersistedChoice();
    if (this.mediaItem !== item) return;

    // Older library entries may not carry sidecar subtitle metadata yet: probe lazily and write back.
    const type = this.mediaSource?.type;
    const forcePlexProbe = type === 'plex' || ((type === 'smb' || type === 'webdav' || type === 'local' ||
      type === 'alist'));
    if (forcePlexProbe || !(item.subtitleTracks && item.subtitleTracks.length > 0)) {
      const probed = await this.store.probeSubtitlesForItem(item, this.mediaSource, forcePlexProbe);
      if (probed.length > 0) {
        item.subtitleTracks = probed;
      }
    }
    if (this.mediaItem !== item) return;

    if (item.subtitleTracks && item.subtitleTracks.length > 0) {
      // Plex 一部剧集可能挂十几条内嵌字幕（绝命律师 S06 有 25 条），中文要排在前面先加载，
      // 否则默认永远选到英文，用户看到的就是「没有中文字幕」。
      const rankLang = (lang: string): number => lang === 'zh' ? 0 : (lang === 'zh-en' ? 1 : (lang === 'en' ? 2 : 3));
      const tracks = item.subtitleTracks.slice();
      tracks.sort((a: SubtitleTrackOption, b: SubtitleTrackOption) => rankLang(a.lang) - rankLang(b.lang));
      // One successful first choice is enough. Keep the rest addressable without fetching every language.
      const defer = tracks.length > 3;
      for (let i = 0; i < tracks.length; i++) {
        if (this.mediaItem !== item) return;
        if (defer && this.externalTracks.length > 0) {
          this.moreSidecars = tracks.slice(i).filter(t => !this.externalTracks.some(row => row.sourceUrl === t.url));
          break;
        }
        const t = tracks[i];
        if (!t.url) continue;
        try {
          if (t.pairedUrl || BitmapSidecar.isSup(t.url, t.format)) {
            this.addExternalTrack(BitmapSidecar.track(t.url, t.label, '', t.pairedUrl), false);
            continue;
          }
          const content = await this.readSubtitle(t.url);
          if (this.mediaItem !== item) return;
          const parsed = SubtitleEngine.parse(content, t.label, t.url);
          hilog.info(0x0001, 'PrismSub', 'sidecar loaded label=%{public}s cues=%{public}d len=%{public}d', t.label, parsed.cues.length, content.length);
          if (parsed.cues.length > 0) {
            this.sidecarText.set(parsed.id, content);
            this.addExternalTrack(parsed, false);
          }
        } catch (e) {
          hilog.warn(0x0001, 'PrismSub', 'sidecar failed label=%{public}s path=%{public}s err=%{public}s',
            t.label, t.url.split('?')[0], e instanceof Error ? e.message : String(e));
        }
      }
      if (this.externalTracks.length > 0 && !this.persistedChoice && initialSelection === this.selectionVersion &&
        this.selectedEmbeddedTrack < 0 && this.enabled) {
        // 优先中文 > 普通外文 > SDH/CC/forced
        let chosen = this.externalTracks[0];
        let bestRank = 9;
        for (let i = 0; i < this.externalTracks.length; i++) {
          const t = this.externalTracks[i];
          let rank = 1;
          if (t.langTag === 'zh' || t.langTag === 'zh-en') rank = 0;
          else if (/SDH|CC|forced/i.test(t.label)) rank = 2;
          if (rank < bestRank) {
            bestRank = rank;
            chosen = t;
          }
        }
        if (chosen.format === 'sup') {
          await this.activateSup(chosen);
        } else {
          this.primaryTrackId = chosen.id;
          this.enabledTrackIds = [chosen.id];
        }
      }
      return;
    }

    const subUrl = item.subtitleUrl;
    if (!subUrl) return;
    await this.loadSubtitleFromUrl(subUrl, !this.persistedChoice && initialSelection === this.selectionVersion &&
      this.selectedEmbeddedTrack < 0 && this.enabled);
  }

  /**
   * 恢复用户上次选定的外挂字幕（在线搜索或本地导入）。
   * 记录还在但正文丢了（装包清理、文件被删）时清掉记录并回落到 sidecar，避免每次启动读死文件。
   */
  private async restorePersistedChoice(): Promise<void> {
    const item = this.mediaItem;
    const host = this.host;
    if (!item || !host) return;
    const version = this.selectionVersion;
    let choice: SubtitleChoice | null = null;
    try {
      choice = await this.store.loadSubtitleChoice(item.id);
    } catch (e) {
      hilog.warn(0x0001, 'PrismSub', 'read subtitle choice failed: %{public}s', e instanceof Error ? e.message : String(e));
      return;
    }
    if (!choice || this.mediaItem !== item || this.selectionVersion !== version) return;
    const filesDir = host.getFilesDir();
    if (!filesDir) return;

    try {
      if (choice.format === 'sup') {
        const path = SubtitleStore.dir(filesDir) + '/' + choice.file;
        if (!fs.accessSync(path)) {
          this.subtitleError = '已保存的 SUP 文件丢失，请重新选择';
          throw new Error('SUP 文件丢失');
        }
        const sup = BitmapSidecar.track(choice.originUrl, choice.label, path);
        sup.importedSup = choice.source === 'import';
        this.persistedChoice = choice;
        this.persistedTrackId = sup.id;
        this.addExternalTrack(sup, false);
        if (choice.enabled && this.selectedEmbeddedTrack < 0) await this.activateSup(sup);
        return;
      }
      const text = SubtitleStore.read(filesDir, choice.file);
      const track = SubtitleEngine.parse(text, choice.label, choice.originUrl);
      if (track.cues.length === 0) {
        throw new Error('字幕正文解析不到内容');
      }
      this.persistedChoice = choice;
      this.persistedTrackId = track.id;
      this.sidecarText.set(track.id, text);
      this.addExternalTrack(track, false);
      if (choice.enabled) {
        this.enabledTrackIds = [track.id];
        this.enabled = true;
      }
      hilog.info(0x0001, 'PrismSub', 'restored subtitle label=%{public}s cues=%{public}d enabled=%{public}s',
        track.label, track.cues.length, choice.enabled ? 'yes' : 'no');
    } catch (e) {
      hilog.warn(0x0001, 'PrismSub', 'restore subtitle failed file=%{public}s err=%{public}s',
        choice.file, e instanceof Error ? e.message : String(e));
      this.persistedChoice = null;
      this.persistedTrackId = '';
      this.store.clearSubtitleChoice(item.id).catch((err: Error) => {
        hilog.warn(0x0001, 'PrismSub', 'drop stale subtitle choice failed: %{public}s', err.message);
      });
    }
  }

  /** 把用户刚选定的字幕正文写进 filesDir 并记到数据库；失败只影响下次恢复，不影响本次播放。 */
  private async persistTrack(track: ExternalSubtitleTrack, text: string, source: string): Promise<void> {
    const item = this.mediaItem;
    const host = this.host;
    if (!item || !host) return;
    const filesDir = host.getFilesDir();
    if (!filesDir) {
      hilog.warn(0x0001, 'PrismSub', 'persist skipped: filesDir unavailable');
      return;
    }
    try {
      const file = SubtitleStore.write(filesDir, item.id, track.format, text);
      const previous = this.persistedChoice;
      this.sidecarText.set(track.id, text);
      const previousId = this.persistedTrackId;
      // 换了一条字幕就停掉上一条记住的轨，避免两条同时叠在画面上。
      if (previousId && previousId !== track.id && this.enabledTrackIds.indexOf(previousId) >= 0) {
        this.enabledTrackIds = this.enabledTrackIds.filter((id: string) => id !== previousId);
      }
      const choice: SubtitleChoice = {
        label: track.label,
        lang: track.langTag,
        format: track.format,
        file,
        originUrl: track.sourceUrl,
        enabled: this.enabledTrackIds.indexOf(track.id) >= 0,
        source
      };
      await this.store.saveSubtitleChoice(item.id, choice);
      if (previous && previous.file !== file) {
        this.retireChoice(filesDir, previous);
      }
      if (this.mediaItem !== item) return;
      this.persistedChoice = choice;
      this.persistedTrackId = track.id;
      hilog.info(0x0001, 'PrismSub', 'subtitle persisted file=%{public}s source=%{public}s', file, source);
    } catch (e) {
      hilog.error(0x0001, 'PrismSub', 'persist subtitle failed: %{public}s', e instanceof Error ? e.message : String(e));
    }
  }

  /** Load a subtitle that was resolved dynamically at playback start (e.g. provider-specific URL). */
  async loadSubtitleFromUrl(url: string, select: boolean = true): Promise<void> {
    if (!url) return;
    const item = this.mediaItem;
    try {
      if (/\.idx(?:$|[?#])/i.test(url)) return; // Resolved only as a validated pair.
      if (BitmapSidecar.isSup(url)) {
        const sup = BitmapSidecar.track(url, decodeURIComponent(url.split('?')[0].split('/').pop() || 'SUP'));
        this.addExternalTrack(sup, false);
        if (select && this.activeSupId !== sup.id) await this.activateSup(sup);
        return;
      }
      const content = await this.readSubtitle(url);
      if (this.mediaItem !== item) return;
      const slash = url.lastIndexOf('/');
      const name = slash >= 0 ? decodeURIComponent(url.substring(slash + 1)) : '外挂字幕';
      this.addExternalTrack(SubtitleEngine.parse(content, name, url), select);
    } catch (_e) {
      // Non-fatal: playback continues without the sidecar subtitle.
    }
  }

  addExternalTrack(track: ExternalSubtitleTrack, select: boolean = true): void {
    if (select && track.format !== 'sup') this.stopSup();
    if (this.externalTracks.some(t => t.id === track.id)) {
      if (select && !this.isTrackEnabled(track.id)) this.enabledTrackIds = this.enabledTrackIds.concat([track.id]);
      return;
    }
    this.restoreTiming(track);
    const next = this.externalTracks.slice();
    next.push(track);
    this.externalTracks = next;
    if (select && this.enabledTrackIds.indexOf(track.id) < 0) {
      const ids = this.enabledTrackIds.slice();
      ids.push(track.id);
      this.enabledTrackIds = ids;
      if (!this.primaryTrackId) {
        this.primaryTrackId = track.id;
      } else if (!this.secondaryTrackId && track.id !== this.primaryTrackId) {
        this.secondaryTrackId = track.id;
      }
    }
  }

  /** 手动切换外挂字幕字符编码并基于原始字节重新解码解析。 */
  setTrackEncoding(trackId: string, encoding: SubtitleEncoding): boolean {
    const idx = this.externalTracks.findIndex((t: ExternalSubtitleTrack) => t.id === trackId);
    if (idx < 0) return false;
    const oldTrack = this.externalTracks[idx];
    if (!oldTrack.rawBytes || oldTrack.rawBytes.byteLength === 0) {
      const updatedNoBytes: ExternalSubtitleTrack = {
        id: oldTrack.id,
        label: oldTrack.label,
        format: oldTrack.format,
        sourceUrl: oldTrack.sourceUrl,
        langTag: oldTrack.langTag,
        cues: oldTrack.cues,
        rawBytes: oldTrack.rawBytes,
        encoding: encoding
      };
      const copy = this.externalTracks.slice();
      copy[idx] = updatedNoBytes;
      this.externalTracks = copy;
      return false;
    }
    const decoded = SubtitleService.decodeSubtitleBytes(oldTrack.rawBytes, encoding);
    const reparsed = SubtitleEngine.parse(decoded, oldTrack.label, oldTrack.sourceUrl);
    const updated: ExternalSubtitleTrack = {
      id: oldTrack.id,
      label: oldTrack.label,
      format: reparsed.format,
      sourceUrl: oldTrack.sourceUrl,
      langTag: reparsed.langTag,
      cues: reparsed.cues,
      rawBytes: oldTrack.rawBytes,
      encoding: encoding
    };
    const next = this.externalTracks.slice();
    this.restoreTiming(updated);
    next[idx] = updated;
    this.externalTracks = next;
    return true;
  }

  setPrimaryTrack(trackId: string): void {
    if (trackId) this.stopSup();
    this.primaryTrackId = trackId;
    if (trackId && this.secondaryTrackId === trackId) {
      this.secondaryTrackId = '';
    }
    if (trackId && this.enabledTrackIds.indexOf(trackId) < 0) {
      const ids = this.enabledTrackIds.slice();
      ids.push(trackId);
      this.enabledTrackIds = ids;
      this.enabled = true;
    }
  }

  setSecondaryTrack(trackId: string): void {
    if (trackId) this.stopSup();
    if (trackId && trackId === this.primaryTrackId) return;
    this.secondaryTrackId = trackId;
    if (trackId && this.enabledTrackIds.indexOf(trackId) < 0) {
      const ids = this.enabledTrackIds.slice();
      ids.push(trackId);
      this.enabledTrackIds = ids;
      this.enabled = true;
    }
  }

  private cancelSupRequest(): void {
    this.selectionVersion++;
    this.loadingSupId = '';
  }

  private stopSup(): void {
    this.cancelSupRequest();
    if (this.activeSupId) {
      this.host?.closeSup();
      this.enabledTrackIds = this.enabledTrackIds.filter(id => id !== this.activeSupId);
      this.activeSupId = '';
      this.syncPersistedEnabled();
    }
  }

  private retireChoice(dir: string, choice: SubtitleChoice): void {
    if (choice.format === 'sup' && this.host && this.externalTracks.some(row =>
      row.bitmapPath === SubtitleStore.dir(dir) + '/' + choice.file)) {
      if (!this.retiredBitmaps.includes(choice.file)) this.retiredBitmaps.push(choice.file);
    } else {
      SubtitleStore.remove(dir, choice.file);
    }
  }

  private async activateSup(track: ExternalSubtitleTrack, imported: boolean = false): Promise<boolean> {
    const item = this.mediaItem;
    const host = this.host;
    if (!item || !host) return false;
    const localFile = imported || track.importedSup === true;
    const version = ++this.selectionVersion;
    const current = (): boolean => this.mediaItem === item && this.selectionVersion === version;
    this.loadingSupId = track.id;
    this.subtitleError = '';
    let candidate = '';
    const dir = host.getFilesDir();
    try {
      let path = track.bitmapPath || '';
      if (!path || !fs.accessSync(path) || (path.endsWith('.idx') && !fs.accessSync(path.slice(0, -4) + '.sub'))) {
        candidate = await BitmapSidecar.stage(track, localFile ? undefined : this.mediaSource, SubtitleStore.dir(dir));
        path = SubtitleStore.dir(dir) + '/' + candidate;
      }
      if (!current()) return false;
      if (!await host.openSup(path, current)) throw new Error('文件损坏或不是有效的图形字幕');
      if (!current()) return false;
      this.selectedEmbeddedTrack = -1;
      this.activeSupId = track.id;
      this.enabled = true;
      this.enabledTrackIds = [track.id];
      this.primaryTrackId = '';
      this.secondaryTrackId = '';
      this.addExternalTrack(track, false);
      host.syncWatchProgress();
      if (!candidate && this.persistedChoice?.file === path.split('/').pop()) {
        this.syncPersistedEnabled();
        return true;
      }
      const previous = this.persistedChoice;
      const choice: SubtitleChoice = {
        label: track.label, lang: track.langTag, format: 'sup', file: candidate || path.substring(path.lastIndexOf('/') + 1),
        originUrl: track.sourceUrl, enabled: true, source: localFile ? 'import' : 'sidecar'
      };
      try {
        await this.store.saveSubtitleChoice(item.id, choice);
        candidate = '';
        if (previous && previous.file !== choice.file) this.retireChoice(dir, previous);
        this.retiredBitmaps = this.retiredBitmaps.filter(f => f !== choice.file);
        if (this.mediaItem === item) {
          this.persistedChoice = choice;
          this.persistedTrackId = track.id;
          track.bitmapPath = path;
          this.syncPersistedEnabled();
        }
      } catch (_e) {
        if (current()) this.subtitleError = '本次字幕可用，但未能记住选择';
      }
      return true;
    } catch (e) {
      if (current()) {
        const detail = e instanceof Error ? e.message : '';
        this.subtitleError = (track.pairedUrl || track.bitmapPath?.endsWith('.idx') ? 'VobSub 加载失败，' : 'SUP 加载失败，') + (/^(文件损坏|字幕文件|字幕未写|SUP 字幕|无法读取|服务器未|请通过)/.test(detail)
          ? detail : '请检查文件和读取权限');
      }
      return false;
    } finally {
      if (candidate) SubtitleStore.remove(dir, candidate);
      if (current()) this.loadingSupId = '';
    }
  }

  canBrowseFolder(): boolean {
    const type = this.mediaSource?.type;
    return type === 'webdav' || type === 'smb' || type === 'alist' || type === 'local';
  }

  async listFolderSubtitles(): Promise<void> {
    const item = this.mediaItem;
    const source = this.mediaSource;
    if (!item || !source || !this.canBrowseFolder() || this.loadingFolder) return;
    this.subtitleError = '';
    this.loadingFolder = true;
    try {
      const slash = item.remotePath.lastIndexOf('/');
      const listed = await RemoteSourceClient.listDirectory(source, slash > 0 ? item.remotePath.substring(0, slash) : '/');
      const entries = await RemoteSourceClient.subtitleEntries(source, listed);
      if (item !== this.mediaItem) return;
      const choices: SubtitleTrackOption[] = [];
      for (const entry of entries) {
        if (entry.isDirectory || !entry.isSubtitle) continue;
        choices.push({ label: entry.name, url: entry.fullUrl, lang: 'und', pairedUrl: entry.pairedUrl });
      }
      this.folderChoices = choices;
      if (choices.length === 0) this.subtitleError = '同目录未找到字幕，也可以导入本地字幕';
    } catch (_e) {
      if (item === this.mediaItem) this.subtitleError = '无法读取同目录，请检查片源和目录权限';
    } finally {
      if (item === this.mediaItem) this.loadingFolder = false;
    }
  }

  async selectFolderSubtitle(option: SubtitleTrackOption): Promise<void> {
    if (!this.folderChoices.some(t => t.url === option.url) && !this.moreSidecars.some(t => t.url === option.url)) return;
    this.subtitleError = '';
    this.folderChoices = [];
    if (option.pairedUrl || BitmapSidecar.isSup(option.url) || BitmapSidecar.isSup(option.label)) {
      const existing = this.externalTracks.find(t => t.sourceUrl === option.url && t.format === 'sup');
      if (await this.activateSup(existing || BitmapSidecar.track(option.url, option.label, '', option.pairedUrl))) {
        this.moreSidecars = this.moreSidecars.filter(t => t.url !== option.url);
      }
    } else {
      const item = this.mediaItem;
      const version = ++this.selectionVersion;
      try {
        const text = await this.readSubtitle(option.url);
        if (this.mediaItem !== item || version !== this.selectionVersion) return;
        const track = SubtitleEngine.parse(text, option.label, option.url);
        if (!track.cues.length) throw new Error('无字幕内容');
        this.stopSup();
        this.moreSidecars = this.moreSidecars.filter(t => t.url !== option.url);
        this.addExternalTrack(track, false);
        this.primaryTrackId = track.id;
        this.enabledTrackIds = [track.id];
        this.enabled = true;
        await this.persistTrack(track, text, 'sidecar');
      } catch (_e) {
        if (this.mediaItem === item) this.subtitleError = '读取字幕失败，请检查编码和内容';
      }
    }
  }

  toggleTrackEnabled(id: string): void {
    const track = this.externalTracks.find(t => t.id === id);
    if (track?.format === 'sup') {
      if (id === this.activeSupId || id === this.loadingSupId) this.stopSup();
      else this.activateSup(track);
      return;
    }
    this.stopSup();
    const idx = this.enabledTrackIds.indexOf(id);
    const next = this.enabledTrackIds.slice();
    if (idx >= 0) {
      next.splice(idx, 1);
    } else {
      next.push(id);
    }
    this.enabledTrackIds = next;
    if (!next.includes(this.primaryTrackId)) this.primaryTrackId = next.length ? next[0] : '';
    if (!next.includes(this.secondaryTrackId) || this.secondaryTrackId === this.primaryTrackId) this.secondaryTrackId = '';
    if (idx < 0) this.enabled = true;
    this.syncPersistedEnabled();
    this.rememberPrimary();
  }

  /** 记住的那条轨被勾选/取消后同步开关，否则下次恢复还是旧状态。 */
  private syncPersistedEnabled(): void {
    const item = this.mediaItem;
    const choice = this.persistedChoice;
    if (!item || !choice || !this.persistedTrackId) return;
    const enabled = this.enabled && this.enabledTrackIds.indexOf(this.persistedTrackId) >= 0;
    if (choice.enabled === enabled) return;
    choice.enabled = enabled;
    this.store.saveSubtitleChoice(item.id, choice).catch((e: Error) => {
      hilog.warn(0x0001, 'PrismSub', 'save subtitle switch failed: %{public}s', e.message);
    });
  }

  removeExternalTrack(id: string): void {
    if (id === this.activeSupId || id === this.loadingSupId) this.stopSup();
    this.sidecarText.delete(id);
    this.externalTracks = this.externalTracks.filter(t => t.id !== id);
    this.enabledTrackIds = this.enabledTrackIds.filter(t => t !== id);
    if (this.persistedTrackId !== id) return;

    // 用户明确移除的是「上次选的那条」：连同正文和记录一起删，别下次又冒出来。
    const item = this.mediaItem;
    const host = this.host;
    const choice = this.persistedChoice;
    if (host && choice) {
      SubtitleStore.remove(host.getFilesDir(), choice.file);
    }
    this.persistedChoice = null;
    this.persistedTrackId = '';
    if (item) {
      this.store.clearSubtitleChoice(item.id).catch((e: Error) => {
        hilog.warn(0x0001, 'PrismSub', 'clear subtitle choice failed: %{public}s', e.message);
      });
    }
  }

  isTrackEnabled(id: string): boolean {
    return this.enabledTrackIds.indexOf(id) >= 0;
  }

  setEmbeddedTracks(tracks: PlayerTrackItem[], supported: boolean): void {
    this.embeddedTracks = tracks;
    this.embeddedSupported = supported;
  }

  selectEmbeddedTrack(index: number): boolean {
    const host = this.host;
    if (!host) return false;
    if (index < 0) {
      this.clearEmbeddedTrack();
      return true;
    }
    this.cancelSupRequest();
    const ok = host.applyEmbeddedTrack(index);
    if (ok) {
      this.stopSup();
      this.enabled = true;
      this.selectedEmbeddedTrack = index;
      host.syncWatchProgress();
    }
    return ok;
  }

  clearEmbeddedTrack(): void {
    if (this.selectedEmbeddedTrack < 0) return;
    this.cancelSupRequest();
    const old = this.selectedEmbeddedTrack;
    this.selectedEmbeddedTrack = -1;
    if (this.host) {
      this.host.clearEmbeddedTrack(old);
      this.host.syncWatchProgress();
    }
  }

  /** Used by the player when restoring a saved track before any user action. */
  markEmbeddedTrackApplied(index: number): void {
    this.selectedEmbeddedTrack = index;
  }

  markEmbeddedTrackUnavailable(): void {
    this.selectedEmbeddedTrack = -1;
  }

  selectedEmbeddedLabel(): string {
    if (this.selectedEmbeddedTrack < 0) return '关闭';
    const found = this.embeddedTracks.filter(t => t.index === this.selectedEmbeddedTrack);
    return found.length > 0 ? found[0].label : `轨道 ${this.selectedEmbeddedTrack}`;
  }

  hasBilingualTrack(): boolean {
    return this.externalTracks.some(t => t.langTag === 'zh-en');
  }

  langBadge(tag: string): string {
    if (tag === 'zh') return '中文';
    if (tag === 'en') return '英文';
    if (tag === 'zh-en') return '双语';
    if (tag === 'ja') return '日文';
    if (tag === 'ko') return '韩文';
    return '未知';
  }

  // ---------------------------------------------------------------------------
  // Timing
  // ---------------------------------------------------------------------------

  @Trace syncHint: string = '';
  @Trace captureIndex: number = -1;
  @Trace captureTrack: string = '';
  @Trace firstAnchor: SubtitleAnchor | null = null;
  private capturedMs: number = 0;

  private timingKey(track: ExternalSubtitleTrack): string {
    const cues = track.originalCues || track.cues;
    if (!this.mediaItem || !cues.length) return '';
    // Do not carry calibration over to another release or a replaced subtitle.
    return SubtitleStore.hash(this.mediaItem.id) + '_' + SubtitleStore.hash(track.id + '|' + cues.length +
      '|' + cues[0].startMs + '|' + cues[cues.length - 1].startMs + '|' + cues[Math.floor(cues.length / 2)].startMs);
  }

  private timingPath(track: ExternalSubtitleTrack): string {
    const dir = this.host?.getFilesDir() || '';
    const key = this.timingKey(track);
    return dir && key ? SubtitleStore.dir(dir) + '/clock_' + key + '.json' : '';
  }

  private restoreTiming(track: ExternalSubtitleTrack): void {
    if (!track.cues.length || track.originalCues) return;
    try {
      const path = this.timingPath(track);
      if (!path || !fs.accessSync(path)) return;
      const saved = JSON.parse(fs.readTextSync(path)) as SubtitleTransform;
      if (!SubtitleCalibration.valid(saved.rate, saved.offset)) return;
      track.originalCues = track.cues;
      track.cues = SubtitleCalibration.apply(track.originalCues, saved);
    } catch (_e) { /* A bad calibration must not block playback. */ }
  }

  syncTrack(): ExternalSubtitleTrack | undefined {
    const active = this.externalTracks.filter(t => this.isTrackEnabled(t.id) && t.cues.length > 0);
    return active.find(t => t.id === this.primaryTrackId) || active[0];
  }

  clearCapture(): void {
    this.firstAnchor = null;
    this.captureTrack = '';
    this.captureIndex = -1;
    this.syncHint = '';
  }

  captureLine(): void {
    const track = this.syncTrack();
    if (!track || !this.host) return;
    if (track.id !== this.captureTrack) this.clearCapture();
    this.captureTrack = track.id;
    const video = this.host.captureSubtitleTime();
    this.capturedMs = video - this.delayMs;
    const cues = track.cues;
    let best = 0;
    for (let i = 1; i < cues.length; i++) {
      if (Math.abs(cues[i].startMs - this.capturedMs) < Math.abs(cues[best].startMs - this.capturedMs)) best = i;
    }
    this.captureIndex = best;
    this.syncHint = '已暂停在 ' + Formatters.formatDuration(video) + '，请选择刚听到的那一句';
  }

  captureText(): string {
    const track = this.syncTrack();
    return track && track.id === this.captureTrack && this.captureIndex >= 0 && this.captureIndex < track.cues.length
      ? track.cues[this.captureIndex].text : '';
  }

  moveCapture(delta: number): void {
    const track = this.syncTrack();
    if (!track || track.id !== this.captureTrack || this.captureIndex < 0) return;
    this.captureIndex = Math.max(0, Math.min(track.cues.length - 1, this.captureIndex + delta));
  }

  confirmCapture(): void {
    const track = this.syncTrack();
    if (!track || this.captureTrack !== track.id || !this.captureText()) return;
    const base = track.originalCues || track.cues;
    const point: SubtitleAnchor = { original: base[this.captureIndex].startMs, video: this.capturedMs };
    if (!this.firstAnchor) {
      this.firstAnchor = point;
      this.captureIndex = -1;
      this.syncHint = '已记下第一句，返回播放并前进至少一分钟，再记录第二句';
      return;
    }
    const transform = SubtitleCalibration.fit(this.firstAnchor, point);
    if (!transform) {
      this.syncHint = '两句需相隔至少一分钟。若偏差过大，请核对台词或影片版本';
      return;
    }
    const path = this.timingPath(track);
    track.originalCues = base;
    track.cues = SubtitleCalibration.apply(base, transform);
    this.externalTracks = this.externalTracks.slice();
    this.clearCapture();
    this.rememberPrimary();
    this.syncHint = '已校准当前字幕，时间比例 ' + (100 * transform.rate).toFixed(3) + '%';
    try {
      const dir = SubtitleStore.dir(this.host?.getFilesDir() || '');
      if (!path) throw new Error('no directory');
      if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
      const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(file.fd, JSON.stringify(transform)); } finally { fs.closeSync(file.fd); }
    } catch (_e) { this.syncHint += '，仅本次有效'; }
  }

  resetTiming(): void {
    const track = this.syncTrack();
    this.clearCapture();
    if (!track || !track.originalCues) return;
    const path = this.timingPath(track);
    track.cues = track.originalCues;
    track.originalCues = undefined;
    this.externalTracks = this.externalTracks.slice();
    this.syncHint = '已还原原始时间轴';
    try {
      if (path && fs.accessSync(path)) fs.unlinkSync(path);
    } catch (_e) { this.syncHint = '本次已还原，保存失败'; }
  }

  setDelayMs(value: number): void {
    if (this.captureTrack && value !== this.delayMs) this.clearCapture();
    const clamped = Math.max(-60000, Math.min(60000, Math.round(value)));
    this.delayMs = clamped;
    this.host?.syncBitmap();
    if (this.host) this.host.syncWatchProgress();
  }

  nudgeDelay(deltaMs: number): void {
    this.setDelayMs(this.delayMs + deltaMs);
  }

  delayLabel(): string {
    if (this.delayMs === 0) return '0.0s';
    const abs = Math.abs(this.delayMs / 1000).toFixed(1);
    return this.delayMs > 0 ? `+${abs}s` : `-${abs}s`;
  }

  // ---------------------------------------------------------------------------
  // Appearance
  // ---------------------------------------------------------------------------

  styleValues(): SubtitleStyleValues {
    return {
      fontSizeFp: this.fontFp,
      bgEnabled: this.bgEnabled,
      bgOpacityPercent: this.bgOpacityPercent,
      verticalOffsetVp: this.verticalOffsetVp,
      languageMode: this.languageMode
    };
  }

  applyStyle(style: SubtitleStyleValues, persist: boolean): void {
    this.fontFp = style.fontSizeFp;
    this.bgEnabled = style.bgEnabled;
    this.bgOpacityPercent = style.bgOpacityPercent;
    this.verticalOffsetVp = style.verticalOffsetVp;
    this.languageMode = style.languageMode;
    if (persist) this.commitStyleDefaults();
  }

  previewFontSize(value: number): void {
    this.fontFp = Math.round(value);
  }

  previewBgOpacity(value: number): void {
    this.bgOpacityPercent = Math.round(value);
  }

  previewVerticalOffset(value: number): void {
    this.verticalOffsetVp = Math.round(value);
  }

  setBgEnabled(value: boolean): void {
    this.bgEnabled = value;
    this.commitStyleDefaults();
  }

  setLanguageMode(mode: SubtitleLanguageMode): void {
    this.languageMode = mode;
    this.commitStyleDefaults();
  }

  commitStyleDefaults(): void {
    const style = this.styleValues();
    this.store.saveSubtitleDefaults(style).catch((e: Error) => {
      hilog.error(0x0001, 'PrismSub', 'save subtitle defaults failed: %{public}s', e.message);
    });
  }

  /** Called by the settings page so an in-flight playback immediately reflects new defaults. */
  syncStyleFromPreferences(): void {
    const s = this.store.settings;
    this.fontFp = s.subtitleFontSizeFp;
    this.languageMode = s.subtitleLanguageMode;
    this.bgEnabled = s.subtitleBgEnabled;
    this.bgOpacityPercent = s.subtitleBgOpacityPercent;
    this.verticalOffsetVp = s.subtitleVerticalOffsetVp;
  }

  // ---------------------------------------------------------------------------
  // Comprehension assist (translation / TTS)
  // ---------------------------------------------------------------------------

  setTranslateEnabled(value: boolean): void {
    this.translateEnabled = value;
  }

  setTtsEnabled(value: boolean): void {
    this.ttsEnabled = value;
    if (!value) SubtitleService.stopSpeaking();
  }

  /** 当前或最近一条字幕的起止时间（已折算字幕延迟），供单句复读使用。 */
  getCurrentOrNearestCueRange(positionMs: number): [number, number] | null {
    const cues = this.getPrimaryTrackCues();
    if (cues.length === 0) return null;
    const adjusted = positionMs - this.delayMs;
    let nearestIdx = -1;
    let bestDist = Number.MAX_SAFE_INTEGER;
    for (let i = 0; i < cues.length; i++) {
      const c = cues[i];
      if (adjusted >= c.startMs && adjusted <= c.endMs) {
        const start = Math.max(0, c.startMs + this.delayMs - 150);
        const end = Math.max(start + 800, c.endMs + this.delayMs + 250);
        return [start, end];
      }
      const dist = adjusted < c.startMs ? (c.startMs - adjusted) : (adjusted - c.endMs);
      if (dist < bestDist) {
        bestDist = dist;
        nearestIdx = i;
      }
    }
    if (nearestIdx < 0) return null;
    const target = cues[nearestIdx];
    const start = Math.max(0, target.startMs + this.delayMs - 150);
    const end = Math.max(start + 800, target.endMs + this.delayMs + 250);
    return [start, end];
  }

  /** 按外挂字幕跳转到上一句（-1）或下一句（+1）起点（毫秒）；无外挂字幕返回 -1。 */
  findNeighborCueStart(positionMs: number, direction: number): number {
    const cues = this.getPrimaryTrackCues();
    if (cues.length === 0) return -1;
    const adjusted = positionMs - this.delayMs;
    if (direction < 0) {
      // 上一句：跳过当前正在播的这一句（容差 400ms，连续按可一直往前翻句）
      for (let i = cues.length - 1; i >= 0; i--) {
        if (cues[i].startMs < adjusted - 400) {
          return Math.max(0, cues[i].startMs + this.delayMs);
        }
      }
      return Math.max(0, cues[0].startMs + this.delayMs);
    }
    for (let i = 0; i < cues.length; i++) {
      if (cues[i].startMs > adjusted + 250) {
        return Math.max(0, cues[i].startMs + this.delayMs);
      }
    }
    return Math.max(0, cues[cues.length - 1].startMs + this.delayMs);
  }

  private getPrimaryTrackCues(): SubtitleCue[] {
    if (this.externalTracks.length === 0) return [];
    const primary = this.externalTracks.find((t: ExternalSubtitleTrack) => t.id === this.primaryTrackId)
      || this.externalTracks.find((t: ExternalSubtitleTrack) => this.enabledTrackIds.indexOf(t.id) >= 0)
      || this.externalTracks[0];
    return primary ? primary.cues : [];
  }

  // ---------------------------------------------------------------------------
  // Cue generation (called by the player tick)
  // ---------------------------------------------------------------------------

  buildActiveCues(positionMs: number, isPlaying: boolean, embedded: SubtitleCue | null = null): SubtitleCue[] {
    if (!this.enabled || (this.enabledTrackIds.length === 0 && !embedded)) {
      this.secondaryCues = [];
      this.updateCurrentCueText('');
      return [];
    }

    let primaryMerged: SubtitleCue[] = [];
    if (embedded) primaryMerged.push(embedded);
    let secondaryMerged: SubtitleCue[] = [];
    for (let i = 0; i < this.externalTracks.length; i++) {
      const trk = this.externalTracks[i];
      if (this.enabledTrackIds.indexOf(trk.id) < 0) continue;
      const found = SubtitleEngine.findActiveCues(trk.cues, positionMs, this.delayMs);
      const isSecondary = this.secondaryTrackId.length > 0 && trk.id === this.secondaryTrackId;
      for (let k = 0; k < found.length; k++) {
        const c = found[k];
        if (isSecondary) {
          secondaryMerged.push({
            index: c.index,
            startMs: c.startMs,
            endMs: c.endMs,
            text: c.text,
            alignment: c.alignment,
            colorHex: this.secondaryColorHex || '#FFD700',
            isBold: c.isBold,
            isItalic: c.isItalic,
            layer: 100
          });
        } else {
          primaryMerged.push({
            index: c.index,
            startMs: c.startMs,
            endMs: c.endMs,
            text: c.text,
            alignment: c.alignment,
            colorHex: (c.colorHex && c.colorHex !== '#FFFFFF') ? c.colorHex : (this.primaryColorHex || '#FFFFFF'),
            isBold: c.isBold,
            isItalic: c.isItalic,
            layer: c.layer
          });
        }
      }
    }

    this.secondaryCues = secondaryMerged;
    const merged: SubtitleCue[] = primaryMerged.concat(secondaryMerged);

    let visible = merged;
    if (this.translateEnabled && merged.length > 0) {
      const translated: SubtitleCue[] = [];
      for (let j = 0; j < merged.length; j++) {
        const c = merged[j];
        const cachedZh = SubtitleService.getCachedTranslation(c.text);
        if (!cachedZh) {
          SubtitleService.requestTranslation(c.text);
          translated.push(c);
        } else {
          translated.push({
            index: c.index,
            startMs: c.startMs,
            endMs: c.endMs,
            text: cachedZh === c.text ? c.text : `${cachedZh}\n${c.text}`,
            alignment: c.alignment,
            colorHex: c.colorHex,
            isBold: c.isBold,
            isItalic: c.isItalic,
            layer: c.layer
          });
        }
      }
      visible = translated;
    }

    this.updateCurrentCueTextFromCues(visible);
    if (this.ttsEnabled && visible.length > 0 && isPlaying) {
      const line = visible[0].text.split('\n')[0];
      SubtitleService.speakSubtitle(line);
    }
    return visible;
  }

  private updateCurrentCueTextFromCues(cues: SubtitleCue[]): void {
    if (cues.length === 0) {
      this.updateCurrentCueText('');
      return;
    }
    const lines: string[] = [];
    for (let i = 0; i < cues.length; i++) {
      if (cues[i].text) lines.push(cues[i].text);
    }
    this.updateCurrentCueText(lines.join('\n'));
  }

  private updateCurrentCueText(text: string): void {
    if (this.currentCueText !== text) {
      this.currentCueText = text;
    }
  }

  setEnabled(value: boolean): void {
    this.enabled = value;
    if (!value) this.cancelSupRequest();
    this.syncPersistedEnabled();
    if (value) this.host?.syncBitmap();
    if (!value) this.updateCurrentCueText('');
  }

  // ---------------------------------------------------------------------------
  // Online subtitles
  // ---------------------------------------------------------------------------

  setOnlineQuery(value: string): void {
    this.onlineQuery = value;
  }

  /**
   * Default online query: the clean title parsed from the actual file name.
   * Season/episode is deliberately NOT appended to the query: sources such as SubDL return
   * zero hits for "show S01E02" but many for "show"; the episode token is used for ranking.
   */
  buildMediaSearchQuery(): string {
    const item = this.mediaItem;
    if (!item) return '';
    const parsed = item.fileName ? Formatters.parseMediaFilename(item.fileName) : undefined;
    if (parsed && parsed.cleanTitle && parsed.cleanTitle.length >= 2) {
      return parsed.cleanTitle;
    }
    return (item.seriesTitle || item.title || item.originalTitle || '').trim();
  }

  private resolvedSeasonNo(): number {
    const item = this.mediaItem;
    if (!item) return 0;
    const parsed = item.fileName ? Formatters.parseMediaFilename(item.fileName) : undefined;
    return parsed && parsed.seasonNo > 0 ? parsed.seasonNo : item.seasonNo;
  }

  private resolvedEpisodeNo(): number {
    const item = this.mediaItem;
    if (!item) return 0;
    const parsed = item.fileName ? Formatters.parseMediaFilename(item.fileName) : undefined;
    return parsed && parsed.episodeNo > 0 ? parsed.episodeNo : item.episodeNo;
  }

  /** Human-readable season/episode scope taken from the file name, e.g. "S01E02 · 第 2 集". */
  mediaMatchScopeLabel(): string {
    const item = this.mediaItem;
    if (!item) return '';
    const season = this.resolvedSeasonNo();
    const episode = this.resolvedEpisodeNo();
    if (season > 0 && episode > 0) {
      return `第 ${season} 季 · 第 ${episode} 集`;
    }
    const parsed = item.fileName ? Formatters.parseMediaFilename(item.fileName) : undefined;
    const year = parsed && parsed.year > 0 ? parsed.year : item.year;
    return year > 0 ? `${year} 年` : '';
  }

  /** If a user explicitly types a season/episode token, retry with the bare title on zero hits. */
  private simplifySearchQuery(query: string): string {
    let simplified = query.replace(/\s*S\d{1,2}\s*E\d{1,3}\s*$/i, '').trim();
    simplified = simplified.replace(/\s+第\s*\d+\s*[集话]\s*$/, '').trim();
    return simplified;
  }

  setLanguageFilter(code: string): void {
    this.languageFilter = code;
  }

  languageFilterLabel(): string {
    const found = SUBTITLE_SEARCH_LANGUAGES.find((opt) => opt.code === this.languageFilter);
    return found ? found.label : '全部语言';
  }

  private pad2(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  /** True when an episode search produced results but none explicitly match the current episode. */
  private hasOnlyFuzzyResults(results: OnlineSubtitleResult[], season: number, episode: number): boolean {
    if (season <= 0 || episode <= 0 || results.length === 0) return false;
    // 整季包会按集号从包里挑对应那一集，算可用
    if (results.some((r: OnlineSubtitleResult) => r.note === '整季')) return false;
    return !results.some((r: OnlineSubtitleResult) => SubtitleService.isExactEpisodeResult(r.title, season, episode));
  }

  private buildAuthHeader(): string {
    const src = this.mediaSource;
    if (!src || src.type === 'plex' || src.type === 'local') return '';
    if (!src.username) return '';
    try {
      const raw = `${src.username}:${src.password || ''}`;
      const bytes = new util.TextEncoder().encodeInto(raw);
      return `Basic ${new util.Base64Helper().encodeToStringSync(bytes)}`;
    } catch (_e) {
      return '';
    }
  }

  private async buildSearchContext(query: string, season: number, episode: number): Promise<SubtitleSearchContext> {
    const item = this.mediaItem;
    const defaultQ = this.buildMediaSearchQuery();
    const isDefaultMediaQuery = !!item && (
      query.toLowerCase() === defaultQ.toLowerCase() ||
      query.toLowerCase() === (item.title || '').toLowerCase() ||
      query.toLowerCase() === (item.originalTitle || '').toLowerCase()
    );
    const fileName = item ? item.fileName : '';
    const parsed = fileName ? Formatters.parseMediaFilename(fileName) : undefined;
    // 文件名明确带年份时优先采用（避免在线直链等占位 year=当前年份 覆盖真实年份）
    const parsedYear = parsed && parsed.year > 0 ? parsed.year : 0;
    const itemYear = item && item.year > 0 ? item.year : 0;
    const year = parsedYear > 0 && (itemYear <= 0 || itemYear >= new Date().getFullYear())
      ? parsedYear
      : (itemYear > 0 ? itemYear : parsedYear);

    let enQuery = query;
    let cnQuery = query;
    let tmdbId = 0;
    let imdbId = '';

    if (isDefaultMediaQuery && item) {
      const hasCjk = (s: string): boolean => /[\u4e00-\u9fa5]/.test(s);
      const looksLikeRawFile = (s: string): boolean => /\.(mp4|mkv|avi|mov|ts|m2ts|webm|flv)$/i.test(s) || /(1080p|2160p|720p|bluray|web-dl)/i.test(s);
      const rawOrig = (item.originalTitle || '').trim();
      const orig = rawOrig && looksLikeRawFile(rawOrig)
        ? (Formatters.parseMediaFilename(rawOrig).cleanTitle || '')
        : rawOrig;
      const title = (item.mediaType === 'episode' ? (item.seriesTitle || item.title) : item.title || '').trim();
      const parsedClean = (parsed && parsed.cleanTitle) ? parsed.cleanTitle.trim() : '';

      // 英文/国际源优先用干净的 originalTitle 或文件名英文片名
      if (orig && !hasCjk(orig)) enQuery = orig;
      else if (parsedClean && !hasCjk(parsedClean)) enQuery = parsedClean;
      else enQuery = query;

      // 中文源优先用中文片名
      if (title && hasCjk(title) && !looksLikeRawFile(title)) cnQuery = title;
      else if (parsedClean && hasCjk(parsedClean)) cnQuery = parsedClean;
      else cnQuery = query;

      tmdbId = item.tmdbId || 0;
      if (item.sourceType === 'plex' && this.mediaSource) {
        const ext = await PlexClient.fetchExternalIds(this.mediaSource, item);
        if (ext.tmdbId > 0) tmdbId = ext.tmdbId;
        if (ext.imdbId) imdbId = ext.imdbId;
      }
    }

    return {
      query,
      enQuery,
      cnQuery,
      videoFileName: fileName,
      year: isDefaultMediaQuery ? year : 0,
      tmdbId,
      imdbId,
      seasonNo: season,
      episodeNo: episode,
      streamUrl: isDefaultMediaQuery && item ? item.streamUrl : '',
      fileSize: isDefaultMediaQuery && item ? item.fileSize : 0,
      authHeader: isDefaultMediaQuery ? this.buildAuthHeader() : ''
    };
  }

  async searchOnline(query: string): Promise<number> {
    const clean = (query || '').trim();
    if (!clean || this.onlineSearching) return 0;
    this.onlineSearching = true;
    this.onlineFuzzyFallback = false;
    try {
      const season = this.resolvedSeasonNo();
      const episode = this.resolvedEpisodeNo();
      let effective = clean;
      this.onlineQuery = clean;
      const baseCtx = await this.buildSearchContext(effective, season, episode);
      let results = await SubtitleService.searchAllSubtitlesWithContext(
        baseCtx,
        this.languageFilter,
        this.store.settings.subdlApiKey,
        (partial: OnlineSubtitleResult[]) => {
          // 渐进式上屏：最快源一返回（约 400-600ms）立刻渲染候选，后续源合并重排
          this.onlineResults = partial;
        }
      );
      // Some sources reject "show S01E02" but match "show"; keep the episode token for ranking.
      if (results.length === 0) {
        const simplified = this.simplifySearchQuery(effective);
        if (simplified && simplified !== effective) {
          effective = simplified;
          hilog.info(0x0001, 'PrismSub', 'retry without episode token q=%{public}s', effective);
          const retryCtx: SubtitleSearchContext = {
            query: effective,
            enQuery: effective,
            cnQuery: baseCtx.cnQuery,
            videoFileName: baseCtx.videoFileName,
            year: baseCtx.year,
            tmdbId: baseCtx.tmdbId,
            imdbId: baseCtx.imdbId,
            seasonNo: season,
            episodeNo: episode
          };
          results = await SubtitleService.searchAllSubtitlesWithContext(
            retryCtx,
            this.languageFilter,
            this.store.settings.subdlApiKey
          );
        }
      }
      // Last resort: 去掉 ID（源不认识这部剧时），但保留季集 —— 丢了季集会被当成同名电影去搜。
      if (results.length === 0 && season > 0 && episode > 0 && ((baseCtx.tmdbId || 0) > 0 || !!baseCtx.imdbId)) {
        const fallbackCtx: SubtitleSearchContext = {
          query: effective,
          enQuery: baseCtx.enQuery,
          cnQuery: baseCtx.cnQuery,
          videoFileName: baseCtx.videoFileName,
          year: baseCtx.year,
          seasonNo: season,
          episodeNo: episode
        };
        results = await SubtitleService.searchAllSubtitlesWithContext(
          fallbackCtx,
          this.languageFilter,
          this.store.settings.subdlApiKey
        );
      }
      this.onlineFuzzyFallback = this.hasOnlyFuzzyResults(results, season, episode);
      this.onlineQuery = clean;
      this.onlineResults = results;
      this.onlineSearched = true;
      return results.length;
    } finally {
      this.onlineSearching = false;
    }
  }

  /**
   * Best-effort automatic match: filename-derived clean title first, then TMDB's original
   * title for Chinese-scraped entries, then the aggregated source ranking.
   */
  async autoMatchOnline(): Promise<OnlineSubtitleResult | null> {
    if (this.autoMatching) return null;
    const item = this.mediaItem;
    if (!item) return null;
    this.autoMatching = true;
    this.onlineFuzzyFallback = false;
    try {
      const fileName = item.fileName || '';
      let query = (this.onlineQuery || item.title || '').trim();
      if (fileName) {
        const parsed = Formatters.parseMediaFilename(fileName);
        if (parsed.cleanTitle && parsed.cleanTitle.length >= 2) {
          query = parsed.cleanTitle;
        }
      }
      if (this.store.settings.tmdbApiKey) {
        try {
          const cands = await this.store.searchScrapeCandidates(item, query);
          if (cands.length > 0 && cands[0].originalTitle && cands[0].originalTitle.length >= 2) {
            query = cands[0].originalTitle;
          }
        } catch (_e) {
          // TMDB lookup is opportunistic; keep the filename-derived query on failure.
        }
      }
      const season = this.resolvedSeasonNo();
      const episode = this.resolvedEpisodeNo();
      // 自动匹配也要吃满四层：先按默认片名取到流地址/文件大小/IMDB-TMDB ID，再换成清洗后的标题。
      const baseCtx = await this.buildSearchContext(this.buildMediaSearchQuery(), season, episode);
      const hasCjk = (s: string): boolean => /[\u4e00-\u9fa5]/.test(s);
      const ctx: SubtitleSearchContext = {
        query,
        enQuery: hasCjk(query) ? baseCtx.enQuery : query,
        cnQuery: hasCjk(query) ? query : baseCtx.cnQuery,
        videoFileName: baseCtx.videoFileName,
        year: baseCtx.year,
        tmdbId: baseCtx.tmdbId,
        imdbId: baseCtx.imdbId,
        seasonNo: season,
        episodeNo: episode,
        streamUrl: baseCtx.streamUrl,
        fileSize: baseCtx.fileSize,
        authHeader: baseCtx.authHeader
      };
      let results = await SubtitleService.searchAllSubtitlesWithContext(
        ctx,
        this.languageFilter,
        this.store.settings.subdlApiKey
      );
      // ID 源不认这部剧时退回名字搜索，但必须保留季集，否则会把同名电影当成候选。
      if (results.length === 0 && ((ctx.tmdbId || 0) > 0 || !!ctx.imdbId)) {
        const retry: SubtitleSearchContext = {
          query,
          enQuery: ctx.enQuery,
          cnQuery: ctx.cnQuery,
          videoFileName: baseCtx.videoFileName,
          year: baseCtx.year,
          seasonNo: season,
          episodeNo: episode
        };
        results = await SubtitleService.searchAllSubtitlesWithContext(
          retry,
          this.languageFilter,
          this.store.settings.subdlApiKey
        );
      }
      this.onlineFuzzyFallback = this.hasOnlyFuzzyResults(results, season, episode);
      this.onlineQuery = query;
      this.onlineResults = results;
      this.onlineSearched = true;
      if (results.length === 0) return null;
      await this.mountOnlineSubtitle(results[0]);
      return results[0];
    } finally {
      this.autoMatching = false;
    }
  }

  async mountOnlineSubtitle(result: OnlineSubtitleResult): Promise<ExternalSubtitleTrack> {
    const cacheDir = this.host ? this.host.getCacheDir() : '';
    // 不按字幕语言强推编码：UTF-8 的《教父》法语轨曾被 windows-1252 解成 Ã© 乱码。
    // decodeSubtitleBytes 已按 BOM → UTF-8 严格解码 → GB18030/1252 兜底，交给它判断。
    const preferred = '';
    try {
      const text = await SubtitleService.downloadSubtitleText(
        result.downloadUrl, cacheDir, preferred, this.resolvedSeasonNo(), this.resolvedEpisodeNo());
      const track = SubtitleEngine.parse(text, `${result.langLabel} · ${result.title}`, result.downloadUrl);
      if (track.cues.length === 0) {
        throw new Error(`这条字幕没有可用文本（${text.length} 字符），请换一条结果`);
      }
      // 分盘版（CD1/CD2）字幕只覆盖半部片，静默挂上会让用户看到一半就没了
      const totalMs = this.host ? this.host.getPlaybackDurationMs() : 0;
      const lastEndMs = track.cues[track.cues.length - 1].endMs;
      if (totalMs > 600000 && lastEndMs > 0 && lastEndMs < totalMs * 0.6) {
        throw new Error(`这条字幕只到 ${Formatters.formatDuration(lastEndMs)}（全片 ${Formatters.formatDuration(totalMs)}），可能是分盘版，换一条`);
      }
      SubtitleService.rememberFormat(result.downloadUrl, track.format);
      hilog.info(0x0001, 'PrismSub', 'online mounted cues=%{public}d textLen=%{public}d fmt=%{public}s', track.cues.length, text.length, track.format);
      this.addExternalTrack(track);
      this.enabled = true;
      await this.persistTrack(track, text, 'online');
      return track;
    } catch (e) {
      const message = e instanceof Error ? e.message : String(e);
      hilog.error(0x0001, 'PrismSub', 'online mount failed: %{public}s', message);
      throw new Error(message);
    }
  }

  /**
   * 导入本地字幕文件：解析、挂载、并把第一份正文记成该条目的默认字幕。
   * UI 只负责选文件，落盘与记忆都在这里，避免「导入一次下次还得再导」。
   */
  async importLocalSubtitles(uris: string[]): Promise<number> {
    let loaded = 0;
    const item = this.mediaItem;
    this.subtitleError = '';
    for (let i = 0; i < uris.length && this.mediaItem === item; i++) {
      try {
        if (BitmapSidecar.isSup(uris[i])) {
          const title = decodeURIComponent(uris[i].split('?')[0].split('/').pop() || 'SUP');
          const sup = BitmapSidecar.track(uris[i], title);
          sup.importedSup = true;
          if (loaded === 0) {
            if (await this.activateSup(sup, true)) loaded++;
          } else {
            this.addExternalTrack(sup, false);
            loaded++;
          }
          continue;
        }
        const file = fs.openSync(uris[i], fs.OpenMode.READ_ONLY);
        let buf: ArrayBuffer;
        try {
          const stat = fs.statSync(file.fd);
          buf = new ArrayBuffer(Math.min(stat.size, 8 * 1024 * 1024));
          const n = fs.readSync(file.fd, buf);
          if (n < buf.byteLength) buf = buf.slice(0, n);
        } finally { fs.closeSync(file.fd); }

        const text = SubtitleService.decodeSubtitleBytes(buf);
        const decoded = decodeURIComponent(uris[i]);
        const name = decoded.substring(decoded.lastIndexOf('/') + 1);
        const track = SubtitleEngine.parse(text, name, uris[i]);
        track.rawBytes = buf;
        track.encoding = 'auto';
        if (track.cues.length === 0) continue;
        this.addExternalTrack(track, loaded === 0);
        if (loaded === 0) {
          await this.persistTrack(track, text, 'import');
        }
        loaded++;
      } catch (_e) {
        // Skip unreadable files and continue importing the rest.
      }
    }
    if (loaded > 0) {
      this.enabled = true;
    }
    return loaded;
  }

  /** 卡片 / 继续观看用的短标签：当前启用的外挂字幕语言，没有就用调用方兜底值。 */
  activeSubtitleLabel(fallback: string): string {
    if (!this.enabled) return fallback;
    for (let i = 0; i < this.externalTracks.length; i++) {
      const track = this.externalTracks[i];
      if (this.enabledTrackIds.indexOf(track.id) >= 0) {
        return this.langBadge(track.langTag);
      }
    }
    return fallback;
  }

  // ---------------------------------------------------------------------------
  // Burned-in subtitle occlusion
  // ---------------------------------------------------------------------------

  setMaskEnabled(value: boolean): void {
    this.maskEnabled = value;
    this.maskConfigured = true;
    if (this.host) this.host.syncWatchProgress();
  }

  setMaskRange(yTop: number, yBottom: number): void {
    this.maskYTop = yTop;
    this.maskYBottom = yBottom;
  }

  commitMask(): void {
    this.maskEnabled = true;
    this.maskConfigured = true;
    if (this.host) this.host.syncWatchProgress();
  }

  canDetectBurnedInSubtitle(): boolean {
    return this.host !== null && this.host.isLocalPlayback();
  }

  async detectBurnedInSubtitle(): Promise<boolean> {
    const item = this.mediaItem;
    const host = this.host;
    if (!item || !host || this.detectingMask || !host.isLocalPlayback()) return false;
    this.detectingMask = true;
    try {
      const res = await BurnSubDetector.detect(item.streamUrl, host.getPlaybackDurationMs());
      if (!res) return false;
      this.maskYTop = res.yTop;
      this.maskYBottom = res.yBottom;
      this.maskEnabled = true;
      this.maskConfigured = true;
      host.syncWatchProgress();
      return true;
    } finally {
      this.detectingMask = false;
    }
  }

  saveMaskAsDefault(): void {
    this.store.saveBurnSubMaskDefault(this.maskEnabled).catch((e: Error) => {
      hilog.error(0x0001, 'PrismSub', 'save mask default failed: %{public}s', e.message);
    });
  }

  maskRangeLabel(): string {
    return `顶部 ${Math.round(this.maskYTop * 100)}% · 底部 ${Math.round(this.maskYBottom * 100)}%`;
  }
}
