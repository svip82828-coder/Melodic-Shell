import 'package:flutter/material.dart';
import 'package:lpinyin/lpinyin.dart';

import '../../state/song_source.dart';
import '../../state/song_state.dart';
import '../migu/migu_api_client.dart';
import '../migu/migu_auth.dart';
import '../migu/migu_models.dart';
import '../migu/migu_playback_service.dart';
import '../played_song_cache.dart';
import 'artist_cover_cache.dart';
import 'music_source.dart';

/// 咪咕音乐源（搜索 + 首页热门 + 歌手 + 播放 + 扫码登录）。
///
/// 搜索/封面直连咪咕（`search_all.do`，免签名、带真封面）；播放免登录走聚合/
/// LX 的 mg 后端，登录后额外尝试咪咕自家直连 VIP 地址（见 [MiguPlaybackService]）。
/// 首页用「热门歌手混合」充当推荐（咪咕官方榜接口解析复杂，MVP 先用搜索拼）。
class MiguSource implements MusicSource {
  MiguSource._();
  static final MiguSource instance = MiguSource._();

  final MiguApiClient _api = MiguApiClient.instance;

  String? lastError;

  List<SongEntity>? _hotCache;
  Future<List<SongEntity>>? _hotInflight;

  @override
  String get id => 'migu';

  @override
  String get label => '咪咕音乐';

  @override
  IconData get icon => Icons.library_music_rounded;

  @override
  String get assetIcon => 'assets/source/migu.png';

  @override
  Color get accent => const Color(0xFFE02020);

  @override
  bool get isAvailable => true;

  @override
  String get unavailableHint => '';

  Future<List<SongEntity>> _hot() {
    if (_hotCache != null) return Future.value(_hotCache);
    return _hotInflight ??= () async {
      try {
        final songs = await _hotMix();
        final mapped = [
          for (final s in songs) MiguPlaybackService.toSongEntity(s),
        ];
        if (mapped.isNotEmpty) _hotCache = mapped;
        return mapped;
      } catch (e) {
        debugPrint('[MiguSource] hot error: $e');
        return const <SongEntity>[];
      } finally {
        _hotInflight = null;
      }
    }();
  }

  /// 热门混合：一次搜多位热门歌手（每天轮换窗口），合并去重打乱，充当首页流。
  Future<List<MiguSong>> _hotMix() async {
    final day = DateTime.now().day;
    final picks = [
      for (var i = 0; i < 5; i++) _hotArtists[(day + i) % _hotArtists.length],
    ];
    final results = await Future.wait([
      for (final a in picks) _api.search(a, limit: 10),
    ]);
    final merged = <MiguSong>[];
    final seen = <String>{};
    for (final list in results) {
      for (final s in list) {
        if (seen.add(s.copyrightId)) merged.add(s);
      }
    }
    merged.shuffle();
    return merged.take(30).toList();
  }

  @override
  Future<SourceHero?> hero() => refreshHero();

  @override
  Future<SourceHero?> refreshHero() async {
    final songs = await _hot();
    if (songs.isEmpty) return null;
    final shuffled = [...songs]..shuffle();
    return SourceHero(song: shuffled.first, queue: shuffled, label: '咪咕热门');
  }

  @override
  Future<List<SongEntity>> feed(HomeFeed kind, {int limit = 10}) async {
    final all = await fullFeed(kind, limit: limit);
    return all.length <= limit ? all : all.sublist(0, limit);
  }

  @override
  Future<List<SongEntity>> fullFeed(HomeFeed kind, {required int limit}) async {
    await MiguAuth.instance.ensureLoaded();
    final loggedIn = MiguAuth.instance.isLoggedIn.value;
    switch (kind) {
      case HomeFeed.favorites:
        // 登录后读咪咕的「喜欢的音乐」（2026-11-11 前这里直接返回空，登录了也没有）。
        if (!loggedIn) return const [];
        return _userSongs('我喜欢', () => _api.likedSongs(limit: limit));
      case HomeFeed.recentPlayed:
        // 登录了先用咪咕云端「最近在听」（含在咪咕 App 里听的），没有再用本机记录。
        if (loggedIn) {
          final cloud = await _userSongs('最近在听', _api.recentPlayed);
          if (cloud.isNotEmpty) return cloud.take(limit).toList();
        }
        await PlayedSongCache.instance.ensureLoaded();
        return PlayedSongCache.instance.recent(
          limit: limit,
          idPrefix: SongSource.miguPrefix,
        );
      case HomeFeed.latestSongs:
        // 登录了用按账号推荐的「今日推荐」，取不到再用热门歌手混合。
        if (loggedIn) {
          final today = await _userSongs('今日推荐', _api.todayRecommend);
          if (today.isNotEmpty) return today;
        }
        return _hot();
    }
  }

  /// 登录后的用户数据：失败时记下原因（凭证失效会提示重新扫码），返回空。
  Future<List<SongEntity>> _userSongs(
    String label,
    Future<List<MiguSong>> Function() load,
  ) async {
    try {
      final songs = await load();
      lastError = null;
      return [for (final s in songs) MiguPlaybackService.toSongEntity(s)];
    } on MiguApiException catch (e) {
      lastError = '$label读取失败：${e.message}';
      debugPrint('[MiguSource] $label error: ${e.message}');
      return const [];
    }
  }

  Map<String, String>? _playlistTagIds;
  final Map<String, String> _singerIds = {};

  /// 歌单广场（首页「歌单」入口，默认「流行」）。id 形如 mgp:<歌单 id>。
  @override
  Future<List<SourcePlaylist>> playlists({int limit = 10}) async {
    final list = await _api.plazaPlaylists();
    return [
      for (final p in list.take(limit))
        SourcePlaylist(id: 'mgp:${p.id}', name: p.name, coverId: p.pic),
    ];
  }

  /// 歌单分类：热门 / 风格 / 语种 / 场景 / 主题 / 心情。
  Future<Map<String, List<String>>> playlistCategoryGroups() async {
    final tags = await _api.playlistTags();
    final groups = <String, List<String>>{};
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
    if (_playlistTagIds == null) await playlistCategoryGroups();
    final tagId = _playlistTagIds?[cat];
    if (tagId == null) return const [];
    final list = await _api.plazaPlaylists(tagId: tagId);
    return [
      for (final p in list)
        SourcePlaylist(id: 'mgp:${p.id}', name: p.name, coverId: p.pic),
    ];
  }

  /// 官方目录之外、实测也能拿歌的榜（2026-11-05 逐个试 columnId 试出来的）。
  static const List<({String id, String name})> _extraCharts = [
    (id: '23189399', name: '内地榜'),
    (id: '23189800', name: '港台榜'),
    (id: '76557036', name: '彩铃分贝榜'),
    (id: '15279290', name: '新歌速递'),
  ];

  /// 官方目录拿不到时的兜底（目录里的 9 个 + 上面 3 个）。
  static const List<({String id, String name})> _fallbackCharts = [
    (id: '83048887', name: '全网热歌榜'),
    (id: '83049014', name: '抖音热歌榜'),
    (id: '83048867', name: '免费热歌榜'),
    (id: '83049056', name: '收藏人气榜'),
    (id: '76557745', name: '会员臻爱榜'),
    (id: '83176390', name: '国风热歌榜'),
    (id: '27553319', name: '尖叫新歌榜'),
    (id: '27186466', name: '尖叫热歌榜'),
    (id: '27553408', name: '尖叫原创榜'),
  ];

  /// 咪咕排行榜（首页「排行榜」入口）：官方榜单目录（带封面）+ 3 个目录外的榜，
  /// 原来只有尖叫三榜。目录外的榜没封面，取榜里第一首歌的封面。
  Future<List<SourcePlaylist>> toplists({int limit = 10}) async {
    final catalog = await _api.rankCatalog();
    final base = catalog.isNotEmpty
        ? catalog
        : [
            for (final c in _fallbackCharts)
              (id: c.id, name: c.name, pic: null),
          ];
    final ids = {for (final c in base) c.id};
    final extras = [
      for (final c in _extraCharts)
        if (!ids.contains(c.id)) c,
    ];
    final needCover = [
      for (final c in [
        ...base,
        ...extras.map((e) => (id: e.id, name: e.name, pic: null)),
      ])
        if (c.pic == null) c.id,
    ];
    final firsts = await Future.wait([
      for (final id in needCover) _api.chart(id, limit: 1),
    ]);
    final coverOf = <String, String?>{
      for (var i = 0; i < needCover.length; i++)
        needCover[i]: firsts[i].isNotEmpty ? firsts[i].first.coverUrl : null,
    };
    return [
      for (final c in base)
        SourcePlaylist(
          id: 'mgt:${c.id}',
          name: c.name,
          coverId: c.pic ?? coverOf[c.id],
        ),
      for (final c in extras)
        SourcePlaylist(id: 'mgt:${c.id}', name: c.name, coverId: coverOf[c.id]),
    ];
  }

  /// 分类名 → 组成它的 tab 列表（地区 = 男+女+组合；性别 = 华语+欧美+日韩）。
  Map<String, List<String>>? _artistTabs;

  /// 字母索引缓存（A–Z / # → 歌手），首次点字母时把 9 个 tab 全拉下来按拼音
  /// 首字母分好组。
  Map<String, List<SourcePlaylist>>? _artistLetterCache;

  /// 歌手索引列表缓存（tab → 歌手列表）。索引一次给全（华语男 1398 个、约 400KB），
  /// 「全部」和分类都要用，缓存在内存里避免来回拉。
  final Map<String, List<({String id, String name, String? pic})>>
  _singerListCache = {};

  Future<List<({String id, String name, String? pic})>> _singerList(
    String tab,
  ) async {
    final hit = _singerListCache[tab];
    if (hit != null) return hit;
    final list = await _api.singerIndexList(tab);
    if (list.isNotEmpty) _singerListCache[tab] = list;
    return list;
  }

  /// 歌手分类：地区（华语 / 欧美 / 日韩）+ 性别（男 / 女 / 组合）。
  /// 咪咕歌手索引接口只有 9 个「地区×性别」格子（huayu-nan 这种）；之前是按格子
  /// 分组，现在拆成两个维度，点「地区」合并该地区的男/女/组合，点「性别」合并
  /// 三个地区的该性别 —— 和 QQ 的筛法一致。
  Future<Map<String, List<String>>> artistCategoryGroups() async {
    final tabs = await _api.singerIndexTabs();
    if (tabs.isEmpty) return const {};
    final regions = <String>[];
    final sexes = <String>[];
    final tabsOf = <String, List<String>>{};
    for (final t in tabs) {
      final region = t.group.trim();
      final sex = t.name.trim();
      if (region.isNotEmpty && !regions.contains(region)) regions.add(region);
      if (sex.isNotEmpty && !sexes.contains(sex)) sexes.add(sex);
      if (region.isNotEmpty) {
        tabsOf.putIfAbsent(region, () => []).add(t.tab);
      }
      if (sex.isNotEmpty) tabsOf.putIfAbsent(sex, () => []).add(t.tab);
    }
    final groups = <String, List<String>>{};
    if (regions.isNotEmpty) groups['地区'] = regions;
    if (sexes.isNotEmpty) groups['性别'] = sexes;
    groups['字母'] = [...'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.split(''), '#'];
    _artistTabs = tabsOf;
    return groups;
  }

  /// 名字首字母（中文按拼音，英文按首字母；其它归 #）。
  static String _initialOf(String name) {
    final n = name.trim();
    if (n.isEmpty) return '#';
    // 英文/数字名字直接用首字符；中文走拼音。
    final c0 = n[0].toUpperCase();
    if (RegExp(r'^[A-Z]$').hasMatch(c0)) return c0;
    try {
      final py = PinyinHelper.getPinyin(
        n,
        separator: '',
        format: PinyinFormat.WITHOUT_TONE,
      );
      if (py.isNotEmpty) {
        final ch = py[0].toUpperCase();
        if (RegExp(r'^[A-Z]$').hasMatch(ch)) return ch;
      }
    } catch (_) {}
    return '#';
  }

  Future<Map<String, List<SourcePlaylist>>> _letterIndex() async {
    final cached = _artistLetterCache;
    if (cached != null) return cached;
    final tabs = await _api.singerIndexTabs();
    final tabIds = <String>{for (final t in tabs) t.tab};
    final lists = await Future.wait([
      for (final tab in tabIds) _singerList(tab),
    ]);
    final byLetter = <String, List<SourcePlaylist>>{};
    final seen = <String>{};
    for (final list in lists) {
      for (final s in list) {
        if (!seen.add(s.id)) continue;
        final letter = _initialOf(s.name);
        byLetter
            .putIfAbsent(letter, () => [])
            .add(
              SourcePlaylist(id: 'mga:${s.id}', name: s.name, coverId: s.pic),
            );
      }
    }
    return _artistLetterCache = byLetter;
  }

  /// 按分类拉歌手（合并该分类的 tab，去重；一次给全，点进去走 mgs/歌手 id）。
  Future<List<SourcePlaylist>> artistsByCategory(String cat) async {
    if (_artistTabs == null) await artistCategoryGroups();
    if (RegExp(r'^[A-Z#]$').hasMatch(cat)) {
      final index = await _letterIndex();
      return index[cat] ?? const [];
    }
    final tabs = _artistTabs?[cat] ?? const <String>[];
    if (tabs.isEmpty) return const [];
    final lists = await Future.wait([for (final t in tabs) _singerList(t)]);
    final seen = <String>{};
    final out = <SourcePlaylist>[];
    for (final list in lists) {
      for (final s in list) {
        if (!seen.add(s.id)) continue;
        out.add(
          SourcePlaylist(id: 'mga:${s.id}', name: s.name, coverId: s.pic),
        );
      }
    }
    return out;
  }

  /// 热门歌手（首页「歌手」入口）。点进去是该歌手的歌（搜索，带封面）。
  static const List<String> _hotArtists = [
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
    '周深',
    '张杰',
    '汪苏泷',
    '许嵩',
    '李宇春',
    '华晨宇',
    '邓丽君',
    '刘德华',
  ];

  // 歌手名 → 头像，存本地；第一次最多等 1.2 秒，剩下的后台补（见 ArtistCoverCache）。
  late final ArtistCoverCache _artistCovers = ArtistCoverCache(
    'migu.artistCovers.v1',
    _firstCover,
  );

  Future<String?> _firstCover(String name) async {
    try {
      final s = await _api.search(name, limit: 5);
      for (final song in s) {
        if (song.coverUrl != null && song.coverUrl!.isNotEmpty) {
          return song.coverUrl;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<List<SourcePlaylist>> artists({int limit = 30}) async {
    // 「全部」用咪咕歌手索引的华语男 / 女（索引顺序就是按热度排的），交错取前 N：
    // 名字 + 歌手 id + 头像都是索引接口直接给的。之前这里用写死的 20 个名字，
    // 头像靠搜歌凑（ArtistCoverCache），大多拿不到，页面上全是兜底图。
    final boys = await _singerList('huayu-nan');
    final girls = await _singerList('huayu-nv');
    if (boys.isNotEmpty || girls.isNotEmpty) {
      final out = <SourcePlaylist>[];
      final seen = <String>{};
      var i = 0;
      while (out.length < limit && (i < boys.length || i < girls.length)) {
        for (final s in [
          if (i < boys.length) boys[i],
          if (i < girls.length) girls[i],
        ]) {
          if (out.length >= limit) break;
          if (!seen.add(s.id)) continue;
          out.add(
            SourcePlaylist(id: 'mga:${s.id}', name: s.name, coverId: s.pic),
          );
        }
        i++;
      }
      if (out.isNotEmpty) return out;
    }
    // 索引拿不到才退回写死的热门名单（头像靠搜歌兜底）
    final covers = await _artistCovers.covers(_hotArtists);
    final ids = await _resolveSingerIds();
    return [
      for (final a in _hotArtists)
        SourcePlaylist(
          id: ids[a] != null ? 'mga:${ids[a]}' : 'mga:$a',
          name: a,
          coverId: covers[a],
        ),
    ];
  }

  Future<Map<String, String>> _resolveSingerIds() async {
    final missing = [
      for (final name in _hotArtists)
        if (!_singerIds.containsKey(name)) name,
    ];
    for (var i = 0; i < missing.length; i += 4) {
      final batch = missing.skip(i).take(4);
      await Future.wait([
        for (final name in batch)
          () async {
            final hit = await _api.findSinger(name);
            if (hit != null) _singerIds[name] = hit.id;
          }(),
      ]);
    }
    return _singerIds;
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
    // 歌手：mga:<歌手 id> 取这个歌手的歌。旧入口是歌手名，不是纯数字就按名字搜。
    if (playlistId.startsWith('mga:')) {
      final key = playlistId.substring(4);
      try {
        final songs = RegExp(r'^\d+$').hasMatch(key)
            ? await _api.artistSongs(key)
            : await _api.search(key, limit: 50);
        return [for (final s in songs) MiguPlaybackService.toSongEntity(s)];
      } catch (e) {
        debugPrint('[MiguSource] artist songs error: $e');
        return const [];
      }
    }
    // 榜单条目：id 形如 mgt:<columnId>。
    if (playlistId.startsWith('mgt:')) {
      final columnId = playlistId.substring(4);
      try {
        final songs = await _api.chart(columnId, limit: 100);
        return [for (final s in songs) MiguPlaybackService.toSongEntity(s)];
      } catch (e) {
        debugPrint('[MiguSource] chart songs error: $e');
        return const [];
      }
    }
    // 歌单条目：id 形如 mgp:<歌单 id>。
    if (playlistId.startsWith('mgp:')) {
      final songs = await _api.playlistSongs(playlistId.substring(4));
      return [for (final s in songs) MiguPlaybackService.toSongEntity(s)];
    }
    return const [];
  }

  @override
  Future<List<SongEntity>> prepareQueue(List<SongEntity> songs) =>
      MiguPlaybackService.instance.prepareQueue(songs);

  @override
  Future<List<SongEntity>> search(String keyword, {int limit = 30}) async {
    try {
      final songs = await _api.search(keyword, limit: limit);
      return [for (final s in songs) MiguPlaybackService.toSongEntity(s)];
    } catch (e) {
      lastError = '搜索失败：$e';
      debugPrint('[MiguSource] search error: $e');
      return const [];
    }
  }

  /// 换源 / 登录态变化后清掉缓存，让首页重新拉。
  void reset() {
    _hotCache = null;
    _hotInflight = null;
    _artistTabs = null;
    _artistLetterCache = null;
    _singerListCache.clear();
  }
}
