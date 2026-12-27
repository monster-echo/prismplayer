import { avSession } from '@kit.AVSessionKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { connection } from '@kit.NetworkKit';
import prismNative from 'libprismplayer.so';
import { CastProgress } from '../common/CastProgress';
import { LanDiscoveryService } from './LanDiscoveryService';

export interface CastSource {
  title: string;
  localFile: string;
  streamId: string;
  duration: number;
  position: number;
}

export interface CastHost {
  source: () => CastSource;
  changed: (name: string, ready: boolean, playing: boolean, position: number) => void;
  stopped: (ready: boolean, playing: boolean, position: number, reason: string) => void;
  notice: (message: string) => void;
}

export class VideoCast {
  private session: avSession.AVSession | null = null;
  private controller: avSession.AVCastController | null = null;
  private file: fs.File | null = null;
  private host: CastHost | null = null;
  private stream: string = '';
  private name: string = '';
  private address: string = '';
  private deadline: number = -1;
  private heartbeat: number = -1;
  private timeline: CastProgress = new CastProgress();
  private polling: boolean = false;
  private lastResponse: number = 0;
  private observation: number = 0;
  private lastRenewal: number = 0;
  private deviceId: string = '';

  static address(): string {
    try {
      const net = connection.getDefaultNetSync();
      const types = connection.getNetCapabilitiesSync(net).bearerTypes;
      if (types.indexOf(connection.NetBearType.BEARER_WIFI) < 0 &&
        types.indexOf(connection.NetBearType.BEARER_ETHERNET) < 0) return '';
      return LanDiscoveryService.getLocalIpAddress();
    } catch (_e) { return ''; }
  }

  // This host is armed only while the explicit cast panel is open.
  arm(host: CastHost): void {
    if (!this.timeline.active) this.host = host;
  }

  output(session: avSession.AVSession, state: avSession.ConnectionState, info: avSession.OutputDeviceInfo): void {
    if (!this.host) return;
    const dev = info.devices?.[0];
    if (state === avSession.ConnectionState.STATE_DISCONNECTED) {
      if (this.timeline.active && (!dev || !dev.deviceId || dev.deviceId === this.deviceId ||
        dev.castCategory === avSession.AVCastCategory.CATEGORY_LOCAL)) this.stop('投屏已断开', false);
      return;
    }
    if (state !== avSession.ConnectionState.STATE_CONNECTED || !dev) return;
    if (dev.castCategory !== avSession.AVCastCategory.CATEGORY_REMOTE) {
      if (this.timeline.active) this.stop('已切回本机', false);
      return;
    }
    if (this.timeline.active) {
      if (dev.deviceId === this.deviceId) return;
      this.stop('输出设备已变化，请重新选择');
      return;
    }
    this.session = session;
    this.deviceId = dev.deviceId;
    this.name = dev.deviceName || '大屏设备';
    const source = this.host.source();
    const id = this.timeline.begin(source.position, source.duration);
    this.publish();
    this.deadline = setTimeout(() => {
      if (this.timeline.current(id) && !this.timeline.confirmed) this.stop('大屏未确认播放，请检查网络和视频格式');
    }, 22000);
    this.connect(id, session, source);
  }

  private async connect(id: number, session: avSession.AVSession, source: CastSource): Promise<void> {
    try {
      const ctrl = await session.getAVCastController();
      if (!this.timeline.current(id)) {
        ctrl.release().catch(() => {});
        return;
      }
      this.controller = ctrl;
      const description: avSession.AVMediaDescription = {
        assetId: 'prism-film-' + id,
        title: source.title,
        mediaType: 'video',
        duration: source.duration,
        startPosition: source.position
      };
      if (source.localFile) {
        const file = await fs.open(source.localFile, fs.OpenMode.READ_ONLY);
        if (!this.timeline.current(id)) { await fs.close(file); return; }
        this.file = file;
        const stat = fs.statSync(file.fd);
        if (stat.size <= 0) { this.stop('暂时无法读取本机视频'); return; }
        description.fdSrc = { fd: file.fd, offset: 0, length: stat.size };
        description.mediaSize = stat.size;
      } else {
        this.address = VideoCast.address();
        this.stream = source.streamId;
        if (!this.address || !this.stream) { this.stop('请连接与大屏相同的局域网'); return; }
        const url = prismNative.castRelay('open', this.stream, this.address);
        if (!url) { this.stop('当前视频未能建立临时播放地址'); return; }
        description.mediaUri = url;
      }
      ctrl.on('playbackStateChange', 'all', (state: avSession.AVPlaybackState) => this.receive(id, state));
      ctrl.on('error', () => {
        if (this.timeline.current(id)) this.stop('大屏播放失败，请检查网络或更换影片');
      });
      ctrl.on('endOfStream', () => {
        if (this.timeline.current(id)) this.complete(id);
      });
      const item: avSession.AVQueueItem = { itemId: 1, description };
      this.lastResponse = Date.now();
      this.lastRenewal = Date.now();
      await ctrl.start(item);
      if (!this.timeline.current(id)) return;
      this.heartbeat = setInterval(() => this.poll(id, ctrl), 1500);
      this.poll(id, ctrl);
    } catch (_e) {
      if (this.timeline.current(id)) this.stop('投屏启动失败，请确认接收设备支持此影片');
    }
  }

  private complete(id: number): void {
    this.timeline.update(id, false, this.timeline.duration || this.timeline.position);
    this.stop('大屏播放结束');
  }

  private async poll(id: number, ctrl: avSession.AVCastController): Promise<void> {
    if (!this.timeline.current(id)) return;
    const now = Date.now();
    if (now - this.lastResponse > 30000) { this.stop('大屏长时间没有响应，已断开'); return; }
    if (this.stream && now - this.lastRenewal > 15000) {
      if (this.address !== VideoCast.address() || !prismNative.castRelay('renew', this.stream)) {
        this.stop('网络已变化，请重新投屏');
        return;
      }
      this.lastRenewal = now;
    }
    if (this.polling) return;
    this.polling = true;
    const version = this.observation;
    try {
      const state = await ctrl.getAVPlaybackState();
      if (this.observation === version) this.receive(id, state);
    } catch (_e) {
      // Some devices only deliver state events. The response deadline covers both paths.
    } finally {
      if (this.timeline.current(id)) this.polling = false;
    }
  }

  private receive(id: number, state: avSession.AVPlaybackState): void {
    if (!this.timeline.current(id)) return;
    this.lastResponse = Date.now();
    this.observation++;
    const s = state.state;
    if (s === avSession.PlaybackState.PLAYBACK_STATE_ERROR) { this.stop('大屏解码或取流失败'); return; }
    if (s === avSession.PlaybackState.PLAYBACK_STATE_COMPLETED) { this.complete(id); return; }
    if (this.timeline.confirmed && (s === avSession.PlaybackState.PLAYBACK_STATE_STOP ||
      s === avSession.PlaybackState.PLAYBACK_STATE_RELEASED)) { this.stop('大屏已停止'); return; }
    const playing = s === avSession.PlaybackState.PLAYBACK_STATE_PLAY ? true :
      (s === avSession.PlaybackState.PLAYBACK_STATE_PAUSE ? false : undefined);
    if (this.timeline.update(id, playing, state.position?.elapsedTime)) this.publish();
  }

  private publish(): void {
    this.host?.changed(this.name, this.timeline.confirmed, this.timeline.playing, this.timeline.position);
  }

  command(command: avSession.AVCastControlCommandType, ms?: number): void {
    if (!this.controller || !this.timeline.confirmed) return;
    const action: avSession.AVCastControlCommand = { command };
    if (ms !== undefined) action.parameter = this.timeline.clamp(ms);
    const target = this.controller;
    target.sendControlCommand(action).catch(() => {
      if (this.controller === target) this.host?.notice('接收设备未执行此操作');
    });
  }

  stop(reason: string = '', disconnect: boolean = true, notify: boolean = true): void {
    const host = this.host;
    const ctrl = this.controller;
    const session = this.session;
    const ready = this.timeline.confirmed;
    const playing = this.timeline.playing;
    const pos = this.timeline.position;
    this.host = null;
    this.timeline.end();
    this.session = null;
    this.controller = null;
    this.polling = false;
    if (this.deadline >= 0) clearTimeout(this.deadline);
    if (this.heartbeat >= 0) clearInterval(this.heartbeat);
    this.deadline = -1;
    this.heartbeat = -1;
    if (this.stream) prismNative.castRelay('close', this.stream);
    this.stream = '';
    if (this.file) {
      try { fs.closeSync(this.file); } catch (_e) {}
      this.file = null;
    }
    if (ctrl) {
      try { ctrl.off('playbackStateChange'); } catch (_e) {}
      try { ctrl.off('endOfStream'); } catch (_e) {}
      try { ctrl.off('error'); } catch (_e) {}
      try { ctrl.release().catch(() => {}); } catch (_e) {}
    }
    if (disconnect && session) {
      try { session.stopCasting().catch(() => {}); } catch (_e) {}
    }
    if (notify) host?.stopped(ready, playing, pos, reason);
  }
}
