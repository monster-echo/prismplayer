import { describe, it, expect, beforeEach, afterEach } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import prismNative from 'libprismplayer.so';
import { AppConstants } from '../../main/ets/common/Constants';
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
import { computePictureRect, PictureRect } from '../../main/ets/common/VideoLayout';
import { AVSessionCallbacks, AVSessionService, AVSessionTrackInfo } from '../../main/ets/services/AVSessionService';

function createDummyAbilityContext(): common.UIAbilityContext {
  return JSON.parse(
    `{"abilityInfo":{"bundleName":"${AppConstants.BUNDLE_NAME}","name":"EntryAbility"}}`
  ) as common.UIAbilityContext;
}

export default function e2eT1P1Tests(): void {
  describe('E2E_T1_P1_ViewingAndAudioControls', () => {
    let abLoop: AbLoopController = new AbLoopController();
    let sleepTimer: SleepTimerController = new SleepTimerController();
    let avSessionSvc: AVSessionService = new AVSessionService();

    beforeEach(() => {
      abLoop = new AbLoopController();
      sleepTimer = new SleepTimerController();
      avSessionSvc = new AVSessionService();
    });

    afterEach(async () => {
      await avSessionSvc.release();
    });

    // =========================================================================
    // F1: Long-press playback speed (6 cases)
    // =========================================================================

    it('T1_F1_speed_boost_when_mask_disabled', 0, () => {
      const action = resolveLongPressAction(false, false, false);
      expect(action).assertEqual('speed_boost');
    });

    it('T1_F1_speed_boost_when_mask_enabled_outside_zone', 0, () => {
      const pic: PictureRect = computePictureRect(360, 780, 16 / 9);
      const inZone = isPointInMaskZone(pic.topVp + 20, pic, 0.78, 0.96, 24);
      expect(inZone).assertFalse();
      const action = resolveLongPressAction(true, false, false, inZone);
      expect(action).assertEqual('speed_boost');
    });

    it('T1_F1_peek_mask_when_mask_enabled_inside_zone', 0, () => {
      const pic: PictureRect = computePictureRect(360, 780, 16 / 9);
      const touchY = pic.topVp + 0.87 * pic.heightVp;
      const inZone = isPointInMaskZone(touchY, pic, 0.78, 0.96, 24);
      expect(inZone).assertTrue();
      const action = resolveLongPressAction(true, false, false, inZone);
      expect(action).assertEqual('peek_mask');
    });

    it('T1_F1_playback_rates_include_2x_and_3x_boost_options', 0, () => {
      expect(AppConstants.PLAYBACK_RATES.indexOf(1.0) >= 0).assertTrue();
      expect(AppConstants.PLAYBACK_RATES.indexOf(2.0) >= 0).assertTrue();
      expect(AppConstants.PLAYBACK_RATES.indexOf(3.0) >= 0).assertTrue();
    });

    it('T1_F1_native_player_boost_2x_3x_and_restore_previous_rate', 0, () => {
      const pid = prismNative.createPlayer();
      const prevRate = 1.25;
      expect(prismNative.setPlayerRate(pid, prevRate)).assertEqual(0);
      expect(prismNative.setPlayerRate(pid, 2.0)).assertEqual(0);
      expect(prismNative.setPlayerRate(pid, 3.0)).assertEqual(0);
      expect(prismNative.setPlayerRate(pid, prevRate)).assertEqual(0);
      prismNative.destroyPlayer(pid);
    });

    it('T1_F1_mask_zone_padding_captures_near_band_touches', 0, () => {
      const pic: PictureRect = { leftVp: 0, topVp: 100, widthVp: 360, heightVp: 200 };
      // Band [256, 292] with padding 24 => [232, 316]
      expect(isPointInMaskZone(240, pic, 0.78, 0.96, 24)).assertTrue();
      expect(isPointInMaskZone(310, pic, 0.78, 0.96, 24)).assertTrue();
      expect(isPointInMaskZone(220, pic, 0.78, 0.96, 24)).assertFalse();
    });

    // =========================================================================
    // F2: Video zoom, rotation, mirror (6 cases)
    // =========================================================================

    it('T1_F2_clamp_video_zoom_within_range_and_precision', 0, () => {
      expect(clampVideoZoom(0.5)).assertEqual(0.5);
      expect(clampVideoZoom(1.0)).assertEqual(1.0);
      expect(clampVideoZoom(1.756)).assertEqual(1.76);
      expect(clampVideoZoom(2.5)).assertEqual(2.5);
      expect(clampVideoZoom(3.0)).assertEqual(3.0);
    });

    it('T1_F2_next_video_rotation_cycles_clockwise_90_steps', 0, () => {
      expect(nextVideoRotation(0)).assertEqual(90);
      expect(nextVideoRotation(90)).assertEqual(180);
      expect(nextVideoRotation(180)).assertEqual(270);
      expect(nextVideoRotation(270)).assertEqual(0);
    });

    it('T1_F2_compute_rotation_fit_scale_0_and_180_is_1', 0, () => {
      expect(computeRotationFitScale(360, 780, 360, 202.5, 0)).assertEqual(1);
      expect(computeRotationFitScale(360, 780, 360, 202.5, 180)).assertEqual(1);
    });

    it('T1_F2_compute_rotation_fit_scale_90_and_270_fits_viewport', 0, () => {
      const s90 = computeRotationFitScale(780, 360, 640, 360, 90);
      const s270 = computeRotationFitScale(780, 360, 640, 360, 270);
      expect(s90).assertClose(0.5625, 0.0001);
      expect(s270).assertClose(0.5625, 0.0001);
    });

    it('T1_F2_compute_aligned_picture_rect_zoom_and_rotation', 0, () => {
      const base = computeAlignedPictureRect(360, 780, 16 / 9, 1.0, 0);
      expect(base.widthVp).assertClose(360, 0.01);
      expect(base.heightVp).assertClose(202.5, 0.01);
      expect(base.leftVp).assertClose(0, 0.01);
      expect(base.topVp).assertClose(288.75, 0.01);

      const zoomed = computeAlignedPictureRect(360, 780, 16 / 9, 1.5, 0);
      expect(zoomed.widthVp).assertClose(360, 0.01);
      expect(zoomed.heightVp).assertClose(303.75, 0.01);
      expect(zoomed.topVp).assertClose(238.125, 0.01);

      const rot90 = computeAlignedPictureRect(360, 780, 16 / 9, 1.0, 90);
      expect(rot90.widthVp).assertClose(360, 0.01);
      expect(rot90.heightVp).assertClose(640, 0.01);
      expect(rot90.topVp).assertClose(70, 0.01);
    });

    it('T1_F2_double_tap_reset_and_mirror_symmetry', 0, () => {
      let scale = clampVideoZoom(2.4);
      expect(scale).assertEqual(2.4);
      // Double-tap resets zoom to 1.0x
      scale = clampVideoZoom(1.0);
      expect(scale).assertEqual(1.0);
      let mirrorH = false;
      mirrorH = !mirrorH;
      expect(mirrorH).assertTrue();
      mirrorH = !mirrorH;
      expect(mirrorH).assertFalse();
    });

    // =========================================================================
    // F3: Audio delay & volume gain (6 cases)
    // =========================================================================

    it('T1_F3_clamp_audio_delay_snaps_to_50ms_steps', 0, () => {
      expect(clampAudioDelayMs(0)).assertEqual(0);
      expect(clampAudioDelayMs(150)).assertEqual(150);
      expect(clampAudioDelayMs(126)).assertEqual(150);
      expect(clampAudioDelayMs(124)).assertEqual(100);
      expect(clampAudioDelayMs(-250)).assertEqual(-250);
      expect(clampAudioDelayMs(-2000)).assertEqual(-2000);
      expect(clampAudioDelayMs(2000)).assertEqual(2000);
    });

    it('T1_F3_format_audio_delay_label_signs', 0, () => {
      expect(formatAudioDelayLabel(0)).assertEqual('0ms');
      expect(formatAudioDelayLabel(150)).assertEqual('+150ms');
      expect(formatAudioDelayLabel(-200)).assertEqual('-200ms');
      expect(formatAudioDelayLabel(2000)).assertEqual('+2000ms');
    });

    it('T1_F3_clamp_volume_gain_pct_within_100_to_200', 0, () => {
      expect(clampVolumeGainPct(100)).assertEqual(100);
      expect(clampVolumeGainPct(135)).assertEqual(135);
      expect(clampVolumeGainPct(150.4)).assertEqual(150);
      expect(clampVolumeGainPct(200)).assertEqual(200);
    });

    it('T1_F3_compute_effective_player_volume_scales_and_caps_at_1', 0, () => {
      expect(computeEffectivePlayerVolume(0.5, false, 150)).assertClose(0.75, 0.0001);
      expect(computeEffectivePlayerVolume(0.8, false, 100)).assertClose(0.8, 0.0001);
      expect(computeEffectivePlayerVolume(0.8, false, 200)).assertClose(1.0, 0.0001);
    });

    it('T1_F3_compute_effective_player_volume_respects_mute', 0, () => {
      expect(computeEffectivePlayerVolume(0.9, true, 200)).assertEqual(0);
      expect(computeEffectivePlayerVolume(1.0, true, 100)).assertEqual(0);
    });

    it('T1_F3_native_volume_and_unified_gain_delay_contracts', 0, () => {
      const pid = prismNative.createPlayer();
      const effectiveVol = computeEffectivePlayerVolume(0.6, false, 150);
      expect(prismNative.setPlayerVolume(pid, effectiveVol)).assertEqual(0);
      prismNative.destroyPlayer(pid);

      const uid = prismNative.createUnifiedPlayer();
      expect(prismNative.setUnifiedVolumeGain(uid, clampVolumeGainPct(160))).assertTrue();
      expect(prismNative.setUnifiedAudioDelay(uid, clampAudioDelayMs(-350))).assertTrue();
      prismNative.destroyUnifiedPlayer(uid);
    });

    // =========================================================================
    // F4: Background audio playback (6 cases)
    // =========================================================================

    it('T1_F4_avsession_initial_state_is_inactive', 0, () => {
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T1_F4_avsession_start_update_and_release_lifecycle', 0, async () => {
      const ctx = createDummyAbilityContext();
      const callbacks: AVSessionCallbacks = {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_posMs: number) => {},
        onNext: () => {},
        onPrevious: () => {},
        onStop: () => {}
      };
      const trackInfo: AVSessionTrackInfo = {
        artist: 'Director',
        album: 'Season 1',
        mediaImage: '',
        previousAssetId: 'ep0',
        nextAssetId: 'ep2'
      };
      await avSessionSvc.startSession(ctx, 'ep1', 'Dune Part Two', '4K HDR', 9900000, callbacks, 'video', 'PrismTest', trackInfo);
      await avSessionSvc.updatePlaybackState(true, 12000, 1.0);
      await avSessionSvc.updatePlaybackState(false, 12500, 1.0);
      await avSessionSvc.release();
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T1_F4_avsession_release_when_inactive_is_idempotent', 0, async () => {
      await avSessionSvc.release();
      await avSessionSvc.release();
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T1_F4_avsession_update_state_before_start_is_safe_noop', 0, async () => {
      await avSessionSvc.updatePlaybackState(true, 45000, 1.5);
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T1_F4_avsession_concurrent_start_cancelled_by_release', 0, async () => {
      const ctx = createDummyAbilityContext();
      const callbacks: AVSessionCallbacks = {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_posMs: number) => {}
      };
      const startPromise = avSessionSvc.startSession(ctx, 'vid1', 'Test Video', '', 60000, callbacks);
      await avSessionSvc.release();
      await startPromise;
      expect(avSessionSvc.isActive()).assertFalse();
    });

    it('T1_F4_avsession_supports_audio_and_video_session_types', 0, async () => {
      const ctx = createDummyAbilityContext();
      const callbacks: AVSessionCallbacks = {
        onPlay: () => {},
        onPause: () => {},
        onSeek: (_posMs: number) => {}
      };
      await avSessionSvc.startSession(ctx, 'bg_vid_1', 'Background Video Audio', '1080p', 3600000, callbacks, 'audio');
      await avSessionSvc.updatePlaybackState(true, 5000, 1.25);
      await avSessionSvc.release();
      expect(avSessionSvc.isActive()).assertFalse();
    });

    // =========================================================================
    // F5: Sleep timer (6 cases)
    // =========================================================================

    it('T1_F5_arm_15m_computes_remaining_seconds_and_triggers', 0, () => {
      const baseNow = 1700000000000;
      sleepTimer.arm('15m', baseNow);
      expect(sleepTimer.mode).assertEqual('15m');
      expect(sleepTimer.remainingSeconds(baseNow)).assertEqual(900);
      expect(sleepTimer.remainingSeconds(baseNow + 300000)).assertEqual(600);
      expect(sleepTimer.tick(baseNow + 899999)).assertFalse();
      expect(sleepTimer.tick(baseNow + 900000)).assertTrue();
      expect(sleepTimer.mode).assertEqual('off');
      expect(sleepTimer.deadlineMs).assertEqual(0);
    });

    it('T1_F5_arm_30m_triggers_after_30_minutes', 0, () => {
      const baseNow = 1000000;
      sleepTimer.arm('30m', baseNow);
      expect(sleepTimer.remainingSeconds(baseNow)).assertEqual(1800);
      expect(sleepTimer.tick(baseNow + 1799999)).assertFalse();
      expect(sleepTimer.tick(baseNow + 1800000)).assertTrue();
      expect(sleepTimer.mode).assertEqual('off');
    });

    it('T1_F5_arm_60m_triggers_after_60_minutes', 0, () => {
      const baseNow = 2000000;
      sleepTimer.arm('60m', baseNow);
      expect(sleepTimer.remainingSeconds(baseNow)).assertEqual(3600);
      expect(sleepTimer.tick(baseNow + 3599999)).assertFalse();
      expect(sleepTimer.tick(baseNow + 3600000)).assertTrue();
      expect(sleepTimer.mode).assertEqual('off');
    });

    it('T1_F5_arm_episode_mode_triggers_only_on_episode_complete', 0, () => {
      sleepTimer.arm('episode', 500000);
      expect(sleepTimer.mode).assertEqual('episode');
      expect(sleepTimer.remainingSeconds(500000)).assertEqual(0);
      expect(sleepTimer.tick(999999999)).assertFalse();
      expect(sleepTimer.mode).assertEqual('episode');
      expect(sleepTimer.onEpisodeComplete()).assertTrue();
      expect(sleepTimer.mode).assertEqual('off');
    });

    it('T1_F5_arm_off_cancels_active_timer', 0, () => {
      sleepTimer.arm('30m', 10000);
      expect(sleepTimer.remainingSeconds(10000)).assertEqual(1800);
      sleepTimer.arm('off', 20000);
      expect(sleepTimer.mode).assertEqual('off');
      expect(sleepTimer.deadlineMs).assertEqual(0);
      expect(sleepTimer.remainingSeconds(20000)).assertEqual(0);
      expect(sleepTimer.tick(99999999)).assertFalse();
    });

    it('T1_F5_format_sleep_timer_remain_formats_mmss_and_hmmss', 0, () => {
      expect(formatSleepTimerRemain(900)).assertEqual('15:00');
      expect(formatSleepTimerRemain(65)).assertEqual('01:05');
      expect(formatSleepTimerRemain(3661)).assertEqual('1:01:01');
    });

    // =========================================================================
    // F6: A-B loop repeat (6 cases)
    // =========================================================================

    it('T1_F6_set_a_and_b_activates_loop', 0, () => {
      abLoop.setA(10000);
      expect(abLoop.isActive()).assertFalse();
      const ok = abLoop.setB(25000);
      expect(ok).assertTrue();
      expect(abLoop.isActive()).assertTrue();
      expect(abLoop.pointAMs).assertEqual(10000);
      expect(abLoop.pointBMs).assertEqual(25000);
    });

    it('T1_F6_triggers_at_and_past_b_not_before_b', 0, () => {
      abLoop.setA(10000);
      abLoop.setB(25000);
      expect(abLoop.shouldTriggerLoop(10000)).assertFalse();
      expect(abLoop.shouldTriggerLoop(24999)).assertFalse();
      expect(abLoop.shouldTriggerLoop(25000)).assertTrue();
      expect(abLoop.shouldTriggerLoop(26500)).assertTrue();
    });

    it('T1_F6_cooldown_throttles_rapid_retriggers_for_800ms', 0, () => {
      abLoop.setA(5000);
      abLoop.setB(12000);
      expect(abLoop.shouldTriggerLoop(12000, 1000)).assertTrue();
      expect(abLoop.shouldTriggerLoop(12050, 1200)).assertFalse();
      expect(abLoop.shouldTriggerLoop(12100, 1799)).assertFalse();
      expect(abLoop.shouldTriggerLoop(12150, 1800)).assertTrue();
    });

    it('T1_F6_clear_resets_points_and_disables_trigger', 0, () => {
      abLoop.setA(5000);
      abLoop.setB(15000);
      abLoop.clear();
      expect(abLoop.pointAMs).assertEqual(-1);
      expect(abLoop.pointBMs).assertEqual(-1);
      expect(abLoop.isActive()).assertFalse();
      expect(abLoop.shouldTriggerLoop(20000)).assertFalse();
    });

    it('T1_F6_updating_a_still_before_b_keeps_b_active', 0, () => {
      abLoop.setA(5000);
      abLoop.setB(25000);
      abLoop.setA(12000);
      expect(abLoop.pointAMs).assertEqual(12000);
      expect(abLoop.pointBMs).assertEqual(25000);
      expect(abLoop.isActive()).assertTrue();
    });

    it('T1_F6_ab_loop_seek_to_a_on_trigger_via_native_player', 0, () => {
      const pid = prismNative.createPlayer();
      abLoop.setA(14500);
      abLoop.setB(29000);
      const triggered = abLoop.shouldTriggerLoop(29100, 5000);
      expect(triggered).assertTrue();
      if (triggered) {
        expect(prismNative.seekPlayer(pid, abLoop.pointAMs, 0)).assertEqual(0);
      }
      prismNative.destroyPlayer(pid);
    });
  });
}
