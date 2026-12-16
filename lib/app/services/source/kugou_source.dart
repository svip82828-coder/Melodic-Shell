import 'package:flutter/material.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../played_song_cache.dart';
import '../kugou/kugou_api_client.dart';
import '../kugou/kugou_auth.dart';
import '../kugou/kugou_models.dart';
import '../kugou/kugou_playback_service.dart';
import 'music_source.dart';

/// 酷狗音乐数据源。
///
/// 三家里最省事的一家：没有加密，只有一个 MD5 签名，而且取播放地址时会
/// 明确返回 status / error_code —— QQ 那边缺这个，才会出现「显示可播但
/// 全是死链」。所以这边 [prepareQueue] 筛出来的结果是可信的。
///
/// 免登录能用推荐、榜单和搜索；登录之后多两样：收藏（云端「我喜欢」）和
/// 云端歌单。会员曲的取址接口认 token + dfid，所以登录也直接提高可播率。
/// [isAvailable] 恒为 true —— 没登录只是少几块内容，不是不能用。
class KugouSource implements MusicSource {
  KugouSource._();

  static final KugouSource instance = KugouSource._();

  final KugouApiClient _api = KugouApiClient.instance;

  List<KugouPlaylist>? _rankCache;

  /// 歌单广场缓存。它是抓官网 HTML 来的（一次 140KB），别每次进歌单页都抓。
  /// [playlistSongs] 也靠这份认出「这个 id 是广场歌单」，要走另一个接口。
  ///
  /// [_plazaOrdered] 是广场本身的顺序（界面按这个画）。[_plazaCache] 还会并进
  /// 分类页点过的歌单，只用于认 id，不能拿去当广场列表。
  List<KugouPlaylist>? _plazaCache;
  List<KugouPlaylist>? _plazaOrdered;
  bool _plazaComplete = false;
  Future<void>? _plazaInflight;
  final List<void Function(List<KugouPlaylist>)> _plazaListeners = [];

  /// 新碟缓存。同时也是 [playlistSongs] 认出「这个 id 是专辑」的依据 ——
  /// 专辑要走 album/song，和歌单/榜单/广场都不是一个接口。
  ///
  /// 首页入口 2026-09-16 换成了歌手，所以这份现在只在你手动调 [albums] 时
  /// 才会有内容。接口和路由都留着，想把「歌单」做成带 tab 的页面时直接用。
  List<KugouPlaylist>? _albumCache;

  /// 歌手缓存。作用同上 —— 歌手要走 singer/song。
  /// 点过的分类都记在 [_knownSingers]，不然换了分类再点歌手会被当成榜单。
  List<KugouPlaylist>? _singerCache;
  final Set<int> _knownSingers = {};
  final Map<String, List<SourcePlaylist>> _artistCache = {};

  /// 点过的榜单 id。和广场歌单编号会撞，认成歌单就会拿到空列表。
  final Set<int> _rankIds = {};

  /// 曲目缓存。第二次点进同一个榜 / 歌单不再整页转圈。
  final Map<int, List<SongEntity>> _songListCache = {};

  /// 云端歌单缓存。首页歌单区块和「我喜欢」都从这份里取，避免同一次加载
  /// 里把 get_all_list 请求两遍。
  List<KugouPlaylist>? _cloudCache;

  List<SongEntity>? _favoriteCache;

  Future<List<SongEntity>>? _songInflight;

  bool get isLoggedIn => KugouAuth.instance.isLoggedIn.value;

  /// 首页推荐缓存。必须缓存：点歌播放时会再拉一次完整列表当队列，两次拉到
  /// 的内容和顺序必须一致，否则「屏幕上点的那首」和「队列里那个下标」对不上。
  List<SongEntity>? _songCache;

  @override
  String get id => 'kugou';

  @override
  String get label => '酷狗音乐';

  @override
  IconData get icon => Icons.library_music_rounded;

  @override
  String get assetIcon => 'assets/source/kugou.png';

  @override
  Color get accent => const Color(0xFF2CA2F9);

  @override
  bool get isAvailable => true;

  @override
  String get unavailableHint => '';

  String? lastError;

  void reset() {
    _rankCache = null;
    _songCache = null;
    _plazaCache = null;
    _plazaOrdered = null;
    _plazaComplete = false;
    _plazaInflight = null;
    _plazaListeners.clear();
    _albumCache = null;
    _singerCache = null;
    _knownSingers.clear();
    _artistCache.clear();
    _artistIndexCache = null;
    _songListCache.clear();
    _rankIds.clear();
    _cloudCache = null;
    _favoriteCache = null;
    _songInflight = null;
    _playlistTagIds = null;
  }

  /// 云端歌单。没登录返回空，调用方据此不渲染。
  Future<List<KugouPlaylist>> _cloudPlaylists() async {
    if (!isLoggedIn) return const [];
    final cached = _cloudCache;
    if (cached != null) return cached;
    final lists = await _api.userPlaylists();
    // 去掉酷狗自动建的空「默认收藏」歌单（一直空白，和「我喜欢」不是一个）。
    final filtered = [
      for (final p in lists)
        if (!p.name.contains('默认收藏')) p,
    ];
    _cloudCache = filtered;
    return filtered;
  }

  /// 歌单广场。JSON 按页取，调用方给的 [limit] 决定拿多少（推荐广场一共 600）。
  ///
  /// 已经拿到的页会立刻交给 [onPartial]，并留在 [_plazaOrdered] 里。
  /// 退出再进不用等 20 页重打完：有多少先画多少，没下完的页接着下。
  Future<List<KugouPlaylist>> _plazaPlaylists({
    int limit = 600,
    void Function(List<KugouPlaylist>)? onPartial,
  }) async {
    if (onPartial != null) _plazaListeners.add(onPartial);
    try {
      final have = _plazaOrdered;
      if (have != null && have.isNotEmpty) onPartial?.call(have);
      while (!_plazaSatisfied(limit)) {
        final before = _plazaOrdered?.length ?? 0;
        final pending = _plazaInflight ??= _fillPlaza(limit);
        await pending;
        final after = _plazaOrdered?.length ?? 0;
        // 这一轮一个都没多出来（网络失败），别在这里空转把页面钉死。
        if (after == before) break;
      }
      final ordered = _plazaOrdered ?? const <KugouPlaylist>[];
      if (ordered.isEmpty) {
        debugPrint('[KugouSource] 歌单广场解析为空');
      }
      return _slicePlaza(ordered, limit);
    } finally {
      if (onPartial != null) _plazaListeners.remove(onPartial);
    }
  }

  bool _plazaSatisfied(int limit) {
    final have = _plazaOrdered;
    if (have == null || have.isEmpty) return false;
    return _plazaComplete || have.length >= limit;
  }

  List<KugouPlaylist> _slicePlaza(List<KugouPlaylist> lists, int limit) =>
      lists.length <= limit ? lists : lists.sublist(0, limit);

  void _publishPlaza(List<KugouPlaylist> ordered, {required bool complete}) {
    _plazaOrdered = ordered;
    if (complete) _plazaComplete = true;
    _rememberPlaza(ordered);
    for (final listener in List<void Function(List<KugouPlaylist>)>.of(
      _plazaListeners,
    )) {
      listener(ordered);
    }
  }

  /// 从已有页的下一页继续。和正在进行的那次共用同一个 Future，
  /// 避免退出再进又平行打出一套 20 页。
  Future<void> _fillPlaza(int limit) async {
    final seed = List<KugouPlaylist>.of(_plazaOrdered ?? const []);
    final startPage = seed.isEmpty ? 1 : (seed.length ~/ 30) + 1;
    try {
      final loaded = await _api.plazaPlaylists(
        limit: limit,
        startPage: startPage,
        already: seed,
        onUpdate: (soFar) => _publishPlaza(soFar, complete: false),
      );
      _publishPlaza(loaded.items, complete: loaded.complete);
      if (loaded.items.isEmpty) {
        debugPrint('[KugouSource] 歌单广场解析为空');
      }
    } on KugouApiException catch (e) {
      debugPrint('[KugouSource] plazaPlaylists error: ${e.message}');
    } finally {
      _plazaInflight = null;
    }
  }

  void _rememberPlaza(List<KugouPlaylist> lists) {
    final merged = <KugouPlaylist>[...?_plazaCache];
    final seen = {for (final p in merged) p.id};
    for (final p in lists) {
      if (seen.add(p.id)) merged.add(p);
    }
    _plazaCache = merged;
  }

  /// 分类树。走网关 `/pubsongs/v1/get_tags_by_type`（参考 KuGouMusicApi），
  /// 老的 mobilecdn `tag/list` 只剩「年龄」一组、children 全空，已经不用了。
  Map<String, String>? _playlistTagIds;

  Future<Map<String, List<String>>> playlistCategoryGroups() async {
    try {
      final groups = await _api.playlistTagGroups();
      final out = <String, List<String>>{};
      final ids = <String, String>{};
      for (final entry in groups.entries) {
        final names = <String>[];
        for (final tag in entry.value) {
          var label = tag.name;
          if (ids.containsKey(label)) label = '${entry.key}·${tag.name}';
          ids[label] = '${tag.id}';
          names.add(label);
        }
        if (names.isNotEmpty) out[entry.key] = names;
      }
      _playlistTagIds = ids;
      return out;
    } on KugouApiException catch (e) {
      debugPrint('[KugouSource] playlistCategoryGroups error: ${e.message}');
      return const {};
    }
  }

  Future<List<SourcePlaylist>> playlistsByCategory(String cat) async {
    if (_playlistTagIds == null) await playlistCategoryGroups();
    final tagId = int.tryParse(_playlistTagIds?[cat] ?? '');
    if (tagId == null) return playlists(limit: 600);
    try {
      final lists = await _api.specialRecommendPlaylists(tagId);
      _rememberPlaza(lists);
      return [
        for (final p in lists)
          SourcePlaylist(
            id: '$id:${p.id}',
            name: p.name,
            coverId: p.coverUrl,
            trackCount: p.trackCount,
          ),
      ];
    } on KugouApiException catch (e) {
      debugPrint('[KugouSource] playlistsByCategory error: ${e.message}');
      return const [];
    }
  }

  /// 新碟上架。免登录。返回的是 [SourcePlaylist]，点进去按专辑取歌。
  Future<List<SourcePlaylist>> albums({int limit = 30}) async {
    try {
      final cached = _albumCache;
      final list = cached ?? await _api.newAlbums(limit: limit);
      _albumCache = list;
      return [
        for (final a in list)
          SourcePlaylist(
            id: '$id:${a.id}',
            name: a.name,
            coverId: a.coverUrl,
            trackCount: a.trackCount,
          ),
      ];
    } on KugouApiException catch (e) {
      lastError = '新碟读取失败：${e.message}';
      debugPrint('[KugouSource] albums error: ${e.message}');
      return const [];
    }
  }

  /// 歌手分类：地区 / 性别（酷狗歌手接口只支持 type 地区 + sextype 性别，
  /// 没有流派 / 字母 —— KuGouMusicApi 的 singer/list 也是这两个)。之前把 10 个
  /// 「地区+性别」组合挤在一组里，现在按维度拆成两组，和 QQ 的筛法一致。
  static const Map<String, List<String>> _artistCategoryGroups = {
    '地区': ['华语', '欧美', '日韩', '其他'],
    '性别': ['男', '女', '组合'],
    '字母': [
      'A',
      'B',
      'C',
      'D',
      'E',
      'F',
      'G',
      'H',
      'I',
      'J',
      'K',
      'L',
      'M',
      'N',
      'O',
      'P',
      'Q',
      'R',
      'S',
      'T',
      'U',
      'V',
      'W',
      'X',
      'Y',
      'Z',
      '#',
    ],
  };

  /// 字母索引缓存（title → 歌手），来自网关 singer/list 的字母分组。
  Map<String, List<SourcePlaylist>>? _artistIndexCache;

  /// 分类名 → (type 地区, sextype 性别)。
  static const Map<String, ({int type, int sex})> _artistFilterOf = {
    '华语': (type: 1, sex: 0),
    '欧美': (type: 2, sex: 0),
    '日韩': (type: 3, sex: 0),
    '其他': (type: 4, sex: 0),
    '男': (type: 0, sex: 1),
    '女': (type: 0, sex: 2),
    '组合': (type: 0, sex: 3),
  };

  /// 歌手浏览。默认人气榜，右上角可以按地区和性别筛选。
  Future<List<SourcePlaylist>> artists({int limit = 60}) =>
      _artists(limit: limit);

  Future<Map<String, List<String>>> artistCategoryGroups() async =>
      _artistCategoryGroups;

  Future<List<SourcePlaylist>> artistsByCategory(String cat) async {
    final filter = _artistFilterOf[cat];
    if (filter != null) {
      return _artists(type: filter.type, sextype: filter.sex, cacheKey: cat);
    }
    // 字母（含 #）：网关歌手索引按字母分组，取对应那一组。
    if (RegExp(r'^[A-Z#]$').hasMatch(cat)) return _artistsByLetter(cat);
    return artists();
  }

  Future<List<SourcePlaylist>> _artistsByLetter(String letter) async {
    var index = _artistIndexCache;
    if (index == null) {
      try {
        final groups = await _api.singerIndex();
        index = {
          for (final e in groups.entries)
            e.key: [
              for (final s in e.value)
                SourcePlaylist(
                  id: '$id:${s.id}',
                  name: s.name,
                  coverId: s.coverUrl,
                  trackCount: s.trackCount,
                ),
            ],
        };
        if (index.isNotEmpty) _artistIndexCache = index;
      } on KugouApiException catch (e) {
        lastError = '歌手索引读取失败：${e.message}';
        debugPrint('[KugouSource] singerIndex error: ${e.message}');
        return const [];
      }
    }
    return index[letter] ?? const [];
  }

  Future<List<SourcePlaylist>> _artists({
    int limit = 60,
    int type = 0,
    int sextype = 0,
    String cacheKey = '热门',
  }) async {
    final cached = _artistCache[cacheKey];
    if (cached != null) return cached;
    try {
      final list = await _api.singerList(
        limit: limit,
        type: type,
        sextype: sextype,
      );
      final mapped = <SourcePlaylist>[];
      for (final s in list) {
        _knownSingers.add(s.id);
        mapped.add(
          SourcePlaylist(
            id: '$id:${s.id}',
            name: s.name,
            coverId: s.coverUrl,
            trackCount: s.trackCount,
          ),
        );
      }
      _singerCache = list;
      if (mapped.isNotEmpty) _artistCache[cacheKey] = mapped;
      return mapped;
    } on KugouApiException catch (e) {
      lastError = '歌手读取失败：${e.message}';
      debugPrint('[KugouSource] artists error: ${e.message}');
      return const [];
    }
  }

  /// 每日推荐。免登录可用。
  Future<List<SongEntity>> dailyRecommend() async {
    try {
      final songs = await _api.dailyRecommend();
      if (songs.isEmpty) lastError = '每日推荐没有返回歌曲';
      return [for (final s in songs) KugouPlaybackService.toSongEntity(s)];
    } on KugouApiException catch (e) {
      lastError = '每日推荐读取失败：${e.message}';
      debugPrint('[KugouSource] dailyRecommend error: ${e.message}');
      return const [];
    }
  }

  /// 私人漫游。
  ///
  /// **官方接口对这个账号是不通的**：2026-09-16 真机实测，即使已登录（云端歌单
  /// 和「我喜欢」都取得到，token 有效）也一律 `error_code 200101`，试过六种参数
  /// 组合结果一样。Beans 的包里同样有「酷狗私人漫游无个性化结果 / 使用每日推荐
  /// 兜底」两句文案，说明它撞的是同一堵墙 —— 大概率是账号/风控级限制
  /// （和一直拿不到的 dfid 有关）。所以别再往参数和登录态上找原因。
  ///
  /// 兜底**故意不用每日推荐**：那样两个入口内容完全一样，等于摆了两个同样的
  /// 按钮。改用榜单混合（TOP500 + 飙升 + 新歌，按天做种子打乱），内容是真的
  /// 不同，也更像「漫游」该有的样子。
  Future<List<SongEntity>> personalRadio() async {
    if (isLoggedIn) {
      try {
        final songs = await _api.personalRadio();
        if (songs.isNotEmpty) {
          return [for (final s in songs) KugouPlaybackService.toSongEntity(s)];
        }
        debugPrint('[KugouSource] 私人漫游无结果，退榜单混合');
      } on KugouApiException catch (e) {
        debugPrint('[KugouSource] personalRadio error: ${e.message}，退榜单混合');
      }
    } else {
      debugPrint('[KugouSource] 未登录，私人漫游直接退榜单混合');
    }
    return _recommendedSongs();
  }

  /// 「我喜欢」里所有歌曲的酷狗 hash 集合，供收藏状态（红心）回显用。
  ///
  /// 复用 [_favorites] 的缓存，不额外打网络。未登录返回空集。
  Future<Set<String>> favoriteHashes() async {
    final songs = await _favorites();
    final set = <String>{};
    for (final s in songs) {
      final h = SongSource.decodeKugou(s.id);
      if (h != null && h.isNotEmpty) set.add(h);
    }
    return set;
  }

  /// 收藏发生变化（加入/移除「我喜欢」）后清掉缓存，让下次回显读到最新。
  void invalidateFavoriteCache() {
    _favoriteCache = null;
  }

  /// 「我喜欢」。酷狗把它当成一张普通的云端歌单，靠名字认。
  Future<List<SongEntity>> _favorites() async {
    if (!isLoggedIn) return const [];
    final cached = _favoriteCache;
    if (cached != null) return cached;
    final lists = await _cloudPlaylists();
    if (lists.isEmpty) return const [];
    final liked = lists.firstWhere(
      (p) => p.name.contains('我喜欢') || p.name.contains('喜欢的'),
      orElse: () => lists.first,
    );
    final songs = await _api.userPlaylistSongs(liked.id);
    final entities = [
      for (final s in songs) KugouPlaybackService.toSongEntity(s),
    ];
    // 只缓存非空：空结果多半是时序/瞬时失败，缓存住会「登录了收藏还是空」。
    if (entities.isNotEmpty) _favoriteCache = entities;
    debugPrint('[KugouSource] 收藏 ${entities.length} 首（${liked.name}）');
    return entities;
  }

  Future<List<SongEntity>> _recommendedSongs() {
    final cached = _songCache;
    if (cached != null && cached.isNotEmpty) return Future.value(cached);
    // 首页一次加载里，hero、最新歌曲、歌曲页会同时问推荐 —— 缓存要等第一次
    // 回来才有，中间那几发就都真的打出去了（日志里表现为「推荐歌曲 60 首」
    // 一次加载打印三遍）。共用同一个 in-flight future。
    return _songInflight ??= _loadRecommended().whenComplete(() {
      _songInflight = null;
    });
  }

  Future<List<SongEntity>> _loadRecommended() async {
    final songs = await _api.recommendSongs(limit: 60);
    final entities = [
      for (final s in songs) KugouPlaybackService.toSongEntity(s),
    ];
    if (entities.isNotEmpty) _songCache = entities;
    debugPrint('[KugouSource] 推荐歌曲 ${entities.length} 首');
    return entities;
  }

  @override
  Future<SourceHero?> hero() => refreshHero();

  @override
  Future<SourceHero?> refreshHero() async {
    try {
      final songs = await _recommendedSongs();
      if (songs.isEmpty) return null;
      // 复制一份再打乱：直接 shuffle 会把缓存本体（也就是首页列表）搅了。
      final shuffled = [...songs]..shuffle();
      return SourceHero(song: shuffled.first, queue: shuffled, label: '热门推荐');
    } on KugouApiException catch (e) {
      lastError = '推荐读取失败：${e.message}';
      debugPrint('[KugouSource] hero error: ${e.message}');
      return null;
    }
  }

  @override
  Future<List<SongEntity>> feed(HomeFeed kind, {int limit = 10}) async {
    final all = await fullFeed(kind, limit: limit);
    return all.length <= limit ? all : all.sublist(0, limit);
  }

  @override
  Future<List<SongEntity>> fullFeed(HomeFeed kind, {required int limit}) async {
    try {
      switch (kind) {
        case HomeFeed.favorites:
          return await _favorites();
        case HomeFeed.recentPlayed:
          // 酷狗没有稳定可用的播放历史接口。与其猜一个，不如用本机播过的
          // 记录 —— 用户想在这块看到的本来就是「我刚才听的」。
          await PlayedSongCache.instance.ensureLoaded();
          return PlayedSongCache.instance.recent(
            limit: limit,
            idPrefix: SongSource.kugouPrefix,
          );
        case HomeFeed.latestSongs:
          return await _recommendedSongs();
      }
    } on KugouApiException catch (e) {
      lastError = '读取失败：${e.message}';
      debugPrint('[KugouSource] feed $kind error: ${e.message}');
      return const [];
    }
  }

  @override
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      KugouPlaybackService.instance.prepareQueue(songs);

  @override
  Future<List<SongEntity>> search(String keyword, {int limit = 30}) async {
    try {
      final songs = await _api.searchSongs(keyword, limit: limit);
      return [for (final s in songs) KugouPlaybackService.toSongEntity(s)];
    } on KugouApiException catch (e) {
      lastError = '搜索失败：${e.message}';
      debugPrint('[KugouSource] search error: ${e.message}');
      return const [];
    }
  }

  /// 全部公开榜，一共 55 个。id 形如 kugou:<榜单 id>。
  Future<List<SourcePlaylist>> toplists() async {
    var ranks = _rankCache;
    if (ranks == null || ranks.isEmpty) {
      ranks = await _api.rankList(limit: 80);
      if (ranks.isNotEmpty) _rankCache = ranks;
    }
    for (final rank in ranks) {
      _rankIds.add(rank.id);
    }
    return [
      for (final rank in ranks)
        SourcePlaylist(
          id: '$id:${rank.id}',
          name: rank.name,
          coverId: rank.coverUrl,
          trackCount: rank.trackCount,
        ),
    ];
  }

  SourcePlaylist _mapPlaylist(KugouPlaylist p) => SourcePlaylist(
    id: '$id:${p.id}',
    name: p.name,
    coverId: p.coverUrl,
    trackCount: p.trackCount,
  );

  List<SourcePlaylist> _composePlaylists(
    List<KugouPlaylist> cloud,
    List<KugouPlaylist> plaza,
    int limit,
  ) => [
    for (final p in cloud) _mapPlaylist(p),
    for (final p in plaza.take(limit)) _mapPlaylist(p),
  ];

  @override
  Future<List<SourcePlaylist>> playlists({int limit = 10}) =>
      _loadPlaylists(limit: limit);

  /// 歌单页用这个：云端歌单和广场每一页到了就回调，不必等 600 个齐。
  Future<List<SourcePlaylist>> loadPlaylists(
    void Function(List<SourcePlaylist>) onPartial, {
    int limit = 600,
  }) => _loadPlaylists(limit: limit, onPartial: onPartial);

  Future<List<SourcePlaylist>> _loadPlaylists({
    required int limit,
    void Function(List<SourcePlaylist>)? onPartial,
  }) async {
    try {
      // 只放歌单：自己的云端歌单在前，后面是广场。榜单走单独的排行榜入口。
      // 云端通常比广场快，先交出去，歌单页不用干等广场第一页。
      final cloud = await _cloudPlaylists();
      if (cloud.isNotEmpty) {
        onPartial?.call(_composePlaylists(cloud, const [], limit));
      }
      final plazaLimit = limit < 30 ? 30 : limit;
      final plaza = await _plazaPlaylists(
        limit: plazaLimit,
        onPartial: onPartial == null
            ? null
            : (lists) => onPartial(_composePlaylists(cloud, lists, limit)),
      );
      return _composePlaylists(cloud, plaza, limit);
    } on KugouApiException catch (e) {
      debugPrint('[KugouSource] playlists error: ${e.message}');
      return const [];
    }
  }

  @override
  Future<List<SongEntity>> playlistSongs(String playlistId) =>
      playlistSongsProgressive(playlistId, (_) {});

  @override
  Future<List<SongEntity>> playlistSongsProgressive(
    String playlistId,
    void Function(List<SongEntity> songs) onUpdate,
  ) async {
    final raw = playlistId.startsWith('$id:')
        ? playlistId.substring(id.length + 1)
        : playlistId;
    final listId = int.tryParse(raw);
    if (listId == null) return const [];
    final cached = _songListCache[listId];
    if (cached != null) {
      onUpdate(cached);
      return cached;
    }
    try {
      final songs = await _songsFor(listId, onUpdate);
      if (songs.isNotEmpty) _songListCache[listId] = songs;
      onUpdate(songs);
      return songs;
    } on KugouApiException catch (e) {
      debugPrint('[KugouSource] playlistSongs error: ${e.message}');
      return const [];
    }
  }

  Future<List<SongEntity>> _songsFor(
    int listId,
    void Function(List<SongEntity> songs) onUpdate,
  ) async {
    List<SongEntity> map(List<KugouSong> songs) => [
      for (final s in songs) KugouPlaybackService.toSongEntity(s),
    ];

    final plaza = _plazaCache ?? const <KugouPlaylist>[];
    final albums = _albumCache ?? const <KugouPlaylist>[];
    final cloud = _cloudCache ?? const <KugouPlaylist>[];
    if (_knownSingers.contains(listId) ||
        (_singerCache ?? const <KugouPlaylist>[]).any((p) => p.id == listId)) {
      return map(await _api.singerSongs(listId));
    }
    if (albums.any((p) => p.id == listId)) {
      return map(await _api.albumSongs(listId, limit: 100));
    }
    if (_rankIds.contains(listId)) {
      final raw = await _api.rankSongs(
        listId,
        limit: 500,
        onPage: (page) => onUpdate(map(page)),
      );
      return map(raw);
    }
    if (plaza.any((p) => p.id == listId)) {
      final raw = await _api.specialSongs(
        listId,
        limit: 500,
        onPage: (page) => onUpdate(map(page)),
      );
      return map(raw);
    }
    if (cloud.any((p) => p.id == listId)) {
      return map(await _api.userPlaylistSongs(listId));
    }
    final raw = await _api.rankSongs(
      listId,
      limit: 100,
      onPage: (page) => onUpdate(map(page)),
    );
    return map(raw);
  }
}
