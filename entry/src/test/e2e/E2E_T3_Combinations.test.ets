import { describe, it, expect, beforeEach, afterEach } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import prismNative, {
  BitmapSubtitleFrame,
  MediaChapter,
  NativeTrackInfo,
  ProxyStreamConfig,
  ProxyStreamStats,
  ScrubThumbnail,
  UnifiedPlayerEvent
} from 'libprismplayer.so';
import {
  AbLoopController,
  clampAudioDelayMs,
  clampVideoZoom,
  clampVolumeGainPct,
  computeAlignedPictureRect,
  computeEffectivePlayerVolume,
  computeRotationFitScale,
  formatAudioDelayLabel,
  formatSleepTimerRemain,
  isPointInMaskZone,
  nextVideoRotation,
  resolveLongPressAction,
  SleepTimerController
} from '../../main/ets/common/PlayerControls';
import { PictureRect } from '../../main/ets/common/VideoLayout';
import { AppConstants } from '../../main/ets/common/Constants';
import { Formatters } from '../../main/ets/common/Formatters';
import {
  BitmapSubtitleDisplay,
  ExternalSubtitleTrack,
  MediaItem,
  MovieVersionGroup,
  SubtitleCue,
  SubtitleEncoding
} from '../../main/ets/common/Types';
import { AppStore } from '../../main/ets/services/AppStore';
import { AVSessionCallbacks, AVSessionService, AVSessionTrackInfo } from '../../main/ets/services/AVSessionService';
import {
  DiscPlaylistParser,
  IsoDiscLayout,
  MplsPlaylist
} from '../../main/ets/services/DiscPlaylistParser';
import { NetConnectionLike, NetworkChangeEvent, NetworkMonitor } from '../../main/ets/services/NetworkMonitor';
import { SubtitleEngine } from '../../main/ets/services/SubtitleEngine';
import { SubtitleService } from '../../main/ets/services/SubtitleService';
import { SubtitleSession, SubtitleSessionHost } from '../../main/ets/services/SubtitleSession';

interface TransformState {
  scale: number;
  rotateDeg: number;
  mirrorX: boolean;
}

function createDummyAbilityContext(): common.UIAbilityContext {
  return JSON.parse(
    `{"abilityInfo":{"bundleName":"${AppConstants.BUNDLE_NAME}","name":"EntryAbility"}}`
  ) as common.UIAbilityContext;
}

function createNoopNetConnection(): NetConnectionLike {
  return {
    onAvailable: (_cb: (netId: number) => void): void => {},
    onCapabilitiesChange: (_cb: (netId: number, bearerTypes: number[]) => void): void => {},
    onLost: (_cb: (netId: number) => void): void => {},
    onUnavailable: (_cb: () => void): void => {},
    register: (_cb: (error?: BusinessError) => void): void => {},
    unregister: (_cb: (error?: BusinessError) => void): void => {}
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

function makeMediaItem(
  id: string,
  title: string,
  fileName: string,
  qualityTag: string,
  tmdbId: number,
  year: number,
  durationMs: number
): MediaItem {
  return {
    id: id,
    sourceId: 'src_nas_1',
    sourceType: 'webdav',
    remotePath: `/movies/${fileName}`,
    streamUrl: `https://nas.example.com/dav/movies/${encodeURIComponent(fileName)}`,
    fileName: fileName,
    fileSize: 8589934592,
    mediaType: 'movie',
    seriesKey: `movie_${tmdbId}_${year}`,
    seriesTitle: title,
    seasonNo: 1,
    episodeNo: 0,
    title: title,
    originalTitle: title,
    year: year,
    overview: 'E2E test item',
    posterUrl: '',
    backdropUrl: '',
    rating: 8.5,
    qualityTag: qualityTag,
    tmdbId: tmdbId,
    durationMs: durationMs,
    subtitleUrl: '',
    addedAt: 1700000000
  };
}

function buildMplsBytes(clipName: string, durationMs: number): ArrayBuffer {
  const totalLen = 104;
  const buf = new ArrayBuffer(totalLen);
  const view = new DataView(buf);
  const bytes = new Uint8Array(buf);
  // Header: "MPLS0200"
  const magic = 'MPLS0200';
  for (let i = 0; i < magic.length; i++) {
    bytes[i] = magic.charCodeAt(i);
  }
  const playlistStart = 58;
  const markStart = 104;
  view.setUint32(8, playlistStart, false);
  view.setUint32(12, markStart, false);
  // AppInfoPlayList at offset 40 (length 14 -> ends at 58)
  view.setUint32(40, 14, false);
  bytes[45] = 1; // sequential playback
  // PlayList block at offset 58: length = 42, 1 PlayItem, 0 SubPath
  view.setUint32(playlistStart, 42, false);
  view.setUint16(playlistStart + 6, 1, false);
  view.setUint16(playlistStart + 8, 0, false);
  // PlayItem #0 at offset 68: length = 34
  const piStart = playlistStart + 10;
  view.setUint16(piStart, 34, false);
  const clip = clipName.substring(0, 5).padEnd(5, '0');
  for (let i = 0; i < 5; i++) {
    bytes[piStart + 2 + i] = clip.charCodeAt(i);
  }
  const codec = 'M2TS';
  for (let i = 0; i < 4; i++) {
    bytes[piStart + 7 + i] = codec.charCodeAt(i);
  }
  const inTime = 450000; // 10s @ 45kHz
  const outTime = inTime + Math.max(45000, Math.round(durationMs * 45));
  view.setUint32(piStart + 14, inTime, false);
  view.setUint32(piStart + 18, outTime, false);
  return buf;
}

function buildIsoDiscImage(volumeLabel: string): Uint8Array {
  const sectorSize = 2048;
  const totalSectors = 25;
  const disk = new Uint8Array(sectorSize * totalSectors);
  const mplsPayload = new Uint8Array(buildMplsBytes('00001', 6480000));

  const writePvdAt = (sector: number): void => {
    const off = sector * sectorSize;
    disk[off] = 0x01;
    disk[off + 1] = 0x43; // C
    disk[off + 2] = 0x44; // D
    disk[off + 3] = 0x30; // 0
    disk[off + 4] = 0x30; // 0
    disk[off + 5] = 0x31; // 1
    disk[off + 6] = 0x01;
    const label = volumeLabel.substring(0, 32).padEnd(32, ' ');
    for (let i = 0; i < 32; i++) {
      disk[off + 40 + i] = label.charCodeAt(i);
    }
    const view = new DataView(disk.buffer);
    view.setUint32(off + 80, totalSectors, true);
    view.setUint32(off + 84, totalSectors, false);
    view.setUint16(off + 128, sectorSize, true);
    view.setUint16(off + 130, sectorSize, false);
    // Root directory record at off + 156 (34 bytes), extent LBA = 20, size = 2048
    const rOff = off + 156;
    disk[rOff] = 34;
    view.setUint32(rOff + 2, 20, true);
    view.setUint32(rOff + 6, 20, false);
    view.setUint32(rOff + 10, sectorSize, true);
    view.setUint32(rOff + 14, sectorSize, false);
    disk[rOff + 25] = 0x02;
    disk[rOff + 32] = 1;
    disk[rOff + 33] = 0x00;
  };
  writePvdAt(16);
  // Sector 17: Volume Descriptor Set Terminator
  const termOff = 17 * sectorSize;
  disk[termOff] = 0xFF;
  disk[termOff + 1] = 0x43;
  disk[termOff + 2] = 0x44;
  disk[termOff + 3] = 0x30;
  disk[termOff + 4] = 0x30;
  disk[termOff + 5] = 0x31;
  disk[termOff + 6] = 0x01;

  // Sector 20: Root directory entries ('.', '..', 'BDMV', 'MOVIE.MKV;1')
  const writeDirRec = (
    offset: number,
    lba: number,
    size: number,
    flags: number,
    nameBytes: number[]
  ): number => {
    const recLen = 33 + nameBytes.length + ((nameBytes.length % 2 === 0) ? 1 : 0);
    disk[offset] = recLen;
    const view = new DataView(disk.buffer);
    view.setUint32(offset + 2, lba, true);
    view.setUint32(offset + 6, lba, false);
    view.setUint32(offset + 10, size, true);
    view.setUint32(offset + 14, size, false);
    disk[offset + 25] = flags;
    disk[offset + 32] = nameBytes.length;
    for (let i = 0; i < nameBytes.length; i++) {
      disk[offset + 33 + i] = nameBytes[i];
    }
    return offset + recLen;
  };

  let cur = 20 * sectorSize;
  cur = writeDirRec(cur, 20, sectorSize, 0x02, [0x00]);
  cur = writeDirRec(cur, 20, sectorSize, 0x02, [0x01]);
  cur = writeDirRec(cur, 21, sectorSize, 0x02, [66, 68, 77, 86]); // BDMV
  writeDirRec(cur, 22, 4096, 0x00, [77, 79, 86, 73, 69, 46, 77, 75, 86, 59, 49]); // MOVIE.MKV;1

  // Sector 21: BDMV directory entries ('PLAYLIST')
  let bdmvCur = 21 * sectorSize;
  bdmvCur = writeDirRec(bdmvCur, 21, sectorSize, 0x02, [0x00]);
  bdmvCur = writeDirRec(bdmvCur, 20, sectorSize, 0x02, [0x01]);
  writeDirRec(bdmvCur, 23, sectorSize, 0x02, [80, 76, 65, 89, 76, 73, 83, 84]); // PLAYLIST

  // Sector 23: PLAYLIST directory entry ('00001.MPLS;1' -> LBA 24)
  let plCur = 23 * sectorSize;
  plCur = writeDirRec(plCur, 23, sectorSize, 0x02, [0x00]);
  plCur = writeDirRec(plCur, 21, sectorSize, 0x02, [0x01]);
  writeDirRec(plCur, 24, mplsPayload.byteLength, 0x00, [48, 48, 48, 48, 49, 46, 77, 80, 76, 83, 59, 49]);

  // Sector 24: Actual MPLS0200 playlist bytes for 00001.MPLS;1
  disk.set(mplsPayload, 24 * sectorSize);

  return disk;
}

function makeBytesArrayBuffer(raw: number[]): ArrayBuffer {
  const u8 = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) {
    u8[i] = raw[i];
  }
  return u8.buffer as ArrayBuffer;
}

export default function e2eT3CombinationsTests(): void {
  describe('E2E_T3_Combinations', () => {
    beforeEach(() => {
      SubtitleSession.getInstance().detach();
      SubtitleSession.getInstance().setEnabled(true);
    });

    afterEach(() => {
      SubtitleSession.getInstance().detach();
      SubtitleSession.getInstance().setEnabled(true);
    });

    it('T3_01_F1_F6_F12_long_press_mask_peek_dual_subtitles_and_ab_loop', 0, () => {
      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      const zhTrack = SubtitleEngine.parse(
        '1\n00:00:10,000 --> 00:00:16,000\n第一句双语学习台词\n',
        'lesson.zh.srt',
        'file:///lesson.zh.srt'
      );
      const enTrack = SubtitleEngine.parse(
        '1\n00:00:10,000 --> 00:00:16,000\nFirst bilingual study line\n',
        'lesson.en.srt',
        'file:///lesson.en.srt'
      );
      session.addExternalTrack(zhTrack, true);
      session.addExternalTrack(enTrack, true);
      session.primaryTrackId = zhTrack.id;
      session.secondaryTrackId = enTrack.id;
      session.setMaskEnabled(true);
      session.setMaskRange(0.78, 0.96);

      const pic: PictureRect = computeAlignedPictureRect(800, 400, 16 / 9, 1.0, 0);
      const inMask = isPointInMaskZone(360, pic, session.maskYTop, session.maskYBottom);
      const outMask = isPointInMaskZone(120, pic, session.maskYTop, session.maskYBottom);
      expect(inMask).assertTrue();
      expect(outMask).assertFalse();
      expect(resolveLongPressAction(session.maskEnabled, false, false, inMask)).assertEqual('peek_mask');
      expect(resolveLongPressAction(session.maskEnabled, false, false, outMask)).assertEqual('speed_boost');

      const pid = prismNative.createPlayer();
      expect(pid).assertLarger(0);
      expect(prismNative.setPlayerRate(pid, 1.0)).assertEqual(0);

      const ab = new AbLoopController();
      ab.setA(10000);
      expect(ab.setB(16000)).assertTrue();
      const boostAction = resolveLongPressAction(session.maskEnabled, false, false, false);
      expect(boostAction).assertEqual('speed_boost');
      expect(AppConstants.PLAYBACK_RATES.indexOf(2.0) >= 0).assertTrue();
      expect(prismNative.setPlayerRate(pid, 2.0)).assertEqual(0);
      expect(ab.shouldTriggerLoop(16050, 2000)).assertTrue();
      // Cooldown (< 800ms) suppresses immediate re-trigger while speed boost is held
      expect(ab.shouldTriggerLoop(16100, 2500)).assertFalse();
      expect(ab.shouldTriggerLoop(16100, 2800)).assertTrue();
      // Release restores original playback rate without clearing A-B loop
      expect(prismNative.setPlayerRate(pid, 1.0)).assertEqual(0);
      expect(ab.isActive()).assertTrue();
      const cues = session.buildActiveCues(12000, true);
      expect(cues.length).assertEqual(2);
      expect(cues[0].text).assertEqual('第一句双语学习台词');
      expect(cues[1].text).assertEqual('First bilingual study line');
      prismNative.destroyPlayer(pid);
    });

    it('T3_02_F2_F12_pinch_zoom_rotate_mirror_with_dual_subtitles', 0, () => {
      const state: TransformState = {
        scale: clampVideoZoom(1.856),
        rotateDeg: nextVideoRotation(0),
        mirrorX: true
      };
      expect(state.scale).assertEqual(1.86);
      expect(state.rotateDeg).assertEqual(90);

      const fit90 = computeRotationFitScale(800, 400, 711.11, 400, state.rotateDeg);
      expect(fit90).assertLess(1.0);
      const rect90: PictureRect = computeAlignedPictureRect(800, 400, 16 / 9, state.scale, state.rotateDeg);
      expect(rect90.widthVp).assertLarger(0);
      expect(rect90.heightVp).assertLarger(0);
      expect(rect90.widthVp <= 800).assertTrue();
      expect(rect90.heightVp <= 400).assertTrue();

      state.rotateDeg = nextVideoRotation(nextVideoRotation(state.rotateDeg));
      expect(state.rotateDeg).assertEqual(270);
      const rect270: PictureRect = computeAlignedPictureRect(360, 780, 16 / 9, clampVideoZoom(0.5), state.rotateDeg);
      expect(isPointInMaskZone(rect270.topVp + rect270.heightVp * 0.85, rect270, 0.78, 0.96)).assertTrue();

      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      const pTrack = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:04,000\n主字幕内容\n', 'main.zh.srt', 'file:///main.zh.srt');
      const sTrack = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:04,000\nSecondary subtitle\n', 'sub.en.srt', 'file:///sub.en.srt');
      session.addExternalTrack(pTrack, true);
      session.addExternalTrack(sTrack, true);
      session.primaryTrackId = pTrack.id;
      session.secondaryTrackId = sTrack.id;
      session.fontFp = 24;
      session.secondaryFontFp = 16;
      session.primaryColorHex = '#FFFFFF';
      session.secondaryColorHex = '#FFEB3B';
      const cues = session.buildActiveCues(2500, true);
      expect(cues.length).assertEqual(2);
      expect(cues[0].text).assertEqual('主字幕内容');
      expect(cues[1].text).assertEqual('Secondary subtitle');
      expect(session.secondaryFontFp).assertEqual(16);
      expect(session.primaryColorHex).assertEqual('#FFFFFF');
      expect(session.secondaryColorHex).assertEqual('#FFEB3B');
    });

    it('T3_03_F10_F11_network_switch_reconnect_proxy_reset_and_resume', 0, () => {
      const cfg: ProxyStreamConfig = {
        url: 'https://webdav.example.com/4k/film.mkv',
        authHeader: 'Basic dGVzdDp0ZXN0',
        allowInsecureTls: false
      };
      const streamId = 't3_tls_stream_1';
      const proxyUrl = prismNative.registerProxyStream(streamId, cfg);
      expect(proxyUrl.length).assertLarger(0);

      const stats: ProxyStreamStats = prismNative.getProxyStats(streamId);
      expect(typeof stats.bytesServed).assertEqual('number');
      expect(typeof stats.resolvedUrl).assertEqual('string');

      const playerId = prismNative.createPlayer();
      expect(playerId).assertLarger(0);
      const savedPosMs = 245000;
      const reconnectEvents: boolean[] = [];
      let resetCalled = 0;

      const onNetChange = (ev: NetworkChangeEvent): void => {
        reconnectEvents.push(ev.isConnected);
        if (ev.isConnected && ev.switched) {
          prismNative.resetProxyConnections(streamId);
          resetCalled++;
          expect(prismNative.seekPlayer(playerId, savedPosMs, 0)).assertEqual(0);
        }
      };

      const monitor = new NetworkMonitor(() => createNoopNetConnection(), () => 100000);
      monitor.start(onNetChange);
      monitor.dispatchAvailable(101);
      monitor.dispatchLost(101);
      monitor.dispatchCapabilitiesChange(102, [1]);
      monitor.stop();

      expect(reconnectEvents.length).assertEqual(3);
      expect(reconnectEvents[0]).assertTrue();
      expect(reconnectEvents[1]).assertFalse();
      expect(reconnectEvents[2]).assertTrue();
      expect(resetCalled).assertEqual(1);
      prismNative.unregisterProxyStream(streamId);
      prismNative.destroyPlayer(playerId);
    });

    it('T3_04_F3_F5_F14_unified_player_audio_delay_gain_and_sleep_timer', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      expect(prismNative.bindUnifiedSurface(uid, 'prism_unified_surface_t3')).assertTrue();
      expect(prismNative.setUnifiedUrlSource(uid, 'https://nas.example.com/dav/dts_hd.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();

      const snappedDelay = clampAudioDelayMs(370);
      expect(snappedDelay).assertEqual(350);
      expect(formatAudioDelayLabel(snappedDelay)).assertEqual('+350ms');
      expect(prismNative.setUnifiedAudioDelay(uid, snappedDelay)).assertTrue();

      const clampedGain = clampVolumeGainPct(185.4);
      expect(clampedGain).assertEqual(185);
      expect(prismNative.setUnifiedVolumeGain(uid, clampedGain)).assertTrue();

      const timer = new SleepTimerController();
      const t0 = 500000;
      timer.arm('15m', t0);
      expect(formatSleepTimerRemain(timer.remainingSeconds(t0))).assertEqual('15:00');
      expect(timer.tick(t0 + 899000)).assertFalse();
      const shouldPause = timer.tick(t0 + 900000);
      expect(shouldPause).assertTrue();
      if (shouldPause) {
        expect(prismNative.pauseUnifiedPlayer(uid)).assertTrue();
      }
      expect(timer.mode).assertEqual('off');
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T3_05_F4_F5_F6_background_audio_avsession_sleep_episode_and_ab_loop', 0, async () => {
      const avSessionSvc = new AVSessionService();
      expect(avSessionSvc.isActive()).assertFalse();
      const callbacks: AVSessionCallbacks = {
        onPlay: (): void => {},
        onPause: (): void => {},
        onSeek: (_posMs: number): void => {},
        onNext: (): void => {},
        onPrevious: (): void => {},
        onStop: (): void => {}
      };
      const trackInfo: AVSessionTrackInfo = {
        artist: 'Composer',
        album: 'Episode OST',
        mediaImage: '',
        previousAssetId: 'ep0',
        nextAssetId: 'ep2'
      };
      await avSessionSvc.startSession(
        createDummyAbilityContext(),
        't3_05_ep1',
        'Background Episode',
        '1080P',
        2700000,
        callbacks,
        'audio',
        'PrismT3_05',
        trackInfo
      );
      await avSessionSvc.updatePlaybackState(true, 18000, 1.0);

      const ab = new AbLoopController();
      ab.setA(15000);
      expect(ab.setB(25000)).assertTrue();
      expect(ab.shouldTriggerLoop(25100, 3000)).assertTrue();

      const timer = new SleepTimerController();
      timer.arm('episode', 1000);
      expect(timer.tick(1000 + 3600000)).assertFalse();

      let isPlaying = true;
      if (timer.onEpisodeComplete()) {
        isPlaying = false;
        ab.clear();
        await avSessionSvc.updatePlaybackState(false, 25100, 1.0);
      }
      expect(isPlaying).assertFalse();
      expect(ab.isActive()).assertFalse();
      expect(timer.mode).assertEqual('off');
      await avSessionSvc.release();
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T3_06_F13_F15_F16_multi_version_bdmv_playlist_and_encoding_switch', 0, () => {
      const store = AppStore.getInstance();
      const prevItems = store.mediaItems.slice();
      try {
        const m4k = makeMediaItem('mv_4k', 'Interstellar', 'Interstellar.2014.2160p.BDMV.mkv', '4K · HDR', 157336, 2014, 10140000);
        const m1080 = makeMediaItem('mv_1080', 'Interstellar', 'Interstellar.2014.1080p.mkv', '1080P', 157336, 2014, 10140000);
        store.mediaItems = [m4k, m1080];

        const groups: MovieVersionGroup[] = store.getMovieVersionGroups();
        expect(groups.length).assertEqual(1);
        const versions: MediaItem[] = store.getMediaVersions(m4k.id);
        expect(versions.length).assertEqual(2);
        const versionIds: string[] = [];
        for (let i = 0; i < versions.length; i++) {
          versionIds.push(versions[i].id);
        }
        expect(versionIds.indexOf(m4k.id) >= 0).assertTrue();
        expect(versionIds.indexOf(m1080.id) >= 0).assertTrue();

        const shortTrailer = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00002', 90000));
        const mainFeature = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00001', 10140000));
        const picked: MplsPlaylist | null = DiscPlaylistParser.selectMainFeaturePlaylist([shortTrailer, mainFeature]);
        expect(picked !== null).assertTrue();
        expect(picked === mainFeature).assertTrue();

        // Genuine GBK SRT bytes -> seed with intentionally mis-decoded text before setTrackEncoding
        const gbkBytes = makeBytesArrayBuffer([
          49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
          48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
          188, 242, 204, 229, 214, 208, 206, 196, 215, 214, 196, 187, 178, 226, 202, 212, 10
        ]);
        const misdecoded = SubtitleService.decodeSubtitleBytes(gbkBytes, 'utf-8');
        expect(misdecoded.indexOf('简体中文字幕测试') >= 0).assertFalse();

        const session = SubtitleSession.getInstance();
        session.setEnabled(true);
        const track: ExternalSubtitleTrack = SubtitleEngine.parse(
          misdecoded,
          'interstellar.gbk.srt',
          'file:///interstellar.gbk.srt'
        );
        track.rawBytes = gbkBytes;
        const initEnc: SubtitleEncoding = 'utf-8';
        track.encoding = initEnc;
        session.addExternalTrack(track, true);

        const initialCues = session.buildActiveCues(2000, true);
        expect(initialCues.length).assertEqual(1);
        expect(initialCues[0].text.indexOf('简体中文字幕测试') >= 0).assertFalse();

        const targetEnc: SubtitleEncoding = 'gbk';
        session.setTrackEncoding(track.id, targetEnc);
        expect(session.externalTracks[0].encoding).assertEqual('gbk');
        const redecodedCues = session.buildActiveCues(2000, true);
        expect(redecodedCues.length).assertEqual(1);
        expect(redecodedCues[0].text.indexOf('简体中文字幕测试') >= 0).assertTrue();
      } finally {
        store.mediaItems = prevItems;
      }
    });

    it('T3_07_F7_F8_F9_chapters_scrub_thumbnail_and_bitmap_subtitle_seek', 0, async () => {
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromFd(12, 0, 1048576);
      expect(Array.isArray(chapters)).assertTrue();

      const thumb: ScrubThumbnail = await prismNative.extractThumbnailFromFd(12, 0, 1048576, 30000, 320);
      expect(typeof thumb.ok).assertEqual('boolean');
      if (thumb.ok) {
        expect(thumb.width > 0 && thumb.width <= 320).assertTrue();
        expect(thumb.height).assertLarger(0);
        expect(thumb.rgba.byteLength).assertEqual(thumb.width * thumb.height * 4);
      } else {
        expect(thumb.width).assertEqual(0);
        expect(thumb.height).assertEqual(0);
        expect(thumb.rgba.byteLength).assertEqual(0);
      }

      const bmSession = prismNative.openBitmapSubtitleSession(12, 0, 1048576, 3);
      expect(typeof bmSession).assertEqual('number');
      prismNative.seekBitmapSubtitleSession(bmSession, 30000);
      const frame: BitmapSubtitleFrame | null = prismNative.pollBitmapSubtitleFrame(bmSession, 30500);
      if (frame !== null) {
        expect(frame.width).assertLarger(0);
        expect(frame.height).assertLarger(0);
        expect(frame.rgba.byteLength).assertEqual(frame.width * frame.height * 4);
      }
      prismNative.closeBitmapSubtitleSession(bmSession);
    });

    it('T3_08_F1_F12_long_press_mask_zone_vs_speed_with_dual_bilingual_cues', 0, () => {
      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      const assBilingual = `[Script Info]
ScriptType: v4.00+
[V4+ Styles]
Format: Name, PrimaryColour, Bold, Italic, Alignment
Style: Default,&H00FFFFFF,0,0,2
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:05.00,0:00:09.00,Default,,0,0,0,,不要回头\\NDon't look back`;
      const t1 = SubtitleEngine.parse(assBilingual, 'bilingual.ass', 'file:///bilingual.ass');
      const t2 = SubtitleEngine.parse('1\n00:00:05,000 --> 00:00:09,000\n[Commentary] Scene 1\n', 'notes.en.srt', 'file:///notes.en.srt');
      session.addExternalTrack(t1, true);
      session.addExternalTrack(t2, true);
      session.primaryTrackId = t1.id;
      session.secondaryTrackId = t2.id;
      session.setMaskEnabled(true);
      session.setMaskRange(0.75, 0.95);

      const pic = computeAlignedPictureRect(1080, 540, 16 / 9, 1.0, 0);
      const actionBottom = resolveLongPressAction(
        session.maskEnabled,
        false,
        false,
        isPointInMaskZone(pic.topVp + pic.heightVp * 0.85, pic, session.maskYTop, session.maskYBottom)
      );
      const actionTop = resolveLongPressAction(
        session.maskEnabled,
        false,
        false,
        isPointInMaskZone(pic.topVp + pic.heightVp * 0.25, pic, session.maskYTop, session.maskYBottom)
      );
      expect(actionBottom).assertEqual('peek_mask');
      expect(actionTop).assertEqual('speed_boost');
      const activeCues = session.buildActiveCues(6000, true);
      expect(activeCues.length).assertEqual(2);
      expect(activeCues[1].text).assertEqual('[Commentary] Scene 1');
    });

    it('T3_09_F1_F6_long_press_speed_boost_3x_preserves_ab_loop', 0, () => {
      const ab = new AbLoopController();
      ab.setA(45000);
      expect(ab.setB(55000)).assertTrue();

      const pid = prismNative.createPlayer();
      expect(pid).assertLarger(0);
      const boostSetting = 3.0;
      const savedRate = 1.25;
      expect(prismNative.setPlayerRate(pid, savedRate)).assertEqual(0);

      const action = resolveLongPressAction(false, false, false, false);
      expect(action).assertEqual('speed_boost');
      expect(AppConstants.PLAYBACK_RATES.indexOf(boostSetting) >= 0).assertTrue();
      expect(prismNative.setPlayerRate(pid, boostSetting)).assertEqual(0);

      expect(ab.shouldTriggerLoop(55100, 10000)).assertTrue();
      // Release long press -> restore previous rate 1.25x
      expect(prismNative.setPlayerRate(pid, savedRate)).assertEqual(0);
      expect(ab.pointAMs).assertEqual(45000);
      expect(ab.pointBMs).assertEqual(55000);
      prismNative.destroyPlayer(pid);
    });

    it('T3_10_F2_F8_zoom_rotation_preserved_across_chapter_jump', 0, async () => {
      const transform: TransformState = {
        scale: clampVideoZoom(1.75),
        rotateDeg: nextVideoRotation(180),
        mirrorX: false
      };
      expect(transform.scale).assertEqual(1.75);
      expect(transform.rotateDeg).assertEqual(270);

      const chapters: MediaChapter[] = await prismNative.probeChaptersFromUrl('https://nas.example.com/dav/movie.mkv');
      const fallbackChapter: MediaChapter = { index: 1, startMs: 320000, endMs: 640000, title: 'Chapter 2' };
      const targetChapter = chapters.length > 0 ? chapters[0] : fallbackChapter;

      const pid = prismNative.createPlayer();
      expect(prismNative.seekPlayer(pid, targetChapter.startMs, 0)).assertEqual(0);
      prismNative.destroyPlayer(pid);

      const postRect = computeAlignedPictureRect(800, 400, 16 / 9, transform.scale, transform.rotateDeg);
      expect(postRect.widthVp).assertLarger(0);
      expect(postRect.heightVp).assertLarger(0);
      expect(transform.scale).assertEqual(1.75);
      expect(transform.rotateDeg).assertEqual(270);
    });

    it('T3_11_F2_F3_hardware_volume_cap_with_rotated_mirrored_layout', 0, () => {
      const rect = computeAlignedPictureRect(360, 780, 16 / 9, clampVideoZoom(2.2), nextVideoRotation(0));
      expect(rect.widthVp <= 360).assertTrue();
      expect(rect.heightVp <= 780).assertTrue();

      const hwMaxGain = clampVolumeGainPct(200);
      expect(hwMaxGain).assertEqual(200);
      // Hardware AVPlayer cannot exceed 1.0 renderer volume even when drawer gain is 200%
      const effectiveAtFull = computeEffectivePlayerVolume(1.0, false, hwMaxGain);
      const effectiveAtHalf = computeEffectivePlayerVolume(0.45, false, hwMaxGain);
      expect(effectiveAtFull).assertEqual(1.0);
      expect(effectiveAtHalf).assertEqual(0.9);
    });

    it('T3_12_F4_F14_background_audio_avsession_with_unified_pipeline', 0, async () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      expect(prismNative.setUnifiedUrlSource(uid, 'https://nas.example.com/dav/concert_truehd.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.setUnifiedRate(uid, 1.5)).assertTrue();

      const av = new AVSessionService();
      const callbacks: AVSessionCallbacks = {
        onPlay: (): void => {
          prismNative.playUnifiedPlayer(uid);
        },
        onPause: (): void => {
          prismNative.pauseUnifiedPlayer(uid);
        },
        onSeek: (posMs: number): void => {
          prismNative.seekUnifiedPlayer(uid, posMs);
        }
      };
      await av.startSession(
        createDummyAbilityContext(),
        't3_12_concert',
        'Concert TrueHD',
        '4K Remux',
        5400000,
        callbacks,
        'audio',
        'PrismT3_12'
      );
      await av.updatePlaybackState(true, 90000, 1.5);
      expect(prismNative.pauseUnifiedPlayer(uid)).assertTrue();
      await av.updatePlaybackState(false, 90000, 1.5);
      await av.release();

      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
      expect(av.isActive()).assertFalse();
    });

    it('T3_13_F6_F8_ab_loop_armed_from_chapter_boundaries', 0, () => {
      const ch1: MediaChapter = { index: 0, startMs: 120000, endMs: 185000, title: 'Opening' };
      const ch2: MediaChapter = { index: 1, startMs: 185000, endMs: 420000, title: 'Act I' };

      const ab = new AbLoopController();
      ab.setA(ch1.startMs);
      expect(ab.setB(ch1.endMs)).assertTrue();
      expect(ab.shouldTriggerLoop(ch1.endMs - 1, 1000)).assertFalse();
      expect(ab.shouldTriggerLoop(ch1.endMs, 1000)).assertTrue();

      // Moving A to chapter 2 start invalidates chapter 1's end B
      ab.setA(ch2.startMs);
      expect(ab.isActive()).assertFalse();
      expect(ab.setB(ch2.endMs)).assertTrue();
      expect(ab.shouldTriggerLoop(ch2.endMs, 2000)).assertTrue();
    });

    it('T3_14_F7_F14_unified_pipeline_with_pgs_bitmap_subtitle_overlay', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      expect(prismNative.bindUnifiedSurface(uid, 'prism_unified_pgs_surface')).assertTrue();
      expect(prismNative.setUnifiedUrlSource(uid, 'https://nas.example.com/dav/bluray_remux.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();

      const bmId = prismNative.openBitmapSubtitleSession('https://nas.example.com/dav/bluray_remux.mkv', 0, 0, 2);
      prismNative.seekBitmapSubtitleSession(bmId, 45000);
      const frame = prismNative.pollBitmapSubtitleFrame(bmId, 45100);

      const session = SubtitleSession.getInstance();
      const item = makeMediaItem('t3_14_pgs', 'Bluray Remux', 'bluray_remux.mkv', '4K · HDR', 40001, 2024, 7200000);
      session.attach(createDummySessionHost(), item, undefined, true);
      expect(session.activeBitmapCue).assertNull();

      const rgbaSample = new Uint8Array([255, 255, 255, 255, 0, 0, 0, 0]).buffer as ArrayBuffer;
      const resolvedFrame: BitmapSubtitleFrame = frame !== null
        ? frame
        : {
            startMs: 45000,
            endMs: 48000,
            x: 100,
            y: 900,
            width: 2,
            height: 1,
            canvasWidth: 1920,
            canvasHeight: 1080,
            rgba: rgbaSample
          };
      expect(resolvedFrame.rgba.byteLength).assertEqual(resolvedFrame.width * resolvedFrame.height * 4);
      const cueDisplay: BitmapSubtitleDisplay = {
        startMs: resolvedFrame.startMs,
        endMs: resolvedFrame.endMs,
        x: resolvedFrame.x,
        y: resolvedFrame.y,
        width: resolvedFrame.width,
        height: resolvedFrame.height,
        canvasWidth: resolvedFrame.canvasWidth,
        canvasHeight: resolvedFrame.canvasHeight,
        rgba: resolvedFrame.rgba
      };
      session.activeBitmapCue = cueDisplay;
      expect(session.activeBitmapCue !== null).assertTrue();
      expect(session.activeBitmapCue!.width).assertEqual(resolvedFrame.width);
      expect(session.activeBitmapCue!.height).assertEqual(resolvedFrame.height);
      expect(session.activeBitmapCue!.rgba.byteLength).assertEqual(resolvedFrame.rgba.byteLength);

      session.detach();
      expect(session.activeBitmapCue).assertNull();

      prismNative.closeBitmapSubtitleSession(bmId);
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T3_15_F8_F16_bdmv_main_playlist_selection_and_chapter_probe', 0, async () => {
      const menuList = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00000', 12000));
      const bonusList = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00003', 300000));
      const mainList = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00001', 6480000));

      const selected = DiscPlaylistParser.selectMainFeaturePlaylist([menuList, bonusList, mainList]);
      expect(selected !== null).assertTrue();
      expect(selected === mainList).assertTrue();

      const chapters = await prismNative.probeChaptersFromUrl('https://nas.example.com/bdmv/STREAM/00001.m2ts');
      expect(Array.isArray(chapters)).assertTrue();
    });

    it('T3_16_F9_F10_proxy_tls_prefetch_and_cache_only_thumbnail', 0, async () => {
      const streamId = 't3_proxy_thumb_1';
      const url = 'https://dav.example.com/4k/feature.mp4';
      const cfg: ProxyStreamConfig = {
        url: url,
        authHeader: 'Bearer tok_123',
        allowInsecureTls: false
      };
      const localProxyUrl = prismNative.registerProxyStream(streamId, cfg);
      expect(localProxyUrl.length).assertLarger(0);
      const stats = prismNative.getProxyStats(streamId, 0);
      expect(typeof stats.bufferedAheadBytes).assertEqual('number');
      expect(typeof stats.diskCacheBytes).assertEqual('number');

      const thumb = await prismNative.extractThumbnailFromProxy(streamId, url, 120000, 320);
      expect(typeof thumb.ok).assertEqual('boolean');
      if (thumb.ok) {
        expect(thumb.width > 0 && thumb.width <= 320).assertTrue();
        expect(thumb.height).assertLarger(0);
        expect(thumb.rgba.byteLength).assertEqual(thumb.width * thumb.height * 4);
      } else {
        expect(thumb.width).assertEqual(0);
        expect(thumb.height).assertEqual(0);
        expect(thumb.rgba.byteLength).assertEqual(0);
      }
      prismNative.unregisterProxyStream(streamId);
    });

    it('T3_17_F9_F16_iso_main_feature_fd_and_local_scrub_thumbnail', 0, async () => {
      const isoDisk = buildIsoDiscImage('DUNE_PART_TWO_UHD');
      const reader = async (offset: number, length: number): Promise<ArrayBuffer> => {
        const end = Math.min(isoDisk.length, offset + length);
        const slice = isoDisk.subarray(offset, end);
        const out = new Uint8Array(slice.length);
        out.set(slice);
        return out.buffer as ArrayBuffer;
      };
      const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(reader));
      expect(layout.volumeLabel).assertEqual('DUNE_PART_TWO_UHD');
      expect(layout.hasBdmv).assertTrue();
      expect(layout.entries.length >= 2).assertTrue();

      let foundBdmvDir = false;
      for (let i = 0; i < layout.entries.length; i++) {
        const entry = layout.entries[i];
        const upper = entry.name.toUpperCase();
        if (upper === 'BDMV') {
          foundBdmvDir = true;
          expect(entry.isDir).assertTrue();
        } else if (upper.indexOf('00001.MPLS') >= 0) {
          expect(entry.isDir).assertFalse();
          expect(entry.size).assertEqual(104);
        }
      }
      expect(foundBdmvDir).assertTrue();

      // Verify dedicated file sector 24 holds valid MPLS0200 main playlist bytes
      const sector24Buf = await reader(24 * 2048, 104);
      const sector24Playlist: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(sector24Buf);
      expect(DiscPlaylistParser.selectMainFeaturePlaylist([sector24Playlist]) === sector24Playlist).assertTrue();

      const thumb = await prismNative.extractThumbnailFromFd(21, 0, isoDisk.length, 60000, 240);
      expect(typeof thumb.ok).assertEqual('boolean');
      if (thumb.ok) {
        expect(thumb.width > 0 && thumb.width <= 240).assertTrue();
        expect(thumb.height).assertLarger(0);
        expect(thumb.rgba.byteLength).assertEqual(thumb.width * thumb.height * 4);
      } else {
        expect(thumb.width).assertEqual(0);
        expect(thumb.height).assertEqual(0);
        expect(thumb.rgba.byteLength).assertEqual(0);
      }
    });

    it('T3_18_F11_F14_network_reconnect_seek_on_unified_player', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      const events: UnifiedPlayerEvent[] = [];
      prismNative.setUnifiedEventCallback(uid, (ev: UnifiedPlayerEvent): void => {
        events.push(ev);
      });
      expect(prismNative.setUnifiedUrlSource(uid, 'https://nas.example.com/dav/remux.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();

      const resumePositionMs = 512000;
      let soughtToMs = -1;
      const monitor = new NetworkMonitor(() => createNoopNetConnection(), () => 200000);
      const handleNetEvent = (ev: NetworkChangeEvent): void => {
        if (ev.isConnected && ev.switched) {
          prismNative.resetProxyConnections('t3_unified_stream');
          expect(prismNative.seekUnifiedPlayer(uid, resumePositionMs)).assertTrue();
          soughtToMs = resumePositionMs;
        }
      };

      monitor.start(handleNetEvent);
      monitor.dispatchAvailable(11);
      monitor.dispatchLost(11);
      expect(soughtToMs).assertEqual(-1);
      monitor.dispatchAvailable(12);
      expect(soughtToMs).assertEqual(resumePositionMs);
      monitor.stop();

      expect(events.length).assertEqual(0);
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T3_19_F12_F13_dual_subtitles_with_independent_encodings', 0, () => {
      const gbkBytes = makeBytesArrayBuffer([
        49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
        48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
        188, 242, 204, 229, 214, 208, 206, 196, 215, 214, 196, 187, 178, 226, 202, 212, 10
      ]);
      const utf8Bytes = makeBytesArrayBuffer([
        49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
        48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
        69, 110, 103, 108, 105, 115, 104, 32, 83, 117, 98, 116, 105, 116, 108, 101, 10
      ]);

      // Seed Chinese track with intentionally mis-decoded text (NOT GBK)
      const misdecodedZh = SubtitleService.decodeSubtitleBytes(gbkBytes, 'utf-8');
      expect(misdecodedZh.indexOf('简体中文字幕测试') >= 0).assertFalse();
      const encUtf8: SubtitleEncoding = 'utf-8';
      const enText = SubtitleService.decodeSubtitleBytes(utf8Bytes, encUtf8);
      expect(enText.indexOf('English Subtitle') >= 0).assertTrue();

      const zhTrack = SubtitleEngine.parse(misdecodedZh, 'movie.chs.srt', 'file:///movie.chs.srt');
      zhTrack.rawBytes = gbkBytes;
      const initZhEnc: SubtitleEncoding = 'utf-8';
      zhTrack.encoding = initZhEnc;
      const enTrack = SubtitleEngine.parse(enText, 'movie.eng.srt', 'file:///movie.eng.srt');
      enTrack.rawBytes = utf8Bytes;
      enTrack.encoding = encUtf8;

      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      session.addExternalTrack(zhTrack, true);
      session.addExternalTrack(enTrack, true);
      session.primaryTrackId = zhTrack.id;
      session.secondaryTrackId = enTrack.id;

      const beforeActive: SubtitleCue[] = session.buildActiveCues(2000, true);
      expect(beforeActive.length).assertEqual(2);
      expect(beforeActive[0].text.indexOf('简体中文字幕测试') >= 0).assertFalse();

      const gbkTarget: SubtitleEncoding = 'gbk';
      session.setTrackEncoding(zhTrack.id, gbkTarget);
      session.setTrackEncoding(enTrack.id, encUtf8);

      let zhTrackAfter: ExternalSubtitleTrack | null = null;
      let enTrackAfter: ExternalSubtitleTrack | null = null;
      for (let i = 0; i < session.externalTracks.length; i++) {
        if (session.externalTracks[i].id === zhTrack.id) {
          zhTrackAfter = session.externalTracks[i];
        } else if (session.externalTracks[i].id === enTrack.id) {
          enTrackAfter = session.externalTracks[i];
        }
      }
      expect(zhTrackAfter !== null).assertTrue();
      expect(enTrackAfter !== null).assertTrue();
      expect(zhTrackAfter!.encoding).assertEqual('gbk');
      expect(enTrackAfter!.encoding).assertEqual('utf-8');

      const active: SubtitleCue[] = session.buildActiveCues(2000, true);
      expect(active.length).assertEqual(2);
      expect(active[0].text.indexOf('简体中文字幕测试') >= 0).assertTrue();
      expect(active[1].text.indexOf('English Subtitle') >= 0).assertTrue();
    });

    it('T3_20_F14_F15_multi_version_switch_rebinds_unified_player', 0, () => {
      const store = AppStore.getInstance();
      const prevItems = store.mediaItems.slice();
      try {
        const v4k = makeMediaItem('v_4k', 'Blade Runner 2049', 'Blade.Runner.2049.2017.2160p.TrueHD.mkv', '4K · HDR', 335984, 2017, 9780000);
        const v1080 = makeMediaItem('v_1080', 'Blade Runner 2049', 'Blade.Runner.2049.2017.1080p.AAC.mp4', '1080P', 335984, 2017, 9780000);
        store.mediaItems = [v4k, v1080];

        const groups: MovieVersionGroup[] = store.getMovieVersionGroups();
        expect(groups.length).assertEqual(1);
        const versions: MediaItem[] = store.getMediaVersions(v4k.id);
        expect(versions.length).assertEqual(2);
        const versionIds: string[] = [];
        for (let i = 0; i < versions.length; i++) {
          versionIds.push(versions[i].id);
        }
        expect(versionIds.indexOf(v4k.id) >= 0).assertTrue();
        expect(versionIds.indexOf(v1080.id) >= 0).assertTrue();

        const route4k = Formatters.selectDecodeEngine(v4k, true, AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS);
        expect(route4k.engine !== 'native_hw').assertTrue();
        const route1080 = Formatters.selectDecodeEngine(v1080, true, AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS);
        expect(route1080.engine).assertEqual('native_hw');

        const uid = prismNative.createUnifiedPlayer();
        expect(uid).assertLarger(0);
        expect(prismNative.setUnifiedUrlSource(uid, v4k.streamUrl)).assertTrue();
        expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
        const tracks: NativeTrackInfo[] = prismNative.getUnifiedTracks(uid);
        expect(Array.isArray(tracks)).assertTrue();
        if (tracks.length > 0) {
          expect(prismNative.selectUnifiedTrack(uid, tracks[0].index)).assertTrue();
        }

        // Switch to 1080p version at same position
        expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.setUnifiedUrlSource(uid, v1080.streamUrl)).assertTrue();
        expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.seekUnifiedPlayer(uid, 420000)).assertTrue();
        expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
        prismNative.destroyUnifiedPlayer(uid);
      } finally {
        store.mediaItems = prevItems;
      }
    });

    it('T3_21_F15_F16_multi_version_aggregation_with_bdmv_iso_discs', 0, async () => {
      const store = AppStore.getInstance();
      const prevItems = store.mediaItems.slice();
      try {
        const isoItem = makeMediaItem('disc_iso', 'Oppenheimer', 'Oppenheimer.2023.UHD.iso', '4K · ISO', 872585, 2023, 10800000);
        const mkvItem = makeMediaItem('disc_mkv', 'Oppenheimer', 'Oppenheimer.2023.1080p.WEB-DL.mkv', '1080P', 872585, 2023, 10800000);
        store.mediaItems = [isoItem, mkvItem];

        const groups: MovieVersionGroup[] = store.getMovieVersionGroups();
        expect(groups.length).assertEqual(1);
        const versions: MediaItem[] = store.getMediaVersions(isoItem.id);
        expect(versions.length).assertEqual(2);
        const versionIds: string[] = [];
        for (let i = 0; i < versions.length; i++) {
          versionIds.push(versions[i].id);
        }
        expect(versionIds.indexOf(isoItem.id) >= 0).assertTrue();
        expect(versionIds.indexOf(mkvItem.id) >= 0).assertTrue();

        const isoDisk = buildIsoDiscImage('OPPENHEIMER_UHD');
        const reader = async (offset: number, length: number): Promise<ArrayBuffer> => {
          const slice = isoDisk.subarray(offset, Math.min(isoDisk.length, offset + length));
          const out = new Uint8Array(slice.length);
          out.set(slice);
          return out.buffer as ArrayBuffer;
        };
        const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(reader));
        expect(layout.volumeLabel).assertEqual('OPPENHEIMER_UHD');
        expect(layout.hasBdmv).assertTrue();
        expect(layout.entries.length >= 2).assertTrue();

        const p1 = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00001', 10800000));
        const p2 = DiscPlaylistParser.parseMplsPlaylist(buildMplsBytes('00002', 180000));
        const main = DiscPlaylistParser.selectMainFeaturePlaylist([p2, p1]);
        expect(main !== null).assertTrue();
        expect(main === p1).assertTrue();
      } finally {
        store.mediaItems = prevItems;
      }
    });
  });
}
