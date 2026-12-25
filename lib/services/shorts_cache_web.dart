import 'package:video_player/video_player.dart';

class ShortsCache {
  static VideoPlayerController? controllerFor(String key, VideoPlayerOptions options) => null;
  static void prefetch(List<MapEntry<String, String>> wanted) {}
  static void discard(String key) {}
}
