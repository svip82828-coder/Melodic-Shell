import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../utils/log_counter.dart';
import 'qq_auth.dart';
import 'qq_models.dart';

/// QQ 直接取址「无可播地址」的折叠日志（预取时每首一条太吵）。
final LogCounter _qqNoUrlLog = LogCounter('QQ');

class QQApiException implements Exception {
  QQApiException(this.message, {this.code});

  final String message;
  final int? code;

  @override
  String toString() =>
      'QQApiException($message${code == null ? '' : ', code=$code'})';
}

/// QQ 音乐接口。
///
/// 和网易云最大的不同：**这边根本没有加密**。网易云要 AES-128-CBC 两轮加
/// RSA 裸幂运算，QQ 就是往 `musicu.fcg` 发一段普通 JSON，`comm` 块里写上
/// 客户端版本就行。签名（`g_tk`）只有账号级的写操作才要，浏览、搜索、
/// 取播放地址都不需要登录。
///
/// 参考 Beans-Music 的 QQMusicAPI.swift。
class QQApiClient {
  QQApiClient._();

  static final QQApiClient instance = QQApiClient._();

  static const String _musicu = 'https://u.y.qq.com/cgi-bin/musicu.fcg';

  /// 取播放地址要带一个设备 guid。QQ 只校验格式（纯数字），不校验来源，
  /// 所以进程内随机生成一个用到底即可。
  static final String _guid = (Random().nextInt(900000000) + 100000000)
      .toString();

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) '
            'Gecko/20100101 Firefox/80.0',
        'Referer': 'https://y.qq.com/',
      },
    ),
  );

  /// 往 musicu.fcg 发一段 JSON。
  ///
  /// 走 GET + `data=<json>`：这个接口 GET/POST 都收，GET 少一次预检，
  /// 且和 Beans 那边取 vkey 的方式一致。
  Future<Map<String, dynamic>> _musicuCall(
    Map<String, Object?> payload, {
    bool post = false,
  }) async {
    final Response<String> response;
    try {
      if (post) {
        // 写接口（加歌单/收藏）走 POST，payload 作为 JSON body ——
        // QQMusicApi 的写模块都是 POST，GET 传 data 在写接口上过不去。
        response = await _dio.post<String>(
          _musicu,
          data: jsonEncode(payload),
          options: Options(
            headers: {
              'Cookie': QQAuth.instance.cookieHeader,
              'Content-Type': 'application/json',
            },
          ),
        );
      } else {
        response = await _dio.get<String>(
          _musicu,
          queryParameters: {'format': 'json', 'data': jsonEncode(payload)},
          // 带上登录态：没登录时 QQAuth 给的是一份游客 Cookie。
          options: Options(headers: {'Cookie': QQAuth.instance.cookieHeader}),
        );
      }
    } on DioException catch (e) {
      throw QQApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    if (response.statusCode != 200) {
      throw QQApiException(
        'HTTP ${response.statusCode}',
        code: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.data ?? '{}');
    if (decoded is! Map<String, dynamic>) {
      throw QQApiException('响应格式异常');
    }
    return decoded;
  }

  Future<Map<String, dynamic>> _getJson(String url, {String? referer}) async {
    final Response<String> response;
    try {
      response = await _dio.get<String>(
        url,
        options: Options(
          headers: {
            'Cookie': QQAuth.instance.cookieHeader,
            // `?:` 是空安全的 map 元素：referer 为 null 时这一项直接不出现。
            'Referer': ?referer,
          },
        ),
      );
    } on DioException catch (e) {
      throw QQApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    if (response.statusCode != 200) {
      throw QQApiException(
        'HTTP ${response.statusCode}',
        code: response.statusCode,
      );
    }
    // 部分接口会用 jsonpCallback(...) 包一层，这里剥掉。
    var body = (response.data ?? '').trim();
    final start = body.indexOf('{');
    final end = body.lastIndexOf('}');
    if (start > 0 && end > start) body = body.substring(start, end + 1);
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) throw QQApiException('响应格式异常');
    return decoded;
  }

  /// 按点分路径取值，中途缺一层就返回 null。
  static Object? _at(Map<String, dynamic> root, List<String> path) {
    Object? node = root;
    for (final key in path) {
      if (node is Map && node.containsKey(key)) {
        node = node[key];
      } else {
        return null;
      }
    }
    return node;
  }

  // ---------------------------------------------------------------------
  // 搜索
  // ---------------------------------------------------------------------

  /// 老搜索接口一旦回 HTTP 5xx，这一会话里就不要再碰它。
  ///
  /// 队列预取会给每首歌都搜一次。老接口整段挂掉时，每首歌都先白等一次 500
  /// 再换 musicu，日志里就是几十行「老接口搜索失败」。记一次，后面直接走 musicu。
  bool _legacySearchDown = false;

  /// 搜索歌曲。
  ///
  /// 主通道是 `soso/fcgi-bin/search_cp` 这条纯 GET 的老接口 —— 和榜单、歌单
  /// 详情一样，它比 musicu 上对应的模块稳得多（musicu 的搜索对游客回 code
  /// 2001，等于必须有登录态）。musicu 那条留作兜底。
  Future<List<QQSong>> searchSongs(String keyword, {int limit = 30}) async {
    final query = keyword.trim();
    if (query.isEmpty) return const [];
    // 多拉 10 条：下面会丢掉「封面拿不到」的歌（UGC 歌没专辑图、歌手头像也 404），
    // 丢掉之后还能凑够 limit 条（2026-12-15 用户要求：拿不到封面的丢掉）。
    final fetch = limit + 10;
    var raw = const <QQSong>[];
    if (!_legacySearchDown) {
      try {
        raw = await _searchViaClient(query, limit: fetch);
        if (raw.isEmpty) debugPrint('[QQ] 老接口搜索为空，换 musicu 再试');
      } on QQApiException catch (e) {
        if (e.code != null && e.code! >= 500) {
          _legacySearchDown = true;
          debugPrint('[QQ] 老接口 ${e.message}，本会话改走 musicu');
        } else {
          debugPrint('[QQ] 老接口搜索失败：${e.message}，换 musicu 再试');
        }
      }
    }
    if (raw.isEmpty) {
      raw = await _searchViaMusicu(query, limit: fetch);
    }
    final kept = await _dropCoverless(raw);
    return kept.length > limit ? kept.sublist(0, limit) : kept;
  }

  /// 丢掉封面拿不到的歌：没有封面地址的，以及无专辑图只能退歌手头像、
  /// 但头像本身 404 的（搜「晴天」QQ 50 条里有 2 条 UGC 歌手是这样）。
  /// 头像 URL 只对没专辑图的歌做 HEAD 检查，最多 10 个并发，失败按「留着」算。
  Future<List<QQSong>> _dropCoverless(List<QQSong> songs) async {
    if (songs.isEmpty) return songs;
    final needCheck = <String>{};
    for (final s in songs) {
      final url = s.coverUrl;
      if (url == null || url.isEmpty) continue;
      if ((s.albumMid ?? '').isEmpty) needCheck.add(url);
    }
    final ok = <String, bool>{};
    if (needCheck.isNotEmpty) {
      final urls = needCheck.toList();
      final results = await Future.wait([for (final u in urls) _coverUrlOk(u)]);
      for (var i = 0; i < urls.length; i++) {
        ok[urls[i]] = results[i];
      }
    }
    return [
      for (final s in songs)
        if ((s.coverUrl ?? '').isNotEmpty &&
            ((s.albumMid ?? '').isNotEmpty || (ok[s.coverUrl] ?? true)))
          s,
    ];
  }

  /// HEAD 一下图片地址是不是 200；网络异常返回 true（宁可留着也别误删）。
  Future<bool> _coverUrlOk(String url) async {
    try {
      final res = await _dio.head<String>(
        url,
        options: Options(
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
          headers: {'Referer': 'https://y.qq.com/'},
        ),
      );
      final code = res.statusCode ?? 0;
      if (code == 0) return true;
      return code == 200;
    } catch (_) {
      return true;
    }
  }

  Future<List<QQSong>> _searchViaClient(
    String keyword, {
    required int limit,
  }) async {
    // 2026-12：`search_for_qq_cp`（连同 c6 / szc 两个域名）整段回 HTTP 500，
    // 表现就是 QQ 栏永远空白 —— 主通道挂了之后兜底的 musicu 对游客回
    // code 2001（要登录），两条路一起死。同一个 fcgi 目录下 `search_cp`
    // 仍然正常，换成它。
    //
    // `new_json=1` 让 singer 从单个对象变成数组，歌手名和 mid 都能拿到；
    // 其余字段仍是老名字（songname / songmid / albummid），模型两套都认。
    // 2026-12-15：`n` 封顶 30（传 50 也只回 30；total 600），要更多只能按 p 翻页。
    // 实测第 1/2 页之间有 1 个重复，按 mid 去重。
    const pageSize = 30;
    final out = <QQSong>[];
    final seen = <String>{};
    final pages = (limit + pageSize - 1) ~/ pageSize;
    for (var page = 1; page <= pages; page++) {
      final Map<String, dynamic> json;
      try {
        json = await _getJson(
          'https://c.y.qq.com/soso/fcgi-bin/search_cp'
          '?format=json&new_json=1'
          '&w=${Uri.encodeQueryComponent(keyword)}'
          '&n=$pageSize&p=$page&t=0'
          '&ct=24&qqmusic_ver=1298&remoteplace=txt.yqq.center'
          '&aggr=1&cr=1&catZhida=1&lossless=0&flag_qc=0'
          '&g_tk=5381&loginUin=0&hostUin=0'
          '&inCharset=utf8&outCharset=utf-8&notice=0'
          '&platform=yqq.json&needNewCode=0',
          referer: 'https://y.qq.com/portal/search.html',
        );
      } on QQApiException {
        if (page == 1) rethrow;
        break;
      }
      final list = _at(json, ['data', 'song', 'list']) as List?;
      final songs = _toSongs(list);
      for (final s in songs) {
        if (out.length >= limit) break;
        final key = s.mid.isNotEmpty ? s.mid : '${s.songId}';
        if (seen.add(key)) out.add(s);
      }
      if (songs.length < pageSize || out.length >= limit) break;
    }
    return out;
  }

  Future<List<QQSong>> _searchViaMusicu(
    String keyword, {
    required int limit,
  }) async {
    final json = await _musicuCall({
      'comm': {'ct': 19, 'cv': 1859, 'uin': '0', 'format': 'json'},
      'req_1': {
        'module': 'music.search.SearchCgiService',
        'method': 'DoSearchForQQMusicDesktop',
        'param': {
          'query': keyword,
          'num_per_page': limit,
          'page_num': 1,
          'search_type': 0,
          'grp': 1,
        },
      },
    });
    final list = _at(json, ['req_1', 'data', 'body', 'song', 'list']) as List?;
    return _toSongs(list);
  }

  // ---------------------------------------------------------------------
  // 歌手
  // ---------------------------------------------------------------------

  /// 搜索歌手（search_type:1）。返回歌手 mid / 名字 / 头像直链。
  Future<List<({String mid, String name, String? avatar})>> searchArtists(
    String keyword, {
    int limit = 10,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) return const [];
    try {
      final json = await _musicuCall({
        'comm': {'ct': 19, 'cv': 1859, 'uin': '0', 'format': 'json'},
        'req_1': {
          'module': 'music.search.SearchCgiService',
          'method': 'DoSearchForQQMusicDesktop',
          'param': {
            'query': query,
            'num_per_page': limit,
            'page_num': 1,
            'search_type': 1,
            'grp': 1,
          },
        },
      });
      final list =
          _at(json, ['req_1', 'data', 'body', 'singer', 'list']) as List?;
      final out = <({String mid, String name, String? avatar})>[];
      for (final raw in list?.whereType<Map>() ?? const <Map>[]) {
        final mid = (raw['singerMID'] ?? raw['mid'])?.toString() ?? '';
        final name = (raw['singerName'] ?? raw['name'])?.toString() ?? '';
        if (mid.isEmpty || name.isEmpty) continue;
        out.add((
          mid: mid,
          name: name,
          avatar: _normalizeImage(raw['singerPic'] ?? raw['pic']),
        ));
      }
      return out;
    } on QQApiException catch (e) {
      debugPrint('[QQ] 搜索歌手失败：${e.message}');
      return const [];
    }
  }

  /// 从搜索的歌里抠出该歌手的 mid。搜索歌手接口（search_type:1）返回乱数据
  /// （搜「周杰伦」出「刘若英」），不可靠，改走搜歌：从歌曲的 singer 字段里
  /// 找名字精确匹配的那条，取它的 mid。
  Future<String?> findSingerMid(String name) async {
    try {
      final songs = await searchSongs(name, limit: 5);
      for (final s in songs) {
        for (final singer in s.singers) {
          if (singer.name == name) return singer.mid;
        }
      }
      return null;
    } on QQApiException catch (_) {
      return null;
    }
  }

  /// QQ 歌手目录（匿名、分页 80 条/页）。
  ///
  /// 走 `Music.SingerListServer/get_singer_list`（Rain120/qq-music-api 同款，
  /// 2026-12-15 实测可用）。之前以为没有这个接口，歌手页只能写死 20 个名字。
  /// 参数取值来自返回里的 `tags`：
  /// - area: -100 全部 / 200 内地 / 2 港台 / 5 欧美 / 4 日本 / 3 韩国 / 6 其他
  /// - sex: -100 全部 / 0 男 / 1 女 / 2 组合
  /// - genre: -100 全部 / 1..25
  /// - index: -100 热门 / 1..26 A-Z / 27 #
  Future<
    ({
      List<({String mid, String name, String? avatar})> singers,
      int total,
      Map<String, List<({int id, String name})>> tags,
    })
  >
  singerList({
    int area = -100,
    int sex = -100,
    int genre = -100,
    int index = -100,
    int page = 1,
  }) async {
    ({
      List<({String mid, String name, String? avatar})> singers,
      int total,
      Map<String, List<({int id, String name})>> tags,
    })
    empty() => (singers: const [], total: 0, tags: const {});

    try {
      final json = await _musicuCall({
        'comm': {'ct': 24, 'cv': 0},
        'singerList': {
          'module': 'Music.SingerListServer',
          'method': 'get_singer_list',
          'param': {
            'area': area,
            'sex': sex,
            'genre': genre,
            'index': index,
            'sin': (page - 1) * 80,
            'cur_page': page,
          },
        },
      });
      final data = _at(json, ['singerList', 'data']);
      if (data is! Map) {
        return empty();
      }
      final singers = <({String mid, String name, String? avatar})>[];
      for (final raw
          in (data['singerlist'] as List?)?.whereType<Map>() ?? const <Map>[]) {
        final mid = '${raw['singer_mid'] ?? ''}'.trim();
        final name = '${raw['singer_name'] ?? ''}'.trim();
        if (mid.isEmpty || name.isEmpty) continue;
        singers.add((
          mid: mid,
          name: name,
          avatar: _normalizeImage(raw['singer_pic']),
        ));
      }
      final total = data['total'] is num
          ? (data['total'] as num).toInt()
          : singers.length;
      final tags = <String, List<({int id, String name})>>{};
      final rawTags = data['tags'];
      if (rawTags is Map) {
        for (final e in rawTags.entries) {
          final list = e.value;
          if (list is! List) continue;
          final out = <({int id, String name})>[];
          for (final t in list.whereType<Map>()) {
            final id = t['id'];
            final name = '${t['name'] ?? ''}'.trim();
            if (id is num && name.isNotEmpty) {
              out.add((id: id.toInt(), name: name));
            }
          }
          if (out.isNotEmpty) tags['${e.key}'] = out;
        }
      }
      return (singers: singers, total: total, tags: tags);
    } on QQApiException catch (e) {
      debugPrint('[QQ] 歌手目录失败：${e.message}');
      return empty();
    } catch (e) {
      debugPrint('[QQ] 歌手目录异常：$e');
      return empty();
    }
  }

  /// 歌手详情 + 热门歌曲。
  ///
  /// param 是 `singermid`（全小写）——实测 `singerMid` 会回 code=400 空数据。
  /// 返回的 `data.songlist` 是扁平结构，直接走 [_toSongs]。
  Future<({String name, List<QQSong> songs})> singerDetail(
    String singermid, {
    int limit = 30,
  }) async {
    try {
      final json = await _musicuCall({
        'comm': {
          'ct': 24,
          'cv': 4747474,
          'platform': 'yqq.json',
          'uin': '0',
          'format': 'json',
        },
        'req_0': {
          'module': 'music.web_singer_info_svr',
          'method': 'get_singer_detail_info',
          'param': {'singermid': singermid, 'num': limit, 'order': 'listen'},
        },
      });
      final data = json['req_0'];
      if (data is! Map) return (name: '', songs: const <QQSong>[]);
      final info = data['data'] as Map?;
      final name = (info?['singer_info'] as Map?)?['name']?.toString() ?? '';
      return (name: name, songs: _toSongs(info?['songlist'] as List?));
    } on QQApiException catch (e) {
      debugPrint('[QQ] 歌手详情失败：${e.message}');
      return (name: '', songs: const <QQSong>[]);
    }
  }

  /// 歌手的歌（分页）。返回的 `songList` 每项包一层 `songInfo`，[_toSongs] 会剥。
  Future<List<QQSong>> singerSongs(
    String singermid, {
    int limit = 50,
    int offset = 0,
  }) async {
    try {
      final json = await _musicuCall({
        'comm': {
          'ct': 24,
          'cv': 4747474,
          'platform': 'yqq.json',
          'uin': '0',
          'format': 'json',
        },
        'req_0': {
          'module': 'musichall.song_list_server',
          'method': 'GetSingerSongList',
          'param': {'singermid': singermid, 'begin': offset, 'num': limit},
        },
      });
      final data = json['req_0'];
      if (data is! Map) return const [];
      final list = (data['data'] as Map?)?['songList'] as List?;
      return _toSongs(list);
    } on QQApiException catch (e) {
      debugPrint('[QQ] 歌手歌曲失败：${e.message}');
      return const [];
    }
  }

  // ---------------------------------------------------------------------
  // 歌单
  // ---------------------------------------------------------------------

  /// 歌单分类（热门 / 语种 / 流派 / 主题 / 心情 / 场景 六组）。
  ///
  /// 走 c.y.qq.com 的 fcg_get_diss_tag_conf.fcg，免登录、返回结构稳定。
  /// 每个分类自带 categoryId，取歌单时要用它。实测 6 组共 60+ 个分类。
  Future<Map<String, List<({String id, String name})>>> playlistTags() async {
    final json = await _getJson(
      'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_tag_conf.fcg'
      '?format=json&inCharset=utf8&outCharset=utf-8',
      referer: 'https://y.qq.com/',
    );
    final data = json['data'];
    final cats = (data is Map ? data['categories'] : null) as List?;
    final out = <String, List<({String id, String name})>>{};
    for (final g in cats?.whereType<Map>() ?? const <Map>[]) {
      final group = '${g['categoryGroupName'] ?? ''}'.trim();
      final items = g['items'] as List?;
      if (group.isEmpty || items == null) continue;
      final tags = <({String id, String name})>[];
      for (final it in items.whereType<Map>()) {
        final id = '${it['categoryId'] ?? ''}'.trim();
        final name = '${it['categoryName'] ?? ''}'.trim();
        if (id.isEmpty || name.isEmpty) continue;
        tags.add((id: id, name: name));
      }
      if (tags.isNotEmpty) out[group] = tags;
    }
    return out;
  }

  /// 按分类取歌单。categoryId 来自 [playlistTags]。
  ///
  /// 用 fcg_get_diss_by_tag.fcg（旧的 fcg_get_category_page.fcg 实测回空）。
  /// sortId：1 默认 / 2 最新 / 3 最热 / 4 评分，这里用 2。
  Future<List<QQPlaylist>> categoryPlaylists({
    required String categoryId,
    int limit = 60,
  }) async {
    final json = await _getJson(
      'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg'
      '?picmid=1&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8'
      '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0'
      '&categoryId=$categoryId&sortId=2&sin=0&ein=${limit - 1}',
      referer: 'https://y.qq.com/',
    );
    final data = json['data'];
    final list = (data is Map ? data['list'] : null) as List?;
    final result = <QQPlaylist>[];
    for (final it in list?.whereType<Map>() ?? const <Map>[]) {
      final id = int.tryParse('${it['dissid'] ?? ''}');
      final name = '${it['dissname'] ?? ''}'.trim();
      if (id == null || name.isEmpty) continue;
      result.add(
        QQPlaylist(
          id: id,
          name: name,
          coverUrl: _normalizeImage(it['imgurl']),
          trackCount: 0,
        ),
      );
      if (result.length >= limit) break;
    }
    return result;
  }

  /// 推荐歌单。不需要登录。
  Future<List<QQPlaylist>> recommendPlaylists({int limit = 12}) async {
    // PlaylistSquare/GetRecommendFeed：匿名可用、真分页。旧模块
    // music.srfDissInfo.RecommendPlaylist/GetRecommendPlaylist 实测返回空。
    final json = await _musicuCall({
      'comm': {
        'ct': 24,
        'cv': 4747474,
        'platform': 'yqq.json',
        'uin': '0',
        'format': 'json',
      },
      'req_0': {
        'module': 'music.playlist.PlaylistSquare',
        'method': 'GetRecommendFeed',
        'param': {'From': 0, 'Size': limit},
      },
    });
    final data = json['req_0'];
    if (data is! Map) return const [];
    final list = (data['data'] as Map?)?['List'] as List?;
    final result = <QQPlaylist>[];
    for (final item in list?.whereType<Map>() ?? const <Map>[]) {
      final b = (item['Playlist'] as Map?)?['basic'] as Map?;
      final tid = _asInt(b?['tid']);
      final title = (b?['title'] ?? '').toString();
      if (tid == null || title.isEmpty) continue;
      final cover = b?['cover'] as Map?;
      result.add(
        QQPlaylist(
          id: tid,
          name: title,
          coverUrl: _normalizeImage(
            cover?['medium_url'] ?? cover?['small_url'] ?? cover?['big_url'],
          ),
          trackCount: _asInt(b?['song_cnt']) ?? 0,
        ),
      );
      if (result.length >= limit) break;
    }
    debugPrint('[QQ] 推荐歌单 ${result.length} 张');
    return result;
  }

  /// 歌单内的歌。
  ///
  /// 走 `fcg_ucc_getcdinfo_byids_cp` 这条老接口：纯 GET、免登录、字段稳定。
  /// musicu 上那个 GetPlaylistDetail 试过，返回是空的。
  /// 登录用户自己的歌单（含「我喜欢」）。未登录返回空。
  ///
  /// 走两条路，主路失败自动退到老接口 —— 这两个端点我都没法在本地验证
  /// （要登录态），与其赌一个，不如都接上，日志会说清是哪条通的。
  ///
  /// 「我喜欢」在 QQ 这边是一张 `dirid == 201` 的特殊歌单，[favoriteTid]
  /// 就是从这里认出来的。
  Future<List<QQPlaylist>> userPlaylists() async {
    final uin = QQAuth.instance.uin;
    if (uin.isEmpty || uin == '0') return const [];
    final viaMusicu = await _userPlaylistsViaMusicu(uin);
    if (viaMusicu.isNotEmpty) {
      debugPrint('[QQ] 用户歌单 ${viaMusicu.length} 张（musicu）');
      return viaMusicu;
    }
    final viaDiss = await _userPlaylistsViaDiss(uin);
    debugPrint('[QQ] 用户歌单 ${viaDiss.length} 张（fcg_user_created_diss）');
    return viaDiss;
  }

  /// 往歌单加歌。**QQ 加歌只认数字 songId + songType，不认 mid**。
  ///
  /// 接口照 `luren-dc/QQMusicApi` 的 `songlist.add_songs`：
  /// module `music.musicasset.PlaylistDetailWrite` / method `AddSonglist`，
  /// param `{dirId, tid, bFmtUtf8, v_songInfo:[{songId, songType}]}`。
  /// **写接口要登录态**：comm 里带 uin/authst/tmeLoginType/g_tk（[QQAuth]）。
  ///
  /// ⚠️ 这条链现有 QQ 读接口是 web musicu、comm 简单；写接口的鉴权是否只靠这四项
  /// 够（QQ 风控严、开源 python 版还叠了 qimei 设备指纹）**尚未实机验证**，
  /// 失败时把 retCode 抛出来定位。retCode 0 成功；80092=已存在，也算成功。
  Future<void> addSongsToPlaylist({
    required int dirId,
    required int tid,
    required List<({int songId, int songType})> songs,
  }) async {
    final auth = QQAuth.instance;
    if (!auth.isLoggedIn.value) throw QQApiException('请先登录QQ音乐');
    if (songs.isEmpty) return;
    final json = await _musicuCall({
      'comm': {
        'ct': 24,
        'cv': 0,
        'format': 'json',
        'uin': int.tryParse(auth.uin) ?? 0,
        'authst': auth.authst,
        'tmeLoginType': auth.tmeLoginType,
        'g_tk': auth.gtk,
      },
      'req_1': {
        'module': 'music.musicasset.PlaylistDetailWrite',
        'method': 'AddSonglist',
        'param': {
          'dirId': dirId,
          'tid': tid,
          'bFmtUtf8': true,
          'v_songInfo': [
            for (final s in songs) {'songId': s.songId, 'songType': s.songType},
          ],
        },
      },
    }, post: true);
    // retCode 可能在 req_1.data.retCode / req_1.code / 顶层 code。
    final ret =
        _at(json, ['req_1', 'data', 'retCode']) ??
        _at(json, ['req_1', 'code']) ??
        json['code'];
    if (ret == 0 || ret == 80092) return;
    // 把能拿到的错误上下文都带上，方便一次定位是鉴权还是参数问题。
    final commCode = json['code'];
    final subMsg =
        _at(json, ['req_1', 'data', 'msg']) ??
        _at(json, ['req_1', 'msg']) ??
        '';
    debugPrint('[QQ] add_song 失败 全响应: $json');
    throw QQApiException(
      'QQ加歌失败 retCode=$ret comm.code=$commCode $subMsg'.trim(),
      code: ret is int ? ret : null,
    );
  }

  /// 「我喜欢」的歌单 id。取不到返回 null。
  int? favoriteTid(List<QQPlaylist> lists) {
    for (final p in lists) {
      if (p.dirId == 201) return p.id;
    }
    // dirid 认不出来时退而求其次按名字找。
    for (final p in lists) {
      if (p.name == '我喜欢' || p.name.contains('喜欢')) return p.id;
    }
    return null;
  }

  Future<List<QQPlaylist>> _userPlaylistsViaMusicu(String uin) async {
    try {
      final json = await _musicuCall({
        'comm': {
          'ct': 24,
          'cv': 0,
          'format': 'json',
          'uin': int.tryParse(uin) ?? 0,
        },
        'req_0': {
          'module': 'music.musicasset.PlaylistBaseRead',
          'method': 'GetPlaylistByUin',
          'param': {'uin': uin},
        },
      });
      final data = json['req_0'];
      if (data is! Map) return const [];
      final list = (data['data'] as Map?)?['v_playlist'];
      if (list is! List) return const [];
      final out = <QQPlaylist>[];
      for (final raw in list.whereType<Map>()) {
        final tid = _asInt(raw['tid'] ?? raw['dissid']);
        if (tid == null || tid == 0) continue;
        out.add(
          QQPlaylist(
            id: tid,
            name: (raw['dirName'] ?? raw['title'] ?? '未命名').toString(),
            coverUrl: (raw['picUrl'] ?? raw['cover'])?.toString(),
            trackCount: _asInt(raw['songNum'] ?? raw['song_cnt']) ?? 0,
            dirId: _asInt(raw['dirid']),
          ),
        );
      }
      return out;
    } on QQApiException catch (e) {
      debugPrint('[QQ] 用户歌单（musicu）失败：${e.message}');
      return const [];
    }
  }

  Future<List<QQPlaylist>> _userPlaylistsViaDiss(String uin) async {
    try {
      final json = await _getJson(
        'https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss'
        '?hostuin=$uin&sin=0&size=200&format=json&inCharset=utf8'
        '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0',
        referer: 'https://y.qq.com/portal/profile.html',
      );
      final list = (json['data'] as Map?)?['disslist'];
      if (list is! List) return const [];
      final out = <QQPlaylist>[];
      for (final raw in list.whereType<Map>()) {
        final tid = _asInt(raw['dissid'] ?? raw['tid']);
        if (tid == null || tid == 0) continue;
        out.add(
          QQPlaylist(
            id: tid,
            name: (raw['diss_name'] ?? '未命名').toString(),
            coverUrl: raw['diss_cover']?.toString(),
            trackCount: _asInt(raw['song_cnt']) ?? 0,
            dirId: _asInt(raw['dirid']),
          ),
        );
      }
      return out;
    } on QQApiException catch (e) {
      debugPrint('[QQ] 用户歌单（diss）失败：${e.message}');
      return const [];
    }
  }

  /// QQ 的数字字段一会儿是 int 一会儿是字符串，统一收一下。
  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  Future<List<QQSong>> playlistSongs(int tid) async {
    // 老接口 fcg_ucc 对部分歌单（尤其新歌单）返回 cdlist=null，退回 CgiGetDiss。
    final viaUcc = await _playlistSongsViaUcc(tid);
    if (viaUcc.isNotEmpty) return viaUcc;
    debugPrint('[QQ] fcg_ucc 歌单 $tid 为空，退回 CgiGetDiss');
    return _playlistSongsViaDiss(tid);
  }

  Future<List<QQSong>> _playlistSongsViaUcc(int tid) async {
    try {
      final json = await _getJson(
        'https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg'
        '?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=$tid'
        '&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8'
        '&notice=0&platform=yqq.json&needNewCode=0',
        referer: 'https://y.qq.com/n/yqq/playlist',
      );
      final cdlist =
          (json['cdlist'] as List?)
              ?.whereType<Map<String, dynamic>>()
              .toList() ??
          const [];
      if (cdlist.isEmpty) return const [];
      return _toSongs(cdlist.first['songlist'] as List?);
    } on QQApiException catch (e) {
      debugPrint('[QQ] fcg_ucc 歌单 $tid 失败：${e.message}');
      return const [];
    }
  }

  /// 官方歌单详情（musicu CgiGetDiss）。分页取，字段和 fcg_ucc 同构。
  Future<List<QQSong>> _playlistSongsViaDiss(int tid, {int limit = 300}) async {
    final out = <QQSong>[];
    final seen = <String>{};
    const page = 30;
    for (var begin = 0; out.length < limit; begin += page) {
      final json = await _musicuCall({
        'comm': {
          'ct': 24,
          'cv': 4747474,
          'platform': 'yqq.json',
          'uin': '0',
          'format': 'json',
        },
        'req_0': {
          'module': 'music.srfDissInfo.DissInfo',
          'method': 'CgiGetDiss',
          'param': {
            'disstid': tid,
            'onlysonglist': 0,
            'song_begin': begin,
            'song_num': page,
          },
        },
      });
      final data = json['req_0'];
      if (data is! Map) break;
      final batch = _toSongs((data['data'] as Map?)?['songlist'] as List?);
      if (batch.isEmpty) break;
      var added = 0;
      for (final s in batch) {
        if (seen.add(s.mid)) {
          out.add(s);
          added++;
        }
      }
      if (added == 0 || batch.length < page) break;
    }
    return out.length <= limit ? out : out.sublist(0, limit);
  }

  /// 排行榜歌曲。topid：26 热歌榜、27 新歌榜、62 飙升榜。
  ///
  /// 也是纯 GET 的老接口，不需要登录，字段比 musicu 那套稳。
  Future<List<QQSong>> topListSongs(int topid, {int limit = 30}) async {
    final json = await _getJson(
      'https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg'
      '?format=json&page=detail&type=top&topid=$topid'
      '&song_begin=0&song_num=$limit',
    );
    final list = json['songlist'] as List?;
    if (list == null) return const [];
    // 这个接口把歌塞在 data 里再包一层。
    return _toSongs([
      for (final item in list.whereType<Map<String, dynamic>>())
        (item['data'] as Map<String, dynamic>?) ?? item,
    ]);
  }

  /// 全量排行榜目录（4 组 30 个榜），匿名可用。
  ///
  /// `music.musicToplist.Toplist/GetAll` 一次返回巅峰榜 / 地区榜 / 特色榜 /
  /// 全球榜四组，每组若干 `topId` + 标题 + 封面。之前只写死 5 个榜，这里拍平
  /// 全量返回；group 留给页面分组展示用。
  Future<List<({int id, String name, String? cover, String group})>>
  toplistAll() async {
    final json = await _musicuCall({
      'comm': {
        'ct': 24,
        'cv': 4747474,
        'platform': 'yqq.json',
        'uin': '0',
        'format': 'json',
      },
      'req_0': {
        'module': 'music.musicToplist.Toplist',
        'method': 'GetAll',
        'param': {},
      },
    });
    final data = json['req_0'];
    if (data is! Map) return const [];
    final groupList = (data['data'] as Map?)?['group'];
    if (groupList is! List) return const [];
    final out = <({int id, String name, String? cover, String group})>[];
    for (final g in groupList.whereType<Map>()) {
      final groupName = (g['groupName'] ?? '').toString();
      final toplist = g['toplist'];
      if (toplist is! List) continue;
      for (final t in toplist.whereType<Map>()) {
        final topId = _asInt(t['topId']);
        final title = (t['title'] ?? '').toString();
        if (topId == null || title.isEmpty) continue;
        out.add((
          id: topId,
          name: title,
          cover: _normalizeImage(
            t['frontPicUrl'] ?? t['headPicUrl'] ?? t['musichallPicUrl'],
          ),
          group: groupName,
        ));
      }
    }
    debugPrint('[QQ] 排行榜目录 ${out.length} 个');
    return out;
  }

  /// 首页推荐：热歌 / 新歌 / 飙升三榜混合去重。
  ///
  /// QQ 的「每日推荐」要登录，这里用三个公开榜拼一份 —— 内容每天会变，
  /// 量也够，而且一个账号都不用。
  Future<List<QQSong>> recommendSongs({int limit = 50}) async {
    final per = ((limit + 2) ~/ 3).clamp(8, 100);
    final seen = <String>{};
    final songs = <QQSong>[];
    for (final topid in const [26, 27, 62]) {
      try {
        for (final song in await topListSongs(topid, limit: per)) {
          if (seen.add(song.mid)) songs.add(song);
        }
      } on QQApiException catch (e) {
        debugPrint('[QQ] 榜单 $topid 读取失败：${e.message}');
      }
    }
    // 按当天日期做种子打乱：每天换一批，但**同一天内顺序固定**。
    //
    // 之前用无参 shuffle()，每次调用顺序都不一样 —— 而点歌播放时会再拉一次
    // 完整列表当队列，于是「屏幕上第 3 首」和「队列里第 3 首」根本不是同一
    // 首歌，表现就是点谁都跳到别的歌。
    final day = DateTime.now();
    final seed = day.year * 10000 + day.month * 100 + day.day;
    songs.shuffle(Random(seed));
    return songs.length <= limit ? songs : songs.sublist(0, limit);
  }

  // ---------------------------------------------------------------------
  // 播放地址 / 歌词
  // ---------------------------------------------------------------------

  /// 取播放地址。
  ///
  /// QQ 的文件名要靠 `前缀 + songmid + media_mid + 扩展名` 拼出来，一次可以
  /// 提交多个候选，服务端挑得到哪个给哪个 —— 所以这里把几种历史格式都塞
  /// 进去，别为「拼错一种就没地址」再跑一轮。
  Future<String?> songUrl(String mid, {String? mediaMid}) async {
    // 只要 128k。
    //
    // 试过登录后先要 320k：服务端**照给 purl**，但那个地址实际打不开
    // （mpv 报 Failed to open，URL 里还带着 `src=` 指向另一个文件名——
    // 明显是服务端做了降级替换）。结果是 prepareQueue 以为拿到了地址、
    // 队列显示「可播 51/51」，播起来却全是哑的，漫游更是卡在那一首反复重播。
    //
    // 320k 要绿钻。与其拿一个「看着有、其实放不出」的地址，不如老老实实
    // 要 128k —— 登录态本身已经把会员曲解锁了（22/51 → 42/51）。
    final url = await _songUrlWith('M500', mid, mediaMid);
    if (url != null) return url;
    _qqNoUrlLog.hit('无可播地址（多半是会员曲）');
    return null;
  }

  Future<String?> _songUrlWith(
    String prefix,
    String mid,
    String? mediaMid,
  ) async {
    final auth = QQAuth.instance;
    final preferred = (mediaMid != null && mediaMid.isNotEmpty)
        ? mediaMid
        : mid;
    final filenames = <String>{
      '$prefix$mid$preferred.mp3',
      '$prefix$preferred.mp3',
      '$prefix$mid$mid.mp3',
      '$prefix$mid.mp3',
    }.toList();

    final loginKey = auth.authst;
    final json = await _musicuCall({
      'comm': {
        'uin': int.tryParse(auth.uin) ?? 0,
        'format': 'json',
        // 登录态下 ct 要用 19，否则服务端按游客处理，会员曲照样不给。
        'ct': loginKey.isEmpty ? 24 : 19,
        'cv': 0,
        if (loginKey.isNotEmpty) 'authst': loginKey,
      },
      'req': {
        'module': 'CDN.SrfCdnDispatchServer',
        'method': 'GetCdnDispatch',
        'param': {'guid': _guid, 'calltype': 0, 'userip': ''},
      },
      'req_0': {
        'module': 'vkey.GetVkeyServer',
        'method': 'CgiGetVkey',
        'param': {
          'filename': filenames,
          'guid': _guid,
          'songmid': List.filled(filenames.length, mid),
          'songtype': List.filled(filenames.length, 0),
          'uin': auth.uin,
          'loginflag': 1,
          'platform': '20',
        },
      },
    });

    final data = _at(json, ['req_0', 'data']);
    if (data is! Map) return null;
    final infos = (data['midurlinfo'] as List?) ?? const [];
    String? purl;
    for (final info in infos.whereType<Map>()) {
      final value = info['purl'] as String?;
      if (value == null || value.isEmpty) continue;
      // result 非 0 表示服务端其实没给到这首（常见于会员曲降级），
      // 这时 purl 里往往还带一个指向别的文件的 `src=`，拿去播必然打不开。
      final result = info['result'];
      if (result is int && result != 0) {
        debugPrint('[QQ] $mid 地址被降级：result=$result');
        continue;
      }
      // 有效 purl 形如 `C400<mid>.m4a` / `M500<mid>.mp3`，至少十几字符。
      // 占位值（如 "." "/"）非空但拼出来是 tc.qq.com/. 这种打不开的根路径，
      // 会骗过 Range 探测直接拿去播。这里长度兜底拦掉，让它落到解灰兜底。
      if (value.length < 10 || !value.contains('.')) continue;
      purl = value;
      break;
    }
    if (purl == null) return null;
    if (purl.startsWith('http')) return purl;
    final sips = (data['sip'] as List?)?.whereType<String>().toList();
    final base = (sips == null || sips.isEmpty)
        ? 'https://isure.stream.qqmusic.qq.com/'
        : sips.first;
    return '$base$purl';
  }

  /// 歌词。`nobase64=1` 直接给明文 LRC，省一次解码。
  Future<String?> lyric(String mid) async {
    // 这个接口对 Referer 敏感，必须是播放页那个地址，否则返回 retcode 非 0。
    final json = await _getJson(
      'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
      '?songmid=${Uri.encodeQueryComponent(mid)}'
      '&format=json&nobase64=1&g_tk=5381',
      referer: 'https://y.qq.com/portal/player.html',
    );
    final lyric = json['lyric'] as String?;
    if (lyric == null || lyric.isEmpty) {
      debugPrint('[QQ] $mid 没有歌词：retcode=${json['retcode']}');
      return null;
    }
    return lyric;
  }

  // ---------------------------------------------------------------------

  static List<QQSong> _toSongs(List? list) {
    if (list == null) return const [];
    final songs = <QQSong>[];
    for (final item in list.whereType<Map<String, dynamic>>()) {
      // 歌单接口有时把歌塞在 songInfo 里再包一层。
      final raw = (item['songInfo'] as Map<String, dynamic>?) ?? item;
      final song = QQSong.fromJson(raw);
      if (song != null) songs.add(song);
    }
    return songs;
  }

  /// QQ 返回的图片地址有裸路径、`//` 开头等好几种写法，统一补成完整 https。
  static String? _normalizeImage(Object? value) {
    if (value is! String || value.isEmpty) return null;
    if (value.startsWith('https://')) return value;
    if (value.startsWith('http://')) {
      return 'https://${value.substring(7)}';
    }
    if (value.startsWith('//')) return 'https:$value';
    if (value.startsWith('/')) return 'https://y.gtimg.cn$value';
    return 'https://y.gtimg.cn/${value.replaceAll(RegExp(r'^/+'), '')}';
  }
}
