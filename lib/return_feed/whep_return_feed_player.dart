import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

import '../models/return_feed_config.dart';
import '../utils/log.dart';
import 'return_feed_player.dart';

/// WHEP (WebRTC-HTTP Egress Protocol) return-feed player.
///
/// One peer connection carries both video and the talkback audio track, so
/// unmuting this player is enough for talkback; no second SRT socket is opened.
class WhepReturnFeedPlayer implements ReturnFeedPlayer {
  final _state = StreamController<ReturnFeedState>.broadcast();
  final _renderer = RTCVideoRenderer();
  final _client = http.Client();

  RTCPeerConnection? _pc;
  MediaStream? _remoteStream;
  MediaStreamTrack? _remoteAudioTrack;
  String? _sessionUrl;
  String _offerIceUfrag = '';
  String _offerIcePwd = '';
  List<String> _offerMedias = <String>[];
  List<RTCIceCandidate> _pendingIceCandidates = <RTCIceCandidate>[];
  static final Map<String, List<Map<String, dynamic>>> _iceServerCache = {};
  static final Map<String, DateTime> _iceServerCachedAt = {};
  bool _muted = true;
  bool _disposed = false;
  bool _rendererReady = false;
  Timer? _connectTimeout;
  Timer? _frameWatchdog;
  int? _lastVideoBytes;
  int _stalledTicks = 0;

  @override
  Future<void> open(
    String url, {
    int latencyMs = 500,
    bool muted = true,
    String? srtPassphrase,
    SrtSenderMode srtSenderMode = SrtSenderMode.caller,
    int maxHeight = 0,
  }) async {
    log('[WhepPlayer] open url=$url muted=$muted');
    _muted = muted;
    _state.add(ReturnFeedState.buffering);

    try {
      await _closePeer();
      final iceServersFuture = _fetchIceServers(url);
      if (!_rendererReady) {
        await _renderer.initialize();
        _rendererReady = true;
      }
      final iceServers = await iceServersFuture;
      final pc = await createPeerConnection({
        'iceServers': iceServers,
        'sdpSemantics': 'unified-plan',
      });
      _pc = pc;
      _offerIceUfrag = '';
      _offerIcePwd = '';
      _offerMedias = <String>[];
      _pendingIceCandidates = <RTCIceCandidate>[];

      pc.onIceCandidate = (candidate) {
        if (_disposed || _pc != pc) return;
        final value = candidate.candidate;
        if (value == null || value.isEmpty) return;
        final session = _sessionUrl;
        if (session == null || session.isEmpty) {
          _pendingIceCandidates.add(candidate);
        } else {
          unawaited(_sendIceCandidate(candidate));
        }
      };

      pc.onTrack = (RTCTrackEvent event) {
        if (_disposed) return;
        log('[WhepPlayer] onTrack ${event.track.kind}');
        if (event.track.kind == 'audio') {
          _remoteAudioTrack = event.track;
          _applyMute();
        }
        if (event.streams.isNotEmpty) {
          _remoteStream = event.streams.first;
          _renderer.srcObject = _remoteStream;
        }
        if (event.track.kind == 'video') {
          _startFrameWatchdog(pc);
          _state.add(ReturnFeedState.playing);
        }
      };
      pc.onConnectionState = (RTCPeerConnectionState state) {
        log('[WhepPlayer] connection=$state');
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state ==
                RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          _state.add(ReturnFeedState.error);
        }
      };

      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );

      final offer = await pc.createOffer();
      final offerSdp = offer.sdp;
      if (offerSdp != null && offerSdp.isNotEmpty) {
        _parseOfferSdp(offerSdp);
      }
      await pc.setLocalDescription(offer);
      final local = await pc.getLocalDescription();
      final localSdp = local?.sdp;
      if (localSdp == null || localSdp.isEmpty) {
        throw StateError('WHEP offer SDP is empty');
      }
      if (_offerIceUfrag.isEmpty || _offerIcePwd.isEmpty) {
        _parseOfferSdp(localSdp);
      }

      // Publish the offer immediately and trickle ICE candidates with PATCH.
      // Waiting for ICE gathering here cost up to 4 seconds per open.
      final response = await _client
          .post(
            Uri.parse(url),
            headers: const {
              'Content-Type': 'application/sdp',
              'Accept': 'application/sdp',
            },
            body: localSdp,
          )
          .timeout(const Duration(seconds: 12));

      log('[WhepPlayer] WHEP POST ${response.statusCode}');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError('WHEP HTTP ${response.statusCode}: ${response.body}');
      }
      final location = response.headers['location'];
      if (location != null && location.isNotEmpty) {
        _sessionUrl = _resolveSessionUrl(url, location);
      }

      await pc.setRemoteDescription(
        RTCSessionDescription(response.body, 'answer'),
      );

      final pending = List<RTCIceCandidate>.of(_pendingIceCandidates);
      _pendingIceCandidates.clear();
      for (final candidate in pending) {
        unawaited(_sendIceCandidate(candidate));
      }

      if (Platform.isAndroid) {
        await Helper.setSpeakerphoneOn(true);
      }
      _applyMute();

      _connectTimeout?.cancel();
      _connectTimeout = Timer(const Duration(seconds: 12), () {
        if (!_disposed && _remoteStream == null) {
          log('[WhepPlayer] no remote track after 12s');
          _state.add(ReturnFeedState.error);
        }
      });
    } catch (e) {
      log('[WhepPlayer] open failed: $e');
      _state.add(ReturnFeedState.error);
      rethrow;
    }
  }

  String _resolveSessionUrl(String baseUrl, String location) {
    final base = Uri.parse(baseUrl);
    final resolved = base.resolve(location);
    // live.salttvug.com proxies /whep/ to MediaMTX with the prefix stripped,
    // and MediaMTX returns an absolute-path Location without that prefix.
    if (location.startsWith('/') &&
        !location.startsWith('//') &&
        base.path.startsWith('/whep/') &&
        !resolved.path.startsWith('/whep/')) {
      return base
          .replace(path: '/whep${resolved.path}', query: '', fragment: '')
          .toString();
    }
    return resolved.toString();
  }

  void _startFrameWatchdog(RTCPeerConnection pc) {
    _frameWatchdog?.cancel();
    _lastVideoBytes = null;
    _stalledTicks = 0;
    _frameWatchdog = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_disposed || _pc != pc) return;
      try {
        final stats = await pc.getStats();
        int? bytes;
        for (final report in stats) {
          if (report.type != 'inbound-rtp') continue;
          final values = report.values;
          final kind = values['kind'] ?? values['mediaType'];
          if (kind != 'video') continue;
          final received = values['bytesReceived'];
          if (received is num) bytes = (bytes ?? 0) + received.toInt();
        }
        if (bytes == null) return;
        if (_lastVideoBytes == null) {
          _lastVideoBytes = bytes;
          _stalledTicks = 0;
          return;
        }
        if (bytes > _lastVideoBytes!) {
          _lastVideoBytes = bytes;
          _stalledTicks = 0;
          return;
        }
        _stalledTicks++;
        if (_stalledTicks >= 3) {
          log('[WhepPlayer] video stalled for ${_stalledTicks}s');
          _frameWatchdog?.cancel();
          _frameWatchdog = null;
          if (!_disposed) _state.add(ReturnFeedState.error);
        }
      } catch (e) {
        log('[WhepPlayer] frame watchdog stats failed: $e');
      }
    });
  }

  void _parseOfferSdp(String sdp) {
    final medias = <String>[];
    var ufrag = '';
    var pwd = '';
    for (final line in sdp.split('\r\n')) {
      if (line.startsWith('m=')) {
        medias.add(line.substring(2));
      } else if (ufrag.isEmpty && line.startsWith('a=ice-ufrag:')) {
        ufrag = line.substring('a=ice-ufrag:'.length);
      } else if (pwd.isEmpty && line.startsWith('a=ice-pwd:')) {
        pwd = line.substring('a=ice-pwd:'.length);
      }
    }
    _offerIceUfrag = ufrag;
    _offerIcePwd = pwd;
    _offerMedias = medias;
  }

  String? _buildIceFragment(List<RTCIceCandidate> candidates) {
    if (_offerMedias.isEmpty ||
        _offerIceUfrag.isEmpty ||
        _offerIcePwd.isEmpty) {
      return null;
    }
    final byMedia = <int, List<String>>{};
    for (final candidate in candidates) {
      final raw = candidate.candidate;
      if (raw == null || raw.isEmpty) continue;
      final mid = candidate.sdpMLineIndex ??
          int.tryParse(candidate.sdpMid ?? '') ??
          0;
      final value = raw.startsWith('a=') ? raw.substring(2) : raw;
      byMedia.putIfAbsent(mid, () => <String>[]).add(value);
    }
    if (byMedia.isEmpty) return null;
    final buffer = StringBuffer()
      ..write('a=ice-ufrag:$_offerIceUfrag\r\n')
      ..write('a=ice-pwd:$_offerIcePwd\r\n');
    for (var i = 0; i < _offerMedias.length; i++) {
      final list = byMedia[i];
      if (list == null || list.isEmpty) continue;
      buffer
        ..write('m=${_offerMedias[i]}\r\n')
        ..write('a=mid:$i\r\n');
      for (final candidate in list) {
        buffer.write('a=$candidate\r\n');
      }
    }
    return buffer.toString();
  }

  Future<void> _sendIceCandidate(RTCIceCandidate candidate) async {
    final session = _sessionUrl;
    if (session == null || session.isEmpty) {
      _pendingIceCandidates.add(candidate);
      return;
    }
    final fragment = _buildIceFragment(<RTCIceCandidate>[candidate]);
    if (fragment == null) return;
    try {
      final res = await _client
          .patch(
            Uri.parse(session),
            headers: const {
              'Content-Type': 'application/trickle-ice-sdpfrag',
              'If-Match': '*',
            },
            body: fragment,
          )
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 204 && res.statusCode != 200) {
        log('[WhepPlayer] ICE PATCH HTTP ${res.statusCode}');
      }
    } catch (e) {
      log('[WhepPlayer] ICE PATCH failed: $e');
    }
  }

  Future<List<Map<String, dynamic>>> _fetchIceServers(String whepUrl) async {
    final uri = Uri.parse(whepUrl);
    final cacheKey = '${uri.scheme}://${uri.authority}';
    final cachedAt = _iceServerCachedAt[cacheKey];
    final cached = _iceServerCache[cacheKey];
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(minutes: 5)) {
      return cached.map((e) => Map<String, dynamic>.from(e)).toList();
    }
    final servers = <Map<String, dynamic>>[
      {'urls': 'stun:stun.l.google.com:19302'},
    ];
    try {
      final request = http.Request('OPTIONS', Uri.parse(whepUrl));
      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 6));
      final link = response.headers['link'] ?? '';
      final re = RegExp(
        r'<([^>]+)>;\s*rel="ice-server"(?:;\s*username="([^"]+)")?(?:;\s*credential="([^"]+)")?',
      );
      for (final match in re.allMatches(link)) {
        final server = <String, dynamic>{'urls': match.group(1)};
        if (match.group(2) != null && match.group(2)!.isNotEmpty) {
          server['username'] = match.group(2);
          server['credential'] = match.group(3);
        }
        servers.add(server);
      }
      log(
        '[WhepPlayer] ICE servers: ${servers.length} (${link.isNotEmpty ? 'Link' : 'default'})',
      );
    } catch (e) {
      log('[WhepPlayer] ICE discovery failed: $e');
    }
    if (servers.length > 1) {
      _iceServerCache[cacheKey] =
          servers.map((e) => Map<String, dynamic>.from(e)).toList();
      _iceServerCachedAt[cacheKey] = DateTime.now();
    }
    return servers;
  }

  void _applyMute() {
    try {
      _remoteAudioTrack?.enabled = !_muted;
    } catch (e) {
      log('[WhepPlayer] set audio enabled failed: $e');
    }
  }

  @override
  Future<void> stop() async {
    _connectTimeout?.cancel();
    _connectTimeout = null;
    await _closePeer();
    _state.add(ReturnFeedState.idle);
  }

  Future<void> _closePeer() async {
    _frameWatchdog?.cancel();
    _frameWatchdog = null;
    _lastVideoBytes = null;
    _stalledTicks = 0;
    final pc = _pc;
    _pc = null;
    _remoteAudioTrack = null;
    _remoteStream = null;
    _pendingIceCandidates = <RTCIceCandidate>[];
    if (pc != null) {
      try {
        await pc.close().timeout(const Duration(milliseconds: 800));
      } catch (_) {}
      try {
        await pc.dispose().timeout(const Duration(milliseconds: 800));
      } catch (_) {}
    }
    if (_rendererReady) {
      _renderer.srcObject = null;
    }
    final session = _sessionUrl;
    _sessionUrl = null;
    if (session != null && session.isNotEmpty) {
      try {
        await _client
            .delete(Uri.parse(session))
            .timeout(const Duration(milliseconds: 800));
      } catch (_) {}
    }
  }

  @override
  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _applyMute();
  }

  @override
  Widget buildVideo(BuildContext context) {
    return RTCVideoView(
      _renderer,
      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
    );
  }

  @override
  Stream<ReturnFeedState> get stateStream => _state.stream;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _connectTimeout?.cancel();
    _connectTimeout = null;
    await _closePeer();
    _client.close();
    if (_rendererReady) {
      try {
        await _renderer.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
      _rendererReady = false;
    }
    await _state.close();
  }
}
