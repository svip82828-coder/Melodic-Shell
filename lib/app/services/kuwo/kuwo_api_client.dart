import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:gbk_codec/gbk_codec.dart';

import 'kuwo_auth.dart';
import 'kuwo_models.dart';

class KuwoApiException implements Exception {
  KuwoApiException(this.message);
  final String message;
  @override
  String toString() => 'KuwoApiException: $message';
}

/// 酷我音乐 API 客户端（MVP：搜索 + 榜单）。
///
/// 两条通道：
/// - www 接口（`www.kuwo.cn/api/www/...`）：返回干净 JSON（含完整封面 http
///   地址）。有一道很轻的反爬——请求头 `csrf` 必须等于 Cookie 的 `kw_token`，
///   值随便填、两者一致即可。它常以 `text/plain` 返回 JSON，所以**自己
///   jsonDecode**，不依赖 dio 按 content-type 自动解析（否则 data 是 String，
///   取 code 永远 null）。
/// - search.kuwo.cn/r.s：老的移动搜索接口，无需 csrf，字段是大写
///   （NAME/ARTIST/MUSICRID…）。www 不灵时兜底。
class KuwoApiClient {
  KuwoApiClient._();
  static final KuwoApiClient instance = KuwoApiClient._();

  // 任意字符串，只要 header csrf 和 cookie kw_token 一致即可。
  static final String _token = () {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random();
    return List.generate(16, (_) => chars[r.nextInt(chars.length)]).join();
  }();

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 10),
      // 自己 decode，接口经常以 text/plain 回 JSON。
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
    ),
  );

  // 服务器真正下发过的 kw_token。自造的 token 服务器不认，必须先访问一次
  // 首页拿到 Set-Cookie 里的真 token。
  String? _realToken;
  Future<void>? _tokenInflight;

  Future<void> _ensureToken() {
    if (_realToken != null) return Future.value();
    return _tokenInflight ??= () async {
      try {
        final res = await _dio.get<dynamic>(
          'https://www.kuwo.cn/',
          options: Options(
            headers: {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
            },
          ),
        );
        final cookies = res.headers.map['set-cookie'] ?? const [];
        for (final c in cookies) {
          final m = RegExp(r'kw_token=([^;]+)').firstMatch(c);
          if (m != null) {
            _realToken = m.group(1);
            break;
          }
        }
      } catch (e) {
        debugPrint('[Kuwo] 取 kw_token 失败：$e');
      } finally {
        _tokenInflight = null;
      }
    }();
  }

  String get _effToken => _realToken ?? _token;

  Map<String, String> get _wwwHeaders => {
    'csrf': _effToken,
    'Cookie': 'kw_token=$_effToken',
    'Referer': 'https://www.kuwo.cn/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  };

  String _reqId() {
    final r = Random();
    return List.generate(32, (_) => '0123456789abcdef'[r.nextInt(16)]).join();
  }

  dynamic _decode(dynamic data) {
    if (data is Map || data is List) return data;
    if (data is String && data.isNotEmpty) {
      try {
        return jsonDecode(data);
      } catch (_) {}
    }
    return null;
  }

  Future<Map<String, dynamic>?> _www(
    String path,
    Map<String, dynamic> params,
  ) async {
    await _ensureToken();
    final res = await _dio.get<dynamic>(
      'https://www.kuwo.cn$path',
      queryParameters: {...params, 'httpsStatus': 1, 'reqId': _reqId()},
      options: Options(headers: _wwwHeaders),
    );
    final json = _decode(res.data);
    if (json is Map && json['code'] == 200 && json['data'] is Map) {
      return (json['data'] as Map).cast<String, dynamic>();
    }
    final head = res.data is String
        ? (res.data as String)
        : jsonEncode(res.data);
    debugPrint(
      '[Kuwo] www $path status=${res.statusCode} '
      'body=${head.length > 200 ? head.substring(0, 200) : head}',
    );
    return null;
  }

  /// 关键字搜歌：先 r.s，不灵再回落 www。
  ///
  /// 顺序 2026-12 反过来了。`www.kuwo.cn/api/www/search/searchMusicBykeyWord`
  /// 现在固定回 `{"success":false,"message":"The request is illegal!"}`
  /// （和榜单 / 歌手 / 歌单那批一样，多了一层 Secret 校验），命中它只是白等
  /// 一次；`_ensureToken()` 还会先多打一轮取 token。实测 r.s 直连 0.5s 出
  /// 30 条，所以能手先伸向 r.s。
  Future<List<KuwoSong>> search(String keyword, {int limit = 30}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    try {
      final songs = await _searchRs(kw, limit);
      if (songs.isNotEmpty) return songs;
    } catch (e) {
      debugPrint('[Kuwo] r.s 搜索异常：$e');
    }
    // 兜底：www（多数时候回 illegal，留着以防哪天 r.s 挂了）。
    try {
      final data = await _www('/api/www/search/searchMusicBykeyWord', {
        'key': kw,
        'pn': 1,
        'rn': limit,
      });
      return _parseList(data?['list']);
    } catch (e) {
      debugPrint('[Kuwo] www 搜索异常：$e');
      return const [];
    }
  }

  /// 榜单（首页用）。bangId 93=飙升榜、16=热歌榜、158=新歌榜。
  ///
  /// www.kuwo.cn 这条 2026-12-02 设备日志里仍是
  /// `The request is illegal!`，先打它会白等一轮。直接走 wapi。
  Future<List<KuwoSong>> rank({int bangId = 93, int limit = 30}) =>
      bangSongs('$bangId', limit: limit);

  // ---------------------------------------------------------------------
  // 2026-11-05：www.kuwo.cn/api/www/* 多了一层校验（要 Secret 头），榜单 / 歌手 /
  // 推荐歌单一律回「The request is illegal!」，首页榜单其实一直在走兜底。
  // 下面这些是洛雪 / 车机那一套不用 csrf 的接口，实测都通。
  // ---------------------------------------------------------------------

  /// wapi.kuwo.cn 的 www 接口。2026-12 实测不带 Secret 也回 code 200，
  /// www.kuwo.cn 那条仍会被挡，所以榜单 / 歌手 / 歌单分类都走这里。
  Future<dynamic> _wapi(String path, Map<String, dynamic> params) async {
    final res = await _dio.get<dynamic>(
      'https://wapi.kuwo.cn$path',
      queryParameters: params,
      options: Options(
        headers: {
          'Referer': 'https://www.kuwo.cn/',
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
        },
      ),
    );
    final json = _decode(res.data);
    if (json is Map && json['code'] == 200) return json['data'];
    return null;
  }

  /// 榜单目录。官方 bangMenu：5 组、36 个榜，sourceid 才是榜单 id。
  /// 拿不到时退回旧的 qukudata 目录。
  Future<List<({String id, String name, String? pic})>> rankCatalog() async {
    try {
      final data = await _wapi('/api/www/bang/bang/bangMenu', const {});
      if (data is List) {
        final out = <({String id, String name, String? pic})>[];
        final seen = <String>{};
        for (final group in data) {
          final list = group is Map ? group['list'] : null;
          if (list is! List) continue;
          for (final b in list) {
            if (b is! Map) continue;
            final id = '${b['sourceid'] ?? ''}'.trim();
            final name = '${b['name'] ?? ''}'.trim();
            if (!RegExp(r'^\d+$').hasMatch(id) || name.isEmpty) continue;
            if (!seen.add(id)) continue;
            final pic = '${b['pic'] ?? ''}';
            out.add((
              id: id,
              name: name,
              pic: pic.startsWith('http') ? pic : null,
            ));
          }
        }
        if (out.isNotEmpty) return out;
      }
    } catch (e) {
      debugPrint('[Kuwo] 榜单目录异常：$e');
    }
    return _rankCatalogLegacy();
  }

  Future<List<({String id, String name, String? pic})>>
  _rankCatalogLegacy() async {
    try {
      final res = await _dio.get<dynamic>(
        'http://qukudata.kuwo.cn/q.k',
        queryParameters: {
          'op': 'query',
          'cont': 'tree',
          'node': 2,
          'pn': 0,
          'rn': 1000,
          'fmt': 'json',
          'level': 2,
        },
      );
      final json = _decode(res.data);
      final child = json is Map ? json['child'] : null;
      if (child is! List) return const [];
      return [
        for (final b in child)
          if (b is Map && RegExp(r'^\d+$').hasMatch('${b['sourceid']}'))
            (
              id: '${b['sourceid']}',
              name: '${b['disname'] ?? b['name'] ?? ''}'.trim(),
              pic: '${b['pic'] ?? ''}'.startsWith('http')
                  ? '${b['pic']}'
                  : null,
            ),
      ];
    } catch (e) {
      debugPrint('[Kuwo] 榜单目录异常：$e');
      return const [];
    }
  }

  /// 榜单里的歌。官方每榜 300 首，wapi 一页最多 30，翻页取满。
  /// wapi 不通再退回 kbangserver（不带封面，按歌补）。
  Future<List<KuwoSong>> bangSongs(
    String bangId, {
    int limit = 300,
    void Function(List<KuwoSong> soFar)? onPage,
  }) async {
    try {
      final out = <KuwoSong>[];
      const page = 30;
      for (var pn = 1; out.length < limit; pn++) {
        final data = await _wapi('/api/www/bang/bang/musicList', {
          'bangId': bangId,
          'pn': pn,
          'rn': page,
        });
        final batch = _parseList(data is Map ? data['musicList'] : null);
        if (batch.isEmpty) break;
        out.addAll(batch);
        onPage?.call(List<KuwoSong>.of(out));
        if (batch.length < page) break;
      }
      if (out.isNotEmpty) {
        return out.length <= limit ? out : out.sublist(0, limit);
      }
    } catch (e) {
      debugPrint('[Kuwo] wapi 榜单歌异常：$e');
    }
    return _bangSongsLegacy(bangId, limit: limit, onPage: onPage);
  }

  Future<List<KuwoSong>> _bangSongsLegacy(
    String bangId, {
    int limit = 100,
    void Function(List<KuwoSong> soFar)? onPage,
  }) async {
    try {
      final res = await _dio.get<dynamic>(
        'http://kbangserver.kuwo.cn/ksong.s',
        queryParameters: {
          'from': 'pc',
          'fmt': 'json',
          'pn': 0,
          'rn': limit,
          'type': 'bang',
          'data': 'content',
          'id': bangId,
          'show_copyright_off': 0,
          'pcmp4': 1,
          'isbang': 1,
        },
      );
      final json = _decode(res.data);
      final songs = _parseList(json is Map ? json['musiclist'] : null);
      final page = songs.length <= limit ? songs : songs.sublist(0, limit);
      onPage?.call(page);
      return await _fillCovers(page);
    } catch (e) {
      debugPrint('[Kuwo] 榜单歌异常：$e');
      return const [];
    }
  }

  /// 推荐歌单（按热度，带封面）。
  Future<List<({String id, String name, String? pic})>> hotPlaylists({
    int limit = 30,
  }) async {
    try {
      final res = await _dio.get<dynamic>(
        'http://wapi.kuwo.cn/api/pc/classify/playlist/getRcmPlayList',
        queryParameters: {'pn': 1, 'rn': limit, 'order': 'hot'},
      );
      final json = _decode(res.data);
      final data = (json is Map && json['data'] is Map)
          ? (json['data'] as Map)['data']
          : null;
      if (data is! List) return const [];
      return [
        for (final p in data)
          if (p is Map && '${p['id'] ?? ''}'.isNotEmpty)
            (
              id: '${p['id']}',
              name: '${p['name'] ?? ''}'.trim(),
              pic: '${p['img'] ?? ''}'.startsWith('http')
                  ? '${p['img']}'
                  : null,
            ),
      ];
    } catch (e) {
      debugPrint('[Kuwo] 推荐歌单异常：$e');
      return const [];
    }
  }

  /// 歌单分类。组名 → 该组标签（名字 + 标签 id）。
  Future<Map<String, List<({String id, String name})>>> playlistTags() async {
    try {
      final data = await _wapi('/api/www/playlist/getTagList', const {});
      if (data is! List) return const {};
      final out = <String, List<({String id, String name})>>{};
      for (final group in data) {
        if (group is! Map) continue;
        final title = '${group['name'] ?? ''}'.trim();
        final children = group['data'];
        if (title.isEmpty || children is! List) continue;
        final tags = <({String id, String name})>[
          for (final t in children)
            if (t is Map &&
                '${t['id'] ?? ''}'.isNotEmpty &&
                '${t['name'] ?? ''}'.trim().isNotEmpty)
              (id: '${t['id']}', name: '${t['name']}'.trim()),
        ];
        if (tags.isNotEmpty) out[title] = tags;
      }
      return out;
    } catch (e) {
      debugPrint('[Kuwo] 歌单分类异常：$e');
      return const {};
    }
  }

  /// 某个标签下的歌单（按热度）。
  Future<List<({String id, String name, String? pic})>> playlistsByTag(
    String tagId, {
    int limit = 30,
  }) async {
    try {
      final data = await _wapi('/api/www/classify/playlist/getTagPlayList', {
        'id': tagId,
        'pn': 1,
        'rn': limit,
        'order': 'hot',
      });
      final list = data is Map ? data['data'] : null;
      return _playlistCards(list);
    } catch (e) {
      debugPrint('[Kuwo] 分类歌单异常：$e');
      return const [];
    }
  }

  List<({String id, String name, String? pic})> _playlistCards(dynamic data) {
    if (data is! List) return const [];
    return [
      for (final p in data)
        if (p is Map && '${p['id'] ?? ''}'.isNotEmpty)
          (
            id: '${p['id']}',
            name: '${p['name'] ?? ''}'.trim(),
            pic: '${p['img'] ?? ''}'.startsWith('http') ? '${p['img']}' : null,
          ),
    ];
  }

  /// 歌手目录。category：0 全部，1 华语男 … 10 其他。prefix 是 A–Z。
  Future<List<({String id, String name, String? pic})>> artists({
    String category = '0',
    String prefix = '',
    int limit = 60,
  }) async {
    try {
      final data = await _wapi('/api/www/artist/artistInfo', {
        'category': category,
        'prefix': prefix,
        'pn': 1,
        'rn': limit,
      });
      final list = data is Map ? data['artistList'] : null;
      if (list is! List) return const [];
      return [
        for (final a in list)
          if (a is Map && '${a['id'] ?? ''}'.isNotEmpty)
            (
              id: '${a['id']}',
              name: '${a['name'] ?? ''}'.trim(),
              pic: _httpPic(a['pic300'] ?? a['pic']),
            ),
      ];
    } catch (e) {
      debugPrint('[Kuwo] 歌手目录异常：$e');
      return const [];
    }
  }

  String? _httpPic(dynamic raw) {
    final pic = '$raw';
    return pic.startsWith('http') ? pic : null;
  }

  /// 歌手的歌。实测一页能到 60，少翻几页。每页回调一次，第一页到了就先画。
  Future<List<KuwoSong>> artistSongs(
    String artistId, {
    int limit = 300,
    void Function(List<KuwoSong> soFar)? onPage,
  }) async {
    try {
      final out = <KuwoSong>[];
      const page = 60;
      for (var pn = 1; out.length < limit; pn++) {
        final data = await _wapi('/api/www/artist/artistMusic', {
          'artistid': artistId,
          'pn': pn,
          'rn': page,
        });
        final batch = _parseList(data is Map ? data['list'] : null);
        if (batch.isEmpty) break;
        out.addAll(batch);
        onPage?.call(List<KuwoSong>.of(out));
        if (batch.length < page) break;
      }
      return out.length <= limit ? out : out.sublist(0, limit);
    } catch (e) {
      debugPrint('[Kuwo] 歌手歌曲异常：$e');
      return const [];
    }
  }

  /// 歌单里的歌（nplserver，带封面）。按页取到 [limit]。
  ///
  /// 先把歌交出去，封面缺的再补。补封面以前卡在每一页前面，50 首一批、
  /// 8 路并发，整张歌单还没画出来网络就已经打满。
  Future<List<KuwoSong>> playlistSongs(
    String pid, {
    int limit = 300,
    void Function(List<KuwoSong> soFar)? onPage,
  }) async {
    try {
      final out = <KuwoSong>[];
      const page = 50;
      for (var pn = 0; out.length < limit; pn++) {
        final res = await _dio.get<dynamic>(
          'http://nplserver.kuwo.cn/pl.svc',
          queryParameters: {
            'op': 'getlistinfo',
            'pid': pid,
            'pn': pn,
            'rn': page,
            'encode': 'utf8',
            'keyset': 'pl2012',
            'identity': 'kuwo',
            'pcmp4': 1,
            'vipver': 'MUSIC_9.0.5.0_W1',
            'newver': 1,
          },
        );
        final json = _decode(res.data);
        final batch = _parseList(json is Map ? json['musiclist'] : null);
        if (batch.isEmpty) break;
        out.addAll(batch);
        onPage?.call(List<KuwoSong>.of(out));
        if (batch.length < page) break;
      }
      final clipped = out.length <= limit ? out : out.sublist(0, limit);
      final filled = await _fillCovers(clipped);
      if (!identical(filled, clipped)) onPage?.call(filled);
      return filled;
    } catch (e) {
      debugPrint('[Kuwo] 歌单歌异常：$e');
      return const [];
    }
  }

  // 歌曲 rid → 封面。kbangserver 不给封面，逐首用 artistpicserver 补，存起来下次直接用。
  static final Map<String, String> _coverCache = {};

  /// 给没封面的歌补封面：每批 8 个并发，单个 4 秒超时，补不到的留空。
  Future<List<KuwoSong>> _fillCovers(List<KuwoSong> songs) async {
    final missing = [
      for (final s in songs)
        if ((s.coverUrl == null || s.coverUrl!.isEmpty) &&
            !_coverCache.containsKey(s.rid))
          s.rid,
    ];
    for (var i = 0; i < missing.length; i += 4) {
      final batch = missing.skip(i).take(4).toList();
      await Future.wait([
        for (final rid in batch)
          () async {
            try {
              final res = await _dio
                  .get<dynamic>(
                    'http://artistpicserver.kuwo.cn/pic.web',
                    queryParameters: {
                      'corp': 'kuwo',
                      'type': 'rid_pic',
                      'pictype': 500,
                      'size': 500,
                      'rid': rid,
                    },
                  )
                  .timeout(const Duration(seconds: 4));
              final text = '${res.data ?? ''}'.trim();
              if (text.startsWith('http')) _coverCache[rid] = text;
            } catch (_) {}
          }(),
      ]);
    }
    return [
      for (final s in songs)
        (s.coverUrl == null || s.coverUrl!.isEmpty) &&
                _coverCache[s.rid] != null
            ? s.withCover(_coverCache[s.rid]!)
            : s,
    ];
  }

  /// 歌词。网页接口对一部分歌固定回 `status=301 音乐查询失败`
  /// （设备日志里善后、死结、直行不转弯都是这样，重试三次也一样）。
  /// 那种情况改走 mobi 的 lrcx：解压、异或、转成普通 LRC。
  final Map<String, Future<String?>> _lyricInflight = {};

  Future<String?> lyric(String rid) {
    final existing = _lyricInflight[rid];
    if (existing != null) return existing;
    final future = _lyric(rid);
    _lyricInflight[rid] = future;
    future.whenComplete(() => _lyricInflight.remove(rid));
    return future;
  }

  Future<String?> _lyric(String rid) async {
    final plain = await _lyricH5(rid);
    if (plain != null) return plain;
    return _lyricLrcx(rid);
  }

  Future<String?> _lyricH5(String rid) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://m.kuwo.cn/newh5/singles/songinfoandlrc',
        queryParameters: {'musicId': rid, 'httpsStatus': 1},
        options: Options(
          headers: {
            'Referer': 'https://m.kuwo.cn/',
            'User-Agent':
                'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) '
                'AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148',
          },
        ),
      );
      final json = _decode(res.data);
      final lrclist = (json is Map && json['data'] is Map)
          ? (json['data'] as Map)['lrclist']
          : null;
      if (lrclist is! List || lrclist.isEmpty) return null;
      return _linesToLrc(lrclist);
    } catch (e) {
      debugPrint('[Kuwo] 歌词异常：$e');
      return null;
    }
  }

  /// mobi `type=lyric`。正文在空行之后，zlib 里是 base64，再按 yeelion 异或，GBK。
  Future<String?> _lyricLrcx(String rid) async {
    try {
      final res = await _dio.get<List<int>>(
        'http://mobi.kuwo.cn/mobi.s',
        queryParameters: {'f': 'web', 'type': 'lyric', 'rid': rid, 'lrcx': 1},
        options: Options(
          responseType: ResponseType.bytes,
          headers: {'User-Agent': 'Mozilla/5.0'},
        ),
      );
      final raw = res.data;
      if (raw == null || raw.length < 32) return null;
      final split = _blankLine(raw);
      if (split < 0 || split >= raw.length) return null;
      final inflated = zlib.decode(raw.sublist(split));
      final packed = base64.decode(utf8.decode(inflated));
      const key = 'yeelion';
      for (var i = 0; i < packed.length; i++) {
        packed[i] ^= key.codeUnitAt(i % key.length);
      }
      final lrc = decodeLrcx(packed);
      if (lrc == null) {
        debugPrint('[Kuwo] lrcx 没有歌词 rid=$rid');
      }
      return lrc;
    } catch (e) {
      debugPrint('[Kuwo] lrcx 异常 rid=$rid $e');
      return null;
    }
  }

  static int _blankLine(List<int> bytes) {
    for (var i = 0; i < bytes.length - 3; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i + 4;
      }
      if (bytes[i] == 10 && bytes[i + 1] == 10) return i + 2;
    }
    return -1;
  }

  static String? _linesToLrc(List<dynamic> lrclist) {
    final buf = StringBuffer();
    for (final line in lrclist) {
      if (line is! Map) continue;
      final t = double.tryParse('${line['time'] ?? ''}') ?? -1;
      final text = (line['lineLyric'] ?? '').toString();
      if (t < 0 || text.trim().isEmpty) continue;
      final m = (t ~/ 60).toString().padLeft(2, '0');
      final s = (t % 60).toStringAsFixed(2).padLeft(5, '0');
      buf.writeln('[$m:$s]$text');
    }
    final lrc = buf.toString().trim();
    return lrc.isEmpty ? null : lrc;
  }

  /// lrcx 解密后的 GBK 字节 → 标准 LRC 文本。抽成纯函数便于单测（不碰网络）。
  ///
  /// 必须用 gbk_bytes.decode：它按「两字节一个汉字」拼 GBK；gbk.decode 是
  /// 逐字节查表、查不到就 String.fromCharCode(byte)，把 GBK 字节当 Latin-1 念，
  /// 整屏歌词变成 ÄêÂÖ 这类乱码（见 gbk_codec 0.4.0 的 gbkDecode/gbk_bytesDecode）。
  @visibleForTesting
  static String? decodeLrcx(List<int> packed) {
    final text = gbk_bytes.decode(packed);
    return _lrcxToLrc(text);
  }

  /// `[00:00.000]<651,-651>死<1302,0>结` → `[00:00.000]死结`
  static String? _lrcxToLrc(String text) {
    final buf = StringBuffer();
    final stamp = RegExp(r'^\[(\d{2}:\d{2}\.\d{2,3})\](.*)$');
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final m = stamp.firstMatch(raw.trim());
      if (m == null) continue;
      final body = m.group(2)!.replaceAll(RegExp(r'<[^>]*>'), '').trim();
      if (body.isEmpty) continue;
      buf.writeln('[${m.group(1)}]$body');
    }
    final lrc = buf.toString().trim();
    return lrc.isEmpty ? null : lrc;
  }

  // ---- r.s 兜底搜索 ----

  Future<List<KuwoSong>> _searchRs(String keyword, int limit) async {
    final query = Uri.encodeQueryComponent(keyword);
    // 2026-12-15：原来用 stype=comprehensive&correct=1（综合搜索），搜「慌啥子嘛」
    // 只回 7 条（musicpage.abslist 就 7 条）。换成酷我 App / 洛雪同款搜歌参数
    // （ft=music + kwplayer_ar 版本号等），同一接口 total 1621、前 50 条齐全。
    final res = await _dio.get<dynamic>(
      'https://search.kuwo.cn/r.s?client=kt&all=$query&pn=0&rn=$limit'
      '&uid=794762570&ver=kwplayer_ar_9.2.2.1&vipver=1'
      '&show_copyright_off=1&newver=1&ft=music&cluster=0&strategy=2012'
      '&encoding=utf8&rformat=json&vermerge=1&mobi=1&issubtitle=1',
    );
    final json = _decode(res.data);
    if (json is! Map) return const [];
    // 新参数回顶层 abslist；老的 content[1].musicpage.abslist 也兼容着
    List? list;
    if (json['abslist'] is List) {
      list = json['abslist'] as List;
    } else {
      final content = json['content'];
      if (content is List && content.length >= 2) {
        final page = content[1];
        final musicpage = page is Map ? page['musicpage'] : null;
        final abslist = musicpage is Map ? musicpage['abslist'] : null;
        if (abslist is List) list = abslist;
      }
    }
    if (list == null) return const [];
    final out = <KuwoSong>[];
    for (final item in list) {
      if (item is! Map) continue;
      final ridRaw = (item['MUSICRID'] ?? '').toString();
      final rid = ridRaw.split('_').last;
      if (rid.isEmpty) continue;
      final durSec = int.tryParse('${item['DURATION'] ?? ''}') ?? 0;
      final pic = (item['web_albumpic_short'] ?? '').toString().trim();
      final artistPic = (item['web_artistpic_short'] ?? '').toString().trim();
      // web_albumpic_short 形如 "120/xx/xx/xxx.jpg"，开头那段是尺寸，换成 500 取大图。
      // 有些歌没专辑封面（ALBUMID=0，搜「晴天」50 条里 23 条），用酷我给的同一条
      // 歌手头像（starheads，同样是 "120/..." 的写法）兜底，别让列表空着。
      String? coverUrl;
      if (pic.isNotEmpty) {
        coverUrl =
            'https://img1.kuwo.cn/star/albumcover/'
            '${pic.replaceFirst(RegExp(r'^\d+/'), '500/')}';
      } else if (artistPic.isNotEmpty) {
        coverUrl =
            'https://img2.kuwo.cn/star/starheads/'
            '${artistPic.replaceFirst(RegExp(r'^\d+/'), '500/')}';
      }
      out.add(
        KuwoSong(
          rid: rid,
          name: (item['NAME'] ?? '').toString().trim(),
          artists: (item['ARTIST'] ?? '')
              .toString()
              .replaceAll('&', ' / ')
              .trim(),
          album: (item['ALBUM'] ?? '').toString().trim(),
          durationMs: durSec * 1000,
          coverUrl: coverUrl,
          isVip: false,
        ),
      );
    }
    return out;
  }

  /// 登录账号的歌单（含「我喜欢」）。没登录或接口失败返回空。
  ///
  /// 先走 pl3_getuserlists。有的账号这个 op 回空，再试 getuserpl。
  /// 列表可能在 plist / list / playlist，也可能再包一层 data。
  Future<List<KuwoUserPlaylist>> userPlaylists() async {
    final auth = KuwoAuth.instance;
    await auth.ensureLoaded();
    if (!auth.isLoggedIn.value) return const [];
    try {
      for (final op in const ['pl3_getuserlists', 'getuserpl']) {
        final json = await _plsvc({'op': op, ..._plsAuth(auth)});
        final parsed = _userPlaylistList(json);
        if (parsed.isNotEmpty) return parsed;
      }
      return const [];
    } catch (e) {
      debugPrint('[Kuwo] 我的歌单异常：$e');
      return const [];
    }
  }

  List<KuwoUserPlaylist> _userPlaylistList(dynamic json) {
    final root = json is Map ? json : null;
    if (root == null) return const [];
    final data = root['data'];
    final bag = data is Map ? data : root;
    final list = bag['plist'] ?? bag['list'] ?? bag['playlist'];
    if (list is! List) return const [];
    final out = <KuwoUserPlaylist>[];
    for (final item in list) {
      if (item is! Map) continue;
      final j = item.cast<String, dynamic>();
      final id = (j['id'] ?? j['pid'] ?? j['playlistid'] ?? '').toString();
      if (id.isEmpty || id == '0' || id == 'null') continue;
      final type = (j['type'] ?? '').toString().toUpperCase();
      if (type.contains('RADIO')) continue;
      final name =
          (j['name'] ?? j['title'] ?? j['plname'] ?? j['dissname'] ?? '歌单')
              .toString()
              .trim();
      final favorite = type == 'MYFAVORITE' || name.contains('我喜欢');
      // 登录后酷我会多出几个官方建的空歌单（默认收藏/最近播放之类），点进去
      // 是空的。明确拿到「歌曲数 0」且不是「我喜欢」的跳过；字段读不到就保留，
      // 避免误删真歌单。
      if (!favorite && _playlistCount(j) == 0) continue;
      final picRaw = (j['pic'] ?? j['img'] ?? j['cover'] ?? j['imgurl'] ?? '')
          .toString();
      final pic = picRaw.isEmpty ? '' : KuwoSong.upsize(picRaw);
      out.add(
        KuwoUserPlaylist(
          id: id,
          name: name.isEmpty ? '歌单' : name,
          favorite: favorite,
          pic: pic.isEmpty ? null : pic,
        ),
      );
    }
    return out;
  }

  /// 读歌单里的歌曲数。pl3_getuserlists 各版本字段名不统一，挨个试。
  /// 拿不到（null）不算 0，由调用方决定保不保留。
  static int? _playlistCount(Map<String, dynamic> j) {
    for (final k in const [
      'total',
      'songnum',
      'musicnum',
      'num',
      'count',
      'trackcount',
      'songcount',
      'musiccount',
      'totalnum',
      'song_num',
      'music_num',
    ]) {
      final v = j[k];
      if (v == null) continue;
      if (v is num) return v.toInt();
      final n = int.tryParse(v.toString());
      if (n != null) return n;
    }
    return null;
  }

  /// 自己歌单里的歌。公开歌单仍走 [playlistSongs]，这里要带登录态。
  Future<List<KuwoSong>> userPlaylistSongs(
    String pid, {
    int limit = 300,
    void Function(List<KuwoSong> soFar)? onPage,
  }) async {
    final auth = KuwoAuth.instance;
    await auth.ensureLoaded();
    if (!auth.isLoggedIn.value || pid.isEmpty) return const [];
    try {
      final out = <KuwoSong>[];
      final seen = <String>{};
      const page = 50;
      for (var pn = 0; out.length < limit; pn++) {
        final json = await _plsvc({
          'op': 'pl3_getlist',
          'pid': pid,
          'sig': 0,
          'pn': pn,
          'rn': page,
          ..._plsAuth(auth),
        });
        final info = json is Map ? json['info'] : null;
        final list = info is Map ? info['musiclist'] : null;
        if (pn == 0 && list is List && list.isNotEmpty) {
          final first = list.first;
          if (first is Map) {
            final j = first.cast<String, dynamic>();
            debugPrint(
              '[Kuwo] pl3_getlist 首曲字段: pic=${j['pic']} '
              'albumpic=${j['albumpic']} web_albumpic_short=${j['web_albumpic_short']} '
              'hts_MVPIC=${j['hts_MVPIC']} pic120=${j['pic120']} keys=${j.keys.join(',')}',
            );
          }
        }
        final batch = _parseList(list);
        if (batch.isEmpty) break;
        var added = 0;
        for (final song in batch) {
          if (seen.add(song.rid)) {
            out.add(song);
            added++;
          }
        }
        if (added > 0) onPage?.call(List<KuwoSong>.of(out));
        if (added == 0 || batch.length < page) break;
      }
      final clipped = out.length <= limit ? out : out.sublist(0, limit);
      // pl3_getlist 的 musiclist 不带封面（和公开歌单 getlistinfo 一样），
      // 之前直接 return，导致登录后的收藏/我的歌单全是没有封面的灰块。
      final filled = await _fillCovers(clipped);
      if (!identical(filled, clipped)) onPage?.call(filled);
      debugPrint(
        '[Kuwo] 我的歌单 ${filled.length} 首，前3首 coverUrl='
        '${[for (final s in filled.take(3)) '${s.name}:${s.coverUrl ?? '(null)'}'].join(' | ')}',
      );
      return filled;
    } catch (e) {
      debugPrint('[Kuwo] 我的歌单曲目异常：$e');
      return const [];
    }
  }

  Map<String, dynamic> _plsAuth(KuwoAuth auth) => {
    'encode': 'utf-8',
    'plat': 'pc',
    'corp': 'kuwo',
    'uid': auth.loginUid,
    'sid': auth.loginSid,
    'devid': '0',
    'prod': 'MUSIC_9.6.0.0_UG1',
    'ttime': DateTime.now().millisecondsSinceEpoch,
    'source': ' ',
  };

  Future<dynamic> _plsvc(Map<String, dynamic> query) async {
    final res = await _dio.get<dynamic>(
      'http://nplserver.kuwo.cn/pl.svc',
      queryParameters: query,
      options: Options(headers: {'User-Agent': 'kwmusic/9.6.0.0'}),
    );
    return _decode(res.data);
  }

  List<KuwoSong> _parseList(dynamic list) {
    if (list is! List) return const [];
    final out = <KuwoSong>[];
    for (final item in list) {
      if (item is Map) {
        final s = KuwoSong.fromJson(item.cast<String, dynamic>());
        if (s != null) out.add(s);
      }
    }
    return out;
  }
}
