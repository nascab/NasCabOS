import webrtc from '@ohos/webrtc';
import { SdpJson } from '../common/JsonTypes';

export type BinaryMessageHandler = (channelHandle: number, data: ArrayBuffer) => void;
export type ChannelReadyHandler = (channelName: string) => void;
export type IceCandidateHandler = (candidate: string, sdpMid: string, sdpMLineIndex: number) => void;
/** 链路失效回调：pcHandle 用于调用方校验是否仍属当前连接 */
export type ConnectionLostHandler = (pcHandle: number, reason: string) => void;

/** 中继候选延迟发送时长（对齐 Flutter _relayCandidateDelay = 1500ms） */
const RELAY_CANDIDATE_DELAY_MS = 1500;

interface BridgeChannel {
  label: string;
  pcHandle: number;
  dc: webrtc.RTCDataChannel;
}

/**
 * 基于 @ohos/webrtc（OpenHarmony WebRTC 移植）的真实桥接实现，
 * 替换原 stub native 库：对齐 Flutter 端 flutter_webrtc 的能力。
 */
export class WebRTCNativeBridge {
  private static factory: webrtc.PeerConnectionFactory | undefined = undefined;
  private static pcs: Map<number, webrtc.RTCPeerConnection> = new Map();
  private static channels: Map<number, BridgeChannel> = new Map();
  private static nextHandle: number = 1;
  private static lastPcHandle: number = -1;
  private static binaryHandler: BinaryMessageHandler | undefined = undefined;
  private static readyHandler: ChannelReadyHandler | undefined = undefined;
  private static iceHandler: IceCandidateHandler | undefined = undefined;
  private static lostHandler: ConnectionLostHandler | undefined = undefined;

  static init(onBinary: BinaryMessageHandler, onReady: ChannelReadyHandler): void {
    // 每次初始化都覆盖注册：重连时会创建新的 WebRTCClient，
    // 回调必须始终指向当前客户端实例。
    WebRTCNativeBridge.binaryHandler = onBinary;
    WebRTCNativeBridge.readyHandler = onReady;
    if (!WebRTCNativeBridge.factory) {
      WebRTCNativeBridge.factory = new webrtc.PeerConnectionFactory();
    }
  }

  static setOnIceCandidate(handler: IceCandidateHandler): void {
    WebRTCNativeBridge.iceHandler = handler;
  }

  /** 注册链路失效回调（pc failed/closed、数据通道关闭），每次建连覆盖注册 */
  static setOnConnectionLost(handler: ConnectionLostHandler): void {
    WebRTCNativeBridge.lostHandler = handler;
  }

  /** 上报链路失效：仅当 pc 仍属当前代际（未被 closePeerConnection 摘除）时才通知 */
  private static notifyLost(pcHandle: number, pc: webrtc.RTCPeerConnection, reason: string): void {
    if (WebRTCNativeBridge.pcs.get(pcHandle) !== pc) {
      return;
    }
    console.error(`[P2P] connection lost: ${reason}`);
    WebRTCNativeBridge.lostHandler?.(pcHandle, reason);
  }

  static createPeerConnection(iceServers: Object[], relayOnly: boolean = false,
    delayRelayCandidates: boolean = true): number {
    const factory = WebRTCNativeBridge.factory;
    if (!factory) {
      return -1;
    }
    // ICE 服务器传入 WebRTC 栈（对齐 Flutter：RTCPeerConfiguration.iceServers）；
    // relayOnly 对齐 Flutter iceTransportPolicy: relay（强制 P2P 中继，SDK 仅支持 all|relay）
    const config: webrtc.RTCConfiguration = {
      iceServers: iceServers as webrtc.RTCIceServer[],
      iceTransportPolicy: relayOnly ? 'relay' : 'all'
    } as webrtc.RTCConfiguration;
    const pc: webrtc.RTCPeerConnection = factory.createPeerConnection(config);
    const handle = WebRTCNativeBridge.nextHandle++;
    WebRTCNativeBridge.lastPcHandle = handle;
    WebRTCNativeBridge.pcs.set(handle, pc);
    // ICE 候选上行：对齐 Flutter 端 onCandidate -> webrtc:candidate 信令。
    // 中继候选延迟发送：TURN 与信令同机时 relay 连通性检查几乎瞬时完成，
    // 会先于直连候选被 nominate（nominate 后不抢占），导致直连可用仍永久走中继。
    // 延迟期间若已直连则直接丢弃该中继候选（对齐 Flutter p2p_rtc_stub.dart）。
    pc.onicecandidate = (event: webrtc.RTCPeerConnectionIceEvent) => {
      const c = event.candidate;
      if (!c || !c.candidate || c.candidate.length === 0) {
        return;
      }
      const candidate = c.candidate;
      const sdpMid = c.sdpMid ?? '';
      const sdpMLineIndex = c.sdpMLineIndex ?? 0;
      const emit = (): void => {
        if (WebRTCNativeBridge.pcs.get(handle) !== pc) {
          return;
        }
        WebRTCNativeBridge.iceHandler?.(candidate, sdpMid, sdpMLineIndex);
      };
      console.error(`[P2P] local candidate: ${candidate.substring(0, 60)}`);
      if (delayRelayCandidates && candidate.includes(' typ relay')) {
        setTimeout(() => {
          if (WebRTCNativeBridge.pcs.get(handle) !== pc) {
            return;
          }
          if (pc.connectionState === 'connected') {
            console.error('[P2P] 跳过中继候选（已直连）');
            return;
          }
          console.error('[P2P] 延迟发送中继候选');
          emit();
        }, RELAY_CANDIDATE_DELAY_MS);
      } else {
        emit();
      }
    };
    // 链路失效检测（对齐 Flutter pc Failed/Closed → _handleP2pConnectionLost）：
    // 信令 WS 仍存活但数据通道已死（NAT 重绑、ICE 断开、对端重启）时，
    // 仅靠 WS onClose 无法发现，必须监听 pc / ICE 状态。
    // 不把 disconnected 视为失效：它可能只是短暂抖动，由心跳与请求失败兜底。
    pc.onconnectionstatechange = () => {
      const state = pc.connectionState;
      if (state === 'failed' || state === 'closed') {
        WebRTCNativeBridge.notifyLost(handle, pc, `p2p_pc_${state}`);
      }
    };
    pc.oniceconnectionstatechange = () => {
      const state = pc.iceConnectionState;
      if (state === 'failed' || state === 'closed') {
        WebRTCNativeBridge.notifyLost(handle, pc, `p2p_ice_${state}`);
      }
    };
    return handle;
  }

  /** 透传 RTCPeerConnection.getStats()，用于判定实际传输类型（relay/host） */
  static getStats(pcHandle: number): Promise<webrtc.RTCStatsReport> | undefined {
    const pc = WebRTCNativeBridge.pcs.get(pcHandle);
    if (!pc) {
      return undefined;
    }
    return pc.getStats();
  }

  static createDataChannel(pcHandle: number, label: string): number {
    const pc = WebRTCNativeBridge.pcs.get(pcHandle);
    if (!pc) {
      return -1;
    }
    const dc: webrtc.RTCDataChannel = pc.createDataChannel(label, { negotiated: false });
    const handle = WebRTCNativeBridge.nextHandle++;
    WebRTCNativeBridge.channels.set(handle, { label: label, pcHandle: pcHandle, dc: dc });
    dc.binaryType = 'arraybuffer';
    dc.onopen = () => {
      console.error(`[P2P] channel open: ${label}`);
      WebRTCNativeBridge.readyHandler?.(label);
    };
    // 数据通道被动关闭同样视为链路失效（对端关闭通道 / 传输中断）
    dc.onclose = () => {
      WebRTCNativeBridge.notifyLost(pcHandle, pc, `p2p_channel_closed_${label}`);
    };
    dc.onmessage = (ev: webrtc.MessageEvent<Object>) => {
      const data = ev.data as Object;
      if (data instanceof ArrayBuffer) {
        WebRTCNativeBridge.binaryHandler?.(handle, data);
      }
    };
    return handle;
  }

  static sendBinary(channelHandle: number, data: ArrayBuffer): boolean {
    const ch = WebRTCNativeBridge.channels.get(channelHandle);
    if (!ch) {
      return false;
    }
    try {
      ch.dc.send(data);
      return true;
    } catch (_e) {
      return false;
    }
  }

  static createOffer(): SdpJson {
    const pc = WebRTCNativeBridge.pcs.get(WebRTCNativeBridge.lastPcHandle);
    if (!pc) {
      const empty = new SdpJson();
      empty.type = 'offer';
      empty.sdp = '';
      return empty;
    }
    // 同步接口的桥接：createOffer 是异步的，这里用 pending promise 缓存结果，
    // 由 ensureLocalOffer 在发送 offer 前等待完成。
    WebRTCNativeBridge.offerPending = (async (): Promise<SdpJson> => {
      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      const out = new SdpJson();
      out.type = offer.type ?? 'offer';
      out.sdp = offer.sdp ?? '';
      return out;
    })();
    const placeholder = new SdpJson();
    placeholder.type = 'offer';
    placeholder.sdp = '';
    return placeholder;
  }

  static offerPending: Promise<SdpJson> | undefined = undefined;

  static async ensureLocalOffer(): Promise<SdpJson> {
    const pending = WebRTCNativeBridge.offerPending;
    WebRTCNativeBridge.offerPending = undefined;
    if (pending) {
      return pending;
    }
    const empty = new SdpJson();
    empty.type = 'offer';
    empty.sdp = '';
    return empty;
  }

  static setRemoteDescription(pcHandle: number, type: string, sdp: string): boolean {
    const pc = WebRTCNativeBridge.pcs.get(pcHandle);
    if (!pc) {
      return false;
    }
    pc.setRemoteDescription({ type: type as webrtc.RTCSdpType, sdp: sdp }).catch(() => {
    });
    return true;
  }

  static addIceCandidate(pcHandle: number, candidate: string, _sdpMid: string, _sdpMLineIndex: number): boolean {
    const pc = WebRTCNativeBridge.pcs.get(pcHandle);
    if (!pc) {
      return false;
    }
    pc.addIceCandidate({ candidate: candidate, sdpMid: _sdpMid, sdpMLineIndex: _sdpMLineIndex }).catch(() => {
    });
    return true;
  }

  static closePeerConnection(pcHandle: number): void {
    const pc = WebRTCNativeBridge.pcs.get(pcHandle);
    if (pc) {
      // 先摘除注册再 close：主动关闭触发的 pc closed / 通道 onclose 回调
      // 会因 notifyLost 的代际校验被忽略，不会误报链路失效
      WebRTCNativeBridge.pcs.delete(pcHandle);
      WebRTCNativeBridge.channels.clear();
      try {
        pc.close();
      } catch (_e) {
      }
    }
  }
}
