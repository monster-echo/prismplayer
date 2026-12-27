/**
 * Blu-ray BDMV (MPLS) & ISO-9660 primary volume / directory parser.
 * Supports parsing BDMV/PLAYLIST/*.mpls play items (45kHz PTS ticks), selecting the
 * longest main-feature playlist, and inspecting ISO-9660 disc layouts via random-access reader.
 */

export interface MplsPlayItem {
  clipName: string;
  codecId: string;
  inTime: number;
  outTime: number;
  durationMs: number;
  streamPath: string;
}

export interface MplsPlaylist {
  version: string;
  items: MplsPlayItem[];
  totalDurationMs: number;
  mainClipName: string;
  mainStreamPath: string;
}

export interface IsoFileEntry {
  name: string;
  isDirectory: boolean;
  isDir: boolean;
  extentLba: number;
  size: number;
}

export interface IsoDiscLayout {
  volumeId: string;
  volumeLabel: string;
  files: IsoFileEntry[];
  entries: IsoFileEntry[];
  hasBdmv: boolean;
  hasCertificate: boolean;
  mainVideoFile: string;
}

export type IsoByteReader = (offset: number, length: number) => Promise<ArrayBuffer>;

const ISO_SECTOR_SIZE = 2048;
const ISO_PVD_SECTOR = 16;

function readAscii(view: DataView, offset: number, length: number): string {
  if (offset < 0 || length <= 0 || offset + length > view.byteLength) return '';
  let out = '';
  for (let i = 0; i < length; i++) {
    const ch = view.getUint8(offset + i);
    if (ch === 0) break;
    out += String.fromCharCode(ch);
  }
  return out;
}

function isVideoExt(name: string): boolean {
  const lower = name.toLowerCase();
  return lower.endsWith('.mkv') || lower.endsWith('.m2ts') || lower.endsWith('.mp4') ||
    lower.endsWith('.ts') || lower.endsWith('.vob') || lower.endsWith('.mov') || lower.endsWith('.avi');
}

export class DiscPlaylistParser {
  /**
   * Parse a Blu-ray MPLS playlist binary buffer (`BDMV/PLAYLIST/xxxxx.mpls`).
   * Header: 4B "MPLS" + 4B version ("0100"/"0200"/"0300") + 4B PlayList_start_address (uint32 BE).
   */
  static parseMplsPlaylist(buffer: ArrayBuffer): MplsPlaylist {
    const empty: MplsPlaylist = {
      version: '',
      items: [],
      totalDurationMs: 0,
      mainClipName: '',
      mainStreamPath: ''
    };
    if (!buffer || buffer.byteLength < 20) return empty;
    const view = new DataView(buffer);
    const magic = readAscii(view, 0, 4);
    if (magic !== 'MPLS') return empty;
    const version = readAscii(view, 4, 4);
    const playListStart = view.getUint32(8, false);
    if (playListStart < 12 || playListStart + 10 > view.byteLength) {
      return {
        version,
        items: [],
        totalDurationMs: 0,
        mainClipName: '',
        mainStreamPath: ''
      };
    }

    const playListLength = view.getUint32(playListStart, false);
    const playListEnd = Math.min(view.byteLength, playListStart + 4 + playListLength);
    // +4: length, +6: reserved (2B), +8: number_of_PlayItems (2B), +10: number_of_SubPaths (2B)
    const numPlayItems = view.getUint16(playListStart + 6, false);
    let cursor = playListStart + 10;
    const items: MplsPlayItem[] = [];
    let totalDurationMs = 0;

    for (let i = 0; i < numPlayItems && cursor + 2 <= playListEnd; i++) {
      const itemLength = view.getUint16(cursor, false);
      const itemStart = cursor + 2;
      const itemEnd = itemStart + itemLength;
      if (itemLength < 20 || itemEnd > playListEnd) {
        break;
      }
      const clipName = readAscii(view, itemStart, 5).trim();
      const codecId = readAscii(view, itemStart + 5, 4).trim();
      // +9..+10: flags/connection_condition (2B), +11: ref_to_STC_id (1B)
      const inTime = view.getUint32(itemStart + 12, false);
      const outTime = view.getUint32(itemStart + 16, false);
      const ticks = outTime > inTime ? (outTime - inTime) : 0;
      const durationMs = Math.round(ticks / 45);
      if (clipName.length > 0) {
        items.push({
          clipName,
          codecId: codecId || 'M2TS',
          inTime,
          outTime,
          durationMs,
          streamPath: `BDMV/STREAM/${clipName}.m2ts`
        });
        totalDurationMs += durationMs;
      }
      cursor = itemEnd;
    }

    let mainClipName = '';
    let mainStreamPath = '';
    if (items.length > 0) {
      let best = items[0];
      for (let i = 1; i < items.length; i++) {
        if (items[i].durationMs > best.durationMs) {
          best = items[i];
        }
      }
      mainClipName = best.clipName;
      mainStreamPath = best.streamPath;
    }

    return {
      version,
      items,
      totalDurationMs,
      mainClipName,
      mainStreamPath
    };
  }

  /**
   * Select the main feature playlist from parsed MPLS candidates (longest total duration).
   */
  static selectMainFeaturePlaylist(playlists: MplsPlaylist[]): MplsPlaylist | null {
    if (!playlists || playlists.length === 0) return null;
    let best: MplsPlaylist | null = null;
    for (let i = 0; i < playlists.length; i++) {
      const p = playlists[i];
      if (!p || p.items.length === 0) continue;
      if (!best || p.totalDurationMs > best.totalDurationMs) {
        best = p;
      }
    }
    return best;
  }

  /**
   * Parse an ISO-9660 image's Primary Volume Descriptor (sector 16) and root directory entries.
   */
  static async parseIsoPrimaryVolumeAndFiles(reader: IsoByteReader): Promise<IsoDiscLayout> {
    const empty: IsoDiscLayout = {
      volumeId: '',
      volumeLabel: '',
      files: [],
      entries: [],
      hasBdmv: false,
      hasCertificate: false,
      mainVideoFile: ''
    };
    const pvdBuf = await reader(ISO_PVD_SECTOR * ISO_SECTOR_SIZE, ISO_SECTOR_SIZE);
    if (!pvdBuf || pvdBuf.byteLength < 190) return empty;

    const pvd = new DataView(pvdBuf);
    const descType = pvd.getUint8(0);
    const stdId = readAscii(pvd, 1, 5);
    if (descType !== 1 || stdId !== 'CD001') {
      return empty;
    }

    const volumeId = readAscii(pvd, 40, 32).trim();
    // Root Directory Record starts at byte 156 (34 bytes)
    const rootExtentLba = pvd.getUint32(156 + 2, true);
    const rootDataLen = pvd.getUint32(156 + 10, true);
    if (rootExtentLba === 0 || rootDataLen === 0 || rootDataLen > 4 * 1024 * 1024) {
      return {
        volumeId,
        volumeLabel: volumeId,
        files: [],
        entries: [],
        hasBdmv: false,
        hasCertificate: false,
        mainVideoFile: ''
      };
    }

    const dirBuf = await reader(rootExtentLba * ISO_SECTOR_SIZE, rootDataLen);
    if (!dirBuf || dirBuf.byteLength === 0) {
      return {
        volumeId,
        volumeLabel: volumeId,
        files: [],
        entries: [],
        hasBdmv: false,
        hasCertificate: false,
        mainVideoFile: ''
      };
    }

    const dirView = new DataView(dirBuf);
    const files: IsoFileEntry[] = [];
    let hasBdmv = false;
    let hasCertificate = false;
    let mainVideoFile = '';
    let mainVideoSize = -1;

    let offset = 0;
    while (offset < dirView.byteLength) {
      const recLen = dirView.getUint8(offset);
      if (recLen === 0) {
        // Zero padding until next 2048-byte sector boundary
        const nextSector = (Math.floor(offset / ISO_SECTOR_SIZE) + 1) * ISO_SECTOR_SIZE;
        if (nextSector <= offset || nextSector >= dirView.byteLength) break;
        offset = nextSector;
        continue;
      }
      if (recLen < 33 || offset + recLen > dirView.byteLength) break;

      const extentLba = dirView.getUint32(offset + 2, true);
      const dataSize = dirView.getUint32(offset + 10, true);
      const flags = dirView.getUint8(offset + 25);
      const isDirectory = (flags & 0x02) !== 0;
      const nameLen = dirView.getUint8(offset + 32);
      if (nameLen > 0 && offset + 33 + nameLen <= dirView.byteLength) {
        const firstByte = dirView.getUint8(offset + 33);
        // Skip "." (0x00) and ".." (0x01)
        if (!(nameLen === 1 && (firstByte === 0x00 || firstByte === 0x01))) {
          let rawName = readAscii(dirView, offset + 33, nameLen).trim();
          const semiIdx = rawName.indexOf(';');
          if (semiIdx >= 0) {
            rawName = rawName.substring(0, semiIdx);
          }
          if (rawName.length > 0) {
            files.push({
              name: rawName,
              isDirectory,
              isDir: isDirectory,
              extentLba,
              size: dataSize
            });
            const upper = rawName.toUpperCase();
            if (isDirectory && upper === 'BDMV') hasBdmv = true;
            if (isDirectory && upper === 'CERTIFICATE') hasCertificate = true;
            if (!isDirectory && isVideoExt(rawName) && dataSize > mainVideoSize) {
              mainVideoSize = dataSize;
              mainVideoFile = rawName;
            }
          }
        }
      }
      offset += recLen;
    }

    return {
      volumeId,
      volumeLabel: volumeId,
      files,
      entries: files,
      hasBdmv,
      hasCertificate,
      mainVideoFile
    };
  }
}
