import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Sends this package's own failures to Kerabie's public `/public/client-errors` endpoint so they show up in the
/// server logs. Never throws, never reports its own failures, and sends no bodies, headers or query strings.
class KerabieErrorReporter {
  KerabieErrorReporter._();

  static String? _baseUrl;
  static String? _widgetKey;
  static final Set<String> _seen = <String>{};
  static int _sent = 0;
  static const int _maxPerSession = 15;
  static bool _installed = false;

  static void configure({required String baseUrl, required String widgetKey}) {
    _baseUrl = baseUrl;
    _widgetKey = widgetKey;
  }

  static String _clip(String s, int n) => s.length > n ? s.substring(0, n) : s;

  static void report(String type, Object? error, {StackTrace? stack, String? context, String? url}) {
    final base = _baseUrl;
    if (base == null) return;
    final message = _clip('$error', 500);
    final key = '$type|$message';
    if (_sent >= _maxPerSession || !_seen.add(key)) return;
    _sent++;
    if (kDebugMode) debugPrint('[kerabie_helpdesk_flutter] $type: $message');
    final payload = <String, dynamic>{
      'source': 'flutter-sdk',
      'platform': _platform(),
      'type': type,
      'message': message,
      if (stack != null) 'stack': _clip('$stack', 4000),
      if (context != null) 'context': _clip(context, 300),
      if (url != null) 'url': _clip(url, 300),
      if (_widgetKey != null) 'widgetKey': _widgetKey,
    };
    unawaited(http
        .post(Uri.parse('$base/public/client-errors'), headers: {'Content-Type': 'application/json'}, body: jsonEncode(payload))
        .timeout(const Duration(seconds: 10))
        .then((_) {}, onError: (_) {}));
  }

  /// A failed REST call. 401/403 are expected (expired session) and skipped; no response, 5xx and any upload failure are sent.
  static void reportApiFailure(String method, String path, int? status, Object error, {bool upload = false}) {
    if (status == 401 || status == 403) return;
    if (!upload && status != null && status < 500) return;
    report(upload ? 'upload_failed' : 'api_failure', error, context: '$method ${status ?? 'no-response'}', url: path.split('?').first);
  }

  static String _platform() {
    try {
      return Platform.operatingSystem;
    } catch (_) {
      return 'unknown';
    }
  }

  /// Chains onto the app's existing handlers and only reports errors whose stack points at this package.
  static void install() {
    if (_installed) return;
    _installed = true;
    final prevFlutter = FlutterError.onError;
    FlutterError.onError = (details) {
      if ('${details.stack}'.contains('kerabie_helpdesk_flutter')) {
        report('flutter_error', details.exception, stack: details.stack, context: details.library);
      }
      if (prevFlutter != null) {
        prevFlutter(details);
      } else {
        FlutterError.presentError(details);
      }
    };
    final prevPlatform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      if ('$stack'.contains('kerabie_helpdesk_flutter')) report('unhandled_error', error, stack: stack);
      return prevPlatform?.call(error, stack) ?? false;
    };
  }
}
