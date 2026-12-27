import { TmdbCandidate } from '../common/Types';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import prismNative from 'libprismplayer.so';
import { AppConstants, BreakpointType } from '../common/Constants';
import { LibraryScan } from '../common/LibraryScan';
import { Formatters } from '../common/Formatters';
import { ThemeManager } from '../common/ThemeManager';
import {
  AppSettings,
  HiddenFolderRule,
  MediaItem,
  MediaSource,
  MovieVersionGroup,
  MusicAlbum,
  PlayerLaunchParams,
  ProTier,
  RemoteFileEntry,
  RouteRequest,
  SeriesGroup,
  SubtitleChoice,
  SubtitleStyleValues,
  SubtitleTrackOption,
  ThemeMode,
  VaultEntry,
  VaultEntryKind,
  WatchHistoryRecord
} from '../common/Types';
import { CardData, CardSnapshot, CARD_SNAPSHOT_KEY } from './CardSnapshot';
import { CardFormData } from './CardFormData';
import { CardPoster } from './CardPoster';
import { LocalArtwork } from './LocalArtwork';
import { LocalFileClient } from './LocalFileClient';
import { MediaPoster } from './MediaPoster';
import { LocalAccess } from './LocalAccess';
import { LocalStorageUsage } from './LocalStorageUsage';
import { ContinuePayload } from './PlaybackHandoff';
import { CryptoVault } from './CryptoVault';
import { DouyinClient } from './DouyinClient';
import { EmbyClient } from './EmbyClient';
import { IptvClient } from './IptvClient';
import { MediaDatabase } from './MediaDatabase';
import { NfoMetadata, NfoParser } from './NfoParser';
import { PlexClient } from './PlexClient';
import { RemoteSourceClient } from './RemoteSourceClient';
import { SubtitleStore } from './SubtitleStore';
import { TmdbScraper } from './TmdbScraper';
import { WebDavClient } from './WebDavClient';
import { YouTubeClient } from './YouTubeClient';

/** 本机文件探测结果：视频只用时长/分辨率，音乐额外带内嵌标签。 */
interface LocalProbeResult {
  size: number;
  durationMs: number;
  width: number;
  height: number;
  title: string;
  artist: string;
  album: string;
}

@ObservedV2
export class AppStore {
  private static instance: AppStore | null = null;

  static getInstance(): AppStore {
    if (!AppStore.instance) {
      AppStore.instance = new AppStore();
    }
    return AppStore.instance;
  }

  private db: MediaDatabase = new MediaDatabase();
  private context: common.UIAbilityContext | null = null;
  private proxyStarted: boolean = false;
  private posterBackfillRunning: boolean = false;
  private vaultMigrated: boolean = false;
  private cachedSeriesGroups: SeriesGroup[] = [];
  private cachedSeriesMediaRef: MediaItem[] | null = null;
  private cachedSeriesHiddenRef: HiddenFolderRule[] | null = null;
  private cachedSeriesVaultRef: VaultEntry[] | null = null;
  private cachedSeriesUnlocked: boolean = false;
  private cachedMusicAlbums: MusicAlbum[] = [];
  private cachedMusicMediaRef: MediaItem[] | null = null;
  private cachedMusicHiddenRef: HiddenFolderRule[] | null = null;
  private cachedMusicVaultRef: VaultEntry[] | null = null;
  private cachedMusicUnlocked: boolean = false;
  /** 单次扫描可做的本机元数据探测次数：每次都要开 fd，几千首音乐全探测会拖慢扫描。 */
  private localProbeBudget: number = 0;

  @Trace initialized: boolean = false;
  @Trace startupError: string = '';
  retryStartup: () => void = () => {};
  @Trace privacyAccepted: boolean = false;
  @Trace settings: AppSettings = {
    themeMode: 'system',
    subdlApiKey: '',
    cacheBudgetMb: AppConstants.DEFAULT_CACHE_MB,
    preferHardwareDecode: true,
    hardwareSupportedFormats: AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS,
    tmdbApiKey: '',
    tmdbApiHost: AppConstants.DEFAULT_TMDB_HOST,
    tmdbImageBase: AppConstants.DEFAULT_TMDB_IMAGE_BASE,
    autoSkipIntroSec: 0,
    autoSkipOutroSec: 0,
    subtitleFontSizeFp: 20,
    subtitleLanguageMode: 'all',
    subtitleBgEnabled: true,
    subtitleBgOpacityPercent: 35,
    subtitleVerticalOffsetVp: 0,
    burnSubMaskDefault: false,
    proTier: 'free',
    privacyAccepted: false,
    vaultPinCipher: ''
  };
  @Trace sources: MediaSource[] = [];
  @Trace mediaItems: MediaItem[] = [];
  @Trace watchHistory: WatchHistoryRecord[] = [];
  @Trace hiddenFolders: HiddenFolderRule[] = [];
  @Trace vaultEntries: VaultEntry[] = [];
  @Trace vaultUnlocked: boolean = false;
  @Trace posterStatus: string = '';
  @Trace repairingPosters: boolean = false;
  private scanIndex: Map<string, MediaItem> = new Map<string, MediaItem>();
  private scanSkipped: number = 0;
  @Trace isScanning: boolean = false;
  @Trace scanStatusText: string = '';
  @Trace scanSourceId: string = '';
  @Trace scanIssue: 'none' | 'empty' | 'partial' | 'failed' = 'none';
  private skippedDirectories: number = 0;
  @Trace proxyPort: number = 0;
  @Trace pendingLaunchItem: MediaItem | null = null;
  /** 卡片 / 快捷方式 / 分享链接 / 系统菜单唤起播放时，等待 UI 侧接手的请求。 */
  @Trace pendingPlayerLaunch: PlayerLaunchParams | null = null;
  @Trace pendingTab: number = -1;
  @Trace pendingRoute: RouteRequest | null = null;
  private launchHandler: ((params: PlayerLaunchParams) => void) | null = null;
  private tabHandler: ((index: number) => void) | null = null;
  private routeHandler: ((req: RouteRequest) => void) | null = null;
  /** 当前播放现场，供 UIAbility.onContinue 读取后跨端迁移。 */
  private livePlayback: ContinuePayload | null = null;
  @Trace currentBreakpoint: BreakpointType = 'sm';
  @Trace isLandscape: boolean = false;
  /** 窗口逻辑尺寸（vp）。页面据此决定内容宽度上限与分栏，而不是各写一套百分比。 */
  @Trace windowWidthVp: number = 360;
  @Trace windowHeightVp: number = 780;

  get isPro(): boolean {
    return this.settings.proTier !== 'free';
  }

  startupFailed(message: string): void {
    this.initialized = false;
    this.startupError = /corrupt|数据库损坏/i.test(message)
      ? '系统报告影库数据库损坏，暂时无法读取。重试会重新打开影库，不会清空数据。'
      : '暂时无法加载影库，请检查设备可用空间后重试。';
  }

  async init(context: common.UIAbilityContext): Promise<void> {
    this.startupError = '';
    this.context = context;
    await this.db.init(context);
    this.settings = await this.db.loadSettings();
    this.privacyAccepted = this.settings.privacyAccepted;
    if (this.privacyAccepted) {
      await this.bootstrapAfterConsent();
    }
    this.initialized = true;
  }

  async acceptPrivacyPolicy(): Promise<void> {
    this.privacyAccepted = true;
    this.settings = {
      themeMode: this.settings.themeMode,
      subdlApiKey: this.settings.subdlApiKey,
      cacheBudgetMb: this.settings.cacheBudgetMb,
      preferHardwareDecode: this.settings.preferHardwareDecode,
      hardwareSupportedFormats: this.settings.hardwareSupportedFormats || AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS,
      tmdbApiKey: this.settings.tmdbApiKey,
      tmdbApiHost: this.settings.tmdbApiHost,
      tmdbImageBase: this.settings.tmdbImageBase,
      autoSkipIntroSec: this.settings.autoSkipIntroSec,
      autoSkipOutroSec: this.settings.autoSkipOutroSec,
      subtitleFontSizeFp: this.settings.subtitleFontSizeFp,
      subtitleLanguageMode: this.settings.subtitleLanguageMode,
      subtitleBgEnabled: this.settings.subtitleBgEnabled,
      subtitleBgOpacityPercent: this.settings.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: this.settings.subtitleVerticalOffsetVp,
      burnSubMaskDefault: this.settings.burnSubMaskDefault,
      proTier: this.settings.proTier,
      privacyAccepted: true,
      vaultPinCipher: this.settings.vaultPinCipher || ''
    };
    await this.db.saveSettings(this.settings);
    await this.bootstrapAfterConsent();
    // 升级后首次确认新版隐私政策时，已有影库也能补图，无需进入设置。
    this.repairPosters().catch(() => {});
  }

  private async bootstrapAfterConsent(): Promise<void> {
    this.ensureNativeProxy();
    // 本机存储和 NAS / 网盘一样是常驻片源：先建好空壳，片源管理里永远能看到入口
    await this.ensureLocalSource();
    await this.reloadAllData();
    // 本机视频的持久授权必须每次启动重新激活，否则条目全部打不开
    this.activateLocalPermissions().catch(() => {});
    this.backfillLocalPosters(12).catch(() => {});
    await this.purgeLegacyOfflineCopies();
    await this.purgeLegacyDemoLibrary();
    await this.purgeOrphanHistory();
  }

  /**
   * 旧版本首次启动会写入 3 部演示片（source_id = demo_showcase）。应用市场要求正式版本
   * 不得内置测试数据，这里在升级安装时清掉遗留条目与其观看历史；没有残留直接返回。
   */
  private async purgeLegacyDemoLibrary(): Promise<void> {
    const hasDemo = this.mediaItems.some((m: MediaItem) => m.sourceId === 'demo_showcase');
    if (!hasDemo) return;
    await this.db.deleteSource('demo_showcase');
    this.mediaItems = await this.db.listMediaItems();
    this.watchHistory = await this.db.listWatchHistory();
    await this.refreshCardSnapshot();
  }

  /**
   * 旧版本会把远端片源复制到 app 沙箱（filesDir/saved_videos）。
   * 现在只索引/读取手机上的原文件，这里清掉遗留副本和指向它们的条目，避免继续占空间。
   */
  private async purgeLegacyOfflineCopies(): Promise<void> {
    if (!this.context) return;
    const dir = `${this.context.filesDir}/saved_videos`;
    let exists = false;
    try {
      exists = fs.accessSync(dir);
    } catch (_e) {
      exists = false;
    }
    if (!exists) return;
    const ids: string[] = [];
    for (let i = 0; i < this.mediaItems.length; i++) {
      if (this.mediaItems[i].streamUrl.startsWith(`${dir}/`)) {
        ids.push(this.mediaItems[i].id);
      }
    }
    AppStore.removeDirContents(dir, 0);
    try {
      fs.rmdirSync(dir);
    } catch (_e) {
      // Ignore
    }
    if (ids.length > 0) {
      await this.removeSubtitleFiles(ids);
      await this.db.deleteMediaItems(ids);
      await this.db.deleteWatchHistoryItems(ids);
      await this.reloadAllData();
    }
    hilog.info(0x0001, 'PrismStorage', 'legacy offline copies purged items=%{public}d', ids.length);
  }

  /** 条目被清空/移除后，观看记录里可能留下点不开的孤儿，启动时一并清掉。 */
  private async purgeOrphanHistory(): Promise<void> {
    const alive = new Set<string>(this.mediaItems.map(m => m.id));
    const orphans: string[] = [];
    for (let i = 0; i < this.watchHistory.length; i++) {
      if (!alive.has(this.watchHistory[i].itemId)) orphans.push(this.watchHistory[i].itemId);
    }
    if (orphans.length === 0) return;
    await this.db.deleteWatchHistoryItems(orphans);
    this.watchHistory = await this.db.listWatchHistory();
    await this.refreshCardSnapshot();
  }

  /** 为本机条目补齐封面：失败时保持占位图，绝不影响播放。 */
  private async backfillLocalPosters(limit: number): Promise<void> {
    if (!this.context || this.posterBackfillRunning) return;
    this.posterBackfillRunning = true;
    try {
      const pending: MediaItem[] = [];
      for (let i = 0; i < this.mediaItems.length && pending.length < limit; i++) {
        const it = this.mediaItems[i];
        if (it.sourceType === 'local' && !it.posterUrl) pending.push(it);
      }
      if (pending.length === 0) return;
      let changed = false;
      for (let i = 0; i < pending.length; i++) {
        const poster = await MediaPoster.ensure(this.context, pending[i]);
        if (poster) {
          pending[i].posterUrl = poster;
          changed = true;
        }
      }
      if (changed) {
        await this.db.upsertMediaItems(pending.filter((it: MediaItem) => it.posterUrl.length > 0));
        await this.reloadAllData();
      }
    } finally {
      this.posterBackfillRunning = false;
    }
  }

  ensureNativeProxy(): number {
    if (this.proxyStarted && this.proxyPort > 0) {
      return this.proxyPort;
    }
    try {
      prismNative.setHttpsFetchHandler(
        (reqId: number, url: string, authHeader: string, rangeStart: number, rangeEnd: number, allowInsecure: boolean) => {
          WebDavClient.fetchRangeChunkForNative(url, authHeader, rangeStart, rangeEnd, allowInsecure)
            .then((res) => {
              prismNative.resolveHttpsChunk(
                reqId,
                res.statusCode,
                res.totalSize,
                res.contentType,
                res.redirectUrl,
                res.data
              );
            })
            .catch(() => {
              prismNative.resolveHttpsChunk(reqId, 0, -1, 'application/octet-stream', '', new ArrayBuffer(0));
            });
        }
      );
      const diskDir = this.context ? `${this.context.filesDir}/media_cache` : '';
      this.proxyPort = prismNative.startStreamProxy(64, diskDir, 2048);
      this.proxyStarted = this.proxyPort > 0;
    } catch (_e) {
      this.proxyPort = 0;
    }
    return this.proxyPort;
  }

  async reloadAllData(): Promise<void> {
    const results = await Promise.all([
      this.db.listSources(),
      this.db.listMediaItems(),
      this.db.listWatchHistory(),
      this.db.listHiddenFolders(),
      this.db.listVaultEntries()
    ]);
    // 同一同步微任务内批量赋值，让 ArkUI V2 合并为单次刷新，避免连续 5 次全树重绘导致下拉刷新卡顿
    this.sources = results[0];
    this.mediaItems = results[1];
    const byId = new Map<string, MediaItem>();
    for (const movie of this.mediaItems) byId.set(movie.id, movie);
    for (const rec of results[2]) {
      const movie = byId.get(rec.itemId);
      if (movie) {
        rec.posterUrl = movie.posterUrl;
        rec.title = movie.title;
      }
    }
    this.watchHistory = results[2];
    this.hiddenFolders = results[3];
    this.vaultEntries = results[4];
    if (!this.vaultMigrated) {
      this.vaultMigrated = true;
      await this.migrateFolderRulesToVault();
    }
    this.refreshCardSnapshot().catch(() => {});
  }

  // ---------------------------------------------------------------- 播放唤起

  /**
   * UI 层注册「请开始播放」的接手方。冷启动时 AppStore 可能先于页面就绪，
   * 这里保留待办并在注册瞬间立刻补发，避免卡片/快捷方式点进来没有反应。
   */
  registerLaunchHandler(handler: (params: PlayerLaunchParams) => void): void {
    this.launchHandler = handler;
    const pending = this.pendingPlayerLaunch;
    if (pending) {
      this.pendingPlayerLaunch = null;
      handler(pending);
    }
  }

  /** 通用页面跳转：分享扩展之类的外部来源只需要说「去哪个页面、带什么参数」。 */
  registerRouteHandler(handler: (req: RouteRequest) => void): void {
    this.routeHandler = handler;
    const pending = this.pendingRoute;
    if (pending) {
      this.pendingRoute = null;
      handler(pending);
    }
  }

  requestRoute(url: string, params: Object): void {
    const req: RouteRequest = { url, params };
    if (this.routeHandler) {
      this.routeHandler(req);
    } else {
      this.pendingRoute = req;
    }
  }

  registerTabHandler(handler: (index: number) => void): void {
    this.tabHandler = handler;
    const pending = this.pendingTab;
    if (pending >= 0) {
      this.pendingTab = -1;
      handler(pending);
    }
  }

  requestTab(index: number): void {
    if (this.tabHandler) {
      this.tabHandler(index);
    } else {
      this.pendingTab = index;
    }
  }

  setLivePlayback(payload: ContinuePayload | null): void {
    this.livePlayback = payload;
  }

  getLivePlayback(): ContinuePayload | null {
    return this.livePlayback;
  }

  private requestPlayerLaunch(params: PlayerLaunchParams): void {
    if (this.launchHandler) {
      this.launchHandler(params);
    } else {
      this.pendingPlayerLaunch = params;
    }
  }

  findMediaItemById(itemId: string): MediaItem | undefined {
    return this.mediaItems.find(m => m.id === itemId);
  }

  private launchParamsFor(item: MediaItem, positionMs: number, rate: number): PlayerLaunchParams {
    const source = this.sources.find(s => s.id === item.sourceId);
    return { item, source, startPositionMs: positionMs, playbackRate: rate };
  }

  /** 指定条目 + 进度起播（卡片、快捷方式、App Linking 共用）。 */
  async requestResumePlayback(itemId: string, positionMs: number): Promise<boolean> {
    const item = this.findMediaItemById(itemId);
    if (!item) return false;
    const hist = this.getHistoryForItem(itemId);
    const rate = hist && hist.playbackRate > 0 ? hist.playbackRate : 1.0;
    const startMs = positionMs > 0 ? positionMs : (hist ? hist.positionMs : 0);
    this.requestPlayerLaunch(this.launchParamsFor(item, startMs, rate));
    return true;
  }

  /** 「继续观看」：取卡片的同一条策略，隐私条目永不命中。 */
  async requestContinueWatching(): Promise<boolean> {
    const concealed = this.concealedIds();
    for (let i = 0; i < this.watchHistory.length; i++) {
      const rec = this.watchHistory[i];
      if (rec.finished || rec.durationMs <= 0) continue;
      if (concealed.has(rec.itemId)) continue;
      return await this.requestResumePlayback(rec.itemId, rec.positionMs);
    }
    return false;
  }

  /** 服务卡片走的隐私判定集合：不看 vaultUnlocked，桌面属于公共区域。 */
  private concealedIds(): Set<string> {
    const ids = new Set<string>();
    for (let i = 0; i < this.mediaItems.length; i++) {
      const it = this.mediaItems[i];
      if (this.isPathRuleHidden(it.sourceId, it.remotePath) || this.isContentVaultHidden(it)) {
        ids.add(it.id);
      }
    }
    return ids;
  }

  /** 把「继续观看」算好写进 preferences，卡片进程只读这一份。 */
  async refreshCardSnapshot(): Promise<void> {
    const videoHistory = this.watchHistory.filter(h => !this.isTrackItemId(h.itemId));
    const data: CardData = CardSnapshot.build(videoHistory, this.concealedIds());
    // 先落文字版本：这条路径在启动/每次进度保存时都会跑，不能被网络图拖住
    await this.db.setStringPref(CARD_SNAPSHOT_KEY, CardSnapshot.toJson(data));
    if (!data.hasData) return;
    this.hydrateCardPoster(data).catch(() => {});
  }

  /** 海报是加分项：download 失败或超时就保持纯文字卡片。 */
  private async hydrateCardPoster(data: CardData): Promise<void> {
    if (!this.context) return;
    if (CardPoster.isUsable(data.posterUrl)) {
      const path: string = await CardPoster.ensure(this.context, data.posterUrl);
      if (path) {
        data.posterPath = path;
        data.hasPoster = true;
        await this.db.setStringPref(CARD_SNAPSHOT_KEY, CardSnapshot.toJson(data));
      }
    }
    // 桌面已添加卡片时立刻推送，不必等用户重新添加或系统定时刷新
    await CardFormData.push(this.context, data);
  }

  async getNumberPref(key: string, def: number): Promise<number> {
    return await this.db.getNumberPref(key, def);
  }

  async setNumberPref(key: string, value: number): Promise<void> {
    await this.db.setNumberPref(key, value);
  }

  hasVaultPattern(): boolean {
    return !!this.settings.vaultPinCipher;
  }

  async setVaultPattern(newPattern: string): Promise<void> {
    const clean = newPattern.trim();
    const cipher = clean ? await CryptoVault.encrypt(clean) : '';
    await this.updateSettings({
      themeMode: this.settings.themeMode,
      subdlApiKey: this.settings.subdlApiKey,
      cacheBudgetMb: this.settings.cacheBudgetMb,
      preferHardwareDecode: this.settings.preferHardwareDecode,
      hardwareSupportedFormats: this.settings.hardwareSupportedFormats,
      tmdbApiKey: this.settings.tmdbApiKey,
      tmdbApiHost: this.settings.tmdbApiHost,
      tmdbImageBase: this.settings.tmdbImageBase,
      autoSkipIntroSec: this.settings.autoSkipIntroSec,
      autoSkipOutroSec: this.settings.autoSkipOutroSec,
      subtitleFontSizeFp: this.settings.subtitleFontSizeFp,
      subtitleLanguageMode: this.settings.subtitleLanguageMode,
      subtitleBgEnabled: this.settings.subtitleBgEnabled,
      subtitleBgOpacityPercent: this.settings.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: this.settings.subtitleVerticalOffsetVp,
      burnSubMaskDefault: this.settings.burnSubMaskDefault,
      proTier: this.settings.proTier,
      privacyAccepted: this.settings.privacyAccepted,
      vaultPinCipher: cipher
    });
  }

  async verifyVaultPattern(candidate: string): Promise<boolean> {
    if (!this.settings.vaultPinCipher) return false;
    const stored = await CryptoVault.decrypt(this.settings.vaultPinCipher);
    return stored.length > 0 && stored === candidate.trim();
  }

  async unlockVault(pattern: string): Promise<boolean> {
    const ok = await this.verifyVaultPattern(pattern);
    if (ok) {
      this.vaultUnlocked = true;
    }
    return ok;
  }

  lockVault(): void {
    this.vaultUnlocked = false;
  }

  private normalizeRelPath(path: string): string {
    let p = (path || '/').replace(/\\/g, '/').trim();
    if (!p.startsWith('/')) p = '/' + p;
    return p.replace(/\/+$/, '') || '/';
  }

  isPathRuleHidden(sourceId: string, remotePath: string): boolean {
    const normTarget = this.normalizeRelPath(remotePath);
    for (let i = 0; i < this.hiddenFolders.length; i++) {
      const rule = this.hiddenFolders[i];
      if (rule.sourceId !== sourceId) continue;
      const normRule = this.normalizeRelPath(rule.folderPath);
      if (normTarget === normRule || normTarget.startsWith(normRule + '/')) {
        return true;
      }
    }
    return false;
  }

  shouldConcealPath(sourceId: string, remotePath: string): boolean {
    if (this.vaultUnlocked) return false;
    return this.isPathRuleHidden(sourceId, remotePath);
  }

  private cachedVisibleMediaRef: MediaItem[] | null = null;
  private cachedVisibleHiddenRef: HiddenFolderRule[] | null = null;
  private cachedVisibleVaultRef: VaultEntry[] | null = null;
  private cachedVisibleUnlocked: boolean = false;
  private cachedVisibleMedia: MediaItem[] = [];

  getVisibleMediaItems(): MediaItem[] {
    if (
      this.cachedVisibleMediaRef === this.mediaItems &&
      this.cachedVisibleHiddenRef === this.hiddenFolders &&
      this.cachedVisibleVaultRef === this.vaultEntries &&
      this.cachedVisibleUnlocked === this.vaultUnlocked
    ) {
      return this.cachedVisibleMedia;
    }
    const result = this.mediaItems.filter(it => !LibraryScan.legacyExtra(it) &&
      (this.vaultUnlocked || (!this.shouldConcealPath(it.sourceId, it.remotePath) && !this.isContentVaultHidden(it))));
    this.cachedVisibleMediaRef = this.mediaItems;
    this.cachedVisibleHiddenRef = this.hiddenFolders;
    this.cachedVisibleVaultRef = this.vaultEntries;
    this.cachedVisibleUnlocked = this.vaultUnlocked;
    this.cachedVisibleMedia = result;
    return result;
  }

  getHiddenMediaItems(): MediaItem[] {
    if (!this.vaultUnlocked) {
      return [];
    }
    return this.mediaItems.filter(it => this.isPathRuleHidden(it.sourceId, it.remotePath) || this.isContentVaultHidden(it));
  }

  /** 内容级保险库隐藏判断：剧集按 seriesKey 全集隐藏，电影按条目 ID 精确隐藏。 */
  isContentVaultHidden(item: MediaItem): boolean {
    for (let i = 0; i < this.vaultEntries.length; i++) {
      const entry = this.vaultEntries[i];
      if (entry.kind === 'folder') continue;
      if (entry.kind === 'series' && item.mediaType === 'episode' && entry.targetKey === item.seriesKey) {
        return true;
      }
      if (entry.kind === 'movie' && entry.targetKey === item.id) {
        return true;
      }
    }
    return false;
  }

  /** 隐藏一部剧集（按 seriesKey，跨季跨目录）或一部电影（按条目 ID）。 */
  async hideToVault(item: MediaItem): Promise<void> {
    const isSeries = item.mediaType === 'episode';
    const targetKey = isSeries ? item.seriesKey : item.id;
    if (!targetKey) return;
    const id = `${item.sourceId}::${isSeries ? 'series' : 'movie'}::${targetKey}`;
    if (this.vaultEntries.some(v => v.id === id)) return;
    await this.db.upsertVaultEntry({
      id,
      sourceId: item.sourceId,
      kind: isSeries ? 'series' : 'movie',
      targetKey,
      title: isSeries ? (item.seriesTitle || item.title) : item.title,
      posterUrl: item.posterUrl || '',
      createdAt: Date.now()
    });
    this.vaultEntries = await this.db.listVaultEntries();
    await this.reloadAllData();
  }

  /** 目录级快捷隐藏：写路径规则（沿用旧过滤），同时登记一条 folder 保险库条目。 */
  async hideFolderToVault(sourceId: string, folderPath: string, folderName: string): Promise<void> {
    const norm = this.normalizeRelPath(folderPath);
    await this.hideFolder(sourceId, folderPath, folderName);
    const id = `${sourceId}::folder::${norm}`;
    if (this.vaultEntries.some(v => v.id === id)) return;
    await this.db.upsertVaultEntry({
      id,
      sourceId,
      kind: 'folder',
      targetKey: norm,
      title: folderName || norm,
      posterUrl: '',
      createdAt: Date.now()
    });
    this.vaultEntries = await this.db.listVaultEntries();
    await this.reloadAllData();
  }

  /** 取消一条保险库条目；folder 类型同时删除底层路径规则。 */
  async unhideVaultEntry(entry: VaultEntry): Promise<void> {
    if (entry.kind === 'folder') {
      const ruleId = `${entry.sourceId}::${entry.targetKey}`;
      await this.db.deleteHiddenFolder(ruleId);
      this.hiddenFolders = await this.db.listHiddenFolders();
    }
    await this.db.deleteVaultEntry(entry.id);
    this.vaultEntries = await this.db.listVaultEntries();
    await this.refreshCardSnapshot();
  }

  /** 旧文件夹规则一次性迁移为 folder 保险库条目（幂等）。 */
  private async migrateFolderRulesToVault(): Promise<void> {
    let changed = false;
    for (let i = 0; i < this.hiddenFolders.length; i++) {
      const rule = this.hiddenFolders[i];
      const id = `folder::${rule.id}`;
      if (this.vaultEntries.some(v => v.id === id)) continue;
      await this.db.upsertVaultEntry({
        id,
        sourceId: rule.sourceId,
        kind: 'folder',
        targetKey: rule.folderPath,
        title: rule.folderName,
        posterUrl: '',
        createdAt: rule.createdAt
      });
      changed = true;
    }
    if (changed) {
      this.vaultEntries = await this.db.listVaultEntries();
    }
  }

  getFavoriteMediaItems(): MediaItem[] {
    return this.getVisibleMediaItems().filter(it => it.isFavorite === true);
  }

  async toggleFavorite(itemId: string): Promise<boolean> {
    const idx = this.mediaItems.findIndex(it => it.id === itemId);
    if (idx < 0) return false;
    const item = this.mediaItems[idx];
    const nextFav = !item.isFavorite;
    item.isFavorite = nextFav;
    await this.db.upsertMediaItems([item]);
    this.mediaItems = await this.db.listMediaItems();
    return nextFav;
  }

  private cachedVisibleHistoryRef: WatchHistoryRecord[] | null = null;
  private cachedVisibleHistoryMediaRef: MediaItem[] | null = null;
  private cachedVisibleHistoryHiddenRef: HiddenFolderRule[] | null = null;
  private cachedVisibleHistoryVaultRef: VaultEntry[] | null = null;
  private cachedVisibleHistoryUnlocked: boolean = false;
  private cachedVisibleHistory: WatchHistoryRecord[] = [];

  getVisibleWatchHistory(): WatchHistoryRecord[] {
    if (
      this.cachedVisibleHistoryRef === this.watchHistory &&
      this.cachedVisibleHistoryMediaRef === this.mediaItems &&
      this.cachedVisibleHistoryHiddenRef === this.hiddenFolders &&
      this.cachedVisibleHistoryVaultRef === this.vaultEntries &&
      this.cachedVisibleHistoryUnlocked === this.vaultUnlocked
    ) {
      return this.cachedVisibleHistory;
    }
    const videoHistory = this.watchHistory.filter(h => !this.isTrackItemId(h.itemId));
    let result: WatchHistoryRecord[];
    if (this.vaultUnlocked || (this.hiddenFolders.length === 0 && this.vaultEntries.length === 0)) {
      const existing = new Set<string>(this.mediaItems.map(m => m.id));
      result = videoHistory.filter(h => existing.has(h.itemId));
    } else {
      const visibleIds = new Set<string>(this.getVisibleMediaItems().map(m => m.id));
      result = videoHistory.filter(h => visibleIds.has(h.itemId));
    }
    this.cachedVisibleHistoryRef = this.watchHistory;
    this.cachedVisibleHistoryMediaRef = this.mediaItems;
    this.cachedVisibleHistoryHiddenRef = this.hiddenFolders;
    this.cachedVisibleHistoryVaultRef = this.vaultEntries;
    this.cachedVisibleHistoryUnlocked = this.vaultUnlocked;
    this.cachedVisibleHistory = result;
    return result;
  }

  /** 音乐历史不进入「最近观看 / 继续观看」与桌面卡片，视频链路只认视频。 */
  isTrackItemId(itemId: string): boolean {
    if (!itemId) return false;
    if (itemId.startsWith('track_')) return true;
    const item = this.mediaItems.find(m => m.id === itemId);
    return !!item && item.mediaType === 'track';
  }

  isTrackItem(item: MediaItem | null | undefined): boolean {
    return !!item && item.mediaType === 'track';
  }

  async hideFolder(sourceId: string, folderPath: string, folderName: string): Promise<void> {
    const norm = this.normalizeRelPath(folderPath);
    const id = `${sourceId}::${norm}`;
    await this.db.upsertHiddenFolder({
      id,
      sourceId,
      folderPath: norm,
      folderName: folderName || norm,
      createdAt: Date.now()
    });
    this.hiddenFolders = await this.db.listHiddenFolders();
  }

  async unhideFolder(ruleId: string): Promise<void> {
    await this.db.deleteHiddenFolder(ruleId);
    this.hiddenFolders = await this.db.listHiddenFolders();
    await this.db.deleteVaultEntry(`folder::${ruleId}`);
    this.vaultEntries = await this.db.listVaultEntries();
    await this.reloadAllData();
  }

  async updateSettings(next: AppSettings): Promise<void> {
    this.settings = next;
    await this.db.saveSettings(next);
  }

  /** 写入买断等级（IAP 支付成功或恢复购买后调用）。 */
  async applyProTier(tier: ProTier): Promise<void> {
    if (this.settings.proTier === tier) return;
    const s = this.settings;
    await this.updateSettings({
      themeMode: s.themeMode,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: s.tmdbApiKey,
      tmdbApiHost: s.tmdbApiHost,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: s.autoSkipIntroSec,
      autoSkipOutroSec: s.autoSkipOutroSec,
      subtitleFontSizeFp: s.subtitleFontSizeFp,
      subtitleLanguageMode: s.subtitleLanguageMode,
      subtitleBgEnabled: s.subtitleBgEnabled,
      subtitleBgOpacityPercent: s.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: s.subtitleVerticalOffsetVp,
      burnSubMaskDefault: s.burnSubMaskDefault,
      subdlApiKey: s.subdlApiKey,
      proTier: tier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher || ''
    });
  }

  /** 跳过片头/片尾的秒数（0 = 关闭），全局默认，作用于剧集。 */
  async saveSkipDefaults(introSec: number, outroSec: number): Promise<void> {
    const s = this.settings;
    await this.updateSettings({
      themeMode: s.themeMode,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: s.tmdbApiKey,
      tmdbApiHost: s.tmdbApiHost,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: introSec,
      autoSkipOutroSec: outroSec,
      subtitleFontSizeFp: s.subtitleFontSizeFp,
      subtitleLanguageMode: s.subtitleLanguageMode,
      subtitleBgEnabled: s.subtitleBgEnabled,
      subtitleBgOpacityPercent: s.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: s.subtitleVerticalOffsetVp,
      burnSubMaskDefault: s.burnSubMaskDefault,
      subdlApiKey: s.subdlApiKey,
      proTier: s.proTier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher
    });
  }

  /**
   * Centralized write path for subtitle appearance defaults.
   * Keeps the player style screen and the settings page on one source of truth.
   */
  async saveSubtitleDefaults(style: SubtitleStyleValues): Promise<void> {
    const s = this.settings;
    await this.updateSettings({
      themeMode: s.themeMode,
      subdlApiKey: s.subdlApiKey,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: s.tmdbApiKey,
      tmdbApiHost: s.tmdbApiHost,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: s.autoSkipIntroSec,
      autoSkipOutroSec: s.autoSkipOutroSec,
      subtitleFontSizeFp: style.fontSizeFp,
      subtitleLanguageMode: style.languageMode,
      subtitleBgEnabled: style.bgEnabled,
      subtitleBgOpacityPercent: style.bgOpacityPercent,
      subtitleVerticalOffsetVp: style.verticalOffsetVp,
      burnSubMaskDefault: s.burnSubMaskDefault,
      proTier: s.proTier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher || ''
    });
  }

  async saveBurnSubMaskDefault(enabled: boolean): Promise<void> {
    const s = this.settings;
    await this.updateSettings({
      themeMode: s.themeMode,
      subdlApiKey: s.subdlApiKey,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: s.tmdbApiKey,
      tmdbApiHost: s.tmdbApiHost,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: s.autoSkipIntroSec,
      autoSkipOutroSec: s.autoSkipOutroSec,
      subtitleFontSizeFp: s.subtitleFontSizeFp,
      subtitleLanguageMode: s.subtitleLanguageMode,
      subtitleBgEnabled: s.subtitleBgEnabled,
      subtitleBgOpacityPercent: s.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: s.subtitleVerticalOffsetVp,
      burnSubMaskDefault: enabled,
      proTier: s.proTier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher || ''
    });
  }

  async setThemeMode(mode: ThemeMode): Promise<void> {
    const s = this.settings;
    await this.updateSettings({
      themeMode: mode,
      subdlApiKey: s.subdlApiKey,
      cacheBudgetMb: s.cacheBudgetMb,
      preferHardwareDecode: s.preferHardwareDecode,
      hardwareSupportedFormats: s.hardwareSupportedFormats,
      tmdbApiKey: s.tmdbApiKey,
      tmdbApiHost: s.tmdbApiHost,
      tmdbImageBase: s.tmdbImageBase,
      autoSkipIntroSec: s.autoSkipIntroSec,
      autoSkipOutroSec: s.autoSkipOutroSec,
      subtitleFontSizeFp: s.subtitleFontSizeFp,
      subtitleLanguageMode: s.subtitleLanguageMode,
      subtitleBgEnabled: s.subtitleBgEnabled,
      subtitleBgOpacityPercent: s.subtitleBgOpacityPercent,
      subtitleVerticalOffsetVp: s.subtitleVerticalOffsetVp,
      burnSubMaskDefault: s.burnSubMaskDefault,
      proTier: s.proTier,
      privacyAccepted: s.privacyAccepted,
      vaultPinCipher: s.vaultPinCipher || ''
    });
    ThemeManager.applyMode(mode);
  }

  canAddSource(): boolean {
    if (this.isPro) return true;
    // 本机存储是系统能力内置项，不占用免费版的网络片源名额
    return this.sources.filter(s => s.type !== 'local').length < AppConstants.FREE_MAX_SOURCES;
  }

  getAppContext(): common.UIAbilityContext | null {
    return this.context;
  }

  // ---------------------------------------------------------------- 本机存储片源

  getLocalSource(): MediaSource | undefined {
    return this.sources.find(s => s.type === 'local' || s.id === AppConstants.LOCAL_SOURCE_ID);
  }

  /**
   * 本机片源单例：固定 id=local_device，历史版本导入的条目已经挂着这个 sourceId，
   * 因此升级后不用迁移数据就能直接被「片源管理 → 本机存储」接管。
   */
  async ensureLocalSource(rootUri: string = ''): Promise<MediaSource> {
    let existing = this.getLocalSource();
    if (!existing) {
      // 启动早期 this.sources 还没加载完：必须先查库，否则会把已选好的根目录用空值覆盖掉
      const all = await this.db.listSources();
      this.sources = all;
      existing = all.find(s => s.type === 'local' || s.id === AppConstants.LOCAL_SOURCE_ID);
    }
    if (existing) {
      if (rootUri && existing.rootPath !== rootUri) {
        existing.rootPath = rootUri;
        existing.baseUrl = rootUri;
        await this.db.upsertSource(existing);
        this.sources = await this.db.listSources();
      }
      return existing;
    }
    const created: MediaSource = {
      id: AppConstants.LOCAL_SOURCE_ID,
      name: AppConstants.LOCAL_SOURCE_NAME,
      type: 'local',
      baseUrl: rootUri,
      rootPath: rootUri,
      username: '',
      password: '',
      allowInsecureTls: false,
      cacheAlist302: false,
      createdAt: Date.now(),
      lastScannedAt: 0
    };
    await this.db.upsertSource(created);
    this.sources = await this.db.listSources();
    return created;
  }

  async saveSource(source: MediaSource): Promise<void> {
    await this.db.upsertSource(source);
    this.sources = await this.db.listSources();
  }

  async deleteSource(sourceId: string): Promise<void> {
    const ids: string[] = [];
    for (let i = 0; i < this.mediaItems.length; i++) {
      if (this.mediaItems[i].sourceId === sourceId) ids.push(this.mediaItems[i].id);
    }
    await this.removeSubtitleFiles(ids);
    await this.db.deleteSource(sourceId);
    if (this.scanSourceId === sourceId) {
      this.scanSourceId = '';
      this.scanIssue = 'none';
      this.scanStatusText = '';
    }
    await this.reloadAllData();
  }

  /** 清空本机影库条目：保留「本机存储」片源与已选文件夹，只删索引，不动本机文件。 */
  async clearLocalLibrary(): Promise<void> {
    const src = this.getLocalSource();
    if (!src) return;
    await this.clearSourceIndex(src.id);
    this.scanStatusText = '已清空本机影库条目，不影响本机文件';
  }

  async clearSourceIndex(sourceId: string): Promise<void> {
    const ids: string[] = [];
    for (let i = 0; i < this.mediaItems.length; i++) {
      if (this.mediaItems[i].sourceId === sourceId) ids.push(this.mediaItems[i].id);
    }
    await this.removeSubtitleFiles(ids);
    await this.db.clearSourceMediaItems(sourceId);
    if (ids.length > 0) await this.db.deleteWatchHistoryItems(ids);
    await this.reloadAllData();
    this.scanIssue = 'none';
    this.scanSourceId = '';
    this.scanStatusText = '已清理该片源本地影库索引';
  }

  sourceItemCount(sourceId: string): number {
    let count = 0;
    for (let i = 0; i < this.mediaItems.length; i++) {
      if (this.mediaItems[i].sourceId === sourceId && !LibraryScan.legacyExtra(this.mediaItems[i])) count++;
    }
    return count;
  }

  async scanSource(source: MediaSource): Promise<number> {
    if (this.isScanning) return 0;
    this.scanSourceId = source.id;
    this.scanIssue = 'none';
    this.skippedDirectories = 0;
    this.scanSkipped = 0;
    this.scanIndex.clear();
    for (const item of this.mediaItems) {
      if (item.sourceId === source.id) this.scanIndex.set(item.id, item);
    }
    this.isScanning = true;
    this.scanStatusText = `正在连接 ${source.name}...`;
    this.localProbeBudget = 800;
    const discovered: MediaItem[] = [];
    const maxItems = 100000;
    let saving = false;
    try {
      if (source.type === 'local') {
        const root = source.rootPath;
        if (!root) {
          this.scanIssue = 'failed';
          this.scanStatusText = '请先选择本机文件夹';
          return 0;
        }
        // 冷启动时要先恢复持久授权，再检查目录。
        await LocalAccess.activate([root]);
        if (!(await LocalFileClient.isDirectory(root))) {
          this.scanIssue = 'failed';
          this.scanStatusText = '无法访问本机文件夹，请在片源菜单中重新选择';
          return 0;
        }
        await this.walkRemoteDir(source, root, 0, discovered);
      } else if (source.type === 'plex') {
        this.scanStatusText = `正在同步 Plex 媒体库...`;
        const plexItems = await PlexClient.scanLibraryItems(source, maxItems);
        for (let i = 0; i < plexItems.length; i++) discovered.push(plexItems[i]);
      } else if (source.type === 'emby') {
        this.scanStatusText = `正在同步 Emby / Jellyfin 媒体库...`;
        const embyItems = await EmbyClient.scanLibraryItems(source, maxItems);
        for (let i = 0; i < embyItems.length; i++) discovered.push(embyItems[i]);
      } else if (source.type === 'youtube') {
        this.scanStatusText = `正在抓取 YouTube 频道与视频封面...`;
        const ytItems = await YouTubeClient.scanLibraryItems(source, maxItems);
        for (let i = 0; i < ytItems.length; i++) discovered.push(ytItems[i]);
      } else if (source.type === 'douyin') {
        this.scanStatusText = `正在解析抖音分享视频与无水印地址...`;
        const dyItems = await DouyinClient.scanLibraryItems(source);
        for (let i = 0; i < dyItems.length; i++) discovered.push(dyItems[i]);
      } else if (source.type === 'iptv') {
        this.scanStatusText = `正在解析 IPTV / 流媒体订阅...`;
        const iptvItems = await IptvClient.scanLibraryItems(source, maxItems);
        if (iptvItems.length > 0) {
          for (let i = 0; i < iptvItems.length; i++) discovered.push(iptvItems[i]);
        } else {
          await this.walkRemoteDir(source, source.rootPath || '/', 0, discovered);
        }
      } else {
        await this.walkRemoteDir(source, source.rootPath || '/', 0, discovered);
      }
      saving = true;
      const changes: MediaItem[] = [];
      let added = 0;
      const current = new Map<string, MediaItem>();
      for (const it of this.mediaItems) {
        if (it.sourceId === source.id) current.set(it.id, it);
      }
      for (const it of discovered) {
        if (this.scanIndex.get(it.id) === it) continue;
        const old = current.get(it.id);
        if (old) {
          LibraryScan.retain(it, old);
          if (!this.posterAvailable(it.posterUrl)) it.posterUrl = '';
        } else {
          added++;
        }
        changes.push(it);
      }
      if (!this.sources.some(src => src.id === source.id)) return 0;
      if (changes.length) await this.db.upsertMediaItems(changes);
      source.lastScannedAt = Date.now();
      await this.db.upsertSource(source);
      await this.reloadAllData();
      if (this.skippedDirectories > 0 || discovered.length >= maxItems) {
        this.scanIssue = 'partial';
        this.scanStatusText = this.skippedDirectories > 0
          ? `已识别 ${discovered.length} 项，跳过 ${this.skippedDirectories} 个目录。请检查权限或缩小扫描范围`
          : `已识别 ${discovered.length} 项，达到扫描上限。可分目录添加`;
      } else if (discovered.length === 0) {
        this.scanIssue = 'empty';
        this.scanStatusText = '未找到可入库的影音文件，请浏览片源并核对所选目录';
      } else {
        const updated = changes.length - added;
        this.scanStatusText = `共 ${discovered.length} 项 · 新增 ${added} · 更新 ${updated}` +
          (this.scanSkipped ? ` · 已忽略 ${this.scanSkipped} 项` : '');
      }
      if (source.type === 'local') await this.backfillLocalPosters(20).catch(() => {});
      return discovered.length;
    } catch (_e) {
      this.scanIssue = 'failed';
      this.scanStatusText = saving ? '影库更新失败，请检查可用空间后重试'
        : (source.type === 'local' ? '无法扫描本机文件夹，请重新选择目录'
          : '无法读取片源，请检查连接地址、网络和访问权限后重试');
      return 0;
    } finally {
      this.isScanning = false;
      this.scanIndex.clear();
      if (saving && (this.scanIssue === 'none' || this.scanIssue === 'partial')) {
        this.repairPosters(source.id).catch(() => {});
      }
    }
  }

  private posterAvailable(url: string): boolean {
    if (!url.startsWith('file://')) return true;
    try {
      return fs.statSync(url.substring(7)).size > 0;
    } catch (_err) {
      return false;
    }
  }

  /** 单独回写一个条目（如音频时长探测完成），不触发整库刷新。 */
  async persistMediaItem(item: MediaItem): Promise<void> {
    await this.db.upsertMediaItems([item]);
  }

  /**
   * 探测本机文件的时长与音视频标签；失败返回 null，绝不阻断入库。
   * force=true 用于浏览/单文件导入这类少量调用；批量扫描仍受 localProbeBudget 约束。
   */
  private probeLocalFile(path: string, force: boolean = false): LocalProbeResult | null {
    if (!force) {
      if (this.localProbeBudget <= 0) return null;
      this.localProbeBudget--;
    }
    try {
      const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const st = fs.statSync(f.fd);
        const meta = prismNative.probeLocalMedia(f.fd, 0, st.size);
        return {
          size: st.size,
          durationMs: meta.durationMs,
          width: meta.width,
          height: meta.height,
          title: meta.title || '',
          artist: meta.artist || '',
          album: meta.album || ''
        };
      } finally {
        fs.closeSync(f.fd);
      }
    } catch (_e) {
      return null;
    }
  }

  private async walkRemoteDir(
    source: MediaSource,
    dirPath: string,
    depth: number,
    out: MediaItem[]
  ): Promise<void> {
    const maxDepth = source.type === 'local' ? 6 : 4;
    if (depth > maxDepth || out.length >= 6000) {
      this.skippedDirectories++;
      return;
    }
    this.scanStatusText = `正在扫描 ${source.name} · 已找到 ${out.length} 项`;
    let entries: RemoteFileEntry[] = [];
    try {
      entries = await RemoteSourceClient.listDirectory(source, dirPath);
    } catch (_e) {
      if (depth === 0) throw new Error('无法读取片源根目录');
      this.skippedDirectories++;
      return;
    }

    const subtitleEntries = entries.some(e => e.isVideo)
      ? await RemoteSourceClient.subtitleEntries(source, entries) : entries;
    const sharedStamp = LibraryScan.sidecarStamp(subtitleEntries);
    const nfos = new Map<string, RemoteFileEntry>();
    for (const entry of entries) {
      if (!entry.isDirectory && entry.name.toLowerCase().endsWith('.nfo')) {
        nfos.set(entry.name.toLowerCase(), entry);
      }
    }
    const seriesEntry = nfos.get('tvshow.nfo');
    const singleVideo = entries.filter(x => x.isVideo && !LibraryScan.skipFile(x)).length === 1;
    let seriesNfo: NfoMetadata | null = null;
    let seriesRead = false;

    for (const e of entries) {
      if (out.length >= 6000) {
        this.skippedDirectories++;
        return;
      }
      if (e.isDirectory) {
        if (LibraryScan.skipDirectory(e.name)) {
          this.scanSkipped++;
          continue;
        }
        await this.walkRemoteDir(source, e.path, depth + 1, out);
        continue;
      }
      if (!e.isVideo && !e.isAudio) continue;
      if (LibraryScan.skipFile(e)) {
        this.scanSkipped++;
        continue;
      }
      const id = e.isAudio ? `track_${source.id}_${e.path}` :
        (source.type === 'local' ? `local_${e.path}` : `${source.id}_${e.path}`);
      const baseLower = Formatters.stripExtension(e.name).toLowerCase();
      const nfoEntry = nfos.get(baseLower + '.nfo') || (singleVideo ? nfos.get('movie.nfo') : undefined);
      const stamp = LibraryScan.signature(e) + (singleVideo ? 'single' : 'multi') + sharedStamp +
        (seriesEntry ? LibraryScan.signature(seriesEntry) : '') + (nfoEntry ? LibraryScan.signature(nfoEntry) : '');
      const old = this.scanIndex.get(id);
      if (old && old.scanStamp === stamp && old.streamUrl === e.fullUrl && this.posterAvailable(old.posterUrl)) {
        out.push(old);
        continue;
      }
      if (e.isAudio) {
        const track = await this.buildTrackItem(source, e, dirPath, entries);
        track.scanStamp = stamp;
        out.push(track);
        continue;
      }

      const parsed = Formatters.parseMediaFilename(e.name);
      const matchedSubs = Formatters.matchSidecarSubtitles(subtitleEntries, e.name);
      const subtitleUrl = matchedSubs.length > 0 ? matchedSubs[0].url : '';
      if (seriesEntry && !seriesRead) {
        seriesRead = true;
        const xml = await RemoteSourceClient.fetchText(seriesEntry.fullUrl, source).catch(() => '');
        if (xml) seriesNfo = NfoParser.parse(xml);
      }
      let fileNfo: NfoMetadata | null = null;
      if (nfoEntry) {
        const xml = await RemoteSourceClient.fetchText(nfoEntry.fullUrl, source).catch(() => '');
        if (xml) fileNfo = NfoParser.parse(xml);
      }
      let retry = (!!seriesEntry && !seriesNfo) || (!!nfoEntry && !fileNfo);

      const effectiveTitle = (fileNfo && fileNfo.title) ? fileNfo.title : parsed.cleanTitle;
      const seriesTitle = (seriesNfo && seriesNfo.title) ? seriesNfo.title : parsed.cleanTitle;
      const seriesKey = parsed.mediaType === 'episode'
        ? `${source.id}_${seriesTitle.toLowerCase()}`
        : `${source.id}_${e.path}`;

      const item: MediaItem = {
        id,
        sourceId: source.id,
        sourceType: source.type,
        remotePath: e.path,
        streamUrl: e.fullUrl,
        fileName: e.name,
        fileSize: e.size,
        mediaType: parsed.mediaType,
        seriesKey,
        seriesTitle,
        seasonNo: fileNfo && fileNfo.seasonNo ? fileNfo.seasonNo : parsed.seasonNo,
        episodeNo: fileNfo && fileNfo.episodeNo ? fileNfo.episodeNo : parsed.episodeNo,
        title: parsed.mediaType === 'episode'
          ? `第 ${parsed.episodeNo} 集 · ${effectiveTitle}`
          : effectiveTitle,
        originalTitle: fileNfo ? fileNfo.originalTitle : '',
        year: (fileNfo && fileNfo.year) ? fileNfo.year : (seriesNfo ? seriesNfo.year : parsed.year),
        overview: (fileNfo && fileNfo.overview) ? fileNfo.overview : (seriesNfo ? seriesNfo.overview : ''),
        posterUrl: (fileNfo && fileNfo.posterUrl) ? fileNfo.posterUrl : (seriesNfo ? seriesNfo.posterUrl : ''),
        backdropUrl: '',
        rating: (fileNfo && fileNfo.rating) ? fileNfo.rating : (seriesNfo ? seriesNfo.rating : 0),
        qualityTag: parsed.qualityTag,
        tmdbId: (fileNfo && fileNfo.tmdbId) ? fileNfo.tmdbId : (seriesNfo ? seriesNfo.tmdbId : 0),
        durationMs: 0,
        subtitleUrl,
        subtitleTracks: matchedSubs,
        addedAt: Date.now()
      };

      // 本机视频顺手探测时长与分辨率：进详情页/继续观看前就有真实时长
      if (source.type === 'local') {
        const probe = this.probeLocalFile(e.fullUrl);
        if (probe) {
          item.durationMs = probe.durationMs;
          item.fileSize = probe.size;
          if (probe.width > 0 && probe.height > 0) {
            item.qualityTag = probe.height >= 2160 ? '4K' : (probe.height >= 1080 ? '1080P' : parsed.qualityTag);
          }
        }
      }

      // 同目录图片封面（Kodi/Emby 风格）：NAS 影库普遍这么放，优先于 TMDB
      if (!item.posterUrl && this.context) {
        const thumbHint = (fileNfo && fileNfo.thumbRaw) ? fileNfo.thumbRaw
          : ((seriesNfo && seriesNfo.thumbRaw) ? seriesNfo.thumbRaw : '');
        const art = LocalArtwork.pick(entries, e.name, thumbHint);
        if (art) {
          const local = await LocalArtwork.materialize(this.context, source, art);
          if (local) item.posterUrl = local;
          else retry = true;
        }
      }

      // 旧版未记录手动匹配标记。已有线上资料且本次没有 NFO 时，保留过去的片名。
      if (old && !old.scanStamp && !fileNfo && !seriesNfo && (old.tmdbId || old.posterUrl.startsWith('https://'))) {
        item.title = old.title;
        item.seriesTitle = old.seriesTitle;
        item.year = old.year || item.year;
      }
      item.scanStamp = retry ? '' : stamp;
      out.push(item);
    }
  }

  /**
   * 构造音乐条目：内嵌标签优先，其次按目录 / 文件名推断。
   * 扫描与文件浏览共用同一个 id，同一首歌不会重复入库。
   */
  async buildTrackItem(
    source: MediaSource,
    entry: RemoteFileEntry,
    dirPath: string,
    siblings: RemoteFileEntry[]
  ): Promise<MediaItem> {
    const parsed = Formatters.parseTrackInfo(entry.name, dirPath || entry.path);
    let title = parsed.title || entry.name;
    let artist = parsed.artist;
    let album = parsed.album;
    let durationMs = 0;
    let size = entry.size;

    if (source.type === 'local') {
      // 扫描时用预算限流；用户点开/导入单个文件时立即探测，保证曲目时长不是 0
      const probe = this.probeLocalFile(entry.fullUrl, !this.isScanning);
      if (probe) {
        durationMs = probe.durationMs;
        size = probe.size;
        if (probe.title) title = probe.title;
        if (probe.artist) artist = probe.artist;
        if (probe.album) album = probe.album;
      }
    }

    const artistName = artist || '未知歌手';
    const albumName = album || '未知专辑';
    let coverUrl = '';
    if (this.context) {
      const art = LocalArtwork.pick(siblings, entry.name);
      if (art) {
        coverUrl = await LocalArtwork.materialize(this.context, source, art);
      }
    }

    const dot = entry.name.lastIndexOf('.');
    const ext = dot >= 0 ? entry.name.substring(dot + 1).toUpperCase() : '';
    return {
      id: `track_${source.id}_${entry.path}`,
      sourceId: source.id,
      sourceType: source.type,
      remotePath: entry.path,
      streamUrl: entry.fullUrl,
      fileName: entry.name,
      fileSize: size,
      mediaType: 'track',
      seriesKey: `album_${source.id}_${artistName}_${albumName}`.toLowerCase(),
      seriesTitle: albumName,
      seasonNo: 1,
      episodeNo: 0,
      title,
      originalTitle: artistName,
      year: 0,
      overview: `${artistName} · ${albumName}`,
      posterUrl: coverUrl,
      backdropUrl: '',
      rating: 0,
      qualityTag: ext.length > 0 && ext.length <= 5 ? ext : 'AUDIO',
      tmdbId: 0,
      durationMs,
      subtitleUrl: '',
      addedAt: Date.now(),
      artist: artistName,
      album: albumName,
      trackNo: parsed.trackNo
    };
  }

  async importLocalVideos(): Promise<MediaItem[]> {
    if (!this.context) return [];
    const docPicker = new picker.DocumentViewPicker(this.context);
    const opts = new picker.DocumentSelectOptions();
    opts.maxSelectNumber = 50;
    opts.fileSuffixFilters = ['视频与音乐|.mp4,.mkv,.mov,.m4v,.webm,.ts,.avi,.flv,.mp3,.flac,.m4a,.aac,.wav,.ogg,.opus,.ape'];
    const uris = await docPicker.select(opts);
    if (!uris || uris.length === 0) return [];

    const source = await this.ensureLocalSource();
    const imported: MediaItem[] = [];
    const granted: string[] = [];
    for (let i = 0; i < uris.length; i++) {
      const uri = uris[i];
      const decoded = decodeURIComponent(uri);
      const slash = decoded.lastIndexOf('/');
      const fileName = slash >= 0 ? decoded.substring(slash + 1) : `local_${i}.mp4`;
      const item = await this.buildLocalItem(uri, fileName, source);
      if (!item) continue;
      imported.push(item);
      granted.push(uri);
    }

    // 先把授权固化，再入库：顺序反了的话，重启后就是一堆打不开的条目
    await LocalAccess.persist(granted);
    await this.commitLocalItems(imported);
    await this.backfillLocalPosters(12);
    return imported;
  }

  /**
   * 从系统相册选视频。新用户拍的视频都在相册里，而文件选择器看不到相册目录，
   * 所以这是「一进来就有内容能播」的关键入口。PhotoViewPicker 是系统安全选择器，
   * 不需要读媒体库权限（READ_IMAGEVIDEO 是 system_basic 受限权限，普通应用拿不到）。
   */
  async importFromGallery(): Promise<MediaItem[]> {
    if (!this.context) return [];
    let uris: string[] = [];
    try {
      const viewPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.VIDEO_TYPE;
      // 相机素材一次通常几十段，给足批量选择上限，少跑几趟导入
      opts.maxSelectNumber = 50;
      const picked = await viewPicker.select(opts);
      uris = picked && picked.photoUris ? picked.photoUris : [];
    } catch (e) {
      hilog.info(0x0001, 'PrismLocal', 'gallery picker closed: %{public}s', JSON.stringify(e));
      return [];
    }
    if (uris.length === 0) return [];

    const source = await this.ensureLocalSource();
    const imported: MediaItem[] = [];
    const granted: string[] = [];
    for (let i = 0; i < uris.length; i++) {
      const uri = uris[i];
      const decoded = decodeURIComponent(uri);
      const slash = decoded.lastIndexOf('/');
      const fileName = slash >= 0 ? decoded.substring(slash + 1) : `video_${i}.mp4`;
      const item = await this.buildLocalItem(uri, fileName, source, true);
      if (!item) continue;
      imported.push(item);
      granted.push(uri);
    }

    // 相册 URI 走与文件选择器同一套持久化；系统不接受时本次仍可播放，不留死链错误弹窗
    await LocalAccess.persist(granted);
    await this.commitLocalItems(imported);
    await this.backfillLocalPosters(12);
    return imported;
  }

  /** 手机系统常常不支持选文件夹；引导到可用的「选视频文件」。 */
  private async showFolderFallback(): Promise<void> {
    if (!this.context) return;
    const res = await promptAction.showDialog({
      title: '当前设备不支持选择文件夹',
      message: '可以改用「选择视频文件」一次导入多个视频或音乐；文件夹扫描仅部分平板 / 电脑支持。',
      buttons: [
        { text: '选择视频文件', color: '#3B82F6' },
        { text: '取消', color: '#6B7280' }
      ]
    });
    if (res.index === 0) await this.importLocalVideos();
  }

  /**
   * 添加本机内容：手机优先给「选择视频文件」，平板/电脑再给「选择文件夹」。
   * 避免用户点「添加本机文件夹」后只看到系统的「功能暂不支持」。
   */
  async pickLocalMedia(): Promise<void> {
    if (!this.context) return;
    if (!canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
      await this.showFolderFallback();
      return;
    }
    const res = await promptAction.showDialog({
      title: '添加本机内容',
      message: '选择视频文件可直接导入；选择文件夹会扫描整个目录，部分手机系统不支持。',
      buttons: [
        { text: '选择视频文件', color: '#3B82F6' },
        { text: '选择文件夹', color: '#3B82F6' },
        { text: '取消', color: '#6B7280' }
      ]
    });
    if (res.index === 0) {
      await this.importLocalVideos();
    } else if (res.index === 1) {
      await this.importLocalFolder();
    }
  }

  /**
   * 选一个文件夹作为「本机存储」片源：记住根目录，随后走与 NAS 相同的扫描流程。
   * 手机上没有全盘扫描权限，这是唯一可行的批量方式。
   */
  async importLocalFolder(): Promise<MediaItem[]> {
    if (!this.context) return [];
    if (!canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
      await this.showFolderFallback();
      return [];
    }
    const docPicker = new picker.DocumentViewPicker(this.context);
    const opts = new picker.DocumentSelectOptions();
    opts.selectMode = picker.DocumentSelectMode.FOLDER;
    opts.maxSelectNumber = 1;
    let dirs: string[] = [];
    try {
      dirs = await docPicker.select(opts);
    } catch (e) {
      hilog.warn(0x0001, 'PrismLocal', 'folder picker failed: %{public}s', JSON.stringify(e));
      await this.showFolderFallback();
      return [];
    }
    if (!dirs || dirs.length === 0) return [];

    const dir = dirs[0];
    // 先确认拿到的确实是可读目录：部分设备/系统版本会忽略 FOLDER 模式返回文件 URI，
    // 若直接写进 rootPath，片源卡会变成点不开的坏根目录。
    if (!(await LocalFileClient.isDirectory(dir))) {
      promptAction.showToast({ message: '请选择文件夹；当前选择无法作为本机目录' });
      return [];
    }
    hilog.debug(0x0001, 'PrismLocal', 'folder picked: %{public}s', dir);

    const source = await this.ensureLocalSource(dir);

    const files: string[] = [];
    await AppStore.collectMediaUris(dir, files, 0);
    // 目录本身也要授权，否则子项即便持久化过，父目录不可达时仍会失败
    await LocalAccess.persist([dir].concat(files));

    await this.scanSource(source);
    return this.mediaItems.filter(it => it.sourceId === source.id);
  }

  /** 递归收集视频与音频文件；必须用异步 IO，否则选整个「我的手机」会卡住主线程。 */
  private static async collectMediaUris(dir: string, out: string[], depth: number): Promise<void> {
    if (depth > 6 || out.length > 4000) return;
    let names: string[] = [];
    try {
      names = await LocalFileClient.listNames(dir);
    } catch (e) {
      hilog.warn(0x0001, 'PrismLocal', 'list failed depth=%{public}d: %{public}s', depth, JSON.stringify(e));
      return;
    }
    for (let i = 0; i < names.length; i++) {
      const name = names[i];
      if (name.startsWith('.')) continue;
      const child = LocalFileClient.joinChildPath(dir, name);
      let isDir = false;
      try {
        isDir = (await fs.stat(child)).isDirectory();
      } catch (_e) {
        continue;
      }
      if (isDir) {
        await AppStore.collectMediaUris(child, out, depth + 1);
      } else if (Formatters.isVideoFile(name) || Formatters.isAudioFile(name)) {
        out.push(child);
      }
    }
  }

  private async buildLocalItem(uri: string, fileName: string, source: MediaSource,
    assumeVideo: boolean = false): Promise<MediaItem | null> {
    const decoded = decodeURIComponent(uri);
    const slash = decoded.lastIndexOf('/');
    const dirPath = slash > 0 ? decoded.substring(0, slash) : '';

    if (Formatters.isAudioFile(fileName)) {
      const entry: RemoteFileEntry = {
        name: fileName,
        path: uri,
        fullUrl: uri,
        isDirectory: false,
        size: 0,
        lastModified: '',
        contentType: 'audio/*',
        isVideo: false,
        isSubtitle: false,
        isAudio: true,
        isImage: false
      };
      return await this.buildTrackItem(source, entry, dirPath, []);
    }

    // 相册 URI 偶尔不带扩展名（媒体库只保证是视频），不能因为文件名没后缀就丢条目
    if (!assumeVideo && !Formatters.isVideoFile(fileName)) return null;
    let durationMs = 0;
    let fileSize = 0;
    let width = 0;
    let height = 0;
    try {
      const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(file.fd);
      fileSize = stat.size;
      const meta = prismNative.probeLocalMedia(file.fd, 0, stat.size);
      durationMs = meta.durationMs;
      width = meta.width;
      height = meta.height;
      fs.closeSync(file.fd);
    } catch (_e) {
      // 探测失败不阻断导入：能打开就算可用，播放时再兜底
    }

    const parsed = Formatters.parseMediaFilename(fileName);
    const qTag = height >= 2160 ? '4K' : (height >= 1080 ? '1080P' : parsed.qualityTag);
    return {
      id: `local_${uri}`,
      sourceId: source.id,
      sourceType: 'local',
      remotePath: uri,
      streamUrl: uri,
      fileName,
      fileSize,
      mediaType: parsed.mediaType,
      seriesKey: `local_${parsed.cleanTitle.toLowerCase()}`,
      seriesTitle: parsed.cleanTitle,
      seasonNo: parsed.seasonNo,
      episodeNo: parsed.episodeNo,
      title: parsed.cleanTitle,
      originalTitle: '',
      year: parsed.year,
      overview: width > 0 ? `本地视频文件 · ${width}×${height}` : '本地设备导入视频',
      posterUrl: '',
      backdropUrl: '',
      rating: 0,
      qualityTag: qTag,
      tmdbId: 0,
      durationMs,
      subtitleUrl: '',
      addedAt: Date.now()
    };
  }

  private async commitLocalItems(items: MediaItem[]): Promise<void> {
    if (items.length === 0) return;
    await this.db.upsertMediaItems(items);
    await this.reloadAllData();
  }

  /** Wi-Fi 传片沙箱目录（落在 filesDir，不会被「清缓存」清掉）。 */
  getWifiUploadsDir(): string {
    if (!this.context) return '';
    const dir = `${this.context.filesDir}/wifi_uploads`;
    try {
      fs.accessSync(dir);
    } catch (_e) {
      try {
        fs.mkdirSync(dir, true);
      } catch (_mkErr) {
        // Ignore if created concurrently
      }
    }
    return dir;
  }

  /** 扫描 Wi-Fi 传片目录：新文件入库并自动匹配同目录外挂字幕，已删除文件同步清理索引。 */
  async syncWifiUploads(): Promise<MediaItem[]> {
    const dir = this.getWifiUploadsDir();
    if (!dir) return [];
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (_e) {
      return [];
    }

    const entries: RemoteFileEntry[] = [];
    const alivePaths: Set<string> = new Set<string>();
    for (let i = 0; i < names.length; i++) {
      const name = names[i];
      if (!name || name.startsWith('.') || name.endsWith('.part')) continue;
      const full = `${dir}/${name}`;
      let size = 0;
      let isDir = false;
      try {
        const st = fs.statSync(full);
        isDir = st.isDirectory();
        size = st.size;
      } catch (_e) {
        continue;
      }
      if (isDir) continue;
      alivePaths.add(full);
      entries.push({
        name,
        path: full,
        fullUrl: full,
        isDirectory: false,
        size,
        lastModified: '',
        contentType: 'application/octet-stream',
        isVideo: Formatters.isVideoFile(name),
        isSubtitle: Formatters.isSubtitleFile(name),
        isAudio: Formatters.isAudioFile(name),
        isImage: Formatters.isImageFile(name)
      });
    }

    const source = await this.ensureLocalSource();
    const existingByPath: Map<string, MediaItem> = new Map<string, MediaItem>();
    const staleIds: string[] = [];
    for (let i = 0; i < this.mediaItems.length; i++) {
      const it = this.mediaItems[i];
      if (it.sourceId === source.id && it.remotePath.startsWith(`${dir}/`)) {
        if (alivePaths.has(it.remotePath)) {
          existingByPath.set(it.remotePath, it);
        } else {
          staleIds.push(it.id);
        }
      }
    }

    const toUpsert: MediaItem[] = [];
    const result: MediaItem[] = [];
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i];
      if (!e.isVideo && !e.isAudio) continue;
      const matchedSubs = e.isVideo ? Formatters.matchSidecarSubtitles(entries, e.name) : [];
      const existing = existingByPath.get(e.path);
      if (existing) {
        if (e.isVideo && matchedSubs.length > 0 &&
          (!existing.subtitleTracks || existing.subtitleTracks.length !== matchedSubs.length ||
            existing.subtitleUrl !== matchedSubs[0].url)) {
          existing.subtitleUrl = matchedSubs[0].url;
          existing.subtitleTracks = matchedSubs;
          toUpsert.push(existing);
        }
        result.push(existing);
        continue;
      }
      const item = await this.buildLocalItem(e.path, e.name, source, false);
      if (!item) continue;
      if (matchedSubs.length > 0) {
        item.subtitleUrl = matchedSubs[0].url;
        item.subtitleTracks = matchedSubs;
      }
      toUpsert.push(item);
      result.push(item);
    }

    if (staleIds.length > 0) {
      await this.removeSubtitleFiles(staleIds);
      await this.db.deleteMediaItems(staleIds);
      await this.db.deleteWatchHistoryItems(staleIds);
    }
    if (toUpsert.length > 0) {
      await this.db.upsertMediaItems(toUpsert);
    }
    if (staleIds.length > 0 || toUpsert.length > 0) {
      await this.reloadAllData();
      if (toUpsert.length > 0) {
        this.backfillLocalPosters(12).catch(() => {});
      }
    }
    return result;
  }

  /** 删除单个 Wi-Fi 传片文件并同步清理影库条目。 */
  async deleteWifiUploadFile(fileName: string): Promise<void> {
    const dir = this.getWifiUploadsDir();
    if (!dir || !fileName || fileName.includes('/') || fileName.includes('\\')) return;
    const full = `${dir}/${fileName}`;
    try {
      fs.unlinkSync(full);
    } catch (_e) {
      // File may already be deleted from browser
    }
    await this.syncWifiUploads();
  }

  /** 启动时重新激活本机存储的持久授权，否则重启后条目与目录全变死链。 */
  async activateLocalPermissions(): Promise<void> {
    const uris: string[] = [];
    const local = this.getLocalSource();
    if (local && local.rootPath) uris.push(local.rootPath);
    for (let i = 0; i < this.mediaItems.length; i++) {
      const item = this.mediaItems[i];
      if (item.sourceType === 'local' && item.remotePath) uris.push(item.remotePath);
    }
    await LocalAccess.activate(uris);
  }

  /** 解析抖音分享链接/口令，入库后直接在线播放，不落地副本。 */
  async resolveDouyinShareAndImport(shareText: string): Promise<MediaItem> {
    const info = await DouyinClient.resolveShareLink(shareText);
    const item = DouyinClient.toMediaItem(info, 'douyin_share');
    await this.db.upsertMediaItems([item]);
    await this.reloadAllData();
    return item;
  }

  /**
   * 播放时惰性补关联：旧条目（sidecar 匹配上线前入库）字幕字段为空时，
   * 列出视频同目录、按现有规则匹配 sidecar 字幕，写回数据库并同步内存缓存。
   */
  async probeSubtitlesForItem(item: MediaItem, source?: MediaSource, force: boolean = false): Promise<SubtitleTrackOption[]> {
    if (!force && item.subtitleTracks && item.subtitleTracks.length > 0) {
      return item.subtitleTracks;
    }
    if (!source || !item.remotePath || item.remotePath.startsWith('/douyin/')) {
      return [];
    }
    if (source.type === 'youtube' || source.type === 'douyin' || source.type === 'iptv') {
      return [];
    }
    if (source.type === 'plex') {
      try {
        const tracks = await PlexClient.probeSubtitleTracks(source, item);
        hilog.info(0x0001, 'PrismPlex', 'probe id=%{public}s tracks=%{public}d path=%{public}s', item.id, tracks.length, item.remotePath);
        if (tracks.length === 0) return [];
        await this.db.updateMediaItemSubtitles(item.id, tracks[0].url, tracks);
        const idx = this.mediaItems.findIndex(m => m.id === item.id);
        if (idx >= 0) {
          this.mediaItems[idx].subtitleUrl = tracks[0].url;
          this.mediaItems[idx].subtitleTracks = tracks;
        }
        return tracks;
      } catch (e) {
        hilog.warn(0x0001, 'PrismPlex', 'probe failed: %{public}s', e instanceof Error ? e.message : String(e));
        return [];
      }
    }
    try {
      const slash = item.remotePath.lastIndexOf('/');
      const dirPath = slash > 0 ? item.remotePath.substring(0, slash) : '/';
      const entries = await RemoteSourceClient.listDirectory(source, dirPath);
      const candidates = await RemoteSourceClient.subtitleEntries(source, entries);
      const tracks = Formatters.matchSidecarSubtitles(candidates, item.fileName || item.remotePath.split('/').pop() || '');
      if (tracks.length === 0) {
        return [];
      }
      await this.db.updateMediaItemSubtitles(item.id, tracks[0].url, tracks);
      const idx = this.mediaItems.findIndex(m => m.id === item.id);
      if (idx >= 0) {
        this.mediaItems[idx].subtitleUrl = tracks[0].url;
        this.mediaItems[idx].subtitleTracks = tracks;
      }
      return tracks;
    } catch (_e) {
      return [];
    }
  }

  // ---------------------------------------------------------------- 用户字幕记忆

  /** 该条目上次选定的外挂字幕；没有记录或记录损坏都返回 null。 */
  async loadSubtitleChoice(itemId: string): Promise<SubtitleChoice | null> {
    return SubtitleStore.parse(await this.db.getSubtitleChoice(itemId));
  }

  async saveSubtitleChoice(itemId: string, choice: SubtitleChoice): Promise<void> {
    await this.db.setSubtitleChoice(itemId, JSON.stringify(choice));
  }

  async clearSubtitleChoice(itemId: string): Promise<void> {
    await this.db.deleteSubtitleChoice(itemId);
  }

  /** 条目即将从库里删除：先按记录清掉 filesDir 里的字幕正文，避免留下孤儿文件。 */
  private async removeSubtitleFiles(itemIds: string[]): Promise<void> {
    const ctx = this.context;
    if (!ctx || itemIds.length === 0) return;
    const raws = await this.db.listSubtitleChoices(itemIds);
    for (let i = 0; i < raws.length; i++) {
      const choice = SubtitleStore.parse(raws[i]);
      if (choice) SubtitleStore.remove(ctx.filesDir, choice.file);
    }
  }

  /** 只清空缓存目录（封面、分享图、临时解压等）；媒体文件与已选字幕不进这里。 */
  async clearCache(): Promise<number> {
    if (!this.context) return 0;
    const before = await LocalStorageUsage.collect(this.context);
    prismNative.clearProxyDiskCache();
    AppStore.removeDirContents(this.context.cacheDir, 0);
    hilog.info(0x0001, 'PrismStorage', 'cache cleared bytes=%{public}d', before.cacheBytes);
    return before.cacheBytes;
  }

  /** 只清空目录内容，保留目录本身；不跟随符号链接 */
  private static removeDirContents(dir: string, depth: number): void {
    if (depth > 6 || dir.length < 2) return;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (_e) {
      return;
    }
    for (let i = 0; i < names.length; i++) {
      const child = `${dir}/${names[i]}`;
      try {
        const st = fs.lstatSync(child);
        if (st.isSymbolicLink()) {
          fs.unlinkSync(child);
        } else if (st.isDirectory()) {
          AppStore.removeDirContents(child, depth + 1);
          fs.rmdirSync(child);
        } else {
          fs.unlinkSync(child);
        }
      } catch (_e) {
        // 跳过占用中/无权限的文件，继续清理其余内容
      }
    }
  }

  async addRemoteFileToLibrary(source: MediaSource, entry: RemoteFileEntry, siblingSubUrl: string): Promise<MediaItem> {
    if (entry.isAudio) {
      const slash = entry.path.lastIndexOf('/');
      const dirPath = slash > 0 ? entry.path.substring(0, slash) : '/';
      const track = await this.buildTrackItem(source, entry, dirPath, []);
      const previous = this.findMediaItemById(track.id);
      if (previous) LibraryScan.retain(track, previous);
      await this.db.upsertMediaItems([track]);
      await this.reloadAllData();
      return track;
    }
    const ytId = (source.type === 'youtube' || entry.fullUrl.startsWith('youtube://'))
      ? YouTubeClient.extractVideoId(entry.fullUrl)
      : '';
    if (ytId) {
      const ytItem: MediaItem = {
        id: `${source.id}_yt_${ytId}`,
        sourceId: source.id,
        sourceType: 'youtube',
        remotePath: entry.path,
        streamUrl: `youtube://watch?v=${ytId}`,
        fileName: `${entry.name}.mp4`,
        fileSize: 0,
        mediaType: 'movie',
        seriesKey: `${source.id}_yt_${ytId}`,
        seriesTitle: source.name,
        seasonNo: 1,
        episodeNo: 0,
        title: entry.name,
        originalTitle: '',
        year: 0,
        overview: entry.lastModified || source.name,
        posterUrl: `https://i.ytimg.com/vi/${ytId}/hqdefault.jpg`,
        backdropUrl: `https://i.ytimg.com/vi/${ytId}/maxresdefault.jpg`,
        rating: 0,
        qualityTag: 'YouTube',
        tmdbId: 0,
        durationMs: 0,
        subtitleUrl: siblingSubUrl,
        addedAt: Date.now()
      };
      await this.db.upsertMediaItems([ytItem]);
      await this.reloadAllData();
      return ytItem;
    }

    const parsed = Formatters.parseMediaFilename(entry.name);
    let item: MediaItem = {
      id: `${source.id}_${entry.path}`,
      sourceId: source.id,
      sourceType: source.type,
      remotePath: entry.path,
      streamUrl: entry.fullUrl,
      fileName: entry.name,
      fileSize: entry.size,
      mediaType: source.type === 'iptv' ? 'movie' : parsed.mediaType,
      seriesKey: parsed.mediaType === 'episode' && source.type !== 'iptv'
        ? `${source.id}_${parsed.cleanTitle.toLowerCase()}`
        : `${source.id}_${entry.path}`,
      seriesTitle: source.type === 'iptv' ? source.name : parsed.cleanTitle,
      seasonNo: parsed.seasonNo,
      episodeNo: parsed.episodeNo,
      title: source.type === 'iptv' ? entry.name : parsed.cleanTitle,
      originalTitle: '',
      year: source.type === 'iptv' ? 0 : parsed.year,
      overview: source.type === 'iptv' ? (entry.lastModified || source.name) : '',
      posterUrl: '',
      backdropUrl: '',
      rating: 0,
      qualityTag: source.type === 'iptv' ? 'STREAM' : parsed.qualityTag,
      tmdbId: 0,
      durationMs: 0,
      subtitleUrl: siblingSubUrl,
      addedAt: Date.now()
    };
    const old = this.findMediaItemById(item.id);
    if (old) {
      old.streamUrl = entry.fullUrl;
      old.subtitleUrl = siblingSubUrl || old.subtitleUrl;
      item = old;
    }
    if (!item.scanStamp) item.scanStamp = 'explicit';
    await this.db.upsertMediaItems([item]);
    await this.reloadAllData();
    this.repairPosters(source.id, item.id).catch(() => {});
    return item;
  }

  private posterAttempts: Map<string, number> = new Map<string, number>();

  private canLookup(item: MediaItem): boolean {
    return !!LibraryScan.query(item) && !this.isPathRuleHidden(item.sourceId, item.remotePath) &&
      !this.isContentVaultHidden(item);
  }

  // 同剧只请求一次。串行、限速、失败冷却，扫描和播放都无需等待在线片库。
  async repairPosters(sourceId: string = '', itemId: string = '', retry: boolean = false): Promise<void> {
    if (this.repairingPosters || this.isScanning || !this.settings.privacyAccepted) return;
    const groups = new Map<string, MediaItem[]>();
    const key = this.settings.tmdbApiKey;
    for (const item of this.mediaItems) {
      if ((sourceId && sourceId !== item.sourceId) || (itemId && item.id !== itemId) || !this.canLookup(item)) continue;
      const group = item.mediaType + ':' + LibraryScan.query(item).toLowerCase();
      const rows = groups.get(group) || [];
      rows.push(item);
      groups.set(group, rows);
    }
    if (!groups.size) {
      if (!sourceId) this.posterStatus = '没有待自动匹配的影片';
      return;
    }
    this.repairingPosters = true;
    let filled = 0;
    let done = 0;
    let misses = 0;
    let dirty = false;
    try {
      // 新片优先。超过批量上限后，继续操作不会反复卡在同一批未命中片名上。
      const names = Array.from(groups.keys()).sort((a, b) =>
        (this.posterAttempts.get(a) || 0) - (this.posterAttempts.get(b) || 0));
      for (const name of names) {
        if (this.isScanning || key !== this.settings.tmdbApiKey) break;
        const items = groups.get(name);
        if (!items) continue;
        const first = items.find(row => this.canLookup(row) && !!this.findMediaItemById(row.id));
        if (!first) continue;
        const until = this.posterAttempts.get(name) || 0;
        if (!retry && until > Date.now()) continue;
        this.posterAttempts.set(name, Date.now() + 3600000);
        done++;
        this.posterStatus = `正在匹配第 ${done} 个片名 · 已补 ${filled} 张`;
        const hits = await TmdbScraper.searchCandidates(this.settings,
          first.mediaType === 'episode' ? 'tv' : 'movie', LibraryScan.query(first));
        if (this.isScanning || key !== this.settings.tmdbApiKey) break;
        misses = hits.length ? 0 : misses + 1;
        for (const row of items) {
          const current = this.findMediaItemById(row.id);
          if (!current || !this.canLookup(current) || this.isScanning) continue;
          const match = LibraryScan.match(current, hits);
          if (!match) continue;
          const next = TmdbScraper.applyCandidate(current, this.settings, match);
          await this.db.fillMissingPoster(next);
          filled++;
          dirty = true;
        }
        if (dirty && done % 5 === 0) {
          await this.reloadAllData();
          dirty = false;
        }
        if (misses >= 5 || done >= 40) break;
        if (name !== names[names.length - 1]) await new Promise<void>(resolve => setTimeout(resolve, key ? 400 : 3500));
      }
      if (key !== this.settings.tmdbApiKey) return;
      this.posterStatus = `已查询 ${done} 个片名 · 补全 ${filled} 张海报` +
        (misses >= 5 ? ' · 连续无结果，稍后重试' : (done >= 40 ? ' · 可继续补全' : ''));
    } catch (_err) {
      this.posterStatus = '海报补全暂停，请稍后重试';
    } finally {
      this.repairingPosters = false;
      if (dirty) await this.reloadAllData();
    }
  }

  /** 刮削候选搜索（供详情页刮削面板逐条挑选）。 */
  async searchScrapeCandidates(item: MediaItem, query: string): Promise<TmdbCandidate[]> {
    const kind = item.mediaType === 'episode' ? 'tv' : 'movie';
    return TmdbScraper.searchCandidates(this.settings, kind, query);
  }

  /** 应用用户选中的刮削候选并持久化。 */
  async scrapeItemWithCandidate(item: MediaItem, cand: TmdbCandidate): Promise<MediaItem> {
    const current = this.findMediaItemById(item.id) || item;
    const enriched = TmdbScraper.applyCandidate(current, this.settings, cand);
    enriched.manualMetadata = true;
    enriched.tmdbId = cand.tmdbId;
    const updated: MediaItem[] = [enriched];
    if (current.mediaType === 'episode' && current.seriesKey) {
      for (const episode of this.mediaItems) {
        if (episode.id === current.id || episode.seriesKey !== current.seriesKey ||
          episode.mediaType !== 'episode' || episode.sourceId !== current.sourceId) continue;
        const next = TmdbScraper.applyCandidate(episode, this.settings, cand);
        next.manualMetadata = true;
        next.tmdbId = cand.tmdbId;
        updated.push(next);
      }
    }
    await this.db.upsertMediaItems(updated);
    await this.reloadAllData();
    return enriched;
  }

  async saveWatchProgress(record: WatchHistoryRecord): Promise<void> {
    const next: WatchHistoryRecord[] = [record];
    for (let i = 0; i < this.watchHistory.length; i++) {
      if (this.watchHistory[i].itemId !== record.itemId) {
        next.push(this.watchHistory[i]);
      }
    }
    this.watchHistory = next;
    await this.db.saveWatchHistory(record);
    this.refreshCardSnapshot().catch(() => {});
  }

  async deleteWatchHistoryItem(itemId: string): Promise<void> {
    await this.db.deleteWatchHistoryItem(itemId);
    this.watchHistory = this.watchHistory.filter(h => h.itemId !== itemId);
    await this.refreshCardSnapshot();
  }

  async clearWatchHistory(): Promise<void> {
    await this.db.clearWatchHistory();
    this.watchHistory = [];
    await this.refreshCardSnapshot();
  }

  getHistoryForItem(itemId: string): WatchHistoryRecord | undefined {
    return this.watchHistory.find(h => h.itemId === itemId);
  }

  /** 只从可见剧集取播放队列，避免把私密或外部临时条目并入同名剧集。 */
  visibleSeriesFor(item: MediaItem): SeriesGroup | undefined {
    if (item.mediaType !== 'episode' || !item.seriesKey) return undefined;
    return this.getSeriesGroups().find(group => group.seriesKey === item.seriesKey &&
      group.episodes.some(ep => ep.id === item.id));
  }

  getSeriesGroups(): SeriesGroup[] {
    if (
      this.cachedSeriesMediaRef === this.mediaItems &&
      this.cachedSeriesHiddenRef === this.hiddenFolders &&
      this.cachedSeriesVaultRef === this.vaultEntries &&
      this.cachedSeriesUnlocked === this.vaultUnlocked
    ) {
      return this.cachedSeriesGroups;
    }
    const visible = this.getVisibleMediaItems();
    const map = new Map<string, SeriesGroup>();
    for (let i = 0; i < visible.length; i++) {
      const it = visible[i];
      if (it.mediaType !== 'episode') continue;
      let grp = map.get(it.seriesKey);
      if (!grp) {
        grp = {
          seriesKey: it.seriesKey,
          title: it.seriesTitle || it.title,
          posterUrl: it.posterUrl,
          backdropUrl: it.backdropUrl,
          overview: it.overview,
          year: it.year,
          rating: it.rating,
          tmdbId: it.tmdbId,
          episodes: []
        };
        map.set(it.seriesKey, grp);
      }
      grp.episodes.push(it);
      if (!grp.posterUrl && it.posterUrl) grp.posterUrl = it.posterUrl;
      if (!grp.overview && it.overview) grp.overview = it.overview;
    }
    const groups = Array.from(map.values());
    groups.forEach(g => {
      g.episodes.sort((a, b) => (a.seasonNo !== b.seasonNo ? a.seasonNo - b.seasonNo : a.episodeNo - b.episodeNo));
    });
    this.cachedSeriesMediaRef = this.mediaItems;
    this.cachedSeriesHiddenRef = this.hiddenFolders;
    this.cachedSeriesVaultRef = this.vaultEntries;
    this.cachedSeriesUnlocked = this.vaultUnlocked;
    this.cachedSeriesGroups = groups;
    return groups;
  }

  // ---------------------------------------------------------------- 多版本影片聚合

  private static normalizeMovieGroupTitle(title: string): string {
    return (title || '')
      .toLowerCase()
      .replace(/[\s\-_.:：·•,，'’"“”()（）\[\]【】]+/g, '')
      .trim();
  }

  private static movieVersionKey(item: MediaItem): string {
    if (item.tmdbId > 0) {
      return `tmdb:${item.tmdbId}`;
    }
    const normTitle = AppStore.normalizeMovieGroupTitle(item.title || item.originalTitle || item.fileName);
    return `title:${normTitle}::${item.year || 0}`;
  }

  private static qualityScore(item: MediaItem): number {
    const q = `${item.qualityTag || ''} ${item.fileName || ''}`.toUpperCase();
    let score = 0;
    if (q.includes('4K') || q.includes('2160')) score += 4000;
    else if (q.includes('1080')) score += 2000;
    else if (q.includes('720')) score += 1000;
    if (q.includes('REMUX') || q.includes('BDMV') || q.includes('原盘')) score += 500;
    if (q.includes('DV') || q.includes('HDR') || q.includes('杜比')) score += 200;
    return score;
  }

  /** 按 TMDB ID 或归一化片名+年份聚合同一电影的多个清晰度/封装版本（遵守隐私保险库隐藏规则）。 */
  getMovieVersionGroups(): MovieVersionGroup[] {
    const visible = this.getVisibleMediaItems();
    const map = new Map<string, MediaItem[]>();
    for (let i = 0; i < visible.length; i++) {
      const it = visible[i];
      if (it.mediaType !== 'movie') continue;
      const key = AppStore.movieVersionKey(it);
      let list = map.get(key);
      if (!list) {
        list = [];
        map.set(key, list);
      }
      list.push(it);
    }
    const groups: MovieVersionGroup[] = [];
    map.forEach((versions: MediaItem[], groupKey: string) => {
      versions.sort((a: MediaItem, b: MediaItem) => {
        const qa = AppStore.qualityScore(a);
        const qb = AppStore.qualityScore(b);
        if (qa !== qb) return qb - qa;
        return (b.fileSize || 0) - (a.fileSize || 0);
      });
      groups.push({
        groupKey,
        primaryItem: versions[0],
        versions
      });
    });
    return groups;
  }

  /** 返回指定电影条目的全部可用版本（含自身；遵循隐私保险库隐藏规则）。 */
  getMediaVersions(itemId: string): MediaItem[] {
    const visible = this.getVisibleMediaItems();
    const target = visible.find((it: MediaItem) => it.id === itemId && it.mediaType === 'movie');
    if (!target) return [];
    const targetKey = AppStore.movieVersionKey(target);
    const versions: MediaItem[] = [];
    for (let i = 0; i < visible.length; i++) {
      const it = visible[i];
      if (it.mediaType !== 'movie') continue;
      if (AppStore.movieVersionKey(it) === targetKey) {
        versions.push(it);
      }
    }
    versions.sort((a: MediaItem, b: MediaItem) => {
      const qa = AppStore.qualityScore(a);
      const qb = AppStore.qualityScore(b);
      if (qa !== qb) return qb - qa;
      return (b.fileSize || 0) - (a.fileSize || 0);
    });
    return versions;
  }

  // ---------------------------------------------------------------- 音乐库

  getMusicTracks(): MediaItem[] {
    return this.getVisibleMediaItems().filter(it => it.mediaType === 'track');
  }

  /**
   * 按「片源 + 歌手 + 专辑」聚合音乐。
   * 曲序按 trackNo（内嵌标签或文件名前缀）排，缺失时按曲名，避免每次进页面顺序乱跳。
   */
  getMusicAlbums(): MusicAlbum[] {
    if (
      this.cachedMusicMediaRef === this.mediaItems &&
      this.cachedMusicHiddenRef === this.hiddenFolders &&
      this.cachedMusicVaultRef === this.vaultEntries &&
      this.cachedMusicUnlocked === this.vaultUnlocked
    ) {
      return this.cachedMusicAlbums;
    }
    const map = new Map<string, MusicAlbum>();
    // 同一张专辑可能同时来自本机与 NAS：按「歌手 + 专辑」合并，曲目按标题/轨号/时长去重
    const seen = new Map<string, MediaItem>();
    const tracks = this.getMusicTracks();
    for (let i = 0; i < tracks.length; i++) {
      const it = tracks[i];
      const artist = it.artist || '未知歌手';
      const album = it.album || '未知专辑';
      const key = `album_${artist}_${album}`.toLowerCase();
      let grp = map.get(key);
      if (!grp) {
        grp = { albumKey: key, album, artist, coverUrl: '', tracks: [] };
        map.set(key, grp);
      }
      if (!grp.coverUrl && it.posterUrl) grp.coverUrl = it.posterUrl;

      const dedupeKey = `${key}|${it.title.toLowerCase()}|${it.trackNo || 0}|${Math.round(it.durationMs)}`;
      const prev = seen.get(dedupeKey);
      if (prev) {
        if (prev.sourceType !== 'local' && it.sourceType === 'local') {
          seen.set(dedupeKey, it);
        }
        continue;
      }
      seen.set(dedupeKey, it);
    }
    const albums = Array.from(map.values());
    seen.forEach((it: MediaItem) => {
      const artist = it.artist || '未知歌手';
      const album = it.album || '未知专辑';
      const key = `album_${artist}_${album}`.toLowerCase();
      const grp = map.get(key);
      if (grp) grp.tracks.push(it);
    });
    albums.forEach(a => {
      a.tracks.sort((x, y) => {
        const xn = x.trackNo || 0;
        const yn = y.trackNo || 0;
        if (xn !== yn) {
          if (xn === 0) return 1;
          if (yn === 0) return -1;
          return xn - yn;
        }
        return x.title.localeCompare(y.title, 'zh-CN');
      });
    });
    this.cachedMusicMediaRef = this.mediaItems;
    this.cachedMusicHiddenRef = this.hiddenFolders;
    this.cachedMusicVaultRef = this.vaultEntries;
    this.cachedMusicUnlocked = this.vaultUnlocked;
    this.cachedMusicAlbums = albums;
    return albums;
  }

  /** 音乐播放队列：同一张专辑的全部曲目；条目不在库中时至少返回它自己。 */
  getMusicQueue(item: MediaItem): MediaItem[] {
    const albums = this.getMusicAlbums();
    const hit = albums.find(a => a.tracks.some(t => t.id === item.id));
    if (hit && hit.tracks.length > 0) return hit.tracks;
    return [item];
  }

  getMusicHistory(): WatchHistoryRecord[] {
    return this.watchHistory.filter(h => this.isTrackItemId(h.itemId));
  }

  handleIncomingFileWant(uri: string): void {
    if (!uri) return;
    const decoded = decodeURIComponent(uri);
    const slash = decoded.lastIndexOf('/');
    const fileName = slash >= 0 ? decoded.substring(slash + 1) : 'external_video.mp4';
    const parentDir = slash > 0 ? decoded.substring(0, slash) : '';

    // 系统「打开方式」送进来的音频：直接进音乐播放页
    if (Formatters.isAudioFile(fileName)) {
      const track = Formatters.parseTrackInfo(fileName, parentDir);
      this.pendingLaunchItem = {
        id: `track_external_${uri}`,
        sourceId: AppConstants.LOCAL_SOURCE_ID,
        sourceType: 'local',
        remotePath: uri,
        streamUrl: uri,
        fileName,
        fileSize: 0,
        mediaType: 'track',
        seriesKey: `album_external_${track.album}`,
        seriesTitle: track.album || '外部音乐',
        seasonNo: 1,
        episodeNo: 0,
        title: track.title,
        originalTitle: track.artist,
        year: 0,
        overview: '通过系统“打开方式”直接播放',
        posterUrl: '',
        backdropUrl: '',
        rating: 0,
        qualityTag: 'AUDIO',
        tmdbId: 0,
        durationMs: 0,
        subtitleUrl: '',
        addedAt: Date.now(),
        artist: track.artist,
        album: track.album,
        trackNo: track.trackNo
      };
      return;
    }

    const parsed = Formatters.parseMediaFilename(fileName);
    this.pendingLaunchItem = {
      id: `want_${uri}`,
      sourceId: 'local_device',
      sourceType: 'local',
      remotePath: uri,
      streamUrl: uri,
      fileName,
      fileSize: 0,
      mediaType: parsed.mediaType,
      seriesKey: `want_${parsed.cleanTitle}`,
      seriesTitle: parsed.cleanTitle,
      seasonNo: parsed.seasonNo,
      episodeNo: parsed.episodeNo,
      title: parsed.cleanTitle,
      originalTitle: '',
      year: parsed.year,
      overview: '通过系统“打开方式”直接唤起播放',
      posterUrl: '',
      backdropUrl: '',
      rating: 0,
      qualityTag: parsed.qualityTag,
      tmdbId: 0,
      durationMs: 0,
      subtitleUrl: '',
      addedAt: Date.now()
    };
  }
}
