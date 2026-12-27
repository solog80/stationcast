import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/auth_service.dart';
import '../services/email_otp_service.dart';
import '../theme/control_room_theme.dart';
import 'privacy_screen.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _otpCtrl = TextEditingController();
  bool _loading = false;
  bool _registering = false;
  bool _otpMode = false;
  bool _otpSent = false;
  bool _otpSending = false;
  bool _otpVerifying = false;
  String? _error;
  String? _otpInfo;

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _nameCtrl.dispose();
    _otpCtrl.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref
          .read(authServiceProvider)
          .signInWithEmail(_emailCtrl.text.trim(), _passwordCtrl.text);
    } on FirebaseAuthException catch (e) {
      setState(() => _error = e.message ?? 'Sign in failed');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _createAccount() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref
          .read(authServiceProvider)
          .createAccount(_emailCtrl.text.trim(), _passwordCtrl.text);
      await ref
          .read(authServiceProvider)
          .signInWithEmail(_emailCtrl.text.trim(), _passwordCtrl.text);
    } on FirebaseAuthException catch (e) {
      setState(() => _error = e.message ?? 'Registration failed');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _googleSignIn() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref.read(authServiceProvider).signInWithGoogle();
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _requestOtp() async {
    final email = _emailCtrl.text.trim();
    if (!email.contains('@')) {
      setState(() => _error = 'Enter a valid email');
      return;
    }
    setState(() {
      _otpSending = true;
      _error = null;
      _otpInfo = null;
    });
    try {
      await ref.read(emailOtpServiceProvider).requestCode(email);
      if (!mounted) return;
      setState(() {
        _otpSent = true;
        _otpCtrl.clear();
        _otpInfo =
            'If an account exists for that email, a sign-in code has been sent.';
      });
    } on EmailOtpException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not send a sign-in code');
    } finally {
      if (mounted) setState(() => _otpSending = false);
    }
  }

  Future<void> _verifyOtp() async {
    final email = _emailCtrl.text.trim();
    final code = _otpCtrl.text.trim();
    if (code.length != 6) {
      setState(() => _error = 'Enter the 6-digit code');
      return;
    }
    setState(() {
      _otpVerifying = true;
      _error = null;
    });
    try {
      await ref.read(emailOtpServiceProvider).verifyCode(email, code);
    } on EmailOtpException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Invalid or expired code');
    } finally {
      if (mounted) setState(() => _otpVerifying = false);
    }
  }

  void _toggleOtpMode() {
    setState(() {
      _otpMode = !_otpMode;
      _otpSent = false;
      _otpCtrl.clear();
      _error = null;
      _otpInfo = null;
    });
  }

  InputDecoration _fieldDecoration(String label) => InputDecoration(
        labelText: label,
        labelStyle: const TextStyle(color: Colors.white54),
        enabledBorder: const UnderlineInputBorder(
          borderSide: BorderSide(color: Colors.white24),
        ),
        focusedBorder: const UnderlineInputBorder(
          borderSide: BorderSide(color: ControlRoomColors.amber),
        ),
      );

  Widget _primaryButton({
    required String label,
    required VoidCallback? onPressed,
    required bool busy,
  }) {
    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: ControlRoomColors.amber,
          padding: const EdgeInsets.symmetric(vertical: 14),
        ),
        child: busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : Text(
                label,
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                ),
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final busy = _loading || _otpSending || _otpVerifying;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset('assets/images/Station_Cast_Logo.png', height: 80),
              const SizedBox(height: 16),
              const Text(
                'StationCast',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Sign in to sync your settings',
                style: TextStyle(color: Colors.white54, fontSize: 14),
              ),
              const SizedBox(height: 32),

              TextField(
                controller: _emailCtrl,
                decoration: _fieldDecoration('Email'),
                keyboardType: TextInputType.emailAddress,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 16),

              if (!_otpMode) ...[
                TextField(
                  controller: _passwordCtrl,
                  decoration: _fieldDecoration('Password'),
                  obscureText: true,
                  style: const TextStyle(color: Colors.white),
                ),
                if (_registering) ...[
                  const SizedBox(height: 16),
                  TextField(
                    controller: _nameCtrl,
                    decoration: _fieldDecoration('Display name'),
                    style: const TextStyle(color: Colors.white),
                  ),
                ],
              ] else if (_otpSent) ...[
                TextField(
                  controller: _otpCtrl,
                  decoration: _fieldDecoration('6-digit code'),
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  onChanged: (_) => setState(() {}),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    letterSpacing: 6,
                  ),
                ),
              ],

              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: const TextStyle(
                    color: ControlRoomColors.tallyRed,
                    fontSize: 13,
                  ),
                ),
              ],

              if (_otpMode && _otpInfo != null) ...[
                const SizedBox(height: 12),
                Text(
                  _otpInfo!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ],

              const SizedBox(height: 24),
              if (!_otpMode) ...[
                _primaryButton(
                  label: _registering ? 'CREATE ACCOUNT' : 'SIGN IN',
                  onPressed: busy
                      ? null
                      : (_registering ? _createAccount : _signIn),
                  busy: _loading,
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed:
                      busy ? null : () => setState(() => _registering = !_registering),
                  child: Text(
                    _registering
                        ? 'Already have an account? Sign in'
                        : 'Create an account',
                    style: const TextStyle(color: Colors.white54),
                  ),
                ),
              ] else if (!_otpSent) ...[
                _primaryButton(
                  label: 'EMAIL ME A CODE',
                  onPressed: busy ? null : _requestOtp,
                  busy: _otpSending,
                ),
              ] else ...[
                _primaryButton(
                  label: 'VERIFY & SIGN IN',
                  onPressed: (_otpVerifying || _otpCtrl.text.trim().length != 6)
                      ? null
                      : _verifyOtp,
                  busy: _otpVerifying,
                ),
                const SizedBox(height: 4),
                TextButton(
                  onPressed: busy ? null : _requestOtp,
                  child: Text(
                    _otpSending ? 'Resending...' : 'Resend code',
                    style: const TextStyle(color: Colors.white54),
                  ),
                ),
              ],

              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: busy ? null : _toggleOtpMode,
                  icon: Icon(
                    _otpMode
                        ? Icons.password_outlined
                        : Icons.mark_email_read_outlined,
                    color: ControlRoomColors.amber,
                  ),
                  label: Text(
                    _otpMode
                        ? 'Use password instead'
                        : 'Sign in with an email code',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: ControlRoomColors.amber),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),

              const Row(
                children: [
                  Expanded(child: Divider(color: Colors.white24)),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      'OR',
                      style: TextStyle(color: Colors.white38, fontSize: 12),
                    ),
                  ),
                  Expanded(child: Divider(color: Colors.white24)),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: busy ? null : _googleSignIn,
                  icon: const Icon(Icons.g_mobiledata, color: Colors.white),
                  label: const Text(
                    'Sign in with Google',
                    style: TextStyle(color: Colors.white),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const PrivacyScreen()),
                    ),
                    child: const Text(
                      'Privacy Policy',
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ),
                  const Text(' · ', style: TextStyle(color: Colors.white24)),
                  TextButton(
                    onPressed: () {},
                    child: const Text(
                      'Terms of Service',
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
