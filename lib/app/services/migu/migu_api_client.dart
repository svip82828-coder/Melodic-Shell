import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../source/migu_source.dart';
import '../source/music_source_registry.dart';
import 'migu_auth.dart';
import 'migu_models.dart';

class MiguApiException implements Exception {
  MiguApiException(this.message);
  final String message;
  @override
  String toString() => 'MiguApiException: $message';
}

/// 咪咕音乐 API 客户端（搜索 + 歌词）。
///
/// 搜索走 `pd.musicapp.migu.cn/MIGUM2.0/v1.0/content/search_all.do`：**免签名**，
/// 只要带 `channel: 0146921` 头 + okhttp UA，就回干净 JSON（含 copyrightId /
/// contentId / 多档图片封面 / 音质）。这是咪咕比酷我强的地方 —— 搜索结果自带
/// 真封面，不像酷我榜单一片灰。
///
/// 播放地址不在这里：咪咕自家直链要登录（见 [MiguPlaybackService]），免登录
/// 时走聚合/LX 的 mg 后端。
class MiguApiClient {
  MiguApiClient._();
  static final MiguApiClient instance = MiguApiClient._();

  static const String _channel = '0146921';
  static const String _ua = 'okhttp/3.12.1';

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 10),
      // 自己 decode：search_all.do 偶发以 text/plain 回 JSON。
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
    ),
  );

  Map<String, String> get _headers => {'channel': _channel, 'User-Agent': _ua};

  dynamic _decode(dynamic data) {
    if (data is Map || data is List) return data;
    if (data is String && data.isNotEmpty) {
      try {
        return jsonDecode(data);
      } catch (_) {}
    }
    return null;
  }

  /// 关键字搜歌。
  Future<List<MiguSong>> search(String keyword, {int limit = 30}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    // search_all.do 的 pageSize 封顶 20（传 50/100 都只回 20），要更多只能翻页：
    // 2026-12-15 实测 pageNo=1/2/3 各 20 条、无重复。
    const pageSize = 20;
    final out = <MiguSong>[];
    final seen = <String>{};
    final pages = (limit + pageSize - 1) ~/ pageSize;
    try {
      for (var pageNo = 1; pageNo <= pages; pageNo++) {
        final res = await _dio.get<dynamic>(
          'https://pd.musicapp.migu.cn/MIGUM2.0/v1.0/content/search_all.do',
          queryParameters: {
            'ua': 'Android_migu',
            'version': '5.0.1',
            'pageNo': pageNo,
            'pageSize': pageSize,
            'searchSwitch': '{"song":1}',
            'text': kw,
          },
          options: Options(headers: _headers),
        );
        final json = _decode(res.data);
        if (json is! Map || json['code'] != '000000') {
          if (pageNo == 1) {
            debugPrint('[咪咕] 搜索 code=${json is Map ? json['code'] : '?'}');
          }
          break;
        }
        final result = (json['songResultData'] is Map)
            ? (json['songResultData'] as Map)['result']
            : null;
        final songs = _parseList(result);
        for (final s in songs) {
          if (out.length >= limit) break;
          final key = s.copyrightId.isNotEmpty
              ? s.copyrightId
              : '${s.contentId}|${s.name}';
          if (seen.add(key)) out.add(s);
        }
        if (songs.length < pageSize || out.length >= limit) break;
      }
      return out;
    } catch (e) {
      debugPrint('[咪咕] 搜索异常：$e');
      return out;
    }
  }

  /// 榜单：`querycontentbyId.do?columnId=<id>`，返回 `columnInfo.contents[]`，
  /// 每项 `objectInfo` 是一首歌（字段名和搜索不同，用 fromChartJson 解析）。
  Future<List<MiguSong>> chart(String columnId, {int limit = 50}) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://pd.musicapp.migu.cn/MIGUM2.0/v1.0/content/querycontentbyId.do',
        queryParameters: {
          'columnId': columnId,
          'needSimple': '00',
          'pageSize': limit,
        },
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      if (json is! Map || json['code'] != '000000') return const [];
      final contents = (json['columnInfo'] is Map)
          ? (json['columnInfo'] as Map)['contents']
          : null;
      if (contents is! List) return const [];
      final out = <MiguSong>[];
      for (final c in contents) {
        final oi = (c is Map) ? c['objectInfo'] : null;
        if (oi is Map) {
          final s = MiguSong.fromChartJson(oi.cast<String, dynamic>());
          if (s != null) out.add(s);
        }
      }
      return out;
    } catch (e) {
      debugPrint('[咪咕] 榜单异常：$e');
      return const [];
    }
  }

  /// 官方排行榜目录（咪咕 App 排行榜首页）。
  ///
  /// v2.0 目录（app.u.nf.migu.cn）比 v1.0 多 9 个榜（飙升 / 音乐风向 / 周杰伦 /
  /// K歌 / 抒情 / 伤感 + 内地 / 港台 / 彩铃分贝），实测去重后 18 个；
  /// v2 失败再退回 v1（9 个）。rankId 直接能给 [chart] 用。
  Future<List<({String id, String name, String? pic})>> rankCatalog() async {
    const urls = [
      'https://app.u.nf.migu.cn/bmw/rank/rank-index/v2.0',
      'https://app.c.nf.migu.cn/bmw/rank/rank-index/v1.0',
    ];
    for (final url in urls) {
      try {
        final res = await _dio.get<dynamic>(
          url,
          options: Options(headers: _headers),
        );
        final json = _decode(res.data);
        final out = <({String id, String name, String? pic})>[];
        final seen = <String>{};
        void walk(dynamic o) {
          if (o is List) {
            for (final e in o) {
              walk(e);
            }
          } else if (o is Map) {
            final id = '${o['rankId'] ?? ''}';
            final name = '${o['rankName'] ?? ''}'.trim();
            if (id.isNotEmpty && name.isNotEmpty && seen.add(id)) {
              final img = '${o['imageUrl'] ?? ''}';
              out.add((
                id: id,
                name: name,
                pic: img.startsWith('http') ? img : null,
              ));
            }
            for (final v in o.values) {
              if (v is Map || v is List) walk(v);
            }
          }
        }

        if (json is Map) walk(json['data']);
        if (out.isNotEmpty) return out;
      } catch (e) {
        debugPrint('[咪咕] 榜单目录异常($url)：$e');
      }
    }
    return const [];
  }

  /// 歌手目录的标签：华语 / 欧美 / 日韩 × 男 / 女 / 组合（9 组）。
  /// 返回的 tab 形如 `huayu-nan`，拿去调 [singerIndexList]。
  Future<List<({String group, String tab, String name})>>
  singerIndexTabs() async {
    try {
      final res = await _dio.get<dynamic>(
        'https://app.u.nf.migu.cn/MIGUM3.0/bmw/singer-index/tabs/v2.0',
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      final data = json is Map ? json['data'] : null;
      final contents = (data is Map && data['contents'] is List)
          ? data['contents'] as List
          : const [];
      final out = <({String group, String tab, String name})>[];
      var groupName = '';
      var groupKey = '';
      for (final g in contents) {
        if (g is! Map) continue;
        final items = g['contents'];
        if (items is! List) continue;
        if ('${g['view'] ?? ''}' == 'ZJ-Title') {
          for (final it in items.whereType<Map>()) {
            final k = '${it['txt2'] ?? ''}'.trim();
            final n = '${it['txt'] ?? ''}'.trim();
            if (k.isNotEmpty) {
              groupKey = k;
              groupName = n;
            }
          }
        } else {
          for (final it in items.whereType<Map>()) {
            final action = '${it['action'] ?? ''}'.trim();
            final n = '${it['txt'] ?? ''}'.trim();
            if (groupKey.isEmpty || action.isEmpty || n.isEmpty) continue;
            out.add((group: groupName, tab: '$groupKey-$action', name: n));
          }
        }
      }
      return out;
    } catch (e) {
      debugPrint('[咪咕] 歌手标签异常：$e');
      return const [];
    }
  }

  /// 某个 tab 下的歌手（一次给全，华语男实测 1398 个）。
  /// 每项：resId = 歌手 id、txt = 名字、img = 头像。
  Future<List<({String id, String name, String? pic})>> singerIndexList(
    String tab,
  ) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://app.u.nf.migu.cn/MIGUM3.0/bmw/singer-index/list/v1.0',
        queryParameters: {'tab': tab, 'templateVersion': 3},
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      final data = json is Map ? json['data'] : null;
      final contents = (data is Map && data['contents'] is List)
          ? data['contents'] as List
          : const [];
      final out = <({String id, String name, String? pic})>[];
      for (final c in contents.whereType<Map>()) {
        final id = '${c['resId'] ?? ''}'.trim();
        final name = '${c['txt'] ?? ''}'.trim();
        final img = '${c['img'] ?? ''}'.trim();
        if (id.isEmpty || name.isEmpty) continue;
        out.add((id: id, name: name, pic: img.startsWith('http') ? img : null));
      }
      return out;
    } catch (e) {
      debugPrint('[咪咕] 歌手列表异常：$e');
      return const [];
    }
  }

  /// 歌单分类。组名（热门 / 风格 / 语种 / 场景 / 主题 / 心情）→ 标签。
  Future<Map<String, List<({String id, String name})>>> playlistTags() async {
    try {
      final res = await _dio.get<dynamic>(
        'https://app.c.nf.migu.cn/MIGUM3.0/v1.0/template/musiclistplaza-taglist/v1.0',
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      final groups = json is Map ? json['data'] : null;
      if (groups is! List) return const {};
      final out = <String, List<({String id, String name})>>{};
      for (final group in groups) {
        if (group is! Map) continue;
        final header = group['header'];
        final title = header is Map ? '${header['title'] ?? ''}'.trim() : '';
        final content = group['content'];
        if (title.isEmpty || content is! List) continue;
        final tags = <({String id, String name})>[];
        for (final item in content) {
          final texts = item is Map ? item['texts'] : null;
          if (texts is! List || texts.length < 2) continue;
          final name = '${texts[0]}'.trim();
          final id = '${texts[1]}'.trim();
          if (name.isEmpty || !RegExp(r'^\d+$').hasMatch(id)) continue;
          tags.add((id: id, name: name));
        }
        if (tags.isNotEmpty) out[title] = tags;
      }
      return out;
    } catch (e) {
      debugPrint('[咪咕] 歌单分类异常：$e');
      return const {};
    }
  }

  /// 某个标签下的歌单。默认「流行」。
  Future<List<({String id, String name, String? pic})>> plazaPlaylists({
    String tagId = '1000001672',
    int page = 1,
  }) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://app.c.nf.migu.cn/MIGUM3.0/v1.0/template/musiclistplaza-listbytag',
        queryParameters: {
          'tagId': tagId,
          'pageNumber': page,
          'templateVersion': 2,
        },
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      final out = <({String id, String name, String? pic})>[];
      final seen = <String>{};
      void walk(dynamic o) {
        if (o is List) {
          for (final e in o) {
            walk(e);
          }
        } else if (o is Map) {
          final m = RegExp(
            r'song-list-info\?id=(\d+)',
          ).firstMatch('${o['actionUrl'] ?? ''}');
          final name = '${o['title'] ?? o['txt'] ?? ''}'.trim();
          if (m != null && name.isNotEmpty && seen.add(m.group(1)!)) {
            final img = '${o['imageUrl'] ?? ''}';
            out.add((
              id: m.group(1)!,
              name: name,
              pic: img.startsWith('http') ? img : null,
            ));
          }
          for (final v in o.values) {
            if (v is Map || v is List) walk(v);
          }
        }
      }

      if (json is Map) walk(json['data']);
      return out;
    } catch (e) {
      debugPrint('[咪咕] 歌单广场异常：$e');
      return const [];
    }
  }

  /// 歌单里的歌。按页取到 [limit]，条目和榜单同构。
  Future<List<MiguSong>> playlistSongs(String id, {int limit = 300}) async {
    try {
      final out = <MiguSong>[];
      const page = 50;
      for (var pageNo = 1; out.length < limit; pageNo++) {
        final res = await _dio.get<dynamic>(
          'https://app.c.nf.migu.cn/MIGUM2.0/v1.0/user/queryMusicListSongs.do',
          queryParameters: {
            'musicListId': id,
            'pageNo': pageNo,
            'pageSize': page,
          },
          options: Options(headers: _headers),
        );
        final json = _decode(res.data);
        final list = json is Map ? json['list'] : null;
        if (list is! List || list.isEmpty) break;
        out.addAll([
          for (final e in list)
            if (e is Map) ?MiguSong.fromChartJson(e.cast<String, dynamic>()),
        ]);
        final total = int.tryParse('${json is Map ? json['totalCount'] : ''}');
        if (list.length < page || (total != null && out.length >= total)) {
          break;
        }
      }
      return out.length <= limit ? out : out.sublist(0, limit);
    } catch (e) {
      debugPrint('[咪咕] 歌单歌异常：$e');
      return const [];
    }
  }

  /// 按名字找歌手，取第一条的 id。
  Future<({String id, String name})?> findSinger(String name) async {
    final kw = name.trim();
    if (kw.isEmpty) return null;
    try {
      final res = await _dio.get<dynamic>(
        'https://pd.musicapp.migu.cn/MIGUM2.0/v1.0/content/search_all.do',
        queryParameters: {
          'ua': 'Android_migu',
          'version': '5.0.1',
          'pageNo': 1,
          'pageSize': 5,
          'searchSwitch': '{"singer":1}',
          'text': kw,
        },
        options: Options(headers: _headers),
      );
      final json = _decode(res.data);
      final result = (json is Map && json['singerResultData'] is Map)
          ? (json['singerResultData'] as Map)['result']
          : null;
      if (result is! List) return null;
      for (final item in result) {
        if (item is! Map) continue;
        final id = '${item['id'] ?? ''}'.trim();
        final hit = '${item['name'] ?? ''}'.trim();
        if (id.isEmpty || hit.isEmpty) continue;
        if (hit == kw || hit.startsWith(kw)) return (id: id, name: hit);
      }
      return null;
    } catch (e) {
      debugPrint('[咪咕] 找歌手异常：$e');
      return null;
    }
  }

  /// 歌手的歌。songNum 是总数，一页 50，最多取 [limit] 首。
  Future<List<MiguSong>> artistSongs(String singerId, {int limit = 400}) async {
    try {
      final out = <MiguSong>[];
      const page = 50;
      var total = limit;
      for (var pageNo = 1; out.length < limit && out.length < total; pageNo++) {
        final res = await _dio.get<dynamic>(
          'https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/singer_songs.do',
          queryParameters: {
            'singerId': singerId,
            'pageNo': pageNo,
            'pageSize': page,
            'resourceType': 2,
          },
          options: Options(headers: _headers),
        );
        final json = _decode(res.data);
        if (json is! Map || json['code'] != '000000') break;
        total = int.tryParse('${json['songNum'] ?? ''}') ?? total;
        final list = json['songlist'];
        if (list is! List || list.isEmpty) break;
        out.addAll([
          for (final e in list)
            if (e is Map) ?MiguSong.fromChartJson(e.cast<String, dynamic>()),
        ]);
        if (list.length < page) break;
      }
      return out.length <= limit ? out : out.sublist(0, limit);
    } catch (e) {
      debugPrint('[咪咕] 歌手歌曲异常：$e');
      return const [];
    }
  }

  /// 歌词：直接拉搜索结果里带的 .lrc 直链。
  Future<String?> lyric(String lyricUrl) async {
    final u = lyricUrl.trim();
    if (!u.startsWith('http')) return null;
    try {
      final res = await _dio.get<dynamic>(
        u,
        options: Options(headers: {'User-Agent': _ua}),
      );
      final text = res.data is String ? res.data as String : '${res.data}';
      final lrc = text.trim();
      // 简单校验：像 LRC（含时间标签）才认，避免把一页 HTML/错误当歌词。
      if (lrc.isEmpty || !lrc.contains(RegExp(r'\[\d{1,2}:\d{2}'))) return null;
      return lrc;
    } catch (e) {
      debugPrint('[咪咕] 歌词异常：$e');
      return null;
    }
  }

  // ---------------------------------------------------------------------
  // 登录后的用户数据（凭 pacmtoken，见 [MiguAuth.pacmToken]）
  //
  // 2026-11-11 真号实测（照 Domdkw/miguMusic-api-enhanced）：都在 app.c.nf.migu.cn，
  // Cookie 带 pacmtoken 就行，响应会 Set-Cookie 换发新的 pacmtoken，必须收下。
  // 成功 code 是 "000000"；"290001 请先登录" = 凭证失效。
  // ---------------------------------------------------------------------

  static const String _webUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  Future<Map<String, dynamic>> _pacmGet(
    String url, {
    Map<String, dynamic>? query,
  }) async {
    final auth = MiguAuth.instance;
    await auth.ensureLoaded();
    final token = auth.pacmToken;
    if (token.isEmpty) throw MiguApiException('咪咕未登录');
    final Response<dynamic> res;
    try {
      res = await _dio.get<dynamic>(
        url,
        queryParameters: query,
        options: Options(
          headers: {'User-Agent': _webUa, 'Cookie': 'pacmtoken=$token'},
        ),
      );
    } on DioException catch (e) {
      throw MiguApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    await auth.absorbRenewal(res.headers.map['set-cookie']);
    final json = _decode(res.data);
    if (json is! Map) throw MiguApiException('响应格式异常');
    final code = '${json['code'] ?? ''}';
    if (code == '290001') {
      await auth.markSessionExpired();
      MiguSource.instance.reset();
      MusicSourceRegistry.instance.notifyContentChanged();
      throw MiguApiException('咪咕登录已失效，请重新扫码');
    }
    if (code.isNotEmpty && code != '000000') {
      throw MiguApiException('${json['info'] ?? code}');
    }
    return json.cast<String, dynamic>();
  }

  List<MiguSong> _parseResourceList(dynamic list) => [
    if (list is List)
      for (final e in list)
        if (e is Map) ?MiguSong.fromResourceJson(e.cast<String, dynamic>()),
  ];

  /// 「喜欢的音乐」的歌单 id：用户主页 `userPrivateItems` 里那一项的
  /// `actionUrl` 形如 `mgmusic://music/mine/favorite?type=0&musicListId=236988107`。
  Future<String?> _likedPlaylistId() async {
    final json = await _pacmGet(
      'https://app.c.nf.migu.cn/pc/user/home-page/v2.0',
    );
    final data = json['data'];
    final items = data is Map ? data['userPrivateItems'] : null;
    if (items is List) {
      for (final item in items) {
        if (item is! Map) continue;
        final action = (item['actionUrl'] ?? '').toString();
        if (!action.contains('mine/favorite')) continue;
        final id = Uri.tryParse(action)?.queryParameters['musicListId'] ?? '';
        if (id.isNotEmpty) return id;
      }
    }
    return null;
  }

  /// 「我喜欢」的歌（分页取全，最多 [limit] 首）。
  Future<List<MiguSong>> likedSongs({int limit = 500}) async {
    final id = await _likedPlaylistId();
    if (id == null) throw MiguApiException('没找到「喜欢的音乐」歌单');
    final out = <MiguSong>[];
    const size = 50;
    for (var page = 1; out.length < limit && page <= 40; page++) {
      final json = await _pacmGet(
        'https://app.c.nf.migu.cn/resource/h5/my/playlist/song/v1.0',
        query: {'pageNo': page, 'pageSize': size, 'playlistId': id},
      );
      final data = json['data'];
      final batch = _parseResourceList(data is Map ? data['songList'] : null);
      out.addAll(batch);
      final total = int.tryParse('${data is Map ? data['totalCount'] : ''}');
      final rawCount = data is Map && data['songList'] is List
          ? (data['songList'] as List).length
          : 0;
      if (rawCount < size || (total != null && page * size >= total)) break;
    }
    return out.length <= limit ? out : out.sublist(0, limit);
  }

  /// 今日推荐（按账号个性化，约 60 首）。
  Future<List<MiguSong>> todayRecommend() async {
    final json = await _pacmGet(
      'https://app.c.nf.migu.cn/pc/v1.0/template/todayRecommendList/release',
      query: {'actionId': 1, 'index': 1, 'templateVersion': 5},
    );
    final data = json['data'];
    final rec = data is Map ? data['recommendData'] : null;
    return _parseResourceList(rec is Map ? rec['data'] : null);
  }

  /// 最近在听（咪咕云端记录，App 和网页播放过的都算）。
  Future<List<MiguSong>> recentPlayed() async {
    final json = await _pacmGet(
      'https://app.c.nf.migu.cn/user/api/my-page-music/v1.0',
    );
    final data = json['data'];
    final info = data is Map ? data['recentPlayInfo'] : null;
    return _parseResourceList(info is Map ? info['recentPlayList'] : null);
  }

  List<MiguSong> _parseList(dynamic list) {
    if (list is! List) return const [];
    final out = <MiguSong>[];
    for (final item in list) {
      if (item is Map) {
        final s = MiguSong.fromJson(item.cast<String, dynamic>());
        if (s != null) out.add(s);
      }
    }
    return out;
  }
}
