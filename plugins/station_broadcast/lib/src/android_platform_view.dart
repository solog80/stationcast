import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Cached result of the Android HCPP (Hybrid Composition++) check.
Future<bool>? _hcppSupported;

/// Whether Android platform views can use HCPP (`initHybridAndroidView`).
///
/// HCPP avoids the per-frame HWUI redraw cost of classic Hybrid Composition.
/// Requires Android 14+ with Vulkan; elsewhere callers fall back to
/// `initExpensiveAndroidView` (current behavior).
Future<bool> androidPlatformViewUsesHcpp() {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    return Future<bool>.value(false);
  }
  return _hcppSupported ??= _checkHcpp();
}

Future<bool> _checkHcpp() async {
  try {
    return await HybridAndroidViewController.checkIfSupported();
  } catch (_) {
    return false;
  }
}
