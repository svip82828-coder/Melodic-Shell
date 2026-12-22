import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../unblock/expiring_set.dart';
import '../unblock/unblock_source.dart';
import '../playback_log_service.dart';
import 'kugou_api_client.dart';
import 'kugou_auth.dart';
import 'kugou_models.dart';

/// 一首歌取址与兜底要用到的信息。
class _SongMeta {
  const _SongMeta({
    required this.albumId,
    required this.albumAudioId,
    required this.keyword,
    required this.durationMs,
    this.name,
    this.singer,
    this.isVip = false,
  });

  final String? albumId;
  final String? albumAudioId;

  /// 「歌名 歌手」，给第三方音源做匹配用。
  final String keyword;
  final int durationMs;
  final String? name;
  final String? singer;

  /// 酷狗标了会员曲。账号没有主站 VIP 时，官方取址对它必然是 20018。
  final bool isVip;
}

class _ResolvedUrl {
  _ResolvedUrl(this.url, this.resolvedAt);

  final String url;
  final DateTime resolvedAt;

  bool get isExpired =>
      DateTime.now().difference(resolvedAt) > KugouPlaybackService.urlTtl;
}

/// 酷狗的播放地址解析与模型转换。
class KugouPlaybackService {
  KugouPlaybackService._();

  static final KugouPlaybackService instance = KugouPlaybackService._();

  /// 地址缓存时长。
  ///
  /// 原来 20 分钟，一小时的连续收听要重探三轮 —— 每轮都要为会员曲各问一次
  /// 音源，请求量就是这么堆起来的。拉到 45 分钟。
  ///
  /// 敢拉长是因为过期有兜底：地址失效会让播放打不开，播放器的错误恢复会
  /// 带 force 重取一次（见 player_service 里的 `force: forceRefresh`），
  /// 最坏就是那一首多花一次请求。
  static const Duration urlTtl = Duration(minutes: 45);

  final Map<String, _ResolvedUrl> _cache = {};

  /// 确认拿不到地址的歌。没有这份记录，每次起播都会为它们重跑一整套请求。
  final ExpiringSet<String> _unresolvable = ExpiringSet(
    const Duration(minutes: 10),
  );

  /// 取址与兜底要用到的信息，从 SongEntity 里带过来。
  ///
  /// keyword（歌名+歌手）和时长是给第三方音源用的：音源按「搜歌名再比
  /// 时长」匹配，拿酷狗的文件 hash 去查它一条都对不上 —— 之前日志里
  /// 「kg/`<hash>` 全部未命中」就是这么来的。
  final Map<String, _SongMeta> _meta = {};

  /// 同一首歌的并发请求合并成一次。
  ///
  /// 日志里同一个 hash 会被连着问两遍（起播路径偶尔并发触发两次
  /// prepareQueue），请求量凭空翻倍 —— 之前把聆澜打成 429 就是这么来的。
  /// 网易云那边早就有这道合并，酷狗漏了。
  final Map<String, Future<String?>> _inflight = {};

  /// 全局并发闸。
  ///
  /// prepareQueue 里的分批只管得住**一次调用**。冷启动时恢复播放队列、
  /// 首页收藏、歌曲页会同时各来一轮，三个 8 并发叠在一起就是 24 个请求
  /// 挤在同一毫秒 —— 聆澜直接 429。这里按整个 App 算总数。
  /// 5 降到 3：聆澜内置的 `CERU_KEY` 是「未验证通道」（免费档），有**每 IP
  /// 速率上限**，日志里 10 首连打必撞「请求过于频繁」。3 并发能把一整张歌单
  /// 的预筛压在上限之下，代价只是冷启动多几百毫秒。
  static const int _maxConcurrent = 5;
  int _active = 0;
  final List<Completer<void>> _waiting = [];

  Future<void> _acquire() {
    if (_active < _maxConcurrent) {
      _active++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiting.add(completer);
    return completer.future;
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

  /// 选了 320k / 无损 / Hi-Res 时为 true。
  static bool _wantsHighQuality(String? quality) {
    final q = (quality ?? '').trim().toLowerCase();
    return q == '320k' ||
        q == 'exhigh' ||
        q == 'flac' ||
        q == 'flac24bit' ||
        q == 'hires' ||
        q == 'master' ||
        q == 'atmos' ||
        q == 'atmos_plus' ||
        q == 'lossless';
  }

  Future<String?> resolveStreamUrl(
    String hash, {
    bool force = false,
    String? quality,
  }) async {
    final key = _qualityKey(hash, quality);
    if (!force) {
      final cached = _cache[key];
      if (cached != null && !cached.isExpired) return cached.url;
      if (_unresolvable.contains(key)) return null;
      final pending = _inflight[key];
      if (pending != null) return pending;
    }
    final future = _guarded(hash, key, quality);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<String?> _guarded(
    String hash,
    String cacheKey,
    String? quality,
  ) async {
    await _acquire();
    try {
      return await _resolveOnce(hash, cacheKey, quality);
    } finally {
      _release();
    }
  }

  Future<String?> _resolveOnce(
    String hash,
    String cacheKey,
    String? quality,
  ) async {
    final meta = _meta[hash];
    final q = (quality == null || quality.trim().isEmpty)
        ? UnblockSourceService.instance.effectiveQuality
        : quality.trim();
    // 没有 dfid 时官方取址一律 20018（会员曲按设备+账号发地址），
    // 先补一发再竞速；10 分钟内只补一次，别把风控惹毛。
    if (!KugouAuth.instance.hasDfid) {
      await KugouApiClient.instance.retryDfidIfMissing();
    }
    try {
      // 官方与第三方音源并发竞速，谁先回用谁。
      //
      // 两种情况官方那条**必然**白跑，直接不发：
      //   ① 没有 dfid —— 日志里连业务码都不给（code=null）
      //   ② 会员曲 + 账号没有主站 VIP —— 一律 20018
      // 歌单 60 首时这就省掉 60 次请求。
      final officialUseful =
          KugouAuth.instance.hasDfid &&
          !(meta?.isVip == true && !KugouAuth.instance.isVip);
      final (url, label) = await UnblockSourceService.instance.resolveLabeled(
        platform: 'kg',
        songId: hash,
        keyword: meta?.keyword,
        durationMs: meta?.durationMs ?? 0,
        name: meta?.name,
        singer: meta?.singer,
        ownFetch: (officialUseful && !_wantsHighQuality(q))
            ? () => KugouApiClient.instance.songUrl(
                hash,
                albumId: meta?.albumId,
                albumAudioId: meta?.albumAudioId,
              )
            : null,
        quality: q,
      );
      if (url == null) {
        if (!UnblockSourceService.instance.isRateLimited) {
          _unresolvable.add(cacheKey);
        }
        return null;
      }
      final sourceLabel = label == '第三方'
          ? (UnblockSourceService.instance.lastSourceLabel ?? '第三方')
          : label;
      PlaybackLogService.instance.log(
        title: meta?.name ?? hash,
        platform: 'kg',
        source: sourceLabel,
      );
      // 保留取址方给的协议：酷狗 CDN（fs.*.kugou.com 等）不少主机不支持 https，
      // 强行把 http 改成 https 会 TLS 校验失败（mpv: Failed to open），播不了。
      // Android 清单 usesCleartextTraffic=true、iOS ATS 已有 kugou.com 例外，
      // http 直链可以正常播。
      _cache[cacheKey] = _ResolvedUrl(url, DateTime.now());
      return url;
    } on KugouApiException catch (e) {
      debugPrint('[酷狗] 取播放地址失败 $hash：${e.message}');
      return null;
    }
  }

  /// 播放前筛掉取不到地址的歌。
  ///
  /// 酷狗这条比 QQ 靠谱：它的取址接口会明确给 status / error_code，拿不到
  /// 就是真拿不到，不会像 QQ 那样发一个打不开的死链回来充数。
  /// 只有一首（刚点的那首）按前台处理；多首（队列其余部分）按后台预取，
  /// 不抢「优先走外置音源」和 LX 串行闸的前台位置。
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      songs.length > 1
      ? UnblockSourceService.runInBackground(() => _prepareQueue(songs))
      : _prepareQueue(songs);

  Future<List<SongEntity>> _prepareQueue(List<SongEntity> songs) async {
    final pending = <String>[];
    for (final song in songs) {
      final hash = SongSource.decodeKugou(song.id);
      if (hash == null) continue;
      _rememberRefs(song, hash);
      final key = _qualityKey(hash, null);
      if (_cache[key]?.isExpired == false) continue;
      if (_unresolvable.contains(key)) continue;
      pending.add(hash);
    }

    // 并发由上面那道全局闸控制，这里全丢进去就行。
    //
    // 原来是在这里按 8 个一批 —— 只管得住单次调用，挡不住多个调用方同时
    // 各来一轮。
    await Future.wait([for (final hash in pending) resolveStreamUrl(hash)]);

    final playable = <SongEntity>[];
    var dropped = 0;
    for (final song in songs) {
      final hash = SongSource.decodeKugou(song.id);
      if (hash == null) {
        playable.add(song);
        continue;
      }
      if (_unresolvable.contains(_qualityKey(hash, null))) {
        dropped++;
        continue;
      }
      playable.add(song);
    }
    debugPrint(
      '[播放队列] 酷狗：${songs.length} 首（可播 ${playable.length}，跳过 $dropped）',
    );
    return playable;
  }

  /// 记下取址与兜底要用的信息。
  ///
  /// album 引用借 codec / audioSpec 两个既有字段存（见 SongSource 里关于
  /// 不改数据库 schema 的说明）。
  void _rememberRefs(SongEntity song, String hash) {
    if (_meta.containsKey(hash)) return;
    _meta[hash] = _SongMeta(
      albumId: song.codec,
      albumAudioId: song.audioSpec,
      keyword: '${song.title} ${song.artistDisplayName}'.trim(),
      durationMs: song.durationMs ?? 0,
      name: song.title,
      singer: song.artistDisplayName,
      isVip: song.isVip,
    );
  }

  void invalidate(String hash) {
    final prefix = '$hash|';
    _cache.removeWhere((k, _) => k.startsWith(prefix));
    _unresolvable.removeWhere((k) => k.startsWith(prefix));
    _inflight.removeWhere((k, _) => k.startsWith(prefix));
  }

  void clear() {
    _cache.clear();
    _unresolvable.clear();
    _inflight.clear();
  }

  /// 播放时要带的请求头。
  static Map<String, String> streamHeaders() => const {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  };

  static SongEntity toSongEntity(KugouSong song) {
    return SongEntity(
      id: SongSource.encodeKugou(song.hash),
      title: song.name,
      artist: jsonEncode([
        for (final name in song.artists.split(' / ').where((n) => n.isNotEmpty))
          {'guid': '', 'name': name},
      ]),
      album: jsonEncode({'guid': '', 'name': song.album}),
      uri: 'https://www.kugou.com/song/#hash=${song.hash}',
      headersJson: jsonEncode(streamHeaders()),
      durationMs: song.durationMs,
      coverId: song.coverUrl,
      // 借这两个既有字段存取址要用的引用，不为它们新开数据库列。
      codec: song.albumId,
      audioSpec: song.albumAudioId,
      format: 'mp3',
      isVip: song.isVip,
    );
  }
}
