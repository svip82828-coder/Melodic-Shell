import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
// 带前缀导入：pointycastle 和 crypto 都导出 Digest，裸导会撞名。
import 'package:pointycastle/export.dart' as pc;

import '../../utils/log_counter.dart';
import '../inflight.dart';
import 'kugou_auth.dart';
import 'kugou_models.dart';

/// 酷狗直接取址「无地址」的折叠日志（预取时每首一条太吵）。
final LogCounter _kugouNoUrlLog = LogCounter('酷狗');

class KugouApiException implements Exception {
  KugouApiException(this.message, {this.code});

  final String message;
  final int? code;

  @override
  String toString() =>
      'KugouApiException($message${code == null ? '' : ', code=$code'})';
}

/// 加进云端歌单时要回传给酷狗的一首歌。
///
/// 这四个字段都能从播放器里的 `SongEntity` 取回，不用再打一次网络：
/// `name` = title，`hash` = `kg:` 前缀解码，
/// **`album_id` 存在 `codec`、`mixsongid` 存在 `audioSpec`**
/// —— 见 `KugouPlaybackService.toSongEntity`（借既有字段存取址引用，
/// 不为它们新开数据库列）。
class KugouAddSongRef {
  const KugouAddSongRef({
    required this.name,
    required this.hash,
    this.albumId = 0,
    this.mixSongId = 0,
  });

  final String name;
  final String hash;
  final int albumId;
  final int mixSongId;
}

/// 酷狗音乐接口。
///
/// 三家里最省事的一家：没有加密，只有一个 MD5 签名，而且**取播放地址时
/// 会明确返回 status / error_code** —— QQ 那边没有这个，才会出现「给了地址
/// 但是死链、显示可播却全哑」。这里能按状态码把没权限的歌真正筛掉。
///
/// 接口全走移动站 / CDN 的纯 GET 老接口（参考 Beans-Music 的
/// KugouMusicAPI.swift），不需要登录。
class KugouApiClient {
  KugouApiClient._();

  static final KugouApiClient instance = KugouApiClient._();

  /// 取播放地址的签名盐，以及客户端标识。照抄官方安卓端。
  static const String _playSalt = 'kgcloudv2';
  static const String _appid = '1005';
  static const String _clientver = '20489';

  static const String _browserUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  /// 网关接口用的客户端标识（和取址那套 appid/clientver 不是一回事）。
  static const String _gwAppid = '3116';
  static const String _gwClientver = '11440';
  static const String _qrAppid = '1001';
  static const String _qrSrcAppid = '2919';
  static const String _androidSignKey = 'LnT6xpN3khm36zse0QzvmgTZ3waWdRSA';

  /// 标准版（appid=1005 / clientver=20489）的签名盐。
  /// 歌单分类那两个接口走的是标准版，用概念版的盐会 20006。
  static const String _stdSignKey = 'OIlwieks28dk2k092lksi2UIkp';
  static const String _webSignKey = 'NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt';
  static const String _androidUa =
      'Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi';

  static const String _gatewayBase = 'https://gateway.kugou.com';

  static const String _loginBase = 'https://login-user.kugou.com';
  static const String _userService = 'https://userservice.kugou.com';

  /// 设备 mid：签名的一部分，来自 [KugouAuth]，跨启动固定。
  ///
  /// 之前这里是 `md5(random)`，每开一次 App 就换一台「新设备」——酷狗那边
  /// 的风控和会员判定全对不上号。
  String get _mid => KugouAuth.instance.mid;

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
      headers: {'User-Agent': _browserUa},
    ),
  );

  Future<Map<String, dynamic>> _getJson(
    String url, {
    String? ua,
    Map<String, String>? headers,
  }) async {
    final Response<String> response;
    final merged = <String, String>{'User-Agent': ?ua, ...?headers};
    try {
      response = await _dio.get<String>(
        url,
        options: merged.isEmpty ? null : Options(headers: merged),
      );
    } on DioException catch (e) {
      throw KugouApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    if (response.statusCode != 200) {
      throw KugouApiException(
        'HTTP ${response.statusCode}',
        code: response.statusCode,
      );
    }
    // 取址接口会用 <!--KG_TAG_RES_START--> 把 JSON 夹起来，先剥掉。
    var body = (response.data ?? '')
        .replaceAll('<!--KG_TAG_RES_START-->', '')
        .replaceAll('<!--KG_TAG_RES_END-->', '')
        .trim();
    final start = body.indexOf('{');
    final end = body.lastIndexOf('}');
    if (start > 0 && end > start) body = body.substring(start, end + 1);
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw KugouApiException('响应格式异常');
    }
    return decoded;
  }

  static String _md5Hex(String input) =>
      md5.convert(utf8.encode(input)).toString();

  // ---------------------------------------------------------------------
  // 搜索
  // ---------------------------------------------------------------------

  /// 搜索歌曲。走移动 CDN 的老接口：免登录、不用签名、字段稳定。
  Future<List<KugouSong>> searchSongs(String keyword, {int limit = 30}) async {
    final query = keyword.trim();
    if (query.isEmpty) return const [];
    // mobilecdn 的 pagesize 封顶 30（传 50 也只回 30），要更多只能自己翻页：
    // 2026-12-15 实测 page=1/2 各 30 条、无重复。
    const pageSize = 30;
    final out = <KugouSong>[];
    final seen = <String>{};
    final pages = (limit + pageSize - 1) ~/ pageSize;
    for (var page = 1; page <= pages; page++) {
      final Map<String, dynamic> json;
      try {
        json = await _getJson(
          'https://mobilecdn.kugou.com/api/v3/search/song'
          '?format=json&keyword=${Uri.encodeQueryComponent(query)}'
          '&page=$page&pagesize=$pageSize',
        );
      } on KugouApiException {
        // 第 2 页之后失败就拿着已有的回去，别把整次搜索搞没
        if (page == 1) rethrow;
        break;
      }
      final info = _at(json, ['data', 'info']) as List?;
      final songs = await _toSongsWithAlbumNames(info);
      for (final s in songs) {
        if (out.length >= limit) break;
        final key = s.hash.isNotEmpty ? s.hash : '${s.name}|${s.artists}';
        if (seen.add(key)) out.add(s);
      }
      if (songs.length < pageSize || out.length >= limit) break;
    }
    return out;
  }

  // ---------------------------------------------------------------------
  // 榜单 / 歌单
  // ---------------------------------------------------------------------

  /// 排行榜列表。
  ///
  /// 优先走 ocean 网关：实测给 **55 个**榜单（TOP500 / 国潮 / 民谣 / 纯音乐 /
  /// 电音…），而移动站那个老接口只有 20 来个。两边的 rankid 是同一套编号
  /// （8888 = TOP500 在两边都是它），所以取歌仍旧用 [rankSongs]。
  ///
  /// 老接口留作兜底 —— 网关要签名，签名方案哪天变了不至于整块榜单消失。
  Future<List<KugouPlaylist>> rankList({int limit = 12}) async {
    try {
      final json = await _gateway(
        '/ocean/v6/rank/list',
        params: const {'page': '1', 'pagesize': '80'},
      );
      final ranks = _parseRanks(_at(json, ['data', 'info']) as List?, limit);
      if (ranks.isNotEmpty) {
        debugPrint('[酷狗] 榜单 ${ranks.length} 个（ocean v6）');
        return ranks;
      }
      debugPrint('[酷狗] ocean 榜单返回空，回落移动站');
    } on KugouApiException catch (e) {
      debugPrint('[酷狗] ocean 榜单失败，回落移动站：${e.message}');
    }
    final json = await _getJson('https://m.kugou.com/rank/list?json=true');
    final ranks = _parseRanks(_at(json, ['rank', 'list']) as List?, limit);
    debugPrint('[酷狗] 榜单 ${ranks.length} 个（移动站兜底）');
    return ranks;
  }

  /// 两个榜单接口的条目形状能共用一套解析：都是
  /// `rankid` / `rankname` / `imgurl`（封面带 `{size}` 模板）。
  static List<KugouPlaylist> _parseRanks(List? list, int limit) {
    final result = <KugouPlaylist>[];
    for (final item in (list ?? const []).whereType<Map<String, dynamic>>()) {
      final id = (item['rankid'] ?? item['id']) as num?;
      final name = (item['rankname'] ?? item['name'])?.toString() ?? '';
      if (id == null || name.isEmpty) continue;
      var cover = (item['imgurl'] ?? item['img_cover'] ?? item['banner7url'])
          ?.toString();
      if (cover != null) cover = cover.replaceAll('{size}', '400');
      result.add(
        KugouPlaylist(
          id: id.toInt(),
          name: name,
          coverUrl: (cover == null || cover.isEmpty) ? null : cover,
          trackCount: 0,
        ),
      );
      if (result.length >= limit) break;
    }
    return result;
  }

  /// 新碟上架。免签名、免登录（实测总量 1500 张）。
  Future<List<KugouPlaylist>> newAlbums({int limit = 30}) async {
    final json = await _getJson(
      'https://mobilecdn.kugou.com/api/v3/album/list'
      '?withsong=0&page=1&pagesize=$limit',
    );
    final list = _at(json, ['data', 'info']) as List? ?? const [];
    final result = <KugouPlaylist>[];
    for (final item in list.whereType<Map<String, dynamic>>()) {
      final id = item['albumid'] as num?;
      final name = item['albumname']?.toString() ?? '';
      if (id == null || name.isEmpty) continue;
      var cover = item['imgurl']?.toString();
      if (cover != null) cover = cover.replaceAll('{size}', '400');
      final singer = item['singername']?.toString() ?? '';
      result.add(
        KugouPlaylist(
          id: id.toInt(),
          // 专辑名后面缀上歌手：光看专辑名常常不知道是谁的。
          name: singer.isEmpty ? name : '$name · $singer',
          coverUrl: (cover == null || cover.isEmpty) ? null : cover,
          trackCount: 0,
        ),
      );
    }
    debugPrint('[酷狗] 新碟 ${result.length} 张');
    return result;
  }

  /// 专辑里的歌。
  ///
  /// **路径是单数 `album/song`。** 复数的 `album/songs` 返回
  /// `Access Deny ! No Actions !`（2026-09-16 实测）—— Beans 包里那个字符串
  /// 写的是复数，照抄会踩空。
  Future<List<KugouSong>> albumSongs(int albumId, {int limit = 60}) async {
    final json = await _getJson(
      'https://mobilecdn.kugou.com/api/v3/album/song'
      '?albumid=$albumId&page=1&pagesize=$limit',
    );
    final songs = await _toSongsWithAlbumNames(
      _at(json, ['data', 'info']) as List?,
    );
    debugPrint('[酷狗] 专辑 $albumId 取到 ${songs.length} 首');
    return songs;
  }

  /// 歌手列表。免签名、免登录。
  ///
  /// [type]：0 不限，1 华语，2 欧美，3 日韩，4 其他。
  /// [sextype]：0 不限，1 男，2 女，3 组合。
  /// 不传筛选时保持原来的人气列表。按页取，别一次要太大。
  Future<List<KugouPlaylist>> singerList({
    int limit = 60,
    int type = 0,
    int sextype = 0,
  }) async {
    final result = <KugouPlaylist>[];
    const pageSize = 30;
    for (var page = 1; result.length < limit && page <= 3; page++) {
      final filter = (type == 0 && sextype == 0)
          ? ''
          : '&type=$type&sextype=$sextype';
      final json = await _getJson(
        'https://mobilecdn.kugou.com/api/v3/singer/list'
        '?page=$page&pagesize=$pageSize$filter',
      );
      final list = _at(json, ['data', 'info']) as List? ?? const [];
      var added = 0;
      for (final item in list.whereType<Map<String, dynamic>>()) {
        final id = item['singerid'] as num?;
        final name = item['singername']?.toString() ?? '';
        if (id == null || name.isEmpty) continue;
        var cover = item['imgurl']?.toString();
        if (cover != null) cover = cover.replaceAll('{size}', '400');
        result.add(
          KugouPlaylist(
            id: id.toInt(),
            name: name,
            coverUrl: (cover == null || cover.isEmpty) ? null : cover,
            trackCount: 0,
          ),
        );
        added++;
        if (result.length >= limit) break;
      }
      if (added == 0 || list.length < pageSize) break;
    }
    debugPrint('[酷狗] 歌手 ${result.length} 位 type=$type sex=$sextype');
    return result;
  }

  /// 歌手索引（网关 /ocean/v6/singer/list）：返回按字母分组的结果
  /// （「热门」/ A–Z / #）。[type] 地区、[sextype] 性别 都生效；[hotsize] 是
  /// 「热门」组的人数上限。每组是歌手（singerid / singername / imgurl）。
  Future<Map<String, List<KugouPlaylist>>> singerIndex({
    int type = 0,
    int sextype = 0,
    int hotsize = 200,
  }) async {
    await KugouAuth.instance.ensureLoaded();
    final json = await _gateway(
      '/ocean/v6/singer/list',
      params: {
        'hotsize': '$hotsize',
        'musician': '0',
        'sextype': '$sextype',
        'showtype': '2',
        'type': '$type',
      },
    );
    final data = json['data'];
    final info = data is Map ? data['info'] : null;
    final out = <String, List<KugouPlaylist>>{};
    if (info is! List) return out;
    for (final g in info.whereType<Map>()) {
      final title = '${g['title'] ?? ''}'.trim();
      final singers = g['singer'];
      if (title.isEmpty || singers is! List) continue;
      final list = <KugouPlaylist>[];
      for (final item in singers.whereType<Map>()) {
        final sid = (item['singerid'] as num?)?.toInt();
        final name = '${item['singername'] ?? ''}'.trim();
        if (sid == null || name.isEmpty) continue;
        var cover = '${item['imgurl'] ?? ''}'.trim();
        cover = cover.replaceAll('{size}', '400');
        list.add(
          KugouPlaylist(
            id: sid,
            name: name,
            coverUrl: cover.isEmpty ? null : cover,
            trackCount: 0,
          ),
        );
      }
      if (list.isNotEmpty) out[title] = list;
    }
    return out;
  }

  /// 某个歌手的歌。按页取，一页大约 30。
  Future<List<KugouSong>> singerSongs(int singerId, {int limit = 120}) async {
    final seen = <String>{};
    final songs = <KugouSong>[];
    final pages = (limit / 30).ceil().clamp(1, 4);
    for (var page = 1; page <= pages && songs.length < limit; page++) {
      final json = await _getJson(
        'https://mobilecdn.kugou.com/api/v3/singer/song'
        '?singerid=$singerId&page=$page&pagesize=30',
      );
      final batch = await _toSongsWithAlbumNames(
        _at(json, ['data', 'info']) as List?,
      );
      if (batch.isEmpty) break;
      for (final song in batch) {
        if (seen.add(song.hash)) songs.add(song);
      }
      if (batch.length < 30) break;
    }
    final clipped = songs.length <= limit ? songs : songs.sublist(0, limit);
    debugPrint('[酷狗] 歌手 $singerId 取到 ${clipped.length} 首');
    return clipped;
  }

  /// 每日推荐。**免登录就给 30 首**（2026-09-16 实测，mid 传假设备也照给）。
  ///
  /// 歌在 `data.song_list`，字段是 `hash` / `filename` / `author_name`，
  /// [KugouSong.fromJson] 现成就认。
  Future<List<KugouSong>> dailyRecommend() async {
    final json = await _gateway(
      '/everyday_song_recommend',
      baseUrl: 'https://everydayrec.service.kugou.com',
      params: const {'platform': 'android'},
    );
    final songs = await _toSongsWithAlbumNames(
      _at(json, ['data', 'song_list']) as List?,
    );
    debugPrint('[酷狗] 每日推荐 ${songs.length} 首');
    return songs;
  }

  /// 私人漫游。
  ///
  /// **要登录态**：未登录时一律 `error_code 200101`，而且和参数无关 ——
  /// 2026-09-16 试过六种参数组合（mode / song_pool_id / userid / platform /
  /// area_code 全给上）结果一模一样，所以别再往参数上找原因。
  /// [_baseParams] 登录后会自动带 token / userid，这里不用额外传。
  ///
  /// 响应形状没能预先取到样本（未登录拿不到），所以几个候选键都试；
  /// 真机跑一次看日志里的 `[酷狗] 私人漫游` 就知道命中了哪个。
  Future<List<KugouSong>> personalRadio() async {
    final json = await _gateway(
      '/v2/personal_recommend',
      baseUrl: 'https://persnfm.service.kugou.com',
      params: const {'mode': 'normal', 'song_pool_id': '0'},
    );
    final code = (json['error_code'] as num?)?.toInt();
    if (code != null && code != 0) {
      throw KugouApiException('私人漫游不可用（error_code=$code）', code: code);
    }
    for (final path in const [
      ['data', 'song_list'],
      ['data', 'songs'],
      ['data', 'info'],
      ['data', 'list'],
    ]) {
      final songs = await _toSongsWithAlbumNames(_at(json, path) as List?);
      if (songs.isNotEmpty) {
        debugPrint('[酷狗] 私人漫游 ${songs.length} 首（命中 ${path.join('.')}）');
        return songs;
      }
    }
    // data 直接是数组的情况。用 `is List` 而不是 `as List?` —— 接口在拒绝时
    // 会把 data 填成空字符串（`{"data":"","error_code":200101}`），
    // 强转会抛 TypeError。
    final raw = json['data'];
    final songs = await _toSongsWithAlbumNames(raw is List ? raw : null);
    debugPrint('[酷狗] 私人漫游 ${songs.length} 首（data 非对象形状）');
    return songs;
  }

  /// 榜单内的歌。一页大约 30 首，凑够 [limit] 为止。每页回调一次。
  Future<List<KugouSong>> rankSongs(
    int rankId, {
    int limit = 60,
    void Function(List<KugouSong> soFar)? onPage,
  }) async {
    final seen = <String>{};
    final songs = <KugouSong>[];
    for (var page = 1; page <= 20 && songs.length < limit; page++) {
      final json = await _getJson(
        'https://m.kugou.com/rank/info?rankid=$rankId&page=$page&json=true',
      );
      final rows = _at(json, ['songs', 'list']) as List?;
      final batch = await _toSongsWithAlbumNames(rows);
      if (batch.isEmpty) break;
      for (final song in batch) {
        if (seen.add(song.hash)) songs.add(song);
      }
      onPage?.call(List<KugouSong>.of(songs));
    }
    return songs.length <= limit ? songs : songs.sublist(0, limit);
  }

  /// 首页内容：拿几个热门榜拼一份。
  ///
  /// 8888 是酷狗 TOP500，6666 是飙升榜，31308 是新歌榜 —— 都不需要登录。
  Future<List<KugouSong>> recommendSongs({int limit = 60}) async {
    final seen = <String>{};
    final songs = <KugouSong>[];
    for (final rankId in const [8888, 6666, 31308]) {
      try {
        for (final song in await rankSongs(rankId, limit: 30)) {
          if (seen.add(song.hash)) songs.add(song);
        }
      } on KugouApiException catch (e) {
        debugPrint('[酷狗] 榜单 $rankId 读取失败：${e.message}');
      }
    }
    // 按当天日期做种子：每天换一批，同一天内顺序固定。顺序不稳的话，
    // 点歌时重新拉的那份和屏幕上显示的对不上 —— QQ 那边踩过。
    final now = DateTime.now();
    songs.shuffle(Random(now.year * 10000 + now.month * 100 + now.day));
    return songs.length <= limit ? songs : songs.sublist(0, limit);
  }

  // ---------------------------------------------------------------------
  // 播放地址 / 歌词
  // ---------------------------------------------------------------------

  /// 取播放地址。
  ///
  /// 返回 null 表示这首拿不到 —— 而且是**真的**拿不到：这个接口会给
  /// `status` 和 `error_code`，不像 QQ 那样发一个打不开的死链回来。
  Future<String?> songUrl(
    String hash, {
    String? albumId,
    String? albumAudioId,
  }) async {
    final auth = KugouAuth.instance;
    // 登录后带上 userid / token / vipType：会员曲的地址是按账号发的，
    // 匿名请求拿到的永远是 status=2。key 里的 userid 也要跟着换。
    final userId = auth.isLoggedIn.value ? auth.userId : '0';
    final h = hash.toUpperCase();
    final key = _md5Hex('$h$_playSalt$_appid$_mid$userId');
    final params = <String, String>{
      'cmd': '26',
      'hash': h,
      'behavior': 'play',
      'appid': _appid,
      'pid': '2',
      'mid': _mid,
      'userid': userId,
      'version': _clientver,
      'vipType': '${auth.vipType}',
      'token': auth.isLoggedIn.value ? auth.token : '0',
      'key': key,
      if (albumAudioId != null && albumAudioId.isNotEmpty)
        'album_audio_id': albumAudioId,
      if (albumId != null && albumId.isNotEmpty) 'album_id': albumId,
    };
    final query = params.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    final json = await _getJson(
      'https://trackercdn.kugou.com/i/v2/?$query',
      headers: {
        if (auth.cookieHeader.isNotEmpty) 'Cookie': auth.cookieHeader,
        'dfid': auth.dfid,
        'mid': _mid,
      },
    );

    final status = (json['status'] as num?)?.toInt() ?? 0;
    final code =
        (json['error_code'] ?? json['errcode'] ?? json['code']) as num?;
    final url = _firstUrl([
      json['play_url'],
      json['url'],
      json['play_backup_url'],
      json['backup_url'],
    ]);
    if (url == null) {
      _kugouNoUrlLog.hit('无地址 code=${code?.toInt()}');
      return null;
    }
    return url;
  }

  /// 歌词。两步：先按 hash 搜到 lyric id + accesskey，再下载。
  Future<String?> lyric(String hash, {int durationMs = 0}) async {
    final search = await _getJson(
      'https://krcs.kugou.com/search?ver=1&man=yes&client=mobi'
      '&hash=${Uri.encodeQueryComponent(hash)}&duration=$durationMs',
    );
    final candidates = search['candidates'] as List?;
    if (candidates == null || candidates.isEmpty) return null;
    final first = candidates.whereType<Map<String, dynamic>>().firstOrNull;
    final id = first?['id']?.toString();
    final accessKey = first?['accesskey']?.toString();
    if (id == null || accessKey == null) return null;

    final download = await _getJson(
      'https://lyrics.kugou.com/download?ver=1&client=pc&fmt=lrc'
      '&charset=utf8&id=$id&accesskey=$accessKey',
    );
    final content = download['content'] as String?;
    if (content == null || content.isEmpty) return null;
    try {
      return utf8.decode(base64Decode(content));
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------

  /// 从若干候选字段里挑出第一个能用的地址。
  ///
  /// 酷狗的 `url` 字段**是个数组**（主备两个 CDN），直接 `.toString()` 会得到
  /// `[http://a.mp3, http://b.mp3]` 这么一串 —— 播放器把它当成文件路径，报
  /// 「Cannot open file .../tmp/[http://…, http://…]: No such file」。这就是
  /// 「显示可播 60/60 却一首都开不了」的真正原因，跟权限无关。
  static String? _firstUrl(List<Object?> candidates) {
    for (final value in candidates) {
      if (value is String && value.isNotEmpty) return value;
      if (value is List) {
        for (final item in value) {
          if (item is String && item.isNotEmpty) return item;
        }
      }
    }
    return null;
  }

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
  // 歌单广场
  //
  // 酷狗把这块的 JSON 接口关掉了：`m.kugou.com/plist/index?json=true` 现在
  // 只回一个模板壳（2026-09-16 实测），所以只能抓官网页面。Beans 1.6.6 的
  // 「更换歌单广场接口」就是改成了抓 HTML，下面的正则取自它的包。
  // ---------------------------------------------------------------------

  /// 官网歌单广场页面里的一条：`<li class="s_<specialid>">` + 标题 + gcid + 封面。
  static final RegExp _plazaPattern = RegExp(
    r'<li class="s_(\d+)"[\s\S]*?<a[^>]+title="([^"]+)" '
    r'href="https://www\.kugou\.com/songlist/(gcid_[^/]+)/"'
    r'[\s\S]*?_src="([^"]+)"',
  );

  /// 取纯文本。[_getJson] 会去解析 JSON，抓页面得用这个。
  Future<String> _getText(String url) async {
    final Response<String> response;
    try {
      response = await _dio.get<String>(url);
    } on DioException catch (e) {
      throw KugouApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    if (response.statusCode != 200) {
      throw KugouApiException(
        'HTTP ${response.statusCode}',
        code: response.statusCode,
      );
    }
    return response.data ?? '';
  }

  /// 按标签取歌单。公开目录现在稳定的是年龄：80后 34、90后 35、00后 96。
  /// 歌单分类树（2026-12-14 补）。
  ///
  /// 老的 `mobilecdn /api/v3/tag/list` 只剩「年龄」一组可用，其他组的 children
  /// 全是空的。这里换到网关的 `/pubsongs/v1/get_tags_by_type`（参考
  /// MakcRe/KuGouMusicApi），能拿到完整的「场景 / 心情 / 主题 / 语言 / 风格…」
  /// 及每个分类的 tag_id，拿到的 tag_id 直接当 `categoryid` 给歌单接口用。
  Future<Map<String, List<({int id, String name})>>> playlistTagGroups() async {
    await KugouAuth.instance.ensureLoaded();
    final json = await _gateway(
      '/pubsongs/v1/get_tags_by_type',
      method: 'POST',
      std: true,
      data: {'tag_type': 'collection', 'tag_id': 0, 'source': 3},
      headers: {'Content-Type': 'application/json'},
    );
    final data = json['data'];
    if (data is! List) return const {};
    final out = <String, List<({int id, String name})>>{};
    for (final g in data.whereType<Map>()) {
      final group = '${g['tag_name'] ?? ''}'.trim();
      final sons = g['son'];
      if (group.isEmpty || sons is! List) continue;
      final tags = <({int id, String name})>[];
      for (final s in sons.whereType<Map>()) {
        final id = int.tryParse('${s['tag_id'] ?? ''}');
        final name = '${s['tag_name'] ?? ''}'.trim();
        if (id == null || name.isEmpty) continue;
        tags.add((id: id, name: name));
      }
      if (tags.isNotEmpty) out[group] = tags;
    }
    return out;
  }

  /// 按分类（tag_id）取歌单。走 `/v2/special_recommend`，要带
  /// `x-router: specialrec.service.kugou.com` 头，返回在 `data.special_list`。
  Future<List<KugouPlaylist>> specialRecommendPlaylists(
    int tagId, {
    int limit = 60,
  }) async {
    await KugouAuth.instance.ensureLoaded();
    final auth = KugouAuth.instance;
    final out = <KugouPlaylist>[];
    final seen = <int>{};
    for (var page = 1; out.length < limit && page <= 20; page++) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final json = await _gateway(
        '/v2/special_recommend',
        method: 'POST',
        std: true,
        data: {
          'appid': _appid,
          'mid': auth.mid,
          'clientver': _clientver,
          'platform': 'android',
          'clienttime': now,
          'module_id': 1,
          'page': page,
          'pagesize': 30,
          'key': _md5Hex('$_appid$_stdSignKey$_clientver$now'),
          'special_recommend': {
            'withtag': 1,
            'withsong': 0,
            'sort': 1,
            'ugc': 1,
            'is_selected': 0,
            'withrecommend': 1,
            'area_code': 1,
            'categoryid': tagId,
          },
          'req_multi': 1,
          'retrun_min': 5,
          'return_special_falg': 1,
        },
        headers: {
          'Content-Type': 'application/json',
          'x-router': 'specialrec.service.kugou.com',
        },
      );
      final data = json['data'];
      final list = (data is Map ? data['special_list'] : null) as List?;
      if (list == null || list.isEmpty) break;
      var added = 0;
      for (final item in list.whereType<Map>()) {
        final id = int.tryParse('${item['specialid'] ?? ''}');
        final name = '${item['specialname'] ?? ''}'.trim();
        if (id == null || name.isEmpty || !seen.add(id)) continue;
        // 封面是模板 URL：http://c1.kgimg.com/custom/{size}/...jpg
        // 不把 {size} 换掉的话请求到的是字面量 "{size}"，App 里就是「有歌单没封面」。
        // 别处（榜单/广场/歌手）都做了这步，只有这里漏了。
        var cover = '${item['imgurl'] ?? ''}'.trim();
        if (cover.isEmpty) cover = '${item['flexible_cover'] ?? ''}'.trim();
        if (cover.isEmpty) cover = '${item['img_cover'] ?? ''}'.trim();
        cover = cover.replaceAll('{size}', '400');
        out.add(
          KugouPlaylist(
            id: id,
            name: name,
            coverUrl: cover.isEmpty ? null : cover,
            trackCount:
                int.tryParse(
                  '${item['songcount'] ?? item['song_count'] ?? ''}',
                ) ??
                0,
          ),
        );
        added++;
        if (out.length >= limit) break;
      }
      if (added == 0) break;
    }
    debugPrint('[酷狗] 分类歌单 $tagId ${out.length} 个');
    return out;
  }

  Future<List<KugouPlaylist>> categoryPlaylists(
    int categoryId, {
    int limit = 600,
  }) async {
    final out = <KugouPlaylist>[];
    final seen = <int>{};
    for (var page = 1; out.length < limit && page <= 20; page++) {
      final json = await _getJson(
        'https://mobilecdn.kugou.com/api/v3/category/special'
        '?categoryid=$categoryId&page=$page&pagesize=30&plat=0',
      );
      final info = _at(json, ['data', 'info']) as List? ?? const [];
      if (info.isEmpty) break;
      final added = _addSpecials(out, seen, info, limit);
      if (added == 0 || info.length < 30) break;
    }
    debugPrint('[酷狗] 分类歌单 $categoryId ${out.length} 个');
    return out;
  }

  int _addSpecials(
    List<KugouPlaylist> out,
    Set<int> seen,
    List<dynamic> info,
    int limit,
  ) {
    var added = 0;
    for (final item in info.whereType<Map<String, dynamic>>()) {
      final id = item['specialid'] as num?;
      final name = item['specialname']?.toString().trim() ?? '';
      if (id == null || name.isEmpty || !seen.add(id.toInt())) continue;
      var cover = item['imgurl']?.toString();
      if (cover != null) cover = cover.replaceAll('{size}', '400');
      final songs = item['songcount'];
      final count = songs is num ? songs.toInt() : int.tryParse('$songs') ?? 0;
      out.add(
        KugouPlaylist(
          id: id.toInt(),
          name: name,
          coverUrl: (cover == null || cover.isEmpty) ? null : cover,
          trackCount: count,
        ),
      );
      added++;
      if (out.length >= limit) break;
    }
    return added;
  }

  /// 歌单广场。免登录。
  ///
  /// 手机站 `plist/index` 一页 30 个，推荐广场一共 600。这里按 [limit] 翻页。
  /// JSON 拿不到再抓官网 HTML。
  ///
  /// [already] / [startPage] 用来接着上次已经拿到的页继续翻，不必从第 1 页重打。
  /// [onUpdate] 每多一页回调一次（含 [already]），调用方可以先把首屏画出来。
  /// 返回的 `complete` 为 false 表示中间某页失败，列表还能再续。
  Future<({List<KugouPlaylist> items, bool complete})> plazaPlaylists({
    int limit = 30,
    int startPage = 1,
    List<KugouPlaylist> already = const [],
    void Function(List<KugouPlaylist> soFar)? onUpdate,
  }) async {
    try {
      final fromJson = await _plazaFromJson(
        limit,
        startPage: startPage,
        already: already,
        onUpdate: onUpdate,
      );
      if (fromJson.items.isNotEmpty) return fromJson;
    } on KugouApiException catch (e) {
      debugPrint('[酷狗] 歌单 JSON 失败，回落网页：${e.message}');
    }
    if (already.isNotEmpty) {
      return (items: already, complete: false);
    }
    final html = await _plazaFromHtml(limit);
    if (html.isNotEmpty) onUpdate?.call(html);
    return (items: html, complete: html.isNotEmpty);
  }

  /// 一页广场。`info == null` 表示这次请求失败，空列表表示翻到头了。
  ///
  /// 失败不能伪装成空列表：调用方会把空列表当成「后面没有了」停掉，
  /// 并发时只要某一页超时，整张广场就被截断。
  Future<(int, List<dynamic>?)> _loadPlazaPage(int page) async {
    try {
      final json = await _getJson(
        'https://m.kugou.com/plist/index?json=true&page=$page',
      );
      final info =
          (_at(json, ['plist', 'list', 'info']) as List?) ?? const <dynamic>[];
      return (page, info);
    } catch (e) {
      debugPrint('[酷狗] 歌单广场第 $page 页失败：$e');
      return (page, null);
    }
  }

  int _appendPlazaPage(
    List<KugouPlaylist> out,
    Set<int> seen,
    List<dynamic> info,
    int limit,
  ) {
    var added = 0;
    for (final item in info.whereType<Map<String, dynamic>>()) {
      final id = item['specialid'] as num?;
      final name = item['specialname']?.toString() ?? '';
      if (id == null || name.isEmpty || !seen.add(id.toInt())) continue;
      var cover = item['imgurl']?.toString();
      if (cover != null) cover = cover.replaceAll('{size}', '400');
      final tracks = item['songcount'];
      out.add(
        KugouPlaylist(
          id: id.toInt(),
          name: name,
          coverUrl: (cover == null || cover.isEmpty) ? null : cover,
          trackCount: tracks is num ? tracks.toInt() : 0,
        ),
      );
      added++;
      if (out.length >= limit) break;
    }
    return added;
  }

  Future<({List<KugouPlaylist> items, bool complete})> _plazaFromJson(
    int limit, {
    int startPage = 1,
    List<KugouPlaylist> already = const [],
    void Function(List<KugouPlaylist> soFar)? onUpdate,
  }) async {
    final result = <KugouPlaylist>[...already];
    final seen = <int>{for (final p in result) p.id};
    // 一页大约 180KB（里面嵌了每张歌单的歌曲摘要）。一次并发 5 页时，
    // 首屏要等这一批里最慢的那页，20 页全部到齐界面才停转圈；
    // 用户中途退出，已下到的页也没留下，再进来又从第 1 页重打。
    // 第 1 页单独拉，拿到就回调；后面每次 2 页，失败重试一次，
    // 仍失败就停在已有的结果上，不当成「广场到头了」。
    const pageSize = 30;
    var page = startPage < 1 ? 1 : startPage;
    var first = result.isEmpty;
    // complete 只表示广场翻到头了。调用方只要 30 个时停下来，
    // 不能记成「已经全了」，否则歌单页会永远停在第一页。
    var complete = false;
    var failed = false;
    while (result.length < limit && page <= 20) {
      final width = first ? 1 : 2;
      first = false;
      final end = min(page + width, 21);
      final batch = await Future.wait([
        for (var p = page; p < end; p++) _loadPlazaPage(p),
      ]);
      batch.sort((a, b) => a.$1.compareTo(b.$1));
      var halt = false;
      for (final (p, info) in batch) {
        final rows = info ?? (await _loadPlazaPage(p)).$2;
        if (rows == null) {
          failed = true;
          halt = true;
          break;
        }
        if (rows.isEmpty) {
          complete = true;
          halt = true;
          break;
        }
        final added = _appendPlazaPage(result, seen, rows, limit);
        onUpdate?.call(List<KugouPlaylist>.of(result));
        if (added == 0 || rows.length < pageSize) {
          complete = true;
          halt = true;
          break;
        }
        if (result.length >= limit) {
          halt = true;
          break;
        }
      }
      if (halt) break;
      page = end;
    }
    if (!failed && page > 20) complete = true;
    debugPrint('[酷狗] 歌单广场 ${result.length} 个（JSON${complete ? '' : '，未完'}）');
    return (items: result, complete: complete);
  }

  Future<List<KugouPlaylist>> _plazaFromHtml(int limit) async {
    final html = await _getText('https://www.kugou.com/yy/html/special.html');
    final result = <KugouPlaylist>[];
    final seen = <int>{};
    for (final m in _plazaPattern.allMatches(html)) {
      final id = int.tryParse(m.group(1) ?? '');
      final name = _unescapeHtml(m.group(2) ?? '').trim();
      if (id == null || name.isEmpty || !seen.add(id)) continue;
      final cover = m.group(4)?.trim();
      result.add(
        KugouPlaylist(
          id: id,
          name: name,
          coverUrl: (cover == null || cover.isEmpty) ? null : cover,
          // 页面上不带歌曲数，点进去才知道。
          trackCount: 0,
        ),
      );
      if (result.length >= limit) break;
    }
    // 成功也要留一行：只在失败时打日志的话，「解析成功」和「压根没调用」
    // 在日志里长得一模一样，上次就只能靠人眼去 App 里确认。
    debugPrint(
      '[酷狗] 歌单广场 ${result.length} 个'
      '（页面 ${html.length ~/ 1024}KB，正则命中 ${_plazaPattern.allMatches(html).length}）',
    );
    return result;
  }

  /// 歌单广场里某个歌单的歌。
  ///
  /// 走免签名的 mobilecdn 老接口（和搜索同一家主机），不需要 dfid。
  /// 一页 30 首，翻到够为止。
  Future<List<KugouSong>> specialSongs(
    int specialId, {
    int limit = 500,
    void Function(List<KugouSong> soFar)? onPage,
  }) async {
    final seen = <String>{};
    final songs = <KugouSong>[];
    for (var page = 1; page <= 20 && songs.length < limit; page++) {
      final json = await _getJson(
        'https://mobilecdn.kugou.com/api/v3/special/song'
        '?specialid=$specialId&page=$page&pagesize=30',
      );
      final batch = await _toSongsWithAlbumNames(
        _at(json, ['data', 'info']) as List?,
      );
      if (batch.isEmpty) break;
      for (final song in batch) {
        if (seen.add(song.hash)) songs.add(song);
      }
      onPage?.call(List<KugouSong>.of(songs));
      if (batch.length < 30) break;
    }
    debugPrint('[酷狗] 广场歌单 $specialId 取到 ${songs.length} 首');
    return songs.length <= limit ? songs : songs.sublist(0, limit);
  }

  /// 歌单标题是从 HTML 属性里抠出来的，实体得还原。
  static String _unescapeHtml(String input) => input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');

  // ---------------------------------------------------------------------
  // 网关：签名请求 / 扫码登录 / 云端歌单
  //
  // 上面那些接口全是免登录的纯 GET 老接口，这一段不一样：走 gateway，
  // 参数要按 key 排序拼起来算 MD5 签名，登录后还要带 Cookie。
  // ---------------------------------------------------------------------

  Map<String, String> _baseParams({bool std = false}) {
    final auth = KugouAuth.instance;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return {
      'dfid': auth.dfid,
      'mid': auth.mid,
      'uuid': '-',
      'appid': std ? _appid : _gwAppid,
      'clientver': std ? _clientver : _gwClientver,
      'clienttime': '$now',
      if (auth.isLoggedIn.value) 'token': auth.token,
      if (auth.isLoggedIn.value) 'userid': auth.userId,
    };
  }

  /// 签名 = MD5(key + 按字段名排序拼接的 params + body + key)。
  /// 网页端那套（[web] 为 true）不把 body 算进去。
  static String _signature(
    Map<String, String> params,
    String body, {
    required bool web,
    bool std = false,
  }) {
    final key = web ? _webSignKey : (std ? _stdSignKey : _androidSignKey);
    final sorted = params.keys.toList()..sort();
    final joined = sorted.map((k) => '$k=${params[k]}').join();
    return _md5Hex('$key$joined${web ? '' : body}$key');
  }

  Future<Map<String, dynamic>> _gateway(
    String path, {
    String? baseUrl,
    String method = 'GET',
    bool web = false,
    bool std = false,
    Map<String, String> params = const {},
    Map<String, dynamic>? data,
    String? textBody,
    Map<String, dynamic> Function(Uint8List bytes)? decodeBytes,
    Map<String, String> headers = const {},
  }) async {
    final auth = KugouAuth.instance;
    final all = _baseParams(std: std)..addAll(params);
    // 签名要把请求体原文算进去：JSON 是 jsonEncode 的结果，[textBody] 就是它本身
    // （设备注册发的是 base64 文本 —— 以前发原始字节、签名里没有 body，服务端一律 20006）。
    final bodyText = textBody ?? (data == null ? '' : jsonEncode(data));
    final body = textBody != null || data != null
        ? utf8.encode(bodyText)
        : null;
    all['signature'] = _signature(all, bodyText, web: web, std: std);
    final query = all.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    final merged = <String, String>{
      'User-Agent': _androidUa,
      'kg-rc': '1',
      'kg-thash': '5d816a0',
      'kg-rec': '1',
      'kg-rf': 'B9EDA08A64250DEFFBCADDEE00F8F25F',
      'dfid': auth.dfid,
      'mid': auth.mid,
      'clienttime': all['clienttime'] ?? '',
      if (auth.cookieHeader.isNotEmpty) 'Cookie': auth.cookieHeader,
      ...headers,
    };
    final url = '${baseUrl ?? _gatewayBase}$path?$query';
    if (method == 'GET') return _getJson(url, headers: merged);
    // 文本 body 按字节走 Stream：直接把 Uint8List 交给 dio 不保险，非 JSON 的
    // Content-Type 下它会 `data.toString()`，发出去成了「[123, 34, ...]」字面量。
    final payload = textBody == null
        ? body
        : Stream<List<int>>.fromIterable([body!]);
    if (textBody != null) merged['Content-Length'] = '${body!.length}';
    if (decodeBytes != null) {
      // 设备注册成功时回的是 AES 密文（二进制），按文本收会被 UTF-8 解坏
      final Response<List<int>> response;
      try {
        response = await _dio.post<List<int>>(
          url,
          data: payload,
          options: Options(headers: merged, responseType: ResponseType.bytes),
        );
      } on DioException catch (e) {
        throw KugouApiException('网络请求失败：${e.message ?? e.type.name}');
      }
      return decodeBytes(Uint8List.fromList(response.data ?? const []));
    }
    final Response<String> response;
    try {
      response = await _dio.post<String>(
        url,
        data: payload,
        options: Options(headers: merged),
      );
    } on DioException catch (e) {
      throw KugouApiException('网络请求失败：${e.message ?? e.type.name}');
    }
    final decoded = jsonDecode(response.data ?? '{}');
    if (decoded is! Map<String, dynamic>) {
      throw KugouApiException('响应格式异常');
    }
    return decoded;
  }

  /// 生成登录二维码。返回的 key 既是轮询凭据，也是二维码里的内容。
  Future<String> qrKey() async {
    await KugouAuth.instance.ensureLoaded();
    final json = await _gateway(
      '/v2/qrcode',
      baseUrl: _loginBase,
      web: true,
      params: {
        'appid': _qrAppid,
        'type': '1',
        'plat': '4',
        'qrcode_txt':
            'https://h5.kugou.com/apps/loginQRCode/html/index.html'
            '?appid=$_gwAppid&',
        'srcappid': _qrSrcAppid,
      },
      headers: {'User-Agent': _browserUa, 'x-router': 'login-user.kugou.com'},
    );
    final key = _deepString(json, const ['qrcode', 'key']);
    if (key.isEmpty) throw KugouApiException('二维码生成失败');
    return key;
  }

  /// 轮询扫码结果。
  Future<KugouScanResult> pollQr(String key) async {
    final json = await _gateway(
      '/v2/get_userinfo_qrcode',
      baseUrl: _loginBase,
      web: true,
      params: {
        'plat': '4',
        'appid': _gwAppid,
        'srcappid': _qrSrcAppid,
        'qrcode': key,
      },
      headers: {'User-Agent': _browserUa, 'x-router': 'login-user.kugou.com'},
    );
    final token = _deepString(json, const [
      'token',
      'user_token',
      'access_token',
    ]);
    final userId = _digits(
      _deepString(json, const ['userid', 'user_id', 'uid', 'kugouid']),
    );
    if (token.isEmpty || userId.isEmpty) {
      // 状态码：1 等待扫码，2 已扫待确认，3 已过期。
      final status = _deepInt(json, const ['status']);
      if (status == 2) return const KugouScanResult(KugouScanState.scanned);
      if (status == 3) return const KugouScanResult(KugouScanState.expired);
      return const KugouScanResult(KugouScanState.waiting);
    }
    final nick = _deepString(json, const [
      'nickname',
      'nick',
      'username',
      'uname',
    ]);
    final avatar = _deepString(json, const ['pic', 'avatar', 'img']);
    final vip = _deepInt(json, const [
      'vip_type',
      'vipType',
      'viptype',
      'is_vip',
    ]);
    await KugouAuth.instance.saveLogin(
      userId: userId,
      token: token,
      nickname: nick,
      avatar: avatar,
      vipType: vip,
    );
    // 注册设备**不能**挡在登录结果前面：轮询是 2 秒一次的定时器，await 在这里
    // 会让扫完码干等，前一发卡着时后一发照样进来，注册被重复触发好几次。
    // dfid 是设备级的，已经有了（免登录时注册过）就不用再注册。
    if (!KugouAuth.instance.hasDfid) unawaited(registerDevice());
    return KugouScanResult(
      KugouScanState.success,
      nickname: nick.isEmpty ? '酷狗用户 $userId' : nick,
    );
  }

  /// 注册设备换 dfid。
  ///
  /// 会员曲的取址接口认这个值，免登录也能注册（uid 0、token 空）。
  /// 这是整个酷狗接入里唯一需要真加密的地方：设备画像用随机口令做 AES-CBC，
  /// 口令本身再用酷狗的 RSA 公钥加密后放进 query。
  ///
  /// 照 MakcRe/KuGouMusicApi 的 register_dev 逐项对齐（2026-11-11 用 Node 探针实测）：
  /// - 接口 `/risk/v3/r_register_dev`；
  /// - 请求体是 AES 密文的 **base64 文本**，并且**算进签名**（以前发原始字节、
  ///   签名不含 body，服务端一律 `error_code 20006`）；
  /// - 设备画像 31 个字段一个不少（各传感器「有没有 + 值」成对出现）；
  /// - 成功时回的是**用同一口令 AES 加密的二进制**，要解密才看得到 dfid；
  ///   失败时是明文 JSON。
  /// - 同一 IP 短时间内连着注册，后面几次会回 `status 1` 但 `data: []`，不是参数错。
  Future<void> registerDevice() async {
    final auth = KugouAuth.instance;
    await auth.ensureLoaded();
    try {
      final rand = Random.secure();
      const pool = 'abcdefghijklmnopqrstuvwxyz0123456789';
      final aesKey = List.generate(
        6,
        (_) => pool[rand.nextInt(pool.length)],
      ).join();
      final guid = auth.guid;
      final profile = <String, Object>{
        'availableRamSize': 4983533568,
        'availableRomSize': 48114719,
        'availableSDSize': 48114717,
        'basebandVer': '',
        'batteryLevel': 100,
        'batteryStatus': 3,
        'brand': 'Redmi',
        'buildSerial': 'unknown',
        'device': 'marble',
        'imei': guid,
        'imsi': '',
        'manufacturer': 'Xiaomi',
        'uuid': guid,
        for (final sensor in const [
          'accelerometer',
          'gravity',
          'gyroscope',
          'light',
          'magnetic',
          'orientation',
          'pressure',
          'step_counter',
          'temperature',
        ]) ...{sensor: false, '${sensor}Value': ''},
      };
      final encrypted = _aesCbcEncrypt(
        Uint8List.fromList(utf8.encode(jsonEncode(profile))),
        aesKey,
      );
      final p = utf8.encode(
        jsonEncode({
          'aes': aesKey,
          'uid': int.tryParse(auth.userId) ?? 0,
          'token': auth.token,
        }),
      );
      final rsa = _rsaEncrypt(Uint8List.fromList(p));
      final json = await _gateway(
        '/risk/v3/r_register_dev',
        baseUrl: _userService,
        method: 'POST',
        params: {'part': '1', 'platid': '1', 'p': _hex(rsa)},
        textBody: base64Encode(encrypted),
        headers: {'Content-Type': 'text/plain;charset=UTF-8'},
        decodeBytes: (bytes) => _decodeRegisterReply(bytes, aesKey),
      );
      final dfid = _deepString(json, const ['dfid']);
      if (dfid.isEmpty) {
        debugPrint('[酷狗] 设备注册返回：$json');
      }
      await auth.saveDfid(dfid);
      debugPrint('[酷狗] 设备注册：dfid=${dfid.isEmpty ? '未返回' : '已获取'}');
    } catch (e) {
      // 拿不到 dfid 只影响会员曲成功率，不该让登录整个失败。
      debugPrint('[酷狗] 设备注册失败：$e');
    }
  }

  /// 设备注册的回包：失败是明文 JSON，成功是 AES 密文（同一口令）。
  static Map<String, dynamic> _decodeRegisterReply(
    Uint8List bytes,
    String aesKey,
  ) {
    String text;
    final head = bytes.isEmpty ? 0 : bytes.first;
    if (head == 0x7B) {
      text = utf8.decode(bytes, allowMalformed: true);
    } else {
      text = utf8.decode(_aesCbcDecrypt(bytes, aesKey), allowMalformed: true);
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw KugouApiException('设备注册回包格式异常');
    }
    return decoded;
  }

  /// 没有 dfid 时补注册一次（登不登录都注册，免登录也要用）。
  ///
  /// 以前只在扫码成功那一刻注册，那次失败了就一直空着，除非用户想起来
  /// 退出重登 —— 没道理要用户猜。
  Future<void> ensureDeviceRegistered() async {
    final auth = KugouAuth.instance;
    await auth.ensureLoaded();
    if (auth.hasDfid) return;
    if (auth.dfidRecentlyFailed) return;
    await registerDevice();
  }

  DateTime? _lastDfidRetry;

  /// 缺 dfid 时补一次设备注册，10 分钟内只补一次。
  ///
  /// 会员曲的取址接口认 dfid；没有它官方那条路等于白跑（一律 20018）。
  /// 注册失败多半是酷狗按 IP 限流（回 `data: []`），隔一会儿补一发比开机
  /// 死磕一次有效，也不能补太勤 —— 越补越被限。
  Future<void> retryDfidIfMissing() async {
    final auth = KugouAuth.instance;
    await auth.ensureLoaded();
    if (auth.hasDfid) return;
    final last = _lastDfidRetry;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(minutes: 10)) {
      return;
    }
    _lastDfidRetry = DateTime.now();
    await registerDevice();
  }

  /// 同一份云端歌单的并发请求合并成一次。
  ///
  /// 首次进歌单页时 SongsPage 和 HomePage 会同时各拉一遍，日志里「云端歌单
  /// 5 个」连着出现两次、间隔 15ms —— 白跑一趟网络。合并逻辑见 [InFlight]。
  final InFlight<List<KugouPlaylist>> _playlistsInflight = InFlight();

  /// 登录用户的云端歌单（含「我喜欢」）。
  Future<List<KugouPlaylist>> userPlaylists({int limit = 50}) =>
      _playlistsInflight.run(
        '$limit:${KugouAuth.instance.userId}',
        () => _fetchPlaylists(limit: limit),
      );

  Future<List<KugouPlaylist>> _fetchPlaylists({int limit = 50}) async {
    final auth = KugouAuth.instance;
    if (!auth.isLoggedIn.value) return const [];
    final json = await _gateway(
      '/v7/get_all_list',
      method: 'POST',
      params: {
        'total_ver': '979',
        'type': '2',
        'page': '1',
        'pagesize': '200',
        'userid': auth.userId,
        'token': auth.token,
      },
      data: {
        'total_ver': 979,
        'type': 2,
        'page': 1,
        'pagesize': 200,
        'userid': int.tryParse(auth.userId) ?? 0,
        'token': auth.token,
      },
      headers: const {
        'x-router': 'cloudlist.service.kugou.com',
        'Content-Type': 'application/json',
      },
    );
    final raw = _deepList(json, const [
      'lists',
      'list',
      'info',
      'listinfo',
      'collection_list',
      'playlist',
    ]);
    final result = <KugouPlaylist>[];
    final seen = <int>{};
    for (final item in raw.whereType<Map>()) {
      final id = _numOf(item, const ['listid', 'id', 'specialid']);
      if (id <= 0 || !seen.add(id)) continue;
      final name = _strOf(item, const ['name', 'listname', 'specialname']);
      final cover = _strOf(item, const [
        'pic',
        'img',
        'list_pic',
        'cover',
      ]).replaceAll('{size}', '400');
      result.add(
        KugouPlaylist(
          id: id,
          name: name.isEmpty ? '酷狗歌单' : name,
          coverUrl: cover.isEmpty ? null : cover,
          trackCount: _numOf(item, const ['count', 'song_count', 'total']),
        ),
      );
      if (result.length >= limit) break;
    }
    debugPrint(
      '[酷狗] 云端歌单 ${result.length} 个：'
      '${result.map((p) => '${p.id}/${p.name}').join(', ')}',
    );
    return result;
  }

  /// 云端歌单里的歌。分页拉，一页 200。
  /// 同一张歌单的并发请求合并成一次（理由同 [userPlaylists]）。
  final InFlight<List<KugouSong>> _playlistSongsInflight = InFlight();

  Future<List<KugouSong>> userPlaylistSongs(int listId, {int limit = 300}) =>
      _playlistSongsInflight.run(
        '$listId:$limit',
        () => _fetchPlaylistSongs(listId, limit: limit),
      );

  Future<List<KugouSong>> _fetchPlaylistSongs(
    int listId, {
    int limit = 300,
  }) async {
    final auth = KugouAuth.instance;
    if (!auth.isLoggedIn.value) return const [];
    final all = <Map<String, dynamic>>[];
    for (var page = 1; page <= 5; page++) {
      final json = await _gateway(
        '/v4/get_list_all_file',
        method: 'POST',
        params: {
          'listid': '$listId',
          'page': '$page',
          'pagesize': '200',
          'userid': auth.userId,
          'token': auth.token,
        },
        data: {
          'listid': '$listId',
          'page': page,
          'pagesize': 200,
          'area_code': 1,
          'show_relate_goods': 0,
          'allplatform': 1,
          'show_cover': 1,
          'type': 0,
          'userid': int.tryParse(auth.userId) ?? 0,
          'token': auth.token,
        },
        headers: const {
          'x-router': 'cloudlist.service.kugou.com',
          'Content-Type': 'application/json',
        },
      );
      final rows = _deepList(json, const [
        'songs',
        'songlist',
        'list',
        'info',
        'files',
      ]);
      all.addAll(rows.whereType<Map<String, dynamic>>());
      if (rows.length < 200 || all.length >= limit) break;
    }
    debugPrint('[酷狗] 歌单 $listId 共 ${all.length} 首');
    return _toSongsWithAlbumNames(all.take(limit).toList());
  }

  /// 「我喜欢」那张特殊歌单的 listid。
  ///
  /// 酷狗**没有独立的收藏接口** —— 收藏一首歌就是往「我喜欢」这个歌单里加歌
  /// （KuGouMusicApi 里也找不到 favorite/love 之类的写模块，只有 add_song）。
  /// 所以红心和「添加到歌单」共用 [addSongsToPlaylist]，区别只是 listid。
  Future<int?> favoritePlaylistId() async {
    final lists = await userPlaylists(limit: 200);
    for (final p in lists) {
      if (p.name == '我喜欢') return p.id;
    }
    return null;
  }

  /// 往云端歌单加歌。
  ///
  /// 端点与载荷照 KuGouMusicApi 的 `playlist_tracks_add`：
  /// `POST /cloudlist.service/v6/add_song`，**android 签名**——跟 [userPlaylists]
  /// 用的是同一套 [_gateway]，不是 `/playlist/sort` 那类要 RSA+AES 的新协议。
  Future<void> addSongsToPlaylist(
    int listId,
    List<KugouAddSongRef> songs,
  ) async {
    final auth = KugouAuth.instance;
    if (!auth.isLoggedIn.value) {
      throw KugouApiException('请先登录酷狗音乐');
    }
    if (songs.isEmpty) return;
    final clienttime = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final json = await _gateway(
      '/cloudlist.service/v6/add_song',
      method: 'POST',
      params: {
        'last_time': '$clienttime',
        'last_area': 'gztx',
        'userid': auth.userId,
        'token': auth.token,
      },
      data: {
        'userid': int.tryParse(auth.userId) ?? 0,
        'token': auth.token,
        'listid': listId,
        'list_ver': 0,
        'type': 0,
        'slow_upload': 1,
        'scene': 'false;null',
        'data': [
          for (final s in songs)
            {
              'number': 1,
              'name': s.name,
              'hash': s.hash,
              'size': 0,
              'sort': 0,
              'timelen': 0,
              'bitrate': 0,
              'album_id': s.albumId,
              'mixsongid': s.mixSongId,
            },
        ],
      },
      headers: const {'Content-Type': 'application/json'},
    );

    // 返回体字段不太稳定：成功一般是 status=1 / errcode=0。
    // 两个都读不到就当成功（别因为解析口径把真的成功报成失败）。
    final status = json['status'];
    final errcode = json['errcode'] ?? json['error_code'];
    final ok =
        (status is int ? status == 1 : status == null) &&
        (errcode is int ? errcode == 0 : errcode == null);
    if (!ok) {
      final msg = _strOf(json, const ['error', 'errmsg', 'msg', 'error_msg']);
      throw KugouApiException(
        msg.isEmpty ? '酷狗返回失败（status=$status errcode=$errcode）' : msg,
        code: errcode is int ? errcode : null,
      );
    }
    debugPrint('[酷狗] 已加入歌单 $listId：${songs.length} 首');
  }

  // ------------------------- 网关用到的小工具 -------------------------

  static Uint8List _aesCbcEncrypt(Uint8List input, String password) {
    // key / iv 取 md5(口令) 那个**十六进制字符串**的前 16 和后 16 个字符的
    // ASCII 字节 —— 不是它代表的 16 字节摘要，也不是零填充。
    final digest = _md5Hex(password);
    final key = Uint8List.fromList(utf8.encode(digest.substring(0, 16)));
    final iv = Uint8List.fromList(utf8.encode(digest.substring(16)));
    final cipher = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    cipher.init(
      true,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv),
        null,
      ),
    );
    return cipher.process(input);
  }

  static Uint8List _aesCbcDecrypt(Uint8List input, String password) {
    final digest = _md5Hex(password);
    final key = Uint8List.fromList(utf8.encode(digest.substring(0, 16)));
    final iv = Uint8List.fromList(utf8.encode(digest.substring(16)));
    final cipher = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    cipher.init(
      false,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv),
        null,
      ),
    );
    return cipher.process(input);
  }

  /// 酷狗的 RSA 公钥模数（1024 位）。公开信息，不是密钥。
  static final BigInt _rsaModulus = BigInt.parse(
    'c40a2d0da76511f3bb1cc2bbd3afbd8bea83b4d6b05b6c13eb8920c53f1af767'
    '9b32ba0d0edb843240ef1b836efed3ee240734c14c1399fd6594d16af22f5252'
    '5d14d72e0155c6dcc8638d4f7bb94f3a0b1f4c29f991972f2a160a25eb0a9e72'
    '4336be7f69bbd319ffab1c6dd8470b021dc434f3faba89f4a2a01b33bdbdd08b',
    radix: 16,
  );

  static Uint8List _rsaEncrypt(Uint8List input) {
    final engine = pc.PKCS1Encoding(pc.RSAEngine());
    engine.init(
      true,
      pc.PublicKeyParameter<pc.RSAPublicKey>(
        pc.RSAPublicKey(_rsaModulus, BigInt.from(65537)),
      ),
    );
    return engine.process(input);
  }

  static String _hex(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static String _digits(String input) => input.replaceAll(RegExp('[^0-9]'), '');

  /// 酷狗的返回层级不固定（data / info / 顶层都可能），按字段名深搜。
  static String _deepString(Object? node, List<String> names) {
    final found = _deepFind(node, names, 0);
    return found == null ? '' : found.toString();
  }

  static int _deepInt(Object? node, List<String> names) {
    final found = _deepFind(node, names, 0);
    if (found is num) return found.toInt();
    return int.tryParse('$found') ?? 0;
  }

  /// 找出第一个**非空**的同名数组。
  ///
  /// 不能用 [_deepFind]：酷狗的返回里常常同时有 `"songs": []` 和真正装着
  /// 数据的 `data.info`，撞上前者就直接空手而归了。
  static List<Object?> _deepList(Object? node, List<String> names) {
    if (node is Map) {
      for (final name in names) {
        final value = node[name];
        if (value is List && value.isNotEmpty) return value;
      }
      for (final value in node.values) {
        final found = _deepList(value, names);
        if (found.isNotEmpty) return found;
      }
    } else if (node is List) {
      for (final value in node) {
        final found = _deepList(value, names);
        if (found.isNotEmpty) return found;
      }
    }
    return const [];
  }

  static Object? _deepFind(Object? node, List<String> names, int depth) {
    if (depth > 6) return null;
    if (node is Map) {
      for (final name in names) {
        final value = node[name];
        if (value != null && value != '' && value != 0) return value;
      }
      for (final value in node.values) {
        final found = _deepFind(value, names, depth + 1);
        if (found != null) return found;
      }
    } else if (node is List) {
      for (final value in node) {
        final found = _deepFind(value, names, depth + 1);
        if (found != null) return found;
      }
    }
    return null;
  }

  static int _numOf(Map<Object?, Object?> raw, List<String> names) {
    for (final name in names) {
      final value = raw[name];
      if (value is num) return value.toInt();
      final parsed = int.tryParse('${value ?? ''}');
      if (parsed != null) return parsed;
    }
    return 0;
  }

  static String _strOf(Map<Object?, Object?> raw, List<String> names) {
    for (final name in names) {
      final value = raw[name];
      if (value != null && '$value'.isNotEmpty) return '$value';
    }
    return '';
  }

  /// 专辑名缓存（album_id → album_name）。榜单 / 专辑歌曲等接口只给 album_id
  /// 不给 album_name，靠网关 /kmr/v2/albums 批量补回来。
  final Map<String, String> _albumNameCache = {};

  /// 批量补专辑名：只对 album 为空、但有 album_id 的歌发请求，
  /// 一次最多查 30 张（网关接口的 data 数组）。失败就保持空，不拖垮取歌。
  Future<List<KugouSong>> _toSongsWithAlbumNames(List? list) async {
    final songs = _toSongs(list);
    final missing = <String>[
      for (final s in songs)
        if (s.album.trim().isEmpty && (s.albumId ?? '').isNotEmpty) s.albumId!,
    ];
    if (missing.isEmpty) return songs;
    final names = await _fetchAlbumNames(missing.toSet().toList());
    if (names.isEmpty) return songs;
    return [
      for (final s in songs)
        if (s.album.trim().isEmpty &&
            s.albumId != null &&
            names[s.albumId!] != null)
          s.copyWith(album: names[s.albumId!])
        else
          s,
    ];
  }

  Future<Map<String, String>> _fetchAlbumNames(List<String> ids) async {
    final need = [
      for (final id in ids)
        if (!_albumNameCache.containsKey(id)) id,
    ];
    if (need.isEmpty) return _albumNameCache;
    await KugouAuth.instance.ensureLoaded();
    for (var i = 0; i < need.length; i += 30) {
      final end = i + 30 > need.length ? need.length : i + 30;
      final chunk = need.sublist(i, end);
      try {
        final json = await _gateway(
          '/kmr/v2/albums',
          method: 'POST',
          data: {
            'data': [
              for (final id in chunk) {'album_id': id},
            ],
            'is_buy': 0,
            'fields': 'album_id,album_name',
          },
          headers: const {
            'Content-Type': 'application/json',
            'x-router': 'openapi.kugou.com',
            'kg-tid': '255',
          },
        );
        final data = json['data'];
        if (data is List) {
          for (final item in data.whereType<Map>()) {
            final id = '${item['album_id'] ?? ''}';
            final name = '${item['album_name'] ?? ''}'.trim();
            if (id.isNotEmpty && name.isNotEmpty) _albumNameCache[id] = name;
          }
        }
      } catch (e) {
        debugPrint('[酷狗] 批量取专辑名失败：$e');
        break;
      }
    }
    return _albumNameCache;
  }

  static List<KugouSong> _toSongs(List? list) {
    if (list == null) return const [];
    final songs = <KugouSong>[];
    for (final item in list.whereType<Map<String, dynamic>>()) {
      final song = KugouSong.fromJson(item);
      if (song != null) songs.add(song);
    }
    return songs;
  }
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull {
    final it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
