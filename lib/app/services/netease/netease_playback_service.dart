import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../unblock/expiring_set.dart';
import '../unblock/unblock_source.dart';
import '../playback_log_service.dart';
import 'netease_api_client.dart';
import 'netease_models.dart';

/// 一条已解析的网易云播放地址及其有效期。
class _ResolvedUrl {
  _ResolvedUrl(this.url, this.resolvedAt);

  final String url;
  final DateTime resolvedAt;

  bool get isExpired =>
      DateTime.now().difference(resolvedAt) > NetEasePlaybackService.urlTtl;
}

/// 网易云歌曲的播放地址解析与模型转换。
///
/// 与飞牛最大的不同：**飞牛的流地址是稳定的**（`/track/stream?guid=…`，凭
/// Cookie 认证，可以直接存进数据库反复用），**网易云的是带签名和时效的临时
/// 直链**，存进数据库过几小时就 403。所以网易云歌曲的 `SongEntity.uri` 只是
/// 一个「上次拿到的地址」占位，真正播放前必须调 [resolveStreamUrl] 重新取。
class NetEasePlaybackService {
  NetEasePlaybackService._();

  static final NetEasePlaybackService instance = NetEasePlaybackService._();

  /// 直链有效期。网易云实际给的时效通常更长，这里保守取 20 分钟，
  /// 避免长队列播到后面时地址已过期。
  static const Duration urlTtl = Duration(minutes: 20);

  final Map<String, _ResolvedUrl> _cache = {};

  /// 缓存代次：clear()/invalidate() 时递增，旧的 in-flight 结果回来发现代次
  /// 变了就不再写缓存（否则切音质瞬间还没回来的旧档位取址会把缓存覆盖回旧地址）。
  int _generation = 0;
  final Map<String, Future<String?>> _inflight = {};

  /// 确认取不到地址的歌（下架 / 无版权，且音源也没有）。
  ///
  /// 没有这份记录，每次起播都会把这些歌重新走一遍完整流程：eapi → weapi
  /// 兜底 → 降级 standard → 逐个问音源。实测 5 首这样的歌就要 4.4 秒，
  /// 表现为「点收藏要等五秒才出声，切下一首还是等五秒」。
  final ExpiringSet<String> _unresolvable = ExpiringSet(
    const Duration(minutes: 10),
  );

  /// 当前音质档位。免费账号拿不到 lossless 会自动降级。
  String level = 'exhigh';

  static bool _wantsHighQuality(String? quality) {
    final q = (quality ?? '').trim().toLowerCase();
    return q == '320k' ||
        q == 'exhigh' ||
        q == 'flac' ||
        q == 'flac24bit' ||
        q == 'hires' ||
        q == 'master' ||
        q == 'lossless';
  }

  static String _levelForQuality(String quality) {
    switch (quality) {
      case '128k':
        return 'standard';
      case '320k':
        return 'exhigh';
      case 'flac':
        return 'lossless';
      case 'flac24bit':
      case 'hires':
      case 'master':
        return 'hires';
      default:
        return 'exhigh';
    }
  }

  /// 缓存 key：歌曲 id + 实际档位。档位不同不能共用缓存——否则下载别的档位 /
  /// 弹层探各档大小时，会拿到正在播的那条地址。这里用原始档位名（不用 level），
  /// 否则 flac24bit 和 master 都会被映射到 hires，两档共享一条缓存。
  static String _key(int id, String? quality) {
    final raw = (quality ?? '').trim().toLowerCase();
    final q = raw.isEmpty
        ? UnblockSourceService.instance.effectiveQuality.trim().toLowerCase()
        : raw;
    return '$id|$q';
  }

  /// id → 歌名，给播放日志用（批量预取里有，单首解析时回填）。
  final Map<int, String> _titleHints = {};

  /// 解析某首网易云歌曲的可播放直链。
  ///
  /// 返回 null 表示拿不到地址——灰色歌曲、无版权、或未登录的 VIP 曲目。
  /// 调用方应把这首跳过而不是反复重试。
  Future<String?> resolveStreamUrl(
    int neteaseId, {
    bool force = false,
    String? quality,
  }) async {
    final key = _key(neteaseId, quality);
    if (!force) {
      final cached = _cache[key];
      if (cached != null && !cached.isExpired) return cached.url;
    }

    // 同一首歌并发请求合并，避免切歌抖动时打出多个请求。
    final inflight = _inflight[key];
    if (inflight != null) return inflight;

    final future = _fetch(neteaseId, quality);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inflight[key], future)) {
        _inflight.remove(key);
      }
    }
  }

  Future<String?> _fetch(int neteaseId, String? quality) async {
    final key = _key(neteaseId, quality);
    // 已确认取不到的，直接返回，不再走一整套请求。
    if (_unresolvable.contains(key)) return null;
    final q = (quality == null || quality.trim().isEmpty)
        ? UnblockSourceService.instance.effectiveQuality
        : quality.trim();
    final lvl = _levelForQuality(q);
    final gen = _generation;
    try {
      final resultFuture = NetEaseApiClient.instance.songUrls([
        neteaseId,
      ], level: lvl);
      // 官方和海棠/GD 同属自家，一起先跑 1.2 秒；再不行才换别的平台。
      final unblocked = await UnblockSourceService.instance.resolve(
        platform: 'wy',
        songId: '$neteaseId',
        keyword: _titleHints[neteaseId],
        name: _titleHints[neteaseId],
        // 选 320k/无损/母带时别让官方 320k 抢答，交给解灰链按档位取。
        ownFetch: _wantsHighQuality(q)
            ? null
            : () async {
                final info = (await resultFuture)[neteaseId];
                if (info == null || info.freeTrial) return null;
                final raw = info.url;
                if (raw == null || raw.isEmpty) return null;
                return raw;
              },
        quality: q,
      );
      final info = (await resultFuture)[neteaseId];
      var url = unblocked;
      if ((url == null || url.isEmpty) && (info?.freeTrial ?? false)) {
        url = info?.url;
      }
      final usedUnblock =
          unblocked != null &&
          UnblockSourceService.instance.lastSourceLabel != '官方';

      if (url == null) {
        if (gen == _generation) _unresolvable.add(key);
        debugPrint('[网易云] $neteaseId 无可用播放地址（灰色/无版权/需要会员）');
        return null;
      }
      PlaybackLogService.instance.log(
        title: _titleHints[neteaseId] ?? '$neteaseId',
        platform: 'wy',
        source: usedUnblock
            ? (UnblockSourceService.instance.lastSourceLabel ?? '第三方')
            : '官方',
      );
      if ((info?.freeTrial ?? false) && identical(url, info?.url)) {
        debugPrint('[网易云] $neteaseId 只返回了试听片段');
      }
      // 网易云返回的直链有 http 和 https 两种，统一升到 https：
      // Android 9+ 默认禁止明文 HTTP，http 直链会被系统拦掉。
      final secure = url.startsWith('http://')
          ? url.replaceFirst('http://', 'https://')
          : url;
      if (gen == _generation) {
        _cache[key] = _ResolvedUrl(secure, DateTime.now());
      }
      return secure;
    } on NetEaseApiException catch (e) {
      debugPrint('[网易云] 取播放地址失败 $neteaseId：${e.message}');
      return null;
    }
  }

  /// 播放前筛掉取不到地址的歌，并把能播的地址预热进缓存。
  ///
  /// 为什么必须先筛：取不到地址时 `_sourceForSong` 会抛异常，而那发生在
  /// **构建播放源**阶段 —— 播放器的错误恢复挂在引擎错误流上，这时引擎还没
  /// 见到这首歌，于是既不报错也不跳过，整个队列就卡在第一首不动。收藏夹里
  /// 存着几首下架歌就足以让「播放收藏」完全没反应。
  ///
  /// 取地址的接口支持批量，所以整队只要一次请求；顺带把结果写进缓存，
  /// 真正播放时不用再问一遍。
  /// 只有一首（刚点的那首）按前台处理；多首（队列其余部分）按后台预取，
  /// 不抢「优先走外置音源」和 LX 串行闸的前台位置。
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      songs.length > 1
      ? UnblockSourceService.runInBackground(() => _prepareQueue(songs))
      : _prepareQueue(songs);

  Future<List<SongEntity>> _prepareQueue(List<SongEntity> songs) async {
    final gen = _generation;
    final ids = <int>[];
    for (final song in songs) {
      final id = song.neteaseId;
      if (id == null) continue;
      _titleHints[id] = song.title;
      // 已缓存地址的、以及已确认取不到的，都不用再问。
      if (_cache[_key(id, null)]?.isExpired == false) continue;
      if (_unresolvable.contains(_key(id, null))) continue;
      ids.add(id);
    }
    if (ids.isEmpty) {
      // 全部有结论了，直接按结论过滤，一个网络请求都不发。
      return songs
          .where((s) => !_unresolvable.contains(_key(s.neteaseId ?? -1, null)))
          .toList();
    }

    Map<int, NetEaseSongUrl> result;
    try {
      result = await NetEaseApiClient.instance.songUrls(
        ids,
        level: _levelForQuality(UnblockSourceService.instance.effectiveQuality),
      );
      // 曾经在这里加过「全空就降级 standard 重试」。实测无用：eapi 本身
      // 工作正常（48/54 有地址），取不到的那几首是真下架，换音质也一样是空。
      // 留着只会让每次起播多打一轮请求，去掉。
    } on NetEaseApiException catch (e) {
      // 批量失败就不要在这里拦人，交给播放时逐首解析。
      debugPrint('[网易云] 批量取地址失败，跳过预筛：${e.message}');
      return songs;
    }

    // 官方给不出地址的，统一交给音源。并行问，但要限流 —— 上一版直接
    // Future.wait 把整队一次全发出去，100 首的队列瞬间打出 100 个请求，
    // 聆澜整片回 429，等于白问一轮。分批走，每批之间喘一口。
    final needUnblock = <int>[
      for (final id in ids)
        if (result[id]?.url == null || (result[id]?.freeTrial ?? false)) id,
    ];
    // 免费兜底音源（酷狗/酷我）是按关键词搜的，得把歌名歌手和时长递过去，
    // 否则很容易匹配到现场版或翻唱。
    final byId = <int, SongEntity>{
      for (final song in songs)
        if (song.neteaseId != null) song.neteaseId!: song,
    };
    final noCopyright = <int>{
      for (final id in needUnblock)
        if (result[id]?.noCopyright ?? false) id,
    };
    final unblocked = await _resolveUnblocked(needUnblock, byId, noCopyright);

    final playable = <SongEntity>[];
    var dropped = 0;
    for (final song in songs) {
      final id = song.neteaseId;
      if (id == null) {
        playable.add(song);
        continue;
      }
      final cached = _cache[_key(id, null)];
      if (cached != null && !cached.isExpired) {
        playable.add(song);
        continue;
      }
      if (_unresolvable.contains(_key(id, null))) {
        dropped++;
        continue;
      }
      final url = result[id]?.freeTrial == true
          ? (unblocked[id] ?? result[id]?.url)
          : (result[id]?.url ?? unblocked[id]);
      if (url == null) {
        // 官方和音源都没有 → 记下来，之后不再为它发请求。
        if (gen == _generation) _unresolvable.add(_key(id, null));
        dropped++;
        continue;
      }
      final secure = url.startsWith('http://')
          ? url.replaceFirst('http://', 'https://')
          : url;
      if (gen == _generation) {
        _cache[_key(id, null)] = _ResolvedUrl(secure, DateTime.now());
      }
      // 播放日志：队列预取这条路（批量）不经过 _fetch，得在这儿补一条。
      final fromOfficial =
          result[id]?.freeTrial != true && result[id]?.url != null;
      PlaybackLogService.instance.log(
        title: song.title,
        platform: 'wy',
        source: fromOfficial ? '官方' : '第三方',
      );
      playable.add(song);
    }
    // 官方能给出地址的比例是关键诊断：几乎全给不出 → 多半是登录态没生效；
    // 只有零星几首给不出 → 那几首本来就下架了。
    final official = result.values.where((e) => e.url != null).length;
    debugPrint(
      '[播放队列] 网易云：${songs.length} 首（问了 ${ids.length} 首，'
      '官方给了 $official 首，可播 ${playable.length}，跳过 $dropped）',
    );
    return playable;
  }

  /// 一批一批地问音源，别一次全发出去。
  ///
  /// [_unblockBatchSize] 是拍的：小到不会触发限流，大到还留着并行的好处。
  /// 批与批之间停一下，让对面的令牌桶回一点。
  static const int _unblockBatchSize = 5;
  static const Duration _unblockBatchGap = Duration(milliseconds: 250);

  Future<Map<int, String>> _resolveUnblocked(
    List<int> ids,
    Map<int, SongEntity> byId,
    Set<int> noCopyright,
  ) async {
    final out = <int, String>{};
    for (var start = 0; start < ids.length; start += _unblockBatchSize) {
      final end = (start + _unblockBatchSize).clamp(0, ids.length);
      final batch = ids.sublist(start, end);
      final resolved = await Future.wait([
        for (final id in batch)
          UnblockSourceService.instance.resolve(
            platform: 'wy',
            songId: '$id',
            keyword: _searchKeyword(byId[id]),
            durationMs: byId[id]?.durationMs ?? 0,
            // LX 脚本里有些取址分支（如网易云 163 直连）要 name+singer 才给地址，
            // 没有就报 `song name missing`。队列这儿手里正好有 SongEntity，带上。
            name: byId[id]?.title,
            singer: byId[id]?.artistDisplayName,
            noCopyright: noCopyright.contains(id),
            quality: UnblockSourceService.instance.effectiveQuality,
          ),
      ]);
      for (var i = 0; i < batch.length; i++) {
        final url = resolved[i];
        if (url != null) out[batch[i]] = url;
      }
      if (end < ids.length) await Future<void>.delayed(_unblockBatchGap);
    }
    return out;
  }

  /// 「歌名 歌手」，给按关键词搜索的兜底音源用。
  static String _searchKeyword(SongEntity? song) {
    if (song == null) return '';
    final artist = song.artistDisplayName;
    return artist.isEmpty ? song.title : '${song.title} $artist';
  }

  /// 丢弃某首歌的地址缓存（播放失败后重取用）。
  void invalidate(int neteaseId) {
    final prefix = '$neteaseId|';
    _generation++;
    _cache.removeWhere((k, _) => k.startsWith(prefix));
    _unresolvable.removeWhere((k) => k.startsWith(prefix));
    _inflight.removeWhere((k, _) => k.startsWith(prefix));
  }

  void clear() {
    _generation++;
    _cache.clear();
    // 负缓存也要清：换了账号、或者刚配好音源密钥，这些歌值得再试一次。
    _unresolvable.clear();
    _inflight.clear();
  }

  /// 播放网易云歌曲时要带的请求头。
  ///
  /// 音频 CDN 会校验 Referer，缺了会 403。注意**不能带飞牛的 Cookie**。
  static Map<String, String> streamHeaders() => const {
    'Referer': 'https://music.163.com/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  };

  /// 把网易云搜索结果转成 App 内部的 [SongEntity]。
  ///
  /// `artist` / `album` 按仓库既有约定写成 JSON（飞牛那边存的是带 guid 的
  /// JSON），这样 `artistDisplayName` / `albumDisplayName` 以及直接
  /// `jsonDecode` 的消费方都走正常路径，不必依赖解析失败的兜底分支。
  /// 网易云没有飞牛的 guid 概念，guid 一律留空串。
  static SongEntity toSongEntity(NetEaseSong song, {String? resolvedUrl}) {
    return SongEntity(
      id: SongSource.encodeNetease(song.id),
      title: song.name,
      artist: jsonEncode([
        for (final name in song.artists.split(' / ').where((n) => n.isNotEmpty))
          {'guid': '', 'name': name},
      ]),
      album: jsonEncode({'guid': '', 'name': song.album}),
      // 临时直链，播放前会被 resolveStreamUrl 重新解析。存一份是为了让
      // player_service 里「uri 非空才算可播」的既有判断成立。
      uri: resolvedUrl ?? 'https://music.163.com/song?id=${song.id}',
      headersJson: jsonEncode(streamHeaders()),
      durationMs: song.durationMs,
      // 网易云封面是公网直链，直接放进 coverId；ArtworkWidget 按来源分流，
      // 认出是 http 就当完整 URL 用，不去拼飞牛的 /static/cover。
      coverId: song.coverUrl,
      format: 'mp3',
      // fee=1/4 是会员 / 付费单曲，列表上给个角标。
      isVip: song.isVip,
    );
  }
}
