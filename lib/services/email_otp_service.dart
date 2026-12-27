import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

/// Signs into an existing Salt Media account with a 6-digit code emailed to
/// the user's address. The BFF verifies the code and returns a Firebase custom
/// token, which we exchange for a normal auth session.
class EmailOtpException implements Exception {
  final String message;

  const EmailOtpException(this.message);

  @override
  String toString() => message;
}

class EmailOtpService {
  EmailOtpService({String? baseUrl, http.Client? client})
      : _baseUrl =
            (baseUrl ?? 'https://edge.solofx.net').replaceAll(RegExp(r'/+$'), ''),
        _client = client ?? http.Client();

  final String _baseUrl;
  final http.Client _client;

  Future<void> requestCode(String email) async {
    final res = await _client
        .post(
          Uri.parse('$_baseUrl/api/v1/bff/auth/otp/request'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'email': email}),
        )
        .timeout(const Duration(seconds: 15));
    final body = _decode(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw EmailOtpException(
        body['message']?.toString() ?? 'Could not send a sign-in code',
      );
    }
  }

  Future<UserCredential> verifyCode(String email, String code) async {
    final res = await _client
        .post(
          Uri.parse('$_baseUrl/api/v1/bff/auth/otp/verify'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'email': email, 'code': code}),
        )
        .timeout(const Duration(seconds: 15));
    final body = _decode(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw EmailOtpException(
        body['message']?.toString() ?? 'Invalid or expired code',
      );
    }
    final token = body['customToken']?.toString() ?? '';
    if (token.isEmpty) {
      throw const EmailOtpException('Invalid or expired code');
    }
    return FirebaseAuth.instance.signInWithCustomToken(token);
  }

  Map<String, dynamic> _decode(http.Response response) {
    if (response.body.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {}
    return const {};
  }
}

final emailOtpServiceProvider = Provider<EmailOtpService>(
  (ref) => EmailOtpService(),
);
