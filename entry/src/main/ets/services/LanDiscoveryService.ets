import { connection, socket } from '@kit.NetworkKit';
import { MediaSourceType } from '../common/Types';

export interface DiscoveredLanService {
  id: string;
  ip: string;
  port: number;
  name: string;
  tag: string;
  type: MediaSourceType;
  baseUrl: string;
  rootPath: string;
  alist302: boolean;
  insecureTls: boolean;
}

interface PortSpec {
  port: number;
  name: string;
  tag: string;
  type: MediaSourceType;
  scheme: string;
  urlSuffix: string;
  rootPath: string;
  alist302: boolean;
  insecureTls: boolean;
}

const PROBE_PORTS: PortSpec[] = [
  { port: 8096, name: 'Emby / Jellyfin', tag: 'Emby', type: 'emby', scheme: 'http', urlSuffix: '', rootPath: '/', alist302: false, insecureTls: true },
  { port: 32400, name: 'Plex 媒体库', tag: 'Plex', type: 'plex', scheme: 'http', urlSuffix: '', rootPath: '/', alist302: false, insecureTls: true },
  { port: 5244, name: 'Alist / OpenList', tag: 'Alist', type: 'alist', scheme: 'http', urlSuffix: '/dav', rootPath: '/', alist302: true, insecureTls: true },
  { port: 5005, name: 'NAS WebDAV', tag: 'WebDAV', type: 'webdav', scheme: 'http', urlSuffix: '', rootPath: '/', alist302: false, insecureTls: true },
  { port: 5006, name: '群晖 WebDAV', tag: 'HTTPS', type: 'webdav', scheme: 'https', urlSuffix: '', rootPath: '/video', alist302: false, insecureTls: true },
  { port: 445, name: '局域网 SMB 共享', tag: 'SMB', type: 'smb', scheme: 'smb', urlSuffix: '/', rootPath: '/', alist302: false, insecureTls: false }
];

export class LanScanToken {
  cancelled: boolean = false;
  cancel(): void {
    this.cancelled = true;
  }
}

interface LocalSubnetInfo {
  prefix: string;
  selfHost: number;
}

export class LanDiscoveryService {
  /** 获取当前设备在局域网中的私有 IPv4 地址（如 "192.168.1.42"）；未连局域网返回空串。 */
  static getLocalIpAddress(): string {
    const info = LanDiscoveryService.getLocalSubnet();
    if (!info) return '';
    return `${info.prefix}.${info.selfHost}`;
  }

  /** 获取当前默认网络的私有 IPv4 网段前缀（如 "192.168.1"）与本机末段。 */
  static getLocalSubnet(): LocalSubnetInfo | null {
    try {
      const netHandle = connection.getDefaultNetSync();
      if (!netHandle || netHandle.netId <= 0) {
        return null;
      }
      const props = connection.getConnectionPropertiesSync(netHandle);
      const addrs = props?.linkAddresses || [];
      for (let i = 0; i < addrs.length; i++) {
        const ip = addrs[i]?.address?.address || '';
        const parts = ip.split('.');
        if (parts.length !== 4) continue;
        const a = parseInt(parts[0], 10);
        const b = parseInt(parts[1], 10);
        const d = parseInt(parts[3], 10);
        const isPrivate = a === 192 && b === 168 || a === 10 || (a === 172 && b >= 16 && b <= 31);
        if (isPrivate && d >= 1 && d <= 254) {
          const res: LocalSubnetInfo = { prefix: `${parts[0]}.${parts[1]}.${parts[2]}`, selfHost: d };
          return res;
        }
      }
    } catch (_e) {
      // Fall through to null
    }
    return null;
  }

  /** TCP 端口快速探活：无论成功/超时均立即关闭 socket，不泄漏 fd。 */
  private static async probePort(ip: string, port: number, timeoutMs: number): Promise<boolean> {
    let tcp: socket.TCPSocket | null = null;
    try {
      tcp = socket.constructTCPSocketInstance();
      await tcp.connect({
        address: { address: ip, port, family: 1 },
        timeout: timeoutMs
      });
      return true;
    } catch (_e) {
      return false;
    } finally {
      if (tcp) {
        try {
          await tcp.close();
        } catch (_e) {
          // Ignore close error
        }
      }
    }
  }

  /** 生成优先扫描顺序：常见静态 NAS 段（1~30, 100~120, 200~254）优先，其余补全。 */
  private static buildHostOrder(selfHost: number): number[] {
    const seen: Set<number> = new Set<number>();
    if (selfHost >= 1 && selfHost <= 254) {
      seen.add(selfHost);
    }
    const order: number[] = [];
    const pushRange = (start: number, end: number): void => {
      for (let h = start; h <= end; h++) {
        if (!seen.has(h)) {
          seen.add(h);
          order.push(h);
        }
      }
    };
    pushRange(2, 30);
    pushRange(100, 125);
    pushRange(200, 254);
    pushRange(1, 1);
    pushRange(31, 99);
    pushRange(126, 199);
    return order;
  }

  /**
   * 并发扫描局域网常见 NAS / 影音服务端口，发现即回调，支持中途取消。
   */
  static async scan(
    token: LanScanToken,
    onFound: (svc: DiscoveredLanService) => void,
    onProgress: (scannedHosts: number, totalHosts: number, subnetLabel: string) => void
  ): Promise<number> {
    const info = LanDiscoveryService.getLocalSubnet();
    const prefix = info ? info.prefix : '192.168.1';
    const selfHost = info ? info.selfHost : -1;
    const hosts = LanDiscoveryService.buildHostOrder(selfHost);
    const subnetLabel = `${prefix}.x`;
    const total = hosts.length;
    let scanned = 0;
    let foundCount = 0;
    let cursor = 0;

    onProgress(0, total, subnetLabel);

    const workerCount = 16;
    const runWorker = async (): Promise<void> => {
      while (!token.cancelled) {
        const idx = cursor;
        cursor += 1;
        if (idx >= total) break;
        const ip = `${prefix}.${hosts[idx]}`;
        // 对同一台主机并发探测 6 个端口（单次超时 380ms），快速收敛
        const checks: Promise<boolean>[] = [];
        for (let p = 0; p < PROBE_PORTS.length; p++) {
          checks.push(LanDiscoveryService.probePort(ip, PROBE_PORTS[p].port, 380));
        }
        const results = await Promise.all(checks);
        if (token.cancelled) break;
        for (let p = 0; p < PROBE_PORTS.length; p++) {
          if (!results[p]) continue;
          const spec = PROBE_PORTS[p];
          const baseUrl = spec.scheme === 'smb'
            ? `smb://${ip}${spec.urlSuffix}`
            : `${spec.scheme}://${ip}:${spec.port}${spec.urlSuffix}`;
          foundCount += 1;
          onFound({
            id: `${ip}_${spec.port}`,
            ip,
            port: spec.port,
            name: `${spec.name} (${hosts[idx]})`,
            tag: spec.tag,
            type: spec.type,
            baseUrl,
            rootPath: spec.rootPath,
            alist302: spec.alist302,
            insecureTls: spec.insecureTls
          });
        }
        scanned += 1;
        if (scanned % 4 === 0 || scanned === total) {
          onProgress(scanned, total, subnetLabel);
        }
      }
    };

    const workers: Promise<void>[] = [];
    for (let w = 0; w < workerCount; w++) {
      workers.push(runWorker());
    }
    await Promise.all(workers);
    return foundCount;
  }
}
