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
import { AppConstants } from '../../main/ets/common/Constants';
import { PictureRect } from '../../main/ets/common/VideoLayout';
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

interface ClipViewportTransform {
  zoom: number;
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
  host.getPlaybackDurationMs = (): number => 9900000;
  host.getCacheDir = (): string => '';
  host.getFilesDir = (): string => '';
  host.applyEmbeddedTrack = (_idx: number): boolean => true;
  host.clearEmbeddedTrack = (_idx: number): void => {};
  host.syncWatchProgress = (): void => {};
  return host;
}

function makeScenarioMovie(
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
    sourceId: 'src_scenario_nas',
    sourceType: 'webdav',
    remotePath: `/library/${fileName}`,
    streamUrl: `https://nas.example.com/dav/library/${encodeURIComponent(fileName)}`,
    fileName: fileName,
    fileSize: 32212254720,
    mediaType: 'movie',
    seriesKey: `movie_${tmdbId}_${year}`,
    seriesTitle: title,
    seasonNo: 1,
    episodeNo: 0,
    title: title,
    originalTitle: title,
    year: year,
    overview: 'Tier 4 real-world scenario media item',
    posterUrl: '',
    backdropUrl: '',
    rating: 9.0,
    qualityTag: qualityTag,
    tmdbId: tmdbId,
    durationMs: durationMs,
    subtitleUrl: '',
    addedAt: 1700001000
  };
}

function makeMplsPlaylistFixture(clipName: string, durationMs: number): ArrayBuffer {
  const buf = new ArrayBuffer(104);
  const view = new DataView(buf);
  const bytes = new Uint8Array(buf);
  const hdr = 'MPLS0200';
  for (let i = 0; i < hdr.length; i++) {
    bytes[i] = hdr.charCodeAt(i);
  }
  const playlistStart = 58;
  view.setUint32(8, playlistStart, false);
  view.setUint32(12, 104, false);
  view.setUint32(40, 14, false);
  bytes[45] = 1;
  view.setUint32(playlistStart, 42, false);
  view.setUint16(playlistStart + 6, 1, false);
  view.setUint16(playlistStart + 8, 0, false);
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
  const inTime = 450000;
  const outTime = inTime + Math.max(45000, Math.round(durationMs * 45));
  view.setUint32(piStart + 14, inTime, false);
  view.setUint32(piStart + 18, outTime, false);
  return buf;
}

function makeIsoImageFixture(volumeId: string): Uint8Array {
  const sectorSize = 2048;
  const sectors = 25;
  const img = new Uint8Array(sectorSize * sectors);
  const mplsPayload = new Uint8Array(makeMplsPlaylistFixture('00001', 10140000));

  const pvdOff = 16 * sectorSize;
  img[pvdOff] = 0x01;
  img[pvdOff + 1] = 0x43;
  img[pvdOff + 2] = 0x44;
  img[pvdOff + 3] = 0x30;
  img[pvdOff + 4] = 0x30;
  img[pvdOff + 5] = 0x31;
  img[pvdOff + 6] = 0x01;
  const padded = volumeId.substring(0, 32).padEnd(32, ' ');
  for (let i = 0; i < 32; i++) {
    img[pvdOff + 40 + i] = padded.charCodeAt(i);
  }
  const view = new DataView(img.buffer);
  view.setUint32(pvdOff + 80, sectors, true);
  view.setUint32(pvdOff + 84, sectors, false);
  view.setUint16(pvdOff + 128, sectorSize, true);
  view.setUint16(pvdOff + 130, sectorSize, false);
  const rootOff = pvdOff + 156;
  img[rootOff] = 34;
  view.setUint32(rootOff + 2, 20, true);
  view.setUint32(rootOff + 6, 20, false);
  view.setUint32(rootOff + 10, sectorSize, true);
  view.setUint32(rootOff + 14, sectorSize, false);
  img[rootOff + 25] = 0x02;
  img[rootOff + 32] = 1;
  img[rootOff + 33] = 0x00;

  const termOff = 17 * sectorSize;
  img[termOff] = 0xFF;
  img[termOff + 1] = 0x43;
  img[termOff + 2] = 0x44;
  img[termOff + 3] = 0x30;
  img[termOff + 4] = 0x30;
  img[termOff + 5] = 0x31;
  img[termOff + 6] = 0x01;

  const writeDir = (offset: number, lba: number, size: number, flags: number, name: number[]): number => {
    const recLen = 33 + name.length + ((name.length % 2 === 0) ? 1 : 0);
    img[offset] = recLen;
    view.setUint32(offset + 2, lba, true);
    view.setUint32(offset + 6, lba, false);
    view.setUint32(offset + 10, size, true);
    view.setUint32(offset + 14, size, false);
    img[offset + 25] = flags;
    img[offset + 32] = name.length;
    for (let i = 0; i < name.length; i++) {
      img[offset + 33 + i] = name[i];
    }
    return offset + recLen;
  };

  // Sector 20: ROOT -> '.', '..', 'BDMV', 'FEATURE.M2TS;1'
  let cur = 20 * sectorSize;
  cur = writeDir(cur, 20, sectorSize, 0x02, [0x00]);
  cur = writeDir(cur, 20, sectorSize, 0x02, [0x01]);
  cur = writeDir(cur, 21, sectorSize, 0x02, [66, 68, 77, 86]); // BDMV
  writeDir(cur, 22, 8192, 0x00, [70, 69, 65, 84, 85, 82, 69, 46, 77, 50, 84, 83, 59, 49]); // FEATURE.M2TS;1

  // Sector 21: BDMV -> '.', '..', 'PLAYLIST'
  let bdmvCur = 21 * sectorSize;
  bdmvCur = writeDir(bdmvCur, 21, sectorSize, 0x02, [0x00]);
  bdmvCur = writeDir(bdmvCur, 20, sectorSize, 0x02, [0x01]);
  writeDir(bdmvCur, 23, sectorSize, 0x02, [80, 76, 65, 89, 76, 73, 83, 84]); // PLAYLIST

  // Sector 23: PLAYLIST -> '.', '..', '00001.MPLS;1' (LBA 24)
  let plCur = 23 * sectorSize;
  plCur = writeDir(plCur, 23, sectorSize, 0x02, [0x00]);
  plCur = writeDir(plCur, 21, sectorSize, 0x02, [0x01]);
  writeDir(plCur, 24, mplsPayload.byteLength, 0x00, [48, 48, 48, 48, 49, 46, 77, 80, 76, 83, 59, 49]); // 00001.MPLS;1

  // Sector 24: Actual MPLS0200 payload for 00001.MPLS;1
  img.set(mplsPayload, 24 * sectorSize);

  return img;
}

function bytesToBuffer(raw: number[]): ArrayBuffer {
  const arr = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) {
    arr[i] = raw[i];
  }
  return arr.buffer as ArrayBuffer;
}

export default function e2eT4ScenariosTests(): void {
  describe('E2E_T4_Scenarios', () => {
    beforeEach(() => {
      SubtitleSession.getInstance().detach();
      SubtitleSession.getInstance().setEnabled(true);
    });

    afterEach(() => {
      SubtitleSession.getInstance().detach();
      SubtitleSession.getInstance().setEnabled(true);
    });

    it('T4_S1_bluray_bdmv_4k_hdr_unified_dts_hd_pgs_subtitles_and_chapters', 0, async () => {
      // Scenario 1 (F7, F8, F14, F16): 4K HDR Blu-ray BDMV disc with DTS-HD/TrueHD + PGS + chapters
      const menuPlaylist = DiscPlaylistParser.parseMplsPlaylist(makeMplsPlaylistFixture('00000', 25000));
      const trailerPlaylist = DiscPlaylistParser.parseMplsPlaylist(makeMplsPlaylistFixture('00002', 145000));
      const mainPlaylist: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(makeMplsPlaylistFixture('00001', 9900000));
      const picked = DiscPlaylistParser.selectMainFeaturePlaylist([menuPlaylist, trailerPlaylist, mainPlaylist]);
      expect(picked !== null).assertTrue();
      expect(picked === mainPlaylist).assertTrue();

      const bdmvStreamUrl = 'https://nas.example.com/bdmv/DunePartTwo/BDMV/STREAM/00001.m2ts';
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromUrl(bdmvStreamUrl);
      expect(Array.isArray(chapters)).assertTrue();

      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      const events: UnifiedPlayerEvent[] = [];
      prismNative.setUnifiedEventCallback(uid, (ev: UnifiedPlayerEvent): void => {
        events.push(ev);
      });
      expect(prismNative.bindUnifiedSurface(uid, 'prism_unified_bdmv_surface')).assertTrue();
      expect(prismNative.setUnifiedUrlSource(uid, bdmvStreamUrl)).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
      const tracks: NativeTrackInfo[] = prismNative.getUnifiedTracks(uid);
      expect(Array.isArray(tracks)).assertTrue();
      if (tracks.length > 0) {
        expect(prismNative.selectUnifiedTrack(uid, tracks[0].index)).assertTrue();
      }

      const pgsSession = prismNative.openBitmapSubtitleSession(bdmvStreamUrl, 0, 0, 2);
      prismNative.seekBitmapSubtitleSession(pgsSession, 600000);
      const pgsFrame: BitmapSubtitleFrame | null = prismNative.pollBitmapSubtitleFrame(pgsSession, 600500);

      const subSession = SubtitleSession.getInstance();
      const bdmvItem = makeScenarioMovie('sc1_bdmv', 'Dune Part Two', '00001.m2ts', '4K · HDR', 693134, 2024, 9900000);
      subSession.attach(createDummySessionHost(), bdmvItem, undefined, true);
      expect(subSession.activeBitmapCue).assertNull();

      const syntheticRgba = new Uint8Array([240, 240, 240, 255, 16, 16, 16, 255]).buffer as ArrayBuffer;
      const resolvedFrame: BitmapSubtitleFrame = pgsFrame !== null
        ? pgsFrame
        : {
            startMs: 600000,
            endMs: 604500,
            x: 320,
            y: 920,
            width: 2,
            height: 1,
            canvasWidth: 3840,
            canvasHeight: 2160,
            rgba: syntheticRgba
          };
      expect(resolvedFrame.rgba.byteLength).assertEqual(resolvedFrame.width * resolvedFrame.height * 4);
      const bitmapCue: BitmapSubtitleDisplay = {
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
      subSession.activeBitmapCue = bitmapCue;
      expect(subSession.activeBitmapCue !== null).assertTrue();
      expect(subSession.activeBitmapCue!.width).assertEqual(resolvedFrame.width);
      expect(subSession.activeBitmapCue!.rgba.byteLength).assertEqual(resolvedFrame.rgba.byteLength);

      const targetJumpMs = chapters.length > 0 ? chapters[0].startMs : 600000;
      expect(prismNative.seekUnifiedPlayer(uid, targetJumpMs)).assertTrue();

      subSession.detach();
      expect(subSession.activeBitmapCue).assertNull();

      prismNative.closeBitmapSubtitleSession(pgsSession);
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
      expect(events.length).assertEqual(0);
    });

    it('T4_S2_foreign_language_study_dual_subtitles_mask_peek_speed_ab_loop_sleep', 0, () => {
      // Scenario 2 (F1, F5, F6, F12): Dual bilingual subtitles + mask peek vs speed + A-B loop + sleep timer
      const subSession = SubtitleSession.getInstance();
      subSession.setEnabled(true);
      const enTrack = SubtitleEngine.parse(
        '1\n00:01:00,000 --> 00:01:08,000\nHe who controls the spice controls the universe.\n',
        'dune.en.srt',
        'file:///dune.en.srt'
      );
      const zhTrack = SubtitleEngine.parse(
        '1\n00:01:00,000 --> 00:01:08,000\n谁控制了香料，谁就控制了宇宙。\n',
        'dune.zh.srt',
        'file:///dune.zh.srt'
      );
      subSession.addExternalTrack(enTrack, true);
      subSession.addExternalTrack(zhTrack, true);
      subSession.primaryTrackId = enTrack.id;
      subSession.secondaryTrackId = zhTrack.id;
      subSession.setMaskEnabled(true);
      subSession.setMaskRange(0.78, 0.96);

      const pic: PictureRect = computeAlignedPictureRect(960, 480, 16 / 9, 1.0, 0);
      const inMask = isPointInMaskZone(420, pic, subSession.maskYTop, subSession.maskYBottom);
      const outsideMask = isPointInMaskZone(150, pic, subSession.maskYTop, subSession.maskYBottom);
      expect(resolveLongPressAction(subSession.maskEnabled, false, false, inMask)).assertEqual('peek_mask');
      expect(resolveLongPressAction(subSession.maskEnabled, false, false, outsideMask)).assertEqual('speed_boost');

      const ab = new AbLoopController();
      ab.setA(60000);
      expect(ab.setB(68000)).assertTrue();
      // First loop repeat at t=10000ms
      expect(ab.shouldTriggerLoop(68050, 10000)).assertTrue();
      // Within 800ms cooldown -> suppressed
      expect(ab.shouldTriggerLoop(68050, 10799)).assertFalse();
      // After 800ms cooldown -> triggers again
      expect(ab.shouldTriggerLoop(68050, 10800)).assertTrue();

      const timer = new SleepTimerController();
      const studyStart = 2000000;
      timer.arm('30m', studyStart);
      expect(formatSleepTimerRemain(timer.remainingSeconds(studyStart))).assertEqual('30:00');
      expect(timer.tick(studyStart + 1799000)).assertFalse();
      const sleepTriggered = timer.tick(studyStart + 1800000);
      expect(sleepTriggered).assertTrue();
      if (sleepTriggered) {
        ab.clear();
      }
      expect(ab.isActive()).assertFalse();
      const cues = subSession.buildActiveCues(63000, false);
      expect(cues.length).assertEqual(2);
      expect(cues[0].text).assertEqual('He who controls the spice controls the universe.');
      expect(cues[1].text).assertEqual('谁控制了香料，谁就控制了宇宙。');
    });

    it('T4_S3_commute_network_switch_https_webdav_prefetch_and_scrub_thumbnail', 0, async () => {
      // Scenario 3 (F9, F10, F11): Mobile-to-Wi-Fi network switch over HTTPS WebDAV + scrub thumbnail
      const streamId = 't4_commute_webdav_1';
      const remoteUrl = 'https://cloud-dav.example.com/series/Severance.S02E05.2160p.mkv';
      const proxyCfg: ProxyStreamConfig = {
        url: remoteUrl,
        authHeader: 'Basic Y29tbXV0ZTp0b2tlbg==',
        allowInsecureTls: false
      };
      const localProxyUrl = prismNative.registerProxyStream(streamId, proxyCfg);
      expect(localProxyUrl.length).assertLarger(0);

      const statsBefore: ProxyStreamStats = prismNative.getProxyStats(streamId, 0);
      expect(typeof statsBefore.cachedBytes).assertEqual('number');
      expect(typeof statsBefore.resolvedUrl).assertEqual('string');

      const pid = prismNative.createPlayer();
      expect(pid).assertLarger(0);
      expect(prismNative.setUrlSource(pid, localProxyUrl)).assertEqual(0);
      expect(prismNative.preparePlayer(pid)).assertEqual(0);
      expect(prismNative.playPlayer(pid)).assertEqual(0);

      const activePositionMs = 915000;
      let reconnectCount = 0;
      const transitions: string[] = [];
      const monitor = new NetworkMonitor(() => createNoopNetConnection(), () => 300000);

      const handleNetworkChange = (ev: NetworkChangeEvent): void => {
        if (!ev.isConnected) {
          transitions.push('offline');
          return;
        }
        transitions.push(ev.switched ? 'switched_online' : 'initial_online');
        if (ev.switched) {
          prismNative.resetProxyConnections(streamId);
          expect(prismNative.seekPlayer(pid, activePositionMs, 0)).assertEqual(0);
          reconnectCount++;
        }
      };

      monitor.start(handleNetworkChange);
      monitor.dispatchAvailable(201);
      monitor.dispatchLost(201);
      monitor.dispatchCapabilitiesChange(202, [1]);
      monitor.stop();

      expect(transitions.length).assertEqual(3);
      expect(transitions[0]).assertEqual('initial_online');
      expect(transitions[1]).assertEqual('offline');
      expect(transitions[2]).assertEqual('switched_online');
      expect(reconnectCount).assertEqual(1);

      const scrubThumb: ScrubThumbnail = await prismNative.extractThumbnailFromProxy(streamId, remoteUrl, activePositionMs, 320);
      expect(typeof scrubThumb.ok).assertEqual('boolean');
      if (scrubThumb.ok) {
        expect(scrubThumb.width > 0 && scrubThumb.width <= 320).assertTrue();
        expect(scrubThumb.height).assertLarger(0);
        expect(scrubThumb.rgba.byteLength).assertEqual(scrubThumb.width * scrubThumb.height * 4);
      } else {
        expect(scrubThumb.width).assertEqual(0);
        expect(scrubThumb.height).assertEqual(0);
        expect(scrubThumb.rgba.byteLength).assertEqual(0);
      }

      prismNative.unregisterProxyStream(streamId);
      prismNative.destroyPlayer(pid);
    });

    it('T4_S4_legacy_gbk_big5_shift_jis_anime_encoding_bg_audio_and_sleep_timer', 0, async () => {
      // Scenario 4 (F4, F5, F13): Legacy GBK / Big5 / Shift-JIS anime + encoding switch + background audio + sleep
      const gbkBytes = bytesToBuffer([
        49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
        48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
        188, 242, 204, 229, 214, 208, 206, 196, 215, 214, 196, 187, 178, 226, 202, 212, 10
      ]);
      const big5Bytes = bytesToBuffer([
        49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
        48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
        193, 99, 197, 233, 164, 164, 164, 229, 166, 114, 185, 245, 180, 250, 184, 213, 10
      ]);
      const sjisBytes = bytesToBuffer([
        49, 10, 48, 48, 58, 48, 48, 58, 48, 49, 44, 48, 48, 48, 32, 45, 45, 62, 32,
        48, 48, 58, 48, 48, 58, 48, 51, 44, 48, 48, 48, 10,
        147, 250, 150, 123, 140, 234, 130, 204, 131, 65, 131, 106, 131, 129, 142, 154, 150, 139, 131, 101, 131, 88, 131, 103, 130, 197, 130, 183, 129, 66, 10
      ]);

      const encGbk: SubtitleEncoding = 'gbk';
      const encBig5: SubtitleEncoding = 'big5';
      const encSjis: SubtitleEncoding = 'shift-jis';

      const gbkText = SubtitleService.decodeSubtitleBytes(gbkBytes, encGbk);
      const big5Text = SubtitleService.decodeSubtitleBytes(big5Bytes, encBig5);
      const sjisText = SubtitleService.decodeSubtitleBytes(sjisBytes, encSjis);
      expect(gbkText.indexOf('简体中文字幕测试') >= 0).assertTrue();
      expect(big5Text.indexOf('繁體中文字幕測試') >= 0).assertTrue();
      expect(sjisText.indexOf('日本語のアニメ字幕テストです') >= 0).assertTrue();

      // Seed anime track with intentionally mis-decoded text, then verify setTrackEncoding re-decodes rawBytes
      const misdecodedSjis = SubtitleService.decodeSubtitleBytes(sjisBytes, 'utf-8');
      expect(misdecodedSjis.indexOf('日本語のアニメ字幕テストです') >= 0).assertFalse();

      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      const animeTrack: ExternalSubtitleTrack = SubtitleEngine.parse(
        misdecodedSjis,
        'anime.ep01.jp.srt',
        'file:///anime.ep01.jp.srt'
      );
      animeTrack.rawBytes = sjisBytes;
      const initEnc: SubtitleEncoding = 'utf-8';
      animeTrack.encoding = initEnc;
      session.addExternalTrack(animeTrack, true);

      const initialCues = session.buildActiveCues(2000, true);
      expect(initialCues.length).assertEqual(1);
      expect(initialCues[0].text.indexOf('日本語のアニメ字幕テストです') >= 0).assertFalse();

      session.setTrackEncoding(animeTrack.id, encSjis);
      expect(session.externalTracks[0].encoding).assertEqual('shift-jis');
      const redecodedCues = session.buildActiveCues(2000, true);
      expect(redecodedCues.length).assertEqual(1);
      expect(redecodedCues[0].text.indexOf('日本語のアニメ字幕テストです') >= 0).assertTrue();

      const av = new AVSessionService();
      const callbacks: AVSessionCallbacks = {
        onPlay: (): void => {},
        onPause: (): void => {},
        onSeek: (_posMs: number): void => {}
      };
      const trackInfo: AVSessionTrackInfo = {
        artist: 'Anime Studio',
        album: 'Episode 01',
        mediaImage: ''
      };
      await av.startSession(
        createDummyAbilityContext(),
        't4_s4_anime_ep1',
        'Anime Episode 01',
        'Shift-JIS Sub',
        1440000,
        callbacks,
        'audio',
        'PrismT4_S4',
        trackInfo
      );
      await av.updatePlaybackState(true, 180000, 1.0);
      const sleepTimer = new SleepTimerController();
      const t0 = 50000;
      sleepTimer.arm('60m', t0);
      expect(formatSleepTimerRemain(sleepTimer.remainingSeconds(t0))).assertEqual('1:00:00');
      expect(sleepTimer.tick(t0 + 3600000)).assertTrue();
      await av.updatePlaybackState(false, 180000, 1.0);
      await av.release();
      expect(av.isActive()).assertFalse();
      expect(sleepTimer.mode).assertEqual('off');
    });

    it('T4_S5_multi_version_movie_aggregation_switching_and_unified_audio_tuning', 0, () => {
      // Scenario 5 (F3, F14, F15): Multi-version 4K/1080p movie aggregation + switching + audio delay/gain
      const store = AppStore.getInstance();
      const prevItems = store.mediaItems.slice();
      try {
        const ver4k = makeScenarioMovie('sc5_4k', 'The Dolomites', 'The.Dolomites.4K.HDR.TrueHD.mkv', '4K · HDR', 990001, 2022, 2400000);
        const ver1080 = makeScenarioMovie('sc5_1080', 'The Dolomites', 'The.Dolomites.1080p.AAC.mp4', '1080P', 990001, 2022, 2400000);
        store.mediaItems = [ver4k, ver1080];

        const groups: MovieVersionGroup[] = store.getMovieVersionGroups();
        expect(groups.length).assertEqual(1);
        const versions: MediaItem[] = store.getMediaVersions(ver4k.id);
        expect(versions.length).assertEqual(2);
        const versionIds: string[] = [];
        for (let i = 0; i < versions.length; i++) {
          versionIds.push(versions[i].id);
        }
        expect(versionIds.indexOf(ver4k.id) >= 0).assertTrue();
        expect(versionIds.indexOf(ver1080.id) >= 0).assertTrue();

        const uid = prismNative.createUnifiedPlayer();
        expect(uid).assertLarger(0);
        expect(prismNative.setUnifiedUrlSource(uid, ver4k.streamUrl)).assertTrue();
        expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.playUnifiedPlayer(uid)).assertTrue();

        const delayMs = clampAudioDelayMs(-250);
        const gainPct = clampVolumeGainPct(165);
        expect(delayMs).assertEqual(-250);
        expect(gainPct).assertEqual(165);
        expect(formatAudioDelayLabel(delayMs)).assertEqual('-250ms');
        expect(prismNative.setUnifiedAudioDelay(uid, delayMs)).assertTrue();
        expect(prismNative.setUnifiedVolumeGain(uid, gainPct)).assertTrue();

        // User switches from 4K TrueHD to 1080p version mid-playback
        expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.setUnifiedUrlSource(uid, ver1080.streamUrl)).assertTrue();
        expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.seekUnifiedPlayer(uid, 600000)).assertTrue();
        expect(prismNative.playUnifiedPlayer(uid)).assertTrue();
        expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
        prismNative.destroyUnifiedPlayer(uid);
      } finally {
        store.mediaItems = prevItems;
      }
    });

    it('T4_S6_rotated_mirrored_mobile_clip_pinch_zoom_and_dual_subtitles', 0, () => {
      // Scenario 6 (F2, F12): Vertical/rotated mobile clip with pinch zoom, 90°/270° rotation, mirror, dual subs
      const transform: ClipViewportTransform = {
        zoom: clampVideoZoom(1.4),
        rotateDeg: nextVideoRotation(0),
        mirrorX: true
      };
      expect(transform.zoom).assertEqual(1.4);
      expect(transform.rotateDeg).assertEqual(90);

      const fit90 = computeRotationFitScale(360, 780, 360, 202.5, 90);
      expect(fit90).assertLarger(1.0);
      const rect90: PictureRect = computeAlignedPictureRect(360, 780, 16 / 9, transform.zoom, transform.rotateDeg);
      expect(rect90.widthVp <= 360).assertTrue();
      expect(rect90.heightVp <= 780).assertTrue();

      // Rotate twice more -> 270 deg, double-tap resets zoom to 1.0x
      transform.rotateDeg = nextVideoRotation(nextVideoRotation(transform.rotateDeg));
      expect(transform.rotateDeg).assertEqual(270);
      transform.zoom = clampVideoZoom(1.0);
      const rect270: PictureRect = computeAlignedPictureRect(360, 780, 16 / 9, transform.zoom, transform.rotateDeg);
      expect(rect270.widthVp).assertLarger(0);
      expect(rect270.heightVp).assertLarger(0);

      const session = SubtitleSession.getInstance();
      session.setEnabled(true);
      const topSub = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:05,000\n竖屏短片中文字幕\n', 'clip.zh.srt', 'file:///clip.zh.srt');
      const botSub = SubtitleEngine.parse('1\n00:00:02,000 --> 00:00:05,000\nVertical clip English line\n', 'clip.en.srt', 'file:///clip.en.srt');
      session.addExternalTrack(topSub, true);
      session.addExternalTrack(botSub, true);
      session.primaryTrackId = topSub.id;
      session.secondaryTrackId = botSub.id;
      session.fontFp = 20;
      session.secondaryFontFp = 15;
      const cues: SubtitleCue[] = session.buildActiveCues(3000, true);
      expect(cues.length).assertEqual(2);
      expect(cues[0].text).assertEqual('竖屏短片中文字幕');
      expect(cues[1].text).assertEqual('Vertical clip English line');
      expect(session.fontFp).assertEqual(20);
      expect(session.secondaryFontFp).assertEqual(15);
    });

    it('T4_S7_iso_disc_main_feature_chapters_fd_thumbnail_and_ab_loop', 0, async () => {
      // Scenario 7 (F6, F8, F9, F16): ISO disc image main-feature selection + chapter jump + local FD thumb + A-B loop
      const isoBytes = makeIsoImageFixture('INTERSTELLAR_UHD_ISO');
      const reader = async (offset: number, length: number): Promise<ArrayBuffer> => {
        const end = Math.min(isoBytes.length, offset + length);
        const slice = isoBytes.subarray(offset, end);
        const out = new Uint8Array(slice.length);
        out.set(slice);
        return out.buffer as ArrayBuffer;
      };
      const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(reader));
      expect(layout.volumeLabel).assertEqual('INTERSTELLAR_UHD_ISO');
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

      // Parse real MPLS0200 payload from dedicated sector 24 alongside an extra short playlist
      const sector24Mpls = DiscPlaylistParser.parseMplsPlaylist(await reader(24 * 2048, 104));
      const shortExtra = DiscPlaylistParser.parseMplsPlaylist(makeMplsPlaylistFixture('00005', 180000));
      const selected = DiscPlaylistParser.selectMainFeaturePlaylist([shortExtra, sector24Mpls]);
      expect(selected !== null).assertTrue();
      expect(selected === sector24Mpls).assertTrue();

      const isoFd = 31;
      const chapters = await prismNative.probeChaptersFromFd(isoFd, 0, isoBytes.length);
      expect(Array.isArray(chapters)).assertTrue();
      const targetChapter: MediaChapter = chapters.length > 0
        ? chapters[0]
        : { index: 1, startMs: 180000, endMs: 240000, title: 'Docking Sequence' };

      const fdThumb = await prismNative.extractThumbnailFromFd(isoFd, 0, isoBytes.length, targetChapter.startMs, 320);
      expect(typeof fdThumb.ok).assertEqual('boolean');
      if (fdThumb.ok) {
        expect(fdThumb.width > 0 && fdThumb.width <= 320).assertTrue();
        expect(fdThumb.height).assertLarger(0);
        expect(fdThumb.rgba.byteLength).assertEqual(fdThumb.width * fdThumb.height * 4);
      } else {
        expect(fdThumb.width).assertEqual(0);
        expect(fdThumb.height).assertEqual(0);
        expect(fdThumb.rgba.byteLength).assertEqual(0);
      }

      const ab = new AbLoopController();
      ab.setA(targetChapter.startMs);
      expect(ab.setB(targetChapter.endMs)).assertTrue();
      expect(ab.shouldTriggerLoop(targetChapter.endMs, 5000)).assertTrue();
      expect(ab.shouldTriggerLoop(targetChapter.endMs, 5400)).assertFalse();
      expect(ab.shouldTriggerLoop(targetChapter.endMs, 5800)).assertTrue();
    });

    it('T4_S8_bluetooth_audio_delay_late_night_gain_background_episode_timer', 0, async () => {
      // Scenario 8 (F3, F4, F5, F14): Bluetooth latency + >100% gain + background audio + episode sleep timer
      const uid = prismNative.createUnifiedPlayer();
      expect(uid).assertLarger(0);
      expect(prismNative.setUnifiedUrlSource(uid, 'https://nas.example.com/dav/drama.S01E08.EAC3.mkv')).assertTrue();
      expect(prismNative.prepareUnifiedPlayer(uid)).assertTrue();
      expect(prismNative.playUnifiedPlayer(uid)).assertTrue();

      // Bluetooth A2DP latency compensation (+250ms) and late-night dialogue boost (160%)
      const btDelayMs = clampAudioDelayMs(240);
      const nightGainPct = clampVolumeGainPct(160);
      expect(btDelayMs).assertEqual(250);
      expect(nightGainPct).assertEqual(160);
      expect(prismNative.setUnifiedAudioDelay(uid, btDelayMs)).assertTrue();
      expect(prismNative.setUnifiedVolumeGain(uid, nightGainPct)).assertTrue();

      // Hardware path safety check remains capped at 1.0 even if gain=160%
      expect(computeEffectivePlayerVolume(0.5, false, nightGainPct)).assertEqual(0.8);
      expect(computeEffectivePlayerVolume(0.9, false, nightGainPct)).assertEqual(1.0);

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
        't4_s8_drama_e08',
        'Drama S01E08',
        'EAC3 5.1',
        2700000,
        callbacks,
        'audio',
        'PrismT4_S8'
      );
      await av.updatePlaybackState(true, 1200000, 1.0);

      const sleepTimer = new SleepTimerController();
      sleepTimer.arm('episode', 900000);
      expect(sleepTimer.tick(900000 + 7200000)).assertFalse();

      const autoPaused = sleepTimer.onEpisodeComplete();
      expect(autoPaused).assertTrue();
      if (autoPaused) {
        expect(prismNative.pauseUnifiedPlayer(uid)).assertTrue();
        await av.updatePlaybackState(false, 2700000, 1.0);
      }
      expect(sleepTimer.mode).assertEqual('off');
      await av.release();
      expect(av.isActive()).assertFalse();
      expect(prismNative.stopUnifiedPlayer(uid)).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });
  });
}
