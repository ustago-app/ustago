import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

/// Növbəti Shorts fayllarını diskə yükləyir. Dekoder və Surface yaratmır.
/// Eyni anda yalnız BİR yükləmə gedir.
class ShortsCache {
  static const int _maxBytes = 30 * 1024 * 1024; // bir video
  static const int _maxFiles = 6;

  static final Directory _dir = Directory('${Directory.systemTemp.path}/shorts_cache');
  static List<MapEntry<String, String>> _wanted = []; // cacheKey -> mp4 URL
  static final Set<String> _failed = {}; // URL-lər
  static bool _running = false;
  static String? _activeKey;
  static http.Client? _client;

  static File _file(String key) => File('${_dir.path}/${md5.convert(utf8.encode(key))}.mp4');

  /// Yalnız TAM yüklənmiş fayl üçün controller qaytarır, yoxsa null.
  static VideoPlayerController? controllerFor(String key, VideoPlayerOptions options) {
    final f = _file(key);
    return f.existsSync() ? VideoPlayerController.file(f, videoPlayerOptions: options) : null;
  }

  static void discard(String key) {
    try {
      _file(key).deleteSync();
    } catch (_) {}
  }

  /// Siyahını əvəz edir; siyahıda olmayan aktiv yükləmə dayandırılır.
  static void prefetch(List<MapEntry<String, String>> wanted) {
    _wanted = wanted;
    if (_activeKey != null && !wanted.any((e) => e.key == _activeKey)) {
      _client?.close();
    }
    if (!_running) _run();
  }

  static Future<void> _run() async {
    _running = true;
    try {
      await _dir.create(recursive: true);
      while (true) {
        MapEntry<String, String>? next;
        for (final e in _wanted) {
          if (!_failed.contains(e.value) && !_file(e.key).existsSync()) {
            next = e;
            break;
          }
        }
        if (next == null) break;
        await _download(next.key, next.value);
        _evict();
      }
    } catch (e) {
      debugPrint('ShortsCache: $e');
    } finally {
      _running = false;
    }
  }

  static Future<void> _download(String key, String url) async {
    final part = File('${_file(key).path}.part');
    final client = http.Client();
    _client = client;
    _activeKey = key;
    IOSink? sink;
    try {
      final res = await client
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(const Duration(seconds: 8));
      final length = res.contentLength ?? 0;
      if (res.statusCode != 200 || length > _maxBytes) {
        throw HttpException('status ${res.statusCode}, $length bayt');
      }
      sink = part.openWrite();
      var received = 0;
      await sink.addStream(res.stream.timeout(const Duration(seconds: 8)).map((chunk) {
        received += chunk.length;
        if (received > _maxBytes) throw const HttpException('fayl çox böyükdür');
        return chunk;
      }));
      await sink.close();
      sink = null;
      if (received == 0 || (length > 0 && received != length)) {
        throw const HttpException('natamam fayl');
      }
      await part.rename(_file(_fileKey(key)).path);
    } catch (e) {
      // Swipe ilə ləğv edilibsə, "uğursuz" sayılmır.
      if (_wanted.any((w) => w.key == key)) {
        _failed.add(url);
        debugPrint('ShortsCache yükləmə alınmadı: $e');
      }
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (part.existsSync()) part.deleteSync();
      } catch (_) {}
      client.close();
      _client = null;
      _activeKey = null;
    }
  }

  static String _fileKey(String key) => key;

  static void _evict() {
    final keep = _wanted.map((e) => _file(e.key).path).toSet();
    final files = _dir.listSync().whereType<File>().where((f) => f.path.endsWith('.mp4')).toList()
      ..sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
    var extra = files.length - _maxFiles;
    for (final f in files) {
      if (extra <= 0) break;
      if (keep.contains(f.path)) continue;
      try {
        f.deleteSync();
        extra--;
      } catch (_) {}
    }
  }
}
