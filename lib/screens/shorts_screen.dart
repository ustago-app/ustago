import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:http/http.dart' as http;
import '../services/video_upload_service.dart';
import '../services/category_city_service.dart';
import '../services/shorts_social_service.dart';
import '../services/tiktok_service.dart';
import '../services/shorts_cache.dart';
import '../services/web_oauth_helper.dart';
import '../widgets/tiktok_embed_view.dart';

class ShortsScreen extends StatefulWidget {
  final int initialIndex;
  final ValueChanged<int>? onNavigateTab;
  final String? targetUserId;
  final Future<void> Function(Map<String, dynamic> artisanData)? onOpenArtisanProfile;
  const ShortsScreen({super.key, this.initialIndex = 0, this.onNavigateTab, this.targetUserId, this.onOpenArtisanProfile});

  @override
  State<ShortsScreen> createState() => _ShortsScreenState();
}

class _ShortsPlayerSerial {
  static Future<void> _queue = Future.value();
  static final Map<int, VideoPlayerController> _pool = {};

  static Future<T> _serial<T>(Future<T> Function() job) {
    final result = _queue.then((_) => job());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  static Future<VideoPlayerController?> open(
    int index,
    Uri url,
    bool Function() wanted, {
    required String cacheKey,
    bool muted = false,
    bool autoPlay = true,
    int? keepIndex,
  }) {
    return _serial(() async {
      final sw = Stopwatch()..start();
      if (!wanted()) return null;

      // Digər bütün pleyerləri dayandır; maksimum 2 controller saxla (indiki + 1 hazır).
      final toRemove = <int>[];
      for (final entry in _pool.entries) {
        if (entry.key == index) continue;
        try {
          if (entry.value.value.isPlaying) {
            await entry.value.pause();
          }
        } catch (_) {}
        if (entry.key != keepIndex) {
          toRemove.add(entry.key);
        }
      }
      for (final k in toRemove) {
        final old = _pool.remove(k);
        if (old != null) {
          try {
            await old.dispose();
          } catch (_) {}
        }
      }

      // Əgər bu indeks artıq hovuzda hazırdırsa, dərhal istifadə et (0 ms keçid).
      final existing = _pool[index];
      if (existing != null) {
        if (existing.value.isInitialized && !existing.value.hasError) {
          try {
            await existing.setVolume(muted ? 0 : 1.0);
            if (autoPlay) {
              final life = WidgetsBinding.instance.lifecycleState;
              if (life == null || life == AppLifecycleState.resumed) {
                await existing.play();
              }
            }
          } catch (_) {}
          return existing;
        }
        _pool.remove(index);
        try {
          await existing.dispose();
        } catch (_) {}
      }

      // Hovuzda maksimum 1 digər controller qala bilər (cəmi <= 2).
      while (_pool.length >= 2) {
        final oldestKey = _pool.keys.firstWhere((k) => k != keepIndex, orElse: () => _pool.keys.first);
        final old = _pool.remove(oldestKey);
        if (old != null) {
          try {
            await old.pause();
          } catch (_) {}
          try {
            await old.dispose();
          } catch (_) {}
        }
      }

      final dropMs = sw.elapsedMilliseconds;
      if (!wanted()) return null;

      final options = VideoPlayerOptions(mixWithOthers: true);
      final cached = ShortsCache.controllerFor(cacheKey, options);
      var fromCache = cached != null;
      var c = cached ?? VideoPlayerController.networkUrl(url, videoPlayerOptions: options);
      try {
        try {
          await c.initialize().timeout(const Duration(seconds: 15));
        } catch (_) {
          if (!fromCache) rethrow;
          try {
            await c.dispose();
          } catch (_) {}
          ShortsCache.discard(cacheKey);
          if (!wanted()) return null;
          fromCache = false;
          c = VideoPlayerController.networkUrl(url, videoPlayerOptions: options);
          await c.initialize().timeout(const Duration(seconds: 15));
        }
        await c.setLooping(true);
        await c.setVolume(muted ? 0 : 1.0);
      } catch (_) {
        try {
          await c.dispose();
        } catch (_) {}
        rethrow;
      }
      debugPrint('Shorts open($index): drop=${dropMs}ms total=${sw.elapsedMilliseconds}ms cache=$fromCache autoPlay=$autoPlay');
      if (!wanted()) {
        try {
          await c.dispose();
        } catch (_) {}
        return null;
      }
      if (autoPlay) {
        final life = WidgetsBinding.instance.lifecycleState;
        if (life == null || life == AppLifecycleState.resumed) {
          try {
            await c.play();
          } catch (_) {}
        }
      }
      return _pool[index] = c;
    });
  }

  static Future<void> closeAll() => _serial(() async {
        await _drop();
      });

  static Future<void> _drop() async {
    final items = _pool.values.toList();
    _pool.clear();
    for (final c in items) {
      try {
        await c.pause();
      } catch (_) {}
      try {
        await c.dispose();
      } catch (_) {}
    }
  }
}

class _ShortsScreenState extends State<ShortsScreen> with WidgetsBindingObserver {
  static final Map<String, String> _resolvedStreams = {};
  late final PageController _pageController;
  int _currentIndex = 0;
  final Map<int, VideoPlayerController> _controllers = {};
  final Map<int, Future<void>> _initializing = {};
  bool _muted = false;
  bool _isClosing = false;
  List<Map<String, dynamic>> _latestItems = []; // Qalereya sonrası reaktivasiya üçün
  late Stream<QuerySnapshot<Map<String, dynamic>>> _shortsStream;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentIndex = widget.initialIndex;
    _pageController = PageController(initialPage: widget.initialIndex);
    _shortsStream = _createShortsStream();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      for (final controller in _controllers.values) {
        try {
          if (controller.value.isPlaying) {
            controller.pause();
          }
        } catch (_) {}
      }
    }
  }

  Stream<QuerySnapshot<Map<String, dynamic>>> _createShortsStream() {
    if (widget.targetUserId != null && widget.targetUserId!.isNotEmpty) {
      return FirebaseFirestore.instance
          .collection('shorts')
          .where('userId', isEqualTo: widget.targetUserId)
          .limit(50)
          .snapshots();
    }
    return FirebaseFirestore.instance
        .collection('shorts')
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots();
  }

  @override
  void didUpdateWidget(covariant ShortsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.targetUserId != widget.targetUserId) {
      _disposeAllControllers();
      _currentIndex = widget.initialIndex;
      _shortsStream = _createShortsStream();
    }
  }

  void _prefetchTikTokUrls(int currentIndex, List<Map<String, dynamic>> items) {
    for (int offset = 1; offset <= 3; offset++) {
      final nextIdx = currentIndex + offset;
      if (nextIdx >= items.length) break;
      final item = items[nextIdx];
      final rawUrl = item['videoUrl']?.toString().trim() ?? '';
      final videoId = item['videoId']?.toString().trim() ?? '';
      final tiktokUrl = item['tiktokUrl']?.toString().trim() ?? '';
      final isTikTok = item['isTikTok'] == true || rawUrl.contains('tiktok.com') || tiktokUrl.isNotEmpty;
      if (!isTikTok) continue;
      final cacheKey = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? videoId : rawUrl);
      if (_resolvedStreams.containsKey(cacheKey)) continue;
      final targetLink = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? 'https://www.tiktok.com/@u/video/$videoId' : '');
      if (targetLink.isEmpty) continue;
      TikTokService.fetchTikTokInfo(targetLink).then((info) {
        final direct = info?.directVideoUrl;
        if (direct != null && direct.isNotEmpty) {
          _resolvedStreams[cacheKey] = direct;
          // URL gec gəlibsə və cari video artıq açılıbsa, faylı indi yüklə.
          if (mounted && !_isClosing && _controllers.containsKey(_currentIndex)) {
            _warmCache(_currentIndex, items);
          }
        }
      }).catchError((_) {});
    }
  }

  /// Növbəti 2 videonun tam faylını diskə yükləyir.
  void _warmCache(int currentIndex, List<Map<String, dynamic>> items) {
    final wanted = <MapEntry<String, String>>[];
    for (int i = currentIndex + 1; i <= currentIndex + 2 && i < items.length; i++) {
      final item = items[i];
      final rawUrl = item['videoUrl']?.toString().trim() ?? '';
      final videoId = item['videoId']?.toString().trim() ?? '';
      final tiktokUrl = item['tiktokUrl']?.toString().trim() ?? '';
      final cacheKey = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? videoId : rawUrl);
      final url = _resolvedStreams[cacheKey] ?? rawUrl;
      // Embed/səhifə linkləri video faylı deyil.
      final isPage = url.contains('tiktok.com/') && !url.contains('.mp4') && !url.contains('tiktokcdn');
      if (url.startsWith('https://') && !isPage) wanted.add(MapEntry(cacheKey, url));

      final thumb = item['thumbnailUrl']?.toString() ?? '';
      if (thumb.isNotEmpty) {
        precacheImage(NetworkImage(thumb), context, onError: (_, __) {});
      }
    }
    ShortsCache.prefetch(wanted);
  }

  Future<void> _preloadNext(int nextIndex, List<Map<String, dynamic>> items) async {
    if (kIsWeb || _isClosing || !mounted) return;
    if (nextIndex < 0 || nextIndex >= items.length) return;
    if (_controllers.containsKey(nextIndex) || _initializing.containsKey(nextIndex)) return;

    final item = items[nextIndex];
    final rawUrl = item['videoUrl']?.toString().trim() ?? '';
    final videoId = item['videoId']?.toString().trim() ?? '';
    final tiktokUrl = item['tiktokUrl']?.toString().trim() ?? '';
    final isTikTok = item['isTikTok'] == true || rawUrl.contains('tiktok.com') || tiktokUrl.isNotEmpty;
    final cacheKey = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? videoId : rawUrl);
    String url = _resolvedStreams[cacheKey] ?? rawUrl;

    if (isTikTok && _resolvedStreams[cacheKey] == null) {
      final targetLink = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? 'https://www.tiktok.com/@u/video/$videoId' : '');
      if (targetLink.isNotEmpty) {
        try {
          final info = await TikTokService.fetchTikTokInfo(targetLink);
          if (info?.directVideoUrl != null && info!.directVideoUrl!.isNotEmpty) {
            url = info.directVideoUrl!;
            _resolvedStreams[cacheKey] = url;
          }
        } catch (_) {}
      }
    }

    if (url.isEmpty || _isClosing || !mounted) return;
    final bool useNativePlayer = url.contains('.mp4') || url.contains('tiktokcdn') || !url.contains('tiktok.com');
    if (isTikTok && !useNativePlayer) return;

    final future = () async {
      final ownerIndex = _currentIndex;
      bool wanted() => mounted && !_isClosing && _currentIndex == ownerIndex;
      try {
        final controller = await _ShortsPlayerSerial.open(
          nextIndex,
          Uri.parse(url),
          wanted,
          cacheKey: cacheKey,
          muted: _muted,
          autoPlay: false,
          keepIndex: ownerIndex,
        );
        if (controller != null && wanted()) {
          _controllers.removeWhere((k, _) => k != ownerIndex && k != nextIndex);
          _controllers[nextIndex] = controller;
          if (mounted) setState(() {});
        }
      } catch (_) {
      } finally {
        _initializing.remove(nextIndex);
      }
    }();

    _initializing[nextIndex] = future;
  }

  Future<void> _prepareVideo(int index, List<Map<String, dynamic>> items) async {
    if (_isClosing || !mounted || index < 0 || index >= items.length || _currentIndex != index) return;
    _prefetchTikTokUrls(index, items);

    if (_controllers.containsKey(index)) {
      final existing = _initializing[index];
      if (existing != null) await existing;
      return;
    }

    final rawUrl = items[index]['videoUrl']?.toString().trim() ?? '';
    final videoId = items[index]['videoId']?.toString().trim() ?? '';
    final tiktokUrl = items[index]['tiktokUrl']?.toString().trim() ?? '';
    final isTikTok = items[index]['isTikTok'] == true ||
        rawUrl.contains('tiktok.com') ||
        tiktokUrl.isNotEmpty;

    final cacheKey = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? videoId : rawUrl);
    String url = _resolvedStreams[cacheKey] ?? rawUrl;

    if (isTikTok && _resolvedStreams[cacheKey] == null && (url.contains('tiktok.com/') || url.contains('tikwm.com/video/media/play') || url.isEmpty)) {
      final targetLink = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? 'https://www.tiktok.com/@u/video/$videoId' : '');
      if (targetLink.isNotEmpty) {
        try {
          final info = await TikTokService.fetchTikTokInfo(targetLink);
          if (info?.directVideoUrl != null && info!.directVideoUrl!.isNotEmpty) {
            url = info.directVideoUrl!;
            _resolvedStreams[cacheKey] = url;
          }
        } catch (_) {}
      }
    }

    if (url.isEmpty || _isClosing || !mounted || _currentIndex != index) return;

    final bool useNativePlayer = url.contains('.mp4') || url.contains('tiktokcdn') || !url.contains('tiktok.com');
    if (isTikTok && !useNativePlayer) return;

    final future = () async {
      bool wanted() => mounted && !_isClosing && _currentIndex == index;
      try {
        final controller = await _ShortsPlayerSerial.open(
          index,
          Uri.parse(url),
          wanted,
          cacheKey: cacheKey,
          muted: _muted,
          autoPlay: true,
        );
        if (controller != null && wanted()) {
          _controllers.removeWhere((k, _) => k != index);
          _controllers[index] = controller;
          if (mounted) setState(() {});
          _warmCache(index, items);
          _preloadNext(index + 1, items);
        }
      } catch (error) {
        debugPrint('Video open xətası (index $index): $error');
        if (isTikTok && wanted()) {
          _resolvedStreams.remove(cacheKey);
          final targetLink = tiktokUrl.isNotEmpty ? tiktokUrl : (videoId.isNotEmpty ? 'https://www.tiktok.com/@u/video/$videoId' : '');
          if (targetLink.isNotEmpty) {
            try {
              final info = await TikTokService.fetchTikTokInfo(targetLink);
              final freshUrl = info?.directVideoUrl;
              if (freshUrl != null && freshUrl.isNotEmpty && freshUrl != url && wanted()) {
                _resolvedStreams[cacheKey] = freshUrl;
                final retryController = await _ShortsPlayerSerial.open(
                  index,
                  Uri.parse(freshUrl),
                  wanted,
                  cacheKey: cacheKey,
                  muted: _muted,
                  autoPlay: true,
                );
                if (retryController != null && wanted()) {
                  _controllers.removeWhere((k, _) => k != index);
                  _controllers[index] = retryController;
                  if (mounted) setState(() {});
                  _warmCache(index, items);
                  _preloadNext(index + 1, items);
                }
              }
            } catch (_) {}
          }
        }
      } finally {
        _initializing.remove(index);
      }
    }();

    _initializing[index] = future;
    await future;
  }

  Future<void> _activateVideo(int index, List<Map<String, dynamic>> items) async {
    if (_isClosing || !mounted || index < 0 || index >= items.length) return;

    _currentIndex = index;

    for (final entry in _controllers.entries) {
      if (entry.key != index) {
        try {
          if (entry.value.value.isInitialized && entry.value.value.isPlaying) {
            entry.value.pause();
          }
        } catch (_) {}
      }
    }

    final existingController = _controllers[index];
    if (existingController != null && existingController.value.isInitialized && !existingController.value.hasError) {
      _controllers.removeWhere((k, _) => k != index);
      if (mounted) setState(() {});
      try {
        await existingController.setVolume(_muted ? 0 : 1.0);
        final pos = existingController.value.position;
        final dur = existingController.value.duration;
        if (dur > Duration.zero && pos >= dur - const Duration(milliseconds: 300)) {
          await existingController.seekTo(Duration.zero);
        }
        await existingController.play();
      } catch (_) {}
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isClosing || _currentIndex != index) return;
        try {
          if (existingController.value.isInitialized && !existingController.value.isPlaying) {
            existingController.play();
          }
        } catch (_) {}
      });
      _prefetchTikTokUrls(index, items);
      _warmCache(index, items);
      _preloadNext(index + 1, items);
    } else {
      _controllers.removeWhere((k, _) => k != index + 1 && k != index);
      if (mounted) setState(() {});
      await _prepareVideo(index, items);
      if (!mounted || _isClosing || _currentIndex != index) return;
      if (mounted) setState(() {});
    }
  }

  void _onPageChanged(int index, List<Map<String, dynamic>> items) {
    _activateVideo(index, items);
  }

  void _navigateFromBottomBar(int tabIndex) {
    for (final c in _controllers.values) {
      try {
        if (c.value.isInitialized && c.value.isPlaying) {
          c.pause();
        }
      } catch (_) {}
    }
    if (widget.onNavigateTab != null) {
      widget.onNavigateTab!(tabIndex);
    } else if (Navigator.canPop(context)) {
      Navigator.pop(context, tabIndex);
    }
  }

  Future<void> _toggleMute() async {
    _muted = !_muted;
    for (final controller in _controllers.values) {
      if (controller.value.isInitialized) {
        try {
          await controller.setVolume(_muted ? 0 : 1.0);
        } catch (_) {}
      }
    }
    if (mounted) setState(() {});
  }

  // Nümayiş üçün xarici 403 verən nümunə videolar çıxarıldı
  final List<Map<String, dynamic>> _sampleShorts = const [];

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _isClosing = true;
    _pageController.dispose();
    _controllers.clear();
    _initializing.clear();
    ShortsCache.prefetch(const []);
    _ShortsPlayerSerial.closeAll();
    super.dispose();
  }

  /// Qalereya açılmadan əvvəl BÜTÜN controller-ları dispose edir.
  /// Bu Android LMK (Low Memory Killer) crash-ını önləyir:
  /// video decoder-lar + GPU teksturaları çoxlu RAM tutur,
  /// Android bu yükü görüb Flutter prosesini kill edir.
  Future<void> _disposeAllControllers() async {
    _controllers.clear();
    _initializing.clear();
    if (mounted) setState(() {});
    await _ShortsPlayerSerial.closeAll();
  }

  Future<void> _closeSafely() async {
    if (_isClosing) return;
    _isClosing = true;
    await _disposeAllControllers();
    if (mounted && Navigator.canPop(context)) {
      Navigator.pop(context);
    }
  }

  /// Qalereya bağlandıqdan sonra cari videonu yenidən aktivləşdirir.
  /// [items] parametri Firestore-dan gələn video siyahısıdır.
  /// Bu metod yalnız `_items` dəyişəninə ehtiyac duyduğu üçün
  /// stream-dən keçən sonuncu `items`-ı saxlayan `_latestItems` istifadə olunur.
  void _reactivateAfterGallery() {
    if (!mounted) return;
    if (_latestItems.isNotEmpty) {
      _activateVideo(_currentIndex, _latestItems);
    }
  }

  /// Şəkili Firestore 1MB limitinə uyğun sıxışdırır (maks ~700KB)
  Future<Uint8List> _compressCoverImage(Uint8List bytes) async {
    // Thumbnail çox kiçik saxlanılmalıdır (max 150px genişlik, JPEG kimi)
    // ki sürətli yüklənsin
    try {
      final codec = await ui.instantiateImageCodec(bytes, targetWidth: 150);
      final frame = await codec.getNextFrame();
      final img = frame.image;
      // RGBA raw bytes → PNG (flutter web-də rawRgba, digərlərində png)
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      if (bd != null) {
        // PNG artıq kiçikdir, istifadə edirik
        final compressed = bd.buffer.asUint8List();
        // Yalnız kiçilib-kiçilmədiyini yoxlayırıq
        return compressed.length < bytes.length ? compressed : bytes;
      }
    } catch (e) {
      debugPrint('Cover compress error: $e');
    }
    return bytes;
  }

  // Yeni Video / Shorts əlavə etmək pəncərəsi
  Future<void> _showUploadShortDialog() async {
    final user = FirebaseAuth.instance.currentUser;
    final titleController = TextEditingController();
    final linkController = TextEditingController();
    final phoneController = TextEditingController();
    final tradeController = TextEditingController(text: 'Peşəkar Usta');

    XFile? pickedVideo;
    Uint8List? pickedVideoBytes;
    XFile? pickedCover;
    Uint8List? pickedCoverBytes;
    bool isUploading = false;
    double uploadProgress = 0.0;
    String uploadStatus = '0%';

    // İstifadəçinin telefonunu gətirməyə çalışırıq
    if (user != null) {
      try {
        final doc = await FirebaseFirestore.instance.collection('users').doc(user.uid).get();
        if (doc.exists) {
          phoneController.text = doc.data()?['phone'] ?? '';
          final role = doc.data()?['role'];
          if (role == 'usta') tradeController.text = 'Usta';
          if (role == 'seller') tradeController.text = 'Satıcı / Mağaza';
        }
      } catch (_) {}
    }

    if (!mounted) return;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
            left: 20,
            right: 20,
            top: 20,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: const [
                        Icon(Icons.video_library_rounded, color: Color(0xFF1769D2), size: 24),
                        SizedBox(width: 8),
                        Text(
                          'Shorts Video Əlavə Et',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  'Gördüyünüz işin videosunu paylaşaraq müştərilərə canlı nümayiş etdirin.',
                  style: TextStyle(color: Colors.grey, fontSize: 13),
                ),
                const SizedBox(height: 16),

                // Rəsmi TikTok Hesabı ilə Qoşul və Toplu İdxal Kartı
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFFFE2C55).withOpacity(0.5), width: 1.2),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: Colors.black,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: const Color(0xFF25F4EE), width: 1),
                            ),
                            child: const Icon(Icons.music_note_rounded, color: Color(0xFFFE2C55), size: 18),
                          ),
                          const SizedBox(width: 10),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'TikTok Hesabı ilə Qoşul',
                                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                                ),
                                Text(
                                  'Bütün TikTok videolarınızı VipGo-ya birbaşa çəkin',
                                  style: TextStyle(color: Colors.white70, fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFFFE2C55),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                padding: const EdgeInsets.symmetric(vertical: 8),
                              ),
                              icon: const Icon(Icons.sync_rounded, size: 16),
                              label: const Text('TikTok ilə Qoşul', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                              onPressed: () => _showTikTokSyncDialog(ctx),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: const BorderSide(color: Color(0xFF25F4EE)),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                padding: const EdgeInsets.symmetric(vertical: 8),
                              ),
                              icon: const Icon(Icons.playlist_add_rounded, size: 16),
                              label: const Text('Toplu Video İdxalı', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                              onPressed: () => _showBulkTikTokDialog(ctx),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                // Tək TikTok Video Linki
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: Colors.blue.shade100),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'və ya Tək TikTok Video Linki ilə əlavə et:',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: linkController,
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: 'https://www.tiktok.com/@.../video/...',
                          prefixIcon: Icon(Icons.link, size: 20, color: Color(0xFFFE2C55)),
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),

                TextField(
                  controller: titleController,
                  decoration: const InputDecoration(
                    labelText: 'Video haqqında qısa başlıq *',
                    hintText: 'Məsələn: Yasamalda kafel-metlax işi',
                    prefixIcon: Icon(Icons.title),
                  ),
                ),
                const SizedBox(height: 12),

                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: tradeController,
                        decoration: const InputDecoration(
                          labelText: 'Peşə / İxtisas',
                          prefixIcon: Icon(Icons.handyman_outlined),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: phoneController,
                        keyboardType: TextInputType.phone,
                        decoration: const InputDecoration(
                          labelText: 'Əlaqə nömrəsi *',
                          prefixIcon: Icon(Icons.phone),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                if (isUploading) ...[
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: LinearProgressIndicator(
                            value: uploadProgress > 0 ? uploadProgress : null,
                            minHeight: 10,
                            backgroundColor: Colors.blue.shade100,
                            valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF1769D2)),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          'Video Yüklənir: $uploadStatus',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF1769D2)),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          'Zəhmət olmasa gözləyin, video buluda yüklənir...',
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF1769D2),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () async {
                        final title = titleController.text.trim();
                        final link = linkController.text.trim();
                        final phone = phoneController.text.trim();

                        if (title.isEmpty) {
                          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                            const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Zəhmət olmasa video başlığını yazın!')),
                          );
                          return;
                        }

                        if (link.isEmpty) {
                          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                            const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Zəhmət olmasa TikTok video linki daxil edin və ya yuxarıdakı TikTok ilə Qoşul düyməsindən istifadə edin!')),
                          );
                          return;
                        }

                        setModalState(() {
                          isUploading = true;
                          uploadStatus = 'Video hazırlanır...';
                        });

                        String finalVideoUrl = link;
                        bool isTikTok = TikTokService.isTikTokUrl(link);
                        TikTokInfo? tkInfo;

                        if (isTikTok) {
                          setModalState(() {
                            uploadStatus = 'TikTok videosu yoxlanılır...';
                          });
                          tkInfo = await TikTokService.fetchTikTokInfo(link);
                          if (tkInfo == null || !tkInfo.isValid) {
                            if (ctx.mounted) setModalState(() => isUploading = false);
                            if (mounted) {
                              ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                                const SnackBar(duration: Duration(milliseconds: 1300), content: Text('TikTok videosu tapılmadı və ya link yanlışdır!'), backgroundColor: Colors.red),
                              );
                            }
                            return;
                          }
                          finalVideoUrl = tkInfo.embedUrl;
                        }

                        // Əgər telefonun qalereyasından video seçilibsə, pulsuz bulud bazasına yükləyirik
                        if (pickedVideo != null && !isTikTok) {
                          try {
                            setModalState(() {
                              uploadStatus = 'Video faylı oxunur...';
                              uploadProgress = 0.05;
                            });

                            // RAM-ın kəskin sıçrayışının qarşısını almaq üçün köhnə kontrollerləri dayandırırıq
                            for (var c in _controllers.values.toList()) {
                              try {
                                c.pause();
                              } catch (_) {}
                            }

                            // STREAMING UPLOAD: readAsBytes() çağırılmır, birbaşa fayl yolu ötürülür!
                            setModalState(() {
                              uploadStatus = 'Cloudflare R2-yə yüklənir...';
                              uploadProgress = 0.15;
                            });

                            final uploadedUrl = await VideoUploadService.uploadVideo(
                              filePath: pickedVideo!.path,
                              fileName: pickedVideo!.name,
                              onProgress: (p) {
                                // ctx.mounted yoxlaması: əgər dialog bağlanıbsa setModalState çağırılmır
                                // Bu olmasa dialog ctx-i ölmüş context-də setState çağırır → crash
                                if (ctx.mounted) {
                                  setModalState(() {
                                    uploadProgress = p;
                                    uploadStatus = '${(p * 100).toStringAsFixed(0)}%';
                                  });
                                }
                              },
                            );

                            finalVideoUrl = uploadedUrl;
                          } catch (e) {
                            debugPrint('Video upload error: $e');
                            if (ctx.mounted) {
                              setModalState(() => isUploading = false);
                            }
                            if (mounted) {
                              ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                                SnackBar(
                                  content: Text('Video yükləmə xətası: $e\nZəhmət olmasa internet bağlantısını yoxlayın və ya video linki daxil edin.'),
                                  backgroundColor: Colors.orange.shade900,
                                  duration: const Duration(seconds: 7),
                                ),
                              );
                            }
                            return;
                          }
                        }

                        if (user == null) {
                          if (mounted) {
                            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                              const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Video paylaşmaq üçün əvvəlcə daxil olun')),
                            );
                          }
                          return;
                        }
                        try {
                          String authorName = user.displayName ?? 'VipGo Ustası';
                          final uid = user.uid;
                          final tradeVal = tradeController.text.trim().isEmpty ? 'Tikinti' : tradeController.text.trim();
                          String authorPhone = phone.isEmpty ? '+994 50 000 00 00' : phone;

                          String? uPhoto;
                          try {
                            final uDoc = await FirebaseFirestore.instance.collection('users').doc(user.uid).get();
                            if (uDoc.exists) {
                              final uData = uDoc.data();
                              uPhoto = uData?['photoBase64'];
                              final fn = uData?['fullName']?.toString().trim();
                                if (fn != null && fn.isNotEmpty) authorName = fn;
                                final ph = uData?['phone']?.toString().trim();
                                if (ph != null && ph.isNotEmpty) authorPhone = ph;
                              }
                            } catch (_) {}

                          final String coverBase64 = pickedCoverBytes != null ? base64Encode(pickedCoverBytes!) : '';
                          final String finalTitle = isTikTok && (tkInfo?.title != null && tkInfo!.title!.isNotEmpty) ? tkInfo!.title! : title;

                          // 1. Shorts kolleksiyasına yazırıq
                          await FirebaseFirestore.instance.collection('shorts').add({
                            'userId': uid,
                            'title': finalTitle,
                            'videoUrl': finalVideoUrl,
                            'isTikTok': isTikTok,
                            'tiktokUrl': isTikTok ? link : '',
                            'videoId': isTikTok ? (tkInfo?.videoId ?? '') : '',
                            'thumbnailUrl': isTikTok ? (tkInfo?.thumbnailUrl ?? '') : '',
                            'thumbnailBase64': coverBase64,
                            'authorPhotoBase64': uPhoto ?? '',
                            'artisanName': authorName,
                            'trade': tradeVal,
                            'phone': authorPhone,
                            'likes': 0,
                            'createdAt': FieldValue.serverTimestamp(),
                          });

                          // 2. İstifadəçinin profil qalereyasına (posts) da video kimi əlavə edirik
                          if (user != null) {
                            await FirebaseFirestore.instance.collection('posts').add({
                              'userId': uid,
                              'authorName': authorName,
                              'phone': authorPhone,
                              'authorRole': 'usta',
                              'title': finalTitle,
                              'category': tradeVal,
                              'videoUrl': finalVideoUrl,
                              'isTikTok': isTikTok,
                              'tiktokUrl': isTikTok ? link : '',
                              'videoId': isTikTok ? (tkInfo?.videoId ?? '') : '',
                              'thumbnailUrl': isTikTok ? (tkInfo?.thumbnailUrl ?? '') : '',
                              'imageBase64': coverBase64,
                              'thumbnailBase64': coverBase64,
                              'isVideo': true,
                              'isShorts': true,
                              'createdAt': FieldValue.serverTimestamp(),
                              'likes': 0,
                            });
                          }

                          if (mounted) {
                            Navigator.pop(ctx);
                            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                              const SnackBar(duration: Duration(milliseconds: 1300), 
                                content: Text('Shorts videonuz uğurla paylaşıldı! 🎉'),
                                backgroundColor: Colors.green,
                              ),
                            );
                          }
                        } catch (e) {
                          setModalState(() => isUploading = false);
                          if (mounted) {
                            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                              SnackBar(duration: const Duration(milliseconds: 1300), content: Text('Xəta baş verdi: $e'), backgroundColor: Colors.red),
                            );
                          }
                        }
                      },
                      child: const Text(
                        'Videonu Paylaş',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showTikTokSyncDialog(BuildContext parentCtx) {
    final user = FirebaseAuth.instance.currentUser;
    final handleCtrl = TextEditingController();
    bool isSyncing = false;
    String statusMsg = '';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) => AlertDialog(
          backgroundColor: const Color(0xFF0F172A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: Color(0xFFFE2C55), width: 1.2),
          ),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: Colors.black,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFF25F4EE), width: 1),
                ),
                child: const Icon(Icons.music_note_rounded, color: Color(0xFFFE2C55), size: 22),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'TikTok ilə Qoşul',
                  style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black45,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text(
                      'Tətbiq: VipGo (Rəsmi TikTok Partner)',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'Tələb olunan icazələr: user.info.basic, video.list',
                      style: TextStyle(color: Color(0xFF25F4EE), fontSize: 11),
                    ),
                    SizedBox(height: 6),
                    Text(
                      'VipGo profilinizi bağlayaraq TikTok-dakı bütün sənət və təmir videolarınızı müştərilərə canlı nümayiş etdirə bilərsiniz.',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'TikTok Profil Linki və ya @İstifadəçi Adı:',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: handleCtrl,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: 'Məsələn: @usta_elnur və ya link',
                  hintStyle: const TextStyle(color: Colors.white38),
                  filled: true,
                  fillColor: const Color(0xFF1E293B),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: Color(0xFF334155)),
                  ),
                  prefixIcon: const Icon(Icons.alternate_email, color: Color(0xFFFE2C55), size: 18),
                  isDense: true,
                ),
              ),
              if (statusMsg.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(statusMsg, style: const TextStyle(color: Color(0xFF25F4EE), fontSize: 12, fontWeight: FontWeight.bold)),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Bağla', style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFFE2C55),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              ),
              onPressed: isSyncing
                  ? null
                  : () async {
                      final handle = handleCtrl.text.trim();
                      if (handle.isEmpty) return;

                      setDlgState(() {
                        isSyncing = true;
                        statusMsg = 'TikTok OAuth səhifəsinə yönləndirilir...';
                      });

                      // Rəsmi TikTok OAuth linkini açırıq
                      final rawOAuthState = WebOAuthHelper.createOAuthState();
                      final oauthState = kIsWeb ? rawOAuthState : 'app_$rawOAuthState';
                      if (!kIsWeb) {
                        try {
                          await const MethodChannel('com.ustago.app/deeplink').invokeMethod('saveOAuthState', oauthState);
                        } catch (_) {}
                      }
                      final authUrl =
                          'https://www.tiktok.com/v2/auth/authorize/?client_key=awpb26awety2fr61&scope=user.info.basic,video.list&response_type=code&redirect_uri=https://ustago-app.github.io/ustago/&state=$oauthState&disable_auto_auth=1';
                      try {
                        final uri = Uri.parse(authUrl);
                        if (await canLaunchUrl(uri)) {
                          await launchUrl(
                            uri,
                            mode: kIsWeb ? LaunchMode.platformDefault : LaunchMode.externalApplication,
                            webOnlyWindowName: '_self',
                          );
                        }
                      } catch (_) {}

                      await Future.delayed(const Duration(milliseconds: 600));

                      if (ctx.mounted) {
                        Navigator.pop(ctx);
                      }
                    },
              child: isSyncing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Text('Qoşul və Təsdiqlə', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  void _showBulkTikTokDialog(BuildContext parentCtx) {
    final user = FirebaseAuth.instance.currentUser;
    final linksCtrl = TextEditingController();
    bool isProcessing = false;
    String status = '';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) => AlertDialog(
          backgroundColor: const Color(0xFF0F172A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: Color(0xFF25F4EE), width: 1.2),
          ),
          title: Row(
            children: const [
              Icon(Icons.playlist_add_check_rounded, color: Color(0xFF25F4EE), size: 24),
              SizedBox(width: 8),
              Text(
                'Toplu TikTok İdxalı',
                style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'TikTok-dakı videolarınızın linklərini alt-alta yapışdırın (məsələn, 5-10 video):',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: linksCtrl,
                maxLines: 5,
                style: const TextStyle(color: Colors.white, fontSize: 12),
                decoration: InputDecoration(
                  hintText: 'https://vt.tiktok.com/...\nhttps://vt.tiktok.com/...\nhttps://www.tiktok.com/@.../video/...',
                  hintStyle: const TextStyle(color: Colors.white38),
                  filled: true,
                  fillColor: const Color(0xFF1E293B),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: Color(0xFF334155)),
                  ),
                ),
              ),
              if (status.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(status, style: const TextStyle(color: Color(0xFF25F4EE), fontSize: 12, fontWeight: FontWeight.bold)),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Bağla', style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF25F4EE),
                foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              ),
              onPressed: isProcessing
                  ? null
                  : () async {
                      final text = linksCtrl.text.trim();
                      if (text.isEmpty) return;
                      final rawLines = text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty && (e.contains('tiktok.com') || e.startsWith('http'))).toList();
                      if (rawLines.isEmpty) return;

                      if (user == null) {
                        if (mounted) {
                          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                            const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Video paylaşmaq üçün əvvəlcə daxil olun')),
                          );
                        }
                        return;
                      }
                      setDlgState(() {
                        isProcessing = true;
                        status = 'Videolar hazırlanır (0/${rawLines.length})...';
                      });

                      final uid = user.uid;
                      String authorName = 'Usta';
                      String authorPhone = '';
                      String tradeVal = 'Usta';
                      String? uPhoto;

                      if (user != null) {
                        try {
                          final doc = await FirebaseFirestore.instance.collection('users').doc(user.uid).get();
                          if (doc.exists) {
                            final d = doc.data()!;
                            authorName = d['fullName'] ?? d['name'] ?? 'Usta';
                            authorPhone = d['phone'] ?? '';
                            tradeVal = d['trade'] ?? d['category'] ?? 'Usta';
                            uPhoto = d['photoBase64'];
                          }
                        } catch (_) {}
                      }

                      int added = 0;
                      for (int i = 0; i < rawLines.length; i++) {
                        final link = rawLines[i];
                        setDlgState(() {
                          status = 'Videolar çəkilir (${i + 1}/${rawLines.length})...';
                        });

                        try {
                          final tkInfo = await TikTokService.fetchTikTokInfo(link);
                          final streamUrl = tkInfo?.directVideoUrl ?? link;
                          final videoTitle = tkInfo?.title ?? 'Usta TikTok Videosu';
                          final coverUrl = tkInfo?.thumbnailUrl ?? '';

                          await FirebaseFirestore.instance.collection('shorts').add({
                            'userId': uid,
                            'title': videoTitle,
                            'videoUrl': streamUrl,
                            'directVideoUrl': streamUrl,
                            'isTikTok': true,
                            'tiktokUrl': link,
                            'videoId': tkInfo?.videoId ?? '',
                            'thumbnailUrl': coverUrl,
                            'thumbnailBase64': '',
                            'authorPhotoBase64': uPhoto ?? '',
                            'artisanName': authorName,
                            'trade': tradeVal,
                            'phone': authorPhone,
                            'likes': 0,
                            'createdAt': FieldValue.serverTimestamp(),
                          });

                          if (user != null) {
                            await FirebaseFirestore.instance.collection('posts').add({
                              'userId': uid,
                              'authorName': authorName,
                              'phone': authorPhone,
                              'authorRole': 'usta',
                              'title': videoTitle,
                              'category': tradeVal,
                              'videoUrl': streamUrl,
                              'isTikTok': true,
                              'tiktokUrl': link,
                              'videoId': tkInfo?.videoId ?? '',
                              'thumbnailUrl': coverUrl,
                              'imageBase64': '',
                              'thumbnailBase64': '',
                              'isVideo': true,
                              'isShorts': true,
                              'createdAt': FieldValue.serverTimestamp(),
                              'likes': 0,
                            });
                          }
                          added++;
                        } catch (e) {
                          debugPrint('Bulk add error for $link: $e');
                        }
                      }

                      if (ctx.mounted) {
                        Navigator.pop(ctx);
                        ScaffoldMessenger.of(parentCtx)..clearSnackBars()..showSnackBar(
                          SnackBar(duration: const Duration(milliseconds: 1300), 
                            content: Text('$added TikTok videosu uğurla VipGo-ya idxal edildi! 🎉'),
                            backgroundColor: Colors.green,
                          ),
                        );
                      }
                    },
              child: isProcessing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black))
                  : const Text('Hamısını İdxal Et', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool hasNavShortcut = Navigator.canPop(context);
    final double bottomNavHeight = hasNavShortcut ? 56.0 : 0.0;
    return PopScope(
      canPop: !hasNavShortcut,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _closeSafely();
        }
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: _shortsStream,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
                return const Center(
                  child: CircularProgressIndicator(color: Colors.white70),
                );
              }

              final docs = List<QueryDocumentSnapshot<Map<String, dynamic>>>.from(snapshot.data?.docs ?? []);
              if (widget.targetUserId != null && widget.targetUserId!.isNotEmpty) {
                docs.sort((a, b) {
                  final ta = a.data()['createdAt'];
                  final tb = b.data()['createdAt'];
                  final ma = ta is Timestamp ? ta.millisecondsSinceEpoch : 0;
                  final mb = tb is Timestamp ? tb.millisecondsSinceEpoch : 0;
                  return mb.compareTo(ma);
                });
              }

              final List<Map<String, dynamic>> items = [];
              if (docs.isNotEmpty) {
                for (var d in docs) {
                  final data = d.data();
                  items.add({
                    'id': d.id,
                    'userId': data['userId'] ?? '',
                    'title': data['title'] ?? 'Usta İşi',
                    'artisanName': data['artisanName'] ?? 'Usta',
                    'trade': data['trade'] ?? 'Usta',
                    'phone': data['phone'] ?? '',
                    'likes': (data['likes'] ?? 0).toString(),
                    'likedBy': data['likedBy'],
                    'videoUrl': data['videoUrl'] ?? '',
                    'authorPhotoBase64': data['authorPhotoBase64'],
                    'thumbnailBase64': data['thumbnailBase64'],
                    'thumbnailUrl': data['thumbnailUrl'],
                    'isTikTok': data['isTikTok'] == true || (data['videoUrl']?.toString().contains('tiktok.com') ?? false),
                    'tiktokUrl': data['tiktokUrl'],
                    'videoId': data['videoId'],
                    'embedUrl': data['embedUrl'],
                  });
                }
              }
              // Yalnız ümumi lentdə nümunə videoları göstəririk (fərdi usta profilində sample göstərilmir)
              if (items.isEmpty && snapshot.connectionState != ConnectionState.waiting && widget.targetUserId == null) {
                items.addAll(_sampleShorts);
              }

              // İlkin açılışda cari videonu dərhal aktivləşdiririk (TikTok axıcılığı)
              if (items.isNotEmpty) {
                _latestItems = items; // Qalereya sonrası reaktivasiya üçün saxlayırıq
              }
              if (items.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.08),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.play_circle_outline_rounded, color: Colors.white70, size: 54),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'Hələ ki Shorts video paylaşılmayıb',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Ustaların paylaşdığı yeni iş və təmir videoları burada görünəcək.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white60, fontSize: 13),
                        ),
                        const SizedBox(height: 20),
                        if (widget.onNavigateTab != null)
                          ElevatedButton.icon(
                            onPressed: () => widget.onNavigateTab!(0),
                            icon: const Icon(Icons.home_rounded),
                            label: const Text('Ana səhifəyə qayıt'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF1769D2),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              }
              if (items.isNotEmpty && _controllers.isEmpty && _initializing.isEmpty) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _controllers.isEmpty && _initializing.isEmpty) {
                    _activateVideo(_currentIndex, items);
                  }
                });
              }

              return PageView.builder(
                controller: _pageController,
                scrollDirection: Axis.vertical,
                allowImplicitScrolling: true,
                itemCount: items.length,
                onPageChanged: (idx) => _onPageChanged(idx, items),
                itemBuilder: (context, index) {
                  final bool isCurrent = index == _currentIndex;
                  return _ShortVideoItem(
                    key: ValueKey(items[index]['id'] ?? index),
                    data: items[index],
                    controller: _controllers[index],
                    isCurrent: isCurrent,
                    muted: _muted,
                    onToggleMute: _toggleMute,
                    bottomInset: bottomNavHeight,
                    onNavigateTab: widget.onNavigateTab,
                    onOpenArtisanProfile: widget.onOpenArtisanProfile,
                  );
                },
              );
            },
          ),

          // Yuxarı Başlıq və "Shorts Əlavə Et" Düyməsi
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      if (Navigator.canPop(context))
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: InkWell(
                            onTap: _closeSafely,
                            borderRadius: BorderRadius.circular(20),
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Colors.black.withOpacity(0.5),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(Icons.arrow_back, color: Colors.white, size: 20),
                            ),
                          ),
                        ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(0.5),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          children: const [
                            Icon(Icons.bolt, color: Colors.amber, size: 20),
                            SizedBox(width: 4),
                            Text(
                              'VipGo Shorts',
                              style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF1769D2),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    ),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Video Əlavə Et', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                    onPressed: _showUploadShortDialog,
                  ),
                ],
              ),
            ),
          ),

          // Aşağı naviqasiya zolağı (Shorts ayrıca səhifə kimi açıldıqda belə görünür)
          if (hasNavShortcut)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.9),
                  border: Border(top: BorderSide(color: Colors.white.withOpacity(0.14), width: 0.6)),
                ),
                child: SafeArea(
                  top: false,
                  child: SizedBox(
                    height: 56,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _buildNavShortcut(Icons.home_outlined, 'Ana səhifə', () => _navigateFromBottomBar(0)),
                        _buildNavShortcut(Icons.play_circle_fill, 'Shorts', null, isActive: true),
                        _buildNavShortcut(Icons.storefront_outlined, 'Alış-Satış', () => _navigateFromBottomBar(2)),
                        _buildNavShortcut(Icons.map_outlined, 'Xəritə', () => _navigateFromBottomBar(3)),
                        _buildNavShortcut(Icons.chat_bubble_outline, 'Mesajlar', () => _navigateFromBottomBar(4)),
                        _buildNavShortcut(Icons.person_outline, 'Profil', () => _navigateFromBottomBar(5)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
    );
  }

  Widget _buildNavShortcut(IconData icon, String label, VoidCallback? onTap, {bool isActive = false}) {
    final color = isActive ? Colors.white : Colors.white60;
    return InkWell(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(color: color, fontSize: 10, fontWeight: isActive ? FontWeight.bold : FontWeight.normal)),
        ],
      ),
    );
  }
}

class _ShortVideoItem extends StatefulWidget {
  final Map<String, dynamic> data;
  final VideoPlayerController? controller;
  final bool isCurrent;
  final bool muted;
  final VoidCallback? onToggleMute;
  final VoidCallback? onRetry;
  final double bottomInset;
  final ValueChanged<int>? onNavigateTab;
  final Future<void> Function(Map<String, dynamic> artisanData)? onOpenArtisanProfile;

  const _ShortVideoItem({
    super.key,
    required this.data,
    this.controller,
    this.isCurrent = true,
    this.muted = false,
    this.onToggleMute,
    this.onRetry,
    this.bottomInset = 0.0,
    this.onNavigateTab,
    this.onOpenArtisanProfile,
  });

  @override
  State<_ShortVideoItem> createState() => _ShortVideoItemState();
}

class _ShortVideoItemState extends State<_ShortVideoItem> {
  static final Map<String, Map<String, dynamic>> _authorProfileCache = {};
  bool _isPlaying = true;
  bool _userPaused = false;
  bool _isMuted = false;

  int _likeCount = 0;
  bool _isLiked = false;
  bool _isSaved = false;
  bool _isFollowing = false;
  int _commentsCount = 0;
  bool _showHeartAnimation = false;
  Offset _heartAnimPosition = Offset.zero;

  String? _authorPhotoBase64;
  String? _authorPhotoUrl;
  String? _authorName;
  String? _authorTrade;
  String? _authorPhone;

  @override
  void initState() {
    super.initState();
    _likeCount = int.tryParse(widget.data['likes']?.toString() ?? '0') ?? 0;
    _commentsCount = int.tryParse(widget.data['commentsCount']?.toString() ?? '0') ?? 0;
    _authorName = widget.data['artisanName'];
    _authorTrade = widget.data['trade'];
    _authorPhone = widget.data['phone'];
    _checkSocialStates();
    _loadAuthorData();
    _attachListener(widget.controller);
    _isPlaying = widget.controller?.value.isPlaying ?? widget.isCurrent;

    // Əgər TikTok videosudursa, TikTok-da silinib-silinmədiyini arxa planda yoxla
    final bool isTikTok = widget.data['isTikTok'] == true ||
        (widget.data['videoUrl']?.toString().contains('tiktok.com') ?? false) ||
        (widget.data['tiktokUrl'] != null && widget.data['tiktokUrl'].toString().isNotEmpty);
    // Qeyd: İzləyici tərəfindən avtomatik video silmə təhlükəsizlik səbəbilə ləğv edilib.
  }

  void _checkSocialStates() async {
    final shortId = widget.data['id']?.toString() ?? '';
    final authorUid = widget.data['userId']?.toString() ?? '';

    // 1. Like yoxlanışı (həm likedBy massivi, həm likes alt-kolleksiyası)
    final user = FirebaseAuth.instance.currentUser;
    final uid = user?.uid;
    final likedBy = widget.data['likedBy'];
    if (uid != null && likedBy is List && likedBy.contains(uid)) {
      if (mounted) setState(() => _isLiked = true);
    } else if (shortId.isNotEmpty) {
      final isLikedSub = await ShortsSocialService.isVideoLiked(shortId);
      if (mounted && isLikedSub) setState(() => _isLiked = true);
    }

    // 2. Save (Seçilmişlər) yoxlanışı
    if (shortId.isNotEmpty) {
      final isSaved = await ShortsSocialService.isVideoSaved(shortId);
      if (mounted) setState(() => _isSaved = isSaved);
    }

    // 3. Follow (İzləmə) yoxlanışı
    if (authorUid.isNotEmpty && authorUid != 'guest') {
      final isFollow = await ShortsSocialService.isArtisanFollowed(authorUid);
      if (mounted) setState(() => _isFollowing = isFollow);
    }
  }

  @override
  void didUpdateWidget(covariant _ShortVideoItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool controllerChanged = oldWidget.controller != widget.controller;
    if (controllerChanged) {
      _detachListener(oldWidget.controller);
      _attachListener(widget.controller);
      _userPaused = false;
    }
    if (!oldWidget.isCurrent && widget.isCurrent) {
      _isPlaying = true;
      _userPaused = false;
    }
    if (widget.isCurrent && (controllerChanged || !oldWidget.isCurrent) && !_userPaused) {
      final c = widget.controller;
      if (c != null && c.value.isInitialized) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !widget.isCurrent || _userPaused) return;
          try {
            if (c.value.isInitialized && !c.value.isPlaying) {
              c.play();
            }
          } catch (_) {}
        });
      }
    } else if (!widget.isCurrent && widget.controller != null && widget.controller!.value.isInitialized) {
      _isPlaying = widget.controller!.value.isPlaying;
    }
  }

  void _attachListener(VideoPlayerController? c) {
    if (c == null) return;
    c.addListener(_videoListener);
  }

  void _detachListener(VideoPlayerController? c) {
    if (c == null) return;
    c.removeListener(_videoListener);
  }

  void _videoListener() {
    if (!mounted) return;
    try {
      final isPlaying = widget.controller?.value.isPlaying ?? false;
      if (isPlaying != _isPlaying) {
        setState(() => _isPlaying = isPlaying);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _detachListener(widget.controller);
    super.dispose();
  }

  void _loadAuthorData() async {
    final photo = widget.data['authorPhotoBase64'] ?? widget.data['photoBase64'];
    if (photo != null && photo.toString().isNotEmpty) {
      if (mounted) setState(() => _authorPhotoBase64 = photo.toString());
    }
    final uid = widget.data['userId']?.toString() ?? '';
    if (uid.isEmpty || uid == 'guest') return;

    final cached = _authorProfileCache[uid];
    if (cached != null) {
      if (mounted) {
        setState(() {
          if ((cached['photoBase64'] ?? '').toString().isNotEmpty) {
            _authorPhotoBase64 = cached['photoBase64'];
          }
          if ((cached['photoUrl'] ?? '').toString().isNotEmpty) {
            _authorPhotoUrl = cached['photoUrl'];
          }
          final fn = cached['fullName']?.toString().trim();
          if (fn != null && fn.isNotEmpty) _authorName = fn;
          final cat = cached['category']?.toString().trim();
          if (cat != null && cat.isNotEmpty) _authorTrade = cat;
          final ph = cached['phone']?.toString().trim();
          if (ph != null && ph.isNotEmpty) _authorPhone = ph;
        });
      }
      return;
    }

    try {
      final doc = await FirebaseFirestore.instance.collection('users').doc(uid).get();
      if (doc.exists) {
        final data = doc.data();
        if (data != null) {
          if (_authorProfileCache.length > 100) {
            _authorProfileCache.remove(_authorProfileCache.keys.first);
          }
          _authorProfileCache[uid] = data;
          if (mounted) {
            setState(() {
              if (data['photoBase64'] != null && data['photoBase64'].toString().isNotEmpty) {
                _authorPhotoBase64 = data['photoBase64'];
              }
              if (data['photoUrl'] != null && data['photoUrl'].toString().isNotEmpty) {
                _authorPhotoUrl = data['photoUrl'];
              }
              final fn = data['fullName']?.toString().trim();
              if (fn != null && fn.isNotEmpty) {
                _authorName = fn;
              }
              final cat = data['category']?.toString().trim();
              if (cat != null && cat.isNotEmpty) {
                _authorTrade = cat;
              }
              final ph = data['phone']?.toString().trim();
              if (ph != null && ph.isNotEmpty) {
                _authorPhone = ph;
              }
            });
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _openArtisanProfile() async {
    final uid = widget.data['userId']?.toString() ?? '';
    final curUser = FirebaseAuth.instance.currentUser;

    // Əgər videonun sahibi hal-hazırda daxil olmuş istifadəçinin özüdürsə,
    // başqa istifadəçi kimi yox, birbaşa tətbiqin əsas Öz Profilinə yönləndiririk!
    if (curUser != null && uid.isNotEmpty && curUser.uid == uid) {
      if (mounted) {
        final wasPlaying = widget.controller?.value.isPlaying ?? false;
        if (wasPlaying) {
          widget.controller?.pause();
          setState(() => _isPlaying = false);
        }

        // Əgər onNavigateTab callback varsa onu çağırırıq
        if (widget.onNavigateTab != null) {
          widget.onNavigateTab!(5);
          return;
        }

        // Navigator.push ilə açılmışsa, 5 dəyəri ilə geri dönürük (HomeScreen tab keçidi üçün)
        if (Navigator.canPop(context)) {
          Navigator.pop(context, 5);
          return;
        }
      }
    }

    final curName = _authorName ?? widget.data['artisanName'] ?? 'Usta';
    final curTrade = _authorTrade ?? widget.data['trade'] ?? 'Usta';
    final curPhone = _authorPhone ?? widget.data['phone'] ?? '';
    Map<String, dynamic> artisanMap = {
      'id': uid,
      'uid': uid,
      'fullName': curName,
      'category': curTrade,
      'phone': curPhone,
      'photoBase64': _authorPhotoBase64 ?? widget.data['authorPhotoBase64'],
      'photoUrl': _authorPhotoUrl ?? widget.data['photoUrl'],
      'videoUrl': widget.data['videoUrl'],
      'rating': 4.9,
      'reviewsCount': 10,
      'city': 'Bakı',
    };

    if (uid.isNotEmpty && uid != 'guest') {
      try {
        final doc = await FirebaseFirestore.instance.collection('users').doc(uid).get();
        if (doc.exists && doc.data() != null) {
          artisanMap = Map<String, dynamic>.from(doc.data()!);
          artisanMap['id'] = doc.id;
          artisanMap['uid'] = doc.id;
        }
      } catch (_) {}
    }

    if (mounted) {
      final wasPlaying = widget.controller?.value.isPlaying ?? false;
      if (wasPlaying) {
        widget.controller?.pause();
        setState(() => _isPlaying = false);
      }

      if (widget.onOpenArtisanProfile != null) {
        await widget.onOpenArtisanProfile!(artisanMap);
      }

      // Profil səhifəsindən geri qayıdanda videonu yenidən davam etdiririk
      if (mounted && widget.isCurrent && widget.controller != null && widget.controller!.value.isInitialized) {
        widget.controller?.play();
        setState(() => _isPlaying = true);
      }
    }
  }

  Future<void> _toggleLike({bool forceLike = false, Offset? tapPos}) async {
    final docId = widget.data['id']?.toString() ?? '';
    if (docId.isEmpty) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
        const SnackBar(duration: Duration(milliseconds: 1300), 
          content: Text('Bəyənmək üçün zəhmət olmasa daxil olun.'),
          backgroundColor: Color(0xFF1769D2),
        ),
      );
      return;
    }

    if (forceLike && _isLiked) {
      // Artıq bəyənilibsə, double-tap zamanı sadəcə ürək animasiyasını göstər
      _triggerHeartAnimation(tapPos);
      return;
    }

    // Əgər ikiqat toxunuşdursa (double-tap), animasiyanı işə sal
    if (forceLike || !_isLiked) {
      _triggerHeartAnimation(tapPos);
    }

    // Optimistic UI yenilənməsi
    final bool newLikedState = forceLike ? true : !_isLiked;
    if (_isLiked == newLikedState) return;

    setState(() {
      _isLiked = newLikedState;
      if (_isLiked) {
        _likeCount++;
      } else {
        if (_likeCount > 0) _likeCount--;
      }
    });

    try {
      await ShortsSocialService.toggleLikeVideo(docId);
    } catch (e) {
      debugPrint('Like error: $e');
    }
  }

  void _triggerHeartAnimation(Offset? tapPos) {
    if (mounted) {
      setState(() {
        _heartAnimPosition = tapPos ?? Offset(MediaQuery.of(context).size.width / 2, MediaQuery.of(context).size.height / 2);
        _showHeartAnimation = true;
      });
      Future.delayed(const Duration(milliseconds: 700), () {
        if (mounted) setState(() => _showHeartAnimation = false);
      });
    }
  }

  Future<void> _toggleFollow() async {
    final authorUid = widget.data['userId']?.toString() ?? '';
    if (authorUid.isEmpty || authorUid == 'guest') return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
        const SnackBar(duration: Duration(milliseconds: 1300), 
          content: Text('Ustanı izləmək üçün daxil olun.'),
          backgroundColor: Color(0xFF1769D2),
        ),
      );
      return;
    }

    if (user.uid == authorUid) {
      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
        const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Öz profilinizi izləyə bilməzsiniz.')),
      );
      return;
    }

    final bool newFollow = !_isFollowing;
    setState(() => _isFollowing = newFollow);

    try {
      final res = await ShortsSocialService.toggleFollowArtisan(authorUid);
      if (mounted) setState(() => _isFollowing = res);
    } catch (e) {
      if (mounted) setState(() => _isFollowing = !newFollow);
      debugPrint('Follow error: $e');
    }
  }

  Future<void> _toggleSave() async {
    final docId = widget.data['id']?.toString() ?? '';
    if (docId.isEmpty) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
        const SnackBar(duration: Duration(milliseconds: 1300), 
          content: Text('Videonu yadda saxlamaq üçün daxil olun.'),
          backgroundColor: Color(0xFF1769D2),
        ),
      );
      return;
    }

    final bool newSaved = !_isSaved;
    setState(() => _isSaved = newSaved);

    try {
      final res = await ShortsSocialService.toggleSaveVideo(docId, widget.data);
      if (mounted) {
        setState(() => _isSaved = res);
        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
          SnackBar(
            content: Text(res ? 'Video seçilmişlərə əlavə edildi!' : 'Video seçilmişlərdən silindi.'),
            duration: const Duration(seconds: 1),
            backgroundColor: res ? const Color(0xFF1769D2) : Colors.black87,
          ),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _isSaved = !newSaved);
      debugPrint('Save error: $e');
    }
  }

  Future<void> _shareVideo() async {
    final title = widget.data['title']?.toString() ?? '';
    final name = _authorName ?? widget.data['artisanName'] ?? 'Usta';
    final url = widget.data['videoUrl']?.toString();

    try {
      await ShortsSocialService.shareVideo(
        title: title,
        artisanName: name,
        videoUrl: url,
      );
    } catch (e) {
      debugPrint('Share error: $e');
    }
  }

  void _showMoreMenu() {
    final currentUser = FirebaseAuth.instance.currentUser;
    final bool isOwnerOrAdmin = currentUser != null &&
        widget.data['userId'] != null &&
        currentUser.uid == widget.data['userId'];

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.symmetric(vertical: 12),
              decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
            ),
            ListTile(
              leading: const Icon(Icons.share_outlined, color: Color(0xFF1769D2)),
              title: const Text('Paylaş'),
              onTap: () {
                Navigator.pop(ctx);
                _shareVideo();
              },
            ),
            ListTile(
              leading: Icon(_isSaved ? Icons.bookmark : Icons.bookmark_border, color: Colors.amber.shade800),
              title: Text(_isSaved ? 'Seçilmişlərdən çıxart' : 'Seçilmişlərə saxla'),
              onTap: () {
                Navigator.pop(ctx);
                _toggleSave();
              },
            ),
            ListTile(
              leading: const Icon(Icons.flag_outlined, color: Colors.orange),
              title: const Text('Şikayət et'),
              onTap: () {
                Navigator.pop(ctx);
                _showReportDialog();
              },
            ),
            if (isOwnerOrAdmin) ...[
              ListTile(
                leading: const Icon(Icons.edit_note_rounded, color: Color(0xFF1769D2)),
                title: const Text('Başlığı Dəyiş', style: TextStyle(color: Color(0xFF1769D2), fontWeight: FontWeight.bold)),
                onTap: () {
                  Navigator.pop(ctx);
                  _showEditTitleDialog();
                },
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.red),
                title: const Text('Videonu Sil', style: TextStyle(color: Colors.red)),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmDeleteVideo();
                },
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _showEditTitleDialog() {
    final curTitle = widget.data['title']?.toString() ?? '';
    final titleCtrl = TextEditingController(text: curTitle);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: const [
            Icon(Icons.edit_note_rounded, color: Color(0xFF1769D2), size: 26),
            SizedBox(width: 8),
            Text('Video Başlığını Dəyiş', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'VipGo Shorts lentində və profilinizdə görünəcək adı daxil edin:',
              style: TextStyle(fontSize: 13, color: Color(0xFF64748B)),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: titleCtrl,
              autofocus: true,
              maxLines: 2,
              maxLength: 100,
              decoration: InputDecoration(
                hintText: 'Məsələn: Kafel-metlax işləri, Mətbəx mebeli...',
                filled: true,
                fillColor: const Color(0xFFF8FAFC),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Ləğv et', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF1769D2),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            ),
            onPressed: () async {
              final newTitle = titleCtrl.text.trim();
              if (newTitle.isEmpty) return;
              Navigator.pop(ctx);

              setState(() {
                widget.data['title'] = newTitle;
              });

              final docId = widget.data['id']?.toString() ?? '';
              if (docId.isNotEmpty) {
                try {
                  await FirebaseFirestore.instance.collection('shorts').doc(docId).update({
                    'title': newTitle,
                  });
                } catch (e) {
                  debugPrint('Shorts title update xətası: $e');
                }
              }

              // Həmçinin posts kolleksiyasında da yeniləyək
              try {
                final videoUrl = widget.data['videoUrl']?.toString() ?? '';
                if (videoUrl.isNotEmpty) {
                  final snap = await FirebaseFirestore.instance
                      .collection('posts')
                      .where('userId', isEqualTo: widget.data['userId'])
                      .where('videoUrl', isEqualTo: videoUrl)
                      .limit(1)
                      .get();
                  for (final d in snap.docs) {
                    await d.reference.update({'title': newTitle});
                  }
                }
              } catch (_) {}

              if (mounted) {
                ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                  const SnackBar(
                    content: Text('Video başlığı uğurla yeniləndi! 🎉'),
                    backgroundColor: Colors.green,
                    duration: Duration(seconds: 2),
                  ),
                );
              }
            },
            child: const Text('Yadda saxla', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  void _showReportDialog() {
    final reasonCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Videonu Şikayət Et'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Bu video VipGo qaydalarını pozursa, səbəbini qeyd edin:', style: TextStyle(fontSize: 13)),
            const SizedBox(height: 12),
            TextField(
              controller: reasonCtrl,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: 'Şikayət səbəbini yazın...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('İmtina')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red, foregroundColor: Colors.white),
            onPressed: () async {
              final reason = reasonCtrl.text.trim();
              if (reason.isEmpty) return;
              Navigator.pop(ctx);
              final docId = widget.data['id']?.toString() ?? '';
              await ShortsSocialService.reportVideo(shortId: docId, reason: reason);
              if (mounted) {
                ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                  const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Şikayətiniz baxılması üçün qeydə alındı.'), backgroundColor: Colors.green),
                );
              }
            },
            child: const Text('Göndər'),
          ),
        ],
      ),
    );
  }

  void _showCommentsModal(String docId) {
    if (docId.isEmpty) return;
    final commentController = TextEditingController();
    bool isPosting = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.70,
            child: Column(
              children: [
                // Başlıq və Say
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: Colors.grey.shade200)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          const Text(
                            'Rəylər',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
                          ),
                          const SizedBox(width: 8),
                          StreamBuilder<QuerySnapshot>(
                            stream: FirebaseFirestore.instance.collection('shorts').doc(docId).collection('comments').snapshots(),
                            builder: (context, snap) {
                              final count = snap.data?.docs.length ?? _commentsCount;
                              return Text(
                                '($count)',
                                style: const TextStyle(color: Colors.grey, fontSize: 14, fontWeight: FontWeight.normal),
                              );
                            },
                          ),
                        ],
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),

                // Rəylər siyahısı
                Expanded(
                  child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: FirebaseFirestore.instance
                        .collection('shorts')
                        .doc(docId)
                        .collection('comments')
                        .orderBy('createdAt', descending: false)
                        .snapshots(),
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final comments = snapshot.data?.docs ?? [];
                      if (comments.isEmpty) {
                        return const Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.chat_bubble_outline, size: 48, color: Colors.grey),
                              SizedBox(height: 8),
                              Text('Hələ ki rəy yazılmayıb', style: TextStyle(color: Colors.grey, fontSize: 14)),
                              Text('İlk rəyi siz yazın! ✍️', style: TextStyle(color: Colors.grey, fontSize: 12)),
                            ],
                          ),
                        );
                      }

                      return ListView.separated(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        itemCount: comments.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 14),
                        itemBuilder: (context, index) {
                          final cDoc = comments[index];
                          final cData = cDoc.data();
                          final String author = cData['userName'] ?? 'İstifadəçi';
                          final String text = cData['text'] ?? '';
                          final String? photoBase64 = cData['userPhotoBase64'];
                          final String commentUserId = (cData['userId'] ?? '').toString();
                          final String videoOwnerId = (widget.data['userId'] ?? '').toString();
                          final currentUserId = FirebaseAuth.instance.currentUser?.uid ?? '';
                          final int commentLikes = int.tryParse(cData['likes']?.toString() ?? '0') ?? 0;

                          // Həm rəy yazan şəxs, həm də videosuna rəy yazılan şəxs (video sahibi) rəyi silə bilər!
                          final bool canDelete = currentUserId.isNotEmpty &&
                              (currentUserId == commentUserId || currentUserId == videoOwnerId);

                          ImageProvider? cAvatar;
                          if (photoBase64 != null && photoBase64.isNotEmpty) {
                            try {
                              cAvatar = MemoryImage(base64Decode(photoBase64));
                            } catch (_) {}
                          }

                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              CircleAvatar(
                                radius: 16,
                                backgroundColor: const Color(0xFF1769D2).withOpacity(0.1),
                                backgroundImage: cAvatar,
                                child: cAvatar == null
                                    ? const Icon(Icons.person, size: 18, color: Color(0xFF1769D2))
                                    : null,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Text(
                                          author,
                                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A)),
                                        ),
                                        if (commentUserId == videoOwnerId) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFF1769D2).withOpacity(0.12),
                                              borderRadius: BorderRadius.circular(4),
                                            ),
                                            child: const Text(
                                              'Müəllif',
                                              style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF1769D2)),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      text,
                                      style: const TextStyle(fontSize: 13, color: Colors.black87),
                                    ),
                                  ],
                                ),
                              ),
                              // Şərh Bəyənmə və Silmə menyusu
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  InkWell(
                                    onTap: () async {
                                      if (currentUserId.isEmpty) {
                                        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                                          const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Bəyənmək üçün daxil olun')),
                                        );
                                        return;
                                      }
                                      await ShortsSocialService.toggleLikeComment(docId, cDoc.id);
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: Column(
                                        children: [
                                          const Icon(Icons.favorite_border, size: 16, color: Colors.grey),
                                          if (commentLikes > 0)
                                            Text(
                                              '$commentLikes',
                                              style: const TextStyle(fontSize: 10, color: Colors.grey),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (canDelete) ...[
                                    const SizedBox(width: 4),
                                    IconButton(
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(),
                                      icon: const Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                                      onPressed: () async {
                                        final confirm = await showDialog<bool>(
                                          context: context,
                                          builder: (delCtx) => AlertDialog(
                                            title: const Text('Rəyi Sil'),
                                            content: const Text('Bu rəyi silmək istədiyinizdən əminsiniz?'),
                                            actions: [
                                              TextButton(onPressed: () => Navigator.pop(delCtx, false), child: const Text('İmtina')),
                                              ElevatedButton(
                                                style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                                                onPressed: () => Navigator.pop(delCtx, true),
                                                child: const Text('Sil', style: TextStyle(color: Colors.white)),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (confirm == true) {
                                          await ShortsSocialService.deleteComment(docId, cDoc.id);
                                        }
                                      },
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),

                // Rəy daxil etmə sahəsi
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    border: Border(top: BorderSide(color: Colors.grey.shade200)),
                  ),
                  child: SafeArea(
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: commentController,
                            decoration: InputDecoration(
                              hintText: 'Rəy bildirin...',
                              hintStyle: const TextStyle(fontSize: 13),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide(color: Colors.grey.shade300),
                              ),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          icon: isPosting
                              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.send_rounded, color: Color(0xFF1769D2)),
                          onPressed: isPosting
                              ? null
                              : () async {
                                  final text = commentController.text.trim();
                                  if (text.isEmpty) return;

                                  final user = FirebaseAuth.instance.currentUser;
                                  if (user == null) {
                                    ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                                      const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Rəy yazmaq üçün daxil olun.')),
                                    );
                                    return;
                                  }

                                  setModalState(() => isPosting = true);

                                  String userName = user.displayName ?? 'İstifadəçi';
                                  String? userPhoto;

                                  try {
                                    final uDoc = await FirebaseFirestore.instance.collection('users').doc(user.uid).get();
                                    if (uDoc.exists) {
                                      userName = uDoc.data()?['fullName'] ?? userName;
                                      userPhoto = uDoc.data()?['photoBase64'];
                                    }
                                  } catch (_) {}

                                  try {
                                    await ShortsSocialService.addComment(
                                      shortId: docId,
                                      text: text,
                                      userName: userName,
                                      userPhotoBase64: userPhoto,
                                    );
                                    commentController.clear();
                                  } catch (e) {
                                    debugPrint('Rəy əlavə xətası: $e');
                                  } finally {
                                    if (ctx.mounted) setModalState(() => isPosting = false);
                                  }
                                },
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleMute() async {
    final c = widget.controller;
    if (c == null) return;
    setState(() {
      _isMuted = !_isMuted;
    });
    await c.setVolume(_isMuted ? 0 : 1.0);
  }

  /// Video player-in qaytardığı aspectRatio dəyərini düzəldir.
  /// video_player 2.9+ Android-də rotationCorrection (90/270°) olduqda
  /// c.value.aspectRatio-nu avtomatik swap etmir — bunu burada düzəldirik.
  double _correctAspectRatio(VideoPlayerController c) {
    final raw = c.value.aspectRatio;
    if (raw <= 0 || raw.isNaN || raw.isInfinite) return 9.0 / 16.0;

    // rotationCorrection 90 və ya 270 dərəcədirsə video əslində fırlanmışdır —
    // width/height swap olunmalıdır, buna görə nisbət tərsinə çevrilir.
    final int rot = c.value.rotationCorrection;
    if (rot == 90 || rot == 270) {
      return 1.0 / raw;
    }
    return raw;
  }

  void _togglePlay() {
    final c = widget.controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
        _isPlaying = false;
        _userPaused = true;
      } else {
        c.play();
        _isPlaying = true;
        _userPaused = false;
      }
    });
  }

  Future<void> _makeCall(String phone) async {
    final clean = phone.replaceAll(RegExp(r'[^\d+]'), '');
    final Uri uri = Uri(scheme: 'tel', path: clean);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  Future<void> _openWhatsApp(String phone) async {
    var clean = phone.replaceAll(RegExp(r'[^\d]'), '');
    if (clean.startsWith('0')) clean = '994${clean.substring(1)}';
    final Uri uri = Uri.parse('https://wa.me/$clean');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _confirmDeleteVideo() async {
    final docId = widget.data['id'];
    if (docId == null || docId.toString().isEmpty) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Shorts Videosunu Sil'),
        content: const Text('Bu videonu silmək istədiyinizdən əminsiniz?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Xeyr'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Bəli, Sil', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      try {
        await ShortsSocialService.deleteShortVideoCompletely(docId.toString());
        if (mounted) {
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            const SnackBar(duration: Duration(milliseconds: 1300), content: Text('Video uğurla silindi!')),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            SnackBar(duration: const Duration(milliseconds: 1300), content: Text('Silmə xətası: $e')),
          );
        }
      }
    }
  }

  Widget _buildCoverImage(Map<String, dynamic> data) {
    final String? thumbnailBase64 = data['thumbnailBase64'];
    final String? thumbnailUrl = data['thumbnailUrl'];
    final String trade = (data['trade'] ?? '').toString();

    final tr = trade.toLowerCase();
    List<Color> gColors = const [Color(0xFF2563EB), Color(0xFF1D4ED8)];
    IconData trIcon = Icons.handyman_rounded;
    if (tr.contains('santexnik') || tr.contains('su')) {
      gColors = const [Color(0xFF0284C7), Color(0xFF0369A1)];
      trIcon = Icons.water_drop_rounded;
    } else if (tr.contains('elektrik') || tr.contains('işıq')) {
      gColors = const [Color(0xFFD97706), Color(0xFFB45309)];
      trIcon = Icons.bolt_rounded;
    } else if (tr.contains('tikinti') || tr.contains('hörgü')) {
      gColors = const [Color(0xFFEA580C), Color(0xFFC2410C)];
      trIcon = Icons.foundation_rounded;
    } else if (tr.contains('mebel')) {
      gColors = const [Color(0xFF92400E), Color(0xFF78350F)];
      trIcon = Icons.chair_rounded;
    }

    // Video tam açılana qədər parlaq və estetik fon
    final fallbackWidget = Container(
      width: double.infinity,
      height: double.infinity,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: gColors,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 58,
                  height: 58,
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.22),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white.withOpacity(0.4), width: 1.5),
                  ),
                  child: Icon(trIcon, color: Colors.white, size: 30),
                ),
                const SizedBox(height: 12),
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    if (thumbnailBase64 != null && thumbnailBase64.isNotEmpty) {
      try {
        return Center(
          child: Image.memory(
            base64Decode(thumbnailBase64),
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            errorBuilder: (_, __, ___) => fallbackWidget,
          ),
        );
      } catch (_) {}
    }

    if (thumbnailUrl != null && thumbnailUrl.isNotEmpty) {
      return Center(
        child: Image.network(
          thumbnailUrl,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          loadingBuilder: (context, child, loadingProgress) {
            if (loadingProgress == null) return child;
            return fallbackWidget;
          },
          errorBuilder: (_, __, ___) => fallbackWidget,
        ),
      );
    }

    return fallbackWidget;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    bool isReady = false;
    if (c != null) {
      try {
        isReady = c.value.isInitialized && !c.value.hasError;
      } catch (_) {}
    }
    final bool isTikTok = widget.data['isTikTok'] == true ||
        (widget.data['videoUrl']?.toString().contains('tiktok.com') ?? false) ||
        (widget.data['tiktokUrl'] != null && widget.data['tiktokUrl'].toString().isNotEmpty);
    final bool hasNativeController = c != null;
    final currentUser = FirebaseAuth.instance.currentUser;
    final bool isOwnerOrAdmin = currentUser != null &&
        widget.data['userId'] != null &&
        currentUser.uid == widget.data['userId'];
    final double sysBottom = MediaQuery.of(context).padding.bottom;
    final double baseBottom = widget.bottomInset + sysBottom;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: hasNativeController ? _togglePlay : null,
      onDoubleTapDown: (details) {
        _toggleLike(forceLike: true, tapPos: details.globalPosition);
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 0. VİDEO EKRANI (NATIVE PLAYER VƏ YA FALLBACK TIKTOK EMBED)
          if (hasNativeController) ...[
            if (isReady && c.value.size.width > 0 && c.value.size.height > 0)
              Container(
                color: Colors.black,
                alignment: Alignment.center,
                child: AspectRatio(
                  aspectRatio: _correctAspectRatio(c),
                  child: VideoPlayer(c),
                ),
              )
            else
              _buildCoverImage(widget.data),
          ] else if (isTikTok && kIsWeb)
            TikTokEmbedView(
              videoId: (widget.data['videoId'] ?? '').toString(),
              embedUrl: widget.data['embedUrl']?.toString() ?? widget.data['videoUrl']?.toString(),
              originalUrl: widget.data['tiktokUrl']?.toString() ?? widget.data['videoUrl']?.toString(),
              title: widget.data['title']?.toString(),
              authorName: widget.data['artisanName']?.toString(),
              thumbnailUrl: widget.data['thumbnailUrl']?.toString(),
            )
          else
            _buildCoverImage(widget.data),

          // Video buferlənərkən zərif balaca fırlanan çarx (yalnız video ifa olunmursa göstərilir)
          if (c != null && isReady && c.value.isBuffering && !c.value.isPlaying)
            const Center(
              child: SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70),
              ),
            ),

          // Pause olduqda mərkəzdə Play ikonu (yalnız istifadəçi pause etdikdə)
          if (_userPaused && !_isPlaying && isReady)
            Center(
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.play_arrow, size: 50, color: Colors.white),
              ),
            ),

          // İkiqat toxunuş zamanı TikTok tipli parlayan ürək animasiyası
          if (_showHeartAnimation)
            Positioned(
              left: _heartAnimPosition.dx - 45,
              top: _heartAnimPosition.dy - 45,
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 0.0, end: 1.2),
                duration: const Duration(milliseconds: 400),
                curve: Curves.elasticOut,
                builder: (context, scale, child) {
                  return Transform.scale(
                    scale: scale,
                    child: const Icon(
                      Icons.favorite,
                      color: Colors.redAccent,
                      size: 90,
                      shadows: [
                        Shadow(color: Colors.black45, blurRadius: 10),
                      ],
                    ),
                  );
                },
              ),
            ),

          // Qradiyent örtük
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Colors.transparent,
                  Colors.black.withOpacity(0.85),
                ],
                begin: Alignment.center,
                end: Alignment.bottomCenter,
              ),
            ),
          ),

          // Web üçün Səsi Aç bildirişi
          if (isReady && _isMuted)
            Positioned(
              top: 50,
              right: 16,
              child: GestureDetector(
                onTap: _toggleMute,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade700,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withOpacity(0.3), blurRadius: 6),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: const [
                      Icon(Icons.volume_off, color: Colors.white, size: 16),
                      SizedBox(width: 6),
                      Text('Səsi Aç', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                    ],
                  ),
                ),
              ),
            ),

          // TikTok Nişanı
          if (isTikTok)
            Positioned(
              top: 50,
              right: 16,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.7),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFFFE2C55), width: 1.5),
                  boxShadow: [
                    BoxShadow(color: const Color(0xFFFE2C55).withOpacity(0.4), blurRadius: 8),
                  ],
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.music_note, color: Color(0xFFFE2C55), size: 13),
                    SizedBox(width: 5),
                    Text('TikTok', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                  ],
                ),
              ),
            ),

          // Sağ tərəfdəki TikTok tipli sosial düymələr
          Positioned(
            right: 10,
            bottom: baseBottom + 44,
            child: Builder(
              builder: (context) {
                final currentUser = FirebaseAuth.instance.currentUser;
                final authorUid = widget.data['userId']?.toString() ?? '';
                final bool isOwner = currentUser != null && currentUser.uid == authorUid;

                ImageProvider? aAvatar;
                if (_authorPhotoBase64 != null && _authorPhotoBase64!.isNotEmpty) {
                  try {
                    aAvatar = MemoryImage(base64Decode(_authorPhotoBase64!));
                  } catch (_) {}
                } else if (_authorPhotoUrl != null && _authorPhotoUrl!.isNotEmpty) {
                  aAvatar = NetworkImage(_authorPhotoUrl!);
                }

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 1. Profil avatarı və üstəgəl (+) Follow düyməsi
                    Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.bottomCenter,
                      children: [
                        GestureDetector(
                          onTap: _openArtisanProfile,
                          child: Container(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: CircleAvatar(
                              radius: 22,
                              backgroundColor: Colors.grey.shade300,
                              backgroundImage: aAvatar,
                              child: aAvatar == null
                                  ? const Icon(Icons.person, color: Color(0xFF1769D2), size: 24)
                                  : null,
                            ),
                          ),
                        ),
                        if (!isOwner && !_isFollowing && authorUid.isNotEmpty && authorUid != 'guest')
                          Positioned(
                            bottom: -7,
                            child: GestureDetector(
                              onTap: _toggleFollow,
                              child: Container(
                                padding: const EdgeInsets.all(2),
                                decoration: const BoxDecoration(
                                  color: Color(0xFF1769D2),
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(color: Colors.black38, blurRadius: 4),
                                  ],
                                ),
                                child: const Icon(Icons.add, color: Colors.white, size: 14),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // 2. Bəyənmə (Like / Unlike)
                    _buildSideAction(
                      _isLiked ? Icons.favorite : Icons.favorite_border,
                      _likeCount > 0 ? '$_likeCount' : '',
                      _isLiked ? Colors.red : Colors.white,
                      onTap: () => _toggleLike(),
                    ),
                    const SizedBox(height: 10),

                    // 3. Rəylər (Comments)
                    StreamBuilder<QuerySnapshot>(
                      stream: FirebaseFirestore.instance
                          .collection('shorts')
                          .doc(widget.data['id']?.toString() ?? '')
                          .collection('comments')
                          .snapshots(),
                      builder: (context, snap) {
                        final cCount = snap.data?.docs.length ?? _commentsCount;
                        return _buildSideAction(
                          Icons.chat_bubble_rounded,
                          cCount > 0 ? '$cCount' : '',
                          Colors.white,
                          onTap: () => _showCommentsModal(widget.data['id']?.toString() ?? ''),
                        );
                      },
                    ),
                    const SizedBox(height: 10),

                    // 4. Seçilmişlər (Save / Bookmark) - İkon əsaslı
                    _buildSideAction(
                      _isSaved ? Icons.bookmark : Icons.bookmark_border,
                      '',
                      _isSaved ? Colors.amber : Colors.white,
                      onTap: _toggleSave,
                    ),
                    const SizedBox(height: 10),

                    // 5. Paylaş (Share) - İkon əsaslı
                    _buildSideAction(
                      Icons.share_rounded,
                      '',
                      Colors.white,
                      onTap: _shareVideo,
                    ),
                    const SizedBox(height: 10),

                    // 6. Səs (Mute/Unmute)
                    _buildSideAction(
                      (widget.muted || _isMuted) ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                      '',
                      (widget.muted || _isMuted) ? Colors.amber : Colors.white,
                      onTap: () {
                        widget.onToggleMute?.call();
                        _toggleMute();
                      },
                    ),
                    const SizedBox(height: 10),

                    // 7. Əlavə Menyu (Üç nöqtə)
                    _buildSideAction(
                      Icons.more_horiz,
                      '',
                      Colors.white70,
                      onTap: _showMoreMenu,
                    ),
                  ],
                );
              },
            ),
          ),

          // Aşağı sol tərəfdəki usta məlumatı, Açıqlama və Hashtaglar
          // İrəliləmə xəttinin (36px) tam YUXARISINDA yerləşir — hashtagların üstünə düşmür
          Positioned(
            left: 16,
            right: 86,
            bottom: baseBottom + 44,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _openArtisanProfile,
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          '@${_authorName ?? widget.data['artisanName'] ?? 'VipGo'}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1769D2).withOpacity(0.85),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          _authorTrade ?? widget.data['trade'] ?? 'Usta',
                          style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Text(
                        widget.data['title'] ?? '',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 13.5),
                      ),
                    ),
                    if (isOwnerOrAdmin)
                      GestureDetector(
                        onTap: _showEditTitleDialog,
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          margin: const EdgeInsets.only(left: 6),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white30, width: 0.8),
                          ),
                          child: const Icon(Icons.edit, color: Colors.white, size: 13),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                // Hashtaglar
                Wrap(
                  spacing: 6,
                  children: [
                    Text(
                      '#${(_authorTrade ?? widget.data['trade'] ?? 'usta').toString().toLowerCase().replaceAll(' ', '')}',
                      style: const TextStyle(color: Color(0xFF64B5F6), fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                    const Text(
                      '#ustago #təmir #xidmət',
                      style: TextStyle(color: Color(0xFF64B5F6), fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // TikTok tipli Video Scrubber (İrəli/Geri çəkmə və Vaxt göstəricisi)
          // Aşağı menyunun düz üstündə, hashtaglardan ayrıca 36px zolaqda yerləşir
          if (c != null && isReady)
            Positioned(
              left: 0,
              right: 0,
              bottom: baseBottom,
              child: _TikTokVideoScrubber(controller: c),
            ),
        ],
      ),
    );
  }

  Widget _buildSideAction(IconData icon, String label, Color color, {VoidCallback? onTap}) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.35),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: color, size: 26),
            ),
            if (label.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                label,
                style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// TikTok tipli Video İrəli/Geri Çəkmə (Scrubber) və Vaxt Göstəricisi
class _TikTokVideoScrubber extends StatefulWidget {
  final VideoPlayerController controller;
  const _TikTokVideoScrubber({required this.controller});

  @override
  State<_TikTokVideoScrubber> createState() => _TikTokVideoScrubberState();
}

class _TikTokVideoScrubberState extends State<_TikTokVideoScrubber> {
  bool _isDragging = false;
  double _dragValue = 0.0;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onUpdate);
  }

  @override
  void didUpdateWidget(covariant _TikTokVideoScrubber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onUpdate);
      widget.controller.addListener(_onUpdate);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onUpdate);
    super.dispose();
  }

  void _onUpdate() {
    if (!mounted || _isDragging) return;
    setState(() {});
  }

  String _formatTime(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.controller.value.duration;
    if (duration == Duration.zero) return const SizedBox.shrink();

    final position = _isDragging
        ? duration * _dragValue
        : widget.controller.value.position;

    final progress = duration.inMilliseconds > 0
        ? (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Drag edəndə mərkəzdə görünən böyük vaxt göstəricisi (TikTok kimi)
        if (_isDragging)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            margin: const EdgeInsets.only(bottom: 6),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.8),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white24, width: 1),
            ),
            child: Text(
              '${_formatTime(position)} / ${_formatTime(duration)}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.bold,
                letterSpacing: 0.5,
              ),
            ),
          ),

        // İrəli/Geri çəkmə zolağı (Interactive Slider)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final double trackWidth = constraints.maxWidth > 0 ? constraints.maxWidth : 1.0;
              final double thumbSize = _isDragging ? 16.0 : 10.0;
              final double maxThumbLeft = (trackWidth - thumbSize).clamp(0.0, trackWidth);
              final double thumbLeft = ((trackWidth * progress) - (thumbSize / 2)).clamp(0.0, maxThumbLeft);

              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (details) {
                  setState(() {
                    _isDragging = true;
                  });
                  widget.controller.pause();
                },
                onHorizontalDragUpdate: (details) {
                  final newPercent = (details.localPosition.dx / trackWidth).clamp(0.0, 1.0);
                  setState(() {
                    _dragValue = newPercent;
                  });
                  final target = duration * newPercent;
                  widget.controller.seekTo(target);
                },
                onHorizontalDragEnd: (details) {
                  final target = duration * _dragValue;
                  widget.controller.seekTo(target).then((_) {
                    if (mounted) {
                      widget.controller.play();
                      setState(() {
                        _isDragging = false;
                      });
                    }
                  });
                },
                onTapDown: (details) {
                  final percent = (details.localPosition.dx / trackWidth).clamp(0.0, 1.0);
                  final target = duration * percent;
                  widget.controller.seekTo(target);
                },
                child: Container(
                  height: 36,
                  color: Colors.transparent,
                  alignment: Alignment.center,
                  child: SizedBox(
                    height: 20,
                    child: Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.centerLeft,
                      children: [
                        // Arxa zolaq (boz)
                        Container(
                          height: _isDragging ? 6.0 : 3.5,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.35),
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        // Dolmuş zolaq (mavi / sürüşdürəndə qırmızı)
                        FractionallySizedBox(
                          widthFactor: progress,
                          child: Container(
                            height: _isDragging ? 6.0 : 3.5,
                            decoration: BoxDecoration(
                              color: _isDragging ? Colors.redAccent : const Color(0xFF38BDF8),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ),
                        // Həmişə görünən barmaq nöqtəsi (Thumb)
                        Positioned(
                          left: thumbLeft,
                          child: Container(
                            width: thumbSize,
                            height: thumbSize,
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(color: Colors.black45, blurRadius: 4),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
