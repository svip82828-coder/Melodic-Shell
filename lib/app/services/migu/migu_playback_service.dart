import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../unblock/expiring_set.dart';
import '../unblock/unblock_source.dart';
import '../playback_log_service.dart';
import 'migu_models.dart';

class _Resolved {
  _Resolved(this.url, this.at);
  final String url;
  final DateTime at;
  bool get isExpired =>
      DateTime.now().difference(at) > MiguPlaybackService.urlTtl;
}

class _Meta {
  const _Meta({
    required this.keyword,
    required this.durationMs,
    required this.contentId,
    required this.name,
    required this.singer,
  });
  final String keyword;
  final int durationMs;
  final String contentId;
  final String name;
  final String singer;
}

/// 咪咕播放地址解析与模型转换。
///
/// 取址走解灰链 `resolve(mg)` —— 聚合 / LX 的 mg 后端（回避、星海、listen-url、
/// zddyr…），免登录也能出地址。带上 name/singer，按歌名搜的后端也能命中。
///
/// 咪咕自家直连 `listenSong.do` 即便登录也只回「暂不提供试听地址」（要完整 SSO
/// 交换 + 签名，不划算），已弃用；登录态只用于显示 / 后续歌单收藏，不参与取址。
class MiguPlaybackService {
  MiguPlaybackService._();
  static final MiguPlaybackService instance = MiguPlaybackService._();

  static const Duration urlTtl = Duration(minutes: 45);

  final Map<String, _Resolved> _cache = {};
  final ExpiringSet<String> _unresolvable = ExpiringSet(
    const Duration(minutes: 10),
  );
  final Map<String, _Meta> _meta = {};
  final Map<String, Future<String?>> _inflight = {};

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

  /// [song] 给上就先记下它的歌名/歌手 —— 恢复播放 / 直接点播时 _meta 可能是空的，
  /// 没有歌名，按歌名搜酷狗/酷我的兜底就会被跳过（keyword 空直接 return）。
  /// 缓存 key 带上音质：先播过（默认档）再按别的档下载，不能拿到缓存里的那条。
  static String _qualityKey(String id, String? quality) {
    final raw = (quality ?? '').trim().toLowerCase();
    final q = raw.isEmpty
        ? UnblockSourceService.instance.effectiveQuality.trim().toLowerCase()
        : raw;
    return '$id|$q';
  }

  Future<String?> resolveStreamUrl(
    String copyrightId, {
    bool force = false,
    SongEntity? song,
    String? quality,
  }) async {
    if (song != null) _remember(song, copyrightId);
    final key = _qualityKey(copyrightId, quality);
    if (!force) {
      final cached = _cache[key];
      if (cached != null && !cached.isExpired) return cached.url;
      if (_unresolvable.contains(key)) return null;
      final pending = _inflight[key];
      if (pending != null) return pending;
    }
    final future = _guarded(copyrightId, key, quality);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<String?> _guarded(
    String copyrightId,
    String cacheKey,
    String? quality,
  ) async {
    await _acquire();
    try {
      return await _resolveOnce(copyrightId, cacheKey, quality);
    } finally {
      _release();
    }
  }

  Future<String?> _resolveOnce(
    String copyrightId,
    String cacheKey,
    String? quality,
  ) async {
    final meta = _meta[copyrightId];
    String? url;
    try {
      // 咪咕没有自己的直连，全靠解灰链：脚本 / 聆澜 / ikun 按 id 竞速，
      // 都没货再按歌名搜兜底（都在 resolve(mg) 里做完了）。
      url = await UnblockSourceService.instance.resolve(
        platform: 'mg',
        songId: copyrightId,
        keyword: meta?.keyword,
        durationMs: meta?.durationMs ?? 0,
        name: meta?.name,
        singer: meta?.singer,
        quality: quality,
      );
      if (url != null && url.isNotEmpty) {
        PlaybackLogService.instance.log(
          title: meta?.name ?? copyrightId,
          platform: 'mg',
          source: UnblockSourceService.instance.lastSourceLabel ?? '第三方',
        );
      }
    } catch (e) {
      debugPrint('[咪咕] 取址异常 $copyrightId：$e');
    }
    if (url == null || url.isEmpty) {
      if (!UnblockSourceService.instance.isRateLimited) {
        _unresolvable.add(cacheKey);
      }
      return null;
    }
    final secure = url.startsWith('http://')
        ? url.replaceFirst('http://', 'https://')
        : url;
    _cache[cacheKey] = _Resolved(secure, DateTime.now());
    return secure;
  }

  /// 只有一首（刚点的那首）按前台处理；多首（队列其余部分）按后台预取，
  /// 不抢「优先走外置音源」和 LX 串行闸的前台位置。
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      songs.length > 1
      ? UnblockSourceService.runInBackground(() => _prepareQueue(songs))
      : _prepareQueue(songs);

  Future<List<SongEntity>> _prepareQueue(List<SongEntity> songs) async {
    final pending = <String>[];
    for (final song in songs) {
      final cid = SongSource.decodeMigu(song.id);
      if (cid == null) continue;
      _remember(song, cid);
      final key = _qualityKey(cid, null);
      if (_cache[key]?.isExpired == false) continue;
      if (_unresolvable.contains(key)) continue;
      pending.add(cid);
    }
    await Future.wait([for (final cid in pending) resolveStreamUrl(cid)]);

    final playable = <SongEntity>[];
    var dropped = 0;
    for (final song in songs) {
      final cid = SongSource.decodeMigu(song.id);
      if (cid == null) {
        playable.add(song);
        continue;
      }
      if (_unresolvable.contains(_qualityKey(cid, null))) {
        dropped++;
        continue;
      }
      playable.add(song);
    }
    debugPrint('[播放队列] 咪咕：${songs.length} 首（可播 ${playable.length}，跳过 $dropped）');
    return playable;
  }

  void _remember(SongEntity song, String copyrightId) {
    if (_meta.containsKey(copyrightId)) return;
    final singer = song.artistDisplayName;
    _meta[copyrightId] = _Meta(
      keyword: '${song.title} $singer'.trim(),
      durationMs: song.durationMs ?? 0,
      // contentId 存在实体的 audioSpec 上（见 toSongEntity）。
      contentId: song.audioSpec ?? '',
      name: song.title,
      singer: singer,
    );
  }

  void invalidate(String copyrightId) {
    final prefix = '$copyrightId|';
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

  static SongEntity toSongEntity(MiguSong song) {
    return SongEntity(
      id: SongSource.encodeMigu(song.copyrightId),
      title: song.name,
      artist: jsonEncode([
        for (final name in song.artists.split(' / ').where((n) => n.isNotEmpty))
          {'guid': '', 'name': name},
      ]),
      album: jsonEncode({'guid': '', 'name': song.album}),
      uri: 'https://music.migu.cn/v3/music/song/${song.copyrightId}',
      headersJson: jsonEncode(streamHeaders()),
      durationMs: song.durationMs == 0 ? null : song.durationMs,
      coverId: song.coverUrl,
      // contentId 留给直连播放，lyricUrl 留给歌词页。
      audioSpec: song.contentId,
      codec: song.lyricUrl,
      format: 'mp3',
      isVip: song.isVip,
    );
  }
}
