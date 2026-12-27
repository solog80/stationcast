import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../utils/log.dart';

/// Authenticated client for writing broadcast config (TV + radio) through the
/// SaltMedia Dart BFF. The phone proves identity with its Firebase ID token;
/// the BFF stores the document in the mesh with a service-role key.
class BroadcastConfigBff {
  BroadcastConfigBff({String? baseUrl, http.Client? client})
    : _baseUrl = baseUrl ?? 'https://edge.solofx.net',
      _client = client ?? http.Client();

  /// Shared client for config reads so Presets, Encoder, ReturnFeed and
  /// Recording all await the same initial HTTP request.
  static final BroadcastConfigBff shared = BroadcastConfigBff();

  final String _baseUrl;
  final http.Client _client;

  static const _endpoint = '/api/v1/bff/broadcast/config';

  Map<String, dynamic>? _cachedConfig;
  String? _cachedUid;
  Future<Map<String, dynamic>?>? _configInFlight;

  Future<Map<String, String>?> _authHeaders({bool forceRefresh = false}) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return null;
    try {
      final token = await user.getIdToken(forceRefresh);
      if (token == null || token.isEmpty) return null;
      return {'Authorization': 'Bearer $token', 'Accept': 'application/json'};
    } catch (e) {
      log('[BffConfig] token error: $e');
      return null;
    }
  }

  /// Fetches `{tv, radio}` for the signed-in device. Concurrent callers share
  /// one request; successful results are cached for the app session.
  Future<Map<String, dynamic>?> fetchConfig({bool force = false}) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return Future.value(null);
    if (_cachedUid != uid) {
      _cachedUid = uid;
      _cachedConfig = null;
      _configInFlight = null;
    }
    if (!force && _cachedConfig != null) {
      return Future.value(_cachedConfig);
    }
    if (!force && _configInFlight != null) return _configInFlight!;

    late final Future<Map<String, dynamic>?> future;
    future = _fetchConfigRemote()
        .then((data) {
          if (data != null) {
            _cachedConfig = data;
            _cachedUid = uid;
          }
          return data;
        })
        .whenComplete(() {
          if (identical(_configInFlight, future)) _configInFlight = null;
        });
    _configInFlight = future;
    return future;
  }

  Future<Map<String, dynamic>?> _fetchConfigRemote() async {
    final headers = await _authHeaders();
    if (headers == null) return null;
    try {
      final res = await _client
          .get(Uri.parse('$_baseUrl$_endpoint'), headers: headers)
          .timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) {
        log('[BffConfig] fetch status ${res.statusCode}');
        return null;
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final data = body['data'];
      if (data is Map<String, dynamic>) return data;
      if (data is Map) return data.cast<String, dynamic>();
      return const {};
    } catch (e) {
      log('[BffConfig] fetch error: $e');
      return null;
    }
  }

  Future<Map<String, dynamic>?> fetchTv() async {
    final config = await fetchConfig();
    final tv = config?['tv'];
    if (tv is Map<String, dynamic>) return tv;
    if (tv is Map) return tv.cast<String, dynamic>();
    return null;
  }

  Future<bool> saveTv(Map<String, Object?> tv) => _save({'tv': tv});

  Future<bool> saveRadio(Map<String, Object?> radio) => _save({'radio': radio});

  /// Mirrors live status into the mesh `broadcast_status` table.
  Future<bool> reportStatus(Map<String, Object?> status) async {
    var headers = await _authHeaders();
    if (headers == null) return false;
    try {
      var res = await _client
          .post(
            Uri.parse('$_baseUrl/api/v1/bff/broadcast/status'),
            headers: {...headers, 'Content-Type': 'application/json'},
            body: jsonEncode(status),
          )
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 401) {
        headers = await _authHeaders(forceRefresh: true);
        if (headers != null) {
          res = await _client
              .post(
                Uri.parse('$_baseUrl/api/v1/bff/broadcast/status'),
                headers: {...headers, 'Content-Type': 'application/json'},
                body: jsonEncode(status),
              )
              .timeout(const Duration(seconds: 6));
        }
      }
      if (res.statusCode != 200) {
        log('[BffConfig] status ${res.statusCode}: ${res.body}');
        return false;
      }
      return true;
    } catch (e) {
      log('[BffConfig] status error: $e');
      return false;
    }
  }

  /// Checks the server-side availability signal for a return-feed WHEP URL.
  /// Returns null when the signal endpoint cannot be reached.
  Future<bool?> fetchReturnFeedReady(String whepUrl) async {
    var headers = await _authHeaders();
    if (headers == null) return null;
    final uri = Uri.parse('$_baseUrl/api/v1/bff/return-feed/status')
        .replace(queryParameters: {'url': whepUrl});
    try {
      var res = await _client
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 401) {
        headers = await _authHeaders(forceRefresh: true);
        if (headers == null) return null;
        res = await _client
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 6));
      }
      if (res.statusCode != 200) {
        log('[BffConfig] return-feed status ${res.statusCode}: ${res.body}');
        return null;
      }
      final body = jsonDecode(res.body);
      if (body is Map && body['ready'] is bool) {
        return body['ready'] as bool;
      }
      return null;
    } catch (e) {
      log('[BffConfig] return-feed status error: $e');
      return null;
    }
  }

  Future<bool> _save(Map<String, Object?> patch) async {
    final headers = await _authHeaders();
    if (headers == null) return false;
    try {
      final res = await _client
          .post(
            Uri.parse('$_baseUrl$_endpoint'),
            headers: {...headers, 'Content-Type': 'application/json'},
            body: jsonEncode(patch),
          )
          .timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) {
        log('[BffConfig] save status ${res.statusCode}: ${res.body}');
        return false;
      }
      log('[BffConfig] saved ${patch.keys.join(',')} remotely');
      // A write can change tv/radio; drop the boot cache so a later reader
      // gets the authoritative row. Realtime handles most live updates.
      _cachedConfig = null;
      return true;
    } catch (e) {
      log('[BffConfig] save error: $e');
      return false;
    }
  }
}

final broadcastConfigBffProvider = Provider<BroadcastConfigBff>(
  (ref) => BroadcastConfigBff(),
);
