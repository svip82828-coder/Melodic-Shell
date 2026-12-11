import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// 免费的灰色歌曲兜底音源，照 UnblockNeteaseMusic 的几个核心 provider 实现。
///
/// 和聆澜那种要密钥的音源是互补关系，不是替代：
/// - 聆澜命中率高、音质档位可选，但要花钱；
/// - 这两家不要密钥、不要账号，命中率和音质看运气。
///
/// 链里的位置见 [UnblockSourceService]：GD 音乐台（[gdStudio]）按网易云原始
/// id 取址，准确率高又免费，已经被提到聆澜**前面**单独调用；剩下这两家是
/// 「搜歌名再比时长」的模糊匹配，仍然排在聆澜后面兜底。
///
/// 兜底两家的顺序有讲究：
/// 1. 酷狗 —— 关键词搜索 + 时长匹配；
/// 2. 酷我 —— 同样是搜索匹配，但它的 convert_url 越来越常返回
///    「请在酷我音乐APP播放」的提示音，所以压到最后。
class FreeUnblockSources {
  FreeUnblockSources._();

  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
      headers: {'User-Agent': 'Mozilla/5.0'},
    ),
  );

  /// 按关键词逐个音源试，先拿到地址的赢。
  ///
  /// [keyword] 是「歌名 歌手」，[name] 是纯歌名（用来精确匹配，避免串到同名
  /// 翻唱/现场版），[durationMs] 用来在搜索结果里挑对版本 ——
  /// 少了它很容易匹配到现场版、翻唱或者串烧。
  ///
  /// 这两家都是「搜歌名再比歌名+时长」，跟歌来自哪个平台无关，所以 QQ / 酷狗的
  /// 歌照样走得通 —— 之前把整条链按 platform=='wy' 拦掉是堵死了自己的退路。
  static Future<String?> resolve({
    required String keyword,
    required int durationMs,
    String? name,
    String? singer,
    String? quality,
  }) async {
    if (keyword.trim().isEmpty) return null;

    final kugou = await kugouByKeyword(
      keyword,
      name,
      durationMs,
      singer: singer,
    );
    if (kugou != null) {
      debugPrint('[Unblock] 酷狗命中 $keyword');
      return kugou;
    }
    final kuwo = await kuwoByKeyword(
      keyword,
      name,
      durationMs,
      quality,
      singer: singer,
    );
    if (kuwo != null) {
      debugPrint('[Unblock] 酷我命中 $keyword');
      return kuwo;
    }
    return null;
  }

  /// 按歌名搜酷狗再取官方 CDN。和来源平台无关，给别的源兜底用。
  static Future<String?> kugouByKeyword(
    String keyword,
    String? name,
    int durationMs, {
    String? singer,
  }) => _kugou(keyword, name, durationMs, singer: singer);

  /// 按歌名搜酷我，再用海棠按 rid 换地址。
  static Future<String?> kuwoByKeyword(
    String keyword,
    String? name,
    int durationMs,
    String? quality, {
    String? singer,
  }) => _kuwo(keyword, name, durationMs, quality, singer: singer);

  /// 歌名归一：去括号注记、空白与常见标点，转小写，用来比歌名。
  static String _normTitle(String s) => s
      .replaceAll(RegExp(r'[（(\[【][^）)\]】]*[）)\]】]'), '')
      .replaceAll(RegExp(r'[\s·・\-—_,，.。!！?？:：/&、]+'), '')
      .toLowerCase();

  /// 歌手归一：只留字母和汉字。
  static String _normArtist(String s) =>
      s.replaceAll(RegExp(r'[\s·・\-—_,，.。!！?？:：/&、+]+'), '').toLowerCase();

  /// 变体标记：翻唱、伴奏、DJ 这些必须和原曲区分开。
  ///
  /// 「晴天 (合唱版Live)」被 [_normTitle] 去掉括号后和「晴天」一模一样，
  /// 只看歌名就会匹配成别人的翻唱 —— 2026-12 就这么把易广成的合唱版
  /// 当成周杰伦原唱播了出来。
  static const List<String> _variantTags = [
    '翻唱',
    'cover',
    '伴奏',
    '伴唱',
    '合唱',
    '对唱',
    '重唱',
    '和声',
    'live',
    '现场',
    '演唱会',
    'dj',
    'remix',
    '混音',
    '加速',
    '降速',
    '慢速',
    '女声',
    '男声',
    '女生',
    '男生',
    '童声',
    '烟嗓',
    '治愈',
    '空灵',
    '钢琴',
    '吉他',
    '弦乐',
    '纯音乐',
    '独奏',
    'instrumental',
    'karaoke',
    'ktv',
    'demo',
    '戏腔',
    '史诗',
    '抒情',
  ];

  static Set<String> _variantSet(String raw) {
    final lower = raw.toLowerCase();
    return {
      for (final tag in _variantTags)
        if (lower.contains(tag)) tag,
    };
  }

  /// 歌手是否算同一位：互相包含即可（「周杰伦」对「周杰伦/杨瑞代」）。
  static bool _artistMatch(String target, String candidate) {
    if (target.length < 2 || candidate.length < 2) return false;
    return candidate.contains(target) || target.contains(candidate);
  }

  static Future<String?> _get(
    String url, {
    String? userAgent,
    Duration? cap,
  }) async {
    final cancel = CancelToken();
    final timer = cap == null
        ? null
        : Timer(cap, () {
            if (!cancel.isCancelled) cancel.cancel();
          });
    try {
      final response = await _dio.get<String>(
        url,
        cancelToken: cancel,
        options: userAgent == null
            ? null
            : Options(headers: {'User-Agent': userAgent}),
      );
      if (response.statusCode != 200) return null;
      final body = response.data;
      return (body == null || body.isEmpty) ? null : body;
    } on DioException {
      return null;
    } finally {
      timer?.cancel();
    }
  }

  static Map<String, Object?>? _json(String? body) {
    if (body == null) return null;
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, Object?> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// 挑选规则：前 8 条里第一条「歌名相同 + 没有多出来的变体标记 + 歌手能对上
  /// + 时长差 5 秒内」的。
  ///
  /// 不再「都不满足就取第一条」——那样会把同名翻唱/无关歌顶进队列（搜
  /// 「夜访巴赫曲」命中「小天使」就是这么来的）。挑不到就返回 null，宁可放弃。
  static T? _selectMatch<T>(
    List<T> list,
    int durationMs,
    int Function(T) durationOf,
    String? name,
    String Function(T) nameOf, {
    String? singer,
    String Function(T)? singerOf,
  }) {
    if (list.isEmpty) return null;
    final target = name == null ? '' : _normTitle(name);
    final targetSinger = singer == null ? '' : _normArtist(singer);
    final targetVariants = name == null ? const <String>{} : _variantSet(name);
    for (final item in list.take(8)) {
      final raw = nameOf(item);
      // 歌名要求相同：以前用 normed.contains(target)，任何带同名前缀的都能
      // 混进来（「晴天」命中「晴天 (合唱版Live) 易广成」）。
      if (target.isNotEmpty && _normTitle(raw) != target) continue;
      // 候选自带原曲没有的变体标记（合唱版 / DJ / 伴奏…）一律不要。
      if (_variantSet(raw).difference(targetVariants).isNotEmpty) continue;
      // 两边都有歌手却完全对不上，多半是翻唱。
      if (singerOf != null && targetSinger.isNotEmpty) {
        final candSinger = _normArtist(singerOf(item));
        if (candSinger.isNotEmpty && !_artistMatch(targetSinger, candSinger)) {
          continue;
        }
      }
      final d = durationOf(item);
      final timeOk = d <= 0 || durationMs <= 0 || (d - durationMs).abs() < 5000;
      if (timeOk) return item;
    }
    return null;
  }

  static String _https(String url) =>
      url.startsWith('http://') ? url.replaceFirst('http://', 'https://') : url;

  // ---- GD Studio（按网易云原始 id 取，最准）----

  /// 把音质设置换成 GD 音乐台的 `br` 取值。
  ///
  /// 设置里那一项是个自由文本框（设置 → 音源 → 音质），所以既要认洛雪那套
  /// 档位名，也要容忍用户直接填数字。认不出来退回 320：宁可给一档能播的，
  /// 也好过传个非法值让这一跳空手而归。
  static int gdBitrate(String? quality) {
    switch ((quality ?? '').trim().toLowerCase()) {
      case '128k':
      case '128':
        return 128;
      case '320k':
      case '320':
        return 320;
      case 'flac':
      case 'lossless':
      case '740':
        return 740;
      case 'flac24bit':
      case 'hires':
      case '999':
        return 999;
    }
    final n = int.tryParse((quality ?? '').trim());
    return (n != null && n > 0) ? n : 320;
  }

  /// GD 音乐台：按**网易云原始 id** 取址。
  ///
  /// 这条链里唯一不靠关键词搜索的一家，所以不会串到同名翻唱上；实测连会员曲
  /// 都能解，[quality] 给到 `flac` / `flac24bit` 时会返回无损。
  static Future<String?> gdStudio(int neteaseId, {String? quality}) async {
    final requested = gdBitrate(quality);
    final body = await _get(
      'https://music-api.gdstudio.xyz/api.php'
      '?types=url&source=netease&id=$neteaseId&br=$requested',
    );
    final json = _json(body);
    if (json == null) return null;
    // br 为 0 表示这边也没货，此时 url 往往是个空串或占位。
    final br = json['br'];
    if (br is! int || br <= 0) return null;
    final url = json['url'];
    if (url is! String || url.isEmpty) return null;
    // 把「要的」和「实得的」一起打出来：要 flac 却只回 320k 是常事（那首本来
    // 就没有无损版），只看「命中」这一行是分不出音质设置到底生效没有的。
    final size = json['size'];
    final sizeText = size is int && size > 0
        ? '${(size / 1048576).toStringAsFixed(1)}MB'
        : '大小未知';
    debugPrint(
      '[Unblock] GD wy/$neteaseId 要 ${requested}k → 实得 ${br}k，$sizeText',
    );
    return _https(url);
  }

  /// 这四家是聚合脚本里实测又快又稳、App 原先没有的直链。单次最多 3 秒，
  /// 挂了就交给后面的脚本和按歌名搜索，不把切歌拖进超时。
  static const Duration _fastCap = Duration(seconds: 3);

  static String _haitangLevel(String? quality) {
    switch ((quality ?? '').trim().toLowerCase()) {
      case '128k':
      case 'standard':
        return 'standard';
      case 'flac':
      case 'flac24bit':
      case 'hires':
      case 'lossless':
      case 'master':
        return 'lossless';
      default:
        return 'exhigh';
    }
  }

  /// 海棠网易：按网易歌曲 id 取整曲。歌名对不上就丢掉，避免串歌。
  static Future<String?> haitangNetease(
    int neteaseId, {
    String? quality,
    String? name,
  }) async {
    final level = _haitangLevel(quality);
    final body = await _get(
      'https://musicapi.haitangw.net/music/wy_song_kw.php'
      '?id=$neteaseId&type=json&level=$level',
      cap: _fastCap,
    );
    return parseHaitangUrl(body, name: name);
  }

  /// 海棠酷狗：按 hash 取。这一家大约四成会回 url=None，失败再打一次。
  static Future<String?> haitangKugou(
    String hash, {
    String? quality,
    String? name,
  }) async {
    if (hash.trim().isEmpty) return null;
    final level = _haitangLevel(quality);
    final url =
        'https://musicapi.haitangw.net/music/kg_song_kw.php'
        '?id=${Uri.encodeQueryComponent(hash)}&type=json&level=$level';
    for (var attempt = 0; attempt < 2; attempt++) {
      final hit = parseHaitangUrl(await _get(url, cap: _fastCap), name: name);
      if (hit != null) return hit;
    }
    return null;
  }

  /// 巡回寺：按 QQ songmid 取。只认 music_url，页面链接不算。
  static Future<String?> xunhuisiQQ(String mid) async {
    if (mid.trim().isEmpty) return null;
    final body = await _get(
      'https://api.xunhuisi.store/API/QQMusic/Song.php'
      '?mid=${Uri.encodeQueryComponent(mid)}&type=json',
      cap: _fastCap,
    );
    return parseXunhuisiUrl(body);
  }

  /// 溯音咪咕：按歌名搜。歌手对不上就用「歌名 歌手」再搜一次。
  static Future<String?> oiapiMigu({String? name, String? singer}) async {
    final song = (name ?? '').trim();
    if (song.isEmpty) return null;
    final first = parseOiapiUrl(
      await _get(
        'https://oiapi.net/api/MiGu_Music'
        '?msg=${Uri.encodeQueryComponent(song)}&n=1&type=json',
        cap: _fastCap,
      ),
      singer: singer,
    );
    if (first != null) return first;
    final who = (singer ?? '').trim();
    if (who.isEmpty) return null;
    return parseOiapiUrl(
      await _get(
        'https://oiapi.net/api/MiGu_Music'
        '?msg=${Uri.encodeQueryComponent('$song $who')}&n=1&type=json',
        cap: _fastCap,
      ),
    );
  }

  @visibleForTesting
  static String? parseHaitangUrl(String? body, {String? name}) {
    final json = _json(body);
    if (json == null) return null;
    final code = json['code'];
    if (code != 200 && code != '200') return null;
    final data = json['data'];
    if (data is! Map) return null;
    final url = data['url'];
    if (url is! String || url == 'None' || !url.startsWith('http')) return null;
    final got = '${data['name'] ?? ''}';
    if (name != null &&
        name.isNotEmpty &&
        got.isNotEmpty &&
        _normTitle(name) != _normTitle(got)) {
      return null;
    }
    return _https(url);
  }

  @visibleForTesting
  static String? parseXunhuisiUrl(String? body) {
    final json = _json(body);
    final music = json?['music_url'];
    if (music is! String) return null;
    final trimmed = music.trim();
    if (!trimmed.startsWith('http')) return null;
    if (trimmed.contains('y.qq.com')) return null;
    return _https(trimmed);
  }

  @visibleForTesting
  static String? parseOiapiUrl(String? body, {String? singer}) {
    final json = _json(body);
    final data = json?['data'];
    if (data is! Map) return null;
    final gotRaw = data['singer'] ?? data['artist'];
    final got = gotRaw is List ? gotRaw.join(' ') : '${gotRaw ?? ''}';
    if (singer != null && singer.isNotEmpty && got.isNotEmpty && got != 'null') {
      final a = _normArtist(singer);
      final b = _normArtist(got);
      if (a.isNotEmpty && b.isNotEmpty && !_artistMatch(a, b)) return null;
    }
    final url = data['url'];
    if (url is! String || !url.startsWith('http')) return null;
    return _https(url);
  }

  // ---- 酷狗 ----

  static Future<String?> _kugou(
    String keyword,
    String? name,
    int durationMs, {
    String? singer,
  }) async {
    final query = Uri.encodeQueryComponent(keyword);
    final body = await _get(
      'https://mobilecdn.kugou.com/api/v3/search/song'
      '?format=json&keyword=$query&page=1&pagesize=10',
    );
    final json = _json(body);
    final data = json?['data'];
    if (data is! Map) return null;
    final info = data['info'];
    if (info is! List) return null;

    final songs =
        <
          ({
            String hash,
            String albumId,
            String name,
            String singer,
            int durationMs,
          })
        >[];
    for (final item in info) {
      if (item is! Map) continue;
      final hash = item['hash'];
      if (hash is! String || hash.isEmpty) continue;
      final rawAlbum = item['album_id'];
      final seconds = item['duration'];
      songs.add((
        hash: hash,
        albumId: rawAlbum is String ? rawAlbum : '${rawAlbum ?? 0}',
        name: (item['songname'] ?? item['filename'] ?? '').toString(),
        singer: (item['singername'] ?? item['author_name'] ?? '').toString(),
        durationMs: (seconds is int ? seconds : 0) * 1000,
      ));
    }
    final match = _selectMatch(
      songs,
      durationMs,
      (s) => s.durationMs,
      name,
      (s) => s.name,
      singer: singer,
      singerOf: (s) => s.singer,
    );
    if (match == null) return null;

    // 取流地址要一个 key：md5(hash + "kgcloudv2")。
    final key = md5.convert(utf8.encode('${match.hash}kgcloudv2')).toString();
    final trackBody = await _get(
      'https://trackercdn.kugou.com/i/v2/'
      '?key=$key&hash=${match.hash}&appid=1005&pid=2&cmd=25'
      '&behavior=play&album_id=${match.albumId}',
    );
    final trackJson = _json(trackBody);
    final urls = trackJson?['url'];
    if (urls is! List || urls.isEmpty) return null;
    final first = urls.first;
    return (first is String && first.isNotEmpty) ? _https(first) : null;
  }

  // ---- 酷我 ----

  static Future<String?> _kuwo(
    String keyword,
    String? name,
    int durationMs,
    String? quality, {
    String? singer,
  }) async {
    final query = Uri.encodeQueryComponent(keyword);
    final body = await _get(
      'https://search.kuwo.cn/r.s?&correct=1&vipver=1&stype=comprehensive'
      '&encoding=utf8&rformat=json&mobi=1&show_copyright_off=1'
      '&searchapi=6&all=$query',
    );
    final json = _json(body);
    final content = json?['content'];
    if (content is! List || content.length < 2) return null;
    final page = content[1];
    if (page is! Map) return null;
    final musicpage = page['musicpage'];
    if (musicpage is! Map) return null;
    final abslist = musicpage['abslist'];
    if (abslist is! List) return null;

    final songs =
        <({String rid, String name, String singer, int durationMs})>[];
    for (final item in abslist) {
      if (item is! Map) continue;
      final musicrid = item['MUSICRID'];
      if (musicrid is! String) continue;
      final rid = musicrid.split('_').last;
      if (rid.isEmpty) continue;
      final raw = item['DURATION'];
      final seconds = raw is int ? raw : int.tryParse('${raw ?? ''}') ?? 0;
      songs.add((
        rid: rid,
        name: (item['SONGNAME'] ?? item['NAME'] ?? '').toString(),
        singer: (item['ARTIST'] ?? '').toString(),
        durationMs: seconds * 1000,
      ));
    }
    final match = _selectMatch(
      songs,
      durationMs,
      (s) => s.durationMs,
      name,
      (s) => s.name,
      singer: singer,
      singerOf: (s) => s.singer,
    );
    if (match == null) return null;

    // 海棠按 rid 换地址，level=lossless 时给完整 FLAC。
    final viaHaitangw = await _kuwoViaHaitangw(match.rid, quality);
    if (viaHaitangw != null &&
        await isAdequateAudioUrl(viaHaitangw, durationMs: durationMs)) {
      return viaHaitangw;
    }
    return null;
  }

  /// 海棠的酷我取址：按 rid 换地址，`level=lossless` 时给完整 FLAC。
  ///
  /// 它返回 **302**，播放地址在 Location 头里。这里必须关掉重定向跟随 ——
  /// 否则 dio 会顺着把整首歌（几十 MB）下载进内存。
  static Future<String?> _kuwoViaHaitangw(String rid, String? quality) async {
    try {
      final res = await _dio.get<void>(
        'https://musicapi.haitangw.net/music/kw.php',
        queryParameters: {
          'type': 'mp3',
          'id': rid,
          'level': _haitangwKuwoLevel(quality),
        },
        options: Options(
          followRedirects: false,
          validateStatus: (code) => code != null && code < 400,
        ),
      );
      final location = res.headers.value('location');
      if (location == null || location.isEmpty) return null;
      // 不升 https：海棠 Location 经常是只提供 HTTP 的 CDN，升级后 mpv
      // 握手被掐（CONN_EOF），整首被判成无法识别的格式。
      return location;
    } on DioException {
      return null;
    }
  }

  /// 海棠酷我的档位名。
  ///
  /// 实测只有 `lossless` 会真给 FLAC，填 `flac` / `hires` 都退回 320k mp3，
  /// 所以别照搬洛雪那套档位名直接透传。
  static String _haitangwKuwoLevel(String? quality) {
    switch ((quality ?? '').trim().toLowerCase()) {
      case 'flac':
      case 'flac24bit':
      case 'hires':
      case 'lossless':
        return 'lossless';
      default:
        return '320k';
    }
  }

  /// 拦下酷我的「请到酷我音乐APP收听」提示音。
  ///
  /// 那段提示音是一个**正常可下载的 mp3**，地址、状态码都挑不出毛病 ——
  /// 只有时长不对：十几秒对上一首四分钟的歌。之前没有这道检查，它就被当成
  /// 有效地址塞进队列，播放器打开后放几秒提示音就跳下一首，表现是「歌全都
  /// 自动跳过」，很难看出是音源的问题。
  ///
  /// 用体积反推时长：按 128kbps 算，每秒约 16000 字节。比应有时长的一半还
  /// 短就判定是提示音。时长未知时退一步用绝对下限（300KB ≈ 19 秒）。
  /// 用 HEAD Content-Length 判断是不是「真歌」而非几十 KB 的提示音/试听片段。
  static Future<bool> isAdequateAudioUrl(
    String url, {
    int durationMs = 0,
  }) async {
    try {
      final res = await _dio.head<void>(url);
      final raw = res.headers.value('content-length');
      final bytes = int.tryParse(raw ?? '');
      // 拿不到长度就别拦：宁可放过，也好过把能播的歌误杀。
      if (bytes == null || bytes <= 0) return true;
      const bytesPerSecond = 16000;
      if (durationMs > 0) {
        final expected = durationMs ~/ 1000 * bytesPerSecond;
        if (bytes < expected ~/ 2) {
          debugPrint(
            '[Unblock] 酷我返回的疑似提示音（${(bytes / 1024).round()}KB，'
            '应有 ${(expected / 1024).round()}KB），丢弃',
          );
          return false;
        }
        return true;
      }
      if (bytes < 300 * 1024) {
        debugPrint('[Unblock] 酷我返回的音频只有 ${(bytes / 1024).round()}KB，丢弃');
        return false;
      }
      return true;
    } catch (_) {
      // 探测本身失败不算证据，放行。
      return true;
    }
  }
}
