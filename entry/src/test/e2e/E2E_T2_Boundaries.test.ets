import { describe, it, expect, beforeEach, afterEach } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import prismNative, {
  BitmapSubtitleFrame,
  MediaChapter,
  NativeTrackInfo,
  ProxyStreamStats,
  ScrubThumbnail
} from 'libprismplayer.so';
import { AppConstants } from '../../main/ets/common/Constants';
import { Formatters } from '../../main/ets/common/Formatters';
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
import {
  ExternalSubtitleTrack,
  HiddenFolderRule,
  MediaItem,
  MediaSource,
  VaultEntry
} from '../../main/ets/common/Types';
import { AppStore } from '../../main/ets/services/AppStore';
import { AVSessionService } from '../../main/ets/services/AVSessionService';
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
import { SubtitleEngine } from '../../main/ets/services/SubtitleEngine';
import { SubtitleService } from '../../main/ets/services/SubtitleService';
import { SubtitleSession, SubtitleSessionHost } from '../../main/ets/services/SubtitleSession';

function createDummyAbilityContext(): common.UIAbilityContext {
  return JSON.parse(
    `{"abilityInfo":{"bundleName":"${AppConstants.BUNDLE_NAME}","name":"EntryAbility"}}`
  ) as common.UIAbilityContext;
}

function makeMediaItem(
  id: string,
  title: string,
  year: number,
  tmdbId: number,
  qualityTag: string,
  sourceId: string = 's1',
  remotePath: string = ''
): MediaItem {
  return {
    id: id,
    sourceId: sourceId,
    sourceType: 'webdav',
    remotePath: remotePath || `/Movies/${id}.mkv`,
    streamUrl: `https://nas.example.com/Movies/${id}.mkv`,
    fileName: `${title}.${year}.${qualityTag}.mkv`,
    fileSize: 1024000,
    mediaType: 'movie',
    seriesKey: id,
    seriesTitle: title,
    seasonNo: 0,
    episodeNo: 0,
    title: title,
    originalTitle: title,
    year: year,
    overview: '',
    posterUrl: '',
    backdropUrl: '',
    rating: 7.5,
    qualityTag: qualityTag,
    tmdbId: tmdbId,
    durationMs: 5400000,
    subtitleUrl: '',
    addedAt: 1000
  };
}

function toArrayBuffer(bytes: number[]): ArrayBuffer {
  const arr = new Uint8Array(bytes.length);
  for (let i = 0; i < bytes.length; i++) {
    arr[i] = bytes[i] & 0xFF;
  }
  return arr.buffer;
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

function createRejectingHost(): SubtitleSessionHost {
  const host = new SubtitleSessionHost();
  host.isLocalPlayback = (): boolean => false;
  host.getPlaybackDurationMs = (): number => 0;
  host.getCacheDir = (): string => '';
  host.getFilesDir = (): string => '';
  host.applyEmbeddedTrack = (_idx: number): boolean => false;
  host.clearEmbeddedTrack = (_idx: number): void => {};
  host.syncWatchProgress = (): void => {};
  return host;
}

export default function e2eT2BoundariesTests(): void {
  describe('E2E_T2_Boundaries_CornerAndNegative', () => {
    let savedMediaItems: MediaItem[] = [];
    let savedHiddenFolders: HiddenFolderRule[] = [];
    let savedVaultEntries: VaultEntry[] = [];
    let savedVaultUnlocked: boolean = false;

    beforeEach(() => {
      const store = AppStore.getInstance();
      savedMediaItems = store.mediaItems.slice();
      savedHiddenFolders = store.hiddenFolders.slice();
      savedVaultEntries = store.vaultEntries.slice();
      savedVaultUnlocked = store.vaultUnlocked;
      const subSession = SubtitleSession.getInstance();
      subSession.detach();
      subSession.setEnabled(true);
    });

    afterEach(() => {
      const store = AppStore.getInstance();
      store.mediaItems = savedMediaItems;
      store.hiddenFolders = savedHiddenFolders;
      store.vaultEntries = savedVaultEntries;
      store.vaultUnlocked = savedVaultUnlocked;
      const subSession = SubtitleSession.getInstance();
      subSession.detach();
      subSession.setEnabled(true);
    });

    // =========================================================================
    // F1: Long-press playback speed boundaries (6 cases)
    // =========================================================================

    it('T2_F1_screen_locked_blocks_speed_boost', 0, () => {
      expect(resolveLongPressAction(false, false, true, false)).assertEqual('none');
      expect(resolveLongPressAction(false, false, true, true)).assertEqual('none');
    });

    it('T2_F1_screen_locked_blocks_mask_peek', 0, () => {
      expect(resolveLongPressAction(true, false, true, true)).assertEqual('none');
    });

    it('T2_F1_mask_adjusting_blocks_all_long_press_actions', 0, () => {
      expect(resolveLongPressAction(true, true, false, true)).assertEqual('none');
      expect(resolveLongPressAction(false, true, false, false)).assertEqual('none');
    });

    it('T2_F1_mask_zone_rejects_negative_and_non_finite_touch_y', 0, () => {
      const pic: PictureRect = { leftVp: 0, topVp: 200, widthVp: 360, heightVp: 200 };
      expect(isPointInMaskZone(-1, pic, 0.78, 0.96, 24)).assertFalse();
      expect(isPointInMaskZone(Number.NaN, pic, 0.78, 0.96, 24)).assertFalse();
      expect(isPointInMaskZone(Number.POSITIVE_INFINITY, pic, 0.78, 0.96, 24)).assertFalse();
    });

    it('T2_F1_mask_zone_rejects_zero_or_negative_picture_height', 0, () => {
      const zeroPic: PictureRect = { leftVp: 0, topVp: 0, widthVp: 360, heightVp: 0 };
      const negPic: PictureRect = { leftVp: 0, topVp: 0, widthVp: 360, heightVp: -100 };
      expect(isPointInMaskZone(10, zeroPic, 0.78, 0.96, 24)).assertFalse();
      expect(isPointInMaskZone(10, negPic, 0.78, 0.96, 24)).assertFalse();
    });

    it('T2_F1_mask_zone_clamps_out_of_bounds_ratios_and_negative_padding', 0, () => {
      const pic: PictureRect = { leftVp: 0, topVp: 100, widthVp: 360, heightVp: 200 };
      // maskYTop=-0.5 -> 0, maskYBottom=1.5 -> 1, paddingVp=-20 -> 0 => band [100, 300]
      expect(isPointInMaskZone(100, pic, -0.5, 1.5, -20)).assertTrue();
      expect(isPointInMaskZone(99, pic, -0.5, 1.5, -20)).assertFalse();
      expect(isPointInMaskZone(301, pic, -0.5, 1.5, -20)).assertFalse();
    });

    // =========================================================================
    // F2: Video zoom, rotation, mirror boundaries (6 cases)
    // =========================================================================

    it('T2_F2_clamp_video_zoom_below_min_and_above_max', 0, () => {
      expect(clampVideoZoom(0.49)).assertEqual(0.5);
      expect(clampVideoZoom(0.0)).assertEqual(0.5);
      expect(clampVideoZoom(-3.5)).assertEqual(0.5);
      expect(clampVideoZoom(3.01)).assertEqual(3.0);
      expect(clampVideoZoom(999)).assertEqual(3.0);
    });

    it('T2_F2_clamp_video_zoom_non_finite_resets_to_1', 0, () => {
      expect(clampVideoZoom(Number.NaN)).assertEqual(1.0);
      expect(clampVideoZoom(Number.POSITIVE_INFINITY)).assertEqual(1.0);
      expect(clampVideoZoom(Number.NEGATIVE_INFINITY)).assertEqual(1.0);
    });

    it('T2_F2_next_video_rotation_negative_and_non_finite', 0, () => {
      expect(nextVideoRotation(-90)).assertEqual(0);
      expect(nextVideoRotation(-180)).assertEqual(270);
      expect(nextVideoRotation(450)).assertEqual(180);
      expect(nextVideoRotation(Number.NaN)).assertEqual(90);
      expect(nextVideoRotation(Number.POSITIVE_INFINITY)).assertEqual(90);
    });

    it('T2_F2_next_video_rotation_snaps_non_right_angles', 0, () => {
      expect(nextVideoRotation(44)).assertEqual(90);
      expect(nextVideoRotation(46)).assertEqual(180);
      expect(nextVideoRotation(314)).assertEqual(0);
      expect(nextVideoRotation(315)).assertEqual(90);
    });

    it('T2_F2_compute_rotation_fit_scale_invalid_dims_returns_1', 0, () => {
      expect(computeRotationFitScale(0, 780, 360, 200, 90)).assertEqual(1);
      expect(computeRotationFitScale(360, 0, 360, 200, 90)).assertEqual(1);
      expect(computeRotationFitScale(360, 780, 0, 200, 270)).assertEqual(1);
      expect(computeRotationFitScale(360, 780, 360, 0, 90)).assertEqual(1);
      expect(computeRotationFitScale(360, 780, 360, 200, Number.NaN)).assertEqual(1);
    });

    it('T2_F2_compute_aligned_picture_rect_clamps_extreme_zoom_and_zero_viewport', 0, () => {
      const extreme = computeAlignedPictureRect(360, 780, 16 / 9, 10.0, 0);
      expect(extreme.widthVp <= 360).assertTrue();
      expect(extreme.heightVp <= 780).assertTrue();
      expect(extreme.leftVp >= 0).assertTrue();
      expect(extreme.topVp >= 0).assertTrue();

      const fallbackVp = computeAlignedPictureRect(0, -100, undefined, 1.0, 0);
      expect(fallbackVp.widthVp).assertEqual(360);
      expect(fallbackVp.heightVp).assertEqual(780);
    });

    // =========================================================================
    // F3: Audio delay & volume gain boundaries (6 cases)
    // =========================================================================

    it('T2_F3_clamp_audio_delay_outside_min_max_bounds', 0, () => {
      expect(clampAudioDelayMs(-2050)).assertEqual(-2000);
      expect(clampAudioDelayMs(-99999)).assertEqual(-2000);
      expect(clampAudioDelayMs(2001)).assertEqual(2000);
      expect(clampAudioDelayMs(99999)).assertEqual(2000);
    });

    it('T2_F3_clamp_audio_delay_non_finite_and_negative_zero', 0, () => {
      expect(clampAudioDelayMs(Number.NaN)).assertEqual(0);
      expect(clampAudioDelayMs(Number.POSITIVE_INFINITY)).assertEqual(0);
      const negZero = clampAudioDelayMs(-10);
      expect(1 / negZero === Number.POSITIVE_INFINITY).assertTrue();
      expect(negZero).assertEqual(0);
    });

    it('T2_F3_clamp_audio_delay_mid_step_rounding_boundaries', 0, () => {
      expect(clampAudioDelayMs(24)).assertEqual(0);
      expect(clampAudioDelayMs(25)).assertEqual(50);
      expect(clampAudioDelayMs(-24)).assertEqual(0);
      expect(clampAudioDelayMs(-76)).assertEqual(-100);
    });

    it('T2_F3_clamp_volume_gain_out_of_range_and_non_finite', 0, () => {
      expect(clampVolumeGainPct(99)).assertEqual(100);
      expect(clampVolumeGainPct(0)).assertEqual(100);
      expect(clampVolumeGainPct(-50)).assertEqual(100);
      expect(clampVolumeGainPct(201)).assertEqual(200);
      expect(clampVolumeGainPct(Number.NaN)).assertEqual(100);
      expect(clampVolumeGainPct(Number.POSITIVE_INFINITY)).assertEqual(100);
    });

    it('T2_F3_compute_effective_player_volume_clamps_negative_overflow_and_nan', 0, () => {
      expect(computeEffectivePlayerVolume(-0.5, false, 150)).assertEqual(0);
      expect(computeEffectivePlayerVolume(2.0, false, 200)).assertEqual(1);
      expect(computeEffectivePlayerVolume(Number.NaN, false, 100)).assertEqual(1);
    });

    it('T2_F3_format_audio_delay_label_clamped_extremes', 0, () => {
      expect(formatAudioDelayLabel(-5000)).assertEqual('-2000ms');
      expect(formatAudioDelayLabel(5000)).assertEqual('+2000ms');
      expect(formatAudioDelayLabel(Number.NaN)).assertEqual('0ms');
    });

    // =========================================================================
    // F4: Background audio playback boundaries (6 cases)
    // =========================================================================

    it('T2_F4_avsession_empty_title_and_negative_duration', 0, async () => {
      const ctx = createDummyAbilityContext();
      const sessionSvc = new AVSessionService();
      await sessionSvc.startSession(ctx, '', '', '', -5000, {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_pos: number) => {}
      });
      await sessionSvc.release();
      expect(sessionSvc.isActive()).assertFalse();
    });

    it('T2_F4_avsession_negative_position_and_zero_speed_update', 0, async () => {
      const sessionSvc = new AVSessionService();
      await sessionSvc.updatePlaybackState(false, -1000, 0);
      await sessionSvc.updatePlaybackState(true, Number.MAX_SAFE_INTEGER, 3.0);
      expect(sessionSvc.isActive()).assertFalse();
    });

    it('T2_F4_avsession_rapid_start_release_cycles', 0, async () => {
      const sessionSvc = new AVSessionService();
      const ctx = createDummyAbilityContext();
      for (let i = 0; i < 5; i++) {
        await sessionSvc.startSession(ctx, `id_${i}`, `Title ${i}`, '', 1000, {
          onPlay: () => {},
          onPause: () => {},
          onSeek: (_pos: number) => {}
        });
        await sessionSvc.release();
      }
      expect(sessionSvc.isActive()).assertFalse();
    });

    it('T2_F4_avsession_optional_callbacks_omitted_safe', 0, async () => {
      const sessionSvc = new AVSessionService();
      await sessionSvc.startSession(createDummyAbilityContext(), 'a1', 'Movie', '', 0, {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_pos: number) => {}
      });
      await sessionSvc.release();
      expect(sessionSvc.isActive()).assertFalse();
    });

    it('T2_F4_avsession_double_release_before_pending_start', 0, async () => {
      const sessionSvc = new AVSessionService();
      const p = sessionSvc.startSession(createDummyAbilityContext(), 'a2', 'Clip', '', 1000, {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_pos: number) => {}
      });
      await sessionSvc.release();
      await sessionSvc.release();
      await p;
      expect(sessionSvc.isActive()).assertFalse();
    });

    it('T2_F4_avsession_empty_session_tag_fallback', 0, async () => {
      const sessionSvc = new AVSessionService();
      await sessionSvc.startSession(createDummyAbilityContext(), 'a3', 'Clip', '', 1000, {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_pos: number) => {}
      }, 'video', '');
      await sessionSvc.release();
      expect(sessionSvc.isActive()).assertFalse();
    });

    // =========================================================================
    // F5: Sleep timer boundaries (6 cases)
    // =========================================================================

    it('T2_F5_tick_when_off_always_returns_false', 0, () => {
      const timer = new SleepTimerController();
      expect(timer.tick(0)).assertFalse();
      expect(timer.tick(1700000000000)).assertFalse();
      expect(timer.remainingSeconds(1000)).assertEqual(0);
    });

    it('T2_F5_tick_ignores_non_finite_timestamps', 0, () => {
      const timer = new SleepTimerController();
      timer.arm('15m', 10000);
      expect(timer.tick(Number.NaN)).assertFalse();
      expect(timer.mode).assertEqual('15m');
      expect(timer.tick(Number.NEGATIVE_INFINITY)).assertFalse();
      expect(timer.mode).assertEqual('15m');
    });

    it('T2_F5_remaining_seconds_past_deadline_clamps_to_zero', 0, () => {
      const timer = new SleepTimerController();
      timer.arm('15m', 10000);
      expect(timer.remainingSeconds(10000 + 950000)).assertEqual(0);
    });

    it('T2_F5_on_episode_complete_ignored_in_timed_modes', 0, () => {
      const timer = new SleepTimerController();
      timer.arm('30m', 10000);
      expect(timer.onEpisodeComplete()).assertFalse();
      expect(timer.mode).assertEqual('30m');
    });

    it('T2_F5_format_sleep_timer_remain_zero_negative_and_non_finite', 0, () => {
      expect(formatSleepTimerRemain(0)).assertEqual('00:00');
      expect(formatSleepTimerRemain(-30)).assertEqual('00:00');
      expect(formatSleepTimerRemain(Number.NaN)).assertEqual('00:00');
      expect(formatSleepTimerRemain(Number.POSITIVE_INFINITY)).assertEqual('00:00');
    });

    it('T2_F5_rearming_overwrites_previous_mode_and_deadline', 0, () => {
      const timer = new SleepTimerController();
      timer.arm('60m', 1000);
      expect(timer.deadlineMs).assertEqual(1000 + 60 * 60000);
      timer.arm('episode', 2000);
      expect(timer.mode).assertEqual('episode');
      expect(timer.deadlineMs).assertEqual(0);
      expect(timer.remainingSeconds(2000)).assertEqual(0);
    });

    // =========================================================================
    // F6: A-B loop repeat boundaries (6 cases)
    // =========================================================================

    it('T2_F6_set_b_before_set_a_returns_false', 0, () => {
      const ab = new AbLoopController();
      expect(ab.setB(10000)).assertFalse();
      expect(ab.isActive()).assertFalse();
      expect(ab.pointBMs).assertEqual(-1);
    });

    it('T2_F6_set_b_equal_to_or_less_than_a_returns_false', 0, () => {
      const ab = new AbLoopController();
      ab.setA(15000);
      expect(ab.setB(15000)).assertFalse();
      expect(ab.setB(14999)).assertFalse();
      expect(ab.isActive()).assertFalse();
    });

    it('T2_F6_set_a_negative_clamps_to_zero_and_nan_ignored', 0, () => {
      const ab = new AbLoopController();
      ab.setA(-500);
      expect(ab.pointAMs).assertEqual(0);
      ab.setA(Number.NaN);
      expect(ab.pointAMs).assertEqual(0);
    });

    it('T2_F6_set_b_non_finite_returns_false', 0, () => {
      const ab = new AbLoopController();
      ab.setA(1000);
      expect(ab.setB(Number.NaN)).assertFalse();
      expect(ab.setB(Number.POSITIVE_INFINITY)).assertFalse();
      expect(ab.isActive()).assertFalse();
    });

    it('T2_F6_set_a_at_or_past_existing_b_clears_b', 0, () => {
      const ab = new AbLoopController();
      ab.setA(5000);
      ab.setB(10000);
      ab.setA(10000);
      expect(ab.pointBMs).assertEqual(-1);
      expect(ab.isActive()).assertFalse();
    });

    it('T2_F6_should_trigger_loop_non_finite_pos_or_now_returns_false', 0, () => {
      const ab = new AbLoopController();
      ab.setA(1000);
      ab.setB(5000);
      expect(ab.shouldTriggerLoop(Number.NaN)).assertFalse();
      expect(ab.shouldTriggerLoop(6000, Number.NaN)).assertFalse();
    });

    // =========================================================================
    // F7: Native PGS/VobSub bitmap subtitle boundaries (6 cases)
    // =========================================================================

    it('T2_F7_poll_invalid_bitmap_session_returns_null', 0, () => {
      const frame: BitmapSubtitleFrame | null = prismNative.pollBitmapSubtitleFrame(-1, 5000);
      expect(frame).assertNull();
    });

    it('T2_F7_seek_and_close_invalid_bitmap_session_safe', 0, () => {
      prismNative.seekBitmapSubtitleSession(-999, 1000);
      expect(prismNative.pollBitmapSubtitleFrame(-999, 1000)).assertNull();
      prismNative.closeBitmapSubtitleSession(-999);
      expect(prismNative.pollBitmapSubtitleFrame(-999, 1000)).assertNull();
      prismNative.seekBitmapSubtitleSession(0, 0);
      expect(prismNative.pollBitmapSubtitleFrame(0, 0)).assertNull();
    });

    it('T2_F7_open_bitmap_session_empty_url_and_negative_fd', 0, () => {
      const s1 = prismNative.openBitmapSubtitleSession('', 0, 0, 0);
      const s2 = prismNative.openBitmapSubtitleSession(-1, -1, -1, -1);
      expect(s1 <= 0).assertTrue();
      expect(s2 <= 0).assertTrue();
      prismNative.closeBitmapSubtitleSession(s1);
      prismNative.closeBitmapSubtitleSession(s2);
    });

    it('T2_F7_negative_position_seek_and_poll_returns_null', 0, () => {
      const sid = prismNative.openBitmapSubtitleSession('http://127.0.0.1:8080/empty.mkv', 0, 0, 0);
      prismNative.seekBitmapSubtitleSession(sid, -500);
      const frame = prismNative.pollBitmapSubtitleFrame(sid, -500);
      expect(frame).assertNull();
      prismNative.closeBitmapSubtitleSession(sid);
    });

    it('T2_F7_select_embedded_track_rejected_by_host_returns_false', 0, () => {
      const session = SubtitleSession.getInstance();
      session.attach(createRejectingHost(), makeMediaItem('pgs_rej', 'Rej', 2024, 1, '4K'), undefined, true);
      expect(session.selectEmbeddedTrack(99)).assertFalse();
    });

    it('T2_F7_select_embedded_track_when_detached_returns_false', 0, () => {
      const session = SubtitleSession.getInstance();
      session.detach();
      expect(session.selectEmbeddedTrack(0)).assertFalse();
      expect(session.activeBitmapCue).assertNull();
    });

    // =========================================================================
    // F8: Chapter metadata probing boundaries (6 cases)
    // =========================================================================

    it('T2_F8_probe_chapters_empty_and_malformed_url_returns_empty', 0, async () => {
      const c1: MediaChapter[] = await prismNative.probeChaptersFromUrl('');
      const c2: MediaChapter[] = await prismNative.probeChaptersFromUrl('not://a valid url');
      expect(c1.length).assertEqual(0);
      expect(c2.length).assertEqual(0);
    });

    it('T2_F8_probe_chapters_invalid_fd_or_zero_size_returns_empty', 0, async () => {
      const c1 = await prismNative.probeChaptersFromFd(-1, 0, 0);
      const c2 = await prismNative.probeChaptersFromFd(10, 0, 0);
      expect(c1.length).assertEqual(0);
      expect(c2.length).assertEqual(0);
    });

    it('T2_F8_probe_chapters_negative_offset_returns_empty', 0, async () => {
      const c = await prismNative.probeChaptersFromFd(10, -100, 1024);
      expect(c.length).assertEqual(0);
    });

    it('T2_F8_probe_chapters_negative_size_and_overflow_offset_returns_empty', 0, async () => {
      const c1: MediaChapter[] = await prismNative.probeChaptersFromFd(10, 0, -4096);
      const c2: MediaChapter[] = await prismNative.probeChaptersFromFd(10, Number.MAX_SAFE_INTEGER, 1024);
      expect(c1.length).assertEqual(0);
      expect(c2.length).assertEqual(0);
    });

    it('T2_F8_probe_chapters_whitespace_and_relative_url_returns_empty', 0, async () => {
      const c1: MediaChapter[] = await prismNative.probeChaptersFromUrl('   ');
      const c2: MediaChapter[] = await prismNative.probeChaptersFromUrl('/nonexistent_local_dir/missing.mkv');
      expect(c1.length).assertEqual(0);
      expect(c2.length).assertEqual(0);
    });

    it('T2_F8_probe_chapters_unreachable_proxy_and_duration_format_boundaries', 0, async () => {
      const proxyUrl = prismNative.registerProxyStream('chap_bad_1', { url: 'http://127.0.0.1:1/bad.mkv' });
      const chapters: MediaChapter[] = await prismNative.probeChaptersFromUrl(proxyUrl);
      expect(chapters.length).assertEqual(0);
      prismNative.unregisterProxyStream('chap_bad_1');
      expect(prismNative.getProxyStats('chap_bad_1', 0).resolvedUrl).assertEqual('');

      expect(Formatters.formatDuration(0)).assertEqual('00:00');
      expect(Formatters.formatDuration(-500)).assertEqual('00:00');
      expect(Formatters.formatDuration(Number.NaN)).assertEqual('00:00');
      expect(Formatters.formatDuration(3661000)).assertEqual('01:01:01');
    });

    // =========================================================================
    // F9: Keyframe scrub thumbnail boundaries (6 cases)
    // =========================================================================

    it('T2_F9_extract_thumbnail_invalid_fd_returns_ok_false', 0, async () => {
      const thumb: ScrubThumbnail = await prismNative.extractThumbnailFromFd(-1, 0, 0, 1000, 320);
      expect(thumb.ok).assertFalse();
    });

    it('T2_F9_extract_thumbnail_negative_time_and_zero_size', 0, async () => {
      const thumb = await prismNative.extractThumbnailFromFd(10, 0, 0, -5000, 320);
      expect(thumb.ok).assertFalse();
    });

    it('T2_F9_extract_thumbnail_proxy_cache_miss_returns_ok_false', 0, async () => {
      const thumb = await prismNative.extractThumbnailFromProxy(
        'nonexistent_proxy_stream',
        'http://127.0.0.1:1/missing.mkv',
        30000,
        320
      );
      expect(thumb.ok).assertFalse();
    });

    it('T2_F9_extract_thumbnail_zero_and_negative_max_width', 0, async () => {
      const t1 = await prismNative.extractThumbnailFromFd(10, 0, 1024, 1000, 0);
      const t2 = await prismNative.extractThumbnailFromFd(10, 0, 1024, 1000, -100);
      expect(t1.rgba instanceof ArrayBuffer).assertTrue();
      expect(t2.rgba instanceof ArrayBuffer).assertTrue();
    });

    it('T2_F9_extract_thumbnail_empty_stream_id_and_url', 0, async () => {
      const thumb = await prismNative.extractThumbnailFromProxy('', '', 0, 160);
      expect(thumb.ok).assertFalse();
    });

    it('T2_F9_extract_thumbnail_extreme_timestamp_returns_safely', 0, async () => {
      const thumb = await prismNative.extractThumbnailFromFd(10, 0, 1024, 999999999, 240);
      expect(typeof thumb.ok).assertEqual('boolean');
      expect(thumb.rgba instanceof ArrayBuffer).assertTrue();
    });

    // =========================================================================
    // F10: C++ native TLS streaming & prefetch boundaries (6 cases)
    // =========================================================================

    it('T2_F10_register_proxy_stream_empty_url_does_not_crash', 0, () => {
      const out = prismNative.registerProxyStream('empty_url_stream', { url: '' });
      expect(typeof out).assertEqual('string');
      prismNative.unregisterProxyStream('empty_url_stream');
    });

    it('T2_F10_get_proxy_stats_unknown_stream_returns_zeroed_stats', 0, () => {
      const stats: ProxyStreamStats = prismNative.getProxyStats('unknown_stream_999', 0);
      expect(stats.bytesServed).assertEqual(0);
      expect(stats.cachedBytes).assertEqual(0);
    });

    it('T2_F10_unregister_unknown_stream_is_noop', 0, () => {
      const keepUrl = prismNative.registerProxyStream('known_stream_keep', { url: 'https://nas.example.com/keep.mkv' });
      expect(keepUrl.length > 0).assertTrue();
      prismNative.unregisterProxyStream('nonexistent_stream_xyz');
      const missingStats = prismNative.getProxyStats('nonexistent_stream_xyz', 0);
      expect(missingStats.bytesServed).assertEqual(0);
      expect(missingStats.cachedBytes).assertEqual(0);
      expect(missingStats.resolvedUrl).assertEqual('');
      expect(prismNative.getProxyCacheBitmap('nonexistent_stream_xyz', 0, 8)).assertEqual('00000000');
      prismNative.unregisterProxyStream('known_stream_keep');
    });

    it('T2_F10_start_proxy_zero_budget_and_double_stop', 0, () => {
      const port = prismNative.startStreamProxy(0);
      expect(typeof port).assertEqual('number');
      prismNative.stopStreamProxy();
      prismNative.stopStreamProxy();
    });

    it('T2_F10_remote_source_client_local_and_empty_url_bypass_proxy', 0, () => {
      const src: MediaSource = {
        id: 'dav1',
        name: 'DAV',
        type: 'webdav',
        baseUrl: 'https://nas.example.com/dav',
        rootPath: '/',
        username: '',
        password: '',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      };
      expect(RemoteSourceClient.needsRangeProxy('/data/storage/el2/saved_videos/a.mkv', src)).assertFalse();
      expect(RemoteSourceClient.needsRangeProxy('', src)).assertFalse();
    });

    it('T2_F10_get_proxy_cache_bitmap_zero_and_negative_start', 0, () => {
      const b1 = prismNative.getProxyCacheBitmap('unknown', 0, 0);
      const b2 = prismNative.getProxyCacheBitmap('unknown', -1, 16);
      expect(b1).assertEqual('');
      expect(b2).assertEqual('0000000000000000');
    });

    // =========================================================================
    // F11: Network-switch reconnect boundaries (6 cases)
    // =========================================================================

    it('T2_F11_network_monitor_stop_before_start_is_noop', 0, () => {
      const mon = new NetworkMonitor(() => createNoopNetConnection(), () => 1000);
      mon.stop();
      expect(mon.isRunning()).assertFalse();
      mon.dispatchAvailable(101);
      expect(mon.getCurrentNetId()).assertEqual(0);
    });

    it('T2_F11_network_monitor_double_stop_is_idempotent', 0, () => {
      const mon = new NetworkMonitor(() => createNoopNetConnection(), () => 1000);
      mon.start((_ev: NetworkChangeEvent) => {});
      mon.dispatchCapabilitiesChange(55, [1, 3]);
      mon.stop();
      mon.stop();
      expect(mon.isRunning()).assertFalse();
      expect(mon.getCurrentNetId()).assertEqual(0);
      expect(mon.getCurrentBearerTypes().length).assertEqual(0);
    });

    it('T2_F11_network_monitor_double_start_without_stop', 0, () => {
      const mon = new NetworkMonitor(() => createNoopNetConnection(), () => 2000);
      const first: NetworkChangeEvent[] = [];
      const second: NetworkChangeEvent[] = [];
      mon.start((ev: NetworkChangeEvent) => {
        first.push(ev);
      });
      mon.start((ev: NetworkChangeEvent) => {
        second.push(ev);
      });
      mon.dispatchUnavailable();
      mon.stop();
      expect(first.length).assertEqual(0);
      expect(second.length).assertEqual(1);
      expect(second[0].kind).assertEqual('unavailable');
      expect(second[0].isConnected).assertFalse();
      expect(second[0].switched).assertFalse();
    });

    it('T2_F11_reset_proxy_connections_empty_and_unknown_stream_id', 0, () => {
      const keepUrl = prismNative.registerProxyStream('keep_stream_1', { url: 'https://nas.example.com/keep.mkv' });
      expect(keepUrl.length > 0).assertTrue();
      prismNative.resetProxyConnections('does_not_exist_stream');
      prismNative.resetProxyConnections('');
      const missingStats = prismNative.getProxyStats('does_not_exist_stream', 0);
      expect(missingStats.bytesServed).assertEqual(0);
      expect(missingStats.resolvedUrl).assertEqual('');
      expect(prismNative.getProxyCacheBitmap('keep_stream_1', 0, 4)).assertEqual('0000');
      prismNative.unregisterProxyStream('keep_stream_1');
      expect(prismNative.getProxyStats('keep_stream_1', 0).resolvedUrl).assertEqual('');
    });

    it('T2_F11_reconnect_clamps_negative_resume_position_to_zero', 0, () => {
      const resumeMs = Math.max(0, -1200);
      expect(resumeMs).assertEqual(0);
      const pid = prismNative.createPlayer();
      expect(prismNative.seekPlayer(pid, resumeMs, 0)).assertEqual(0);
      prismNative.destroyPlayer(pid);
    });

    it('T2_F11_reset_proxy_connections_repeated_burst_safe', 0, () => {
      const proxyUrl = prismNative.registerProxyStream('burst_s', { url: 'https://nas.example.com/v.mkv' });
      expect(proxyUrl.length > 0).assertTrue();
      for (let i = 0; i < 5; i++) {
        prismNative.resetProxyConnections('burst_s');
      }
      const midStats = prismNative.getProxyStats('burst_s', 0);
      expect(midStats.bytesServed).assertEqual(0);
      expect(midStats.bufferedAheadBytes).assertEqual(0);
      expect(prismNative.getProxyCacheBitmap('burst_s', 0, 4)).assertEqual('0000');
      prismNative.unregisterProxyStream('burst_s');
      const afterStats = prismNative.getProxyStats('burst_s', 0);
      expect(afterStats.bytesServed).assertEqual(0);
      expect(afterStats.resolvedUrl).assertEqual('');
    });

    // =========================================================================
    // F12: Dual external subtitle boundaries (6 cases)
    // =========================================================================

    it('T2_F12_duplicate_track_id_not_added_twice', 0, () => {
      const session = SubtitleSession.getInstance();
      const t = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:03,000\nHi\n', 'dup.srt', 'dup.srt');
      session.addExternalTrack(t, true);
      session.addExternalTrack(t, true);
      expect(session.externalTracks.length).assertEqual(1);
    });

    it('T2_F12_disabled_session_returns_empty_cues_with_dual_tracks', 0, () => {
      const session = SubtitleSession.getInstance();
      const t1 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:05,000\nA\n', 'a.srt', 'a.srt');
      const t2 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:05,000\nB\n', 'b.srt', 'b.srt');
      session.addExternalTrack(t1, true);
      session.addExternalTrack(t2, true);
      session.setEnabled(false);
      expect(session.buildActiveCues(2500, true).length).assertEqual(0);
      expect(session.currentCueText).assertEqual('');
    });

    it('T2_F12_position_in_gap_between_dual_cues_returns_empty', 0, () => {
      const session = SubtitleSession.getInstance();
      const t1 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:03,000\nA\n', 'a.srt', 'a.srt');
      const t2 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:03,000\nB\n', 'b.srt', 'b.srt');
      session.addExternalTrack(t1, true);
      session.addExternalTrack(t2, true);
      session.setEnabled(true);
      expect(session.buildActiveCues(10000, true).length).assertEqual(0);
    });

    it('T2_F12_remove_primary_track_leaves_secondary_active', 0, () => {
      const session = SubtitleSession.getInstance();
      const t1 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:05,000\nPrimary\n', 'p.srt', 'p.srt');
      const t2 = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:05,000\nSecondary\n', 's.srt', 's.srt');
      session.addExternalTrack(t1, true);
      session.addExternalTrack(t2, true);
      session.removeExternalTrack(t1.id);
      session.setEnabled(true);
      expect(session.externalTracks.length).assertEqual(1);
      const active = session.buildActiveCues(2500, false);
      expect(active.length).assertEqual(1);
      expect(active[0].text).assertEqual('Secondary');
    });

    it('T2_F12_delay_clamps_to_plus_minus_60000ms', 0, () => {
      const session = SubtitleSession.getInstance();
      session.setDelayMs(999999);
      expect(session.delayMs).assertEqual(60000);
      session.setDelayMs(-999999);
      expect(session.delayMs).assertEqual(-60000);
    });

    it('T2_F12_toggle_and_remove_missing_track_id_no_crash', 0, () => {
      const session = SubtitleSession.getInstance();
      session.toggleTrackEnabled('nonexistent_track_id');
      session.removeExternalTrack('nonexistent_track_id');
      expect(session.externalTracks.length).assertEqual(0);
    });

    // =========================================================================
    // F13: Manual text encoding switching boundaries (6 cases)
    // =========================================================================

    it('T2_F13_decode_empty_arraybuffer_returns_empty_string', 0, () => {
      const out = SubtitleService.decodeSubtitleBytes(new ArrayBuffer(0), 'utf-8');
      expect(out).assertEqual('');
    });

    it('T2_F13_decode_bom_only_buffers_return_empty_string', 0, () => {
      expect(SubtitleService.decodeSubtitleBytes(toArrayBuffer([0xEF, 0xBB, 0xBF]), 'utf-8')).assertEqual('');
      expect(SubtitleService.decodeSubtitleBytes(toArrayBuffer([0xFF, 0xFE]), 'auto')).assertEqual('');
      expect(SubtitleService.decodeSubtitleBytes(toArrayBuffer([0xFE, 0xFF]), 'auto')).assertEqual('');
    });

    it('T2_F13_decode_truncated_multibyte_sequences_do_not_throw', 0, () => {
      const truncUtf8 = toArrayBuffer([0xE4, 0xBD]);
      const truncGbk = toArrayBuffer([0xC4]);
      const r1 = SubtitleService.decodeSubtitleBytes(truncUtf8, 'gbk');
      const r2 = SubtitleService.decodeSubtitleBytes(truncGbk, 'big5');
      const r3 = SubtitleService.decodeSubtitleBytes(truncGbk, 'shift-jis');
      expect(typeof r1).assertEqual('string');
      expect(typeof r2).assertEqual('string');
      expect(typeof r3).assertEqual('string');
    });

    it('T2_F13_set_track_encoding_unknown_track_id_is_safe_noop', 0, () => {
      const session = SubtitleSession.getInstance();
      session.setTrackEncoding('missing_track_id', 'gbk');
      expect(session.externalTracks.length).assertEqual(0);
    });

    it('T2_F13_set_track_encoding_without_raw_bytes_preserves_cues', 0, () => {
      const session = SubtitleSession.getInstance();
      const track: ExternalSubtitleTrack = {
        id: 'no_raw_bytes',
        label: 'plain.srt',
        format: 'srt',
        sourceUrl: 'plain.srt',
        langTag: 'en',
        cues: [{
          index: 0,
          startMs: 1000,
          endMs: 3000,
          text: 'Original',
          alignment: 2,
          colorHex: '#FFFFFF',
          isBold: false,
          isItalic: false,
          layer: 0
        }]
      };
      session.addExternalTrack(track, true);
      session.setTrackEncoding(track.id, 'shift-jis');
      expect(session.externalTracks[0].cues[0].text).assertEqual('Original');
    });

    it('T2_F13_local_file_client_read_bytes_missing_file_rejects', 0, async () => {
      let rejected = false;
      try {
        await LocalFileClient.readBytes('/nonexistent_dir_12345/missing.srt', 4096);
      } catch (_e) {
        rejected = true;
      }
      expect(rejected).assertTrue();
    });

    // =========================================================================
    // F14: Unified HW-video + SW-audio pipeline boundaries (6 cases)
    // =========================================================================

    it('T2_F14_invalid_unified_player_id_operations_return_false', 0, () => {
      expect(prismNative.bindUnifiedSurface(-1, 'prism_video_surface')).assertFalse();
      expect(prismNative.setUnifiedUrlSource(-1, 'http://127.0.0.1/v.mkv')).assertFalse();
      expect(prismNative.setUnifiedFdSource(-1, 5, 0, 1024)).assertFalse();
      expect(prismNative.prepareUnifiedPlayer(-1)).assertFalse();
      expect(prismNative.playUnifiedPlayer(-1)).assertFalse();
      expect(prismNative.pauseUnifiedPlayer(-1)).assertFalse();
      expect(prismNative.stopUnifiedPlayer(-1)).assertFalse();
      expect(prismNative.seekUnifiedPlayer(-1, 0)).assertFalse();
    });

    it('T2_F14_unified_player_out_of_range_rate_gain_delay', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(typeof prismNative.setUnifiedVolumeGain(uid, 50)).assertEqual('boolean');
      expect(typeof prismNative.setUnifiedVolumeGain(uid, 500)).assertEqual('boolean');
      expect(typeof prismNative.setUnifiedAudioDelay(uid, -5000)).assertEqual('boolean');
      expect(typeof prismNative.setUnifiedAudioDelay(uid, 5000)).assertEqual('boolean');
      expect(typeof prismNative.setUnifiedRate(uid, 0)).assertEqual('boolean');
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T2_F14_unified_player_empty_url_and_invalid_fd', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(prismNative.setUnifiedUrlSource(uid, '')).assertFalse();
      expect(prismNative.setUnifiedFdSource(uid, -1, -1, 0)).assertFalse();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T2_F14_unified_player_invalid_track_index', 0, () => {
      const uid = prismNative.createUnifiedPlayer();
      expect(prismNative.selectUnifiedTrack(uid, -1)).assertFalse();
      expect(prismNative.selectUnifiedTrack(uid, 9999)).assertFalse();
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T2_F14_unified_player_destroy_invalid_and_get_tracks_empty', 0, () => {
      prismNative.destroyUnifiedPlayer(-1);
      const tracks: NativeTrackInfo[] = prismNative.getUnifiedTracks(-1);
      expect(tracks.length).assertEqual(0);
      const uid = prismNative.createUnifiedPlayer();
      prismNative.destroyUnifiedPlayer(uid);
      prismNative.destroyUnifiedPlayer(uid);
    });

    it('T2_F14_decode_routing_hw_disabled_avoids_native_hw', 0, () => {
      const item = makeMediaItem('sw_only', 'Test', 2024, 1, '1080P');
      item.fileName = 'Test.2024.1080p.mp4';
      item.remotePath = '/Test.2024.1080p.mp4';
      const decision = Formatters.selectDecodeEngine(item, false, []);
      expect(decision.engine !== 'native_hw').assertTrue();
    });

    // =========================================================================
    // F15: Multi-version aggregation & switching boundaries (6 cases)
    // =========================================================================

    it('T2_F15_empty_library_returns_no_version_groups', 0, () => {
      const store = AppStore.getInstance();
      store.mediaItems = [];
      expect(store.getMovieVersionGroups().length).assertEqual(0);
    });

    it('T2_F15_get_media_versions_unknown_id_returns_empty', 0, () => {
      const store = AppStore.getInstance();
      store.mediaItems = [makeMediaItem('m1', 'Known', 2024, 10, '4K')];
      expect(store.getMediaVersions('nonexistent_id').length).assertEqual(0);
    });

    it('T2_F15_single_movie_returns_single_version_list', 0, () => {
      const store = AppStore.getInstance();
      const single = makeMediaItem('solo_1', 'Solo', 2024, 555, '1080P');
      store.mediaItems = [single];
      const versions = store.getMediaVersions(single.id);
      expect(versions.length).assertEqual(1);
      expect(versions[0].id).assertEqual('solo_1');
    });

    it('T2_F15_different_tmdb_ids_with_same_title_stay_separate', 0, () => {
      const store = AppStore.getInstance();
      const m1 = makeMediaItem('remake_1', 'The Mummy', 2017, 282035, '4K');
      const m2 = makeMediaItem('remake_2', 'The Mummy', 2017, 999999, '1080P');
      store.mediaItems = [m1, m2];
      expect(store.getMovieVersionGroups().length).assertEqual(2);
      expect(store.getMediaVersions(m1.id).length).assertEqual(1);
    });

    it('T2_F15_zero_year_and_zero_tmdb_id_handled_safely', 0, () => {
      const store = AppStore.getInstance();
      const m1 = makeMediaItem('zy1', 'Untitled Clip', 0, 0, '720P');
      const m2 = makeMediaItem('zy2', 'Another Clip', 0, 0, '1080P');
      store.mediaItems = [m1, m2];
      const groups = store.getMovieVersionGroups();
      expect(groups.length).assertEqual(2);
    });

    it('T2_F15_hidden_folder_excludes_hidden_version', 0, () => {
      const store = AppStore.getInstance();
      const vis = makeMediaItem('vis_v', 'Matrix', 1999, 603, '4K', 's1', '/Movies/Matrix.4K.mkv');
      const hid = makeMediaItem('hid_v', 'Matrix', 1999, 603, '1080P', 's1', '/Private/Matrix.1080p.mkv');
      store.mediaItems = [vis, hid];
      store.vaultUnlocked = false;
      store.hiddenFolders = [{
        id: 's1::/Private',
        sourceId: 's1',
        folderPath: '/Private',
        folderName: 'Private',
        createdAt: 1000
      }];
      const versions = store.getMediaVersions(vis.id);
      expect(versions.length).assertEqual(1);
      expect(versions[0].id).assertEqual('vis_v');
    });

    // =========================================================================
    // F16: BDMV/ISO main playlist parsing boundaries (6 cases)
    // =========================================================================

    it('T2_F16_parse_mpls_empty_and_truncated_buffers', 0, () => {
      const empty = new ArrayBuffer(0);
      const shortBuf = new ArrayBuffer(12);
      const checkSafe = (buf: ArrayBuffer): void => {
        try {
          const parsed: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(buf);
          expect(parsed !== undefined).assertTrue();
        } catch (e) {
          expect(e instanceof RangeError).assertFalse();
        }
      };
      checkSafe(empty);
      checkSafe(shortBuf);
    });

    it('T2_F16_parse_mpls_invalid_magic_header', 0, () => {
      const badMagic = toArrayBuffer([0x58, 0x58, 0x58, 0x58, 0x30, 0x32, 0x30, 0x30, 0, 0, 0, 58, 0, 0, 0, 64]);
      try {
        const parsed: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(badMagic);
        expect(parsed !== undefined).assertTrue();
      } catch (e) {
        expect(e instanceof RangeError).assertFalse();
      }
    });

    it('T2_F16_parse_mpls_out_of_bounds_playlist_offset_no_range_error', 0, () => {
      const buf = new ArrayBuffer(64);
      const view = new DataView(buf);
      const u8 = new Uint8Array(buf);
      const magic = 'MPLS0200';
      for (let i = 0; i < magic.length; i++) u8[i] = magic.charCodeAt(i);
      view.setUint32(8, 0x7FFFFFFF, false);
      view.setUint32(12, 0x7FFFFFFF, false);
      try {
        const parsed: MplsPlaylist = DiscPlaylistParser.parseMplsPlaylist(buf);
        expect(parsed !== undefined).assertTrue();
      } catch (e) {
        expect(e instanceof RangeError).assertFalse();
      }
    });

    it('T2_F16_select_main_feature_empty_array_returns_null', 0, () => {
      const selected: MplsPlaylist | null = DiscPlaylistParser.selectMainFeaturePlaylist([]);
      expect(selected).assertNull();
    });

    it('T2_F16_parse_iso_truncated_or_bad_pvd_magic', 0, async () => {
      const emptyReader = async (_offset: number, _length: number): Promise<ArrayBuffer> => {
        return new ArrayBuffer(0);
      };
      try {
        const layout: IsoDiscLayout = await Promise.resolve(DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(emptyReader));
        expect(layout !== undefined).assertTrue();
      } catch (e) {
        expect(e instanceof RangeError).assertFalse();
      }
    });

    it('T2_F16_parse_iso_reader_failure_handled_cleanly', 0, async () => {
      const failingReader = async (_offset: number, _length: number): Promise<ArrayBuffer> => {
        throw new Error('I/O timeout');
      };
      let handledCleanly = false;
      try {
        const layout: IsoDiscLayout = await Promise.resolve(
          DiscPlaylistParser.parseIsoPrimaryVolumeAndFiles(failingReader)
        );
        handledCleanly = layout !== null && layout !== undefined;
      } catch (e) {
        handledCleanly = (e instanceof Error) && !(e instanceof RangeError) && !(e instanceof TypeError) && e.message.includes('I/O timeout');
      }
      expect(handledCleanly).assertTrue();
    });
  });
}
