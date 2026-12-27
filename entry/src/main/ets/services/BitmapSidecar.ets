import { fileIo as fs } from '@kit.CoreFileKit';
import { ExternalSubtitleTrack, MediaSource } from '../common/Types';
import { Formatters } from '../common/Formatters';
import { SmbClient } from './SmbClient';
import { WebDavClient } from './WebDavClient';
import { SubtitleStore } from './SubtitleStore';

/** External PGS is binary. Never send it through the text decoder or a video stream. */
export class BitmapSidecar {
  private static readonly LIMIT: number = 128 * 1024 * 1024;
  private static readonly CHUNK: number = 4 * 1024 * 1024;

  static isSup(url: string, format: string = ''): boolean {
    return format.toLowerCase() === 'sup' || url.split('?')[0].split('#')[0].toLowerCase().endsWith('.sup');
  }

  static track(url: string, label: string, file: string = '', pairedUrl: string = ''): ExternalSubtitleTrack {
    const lang = Formatters.detectSubtitleLanguage(label).lang;
    return {
      id: 'sup_' + SubtitleStore.hash(url), label, sourceUrl: url, format: 'sup', cues: [], bitmapPath: file, pairedUrl,
      langTag: lang === 'zh' || lang === 'en' || lang === 'zh-en' || lang === 'ja' || lang === 'ko' ? lang : 'und'
    };
  }

  private static async append(fd: number, data: ArrayBuffer): Promise<void> {
    if (data.byteLength === 0 || data.byteLength > BitmapSidecar.LIMIT) throw new Error('字幕文件为空或超过 128 MB');
    const written = await fs.write(fd, data);
    if (written !== data.byteLength) throw new Error('字幕未写完整，请检查可用空间');
  }

  private static async fetchRemote(fd: number, url: string, source: MediaSource): Promise<void> {
    if (source.type === 'smb') {
      await BitmapSidecar.append(fd, await SmbClient.fetchBytes(url, source, BitmapSidecar.LIMIT + 1));
      return;
    }
    if (source.type !== 'webdav' && source.type !== 'alist') throw new Error('请通过本地文件导入 SUP');
    const base = source.baseUrl.match(/^https?:\/\/[^/]+/i);
    const origin = url.match(/^https?:\/\/[^/]+/i);
    if (!base || !origin || base[0].toLowerCase() !== origin[0].toLowerCase()) throw new Error('请从当前服务器选择字幕');
    const auth = Formatters.buildBasicAuthHeader(source.username, source.password);
    let pos = 0;
    while (pos < BitmapSidecar.LIMIT) {
      const res = await WebDavClient.fetchRangeChunkForNative(url, auth, pos,
        pos + BitmapSidecar.CHUNK - 1, source.allowInsecureTls);
      if (res.statusCode !== 206 && !(pos === 0 && res.statusCode === 200)) throw new Error('无法读取远程字幕');
      if (res.totalSize > BitmapSidecar.LIMIT || pos + res.data.byteLength > BitmapSidecar.LIMIT) {
        throw new Error('SUP 字幕超过 128 MB');
      }
      await BitmapSidecar.append(fd, res.data);
      pos += res.data.byteLength;
      if (res.statusCode === 200 || pos === res.totalSize) return;
      if (res.totalSize <= pos) throw new Error('服务器未返回完整字幕长度');
    }
    throw new Error('未能完整读取 SUP');
  }

  private static async copy(url: string, source: MediaSource | undefined, path: string, kind: string): Promise<void> {
    const dest = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      if (!source || source.type === 'local') {
        const src = await fs.open(url, fs.OpenMode.READ_ONLY);
        try {
          const stat = await fs.stat(src.fd);
          if (stat.size <= 0 || stat.size > BitmapSidecar.LIMIT) throw new Error('字幕文件为空或超过 128 MB');
          await fs.copyFile(src.fd, dest.fd);
        } finally { await fs.close(src); }
      } else {
        await BitmapSidecar.fetchRemote(dest.fd, url, source);
      }
      const stat = await fs.stat(dest.fd);
      if (kind === 'idx' && stat.size > 4 * 1024 * 1024) throw new Error('字幕文件索引过大');
      const header = new ArrayBuffer(4);
      if (await fs.read(dest.fd, header, { offset: 0, length: 4 }) !== 4) throw new Error('字幕文件不完整');
      const h = new Uint8Array(header);
      if (kind === 'sup' && (h[0] !== 80 || h[1] !== 71)) throw new Error('SUP 文件头无效');
      if (kind === 'idx' && (h[0] !== 35 || h[1] !== 32 || h[2] !== 86 || h[3] !== 111)) {
        throw new Error('字幕文件不是 VobSub 索引');
      }
      if (kind === 'sub' && (h[0] !== 0 || h[1] !== 0 || h[2] !== 1 || h[3] !== 186)) {
        throw new Error('字幕文件不是 DVD 图形数据');
      }
    } finally { await fs.close(dest); }
  }

  // Use a generated basename, never a filename from the remote server.
  static async stage(track: ExternalSubtitleTrack, source: MediaSource | undefined, dir: string): Promise<string> {
    if (!dir) throw new Error('字幕目录不可用');
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const name = 'sub_' + track.id + '_' + Date.now() + '_' + Math.floor(Math.random() * 1000000);
    const ext = track.pairedUrl ? 'idx' : 'sup';
    const file = name + '.' + ext;
    try {
      await BitmapSidecar.copy(track.sourceUrl, source, dir + '/' + file, ext);
      if (track.pairedUrl) {
        await BitmapSidecar.copy(track.pairedUrl, source, dir + '/' + name + '.sub', 'sub');
      }
      return file;
    } catch (e) {
      try { fs.unlinkSync(dir + '/' + file); } catch (_e) {}
      if (track.pairedUrl) {
        try { fs.unlinkSync(dir + '/' + name + '.sub'); } catch (_e) {}
      }
      throw new Error(e instanceof Error ? e.message : '无法载入图形字幕');
    }
  }
}
