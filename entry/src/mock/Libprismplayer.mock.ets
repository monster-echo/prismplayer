import {
  BitmapSubtitleFrame,
  LocalMediaMeta,
  MediaChapter,
  MediaProbeResult,
  NativePlayerEvent,
  NativeTrackInfo,
  ProxyStreamConfig,
  ProxyStreamStats,
  RarExtractResult,
  ScrubThumbnail,
  SmbNativeConfig,
  SmbNativeListResult,
  SmbNativeTestResult,
  VideoDecoderCapability,
  WifiTransferStatus
} from '../main/cpp/types/libprismplayer/Index';

export function startStreamProxy(_cacheBudgetMb: number, _diskDir?: string, _diskBudgetMb?: number): number {
  return 0;
}

export function stopStreamProxy(): void {}

export function clearProxyDiskCache(): void {}

export function registerProxyStream(_streamId: string, config: ProxyStreamConfig): string {
  return config.url;
}

export function castRelay(_action: string, _id: string, _address?: string): string { return ''; }
export function unregisterProxyStream(_streamId: string): void {}

export function resetProxyConnections(_streamId?: string): void {}

export function getProxyStats(_streamId: string, _fromByte?: number): ProxyStreamStats {
  return {
    bytesServed: 0,
    cacheHits: 0,
    cacheMisses: 0,
    cachedBytes: 0,
    totalSize: 0,
    lastReadPos: 0,
    bufferedAheadBytes: 0,
    bufferedStartBytes: 0,
    bufferedEndBytes: 0,
    upstreamBytes: 0,
    diskBytes: 0,
    diskCacheBytes: 0,
    resolvedUrl: ''
  };
}

export function getProxyCacheBitmap(_streamId: string, _startBlock: number, count: number): string {
  if (count <= 0) {
    return '';
  }
  return '0'.repeat(Math.min(count, 256));
}

export function setHttpsFetchHandler(
  _handler: (reqId: number, url: string, authHeader: string, rangeStart: number, rangeEnd: number, allowInsecure: boolean) => void
): void {}

export function resolveHttpsChunk(
  _reqId: number,
  _statusCode: number,
  _totalSize: number,
  _contentType: string,
  _redirectUrl: string,
  _data: ArrayBuffer
): void {}

export function createPlayer(): number {
  return 1;
}

export function destroyPlayer(_playerId: number): void {}

export function bindSurface(_playerId: number, _surfaceId: string): boolean {
  return true;
}

export function setUrlSource(_playerId: number, _url: string): number {
  return 0;
}

export function setFdSource(_playerId: number, _fd: number, _offset: number, _size: number): number {
  return 0;
}

export function preparePlayer(_playerId: number): number {
  return 0;
}

export function playPlayer(_playerId: number): number {
  return 0;
}

export function pausePlayer(_playerId: number): number {
  return 0;
}

export function stopPlayer(_playerId: number): number {
  return 0;
}

export function resetPlayer(_playerId: number): number {
  return 0;
}

export function seekPlayer(_playerId: number, _positionMs: number, _mode: number): number {
  return 0;
}

export function setPlayerRate(_playerId: number, _rate: number): number {
  return 0;
}

export function setPlayerVolume(_playerId: number, _volume: number): number {
  return 0;
}

export function selectPlayerTrack(_playerId: number, _trackIndex: number): number {
  return 0;
}

export function deselectPlayerTrack(_playerId: number, _trackIndex: number): number {
  return 0;
}

export function getPlayerTracks(_playerId: number): NativeTrackInfo[] {
  return [];
}

export function setPlayerEventCallback(_playerId: number, _callback: (event: NativePlayerEvent) => void): void {}

export function probeLocalMedia(_fd: number, _offset: number, _size: number): LocalMediaMeta {
  return {
    durationMs: 0,
    width: 0,
    height: 0,
    title: '',
    mimeType: '',
    artist: '',
    album: ''
  };
}

export function listDirectoryFd(_fd: number): string[] | null {
  return null;
}

export function queryVideoDecoderCapability(_mime: string): VideoDecoderCapability {
  return {
    supported: true,
    name: 'mock.decoder'
  };
}

export async function smbTestConnection(_config: SmbNativeConfig, _initialPath?: string): Promise<SmbNativeTestResult> {
  return {
    ok: false,
    latencyMs: 0,
    entryCount: 0,
    message: 'mock'
  };
}

export async function smbListDirectory(_config: SmbNativeConfig, _dirPath: string): Promise<SmbNativeListResult> {
  return {
    ok: false,
    error: 'mock',
    entries: []
  };
}

export async function smbReadTextFile(_config: SmbNativeConfig, _filePath: string, _maxBytes?: number): Promise<string> {
  return '';
}

export async function smbReadFileBytes(
  _config: SmbNativeConfig,
  _filePath: string,
  _maxBytes?: number
): Promise<ArrayBuffer> {
  return new ArrayBuffer(0);
}

export async function rarExtractTo(_archivePath: string, _destDir: string): Promise<RarExtractResult> {
  return {
    ok: false,
    error: 'mock',
    names: []
  };
}

export async function probeMediaFromUrl(url: string): Promise<MediaProbeResult> {
  return { chapters: await probeChaptersFromUrl(url), tracks: [] };
}

export async function probeMediaFromFd(fd: number, offset: number, size: number): Promise<MediaProbeResult> {
  return { chapters: await probeChaptersFromFd(fd, offset, size), tracks: [] };
}

export async function probeChaptersFromUrl(_url: string): Promise<MediaChapter[]> {
  return [];
}

export async function probeChaptersFromFd(_fd: number, _offset: number, _size: number): Promise<MediaChapter[]> {
  return [];
}

export async function extractThumbnailFromFd(
  _fd: number,
  _offset: number,
  _size: number,
  _timeMs: number,
  _maxWidth?: number
): Promise<ScrubThumbnail> {
  return {
    ok: false,
    width: 0,
    height: 0,
    rgba: new ArrayBuffer(0)
  };
}

export async function extractThumbnailFromProxy(
  _streamId: string,
  _url: string,
  _timeMs: number,
  _maxWidth?: number
): Promise<ScrubThumbnail> {
  return {
    ok: false,
    width: 0,
    height: 0,
    rgba: new ArrayBuffer(0)
  };
}

export async function openBitmapSubtitleSessionAsync(_src: string | number, _offset: number,
  _size: number, _index: number): Promise<number> { return -1; }

export function openBitmapSubtitleSession(
  _urlOrFd: string | number,
  _offset?: number,
  _size?: number,
  _streamIndex?: number
): number {
  return -1;
}

export function seekBitmapSubtitleSession(_sessionId: number, _positionMs: number): void {}

export function pollBitmapSubtitleFrame(_sessionId: number, _positionMs: number): BitmapSubtitleFrame | null {
  return null;
}

export function closeBitmapSubtitleSession(_sessionId: number): void {}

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

interface MockUnifiedState {
  surfaceId: string;
  url: string;
  fd: number;
  prepared: boolean;
  playing: boolean;
  positionMs: number;
  rate: number;
  volume: number;
  gainPct: number;
  delayMs: number;
  callback?: (event: UnifiedPlayerEvent) => void;
}

let nextMockUnifiedId = 1000;
const mockUnifiedPlayers: Map<number, MockUnifiedState> = new Map<number, MockUnifiedState>();

export function createUnifiedPlayer(): number {
  const id = nextMockUnifiedId++;
  mockUnifiedPlayers.set(id, {
    surfaceId: '',
    url: '',
    fd: -1,
    prepared: false,
    playing: false,
    positionMs: 0,
    rate: 1.0,
    volume: 1.0,
    gainPct: 100,
    delayMs: 0
  });
  return id;
}

export function destroyUnifiedPlayer(playerId: number): void {
  mockUnifiedPlayers.delete(playerId);
}

export function bindUnifiedSurface(playerId: number, surfaceId: string): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st || !surfaceId) return false;
  st.surfaceId = surfaceId;
  return true;
}

export function setUnifiedUrlSource(playerId: number, url: string, _headersJson?: string): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st || !url) return false;
  st.url = url;
  st.fd = -1;
  return true;
}

export function setUnifiedFdSource(playerId: number, fd: number, _offset: number, _size: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st || fd < 0) return false;
  st.fd = fd;
  st.url = '';
  return true;
}

export function prepareUnifiedPlayer(playerId: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.prepared = true;
  return true;
}

export function playUnifiedPlayer(playerId: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.playing = true;
  return true;
}

export function pauseUnifiedPlayer(playerId: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.playing = false;
  return true;
}

export function stopUnifiedPlayer(playerId: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.playing = false;
  st.prepared = false;
  return true;
}

export function seekUnifiedPlayer(playerId: number, positionMs: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.positionMs = Math.max(0, Math.round(positionMs));
  return true;
}

export function setUnifiedRate(playerId: number, rate: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.rate = Math.max(0.5, Math.min(3.0, rate));
  return true;
}

export function setUnifiedVolume(playerId: number, volume: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.volume = Math.max(0, Math.min(1, volume));
  return true;
}

export function setUnifiedVolumeGain(playerId: number, gainPct: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.gainPct = Math.max(0, Math.min(200, Math.round(gainPct)));
  return true;
}

export function setUnifiedAudioDelay(playerId: number, delayMs: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return false;
  st.delayMs = Math.max(-2000, Math.min(2000, Math.round(delayMs)));
  return true;
}

export function getUnifiedTracks(playerId: number): NativeTrackInfo[] {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st) return [];
  return [];
}

export function selectUnifiedTrack(playerId: number, trackIndex: number): boolean {
  const st = mockUnifiedPlayers.get(playerId);
  if (!st || trackIndex < 0) return false;
  const tracks = getUnifiedTracks(playerId);
  return tracks.some((t: NativeTrackInfo) => t.index === trackIndex);
}

export function setUnifiedEventCallback(playerId: number, callback: (event: UnifiedPlayerEvent) => void): void {
  const st = mockUnifiedPlayers.get(playerId);
  if (st) {
    st.callback = callback;
  }
}

export function startWifiTransferServer(_uploadDir: string, preferredPort?: number): number {
  return preferredPort || 8088;
}

export function stopWifiTransferServer(): void {}

export function getWifiTransferStatus(): WifiTransferStatus {
  return {
    running: false,
    port: 0,
    revision: 0,
    uploadedCount: 0,
    activeFile: '',
    activeReceivedBytes: 0,
    activeTotalBytes: 0,
    lastCompletedFile: ''
  };
}

class MockPrismPlayerModule {
  startStreamProxy = startStreamProxy;
  stopStreamProxy = stopStreamProxy;
  clearProxyDiskCache = clearProxyDiskCache;
  registerProxyStream = registerProxyStream;
  castRelay = castRelay;
  unregisterProxyStream = unregisterProxyStream;
  resetProxyConnections = resetProxyConnections;
  getProxyStats = getProxyStats;
  getProxyCacheBitmap = getProxyCacheBitmap;
  setHttpsFetchHandler = setHttpsFetchHandler;
  resolveHttpsChunk = resolveHttpsChunk;
  createPlayer = createPlayer;
  destroyPlayer = destroyPlayer;
  bindSurface = bindSurface;
  setUrlSource = setUrlSource;
  setFdSource = setFdSource;
  preparePlayer = preparePlayer;
  playPlayer = playPlayer;
  pausePlayer = pausePlayer;
  stopPlayer = stopPlayer;
  resetPlayer = resetPlayer;
  seekPlayer = seekPlayer;
  setPlayerRate = setPlayerRate;
  setPlayerVolume = setPlayerVolume;
  selectPlayerTrack = selectPlayerTrack;
  deselectPlayerTrack = deselectPlayerTrack;
  getPlayerTracks = getPlayerTracks;
  setPlayerEventCallback = setPlayerEventCallback;
  probeLocalMedia = probeLocalMedia;
  listDirectoryFd = listDirectoryFd;
  queryVideoDecoderCapability = queryVideoDecoderCapability;
  smbTestConnection = smbTestConnection;
  smbListDirectory = smbListDirectory;
  smbReadTextFile = smbReadTextFile;
  smbReadFileBytes = smbReadFileBytes;
  rarExtractTo = rarExtractTo;
  probeMediaFromUrl = probeMediaFromUrl;
  probeMediaFromFd = probeMediaFromFd;
  probeChaptersFromUrl = probeChaptersFromUrl;
  probeChaptersFromFd = probeChaptersFromFd;
  extractThumbnailFromFd = extractThumbnailFromFd;
  extractThumbnailFromProxy = extractThumbnailFromProxy;
  openBitmapSubtitleSessionAsync = openBitmapSubtitleSessionAsync;
  openBitmapSubtitleSession = openBitmapSubtitleSession;
  seekBitmapSubtitleSession = seekBitmapSubtitleSession;
  pollBitmapSubtitleFrame = pollBitmapSubtitleFrame;
  closeBitmapSubtitleSession = closeBitmapSubtitleSession;
  createUnifiedPlayer = createUnifiedPlayer;
  destroyUnifiedPlayer = destroyUnifiedPlayer;
  bindUnifiedSurface = bindUnifiedSurface;
  setUnifiedUrlSource = setUnifiedUrlSource;
  setUnifiedFdSource = setUnifiedFdSource;
  prepareUnifiedPlayer = prepareUnifiedPlayer;
  playUnifiedPlayer = playUnifiedPlayer;
  pauseUnifiedPlayer = pauseUnifiedPlayer;
  stopUnifiedPlayer = stopUnifiedPlayer;
  seekUnifiedPlayer = seekUnifiedPlayer;
  setUnifiedRate = setUnifiedRate;
  setUnifiedVolume = setUnifiedVolume;
  setUnifiedVolumeGain = setUnifiedVolumeGain;
  setUnifiedAudioDelay = setUnifiedAudioDelay;
  getUnifiedTracks = getUnifiedTracks;
  selectUnifiedTrack = selectUnifiedTrack;
  setUnifiedEventCallback = setUnifiedEventCallback;
  startWifiTransferServer = startWifiTransferServer;
  stopWifiTransferServer = stopWifiTransferServer;
  getWifiTransferStatus = getWifiTransferStatus;
}

const mockPrismPlayer = new MockPrismPlayerModule();
export default mockPrismPlayer;
