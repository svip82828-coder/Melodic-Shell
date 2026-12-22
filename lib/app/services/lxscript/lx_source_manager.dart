import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lx_script_runtime.dart';

/// 「测试」按钮里一个脚本的结果。
class LxTestRow {
  const LxTestRow(
    this.name, {
    this.ok = false,
    this.ms,
    this.format,
    this.size = 0,
    this.note = '',
  });

  final String name;
  final bool ok;

  /// 脚本取地址用了多久；没去问（不支持该平台等）为 null。
  final int? ms;

  /// FLAC / MP3 / M4A …（按文件头认的）
  final String? format;

  /// 整首字节数，拿不到为 0。
  final int size;

  /// 失败原因 / 提示。
  final String note;
}

/// 一条已导入的 LX 脚本音源的元数据。
class LxSource {
  const LxSource({
    required this.id,
    required this.name,
    required this.enabled,
    required this.sources,
  });

  final String id;
  final String name;
  final bool enabled;

  /// 脚本声明支持的平台代号（wy/tx/kg/kw/mg…）。
  final List<String> sources;

  LxSource copyWith({String? name, bool? enabled, List<String>? sources}) =>
      LxSource(
        id: id,
        name: name ?? this.name,
        enabled: enabled ?? this.enabled,
        sources: sources ?? this.sources,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'enabled': enabled,
    'sources': sources,
  };

  static LxSource fromJson(Map<String, dynamic> j) => LxSource(
    id: j['id'] as String,
    name: (j['name'] as String?) ?? '',
    enabled: (j['enabled'] as bool?) ?? true,
    sources: ((j['sources'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(),
  );
}

/// LX（洛雪）脚本音源管理器。
///
/// 存储：脚本文本放 `getApplicationSupportDirectory()/lx_sources/<id>.js`，
/// 元数据索引放 SharedPreferences（一条 JSON 数组）。启用的脚本在
/// [ensureLoaded] 时各起一个 [LxScriptRuntime]。
///
/// 解灰链（`UnblockSourceService.resolve`）在聆澜之后、关键词兜底之前调
/// [resolve]：挑第一个「启用 + 声明支持该平台」的脚本取址，命中即返回。
class LxSourceManager {
  static final LxSourceManager instance = LxSourceManager._();
  LxSourceManager._();

  static const String _prefsKey = 'lx_sources_index';
  static const String _builtinSeedKey = 'lx_sources_builtin_seed';
  static const String builtinIkunId = 'builtin_ikun';
  static const String _builtinIkunAsset = 'assets/lx/ikun_music_source.js';
  static const String _builtinIkunVersion = 'ikun-v4';
  static const String builtinWanxiangId = 'builtin_wanxiang';
  static const String _builtinWanxiangAsset =
      'assets/lx/wanxiang_music_source.js';
  static const String _builtinWanxiangVersion = 'wanxiang-v1';
  static const String _wanxiangSeedKey = 'lx_sources_builtin_seed_wanxiang';

  /// 是否内置脚本：不出现在脚本列表 / 测试里（空壳的解析循环仍会用它们取址）。
  static bool isBuiltinId(String id) =>
      id == builtinIkunId || id == builtinWanxiangId;
  static const String _dirName = 'lx_sources';

  final List<LxSource> _metas = [];
  final Map<String, LxScriptRuntime> _runtimes = {};
  bool _loaded = false;
  Future<void>? _loadFuture;

  /// 列表变化时自增，供设置页刷新。
  final ValueNotifier<int> revision = ValueNotifier(0);

  List<LxSource> list() => List.unmodifiable(_metas);

  bool get hasEnabled => _metas.any((m) => m.enabled);

  /// 有没有启用、且声明支持 [platform] 的脚本。脚本索引还没载入时按「有」算
  /// （真正取址时 [resolve] 会再判断，最多等 2 秒）。
  bool hasEnabledFor(String platform) =>
      !_loaded || _metas.any((m) => m.enabled && m.sources.contains(platform));

  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loadFuture ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_prefsKey);
        if (raw != null) {
          final list = jsonDecode(raw) as List;
          _metas
            ..clear()
            ..addAll(
              list.map((e) => LxSource.fromJson(e as Map<String, dynamic>)),
            );
        }
        await _seedBuiltinScript(prefs);
        for (final meta in _metas.where((m) => m.enabled)) {
          if (_runtimes.containsKey(meta.id)) continue;
          await _spawn(meta);
        }
      } catch (e) {
        debugPrint('[脚本] 载入脚本索引失败：$e');
      } finally {
        _loaded = true;
        _loadFuture = null;
      }
    }();
  }

  /// 应用自带的内置脚本：首次启动 / 版本变化时从资源里装一份，
  /// 用户删掉后不再自动补回；用户自己已导入同名脚本时不重复添加。
  Future<void> _seedBuiltinScript(SharedPreferences prefs) async {
    await _seedBuiltinIkun(prefs);
    await _seedBuiltinWanxiang(prefs);
  }

  /// 内置「爱酷（ikun）」音源脚本。
  Future<void> _seedBuiltinIkun(SharedPreferences prefs) async {
    if (prefs.getString(_builtinSeedKey) == _builtinIkunVersion) return;
    try {
      final text = await rootBundle.loadString(_builtinIkunAsset);
      if (text.trim().isEmpty) return;
      final oldIdx = _metas.indexWhere((m) => m.id == builtinIkunId);
      if (oldIdx >= 0) {
        final oldFile = await _fileFor(builtinIkunId);
        await oldFile.writeAsString(text);
        _runtimes.remove(builtinIkunId)?.dispose();
        _metas.removeAt(oldIdx);
      }
      final runtime = LxScriptRuntime();
      final ok = await runtime.load(text);
      if (!ok) {
        runtime.dispose();
        return;
      }
      final name = runtime.name.isNotEmpty ? runtime.name : '音源脚本';
      if (_metas.any((m) => m.name == name)) {
        runtime.dispose();
        await prefs.setString(_builtinSeedKey, _builtinIkunVersion);
        return;
      }
      final file = await _fileFor(builtinIkunId);
      await file.writeAsString(text);
      _runtimes[builtinIkunId] = runtime;
      _metas.insert(
        0,
        LxSource(
          id: builtinIkunId,
          name: name,
          enabled: true,
          sources: runtime.sources,
        ),
      );
      await _persist();
      await prefs.setString(_builtinSeedKey, _builtinIkunVersion);
      _bump();
      debugPrint('[脚本] 已内置脚本：$name');
    } catch (e) {
      debugPrint('[脚本] 内置脚本载入失败：$e');
    }
  }

  /// 内置「万象音源」：从资源装一份并默认启用（独立 seed 版本号，用户删了不再补回）。
  Future<void> _seedBuiltinWanxiang(SharedPreferences prefs) async {
    if (prefs.getString(_wanxiangSeedKey) == _builtinWanxiangVersion) return;
    try {
      final text = await rootBundle.loadString(_builtinWanxiangAsset);
      if (text.trim().isEmpty) return;
      final oldIdx = _metas.indexWhere((m) => m.id == builtinWanxiangId);
      if (oldIdx >= 0) {
        final oldFile = await _fileFor(builtinWanxiangId);
        await oldFile.writeAsString(text);
        _runtimes.remove(builtinWanxiangId)?.dispose();
        _metas.removeAt(oldIdx);
      }
      final runtime = LxScriptRuntime();
      final ok = await runtime.load(text);
      if (!ok) {
        runtime.dispose();
        return;
      }
      final name = runtime.name.isNotEmpty ? runtime.name : '万象音源';
      if (_metas.any((m) => m.name == name)) {
        runtime.dispose();
        await prefs.setString(_wanxiangSeedKey, _builtinWanxiangVersion);
        return;
      }
      final file = await _fileFor(builtinWanxiangId);
      await file.writeAsString(text);
      _runtimes[builtinWanxiangId] = runtime;
      _metas.insert(
        0,
        LxSource(
          id: builtinWanxiangId,
          name: name,
          enabled: true,
          sources: runtime.sources,
        ),
      );
      await _persist();
      await prefs.setString(_wanxiangSeedKey, _builtinWanxiangVersion);
      _bump();
      debugPrint('[脚本] 已内置脚本：$name');
    } catch (e) {
      debugPrint('[脚本] 内置万象脚本载入失败：$e');
    }
  }

  /// 导入脚本文本。成功返回元数据（含脚本声明的 sources）；失败返回 null。
  Future<LxSource?> import(String scriptText, {String? displayName}) async {
    await ensureLoaded();
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    try {
      final file = await _fileFor(id);
      await file.writeAsString(scriptText);
      // 先起一个运行时验证并取 sources。
      final runtime = LxScriptRuntime();
      final ok = await runtime.load(scriptText);
      if (!ok) {
        runtime.dispose();
        await file.delete().catchError((_) => file);
        return null;
      }
      final meta = LxSource(
        id: id,
        name: displayName?.trim().isNotEmpty == true
            ? displayName!.trim()
            : (runtime.name.isNotEmpty ? runtime.name : '音源脚本'),
        enabled: true,
        sources: runtime.sources,
      );
      _runtimes[id] = runtime;
      _metas.insert(0, meta);
      await _persist();
      _bump();
      return meta;
    } catch (e) {
      debugPrint('[脚本] 导入失败：$e');
      return null;
    }
  }

  /// 从订阅链接导入：下载脚本文本再走 [import]。ikun 等音源发的就是这种带
  /// key 的 .js 地址（`https://.../script/lxmusic?key=...`）。
  Future<LxSource?> importFromUrl(String url, {String? displayName}) async {
    final text = await _fetchUrl(url.trim());
    if (text == null || text.trim().isEmpty) return null;
    return import(text, displayName: displayName);
  }

  Future<String?> _fetchUrl(String url) async {
    HttpClient? client;
    try {
      client = HttpClient();
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'lx-music-mobile/2.0');
      final resp = await req.close();
      if (resp.statusCode != 200) return null;
      return await resp.transform(utf8.decoder).join();
    } catch (e) {
      debugPrint('[脚本] 下载脚本失败：$e');
      return null;
    } finally {
      client?.close();
    }
  }

  Future<void> remove(String id) async {
    _runtimes.remove(id)?.dispose();
    _metas.removeWhere((m) => m.id == id);
    try {
      final file = await _fileFor(id);
      if (await file.exists()) await file.delete();
    } catch (_) {}
    await _persist();
    _bump();
  }

  /// 重命名脚本（只改显示名，不动脚本内容 / 取址逻辑）。
  /// 调整脚本顺序：取址时按列表从上往下问，前面的先问、命中就不再往下。
  /// [newIndex] 是移动**之后**它所在的位置（0 起）。
  Future<void> move(String id, int newIndex) async {
    final i = _metas.indexWhere((m) => m.id == id);
    if (i < 0) return;
    final target = newIndex.clamp(0, _metas.length - 1);
    if (target == i) return;
    final meta = _metas.removeAt(i);
    _metas.insert(target, meta);
    await _persist();
    _bump();
  }

  Future<void> renameSource(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final i = _metas.indexWhere((m) => m.id == id);
    if (i < 0) return;
    _metas[i] = _metas[i].copyWith(name: trimmed);
    await _persist();
    _bump();
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final i = _metas.indexWhere((m) => m.id == id);
    if (i < 0) return;
    _metas[i] = _metas[i].copyWith(enabled: enabled);
    if (enabled) {
      if (!_runtimes.containsKey(id)) await _spawn(_metas[i]);
    } else {
      _runtimes.remove(id)?.dispose();
    }
    await _persist();
    _bump();
  }

  /// 解灰链调用：挑第一个启用且声明支持 [platform] 的脚本取址。
  Future<String?> resolve({
    required String platform,
    required String songId,
    String quality = 'flac',
    String? name,
    String? singer,
    bool background = false,
    List<String> hostCovers = const [],
  }) async {
    if (!_loaded) {
      // 冷启动：脚本还在后台载入（main.dart 启动时已 unawaited(ensureLoaded())，
      // 但 200KB+ 的混淆脚本 QuickJS 解析要时间，每个最多 8 秒、还是串行）。
      // 以前这里等 2 秒再放弃，表现成「当天第一首歌卡一下」。现在一秒都不等，
      // 直接让给内置链 —— 它是官方 ID 取址，通常比脚本快；载入在后台接着跑，
      // 下一首就能用上脚本。
      unawaited(ensureLoaded());
      debugPrint('[脚本] 还在载入，这首（$platform/$songId）先走内置源');
      return null;
    }
    if (_runtimes.isEmpty) return null;
    final info = _musicInfo(platform, songId, name: name, singer: singer);
    // 飞牛自定义字段：App 自己会去问的后端（'gdstudio' / 'zddyr'）。认得它的
    // 脚本（如「网易专用」1.0.2+）就跳过同名后端，免得一首歌被问两遍；
    // 别的脚本不读这个键，照常工作。「测试」按钮不带它，测的是脚本完整能力。
    if (hostCovers.isNotEmpty) info['hostCovers'] = hostCovers;

    // 整轮总预算。脚本只能串行逐个问（flutter_js 并发驱动会互相干扰甚至闪退），
    // 不封顶的话 3 个脚本最坏 3×6=18 秒，一首歌就卡死在那。超了就把这首让给
    // 内置链。单个脚本仍有自己的上限，但不得超过剩余预算 —— 这样主力源挂掉
    // 吃满 6 秒后，后面的备用脚本还剩 4 秒可以接力，不至于被它一个人堵死。
    final deadline = DateTime.now().add(_budget);

    // 播放竞速（前台）：多个脚本都支持这个平台时同时开跑，谁先给出能播的
    // 地址用谁 —— 不用按列表顺序一个个等（前一个慢/没货会拖到下一首）。
    // 后台预取仍按顺序问。
    if (!background) {
      final candidates = <LxSource>[];
      for (final meta in orderFor(platform)) {
        if (!meta.enabled) continue;
        if (!meta.sources.contains(platform)) continue;
        if (_runtimes[meta.id] == null) continue;
        if (_isTripped('${meta.id}/$platform')) continue;
        candidates.add(meta);
      }
      if (candidates.length > 1) {
        return _raceScripts(
          platform: platform,
          songId: songId,
          info: info,
          quality: quality,
          candidates: candidates,
          deadline: deadline,
        );
      }
    }

    for (final meta in orderFor(platform)) {
      if (!meta.enabled) continue;
      if (!meta.sources.contains(platform)) continue;
      final runtime = _runtimes[meta.id];
      if (runtime == null) continue;
      final tripKey = '${meta.id}/$platform';
      if (_isTripped(tripKey)) continue;

      final left = deadline.difference(DateTime.now());
      if (left < _minSlice) {
        debugPrint('[脚本] 这一轮时间用完，剩下的脚本先不问，$platform/$songId 先走内置源');
        break;
      }
      // 后台预取和正在点的歌共用一个 JS 引擎，预取占着引擎时切歌只能干等。
      // 预取单次最多 2 秒，点播仍用 6 秒。
      final cap = background ? _backgroundScript : _perScript;
      final slice = left < cap ? left : cap;

      try {
        // 播放解灰链是逐个等的，给个更短超时：卡住的脚本别拖慢起播。
        final r = await runtime.getMusicUrlTimed(
          source: platform,
          info: info,
          quality: quality,
          timeout: slice,
          priority: !background,
        );
        if (r.timedOut) {
          // 预取超时只跳过这一首。连续超时熔断只算正在点的歌，
          // 免得后台 2 秒预算把正常的源停掉。
          if (!background) _noteTimeout(tripKey, _shortScriptName(meta), platform);
          _forgetHit(platform, meta.id);
          continue;
        }
        // 没超时就说明脚本后端是活的（有货没货另说），清掉计数。
        _trips.remove(tripKey);
        final url = r.url;
        if (url != null && url.isNotEmpty) {
          if (isPlaceholder(url, '$platform/$songId')) {
            debugPrint('[脚本] ${_shortScriptName(meta)} 给的是占位音频，丢弃');
            _forgetHit(platform, meta.id);
            continue;
          }
          // 有的脚本给的不是直链，而是「包装地址」：咪咕的 listenSong.do 回一段
          // JSON、某些源回 302/空体。以前这里只做「活不活」判断，JSON 一律当死链
          // 丢掉 —— 表现就是明明脚本取到地址了，界面还是「无地址」。现在改成
          // 「要一个能播的地址」：是音频就用；是 JSON 就从里面再解一层。
          final play = await playableUrl(url);
          if (play == null) {
            debugPrint('[脚本] ${_shortScriptName(meta)} 给的链接播不了，丢弃');
            _forgetHit(platform, meta.id);
            continue;
          }
          if (play != url) {
            debugPrint('[脚本] ${_shortScriptName(meta)} 包装地址已解开');
          }
          // 预取（background）不逐首打，[取链] 汇总里已有结果。
        if (!background) {
          debugPrint(
            '[脚本] ${_shortScriptName(meta)} 命中（${_lxPlatformZh(platform)}）',
          );
        }
          lastHit[platform] = meta.id; // 下次这个平台先问它
          return play;
        }
        // 秒回「没货」：它不该再占着这个平台的亲和位，让后面的脚本先上。
        _forgetHit(platform, meta.id);
      } catch (e) {
        debugPrint('[脚本] ${_shortScriptName(meta)} 出错：$e');
        _forgetHit(platform, meta.id);
      }
    }
    return null;
  }

  /// 多脚本播放竞速：同时发起，第一个拿到能播直链的赢；全部失败返回 null。
  Future<String?> _raceScripts({
    required String platform,
    required String songId,
    required Map<String, dynamic> info,
    required String quality,
    required List<LxSource> candidates,
    required DateTime deadline,
  }) {
    final completer = Completer<String?>();
    var remaining = candidates.length;

    void finishOne() {
      remaining--;
      if (remaining <= 0 && !completer.isCompleted) completer.complete(null);
    }

    for (final meta in candidates) {
      final runtime = _runtimes[meta.id];
      if (runtime == null) {
        finishOne();
        continue;
      }
      unawaited(() async {
        final left = deadline.difference(DateTime.now());
        final slice = left < _perScript ? left : _perScript;
        try {
          final url = await runtime.raceMusicUrl(
            source: platform,
            info: info,
            quality: quality,
            timeout: slice > _minSlice ? slice : _minSlice,
          );
          if (url != null &&
              url.isNotEmpty &&
              !isPlaceholder(url, '$platform/$songId')) {
            final play = await playableUrl(url);
            if (play != null) {
              if (!completer.isCompleted) {
                lastHit[platform] = meta.id;
                debugPrint('[脚本] ${_shortScriptName(meta)} 竞速命中（${_lxPlatformZh(platform)}）');
                completer.complete(play);
              }
              return;
            }
          }
        } catch (e) {
          debugPrint('[脚本] ${_shortScriptName(meta)} 竞速出错：$e');
        }
        _forgetHit(platform, meta.id);
        finishOne();
      }());
    }

    return completer.future.timeout(
      _perScript + const Duration(milliseconds: 300),
      onTimeout: () => null,
    );
  }

  // ---- 取址顺序：平台亲和性 ----
  //
  // 常见装法是「一个稳定的主力源 + 几个备用」。问题在于备用脚本 inited 时同样
  // 声明支持全部五个平台（**声明 ≠ 真有货**），所以上面的循环没法靠 `sources`
  // 提前跳过它们，只能挨个真问一遍 —— 排在前面那个这平台没货，也得等它跑完
  // （实测 2.4~6.5 秒）才轮到下一个，表现就是「切到网易要卡一下才出声」。
  //
  // 这里记住「上次是哪个脚本给出过这个平台的可用链接」，下次同平台把它提到队首：
  // 主力源平时都命中，第二首起直接秒出；它哪天挂了或这首没货，[_forgetHit] 立刻
  // 把亲和位让出来，自然回落到按用户排的列表顺序往下接力。只在内存里，重启重学。
  //
  // 注意它**不动** [list] 返回的顺序 —— 用户在设置页排的是基础/回落顺序，照样
  // 保存和显示，这里只是运行时把「刚刚证明有货的那个」插队到最前。
  @visibleForTesting
  final Map<String, String> lastHit = {};

  /// 整轮 LX 的总预算。10 秒 = 主力源吃满 [_perScript] 6 秒后，还剩 4 秒够备用
  /// 脚本接力一次（实测 320k 下各脚本最慢 3.0 秒）。
  static const Duration _budget = Duration(seconds: 10);

  /// 单个脚本的上限。
  static const Duration _perScript = Duration(seconds: 6);

  /// 后台预取的单脚本上限。比点播短，避免预取把切歌堵在引擎外面。
  static const Duration _backgroundScript = Duration(seconds: 2);

  /// 剩余预算少于这个数就不值得再起一个脚本了，直接让给内置链。
  static const Duration _minSlice = Duration(milliseconds: 1200);

  /// 按亲和性重排：上次命中过 [platform] 的脚本提到最前，其余保持用户排的顺序。
  /// 返回副本 —— 取址是 async 的，期间用户可能在设置页增删/排序脚本。
  @visibleForTesting
  List<LxSource> orderFor(String platform) {
    final hitId = lastHit[platform];
    if (hitId == null) return List<LxSource>.of(_metas);
    final i = _metas.indexWhere((m) => m.id == hitId);
    if (i <= 0) return List<LxSource>.of(_metas);
    return [_metas[i], ..._metas.where((m) => m.id != hitId)];
  }

  /// 这个脚本这次没给出可用链接：如果它正占着该平台的亲和位，让出来。
  void _forgetHit(String platform, String id) {
    if (lastHit[platform] == id) lastHit.remove(platform);
  }

  /// 脚本给的链接先敲一下门：有的脚本只是把 id 拼进固定地址就当「拿到了」，
  /// 歌没有的时候是 404 或一张错误页 —— 交给播放器就是播放失败、跳歌。
  /// 只在**确定是坏的**时候返回 false（404/410/5xx、或回的是网页 / JSON）；
  /// 超时、拿不准的一律放行，交给播放器（慢不等于坏）。
  @visibleForTesting
  /// 要一个**能直接播**的地址：是音频就原样返回；是 JSON 包装（咪咕
  /// listenSong.do、各类 /api/url?xx 这类）就从里面解一层再返回；都不是返回 null。
  ///
  /// 为什么需要它：脚本很常见地返回一个「跳板地址」而不是直链，比如咪咕那条
  /// `listenSong.do?copyrightId=...` 回的是 `{"data":{"url":"https://...mp3"}}`。
  /// 旧逻辑看到 application/json 就当死链丢弃，于是脚本明明有货、界面却「无地址」。
  static Future<String?> playableUrl(String url, {int depth = 0}) async {
    if (depth > 2) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return null;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 6));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-2047');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final code = resp.statusCode;
      final mime = resp.headers.contentType?.mimeType ?? '';

      if (code == 404 || code == 410 || code >= 500) return null;
      // 明显是音频：原样用
      if (mime.startsWith('audio/') || mime.contains('octet-stream')) {
        return url;
      }
      if (mime.startsWith('video/')) return url;

      // 文本/JSON：读一小段，看里面有没有直链
      if (mime.startsWith('text/') || mime.contains('json') || mime.isEmpty) {
        final raw = await resp
            .transform(const Utf8Decoder(allowMalformed: true))
            .take(64 * 1024)
            .join()
            .timeout(const Duration(seconds: 6));
        final inner = _audioUrlIn(raw);
        if (inner == null || inner == url) return null;
        if (depth < 2) {
          final again = await playableUrl(inner, depth: depth + 1);
          if (again != null) return again;
        }
        return inner;
      }
      // 其它（图片等）不认
      return null;
    } on SocketException catch (e) {
      // 慢 = 放行（播放器自己会重试）；解析不了 / 拒绝连接 = 坏
      return e.message.toLowerCase().contains('timed out') ? url : null;
    } catch (_) {
      return url;
    } finally {
      client.close(force: true);
    }
  }

  /// 从一段文本/JSON 里挑一个最像音频直链的 URL。
  static String? _audioUrlIn(String raw) {
    final matches = RegExp('https?://[^\\s"\'<>\\\\]+').allMatches(raw);
    String? fallback;
    for (final m in matches) {
      final u = m.group(0)!;
      if (RegExp(
        '\\.(jpe?g|png|gif|webp|svg|ico|css|js|json|html?|txt|xml)(\\?|#|\$)',
        caseSensitive: false,
      ).hasMatch(u)) {
        continue;
      }
      if (RegExp(
        '\\.(mp3|m4a|aac|flac|ape|wav|ogg|opus|wma|dsf|dff|mp4)(\\?|#|\$)',
        caseSensitive: false,
      ).hasMatch(u)) {
        return u;
      }
      fallback ??= u.startsWith('http') ? u : null;
    }
    return fallback;
  }

  static Future<bool> linkAlive(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return true;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 3));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      final resp = await req.close().timeout(const Duration(seconds: 3));
      final code = resp.statusCode;
      final mime = resp.headers.contentType?.mimeType ?? '';
      if (code == 404 || code == 410 || code >= 500) return false;
      if (mime == 'text/html' || mime.contains('json')) return false;
      return true;
    } on SocketException catch (e) {
      // 连接超时算「慢」，放行；域名解析不了 / 连接被拒才算坏（播放器一样连不上）
      return e.message.toLowerCase().contains('timed out');
    } catch (_) {
      return true;
    } finally {
      client.close(force: true);
    }
  }

  // ---- 熔断：脚本后端挂了别拖住切歌 ----
  //
  // 2026-11-05：聚合脚本的酷狗两家后端同时挂了（星海「该源已熔断」、animemusic
  // 连不上），脚本每首都要跑满 6 秒超时。取址引擎是串行的，后台预取一首占 6 秒、
  // 切歌一首又问两遍（按 id + QQ 歌名兜底），切歌就卡十几二十秒；关掉脚本立刻好。
  // 现在同一脚本在同一平台连续 [_tripAfter] 次跑满超时，就先跳过 [_tripCooldown]；
  // 冷却完放一次试探，再超时接着跳。脚本秒回「没货」不算 —— 那是后端活着。
  // 「测试」按钮不吃熔断（要看真实情况），测到能用就顺手解除。

  static const int _tripAfter = 2;
  static const Duration _tripCooldown = Duration(minutes: 3);
  final Map<String, ({int fails, DateTime? until})> _trips = {};

  bool _isTripped(String key) {
    final t = _trips[key];
    final until = t?.until;
    if (t == null || until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    // 冷却到点：放一次试探，再超时一次就重新跳过。
    _trips[key] = (fails: _tripAfter - 1, until: null);
    return false;
  }

  void _noteTimeout(String key, String name, String platform) {
    final fails = (_trips[key]?.fails ?? 0) + 1;
    if (fails >= _tripAfter) {
      _trips[key] = (fails: fails, until: DateTime.now().add(_tripCooldown));
      debugPrint(
        '[脚本] $name 在 ${_lxPlatformZh(platform)} 连续 $fails 次超时，先跳过 ${_tripCooldown.inMinutes} 分钟',
      );
    } else {
      _trips[key] = (fails: fails, until: null);
      debugPrint('[脚本] $name 在 ${_lxPlatformZh(platform)} 超时（第 $fails 次）');
    }
  }

  /// 最近探测过的地址结果（10 分钟内复用）。一次测试里同一地址常被不同档位
  /// 反复返回（flac/Hi-Res/母带给同一个链接），不重复发网络请求。
  static final Map<String, ({bool ok, String detail, String? format, int size})>
  _probeCache = {};
  static final Map<String, DateTime> _probeCacheAt = {};
  static const Duration _probeCacheTtl = Duration(minutes: 10);

  /// 拉链接开头 64KB（跟随跳转），看是不是音频。给「测试」按钮用。
  /// [format] 按文件头认（FLAC / MP3 / M4A / OGG），[size] 是整首字节数（拿不到为 0）。
  static Future<({bool ok, String detail, String? format, int size})>
  probeAudio(String url) async {
    final hit = _probeCache[url];
    final at = _probeCacheAt[url];
    if (hit != null &&
        at != null &&
        DateTime.now().difference(at) < _probeCacheTtl) {
      return hit;
    }
    final result = await _probeAudioRaw(url);
    if (_probeCache.length > 300) {
      _probeCache.clear();
      _probeCacheAt.clear();
    }
    _probeCache[url] = result;
    _probeCacheAt[url] = DateTime.now();
    return result;
  }

  static Future<({bool ok, String detail, String? format, int size})>
  _probeAudioRaw(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = 'Mozilla/5.0';
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-65535');
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final head = <int>[];
      await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
        head.addAll(chunk);
        if (head.length >= 64) break;
      }
      final type = resp.headers.contentType?.mimeType ?? '';
      bool startsWith(String s, [int at = 0]) =>
          head.length >= at + s.length &&
          String.fromCharCodes(head.sublist(at, at + s.length)) == s;
      final isAudio =
          resp.statusCode < 400 &&
          (type.startsWith('audio/') ||
              startsWith('ID3') ||
              startsWith('fLaC') ||
              startsWith('OggS') ||
              startsWith('ftyp', 4) ||
              (head.length >= 2 &&
                  head[0] == 0xFF &&
                  (head[1] & 0xE0) == 0xE0));
      if (isAudio) {
        // 整首大小：优先 Content-Range 的 /total；没给再 HEAD 拿 Content-Length；
        // 实在拿不到标「大小未知」，不瞎报一个数。
        var total = _totalFromContentRange(resp);
        if (total <= 0) {
          total = await _headContentLength(url);
        }
        final format = startsWith('fLaC')
            ? 'FLAC'
            : startsWith('ftyp', 4)
            ? 'M4A'
            : startsWith('OggS')
            ? 'OGG'
            : (startsWith('ID3') || (head.length >= 2 && head[0] == 0xFF))
            ? 'MP3'
            : type.replaceFirst('audio/', '').toUpperCase();
        final size = total > 0
            ? '${(total / 1048576).toStringAsFixed(1)}MB'
            : '大小未知';
        // 整首不到 1MB 多半是几秒的提示音 / 试听片段
        final tooSmall = total > 0 && total < 1048576;
        return (
          ok: !tooSmall,
          detail: tooSmall
              ? '只有 $size，像是提示音或片段'
              : (total > 0 ? '音频 $size' : '音频（大小未知）'),
          format: format,
          size: total > 0 ? total : 0,
        );
      }
      final text = String.fromCharCodes(
        head.where((b) => b >= 0x20 && b < 0x7F),
      );
      final snippet = text.length > 40 ? '${text.substring(0, 40)}…' : text;
      return (
        ok: false,
        detail: 'HTTP ${resp.statusCode}${snippet.isEmpty ? '' : '：$snippet'}',
        format: null,
        size: 0,
      );
    } catch (e) {
      return (
        ok: false,
        detail: '请求失败 ${e.runtimeType}',
        format: null,
        size: 0,
      );
    } finally {
      client.close(force: true);
    }
  }

  static int _totalFromContentRange(HttpClientResponse resp) {
    final range = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    if (range.isEmpty) return -1;
    final parts = range.split('/');
    if (parts.length < 2) return -1;
    return int.tryParse(parts.last.trim()) ?? -1;
  }

  static Future<int> _headContentLength(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..userAgent = 'Mozilla/5.0';
    try {
      final req = await client.headUrl(Uri.parse(url));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      return resp.contentLength;
    } catch (_) {
      return -1;
    } finally {
      client.close(force: true);
    }
  }

  /// 已知只会返回占位音频的地址前缀。2026-11-05 实测：ikun（c.wwwweb.top）
  /// 的**酷狗**不管什么歌都回同一个 gitcode 上的 7 秒 mp3，「聚合音源-A」
  /// 等脚本照单全收报「命中」，播出来 7 秒就切歌；后台预取还会把整个歌单
  /// 都填成它。网易那边 ikun 给的是真地址，不受影响。
  static const List<String> _placeholderPrefixes = [
    'https://cdn-img.gitcode.com/',
  ];

  /// 地址（去掉查询串）→ 第一次拿到它的歌。真直链每首歌都不一样，同一个
  /// 地址被报给两首不同的歌，就是脚本塞的占位音频。
  final Map<String, String> _urlOwner = {};
  final Set<String> _placeholders = {};

  @visibleForTesting
  bool isPlaceholder(String url, String songKey) {
    if (_placeholderPrefixes.any(url.startsWith)) return true;
    // 协议可能是 http 也可能是 https，按域名再兜一层。
    final host = Uri.tryParse(url)?.host ?? '';
    if (host == 'cdn-img.gitcode.com' || host.endsWith('.gitcode.com')) {
      return true;
    }
    final base = url.split('?').first;
    if (_placeholders.contains(base)) return true;
    final owner = _urlOwner[base];
    if (owner != null && owner != songKey) {
      _placeholders.add(base);
      debugPrint('[脚本] 同一个地址给了两首不同的歌，记为占位音频');
      return true;
    }
    if (_urlOwner.length > 3000) _urlOwner.clear();
    _urlOwner[base] = songKey;
    return false;
  }

  /// 平台代号 → 中文名，测试结果里显示用。
  static const Map<String, String> platformNames = {
    'wy': '网易云',
    'tx': 'QQ',
    'kg': '酷狗',
    'kw': '酷我',
    'mg': '咪咕',
  };

  /// 诊断：拿一首真实歌曲（通常是当前播放的）逐个问**所有启用**的脚本，每个
  /// 脚本一行结果。与 [resolve] 的区别是它不止于第一个命中、全部列出来，供
  /// 「测试」按钮展示。歌名歌手也要传 —— 有的脚本（溯音酷我）是按歌名搜的。
  /// [onProgress]：每测完一个脚本回调一次（已有的行 + 下一个要测的脚本名，
  /// 测完为 null），页面边测边出结果，不用干等全部测完。
  Future<List<LxTestRow>> testRows({
    required String platform,
    required String songId,
    String quality = 'flac',
    String? name,
    String? singer,
    void Function(List<LxTestRow> rows, String? testing)? onProgress,
  }) async {
    await ensureLoaded();
    // 内置 ikun 是内置链专用，不在脚本列表也不在「测试」里出现：
    // 测试页只测用户自己导入的脚本。
    final enabled = _metas
        .where((m) => m.enabled && !isBuiltinId(m.id))
        .toList();
    final info = _musicInfo(platform, songId, name: name, singer: singer);

    // 串行逐个测：flutter_js 原生引擎被并发驱动会互相干扰甚至闪退（和「一个
    // 一个测都能取到、全开一起测只命中一个或全崩」的现象一致），一次只问一个。
    // getMusicUrl 本身也有全局串行闸兜底，这里显式顺序跑让耗时可控、结果稳定。
    final rows = <LxTestRow>[];
    for (final meta in enabled) {
      onProgress?.call(List.of(rows), meta.name);
      if (!meta.sources.contains(platform)) {
        rows.add(LxTestRow(meta.name, note: '不支持这个平台'));
        continue;
      }
      final runtime = _runtimes[meta.id];
      if (runtime == null) {
        rows.add(LxTestRow(meta.name, note: '脚本没加载起来'));
        continue;
      }
      final sw = Stopwatch()..start();
      try {
        // 超时跟播放时一样按 6 秒：播放时超过 6 秒的脚本本来就用不上，测试多等也没意义。
        final r = await runtime.getMusicUrlTimed(
          source: platform,
          info: info,
          quality: quality,
          timeout: const Duration(seconds: 6),
          // 测试走最低优先级：别挤占播放/预取，也不会被前台任务丢掉。
          lowPriority: true,
        );
        sw.stop();
        final ms = sw.elapsedMilliseconds;
        final url = r.url;
        if (url != null && url.isNotEmpty) {
          _trips.remove('${meta.id}/$platform');
        }
        if (url == null || url.isEmpty) {
          rows.add(
            LxTestRow(
              meta.name,
              ms: ms,
              note: r.timedOut ? '超时（6 秒没回）' : _shortError(r.error),
            ),
          );
        } else if (_placeholderPrefixes.any(url.startsWith)) {
          rows.add(LxTestRow(meta.name, ms: ms, note: '占位音频，不是这首歌'));
        } else {
          // 有的脚本（全豆要的长青 / 念心）只是把 id 拼进固定链接就当「拿到了」，
          // 不管有没有这首歌都秒回 —— 只看「返回了链接」会误报 ✅。真去拉开头
          // 一小段，确认是音频才算数。
          final probe = await probeAudio(url);
          rows.add(
            LxTestRow(
              meta.name,
              ok: probe.ok,
              ms: ms,
              format: probe.format,
              size: probe.size,
              note: probe.ok ? '' : probe.detail,
            ),
          );
        }
      } catch (e) {
        rows.add(LxTestRow(meta.name, note: '出错：$e'));
      }
    }
    onProgress?.call(List.of(rows), null);
    return rows;
  }

  /// 脚本 reject 的理由压短一点给测试结果用；没理由就是「没取到」。
  static String _shortError(String? e) {
    var t = (e ?? '').trim().replaceFirst(RegExp(r'^(Error|错误)[:：]\s*'), '');
    if (t.isEmpty) return '没取到';
    if (t.length > 80) t = '${t.substring(0, 80)}…';
    return '没取到：$t';
  }

  /// 构造传给脚本的 musicInfo（洛雪 info.musicInfo）。酷狗(kg)用 hash、其余
  /// 平台用 songmid；多塞几个常见 id 键（mid/id/copyrightId），脚本读哪个都能命中。
  /// 非 kg **不塞 hash**：脚本常用 `musicInfo.hash ?? musicInfo.songmid`，空串 ''
  /// 不是 nullish，会让 ?? 返回空串、songmid 永远取不到。
  static Map<String, dynamic> _musicInfo(
    String platform,
    String songId, {
    String? name,
    String? singer,
  }) {
    final info = <String, dynamic>{
      'songmid': songId,
      'mid': songId,
      'id': songId,
      'copyrightId': songId,
      'songId': songId,
    };
    if (platform == 'kg') info['hash'] = songId;
    // 有些后端（尤其咪咕）按歌名+歌手搜，没有就报「需要 name+singer」。给上。
    if (name != null && name.isNotEmpty) {
      info['name'] = name;
      info['songName'] = name;
    }
    if (singer != null && singer.isNotEmpty) {
      info['singer'] = singer;
      info['artist'] = singer;
    }
    return info;
  }

  // ---- 内部 ----

  Future<void> _spawn(LxSource meta) async {
    try {
      final file = await _fileFor(meta.id);
      if (!await file.exists()) return;
      final text = await file.readAsString();
      final runtime = LxScriptRuntime();
      final ok = await runtime.load(text);
      if (ok) {
        _runtimes[meta.id] = runtime;
        // 刷新 sources（脚本可能更新了声明）。
        final i = _metas.indexWhere((m) => m.id == meta.id);
        if (i >= 0 && runtime.sources.isNotEmpty) {
          _metas[i] = _metas[i].copyWith(sources: runtime.sources);
        }
      } else {
        runtime.dispose();
      }
    } catch (e) {
      debugPrint('[脚本] 启动 ${meta.id} 失败：$e');
    }
  }

  Future<File> _fileFor(String id) async {
    final dir = Directory(
      p.join((await getApplicationSupportDirectory()).path, _dirName),
    );
    if (!await dir.exists()) await dir.create(recursive: true);
    return File(p.join(dir.path, '$id.js'));
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode(_metas.map((m) => m.toJson()).toList()),
      );
    } catch (e) {
      debugPrint('[脚本] 保存索引失败：$e');
    }
  }

  void _bump() => revision.value = revision.value + 1;

  /// 已导入脚本的原文。链接导入和文件导入存的是同一份文本。
  Future<String?> scriptText(String id) async {
    await ensureLoaded();
    try {
      final file = await _fileFor(id);
      if (!await file.exists()) return null;
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  /// 备份：导出所有已导入脚本的文本（id → 脚本），文件丢了的跳过。
  Future<Map<String, String>> exportScripts() async {
    await ensureLoaded();
    final out = <String, String>{};
    for (final meta in _metas) {
      try {
        final file = await _fileFor(meta.id);
        if (await file.exists()) out[meta.id] = await file.readAsString();
      } catch (_) {}
    }
    return out;
  }

  /// 还原：把备份里的脚本文本写回 `lx_sources/<id>.js`（索引随偏好一起还原）。
  Future<int> importScripts(Map<String, String> scripts) async {
    var count = 0;
    for (final entry in scripts.entries) {
      // id 是导入时的微秒时间戳，只认纯数字，防止备份里塞路径
      if (!RegExp(r'^[0-9]{1,20}$').hasMatch(entry.key)) continue;
      try {
        final file = await _fileFor(entry.key);
        await file.writeAsString(entry.value);
        count++;
      } catch (_) {}
    }
    return count;
  }

  /// 备份还原后调用：丢掉内存里的旧状态，按存档重新读一遍（否则下次保存会把还原的数据覆盖回去）。
  Future<void> reloadFromStorage() async {
    await ensureLoaded();
    for (final runtime in _runtimes.values) {
      runtime.dispose();
    }
    _runtimes.clear();
    _metas.clear();
    _loaded = false;
    _loadFuture = null;
    await ensureLoaded();
    _bump();
  }

  /// 密钥/音源配置变更后调用：清掉熔断与平台亲和，让下次取址重新公平竞速。
  void resetForConfigChange() {
    _trips.clear();
    lastHit.clear();
  }
}

/// 日志用的平台中文名。
String _lxPlatformZh(String p) {
  switch (p) {
    case 'wy':
      return '网易云';
    case 'tx':
      return 'QQ';
    case 'kg':
      return '酷狗';
    case 'kw':
      return '酷我';
    case 'mg':
      return '咪咕';
    default:
      return p;
  }
}

/// 日志里的脚本短名：内置 ikun 叫「爱酷」，其余去掉名字里的 [xxx] 装饰。
String _shortScriptName(LxSource meta) {
  if (meta.id == LxSourceManager.builtinIkunId) return '爱酷';
  if (meta.id == LxSourceManager.builtinWanxiangId) return '万象';
  return meta.name.replaceAll(RegExp(r'\[[^\]]*\]'), '').trim();
}
