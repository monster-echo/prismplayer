import { PlayerTrackItem, SubtitleCue } from './Types';
import type { NativeTrackInfo } from 'libprismplayer.so';

interface IjkStreamInfo {
  index?: number;
  type?: string;
  codec_type?: string;
  codec_name?: string;
  language?: string;
  title?: string;
}

interface IjkMediaMeta {
  streams?: IjkStreamInfo[];
}

/** FFmpeg/IJK use the full stream index. Display numbers are only meaningful within each kind. */
export class SoftTrackCatalog {
  static fromProbe(streams: NativeTrackInfo[]): PlayerTrackItem[] {
    const rows: PlayerTrackItem[] = [];
    let audioNo = 0;
    let subtitleNo = 0;
    for (const stream of streams) {
      if (stream.trackType !== 0 && stream.trackType !== 2) continue;
      if (!Number.isInteger(stream.index) || stream.index < 0 || rows.some(t => t.index === stream.index)) continue;
      const audio = stream.trackType === 0;
      const prefix = audio ? `音轨 ${++audioNo}` : `字幕 ${++subtitleNo}`;
      const lang = stream.language || 'und';
      const language = SoftTrackCatalog.languageName(lang);
      const title = (stream.title || '').trim();
      const name = title && title !== language ? title : prefix;
      const details: string[] = [];
      if (audio && stream.channels > 0) details.push(`${stream.channels} 声道`);
      if (audio && stream.sampleRate > 0) details.push(`${stream.sampleRate / 1000} kHz`);
      rows.push({
        index: stream.index, kind: audio ? 'audio' : 'subtitle',
        label: language ? `${language} · ${name}` : name,
        language: lang, codec: stream.mimeType || '', details: details.join(' · ')
      });
    }
    return rows;
  }

  private static languageName(lang: string): string {
    const lower = lang.toLowerCase();
    if (lower === 'chi' || lower === 'zho' || lower === 'zh') return '中文';
    if (lower === 'eng' || lower === 'en') return '英语';
    if (lower === 'jpn' || lower === 'ja') return '日语';
    if (lower === 'kor' || lower === 'ko') return '韩语';
    return lower === 'und' ? '' : lang;
  }

  // Older IJK builds return JSON. Some expose only the current decoder as key/value text.
  static fromMetadata(raw: string): PlayerTrackItem[] {
    if (!raw || !raw.trim().startsWith('{')) return [];
    try {
      const meta = JSON.parse(raw) as IjkMediaMeta;
      if (!meta.streams || !Array.isArray(meta.streams)) return [];
      const streams: NativeTrackInfo[] = [];
      for (let i = 0; i < meta.streams.length; i++) {
        const st = meta.streams[i];
        if (!st) continue;
        const kind = st.type || st.codec_type || '';
        if (kind !== 'audio' && kind !== 'subtitle' && kind !== 'timedtext') continue;
        streams.push({
          index: st.index === undefined ? i : Number(st.index), trackType: kind === 'audio' ? 0 : 2,
          mimeType: st.codec_name || '', title: st.title || '', language: st.language || '',
          channels: 0, sampleRate: 0, width: 0, height: 0
        });
      }
      return SoftTrackCatalog.fromProbe(streams);
    } catch (_e) {
      return [];
    }
  }

  static timedCue(raw: string, position: number, id: number): SubtitleCue | null {
    const text = raw.replace(/\{\\[^}]*\}/g, '').replace(/\\[Nn]/g, '\n').trim();
    if (!text) return null;
    return { index: id, startMs: position, endMs: position + 30000, text,
      alignment: 2, colorHex: '', isBold: false, isItalic: false, layer: 0 };
  }
}

/** IJK sends text and clear events, not start/end pairs. Retain the recent window
 * so a positive offset still works after the decoder clears the current line. */
export class SoftTextTimeline {
  private cues: SubtitleCue[] = [];
  private sequence: number = 0;

  reset(): void {
    this.cues = [];
  }

  push(raw: string, positionMs: number): void {
    const last = this.cues[this.cues.length - 1];
    if (last && positionMs < last.startMs) {
      this.reset();
    } else if (last) {
      last.endMs = Math.min(last.endMs, positionMs);
    }
    const cue = SoftTrackCatalog.timedCue(raw, positionMs, ++this.sequence);
    if (cue) this.cues.push(cue);
    while (this.cues.length > 128 || (this.cues.length > 0 && this.cues[0].endMs < positionMs - 60000)) {
      this.cues.shift();
    }
  }

  at(positionMs: number, delayMs: number): SubtitleCue | null {
    const target = positionMs - delayMs;
    for (let i = this.cues.length - 1; i >= 0; i--) {
      const cue = this.cues[i];
      if (cue.startMs <= target) return target < cue.endMs ? cue : null;
    }
    return null;
  }
}
