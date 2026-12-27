import { fileIo as fs } from '@kit.CoreFileKit';
import { SubtitleChoice } from '../common/Types';

/**
 * 用户选定的外挂字幕正文落盘。
 *
 * 正文放 `<filesDir>/subtitles`（持久区，系统与「清缓存」都不会动），数据库只存元数据，
 * 这样下次打开播放页可以离线、零下载地恢复，而不是重新搜一遍。
 */
export class SubtitleStore {
  static dir(filesDir: string): string {
    return `${filesDir}/subtitles`;
  }

  /** 写入字幕正文并返回文件名；覆盖写入，同一条目只会留一个文件。 */
  static write(filesDir: string, itemId: string, format: string, text: string): string {
    if (!text || text.length === 0) {
      throw new Error('字幕内容为空');
    }
    const dir = SubtitleStore.dir(filesDir);
    // mkdirSync 在目录已存在时会抛 EEXIST（即便传了 recursion），必须自己判存在。
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    const file = `sub_${SubtitleStore.hash(itemId)}.${SubtitleStore.ext(format)}`;
    const handle = fs.openSync(`${dir}/${file}`, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(handle.fd, text);
    } finally {
      fs.closeSync(handle.fd);
    }
    return file;
  }

  static read(filesDir: string, file: string): string {
    if (!file) {
      throw new Error('字幕文件名缺失');
    }
    return fs.readTextSync(`${SubtitleStore.dir(filesDir)}/${file}`);
  }

  static remove(filesDir: string, file: string): void {
    if (!filesDir || !file || !/^sub_[a-zA-Z0-9_]+\.[a-z]+$/.test(file)) return;
    if (file.endsWith('.idx')) {
      try { fs.unlinkSync(SubtitleStore.dir(filesDir) + '/' + file.slice(0, -4) + '.sub'); } catch (_e) {}
    }
    try {
      fs.unlinkSync(`${SubtitleStore.dir(filesDir)}/${file}`);
    } catch (_e) {
      // Already gone: nothing to clean up.
    }
  }

  /** 解析数据库里的记录；字段缺失时给出可用默认值，坏 JSON 直接当没有。 */
  static parse(raw: string): SubtitleChoice | null {
    if (!raw) return null;
    try {
      const parsed = JSON.parse(raw) as SubtitleChoice;
      if (!parsed || !parsed.file) return null;
      return {
        label: parsed.label || '外挂字幕',
        lang: parsed.lang || 'und',
        format: parsed.format || 'srt',
        file: parsed.file,
        originUrl: parsed.originUrl || '',
        enabled: parsed.enabled !== false,
        source: parsed.source || 'online'
      };
    } catch (_e) {
      return null;
    }
  }

  private static ext(format: string): string {
    const f = (format || '').toLowerCase();
    if (f === 'ass' || f === 'ssa' || f === 'vtt' || f === 'smi') return f;
    return 'srt';
  }

  /** 条目 id 里可能有 `/`、`:` 甚至中文，用 32 位滚动哈希换一个安全文件名。 */
  static hash(value: string): string {
    let acc = 5381;
    for (let i = 0; i < value.length; i++) {
      acc = (acc * 31 + value.charCodeAt(i)) % 4294967296;
    }
    return acc.toString(16);
  }
}
