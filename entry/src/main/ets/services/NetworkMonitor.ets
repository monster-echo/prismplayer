import { connection } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

export type NetworkEventKind = 'available' | 'capabilities_change' | 'lost' | 'unavailable';

export interface NetworkChangeEvent {
  kind: NetworkEventKind;
  netId: number;
  bearerTypes: number[];
  isConnected: boolean;
  switched: boolean;
  timestampMs: number;
}

export interface NetConnectionLike {
  onAvailable: (callback: (netId: number) => void) => void;
  onCapabilitiesChange: (callback: (netId: number, bearerTypes: number[]) => void) => void;
  onLost: (callback: (netId: number) => void) => void;
  onUnavailable: (callback: () => void) => void;
  register: (callback: (error?: BusinessError) => void) => void;
  unregister: (callback: (error?: BusinessError) => void) => void;
}

export type NetConnectionFactory = () => NetConnectionLike;

class SystemNetConnectionAdapter implements NetConnectionLike {
  private readonly raw: connection.NetConnection;

  constructor(raw: connection.NetConnection) {
    this.raw = raw;
  }

  onAvailable(callback: (netId: number) => void): void {
    this.raw.on('netAvailable', (handle: connection.NetHandle) => {
      callback(handle ? handle.netId : 0);
    });
  }

  onCapabilitiesChange(callback: (netId: number, bearerTypes: number[]) => void): void {
    this.raw.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
      const netId = info?.netHandle ? info.netHandle.netId : 0;
      const rawBearers = info?.netCap?.bearerTypes || [];
      const bearers: number[] = [];
      for (let i = 0; i < rawBearers.length; i++) {
        bearers.push(Number(rawBearers[i]));
      }
      callback(netId, bearers);
    });
  }

  onLost(callback: (netId: number) => void): void {
    this.raw.on('netLost', (handle: connection.NetHandle) => {
      callback(handle ? handle.netId : 0);
    });
  }

  onUnavailable(callback: () => void): void {
    this.raw.on('netUnavailable', () => {
      callback();
    });
  }

  register(callback: (error?: BusinessError) => void): void {
    this.raw.register((err: BusinessError) => {
      callback(err);
    });
  }

  unregister(callback: (error?: BusinessError) => void): void {
    this.raw.unregister((err: BusinessError) => {
      callback(err);
    });
  }
}

function defaultNetConnectionFactory(): NetConnectionLike {
  return new SystemNetConnectionAdapter(connection.createNetConnection());
}

function bearerListsEqual(a: number[], b: number[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  const sa = a.slice().sort((x: number, y: number) => x - y);
  const sb = b.slice().sort((x: number, y: number) => x - y);
  for (let i = 0; i < sa.length; i++) {
    if (sa[i] !== sb[i]) {
      return false;
    }
  }
  return true;
}

export class NetworkMonitor {
  private readonly factory: NetConnectionFactory;
  private readonly nowFn: () => number;
  private conn: NetConnectionLike | null = null;
  private onChange: ((event: NetworkChangeEvent) => void) | null = null;
  private started: boolean = false;
  private hasConnectedOnce: boolean = false;
  private disconnectedSinceLastOk: boolean = false;
  private lastNetId: number = 0;
  private lastBearerTypes: number[] = [];

  constructor(factory?: NetConnectionFactory, nowFn?: () => number) {
    this.factory = factory || defaultNetConnectionFactory;
    this.nowFn = nowFn || (() => Date.now());
  }

  isRunning(): boolean {
    return this.started;
  }

  getCurrentNetId(): number {
    return this.lastNetId;
  }

  getCurrentBearerTypes(): number[] {
    return this.lastBearerTypes.slice();
  }

  start(onChange: (event: NetworkChangeEvent) => void): void {
    this.stop();
    this.onChange = onChange;
    this.started = true;
    try {
      const conn = this.factory();
      this.conn = conn;
      conn.onAvailable((netId: number) => {
        this.dispatchAvailable(netId);
      });
      conn.onCapabilitiesChange((netId: number, bearerTypes: number[]) => {
        this.dispatchCapabilitiesChange(netId, bearerTypes);
      });
      conn.onLost((netId: number) => {
        this.dispatchLost(netId);
      });
      conn.onUnavailable(() => {
        this.dispatchUnavailable();
      });
      conn.register((_err?: BusinessError) => {});
    } catch (_e) {
      // Allow unit tests / environments without NetManager service to still use dispatchers
    }
  }

  stop(): void {
    this.started = false;
    this.onChange = null;
    if (this.conn) {
      const activeConn = this.conn;
      this.conn = null;
      try {
        activeConn.unregister((_err?: BusinessError) => {});
      } catch (_e) {
      }
    }
    this.hasConnectedOnce = false;
    this.disconnectedSinceLastOk = false;
    this.lastNetId = 0;
    this.lastBearerTypes = [];
  }

  dispatchAvailable(netId: number): void {
    if (!this.started) {
      return;
    }
    const switched = this.hasConnectedOnce &&
      (this.disconnectedSinceLastOk || (netId > 0 && this.lastNetId > 0 && netId !== this.lastNetId));
    this.hasConnectedOnce = true;
    this.disconnectedSinceLastOk = false;
    if (netId > 0) {
      this.lastNetId = netId;
    }
    this.emit({
      kind: 'available',
      netId: this.lastNetId,
      bearerTypes: this.lastBearerTypes.slice(),
      isConnected: true,
      switched,
      timestampMs: this.nowFn()
    });
  }

  dispatchCapabilitiesChange(netId: number, bearerTypes: number[]): void {
    if (!this.started) {
      return;
    }
    const nextBearers = bearerTypes.slice();
    const netChanged = netId > 0 && this.lastNetId > 0 && netId !== this.lastNetId;
    const bearersChanged = this.lastBearerTypes.length > 0 && nextBearers.length > 0 &&
      !bearerListsEqual(this.lastBearerTypes, nextBearers);
    const switched = this.hasConnectedOnce &&
      (this.disconnectedSinceLastOk || netChanged || bearersChanged);

    this.hasConnectedOnce = true;
    this.disconnectedSinceLastOk = false;
    if (netId > 0) {
      this.lastNetId = netId;
    }
    this.lastBearerTypes = nextBearers;

    this.emit({
      kind: 'capabilities_change',
      netId: this.lastNetId,
      bearerTypes: this.lastBearerTypes.slice(),
      isConnected: true,
      switched,
      timestampMs: this.nowFn()
    });
  }

  dispatchLost(netId: number): void {
    if (!this.started) {
      return;
    }
    this.disconnectedSinceLastOk = true;
    this.emit({
      kind: 'lost',
      netId: netId > 0 ? netId : this.lastNetId,
      bearerTypes: this.lastBearerTypes.slice(),
      isConnected: false,
      switched: false,
      timestampMs: this.nowFn()
    });
  }

  dispatchUnavailable(): void {
    if (!this.started) {
      return;
    }
    this.disconnectedSinceLastOk = true;
    this.emit({
      kind: 'unavailable',
      netId: 0,
      bearerTypes: [],
      isConnected: false,
      switched: false,
      timestampMs: this.nowFn()
    });
  }

  private emit(event: NetworkChangeEvent): void {
    if (this.onChange) {
      this.onChange(event);
    }
  }
}
