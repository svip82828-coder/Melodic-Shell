import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lxscript/lx_source_manager.dart';

/// 音源配置（只留音质）。
///
/// 纯壳不再内置任何第三方取址源 / 密钥：播放地址只来自用户导入的 LX 脚本。
class UnblockSourceConfig {
  const UnblockSourceConfig({this.quality = 'flac', this.enabled = true});

  final String quality;
  final bool enabled;

  bool get isUsable => enabled;

  static const UnblockSourceConfig empty = UnblockSourceConfig();

  UnblockSourceConfig copyWith({String? quality, bool? enabled}) =>
      UnblockSourceConfig(
        quality: quality ?? this.quality,
        enabled: enabled ?? this.enabled,
      );

  Map<String, Object?> toJson() => {'quality': quality, 'enabled': enabled};

  static UnblockSourceConfig fromJson(Map<String, Object?> json) =>
      UnblockSourceConfig(
        quality: json['quality'] as String? ?? 'flac',
        enabled: json['enabled'] as bool? ?? true,
      );
}

/// 音源配置的读写 + 解析请求。解析只走用户导入的 LX 脚本。
class UnblockSourceService {
  UnblockSourceService._();

  static final UnblockSourceService instance = UnblockSourceService._();

  static const String _prefsKey = 'unblock.source.config';

  /// 2026-12-15：默认音质从 320k 改成 flac 的一次性迁移标记。
  static const String _prefsQualityFlacKey = 'unblock.quality.default.flac';

  static const String _prefsPreferLxKey = 'unblock.source.preferLx';

  final ValueNotifier<UnblockSourceConfig> config = ValueNotifier(
    UnblockSourceConfig.empty,
  );

  /// 最近一次 [resolve] 命中的音源标签。供播放日志取「这首歌最终走了谁」。
  String? _lastSourceLabel;
  String? get lastSourceLabel => _lastSourceLabel;

  bool _loaded = false;

  /// 旧版本的免费兜底开关。纯壳不再使用这些内置源，存档只为备份兼容保留。
  final ValueNotifier<bool> freeFallbackEnabled = ValueNotifier(false);

  static const String _prefsFreeKey = 'unblock.source.freeFallback';

  /// 脚本音源开关。纯壳默认开：导入 JS 之后就用脚本取地址。
  final ValueNotifier<bool> preferLxEnabled = ValueNotifier(true);

  /// 蜂窝数据下自动把取址音质降到 128k。**默认关** —— 悄悄换音质是会被察觉的，
  /// 得用户自己同意。开了之后只影响解灰/脚本取址这一路，不动已下载的本地文件，
  /// 也不动飞牛 NAS 的原始流（那是内网，不走流量）。
  final ValueNotifier<bool> cellularDowngradeEnabled = ValueNotifier(false);

  static const String _prefsCellularDowngradeKey =
      'unblock.source.cellularDowngrade';

  /// 蜂窝数据下用这个音质。128k 是取址成功率最高的档（实测各脚本在 flac 下
  /// 经常跑满超时，320k 好很多，128k 最稳），省流量只是顺带。
  static const String _cellularQuality = '128k';

  /// 当前是否在蜂窝数据上。由 [_watchConnectivity] 维护；拿不到就当不是
  /// （宁可按原音质走，也不要在 WiFi 上误降）。
  bool _onCellular = false;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  /// 这次取址实际该用的音质。
  ///
  /// 所有取址点都必须读它而不是 `config.value.quality` —— 否则加了开关也只有
  /// 一部分链路会降，表现成「开了没用」。
  String get effectiveQuality {
    if (cellularDowngradeEnabled.value && _onCellular) return _cellularQuality;
    return config.value.quality;
  }

  /// 已经没有会限流的密钥源了；保留 getter 给调用方兼容。
  bool get isRateLimited => false;

  void _watchConnectivity() {
    if (_connectivitySub != null) return;
    void apply(List<ConnectivityResult> results) {
      final cellular = results.contains(ConnectivityResult.mobile);
      if (cellular == _onCellular) return;
      _onCellular = cellular;
      debugPrint(
        '[取链] 网络类型变化 → ${cellular ? "蜂窝数据" : "非蜂窝"}，'
        '自动降音质${cellularDowngradeEnabled.value ? "已开启" : "未开启"}，'
        '当前取址音质=$effectiveQuality',
      );
    }

    // 整个订阅必须兜住：拿不到网络类型只是「降音质这个增强用不了」，安静退回
    // 按原音质走就行，绝不能让它把调用方（load / 备份还原）带崩。
    // 单元测试里没有平台通道，Connectivity 会抛 MissingPluginException——
    // 以前漏了 onError，流上的错误成了未捕获异步异常，直接把 backup_service_test
    // 搞挂了。
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        apply,
        onError: (Object e) {
          debugPrint('[取链] 网络类型监听出错，降音质功能停用：$e');
        },
        cancelOnError: false,
      );
      // onConnectivityChanged 只在**变化**时才给值，冷启动后如果网络一直没变
      // 就一直收不到，_onCellular 会停在 false。所以这里先主动查一次当前状态。
      unawaited(
        Connectivity()
            .checkConnectivity()
            .then(apply)
            .catchError((Object _) {}),
      );
    } catch (e) {
      debugPrint('[取链] 订阅网络类型失败，降音质功能停用：$e');
    }
  }

  static const Object _backgroundZoneKey = #unblockBackground;

  /// 在「后台预取」上下文里跑 [body]：播放队列里除了点的那首，其余歌的取址都算后台。
  /// 后台取址不吃「优先走外置音源」，在 LX 串行闸里也排在前台请求后面 ——
  /// 否则一个几十首的队列会把闸堵死，切源/点歌/测试脚本全卡住。
  static Future<T> runInBackground<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_backgroundZoneKey: true});

  static bool get isBackground => Zone.current[_backgroundZoneKey] == true;

  bool get isUsable => config.value.isUsable;

  /// 纯壳没有免费内置源。这个值固定为关。
  bool get freeFallbackActive => false;

  /// 备份还原后调用：丢掉内存里的旧状态，按存档重新读一遍（否则下次保存会把还原的数据覆盖回去）。
  Future<void> reloadFromStorage() async {
    _loaded = false;
    config.value = UnblockSourceConfig.empty;
    await load();
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      freeFallbackEnabled.value = prefs.getBool(_prefsFreeKey) ?? false;
      // 没存过开关时默认开。旧版本默认关，纯壳安装后导入脚本就能用。
      preferLxEnabled.value = prefs.getBool(_prefsPreferLxKey) ?? true;
      cellularDowngradeEnabled.value =
          prefs.getBool(_prefsCellularDowngradeKey) ?? false;
      // 开关关着就不订阅：既省掉一个常驻监听，也避免在没有平台通道的环境
      // （单元测试、binding 未初始化）里白白去碰 connectivity 插件。
      if (cellularDowngradeEnabled.value) _watchConnectivity();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, Object?>) {
          config.value = UnblockSourceConfig.fromJson(decoded);
        }
      }
      // 默认音质从 320k 改成 flac：老存档里还是 320k 的迁一次；迁完以后用户
      // 自己选回 320k 不会再被改。
      if (!(prefs.getBool(_prefsQualityFlacKey) ?? false)) {
        if (config.value.quality == '320k') {
          config.value = config.value.copyWith(quality: 'flac');
          await prefs.setString(_prefsKey, jsonEncode(config.value.toJson()));
        }
        await prefs.setBool(_prefsQualityFlacKey, true);
      }
    } catch (_) {
      // 存档坏了就当没配过，别卡住启动。
    }
  }

  /// 换播放音质：写进配置，下一首起生效（不改当前这首）。
  Future<void> setQuality(String quality) async {
    if (config.value.quality == quality) return;
    await save(config.value.copyWith(quality: quality));
  }

  Future<void> save(UnblockSourceConfig value) async {
    config.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode(value.toJson()));
    } catch (_) {}
  }

  Future<void> setFreeFallbackEnabled(bool value) async {
    freeFallbackEnabled.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsFreeKey, value);
    } catch (_) {}
  }

  Future<void> setPreferLxEnabled(bool value) async {
    preferLxEnabled.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsPreferLxKey, value);
    } catch (_) {}
  }

  Future<void> setCellularDowngradeEnabled(bool value) async {
    cellularDowngradeEnabled.value = value;
    if (value) _watchConnectivity(); // 没开过开关时还没订阅，这里补上
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsCellularDowngradeKey, value);
    } catch (_) {}
  }

  /// 和 [resolve] 一样，多带回命中的那一家名字，给播放日志用。
  Future<(String?, String)> resolveLabeled({
    required String platform,
    required String songId,
    String? keyword,
    int durationMs = 0,
    String? name,
    String? singer,
    bool noCopyright = false,
    Future<String?> Function()? ownFetch,
    String ownLabel = '官方',
    String? quality,
  }) async {
    final url = await resolve(
      platform: platform,
      songId: songId,
      keyword: keyword,
      durationMs: durationMs,
      name: name,
      singer: singer,
      noCopyright: noCopyright,
      ownFetch: ownFetch,
      ownLabel: ownLabel,
      quality: quality,
    );
    return (url, url == null ? '' : (_lastSourceLabel ?? ''));
  }

  /// 取歌曲播放地址。**只走用户导入的 LX 脚本**。
  ///
  /// [platform] 用平台代号（`wy` / `tx` / `kg`）。拿不到返回 null，调用方
  /// 应当跳过这首而不是反复重试。
  Future<String?> resolve({
    required String platform,
    required String songId,
    String? keyword,
    int durationMs = 0,
    String? name,
    String? singer,
    bool noCopyright = false,
    Future<String?> Function()? ownFetch,
    String ownLabel = '官方',
    String? quality,
  }) async {
    await load();
    // 下载时选的音质会传进来；不传（播放 / 预取）还是用全局默认音质
    final q = (quality == null || quality.trim().isEmpty)
        ? effectiveQuality
        : quality.trim();

    final background = isBackground;
    // 壳子自己不覆盖任何站点，脚本里的源照它自己的逻辑去问。
    const hostCovers = <String>[];

    final lxEnabled =
        preferLxEnabled.value &&
        LxSourceManager.instance.hasEnabledFor(platform);
    if (!lxEnabled) return null;

    final url = await guardNull(
      () => LxSourceManager.instance.resolve(
        platform: platform,
        songId: songId,
        name: name,
        singer: singer,
        quality: q,
        background: background,
        hostCovers: hostCovers,
      ),
    );
    if (url != null && url.isNotEmpty) {
      _lastSourceLabel = '脚本';
      debugPrint('[取链] 命中 $platform/$songId（脚本）');
      return url;
    }
    return null;
  }

  /// 跑一个可能抛异常的取址，异常一律折成 null。
  static Future<String?> guardNull(Future<String?> Function() body) async {
    try {
      return await body();
    } catch (e) {
      debugPrint('[取链] 竞速成员失败：$e');
      return null;
    }
  }
}

/// 播放音质档位。空壳同样给播放页底部那个音质按钮用；这里只有档位定义，
/// 不含任何内置密钥/内置音源。
class PlaybackQualityOption {
  const PlaybackQualityOption(this.id, this.label);

  final String id;
  final String label;

  static const List<PlaybackQualityOption> all = [
    PlaybackQualityOption('master', '母带 Master'),
    PlaybackQualityOption('flac24bit', 'Hi-Res 24bit'),
    PlaybackQualityOption('flac', '无损 FLAC'),
    PlaybackQualityOption('320k', '高品 320k'),
    PlaybackQualityOption('128k', '标准 128k'),
  ];

  static PlaybackQualityOption of(String id) {
    final key = id.trim().toLowerCase();
    for (final o in all) {
      if (o.id == key) return o;
    }
    return all.firstWhere(
      (o) => o.id == 'flac',
      orElse: () => all.last,
    );
  }
}
