import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../netease/netease_api_client.dart';
import '../netease/netease_models.dart';
import '../netease/netease_playback_service.dart';
import 'music_source.dart';

/// 网易云数据源。
///
/// 除「推荐歌单 / 推荐新歌」外都要登录 —— 收藏、播放记录、每日推荐都是账号
/// 维度的数据，未登录时服务端直接返回失败。所以 [isAvailable] 挂在登录态上。
class NetEaseSource implements MusicSource {
  NetEaseSource._();

  static final NetEaseSource instance = NetEaseSource._();

  final NetEaseApiClient _api = NetEaseApiClient.instance;

  /// 缓存的用户 id。收藏、播放记录都要它，每次现取要多一轮请求。
  ///
  /// 同时落盘。只放内存的话每次启动都得问一遍
  /// `/nuser/account/get`，那个接口一被限流，收藏和最近播放会**同时**清零
  /// —— 明明 cookie 还好好的。存下来就只有换账号才需要重新取。
  int? _uid;

  static const String _prefsUid = 'netease.source.uid';

  /// 「我喜欢的音乐」歌单 id：用户歌单里的第一个。
  int? _likedPlaylistId;

  /// 歌单广场缓存。免登录且内容变化不快，一次会话取一遍就够 ——
  /// 每次进「歌单」页都重拉，等于白打两个请求。
  List<NetEasePlaylist>? _plazaCache;

  /// 分类缓存。这份基本是静态的，没必要每次进页面都问。
  Map<String, List<String>>? _categoryCache;

  @override
  String get id => 'netease';

  @override
  String get label => '网易音乐';

  @override
  IconData get icon => Icons.cloud_rounded;

  @override
  String get assetIcon => 'assets/source/netease.png';

  @override
  Color get accent => const Color(0xFFD33A31);

  // 不登录也能用：推荐新歌、推荐歌单、排行榜、搜索都不需要账号。
  // 只有收藏 / 最近播放 / 每日推荐是账号维度的，那几条自己会返回空并
  // 在 lastError 里说明原因。所以这里恒为 true —— 挂在登录态上会让
  // 「暂不登录」的用户连源都切不过去。
  @override
  bool get isAvailable => true;

  @override
  String get unavailableHint => '尚未登录网易云账号';

  /// 是否已登录。决定收藏 / 最近播放这些账号维度的区块有没有内容。
  bool get isLoggedIn => _api.isLoggedIn;

  /// 登录 / 登出后清掉缓存，换账号不会读到上一个人的收藏。
  void reset() {
    _uid = null;
    _likedPlaylistId = null;
    _plazaCache = null;
    // 在途的那几发是按旧账号发的，别让它们的结果被后来者领走。
    _inflight.clear();
    // 落盘的那份也要清，否则换账号后还会拿上一个人的 uid 去取收藏。
    unawaited(_clearPersistedUid());
  }

  Future<void> _clearPersistedUid() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefsUid);
    } catch (_) {
      // 清不掉不影响使用：下一次 account 成功会覆盖它。
    }
  }

  /// 最近一次失败原因，供首页在区块为空时给出可读提示。
  String? lastError;

  /// 同一份数据的并发请求合并成一次。
  ///
  /// 首页的收藏、最近播放、歌曲页会在同一次加载里各问一遍，缓存要等第一
  /// 个回来才建好，中间那几发就都真打出去了 —— 日志里 `uid=… nickname=`
  /// 每轮打两遍就是这么来的。网易云的账号接口有速率限制，被限流的表现很
  /// 隐蔽：收藏和播放记录忽然变空，界面上却还写着「已登录」。
  final Map<String, Future<Object?>> _inflight = {};

  Future<T> _dedupe<T>(String key, Future<T> Function() run) {
    final pending = _inflight[key];
    if (pending != null) return pending.then((v) => v as T);
    final future = run();
    _inflight[key] = future;
    return future.whenComplete(() => _inflight.remove(key));
  }

  Future<int?> _ensureUid() => _dedupe('uid', _loadUid);

  Future<int?> _loadUid() async {
    final cached = _uid;
    if (cached != null) return cached;
    // 先吃落盘的那份：account 接口被限流时照样能取收藏。
    final stored = await _readPersistedUid();
    if (stored != null) {
      _uid = stored;
      debugPrint('[NetEaseSource] uid=$stored（来自本地缓存）');
      return stored;
    }
    try {
      final user = await _api.account();
      _uid = user.userId;
      unawaited(_writePersistedUid(user.userId));
      debugPrint('[NetEaseSource] uid=$_uid nickname=${user.nickname}');
      return _uid;
    } on NetEaseApiException catch (e) {
      // 收藏 / 最近播放全靠 uid，这里失败会让两块同时空掉，必须记下来。
      lastError = '获取账号信息失败：${e.message}';
      debugPrint('[NetEaseSource] account error: ${e.message} code=${e.code}');
      return null;
    }
  }

  Future<int?> _readPersistedUid() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = prefs.getInt(_prefsUid);
      return (value == null || value <= 0) ? null : value;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writePersistedUid(int uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefsUid, uid);
    } catch (_) {
      // 存不下就下次再取，不影响这一次。
    }
  }

  /// 「我喜欢的音乐」是用户歌单列表里的第一个，网易云没有专门的接口。
  Future<int?> _ensureLikedPlaylist() =>
      _dedupe('likedPlaylist', _loadLikedPlaylist);

  Future<int?> _loadLikedPlaylist() async {
    final cached = _likedPlaylistId;
    if (cached != null) return cached;
    final uid = await _ensureUid();
    if (uid == null) return null;
    try {
      final lists = await _api.userPlaylists(uid);
      debugPrint('[NetEaseSource] userPlaylists count=${lists.length}');
      if (lists.isEmpty) {
        lastError = '账号下没有歌单';
        return null;
      }
      _likedPlaylistId = lists.first.id;
      debugPrint(
        '[NetEaseSource] liked playlist=${lists.first.name} '
        'id=$_likedPlaylistId count=${lists.first.trackCount}',
      );
      return _likedPlaylistId;
    } on NetEaseApiException catch (e) {
      lastError = '读取歌单失败：${e.message}';
      debugPrint('[NetEaseSource] userPlaylists error: ${e.message}');
      return null;
    }
  }

  /// 歌单广场的分类，按组给（热门 / 语种 / 风格 / 场景 / 情感 / 主题）。
  Future<Map<String, List<String>>> playlistCategoryGroups() async {
    final cached = _categoryCache;
    if (cached != null) return cached;
    try {
      final groups = await _api.playlistCategoryGroups();
      _categoryCache = groups;
      final total = groups.values.fold<int>(0, (n, v) => n + v.length);
      debugPrint(
        '[NetEaseSource] 歌单分类 ${groups.length} 组 / $total 项'
        '（${groups.keys.join("、")}）',
      );
      return groups;
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] playlistCategoryGroups error: ${e.message}');
      return const {};
    }
  }

  /// 按分类取歌单广场。
  ///
  /// 分类下**不掺自己的歌单、也不掺精品** —— 选了「华语」就该只看华语，
  /// 混进别的会让分类失去意义。
  Future<List<SourcePlaylist>> playlistsByCategory(
    String cat, {
    int limit = 50,
  }) async {
    try {
      final lists = await _api.plazaPlaylists(cat: cat, limit: limit);
      debugPrint('[NetEaseSource] 分类「$cat」${lists.length} 个歌单');
      return [
        for (final p in lists)
          SourcePlaylist(
            id: SongSource.encodeNetease(p.id),
            name: p.name,
            coverId: p.coverUrl,
            trackCount: p.trackCount,
          ),
      ];
    } on NetEaseApiException catch (e) {
      lastError = '分类歌单读取失败：${e.message}';
      debugPrint('[NetEaseSource] playlistsByCategory error: ${e.message}');
      return const [];
    }
  }

  /// 歌单广场（精品 + 全部分类的热门）。
  ///
  /// 单独 catch：广场是加分项，它挂了不该把「我的歌单」一起带走。
  /// 精品放前面、普通热门跟后面，加起来够填满调用方给的 limit。
  Future<List<NetEasePlaylist>> _plazaPlaylists(int limit) async {
    final cached = _plazaCache;
    if (cached != null) return cached;
    try {
      final hq = await _api.highQualityPlaylists(limit: 12);
      final hot = await _api.plazaPlaylists(limit: limit);
      final seen = <int>{};
      final merged = <NetEasePlaylist>[
        for (final p in [...hq, ...hot])
          if (seen.add(p.id)) p,
      ];
      debugPrint(
        '[NetEaseSource] 歌单广场 ${merged.length} 个'
        '（精品 ${hq.length} + 热门 ${hot.length}）',
      );
      _plazaCache = merged;
      return merged;
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] plazaPlaylists error: ${e.message}');
      return const [];
    }
  }

  List<SongEntity> _toEntities(List<NetEaseSong> songs) =>
      songs.map(NetEasePlaybackService.toSongEntity).toList();

  @override
  Future<SourceHero?> hero() => refreshHero();

  @override
  Future<SourceHero?> refreshHero() async {
    // 私人 FM 每次返回一小批，语义上最接近飞牛的漫游；拿不到就退每日推荐。
    try {
      final fm = await _api.personalFm();
      if (fm.isNotEmpty) {
        final queue = _toEntities(fm);
        return SourceHero(song: queue.first, queue: queue, label: '私人 FM');
      }
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] personalFm error: ${e.message}');
    }
    try {
      final daily = await _api.dailyRecommend();
      if (daily.isEmpty) return null;
      final queue = _toEntities(daily);
      return SourceHero(song: queue.first, queue: queue, label: '每日推荐');
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] dailyRecommend error: ${e.message}');
      return null;
    }
  }

  @override
  Future<List<SongEntity>> feed(HomeFeed kind, {int limit = 10}) async {
    final all = await fullFeed(kind, limit: limit);
    return all.length <= limit ? all : all.sublist(0, limit);
  }

  @override
  Future<List<SongEntity>> fullFeed(HomeFeed kind, {required int limit}) =>
      _dedupe('feed:${kind.name}:$limit', () => _loadFeed(kind, limit));

  Future<List<SongEntity>> _loadFeed(HomeFeed kind, int limit) async {
    try {
      switch (kind) {
        case HomeFeed.favorites:
          final playlistId = await _ensureLikedPlaylist();
          if (playlistId == null) return const [];
          final songs = await _api.playlistTracks(playlistId);
          debugPrint('[NetEaseSource] favorites tracks=${songs.length}');
          return _toEntities(songs);
        case HomeFeed.recentPlayed:
          final uid = await _ensureUid();
          if (uid == null) return const [];
          var songs = await _api.playRecord(uid);
          // 有些账号把「听歌排行」设成了隐私，全部历史会返回空；
          // 退一步取一周榜，那份通常还在。
          if (songs.isEmpty) {
            debugPrint('[NetEaseSource] allData 为空，改取一周榜');
            songs = await _api.playRecord(uid, weekly: true);
          }
          debugPrint('[NetEaseSource] playRecord tracks=${songs.length}');
          if (songs.isEmpty) {
            lastError = '播放记录为空（账号可能设置了隐私）';
          }
          return _toEntities(songs);
        case HomeFeed.latestSongs:
          return _toEntities(await _api.newSongs(limit: limit));
      }
    } on NetEaseApiException catch (e) {
      lastError = '${_feedName(kind)}读取失败：${e.message}';
      debugPrint(
        '[NetEaseSource] feed $kind error: ${e.message} code=${e.code}',
      );
      return const [];
    }
  }

  static String _feedName(HomeFeed kind) => switch (kind) {
    HomeFeed.favorites => '收藏',
    HomeFeed.recentPlayed => '最近播放',
    HomeFeed.latestSongs => '最新歌曲',
  };

  /// 排行榜。对网易云来说榜单本身就是歌单，点进去照样走 [playlistSongs]。
  /// 这个接口不需要登录。
  Future<List<SourcePlaylist>> toplists() async {
    try {
      return [
        for (final p in await _api.toplists())
          SourcePlaylist(
            id: SongSource.encodeNetease(p.id),
            name: p.name,
            coverId: p.coverUrl,
            trackCount: p.trackCount,
          ),
      ];
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] toplists error: ${e.message}');
      return const [];
    }
  }

  /// 私人 FM。
  ///
  /// **`/api/v1/radio/get` 一次只给 3 首**，那是接口本身的行为（它是个电台，
  /// 设计上就是边听边要）。直接返回的话列表页上永远只有 3 条，看着像坏了。
  /// 所以这里连着要几轮攒够一批 —— 每轮都是新的 3 首，按 id 去重。
  ///
  /// 轮数别设太大：每轮一次请求，攒 24 首要 8 轮。碰上接口给重复的就提前停，
  /// 免得为了凑数空转。
  Future<List<SongEntity>> personalFm({int want = 24}) async {
    final songs = <NetEaseSong>[];
    final seen = <int>{};
    try {
      for (var round = 0; round < 10 && songs.length < want; round++) {
        final batch = await _api.personalFm();
        if (batch.isEmpty) break;
        var added = 0;
        for (final s in batch) {
          if (seen.add(s.id)) {
            songs.add(s);
            added++;
          }
        }
        // 一整轮全是重复的，说明这个账号的电台池已经转完了，再要也是这些。
        if (added == 0) break;
      }
    } on NetEaseApiException catch (e) {
      // 已经攒到一些就先用着，别因为后面某轮失败把前面的也扔了。
      if (songs.isEmpty) {
        lastError = '私人 FM 读取失败：${e.message}';
        debugPrint('[NetEaseSource] personalFm error: ${e.message}');
        return const [];
      }
      debugPrint('[NetEaseSource] personalFm 中途失败，已攒 ${songs.length} 首');
    }
    debugPrint('[NetEaseSource] 私人FM ${songs.length} 首');
    return _toEntities(songs);
  }

  /// 心动模式。以「我喜欢的音乐」里的一首作种子，生成一条相似歌队列。
  ///
  /// 种子随机取而不是固定第一首 —— 固定的话每次进来都是同一条队列，
  /// 「心动」就没意义了。只在前 50 首里挑：红心歌单可能上千首，
  /// [NetEaseApiClient.playlistTracks] 拉全量太慢。
  Future<List<SongEntity>> heartbeatMode() async {
    final playlistId = await _ensureLikedPlaylist();
    if (playlistId == null) {
      lastError ??= '心动模式需要先登录网易云';
      return const [];
    }
    try {
      final liked = await _api.playlistTracks(playlistId);
      if (liked.isEmpty) {
        lastError = '「我喜欢的音乐」是空的，心动模式没有种子歌';
        return const [];
      }
      final pool = liked.length > 50 ? 50 : liked.length;
      final seed = liked[Random().nextInt(pool)];
      final songs = await _api.intelligenceList(
        songId: seed.id,
        playlistId: playlistId,
      );
      if (songs.isEmpty) {
        lastError = '心动模式没有返回歌曲';
        return const [];
      }
      // 种子歌自己不一定在返回里，补到队首，听起来才是"从这首开始"。
      final queue = _toEntities([
        if (!songs.any((s) => s.id == seed.id)) seed,
        ...songs,
      ]);
      debugPrint(
        '[NetEaseSource] heartbeat seed=${seed.name} '
        'id=${seed.id} got=${queue.length}',
      );
      return queue;
    } on NetEaseApiException catch (e) {
      lastError = '心动模式读取失败：${e.message}';
      debugPrint('[NetEaseSource] heartbeatMode error: ${e.message}');
      return const [];
    }
  }

  /// 每日推荐（要登录）。首页「最新歌曲」用的是不需要登录的推荐新歌，
  /// 这条是账号维度的那份。
  Future<List<SongEntity>> dailyRecommend() async {
    try {
      return _toEntities(await _api.dailyRecommend());
    } on NetEaseApiException catch (e) {
      lastError = '每日推荐读取失败：${e.message}';
      debugPrint('[NetEaseSource] dailyRecommend error: ${e.message}');
      return const [];
    }
  }

  @override
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      NetEasePlaybackService.instance.prepareQueue(songs);

  @override
  Future<List<SongEntity>> search(String keyword, {int limit = 30}) async {
    try {
      return _toEntities(await _api.searchSongs(keyword, limit: limit));
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] search error: ${e.message}');
      return const [];
    }
  }

  @override
  Future<List<SourcePlaylist>> playlists({int limit = 10}) async {
    try {
      final uid = await _ensureUid();
      // 登录了就给自己的歌单，否则退推荐歌单（这个接口不需要登录）。
      final mine = uid != null
          ? await _api.userPlaylists(uid)
          : await _api.personalizedPlaylists(limit: limit);
      // 自己的歌单排前面，后面接歌单广场 —— 广场是纯发现向的，实测免登录
      // 可用、还能翻页。精品那一份单独取：它按 lasttime 翻页，和普通广场
      // 不是一套，混在一起翻页会乱，所以只取第一批放在前面当"精选"。
      final lists = [...mine, ...await _plazaPlaylists(limit)];
      final capped = lists.length <= limit ? lists : lists.sublist(0, limit);
      return capped
          .map(
            (p) => SourcePlaylist(
              id: SongSource.encodeNetease(p.id),
              name: p.name,
              // 网易云封面是公网直链，直接存完整地址（与 SongEntity.coverId
              // 同约定，渲染层按 http 开头分流）。
              coverId: p.coverUrl,
              trackCount: p.trackCount,
            ),
          )
          .toList();
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] playlists error: ${e.message}');
      return const [];
    }
  }

  @override
  Future<List<SongEntity>> playlistSongsProgressive(
    String playlistId,
    void Function(List<SongEntity> songs) onUpdate,
  ) async {
    final songs = await playlistSongs(playlistId);
    onUpdate(songs);
    return songs;
  }

  @override
  Future<List<SongEntity>> playlistSongs(String playlistId) async {
    final raw = SongSource.decodeNetease(playlistId);
    final numeric = raw != null ? int.tryParse(raw.toString()) : null;
    if (numeric == null) return const [];
    try {
      return _toEntities(await _api.playlistTracks(numeric));
    } on NetEaseApiException catch (e) {
      debugPrint('[NetEaseSource] playlistSongs error: ${e.message}');
      return const [];
    }
  }
}
