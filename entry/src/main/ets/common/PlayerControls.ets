import { computePictureRect, PictureRect } from './VideoLayout';

export type LongPressAction = 'none' | 'peek_mask' | 'speed_boost';
export type SleepTimerMode = 'off' | '15m' | '30m' | '60m' | 'episode';

/**
 * Clamps pinch-to-zoom video scale into [0.5, 3.0], falling back to 1.0 on non-finite input,
 * rounded to 2 decimal places.
 */
export function clampVideoZoom(scale: number): number {
  if (!Number.isFinite(scale)) {
    return 1.0;
  }
  const clamped = Math.max(0.5, Math.min(3.0, scale));
  return Number(clamped.toFixed(2));
}

/**
 * Normalizes a rotation angle to {0, 90, 180, 270} and advances clockwise by 90 degrees.
 */
export function nextVideoRotation(deg: number): number {
  if (!Number.isFinite(deg)) {
    return 90;
  }
  const snapped = Math.round(deg / 90) * 90;
  const norm = ((snapped % 360) + 360) % 360;
  return (norm + 90) % 360;
}

/**
 * Clamps audio sync delay into [-2000, 2000] ms, snapped to 50ms steps (normalizing -0 to 0).
 */
export function clampAudioDelayMs(ms: number): number {
  if (!Number.isFinite(ms)) {
    return 0;
  }
  const clamped = Math.max(-2000, Math.min(2000, ms));
  const snapped = Math.round(clamped / 50) * 50;
  return snapped === 0 ? 0 : snapped;
}

/**
 * Clamps software volume gain percentage into integer [100, 200].
 */
export function clampVolumeGainPct(pct: number): number {
  if (!Number.isFinite(pct)) {
    return 100;
  }
  return Math.round(Math.max(100, Math.min(200, pct)));
}

/**
 * Computes effective renderer volume in [0, 1] for AVPlayer / OH_AudioRenderer,
 * honoring mute and volume gain percentage without exceeding 1.0.
 */
export function computeEffectivePlayerVolume(volume: number, muted: boolean, gainPct: number): number {
  if (muted) {
    return 0;
  }
  const safeVol = Number.isFinite(volume) ? Math.max(0, Math.min(1, volume)) : 1.0;
  const safeGain = clampVolumeGainPct(gainPct) / 100;
  const scaled = Math.max(0, Math.min(1, safeVol * safeGain));
  return Number(scaled.toFixed(4));
}

/**
 * Resolves the long-press action, coordinating subtitle mask peek with speed boost.
 */
export function resolveLongPressAction(
  maskEnabled: boolean,
  maskAdjusting: boolean,
  screenLocked: boolean,
  inMaskZone: boolean = true
): LongPressAction {
  if (screenLocked || maskAdjusting) {
    return 'none';
  }
  if (maskEnabled && inMaskZone) {
    return 'peek_mask';
  }
  return 'speed_boost';
}

/**
 * Checks whether a touch Y coordinate (in vp) falls inside or near the subtitle occlusion mask band.
 */
export function isPointInMaskZone(
  touchYVp: number,
  picture: PictureRect,
  maskYTop: number,
  maskYBottom: number,
  paddingVp: number = 24
): boolean {
  if (!Number.isFinite(touchYVp) || touchYVp < 0 || !Number.isFinite(picture.heightVp) || picture.heightVp <= 0) {
    return false;
  }
  const topRatio = Number.isFinite(maskYTop) ? Math.max(0, Math.min(1, maskYTop)) : 0.78;
  const botRatio = Number.isFinite(maskYBottom) ? Math.max(topRatio, Math.min(1, maskYBottom)) : 0.96;
  const pad = Number.isFinite(paddingVp) && paddingVp >= 0 ? paddingVp : 0;
  const zoneTop = picture.topVp + topRatio * picture.heightVp - pad;
  const zoneBottom = picture.topVp + botRatio * picture.heightVp + pad;
  return touchYVp >= zoneTop && touchYVp <= zoneBottom;
}

/**
 * Computes the uniform scale factor needed so a rotated video surface fits inside the viewport
 * without clipping at 90 or 270 degrees.
 */
export function computeRotationFitScale(
  viewportWidthVp: number,
  viewportHeightVp: number,
  pictureWidthVp: number,
  pictureHeightVp: number,
  rotateDeg: number
): number {
  if (!Number.isFinite(rotateDeg)) {
    return 1;
  }
  const snapped = Math.round(rotateDeg / 90) * 90;
  const norm = ((snapped % 360) + 360) % 360;
  if (norm !== 90 && norm !== 270) {
    return 1;
  }
  if (
    !Number.isFinite(viewportWidthVp) || viewportWidthVp <= 0 ||
    !Number.isFinite(viewportHeightVp) || viewportHeightVp <= 0 ||
    !Number.isFinite(pictureWidthVp) || pictureWidthVp <= 0 ||
    !Number.isFinite(pictureHeightVp) || pictureHeightVp <= 0
  ) {
    return 1;
  }
  return Math.min(viewportWidthVp / pictureHeightVp, viewportHeightVp / pictureWidthVp);
}

/**
 * Computes the aligned on-screen video rectangle after applying rotation-fit and pinch zoom,
 * clamped to the clipped viewport so overlays (subtitles & mask band) stay visible and centered.
 */
export function computeAlignedPictureRect(
  viewportWidthVp: number,
  viewportHeightVp: number,
  aspect: number | undefined,
  videoScale: number,
  rotateDeg: number
): PictureRect {
  const vw = Number.isFinite(viewportWidthVp) && viewportWidthVp > 0 ? viewportWidthVp : 360;
  const vh = Number.isFinite(viewportHeightVp) && viewportHeightVp > 0 ? viewportHeightVp : 780;
  const safeAspect = aspect !== undefined && (!Number.isFinite(aspect) || aspect <= 0) ? 16 / 9 : aspect;
  const base = computePictureRect(vw, vh, safeAspect);
  const fitScale = computeRotationFitScale(vw, vh, base.widthVp, base.heightVp, rotateDeg);
  const zoom = clampVideoZoom(videoScale);
  const totalScale = zoom * fitScale;
  const snapped = Number.isFinite(rotateDeg) ? Math.round(rotateDeg / 90) * 90 : 0;
  const norm = ((snapped % 360) + 360) % 360;
  const rotated90 = norm === 90 || norm === 270;
  const rawW = (rotated90 ? base.heightVp : base.widthVp) * totalScale;
  const rawH = (rotated90 ? base.widthVp : base.heightVp) * totalScale;
  const widthVp = Math.min(vw, rawW);
  const heightVp = Math.min(vh, rawH);
  return {
    leftVp: (vw - widthVp) / 2,
    topVp: (vh - heightVp) / 2,
    widthVp,
    heightVp
  };
}

/**
 * Formats audio delay offset for UI display (e.g., "+150ms", "0ms", "-200ms").
 */
export function formatAudioDelayLabel(ms: number): string {
  const clamped = clampAudioDelayMs(ms);
  if (clamped > 0) {
    return `+${clamped}ms`;
  }
  return `${clamped}ms`;
}

/**
 * Formats remaining sleep timer seconds as MM:SS or H:MM:SS.
 */
export function formatSleepTimerRemain(sec: number): string {
  if (!Number.isFinite(sec) || sec <= 0) {
    return '00:00';
  }
  const total = Math.floor(sec);
  const hours = Math.floor(total / 3600);
  const mins = Math.floor((total % 3600) / 60);
  const secs = total % 60;
  const mm = mins < 10 ? `0${mins}` : `${mins}`;
  const ss = secs < 10 ? `0${secs}` : `${secs}`;
  if (hours > 0) {
    return `${hours}:${mm}:${ss}`;
  }
  return `${mm}:${ss}`;
}

/**
 * Stateful A-B repeat loop controller with 800ms cooldown when `nowMs` is supplied.
 */
export class AbLoopController {
  pointAMs: number = -1;
  pointBMs: number = -1;
  private lastTriggerAtMs: number = -1;
  private readonly cooldownMs: number = 800;

  isActive(): boolean {
    return this.pointAMs >= 0 && this.pointBMs > this.pointAMs;
  }

  setA(ms: number): void {
    if (!Number.isFinite(ms)) {
      return;
    }
    this.pointAMs = Math.max(0, Math.round(ms));
    if (this.pointBMs >= 0 && this.pointAMs >= this.pointBMs) {
      this.pointBMs = -1;
    }
    this.lastTriggerAtMs = -1;
  }

  setB(ms: number): boolean {
    if (this.pointAMs < 0 || !Number.isFinite(ms)) {
      return false;
    }
    const rounded = Math.round(ms);
    if (rounded <= this.pointAMs) {
      return false;
    }
    this.pointBMs = rounded;
    this.lastTriggerAtMs = -1;
    return true;
  }

  clear(): void {
    this.pointAMs = -1;
    this.pointBMs = -1;
    this.lastTriggerAtMs = -1;
  }

  shouldTriggerLoop(posMs: number, nowMs?: number): boolean {
    if (!this.isActive() || !Number.isFinite(posMs) || posMs < this.pointBMs) {
      return false;
    }
    if (nowMs !== undefined) {
      if (!Number.isFinite(nowMs)) {
        return false;
      }
      if (this.lastTriggerAtMs >= 0 && nowMs - this.lastTriggerAtMs < this.cooldownMs) {
        return false;
      }
      this.lastTriggerAtMs = nowMs;
      return true;
    }
    return true;
  }
}

/**
 * Stateful sleep timer controller supporting fixed minute durations and end-of-episode pause.
 */
export class SleepTimerController {
  mode: SleepTimerMode = 'off';
  deadlineMs: number = 0;
  private armedDeadline: boolean = false;

  arm(mode: SleepTimerMode, nowMs: number = Date.now()): void {
    this.mode = mode;
    if (mode === '15m' || mode === '30m' || mode === '60m') {
      const mins = mode === '15m' ? 15 : (mode === '30m' ? 30 : 60);
      const baseNow = Number.isFinite(nowMs) ? nowMs : Date.now();
      this.deadlineMs = baseNow + mins * 60000;
      this.armedDeadline = true;
    } else {
      this.deadlineMs = 0;
      this.armedDeadline = false;
    }
  }

  remainingSeconds(nowMs: number = Date.now()): number {
    if ((this.mode !== '15m' && this.mode !== '30m' && this.mode !== '60m') || !this.armedDeadline) {
      return 0;
    }
    const baseNow = Number.isFinite(nowMs) ? nowMs : Date.now();
    return Math.max(0, Math.ceil((this.deadlineMs - baseNow) / 1000));
  }

  tick(nowMs: number): boolean {
    if (
      (this.mode === '15m' || this.mode === '30m' || this.mode === '60m') &&
      this.armedDeadline &&
      Number.isFinite(nowMs) &&
      nowMs >= this.deadlineMs
    ) {
      this.mode = 'off';
      this.deadlineMs = 0;
      this.armedDeadline = false;
      return true;
    }
    return false;
  }

  onEpisodeComplete(): boolean {
    if (this.mode === 'episode') {
      this.mode = 'off';
      this.deadlineMs = 0;
      this.armedDeadline = false;
      return true;
    }
    return false;
  }
}

/** Controls cover the viewport bottom, but letterboxing can already provide the entire clearance. */
export function subtitleClearance(picture: PictureRect, viewportHeight: number, controlsHeight: number): number {
  const overlap = picture.topVp + picture.heightVp - (viewportHeight - controlsHeight);
  return Math.min(Math.max(0, picture.heightVp - 48), 16 + Math.max(0, Math.ceil(overlap)));
}
