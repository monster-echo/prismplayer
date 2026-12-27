import { SubtitleCue } from './Types';

export interface SubtitleAnchor {
  original: number;
  video: number;
}

export interface SubtitleTransform {
  rate: number;
  offset: number;
}

/** Video time = original subtitle time * rate + offset. Positive offset delays a line. */
export class SubtitleCalibration {
  static fit(first: SubtitleAnchor, last: SubtitleAnchor): SubtitleTransform | null {
    const span = last.original - first.original;
    if (span < 60000 || last.video - first.video < 60000) return null;
    const rate = (last.video - first.video) / span;
    const offset = first.video - rate * first.original;
    if (!SubtitleCalibration.valid(rate, offset)) return null;
    return { rate, offset };
  }

  static valid(rate: number, offset: number): boolean {
    return Number.isFinite(rate) && Number.isFinite(offset) &&
      rate >= 0.9 && rate <= 1.1 && Math.abs(offset) <= 120000;
  }

  static apply(cues: SubtitleCue[], transform: SubtitleTransform): SubtitleCue[] {
    return cues.map((cue: SubtitleCue): SubtitleCue => {
      const start = Math.round(cue.startMs * transform.rate + transform.offset);
      const end = Math.round(cue.endMs * transform.rate + transform.offset);
      return {
        index: cue.index, startMs: start, endMs: Math.max(start + 1, end), text: cue.text,
        alignment: cue.alignment, colorHex: cue.colorHex, isBold: cue.isBold,
        isItalic: cue.isItalic, layer: cue.layer
      };
    });
  }
}
