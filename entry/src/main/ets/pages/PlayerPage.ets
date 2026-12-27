import { AVCastPicker, AVCastPickerColorMode, avSession } from '@kit.AVSessionKit';
import { VideoCast, CastSource, CastHost } from '../services/VideoCast';
import { LibraryCatalog } from '../services/LibraryCatalog';
import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PiPWindow, window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { KeyCode } from '@kit.InputKit';
import {
  IjkMediaPlayer,
  OnTimedTextListener,
  PropertiesType,
  OnCompletionListener,
  OnErrorListener,
  OnInfoListener,
  OnPreparedListener,
  OnVideoSizeChangedListener
} from '@ohos/ijkplayer';
import { SubtitleRouting } from '../common/SubtitleRouting';
import { PlaybackTelemetry } from '../common/PlaybackTelemetry';
import { SoftSeekGate } from '../common/SoftSeekGate';
import { SoftTrackCatalog, SoftTextTimeline } from '../common/SoftTrackCatalog';
import prismNative, { BitmapSubtitleFrame, MediaChapter, MediaProbeResult, ScrubThumbnail, UnifiedPlayerEvent } from 'libprismplayer.so';
import { playerMenuOptions } from '../common/MenuSurface';
import { AppConstants } from '../common/Constants';
import { Formatters } from '../common/Formatters';
import { ThemeManager } from '../common/ThemeManager';
import {
  AspectMode,
  DecoderEngineMode,
  MediaItem,
  MediaSource,
  PlayerLaunchParams,
  PlayerTrackItem,
  SubtitleCue,
  SubtitlePageRoute,
  WatchHistoryRecord,
} from '../common/Types';
import { SubtitleOverlay } from '../components/SubtitleOverlay';
import { SubtitleMaskBand } from '../components/SubtitleMaskBand';
import { SubtitleAssistPage } from '../components/subtitle/SubtitleAssistPage';
import { SubtitleHubPage } from '../components/subtitle/SubtitleHubPage';
import { SubtitleMaskPage } from '../components/subtitle/SubtitleMaskPage';
import { SubtitleOnlinePage } from '../components/subtitle/SubtitleOnlinePage';
import { SubtitleStylePage } from '../components/subtitle/SubtitleStylePage';
import { SubtitleSyncPage } from '../components/subtitle/SubtitleSyncPage';
import { SubtitleTracksPage } from '../components/subtitle/SubtitleTracksPage';
import { computePictureRect, PictureRect } from '../common/VideoLayout';
import {
  AbLoopController,
  clampAudioDelayMs,
  clampVideoZoom,
  clampVolumeGainPct,
  computeAlignedPictureRect,
  computeEffectivePlayerVolume,
  computeRotationFitScale,
  subtitleClearance,
  formatAudioDelayLabel,
  formatSleepTimerRemain,
  isPointInMaskZone,
  nextVideoRotation,
  resolveLongPressAction,
  SleepTimerController,
  SleepTimerMode
} from '../common/PlayerControls';
import { AppStore } from '../services/AppStore';
import { AVSessionService } from '../services/AVSessionService';
import { MusicPlayerService } from '../services/MusicPlayerService';
import { BurnSubDetector } from '../services/BurnSubDetector';
import { CodecCapability } from '../services/CodecCapability';
import { ContinuePermission } from '../services/ContinuePermission';
import { PcSurfaceService } from '../services/PcSurfaceService';
import { ContinuePayload } from '../services/PlaybackHandoff';
import { ReviewPrompt } from '../services/ReviewPrompt';
import { ShareService } from '../services/ShareService';
import { RemoteSourceClient } from '../services/RemoteSourceClient';
import { NetworkChangeEvent, NetworkMonitor } from '../services/NetworkMonitor';
import { SubtitleSession, SubtitleSessionHost } from '../services/SubtitleSession';

interface ResolvedPlaybackUrl {
  url: string;
  isLocalFd: boolean;
}

interface QueueLaunchParams extends PlayerLaunchParams {
  keepFullscreen?: boolean;
  enteredInPortrait?: boolean;
}

interface IjkSelectionReader {
  _getPropertyLong(surface: string, property: string, fallback: string): number;
}

interface IjkMediaInfo {
  meta?: string;
}

@ComponentV2
struct PlayerDrawerChip {
  @Param label: string = '';
  @Param active: boolean = false;
  @Event onTap: () => void = () => {};

  build() {
    Text(this.label)
      .width('100%')
      .height(36)
      .fontSize(12)
      .fontWeight(this.active ? FontWeight.Bold : FontWeight.Medium)
      .fontColor(this.active ? Color.White : '#9CA3AF')
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .padding({ left: 4, right: 4 })
      .borderRadius(8)
      .backgroundColor(this.active ? '#235BC4' : '#14161D')
      .border({ width: 0.7, color: this.active ? '#3B82F6' : '#1FFFFFFF' })
      .onClick(() => this.onTap())
  }
}

@Entry
@ComponentV2
struct PlayerPage {
  @Local store: AppStore = AppStore.getInstance();
  @Local mediaItem: MediaItem | null = null;
  @Local mediaSource: MediaSource | undefined = undefined;

  @Local engineMode: DecoderEngineMode = 'native_hw';
  @Local isPlaying: boolean = false;
  @Local isBuffering: boolean = true;
  @Local positionMs: number = 0;
  @Local durationMs: number = 0;
  @Local videoWidth: number = 1920;
  @Local videoHeight: number = 1080;
  @Local playbackRate: number = 1.0;
  @Local volume: number = 1.0;
  @Local muted: boolean = false;
  @Local screenBrightness: number = 1.0;
  @Local aspectMode: AspectMode = 'fit';

  @Local showControls: boolean = true;
  @Local screenLocked: boolean = false;
  @Local isFullscreen: boolean = false;
  @Local drawerTab: 'none' | 'settings' | 'audio' | 'speed' = 'none';
  @Local controlsHeightVp: number = 104;
  @Local trackFeedback: string = '';
  @Local subtitlePage: SubtitlePageRoute = 'none';
  @Local showStatsOsd: boolean = false;
  @Local ijkFrameStats: string = '';
  @Local ijkQueueStats: string = '';
  @Local otherEditions: MediaItem[] = [];
  private sourceFps: number = 0;
  private lastFrameStatsMs: number = 0;
  private lastProxyStatsMs: number = 0;
  private lastProxyBytes: number = 0;
  @Local errorBanner: string = '';
  @Local toastText: string = '';
  @Local viewportWidthVp: number = 360;
  @Local viewportHeightVp: number = 780;
  @Local gestureKind: 'none' | 'seek' | 'vol' | 'bright' | 'zoom' = 'none';
  @Local gestureLabel: string = '';
  @Local gestureSubLabel: string = '';
  @Local gestureRatio: number = 0;

  // P1: 长按倍速、画面缩放/旋转/镜像、音量增益与音频延迟、后台听音、睡眠定时、A-B 复读
  @Local longPressBoostRate: number = 2.0;
  @Local longPressBoosting: boolean = false;
  private rateBeforeLongPress: number = 1.0;
  @Local videoScale: number = 1.0;
  @Local videoRotateDeg: number = 0;
  @Local videoMirrorH: boolean = false;
  private pinchStartScale: number = 1.0;
  @Local volumeGainPct: number = 100;
  @Local audioDelayMs: number = 0;
  @Local backgroundAudioEnabled: boolean = false;
  private backgroundTaskActive: boolean = false;
  private backgroundTaskGen: number = 0;
  private backgroundTaskPromise: Promise<void> | null = null;
  private pausedByPageHide: boolean = false;
  @Local sleepTimerMode: 'off' | '15m' | '30m' | '60m' | 'episode' = 'off';
  @Local sleepTimerRemainSec: number = 0;
  @Local abPointAMs: number = -1;
  @Local abPointBMs: number = -1;
  private lastTouchY: number = -1;

  @Local tracks: PlayerTrackItem[] = [];
  @Local selectedAudioTrack: number = -1;
  @Local probingTracks: boolean = false;
  @Local pendingAudio: number = -1;
  private audioDeadline: number = 0;
  private ijkPrepared: boolean = false;
  private ijkRestored: boolean = false;
  private ijkProbeVersion: number = 0;
  private ijkText: SoftTextTimeline = new SoftTextTimeline();
  @Local waitingForIjkFrame: boolean = false;
  @Local pauseAtFirstFrame: boolean = false;
  private ijkSeek: SoftSeekGate = new SoftSeekGate();
  private ijkAdvancing: boolean = false;
  private protectResumeUntilMs: number = 0;
  private ijkSwitchAtStartup: boolean = false;
  private savedIjkAudio: number = -1;
  private savedIjkSubtitle: number = -1;
  @Local activeCues: SubtitleCue[] = [];
  // Burned-in subtitle occlusion drag interaction stays player-owned; values live in SubtitleSession.
  @Local maskAdjusting: boolean = false;
  @Local maskPeeking: boolean = false;

  @Local proxyHitRate: string = '0%';
  @Local proxyBytesText: string = '0 MB';
  @Local proxyResolvedUrl: string = '';
  /** 进度条缓冲段：当前读点前方连续缓存的字节/终点毫秒 */
  @Local bufferedAheadBytes: number = 0;
  @Local bufferedStartMs: number = 0;
  @Local bufferedEndMs: number = 0;
  @Local playerBufferedMs: number = 0;
  @Local cacheBitmap: string = '';
  private streamTotalBytes: number = 0;
  private playerBufferedAtPos: number = 0;
  private playerBufferedAtWall: number = 0;
  private cachedSeekUntilMs: number = 0;
  private nativeVideoOnly: boolean = false;
  private nativeEverPlayed: boolean = false;
  private nativePlayIssuedAt: number = 0;
  private plexBypassDownloadParam: boolean = false;
  private lastProgressSaveAt: number = 0;
  private pendingAc3Index: number = -1;
  private ac3Timer: number = -1;
  private ac3WaitStart: number = 0;
  private nativeResolvedUrl: string = '';
  private audioCompanion: IjkMediaPlayer | null = null;
  private audioCompanionReady: boolean = false;
  private audioCompanionStarting: boolean = false;
  private lastAudioSyncAt: number = 0;
  /** 上游拉取速度（含预取），和播放消费分开统计 */
  @Local prefetchMbps: number = 0;
  /** 一级缓存（RAM）与二级缓存（磁盘）占用 */
  @Local ramCacheBytes: number = 0;
  @Local diskCacheBytes: number = 0;
  private prefetchSampleBytes: number = 0;
  private prefetchSampleAt: number = 0;
  /** 当前解码路由的真实原因：只在回落/换轨时写入，默认硬解时为空 */
  @Local routeReason: string = '';
  /** 当前片源推断出的编码 mime，用于设备硬解能力查询与 OSD 展示 */
  @Local activeCodecMime: string = '';

  // ---- 卡顿判据：读点前方缓存还能撑几秒，而不是瞬时网速 ----
  /** 内容平均码率（Mbps），由文件大小与时长推算 */
  @Local contentMbps: number = 0;
  /** 前方连续缓存按当前倍速还能播的秒数（内存 + 磁盘合计） */
  @Local bufferAheadSec: number = 0;
  @Local bufferState: string = '稳定';
  @Local bufferFromProxy: boolean = false;
  private bufferLowSince: number = 0;
  private supplyWarned: boolean = false;
  private supplyLowSince: number = 0;
  /** 起播/跳转时刻：前 8 秒还在填缓冲，低缓冲不算故障 */
  private bufferEpochAt: number = 0;
  @Local isFavorite: boolean = false;
  @Local playlist: MediaItem[] = [];
  @Local showQueue: boolean = false;

  @Local subtitle: SubtitleSession = new SubtitleSession();

  private nativePlayerId: number = 0;
  private unifiedPlayerId: number = 0;
  private nativeSurfaceReady: boolean = false;
  private ijkPlayer: IjkMediaPlayer | null = null;
  private ijkContext: object | null = null;
  private activeStreamId: string = '';
  private openedFd: number = -1;
  private startPosMs: number = 0;
  private appliedStartSeek: boolean = false;
  private isSeekingSlider: boolean = false;
  @Local skipIntroSec: number = 0;
  @Local skipOutroSec: number = 0;
  private introSkipped: boolean = false;
  private gestureStartPosMs: number = 0;
  private gestureStartVol: number = 1.0;
  private gestureStartBright: number = 0.8;
  private lastTouchX: number = -1;
  private panZone: 'none' | 'seek' | 'vol' | 'bright' = 'none';
  private enteredInPortrait: boolean = true;
  private handingOffFullscreen: boolean = false;
  private resumeAudioTrackIndex: number = -1;
  private appliedResumeTracks: boolean = false;

  private tickTimer: number = -1;
  private hideControlsTimer: number = -1;
  /** 硬解启动看门狗：DTS/TrueHD 这类系统不支持的音轨不会报 error，只会一直不出画面。 */
  private nativeStartTimer: number = -1;
  /** 位置推进看门狗：部分流不上报缓冲事件，只能靠位置停住来判定卡顿。 */
  private lastPlayPosMs: number = -1;
  private lastPlayPosAt: number = 0;
  private stallBuffering: boolean = false;
  private cast: VideoCast = new VideoCast();
  @Local castOpen: boolean = false;
  @Local castReady: boolean = false;
  @Local castDevice: string = '';
  @Local castMessage: string = '';
  @Local castEnabled: boolean = false;
  @Local castSliding: boolean = false;
  @Local castPreview: number = 0;
  private castGeneration: number = 0;
  private castSaveMs: number = 0;
  private isInBackground: boolean = false;
  private avSession: AVSessionService = new AVSessionService();
  private abLoop: AbLoopController = new AbLoopController();
  private sleepTimer: SleepTimerController = new SleepTimerController();
  @Local sentenceRepeatActive: boolean = false;
  private sessionWatchedMs: number = 0;
  private sessionLastTickWallMs: number = 0;
  private sessionHadError: boolean = false;
  private sessionReviewRecorded: boolean = false;
  private avSessionStartPromise: Promise<void> | null = null;
  private nativeController: XComponentController = new XComponentController();
  private ijkController: XComponentController = new XComponentController();
  private pipController: PiPWindow.PiPController | null = null;
  private pipActive: boolean = false;
  private pcSurfaceShown: boolean = false;
  private lastPcTaskAt: number = 0;
  /** 页面退出后禁止再往系统栏写数据，否则退出播放页会留下一个点不掉的图标。 */
  private pageActive: boolean = true;

  // P2: 章节导航、进度条缩略图预览、图形字幕（PGS/VobSub）与网络切换自动重连
  @Local chapters: MediaChapter[] = [];
  @Local scrubThumbPixelMap: image.PixelMap | null = null;
  @Local scrubThumbTimeMs: number = -1;
  @Local activeBitmapPixelMap: image.PixelMap | null = null;
  @Local activeBitmapFrame: BitmapSubtitleFrame | null = null;
  private bitmapSubSessionId: number = 0;
  private bitmapGeneration: number = 0;
  private pixelGeneration: number = 0;
  private externalBitmap: boolean = false;
  private containerTracks: PlayerTrackItem[] = [];
  private probeReady: boolean = false;
  private embeddedRestored: boolean = false;
  private lastBitmapFrameStartMs: number = -1;
  private lastScrubThumbReqAt: number = 0;
  private scrubThumbBusy: boolean = false;
  private windowChromeRestored: boolean = false;
  private exitingPage: boolean = false;
  private networkMonitor: NetworkMonitor = new NetworkMonitor();

  aboutToAppear(): void {
    ThemeManager.setPlayerImmersive(true);
    this.skipIntroSec = this.store.settings.autoSkipIntroSec;
    this.skipOutroSec = this.store.settings.autoSkipOutroSec;
    this.introSkipped = false;
    this.enteredInPortrait = !this.store.isLandscape;
    // 视频与音乐互斥：起播视频前先停掉音乐（userInitiated=true 同步停掉音乐的后台任务，避免冲突）
    MusicPlayerService.getInstance().pause(true);
    this.startNetworkMonitor();

    const rawParams = this.getUIContext().getRouter().getParams() as QueueLaunchParams | undefined;
    if (rawParams && rawParams.item) {
      if (rawParams.item.mediaType === 'track') {
        this.getUIContext().getRouter().replaceUrl({
          url: 'pages/MusicPlayerPage',
          params: { item: rawParams.item, queue: [rawParams.item] }
        });
        return;
      }
      if (rawParams.keepFullscreen) {
        this.isFullscreen = true;
        this.enteredInPortrait = rawParams.enteredInPortrait === true;
      }
      this.mediaItem = rawParams.item;
      this.mediaSource = rawParams.source;
      this.startPosMs = rawParams.startPositionMs || 0;
      this.durationMs = rawParams.item.durationMs || 0;
      this.isFavorite = rawParams.item.isFavorite === true;
      this.playlist = rawParams.playlist && rawParams.playlist.length > 0 ? rawParams.playlist : [];
    }
    // 统一硬解优先：不再按封装/音轨预判软解，所有格式先交给系统 AVPlayer；
    // 硬解报错时由 native error 分支自动切到 FFmpeg，并保留当前播放位置。
    this.engineMode = 'native_hw';
    if (this.mediaItem) {
      this.activeCodecMime = CodecCapability.hintMime(this.mediaItem);
      if (this.mediaItem.sourceType === 'bilibili') {
        // B 站 CDN 校验 Referer，只有 ijk 可注入自定义头，这条源仍直连软解
        this.engineMode = 'ffmpeg_sw';
        this.routeReason = 'B 站直链需 Referer';
      }
    }

    // Launch params only override subtitle state when explicitly meaningful; the session
    // falls back to the watch record (delay / embedded track / mask) on its own.
    let initialSubtitleDelay: number | undefined = undefined;
    let initialSubtitleTrack: number | undefined = undefined;
    if (rawParams) {
      this.resumeAudioTrackIndex = rawParams.audioTrackIndex !== undefined ? rawParams.audioTrackIndex : -1;
      if (rawParams.subtitleTrackIndex !== undefined && rawParams.subtitleTrackIndex >= 0) {
        initialSubtitleTrack = rawParams.subtitleTrackIndex;
      }
      if (rawParams.subtitleDelayMs !== undefined && rawParams.subtitleDelayMs !== 0) {
        initialSubtitleDelay = rawParams.subtitleDelayMs;
      }
      if (rawParams.playbackRate !== undefined && rawParams.playbackRate > 0) {
        this.playbackRate = rawParams.playbackRate;
      }
    }
    // Resume memory: fall back to the saved watch record for audio track and playback rate.
    if (this.mediaItem) {
      const hist = this.store.getHistoryForItem(this.mediaItem.id);
      if (hist && !hist.finished) {
        this.resumeAudioTrackIndex = this.resumeAudioTrackIndex >= 0 ? this.resumeAudioTrackIndex : hist.audioTrackIndex;
        if (!(rawParams && rawParams.playbackRate !== undefined) && hist.playbackRate > 0) {
          this.playbackRate = hist.playbackRate;
        }
      }
      this.attachSubtitleSession(initialSubtitleDelay, initialSubtitleTrack);
      this.savedIjkAudio = this.resumeAudioTrackIndex;
      this.savedIjkSubtitle = SubtitleRouting.stream(this.subtitle.selectedEmbeddedTrack);
    }

    this.store.ensureNativeProxy();
    this.startTickLoop();
    this.scheduleHideControls();
    // 播放页是唯一能解释「可能接到别的设备上看」这句话的上下文，接续权限只在这里问一次
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (ctx) ContinuePermission.ensure(ctx, this.store).catch(() => {});
    } catch (_e) {
      // Ignore: permission is optional for local playback
    }
    this.syncLivePlayback();
  }

  private attachSubtitleSession(delayOverride: number | undefined, trackOverride: number | undefined): void {
    if (!this.mediaItem) return;
    const host = new SubtitleSessionHost();
    host.isLocalPlayback = (): boolean => this.isLocalPlayback();
    host.captureSubtitleTime = (): number => {
      const position = this.positionMs;
      if (this.isPlaying) this.pausePlaybackOnly();
      return position;
    };
    host.getPlaybackDurationMs = (): number => this.durationMs;
    host.getCacheDir = (): string => {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return ctx ? ctx.cacheDir : '';
    };
    host.getFilesDir = (): string => {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return ctx ? ctx.filesDir : '';
    };
    host.applyEmbeddedTrack = (index: number): boolean => this.applyEmbeddedTrackSelection(index);
    host.clearEmbeddedTrack = (index: number): void => this.clearEmbeddedTrackSelection(index);
    host.openSup = (file: string, current: () => boolean): Promise<boolean> => this.openExternalSup(file, current);
    host.closeSup = (): void => {
      if (this.externalBitmap) this.closeBitmapSubtitle();
    };
    host.syncBitmap = (): void => this.syncBitmapClock(this.positionMs);
    host.syncWatchProgress = (): void => this.persistProgressNow();
    this.subtitle.attach(
      host,
      this.mediaItem,
      this.mediaSource,
      this.engineMode === 'native_hw',
      delayOverride,
      trackOverride
    );
    this.activeCues = [];
  }

  aboutToDisappear(): void {
    this.pageActive = false;
    this.exitingPage = true;
    this.networkMonitor.stop();
    this.cancelActiveGestures();
    this.stopTickLoop();
    if (this.hideControlsTimer >= 0) {
      clearTimeout(this.hideControlsTimer);
      this.hideControlsTimer = -1;
    }
    this.abLoop.clear();
    this.abPointAMs = -1;
    this.abPointBMs = -1;
    this.sentenceRepeatActive = false;
    this.sleepTimer.arm('off');
    this.sleepTimerMode = 'off';
    this.sleepTimerRemainSec = 0;
    const reviewWatchedMs = this.sessionWatchedMs;
    const reviewPosMs = this.positionMs;
    const reviewDurMs = this.durationMs;
    const reviewHadError = this.sessionHadError || this.errorBanner.length > 0;
    const shouldCheckReview = !this.sessionReviewRecorded;
    this.sessionReviewRecorded = true;
    const reviewCtx = this.store.getAppContext();
    // 先立即捕获当前进度快照并延迟到转场动画结束后落库与通知首页，
    // 避免退场动画过程中同步修改 store.watchHistory 触发底层首页全树重绘而卡顿。
    const exitSnapshot = this.buildWatchProgressRecord(false);
    this.teardownPlayers();
    this.subtitle.detach();
    this.stopBackgroundTask();
    this.avSession.release();
    this.releasePip();
    this.hidePcSurface();
    this.setWindowKeepScreenOn(false);
    if (!this.handingOffFullscreen) this.restoreWindowDefaults();
    setTimeout(() => {
      if (exitSnapshot) {
        const newer = this.store.getHistoryForItem(exitSnapshot.itemId);
        if (!newer || newer.updatedAt <= exitSnapshot.updatedAt) this.store.saveWatchProgress(exitSnapshot);
      }
      if (SubtitleSession.getInstance() === this.subtitle) this.store.setLivePlayback(null);
      if (shouldCheckReview) {
        ReviewPrompt.onPlaybackSessionEnded(
          this.store,
          reviewCtx,
          reviewWatchedMs,
          reviewPosMs,
          reviewDurMs,
          false,
          reviewHadError,
          true
        ).catch(() => {});
      }
    }, 320);
  }

  onPageHide(): void {
    this.isInBackground = true;
    if (this.castReady && !this.exitingPage) return;
    this.cancelActiveGestures();
    if (this.exitingPage) {
      // 正在返回退场：仅立即静音/暂停解码，避免在退场动画中同步落库触发底层首页重绘
      if (this.isPlaying) {
        this.isPlaying = false;
        if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
          try { prismNative.pausePlayer(this.nativePlayerId); } catch (_e) { /* ignore */ }
        } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
          try { prismNative.pauseUnifiedPlayer(this.unifiedPlayerId); } catch (_e) { /* ignore */ }
        } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
          try { this.ijkPlayer.pause(); } catch (_e) { /* ignore */ }
        }
      }
      return;
    }
    if (this.pipActive) {
      return;
    }
    if (this.backgroundAudioEnabled) {
      if (this.isPlaying) {
        this.ensureBackgroundTask();
        this.syncAVSession();
      }
      return;
    }
    if (this.waitingForIjkFrame && !this.ijkPrepared) {
      this.pausedByPageHide = true;
      return;
    }
    if (this.isPlaying) {
      this.pausedByPageHide = true;
      this.pausePlaybackOnly();
    }
  }

  onPageShow(): void {
    this.isInBackground = false;
    if (this.castReady) return;
    if (this.pausedByPageHide) {
      this.pausedByPageHide = false;
      if (!this.isPlaying && this.pageActive && (!this.waitingForIjkFrame || this.ijkPrepared)) {
        this.resumePlaybackOnly();
      }
    }
  }

  private applyRestoreToWindow(win: window.Window): void {
    win.setWindowBrightness(-1).catch(() => {});
    if (this.isFullscreen) {
      win.setWindowLayoutFullScreen(false).catch(() => {});
      // 重新启用系统栏会把栏颜色刷回默认值，所以要在它落地之后再按主题上色
      win.setWindowSystemBarEnable(['status', 'navigation']).then(() => {
        ThemeManager.restoreChrome();
      }).catch(() => {
        ThemeManager.restoreChrome();
      });
      if (this.store.currentBreakpoint === 'sm' || this.store.currentBreakpoint === 'md') {
        win.setPreferredOrientation(
          this.enteredInPortrait ? window.Orientation.PORTRAIT : window.Orientation.UNSPECIFIED
        ).catch(() => {});
      }
    } else {
      ThemeManager.restoreChrome();
    }
  }

  /**
   * 在触发返回动作的瞬间就恢复窗口主题色与系统栏（而不是等到 350ms 退场动画结束的 aboutToDisappear），
   * 消除返回后状态栏与底部导航条延迟变浅色的问题。
   */
  private prepareExitWindowChrome(): void {
    if (this.windowChromeRestored) return;
    this.windowChromeRestored = true;
    ThemeManager.setPlayerImmersive(false);
    const cachedWin = ThemeManager.getMainWindow();
    if (cachedWin) {
      this.applyRestoreToWindow(cachedWin);
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win) => {
        this.applyRestoreToWindow(win);
      });
    } catch (_e) {
      // Ignore
    }
  }

  private restoreWindowDefaults(): void {
    this.prepareExitWindowChrome();
  }

  private applyBrightness(level: number): void {
    this.screenBrightness = Math.max(0.05, Math.min(1.0, level));
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win) => {
        // Software overlay dimmer guarantees immediate preview on emulators; window brightness sets panel luminance on devices
        win.setWindowBrightness(Math.max(0.05, this.screenBrightness)).catch(() => {});
      });
    } catch (_e) {
      // Ignore
    }
  }

  private setWindowKeepScreenOn(on: boolean): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win) => {
        win.setWindowKeepScreenOn(on);
      });
    } catch (_e) {
      // Ignore
    }
  }

  private toggleFullscreen(): void {
    this.isFullscreen = !this.isFullscreen;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win) => {
        if (this.store.currentBreakpoint === 'lg' || this.store.currentBreakpoint === 'xl') {
          if (this.isFullscreen) win.maximize();
          else win.recover();
        } else {
          win.setWindowLayoutFullScreen(this.isFullscreen).catch(() => {});
          win.setWindowSystemBarEnable(this.isFullscreen ? [] : ['status', 'navigation']).catch(() => {});
          win.setPreferredOrientation(
            this.isFullscreen
              ? window.Orientation.LANDSCAPE
              : (this.enteredInPortrait ? window.Orientation.PORTRAIT : window.Orientation.UNSPECIFIED)
          ).catch(() => {});
        }
      });
    } catch (_e) {
      // Ignore
    }
    this.showBriefToast(this.isFullscreen ? '已切换横屏全屏' : '已退出全屏');
  }

  private showBriefToast(msg: string): void {
    this.toastText = msg;
    setTimeout(() => {
      if (this.toastText === msg) {
        this.toastText = '';
      }
    }, 1800);
  }

  private scheduleHideControls(): void {
    if (this.hideControlsTimer >= 0) {
      clearTimeout(this.hideControlsTimer);
    }
    this.hideControlsTimer = setTimeout(() => {
      if (this.isPlaying && !this.pauseAtFirstFrame && this.drawerTab === 'none') {
        this.showControls = false;
      }
    }, 3500);
  }

  private wakeControls(): void {
    this.showControls = true;
    this.scheduleHideControls();
  }

  private async resolvePlaybackUrl(): Promise<ResolvedPlaybackUrl> {
    if (!this.mediaItem) return { url: '', isLocalFd: false };
    let rawUrl = this.mediaItem.streamUrl;
    if (rawUrl.startsWith('file://') || rawUrl.startsWith('content://') || rawUrl.startsWith('/')) {
      return { url: rawUrl, isLocalFd: true };
    }

    const dynamicResolved = await RemoteSourceClient.resolvePlayableStream(this.mediaItem, this.mediaSource);
    rawUrl = dynamicResolved.streamUrl;
    if (dynamicResolved.subtitleUrl && dynamicResolved.subtitleUrl !== this.mediaItem.subtitleUrl &&
      this.subtitle.externalTracks.length === 0) {
      this.subtitle.loadSubtitleFromUrl(dynamicResolved.subtitleUrl);
    }

    // HLS (.m3u8) playlists contain relative segment URLs so players must fetch them directly from origin
    const lower = rawUrl.toLowerCase();
    if (lower.includes('.m3u8') || dynamicResolved.qualityTag === 'HLS') {
      return { url: rawUrl, isLocalFd: false };
    }
    if (this.mediaItem.sourceType === 'bilibili') {
      return { url: rawUrl, isLocalFd: false };
    }

    // Plex 流媒体端点对部分客户端会限速；download=1 走原文件直下路径。
    // 若服务端禁止下载（如共享库返回 403），失败后自动回退到普通流路径重试。
    if (this.mediaItem.sourceType === 'plex' && rawUrl.includes('/library/parts/') &&
        !this.plexBypassDownloadParam && !rawUrl.includes('download=1')) {
      rawUrl += (rawUrl.includes('?') ? '&' : '?') + 'download=1';
    }

    // Route progressive network / SMB / Plex / Emby / S3 / WebDAV / Alist URL through C++ Range-Caching Proxy
    const streamId = `s_${Date.now()}_${Math.floor(Math.random() * 10000)}`;
    this.activeStreamId = streamId;
    const proxyCfg = RemoteSourceClient.buildProxyConfig(rawUrl, this.mediaSource);
    const proxied = prismNative.registerProxyStream(streamId, proxyCfg);
    return { url: proxied || rawUrl, isLocalFd: false };
  }

  private startNetworkMonitor(): void {
    this.networkMonitor.start((ev: NetworkChangeEvent) => {
      if (!this.pageActive) return;
      if (this.castDevice && this.activeStreamId && (ev.switched || ev.kind === 'lost')) {
        this.cast.stop('网络已变化，请重新投屏');
      }
      if (ev.switched && ev.isConnected && this.activeStreamId) {
        hilog.info(0x0001, 'PrismNet', 'network switched netId=%{public}d, resetting proxy connections', ev.netId);
        try {
          prismNative.resetProxyConnections(this.activeStreamId);
        } catch (_e) { /* ignore */ }
        this.showBriefToast('网络已切换，正在自动续播');
        if (this.errorBanner) {
          this.errorBanner = '';
          this.startPosMs = Math.max(0, Math.round(this.positionMs));
          this.appliedStartSeek = false;
          if (this.engineMode === 'native_hw') {
            this.startNativeEngine();
          } else {
            this.startIjkEngine();
          }
        } else if (this.positionMs > 0 && (this.isPlaying || this.isBuffering)) {
          this.seekTo(this.positionMs);
        }
      }
    });
  }

  private probeChaptersForCurrentMedia(resolved: ResolvedPlaybackUrl): void {
    this.chapters = [];
    const version = this.ijkProbeVersion;
    const task: Promise<MediaProbeResult> = resolved.isLocalFd && this.openedFd >= 0
      ? prismNative.probeMediaFromFd(this.openedFd, 0, fs.statSync(this.openedFd).size)
      : prismNative.probeMediaFromUrl(resolved.url);
    task.then((result: MediaProbeResult) => {
      if (!this.pageActive || version !== this.ijkProbeVersion) return;
      this.chapters = result.chapters;
      this.containerTracks = SoftTrackCatalog.fromProbe(result.tracks);
    }).catch(() => {}).finally(() => {
      if (!this.pageActive || version !== this.ijkProbeVersion) return;
      this.probeReady = true;
      if (this.engineMode === 'unified_hw') this.refreshUnifiedTracks();
      else this.refreshNativeTracks();
      this.restoreEngineSubtitle();
    });
  }

  private restoreEngineSubtitle(): void {
    if (!this.probeReady || this.embeddedRestored || this.engineMode === 'ffmpeg_sw' || !this.isPlaying) return;
    const desired = this.subtitle.selectedEmbeddedTrack;
    if (desired < 0 || !this.tracks.length) return;
    this.embeddedRestored = true;
    const actual = this.tracks.find(t => t.kind === 'subtitle' && t.index === desired) ||
      this.tracks.find(t => t.kind === 'subtitle' && SubtitleRouting.stream(t.index) === SubtitleRouting.stream(desired));
    if (actual && this.applyEmbeddedTrackSelection(actual.index)) this.subtitle.markEmbeddedTrackApplied(actual.index);
    else this.subtitle.markEmbeddedTrackUnavailable();
  }

  private requestScrubThumbnail(timeMs: number): void {
    const now = Date.now();
    this.scrubThumbTimeMs = timeMs;
    if (this.scrubThumbBusy || now - this.lastScrubThumbReqAt < 250) return;
    this.lastScrubThumbReqAt = now;
    this.scrubThumbBusy = true;
    const emptyThumb: ScrubThumbnail = { ok: false, width: 0, height: 0, rgba: new ArrayBuffer(0) };
    const req: Promise<ScrubThumbnail> = this.openedFd >= 0
      ? prismNative.extractThumbnailFromFd(this.openedFd, 0, this.mediaItem ? this.mediaItem.fileSize : 0, Math.round(timeMs), 240)
      : (this.activeStreamId && this.nativeResolvedUrl
        ? prismNative.extractThumbnailFromProxy(this.activeStreamId, this.nativeResolvedUrl, Math.round(timeMs), 240)
        : Promise.resolve(emptyThumb));
    req.then(async (thumb: ScrubThumbnail) => {
      if (!this.pageActive || !this.isSeekingSlider || !thumb.ok || thumb.width <= 0 || thumb.height <= 0 || thumb.rgba.byteLength === 0) {
        return;
      }
      try {
        const pm = await image.createPixelMap(thumb.rgba, {
          editable: false,
          pixelFormat: image.PixelMapFormat.RGBA_8888,
          size: { width: thumb.width, height: thumb.height }
        });
        const old = this.scrubThumbPixelMap;
        this.scrubThumbPixelMap = pm;
        if (old) {
          old.release().catch(() => {});
        }
      } catch (_e) { /* ignore */ }
    }).catch(() => {}).finally(() => {
      this.scrubThumbBusy = false;
    });
  }

  private clearScrubThumbnail(): void {
    this.scrubThumbTimeMs = -1;
    const old = this.scrubThumbPixelMap;
    this.scrubThumbPixelMap = null;
    if (old) {
      old.release().catch(() => {});
    }
  }

  private async openExternalSup(path: string, current: () => boolean): Promise<boolean> {
    let sid = -1;
    if (path.endsWith('.idx')) {
      // The demuxer opens the matching .sub beside this private staged index.
      const dir = (this.getUIContext().getHostContext() as common.UIAbilityContext).filesDir + '/subtitles/';
      if (!path.startsWith(dir) || !/^sub_sup_[0-9a-f_]+\.idx$/.test(path.substring(dir.length))) return false;
      sid = await prismNative.openBitmapSubtitleSessionAsync(path, 0, 0, -1);
    } else {
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        sid = await prismNative.openBitmapSubtitleSessionAsync(file.fd, 0, fs.statSync(file.fd).size, -1);
      } finally { fs.closeSync(file); }
    }
    if (sid <= 0) return false;
    if (!this.pageActive || !current()) {
      prismNative.closeBitmapSubtitleSession(sid);
      return false;
    }
    this.deselectNativeText();
    this.closeBitmapSubtitle();
    this.savedIjkSubtitle = -1;
    this.ijkText.reset();
    this.bitmapSubSessionId = sid;
    this.externalBitmap = true;
    this.syncBitmapClock(this.positionMs);
    return true;
  }

  private deselectNativeText(): void {
    const old = this.subtitle.selectedEmbeddedTrack;
    if (this.nativePlayerId > 0 && old >= 0 && old < SubtitleRouting.containerBase) {
      try { prismNative.deselectPlayerTrack(this.nativePlayerId, old); } catch (_e) {}
    }
  }

  private async openBitmapSubtitleForTrack(index: number, label: string): Promise<void> {
    this.deselectNativeText();
    this.closeBitmapSubtitle();
    const generation = this.bitmapGeneration;
    const stream = SubtitleRouting.stream(index);
    let sid = -1;
    try {
      const url = this.activeStreamId && this.nativeResolvedUrl.startsWith('http://127.0.0.1:')
        ? this.nativeResolvedUrl + '?prism=caption' : this.nativeResolvedUrl;
      sid = this.openedFd >= 0
        ? await prismNative.openBitmapSubtitleSessionAsync(this.openedFd, 0, fs.statSync(this.openedFd).size, stream)
        : await prismNative.openBitmapSubtitleSessionAsync(url, 0, 0, stream);
    } catch (_e) {}
    if (this.bitmapGeneration !== generation || !this.pageActive) {
      if (sid > 0) prismNative.closeBitmapSubtitleSession(sid);
      return;
    }
    if (sid <= 0) {
      this.savedIjkSubtitle = -1;
      this.subtitle.markEmbeddedTrackUnavailable();
      this.subtitle.subtitleError = '图形字幕打开失败，请选择其他轨道';
      this.showBriefToast(this.subtitle.subtitleError);
      this.persistProgressNow();
      return;
    }
    this.bitmapSubSessionId = sid;
    this.syncBitmapClock(this.positionMs);
    this.showBriefToast('已启用图形字幕 · ' + label);
  }

  private clearBitmapFrame(): void {
    this.pixelGeneration++;
    this.lastBitmapFrameStartMs = -1;
    this.activeBitmapFrame = null;
    this.subtitle.activeBitmapCue = null;
    const old = this.activeBitmapPixelMap;
    this.activeBitmapPixelMap = null;
    if (old) old.release().catch(() => {});
  }

  private syncBitmapClock(positionMs: number): void {
    if (this.bitmapSubSessionId <= 0) return;
    this.clearBitmapFrame();
    const time = SubtitleRouting.time(positionMs, this.subtitle.delayMs);
    prismNative.seekBitmapSubtitleSession(this.bitmapSubSessionId, Math.max(0, time));
  }

  private pollBitmapSubtitle(posMs: number): void {
    if (this.bitmapSubSessionId <= 0) return;
    try {
      const time = SubtitleRouting.time(posMs, this.subtitle.delayMs);
      const frame = time < 0 ? null : prismNative.pollBitmapSubtitleFrame(this.bitmapSubSessionId, time);
      if (!frame || frame.width <= 0 || frame.height <= 0 || frame.rgba.byteLength === 0) {
        if (this.activeBitmapFrame !== null) this.clearBitmapFrame();
        return;
      }
      if (frame.startMs === this.lastBitmapFrameStartMs) return;
      const pixelGeneration = ++this.pixelGeneration;
      this.lastBitmapFrameStartMs = frame.startMs;
      this.activeBitmapFrame = frame;
      this.subtitle.activeBitmapCue = {
        startMs: frame.startMs,
        endMs: frame.endMs,
        x: frame.x,
        y: frame.y,
        width: frame.width,
        height: frame.height,
        canvasWidth: frame.canvasWidth,
        canvasHeight: frame.canvasHeight,
        rgba: frame.rgba
      };
      image.createPixelMap(frame.rgba, {
        editable: false,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        size: { width: frame.width, height: frame.height }
      }).then((pm: image.PixelMap) => {
        if (pixelGeneration !== this.pixelGeneration || !this.pageActive || this.bitmapSubSessionId <= 0) {
          pm.release().catch(() => {});
          return;
        }
        const old = this.activeBitmapPixelMap;
        this.activeBitmapPixelMap = pm;
        if (old) old.release().catch(() => {});
      }).catch(() => { if (pixelGeneration === this.pixelGeneration) this.clearBitmapFrame(); });
    } catch (_e) { this.clearBitmapFrame(); }
  }

  private closeBitmapSubtitle(): void {
    this.bitmapGeneration++;
    this.externalBitmap = false;
    if (this.bitmapSubSessionId > 0) {
      try {
        prismNative.closeBitmapSubtitleSession(this.bitmapSubSessionId);
      } catch (_e) { /* ignore */ }
      this.bitmapSubSessionId = 0;
    }
    this.clearBitmapFrame();
  }

  private teardownPlayers(): void {
    this.castGeneration++;
    this.cast.stop('', true, false);
    this.castOpen = false;
    this.castReady = false;
    this.castDevice = '';
    this.cancelActiveGestures();
    this.clearAc3Timer();
    this.releaseAudioCompanion();
    if (!this.externalBitmap || !this.pageActive) this.closeBitmapSubtitle();
    this.probeReady = false;
    this.embeddedRestored = false;
    this.containerTracks = [];
    this.clearScrubThumbnail();
    this.nativeVideoOnly = false;
    this.nativePlayIssuedAt = 0;
    this.nativeResolvedUrl = '';
    this.ijkProbeVersion++;
    this.sourceFps = 0;
    this.ijkFrameStats = '';
    this.ijkQueueStats = '';
    this.lastFrameStatsMs = 0;
    this.lastProxyStatsMs = 0;
    this.lastProxyBytes = 0;
    this.probingTracks = false;
    this.ijkPrepared = false;
    this.ijkRestored = false;
    this.waitingForIjkFrame = false;
    this.pauseAtFirstFrame = false;
    this.ijkAdvancing = false;
    this.ijkSwitchAtStartup = false;
    this.ijkText.reset();
    this.pendingAudio = -1;
    this.clearNativeStartWatchdog();
    // 先注销代理流以立即打断阻塞的本地 HTTP/SMB 读，再后台销毁播放器
    if (this.activeStreamId) {
      try {
        prismNative.unregisterProxyStream(this.activeStreamId);
      } catch (_e) {
        // Ignore
      }
      this.activeStreamId = '';
    }
    if (this.nativePlayerId > 0) {
      try {
        prismNative.destroyPlayer(this.nativePlayerId);
      } catch (_e) {
        // Ignore
      }
      this.nativePlayerId = 0;
    }
    if (this.unifiedPlayerId > 0) {
      try {
        prismNative.destroyUnifiedPlayer(this.unifiedPlayerId);
      } catch (_e) {
        // Ignore
      }
      this.unifiedPlayerId = 0;
    }
    if (this.ijkPlayer) {
      try {
        this.ijkPlayer.stop();
        this.ijkPlayer.release();
      } catch (_e) {
        // Ignore
      }
      this.ijkPlayer = null;
    }
    if (this.openedFd >= 0) {
      try {
        fs.closeSync(this.openedFd);
      } catch (_e) {
        // Ignore
      }
      this.openedFd = -1;
    }
  }

  /** 日志用源标识：去掉账号密码与 query，只留 host + 文件名 */
  private sourceTag(): string {
    const item = this.mediaItem;
    if (!item || !item.streamUrl) return 'none';
    const raw = item.streamUrl;
    let rest = raw;
    const scheme = raw.indexOf('://');
    if (scheme >= 0) {
      rest = raw.substring(scheme + 3);
    }
    const at = rest.lastIndexOf('@');
    if (at >= 0) {
      rest = rest.substring(at + 1);
    }
    const slash = rest.indexOf('/');
    const host = slash >= 0 ? rest.substring(0, slash) : rest;
    const path = slash >= 0 ? rest.substring(slash) : '';
    const q = path.indexOf('?');
    const clean = q >= 0 ? path.substring(0, q) : path;
    const seg = clean.substring(clean.lastIndexOf('/') + 1);
    return seg ? `${host}/${seg}` : host;
  }

  private sanitize(msg: string): string {
    return msg.replace(/\/\/[^@\/\s]*@/g, '//').slice(0, 200);
  }

  /** 仅剧集生效：片头自动跳过一次；片尾只提示不自动跳。 */
  private tickSkip(pos: number): void {
    if (!this.mediaItem || this.mediaItem.mediaType !== 'episode') return;
    if (this.introSkipped || this.skipIntroSec <= 0 || this.durationMs <= 0) return;
    if (this.isSeekingSlider) return;
    const end = this.skipIntroSec * 1000;
    if (pos > 800 && pos < end - 400) {
      this.introSkipped = true;
      hilog.info(0x0001, 'PrismPlay', 'skip intro: %{public}d -> %{public}d ms src=%{public}s',
        pos, end, this.sourceTag());
      this.seekTo(end);
    }
  }

  private showOutroSkip(): boolean {
    if (!this.mediaItem || this.mediaItem.mediaType !== 'episode') return false;
    if (this.skipOutroSec <= 0 || this.durationMs <= 0) return false;
    const start = this.durationMs - this.skipOutroSec * 1000;
    return this.positionMs >= start && this.positionMs < this.durationMs - 800;
  }

  private async applySkip(intro: number, outro: number): Promise<void> {
    this.skipIntroSec = intro;
    this.skipOutroSec = outro;
    this.introSkipped = false;
    await this.store.saveSkipDefaults(intro, outro);
  }

  private async startNativeEngine(): Promise<void> {
    if (!this.mediaItem || !this.nativeSurfaceReady) return;
    this.teardownPlayers();
    this.resetBufferHealth();
    this.errorBanner = '';
    this.isBuffering = true;
    this.appliedStartSeek = false;
    this.nativeEverPlayed = false;
    this.pendingAc3Index = -1;
    this.clearAc3Timer();
    this.playerBufferedMs = 0;
    this.playerBufferedAtPos = 0;
    this.playerBufferedAtWall = 0;
    this.streamTotalBytes = 0;

    let resolved: ResolvedPlaybackUrl;
    try {
      resolved = await this.resolvePlaybackUrl();
    } catch (e) {
      this.isBuffering = false;
      const msg = e instanceof Error ? e.message : String(e);
      hilog.error(0x0001, 'PrismPlay', 'resolve failed engine=native msg=%{public}s src=%{public}s',
        this.sanitize(msg), this.sourceTag());
      this.errorBanner = Formatters.toFriendlyError(msg, true);
      return;
    }

    this.nativeResolvedUrl = resolved.url;
    const pid = prismNative.createPlayer();
    this.nativePlayerId = pid;
    prismNative.setPlayerVolume(pid, computeEffectivePlayerVolume(this.volume, this.muted, this.volumeGainPct));
    prismNative.bindSurface(pid, 'prism_video_surface');
    prismNative.setPlayerEventCallback(pid, (ev) => {
      if (this.nativePlayerId !== pid || this.castReady) return;
      if (ev.type === 'state') {
        // 2: PREPARED, 3: PLAYING, 4: PAUSED, 6: COMPLETED
        if (ev.state === 2) {
          // 系统硬解不支持 DTS/TrueHD/AC3，且不会报 error，只会停在 prepared；
          // 在起播前按真实音轨信息回落，避免用户看到无提示的黑屏/缓冲。
          const fallbackReason = this.nativeFallbackReason(pid);
          if (fallbackReason) {
            this.clearNativeStartWatchdog();
            if (fallbackReason.startsWith('音轨系统不可解')) {
              this.showBriefToast(`${fallbackReason}，启用统一硬解视频+软解音频管线`);
              this.switchEngine('unified_hw', fallbackReason);
            } else {
              this.showBriefToast(`${fallbackReason}，切换软解`);
              this.switchEngine('ffmpeg_sw', fallbackReason);
            }
            return;
          }
          // PREPARED 只是解封装完成，首帧/首段数据还没到；此处收起提示会出现
          // 「黑屏无提示」，等 PLAYING 再收。
          if (this.startPosMs > 2000 && !this.appliedStartSeek) {
            this.appliedStartSeek = true;
            prismNative.seekPlayer(pid, this.startPosMs, 2);
          }
          this.nativePlayIssuedAt = Date.now();
          prismNative.playPlayer(pid);
          if (this.playbackRate !== 1.0) {
            prismNative.setPlayerRate(pid, this.playbackRate);
          }
          this.refreshNativeTracks();
          this.applyResumeTrackSelection();
        } else if (ev.state === 3) {
          this.clearNativeStartWatchdog();
          this.nativePlayIssuedAt = 0;
          this.nativeEverPlayed = true;
          this.isPlaying = true;
          this.restoreEngineSubtitle();
          if (this.pendingAc3Index >= 0) {
            this.scheduleAc3Select(pid);
          }
          this.isBuffering = false;
          if (this.audioCompanionReady && this.audioCompanion) {
            try { this.audioCompanion.start(); } catch (_e) { /* ignore */ }
          }
          this.setWindowKeepScreenOn(true);
          if (this.backgroundAudioEnabled) {
            this.ensureBackgroundTask();
          }
          this.syncAVSession();
          this.syncLivePlayback();
          this.syncPcSurface();
        } else if (ev.state === 4 || ev.state === 5) {
          this.isPlaying = false;
          if (this.audioCompanionReady && this.audioCompanion) {
            try { this.audioCompanion.pause(); } catch (_e) { /* ignore */ }
          }
          this.setWindowKeepScreenOn(false);
          this.syncAVSession();
          this.syncLivePlayback();
          this.persistProgressNow();
          this.syncPcSurface();
        } else if (ev.state === 6) {
          this.isPlaying = false;
          this.isBuffering = false;
          this.releaseAudioCompanion();
          this.stopBackgroundTask();
          this.persistProgressNow(true);
          this.onPlaybackCompleted();
        }
      } else if (ev.type === 'position' && !this.isSeekingSlider) {
        this.positionMs = ev.positionMs || 0;
      } else if (ev.type === 'duration') {
        this.durationMs = ev.durationMs || this.durationMs;
      } else if (ev.type === 'resolution') {
        this.videoWidth = ev.width || this.videoWidth;
        this.videoHeight = ev.height || this.videoHeight;
      } else if (ev.type === 'buffering') {
        // 1=START / 2=END 才是缓冲起止；3=百分比、4=可播缓存时长是过程中的
        // 进度回调，用它们覆盖状态会让「正在缓冲」只闪一下。
        if (ev.bufferingType === 1) {
          if (Date.now() >= this.cachedSeekUntilMs) this.isBuffering = true;
          if (this.audioCompanionReady && this.audioCompanion) {
            try { this.audioCompanion.pause(); } catch (_e) { /* ignore */ }
          }
        } else if (ev.bufferingType === 2) {
          this.cachedSeekUntilMs = 0;
          this.isBuffering = false;
          if (this.audioCompanionReady && this.audioCompanion && this.isPlaying) {
            try { this.audioCompanion.start(); } catch (_e) { /* ignore */ }
          }
        } else if (ev.bufferingType === 4) {
          // AVPlayer 自报「缓存数据还能播多久」毫秒，这是真正的可播缓冲
          this.playerBufferedMs = Math.max(0, ev.bufferingValue || 0);
          this.playerBufferedAtPos = this.positionMs;
          this.playerBufferedAtWall = Date.now();
        }
      } else if (ev.type === 'tracksReady') {
        this.refreshNativeTracks();
        const fallbackReason = this.nativeFallbackReason(pid);
        if (fallbackReason) {
          this.clearNativeStartWatchdog();
          this.showBriefToast(`${fallbackReason}，切换软解`);
          this.switchEngine('ffmpeg_sw', fallbackReason);
        }
      } else if (ev.type === 'error') {
        this.clearNativeStartWatchdog();
        this.nativePlayIssuedAt = 0;
        this.isBuffering = false;
        this.isPlaying = false;
        const errCode = ev.errorCode || 0;
        const errMsg = ev.errorMsg || '';
        const isFormatError = errCode === 9 || errMsg.includes('VID_DEC_ERR') || errMsg.includes('Unsupported Format');
        const isAv1Unsupported = isFormatError &&
          (errMsg.toLowerCase().includes('av1') || this.activeCodecMime === 'video/av01');
        hilog.error(0x0001, 'PrismPlay', 'native error code=%{public}d msg=%{public}s src=%{public}s pos=%{public}d',
          errCode, this.sanitize(errMsg), this.sourceTag(), this.positionMs);
        if (!isFormatError && this.mediaItem && this.mediaItem.sourceType === 'plex' && !this.plexBypassDownloadParam &&
            !this.nativeEverPlayed) {
          this.plexBypassDownloadParam = true;
          this.showBriefToast('尝试普通流模式起播...');
          this.startNativeEngine();
          return;
        }
        if (isAv1Unsupported) {
          this.showBriefToast('设备无 AV1 硬解，已启用 dav1d 引擎');
          this.switchEngine('unified_hw', 'dav1d AV1 软解');
          return;
        }
        this.showBriefToast(isFormatError ? '当前设备不支持硬解该视频编码，切换兼容模式' : '正在切换至兼容解码模式...');
        this.switchEngine('ffmpeg_sw', isFormatError ? `硬解不支持编码 (${errCode})` : `硬解报错 ${errCode}`);
      }
    });

    if (resolved.isLocalFd) {
      try {
        const f = fs.openSync(resolved.url, fs.OpenMode.READ_ONLY);
        const st = fs.statSync(f.fd);
        this.openedFd = f.fd;
        prismNative.setFdSource(pid, f.fd, 0, st.size);
      } catch (e) {
        hilog.error(0x0001, 'PrismPlay', 'open local fd failed msg=%{public}s src=%{public}s',
          this.sanitize(e instanceof Error ? e.message : String(e)), this.sourceTag());
        this.errorBanner = '无法打开本地视频文件';
        return;
      }
    } else {
      prismNative.setUrlSource(pid, resolved.url);
    }

    this.probeChaptersForCurrentMedia(resolved);
    prismNative.preparePlayer(pid);
    this.startAVSession();
    // 不再用固定 25s 猜“硬解失败”：4K/65Mbps 起播可能更久，25s 会把正常硬解
    // 降级到 FFmpeg 4K 软解。音频兼容性在 prepared 按真实 mime 判断，视频错误走 error 回调。
  }

  private clearNativeStartWatchdog(): void {
    if (this.nativeStartTimer >= 0) {
      clearTimeout(this.nativeStartTimer);
      this.nativeStartTimer = -1;
    }
  }

  private armNativeStartWatchdog(pid: number): void {
    this.clearNativeStartWatchdog();
    // Plex 首块/尾块各可能 3.7s，叠加 seek 后 4K 起播会超过 12s；25s 才算硬解挂起。
    this.nativeStartTimer = setTimeout(() => {
      this.nativeStartTimer = -1;
      if (this.nativePlayerId !== pid || this.isPlaying) return;
      // 已经出过画面就不允许再降级 4K 软解；宁可继续缓冲，也不切 FFmpeg
      if (this.nativeEverPlayed) {
        hilog.warn(0x0001, 'PrismPlay', 'native start timeout ignored: already played');
        return;
      }
      hilog.warn(0x0001, 'PrismPlay', 'native start timeout, fallback to ffmpeg');
      this.showBriefToast('硬解启动超时，切换软解');
      this.startPosMs = this.positionMs > 2000 ? this.positionMs : this.startPosMs;
      this.switchEngine('ffmpeg_sw', '硬解 25s 未起播');
    }, 25000);
  }

  private clearAc3Timer(): void {
    if (this.ac3Timer >= 0) {
      clearInterval(this.ac3Timer);
      this.ac3Timer = -1;
    }
  }

  /**
   * AC3 不能在 prepared 选，也不能在缓冲低的时候切：热切会 flush AVPlayer。
   * 等可播缓冲达到目标的 90% 再切，最多等 6s。
   */
  private scheduleAc3Select(pid: number): void {
    if (this.pendingAc3Index < 0) return;
    this.clearAc3Timer();
    const idx = this.pendingAc3Index;
    this.ac3WaitStart = Date.now();
    const targetMs = Math.max(2000, this.bufferTargetSec() * 1000 * 0.9);
    this.ac3Timer = setInterval(() => {
      if (this.engineMode !== 'native_hw' || this.nativePlayerId !== pid ||
          this.pendingAc3Index !== idx) {
        this.clearAc3Timer();
        return;
      }
      const ready = this.playerBufferedMs >= targetMs;
      const timeout = Date.now() - this.ac3WaitStart > 6000;
      if (!ready && !timeout) return;
      this.clearAc3Timer();
      this.pendingAc3Index = -1;
      const rc = prismNative.selectPlayerTrack(pid, idx);
      hilog.info(0x0001, 'PrismPlay',
        'AC3 select idx=%{public}d rc=%{public}d buffered=%{public}d target=%{public}d',
        idx, rc, this.playerBufferedMs, Math.round(targetMs));
      if (rc === 0) {
        this.selectedAudioTrack = idx;
        this.routeReason = `硬解 + ${this.tracks.find(t => t.kind === 'audio' && t.index === idx)?.language || 'AC3'}`;
        this.showBriefToast('已切到 AC3');
      }
    }, 400);
  }

  /**
   * 系统硬解不支持的音频编码（DTS/TrueHD）会让 AVPlayer 停在 prepared 且不报 error。
   * 优先在同语言里找系统能解的 AC3/EAC3/AAC 音轨并选中，保住 4K 硬解；没有才回落 FFmpeg。
   * 返回 true 表示「必须回落软解」。
   */
  private nativeFallbackReason(pid: number): string {
    try {
      const tracks = prismNative.getPlayerTracks(pid);
      // 检查视频编码：老片（AVI/XviD/DivX/MPEG-2/WMV 等）或无硬解器的编码直接交软解；
      // 杜比视界（video/dolby-vision）可能含 HEVC 基础层，交由 AVPlayer 先尝试硬解，报错再回落。
      const videoTracks = tracks.filter(t => t.trackType === 1);
      for (const v of videoTracks) {
        const vm = (v.mimeType || '').toLowerCase();
        if (!vm || vm.includes('dolby-vision')) continue;
        if (vm.includes('mpeg2') || vm.includes('mp4v') || vm.includes('xvid') || vm.includes('divx') ||
            vm.includes('wmv') || vm.includes('vc1') || vm.includes('rv') || vm.includes('vp6') ||
            vm.includes('sorenson') || (vm.startsWith('video/') && !CodecCapability.supportsHardware(vm))) {
          hilog.info(0x0001, 'PrismPlay', 'native video mime unsupported %{public}s -> ffmpeg', vm);
          return `视频编码不支持 (${vm})`;
        }
      }

      const audio = tracks.filter(t => t.trackType === 0);
      if (audio.length === 0) return '';
      const isBad = (mime: string): boolean => {
        const m = (mime || '').toLowerCase();
        return m.includes('dts') || m.includes('truehd') || m.includes('true-hd') ||
          m.includes('eac3') || m.includes('dolby') || m.includes('mp2') ||
          m.includes('pcm') || m.includes('raw') || m.includes('vorbis') ||
          m.includes('wma') || m.includes('cook') || m.includes('adpcm');
      };
      const isAc3 = (mime: string): boolean => {
        const m = (mime || '').toLowerCase();
        return m.includes('ac3') && !m.includes('eac3');
      };
      const first = audio[0];
      if (!isBad(first.mimeType || '')) return '';

      // 优先同语言或任意可硬解音轨（AAC/MP3/FLAC 等，不含 bad 与 AC3），其次原生 AC3
      const playableSameLang = audio.find(t => !isBad(t.mimeType || '') && !isAc3(t.mimeType || '') && t.language === first.language);
      const playableAny = audio.find(t => !isBad(t.mimeType || '') && !isAc3(t.mimeType || ''));
      const directPick = playableSameLang || playableAny;
      if (directPick) {
        this.resumeAudioTrackIndex = directPick.index;
        hilog.info(0x0001, 'PrismPlay', 'select compatible audio idx=%{public}d mime=%{public}s',
          directPick.index, directPick.mimeType || '');
        return '';
      }

      // 只用原生 AC3：同语言优先，其次任意 AC3。
      const sameLangAc3 = audio.filter(t => isAc3(t.mimeType || '') && t.language === first.language);
      const anyAc3 = audio.filter(t => isAc3(t.mimeType || ''));
      const pick = sameLangAc3.length > 0 ? sameLangAc3[0] : (anyAc3.length > 0 ? anyAc3[0] : undefined);
      if (pick) {
        // 关键：prepared 阶段选 AC3 会把 AVPlayer 挂住。先无音轨起播，
        // PLAYING 后再选 AC3，验证能否热切换。
        for (const t of audio) {
          try { prismNative.deselectPlayerTrack(pid, t.index); } catch (_e) { /* ignore */ }
        }
        this.pendingAc3Index = pick.index;
        this.resumeAudioTrackIndex = -1;
        this.selectedAudioTrack = -1;
        hilog.info(0x0001, 'PrismPlay',
          'defer AC3 select idx=%{public}d lang=%{public}s until playing',
          pick.index, pick.language || 'und');
        this.routeReason = `硬解 + 延迟 AC3 ${pick.language || ''}`;
        return '';
      }
      hilog.info(0x0001, 'PrismPlay', 'native no compatible audio track %{public}s -> ffmpeg', first.mimeType || '');
      return `音轨系统不可解 (${first.mimeType || 'audio'})`;
    } catch (_e) {
      return '';
    }
  }

  /**
   * 音频-only IJK：不建 surface，不初始化视频管线，只解 DTS/AC3/TrueHD。
   * 与 AVPlayer 视频位置做粗同步，漂移超过 700ms 才 seek，避免频繁抖动。
   */
  private startAudioCompanion(url: string, startMs: number): void {
    if (!url || this.audioCompanion || this.audioCompanionStarting) return;
    this.audioCompanionStarting = true;
    try {
      const id = `prism_audio_${Date.now()}`;
      const audio = new IjkMediaPlayer(id);
      this.audioCompanion = audio;
      audio.setAudioId(`${id}_napi`);
      audio.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'opensles', '0');
      audio.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'start-on-prepared', '0');
      audio.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, 'reconnect', '1');
      audio.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, 'timeout', '10000000');
      audio.setOnPreparedListener({
        onPrepared: () => {
          this.audioCompanionReady = true;
          const target = Math.max(0, Math.round(startMs));
          try { audio.seekTo(`${target}`); } catch (_e) { /* ignore */ }
          const effective = this.muted ? 0 : this.volume;
          try { audio.setVolume(`${effective}`, `${effective}`); } catch (_e) { /* ignore */ }
          try { audio.start(); } catch (_e) { /* ignore */ }
          if (this.playbackRate !== 1.0) {
            try { audio.setSpeed(`${this.playbackRate}f`); } catch (_e) { /* ignore */ }
          }
          this.lastAudioSyncAt = Date.now();
          hilog.info(0x0001, 'PrismAudio', 'companion audio prepared pos=%{public}d', target);
        }
      });
      audio.setOnErrorListener({
        onError: (what: number, extra: number) => {
          hilog.error(0x0001, 'PrismAudio', 'companion audio error what=%{public}d extra=%{public}d',
            what, extra);
          this.audioCompanionReady = false;
          this.showBriefToast('外部音轨失败，切换软解');
          this.switchEngine('ffmpeg_sw', '外部音轨失败');
        }
      });
      audio.setMessageListener();
      audio.native_setup();
      audio.setDataSource(url);
      audio.prepareAsync();
      this.audioCompanionStarting = false;
    } catch (e) {
      hilog.error(0x0001, 'PrismAudio', 'companion audio setup failed %{public}s',
        this.sanitize(e instanceof Error ? e.message : String(e)));
      this.audioCompanion = null;
      this.audioCompanionReady = false;
      this.audioCompanionStarting = false;
    }
  }

  private releaseAudioCompanion(): void {
    this.audioCompanionReady = false;
    this.audioCompanionStarting = false;
    const audio = this.audioCompanion;
    this.audioCompanion = null;
    if (!audio) return;
    try {
      audio.stop();
      audio.release();
    } catch (_e) {
      // ignore
    }
  }

  private async startIjkEngine(): Promise<void> {
    if (!this.mediaItem || !this.ijkContext) return;
    this.teardownPlayers();
    const version = this.ijkProbeVersion;
    this.selectedAudioTrack = -1;
    this.waitingForIjkFrame = true;
    this.isPlaying = false;
    this.protectResumeUntilMs = 0;
    this.positionMs = this.startPosMs > 2000 ? this.startPosMs : 0;
    this.tracks = [];
    this.subtitle.setEmbeddedTracks([], false);
    this.chapters = [];
    this.resetBufferHealth();
    this.errorBanner = '';
    this.isBuffering = true;
    this.appliedStartSeek = false;

    let resolved: ResolvedPlaybackUrl;
    try {
      resolved = await this.resolvePlaybackUrl();
    } catch (e) {
      if (!this.pageActive || version !== this.ijkProbeVersion) return;
      this.waitingForIjkFrame = false;
      this.isBuffering = false;
      const msg = e instanceof Error ? e.message : String(e);
      hilog.error(0x0001, 'PrismPlay', 'resolve failed engine=ijk msg=%{public}s src=%{public}s',
        this.sanitize(msg), this.sourceTag());
      this.errorBanner = Formatters.toFriendlyError(msg, true);
      return;
    }

    if (!this.pageActive || !this.ijkContext || this.engineMode !== 'ffmpeg_sw' || version !== this.ijkProbeVersion) return;
    this.nativeResolvedUrl = resolved.url;
    if (resolved.isLocalFd) {
      try { this.openedFd = fs.openSync(resolved.url, fs.OpenMode.READ_ONLY).fd; }
      catch (_e) { /* IJK may still be able to read this path directly. */ }
    }
    const ijk = new IjkMediaPlayer('ijk_video_surface');
    ijk.setContext(this.ijkContext, 'ijk_video_surface');
    ijk.native_setup();
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'opensles', '0');
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'subtitle', '1');
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'start-on-prepared', '0');
    // 长 GOP 影片需要从关键帧继续解码到用户实际选中的位置。
    if (this.startPosMs > 2000 || resolved.isLocalFd || this.activeStreamId) {
      ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'enable-accurate-seek', '1');
    } else {
      ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'fastseek', '1');
    }
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'overlay-format', '842225234');
    // ijk requires soundtouch for variable-speed playback; setSpeed expects a "2f" string.
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'soundtouch', '1');
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, 'reconnect', '1');
    if (this.mediaItem && this.mediaItem.sourceType === 'bilibili') {
      ijk.setOption(
        IjkMediaPlayer.OPT_CATEGORY_FORMAT,
        'headers',
        'Referer: https://www.bilibili.com/\r\nUser-Agent: Mozilla/5.0 (Linux; Android 12; HarmonyOS NEXT) Mobile Safari/537.36'
      );
    }
    ijk.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, 'timeout', '10000000');

    // 本机源给的是绝对路径；FFmpeg 只认 file:// URI，直接传路径会报 -10000
    ijk.setDataSource(resolved.url.startsWith('/') ? `file://${resolved.url}` : resolved.url);

    const onPrepared: OnPreparedListener = {
      onPrepared: () => {
        if (this.ijkPlayer !== ijk || !this.pageActive) return;
        this.ijkPrepared = true;
        this.isBuffering = false;
        this.durationMs = ijk.getDuration() || this.durationMs;
        this.ijkSeek.begin(this.positionMs, Date.now());
        this.bindIjkTracks();
        this.applyVolume(this.volume);
        if (this.pausedByPageHide || this.exitingPage) return;
        ijk.start();
        this.isPlaying = true;
        if (this.playbackRate !== 1.0) {
          ijk.setSpeed(`${this.playbackRate}f`);
        }
        this.setWindowKeepScreenOn(true);
        if (this.backgroundAudioEnabled) {
          this.ensureBackgroundTask();
        }
        this.syncAVSession();
        this.syncLivePlayback();
        this.syncPcSurface();
      }
    };
    const onVideoSize: OnVideoSizeChangedListener = {
      onVideoSizeChanged: (w: number, h: number) => {
        if (this.ijkPlayer !== ijk) return;
        if (w > 0 && h > 0) {
          this.videoWidth = w;
          this.videoHeight = h;
        }
      }
    };
    const onComplete: OnCompletionListener = {
      onCompletion: () => {
        if (this.ijkPlayer !== ijk) return;
        this.waitingForIjkFrame = false;
        this.isPlaying = false;
        this.isBuffering = false;
        this.stopBackgroundTask();
        this.persistProgressNow(true);
        this.onPlaybackCompleted();
      }
    };
    const onError: OnErrorListener = {
      onError: (what: number, extra: number) => {
        if (this.ijkPlayer !== ijk) return;
        this.waitingForIjkFrame = false;
        this.isBuffering = false;
        this.isPlaying = false;
        const isRemote = !!(this.mediaItem && this.mediaItem.streamUrl.startsWith('http'));
        hilog.error(0x0001, 'PrismPlay', 'ijk onError what=%{public}d extra=%{public}d src=%{public}s pos=%{public}d',
          what, extra, this.sourceTag(), this.positionMs);
        if (this.mediaItem && this.mediaItem.sourceType === 'plex' && !this.plexBypassDownloadParam) {
          this.plexBypassDownloadParam = true;
          this.showBriefToast('尝试普通流模式重试...');
          this.startIjkEngine();
          return;
        }
        this.errorBanner = Formatters.toFriendlyError(`what=${what}, extra=${extra}`, isRemote);
      }
    };

    const onInfo: OnInfoListener = {
      onInfo: (what: number, extra: number) => {
        if (this.ijkPlayer !== ijk) return;
        if (what === 3 || what === 10008) {
          this.ijkSeek.frame();
          this.ijkSwitchAtStartup = false;
        }
        if (what === 10100) {
          this.ijkSeek.seekComplete();
          this.ijkSwitchAtStartup = false;
        }
        // IJK：701=缓冲开始，702=缓冲结束。没有这对回调时，软解引擎只在
        // prepare 阶段有过提示，之后网速再慢也一直黑着不提示。
        if (what === 701) {
          this.isBuffering = true;
        } else if (what === 702) {
          this.isBuffering = false;
        }
      }
    };

    const onText: OnTimedTextListener = {
      onTimedText: (text: string) => {
        if (this.ijkPlayer !== ijk || !this.pageActive || !this.ijkPrepared) return;
        if (this.subtitle.selectedEmbeddedTrack >= 0 && this.ijkRestored &&
          this.ijkStreamIndex(false) !== this.subtitle.selectedEmbeddedTrack) return;
        this.ijkText.push(text || '', Math.max(0, ijk.getCurrentPosition()));
      }
    };
    ijk.setOnTimedTextListener(onText);
    ijk.setOnPreparedListener(onPrepared);
    ijk.setOnVideoSizeChangedListener(onVideoSize);
    ijk.setOnCompletionListener(onComplete);
    ijk.setOnErrorListener(onError);
    ijk.setOnInfoListener(onInfo);
    ijk.setMessageListener();
    this.ijkPlayer = ijk;
    ijk.prepareAsync();
    this.probeIjkTracks(ijk);
    this.startAVSession();
  }

  private async startUnifiedEngine(): Promise<void> {
    if (!this.mediaItem || !this.nativeSurfaceReady) return;
    this.teardownPlayers();
    this.isBuffering = true;
    this.errorBanner = '';
    this.appliedStartSeek = false;
    this.resetBufferHealth();

    const resolved = await this.resolvePlaybackUrl();
    if (!resolved) return;
    this.nativeResolvedUrl = resolved.url;
    if (resolved.isLocalFd && this.openedFd < 0) {
      try { this.openedFd = fs.openSync(resolved.url, fs.OpenMode.READ_ONLY).fd; } catch (_e) {}
    }
    this.probeChaptersForCurrentMedia(resolved);

    const uid = prismNative.createUnifiedPlayer();
    this.unifiedPlayerId = uid;
    prismNative.bindUnifiedSurface(uid, 'prism_video_surface');
    prismNative.setUnifiedVolume(uid, this.muted ? 0 : this.volume);
    prismNative.setUnifiedVolumeGain(uid, this.volumeGainPct);
    prismNative.setUnifiedAudioDelay(uid, this.audioDelayMs);
    prismNative.setUnifiedRate(uid, this.playbackRate);
    prismNative.setUnifiedEventCallback(uid, (ev: UnifiedPlayerEvent) => {
      if (this.unifiedPlayerId !== uid || this.castReady) return;
      if (ev.type === 'state') {
        if (ev.state === 2) {
          if (this.startPosMs > 2000 && !this.appliedStartSeek) {
            this.appliedStartSeek = true;
            prismNative.seekUnifiedPlayer(uid, Math.round(this.startPosMs));
          }
          prismNative.playUnifiedPlayer(uid);
          this.refreshUnifiedTracks();
        } else if (ev.state === 3) {
          this.isPlaying = true;
          this.isBuffering = false;
          this.restoreEngineSubtitle();
          this.setWindowKeepScreenOn(true);
          if (this.backgroundAudioEnabled) this.ensureBackgroundTask();
          this.syncAVSession();
        } else if (ev.state === 4) {
          this.isPlaying = false;
          this.setWindowKeepScreenOn(false);
          this.syncAVSession();
          this.persistProgressNow();
        } else if (ev.state === 6) {
          this.isPlaying = false;
          this.isBuffering = false;
          this.persistProgressNow(true);
          this.onPlaybackCompleted();
        }
      } else if (ev.type === 'position' && !this.isSeekingSlider) {
        this.positionMs = ev.positionMs || 0;
      } else if (ev.type === 'duration' && ev.durationMs && ev.durationMs > 0) {
        this.durationMs = ev.durationMs;
      } else if (ev.type === 'resolution' && ev.width && ev.height) {
        this.videoWidth = ev.width;
        this.videoHeight = ev.height;
      } else if (ev.type === 'decoderMode' && ev.decoderMode) {
        this.routeReason = ev.decoderMode === 'hw'
          ? '统一管线：OH_AVCodec 硬解视频 + FFmpeg 软解音频'
          : '统一管线：FFmpeg 软解视频 + 软解音频';
      } else if (ev.type === 'error') {
        this.showBriefToast('统一管线异常，切换 FFmpeg 软解');
        this.switchEngine('ffmpeg_sw', ev.errorMsg || '统一管线报错');
      }
    });

    const srcOk = resolved.isLocalFd && this.openedFd >= 0
      ? prismNative.setUnifiedFdSource(uid, this.openedFd, 0, this.mediaItem.fileSize)
      : prismNative.setUnifiedUrlSource(uid, resolved.url, '{}');
    if (!srcOk || !prismNative.prepareUnifiedPlayer(uid)) {
      this.switchEngine('ffmpeg_sw', '统一管线初始化失败');
      return;
    }
    this.startAVSession();
  }

  private refreshUnifiedTracks(): void {
    if (this.unifiedPlayerId <= 0) return;
    try {
      const nativeTracks = prismNative.getUnifiedTracks(this.unifiedPlayerId);
      const list: PlayerTrackItem[] = [];
      for (let i = 0; i < nativeTracks.length; i++) {
        const t = nativeTracks[i];
        if (t.trackType !== 0 && t.trackType !== 1 && t.trackType !== 2) continue;
        const kind = t.trackType === 0 ? 'audio' : (t.trackType === 1 ? 'video' : 'subtitle');
        const lang = t.language || 'und';
        const title = t.title || (kind === 'audio' ? `音轨 ${i + 1}` : `轨道 ${i + 1}`);
        list.push({
          index: t.index,
          kind,
          label: `${title} (${lang})`,
          language: lang,
          codec: t.mimeType || '',
          details: kind === 'audio' && t.channels > 0 ? `${t.channels}ch · ${t.sampleRate}Hz` : ''
        });
      }
      this.tracks = SubtitleRouting.merge(list, this.containerTracks, true);
      this.subtitle.setEmbeddedTracks(this.tracks.filter(t => t.kind === 'subtitle'), true);
    } catch (_e) { /* ignore */ }
  }

  private switchEngine(target: DecoderEngineMode, reason: string = ''): void {
    if (target === 'ffmpeg_sw' && this.subtitle.selectedEmbeddedTrack >= 0) {
      this.savedIjkSubtitle = SubtitleRouting.stream(this.subtitle.selectedEmbeddedTrack);
    }
    if (this.engineMode === target && (
      (target === 'native_hw' && this.nativePlayerId > 0) ||
      (target === 'unified_hw' && this.unifiedPlayerId > 0) ||
      (target === 'ffmpeg_sw' && this.ijkPlayer !== null)
    )) {
      return;
    }
    // 回落时还没产生播放位置（尤其 seek 前），保留原始续播点
    this.startPosMs = this.positionMs > 2000 ? this.positionMs : this.startPosMs;
    this.engineMode = target;
    this.trackFeedback = '';
    this.tracks = [];
    this.selectedAudioTrack = -1;
    if (reason) this.routeReason = reason;
    hilog.info(0x0001, 'PrismRoute', 'engine=%{public}s reason=%{public}s src=%{public}s pos=%{public}d',
      target, reason, this.sourceTag(), Math.round(this.positionMs));
    this.showBriefToast(
      target === 'native_hw' ? '已切换至系统硬件解码'
        : (target === 'unified_hw' ? '已切换至统一硬解视频+软解音频管线' : '已切换至 FFmpeg 软解引擎')
    );
    if (target === 'native_hw') {
      this.startNativeEngine();
    } else if (target === 'unified_hw') {
      this.startUnifiedEngine();
    } else {
      this.startIjkEngine();
    }
  }

  /** 起播/换引擎/跳转都重新计缓冲健康，否则填缓冲的头几秒会被误判成供片故障。 */
  private resetBufferHealth(): void {
    this.lastProxyStatsMs = 0;
    this.bufferEpochAt = Date.now();
    this.supplyWarned = false;
    this.supplyLowSince = 0;
  }

  private refreshNativeTracks(): void {
    if (this.nativePlayerId <= 0) return;
    try {
      const nativeTracks = prismNative.getPlayerTracks(this.nativePlayerId);
      const list: PlayerTrackItem[] = [];
      for (let i = 0; i < nativeTracks.length; i++) {
        const t = nativeTracks[i];
        if (t.trackType !== 0 && t.trackType !== 1 && t.trackType !== 2) continue;
        const kind = t.trackType === 0 ? 'audio' : (t.trackType === 1 ? 'video' : 'subtitle');
        const lang = t.language || 'und';
        const title = t.title || (kind === 'audio' ? `音轨 ${i + 1}` : `轨道 ${i + 1}`);
        list.push({
          index: t.index,
          kind,
          label: `${title} (${lang})`,
          language: lang,
          codec: t.mimeType || '',
          details: kind === 'audio' && t.channels > 0 ? `${t.channels}ch · ${t.sampleRate}Hz` : ''
        });
      }
      this.tracks = SubtitleRouting.merge(list, this.containerTracks, false);
      this.subtitle.setEmbeddedTracks(this.tracks.filter(t => t.kind === 'subtitle'), true);
    } catch (_e) {
      // Ignore on devices where track metadata is restricted
    }
  }

  // One-shot: re-apply the audio / embedded-subtitle track saved in watch history
  private applyResumeTrackSelection(): void {
    if (this.appliedResumeTracks || this.nativePlayerId <= 0) return;
    this.appliedResumeTracks = true;
    if (this.nativeVideoOnly) {
      // 双管线：原生只留视频，绝不能再把音轨选回来
      for (const t of this.tracks.filter(t => t.kind === 'audio')) {
        try { prismNative.deselectPlayerTrack(this.nativePlayerId, t.index); } catch (_e) { /* ignore */ }
      }
      prismNative.setPlayerVolume(this.nativePlayerId, 0);
    } else if (this.resumeAudioTrackIndex >= 0) {
      const found = this.tracks.filter(t => t.kind === 'audio' && t.index === this.resumeAudioTrackIndex);
      if (found.length > 0 && prismNative.selectPlayerTrack(this.nativePlayerId, this.resumeAudioTrackIndex) === 0) {
        this.selectedAudioTrack = this.resumeAudioTrackIndex;
      }
    }
    this.restoreEngineSubtitle();
  }

  private async probeIjkTracks(ijk: IjkMediaPlayer): Promise<void> {
    if (this.probingTracks || this.ijkPlayer !== ijk) return;
    const version = this.ijkProbeVersion;
    this.probingTracks = true;
    try {
      // Only probe a duplicated local descriptor or our own range proxy. Do not open
      // a second live playlist or circumvent authentication/redirect handling.
      let result: MediaProbeResult | null = null;
      if (this.openedFd >= 0) {
        result = await prismNative.probeMediaFromFd(this.openedFd, 0, fs.statSync(this.openedFd).size);
      } else if (this.activeStreamId && this.nativeResolvedUrl.startsWith('http://127.0.0.1:')) {
        result = await prismNative.probeMediaFromUrl(this.nativeResolvedUrl);
      }
      if (version !== this.ijkProbeVersion || !this.pageActive || this.ijkPlayer !== ijk) return;
      if (result) {
        this.chapters = result.chapters;
        this.tracks = SoftTrackCatalog.fromProbe(result.tracks);
        const video = result.tracks.find(t => t.trackType === 1 && t.width > 0 && t.height > 0);
        this.sourceFps = video?.frameRate || 0;
        if (video?.mimeType) this.activeCodecMime = video.mimeType;
      }
    } catch (_e) {
      // Playback can continue even if a separate probe times out.
    } finally {
      if (version === this.ijkProbeVersion && this.pageActive && this.ijkPlayer === ijk) {
        this.probingTracks = false;
        this.bindIjkTracks();
      }
    }
  }

  private ijkStreamIndex(audio: boolean): number {
    if (!this.ijkContext || !this.ijkPlayer || !this.ijkPrepared) return -1;
    try {
      const reader = this.ijkContext as IjkSelectionReader;
      const key = audio ? PropertiesType.FFP_PROP_INT64_SELECTED_AUDIO_STREAM
        : PropertiesType.FFP_PROP_INT64_SELECTED_TIMEDTEXT_STREAM;
      const index = reader._getPropertyLong('ijk_video_surface', key, '-1');
      return this.tracks.some(t => t.index === index && t.kind === (audio ? 'audio' : 'subtitle')) ? index : -1;
    } catch (_e) {
      return -1;
    }
  }

  private bindIjkTracks(): void {
    const ijk = this.ijkPlayer;
    if (!ijk || !this.ijkPrepared || this.probingTracks || this.engineMode !== 'ffmpeg_sw') return;
    if (!this.tracks.length) {
      try {
        this.tracks = SoftTrackCatalog.fromMetadata((ijk.getMediaInfo() as IjkMediaInfo).meta || '');
      } catch (_e) { /* No list returned by this decoder. */ }
    }
    this.subtitle.setEmbeddedTracks(this.tracks.filter(t => t.kind === 'subtitle'), true);
    this.selectedAudioTrack = this.ijkStreamIndex(true);
    hilog.info(0x0001, 'PrismTrack', 'streams=%{public}d audio=%{public}d text=%{public}d',
      this.tracks.length, this.selectedAudioTrack, this.ijkStreamIndex(false));
    if (this.ijkRestored || this.tracks.length === 0) return;
    this.ijkRestored = true;
    if (this.savedIjkAudio >= 0 && this.savedIjkAudio !== this.selectedAudioTrack &&
        this.tracks.some(t => t.kind === 'audio' && t.index === this.savedIjkAudio)) {
      this.selectIjkAudioStream(this.savedIjkAudio);
    }
    if (this.savedIjkSubtitle >= 0 && this.tracks.some(t => t.kind === 'subtitle' && t.index === this.savedIjkSubtitle)
      && this.applyEmbeddedTrackSelection(this.savedIjkSubtitle)) {
      this.subtitle.markEmbeddedTrackApplied(this.savedIjkSubtitle);
    } else {
      this.subtitle.markEmbeddedTrackUnavailable();
      this.savedIjkSubtitle = -1;
    }
  }

  private selectIjkAudioStream(index: number): void {
    const ijk = this.ijkPlayer;
    if (!ijk || !this.ijkPrepared || this.pendingAudio >= 0 || index === this.selectedAudioTrack) return;
    try {
      ijk.selectTrack(String(index));
      this.ijkSwitchAtStartup = this.waitingForIjkFrame;
      this.pendingAudio = index;
      this.audioDeadline = Date.now() + 3000;
      this.trackFeedback = '正在切换音轨…';
    } catch (_e) {
      this.trackFeedback = '音轨切换失败，请重试';
    }
  }

  private checkIjkSelection(): void {
    if (this.pendingAudio < 0) return;
    const actual = this.ijkStreamIndex(true);
    if (actual !== this.pendingAudio && Date.now() < this.audioDeadline) return;
    this.selectedAudioTrack = actual;
    this.trackFeedback = actual === this.pendingAudio ? '' : '播放器未确认切换，请重试';
    hilog.info(0x0001, 'PrismTrack', 'requested=%{public}d returned=%{public}d', this.pendingAudio, actual);
    this.pendingAudio = -1;
    if (actual >= 0) {
      this.savedIjkAudio = actual;
      this.persistProgressNow();
    }
  }

  /** Host callback: actually switch the native embedded subtitle track. */
  private applyEmbeddedTrackSelection(index: number): boolean {
    const found = this.tracks.filter(t => t.kind === 'subtitle' && t.index === index);
    const codec = found.length > 0 ? (found[0].codec || '').toLowerCase() : '';
    if (!found.length) return false;
    this.subtitle.subtitleError = '';
    if (SubtitleRouting.bitmap(codec)) {
      this.savedIjkSubtitle = SubtitleRouting.stream(index);
      this.ijkText.reset();
      this.openBitmapSubtitleForTrack(index, found[0].label);
      return true;
    }
    if (index >= SubtitleRouting.containerBase || this.engineMode === 'unified_hw') {
      this.subtitle.markEmbeddedTrackApplied(SubtitleRouting.stream(index));
      this.switchEngine('ffmpeg_sw', '内嵌文字字幕需要兼容解码');
      return true;
    }
    const replacingBitmap = this.bitmapSubSessionId > 0;
    if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer && this.ijkPrepared && found.length) {
      try {
        const different = this.ijkStreamIndex(false) !== index;
        if (different) {
          this.ijkPlayer.selectTrack(String(index));
          this.ijkSwitchAtStartup = this.waitingForIjkFrame;
          if (this.ijkStreamIndex(false) !== index) return false;
        }
        this.closeBitmapSubtitle();
        if (different || replacingBitmap) {
          this.ijkText.reset();
          // Buffered packets for a previously inactive text stream have been skipped.
          if (!this.waitingForIjkFrame && this.durationMs > 0 && (this.openedFd >= 0 || this.activeStreamId)) {
            this.seekTo(this.positionMs);
          }
        }
        this.savedIjkSubtitle = index;
        return true;
      } catch (_e) { return false; }
    }
    if (this.nativePlayerId <= 0) return false;
    const ok = prismNative.selectPlayerTrack(this.nativePlayerId, index) === 0;
    if (ok) {
      this.closeBitmapSubtitle();
      this.showBriefToast(`已选择内嵌字幕轨：${found.length > 0 ? found[0].label : index}`);
    }
    return ok;
  }

  /** Host callback: close the native embedded subtitle track. */
  private clearEmbeddedTrackSelection(index: number): void {
    if (!this.externalBitmap) this.closeBitmapSubtitle();
    if (index >= SubtitleRouting.containerBase) {
      this.savedIjkSubtitle = -1;
      return;
    }
    if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      // Keep decoding the active text stream locally. Re-enabling can then show the
      // current line even when the demuxer has read ahead to the end of the movie.
      this.savedIjkSubtitle = -1;
      return;
    }
    if (this.nativePlayerId <= 0) return;
    if (index >= 0) {
      try {
        prismNative.deselectPlayerTrack(this.nativePlayerId, index);
      } catch (_e) {
        // Ignore deselect errors
      }
    }
    this.showBriefToast('已关闭内嵌字幕');
  }

  private togglePlayPause(): void {
    if (this.castReady) {
      this.cast.command(this.isPlaying ? 'pause' : 'play');
      return;
    }
    if (this.waitingForIjkFrame) {
      // Pausing the decoder before its first rendered frame leaves a black surface.
      this.pauseAtFirstFrame = !this.pauseAtFirstFrame;
      if (this.ijkPrepared) this.applyVolume(this.volume);
      this.wakeControls();
      return;
    }
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      if (this.isPlaying) {
        prismNative.pausePlayer(this.nativePlayerId);
        if (this.audioCompanionReady && this.audioCompanion) {
          try { this.audioCompanion.pause(); } catch (_e) { /* ignore */ }
        }
        this.isPlaying = false;
      } else {
        prismNative.playPlayer(this.nativePlayerId);
        if (this.audioCompanionReady && this.audioCompanion) {
          try { this.audioCompanion.start(); } catch (_e) { /* ignore */ }
        }
        this.isPlaying = true;
      }
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      if (this.isPlaying) {
        prismNative.pauseUnifiedPlayer(this.unifiedPlayerId);
        this.isPlaying = false;
      } else {
        prismNative.playUnifiedPlayer(this.unifiedPlayerId);
        this.isPlaying = true;
      }
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      try {
        if (this.isPlaying) {
          this.ijkPlayer.pause();
          this.isPlaying = false;
          this.persistProgressNow();
        } else {
          this.ijkPlayer.start();
          this.isPlaying = true;
        }
      } catch (e) {
        hilog.error(0x0001, 'PrismPip', 'ijk toggle failed: %{public}s', JSON.stringify(e));
      }
    }
    this.setWindowKeepScreenOn(this.isPlaying);
    if (this.isPlaying) {
      this.pausedByPageHide = false;
      if (this.backgroundAudioEnabled) {
        this.ensureBackgroundTask();
      }
    } else {
      this.stopBackgroundTask();
    }
    this.wakeControls();
    this.syncAVSession();
    this.syncLivePlayback();
  }

  private seekTo(targetMs: number): void {
    if (this.castReady) { this.cast.command('seek', targetMs); return; }
    const clamped = Math.max(0, this.durationMs > 0 ? Math.min(this.durationMs, targetMs) : targetMs);
    this.positionMs = clamped;
    this.playerBufferedMs = 0;
    this.playerBufferedAtPos = clamped;
    this.playerBufferedAtWall = 0;
    this.resetBufferHealth();
    hilog.info(0x0001, 'PrismSeek', 'seekTo %{public}d engine=%{public}s', Math.round(clamped), this.engineMode);
    const inCache = this.bufferedEndMs > 0 && clamped >= this.bufferedStartMs - 500 &&
      clamped <= this.bufferedEndMs + 500;
    if (inCache) {
      // 代理已有连续字节：别让 AVPlayer 的 flush 立刻弹“正在缓冲”，
      // 仍给它 1.2s 完成关键帧定位；超时后走正常 buffering/卡顿兜底。
      this.cachedSeekUntilMs = Date.now() + 1200;
      this.isBuffering = false;
    }
    hilog.info(0x0001, 'PrismSeek', 'seek target=%{public}d cache=%{public}s start=%{public}d end=%{public}d',
      Math.round(clamped), inCache ? 'hit' : 'miss', Math.round(this.bufferedStartMs), Math.round(this.bufferedEndMs));
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      // PREVIOUS_SYNC 比 CLOSEST 少解一段 GOP，缓存内跳转更快
      prismNative.seekPlayer(this.nativePlayerId, Math.round(clamped), 1);
      if (this.audioCompanionReady && this.audioCompanion) {
        try { this.audioCompanion.seekTo(`${Math.round(clamped)}`); } catch (_e) { /* ignore */ }
        this.lastAudioSyncAt = Date.now();
      }
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      prismNative.seekUnifiedPlayer(this.unifiedPlayerId, Math.round(clamped));
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      this.ijkText.reset();
      this.protectResumeUntilMs = 0;
      if (this.ijkPrepared && clamped > 0 && this.durationMs > 0 &&
        (this.openedFd >= 0 || this.activeStreamId) && !this.pausedByPageHide) {
        if (!this.waitingForIjkFrame) this.pauseAtFirstFrame = !this.isPlaying;
        this.waitingForIjkFrame = true;
        this.ijkSeek.begin(clamped, Date.now(), true);
        this.applyVolume(this.volume);
        this.checkIjkFrame(this.ijkPlayer, this.ijkPlayer.getCurrentPosition());
        if (!this.isPlaying) {
          this.ijkPlayer.start();
          this.isPlaying = true;
        }
      } else if (this.ijkPrepared) {
        if (this.waitingForIjkFrame) {
          this.ijkSeek.begin(clamped, Date.now(), true);
          if (clamped === 0) this.ijkPlayer.seekTo('0');
        } else {
          this.ijkPlayer.seekTo(String(Math.round(clamped)));
        }
      }
    }
    if (this.bitmapSubSessionId > 0) {
      try {
        this.syncBitmapClock(clamped);
      } catch (_e) { /* ignore */ }
    }
    this.syncAVSession();
    this.syncLivePlayback();
  }

  private hasAudioChoices(): boolean {
    return this.tracks.some(t => t.kind === 'audio');
  }

  private setRate(rate: number, silent: boolean = false): void {
    const clamped = Math.max(0.5, Math.min(3.0, Number(rate.toFixed(2))));
    this.playbackRate = clamped;
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      prismNative.setPlayerRate(this.nativePlayerId, clamped);
      if (this.audioCompanionReady && this.audioCompanion) {
        try { this.audioCompanion.setSpeed(`${clamped}f`); } catch (_e) { /* ignore */ }
      }
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      prismNative.setUnifiedRate(this.unifiedPlayerId, clamped);
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      this.ijkPlayer.setSpeed(`${clamped}f`);
      hilog.info(0x0001, 'PrismRate', 'ijk speed requested=%{public}s actual=%{public}s', `${clamped}`, `${this.ijkPlayer.getSpeed()}`);
    }
    if (!silent) {
      this.showBriefToast(`倍速 ${clamped}x`);
    }
    this.syncAVSession();
  }

  private applyVolume(vol: number): void {
    const clamped = Math.max(0, Math.min(1, vol));
    this.volume = clamped;
    const effective = computeEffectivePlayerVolume(clamped, this.muted, this.volumeGainPct);
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      // 双管线时原生只出画面，音量必须保持 0
      prismNative.setPlayerVolume(this.nativePlayerId, this.nativeVideoOnly ? 0 : effective);
      if (this.audioCompanionReady && this.audioCompanion) {
        try { this.audioCompanion.setVolume(`${effective}`, `${effective}`); } catch (_e) { /* ignore */ }
      }
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      prismNative.setUnifiedVolume(this.unifiedPlayerId, this.muted ? 0 : clamped);
      prismNative.setUnifiedVolumeGain(this.unifiedPlayerId, this.volumeGainPct);
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      const ijkVolume = this.waitingForIjkFrame && (this.pauseAtFirstFrame || this.ijkSeek.targetMs > 0) ? '0' : String(effective);
      this.ijkPlayer.setVolume(ijkVolume, ijkVolume);
    }
  }

  private applyVolumeGain(pct: number): void {
    this.volumeGainPct = clampVolumeGainPct(pct);
    if (this.volumeGainPct > 100 && this.engineMode === 'native_hw') {
      this.showBriefToast(`已切换统一管线启用 ${this.volumeGainPct}% 音量增益`);
      this.switchEngine('unified_hw', `音量增益 ${this.volumeGainPct}%`);
      return;
    }
    this.applyVolume(this.volume);
  }

  private applyAudioDelay(ms: number): void {
    this.audioDelayMs = clampAudioDelayMs(ms);
    if (this.audioDelayMs !== 0 && this.engineMode === 'native_hw') {
      this.showBriefToast(`已切换统一管线启用 ${formatAudioDelayLabel(this.audioDelayMs)} 音频延迟`);
      this.switchEngine('unified_hw', `音频延迟 ${formatAudioDelayLabel(this.audioDelayMs)}`);
      return;
    }
    if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      prismNative.setUnifiedAudioDelay(this.unifiedPlayerId, this.audioDelayMs);
    }
  }

  private endLongPressInteractions(): void {
    this.maskPeeking = false;
    if (this.longPressBoosting) {
      this.longPressBoosting = false;
      this.setRate(this.rateBeforeLongPress, true);
    }
  }

  private cancelActiveGestures(): void {
    this.endLongPressInteractions();
    this.panZone = 'none';
    this.gestureKind = 'none';
    this.isSeekingSlider = false;
  }

  private getVideoTransformScaleX(): number {
    const baseRect = computePictureRect(this.viewportWidthVp, this.viewportHeightVp, this.getSurfaceAspect());
    const fit = computeRotationFitScale(
      this.viewportWidthVp,
      this.viewportHeightVp,
      baseRect.widthVp,
      baseRect.heightVp,
      this.videoRotateDeg
    );
    return this.videoScale * fit * (this.videoMirrorH ? -1 : 1);
  }

  private getVideoTransformScaleY(): number {
    const baseRect = computePictureRect(this.viewportWidthVp, this.viewportHeightVp, this.getSurfaceAspect());
    const fit = computeRotationFitScale(
      this.viewportWidthVp,
      this.viewportHeightVp,
      baseRect.widthVp,
      baseRect.heightVp,
      this.videoRotateDeg
    );
    return this.videoScale * fit;
  }

  private setSleepTimer(mode: SleepTimerMode): void {
    const now = Date.now();
    this.sleepTimer.arm(mode, now);
    this.sleepTimerMode = this.sleepTimer.mode;
    this.sleepTimerRemainSec = this.sleepTimer.remainingSeconds(now);
    if (mode === 'off') {
      this.showBriefToast('睡眠定时已关闭');
    } else if (mode === 'episode') {
      this.showBriefToast('将在本集播完后自动暂停');
    } else {
      const label = mode === '15m' ? '15 分钟' : (mode === '30m' ? '30 分钟' : '60 分钟');
      this.showBriefToast(`睡眠定时：${label}后暂停`);
    }
  }

  private setAbPointA(): void {
    this.abLoop.setA(this.positionMs);
    this.abPointAMs = this.abLoop.pointAMs;
    this.abPointBMs = this.abLoop.pointBMs;
    this.showBriefToast(`已设 A 点 ${Formatters.formatDuration(this.abPointAMs)}`);
  }

  private setAbPointB(): void {
    if (this.abLoop.pointAMs < 0) {
      this.showBriefToast('请先设置 A 点');
      return;
    }
    if (!this.abLoop.setB(this.positionMs)) {
      this.showBriefToast('B 点必须晚于 A 点');
      return;
    }
    this.abPointBMs = this.abLoop.pointBMs;
    this.showBriefToast(`A-B 复读已开启 (${Formatters.formatDuration(this.abPointAMs)} - ${Formatters.formatDuration(this.abPointBMs)})`);
  }

  private clearAbLoop(): void {
    this.abLoop.clear();
    this.abPointAMs = -1;
    this.abPointBMs = -1;
    this.sentenceRepeatActive = false;
    this.showBriefToast('已清除 A-B 复读');
  }

  private jumpSubtitleSentence(direction: number): void {
    const targetMs = this.subtitle.findNeighborCueStart(this.positionMs, direction);
    if (targetMs < 0) {
      this.showBriefToast('请先加载外挂字幕再按句跳转');
      return;
    }
    this.sentenceRepeatActive = false;
    this.abLoop.clear();
    this.abPointAMs = -1;
    this.abPointBMs = -1;
    this.seekTo(targetMs);
    this.showBriefToast(direction < 0 ? '已跳至上一句字幕' : '已跳至下一句字幕');
  }

  private toggleSentenceRepeat(): void {
    if (this.sentenceRepeatActive) {
      this.clearAbLoop();
      return;
    }
    const range = this.subtitle.getCurrentOrNearestCueRange(this.positionMs);
    if (!range) {
      this.showBriefToast('请先加载外挂字幕再开启单句复读');
      return;
    }
    this.abLoop.setA(range[0]);
    if (!this.abLoop.setB(range[1])) {
      this.showBriefToast('当前字幕片段过短，无法单句复读');
      return;
    }
    this.abPointAMs = this.abLoop.pointAMs;
    this.abPointBMs = this.abLoop.pointBMs;
    this.sentenceRepeatActive = true;
    this.seekTo(this.abPointAMs);
    this.showBriefToast(`单句复读中 (${Formatters.formatDuration(this.abPointAMs)} - ${Formatters.formatDuration(this.abPointBMs)})`);
  }

  private copyErrorDiagnostics(): void {
    const item = this.mediaItem;
    const lines: string[] = [
      `应用：棱镜播放器 ${AppConstants.BUNDLE_NAME}`,
      `片名：${item ? item.fileName || item.title : '未知'}`,
      `来源：${item ? item.sourceType : '未知'} · 画质：${item ? (item.qualityTag || '-') : '-'}`,
      `引擎：${this.engineMode} · 路由：${this.routeReason || '-'}`,
      `编码：${this.activeCodecMime || '-'} · 分辨率：${this.videoWidth}x${this.videoHeight}`,
      `报错：${this.errorBanner || '无'}`
    ];
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'));
      pasteboard.getSystemPasteboard().setDataSync(data);
      this.showBriefToast('已复制诊断信息，可粘贴反馈至官方社群');
    } catch (_e) {
      this.showBriefToast('复制失败，请截图反馈');
    }
  }

  private toggleBackgroundAudio(enabled: boolean): void {
    this.backgroundAudioEnabled = enabled;
    if (enabled) {
      if (this.isPlaying) {
        this.ensureBackgroundTask();
      }
      this.showBriefToast('已开启后台继续播放音频');
    } else {
      this.stopBackgroundTask();
      this.showBriefToast('已关闭后台音频播放');
    }
  }

  private pausePlaybackOnly(): void {
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      try { prismNative.pausePlayer(this.nativePlayerId); } catch (_e) { /* ignore */ }
      if (this.audioCompanionReady && this.audioCompanion) {
        try { this.audioCompanion.pause(); } catch (_e) { /* ignore */ }
      }
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      try { prismNative.pauseUnifiedPlayer(this.unifiedPlayerId); } catch (_e) { /* ignore */ }
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      try { this.ijkPlayer.pause(); } catch (_e) { /* ignore */ }
    }
    this.isPlaying = false;
    this.setWindowKeepScreenOn(false);
    this.persistProgressNow();
    this.syncAVSession();
    this.syncLivePlayback();
  }

  private resumePlaybackOnly(): void {
    if (this.engineMode === 'native_hw' && this.nativePlayerId > 0) {
      try { prismNative.playPlayer(this.nativePlayerId); } catch (_e) { /* ignore */ }
      if (this.audioCompanionReady && this.audioCompanion) {
        try { this.audioCompanion.start(); } catch (_e) { /* ignore */ }
      }
      this.isPlaying = true;
    } else if (this.engineMode === 'unified_hw' && this.unifiedPlayerId > 0) {
      try { prismNative.playUnifiedPlayer(this.unifiedPlayerId); this.isPlaying = true; } catch (_e) {}
    } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer) {
      try {
        this.ijkPlayer.start();
        this.isPlaying = true;
      } catch (_e) { /* ignore */ }
    }
    if (this.isPlaying) {
      this.setWindowKeepScreenOn(true);
      this.syncAVSession();
      this.syncLivePlayback();
    }
  }

  private pauseForBackgroundStop(): void {
    if (this.castReady) { this.cast.command('pause'); return; }
    if (this.isPlaying) {
      this.pausePlaybackOnly();
    }
    this.stopBackgroundTask();
  }

  private async ensureBackgroundTask(): Promise<void> {
    const gen = this.backgroundTaskGen;
    while (this.backgroundTaskPromise) {
      try {
        await this.backgroundTaskPromise;
      } catch (_e) {
        // Ignore
      }
    }
    if (gen !== this.backgroundTaskGen || !this.pageActive || this.backgroundTaskActive ||
        !this.backgroundAudioEnabled || !this.isPlaying) {
      return;
    }
    const p = this.runEnsureBackgroundTask(gen);
    this.backgroundTaskPromise = p;
    try {
      await p;
    } finally {
      if (this.backgroundTaskPromise === p) {
        this.backgroundTaskPromise = null;
      }
    }
  }

  private async runEnsureBackgroundTask(gen: number): Promise<void> {
    try {
      if (gen !== this.backgroundTaskGen || !this.pageActive || this.backgroundTaskActive ||
          !this.backgroundAudioEnabled || !this.isPlaying) {
        return;
      }
      if (this.avSessionStartPromise) {
        await this.avSessionStartPromise;
      } else {
        await this.startAVSession();
      }
      if (gen !== this.backgroundTaskGen || !this.pageActive || this.backgroundTaskActive ||
          !this.backgroundAudioEnabled || !this.isPlaying) {
        return;
      }
      if (!this.avSession.isActive()) {
        await this.startAVSession();
      }
      if (gen !== this.backgroundTaskGen || !this.pageActive || this.backgroundTaskActive ||
          !this.backgroundAudioEnabled || !this.isPlaying || !this.avSession.isActive()) {
        return;
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (!ctx) return;
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: AppConstants.BUNDLE_NAME, abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      if (gen !== this.backgroundTaskGen || !this.pageActive || this.backgroundTaskActive ||
          !this.backgroundAudioEnabled || !this.isPlaying) {
        return;
      }
      await backgroundTaskManager.startBackgroundRunning(
        ctx,
        backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK,
        agent
      );
      if (gen !== this.backgroundTaskGen || !this.pageActive || !this.backgroundAudioEnabled || !this.isPlaying) {
        this.backgroundTaskActive = false;
        try {
          await backgroundTaskManager.stopBackgroundRunning(ctx);
        } catch (_e) {
          // Ignore cleanup errors
        }
        return;
      }
      this.backgroundTaskActive = true;
      hilog.info(0x0001, 'PrismBg', 'video background audio task started');
    } catch (e) {
      hilog.warn(0x0001, 'PrismBg', 'startBackgroundRunning failed: %{public}s',
        e instanceof Error ? e.message : String(e));
    }
  }

  private async runStopBackgroundTask(): Promise<void> {
    if (!this.backgroundTaskActive) {
      return;
    }
    this.backgroundTaskActive = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (ctx) {
        await backgroundTaskManager.stopBackgroundRunning(ctx);
      }
    } catch (_e) {
      // Ignore cleanup errors
    }
  }

  private async stopBackgroundTask(): Promise<void> {
    this.backgroundTaskGen++;
    while (this.backgroundTaskPromise) {
      try {
        await this.backgroundTaskPromise;
      } catch (_e) {
        // Ignore
      }
    }
    if (!this.backgroundTaskActive) return;
    const p = this.runStopBackgroundTask();
    this.backgroundTaskPromise = p;
    try {
      await p;
    } finally {
      if (this.backgroundTaskPromise === p) {
        this.backgroundTaskPromise = null;
      }
    }
  }

  private checkIjkFrame(ijk: IjkMediaPlayer, pos: number): void {
    const restoring = (this.probingTracks && (this.savedIjkAudio >= 0 || this.savedIjkSubtitle >= 0)) ||
      this.ijkSwitchAtStartup || this.pendingAudio >= 0;
    const action = this.ijkSeek.next(pos, Date.now(), restoring);
    if (action === 'wait') return;
    if (action === 'seek') {
      this.ijkText.reset();
      ijk.seekTo(String(this.ijkSeek.targetMs));
      return;
    }
    if (action === 'advance') {
      if (!this.ijkAdvancing) {
        // A long GOP can exhaust IJK's accurate seek budget. Finish decoding
        // silently behind the loading layer without changing the user's rate.
        this.ijkAdvancing = true;
        ijk.setSpeed('3.0f');
      }
      return;
    }
    if (this.ijkAdvancing) {
      this.ijkAdvancing = false;
      ijk.setSpeed(`${this.playbackRate}f`);
    }
    if (this.ijkSeek.targetMs > 0) {
      hilog.info(0x0001, 'PrismTrack', 'seek requested=%{public}d actual=%{public}d state=%{public}s',
        this.ijkSeek.targetMs, pos, action);
    }
    this.waitingForIjkFrame = false;
    // Keep an interrupted or failed seek from replacing the previous watch record
    // with a transient zero. A new user seek or sustained playback releases it.
    this.protectResumeUntilMs = action === 'timeout' ? Date.now() + 10000 : 0;
    if (pos >= 0) this.positionMs = pos;
    if (this.pauseAtFirstFrame) {
      this.pauseAtFirstFrame = false;
      this.pausePlaybackOnly();
      this.wakeControls();
    }
    this.applyVolume(this.volume);
    if (action === 'timeout' && this.ijkSeek.targetMs > 0) this.showBriefToast('未能精确定位，已回到可播放位置');
  }

  private updateFrameStats(now: number): void {
    const ijk = this.ijkPlayer;
    if (!this.showStatsOsd || this.engineMode !== 'ffmpeg_sw' || !ijk || !this.ijkPrepared ||
      now - this.lastFrameStatsMs < 1000) return;
    this.lastFrameStatsMs = now;
    try {
      this.ijkFrameStats = PlaybackTelemetry.frames(this.sourceFps, Number(ijk.getVideoDecodeFramesPerSecond()),
        Number(ijk.getVideoOutputFramesPerSecond()));
      this.ijkQueueStats = PlaybackTelemetry.queue(Number(ijk.getVideoCachedDuration()), Number(ijk.getDropFrameRate()));
    } catch (_e) {
      this.ijkFrameStats = '';
      this.ijkQueueStats = '';
    }
  }

  private startTickLoop(): void {
    this.stopTickLoop();
    this.tickTimer = setInterval(() => {
      if (this.castReady) return;
      if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer && this.isPlaying && !this.isSeekingSlider) {
        const pos = this.ijkPlayer.getCurrentPosition();
        if (this.waitingForIjkFrame && this.ijkPrepared) this.checkIjkFrame(this.ijkPlayer, pos);
        if (pos >= 0 && !this.waitingForIjkFrame) this.positionMs = pos;
        const dur = this.ijkPlayer.getDuration();
        if (dur > 0) this.durationMs = dur;
      }
      if (this.engineMode === 'native_hw' && this.audioCompanionReady && this.audioCompanion &&
          this.isPlaying && !this.isSeekingSlider && !this.isBuffering && !this.stallBuffering) {
        const now = Date.now();
        if (now - this.lastAudioSyncAt > 1500) {
          this.lastAudioSyncAt = now;
          const ap = this.audioCompanion.getCurrentPosition();
          if (ap >= 0 && Math.abs(ap - this.positionMs) > 700) {
            try { this.audioCompanion.seekTo(`${Math.round(this.positionMs)}`); } catch (_e) { /* ignore */ }
          }
        }
      }

      if (!this.waitingForIjkFrame) this.tickSkip(this.positionMs);
      this.trackPlaybackStall();
      const wallNow = Date.now();
      if (this.errorBanner) {
        this.sessionHadError = true;
      } else if (this.isPlaying && !this.waitingForIjkFrame && !this.isBuffering && !this.stallBuffering && !this.isSeekingSlider) {
        if (this.sessionLastTickWallMs > 0) {
          const delta = wallNow - this.sessionLastTickWallMs;
          if (delta > 0 && delta < 3000) {
            this.sessionWatchedMs += delta;
          }
        }
      }
      this.sessionLastTickWallMs = wallNow;
      this.checkIjkSelection();
      const embedded = this.engineMode === 'ffmpeg_sw' && this.subtitle.selectedEmbeddedTrack >= 0 &&
        this.bitmapSubSessionId <= 0 && this.ijkStreamIndex(false) === this.subtitle.selectedEmbeddedTrack && !this.waitingForIjkFrame ? this.ijkText.at(this.positionMs, this.subtitle.delayMs) : null;
      this.activeCues = this.waitingForIjkFrame ? [] :
        this.subtitle.buildActiveCues(this.positionMs, this.isPlaying, embedded);

      if (this.sleepTimer.mode === '15m' || this.sleepTimer.mode === '30m' || this.sleepTimer.mode === '60m') {
        const timerNow = Date.now();
        this.sleepTimerRemainSec = this.sleepTimer.remainingSeconds(timerNow);
        if (this.sleepTimer.tick(timerNow)) {
          this.sleepTimerMode = 'off';
          this.sleepTimerRemainSec = 0;
          if (this.isPlaying) {
            this.pausePlaybackOnly();
          }
          this.stopBackgroundTask();
          this.showBriefToast('睡眠定时已到，已自动暂停');
        }
      }

      if (this.isPlaying && !this.waitingForIjkFrame && !this.isSeekingSlider && this.abLoop.shouldTriggerLoop(this.positionMs, Date.now())) {
        this.seekTo(this.abLoop.pointAMs);
      }
      if (this.bitmapSubSessionId > 0 && this.subtitle.enabled && !this.waitingForIjkFrame) {
        this.pollBitmapSubtitle(this.positionMs);
      }

      if (this.isPlaying && !this.isSeekingSlider && this.positionMs > 2000 &&
          Date.now() - this.lastProgressSaveAt >= 10000) {
        this.persistProgressNow();
      }

      this.updateFrameStats(wallNow);
      // Scanning the contiguous cache can visit hundreds of blocks. Keep UI
      // gestures and subtitle timing on the fast tick, sample I/O separately.
      if (this.activeStreamId && wallNow - this.lastProxyStatsMs >= 500) {
        this.lastProxyStatsMs = wallNow;
        try {
          // 传 -1 使用代理真实读点 lastReadPos，避免 VBR 片源按时长线性估算导致快进后误报 0 缓存
          const st = prismNative.getProxyStats(this.activeStreamId, -1);
          this.lastProxyBytes = st.bytesServed;
          if (st.totalSize > 0) this.streamTotalBytes = st.totalSize;
          const totalReq = st.cacheHits + st.cacheMisses;
          const pct = totalReq > 0 ? Math.round((st.cacheHits / totalReq) * 100) : 0;
          this.proxyHitRate = `${pct}% (${st.cacheHits}/${totalReq})`;
          this.proxyBytesText = Formatters.formatBytes(st.bytesServed);
          this.proxyResolvedUrl = st.resolvedUrl;
          this.bufferedAheadBytes = st.bufferedAheadBytes;

          let playerEndMs = 0;
          if (this.engineMode === 'native_hw' && this.playerBufferedMs > 0) {
            // type=4 是快照：超过 3s 或剩余不足 0.5s 就失效，回退代理缓存
            const fresh = Date.now() - this.playerBufferedAtWall < 3000;
            const elapsed = Math.max(0, this.positionMs - this.playerBufferedAtPos);
            const remain = Math.max(0, this.playerBufferedMs - elapsed);
            if (fresh && remain > 500) {
              playerEndMs = Math.min(this.durationMs, this.positionMs + remain);
            }
          } else if (this.engineMode === 'ffmpeg_sw' && this.ijkPlayer && this.ijkPrepared &&
            !this.waitingForIjkFrame && st.bufferedAheadBytes === 0) {
            // At EOF the proxy has nothing left to send, but IJK can still hold
            // many seconds of video. Never add the two estimates together.
            try {
              playerEndMs = PlaybackTelemetry.queueEndMs(this.positionMs, this.durationMs,
                Number(this.ijkPlayer.getVideoCachedDuration()));
            } catch (_e) { /* No queue reading available during teardown. */ }
          }

          let proxyStartMs = 0;
          let proxyEndMs = 0;
          if (st.totalSize > 0 && this.durationMs > 0 && st.bufferedAheadBytes > 0) {
            const aheadMs = (st.bufferedAheadBytes / st.totalSize) * this.durationMs;
            proxyStartMs = this.positionMs;
            proxyEndMs = Math.min(this.durationMs, this.positionMs + aheadMs);
          }

          if (proxyEndMs > 0 && proxyEndMs >= playerEndMs) {
            this.bufferFromProxy = true;
            this.bufferedStartMs = proxyStartMs;
            this.bufferedEndMs = proxyEndMs;
          } else if (playerEndMs > 0) {
            this.bufferFromProxy = false;
            this.bufferedStartMs = this.positionMs;
            this.bufferedEndMs = playerEndMs;
          } else {
            this.bufferFromProxy = false;
            this.bufferedStartMs = 0;
            this.bufferedEndMs = 0;
          }
          this.updateContentBitrate(st.totalSize);
          this.updatePrefetchRate(st.upstreamBytes);
          this.updateBufferHealth();
          if (this.showStatsOsd && st.totalSize > 0 && st.lastReadPos < st.totalSize && this.durationMs > 0) {
            const fromByte = st.lastReadPos >= 0
              ? st.lastReadPos
              : Math.floor((this.positionMs / this.durationMs) * st.totalSize);
            const startBlock = Math.max(0, Math.floor(fromByte / 1048576));
            this.cacheBitmap = prismNative.getProxyCacheBitmap(this.activeStreamId, startBlock, 48);
          } else {
            this.cacheBitmap = '';
          }
          this.updateBufferState();
          this.ramCacheBytes = st.cachedBytes;
          this.diskCacheBytes = st.diskCacheBytes;
        } catch (_e) {
          // Ignore
        }
      }

      // 安全兜底：已进入 PREPARED 且播放器已拿到数据（非网络慢），但 8 秒仍未吐首帧，说明硬解解码器挂起
      if (this.engineMode === 'native_hw' && this.nativePlayerId > 0 && !this.nativeEverPlayed &&
          this.nativePlayIssuedAt > 0 && Date.now() - this.nativePlayIssuedAt > 8000) {
        const hasMediaBytes = this.isLocalPlayback() || this.playerBufferedMs > 500 || this.lastProxyBytes > 262144;
        if (hasMediaBytes) {
          this.nativePlayIssuedAt = 0;
          hilog.warn(0x0001, 'PrismPlay', 'native decoder stalled after prepared (served=%{public}d), fallback to ffmpeg',
            this.lastProxyBytes);
          this.showBriefToast('系统解码未响应，切换兼容模式');
          this.switchEngine('ffmpeg_sw', '硬解准备完成但未起播');
        }
      }
    }, 150);
  }

  private stopTickLoop(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
  }

  /**
   * 兜底缓冲提示：IJK 软解、SMB/Plex 慢源未必上报 buffering 事件，
   * 但画面卡住时播放位置一定不动。播放中连续 3 秒不推进就亮提示，
   * 位置一恢复立即收起，避免「卡住但没有任何反馈」。
   */
  private trackPlaybackStall(): void {
    const now = Date.now();
    if (!this.isPlaying) {
      if (this.stallBuffering) {
        this.stallBuffering = false;
        this.isBuffering = false;
      }
      this.lastPlayPosMs = this.positionMs;
      this.lastPlayPosAt = now;
      return;
    }
    if (this.isSeekingSlider || this.waitingForIjkFrame) {
      this.lastPlayPosMs = this.positionMs;
      this.lastPlayPosAt = now;
      return;
    }
    if (this.positionMs !== this.lastPlayPosMs) {
      this.lastPlayPosMs = this.positionMs;
      this.lastPlayPosAt = now;
      if (this.stallBuffering) {
        this.stallBuffering = false;
        this.isBuffering = false;
      }
      return;
    }
    if (this.lastPlayPosAt === 0) {
      this.lastPlayPosAt = now;
      return;
    }
    if (now - this.lastPlayPosAt >= 3000) {
      this.stallBuffering = true;
      this.isBuffering = true;
    }
  }

  /** 上游预取速度：1 秒窗口增量，单独展示，避免和播放消费速度混淆。 */
  private updatePrefetchRate(bytes: number): void {
    const now = Date.now();
    if (this.prefetchSampleAt === 0 || bytes < this.prefetchSampleBytes) {
      this.prefetchSampleBytes = bytes;
      this.prefetchSampleAt = now;
      return;
    }
    const dt = now - this.prefetchSampleAt;
    if (dt < 1000) return;
    const mbps = ((bytes - this.prefetchSampleBytes) * 8) / dt / 1000;
    this.prefetchMbps = this.prefetchMbps === 0 ? mbps : this.prefetchMbps * 0.5 + mbps * 0.5;
    this.prefetchSampleBytes = bytes;
    this.prefetchSampleAt = now;
  }

  private playedPct(): number {
    if (this.durationMs <= 0) return 0;
    return Math.max(0, Math.min(100, (this.positionMs / this.durationMs) * 100));
  }

  private bufferStartPct(): number {
    if (this.durationMs <= 0) return 0;
    return Math.max(0, Math.min(100, (this.bufferedStartMs / this.durationMs) * 100));
  }

  private bufferedPct(): number {
    if (this.durationMs <= 0) return 0;
    return Math.max(0, Math.min(100, (this.bufferedEndMs / this.durationMs) * 100));
  }

  private bufferedWidthPct(): number {
    return Math.max(0, this.bufferedPct() - this.bufferStartPct());
  }

  private bufferedSeconds(): number {
    return Math.max(0, (this.bufferedEndMs - this.positionMs) / 1000);
  }

  /** 内容平均码率：由文件大小与时长推算，VBR 片源只能当参考位速率。 */
  private updateContentBitrate(totalSize: number): void {
    this.contentMbps = (totalSize > 0 && this.durationMs > 0)
      ? (totalSize * 8) / (this.durationMs / 1000) / 1000000
      : 0;
  }

  /**
   * 卡顿判据（两级缓存版）：能不能连续播，取决于读点前方连续缓存还剩多少秒，
   * 而不是瞬时网速有没有低于码率 —— 64MB 内存 + 1GB 磁盘就是为了把短时掉速吸收掉。
   *
   * 「上游」是代理从远端实际拉到的字节（含预取），缓存充足时它归零是正常的；
   * 只有「缓冲快见底 且 上游补得比码率慢」持续 3 秒才提醒一次，
   * 缓冲重新攒到 30 秒以上后允许下一次提醒。
   */
  private updateBufferHealth(): void {
    const rate = this.playbackRate > 0 ? this.playbackRate : 1;
    const aheadSec = this.bufferedSeconds() / rate;
    this.bufferAheadSec = aheadSec;

    const needMbps = this.contentMbps * rate;
    const now = Date.now();
    // 起播/跳转后的头 8 秒还在填缓冲，此时的低缓冲不是故障；
    // 已经缓存到片尾时也没有「上游跟不上」可言，只剩几秒是正常的。
    const settled = this.isPlaying && this.positionMs > 1000 && needMbps > 0 &&
      this.bufferEpochAt > 0 && now - this.bufferEpochAt > 8000 && !this.bufferAtEof();
    const starving = settled && this.isBuffering && aheadSec < 2 && this.prefetchMbps < needMbps;
    if (!starving) {
      this.supplyLowSince = 0;
      if (aheadSec > this.bufferTargetSec()) this.supplyWarned = false;
      return;
    }
    if (this.supplyLowSince === 0) this.supplyLowSince = now;
    if (this.supplyWarned || now - this.supplyLowSince < 3000) return;
    this.supplyWarned = true;
    // 仅记日志与 OSD 着色，不再弹 Toast 打断正常观影
    hilog.warn(0x0001, 'PrismNet', 'buffer low ahead=%{public}ds upstream=%{public}s need=%{public}s',
      Math.round(aheadSec), this.prefetchMbps.toFixed(1), needMbps.toFixed(1));
  }

  /** 连续缓存已经铺到片尾：剩下的秒数少是影片快放完了，不是供片故障。 */
  private bufferAtEof(): boolean {
    return this.durationMs > 0 && this.bufferedEndMs >= this.durationMs - 2000;
  }

  /** OSD 用：有硬解器名就带出来，没有时只显示编码，避免「video/hevc（video/hevc）」。 */
  private codecText(): string {
    if (!this.activeCodecMime) return '';
    if (this.engineMode === 'ffmpeg_sw') return `视频编码：${this.activeCodecMime}`;
    const name = CodecCapability.decoderName(this.activeCodecMime);
    return name ? `解码器：${name}（${this.activeCodecMime}）` : `编码：${this.activeCodecMime}`;
  }

  /** OSD 用：缓冲秒数，快见底时保留一位小数，长缓冲取整。 */
  private bufferAheadText(): string {
    return this.bufferAheadSec >= 100
      ? `${Math.round(this.bufferAheadSec)}s`
      : `${this.bufferAheadSec.toFixed(1)}s`;
  }

  /** 状态只在 tick 算一次，带 1.2s 迟滞，避免队列自然涨落导致红/黄闪烁。 */
  private updateBufferState(): void {
    if (this.cacheBitmap.length > 0 && this.cacheBitmap.charAt(0) === '0') {
      this.bufferState = '当前块缺';
      this.bufferLowSince = 0;
      return;
    }
    if (this.engineMode === 'native_hw' && this.playerBufferedMs <= 0 &&
        this.bufferAheadSec <= 0.5) {
      this.bufferState = '未就绪';
      this.bufferLowSince = 0;
      return;
    }
    if (!this.isPlaying) {
      this.bufferState = '暂停';
      this.bufferLowSince = 0;
      return;
    }
    if (this.isBuffering) {
      this.bufferState = '缓冲中';
      return;
    }
    if (this.bufferAheadSec > 0 && this.bufferAtEof()) {
      this.bufferLowSince = 0;
      this.bufferState = '已缓冲到片尾';
      return;
    }
    if (this.bufferAheadSec < 2) {
      if (this.bufferLowSince === 0) this.bufferLowSince = Date.now();
      this.bufferState = Date.now() - this.bufferLowSince >= 1200 ? '紧张' : '偏紧';
      return;
    }
    this.bufferLowSince = 0;
    this.bufferState = this.bufferAheadSec < this.bufferTargetSec() * 0.9 ? '偏紧' : '稳定';
  }

  /**
   * AVPlayer 内部队列约 40MB；换算成秒时高码率只有 4~6s，低码率才有几十秒。
   * 固定目标 8s 会让 4K 永远显示黄，按码率折算更准确。
   */
  private bufferTargetSec(): number {
    if (this.contentMbps <= 0) return 8;
    return Math.max(4, Math.min(20, (40 * 8) / this.contentMbps));
  }

  /** OSD 用：缓冲余量本身就是健康度，达到播放器队列目标算充裕，低于 3s 快卡。 */
  private bufferHealthColor(): string {
    if (this.bufferState === '紧张' || this.bufferState === '当前块缺' ||
        this.bufferState === '未就绪') return '#EF4444';
    if (this.bufferState === '偏紧' || this.bufferState === '缓冲中') return '#F59E0B';
    if (this.bufferState === '暂停') return '#94A3B8';
    return '#10B981';
  }

  // ------------------------------------------------------------ 系统级能力

  /** 把播放现场交给 AppStore，UIAbility.onContinue 迁移时直接读这份数据。 */
  private syncLivePlayback(): void {
    if (!this.mediaItem) {
      this.store.setLivePlayback(null);
      return;
    }
    const payload: ContinuePayload = {
      itemId: this.mediaItem.id,
      positionMs: Math.round(this.positionMs),
      audioTrackIndex: this.selectedAudioTrack,
      subtitleTrackIndex: this.subtitle.selectedEmbeddedTrack,
      subtitleDelayMs: this.subtitle.delayMs,
      playbackRate: this.longPressBoosting ? this.rateBeforeLongPress : this.playbackRate
    };
    this.store.setLivePlayback(payload);
  }

  /** 鸿蒙 PC：状态栏常驻项 + 快捷栏「继续观看」任务。非 2in1 设备内部会自动跳过。 */
  private async syncPcSurface(): Promise<void> {
    if (!this.mediaItem || !this.pageActive) return;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (!ctx) return;
      const title: string = this.mediaItem.title || '正在播放';
      const detail: string =
        `${Formatters.formatDuration(this.positionMs)} / ${Formatters.formatDuration(this.durationMs)}`;
      if (!this.pcSurfaceShown) {
        await PcSurfaceService.showNowPlaying(ctx, title, detail);
        this.pcSurfaceShown = true;
      } else {
        await PcSurfaceService.updateNowPlayingTitle(ctx, title);
      }
      // 快捷栏任务写盘较贵，且系统会对高频调用报 1010710003，10 秒一次足够
      if (Date.now() - this.lastPcTaskAt > 10000) {
        this.lastPcTaskAt = Date.now();
        await PcSurfaceService.syncContinueTask(ctx, title, detail, this.mediaItem.id, this.positionMs);
      }
    } catch (_e) {
      // PC surfaces are optional; never disturb playback
    }
  }

  private async hidePcSurface(): Promise<void> {
    this.pcSurfaceShown = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (ctx) await PcSurfaceService.hideNowPlaying(ctx);
    } catch (_e) {
      // Ignore
    }
  }

  private onPlaybackCompleted(): void {
    this.syncLivePlayback();
    const recordReview = (allowShow: boolean): void => {
      if (this.sessionReviewRecorded) return;
      this.sessionReviewRecorded = true;
      try {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        ReviewPrompt.onPlaybackSessionEnded(
          this.store,
          ctx || this.store.getAppContext(),
          this.sessionWatchedMs,
          this.durationMs > 0 ? this.durationMs : this.positionMs,
          this.durationMs,
          true,
          this.sessionHadError || this.errorBanner.length > 0,
          allowShow
        ).catch(() => {});
      } catch (_e) {
        // Ignore
      }
    };
    if (this.sleepTimer.onEpisodeComplete()) {
      recordReview(false);
      this.sleepTimerMode = 'off';
      this.sleepTimerRemainSec = 0;
      this.setWindowKeepScreenOn(false);
      this.stopBackgroundTask();
      this.syncAVSession();
      this.showBriefToast('本集播完，睡眠定时已暂停');
      return;
    }
    if (this.playNextInPlaylist()) {
      recordReview(false);
      return;
    }
    recordReview(true);
  }

  private playlistIndex(): number {
    if (!this.mediaItem) return -1;
    return this.playlist.findIndex((it: MediaItem) => it.id === this.mediaItem!.id);
  }

  private nextInPlaylist(): MediaItem | null {
    const idx = this.playlistIndex();
    return idx >= 0 && idx < this.playlist.length - 1 ? this.playlist[idx + 1] : null;
  }

  /** 直接替换当前播放页。横屏由新页面接管，真正离开播放器时再恢复系统栏和原方向。 */
  private replacePlaylistItem(item: MediaItem, position: number): void {
    const params: QueueLaunchParams = {
      item,
      source: this.store.sources.find(s => s.id === item.sourceId),
      playlist: this.playlist,
      startPositionMs: position,
      keepFullscreen: this.isFullscreen,
      enteredInPortrait: this.enteredInPortrait
    };
    this.handingOffFullscreen = this.isFullscreen;
    this.getUIContext().getRouter().replaceUrl({ url: 'pages/PlayerPage', params })
      .catch(() => {
        this.handingOffFullscreen = false;
        this.showBriefToast('切换失败，请重试');
      });
  }

  private playNextInPlaylist(): boolean {
    const next = this.nextInPlaylist();
    if (!next) return false;
    this.replacePlaylistItem(next, 0);
    return true;
  }

  private jumpToPlaylist(index: number): void {
    if (index < 0 || index >= this.playlist.length) return;
    this.showQueue = false;
    if (index === this.playlistIndex()) {
      this.wakeControls();
      return;
    }
    const target = this.playlist[index];
    this.replacePlaylistItem(target, LibraryCatalog.resumePosition(this.store.getHistoryForItem(target.id)));
  }

  private async shareCurrentItem(): Promise<void> {
    if (!this.mediaItem) return;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const thumbnail: string = await this.captureFrameThumbnail(ctx);
    const shared: boolean = await ShareService.shareMediaItem(ctx, this.mediaItem, this.positionMs, thumbnail);
    if (shared) return;
    // 没有可用的分享面板时不能让这次点击落空：链接进剪贴板，用户能粘贴出去。
    const copied: boolean = ShareService.copyShareUrl(this.mediaItem, this.positionMs);
    this.showBriefToast(copied ? '链接已复制，可粘贴分享' : '分享面板不可用');
  }

  /**
   * 分享卡缩略图 = 当前画面帧。
   *
   * 直接读 XComponent 的 surface（官方给视频场景的取帧口径），硬解 / FFmpeg 两条链路都适用，
   * 不受片源是本地还是 WebDAV / SMB 流影响；取不到就返回空串，分享继续但没有缩略图。
   */
  private async captureFrameThumbnail(ctx: common.UIAbilityContext): Promise<string> {
    try {
      const controller: XComponentController =
        this.engineMode === 'native_hw' ? this.nativeController : this.ijkController;
      const surfaceId: string = controller.getXComponentSurfaceId();
      if (!surfaceId) return '';
      const rect: SurfaceRect = controller.getXComponentSurfaceRect();
      let frame: image.PixelMap;
      if (rect.surfaceWidth > 0 && rect.surfaceHeight > 0) {
        const region: image.Region = {
          x: rect.offsetX ?? 0,
          y: rect.offsetY ?? 0,
          size: { width: rect.surfaceWidth, height: rect.surfaceHeight }
        };
        frame = await image.createPixelMapFromSurface(surfaceId, region);
      } else {
        frame = await image.createPixelMapFromSurface(surfaceId);
      }
      return await ShareService.saveFrameThumbnail(ctx, frame);
    } catch (e) {
      hilog.warn(0x0001, 'PrismShare', 'capture frame failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /** 画中画：系统 VIDEO_PLAY 模板直接复用当前 XComponent 的 Surface。 */
  private async enterPip(): Promise<void> {
    if (this.pipActive) return;
    if (!this.mediaItem) return;
    if (!PiPWindow.isPiPEnabled()) {
      this.showBriefToast('当前设备不支持画中画');
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cfg: PiPWindow.PiPConfiguration = {
        context: ctx,
        componentController: this.engineMode === 'native_hw' ? this.nativeController : this.ijkController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        controlGroups: [PiPWindow.VideoPlayControlGroup.FAST_FORWARD_BACKWARD],
        contentWidth: this.videoWidth,
        contentHeight: this.videoHeight
      };
      const controller: PiPWindow.PiPController = await PiPWindow.create(cfg);
      controller.on('stateChange', (state: PiPWindow.PiPState, _reason: string) => {
        if (state === PiPWindow.PiPState.STARTED) {
          this.pipActive = true;
          this.showControls = false;
        } else if (state === PiPWindow.PiPState.STOPPED) {
          this.pipActive = false;
          this.showControls = true;
        }
      });
      controller.on('controlPanelActionEvent', (event: PiPWindow.PiPActionEventType, _status?: number) => {
        hilog.info(0x0001, 'PrismPip', 'control event=%{public}s', `${event}`);
        if (event === 'playbackStateChanged') {
          this.togglePlayPause();
          if (this.pipController) {
            this.pipController.updatePiPControlStatus(
              PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
              this.isPlaying ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE
            );
          }
        } else if (event === 'fastForward') {
          this.seekTo(this.positionMs + 15000);
        } else if (event === 'fastBackward') {
          this.seekTo(this.positionMs - 15000);
        }
      });
      this.pipController = controller;
      await controller.startPiP();
      this.showBriefToast('已进入画中画');
    } catch (e) {
      hilog.warn(0x0001, 'PrismPip', 'enter pip failed: %{public}s', JSON.stringify(e));
      this.showBriefToast('画中画启动失败');
    }
  }

  private releasePip(): void {
    const controller = this.pipController;
    this.pipController = null;
    if (!controller) return;
    controller.off('stateChange');
    controller.off('controlPanelActionEvent');
    if (this.pipActive) {
      controller.stopPiP().catch(() => {});
    }
    this.pipActive = false;
  }

  private async showCastPanel(): Promise<void> {
    const gen = ++this.castGeneration;
    this.cancelActiveGestures();
    this.castOpen = true;
    this.castEnabled = false;
    this.castMessage = '正在准备投屏…';
    if (!this.mediaItem || this.waitingForIjkFrame || this.errorBanner) {
      this.castMessage = '请等影片正常起播后再试';
      return;
    }
    if (!this.isLocalPlayback() && !this.activeStreamId) {
      this.castMessage = '此播放源暂不支持投屏，可选择本机视频、NAS 或网盘文件';
      return;
    }
    if (!this.isLocalPlayback() && !VideoCast.address()) {
      this.castMessage = '请将手机和大屏连接到同一 Wi-Fi 或有线局域网';
      return;
    }
    if (!canIUse('SystemCapability.Multimedia.AVSession.AVCast')) {
      this.castMessage = '此设备不提供系统投播服务，可在支持投播的鸿蒙设备上使用';
      return;
    }
    if (this.avSessionStartPromise) await this.avSessionStartPromise;
    if (gen !== this.castGeneration || !this.pageActive) return;
    if (!this.avSession.isActive()) await this.startAVSession();
    if (gen !== this.castGeneration || !this.pageActive) return;
    if (!this.avSession.canCast()) {
      this.castMessage = '系统投播暂不可用，请检查媒体服务后重试';
      return;
    }
    const host: CastHost = {
      source: (): CastSource => {
        return { title: this.mediaItem?.title || '视频', streamId: this.activeStreamId,
          localFile: this.isLocalPlayback() ? (this.mediaItem?.streamUrl || '') : '',
          position: Math.round(this.positionMs), duration: Math.round(this.durationMs) };
      },
      changed: (name: string, ready: boolean, playing: boolean, position: number) => {
        this.castDevice = name;
        if (!ready) return;
        if (!this.castReady) {
          this.castReady = true;
          this.pausedByPageHide = false;
          this.pausePlaybackOnly();
          this.stopBackgroundTask();
          this.castMessage = '';
        }
        this.isPlaying = playing;
        this.positionMs = position;
        this.syncLivePlayback();
        this.syncAVSession();
        if (Date.now() - this.castSaveMs > 5000) {
          this.castSaveMs = Date.now();
          this.persistProgressNow();
        }
      },
      stopped: (ready: boolean, playing: boolean, pos: number, reason: string) => {
        this.castGeneration++;
        this.castDevice = '';
        this.castReady = false;
        this.castEnabled = false;
        this.castSliding = false;
        this.castOpen = !!reason && !ready;
        this.castMessage = reason;
        if (ready && this.pageActive && !this.exitingPage) {
          this.isPlaying = false;
          this.seekTo(pos);
          if (playing && !this.isInBackground) {
            if (this.waitingForIjkFrame) this.pauseAtFirstFrame = false;
            else this.resumePlaybackOnly();
          }
          if (reason) this.showBriefToast(reason);
        }
        this.wakeControls();
      },
      notice: (value: string) => { this.castMessage = value; }
    };
    this.cast.arm(host);
    this.castMessage = '';
    this.castEnabled = true;
  }

  private closeCastPanel(): void {
    this.castGeneration++;
    this.cast.stop();
    this.castOpen = false;
    this.wakeControls();
  }

  @Builder
  castPickerLabel() {
    Row({ space: 8 }) {
      Image($r('app.media.ic_video_cast')).width(20).height(20)
      Text('选择电视或投影仪').fontSize(16).fontWeight(FontWeight.Medium).fontColor(Color.White)
    }.width('100%').height(48).justifyContent(FlexAlign.Center).borderRadius(14).backgroundColor('#2464D7')
  }

  @Builder
  castOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Scroll() {
        Column({ space: 16 }) {
          Row({ space: 10 }) {
            Image($r('app.media.ic_video_cast')).width(24).height(24)
            Text(this.castReady ? '正在投屏' : (this.castDevice ? '正在连接' : '投屏到大屏'))
              .fontSize(21).fontWeight(FontWeight.Bold).fontColor(Color.White).layoutWeight(1)
          }.width('100%')
          Text(this.castDevice || this.mediaItem?.title || '当前影片').fontSize(16).fontColor('#E6EDFA')
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
          if (this.castReady) {
            Text(this.mediaItem?.title || '视频').fontSize(14).fontColor('#B6C5DE').maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
            if (this.durationMs > 0) {
              Slider({ min: 0, max: this.durationMs, value: this.castSliding ? this.castPreview : this.positionMs })
                .width('100%').selectedColor('#73A7FF').trackColor('#526079')
                .onChange((value: number, mode: SliderChangeMode) => {
                  this.castPreview = value;
                  this.castSliding = mode !== SliderChangeMode.End && mode !== SliderChangeMode.Click;
                  if (!this.castSliding) this.seekTo(value);
                })
            }
            Text(Formatters.formatDuration(this.castSliding ? this.castPreview : this.positionMs) + ' / ' +
              Formatters.formatDuration(this.durationMs)).fontSize(13).fontColor('#CCD8EB')
            Row({ space: 10 }) {
              Button('−15 秒').fontSize(14).backgroundColor('#293753').onClick(() => this.seekTo(this.positionMs - 15000))
              Button(this.isPlaying ? '暂停' : '播放').fontSize(16).backgroundColor('#2464D7')
                .onClick(() => this.togglePlayPause())
              Button('+15 秒').fontSize(14).backgroundColor('#293753').onClick(() => this.seekTo(this.positionMs + 15000))
            }.width('100%').justifyContent(FlexAlign.SpaceEvenly)
          } else if (this.castDevice) {
            LoadingProgress().width(32).height(32).color('#8CB7FF')
            Text('大屏确认播放后，本机将暂停。').fontSize(14).fontColor('#C9D5E8')
          } else {
            Text('连接同一局域网，在电视或投影仪上开启投屏或 DLNA 接收。')
              .fontSize(14).fontColor('#C9D5E8').lineHeight(22).width('100%')
            if (this.castEnabled) {
              AVCastPicker({ sessionType: 'video', colorMode: AVCastPickerColorMode.DARK,
                customPicker: () => { this.castPickerLabel() } }).width('100%').height(48)
                .accessibilityText('选择电视或投影仪')
            }
          }
          if (this.castMessage) {
            Text(this.castMessage).fontSize(14).fontColor('#FFD29F').width('100%')
          }
          if (!this.castEnabled && !this.castDevice) {
            Button('重试').width('100%').height(44).backgroundColor('#2464D7').onClick(() => this.showCastPanel())
          }
          if (!this.isLocalPlayback()) {
            Text('本机将临时转发此片。请使用可信网络并保持前台。')
              .fontSize(13).fontColor('#B6C5DE').lineHeight(20).width('100%')
          }
          Text('大屏自行解码，外挂字幕与特效暂不同步。')
            .fontSize(13).fontColor('#B6C5DE').width('100%')
          Button(this.castReady ? '结束投屏，切回本机' : (this.castDevice ? '取消连接' : '返回播放'))
            .width('100%').height(44).backgroundColor('#293753').fontColor(Color.White)
            .onClick(() => this.closeCastPanel())
        }.width('100%').padding(22).backgroundColor('#151D2C').borderRadius(22)
      }.width('100%').constraintSize({ maxWidth: 460 }).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 26, bottom: 26 })
      .backgroundColor('#E1060B14').hitTestBehavior(HitTestMode.Default)
  }

  private startAVSession(): Promise<void> {
    if (!this.mediaItem) return Promise.resolve();
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const nextItem = this.nextInPlaylist();
      const idx = this.playlistIndex();
      const prevItem = idx > 0 ? this.playlist[idx - 1] : null;
      const p = this.avSession.startSession(
        ctx,
        this.mediaItem.id,
        this.mediaItem.title,
        this.mediaItem.qualityTag || 'PrismPlayer',
        this.durationMs,
        {
          onOutput: (session: avSession.AVSession, state: avSession.ConnectionState, info: avSession.OutputDeviceInfo) => {
            this.cast.output(session, state, info);
          },
          onPlay: () => { if (!this.isPlaying) this.togglePlayPause(); },
          onPause: () => { if (this.isPlaying) this.togglePlayPause(); },
          onSeek: (pos: number) => this.seekTo(pos),
          onNext: nextItem ? () => { if (!this.castOpen) this.playNextInPlaylist(); } : undefined,
          onPrevious: prevItem ? () => { if (!this.castOpen) this.jumpToPlaylist(idx - 1); } : () => { this.seekTo(0); },
          onStop: () => { this.pauseForBackgroundStop(); }
        },
        'video',
        'PrismPlayerSession',
        {
          mediaImage: this.mediaItem.posterUrl || undefined,
          previousAssetId: prevItem ? prevItem.id : '',
          nextAssetId: nextItem ? nextItem.id : ''
        }
      );
      this.avSessionStartPromise = p;
      return p;
    } catch (_e) {
      return Promise.resolve();
    }
  }

  private syncAVSession(): void {
    this.avSession.updatePlaybackState(this.isPlaying, this.positionMs, this.playbackRate);
  }

  private buildWatchProgressRecord(finished: boolean = false): WatchHistoryRecord | null {
    if (!this.mediaItem || this.waitingForIjkFrame) return null;
    if (!finished && this.engineMode === 'ffmpeg_sw' && (this.errorBanner ||
      (this.protectResumeUntilMs > 0 && (!this.isPlaying || Date.now() < this.protectResumeUntilMs)))) return null;
    const nearEnd = this.durationMs > 10000 && (this.durationMs - this.positionMs) < 5000;
    const prev = this.store.getHistoryForItem(this.mediaItem.id);
    return {
      itemId: this.mediaItem.id,
      title: this.mediaItem.title,
      subtitleLabel: this.subtitle.activeSubtitleLabel(this.mediaItem.qualityTag),
      posterUrl: this.mediaItem.posterUrl,
      streamUrl: this.mediaItem.streamUrl,
      sourceId: this.mediaItem.sourceId,
      positionMs: Math.round(this.positionMs),
      durationMs: Math.round(this.durationMs),
      audioTrackIndex: this.selectedAudioTrack,
      subtitleTrackIndex: this.subtitle.selectedEmbeddedTrack,
      subtitleDelayMs: this.subtitle.delayMs,
      playbackRate: this.longPressBoosting ? this.rateBeforeLongPress : this.playbackRate,
      maskEnabled: this.subtitle.maskConfigured ? (this.subtitle.maskEnabled ? 1 : 0) : (prev ? prev.maskEnabled : -1),
      maskYTop: this.subtitle.maskConfigured ? this.subtitle.maskYTop : (prev ? prev.maskYTop : -1),
      maskYBottom: this.subtitle.maskConfigured ? this.subtitle.maskYBottom : (prev ? prev.maskYBottom : -1),
      updatedAt: Date.now(),
      finished: finished || nearEnd
    };
  }

  private persistProgressNow(finished: boolean = false): void {
    const rec = this.buildWatchProgressRecord(finished);
    if (!rec) return;
    this.lastProgressSaveAt = Date.now();
    this.store.saveWatchProgress(rec);
    this.syncPcSurface();
  }

  private isLocalPlayback(): boolean {
    return !!this.mediaItem && BurnSubDetector.isLocalPlayable(this.mediaItem.streamUrl);
  }

  private maskPictureRect(): PictureRect {
    return computeAlignedPictureRect(
      this.viewportWidthVp,
      this.viewportHeightVp,
      this.getSurfaceAspect(),
      this.videoScale,
      this.videoRotateDeg
    );
  }

  /** Keep subtitles inside the picture bottom, lifting only when the control panel overlaps it. */
  private subtitleBottomInset(): number {
    const visible = this.showControls && !this.pipActive && !this.screenLocked && !this.showQueue && !this.modalSheetVisible();
    return subtitleClearance(this.maskPictureRect(), this.viewportHeightVp, visible ? this.controlsHeightVp : 0);
  }

  /** In landscape, keep the picture visible beside the tools instead of opening a full-width sheet. */
  private sidePanel(): boolean {
    return this.viewportWidthVp >= 660 && this.viewportWidthVp > this.viewportHeightVp;
  }

  private sidePanelWidth(): number {
    return Math.max(324, Math.min(436, Math.floor(this.viewportWidthVp * 0.4)));
  }

  private subtitleSideInset(): number {
    if (!this.sidePanel() || (!this.modalSheetVisible() && !this.showQueue)) return 0;
    const rect = this.maskPictureRect();
    return Math.max(0, rect.leftVp + rect.widthVp - this.viewportWidthVp + this.sidePanelWidth());
  }

  private closePanel(): void {
    this.drawerTab = 'none';
    this.subtitlePage = 'none';
    this.wakeControls();
  }

  private reloadAudioChoices(): void {
    if (this.engineMode === 'unified_hw') this.refreshUnifiedTracks();
    else if (this.engineMode === 'native_hw') this.refreshNativeTracks();
    else if (this.ijkPlayer) {
      if (this.tracks.length) this.bindIjkTracks();
      else this.probeIjkTracks(this.ijkPlayer);
    }
  }

  private availableEditions(): MediaItem[] {
    const movie = this.mediaItem;
    if (!movie || movie.mediaType !== 'movie') return [];
    return this.store.getMediaVersions(movie.id).filter(v => PlaybackTelemetry.compatibleEdition(movie, v, this.durationMs));
  }

  private switchEdition(id: string): void {
    // Recheck library visibility at the point of use, not just on opening the panel.
    const target = this.availableEditions().find(v => v.id === id);
    if (!target) {
      this.showBriefToast('当前版本已不可用');
      return;
    }
    this.replacePlaylistItem(target, Math.max(0, Math.round(this.positionMs)));
  }

  private openTools(tab: 'settings' | 'audio' | 'speed'): void {
    if (tab === 'settings') this.otherEditions = this.availableEditions();
    this.subtitlePage = 'none';
    this.trackFeedback = '';
    if (tab !== 'speed') this.reloadAudioChoices();
    this.drawerTab = tab;
  }

  private startMaskAdjust(): void {
    this.cancelActiveGestures();
    this.subtitlePage = 'none';
    this.subtitle.setMaskEnabled(true);
    this.showControls = false;
    this.maskAdjusting = true;
  }

  private finishMaskAdjust(): void {
    this.maskAdjusting = false;
    this.showControls = true;
    this.scheduleHideControls();
    this.subtitle.commitMask();
    this.showBriefToast('遮挡范围已保存');
  }

  private onMaskDrag(yTop: number, yBottom: number): void {
    this.subtitle.setMaskRange(yTop, yBottom);
  }

  private handleKeyEvent(event: KeyEvent): void {
    if (event.type !== KeyType.Down) return;
    if (this.castOpen) {
      if (event.keyCode === KeyCode.KEYCODE_ESCAPE) this.closeCastPanel();
      if (this.castReady && event.keyCode === KeyCode.KEYCODE_SPACE) this.togglePlayPause();
      return;
    }
    if (this.subtitlePage !== 'none') {
      if (event.keyCode === KeyCode.KEYCODE_ESCAPE || event.keyCode === KeyCode.KEYCODE_S) {
        this.closeSubtitleFlow();
      }
      return;
    }
    if (this.drawerTab !== 'none') {
      if (event.keyCode === KeyCode.KEYCODE_ESCAPE || event.keyCode === KeyCode.KEYCODE_A) this.closePanel();
      return;
    }
    this.wakeControls();
    const hasShift = event.getModifierKeyState ? event.getModifierKeyState(['Shift']) : false;

    switch (event.keyCode) {
      case KeyCode.KEYCODE_SPACE:
        this.togglePlayPause();
        break;
      case KeyCode.KEYCODE_DPAD_LEFT:
        this.seekTo(this.positionMs - (hasShift ? 30000 : 5000));
        this.showBriefToast(hasShift ? '快退 30 秒' : '快退 5 秒');
        break;
      case KeyCode.KEYCODE_DPAD_RIGHT:
        this.seekTo(this.positionMs + (hasShift ? 30000 : 5000));
        this.showBriefToast(hasShift ? '快进 30 秒' : '快进 5 秒');
        break;
      case KeyCode.KEYCODE_DPAD_UP:
        this.applyVolume(this.volume + 0.05);
        this.showBriefToast(`音量 ${Math.round(this.volume * 100)}%`);
        break;
      case KeyCode.KEYCODE_DPAD_DOWN:
        this.applyVolume(this.volume - 0.05);
        this.showBriefToast(`音量 ${Math.round(this.volume * 100)}%`);
        break;
      case KeyCode.KEYCODE_F:
        this.toggleFullscreen();
        break;
      case KeyCode.KEYCODE_ESCAPE:
        if (this.maskAdjusting) this.finishMaskAdjust();
        else if (this.isFullscreen) this.toggleFullscreen();
        else this.getUIContext().getRouter().back();
        break;
      case KeyCode.KEYCODE_LEFT_BRACKET: {
        const rates = AppConstants.PLAYBACK_RATES;
        const idx = rates.indexOf(this.playbackRate);
        if (idx > 0) this.setRate(rates[idx - 1]);
        else this.setRate(Math.max(0.5, this.playbackRate - 0.25));
        break;
      }
      case KeyCode.KEYCODE_RIGHT_BRACKET: {
        const rates = AppConstants.PLAYBACK_RATES;
        const idx = rates.indexOf(this.playbackRate);
        if (idx >= 0 && idx < rates.length - 1) this.setRate(rates[idx + 1]);
        else this.setRate(Math.min(3.0, this.playbackRate + 0.25));
        break;
      }
      case KeyCode.KEYCODE_S:
        this.toggleSubtitleCenter();
        break;
      case KeyCode.KEYCODE_A:
        this.openTools('settings');
        break;
      case KeyCode.KEYCODE_I:
        this.showStatsOsd = !this.showStatsOsd;
        break;
      case KeyCode.KEYCODE_M:
        this.muted = !this.muted;
        this.applyVolume(this.volume);
        this.showBriefToast(this.muted ? '已静音' : '已取消静音');
        break;
      default:
        break;
    }
  }

  private openSubtitleCenter(): void {
    this.drawerTab = 'none';
    if (this.engineMode === 'ffmpeg_sw') {
      this.reloadAudioChoices();
    } else {
      if (this.engineMode === 'unified_hw') this.refreshUnifiedTracks();
      else this.refreshNativeTracks();
    }
    this.subtitlePage = 'hub';
    this.showControls = false;
  }

  private closeSubtitleFlow(): void {
    this.subtitlePage = 'none';
    this.showControls = true;
    this.scheduleHideControls();
  }

  private toggleSubtitleCenter(): void {
    if (this.subtitlePage !== 'none') {
      this.closeSubtitleFlow();
    } else {
      this.openSubtitleCenter();
    }
  }

  onBackPress(): boolean {
    if (this.castOpen) { this.closeCastPanel(); return true; }
    if (this.maskAdjusting) {
      this.finishMaskAdjust();
      return true;
    }
    if (this.subtitlePage !== 'none') {
      this.closeSubtitleFlow();
      return true;
    }
    if (this.showQueue) {
      this.showQueue = false;
      return true;
    }
    if (this.drawerTab !== 'none') {
      this.closePanel();
      return true;
    }
    this.exitingPage = true;
    this.prepareExitWindowChrome();
    return false;
  }

  private getSurfaceWidth(): string {
    if (this.aspectMode === 'fill') return '100%';
    return '100%';
  }

  private getSurfaceAspect(): number | undefined {
    if (this.aspectMode === '16:9') return 16 / 9;
    if (this.aspectMode === '21:9') return 21 / 9;
    if (this.aspectMode === '4:3') return 4 / 3;
    if (this.aspectMode === 'fit' && this.videoWidth > 0 && this.videoHeight > 0) {
      return this.videoWidth / this.videoHeight;
    }
    return undefined;
  }

  @Builder
  skipRow(kind: string) {
    Row() {
      Text(kind === 'intro' ? '片头' : '片尾').fontSize(13).fontColor(Color.White)
      Blank()
      Row() {
        Text('−').fontSize(16).fontColor(Color.White)
      }
      .width(32)
      .height(30)
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#1B1E27')
      .borderRadius(8)
      .onClick(() => {
        if (kind === 'intro') {
          this.applySkip(Math.max(0, this.skipIntroSec - 15), this.skipOutroSec);
        } else {
          this.applySkip(this.skipIntroSec, Math.max(0, this.skipOutroSec - 15));
        }
      })
      Text(kind === 'intro'
        ? (this.skipIntroSec > 0 ? `${this.skipIntroSec}s` : '关闭')
        : (this.skipOutroSec > 0 ? `${this.skipOutroSec}s` : '关闭'))
        .fontSize(13)
        .fontColor((kind === 'intro' ? this.skipIntroSec : this.skipOutroSec) > 0 ? '#F3F4F6' : '#6B7280')
        .width(56)
        .textAlign(TextAlign.Center)
      Row() {
        SymbolGlyph($r('sys.symbol.plus')).fontSize(14).fontColor([Color.White])
      }
      .width(32)
      .height(30)
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#1B1E27')
      .borderRadius(8)
      .onClick(() => {
        if (kind === 'intro') {
          this.applySkip(Math.min(600, this.skipIntroSec + 15), this.skipOutroSec);
        } else {
          this.applySkip(this.skipIntroSec, Math.min(600, this.skipOutroSec + 15));
        }
      })
    }
    .width('100%')
    .height(40)
  }

  @Builder
  drawerChip(label: string, active: boolean, onTap: () => void) {
    Text(label)
      .layoutWeight(1)
      .height(36)
      .fontSize(12)
      .fontWeight(active ? FontWeight.Bold : FontWeight.Medium)
      .fontColor(active ? Color.White : '#9CA3AF')
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .padding({ left: 4, right: 4 })
      .borderRadius(8)
      .backgroundColor(active ? '#235BC4' : '#14161D')
      .border({ width: 0.7, color: active ? '#3B82F6' : '#1FFFFFFF' })
      .onClick(() => onTap())
  }

  /** 宽幅竖窗适用居中弹层，横屏工具栏由 sidePanel 单独布局。 */
  private wideSheet(): boolean {
    return this.viewportWidthVp >= 1000;
  }

  private modalSheetVisible(): boolean {
    return this.subtitlePage !== 'none' || this.drawerTab !== 'none';
  }

  private modalSheetHeight(): string {
    if (this.drawerTab === 'speed') return '44%';
    if (this.subtitlePage === 'hub') return '82%';
    if (this.subtitlePage !== 'none') return '92%';
    return '72%';
  }

  @Builder
  unifiedSheetBuilder() {
    if (this.drawerTab !== 'none') {
      this.playbackSheetBuilder()
    } else {
      this.subtitleSheetBuilder()
    }
  }

  @Builder
  audioChoices() {
    if (this.hasAudioChoices()) {
      Column({ space: 8 }) {
        Text('音轨选择').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        ForEach(this.tracks.filter(t => t.kind === 'audio'), (trk: PlayerTrackItem) => {
          Row() {
            Column({ space: 2 }) {
              Text(trk.label).fontSize(13).fontColor(Color.White)
              if (trk.details || trk.codec) {
                Text(`${trk.codec} ${trk.details}`).fontSize(11).fontColor('#ADB9C9')
              }
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            if (this.pendingAudio === trk.index) {
              LoadingProgress().width(18).height(18).color('#93C5FD')
            } else if (this.selectedAudioTrack === trk.index) {
              Text(this.engineMode === 'ffmpeg_sw' ? '已选中' : '已请求').fontSize(12).fontColor('#93C5FD')
            }
          }
          .width('100%')
          .padding(12)
          .borderRadius(10)
          .backgroundColor('#14161D')
          .onClick(() => {
            if (this.engineMode === 'ffmpeg_sw') {
              this.selectIjkAudioStream(trk.index);
              return;
            }
            const accepted = this.engineMode === 'unified_hw'
              ? this.unifiedPlayerId > 0 && prismNative.selectUnifiedTrack(this.unifiedPlayerId, trk.index)
              : this.nativePlayerId > 0 && prismNative.selectPlayerTrack(this.nativePlayerId, trk.index) === 0;
            if (!accepted) {
              this.trackFeedback = '音轨请求失败，已保留原选择';
              return;
            }
            this.selectedAudioTrack = trk.index;
            this.trackFeedback = `已请求音轨 · ${trk.label}`;
          })
        }, (trk: PlayerTrackItem) => `${trk.index}_${this.selectedAudioTrack === trk.index}_${this.pendingAudio === trk.index}`)
      }.width('100%').alignItems(HorizontalAlign.Start)
    } else if (this.drawerTab === 'audio' && this.probingTracks) {
      Text('正在读取音轨…').fontSize(14).fontColor('#B5C2D5')
    } else if (this.drawerTab === 'audio') {
      Column({ space: 10 }) {
        Text('暂未读取到可选音轨').fontSize(16).fontWeight(FontWeight.Medium).fontColor(Color.White)
        Text(this.engineMode === 'ffmpeg_sw'
          ? '当前使用 FFmpeg 软解，尚未获取可切换的音轨列表。可继续播放或重新读取。'
          : '当前播放方式尚未返回音轨列表。可在起播后重新读取。')
          .fontSize(14).lineHeight(21).fontColor('#B5C2D5')
        Button('重新读取音轨')
          .height(42).width('100%').fontSize(14).fontColor(Color.White)
          .backgroundColor('#235BC4').borderRadius(12)
          .onClick(() => {
            this.reloadAudioChoices();
            this.trackFeedback = this.probingTracks || this.hasAudioChoices() ? '' : '仍未读到可选音轨，当前播放保持不变';
          })
      }
      .width('100%').padding(16).alignItems(HorizontalAlign.Start)
      .backgroundColor('#1A202C').borderRadius(14)
    }
    if (this.trackFeedback) {
      Text(this.trackFeedback).fontSize(13).fontColor('#BFDBFE').width('100%')
    }
  }

  @Builder
  rateChoices() {
    Column({ space: 8 }) {
      Text('播放倍速').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
      Row({ space: 6 }) {
        ForEach(AppConstants.PLAYBACK_RATES.slice(0, 5), (r: number) => {
          this.drawerChip(`${r}x`, this.playbackRate === r, () => this.setRate(r))
        }, (r: number) => `${r}_${this.playbackRate === r}`)
      }.width('100%')
      Row({ space: 6 }) {
        ForEach(AppConstants.PLAYBACK_RATES.slice(5), (r: number) => {
          this.drawerChip(`${r}x`, this.playbackRate === r, () => this.setRate(r))
        }, (r: number) => `${r}_${this.playbackRate === r}`)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  playbackSheetBuilder() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        Text(this.drawerTab === 'audio' ? '音轨' : (this.drawerTab === 'speed' ? '倍速' : '播放设置'))
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
        Blank()
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(13)
            .fontColor(['#9CA3AF'])
        }
        .width(30)
        .height(30)
        .backgroundColor('#1B1E27')
        .accessibilityText('关闭播放设置')
        .onClick(() => this.closePanel())
      }
      .width('100%')

      Scroll() {
        Column({ space: 16 }) {
          if (this.drawerTab === 'speed') {
            this.rateChoices()
          } else if (this.drawerTab === 'audio') {
            this.audioChoices()
          } else {
            this.settingsContent()
          }
        }
        .width('100%')
      }.edgeEffect(EdgeEffect.Spring)
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 18, right: 18, top: 12, bottom: 24 })
    .backgroundColor('#FF12151E')
  }

  @Builder
  settingsContent() {
    if (this.otherEditions.length > 0) {
      Column({ space: 8 }) {
        Text('同片版本 · 从当前位置播放').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#C1D2E9')
        ForEach(this.otherEditions, (edition: MediaItem) => {
          PlayerDrawerChip({
            label: `切换到 ${edition.qualityTag || '其他版本'}${edition.fileSize > 0 ? ' · ' + Formatters.formatBytes(edition.fileSize) : ''}`,
            active: false,
            onTap: () => this.switchEdition(edition.id)
          })
        }, (edition: MediaItem) => edition.id)
      }.width('100%').alignItems(HorizontalAlign.Start)
    }
    Column({ space: 8 }) {
      Text('画面比例').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
      Row({ space: 6 }) {
        ForEach(['fit', 'fill', '16:9', '21:9', '4:3'] as AspectMode[], (m: AspectMode) => {
          this.drawerChip(
            m === 'fit' ? '适应' : (m === 'fill' ? '铺满' : m),
            this.aspectMode === m,
            () => { this.aspectMode = m; }
          )
        }, (m: AspectMode) => `${m}_${this.aspectMode === m}`)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    this.rateChoices()

    Column({ space: 8 }) {
      Text('跳过片头 / 片尾').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
      this.skipRow('intro')
      this.skipRow('outro')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Text('长按倍速').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
      Row({ space: 6 }) {
        PlayerDrawerChip({
          label: '2.0x',
          active: this.longPressBoostRate === 2.0,
          onTap: () => { this.longPressBoostRate = 2.0; }
        }).layoutWeight(1)
        PlayerDrawerChip({
          label: '3.0x',
          active: this.longPressBoostRate === 3.0,
          onTap: () => { this.longPressBoostRate = 3.0; }
        }).layoutWeight(1)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Text('画面变换').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        Blank()
        Text(`缩放 ${this.videoScale.toFixed(2)}x · 旋转 ${this.videoRotateDeg}°`)
          .fontSize(11)
          .fontColor('#6B7280')
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({
          label: `旋转 ${this.videoRotateDeg}°`,
          active: this.videoRotateDeg !== 0,
          onTap: () => { this.videoRotateDeg = nextVideoRotation(this.videoRotateDeg); }
        }).layoutWeight(1)
        PlayerDrawerChip({
          label: '水平镜像',
          active: this.videoMirrorH,
          onTap: () => { this.videoMirrorH = !this.videoMirrorH; }
        }).layoutWeight(1)
        PlayerDrawerChip({
          label: '重置缩放',
          active: Math.abs(this.videoScale - 1.0) > 0.02,
          onTap: () => {
            this.videoScale = 1.0;
            this.showBriefToast('画面缩放已重置 1.0x');
          }
        }).layoutWeight(1)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Text('音量增益').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        Blank()
        Text(`${this.volumeGainPct}%`)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.volumeGainPct > 100 ? '#3B82F6' : '#9CA3AF')
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({ label: '-10%', active: false, onTap: () => this.applyVolumeGain(this.volumeGainPct - 10) }).layoutWeight(1)
        PlayerDrawerChip({ label: '100%', active: this.volumeGainPct === 100, onTap: () => this.applyVolumeGain(100) }).layoutWeight(1)
        PlayerDrawerChip({ label: '150%', active: this.volumeGainPct === 150, onTap: () => this.applyVolumeGain(150) }).layoutWeight(1)
        PlayerDrawerChip({ label: '200%', active: this.volumeGainPct === 200, onTap: () => this.applyVolumeGain(200) }).layoutWeight(1)
        PlayerDrawerChip({ label: '+10%', active: false, onTap: () => this.applyVolumeGain(this.volumeGainPct + 10) }).layoutWeight(1)
      }.width('100%')
      Text(
        this.engineMode === 'unified_hw'
          ? '当前统一软解音频管线已实时应用软件增益（最高 200%）'
          : (this.engineMode === 'native_hw'
            ? '硬解路径受系统音量上限 100% 限制，超 100% 增益将在统一软解音频管线生效'
            : '当前 IJK 软解受系统音频输出上限 100% 限制，已记录增益参数')
      )
        .fontSize(11)
        .fontColor('#6B7280')
        .width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Text('音频延迟').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        Blank()
        Text(formatAudioDelayLabel(this.audioDelayMs))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.audioDelayMs !== 0 ? '#3B82F6' : '#9CA3AF')
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({ label: '-200ms', active: false, onTap: () => this.applyAudioDelay(this.audioDelayMs - 200) }).layoutWeight(1)
        PlayerDrawerChip({ label: '-50ms', active: false, onTap: () => this.applyAudioDelay(this.audioDelayMs - 50) }).layoutWeight(1)
        PlayerDrawerChip({ label: '归零', active: this.audioDelayMs === 0, onTap: () => this.applyAudioDelay(0) }).layoutWeight(1)
        PlayerDrawerChip({ label: '+50ms', active: false, onTap: () => this.applyAudioDelay(this.audioDelayMs + 50) }).layoutWeight(1)
        PlayerDrawerChip({ label: '+200ms', active: false, onTap: () => this.applyAudioDelay(this.audioDelayMs + 200) }).layoutWeight(1)
      }.width('100%')
      Text(
        this.engineMode === 'unified_hw'
          ? '当前统一管线已实时应用音频延迟补偿（-2000ms ~ +2000ms）'
          : (this.engineMode === 'native_hw'
            ? '系统硬件解码暂不支持实时音频延迟补偿，已保存参数待统一管线生效'
            : '当前 IJK 软解暂不支持实时音频延迟补偿，已保存参数待统一管线生效')
      )
        .fontSize(11)
        .fontColor('#6B7280')
        .width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Column({ space: 2 }) {
          Text('后台继续播放音频').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
          Text('切到后台或锁屏时保留音频与媒体控制中心')
            .fontSize(11)
            .fontColor('#6B7280')
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.backgroundAudioEnabled })
          .selectedColor('#3B82F6')
          .onChange((isOn: boolean) => {
            this.toggleBackgroundAudio(isOn);
          })
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Text('睡眠定时').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        Blank()
        if (this.sleepTimerMode === 'episode') {
          Text('本集播完后暂停').fontSize(11).fontColor('#3B82F6')
        } else if (this.sleepTimerMode !== 'off' && this.sleepTimerRemainSec > 0) {
          Text(`剩余 ${formatSleepTimerRemain(this.sleepTimerRemainSec)}`)
            .fontSize(11)
            .fontColor('#3B82F6')
        }
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({ label: '关闭', active: this.sleepTimerMode === 'off', onTap: () => this.setSleepTimer('off') }).layoutWeight(1)
        PlayerDrawerChip({ label: '15分', active: this.sleepTimerMode === '15m', onTap: () => this.setSleepTimer('15m') }).layoutWeight(1)
        PlayerDrawerChip({ label: '30分', active: this.sleepTimerMode === '30m', onTap: () => this.setSleepTimer('30m') }).layoutWeight(1)
        PlayerDrawerChip({ label: '60分', active: this.sleepTimerMode === '60m', onTap: () => this.setSleepTimer('60m') }).layoutWeight(1)
        PlayerDrawerChip({ label: '播完本集', active: this.sleepTimerMode === 'episode', onTap: () => this.setSleepTimer('episode') }).layoutWeight(1)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    Column({ space: 8 }) {
      Row() {
        Text('学习精听 · 复读与按句跳转').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        Blank()
        Text(
          `A ${this.abPointAMs >= 0 ? Formatters.formatDuration(this.abPointAMs) : '--:--'} · B ${this.abPointBMs >= 0 ? Formatters.formatDuration(this.abPointBMs) : '--:--'}`
        )
          .fontSize(11)
          .fontColor(this.abPointAMs >= 0 && this.abPointBMs > this.abPointAMs ? '#3B82F6' : '#6B7280')
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({ label: '上一句', active: false, onTap: () => this.jumpSubtitleSentence(-1) }).layoutWeight(1)
        PlayerDrawerChip({
          label: this.sentenceRepeatActive ? '停止单句' : '单句复读',
          active: this.sentenceRepeatActive,
          onTap: () => this.toggleSentenceRepeat()
        }).layoutWeight(1)
        PlayerDrawerChip({ label: '下一句', active: false, onTap: () => this.jumpSubtitleSentence(1) }).layoutWeight(1)
      }.width('100%')
      Row({ space: 6 }) {
        PlayerDrawerChip({ label: '设 A 点', active: this.abPointAMs >= 0, onTap: () => { this.sentenceRepeatActive = false; this.setAbPointA(); } }).layoutWeight(1)
        PlayerDrawerChip({ label: '设 B 点', active: this.abPointBMs > this.abPointAMs && this.abPointAMs >= 0, onTap: () => { this.sentenceRepeatActive = false; this.setAbPointB(); } }).layoutWeight(1)
        PlayerDrawerChip({ label: '清除', active: false, onTap: () => this.clearAbLoop() }).layoutWeight(1)
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)

    this.audioChoices()
    if (this.chapters.length > 0) {
      Column({ space: 8 }) {
        Text(`章节导航 (${this.chapters.length})`).fontSize(13).fontWeight(FontWeight.Medium).fontColor('#9CA3AF')
        ForEach(this.chapters, (ch: MediaChapter) => {
          Row({ space: 10 }) {
            Text(Formatters.formatDuration(ch.startMs))
              .fontSize(11)
              .fontColor('#60A5FA')
              .width(56)
            Text(ch.title || `章节 ${ch.index + 1}`)
              .fontSize(13)
              .fontColor(Color.White)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .padding(10)
          .borderRadius(10)
          .backgroundColor('#14161D')
          .onClick(() => {
            this.seekTo(ch.startMs);
            this.closePanel();
            this.showBriefToast(`跳转至 ${ch.title || `章节 ${ch.index + 1}`}`);
          })
        }, (ch: MediaChapter) => `ch_row_${ch.index}_${ch.startMs}`)
      }.width('100%').alignItems(HorizontalAlign.Start)
    }
  }

  @Builder
  subtitleSheetBuilder() {
    Column() {
      if (this.subtitlePage === 'hub') {
        SubtitleHubPage({
          onNavigate: (route: SubtitlePageRoute) => { this.subtitlePage = route; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'tracks') {
        SubtitleTracksPage({
          onSearch: () => { this.subtitlePage = 'online'; },
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'style') {
        SubtitleStylePage({
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'sync') {
        SubtitleSyncPage({
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'online') {
        SubtitleOnlinePage({
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'assist') {
        SubtitleAssistPage({
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow()
        })
      } else if (this.subtitlePage === 'mask') {
        SubtitleMaskPage({
          onBack: () => { this.subtitlePage = 'hub'; },
          onClose: () => this.closeSubtitleFlow(),
          onManualAdjust: () => this.startMaskAdjust()
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF0B0D12')
  }

  build() {
    Stack() {
      // Video Render Surface (Dual Engine)
      Column() {
        if (this.engineMode === 'native_hw' || this.engineMode === 'unified_hw') {
          XComponent({
            id: 'prism_video_surface',
            type: XComponentType.SURFACE,
            libraryname: 'prismplayer',
            controller: this.nativeController
          })
            .width(this.getSurfaceWidth())
            .aspectRatio(this.getSurfaceAspect())
            .constraintSize({ maxWidth: '100%', maxHeight: '100%' })
            .rotate({ angle: this.videoRotateDeg })
            .scale({ x: this.getVideoTransformScaleX(), y: this.getVideoTransformScaleY() })
            .onLoad(() => {
              this.nativeSurfaceReady = true;
              if (this.engineMode === 'unified_hw') {
                this.startUnifiedEngine();
              } else {
                this.startNativeEngine();
              }
            })
            .onDestroy(() => {
              this.nativeSurfaceReady = false;
            })
        } else {
          XComponent({
            id: 'ijk_video_surface',
            type: XComponentType.SURFACE,
            libraryname: 'ijkplayer_napi',
            controller: this.ijkController
          })
            .width(this.getSurfaceWidth())
            .aspectRatio(this.getSurfaceAspect())
            .constraintSize({ maxWidth: '100%', maxHeight: '100%' })
            .rotate({ angle: this.videoRotateDeg })
            .scale({ x: this.getVideoTransformScaleX(), y: this.getVideoTransformScaleY() })
            .onLoad((ctx?: object) => {
              if (ctx) {
                this.ijkContext = ctx;
                this.startIjkEngine();
              }
            })
            .onDestroy(() => {
              this.ijkContext = null;
            })
        }
      }
      .width('100%')
      .height('100%')
      .clip(true)
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#000000')

      if (this.waitingForIjkFrame && this.positionMs > 0) {
        Blank().width('100%').height('100%').backgroundColor(Color.Black).hitTestBehavior(HitTestMode.None)
      }

      // Burned-in Subtitle Occlusion Band (English-learning mask, above the video picture, below all overlays)
      if (this.subtitle.maskEnabled) {
        SubtitleMaskBand({
          peeking: this.maskPeeking,
          adjusting: this.maskAdjusting,
          yTop: this.subtitle.maskYTop,
          yBottom: this.subtitle.maskYBottom,
          picture: this.maskPictureRect(),
          onChange: (yTop: number, yBottom: number): void => {
            this.onMaskDrag(yTop, yBottom);
          }
        })
      }

      // Brightness Dimmer Layer (non-blocking visual dimming across phone / tablet / PC / emulator)
      if (this.screenBrightness < 0.99) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#000000')
          .opacity(Math.max(0, Math.min(0.75, 1 - this.screenBrightness)))
          .hitTestBehavior(HitTestMode.None)
      }

      // ASS / SRT / VTT Synchronized Subtitle Overlay + Bitmap Subtitles (PGS/VobSub)
      if (this.subtitle.enabled && !this.pipActive) {
        SubtitleOverlay({
          cues: this.activeCues,
          bitmapPixelMap: this.activeBitmapPixelMap,
          bitmapFrame: this.activeBitmapFrame,
          bottomInsetVp: this.subtitleBottomInset(),
          sideInsetVp: this.subtitleSideInset(),
          picture: this.maskPictureRect()
        })
      }

      // Touch & Mouse Gesture Layer (suppressed while adjusting the mask band so band drags win)
      if (!this.maskAdjusting) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .onTouch((ev: TouchEvent) => {
          if (ev.type === TouchType.Down && ev.touches.length > 0) {
            this.lastTouchX = ev.touches[0].x;
            this.lastTouchY = ev.touches[0].y;
          }
        })
        .onMouse(() => {
          this.wakeControls();
        })
        .gesture(
          GestureGroup(GestureMode.Exclusive,
            TapGesture({ count: 2 }).onAction(() => {
              if (this.screenLocked) return;
              if (Math.abs(this.videoScale - 1.0) > 0.02) {
                this.videoScale = 1.0;
                this.showBriefToast('画面缩放已重置 1.0x');
              } else {
                this.togglePlayPause();
              }
            }),
            LongPressGesture({ duration: 350, repeat: false })
              .onAction(() => {
                const inMask = isPointInMaskZone(
                  this.lastTouchY,
                  this.maskPictureRect(),
                  this.subtitle.maskYTop,
                  this.subtitle.maskYBottom
                );
                const action = resolveLongPressAction(
                  this.subtitle.maskEnabled,
                  this.maskAdjusting,
                  this.screenLocked,
                  inMask
                );
                if (action === 'peek_mask') {
                  this.maskPeeking = true;
                } else if (action === 'speed_boost') {
                  if (!this.longPressBoosting) {
                    this.rateBeforeLongPress = this.playbackRate;
                    this.longPressBoosting = true;
                    this.setRate(this.longPressBoostRate, true);
                  }
                }
              })
              .onActionEnd(() => {
                this.endLongPressInteractions();
              })
              .onActionCancel(() => {
                this.endLongPressInteractions();
              }),
            TapGesture({ count: 1 }).onAction(() => {
              if (this.drawerTab !== 'none') {
                // Drawer button taps pass through the transparent controls layer;
                // keep controls alive here and let the drawer scrim handle outside taps
                this.wakeControls();
                return;
              }
              this.showControls = !this.showControls;
              if (this.showControls) this.scheduleHideControls();
            }),
            PinchGesture({ fingers: 2 })
              .onActionStart(() => {
                if (this.screenLocked) return;
                this.pinchStartScale = this.videoScale;
              })
              .onActionUpdate((ev: GestureEvent) => {
                if (this.screenLocked) return;
                this.videoScale = clampVideoZoom(this.pinchStartScale * ev.scale);
                this.gestureKind = 'zoom';
                this.gestureLabel = `缩放 ${this.videoScale.toFixed(2)}x`;
                this.gestureSubLabel = '双指缩放 (双击恢复 1.0x)';
                this.gestureRatio = (this.videoScale - 0.5) / 2.5;
              })
              .onActionEnd(() => {
                if (this.gestureKind === 'zoom') {
                  this.gestureKind = 'none';
                }
              })
              .onActionCancel(() => {
                if (this.gestureKind === 'zoom') {
                  this.gestureKind = 'none';
                }
              }),
            PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
              .onActionStart(() => {
                if (this.screenLocked) return;
                this.panZone = 'seek';
                this.gestureStartPosMs = this.positionMs;
                this.isSeekingSlider = true;
              })
              .onActionUpdate((ev: GestureEvent) => {
                if (this.screenLocked || this.panZone !== 'seek') return;
                const safeDur = this.durationMs > 0 ? this.durationMs : 600000;
                const fullSwipeSpanMs = Math.min(180000, Math.max(60000, safeDur * 0.4));
                const deltaMs = (ev.offsetX / Math.max(240, this.viewportWidthVp)) * fullSwipeSpanMs;
                const preview = Math.max(0, Math.min(safeDur, this.gestureStartPosMs + deltaMs));
                const diffSec = Math.round((preview - this.gestureStartPosMs) / 1000);
                this.positionMs = preview;
                this.gestureKind = 'seek';
                this.gestureLabel = `${Formatters.formatDuration(preview)} / ${Formatters.formatDuration(this.durationMs)}`;
                this.gestureSubLabel = diffSec >= 0 ? `快进 +${diffSec}s` : `快退 ${diffSec}s`;
                this.gestureRatio = safeDur > 0 ? Math.max(0, Math.min(1, preview / safeDur)) : 0;
              })
              .onActionEnd(() => {
                if (this.panZone === 'seek') {
                  this.isSeekingSlider = false;
                  this.seekTo(this.positionMs);
                }
                this.panZone = 'none';
                this.gestureKind = 'none';
              })
              .onActionCancel(() => {
                this.isSeekingSlider = false;
                this.panZone = 'none';
                this.gestureKind = 'none';
              }),
            PanGesture({ direction: PanDirection.Vertical, distance: 12 })
              .onActionStart((ev: GestureEvent) => {
                if (this.screenLocked) return;
                const fallbackMid = (this.viewportWidthVp > 0 ? this.viewportWidthVp : 360) * 0.5;
                let x = fallbackMid;
                if (this.lastTouchX >= 0) {
                  x = this.lastTouchX;
                } else if (ev.fingerList.length > 0) {
                  x = ev.fingerList[0].localX;
                }
                this.panZone = x < fallbackMid ? 'bright' : 'vol';
                this.gestureStartBright = this.screenBrightness;
                this.gestureStartVol = this.volume;
              })
              .onActionUpdate((ev: GestureEvent) => {
                if (this.screenLocked) return;
                const spanY = Math.max(180, this.viewportHeightVp * 0.55);
                const delta = -ev.offsetY / spanY;
                if (this.panZone === 'bright') {
                  this.applyBrightness(this.gestureStartBright + delta);
                  this.gestureKind = 'bright';
                  this.gestureLabel = `亮度 ${Math.round(this.screenBrightness * 100)}%`;
                  this.gestureSubLabel = '左侧上下滑动调节明暗度';
                  this.gestureRatio = this.screenBrightness;
                } else if (this.panZone === 'vol') {
                  this.applyVolume(this.gestureStartVol + delta);
                  this.gestureKind = 'vol';
                  this.gestureLabel = `音量 ${Math.round(this.volume * 100)}%`;
                  this.gestureSubLabel = '右侧上下滑动调节音量';
                  this.gestureRatio = this.volume;
                }
              })
              .onActionEnd(() => {
                this.panZone = 'none';
                this.gestureKind = 'none';
              })
              .onActionCancel(() => {
                this.panZone = 'none';
                this.gestureKind = 'none';
              })
          )
        )
      }

      // Buffering Spinner
      if (this.isBuffering || this.waitingForIjkFrame) {
        Column({ space: 8 }) {
          LoadingProgress().width(42).height(42).color('#3B82F6')
          Text(this.waitingForIjkFrame ? (this.pauseAtFirstFrame ? '画面就绪后暂停' :
            (this.positionMs > 0 ? '正在定位播放位置…' : '正在准备画面…')) : '正在缓冲…')
            .fontSize(12)
            .fontColor(Color.White)
        }
        .padding(16)
        .borderRadius(12)
        .backgroundColor('#990A0B0F')
        .hitTestBehavior(HitTestMode.None)
      }

      // Friendly Playback Error Card
      if (this.errorBanner) {
        Column({ space: 14 }) {
          Row({ space: 10 }) {
            Column() {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle_fill'))
                .fontSize(20)
                .fontColor(['#F59E0B'])
            }
            .width(34)
            .height(34)
            .borderRadius(17)
            .backgroundColor('#24FBBF24')
            .justifyContent(FlexAlign.Center)

            Text('暂时无法播放此影片')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor('#F3F4F6')
          }.width('100%')

          Text(this.errorBanner)
            .fontSize(13)
            .lineHeight(20)
            .fontColor('#9CA3AF')
            .width('100%')

          Row({ space: 10 }) {
            Button(this.engineMode === 'native_hw' ? '切换兼容模式' : '再试一次')
              .type(ButtonType.Normal)
              .layoutWeight(1)
              .height(40)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor('#3B82F6')
              .borderRadius(10)
              .onClick(() => {
                if (this.engineMode === 'native_hw') {
                  this.switchEngine('ffmpeg_sw', '手动切换兼容模式');
                } else {
                  this.startIjkEngine();
                }
              })
            Button('返回')
              .type(ButtonType.Normal)
              .width(104)
              .height(40)
              .fontSize(14)
              .fontColor('#E5E7EB')
              .backgroundColor('#1B1E27')
              .borderRadius(10)
              .border({ width: 0.7, color: '#26FFFFFF' })
              .onClick(() => {
                this.exitingPage = true;
                this.prepareExitWindowChrome();
                this.getUIContext().getRouter().back();
              })
          }.width('100%')

          Button('复制诊断信息（便于向社群反馈）')
            .type(ButtonType.Normal)
            .width('100%')
            .height(36)
            .fontSize(12)
            .fontColor('#93C5FD')
            .backgroundColor('#1A3B82F6')
            .borderRadius(9)
            .onClick(() => this.copyErrorDiagnostics())
        }
        .width('86%')
        .constraintSize({ maxWidth: 380 })
        .padding(20)
        .borderRadius(18)
        .backgroundColor('#F2141824')
        .border({ width: 0.9, color: '#33FFFFFF' })
        .shadow({ radius: 28, color: '#CC000000', offsetX: 0, offsetY: 10 })
      }

      // Interactive Center Gesture Feedback HUD (Brightness / Volume / Seek / Zoom)
      if (this.gestureKind !== 'none') {
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            SymbolGlyph(
              this.gestureKind === 'bright'
                ? $r('sys.symbol.sun_max_fill')
                : (this.gestureKind === 'vol'
                  ? (this.volume <= 0.01 ? $r('sys.symbol.speaker_slash_fill') : $r('sys.symbol.speaker_wave_2_fill'))
                  : (this.gestureKind === 'zoom'
                    ? $r('sys.symbol.magnifyingglass')
                    : $r('sys.symbol.forward_end_fill')))
            )
              .fontSize(20)
              .fontColor([this.gestureKind === 'bright' ? '#D97706' : '#3B82F6'])

            Text(this.gestureLabel)
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(Color.White)
          }

          Row() {
            Row()
              .width(`${Math.round(Math.max(0, Math.min(1, this.gestureRatio)) * 100)}%`)
              .height(4)
              .backgroundColor(this.gestureKind === 'bright' ? '#D97706' : '#3B82F6')
              .borderRadius(2)
          }
          .width(176)
          .height(4)
          .backgroundColor('#38FFFFFF')
          .borderRadius(2)

          Text(this.gestureSubLabel)
            .fontSize(11)
            .fontColor('#9CA3AF')
        }
        .padding({ left: 18, right: 18, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor('#CC0E1119')
        .border({ width: 0.8, color: '#33FFFFFF' })
        .hitTestBehavior(HitTestMode.None)
      }

      // Long-Press Speed Boost Capsule
      if (this.longPressBoosting) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.forward_end_fill'))
            .fontSize(14)
            .fontColor(['#3B82F6'])
          Text(`${this.longPressBoostRate.toFixed(1)}x 倍速播放中`)
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        }
        .padding({ left: 14, right: 14, top: 7, bottom: 7 })
        .borderRadius(18)
        .backgroundColor('#CC0E1119')
        .border({ width: 0.8, color: '#4D3B82F6' })
        .position({ x: '50%', y: '7%' })
        .translate({ x: '-50%' })
        .hitTestBehavior(HitTestMode.None)
      }

      // Transient Toast / Gesture Preview
      if (this.toastText && this.gestureKind === 'none') {
        Text(this.toastText)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .borderRadius(20)
          .backgroundColor('#B3000000')
          .position({ x: '50%', y: '18%' })
          .translate({ x: '-50%' })
          .hitTestBehavior(HitTestMode.None)
      }

      // Technical Stats OSD (Press 'I' on PC or toggle in Settings drawer)
      if (this.showStatsOsd) {
        Column({ space: 4 }) {
          Text() {
            Span(`引擎：${this.engineMode === 'native_hw' ? 'OH_AVPlayer 硬件解码' : (this.engineMode === 'unified_hw' ? '统一管线 (dav1d/OHAudio)' : 'FFmpeg 软解 (@ohos/ijkplayer)')}`)
              .fontColor('#94A3B8')
            if (this.routeReason) {
              Span(` · ${this.routeReason}`).fontColor('#D97706')
            }
          }
          .fontSize(11).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.activeCodecMime) {
            Text(this.codecText())
              .fontSize(10).fontColor('#94A3B8').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(`分辨率：${this.videoWidth} × ${this.videoHeight} · 倍速：${this.playbackRate}x`)
            .fontSize(11).fontColor(Color.White)
          if (this.engineMode === 'ffmpeg_sw' && this.ijkFrameStats.length > 0) {
            Text(this.ijkFrameStats).fontSize(11).fontColor(Color.White)
            Text(this.ijkQueueStats).fontSize(11).fontColor('#BCD3EF')
          }
          if (this.contentMbps > 0) {
            Text(`${this.bufferState} · ${this.bufferFromProxy ? `缓存 ${this.bufferAheadText()}` : `可播 ${this.bufferAheadText()}/${this.bufferTargetSec().toFixed(0)}s`} · 上游/码率 ${this.prefetchMbps.toFixed(1)}/${this.contentMbps.toFixed(1)} Mbps`)
              .fontSize(11)
              .fontColor(this.bufferHealthColor())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.cacheBitmap.length > 0) {
            Row({ space: 1 }) {
              ForEach(this.cacheBitmap.split(''), (ch: string, idx: number) => {
                Row()
                  .width(4)
                  .height(8)
                  .backgroundColor(ch === '1' ? (idx === 0 ? '#3B82F6' : '#10B981') : '#EF4444')
              }, (ch: string, idx: number) => `${idx}:${ch}`)
            }
            .width('100%')
            .margin({ top: 2 })
            Text('代理缓存 48×1MB（蓝=当前已缓存，绿=有，红=缺）')
              .fontSize(10)
              .fontColor('#94A3B8')
              .maxLines(1)
          }
        }
        .width(340)
        .padding(12)
        .borderRadius(12)
        .backgroundColor('#E60A0B0F')
        .border({ width: 0.8, color: '#26FFFFFF' })
        .alignItems(HorizontalAlign.Start)
        .position({ left: 18, top: 108 })
      }

      // Player Controls Overlay（画中画期间由系统面板接管，主窗口不再绘制）
      if (!this.castOpen && this.showControls && !this.pipActive && !this.showQueue && !this.modalSheetVisible()) {
        Column() {
          // Top Bar
          Row({ space: 4 }) {
            if (!this.screenLocked) {
              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.ic_chevron_left'))
                  .width(16)
                  .height(16)
                  .fillColor(Color.White)
              }
              .width(42)
              .height(42)
              .backgroundColor(Color.Transparent)
              .accessibilityText('退出播放')
              .onClick(() => {
                this.exitingPage = true;
                this.prepareExitWindowChrome();
                this.getUIContext().getRouter().back();
              })

              Column({ space: 2 }) {
                Text(this.mediaItem ? this.mediaItem.title : '正在播放')
                  .fontSize(18)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (this.mediaItem && this.mediaItem.qualityTag) {
                  Text(`${this.mediaItem.qualityTag} · ${this.engineMode === 'native_hw' ? '硬解' : (this.engineMode === 'unified_hw' ? '统一管线' : 'FFmpeg')}` +
                    (this.playlistIndex() >= 0 && this.playlist.length > 1
                      ? ` · ${this.playlistIndex() + 1}/${this.playlist.length}`
                      : ''))
                    .fontSize(11)
                    .fontColor('#D3DCEB')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .onClick(() => {
                      if (this.playlist.length > 1) this.showQueue = true;
                    })
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.ic_video_cast')).width(21).height(21)
              }
              .width(42).height(42).backgroundColor(Color.Transparent)
              .accessibilityText('投屏到电视或投影仪')
              .onClick(() => this.showCastPanel())

              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(this.isFavorite ? $r('sys.symbol.heart_fill') : $r('sys.symbol.heart'))
                  .fontSize(18)
                  .fontColor([this.isFavorite ? '#EF4444' : Color.White])
              }
              .width(42)
              .height(42)
              .backgroundColor(Color.Transparent)
              .accessibilityText(this.isFavorite ? '取消收藏' : '收藏')
              .onClick(async () => {
                if (this.mediaItem) {
                  this.isFavorite = await this.store.toggleFavorite(this.mediaItem.id);
                  this.showBriefToast(this.isFavorite ? '已加入收藏' : '已取消收藏');
                }
              })

              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(this.screenLocked ? $r('sys.symbol.lock_fill') : $r('sys.symbol.lock_open_fill'))
                  .fontSize(18)
                  .fontColor([this.screenLocked ? '#D97706' : Color.White])
              }
              .width(42)
              .height(42)
              .backgroundColor(Color.Transparent)
              .accessibilityText('锁定画面')
              .onClick(() => {
                this.screenLocked = !this.screenLocked;
                if (this.screenLocked) {
                  this.cancelActiveGestures();
                }
                this.showBriefToast(this.screenLocked ? '已锁定触摸手势' : '已解锁');
              })

              Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.ellipsis_circle'))
                  .fontSize(17)
                  .fontColor([Color.White])
              }
              .width(42)
              .height(42)
              .backgroundColor(Color.Transparent)
              .accessibilityText('更多播放选项')
              .bindMenu([
                {
                  value: '画中画播放',
                  action: () => { this.enterPip(); }
                },
                {
                  value: this.playlist.length > 1
                    ? `播放队列 (${this.playlistIndex() + 1}/${this.playlist.length})`
                    : '播放队列',
                  action: () => { this.showQueue = this.playlist.length > 1; }
                },
                {
                  value: '分享这部片',
                  action: () => { this.shareCurrentItem(); }
                },
                {
                  value: this.showStatsOsd ? '隐藏技术参数面板' : '显示技术参数面板',
                  action: () => { this.showStatsOsd = !this.showStatsOsd; }
                },
                {
                  value: this.isFullscreen ? '退出全屏' : '切换全屏',
                  action: () => { this.toggleFullscreen(); }
                }
              ], playerMenuOptions())
            } else {
              Blank()
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.lock_fill'))
                  .fontSize(18)
                  .fontColor(['#D97706'])
              }
              .width(42)
              .height(42)
              .backgroundColor(Color.Transparent)
              .accessibilityText('解锁画面')
              .onClick(() => {
                this.screenLocked = false;
                this.showBriefToast('已解锁');
              })
            }
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10, bottom: 24 })
          .linearGradient({ angle: 180, colors: [['#CC000000', 0], ['#00000000', 1]] })

          Blank()

          // The scrub rail and actions share a measured gradient, without an opaque bounding box.
          if (!this.screenLocked) {
            Column({ space: 4 }) {
              if (this.showOutroSkip()) {
                Row() {
                  Blank()
                  Button('跳过片尾')
                    .height(32)
                    .fontSize(12)
                    .fontColor(Color.White)
                    .backgroundColor('#66191D2A')
                    .borderRadius(16)
                    .border({ width: 0.6, color: '#33FFFFFF' })
                    .onClick(() => this.seekTo(Math.max(0, this.durationMs - 400)))
                }
                .width('100%')
              }

              if (this.nextInPlaylist() !== null) {
                Row() {
                  Blank()
                  Row() {
                    Text(`${this.mediaItem?.mediaType === 'episode' ? '下一集' : '下一部'} · ${this.nextInPlaylist()!.title}`)
                      .fontSize(11)
                      .fontColor(Color.White)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .height(30)
                  .padding({ left: 12, right: 12 })
                  .borderRadius(15)
                  .backgroundColor('#66191D2A')
                  .border({ width: 0.6, color: '#33FFFFFF' })
                  .constraintSize({ maxWidth: '68%' })
                  .onClick(() => { this.playNextInPlaylist(); })
                }
                .width('100%')
              }

              if (this.isSeekingSlider && this.scrubThumbPixelMap !== null && this.scrubThumbTimeMs >= 0) {
                Column({ space: 4 }) {
                  Image(this.scrubThumbPixelMap)
                    .width(160)
                    .height(90)
                    .borderRadius(8)
                    .objectFit(ImageFit.Cover)
                    .border({ width: 1, color: '#4DFFFFFF' })
                  Text(Formatters.formatDuration(this.scrubThumbTimeMs))
                    .fontSize(11)
                    .fontColor(Color.White)
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                    .borderRadius(10)
                    .backgroundColor('#B3000000')
                }
                .width('100%')
                .alignItems(HorizontalAlign.Center)
                .hitTestBehavior(HitTestMode.None)
              }

              Row({ space: 6 }) {
                Text(Formatters.formatDuration(this.positionMs))
                  .fontSize(12)
                  .fontColor(Color.White)
                  .width(54)
                  .height(32)
                  .lineHeight(32)

                Stack({ alignContent: Alignment.Start }) {
                  // 三层进度：灰底 / 已缓存（白）/ 已播放（蓝），Slider 只负责拖动
                  Row().width('100%').height(4).borderRadius(3).backgroundColor('#33FFFFFF')
                  Row() {
                    Row().width(`${this.bufferStartPct()}%`).height(4)
                    Row().width(`${this.bufferedWidthPct()}%`).height(4).borderRadius(3).backgroundColor('#B3FFFFFF')
                    Blank()
                  }
                  .width('100%')
                  .height(4)

                  Row().width(`${this.playedPct()}%`).height(4).borderRadius(3).backgroundColor('#3B82F6')
                  // 章节刻度点
                  if (this.chapters.length > 0 && this.durationMs > 0) {
                    ForEach(this.chapters, (ch: MediaChapter) => {
                      if (ch.startMs > 0 && ch.startMs < this.durationMs) {
                        Row() {
                          Row().width(`${Math.min(99, Math.max(0, (ch.startMs / this.durationMs) * 100))}%`).height(1)
                          Row().width(2).height(8).borderRadius(1).backgroundColor('#FDE047')
                          Blank()
                        }
                        .width('100%')
                        .height(32)
                        .hitTestBehavior(HitTestMode.None)
                      }
                    }, (ch: MediaChapter) => `ch_mk_${ch.index}_${ch.startMs}`)
                  }
                  // 播放头与进度线都由 Stack 垂直居中。
                  Row() {
                    Row().width(`${this.playedPct()}%`).height(1)
                    Row()
                      .width(12)
                      .height(12)
                      .borderRadius(6)
                      .backgroundColor('#3B82F6')
                      .translate({ x: -6 })
                    Blank()
                  }
                  .width('100%')
                  .height(32)
                  .alignItems(VerticalAlign.Center)
                  Slider({
                    value: this.positionMs,
                    min: 0,
                    max: Math.max(1000, this.durationMs, this.positionMs),
                    step: 500
                  })
                    .width('100%')
                    .height(32)
                    .accessibilityText('播放进度')
                    .trackThickness(4)
                    .blockSize({ width: 12, height: 12 })
                    .selectedColor(Color.Transparent)
                    .trackColor(Color.Transparent)
                    .blockColor(Color.Transparent)
                    .onChange((val: number, mode: SliderChangeMode) => {
                      // A programmatic clamp before metadata arrives is not a user seek.
                      if (this.durationMs <= 0) return;
                      if (mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving) {
                        this.isSeekingSlider = true;
                        this.positionMs = val;
                        this.wakeControls();
                        this.requestScrubThumbnail(val);
                      } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                        this.isSeekingSlider = false;
                        this.clearScrubThumbnail();
                        this.seekTo(val);
                      }
                    })
                }
                .layoutWeight(1)
                .height(32)


                Text(Formatters.formatDuration(this.durationMs))
                  .fontSize(12)
                  .fontColor('#DDE4EF')
                  .width(54)
                  .height(32)
                  .lineHeight(32)
                  .textAlign(TextAlign.End)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Row({ space: this.viewportWidthVp >= 550 ? 10 : 2 }) {
                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph($r('sys.symbol.gobackward_15'))
                    .fontSize(21)
                    .fontColor([Color.White])
                }
                .width(42)
                .height(42)
                .backgroundColor(Color.Transparent)
                .accessibilityText('后退 15 秒')
                .onClick(() => this.seekTo(this.positionMs - 15000))

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph((this.waitingForIjkFrame ? !this.pauseAtFirstFrame : this.isPlaying) ? $r('sys.symbol.pause') : $r('sys.symbol.play_fill'))
                    .fontSize(20)
                    .fontColor([Color.White])
                }
                .width(44)
                .height(44)
                .backgroundColor('#2563EB')
                .accessibilityText((this.waitingForIjkFrame ? !this.pauseAtFirstFrame : this.isPlaying) ? '暂停' : '播放')
                .onClick(() => this.togglePlayPause())

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph($r('sys.symbol.goforward_15'))
                    .fontSize(21)
                    .fontColor([Color.White])
                }
                .width(42)
                .height(42)
                .backgroundColor(Color.Transparent)
                .accessibilityText('前进 15 秒')
                .onClick(() => this.seekTo(this.positionMs + 15000))

                Blank()
                if (this.playlist.length > 1 && this.viewportWidthVp >= 600) {
                  Button(this.mediaItem?.mediaType === 'episode' ? '选集' : '队列')
                    .height(42).padding({ left: 8, right: 8 }).fontSize(15)
                    .fontColor(Color.White).backgroundColor(Color.Transparent)
                    .onClick(() => { this.showQueue = true; })
                }
                if (this.viewportWidthVp >= 368) {
                  Button(`${this.playbackRate}×`)
                    .height(42).padding({ left: 6, right: 6 }).fontSize(15)
                    .fontColor(Color.White).backgroundColor(Color.Transparent)
                    .accessibilityText('倍速').onClick(() => this.openTools('speed'))
                }
                if (this.viewportWidthVp >= 530) {
                  Button('音轨')
                    .height(42).padding({ left: 8, right: 8 }).fontSize(15)
                    .fontColor(Color.White).backgroundColor(Color.Transparent)
                    .onClick(() => this.openTools('audio'))
                }

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph($r('sys.symbol.textformat_size_square_fill'))
                    .fontSize(21)
                    .fontColor([this.subtitlePage !== 'none' ? '#3B82F6' : Color.White])
                }
                .width(42)
                .height(42)
                .backgroundColor(Color.Transparent)
                .accessibilityText('字幕')
                .onClick(() => this.toggleSubtitleCenter())

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph($r('sys.symbol.slider_horizontal_2'))
                    .fontSize(21)
                    .fontColor([this.drawerTab === 'settings' ? '#3B82F6' : Color.White])
                }
                .width(42)
                .height(42)
                .backgroundColor(Color.Transparent)
                .accessibilityText('播放设置')
                .onClick(() => this.openTools('settings'))

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph(
                    this.isFullscreen
                      ? $r('sys.symbol.arrow_down_right_and_arrow_up_left')
                      : $r('sys.symbol.arrow_up_left_and_arrow_down_right')
                  )
                    .fontSize(21)
                    .fontColor([this.isFullscreen ? '#94A3B8' : Color.White])
                }
                .width(42)
                .height(42)
                .backgroundColor(Color.Transparent)
                .accessibilityText(this.isFullscreen ? '退出全屏' : '全屏')
                .onClick(() => this.toggleFullscreen())
              }
              .width('100%')
            }
            .width('100%')
            .padding({ left: this.viewportWidthVp < 340 ? 8 : 16, right: this.viewportWidthVp < 340 ? 8 : 16,
              top: 16, bottom: this.viewportHeightVp < 500 ? 8 : 14 })
            .linearGradient({ angle: 180, colors: [['#00000000', 0], ['#99030810', 0.32], ['#E0030810', 1]] })
            .onAreaChange((_old: Area, area: Area) => {
              if (Number(area.height) > 0) this.controlsHeightVp = Number(area.height);
            })
          }
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // 播放队列：电影列表播放的完整列表，点任意一条跳播
      if (this.showQueue && this.playlist.length > 1) {
        Column() {
          Column({ space: 10 }) {
            Row() {
              Text(this.mediaItem?.mediaType === 'episode' ? `选集 · ${this.playlist.length} 集` : `播放队列 · ${this.playlist.length} 部`)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor('#F3F4F6')
              Blank()
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.xmark')).fontSize(14).fontColor(['#C7CBD3'])
              }
              .width(30)
              .height(30)
              .backgroundColor('#1B1E27')
              .onClick(() => { this.showQueue = false; })
            }
            .width('100%')

            List({ space: 4 }) {
              ForEach(this.playlist, (it: MediaItem, idx: number) => {
                ListItem() {
                  Row({ space: 10 }) {
                    Text(`${idx + 1}`)
                      .fontSize(12)
                      .fontColor(idx === this.playlistIndex() ? '#93C5FD' : '#ADB9C9')
                      .width(22)
                    Column({ space: 2 }) {
                      Text(it.title)
                        .fontSize(13)
                        .fontColor('#F3F4F6')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(it.durationMs > 0 ? Formatters.formatDuration(it.durationMs) : (it.qualityTag || it.fileName))
                        .fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                        .fontColor('#ADB9C9')
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                    if (idx === this.playlistIndex()) {
                      SymbolGlyph($r('sys.symbol.play_fill')).fontSize(13).fontColor(['#60A5FA'])
                    }
                  }
                  .width('100%')
                  .height(52)
                  .padding({ left: 8, right: 10 })
                  .borderRadius(10)
                  .backgroundColor(idx === this.playlistIndex() ? '#1A3B82F6' : Color.Transparent)
                  .onClick(() => this.jumpToPlaylist(idx))
                }
              }, (it: MediaItem) => it.id)
            }
            .width('100%')
            .height(Math.min(this.playlist.length * 56, 320, Math.max(56, this.viewportHeightVp - 108)))
            .scrollBar(BarState.Off)
          }
          .width(this.sidePanel() ? this.sidePanelWidth() : '86%')
          .height(this.sidePanel() ? '100%' : 'auto')
          .constraintSize({ maxWidth: this.sidePanel() ? 436 : 380 })
          .padding(16)
          .borderRadius(this.sidePanel() ? 0 : 18)
          .backgroundColor('#FF12151E')
          .border({ width: 0.8, color: '#26FFFFFF' })
        }
        .width('100%')
        .height('100%')
        .alignItems(this.sidePanel() ? HorizontalAlign.End : HorizontalAlign.Center)
        .backgroundColor(this.sidePanel() ? '#18000000' : '#B3000000')
        .justifyContent(FlexAlign.Center)
        .onClick(() => { this.showQueue = false; })
      }

      // Floating done chip while adjusting the burned-subtitle mask band
      if (this.maskAdjusting) {
        Row({ space: 12 }) {
          Text('拖动黑条上下边缘调整遮挡范围')
            .fontSize(13)
            .fontColor(Color.White)
          Button('完成')
            .height(32)
            .padding({ left: 18, right: 18 })
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor('#3B82F6')
            .borderRadius(16)
            .onClick(() => this.finishMaskAdjust())
        }
        .padding({ left: 16, right: 8, top: 7, bottom: 7 })
        .borderRadius(24)
        .backgroundColor('#B3000000')
        .border({ width: 0.8, color: '#33FFFFFF' })
        .position({ x: '50%', y: '9%' })
        .translate({ x: '-50%' })
      }

      if (this.castOpen) {
        this.castOverlay()
      }

      if (this.sidePanel() && this.modalSheetVisible()) {
        Row() {
          Column().layoutWeight(1).height('100%').backgroundColor('#18000000')
            .onClick(() => this.closePanel())
          Column() {
            this.unifiedSheetBuilder()
          }
          .width(this.sidePanelWidth()).height('100%')
        }
        .width('100%').height('100%')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
    .focusable(true)
    .defaultFocus(true)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      const w = Number(newVal.width);
      const h = Number(newVal.height);
      if (w > 0) this.viewportWidthVp = w;
      if (h > 0) this.viewportHeightVp = h;
    })
    .onKeyEvent((ev: KeyEvent) => this.handleKeyEvent(ev))
    .bindSheet(!this.sidePanel() && this.modalSheetVisible(), this.unifiedSheetBuilder(), {
      height: this.wideSheet() && this.drawerTab === 'settings'
        ? Math.min(520, Math.max(320, this.viewportHeightVp - 120))
        : this.modalSheetHeight(),
      dragBar: false,
      // 播放页抽屉里的字幕子页各自带返回/关闭，系统 X 会重复，统一由内容自绘
      showClose: false,
      preferType: this.wideSheet() ? SheetType.CENTER : SheetType.BOTTOM,
      width: this.wideSheet() ? 680 : undefined,
      backgroundColor: '#FF12151E',
      onDisappear: () => {
        if (!this.sidePanel()) this.closePanel();
      }
    })
  }
}
