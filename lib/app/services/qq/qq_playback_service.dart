import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../unblock/expiring_set.dart';
import '../unblock/unblock_source.dart';
import '../playback_log_service.dart';
import 'qq_api_client.dart';
import 'qq_models.dart';

class _ResolvedUrl {
  _ResolvedUrl(this.url, this.resolvedAt);

  final String url;
  final DateTime resolvedAt;

  bool get isExpired =>
      DateTime.now().difference(resolvedAt) > QQPlaybackService.urlTtl;
}

/// QQ 音乐的播放地址解析与模型转换。
///
/// 和网易云一个路子：地址是带 vkey 的临时直链，存进数据库过一阵就 403，
/// 所以 `SongEntity.uri` 只是占位，真播之前必须重新取。
class QQPlaybackService {
  QQPlaybackService._();

  static final QQPlaybackService instance = QQPlaybackService._();

  /// vkey 官方给的时效通常是 30 分钟往上，这里保守取 20 分钟。
  static const Duration urlTtl = Duration(minutes: 20);

  final Map<String, _ResolvedUrl> _cache = {};

  /// 缓存代次：clear()/invalidate() 时递增，旧的 in-flight 结果回来发现代次
  /// 变了就不再写缓存（否则切音质瞬间还没回来的旧档位取址会把缓存覆盖回旧地址）。
  int _generation = 0;

  /// 正在解析中的 mid → 同一个 Future。
  ///
  /// 缓存只在**拿到结果之后**才挡得住重复请求。真机日志里首页缓存命中后又
  /// 起了一次后台刷新，两个 prepareQueue 并发跑同一批歌，同一首被解析两遍
  /// （`队列 25 首` 打了两次）—— 等于对着公益服务打双份，而作者明说了
  /// 「切勿短时间批量」。让后来者搭前一个的车。
  final Map<String, Future<String?>> _inFlight = {};

  /// 确认取不到地址的歌（会员曲，且音源也没有）。
  ///
  /// 没有这份记录，每次起播都会为这些歌重跑一整套请求 —— 网易云那边实测
  /// 5 首就能把起播拖到四五秒。
  final ExpiringSet<String> _unresolvable = ExpiringSet(
    const Duration(minutes: 10),
  );

  /// 给第三方音源做匹配用的「歌名 歌手」和时长。
  ///
  /// 音源是按歌名搜、再比时长挑版本的，只给一个 mid 它对不上。
  final Map<String, (String, int)> _matchHints = {};

  /// 歌名、歌手：给 LX 脚本用（缺歌名脚本直接失败）。
  final Map<String, (String, String)> _nameHints = {};

  /// 只用来验官方地址能不能打开，超时给短一点：这一步是卡在起播路径上的。
  static final Dio _probeDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 4),
      receiveTimeout: const Duration(seconds: 4),
      validateStatus: (_) => true,
      followRedirects: true,
    ),
  );

  /// 官方地址，但**验过能打开**才返回。
  ///
  /// QQ 会返回一个打不开的 purl，而且接口本身不给状态码 —— 起播前分辨不出
  /// 真假，预筛形同虚设，表现成「队列显示可播 23 首、一首都放不出声」。
  /// 这就是当初把扣扣音乐从源列表里摘掉的直接原因。现在拿 1 字节的 Range
  /// 请求探一下：能开才算数。
  ///
  /// 用 Range 而不是 HEAD：QQ 的 CDN 对 HEAD 的支持不稳，Range 更接近播放器
  /// 真正会发的请求。
  Future<String?> _verifiedOfficialUrl(String mid, String? mediaMid) async {
    final url = await QQApiClient.instance.songUrl(mid, mediaMid: mediaMid);
    if (url == null) return null;
    try {
      final res = await _probeDio.get<void>(
        url,
        options: Options(
          headers: {'Range': 'bytes=0-1'},
          responseType: ResponseType.stream,
        ),
      );
      final code = res.statusCode ?? 0;
      if (code == 200 || code == 206) return url;
      debugPrint('[QQ] $mid 官方地址打不开（HTTP $code），丢弃');
      return null;
    } catch (e) {
      debugPrint('[QQ] $mid 官方地址探测失败，丢弃：$e');
      return null;
    }
  }

  /// 缓存 key 带上音质：先播过（默认档）再按别的档下载，不能拿到缓存里的那条。
  /// quality 传 null 时按当前生效档位拼 key，这样切档位后不会撞到旧档位的
  /// in-flight 请求（切母带时拿到无损地址的原因）。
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
    String mid, {
    String? mediaMid,
    String? quality,
  }) {
    final key = _qualityKey(mid, quality);
    final cached = _cache[key];
    if (cached != null && !cached.isExpired) return Future.value(cached.url);
    if (_unresolvable.contains(key)) return Future.value(null);
    final running = _inFlight[key];
    if (running != null) return running;
    final future = _resolveStreamUrl(
      mid,
      mediaMid: mediaMid,
      quality: quality,
      cacheKey: key,
    );
    _inFlight[key] = future;
    return future.whenComplete(() {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    });
  }

  Future<String?> _resolveStreamUrl(
    String mid, {
    String? mediaMid,
    String? quality,
    required String cacheKey,
  }) async {
    try {
      final gen = _generation;
      final q = (quality == null || quality.trim().isEmpty)
          ? UnblockSourceService.instance.effectiveQuality
          : quality.trim();
      final hint = _matchHints[mid];
      final (url, label) = await UnblockSourceService.instance.resolveLabeled(
        platform: 'tx',
        songId: mid,
        keyword: hint?.$1,
        durationMs: hint?.$2 ?? 0,
        name: _nameHints[mid]?.$1,
        singer: _nameHints[mid]?.$2,
        // 官方固定 M500（128k）。选了 320k/无损/母带时别让官方 128k 抢答，
        // 让解灰链（脚本 / CIT …）按档位去取。
        ownFetch: _wantsHighQuality(q)
            ? null
            : () => _verifiedOfficialUrl(mid, mediaMid),
        quality: q,
      );
      if (url == null) {
        if (gen == _generation) _unresolvable.add(cacheKey);
        return null;
      }
      final sourceLabel = label == '第三方'
          ? (UnblockSourceService.instance.lastSourceLabel ?? '第三方')
          : label;
      PlaybackLogService.instance.log(
        title: _nameHints[mid]?.$1 ?? mid,
        platform: 'tx',
        source: sourceLabel,
      );
      final secure = url.startsWith('http://')
          ? url.replaceFirst('http://', 'https://')
          : url;
      if (gen == _generation) {
        _cache[cacheKey] = _ResolvedUrl(secure, DateTime.now());
      }
      return secure;
    } on QQApiException catch (e) {
      debugPrint('[QQ] 取播放地址失败 $mid：${e.message}');
      return null;
    }
  }

  /// 播放前筛掉取不到地址的歌，并把能播的地址预热进缓存。
  ///
  /// 为什么必须先筛：取不到地址时构建播放源那步会抛异常，而那发生在引擎
  /// 见到这首歌之前，于是播放器的错误恢复根本不会触发，整个队列卡在第一首
  /// 不动。网易云那边就是这么踩过来的。
  /// 只有一首（刚点的那首）按前台处理；多首（队列其余部分）按后台预取，
  /// 不抢「优先走外置音源」和 LX 串行闸的前台位置。
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      songs.length > 1
      ? UnblockSourceService.runInBackground(() => _prepareQueue(songs))
      : _prepareQueue(songs);

  Future<List<SongEntity>> _prepareQueue(List<SongEntity> songs) async {
    final pending = <SongEntity>[];
    for (final song in songs) {
      final mid = SongSource.decodeQQ(song.id);
      if (mid == null) continue;
      // 先记下匹配线索，后面走音源兜底时要用。
      _matchHints[mid] ??= (
        '${song.title} ${song.artistDisplayName}'.trim(),
        song.durationMs ?? 0,
      );
      _nameHints[mid] ??= (song.title, song.artistDisplayName);
      final key = _qualityKey(mid, null);
      if (_cache[key]?.isExpired == false) continue;
      if (_unresolvable.contains(key)) continue;
      pending.add(song);
    }

    if (pending.isNotEmpty) {
      // 并行取，但**限并发**：网易云那边一次并发一百个把第三方音源打成
      // 429，教训在前。
      const batch = 8;
      for (var i = 0; i < pending.length; i += batch) {
        final slice = pending.skip(i).take(batch);
        await Future.wait([
          for (final song in slice)
            resolveStreamUrl(
              SongSource.decodeQQ(song.id)!,
              mediaMid: song.audioSpec,
            ),
        ]);
      }
    }

    final playable = <SongEntity>[];
    var dropped = 0;
    for (final song in songs) {
      final mid = SongSource.decodeQQ(song.id);
      if (mid == null) {
        playable.add(song);
        continue;
      }
      if (_unresolvable.contains(_qualityKey(mid, null))) {
        dropped++;
        continue;
      }
      playable.add(song);
    }
    debugPrint('[播放队列] QQ：${songs.length} 首（可播 ${playable.length}，跳过 $dropped）');
    return playable;
  }

  void invalidate(String mid) {
    final prefix = '$mid|';
    _generation++;
    _cache.removeWhere((k, _) => k.startsWith(prefix));
    _unresolvable.removeWhere((k) => k.startsWith(prefix));
    _inFlight.removeWhere((k, _) => k.startsWith(prefix));
  }

  void clear() {
    _generation++;
    _cache.clear();
    // 负缓存也要清：刚配好音源密钥时这些歌值得再试一次。
    _unresolvable.clear();
    _inFlight.clear();
  }

  /// 播放时要带的请求头。QQ 的 CDN 会校验 Referer。
  static Map<String, String> streamHeaders() => const {
    'Referer': 'https://y.qq.com/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  };

  /// 把 QQ 的歌转成 App 内部的 [SongEntity]。
  ///
  /// `mediaMid` 借 [SongEntity.audioSpec] 存：取播放地址要用它拼文件名，
  /// 而为它单开一个数据库列不值当（见 [SongSource] 里关于不改 schema 的说明）。
  /// 数字 `songId` 同理借 [SongEntity.codec] 存 —— 加歌单/收藏接口只认它。
  static SongEntity toSongEntity(QQSong song) {
    return SongEntity(
      id: SongSource.encodeQQ(song.mid),
      title: song.name,
      artist: jsonEncode([
        for (final name in song.artists.split(' / ').where((n) => n.isNotEmpty))
          {'guid': '', 'name': name},
      ]),
      album: jsonEncode({'guid': '', 'name': song.album}),
      uri: 'https://y.qq.com/n/ryqq/songDetail/${song.mid}',
      headersJson: jsonEncode(streamHeaders()),
      durationMs: song.durationMs,
      coverId: song.coverUrl,
      codec: song.songId > 0 ? '${song.songId}' : null,
      audioSpec: song.mediaMid,
      format: 'mp3',
      isVip: song.payPlay,
    );
  }
}
