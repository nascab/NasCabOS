import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:async/async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class P2pApiResponse {
  final int status;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  P2pApiResponse({
    required this.status,
    required this.headers,
    required this.bodyBytes,
  });
}

enum P2pRtcChannel { api, file, upload, download, video }

class P2pApiStreamResponse {
  final int status;
  final Map<String, String> headers;
  final Stream<Uint8List> stream;
  final void Function() cancel;

  P2pApiStreamResponse({
    required this.status,
    required this.headers,
    required this.stream,
    required this.cancel,
  });
}

class P2pRtcClient {
  /// 中继(relay)候选发送延迟，优先让 IPv4/IPv6 host、srflx 直连被测试，避免直连可用时仍走中继。
  ///
  /// 延迟不可为 0：TURN 与信令服务同机部署时 relay 对的连通性检查几乎瞬时完成，
  /// 会先于直连对被 nominate（ICE nominate 后不抢占），导致直连可用也永久走中继；
  /// 取 1.5s 作为直连候选的先发优势（局域网 <0.1s、公网打洞通常 <1s 即直连成功），
  /// 窗口内已连接则丢弃中继候选；打洞慢或不可行场景由 scheduleP2pDirectUpgrade 热升级兜底；
  /// 强制中继(relayOnly)策略不经此延迟（skipRelayCandidateDelay）。
  static Duration get _relayCandidateDelay {
    return const Duration(milliseconds: 1500);
  }

  /// 非正常结束流式响应体：用 [StreamController.addError] 结束，避免监听方把 [StreamController.close] 当成「整包读完」。
  static void _failP2pStreamBody(StreamController<Uint8List> c, Object error) {
    if (c.isClosed) return;
    try {
      c.addError(error, StackTrace.current);
    } catch (_) {}
    try {
      unawaited(c.close());
    } catch (_) {}
  }

  P2pRtcClient({
    required this.sessionId,
    required this.iceServers,
    this.iceTransportPolicy,
    this.directOnly = false,
    required this.sendWsJson,
  });

  final String sessionId;
  final List<dynamic> iceServers;
  final String? iceTransportPolicy;

  /// 纯直连探测（P2pIcePreference.directOnly）：本地已滤除 TURN，同时也
  /// 丢弃对端发来的 relay 候选（对端 PC 仍配 TURN 会照常发出），防止
  /// client-host × server-relay 中继对抢跑导致探测误判「直连不可用」
  final bool directOnly;
  final void Function(Map<String, dynamic>) sendWsJson;

  RTCPeerConnection? _pc;
  final Map<P2pRtcChannel, _RtcChannelState> _channels = {};
  Timer? _apiHeartbeatTimer;

  /// 请求 id 随机源：共享实例，避免每次请求新建 [Random]。
  final Random _idRandom = Random();

  /// 连接意外断开（pc Failed/Closed 且非本端主动 close）时的通知回调。
  /// 由 controller 注册，用于触发资源清理与自动重连；
  /// 此前 pc Failed/Closed 仅内部 close 不上报，链路死亡后上层无感知（假在线）
  void Function()? onConnectionLost;

  /// 是否由本端主动 close：主动关闭引发的 pc Closed 不视为意外断连
  bool _closedByUs = false;

  /// offer 是否已发出：预热模式下先缓冲候选，offer 发出后直发。
  /// 实例字段（而非 start 局部变量）以避免闭包捕获的流分析死代码误报
  bool _offerSent = false;

  bool _isBulkChannel(P2pRtcChannel c) {
    return c == P2pRtcChannel.upload ||
        c == P2pRtcChannel.download ||
        c == P2pRtcChannel.video;
  }

  /// API / file 有在途请求时视为高优先级竞争，大流量通道应降低占用 SCTP。
  bool _hasHighPriorityContention() {
    final api = _channels[P2pRtcChannel.api];
    if (api != null &&
        (api.pending.isNotEmpty ||
            api.pendingChunks.isNotEmpty ||
            api.pendingStreams.isNotEmpty)) {
      return true;
    }
    final file = _channels[P2pRtcChannel.file];
    if (file != null &&
        (file.pending.isNotEmpty ||
            file.pendingChunks.isNotEmpty ||
            file.pendingStreams.isNotEmpty)) {
      return true;
    }
    return false;
  }

  /// 除 [except] 外是否还有其它大流量通道的流式请求（上传/下载/视频互让）。
  bool _hasOtherBulkActivity(P2pRtcChannel except) {
    for (final e in _channels.entries) {
      if (e.key == except) continue;
      if (!_isBulkChannel(e.key)) continue;
      if (e.value.pendingStreams.isNotEmpty) return true;
    }
    return false;
  }

  bool _hasVideoPriorityContentionFor(P2pRtcChannel channel) {
    if (channel != P2pRtcChannel.download && channel != P2pRtcChannel.upload) {
      return false;
    }
    final video = _channels[P2pRtcChannel.video];
    if (video == null) return false;
    return video.pendingStreams.isNotEmpty;
  }

  int _sendDrainLimitBytes(P2pRtcChannel channel) {
    if (channel == P2pRtcChannel.api) return 768 * 1024;
    if (channel == P2pRtcChannel.file) {
      return _hasHighPriorityContention() ? 640 * 1024 : 1024 * 1024;
    }

    final hp = _hasHighPriorityContention();
    final vp = _hasVideoPriorityContentionFor(channel);
    final otherBulk = _hasOtherBulkActivity(channel);

    if (channel == P2pRtcChannel.video) {
      if (hp) return 160 * 1024;
      if (otherBulk) return 384 * 1024;
      return 768 * 1024;
    }

    if (channel == P2pRtcChannel.download || channel == P2pRtcChannel.upload) {
      if (hp) return 48 * 1024;
      if (vp) return 64 * 1024;
      if (otherBulk) return 128 * 1024;
      return 256 * 1024;
    }

    return 256 * 1024;
  }

  int _streamSendDrainLimitBytes(P2pRtcChannel channel) {
    if (channel == P2pRtcChannel.api) return 768 * 1024;
    if (channel == P2pRtcChannel.file) {
      return _hasHighPriorityContention() ? 640 * 1024 : 1024 * 1024;
    }

    final hp = _hasHighPriorityContention();
    final vp = _hasVideoPriorityContentionFor(channel);
    final otherBulk = _hasOtherBulkActivity(channel);

    if (channel == P2pRtcChannel.video) {
      if (hp) return 192 * 1024;
      if (otherBulk) return 512 * 1024;
      return 1024 * 1024;
    }

    if (channel == P2pRtcChannel.download || channel == P2pRtcChannel.upload) {
      if (hp) return 96 * 1024;
      if (vp) return 128 * 1024;
      if (otherBulk) return 192 * 1024;
      return 512 * 1024;
    }

    return 384 * 1024;
  }

  int _bodyChunkSize(P2pRtcChannel channel) {
    if (channel == P2pRtcChannel.api) return 64 * 1024;
    if (channel == P2pRtcChannel.file) {
      return _hasHighPriorityContention() ? 16 * 1024 : 32 * 1024;
    }

    final hp = _hasHighPriorityContention();
    final vp = _hasVideoPriorityContentionFor(channel);

    if (channel == P2pRtcChannel.video) {
      if (hp) return 8 * 1024;
      return 16 * 1024;
    }

    if (channel == P2pRtcChannel.download || channel == P2pRtcChannel.upload) {
      if (hp) return 4 * 1024;
      if (vp) return 4 * 1024;
      if (_hasOtherBulkActivity(channel)) return 8 * 1024;
      return 16 * 1024;
    }

    return 16 * 1024;
  }

  /// 大流量通道发送 ACK 等控制帧前等待本 DC 出站缓冲回落，避免占满 SCTP 导致 api 控制帧发不出去。
  Future<void> _waitOutboundBeforeBulkControlSend(_RtcChannelState st) async {
    if (!_isBulkChannel(st.channel)) return;
    final dc = st.dc;
    final limit = _sendDrainLimitBytes(st.channel);
    final startedAt = DateTime.now();
    while (true) {
      if (dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
      final amt = dc.bufferedAmount ?? 0;
      if (amt <= limit) return;
      if (DateTime.now().difference(startedAt) > const Duration(seconds: 30)) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// 让路期间大流量通道发送体分片时的出站缓冲上限。
  static const int _bulkYieldPerDcLimitBytes = 20 * 1024;

  /// api/file 控制帧让路窗口：在途等待数与截止时间戳（毫秒）。
  int _bulkYieldWaiters = 0;
  int _bulkYieldUntilMs = 0;

  /// 下载主动让路：api/file 发控制帧前向服务端发 flow:pause 停掉下载流，
  /// 请求结束后延时恢复。下载方向客户端出站只有 ACK，bufferedAmount 恒低，
  /// 被动等待看不到服务端队列积压；ACK 随收随补，服务端也不会自行停发，
  /// 因此必须主动暂停（与用户手动暂停下载后接口立即恢复是同一机制）。
  bool _downloadPausedForYield = false;
  Timer? _downloadResumeTimer;

  // 调试埋点（仅 debug）：定位下载期间 api 延迟卡在哪一段
  final Map<String, List<int>> _dbgApiTiming = {};
  final Map<String, String> _dbgApiPath = {};
  int _dbgDlChunks = 0;
  int _dbgDlBytes = 0;
  Timer? _dbgRateTimer;

  /// 大流量通道发送体分片时实际使用的 drain 上限：api/file 让路窗口内收紧到
  /// [_bulkYieldPerDcLimitBytes]，其余通道/时段沿用 [limit]。
  int _bulkSendDrainLimit(P2pRtcChannel channel, int limit) {
    if (!_isBulkChannel(channel)) return limit;
    if (_bulkYieldWaiters <= 0) return limit;
    if (DateTime.now().millisecondsSinceEpoch >= _bulkYieldUntilMs) {
      return limit;
    }
    return min(limit, _bulkYieldPerDcLimitBytes);
  }

  /// 在 api/file 发出控制帧前短暂等待大流量 DC 出站缓冲下降，给 SCTP 让出机会。
  Future<void> _yieldBulkBuffersBeforeHighPriorityControlSend() async {
    const maxWait = Duration(milliseconds: 800);
    final deadline = DateTime.now().add(maxWait);
    // 仅等待而不收紧时，上传通道会把出站缓冲维持在自身 drain 上限（48KB~256KB，
    // 恒高于 20KB 目标），让路条件永不满足，api/file 每个请求都会等满 800ms。
    // 这里同时让大流量通道让路（见 _bulkSendDrainLimit），使其缓冲真正回落；
    // 等待结束后立即恢复其原上限，避免持续拖慢上传/视频。
    _bulkYieldWaiters += 1;
    _bulkYieldUntilMs = max(_bulkYieldUntilMs, deadline.millisecondsSinceEpoch);
    // 新的高优先级请求到达：取消 linger 恢复，保持下载暂停
    _downloadResumeTimer?.cancel();
    _downloadResumeTimer = null;
    _pauseDownloadForYieldIfNeeded();
    try {
      while (true) {
        var congested = false;
        for (final e in _channels.entries) {
          if (!_isBulkChannel(e.key)) continue;
          final d = e.value.dc;
          if (d.state != RTCDataChannelState.RTCDataChannelOpen) continue;
          if ((d.bufferedAmount ?? 0) > _bulkYieldPerDcLimitBytes) {
            congested = true;
            break;
          }
        }
        if (!congested) return;
        if (!DateTime.now().isBefore(deadline)) return;
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
    } finally {
      _bulkYieldWaiters -= 1;
      if (_bulkYieldWaiters <= 0) {
        _scheduleDownloadResumeAfterYield();
      }
    }
  }

  /// 下载活跃时主动暂停其服务端流（flow:pause），让 api/file 控制帧与响应
  /// 不再排在下载块之后。仅在最近有入站数据时暂停，避免空闲流被无谓暂停。
  void _pauseDownloadForYieldIfNeeded() {
    if (_downloadPausedForYield) return;
    final st = _channels[P2pRtcChannel.download];
    if (st == null) return;
    if (st.dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
    if (st.pendingStreams.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - st.lastRxAtMs > 300) return;
    var sent = false;
    for (final id in st.pendingStreams.keys.toList()) {
      try {
        _sendControlMessage(st, {
          'type': '${st.prefix}:flow',
          'id': id,
          'action': 'pause',
        });
        sent = true;
      } catch (_) {}
    }
    if (sent) _downloadPausedForYield = true;
  }

  /// 最后一个高优先级请求结束后延时恢复下载，避免轮询类请求频繁 pause/resume。
  void _scheduleDownloadResumeAfterYield() {
    if (!_downloadPausedForYield) return;
    _downloadResumeTimer?.cancel();
    _downloadResumeTimer = Timer(const Duration(milliseconds: 150), () {
      _downloadResumeTimer = null;
      if (_bulkYieldWaiters > 0) return;
      // 暂停必须持续到 api/file 响应收完，而非请求发出：否则下载在响应
      // 回传期间恢复，继续占满共享 SCTP 发送队列，把响应饿死。
      final api = _channels[P2pRtcChannel.api];
      final file = _channels[P2pRtcChannel.file];
      final apiBusy = (api != null && api.pending.isNotEmpty) ||
          (file != null && file.pending.isNotEmpty);
      if (apiBusy) {
        _scheduleDownloadResumeAfterYield();
        return;
      }
      _resumeDownloadAfterYield();
    });
  }

  void _resumeDownloadAfterYield() {
    if (!_downloadPausedForYield) return;
    _downloadPausedForYield = false;
    final st = _channels[P2pRtcChannel.download];
    if (st == null) return;
    if (st.dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
    for (final id in st.pendingStreams.keys.toList()) {
      try {
        _sendControlMessage(st, {
          'type': '${st.prefix}:flow',
          'id': id,
          'action': 'resume',
        });
      } catch (_) {}
    }
  }

  void _p2pDebugLog(String message) {
    if (!kDebugMode) return;
    try {
      debugPrint('[P2P] $message');
    } catch (_) {}
  }

  static const int _p2pCtrlMagic0 = 0x4e;
  static const int _p2pCtrlMagic1 = 0x50;
  static const int _p2pCtrlMagic2 = 0x43;
  static const int _p2pCtrlVer1 = 0x01;

  static const int _p2pCtrlTypeReady = 0x01;
  static const int _p2pCtrlTypePing = 0x02;
  static const int _p2pCtrlTypePong = 0x03;
  static const int _p2pCtrlTypeReq = 0x10;
  static const int _p2pCtrlTypeReqBegin = 0x11;
  static const int _p2pCtrlTypeReqEnd = 0x12;
  static const int _p2pCtrlTypeReqCancel = 0x13;
  static const int _p2pCtrlTypeCancel = 0x14;
  static const int _p2pCtrlTypeResBegin = 0x20;
  static const int _p2pCtrlTypeResEnd = 0x21;
  static const int _p2pCtrlTypeFlow = 0x22;
  static const int _p2pCtrlTypeAck = 0x30;
  static const int _p2pCtrlTypeWsOpen = 0x40;
  static const int _p2pCtrlTypeWsSend = 0x41;
  static const int _p2pCtrlTypeWsClose = 0x42;
  static const int _p2pCtrlTypeWsOpenOk = 0x43;
  static const int _p2pCtrlTypeWsOpenError = 0x44;
  static const int _p2pCtrlTypeWsMessage = 0x45;
  static const int _p2pCtrlTypeWsError = 0x46;

  bool _isControlBinary(Uint8List bytes) {
    if (bytes.length < 5) return false;
    return bytes[0] == _p2pCtrlMagic0 &&
        bytes[1] == _p2pCtrlMagic1 &&
        bytes[2] == _p2pCtrlMagic2 &&
        bytes[3] == _p2pCtrlVer1;
  }

  void _writeVarint(BytesBuilder b, int value) {
    var v = value;
    if (v < 0) v = 0;
    while (v >= 0x80) {
      b.addByte((v & 0x7f) | 0x80);
      v >>= 7;
    }
    b.addByte(v & 0xff);
  }

  int? _readVarint(Uint8List bytes, _IntRef offsetRef) {
    var shift = 0;
    var out = 0;
    while (true) {
      final off = offsetRef.value;
      if (off >= bytes.length) return null;
      final b = bytes[off];
      offsetRef.value = off + 1;
      out |= (b & 0x7f) << shift;
      if ((b & 0x80) == 0) return out;
      shift += 7;
      if (shift > 63) return null;
    }
  }

  void _writeBytes(BytesBuilder b, Uint8List payload) {
    _writeVarint(b, payload.length);
    if (payload.isNotEmpty) b.add(payload);
  }

  Uint8List? _readBytes(Uint8List bytes, _IntRef offsetRef) {
    final len = _readVarint(bytes, offsetRef);
    if (len == null || len < 0) return null;
    final off = offsetRef.value;
    final end = off + len;
    if (end > bytes.length) return null;
    offsetRef.value = end;
    if (len == 0) return Uint8List(0);
    return Uint8List.sublistView(bytes, off, end);
  }

  void _writeString(BytesBuilder b, String s) {
    if (s.isEmpty) {
      _writeVarint(b, 0);
      return;
    }
    final bytes = utf8.encode(s);
    _writeVarint(b, bytes.length);
    b.add(bytes);
  }

  String? _readString(Uint8List bytes, _IntRef offsetRef) {
    final raw = _readBytes(bytes, offsetRef);
    if (raw == null) return null;
    if (raw.isEmpty) return '';
    try {
      return utf8.decode(raw, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  void _writeMapStrStr(BytesBuilder b, Map<String, String> m) {
    _writeVarint(b, m.length);
    m.forEach((k, v) {
      _writeString(b, k);
      _writeString(b, v);
    });
  }

  Map<String, String>? _readMapStrStr(Uint8List bytes, _IntRef offsetRef) {
    final n = _readVarint(bytes, offsetRef);
    if (n == null || n < 0) return null;
    final out = <String, String>{};
    for (var i = 0; i < n; i++) {
      final k = _readString(bytes, offsetRef);
      final v = _readString(bytes, offsetRef);
      if (k == null || v == null) return null;
      if (k.isNotEmpty) out[k] = v;
    }
    return out;
  }

  Uint8List? _tryEncodeControlBinary(String prefix, Map<String, dynamic> msg) {
    final typeRaw = msg['type']?.toString() ?? '';
    if (typeRaw.isEmpty) return null;
    final expectedPrefix = '$prefix:';
    if (!typeRaw.startsWith(expectedPrefix)) return null;
    final suffix = typeRaw.substring(expectedPrefix.length);

    int? mt;
    switch (suffix) {
      case 'ping':
        mt = _p2pCtrlTypePing;
        break;
      case 'pong':
        mt = _p2pCtrlTypePong;
        break;
      case 'req':
        mt = _p2pCtrlTypeReq;
        break;
      case 'req:begin':
        mt = _p2pCtrlTypeReqBegin;
        break;
      case 'req:end':
        mt = _p2pCtrlTypeReqEnd;
        break;
      case 'req:cancel':
        mt = _p2pCtrlTypeReqCancel;
        break;
      case 'cancel':
        mt = _p2pCtrlTypeCancel;
        break;
      case 'res:begin':
        mt = _p2pCtrlTypeResBegin;
        break;
      case 'res:end':
        mt = _p2pCtrlTypeResEnd;
        break;
      case 'flow':
        mt = _p2pCtrlTypeFlow;
        break;
      case 'ack':
        mt = _p2pCtrlTypeAck;
        break;
      case 'ws:open':
        mt = _p2pCtrlTypeWsOpen;
        break;
      case 'ws:send':
        mt = _p2pCtrlTypeWsSend;
        break;
      case 'ws:close':
        mt = _p2pCtrlTypeWsClose;
        break;
      default:
        return null;
    }

    final b = BytesBuilder(copy: false);
    b.add(const <int>[
      _p2pCtrlMagic0,
      _p2pCtrlMagic1,
      _p2pCtrlMagic2,
      _p2pCtrlVer1,
    ]);
    b.addByte(mt);

    if (mt == _p2pCtrlTypePing || mt == _p2pCtrlTypePong) {
      final ts = int.tryParse(msg['ts']?.toString() ?? '') ?? 0;
      _writeVarint(b, ts);
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeReqEnd ||
        mt == _p2pCtrlTypeReqCancel ||
        mt == _p2pCtrlTypeCancel ||
        mt == _p2pCtrlTypeResEnd) {
      _writeString(b, msg['id']?.toString() ?? '');
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeAck) {
      _writeString(b, msg['id']?.toString() ?? '');
      final delta = int.tryParse(msg['delta']?.toString() ?? '') ?? 0;
      _writeVarint(b, delta);
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeFlow) {
      _writeString(b, msg['id']?.toString() ?? '');
      _writeString(b, msg['action']?.toString() ?? '');
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeReq || mt == _p2pCtrlTypeReqBegin) {
      final headers = <String, String>{};
      final headersRaw = msg['headers'];
      if (headersRaw is Map) {
        headersRaw.forEach((k, v) {
          final key = (k ?? '').toString();
          if (key.isEmpty) return;
          headers[key] = (v ?? '').toString();
        });
      }
      _writeString(b, msg['id']?.toString() ?? '');
      _writeString(b, msg['method']?.toString() ?? '');
      _writeString(b, msg['path']?.toString() ?? '');
      _writeMapStrStr(b, headers);
      if (mt == _p2pCtrlTypeReqBegin) {
        final len = int.tryParse(msg['length']?.toString() ?? '') ?? 0;
        _writeVarint(b, len);
      }
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeResBegin) {
      final headers = <String, String>{};
      final headersRaw = msg['headers'];
      if (headersRaw is Map) {
        headersRaw.forEach((k, v) {
          final key = (k ?? '').toString();
          if (key.isEmpty) return;
          headers[key] = (v ?? '').toString();
        });
      }
      _writeString(b, msg['id']?.toString() ?? '');
      final status = int.tryParse(msg['status']?.toString() ?? '') ?? 0;
      _writeVarint(b, status);
      _writeMapStrStr(b, headers);
      final len = int.tryParse(msg['length']?.toString() ?? '') ?? 0;
      _writeVarint(b, len);
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeWsOpen) {
      final headers = <String, String>{};
      final headersRaw = msg['headers'];
      if (headersRaw is Map) {
        headersRaw.forEach((k, v) {
          final key = (k ?? '').toString();
          if (key.isEmpty) return;
          headers[key] = (v ?? '').toString();
        });
      }
      _writeString(b, msg['id']?.toString() ?? '');
      _writeString(b, msg['path']?.toString() ?? '');
      _writeMapStrStr(b, headers);
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeWsSend) {
      _writeString(b, msg['id']?.toString() ?? '');
      _writeString(b, msg['data']?.toString() ?? '');
      return b.takeBytes();
    }

    if (mt == _p2pCtrlTypeWsClose) {
      _writeString(b, msg['id']?.toString() ?? '');
      final code = int.tryParse(msg['code']?.toString() ?? '') ?? 0;
      _writeVarint(b, code);
      _writeString(b, msg['reason']?.toString() ?? '');
      return b.takeBytes();
    }

    return null;
  }

  Map<String, dynamic>? _tryDecodeControlBinary(
    String prefix,
    Uint8List bytes,
  ) {
    if (!_isControlBinary(bytes)) return null;
    final mt = bytes[4];
    final off = _IntRef(5);
    final typePrefix = '$prefix:';

    if (mt == _p2pCtrlTypePing || mt == _p2pCtrlTypePong) {
      final ts = _readVarint(bytes, off);
      if (ts == null) return null;
      return <String, dynamic>{
        'type': '$typePrefix${mt == _p2pCtrlTypePing ? 'ping' : 'pong'}',
        'ts': ts,
      };
    }

    if (mt == _p2pCtrlTypeReqEnd ||
        mt == _p2pCtrlTypeReqCancel ||
        mt == _p2pCtrlTypeCancel ||
        mt == _p2pCtrlTypeResEnd) {
      final id = _readString(bytes, off);
      if (id == null) return null;
      String suffix = '';
      if (mt == _p2pCtrlTypeReqEnd) suffix = 'req:end';
      if (mt == _p2pCtrlTypeReqCancel) suffix = 'req:cancel';
      if (mt == _p2pCtrlTypeCancel) suffix = 'cancel';
      if (mt == _p2pCtrlTypeResEnd) suffix = 'res:end';
      return <String, dynamic>{'type': '$typePrefix$suffix', 'id': id};
    }

    if (mt == _p2pCtrlTypeAck) {
      final id = _readString(bytes, off);
      final delta = _readVarint(bytes, off);
      if (id == null || delta == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ack',
        'id': id,
        'delta': delta,
      };
    }

    if (mt == _p2pCtrlTypeFlow) {
      final id = _readString(bytes, off);
      final action = _readString(bytes, off);
      if (id == null || action == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}flow',
        'id': id,
        'action': action,
      };
    }

    if (mt == _p2pCtrlTypeReq || mt == _p2pCtrlTypeReqBegin) {
      final id = _readString(bytes, off);
      final method = _readString(bytes, off);
      final path = _readString(bytes, off);
      final headers = _readMapStrStr(bytes, off);
      if (id == null || method == null || path == null || headers == null) {
        return null;
      }
      if (mt == _p2pCtrlTypeReqBegin) {
        final len = _readVarint(bytes, off);
        if (len == null) return null;
        return <String, dynamic>{
          'type': '${typePrefix}req:begin',
          'id': id,
          'method': method,
          'path': path,
          'headers': headers,
          'length': len,
        };
      }
      return <String, dynamic>{
        'type': '${typePrefix}req',
        'id': id,
        'method': method,
        'path': path,
        'headers': headers,
      };
    }

    if (mt == _p2pCtrlTypeResBegin) {
      final id = _readString(bytes, off);
      final status = _readVarint(bytes, off);
      final headers = _readMapStrStr(bytes, off);
      final len = _readVarint(bytes, off);
      if (id == null || status == null || headers == null || len == null) {
        return null;
      }
      return <String, dynamic>{
        'type': '${typePrefix}res:begin',
        'id': id,
        'status': status,
        'headers': headers,
        'length': len,
      };
    }

    if (mt == _p2pCtrlTypeWsOpen) {
      final id = _readString(bytes, off);
      final path = _readString(bytes, off);
      final headers = _readMapStrStr(bytes, off);
      if (id == null || path == null || headers == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:open',
        'id': id,
        'path': path,
        'headers': headers,
      };
    }

    if (mt == _p2pCtrlTypeWsSend) {
      final id = _readString(bytes, off);
      final data = _readString(bytes, off);
      if (id == null || data == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:send',
        'id': id,
        'data': data,
      };
    }

    if (mt == _p2pCtrlTypeWsClose) {
      final id = _readString(bytes, off);
      final code = _readVarint(bytes, off);
      final reason = _readString(bytes, off);
      if (id == null || code == null || reason == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:close',
        'id': id,
        if (code > 0) 'code': code,
        if (reason.isNotEmpty) 'reason': reason,
      };
    }

    if (mt == _p2pCtrlTypeWsOpenOk) {
      final id = _readString(bytes, off);
      if (id == null) return null;
      return <String, dynamic>{'type': '${typePrefix}ws:open:ok', 'id': id};
    }

    if (mt == _p2pCtrlTypeWsOpenError) {
      final id = _readString(bytes, off);
      final error = _readString(bytes, off);
      if (id == null || error == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:open:error',
        'id': id,
        'error': error,
      };
    }

    if (mt == _p2pCtrlTypeWsMessage) {
      final id = _readString(bytes, off);
      final data = _readString(bytes, off);
      if (id == null || data == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:message',
        'id': id,
        'data': data,
      };
    }

    if (mt == _p2pCtrlTypeWsError) {
      final id = _readString(bytes, off);
      final error = _readString(bytes, off);
      if (id == null || error == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ws:error',
        'id': id,
        'error': error,
      };
    }

    if (mt == _p2pCtrlTypeReady) {
      final cbv2 = _readVarint(bytes, off);
      if (cbv2 == null) return null;
      return <String, dynamic>{
        'type': '${typePrefix}ready',
        'features': <String, dynamic>{
          'chunkBinaryV2': cbv2 != 0,
        },
      };
    }

    return null;
  }

  void _sendControlMessage(_RtcChannelState st, Map<String, dynamic> msg) {
    final dc = st.dc;
    if (dc.state != RTCDataChannelState.RTCDataChannelOpen) {
      throw StateError('p2p_dc_not_open');
    }
    final bin = _tryEncodeControlBinary(st.prefix, msg);
    if (bin == null) {
      throw Exception('p2p_ctrl_unsupported_type');
    }
    st.txPackets += 1;
    st.txBytes += bin.length;
    st.txBinaryPackets += 1;
    st.txBinaryBytes += bin.length;
    st.lastTxAtMs = DateTime.now().millisecondsSinceEpoch;
    dc.send(RTCDataChannelMessage.fromBinary(bin));
  }

  String _prefixForChannel(P2pRtcChannel c) {
    if (c == P2pRtcChannel.api) return 'api';
    if (c == P2pRtcChannel.file) return 'file';
    if (c == P2pRtcChannel.upload) return 'upload';
    if (c == P2pRtcChannel.download) return 'download';
    return 'video';
  }

  _RtcChannelState _requireChannel(P2pRtcChannel c) {
    final st = _channels[c];
    if (st == null) throw Exception('p2p_not_connected');
    return st;
  }

  /// [readySignal]：预热模式的放行信号（如 WS session:ready）。
  /// 传入时：PC 创建、通道 attach、createOffer、setLocalDescription 立即执行
  /// （ICE gather 提前启动，与 WS 建连并行）；offer 发送等待信号，信号前的
  /// 候选先缓冲、随 offer 一并 flush（服务端对先于 offer 到达的候选有
  /// pending 队列，乱序安全）。
  Future<void> start({
    List<P2pRtcChannel>? channels,
    Future<void>? readySignal,
  }) async {
    final sid = sessionId.trim();
    if (sid.isEmpty) {
      throw Exception('p2p_session_invalid');
    }

    // offer 发出前的信令（本地候选）先缓冲，offer 发送时一并 flush
    final pendingOutgoingSignals = <Map<String, dynamic>>[];
    void sendOrBufferSignal(Map<String, dynamic> payload) {
      if (_offerSent) {
        sendWsJson(payload);
      } else {
        pendingOutgoingSignals.add(payload);
      }
    }

    final config = <String, dynamic>{
      'iceServers': iceServers,
      // 预热候选池：在 createOffer 前预先 gather 候选，减少 relay vs IPv6 的竞速随机性
      'iceCandidatePoolSize': 2,
    };
    final policy = (iceTransportPolicy ?? '').trim();
    final skipRelayCandidateDelay = policy.toLowerCase() == 'relay';
    if (policy.isNotEmpty) {
      config['iceTransportPolicy'] = policy;
    }
    final pc = await createPeerConnection(config, <String, dynamic>{});
    _pc = pc;

    pc.onIceCandidate = (c) {
      final candidate = c.candidate;
      if (candidate == null || candidate.trim().isEmpty) {
        debugPrint('[P2P-ICE] 候选收集完成 sid=$sid');
        return;
      }
      final parts = candidate.split(' ');
      final addr = parts.length > 4 ? parts[4] : '?';
      final port = parts.length > 5 ? parts[5] : '?';
      final proto = parts.length > 2 ? parts[2] : '?';
      final typIdx = parts.indexOf('typ');
      final typ = typIdx >= 0 && typIdx + 1 < parts.length
          ? parts[typIdx + 1]
          : '?';
      final isIPv6 = addr.contains(':');
      debugPrint(
        '[P2P-ICE] ${isIPv6 ? "[IPv6]" : "[IPv4]"} $proto $typ $addr:$port | sid=$sid',
      );

      void doSend() {
        sendOrBufferSignal(<String, dynamic>{
          'type': 'webrtc:candidate',
          'sessionId': sid,
          'candidate': <String, dynamic>{
            'candidate': candidate,
            'sdpMid': c.sdpMid,
            'sdpMLineIndex': c.sdpMLineIndex,
          },
        });
      }

      if (typ == 'relay' && !skipRelayCandidateDelay) {
        // 中继候选发送策略：优先让直连（IPv4/IPv6 host、srflx）被测试和 nominated；
        // 延迟窗口内已直连成功则丢弃该中继候选，避免直连可用仍走中继
        final relayDelay = _relayCandidateDelay;
        Timer(relayDelay, () {
          if (_pc != pc) return;
          final cs = pc.connectionState;
          if (cs == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
            debugPrint(
              '[P2P-ICE] 跳过中继候选（已直连）$proto $typ $addr:$port | sid=$sid',
            );
            return;
          }
          debugPrint(
            '[P2P-ICE] ${relayDelay == Duration.zero ? "立即发送" : "延迟发送"}'
            '中继候选 $proto $typ $addr:$port | sid=$sid',
          );
          doSend();
        });
      } else {
        doSend();
      }
    };

    pc.onConnectionState = (state) {
      debugPrint('[P2P-ICE] 连接状态变化 -> $state | sid=$sid');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        Future.delayed(const Duration(milliseconds: 800), () async {
          // 仅用于调试输出的候选对统计：release 下不采集
          if (!kDebugMode) return;
          try {
            final stats = await pc.getStats();
            // 找所有 succeeded 对，区分是否 nominated（实际使用的路径）
            final succeededPairs = stats
                .where(
                  (s) =>
                      s.type == 'candidate-pair' &&
                      s.values['state'] == 'succeeded',
                )
                .toList();
            StatsReport? nominatedPair;
            for (final s in succeededPairs) {
              final nominated = s.values['nominated'];
              if (nominated == true || nominated == 'true' || nominated == 1) {
                nominatedPair = s;
                break;
              }
            }
            // 没有 nominated 标记时取字节数最多的（最可能是实际传输路径）
            nominatedPair ??= succeededPairs.isEmpty
                ? null
                : succeededPairs.reduce((a, b) {
                    final aBytes =
                        (a.values['bytesSent'] as num? ?? 0) +
                        (a.values['bytesReceived'] as num? ?? 0);
                    final bBytes =
                        (b.values['bytesSent'] as num? ?? 0) +
                        (b.values['bytesReceived'] as num? ?? 0);
                    return aBytes >= bBytes ? a : b;
                  });

            for (final s in succeededPairs) {
              final localId = s.values['localCandidateId'];
              final remoteId = s.values['remoteCandidateId'];
              final local = stats.firstWhere(
                (e) => e.id == localId,
                orElse: () => s,
              );
              final remote = stats.firstWhere(
                (e) => e.id == remoteId,
                orElse: () => s,
              );
              final localAddr =
                  local.values['address'] ?? local.values['ip'] ?? '?';
              final localPort = local.values['port'] ?? '?';
              final localType = local.values['candidateType'] ?? '?';
              final localProto = local.values['protocol'] ?? '?';
              final remoteAddr =
                  remote.values['address'] ?? remote.values['ip'] ?? '?';
              final remotePort = remote.values['port'] ?? '?';
              final remoteType = remote.values['candidateType'] ?? '?';
              final isIPv6Local = localAddr.toString().contains(':');
              final isIPv6Remote = remoteAddr.toString().contains(':');
              final isNominated = s == nominatedPair;
              final bytesSent = s.values['bytesSent'] ?? 0;
              final bytesRecv = s.values['bytesReceived'] ?? 0;
              debugPrint(
                '[P2P-ICE] ${isNominated ? "★ [已选定]" : "  [succeeded]"} sid=$sid'
                ' 本地:${isIPv6Local ? "IPv6" : "IPv4"} $localProto $localType $localAddr:$localPort'
                ' 远端:${isIPv6Remote ? "IPv6" : "IPv4"} $remoteType $remoteAddr:$remotePort'
                ' tx=${bytesSent}B rx=${bytesRecv}B',
              );
            }
          } catch (e) {
            debugPrint('[P2P-ICE] getStats 失败: $e');
          }
        });
      }
      // `Disconnected` 在 ICE 重启/路径切换时常为瞬时状态，不应立即 teardown。
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        // 先取值再 close：close() 入口会置位 _closedByUs
        final closedByUs = _closedByUs;
        unawaited(close());
        if (!closedByUs) {
          // 意外断开（网络切换/NAT 超时/远端销毁）：通知 controller 清理并调度重连
          onConnectionLost?.call();
        }
      }
    };

    Future<void> attachChannel(P2pRtcChannel c) async {
      final prefix = _prefixForChannel(c);
      final ready = Completer<void>();
      final dc = await pc.createDataChannel(prefix, RTCDataChannelInit());
      final st = _RtcChannelState(
        channel: c,
        prefix: prefix,
        dc: dc,
        ready: ready,
      );
      _channels[c] = st;

      dc.onDataChannelState = (state) {
        if (state == RTCDataChannelState.RTCDataChannelOpen) {
          return;
        }
        if (state == RTCDataChannelState.RTCDataChannelClosed) {
          if (!ready.isCompleted) {
            ready.completeError(Exception('p2p_dc_closed'));
          }
          final pending = List<Completer<P2pApiResponse>>.from(
            st.pending.values,
          );
          for (final c in pending) {
            if (!c.isCompleted) c.completeError(Exception('p2p_dc_closed'));
          }
          st.pending.clear();
          st.pendingChunks.clear();
          final pendingStreams = List<_PendingStream>.from(
            st.pendingStreams.values,
          );
          for (final pst in pendingStreams) {
            if (!pst.start.isCompleted) {
              pst.start.completeError(Exception('p2p_dc_closed'));
            }
            _failP2pStreamBody(pst.controller, Exception('p2p_dc_closed'));
          }
          st.pendingStreams.clear();
          final tunnels = List<_P2pRtcWebSocketChannel>.from(
            st.wsTunnels.values,
          );
          for (final ch in tunnels) {
            ch._handleRemoteClose(1001, 'p2p_dc_closed');
          }
          st.wsTunnels.clear();
        }
      };

      dc.onMessage = (m) {
        st.rxQueue = st.rxQueue
            .catchError((_) {})
            .then((_) => _handleIncomingDcMessage(st, m));
      };
    }

    final wanted = (channels == null || channels.isEmpty)
        ? const <P2pRtcChannel>[
            P2pRtcChannel.api,
            P2pRtcChannel.file,
            P2pRtcChannel.upload,
            P2pRtcChannel.download,
            P2pRtcChannel.video,
          ]
        : channels;
    // 并行 attach：5 条通道创建互不依赖，串行徒增建连耗时
    await Future.wait(wanted.map(attachChannel));

    final offer = await pc.createOffer(<String, dynamic>{});
    await pc.setLocalDescription(offer);

    if (readySignal != null) {
      await readySignal;
      // 等待期间预热可能被废弃（session:ready 的 iceServers 与预热不一致、
      // 或外部清理 close）：不再发送 offer
      if (_pc == null || _closedByUs) {
        throw Exception('p2p_prewarm_aborted');
      }
    }

    _offerSent = true;
    sendWsJson(<String, dynamic>{
      'type': 'webrtc:offer',
      'sessionId': sid,
      'offer': <String, dynamic>{'type': offer.type, 'sdp': offer.sdp},
    });
    for (final payload in pendingOutgoingSignals) {
      sendWsJson(payload);
    }

    // 只 gate api 通道：主连接（api）可用即视为建连成功。file/upload/
    // download/video 与 api 同一 PC 协商、随后陆续 open；请求侧已有
    // ready 等待（15s）+ waitChannelOpen 兜底，无需在此阻塞等全部握手
    final apiState = _channels[P2pRtcChannel.api];
    if (apiState != null) {
      await apiState.ready.future.timeout(const Duration(seconds: 10));
    }
  }

  Future<Map<String, String>> getTransportStats() async {
    final pc = _pc;
    if (pc == null) return {};
    try {
      final stats = await pc.getStats();
      final out = <String, String>{};
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      // 优先选 nominated 的候选对（实际使用的路径），其次取字节最多的
      final succeededPairs = stats
          .where(
            (s) =>
                s.type == 'candidate-pair' && s.values['state'] == 'succeeded',
          )
          .toList();
      StatsReport? activePair;
      for (final s in succeededPairs) {
        final nominated = s.values['nominated'];
        if (nominated == true || nominated == 'true' || nominated == 1) {
          activePair = s;
          break;
        }
      }
      if (activePair == null && succeededPairs.isNotEmpty) {
        activePair = succeededPairs.reduce((a, b) {
          final aBytes =
              (a.values['bytesSent'] as num? ?? 0) +
              (a.values['bytesReceived'] as num? ?? 0);
          final bBytes =
              (b.values['bytesSent'] as num? ?? 0) +
              (b.values['bytesReceived'] as num? ?? 0);
          return aBytes >= bBytes ? a : b;
        });
      }
      for (final s in stats) {
        if (s != activePair) continue;
        if (s.type == 'candidate-pair' && s.values['state'] == 'succeeded') {
          final localId = s.values['localCandidateId'];
          final local = stats.firstWhere(
            (e) => e.id == localId,
            orElse: () => s,
          );
          final protocol = local.values['protocol'] ?? '';
          final type = local.values['candidateType'] ?? '';
          out['protocol'] = protocol.toString();
          out['type'] = type.toString();

          final rtt = s.values['currentRoundTripTime'];
          if (rtt != null) {
            final rttNum = rtt is num ? rtt : num.tryParse(rtt.toString());
            if (rttNum != null) {
              out['rttMs'] = (rttNum * 1000).round().toString();
            }
          }

          final bytesSent = s.values['bytesSent'];
          if (bytesSent != null) out['bytesSent'] = bytesSent.toString();
          final bytesReceived = s.values['bytesReceived'];
          if (bytesReceived != null) {
            out['bytesReceived'] = bytesReceived.toString();
          }
          final packetsSent = s.values['packetsSent'];
          if (packetsSent != null) out['packetsSent'] = packetsSent.toString();
          final packetsReceived = s.values['packetsReceived'];
          if (packetsReceived != null) {
            out['packetsReceived'] = packetsReceived.toString();
          }
          final outBitrate = s.values['availableOutgoingBitrate'];
          if (outBitrate != null) {
            out['availableOutgoingBitrate'] = outBitrate.toString();
          }
          final inBitrate = s.values['availableIncomingBitrate'];
          if (inBitrate != null) {
            out['availableIncomingBitrate'] = inBitrate.toString();
          }

          final api = _channels[P2pRtcChannel.api];
          final file = _channels[P2pRtcChannel.file];
          final upload = _channels[P2pRtcChannel.upload];
          final download = _channels[P2pRtcChannel.download];
          final video = _channels[P2pRtcChannel.video];
          if (api != null) {
            out['apiDcBuffered'] = (api.dc.bufferedAmount ?? 0).toString();
            out['apiTxPackets'] = api.txPackets.toString();
            out['apiTxBytes'] = api.txBytes.toString();
            out['apiRxPackets'] = api.rxPackets.toString();
            out['apiRxBytes'] = api.rxBytes.toString();
            out['apiRxBinaryPackets'] = api.rxBinaryPackets.toString();
            out['apiRxTextPackets'] = api.rxTextPackets.toString();
            out['apiTxBinaryPackets'] = api.txBinaryPackets.toString();
            out['apiTxTextPackets'] = api.txTextPackets.toString();
            if (api.lastRxAtMs > 0) {
              out['apiRxIdleMs'] = (nowMs - api.lastRxAtMs).toString();
            }
            if (api.lastTxAtMs > 0) {
              out['apiTxIdleMs'] = (nowMs - api.lastTxAtMs).toString();
            }
          }
          if (file != null) {
            out['fileDcBuffered'] = (file.dc.bufferedAmount ?? 0).toString();
            out['fileTxPackets'] = file.txPackets.toString();
            out['fileTxBytes'] = file.txBytes.toString();
            out['fileRxPackets'] = file.rxPackets.toString();
            out['fileRxBytes'] = file.rxBytes.toString();
            out['fileRxBinaryPackets'] = file.rxBinaryPackets.toString();
            out['fileRxTextPackets'] = file.rxTextPackets.toString();
            out['fileTxBinaryPackets'] = file.txBinaryPackets.toString();
            out['fileTxTextPackets'] = file.txTextPackets.toString();
            if (file.lastRxAtMs > 0) {
              out['fileRxIdleMs'] = (nowMs - file.lastRxAtMs).toString();
            }
            if (file.lastTxAtMs > 0) {
              out['fileTxIdleMs'] = (nowMs - file.lastTxAtMs).toString();
            }
          }
          if (upload != null) {
            out['uploadDcBuffered'] = (upload.dc.bufferedAmount ?? 0)
                .toString();
            out['uploadTxPackets'] = upload.txPackets.toString();
            out['uploadTxBytes'] = upload.txBytes.toString();
            out['uploadRxPackets'] = upload.rxPackets.toString();
            out['uploadRxBytes'] = upload.rxBytes.toString();
            out['uploadRxBinaryPackets'] = upload.rxBinaryPackets.toString();
            out['uploadRxTextPackets'] = upload.rxTextPackets.toString();
            out['uploadTxBinaryPackets'] = upload.txBinaryPackets.toString();
            out['uploadTxTextPackets'] = upload.txTextPackets.toString();
            if (upload.lastRxAtMs > 0) {
              out['uploadRxIdleMs'] = (nowMs - upload.lastRxAtMs).toString();
            }
            if (upload.lastTxAtMs > 0) {
              out['uploadTxIdleMs'] = (nowMs - upload.lastTxAtMs).toString();
            }
          }
          if (download != null) {
            out['downloadDcBuffered'] = (download.dc.bufferedAmount ?? 0)
                .toString();
            out['downloadTxPackets'] = download.txPackets.toString();
            out['downloadTxBytes'] = download.txBytes.toString();
            out['downloadRxPackets'] = download.rxPackets.toString();
            out['downloadRxBytes'] = download.rxBytes.toString();
            out['downloadRxBinaryPackets'] = download.rxBinaryPackets
                .toString();
            out['downloadRxTextPackets'] = download.rxTextPackets.toString();
            out['downloadTxBinaryPackets'] = download.txBinaryPackets
                .toString();
            out['downloadTxTextPackets'] = download.txTextPackets.toString();
            if (download.lastRxAtMs > 0) {
              out['downloadRxIdleMs'] = (nowMs - download.lastRxAtMs)
                  .toString();
            }
            if (download.lastTxAtMs > 0) {
              out['downloadTxIdleMs'] = (nowMs - download.lastTxAtMs)
                  .toString();
            }
          }
          if (video != null) {
            out['videoDcBuffered'] = (video.dc.bufferedAmount ?? 0).toString();
            out['videoTxPackets'] = video.txPackets.toString();
            out['videoTxBytes'] = video.txBytes.toString();
            out['videoRxPackets'] = video.rxPackets.toString();
            out['videoRxBytes'] = video.rxBytes.toString();
            out['videoRxBinaryPackets'] = video.rxBinaryPackets.toString();
            out['videoRxTextPackets'] = video.rxTextPackets.toString();
            out['videoTxBinaryPackets'] = video.txBinaryPackets.toString();
            out['videoTxTextPackets'] = video.txTextPackets.toString();
            if (video.lastRxAtMs > 0) {
              out['videoRxIdleMs'] = (nowMs - video.lastRxAtMs).toString();
            }
            if (video.lastTxAtMs > 0) {
              out['videoTxIdleMs'] = (nowMs - video.lastTxAtMs).toString();
            }
          }

          return out;
        }
      } // end for activePair
    } catch (_) {}
    return {};
  }

  /// 主 API 数据通道是否处于 open 状态。
  /// 用于区分"主 P2P 真的断连"和"专用 link（视频/上传/下载）本地故障"，
  /// 避免后者错误地触发全局 _forceReconnectP2p。
  bool get isApiChannelOpen {
    final ch = _channels[P2pRtcChannel.api];
    if (ch == null) return false;
    return ch.dc.state == RTCDataChannelState.RTCDataChannelOpen;
  }

  /// 下载专用数据通道是否 open（与主连接一并协商时可直接复用，无需第二套 P2P 会话）。
  bool get isDownloadChannelOpen {
    final ch = _channels[P2pRtcChannel.download];
    if (ch == null) return false;
    return ch.dc.state == RTCDataChannelState.RTCDataChannelOpen;
  }

  /// 上传专用数据通道是否 open（与主连接一并协商时可直接复用）。
  bool get isUploadChannelOpen {
    final ch = _channels[P2pRtcChannel.upload];
    if (ch == null) return false;
    return ch.dc.state == RTCDataChannelState.RTCDataChannelOpen;
  }

  /// 视频专用数据通道是否 open（open 时可复用主连接，避免单独创建 video link）。
  bool get isVideoChannelOpen {
    final ch = _channels[P2pRtcChannel.video];
    if (ch == null) return false;
    return ch.dc.state == RTCDataChannelState.RTCDataChannelOpen;
  }

  /// 等待指定通道进入 open 状态（轮询 dc.state，默认 5s）。
  /// 建连成功只 gate api 通道，其余通道可能尚在握手：请求侧先等一小段，
  /// 避免把「握手未完成」误判为 p2p_dc_not_open 触发全局 forceReconnect
  Future<bool> waitChannelOpen(
    P2pRtcChannel channel, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final st = _channels[channel];
      if (st == null) return false;
      if (st.dc.state == RTCDataChannelState.RTCDataChannelOpen) return true;
      if (_pc == null || _closedByUs) return false;
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 是否有正在进行中的请求（任意通道）。
  /// 用于 relay→direct 升级前的保护：有 in-flight 请求时不切换，避免中断传输。
  bool get hasPendingRequests {
    for (final st in _channels.values) {
      if (st.pending.isNotEmpty ||
          st.pendingChunks.isNotEmpty ||
          st.pendingStreams.isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  (int immediateThreshold, Duration delay) _ackFlushTiming(_RtcChannelState st) {
    final hp = _hasHighPriorityContention();
    switch (st.channel) {
      case P2pRtcChannel.api:
        return (96 * 1024, const Duration(milliseconds: 15));
      case P2pRtcChannel.file:
        return (
          hp ? 80 * 1024 : 192 * 1024,
          hp
              ? const Duration(milliseconds: 18)
              : const Duration(milliseconds: 45),
        );
      case P2pRtcChannel.video:
        return (
          hp ? 24 * 1024 : 64 * 1024,
          hp
              ? const Duration(milliseconds: 12)
              : const Duration(milliseconds: 24),
        );
      case P2pRtcChannel.download:
        final vp = _hasVideoPriorityContentionFor(st.channel);
        if (hp) {
          return (32 * 1024, const Duration(milliseconds: 10));
        }
        if (vp) {
          return (128 * 1024, const Duration(milliseconds: 36));
        }
        // 服务端 download 在途窗口已收紧到 1MB（限制其对 api 的队头阻塞），
        // ACK 节拍同比加密，吞吐上限（窗口 / ACK 间隔）不降
        return (64 * 1024, const Duration(milliseconds: 12));
      case P2pRtcChannel.upload:
        final vp = _hasVideoPriorityContentionFor(st.channel);
        if (hp) {
          return (8 * 1024, const Duration(milliseconds: 8));
        }
        if (vp) {
          return (12 * 1024, const Duration(milliseconds: 10));
        }
        return (24 * 1024, const Duration(milliseconds: 18));
    }
  }

  int _downloadAckLastMs(
    _RtcChannelState st,
    String id, {
    _PendingStream? clockStream,
    _PendingChunk? clockChunk,
  }) {
    if (clockStream != null) return clockStream.lastAckSentMs;
    if (clockChunk != null) return clockChunk.lastAckSentMs;
    return st.pendingStreams[id]?.lastAckSentMs ??
        st.pendingChunks[id]?.lastAckSentMs ??
        0;
  }

  void _downloadAckMarkSent(
    _RtcChannelState st,
    String id, {
    _PendingStream? clockStream,
    _PendingChunk? clockChunk,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (clockStream != null) {
      clockStream.lastAckSentMs = now;
      return;
    }
    if (clockChunk != null) {
      clockChunk.lastAckSentMs = now;
      return;
    }
    final ps = st.pendingStreams[id];
    if (ps != null) {
      ps.lastAckSentMs = now;
      return;
    }
    final pc = st.pendingChunks[id];
    if (pc != null) {
      pc.lastAckSentMs = now;
    }
  }

  Future<void> _sendStreamAckDelta(
    _RtcChannelState st,
    String id,
    int delta, {
    _PendingStream? downloadClockStream,
    _PendingChunk? downloadClockChunk,
  }) async {
    if (delta <= 0) return;
    final dc = st.dc;
    if (dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
    try {
      if (st.channel == P2pRtcChannel.download) {
        final minGapMs = _hasHighPriorityContention() ? 8 : 12;
        final now = DateTime.now().millisecondsSinceEpoch;
        final last = _downloadAckLastMs(
          st,
          id,
          clockStream: downloadClockStream,
          clockChunk: downloadClockChunk,
        );
        if (last > 0 && now - last < minGapMs) {
          await Future<void>.delayed(
            Duration(milliseconds: minGapMs - (now - last)),
          );
        }
      }
      await _waitOutboundBeforeBulkControlSend(st);
      _sendControlMessage(st, {
        'type': '${st.prefix}:ack',
        'id': id,
        'delta': delta,
      });
      if (st.channel == P2pRtcChannel.download) {
        _downloadAckMarkSent(
          st,
          id,
          clockStream: downloadClockStream,
          clockChunk: downloadClockChunk,
        );
      }
    } catch (_) {}
  }

  Future<void> _flushStreamAck(
    _RtcChannelState st,
    String id,
    _PendingStream sst, {
    bool detached = false,
  }) async {
    final delta = sst.ackPendingBytes;
    if (delta <= 0) return;
    sst.ackPendingBytes = 0;
    await _sendStreamAckDelta(
      st,
      id,
      delta,
      downloadClockStream:
          detached && st.channel == P2pRtcChannel.download ? sst : null,
    );
  }

  Future<void> _flushChunkAck(
    _RtcChannelState st,
    String id,
    _PendingChunk stc, {
    bool detached = false,
  }) async {
    final delta = stc.chunkAckPendingBytes;
    if (delta <= 0) return;
    stc.chunkAckPendingBytes = 0;
    await _sendStreamAckDelta(
      st,
      id,
      delta,
      downloadClockChunk:
          detached && st.channel == P2pRtcChannel.download ? stc : null,
    );
  }

  void _cancelPendingStream(_RtcChannelState st, String id, String error) {
    final pst = st.pendingStreams.remove(id);
    if (pst == null) return;
    final dc = st.dc;
    try {
      if (dc.state == RTCDataChannelState.RTCDataChannelOpen) {
        _sendControlMessage(st, {'type': '${st.prefix}:cancel', 'id': id});
      }
    } catch (_) {}
    if (!pst.start.isCompleted) {
      pst.start.completeError(Exception(error));
    }
    _failP2pStreamBody(pst.controller, Exception(error));
  }

  void _scheduleStreamAck(_RtcChannelState st, String id, int delta) {
    if (delta <= 0) return;
    final sst = st.pendingStreams[id];
    if (sst == null) return;
    sst.ackPendingBytes += delta;
    _ensureStreamAckFlushScheduled(st, id);
  }

  void _ensureStreamAckFlushScheduled(_RtcChannelState st, String id) {
    final sst = st.pendingStreams[id];
    if (sst == null) return;
    if (sst.ackScheduled) return;
    sst.ackScheduled = true;

    final (immediateThreshold, delay) = _ackFlushTiming(st);
    final immediate = st.channel != P2pRtcChannel.download &&
        sst.ackPendingBytes >= immediateThreshold;
    void kick() {
      unawaited(() async {
        final cur = st.pendingStreams[id];
        if (cur == null) return;
        try {
          await _flushStreamAck(st, id, cur);
        } finally {
          cur.ackScheduled = false;
          if (cur.ackPendingBytes > 0 && st.pendingStreams.containsKey(id)) {
            _ensureStreamAckFlushScheduled(st, id);
          }
        }
      }());
    }

    if (immediate) {
      scheduleMicrotask(kick);
    } else {
      Timer(delay, kick);
    }
  }

  void _scheduleChunkAck(_RtcChannelState st, String id, int delta) {
    if (delta <= 0) return;
    final stc = st.pendingChunks[id];
    if (stc == null) return;
    stc.chunkAckPendingBytes += delta;
    _ensureChunkAckFlushScheduled(st, id);
  }

  void _ensureChunkAckFlushScheduled(_RtcChannelState st, String id) {
    final stc = st.pendingChunks[id];
    if (stc == null) return;
    if (stc.chunkAckScheduled) return;
    stc.chunkAckScheduled = true;

    final (immediateThreshold, delay) = _ackFlushTiming(st);
    final immediate = st.channel != P2pRtcChannel.download &&
        stc.chunkAckPendingBytes >= immediateThreshold;
    void kick() {
      unawaited(() async {
        final cur = st.pendingChunks[id];
        if (cur == null) return;
        try {
          await _flushChunkAck(st, id, cur);
        } finally {
          cur.chunkAckScheduled = false;
          if (cur.chunkAckPendingBytes > 0 && st.pendingChunks.containsKey(id)) {
            _ensureChunkAckFlushScheduled(st, id);
          }
        }
      }());
    }

    if (immediate) {
      scheduleMicrotask(kick);
    } else {
      Timer(delay, kick);
    }
  }

  Future<void> _handleIncomingDcMessage(
    _RtcChannelState st,
    RTCDataChannelMessage m,
  ) async {
    if (!m.isBinary) return;
    final bytes = m.binary;
    if (bytes.isNotEmpty && (bytes[0] == 0x01 || bytes[0] == 0x02)) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      st.rxPackets += 1;
      st.rxBytes += bytes.length;
      st.rxBinaryPackets += 1;
      st.rxBinaryBytes += bytes.length;
      st.lastRxAtMs = nowMs;
      await _handleBinaryChunk(st, bytes);
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    st.rxPackets += 1;
    st.rxBytes += bytes.length;
    st.rxBinaryPackets += 1;
    st.rxBinaryBytes += bytes.length;
    st.lastRxAtMs = nowMs;

    final decoded = _tryDecodeControlBinary(st.prefix, bytes);
    if (decoded != null) {
      _onChannelMessage(st, decoded);
    }
  }

  Future<void> _handleBinaryChunk(_RtcChannelState st, Uint8List bytes) async {
    if (bytes.isEmpty || bytes[0] != 0x01) return;
    if (bytes.length < 2) return;
    if (kDebugMode && st.channel == P2pRtcChannel.download) {
      _dbgDlChunks++;
      _dbgDlBytes += bytes.length;
      _dbgRateTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        _p2pDebugLog(
          'DL rate ${_dbgDlChunks}chunk/s '
          '${(_dbgDlBytes / 1048576).toStringAsFixed(1)}MB/s '
          'apiPending=${_channels[P2pRtcChannel.api]?.pending.length ?? 0}',
        );
        _dbgDlChunks = 0;
        _dbgDlBytes = 0;
      });
    }
    var offset = 1;
    final idLen = bytes[offset];
    offset++;
    if (offset + idLen > bytes.length) return;

    String id;
    try {
      final cachedBytes = st.cachedChunkIdBytes;
      if (cachedBytes != null && cachedBytes.length == idLen) {
        var same = true;
        for (var i = 0; i < idLen; i++) {
          if (cachedBytes[i] != bytes[offset + i]) {
            same = false;
            break;
          }
        }
        if (same) {
          id = st.cachedChunkId ?? '';
        } else {
          id = latin1.decode(
            Uint8List.sublistView(bytes, offset, offset + idLen),
          );
          st.cachedChunkId = id;
          st.cachedChunkIdBytes = Uint8List.fromList(
            Uint8List.sublistView(bytes, offset, offset + idLen),
          );
        }
      } else {
        id = latin1.decode(
          Uint8List.sublistView(bytes, offset, offset + idLen),
        );
        st.cachedChunkId = id;
        st.cachedChunkIdBytes = Uint8List.fromList(
          Uint8List.sublistView(bytes, offset, offset + idLen),
        );
      }
    } catch (_) {
      return;
    }
    if (id.isEmpty) return;
    offset += idLen;
    final payload = Uint8List.sublistView(bytes, offset);

    final sst = st.pendingStreams[id];
    if (sst != null) {
      final n = payload.length;
      if (n > 0) {
        try {
          sst.controller.add(payload);
        } catch (_) {
          _cancelPendingStream(st, id, 'p2p_stream_controller_error');
          return;
        }
        _scheduleStreamAck(st, id, n);
      }
      return;
    }

    final stc = st.pendingChunks[id];
    if (stc != null) {
      stc.builder.add(payload);
      _scheduleChunkAck(st, id, payload.length);
    }
  }

  void _onChannelMessage(_RtcChannelState st, Map<String, dynamic> m) {
    final prefix = st.prefix;
    final type = m['type']?.toString() ?? '';
    if (type == '$prefix:ready') {
      final featuresRaw = m['features'];
      if (featuresRaw is Map) {
        st.supportsChunkBinaryV2 = featuresRaw['chunkBinaryV2'] == true;
      }
      if (!st.ready.isCompleted) st.ready.complete();
      _apiHeartbeatTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final channels = List<_RtcChannelState>.from(_channels.values);
        for (final ch in channels) {
          final dc = ch.dc;
          if (dc.state != RTCDataChannelState.RTCDataChannelOpen) continue;
          try {
            _sendControlMessage(ch, {'type': '${ch.prefix}:ping', 'ts': nowMs});
          } catch (_) {}
        }
      });
      return;
    }
    if (type == '$prefix:ping') {
      final dc = st.dc;
      if (dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
      try {
        _sendControlMessage(st, {
          'type': '$prefix:pong',
          'ts': DateTime.now().millisecondsSinceEpoch,
        });
      } catch (_) {}
      return;
    }
    if (type == '$prefix:pong') {
      return;
    }
    if (type == '$prefix:ws:open:ok') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final ch = st.wsTunnels[id];
      ch?._handleOpenOk();
      return;
    }
    if (type == '$prefix:ws:open:error') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final err = m['error']?.toString() ?? 'open_failed';
      final ch = st.wsTunnels.remove(id);
      ch?._handleOpenError(err);
      return;
    }
    if (type == '$prefix:ws:message') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final data = m['data']?.toString() ?? '';
      final ch = st.wsTunnels[id];
      ch?._handleMessage(data);
      return;
    }
    if (type == '$prefix:ws:error') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final err = m['error']?.toString() ?? 'ws_error';
      final ch = st.wsTunnels.remove(id);
      ch?._handleRemoteError(err);
      return;
    }
    if (type == '$prefix:ws:close') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final code = int.tryParse(m['code']?.toString() ?? '');
      final reason = m['reason']?.toString();
      final ch = st.wsTunnels.remove(id);
      ch?._handleRemoteClose(code, reason);
      return;
    }
    if (type == '$prefix:res:begin') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final sst = st.pendingStreams[id];
      if (sst != null) {
        final status = int.tryParse(m['status']?.toString() ?? '') ?? 500;
        final headers = <String, String>{};
        final headersRaw = m['headers'];
        if (headersRaw is Map) {
          headersRaw.forEach((k, v) {
            final key = (k ?? '').toString().trim();
            if (key.isEmpty) return;
            headers[key.toLowerCase()] = (v ?? '').toString();
          });
        }
        if (!sst.start.isCompleted) {
          sst.start.complete(_StreamStart(status: status, headers: headers));
        }
        // 让路暂停期间新开的下载流也要暂停，否则会绕过让路继续灌入
        if (_downloadPausedForYield && st.prefix == 'download') {
          try {
            _sendControlMessage(st, {
              'type': '${st.prefix}:flow',
              'id': id,
              'action': 'pause',
            });
          } catch (_) {}
        }
        return;
      }
      final c = st.pending[id];
      if (c == null || c.isCompleted) {
        return;
      }
      final status = int.tryParse(m['status']?.toString() ?? '') ?? 500;
      final headers = <String, String>{};
      final headersRaw = m['headers'];
      if (headersRaw is Map) {
        headersRaw.forEach((k, v) {
          final key = (k ?? '').toString().trim();
          if (key.isEmpty) return;
          headers[key.toLowerCase()] = (v ?? '').toString();
        });
      }
      final length = int.tryParse(m['length']?.toString() ?? '') ?? 0;
      st.pendingChunks[id] = _PendingChunk(
        completer: c,
        status: status,
        headers: headers,
        builder: BytesBuilder(copy: false),
        length: length,
      );
      if (kDebugMode) {
        final t = _dbgApiTiming[id];
        if (t != null) t[2] = DateTime.now().millisecondsSinceEpoch;
      }
      return;
    }
    if (type == '$prefix:res:end') {
      final id = m['id']?.toString() ?? '';
      if (id.isEmpty) return;
      final sst = st.pendingStreams.remove(id);
      if (sst != null) {
        unawaited(() async {
          try {
            await _flushStreamAck(st, id, sst, detached: true);
          } catch (_) {}
          if (!sst.start.isCompleted) {
            sst.start.complete(
              _StreamStart(status: 200, headers: const <String, String>{}),
            );
          }
          try {
            await sst.controller.close();
          } catch (_) {}
        }());
        return;
      }
      final stc = st.pendingChunks.remove(id);
      if (stc == null) return;
      st.pending.remove(id);
      if (stc.completer.isCompleted) return;
      final encoded = stc.builder.takeBytes();
      // 响应已完整到达，先交付结果；ACK 交给后台 flush
      //（大流量通道的 ACK 有发送间隔节流，不应拖住响应完成）
      stc.completer.complete(
        P2pApiResponse(
          status: stc.status,
          headers: stc.headers,
          bodyBytes: encoded,
        ),
      );
      if (kDebugMode) {
        final t = _dbgApiTiming.remove(id);
        final p = _dbgApiPath.remove(id);
        if (t != null) {
          final now = DateTime.now().millisecondsSinceEpoch;
          final ttfb = t[2] > 0 ? t[2] - t[1] : -1;
          final body = t[2] > 0 ? now - t[2] : -1;
          _p2pDebugLog(
            'API ${p ?? id} yield=${t[1] - t[0]}ms ttfb=${ttfb}ms '
            'body=${body}ms total=${now - t[0]}ms',
          );
        }
      }
      unawaited(() async {
        try {
          await _flushChunkAck(st, id, stc, detached: true);
        } catch (_) {}
        stc.chunkAckScheduled = false;
      }());
      return;
    }
  }

  WebSocketChannel openWebSocketChannel({
    required P2pRtcChannel channel,
    required String path,
    Map<String, String> headers = const <String, String>{},
  }) {
    final st = _requireChannel(channel);
    final id =
        '${DateTime.now().microsecondsSinceEpoch}_${_idRandom.nextInt(1 << 30)}';

    final outgoingHeaders = <String, String>{};
    headers.forEach((k, v) {
      final key = k.trim();
      if (key.isEmpty) return;
      outgoingHeaders[key] = v;
    });

    late _P2pRtcWebSocketChannel ws;
    ws = _P2pRtcWebSocketChannel(
      id: id,
      prefix: st.prefix,
      sendJson: (payload) {
        _sendControlMessage(st, payload);
      },
      onClose: () {
        st.wsTunnels.remove(id);
      },
    );
    st.wsTunnels[id] = ws;

    () async {
      try {
        await st.ready.future.timeout(const Duration(seconds: 15));
        if (st.dc.state != RTCDataChannelState.RTCDataChannelOpen) {
          throw Exception('p2p_dc_not_open');
        }
        final safePath = path.trim();
        if (safePath.isEmpty || !safePath.startsWith('/')) {
          st.wsTunnels.remove(id);
          ws._handleOpenError('invalid_path');
          return;
        }
        ws._sendOpen(safePath, outgoingHeaders);
      } catch (e) {
        st.wsTunnels.remove(id);
        ws._handleOpenError(e.toString());
      }
    }();

    return ws;
  }

  void handleWsMessage(Map<String, dynamic> msg) {
    final pc = _pc;
    if (pc == null) return;

    final type = msg['type']?.toString() ?? '';
    final sid = msg['sessionId']?.toString() ?? '';
    if (sid.isNotEmpty && sid != sessionId) return;

    if (type == 'webrtc:answer' && msg['answer'] != null) {
      final a = msg['answer'];
      if (a is Map) {
        final type = (a['type'] ?? '').toString();
        final sdp = (a['sdp'] ?? '').toString();
        if (type.isNotEmpty && sdp.isNotEmpty) {
          pc
              .setRemoteDescription(RTCSessionDescription(sdp, type))
              .catchError((_) => null);
        }
      }
      return;
    }

    if (type == 'webrtc:candidate' && msg['candidate'] != null) {
      final c = msg['candidate'];
      if (c is Map) {
        final candidate = (c['candidate'] ?? '').toString();
        if (candidate.isEmpty) return;
        if (directOnly && candidate.contains(' typ relay')) {
          debugPrint('[P2P-ICE] directOnly 探测：丢弃对端中继候选 $candidate');
          return;
        }
        final sdpMid = c['sdpMid']?.toString();
        final idx = c['sdpMLineIndex'];
        final sdpMLineIndex = idx is int ? idx : int.tryParse('$idx');
        pc
            .addCandidate(RTCIceCandidate(candidate, sdpMid, sdpMLineIndex))
            .catchError((_) => null);
      }
    }
  }

  Future<P2pApiResponse> sendRequest({
    required P2pRtcChannel channel,
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
    Future<void>? cancelFuture,
  }) async {
    final st = _requireChannel(channel);
    final dc = st.dc;
    await st.ready.future.timeout(const Duration(seconds: 15));
    if (dc.state != RTCDataChannelState.RTCDataChannelOpen) {
      throw Exception('p2p_dc_not_open');
    }
    final effectiveTimeout = timeout ?? const Duration(minutes: 5);

    bool aborted = false;

    Future<void> waitDrain() async {
      final startedAt = DateTime.now();
      while (true) {
        // 每轮重新取上限：竞争状态与 api/file 让路窗口都会动态改变上限
        final limit = _bulkSendDrainLimit(
          channel,
          _sendDrainLimitBytes(channel),
        );
        if ((dc.bufferedAmount ?? 0) <= limit) return;
        if (aborted) throw Exception('p2p_canceled');
        if (DateTime.now().difference(startedAt) >
            const Duration(seconds: 30)) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final id =
        '${DateTime.now().microsecondsSinceEpoch}_${_idRandom.nextInt(1 << 30)}';
    final c = Completer<P2pApiResponse>();
    st.pending[id] = c;

    void abortLocal(Object error) {
      if (aborted) return;
      aborted = true;
      st.pending.remove(id);
      st.pendingChunks.remove(id);
      try {
        if (dc.state == RTCDataChannelState.RTCDataChannelOpen) {
          _sendControlMessage(st, {
            'type': '${st.prefix}:req:cancel',
            'id': id,
          });
        }
      } catch (_) {}
      if (!c.isCompleted) c.completeError(error);
    }

    if (cancelFuture != null) {
      cancelFuture
          .then((_) => abortLocal(Exception('p2p_canceled')))
          .catchError((_) => null);
    }

    final safeHeaders = <String, String>{};
    headers.forEach((k, v) {
      final key = k.trim();
      if (key.isEmpty) return;
      final lower = key.toLowerCase();
      if (lower == 'host' || lower == 'content-length') return;
      safeHeaders[key] = v;
    });

    final prefix = st.prefix;
    try {
      if (channel == P2pRtcChannel.api || channel == P2pRtcChannel.file) {
        final t0 = DateTime.now().millisecondsSinceEpoch;
        await _yieldBulkBuffersBeforeHighPriorityControlSend();
        if (kDebugMode) {
          _dbgApiTiming[id] = [t0, DateTime.now().millisecondsSinceEpoch, 0];
          _dbgApiPath[id] = path;
        }
      }
      final rawBody = bodyBytes is Uint8List
          ? bodyBytes
          : Uint8List.fromList(bodyBytes);
      if (rawBody.isNotEmpty) {
        if (aborted) throw Exception('p2p_canceled');
        await waitDrain();
        _sendControlMessage(st, {
          'type': '$prefix:req:begin',
          'id': id,
          'method': method,
          'path': path,
          'headers': safeHeaders,
          'length': rawBody.length,
        });
        final idBuf = utf8.encode(id);
        if (idBuf.length > 255) {
          throw Exception('p2p_req_id_too_long');
        }
        final idLen = idBuf.length;
        final header = Uint8List(2 + idLen);
        header[0] = 0x01;
        header[1] = idLen;
        header.setRange(2, header.length, idBuf);

        final chunkSize = _bodyChunkSize(channel);
        var chunkCount = 0;
        int offset = 0;
        while (offset < rawBody.length) {
          if (aborted) throw Exception('p2p_canceled');
          final end = min(offset + chunkSize, rawBody.length);
          final piece = Uint8List.sublistView(rawBody, offset, end);
          await waitDrain();
          final packet = Uint8List(header.length + piece.length);
          packet.setAll(0, header);
          packet.setRange(header.length, packet.length, piece);
          st.txPackets += 1;
          st.txBytes += packet.length;
          st.txBinaryPackets += 1;
          st.txBinaryBytes += packet.length;
          st.lastTxAtMs = DateTime.now().millisecondsSinceEpoch;
          dc.send(RTCDataChannelMessage.fromBinary(packet));
          offset = end;
          chunkCount++;
          if (_hasHighPriorityContention() && _isBulkChannel(channel)) {
            if (chunkCount % 8 == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 1));
            }
          }
        }
        if (aborted) throw Exception('p2p_canceled');
        await waitDrain();
        _sendControlMessage(st, {'type': '$prefix:req:end', 'id': id});
      } else {
        if (aborted) throw Exception('p2p_canceled');
        await waitDrain();
        _sendControlMessage(st, {
          'type': '$prefix:req',
          'id': id,
          'method': method,
          'path': path,
          'headers': safeHeaders,
        });
      }
    } catch (_) {
      st.pending.remove(id);
      st.pendingChunks.remove(id);
      rethrow;
    }

    try {
      return await c.future.timeout(effectiveTimeout);
    } finally {
      st.pending.remove(id);
    }
  }

  Future<P2pApiResponse> sendApiRequest({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
    Future<void>? cancelFuture,
  }) async {
    return sendRequest(
      channel: P2pRtcChannel.api,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
      cancelFuture: cancelFuture,
    );
  }

  Future<P2pApiResponse> sendFileRequest({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
    Future<void>? cancelFuture,
  }) async {
    return sendRequest(
      channel: P2pRtcChannel.file,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
      cancelFuture: cancelFuture,
    );
  }

  Future<P2pApiResponse> sendVideoRequest({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
    Future<void>? cancelFuture,
  }) async {
    return sendRequest(
      channel: P2pRtcChannel.video,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
      cancelFuture: cancelFuture,
    );
  }

  Future<P2pApiStreamResponse> sendRequestStream({
    required P2pRtcChannel channel,
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
  }) async {
    final st = _requireChannel(channel);
    final dc = st.dc;
    await st.ready.future.timeout(const Duration(seconds: 15));
    if (dc.state != RTCDataChannelState.RTCDataChannelOpen) {
      throw Exception('p2p_dc_not_open');
    }
    final prefix = st.prefix;

    Future<void> waitDrain() async {
      final startedAt = DateTime.now();
      while (true) {
        // 每轮重新取上限：竞争状态与 api/file 让路窗口都会动态改变上限
        final limit = _bulkSendDrainLimit(
          channel,
          _streamSendDrainLimitBytes(channel),
        );
        if ((dc.bufferedAmount ?? 0) <= limit) return;
        if (DateTime.now().difference(startedAt) >
            const Duration(seconds: 30)) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final id =
        '${DateTime.now().microsecondsSinceEpoch}_${_idRandom.nextInt(1 << 30)}';

    Timer? flowPauseTimer;
    bool flowPaused = false;
    void sendFlow(String action) {
      try {
        if (dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
        _sendControlMessage(st, {
          'type': '$prefix:flow',
          'id': id,
          'action': action,
        });
      } catch (_) {}
    }

    late void Function() cancel;
    final controller = StreamController<Uint8List>(
      sync: true,
      onCancel: () {
        try {
          flowPauseTimer?.cancel();
        } catch (_) {}
        try {
          cancel();
        } catch (_) {}
      },
      onListen: () {
        try {
          flowPauseTimer?.cancel();
        } catch (_) {}
        if (flowPaused) {
          flowPaused = false;
          sendFlow('resume');
        }
      },
      onPause: () {
        flowPauseTimer?.cancel();
        if (flowPaused) return;
        flowPauseTimer = Timer(const Duration(seconds: 3), () {
          if (flowPaused) return;
          flowPaused = true;
          sendFlow('pause');
        });
      },
      onResume: () {
        flowPauseTimer?.cancel();
        if (flowPaused) {
          flowPaused = false;
          sendFlow('resume');
        }
      },
    );
    final start = Completer<_StreamStart>();
    st.pendingStreams[id] = _PendingStream(
      controller: controller,
      start: start,
    );

    final safeHeaders = <String, String>{};
    headers.forEach((k, v) {
      final key = k.trim();
      if (key.isEmpty) return;
      final lower = key.toLowerCase();
      if (lower == 'host' || lower == 'content-length') return;
      safeHeaders[key] = v;
    });

    void cancelInternal() {
      final pst = st.pendingStreams.remove(id);
      if (pst == null) return;
      try {
        if (dc.state == RTCDataChannelState.RTCDataChannelOpen) {
          _sendControlMessage(st, {'type': '$prefix:cancel', 'id': id});
        }
      } catch (_) {}
      if (!pst.start.isCompleted) {
        pst.start.completeError(Exception('p2p_canceled'));
      }
      _failP2pStreamBody(pst.controller, Exception('p2p_canceled'));
    }

    cancel = cancelInternal;

    try {
      if (channel == P2pRtcChannel.api || channel == P2pRtcChannel.file) {
        final t0 = DateTime.now().millisecondsSinceEpoch;
        await _yieldBulkBuffersBeforeHighPriorityControlSend();
        if (kDebugMode) {
          _dbgApiTiming[id] = [t0, DateTime.now().millisecondsSinceEpoch, 0];
          _dbgApiPath[id] = path;
        }
      }
      final rawBody = bodyBytes is Uint8List
          ? bodyBytes
          : Uint8List.fromList(bodyBytes);
      if (rawBody.isNotEmpty) {
        await waitDrain();
        _sendControlMessage(st, {
          'type': '$prefix:req:begin',
          'id': id,
          'method': method,
          'path': path,
          'headers': safeHeaders,
          'length': rawBody.length,
        });
        final idBuf = utf8.encode(id);
        if (idBuf.length > 255) {
          throw Exception('p2p_req_id_too_long');
        }
        final idLen = idBuf.length;
        final header = Uint8List(2 + idLen);
        header[0] = 0x01;
        header[1] = idLen;
        header.setRange(2, header.length, idBuf);

        final chunkSize = _bodyChunkSize(channel);
        var chunkCount = 0;
        int offset = 0;
        while (offset < rawBody.length) {
          final end = min(offset + chunkSize, rawBody.length);
          final piece = Uint8List.sublistView(rawBody, offset, end);
          await waitDrain();
          final packet = Uint8List(header.length + piece.length);
          packet.setAll(0, header);
          packet.setRange(header.length, packet.length, piece);
          st.txPackets += 1;
          st.txBytes += packet.length;
          st.txBinaryPackets += 1;
          st.txBinaryBytes += packet.length;
          st.lastTxAtMs = DateTime.now().millisecondsSinceEpoch;
          dc.send(RTCDataChannelMessage.fromBinary(packet));
          offset = end;
          chunkCount++;
          if (_hasHighPriorityContention() && _isBulkChannel(channel)) {
            if (chunkCount % 8 == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 1));
            }
          }
        }
        await waitDrain();
        _sendControlMessage(st, {'type': '$prefix:req:end', 'id': id});
      } else {
        await waitDrain();
        _sendControlMessage(st, {
          'type': '$prefix:req',
          'id': id,
          'method': method,
          'path': path,
          'headers': safeHeaders,
        });
      }
    } catch (_) {
      st.pending.remove(id);
      st.pendingChunks.remove(id);
      st.pendingStreams.remove(id);
      _failP2pStreamBody(controller, Exception('p2p_stream_send_failed'));
      rethrow;
    }

    final effectiveTimeout = timeout ?? const Duration(minutes: 5);
    _StreamStart started;
    try {
      final startTimeout = effectiveTimeout < const Duration(seconds: 15)
          ? effectiveTimeout
          : const Duration(seconds: 15);
      started = await start.future.timeout(startTimeout);
    } on TimeoutException {
      cancelInternal();
      throw Exception('p2p_dc_error_start_timeout');
    } catch (e) {
      cancelInternal();
      rethrow;
    }

    return P2pApiStreamResponse(
      status: started.status,
      headers: started.headers,
      stream: controller.stream,
      cancel: cancelInternal,
    );
  }

  Future<P2pApiStreamResponse> sendApiRequestStream({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
  }) async {
    return sendRequestStream(
      channel: P2pRtcChannel.api,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
    );
  }

  Future<P2pApiStreamResponse> sendFileRequestStream({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
  }) async {
    return sendRequestStream(
      channel: P2pRtcChannel.file,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
    );
  }

  Future<P2pApiStreamResponse> sendVideoRequestStream({
    required String method,
    required String path,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    Duration? timeout,
  }) async {
    return sendRequestStream(
      channel: P2pRtcChannel.video,
      method: method,
      path: path,
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout,
    );
  }

  Future<void> close() async {
    _closedByUs = true;
    _apiHeartbeatTimer?.cancel();
    _apiHeartbeatTimer = null;
    _downloadResumeTimer?.cancel();
    _downloadResumeTimer = null;
    _downloadPausedForYield = false;
    _dbgRateTimer?.cancel();
    _dbgRateTimer = null;

    final pc = _pc;
    _pc = null;

    final channels = Map<P2pRtcChannel, _RtcChannelState>.from(_channels);
    _channels.clear();

    // 各数据通道相互独立，并行关闭；仍需全部关闭完成后再销毁 peerConnection
    await Future.wait(
      channels.values.map((st) async {
        try {
          // 必须 await 数据通道关闭完成后再销毁 peerConnection：
          // RTCDataChannelNative.close() 在发送 dataChannelClose 前还会 await
          // 流关闭/事件订阅取消；若不 await，pc.dispose() 的消息会先到达原生层，
          // 导致 dataChannelClose 报 peerConnection is null 且异常未捕获
          await st.dc.close().timeout(const Duration(seconds: 2));
        } catch (_) {}
      }),
    );

    for (final st in channels.values) {
      if (!st.ready.isCompleted) {
        st.ready.completeError(Exception('p2p_closed'));
      }
      final pending = List<Completer<P2pApiResponse>>.from(st.pending.values);
      for (final c in pending) {
        if (!c.isCompleted) c.completeError(Exception('p2p_closed'));
      }
      final pendingStreams = List<_PendingStream>.from(
        st.pendingStreams.values,
      );
      for (final pst in pendingStreams) {
        if (!pst.start.isCompleted) {
          pst.start.completeError(Exception('p2p_closed'));
        }
        _failP2pStreamBody(pst.controller, Exception('p2p_closed'));
      }
      final tunnels = List<_P2pRtcWebSocketChannel>.from(st.wsTunnels.values);
      for (final ch in tunnels) {
        ch._handleRemoteClose(1001, 'p2p_closed');
      }
    }

    if (pc != null) {
      try {
        await pc.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        await pc.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
  }
}

class _PendingChunk {
  _PendingChunk({
    required this.completer,
    required this.status,
    required this.headers,
    required this.builder,
    required this.length,
  });

  final Completer<P2pApiResponse> completer;
  final int status;
  final Map<String, String> headers;
  final BytesBuilder builder;
  final int length;
  int chunkAckPendingBytes = 0;
  bool chunkAckScheduled = false;
  int lastAckSentMs = 0;
}

class _StreamStart {
  _StreamStart({required this.status, required this.headers});

  final int status;
  final Map<String, String> headers;
}

class _PendingStream {
  _PendingStream({required this.controller, required this.start});

  final StreamController<Uint8List> controller;
  final Completer<_StreamStart> start;
  int ackPendingBytes = 0;
  bool ackScheduled = false;
  int lastAckSentMs = 0;
}

class _RtcChannelState {
  final P2pRtcChannel channel;
  final String prefix;
  final RTCDataChannel dc;
  final Completer<void> ready;
  final Map<String, Completer<P2pApiResponse>> pending = {};
  final Map<String, _PendingChunk> pendingChunks = {};
  final Map<String, _PendingStream> pendingStreams = {};
  final Map<String, _P2pRtcWebSocketChannel> wsTunnels = {};
  Future<void> rxQueue = Future<void>.value();
  int txPackets = 0;
  int txBytes = 0;
  int rxPackets = 0;
  int rxBytes = 0;
  int txBinaryPackets = 0;
  int txBinaryBytes = 0;
  int txTextPackets = 0;
  int txTextBytes = 0;
  int rxBinaryPackets = 0;
  int rxBinaryBytes = 0;
  int rxTextPackets = 0;
  int rxTextBytes = 0;
  int lastTxAtMs = 0;
  int lastRxAtMs = 0;
  String? cachedChunkId;
  Uint8List? cachedChunkIdBytes;
  bool supportsChunkBinaryV2 = false;

  _RtcChannelState({
    required this.channel,
    required this.prefix,
    required this.dc,
    required this.ready,
  });
}

class _IntRef {
  _IntRef(this.value);
  int value;
}

class _P2pRtcWebSocketChannel
    with StreamChannelMixin
    implements WebSocketChannel {
  _P2pRtcWebSocketChannel({
    required this.id,
    required this.prefix,
    required this.sendJson,
    required this.onClose,
  }) : _delegate = StreamController<dynamic>(sync: true),
       _incoming = StreamController<dynamic>(sync: true),
       _ready = Completer<void>() {
    sink = _P2pRtcWebSocketSink(
      _delegate.sink,
      onAdd: _handleOutgoingAdd,
      onClose: (code, reason) => _closeLocal(code, reason),
    );
  }

  final String id;
  final String prefix;
  final void Function(Map<String, dynamic>) sendJson;
  final void Function() onClose;

  final StreamController<dynamic> _delegate;
  final StreamController<dynamic> _incoming;
  final Completer<void> _ready;
  final List<dynamic> _pendingOutgoing = <dynamic>[];
  bool _closed = false;

  @override
  String? protocol;

  @override
  int? closeCode;

  @override
  String? closeReason;

  @override
  Future<void> get ready => _ready.future;

  @override
  Stream get stream => _incoming.stream;

  @override
  late final WebSocketSink sink;

  void _sendOpen(String path, Map<String, String> headers) {
    if (_closed) return;
    sendJson({
      'type': '$prefix:ws:open',
      'id': id,
      'path': path,
      'headers': headers,
    });
  }

  void _handleOutgoingAdd(dynamic data) {
    if (_closed) return;
    if (!_ready.isCompleted) {
      _pendingOutgoing.add(data);
      return;
    }
    final payload = data is String ? data : jsonEncode(data);
    try {
      sendJson({'type': '$prefix:ws:send', 'id': id, 'data': payload});
    } catch (_) {}
  }

  void _flushPending() {
    if (_closed) return;
    if (!_ready.isCompleted) return;
    if (_pendingOutgoing.isEmpty) return;
    final list = List<dynamic>.from(_pendingOutgoing);
    _pendingOutgoing.clear();
    for (final m in list) {
      _handleOutgoingAdd(m);
    }
  }

  void _handleOpenOk() {
    if (_closed) return;
    if (!_ready.isCompleted) _ready.complete();
    _flushPending();
  }

  void _handleOpenError(String error) {
    if (_closed) return;
    if (!_ready.isCompleted) _ready.completeError(Exception(error));
    _closeLocal(1011, error);
  }

  void _handleMessage(String data) {
    if (_closed) return;
    _incoming.add(data);
  }

  void _handleRemoteError(String error) {
    if (_closed) return;
    if (!_ready.isCompleted) _ready.completeError(Exception(error));
    _closeLocal(1011, error);
  }

  void _handleRemoteClose(int? code, String? reason) {
    closeCode = code;
    closeReason = reason;
    _finalizeClose();
  }

  Future<void> _closeLocal(int? code, String? reason) async {
    if (_closed) return;
    try {
      sendJson({'type': '$prefix:ws:close', 'id': id});
    } catch (_) {}
    closeCode ??= code;
    closeReason ??= reason;
    _finalizeClose();
  }

  void _finalizeClose() {
    if (_closed) return;
    _closed = true;
    onClose();
    try {
      _incoming.close();
    } catch (_) {}
    try {
      _delegate.close();
    } catch (_) {}
  }
}

class _P2pRtcWebSocketSink extends DelegatingStreamSink<dynamic>
    implements WebSocketSink {
  _P2pRtcWebSocketSink(
    super.sink, {
    required void Function(dynamic data) onAdd,
    required Future<void> Function(int? code, String? reason) onClose,
  }) : _onAdd = onAdd,
       _onClose = onClose;

  final void Function(dynamic data) _onAdd;
  final Future<void> Function(int? code, String? reason) _onClose;

  @override
  void add(dynamic data) {
    _onAdd(data);
  }

  @override
  Future addStream(Stream stream) async {
    await for (final data in stream) {
      _onAdd(data);
    }
  }

  @override
  Future close([int? closeCode, String? closeReason]) {
    return _onClose(closeCode, closeReason);
  }
}
