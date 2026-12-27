export interface NativeTrackInfo {
  index: number;
  trackType: number; // 0: audio, 1: video, 2: subtitle
  mimeType: string;
  language: string;
  title: string;
  sampleRate: number;
  channels: number;
  width: number;
  height: number;
  frameRate?: number;
}

export interface NativePlayerEvent {
  type: 'state' | 'position' | 'duration' | 'resolution' | 'buffering' | 'eos' | 'seekDone' | 'rateDone' | 'tracksReady' | 'error';
  state?: number;
  positionMs?: number;
  durationMs?: number;
  width?: number;
  height?: number;
  bufferingType?: number;
  bufferingValue?: number;
  rate?: number;
  errorCode?: number;
  errorMsg?: string;
}

export interface ProxyStreamConfig {
  url: string;
  authHeader?: string;
  userAgent?: string;
  referer?: string;
  allowInsecureTls?: boolean;
  cacheAlist302?: boolean;
  smbHost?: string;
  smbPort?: number;
  smbShare?: string;
  smbPath?: string;
  smbUser?: string;
  smbPass?: string;
}

export interface SmbNativeConfig {
  host: string;
  port?: number;
  share: string;
  domain?: string;
  username?: string;
  password?: string;
}

export interface SmbNativeEntry {
  name: string;
  path: string;
  isDirectory: boolean;
  size: number;
  lastModifiedMs: number;
}

export interface SmbNativeTestResult {
  ok: boolean;
  latencyMs: number;
  entryCount: number;
  message: string;
}

export interface SmbNativeListResult {
  ok: boolean;
  error: string;
  entries: SmbNativeEntry[];
}

export interface ProxyStreamStats {
  bytesServed: number;
  cacheHits: number;
  cacheMisses: number;
  cachedBytes: number;
  totalSize: number;
  lastReadPos: number;
  /** 当前播放读点前方连续可播的缓存字节数（进度条缓冲段用） */
  bufferedAheadBytes: number;
  bufferedStartBytes: number;
  bufferedEndBytes: number;
  /** 上游实际拉取字节（含预取），与 bytesServed 的播放消费分开统计 */
  upstreamBytes: number;
  diskBytes: number;
  diskCacheBytes: number;
  resolvedUrl: string;
}

export interface LocalMediaMeta {
  durationMs: number;
  width: number;
  height: number;
  title: string;
  mimeType: string;
  /** 音频内嵌歌手标签；无标签时为空串 */
  artist: string;
  /** 音频内嵌专辑标签；无标签时为空串 */
  album: string;
}

export const startStreamProxy: (cacheBudgetMb: number, diskDir?: string, diskBudgetMb?: number) => number;
export const stopStreamProxy: () => void;
export const clearProxyDiskCache: () => void;
export const registerProxyStream: (streamId: string, config: ProxyStreamConfig) => string;
export const castRelay: (action: string, streamId: string, address?: string) => string;
export const unregisterProxyStream: (streamId: string) => void;
export const resetProxyConnections: (streamId?: string) => void;
export const getProxyStats: (streamId: string, fromByte?: number) => ProxyStreamStats;
export const getProxyCacheBitmap: (streamId: string, startBlock: number, count: number) => string;

export const setHttpsFetchHandler: (
  handler: (reqId: number, url: string, authHeader: string, rangeStart: number, rangeEnd: number, allowInsecure: boolean) => void
) => void;
export const resolveHttpsChunk: (
  reqId: number,
  statusCode: number,
  totalSize: number,
  contentType: string,
  redirectUrl: string,
  data: ArrayBuffer
) => void;

export const createPlayer: () => number;
export const destroyPlayer: (playerId: number) => void;
export const bindSurface: (playerId: number, surfaceId: string) => boolean;
export const setUrlSource: (playerId: number, url: string) => number;
export const setFdSource: (playerId: number, fd: number, offset: number, size: number) => number;
export const preparePlayer: (playerId: number) => number;
export const playPlayer: (playerId: number) => number;
export const pausePlayer: (playerId: number) => number;
export const stopPlayer: (playerId: number) => number;
export const resetPlayer: (playerId: number) => number;
export const seekPlayer: (playerId: number, positionMs: number, mode: number) => number;
export const setPlayerRate: (playerId: number, rate: number) => number;
export const setPlayerVolume: (playerId: number, volume: number) => number;
export const selectPlayerTrack: (playerId: number, trackIndex: number) => number;
export const deselectPlayerTrack: (playerId: number, trackIndex: number) => number;
export const getPlayerTracks: (playerId: number) => NativeTrackInfo[];
export const setPlayerEventCallback: (playerId: number, callback: (event: NativePlayerEvent) => void) => void;

export const probeLocalMedia: (fd: number, offset: number, size: number) => LocalMediaMeta;

/** 通过已打开的目录 fd 列举文件名；非目录/无法枚举时返回 null。 */
export const listDirectoryFd: (fd: number) => string[] | null;

/** 查询本机是否有该 mime 的硬件视频解码器；supported=false 时应降级软解。 */
export const queryVideoDecoderCapability: (mime: string) => VideoDecoderCapability;

export interface VideoDecoderCapability {
  supported: boolean;
  name: string;
}

export const smbTestConnection: (config: SmbNativeConfig, initialPath?: string) => Promise<SmbNativeTestResult>;
export const smbListDirectory: (config: SmbNativeConfig, dirPath: string) => Promise<SmbNativeListResult>;
export const smbReadTextFile: (config: SmbNativeConfig, filePath: string, maxBytes?: number) => Promise<string>;
export const smbReadFileBytes: (config: SmbNativeConfig, filePath: string, maxBytes?: number) => Promise<ArrayBuffer>;

export interface RarExtractResult {
  ok: boolean;
  error: string;
  names: string[];
}
export const rarExtractTo: (archivePath: string, destDir: string) => Promise<RarExtractResult>;

export interface MediaChapter {
  index: number;
  startMs: number;
  endMs: number;
  title: string;
}

export interface ScrubThumbnail {
  ok: boolean;
  width: number;
  height: number;
  rgba: ArrayBuffer;
}

export interface BitmapSubtitleFrame {
  startMs: number;
  endMs: number;
  x: number;
  y: number;
  width: number;
  height: number;
  canvasWidth: number;
  canvasHeight: number;
  rgba: ArrayBuffer;
}

export interface MediaProbeResult {
  chapters: MediaChapter[];
  tracks: NativeTrackInfo[];
}
export const probeMediaFromUrl: (url: string) => Promise<MediaProbeResult>;
export const probeMediaFromFd: (fd: number, offset: number, size: number) => Promise<MediaProbeResult>;

export const probeChaptersFromUrl: (url: string) => Promise<MediaChapter[]>;
export const probeChaptersFromFd: (fd: number, offset: number, size: number) => Promise<MediaChapter[]>;
export const extractThumbnailFromFd: (
  fd: number,
  offset: number,
  size: number,
  timeMs: number,
  maxWidth?: number
) => Promise<ScrubThumbnail>;
export const extractThumbnailFromProxy: (
  streamId: string,
  url: string,
  timeMs: number,
  maxWidth?: number
) => Promise<ScrubThumbnail>;

export const openBitmapSubtitleSessionAsync: (urlOrFd: string | number, offset: number, size: number, streamIndex: number) => Promise<number>;
export const openBitmapSubtitleSession: (
  urlOrFd: string | number,
  offset?: number,
  size?: number,
  streamIndex?: number
) => number;
export const seekBitmapSubtitleSession: (sessionId: number, positionMs: number) => void;
export const pollBitmapSubtitleFrame: (sessionId: number, positionMs: number) => BitmapSubtitleFrame | null;
export const closeBitmapSubtitleSession: (sessionId: number) => void;

export interface UnifiedPlayerEvent {
  type: 'state' | 'position' | 'duration' | 'resolution' | 'buffering' | 'eos' | 'seekDone' | 'tracksReady' | 'decoderMode' | 'error';
  state?: number;
  positionMs?: number;
  durationMs?: number;
  width?: number;
  height?: number;
  errorCode?: number;
  errorMsg?: string;
  decoderMode?: 'hw' | 'sw';
}

export const createUnifiedPlayer: () => number;
export const destroyUnifiedPlayer: (playerId: number) => void;
export const bindUnifiedSurface: (playerId: number, surfaceId: string) => boolean;
export const setUnifiedUrlSource: (playerId: number, url: string, headersJson?: string) => boolean;
export const setUnifiedFdSource: (playerId: number, fd: number, offset: number, size: number) => boolean;
export const prepareUnifiedPlayer: (playerId: number) => boolean;
export const playUnifiedPlayer: (playerId: number) => boolean;
export const pauseUnifiedPlayer: (playerId: number) => boolean;
export const stopUnifiedPlayer: (playerId: number) => boolean;
export const seekUnifiedPlayer: (playerId: number, positionMs: number) => boolean;
export const setUnifiedRate: (playerId: number, rate: number) => boolean;
export const setUnifiedVolume: (playerId: number, volume: number) => boolean;
export const setUnifiedVolumeGain: (playerId: number, gainPct: number) => boolean;
export const setUnifiedAudioDelay: (playerId: number, delayMs: number) => boolean;
export const getUnifiedTracks: (playerId: number) => NativeTrackInfo[];
export const selectUnifiedTrack: (playerId: number, trackIndex: number) => boolean;
export const setUnifiedEventCallback: (playerId: number, callback: (event: UnifiedPlayerEvent) => void) => void;

export interface WifiTransferStatus {
  running: boolean;
  port: number;
  revision: number;
  uploadedCount: number;
  activeFile: string;
  activeReceivedBytes: number;
  activeTotalBytes: number;
  lastCompletedFile: string;
}

export const startWifiTransferServer: (uploadDir: string, preferredPort?: number) => number;
export const stopWifiTransferServer: () => void;
export const getWifiTransferStatus: () => WifiTransferStatus;
