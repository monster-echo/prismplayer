import type { MediaItem } from './Types';

/** The Harmony IJK binding can return numeric strings despite the declared return types. */
export class PlaybackTelemetry {
  private static display(value: number, digits: number, factor: number = 1): string {
    const n = Number(value);
    return Number.isFinite(n) && n >= 0 ? (n * factor).toFixed(digits) : '—';
  }

  static frames(source: number, decoded: number, output: number): string {
    const reference = source > 0 ? `片源 ${PlaybackTelemetry.display(source, 2)} · ` : '';
    return `${reference}解码 ${PlaybackTelemetry.display(decoded, 1)} · 输出 ${PlaybackTelemetry.display(output, 1)} fps`;
  }

  static queue(videoMs: number, dropRatio: number): string {
    const rate = Number(dropRatio);
    const drop = rate >= 0 && rate <= 1 ? PlaybackTelemetry.display(rate, 1, 100) + '%' : '—';
    return `视频队列 ${PlaybackTelemetry.display(videoMs, 1, 0.001)} s · 丢帧率 ${drop}`;
  }

  static queueEndMs(positionMs: number, durationMs: number, queueMs: number): number {
    if (!Number.isFinite(queueMs) || queueMs <= 0 || positionMs < 0 || durationMs <= positionMs) return 0;
    return Math.min(durationMs, positionMs + queueMs);
  }

  // getMediaVersions already applies library visibility and movie grouping. Never
  // switch to a different source or to a substantially different cut automatically.
  static compatibleEdition(current: MediaItem, candidate: MediaItem, durationMs: number): boolean {
    if (current.mediaType !== 'movie' || candidate.mediaType !== 'movie' ||
      current.sourceId !== candidate.sourceId || current.id === candidate.id) return false;
    if (current.tmdbId > 0 && candidate.tmdbId > 0) {
      if (current.tmdbId !== candidate.tmdbId) return false;
    } else if (current.year <= 0 || current.year !== candidate.year) return false;
    return durationMs <= 0 || candidate.durationMs <= 0 || Math.abs(durationMs - candidate.durationMs) <= 5000;
  }
}
