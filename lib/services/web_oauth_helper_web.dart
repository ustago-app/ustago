// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'dart:math';

class WebOAuthHelper {
  static const String _storageKey = 'ustago_tiktok_oauth_state';

  static String createOAuthState() {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rng = Random.secure();
    final state = List.generate(24, (_) => chars[rng.nextInt(chars.length)]).join();
    try {
      html.window.sessionStorage[_storageKey] = state;
    } catch (_) {}
    return state;
  }

  static bool verifyOAuthState(String? state) {
    if (state == null || state.isEmpty) return false;
    try {
      final expected = html.window.sessionStorage.remove(_storageKey);
      return expected != null && expected.isNotEmpty && expected == state;
    } catch (_) {
      return false;
    }
  }

  static void clearOAuthParamsFromUrl() {
    try {
      final uri = Uri.base;
      if (uri.queryParameters.containsKey('code') ||
          uri.queryParameters.containsKey('state') ||
          uri.queryParameters.containsKey('scopes')) {
        final cleanUrl = uri.replace(queryParameters: {}).toString().replaceAll(RegExp(r'\?$'), '');
        html.window.history.replaceState(null, '', cleanUrl);
      }
    } catch (_) {}
  }
}
