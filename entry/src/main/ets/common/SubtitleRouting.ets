import { PlayerTrackItem } from './Types';

export class SubtitleRouting {
  // Synthetic selections never go to AVPlayer. They only identify container streams.
  static readonly containerBase: number = 1000000;

  static bitmap(codec: string): boolean {
    return /pgs|hdmv|vobsub|dvd|dvb_sub|xsub/i.test(codec);
  }

  static time(position: number, delay: number): number {
    return Math.round(position - delay);
  }

  static stream(index: number): number {
    return index >= SubtitleRouting.containerBase ? index - SubtitleRouting.containerBase : index;
  }

  // Preserve engine-specific IDs for text. PGS always uses FFmpeg's own stream index.
  static merge(native: PlayerTrackItem[], probed: PlayerTrackItem[], unified: boolean): PlayerTrackItem[] {
    const subs = probed.filter(t => t.kind === 'subtitle');
    if (!subs.length) return native;
    const result = native.filter(t => t.kind !== 'subtitle');
    const text = native.filter(t => t.kind === 'subtitle' && !SubtitleRouting.bitmap(t.codec));
    const used: number[] = [];
    for (const t of subs) {
      const isBitmap = SubtitleRouting.bitmap(t.codec);
      const match = !isBitmap && !unified
        ? text.find(r => used.indexOf(r.index) < 0 && r.index === t.index &&
          (r.language === t.language || r.language === 'und' || t.language === 'und')) : undefined;
      if (match) used.push(match.index);
      result.push({
        index: match ? match.index : SubtitleRouting.containerBase + t.index,
        codec: t.codec, kind: 'subtitle', language: t.language, label: t.label,
        details: match || isBitmap ? '' : '切换至软解播放'
      });
    }
    return result;
  }
}
