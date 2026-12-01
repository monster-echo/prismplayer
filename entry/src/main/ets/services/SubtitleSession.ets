import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  ExternalSubtitleTrack,
  MediaItem,
  MediaSource,
  PlayerTrackItem,
  SubtitleChoice,
  SubtitleCue,
  SubtitleLanguageMode,
  SubtitleStyleValues,
  SUBTITLE_SEARCH_LANGUAGES
} from '../common/Types';
import { Formatters } from '../common/Formatters';
import { AppStore } from './AppStore';
import { BurnSubDetector } from './BurnSubDetector';
import { RemoteSourceClient } from './RemoteSourceClient';
import { SubtitleEngine } from './SubtitleEngine';
import { OnlineSubtitleResult, SubtitleService } from './SubtitleService';
import { SubtitleStore } from './SubtitleStore';

/**
 * Player-owned capabilities the subtitle session cannot implement itself.
 * Registered by PlayerPage on attach, cleared on detach.
 */
export class SubtitleSessionHost {
  isLocalPlayback: () => boolean = () => false;
  getPlaybackDurationMs: () => number = () => 0;
  getCacheDir: () => string = () => '';
  /** 持久区目录（context.filesDir）：用户选定的字幕正文写这里，清缓存不会删。 */
  getFilesDir: () => string = () => '';
  applyEmbeddedTrack: (index: number) => boolean = (_index: number) => false;
  clearEmbeddedTrack: (index: number) => void = (_index: number) => {};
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

  @Trace active: boolean = false;
  @Trace mediaItem: MediaItem | null = null;
  @Trace enabled: boolean = true;
  @Trace externalTracks: ExternalSubtitleTrack[] = [];
  @Trace enabledTrackIds: string[] = [];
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
    this.resetRuntime();
    this.host = host;
    this.mediaItem = item;
    this.mediaSource = source;
    this.active = true;
    this.embeddedSupported = engineSupportsEmbedded;
    this.onlineQuery = this.buildMediaSearchQuery();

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
    this.host = null;
    this.mediaItem = null;
    this.mediaSource = undefined;
    this.resetRuntime();
  }

  private resetRuntime(): void {
    this.externalTracks = [];
    this.enabledTrackIds = [];
    this.embeddedTracks = [];
    this.selectedEmbeddedTrack = -1;
    this.delayMs = 0;
    this.translateEnabled = false;
    this.ttsEnabled = false;
    this.onlineResults = [];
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
    SubtitleService.stopSpeaking();
  }

  // ---------------------------------------------------------------------------
  // Track loading / management
  // ---------------------------------------------------------------------------

  private async loadInitialTracks(): Promise<void> {
    const item = this.mediaItem;
    if (!item) return;

    // 上次选定的外挂字幕优先：正文在 filesDir，重启后直接读回，不重新搜索也不重新下载。
    await this.restorePersistedChoice();
    if (this.mediaItem !== item) return;

    // Older library entries may not carry sidecar subtitle metadata yet: probe lazily and write back.
    const forcePlexProbe = this.mediaSource?.type === 'plex';
    if (forcePlexProbe || !(item.subtitleTracks && item.subtitleTracks.length > 0)) {
      const probed = await this.store.probeSubtitlesForItem(item, this.mediaSource, forcePlexProbe);
      if (probed.length > 0) {
        item.subtitleTracks = probed;
      }
    }
    if (this.mediaItem !== item) return;

    if (item.subtitleTracks && item.subtitleTracks.length > 0) {
      const tracks = item.subtitleTracks;
      let loadedSidecars = 0;
      for (let i = 0; i < tracks.length; i++) {
        const t = tracks[i];
        if (!t.url) continue;
        try {
          const content = await RemoteSourceClient.fetchText(t.url, this.mediaSource);
          if (this.mediaItem !== item) return;
          const parsed = SubtitleEngine.parse(content, t.label, t.url);
          hilog.info(0x0001, 'PrismSub', 'sidecar loaded label=%{public}s cues=%{public}d len=%{public}d', t.label, parsed.cues.length, content.length);
          if (parsed.cues.length > 0) {
            this.addExternalTrack(parsed, loadedSidecars === 0 && !this.persistedChoice);
            loadedSidecars++;
          }
        } catch (e) {
          hilog.warn(0x0001, 'PrismSub', 'sidecar failed label=%{public}s path=%{public}s err=%{public}s',
            t.label, t.url.split('?')[0], e instanceof Error ? e.message : String(e));
        }
      }
      if (this.externalTracks.length > 0 && !this.persistedChoice) {
        let chosen = this.externalTracks[0];
        for (let i = 0; i < this.externalTracks.length; i++) {
          if (!/SDH|CC|forced/i.test(this.externalTracks[i].label)) {
            chosen = this.externalTracks[i];
            break;
          }
        }
        this.enabledTrackIds = [chosen.id];
        this.enabled = true;
      }
      return;
    }

    const subUrl = item.subtitleUrl;
    if (!subUrl) return;
    await this.loadSubtitleFromUrl(subUrl, !this.persistedChoice);
  }

  /**
   * 恢复用户上次选定的外挂字幕（在线搜索或本地导入）。
   * 记录还在但正文丢了（装包清理、文件被删）时清掉记录并回落到 sidecar，避免每次启动读死文件。
   */
  private async restorePersistedChoice(): Promise<void> {
    const item = this.mediaItem;
    const host = this.host;
    if (!item || !host) return;
    let choice: SubtitleChoice | null = null;
    try {
      choice = await this.store.loadSubtitleChoice(item.id);
    } catch (e) {
      hilog.warn(0x0001, 'PrismSub', 'read subtitle choice failed: %{public}s', e instanceof Error ? e.message : String(e));
      return;
    }
    if (!choice || this.mediaItem !== item) return;
    const filesDir = host.getFilesDir();
    if (!filesDir) return;

    try {
      const text = SubtitleStore.read(filesDir, choice.file);
      const track = SubtitleEngine.parse(text, choice.label, choice.originUrl);
      if (track.cues.length === 0) {
        throw new Error('字幕正文解析不到内容');
      }
      this.persistedChoice = choice;
      this.persistedTrackId = track.id;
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
        SubtitleStore.remove(filesDir, previous.file);
      }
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
      const content = await RemoteSourceClient.fetchText(url, this.mediaSource);
      if (this.mediaItem !== item) return;
      const slash = url.lastIndexOf('/');
      const name = slash >= 0 ? decodeURIComponent(url.substring(slash + 1)) : '外挂字幕';
      this.addExternalTrack(SubtitleEngine.parse(content, name, url), select);
    } catch (_e) {
      // Non-fatal: playback continues without the sidecar subtitle.
    }
  }

  addExternalTrack(track: ExternalSubtitleTrack, select: boolean = true): void {
    if (this.externalTracks.some(t => t.id === track.id)) return;
    const next = this.externalTracks.slice();
    next.push(track);
    this.externalTracks = next;
    if (select && this.enabledTrackIds.indexOf(track.id) < 0) {
      const ids = this.enabledTrackIds.slice();
      ids.push(track.id);
      this.enabledTrackIds = ids;
    }
  }

  toggleTrackEnabled(id: string): void {
    const idx = this.enabledTrackIds.indexOf(id);
    const next = this.enabledTrackIds.slice();
    if (idx >= 0) {
      next.splice(idx, 1);
    } else {
      next.push(id);
    }
    this.enabledTrackIds = next;
    this.syncPersistedEnabled();
  }

  /** 记住的那条轨被勾选/取消后同步开关，否则下次恢复还是旧状态。 */
  private syncPersistedEnabled(): void {
    const item = this.mediaItem;
    const choice = this.persistedChoice;
    if (!item || !choice || !this.persistedTrackId) return;
    const enabled = this.enabledTrackIds.indexOf(this.persistedTrackId) >= 0;
    if (choice.enabled === enabled) return;
    choice.enabled = enabled;
    this.store.saveSubtitleChoice(item.id, choice).catch((e: Error) => {
      hilog.warn(0x0001, 'PrismSub', 'save subtitle switch failed: %{public}s', e.message);
    });
  }

  removeExternalTrack(id: string): void {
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
    const ok = host.applyEmbeddedTrack(index);
    if (ok) {
      this.selectedEmbeddedTrack = index;
      host.syncWatchProgress();
    }
    return ok;
  }

  clearEmbeddedTrack(): void {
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
    return '未知';
  }

  // ---------------------------------------------------------------------------
  // Timing
  // ---------------------------------------------------------------------------

  setDelayMs(value: number): void {
    const clamped = Math.max(-60000, Math.min(60000, Math.round(value)));
    this.delayMs = clamped;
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

  // ---------------------------------------------------------------------------
  // Cue generation (called by the player tick)
  // ---------------------------------------------------------------------------

  buildActiveCues(positionMs: number, isPlaying: boolean): SubtitleCue[] {
    if (!this.enabled || this.enabledTrackIds.length === 0) {
      this.updateCurrentCueText('');
      return [];
    }

    let merged: SubtitleCue[] = [];
    for (let i = 0; i < this.externalTracks.length; i++) {
      const trk = this.externalTracks[i];
      if (this.enabledTrackIds.indexOf(trk.id) < 0) continue;
      const found = SubtitleEngine.findActiveCues(trk.cues, positionMs, this.delayMs);
      merged = merged.concat(found);
    }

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
    return !results.some((r: OnlineSubtitleResult) => SubtitleService.isExactEpisodeResult(r.title, season, episode));
  }

  async searchOnline(query: string): Promise<number> {
    const clean = (query || '').trim();
    if (!clean || this.onlineSearching) return 0;
    this.onlineSearching = true;
    this.onlineFuzzyFallback = false;
    try {
      const fileName = this.mediaItem ? this.mediaItem.fileName : '';
      const season = this.resolvedSeasonNo();
      const episode = this.resolvedEpisodeNo();
      let effective = clean;
      let results = await SubtitleService.searchAllSubtitles(
        effective,
        fileName,
        this.languageFilter,
        this.store.settings.subdlApiKey,
        season,
        episode
      );
      // Some sources reject "show S01E02" but match "show"; keep the episode token for ranking.
      if (results.length === 0) {
        const simplified = this.simplifySearchQuery(effective);
        if (simplified && simplified !== effective) {
          effective = simplified;
          hilog.info(0x0001, 'PrismSub', 'retry without episode token q=%{public}s', effective);
          results = await SubtitleService.searchAllSubtitles(
            effective,
            fileName,
            this.languageFilter,
            this.store.settings.subdlApiKey,
            season,
            episode
          );
        }
      }
      // Last resort: title-only search; exact-match presence is evaluated below.
      if (results.length === 0 && season > 0 && episode > 0) {
        results = await SubtitleService.searchAllSubtitles(
          effective,
          fileName,
          this.languageFilter,
          this.store.settings.subdlApiKey,
          0,
          0
        );
      }
      this.onlineFuzzyFallback = this.hasOnlyFuzzyResults(results, season, episode);
      this.onlineQuery = clean;
      this.onlineResults = results;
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
      let results = await SubtitleService.searchAllSubtitles(
        query,
        fileName,
        this.languageFilter,
        this.store.settings.subdlApiKey,
        season,
        episode
      );
      if (results.length === 0 && season > 0 && episode > 0) {
        results = await SubtitleService.searchAllSubtitles(
          query,
          fileName,
          this.languageFilter,
          this.store.settings.subdlApiKey,
          0,
          0
        );
      }
      this.onlineFuzzyFallback = this.hasOnlyFuzzyResults(results, season, episode);
      this.onlineQuery = query;
      this.onlineResults = results;
      if (results.length === 0) return null;
      await this.mountOnlineSubtitle(results[0]);
      return results[0];
    } finally {
      this.autoMatching = false;
    }
  }

  async mountOnlineSubtitle(result: OnlineSubtitleResult): Promise<ExternalSubtitleTrack> {
    const cacheDir = this.host ? this.host.getCacheDir() : '';
    let preferred = '';
    if (result.language === 'zh' || result.language === 'zh-en') preferred = 'gb18030';
    else if (result.language === 'en' || result.language === 'es' || result.language === 'fr'
      || result.language === 'de' || result.language === 'it' || result.language === 'pt') preferred = 'windows-1252';
    try {
      const text = await SubtitleService.downloadSubtitleText(result.downloadUrl, cacheDir, preferred);
      const track = SubtitleEngine.parse(text, `${result.langLabel} · ${result.title}`, result.downloadUrl);
      if (track.cues.length === 0) {
        throw new Error(`这条字幕没有可用文本（${text.length} 字符），请换一条结果`);
      }
      hilog.info(0x0001, 'PrismSub', 'online mounted cues=%{public}d textLen=%{public}d', track.cues.length, text.length);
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
    for (let i = 0; i < uris.length; i++) {
      try {
        const file = fs.openSync(uris[i], fs.OpenMode.READ_ONLY);
        const stat = fs.statSync(file.fd);
        const buf = new ArrayBuffer(Math.min(stat.size, 8 * 1024 * 1024));
        fs.readSync(file.fd, buf);
        fs.closeSync(file.fd);

        const text = SubtitleService.decodeSubtitleBytes(buf);
        const decoded = decodeURIComponent(uris[i]);
        const name = decoded.substring(decoded.lastIndexOf('/') + 1);
        const track = SubtitleEngine.parse(text, name, uris[i]);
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
