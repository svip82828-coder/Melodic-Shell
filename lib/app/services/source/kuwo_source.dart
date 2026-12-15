import 'package:flutter/material.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../kuwo/kuwo_api_client.dart';
import '../kuwo/kuwo_auth.dart';
import '../kuwo/kuwo_models.dart';
import '../kuwo/kuwo_playback_service.dart';
import '../played_song_cache.dart';
import 'music_source.dart';

/// 酷我音乐源。
///
/// 榜单、歌单广场、歌手目录不用登录。登录后能看自己的歌单，首页收藏读「我喜欢」。
/// 播放地址由 [KuwoPlaybackService] 解析（海棠 / 解灰 / antiserver），不读登录态。
class KuwoSource implements MusicSource {
  KuwoSource._();
  static final KuwoSource instance = KuwoSource._();

  final KuwoApiClient _api = KuwoApiClient.instance;

  String? lastError;

  // 榜单歌曲缓存：首页一次加载里 hero / 最新歌曲会同时问，合并成一次。
  List<SongEntity>? _rankCache;
  Future<List<SongEntity>>? _rankInflight;

  // 榜单目录缓存。第二次进排行榜不用再转圈。
  List<SourcePlaylist>? _toplistCache;

  // 歌单 / 榜单 / 歌手曲目。进过一次就直接给，避免再等整榜。
  final Map<String, List<SongEntity>> _listCache = {};
  final Map<String, Future<List<SongEntity>>> _listInflight = {};

  @override
  String get id => 'kuwo';

  @override
  String get label => '酷我音乐';

  @override
  IconData get icon => Icons.library_music_rounded;

  @override
  String get assetIcon => 'assets/source/kuwo.png';

  @override
  Color get accent => const Color(0xFFFF8A00);

  @override
  bool get isAvailable => true;

  @override
  String get unavailableHint => '';

  Future<List<SongEntity>> _rank() {
    if (_rankCache != null) return Future.value(_rankCache);
    return _rankInflight ??= () async {
      try {
        // 优先真·飙升榜（www，带完整封面）；www 被风控挡住就回落热门歌手搜索
        // （r.s，带封面）。为避免首页全是一个人，一次搜多位歌手混合打乱。
        var songs = await _api.rank(bangId: 93, limit: 30);
        if (songs.isEmpty) songs = await _hotMix();
        final mapped = [
          for (final s in songs) KuwoPlaybackService.toSongEntity(s),
        ];
        if (mapped.isNotEmpty) _rankCache = mapped;
        return mapped;
      } catch (e) {
        debugPrint('[KuwoSource] rank error: $e');
        return const <SongEntity>[];
      } finally {
        _rankInflight = null;
      }
    }();
  }

  /// 热门混合：一次搜多位热门歌手（每天轮换窗口），合并去重打乱，充当首页流。
  Future<List<KuwoSong>> _hotMix() async {
    const pool = [
      '周杰伦',
      '林俊杰',
      '邓紫棋',
      '薛之谦',
      '陈奕迅',
      '毛不易',
      '李荣浩',
      '张学友',
      '王菲',
      '李健',
      '赵雷',
      '陈粒',
    ];
    final day = DateTime.now().day;
    final picks = [for (var i = 0; i < 5; i++) pool[(day + i) % pool.length]];
    final results = await Future.wait([
      for (final a in picks) _api.search(a, limit: 10),
    ]);
    final merged = <KuwoSong>[];
    final seen = <String>{};
    for (final list in results) {
      for (final s in list) {
        if (seen.add(s.rid)) merged.add(s);
      }
    }
    merged.shuffle();
    return merged.take(30).toList();
  }

  @override
  Future<SourceHero?> hero() => refreshHero();

  @override
  Future<SourceHero?> refreshHero() async {
    final songs = await _rank();
    if (songs.isEmpty) return null;
    final shuffled = [...songs]..shuffle();
    return SourceHero(song: shuffled.first, queue: shuffled, label: '酷我热门');
  }

  @override
  Future<List<SongEntity>> feed(HomeFeed kind, {int limit = 10}) async {
    final all = await fullFeed(kind, limit: limit);
    return all.length <= limit ? all : all.sublist(0, limit);
  }

  @override
  Future<List<SongEntity>> fullFeed(HomeFeed kind, {required int limit}) async {
    switch (kind) {
      case HomeFeed.favorites:
        await KuwoAuth.instance.ensureLoaded();
        if (!KuwoAuth.instance.isLoggedIn.value) return const [];
        final lists = await _api.userPlaylists();
        KuwoUserPlaylist? fav;
        for (final list in lists) {
          if (list.favorite) {
            fav = list;
            break;
          }
        }
        if (fav == null) return const [];
        final songs = await _api.userPlaylistSongs(fav.id, limit: limit);
        return [for (final s in songs) KuwoPlaybackService.toSongEntity(s)];
      case HomeFeed.recentPlayed:
        await PlayedSongCache.instance.ensureLoaded();
        return PlayedSongCache.instance.recent(
          limit: limit,
          idPrefix: SongSource.kuwoPrefix,
        );
      case HomeFeed.latestSongs:
        return _rank();
    }
  }

  /// 推荐歌单（首页「歌单」入口）。登录后自己的歌单排在前面。
  @override
  Future<List<SourcePlaylist>> playlists({int limit = 10}) async {
    final mine = await _minePlaylists();
    final list = await _api.hotPlaylists(limit: limit < 30 ? 30 : limit);
    return [
      ...mine,
      for (final p in list.take(limit))
        SourcePlaylist(id: 'kwp:${p.id}', name: p.name, coverId: p.pic),
    ];
  }

  /// 不往排行榜里放的：儿童故事、相声（是有声内容，不是歌）。
  static const Set<String> _skipCharts = {'344', '291'};

  Map<String, String>? _playlistTagIds;
  final Map<String, List<SourcePlaylist>> _artistCache = {};

  static const List<({String id, String name})> _artistRegions = [
    (id: '1', name: '华语男'),
    (id: '2', name: '华语女'),
    (id: '3', name: '华语组合'),
    (id: '4', name: '日韩男'),
    (id: '5', name: '日韩女'),
    (id: '6', name: '日韩组合'),
    (id: '7', name: '欧美男'),
    (id: '8', name: '欧美女'),
    (id: '9', name: '欧美组合'),
    (id: '10', name: '其他'),
  ];

  /// 排行榜（首页「排行榜」入口）。id 形如 kwt:<榜单 id>。目录拿不到时至少
  /// 给几个常用榜。
  Future<List<SourcePlaylist>> toplists() async {
    final cached = _toplistCache;
    if (cached != null && cached.isNotEmpty) return cached;
    var charts = await _api.rankCatalog();
    if (charts.isEmpty) {
      charts = const [
        (id: '93', name: '酷我飙升榜', pic: null),
        (id: '17', name: '酷我新歌榜', pic: null),
        (id: '16', name: '酷我热歌榜', pic: null),
        (id: '158', name: '抖音热歌榜', pic: null),
      ];
    }
    final result = [
      for (final c in charts)
        if (!_skipCharts.contains(c.id))
          SourcePlaylist(id: 'kwt:${c.id}', name: c.name, coverId: c.pic),
    ];
    if (result.isNotEmpty) _toplistCache = result;
    return result;
  }

  /// 歌单分类（主题 / 心情 / 场景 / 年代 / 曲风 / 语言）。登录后多一组「账号」。
  Future<Map<String, List<String>>> playlistCategoryGroups() async {
    final tags = await _api.playlistTags();
    final groups = <String, List<String>>{};
    await KuwoAuth.instance.ensureLoaded();
    if (KuwoAuth.instance.isLoggedIn.value) {
      groups['账号'] = const ['我的歌单'];
    }
    final ids = <String, String>{};
    for (final entry in tags.entries) {
      final names = <String>[];
      for (final tag in entry.value) {
        var label = tag.name;
        if (ids.containsKey(label)) label = '${entry.key}·${tag.name}';
        ids[label] = tag.id;
        names.add(label);
      }
      if (names.isNotEmpty) groups[entry.key] = names;
    }
    _playlistTagIds = ids;
    return groups;
  }

  Future<List<SourcePlaylist>> playlistsByCategory(String cat) async {
    if (cat == '我的歌单') return _minePlaylists();
    final id = _playlistTagIds?[cat];
    if (id == null) {
      await playlistCategoryGroups();
    }
    final tagId = _playlistTagIds?[cat];
    if (tagId == null) return const [];
    final list = await _api.playlistsByTag(tagId, limit: 30);
    return [
      for (final p in list)
        SourcePlaylist(id: 'kwp:${p.id}', name: p.name, coverId: p.pic),
    ];
  }

  /// 歌手分类。地区是官方 category，字母是 prefix。
  Future<Map<String, List<String>>> artistCategoryGroups() async => {
    '地区': [for (final c in _artistRegions) c.name],
    '字母': [for (final c in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.split('')) c],
  };

  Future<List<SourcePlaylist>> artists({int limit = 60}) =>
      _artists(category: '0', limit: limit);

  Future<List<SourcePlaylist>> artistsByCategory(String cat) {
    for (final region in _artistRegions) {
      if (region.name == cat) {
        return _artists(category: region.id);
      }
    }
    if (cat.length == 1) return _artists(prefix: cat);
    return artists();
  }

  Future<List<SourcePlaylist>> _artists({
    String category = '0',
    String prefix = '',
    int limit = 60,
  }) async {
    final key = '$category|$prefix';
    final cached = _artistCache[key];
    if (cached != null) return cached;
    final list = await _api.artists(
      category: category,
      prefix: prefix,
      limit: limit,
    );
    final mapped = [
      for (final a in list)
        if (a.name.isNotEmpty)
          SourcePlaylist(id: 'kwa:${a.id}', name: a.name, coverId: a.pic),
    ];
    if (mapped.isNotEmpty) _artistCache[key] = mapped;
    return mapped;
  }

  Future<List<SourcePlaylist>> _minePlaylists() async {
    final lists = await _api.userPlaylists();
    final out = <SourcePlaylist>[];
    for (final p in lists) {
      var cover = p.pic;
      // 「我喜欢听」这张官方歌单不带封面（pl3_getuserlists 不给 pic），
      // 登录后歌单列表里它一直是白板。用第一首歌的封面兜底。
      if ((cover == null || cover.isEmpty) && p.favorite) {
        cover = await _randomSongCover(p.id);
      }
      out.add(SourcePlaylist(id: 'kwu:${p.id}', name: p.name, coverId: cover));
    }
    return out;
  }

  /// 歌单里随机一首歌的封面（每次进随机换一张）。失败或空歌单返回 null。
  Future<String?> _randomSongCover(String pid) async {
    try {
      final songs = await _api.userPlaylistSongs(pid, limit: 20);
      final covers = [
        for (final s in songs)
          if (s.coverUrl != null && s.coverUrl!.isNotEmpty) s.coverUrl!,
      ];
      if (covers.isEmpty) return null;
      return covers[DateTime.now().millisecondsSinceEpoch % covers.length];
    } catch (_) {
      return null;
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
    final cached = _listCache[playlistId];
    if (cached != null) {
      onUpdate(cached);
      return cached;
    }
    final inflight = _listInflight[playlistId];
    if (inflight != null) {
      final songs = await inflight;
      onUpdate(songs);
      return songs;
    }
    final future = _loadPlaylist(playlistId, onUpdate);
    _listInflight[playlistId] = future;
    try {
      final songs = await future;
      if (songs.isNotEmpty) _listCache[playlistId] = songs;
      return songs;
    } finally {
      _listInflight.remove(playlistId);
    }
  }

  Future<List<SongEntity>> _loadPlaylist(
    String playlistId,
    void Function(List<SongEntity> songs) onUpdate,
  ) async {
    List<SongEntity> map(List<KuwoSong> songs) => [
      for (final s in songs) KuwoPlaybackService.toSongEntity(s),
    ];

    // 歌手：kwa:<歌手 id>。旧入口曾用歌手名，不是纯数字就按名字搜。
    if (playlistId.startsWith('kwa:')) {
      final key = playlistId.substring(4);
      try {
        if (!RegExp(r'^\d+$').hasMatch(key)) {
          final songs = map(await _api.search(key, limit: 50));
          onUpdate(songs);
          return songs;
        }
        final songs = map(
          await _api.artistSongs(key, onPage: (page) => onUpdate(map(page))),
        );
        onUpdate(songs);
        return songs;
      } catch (e) {
        debugPrint('[KuwoSource] artist songs error: $e');
        return const [];
      }
    }
    // 自己的歌单：kwu:<歌单 id>。带登录态的接口空了就再试公开歌单接口。
    if (playlistId.startsWith('kwu:')) {
      final id = playlistId.substring(4);
      var songs = map(
        await _api.userPlaylistSongs(id, onPage: (page) => onUpdate(map(page))),
      );
      if (songs.isEmpty) {
        songs = map(
          await _api.playlistSongs(id, onPage: (page) => onUpdate(map(page))),
        );
      }
      onUpdate(songs);
      return songs;
    }
    // 榜单：kwt:<榜单 id>。歌单：kwp:<歌单 id>。第一页到了就先画。
    if (playlistId.startsWith('kwt:') || playlistId.startsWith('kwp:')) {
      final id = playlistId.substring(4);
      final raw = playlistId.startsWith('kwt:')
          ? await _api.bangSongs(id, onPage: (page) => onUpdate(map(page)))
          : await _api.playlistSongs(id, onPage: (page) => onUpdate(map(page)));
      final songs = map(raw);
      onUpdate(songs);
      return songs;
    }
    return const [];
  }

  @override
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      KuwoPlaybackService.instance.prepareQueue(songs);

  @override
  Future<List<SongEntity>> search(String keyword, {int limit = 30}) async {
    try {
      // 多拉 10 条：没封面的（UGC 歌既没专辑图也没歌手图，搜「晴天」有 3 条）
      // 直接丢掉，丢完还能凑够 limit 条。
      final songs = await _api.search(keyword, limit: limit + 10);
      final kept = [
        for (final s in songs)
          if ((s.coverUrl ?? '').isNotEmpty)
            KuwoPlaybackService.toSongEntity(s),
      ];
      return kept.length > limit ? kept.sublist(0, limit) : kept;
    } catch (e) {
      lastError = '搜索失败：$e';
      debugPrint('[KuwoSource] search error: $e');
      return const [];
    }
  }

  /// 换源 / 登出后清掉缓存，让首页重新拉。
  void reset() {
    _rankCache = null;
    _rankInflight = null;
    _toplistCache = null;
    _artistCache.clear();
    _listCache.clear();
    _listInflight.clear();
  }
}
