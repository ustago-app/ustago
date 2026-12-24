import 'dart:math';

class WebOAuthHelper {
  static String? _lastState;

  static String createOAuthState() {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rng = Random.secure();
    final state = List.generate(24, (_) => chars[rng.nextInt(chars.length)]).join();
    _lastState = state;
    return state;
  }

  static bool verifyOAuthState(String? state) {
    if (state == null || state.isEmpty || _lastState == null) return false;
    final ok = state == _lastState;
    _lastState = null;
    return ok;
  }

  static void clearOAuthParamsFromUrl() {}
}
