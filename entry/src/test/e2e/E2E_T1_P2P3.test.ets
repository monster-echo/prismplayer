import { describe, it, expect, beforeEach, afterEach } from '@ohos/hypium';
import prismNative, {
  BitmapSubtitleFrame,
  MediaChapter,
  NativeTrackInfo,
  ProxyStreamConfig,
  ScrubThumbnail,
  UnifiedPlayerEvent
} from 'libprismplayer.so';
import { AppConstants } from '../../main/ets/common/Constants';
import { Formatters } from '../../main/ets/common/Formatters';
import {
  ExternalSubtitleTrack,
  MediaItem,
  MediaSource,
  MovieVersionGroup,
  PlayerTrackItem,
  SubtitleCue,
  SubtitleEncoding,
  VaultEntry
} from '../../main/ets/common/Types';
import { AppStore } from '../../main/ets/services/AppStore';
import {
  DiscPlaylistParser,
  IsoDiscLayout,
  MplsPlaylist
} from '../../main/ets/services/DiscPlaylistParser';
import { LocalFileClient } from '../../main/ets/services/LocalFileClient';
import {
  NetConnectionLike,
  NetworkChangeEvent,
  NetworkMonitor
} from '../../main/ets/services/NetworkMonitor';
import { RemoteSourceClient } from '../../main/ets/services/RemoteSourceClient';
import { SmbClient } from '../../main/ets/services/SmbClient';
import { SubtitleEngine } from '../../main/ets/services/SubtitleEngine';
import { SubtitleService } from '../../main/ets/services/SubtitleService';
import { SubtitleSession, SubtitleSessionHost } from '../../main/ets/services/SubtitleSession';
import { WebDavClient } from '../../main/ets/services/WebDavClient';

interface IsoStubFile {
  name: string;
  isDir: boolean;
  extentLba: number;
  size: number;
}

function makeMediaItem(
  id: string,
  title: string,
  year: number,
  tmdbId: number,
  qualityTag: string,
  sourceId: string = 's1',
  mediaType: 'movie' | 'episode' | 'track' = 'movie'
): MediaItem {
  return {
    id: id,
    sourceId: sourceId,
    sourceType: 'webdav',
    remotePath: `/Movies/${id}.mkv`,
    streamUrl: `https://nas.example.com/Movies/${id}.mkv`,
    fileName: `${title}.${year}.${qualityTag}.mkv`,
    fileSize: 4294967296,
    mediaType: mediaType,
    seriesKey: id,
    seriesTitle: title,
    seasonNo: mediaType === 'episode' ? 1 : 0,
    episodeNo: mediaType === 'episode' ? 1 : 0,
    title: title,
    originalTitle: title,
    year: year,
    overview: '',
    posterUrl: '',
    backdropUrl: '',
    rating: 8.5,
    qualityTag: qualityTag,
    tmdbId: tmdbId,
    durationMs: 7200000,
    subtitleUrl: '',
    addedAt: 1000
  };
}

function buildAsciiBytes(text: string): number[] {
  const out: number[] = [];
  for (let i = 0; i < text.length; i++) {
    out.push(text.charCodeAt(i) & 0xFF);
  }
  return out;
}

function toArrayBuffer(bytes: number[]): ArrayBuffer {
  const arr = new Uint8Array(bytes.length);
  for (let i = 0; i < bytes.length; i++) {
    arr[i] = bytes[i] & 0xFF;
  }
  return arr.buffer;
}

function concatByteArrays(a: number[], b: number[]): ArrayBuffer {
  const combined = new Uint8Array(a.length + b.length);
  for (let i = 0; i < a.length; i++) {
    combined[i] = a[i] & 0xFF;
  }
  for (let j = 0; j < b.length; j++) {
    combined[a.length + j] = b[j] & 0xFF;
  }
  return combined.buffer;
}

function encodeUtf8Bytes(text: string): number[] {
  const out: number[] = [];
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xC0 | (code >> 6));
      out.push(0x80 | (code & 0x3F));
    } else {
      out.push(0xE0 | (code >> 12));
      out.push(0x80 | ((code >> 6) & 0x3F));
      out.push(0x80 | (code & 0x3F));
    }
  }
  return out;
}

function encodeUtf16Bytes(text: string, littleEndian: boolean): ArrayBuffer {
  const buf = new ArrayBuffer(2 + text.length * 2);
  const view = new DataView(buf);
  if (littleEndian) {
    view.setUint8(0, 0xFF);
    view.setUint8(1, 0xFE);
  } else {
    view.setUint8(0, 0xFE);
    view.setUint8(1, 0xFF);
  }
  for (let i = 0; i < text.length; i++) {
    view.setUint16(2 + i * 2, text.charCodeAt(i), littleEndian);
  }
  return buf;
}

function buildMplsBinary(clipNames: string[], durations45kHz: number[]): ArrayBuffer {
  // MPLS0200 header (40 bytes) + PlayList section at offset 58
  const playListStart = 58;
  const itemSize = 54;
  const playListBodyLen = 6 + clipNames.length * itemSize;
  const totalLen = playListStart + 4 + playListBodyLen;
  const buf = new ArrayBuffer(totalLen);
  const view = new DataView(buf);
  const u8 = new Uint8Array(buf);

  const magic = 'MPLS0200';
  for (let i = 0; i < magic.length; i++) {
    u8[i] = magic.charCodeAt(i);
  }
  view.setUint32(8, playListStart, false);
  view.setUint32(12, totalLen, false); // playListMarkStartAddress

  view.setUint32(playListStart, playListBodyLen, false);
  view.setUint16(playListStart + 4, 0, false); // reserved
  view.setUint16(playListStart + 6, clipNames.length, false); // numberOfPlayItems
  view.setUint16(playListStart + 8, 0, false); // numberOfSubPaths

  let cursor = playListStart + 10;
  for (let i = 0; i < clipNames.length; i++) {
    const clip = clipNames[i].padEnd(5, '0').substring(0, 5);
    const dur = durations45kHz[i];
    view.setUint16(cursor, itemSize - 2, false);
    for (let c = 0; c < 5; c++) {
      u8[cursor + 2 + c] = clip.charCodeAt(c);
    }
    const codec = 'M2TS';
    for (let c = 0; c < 4; c++) {
      u8[cursor + 7 + c] = codec.charCodeAt(c);
    }
    const inTime = 45000;
    const outTime = inTime + dur;
    view.setUint32(cursor + 14, inTime, false);
    view.setUint32(cursor + 18, outTime, false);
    // STN length = 12
    view.setUint16(cursor + 34, 10, false);
    u8[cursor + 38] = 1; // primary video
    u8[cursor + 39] = 1; // primary audio
    u8[cursor + 40] = 1; // PG subtitle
    cursor += itemSize;
  }
  return buf;
}

function writeBothEndian32(view: DataView, offset: number, value: number): void {
  view.setUint32(offset, value, true);
  view.setUint32(offset + 4, value, false);
}

function writeBothEndian16(view: DataView, offset: number, value: number): void {
  view.setUint16(offset, value, true);
  view.setUint16(offset + 2, value, false);
}

function buildIso9660Image(volumeLabel: string, rootEntries: IsoStubFile[]): ArrayBuffer {
  const sectorSize = 2048;
  const totalSectors = 22;
  const buf = new ArrayBuffer(totalSectors * sectorSize);
  const view = new DataView(buf);
  const u8 = new Uint8Array(buf);

  // Sector 16: Primary Volume Descriptor
  const pvd = 16 * sectorSize;
  u8[pvd] = 0x01;
  const cd001 = 'CD001';
  for (let i = 0; i < 5; i++) {
    u8[pvd + 1 + i] = cd001.charCodeAt(i);
  }
  u8[pvd + 6] = 0x01;
  const paddedVol = volumeLabel.padEnd(32, ' ').substring(0, 32);
  for (let i = 0; i < 32; i++) {
    u8[pvd + 40 + i] = paddedVol.charCodeAt(i);
  }
  writeBothEndian32(view, pvd + 80, totalSectors);
  writeBothEndian16(view, pvd + 128, sectorSize);

  // Root Directory Record at PVD + 156 (34 bytes)
  const rootOff = pvd + 156;
  u8[rootOff] = 34;
  writeBothEndian32(view, rootOff + 2, 18); // Root dir at LBA 18
  writeBothEndian32(view, rootOff + 10, sectorSize);
  u8[rootOff + 25] = 0x02; // Directory
  u8[rootOff + 32] = 1;
  u8[rootOff + 33] = 0x00;

  // Sector 17: Volume Descriptor Set Terminator
  const term = 17 * sectorSize;
  u8[term] = 0xFF;
  for (let i = 0; i < 5; i++) {
    u8[term + 1 + i] = cd001.charCodeAt(i);
  }
  u8[term + 6] = 0x01;

  // Sector 18: Root Directory entries
  let dirCursor = 18 * sectorSize;
  for (let i = 0; i < rootEntries.length; i++) {
    const entry = rootEntries[i];
    const nameLen = entry.name.length;
    const recLen = 33 + nameLen + (nameLen % 2 === 0 ? 1 : 0);
    u8[dirCursor] = recLen;
    writeBothEndian32(view, dirCursor + 2, entry.extentLba);
    writeBothEndian32(view, dirCursor + 10, entry.size);
    u8[dirCursor + 25] = entry.isDir ? 0x02 : 0x00;
    u8[dirCursor + 32] = nameLen;
    for (let c = 0; c < nameLen; c++) {
      u8[dirCursor + 33 + c] = entry.name.charCodeAt(c);
    }
    dirCursor += recLen;
  }

  return buf;
}

function createNoopNetConnection(): NetConnectionLike {
  return {
    onAvailable: (_cb: (netId: number) => void): void => {},
    onCapabilitiesChange: (_cb: (netId: number, bearerTypes: number[]) => void): void => {},
    onLost: (_cb: (netId: number) => void): void => {},
    onUnavailable: (_cb: () => void): void => {},
    register: (_cb): void => {},
    unregister: (_cb): void => {}
  };
}

function createDummySessionHost(): SubtitleSessionHost {
  const host = new SubtitleSessionHost();
  host.isLocalPlayback = (): boolean => true;
  host.getPlaybackDurationMs = (): number => 7200000;
  host.getCacheDir = (): string => '';
  host.getFilesDir = (): string => '';
  host.applyEmbeddedTrack = (_idx: number): boolean => true;
  host.clearEmbeddedTrack = (_idx: number): void => {};
  host.syncWatchProgress = (): void => {};
  return host;
}

export default function e2eT1P2P3Tests(): void {
  describe('E2E_T1_P2P3_SubtitlesNetworkUnifiedDisc', () => {
    let savedMediaItems: MediaItem[] = [];
    let savedVaultEntries: VaultEntry[] = [];
    let savedVaultUnlocked: boolean = false;

    beforeEach(() => {
      const store = AppStore.getInstance();
      savedMediaItems = store.mediaItems.slice();
      savedVaultEntries = store.vaultEntries.slice();
      savedVaultUnlocked = store.vaultUnlocked;
      const subSession = SubtitleSession.getInstance();
      subSession.detach();
      subSession.setEnabled(true);
    });

    afterEach(() => {
      const store = AppStore.getInstance();
      store.mediaItems = savedMediaItems;
      store.vaultEntries = savedVaultEntries;
      store.vaultUnlocked = savedVaultUnlocked;
      const subSession = SubtitleSession.getInstance();
      subSession.detach();
      subSession.setEnabled(true);
    });

    // =========================================================================
    // F7: Native PGS/VobSub bitmap subtitles (6 cases)
    // =========================================================================

    it('T1_F7_open_and_close_bitmap_subtitle_session_url', 0, () => {
      const sid = prismNative.openBitmapSubtitleSession('http://127.0.0.1:8080/bluray.mkv', 0, 0, 2);
      expect(typeof sid).assertEqual('number');
      prismNative.closeBitmapSubtitleSession(sid);
    });

    it('T1_F7_open_bitmap_subtitle_session_fd_with_offset_and_size', 0, () => {
      const sid = prismNative.openBitmapSubtitleSession(12, 0, 2097152, 3);
      expect(typeof sid).assertEqual('number');
      prismNative.closeBitmapSubtitleSession(sid);
    });

    it('T1_F7_seek_and_poll_bitmap_subtitle_frame_contract', 0, () => {
      const sid = prismNative.openBitmapSubtitleSession('http://127.0.0.1:8080/pgs.mkv', 0, 0, 0);
      expect(typeof sid).assertEqual('number');
      prismNative.seekBitmapSubtitleSession(sid, 15000);
      const frame: BitmapSubtitleFrame | null = prismNative.pollBitmapSubtitleFrame(sid, 15000);
      if (frame !== null) {
        expect(frame.width > 0).assertTrue();
        expect(frame.height > 0).assertTrue();
        expect(frame.rgba.byteLength).assertEqual(frame.width * frame.height * 4);
      }
      prismNative.closeBitmapSubtitleSession(sid);
      expect(prismNative.pollBitmapSubtitleFrame(sid, 15000)).assertNull();
    });

    it('T1_F7_bitmap_subtitle_session_poll_and_embedded_label_state', 0, () => {
      const sid = prismNative.openBitmapSubtitleSession('http://127.0.0.1:8080/bluray.m2ts', 0, 0, 2);
      expect(typeof sid).assertEqual('number');
      prismNative.seekBitmapSubtitleSession(sid, 0);
      const frame: BitmapSubtitleFrame | null = prismNative.pollBitmapSubtitleFrame(sid, 0);
      if (frame !== null) {
        expect(frame.endMs > frame.startMs).assertTrue();
        expect(frame.rgba.byteLength).assertEqual(frame.width * frame.height * 4);
        expect(frame.x + frame.width <= frame.canvasWidth).assertTrue();
        expect(frame.y + frame.height <= frame.canvasHeight).assertTrue();
      }
      prismNative.closeBitmapSubtitleSession(sid);
      expect(prismNative.pollBitmapSubtitleFrame(sid, 0)).assertNull();

      const session = SubtitleSession.getInstance();
      session.attach(createDummySessionHost(), makeMediaItem('pgs_lbl', 'Remux', 2024, 102, '4K'), undefined, true);
      const tracks: PlayerTrackItem[] = [
        { index: 2, kind: 'subtitle', label: 'Chinese PGS', language: 'chi', codec: 'hdmv_pgs_subtitle', details: 'PGS' }
      ];
      session.setEmbeddedTracks(tracks, true);
      session.markEmbeddedTrackApplied(2);
      expect(session.selectedEmbeddedTrack).assertEqual(2);
      expect(session.selectedEmbeddedLabel()).assertEqual('Chinese PGS');
      session.markEmbeddedTrackUnavailable();
      expect(session.selectedEmbeddedTrack).assertEqual(-1);
      expect(session.selectedEmbeddedLabel()).assertEqual('关闭');
    });

    it('T1_F7_subtitle_session_active_bitmap_cue_initial_and_detach', 0, () => {
      const session = SubtitleSession.getInstance();
      const item = makeMediaItem('pgs_1', 'Remux', 2024, 100, '4K');
      session.attach(createDummySessionHost(), item, undefined, true);
      expect(session.activeBitmapCue).assertNull();
      session.detach();
      expect(session.activeBitmapCue).assertNull();
    });

    it('T1_F7_subtitle_session_embedded_pgs_and_vobsub_selection', 0, () => {
      const session = SubtitleSession.getInstance();
      const item = makeMediaItem('pgs_2', 'BluRay', 2024, 101, '4K');
      session.attach(createDummySessionHost(), item, undefined, true);
      const tracks: PlayerTrackItem[] = [
        { index: 2, kind: 'subtitle', label: 'Chinese PGS', language: 'chi', codec: 'hdmv_pgs_subtitle', details: 'PGS' },
        { index: 3, kind: 'subtitle', label: 'English VobSub', language: 'eng', codec: 'dvd_subtitle', details: 'VobSub' }
      ];
      session.setEmbeddedTracks(tracks, true);
      expect(session.selectEmbeddedTrack(2)).assertTrue();
      expect(session.selectedEmbeddedTrack).assertEqual(2);
      expect(session.selectEmbeddedTrack(3)).assertTrue();
      expect(session.selectedEmbeddedTrack).assertEqual(3);
      session.clearEmbeddedTrack();
      expect(session.selectedEmbeddedTrack).assertEqual(-1);
    });

    // =========================================================================
    // F8: Chapter metadata probing & UI (6 cases)
    // =========================================================================

    it('T1_F8_probe_chapters_from_url_returns_array', 0, async () => {
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromUrl('http://127.0.0.1:8080/movie.mkv');
      expect(Array.isArray(chapters)).assertTrue();
    });

    it('T1_F8_probe_chapters_from_fd_returns_array', 0, async () => {
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromFd(10, 0, 1048576);
      expect(Array.isArray(chapters)).assertTrue();
    });

    it('T1_F8_probe_chapters_and_format_chapter_timestamps', 0, async () => {
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromFd(10, 0, 8388608);
      expect(Array.isArray(chapters)).assertTrue();
      for (let i = 0; i < chapters.length; i++) {
        expect(chapters[i].endMs >= chapters[i].startMs).assertTrue();
        expect(chapters[i].title.length > 0).assertTrue();
        expect(Formatters.formatDuration(chapters[i].startMs).includes(':')).assertTrue();
      }
      expect(Formatters.formatDuration(0)).assertEqual('00:00');
      expect(Formatters.formatDuration(1800000)).assertEqual('30:00');
      expect(Formatters.formatDuration(5400000)).assertEqual('01:30:00');
    });

    it('T1_F8_chapter_jump_seeks_player_to_chapter_start', 0, () => {
      const targetChapter: MediaChapter = { index: 1, startMs: 1850000, endMs: 3600000, title: 'Chapter 2' };
      const pid = prismNative.createPlayer();
      expect(prismNative.seekPlayer(pid, targetChapter.startMs, 0)).assertEqual(0);
      prismNative.destroyPlayer(pid);
    });

    it('T1_F8_chapter_jump_from_probed_source_seeks_unified_player', 0, async () => {
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromUrl('http://127.0.0.1:8080/bluray_chapters.mkv');
      expect(Array.isArray(chapters)).assertTrue();
      const targetMs = chapters.length > 0 ? chapters[0].startMs : 950000;
      const uid = prismNative.createUnifiedPlayer();
      expect(uid > 0).assertTrue();
      expect(prismNative.seekUnifiedPlayer(uid, targetMs)).assertTrue();
      expect(Formatters.formatDuration(950000)).assertEqual('15:50');
      expect(Formatters.formatDuration(targetMs).includes(':')).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T1_F8_chapter_probing_over_registered_proxy_url', 0, async () => {
      const cfg: ProxyStreamConfig = { url: 'https://nas.example.com/bluray.mkv' };
      const localUrl = prismNative.registerProxyStream('chap_stream_1', cfg);
      const chapters = await prismNative.probeChaptersFromUrl(localUrl);
      expect(Array.isArray(chapters)).assertTrue();
      prismNative.unregisterProxyStream('chap_stream_1');
    });

    // =========================================================================
    // F9: Keyframe scrub thumbnails (6 cases)
    // =========================================================================

    it('T1_F9_extract_thumbnail_from_fd_returns_contract', 0, async () => {
      const thumb: ScrubThumbnail = await prismNative.extractThumbnailFromFd(10, 0, 8388608, 30000, 320);
      expect(typeof thumb.ok).assertEqual('boolean');
      expect(typeof thumb.width).assertEqual('number');
      expect(typeof thumb.height).assertEqual('number');
      expect(thumb.rgba instanceof ArrayBuffer).assertTrue();
    });

    it('T1_F9_extract_thumbnail_from_fd_default_max_width', 0, async () => {
      const thumb: ScrubThumbnail = await prismNative.extractThumbnailFromFd(10, 0, 8388608, 15000);
      expect(typeof thumb.ok).assertEqual('boolean');
      expect(thumb.rgba instanceof ArrayBuffer).assertTrue();
    });

    it('T1_F9_extract_thumbnail_from_proxy_returns_contract', 0, async () => {
      const thumb: ScrubThumbnail = await prismNative.extractThumbnailFromProxy(
        'thumb_stream_1',
        'http://127.0.0.1:9000/movie.mkv',
        45000,
        240
      );
      expect(typeof thumb.ok).assertEqual('boolean');
      expect(thumb.rgba instanceof ArrayBuffer).assertTrue();
    });

    it('T1_F9_scrub_thumbnail_fd_and_proxy_rgba_contract', 0, async () => {
      const thumbFd: ScrubThumbnail = await prismNative.extractThumbnailFromFd(10, 0, 8388608, 0, 320);
      if (thumbFd.ok) {
        expect(thumbFd.width > 0 && thumbFd.width % 2 === 0).assertTrue();
        expect(thumbFd.height > 0 && thumbFd.height % 2 === 0).assertTrue();
        expect(thumbFd.rgba.byteLength).assertEqual(thumbFd.width * thumbFd.height * 4);
      } else {
        expect(thumbFd.width).assertEqual(0);
        expect(thumbFd.height).assertEqual(0);
        expect(thumbFd.rgba.byteLength).assertEqual(0);
      }

      const localUrl = prismNative.registerProxyStream('thumb_stride_s1', { url: 'https://nas.example.com/movie.mkv' });
      const thumbProxy: ScrubThumbnail = await prismNative.extractThumbnailFromProxy('thumb_stride_s1', localUrl, 45000, 320);
      prismNative.unregisterProxyStream('thumb_stride_s1');
      if (thumbProxy.ok) {
        expect(thumbProxy.rgba.byteLength).assertEqual(thumbProxy.width * thumbProxy.height * 4);
      } else {
        expect(thumbProxy.width).assertEqual(0);
        expect(thumbProxy.rgba.byteLength).assertEqual(0);
      }
      expect(Formatters.formatDuration(45000)).assertEqual('00:45');
    });

    it('T1_F9_scrub_thumbnail_respects_max_width_bound', 0, async () => {
      const maxWidth = 240;
      const thumb = await prismNative.extractThumbnailFromFd(11, 0, 4194304, 60000, maxWidth);
      if (thumb.ok) {
        expect(thumb.width <= maxWidth).assertTrue();
        expect(thumb.height > 0).assertTrue();
      } else {
        expect(thumb.width).assertEqual(0);
      }
    });

    it('T1_F9_proxy_stats_precede_cached_scrub_thumbnail', 0, async () => {
      const localUrl = prismNative.registerProxyStream('thumb_stream_2', { url: 'https://nas.example.com/v.mp4' });
      const stats = prismNative.getProxyStats('thumb_stream_2', 0);
      expect(stats.bytesServed).assertEqual(0);
      expect(stats.cachedBytes).assertEqual(0);
      expect(typeof stats.resolvedUrl).assertEqual('string');
      const thumb = await prismNative.extractThumbnailFromProxy('thumb_stream_2', localUrl, 10000, 320);
      if (thumb.ok) {
        expect(thumb.rgba.byteLength).assertEqual(thumb.width * thumb.height * 4);
      } else {
        expect(thumb.width).assertEqual(0);
      }
      prismNative.unregisterProxyStream('thumb_stream_2');
    });

    // =========================================================================
    // F10: C++ native TLS streaming & prefetch (6 cases)
    // =========================================================================

    it('T1_F10_register_https_proxy_stream_with_auth_and_ua', 0, () => {
      const cfg: ProxyStreamConfig = {
        url: 'https://dav.example.com:5006/Movies/4K.mkv',
        authHeader: 'Basic YWRtaW46c2VjcmV0',
        userAgent: 'PrismPlayer/1.0',
        allowInsecureTls: false
      };
      const proxied = prismNative.registerProxyStream('tls_s1', cfg);
      expect(proxied.length > 0).assertTrue();
      prismNative.unregisterProxyStream('tls_s1');
    });

    it('T1_F10_register_https_proxy_stream_allow_insecure_tls', 0, () => {
      const cfg: ProxyStreamConfig = {
        url: 'https://192.168.1.50:5006/Movies/HDR.mkv',
        allowInsecureTls: true
      };
      const proxied = prismNative.registerProxyStream('tls_s2', cfg);
      expect(proxied.length > 0).assertTrue();
      prismNative.unregisterProxyStream('tls_s2');
    });

    it('T1_F10_register_alist_302_cache_https_stream', 0, () => {
      const cfg: ProxyStreamConfig = {
        url: 'https://alist.example.com/d/Movies/Dune.mkv',
        cacheAlist302: true,
        allowInsecureTls: false
      };
      const proxied = prismNative.registerProxyStream('tls_s3', cfg);
      expect(proxied.length > 0).assertTrue();
      prismNative.unregisterProxyStream('tls_s3');
    });

    it('T1_F10_proxy_stats_reports_prefetch_and_disk_metrics', 0, () => {
      prismNative.registerProxyStream('tls_s4', { url: 'https://nas.example.com/a.mp4' });
      const stats = prismNative.getProxyStats('tls_s4', 0);
      expect(typeof stats.bytesServed).assertEqual('number');
      expect(typeof stats.bufferedAheadBytes).assertEqual('number');
      expect(typeof stats.upstreamBytes).assertEqual('number');
      expect(typeof stats.diskCacheBytes).assertEqual('number');
      expect(typeof stats.resolvedUrl).assertEqual('string');
      prismNative.unregisterProxyStream('tls_s4');
    });

    it('T1_F10_proxy_lifecycle_start_clear_unregister_stop', 0, () => {
      const port = prismNative.startStreamProxy(64, '/data/el2/cache', 128);
      expect(typeof port).assertEqual('number');
      prismNative.clearProxyDiskCache();
      prismNative.stopStreamProxy();
    });

    it('T1_F10_remote_source_client_routes_https_webdav_to_proxy', 0, () => {
      const src: MediaSource = {
        id: 'dav_tls',
        name: 'NAS WebDAV',
        type: 'webdav',
        baseUrl: 'https://nas.example.com:5006/dav',
        rootPath: '/',
        username: 'u',
        password: 'p',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      };
      expect(RemoteSourceClient.needsRangeProxy('https://nas.example.com:5006/dav/movie.mkv', src)).assertTrue();
    });

    // =========================================================================
    // F11: Network-switch reconnect (6 cases)
    // =========================================================================

    it('T1_F11_network_monitor_start_and_stop_lifecycle', 0, () => {
      const monitor = new NetworkMonitor(() => createNoopNetConnection(), () => 123456);
      const events: NetworkChangeEvent[] = [];
      expect(monitor.isRunning()).assertFalse();
      monitor.start((ev: NetworkChangeEvent) => {
        events.push(ev);
      });
      expect(monitor.isRunning()).assertTrue();
      monitor.dispatchAvailable(101);
      expect(events.length).assertEqual(1);
      expect(events[0].kind).assertEqual('available');
      expect(events[0].isConnected).assertTrue();
      expect(events[0].switched).assertFalse();
      expect(monitor.getCurrentNetId()).assertEqual(101);
      monitor.stop();
      expect(monitor.isRunning()).assertFalse();
    });

    it('T1_F11_network_monitor_restart_rebinds_callback', 0, () => {
      const monitor = new NetworkMonitor(() => createNoopNetConnection(), () => 200000);
      const cb1Events: NetworkChangeEvent[] = [];
      const cb2Events: NetworkChangeEvent[] = [];
      monitor.start((ev: NetworkChangeEvent) => {
        cb1Events.push(ev);
      });
      monitor.dispatchAvailable(10);
      monitor.stop();
      monitor.start((ev: NetworkChangeEvent) => {
        cb2Events.push(ev);
      });
      monitor.dispatchAvailable(10);
      monitor.dispatchLost(10);
      monitor.dispatchAvailable(20);
      monitor.dispatchCapabilitiesChange(20, [1]);
      monitor.dispatchCapabilitiesChange(20, [0]);
      monitor.stop();
      expect(cb1Events.length).assertEqual(1);
      expect(cb2Events.length).assertEqual(5);
      expect(cb2Events[1].isConnected).assertFalse();
      expect(cb2Events[2].switched).assertTrue();
      expect(cb2Events[2].netId).assertEqual(20);
      expect(cb2Events[4].switched).assertTrue();
      expect(cb2Events[4].bearerTypes[0]).assertEqual(0);
    });

    it('T1_F11_reset_proxy_connections_for_specific_stream', 0, () => {
      const localUrl = prismNative.registerProxyStream('net_s1', { url: 'https://nas.example.com/v1.mkv' });
      expect(localUrl.length > 0).assertTrue();
      prismNative.resetProxyConnections('net_s1');
      const midStats = prismNative.getProxyStats('net_s1', 0);
      expect(midStats.bytesServed).assertEqual(0);
      expect(midStats.bufferedAheadBytes).assertEqual(0);
      expect(prismNative.getProxyCacheBitmap('net_s1', 0, 8)).assertEqual('00000000');
      prismNative.unregisterProxyStream('net_s1');
      const afterStats = prismNative.getProxyStats('net_s1', 0);
      expect(afterStats.resolvedUrl).assertEqual('');
      expect(afterStats.cachedBytes).assertEqual(0);
    });

    it('T1_F11_reset_proxy_connections_for_all_streams', 0, () => {
      const urlA = prismNative.registerProxyStream('net_s2a', { url: 'https://nas.example.com/v2a.mkv' });
      const urlB = prismNative.registerProxyStream('net_s2b', { url: 'https://nas.example.com/v2b.mkv' });
      expect(urlA.length > 0).assertTrue();
      expect(urlB.length > 0).assertTrue();
      prismNative.resetProxyConnections();
      expect(prismNative.getProxyStats('net_s2a', 0).bytesServed).assertEqual(0);
      expect(prismNative.getProxyStats('net_s2b', 0).bytesServed).assertEqual(0);
      prismNative.unregisterProxyStream('net_s2a');
      prismNative.unregisterProxyStream('net_s2b');
      expect(prismNative.getProxyStats('net_s2a', 0).resolvedUrl).assertEqual('');
      expect(prismNative.getProxyStats('net_s2b', 0).resolvedUrl).assertEqual('');
    });

    it('T1_F11_reconnect_resumes_hw_player_from_saved_position', 0, () => {
      const savedPosMs = 123450;
      const pid = prismNative.createPlayer();
      prismNative.resetProxyConnections('net_hw_1');
      expect(prismNative.seekPlayer(pid, savedPosMs, 0)).assertEqual(0);
      expect(prismNative.playPlayer(pid)).assertEqual(0);
      prismNative.destroyPlayer(pid);
    });

    it('T1_F11_reconnect_resumes_unified_player_from_saved_position', 0, () => {
      const savedPosMs = 98765;
      const uid = prismNative.createUnifiedPlayer();
      prismNative.resetProxyConnections('net_uni_1');
      expect(prismNative.seekUnifiedPlayer(uid, savedPosMs)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    // =========================================================================
    // F12: Dual external subtitles (6 cases)
    // =========================================================================

    it('T1_F12_add_primary_and_secondary_external_tracks', 0, () => {
      const session = SubtitleSession.getInstance();
      const zhTrack = SubtitleEngine.parse(
        '1\n00:00:01,000 --> 00:00:05,000\n你好世界\n',
        'movie.zh.srt',
        'https://nas/movie.zh.srt'
      );
      const enTrack = SubtitleEngine.parse(
        '1\n00:00:01,000 --> 00:00:05,000\nHello World\n',
        'movie.en.srt',
        'https://nas/movie.en.srt'
      );
      session.addExternalTrack(zhTrack, true);
      session.addExternalTrack(enTrack, true);
      expect(session.externalTracks.length).assertEqual(2);
      expect(session.isTrackEnabled(zhTrack.id)).assertTrue();
      expect(session.isTrackEnabled(enTrack.id)).assertTrue();
    });

    it('T1_F12_assign_primary_and_secondary_track_ids', 0, () => {
      const session = SubtitleSession.getInstance();
      const t1 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:04,000\n主字幕\n', 'zh.srt', 'zh.srt');
      const t2 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:04,000\nSecondary\n', 'en.srt', 'en.srt');
      session.addExternalTrack(t1, true);
      session.addExternalTrack(t2, true);
      session.primaryTrackId = t1.id;
      session.secondaryTrackId = t2.id;
      expect(session.primaryTrackId).assertEqual(t1.id);
      expect(session.secondaryTrackId).assertEqual(t2.id);
    });

    it('T1_F12_independent_secondary_font_and_colors', 0, () => {
      const session = SubtitleSession.getInstance();
      session.fontFp = 24;
      session.secondaryFontFp = 16;
      session.primaryColorHex = '#FFFFFF';
      session.secondaryColorHex = '#FFD700';
      expect(session.fontFp).assertEqual(24);
      expect(session.secondaryFontFp).assertEqual(16);
      expect(session.primaryColorHex).assertEqual('#FFFFFF');
      expect(session.secondaryColorHex).assertEqual('#FFD700');
    });

    it('T1_F12_build_active_cues_merges_dual_overlapping_tracks', 0, () => {
      const session = SubtitleSession.getInstance();
      const zhTrack = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:06,000\n第一句中文\n', 'zh.srt', 'zh.srt');
      const enTrack = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:06,000\nFirst English line\n', 'en.srt', 'en.srt');
      session.addExternalTrack(zhTrack, true);
      session.addExternalTrack(enTrack, true);
      session.primaryTrackId = zhTrack.id;
      session.secondaryTrackId = enTrack.id;
      session.setEnabled(true);

      const cues: SubtitleCue[] = session.buildActiveCues(3500, true);
      expect(cues.length).assertEqual(2);
      expect(session.currentCueText.includes('第一句中文')).assertTrue();
      expect(session.currentCueText.includes('First English line')).assertTrue();
    });

    it('T1_F12_toggle_secondary_track_keeps_primary_active', 0, () => {
      const session = SubtitleSession.getInstance();
      const zhTrack = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:06,000\n中文字幕\n', 'zh.srt', 'zh.srt');
      const enTrack = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:06,000\nEnglish Sub\n', 'en.srt', 'en.srt');
      session.addExternalTrack(zhTrack, true);
      session.addExternalTrack(enTrack, true);
      session.setEnabled(true);
      session.toggleTrackEnabled(enTrack.id);
      const cues = session.buildActiveCues(3000, false);
      expect(cues.length).assertEqual(1);
      expect(cues[0].text).assertEqual('中文字幕');
    });

    it('T1_F12_detach_clears_dual_tracks_and_cue_text', 0, () => {
      const session = SubtitleSession.getInstance();
      const t1 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:03,000\nLine 1\n', 'a.srt', 'a.srt');
      session.addExternalTrack(t1, true);
      session.buildActiveCues(2000, false);
      session.detach();
      expect(session.externalTracks.length).assertEqual(0);
      expect(session.enabledTrackIds.length).assertEqual(0);
      expect(session.currentCueText).assertEqual('');
    });

    // =========================================================================
    // F13: Manual text encoding switching (6 cases)
    // =========================================================================

    it('T1_F13_decode_utf8_and_utf8_bom_subtitle_bytes', 0, () => {
      const header = buildAsciiBytes('1\n00:00:01,000 --> 00:00:03,000\n');
      const body = encodeUtf8Bytes('你好世界\n');
      const plainBuf = concatByteArrays(header, body);
      expect(SubtitleService.decodeSubtitleBytes(plainBuf, 'utf-8').includes('你好世界')).assertTrue();

      const bomPrefix = [0xEF, 0xBB, 0xBF];
      const withBom = new Uint8Array(bomPrefix.length + header.length + body.length);
      for (let i = 0; i < bomPrefix.length; i++) withBom[i] = bomPrefix[i];
      for (let i = 0; i < header.length; i++) withBom[bomPrefix.length + i] = header[i];
      for (let i = 0; i < body.length; i++) withBom[bomPrefix.length + header.length + i] = body[i];
      const decodedBom = SubtitleService.decodeSubtitleBytes(withBom.buffer, 'utf-8');
      expect(decodedBom.startsWith('\uFEFF')).assertFalse();
      expect(decodedBom.includes('你好世界')).assertTrue();
    });

    it('T1_F13_decode_utf16le_and_utf16be_bom_subtitle_bytes', 0, () => {
      const text = '1\n00:00:01,000 --> 00:00:03,000\n你好\n';
      const leBuf = encodeUtf16Bytes(text, true);
      const beBuf = encodeUtf16Bytes(text, false);
      expect(SubtitleService.decodeSubtitleBytes(leBuf, 'auto').includes('你好')).assertTrue();
      expect(SubtitleService.decodeSubtitleBytes(beBuf, 'auto').includes('你好')).assertTrue();
    });

    it('T1_F13_decode_gbk_and_gb18030_subtitle_bytes', 0, () => {
      const header = buildAsciiBytes('1\n00:00:01,000 --> 00:00:03,000\n');
      // "你好世界，中文字幕测试" in GBK/GB18030
      const gbkBytes = [
        0xc4, 0xe3, 0xba, 0xc3, 0xca, 0xc0, 0xbd, 0xe7, 0xa3, 0xac,
        0xd6, 0xd0, 0xce, 0xc4, 0xd7, 0xd6, 0xc4, 0xbb, 0xb2, 0xe2, 0xca, 0xd4
      ];
      const buf = concatByteArrays(header, gbkBytes);
      expect(SubtitleService.decodeSubtitleBytes(buf, 'gbk').includes('你好世界，中文字幕测试')).assertTrue();
      expect(SubtitleService.decodeSubtitleBytes(buf, 'gb18030').includes('你好世界，中文字幕测试')).assertTrue();
    });

    it('T1_F13_decode_big5_and_shift_jis_subtitle_bytes', 0, () => {
      const header = buildAsciiBytes('1\n00:00:01,000 --> 00:00:03,000\n');
      // "繁體中文字幕測試" in Big5
      const big5Bytes = [
        0xc1, 0x63, 0xc5, 0xe9, 0xa4, 0xa4, 0xa4, 0xe5,
        0xa6, 0x72, 0xb9, 0xf5, 0xb4, 0xfa, 0xb8, 0xd5
      ];
      const big5Buf = concatByteArrays(header, big5Bytes);
      expect(SubtitleService.decodeSubtitleBytes(big5Buf, 'big5').includes('繁體中文字幕測試')).assertTrue();

      // "日本語の字幕テスト" in Shift-JIS
      const sjisBytes = [
        0x93, 0xfa, 0x96, 0x7b, 0x8c, 0xea, 0x82, 0xcc,
        0x8e, 0x9a, 0x96, 0x8b, 0x83, 0x65, 0x83, 0x58, 0x83, 0x67
      ];
      const sjisBuf = concatByteArrays(header, sjisBytes);
      expect(SubtitleService.decodeSubtitleBytes(sjisBuf, 'shift-jis').includes('日本語の字幕テスト')).assertTrue();
    });

    it('T1_F13_subtitle_session_set_track_encoding_redecodes_raw_bytes', 0, () => {
      const session = SubtitleSession.getInstance();
      const header = buildAsciiBytes('1\n00:00:01,000 --> 00:00:04,000\n');
      const gbkBytes = [
        0xc4, 0xe3, 0xba, 0xc3, 0xca, 0xc0, 0xbd, 0xe7, 0xa3, 0xac,
        0xd6, 0xd0, 0xce, 0xc4, 0xd7, 0xd6, 0xc4, 0xbb, 0xb2, 0xe2, 0xca, 0xd4
      ];
      const rawBuf = concatByteArrays(header, gbkBytes);
      const track: ExternalSubtitleTrack = {
        id: 'trk_enc_1',
        label: 'movie.gbk.srt',
        format: 'srt',
        sourceUrl: 'https://nas/movie.gbk.srt',
        langTag: 'zh',
        cues: [{
          index: 0,
          startMs: 1000,
          endMs: 4000,
          text: 'garbled',
          alignment: 2,
          colorHex: '#FFFFFF',
          isBold: false,
          isItalic: false,
          layer: 0
        }],
        rawBytes: rawBuf,
        encoding: 'auto'
      };
      session.addExternalTrack(track, true);
      const enc: SubtitleEncoding = 'gbk';
      session.setTrackEncoding(track.id, enc);
      const updated = session.externalTracks[0];
      expect(updated.encoding).assertEqual('gbk');
      expect(updated.cues.length).assertEqual(1);
      expect(updated.cues[0].text.includes('你好世界')).assertTrue();
    });

    it('T1_F13_client_fetch_bytes_and_read_bytes_contracts', 0, async () => {
      expect(typeof WebDavClient.fetchBytes).assertEqual('function');
      expect(typeof SmbClient.fetchBytes).assertEqual('function');
      expect(typeof LocalFileClient.readBytes).assertEqual('function');
      const smbSrc: MediaSource = {
        id: 'smb_sub',
        name: 'NAS',
        type: 'smb',
        baseUrl: 'smb://192.168.1.10/media',
        rootPath: '/',
        username: 'user',
        password: 'pw',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      };
      const bytes: ArrayBuffer = await SmbClient.fetchBytes('/Movies/sub.srt', smbSrc);
      expect(bytes instanceof ArrayBuffer).assertTrue();
    });

    // =========================================================================
    // F14: Unified HW-video + SW-audio pipeline (6 cases)
    // =========================================================================

    it('T1_F14_unified_player_url_playback_lifecycle', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid > 0).assertTrue();
      expect(prismNative.bindUnifiedSurface(uid, 'prism_video_surface')).assertTrue();
      expect(prismNative.setUnifiedUrlSource(uid, 'http://127.0.0.1:18080/stream/movie.mkv', '{}')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.pauseUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T1_F14_unified_player_fd_source_and_seek', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(prismNative.setUnifiedFdSource(uid, 9, 0, 10485760)).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.seekUnifiedPlayer(uid, 120000)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T1_F14_unified_player_rate_volume_gain_and_delay', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(prismNative.setUnifiedRate(uid, 1.5)).assertTrue();
      expect(prismNative.setUnifiedVolume(uid, 0.85)).assertTrue();
      expect(prismNative.setUnifiedVolumeGain(uid, 180)).assertTrue();
      expect(prismNative.setUnifiedAudioDelay(uid, -250)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T1_F14_unified_player_tracks_and_selection', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      const tracks: NativeTrackInfo[] = prismNative.getUnifiedTracks(uid);
      expect(Array.isArray(tracks)).assertTrue();
      const selOk = prismNative.selectUnifiedTrack(uid, 0);
      expect(typeof selOk).assertEqual('boolean');
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T1_F14_unified_player_event_callback_registration', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid > 0).assertTrue();
      const received: UnifiedPlayerEvent[] = [];
      prismNative.setUnifiedEventCallback(uid, (ev: UnifiedPlayerEvent) => {
        received.push(ev);
      });
      expect(prismNative.bindUnifiedSurface(uid, 'prism_video_surface')).assertTrue();
      expect(prismNative.setUnifiedUrlSource(uid, 'http://127.0.0.1:18080/ev.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      for (let i = 0; i < received.length; i++) {
        expect(received[i].type.length > 0).assertTrue();
      }
      prismNative.destroyUnifiedPlayer(uid);
      expect(prismNative.bindUnifiedSurface(uid, 'prism_video_surface')).assertFalse();
      expect(prismNative.getUnifiedTracks(uid).length).assertEqual(0);
    });

    it('T1_F14_hardware_first_routing_and_audio_fallback_policy', 0, () => {
      const hwMp4 = makeMediaItem('hw1', 'SampleMP4', 2024, 1, '1080P');
      hwMp4.fileName = 'Sample.2024.1080p.H264.AAC.mp4';
      hwMp4.remotePath = '/Sample.2024.1080p.H264.AAC.mp4';
      const decisionHw = Formatters.selectDecodeEngine(hwMp4, true, AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS);
      expect(decisionHw.engine).assertEqual('native_hw');

      const dtsMkv = makeMediaItem('dts1', 'TheDolomites', 2023, 2, '4K');
      dtsMkv.fileName = 'The.Dolomites.2023.2160p.HEVC.TrueHD.7.1.mkv';
      dtsMkv.remotePath = '/The.Dolomites.2023.2160p.HEVC.TrueHD.7.1.mkv';
      const decisionSw = Formatters.selectDecodeEngine(dtsMkv, true, AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS);
      expect(decisionSw.engine !== 'native_hw').assertTrue();
    });

    // =========================================================================
    // F15: Multi-version aggregation & switching (6 cases)
    // =========================================================================

    it('T1_F15_groups_movies_by_matching_tmdb_id', 0, () => {
      const store = AppStore.getInstance();
      const m4k = makeMediaItem('dune_4k', '沙丘2', 2024, 693134, '4K · HDR');
      const m1080 = makeMediaItem('dune_1080', 'Dune Part Two', 2024, 693134, '1080P', 's2');
      store.mediaItems = [m4k, m1080];
      const groups: MovieVersionGroup[] = store.getMovieVersionGroups();
      expect(groups.length).assertEqual(1);
      const versions: MediaItem[] = store.getMediaVersions(m4k.id);
      expect(versions.length).assertEqual(2);
    });

    it('T1_F15_groups_movies_by_normalized_title_and_year_without_tmdb', 0, () => {
      const store = AppStore.getInstance();
      const v1 = makeMediaItem('int_4k', 'Interstellar', 2014, 0, '4K');
      const v2 = makeMediaItem('int_1080', 'interstellar', 2014, 0, '1080P', 's2');
      store.mediaItems = [v1, v2];
      const groups = store.getMovieVersionGroups();
      expect(groups.length).assertEqual(1);
      expect(store.getMediaVersions(v1.id).length).assertEqual(2);
      expect(store.getMediaVersions(v2.id).length).assertEqual(2);
    });

    it('T1_F15_separates_movies_with_different_years_when_tmdb_is_zero', 0, () => {
      const store = AppStore.getInstance();
      const d1984 = makeMediaItem('dune_1984', 'Dune', 1984, 0, '1080P');
      const d2021 = makeMediaItem('dune_2021', 'Dune', 2021, 0, '4K');
      store.mediaItems = [d1984, d2021];
      const groups = store.getMovieVersionGroups();
      expect(groups.length).assertEqual(2);
      expect(store.getMediaVersions(d1984.id).length).assertEqual(1);
      expect(store.getMediaVersions(d2021.id).length).assertEqual(1);
    });

    it('T1_F15_excludes_episodes_and_tracks_from_movie_version_groups', 0, () => {
      const store = AppStore.getInstance();
      const mv = makeMediaItem('mv1', 'Solo Movie', 2023, 500, '4K', 's1', 'movie');
      const ep = makeMediaItem('ep1', 'Show E01', 2023, 501, '1080P', 's1', 'episode');
      const tr = makeMediaItem('tr1', 'OST Track', 2023, 0, 'AUDIO', 's1', 'track');
      store.mediaItems = [mv, ep, tr];
      const groups = store.getMovieVersionGroups();
      expect(groups.length).assertEqual(1);
    });

    it('T1_F15_get_media_versions_returns_all_variants_including_self', 0, () => {
      const store = AppStore.getInstance();
      const v1 = makeMediaItem('op_4k', 'Oppenheimer', 2023, 872585, '4K');
      const v2 = makeMediaItem('op_1080', 'Oppenheimer', 2023, 872585, '1080P');
      const v3 = makeMediaItem('op_720', 'Oppenheimer', 2023, 872585, '720P');
      store.mediaItems = [v1, v2, v3];
      const versions = store.getMediaVersions(v2.id);
      expect(versions.length).assertEqual(3);
      const ids: string[] = [];
      for (let i = 0; i < versions.length; i++) {
        ids.push(versions[i].id);
      }
      expect(ids.indexOf(v1.id) >= 0).assertTrue();
      expect(ids.indexOf(v2.id) >= 0).assertTrue();
      expect(ids.indexOf(v3.id) >= 0).assertTrue();
    });

    it('T1_F15_respects_vault_hidden_versions_when_locked', 0, () => {
      const store = AppStore.getInstance();
      const v1 = makeMediaItem('m_vis', 'Inception', 2010, 27205, '4K');
      const v2 = makeMediaItem('m_hid', 'Inception', 2010, 27205, '1080P');
      store.mediaItems = [v1, v2];
      store.vaultUnlocked = false;
      store.vaultEntries = [{
        id: 's1::movie::m_hid',
        sourceId: 's1',
        kind: 'movie',
        targetKey: 'm_hid',
        title: 'Inception',
        posterUrl: '',
        createdAt: 1000
      }];
      const versions = store.getMediaVersions(v1.id);
      expect(versions.length).assertEqual(1);
      expect(versions[0].id).assertEqual(v1.id);
    });

    // =========================================================================
    // F16: BDMV/ISO main playlist parsing (6 cases)
    // =========================================================================

    it('T1_F16_parse_mpls_single_clip_playlist', 0, () => {
      const mplsBytes = buildMplsBinary(['00001'], [45000 * 5400]); // 90 min
      const shortMenu = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00099'], [45000 * 30]));
      const parsed: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(mplsBytes);
      expect(parsed !== null).assertTrue();
      expect(JSON.stringify(parsed).includes('00001')).assertTrue();
      expect(DiscPlaylistParser.selectMainFeaturePlaylist([shortMenu, parsed]) === parsed).assertTrue();
    });

    it('T1_F16_parse_mpls_multi_clip_seamless_branching_playlist', 0, () => {
      const mplsBytes = buildMplsBinary(['00001', '00002', '00003'], [45000 * 1800, 45000 * 2400, 45000 * 1200]);
      const shorterSingle = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00009'], [45000 * 3000]));
      const parsed: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(mplsBytes);
      expect(parsed !== null).assertTrue();
      const serialized = JSON.stringify(parsed);
      expect(serialized.includes('00001')).assertTrue();
      expect(serialized.includes('00002')).assertTrue();
      expect(serialized.includes('00003')).assertTrue();
      expect(DiscPlaylistParser.selectMainFeaturePlaylist([shorterSingle, parsed]) === parsed).assertTrue();
    });

    it('T1_F16_select_main_feature_playlist_picks_longest_feature', 0, () => {
      const menuPlaylist = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00010'], [45000 * 30]));
      const mainPlaylist = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00001', '00002'], [45000 * 3600, 45000 * 3600]));
      const trailerPlaylist = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00020'], [45000 * 150]));
      const selected: MplsPlaylist | null = DiscPlaylistParser.selectMainFeaturePlaylist([
        menuPlaylist,
        mainPlaylist,
        trailerPlaylist
      ]);
      expect(selected !== null).assertTrue();
      expect(selected === mainPlaylist).assertTrue();
    });

    it('T1_F16_select_main_feature_single_playlist_returns_it', 0, () => {
      const only = DiscPlaylistParser.parseMplsPlaylist(buildMplsBinary(['00005'], [45000 * 3000]));
      const selected = DiscPlaylistParser.selectMainFeaturePlaylist([only]);
      expect(selected === only).assertTrue();
    });

    it('T1_F16_parse_iso_primary_volume_and_root_files', 0, async () => {
      const isoBuf = buildIso9660Image('BLURAY_DISC_VOL', [
        { name: '\u0000', isDir: true, extentLba: 18, size: 2048 },
        { name: '\u0001', isDir: true, extentLba: 18, size: 2048 },
        { name: 'MOVIE.MKV;1', isDir: false, extentLba: 20, size: 104857600 }
      ]);
      const reader = async (offset: number, length: number): Promise<ArrayBuffer> => {
        return isoBuf.slice(offset, offset + length);
      };
      const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(reader));
      expect(layout !== null).assertTrue();
      const layoutUpper = JSON.stringify(layout).toUpperCase();
      expect(layoutUpper.includes('BLURAY_DISC_VOL')).assertTrue();
      expect(layoutUpper.includes('MOVIE.MKV')).assertTrue();
    });

    it('T1_F16_parse_iso_bdmv_directory_layout', 0, async () => {
      const isoBuf = buildIso9660Image('DUNE_PART_TWO_UHD', [
        { name: '\u0000', isDir: true, extentLba: 18, size: 2048 },
        { name: '\u0001', isDir: true, extentLba: 18, size: 2048 },
        { name: 'BDMV', isDir: true, extentLba: 19, size: 2048 },
        { name: 'CERTIFICATE', isDir: true, extentLba: 20, size: 2048 }
      ]);
      const reader = async (offset: number, length: number): Promise<ArrayBuffer> => {
        return isoBuf.slice(offset, offset + length);
      };
      const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(reader));
      expect(layout !== null).assertTrue();
      const layoutUpper = JSON.stringify(layout).toUpperCase();
      expect(layoutUpper.includes('DUNE_PART_TWO_UHD')).assertTrue();
      expect(layoutUpper.includes('BDMV')).assertTrue();
      expect(layoutUpper.includes('CERTIFICATE')).assertTrue();
    });
  });
}
