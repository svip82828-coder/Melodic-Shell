import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../unblock/expiring_set.dart';
import '../unblock/unblock_source.dart';
import '../playback_log_service.dart';
import 'kuwo_models.dart';

class _Resolved {
  _Resolved(this.url, this.at);
  final String url;
  final DateTime at;
  bool get isExpired =>
      DateTime.now().difference(at) > KuwoPlaybackService.urlTtl;
}

class _Meta {
  const _Meta({
    required this.keyword,
    required this.durationMs,
    this.name,
    this.singer,
  });
  final String keyword;
  final int durationMs;
  final String? name;
  final String? singer;
}

/// 酷我播放地址解析与模型转换（MVP）。
///
/// 取址优先级：海棠 kw.php（lossless 给完整 FLAC）→ 解灰链 `resolve(kw)`
/// （走 LX 的回避聚合等）→ 酷我自家 antiserver（纯文本，有时是「请到 APP
/// 收听」提示音，放最后）。
class KuwoPlaybackService {
  KuwoPlaybackService._();
  static final KuwoPlaybackService instance = KuwoPlaybackService._();

  static const Duration urlTtl = Duration(minutes: 45);

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );

  final Map<String, _Resolved> _cache = {};
  final ExpiringSet<String> _unresolvable = ExpiringSet(
    const Duration(minutes: 10),
  );
  final Map<String, _Meta> _meta = {};
  final Map<String, Future<String?>> _inflight = {};

  // 全局并发闸（和酷狗同理，避免冷启动多路请求叠加被限流）。
  static const int _maxConcurrent = 5;
  int _active = 0;
  final List<Completer<void>> _waiting = [];

  Future<void> _acquire() {
    if (_active < _maxConcurrent) {
      _active++;
      return Future.value();
    }
    final c = Completer<void>();
    _waiting.add(c);
    return c.future;
  }

  void _release() {
    if (_waiting.isNotEmpty) {
      _waiting.removeAt(0).complete();
      return;
    }
    _active--;
  }

  /// 缓存 key 带上音质：先播过（默认档）再按别的档下载，不能拿到缓存里的那条。
  static String _qualityKey(String id, String? quality) {
    final raw = (quality ?? '').trim().toLowerCase();
    final q = raw.isEmpty
        ? UnblockSourceService.instance.effectiveQuality.trim().toLowerCase()
        : raw;
    return '$id|$q';
  }

  Future<String?> resolveStreamUrl(
    String rid, {
    bool force = false,
    String? quality,
  }) async {
    final key = _qualityKey(rid, quality);
    if (!force) {
      final cached = _cache[key];
      if (cached != null && !cached.isExpired) return cached.url;
      if (_unresolvable.contains(key)) return null;
      final pending = _inflight[key];
      if (pending != null) return pending;
    }
    final future = _guarded(rid, key, quality);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<String?> _guarded(String rid, String cacheKey, String? quality) async {
    await _acquire();
    try {
      return await _resolveOnce(rid, cacheKey, quality);
    } finally {
      _release();
    }
  }

  Future<String?> _resolveOnce(
    String rid,
    String cacheKey,
    String? quality,
  ) async {
    final meta = _meta[rid];
    final q = (quality == null || quality.trim().isEmpty)
        ? UnblockSourceService.instance.effectiveQuality
        : quality.trim();
    String? url;
    try {
      // 海棠按 rid 是酷我自家，先给它 1.2 秒，再换别的平台互抢。
      final (resolved, label) = await UnblockSourceService.instance
          .resolveLabeled(
            platform: 'kw',
            songId: rid,
            keyword: meta?.keyword,
            durationMs: meta?.durationMs ?? 0,
            name: meta?.name,
            singer: meta?.singer,
            ownFetch: () => _viaHaitangw(rid, q),
            ownLabel: '海棠',
            quality: q,
          );
      url = resolved;
      if (url != null && url.isNotEmpty) {
        final sourceLabel = label == '第三方'
            ? (UnblockSourceService.instance.lastSourceLabel ?? '第三方')
            : label;
        PlaybackLogService.instance.log(
          title: meta?.name ?? rid,
          platform: 'kw',
          source: sourceLabel,
        );
      }
    } catch (e) {
      debugPrint('[酷我] 取址异常 $rid：$e');
    }
    if (url == null || url.isEmpty) {
      if (!UnblockSourceService.instance.isRateLimited) {
        _unresolvable.add(cacheKey);
      }
      return null;
    }
    // 保留音源给的协议。酷我和第三方 CDN 很多只开 80 端口，把 http 改成
    // https 后，mpv 的 mbedtls 握手会被对端直接关掉（-0x7280 CONN_EOF），
    // 接着报 Failed to recognize file format。Android 已允许明文，
    // kuwo.cn 在 iOS ATS 例外里；mpv 自己走 mbedtls，不经过系统明文限制。
    _cache[cacheKey] = _Resolved(url, DateTime.now());
    return url;
  }

  /// 海棠酷我：302 重定向，地址在 Location 头；关掉跟随别把整首下进内存。
  Future<String?> _viaHaitangw(String rid, String quality) async {
    try {
      final res = await _dio.get<void>(
        'https://musicapi.haitangw.net/music/kw.php',
        queryParameters: {'type': 'mp3', 'id': rid, 'level': _htLevel(quality)},
        options: Options(
          followRedirects: false,
          validateStatus: (c) => c != null && c < 400,
        ),
      );
      final loc = res.headers.value('location');
      if (loc == null || loc.isEmpty) return null;
      return loc;
    } on DioException {
      return null;
    }
  }

  static String _htLevel(String quality) {
    switch (quality.trim().toLowerCase()) {
      case 'flac':
      case 'flac24bit':
      case 'hires':
      case 'lossless':
        return 'lossless';
      default:
        return '320k';
    }
  }

  /// 酷我自家 antiserver 已失效（9 秒超时 / 提示音），不再调用。
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      songs.length > 1
      ? UnblockSourceService.runInBackground(() => _prepareQueue(songs))
      : _prepareQueue(songs);

  Future<List<SongEntity>> _prepareQueue(List<SongEntity> songs) async {
    final pending = <String>[];
    for (final song in songs) {
      final rid = SongSource.decodeKuwo(song.id);
      if (rid == null) continue;
      _remember(song, rid);
      final key = _qualityKey(rid, null);
      if (_cache[key]?.isExpired == false) continue;
      if (_unresolvable.contains(key)) continue;
      pending.add(rid);
    }
    await Future.wait([for (final rid in pending) resolveStreamUrl(rid)]);

    final playable = <SongEntity>[];
    var dropped = 0;
    for (final song in songs) {
      final rid = SongSource.decodeKuwo(song.id);
      if (rid == null) {
        playable.add(song);
        continue;
      }
      if (_unresolvable.contains(_qualityKey(rid, null))) {
        dropped++;
        continue;
      }
      playable.add(song);
    }
    debugPrint('[播放队列] 酷我：${songs.length} 首（可播 ${playable.length}，跳过 $dropped）');
    return playable;
  }

  void _remember(SongEntity song, String rid) {
    if (_meta.containsKey(rid)) return;
    _meta[rid] = _Meta(
      keyword: '${song.title} ${song.artistDisplayName}'.trim(),
      durationMs: song.durationMs ?? 0,
      name: song.title,
      singer: song.artistDisplayName,
    );
  }

  void invalidate(String rid) {
    final prefix = '$rid|';
    _cache.removeWhere((k, _) => k.startsWith(prefix));
    _unresolvable.removeWhere((k) => k.startsWith(prefix));
    _inflight.removeWhere((k, _) => k.startsWith(prefix));
  }

  void clear() {
    _cache.clear();
    _unresolvable.clear();
    _inflight.clear();
  }

  static Map<String, String> streamHeaders() => const {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  };

  static SongEntity toSongEntity(KuwoSong song) {
    return SongEntity(
      id: SongSource.encodeKuwo(song.rid),
      title: song.name,
      artist: jsonEncode([
        for (final name in song.artists.split(' / ').where((n) => n.isNotEmpty))
          {'guid': '', 'name': name},
      ]),
      album: jsonEncode({'guid': '', 'name': song.album}),
      uri: 'https://www.kuwo.cn/play_detail/${song.rid}',
      headersJson: jsonEncode(streamHeaders()),
      durationMs: song.durationMs,
      coverId: song.coverUrl,
      format: 'mp3',
      isVip: song.isVip,
    );
  }
}
